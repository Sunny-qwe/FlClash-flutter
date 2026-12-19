import Flutter
import Foundation
import CoreLocation
import JavaScriptCore
import NetworkExtension
import Security
import UserNotifications

/// Bridges Dart's `Service` (lib/plugins/service.dart) to iOS.
///
/// Channels mirror Android's ServicePlugin:
/// - `com.follow.clash/service`: init / session / shutdown / getRunTime /
///   syncState / syncConfig / start / stop. `start`/`stop` drive
///   NEVPNManager; `syncConfig` writes the config the extension boots from.
/// - `com.follow.clash/core`: `send` carries one JSON-RPC frame to the Core
///   that owns the session right now — the in-app Core while the tunnel is
///   down, the extension Core (via `sendProviderMessage`) once it is up.
/// - `com.follow.clash/wifi_ssid`: `getSsid` reads the current Wi-Fi name
///   with NEHotspotNetwork; `checkPermission`/`requestPermission` answer
///   the location permission the SSID read needs.
/// - `com.follow.clash/app`: `openCertificateSettings` opens the Settings
///   app (the Certificate Trust Settings page itself has no usable deep
///   link); `openAppSettings` opens the app's own Settings page, where the
///   camera switch and the other app permissions live; `verifyMitmLeaf`
///   evaluates a Core-signed leaf against the system trust store with
///   SecTrust, the same check the Swift app runs to tell whether the
///   FlClash CA is installed and fully trusted.
///
/// The in-app Core (v0.1.4) is the same ConcordCore.framework the extension
/// links, started at `init` in this process: with no tunnel running there
/// would otherwise be no Core for Dart's handshake to reach. It never
/// starts its engine (Dart sends no `engine.start`), so it binds no ports.
///
/// Pushed Core frames travel the other way through an App Group queue:
/// the extension appends server-pushed frames (JSON-RPC notifications only;
/// request replies come back through `sendProviderMessage`) to
/// `<group>/frames/<seq>.frame`, and this plugin polls the directory and
/// forwards each file as an `event` call on the service channel. Frames
/// from the in-app Core take the same `event` path straight from its
/// deliver callback, with no queue in between.
public final class ConcordTunnelPlugin: NSObject, FlutterPlugin {
  private static let serviceChannelName = "com.follow.clash/service"
  private static let coreChannelName = "com.follow.clash/core"
  private static let wifiSsidChannelName = "com.follow.clash/wifi_ssid"
  private static let appChannelName = "com.follow.clash/app"
  private static let mitmCheckHost = "mitm-check.flclash.invalid"
  private static let appGroupID = "group.434fff4c253add77.1"
  private static let providerBundleID = "com.flclash.ios.sunny.PacketTunnel"
  private static let serverAddress = "FlClash"

