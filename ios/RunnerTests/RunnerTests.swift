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

  // MARK: - Controller leg (v0.1.26)

  func testControllerDelayURLPercentEncodesProxyName() throws {
    let url = try XCTUnwrap(TunnelControllerClient.delayURL(
      name: "良心云 香港 01", url: "http://www.gstatic.com/generate_204", timeoutMs: 5000))
    // No raw space may survive in the wire URL, and the decoded path
    // must still name the proxy as one segment.
    XCTAssertFalse(url.absoluteString.contains(" "))
    XCTAssertEqual(url.path, "/proxies/良心云 香港 01/delay")
    let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
    XCTAssertTrue(query.contains(URLQueryItem(name: "timeout", value: "5000")))
    XCTAssertTrue(query.contains(URLQueryItem(name: "url", value: "http://www.gstatic.com/generate_204")))
  }

  func testControllerServicesURLJoinsNames() throws {
    let url = try XCTUnwrap(TunnelControllerClient.servicesURL(
      proxy: "良心云", names: ["google", "youtube"], timeoutMs: 10_000))
    XCTAssertEqual(url.path, "/services")
    let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
    XCTAssertTrue(query.contains(URLQueryItem(name: "proxy", value: "良心云")))
    XCTAssertTrue(query.contains(URLQueryItem(name: "names", value: "google,youtube")))
    XCTAssertTrue(query.contains(URLQueryItem(name: "timeout", value: "10000")))
  }

  func testControllerProxyURLKeepsNameAsOneSegment() throws {
    let url = try XCTUnwrap(TunnelControllerClient.proxyURL(name: "a/b"))
    // The slash inside the name must be one encoded segment, not a
    // second path level.
    XCTAssertEqual(url.absoluteString, "http://127.0.0.1:9090/proxies/a%2Fb")
  }

  func testControllerDelayValueTranslation() throws {
    let ok = try XCTUnwrap("{\"delay\": 42}".data(using: .utf8))
    XCTAssertEqual(TunnelControllerClient.delayValue(status: 200, data: ok), 42)
    XCTAssertEqual(TunnelControllerClient.delayValue(status: 504, data: nil), -1)
    XCTAssertEqual(TunnelControllerClient.delayValue(status: 503, data: nil), -2)
    XCTAssertEqual(TunnelControllerClient.delayValue(status: 404, data: nil), -2)
    let bad = try XCTUnwrap("{}".data(using: .utf8))
    XCTAssertEqual(TunnelControllerClient.delayValue(status: 200, data: bad), -2)
  }

  func testControllerDelayTimeoutInterval() {
    XCTAssertEqual(TunnelControllerClient.delayTimeoutInterval(timeoutMs: 5000), 15)
    XCTAssertEqual(TunnelControllerClient.delayTimeoutInterval(timeoutMs: 8000), 18)
    XCTAssertEqual(TunnelControllerClient.delayTimeoutInterval(timeoutMs: 30_000), 25)
  }

  func testMentionsPublicIPMirrorsCoreRule() {
    XCTAssertTrue(TunnelControllerClient.mentionsPublicIP("1.2.3.4"))
    XCTAssertTrue(TunnelControllerClient.mentionsPublicIP("{\"ip\":\"203.0.113.7\"}"))
    XCTAssertTrue(TunnelControllerClient.mentionsPublicIP("ip=8.8.4.4\n"))
    XCTAssertFalse(TunnelControllerClient.mentionsPublicIP("captcha page, try again later"))
    XCTAssertFalse(TunnelControllerClient.mentionsPublicIP("your ip is 192.168.1.5"))
    XCTAssertFalse(TunnelControllerClient.mentionsPublicIP("your ip is 10.0.0.1"))
    XCTAssertFalse(TunnelControllerClient.mentionsPublicIP("your ip is 100.64.0.1"))
    XCTAssertFalse(TunnelControllerClient.mentionsPublicIP("your ip is 172.16.0.9"))
    XCTAssertFalse(TunnelControllerClient.mentionsPublicIP("your ip is ::1"))
    XCTAssertFalse(TunnelControllerClient.mentionsPublicIP(""))
  }

  func testParseIPv4RejectsLeadingZeros() {
    XCTAssertNil(TunnelControllerClient.parseIPv4("01.2.3.4"))
    XCTAssertNotNil(TunnelControllerClient.parseIPv4("1.2.3.4"))
    XCTAssertNil(TunnelControllerClient.parseIPv4("1.2.3"))
    XCTAssertNil(TunnelControllerClient.parseIPv4("1.2.3.256"))
    XCTAssertNil(TunnelControllerClient.parseIPv4("1.2.3.4.5"))
  }

  func testControllerRequestSendsBearerSecret() throws {
    let session = stubSession()
    var seenAuth: String?
    StubURLProtocol.handler = { request in
      seenAuth = request.value(forHTTPHeaderField: "Authorization")
      return (200, "{\"items\": []}".data(using: .utf8), nil)
    }
    defer { StubURLProtocol.handler = nil }
    let client = TunnelControllerClient(session: session, secret: { "s3cr3t" })
    let done = expectation(description: "request finished")
    _ = client.request(
      method: "GET",
      url: TunnelControllerClient.baseURL.appendingPathComponent("services"),
      timeout: 5
    ) { result in
      if case .success((200, _)) = result { done.fulfill() }
    }
    wait(for: [done], timeout: 5)
    XCTAssertEqual(seenAuth, "Bearer s3cr3t")
  }

  func testDelayRunnerEmitsResultsThenDoneOnce() throws {
    let session = stubSession()
    StubURLProtocol.handler = { request in
      if request.url?.path.contains("node-a") == true {
        return (200, "{\"delay\": 42}".data(using: .utf8), nil)
      }
      return (504, nil, nil)
    }
    defer { StubURLProtocol.handler = nil }
    let client = TunnelControllerClient(session: session, secret: { nil })
    var results: [String: Int] = [:]
    var doneCount = 0
    let finished = expectation(description: "run finished")
    let runner = ControllerDelayRunner(
      client: client,
      proxies: ["node-a", "node-b"],
      url: "http://www.gstatic.com/generate_204",
      timeoutMs: 5000,
      concurrency: 2,
      onResult: { name, _, value in results[name] = value },
      onDone: {
        doneCount += 1
        finished.fulfill()
      },
      isCancelled: { false }
    )
    runner.start()
    wait(for: [finished], timeout: 5)
    XCTAssertEqual(results, ["node-a": 42, "node-b": -1])
    XCTAssertEqual(doneCount, 1)
  }

  func testDelayRunnerCancelDropsLateResults() throws {
    let session = stubSession()
    StubURLProtocol.handler = { _ in (200, "{\"delay\": 7}".data(using: .utf8), nil) }
    defer { StubURLProtocol.handler = nil }
    let client = TunnelControllerClient(session: session, secret: { nil })
    var results: [String: Int] = [:]
    var doneCount = 0
    let runner = ControllerDelayRunner(
      client: client,
      proxies: ["node-a", "node-b", "node-c"],
      url: nil,
      timeoutMs: 5000,
      concurrency: 1,
      onResult: { name, _, value in results[name] = value },
      onDone: { doneCount += 1 },
      isCancelled: { true }
    )
    runner.start()
    runner.cancel()
    let settled = expectation(description: "cancel settled")
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { settled.fulfill() }
    wait(for: [settled], timeout: 5)
    // isCancelled is consulted before every emission, so nothing lands.
    XCTAssertTrue(results.isEmpty)
    XCTAssertEqual(doneCount, 0)
  }

  func testOutboundIpProberTakesFirstAnswerWithPublicIP() throws {
    let session = stubSession()
    StubURLProtocol.handler = { request in
      if request.url?.host == "first.invalid" {
        return (200, "captcha page, try again later".data(using: .utf8), nil)
      }
      return (200, "203.0.113.7".data(using: .utf8), nil)
    }
    defer { StubURLProtocol.handler = nil }
    let client = TunnelControllerClient(
      session: session,
      sessionProvider: { _ in stubSession() },
      secret: { nil }
    )
    let finished = expectation(description: "probe finished")
    let prober = OutboundIpProber(
      client: client,
      proxy: "良心云",
      urls: ["https://first.invalid/ip", "https://second.invalid/ip"],
      timeoutMs: 5000,
      mixedPort: 7890,
      stamp: (epoch: 7, version: 42)
    ) { outcome in
      switch outcome {
      case .success(let answer):
        XCTAssertEqual(answer["url"] as? String, "https://second.invalid/ip")
        XCTAssertEqual(answer["body"] as? String, "203.0.113.7")
        XCTAssertEqual(answer["chains"] as? [String], ["良心云"])
        XCTAssertEqual(answer["epoch"] as? Int, 7)
        XCTAssertEqual(answer["version"] as? Int, 42)
        XCTAssertEqual((answer["hits"] as? [Any])?.count, 0)
        XCTAssertEqual((answer["nodeHits"] as? [Any])?.count, 0)
        finished.fulfill()
      case .failure(let kind):
        XCTFail("expected a win, got failure \(kind)")
      }
    }
    prober.start()
    wait(for: [finished], timeout: 5)
  }

  func testOutboundIpProberFailsWhenNoSourceAnswers() throws {
    let session = stubSession()
    StubURLProtocol.handler = { _ in (500, nil, nil) }
    defer { StubURLProtocol.handler = nil }
    let client = TunnelControllerClient(
      session: session,
      sessionProvider: { _ in stubSession() },
      secret: { nil }
    )
    let finished = expectation(description: "probe failed")
    let prober = OutboundIpProber(
      client: client,
      proxy: "",
      urls: ["https://first.invalid/ip", "https://second.invalid/ip"],
      timeoutMs: 5000,
      mixedPort: 7890,
      stamp: (epoch: 0, version: 0)
    ) { outcome in
      switch outcome {
      case .success:
        XCTFail("expected failure, got a win")
      case .failure(let kind):
        XCTAssertEqual(kind, .failed)
        finished.fulfill()
      }
    }
    prober.start()
    wait(for: [finished], timeout: 5)
  }
}

