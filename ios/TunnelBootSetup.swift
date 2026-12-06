import Foundation

/// The same setup fields must reach config.apply for a forwarded profile and
/// for the staged fallback. AppCore and TunnelCore have different homes, so
/// relying on the latter's persisted selection silently restores an old node.
struct TunnelBootSetup {
  let overlay: [String: Any]?
  let selection: [String: String]

  /// Host controller keys owned by the PacketTunnel extension's internal
  /// loopback HTTP controller (`127.0.0.1:9090` + `tunnel-controller.json`).
  /// Forwarding Flutter's desktop/user external-controller settings (empty by
  /// default, or a different secret) causes Concord's `adopt_host_controller`
  /// to close `127.0.0.1:9090` or replace its Bearer secret, breaking all
  /// controller-leg RPCs (`probe.outboundIp`, `route.check`, `probe.services`,
  /// `delay.*`) with `NSURLErrorCannotConnectToHost` / HTTP 401.
  private static let controllerManagedKeys: Set<String> = [
    "externalController",
    "external_controller",
    "secret",
    "externalControllerCors",
    "external_controller_cors",
  ]

  init(setup: [String: Any]) {
    overlay = (setup["base"] as? [String: Any])?["overlay"] as? [String: Any]
    selection = setup["selection"] as? [String: String] ?? [:]
  }

  static func applyParams(configURL: URL, overlay: [String: Any]?, selection: [String: String]) -> [String: Any] {
    var profile: [String: Any] = ["path": configURL.path]
    if let overlay, !overlay.isEmpty { profile["overlay"] = overlay }
    return ["profile": profile, "selection": selection]
  }

  /// Extracts safe scalar general settings from the forwarded Flutter profile
  /// overlay for a startup `config.patch`. Concord's `ProfileRef` carries only
  /// `path`, so `profile.overlay` is ignored during boot `config.apply`,
  /// leaving `mixed-port` at 0 when raw subscription YAML omits it and causing
  /// Dart to flash "混合端口不能是 0，已恢复为 7890" on attach.
  static func bootGeneralPatch(
    overlay: [String: Any]?,
    fallbackMixedPort: Int? = nil
  ) -> [String: Any] {
    var patch: [String: Any] = [:]
    let overlayPort = (overlay?["mixed-port"] as? NSNumber)?.intValue
    let usableOverlayPort = overlayPort.flatMap { (1...65535).contains($0) ? $0 : nil }
    let usableFallbackPort = fallbackMixedPort.flatMap { (1...65535).contains($0) ? $0 : nil }
    patch["mixedPort"] = usableOverlayPort ?? usableFallbackPort ?? 7890
    if let allowLan = overlay?["allow-lan"] as? Bool {
      patch["allowLan"] = allowLan
    }
    if let mode = overlay?["mode"] as? String, !mode.isEmpty {
      patch["mode"] = mode
    }
    if let logLevel = overlay?["log-level"] as? String, !logLevel.isEmpty {
      patch["logLevel"] = logLevel
    }
    if let findProcessMode = overlay?["find-process-mode"] as? String,
       !findProcessMode.isEmpty {
      patch["findProcessMode"] = findProcessMode
    }
    if let geoAutoUpdate = overlay?["geo-auto-update"] as? Bool {
      patch["geoAutoUpdate"] = geoAutoUpdate
    }
    if let geoUpdateInterval = (overlay?["geo-update-interval"] as? NSNumber)?.intValue,
       geoUpdateInterval > 0 {
      patch["geoUpdateInterval"] = geoUpdateInterval
    }
    return patch
  }

  /// Protects the extension's loopback controller and inherited utun runner
  /// when forwarding app JSON-RPC requests (`config.patch` / `config.apply`)
  /// into the PacketTunnel Core:
  /// - `config.patch`: removes controller keys so `127.0.0.1:9090` stays bound
  ///   with `tunnel-controller.json`'s secret, and removes `tun` because on iOS
  ///   `NEPacketTunnelProvider` owns the inherited utun via `tun.start` (Dart
  ///   always sends desktop `tun: {enable: false, device: "FlClash"}`, which
  ///   would make Concord's `reconcile_tun` close the running inherited TUN).
  /// - `config.apply`: removes controller keys from `params.host` while
  ///   preserving `hostCredential` and all other fields.
  static func sanitizeForwardedRequest(_ request: [String: Any]) -> [String: Any] {
    guard let method = request["method"] as? String else { return request }
    switch method {
    case "config.patch":
      guard var params = request["params"] as? [String: Any] else { return request }
      for key in controllerManagedKeys { params.removeValue(forKey: key) }
      params.removeValue(forKey: "tun")
      var sanitized = request
      sanitized["params"] = params
      return sanitized
    case "config.apply":
      guard var params = request["params"] as? [String: Any],
            var host = params["host"] as? [String: Any] else { return request }
      for key in controllerManagedKeys { host.removeValue(forKey: key) }
      params["host"] = host
      var sanitized = request
      sanitized["params"] = params
      return sanitized
    default:
      return request
    }
  }
}