  private let serviceChannel: FlutterMethodChannel
  private var manager: NETunnelProviderManager?
  private var commandRevision = 0
  private var startRequested = false
  private var dartSession: Int = 0
  private var connectedAt: Date?
  private var frameTimer: DispatchSourceTimer?
  private var lastFrameSeq = -1
  // Snapshot bypass (v0.1.25) state — see the MARK section below.
  // Synthetic native subscription ids, from 1,000,000 up: the Core
  // numbers its own subs from 1, so these can never collide with a
  // real one. Keyed by RPC method (latest sub only — Dart keeps one
  // live watch per method).
  private var nextSyntheticSub = 1_000_000
  private var syntheticWatches: [String: Int] = [:]
  private var syntheticWatchMtimes: [String: TimeInterval] = [:]
  private var syntheticWatchDelivered: [String: Set<String>] = [:]
  private var snapshotPollTick = 0
  // Controller leg (v0.1.26) state — see the MARK section below.
  private lazy var controllerClient = TunnelControllerClient(secret: { [weak self] in
    self?.tunnelControllerSecret()
  })
  private var controllerTasks: [Int: URLSessionTask] = [:]
  private var controllerDelayWatches: [Int: ControllerDelayRunner] = [:]
  private var controllerProbers: [Int: OutboundIpProber] = [:]
  private var observedStateSeq: Int = 0
  private var cachedMixedPort: Int?
  private var appCoreSession: UInt64 = 0
  private var appCoreStarted = false
  private var appCoreHome: String?
  private let mailboxWorkQueue = DispatchQueue(label: "com.flclash.ios.sunny.rpc-staging")
  private lazy var rpcMailbox: CoreRPCMailbox.Client? = appGroupContainer().map {
    CoreRPCMailbox.Client(container: $0)
  }
  private let frameRouter = CoreFrameRouter()
  private var rpcSource: CoreFrameRouter.Source = .app
  private lazy var providerMessages = CoreProviderMessageQueue(
    transport: { [weak self] data, reply in
      guard let self, self.rpcSource == .tunnel,
            self.manager?.connection.status == .connected,
            let session = self.manager?.connection as? NETunnelProviderSession else {
        throw CoreProviderMessageQueue.Failure.sessionChanged
      }
      try session.sendProviderMessage(data, responseHandler: reply)
    },
    diagnostics: { [weak self] snapshot in
      guard let self, let file = self.appGroupContainer()?
        .appendingPathComponent("bridge-diagnostics.json") else { return }
      var report = snapshot
      report["currentRpcSource"] = self.rpcSource == .tunnel ? "tunnel" : "app"
      report["runtimeVersion"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
      report["runtimeBuild"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
      guard let bytes = try? JSONSerialization.data(withJSONObject: report) else { return }
      try? bytes.write(to: file, options: .atomic)
    })

  /// Route and announce atomically on the main queue before forwarding frames.
  /// Also covers a tunnel already connected when the app attaches.
  private func syncRpcSource() {
    let next: CoreFrameRouter.Source =
      manager?.connection.status == .connected ? .tunnel : .app
    guard next != rpcSource else { return }
    rpcSource = next
    rpcMailbox?.invalidate()
    providerMessages.invalidate()
    clearSyntheticWatches()
    cancelControllerLeg()
    let retired = frameRouter.retire(.tunnel) + (next == .tunnel ? frameRouter.retireAppRuntime() : [])
    for frame in retired {
      serviceChannel.invokeMethod("event", arguments: FlutterStandardTypedData(bytes: frame))
    }
    if next == .tunnel { lastFrameSeq = -1 }
    serviceChannel.invokeMethod("status", arguments: next == .tunnel)
  }

  private func deliverCoreFrame(_ data: Data, source: CoreFrameRouter.Source) {
    syncRpcSource()
    guard let frame = frameRouter.incoming(
      data, source: source, current: rpcSource,
      residentBytes: { source == .app ? currentResidentMemoryBytes() : nil }
    ) else { return }
    serviceChannel.invokeMethod(
      "event", arguments: FlutterStandardTypedData(bytes: frame))
  }
  private var locationManager: CLLocationManager?
  private var wifiPermissionResult: FlutterResult?

  private init(serviceChannel: FlutterMethodChannel) {
    self.serviceChannel = serviceChannel
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let service = FlutterMethodChannel(
      name: serviceChannelName,
      binaryMessenger: registrar.messenger()
    )
    let core = FlutterMethodChannel(
      name: coreChannelName,
      binaryMessenger: registrar.messenger()
    )
    let wifiSsid = FlutterMethodChannel(
      name: wifiSsidChannelName,
      binaryMessenger: registrar.messenger()
    )
    let app = FlutterMethodChannel(
      name: appChannelName,
      binaryMessenger: registrar.messenger()
    )
    let instance = ConcordTunnelPlugin(serviceChannel: service)
    registrar.addMethodCallDelegate(instance, channel: service)
    registrar.addMethodCallDelegate(instance, channel: core)
    registrar.addMethodCallDelegate(instance, channel: wifiSsid)
    registrar.addMethodCallDelegate(instance, channel: app)
  }

  public func handle(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    switch call.method {
    case "init":
      handleInit(call, result: result)
    case "session":
      dartSession = call.arguments as? Int ?? 0
      result(nil)
    case "shutdown":
      handleShutdown(result: result)
    case "getRunTime":
      if let connectedAt {
        result(Int(connectedAt.timeIntervalSince1970 * 1000))
      } else {
        result(0)
      }
    case "syncState":
      handleSyncState(call, result: result)
    case "setOnDemand":
      OnDemandManager.handleSetOnDemand(call, result: result)
    case "syncConfig":
      handleSyncConfig(call, result: result)
    case "requestNotificationPermission":
      handleRequestNotificationPermission(result: result)
    case "getNotificationPermission":
      handleGetNotificationPermission(result: result)
    case "saveNotificationSettings":
      handleSaveNotificationSettings(call, result: result)
    case "postLocalNotification":
      handlePostLocalNotification(call, result: result)
    case "start":
      commandRevision = call.arguments as? Int ?? commandRevision + 1
      startRequested = true
      lastFrameSeq = -1
      handleStart(result: result)
    case "stop":
      commandRevision = call.arguments as? Int ?? commandRevision + 1
      startRequested = false
      handleStop(result: result)
    case "send":
      handleSend(call, result: result)
    case "appGroupPath":
      if let container = appGroupContainer() {
        result(container.path)
      } else {
        result(
          FlutterError(
            code: "no_app_group",
            message: "App Group container unavailable",
            details: nil
          )
        )
      }
    case "getSsid":
      handleGetSsid(result: result)
    case "checkPermission":
      result(wifiPermissionCode())
    case "requestPermission":
      handleRequestWifiPermission(result: result)
    case "openCertificateSettings":
      handleOpenCertificateSettings(result: result)
    case "openAppSettings":
      handleOpenAppSettings(result: result)
    case "verifyMitmLeaf":
      handleVerifyMitmLeaf(call, result: result)
    case "evaluateScript":
      handleEvaluateScript(call, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Opens the Settings app. iOS has no public deep link to the
  /// Certificate Trust Settings page (the App-Prefs scheme is not usable
  /// from third-party apps), so this opens the app's own Settings page and
  /// the in-app guidance spells out the rest: General → About →
  /// Certificate Trust Settings. `userCredentials` (remove flow) has no
  /// distinct destination on iOS.
  private func handleOpenCertificateSettings(result: @escaping FlutterResult) {
    guard let url = URL(string: UIApplication.openSettingsURLString) else {
      result(false)
      return
    }
    UIApplication.shared.open(url, options: [:]) { opened in
      result(opened)
    }
  }

  /// Opens the app's own page in the Settings app, where the camera switch
  /// (scan page) and the other app permissions live. There is no deeper
  /// link a third-party app may open; the caller tells the user where to go.
  private func handleOpenAppSettings(result: @escaping FlutterResult) {
    guard let url = URL(string: UIApplication.openSettingsURLString) else {
      result(false)
      return
    }
    UIApplication.shared.open(url, options: [:]) { opened in
      result(opened)
    }
  }

  /// Evaluates a leaf the Core signed for mitm-check.flclash.invalid
  /// against the system trust store with SecTrust — the same check the
  /// Swift app's MitmCertificateView runs. True only when the CA is
  /// installed AND fully trusted. The evaluation runs off the main thread;
  /// the result returns on it. Malformed input answers false, never an
  /// error.
  private func handleVerifyMitmLeaf(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard let args = call.arguments as? [String: Any],
          let data = (args["der"] as? FlutterStandardTypedData)?.data
    else {
      result(false)
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let trusted = Self.verifyMitmLeaf(data)
      DispatchQueue.main.async { result(trusted) }
    }
  }

  private static func verifyMitmLeaf(_ der: Data) -> Bool {
    guard let certificate = SecCertificateCreateWithData(nil, der as CFData)
    else { return false }
    let policy = SecPolicyCreateSSL(true, mitmCheckHost as CFString)
    var trust: SecTrust?
    guard SecTrustCreateWithCertificates([certificate] as CFArray, policy, &trust)
            == errSecSuccess,
          let trust
    else { return false }
    var error: CFError?
    let trusted = SecTrustEvaluateWithError(trust, &error)
    if !trusted, let error {
      NSLog("[ConcordTunnelPlugin] verifyMitmLeaf untrusted: \(error)")
    }
    return trusted
  }

  private func handleEvaluateScript(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard let args = call.arguments as? [String: Any],
          let script = args["script"] as? String,
          let config = args["config"] as? String
    else {
      result(
        FlutterError(
          code: "invalid_args",
          message: "evaluateScript requires script and config strings",
          details: nil
        )
      )
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let outcome = Self.evaluateProfileScript(script: script, config: config)
      DispatchQueue.main.async {
        switch outcome {
        case .success(let json):
          result(json)
        case .failure(let error):
          result(
            FlutterError(
              code: "script_error",
              message: error.message,
              details: nil
            )
          )
        }
      }
    }
  }

  struct ScriptEvaluationError: Error, Equatable {
    let message: String
  }

  /// Evaluates a Clash/FlClash profile override script (`main(config)`) using
  /// iOS's built-in JavaScriptCore engine, mirroring `rust_api`'s QuickJS
  /// contract (`const main = (config) => ...`, `function main(config)`, async
  /// Promises, and null/undefined passthrough).
  static func evaluateProfileScript(
    script: String,
    config: String
  ) -> Result<String, ScriptEvaluationError> {
    let maybeVm: JSVirtualMachine? = JSVirtualMachine()
    guard let vm = maybeVm else {
      return .failure(ScriptEvaluationError(message: "failed to create JSVirtualMachine"))
    }
    let maybeCtx: JSContext? = JSContext(virtualMachine: vm)
    guard let ctx = maybeCtx else {
      return .failure(ScriptEvaluationError(message: "failed to create JSContext"))
    }
    var capturedError: String?
    ctx.exceptionHandler = { _, exception in
      guard let exception else { return }
      let message = exception.toString() ?? "JavaScript error"
      let stack = exception.objectForKeyedSubscript("stack")?.toString() ?? ""
      let trimmedStack = stack.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmedStack.isEmpty && trimmedStack != "undefined" && !message.contains(trimmedStack) {
        capturedError = "\(message)\n\(trimmedStack)"
      } else {
        capturedError = message
      }
    }
    ctx.evaluateScript("var console = { log(){}, info(){}, warn(){}, error(){}, debug(){} };")
    ctx.evaluateScript(script)
    if let err = capturedError {
      return .failure(ScriptEvaluationError(message: err))
    }
    // Look up `main` via expression evaluation so top-level lexical bindings
    // (`const main = ...`) are found just like `function main(...)`.
    let entry = ctx.evaluateScript("(typeof main === 'function') ? main : undefined")
    if let err = capturedError {
      return .failure(ScriptEvaluationError(message: err))
    }
    guard let entry, !entry.isUndefined else {
      return .failure(ScriptEvaluationError(message: "script does not define main()"))
    }
    let runnerSource = """
      (function(entry, configJson) {
        var parsed;
        try {
          parsed = JSON.parse(configJson);
        } catch (e) {
          return { settled: true, error: "profile is not valid JSON" };
        }
        var outcome = { settled: false, value: undefined, error: undefined };
        var formatError = function(e) {
          if (e && e.stack) {
            var msg = String(e);
            var st = String(e.stack).trim();
            return (st && msg.indexOf(st) === -1) ? (msg + "\\n" + st) : msg;
          }
          return String(e);
        };
        var finish = function(val) {
          if (val === undefined || val === null) {
            outcome.settled = true;
            outcome.value = configJson;
            return;
          }
          try {
            var out = JSON.stringify(val);
            if (out === undefined) {
              outcome.settled = true;
              outcome.error = "main() returned a value that is not JSON";
            } else {
              outcome.settled = true;
              outcome.value = out;
            }
          } catch (e) {
            outcome.settled = true;
            outcome.error = formatError(e);
          }
        };
        var fail = function(e) {
          outcome.settled = true;
          outcome.error = formatError(e);
        };
        try {
          var res = entry(parsed);
          if (res !== null && (typeof res === "object" || typeof res === "function") && typeof res.then === "function") {
            res.then(finish, fail);
          } else {
            finish(res);
          }
        } catch (e) {
          fail(e);
        }
        return outcome;
      })
      """
    guard let runner = ctx.evaluateScript(runnerSource),
          let outcome = runner.call(withArguments: [entry, config])
    else {
      return .failure(ScriptEvaluationError(message: capturedError ?? "script execution failed"))
    }
    if let err = capturedError {
      return .failure(ScriptEvaluationError(message: err))
    }
    if outcome.objectForKeyedSubscript("settled")?.toBool() != true {
      return .failure(ScriptEvaluationError(message: "main() returned a Promise that did not settle"))
    }
    if let errObj = outcome.objectForKeyedSubscript("error"),
       !errObj.isUndefined && !errObj.isNull {
      return .failure(ScriptEvaluationError(message: errObj.toString() ?? "script error"))
    }
    if let valObj = outcome.objectForKeyedSubscript("value"),
       !valObj.isUndefined && !valObj.isNull,
       let str = valObj.toString() {
      return .success(str)
    }
    return .failure(ScriptEvaluationError(message: "main() returned a value that is not JSON"))
  }

  private func appGroupContainer() -> URL? {
    FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: Self.appGroupID
    )
  }

  /// The in-app Core delivers a frame on a Core thread; Dart reads it off
  /// the same `event` stream the extension's replies arrive on.
  private static let appCoreDeliver: @convention(c) (
    UnsafeMutableRawPointer?,
    UnsafePointer<UInt8>?,
    Int
  ) -> Bool = { context, data, len in
    guard let context, let data, len > 0 else { return false }
    let plugin = Unmanaged<ConcordTunnelPlugin>.fromOpaque(context)
      .takeUnretainedValue()
    let bytes = Data(bytes: UnsafeRawPointer(data), count: len)
    DispatchQueue.main.async {
      plugin.deliverCoreFrame(bytes, source: .app)
    }
    return true
  }

  private static let appCoreRelease: @convention(c) (
    UnsafeMutableRawPointer?
  ) -> Void = { context in
    guard let context else { return }
    Unmanaged<ConcordTunnelPlugin>.fromOpaque(context).takeRetainedValue()
  }

  /// Starts the Concord Core in this process (once) and opens the session
  /// Dart handshakes with while the tunnel is down. Best-effort: when it
  /// fails the app keeps the old behaviour (the handshake times out) and
  /// the failure is logged for diagnosis.
  private func startAppCore() {
    guard !appCoreStarted else { return }
    appCoreStarted = true
    guard concord_ios_start() == 0 else {
      NSLog("[ConcordTunnelPlugin] in-app Core failed to start")
      return
    }
    let context = Unmanaged.passRetained(self).toOpaque()
    let session = concord_ios_open_session(
      Self.appCoreDeliver, context, Self.appCoreRelease
    )
    guard session != 0 else {
      // The Core calls the release callback right away when the open
      // fails, so the retain above is already balanced; do not take it.
      NSLog("[ConcordTunnelPlugin] in-app Core session failed to open")
      return
    }
    appCoreSession = session
  }

  private func handleInit(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard (call.arguments as? String) != "ffi" else {
      result("iOS supports method frames only")
      return
    }
    // Remove legacy bridge-diagnostics.json left behind by pre-v0.1.28
    // CoreProviderMessageQueue builds; ios-mailbox-v1 no longer writes it.
    if let staleBridgeDiag = appGroupContainer()?.appendingPathComponent("bridge-diagnostics.json") {
      try? FileManager.default.removeItem(at: staleBridgeDiag)
    }
    startAppCore()
    withManager { managerResult in
      switch managerResult {
      case .success:
        // A new run gets fresh frame numbering: the extension clears
        // the queue and restarts its sequence at startTunnel, so the
        // poller must forget what the previous run delivered.
        self.lastFrameSeq = -1
        self.startFramePolling()
        result("")
      case .failure(let error):
        // The step prefix (e.g. "loadAllFromPreferences failed: …")
        // is what lets the Dart guidance tell a device-side
        // preferences failure apart from a signing problem.
        result(self.managerFailureDetail(for: error))
      }
    }
  }

  private func handleShutdown(result: @escaping FlutterResult) {
    stopFramePolling()
    rpcMailbox?.invalidate()
    providerMessages.invalidate()
    frameRouter.reset()
    clearSyntheticWatches()
    cancelControllerLeg()
    if appCoreSession != 0 {
      concord_ios_close_session(appCoreSession)
      appCoreSession = 0
      appCoreStarted = false
    }
    if let manager, manager.connection.status == .connected ||
      manager.connection.status == .connecting {
      manager.connection.stopVPNTunnel()
    }
    connectedAt = nil
    result(true)
  }

  /// Writes the shared state the tunnel boots from, and derives
  /// `tunnel.json` from the same JSON for the PacketTunnel extension
  /// (its `readTunnelSettings` is the only reader of the Network page's
  /// MTU / congestion controller / route addresses: `shared-state.json`
  /// itself is never read by the extension, so writing the values only
  /// there left all four rows dead). MuYu's delivery: the state also
  /// goes into the App Group UserDefaults (SharedStateStore,
  /// version-stamped with the previous generation kept), and the tunnel
  /// start forwards the profile it names in the start options — that is
  /// how the extension gets its config, not from a synced file. The
  /// tunnel write is best-effort and never fails the call: a stale
  /// tunnel.json is picked up at the next sync, while a failed sync
  /// would drop the Core session. The keys mirror the reader exactly
  /// (`PacketTunnelProvider.readTunnelSettings`) and the Swift app's
  /// `SettingsStore.saveSharedFiles` writer: `enabled` / `stack` /
  /// `mtu` / `congestion-controller` / `route-address` /
  /// `route-exclude-address` / `bypass-private-route` / `ipv6` /
  /// `dns-hijack`. `dns` is deliberately not written (the reader
  /// ignores it and hardcodes the Core's virtual 198.18.0.2), and
  /// `ipv6-address` keeps the reader default (no Dart source owns it).
  private func handleSyncState(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard let container = appGroupContainer(),
          let json = call.arguments as? String,
          let data = json.data(using: .utf8),
          SharedStateStore(appGroupIdentifier: Self.appGroupID)
            .saveSharedState(data)
    else {
      result("shared state could not be saved")
      return
    }
    do {
      try json.write(
        to: container.appendingPathComponent("shared-state.json"),
        atomically: true,
        encoding: .utf8
      )
      writeTunnelSettings(fromSharedStateJSON: json, to: container)
      result("")
    } catch {
      result(error.localizedDescription)
    }
  }

  /// Derives `tunnel.json` from the `vpnOptions` of the shared-state
  /// JSON. Values the user controls come from the Dart side;
  /// `stack` is fixed to the extension default (Dart has no stack
  /// setting; the Swift app defaults to the same value), and
  /// `dns-hijack` is fixed on: iOS has no UI for it, the extension
  /// defaults to true, and `VpnOptions.dnsHijacking` must NOT drive
  /// this key — it is the Android/desktop switch and defaults off,
  /// so wiring it here would silently turn DNS hijacking off on iOS.
  /// `route-address` is the effective included set Dart already
  /// computed (user routes minus the excluded ranges, whole address
  /// space when empty), so it is consistent with
  /// `route-exclude-address` + `bypass-private-route` by
  /// construction. Keys are omitted when Dart sends no usable value
  /// (`mtu` 0, empty congestion controller) so the reader's defaults
  /// apply instead of a clamped 0 / an empty controller string.
  private func writeTunnelSettings(
    fromSharedStateJSON json: String,
    to container: URL
  ) {
    guard let data = json.data(using: .utf8),
          let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let vpn = state["vpnOptions"] as? [String: Any] else {
      NSLog("[ConcordTunnelPlugin] tunnel.json skipped: no vpnOptions in shared state")
      return
    }
    var tunnel: [String: Any] = [
      "enabled": vpn["enable"] as? Bool ?? true,
      "stack": "gvisor",
      "ipv6": vpn["ipv6"] as? Bool ?? false,
      "dns-hijack": true,
      "route-address": vpn["routeAddress"] as? [String] ?? [],
      "route-exclude-address": vpn["routeExcludeAddress"] as? [String] ?? [],
      "bypass-private-route": vpn["bypassPrivateRoute"] as? Bool ?? false,
    ]
    if let mtu = vpn["mtu"] as? NSNumber, mtu.intValue > 0 {
      tunnel["mtu"] = mtu
    }
    if let congestion = vpn["congestionController"] as? String,
       !congestion.isEmpty {
      tunnel["congestion-controller"] = congestion
    }
    if (vpn["localDevLoopback"] as? Bool) == true {
      let rawAddress = (vpn["localDevLoopbackAddress"] as? String)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      tunnel["loopback-address"] = rawAddress.isEmpty ? "10.7.0.1" : rawAddress
    }
    do {
      let out = try JSONSerialization.data(
        withJSONObject: tunnel, options: [.sortedKeys])
      try out.write(
        to: container.appendingPathComponent("tunnel.json"),
        options: .atomic)
    } catch {
      NSLog("[ConcordTunnelPlugin] tunnel.json write failed: \(error.localizedDescription)")
    }
  }

  private func handleRequestNotificationPermission(result: @escaping FlutterResult) {
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
      DispatchQueue.main.async {
        result(granted)
      }
    }
  }

  private func handleGetNotificationPermission(result: @escaping FlutterResult) {
    UNUserNotificationCenter.current().getNotificationSettings { settings in
      let status: String
      switch settings.authorizationStatus {
      case .authorized, .provisional, .ephemeral:
        status = "authorized"
      case .denied:
        status = "denied"
      case .notDetermined:
        status = "notDetermined"
      @unknown default:
        status = "notDetermined"
      }
      DispatchQueue.main.async {
        result(status)
      }
    }
  }

  private func handleSaveNotificationSettings(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard let container = appGroupContainer(),
          let map = call.arguments as? [String: Any],
          let data = try? JSONSerialization.data(withJSONObject: map, options: [.sortedKeys]) else {
      result(false)
      return
    }
    do {
      try data.write(
        to: container.appendingPathComponent("notification-settings.json"),
        options: .atomic
      )
      result(true)
    } catch {
      NSLog("[ConcordTunnelPlugin] notification-settings.json write failed: \(error.localizedDescription)")
      result(false)
    }
  }

  private func handlePostLocalNotification(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard let args = call.arguments as? [String: Any] else {
      result(false)
      return
    }
    let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let subtitle = (args["subtitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let body = (args["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let url = (args["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !title.isEmpty || !body.isEmpty else {
      result(false)
      return
    }
    let content = UNMutableNotificationContent()
    content.title = title.isEmpty ? "FlClash" : title
    if !subtitle.isEmpty { content.subtitle = subtitle }
    content.body = body
    content.sound = .default
    if !url.isEmpty { content.userInfo = ["url": url] }
    let request = UNNotificationRequest(
      identifier: "flclash.app.\(UUID().uuidString)",
      content: content,
      trigger: nil
    )
    UNUserNotificationCenter.current().add(request) { error in
      DispatchQueue.main.async {
        result(error == nil)
      }
    }
  }

  /// Writes the MITM module files the extension Core reads out of the
  /// App Group into it. Dart sends a map — `moduleFiles` /
  /// `resourceFiles`, each a `{source, name}` pair naming a file in the
  /// app sandbox and the plain name it takes in the App Group (see
  /// lib/common/mitm_sync.dart). The config itself no longer travels
  /// here: the extension boots from the profile the Runner forwards in
  /// the tunnel start options, so the `yaml` Dart still sends is ignored
  /// and no config.yaml is written — the file was the MinimalConfig trap
  /// (a failed build synced an empty config and deleted the last-good
  /// one, or the file was never written and the tunnel booted with no
  /// proxies). The order matters: the module texts and resources go in
  /// first and stale files are swept, so the extension never applies a
  /// new config against files from a module list it no longer names. The
  /// Core reads the module texts out of `mitm/modules/` on every
  /// config.apply (`module_texts`, relative to its home), adopts the
  /// staged resources out of `mitm/resources/`, and fetches any resource
  /// still missing after the apply — no merged module JSON is needed,
  /// and no overlay file is written, so the extension keeps loading the
  /// full profile (an overlay would replace its mitm / dns / tun /
  /// general sections wholesale).
  private func handleSyncConfig(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard let container = appGroupContainer() else {
      result("App Group container unavailable")
      return
    }
    guard let args = call.arguments as? [String: Any] else {
      result("syncConfig expects a sync map")
      return
    }
    let moduleFiles = Self.syncFiles(args["moduleFiles"])
    let resourceFiles = Self.syncFiles(args["resourceFiles"])
    let mitmDir = container.appendingPathComponent("mitm")
    let modulesDir = mitmDir.appendingPathComponent("modules")
    let resourcesDir = mitmDir.appendingPathComponent("resources")
    do {
      try FileManager.default.createDirectory(
        at: modulesDir, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(
        at: resourcesDir, withIntermediateDirectories: true)
    } catch {
      result(error.localizedDescription)
      return
    }
    // Module texts first. A text the Core cannot read only turns that
    // module off, so an unreadable source is skipped, not fatal.
    for file in moduleFiles where Self.isPlainFileName(file.name) {
      copyFileIfReadable(
        source: file.source, to: modulesDir.appendingPathComponent(file.name))
    }
    // Resources next. A staged resource the section's adopt-resources
    // names MUST be there at stage time — the Core fails the whole apply
    // when the legacy file it is asked to adopt cannot be read — so a
    // failed copy aborts the sync before the sweep runs.
    var resourceCopyFailed = false
    for file in resourceFiles where Self.isPlainFileName(file.name) {
      if !copyFileIfReadable(
        source: file.source, to: resourcesDir.appendingPathComponent(file.name)) {
        resourceCopyFailed = true
      }
    }
    if resourceCopyFailed {
      result("a MITM resource file could not be copied into the App Group")
      return
    }
    // Sweep what no module names any more. Subdirectories are never
    // touched: the Core's `managed/` and `.staging/` live under
    // mitm/resources/, and its `module-resources.json` index under mitm/.
    sweepFiles(
      dir: modulesDir,
      keeping: Set(moduleFiles.map(\.name)),
      onlySuffix: ".txt")
    sweepFiles(
      dir: resourcesDir,
      keeping: Set(resourceFiles.map(\.name)),
      onlySuffix: nil)
    result("")
  }

  /// A `{source, name}` list out of a method-channel argument. One bad
  /// entry is skipped; a bad list is empty — never fatal to the sync.
  private static func syncFiles(
    _ value: Any?
  ) -> [(source: String, name: String)] {
    guard let entries = value as? [[String: Any]] else { return [] }
    return entries.compactMap { entry in
      guard let source = entry["source"] as? String,
            let name = entry["name"] as? String else { return nil }
      return (source: source, name: name)
    }
  }

  /// A plain file name: no separators, never `.` or `..` — the same rule
  /// the Core's `plain_name` applies to adopt-resources values, so a
  /// malformed name can never escape the module directories.
  private static func isPlainFileName(_ name: String) -> Bool {
    !name.isEmpty && name != "." && name != ".."
      && !name.contains("/") && !name.contains("\\")
  }

  /// Copies a file by bytes (the source lives in the app sandbox, the
  /// destination in the App Group). False when the source cannot be read
  /// or the destination cannot be written.
  @discardableResult
  private func copyFileIfReadable(source: String, to dest: URL) -> Bool {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: source)) else {
      return false
    }
    do {
      try data.write(to: dest, options: .atomic)
      return true
    } catch {
      return false
    }
  }

  /// Deletes the directory's own files whose names are not kept.
  /// Subdirectories are never removed, and dot-prefixed names are never
  /// removed either — both belong to the Core, not to this sync.
  /// `onlySuffix`, when given, limits the sweep to that kind of file.
  private func sweepFiles(
    dir: URL, keeping: Set<String>, onlySuffix suffix: String?
  ) {
    guard let entries = try? FileManager.default.contentsOfDirectory(
      at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
    for entry in entries {
      let name = entry.lastPathComponent
      if keeping.contains(name) { continue }
      if name.hasPrefix(".") { continue }
      if let suffix, !name.hasSuffix(suffix) { continue }
      guard let values = try? entry.resourceValues(forKeys: [.isDirectoryKey]),
            values.isDirectory != true else { continue }
      try? FileManager.default.removeItem(at: entry)
    }
  }

  private func handleStart(result: @escaping FlutterResult) {
    withManager { managerResult in
      switch managerResult {
      case .success(let manager):
        // One startupID per start attempt: the extension's
        // diagnostic record is keyed by it, and the retry below
        // reuses it so the record still describes this one run.
        let startupID = UUID().uuidString
        self.startTunnel(
          with: manager, startupID: startupID, retryAllowed: true,
          result: result)
      case .failure(let error):
        let detail = self.managerFailureDetail(for: error)
        NSLog("[ConcordTunnelPlugin] withManager failed at start: \(detail)")
        self.reportStopped(failure: "service", errorDetail: detail)
        result(false)
      }
    }
  }

  /// The startVPNTunnel call with one retry on a stale/invalid saved
  /// configuration (Swift TunnelManager.start, FlClash
  /// startWithPreferenceRetry): drop the cached manager, reload fresh
  /// (withManager re-arms), and try once more with the same
  /// startupID. Any other error — including configurationDisabled,
  /// which the arm step now fixes before the start — reports at once.
  private func startTunnel(
    with manager: NETunnelProviderManager,
    startupID: String,
    retryAllowed: Bool,
    result: @escaping FlutterResult
  ) {
    // MuYu: forward the tunnel config through the start options — the
    // profile file is read here, in the app process, and its contents
    // travel in the options, so the extension boots from the config of
    // this start. Nil options (no shared state at all) still start the
    // tunnel: the extension then falls back to the profile it staged at
    // the previous start, or fails loudly when there is none.
    let options = TunnelStartOptions.build(
      appGroupIdentifier: Self.appGroupID,
      startupID: startupID
    )
    if let options {
      NSLog(
        "[ConcordTunnelPlugin] start options: %@",
        options[TunnelStartOptions.profileKey] != nil
          ? "with profile" : "without profile")
    } else {
      NSLog("[ConcordTunnelPlugin] start options: none (no shared state)")
    }
    do {
      try manager.connection.startVPNTunnel(options: options)
      result(true)
    } catch {
      if retryAllowed, Self.isRetryablePreferenceError(error) {
        NSLog(
          "[ConcordTunnelPlugin] startVPNTunnel failed with retryable error, retrying once: \(Self.startErrorDetail(for: error))"
        )
        self.manager = nil
        withManager { retryResult in
          switch retryResult {
          case .success(let retryManager):
            self.startTunnel(
              with: retryManager, startupID: startupID,
              retryAllowed: false, result: result)
          case .failure(let retryError):
            let detail = self.managerFailureDetail(for: retryError)
            NSLog(
              "[ConcordTunnelPlugin] withManager failed on start retry: \(detail)"
            )
            self.reportStopped(failure: "service", errorDetail: detail)
            result(false)
          }
        }
        return
      }
      let detail = Self.startErrorDetail(for: error)
      NSLog("[ConcordTunnelPlugin] startVPNTunnel failed: \(detail)")
      self.reportStopped(
        failure: self.failureCode(for: error), errorDetail: detail)
      result(false)
    }
  }

  /// Swift TunnelManager.isRetryablePreferenceError: only
  /// .configurationInvalid and .configurationStale are worth retrying
  /// with a fresh load. NOTE: the initializer is on the nested
  /// `NEVPNError.Code` — `NEVPNError(rawValue:)` does not exist
  /// (v0.1.12 CI caught exactly this mistake).
  private static func isRetryablePreferenceError(_ error: Error) -> Bool {
    let ns = error as NSError
    guard ns.domain == NEVPNErrorDomain,
          let code = NEVPNError.Code(rawValue: ns.code) else { return false }
    switch code {
    case .configurationInvalid, .configurationStale:
      return true
    default:
      return false
    }
  }

  private func handleStop(result: @escaping FlutterResult) {
    guard let manager else {
      result(true)
      return
    }
    // An explicit stop must win over On-Demand: wait for the suspended rules
    // to finish saving before stopping the tunnel, or iOS immediately restarts
    // the tunnel while isOnDemandEnabled is still true (Swift v0.2.31 "VPN 关不了").
    // The Dart side re-arms them on the next manual start (`CoreIos.startListener`).
    OnDemandManager.suspendRules {
      manager.connection.stopVPNTunnel()
      result(true)
    }
  }

  private func handleSend(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard let data = call.arguments as? FlutterStandardTypedData else {
      result(
        FlutterError(
          code: "bad_frame",
          message: "send expects Uint8List",
          details: nil
        )
      )
      return
    }
    // Fire-and-forget at the channel level, like Android's
    // MethodChannelFrameChannel: Dart's CoreClient reads the reply off
    // the `frames` stream, so the reply is forwarded as an `event` on
    // the service channel when it arrives, and this call returns nil
    // at once. (Returning the reply as the method result would lose
    // it — Dart calls send as invokeMethod<void>.)
    //
    // Tunnel up: the extension Core answers. Otherwise the in-app Core
    // answers; routing by status keeps every frame on a Core that is
    // actually running, instead of dropping it into a tunnel that is down.
    syncRpcSource()
    guard let (source, payload) = frameRouter.outgoing(data.data, current: rpcSource) else {
      result(nil)
      return
    }
    if source == .app,
       let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
       object["method"] as? String == "core.init" {
      appCoreHome = (object["params"] as? [String: Any])?["home"] as? String
    }
    if source == .tunnel {
      guard manager?.connection.status == .connected,
            let session = manager?.connection as? NETunnelProviderSession else {
        // A notification for a dead tunnel must never hit the app Core.
        result(nil)
        return
      }
      // Unary replies can take seconds; control notifications have their own
      // bounded lane so a probe cannot withhold stream credit or cancellation.
      // This is bridge backpressure, not an assumption about system IPC limits.
      _ = session
      // v0.1.25: the App -> extension XPC channel is dead on this device
      // (fast nil reply, extension never sees the message). Answer the
      // reads the extension already publishes as snapshot files instead
      // of enqueueing them on the dead queue; anything else falls
      // through to the queue and fails exactly as before.
      if answerFromSnapshots(payload: payload) {
        result(nil)
        return
      }
      // v0.1.26: methods with a controller equivalent go over HTTP to
      // 127.0.0.1:9090 instead of the dead queue.
      let method = ((try? JSONSerialization.jsonObject(with: payload)) as? [String: Any])?["method"] as? String
      // Selection is a real mutation: share the same ordered lane as
      // config.apply/patch, returning the Core's own seq, never a guessed one.
      if method != "proxy.select", answerFromController(payload: payload) {
        result(nil)
        return
      }
      let completion: (Result<Data?, Error>) -> Void = { [weak self] outcome in
        guard let self else { return }
        switch outcome {
        case .success(let reply):
          if let reply { self.deliverCoreFrame(reply, source: .tunnel) }
        case .failure(let error):
          // A failed notification has no JSON-RPC response. A failed request
          // must settle in Dart instead of leaving a three-minute pending call.
          guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                let id = object["id"] as? Int,
                let bytes = try? JSONSerialization.data(withJSONObject: [
                  "jsonrpc": "2.0", "id": id,
                  "error": ["code": -32001, "message": error.localizedDescription,
                            "data": ["kind": "transport_error"]],
                ]) else { return }
          self.deliverCoreFrame(bytes, source: .tunnel)
        }
      }
      if let container = appGroupContainer(),
         let nonce = try? CoreRPCMailbox(container: container).nonce(),
         let mailbox = rpcMailbox {
        let appHome = appCoreHome
        mailboxWorkQueue.async { [weak self] in
          let box = CoreRPCMailbox(container: container)
          do {
            let (staged, file) = try box.stageProfile(payload, appHome: appHome)
            DispatchQueue.main.async {
              guard let self, self.rpcSource == .tunnel,
                    (try? box.nonce()) == nonce else {
                if let file { try? box.remove(file) }
                completion(.failure(CoreRPCMailbox.Failure.sessionChanged))
                return
              }
              do {
                try mailbox.send(staged) { outcome in
                  // A transport timeout does not prove Core stopped reading.
                  // Leave uncertain files to the server's protected GC.
                  if case .success(let reply) = outcome, let reply, let file {
                    let frame = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any]
                    let errorData = (frame?["error"] as? [String: Any])?["data"] as? [String: Any]
                    if errorData?["outcome"] as? String != "unknown" { try? box.remove(file) }
                  }
                  completion(outcome)
                }
              } catch {
                if let file { try? box.remove(file) }
                completion(.failure(error))
              }
            }
          } catch { DispatchQueue.main.async { completion(.failure(error)) } }
        }
      } else {
        // Compatibility with an older extension only. Never resend a nil or
        // timed-out XPC mutation into the mailbox: its outcome is unknown.
        providerMessages.enqueue(payload, completion: completion)
      }
      result(nil)
      return
    }
    guard appCoreSession != 0 else {
      result(
        FlutterError(
          code: "not_connected",
          message: "Tunnel session is not up",
          details: nil
        )
      )
      return
    }
    let sent = payload.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return Int32(0) }
      return concord_ios_send(
        appCoreSession,
        base.assumingMemoryBound(to: UInt8.self),
        payload.count
      )
    }
    guard sent != 0 else {
      result(
        FlutterError(
          code: "core_not_running",
          message: "In-app Core session is closed",
          details: nil
        )
      )
      return
    }
    result(nil)
  }

  // MARK: - Snapshot bypass (v0.1.25)
  //
  // The App -> extension XPC provider-message channel is dead on this
  // device: every sendProviderMessage gets a fast nil reply and the
  // extension never sees the message. 0.1.23 showed every method error
  // == sent with zero replied; 0.1.24 kept the identical signature with
  // a strictly single-slot queue, so concurrency was not the cause and
  // Swift's reacquire-the-manager-on-every-send does not fix it either
  // (the same nil replies were logged against Swift v0.2.122/125).
  // The extension itself is healthy — data plane works, snapshots are
  // fresh, the core answers in-process RPCs (the extension watchdog's
  // own probes move lastRpcReplyAt). So when the tunnel is the serving
  // core, answer the reads the extension already publishes as App Group
  // snapshot files instead of enqueueing them on the dead IPC queue.
  // Anything without a snapshot equivalent (probe.outboundIp,
  // probe.services, delay.*, proxy.select, config.*, profile.build)
  // still goes to the queue and fails exactly as before — that is the
  // follow-up controller leg, not this change.
  //
  // The reply path is identical to an IPC success: the frame is handed
  // to deliverCoreFrame(.tunnel), so CoreFrameRouter.incoming matches
  // requests[id] (recorded by outgoing() at the top of handleSend),
  // allocates a Dart-visible sub for the synthetic native sub, and
  // translates later $/event frames for it. No Dart change.
  //
  // Watch opens are answered from the snapshot file whose `data` IS the
  // core's watch snapshot by construction (the extension writes it from
  // stream data): traffic / connections / proxies / route / engine.
  // The snapshot watches are kept live by a poller (see
  // pollSnapshotWatches): on a file change it emits a resync $/event,
  // and Dart detaches + reopens, which re-reads the fresh file.
  // log / dns / events watches carry no snapshot decoder in Dart — they
  // only yield events — so the poller synthesises real $/event frames
  // with the entries the file gained since the last poll, deduped by
  // canonical entry JSON (the extension buffers are append-only, 500
  // entries, so the delivered-key set stays bounded).
  // Unary reads: proxy.groups from proxies.json verbatim, core.stats
  // synthesised from vpn-diagnostics.json memoryMB (the extension
  // process IS the core's host process — the core runs in-process
  // there; the router still stamps hostProcess "tunnel").
  // All access is on the Runner main queue.

  /// RPC method -> snapshot file name (under <group>/snapshots/).
  private static let snapshotWatchFiles: [String: String] = [
    "traffic.watch": "traffic",
    "connection.watch": "connections",
    "proxy.watch": "proxies",
    "route.watch": "route",
    "engine.state": "engine",
    "mesh.watch": "mesh",
    "log.watch": "logs",
    "dns.watch": "dns",
    "events.watch": "events",
  ]

  /// Watches whose Dart side has no snapshot decoder and only yields
  /// events (rpc_core_api.dart: log.watch / watchDns / watchEvents).
  private static let eventOnlyWatchMethods: Set<String> = [
    "log.watch", "dns.watch", "events.watch",
  ]

  private func clearSyntheticWatches() {
    syntheticWatches.removeAll()
    syntheticWatchMtimes.removeAll()
    syntheticWatchDelivered.removeAll()
  }

  /// Reads one snapshot envelope {"updatedAt": ms, "data": ...} from the
  /// App Group. The extension writes these files atomically, so a read
  /// never sees a torn file. Returns the file mtime and the envelope.
  private func readSnapshotEnvelope(_ name: String) -> (mtime: TimeInterval, envelope: [String: Any])? {
    guard let container = appGroupContainer() else { return nil }
    let url = container.appendingPathComponent("snapshots/\(name).json")
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
          let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970,
          let data = try? Data(contentsOf: url),
          let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return (mtime, envelope)
  }

  /// Canonical dedup key for one snapshot entry (log / dns / core-event
  /// JSON). Sorted keys make the encoding independent of key order.
  private func snapshotEntryKey(_ entry: Any) -> String? {
    guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  /// Delivers one $/event frame for a synthetic watch. The router
  /// translates the synthetic native sub to the Dart sub it allocated
  /// for the open reply; if Dart already cancelled the watch the frame
  /// is dropped by the router.
  private func deliverSyntheticEvent(method: String, params: [String: Any]) {
    guard let sub = syntheticWatches[method] else { return }
    var eventParams = params
    eventParams["sub"] = sub
    let frame: [String: Any] = [
      "jsonrpc": "2.0",
      "method": "$/event",
      "params": eventParams,
    ]
    guard let bytes = try? JSONSerialization.data(withJSONObject: frame) else { return }
    deliverCoreFrame(bytes, source: .tunnel)
  }

  /// Answers a tunnel-bound request from the snapshot files. Returns
  /// true when the request was answered here — the caller must NOT
  /// enqueue it on the IPC queue. Returns false to fall through to the
  /// queue (unknown method, or the file the method needs is absent).
  /// Called only when source == .tunnel, after outgoing() recorded the
  /// request, so deliverCoreFrame() matches the reply to requests[id].
  private func answerFromSnapshots(payload: Data) -> Bool {
    guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
          let id = object["id"] as? Int,
          let method = object["method"] as? String else { return false }

    // Watch opens.
    if let file = Self.snapshotWatchFiles[method] {
      if Self.eventOnlyWatchMethods.contains(method) {
        // No snapshot decoder in Dart: the open only needs a sub, and
        // the current entries follow as an $/event. Answer even when
        // the file does not exist yet (first event up to 5 s away) —
        // the poller delivers the entries when the file appears.
        nextSyntheticSub += 1
        let sub = nextSyntheticSub
        syntheticWatches[method] = sub
        syntheticWatchMtimes[method] = 0
        syntheticWatchDelivered[method] = []
        guard let reply = try? JSONSerialization.data(withJSONObject: [
          "jsonrpc": "2.0", "id": id,
          "result": ["sub": sub],
        ]) else { return false }
        deliverCoreFrame(reply, source: .tunnel)
        deliverNewSnapshotEntries(method: method)
        return true
      }
      guard let (mtime, envelope) = readSnapshotEnvelope(file),
            let snapshot = envelope["data"] else { return false }
      nextSyntheticSub += 1
      let sub = nextSyntheticSub
      syntheticWatches[method] = sub
      syntheticWatchMtimes[method] = mtime
      guard let reply = try? JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0", "id": id,
        "result": ["sub": sub, "snapshot": snapshot],
      ]) else { return false }
      deliverCoreFrame(reply, source: .tunnel)
      return true
    }

    // Unary: proxy.groups — the proxies.json data IS the ProxyGroupsDto.
    if method == "proxy.groups" {
      guard let (_, envelope) = readSnapshotEnvelope("proxies"),
            let groups = envelope["data"] else { return false }
      guard let reply = try? JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0", "id": id, "result": groups,
      ]) else { return false }
      deliverCoreFrame(reply, source: .tunnel)
      return true
    }

    // Unary: core.stats — rss from the extension's resident memory
    // (vpn-diagnostics.json memoryMB, refreshed at tunnel-up and every
    // 30 s). The router stamps hostProcess "tunnel".
    // When Dart asks for an on-demand memory view ("summary" / "detail"),
    // fall through to the live extension Core so the full component
    // breakdown reaches the Memory Detail sheet.
    if method == "core.stats" {
      if let params = object["params"] as? [String: Any],
         let view = params["view"] as? String,
         !view.isEmpty {
        return false
      }
      guard let container = appGroupContainer(),
            let data = try? Data(contentsOf: container.appendingPathComponent("vpn-diagnostics.json")),
            let diagnostics = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let memoryMB = diagnostics["memoryMB"] as? Int else { return false }
      guard let reply = try? JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0", "id": id,
        "result": ["rss": memoryMB * 1_048_576],
      ]) else { return false }
      deliverCoreFrame(reply, source: .tunnel)
      return true
    }

    return false
  }

  /// Delivers the snapshot entries a log / dns / events watch has not
  /// seen yet, as one $/event frame. Called at open time and on every
  /// poll tick where the file changed.
  private func deliverNewSnapshotEntries(method: String) {
    guard let file = Self.snapshotWatchFiles[method],
          let (mtime, envelope) = readSnapshotEnvelope(file),
          let entries = (envelope["data"] as? [String: Any])?["entries"] as? [Any] else { return }
    syntheticWatchMtimes[method] = mtime
    var delivered = syntheticWatchDelivered[method] ?? []
    var fresh: [Any] = []
    var currentKeys: Set<String> = []
    for entry in entries {
      guard let key = snapshotEntryKey(entry) else { continue }
      currentKeys.insert(key)
      if !delivered.contains(key) {
        fresh.append(entry)
        delivered.insert(key)
      }
    }
    // Prune keys that left the bounded buffer, so a re-added entry is
    // delivered again instead of being mistaken for a duplicate.
    syntheticWatchDelivered[method] = delivered.intersection(currentKeys)
    // The select leg's `seq` is the highest StateChanged seq actually
    // observed (v0.1.26): scan the fresh core-event entries for it.
    if method == "events.watch" {
      for entry in fresh {
        guard let event = entry as? [String: Any],
              event["type"] as? String == "stateChanged",
              let seq = (event["seq"] as? NSNumber)?.intValue else { continue }
        observedStateSeq = max(observedStateSeq, seq)
      }
    }
    guard !fresh.isEmpty else { return }
    deliverSyntheticEvent(method: method, params: ["data": fresh])
  }

  /// Keeps the synthetic watches live. Runs on the 100 ms frame timer,
  /// every 5th tick (500 ms); only stats mtimes, and only reads a file
  /// whose mtime moved (the extension flushes at most every 5 s).
  /// Snapshot watches get a resync $/event — Dart detaches + reopens,
  /// which re-reads the fresh file. Event-only watches get the new
  /// entries as a $/event. A watch Dart cancelled (router subscription
  /// gone) is dropped from the map.
  private func pollSnapshotWatches() {
    guard rpcSource == .tunnel, !syntheticWatches.isEmpty else { return }
    // Iterate a copy: the loop drops dead watches from the map.
    for (method, sub) in Array(syntheticWatches) {
      guard frameRouter.hasSubscription(nativeSub: sub, source: .tunnel) else {
        syntheticWatches.removeValue(forKey: method)
        syntheticWatchMtimes.removeValue(forKey: method)
        syntheticWatchDelivered.removeValue(forKey: method)
        continue
      }
      guard let file = Self.snapshotWatchFiles[method],
            let (mtime, _) = readSnapshotEnvelope(file) else { continue }
      let lastMtime = syntheticWatchMtimes[method] ?? 0
      guard mtime > lastMtime else { continue }
      // Record the new mtime BEFORE emitting: the reopen re-reads the
      // file and records it again, but without this a slow reopen
      // would make the next tick emit a duplicate resync.
      syntheticWatchMtimes[method] = mtime
      if Self.eventOnlyWatchMethods.contains(method) {
        deliverNewSnapshotEntries(method: method)
      } else {
        deliverSyntheticEvent(method: method, params: ["resync": true])
      }
    }
  }

  // MARK: - Controller leg (v0.1.26)
  //
  // The App -> extension XPC channel is dead on this device, and the
  // 0.1.25 snapshot bypass only covers reads the extension already
  // publishes as files. The remaining broken methods — probe.outboundIp,
  // probe.services, delay.*, proxy.select — have real equivalents on
  // the extension Core's external controller, a mihomo-compatible REST
  // API at http://127.0.0.1:9090 with Bearer auth (secret in the App
  // Group file tunnel-controller.json, written by the extension at
  // tunnel start). Route table: crates/controller/src/routes.rs;
  // Swift reference client: TunnelController.swift in the Swift app.
  //
  // What moves here, and the shape each method takes:
  // - probe.services -> GET /services?proxy=&names=&timeout= ; the
  //   body {"items": [...]} IS the RPC result's own JSON, so it is
  //   passed through verbatim.
  // - delay.test -> GET /proxies/{name}/delay?url=&timeout= ; 200
  //   {"delay": N} -> value N, 504 -> -1 (timeout), anything else -> -2.
  // - delay.run -> one GET /proxies/{name}/delay per proxy, up to
  //   `concurrency` at a time; each answer is emitted as a $/event
  //   {"data": [{"type": "result", ...}]}, then a {"type": "done"}.
  //   The controller's GET /group/{name}/delay is per-group only and
  //   does not fit Dart's arbitrary proxy list, so it is not used.
  // - proxy.select -> GET /proxies/{group} (before), PUT
  //   /proxies/{group} {"name": proxy} (or DELETE for an empty proxy),
  //   GET again (after); changed = after != before, seq = the highest
  //   StateChanged seq actually observed in events.json (0 when none
  //   was seen — a low watermark the state_sync gates pass; a
  //   fabricated high seq would drop real events). REST select is
  //   stricter than RPC: a first pin on a URLTest/Fallback group
  //   returns 400 "Must be a Selector" — surfaced as a -32602 error
  //   (Dart rolls back + shows the banner, exactly as for an RPC
  //   failure); Selector groups and already-pinned groups work.
  // - probe.outboundIp -> POST /probe/outbound-ip; route.check ->
  //   POST /route/check (core patch 14). JSON DTOs go through unchanged.
  //   The core pins named proxies, evaluates rules for the empty proxy,
  //   and returns real chains/hits/epoch/version. The Runner never dials
  //   echo URLs or falls back to DIRECT/mixed-proxy on this path.
  //
  // NOT moved (no controller endpoint; left on the old path, see
  // REPORT.md §16): config.general (GET /configs drops seq +
  // selections, and no REST response carries seq), config.apply
  // (PATCH /configs only patches live fields), profile.inspect /
  // profile.build (pure file ops), mitm.issueCertificate.
  //
  // Replies travel the same path as the snapshot bypass:
  // deliverCoreFrame(.tunnel), so the router matches requests[id].
  // Unary legs are async — the function returns true as soon as the
  // HTTP work starts; the reply lands when it finishes. A source flip
  // or shutdown cancels the in-flight tasks (cancelControllerLeg);
  // a late reply is dropped by the router because retire() already
  // settled the request. All Dart-facing calls hop to the main queue,
  // like the snapshot bypass.

  /// The controller secret, read-only: the App Group file
  /// `tunnel-controller.json`, written by the extension at tunnel start
  /// (PacketTunnelProvider.tunnelControllerSecret). Nil when the file
  /// is absent — the controller is not up — so no request is attempted
  /// with a guessed secret. The Runner never generates one: a secret
  /// the extension does not know would only buy 401s.
  private func tunnelControllerSecret() -> String? {
    guard let container = appGroupContainer(),
          let data = try? Data(contentsOf: container.appendingPathComponent("tunnel-controller.json")),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let secret = json["secret"] as? String, !secret.isEmpty else { return nil }
    return secret
  }

  /// The live route stamp (RouteStamp {epoch, version}) from the
  /// route.json snapshot the extension keeps, or (0, 0) when the file
  /// is absent. The outbound-IP probe stamps its answer with this so
  /// Dart's RoutedProbe can show it immediately when the route has
  /// not moved; 0/0 is only a fallback — the answer then lands
  /// unverified instead of fresh.
  private func liveRouteStamp() -> (epoch: Int, version: Int) {
    guard let (_, envelope) = readSnapshotEnvelope("route"),
          let data = envelope["data"] as? [String: Any],
          let epoch = (data["epoch"] as? NSNumber)?.intValue,
          let version = (data["version"] as? NSNumber)?.intValue else { return (0, 0) }
    return (epoch, version)
  }

  /// Answers a tunnel-bound request over the controller leg. Returns
  /// true when the request was taken here — the caller must NOT
  /// enqueue it on the IPC queue. Unary legs are async: the function
  /// returns true as soon as the HTTP work starts and the reply lands
  /// via deliverCoreFrame when it finishes.
  private func answerFromController(payload: Data) -> Bool {
    guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
          let id = object["id"] as? Int,
          let method = object["method"] as? String else { return false }
    let params = object["params"] as? [String: Any] ?? [:]
    switch method {
    case "probe.services":
      startServicesLeg(id: id, params: params)
      return true
    case "delay.test":
      startDelayTestLeg(id: id, params: params)
      return true
    case "delay.run":
      startDelayRunLeg(id: id, params: params)
      return true
    case "proxy.select":
      startSelectLeg(id: id, params: params)
      return true
    case "probe.outboundIp":
      startOutboundIpLeg(id: id, params: params)
      return true
    case "route.check":
      startRouteCheckLeg(id: id, params: params)
      return true
    case "$/cancel":
      return cancelControllerWatch(id: params["id"] as? Int)
    default:
      return false
    }
  }

  /// Cancels a controller delay watch Dart detached. Returns true
  /// only when the id belonged to one — every other $/cancel still
  /// goes to the queue exactly as before.
  private func cancelControllerWatch(id: Int?) -> Bool {
    guard let id, let runner = controllerDelayWatches.removeValue(forKey: id) else { return false }
    runner.cancel()
    return true
  }

  /// Stops every in-flight controller task, delay watch and IP prober.
  /// Called on a source flip and on shutdown; a late reply is dropped
  /// by the router because retire() already settled the request.
  private func cancelControllerLeg() {
    for task in controllerTasks.values { task.cancel() }
    controllerTasks.removeAll()
    for runner in controllerDelayWatches.values { runner.cancel() }
    controllerDelayWatches.removeAll()
    for prober in controllerProbers.values { prober.cancel() }
    controllerProbers.removeAll()
    cachedMixedPort = nil
  }

  private func deliverControllerReply(id: Int, result: Any) {
    guard let bytes = try? JSONSerialization.data(withJSONObject: [
      "jsonrpc": "2.0", "id": id, "result": result,
    ]) else { return }
    controllerTasks.removeValue(forKey: id)
    deliverCoreFrame(bytes, source: .tunnel)
  }

  /// A controller failure is a transport failure — the core is not
  /// reachable on this leg — so Dart treats it as core-unavailable,
  /// exactly like the dead queue's -32001.
  private func deliverControllerTransportError(id: Int, message: String) {
    guard let bytes = try? JSONSerialization.data(withJSONObject: [
      "jsonrpc": "2.0", "id": id,
      "error": ["code": -32001, "message": message,
                "data": ["kind": "transport_error"]],
    ]) else { return }
    controllerTasks.removeValue(forKey: id)
    deliverCoreFrame(bytes, source: .tunnel)
  }

  /// A semantic rejection from the controller (e.g. select on a
  /// non-Selector group): -32602, not a transport error — the core is
  /// up, the request was refused. Dart rolls the optimistic change
  /// back and shows the banner.
  private func deliverControllerRequestError(id: Int, message: String) {
    guard let bytes = try? JSONSerialization.data(withJSONObject: [
      "jsonrpc": "2.0", "id": id,
      "error": ["code": -32602, "message": message,
                "data": ["kind": "invalid_request"]],
    ]) else { return }
    controllerTasks.removeValue(forKey: id)
    deliverCoreFrame(bytes, source: .tunnel)
  }

  /// The controller's own error message when the body carries one,
  /// else the HTTP status.
  private static func controllerErrorMessage(status: Int, data: Data) -> String {
    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let message = json["error"] as? String, !message.isEmpty {
      return message
    }
    return "HTTP \(status)"
  }

  // MARK: Controller legs

  private func startServicesLeg(id: Int, params: [String: Any]) {
    guard let url = TunnelControllerClient.servicesURL(
      proxy: params["proxy"] as? String ?? "",
      names: params["names"] as? [String] ?? [],
      timeoutMs: (params["timeout"] as? NSNumber)?.intValue ?? 10_000
    ) else {
      deliverControllerTransportError(id: id, message: "Bad services URL")
      return
    }
    let task = controllerClient.request(method: "GET", url: url, timeout: 90) { [weak self] result in
      guard let self else { return }
      DispatchQueue.main.async {
        switch result {
        case .success((200, let data)):
          guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            self.deliverControllerTransportError(id: id, message: "Bad services body")
            return
          }
          // The body {"items": [...]} IS the RPC result's own JSON.
          self.deliverControllerReply(id: id, result: json)
        case .success((let status, let data)):
          self.deliverControllerTransportError(id: id, message: Self.controllerErrorMessage(status: status, data: data))
        case .failure(let error):
          self.deliverControllerTransportError(id: id, message: error.localizedDescription)
        }
      }
    }
    controllerTasks[id] = task
  }

  private func startDelayTestLeg(id: Int, params: [String: Any]) {
    guard let name = params["proxy"] as? String else {
      deliverControllerTransportError(id: id, message: "Bad delay params")
      return
    }
    let url = params["url"] as? String
    let timeoutMs = (params["timeout"] as? NSNumber)?.intValue ?? 5_000
    guard let requestURL = TunnelControllerClient.delayURL(name: name, url: url, timeoutMs: timeoutMs) else {
      deliverControllerTransportError(id: id, message: "Bad delay URL")
      return
    }
    let task = controllerClient.request(
      method: "GET", url: requestURL,
      timeout: TunnelControllerClient.delayTimeoutInterval(timeoutMs: timeoutMs)
    ) { [weak self] result in
      guard let self else { return }
      DispatchQueue.main.async {
        switch result {
        case .success((let status, let data)):
          let value = TunnelControllerClient.delayValue(status: status, data: data)
          self.deliverControllerReply(id: id, result: [
            "name": name,
            "url": url ?? TunnelControllerClient.defaultTestURL,
            "value": value,
          ])
        case .failure(let error):
          self.deliverControllerTransportError(id: id, message: error.localizedDescription)
        }
      }
    }
    controllerTasks[id] = task
  }

  private func startDelayRunLeg(id: Int, params: [String: Any]) {
    guard let proxies = params["proxies"] as? [String], !proxies.isEmpty else {
      // No targets: answer an empty watch (sub + done) so Dart's
      // runDelays stream completes instead of hanging.
      nextSyntheticSub += 1
      let sub = nextSyntheticSub
      guard let reply = try? JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0", "id": id, "result": ["sub": sub],
      ]) else { return }
      deliverCoreFrame(reply, source: .tunnel)
      deliverControllerDelayEvent(sub: sub, event: ["type": "done"])
      return
    }
    nextSyntheticSub += 1
    let sub = nextSyntheticSub
    let url = params["url"] as? String
    let timeoutMs = (params["timeout"] as? NSNumber)?.intValue ?? 5_000
    let concurrency = (params["concurrency"] as? NSNumber)?.intValue ?? 32
    let runner = ControllerDelayRunner(
      client: controllerClient,
      proxies: proxies, url: url, timeoutMs: timeoutMs, concurrency: concurrency,
      onResult: { [weak self] name, resultURL, value in
        guard let self else { return }
        self.deliverControllerDelayEvent(sub: sub, event: [
          "type": "result", "name": name, "url": resultURL, "value": value,
        ])
      },
      onDone: { [weak self] in
        guard let self else { return }
        self.controllerDelayWatches.removeValue(forKey: id)
        self.deliverControllerDelayEvent(sub: sub, event: ["type": "done"])
      },
      isCancelled: { [weak self] in
        guard let self else { return true }
        return !self.frameRouter.hasSubscription(nativeSub: sub, source: .tunnel)
      }
    )
    controllerDelayWatches[id] = runner
    guard let reply = try? JSONSerialization.data(withJSONObject: [
      "jsonrpc": "2.0", "id": id, "result": ["sub": sub],
    ]) else { return }
    deliverCoreFrame(reply, source: .tunnel)
    runner.start()
  }

  private func deliverControllerDelayEvent(sub: Int, event: [String: Any]) {
    let frame: [String: Any] = [
      "jsonrpc": "2.0", "method": "$/event",
      "params": ["sub": sub, "data": [event]],
    ]
    guard let bytes = try? JSONSerialization.data(withJSONObject: frame) else { return }
    deliverCoreFrame(bytes, source: .tunnel)
  }

  private func startSelectLeg(id: Int, params: [String: Any]) {
    guard let group = params["group"] as? String,
          let proxy = params["proxy"] as? String,
          let groupURL = TunnelControllerClient.proxyURL(name: group) else {
      deliverControllerTransportError(id: id, message: "Bad select params")
      return
    }
    // GET before -> PUT/DELETE -> GET after; changed = after != before.
    let task = controllerClient.request(method: "GET", url: groupURL, timeout: 10) { [weak self] result in
      guard let self else { return }
      DispatchQueue.main.async {
        switch result {
        case .success((200, let data)):
          let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
          let before = dict?["now"] as? String ?? ""
          self.applySelect(id: id, group: group, proxy: proxy, before: before)
        case .success((let status, let data)):
          if (400...499).contains(status) {
            self.deliverControllerRequestError(id: id, message: Self.controllerErrorMessage(status: status, data: data))
          } else {
            self.deliverControllerTransportError(id: id, message: Self.controllerErrorMessage(status: status, data: data))
          }
        case .failure(let error):
          self.deliverControllerTransportError(id: id, message: error.localizedDescription)
        }
      }
    }
    controllerTasks[id] = task
  }

  private func applySelect(id: Int, group: String, proxy: String, before: String) {
    guard let groupURL = TunnelControllerClient.proxyURL(name: group) else {
      deliverControllerTransportError(id: id, message: "Bad select URL")
      return
    }
    let completion: (Result<(status: Int, data: Data), Error>) -> Void = { [weak self] result in
      guard let self else { return }
      DispatchQueue.main.async {
        switch result {
        case .success((204, _)):
          self.finishSelect(id: id, group: group, before: before)
        case .success((let status, let data)):
          if (400...499).contains(status) {
            self.deliverControllerRequestError(id: id, message: Self.controllerErrorMessage(status: status, data: data))
          } else {
            self.deliverControllerTransportError(id: id, message: Self.controllerErrorMessage(status: status, data: data))
          }
        case .failure(let error):
          self.deliverControllerTransportError(id: id, message: error.localizedDescription)
        }
      }
    }
    let task: URLSessionTask
    if proxy.isEmpty {
      task = controllerClient.request(method: "DELETE", url: groupURL, timeout: 10, completion: completion)
    } else {
      guard let body = try? JSONSerialization.data(withJSONObject: ["name": proxy]) else {
        deliverControllerTransportError(id: id, message: "Bad select body")
        return
      }
      task = controllerClient.request(method: "PUT", url: groupURL, body: body, timeout: 10, completion: completion)
    }
    controllerTasks[id] = task
  }

  private func finishSelect(id: Int, group: String, before: String) {
    guard let groupURL = TunnelControllerClient.proxyURL(name: group) else {
      deliverControllerTransportError(id: id, message: "Bad select URL")
      return
    }
    let task = controllerClient.request(method: "GET", url: groupURL, timeout: 10) { [weak self] result in
      guard let self else { return }
      DispatchQueue.main.async {
        switch result {
        case .success((200, let data)):
          let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
          let after = dict?["now"] as? String ?? ""
          self.deliverControllerReply(id: id, result: [
            "changed": after != before,
            "seq": self.observedStateSeq,
          ])
        case .success((let status, let data)):
          if (400...499).contains(status) {
            self.deliverControllerRequestError(id: id, message: Self.controllerErrorMessage(status: status, data: data))
          } else {
            self.deliverControllerTransportError(id: id, message: Self.controllerErrorMessage(status: status, data: data))
          }
        case .failure(let error):
          self.deliverControllerTransportError(id: id, message: error.localizedDescription)
        }
      }
    }
    controllerTasks[id] = task
  }

  private func startOutboundIpLeg(id: Int, params: [String: Any]) {
    // The core must do the dial: a mixed HTTP proxy follows policy and cannot
    // pin params.proxy. Only the core can return real chains/hits and its stamp.
    startProbeControllerLeg(id: id, method: "probe.outboundIp", params: params)
  }

  private func startRouteCheckLeg(id: Int, params: [String: Any]) {
    startProbeControllerLeg(id: id, method: "route.check", params: params)
  }

  private func startProbeControllerLeg(id: Int, method: String, params: [String: Any]) {
    let task = controllerClient.probe(method: method, params: params) { [weak self] result in
      guard let self else { return }
      DispatchQueue.main.async {
        // A source flip retires the request and clears this entry.
        guard self.controllerTasks[id] != nil else { return }
        switch result {
        case .success((200, let data)):
          guard let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            self.deliverControllerTransportError(id: id, message: "Bad probe response")
            return
          }
          self.deliverControllerReply(id: id, result: answer)
        case .success((400, let data)):
          self.deliverControllerRequestError(id: id, message: Self.controllerErrorMessage(status: 400, data: data))
        case .success((let status, let data)):
          // No DIRECT/mixed-proxy fallback: that would report a different route.
          self.deliverControllerTransportError(id: id, message: Self.controllerErrorMessage(status: status, data: data))
        case .failure(let error):
          self.deliverControllerTransportError(id: id, message: error.localizedDescription)
        }
      }
    }
    guard let task else {
      deliverControllerRequestError(id: id, message: "Bad probe params")
      return
    }
    controllerTasks[id] = task
  }

  /// Which withManager step last failed ("loadAllFromPreferences",
  /// "saveToPreferences", "loadFromPreferences", "arm
  /// saveToPreferences"). Cleared at the start of every withManager
  /// call; the failure reporting sites prepend it to the error detail
  /// so the dialog can name the step (a loadAll failure is a
  /// device-side preferences problem, not a signing problem).
  /// Set-then-complete runs in one closure, and withManager calls
  /// are serialized by the Dart start flow (init, then start), so
  /// no race.
  private var lastManagerErrorStep: String?

  /// The withManager failure detail for the Dart side: the failing
  /// step (when known) + the full start error.
  private func managerFailureDetail(for error: Error) -> String {
    if let step = lastManagerErrorStep {
      return "\(step) failed: \(Self.startErrorDetail(for: error))"
    }
    return Self.startErrorDetail(for: error)
  }

  /// The six iOS-only NETunnelProviderProtocol switches (Swift
  /// TunnelManager.applyNetworkSwitches, SettingsStore defaults).
  /// Flutter has no user toggles for these — the Swift defaults are
  /// the system defaults, so applying them changes nothing for a
  /// user who never touched them. Called when the protocol is
  /// created AND before every start (arm), so the values are
  /// re-asserted on a manager the system already saved.
  private static func applyNetworkSwitches(to proto: NETunnelProviderProtocol) {
    proto.includeAllNetworks = false
    proto.excludeLocalNetworks = true
    proto.excludeAPNs = true
    proto.excludeCellularServices = true
    proto.enforceRoutes = false
    // excludeDeviceCommunication is iOS 17.4+ only; on 17.0–17.3 it
    // stays at the system default (the app targets 17.0).
    if #available(iOS 17.4, *) {
      proto.excludeDeviceCommunication = true
    }
  }

  /// Mirror of Swift TunnelManager.armManagerForStart: re-enable the
  /// manager, re-assert the six tunnel switches, save, then reload
  /// tolerantly. The save must succeed — starting on a manager the
  /// system will reject is pointless (v0.1.12 device failure:
  /// a Swift-created Lumen config, found disabled, made
  /// startVPNTunnel throw NEVPNErrorDomain:2 configurationDisabled
  /// because Flutter never re-enabled it); a reload failure is
  /// tolerated because the in-memory manager is still usable.
  /// Runs before EVERY start, in all three withManager branches, so
  /// the manager is enabled at the moment startVPNTunnel is called
  /// no matter which path populated the cache.
  private func armManagerForStart(
    _ manager: NETunnelProviderManager,
    completion: @escaping (Result<NETunnelProviderManager, Error>) -> Void
  ) {
    // Reload preferences first so any On-Demand rules saved by OnDemandManager
    // on its separate manager instance are preserved instead of overwritten.
    manager.loadFromPreferences { preLoadError in
      if let preLoadError {
        NSLog(
          "[ConcordTunnelPlugin] pre-arm loadFromPreferences failed (tolerated): \(Self.startErrorDetail(for: preLoadError))"
        )
      }
      manager.isEnabled = true
      if let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
        proto.disconnectOnSleep = false
        Self.applyNetworkSwitches(to: proto)
      }
      manager.saveToPreferences { error in
        if let error {
          self.lastManagerErrorStep = "arm saveToPreferences"
          NSLog(
            "[ConcordTunnelPlugin] arm saveToPreferences failed: \(Self.startErrorDetail(for: error))"
          )
          completion(.failure(error))
          return
        }
        manager.loadFromPreferences { error in
          if let error {
            // Tolerant: the in-memory manager is still usable.
            NSLog(
              "[ConcordTunnelPlugin] arm loadFromPreferences failed (tolerated): \(Self.startErrorDetail(for: error))"
            )
          }
          completion(.success(manager))
        }
      }
    }
  }

  private func withManager(
    _ completion: @escaping (Result<NETunnelProviderManager, Error>) -> Void
  ) {
    lastManagerErrorStep = nil
    if let manager {
      // Arm even on the cached path: handleInit populates the cache
      // before handleStart runs, so this is the branch the start
      // call actually takes — and a cached manager can be disabled
      // (v0.1.12 device failure: NEVPNErrorDomain:2).
      armManagerForStart(manager, completion: completion)
      return
    }
    NETunnelProviderManager.loadAllFromPreferences { managers, error in
      if let error {
        self.lastManagerErrorStep = "loadAllFromPreferences"
        NSLog(
          "[ConcordTunnelPlugin] loadAllFromPreferences failed: \(Self.startErrorDetail(for: error))"
        )
        completion(.failure(error))
        return
      }
      if let existing = managers?.first(where: { manager in
        (manager.protocolConfiguration as? NETunnelProviderProtocol)?
          .providerBundleIdentifier == Self.providerBundleID
      }) {
        // The case that bit the user on v0.1.12: a found manager
        // that is disabled. Arm it before returning — never hand
        // a disabled manager to startVPNTunnel.
        self.armManagerForStart(existing) { result in
          switch result {
          case .success(let armed):
            self.manager = armed
            self.observeStatus(of: armed)
            completion(.success(armed))
          case .failure(let armError):
            completion(.failure(armError))
          }
        }
        return
      }
      let created = NETunnelProviderManager()
      created.localizedDescription = Self.serverAddress
      let proto = NETunnelProviderProtocol()
      proto.providerBundleIdentifier = Self.providerBundleID
      proto.serverAddress = Self.serverAddress
      Self.applyNetworkSwitches(to: proto)
      created.protocolConfiguration = proto
      created.isEnabled = true
      created.saveToPreferences { error in
        if let error {
          self.lastManagerErrorStep = "saveToPreferences"
          NSLog(
            "[ConcordTunnelPlugin] saveToPreferences failed: \(Self.startErrorDetail(for: error))"
          )
          completion(.failure(error))
          return
        }
        created.loadFromPreferences { error in
          if let error {
            self.lastManagerErrorStep = "loadFromPreferences"
            NSLog(
              "[ConcordTunnelPlugin] loadFromPreferences failed: \(Self.startErrorDetail(for: error))"
            )
            completion(.failure(error))
            return
          }
          // The post-save load stays (the MuYu reference does
          // save→load on every start and works; it is not the
          // suspect). Arm after it, like Swift's prepare→arm.
          self.armManagerForStart(created) { result in
            switch result {
            case .success(let armed):
              self.manager = armed
              self.observeStatus(of: armed)
              completion(.success(armed))
            case .failure(let armError):
              completion(.failure(armError))
            }
          }
        }
      }
    }
  }

  private func observeStatus(of manager: NETunnelProviderManager) {
    NotificationCenter.default.addObserver(
      forName: .NEVPNStatusDidChange,
      object: manager.connection,
      queue: .main
    ) { [weak self] _ in
      guard let self, self.manager === manager else { return }
      self.syncRpcSource()
      switch manager.connection.status {
      case .connected:
        if self.connectedAt == nil {
          self.connectedAt = Date()
        }
        // v0.1.14: the route flipped to the extension core — tell Dart
        // so it re-opens its feeds there. (Dart dedupes repeats; this
        // observer is registered per start.)
        serviceChannel.invokeMethod("status", arguments: true)
      case .disconnected, .invalid:
        self.connectedAt = nil
        // v0.1.14: the route flipped back to the in-app core.
        serviceChannel.invokeMethod("status", arguments: false)
        if self.startRequested {
          self.startRequested = false
          // A status notification has no error object and cannot tell
          // whether the extension wrote a startup record. Dart reads
          // vpn-startup.json separately and includes its stage/detail
          // in the failure log and dialog; do not contradict that record
          // or infer a crash from the connection status alone.
          NSLog(
            "[ConcordTunnelPlugin] tunnel stopped (status: \(manager.connection.status.rawValue))"
          )
          self.reportStopped(
            failure: "service",
            errorDetail: "tunnel stopped "
              + "(status \(manager.connection.status.rawValue)); "
              + "see vpn-startup.json for the extension's startup stage and error")
        }
      default:
        break
      }
    }
  }

  private func reportStopped(failure: String?, errorDetail: String? = nil) {
    var report: [String: Any] = ["revision": commandRevision]
    if let failure {
      report["failure"] = failure
    }
    if let errorDetail {
      report["errorDetail"] = errorDetail
    }
    serviceChannel.invokeMethod("stopped", arguments: report)
  }

  /// The full start error for the Dart log and the failure dialog:
  /// domain + numeric code + the NEVPNError name when it is one +
  /// the localized description. The old code returned only the
  /// failure code ("service"), so a failed save could not be told
  /// apart from a denied prompt, a stale manager, or a start throw.
  /// NEVPNError codes: 1 configurationInvalid, 2 configurationDisabled,
  /// 3 connectionFailed, 4 configurationStale,
  /// 5 configurationReadWriteFailed, 6 configurationUnknown.
  private static func startErrorDetail(for error: Error) -> String {
    let ns = error as NSError
    var name = ""
    if ns.domain == NEVPNErrorDomain,
       let code = NEVPNError.Code(rawValue: ns.code) {
      switch code {
      case .configurationInvalid: name = " (configurationInvalid)"
      case .configurationDisabled: name = " (configurationDisabled)"
      case .connectionFailed: name = " (connectionFailed)"
      case .configurationStale: name = " (configurationStale)"
      case .configurationReadWriteFailed: name = " (configurationReadWriteFailed)"
      case .configurationUnknown: name = " (configurationUnknown)"
      @unknown default: name = " (unknown NEVPNError)"
      }
    }
    return "\(ns.domain):\(ns.code)\(name) — \(ns.localizedDescription)"
  }

  private func failureCode(for error: Error) -> String {
    let ns = error as NSError
    if ns.domain == NEVPNErrorDomain, ns.code == NEVPNError.configurationInvalid.rawValue {
      return "vpn_permission"
    }
    return "service"
  }

  private func startFramePolling() {
    guard frameTimer == nil else { return }
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now(), repeating: .milliseconds(100))
    timer.setEventHandler { [weak self] in
      self?.drainFrameQueue()
    }
    timer.resume()
    frameTimer = timer
  }

  private func stopFramePolling() {
    frameTimer?.cancel()
    frameTimer = nil
  }

  private func drainFrameQueue() {
    rpcMailbox?.poll()
    // v0.1.25: keep the snapshot-backed watches live (500 ms cadence).
    snapshotPollTick += 1
    if snapshotPollTick % 5 == 0 { pollSnapshotWatches() }
    guard let container = appGroupContainer() else { return }
    let dir = container.appendingPathComponent("frames")
    guard let files = try? FileManager.default.contentsOfDirectory(
      at: dir,
      includingPropertiesForKeys: nil
    ) else { return }
    for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
      guard file.pathExtension == "frame",
            let seq = Int(file.deletingPathExtension().lastPathComponent),
            seq > lastFrameSeq,
            let data = try? Data(contentsOf: file) else { continue }
      lastFrameSeq = seq
      try? FileManager.default.removeItem(at: file)
      deliverCoreFrame(data, source: .tunnel)
    }
  }

  private func handleGetSsid(result: @escaping FlutterResult) {
    NEHotspotNetwork.fetchCurrent { network in
      DispatchQueue.main.async {
        result(network?.ssid)
      }
    }
  }

  /// 0 granted, 1 denied (or not yet decided), 2 permanently denied: the
  /// codes Dart's WifiSsid plugin answers with.
  private func wifiPermissionCode() -> Int {
    switch CLLocationManager.authorizationStatus() {
    case .authorizedWhenInUse, .authorizedAlways:
      return 0
    case .denied, .restricted:
      return 2
    case .notDetermined:
      return 1
    @unknown default:
      return 1
    }
  }

  private func handleRequestWifiPermission(result: @escaping FlutterResult) {
    switch CLLocationManager.authorizationStatus() {
    case .authorizedWhenInUse, .authorizedAlways:
      result(0)
    case .denied, .restricted:
      result(2)
    case .notDetermined:
      // Ask once; the delegate completes the call with the answer.
      wifiPermissionResult = result
      let manager = CLLocationManager()
      manager.delegate = self
      locationManager = manager
      manager.requestWhenInUseAuthorization()
    @unknown default:
      result(1)
    }
  }

  private func completeWifiPermissionRequest() {
    guard let result = wifiPermissionResult else { return }
    wifiPermissionResult = nil
    locationManager = nil
    result(wifiPermissionCode())
  }
}

