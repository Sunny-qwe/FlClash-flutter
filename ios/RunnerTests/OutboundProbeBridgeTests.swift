import Foundation
import XCTest
@testable import Runner

final class OutboundProbeBridgeTests: XCTestCase {
  private func session() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [OutboundBridgeURLProtocol.self]
    return URLSession(configuration: config)
  }

  override func tearDown() {
    OutboundBridgeURLProtocol.handler = nil
    super.tearDown()
  }

  func testNamedRoutedAndDirectProbesPreserveParamsAndNativeMetadata() throws {
    for proxy in ["日本高速03/节点", "", "DIRECT"] {
      let params: [String: Any] = [
        "proxy": proxy,
        "urls": ["https://www.cloudflare.com/cdn-cgi/trace", "https://ipwho.is"],
        "timeout": 6200,
      ]
      // Distinct metadata proves the transport does not synthesize [proxy],
      // strip hits/nodeHits, or substitute the app-group route snapshot.
      let answer: [String: Any] = [
        "url": "https://ipwho.is", "body": "{\"ip\":\"198.51.100.9\"}",
        "delay": 53, "chains": ["real-exit", "real-group"],
        "epoch": 73, "version": 119,
        "hits": [["host": "ipwho.is:443", "proxy": proxy, "exit": "real-exit"]],
        "nodeHits": [["host": "ipwho.is:443", "proxy": "real-exit", "exit": "real-exit"]],
      ]
      let data = try JSONSerialization.data(withJSONObject: answer)
      var requests = 0
      OutboundBridgeURLProtocol.handler = { request in
        requests += 1
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:9090/probe/outbound-ip")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer probe-test")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let decoded = try? JSONSerialization.jsonObject(with: Self.body(of: request)) as? NSDictionary
        XCTAssertEqual(decoded, params as NSDictionary)
        return (200, data)
      }
      let client = TunnelControllerClient(session: session(), secret: { "probe-test" })
      let done = expectation(description: "core probe \(proxy)")
      let task = client.probe(method: "probe.outboundIp", params: params) { result in
        if case .success((200, let received)) = result {
          XCTAssertEqual(received, data)
        } else {
          XCTFail("Core result was not preserved: \(result)")
        }
        done.fulfill()
      }
      XCTAssertNotNil(task)
      wait(for: [done], timeout: 5)
      XCTAssertEqual(requests, 1)
    }
  }

  func testRouteCheckUsesTheCoreAndPreservesHeldStamp() throws {
    let params: [String: Any] = ["routes": [[[
      "host": "ipwho.is:443", "proxy": "", "exit": "old-exit",
    ]]]]
    let data = Data("{\"epoch\":73,\"version\":120,\"held\":[false]}".utf8)
    OutboundBridgeURLProtocol.handler = { request in
      XCTAssertEqual(request.url?.path, "/route/check")
      XCTAssertEqual(request.httpMethod, "POST")
      let decoded = try? JSONSerialization.jsonObject(with: Self.body(of: request)) as? NSDictionary
      XCTAssertEqual(decoded, params as NSDictionary)
      return (200, data)
    }
    let client = TunnelControllerClient(session: session(), secret: { "probe-test" })
    let done = expectation(description: "route checked")
    XCTAssertNotNil(client.probe(method: "route.check", params: params) { result in
      if case .success((200, let received)) = result { XCTAssertEqual(received, data) }
      else { XCTFail("Route check failed: \(result)") }
      done.fulfill()
    })
    wait(for: [done], timeout: 5)
  }

  func testUnavailableEndpointDoesNotFallBackToMixedOrDirect() {
    var requests = 0
    OutboundBridgeURLProtocol.handler = { request in
      requests += 1
      XCTAssertEqual(request.url?.path, "/probe/outbound-ip")
      return (404, Data("missing endpoint".utf8))
    }
    let client = TunnelControllerClient(session: session(), secret: { "probe-test" })
    let done = expectation(description: "no fallback")
    XCTAssertNotNil(client.probe(method: "probe.outboundIp", params: [
      "proxy": "named-node", "urls": ["https://ipwho.is"], "timeout": 100,
    ]) { result in
      if case .success((404, _)) = result {} else { XCTFail("404 was masked") }
      done.fulfill()
    })
    wait(for: [done], timeout: 5)
    XCTAssertEqual(requests, 1)
  }

  private static func body(of request: URLRequest) -> Data {
    if let data = request.httpBody { return data }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while stream.hasBytesAvailable {
      let count = stream.read(&buffer, maxLength: buffer.count)
      if count <= 0 { break }
      data.append(contentsOf: buffer.prefix(count))
    }
    return data
  }
}

private final class OutboundBridgeURLProtocol: URLProtocol {
  static var handler: ((URLRequest) -> (Int, Data))?
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard let handler = Self.handler, let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    let (status, data) = handler(request)
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}
