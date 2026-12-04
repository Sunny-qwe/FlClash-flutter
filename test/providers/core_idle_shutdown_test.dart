import 'dart:io';

import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/app_paths.dart';
import '../helpers/core_mocks.dart';

/// A [SetupAction] that records profile applies instead of running the real
/// setup (which needs a profile, patch config and the Core).
class _RecordingSetup extends SetupAction {
  var applyProfileCalls = 0;
  final running = <bool>[];

  @override
  Future<bool> setRunning(bool running, {bool initialize = false}) async {
    this.running.add(running);
    return true;
  }

  @override
  Future<bool> applyProfile({
    bool silence = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
  }) async {
    applyProfileCalls++;
    return true;
  }
}

void main() {
  group('CoreAction idle shutdown (v0.1.7)', () {
    late Directory root;
    late CoreMocks mocks;

    setUp(() async {
      root = Directory.systemTemp.createTempSync('core_idle_shutdown');
      addTearDown(() => root.deleteSync(recursive: true));
      await useAppPaths(root);
      // initGeo skips loading bundled assets when the files already exist.
      File('${root.path}/GEOIP.metadb').writeAsStringSync('');
      File('${root.path}/GEOSITE.dat').writeAsStringSync('');
      mocks = coreMocks();
      when(() => mocks.api.engineStatus()).thenAnswer(
        (_) async => const EngineStatus(state: EngineState.created),
      );
      when(() => mocks.api.capabilities()).thenAnswer(
        (_) async => const CapabilitiesInfo(
          implementation: 'test',
          version: '0',
          proxyTypes: [],
          transports: [],
          ruleTypes: [],
          ssPlugins: [],
          congestionControllers: [],
          features: Features(),
        ),
      );
      when(
        () => mocks.api.init(
          home: any(named: 'home'),
          sdkInt: any(named: 'sdkInt'),
        ),
      ).thenAnswer((_) async {});
      when(() => mocks.backend.restart()).thenAnswer(
        (_) async => const CoreLifecycleResult(
          revision: 0,
          outcome: CoreLifecycleOutcome.applied,
        ),
      );
      when(() => mocks.backend.stop()).thenAnswer(
        (_) async => const CoreLifecycleResult(
          revision: 0,
          outcome: CoreLifecycleOutcome.applied,
        ),
      );
    });

    ProviderContainer createContainer(_RecordingSetup setup) {
      final container = ProviderContainer(
        overrides: [
          coreHandlerProvider.overrideWithValue(mocks.controller),
          setupActionProvider.overrideWith(() => setup),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    /// Brings the container to "Core connected, app visible, VPN off" and
    /// enables the idle shutdown (which is iOS-only in production) with a
    /// short grace so the test does not wait 5 minutes.
    CoreAction startCore(ProviderContainer container) {
      final action = container.read(coreActionProvider.notifier);
      action.idleShutdownEnabled = true;
      action.idleShutdownGrace = const Duration(milliseconds: 100);
      container.read(coreStatusProvider.notifier).value = CoreStatus.connected;
      return action;
    }

    test('shuts the Core down after the grace period in the background',
        () async {
      final setup = _RecordingSetup();
      final container = createContainer(setup);
      startCore(container);

      container.read(appVisibleProvider.notifier).shown = false;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      verifyNever(() => mocks.backend.stop());

      await Future<void>.delayed(const Duration(milliseconds: 150));
      // The shutdown is the session close alone: the Core has no
      // engine.shutdown, and the RSS drop v0.1.7 measured came from this.
      verify(() => mocks.backend.stop()).called(1);
      expect(container.read(coreStatusProvider), CoreStatus.disconnected);
    });

    test('foreground before the grace period cancels the shutdown', () async {
      final setup = _RecordingSetup();
      final container = createContainer(setup);
      final action = startCore(container);
      // A wide grace for this test alone: the 50 ms foreground event must
      // beat the grace, and under a loaded suite the event loop can stall
      // past a 100 ms grace before the event is delivered, firing the
      // shutdown the test means to cancel.
      action.idleShutdownGrace = const Duration(milliseconds: 500);

      container.read(appVisibleProvider.notifier).shown = false;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      container.read(appVisibleProvider.notifier).shown = true;
      await Future<void>.delayed(const Duration(milliseconds: 200));

      verifyNever(() => mocks.backend.stop());
      expect(container.read(coreStatusProvider), CoreStatus.connected);
    });

    test('restart brings the Core back on foreground after a shutdown',
        () async {
      final setup = _RecordingSetup();
      final container = createContainer(setup);
      startCore(container);

      container.read(appVisibleProvider.notifier).shown = false;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(container.read(coreStatusProvider), CoreStatus.disconnected);

      container.read(appVisibleProvider.notifier).shown = true;
      await Future<void>.delayed(const Duration(milliseconds: 300));

      verify(() => mocks.backend.restart()).called(1);
      expect(setup.applyProfileCalls, 1);
      expect(container.read(coreStatusProvider), CoreStatus.connected);
    });

    test('does nothing while the VPN is on', () async {
      final setup = _RecordingSetup();
      final container = createContainer(setup);
      startCore(container);
      container.read(runTimeProvider.notifier).value = 1;

      container.read(appVisibleProvider.notifier).shown = false;
      await Future<void>.delayed(const Duration(milliseconds: 300));

      verifyNever(() => mocks.backend.stop());
      expect(container.read(coreStatusProvider), CoreStatus.connected);
    });
  });
}
