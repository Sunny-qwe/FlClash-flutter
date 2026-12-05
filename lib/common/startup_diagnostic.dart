import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/plugins/app.dart';

/// The file the PacketTunnel extension writes into the App Group on every
/// stage change of a tunnel start (`recordStartup` in
/// PacketTunnelProvider.swift). The app never read it, so a VPN start
/// failure used to surface only as the generic "VPN 服务无法启动" banner;
/// the extension's own record is the one place that names the stage and
/// the error.
const startupDiagnosticFileName = 'vpn-startup.json';

/// A record only counts as "this run's" while it is this fresh. The
/// extension's Swift reader uses the same 180-second window.
const _startupDiagnosticFreshness = Duration(seconds: 180);

/// Swift's JSONEncoder writes dates deferred-to-date: seconds since
/// 2001-01-01, NOT Unix seconds.
final _startupDiagnosticEpoch = DateTime.utc(2001, 1, 1);

/// How many of the extension's step lines a log block / dialog carries.
/// The file keeps the last 60; the tail is where the failure is.
const _startupDiagnosticTailSteps = 10;

/// The extension's startup record for one tunnel start.
class StartupDiagnostic {
  /// The startup id the Runner passed to `startVPNTunnel`.
  final String id;

  /// Where the start got to: `extension-entered`, `configuration`,
  /// `core-configured`, `network-settings`, `tun-start`, `running`, or
  /// `startup-failed` / `stopped` (see [stoppedAfterRunning]).
  final String stage;

  /// The error text, or null on success. A `stopped` record carries the
  /// previous stage and error folded in ("停止前阶段：…").
  final String? detail;

  /// When the record was written.
  final DateTime date;

  /// The last up to 60 boot steps, `"HH:mm:ss.SSS <step>: <detail>"`.
  final List<String> steps;

  const StartupDiagnostic({
    required this.id,
    required this.stage,
    required this.detail,
    required this.date,
    required this.steps,
  });

  /// Null when the JSON is not a record at all: a missing id/stage or a
  /// non-numeric date. A wrong-typed detail or steps list is tolerated
  /// (dropped) rather than failing the whole record.
  static StartupDiagnostic? fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final stage = json['stage'];
    final date = json['date'];
    if (id is! String ||
        id.isEmpty ||
        stage is! String ||
        stage.isEmpty ||
        date is! num ||
        !date.isFinite) {
      return null;
    }
    final detail = json['detail'];
    final steps = json['steps'];
    return StartupDiagnostic(
      id: id,
      stage: stage,
      detail: detail is String ? detail : null,
      date: _startupDiagnosticEpoch.add(
        Duration(milliseconds: (date * 1000).round()),
      ),
      steps: steps is List
          ? [for (final step in steps) if (step is String) step]
          : const [],
    );
  }

  /// The last [_startupDiagnosticTailSteps] steps, oldest first.
  List<String> get lastSteps => steps.length <= _startupDiagnosticTailSteps
      ? steps
      : steps.sublist(steps.length - _startupDiagnosticTailSteps);

  /// True when this record describes a tunnel that came up and was then
  /// stopped (a user/system stop, or a later crash) rather than a start
  /// that failed: the extension folds the pre-stop stage into a `stopped`
  /// record's detail, so a `stopped` record whose previous stage was
  /// `running` is not a start failure.
  bool get stoppedAfterRunning =>
      stage == 'stopped' &&
      (detail?.contains('停止前阶段：running') ?? false);

  /// Whether this record is this run's: fresh enough, and (when the
  /// expected id is known) the same startup. Dart never learns the id —
  /// the Runner generates it in `handleStart` and does not return it —
  /// so in practice freshness is the only filter.
  bool isFresh(DateTime now, {String? expectedId}) {
    if (expectedId != null && id != expectedId) {
      return false;
    }
    final age = now.difference(date);
    return !age.isNegative && age <= _startupDiagnosticFreshness;
  }
}

/// Reads the extension's startup record for this run, or null when there
/// is none: no App Group container, no file, unreadable or corrupt JSON,
/// a record for another startup id, or one older than 180 seconds. Null
/// is itself diagnostic — the extension never ran, or the Runner never
/// handed it the tunnel — so this never throws.
Future<StartupDiagnostic?> readStartupDiagnostic({
  String? expectedId,
  DateTime? now,
}) async {
  try {
    final container = await appGroupContainerPath();
    if (container == null) {
      return null;
    }
    final raw = await File(
      '$container/$startupDiagnosticFileName',
    ).readAsString();
    final decoded = json.decode(raw);
    if (decoded is! Map<String, dynamic>) {
      return null;
    }
    final record = StartupDiagnostic.fromJson(decoded);
    if (record == null ||
        !record.isFresh(now ?? DateTime.now(), expectedId: expectedId)) {
      return null;
    }
    return record;
  } catch (_) {
    return null;
  }
}

/// The raw vpn-startup.json text for the diagnostics export, or null when
/// the file is missing or unreadable. Never throws.
Future<String?> readStartupDiagnosticRaw() async {
  try {
    final container = await appGroupContainerPath();
    if (container == null) {
      return null;
    }
    return await File(
      '$container/$startupDiagnosticFileName',
    ).readAsString();
  } catch (_) {
    return null;
  }
}

