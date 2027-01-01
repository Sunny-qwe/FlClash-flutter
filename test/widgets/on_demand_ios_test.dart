import 'dart:async';

import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/plugins/wifi_ssid.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/on_demand.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/config/on_demand.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/preferences.dart';
import '../helpers/test_app.dart';

class _TestExcludeSSIDs extends ExcludeSSIDs {
  _TestExcludeSSIDs(this._initial);

  final List<String> _initial;

  @override
  List<String> build() => _initial;
}

class _TestLocationPermissions extends LocationPermissions {
  _TestLocationPermissions(this._initial);

  final WifiSsidPermission _initial;

  @override
  WifiSsidPermission build() => _initial;
}

class _TestBatteryOptimizationIgnored extends BatteryOptimizationIgnored {
  _TestBatteryOptimizationIgnored(this._initial);

  final bool _initial;

  @override
  Stream<bool> build() => Stream.value(_initial);
}

void main() {
  setUpAll(() {
    wifiSsidManager.resetForTesting(const AndroidWifiSsidHost());
  });

  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  group('OnDemandView on iOS', () {
    const serviceChannel = MethodChannel('$packageName/service');
    const appChannel = MethodChannel('$packageName/app');
    late ProviderContainer container;
    late List<MethodCall> calls;

    Future<void> pumpView(
      WidgetTester tester, {
      List<String> ssids = const [],
      WifiSsidPermission permission = WifiSsidPermission.denied,
      bool isIOS = true,
      Size size = const Size(1400, 1000),
    }) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      container = ProviderContainer(
        overrides: [
          excludeSSIDsProvider.overrideWith(() => _TestExcludeSSIDs(ssids)),
          locationPermissionsProvider.overrideWith(
            () => _TestLocationPermissions(permission),
          ),
          batteryOptimizationIgnoredProvider.overrideWith(
            () => _TestBatteryOptimizationIgnored(false),
          ),
          isStartProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      globalState.container = container;

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: TestApp(child: OnDemandView(isIOS: isIOS)),
        ),
      );
      await tester.pumpAndSettle();
    }

    setUp(() {
      calls = [];
      messenger.setMockMethodCallHandler(serviceChannel, (call) async {
        calls.add(call);
        return true;
      });
      messenger.setMockMethodCallHandler(appChannel, (call) async {
        calls.add(call);
        return true;
      });
    });

    tearDown(() {
      messenger.setMockMethodCallHandler(serviceChannel, null);
      messenger.setMockMethodCallHandler(appChannel, null);
    });

    testWidgets('shows the enable and pause switches only on iOS', (
      tester,
    ) async {
      await mockPreferences({});
      await pumpView(tester, isIOS: true);

      expect(find.byType(Switch), findsNWidgets(3));
      expect(find.text('其他 Wi-Fi 暂停'), findsOneWidget);
      expect(find.text('蜂窝网络暂停'), findsOneWidget);
    });

    testWidgets('no enable or pause switches off iOS', (tester) async {
      await mockPreferences({});
      await pumpView(tester, isIOS: false);

      expect(find.byType(Switch), findsNothing);
      expect(find.text('其他 Wi-Fi 暂停'), findsNothing);
      expect(find.text('蜂窝网络暂停'), findsNothing);
    });

    testWidgets('the switch restores on from the persisted flag', (
      tester,
    ) async {
      await mockPreferences({'onDemandEnabled': true});
      await pumpView(tester);

      expect(tester.widget<Switch>(find.byType(Switch).first).value, isTrue);
    });

    testWidgets('toggling the switch installs the system rules', (
      tester,
    ) async {
      await mockPreferences({});
      await pumpView(tester, ssids: ['Home']);

      expect(tester.widget<Switch>(find.byType(Switch).first).value, isFalse);

      await tester.tap(find.byType(Switch).first);
      await tester.pumpAndSettle();

      expect(tester.widget<Switch>(find.byType(Switch).first).value, isTrue);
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
          {'kind': 'connect', 'interfaceType': 'wifi'},
          {'kind': 'connect', 'interfaceType': 'cellular'},
          {'kind': 'connect', 'interfaceType': 'any'},
        ],
      });
    });

    testWidgets('toggling a pause switch while enabled re-installs', (
      tester,
    ) async {
      await mockPreferences({'onDemandEnabled': true});
      await pumpView(tester, ssids: ['Home']);
      calls.clear();

      // Second switch is 其他 Wi-Fi 暂停.
      await tester.tap(find.byType(Switch).at(1));
      await tester.pumpAndSettle();

      expect(tester.widget<Switch>(find.byType(Switch).at(1)).value, isTrue);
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
          {'kind': 'disconnect', 'interfaceType': 'wifi'},
          {'kind': 'connect', 'interfaceType': 'cellular'},
          {'kind': 'connect', 'interfaceType': 'any'},
        ],
      });
    });

    testWidgets('the location prerequisite is shown on iOS', (tester) async {
      await mockPreferences({});
      await pumpView(tester, permission: WifiSsidPermission.denied);

      expect(find.bySemanticsLabel('Tap to authorize'), findsOneWidget);
    });

    testWidgets('the location prerequisite reflects a grant on iOS', (
      tester,
    ) async {
      await mockPreferences({});
      await pumpView(tester, permission: WifiSsidPermission.granted);

      expect(find.bySemanticsLabel('Authorized'), findsOneWidget);
      expect(find.bySemanticsLabel('Tap to authorize'), findsNothing);
    });
  });
}
