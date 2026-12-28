import Foundation
import XCTest

// MitmResourceRetry.swift is compiled into this test target
// directly (see project.pbxproj), so no @testable import is
// needed for the type under test.
final class MitmResourceRetryTests: XCTestCase {

  private func module(
    _ name: String,
    inForce: Bool = true,
    problem: String? = nil,
    states: [String] = []
  ) -> [String: Any] {
    var module: [String: Any] = [
      "name": name,
      "inForce": inForce,
      "resources": states.map { state in
        ["url": "https://example.com/\(name).js", "state": state] as [String: Any]
      },
    ]
    if let problem {
      module["problem"] = ["reason": problem, "detail": "detail"]
    }
    return module
  }

  private func assess(_ modules: [[String: Any]]) -> MitmResourceRetry.Assessment? {
    MitmResourceRetry.assess(moduleStatusResult: ["modules": modules])
  }

  func testCheckOffsetsAreBoundedAndIncreasing() {
    XCTAssertEqual(MitmResourceRetry.checkOffsetsSeconds, [2, 5, 15, 30])
  }

  func testAllOkIsSettled() {
    let result = assess([
      module("BodianMusic", states: ["ok"]),
      module("NoResources"),
    ])
    XCTAssertEqual(result?.modulesToFetch, [])
    XCTAssertEqual(result?.pendingModules, [])
    XCTAssertEqual(result?.isSettled, true)
  }

  func testEmptyModuleListIsSettled() {
    let result = assess([])
    XCTAssertEqual(result?.isSettled, true)
  }

  func testMissingAndFailedAreFetched() {
    let result = assess([
      module("Missing", states: ["missing"]),
      module("Failed", states: ["ok", "failed"]),
      module("Fine", states: ["ok"]),
    ])
    XCTAssertEqual(result?.modulesToFetch, ["Missing", "Failed"])
    XCTAssertEqual(result?.pendingModules, [])
    XCTAssertEqual(result?.isSettled, false)
  }

  func testFetchingWaitsWithoutFetching() {
    let result = assess([
      module("Downloading", states: ["fetching"]),
    ])
    XCTAssertEqual(result?.modulesToFetch, [])
    XCTAssertEqual(result?.pendingModules, ["Downloading"])
    XCTAssertEqual(result?.isSettled, false)
  }

  func testFetchingPlusMissingStillFetches() {
    let result = assess([
      module("Mixed", states: ["fetching", "missing"]),
    ])
    XCTAssertEqual(result?.modulesToFetch, ["Mixed"])
    XCTAssertEqual(result?.pendingModules, [])
  }

  func testNotInForceModulesAreIgnored() {
    // A problem module (unreadable/duplicate) and an off module
    // are not in force; fetching would not make them run.
    let result = assess([
      module("Unreadable", inForce: false, problem: "unreadable", states: ["missing"]),
      module("Duplicate", inForce: false, problem: "duplicate", states: ["failed"]),
      module("Off", inForce: false, states: ["missing"]),
    ])
    XCTAssertEqual(result?.modulesToFetch, [])
    XCTAssertEqual(result?.pendingModules, [])
    XCTAssertEqual(result?.isSettled, true)
  }

  func testDuplicateNamesFetchOnce() {
    let result = assess([
      module("Same", states: ["missing"]),
      module("Same", states: ["failed"]),
    ])
    XCTAssertEqual(result?.modulesToFetch, ["Same"])
  }

  func testUnknownStateIsPendingNotOk() {
    let result = assess([
      module("Future", states: ["someNewState"]),
    ])
    XCTAssertEqual(result?.modulesToFetch, [])
    XCTAssertEqual(result?.pendingModules, ["Future"])
    XCTAssertEqual(result?.isSettled, false)
  }

  func testMalformedResultIsNilNotSettled() {
    XCTAssertNil(MitmResourceRetry.assess(moduleStatusResult: nil))
    XCTAssertNil(MitmResourceRetry.assess(moduleStatusResult: "nope"))
    XCTAssertNil(MitmResourceRetry.assess(moduleStatusResult: [String: Any]()))
    XCTAssertNil(MitmResourceRetry.assess(moduleStatusResult: ["modules": "nope"]))
  }

  func testRealJSONShapeParses() throws {
    // The exact wire shape: JSONSerialization output, where
    // inForce arrives as an NSNumber-backed Bool.
    let json = """
      {"modules":[
        {"name":"BodianMusic","inForce":true,
         "resources":[{"url":"https://example.com/BodianMusic.js","state":"missing"}]},
        {"name":"Broken","inForce":false,
         "problem":{"reason":"unreadable","detail":"no such file"},
         "resources":[{"url":"https://example.com/x.js","state":"failed"}]},
        {"name":"Ready","inForce":true,
         "resources":[{"url":"https://example.com/y.js","state":"ok","file":"managed/abc.js"}]}
      ]}
      """
    let result = try JSONSerialization.jsonObject(with: Data(json.utf8))
    let assessment = MitmResourceRetry.assess(moduleStatusResult: result)
    XCTAssertEqual(assessment?.modulesToFetch, ["BodianMusic"])
    XCTAssertEqual(assessment?.pendingModules, [])
    XCTAssertEqual(assessment?.isSettled, false)
  }
}
