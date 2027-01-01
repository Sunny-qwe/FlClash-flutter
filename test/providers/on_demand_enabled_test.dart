import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/on_demand.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../helpers/preferences.dart';

class _TestExcludeSSIDs extends ExcludeSSIDs {
  _TestExcludeSSIDs(this._initial);

  final List<String> _initial;

  @override
  List<String> build() => _initial;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  group('buildOnDemandRules', () {
    test('disabled means no rules at all, pauses or not', () {
      expect(
        buildOnDemandRules(enabled: false, excludeSSIDs: const ['Home']),
        isEmpty,
      );
      expect(
        buildOnDemandRules(
          enabled: false,
          excludeSSIDs: const ['Home'],
          wifiPause: true,
          cellularPause: true,
        ),
        isEmpty,
      );
    });

    test(
      'enabled with no exclusions connects on Wi-Fi, cellular, then any',
      () {
        expect(buildOnDemandRules(enabled: true, excludeSSIDs: const []), [
          const OnDemandRuleSpec.connect(
            interfaceType: OnDemandInterfaceType.wifi,
          ),
          const OnDemandRuleSpec.connect(
            interfaceType: OnDemandInterfaceType.cellular,
          ),
          const OnDemandRuleSpec.connect(),
        ]);
      },
    );

    test('enabled with exclusions is one Wi-Fi disconnect per SSID first', () {
      expect(
        buildOnDemandRules(
          enabled: true,
          excludeSSIDs: const ['Home', 'Office Wi-Fi'],
        ),
        [
          const OnDemandRuleSpec.disconnect(['Home']),
          const OnDemandRuleSpec.disconnect(['Office Wi-Fi']),
          const OnDemandRuleSpec.connect(
            interfaceType: OnDemandInterfaceType.wifi,
          ),
          const OnDemandRuleSpec.connect(
            interfaceType: OnDemandInterfaceType.cellular,
          ),
          const OnDemandRuleSpec.connect(),
        ],
      );
    });

    test('wifiPause disconnects other Wi-Fi, cellular still connects', () {
      expect(
        buildOnDemandRules(
          enabled: true,
          excludeSSIDs: const ['Home'],
          wifiPause: true,
        ),
        [
          const OnDemandRuleSpec.disconnect(['Home']),
          const OnDemandRuleSpec.disconnect(
            [],
            interfaceType: OnDemandInterfaceType.wifi,
          ),
          const OnDemandRuleSpec.connect(
            interfaceType: OnDemandInterfaceType.cellular,
          ),
          const OnDemandRuleSpec.connect(),
        ],
      );
    });

    test('cellularPause disconnects cellular, Wi-Fi still connects', () {
      expect(
        buildOnDemandRules(
          enabled: true,
          excludeSSIDs: const [],
          cellularPause: true,
        ),
        [
          const OnDemandRuleSpec.connect(
            interfaceType: OnDemandInterfaceType.wifi,
          ),
          const OnDemandRuleSpec.disconnect(
            [],
            interfaceType: OnDemandInterfaceType.cellular,
          ),
          const OnDemandRuleSpec.connect(),
        ],
      );
    });

    test('both pauses disconnect both interfaces, fallback stays', () {
      expect(
        buildOnDemandRules(
          enabled: true,
          excludeSSIDs: const ['Home'],
          wifiPause: true,
          cellularPause: true,
        ),
        [
          const OnDemandRuleSpec.disconnect(['Home']),
          const OnDemandRuleSpec.disconnect(
            [],
            interfaceType: OnDemandInterfaceType.wifi,
          ),
          const OnDemandRuleSpec.disconnect(
            [],
            interfaceType: OnDemandInterfaceType.cellular,
          ),
          const OnDemandRuleSpec.connect(),
        ],
      );
    });

    test('rule specs serialize to the Runner payload', () {
      expect(
        buildOnDemandRules(
          enabled: true,
          excludeSSIDs: const ['Home'],
          cellularPause: true,
        ).map((rule) => rule.toJson()).toList(),
        [
          {
            'kind': 'disconnect',
            'interfaceType': 'wifi',
            'ssidMatch': ['Home'],
          },
          {'kind': 'connect', 'interfaceType': 'wifi'},
          // No ssidMatch key: nil matches every SSID on the Runner.
          {'kind': 'disconnect', 'interfaceType': 'cellular'},
          {'kind': 'connect', 'interfaceType': 'any'},
        ],
      );
    });

    test('interfaceType takes part in equality', () {
      expect(
        const OnDemandRuleSpec.connect(
          interfaceType: OnDemandInterfaceType.wifi,
        ),
        isNot(const OnDemandRuleSpec.connect()),
      );
      expect(
        const OnDemandRuleSpec.disconnect(
          [],
          interfaceType: OnDemandInterfaceType.cellular,
        ).hashCode,
        isNot(const OnDemandRuleSpec.disconnect([]).hashCode),
      );
    });
  });

