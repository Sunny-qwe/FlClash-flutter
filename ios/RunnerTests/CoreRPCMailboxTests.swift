import Foundation
import XCTest
@testable import Runner

/// The filesystem, client, server, admission queue and ID mapping are all the
/// production implementation. Only the downstream Core response is controlled.
final class CoreRPCMailboxTests: XCTestCase {
  private final class Fixture {
    struct Call {
      let data: Data
      let nonce: UUID
      let generation: UUID
      let reply: (Data?) -> Void
    }
    let container: URL
    let box: CoreRPCMailbox
    let client: CoreRPCMailbox.Client
    let queue = DispatchQueue(label: "mailbox.production.tests")
    var server: CoreRPCMailbox.Server!
    var calls: [Call] = [] // accessed only behind queue.sync barriers

    init() throws {
      container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      box = CoreRPCMailbox(container: container)
      client = CoreRPCMailbox.Client(container: container)
      try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
      server = CoreRPCMailbox.Server(container: container, queue: queue) { [weak self] data, nonce, generation, reply in
        self?.calls.append(Call(data: data, nonce: nonce, generation: generation, reply: reply))
        let frame = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if frame?["id"] == nil { reply(nil) }
      }
      try queue.sync { try server.start(polling: false) }
    }
    func drain(now: TimeInterval = Date().timeIntervalSince1970) {
      queue.sync { server.drain(now: now) }
      flush()
    }
    func flush() { queue.sync {} }
    func finish(_ index: Int, _ data: Data?) {
      queue.sync { calls[index].reply(data) }
      flush() // the real callback enqueues writeReply on coreQueue
    }
    func restart() throws { try queue.sync { try server.start(polling: false) } }
    func close() {
      client.invalidate()
      queue.sync { server.stop() }
      try? FileManager.default.removeItem(at: container)
    }
    func request() throws -> CoreRPCMailbox.Envelope {
      let file = try XCTUnwrap(box.files(box.commands).first)
      return try box.read(file, limit: CoreRPCMailbox.maximumRequestBytes)
    }
  }

