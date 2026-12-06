import 'dart:async';

import 'package:fl_clash/common/service_probe.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:mocktail/mocktail.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/outbound_ip.dart';
import 'package:fl_clash/providers/route_state.dart';
import 'package:fl_clash/providers/routed_probe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/core_mocks.dart';
import '../helpers/probe_dtos.dart';

final _answer = outboundIpOf(
  url: 'https://www.cloudflare.com/cdn-cgi/trace',
  body: 'ip=2.2.2.2\nloc=US\n',
  chains: const ['HK-01'],
);

void main() {
  late CoreMocks mocks;

  setUp(() => mocks = coreMocks());

  ProviderContainer build({bool proxied = true}) {
    final container = ProviderContainer(
      overrides: [
        routeTrackerProvider.overrideWithBuild(
          (_, _) => RouteState(
            coreEpoch: 1,
            routeVersion: 1,
            hostEpoch: 1,
            proxied: proxied,
            synced: true,
            live: true,
          ),
        ),
        coreHandlerProvider.overrideWithValue(mocks.controller),
      ],
    );
    addTearDown(container.dispose);
    container.listen(outboundIpProbeProvider, (_, _) {});
    return container;
  }

  late List<OutboundAsk> asks;

  setUp(() => asks = []);

  void answer(OutboundIp result) => stubOutboundIp(mocks.api, (ask) async {
    asks.add(ask);
    return result;
  });

  Future<OutboundAsk> asked() async {
    await pumpEventQueue();
    return asks.single;
  }

  test(
    'asks the Core for the address the current route exits through',
    () async {
      answer(_answer);
      final container = build();

      container.read(outboundIpProbeProvider.notifier).watch(routedOutbound);

      final params = await asked();
      expect(params.proxy, isEmpty);
      expect(params.urls, ipInfoSources.keys.toList());
      final entry = container
          .read(outboundIpProbeProvider)
          .entryOf(routedOutbound);
      expect(entry.phase, ProbePhase.fresh);
      expect(entry.value?.ip, '2.2.2.2');
    },
  );

  test('pins the direct outbound while the proxy is off', () async {
    answer(_answer);
    final container = build(proxied: false);

    container.read(outboundIpProbeProvider.notifier).watch(routedOutbound);

    expect((await asked()).proxy, directOutbound);
  });

  testWidgets('a tunnel Core switch replaces the direct IP via policy routing', (
    tester,
  ) async {
    final feeds = <StreamController<RouteStampDto>>[];
    when(() => mocks.api.watchRoute()).thenAnswer((_) {
      final feed = StreamController<RouteStampDto>();
      feeds.add(feed);
      return feed.stream;
    });
    stubOutboundIp(mocks.api, (ask) async {
      asks.add(ask);
      return outboundIpOf(
        url: 'https://www.cloudflare.com/cdn-cgi/trace',
        body: ask.proxy == directOutbound
            ? 'ip=61.242.155.211\nloc=CN\n'
            : 'ip=203.0.113.7\nloc=SG\n',
        chains: [ask.proxy == directOutbound ? directOutbound : 'VPN node'],
      );
    });
    final container = ProviderContainer(
      overrides: [
        safeModeProvider.overrideWithValue(false),
        initProvider.overrideWithBuild((_, _) => true),
        coreStatusProvider.overrideWithBuild((_, _) => CoreStatus.connected),
        coreHandlerProvider.overrideWithValue(mocks.controller),
      ],
    );
    addTearDown(() {
      container.dispose();
      for (final feed in feeds) {
        unawaited(feed.close());
      }
    });
    container.listen(outboundIpProbeProvider, (_, _) {});
    final probe = container.read(outboundIpProbeProvider.notifier);
    probe.watch(routedOutbound);
    feeds.single.add(const RouteStampDto(epoch: 1, version: 1));
    await tester.pump();
    expect(asks.single.proxy, directOutbound);
    expect(
      container.read(outboundIpProbeProvider).valueOf(routedOutbound)?.countryCode,
      'CN',
    );

    container.read(routeTrackerProvider.notifier).coreChanged();
    await tester.pump(const Duration(seconds: 10));
    // No request may use the old running=false while the extension's
    // first snapshot is still pending. Independent Core counters coincide.
    expect(asks, hasLength(1));
    expect(feeds.first.hasListener, isFalse);
    feeds.last.add(const RouteStampDto(epoch: 1, version: 1, running: true));
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    await tester.pump();
    expect(asks, hasLength(2));
    expect(asks.last.proxy, routedOutbound);
    expect(
      container.read(outboundIpProbeProvider).valueOf(routedOutbound),
      const IpInfo(ip: '203.0.113.7', countryCode: 'SG'),
    );

    container.read(routeTrackerProvider.notifier).coreChanged();
    feeds.last.add(const RouteStampDto(epoch: 1, version: 1));
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    await tester.pump();
    expect(asks.last.proxy, directOutbound);
    expect(
      container.read(outboundIpProbeProvider).valueOf(routedOutbound)?.countryCode,
      'CN',
    );
  });

  test('looks a node up through itself', () async {
    answer(_answer);
    final container = build();

    container.read(outboundIpProbeProvider.notifier).watch('HK-01');

    expect((await asked()).proxy, 'HK-01');
    expect(
      container.read(outboundIpProbeProvider).valueOf('HK-01')?.countryCode,
      'US',
    );
  });

  test('the routed answer fills in the node it left through', () async {
    answer(
      outboundIpOf(
        url: 'https://www.cloudflare.com/cdn-cgi/trace',
        body: 'ip=2.2.2.2\nloc=US\n',
        chains: const ['HK-01', 'Balance', 'Proxy'],
        hits: const [
          RouteHitDto(host: 'www.cloudflare.com:443', exit: 'Balance'),
        ],
        nodeHits: const [
          RouteHitDto(
            host: 'www.cloudflare.com:443',
            proxy: 'HK-01',
            exit: 'HK-01',
          ),
        ],
      ),
    );
    final container = build();
    final probe = container.read(outboundIpProbeProvider.notifier);

    probe.watch(routedOutbound);
    await pumpEventQueue();
    probe.watch('HK-01');
    await pumpEventQueue();

    verifyOutboundIp(mocks.api).called(1);
    final entry = container.read(outboundIpProbeProvider).entryOf('HK-01');
    expect(entry.phase, ProbePhase.fresh);
    expect(entry.value?.ip, '2.2.2.2');
    expect(entry.stamp?.hits, const [
      RouteHit(host: 'www.cloudflare.com:443', proxy: 'HK-01', exit: 'HK-01'),
    ]);
  });

  testWidgets('a pick re-probes a successful IP before route.watch catches up', (
    tester,
  ) async {
    answer(_answer);
    final container = build();
    final probe = container.read(outboundIpProbeProvider.notifier);
    probe.watch(routedOutbound);
    await tester.pump();
    expect(container.read(outboundIpProbeProvider).valueOf(routedOutbound)?.ip,
        '2.2.2.2');
    expect(container.read(outboundIpProbeProvider).valueOf('HK-01'), isNotNull);

    answer(outboundIpOf(
      url: 'https://www.cloudflare.com/cdn-cgi/trace',
      body: 'ip=198.51.100.9\nloc=JP\n',
      chains: const ['node-b'],
    ));
    container.read(routeTrackerProvider.notifier).markPicked();
    await tester.pump();
    // Both old routed and unwatched per-node answers are invalid now. No
    // route version change is needed, and the ordinary 30s throttle loses.
    expect(container.read(outboundIpProbeProvider).valueOf(routedOutbound),
        isNull);
    expect(container.read(outboundIpProbeProvider).valueOf('HK-01'), isNull);
    await tester.pump(const Duration(milliseconds: 301));
    await tester.pump();
    expect(asks, hasLength(2));
    expect(asks.last.proxy, routedOutbound);
    expect(container.read(outboundIpProbeProvider).valueOf(routedOutbound)?.ip,
        '198.51.100.9');
    expect(container.read(routeTrackerProvider).routeVersion, 1);
  });

  testWidgets('a pre-pick in-flight answer cannot revive the previous IP', (
    tester,
  ) async {
    final pending = <Completer<OutboundIp>>[];
    stubOutboundIp(mocks.api, (ask) {
      asks.add(ask);
      final result = Completer<OutboundIp>();
      pending.add(result);
      return result.future;
    });
    final container = build();
    final probe = container.read(outboundIpProbeProvider.notifier);
    probe.watch(routedOutbound);
    await tester.pump();
    container.read(routeTrackerProvider.notifier).markPicked();
    await tester.pump();
    pending.first.complete(_answer);
    await tester.pump();
    expect(container.read(outboundIpProbeProvider).isLoading(routedOutbound),
        isTrue);
    expect(container.read(outboundIpProbeProvider).valueOf('HK-01'), isNull);
    await tester.pump(const Duration(milliseconds: 301));
    expect(asks, hasLength(2));
    pending.last.complete(outboundIpOf(
      url: 'https://www.cloudflare.com/cdn-cgi/trace',
      body: 'ip=198.51.100.9\nloc=JP\n',
      chains: const ['node-b'],
    ));
    await tester.pump();
    expect(container.read(outboundIpProbeProvider).valueOf(routedOutbound)?.ip,
        '198.51.100.9');
  });

  test('a Core error is a failure until it is refreshed', () async {
    answer(outboundIpOf(error: 'timeout'));
    final container = build();
    final probe = container.read(outboundIpProbeProvider.notifier);

    probe.watch(routedOutbound);
    await pumpEventQueue();

    expect(
      container.read(outboundIpProbeProvider).entryOf(routedOutbound).phase,
      ProbePhase.failed,
    );
    verifyOutboundIp(mocks.api).called(1);

    probe.refresh([routedOutbound]);
    await pumpEventQueue();

    verifyOutboundIp(mocks.api).called(1);
  });
}