extension ConcordTunnelPlugin: CLLocationManagerDelegate {
  public func locationManagerDidChangeAuthorization(
    _ manager: CLLocationManager
  ) {
    completeWifiPermissionRequest()
  }

  public func locationManager(
    _ manager: CLLocationManager,
    didChangeAuthorization status: CLAuthorizationStatus
  ) {
    completeWifiPermissionRequest()
  }
}

/// Subscription IDs belong to one Core session, not to the VPN as a whole.
/// Give Dart bridge-wide IDs, and route credit/cancel to the opening session.
/// All access is on the Runner main queue.
final class CoreFrameRouter {
  enum Source: Hashable { case app, tunnel }
  private struct Subscription {
    let source: Source
    let nativeID: Int
    let requestID: Int
    let runtime: Bool
  }
  private var requests: [Int: (source: Source, method: String, runtime: Bool)] = [:]
  private var subscriptions: [Int: Subscription] = [:]
  private var nextSubscription = 0

  func outgoing(_ data: Data, current: Source) -> (Source, Data)? {
    guard var frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let method = frame["method"] as? String else { return nil }
    if let id = frame["id"] as? Int {
      // Lifecycle/authoring and MITM CA management always run on the in-app
      // session (app-private home is the single source of truth; Dart mirrors
      // ca.crt/ca.key to the App Group via mirrorMitmCAFiles). Keeping all
      // three mitm.*Certificate methods on AppCore prevents split-brain where
      // mitm.certificate / mitm.generateCertificate hit TunnelCore (App Group)
      // while mitm.issueCertificate hits AppCore (app-private), causing a
      // trusted CA to report "not installed".
      let params = frame["params"] as? [String: Any] ?? [:]
      let local: Set<String> = [
        "core.hello", "core.init", "core.capabilities",
        "config.read", "config.validate", "config.decrypt",
        "profile.inspect", "profile.outbounds", "profile.build",
        "validate.proxies", "validate.filters", "convert.subscription",
        "convert.encodeLinks", "convert.decodeLinks",
        "mitm.certificate", "mitm.generateCertificate", "mitm.issueCertificate",
      ]
      let runtime = !(local.contains(method) || (method == "engine.state" && params["credit"] == nil))
      let source: Source = runtime ? current : .app
      requests[id] = (source, method, runtime)
      return (source, data)
    }
    var params = frame["params"] as? [String: Any] ?? [:]
    if method == "$/credit", let id = params["sub"] as? Int {
      guard let sub = subscriptions[id] else { return nil }
      params["sub"] = sub.nativeID
      frame["params"] = params
      guard let encoded = try? JSONSerialization.data(withJSONObject: frame) else { return nil }
      return (sub.source, encoded)
    }
    if method == "$/cancel", let id = params["id"] as? Int {
      let request = requests.removeValue(forKey: id)
      let sub = subscriptions.first { $0.value.requestID == id }
      if let sub { subscriptions.removeValue(forKey: sub.key) }
      guard let source = request?.source ?? sub?.value.source else { return nil }
      return (source, data)
    }
    return (current, data)
  }

