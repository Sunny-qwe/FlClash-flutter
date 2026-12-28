import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/mitm_module_file.dart';
import 'package:fl_clash/common/mitm_sync.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../helpers/app_paths.dart';

/// The MITM file channel for the PacketTunnel extension: which files a
/// config sync copies into the App Group, and what the extension Core then
/// reads out of them.
///
/// The Core is the authority for what a module does — it reads the module
/// texts out of `<home>/mitm/modules/` on every config.apply, parses them
/// in their own format, and fetches any resource it does not already hold
/// — so the app never merges module lists itself. These tests pin the
/// file side of that contract: the texts and the staged resource files
/// land with the names the profile YAML already names, stale files are
/// swept, the engine's own files are never touched, and no overlay file
/// (`mitm.json` / `module-mitm.json`) is ever written, so the extension
/// keeps loading the full config.yaml.
void main() {
  late Directory home;

  /// The three modules the user sent for testing, as installed rows.
  const userModules = <MitmModuleSource>[
    MitmModuleSource(
      name: '1001',
      path: 'modules/1001.txt',
      policies: {'PROXY'},
    ),
    MitmModuleSource(name: '1002', path: 'modules/1002.txt'),
    MitmModuleSource(
      name: '1003',
      path: 'modules/1003.txt',
      arguments: {
        'Mock': 'https://reven.jsforbaby.workers.dev/reven',
        'Enabled': 'true',
        'Expires': '2099-09-09',
        'Country': 'HK',
      },
    ),
  ];

  setUp(() async {
    home = await Directory.systemTemp.createTemp('mitm_sync');
    addTearDown(() => home.delete(recursive: true));
    await useAppPaths(home);
  });

  Future<Directory> appMitmDir(String name) async {
    final dir = Directory(
      p.join(await appPath.homeDirPath, mitmDirectoryName, name),
    );
    await dir.create(recursive: true);
    return dir;
  }

  Future<void> installUserModules() async {
    final dir = await appMitmDir(mitmModulesDirectoryName);
    for (final (source, file) in [
      ('test/fixtures/mitm_modules/blockAds.plugin', '1001.txt'),
      ('test/fixtures/mitm_modules/BodianMusic.sgmodule', '1002.txt'),
      ('test/fixtures/mitm_modules/iTunes.sgmodule', '1003.txt'),
    ]) {
      await File(source).copy(p.join(dir.path, file));
    }
  }

  group('buildMitmExtensionSync', () {
    test('copies the three user modules by their YAML paths', () async {
      await installUserModules();
      final sync = await buildMitmExtensionSync(modules: userModules);
      expect(
        sync.moduleFiles.map((file) => file.name),
        ['1001.txt', '1002.txt', '1003.txt'],
      );
      for (final file in sync.moduleFiles) {
        expect(await File(file.source).exists(), isTrue);
      }
      expect(sync.keepModuleFiles, {'1001.txt', '1002.txt', '1003.txt'});
      expect(sync.resourceFiles, isEmpty);
      // The texts the extension Core reads are the module files verbatim:
      // blockAds keeps its 4147 rules, BodianMusic its jq lines, iTunes
      // its {{{...}}} argument placeholders for the Core to substitute.
      final blockAds = await File(sync.moduleFiles.first.source).readAsString();
      expect(blockAds, contains('[Rule]'));
      expect(blockAds, contains('DOMAIN-SUFFIX, v3.fstats.xyz, REJECT'));
      final itunes = await File(sync.moduleFiles.last.source).readAsString();
      expect(itunes, contains('{{{Mock}}}'));
      expect(itunes, contains('{{{Enabled}}}'));
    });

    test('copies staged attachments, never adopt-resources',
        () async {
      await installUserModules();
      final resources = await appMitmDir(mitmResourcesDirectoryName);
      // A script the app already holds, named the way the app names stored
      // resources: content hash + extension.
      const scriptUrl = 'https://resource.wuyra.com/Script/BodianMusic/BodianMusic.js';
      const script = '// BodianMusic\n';
      final scriptName = mitmResourceName(scriptUrl, utf8.encode(script));
      await File(p.join(resources.path, scriptName)).writeAsString(script);
      const attachedName = 'local-attachment.js';
      await File(
        p.join(resources.path, attachedName),
      ).writeAsString('// attached\n');
      final sync = await buildMitmExtensionSync(
        modules: [
          MitmModuleSource(
            name: '1002',
            path: 'modules/1002.txt',
            adoptResources: {scriptUrl: scriptName},
          ),
          const MitmModuleSource(
            name: '1004',
            path: 'modules/1004.txt',
            attachments: {'BodianMusic.js': attachedName},
          ),
        ],
      );
      // The adopt chain is dead: a stored remote script is not carried
      // and not kept, so the Runner sweep drops it from the App Group;
      // the extension Core fetches remote resources itself. Only the
      // local attachment travels.
      expect(sync.resourceFiles.map((file) => file.name), [attachedName]);
      expect(sync.keepResourceFiles, {attachedName});
    });

    test('a resource shared by two modules is copied once', () async {
      final resources = await appMitmDir(mitmResourcesDirectoryName);
      await File(p.join(resources.path, 'shared.js')).writeAsString('// x\n');
      const shared = MitmModuleSource(
        name: '1',
        path: 'modules/1.txt',
        attachments: {'a.js': 'shared.js'},
      );
      const other = MitmModuleSource(
        name: '2',
        path: 'modules/2.txt',
        attachments: {'b.js': 'shared.js'},
      );
      final modules = await appMitmDir(mitmModulesDirectoryName);
      await File(p.join(modules.path, '1.txt')).writeAsString('a');
      await File(p.join(modules.path, '2.txt')).writeAsString('b');
      final sync = await buildMitmExtensionSync(modules: [shared, other]);
      expect(sync.resourceFiles.map((file) => file.name), ['shared.js']);
    });

    test('missing files are skipped, not fatal', () async {
      final sync = await buildMitmExtensionSync(modules: userModules);
      expect(sync.moduleFiles, isEmpty);
      expect(sync.resourceFiles, isEmpty);
    });

    test('unsafe names are skipped', () async {
      expect(isPlainMitmFileName('1001.txt'), isTrue);
      expect(isPlainMitmFileName(''), isFalse);
      expect(isPlainMitmFileName('.'), isFalse);
      expect(isPlainMitmFileName('..'), isFalse);
      expect(isPlainMitmFileName('../escape.txt'), isFalse);
      expect(isPlainMitmFileName('sub\\file.txt'), isFalse);
      final modules = await appMitmDir(mitmModulesDirectoryName);
      await File(p.join(modules.path, 'ok.txt')).writeAsString('ok');
      final sync = await buildMitmExtensionSync(
        modules: const [
          MitmModuleSource(name: '1', path: 'modules/..\\escape.txt'),
          MitmModuleSource(name: '2', path: 'modules/ok.txt'),
          // A traversal in the path is harmless: only the base name is
          // ever used, so this names the same ok.txt.
          MitmModuleSource(name: '3', path: 'modules/../ok.txt'),
        ],
      );
      expect(sync.moduleFiles.map((file) => file.name), ['ok.txt']);
    });
  });

  group('the YAML the extension Core applies', () {
    Future<YamlMap> normal(List<MitmModuleSource> modules) async {
      final rawConfig = await decodeJSONTask<Map<String, dynamic>>(
        jsonEncode({
          'proxies': [
            {'name': 'HK', 'type': 'ss'},
          ],
          'proxy-groups': [
            {'name': 'Proxy', 'type': 'select'},
          ],
          'rules': ['MATCH,Proxy'],
        }),
      );
      final real = await makeRealProfileTask(
        MakeRealProfileState(
          profilesPath: '/profiles',
          profileId: 7,
          rawConfig: rawConfig,
          realPatchConfig: const PatchClashConfig(mitm: Mitm(enable: true)),
          appendSystemDns: false,
          proxyGroups: const [],
          rules: const [],
          addedRules: const [],
          defaultUA: 'FlClash-Test',
          exitTargets: const {},
          mitmModules: modules,
        ),
      );
      return loadYaml(real.yaml) as YamlMap;
    }

    test('modules[] paths are the files the sync copies', () async {
      final config = await normal(userModules);
      final mitm = config['mitm'] as YamlMap;
      final modules = mitm['modules'] as YamlList;
      expect(
        [for (final module in modules) (module as YamlMap)['path']],
        ['modules/1001.txt', 'modules/1002.txt', 'modules/1003.txt'],
      );
      // The iTunes arguments ride along for the Core to substitute.
      final itunes = modules.last as YamlMap;
      expect(
        (itunes['arguments'] as YamlMap)['Country'],
        'HK',
      );
      // blockAds names PROXY; the profile maps it to the Proxy group.
      expect(
        (mitm['module-policy'] as YamlMap)['PROXY'],
        'Proxy',
      );
      // Nothing here asks the extension to merge anything: the module
      // lists, rules and network edits are the Core's job at apply time.
      expect(mitm.containsKey('module-language'), isTrue);
    });
  });

  group('App Group sync simulation', () {
    /// What `syncConfig` does in the Runner, against a directory standing
    /// in for the App Group container: copy the planned files, sweep what
    /// no module names any more, write config.yaml last. Mirrors
    /// `ConcordTunnelPlugin.handleSyncConfig`; the Swift side is
    /// compile-checked by CI, this pins the contract it must honor.
    Future<void> applySync(
      Directory container,
      MitmExtensionSync sync,
      String yaml,
    ) async {
      final modulesDir = Directory(p.join(container.path, 'mitm', 'modules'));
      final resourcesDir = Directory(
        p.join(container.path, 'mitm', 'resources'),
      );
      await modulesDir.create(recursive: true);
      await resourcesDir.create(recursive: true);
      for (final file in sync.moduleFiles) {
        await File(file.source).copy(p.join(modulesDir.path, file.name));
      }
      for (final file in sync.resourceFiles) {
        await File(file.source).copy(p.join(resourcesDir.path, file.name));
      }
      Future<void> sweep(Directory dir, Set<String> keep) async {
        await for (final entity in dir.list()) {
          if (entity is! File) {
            continue;
          }
          final name = p.basename(entity.path);
          if (!keep.contains(name) && !name.startsWith('.')) {
            await entity.delete();
          }
        }
      }

      await sweep(modulesDir, sync.keepModuleFiles);
      await sweep(resourcesDir, sync.keepResourceFiles);
      final config = File(p.join(container.path, 'config.yaml'));
      if (yaml.isEmpty) {
        if (await config.exists()) {
          await config.delete();
        }
      } else {
        await config.writeAsString(yaml);
      }
    }

    Future<Set<String>> names(Directory dir) async {
      final found = <String>{};
      await for (final entity in dir.list()) {
        found.add(p.basename(entity.path));
      }
      return found;
    }

    test('files land, stale files are swept, engine files are kept',
        () async {
      await installUserModules();
      final resources = await appMitmDir(mitmResourcesDirectoryName);
      await File(p.join(resources.path, 'a.js')).writeAsString('// a\n');
      final container = await Directory.systemTemp.createTemp('app_group');
      addTearDown(() => container.delete(recursive: true));
      // What the extension Core itself owns under mitm/: its managed
      // resource store, its index, its staging area.
      final managed = Directory(
        p.join(container.path, 'mitm', 'resources', 'managed'),
      );
      await managed.create(recursive: true);
      await File(
        p.join(managed.path, 'deadbeef.js'),
      ).writeAsString('// managed\n');
      await File(
        p.join(container.path, 'mitm', 'module-resources.json'),
      ).writeAsString('{}');
      await Directory(
        p.join(container.path, 'mitm', 'resources', '.staging'),
      ).create(recursive: true);
      // A stale module file from a module since deleted.
      final modulesDir = Directory(p.join(container.path, 'mitm', 'modules'));
      await modulesDir.create(recursive: true);
      await File(p.join(modulesDir.path, '9999.txt')).writeAsString('old');

      final sync = await buildMitmExtensionSync(
        modules: [
          ...userModules,
          const MitmModuleSource(
            name: '1004',
            path: 'modules/1004.txt',
            attachments: {'a.js': 'a.js'},
          ),
        ],
      );
      // The fourth module's text is missing on disk: skipped, not fatal.
      expect(sync.moduleFiles.map((file) => file.name), [
        '1001.txt',
        '1002.txt',
        '1003.txt',
      ]);
      await applySync(container, sync, 'proxies: []\n');

      expect(await names(modulesDir), {'1001.txt', '1002.txt', '1003.txt'});
      expect(
        await File(
          p.join(modulesDir.path, '1001.txt'),
        ).readAsString(),
        await File(
          'test/fixtures/mitm_modules/blockAds.plugin',
        ).readAsString(),
      );
      final resourcesDir = Directory(
        p.join(container.path, 'mitm', 'resources'),
      );
      expect(await names(resourcesDir), {'a.js', 'managed', '.staging'});
      // No overlay file is ever written: the extension keeps loading the
      // full config.yaml, with its mitm/dns/tun sections intact.
      expect(
        await File(p.join(container.path, 'mitm.json')).exists(),
        isFalse,
      );
      expect(
        await File(p.join(container.path, 'module-mitm.json')).exists(),
        isFalse,
      );
      expect(
        await File(
          p.join(container.path, 'mitm', 'module-resources.json'),
        ).readAsString(),
        '{}',
      );
      expect(
        await File(p.join(managed.path, 'deadbeef.js')).readAsString(),
        '// managed\n',
      );

      // A later sync with MITM off sweeps the module files away, and the
      // engine's own files still survive it.
      await applySync(
        container,
        const MitmExtensionSync(moduleFiles: [], resourceFiles: []),
        '',
      );
      expect(await names(modulesDir), isEmpty);
      expect(await names(resourcesDir), {'managed', '.staging'});
      expect(
        await File(p.join(managed.path, 'deadbeef.js')).readAsString(),
        '// managed\n',
      );
    });
  });
}
