import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:path/path.dart' as p;

/// One file the Runner copies from the app sandbox into the App Group
/// container, so the PacketTunnel extension's Core can read it.
class MitmExtensionFile {
  const MitmExtensionFile({required this.source, required this.name});

  /// Absolute path in the app sandbox.
  final String source;

  /// Plain file name under the App Group directory it goes to.
  final String name;

  Map<String, String> toJson() => {'source': source, 'name': name};

  @override
  bool operator ==(Object other) =>
      other is MitmExtensionFile &&
      other.source == source &&
      other.name == name;

  @override
  int get hashCode => Object.hash(source, name);
}

/// The MITM files a config sync carries into the App Group, next to the
/// config.yaml the same call writes.
///
/// Why files, not merged JSON: the extension Core reads the modules the
/// profile's `mitm.modules[]` names straight out of its own home
/// (`<home>/mitm/modules/<id>.txt`, upstream `module_texts`), parses them
/// itself in their own format, and auto-fetches any resource it does not
/// already hold after every apply (`Refetch::Missing`). The YAML already
/// carries the module specs — name, relative path, arguments, attachments,
/// adopt-resources, enabled — so the app only has to put the files where
/// the Core looks. A merged `module-mitm.json` would instead make the
/// config.apply overlay non-empty, and the overlay REPLACES the profile's
/// `mitm`/`dns`/`tun`/general sections wholesale (upstream `merge.rs`:
/// the profile gives only proxies, proxy-groups, sub-rules and rules),
/// which would drop the user's own MITM, DNS and TUN settings from the
/// extension. The overlay stays empty, so the extension keeps loading the
/// full config.yaml, exactly as before — only the files it was missing
/// are new.
///
/// The Runner copies these files, sweeps what no module names any more,
/// and writes config.yaml last, in the same `syncConfig` call.
class MitmExtensionSync {
  const MitmExtensionSync({
    required this.moduleFiles,
    required this.resourceFiles,
  });

  /// Every module's text, into `<AppGroup>/mitm/modules/`.
  final List<MitmExtensionFile> moduleFiles;

  /// Every staged resource file, into `<AppGroup>/mitm/resources/`: the
  /// local attachments and the adopt-resources values the YAML names, so
  /// the Core can adopt them at stage time instead of downloading them.
  /// A resource URL the app never stored is NOT here — the Core fetches
  /// it itself after the apply.
  final List<MitmExtensionFile> resourceFiles;

  /// The file names the Runner keeps while sweeping each directory.
  Set<String> get keepModuleFiles => {for (final file in moduleFiles) file.name};

  /// The file names the Runner keeps while sweeping each directory.
  Set<String> get keepResourceFiles =>
      {for (final file in resourceFiles) file.name};

  Map<String, Object?> toJson() => {
    'moduleFiles': [for (final file in moduleFiles) file.toJson()],
    'resourceFiles': [for (final file in resourceFiles) file.toJson()],
  };
}

/// A plain file name, the Core's `plain_name` rule for adopt-resources
/// values: no separators, never `.` or `..`. A name that fails it can
/// never name a file under the module directories, so it is skipped.
bool isPlainMitmFileName(String name) =>
    name.isNotEmpty &&
    name != '.' &&
    name != '..' &&
    !name.contains('/') &&
    !name.contains('\\');

/// The files the extension Core needs for [modules]: each module's text
/// and every resource file the YAML's attachments / adopt-resources name
/// that is actually on disk in the app sandbox.
///
/// Best-effort per file, so one unreadable module never blocks the sync:
/// a module text the Core cannot read only turns that module off, and a
/// resource the Core fetches itself after the apply. A staged resource
/// file that IS named by the YAML but is missing here is logged loudly —
/// the Core fails the whole adopt stage on a legacy file it cannot read,
/// so that one is worth knowing about before the tunnel starts.
Future<MitmExtensionSync> buildMitmExtensionSync({
  required List<MitmModuleSource> modules,
}) async {
  final modulesDir = await appPath.mitmModulesDirPath;
  final resourcesDir = await appPath.mitmResourcesDirPath;
  final moduleFiles = <MitmExtensionFile>[];
  final resourceFiles = <MitmExtensionFile>[];
  final seenModules = <String>{};
  final seenResources = <String>{};
  for (final module in modules) {
    final fileName = p.basename(module.path);
    if (!isPlainMitmFileName(fileName)) {
      commonPrint.log(
        'MITM module ${module.name}: unsafe file name $fileName, skipped',
        logLevel: LogLevel.warning,
      );
      continue;
    }
    // Two rows cannot own one file name (the name is the module id);
    // the first row's copy already stands for it, but the row's
    // resources are still its own.
    if (seenModules.add(fileName)) {
      final source = p.join(modulesDir, fileName);
      if (await File(source).exists()) {
        moduleFiles.add(MitmExtensionFile(source: source, name: fileName));
      } else {
        commonPrint.log(
          'MITM module ${module.name}: $fileName is not on disk, '
          'the extension Core will read it as unreadable',
          logLevel: LogLevel.warning,
        );
      }
    }
    for (final stored in {
      ...module.attachments.values,
      ...module.adoptResources.values,
    }) {
      if (!isPlainMitmFileName(stored)) {
        commonPrint.log(
          'MITM module ${module.name}: unsafe resource name $stored, skipped',
          logLevel: LogLevel.warning,
        );
        continue;
      }
      if (!seenResources.add(stored)) {
        continue;
      }
      final resourceSource = p.join(resourcesDir, stored);
      if (await File(resourceSource).exists()) {
        resourceFiles.add(
          MitmExtensionFile(source: resourceSource, name: stored),
        );
      } else {
        commonPrint.log(
          'MITM module ${module.name}: resource $stored is not on disk, '
          'the extension Core cannot adopt it and will fetch it instead',
          logLevel: LogLevel.warning,
        );
      }
    }
  }
  return MitmExtensionSync(
    moduleFiles: moduleFiles,
    resourceFiles: resourceFiles,
  );
}
