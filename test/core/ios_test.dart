import 'dart:async';

import 'package:fl_clash/common/app_localizations.dart';
import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/core/api/channels/method_channel_channel.dart';
import 'package:fl_clash/core/api/errors.dart';
import 'package:fl_clash/core/api/frame_channel.dart';
import 'package:fl_clash/core/desktop/model.dart';
import 'package:fl_clash/core/ios/ios_backend.dart';
import 'package:fl_clash/core/ios/ios_frames.dart';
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

class _FakeService implements Service {
  @override
  final SessionFrameChannel frames;

  _FakeService({SessionFrameChannel? frames})
    : frames =
          frames ?? MethodChannelFrameChannel(const MethodChannel('test/ios'));

  final calls = <String>[];

  final framesLive = <String, bool>{};

  void _record(String call) {
    calls.add(call);
    framesLive[call] = frames.generation != null;
  }

  String initError = '';
  String syncError = '';
  Exception? syncException;
  bool shutdownResult = true;
  bool startResult = true;
  bool stopResult = true;

  Completer<void>? initGate;

  @override
  Future<String> init() async {
    _record('init');
    await initGate?.future;
    return initError;
  }

  @override
  Future<String> syncState(SharedState state) async {
    _record('syncState');
    if (syncException case final exception?) {
      throw exception;
    }
    return syncError;
  }

  @override
  Future<bool> shutdown() async {
    _record('shutdown');
    return shutdownResult;
  }

  @override
  Future<bool> start() async {
    _record('start');
    return startResult;
  }

  @override
  Future<bool> stop() async {
    _record('stop');
    return stopResult;
  }

  @override
  Future<DateTime?> getRunTime() async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late _FakeService service;
  late MockCoreApi api;
  late CoreIos ios;

  setUpAll(() async {
    loadAppLocalizations(const Locale('en'));
  });

  setUp(() {
    container = ProviderContainer(
      overrides: [profilesProvider.overrideWith(TestProfiles.new)],
    );
    globalState.container = container;
    service = _FakeService();
    api = MockCoreApi();
    ios = CoreIos.scoped(service, api: api);
  });

  tearDown(() async {
    container.dispose();
    CoreIos.resetInstance();
    await service.frames.close();
  });

  test('exposes the API it was given', () {
    expect(ios.api, same(api));
  });

  group('crashes', () {
    test('reports a session that ends while connected', () async {
      await ios.start();
      final reasons = <String>[];
      final subscription = ios.crashes.listen(reasons.add);

      service.frames.disconnect(StateError('gone'));
      await Future<void>.delayed(Duration.zero);

      expect(reasons, [
        'The app lost its connection to the core: Bad state: gone',
      ]);
      await subscription.cancel();
    });

    test('stays quiet when the backend itself stops the session', () async {
      await ios.start();
      final reasons = <String>[];
      final subscription = ios.crashes.listen(reasons.add);

      await ios.stop();
      await Future<void>.delayed(Duration.zero);

      expect(reasons, isEmpty);
      await subscription.cancel();
    });
  });

  group('start', () {
    test('initializes, connects the frames and syncs shared state', () async {
      final result = await ios.start();

      expect(result.outcome, CoreLifecycleOutcome.applied);
      expect(result.revision, 1);
      expect(service.calls, ['init', 'syncState']);
      expect(service.framesLive, {'init': false, 'syncState': true});
      expect(service.frames.generation, isNotNull);
    });

    test('coalesces a second start while already connected', () async {
      await ios.start();
      service.calls.clear();

      final result = await ios.start();

      expect(result.outcome, CoreLifecycleOutcome.coalesced);
      expect(result.revision, 2);
      expect(service.calls, isEmpty);
    });

    test('an initialization error leaves the backend unconnected', () async {
      service.initError = 'init boom';

      await expectLater(
        ios.start(),
        throwsA(
          isA<StateError>().having((e) => e.message, 'message', 'init boom'),
        ),
      );
      expect(service.calls, ['init']);
      expect(service.frames.generation, isNull);

      service.initError = '';
      final retry = await ios.start();
      expect(retry.outcome, CoreLifecycleOutcome.applied);
    });

    test('a sync error disconnects, shuts the service down and '
        'reopens the gate', () async {
      service.syncError = 'sync boom';

      await expectLater(
        ios.start(),
        throwsA(
          isA<StateError>().having((e) => e.message, 'message', 'sync boom'),
        ),
      );
      expect(service.calls, ['init', 'syncState', 'shutdown']);
      expect(service.framesLive['shutdown'], isFalse);
      expect(service.frames.generation, isNull);

      service.syncError = '';
      service.calls.clear();
      final retry = await ios.start();

      expect(retry.outcome, CoreLifecycleOutcome.applied);
      expect(service.calls, ['init', 'syncState']);
    });
  });

