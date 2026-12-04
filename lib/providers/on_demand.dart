import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/plugins/battery.dart';
import 'package:fl_clash/plugins/wifi_ssid.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app.dart';
import 'config.dart';

part 'generated/on_demand.g.dart';

@Riverpod(keepAlive: true)
class LocationPermissions extends _$LocationPermissions {
  bool _requesting = false;
  bool _autoRequested = false;

  @override
  WifiSsidPermission build() => WifiSsidPermission.denied;

  /// Only a request can tell a permanent denial apart, so a check leaves that
  /// answer in place until it sees the grant.
  Future<void> refresh() async {
    if (ref.read(safeModeProvider)) {
      return;
    }
    final WifiSsidPermission permission;
    try {
      permission = await wifiSsidManager.checkPermission();
    } catch (error) {
      commonPrint.log(
        'checkPermission error $error',
        logLevel: LogLevel.warning,
      );
      return;
    }
    if (permission == WifiSsidPermission.granted ||
        state != WifiSsidPermission.permanentlyDenied) {
      state = permission;
    }
    if (ref.read(excludeSSIDsProvider).isEmpty) {
      _autoRequested = false;
      return;
    }
    if (permission != WifiSsidPermission.denied || _autoRequested) {
      return;
    }
    try {
      _autoRequested = await request() != null;
    } on PlatformException catch (error) {
      commonPrint.log(
        'requestPermission error $error',
        logLevel: LogLevel.warning,
      );
    }
  }

  /// Null while another request is showing, so only the caller that raised
  /// the prompt follows up on the answer.
  Future<WifiSsidPermission?> request() async {
    if (_requesting) {
      return null;
    }
    _requesting = true;
    try {
      final permission = await wifiSsidManager.requestPermission();
      state = permission;
      return permission;
    } finally {
      _requesting = false;
    }
  }
}

@riverpod
class BatteryOptimizationIgnored extends _$BatteryOptimizationIgnored {
  bool _requesting = false;

  @protected
  BatteryOptimization? get plugin => batteryOptimization;

  @override
  Stream<bool> build() => plugin?.onChanged ?? Stream.value(true);

  Future<void> request() async {
    final plugin = this.plugin;
    if (plugin == null || _requesting) {
      return;
    }
    _requesting = true;
    try {
      await plugin.requestIgnore();
    } on PlatformException catch (error) {
      commonPrint.log(
        'requestIgnoreOptimizations error $error',
        logLevel: LogLevel.warning,
      );
    } finally {
      _requesting = false;
    }
  }
}

/// One system On-Demand rule, as the Runner installs it on the saved
/// NETunnelProviderManager (see `OnDemandManager` in
/// `ios/Runner/OnDemandManager.swift`).
///
/// The construction mirrors the Swift app exactly
/// (`TunnelManager.updateOnDemandRules`, concord-ios-245,
/// `Models/TunnelManager.swift:1359-1389`): one disconnect rule per
/// excluded SSID — `NEOnDemandRuleDisconnect` with `ssidMatch = [ssid]`,
/// disconnect rules first — then a single trailing connect rule
/// (`NEOnDemandRuleConnect`) for every other network, so the system
/// auto-connects the VPN anywhere that is not excluded. With no
/// excluded SSIDs the single connect rule means "always connect on
/// demand". Flutter's exclude list has no per-SSID direct/disconnect
/// action (the Swift app's `directSSIDs`), so every excluded SSID is a
/// disconnect SSID here (Swift's `direct` set is empty).
enum OnDemandRuleKind { connect, disconnect }

class OnDemandRuleSpec {
  const OnDemandRuleSpec.connect()
    : kind = OnDemandRuleKind.connect,
      ssidMatch = const [];

  const OnDemandRuleSpec.disconnect(this.ssidMatch)
    : kind = OnDemandRuleKind.disconnect;

  final OnDemandRuleKind kind;

  /// The SSIDs this rule matches. Empty for the trailing connect rule.
  final List<String> ssidMatch;

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    if (kind == OnDemandRuleKind.disconnect) 'ssidMatch': ssidMatch,
  };

  @override
  bool operator ==(Object other) {
    return other is OnDemandRuleSpec &&
        other.kind == kind &&
        listEquals(other.ssidMatch, ssidMatch);
  }

  @override
  int get hashCode => Object.hash(kind, Object.hashAll(ssidMatch));

  @override
  String toString() =>
      'OnDemandRuleSpec(kind: ${kind.name}, ssidMatch: $ssidMatch)';
}

