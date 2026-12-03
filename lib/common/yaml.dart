import 'package:fl_clash/common/yaml_writer.dart';
import 'package:yaml/yaml.dart';

class Yaml {
  static Yaml? _instance;

  Yaml._internal();

  factory Yaml() {
    _instance ??= Yaml._internal();
    return _instance!;
  }

  String encode(Object? value) {
    return writeYaml(value);
  }
}

final yaml = Yaml();

/// Applies `<<` merge keys as mihomo does; package:yaml keeps them as keys.
Object? loadPlainYaml(String content) => _plainYaml(loadYaml(content));

/// The config the iOS PacketTunnel extension boots from: the merged profile
/// YAML with the app-sandbox provider cache paths removed, so the extension
/// Core (home: the App Group) confines them to its own home and downloads
/// the providers from their URLs instead of failing on paths outside its
/// home. File providers keep their path: the extension cannot read
/// app-sandbox files.
String extensionConfigYaml(String content) {
  final config = loadPlainYaml(content);
  if (config is! Map<String, Object?>) return content;
  for (final section in ['proxy-providers', 'rule-providers']) {
    final providers = config[section];
    if (providers is! Map<String, Object?>) continue;
    for (final provider in providers.values) {
      if (provider is Map<String, Object?>) {
        final url = provider['url'];
        if (url is String && url.isNotEmpty) {
          provider.remove('path');
        }
      }
    }
  }
  return yaml.encode(config);
}

Object? _plainYaml(Object? node) => switch (node) {
  YamlMap() => _plainYamlMap(node),
  YamlList() => [for (final item in node) _plainYaml(item)],
  _ => node,
};

Map<String, Object?> _plainYamlMap(YamlMap node) {
  final map = <String, Object?>{};
  final merged = <Object?>[];
  for (final MapEntry(:key, :value) in node.entries) {
    if (key == '<<') {
      merged.addAll(value is YamlList ? value : [value]);
    } else {
      map[key.toString()] = _plainYaml(value);
    }
  }
  for (final item in merged) {
    if (item is YamlMap) {
      for (final MapEntry(:key, :value) in _plainYamlMap(item).entries) {
        map.putIfAbsent(key, () => value);
      }
    }
  }
  return map;
}