  private func json(_ value: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
  }
  private func object(_ data: Data?) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
  }
  private func value(_ result: Result<Data?, Error>?) throws -> [String: Any] {
    try object(try XCTUnwrap(result).get())
  }
  private func assertFailure(_ error: Error, _ expected: CoreRPCMailbox.Failure,
                             file: StaticString = #filePath, line: UInt = #line) {
    switch (error as? CoreRPCMailbox.Failure, expected) {
    case (.some(.notReady), .notReady), (.some(.full), .full),
         (.some(.tooLarge), .tooLarge), (.some(.expired), .expired),
         (.some(.invalidReply), .invalidReply), (.some(.sessionChanged), .sessionChanged): break
    default: XCTFail("Expected \(expected), received \(error)", file: file, line: line)
    }
  }
  private func assertFailure(_ result: Result<Data?, Error>?, _ expected: CoreRPCMailbox.Failure,
                             file: StaticString = #filePath, line: UInt = #line) {
    guard case .failure(let error)? = result else {
      XCTFail("Expected failure \(expected), received \(String(describing: result))", file: file, line: line)
      return
    }
    assertFailure(error, expected, file: file, line: line)
  }

  func testMutationRequestsAndNativeResultsAndErrorsRoundTripWithoutTranslation() throws {
    let f = try Fixture(); defer { f.close() }
    var nativeIDs = Set<Int>()
    for (offset, method) in ["config.apply", "config.patch", "config.general", "proxy.select"].enumerated() {
      for failing in [false, true] {
        let id = 10 + offset
        let params: [String: Any] = ["profile": ["path": "/shared/current.yaml", "overlay": ["mode": "global"]],
                                    "selection": ["Proxy": "日本03"], "value": false, "list": [1, 2, 3]]
        var outcome: Result<Data?, Error>?
        try f.client.send(json(["jsonrpc": "2.0", "id": id, "method": method, "params": params])) { outcome = $0 }
        let envelope = try f.request()
        let index = f.calls.count
        f.drain()
        XCTAssertEqual(f.server.activeCount, 1)
        let sent = try object(f.calls[index].data)
        let native = try XCTUnwrap(sent["id"] as? Int)
        XCTAssertLessThan(native, 0)
        XCTAssertTrue(nativeIDs.insert(native).inserted)
        XCTAssertEqual(sent["method"] as? String, method)
        XCTAssertEqual(sent["params"] as? NSDictionary, params as NSDictionary)
        XCTAssertEqual(f.calls[index].nonce, envelope.nonce)
        XCTAssertEqual(f.calls[index].generation, envelope.generation)
        let body: [String: Any] = failing
          ? ["error": ["code": -32042, "message": "native \(method)", "data": ["kind": "core_error", "retry": false, "items": [1, 2]]]]
          : ["result": ["applied": true, "epoch": 73, "version": 119, "selection": ["Proxy": "日本03"]]]
        var response = body
        response["jsonrpc"] = "2.0"; response["id"] = native
        f.finish(index, try json(response))
        f.client.poll()
        response["id"] = id
        XCTAssertEqual(try value(outcome) as NSDictionary, response as NSDictionary)
        XCTAssertEqual(f.server.activeCount, 0)
        XCTAssertEqual(f.client.pendingCount, 0)
      }
    }
  }

  func testTerminalUnaryMappingsAreReclaimedBeyondTheCapacity() throws {
    let f = try Fixture(); defer { f.close() }
    let count = CoreRPCMailbox.maximumPending * 4 + 1
    var nativeIDs = Set<Int>()
    for index in 0..<count {
      var outcome: Result<Data?, Error>?
      // Reuse an App ID, too: a completed unary must not reserve it forever.
      let id = 17
      try f.client.send(json(["id": id, "method": "config.general"])) { outcome = $0 }
      f.drain()
      XCTAssertEqual(f.calls.count, index + 1, "Mapping capacity exhausted after \(index) completions")
      guard f.calls.count == index + 1 else { return }
      let native = try XCTUnwrap(try object(f.calls[index].data)["id"] as? Int)
      XCTAssertTrue(nativeIDs.insert(native).inserted)
      let body: [String: Any] = index.isMultiple(of: 2)
        ? ["id": native, "result": ["mode": "rule"]]
        : ["id": native, "error": ["code": -32001, "message": "known native error"]]
      f.finish(index, try json(body))
      f.client.poll()
      var expected = body; expected["id"] = id
      XCTAssertEqual(try value(outcome) as NSDictionary, expected as NSDictionary)
      XCTAssertEqual(f.server.activeCount, 0)
      XCTAssertEqual(f.client.pendingCount, 0)
    }
    XCTAssertEqual(f.calls.count, count, "Known unary outcomes must not trigger cancellation")
  }

  func testSingleUnaryFIFOIsAWriteBarrierUntilFirstCompletion() throws {
    let f = try Fixture(); defer { f.close() }
    var completed: [Int] = []
    let methods = ["config.apply", "config.patch", "config.general", "proxy.select"]
    for (index, method) in methods.enumerated() {
      try f.client.send(json(["id": index + 1, "method": method, "params": ["order": index]])) { result in
        if case .failure(let error) = result { XCTFail("Unexpected failure: \(error)") }
        completed.append(index)
      }
    }
    for index in methods.indices {
      f.drain()
      XCTAssertEqual(f.calls.count, index + 1)
      XCTAssertEqual(try object(f.calls[index].data)["method"] as? String, methods[index])
      XCTAssertEqual(f.server.activeCount, 1)
      f.drain()
      XCTAssertEqual(f.calls.count, index + 1, "A second unary crossed the barrier")
      XCTAssertEqual(f.server.lastDrainDecodedCount, 0)
      let id = try XCTUnwrap(try object(f.calls[index].data)["id"] as? Int)
      f.finish(index, try json(["id": id, "result": ["order": index]]))
      f.client.poll()
      XCTAssertEqual(completed, Array(0...index))
    }
    XCTAssertEqual(f.client.pendingCount, 0)
  }

  func testFullUnaryLaneStillAdmitsCreditAndMappedCancel() throws {
    let f = try Fixture(); defer { f.close() }
    for id in 1...CoreRPCMailbox.maximumPending {
      try f.client.send(json(["id": id, "method": "config.patch", "params": ["mode": "rule"]])) { _ in }
    }
    XCTAssertThrowsError(try f.client.send(json(["id": 65, "method": "config.apply"])) { _ in }) {
      self.assertFailure($0, .full)
    }
    f.drain()
    let native = try XCTUnwrap(try object(f.calls[0].data)["id"] as? Int)
    var credit: Result<Data?, Error>?
    var cancel: Result<Data?, Error>?
    try f.client.send(json(["method": "$/credit", "params": ["sub": 91, "n": 4]])) { credit = $0 }
    try f.client.send(json(["method": "$/cancel", "params": ["id": 1]])) { cancel = $0 }
    XCTAssertEqual(f.client.pendingCount, CoreRPCMailbox.maximumPending + 2)
    f.drain()
    XCTAssertEqual(f.calls.count, 4) // initial unary, credit, cancellation, next unary
    XCTAssertEqual(try object(f.calls[1].data)["method"] as? String, "$/credit")
    XCTAssertEqual(try object(f.calls[1].data)["params"] as? NSDictionary, ["sub": 91, "n": 4] as NSDictionary)
    XCTAssertEqual(try object(f.calls[2].data)["method"] as? String, "$/cancel")
    XCTAssertEqual((try object(f.calls[2].data)["params"] as? [String: Int])?["id"], native)
    XCTAssertEqual(try object(f.calls[3].data)["method"] as? String, "config.patch")
    f.client.poll()
    XCTAssertNil(try XCTUnwrap(credit).get())
    XCTAssertNil(try XCTUnwrap(cancel).get())
    XCTAssertEqual(f.server.activeCount, 1)
  }

  func testCancelBeforeAdmissionDeletesCommandAndSettlesOnlyOnce() throws {
    let f = try Fixture(); defer { f.close() }
    var outcomes: [Result<Data?, Error>] = []
    try f.client.send(json(["id": 7, "method": "config.apply", "params": ["profile": ["path": "must-not-run.yaml"]]])) { outcomes.append($0) }
    var cancel: Result<Data?, Error>?
    try f.client.send(json(["method": "$/cancel", "params": ["id": 7]])) { cancel = $0 }
    XCTAssertEqual(outcomes.count, 1)
    assertFailure(outcomes.first, .expired)
    XCTAssertTrue(try f.box.files(f.box.commands).isEmpty)
    f.drain(); f.client.poll(); f.drain(); f.client.poll()
    XCTAssertTrue(f.calls.isEmpty)
    XCTAssertNil(try XCTUnwrap(cancel).get())
    XCTAssertEqual(outcomes.count, 1)
    XCTAssertEqual(f.client.pendingCount, 0)
  }

  func testExpiryReleasesActivePendingAndIDMappingAndRejectsLateCallback() throws {
    let f = try Fixture(); defer { f.close() }
    let now = Date().timeIntervalSince1970
    var outcomes: [Result<Data?, Error>] = []
    try f.client.send(json(["id": 9, "method": "config.patch"]), now: now) { outcomes.append($0) }
    f.drain(now: now)
    let native = try XCTUnwrap(try object(f.calls[0].data)["id"] as? Int)
    f.drain(now: now + CoreRPCMailbox.maximumLifetime + 1)
    f.client.poll(now: now + CoreRPCMailbox.maximumLifetime + 1)
    XCTAssertEqual(f.server.activeCount, 0)
    XCTAssertEqual(f.client.pendingCount, 0)
    XCTAssertEqual(outcomes.count, 1)
    assertFailure(outcomes.first, .expired)
    XCTAssertEqual(f.calls.count, 2)
    XCTAssertEqual((try object(f.calls[1].data)["params"] as? [String: Int])?["id"], native)
    f.finish(0, try json(["id": native, "result": ["late": true]]))
    XCTAssertTrue(try f.box.files(f.box.replies).isEmpty)
    try f.client.send(json(["method": "$/cancel", "params": ["id": 9]])) { _ in }
    f.drain(); f.client.poll()
    XCTAssertEqual(f.calls.count, 2, "Expired ID mapping was forwarded again")
    XCTAssertEqual(outcomes.count, 1)
  }

  func testCompletedWatchRetainsMappingUntilExplicitCancellationThenReleasesIt() throws {
    let f = try Fixture(); defer { f.close() }
    let now = Date().timeIntervalSince1970
    try f.client.send(json(["id": 12, "method": "traffic.watch"]), now: now) { _ in }
    f.drain(now: now)
    let native = try XCTUnwrap(try object(f.calls[0].data)["id"] as? Int)
    f.finish(0, try json(["id": native, "result": ["sub": 73]]))
    f.client.poll(now: now)
    // The unary deadline does not end an already-open long-lived watch.
    f.drain(now: now + CoreRPCMailbox.maximumLifetime + 1)
    XCTAssertEqual(f.calls.count, 1)
    try f.client.send(json(["method": "$/cancel", "params": ["id": 12]])) { _ in }
    f.drain(); f.client.poll()
    XCTAssertEqual(f.calls.count, 2)
    XCTAssertEqual((try object(f.calls[1].data)["params"] as? [String: Int])?["id"], native)
    try f.client.send(json(["method": "$/cancel", "params": ["id": 12]])) { _ in }
    f.drain(); f.client.poll()
    XCTAssertEqual(f.calls.count, 2, "Explicit cancellation must remove the native mapping")
    XCTAssertEqual(f.client.pendingCount, 0)
  }

  func testReplacementGenerationRevokesOldQueuedMutationAndLateReply() throws {
    let f = try Fixture(); defer { f.close() }
    var old: [Result<Data?, Error>] = []
    try f.client.send(json(["id": 1, "method": "config.apply"])) { old.append($0) }
    let oldEnvelope = try f.request()
    try f.client.send(json(["id": 2, "method": "config.patch"])) { old.append($0) }
    f.drain()
    let oldNative = try XCTUnwrap(try object(f.calls[0].data)["id"] as? Int)
    let replacement = CoreRPCMailbox.Client(container: f.container)
    defer { replacement.invalidate() }
    var current: Result<Data?, Error>?
    try replacement.send(json(["id": 1, "method": "proxy.select", "params": ["name": "new"]])) { current = $0 }
    f.drain()
    XCTAssertEqual(f.calls.count, 3) // old active, lease-revocation cancel, replacement
    XCTAssertEqual(try object(f.calls[1].data)["method"] as? String, "$/cancel")
    XCTAssertEqual(try object(f.calls[2].data)["method"] as? String, "proxy.select")
    XCTAssertEqual(f.calls[0].nonce, f.calls[2].nonce)
    XCTAssertNotEqual(f.calls[0].generation, f.calls[2].generation)
    let newNative = try XCTUnwrap(try object(f.calls[2].data)["id"] as? Int)
    XCTAssertNotEqual(oldNative, newNative)
    f.finish(0, try json(["id": oldNative, "result": ["old": true]]))
    let stale = CoreRPCMailbox.Envelope(nonce: oldEnvelope.nonce, generation: oldEnvelope.generation,
      sequence: oldEnvelope.sequence, deadline: oldEnvelope.deadline,
      payload: try json(["id": 1, "result": ["old": true]]))
    try f.box.write(stale, to: f.box.replies, limit: CoreRPCMailbox.maximumReplyBytes)
    replacement.poll()
    XCTAssertNil(current)
    XCTAssertEqual(replacement.pendingCount, 1)
    f.finish(2, try json(["id": newNative, "result": ["selected": "new"]]))
    replacement.poll()
    XCTAssertEqual(try value(current)["result"] as? NSDictionary, ["selected": "new"] as NSDictionary)
    f.client.poll()
    XCTAssertEqual(old.count, 2)
    for outcome in old { assertFailure(outcome, .sessionChanged) }
    f.drain()
    XCTAssertFalse(try f.calls.contains { try object($0.data)["method"] as? String == "config.patch" })
  }

  func testRestartChangesNonceRejectsOldRequestAndForgedOldNonceReply() throws {
    let f = try Fixture(); defer { f.close() }
    var old: Result<Data?, Error>?
    try f.client.send(json(["id": 1, "method": "config.apply"])) { old = $0 }
    let previous = try f.request()
    f.drain()
    let native = try XCTUnwrap(try object(f.calls[0].data)["id"] as? Int)
    try f.restart()
    XCTAssertNotEqual(try f.box.nonce(), previous.nonce)
    f.client.poll()
    assertFailure(old, .sessionChanged)
    let replacement = CoreRPCMailbox.Client(container: f.container)
    defer { replacement.invalidate() }
    var current: Result<Data?, Error>?
    try replacement.send(json(["id": 1, "method": "proxy.select"])) { current = $0 }
    let next = try f.request()
    // Isolate old-nonce admission from UUID filename ordering and the real
    // single-unary barrier; a new active unary intentionally stops scanning.
    try FileManager.default.removeItem(at: f.box.commands.appendingPathComponent(next.name))
    try f.box.write(previous, to: f.box.commands, limit: CoreRPCMailbox.maximumRequestBytes)
    f.drain()
    XCTAssertTrue(try f.box.files(f.box.commands).isEmpty)
    XCTAssertEqual(f.calls.count, 1, "The previous boot's mutation was admitted")
    try f.box.write(next, to: f.box.commands, limit: CoreRPCMailbox.maximumRequestBytes)
    f.drain()
    XCTAssertEqual(f.calls.count, 2)
    f.finish(0, try json(["id": native, "result": ["stale": true]]))
    XCTAssertTrue(try f.box.files(f.box.replies).isEmpty)
    let forged = CoreRPCMailbox.Envelope(nonce: previous.nonce, generation: next.generation,
      sequence: next.sequence, deadline: next.deadline,
      payload: try json(["id": 1, "result": ["stale": true]]))
    try f.box.write(forged, to: f.box.replies, limit: CoreRPCMailbox.maximumReplyBytes)
    replacement.poll()
    assertFailure(current, .invalidReply)
    XCTAssertEqual(replacement.pendingCount, 0)
  }

  func testReplayedUnaryEnvelopeExecutesOnlyOnceAfterCompletion() throws {
    let f = try Fixture(); defer { f.close() }
    try f.client.send(json(["id": 31, "method": "config.apply"])) { _ in }
    let envelope = try f.request()
    f.drain()
    let native = try XCTUnwrap(try object(f.calls[0].data)["id"] as? Int)
    // Replay during admission cannot become a second mutation later either.
    try f.box.write(envelope, to: f.box.commands, limit: CoreRPCMailbox.maximumRequestBytes)
    f.drain()
    XCTAssertEqual(f.calls.count, 1)
    f.finish(0, try json(["id": native, "result": ["ok": true]]))
    f.client.poll()
    try f.box.write(envelope, to: f.box.commands, limit: CoreRPCMailbox.maximumRequestBytes)
    f.drain()
    XCTAssertEqual(f.calls.count, 1, "Same nonce/generation/sequence executed twice")
    XCTAssertTrue(try f.box.files(f.box.commands).isEmpty)
  }

  func testReplayedCreditEnvelopeIsNotForwardedTwice() throws {
    let f = try Fixture(); defer { f.close() }
    try f.client.send(json(["method": "$/credit", "params": ["sub": 1, "n": 4]])) { _ in }
    let file = try XCTUnwrap(f.box.files(f.box.controls).first)
    let envelope = try f.box.read(file, limit: CoreRPCMailbox.maximumControlBytes)
    f.drain(); f.client.poll()
    XCTAssertEqual(f.calls.count, 1)
    try f.box.write(envelope, to: f.box.controls, limit: CoreRPCMailbox.maximumControlBytes)
    f.drain()
    XCTAssertEqual(f.calls.count, 1)
    XCTAssertTrue(try f.box.files(f.box.controls).isEmpty)
  }

  func testOversizedRequestAndControlAreRejectedWithoutPendingFiles() throws {
    let f = try Fixture(); defer { f.close() }
    let oversized = try json(["id": 1, "method": "config.patch",
                              "params": ["body": String(repeating: "x", count: CoreRPCMailbox.maximumRequestBytes)]])
    XCTAssertThrowsError(try f.client.send(oversized) { _ in XCTFail("Rejected send must not complete") }) {
      self.assertFailure($0, .tooLarge)
    }
    let control = try json(["method": "$/credit", "params": ["body": String(repeating: "x", count: CoreRPCMailbox.maximumControlBytes)]])
    XCTAssertThrowsError(try f.client.send(control) { _ in XCTFail("Rejected control must not complete") }) {
      self.assertFailure($0, .tooLarge)
    }
    XCTAssertEqual(f.client.pendingCount, 0)
    XCTAssertTrue(try f.box.files(f.box.commands).isEmpty)
    XCTAssertTrue(try f.box.files(f.box.controls).isEmpty)
  }

  func testOversizedNativeReplyReturnsStructuredTransportErrorForOriginalID() throws {
    let f = try Fixture(); defer { f.close() }
    var outcome: Result<Data?, Error>?
    try f.client.send(json(["id": 41, "method": "config.general"])) { outcome = $0 }
    f.drain()
    let native = try XCTUnwrap(try object(f.calls[0].data)["id"] as? Int)
    f.finish(0, try json(["id": native, "result": ["body": String(repeating: "x", count: CoreRPCMailbox.maximumReplyBytes)]]))
    f.client.poll()
    let response = try value(outcome)
    XCTAssertEqual(response["id"] as? Int, 41)
    XCTAssertNil(response["result"])
    let error = try XCTUnwrap(response["error"] as? [String: Any])
    XCTAssertEqual(error["code"] as? Int, -32001)
    XCTAssertEqual(error["message"] as? String, "Tunnel RPC response exceeds its limit")
    XCTAssertEqual(error["data"] as? NSDictionary, ["kind": "transport_error"] as NSDictionary)
    XCTAssertEqual(f.client.pendingCount, 0)
    XCTAssertEqual(f.server.activeCount, 0)
  }

  func testStoredByteLimitUsesEncodedLargePayloadsBeforeCountLimit() throws {
    let f = try Fixture(); defer { f.close() }
    let nonce = try f.box.nonce(), generation = UUID()
    let payload = try json(["id": 1, "method": "config.patch", "params": ["body": String(repeating: "p", count: 1536 * 1024)]])
    var total = 0, admitted = 0
    for sequence in 1...CoreRPCMailbox.maximumPending {
      let envelope = CoreRPCMailbox.Envelope(nonce: nonce, generation: generation, sequence: UInt64(sequence),
        deadline: Date().timeIntervalSince1970 + 60, payload: payload)
      let bytes = try JSONEncoder().encode(envelope).count
      if total + bytes > CoreRPCMailbox.maximumStoredBytes {
        XCTAssertThrowsError(try f.box.write(envelope, to: f.box.commands, limit: CoreRPCMailbox.maximumRequestBytes)) {
          self.assertFailure($0, .full)
        }
        break
      }
      try f.box.write(envelope, to: f.box.commands, limit: CoreRPCMailbox.maximumRequestBytes)
      total += bytes; admitted += 1
    }
    XCTAssertGreaterThan(admitted, 1)
    XCTAssertLessThan(admitted, CoreRPCMailbox.maximumPending)
    let files = try f.box.files(f.box.commands)
    XCTAssertEqual(files.count, admitted)
    let stored = try files.reduce(0) { $0 + (try Data(contentsOf: $1)).count }
    XCTAssertEqual(stored, total)
    XCTAssertLessThanOrEqual(stored, CoreRPCMailbox.maximumStoredBytes)
  }

  func testDrainDecodeBudgetBoundsBatchOfLargeStaleFramesAndThenMakesProgress() throws {
    let f = try Fixture(); defer { f.close() }
    // Establish a real lease, but hold the legitimate request aside so stale
    // frames are first regardless of UUID lexical order.
    try f.client.send(json(["id": 99, "method": "config.general"])) { _ in }
    let real = try f.request()
    try FileManager.default.removeItem(at: f.box.commands.appendingPathComponent(real.name))
    let payload = try json(["id": 1, "method": "config.patch", "params": ["body": String(repeating: "b", count: 950 * 1024)]])
    for sequence in 1...4 {
      let stale = CoreRPCMailbox.Envelope(nonce: UUID(), generation: real.generation,
        sequence: UInt64(sequence + 100), deadline: real.deadline, payload: payload)
      try f.box.write(stale, to: f.box.commands, limit: CoreRPCMailbox.maximumRequestBytes)
    }
    let sizes = try f.box.files(f.box.commands).map { try Data(contentsOf: $0).count }
    f.drain()
    XCTAssertEqual(f.server.lastDrainDecodedCount, 2)
    XCTAssertEqual(f.server.lastDrainDecodedBytes, sizes[0] + sizes[1])
    XCTAssertLessThanOrEqual(f.server.lastDrainDecodedBytes, CoreRPCMailbox.maximumDrainBytes)
    XCTAssertEqual(try f.box.files(f.box.commands).count, 2)
    XCTAssertTrue(f.calls.isEmpty)
    f.drain()
    XCTAssertEqual(f.server.lastDrainDecodedCount, 2)
    XCTAssertTrue(try f.box.files(f.box.commands).isEmpty)
    try f.box.write(real, to: f.box.commands, limit: CoreRPCMailbox.maximumRequestBytes)
    f.drain()
    XCTAssertEqual(f.calls.count, 1)
    XCTAssertEqual(try object(f.calls[0].data)["method"] as? String, "config.general")
  }

  func testStrictFilenameAndMismatchedEnvelopeAreRejected() throws {
    let f = try Fixture(); defer { f.close() }
    let envelope = CoreRPCMailbox.Envelope(nonce: try f.box.nonce(), generation: UUID(), sequence: 1,
      deadline: Date().timeIntervalSince1970 + 60, payload: try json(["id": 1, "method": "config.apply"]))
    XCTAssertTrue(CoreRPCMailbox.validName(envelope.name))
    for name in ["../" + envelope.name, envelope.name + ".json", "ready.json", "." + envelope.name,
                 envelope.generation.uuidString + "-" + String(repeating: "１", count: 20) + ".json",
                 envelope.generation.uuidString + "-" + String(repeating: "0", count: 19) + "x.json"] {
      XCTAssertFalse(CoreRPCMailbox.validName(name), name)
    }
    let wrong = f.box.commands.appendingPathComponent(envelope.generation.uuidString + "-00000000000000000002.json")
    try JSONEncoder().encode(envelope).write(to: wrong)
    XCTAssertThrowsError(try f.box.read(wrong, limit: CoreRPCMailbox.maximumRequestBytes))
    let junk = f.box.commands.appendingPathComponent("not-a-mailbox-request.json")
    try Data("ignored".utf8).write(to: junk)
    XCTAssertFalse(try f.box.files(f.box.commands).contains(junk))
    f.drain()
    XCTAssertTrue(f.calls.isEmpty)
  }

  func testSymlinkEnvelopeIsNotReadOrExecutedAndTargetIsUnchanged() throws {
    let f = try Fixture(); defer { f.close() }
    try f.client.send(json(["id": 55, "method": "config.apply"])) { _ in }
    let envelope = try f.request()
    let command = f.box.commands.appendingPathComponent(envelope.name)
    let outside = f.container.appendingPathComponent("outside.json")
    let bytes = try JSONEncoder().encode(envelope)
    try bytes.write(to: outside)
    try FileManager.default.removeItem(at: command)
    try FileManager.default.createSymbolicLink(at: command, withDestinationURL: outside)
    XCTAssertThrowsError(try f.box.read(command, limit: CoreRPCMailbox.maximumRequestBytes))
    f.drain()
    XCTAssertTrue(f.calls.isEmpty)
    XCTAssertEqual(try Data(contentsOf: outside), bytes)
  }

  func testStageProfileCopiesRealYAMLAndPreservesOverlayAndSelection() throws {
    let f = try Fixture(); defer { f.close() }
    let source = f.container.appendingPathComponent("app-private.yaml")
    let yaml = Data("proxies: []\nproxy-groups: []\nrules: [MATCH,DIRECT]\n".utf8)
    try yaml.write(to: source)
    let input = try json(["id": 61, "method": "config.apply", "params": [
      "source": ["compose": [
        "compose": [
          "source": ["path": source.path, "inbounds": false, "system": false],
          "patch": [["op": "replace", "path": "/mode", "value": "global"]],
        ] as [String: Any],
        "selection": ["Proxy": "fresh-node"],
      ] as [String: Any]],
      "extra": ["keep": true],
    ]])
    let (staged, target) = try f.box.stageProfile(input, appHome: nil)
    let file = try XCTUnwrap(target)
    XCTAssertNotEqual(file, source)
    XCTAssertEqual(file.deletingLastPathComponent().standardizedFileURL,
                   f.box.profiles.standardizedFileURL)
    XCTAssertEqual(try Data(contentsOf: file), yaml)
    XCTAssertEqual(try Data(contentsOf: source), yaml)
    let params = try XCTUnwrap(try object(staged)["params"] as? [String: Any])
    let inner = try XCTUnwrap(
      (params["source"] as? [String: Any])?["compose"] as? [String: Any])
    let recipe = try XCTUnwrap(inner["compose"] as? [String: Any])
    XCTAssertEqual((recipe["source"] as? [String: Any])?["path"] as? String, file.path)
    XCTAssertEqual(
      ((recipe["patch"] as? [[String: Any]])?.first?["value"] as? String), "global")
    XCTAssertEqual(inner["selection"] as? [String: String], ["Proxy": "fresh-node"])
    XCTAssertEqual(params["extra"] as? NSDictionary, ["keep": true] as NSDictionary)
  }

  func testStageProfileRejectsOversizedYAMLAndLeavesNoGeneratedProfile() throws {
    let f = try Fixture(); defer { f.close() }
    let source = f.container.appendingPathComponent("oversized.yaml")
    try Data(repeating: 0x61, count: CoreRPCMailbox.maximumRequestBytes + 1).write(to: source)
    let payload = try json(["id": 1, "method": "config.apply", "params": [
      "source": ["whole": ["path": source.path]]]])
    XCTAssertThrowsError(try f.box.stageProfile(payload, appHome: nil)) {
      self.assertFailure($0, .tooLarge)
    }
    let directory = f.box.root.appendingPathComponent("profiles")
    let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    XCTAssertTrue(files.isEmpty)
  }

  func testReplyDeadlineMismatchFailsExactlyOnceAndCleansPendingFiles() throws {
    let f = try Fixture(); defer { f.close() }
    var outcomes: [Result<Data?, Error>] = []
    try f.client.send(json(["id": 71, "method": "config.general"])) { outcomes.append($0) }
    let request = try f.request()
    let invalid = CoreRPCMailbox.Envelope(nonce: request.nonce, generation: request.generation,
      sequence: request.sequence, deadline: request.deadline + 1, payload: try json(["id": 71, "result": [:]]))
    try f.box.write(invalid, to: f.box.replies, limit: CoreRPCMailbox.maximumReplyBytes)
    f.client.poll(); f.client.poll()
    XCTAssertEqual(outcomes.count, 1)
    assertFailure(outcomes.first, .invalidReply)
    XCTAssertEqual(f.client.pendingCount, 0)
    XCTAssertTrue(try f.box.files(f.box.commands).isEmpty)
    XCTAssertTrue(try f.box.files(f.box.replies).isEmpty)
  }
}

