import 'dart:async';
import 'dart:io';

import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/common/yaml.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:path/path.dart' as p;

import 'core_api.dart';
import 'core_client.dart';
import 'dto.dart';
import 'errors.dart';

JsonMap _profile(String path) => {'path': path};

JsonMap _output(String? file) => file == null
    ? {}
    : {
        'output': {'file': file},
      };

JsonMap _object(Object? value) => value as JsonMap;

const _tailnet = {'network': 'tailscale'};

/// Overlay key carrying proxy-groups to append to the profile's own
/// (task.dart's missing-`流媒体` fallback): a plain `proxy-groups`
/// overlay key would replace the profile's groups wholesale, so the
/// patch builder turns this into an `append` entry instead. The Swift
/// extension's TunnelBootSetup.composePatch does the same.
const appendProxyGroupsKey = 'x-append-proxy-groups';

const _controllerKeys = [
  'external-controller',
  'external-controller-tls',
  'external-controller-unix',
  'external-controller-pipe',
  'secret',
];

String _pointer(String key) =>
    '/${key.replaceAll('~', '~0').replaceAll('/', '~1')}';

/// The old overlay as concord 597a1daa compose patch entries: each key
/// replaces its section, rules go first, appended groups are appended,
/// and the profile's own controller/secret never survive (the old
/// overlay dropped them; the app's values travel in the overlay or the
/// config.patch that follows). Mirrors the Swift app's composeRecipe.
List<JsonMap> composePatchOf(JsonMap overlay) {
  final patch = <JsonMap>[
    for (final key in _controllerKeys)
      if (!overlay.containsKey(key)) {'op': 'delete', 'path': _pointer(key)},
  ];
  final keys = overlay.keys.toList()..sort();
  for (final key in keys) {
    // A null overlay value means "absent" (profile.inspect's light
    // config nulls proxies/proxy-groups/rule/sub-rules); replacing
    // with null would wipe the profile's own section.
    if (key == 'rules' || key == appendProxyGroupsKey) continue;
    if (overlay[key] == null) continue;
    patch.add({'op': 'replace', 'path': _pointer(key), 'value': overlay[key]});
  }
  final appended = overlay[appendProxyGroupsKey];
  if (appended is List && appended.isNotEmpty) {
    patch.add({'op': 'append', 'path': '/proxy-groups', 'value': appended});
  }
  final rules = overlay['rules'];
  if (rules is List && rules.isNotEmpty) {
    patch.add({'op': 'prepend', 'path': '/rules', 'value': rules});
  }
  return patch;
}

/// The compose recipe for a profile + old-style overlay, over a source
/// whose inbounds/system keys are restricted (profile ports/listeners
/// never open on their own).
JsonMap composeRecipeOf(String profilePath, JsonMap overlay) => {
  'source': {'path': profilePath, 'inbounds': false, 'system': false},
  'patch': composePatchOf(overlay),
};

/// [CoreApi] over a JSON-RPC session.
final class RpcCoreApi implements CoreApi {
  final CoreClient client;
  String? _home;

  RpcCoreApi(this.client);

  String get _defaultConfigPath {
    final home = _home;
    return home == null || home.isEmpty
        ? 'config.yaml'
        : p.join(home, 'config.yaml');
  }

  Future<T> _call<T>(
    String method,
    Decoder<T> decode, {
    Object? params,
    Duration? timeout,
    Future<void>? abort,
  }) {
    return client.call<T>(
      method,
      params: params,
      decode: decode,
      timeout: timeout,
      abort: abort,
    );
  }

  Future<void> _command(String method, {Object? params, Duration? timeout}) =>
      _call<void>(method, (_) {}, params: params, timeout: timeout);

  Future<T?> _find<T>(
    String method,
    Decoder<T> decode, {
    Object? params,
  }) async {
    try {
      return await _call<T>(method, decode, params: params);
    } on CoreMethodException catch (error) {
      if (error.code == 'not_found') {
        return null;
      }
      rethrow;
    }
  }

  @override
  Future<void> init({required String home, int? sdkInt}) {
    _home = home;
    return _command('core.init', params: {'home': home, 'sdkInt': ?sdkInt});
  }

  @override
  Future<void> releaseMemory() => _command('core.releaseMemory');

