import 'package:fl_clash/common/app_localizations.dart';
import 'package:fl_clash/common/cidr.dart';
import 'package:fl_clash/core/api/channels/method_channel_channel.dart';
import 'package:fl_clash/core/api/frame_channel.dart';
import 'package:fl_clash/core/ios/ios_backend.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/plugins/service.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/core_mocks.dart';
import '../helpers/test_profiles.dart';

/// Records `syncState` calls so the tests can see both the trigger and
/// the exact state the Runner derives `tunnel.json` from.
class _RecordingService implements Service {
  @override
  final SessionFrameChannel frames;

  _RecordingService({SessionFrameChannel? frames})
    : frames =
          frames ?? MethodChannelFrameChannel(const MethodChannel('test/tunnel'));

  final calls = <String>[];
  final syncedStates = <SharedState>[];

  @override
  Future<String> init() async {
    calls.add('init');
    return '';
  }

  @override
  Future<String> syncState(SharedState state) async {
    calls.add('syncState');
    syncedStates.add(state);
    return '';
  }

  @override
  Future<bool> shutdown() async {
    calls.add('shutdown');
    return true;
  }

  @override
  Future<bool> start() async {
    calls.add('start');
    return true;
  }

  @override
  Future<bool> stop() async {
    calls.add('stop');
    return true;
  }

