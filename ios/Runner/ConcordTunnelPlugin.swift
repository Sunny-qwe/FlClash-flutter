import Flutter
import Foundation
import CoreLocation
import NetworkExtension
import Security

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
  private static let providerBundleID = "com.lumen.ios.PacketTunnel"
  private static let serverAddress = "Lumen"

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
  private var appCoreSession: UInt64 = 0
  private var appCoreStarted = false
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
    providerMessages.invalidate()
    clearSyntheticWatches()
    for frame in frameRouter.retire(.tunnel) {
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
    guard SecTrustCreateWithCertificates(certificate, policy, &trust)
            == errSecSuccess,
          let trust
    else { return false }
    var error: CFError?
    return SecTrustEvaluateWithError(trust, &error)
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
    providerMessages.invalidate()
    frameRouter.reset()
    clearSyntheticWatches()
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
    // An explicit stop must win over On-Demand: suspend the installed
    // rules first, or iOS restarts the tunnel on the next network
    // change (Swift v0.2.31 "VPN 关不了"). The Dart side re-arms them
    // on the next manual start (`CoreIos.startListener`).
    OnDemandManager.suspendRules()
    manager.connection.stopVPNTunnel()
    result(true)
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
      providerMessages.enqueue(payload) { [weak self] outcome in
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
    if method == "core.stats" {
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
  }
  private var requests: [Int: (source: Source, method: String)] = [:]
  private var subscriptions: [Int: Subscription] = [:]
  private var nextSubscription = 0

  func outgoing(_ data: Data, current: Source) -> (Source, Data)? {
    guard var frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let method = frame["method"] as? String else { return nil }
    if let id = frame["id"] as? Int {
      requests[id] = (current, method)
      return (current, data)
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
            source: source, nativeID: nativeID, requestID: id)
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
  func retire(_ source: Source) -> [Data] {
    let oldRequests = requests.filter { $0.value.source == source }
    requests = requests.filter { $0.value.source != source }
    subscriptions = subscriptions.filter { $0.value.source != source }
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