  @override
  Future<CoreStats> stats({CoreStatsView? view}) => _call(
    'core.stats',
    (r) => CoreStats.fromJson(_object(r)),
    params: view == null ? null : {'view': view.name},
    // A dashboard read must not inherit the three-minute mutation timeout.
    // CoreClient cancels the pending request when this deadline expires.
    timeout: const Duration(seconds: 5),
  );

  @override
  Future<CapabilitiesInfo> capabilities() =>
      _call('core.capabilities', (r) => CapabilitiesInfo.fromJson(_object(r)));

  @override
  Future<List<WarningInfo>> lastWarnings() =>
      _call('core.lastWarnings', (r) => warningsOf(_object(r)));

  @override
  Future<void> debugCrash() => _command('debug.crash');

  @override
  Future<EngineStatus> engineStatus() async {
    await client.ready();
    return client.snapshot(
      'engine.state',
      decode: (r) => EngineStatus.fromJson(_object(r)),
    );
  }

  @override
  Stream<EngineStatus> watchEngineStatus() {
    return client
        .watch<EngineStatus, EngineStatus>(
          'engine.state',
          decodeSnapshot: (r) => EngineStatus.fromJson(_object(r)),
          decodeEvent: EngineStatus.fromJson,
        )
        .expand((frame) => [?frame.snapshot, ...frame.events]);
  }

  @override
  Future<MeshStatus> tailnetStatus() => _call(
    'mesh.status',
    (r) => MeshStatus.fromJson(_object(r)),
    params: _tailnet,
  );

  @override
  Stream<MeshStatus> watchTailnet() {
    return client
        .watch<MeshStatus, MeshStatus>(
          'mesh.watch',
          params: _tailnet,
          decodeSnapshot: (r) => MeshStatus.fromJson(_object(r)),
          decodeEvent: MeshStatus.fromJson,
        )
        .expand((frame) => [?frame.snapshot, ...frame.events]);
  }

  @override
  Future<void> setExitNode(String exitNode) =>
      _command('mesh.setExitNode', params: {..._tailnet, 'exitNode': exitNode});

  @override
  Future<void> logoutTailnet() => _command('mesh.logout', params: _tailnet);

  @override
  Future<void> loginTailnet() => _command('mesh.login', params: _tailnet);

  @override
  Future<MeshPingResult> pingPeer(String addr, {required Duration timeout}) =>
      _call(
        'mesh.ping',
        (r) => MeshPingResult.fromJson(_object(r)),
        params: {
          ..._tailnet,
          'addr': addr,
          'timeoutMs': timeout.inMilliseconds,
        },
      );

  @override
  @override
  Future<void> startEngine() => _command('engine.start');

  @override
  Future<void> stopEngine() => _command('engine.stop');

  @override
  Future<List<WarningInfo>> applyConfig({
    String? profilePath,
    JsonMap? overlay,
    Map<String, String> selection = const {},
    required CoreOptionsArg options,
    JsonMap? host,
  }) {
    // Concord 597a1daa: config.apply takes a source — a compose recipe
    // for a profile + overlay, or the home's config.yaml whole when no
    // profile is named (the old null-profile apply).
    final setup = <String, Object?>{
      'selection': selection,
      'options': options.toJson(),
      'host': ?host,
    };
    final source = switch ((profilePath, overlay)) {
      (final path?, final overlay?) => {
        'compose': {'compose': composeRecipeOf(path, overlay), ...setup},
      },
      (final path?, null) => {
        'compose': {'compose': composeRecipeOf(path, const {}), ...setup},
      },
      (null, final overlay?) => {
        'compose': {
          'compose': composeRecipeOf(_defaultConfigPath, overlay),
          ...setup,
        },
      },
      (null, null) => {
        'whole': {'path': _defaultConfigPath, ...setup},
      },
    };
    return _call(
      'config.apply',
      (r) => warningsOf(_object(r)),
      params: {'source': source},
    );
  }

  @override
  Future<List<WarningInfo>> composeConfig({
    JsonMap? overlay,
    Map<String, String> selection = const {},
    required CoreOptionsArg options,
    JsonMap? host,
  }) {
    return _call(
      'config.compose',
      (r) => warningsOf(_object(r)),
      params: {
        'compose': {'patch': composePatchOf(overlay ?? const {})},
        'selection': selection,
        'options': options.toJson(),
        'host': ?host,
      },
    );
  }

