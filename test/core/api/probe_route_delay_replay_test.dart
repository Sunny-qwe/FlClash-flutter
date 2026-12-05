import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_clash/common/service_probe.dart';
import 'package:fl_clash/core/api/core_client.dart';
import 'package:fl_clash/core/api/rpc_core_api.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/outbound_ip.dart';
import 'package:fl_clash/providers/route_state.dart';
import 'package:fl_clash/providers/routed_probe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';

import '../../helpers/core_mocks.dart';
import 'fake_channel.dart';

// Protocol examples verified against core/UPSTREAM_REF. These are complete
// envelopes, not DTOs handed directly to the provider. See fixture README.
final _frames = jsonDecode(
  File('test/fixtures/core_rpc/probe_route_delay.json').readAsStringSync(),
) as Map<String, dynamic>;

void main() {
  late FakeFrameChannel channel;
  late CoreClient client;
  late RpcCoreApi api;

  void reply(String key, [Object? id]) {
    final frame = Map<String, Object?>.from(_frames[key] as Map);
    if (id != null) frame['id'] = id;
    channel.pushRaw(Uint8List.fromList(utf8.encode(jsonEncode(frame))));
  }

  setUp(() {
    channel = FakeFrameChannel()..connect();
    client = CoreClient(channel);
    api = RpcCoreApi(client);
  });

  tearDown(() async {
    await client.close();
    await channel.close();
  });

  test('route snapshot unblocks the IP probe and preserves its route stamp', () async {
    final backend = MockCoreBackend();
    when(() => backend.api).thenReturn(api);
    channel.sentListener = (message) {
      switch (message['method']) {
        case 'core.hello':
          channel.answerHello();
        case 'probe.outboundIp':
          reply('ip.result', message['id']);
        case 'route.check':
          reply('route.check', message['id']);
      }
    };
    final container = ProviderContainer(overrides: [
      safeModeProvider.overrideWithValue(false),
      initProvider.overrideWithBuild((_, _) => true),
      coreStatusProvider.overrideWithBuild((_, _) => CoreStatus.connected),
      coreHandlerProvider.overrideWithValue(CoreController.scoped(backend)),
    ]);
    addTearDown(container.dispose);
    container.listen(outboundIpProbeProvider, (_, _) {});
    final probe = container.read(outboundIpProbeProvider.notifier);
    probe.watch(routedOutbound);
    await pumpEventQueue();
    expect(channel.calls('route.watch'), hasLength(1));
    expect(channel.calls('probe.outboundIp'), isEmpty);
    expect(container.read(routeTrackerProvider).live, isFalse);

    reply('route.open', channel.lastCall('route.watch')['id']);
    await pumpEventQueue();
    final route = container.read(routeTrackerProvider);
    expect(route.live, isTrue);
    expect(route.synced, isTrue);
    expect(route.proxied, isTrue);
    final ask = channel.lastCall('probe.outboundIp')['params'] as Map;
    expect(ask['proxy'], routedOutbound);
    expect(ask['urls'], ipInfoSources.keys.toList());
    final entry = container.read(outboundIpProbeProvider).entryOf(routedOutbound);
    expect(entry.phase, ProbePhase.fresh);
    expect(entry.value?.ip, '203.0.113.7');
    expect(entry.value?.countryCode, 'SG');
    expect(entry.stamp?.coreEpoch, 1);
    expect(entry.stamp?.routeVersion, 2);
    expect(entry.stamp?.hits.single.host, 'www.cloudflare.com:443');
    expect(channel.lastCall(r'$/credit')['params'], {'sub': 7, 'n': 4});

    reply('route.event');
    await pumpEventQueue();
    expect(container.read(routeTrackerProvider).routeVersion, 3);
    expect(channel.calls('route.check'), hasLength(1));
    final verified = container.read(outboundIpProbeProvider).entryOf(routedOutbound);
    expect(verified.stamp?.routeVersion, 3);
    expect(verified.value?.ip, '203.0.113.7');
    expect(channel.calls('probe.outboundIp'), hasLength(1));
    probe.unwatch(routedOutbound);
  });

  test('delay.run without snapshot waits for data and closes on done', () async {
    var credited = false;
    channel.sentListener = (message) {
      switch (message['method']) {
        case 'core.hello':
          channel.answerHello();
        case 'delay.run':
          reply('delay.open', message['id']);
        case r'$/credit':
          if (!credited) {
            credited = true;
            expect(message['params'], {'sub': 8, 'n': 4});
            reply('delay.event');
          }
      }
    };
    final events = await api.runDelays(
      ['node-a', 'node-b'],
      url: 'https://www.gstatic.com/generate_204',
      timeout: 8000,
      concurrency: 2,
    ).toList();
    expect(events, hasLength(3));
    expect((events[0] as DelayRunResult).result.value, 126);
    expect((events[1] as DelayRunResult).result.value, -1);
    expect(events.last, isA<DelayRunDone>());
    expect(client.watchCount, 0);
    expect(channel.lastCall(r'$/cancel')['params'], {
      'id': channel.lastCall('delay.run')['id'],
    });
  });

  test('RPC error stays an error instead of decoding into an empty IP', () async {
    channel.sentListener = (message) {
      if (message['method'] == 'core.hello') channel.answerHello();
      if (message['method'] == 'probe.outboundIp') {
        reply('ip.error', message['id']);
      }
    };
    await expectLater(
      api.outboundIp('', ipInfoSources.keys.toList(), timeout: 6000),
      throwsA(isA<CoreMethodException>().having(
        (error) => error.code, 'kind', 'invalid_params',
      )),
    );
    expect(client.pendingCount, 0);
  });
}