/// Stubs every request a test session makes. Set `handler` before the
/// call under test and clear it in `defer`.
private final class StubURLProtocol: URLProtocol {
  static var handler: ((URLRequest) -> (Int, Data?, Error?))?

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let handler = Self.handler else {
      client?.urlProtocol(self, didFailWithError: NSError(domain: "stub", code: 0))
      return
    }
    let (status, data, error) = handler(request)
    if let error {
      client?.urlProtocol(self, didFailWithError: error)
      return
    }
    guard let url = request.url,
          let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else {
      client?.urlProtocol(self, didFailWithError: NSError(domain: "stub", code: 0))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if let data { client?.urlProtocol(self, didLoad: data) }
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

private func stubSession() -> URLSession {
  let config = URLSessionConfiguration.ephemeral
  config.protocolClasses = [StubURLProtocol.self]
  return URLSession(configuration: config)
}


extension RunnerTests {
  func testPureFileAndInitializationMethodsStayOnAppCoreWhileVPNIsRunning() throws {
    let router = CoreFrameRouter()
    let local = ["core.hello", "core.init", "core.capabilities", "config.read", "config.validate",
                 "config.decrypt", "profile.inspect", "profile.outbounds", "profile.build",
                 "validate.proxies", "validate.filters", "convert.subscription", "convert.encodeLinks",
                 "convert.decodeLinks", "mitm.certificate", "mitm.generateCertificate",
                 "mitm.issueCertificate", "engine.state"]
    for (index, method) in local.enumerated() {
      let request = try frame(["id": 700 + index, "method": method, "params": ["path": "/app/profile.yaml"]])
      let routed = try XCTUnwrap(router.outgoing(request, current: .tunnel))
      XCTAssertEqual(routed.0, .app, method)
      XCTAssertEqual(routed.1, request)
      let reply = try frame(["id": 700 + index, "result": ["method": method]])
      XCTAssertNotNil(router.incoming(reply, source: .app, current: .tunnel), method)
    }
    for (index, method) in ["config.apply", "config.patch", "config.general", "proxy.select", "traffic.watch", "core.stats"].enumerated() {
      let request = try frame(["id": 800 + index, "method": method])
      XCTAssertEqual(router.outgoing(request, current: .tunnel)?.0, .tunnel, method)
    }
    let watch = try frame(["id": 900, "method": "engine.state", "params": ["credit": 0]])
    XCTAssertEqual(router.outgoing(watch, current: .tunnel)?.0, .tunnel)
  }

  func testAppRuntimeRetirementRejectsLateRepliesWithoutRetiringFileOrTunnelWork() throws {
    let router = CoreFrameRouter()
    _ = router.outgoing(try frame(["id": 911, "method": "config.apply"]), current: .app)
    _ = router.outgoing(try frame(["id": 912, "method": "config.read"]), current: .tunnel)
    _ = router.outgoing(try frame(["id": 913, "method": "core.init"]), current: .tunnel)
    _ = router.outgoing(try frame(["id": 914, "method": "engine.state"]), current: .app)
    _ = router.outgoing(try frame(["id": 915, "method": "proxy.select"]), current: .tunnel)
    let retired = try router.retireAppRuntime().map { try object($0) }
    XCTAssertEqual(retired.count, 1)
    XCTAssertEqual(retired.first?["id"] as? Int, 911)
    let error = try XCTUnwrap(retired.first?["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? Int, -32001)
    XCTAssertEqual(error["data"] as? NSDictionary, ["kind": "transport_error"] as NSDictionary)
    XCTAssertNil(router.incoming(try frame(["id": 911, "result": ["stale": true]]), source: .app, current: .tunnel))
    for id in [912, 913, 914] {
      XCTAssertNotNil(router.incoming(try frame(["id": id, "result": ["kept": true]]), source: .app, current: .tunnel))
    }
    XCTAssertNotNil(router.incoming(try frame(["id": 915, "result": ["selected": true]]), source: .tunnel, current: .tunnel))
    XCTAssertTrue(router.retireAppRuntime().isEmpty)
  }

  func testAppRuntimeRetirementDropsWatchCreditAndLateEventsButPreservesNewTunnelSub() throws {
    let router = CoreFrameRouter()
    let appSub = try openTraffic(router, id: 921, source: .app, nativeSub: 9, totalDown: 1)
    XCTAssertTrue(router.retireAppRuntime().isEmpty, "Opened watch already received its unary reply")
    XCTAssertFalse(router.hasSubscription(nativeSub: 9, source: .app))
    XCTAssertNil(router.outgoing(try frame(["method": "$/credit", "params": ["sub": appSub, "n": 1]]), current: .tunnel))
    XCTAssertNil(router.outgoing(try frame(["method": "$/cancel", "params": ["id": 921]]), current: .tunnel))
    let tunnelSub = try openTraffic(router, id: 922, source: .tunnel, nativeSub: 9, totalDown: 2)
    XCTAssertNotEqual(tunnelSub, appSub)
    let event = try frame(["method": "$/event", "params": ["sub": 9, "events": [["totalDown": 99]]]])
    XCTAssertNil(router.incoming(event, source: .app, current: .tunnel))
    let received = try object(router.incoming(event, source: .tunnel, current: .tunnel))
    XCTAssertEqual((received["params"] as? [String: Any])?["sub"] as? Int, tunnelSub)
  }
}