  @override
  Future<int> patchConfig(ConfigPatch patch) => _call(
    'config.patch',
    (r) => _object(r)['seq'] as int,
    params: patch.toJson(),
  );

  @override
  Future<GeneralStateDto> general() =>
      _call('config.general', (r) => GeneralStateDto.fromJson(_object(r)));

  @override
  Future<List<IssueInfo>> validateConfig(String profilePath) => _call(
    'config.validate',
    (r) => issuesOf(_object(r)),
    params: {'profile': _profile(profilePath)},
  );

  @override
  Future<TextOutput> decryptConfig(
    String profilePath,
    String key, {
    String? outputFile,
  }) => _call(
    'config.decrypt',
    (r) => TextOutput.fromJson(_object(r)),
    params: {
      'profile': _profile(profilePath),
      'key': key,
      ..._output(outputFile),
    },
  );

  @override
  Future<ProfilePreviewDto> previewProfile(
    String profilePath,
    JsonMap overlay, {
    bool document = false,
  }) => _call(
    'profile.preview',
    (r) => ProfilePreviewDto.fromJson(_object(r)),
    params: {
      'compose': composeRecipeOf(profilePath, overlay),
      'document': document,
    },
  );

  @override
  Future<ConfigReadOutput> readConfig(
    String profilePath, {
    String? outputFile,
  }) async {
    final preview = await previewProfile(
      profilePath,
      const {},
      document: true,
    );
    final document = preview.document;
    if (document == null || document.isEmpty) {
      throw StateError('profile.preview 没有返回配置文档');
    }
    final parsed = loadPlainYaml(document);
    final config = parsed is Map
        ? parsed.map((key, value) => MapEntry(key.toString(), value))
        : <String, Object?>{};
    if (outputFile != null) {
      await File(outputFile).writeAsString(document);
      return ConfigReadOutput(
        config: config,
        file: outputFile,
        size: document.length,
      );
    }
    return ConfigReadOutput(config: config);
  }

  @override
  Future<ProfileInspect> inspectProfile(String profilePath) => _call(
    'profile.inspect',
    (r) => ProfileInspect.fromJson(_object(r)),
    params: {'profile': _profile(profilePath)},
  );

  @override
  Future<ProfileOutbounds> profileOutbounds(String profilePath) async {
    final preview = await previewProfile(profilePath, const {});
    return ProfileOutbounds(
      proxies: preview.proxies,
      proxyGroups: preview.proxyGroups,
    );
  }

  @override
  Future<TextOutput> buildProfile(
    String profilePath,
    JsonMap overlay, {
    String? outputFile,
  }) async {
    final preview = await previewProfile(
      profilePath,
      overlay,
      document: true,
    );
    final document = preview.document ?? '';
    if (outputFile != null) {
      await File(outputFile).writeAsString(document);
      return TextOutput(file: outputFile, size: document.length);
    }
    return TextOutput(text: document, size: document.length);
  }

  @override
  Future<void> clearEffect(int profileId) =>
      _command('profile.clearEffect', params: {'profileId': profileId});

  @override
  Future<ProxyGroupsDto> proxyGroups() =>
      _call('proxy.groups', (r) => ProxyGroupsDto.fromJson(_object(r)));

  @override
  Stream<ProxyUpdate> watchProxies() {
    return client
        .watch<ProxyGroupsDto, ProxyDelta>(
          'proxy.watch',
          decodeSnapshot: (r) => ProxyGroupsDto.fromJson(_object(r)),
          decodeEvent: ProxyDelta.fromJson,
        )
        .expand(
          (frame) => [
            if (frame.snapshot case final snapshot?) ProxiesReset(snapshot),
            for (final delta in frame.events) ProxiesChanged(delta),
          ],
        );
  }

  @override
  Future<SelectResult> selectProxy(String group, String proxy) => _call(
    'proxy.select',
    (r) => (
      changed: _object(r)['changed'] as bool,
      seq: _object(r)['seq'] as int? ?? 0,
    ),
    params: {'group': group, 'proxy': proxy},
  );

  @override
  Future<JsonMap?> proxyDefinition(String name) => _find(
    'proxy.definition',
    (r) => _object(_object(r)['proxy']),
    params: {'name': name},
  );

