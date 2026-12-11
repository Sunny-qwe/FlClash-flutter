import 'package:drift/native.dart';
import 'package:fl_clash/database/database.dart' as db;
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/module_reads.dart';
import '../helpers/test_profiles.dart';

void main() {
  late db.Database testDatabase;

  setUp(() {
    testDatabase = db.Database(NativeDatabase.memory());
    db.database = testDatabase;
  });

  tearDown(() async {
    await testDatabase.close();
  });

  testWidgets('a custom setup disposed before its queries return resolves', (
    tester,
  ) async {
    const profile = Profile(
      id: 1,
      label: 'Home',
      type: ProfileType.custom,
      autoUpdateDuration: Duration.zero,
    );
    const subscription = Profile(
      id: 2,
      label: 'Sub',
      type: ProfileType.url,
      url: 'https://example.com/sub',
      autoUpdateDuration: Duration.zero,
    );
    final container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(
          () => TestProfiles([profile, subscription]),
        ),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const SizedBox.shrink(),
      ),
    );

    final state = await container.read(setupStateProvider(profile.id).future);

    expect(state.profileType, ProfileType.custom);
    expect(state.profileProviders, {'Sub': subscription.id});
  });

  testWidgets('a custom setup leaves the extension out but keeps its exits', (
    tester,
  ) async {
    const profile = Profile(
      id: 1,
      type: ProfileType.custom,
      autoUpdateDuration: Duration.zero,
      scriptId: 5,
      exitTargets: {'PROXY': 'Proxy'},
    );
    await testDatabase.profilesDao.putAll([profile.toCompanion()]);
    await testDatabase.scripts.put(
      Script(
        id: 5,
        label: 'Script',
        lastUpdateTime: DateTime(2026),
      ).toCompanion(),
    );
    await testDatabase.rulesDao.putRule(
      Rule.parse('DOMAIN,global.com,DIRECT', id: 10),
    );
    await testDatabase.rulesDao.putRule(
      Rule.parse('DOMAIN,own.com,DIRECT', id: 11),
      profileId: profile.id,
    );
    final container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(() => TestProfiles([profile])),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const SizedBox.shrink(),
      ),
    );

    final state = await container.read(setupStateProvider(profile.id).future);

    expect(state.script, isNull);
    expect(state.exitTargets, {'PROXY': 'Proxy'});
    expect(state.addedRules, isEmpty);
    expect(state.rules.map((rule) => rule.id), [11]);
  });

  testWidgets('a custom setup carries the dialers of its own profile', (
    tester,
  ) async {
    const profile = Profile(
      id: 1,
      label: 'Home',
      type: ProfileType.custom,
      autoUpdateDuration: Duration.zero,
    );
    const other = Profile(
      id: 2,
      type: ProfileType.custom,
      autoUpdateDuration: Duration.zero,
    );
    await testDatabase.profilesDao.putAll([
      profile.toCompanion(),
      other.toCompanion(),
    ]);
    await testDatabase.customProxies.put(
      const CustomProxy(id: 30, definition: {'name': 'Home'}).toCompanion(),
    );
    await testDatabase.proxyDialersDao.set(profile.id, 30, 'Relay');
    await testDatabase.proxyDialersDao.set(other.id, 30, 'Other');
    final container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(() => TestProfiles([profile, other])),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const SizedBox.shrink(),
      ),
    );

    final state = await container.read(setupStateProvider(profile.id).future);

    expect(state.proxyDialers, {30: 'Relay'});
  });

  test('every installed module goes, on if the user has it on', () {
    final at = DateTime(2026);
    final on = MitmModule(id: 1, name: 'On', lastUpdateTime: at);
    final unread = MitmModule(id: 2, name: 'Unread', lastUpdateTime: at);
    final off = MitmModule(
      id: 3,
      name: 'Off',
      enabled: false,
      lastUpdateTime: at,
    );
    final sources = mitmModuleSourcesOf(
      [on, unread, off],
      [(module: on, details: moduleDetails('', moduleRead()))],
    );
    // `enabled` is the user's toggle, not whether the setup-time Core
    // parse happened to succeed: an on module whose read failed still
    // goes as on, and the extension Core parses its file itself at
    // apply time. Only a module the user turned off goes as off.
    expect(
      [for (final source in sources) (source.name, source.enabled)],
      [('1', true), ('2', true), ('3', false)],
    );
  });

  test('a module whose Core read failed still gets its file hostnames', () {
    final at = DateTime(2026);
    final on = MitmModule(id: 1, name: 'On', lastUpdateTime: at);
    final unread = MitmModule(id: 2, name: 'Unread', lastUpdateTime: at);
    // `on` read fine, so its Core rows come first and the file entry it
    // does not cover is appended; `unread` has no Core read at all, so it
    // gets only the file entries. A failed read must not silently drop
    // the decrypt list: that is what left BodianMusic undecrypted on
    // v0.1.51 in one run while it worked in the next.
    final onDetails = moduleDetails(
      '[MITM]\nhostname = a.test, -skip.test, bad x',
      moduleRead(
        views: {
          'hostname': [
            lineEntry(
              1,
              const MitmLineView.hosts(
                entries: [
                  MitmHostEntry(host: 'a.test'),
                  MitmHostEntry(host: 'skip.test', exclude: true),
                  MitmHostEntry(host: 'bad x', reason: 'Unsupported'),
                ],
              ),
            ),
          ],
        },
      ),
    );
    final sources = mitmModuleSourcesOf(
      [on, unread],
      [(module: on, details: onDetails)],
      localHostnames: {
        1: ['file.test'],
        2: ['bd-api.kuwo.cn', '*.kuwo.*'],
      },
    );
    expect(sources[0].hostname, ['a.test', '-skip.test', 'file.test']);
    expect(sources[1].hostname, ['bd-api.kuwo.cn', '*.kuwo.*']);
  });

  test('a partial Core read still gets the file hostnames it missed', () {
    final at = DateTime(2026);
    final partial = MitmModule(id: 1, name: 'Partial', lastUpdateTime: at);
    // The Core read returned only `a.test`, but the file also names
    // `b.test` and `c.test`: v0.1.52's all-or-nothing fallback dropped
    // them whenever the Core rows were non-empty but incomplete, so the
    // module never decrypted those hosts. The union keeps the Core rows
    // first and appends the file entries the Core did not return.
    // `bad x` is in the file too, but the Core rejected it, so it is not
    // re-added.
    final details = moduleDetails(
      '[MITM]\nhostname = a.test, bad x',
      moduleRead(
        views: {
          'hostname': [
            lineEntry(
              1,
              const MitmLineView.hosts(
                entries: [
                  MitmHostEntry(host: 'a.test'),
                  MitmHostEntry(host: 'bad x', reason: 'Unsupported'),
                ],
              ),
            ),
          ],
        },
      ),
    );
    final sources = mitmModuleSourcesOf(
      [partial],
      [(module: partial, details: details)],
      localHostnames: {
        1: ['a.test', 'b.test', 'c.test', 'bad x'],
      },
    );
    expect(sources[0].hostname, ['a.test', 'b.test', 'c.test']);
  });
}
