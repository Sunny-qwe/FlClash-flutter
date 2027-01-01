// GENERATED CODE - DO NOT MODIFY BY HAND

part of '../on_demand.dart';

// **************************************************************************
// RiverpodGenerator
// **************************************************************************

// GENERATED CODE - DO NOT MODIFY BY HAND
// ignore_for_file: type=lint, type=warning

@ProviderFor(LocationPermissions)
final locationPermissionsProvider = LocationPermissionsProvider._();

final class LocationPermissionsProvider
    extends $NotifierProvider<LocationPermissions, WifiSsidPermission> {
  LocationPermissionsProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'locationPermissionsProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$locationPermissionsHash();

  @$internal
  @override
  LocationPermissions create() => LocationPermissions();

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(WifiSsidPermission value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<WifiSsidPermission>(value),
    );
  }
}

String _$locationPermissionsHash() =>
    r'e6e5d8a46af321983b65e81759facb07eee5f94c';

abstract class _$LocationPermissions extends $Notifier<WifiSsidPermission> {
  WifiSsidPermission build();
  @$mustCallSuper
  @override
  WhenComplete runBuild() {
    final ref = this.ref as $Ref<WifiSsidPermission, WifiSsidPermission>;
    final element =
        ref.element
            as $ClassProviderElement<
              AnyNotifier<WifiSsidPermission, WifiSsidPermission>,
              WifiSsidPermission,
              Object?,
              Object?
            >;
    return element.handleCreate(ref, build);
  }
}

@ProviderFor(BatteryOptimizationIgnored)
final batteryOptimizationIgnoredProvider =
    BatteryOptimizationIgnoredProvider._();

final class BatteryOptimizationIgnoredProvider
    extends $StreamNotifierProvider<BatteryOptimizationIgnored, bool> {
  BatteryOptimizationIgnoredProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'batteryOptimizationIgnoredProvider',
        isAutoDispose: true,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$batteryOptimizationIgnoredHash();

  @$internal
  @override
  BatteryOptimizationIgnored create() => BatteryOptimizationIgnored();
}

String _$batteryOptimizationIgnoredHash() =>
    r'57dec1c4aa0a54c5af1a6934a3d4f78407df8013';

abstract class _$BatteryOptimizationIgnored extends $StreamNotifier<bool> {
  Stream<bool> build();
  @$mustCallSuper
  @override
  WhenComplete runBuild() {
    final ref = this.ref as $Ref<AsyncValue<bool>, bool>;
    final element =
        ref.element
            as $ClassProviderElement<
              AnyNotifier<AsyncValue<bool>, bool>,
              AsyncValue<bool>,
              Object?,
              Object?
            >;
    return element.handleCreate(ref, build);
  }
}

@ProviderFor(OnDemandPause)
final onDemandPauseProvider = OnDemandPauseProvider._();

final class OnDemandPauseProvider
    extends $NotifierProvider<OnDemandPause, OnDemandPauseState> {
  OnDemandPauseProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'onDemandPauseProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$onDemandPauseHash();

  @$internal
  @override
  OnDemandPause create() => OnDemandPause();

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(OnDemandPauseState value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<OnDemandPauseState>(value),
    );
  }
}

String _$onDemandPauseHash() => r'2063afbb23c0ec34d8c817d245db6fe65ed11d1d';

abstract class _$OnDemandPause extends $Notifier<OnDemandPauseState> {
  OnDemandPauseState build();
  @$mustCallSuper
  @override
  WhenComplete runBuild() {
    final ref = this.ref as $Ref<OnDemandPauseState, OnDemandPauseState>;
    final element =
        ref.element
            as $ClassProviderElement<
              AnyNotifier<OnDemandPauseState, OnDemandPauseState>,
              OnDemandPauseState,
              Object?,
              Object?
            >;
    return element.handleCreate(ref, build);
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

@ProviderFor(OnDemandEnabled)
final onDemandEnabledProvider = OnDemandEnabledProvider._();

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
final class OnDemandEnabledProvider
    extends $NotifierProvider<OnDemandEnabled, bool> {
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
  OnDemandEnabledProvider._()
    : super(
        from: null,
        argument: null,
        retry: null,
        name: r'onDemandEnabledProvider',
        isAutoDispose: false,
        dependencies: null,
        $allTransitiveDependencies: null,
      );

  @override
  String debugGetCreateSourceHash() => _$onDemandEnabledHash();

  @$internal
  @override
  OnDemandEnabled create() => OnDemandEnabled();

  /// {@macro riverpod.override_with_value}
  Override overrideWithValue(bool value) {
    return $ProviderOverride(
      origin: this,
      providerOverride: $SyncValueProvider<bool>(value),
    );
  }
}

String _$onDemandEnabledHash() => r'53bfb939e48dc5629c3b5f3b84d2c2b1f587947d';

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

abstract class _$OnDemandEnabled extends $Notifier<bool> {
  bool build();
  @$mustCallSuper
  @override
  WhenComplete runBuild() {
    final ref = this.ref as $Ref<bool, bool>;
    final element =
        ref.element
            as $ClassProviderElement<
              AnyNotifier<bool, bool>,
              bool,
              Object?,
              Object?
            >;
    return element.handleCreate(ref, build);
  }
}
