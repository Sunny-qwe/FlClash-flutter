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
/// The construction starts from the Swift app's
/// (`TunnelManager.updateOnDemandRules`, concord-ios-245,
/// `Models/TunnelManager.swift:1359-1389`): one disconnect rule per
/// excluded SSID — `NEOnDemandRuleDisconnect` with `ssidMatch = [ssid]`,
/// disconnect rules first. Upstream FlClash v0.9.8's per-interface
/// rules follow: a Wi-Fi rule and a cellular rule, each disconnecting
/// when that interface is paused and connecting otherwise, then a
/// trailing connect rule (`NEOnDemandRuleConnect`, any interface) for
/// every other network, so the system auto-connects the VPN anywhere
/// that is not excluded or paused. Flutter's exclude list has no
/// per-SSID direct/disconnect action (the Swift app's `directSSIDs`),
/// so every excluded SSID is a disconnect SSID here (Swift's `direct`
/// set is empty).
enum OnDemandRuleKind { connect, disconnect }

/// The interface a rule matches (`NEOnDemandRule.interfaceTypeMatch`
/// on the Runner side).
enum OnDemandInterfaceType { any, wifi, cellular }

class OnDemandRuleSpec {
  const OnDemandRuleSpec.connect({
    this.interfaceType = OnDemandInterfaceType.any,
  }) : kind = OnDemandRuleKind.connect,
       ssidMatch = const [];

  const OnDemandRuleSpec.disconnect(
    this.ssidMatch, {
    this.interfaceType = OnDemandInterfaceType.wifi,
  }) : kind = OnDemandRuleKind.disconnect;

  final OnDemandRuleKind kind;

  /// The interface this rule matches.
  final OnDemandInterfaceType interfaceType;

  /// The SSIDs this rule matches. Empty unless this is an excluded-SSID
  /// disconnect rule.
  final List<String> ssidMatch;

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'interfaceType': interfaceType.name,
    // An empty ssidMatch must stay absent: on the Runner side a nil
    // `ssidMatch` matches every SSID, an empty array would match none.
    if (ssidMatch.isNotEmpty) 'ssidMatch': ssidMatch,
  };

  @override
  bool operator ==(Object other) {
    return other is OnDemandRuleSpec &&
        other.kind == kind &&
        other.interfaceType == interfaceType &&
        listEquals(other.ssidMatch, ssidMatch);
  }

  @override
  int get hashCode =>
      Object.hash(kind, interfaceType, Object.hashAll(ssidMatch));

  @override
  String toString() =>
      'OnDemandRuleSpec(kind: ${kind.name}, '
      'interfaceType: ${interfaceType.name}, ssidMatch: $ssidMatch)';
}

/// The Dart-side rule model: SSID lists plus the per-interface pause
/// switches -> the rules the Runner installs, in evaluation order:
/// excluded SSIDs (Wi-Fi disconnect), the Wi-Fi rule, the cellular
/// rule, then the any-interface connect fallback. With both pauses off
/// (the default) this keeps the old behaviour — connect everywhere
/// except the excluded SSIDs. Disabled means no rules at all (the
/// Runner then clears `onDemandRules` and sets
/// `isOnDemandEnabled = false`).
List<OnDemandRuleSpec> buildOnDemandRules({
  required bool enabled,
  required List<String> excludeSSIDs,
  bool wifiPause = false,
  bool cellularPause = false,
}) {
  if (!enabled) {
    return const [];
  }
  return [
    for (final ssid in excludeSSIDs) OnDemandRuleSpec.disconnect([ssid]),
    if (wifiPause)
      const OnDemandRuleSpec.disconnect(
        [],
        interfaceType: OnDemandInterfaceType.wifi,
      )
    else
      const OnDemandRuleSpec.connect(interfaceType: OnDemandInterfaceType.wifi),
    if (cellularPause)
      const OnDemandRuleSpec.disconnect(
        [],
        interfaceType: OnDemandInterfaceType.cellular,
      )
    else
      const OnDemandRuleSpec.connect(
        interfaceType: OnDemandInterfaceType.cellular,
      ),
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

Future<bool> _readPersistedBool(String key) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(key) ?? false;
  } catch (error) {
    commonPrint.log('read $key error $error', logLevel: LogLevel.warning);
    return false;
  }
}

Future<void> _persistBool(String key, bool value) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(key, value);
  } catch (error) {
    commonPrint.log('persist $key error $error', logLevel: LogLevel.warning);
  }
}

