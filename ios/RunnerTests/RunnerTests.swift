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

  // v0.1.25: the snapshot poller drops watches Dart cancelled, keyed by
  // the synthetic native sub the bypass allocated for the open reply.
  func testHasSubscriptionTracksSyntheticWatchLifetime() throws {
    let router = CoreFrameRouter()
    _ = try openTraffic(router, id: 21, source: .tunnel, nativeSub: 1_000_001, totalDown: 100)
    XCTAssertTrue(router.hasSubscription(nativeSub: 1_000_001, source: .tunnel))
    XCTAssertFalse(router.hasSubscription(nativeSub: 1_000_001, source: .app))
    XCTAssertFalse(router.hasSubscription(nativeSub: 999_999, source: .tunnel))
    _ = router.retire(.tunnel)
    XCTAssertFalse(router.hasSubscription(nativeSub: 1_000_001, source: .tunnel))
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
    let result = try XCTUnwrap(output["result"] as? [String: Any])
    XCTAssertEqual(result["rss"] as? Int, 43_123_456)
    XCTAssertEqual(result["tunRxPackets"] as? Int, 99)
    XCTAssertEqual(result["hostProcess"] as? String, "app")

    _ = router.outgoing(request, current: .app)
    let failure = try frame(["id": 21, "error": ["code": -32001, "message": "unavailable"]])
    let failed = try object(router.incoming(failure, source: .app, current: .app,
                                          residentBytes: { 43_123_456 }))
    XCTAssertNil(failed["result"])
    XCTAssertNotNil(failed["error"])

    _ = router.outgoing(request, current: .app)
    let existing = try frame(["id": 21, "result": ["rss": 123456]])
    let kept = try object(router.incoming(existing, source: .app, current: .app))
    XCTAssertEqual((kept["result"] as? [String: Any])?["rss"] as? Int, 123456)
  }

  func testStatsIdentityFollowsAnsweringProcessAcrossRouteChanges() throws {
    let router = CoreFrameRouter()
    let request = try frame(["id": 22, "method": "core.stats"])
    _ = router.outgoing(request, current: .tunnel)
    // The app and extension can have exactly the same RSS. Identity still
    // comes from the responding session, even after the tunnel stops.
    let response = try frame(["id": 22, "result": ["rss": 43_123_456, "tunRxPackets": 99]])
    let output = try object(router.incoming(response, source: .tunnel, current: .app))
    let result = try XCTUnwrap(output["result"] as? [String: Any])
    XCTAssertEqual(result["rss"] as? Int, 43_123_456)
    XCTAssertEqual(result["tunRxPackets"] as? Int, 99)
    XCTAssertEqual(result["hostProcess"] as? String, "tunnel")
  }

  func testResidentMemoryIsReadFromThisProcess() throws {
    XCTAssertGreaterThan(try XCTUnwrap(currentResidentMemoryBytes()), 0)
  }
}

extension RunnerTests {
  func testProviderQueueBoundsRequestsAndForwardsCreditDuringSlowProbe() throws {
    var sent: [Data] = []
    var replies: [(Data?) -> Void] = []
    let queue = CoreProviderMessageQueue(transport: { data, reply in
      sent.append(data)
      replies.append(reply)
    }, schedule: { _, _ in })
    let probe = try frame(["jsonrpc": "2.0", "id": 1, "method": "probe.outboundIp"])
    let watch = try frame(["jsonrpc": "2.0", "id": 2, "method": "traffic.watch", "params": ["credit": 0]])
    let credit = try frame(["jsonrpc": "2.0", "method": "$/credit", "params": ["sub": 9, "n": 4]])
    let cancel = try frame(["jsonrpc": "2.0", "method": "$/cancel", "params": ["id": 99]])
    queue.enqueue(probe) { _ in }
    queue.enqueue(watch) { _ in }
    let credited = expectation(description: "nil notification reply is accepted")
    queue.enqueue(credit) { outcome in
      if case .failure(let error) = outcome { XCTFail("credit failed: \(error)") }
      credited.fulfill()
    }
    queue.enqueue(cancel) { _ in }
    // v0.1.24: one outstanding system IPC request, total — only the probe is
    // in flight; the watch and the control messages wait behind it.
    XCTAssertEqual(sent.count, 1)
    XCTAssertEqual(queue.activeCount, 1)
    XCTAssertEqual(queue.pendingCount, 4)
    // The probe answers: the control lane goes first, so the credit overtakes
    // the waiting watch.
    let creditSent = expectation(description: "credit sent after probe reply")
    replies[0](try frame(["id": 1, "result": [:]]))
    DispatchQueue.main.async { creditSent.fulfill() }
    wait(for: [creditSent], timeout: 1)
    XCTAssertEqual(sent.count, 2)
    let creditObject = try object(sent[1])
    XCTAssertEqual(creditObject["method"] as? String, "$/credit")
    XCTAssertEqual((creditObject["params"] as? [String: Int])?["n"], 4)
    replies[1](nil)
    wait(for: [credited], timeout: 1)
    XCTAssertEqual(sent.count, 3)
    XCTAssertEqual(try object(sent[2])["method"] as? String, "$/cancel")
    let drained = expectation(description: "queued unary starts after first reply")
    replies[2](nil)
    DispatchQueue.main.async { drained.fulfill() }
    wait(for: [drained], timeout: 1)
    XCTAssertEqual(sent.count, 4)
    XCTAssertEqual(try object(sent[3])["method"] as? String, "traffic.watch")
  }

