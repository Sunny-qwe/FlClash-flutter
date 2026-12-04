import 'dart:io';

import 'package:fl_clash/core/controller.dart';
import 'package:fl_clash/plugins/app.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('cleanupLegacyOverlayFiles (v0.1.11)', () {
    late Directory group;
    final realAppGroupContainerPath = appGroupContainerPath;

    setUp(() {
      group = Directory.systemTemp.createTempSync('legacy_overlay_group');
      addTearDown(() {
        group.deleteSync(recursive: true);
      });
      addTearDown(() => appGroupContainerPath = realAppGroupContainerPath);
      appGroupContainerPath = () async => group.path;
    });

    List<Directory> backupDirs() => group
        .listSync()
        .whereType<Directory>()
        .where((dir) => dir.path.contains('legacy-backup-'))
        .toList();

    test('moves all ten legacy files into one backup dir, leaves the rest',
        () async {
      for (final name in CoreController.legacyOverlayFileNames) {
        File('${group.path}/$name').writeAsStringSync('stale $name');
      }
      // A file the Flutter app itself writes must stay put.
      File('${group.path}/config.yaml').writeAsStringSync('proxies: []');
      File('${group.path}/tunnel.json').writeAsStringSync('{}');

      await CoreController.cleanupLegacyOverlayFiles();

      final backups = backupDirs();
      expect(backups, hasLength(1));
      expect(
        backups.single.path.split('/').last,
        startsWith('legacy-backup-'),
      );
      final moved = backups.single
          .listSync()
          .map((entity) => entity.path.split('/').last)
          .toSet();
      expect(moved, CoreController.legacyOverlayFileNames.toSet());
      for (final name in CoreController.legacyOverlayFileNames) {
        expect(
          File('${backups.single.path}/$name').readAsStringSync(),
          'stale $name',
        );
        expect(File('${group.path}/$name').existsSync(), isFalse);
      }
      expect(File('${group.path}/config.yaml').readAsStringSync(), 'proxies: []');
      expect(File('${group.path}/tunnel.json').readAsStringSync(), '{}');
    });

    test('skips missing files and creates no backup dir when nothing is stale',
        () async {
      File('${group.path}/mitm.json').writeAsStringSync('stale');
      File('${group.path}/config.yaml').writeAsStringSync('proxies: []');

      await CoreController.cleanupLegacyOverlayFiles();

      final backups = backupDirs();
      expect(backups, hasLength(1));
      expect(backups.single.listSync().length, 1);
      expect(
        File('${backups.single.path}/mitm.json').readAsStringSync(),
        'stale',
      );
      expect(File('${group.path}/config.yaml').existsSync(), isTrue);

      // A clean container: no backup directory at all.
      for (final entity in group.listSync()) {
        entity.deleteSync(recursive: true);
      }
      await CoreController.cleanupLegacyOverlayFiles();

      expect(backupDirs(), isEmpty);
      expect(group.listSync(), isEmpty);
    });

    test('a second run is a no-op', () async {
      for (final name in CoreController.legacyOverlayFileNames) {
        File('${group.path}/$name').writeAsStringSync('stale $name');
      }

      await CoreController.cleanupLegacyOverlayFiles();
      final firstRun = backupDirs();
      expect(firstRun, hasLength(1));

      await CoreController.cleanupLegacyOverlayFiles();

      // No new backup directory, and the files stay where the first run
      // put them.
      expect(backupDirs(), hasLength(1));
      expect(backupDirs().single.path, firstRun.single.path);
      expect(
        backupDirs().single.listSync().length,
        CoreController.legacyOverlayFileNames.length,
      );
    });

    test('returns without throwing when the container is unavailable',
        () async {
      appGroupContainerPath = () async => null;

      await CoreController.cleanupLegacyOverlayFiles();

      expect(group.listSync(), isEmpty);
    });

    test('returns without throwing when resolving the container throws',
        () async {
      appGroupContainerPath = () async => throw StateError('no runner');

      await CoreController.cleanupLegacyOverlayFiles();

      expect(group.listSync(), isEmpty);
    });
  });
}