  @override
  Future<DateTime?> getRunTime() async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    loadAppLocalizations(const Locale('en'));
  });

  ProviderContainer newContainer() => ProviderContainer(
    overrides: [profilesProvider.overrideWith(TestProfiles.new)],
  );

  group('tunnel.json content (v0.1.10, audit #2-#5)', () {
    late ProviderContainer container;

    setUp(() {
      container = newContainer();
    });

    tearDown(() {
      container.dispose();
    });

    test('vpnOptions carries MTU, congestion controller and both route '
        'lists', () async {
      container
          .read(patchClashConfigProvider.notifier)
          .update(
            (state) => state.copyWith(
              tun: state.tun.copyWith(
                mtu: 1400,
                congestionController: 'bbr',
                routeAddress: ['8.8.8.8/32', '10.0.0.0/8'],
                routeExcludeAddress: ['192.168.1.0/24'],
              ),
            ),
          );
      container
          .read(networkSettingProvider.notifier)
          .update((state) => state.copyWith(bypassPrivateRoute: true));

      final vpn = await container.read(vpnOptionsProvider.future);

      expect(vpn.mtu, 1400);
      expect(vpn.congestionController, 'bbr');
      // 8.8.8.8/32 survives; 10.0.0.0/8 is fully covered by the private
      // ranges bypassPrivateRoute adds. The v6 family names no block,
      // so wholeWhenEmpty fills the whole v6 space minus the v6 private
      // ranges (fc00::/7, fe80::/10, ff00::/8).
      expect(
        vpn.routeAddress,
        subtractCidrs(
          ['8.8.8.8/32', '10.0.0.0/8'],
          ['192.168.1.0/24', ...privateRouteAddress],
          wholeWhenEmpty: true,
        ),
      );
      expect(
        vpn.routeAddress.where((cidr) => !cidr.contains(':')).toList(),
        ['8.8.8.8/32'],
      );
      // Raw list: the private ranges stay out — the extension adds them
      // itself from bypassPrivateRoute.
      expect(vpn.routeExcludeAddress, ['192.168.1.0/24']);
      expect(vpn.bypassPrivateRoute, isTrue);
    });

    test('vpnOptions JSON has every key the Runner reads to build '
        'tunnel.json', () async {
      container
          .read(patchClashConfigProvider.notifier)
          .update(
            (state) => state.copyWith(
              tun: state.tun.copyWith(
                mtu: 1400,
                congestionController: 'bbr',
                routeAddress: ['8.8.8.8/32', '10.0.0.0/8'],
                routeExcludeAddress: ['192.168.1.0/24'],
              ),
            ),
          );

      final vpn = await container.read(vpnOptionsProvider.future);
      final json = vpn.toJson();
      // Key-for-key with PacketTunnelProvider.readTunnelSettings, which
      // reads "enabled" / "mtu" / "congestion-controller" /
      // "route-address" / "route-exclude-address" / "bypass-private-route"
      // / "ipv6" out of tunnel.json; the Runner's handleSyncState maps
      // the Dart names on the left to the reader names on the right:
      //   enable -> enabled, congestionController -> congestion-controller,
      //   routeAddress -> route-address,
      //   routeExcludeAddress -> route-exclude-address,
      //   bypassPrivateRoute -> bypass-private-route.
      expect(json['enable'], isTrue);
      expect(json['mtu'], 1400);
      expect(json['congestionController'], 'bbr');
      expect(
        (json['routeAddress'] as List)
            .where((cidr) => !(cidr as String).contains(':'))
            .toList(),
        ['8.8.8.8/32'],
      );
      expect(json['routeExcludeAddress'], ['192.168.1.0/24']);
      expect(json['bypassPrivateRoute'], isTrue);
      expect(json['ipv6'], isFalse);
    });

    test('defaults match the extension reader defaults', () async {
      final vpn = await container.read(vpnOptionsProvider.future);

      expect(vpn.mtu, 9000);
      expect(vpn.congestionController, 'cubic');
      expect(vpn.routeExcludeAddress, isEmpty);
      expect(vpn.bypassPrivateRoute, isTrue);
      // Empty user routes + wholeWhenEmpty: the whole address space
      // minus the private ranges (v4 incl. 0.0.0.0/8, 127/8, 224/4;
      // v6 fc00::/7, fe80::/10, ff00::/8), as explicit CIDR blocks.
      expect(
        vpn.routeAddress,
        subtractCidrs([], privateRouteAddress, wholeWhenEmpty: true),
      );
      final v4Routes =
          vpn.routeAddress.where((cidr) => !cidr.contains(':')).toList();
      expect(v4Routes.first, '1.0.0.0/8'); // 0.0.0.0/8 is a private range
      expect(v4Routes, isNot(contains('10.0.0.0/8')));
      final v6Routes =
          vpn.routeAddress.where((cidr) => cidr.contains(':')).toList();
      expect(v6Routes, isNotEmpty);
      expect(v6Routes, isNot(contains('fc00::/7')));
      expect(v6Routes, isNot(contains('fe80::/10')));
    });
  });

  group('tunnel.json writer trigger (CoreIos)', () {
    late ProviderContainer container;
    late _RecordingService service;
    late CoreIos ios;

    setUp(() {
      container = newContainer();
      globalState.container = container;
      service = _RecordingService();
      ios = CoreIos.scoped(service, api: MockCoreApi());
    });

    tearDown(() async {
      container.dispose();
      CoreIos.resetInstance();
      await service.frames.close();
    });

    Future<void> waitForSyncCount(int count) async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (service.syncedStates.length < count) {
        if (DateTime.now().isAfter(deadline)) {
          fail(
            'timed out waiting for $count syncState calls '
            '(got ${service.syncedStates.length})',
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    test('a tun edit after start re-syncs with the new values', () async {
      await ios.start();
      expect(service.calls, ['init', 'syncState']);

      container
          .read(patchClashConfigProvider.notifier)
          .update(
            (state) => state.copyWith(
              tun: state.tun.copyWith(
                mtu: 1400,
                congestionController: 'bbr',
                routeAddress: ['8.8.8.8/32'],
                routeExcludeAddress: ['192.168.1.0/24'],
              ),
            ),
          );
      await waitForSyncCount(2);

      expect(service.calls, ['init', 'syncState', 'syncState']);
      final synced = service.syncedStates.last.vpnOptions!;
      expect(synced.mtu, 1400);
      expect(synced.congestionController, 'bbr');
      expect(
        synced.routeAddress.where((cidr) => !cidr.contains(':')).toList(),
        ['8.8.8.8/32'],
      );
      expect(synced.routeExcludeAddress, ['192.168.1.0/24']);
      expect(synced.bypassPrivateRoute, isTrue);
    });

    test('an unrelated patch change does not re-sync', () async {
      await ios.start();
      expect(service.calls, ['init', 'syncState']);

      container
          .read(patchClashConfigProvider.notifier)
          .update((state) => state.copyWith(mode: Mode.global));
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(service.calls, ['init', 'syncState']);
    });
  });
}
