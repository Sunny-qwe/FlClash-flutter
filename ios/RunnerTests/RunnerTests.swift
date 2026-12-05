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

extension RunnerTests {
  private func frame(_ value: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: value)
  }

  private func object(_ data: Data?) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
  }

  private func openTraffic(_ router: CoreFrameRouter, id: Int,
                           source: CoreFrameRouter.Source,
                           nativeSub: Int, totalDown: Int) throws -> Int {
    let request = try frame(["id": id, "method": "traffic.watch"])
    XCTAssertEqual(router.outgoing(request, current: source)?.0, source)
    let response = try frame([
      "id": id, "result": ["sub": nativeSub, "snapshot": [
        "up": 0, "down": 0, "totalUp": 102802, "totalDown": totalDown,
      ]],
    ])
    let output = try object(router.incoming(response, source: source, current: source))
    let result = try XCTUnwrap(output["result"] as? [String: Any])
    let snapshot = try XCTUnwrap(result["snapshot"] as? [String: Int])
    XCTAssertEqual(snapshot["totalDown"], totalDown)
    return try XCTUnwrap(result["sub"] as? Int)
  }

  func testTrafficSourcesCannotOverwriteEachOtherWhenNativeIDsCollide() throws {
    let router = CoreFrameRouter()
    let app = try openTraffic(router, id: 1, source: .app, nativeSub: 1, totalDown: 20800)
    let tunnel = try openTraffic(router, id: 2, source: .tunnel, nativeSub: 1, totalDown: 1795694)
    XCTAssertNotEqual(app, tunnel)
    let event = try frame(["method": "$/event", "params": [
      "sub": 1, "events": [["up": 123, "down": 456,
                              "totalUp": 102802, "totalDown": 1795694]],
    ]])
    XCTAssertNil(router.incoming(event, source: .app, current: .tunnel))
    let received = try object(router.incoming(event, source: .tunnel, current: .tunnel))
    let params = try XCTUnwrap(received["params"] as? [String: Any])
    XCTAssertEqual(params["sub"] as? Int, tunnel)
    let samples = try XCTUnwrap(params["events"] as? [[String: Int]])
    XCTAssertEqual(samples.first?["down"], 456)
    XCTAssertEqual(samples.first?["totalDown"], 1795694)
    XCTAssertNil(router.incoming(event, source: .tunnel, current: .app))
  }

  func testCreditAndCancellationFollowOpeningCoreAcrossRouteChanges() throws {
    let router = CoreFrameRouter()
    let app = try openTraffic(router, id: 11, source: .app, nativeSub: 7, totalDown: 20800)
    let tunnel = try openTraffic(router, id: 12, source: .tunnel, nativeSub: 7, totalDown: 1795694)
    for (sub, source, current) in [
      (app, CoreFrameRouter.Source.app, CoreFrameRouter.Source.tunnel),
      (tunnel, CoreFrameRouter.Source.tunnel, CoreFrameRouter.Source.app),
    ] {
      let credit = try frame(["method": "$/credit", "params": ["sub": sub, "credit": 4]])
      let routed = try XCTUnwrap(router.outgoing(credit, current: current))
      XCTAssertEqual(routed.0, source)
      XCTAssertEqual((try object(routed.1)["params"] as? [String: Int])?["sub"], 7)
    }
    let cancel = try frame(["method": "$/cancel", "params": ["id": 11]])
    XCTAssertEqual(router.outgoing(cancel, current: .tunnel)?.0, .app)
    XCTAssertNil(router.outgoing(cancel, current: .tunnel))
    let staleCredit = try frame(["method": "$/credit", "params": ["sub": app, "credit": 4]])
    XCTAssertNil(router.outgoing(staleCredit, current: .tunnel))
  }

  func testStatsUsesMeasuredBytesAndPreservesOtherMetricsAndErrors() throws {
    let router = CoreFrameRouter()
    let request = try frame(["id": 21, "method": "core.stats"])
    _ = router.outgoing(request, current: .app)
    let response = try frame(["id": 21, "result": ["rss": 0, "tunRxPackets": 99]])
    let output = try object(router.incoming(response, source: .app, current: .app,
                                          residentBytes: { 43_123_456 }))
    let result = try XCTUnwrap(output["result"] as? [String: Int])
    XCTAssertEqual(result["rss"], 43_123_456)
    XCTAssertEqual(result["tunRxPackets"], 99)

    _ = router.outgoing(request, current: .app)
    let failure = try frame(["id": 21, "error": ["code": -32001, "message": "unavailable"]])
    let failed = try object(router.incoming(failure, source: .app, current: .app,
                                          residentBytes: { 43_123_456 }))
    XCTAssertNil(failed["result"])
    XCTAssertNotNil(failed["error"])

    _ = router.outgoing(request, current: .app)
    let existing = try frame(["id": 21, "result": ["rss": 123456]])
    let kept = try object(router.incoming(existing, source: .app, current: .app))
    XCTAssertEqual((kept["result"] as? [String: Int])?["rss"], 123456)
  }

  func testResidentMemoryIsReadFromThisProcess() throws {
    XCTAssertGreaterThan(try XCTUnwrap(currentResidentMemoryBytes()), 0)
  }
}