  @override
  Future<DelayResult> testDelay(
    String proxy, {
    String? url,
    int? timeout,
    Future<void>? abort,
  }) => _call(
    'delay.test',
    (r) => DelayResult.fromJson(_object(r)),
    params: {'proxy': proxy, 'url': ?url, 'timeout': ?timeout},
    timeout: delayTestGuardDuration,
    abort: abort,
  );

  @override
  Stream<DelayRunEvent> runDelays(
    List<String> proxies, {
    String? url,
    int? timeout,
    int? concurrency,
  }) {
    return client
        .watch<Object?, DelayRunEvent>(
          'delay.run',
          params: {
            'proxies': proxies,
            'url': ?url,
            'timeout': ?timeout,
            'concurrency': ?concurrency,
          },
          decodeEvent: DelayRunEvent.fromJson,
          isLast: (event) => event is DelayRunDone,
          maxBatchMs: 100,
        )
        .expand((frame) => frame.events);
  }

  @override
  Future<Map<int, String>> validateProxies(List<JsonMap> proxies) => _call(
    'validate.proxies',
    (r) => indexedIssuesOf(_object(r)),
    params: {'proxies': proxies},
  );

  @override
  Future<Map<int, String>> validateFilters(List<String> filters) => _call(
    'validate.filters',
    (r) => indexedIssuesOf(_object(r)),
    params: {'filters': filters},
  );

  @override
  Future<List<JsonMap>> convertSubscription(String profilePath) => _call(
    'convert.subscription',
    (r) => [for (final item in _object(r)['proxies'] as List) _object(item)],
    params: {'profile': _profile(profilePath)},
  );

  @override
  Future<List<String>> encodeLinks(List<JsonMap> proxies) => _call(
    'convert.encodeLinks',
    (r) => [for (final item in _object(r)['links'] as List) item as String],
    params: {'proxies': proxies},
  );

  @override
  Future<List<List<JsonMap>>> decodeLinks(List<String> lines) => _call(
    'convert.decodeLinks',
    (r) => [
      for (final line in _object(r)['results'] as List)
        [for (final proxy in line as List) _object(proxy)],
    ],
    params: {'lines': lines},
  );

  @override
  Future<List<ProviderInfo>> providers() => _call(
    'provider.list',
    (r) => [
      for (final item in _object(r)['providers'] as List)
        ProviderInfo.fromJson(_object(item)),
    ],
  );

  @override
  Future<ProviderInfo?> provider(String name) => _find(
    'provider.get',
    (r) => ProviderInfo.fromJson(_object(r)),
    params: {'name': name},
  );

  @override
  Future<void> updateProvider(String name) =>
      _command('provider.update', params: {'name': name});

  @override
  Future<void> healthCheckProvider(String name) =>
      _command('provider.healthCheck', params: {'name': name});

  @override
  Future<void> sideLoadProvider(String name, String data) =>
      _command('provider.sideLoad', params: {'name': name, 'data': data});

  @override
  Future<TextOutput> dumpRuleSet(String profilePath, {String? outputFile}) =>
      _call(
        'ruleSet.dump',
        (r) => TextOutput.fromJson(_object(r)),
        params: {'profile': _profile(profilePath), ..._output(outputFile)},
      );

  @override
  Future<Object?> ruleList() => _call('rule.list', (r) => _object(r));

  @override
  Future<RuleSetInfoDto> compileRuleSet(String name, {String? url}) => _call(
    'ruleSet.compile',
    (r) => RuleSetInfoDto.fromJson(_object(r)),
    params: {'name': name, 'url': ?url},
  );

  @override
  Future<RuleSetInfoDto> inspectRuleSet(String name, {String? url}) => _call(
    'ruleSet.inspect',
    (r) => RuleSetInfoDto.fromJson(_object(r)),
    params: {'name': name, 'url': ?url},
  );

  @override
  Future<void> updateGeo(String kind) =>
      _command('geo.update', params: {'type': kind});

