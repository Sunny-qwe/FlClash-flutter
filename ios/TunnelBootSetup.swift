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

  /// The old overlay as concord 597a1daa compose patch entries: each
  /// key replaces its section, rules go first, `x-append-proxy-groups`
  /// (task.dart's missing-`流媒体` fallback) is appended to the
  /// profile's groups, and the profile's own controller/secret never
  /// survive. Mirrors Dart's composePatchOf (rpc_core_api.dart).
  static func composePatch(overlay: [String: Any]) -> [[String: Any]] {
    var patch: [[String: Any]] = []
    for key in ["external-controller", "external-controller-tls",
                "external-controller-unix", "external-controller-pipe", "secret"]
    where overlay[key] == nil {
      patch.append(["op": "delete", "path": "/\(key)"])
    }
    // A null overlay value means "absent" (profile.inspect's light
    // config nulls the bulk sections); replacing with null would
    // wipe the profile's own section.
    for key in overlay.keys.sorted()
    where key != "rules" && key != "x-append-proxy-groups"
      && !(overlay[key] is NSNull) {
      let escaped = key.replacingOccurrences(of: "~", with: "~0")
        .replacingOccurrences(of: "/", with: "~1")
      patch.append(["op": "replace", "path": "/\(escaped)", "value": overlay[key]!])
    }
    if let appended = overlay["x-append-proxy-groups"] as? [Any], !appended.isEmpty {
      patch.append(["op": "append", "path": "/proxy-groups", "value": appended])
    }
    if let rules = overlay["rules"] as? [Any], !rules.isEmpty {
      patch.append(["op": "prepend", "path": "/rules", "value": rules])
    }
    return patch
  }

  /// Builds `config.apply` params for concord 597a1daa: the profile is
  /// a compose source whose inbounds/system keys are restricted
  /// before the overlay patch runs, mirroring the old overlay apply
  /// (profile ports/listeners never open on their own).
  static func applyParams(
    configURL: URL,
    overlay: [String: Any]?,
    selection: [String: String],
    options: [String: Any]? = nil,
    homePath: String? = nil
  ) -> [String: Any] {
    var compose: [String: Any] = [
      "source": ["path": configURL.path, "inbounds": false, "system": false],
    ]
    let patch = composePatch(
      overlay: sanitizeOverlayForTunnel(overlay ?? [:], homePath: homePath))
    if !patch.isEmpty { compose["patch"] = patch }
    var inner: [String: Any] = ["compose": compose, "selection": selection]
    if let options, !options.isEmpty {
      inner["options"] = options
    }
    return ["source": ["compose": inner]]
  }

  /// The setup dict (`selection`/`options`/`host`) inside new-shape
  /// `config.apply` params, whichever source they carry.
  static func applySetup(_ applyParams: [String: Any]) -> [String: Any]? {
    guard let source = applyParams["source"] as? [String: Any] else { return nil }
    return (source["compose"] as? [String: Any])
      ?? (source["whole"] as? [String: Any])
      ?? (source["fallback"] as? [String: Any])
  }

  /// The compose patch inside new-shape `config.apply` params.
  static func applyPatch(_ applyParams: [String: Any]) -> [[String: Any]] {
    let inner = (applyParams["source"] as? [String: Any])?["compose"] as? [String: Any]
    let compose = inner?["compose"] as? [String: Any]
    return compose?["patch"] as? [[String: Any]] ?? []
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
    let options = (applySetup(applyParams)?["options"] as? [String: Any])
      ?? (applyParams["options"] as? [String: Any])
    let trustedCa: String
    if let raw = options?["mitmTrustedCa"] {
      let text = (raw as? String) ?? ""
      let hex = text.replacingOccurrences(of: ":", with: "").uppercased()
      trustedCa = hex.isEmpty ? "empty" : String(hex.prefix(8))
    } else {
      trustedCa = "absent"
    }
    let overlay = applyParams["overlay"] as? [String: Any]
    let patchedMitm = applyPatch(applyParams).first {
      ($0["op"] as? String) == "replace" && ($0["path"] as? String) == "/mitm"
    }?["value"] as? [String: Any]
    guard let mitm = patchedMitm ?? (overlay?["mitm"] as? [String: Any]) else {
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
  /// - `config.apply` / `config.compose`: removes controller keys from
  ///   the setup `host` (preserving `hostCredential`), drops controller
  ///   and `tun` replace entries from the compose patch, and rewrites
  ///   app-sandbox HTTP provider paths inside provider-section
  ///   replaces to relative App Group paths.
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
    case "config.apply", "config.compose":
      guard var params = request["params"] as? [String: Any] else { return request }
      params = sanitizeApplyParams(params, homePath: homePath)
      var sanitized = request
      sanitized["params"] = params
      return sanitized
    default:
      return request
    }
  }

  /// Sanitizes new-shape apply/compose params in place: controller
  /// keys leave `host`, controller/`tun` replace entries leave the
  /// patch, and HTTP provider paths inside provider-section replaces
  /// are rewritten to relative App Group paths.
  private static func sanitizeApplyParams(
    _ params: [String: Any],
    homePath: String?
  ) -> [String: Any] {
    var params = params
    if var source = params["source"] as? [String: Any] {
      for kind in ["compose", "whole", "fallback"] {
        guard var inner = source[kind] as? [String: Any] else { continue }
        if var host = inner["host"] as? [String: Any] {
          for key in controllerManagedKeys { host.removeValue(forKey: key) }
          inner["host"] = host
        }
        if var compose = inner["compose"] as? [String: Any],
           let patch = compose["patch"] as? [[String: Any]] {
          compose["patch"] = sanitizePatch(patch, homePath: homePath)
          inner["compose"] = compose
        }
        source[kind] = inner
      }
      params["source"] = source
    }
    if var host = params["host"] as? [String: Any] {
      for key in controllerManagedKeys { host.removeValue(forKey: key) }
      params["host"] = host
    }
    if var compose = params["compose"] as? [String: Any],
       let patch = compose["patch"] as? [[String: Any]] {
      compose["patch"] = sanitizePatch(patch, homePath: homePath)
      params["compose"] = compose
    }
    return params
  }

  private static func sanitizePatch(
    _ patch: [[String: Any]],
    homePath: String?
  ) -> [[String: Any]] {
    patch.compactMap { entry in
      guard (entry["op"] as? String) == "replace",
            let path = entry["path"] as? String else { return entry }
      let key = String(path.dropFirst())
        .replacingOccurrences(of: "~1", with: "/")
        .replacingOccurrences(of: "~0", with: "~")
      if controllerManagedKeys.contains(key) || key == "tun" {
        return nil
      }
      if key == "proxy-providers" || key == "rule-providers",
         let value = entry["value"] {
        var entry = entry
        entry["value"] = sanitizeOverlayForTunnel(
          [key: value], homePath: homePath)[key]
        return entry
      }
      return entry
    }
  }

  /// Folds the extension's legacy shared-file overlay into a forwarded
  /// apply that carries no patch of its own (the old no-overlay
  /// merge), and the mitm.json capture flag into its options.
  static func mergeLegacyOverlay(
    _ request: [String: Any],
    overlay: [String: Any],
    capture: Bool?
  ) -> [String: Any] {
    guard var params = request["params"] as? [String: Any],
          var source = params["source"] as? [String: Any] else { return request }
    // A whole-file apply (no profile named) becomes a compose over
    // the same file when legacy fragments must ride along.
    if let whole = source["whole"] as? [String: Any], !overlay.isEmpty {
      var inner = whole
      let path = (whole["path"] as? String) ?? "config.yaml"
      inner.removeValue(forKey: "path")
      inner["compose"] = [
        "source": ["path": path, "inbounds": false, "system": false],
        "patch": composePatch(overlay: overlay),
      ] as [String: Any]
      if let capture {
        var options = inner["options"] as? [String: Any] ?? [:]
        options["mitmCapture"] = capture
        inner["options"] = options
      }
      source = ["compose": inner]
    } else if var inner = source["compose"] as? [String: Any] {
      var compose = inner["compose"] as? [String: Any] ?? [:]
      let patch = compose["patch"] as? [[String: Any]] ?? []
      // Delete-only patches carry no overlay of their own.
      if !overlay.isEmpty && patch.allSatisfy({ ($0["op"] as? String) == "delete" }) {
        compose["patch"] = composePatch(overlay: overlay)
        inner["compose"] = compose
      }
      if let capture {
        var options = inner["options"] as? [String: Any] ?? [:]
        options["mitmCapture"] = capture
        inner["options"] = options
      }
      source["compose"] = inner
    }
    params["source"] = source
    var result = request
    result["params"] = params
    return result
  }

  /// Merges legacy shared-file overrides on top of boot apply params
  /// (legacy wins per key, as the old overlay merge did) and folds the
  /// mitm.json capture flag into the options. The legacy fragments
  /// are not sanitized: their `tun` fragment is the extension's own.
  static func mergeLegacyIntoApplyParams(
    _ applyParams: [String: Any],
    legacyOverlay: [String: Any],
    capture: Bool?
  ) -> [String: Any] {
    guard var source = applyParams["source"] as? [String: Any],
          var inner = source["compose"] as? [String: Any] else { return applyParams }
    if !legacyOverlay.isEmpty {
      var compose = inner["compose"] as? [String: Any] ?? [:]
      var patch = compose["patch"] as? [[String: Any]] ?? []
      for entry in composePatch(overlay: legacyOverlay) {
        if let path = entry["path"] as? String {
          patch.removeAll { ($0["path"] as? String) == path }
        }
        patch.append(entry)
      }
      compose["patch"] = patch
      inner["compose"] = compose
    }
    if let capture {
      var options = inner["options"] as? [String: Any] ?? [:]
      options["mitmCapture"] = capture
      inner["options"] = options
    }
    source["compose"] = inner
    var result = applyParams
    result["source"] = source
    return result
  }

  /// The overlay a compose patch's replace entries carry, for the
  /// readers that still think in overlay sections (TUN fingerprint).
  static func overlayFromPatch(_ applyParams: [String: Any]) -> [String: Any] {
    var overlay: [String: Any] = [:]
    for entry in applyPatch(applyParams)
    where (entry["op"] as? String) == "replace" {
      guard let path = entry["path"] as? String, path.hasPrefix("/") else { continue }
      let key = String(path.dropFirst())
        .replacingOccurrences(of: "~1", with: "/")
        .replacingOccurrences(of: "~0", with: "~")
      overlay[key] = entry["value"]
    }
    return overlay
  }
}
