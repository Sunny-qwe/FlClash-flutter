part of '../state.dart';

@riverpod
ProfilesState profilesState(Ref ref) {
  final currentProfileId = ref.watch(currentProfileIdProvider);
  final profiles = ref.watch(profilesProvider);
  return ProfilesState(profiles: profiles, currentProfileId: currentProfileId);
}

@riverpod
Profile? currentProfile(Ref ref) {
  final profileId = ref.watch(currentProfileIdProvider);
  return ref.watch(
    profilesProvider.select((state) => state.getProfile(profileId)),
  );
}

@riverpod
Profile? profile(Ref ref, int? profileId) {
  return ref.watch(
    profilesProvider.select((state) => state.getProfile(profileId)),
  );
}

@riverpod
Future<ClashConfig> clashConfig(Ref ref, int profileId) async {
  final type = ref.read(profileProvider(profileId))?.type;
  if (type == ProfileType.custom) {
    return const ClashConfig();
  }
  final outbounds = await ref
      .read(coreHandlerProvider)
      .getProfileOutbounds(profileId);
  return clashConfigTask(outbounds);
}

/// The groups a script leaves for a MATCH target; null without a script.
@Riverpod(retry: _noRetry)
Future<ClashConfig?> scriptOutbounds(Ref ref, int profileId) async {
  final scriptId = ref.watch(
    profileProvider(profileId).select(
      (state) => state?.type == ProfileType.custom ? null : state?.scriptId,
    ),
  );
  if (scriptId == null) {
    return null;
  }
  final script = await ref.watch(
    scriptsProvider.selectAsync(
      (scripts) => scripts.firstWhereOrNull((item) => item.id == scriptId),
    ),
  );
  final content = await script?.content;
  if (content == null || content.isEmpty) {
    return null;
  }
  final config = await ref.read(coreHandlerProvider).readConfig(profileId);
  return evaluateOutbounds(content, config);
}

@Riverpod(retry: _noRetry)
Future<String?> profileMatchTarget(Ref ref, int profileId) async {
  final (:type, updated: _) = ref.watch(
    profileProvider(
      profileId,
    ).select((state) => (type: state?.type, updated: state?.lastUpdateDate)),
  );
  if (type == null || type == ProfileType.custom) {
    return null;
  }
  final scripted = await ref.watch(scriptOutboundsProvider(profileId).future);
  if (scripted != null) {
    return matchTargetOf(scripted.rules);
  }
  return ref.read(coreHandlerProvider).getProfileMatchTarget(profileId);
}

/// What the user set over the profile: a custom profile's own settings over
/// the app's TUN overrides, or the app's overrides for any other profile.
@riverpod
ProfileOverrides profileOverrides(Ref ref, int? profileId) {
  final profile = ref.watch(profileProvider(profileId));
  return profile?.type == ProfileType.custom
      ? ref.watch(
          patchClashConfigProvider.select(
            (state) => profile!.overrides.overAppTun(
              state.tunOverride,
              state.tunOverrideKeys,
            ),
          ),
        )
      : ref.watch(
          patchClashConfigProvider.select(
            (state) => ProfileOverrides(
              dns: state.dns,
              dnsOverrideKeys: state.dnsOverrideKeys.intersection(
                DnsOverrideKey.normalProfileKeys,
              ),
              tun: state.tunOverride,
              tunOverrideKeys: state.tunOverrideKeys,
            ),
          ),
        );
}

@riverpod
Future<SetupState> setupState(Ref ref, int? profileId) async {
  final profile = ref.watch(profileProvider(profileId));
  final scriptId = profile?.scriptId;
  final profileLastUpdateDate = profile?.lastUpdateDate?.millisecondsSinceEpoch;
  final profileType = profile?.type ?? ProfileType.file;
  final overrides = ref.watch(profileOverridesProvider(profileId));
  final allProfileProviders = ref.watch(profileProvidersProvider);
  final mitmOn = ref.watch(
    patchClashConfigProvider.select((state) => state.mitm.enable),
  );
  final installedMitmModules = mitmOn
      ? ref.watch(mitmModulesProvider.future)
      : null;
  final mitmModules = ref.watch(enabledMitmModulesProvider.future);
  List<ProxyGroup> proxyGroups = [];
  List<Rule> rules = [];
  List<Rule> addedRules = [];
  List<ClashProvider> clashProviders = [];
  Map<String, int> profileProviders = const {};
  List<CustomProxy> appProxies = [];
  Map<int, String> proxyDialers = const {};
  Script? script;
  if (profileId != null) {
    if (profileType == ProfileType.custom) {
      final custom = await database.readApart(_customSetupReader(profileId));
      rules = custom.rules;
      proxyGroups = custom.proxyGroups;
      clashProviders = custom.clashProviders;
      profileProviders = allProfileProviders;
      appProxies = custom.appProxies;
      proxyDialers = custom.proxyDialers;
    } else {
      final normal = await database.readApart(
        _normalSetupReader(profileId, scriptId),
      );
      addedRules = normal.addedRules;
      script = normal.script;
    }
  }
  // The `[MITM] hostname` entries of each enabled module, parsed from the
  // module files on disk. The Core read is the validated source, but it is
  // racy: when it fails the merge would silently add nothing (v0.1.51),
  // and when it returns a partial list v0.1.52's all-or-nothing fallback
  // still dropped the hosts it did not return. `mitmModuleSourceOf`
  // unions these file entries with the Core rows, so the decrypt list
  // stays populated either way.
  final installedModules = await installedMitmModules ?? const [];
  final readModules = await mitmModules;
  final localHostnames = <int, List<String>>{};
  for (final module in installedModules.where((module) => module.enabled)) {
    localHostnames[module.id] = await mitmModuleHostnamesLocal(module);
  }
  return SetupState(
    mitmModules: mitmModuleSourcesOf(
      installedModules,
      readModules,
      localHostnames: localHostnames,
    ),
    clashProviders: clashProviders,
    profileProviders: profileProviders,
    appProxies: appProxies,
    proxyDialers: proxyDialers,
    rules: rules,
    proxyGroups: proxyGroups,
    profileId: profileId,
    profileLastUpdateDate: profileLastUpdateDate,
    profileType: profileType,
    addedRules: addedRules,
    script: script,
    overrides: overrides,
    exitTargets: profile?.exitTargets ?? const {},
  );
}