  func incoming(_ data: Data, source: Source, current: Source,
                residentBytes: () -> UInt64? = { nil }) -> Data? {
    guard var frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    if frame["method"] as? String == "$/event" {
      guard source == current,
            var params = frame["params"] as? [String: Any],
            let nativeID = params["sub"] as? Int,
            let sub = subscriptions.first(where: {
              $0.value.source == source && $0.value.nativeID == nativeID
            }) else { return nil }
      params["sub"] = sub.key
      frame["params"] = params
    } else {
      guard let id = frame["id"] as? Int,
            let request = requests[id], request.source == source else { return nil }
      requests.removeValue(forKey: id)
      if var result = frame["result"] as? [String: Any] {
        if let nativeID = result["sub"] as? Int {
          // A restarted Core numbers subscriptions from one again. Never let
          // an older watch steal events or send credit into that reused ID.
          subscriptions = subscriptions.filter {
            $0.value.source != source || $0.value.nativeID != nativeID
          }
          nextSubscription += 1
          subscriptions[nextSubscription] = Subscription(
            source: source, nativeID: nativeID, requestID: id, runtime: request.runtime)
          result["sub"] = nextSubscription
        }
        if request.method == "core.stats" {
          // Source is the session that answered this request, not the current
          // VPN state (which may have changed while the reply was in flight).
          result["hostProcess"] = source == .app ? "app" : "tunnel"
          if let rss = residentBytes() { result["rss"] = rss }
        }
        frame["result"] = result
      }
    }
    return try? JSONSerialization.data(withJSONObject: frame)
  }