extension CoreRPCMailboxTests {
  func testDeadlineHandlerReceivesOriginalAbsoluteDeadlineAndDedicatedCancelUsesNativeID() throws {
    let container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
    let queue = DispatchQueue(label: "mailbox.deadline-handler.tests")
    let box = CoreRPCMailbox(container: container)
    let client = CoreRPCMailbox.Client(container: container)
    var seen: [(Data, UUID, UUID, TimeInterval, (Data?) -> Void)] = []
    var cancelled: [(Int, UUID)] = []
    let server = CoreRPCMailbox.Server(container: container, queue: queue,
      deadlineHandler: { data, nonce, generation, deadline, reply in
        seen.append((data, nonce, generation, deadline, reply))
      }, cancelHandler: { id, nonce in cancelled.append((id, nonce)) })
    defer {
      client.invalidate()
      queue.sync { server.stop() }
      try? FileManager.default.removeItem(at: container)
    }
    try queue.sync { try server.start(polling: false) }
    let now = Date().timeIntervalSince1970
    var outcome: Result<Data?, Error>?
    try client.send(json(["id": 81, "method": "config.patch"]), now: now) { outcome = $0 }
    let file = try XCTUnwrap(box.files(box.commands).first)
    let envelope = try box.read(file, limit: CoreRPCMailbox.maximumRequestBytes)
    queue.sync { server.drain(now: now) }
    let invocation = try XCTUnwrap(seen.first)
    XCTAssertEqual(seen.count, 1)
    XCTAssertEqual(invocation.1, envelope.nonce)
    XCTAssertEqual(invocation.2, envelope.generation)
    XCTAssertEqual(invocation.3, envelope.deadline)
    XCTAssertEqual(invocation.3, now + CoreRPCMailbox.maximumLifetime)
    let native = try XCTUnwrap(try object(invocation.0)["id"] as? Int)
    XCTAssertLessThan(native, 0)
    queue.sync { server.drain(now: envelope.deadline + 1) }
    client.poll(now: envelope.deadline + 1)
    XCTAssertEqual(cancelled.count, 1)
    XCTAssertEqual(cancelled.first?.0, native)
    XCTAssertEqual(cancelled.first?.1, envelope.nonce)
    XCTAssertEqual(seen.count, 1, "Dedicated cancellation must not re-enter the expired request handler")
    assertFailure(outcome, .expired)
    invocation.4(try json(["id": native, "result": ["late": true]]))
    queue.sync {}
    XCTAssertTrue(try box.files(box.replies).isEmpty)
    XCTAssertEqual(server.activeCount, 0)
  }

