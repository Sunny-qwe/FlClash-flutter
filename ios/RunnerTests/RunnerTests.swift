import Foundation
import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  func testFirstStartForwardsProfileAndPreservesBaseAcrossLifecycleSync() throws {
    let suite = "test.start-payload.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(UUID().uuidString).yaml")
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: file)
    }
    let yaml = "proxies: []\nproxy-groups: []\nrules: [MATCH,DIRECT]\n"
    try yaml.write(to: file, atomically: true, encoding: .utf8)
    let store = SharedStateStore(appGroupIdentifier: suite)
    let base: [String: Any] = [
      "path": file.path, "overlay": ["mode": "rule"],
    ]
    var payload: [String: Any] = [
      "vpnOptions": ["enable": true, "port": 7890],
      "setupParams": [
        "base": base, "selection": ["Proxy": "Node A"],
        "options": ["testUrl": "https://example.com"],
      ],
    ]
    XCTAssertTrue(store.saveSharedState(
      try JSONSerialization.data(withJSONObject: payload)))
    let first = try XCTUnwrap(TunnelStartOptions.build(
      appGroupIdentifier: suite, startupID: "first"))
    XCTAssertEqual(first["profile"] as? String, yaml)
    XCTAssertEqual(first["startupID"] as? String, "first")

    // Core lifecycle sync does not know the applied base. It must not erase it.
    payload["setupParams"] = [
      "selection": ["Proxy": "Node B"],
      "options": ["testUrl": "https://example.com"],
    ]
    XCTAssertTrue(store.saveSharedState(
      try JSONSerialization.data(withJSONObject: payload)))
    let next = try XCTUnwrap(TunnelStartOptions.build(
      appGroupIdentifier: suite, startupID: "next"))
    XCTAssertEqual(next["profile"] as? String, yaml)
    let setupString = try XCTUnwrap(next["setupParams"] as? String)
    let setup = try XCTUnwrap(JSONSerialization.jsonObject(
      with: Data(setupString.utf8)) as? [String: Any])
    let forwardedBase = try XCTUnwrap(setup["base"] as? [String: Any])
    XCTAssertEqual(forwardedBase["path"] as? String, file.path)
    XCTAssertEqual(forwardedBase["overlay"] as? [String: String], ["mode": "rule"])
    XCTAssertEqual(setup["selection"] as? [String: String], ["Proxy": "Node B"])
  }
}
