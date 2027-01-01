import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/common/yaml.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:path/path.dart' as p;

import 'core_api.dart';
import 'core_client.dart';
import 'dto.dart';
import 'errors.dart';
import 'lookup_dto.dart';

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
/// assembly appends these instead. The Swift extension's
/// TunnelBootSetup.assemble does the same.
const appendProxyGroupsKey = 'x-append-proxy-groups';

const _controllerKeys = [
  'external-controller',
  'external-controller-tls',
  'external-controller-unix',
  'external-controller-pipe',
  'secret',
];

/// The profile a host makes itself (concord 7305c410 removed recipes:
/// `config.compose` / `profile.preview` are gone, the host assembles
/// the whole file and applies it whole — the `concord-compose` crate
/// is the same assembly for Rust hosts). [overlay] over [profile]:
/// each key replaces its section, overlay rules are prepended,
/// `x-append-proxy-groups` is appended, the profile's own
/// controller/secret never survive, and the source's inbound/system
/// keys are restricted as the old compose source (`inbounds: false,
/// system: false`) restricted them. Mirrors the Swift extension's
/// TunnelBootSetup.assemble.
JsonMap assembleConfig({JsonMap? profile, JsonMap? overlay}) {
  final config = <String, Object?>{...?profile};
  config.remove('compose');
  final over = overlay ?? const <String, Object?>{};
  for (final key in _controllerKeys) {
    if (!over.containsKey(key)) config.remove(key);
  }
  for (final entry in over.entries) {
    // A null overlay value means "absent" (a light config nulls
    // proxies/proxy-groups/rule/sub-rules); replacing
    // with null would wipe the profile's own section.
    if (entry.key == 'rules' || entry.key == appendProxyGroupsKey) continue;
    if (entry.value == null) continue;
    config[entry.key] = entry.value;
  }
  final appended = over[appendProxyGroupsKey];
  if (appended is List && appended.isNotEmpty) {
    final groups = config['proxy-groups'];
    config['proxy-groups'] = [
      if (groups is List) ...groups,
      ...appended,
    ];
  }
  final rules = over['rules'];
  if (rules is List && rules.isNotEmpty) {
    final own = config['rules'];
    config['rules'] = [...rules, if (own is List) ...own];
  }
  _restrictSource(config);
  return config;
}

/// The old compose source restriction (`inbounds: false, system:
/// false` in concord-compose's `restrict_source`): a profile's own
/// listeners/servers/system effects never open on their own. Host
/// keys (tun.enable, controller, dns.listen) are the app's to set and
/// stay as assembled.
void _restrictSource(JsonMap config) {
  if (config.containsKey('listeners')) config['listeners'] = const [];
  if (config.containsKey('tunnels')) config['tunnels'] = const [];
  if (config.containsKey('ss-config')) config['ss-config'] = '';
  if (config.containsKey('vmess-config')) config['vmess-config'] = '';
  if (config['tuic-server'] is Map) {
    config['tuic-server'] = const {'enable': false};
  }
  final mesh = config['mesh'];
  if (mesh is Map && mesh['tailscale'] is Map) {
    (mesh['tailscale'] as Map).remove('inbound');
  }
  final iptables = config['iptables'];
  if (iptables is Map && iptables.containsKey('enable')) {
    iptables['enable'] = false;
  }
  final ntp = config['ntp'];
  if (ntp is Map && ntp.containsKey('write-to-system')) {
    ntp['write-to-system'] = false;
  }
  final tls = config['tls'];
  if (tls is Map) {
    tls.remove('custom-certificates');
    tls.remove('custom-certifactes');
    if (tls.isEmpty) config.remove('tls');
  }
}

/// A profile file parsed back into a map, or null when it cannot be
/// read as one (missing, encrypted, not a mapping).
Future<JsonMap?> readProfileMap(String path) async {
  try {
    final text = await File(path).readAsString();
    if (text.trim().isEmpty) return null;
    final parsed = loadPlainYaml(text);
    if (parsed is Map) {
      return parsed.map((key, value) => MapEntry(key.toString(), value));
    }
  } catch (_) {
    // The caller decides whether an unreadable profile is fatal.
  }
  return null;
}