/// The Dart-side rule model: SSID lists -> the rules the Runner
/// installs. Disabled means no rules at all (the Runner then clears
/// `onDemandRules` and sets `isOnDemandEnabled = false`).
List<OnDemandRuleSpec> buildOnDemandRules({
  required bool enabled,
  required List<String> excludeSSIDs,
}) {
  if (!enabled) {
    return const [];
  }
  return [
    for (final ssid in excludeSSIDs) OnDemandRuleSpec.disconnect([ssid]),
    const OnDemandRuleSpec.connect(),
  ];
}

/// The `setOnDemand` method on the `com.follow.clash/service` channel:
/// the Dart side owns the state (the rules built by
/// [buildOnDemandRules]), the Runner owns the manager. Returns false
/// when the Runner has no handler or the save fails; never throws.
class OnDemandRuleChannel {
  const OnDemandRuleChannel([
    this._channel = const MethodChannel('$packageName/service'),
  ]);

  final MethodChannel _channel;

  Future<bool> apply({
    required bool enabled,
    required List<OnDemandRuleSpec> rules,
  }) async {
    try {
      return await _channel.invokeMethod<bool>('setOnDemand', {
            'enabled': enabled,
            'rules': rules.map((rule) => rule.toJson()).toList(),
          }) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}

/// Opens this app's page in iOS Settings
/// (`UIApplication.openSettingsURLString`), the iOS replacement for
/// Android's `App.openAppSettings()` — `app` is null on iOS, so the
/// Android call is a no-op there (audit #7). The Runner answers it with
/// the same handler shape as v0.1.8's `openCertificateSettings`.
/// Returns false when the Runner has no handler; never throws.
Future<bool> openIosAppSettings() async {
  try {
    return await const MethodChannel(
              '$packageName/app',
            ).invokeMethod<bool>('openAppSettings') ??
        false;
  } on MissingPluginException {
    return false;
  } on PlatformException {
    return false;
  }
}

/// The persisted On-Demand enable switch (iOS only; the switch is
/// rendered by `OnDemandView` on iOS). Default OFF, like the Swift app
/// (`OnDemandStore.enabled`, concord-ios-245): a fresh install never
/// auto-starts the VPN until the user explicitly turns it on.
///
/// The flag is stored apart from the config (SharedPreferences key
/// below), so it is never carried by a backup and never touches the
/// core config. The system rules themselves persist on the saved
/// `NETunnelProviderManager`, so enabling only (re-)applies them when
/// the switch toggles or the SSID lists change — never on launch.
@Riverpod(keepAlive: true)
class OnDemandEnabled extends _$OnDemandEnabled {
  static const _persistedKey = 'onDemandEnabled';

  bool _explicitSet = false;
  Future<void>? _restoreFuture;

  /// Completes when the persisted value has been read (tests).
  @visibleForTesting
  Future<void> get restoreFuture => _restoreFuture ?? Future.value();

  @override
  bool build() {
    _restoreFuture = _restore();
    // The rules are re-applied whenever the SSID lists change while
    // On-Demand is on — the same trigger as the switch itself.
    ref.listen(excludeSSIDsProvider, (previous, next) {
      if (previous != next && state) {
        unawaited(_apply(true, next));
      }
    });
    return false;
  }

  Future<void> _restore() async {
    final enabled = await _readPersistedEnabled();
    // A toggle that already landed in this session is the user's live
    // intent; the (possibly stale) disk value must not overwrite it.
    if (enabled && !_explicitSet) {
      state = true;
    }
  }

  Future<void> setEnabled(bool value) async {
    _explicitSet = true;
    if (state == value) {
      return;
    }
    state = value;
    await _persistEnabled(value);
    await _apply(value, ref.read(excludeSSIDsProvider));
  }

  Future<void> _apply(bool enabled, List<String> excludeSSIDs) async {
    final rules = buildOnDemandRules(
      enabled: enabled,
      excludeSSIDs: excludeSSIDs,
    );
    final applied = await const OnDemandRuleChannel().apply(
      enabled: enabled,
      rules: rules,
    );
    if (!applied) {
      commonPrint.log(
        'setOnDemand not applied (enabled=$enabled, rules=${rules.length})',
        logLevel: LogLevel.warning,
      );
    }
  }

  Future<bool> _readPersistedEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_persistedKey) ?? false;
    } catch (error) {
      commonPrint.log(
        'read onDemandEnabled error $error',
        logLevel: LogLevel.warning,
      );
      return false;
    }
  }

  Future<void> _persistEnabled(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_persistedKey, value);
    } catch (error) {
      commonPrint.log(
        'persist onDemandEnabled error $error',
        logLevel: LogLevel.warning,
      );
    }
  }
}
