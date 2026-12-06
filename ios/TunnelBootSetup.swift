import Foundation

/// The same setup fields must reach config.apply for a forwarded profile and
/// for the staged fallback. AppCore and TunnelCore have different homes, so
/// relying on the latter's persisted selection silently restores an old node.
struct TunnelBootSetup {
  let overlay: [String: Any]?
  let selection: [String: String]

  init(setup: [String: Any]) {
    overlay = (setup["base"] as? [String: Any])?["overlay"] as? [String: Any]
    selection = setup["selection"] as? [String: String] ?? [:]
  }

  static func applyParams(configURL: URL, overlay: [String: Any]?, selection: [String: String]) -> [String: Any] {
    var profile: [String: Any] = ["path": configURL.path]
    if let overlay, !overlay.isEmpty { profile["overlay"] = overlay }
    return ["profile": profile, "selection": selection]
  }
}