  func testExpiredQueuedMutationNeverReachesHandler() throws {
    let f = try Fixture(); defer { f.close() }
    let now = Date().timeIntervalSince1970
    var outcome: Result<Data?, Error>?
    try f.client.send(json(["id": 82, "method": "config.apply"]),
                      now: now - CoreRPCMailbox.maximumLifetime - 1) { outcome = $0 }
    f.drain(now: now); f.client.poll(now: now)
    XCTAssertTrue(f.calls.isEmpty)
    assertFailure(outcome, .expired)
    XCTAssertEqual(f.client.pendingCount, 0)
    XCTAssertEqual(f.server.activeCount, 0)
    XCTAssertTrue(try f.box.files(f.box.commands).isEmpty)
  }

  func testExpiredClaimIsCollectedButRenewedReplayTokenStillCannotExecute() throws {
    let f = try Fixture(); defer { f.close() }
    let now = Date().timeIntervalSince1970
    try f.client.send(json(["id": 83, "method": "config.patch"]), now: now) { _ in }
    let original = try f.request()
    f.drain(now: now)
    XCTAssertEqual(f.server.claimedCount, 1)
    let native = try XCTUnwrap(try object(f.calls[0].data)["id"] as? Int)
    f.finish(0, try json(["id": native, "result": ["ok": true]]))
    f.client.poll(now: now)
    let later = now + CoreRPCMailbox.maximumLifetime + 2
    f.drain(now: later)
    XCTAssertEqual(f.server.claimedCount, 0)
    // A malicious writer cannot renew the same nonce/generation/sequence by
    // merely extending its deadline after the dedup cache has been collected.
    let replay = CoreRPCMailbox.Envelope(nonce: original.nonce, generation: original.generation,
      sequence: original.sequence, deadline: later + 30, payload: original.payload)
    try f.box.write(replay, to: f.box.commands, limit: CoreRPCMailbox.maximumRequestBytes)
    f.drain(now: later)
    XCTAssertEqual(f.calls.count, 1)
    XCTAssertEqual(f.server.claimedCount, 0)
    XCTAssertTrue(try f.box.files(f.box.commands).isEmpty)
  }

