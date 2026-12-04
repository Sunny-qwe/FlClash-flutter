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
    test('disabled means no rules at all', () {
      expect(
        buildOnDemandRules(enabled: false, excludeSSIDs: const ['Home']),
        isEmpty,
      );
    });

    test('enabled with no exclusions is a single connect rule', () {
      expect(
        buildOnDemandRules(enabled: true, excludeSSIDs: const []),
        [const OnDemandRuleSpec.connect()],
      );
    });

    test(
      'enabled with exclusions is one disconnect rule per SSID, then connect',
      () {
        expect(
          buildOnDemandRules(
            enabled: true,
            excludeSSIDs: const ['Home', 'Office Wi-Fi'],
          ),
          [
            const OnDemandRuleSpec.disconnect(['Home']),
            const OnDemandRuleSpec.disconnect(['Office Wi-Fi']),
            const OnDemandRuleSpec.connect(),
          ],
        );
      },
    );

    test('rule specs serialize to the Runner payload', () {
      expect(
        buildOnDemandRules(
          enabled: true,
          excludeSSIDs: const ['Home'],
        ).map((rule) => rule.toJson()).toList(),
        [
          {
            'kind': 'disconnect',
            'ssidMatch': ['Home'],
          },
          {'kind': 'connect'},
        ],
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
          excludeSSIDsProvider.overrideWith(
            () => _TestExcludeSSIDs(ssids),
          ),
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
            'ssidMatch': ['Home'],
          },
          {
            'kind': 'disconnect',
            'ssidMatch': ['Office'],
          },
          {'kind': 'connect'},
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
            'ssidMatch': ['Home'],
          },
          {
            'kind': 'disconnect',
            'ssidMatch': ['Office'],
          },
          {'kind': 'connect'},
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