/// The persisted per-interface On-Demand pause switches (iOS only;
/// rendered by `OnDemandView` on iOS, upstream FlClash v0.9.8): pause
/// on other Wi-Fi networks, pause on cellular. Both default OFF, so a
/// fresh install keeps connecting everywhere except excluded SSIDs.
///
/// Stored apart from the config (own SharedPreferences keys), like the
/// enable switch. Changing either switch only re-applies the system
/// rules while On-Demand is on — [OnDemandEnabled] listens for that;
/// while it is off the new value is simply persisted for the next
/// enable.
typedef OnDemandPauseState = ({bool wifiPause, bool cellularPause});

@Riverpod(keepAlive: true)
class OnDemandPause extends _$OnDemandPause {
  static const _wifiPersistedKey = 'onDemandWifiPause';
  static const _cellularPersistedKey = 'onDemandCellularPause';

  bool _wifiExplicitSet = false;
  bool _cellularExplicitSet = false;
  Future<void>? _restoreFuture;

  /// Completes when the persisted values have been read (tests).
  @visibleForTesting
  Future<void> get restoreFuture => _restoreFuture ?? Future.value();

  @override
  OnDemandPauseState build() {
    _restoreFuture = _restore();
    return (wifiPause: false, cellularPause: false);
  }

  Future<void> _restore() async {
    final wifiPause = await _readPersistedBool(_wifiPersistedKey);
    final cellularPause = await _readPersistedBool(_cellularPersistedKey);
    if (!ref.mounted) {
      return;
    }
    // A toggle that already landed in this session is the user's live
    // intent; the (possibly stale) disk value must not overwrite it.
    state = (
      wifiPause: _wifiExplicitSet ? state.wifiPause : wifiPause,
      cellularPause: _cellularExplicitSet ? state.cellularPause : cellularPause,
    );
  }

  Future<void> setWifiPause(bool value) async {
    _wifiExplicitSet = true;
    if (state.wifiPause == value) {
      return;
    }
    state = (wifiPause: value, cellularPause: state.cellularPause);
    await _persistBool(_wifiPersistedKey, value);
  }

  Future<void> setCellularPause(bool value) async {
    _cellularExplicitSet = true;
    if (state.cellularPause == value) {
      return;
    }
    state = (wifiPause: state.wifiPause, cellularPause: value);
    await _persistBool(_cellularPersistedKey, value);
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
/// the switch toggles, the SSID lists change, or a pause switch
/// changes — never on launch.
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
    // Captured synchronously: _restore must not touch ref after an
    // async gap (the container may be gone by then).
    final pauseRestore = ref.read(onDemandPauseProvider.notifier).restoreFuture;
    _restoreFuture = _restore(pauseRestore);
    // The rules are re-applied whenever the SSID lists or the pause
    // switches change while On-Demand is on — the same trigger as the
    // switch itself.
    ref.listen(excludeSSIDsProvider, (previous, next) {
      if (previous != next && state) {
        unawaited(_apply(true, next));
      }
    });
    ref.listen(onDemandPauseProvider, (previous, next) {
      if (previous != next && state) {
        unawaited(_apply(true, ref.read(excludeSSIDsProvider)));
      }
    });
    return false;
  }

  Future<void> _restore(Future<void> pauseRestore) async {
    final enabled = await _readPersistedBool(_persistedKey);
    // Let the pause switches restore first: their listener above must
    // not re-apply on launch (an explicit stop suspended the rules;
    // only a manual start or a live toggle re-arms them), and it only
    // fires while this switch is already on.
    await pauseRestore;
    // A toggle that already landed in this session is the user's live
    // intent; the (possibly stale) disk value must not overwrite it.
    if (enabled && !_explicitSet && ref.mounted) {
      state = true;
    }
  }

  Future<void> setEnabled(bool value) async {
    _explicitSet = true;
    if (state == value) {
      return;
    }
    state = value;
    await _persistBool(_persistedKey, value);
    await _apply(value, ref.read(excludeSSIDsProvider));
  }

  Future<void> _apply(bool enabled, List<String> excludeSSIDs) async {
    final pause = ref.read(onDemandPauseProvider);
    final rules = buildOnDemandRules(
      enabled: enabled,
      excludeSSIDs: excludeSSIDs,
      wifiPause: pause.wifiPause,
      cellularPause: pause.cellularPause,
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
}
