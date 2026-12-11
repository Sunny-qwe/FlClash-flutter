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
    let apply = TunnelBootSetup.applyParams(
      configURL: staged, overlay: setup.overlay, selection: setup.selection, options: setup.options)
    let profile = try XCTUnwrap(apply["profile"] as? [String: Any])
    XCTAssertEqual(profile["path"] as? String, staged.path)
    XCTAssertNotEqual(profile["path"] as? String, source.path)
    XCTAssertNil(profile["overlay"], "Concord ProfileRef only accepts path; overlay must be top-level")
    XCTAssertEqual(apply["overlay"] as? NSDictionary, overlay as NSDictionary)
    XCTAssertEqual((apply["options"] as? [String: Any])?["testUrl"] as? String, "https://example.com")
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
    let apply = TunnelBootSetup.applyParams(
      configURL: config, overlay: setup.overlay, selection: setup.selection, options: setup.options)
    XCTAssertEqual(apply["selection"] as? [String: String], ["Proxy": "forwarded-node", "日本组": "节点B"])
    XCTAssertNil((apply["profile"] as? [String: Any])?["overlay"])
    XCTAssertEqual(apply["overlay"] as? NSDictionary, overlay as NSDictionary)
    XCTAssertEqual((apply["options"] as? [String: Any])?["testUrl"] as? String, "https://example.com")
    XCTAssertEqual((apply["profile"] as? [String: Any])?["path"] as? String, config.path)
    XCTAssertNil(apply["base"], "config.apply takes profile, not the startup-only base key")
  }

  func testMissingSelectionIsExplicitlyEmptyAndCannotRestorePersistedSelection() throws {
    let setup = TunnelBootSetup(setup: ["base": ["path": "/old/path", "overlay": [:]]])
    let apply = TunnelBootSetup.applyParams(configURL: URL(fileURLWithPath: "/new/config.yaml"),
                                           overlay: setup.overlay, selection: setup.selection)
    XCTAssertEqual(apply["selection"] as? [String: String], [:])
    XCTAssertEqual((apply["profile"] as? [String: Any])?["path"] as? String, "/new/config.yaml")
    XCTAssertNil(apply["overlay"])
    XCTAssertNil((apply["profile"] as? [String: Any])?["overlay"])
  }

  func testMalformedOptionalSetupFieldsDoNotInjectOldSelectionOrOverlay() {
    let setup = TunnelBootSetup(setup: ["base": ["overlay": "invalid"], "selection": ["Proxy": 42]])
    XCTAssertNil(setup.overlay)
    XCTAssertTrue(setup.selection.isEmpty)
    XCTAssertNil(setup.options)
    let apply = TunnelBootSetup.applyParams(configURL: URL(fileURLWithPath: "/new/config.yaml"),
                                           overlay: setup.overlay, selection: setup.selection)
    XCTAssertEqual(apply["selection"] as? [String: String], [:])
    XCTAssertNil(apply["overlay"])
    XCTAssertNil((apply["profile"] as? [String: Any])?["overlay"])
  }

  func testSanitizeForwardedConfigPatchStripsControllerAndTunKeys() throws {
    let cors: [String: Any] = ["allowOrigins": [String](), "allowPrivateNetwork": false]
    let legacyCors: [String: Any] = ["allowOrigins": ["*"]]
    let tun: [String: Any] = ["enable": false, "device": "FlClash", "autoRoute": true]
    let patchParams: [String: Any] = [
      "mixedPort": 7890,
      "mode": "global",
      "ipv6": true,
      "hostCredential": "user:pass",
      "externalController": "",
      "external_controller": "127.0.0.1:9999",
      "secret": "app-secret",
      "externalControllerCors": cors,
      "external_controller_cors": legacyCors,
      "tun": tun,
    ]
    let request: [String: Any] = [
      "jsonrpc": "2.0",
      "id": 7,
      "method": "config.patch",
      "params": patchParams,
    ]
    let sanitized = TunnelBootSetup.sanitizeForwardedRequest(request)
    let params = try XCTUnwrap(sanitized["params"] as? [String: Any])
    XCTAssertEqual(params["mixedPort"] as? Int, 7890)
    XCTAssertEqual(params["mode"] as? String, "global")
    XCTAssertEqual(params["ipv6"] as? Bool, true)
    XCTAssertEqual(params["hostCredential"] as? String, "user:pass")
    XCTAssertNil(params["externalController"])
    XCTAssertNil(params["external_controller"])
    XCTAssertNil(params["secret"])
    XCTAssertNil(params["externalControllerCors"])
    XCTAssertNil(params["external_controller_cors"])
    XCTAssertNil(params["tun"])
  }

  func testSanitizeForwardedConfigApplyStripsControllerKeysFromHostOnly() throws {
    let cors: [String: Any] = ["allowOrigins": [String](), "allowPrivateNetwork": false]
    let hostInput: [String: Any] = [
      "externalController": "",
      "secret": "app-secret",
      "externalControllerCors": cors,
      "hostCredential": "user:pass",
    ]
    let applyParams: [String: Any] = [
      "profile": ["path": "/group/core-rpc/profiles/test.yaml"],
      "selection": ["Proxy": "NodeA"],
      "host": hostInput,
    ]
    let request: [String: Any] = [
      "jsonrpc": "2.0",
      "id": 9,
      "method": "config.apply",
      "params": applyParams,
    ]
    let sanitized = TunnelBootSetup.sanitizeForwardedRequest(request)
    let params = try XCTUnwrap(sanitized["params"] as? [String: Any])
    let host = try XCTUnwrap(params["host"] as? [String: Any])
    XCTAssertEqual(host["hostCredential"] as? String, "user:pass")
    XCTAssertNil(host["externalController"])
    XCTAssertNil(host["secret"])
    XCTAssertNil(host["externalControllerCors"])
    XCTAssertEqual(params["selection"] as? [String: String], ["Proxy": "NodeA"])
  }

  func testSanitizeForwardedNonConfigRequestIsUnchanged() throws {
    let request: [String: Any] = [
      "jsonrpc": "2.0",
      "id": 11,
      "method": "proxy.select",
      "params": ["group": "Proxy", "proxy": "NodeB", "secret": "keep"],
    ]
    let sanitized = TunnelBootSetup.sanitizeForwardedRequest(request)
    let params = try XCTUnwrap(sanitized["params"] as? [String: Any])
    XCTAssertEqual(params["group"] as? String, "Proxy")
    XCTAssertEqual(params["proxy"] as? String, "NodeB")
    XCTAssertEqual(params["secret"] as? String, "keep")
  }

  func testBootGeneralPatchExtractsMixedPortAndScalarSettingsFromOverlay() {
    let overlay: [String: Any] = [
      "mixed-port": 7891,
      "allow-lan": true,
      "mode": "global",
      "log-level": "debug",
      "find-process-mode": "strict",
      "geo-auto-update": true,
      "geo-update-interval": 24,
      "tun": ["enable": false] as [String: Any],
      "external-controller": "",
    ]
    let patch = TunnelBootSetup.bootGeneralPatch(overlay: overlay, fallbackMixedPort: 7890)
    XCTAssertEqual(patch["mixedPort"] as? Int, 7891)
    XCTAssertEqual(patch["allowLan"] as? Bool, true)
    XCTAssertEqual(patch["mode"] as? String, "global")
    XCTAssertEqual(patch["logLevel"] as? String, "debug")
    XCTAssertEqual(patch["findProcessMode"] as? String, "strict")
    XCTAssertEqual(patch["geoAutoUpdate"] as? Bool, true)
    XCTAssertEqual(patch["geoUpdateInterval"] as? Int, 24)
    XCTAssertNil(patch["tun"])
    XCTAssertNil(patch["externalController"])
  }

  func testBootGeneralPatchFallsBackWhenOverlayPortIsZeroOrMissing() {
    let zeroOverlay: [String: Any] = ["mixed-port": 0]
    let withFallback = TunnelBootSetup.bootGeneralPatch(overlay: zeroOverlay, fallbackMixedPort: 8890)
    XCTAssertEqual(withFallback["mixedPort"] as? Int, 8890)

    let withDefault = TunnelBootSetup.bootGeneralPatch(overlay: nil, fallbackMixedPort: 0)
    XCTAssertEqual(withDefault["mixedPort"] as? Int, 7890)
  }

  func testSanitizeOverlayRewritesAppSandboxHttpProviderPathsToRelative() throws {
    let httpProxy: [String: Any] = [
      "type": "http",
      "url": "https://example.com/sub.yaml",
      "path": "/var/mobile/Containers/Data/Application/APP-UUID/Library/Application Support/profiles/providers/1/proxies/abc123",
    ]
    let groupRule: [String: Any] = [
      "type": "http",
      "url": "https://example.com/rules.yaml",
      "path": "/var/mobile/Containers/Shared/AppGroup/GRP-UUID/providers/1/rules/keepme",
    ]
    let inlineRule: [String: Any] = [
      "type": "inline",
      "payload": ["DOMAIN,example.com"],
    ]
    let otherHttpRule: [String: Any] = [
      "type": "http",
      "url": "https://example.com/other.yaml",
      "path": "/var/mobile/Containers/Data/Application/APP-UUID/tmp/cache.yaml",
    ]
    let overlay: [String: Any] = [
      "mitm": ["enable": true] as [String: Any],
      "proxy-providers": ["sub": httpProxy] as [String: Any],
      "rule-providers": [
        "inGroup": groupRule,
        "inline": inlineRule,
        "other": otherHttpRule,
      ] as [String: Any],
    ]
    let sanitized = TunnelBootSetup.sanitizeOverlayForTunnel(
      overlay,
      homePath: "/var/mobile/Containers/Shared/AppGroup/GRP-UUID")
    let proxyProviders = try XCTUnwrap(sanitized["proxy-providers"] as? [String: Any])
    let sub = try XCTUnwrap(proxyProviders["sub"] as? [String: Any])
    XCTAssertEqual(sub["path"] as? String, "providers/1/proxies/abc123")
    let ruleProviders = try XCTUnwrap(sanitized["rule-providers"] as? [String: Any])
    XCTAssertEqual((ruleProviders["inGroup"] as? [String: Any])?["path"] as? String,
                   "/var/mobile/Containers/Shared/AppGroup/GRP-UUID/providers/1/rules/keepme")
    XCTAssertNotNil(ruleProviders["inline"])
    XCTAssertNil((ruleProviders["other"] as? [String: Any])?["path"])
    XCTAssertEqual((sanitized["mitm"] as? [String: Any])?["enable"] as? Bool, true)
  }

  func testSanitizeOverlayStripsControllerAndTunKeys() {
    let tun: [String: Any] = ["enable": true, "stack": "system", "auto-route": true]
    let overlay: [String: Any] = [
      "mode": "rule",
      "external-controller": "0.0.0.0:9090",
      "secret": "profile-secret",
      "external-controller-tls": "0.0.0.0:9443",
      "tun": tun,
    ]
    let sanitized = TunnelBootSetup.sanitizeOverlayForTunnel(overlay)
    XCTAssertEqual(sanitized["mode"] as? String, "rule")
    XCTAssertNil(sanitized["external-controller"])
    XCTAssertNil(sanitized["secret"])
    XCTAssertNil(sanitized["external-controller-tls"])
    XCTAssertNil(sanitized["tun"])
  }

  func testEvaluateProfileScriptSupportsConstArrowFunctionAndSnifferMutation() throws {
    let script = """
      const main = (config) => {
        config.sniffer = { enable: true, 'parse-pure-ip': true };
        config.rules = ['IP-CIDR,180.76.76.200/32,REJECT,no-resolve', ...(config.rules || [])];
        return config;
      };
      """
    let input = #"{"mode":"rule","rules":["MATCH,DIRECT"]}"#
    let result = ConcordTunnelPlugin.evaluateProfileScript(script: script, config: input)
    let output = try result.get()
    let obj = try object(Data(output.utf8))
    XCTAssertEqual(obj["mode"] as? String, "rule")
    let sniffer = try XCTUnwrap(obj["sniffer"] as? [String: Any])
    XCTAssertEqual(sniffer["enable"] as? Bool, true)
    XCTAssertEqual(sniffer["parse-pure-ip"] as? Bool, true)
    let rules = try XCTUnwrap(obj["rules"] as? [String])
    XCTAssertEqual(rules, ["IP-CIDR,180.76.76.200/32,REJECT,no-resolve", "MATCH,DIRECT"])
  }

  func testEvaluateProfileScriptPassthroughAsyncAndErrorCases() throws {
    let passthrough = ConcordTunnelPlugin.evaluateProfileScript(
      script: "function main(config) {}",
      config: #"{"mode":"rule"}"#
    )
    XCTAssertEqual(try passthrough.get(), #"{"mode":"rule"}"#)

    let asyncResult = ConcordTunnelPlugin.evaluateProfileScript(
      script: "async function main(config) { config.mode = 'global'; return config; }",
      config: #"{"mode":"rule"}"#
    )
    let asyncObj = try object(Data(try asyncResult.get().utf8))
    XCTAssertEqual(asyncObj["mode"] as? String, "global")

    let missingEntry = ConcordTunnelPlugin.evaluateProfileScript(
      script: "const value = 1;",
      config: "{}"
    )
    if case .failure(let err) = missingEntry {
      XCTAssertTrue(err.message.contains("main()"), err.message)
    } else {
      XCTFail("Expected missing main() failure")
    }

    let thrown = ConcordTunnelPlugin.evaluateProfileScript(
      script: "function main() { throw new Error('bad profile'); }",
      config: "{}"
    )
    if case .failure(let err) = thrown {
      XCTAssertTrue(err.message.contains("bad profile"), err.message)
    } else {
      XCTFail("Expected thrown error failure")
    }
  }

  func testMitmApplySummaryReadsFinalParams() {
    let summary = TunnelBootSetup.mitmApplySummary([
      "overlay": [
        "mitm": [
          "enable": true,
          "decrypt-tls": true,
          "ca-fingerprint": "AA:BB:CC:DD:EE:FF:00:11",
          "hostname": ["-*.excluded.example", "api.example.test"],
        ] as [String: Any],
      ] as [String: Any],
      "options": ["testUrl": "https://example.com"],
    ])
    XCTAssertEqual(
      summary,
      "enable=true, decrypt-tls=true, fp=AABBCCDD, hosts=2, "
        + "excl=[-*.excluded.example], "
        + "head=[-*.excluded.example,api.example.test], trustedCa=absent")
  }

  func testMitmApplySummaryDistinguishesEmptyTrustedCa() {
    // An empty mitmTrustedCa means the host trusts no CA and blocks
    // all 443 decryption; absent leaves the config's pin in charge.
    // The summary must not collapse the two.
    XCTAssertEqual(
      TunnelBootSetup.mitmApplySummary(["options": ["mitmTrustedCa": ""]]),
      "mitm=absent, trustedCa=empty")
    XCTAssertEqual(
      TunnelBootSetup.mitmApplySummary([:]),
      "mitm=absent, trustedCa=absent")
  }
}