  /// Returns explicit errors for unanswered requests; opened watches have
  /// already received their response and are cancelled by Dart on status flip.
  func retireAppRuntime() -> [Data] { retire(.app, runtimeOnly: true) }

  func retire(_ source: Source, runtimeOnly: Bool = false) -> [Data] {
    let oldRequests = requests.filter { $0.value.source == source && (!runtimeOnly || $0.value.runtime) }
    requests = requests.filter { $0.value.source != source || (runtimeOnly && !$0.value.runtime) }
    subscriptions = subscriptions.filter { $0.value.source != source || (runtimeOnly && !$0.value.runtime) }
    return oldRequests.keys.compactMap { id in
      try? JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0", "id": id,
        "error": ["code": -32001, "message": "Core session changed",
                  "data": ["kind": "transport_error"]],
      ])
    }
  }

  /// True when a subscription with this native id is still live for the
  /// source (used by the v0.1.25 snapshot poller to drop watches Dart
  /// already cancelled).
  func hasSubscription(nativeSub: Int, source: Source) -> Bool {
    subscriptions.contains {
      $0.value.source == source && $0.value.nativeID == nativeSub
    }
  }

  func reset() {
    requests.removeAll()
    subscriptions.removeAll()
    // Do not reuse Dart-visible IDs while late frames may still be queued.
  }
}