List<OutboundRef> _outboundRefs(Object? section) => [
  if (section is List)
    for (final item in section)
      if (item is Map && item['name'] is String)
        OutboundRef(
          name: item['name'] as String,
          type: item['type']?.toString() ?? '',
        ),
];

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
  Future<void> logoutTailnet() => _command('mesh.logout', params: _tailnet);

  @override
  Future<void> loginTailnet({MeshLoginBy by = MeshLoginBy.link}) =>
      _command('mesh.login', params: {..._tailnet, 'by': by.name});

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
  @override
  Future<List<WarningInfo>> applyConfig({
    String? profilePath,
    JsonMap? overlay,
    Map<String, String> selection = const {},
    required CoreOptionsArg options,
    JsonMap? host,
  }) async {
    // Concord 7305c410 removed recipes: the host assembles the whole
    // profile itself (profile file + overlay) and applies the file
    // whole. A null profile and overlay applies the home's
    // config.yaml as it stands.
    final setup = <String, Object?>{
      'selection': selection,
      'options': options.toJson(),
      'host': ?host,
    };
    if (profilePath == null && overlay == null) {
      return _call(
        'config.apply',
        (r) => warningsOf(_object(r)),
        params: {
          'source': {
            'whole': {'path': _defaultConfigPath, ...setup},
          },
        },
      );
    }
    final profile = profilePath == null
        ? null
        : await readProfileMap(profilePath);
    if (profilePath != null && profile == null && overlay == null) {
      throw CoreMethodException(
        code: 'rejected',
        message: 'profile cannot be read: $profilePath',
        details: const {'kind': 'rejected'},
      );
    }
    final assembled = assembleConfig(profile: profile, overlay: overlay);
    final path = await _writeAssembled(assembled);
    return _call(
      'config.apply',
      (r) => warningsOf(_object(r)),
      params: {
        'source': {
          'whole': {'path': path, ...setup},
        },
      },
    );
  }

  /// The assembled config as the home's config.yaml (absolute path,
  /// as v0.1.82 resolved it), so the file the Core applies whole is
  /// the file the next start reads. A home that cannot be written
  /// (contract tests) falls back to a temp file.
  Future<String> _writeAssembled(JsonMap assembled) async {
    final text = yaml.encode(assembled);
    try {
      final file = File(_defaultConfigPath);
      await file.parent.create(recursive: true);
      await file.writeAsString(text, flush: true);
      return _defaultConfigPath;
    } on FileSystemException {
      final file = File(
        p.join(Directory.systemTemp.path, 'flclash-assembled-config.yaml'),
      );
      await file.writeAsString(text, flush: true);
      return file.path;
    }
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
  }) async {
    // Concord be7821a7 removed config.decrypt and the app has no age
    // decryptor of its own: fail with a clear message the import flow
    // can show, instead of a dead RPC's "method not found".
    throw const CoreMethodException(
      code: 'unsupported',
      message:
          'age-encrypted profiles are no longer supported by the core; '
          'decrypt the profile with an age tool and import the plaintext',
      details: {'kind': 'unsupported'},
    );
  }

  /// What [overlay] over the profile would make, assembled locally:
  /// concord 7305c410 removed `profile.preview`, so the host makes
  /// the profile itself and reads the names back out of it.
  @override
  Future<ProfilePreviewDto> previewProfile(
    String profilePath,
    JsonMap overlay, {
    bool document = false,
  }) async {
    final profile = await readProfileMap(profilePath);
    if (profile == null) {
      throw CoreMethodException(
        code: 'rejected',
        message: 'profile cannot be read: $profilePath',
        details: const {'kind': 'rejected'},
      );
    }
    final assembled = assembleConfig(profile: profile, overlay: overlay);
    final rules = assembled['rules'];
    return ProfilePreviewDto(
      proxies: _outboundRefs(assembled['proxies']),
      proxyGroups: _outboundRefs(assembled['proxy-groups']),
      rules: rules is List ? rules.length : 0,
      matchRules: [
        if (rules is List)
          for (final rule in rules)
            if (rule is String && rule.startsWith('MATCH,')) rule,
      ],
      document: document ? yaml.encode(assembled) : null,
    );
  }

  @override
  Future<ConfigReadOutput> readConfig(
    String profilePath, {
    String? outputFile,
  }) async {
    final config = await readProfileMap(profilePath);
    if (config == null) {
      throw CoreMethodException(
        code: 'rejected',
        message: 'profile cannot be read: $profilePath',
        details: const {'kind': 'rejected'},
      );
    }
    if (outputFile != null) {
      final document = yaml.encode(config);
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
  Future<ProfileInspect> inspectProfile(String profilePath) async {
    // Concord be7821a7 removed profile.inspect: the host reads the
    // profile itself, as previewProfile already does. The digest is a
    // local SHA-256 of the file bytes; it only feeds the setup md5,
    // so the first apply after upgrading re-applies once.
    final config = await readProfileMap(profilePath);
    if (config == null) {
      throw CoreMethodException(
        code: 'rejected',
        message: 'profile cannot be read: $profilePath',
        details: const {'kind': 'rejected'},
      );
    }
    final bytes = await File(profilePath).readAsBytes();
    final rules = config['rules'];
    int countOf(String key) {
      final section = config[key];
      return section is List ? section.length : 0;
    }

    return ProfileInspect(
      config: config,
      digest: crypto.sha256.convert(bytes).toString(),
      matchRules: [
        if (rules is List)
          for (final rule in rules)
            if (rule is String && rule.startsWith('MATCH,')) rule,
      ],
      proxies: countOf('proxies'),
      proxyGroups: countOf('proxy-groups'),
      rules: countOf('rules'),
    );
  }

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

  /// Concord 7305c410 removed `profile.clearEffect`: scripts run in
  /// the host now and keep no core-side effect to clear.
  @override
  Future<void> clearEffect(int profileId) async {}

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
  Future<List<JsonMap>> convertSubscription(String profilePath) async {
    // Concord be7821a7 removed convert.subscription: decode the
    // share-link lines through convert.decodeLinks and flatten.
    final text = await File(profilePath).readAsString();
    final lines = [
      for (final line in text.split('\n'))
        if (line.trim().isNotEmpty) line.trim(),
    ];
    if (lines.isEmpty) return const [];
    final results = await decodeLinks(lines);
    return [for (final proxies in results) ...proxies];
  }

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
      // Not a core RPC any more (be7821a7): the Runner intercepts this
      // while the tunnel is up and calls the controller's
      // GET /providers/proxies/{name}/healthcheck; tunnel-down it
      // reaches the in-app core and fails as an unknown method.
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
  Future<RuleMatch> matchRule(String host, {required int port}) => _call(
    'rule.match',
    (r) => RuleMatch.fromJson(_object(r)),
    params: {'host': host, 'port': port},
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
  }) => _call(
    'mitm.query',
    (r) => MitmQueryAnswer.fromJson(_object(r)),
    params: {
      'filter': filter.toJson(),
      'before': ?before,
      'limit': ?limit,
      'since': ?since,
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
    String systemVersion = '',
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
        'systemVersion': systemVersion,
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
