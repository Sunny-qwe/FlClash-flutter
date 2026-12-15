import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

MakeRealProfileState _state(Tailscale tailscale) => MakeRealProfileState(
  profilesPath: '/profiles',
  profileId: 7,
  rawConfig: {
    'mesh': {
      'tailscale': {'enable': true, 'auth-key': 'from-profile'},
    },
    'rules': ['MATCH,DIRECT'],
  },
  realPatchConfig: const PatchClashConfig(),
  appendSystemDns: false,
  proxyGroups: const [],
  rules: const [],
  addedRules: const [],
  defaultUA: 'FlClash-Test',
  tailscale: tailscale,
);

void main() {
  test('enabled tailscale writes mesh.tailscale from settings', () async {
    final result = await makeRealProfileTask(
      _state(
        const Tailscale(
          enable: true,
          hostname: 'iphone',
          authKey: 'tskey-test',
          acceptRoutes: true,
        ),
      ),
    );
    final config = loadYaml(result.yaml) as YamlMap;
    final mesh = config['mesh']['tailscale'] as YamlMap;
    expect(mesh['enable'], true);
    expect(mesh['hostname'], 'iphone');
    expect(mesh['auth-key'], 'tskey-test');
    expect(mesh['accept-routes'], true);
    expect(mesh.containsKey('control-url'), false);
  });

  test('disabled tailscale drops any profile mesh section', () async {
    final result = await makeRealProfileTask(_state(const Tailscale()));
    final config = loadYaml(result.yaml) as YamlMap;
    expect(config.containsKey('mesh'), false);
  });
}
