import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/config/dns.dart';
import 'package:fl_clash/views/config/dns_profile.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/test_app.dart';
import '../helpers/test_profiles.dart';

const _profileId = 1;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;

  Future<void> pumpView(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(
          () => TestProfiles([
            const Profile(
              id: _profileId,
              type: ProfileType.custom,
              autoUpdateDuration: Duration.zero,
            ),
          ]),
        ),
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;
    container
        .read(viewSizeProvider.notifier)
        .update((_) => const Size(1200, 1000));

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(child: ProfileDnsView(_profileId)),
      ),
    );
    await tester.pump();
  }

  ProfileOverrides overrides() =>
      container.read(profilesProvider).getProfile(_profileId)!.overrides;

  void setDns(Dns dns, Set<DnsOverrideKey> keys) {
    container
        .read(profilesProvider.notifier)
        .updateProfile(
          _profileId,
          (profile) => profile.copyWith.overrides(
            dns: dns,
            dnsOverrideKeys: keys,
          ),
        );
  }

  /// Opens the editor of the row titled [title], deletes every entry in
  /// it and saves.
  Future<void> clearEditor(WidgetTester tester, String title) async {
    final l = currentAppLocalizations;
    await tester.tap(find.text(title));
    await tester.pumpAndSettle();
    final entryCount = find.byType(Checkbox).evaluate().length;
    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    // Select-all toggles: with a single entry the checkbox above has
    // already selected everything, and tapping it would deselect all
    // and hide the delete action.
    if (entryCount > 1) {
      await tester.tap(find.byTooltip(l.selectAll));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.byTooltip(l.delete));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.delete).last);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(l.save));
    await tester.pumpAndSettle();
  }

  testWidgets('unset keys start from the baseline', (tester) async {
    await pumpView(tester);
    final l = currentAppLocalizations;

    expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
    expect(find.text('fake-ip'), findsOneWidget);
    expect(find.text(l.dnsSpecifiedDomains), findsOneWidget);
    expect(find.text(l.dnsOtherDomains), findsOneWidget);
    expect(
      find.text(l.itemsCount(baselineDns.nameserver.length)),
      findsOneWidget,
    );
    expect(find.text(l.dnsSpecifiedSeparately), findsOneWidget);
    expect(find.text(l.dnsDirectDomains), findsOneWidget);
    expect(find.text(l.dnsProxyServerDomains), findsOneWidget);
    expect(find.text(l.dnsServerDomains), findsOneWidget);
    expect(find.text(l.notSpecified), findsNWidgets(3));
    expect(find.text(l.advancedSettings), findsOneWidget);
    expect(overrides().dnsOverrideKeys, isEmpty);
    expect(tester.takeException(), null);
  });

  testWidgets('the switch and mode write their keys', (tester) async {
    await pumpView(tester);

    await tester.tap(find.byType(Switch));
    await tester.pump();
    expect(overrides().dnsOverrideKeys, {DnsOverrideKey.enable});
    expect(overrides().dns.enable, isFalse);
  });

  testWidgets('clearing the nameserver drops its key', (tester) async {
    await pumpView(tester);
    setDns(const Dns(nameserver: ['1.1.1.1']), {DnsOverrideKey.nameserver});
    await tester.pump();

    await clearEditor(
      tester,
      currentAppLocalizations.dnsOtherDomains,
    );

    expect(overrides().dnsOverrideKeys, isEmpty);
    expect(overrides().dns.nameserver, defaultDns.nameserver);
    expect(
      find.text(
        currentAppLocalizations.itemsCount(baselineDns.nameserver.length),
      ),
      findsOneWidget,
    );
  });

  testWidgets('clearing the policy drops its key', (tester) async {
    await pumpView(tester);
    setDns(
      const Dns(nameserverPolicy: {'+.example.com': '1.1.1.1'}),
      {DnsOverrideKey.nameserverPolicy},
    );
    await tester.pump();

    await clearEditor(
      tester,
      currentAppLocalizations.dnsSpecifiedDomains,
    );

    expect(overrides().dnsOverrideKeys, isEmpty);
    expect(overrides().dns.nameserverPolicy, isEmpty);
  });

  testWidgets('clearing the default nameserver drops its key', (
    tester,
  ) async {
    await pumpView(tester);
    setDns(
      const Dns(defaultNameserver: ['223.5.5.5']),
      {DnsOverrideKey.defaultNameserver},
    );
    await tester.pump();

    await clearEditor(tester, currentAppLocalizations.dnsServerDomains);

    expect(overrides().dnsOverrideKeys, isEmpty);
    expect(overrides().dns.defaultNameserver, defaultDns.defaultNameserver);
  });

  testWidgets('advanced opens the full profile DNS page', (tester) async {
    await pumpView(tester);
    setDns(const Dns(ipv6: true), {DnsOverrideKey.ipv6});
    await tester.pump();

    expect(
      find.text(currentAppLocalizations.settingsCount(1)),
      findsOneWidget,
    );
    await tester.tap(find.text(currentAppLocalizations.advancedSettings));
    await tester.pumpAndSettle();

    expect(find.byType(DnsView), findsOneWidget);
    expect(find.text('IPv6'), findsOneWidget);
  });
}
