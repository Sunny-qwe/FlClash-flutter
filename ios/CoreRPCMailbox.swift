import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A second transport, not a second Core. Both ends live in the fixed App
/// Group directory. Only the extension publishes readiness, after bootCore.
/// All methods (including errors) keep their JSON-RPC meaning.
final class CoreRPCMailbox {
  static let maximumPending = 64
  static let maximumRequestBytes = 2 * 1024 * 1024
  static let maximumReplyBytes = 8 * 1024 * 1024
  static let maximumLifetime: TimeInterval = 65
  static let maximumStoredBytes = 16 * 1024 * 1024
  static let maximumControlBytes = 16 * 1024
  static let maximumDrainBytes = 3 * 1024 * 1024
  enum Failure: LocalizedError {
    case notReady, full, tooLarge, expired, invalidReply, sessionChanged
    var errorDescription: String? {
      switch self {
      case .notReady: return "Tunnel RPC mailbox is not ready"
      case .full: return "Tunnel RPC mailbox is full"
      case .tooLarge: return "Tunnel RPC mailbox frame exceeds its limit"
      case .expired: return "Tunnel RPC mailbox deadline expired; execution outcome may be unknown"
      case .invalidReply: return "Tunnel RPC mailbox returned an invalid response"
      case .sessionChanged: return "Tunnel RPC mailbox session changed"
      }
    }
  }
  struct Envelope: Codable {
    let nonce: UUID
    let generation: UUID
    let sequence: UInt64
    let deadline: TimeInterval
    let payload: Data
    var name: String { generation.uuidString + "-" + String(format: "%020llu", sequence) + ".json" }
  }
  let root: URL
  var commands: URL { root.appendingPathComponent("commands", isDirectory: true) }
  var controls: URL { root.appendingPathComponent("controls", isDirectory: true) }
  var replies: URL { root.appendingPathComponent("replies", isDirectory: true) }
  struct Lease: Codable { let nonce: UUID; let generation: UUID }
  var leaseFile: URL { root.appendingPathComponent("client-lease.json") }
  var ready: URL { root.appendingPathComponent("ready.json") }
  var profiles: URL { root.appendingPathComponent("profiles", isDirectory: true) }
  private let container: URL
  init(container: URL) {
    self.container = container
    root = container.appendingPathComponent("core-rpc", isDirectory: true)
  }

