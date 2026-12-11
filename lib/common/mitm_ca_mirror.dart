import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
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
///
/// The fingerprint fields are the first 8 hex digits of each home's
/// `ca.crt`, the same prefix the certificate card and the `auth:` log
/// segment show, or `none` / `invalid` when there is no readable
/// certificate. They make an app/extension CA split visible in the
/// exported log instead of leaving it to be inferred from
/// `mitm=false`.
class MitmCaMirrorOutcome {
  const MitmCaMirrorOutcome({
    this.copied = const [],
    this.deleted = const [],
    this.failures = const [],
    this.appFingerprint = 'none',
    this.extensionFingerprint = 'none',
  });

  final List<String> copied;
  final List<String> deleted;
  final List<String> failures;
  final String appFingerprint;
  final String extensionFingerprint;

  bool get changed => copied.isNotEmpty || deleted.isNotEmpty;
  bool get hasFailures => failures.isNotEmpty;
  bool get matches => appFingerprint == extensionFingerprint;
}

/// Mirrors the MITM CA (ca.crt + ca.key) from the app-private home
/// into the App Group container — the PacketTunnel extension Core's
/// home. The app-private home is the single source of truth.
///
/// The pair is compared by CONTENT, never by size or mtime. The old
/// size/mtime rule could keep a forked extension CA forever: two
/// generated CAs commonly have the same cert/key sizes, and a stale
/// App Group copy (left by the Swift app, an older routing bug, or a
/// reinstall that preserved the group container) is usually NEWER
/// than the app-private source, so "copy when size differs or source
/// is newer" answered "unchanged" on every run. Worse, judging the
/// two files independently could copy one and keep the other,
/// leaving a cert/key pair the Core refuses to load. Now: if either
/// file's bytes differ, BOTH are copied, so the extension always
/// holds one coherent pair — the app's.
///
/// Why this exists: the extension Core decrypts with whatever CA
/// sits in the App Group home, while the app's trust detection uses
/// the in-app Core (rpc_core_api.dart mitm.issueCertificate) and
/// shows the app-private CA as trusted. The config pins the app CA's
/// fingerprint (`ca-fingerprint`), and the Core's authority check
/// refuses ALL 443 decryption when its loaded CA is a different one
/// — so a forked extension CA looks exactly like "module in force,
/// hostnames synced, decrypt-tls=true, still mitm=false".
/// Best-effort: a failure is logged and this never throws, so a
/// mirror error can never fail startup or a VPN start.
Future<MitmCaMirrorOutcome> mirrorMitmCAFiles() async {
  final String container;
  try {
    final resolved = await appGroupContainerPath();
    if (resolved == null) {
      if (system.isIOS) {
        commonPrint.log(
          'mirror MITM CA: App Group container unavailable',
          logLevel: LogLevel.warning,
        );
      }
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
  if (appGroupPath.isEmpty) {
    return const MitmCaMirrorOutcome();
  }
  final sourceDir = Directory(p.join(homeDir.path, mitmDirectoryName));
  final targetDir = Directory(p.join(appGroupPath, mitmDirectoryName));
  final copied = <String>[];
  final deleted = <String>[];
  final failures = <String>[];

  Future<List<int>?> read(File file) async {
    try {
      return await file.exists() ? await file.readAsBytes() : null;
    } catch (e) {
      failures.add('${p.basename(file.path)}: $e');
      return null;
    }
  }

  final source = <String, List<int>?>{};
  final target = <String, List<int>?>{};
  for (final name in _mitmCaFileNames) {
    source[name] = await read(File(p.join(sourceDir.path, name)));
    target[name] = await read(File(p.join(targetDir.path, name)));
  }
  final appFingerprint = _fingerprintPrefix(source[mitmCaCertFileName]);

  if (source.values.any((bytes) => bytes == null)) {
    // No complete app CA (never generated, or a half pair): the
    // extension must not keep decrypting under a CA the app no
    // longer holds, so both target files go. A later generation
    // re-mirrors the fresh pair.
    if (source.values.any((bytes) => bytes != null)) {
      failures.add('incomplete app CA pair');
    }
    for (final name in _mitmCaFileNames) {
      if (target[name] == null) continue;
      try {
        await File(p.join(targetDir.path, name)).delete();
        deleted.add(name);
        target[name] = null;
      } catch (e) {
        failures.add('$name: $e');
      }
    }
  } else if (_mitmCaFileNames.any(
    (name) => !_sameBytes(source[name]!, target[name]),
  )) {
    try {
      await _copyPair(sourceDir, targetDir, source);
      copied.addAll(_mitmCaFileNames);
      for (final name in _mitmCaFileNames) {
        target[name] = source[name];
      }
    } catch (e) {
      failures.add('copy pair: $e');
      // Re-read the target so the log reports what the extension
      // actually holds after a failed copy, not what was intended.
      for (final name in _mitmCaFileNames) {
        target[name] = await read(File(p.join(targetDir.path, name)));
      }
    }
  }

  final outcome = MitmCaMirrorOutcome(
    copied: copied,
    deleted: deleted,
    failures: failures,
    appFingerprint: appFingerprint,
    extensionFingerprint: _fingerprintPrefix(target[mitmCaCertFileName]),
  );
  commonPrint.log(
    'mirror MITM CA: app=${outcome.appFingerprint}, '
    'ext=${outcome.extensionFingerprint}, '
    'copied [${copied.join(', ')}], deleted [${deleted.join(', ')}]'
    '${failures.isEmpty ? '' : ', failures [${failures.join('; ')}]'}',
    logLevel: failures.isEmpty ? LogLevel.info : LogLevel.warning,
  );
  return outcome;
}

bool _sameBytes(List<int> a, List<int>? b) {
  if (b == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Copies both files via temp files in the target dir, renamed into
/// place key-first (the order the Core itself writes a generated
/// pair). A partial file must never look like a present file to the
/// extension Core, which reads the CA on load / on the apply that
/// pins a fingerprint it does not hold yet.
Future<void> _copyPair(
  Directory sourceDir,
  Directory targetDir,
  Map<String, List<int>?> source,
) async {
  await targetDir.create(recursive: true);
  final temps = <String, File>{};
  try {
    for (final name in _mitmCaFileNames) {
      final temp = File(p.join(targetDir.path, '.$name.tmp-$uniqueId'));
      await temp.writeAsBytes(source[name]!, flush: true);
      temps[name] = temp;
    }
    for (final name in [mitmCaKeyFileName, mitmCaCertFileName]) {
      await temps[name]!.rename(p.join(targetDir.path, name));
      temps.remove(name);
    }
  } finally {
    for (final temp in temps.values) {
      await temp.safeDelete();
    }
  }
}

/// First 8 hex digits of the SHA-256 of the DER in a PEM `ca.crt`,
/// `none` when absent, `invalid` when unreadable as PEM.
String _fingerprintPrefix(List<int>? pemBytes) {
  if (pemBytes == null) return 'none';
  try {
    final body = const LineSplitter()
        .convert(utf8.decode(pemBytes, allowMalformed: true))
        .where((line) => line.isNotEmpty && !line.startsWith('-----'))
        .join();
    final der = base64.decode(body.trim());
    if (der.isEmpty) return 'invalid';
    return sha256.convert(der).toString().substring(0, 8).toUpperCase();
  } catch (_) {
    return 'invalid';
  }
}
