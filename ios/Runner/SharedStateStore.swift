import Foundation

/// App Group UserDefaults store for the shared state Dart syncs
/// (`service.syncState`). Port of MuYu's
/// ios/Runner/Storage/SharedStateStore.swift `saveSharedState`, adapted:
/// no WidgetKit / ControlCenter (this fork has no widgets) and the App
/// Group identifier is passed in (this fork hardcodes it in
/// ConcordTunnelPlugin; MuYu resolves it from the provisioning profile).
///
/// One version is stamped into both payloads so readers can spot a torn
/// write, and the previous generation is preserved for the same reason.
/// Two fork additions on top of MuYu:
///
/// - A sync without a base keeps the stored base. Only _setupConfig knows
///   the applied base; the Core lifecycle re-syncs never carry one, so a
///   base-less sync must not wipe the last-good profile the setup sync
///   stored.
/// - `clearProfile` (sent only by _setupConfig on a genuine no-profile
///   state) drops the staged boot profile and every stored base, current
///   and previous, so the next start fails loudly instead of booting a
///   deleted profile.
final class SharedStateStore {
  private let sharedStateKey = "sharedState"
  private let setupParamsKey = "setupParams"
  private let sharedStateVersionKey = "sharedStateVersion"
  private let sharedStatePreviousKey = "sharedStatePrevious"
  private let setupParamsPreviousKey = "setupParamsPrevious"
  private let clearProfileKey = "clearProfile"
  private let stagedProfileFileName = "tunnel-profile.yaml"
  private let stagedSetupFileName = "tunnel-profile-setup.json"

  // Fresh instance per call site, so the counter is static: two saves in one millisecond must still differ.
  private static let versionLock = NSLock()
  private static var lastVersion = 0

  private func nextVersion() -> Int {
    Self.versionLock.lock()
    defer { Self.versionLock.unlock() }
    let version = max(
      Int(Date().timeIntervalSince1970 * 1000),
      Self.lastVersion + 1
    )
    Self.lastVersion = version
    return version
  }

  let appGroupIdentifier: String

  init(appGroupIdentifier: String) {
    self.appGroupIdentifier = appGroupIdentifier
  }

  /// Stores one shared-state payload. False when the suite is unavailable
  /// or the payload is not JSON.
  func saveSharedState(_ data: Data) -> Bool {
    guard let userDefaults = UserDefaults(suiteName: appGroupIdentifier),
      var json = try? JSONSerialization.jsonObject(with: data)
        as? [String: Any]
    else {
      return false
    }
    let clearProfile = json[clearProfileKey] as? Bool ?? false
    if clearProfile {
      json.removeValue(forKey: clearProfileKey)
      if var setupParams = json[setupParamsKey] as? [String: Any] {
        setupParams.removeValue(forKey: "base")
        json[setupParamsKey] = setupParams
      }
      if let container = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: appGroupIdentifier
      ) {
        try? FileManager.default.removeItem(
          at: container.appendingPathComponent(stagedProfileFileName))
        try? FileManager.default.removeItem(
          at: container.appendingPathComponent(stagedSetupFileName))
      }
      userDefaults.removeObject(forKey: sharedStatePreviousKey)
      userDefaults.removeObject(forKey: setupParamsPreviousKey)
    } else if let stored = storedBase(from: userDefaults),
      (json[setupParamsKey] as? [String: Any])?["base"] == nil,
      var setupParams = json[setupParamsKey] as? [String: Any]
    {
      setupParams["base"] = stored
      json[setupParamsKey] = setupParams
    }
    // Stamp one version into both payloads so readers can spot a torn write.
    var stampedData = data
    let version = nextVersion()
    json[sharedStateVersionKey] = version
    if var setupParams = json[setupParamsKey] as? [String: Any] {
      setupParams[sharedStateVersionKey] = version
      json[setupParamsKey] = setupParams
    }
    if let stamped = try? JSONSerialization.data(withJSONObject: json) {
      stampedData = stamped
    }
    if let previousData = userDefaults.data(forKey: sharedStateKey) {
      userDefaults.set(previousData, forKey: sharedStatePreviousKey)
      if let previousSetupParams = userDefaults.data(forKey: setupParamsKey)
      {
        userDefaults.set(
          previousSetupParams,
          forKey: setupParamsPreviousKey
        )
      }
    }
    if let setupParams = json[setupParamsKey],
      !(setupParams is NSNull),
      JSONSerialization.isValidJSONObject(setupParams),
      let setupData = try? JSONSerialization.data(withJSONObject: setupParams)
    {
      userDefaults.set(setupData, forKey: setupParamsKey)
    }
    userDefaults.set(stampedData, forKey: sharedStateKey)
    userDefaults.synchronize()
    return true
  }

  /// The base of the currently stored setupParams, if any.
  private func storedBase(from userDefaults: UserDefaults) -> [String: Any]? {
    guard let data = userDefaults.data(forKey: setupParamsKey),
      let params = try? JSONSerialization.jsonObject(with: data)
        as? [String: Any],
      let base = params["base"] as? [String: Any]
    else {
      return nil
    }
    return base
  }
}
