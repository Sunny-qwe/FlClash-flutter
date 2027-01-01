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
/// Rule construction starts from the Swift app's
/// (`TunnelManager.updateOnDemandRules`, concord-ios-245,
/// `Models/TunnelManager.swift:1359-1389`): one
/// `NEOnDemandRuleDisconnect` per excluded SSID (`ssidMatch = [ssid]`,
/// disconnect rules first), then upstream FlClash v0.9.8's
/// per-interface rules — a Wi-Fi rule and a cellular rule
/// (`interfaceTypeMatch` `.wiFi` / `.cellular`, disconnect when that
/// interface is paused, connect otherwise) — then a trailing
/// any-interface `NEOnDemandRuleConnect` for every other network.
/// Disabled clears the rules (`onDemandRules = []`,
/// `isOnDemandEnabled = false`) and saves.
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
  /// "connect", "interfaceType": "any" | "wifi" | "cellular",
  /// "ssidMatch": [String]}]}` (`ssidMatch` only on excluded-SSID
  /// rules). Result: `true` when the rules were saved, a FlutterError
  /// otherwise.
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
    // excluded-SSID disconnects first, the per-interface rules next,
    // the trailing any-interface connect last. An unknown kind is
    // skipped rather than failing the whole call.
    var rules: [NEOnDemandRule] = []
    for spec in rawRules {
      guard let kind = spec["kind"] as? String else { continue }
      let rule: NEOnDemandRule
      switch kind {
      case "disconnect":
        rule = NEOnDemandRuleDisconnect()
      case "connect":
        rule = NEOnDemandRuleConnect()
      default:
        continue
      }
      switch spec["interfaceType"] as? String {
      case "wifi":
        rule.interfaceTypeMatch = .wiFi
      case "cellular":
        rule.interfaceTypeMatch = .cellular
      default:
        rule.interfaceTypeMatch = .any
      }
      // Only excluded-SSID rules carry ssidMatch; leaving it nil on
      // the interface rules matches every SSID (an empty array would
      // match none).
      if let ssidMatch = spec["ssidMatch"] as? [String], !ssidMatch.isEmpty {
        rule.ssidMatch = ssidMatch
      }
      rules.append(rule)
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
