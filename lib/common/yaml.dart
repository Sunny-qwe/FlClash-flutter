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

final _unquotedShortId = RegExp(
  r'''((?:^[ \t]*(?:-[ \t]+)?|[{,][ \t]*)(?:short-id|"short-id"|'short-id')[ \t]*:[ \t]*)([A-Za-z0-9_+.\-]+)([ \t]*(?=$|\r|\n|,|}|\]|#))''',
  multiLine: true,
);

/// Keeps unquoted `short-id` scalars as strings when parsed by `package:yaml`,
/// matching Concord's `yaml.rs` rule (otherwise `01234567` becomes `1234567`
/// with its leading zero stripped and `1e5` becomes `100000.0`).
String quoteUnquotedShortIds(String content) {
  if (!content.contains('short-id')) return content;
  return content.replaceAllMapped(_unquotedShortId, (match) {
    final prefix = match.group(1)!;
    final value = match.group(2)!;
    final suffix = match.group(3)!;
    if (value == 'null' || value == 'Null' || value == 'NULL' || value == '~') {
      return match.group(0)!;
    }
    return '$prefix"$value"$suffix';
  });
}

/// Applies `<<` merge keys as mihomo does; package:yaml keeps them as keys.
Object? loadPlainYaml(String content) =>
    _plainYaml(loadYaml(quoteUnquotedShortIds(content)));

/// The `mitm.hostname` entries of a built config map (an overlay or a
/// parsed profile), as strings. Empty when the section or the list is
/// absent, so a missing MITM section reads as "no decrypt list" rather
/// than crashing the caller. The `-` exclusion prefix is kept: callers
/// comparing against a merged hostname must match the entry as written.
List<String> mitmHostnamesOf(Map config) {
  final mitm = config['mitm'];
  if (mitm is! Map) return const [];
  final hostname = mitm['hostname'];
  if (hostname is! List) return const [];
  return [for (final item in hostname) if (item is String) item];
}

/// The overlay a script or custom profile forwards to the extension Core:
/// the full built config, parsed back into a map. The Core only takes
/// proxies/proxy-groups/sub-rules from the profile file; rule-providers,
/// proxy-providers, dns, tun and the rest come from the overlay, so a
/// script whose build adds rule-providers (e.g. a RULE-SET rule and its
/// provider) must forward them here or the extension start fails with
/// "rule set [<name>] not found". Plain profiles forward the same map
/// straight from the build (see `keepOverlay`); this is the parse-back
/// equivalent for profiles with no base. A build with no rule-providers
/// simply yields an overlay without that section. Unparseable input
/// falls back to an empty overlay — the previous behavior — so a bad
/// build still fails loudly at the Core apply instead of crashing setup.
Map<String, dynamic> overlayOfBuiltConfig(String yamlString) {
  try {
    final parsed = loadPlainYaml(yamlString);
    if (parsed is Map<String, dynamic>) {
      return Map<String, dynamic>.from(parsed);
    }
  } catch (_) {
    // Fall through to the empty overlay below.
  }
  return const {};
}

/// The config the iOS PacketTunnel extension boots from: the merged profile
/// YAML with the app-sandbox provider cache paths removed, so the extension
/// Core (home: the App Group) confines them to its own home and downloads
/// the providers from their URLs instead of failing on paths outside its
/// home. File providers keep their path: the extension cannot read
/// app-sandbox files.
String extensionConfigYaml(String content) {
  final config = loadPlainYaml(content);
  if (config is! Map<String, Object?>) return content;
  // Overlay-only instruction for the compose patch (task.dart
  // ensureStreamingGroup); the extension receives it through the
  // setup overlay, never as a config section.
  config.remove('x-append-proxy-groups');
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