  group('stop', () {
    test('disconnects the frames then shuts the service down', () async {
      await ios.start();
      service.calls.clear();

      final result = await ios.stop();

      expect(result.outcome, CoreLifecycleOutcome.applied);
      expect(service.calls, ['shutdown']);
      expect(service.framesLive['shutdown'], isFalse);
      expect(service.frames.generation, isNull);
    });

    test('coalesces a stop while not connected', () async {
      final result = await ios.stop();

      expect(result.outcome, CoreLifecycleOutcome.coalesced);
      expect(service.calls, isEmpty);
    });

    test('a service that refuses to shut down throws', () async {
      await ios.start();
      service.shutdownResult = false;

      await expectLater(
        ios.stop(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'iOS Core service shutdown failed',
          ),
        ),
      );
    });
  });

  group('listeners', () {
    test('startListener starts the tunnel', () async {
      await ios.startListener();

      expect(service.calls, ['start']);
    });

    test('startListener throws when the tunnel refuses', () async {
      service.startResult = false;

      await expectLater(
        ios.startListener(),
        throwsA(
          isA<CoreMethodException>()
              .having((e) => e.code, 'code', 'service_refused')
              .having(
                (e) => e.message,
                'message',
                'The iOS tunnel did not start',
              ),
        ),
      );
    });

    group('on-demand re-arm', () {
      const serviceChannel = MethodChannel('$packageName/service');
      late TestDefaultBinaryMessenger messenger;
      final calls = <MethodCall>[];

      setUp(() {
        messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(serviceChannel, (call) async {
          calls.add(call);
          return true;
        });
      });

      tearDown(() {
        messenger.setMockMethodCallHandler(serviceChannel, null);
        calls.clear();
      });

      test('re-applies the standing rules when the switch is on', () async {
        // Excludes first: the exclude-list listener only applies while
        // enabled, so setting the switch after keeps this to one call.
        container.read(excludeSSIDsProvider.notifier).state = ['HomeWifi'];
        container.read(onDemandEnabledProvider.notifier).state = true;

        await ios.startListener();

        expect(service.calls, ['start']);
        expect(calls.single.method, 'setOnDemand');
        expect(calls.single.arguments['enabled'], isTrue);
        expect(calls.single.arguments['rules'], [
          {
            'kind': 'disconnect',
            'interfaceType': 'wifi',
            'ssidMatch': ['HomeWifi'],
          },
          {'kind': 'connect', 'interfaceType': 'wifi'},
          {'kind': 'connect', 'interfaceType': 'cellular'},
          {'kind': 'connect', 'interfaceType': 'any'},
        ]);
      });

      test('sends nothing when On-Demand is off', () async {
        await ios.startListener();

        expect(service.calls, ['start']);
        expect(calls, isEmpty);
      });

      test('a refused start never re-applies', () async {
        container.read(onDemandEnabledProvider.notifier).state = true;
        service.startResult = false;

        await expectLater(
          ios.startListener(),
          throwsA(isA<CoreMethodException>()),
        );
        expect(calls, isEmpty);
      });
    });

    test('stopListener stops the tunnel', () async {
      await ios.stopListener();

      expect(service.calls, ['stop']);
    });

    test('stopListener throws when the tunnel refuses', () async {
      service.stopResult = false;

      await expectLater(
        ios.stopListener(),
        throwsA(
          isA<CoreMethodException>()
              .having((e) => e.code, 'code', 'service_refused')
              .having(
                (e) => e.message,
                'message',
                'The iOS tunnel did not stop',
              ),
        ),
      );
    });
  });

  group('service event dispatch', () {
    late Service service;
    late StreamSubscription<Uint8List> subscription;
    final received = <Uint8List>[];
    late SessionFrameChannel Function(
      MethodChannel coreChannel, {
      void Function(int session)? onSession,
    })
    previousFactory;

    setUp(() {
      previousFactory = Service.framesFactory;
      Service.resetInstance();
      Service.framesFactory = (core, {onSession}) => IosFrameChannel(core);
      service = Service();
      subscription = service.frames.frames.listen(received.add);
    });

    tearDown(() async {
      await subscription.cancel();
      await service.frames.close();
      Service.resetInstance();
      Service.framesFactory = previousFactory;
    });

    test('an event call reaches the iOS frame channel', () async {
      const codec = StandardMethodCodec();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      await messenger.handlePlatformMessage(
        '$packageName/service',
        codec.encodeMethodCall(
          MethodCall('event', Uint8List.fromList([1, 2, 3])),
        ),
        (_) {},
      );
      await messenger.handlePlatformMessage(
        '$packageName/service',
        codec.encodeMethodCall(MethodCall('event', Uint8List.fromList([4]))),
        (_) {},
      );
      await pumpEventQueue();

      expect(received, [
        [1, 2, 3],
        [4],
      ]);
    });
  });

  group('close', () {
    test('a start after close errors', () async {
      await ios.close();

      await expectLater(ios.start(), throwsStateError);
    });

    test('close stops a connected session', () async {
      await ios.start();
      service.calls.clear();

      final result = await ios.close();

      expect(result.outcome, CoreLifecycleOutcome.applied);
      expect(service.calls, ['shutdown']);
      expect(service.frames.generation, isNull);
    });
  });
}