  @override
  Stream<TrafficSample> watchTraffic({
    int? intervalMs,
    bool onlyProxy = false,
    bool changesOnly = false,
  }) {
    return client
        .watch<TrafficSample, TrafficSample>(
          'traffic.watch',
          params: {
            'intervalMs': ?intervalMs,
            'onlyProxy': onlyProxy,
            if (changesOnly) 'changesOnly': true,
          },
          decodeSnapshot: (r) => TrafficSample.fromJson(_object(r)),
          decodeEvent: TrafficSample.fromJson,
          maxBatchMs: 0,
        )
        .expand((frame) => [?frame.snapshot, ...frame.events]);
  }

  @override
  Future<void> resetTraffic() => _command('traffic.reset');

  @override
  Future<UsageBatch> takeUsage() =>
      _call('usage.take', (r) => UsageBatch.fromJson(_object(r)));

  @override
  Future<void> ackUsage(int id) => _command('usage.ack', params: {'id': id});

  @override
  Future<void> stopUsage() => _command('usage.stop');

  @override
  Stream<ConnectionUpdate> watchConnections({
    int? maxBatchMs,
    bool counters = true,
  }) {
    return client
        .watch<ConnectionSnapshot, ConnectionDelta>(
          'connection.watch',
          params: {if (!counters) 'counters': false},
          decodeSnapshot: (r) => ConnectionSnapshot.fromJson(_object(r)),
          decodeEvent: ConnectionDelta.fromJson,
          maxBatchMs: maxBatchMs,
        )
        .expand(
          (frame) => [
            if (frame.snapshot case final snapshot?) ConnectionsReset(snapshot),
            for (final delta in frame.events) ConnectionsChanged(delta),
          ],
        );
  }

  @override
  Future<void> closeConnections({List<int>? ids}) => _command(
    'connection.close',
    params: ids == null ? {'all': true} : {'ids': ids},
  );

  @override
  Future<void> resetNetwork() => _command('network.reset');

  @override
  Future<void> updateNetwork({
    List<String>? dnsServers,
    bool interfaceChanged = false,
  }) => _command(
    'network.update',
    params: {'dnsServers': ?dnsServers, 'interfaceChanged': interfaceChanged},
  );

  @override
  Future<void> clearDnsCache() => _command('dns.clearCache');

  @override
  Future<void> flushFakeIp() => _command('dns.flushFakeIp');

  @override
  Future<DnsQueryResultDto> queryDns(String name, {String? qtype}) => _call(
    'dns.query',
    (r) => DnsQueryResultDto.fromJson(_object(r)),
    params: {'name': name, 'qtype': ?qtype},
    timeout: const Duration(seconds: 10),
  );

  @override
  Stream<List<LogEntry>> watchLogs({LogLevel level = LogLevel.debug}) {
    return client
        .watch<Object?, LogEntry>(
          'log.watch',
          params: {'level': level.name},
          decodeEvent: LogEntry.fromJson,
        )
        .map((frame) => frame.events)
        .where((events) => events.isNotEmpty);
  }

  @override
  Stream<({List<DnsEntry> entries, int dropped})> watchDns() {
    return client
        .watch<Object?, DnsEntry>('dns.watch', decodeEvent: DnsEntry.fromJson)
        .where((frame) => frame.events.isNotEmpty || frame.dropped > 0)
        .map((frame) => (entries: frame.events, dropped: frame.dropped));
  }

  @override
  Stream<RouteStampDto> watchRoute() {
    return client
        .watch<RouteStampDto, RouteStampDto>(
          'route.watch',
          decodeSnapshot: (r) => RouteStampDto.fromJson(_object(r)),
          decodeEvent: RouteStampDto.fromJson,
        )
        .expand((frame) => [?frame.snapshot, ...frame.events]);
  }

  @override
  Stream<List<CoreEventDto>> watchEvents({
    bool delays = false,
    bool state = false,
  }) {
    return client
        .watch<Object?, CoreEventDto>(
          'events.watch',
          params: {'delays': delays, 'state': state},
          decodeEvent: CoreEventDto.fromJson,
        )
        .map(
          (frame) => [
            if (frame.resynced) const EventsResynced(),
            ...frame.events,
          ],
        )
        .where((events) => events.isNotEmpty);
  }

  @override
  Future<RouteCheckResult> checkRoutes(
    List<List<RouteHitDto>> routes, {
    Duration? timeout,
  }) => _call(
    'route.check',
    (r) => RouteCheckResult.fromJson(_object(r)),
    params: {
      'routes': [
        for (final route in routes) [for (final hit in route) hit.toJson()],
      ],
    },
    timeout: timeout,
  );

