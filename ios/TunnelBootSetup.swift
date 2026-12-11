import Foundation

/// The same setup fields must reach config.apply for a forwarded profile and
/// for the staged fallback. AppCore and TunnelCore have different homes, so
/// relying on the latter's persisted selection silently restores an old node.
struct TunnelBootSetup {
  let overlay: [String: Any]?
  let selection: [String: String]
  let options: [String: Any]?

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
    "external-controller",
    "secret",
    "externalControllerCors",
    "external_controller_cors",
    "external-controller-cors",
    "external-controller-tls",
    "external-controller-unix",
    "external-controller-pipe",
  ]

  init(setup: [String: Any]) {
    overlay = (setup["base"] as? [String: Any])?["overlay"] as? [String: Any]
    selection = setup["selection"] as? [String: String] ?? [:]
    options = setup["options"] as? [String: Any]
  }

  /// Builds `config.apply` params matching Concord's `ConfigApplyParams`:
  /// `profile` carries only `{path}` (`ProfileRef`), while `overlay`,
  /// `selection`, and `options` are top-level keys. Putting `overlay` inside
  /// `profile` caused Concord to silently drop Flutter's MITM, custom rules,
  /// DNS overrides, sniffer, hosts, and `mixed-port` on every normal VPN boot.
  static func applyParams(
    configURL: URL,
    overlay: [String: Any]?,
    selection: [String: String],
    options: [String: Any]? = nil,
    homePath: String? = nil
  ) -> [String: Any] {
    var params: [String: Any] = [
      "profile": ["path": configURL.path],
      "selection": selection,
    ]
    if let overlay, !overlay.isEmpty {
      params["overlay"] = sanitizeOverlayForTunnel(overlay, homePath: homePath)
    }
    if let options, !options.isEmpty {
      params["options"] = options
    }
    return params
  }

  /// Rewrites app-sandbox absolute `path` entries inside `proxy-providers` /
  /// `rule-providers` for `type == "http"` providers to relative paths under
  /// the PacketTunnel extension's own home (App Group), and strips controller /
  /// `tun` keys that belong exclusively to the PacketTunnel extension host.
  static func sanitizeOverlayForTunnel(
    _ overlay: [String: Any],
    homePath: String? = nil
  ) -> [String: Any] {
    var sanitized = overlay
    for key in controllerManagedKeys { sanitized.removeValue(forKey: key) }
    sanitized.removeValue(forKey: "tun")
    let normalizedHome = homePath.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
    for section in ["proxy-providers", "rule-providers"] {
      guard var providers = sanitized[section] as? [String: Any] else { continue }
      var changed = false
      for (name, rawEntry) in providers {
        guard var entry = rawEntry as? [String: Any],
              let type = entry["type"] as? String,
              type.caseInsensitiveCompare("http") == .orderedSame,
              let path = entry["path"] as? String,
              path.hasPrefix("/") else { continue }
        if let normalizedHome, path.hasPrefix(normalizedHome) {
          continue
        }
        if let marker = path.range(of: "/providers/") {
          entry["path"] = "providers/" + String(path[marker.upperBound...])
        } else {
          entry.removeValue(forKey: "path")
        }
        providers[name] = entry
        changed = true
      }
      if changed {
        sanitized[section] = providers
      }
    }
    return sanitized
  }

  /// One-line summary of the `mitm` section and trusted-CA option in
  /// the final `config.apply` params, for the boot-step diagnostic:
  /// `enable`, `decrypt-tls`, the pinned fingerprint prefix, the
  /// hostname count, the exclusion (`-`) entries, the first entries
  /// in order, and whether `options.mitmTrustedCa` is absent (the
  /// config's pin governs), empty (the host trusts no CA — the Core
  /// then refuses all 443 decryption), or a fingerprint prefix.
  ///
  /// The app-side log can only show what Dart built; this reads the
  /// params after the legacy-overlay merge, i.e. what the extension
  /// Core was actually handed. The Core's decrypt list is
  /// first-match, so an exclusion ahead of a module hostname
  /// shadows it even though the list "contains" that hostname.
  static func mitmApplySummary(_ applyParams: [String: Any]) -> String {
    let options = applyParams["options"] as? [String: Any]
    let trustedCa: String
    if let raw = options?["mitmTrustedCa"] {
      let text = (raw as? String) ?? ""
      let hex = text.replacingOccurrences(of: ":", with: "").uppercased()
      trustedCa = hex.isEmpty ? "empty" : String(hex.prefix(8))
    } else {
      trustedCa = "absent"
    }
    let overlay = applyParams["overlay"] as? [String: Any]
    guard let mitm = overlay?["mitm"] as? [String: Any] else {
      return "mitm=absent, trustedCa=\(trustedCa)"
    }
    let fingerprint = (mitm["ca-fingerprint"] as? String) ?? ""
    let hex = fingerprint.replacingOccurrences(of: ":", with: "").uppercased()
    let fp = hex.isEmpty ? "none" : String(hex.prefix(8))
    let hosts = (mitm["hostname"] as? [Any])?.map { "\($0)" } ?? []
    let exclusions = hosts.filter { $0.hasPrefix("-") }
    let head = hosts.prefix(6).joined(separator: ",")
    let enable = (mitm["enable"] as? Bool).map { "\($0)" } ?? "absent"
    let decryptTls = (mitm["decrypt-tls"] as? Bool).map { "\($0)" } ?? "absent"
    return "enable=\(enable), decrypt-tls=\(decryptTls), fp=\(fp), "
      + "hosts=\(hosts.count), excl=[\(exclusions.joined(separator: ","))], "
      + "head=[\(head)], trustedCa=\(trustedCa)"
  }

  /// Extracts safe scalar general settings from the forwarded Flutter profile
  /// overlay for a startup `config.patch`. Keeps `mixed-port` usable even when
  /// booting from a raw profile without an overlay.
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

  /// Protects the extension's loopback controller, inherited utun runner, and
  /// provider cache paths when forwarding app JSON-RPC requests
  /// (`config.patch` / `config.apply`) into the PacketTunnel Core:
  /// - `config.patch`: removes controller keys so `127.0.0.1:9090` stays bound
  ///   with `tunnel-controller.json`'s secret, and removes `tun` because on iOS
  ///   `NEPacketTunnelProvider` owns the inherited utun via `tun.start` (Dart
  ///   always sends desktop `tun: {enable: false, device: "FlClash"}`, which
  ///   would make Concord's `reconcile_tun` close the running inherited TUN).
  /// - `config.apply`: removes controller keys from `params.host` (preserving
  ///   `hostCredential`) and rewrites app-sandbox HTTP provider paths inside
  ///   `params.overlay` to relative App Group paths.
  static func sanitizeForwardedRequest(
    _ request: [String: Any],
    homePath: String? = nil
  ) -> [String: Any] {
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
      guard var params = request["params"] as? [String: Any] else { return request }
      var changed = false
      if var host = params["host"] as? [String: Any] {
        for key in controllerManagedKeys { host.removeValue(forKey: key) }
        params["host"] = host
        changed = true
      }
      if let overlay = params["overlay"] as? [String: Any] {
        params["overlay"] = sanitizeOverlayForTunnel(overlay, homePath: homePath)
        changed = true
      }
      guard changed else { return request }
      var sanitized = request
      sanitized["params"] = params
      return sanitized
    default:
      return request
    }
  }
}