  func testStagedProfileSurvivesUnfinishedAdmissionThenIsCollectedAfterDeadlineCallback() throws {
    let f = try Fixture(); defer { f.close() }
    let now = Date().timeIntervalSince1970
    let source = f.container.appendingPathComponent("profile.yaml")
    try Data("rules: [MATCH,DIRECT]\n".utf8).write(to: source)
    let payload = try json(["id": 84, "method": "config.apply", "params": [
      "source": ["whole": ["path": source.path]]]])
    let (staged, target) = try f.box.stageProfile(payload, appHome: nil)
    let profile = try XCTUnwrap(target)
    XCTAssertTrue(profile.lastPathComponent.hasPrefix(try f.box.nonce().uuidString + "-"))
    try f.client.send(staged, now: now) { _ in }
    f.drain(now: now)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: now - CoreRPCMailbox.maximumLifetime - 2)],
                                         ofItemAtPath: profile.path)
    let later = now + CoreRPCMailbox.maximumLifetime + 2
    f.drain(now: later)
    XCTAssertTrue(FileManager.default.fileExists(atPath: profile.path), "Core callback still owns this staged file")
    let native = try XCTUnwrap(try object(f.calls[0].data)["id"] as? Int)
    // A terminal response releases ownership even when its RPC already
    // expired. A nil/unknown-outcome callback must remain quarantined.
    f.finish(0, try json(["id": native, "result": ["applied": true]]))
    f.drain(now: later)
    f.client.poll(now: later)
    XCTAssertFalse(FileManager.default.fileExists(atPath: profile.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    XCTAssertEqual(f.client.pendingCount, 0)
  }

  func testSymlinkedCommandDirectoryAndSymlinkProfileSourceFailClosed() throws {
    let f = try Fixture(); defer { f.close() }
    let outside = f.container.appendingPathComponent("outside", isDirectory: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    let backup = f.box.root.appendingPathComponent("commands-backup", isDirectory: true)
    try FileManager.default.moveItem(at: f.box.commands, to: backup)
    try FileManager.default.createSymbolicLink(at: f.box.commands, withDestinationURL: outside)
    defer {
      try? FileManager.default.removeItem(at: f.box.commands)
      try? FileManager.default.moveItem(at: backup, to: f.box.commands)
    }
    XCTAssertThrowsError(try f.client.send(json(["id": 85, "method": "config.apply"])) { _ in })
    f.drain()
    XCTAssertTrue(f.calls.isEmpty)
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    let source = f.container.appendingPathComponent("real.yaml")
    let link = f.container.appendingPathComponent("link.yaml")
    try Data("rules: [MATCH,DIRECT]\n".utf8).write(to: source)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
    XCTAssertThrowsError(try f.box.stageProfile(json(["id": 86, "method": "config.apply",
      "params": ["source": ["whole": ["path": link.path]]]]), appHome: nil))
  }
}
