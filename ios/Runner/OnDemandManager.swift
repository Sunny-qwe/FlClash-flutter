import Flutter
import Foundation
import NetworkExtension

/// System-level On-Demand rules for the Flutter app (audit #6, v0.1.10).
///
/// The Dart side owns the state — the enable switch plus the exclude-SSID
/// list, built into rule specs by `buildOnDemandRules`
/// (`lib/providers/on_demand.dart`) — and this manager owns the saved
/// `NETunnelProviderManager`: it installs the rules and saves the
/// preferences, so iOS itself auto-starts the VPN on the user's chosen
/// networks even when the app is closed.
///
/// Rule construction mirrors the Swift app exactly
/// (`TunnelManager.updateOnDemandRules`, concord-ios-245,
/// `Models/TunnelManager.swift:1359-1389`): one
/// `NEOnDemandRuleDisconnect` per excluded SSID (`ssidMatch = [ssid]`,
/// disconnect rules first), then a single trailing
/// `NEOnDemandRuleConnect` for every other network. Disabled clears the
/// rules (`onDemandRules = []`, `isOnDemandEnabled = false`) and saves.
/// The manager must be saved for the rules to take effect; a failure
/// surfaces to the caller as a FlutterError instead of being swallowed.
///
/// The manager is loaded (or created) here instead of reusing
/// `ConcordTunnelPlugin.withManager`, which is private to that file:
/// `loadAllFromPreferences` matched by provider bundle ID, then the
/// same create-and-save path. That loads a second manager instance
/// beside the plugin's cached one — safe because the plugin never saves
/// its cached manager back (its only `saveToPreferences` is the create
/// path inside `withManager`), so nothing here can be clobbered by a
/// later start/stop, and nothing here clobbers the plugin's instance.
///
/// Suspend/re-arm (v0.1.10, the Swift app's O1/O2 — the v0.2.31 "VPN
/// 关不了" fix): the rules are installed only while the VPN is running.
/// An explicit stop suspends them — `ConcordTunnelPlugin.handleStop`
/// calls `suspendRules()` below, which clears `onDemandRules` and
/// turns `isOnDemandEnabled` off without touching the Dart-side
/// preference — so the system can never restart a tunnel the user
/// asked to stay off. A manual start re-arms them: Dart
/// `CoreIos.startListener` re-applies the standing rules when the
/// switch is on. The Dart-side preference is the single source of
/// truth; the manager only ever holds the installed copy.
enum OnDemandManager {
  static let providerBundleID = "com.flclash.ios.sunny.PacketTunnel"
  static let serverAddress = "FlClash"

  /// Handles `setOnDemand` on the `com.follow.clash/service` channel.
  /// Arguments: `{"enabled": Bool, "rules": [{"kind": "disconnect" |
  /// "connect", "ssidMatch": [String]}]}`. Result: `true` when the
  /// rules were saved, a FlutterError otherwise.
  static func handleSetOnDemand(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard let args = call.arguments as? [String: Any],
          let enabled = args["enabled"] as? Bool,
          let rawRules = args["rules"] as? [[String: Any]] else {
      result(
        FlutterError(
          code: "bad_args",
          message: "setOnDemand expects {enabled: Bool, rules: [[String: Any]]}",
          details: nil
        )
      )
      return
    }
    // Translate the Dart rule model into NEOnDemandRules, in order:
    // disconnect rules first, the trailing connect rule last. An
    // unknown kind is skipped rather than failing the whole call.
    var rules: [NEOnDemandRule] = []
    for spec in rawRules {
      guard let kind = spec["kind"] as? String else { continue }
      switch kind {
      case "disconnect":
        let rule = NEOnDemandRuleDisconnect()
        rule.ssidMatch = spec["ssidMatch"] as? [String] ?? []
        rules.append(rule)
      case "connect":
        rules.append(NEOnDemandRuleConnect())
      default:
        continue
      }
    }
    loadManager { managerResult in
      switch managerResult {
      case .success(let manager):
        if enabled {
          manager.onDemandRules = rules
          manager.isOnDemandEnabled = true
        } else {
          manager.onDemandRules = []
          manager.isOnDemandEnabled = false
        }
        manager.saveToPreferences { error in
          if let error {
            result(
              FlutterError(
                code: "save_failed",
                message: error.localizedDescription,
                details: nil
              )
            )
          } else {
            result(true)
          }
        }
      case .failure(let error):
        result(
          FlutterError(
            code: "no_manager",
            message: error.localizedDescription,
            details: nil
          )
        )
      }
    }
  }

  /// Suspends the installed On-Demand rules without touching the
  /// Dart-side preference: clears `onDemandRules` and turns
  /// `isOnDemandEnabled` off, then saves. Called from
  /// `ConcordTunnelPlugin.handleStop` before the tunnel is stopped —
  /// an explicit stop must win over On-Demand, or iOS restarts the
  /// tunnel on the next network change (Swift v0.2.31 "VPN 关不了";
  /// `OnDemandStore.suspendRules`). Best-effort: a save failure is
  /// only logged, never reported — clearing must never block the stop
  /// itself. The rules are re-installed on the next manual start
  /// (Dart `CoreIos.startListener` re-applies them when the switch
  /// is on).
  static func suspendRules(completion: @escaping () -> Void = {}) {
    loadManager { managerResult in
      guard case .success(let manager) = managerResult else {
        DispatchQueue.main.async { completion() }
        return
      }
      guard manager.isOnDemandEnabled || !(manager.onDemandRules?.isEmpty ?? true) else {
        DispatchQueue.main.async { completion() }
        return
      }
      manager.onDemandRules = []
      manager.isOnDemandEnabled = false
      manager.saveToPreferences { error in
        if let error {
          NSLog(
            "[OnDemandManager] suspend save failed: \(error.localizedDescription)"
          )
        }
        DispatchQueue.main.async { completion() }
      }
    }
  }

  /// Loads the saved manager for our provider bundle ID, or creates and
  /// saves one on first launch. Mirrors
  /// `ConcordTunnelPlugin.withManager` (same file's create path,
  /// including the reload after save so the instance is the persisted
  /// one).
  private static func loadManager(
    _ completion: @escaping (Result<NETunnelProviderManager, Error>) -> Void
  ) {
    NETunnelProviderManager.loadAllFromPreferences { managers, error in
      if let error {
        completion(.failure(error))
        return
      }
      if let existing = managers?.first(where: { manager in
        (manager.protocolConfiguration as? NETunnelProviderProtocol)?
          .providerBundleIdentifier == providerBundleID
      }) {
        completion(.success(existing))
        return
      }
      let created = NETunnelProviderManager()
      created.localizedDescription = serverAddress
      let proto = NETunnelProviderProtocol()
      proto.providerBundleIdentifier = providerBundleID
      proto.serverAddress = serverAddress
      created.protocolConfiguration = proto
      created.isEnabled = true
      created.saveToPreferences { error in
        if let error {
          completion(.failure(error))
          return
        }
        created.loadFromPreferences { error in
          if let error {
            completion(.failure(error))
            return
          }
          completion(.success(created))
        }
      }
    }
  }
}
