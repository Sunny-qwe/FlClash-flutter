import Flutter
import Foundation
import CoreLocation
import NetworkExtension

/// Bridges Dart's `Service` (lib/plugins/service.dart) to iOS.
///
/// Channels mirror Android's ServicePlugin:
/// - `com.follow.clash/service`: init / session / shutdown / getRunTime /
///   syncState / start / stop. `start`/`stop` drive NEVPNManager; the Core
///   itself runs in the PacketTunnel extension.
/// - `com.follow.clash/core`: `send` carries one JSON-RPC frame to the
///   extension via `sendProviderMessage` and returns the reply bytes.
/// - `com.follow.clash/wifi_ssid`: `getSsid` reads the current Wi-Fi name
///   with NEHotspotNetwork; `checkPermission`/`requestPermission` answer
///   the location permission the SSID read needs.
///
/// Pushed Core frames travel the other way through an App Group queue:
/// the extension appends server-pushed frames (JSON-RPC notifications only;
/// request replies come back through `sendProviderMessage`) to
/// `<group>/frames/<seq>.frame`, and this plugin polls the directory and
/// forwards each file as an `event` call on the service channel.
public final class ConcordTunnelPlugin: NSObject, FlutterPlugin {
  private static let serviceChannelName = "com.follow.clash/service"
  private static let coreChannelName = "com.follow.clash/core"
  private static let wifiSsidChannelName = "com.follow.clash/wifi_ssid"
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
    let instance = ConcordTunnelPlugin(serviceChannel: service)
    registrar.addMethodCallDelegate(instance, channel: service)
    registrar.addMethodCallDelegate(instance, channel: core)
    registrar.addMethodCallDelegate(instance, channel: wifiSsid)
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
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func appGroupContainer() -> URL? {
    FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: Self.appGroupID
    )
  }

  private func handleInit(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard (call.arguments as? String) != "ffi" else {
      result("iOS supports method frames only")
      return
    }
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
        result(error.localizedDescription)
      }
    }
  }

  private func handleShutdown(result: @escaping FlutterResult) {
    stopFramePolling()
    if let manager, manager.connection.status == .connected ||
      manager.connection.status == .connecting {
      manager.connection.stopVPNTunnel()
    }
    connectedAt = nil
    result(true)
  }

  private func handleSyncState(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard let container = appGroupContainer(),
          let json = call.arguments as? String else {
      result("App Group container unavailable")
      return
    }
    do {
      try json.write(
        to: container.appendingPathComponent("shared-state.json"),
        atomically: true,
        encoding: .utf8
      )
      result("")
    } catch {
      result(error.localizedDescription)
    }
  }

  private func handleStart(result: @escaping FlutterResult) {
    withManager { managerResult in
      switch managerResult {
      case .success(let manager):
        do {
          let startupID = UUID().uuidString
          try manager.connection.startVPNTunnel(options: [
            "startupID": startupID as NSString,
          ])
          result(true)
        } catch {
          self.reportStopped(failure: self.failureCode(for: error))
          result(false)
        }
      case .failure:
        self.reportStopped(failure: "service")
        result(false)
      }
    }
  }

  private func handleStop(result: @escaping FlutterResult) {
    guard let manager else {
      result(true)
      return
    }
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
    guard let session = manager?.connection as? NETunnelProviderSession else {
      result(
        FlutterError(
          code: "not_connected",
          message: "Tunnel session is not up",
          details: nil
        )
      )
      return
    }
    do {
      try session.sendProviderMessage(data.data) { [weak self] reply in
        guard let self, let reply else { return }
        self.serviceChannel.invokeMethod(
          "event",
          arguments: FlutterStandardTypedData(bytes: reply)
        )
      }
    } catch {
      result(
        FlutterError(
          code: "send_failed",
          message: error.localizedDescription,
          details: nil
        )
      )
      return
    }
    result(nil)
  }

  private func withManager(
    _ completion: @escaping (Result<NETunnelProviderManager, Error>) -> Void
  ) {
    if let manager {
      completion(.success(manager))
      return
    }
    NETunnelProviderManager.loadAllFromPreferences { managers, error in
      if let error {
        completion(.failure(error))
        return
      }
      if let existing = managers?.first(where: { manager in
        (manager.protocolConfiguration as? NETunnelProviderProtocol)?
          .providerBundleIdentifier == Self.providerBundleID
      }) {
        self.manager = existing
        self.observeStatus(of: existing)
        completion(.success(existing))
        return
      }
      let created = NETunnelProviderManager()
      created.localizedDescription = Self.serverAddress
      let proto = NETunnelProviderProtocol()
      proto.providerBundleIdentifier = Self.providerBundleID
      proto.serverAddress = Self.serverAddress
      created.protocolConfiguration = proto
      created.isEnabled = true
      created.saveToPreferences { error in
        if let error {
          completion(.failure(error))
          return
        }
        created.loadFromPreferences { error in
          if let error {
            completion(.failure(error))
            return
          }
          self.manager = created
          self.observeStatus(of: created)
          completion(.success(created))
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
      guard let self else { return }
      switch manager.connection.status {
      case .connected:
        if self.connectedAt == nil {
          self.connectedAt = Date()
        }
      case .disconnected, .invalid:
        self.connectedAt = nil
        if self.startRequested {
          self.startRequested = false
          self.reportStopped(failure: "service")
        }
      default:
        break
      }
    }
  }

  private func reportStopped(failure: String?) {
    var report: [String: Any] = ["revision": commandRevision]
    if let failure {
      report["failure"] = failure
    }
    serviceChannel.invokeMethod("stopped", arguments: report)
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
      serviceChannel.invokeMethod(
        "event",
        arguments: FlutterStandardTypedData(bytes: data)
      )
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
