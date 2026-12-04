import 'package:fl_clash/common/app_localizations.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/about.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../helpers/test_app.dart';

Future<void> _pumpAboutView(
  WidgetTester tester,
  ProviderContainer container,
) async {
  // The hero plus four link rows need a taller viewport than the default.
  tester.view.physicalSize = const Size(800, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: const TestApp(child: AboutView()),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  late ProviderContainer container;

  setUp(() {
    container = ProviderContainer();
    addTearDown(container.dispose);
    globalState.container = container;
    globalState.packageInfo = PackageInfo(
      appName: 'FlClash',
      packageName: 'com.follow.clash',
      version: '0.9.3',
      buildNumber: '1',
    );
    // The About page reads the app settings for its developer-mode tap.
    container.listen(appSettingProvider, (_, _) {});
  });

  testWidgets('the project link points at the renamed repository', (
    tester,
  ) async {
    await _pumpAboutView(tester, container);

    expect(
      find.text('github.com/Sunny-qwe/FlClash-flutter'),
      findsOneWidget,
    );
    expect(find.text('github.com/Sunny-qwe/concord-flutter'), findsNothing);

    await tester.tap(find.text(currentAppLocalizations.project));
    await tester.pumpAndSettle();

    // The confirm dialog shows the URL the tap opens.
    expect(
      find.text('https://github.com/Sunny-qwe/FlClash-flutter'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('the core link points at the renamed organization', (
    tester,
  ) async {
    await _pumpAboutView(tester, container);

    expect(find.text('github.com/concord-net/concord'), findsOneWidget);
    expect(find.text('github.com/chen08209/concord'), findsNothing);

    await tester.tap(find.text(currentAppLocalizations.core));
    await tester.pumpAndSettle();

    expect(
      find.text('https://github.com/concord-net/concord'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
