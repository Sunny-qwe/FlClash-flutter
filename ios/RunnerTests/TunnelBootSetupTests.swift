import Foundation
import XCTest
@testable import Runner

final class TunnelBootSetupTests: XCTestCase {
  private func json(_ value: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: value)
  }
  private func object(_ data: Data) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  func testForwardedFirstStartAndLifecycleSyncApplyNewestSelectionNotPersistedNode() throws {
    let suite = "test.boot-selection.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: directory)
    }
    let source = directory.appendingPathComponent("app-config.yaml")
    let staged = directory.appendingPathComponent("tunnel-profile.yaml")
    let yaml = "proxies: []\nproxy-groups: []\nrules: [MATCH,DIRECT]\n"
    try yaml.write(to: source, atomically: true, encoding: .utf8)
    let overlay: [String: Any] = ["mode": "global", "dns": ["enable": true], "mixed-port": 7890]
    let store = SharedStateStore(appGroupIdentifier: suite)
    XCTAssertTrue(store.saveSharedState(try json([
      "vpnOptions": ["enable": true, "port": 7890],
      "setupParams": ["base": ["path": source.path, "overlay": overlay],
                      "selection": ["Proxy": "persisted-old-node"], "options": ["testUrl": "https://example.com"]],
    ])))
    // The ordinary lifecycle save deliberately has no base. The real store
    // must retain the profile/overlay while replacing only the selection.
    XCTAssertTrue(store.saveSharedState(try json([
      "vpnOptions": ["enable": true, "port": 7890],
      "setupParams": ["selection": ["Proxy": "本次新节点", "Fallback": "DIRECT"],
                      "options": ["testUrl": "https://example.com"]],
    ])))
    let forwarded = try XCTUnwrap(TunnelStartOptions.build(appGroupIdentifier: suite, startupID: "first-start"))
    XCTAssertEqual(forwarded["profile"] as? String, yaml)
    let setupString = try XCTUnwrap(forwarded["setupParams"] as? String)
    let setup = TunnelBootSetup(setup: try object(Data(setupString.utf8)))
    XCTAssertEqual(setup.overlay.map { $0 as NSDictionary }, overlay as NSDictionary)
    XCTAssertEqual(setup.selection, ["Proxy": "本次新节点", "Fallback": "DIRECT"])
    let apply = TunnelBootSetup.applyParams(configURL: staged, overlay: setup.overlay, selection: setup.selection)
    let profile = try XCTUnwrap(apply["profile"] as? [String: Any])
    XCTAssertEqual(profile["path"] as? String, staged.path)
    XCTAssertNotEqual(profile["path"] as? String, source.path)
    XCTAssertEqual(profile["overlay"] as? NSDictionary, overlay as NSDictionary)
    XCTAssertEqual(apply["selection"] as? [String: String], ["Proxy": "本次新节点", "Fallback": "DIRECT"])
    XCTAssertFalse((apply["selection"] as? [String: String])?.values.contains("persisted-old-node") ?? true)
  }

  func testStagedSetupJSONPreservesOverlayAndSelectionForFallbackApply() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let config = directory.appendingPathComponent("tunnel-profile.yaml")
    let setupURL = directory.appendingPathComponent("tunnel-setup.json")
    let overlay: [String: Any] = ["mode": "rule", "rules": ["MATCH,DIRECT"], "dns": ["enable": false]]
    let staged: [String: Any] = [
      "base": ["path": config.path, "overlay": overlay],
      "selection": ["Proxy": "forwarded-node", "日本组": "节点B"],
      "options": ["testUrl": "https://example.com"],
    ]
    try json(staged).write(to: setupURL, options: .atomic)
    let setup = TunnelBootSetup(setup: try object(Data(contentsOf: setupURL)))
    let apply = TunnelBootSetup.applyParams(configURL: config, overlay: setup.overlay, selection: setup.selection)
    XCTAssertEqual(apply["selection"] as? [String: String], ["Proxy": "forwarded-node", "日本组": "节点B"])
    XCTAssertEqual((apply["profile"] as? [String: Any])?["overlay"] as? NSDictionary, overlay as NSDictionary)
    XCTAssertEqual((apply["profile"] as? [String: Any])?["path"] as? String, config.path)
    XCTAssertNil(apply["base"], "config.apply takes profile, not the startup-only base key")
  }

  func testMissingSelectionIsExplicitlyEmptyAndCannotRestorePersistedSelection() throws {
    let setup = TunnelBootSetup(setup: ["base": ["path": "/old/path", "overlay": [:]]])
    let apply = TunnelBootSetup.applyParams(configURL: URL(fileURLWithPath: "/new/config.yaml"),
                                           overlay: setup.overlay, selection: setup.selection)
    XCTAssertEqual(apply["selection"] as? [String: String], [:])
    XCTAssertEqual((apply["profile"] as? [String: Any])?["path"] as? String, "/new/config.yaml")
    XCTAssertNil((apply["profile"] as? [String: Any])?["overlay"])
  }

  func testMalformedOptionalSetupFieldsDoNotInjectOldSelectionOrOverlay() {
    let setup = TunnelBootSetup(setup: ["base": ["overlay": "invalid"], "selection": ["Proxy": 42]])
    XCTAssertNil(setup.overlay)
    XCTAssertTrue(setup.selection.isEmpty)
    let apply = TunnelBootSetup.applyParams(configURL: URL(fileURLWithPath: "/new/config.yaml"),
                                           overlay: setup.overlay, selection: setup.selection)
    XCTAssertEqual(apply["selection"] as? [String: String], [:])
    XCTAssertNil((apply["profile"] as? [String: Any])?["overlay"])
  }
}