/// The file the extension's diagnostics writer keeps in the App
/// Group root (writeVPNDiagnostics in PacketTunnelProvider.swift):
/// pending-RPC counts, the last RPC reply time, traffic totals,
/// resident peaks — the liveness evidence the app log cannot see,
/// because the app only knows its requests went unanswered, never
/// what the extension observed.
const vpnDiagnosticsFileName = 'vpn-diagnostics.json';

/// The raw vpn-diagnostics.json text for the diagnostics export,
/// or null when missing or unreadable. Never throws.
Future<String?> readVpnDiagnosticsRaw() async {
  try {
    final container = await appGroupContainerPath();
    if (container == null) {
      return null;
    }
    return await File('$container/$vpnDiagnosticsFileName').readAsString();
  } catch (_) {
    return null;
  }
}

/// Runner-side request delivery counters, separate from extension liveness.
const bridgeDiagnosticsFileName = 'bridge-diagnostics.json';

Future<String?> readBridgeDiagnosticsRaw() async {
  try {
    final container = await appGroupContainerPath();
    if (container == null) return null;
    return await File('$container/$bridgeDiagnosticsFileName').readAsString();
  } catch (_) {
    return null;
  }
}

/// The directory the extension writes its stream snapshots into
/// (writeSnapshot in PacketTunnelProvider.swift): traffic,
/// connections, logs, dns, proxies, delay, route, engine. Those
/// files are the extension core's own view — on a tunnel whose
/// data the app cannot see, they are the only record of whether
/// anything actually flowed.
const extensionSnapshotsDirName = 'snapshots';

/// Every snapshot file's raw text, keyed by file name, sorted by
/// name. Empty when the container or directory is missing; one
/// unreadable file never sinks the others. Never throws.
Future<Map<String, String>> readExtensionSnapshots() async {
  try {
    final container = await appGroupContainerPath();
    if (container == null) {
      return const {};
    }
    final directory = Directory('$container/$extensionSnapshotsDirName');
    if (!await directory.exists()) {
      return const {};
    }
    final files = await directory.list().toList();
    files.sort((a, b) => a.path.compareTo(b.path));
    final snapshots = <String, String>{};
    for (final entry in files) {
      if (entry is! File || !entry.path.endsWith('.json')) {
        continue;
      }
      try {
        snapshots[entry.uri.pathSegments.last] = await entry.readAsString();
      } catch (_) {
        // Skip the unreadable one; the rest still travel.
      }
    }
    return snapshots;
  } catch (_) {
    return const {};
  }
}

/// One log block for [commonPrint.log], so the cause lands in the app log
/// the user exports: stage + detail + the last 10 steps.
String startupDiagnosticLogText(StartupDiagnostic record) {
  return [
    'vpn-startup: stage=${record.stage}',
    if (record.detail != null && record.detail!.isNotEmpty)
      'vpn-startup: detail=${record.detail}',
    for (final step in record.lastSteps) 'vpn-startup: $step',
  ].join('\n');
}

/// Short Chinese body for the failure dialog: stage + detail + the last
/// steps, or the plain no-record sentence when the extension left
/// nothing. This text is also what the dialog's copy button copies.
String startupDiagnosticDialogText(StartupDiagnostic? record) {
  if (record == null) {
    return '扩展没有留下本次启动记录（可能根本没有启动）。';
  }
  return [
    '阶段：${record.stage}',
    if (record.detail != null && record.detail!.isNotEmpty)
      '详情：${record.detail}',
    if (record.lastSteps.isNotEmpty) '最近步骤：',
    for (final step in record.lastSteps) step,
  ].join('\n');
}

/// Guidance appended to the failure dialog, keyed on the Runner's
/// start error. Honest, per-error, and never about signing: the user
/// confirmed 2026-12-04 that Flutter uses the SAME signing profile
/// as Swift, so the v0.1.12 "re-sign with the Swift profile"
/// paragraph was wrong and is deleted here — it must never come back.
/// - configurationDisabled: the saved VPN configuration's switch was
///   off (v0.1.12 device failure: a Swift-created Lumen config found
///   disabled). v0.1.13 enables it before every start, so a repeat
///   of this error means the enable did not stick — check Settings
///   for a Lumen entry.
/// - configurationInvalid: the system refused to create the VPN
///   configuration. Do not delete anything first: install over the
///   working Swift app instead (same bundle ID, the Lumen
///   configuration survives the overwrite).
/// - loadAllFromPreferences: the system could not read its saved VPN
///   preferences at all — a device-side preferences problem, not
///   something the app or its signing can fix.
/// Returns null for any other error, so only these cases get the
/// extra paragraph.
String? startupFailureGuidance(String? detail) {
  if (detail == null || detail.isEmpty) {
    return null;
  }
  if (detail.contains('configurationDisabled')) {
    return '系统 VPN 配置的开关是关着的，本版启动前会先把它打开再启动。'
        '如果还报这个错，请到“设置 → 通用 → VPN 与设备管理 → VPN”确认有没有 Lumen 这一项。';
  }
  if (detail.contains('configurationInvalid')) {
    return '系统拒绝创建 VPN 配置。请不要先删应用：直接在能正常用 VPN 的 Swift 版上覆盖安装本版，'
        '同一个包名下 Swift 建好的 Lumen 配置会留下来。';
  }
  if (detail.contains('loadAllFromPreferences')) {
    return '系统读不出已保存的 VPN 偏好设置，这是设备侧偏好设置的问题，与应用签名无关。'
        '可以试试重启手机后再启动一次。';
  }
  return null;
}