/// Every installed module, so that the Core keeps the files of those off.
List<MitmModuleSource> mitmModuleSourcesOf(
  List<MitmModule> installed,
  List<({MitmModule module, MitmModuleDetails details})> read, {
  Map<int, List<String>> localHostnames = const {},
}) {
  final reads = {for (final (:module, :details) in read) module.id: details};
  return [
    for (final module in installed)
      mitmModuleSourceOf(
        module,
        reads[module.id],
        localHostnames: localHostnames[module.id] ?? const [],
      ),
  ];
}

MitmModuleSource mitmModuleSourceOf(
  MitmModule module,
  MitmModuleDetails? details, {
  List<String> localHostnames = const [],
}) {
  final read = details?.read;
  // The module's [MITM] hostname entries: the setup-time Core read is the
  // validated source, but it is racy and may return a partial list —
  // on-device v0.1.51 merged BodianMusic's hostnames in one run and
  // silently added nothing in the next, and v0.1.52's all-or-nothing
  // fallback still dropped hosts whenever the Core rows were non-empty but
  // incomplete (the Core rows won entirely, so a file entry the Core read
  // did not return was lost even though the file is right there). Union
  // the two: Core rows first (validated), then the entries parsed from the
  // module file itself that the Core rows do not already cover. Rows with
  // an issue are skipped, and a file entry the Core rejected is not
  // re-added: without that the merge would pass entries the Core already
  // refused. Excluded rows keep their `-` prefix.
  final hostRows = details?.hostRows ?? const <MitmHostRow>[];
  final coreHostname = [
    for (final row in hostRows)
      if (row.issue == null)
        row.exclude ? '-${row.host}' : row.host,
  ];
  // Every host the Core reported, good or rejected: a file entry already
  // there is a duplicate, and one the Core rejected stays out.
  final coreSeen = {
    for (final row in hostRows)
      row.exclude ? '-${row.host}' : row.host,
  };
  return MitmModuleSource(
    name: '${module.id}',
    path: '$mitmModulesDirectoryName/${module.fileName}',
    arguments: module.arguments,
    attachments: mitmAttachments(module),
    adoptResources: {
      for (final MapEntry(:key, :value) in module.resources.entries)
        if (isMitmResourceUrl(key)) key: value,
    },
    // `enabled` is the user's toggle, not whether the setup-time Core
    // parse happened to succeed. The extension Core parses the module
    // file itself at apply time and is the authority on readability:
    // a file it cannot read only turns that module off. Basing
    // `enabled` on `read != null` silently disabled a module the user
    // had on whenever the setup-time read failed or was skipped, and
    // re-applying re-ran the same dropped state, so the module never
    // came back. `policies`/`network` still come from the read when
    // one is available; without it they are empty and the Core's own
    // parse supplies the rules.
    enabled: module.enabled,
    policies: read?.namedPolicies ?? const {},
    network: read?.network ?? const {},
    // Merged into the profile's mitm.hostname at config build time (see
    // MitmModuleSource.hostname). A partial Core read no longer drops the
    // file entries it did not return: they are appended here, so the
    // decrypt list is the union of both sources.
    hostname: [
      ...coreHostname,
      for (final host in localHostnames)
        if (!coreSeen.contains(host)) host,
    ],
  );
}

typedef _CustomSetupRead = ({
  List<Rule> rules,
  List<ProxyGroup> proxyGroups,
  List<ClashProvider> clashProviders,
  List<CustomProxy> appProxies,
  Map<int, String> proxyDialers,
});

Future<_CustomSetupRead> Function(Database) _customSetupReader(int profileId) =>
    (db) async => (
      rules: await db.rulesDao.queryProfileRules(profileId).get(),
      proxyGroups: await db.proxyGroupsDao.query(profileId).get(),
      clashProviders: await db.clashProvidersDao.query().get(),
      appProxies: await db.customProxiesDao.query().get(),
      proxyDialers: {
        for (final dialer in await db.proxyDialersDao.query(profileId).get())
          dialer.proxyId: dialer.target,
      },
    );

Future<({List<Rule> addedRules, Script? script})> Function(Database)
_normalSetupReader(int profileId, int? scriptId) =>
    (db) async => (
      addedRules: await db.rulesDao.queryAddedRules(profileId).get(),
      script: scriptId == null
          ? null
          : await db.scriptsDao.get(scriptId).getSingleOrNull(),
    );

/// Subscription profiles double as proxy providers for custom profiles.
@riverpod
Map<String, int> profileProviders(Ref ref) {
  final profiles = ref.watch(profilesProvider);
  return {
    for (final profile in profiles)
      if (profile.type != ProfileType.custom) profile.realLabel: profile.id,
  };
}
