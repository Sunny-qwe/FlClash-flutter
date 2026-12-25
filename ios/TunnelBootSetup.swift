import Foundation

/// The same setup fields must reach config.apply for a forwarded profile and
/// for the staged fallback. AppCore and TunnelCore have different homes, so
/// relying on the latter's persisted selection silently restores an old node.
///
/// Concord 7305c410 removed recipes (`config.compose` / `profile.preview`):
/// the host assembles the whole profile itself and applies the file whole.
/// Dart forwards the built config as the setup overlay; this type merges
/// the extension's legacy shared-file fragments over it, sanitizes it for
/// the tunnel, writes it as YAML in the App Group, and builds the
/// whole-file `config.apply` params. Mirrors Dart's `assembleConfig`
/// (rpc_core_api.dart).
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

  /// The assembled whole config the extension Core applies, in its home.
  static let assembledFileName = "tunnel-assembled.yaml"

  init(setup: [String: Any]) {
    overlay = (setup["base"] as? [String: Any])?["overlay"] as? [String: Any]
    selection = setup["selection"] as? [String: String] ?? [:]
    options = setup["options"] as? [String: Any]
  }

  /// The whole config this start applies: Dart's built overlay with the
  /// legacy shared-file fragments merged over it (legacy wins per key,
  /// its rules prepended, as the old compose patch merge did), then
  /// sanitized for the tunnel and restricted like the old compose
  /// source (`inbounds: false, system: false`). Empty when Dart
  /// forwarded no overlay — the caller then applies the staged
  /// profile file as-is.
  static func assemble(
    overlay: [String: Any]?,
    legacy: [String: Any] = [:],
    homePath: String? = nil
  ) -> [String: Any] {
    guard let overlay, !overlay.isEmpty else { return [:] }
    var config = overlay
    config.removeValue(forKey: "compose")
    // x-append-proxy-groups (task.dart's missing-`流媒体` fallback on
    // older builds) appends to the profile's groups.
    if let appended = config.removeValue(forKey: "x-append-proxy-groups") as? [Any],
       !appended.isEmpty {
      let groups = config["proxy-groups"] as? [Any] ?? []
      config["proxy-groups"] = groups + appended
    }
    for (key, value) in legacy where !(value is NSNull) {
      if key == "rules", let rules = value as? [Any], !rules.isEmpty {
        let own = config["rules"] as? [Any] ?? []
        config["rules"] = rules + own
      } else {
        config[key] = value
      }
    }
    config = sanitizeOverlayForTunnel(config, homePath: homePath)
    restrictSource(&config)
    return config
  }

  /// The old compose source restriction: a profile's own
  /// listeners/servers/system effects never open on their own.
  private static func restrictSource(_ config: inout [String: Any]) {
    if config["listeners"] != nil { config["listeners"] = [Any]() }
    if config["tunnels"] != nil { config["tunnels"] = [Any]() }
    if config["ss-config"] != nil { config["ss-config"] = "" }
    if config["vmess-config"] != nil { config["vmess-config"] = "" }
    if config["tuic-server"] is [String: Any] {
      config["tuic-server"] = ["enable": false]
    }
    if var mesh = config["mesh"] as? [String: Any],
       var tailscale = mesh["tailscale"] as? [String: Any] {
      tailscale.removeValue(forKey: "inbound")
      mesh["tailscale"] = tailscale
      config["mesh"] = mesh
    }
    if var iptables = config["iptables"] as? [String: Any],
       iptables["enable"] != nil {
      iptables["enable"] = false
      config["iptables"] = iptables
    }
    if var ntp = config["ntp"] as? [String: Any],
       ntp["write-to-system"] != nil {
      ntp["write-to-system"] = false
      config["ntp"] = ntp
    }
    if var tls = config["tls"] as? [String: Any] {
      tls.removeValue(forKey: "custom-certificates")
      tls.removeValue(forKey: "custom-certifactes")
      if tls.isEmpty {
        config.removeValue(forKey: "tls")
      } else {
        config["tls"] = tls
      }
    }
  }

  /// Builds whole-file `config.apply` params for the assembled config
  /// at `configURL` (or the staged profile applied as-is).
  static func applyParams(
    configURL: URL,
    selection: [String: String],
    options: [String: Any]? = nil
  ) -> [String: Any] {
    var inner: [String: Any] = ["path": configURL.path, "selection": selection]
    if let options, !options.isEmpty {
      inner["options"] = options
    }
    return ["source": ["whole": inner]]
  }

  /// The setup dict (`selection`/`options`/`host`) inside
  /// `config.apply` params, whichever source they carry.
  static func applySetup(_ applyParams: [String: Any]) -> [String: Any]? {
    guard let source = applyParams["source"] as? [String: Any] else { return nil }
    return (source["whole"] as? [String: Any])
      ?? (source["fallback"] as? [String: Any])
  }

  /// Writes the assembled config as block YAML (every string
  /// double-quoted, so no scalar is re-resolved) and returns its URL.
  @discardableResult
  static func writeAssembled(_ config: [String: Any], in container: URL) throws -> URL {
    let url = container.appendingPathComponent(assembledFileName)
    try yamlText(config).write(to: url, atomically: true, encoding: .utf8)
    return url
  }

  static func yamlText(_ config: [String: Any]) -> String {
    var lines: [String] = []
    appendYaml(config, indent: 0, into: &lines)
    return lines.joined(separator: "\n") + "\n"
  }

  private static func appendYaml(_ value: Any, indent: Int, into lines: inout [String]) {
    let pad = String(repeating: " ", count: indent)
    switch value {
    case let map as [String: Any]:
      if map.isEmpty {
        lines.append(pad + "{}")
        return
      }
      for key in map.keys.sorted() {
        let item = map[key]!
        if let nested = item as? [String: Any], !nested.isEmpty {
          lines.append(pad + yamlQuoted(key) + ":")
          appendYaml(nested, indent: indent + 2, into: &lines)
        } else if let list = item as? [Any], !list.isEmpty,
                  list.contains(where: { $0 is [String: Any] || $0 is [Any] }) {
          lines.append(pad + yamlQuoted(key) + ":")
          appendYaml(list, indent: indent + 2, into: &lines)
        } else {
          lines.append(pad + yamlQuoted(key) + ": " + yamlScalar(item))
        }
      }
    case let list as [Any]:
      if list.isEmpty {
        lines.append(pad + "[]")
        return
      }
      for item in list {
        if item is [String: Any] || item is [Any] {
          var nested: [String] = []
          appendYaml(item, indent: indent + 2, into: &nested)
          // "- " replaces the first line's indent.
          if let first = nested.first {
            nested[0] = pad + "- " + String(first.dropFirst(indent + 2))
          }
          lines.append(contentsOf: nested)
        } else {
          lines.append(pad + "- " + yamlScalar(item))
        }
      }
    default:
      lines.append(pad + yamlScalar(value))
    }
  }

  private static func yamlScalar(_ value: Any) -> String {
    switch value {
    case is NSNull:
      return "null"
    case let string as String:
      return yamlQuoted(string)
    case let list as [Any]:
      return "[" + list.map(yamlScalar).joined(separator: ", ") + "]"
    case let map as [String: Any]:
      let entries = map.keys.sorted().map { yamlQuoted($0) + ": " + yamlScalar(map[$0]!) }
      return "{" + entries.joined(separator: ", ") + "}"
    case let number as NSNumber:
      if CFGetTypeID(number) == CFBooleanGetTypeID() {
        return number.boolValue ? "true" : "false"
      }
      return number.stringValue
    default:
      return yamlQuoted("\(value)")
    }
  }

  private static func yamlQuoted(_ string: String) -> String {
    var out = "\""
    for scalar in string.unicodeScalars {
      switch scalar {
      case "\"":
        out += "\\\""
      case "\\":
        out += "\\\\"
      case "\n":
        out += "\\n"
      case "\r":
        out += "\\r"
      case "\t":
        out += "\\t"
      default:
        if scalar.value < 0x20 || scalar.value == 0x7F {
          out += String(format: "\\x%02X", scalar.value)
        } else {
          out.unicodeScalars.append(scalar)
        }
      }
    }
    return out + "\""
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

  /// One-line summary of the `mitm` section and trusted-CA option in
  /// the assembled config, for the boot-step diagnostic: `enable`,
  /// `decrypt-tls`, the pinned fingerprint prefix, the hostname
  /// count, the exclusion (`-`) entries, the first entries in order,
  /// and whether `options.mitmTrustedCa` is absent (the config's pin
  /// governs), empty (the host trusts no CA — the Core then refuses
  /// all 443 decryption), or a fingerprint prefix.
  static func mitmApplySummary(
    overlay: [String: Any]?,
    options: [String: Any]? = nil
  ) -> String {
    let trustedCa: String
    if let raw = options?["mitmTrustedCa"] {
      let text = (raw as? String) ?? ""
      let hex = text.replacingOccurrences(of: ":", with: "").uppercased()
      trustedCa = hex.isEmpty ? "empty" : String(hex.prefix(8))
    } else {
      trustedCa = "absent"
    }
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

  /// Protects the extension's loopback controller, inherited utun runner, and
  /// provider cache paths when forwarding app JSON-RPC requests
  /// (`config.patch` / `config.apply`) into the PacketTunnel Core:
  /// - `config.patch`: removes controller keys so `127.0.0.1:9090` stays bound
  ///   with `tunnel-controller.json`'s secret, and removes `tun` because on iOS
  ///   `NEPacketTunnelProvider` owns the inherited utun via `tun.start` (Dart
  ///   always sends desktop `tun: {enable: false, device: "FlClash"}`, which
  ///   would make Concord's `reconcile_tun` close the running inherited TUN).
  /// - `config.apply`: removes controller keys from the setup `host`
  ///   (preserving `hostCredential`). The assembled file Dart names
  ///   lives in the app sandbox, which the extension cannot read, so a
  ///   whole path outside the App Group is rewritten to the assembled
  ///   file `mergeLegacyOverlay` writes there.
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
      params = sanitizeApplyParams(params, homePath: homePath)
      var sanitized = request
      sanitized["params"] = params
      return sanitized
    default:
      return request
    }
  }

  private static func sanitizeApplyParams(
    _ params: [String: Any],
    homePath: String?
  ) -> [String: Any] {
    var params = params
    if var source = params["source"] as? [String: Any] {
      for kind in ["whole", "fallback"] {
        guard var inner = source[kind] as? [String: Any] else { continue }
        if var host = inner["host"] as? [String: Any] {
          for key in controllerManagedKeys { host.removeValue(forKey: key) }
          inner["host"] = host
        }
        if kind == "whole", let homePath,
           let path = inner["path"] as? String,
           !path.hasPrefix(homePath.hasSuffix("/") ? homePath : homePath + "/") {
          inner["path"] = (homePath.hasSuffix("/") ? homePath : homePath + "/")
            + assembledFileName
        }
        source[kind] = inner
      }
      params["source"] = source
    }
    return params
  }

  /// Rebuilds the assembled file a forwarded whole-file apply names:
  /// the staged setup overlay with the legacy shared-file fragments
  /// merged over it, written into the App Group, and the mitm.json
  /// capture flag folded into its options. Without a staged overlay
  /// the request stands (the boot-time assembled file, if any, is
  /// what its rewritten path names).
  static func mergeLegacyOverlay(
    _ request: [String: Any],
    stagedOverlay: [String: Any]?,
    legacy: [String: Any],
    capture: Bool?,
    container: URL?
  ) -> [String: Any] {
    guard var params = request["params"] as? [String: Any],
          var source = params["source"] as? [String: Any],
          var inner = source["whole"] as? [String: Any]
    else { return request }
    if let container {
      let assembled = assemble(
        overlay: stagedOverlay, legacy: legacy, homePath: container.path)
      if !assembled.isEmpty,
         let url = try? writeAssembled(assembled, in: container) {
        inner["path"] = url.path
      }
    }
    if let capture {
      var options = inner["options"] as? [String: Any] ?? [:]
      options["mitmCapture"] = capture
      inner["options"] = options
    }
    source["whole"] = inner
    params["source"] = source
    var result = request
    result["params"] = params
    return result
  }
}