  @override
  Future<OutboundIp> outboundIp(
    String proxy,
    List<String> urls, {
    required int timeout,
    Duration? guard,
  }) => _call(
    'probe.outboundIp',
    (r) => OutboundIp.fromJson(_object(r)),
    params: {'proxy': proxy, 'urls': urls, 'timeout': timeout},
    timeout: guard,
  );

  @override
  Future<List<ServiceItem>> checkServices(
    String proxy,
    List<String> names, {
    required int timeout,
    Duration? guard,
  }) => _call(
    'probe.services',
    (r) => [
      for (final item in _object(r)['items'] as List)
        ServiceItem.fromJson(_object(item)),
    ],
    params: {'proxy': proxy, 'names': names, 'timeout': timeout},
    timeout: guard,
  );

  @override
  Future<JsonMap?> mitmCertificate() => _call(
    'mitm.certificate',
    (r) => _object(r)['certificate'] == null
        ? null
        : _object(_object(r)['certificate']),
  );

  @override
  Future<JsonMap> generateMitmCertificate() => _call(
    'mitm.generateCertificate',
    (r) => _object(_object(r)['certificate']),
  );

  @override
  Future<JsonMap> validateMitm(JsonMap config) =>
      _call('mitm.validate', (r) => _object(r), params: {'config': config});

  @override
  Future<String> issueMitmCertificate(String host) => _call(
    'mitm.issueCertificate',
    (r) => _object(r)['pem'] as String,
    params: {'host': host},
  );

  @override
  Future<Object?> runMitmScript(String name, {Duration? guard}) => _call(
    'mitm.runScript',
    _resultOrNull,
    params: {'name': name},
    timeout: guard,
  );

  @override
  Future<Object?> mitmExchanges(int connectionId) => _call(
    'mitm.exchanges',
    _resultOrNull,
    params: {'connection': connectionId},
  );

  @override
  Future<MitmQueryAnswer> mitmQuery({
    MitmFilter filter = const MitmFilter(),
    int? before,
    int? limit,
    int? since,
    bool facets = false,
    int? rateFrom,
  }) => _call(
    'mitm.query',
    (r) => MitmQueryAnswer.fromJson(_object(r)),
    params: {
      'filter': filter.toJson(),
      'before': ?before,
      'limit': ?limit,
      'since': ?since,
      if (facets) 'facets': true,
      'rateFrom': ?rateFrom,
    },
  );

  @override
  Future<Object?> mitmExchange(int id) =>
      _find<Object?>('mitm.exchange', _resultOrNull, params: {'id': id});

  @override
  Future<Object?> mitmBody(int id, {required bool response}) => _find<Object?>(
    'mitm.body',
    _resultOrNull,
    params: {'id': id, 'response': response},
  );

  @override
  Future<T> readMitmModule<T>(
    String text, {
    Map<String, String> arguments = const {},
    Map<String, String> attachments = const {},
    String language = '',
    required T Function(JsonMap answer) read,
  }) async {
    final mapped = await _call(
      'mitm.readModule',
      _carrying(read),
      params: {
        'text': text,
        'arguments': arguments,
        'attachments': attachments,
        'language': language,
      },
    );
    if (mapped.error case final error?) {
      return Future.error(error, mapped.stack);
    }
    return mapped.value as T;
  }

  /// Made outside an async body, whose frame the closure would carry; the
  /// stack goes back as text, which any isolate can send.
  static ({T? value, Object? error, StackTrace? stack}) Function(Object? result)
  _carrying<T>(T Function(JsonMap answer) read) => (result) {
    final answer = _object(result);
    try {
      return (value: read(answer), error: null, stack: null);
    } catch (error, stack) {
      return (
        value: null,
        error: error,
        stack: StackTrace.fromString('$stack'),
      );
    }
  };

  @override
  Future<JsonMap> mitmModuleStatus() =>
      _call('mitm.moduleStatus', (r) => _object(r));

  @override
  Future<void> fetchMitmModule({String? name}) =>
      _call('mitm.fetchModule', (_) {}, params: {'name': ?name});
}

Object? _resultOrNull(Object? result) => _object(result)['result'];