  group('OnDemandEnabled', () {
    const serviceChannel = MethodChannel('$packageName/service');
    const appChannel = MethodChannel('$packageName/app');
    late ProviderContainer container;
    late List<MethodCall> calls;

    ProviderContainer createContainer(List<String> ssids) {
      return ProviderContainer(
        overrides: [
          excludeSSIDsProvider.overrideWith(() => _TestExcludeSSIDs(ssids)),
        ],
      );
    }

    Future<void> waitForCalls() async {
      // The exclude-list listener applies fire-and-forget; give the
      // mocked channel call a chance to land.
      for (var i = 0; i < 10 && calls.isEmpty; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    setUp(() {
      calls = [];
      messenger.setMockMethodCallHandler(serviceChannel, (call) async {
        calls.add(call);
        return true;
      });
    });

    tearDown(() {
      messenger.setMockMethodCallHandler(serviceChannel, null);
      messenger.setMockMethodCallHandler(appChannel, null);
      container.dispose();
    });

    test('restores the persisted enabled flag', () async {
      await mockPreferences({'onDemandEnabled': true});
      container = createContainer(const ['Home']);
      final notifier = container.read(onDemandEnabledProvider.notifier);
      await notifier.restoreFuture;

      expect(container.read(onDemandEnabledProvider), isTrue);
      // Restoring never (re-)applies: the rules already live on the
      // saved manager from when they were installed.
      expect(calls, isEmpty);
    });

    test('restores off when nothing was persisted', () async {
      await mockPreferences({});
      container = createContainer(const ['Home']);
      final notifier = container.read(onDemandEnabledProvider.notifier);
      await notifier.restoreFuture;

      expect(container.read(onDemandEnabledProvider), isFalse);
      expect(calls, isEmpty);
    });

    test('toggling on persists and installs the rules', () async {
      await mockPreferences({});
      container = createContainer(const ['Home', 'Office']);
      final notifier = container.read(onDemandEnabledProvider.notifier);
      await notifier.restoreFuture;

      await notifier.setEnabled(true);

      expect(container.read(onDemandEnabledProvider), isTrue);
      expect(
        (await SharedPreferences.getInstance()).getBool('onDemandEnabled'),
        isTrue,
      );
      expect(calls, hasLength(1));
      expect(calls.single.method, 'setOnDemand');
      expect(calls.single.arguments, {
        'enabled': true,
        'rules': [
          {
            'kind': 'disconnect',
            'interfaceType': 'wifi',
            'ssidMatch': ['Home'],
          },
          {
            'kind': 'disconnect',
            'interfaceType': 'wifi',
            'ssidMatch': ['Office'],
          },
          {'kind': 'connect', 'interfaceType': 'wifi'},
          {'kind': 'connect', 'interfaceType': 'cellular'},
          {'kind': 'connect', 'interfaceType': 'any'},
        ],
      });
    });

    test('toggling off clears the rules', () async {
      await mockPreferences({'onDemandEnabled': true});
      container = createContainer(const ['Home']);
      final notifier = container.read(onDemandEnabledProvider.notifier);
      await notifier.restoreFuture;
      expect(container.read(onDemandEnabledProvider), isTrue);
      calls.clear();

      await notifier.setEnabled(false);

      expect(container.read(onDemandEnabledProvider), isFalse);
      expect(
        (await SharedPreferences.getInstance()).getBool('onDemandEnabled'),
        isFalse,
      );
      expect(calls, hasLength(1));
      expect(calls.single.arguments, {'enabled': false, 'rules': []});
    });

    test('changing the exclude list while enabled re-applies', () async {
      await mockPreferences({'onDemandEnabled': true});
      container = createContainer(const ['Home']);
      final notifier = container.read(onDemandEnabledProvider.notifier);
      await notifier.restoreFuture;
      expect(calls, isEmpty);

      container
          .read(excludeSSIDsProvider.notifier)
          .update((_) => ['Home', 'Office']);
      await waitForCalls();

      expect(calls, hasLength(1));
      expect(calls.single.arguments, {
        'enabled': true,
        'rules': [
          {
            'kind': 'disconnect',
            'interfaceType': 'wifi',
            'ssidMatch': ['Home'],
          },
          {
            'kind': 'disconnect',
            'interfaceType': 'wifi',
            'ssidMatch': ['Office'],
          },
          {'kind': 'connect', 'interfaceType': 'wifi'},
          {'kind': 'connect', 'interfaceType': 'cellular'},
          {'kind': 'connect', 'interfaceType': 'any'},
        ],
      });
    });

    test('changing the exclude list while disabled applies nothing', () async {
      await mockPreferences({});
      container = createContainer(const ['Home']);
      final notifier = container.read(onDemandEnabledProvider.notifier);
      await notifier.restoreFuture;
      expect(container.read(onDemandEnabledProvider), isFalse);

      container
          .read(excludeSSIDsProvider.notifier)
          .update((_) => ['Home', 'Office']);
      await waitForCalls();

      expect(calls, isEmpty);
    });

    test('restores the persisted pause switches without applying', () async {
      await mockPreferences({
        'onDemandEnabled': true,
        'onDemandWifiPause': true,
        'onDemandCellularPause': true,
      });
      container = createContainer(const ['Home']);
      final notifier = container.read(onDemandEnabledProvider.notifier);
      await notifier.restoreFuture;
      await container.read(onDemandPauseProvider.notifier).restoreFuture;

      expect(container.read(onDemandEnabledProvider), isTrue);
      expect(container.read(onDemandPauseProvider), (
        wifiPause: true,
        cellularPause: true,
      ));
      // Restoring never (re-)applies, pause switches included: an
      // explicit stop may have suspended the rules on purpose.
      expect(calls, isEmpty);
    });

    test('enabling installs the persisted pause rules', () async {
      await mockPreferences({'onDemandCellularPause': true});
      container = createContainer(const ['Home']);
      final notifier = container.read(onDemandEnabledProvider.notifier);
      await notifier.restoreFuture;

      await notifier.setEnabled(true);

      expect(calls, hasLength(1));
      expect(calls.single.arguments, {
        'enabled': true,
        'rules': [
          {
            'kind': 'disconnect',
            'interfaceType': 'wifi',
            'ssidMatch': ['Home'],
          },
          {'kind': 'connect', 'interfaceType': 'wifi'},
          {'kind': 'disconnect', 'interfaceType': 'cellular'},
          {'kind': 'connect', 'interfaceType': 'any'},
        ],
      });
    });

    test('changing a pause switch while enabled re-applies', () async {
      await mockPreferences({'onDemandEnabled': true});
      container = createContainer(const ['Home']);
      final notifier = container.read(onDemandEnabledProvider.notifier);
      await notifier.restoreFuture;
      expect(calls, isEmpty);

      await container.read(onDemandPauseProvider.notifier).setWifiPause(true);
      await waitForCalls();

      expect(
        (await SharedPreferences.getInstance()).getBool('onDemandWifiPause'),
        isTrue,
      );
      expect(calls, hasLength(1));
      expect(calls.single.arguments, {
        'enabled': true,
        'rules': [
          {
            'kind': 'disconnect',
            'interfaceType': 'wifi',
            'ssidMatch': ['Home'],
          },
          {'kind': 'disconnect', 'interfaceType': 'wifi'},
          {'kind': 'connect', 'interfaceType': 'cellular'},
          {'kind': 'connect', 'interfaceType': 'any'},
        ],
      });
    });

    test('changing a pause switch while disabled only persists', () async {
      await mockPreferences({});
      container = createContainer(const ['Home']);
      final notifier = container.read(onDemandEnabledProvider.notifier);
      await notifier.restoreFuture;
      expect(container.read(onDemandEnabledProvider), isFalse);

      await container
          .read(onDemandPauseProvider.notifier)
          .setCellularPause(true);
      await waitForCalls();

      expect(container.read(onDemandPauseProvider), (
        wifiPause: false,
        cellularPause: true,
      ));
      expect(
        (await SharedPreferences.getInstance()).getBool(
          'onDemandCellularPause',
        ),
        isTrue,
      );
      expect(calls, isEmpty);
    });

    test('a missing Runner handler is a silent no-op, not a throw', () async {
      messenger.setMockMethodCallHandler(serviceChannel, null);
      await mockPreferences({});
      container = createContainer(const ['Home']);
      final notifier = container.read(onDemandEnabledProvider.notifier);
      await notifier.restoreFuture;

      // MissingPluginException inside the channel is swallowed; the
      // switch still flips and persists.
      await notifier.setEnabled(true);

      expect(container.read(onDemandEnabledProvider), isTrue);
    });
  });

  group('openIosAppSettings', () {
    const appChannel = MethodChannel('$packageName/app');

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(appChannel, null);
    });

    test('returns the Runner answer', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(appChannel, (call) async {
            expect(call.method, 'openAppSettings');
            return true;
          });

      expect(await openIosAppSettings(), isTrue);
    });

    test('returns false with no Runner handler', () async {
      expect(await openIosAppSettings(), isFalse);
    });
  });
}