  // Anchor every operation at an O_NOFOLLOW directory fd, including atomic
  // rename/unlink. Checking URL.resourceValues alone is a TOCTOU symlink bug.
  private func inDirectory<T>(_ directory: URL, create: Bool = false,
                              _ work: (Int32) throws -> T) throws -> T {
    let allowed = [root, commands, controls, replies, profiles]
    guard allowed.contains(directory) else { throw Failure.notReady }
    let parent = open(container.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard parent >= 0 else { throw Failure.notReady }
    defer { close(parent) }
    if create { _ = mkdirat(parent, "core-rpc", 0o700) }
    let base = openat(parent, "core-rpc", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard base >= 0 else { throw Failure.notReady }
    defer { close(base) }
    if directory == root { return try work(base) }
    let name = directory.lastPathComponent
    if create { _ = mkdirat(base, name, 0o700) }
    let child = openat(base, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard child >= 0 else { throw Failure.notReady }
    defer { close(child) }
    return try work(child)
  }
  private func entries(_ directory: URL) throws -> [(String, Int, TimeInterval)] {
    try inDirectory(directory) { fd in
      guard let stream = fdopendir(dup(fd)) else { throw Failure.notReady }
      defer { closedir(stream) }
      var result: [(String, Int, TimeInterval)] = []
      while let entry = readdir(stream) {
        let name = withUnsafePointer(to: &entry.pointee.d_name) {
          $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
        }
        if name == "." || name == ".." { continue }
        guard result.count < Self.maximumPending * 8 else { throw Failure.full }
        var st = stat()
        if fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
          if errno == ENOENT { continue } // another endpoint just consumed it
          throw Failure.notReady
        }
        guard (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { throw Failure.notReady }
        guard st.st_size >= 0, st.st_size <= Self.maximumStoredBytes else { throw Failure.full }
        #if canImport(Darwin)
        let modified = TimeInterval(st.st_mtimespec.tv_sec)
        #else
        let modified = TimeInterval(st.st_mtim.tv_sec)
        #endif
        result.append((name, Int(st.st_size), modified))
      }
      return result
    }
  }
  func ensureDirectory(_ directory: URL) throws { try inDirectory(directory, create: true) { _ in } }
  func remove(_ file: URL) throws {
    try inDirectory(file.deletingLastPathComponent()) { fd in
      // unlinkat removes a link itself; it can never follow it outside root.
      guard unlinkat(fd, file.lastPathComponent, 0) == 0 || errno == ENOENT else { throw Failure.notReady }
    }
  }
  func metadata(_ file: URL) throws -> (size: Int, modified: TimeInterval) {
    try inDirectory(file.deletingLastPathComponent()) { fd in
      var st = stat()
      guard fstatat(fd, file.lastPathComponent, &st, AT_SYMLINK_NOFOLLOW) == 0,
            (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), st.st_size >= 0 else { throw Failure.notReady }
      #if canImport(Darwin)
      let modified = TimeInterval(st.st_mtimespec.tv_sec)
      #else
      let modified = TimeInterval(st.st_mtim.tv_sec)
      #endif
      return (Int(st.st_size), modified)
    }
  }
  private func readData(_ file: URL, limit: Int) throws -> Data {
    try inDirectory(file.deletingLastPathComponent()) { directory in
      let fd = openat(directory, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
      guard fd >= 0 else { throw Failure.notReady }
      defer { close(fd) }
      var st = stat()
      guard fstat(fd, &st) == 0, (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
            st.st_size >= 0, st.st_size <= limit else { throw Failure.tooLarge }
      let data = FileHandle(fileDescriptor: fd, closeOnDealloc: false).readData(ofLength: limit + 1)
      guard data.count <= limit else { throw Failure.tooLarge }
      return data
    }
  }
  private func writeData(_ data: Data, to file: URL) throws {
    try inDirectory(file.deletingLastPathComponent()) { directory in
      var destination = stat()
      if fstatat(directory, file.lastPathComponent, &destination, AT_SYMLINK_NOFOLLOW) == 0 {
        guard (destination.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { throw Failure.notReady }
      } else if errno != ENOENT { throw Failure.notReady }
      let temporary = "." + UUID().uuidString + ".tmp"
      let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
      guard fd >= 0 else { throw Failure.notReady }
      defer { close(fd); _ = unlinkat(directory, temporary, 0) }
      try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
      guard renameat(directory, temporary, directory, file.lastPathComponent) == 0 else { throw Failure.notReady }
    }
  }
  func lease() -> Lease? {
    guard let data = try? readData(leaseFile, limit: 1024) else { return nil }
    return try? JSONDecoder().decode(Lease.self, from: data)
  }
  func clearLane(_ directory: URL) throws {
    guard [commands, controls, replies].contains(directory) else { throw Failure.notReady }
    for (name, _, _) in try entries(directory) { try remove(directory.appendingPathComponent(name)) }
  }
  func files(_ directory: URL) throws -> [URL] {
    try entries(directory).map { directory.appendingPathComponent($0.0) }
      .filter { Self.validName($0.lastPathComponent) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
  }
  static func validName(_ name: String) -> Bool {
    guard name.count == 62, name.hasSuffix(".json"), name[name.index(name.startIndex, offsetBy: 36)] == "-",
          UUID(uuidString: String(name.prefix(36))) != nil else { return false }
    return name.dropFirst(37).dropLast(5).allSatisfy { $0.isASCII && $0.isNumber }
  }
  func read(_ file: URL, limit: Int) throws -> Envelope {
    let envelope = try JSONDecoder().decode(Envelope.self, from: readData(file, limit: limit * 2 + 1024))
    guard envelope.name == file.lastPathComponent, envelope.payload.count <= limit else { throw Failure.tooLarge }
    return envelope
  }
  func write(_ envelope: Envelope, to directory: URL, limit: Int) throws {
    guard envelope.payload.count <= limit else { throw Failure.tooLarge }
    let queued = try entries(directory)
    guard queued.count < Self.maximumPending else { throw Failure.full }
    let encoded = try JSONEncoder().encode(envelope)
    guard queued.reduce(0, { $0 + $1.1 }) + encoded.count <= Self.maximumStoredBytes else { throw Failure.full }
    try writeData(encoded, to: directory.appendingPathComponent(envelope.name))
  }
  func nonce() throws -> UUID {
    guard let value = UUID(uuidString: String(decoding: try readData(ready, limit: 128), as: UTF8.self)) else { throw Failure.notReady }
    return value
  }
  private func profileName(_ name: String) -> Bool {
    guard name.hasSuffix(".yaml") else { return false }
    let stem = String(name.dropLast(5))
    if UUID(uuidString: stem) != nil { return true } // pre-nonce staging
    return stem.count == 73 && UUID(uuidString: String(stem.prefix(36))) != nil
      && stem[stem.index(stem.startIndex, offsetBy: 36)] == "-"
      && UUID(uuidString: String(stem.suffix(36))) != nil
  }
  func cleanupProfiles(nonce: UUID?, preserving: Set<String> = [], stopping: Bool = false,
                       now: TimeInterval = Date().timeIntervalSince1970) {
    guard let stored = try? entries(profiles) else { return }
    for (name, _, modified) in stored where !preserving.contains(name) {
      let temporary = name.count == 41 && name.hasPrefix(".") && name.hasSuffix(".tmp")
        && UUID(uuidString: String(name.dropFirst().dropLast(4))) != nil
      if temporary {
        // Do not unlink another process's live atomic staging write.
        if now - modified > Self.maximumLifetime + 5 { try? remove(profiles.appendingPathComponent(name)) }
      } else if profileName(name), stopping || nonce == nil || !name.hasPrefix(nonce!.uuidString + "-") || now - modified > Self.maximumLifetime + 5 {
        try? remove(profiles.appendingPathComponent(name))
      }
    }
  }

  /// Main-queue owned. In-flight files are bounded; completion is exactly once.
  /// The Runner's existing 100 ms frame timer polls replies, not Core state.
  final class Client {
    private let box: CoreRPCMailbox
    private var generation = UUID()
    private var sequence: UInt64 = 0
    private var session: UUID?
    private struct Pending {
      let envelope: Envelope
      let completion: (Result<Data?, Error>) -> Void
      let control: Bool
    }
    private var pending: [String: Pending] = [:]
    var pendingCount: Int { pending.count }
    init(container: URL) { box = CoreRPCMailbox(container: container) }
    func send(_ payload: Data, now: TimeInterval = Date().timeIntervalSince1970,
              completion: @escaping (Result<Data?, Error>) -> Void) throws {
      let nonce = try box.nonce()
      if let session, session != nonce { invalidate() }
      if session == nil {
        let lease = Lease(nonce: nonce, generation: generation)
        try box.writeData(JSONEncoder().encode(lease), to: box.leaseFile)
        session = nonce
      } else if box.lease()?.generation != generation {
        invalidate()
        throw Failure.sessionChanged
      }
      let frame = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
      let method = frame?["method"] as? String ?? ""
      // Cancellation of a request not yet admitted removes its command, so
      // control priority can never execute that abandoned request afterwards.
      if method == "$/cancel", let id = (frame?["params"] as? [String: Any])?["id"] as? Int {
        for (name, item) in Array(pending) {
          let original = (try? JSONSerialization.jsonObject(with: item.envelope.payload)) as? [String: Any]
          if original?["id"] as? Int == id,
             FileManager.default.fileExists(atPath: box.commands.appendingPathComponent(name).path) {
            finish(name, result: .failure(Failure.expired))
          }
        }
      }
      let control = method == "$/credit" || method == "$/cancel"
      let laneCount = pending.values.filter { $0.control == control }.count
      guard laneCount < maximumPending else { throw Failure.full }
      sequence += 1
      let lifetime: TimeInterval = control ? 5 : maximumLifetime
      let envelope = Envelope(nonce: nonce, generation: generation, sequence: sequence,
                              deadline: now + lifetime, payload: payload)
      try box.write(envelope, to: control ? box.controls : box.commands, limit: control ? maximumControlBytes : maximumRequestBytes)
      pending[envelope.name] = Pending(envelope: envelope, completion: completion, control: control)
    }
    func poll(now: TimeInterval = Date().timeIntervalSince1970) {
      guard !pending.isEmpty else { return }
      guard let nonce = try? box.nonce(), nonce == session,
            box.lease()?.nonce == nonce, box.lease()?.generation == generation else { invalidate(); return }
      for (name, item) in Array(pending) {
        if now >= item.envelope.deadline { finish(name, result: .failure(Failure.expired)); continue }
        let file = box.replies.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: file.path) else { continue }
        do {
          let reply = try box.read(file, limit: maximumReplyBytes)
          guard reply.nonce == nonce, reply.generation == generation,
                reply.sequence == item.envelope.sequence, reply.deadline == item.envelope.deadline else {
            throw Failure.invalidReply
          }
          finish(name, result: .success(reply.payload.isEmpty ? nil : reply.payload))
        } catch { finish(name, result: .failure(error)) }
      }
    }
    private func finish(_ name: String, result: Result<Data?, Error>) {
      guard let item = pending.removeValue(forKey: name) else { return }
      try? box.remove(box.commands.appendingPathComponent(name))
      try? box.remove(box.controls.appendingPathComponent(name))
      try? box.remove(box.replies.appendingPathComponent(name))
      item.completion(result)
    }
    func invalidate() {
      let names = Array(pending.keys)
      if box.lease()?.generation == generation {
        try? box.remove(box.leaseFile)
      }
      // Rotate before callbacks: a reentrant send cannot reuse an old id.
      generation = UUID()
      session = nil
      for name in names { finish(name, result: .failure(Failure.sessionChanged)) }
    }
  }
}

extension CoreRPCMailbox {
  /// Owned by the extension's coreQueue. Unaries execute in submission order;
  /// notifications have a separate lane and remain ordered by their sequence.
  /// A new UUID is published only after the real tunnel Core is ready.
  final class Server {
    typealias Handler = (Data, UUID, UUID, @escaping (Data?) -> Void) -> Void
    private let box: CoreRPCMailbox
    typealias DeadlineHandler = (Data, UUID, UUID, TimeInterval, @escaping (Data?) -> Void) -> Void
    private let handler: DeadlineHandler
    private let cancelHandler: ((Int, UUID) -> Void)?
    private struct Claim: Hashable { let nonce: UUID; let generation: UUID; let sequence: UInt64 }
    private var claimed: [Claim: TimeInterval] = [:]
    private var retiredSequence: UInt64 = 0
    private var retiredGenerations: Set<UUID> = []
    private var protectedProfiles: Set<String> = []
    var claimedCount: Int { claimed.count }
    private let queue: DispatchQueue
    private(set) var session: UUID?
    private var timer: DispatchSourceTimer?
    private var active: [String: Envelope] = [:]
    private var nextID = -1
    private var clientGeneration: UUID?
    private(set) var lastDrainDecodedBytes = 0
    private(set) var lastDrainDecodedCount = 0
    private struct Mapping { let generation: UUID; let original: Int; let native: Int; let deadline: TimeInterval }
    private var mappings: [String: Mapping] = [:]
    var activeCount: Int { active.count }
    convenience init(container: URL, queue: DispatchQueue, handler: @escaping Handler) {
      self.init(container: container, queue: queue, deadlineHandler: { data, nonce, generation, _, reply in
        handler(data, nonce, generation, reply)
      })
    }
    init(container: URL, queue: DispatchQueue, deadlineHandler: @escaping DeadlineHandler,
         cancelHandler: ((Int, UUID) -> Void)? = nil) {
      box = CoreRPCMailbox(container: container)
      self.queue = queue
      self.handler = deadlineHandler
      self.cancelHandler = cancelHandler
    }
    func start(polling: Bool = true) throws {
      stop()
      for directory in [box.commands, box.replies, box.controls, box.profiles] {
        try box.ensureDirectory(directory)
      }
      // In-use files survive a mailbox-only restart until their terminal
      // callback; the actual Core teardown performs unconditional cleanup.
      // Old files and late replies are isolated by nonce even if a prior
      // extension was killed without stopTunnel being called.
      for directory in [box.commands, box.controls, box.replies] {
        try box.clearLane(directory)
      }
      let nonce = UUID()
      box.cleanupProfiles(nonce: nonce, preserving: protectedProfiles)
      try box.writeData(Data(nonce.uuidString.utf8), to: box.ready)
      session = nonce
      if polling {
        let source = DispatchSource.makeTimerSource(queue: queue)
        // A bounded directory with no JSON decoding while idle. This is also
        // the crash/deadline cleanup timer; no cross-process XPC is required.
        source.schedule(deadline: .now(), repeating: .milliseconds(200))
        source.setEventHandler { [weak self] in self?.drain() }
        source.resume()
        timer = source
      }
    }
    func stop() {
      timer?.cancel()
      timer = nil
      box.cleanupProfiles(nonce: session, preserving: protectedProfiles, stopping: true)
      session = nil
      claimed.removeAll()
      retiredSequence = 0
      retiredGenerations.removeAll()
      active.removeAll()
      mappings.removeAll()
      clientGeneration = nil
      try? box.remove(box.leaseFile)
      try? box.remove(box.ready)
      for directory in [box.commands, box.controls, box.replies] {
        try? box.clearLane(directory)
      }
    }
    private func key(_ generation: UUID, _ id: Int) -> String { generation.uuidString + "/" + String(id) }
    func drain(now: TimeInterval = Date().timeIntervalSince1970) {
      lastDrainDecodedBytes = 0
      lastDrainDecodedCount = 0
      guard let nonce = session else { return }
      let lease = box.lease()
      let nextGeneration = lease?.nonce == nonce ? lease?.generation : nil
      if clientGeneration != nextGeneration {
        // A replacement Runner revokes queued AND admitted work belonging
        // to its predecessor. Never recycle the numeric Core request ids.
        for mapping in mappings.values { cancel(mapping, nonce: nonce, now: now) }
        if let previous = clientGeneration { retiredGenerations.insert(previous) }
        active.removeAll()
        mappings.removeAll()
        claimed.removeAll()
        retiredSequence = 0
        // A reused lease cannot revive already claimed mutations. Bound the
        // quarantine, failing closed until the next boot instead of evicting.
        if let nextGeneration, (retiredGenerations.contains(nextGeneration) || retiredGenerations.count >= maximumPending * 4) {
          clientGeneration = nil
          return
        }
        clientGeneration = nextGeneration
      }
      for (token, expiry) in Array(claimed) where expiry <= now {
        retiredSequence = max(retiredSequence, token.sequence)
        claimed.removeValue(forKey: token)
      }
      box.cleanupProfiles(nonce: nonce, preserving: protectedProfiles, now: now)
      for (name, request) in Array(active) where request.deadline <= now {
        active.removeValue(forKey: name)
        cancelMapping(request)
      }
      // Expired replies are pruned by metadata only: do not decode eight-MB
      // responses in a 41-MB NetworkExtension just to collect garbage.
      for file in (try? box.files(box.replies)) ?? [] {
        let modified = try? box.metadata(file).modified
        if let modified, now - modified > maximumLifetime + 1 {
          try? box.remove(file)
        }
      }
      for (directory, control) in [(box.controls, true), (box.commands, false)] {
        for file in ((try? box.files(directory)) ?? []).prefix(maximumPending) {
          // One unary at a time is a write barrier across apply/patch/select.
          // Credit and cancellation use the other lane while it is suspended.
          if !control && !active.isEmpty { break }
          let limit = control ? maximumControlBytes : maximumRequestBytes
          guard let size = try? box.metadata(file).size,
                size <= limit * 2 + 1024 else {
            try? box.remove(file); continue
          }
          if lastDrainDecodedBytes + size > maximumDrainBytes { break }
          lastDrainDecodedBytes += size
          lastDrainDecodedCount += 1
          guard let item = try? box.read(file, limit: limit), item.nonce == nonce,
                item.generation == clientGeneration, item.deadline > now,
                item.deadline <= now + maximumLifetime + 1,
                var frame = (try? JSONSerialization.jsonObject(with: item.payload)) as? [String: Any],
                let method = frame["method"] as? String else {
            try? box.remove(file); continue
          }
          // Revalidate before claim. A lease can change while a large frame
          // is being decoded on coreQueue.
          guard session == nonce, box.lease()?.nonce == nonce,
                box.lease()?.generation == item.generation else { continue }
          let token = Claim(nonce: nonce, generation: item.generation, sequence: item.sequence)
          if item.sequence <= retiredSequence || claimed[token] != nil {
            try? box.remove(file); continue
          }
          // Reserve control admission even when the command-token budget is full.
          let capacity = maximumPending * (control ? 64 : 56)
          guard claimed.count < capacity else { continue }
          do { try box.remove(file) } catch { continue }
          claimed[token] = now + maximumLifetime + 1
          if control && (frame["id"] != nil || (method != "$/credit" && method != "$/cancel")) { continue }
          if !control && (method == "$/credit" || method == "$/cancel") { continue }
          let originalID = frame["id"] as? Int
          if !control {
            guard let id = originalID else { continue }
            guard mappings[key(item.generation, id)] == nil, mappings.count < maximumPending * 2 else {
              replyFailure(item, message: "Tunnel RPC mappings are full"); continue
            }
            let native = nextID
            nextID -= 1
            mappings[key(item.generation, id)] = Mapping(generation: item.generation,
              original: id, native: native, deadline: item.deadline)
            frame["id"] = native
          } else if method == "$/cancel", var params = frame["params"] as? [String: Any],
                    let id = params["id"] as? Int {
            guard let mapping = mappings.removeValue(forKey: key(item.generation, id)) else {
              writeReply(item, payload: Data()); continue
            }
            params["id"] = mapping.native
            frame["params"] = params
            for (name, value) in Array(active) {
              let old = (try? JSONSerialization.jsonObject(with: value.payload)) as? [String: Any]
              if value.generation == item.generation && old?["id"] as? Int == id {
                active.removeValue(forKey: name)
              }
            }
          }
          guard let payload = try? JSONSerialization.data(withJSONObject: frame) else { continue }
          let profile = stagedProfileName(item)
          if let profile { protectedProfiles.insert(profile) }
          if !control { active[item.name] = item }
          handler(payload, nonce, item.generation, item.deadline) { [weak self] response in
            guard let self else { return }
            self.queue.async {
              let value = response.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
              let errorData = (value?["error"] as? [String: Any])?["data"] as? [String: Any]
              let uncertain = errorData?["outcome"] as? String == "unknown"
              if !uncertain, let profile { self.protectedProfiles.remove(profile) }
              guard self.session == item.nonce, self.box.lease()?.nonce == item.nonce,
                    self.box.lease()?.generation == item.generation else { return }
              if !control && self.active.removeValue(forKey: item.name) == nil { return }
              var output = response ?? Data()
              if let id = originalID,
                 var value = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any] {
                value["id"] = id
                output = (try? JSONSerialization.data(withJSONObject: value)) ?? output
              }
              if let id = originalID, (value?["result"] as? [String: Any])?["sub"] == nil,
                 let mapping = self.mappings.removeValue(forKey: self.key(item.generation, id)) {
                // Every terminal unary releases its mapping; only an unknown
                // outcome also needs a best-effort native cancellation.
                if uncertain { self.cancel(mapping, nonce: item.nonce, now: Date().timeIntervalSince1970) }
              }
              if !control && output.isEmpty {
                self.replyFailure(item, message: "Tunnel RPC returned no reply; execution outcome may be unknown", uncertain: true)
              } else { self.writeReply(item, payload: output) }
            }
          }
        }
      }
    }
    private func stagedProfileName(_ item: Envelope) -> String? {
      guard let frame = (try? JSONSerialization.jsonObject(with: item.payload)) as? [String: Any],
            let params = frame["params"] as? [String: Any],
            let source = params["source"] as? [String: Any] else { return nil }
      let inner = (source["compose"] as? [String: Any])
        ?? (source["whole"] as? [String: Any])
      let recipeSource = (inner?["compose"] as? [String: Any])?["source"] as? [String: Any]
      guard let path = (recipeSource?["path"] as? String)
        ?? (inner?["path"] as? String) else { return nil }
      let url = URL(fileURLWithPath: path)
      return url.deletingLastPathComponent() == box.profiles ? url.lastPathComponent : nil
    }
    private func cancel(_ mapping: Mapping, nonce: UUID, now: TimeInterval) {
      if let cancelHandler { cancelHandler(mapping.native, nonce); return }
      if let bytes = try? JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0", "method": "$/cancel", "params": ["id": mapping.native],
      ]) { handler(bytes, nonce, mapping.generation, now + 5) { _ in } }
    }
    private func cancelMapping(_ item: Envelope) {
      guard let frame = (try? JSONSerialization.jsonObject(with: item.payload)) as? [String: Any],
            let id = frame["id"] as? Int,
            let mapping = mappings.removeValue(forKey: key(item.generation, id)) else { return }
      cancel(mapping, nonce: item.nonce, now: Date().timeIntervalSince1970)
    }
    private func replyFailure(_ item: Envelope, message: String, uncertain: Bool = false) {
      let original = (try? JSONSerialization.jsonObject(with: item.payload)) as? [String: Any]
      var details = ["kind": "transport_error"]
      if uncertain { details["outcome"] = "unknown" }
      guard let id = original?["id"], let payload = try? JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0", "id": id, "error": ["code": -32001, "message": message, "data": details],
      ]) else { return }
      writeReply(item, payload: payload)
    }
    private func writeReply(_ item: Envelope, payload: Data) {
      guard session == item.nonce, box.lease()?.nonce == item.nonce, box.lease()?.generation == item.generation,
            item.deadline > Date().timeIntervalSince1970 else { return }
      let response = Envelope(nonce: item.nonce, generation: item.generation, sequence: item.sequence,
                              deadline: item.deadline, payload: payload)
      do { try box.write(response, to: box.replies, limit: maximumReplyBytes) }
      catch Failure.tooLarge { replyFailure(item, message: "Tunnel RPC response exceeds its limit") }
      catch { /* The client deadline still settles a full/unwritable mailbox. */ }
    }
  }
}

extension CoreRPCMailbox {
  /// Called on Runner's serial worker queue, never the platform/UI queue.
  /// The extension cannot read the App's private profile path. Stage exactly
  /// the supplied file into a generated, bounded App Group path before apply.
  func stageProfile(_ payload: Data, appHome: String?) throws -> (Data, URL?) {
    guard var frame = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
          frame["method"] as? String == "config.apply" else { return (payload, nil) }
    var params = frame["params"] as? [String: Any] ?? [:]
    // Concord 597a1daa: the profile path lives in the apply source —
    // a compose recipe's source, or a whole file's path (relative to
    // the core home, here the app home it was written in).
    var source = params["source"] as? [String: Any] ?? [:]
    // fallback/replay name no file to stage.
    if source["fallback"] != nil || source["replay"] != nil {
      return (payload, nil)
    }
    var inner = (source["compose"] as? [String: Any])
      ?? (source["whole"] as? [String: Any]) ?? [:]
    var recipe = inner["compose"] as? [String: Any]
    var recipeSource = recipe?["source"] as? [String: Any]
    let namedPath = (recipeSource?["path"] as? String) ?? (inner["path"] as? String)
    let path = namedPath.map { named in
      named.hasPrefix("/") ? named : appHome.map { $0 + "/" + named } ?? named
    } ?? appHome.map { $0 + "/config.yaml" }
    guard let path else { throw Failure.notReady }
    let fileURL = URL(fileURLWithPath: path)
    let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw Failure.notReady }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
          st.st_size >= 0, st.st_size <= Self.maximumRequestBytes else { throw Failure.tooLarge }
    let data = FileHandle(fileDescriptor: fd, closeOnDealloc: false).readData(ofLength: Self.maximumRequestBytes + 1)
    guard data.count <= Self.maximumRequestBytes else { throw Failure.tooLarge }
    let boot = try nonce()
    try ensureDirectory(profiles)
    let stored = try entries(profiles)
    guard stored.count < Self.maximumPending,
          stored.reduce(0, { $0 + $1.1 }) + data.count <= Self.maximumStoredBytes else { throw Failure.full }
    let target = profiles.appendingPathComponent(boot.uuidString + "-" + UUID().uuidString + ".yaml")
    try writeData(data, to: target)
    if recipe != nil {
      recipeSource = recipeSource ?? [:]
      recipeSource?["path"] = target.path
      recipe?["source"] = recipeSource
      inner["compose"] = recipe
      source["compose"] = inner
    } else {
      inner["path"] = target.path
      source["whole"] = inner
    }
    params["source"] = source
    frame["params"] = params
    do { return (try JSONSerialization.data(withJSONObject: frame), target) }
    catch { try? remove(target); throw error }
  }
}
