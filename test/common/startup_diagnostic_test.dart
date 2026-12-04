import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/plugins/app.dart';
import 'package:flutter_test/flutter_test.dart';

/// The extension's record, as Swift's JSONEncoder writes it: `date` is
/// seconds since 2001-01-01 (deferredToDate), not Unix seconds.
void main() {
  late Directory group;
  final realAppGroupContainerPath = appGroupContainerPath;

  double epochSeconds(DateTime date) =>
      (date.millisecondsSinceEpoch -
          DateTime.utc(2001, 1, 1).millisecondsSinceEpoch) /
      1000;

  Future<void> writeRecord({
    required DateTime date,
    String id = 'startup-1',
    String stage = 'startup-failed',
    String? detail = 'config.apply: failed: boom [Core:1]',
    List<String>? steps,
  }) async {
    await File('${group.path}/$startupDiagnosticFileName').writeAsString(
      json.encode({
        'id': id,
        'stage': stage,
        'detail': detail,
        'date': epochSeconds(date),
        'steps': steps ?? const ['13:24:42.000 config.apply: failed: boom'],
      }),
    );
  }

  setUp(() {
    group = Directory.systemTemp.createTempSync('startup_diagnostic_test');
    addTearDown(() => group.deleteSync(recursive: true));
    addTearDown(() => appGroupContainerPath = realAppGroupContainerPath);
    appGroupContainerPath = () async => group.path;
  });

  test('a fresh record parses, with the 2001-epoch date converted', () async {
    final written = DateTime.utc(2026, 12, 4, 13, 24, 42);
    await writeRecord(date: written);

    final record = await readStartupDiagnostic(
      now: written.add(const Duration(seconds: 60)),
    );

    expect(record, isNotNull);
    expect(record!.id, 'startup-1');
    expect(record.stage, 'startup-failed');
    expect(record.detail, 'config.apply: failed: boom [Core:1]');
    expect(record.date, written);
    expect(record.steps, ['13:24:42.000 config.apply: failed: boom']);
  });

  test('a missing file returns the no-record sentinel', () async {
    expect(await readStartupDiagnostic(), isNull);
    expect(await readStartupDiagnosticRaw(), isNull);
  });

  test('a stale record returns the no-record sentinel', () async {
    final written = DateTime.utc(2026, 12, 4, 13, 24, 42);
    await writeRecord(date: written);

    expect(
      await readStartupDiagnostic(
        now: written.add(const Duration(minutes: 10)),
      ),
      isNull,
    );
  });

  test('corrupt JSON and a wrong-typed record return the sentinel', () async {
    final file = File('${group.path}/$startupDiagnosticFileName');
    await file.writeAsString('{not json');
    expect(await readStartupDiagnostic(), isNull);

    await file.writeAsString(
      json.encode({'id': 'x', 'stage': 'running', 'date': 'yesterday'}),
    );
    expect(await readStartupDiagnostic(), isNull);
  });

  test('an id mismatch returns the sentinel; a match parses', () async {
    final written = DateTime.utc(2026, 12, 4, 13, 24, 42);
    await writeRecord(date: written, id: 'startup-1');
    final now = written.add(const Duration(seconds: 10));

    expect(
      await readStartupDiagnostic(expectedId: 'startup-2', now: now),
      isNull,
    );
    expect(
      (await readStartupDiagnostic(expectedId: 'startup-1', now: now))?.id,
      'startup-1',
    );
  });

  test('the raw reader returns the file text for the export', () async {
    const raw =
        '{"id":"startup-1","stage":"running","detail":null,"date":1.0}';
    await File(
      '${group.path}/$startupDiagnosticFileName',
    ).writeAsString(raw);

    expect(await readStartupDiagnosticRaw(), raw);
  });

  test('the log block carries only the last 10 steps', () async {
    final written = DateTime.utc(2026, 12, 4, 13, 24, 42);
    await writeRecord(
      date: written,
      steps: [
        for (var i = 0; i < 12; i++)
          '13:24:4${i % 10}.000 step-${i.toString().padLeft(2, '0')}',
      ],
    );
    final record = await readStartupDiagnostic(
      now: written.add(const Duration(seconds: 10)),
    );

    final text = startupDiagnosticLogText(record!);
    expect(text, contains('vpn-startup: stage=startup-failed'));
    expect(text, contains('vpn-startup: detail=config.apply: failed: boom'));
    expect(text, isNot(contains('step-00')));
    expect(text, isNot(contains('step-01')));
    expect(text, contains('step-02'));
    expect(text, contains('step-11'));
  });

  test('the dialog says plainly when there is no record', () {
    expect(
      startupDiagnosticDialogText(null),
      '扩展没有留下本次启动记录（可能根本没有启动）。',
    );
  });

  test('a stopped record after running is not a start failure', () async {
    final written = DateTime.utc(2026, 12, 4, 13, 24, 42);
    await writeRecord(
      date: written,
      stage: 'stopped',
      detail: '停止前阶段：running；无扩展错误详情；',
    );
    final record = await readStartupDiagnostic(
      now: written.add(const Duration(seconds: 10)),
    );

    expect(record?.stoppedAfterRunning, isTrue);
  });

  test('failure guidance is per-error and never mentions re-signing', () {
    final disabled = startupFailureGuidance(
      'NEVPNErrorDomain:2 (configurationDisabled) — The configuration is disabled.',
    );
    expect(disabled, isNotNull);
    expect(disabled, contains('开关是关着的'));
    expect(disabled, contains('Lumen'));
    expect(disabled, isNot(contains('重新签名')));
    expect(disabled, isNot(contains('描述文件')));

    final invalid = startupFailureGuidance(
      'NEVPNErrorDomain:1 (configurationInvalid) — The configuration is invalid.',
    );
    expect(invalid, isNotNull);
    expect(invalid, contains('覆盖安装'));
    expect(invalid, contains('Swift'));
    expect(invalid, isNot(contains('重新签名')));
    expect(invalid, isNot(contains('描述文件')));

    // The Runner prefixes the failing withManager step (v0.1.13):
    // a loadAll failure is a device-side preferences problem.
    final loadAll = startupFailureGuidance(
      'loadAllFromPreferences failed: NEVPNErrorDomain:5 '
      '(configurationReadWriteFailed) — The configuration could not be read.',
    );
    expect(loadAll, isNotNull);
    expect(loadAll, contains('设备侧'));
    expect(loadAll, isNot(contains('重新签名')));
    expect(loadAll, isNot(contains('描述文件')));

    expect(
      startupFailureGuidance(
        'NEVPNErrorDomain:3 (connectionFailed) — The connection failed.',
      ),
      isNull,
    );
    expect(startupFailureGuidance(null), isNull);
    expect(startupFailureGuidance(''), isNull);
  });
}
