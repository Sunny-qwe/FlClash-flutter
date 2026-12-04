import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/plugins/app.dart';
import 'package:path/path.dart' as p;

/// The MITM CA files the Core writes into its home: upstream
/// crates/mitm/src/ca.rs — AUTHORITY_DIR "mitm",
/// CERT_FILE_NAME "ca.crt", KEY_FILE_NAME "ca.key".
const mitmCaCertFileName = 'ca.crt';
const mitmCaKeyFileName = 'ca.key';

const _mitmCaFileNames = [mitmCaCertFileName, mitmCaKeyFileName];

/// Outcome of one mirror run, for the log and the tests.
class MitmCaMirrorOutcome {
  const MitmCaMirrorOutcome({
    this.copied = const [],
    this.deleted = const [],
    this.failures = const [],
  });

  final List<String> copied;
  final List<String> deleted;
  final List<String> failures;

  bool get changed => copied.isNotEmpty || deleted.isNotEmpty;
  bool get hasFailures => failures.isNotEmpty;
}

/// Mirrors the MITM CA (ca.crt + ca.key) from the app-private home
/// into the App Group container — the PacketTunnel extension Core's
/// home — with OVERWRITE semantics. The app-private home is the
/// single source of truth (Swift 251 mirrorCAFiles, MuYu
/// syncIOSSharedFiles, same rule per file):
/// - source missing + target exists -> delete the target;
/// - target missing -> copy;
/// - both exist -> copy when the source size differs OR the source
///   mtime is newer;
/// - both missing -> no-op.
///
/// Why this exists: the extension Core decrypts with whatever CA
/// sits in the App Group home, while the app's trust detection uses
/// the in-app Core (rpc_core_api.dart mitm.issueCertificate) and
/// shows the app-private CA as trusted. Without the mirror the two
/// can fork — the Swift 250 flip — and the UI says "trusted" while
/// the tunnel decrypts with a different CA. Best-effort per file:
/// a failure is logged and the run continues; this never throws, so
/// a mirror error can never fail startup or a VPN start.
Future<MitmCaMirrorOutcome> mirrorMitmCAFiles() async {
  final String container;
  try {
    final resolved = await appGroupContainerPath();
    if (resolved == null) {
      return const MitmCaMirrorOutcome();
    }
    container = resolved;
  } catch (e) {
    commonPrint.log(
      'mirror MITM CA: App Group container unavailable: $e',
      logLevel: LogLevel.warning,
    );
    return const MitmCaMirrorOutcome();
  }
  final home = Directory(await appPath.homeDirPath);
  return mirrorMitmCAFilesFrom(homeDir: home, appGroupPath: container);
}

/// The testable core of [mirrorMitmCAFiles]: the paths are given,
/// so tests can point them at temp dirs. Never throws.
Future<MitmCaMirrorOutcome> mirrorMitmCAFilesFrom({
  required Directory homeDir,
  required String appGroupPath,
}) async {
  final copied = <String>[];
  final deleted = <String>[];
  final failures = <String>[];
  if (appGroupPath.isEmpty) {
    return const MitmCaMirrorOutcome();
  }
  final sourceDir = Directory(p.join(homeDir.path, mitmDirectoryName));
  final targetDir = Directory(p.join(appGroupPath, mitmDirectoryName));
  for (final name in _mitmCaFileNames) {
    try {
      final change = await _syncCaFile(
        File(p.join(sourceDir.path, name)),
        File(p.join(targetDir.path, name)),
      );
      if (change == _CaFileChange.copied) {
        copied.add(name);
      } else if (change == _CaFileChange.deleted) {
        deleted.add(name);
      }
    } catch (e) {
      failures.add('$name: $e');
      commonPrint.log(
        'mirror MITM CA $name: $e',
        logLevel: LogLevel.warning,
      );
    }
  }
  if (copied.isNotEmpty || deleted.isNotEmpty) {
    commonPrint.log(
      'mirror MITM CA: copied [${copied.join(', ')}]; '
      'deleted [${deleted.join(', ')}]',
    );
  }
  return MitmCaMirrorOutcome(
    copied: copied,
    deleted: deleted,
    failures: failures,
  );
}

enum _CaFileChange { copied, deleted, unchanged }

/// MuYu _syncFile, exactly: source missing -> delete the target if
/// it exists; target missing -> atomic copy; both exist -> copy when
/// the source size differs OR the source mtime is newer. The copy is
/// temp-file + rename in the target dir (same pattern as
/// CoreController.ensureAppGroupGeo): a partial file must never look
/// like a present file to the extension Core, which reads the CA on
/// load.
///
/// Deviation from Swift 251 (noted, not hidden): Swift also chmods
/// the key 0600 after copying. Dart has no chmod API, so the copy
/// lands with the default mode. The App Group container is only
/// readable by this app and its extension under the sandbox, so
/// this is hardening, not exposure.
Future<_CaFileChange> _syncCaFile(File source, File target) async {
  if (!await source.exists()) {
    if (await target.exists()) {
      await target.delete();
      return _CaFileChange.deleted;
    }
    return _CaFileChange.unchanged;
  }
  var copy = !await target.exists();
  if (!copy) {
    final sourceStat = await source.stat();
    final targetStat = await target.stat();
    copy =
        sourceStat.size != targetStat.size ||
        sourceStat.modified.isAfter(targetStat.modified);
  }
  if (!copy) {
    return _CaFileChange.unchanged;
  }
  await target.parent.create(recursive: true);
  final temp = File(
    p.join(target.parent.path, '.${p.basename(target.path)}.tmp-$uniqueId'),
  );
  try {
    await source.copy(temp.path);
    await temp.rename(target.path);
  } catch (_) {
    await temp.safeDelete();
    if (await target.exists()) {
      // Another writer got there first; its file wins.
      return _CaFileChange.unchanged;
    }
    rethrow;
  }
  return _CaFileChange.copied;
}
