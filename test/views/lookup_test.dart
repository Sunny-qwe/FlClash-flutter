import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/lookup/lookup.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../helpers/core_mocks.dart';
import '../helpers/test_app.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<CoreMocks> pumpView(WidgetTester tester, {bool running = true}) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final mocks = coreMocks();
    final container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(mocks.controller),
        isStartProvider.overrideWithValue(running),
        groupsProvider.overrideWithValue(const <Group>[]),
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(child: LookupView()),
      ),
    );
    await tester.pump();
    return mocks;
  }

  testWidgets('stopped, it says to start first', (tester) async {
    await pumpView(tester, running: false);
    final l = currentAppLocalizations;

    expect(find.text(l.memoryCoreNotRunning), findsOneWidget);
    expect(find.text(l.lookupStoppedTip), findsOneWidget);
  });

  testWidgets('a domain shows its route and addresses', (tester) async {
    final mocks = await pumpView(tester);
    final l = currentAppLocalizations;
    when(() => mocks.api.matchRule('example.com', port: 443)).thenAnswer(
      (_) async => const RuleMatch(
        mode: Mode.rule,
        rule: NamedRule(
          rule: 'DOMAIN-SUFFIX',
          payload: 'example.com',
          index: 2,
        ),
        chains: ['DIRECT', 'group'],
        ip: '192.0.2.1',
        unknown: [
          NamedRule(
            rule: 'PROCESS-NAME',
            payload: 'app',
            index: 0,
            needs: [RuleNeed.process],
          ),
        ],
      ),
    );
    when(() => mocks.api.queryDns('example.com', qtype: 'A')).thenAnswer(
      (_) async => const DnsQueryResultDto(
        rcode: 0,
        truncated: false,
        answers: [
          DnsRecordDto(
            name: 'example.com',
            rtype: 1,
            ttl: 60,
            data: '192.0.2.1',
          ),
        ],
        authorities: [],
        additionals: [],
      ),
    );
    when(() => mocks.api.queryDns('example.com', qtype: 'AAAA')).thenAnswer(
      (_) async => const DnsQueryResultDto(
        rcode: 0,
        truncated: false,
        answers: [],
        authorities: [],
        additionals: [],
      ),
    );

    expect(find.text(l.lookupIdle), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'example.com');
    await tester.pump();
    await tester.tap(find.byTooltip(l.lookup));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    expect(find.text(l.direct), findsOneWidget);
    expect(find.text('DOMAIN-SUFFIX,example.com'), findsOneWidget);
    expect(find.text(l.connectionRuleIndex(3)), findsOneWidget);
    expect(find.text('group'), findsOneWidget);
    expect(find.text(l.lookupUnknown(1)), findsOneWidget);
    expect(find.text('192.0.2.1'), findsWidgets);
    expect(tester.takeException(), null);
  });

  testWidgets('what names no host is refused', (tester) async {
    await pumpView(tester);
    final l = currentAppLocalizations;

    await tester.enterText(find.byType(TextField), 'not a domain');
    await tester.pump();
    await tester.tap(find.byTooltip(l.lookup));
    await tester.pump();

    expect(find.text(l.lookupInvalid), findsOneWidget);
  });
}