  func testProviderQueueDeadlineAndLateReplySettleExactlyOnce() throws {
    var deadlines: [() -> Void] = []
    var replies: [(Data?) -> Void] = []
    var completions = 0
    let queue = CoreProviderMessageQueue(transport: { _, reply in replies.append(reply) },
      schedule: { _, action in deadlines.append(action) })
    queue.enqueue(try frame(["id": 1, "method": "core.stats"]), timeout: 1) { outcome in
      completions += 1
      if case .success = outcome { XCTFail("expected deadline failure") }
    }
    queue.enqueue(try frame(["id": 2, "method": "route.watch"])) { _ in }
    XCTAssertEqual(replies.count, 1)
    deadlines[0]()
    XCTAssertEqual(completions, 1)
    XCTAssertEqual(replies.count, 2)
    replies[0](try frame(["id": 1, "result": ["rss": 123]]))
    let delivered = expectation(description: "late callback processed")
    DispatchQueue.main.async { delivered.fulfill() }
    wait(for: [delivered], timeout: 1)
    XCTAssertEqual(completions, 1)
    XCTAssertEqual(queue.pendingCount, 1)
  }

  func testProviderQueueRejectsOverflowAndInvalidatesOldSession() throws {
    var replies: [(Data?) -> Void] = []
    var oldCompletions = 0
    let queue = CoreProviderMessageQueue(capacity: 2,
      transport: { _, reply in replies.append(reply) }, schedule: { _, _ in })
    for id in 1...2 {
      queue.enqueue(try frame(["id": id, "method": "route.watch"])) { _ in oldCompletions += 1 }
    }
    var overflow = false
    queue.enqueue(try frame(["id": 3, "method": "core.stats"])) { outcome in
      if case .failure(let error) = outcome,
         let failure = error as? CoreProviderMessageQueue.Failure,
         case .full = failure { overflow = true }
    }
    XCTAssertTrue(overflow)
    XCTAssertEqual(replies.count, 1)
    queue.invalidate()
    XCTAssertEqual(oldCompletions, 2)
    XCTAssertEqual(queue.pendingCount, 0)
    queue.enqueue(try frame(["id": 4, "method": "route.watch"])) { _ in }
    replies[0](try frame(["id": 1, "result": ["sub": 1]]))
    let delivered = expectation(description: "old generation callback ignored")
    DispatchQueue.main.async { delivered.fulfill() }
    wait(for: [delivered], timeout: 1)
    XCTAssertEqual(oldCompletions, 2)
    XCTAssertEqual(queue.pendingCount, 1)
  }

  func testProviderQueueNilUnaryReplyFailsAndUnblocksNextRequest() throws {
    var replies: [(Data?) -> Void] = []
    let queue = CoreProviderMessageQueue(transport: { _, reply in replies.append(reply) }, schedule: { _, _ in })
    let failed = expectation(description: "nil unary is an error")
    queue.enqueue(try frame(["id": 1, "method": "core.stats"])) { outcome in
      if case .success = outcome { XCTFail("nil unary must fail") }
      failed.fulfill()
    }
    queue.enqueue(try frame(["id": 2, "method": "route.watch"])) { _ in }
    replies[0](nil)
    wait(for: [failed], timeout: 1)
    XCTAssertEqual(replies.count, 2)
  }
}

extension RunnerTests {
  func testProviderQueueCancelsUnsentRequestBeforeControlLaneOvertakesIt() throws {
    var sends = 0
    var cancelled = false
    let queue = CoreProviderMessageQueue(transport: { _, _ in sends += 1 }, schedule: { _, _ in })
    queue.enqueue(try frame(["id": 1, "method": "probe.services"])) { _ in }
    queue.enqueue(try frame(["id": 2, "method": "traffic.watch"])) { outcome in
      if case .failure = outcome { cancelled = true }
    }
    queue.enqueue(try frame(["method": "$/cancel", "params": ["id": 2]])) { _ in }
    XCTAssertTrue(cancelled)
    XCTAssertEqual(sends, 1)
    XCTAssertEqual(queue.pendingCount, 1)
  }
}