/// Read bytes from the process answering the RPC, never from diagnostics' rounded MB.
func currentResidentMemoryBytes() -> UInt64? {
  var info = task_basic_info()
  var count = mach_msg_type_number_t(MemoryLayout<task_basic_info>.size / MemoryLayout<integer_t>.size)
  let status = withUnsafeMutablePointer(to: &info) {
    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
      task_info(mach_task_self_, task_flavor_t(TASK_BASIC_INFO), $0, &count)
    }
  }
  return status == KERN_SUCCESS ? UInt64(info.resident_size) : nil
}

/// Main-queue-owned bridge backpressure. ONE outstanding system IPC request
/// (v0.1.24: concurrent provider messages all answer nil — see drain), with
/// the control lane deciding order so a slow probe cannot starve watches of
/// credit. System IPC has no cancellation API; an expired call's eventual
/// reply is ignored.
final class CoreProviderMessageQueue {
  enum Failure: LocalizedError {
    case full, expired, noReply, sessionChanged
    var errorDescription: String? {
      switch self {
      case .full: return "Tunnel IPC queue is full"
      case .expired: return "Tunnel IPC deadline expired"
      case .noReply: return "Tunnel IPC request returned no response"
      case .sessionChanged: return "Tunnel IPC session changed"
      }
    }
  }
  typealias Completion = (Result<Data?, Error>) -> Void
  typealias Transport = (Data, @escaping (Data?) -> Void) throws -> Void
  typealias Scheduler = (TimeInterval, @escaping () -> Void) -> Void
  private struct Message {
    let id: UUID
    let data: Data
    let method: String
    let control: Bool
    let generation: Int
    let completion: Completion
  }
  private let transport: Transport
  private let schedule: Scheduler
  private let diagnostics: (([String: Any]) -> Void)?
  private let capacity: Int
  private var waiting: [Message] = []
  private var active: [UUID: Message] = [:]
  private var generation = 0
  private var counters: [String: [String: Int]] = [:]
  private var diagnosticsScheduled = false

