import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/core/api/core_api.dart';
import 'package:fl_clash/core/api/core_client.dart';
import 'package:fl_clash/core/api/dto.dart';
import 'package:fl_clash/core/api/errors.dart';
import 'package:fl_clash/core/api/model_api.dart';
import 'package:fl_clash/core/api/rpc_core_api.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_channel.dart';

void main() {
  composePatchTests();
  late FakeFrameChannel channel;
  late RpcCoreApi api;

  setUp(() {
    channel = FakeFrameChannel();
    final client = CoreClient(channel);
    channel.sentListener = (message) {
      switch (message['method']) {
        case 'core.hello':
          channel.answerHello();
        case 'mitm.exchange':
          channel.answer(message['id'], {
            'result': {'id': 7},
          });
        case 'mitm.readModule':
          channel.answer(message['id'], {'format': 'surge'});
        case 'mitm.validate':
          channel.answer(message['id'], {
            'issues': {
              'hostname': [
                {'index': 0, 'kind': 'invalid', 'message': 'bad port'},
              ],
            },
            'views': {
              'hostname': [
                {
                  'index': 0,
                  'view': {
                    'type': 'hosts',
                    'entries': [
                      {'host': 'a.example.com', 'exclude': true},
                    ],
                  },
                },
              ],
              'url-rewrite': [
                {
                  'index': 1,
                  'view': {'type': 'fromALaterCore'},
                },
              ],
              'script': [
                {
                  'index': 0,
                  'view': {
                    'type': 'script',
                    'name': 'n',
                    'kind': 'httpResponse',
                    'path': 'n.js',
                    'pattern': '^https://a',
                    'requiresBody': true,
                    'binaryBody': false,
                    'timeoutMs': 10000,
                  },
                },
              ],
              'map-local': [
                {
                  'index': 0,
                  'view': {
                    'type': 'mapLocal',
                    'pattern': '^https://b',
                    'dataType': 'text',
                    'data': '{}',
                    'status': 200,
                    'headers': [
                      {'name': 'X-A', 'value': '1'},
                    ],
                    'contentType': 'application/json',
                  },
                },
              ],
            },
          });
        case 'rule.list':
          channel.answer(message['id'], {
            'rules': [
              {'type': 'DOMAIN', 'payload': 'a.test', 'target': 'Proxy'},
              {'type': 'MATCH', 'payload': '', 'target': 'DIRECT'},
            ],
          });
        case 'mitm.query':
          channel.answer(message['id'], {
            'capturing': true,
            'since': '2026-11-21T08:00:00Z',
            'version': 9,
            'oldest': 3,
            'held': 2,
            'matched': 1,
            'exchanges': [
              {
                'id': 4,
                'start': '2026-11-21T08:00:01Z',
                'duration': 12,
                'method': 'GET',
                'url': 'https://a.test/x',
                'status': 404,
                'request-size': 0,
                'response-size': 5,
                'host': 'a.test',
                'path': '/x',
                'status-class': '4xx',
                'kind': 'json',
                'action-kinds': ['header-rewrite', 'map-local'],
                'answer': 'map-local',
                'connection-id': 21,
                'app': {'process': 'curl'},
              },
            ],
            'next': 3,
            'unmatched': [2],
          });
        case 'core.init':
          channel.answer(message['id'], {});
        case 'config.apply':
          channel.answer(message['id'], {'warnings': <Object?>[]});
        case 'mitm.body':
          channel.fail(message['id'], {
            'code': -32000,
            'message': 'gone',
            'data': {'kind': 'not_found'},
          });
      }
    };
    channel.connect();
    api = RpcCoreApi(client);
    addTearDown(() async {
      await client.close();
      await channel.close();
    });
  });

  test('memory uses core.stats and maps the patched Rust response in bytes', () async {
    final fixture = jsonDecode(
      File('test/fixtures/core_rpc/memory_stats.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    var hostProcess = false;
    channel.sentListener = (message) {
      if (message['method'] == 'core.hello') channel.answerHello();
      if (message['method'] == 'core.stats') {
        channel.push({
          ...fixture,
          'id': message['id'],
          'result': {
            ...(fixture['result'] as Map<String, dynamic>),
            if (hostProcess) 'hostProcess': 'tunnel',
          },
        });
      }
    };
    // An ordinary Rust/desktop reply has no host metadata.
    expect((await api.stats()).hostProcess, CoreStatsProcess.unknown);
    hostProcess = true;
    expect((await api.stats()).hostProcess, CoreStatsProcess.tunnel);
    expect((await api.getMemoryStats()).rss, 48 * 1024 * 1024);
    expect(channel.calls('core.stats').length, 3);
    expect(channel.calls('core.memory'), isEmpty);
  });

  test('malformed stats do not decode to a successful zero sample', () async {
    channel.sentListener = (message) {
      if (message['method'] == 'core.hello') channel.answerHello();
      if (message['method'] == 'core.stats') {
        channel.answer(message['id'], {'tunRxPackets': 99});
      }
    };
    await expectLater(
      api.stats(),
      throwsA(isA<CoreMethodException>().having(
        (error) => error.code, 'code', 'invalid_response')),
    );
  });

  testWidgets('an unanswered stats call cancels after five seconds', (tester) async {
    final future = api.stats();
    final expectation = expectLater(future, throwsA(isA<TimeoutException>()));
    await tester.pump();
    final id = channel.lastCall('core.stats')['id'];
    await tester.pump(const Duration(seconds: 5));
    await expectation;
    expect(channel.lastCall(r'$/cancel')['params'], {'id': id});
  });

  test('an MITM answer reaches the caller without its envelope', () async {
    expect(await api.mitmExchange(7), {'id': 7});
  });

  test('a partly applied MITM line has both its issue and its view', () async {
    final check = await api.checkMitmRules(
      const MitmRules(
        hostname: ['-a.example.com, a.example.com:x'],
        urlRewrite: ['', 'later'],
        script: ['n'],
        mapLocal: ['b'],
      ),
    );

    expect(check.issues, {
      MitmList.hostname: {0: 'bad port'},
    });
    expect(check.views[MitmList.hostname], {
      0: const MitmLineView.hosts(
        entries: [MitmHostEntry(host: 'a.example.com', exclude: true)],
      ),
    });
    expect(check.views[MitmList.urlRewrite], isEmpty);
    expect(check.views[MitmList.script], {
      0: const MitmLineView.script(
        name: 'n',
        kind: 'httpResponse',
        path: 'n.js',
        pattern: '^https://a',
        requiresBody: true,
        timeoutMs: 10000,
      ),
    });
    expect(check.views[MitmList.mapLocal], {
      0: const MitmLineView.mapLocal(
        pattern: '^https://b',
        dataType: 'text',
        data: '{}',
        status: 200,
        headers: [MitmHeader(name: 'X-A', value: '1')],
        contentType: 'application/json',
      ),
    });
  });

  test('the rules in force read in match order', () async {
    final rules = await api.getRules();
    expect(rules.length, 2);
    expect(rules.holds(0, type: 'DOMAIN', payload: 'a.test'), isTrue);
    expect(rules.holds(1, type: 'DOMAIN', payload: 'a.test'), isFalse);
  });

  test(
    'a page of the HTTP capture reads as the request page wants it',
    () async {
      final page = await api.queryMitmExchanges(limit: 50);
      expect(page.capturing, isTrue);
      expect(page.since, DateTime.utc(2026, 11, 21, 8));
      expect(
        (page.version, page.oldest, page.held, page.matched),
        (9, 3, 2, 1),
      );
      expect(page.next, 3);
      expect(page.unmatched, [2]);
      final exchange = page.exchanges.single;
      expect(exchange.statusClass, '4xx');
      expect(exchange.kind, 'json');
      expect(exchange.actionKinds, ['header-rewrite', 'map-local']);
      expect(exchange.answer, 'map-local');
      expect(exchange.connectionId, 21);
      expect(exchange.app?.process, 'curl');
      expect(exchange.start, DateTime.utc(2026, 11, 21, 8, 0, 1));
    },
  );

  test('what reading a module throws reaches the caller as it is', () async {
    expect(
      await api.readMitmModule('', read: (answer) => answer['format']),
      'surge',
    );
    await expectLater(
      api.readMitmModule<Object?>(
        '',
        read: (_) => throw const FormatException('bad field'),
      ),
      throwsA(isA<FormatException>()),
    );
    try {
      await api.readMitmModule<Object?>('', read: (_) => _refuse());
      fail('the read did not throw');
    } on FormatException catch (_, stack) {
      expect('$stack', contains('_refuse'));
    }
  });

  test('an MITM record the Core has dropped reads as null', () async {
    expect(await api.mitmBody(7, response: true), isNull);
  });

  test('traffic samples go out as taken, with no batch window', () async {
    final subscription = api.watchTraffic(intervalMs: 1000).listen((_) {});
    await pumpEventQueue();
    expect(channel.lastCall('traffic.watch')['params'], {
      'intervalMs': 1000,
      'onlyProxy': false,
      'credit': 0,
      'maxBatchMs': 0,
    });
    await subscription.cancel();
  });

  test('a traffic watch of changes says so to the Core', () async {
    final subscription = api
        .watchTraffic(intervalMs: 1000, changesOnly: true)
        .listen((_) {});
    await pumpEventQueue();
    expect(
      channel.lastCall('traffic.watch')['params'],
      containsPair('changesOnly', true),
    );
    await subscription.cancel();
  });

  test('applyConfig resolves null profilePath against core.init home', () async {
    final home = await Directory.systemTemp.createTemp('flclash-home');
    addTearDown(() => home.delete(recursive: true));
    await api.init(home: home.path);
    await api.applyConfig(options: const CoreOptionsArg(testUrl: 'http://t'));
    final wholeParams =
        channel.lastCall('config.apply')['params']! as Map<String, Object?>;
    final wholeSource = wholeParams['source']! as Map<String, Object?>;
    final whole = wholeSource['whole']! as Map<String, Object?>;
    expect(whole['path'], '${home.path}${Platform.pathSeparator}config.yaml');

    await api.applyConfig(
      overlay: const {'mode': 'rule'},
      options: const CoreOptionsArg(testUrl: 'http://t'),
    );
    // Recipes are gone: the overlay is assembled into the whole file
    // and applied whole from the home's config.yaml.
    final assembledParams =
        channel.lastCall('config.apply')['params']! as Map<String, Object?>;
    final assembledSource =
        assembledParams['source']! as Map<String, Object?>;
    final assembled = assembledSource['whole']! as Map<String, Object?>;
    expect(
      assembled['path'],
      '${home.path}${Platform.pathSeparator}config.yaml',
    );
  });
}

void composePatchTests() {
  test('overlay replaces, rules prepend, groups append, controller drops', () {
    final assembled = assembleConfig(
      profile: {
        'mode': 'global',
        'external-controller': '127.0.0.1:9090',
        'secret': 'profile-secret',
        'proxies': [
          {'name': 'a', 'type': 'ss'},
        ],
        'proxy-groups': [
          {'name': 'Proxy', 'type': 'select'},
        ],
        'rules': ['MATCH,Proxy'],
        'listeners': [
          {'name': 'in', 'type': 'mixed', 'port': 7891},
        ],
      },
      overlay: {
        'mode': 'rule',
        'secret': '',
        'proxies': null,
        'rules': ['DOMAIN,youtube.com,流媒体'],
        'x-append-proxy-groups': [
          {'name': '流媒体', 'type': 'select', 'proxies': ['Proxy']},
        ],
      },
    );
    expect(assembled['mode'], 'rule');
    expect(assembled.containsKey('external-controller'), isFalse);
    expect(assembled['secret'], '');
    expect(assembled['proxies'], [
      {'name': 'a', 'type': 'ss'},
    ]);
    expect(assembled['rules'], ['DOMAIN,youtube.com,流媒体', 'MATCH,Proxy']);
    expect(assembled['proxy-groups'], [
      {'name': 'Proxy', 'type': 'select'},
      {'name': '流媒体', 'type': 'select', 'proxies': ['Proxy']},
    ]);
    expect(assembled.containsKey('x-append-proxy-groups'), isFalse);
    // The source restriction: a profile's own listeners never open.
    expect(assembled['listeners'], isEmpty);
  });

  test('assembly restricts inbounds and system keys', () {
    final assembled = assembleConfig(
      profile: {
        'tunnels': ['x'],
        'ss-config': 'a',
        'tuic-server': {'enable': true},
        'iptables': {'enable': true},
        'ntp': {'write-to-system': true},
        'tls': {'custom-certificates': ['c']},
        'compose': {'source': 'recipe'},
      },
    );
    expect(assembled['tunnels'], isEmpty);
    expect(assembled['ss-config'], '');
    expect(assembled['tuic-server'], {'enable': false});
    expect((assembled['iptables'] as Map)['enable'], isFalse);
    expect((assembled['ntp'] as Map)['write-to-system'], isFalse);
    expect(assembled.containsKey('tls'), isFalse);
    expect(assembled.containsKey('compose'), isFalse);
  });
}

Never _refuse() => throw const FormatException('bad field');