extension RunnerTests {
  func testTunnelRetirementPreventsOldCreditsAndCancelsFromHittingReusedNativeSub() throws {
    let router = CoreFrameRouter()
    let old = try openTraffic(router, id: 101, source: .tunnel, nativeSub: 9, totalDown: 10)
    _ = router.outgoing(try frame(["id": 102, "method": "probe.outboundIp"]), current: .tunnel)
    let retired = router.retire(.tunnel)
    XCTAssertEqual(retired.count, 1)
    let failure = try object(retired[0])
    XCTAssertEqual(failure["id"] as? Int, 102)
    XCTAssertNotNil(failure["error"])
    let fresh = try openTraffic(router, id: 201, source: .tunnel, nativeSub: 9, totalDown: 20)
    XCTAssertNotEqual(old, fresh)
    XCTAssertNil(router.outgoing(try frame(["method": "$/credit", "params": ["sub": old, "n": 4]]), current: .tunnel))
    XCTAssertNil(router.outgoing(try frame(["method": "$/cancel", "params": ["id": 101]]), current: .tunnel))
    let event = try frame(["method": "$/event", "params": ["sub": 9, "seq": 1, "data": [["up": 1, "down": 2, "totalUp": 1, "totalDown": 22]]]])
    let received = try object(router.incoming(event, source: .tunnel, current: .tunnel))
    XCTAssertEqual((received["params"] as? [String: Any])?["sub"] as? Int, fresh)
    XCTAssertNil(router.incoming(try frame(["id": 102, "result": [:]]), source: .tunnel, current: .tunnel))
  }

  func testNewSubscriptionSupersedesOldMappingEvenWhenSourceTransitionWasMissed() throws {
    let router = CoreFrameRouter()
    let old = try openTraffic(router, id: 301, source: .tunnel, nativeSub: 9, totalDown: 10)
    let fresh = try openTraffic(router, id: 302, source: .tunnel, nativeSub: 9, totalDown: 20)
    XCTAssertNil(router.outgoing(try frame(["method": "$/credit", "params": ["sub": old, "n": 4]]), current: .tunnel))
    XCTAssertNil(router.outgoing(try frame(["method": "$/cancel", "params": ["id": 301]]), current: .tunnel))
    let event = try frame(["method": "$/event", "params": ["sub": 9, "seq": 1, "data": []]])
    let received = try object(router.incoming(event, source: .tunnel, current: .tunnel))
    XCTAssertEqual((received["params"] as? [String: Any])?["sub"] as? Int, fresh)
  }
}

extension RunnerTests {
  func testDefaultProviderQueueSendsOneUnaryAtATimeWhileCreditGoesFirst() throws {
    var sent: [Data] = []
    var replies: [(Data?) -> Void] = []
    let queue = CoreProviderMessageQueue(transport: { data, reply in
      sent.append(data)
      replies.append(reply)
    }, schedule: { _, _ in })
    for (id, method) in ["probe.outboundIp", "probe.services", "route.watch", "core.stats", "traffic.watch"].enumerated() {
      queue.enqueue(try frame(["id": id + 1, "method": method])) { _ in }
    }
    queue.enqueue(try frame(["method": "$/credit", "params": ["sub": 9, "n": 4]])) { _ in }
    // v0.1.24: one outstanding system IPC request, total — only the first unary
    // is sent; the rest wait, control included, until its reply arrives.
    XCTAssertEqual(sent.count, 1)
    XCTAssertEqual(queue.activeCount, 1)
    XCTAssertEqual(queue.pendingCount, 6)
    // The first reply frees the slot; control goes first, so the credit
    // overtakes the waiting unaries.
    let creditFirst = expectation(description: "credit sent after first reply")
    replies[0](try frame(["id": 1, "result": [:]]))
    DispatchQueue.main.async { creditFirst.fulfill() }
    wait(for: [creditFirst], timeout: 1)
    XCTAssertEqual(sent.count, 2)
    XCTAssertEqual(try object(sent[1])["method"] as? String, "$/credit")
    // The credit answers with nil (a notification expects no reply); the next
    // unary follows, then each remaining unary in turn.
    replies[1](nil)
    let secondSent = expectation(description: "second unary sent after credit")
    DispatchQueue.main.async { secondSent.fulfill() }
    wait(for: [secondSent], timeout: 1)
    XCTAssertEqual(sent.count, 3)
    XCTAssertEqual(try object(sent[2])["method"] as? String, "probe.services")
    for index in 2...4 {
      replies[index](try frame(["id": index, "result": [:]]))
      let nextSent = expectation(description: "next unary sent")
      DispatchQueue.main.async { nextSent.fulfill() }
      wait(for: [nextSent], timeout: 1)
    }
    XCTAssertEqual(sent.count, 6)
    XCTAssertEqual(queue.pendingCount, 1) // the last unary still in flight
    replies[5](try frame(["id": 5, "result": [:]]))
    let done = expectation(description: "last reply processed")
    DispatchQueue.main.async { done.fulfill() }
    wait(for: [done], timeout: 1)
    XCTAssertEqual(queue.pendingCount, 0)
  }
}