  init(capacity: Int = 128, transport: @escaping Transport,
       schedule: @escaping Scheduler = { delay, work in
         DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
       }, diagnostics: (([String: Any]) -> Void)? = nil) {
    self.capacity = capacity
    self.transport = transport
    self.schedule = schedule
    self.diagnostics = diagnostics
  }

  var pendingCount: Int { waiting.count + active.count }
  var activeCount: Int { active.count }

  func enqueue(_ data: Data, timeout: TimeInterval? = nil,
               completion: @escaping Completion) {
    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    let rawMethod = object?["method"] as? String ?? "unknown"
    // Record protocol method names only, never params, URLs, IDs or frame bodies.
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.$/_")
    let method = rawMethod.count <= 64 && rawMethod.unicodeScalars.allSatisfy({ allowed.contains($0) })
      ? rawMethod : "unknown"
    let control = object?["id"] == nil && (method == "$/credit" || method == "$/cancel")
    let message = Message(id: UUID(), data: data, method: method,
      control: control, generation: generation, completion: completion)
    if method == "$/cancel",
       let params = object?["params"] as? [String: Any], let requestID = params["id"] as? Int,
       let index = waiting.firstIndex(where: {
         let request = (try? JSONSerialization.jsonObject(with: $0.data)) as? [String: Any]
         return request?["id"] as? Int == requestID
       }) {
      // A control lane may overtake a queued request. Remove that request
      // locally, or the Core would ignore the cancel and open a leaked watch.
      let cancelled = waiting.remove(at: index)
      count("cancelled", cancelled)
      cancelled.completion(.failure(Failure.sessionChanged))
      completion(.success(nil))
      return
    }
    guard pendingCount < capacity else {
      count("dropped", message)
      completion(.failure(Failure.full))
      return
    }
    waiting.append(message)
    count("enqueued", message)
    let deadlineID = message.id
    schedule(timeout ?? Self.timeoutForMethod(method)) { [weak self] in
      self?.expire(deadlineID)
    }
    drain()
  }

  func invalidate() {
    generation += 1
    let abandoned = waiting + Array(active.values)
    waiting.removeAll()
    active.removeAll()
    for message in abandoned {
      count("dropped", message)
      message.completion(.failure(Failure.sessionChanged))
    }
  }

  private func drain() {
    // v0.1.24: ONE outstanding system IPC request, total. The provider-message
    // channel answers nil to every request when several are in flight at once:
    // on 0.1.23 (16 concurrent) all 14+ tunnel requests failed within a second
    // with "Tunnel IPC request returned no response" and the extension never saw
    // any of them (no core.stats reached forwardAppRequest, lastRpcReplyAt never
    // moved past boot), while 0.1.22's direct sends and the Swift TunnelManager's
    // single-shot FIFO ("One active system IPC request") both work. Control
    // ($/credit, $/cancel) still goes first when the slot frees, so a slow probe
    // delays credit but never starves it behind a queue of unaries. Each send
    // follows a reply arrival (received hops through the main queue), so sends
    // are always separated by a runloop turn.
    guard active.isEmpty else { return }
    for lane in [true, false] {
      guard let index = waiting.firstIndex(where: { $0.control == lane }) else { continue }
      let message = waiting.remove(at: index)
      active[message.id] = message
      count("sent", message)
      do {
        try transport(message.data) { [weak self] reply in
          DispatchQueue.main.async { self?.received(reply, message: message) }
        }
      } catch {
        finish(message, outcome: .failure(error), counter: "error")
      }
      return
    }
  }

  private func received(_ reply: Data?, message: Message) {
    guard message.generation == generation,
          active[message.id] != nil else {
      count("late", message)
      return
    }
    if reply == nil { count("nil", message) }
    if let reply,
       let object = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any],
       let error = object["error"] as? [String: Any], let code = error["code"] as? Int {
      count("rpcError", message)
      // Numeric protocol code only; the error message may contain a URL.
      if counters["tunnel/\(message.method)"]?["lastErrorCode"] != code {
        counters["tunnel/\(message.method)", default: [:]]["lastErrorCode"] = code
      }
    }
    if reply == nil && !message.control {
      finish(message, outcome: .failure(Failure.noReply), counter: "error")
    } else {
      finish(message, outcome: .success(reply), counter: "replied")
    }
  }

  private func finish(_ message: Message, outcome: Result<Data?, Error>, counter: String) {
    guard active[message.id] != nil else { return }
    active.removeValue(forKey: message.id)
    count(counter, message)
    message.completion(outcome)
    drain()
  }

  private func expire(_ id: UUID) {
    if let message = active.values.first(where: { $0.id == id }) {
      finish(message, outcome: .failure(Failure.expired), counter: "timeout")
    } else if let index = waiting.firstIndex(where: { $0.id == id }) {
      let message = waiting.remove(at: index)
      count("timeout", message)
      message.completion(.failure(Failure.expired))
      drain()
    }
  }

  private static func timeoutForMethod(_ method: String) -> TimeInterval {
    if method == "$/credit" || method == "$/cancel" { return 5 }
    if method.hasPrefix("delay.") || method.hasPrefix("probe.") { return 35 }
    if ["config.", "profile.", "provider.", "geo.", "ruleSet.", "convert."].contains(where: { method.hasPrefix($0) }) { return 65 }
    return 20
  }

  private func count(_ event: String, _ message: Message) {
    let proposedKey = "tunnel/\(message.method)"
    let key = counters[proposedKey] != nil || counters.count < 127
      ? proposedKey : "tunnel/other"
    counters[key, default: [:]][event, default: 0] += 1
    guard diagnostics != nil, !diagnosticsScheduled else { return }
    diagnosticsScheduled = true
    schedule(1) { [weak self] in
      guard let self else { return }
      self.diagnosticsScheduled = false
      self.diagnostics?([
        "updatedAt": Int(Date().timeIntervalSince1970 * 1000),
        "generation": self.generation, "active": self.active.count,
        "queued": self.waiting.count, "queueDepth": self.pendingCount,
        "methods": self.counters,
      ])
    }
  }
}

// MARK: - Controller leg (v0.1.26): HTTP client + delay runner + IP prober

/// Errors the controller client itself can raise (as opposed to HTTP
/// statuses, which arrive as values).
enum TunnelControllerError: Error {
  case noResponse
}

/// Minimal HTTP client for the extension Core's external controller
/// (v0.1.26): a mihomo-compatible REST API at http://127.0.0.1:9090
/// with Bearer auth. Route table: crates/controller/src/routes.rs;
/// Swift reference client: TunnelController.swift in the Swift app.
///
/// The session is ephemeral with `connectionProxyDictionary = [:]`,
/// so loopback calls never go through the system proxy. The session
/// and the session provider are injectable so tests can stub the
/// controller with a URLProtocol.
final class TunnelControllerClient {
  static let baseURL = URL(string: "http://127.0.0.1:9090")!
  static let defaultMixedPort = 7890
  /// The core's default test URL (crates/config/src/profile.rs:34).
  static let defaultTestURL = "https://www.gstatic.com/generate_204"
  /// The core's probe User-Agent (crates/engine/src/probe/mod.rs:33).
  static let browserUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

  private let session: URLSession
  private let sessionProvider: (URLSessionConfiguration) -> URLSession
  private let secret: () -> String?

  init(
    session: URLSession? = nil,
    sessionProvider: ((URLSessionConfiguration) -> URLSession)? = nil,
    secret: @escaping () -> String?
  ) {
    self.sessionProvider = sessionProvider ?? { URLSession(configuration: $0) }
    if let session {
      self.session = session
    } else {
      let config = URLSessionConfiguration.ephemeral
      config.connectionProxyDictionary = [:]
      self.session = self.sessionProvider(config)
    }
    self.secret = secret
  }

