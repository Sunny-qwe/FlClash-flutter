import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// The CA mirror: the app pair is the source of truth and is compared
/// by content. Any byte difference copies BOTH files (a coherent
/// pair, never one stale half); no complete app pair deletes both
/// target files. Size/mtime must never keep a forked extension CA.
void main() {
  late Directory home;
  late Directory group;

  Future<File> writeCa(
    Directory dir,
    String name,
    String content, {
    DateTime? modified,
  }) async {
    final file = File(p.join(dir.path, mitmDirectoryName, name));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
    if (modified != null) {
      await file.setLastModified(modified);
    }
    return file;
  }

  Future<String> readCa(Directory dir, String name) =>
      File(p.join(dir.path, mitmDirectoryName, name)).readAsString();

  Future<bool> existsCa(Directory dir, String name) =>
      File(p.join(dir.path, mitmDirectoryName, name)).exists();

  Future<List<String>> listCa(Directory dir) async {
    final mitm = Directory(p.join(dir.path, mitmDirectoryName));
    if (!await mitm.exists()) {
      return [];
    }
    return [await for (final entity in mitm.list()) p.basename(entity.path)]
      ..sort();
  }

  setUp(() {
    home = Directory.systemTemp.createTempSync('mitm_ca_mirror_home');
    group = Directory.systemTemp.createTempSync('mitm_ca_mirror_group');
    addTearDown(() => home.deleteSync(recursive: true));
    addTearDown(() => group.deleteSync(recursive: true));
  });

  Future<MitmCaMirrorOutcome> mirror() =>
      mirrorMitmCAFilesFrom(homeDir: home, appGroupPath: group.path);

  test('copies both files when the target is missing, no temp left', () async {
    await writeCa(home, mitmCaCertFileName, 'cert-v1');
    await writeCa(home, mitmCaKeyFileName, 'key-v1');

    final outcome = await mirror();

    expect(outcome.copied, [mitmCaCertFileName, mitmCaKeyFileName]);
    expect(outcome.deleted, isEmpty);
    expect(outcome.failures, isEmpty);
    expect(outcome.changed, isTrue);
    expect(await readCa(group, mitmCaCertFileName), 'cert-v1');
    expect(await readCa(group, mitmCaKeyFileName), 'key-v1');
    expect(await listCa(group), [mitmCaCertFileName, mitmCaKeyFileName]);
  });

  test('does nothing when source and target are identical', () async {
    final at = DateTime.utc(2026, 12, 4, 10, 0, 0);
    await writeCa(home, mitmCaCertFileName, 'cert-v1', modified: at);
    await writeCa(home, mitmCaKeyFileName, 'key-v1', modified: at);
    await writeCa(group, mitmCaCertFileName, 'cert-v1', modified: at);
    await writeCa(group, mitmCaKeyFileName, 'key-v1', modified: at);

    final outcome = await mirror();

    expect(outcome.copied, isEmpty);
    expect(outcome.deleted, isEmpty);
    expect(outcome.failures, isEmpty);
    expect(outcome.changed, isFalse);
  });

  test('copies both when same-size content differs, even if the '
      'source is older (the forked-CA case)', () async {
    final older = DateTime.utc(2026, 12, 4, 9, 0, 0);
    final newer = DateTime.utc(2026, 12, 4, 10, 0, 0);
    await writeCa(home, mitmCaCertFileName, 'cert-app', modified: older);
    await writeCa(home, mitmCaKeyFileName, 'key--app', modified: older);
    await writeCa(group, mitmCaCertFileName, 'cert-ext', modified: newer);
    await writeCa(group, mitmCaKeyFileName, 'key--ext', modified: newer);

    final outcome = await mirror();

    expect(outcome.copied, [mitmCaCertFileName, mitmCaKeyFileName]);
    expect(await readCa(group, mitmCaCertFileName), 'cert-app');
    expect(await readCa(group, mitmCaKeyFileName), 'key--app');
  });

  test('one differing file copies the whole pair, never one half', () async {
    await writeCa(home, mitmCaCertFileName, 'cert-v1');
    await writeCa(home, mitmCaKeyFileName, 'key-v1');
    await writeCa(group, mitmCaCertFileName, 'cert-v1');
    await writeCa(group, mitmCaKeyFileName, 'key-stale');

    final outcome = await mirror();

    expect(outcome.copied, [mitmCaCertFileName, mitmCaKeyFileName]);
    expect(await readCa(group, mitmCaCertFileName), 'cert-v1');
    expect(await readCa(group, mitmCaKeyFileName), 'key-v1');
  });

  test('identical content is unchanged whatever the mtimes', () async {
    final older = DateTime.utc(2026, 12, 4, 9, 0, 0);
    final newer = DateTime.utc(2026, 12, 4, 10, 0, 0);
    await writeCa(home, mitmCaCertFileName, 'cert-v1', modified: older);
    await writeCa(home, mitmCaKeyFileName, 'key-v1', modified: older);
    await writeCa(group, mitmCaCertFileName, 'cert-v1', modified: newer);
    await writeCa(group, mitmCaKeyFileName, 'key-v1', modified: newer);

    final outcome = await mirror();

    expect(outcome.copied, isEmpty);
    expect(outcome.changed, isFalse);
  });

  test('deletes the target when the source is gone', () async {
    await writeCa(group, mitmCaCertFileName, 'cert-stale');
    await writeCa(group, mitmCaKeyFileName, 'key-stale');

    final outcome = await mirror();

    expect(outcome.deleted, [mitmCaCertFileName, mitmCaKeyFileName]);
    expect(outcome.copied, isEmpty);
    expect(await existsCa(group, mitmCaCertFileName), isFalse);
    expect(await existsCa(group, mitmCaKeyFileName), isFalse);
  });

  test('an incomplete app pair deletes both target files', () async {
    await writeCa(home, mitmCaCertFileName, 'cert-v1');
    await writeCa(group, mitmCaCertFileName, 'cert-stale');
    await writeCa(group, mitmCaKeyFileName, 'key-stale');

    final outcome = await mirror();

    expect(outcome.copied, isEmpty);
    expect(outcome.deleted, [mitmCaCertFileName, mitmCaKeyFileName]);
    expect(outcome.failures, contains('incomplete app CA pair'));
    expect(await existsCa(group, mitmCaCertFileName), isFalse);
    expect(await existsCa(group, mitmCaKeyFileName), isFalse);
  });

  test('reports both fingerprint prefixes for a real PEM pair', () async {
    // DER bytes 01 02 03, base64 AQID; sha256 prefix computed from
    // those bytes. Reserved material only — not a real CA.
    const pem =
        '-----BEGIN CERTIFICATE-----\nAQID\n'
        '-----END CERTIFICATE-----\n';
    await writeCa(home, mitmCaCertFileName, pem);
    await writeCa(home, mitmCaKeyFileName, 'key-v1');

    final outcome = await mirror();

    expect(outcome.appFingerprint, isNot('none'));
    expect(outcome.appFingerprint, isNot('invalid'));
    expect(outcome.appFingerprint.length, 8);
    expect(outcome.extensionFingerprint, outcome.appFingerprint);
    expect(outcome.matches, isTrue);
  });

  test('both missing is a no-op', () async {
    final outcome = await mirror();

    expect(outcome.copied, isEmpty);
    expect(outcome.deleted, isEmpty);
    expect(outcome.failures, isEmpty);
    expect(outcome.changed, isFalse);
  });

  test('an empty App Group path is a no-op', () async {
    await writeCa(home, mitmCaCertFileName, 'cert-v1');

    final outcome = await mirrorMitmCAFilesFrom(
      homeDir: home,
      appGroupPath: '',
    );

    expect(outcome.copied, isEmpty);
    expect(outcome.changed, isFalse);
  });

  test('the wrapper is a no-op without an App Group container', () async {
    // On this platform appGroupContainerPath() resolves to null
    // (no App Group outside iOS): the mirror returns empty and
    // never throws, so startup can never fail on this step.
    final outcome = await mirrorMitmCAFiles();

    expect(outcome.copied, isEmpty);
    expect(outcome.deleted, isEmpty);
    expect(outcome.failures, isEmpty);
  });
}
