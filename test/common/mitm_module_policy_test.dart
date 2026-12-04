import 'dart:convert';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/api/dto.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

/// The module-policy half of the Flutter v0.1.11 fix (part 2, Option C):
/// `mitm.module-policy` is emitted exactly once, by Dart, in the YAML —
/// never by the PacketTunnel extension, whose `moduleMitmJSON()` guard
/// returns nil for the `module-mitm.json` Dart never writes.
///
/// These tests pin the Dart side of that contract, end to end through
/// the config the extension actually boots from (`extensionConfigYaml`):
///
/// - the extension YAML carries `mitm.modules[]` and the resolved
///   `mitm.module-policy`, while only provider `path`s are stripped;
/// - a disabled module contributes no policy (its `policies` are empty
///   by construction — see `mitmModuleSourceOf`);
/// - the top-level `rules` never carry module rules, so the extension
///   overlay re-adding them would double-apply: the Core applies
///   module rules itself from `module_texts`, and the host only maps
///   the policy names (`MitmModuleRead.namedPolicies`).
void main() {
  group('module-policy in the extension config', () {
    const enabledModule = MitmModuleSource(
      name: '1',
      path: 'modules/1.sgmodule',
      policies: {'Media'},
    );
    const disabledModule = MitmModuleSource(
      name: '2',
      path: 'modules/2.sgmodule',
      enabled: false,
    );

    Future<YamlMap> extensionYamlOf({
      required List<MitmModuleSource> mitmModules,
      Map<String, String> exitTargets = const {'Media': 'HK'},
    }) async {
      final rawConfig = await decodeJSONTask<Map<String, dynamic>>(
        jsonEncode({
          'proxies': [
            {'name': 'HK', 'type': 'ss'},
          ],
          'proxy-groups': [
            {'name': 'Proxy', 'type': 'select', 'proxies': ['HK']},
            {'name': 'Media', 'type': 'select', 'proxies': ['HK']},
          ],
          'proxy-providers': {
            'pp': {
              'type': 'http',
              'url': 'https://example.com/pp',
              'path': '/sandbox/pp',
            },
          },
          'rule-providers': {
            'rp': {
              'type': 'http',
              'url': 'https://example.com/rp',
              'path': '/sandbox/rp',
            },
            'fp': {'type': 'file', 'path': '/sandbox/fp.yaml'},
          },
          'rules': ['DOMAIN-SUFFIX,example.com,Proxy', 'MATCH,Proxy'],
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
          exitTargets: exitTargets,
          mitmModules: mitmModules,
        ),
      );
      return loadYaml(extensionConfigYaml(real.yaml)) as YamlMap;
    }

    test('carries the modules and the resolved policy', () async {
      final config = await extensionYamlOf(
        mitmModules: const [enabledModule, disabledModule],
      );
      final mitm = config['mitm'] as YamlMap;

      expect(
        Map.of(mitm['module-policy'] as YamlMap),
        {'Media': 'HK'},
      );
      expect(jsonDecode(jsonEncode(mitm['modules'])), [
        {'name': '1', 'path': 'modules/1.sgmodule'},
        {'name': '2', 'path': 'modules/2.sgmodule', 'enabled': false},
      ]);
    });

    test('strips provider paths but keeps the mitm section', () async {
      final config = await extensionYamlOf(
        mitmModules: const [enabledModule],
      );
      final proxyProviders = config['proxy-providers'] as YamlMap;
      final ruleProviders = config['rule-providers'] as YamlMap;

      expect(proxyProviders['pp'], isNot(contains('path')));
      expect(proxyProviders['pp']['url'], 'https://example.com/pp');
      expect(ruleProviders['rp'], isNot(contains('path')));
      expect(ruleProviders['rp']['url'], 'https://example.com/rp');
      // A file provider has no URL to re-download from, so it keeps a
      // (confined) path instead of losing it like the URL providers.
      expect(
        ruleProviders['fp']['path'] as String,
        startsWith('/profiles/providers/7/rules/'),
      );
      expect(config['mitm'], contains('module-policy'));
    });

    test('a disabled module contributes no policy', () async {
      final config = await extensionYamlOf(
        mitmModules: const [disabledModule],
      );
      final mitm = config['mitm'] as YamlMap;

      expect(mitm, isNot(contains('module-policy')));
      expect(jsonDecode(jsonEncode(mitm['modules'])), [
        {'name': '2', 'path': 'modules/2.sgmodule', 'enabled': false},
      ]);
    });

    test('no policy key when no module names one', () async {
      const quiet = MitmModuleSource(
        name: '3',
        path: 'modules/3.sgmodule',
      );
      final config = await extensionYamlOf(mitmModules: const [quiet]);
      expect(config['mitm'] as YamlMap, isNot(contains('module-policy')));
    });

    test('top-level rules never carry module rules', () async {
      final config = await extensionYamlOf(
        mitmModules: const [enabledModule, disabledModule],
      );

      // Exactly the profile's rules, each once. The Core applies the
      // modules' own rules from `module_texts`; if the extension
      // overlay prepended them again (Swift 249's moduleRules), the
      // same rule would run twice under the same policy.
      expect(config['rules'], [
        'DOMAIN-SUFFIX,example.com,Proxy',
        'MATCH,Proxy',
      ]);
    });
  });

  group('mitmModuleSourceOf', () {
    test('leaves a disabled module with no policies to map', () {
      final module = MitmModule(
        id: 1,
        name: 'blockAds',
        enabled: false,
        lastUpdateTime: DateTime.utc(2026, 12, 4),
      );

      final source = mitmModuleSourceOf(module, null);

      expect(source.enabled, isFalse);
      expect(source.policies, isEmpty);
      expect(source.path, 'modules/1.txt');
    });

    test('takes the named policies from an enabled module read', () {
      final module = MitmModule(
        id: 1,
        name: 'blockAds',
        lastUpdateTime: DateTime.utc(2026, 12, 4),
      );
      const read = MitmModuleRead(
        format: 'surge',
        rules: [
          MitmModuleRule(
            line: 1,
            rule: 'DOMAIN,example.com',
            policy: MitmModulePolicy('Media', builtin: false),
          ),
          MitmModuleRule(
            line: 2,
            rule: 'DOMAIN,ads.example.com',
            policy: MitmModulePolicy('REJECT', builtin: true),
          ),
        ],
      );

      final source = mitmModuleSourceOf(module, read);

      expect(source.enabled, isTrue);
      expect(source.policies, {'Media'});
    });
  });
}