  /// One controller call. The completion runs on an arbitrary queue.
  /// A missing secret still sends the request without auth (the
  /// controller answers 401, which the caller reports as a transport
  /// failure) — never invent a secret.
  func request(
    method: String,
    url: URL,
    body: Data? = nil,
    timeout: TimeInterval,
    completion: @escaping (Result<(status: Int, data: Data), Error>) -> Void
  ) -> URLSessionTask {
    var urlRequest = URLRequest(url: url)
    urlRequest.httpMethod = method
    urlRequest.timeoutInterval = timeout
    if let secret = secret() {
      urlRequest.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
    }
    if let body {
      urlRequest.httpBody = body
      urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let task = session.dataTask(with: urlRequest) { data, response, error in
      if let error {
        completion(.failure(error))
        return
      }
      guard let http = response as? HTTPURLResponse, let data else {
        completion(.failure(TunnelControllerError.noResponse))
        return
      }
      completion(.success((http.statusCode, data)))
    }
    task.resume()
    return task
  }

  /// Transport the RPC DTO verbatim to the core. In particular a node name
  /// is never interpreted as "use the mixed proxy" in the Runner process.
  func probe(
    method: String,
    params: [String: Any],
    completion: @escaping (Result<(status: Int, data: Data), Error>) -> Void
  ) -> URLSessionTask? {
    let path: String
    switch method {
    case "probe.outboundIp": path = "probe/outbound-ip"
    case "route.check": path = "route/check"
    default: return nil
    }
    guard let body = try? JSONSerialization.data(withJSONObject: params) else { return nil }
    let timeoutMs = (params["timeout"] as? NSNumber)?.intValue ?? 6_000
    return request(
      method: "POST", url: Self.baseURL.appendingPathComponent(path), body: body,
      timeout: TimeInterval(min(max(timeoutMs, 0), 30_000)) / 1000 + 5,
      completion: completion
    )
  }

  /// Legacy mixed-proxy helpers retained for existing regression fixtures;
  /// production probe.outboundIp uses probe(method:params:completion:) above.
  /// The tunnel core's live mixed-port, from GET /configs. Nil when
  /// the controller does not answer.
  func fetchMixedPort(completion: @escaping (Int?) -> Void) -> URLSessionTask {
    request(method: "GET", url: Self.baseURL.appendingPathComponent("configs"), timeout: 5) { result in
      switch result {
      case .success((200, let data)):
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        completion((json?["mixed-port"] as? NSNumber)?.intValue)
      default:
        completion(nil)
      }
    }
  }

  /// The session an outbound-IP fetch uses: direct when the probe is
  /// pinned to DIRECT, otherwise the tunnel core's mixed proxy on
  /// localhost:<port>.
  func fetchSession(proxy: String, mixedPort: Int) -> URLSession {
    if proxy == "DIRECT" { return session }
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [
      "HTTPEnable": true,
      "HTTPProxy": "127.0.0.1",
      "HTTPPort": mixedPort,
      "HTTPSEnable": true,
      "HTTPSProxy": "127.0.0.1",
      "HTTPSPort": mixedPort,
    ]
    return sessionProvider(config)
  }

  // MARK: URL builders (pure; covered by RunnerTests)

  /// One path segment's allowed characters: the path set, minus
  /// "/" so a name containing one stays a single segment.
  /// appendingPathComponent treats "/" as a separator and does NOT
  /// encode it, so a proxy/group name with "/" would silently become
  /// a second path level and misroute (testControllerProxyURLKeepsNameAsOneSegment caught exactly that).
  /// (There is no urlPathComponentAllowed on CharacterSet — the
  /// component set is urlPathAllowed minus "/".)
  private static let pathComponentAllowed = CharacterSet.urlPathAllowed
    .subtracting(CharacterSet(charactersIn: "/"))

  static func delayURL(name: String, url: String?, timeoutMs: Int) -> URL? {
    guard let encoded = name.addingPercentEncoding(withAllowedCharacters: Self.pathComponentAllowed) else { return nil }
    var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
    components?.percentEncodedPath = "/proxies/\(encoded)/delay"
    var items: [URLQueryItem] = []
    if let url { items.append(URLQueryItem(name: "url", value: url)) }
    items.append(URLQueryItem(name: "timeout", value: String(timeoutMs)))
    components?.queryItems = items
    return components?.url
  }

  static func servicesURL(proxy: String, names: [String], timeoutMs: Int) -> URL? {
    var components = URLComponents(
      url: baseURL.appendingPathComponent("services"),
      resolvingAgainstBaseURL: false)
    components?.queryItems = [
      URLQueryItem(name: "proxy", value: proxy),
      URLQueryItem(name: "names", value: names.joined(separator: ",")),
      URLQueryItem(name: "timeout", value: String(timeoutMs)),
    ]
    return components?.url
  }

  static func proxyURL(name: String) -> URL? {
    guard let encoded = name.addingPercentEncoding(withAllowedCharacters: Self.pathComponentAllowed) else { return nil }
    var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
    components?.percentEncodedPath = "/proxies/\(encoded)"
    return components?.url
  }

  // MARK: Response translators (pure; covered by RunnerTests)

  /// Translates one controller delay answer into the DelayResult
  /// value Dart expects: 200 {"delay": N} -> N, 504 -> -1 (timeout),
  /// anything else -> -2 (failure). Matches the controller's delay()
  /// in crates/controller/src/routes.rs.
  static func delayValue(status: Int, data: Data?) -> Int {
    guard status == 200, let data,
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let delay = (json["delay"] as? NSNumber)?.intValue else {
      return status == 504 ? -1 : -2
    }
    return delay
  }

  /// Swift's delay session formula (TunnelController.swift): the
  /// test timeout plus a 10 s margin, capped at 25 s — inside Dart's
  /// 30 s delayTestGuardDuration.
  static func delayTimeoutInterval(timeoutMs: Int) -> TimeInterval {
    min(TimeInterval(timeoutMs) / 1000 + 10, 25)
  }

  /// The core's mentions_ip (crates/engine/src/probe/outbound_ip.rs):
  /// split the body on anything but '.', ':' or ASCII-alphanumeric,
  /// parse each token as an IP, accept when one is public. A
  /// rate-limit or captcha page can still answer 200, and Dart cannot
  /// fall back once the race is decided, so a body without a public
  /// address must not win it.
  static func mentionsPublicIP(_ body: String) -> Bool {
    let allowed = CharacterSet(charactersIn: ".:").union(.alphanumerics)
    for token in body.components(separatedBy: allowed.inverted) {
      guard !token.isEmpty else { continue }
      if isPublicIPToken(token) { return true }
    }
    return false
  }

  /// One token is a public IP: an IPv4 address outside the
  /// non-public ranges, or an IPv6 literal outside the well-known
  /// non-public prefixes. The IPv6 test is a conservative prefix
  /// check, not a full parser — echo services answer IPv4 in
  /// practice, and Dart parses the body itself afterwards.
  static func isPublicIPToken(_ token: String) -> Bool {
    if let ipv4 = parseIPv4(token) { return isPublicIPv4(ipv4) }
    guard token.contains(":"),
          token.allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." }) else { return false }
    let lower = token.lowercased()
    // Unspecified, loopback, multicast, link-local, unique-local.
    if lower == "::1" || lower == "::" { return false }
    if lower.hasPrefix("ff") { return false }
    if lower.hasPrefix("fe8") || lower.hasPrefix("fe9")
        || lower.hasPrefix("fea") || lower.hasPrefix("feb") { return false }
    if lower.hasPrefix("fc") || lower.hasPrefix("fd") { return false }
    return true
  }

  /// Strict IPv4 parse (Rust's IpAddr parser rejects leading zeros;
  /// so does this — "01.2.3.4" is not an address).
  static func parseIPv4(_ token: String) -> (UInt8, UInt8, UInt8, UInt8)? {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return nil }
    var bytes: [UInt8] = []
    for part in parts {
      guard part.count >= 1, part.count <= 3,
            part.allSatisfy({ $0.isNumber }),
            !(part.count > 1 && part.first == "0"),
            let value = UInt8(part) else { return nil }
      bytes.append(value)
    }
    return (bytes[0], bytes[1], bytes[2], bytes[3])
  }

  /// Global unicast the way Go defines it, minus private, ULA and
  /// the RFC 6598 space (crates/engine/src/probe/outbound_ip.rs).
  static func isPublicIPv4(_ addr: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
    let (a, b, _, _) = addr
    if a == 0 { return false } // unspecified
    if a == 10 { return false } // private 10/8
    if a == 127 { return false } // loopback
    if a == 169 && b == 254 { return false } // link-local
    if a == 172 && (16...31).contains(Int(b)) { return false } // private 172.16/12
    if a == 192 && b == 168 { return false } // private 192.168/16
    if a == 100 && (64...127).contains(Int(b)) { return false } // CGNAT 100.64/10
    if a >= 224 { return false } // multicast + broadcast + reserved
    return true
  }
}

/// Runs one delay.run watch over the controller (v0.1.26): one
/// GET /proxies/{name}/delay per proxy, up to `concurrency` at a
/// time, emitting a result per answer and a done when the last one
/// lands. All state lives on a private serial queue; onResult/onDone
/// are invoked on the main queue, like the snapshot bypass. cancel()
/// stops the in-flight tasks promptly on $/cancel; a result for a
/// cancelled watch is never emitted (isCancelled is consulted on the
/// main queue right before each emission).
final class ControllerDelayRunner {
  private let client: TunnelControllerClient
  private let proxies: [String]
  private let url: String?
  private let timeoutMs: Int
  private let concurrency: Int
  private let onResult: (String, String, Int) -> Void
  private let onDone: () -> Void
  private let isCancelled: () -> Bool

  private let queue = DispatchQueue(label: "controller-delay-runner")
  private var nextIndex = 0
  private var outstanding = 0
  private var tasks: [URLSessionTask] = []
  private var finished = false
  private var cancelled = false

  init(
    client: TunnelControllerClient,
    proxies: [String],
    url: String?,
    timeoutMs: Int,
    concurrency: Int,
    onResult: @escaping (String, String, Int) -> Void,
    onDone: @escaping () -> Void,
    isCancelled: @escaping () -> Bool
  ) {
    self.client = client
    self.proxies = proxies
    self.url = url
    self.timeoutMs = timeoutMs
    self.concurrency = concurrency
    self.onResult = onResult
    self.onDone = onDone
    self.isCancelled = isCancelled
  }

  func start() {
    queue.async { [weak self] in self?.pump() }
  }

  func cancel() {
    queue.async { [weak self] in
      guard let self, !self.finished else { return }
      self.cancelled = true
      self.tasks.forEach { $0.cancel() }
    }
  }

  /// Starts tasks until the fan-out is full. Called on `queue`.
  private func pump() {
    guard !finished, !cancelled else { return }
    while outstanding < concurrency && nextIndex < proxies.count {
      let name = proxies[nextIndex]
      nextIndex += 1
      outstanding += 1
      startOne(name: name)
    }
    if !finished, outstanding == 0, nextIndex >= proxies.count {
      finished = true
      DispatchQueue.main.async { [weak self] in self?.onDone() }
    }
  }

  private func startOne(name: String) {
    guard let requestURL = TunnelControllerClient.delayURL(name: name, url: url, timeoutMs: timeoutMs) else {
      finishOne(name: name, resultURL: url ?? TunnelControllerClient.defaultTestURL, value: -2)
      return
    }
    let task = client.request(
      method: "GET", url: requestURL,
      timeout: TunnelControllerClient.delayTimeoutInterval(timeoutMs: timeoutMs)
    ) { [weak self] result in
      guard let self else { return }
      let value: Int
      switch result {
      case .success((let status, let data)):
        value = TunnelControllerClient.delayValue(status: status, data: data)
      case .failure:
        value = -2
      }
      self.queue.async {
        self.finishOne(name: name, resultURL: self.url ?? TunnelControllerClient.defaultTestURL, value: value)
      }
    }
    tasks.append(task)
  }

  /// One proxy settled: emit its result (unless cancelled) and pump
  /// the next one. Called on `queue`.
  private func finishOne(name: String, resultURL: String, value: Int) {
    outstanding -= 1
    tasks.removeAll { $0.state == .completed || $0.state == .canceling }
    guard !finished else { return }
    if !cancelled {
      DispatchQueue.main.async { [weak self] in
        guard let self, !self.isCancelled() else { return }
        self.onResult(name, resultURL, value)
      }
    }
    pump()
  }
}

/// Why an outbound-IP race ended with no answer: the probe timeout
/// fired, or every source failed. A real Error so it can be the
/// Failure of the prober's Result (a plain String cannot — `Result`
/// requires `Failure: Error`, and the compiler rejects `String`).
enum OutboundIpFailure: String, Error {
  case timeout
  case failed
}

/// Fetches Dart's echo URLs through the tunnel core's mixed proxy and
/// returns the first HTTP 200 whose body mentions a public IP
/// (v0.1.26). Mirrors the core's outbound_ip race
/// (crates/engine/src/probe/outbound_ip.rs): sources start 800 ms
/// apart — a fast failure also pulls the next source forward, as the
/// core does — the first usable answer wins and cancels the losers,
/// and the whole race ends at the probe timeout ('timeout') or when
/// every source has failed ('failed'). All state lives on a private
/// serial queue; the completion runs on that queue and the plugin
/// hops to main.
final class OutboundIpProber {
  private let client: TunnelControllerClient
  private let proxy: String
  private let urls: [String]
  private let timeoutMs: Int
  private let mixedPort: Int
  private let stamp: (epoch: Int, version: Int)
  private let completion: (Result<[String: Any], OutboundIpFailure>) -> Void
  /// One session for the whole race: direct for a DIRECT probe,
  /// otherwise the tunnel core's mixed proxy (created once here, not
  /// once per source).
  private let fetchSession: URLSession

  private let queue = DispatchQueue(label: "outbound-ip-prober")
  private var nextIndex = 0
  private var remaining: Int
  private var tasks: [URLSessionTask] = []
  private var settled = false

  init(
    client: TunnelControllerClient,
    proxy: String,
    urls: [String],
    timeoutMs: Int,
    mixedPort: Int,
    stamp: (epoch: Int, version: Int),
    completion: @escaping (Result<[String: Any], OutboundIpFailure>) -> Void
  ) {
    self.client = client
    self.proxy = proxy
    self.urls = urls
    self.timeoutMs = timeoutMs
    self.mixedPort = mixedPort
    self.stamp = stamp
    self.completion = completion
    self.remaining = urls.count
    self.fetchSession = client.fetchSession(proxy: proxy, mixedPort: mixedPort)
  }

  func start() {
    queue.async { [weak self] in self?.startNext() }
    queue.asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) { [weak self] in
      self?.settleFailure(kind: .timeout)
    }
  }

  func cancel() {
    queue.async { [weak self] in
      guard let self, !self.settled else { return }
      self.settled = true
      self.tasks.forEach { $0.cancel() }
    }
  }

  /// Starts the next unstarted source, if any, and schedules the
  /// following stagger tick. Called on `queue`.
  private func startNext() {
    guard !settled, nextIndex < urls.count else { return }
    let urlString = urls[nextIndex]
    nextIndex += 1
    startOne(urlString: urlString)
    if nextIndex < urls.count {
      queue.asyncAfter(deadline: .now() + .milliseconds(800)) { [weak self] in
        self?.startNext()
      }
    }
  }

  private func startOne(urlString: String) {
    guard let url = URL(string: urlString) else {
      finishOne()
      return
    }
    var request = URLRequest(url: url)
    request.timeoutInterval = TimeInterval(timeoutMs) / 1000
    request.setValue(TunnelControllerClient.browserUserAgent, forHTTPHeaderField: "User-Agent")
    let startedAt = Date()
    let task = fetchSession.dataTask(with: request) { [weak self] data, response, error in
      guard let self else { return }
      self.queue.async {
        self.handleOne(urlString: urlString, startedAt: startedAt, data: data, response: response, error: error)
      }
    }
    tasks.append(task)
    task.resume()
  }

  private func handleOne(urlString: String, startedAt: Date, data: Data?, response: URLResponse?, error: Error?) {
    guard !settled else { return }
    defer { finishOne() }
    guard error == nil,
          let http = response as? HTTPURLResponse, http.statusCode == 200,
          let data, !data.isEmpty else {
      // A fast failure pulls the next source forward, like the core.
      startNext()
      return
    }
    let body = String(data: data.prefix(4096), encoding: .utf8) ?? ""
    guard TunnelControllerClient.mentionsPublicIP(body) else {
      startNext()
      return
    }
    let delayMs = Int(Date().timeIntervalSince(startedAt) * 1000)
    settled = true
    tasks.forEach { $0.cancel() }
    completion(.success([
      "url": urlString, "body": body, "delay": delayMs, "chains": [proxy],
      "epoch": stamp.epoch, "version": stamp.version,
      "hits": [], "nodeHits": [],
    ]))
  }

  private func finishOne() {
    remaining -= 1
    if remaining <= 0 && !settled {
      settleFailure(kind: .failed)
    }
  }

  private func settleFailure(kind: OutboundIpFailure) {
    guard !settled else { return }
    settled = true
    tasks.forEach { $0.cancel() }
    completion(.failure(kind))
  }
}
