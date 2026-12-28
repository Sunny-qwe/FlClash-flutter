import Darwin
import Foundation
import NetworkExtension
import os
import UserNotifications

// PacketTunnelProvider — Network Extension entry point.
//
// The Concord core runs IN THIS PROCESS (in-process staticlib; iOS
// forbids spawning a helper process). The app process loads the core
// too, but only for delay tests with the VPN off
// (ConcordiOS/Models/AppCore.swift) — never while the tunnel runs.
// This extension talks to the app through NEProviderManager /
// sendProviderMessage (JSON-RPC) and reads live snapshots from the App
// Group container (see "Extension <-> app IPC" below).
//
// Startup sequence (core.hello -> core.init -> config.apply ->
// engine.start -> tun.start), mirroring bins/android, with
// EngineConfig { android: false } and capabilities
// ["tun.inherited", "tun.channel"] (upstream/bins/ios/src/core.rs):
//   1. Resolve the boot profile (resolveBootProfile): the YAML the
//      Runner forwarded in the start options, staged to
//      tunnel-profile.yaml with its setupParams — or the previous
//      start's staging when the options carry no profile. No profile at
//      all fails loudly (.noConfig) instead of booting a minimal config
//      with no proxies.
//   1b. GeoSeed.ensureGeoFiles(container): pre-seed geoip.metadb /
//      GeoSite.dat / ASN.mmdb with URLSession (system trust store)
//      before config.apply — a missing MMDB makes the core download
//      it over its own TLS client, which the campus network rejects
//      (v0.2.33 "can't download MMDB: ... UnknownIssuer"); a present
//      file makes the core skip its download entirely. Best-effort:
//      if files are still missing, config.apply fails with the core's
//      own error, recorded in the startup diagnostic.
//   2. concord_ios_start() (once per process), then open a JSON-RPC
//      session (concord_ios_open_session). Replies arrive on the Deliver
//      callback, on a core thread; all state lives on `coreQueue`.
//   3. core.hello (protocol 1, concord-proto PROTOCOL_VERSION),
//      core.init {"home": <app-group dir>},
//      config.apply {"source": {"whole": {"path": <assembled
//                      tunnel-assembled.yaml>, "selection": …,
//                      "options": …}}}
//      (concord 7305c410 removed recipes; TunnelBootSetup.assemble
//      makes the whole file, applyParams builds the params),
//      engine.start.
//   4. Configure the tunnel interface (NEPacketTunnelNetworkSettings)
//      from tunnel.json / defaults FIRST (MuYu's order: the utun
//      interface only exists once the settings are applied).
//   5. Trial v0.2.93: recover the real utun fd (tunnelFileDescriptor,
//      MuYu's fd scan), adopt it (concord_ios_adopt_fd) and tun.start
//      {"source": {"kind": "inherited", "handle": H}, ...}. The core
//      then does native TUN I/O on the fd; no Swift packet pump runs.
//      Then subscribe to the live streams and start the stability
//      guards.
//
// Packet pump (Option B, no fd involved) — REMOVED in v0.2.144: the
// fd path (trial v0.2.93) replaced it and the pump was never invoked
// after that. The old path lives in the backup tree
// concord-ios-ui-0.2.92-backup-packet-channel. The Swift pump
// (startPump/readNextPackets/handleInbound/drainOutbound) is gone,
// and since v0.1.15 the packet channel itself is unused too:
// restartChannelTun rebuilds a dead runner on the inherited-fd
// path (re-adopt + tun.start), never on a packet channel — the
// channel bridge does not deliver packets, so a runner rebuilt on
// it would look alive and pass nothing.
//
// Extension <-> app IPC (the app loads the core only for delay
// tests with the VPN off; see AppCore.swift):
//   * App -> extension (commands): NETunnelProviderManager /
//     NETunnelProviderSession.sendProviderMessage, carrying ONE JSON-RPC
//     2.0 request per message (the same envelope ConcordClient builds).
//     handleAppMessage forwards it to the in-process core session and
//     replies with the JSON-RPC response bytes. The extension rewrites
//     the request id to its own id space (app ids and the extension's
//     own ids share one core session) and restores the app's id in the
//     reply. A config.apply request with no overlay patch gets the
//     legacy fragments merged in from the shared files (see below).
//   * Extension -> app (live data): the extension subscribes once, at
//     startup, to traffic.watch / connection.watch / log.watch /
//     dns.watch / proxy.watch and writes the latest snapshot to the App
//     Group container as JSON files the app polls:
//       snapshots/traffic.json      {"updatedAt": <ms>, "data": <Traffic>}
//       snapshots/connections.json  {"updatedAt": <ms>, "data": {"connections": [...]}}
//       snapshots/logs.json         {"updatedAt": <ms>, "data": {"entries": [...]}}
//       snapshots/dns.json          {"updatedAt": <ms>, "data": {"entries": [...]}}
//       snapshots/proxies.json      {"updatedAt": <ms>, "data": <ProxyGroups>}
//       snapshots/delay.json        {"updatedAt": <ms>, "data": {"runId": N, "done": bool, "results": [...]}}
//     Stream events arrive as `$/event` notifications
//     {"sub": N, "seq": M, "data": [...]}; traffic events are full
//     Traffic values, connection events are ConnectionDelta
//     {opened, closed, counters} applied to a table the extension
//     keeps, log/dns events are single entries appended to a bounded
//     buffer (500 entries). Connection / log / dns / event snapshot
//     files are rewritten at most once a second (v0.2.101, Issue 3):
//     the tables stay live in memory and a 1 s timer flushes only the
//     dirty files, so chatty apps opening many short connections no
//     longer cost a whole-file JSON rewrite per event batch. After each batch the extension refills one
//     unit of credit ($/credit {"sub": N, "n": 1}); without it the
//     server pump stops after the initial credit (WatchOptions.credit,
//     default 4). A `resync: true` event means events were dropped:
//     the extension re-subscribes that stream and replaces the table
//     from the new snapshot.
//
// MITM overlay: config.patch has NO mitm field. On the Swift path the
// profile YAML is the user's file (the app does not rewrite it), so the
// MITM section travels in config.apply's `overlay` ("the profile gives
// only proxies, proxy-groups, sub-rules and rules; every other key comes
// from here" — upstream crates/proto/src/types/config.rs). On the
// Flutter path the app DOES rewrite the YAML — _makeRealProfileTask
// (lib/common/task.dart) builds the whole `mitm` section, modules and
// `module-policy` included — and extensionConfigYaml
// (lib/common/yaml.dart) passes it through to this extension, so the
// overlay carries no MITM module state of its own (see moduleMitmJSON
// below). The Swift app writes the user's MITM choices to the shared
// mitm.json
// ({"enable": ..., "hostname": [...], "decrypt-tls": ...,
//   "ca-fingerprint": ...} — the RawConfig keys of
// crates/mitm/src/config.rs); this extension merges it as
// {"mitm": <mitm.json>} into every config.apply that has no overlay of
// its own, including its own startup apply. MITM modules add a second
// file, module-mitm.json (MitmModuleStore: the merged lists + rules of
// the enabled modules, in order). On the Flutter path Dart never
// writes module-mitm.json — modules travel as `mitm.modules[]` in the
// YAML and the Core parses them itself — so this extension ignores
// the file outright (moduleMitmJSON() below returns nil): its lists,
// rules, "h2", "rule-providers", "module-rule-providers" and
// "network" edits never enter the overlay, and no `module-policy`
// is emitted here. That is deliberate, not a missing mirror of Swift
// 249: Swift's YAML carries no `mitm.modules[]`, so its overlay is
// its only module channel; Flutter's YAML carries both the modules
// and the resolved policy, and a non-empty overlay `mitm` would
// replace the YAML's `mitm` wholesale (upstream merge.rs) and drop
// them. The Core applies the module rules from `module_texts`
// itself; the YAML's top-level `rules` never carry them.
// A module's proxy-bypass ask (bypass-domain) is not applied: the
// core calls it "the host's proxy bypass list" and this host is a
// packet tunnel with no such list. Module scripts and
// map-local files live in <home>/mitm/resources/ (the core's resources
// directory, home being this container), so the core reads them by the
// content-hash names the module's lines name. The DNS choices
// travel the same way: the app writes dns.json (DnsConfig keys,
// kebab-case — "enhanced-mode", "fake-ip-range", upstream
// crates/config/src/dns.rs) and the extension merges it as
// {"dns": <dns.json>} alongside mitm. NTP and sniffer travel the same
// way (ntp.json -> "ntp", sniffer.json -> "sniffer"). Top-level
// RawConfig keys config.patch cannot carry (global-ua,
// interface-name) travel in general-overlay.json, merged key by key
// into the overlay. The override framework (OverrideStore) writes
// overrides.json — global overrides plus one entry per profile UUID
// and the active profile id — and effectiveSection() merges the
// effective overrides over each base file (global, then the active
// profile's); the tun fragment has no base file and goes straight
// into the overlay as "tun" (the core parses it into TunConfig, so
// strict-route / udp-timeout / dns-hijack / … apply; mtu and
// congestion-controller are additionally folded into tun.start via
// readTunnelSettings). General settings travel as
// general.json (ConfigPatchParams wire keys, camelCase — the
// core's dto! macro applies serde(rename_all = "camelCase");
// snake_case keys are silently ignored) and are sent
// as config.patch once at startup, after engine.start, so saved
// settings take effect on the next VPN start.
//
// Memory: the extension runs under the NetworkExtension memory limit
// (historically ~15 MB, reported ~50 MB more recently). The pump reuses
// one 64 KiB read buffer, keeps no per-packet logs, and bounds the
// log/dns buffers (500 entries) and the outbound drain (64 packets per
// pass). The core + rule/geo data fitting in the limit is UNVERIFIED
// until a device run.
//
// UNVERIFIED (no Xcode / Apple SDK on the Linux VM where this was
// written): the staticlib build (ios-core-check.yml), the channel
// bridge against real traffic, tun.start's address handling, and the
// exact snapshot/event JSON the core emits. This file compiles against
// the documented API surface only; a macOS runner + device run is the
// proof. It does NOT claim the app can proxy traffic yet.

final class PacketTunnelProvider: NEPacketTunnelProvider {

    private static let log = Logger(
        subsystem: "com.flclash.ios.sunny", category: "PacketTunnel")

    // App Group shared container (must match the entitlements + ExportOptions).
    private let appGroupID = "group.434fff4c253add77.1"
    /// The profile the extension boots from: the YAML the Runner forwarded
    /// in the start options, staged here at start (MuYu's
    /// tunnel-profile.yaml), plus the setupParams it arrived with
    /// (base.path rewritten to this file, base.overlay = the built config
    /// the Core merges over it). The shared config.yaml is gone: it was
    /// the MinimalConfig trap — a file an earlier failed build could
    /// delete, or never write, leaving the tunnel on a config with no
    /// proxies.
    private let tunnelProfileFileName = "tunnel-profile.yaml"
    private let tunnelProfileSetupFileName = "tunnel-profile-setup.json"
    private let mitmFileName = "mitm.json"
    private let dnsFileName = "dns.json"
    private let ntpFileName = "ntp.json"
    private let snifferFileName = "sniffer.json"
    private let generalOverlayFileName = "general-overlay.json"
    private let overridesFileName = "overrides.json"
    private let generalSettingsFileName = "general.json"
    private let tunnelSettingsFileName = "tunnel.json"
    /// The onlyStatisticsProxy flag for the traffic stream
    /// (v0.2.189, G33): {"onlyProxy": bool}, written by
    /// SettingsStore.saveSharedFiles. The extension reads it
    /// in trafficWatchParams(); the app reads it in
    /// TrafficStore (flip detection + daily-history
    /// re-baseline).
    private let trafficFileName = "traffic.json"
    private let addedRulesFileName = "added-rules.json"
    private let hostsFileName = "hosts.json"

    // The tunnel interface address. tun.start takes CIDR prefixes
    // (upstream crates/engine/src/tun.rs: Prefix::parse), so the core
    // gets "198.18.0.1/32"; the NE interface gets the plain address.
    private let tunnelAddress = "198.18.0.1"

    /// All core state is mutated only on this queue. The Deliver
    /// callback runs on a core thread and hops onto it.
    private let coreQueue = DispatchQueue(label: "com.flclash.ios.sunny.core")
    private var rpcMailbox: CoreRPCMailbox.Server?
    // A mailbox control notification can beat the Task that admits its
    // request to coreQueue. Remember cancellation until that admission.
    private var cancelledMailboxIDs: [Int: TimeInterval] = [:]
    private var mailboxCancellationOverflowUntil: TimeInterval = 0
    /// Guards isStopping, which is read from the
    /// packetFlow callback thread as well as coreQueue, and the
    /// request-id counter. (A plain lock/unlock helper rather than
    /// `NSLock.withLock`, which needs a newer toolchain than this
    /// project's Xcode 15.0 baseline.)
    private let stateLock = NSLock()
    private func locked<T>(_ work: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return work()
    }
    private var _isStopping = false
    private var isStopping: Bool {
        get { locked { _isStopping } }
        set { locked { _isStopping = newValue } }
    }

    private var session: UInt64 = 0
    private var nextRequestID = 1
    private var pending: [Int: PendingRequest] = [:]
    private var subscriptions: [Int: StreamKind] = [:]
    /// v0.1.17 (F4): app request id -> extension request id for
    /// forwarded app requests whose core-side life can outlast their
    /// reply. Dart's `$/cancel` names the request in ITS id space
    /// (core_client.dart sends `_notify('$/cancel', {'id': call.id})`
    /// with the id of the request that opened the subscription),
    /// while the core's session only knows the extID the request was
    /// forwarded under (crates/rpc `Session::cancel` looks the id up
    /// in its admitted-requests table) — an untranslated cancel never
    /// lands and the subscription leaks in the extension core.
    /// Entries are recorded when a forwarded request is registered,
    /// dropped when its reply carries no `sub` (nothing left to
    /// cancel), kept when the extension's own timeout answered for a
    /// request the core may still hold, consumed by the cancel that
    /// translates through them, and cleared with the session in
    /// tearDownCore. Guarded by `locked` like the id counter:
    /// handleAppMessage runs off coreQueue.
    private var forwardedRequestIDs: [Int: Int] = [:]

    private func recordForwardedID(appID: Int, extID: Int) {
        locked { forwardedRequestIDs[appID] = extID }
    }

    private func takeForwardedID(appID: Int) -> Int? {
        locked { forwardedRequestIDs.removeValue(forKey: appID) }
    }

    private func dropForwardedID(appID: Int) {
        _ = takeForwardedID(appID: appID)
    }

    private func clearForwardedIDs() {
        locked { forwardedRequestIDs.removeAll() }
    }

    /// MITM module resource retry (P0-1, see MitmResourceRetry):
    /// the bounded post-tun.start task that re-checks
    /// mitm.moduleStatus and re-fetches missing/failed module
    /// resources, plus its generation. The generation is bumped
    /// on every schedule and every cancel, so a task from a
    /// previous run (stop / teardown / a new session in this
    /// reused process) can never fetch — or log — into the next
    /// one. Both are guarded by `locked`: scheduling happens on
    /// the boot Task, cancelling from stopTunnel (main thread),
    /// tearDownCore and resetRunState (coreQueue).
    private var _mitmFetchRetryTask: Task<Void, Never>?
    private var _mitmFetchRetryGeneration = 0

    // Flutter frame queue: the Flutter app's CoreClient reads every
    // core frame — replies and pushed events alike — off one `frames`
    // stream. Replies travel back through sendProviderMessage's
    // completionHandler (see handleAppMessage); pushed $/event
    // notifications have no request to answer, so handleCoreMessage
    // queues each one here as <App Group>/frames/<seq>.frame and the
    // Runner plugin polls the directory. Zero-padded names keep
    // lexicographic order == numeric order. The queue is lossy by
    // design: past maxQueuedFrames the oldest file is dropped (Dart
    // resubscribes and gets a fresh snapshot). Only touched on
    // coreQueue. Cleared by resetRunState at every startTunnel.
    private var frameSeq = 0
    private let maxQueuedFrames = 256
    private let framesDirName = "frames"

    // Config B1 — the fingerprint of the core's (tun, tun_inet4,
    // ipv6) triple the CURRENT TUN runner was started with
    // (see tunTripleFingerprint). reconcile_tun kills the runner
    // whenever a live apply/patch moves that triple, so after
    // forwarding one, maybeRestartChannelTun compares fingerprints
    // and re-runs tun.start when they differ. Nil before the first
    // tun.start.
    private var channelTunFingerprint: String?
    /// The reason the last TUN re-start failed, if any (config B1):
    /// written to tun-restart-needed.json for the app's Dashboard
    /// banner, so a dead data plane is never silent. Nil when the
    /// runner is up or was intentionally not restarted.
    private var tunRestartNeeded: String?
    private let tunRestartNeededFileName = "tun-restart-needed.json"

    // Live tables behind the snapshot files (see header comment).
    private var connectionTable: [UInt64: [String: Any]] = [:]
    /// Recently ended connections (upstream 0c9788f
    /// ConnectionDelta.ended): the closed connection's final
    /// ConnectionInfo plus why/when it ended, newest first, capped
    /// like the other buffers. The app merges these into its 最近请求
    /// feed with the core's final totals — a connection that opened
    /// and closed between two polls (a failed dial, zero traffic)
    /// only ever arrives this way.
    private var endedBuffer: [[String: Any]] = []
    private var logBuffer: [[String: Any]] = []
    private var dnsBuffer: [[String: Any]] = []
    private var eventBuffer: [[String: Any]] = []
    private let maxBufferedEntries = 250

    /// Snapshot write coalescing (v0.2.101, Issue 3): the core
    /// pushes traffic.watch on change (changesOnly, v0.2.119;
    /// before that every 1 s), but EVERY connection.watch
    /// delta (open/close/counter) used to trigger a full sort of
    /// the connection table + a whole-file connections.json rewrite,
    /// and every log/dns/event batch an append + trim + whole-file
    /// rewrite — repeated whole-file JSON serialisation + atomic
    /// writes in the extension while chatty apps open many short
    /// connections. The tables stay live in memory; only the file
    /// write is deferred to at most once a second, per dirty file.
    /// File formats and the 500-entry cap are unchanged.
    /// `snapshotFlushEnabled` is lock-guarded because stopTunnel
    /// clears it from the main thread while the timer fires on
    /// coreQueue: a flush queued at stop time must not resurrect
    /// the snapshots deleteStaleSnapshots just dropped (B8).
    /// `pendingSnapshotFlushes` / `snapshotFlushTimer` live on
    /// coreQueue (all stream handling does); the timer is also
    /// cancelled from stopTunnel / resetRunState, like
    /// watchdogTimer.
    private var _snapshotFlushEnabled = false
    private var snapshotFlushEnabled: Bool {
        get { locked { _snapshotFlushEnabled } }
        set { locked { _snapshotFlushEnabled = newValue } }
    }
    private var pendingSnapshotFlushes: Set<String> = []
    private var snapshotFlushTimer: DispatchSourceTimer?

    // proxy.watch table: the latest ProxyGroups, kept as the group's
    // order plus the group / node arrays so ProxyDelta events (whole
    // changed groups / nodes + removed names) can be applied in place
    // by name while preserving order.
    private var proxyOrder: [String] = []
    private var proxyGroups: [[String: Any]] = []
    private var proxyNodes: [[String: Any]] = []

    // delay.run accumulator: one batch delay test at a time. The app
    // starts a run with delay.run; its Result/Done events accumulate
    // here and are written to snapshots/delay.json for the app to poll.
    // A new run replaces the accumulator; the old stream's late events
    // are ignored (its sub no longer matches) and the run ends by
    // itself with its Done event.
    private struct DelayRunAccumulator {
        let sub: Int
        var results: [[String: Any]] = []
        var done: Bool = false
    }
    private var delayRun: DelayRunAccumulator?

    private var packetsIn: UInt64 = 0
    private var packetsOut: UInt64 = 0
    private var packetsDroppedFull: UInt64 = 0

    // Long-run stability (v0.2.26 Batch F). The system-level backstop
    // is On-Demand (TunnelManager/OnDemandStore, default on): it
    // restarts the tunnel after a failure. These three guards run
    // inside the extension and only fire when something is actually
    // wrong — nothing here restarts a healthy tunnel.
    //
    // Watchdog: with traffic.watch changesOnly (v0.2.119) a healthy
    // idle tunnel emits no stream events at all, so "no core message
    // at all" is no longer the liveness signal — silence alone must
    // never kill an idle tunnel. A tick after 75 s of silence instead
    // fires one cheap unary core.stats probe (side-effect-free read;
    // a reply proves the core's JSON-RPC session and event loop are
    // alive, a timeout / error proves it is hung). Two consecutive
    // probe failures cancel the tunnel, exactly as two silent ticks
    // did before. Packet counters cannot be the signal either: the
    // pump is uninvoked since v0.2.93 (native TUN fd), so
    // packetsIn / packetsOut stay 0. No extra RPC is sent while the
    // core is chatty: engine.state is a subscribe, not a unary call
    // (re-subscribing every tick would leak subscriptions), and a
    // second core.hello handshake is not defined as idempotent.
    // Network loss alone cannot trip it (the probe is core-internal,
    // not network-dependent).
    private var watchdogTimer: DispatchSourceTimer?
    private var lastCoreMessageAt: Date?
    private var watchdogFailures = 0
    /// True while a watchdog core.stats probe is awaiting its reply.
    /// Set / cleared on coreQueue (the timer handler runs there, and
    /// the probe Task hops back there to clear it), so a second
    /// probe is never launched before the first one resolves.
    private var watchdogProbeInFlight = false
    /// v0.2.174 (D3/F2): the last time a real RPC REPLY arrived
    /// (a message whose id matched a pending request in
    /// handleCoreMessage). Stream events ($/event) do NOT touch
    /// it — that is the whole point: the old liveness signal
    /// (lastCoreMessageAt) was refreshed by ANY core message, so
    /// a core that chats but never answers RPCs never looked
    /// dead. lastRpcReplyAt is the F2 watchdog's liveness basis.
    private var lastRpcReplyAt: Date?
    /// v0.2.174 (D3): the adopted TUN fd and the tun.start result,
    /// recorded at boot so the next freeze export can say which fd
    /// the core is reading and whether tun.start really succeeded.
    private var adoptedTunFd: Int32?
    /// v0.1.17 (F1): when the boot adopt handed the core a dup (see
    /// adoptDup(of:)), the scanned original stays open in this
    /// process and is recorded here — a runner rebuild dups it
    /// again, and tearDownCore closes it so a reused process does
    /// not leak one utun fd per run. Nil when the core adopted the
    /// original itself (the dup-failure fallback at boot): then the
    /// core owns it and closes it with the runner.
    private var keptTunFd: Int32?
    private var tunStartResultText: String?
    /// v0.2.174 (F3): when tun.start succeeded, and the last
    /// traffic totals seen (subscribe snapshot + traffic.watch
    /// events). A data plane that never moves after boot is the
    /// zero-traffic fallback's trigger.
    private var tunStartAt: Date?
    private var lastTrafficTotals: (totalUp: Int64, totalDown: Int64)?
    private var lastTrafficEventAt: Date?
    private var zeroTrafficRestartAttempted = false
    /// v0.2.174 (D3): previous CPU samples for the % in
    /// writeVPNDiagnostics — process user+system seconds
    /// (task_info) and per-thread cumulative seconds keyed by
    /// thread_id, each with its sample time.
    private var lastProcessCpuSample: (at: Date, seconds: Double)?
    private var lastThreadCpuSample: [UInt64: Double]?
    private var lastThreadCpuSampleAt: Date?
    // Memory pressure: the extension lives under the NetworkExtension
    // memory limit (historically ~15 MB, reported ~50 MB more
    // recently); Jetsam kills the tunnel when it is exceeded.
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    /// Local diagnostics-buffer watermark: trim Swift-side buffers when RSS
    /// crosses 55 MiB (at most once per 30 s). Never calls `core.releaseMemory`
    /// here because that resets live outbound proxy sessions; OS
    /// `memoryPressureSource` handles real Jetsam pressure instead.
    private let memoryShedWatermarkBytes: UInt64 = 55 * 1_048_576
    private let memoryShedCooldownSeconds: TimeInterval = 30
    private var lastMemoryShedAt: Date?
    private var notificationCooldowns: [String: Date] = [:]
    private var lastNotifiedMeshState: String?

    private struct PendingRequest {
        /// The app's original request id, if this request came from
        /// handleAppMessage (nil for the extension's own requests).
        let appID: Int?
        let continuation: CheckedContinuation<Data, Error>
    }

    private enum StreamKind: String {
        case traffic, connection, log, dns, proxy, route, events, engine, mesh

        /// The JSON-RPC method name. All streams are "<kind>.watch"
        /// except engine.state, which is a stream named "engine.state"
        /// (there is no "engine.watch").
        var methodName: String {
            switch self {
            case .engine: return "engine.state"
            default: return "\(rawValue).watch"
            }
        }
    }

    /// One record of vpn-startup.json. Same JSON shape as the app's
    /// TunnelStartupDiagnosticRecord (the two targets cannot share
    /// the type); mirrors FlClash's TunnelStartupDiagnostic.
    private struct StartupDiagnosticRecord: Codable {
        let id: String
        let stage: String
        let detail: String?
        let date: Date
        /// Step-by-step boot trail (v0.2.96): timestamped lines
        /// appended by appendStartupStep during bootCore, so a
        /// zombie tunnel's exported log shows the last step reached.
        /// Optional so old vpn-startup.json files without it still decode.
        let steps: [String]?
    }

    private enum TunnelSetupError: LocalizedError {        case noAppGroup
        case noConfig
        case tunDisabled
        case coreStartFailed
        case sessionFailed
        case channelFailed
        case tunFdNotFound
        case tunAdoptFailed
        case rpcFailed(String)

        var errorDescription: String? {
            switch self {
            case .noAppGroup:
                return "App Group 容器不可用，请检查 entitlements 与 App Group 配置"
            case .noConfig:
                return "VPN 扩展未收到可用的订阅配置，且没有可恢复的配置缓存。请在主 App 中选择订阅后重试；若已选择，请导出启动日志检查配置传递。"
            case .tunDisabled:
                return "TUN 已在设置中关闭：iOS 上 TUN 是唯一的数据面，请在主 App 设置里重新启用 TUN 后再启动"
            case .coreStartFailed:
                return "Lumen 核心启动失败（concord_ios_start 返回非 0）"
            case .sessionFailed:
                return "Lumen 核心会话打开失败（核心未运行）"
            case .channelFailed:
                return "数据包通道打开失败（concord_ios_packet_channel_open 返回 0）"
            case .tunFdNotFound:
                return "无法确定隧道文件描述符"
            case .tunAdoptFailed:
                return "核心拒绝了隧道文件描述符（concord_ios_adopt_fd 返回 0）"
            case .rpcFailed(let message):
                return "核心调用失败：\(message)"
            }
        }
    }

    // MARK: - Startup diagnostic (FlClash TunnelStartupDiagnostic)
    //
    // The app reads vpn-startup.json to show WHY a start failed
    // instead of silence: without it an extension-side failure only
    // surfaces as a status flip to .disconnected, which the app
    // cannot distinguish from a user stop. Stages mirror FlClash's
    // (extension-entered → configuration → core-setup → tun-start →
    // network-settings → running / startup-failed). Freshness (< 180 s)
    // is enforced on the reader side (TunnelManager).

    private var startupID = UUID().uuidString
    /// When this run's tunnel came up (for the diagnostics file).
    private var tunnelStartedAt: Date?

    /// VPN evidence for the app's Diagnostics page (FlClash
    /// diagnostics shows peak memory / last sample / last stage /
    /// startup record from the tunnel diagnostics file; ours had
    /// none). Written at "running", refreshed on the watchdog tick
    /// (30 s) and at "stopped": stage, pid, start time, packet
    /// counters, the last core-message time, and (v0.2.169) the
    /// resident memory now + the peak this run, so a crash loop is
    /// diagnosable after the fact instead of invisible.
    /// Peak resident memory of this extension process in bytes,
    /// tracked across writeVPNDiagnostics calls (v0.2.169). Only
    /// touched from writeVPNDiagnostics itself.
    private var peakResidentBytes: UInt64 = 0
    // Protected by stateLock: app-message Tasks are not coreQueue-owned.
    // Only counters, method and byte counts; never request params/payloads.
    private var memoryForwarding: [String: Any] = ["method": "core.stats"]

    private func recordMemoryForwarding(_ outcome: String, rss: UInt64? = nil) {
        locked {
            memoryForwarding[outcome] = (memoryForwarding[outcome] as? Int ?? 0) + 1
            memoryForwarding["updatedAt"] = Int64(Date().timeIntervalSince1970 * 1000)
            if let rss { memoryForwarding["lastRSS"] = rss }
        }
    }

    /// Running-state diagnostics history (v0.2.194): the peak
    /// extension CPU% observed while stage == running, with the
    /// hottest-threads text at that peak, plus the last 3 running
    /// snapshots (30 s watchdog cadence). vpn-diagnostics.json is
    /// overwritten on every write, so a Logs export taken AFTER
    /// the tunnel stops only ever showed the post-stop snapshot
    /// (stage "stopped", extensionCpuPct 0) and the hot period was
    /// unprovable — the 2026-11-30 16:50:39 export proved it.
    /// The history lives HERE, in the extension, not in the app:
    /// the app may be backgrounded or killed while the phone
    /// heats, but the extension is alive and writing every 30 s;
    /// and because the history is written into the diagnostics
    /// file on EVERY write (including "stopped"), it survives the
    /// tunnel stopping. Capped: 3 snapshots + 3 scalars, well
    /// under 1 KB. Only touched from writeVPNDiagnostics itself
    /// (plus the reset at tunnel start, below).
    private var peakExtensionCpuPct: Double = 0
    private var peakExtensionCpuAt: Date?
    private var peakHottestThreads: String?
    private var runningCpuSnapshots: [(at: Date, cpuPct: Double, hottest: String?, memoryMB: Int?)] = []

    /// v0.2.197 (P1): 1 s fast sampler for the heat question. The
    /// 30 s watchdog average hides bursts (a 1 s 100% spike reads
    /// as ~3%), and the phone's thermal state is the direct "is
    /// it hot right now" signal. A 1 s timer (coreQueue) samples
    /// extension CPU%, thermal state, TUN packet rate (core.stats
    /// tunRxPackets) and byte rates (traffic totals deltas) into a
    /// short ring buffer; writeVPNDiagnostics carries the peak +
    /// recent samples in the file on every 30 s write. Cheap: one
    /// task_info call + one tiny core.stats RPC per second, and a
    /// tick is skipped when the previous sample RPC is still in
    /// flight. Only touched from the sampler itself, the reset at
    /// tunnel start, and writeVPNDiagnostics.
    private var fastSampleTimer: DispatchSourceTimer?
    private var fastSampleInFlight = false
    private var fastCpuBaseline: (at: Date, seconds: Double)?
    private var fastSamplePrev: (at: Date, tunRxPackets: UInt64, totalUp: Int64, totalDown: Int64)?
    private struct FastSample {
        let at: Date
        let cpuPct: Double
        let thermalState: String
        let tunRxPacketsPerSec: Double
        let bytesInPerSec: Double
        let bytesOutPerSec: Double
    }
    private var recentFastSamples: [FastSample] = []
    private var peakFastCpuPct: Double = 0
    private var peakFastCpuAt: Date?
    private var peakFastThermalState: String?
    private var thermalState: String = "nominal"
    private var thermalTransitions: [(at: Date, state: String)] = []

    /// The extension process's current resident memory in bytes,
    /// via Mach task_info (same idiom as
    /// DashboardView.readAppMemoryBytes). Nil when the call fails.
    private func residentMemoryBytes() -> UInt64? {
        var info = task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return UInt64(info.resident_size)
    }

    /// v0.2.174 (D3): this process's CPU% over the interval
    /// since the last call (task_info user+system time delta /
    /// wall time). Nil on the first call (no baseline yet) or
    /// when task_info fails. Can exceed 100% on a multi-core
    /// device — a spinning core thread shows ~100% of one core.
    /// The baseline is a parameter because two samplers share
    /// this code with different cadences: the 30 s diagnostics
    /// write (processCpuPercent) and the 1 s fast sampler
    /// (fastCpuPercent, v0.2.197). A shared baseline would make
    /// each caller measure over the other's interval instead of
    /// its own. minWallSeconds is 1 for the 30 s sampler (a
    /// shorter wall means something is wrong) and 0.5 for the 1 s
    /// sampler (a timer tick can land a hair under 1 s).
    private func cpuPercent(baseline: inout (at: Date, seconds: Double)?, minWallSeconds: Double) -> Double? {
        var info = task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let seconds = Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000
            + Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000
        let now = Date()
        defer { baseline = (at: now, seconds: seconds) }
        guard let prev = baseline else { return nil }
        let wall = now.timeIntervalSince(prev.at)
        guard wall > minWallSeconds else { return nil }
        return max(0, (seconds - prev.seconds) / wall * 100)
    }

    private func processCpuPercent() -> Double? {
        cpuPercent(baseline: &lastProcessCpuSample, minWallSeconds: 1)
    }

    private func fastCpuPercent() -> Double? {
        cpuPercent(baseline: &fastCpuBaseline, minWallSeconds: 0.5)
    }

    /// v0.2.174 (D3): one per-thread CPU snapshot — [thread_id:
    /// cumulative user+system seconds], keyed by the stable
    /// kernel thread_id (THREAD_IDENTIFIER_INFO), not the Mach
    /// port name (task_threads re-allocates names on every
    /// call). Same shape as the former app-side C helper,
    /// re-implemented here in Swift because the extension
    /// target never compiled that file.
    /// Nothing is suspended, so this can run on any queue.
    private func snapshotThreadCpu() -> [UInt64: Double] {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS,
              let list else { return [:] }
        defer {
            for i in 0..<Int(count) {
                mach_port_deallocate(mach_task_self_, list[i])
            }
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list),
                          vm_size_t(count) * vm_size_t(MemoryLayout<thread_t>.size))
        }
        var result: [UInt64: Double] = [:]
        for i in 0..<Int(count) {
            let thread = list[i]
            var idInfo = thread_identifier_info()
            var idCount = mach_msg_type_number_t(MemoryLayout<thread_identifier_info>.size / MemoryLayout<integer_t>.size)
            let idKR = withUnsafeMutablePointer(to: &idInfo) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(idCount)) {
                    thread_info(thread, thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &idCount)
                }
            }
            guard idKR == KERN_SUCCESS else { continue }
            var basic = thread_basic_info()
            var basicCount = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let basicKR = withUnsafeMutablePointer(to: &basic) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) {
                    thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &basicCount)
                }
            }
            guard basicKR == KERN_SUCCESS else { continue }
            let seconds = Double(basic.user_time.seconds) + Double(basic.user_time.microseconds) / 1_000_000
                + Double(basic.system_time.seconds) + Double(basic.system_time.microseconds) / 1_000_000
            result[idInfo.thread_id] = seconds
        }
        return result
    }

    /// v0.2.174 (D3): the hottest threads over the interval
    /// since the last call ("#1234 98%, #5678 12%"), or nil on
    /// the first call. A spinning core thread (e.g. a TUN read
    /// loop on a wrong fd) shows near 100% here while the app
    /// process sits idle — that is the B2 signature.
    private func hottestThreadsText() -> String? {
        let now = snapshotThreadCpu()
        let at = Date()
        defer {
            lastThreadCpuSample = now
            lastThreadCpuSampleAt = at
        }
        guard let prev = lastThreadCpuSample, let prevAt = lastThreadCpuSampleAt, !now.isEmpty else { return nil }
        let wall = at.timeIntervalSince(prevAt)
        guard wall > 1 else { return nil }
        var deltas: [(tid: UInt64, pct: Double)] = []
        for (tid, seconds) in now {
            guard let before = prev[tid] else { continue }
            deltas.append((tid: tid, pct: max(0, (seconds - before) / wall * 100)))
        }
        deltas.sort { $0.pct > $1.pct }
        let top = deltas.prefix(3).filter { $0.pct >= 1 }.map { String(format: "#%llu %.0f%%", $0.tid, $0.pct) }
        guard !top.isEmpty else { return "none >=1%" }
        return top.joined(separator: ", ")
    }

    private static func thermalStateName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    /// v0.2.197 (P1): 1 s fast sampler. Started with the stability
    /// guards, stopped with the tunnel. Each tick samples CPU% +
    /// thermal state synchronously (cheap), then asks core.stats
    /// for the TUN packet counter (tunRxPackets) and combines it
    /// with the traffic totals into per-second rates. A tick is
    /// skipped while the previous sample RPC is still in flight —
    /// a slow reply must not queue RPCs. Runs on coreQueue.
    private func startFastSampler() {
        guard fastSampleTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: coreQueue)
        timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        timer.setEventHandler { [weak self] in self?.fastSampleTick() }
        timer.resume()
        fastSampleTimer = timer
    }

    private func stopFastSampler() {
        fastSampleTimer?.cancel()
        fastSampleTimer = nil
        fastSampleInFlight = false
    }

    private func fastSampleTick() {
        guard session != 0, !isStopping else { return }
        let stateName = Self.thermalStateName(ProcessInfo.processInfo.thermalState)
        if stateName != thermalState {
            thermalState = stateName
            thermalTransitions.append((at: Date(), state: stateName))
            if thermalTransitions.count > 10 {
                thermalTransitions.removeFirst(thermalTransitions.count - 10)
            }
        }
        let cpuPct = fastCpuPercent()
        maybeShedMemoryForWatermark()
        guard !fastSampleInFlight else { return }
        fastSampleInFlight = true
        Task { [weak self] in
            guard let self else { return }
            var tunRx: UInt64?
            if let result = try? await self.sendCoreRequest(method: "core.stats", params: [:], timeoutSeconds: 5),
               let dict = result as? [String: Any],
               let rx = (dict["tunRxPackets"] as? NSNumber)?.uint64Value {
                tunRx = rx
            }
            self.coreQueue.async {
                self.fastSampleInFlight = false
                guard self.session != 0, !self.isStopping else { return }
                self.finishFastSample(cpuPct: cpuPct, tunRxPackets: tunRx)
            }
        }
    }

    /// Combines one tick's CPU% with the packet/byte counters
    /// into per-second rates. A counter that went DOWN means the
    /// TUN runner restarted (fresh counter); that sample's rate
    /// is 0 and the baseline is re-established. A failed
    /// core.stats read leaves the baseline alone, so the next
    /// tick is not inflated by a stale wall.
    private func finishFastSample(cpuPct: Double?, tunRxPackets: UInt64?) {
        let now = Date()
        var rxPerSec = 0.0
        var inPerSec = 0.0
        var outPerSec = 0.0
        if let prev = fastSamplePrev, let tunRxPackets, let totals = lastTrafficTotals {
            let wall = now.timeIntervalSince(prev.at)
            if wall > 0.5 {
                if tunRxPackets >= prev.tunRxPackets {
                    rxPerSec = Double(tunRxPackets - prev.tunRxPackets) / wall
                }
                if totals.totalDown >= prev.totalDown {
                    inPerSec = Double(totals.totalDown - prev.totalDown) / wall
                }
                if totals.totalUp >= prev.totalUp {
                    outPerSec = Double(totals.totalUp - prev.totalUp) / wall
                }
            }
        }
        if let tunRxPackets, let totals = lastTrafficTotals {
            fastSamplePrev = (at: now, tunRxPackets: tunRxPackets, totalUp: totals.totalUp, totalDown: totals.totalDown)
        }
        guard let cpuPct else { return }
        let sample = FastSample(at: now, cpuPct: cpuPct, thermalState: thermalState, tunRxPacketsPerSec: rxPerSec, bytesInPerSec: inPerSec, bytesOutPerSec: outPerSec)
        recentFastSamples.append(sample)
        if recentFastSamples.count > 30 {
            recentFastSamples.removeFirst(recentFastSamples.count - 30)
        }
        if cpuPct > peakFastCpuPct {
            peakFastCpuPct = cpuPct
            peakFastCpuAt = now
            peakFastThermalState = thermalState
        }
    }

    private func writeVPNDiagnostics(stage: String) {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) else { return }
        var record: [String: Any] = [
            "stage": stage,
            "startupId": startupID,
            "pid": ProcessInfo.processInfo.processIdentifier,
            "startedAt": tunnelStartedAt.map { Int64($0.timeIntervalSince1970 * 1000) } as Any,
            "updatedAt": Int64(Date().timeIntervalSince1970 * 1000),
            "packetsIn": packetsIn,
            "packetsOut": packetsOut,
            "packetsDroppedFull": packetsDroppedFull,
            "lastCoreMessageAt": lastCoreMessageAt.map { Int64($0.timeIntervalSince1970 * 1000) } as Any,
            // v0.2.174 (D3): extension health telemetry — the
            // next freeze export must show whether the EXTENSION
            // is spinning. The app log cannot see it: the app
            // process sits at CPU 0–1% while the phone heats.
            // lastRpcReplyAt moves only on a real RPC reply
            // (see handleCoreMessage); pendingRpc is the
            // in-flight request count; adoptedTunFd /
            // tunStartResult say which fd the core reads and
            // whether tun.start really succeeded; the traffic
            // totals are the zero-traffic evidence (packetsIn /
            // packetsOut are dead counters since v0.2.93 and
            // cannot be used); snapshotFlushTimerAlive says
            // whether the snapshot writer is still armed.
            "lastRpcReplyAt": lastRpcReplyAt.map { Int64($0.timeIntervalSince1970 * 1000) } as Any,
            "pendingRpc": pending.count,
            "memoryForwarding": locked { memoryForwarding },
            "bundleVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "bridgeRevision": "ios-mailbox-v1",
            "adoptedTunFd": adoptedTunFd as Any,
            "tunStartResult": tunStartResultText as Any,
            "tunStartAt": tunStartAt.map { Int64($0.timeIntervalSince1970 * 1000) } as Any,
            "lastTrafficTotals": lastTrafficTotals.map { ["totalUp": $0.totalUp, "totalDown": $0.totalDown] } as Any,
            "lastTrafficEventAt": lastTrafficEventAt.map { Int64($0.timeIntervalSince1970 * 1000) } as Any,
            "snapshotFlushTimerAlive": snapshotFlushTimer != nil,
            "zeroTrafficRestartAttempted": zeroTrafficRestartAttempted,
        ]
        // v0.2.174 (D3): extension process CPU% and hottest
        // threads over the interval since the last diagnostics
        // write (nil on the first write — no baseline yet).
        // Locals (not inline `if let`): the running-state history
        // below needs the same values, and each sampler must still
        // run exactly once per write (both update their baselines
        // as a side effect).
        let cpuPct = processCpuPercent()
        let hottest = hottestThreadsText()
        if let cpuPct {
            record["extensionCpuPct"] = cpuPct
        }
        if let hottest {
            record["hottestThreads"] = hottest
        }
        // v0.2.197 (P1): 1 s fast samples + thermal state + packet
        // and byte rates. Only non-nil values are boxed (see the
        // 194 note above) — a nil Optional would make
        // JSONSerialization fail and silently drop the WHOLE
        // diagnostics write. thermalState is a plain String and
        // always present; the peak and the history are omitted
        // until the first fast sample lands.
        record["thermalState"] = thermalState
        if !thermalTransitions.isEmpty {
            record["thermalTransitions"] = thermalTransitions.map { ["at": Int64($0.at.timeIntervalSince1970 * 1000), "state": $0.state] }
        }
        if peakFastCpuPct > 0 {
            record["peakFastCpuPct"] = peakFastCpuPct
            if let peakFastCpuAt { record["peakFastCpuAt"] = Int64(peakFastCpuAt.timeIntervalSince1970 * 1000) }
            if let peakFastThermalState { record["peakFastThermalState"] = peakFastThermalState }
        }
        if let latest = recentFastSamples.last {
            record["tunRxPacketsPerSec"] = latest.tunRxPacketsPerSec
            record["bytesInPerSec"] = latest.bytesInPerSec
            record["bytesOutPerSec"] = latest.bytesOutPerSec
        }
        if !recentFastSamples.isEmpty {
            record["recentFastSamples"] = recentFastSamples.map { sample -> [String: Any] in
                [
                    "at": Int64(sample.at.timeIntervalSince1970 * 1000),
                    "cpuPct": sample.cpuPct,
                    "thermalState": sample.thermalState,
                    "tunRxPacketsPerSec": sample.tunRxPacketsPerSec,
                    "bytesInPerSec": sample.bytesInPerSec,
                    "bytesOutPerSec": sample.bytesOutPerSec,
                ]
            }
        }
        // v0.2.169: resident memory now + peak this run. The
        // extension is killed by the system when it exceeds its
        // memory limit, and the 168 freeze's tunnel died ~30 s
        // after connecting with no cause recorded — the last
        // diagnostics file (refreshed every 30 s) now carries the
        // last memory sample before the death, so a jetsam is
        // visible instead of invisible. Diagnostics only; no
        // tunnel behaviour changes.
        var rssMB: Int?
        if let rss = residentMemoryBytes() {
            peakResidentBytes = max(peakResidentBytes, rss)
            rssMB = Int(rss / 1_048_576)
            record["memoryMB"] = Int(rss / 1_048_576)
            record["peakMemoryMB"] = Int(peakResidentBytes / 1_048_576)
        }
        // v0.2.194: running-state history. Only while running —
        // the "stopped" write must NOT feed the peak (its interval
        // is a partial teardown slice) and must NOT append a
        // snapshot; but it DOES carry the history keys below, so
        // the export after a stop still shows the hot period. The
        // first "running" write has no CPU baseline yet (cpuPct
        // nil) and records nothing.
        if stage == "running", let cpuPct {
            let now = Date()
            if cpuPct > peakExtensionCpuPct {
                peakExtensionCpuPct = cpuPct
                peakExtensionCpuAt = now
                peakHottestThreads = hottest
            }
            runningCpuSnapshots.append((at: now, cpuPct: cpuPct, hottest: hottest, memoryMB: rssMB))
            if runningCpuSnapshots.count > 3 {
                runningCpuSnapshots.removeFirst(runningCpuSnapshots.count - 3)
            }
        }
        // History keys on EVERY write (running and stopped alike):
        // the file is overwritten each time, so omitting them on
        // "stopped" would erase the history at the exact moment
        // the user exports. Omitted entirely when this run never
        // produced a running sample (peak stays 0) — an old file
        // without these keys reads exactly as before.
        if peakExtensionCpuPct > 0 {
            record["peakExtensionCpuPct"] = peakExtensionCpuPct
            record["peakExtensionCpuAt"] = peakExtensionCpuAt.map { Int64($0.timeIntervalSince1970 * 1000) } as Any
            // v0.2.194: only include the hottest-threads string when
            // it exists — hottestThreadsText() is nil on the first
            // call (no baseline), and boxing a nil Optional into
            // the record would make JSONSerialization fail and
            // silently drop the WHOLE diagnostics write.
            if let peakHottestThreads { record["peakHottestThreads"] = peakHottestThreads }
            record["runningSnapshots"] = runningCpuSnapshots.map { snap -> [String: Any] in
                var item: [String: Any] = [
                    "updatedAt": Int64(snap.at.timeIntervalSince1970 * 1000),
                    "extensionCpuPct": snap.cpuPct,
                ]
                if let hottest = snap.hottest { item["hottestThreads"] = hottest }
                if let memoryMB = snap.memoryMB { item["memoryMB"] = memoryMB }
                return item
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: record) else { return }
        try? data.write(to: container.appendingPathComponent("vpn-diagnostics.json"), options: .atomic)
    }

    private func recordStartup(_ stage: String, error: Error? = nil) {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) else { return }
        let detail = error.map { e -> String in
            let ns = e as NSError
            return String("\(ns.localizedDescription) [\(ns.domain):\(ns.code)]".prefix(2048))
        }
        let file = container.appendingPathComponent("vpn-startup.json")
        let previous = (try? Data(contentsOf: file)).flatMap {
            try? JSONDecoder().decode(StartupDiagnosticRecord.self, from: $0)
        }
        // Preserve the last useful stage and error when stopTunnel follows failure.
        let stopDetail: String?
        if stage == "stopped", let previous, previous.id == startupID {
            stopDetail = "停止前阶段：\(previous.stage)；\(previous.detail ?? "无扩展错误详情")；\(detail ?? "")"
        } else {
            stopDetail = detail
        }
        // v0.2.96: carry the boot-step trail forward when this stage
        // belongs to the same run; a new run starts with an empty list.
        let preservedSteps: [String]? = {
            guard let previous, previous.id == startupID else { return [] }
            return previous.steps
        }()
        let record = StartupDiagnosticRecord(id: startupID, stage: stage, detail: stopDetail, date: Date(), steps: preservedSteps)
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// Appends one timestamped boot step to vpn-startup.json's `steps`
    /// list (v0.2.96 zombie-tunnel diagnostics). The line passed in is
    /// "<step>: <detail>"; the "HH:mm:ss.SSS" timestamp is prepended
    /// here so every step line has the same format. The list is capped
    /// at the last 60 lines. If the stored record belongs to another
    /// run (id mismatch) a fresh list is started; the stored stage /
    /// detail are preserved and the date is refreshed to now. Never
    /// throws: a missing or corrupt file, or a write failure, fails
    /// silently so startTunnel is never broken by diagnostics.
    private func appendStartupStep(_ step: String) {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) else { return }
        let file = container.appendingPathComponent("vpn-startup.json")
        guard let previous = (try? Data(contentsOf: file)).flatMap({
            try? JSONDecoder().decode(StartupDiagnosticRecord.self, from: $0)
        }) else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        let line = "\(formatter.string(from: Date())) \(step)"
        var steps = previous.id == startupID ? (previous.steps ?? []) : []
        steps.append(line)
        if steps.count > 60 { steps.removeFirst(steps.count - 60) }
        let record = StartupDiagnosticRecord(
            id: startupID, stage: previous.stage, detail: previous.detail,
            date: Date(), steps: steps)
        guard let data = try? JSONEncoder().encode(record) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// First 8 hex digits of a colon-joined CA fingerprint, the prefix
    /// the app's certificate card and `auth:` log segment show;
    /// `none` for a missing/empty fingerprint.
    private static func fingerprintPrefix(_ fingerprint: String?) -> String {
        let hex = (fingerprint ?? "")
            .replacingOccurrences(of: ":", with: "")
            .uppercased()
        return hex.isEmpty ? "none" : String(hex.prefix(8))
    }

    /// The `ca-fingerprint` the applied overlay pins, if it carries a
    /// mitm section at all.
    private func overlayMitmFingerprint(_ overlay: [String: Any]?) -> String? {
        let mitm = overlay?["mitm"] as? [String: Any]
        return mitm?["ca-fingerprint"] as? String
    }

    /// The fingerprint prefix of the CA this extension Core has
    /// actually loaded from the App Group home, queried from the Core
    /// itself after config.apply (which reloads the pair when the
    /// pinned fingerprint is not the loaded one). `none` when no CA
    /// is generated/readable there, `error` when the query fails.
    private func extensionCaFingerprintPrefix() async -> String {
        do {
            let result = try await sendCoreRequest(
                method: "mitm.certificate", params: [:], timeoutSeconds: 15)
            let certificate = (result as? [String: Any])?["certificate"] as? [String: Any]
            return Self.fingerprintPrefix(certificate?["fingerprint"] as? String)
        } catch {
            return "error"
        }
    }

    // MARK: - MITM module resource retry (P0-1)
    //
    // The core fetches a module's remote resources at config.apply
    // commit (before the tunnel exists) and on a manual
    // mitm.fetchModule — never on tun.start, and never again after
    // a failed first fill. So once tun.start has succeeded, check
    // mitm.moduleStatus at the MitmResourceRetry offsets and
    // re-fetch the in-force modules still missing/failed. Fully
    // asynchronous and bounded: it never blocks startTunnel, and
    // every failure is a startup-step line, never a tunnel error.

    /// Starts the retry loop for the current session, replacing
    /// any loop a previous run left behind. Call only after
    /// tun.start has succeeded.
    private func scheduleMitmResourceRetry() {
        let sessionID = session
        guard sessionID != 0 else { return }
        let generation = locked { () -> Int in
            _mitmFetchRetryGeneration += 1
            _mitmFetchRetryTask?.cancel()
            _mitmFetchRetryTask = nil
            return _mitmFetchRetryGeneration
        }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runMitmResourceRetry(
                generation: generation, sessionID: sessionID)
        }
        // A stop/teardown/new session may have cancelled while the
        // task was being created (generation already moved on):
        // only keep the task if this schedule is still current.
        locked {
            if _mitmFetchRetryGeneration == generation {
                _mitmFetchRetryTask = task
            } else {
                task.cancel()
            }
        }
    }

    /// Cancels the retry loop and invalidates its generation, so
    /// even a round already awaiting an RPC reply stops before
    /// fetching or logging anything further. Called from
    /// stopTunnel, tearDownCore and resetRunState (new session).
    private func cancelMitmResourceRetry() {
        locked {
            _mitmFetchRetryGeneration += 1
            _mitmFetchRetryTask?.cancel()
            _mitmFetchRetryTask = nil
        }
    }

    /// Whether this loop still belongs to the live session: not
    /// cancelled, no stop/teardown/new session since it was
    /// scheduled (generation), and the core session it was
    /// scheduled for is still the open one.
    private func mitmFetchRetryIsCurrent(generation: Int, sessionID: UInt64) -> Bool {
        !Task.isCancelled && session == sessionID
            && locked { _mitmFetchRetryGeneration == generation }
    }

    private func runMitmResourceRetry(generation: Int, sessionID: UInt64) async {
        var lastFetch: [String] = []
        var lastPending: [String] = []
        var previousOffset: TimeInterval = 0
        for (index, offset) in MitmResourceRetry.checkOffsetsSeconds.enumerated() {
            // Offsets are from tun.start; sleep only the gap to
            // the next check. Cancellation (stop/teardown/new
            // session) ends the loop silently — the run it
            // belonged to is over.
            let gap = max(0, offset - previousOffset)
            previousOffset = offset
            do {
                try await Task.sleep(nanoseconds: UInt64(gap * 1_000_000_000))
            } catch {
                return
            }
            guard mitmFetchRetryIsCurrent(generation: generation, sessionID: sessionID) else {
                return
            }
            let round = index + 1
            let assessment: MitmResourceRetry.Assessment
            do {
                let result = try await sendCoreRequest(
                    method: "mitm.moduleStatus", params: [:], timeoutSeconds: 15)
                guard mitmFetchRetryIsCurrent(generation: generation, sessionID: sessionID) else {
                    return
                }
                guard let parsed = MitmResourceRetry.assess(moduleStatusResult: result) else {
                    appendStartupStep("mitm.fetchRetry: round=\(round) status=unparsable")
                    continue
                }
                assessment = parsed
            } catch {
                guard mitmFetchRetryIsCurrent(generation: generation, sessionID: sessionID) else {
                    return
                }
                appendStartupStep(
                    "mitm.fetchRetry: round=\(round) status=error \(String(error.localizedDescription.prefix(200)))")
                continue
            }
            lastFetch = assessment.modulesToFetch
            lastPending = assessment.pendingModules
            appendStartupStep(
                "mitm.fetchRetry: round=\(round) modules=[\(assessment.modulesToFetch.joined(separator: ","))] pending=[\(assessment.pendingModules.joined(separator: ","))]")
            if assessment.isSettled {
                appendStartupStep("mitm.fetchRetry: done ok round=\(round)")
                return
            }
            // Only modules with a missing/failed resource are
            // fetched — never a fetch-all, and never one that is
            // merely still downloading (pending): fetchModule
            // refetches the module's URLs as a set.
            for name in assessment.modulesToFetch {
                guard mitmFetchRetryIsCurrent(generation: generation, sessionID: sessionID) else {
                    return
                }
                do {
                    _ = try await sendCoreRequest(
                        method: "mitm.fetchModule", params: ["name": name],
                        timeoutSeconds: 30)
                } catch {
                    guard mitmFetchRetryIsCurrent(generation: generation, sessionID: sessionID) else {
                        return
                    }
                    appendStartupStep(
                        "mitm.fetchRetry: round=\(round) fetch=\(name) error=\(String(error.localizedDescription.prefix(200)))")
                }
            }
        }
        guard mitmFetchRetryIsCurrent(generation: generation, sessionID: sessionID) else {
            return
        }
        // Rounds exhausted. The last round's fetch (if any) was
        // still issued; whether it landed is visible in the
        // module page status / the next tunnel start's first
        // round, not re-checked here.
        appendStartupStep(
            "mitm.fetchRetry: exhausted modules=[\(lastFetch.joined(separator: ","))] pending=[\(lastPending.joined(separator: ","))]")
    }

    /// Boot counter (v0.2.98): persisted in the App Group container
    /// so a reused extension process is distinguishable from a fresh
    /// one. Incremented once per startTunnel and recorded as a boot
    /// step in vpn-startup.json. Tells the next on-device test
    /// whether a zombie only happens on a reused process (stale
    /// utun fd, Cause 2a) vs a fresh one. Never throws: a missing
    /// container or a write failure yields 0 and startTunnel is
    /// never broken by diagnostics.
    private func nextBootCount() -> Int {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) else { return 0 }
        let file = container.appendingPathComponent("vpn-boot-count")
        let current = (try? String(contentsOf: file, encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
        let next = current + 1
        try? String(next).write(to: file, atomically: true, encoding: .utf8)
        return next
    }

    // MARK: - C callbacks (non-capturing; the provider is passed as context)

    private static let deliverCallback: ConcordIOSDeliver = { context, data, len in
        guard let context, let data, len > 0 else { return false }
        let provider = Unmanaged<PacketTunnelProvider>.fromOpaque(context).takeUnretainedValue()
        // The bytes are valid only during this call: copy before returning.
        let message = Data(bytes: data, count: len)
        provider.coreQueue.async { provider.handleCoreMessage(message) }
        return true
    }

    private static let releaseCallback: ConcordIOSRelease = { context in
        guard let context else { return }
        // Balances the passRetained in startTunnel: the core no longer
        // holds the session, so the provider may deallocate.
        Unmanaged<PacketTunnelProvider>.fromOpaque(context).release()
    }

    // MARK: - Lifecycle

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        // The extension retains itself for the core session's lifetime
        // (released by releaseCallback when the session ends).
        // Adopt the app's startupID when it passed one in
        // startVPNTunnel(options:) (FlClash TunnelStartupDiagnostic:
        // the diagnostic record is correlated by ID, not just by
        // freshness); mint one when it did not.
        if let id = options?["startupID"] as? String, !id.isEmpty {
            startupID = id
        } else {
            startupID = UUID().uuidString
        }
        // A reused extension process keeps the previous run's tables
        // in memory (FlClash clears its runtime at the top of
        // startTunnel): reset them so a stale proxy table or a dead
        // delay-run accumulator cannot leak into this run.
        coreQueue.sync { self.resetRunState() }
        recordStartup("extension-entered")
        appendStartupStep("process.bootCount: \(nextBootCount())")
        appendStartupStep("process.bundleVersion: \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown")")
        appendStartupStep("process.bridgeRevision: ios-mailbox-v1")
        let context = Unmanaged.passRetained(self).toOpaque()
        Task {
            do {
                let boot = try self.resolveBootProfile(options: options)
                appendStartupStep("config.source: \(boot.source)")
                try await self.bootCore(
                    context: context,
                    configURL: boot.configURL,
                    profileOverlay: boot.overlay,
                    selection: boot.selection,
                    bootOptions: boot.options)
                try await self.startRPCMailbox()
                self.recordStartup("running")
                self.postLocalNotification(
                    category: "vpnConnection",
                    title: "FlClash",
                    body: "VPN 已连接"
                )
                completionHandler(nil)
            } catch {
                // Boot failed: tear down whatever got started so a retry
                // starts clean, then report the failure to the system.
                // If a session was opened, closing it fires
                // releaseCallback, which balances the passRetained above;
                // only release here when no session was ever opened,
                // otherwise the retain would be released twice.
                let openedSession = self.session != 0
                self.coreQueue.async { self.tearDownCore() }
                if !openedSession {
                    Unmanaged<PacketTunnelProvider>.fromOpaque(context).release()
                }
                Self.log.error("startTunnel failed: \(error.localizedDescription, privacy: .public)")
                self.recordStartup("startup-failed", error: error)
                self.postLocalNotification(
                    category: "vpnError",
                    title: "FlClash 启动失败",
                    body: error.localizedDescription
                )
                completionHandler(error)
            }
        }
    }

    private func startRPCMailbox() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            coreQueue.async {
                do {
                    guard let container = FileManager.default.containerURL(
                        forSecurityApplicationGroupIdentifier: self.appGroupID) else {
                        throw CoreRPCMailbox.Failure.notReady
                    }
                    let mailbox = CoreRPCMailbox.Server(container: container, queue: self.coreQueue,
                        deadlineHandler: { [weak self] payload, nonce, generation, deadline, reply in
                            guard let self else { reply(nil); return }
                            self.handleCoreAppMessage(payload, completionHandler: reply,
                                mailboxNonce: nonce, mailboxGeneration: generation, mailboxDeadline: deadline)
                        }, cancelHandler: { [weak self] id, nonce in
                            guard let self, self.rpcMailbox?.session == nonce else { return }
                            // Only known, never-reused mapped ids can cross a
                            // revoked lease. This is cleanup, not a mutation.
                            if let extID = self.takeForwardedID(appID: id) {
                                self.sendCoreNotification(method: "$/cancel", params: ["id": extID])
                            } else { self.rememberMailboxCancellation(id) }
                        })
                    try mailbox.start()
                    self.rpcMailbox = mailbox
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Clears the per-run in-memory tables before a (re)start, so a
    /// reused extension process never serves the previous run's
    /// proxy table, connections, buffers or delay-run state.
    /// Called at the top of startTunnel (FlClash clears its runtime
    /// there too); tearDownCore already closes the channel/session.
    private func resetRunState() {
        // P0-1: a new session must not inherit the previous run's
        // resource retry loop (generation bump + cancel).
        cancelMitmResourceRetry()
        rpcMailbox?.stop()
        rpcMailbox = nil
        locked { cancelledMailboxIDs.removeAll(); mailboxCancellationOverflowUntil = 0 }
        proxyOrder = []
        proxyGroups = []
        proxyNodes = []
        connectionTable.removeAll()
        endedBuffer.removeAll()
        logBuffer.removeAll()
        dnsBuffer.removeAll()
        eventBuffer.removeAll()
        delayRun = nil
        clearFrameQueue()
        lastCoreMessageAt = nil
        locked { memoryForwarding = ["method": "core.stats"] }
        watchdogFailures = 0
        packetsIn = 0
        packetsOut = 0
        packetsDroppedFull = 0
        // Config B1: a new run gets a fresh runner and a fresh
        // fingerprint baseline; a previous run's restart-needed flag
        // must not survive into it.
        channelTunFingerprint = nil
        clearTunRestartNeeded()
        // Snapshot coalescing (v0.2.101, Issue 3): a timer from
        // the previous run in this reused process must not fire
        // into the new run's tables, and flushes are live again.
        snapshotFlushTimer?.cancel()
        snapshotFlushTimer = nil
        pendingSnapshotFlushes.removeAll()
        snapshotFlushEnabled = true
        // v0.2.197 (P1): a new run gets fresh fast-sampler state;
        // a previous run's peak / samples / thermal history must
        // not survive into it.
        stopFastSampler()
        fastCpuBaseline = nil
        fastSamplePrev = nil
        recentFastSamples.removeAll()
        peakFastCpuPct = 0
        peakFastCpuAt = nil
        peakFastThermalState = nil
        thermalState = "nominal"
        thermalTransitions.removeAll()
        lastMemoryShedAt = nil
    }

    /// What one start boots from, and where it came from (for the startup diagnostic).
    private struct BootProfile {
        let configURL: URL
        let overlay: [String: Any]?
        let selection: [String: String]
        let options: [String: Any]?
        let source: String
    }

    /// Resolves the profile this start boots from — MuYu's startTunnel
    /// fallback chain, adapted to this extension (which has no
    /// NECoreBridge quickSetup and no saved protocol configuration):
    ///   1. the profile forwarded in the start options, staged to the
    ///      extension home with its setupParams (base.path rewritten to
    ///      the staged file);
    ///   2. the previous start's staging, when the options carry no
    ///      profile (a start before the first setup sync, or a transiently
    ///      unreadable profile file) — the last-good config, not a fresh
    ///      minimal one;
    ///   3. nothing: throw .noConfig and fail loudly, so a tunnel with no
    ///      proxies can never come up silently again.
    private func resolveBootProfile(
        options: [String: NSObject]?
    ) throws -> BootProfile {
        if let forwarded = loadForwardedConfig(from: options) {
            return forwarded
        }
        // An explicit profile belongs to this start attempt. If staging it
        // fails, do not silently route traffic using a different subscription.
        if options?["profile"] != nil {
            throw TunnelSetupError.rpcFailed("无法保存本次启动的订阅配置，请检查 config.forwarded / config.stage 启动步骤")
        }
        if let staged = stagedBootProfile() {
            return staged
        }
        appendStartupStep("config.staged: no usable cached profile")
        throw TunnelSetupError.noConfig
    }

    /// Stages the profile forwarded in the start options (MuYu
    /// PacketTunnelSharedStateStore.loadForwardedConfig). The extension
    /// does not use the forwarded vpnOptions — its network settings come
    /// from tunnel.json — so only setupParams is required.
    private func loadForwardedConfig(
        from options: [String: NSObject]?
    ) -> BootProfile? {
        guard let options else {
            appendStartupStep("config.forwarded: start options missing")
            return nil
        }
        guard let setupParamsString = options["setupParams"] as? String,
              let setupParamsData = setupParamsString.data(using: .utf8) else {
            appendStartupStep("config.forwarded: setupParams missing")
            return nil
        }
        guard let profile = options["profile"] as? String,
              !profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            appendStartupStep("config.forwarded: profile missing or empty")
            return nil
        }
        guard let staged = stageForwardedProfile(
            profile,
            setupParamsData: setupParamsData
        ) else {
            return nil
        }
        return BootProfile(
            configURL: staged.configURL,
            overlay: staged.overlay,
            selection: staged.selection,
            options: staged.options,
            source: "forwarded")
    }

    /// Writes the forwarded profile YAML to the extension home and the
    /// setupParams (base.path rewritten to the staged file) beside it, so
    /// the next start can fall back to exactly this boot (MuYu
    /// stageForwardedProfile). Returns the staged URL and the base
    /// overlay, or nil when the setupParams cannot be parsed or the
    /// staged files cannot be written.
    private func stageForwardedProfile(
        _ profile: String,
        setupParamsData: Data
    ) -> (configURL: URL, overlay: [String: Any]?, selection: [String: String], options: [String: Any]?)? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID),
              var setupJson = try? JSONSerialization.jsonObject(
                with: setupParamsData
              ) as? [String: Any],
              var base = setupJson["base"] as? [String: Any],
              base["path"] is String
        else {
            appendStartupStep("config.stage: failed (setupParams unparsable)")
            return nil
        }
        let configURL = container.appendingPathComponent(tunnelProfileFileName)
        do {
            try profile.write(to: configURL, atomically: true, encoding: .utf8)
        } catch {
            appendStartupStep(
                "config.stage: failed (profile write: \(error.localizedDescription))")
            return nil
        }
        base["path"] = configURL.path
        setupJson["base"] = base
        let setupURL = container.appendingPathComponent(tunnelProfileSetupFileName)
        do {
            let out = try JSONSerialization.data(withJSONObject: setupJson)
            try out.write(to: setupURL, options: .atomic)
        } catch {
            appendStartupStep(
                "config.stage: failed (setup write: \(error.localizedDescription))")
            return nil
        }
        let setup = TunnelBootSetup(setup: setupJson)
        return (configURL: configURL, overlay: setup.overlay, selection: setup.selection, options: setup.options)
    }

    /// The previous start's staging: the setupParams it arrived with
    /// (base.path already rewritten to the staged file) plus the staged
    /// profile itself. Nil when either file is missing or unparsable, or
    /// the staged profile is empty.
    private func stagedBootProfile() -> BootProfile? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID),
              let setupData = try? Data(contentsOf: container.appendingPathComponent(tunnelProfileSetupFileName)),
              let setupJson = try? JSONSerialization.jsonObject(with: setupData) as? [String: Any],
              let base = setupJson["base"] as? [String: Any],
              let path = base["path"] as? String,
              !path.isEmpty
        else {
            return nil
        }
        let configURL = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: configURL.path),
              let profile = try? String(contentsOf: configURL, encoding: .utf8),
              !profile.isEmpty
        else {
            return nil
        }
        let setup = TunnelBootSetup(setup: setupJson)
        return BootProfile(
            configURL: configURL,
            overlay: setup.overlay,
            selection: setup.selection,
            options: setup.options,
            source: "staged")
    }

    /// The setup overlay staged beside the profile, for rebuilding
    /// the assembled file a forwarded apply names.
    private func stagedSetupOverlay(container: URL?) -> [String: Any]? {
        guard let container,
              let data = try? Data(contentsOf: container.appendingPathComponent(tunnelProfileSetupFileName)),
              let setup = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return TunnelBootSetup(setup: setup).overlay
    }

    private func bootCore(
        context: UnsafeMutableRawPointer,
        configURL: URL,
        profileOverlay: [String: Any]?,
        selection: [String: String],
        bootOptions: [String: Any]? = nil
    ) async throws {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) else {
            throw TunnelSetupError.noAppGroup
        }
        recordStartup("configuration")

        // Pre-seed the geo databases (GeoSeed) before config.apply:
        // config.apply compiles the profile's GEOIP,CN,DIRECT rule,
        // and a missing geoip.metadb makes the core download it over
        // its own TLS client (rustls) — which rejects the campus
        // network's MITM certificate ("can't download MMDB: ...
        // UnknownIssuer", v0.2.33 in the in-app core). The extension
        // core runs the SAME config.apply against the SAME rule, so
        // it hits the same download and the same failure whenever
        // the file is missing — here it fails startTunnel outright
        // (no compiled route program, no tunnel), so this is one of
        // the VPN-won't-start causes, not the v0.2.31 "tunnel up but
        // traffic goes direct" report (there the tunnel showed as
        // running, so config.apply must have succeeded that time).
        // URLSession uses the iOS system trust store, so the same
        // file downloads here where the core's cannot, and a present
        // file makes the core skip its download entirely. Best-effort
        // and bounded (30 s per file): if files are still missing,
        // config.apply below fails with the core's own error,
        // recorded in the startup diagnostic as before. The app seeds
        // this same container from AppCore.ensureStarted too, so a
        // user who delay-tests first never pays the download at VPN
        // start. No TLS verification is disabled anywhere.
        let geoStart = Date()
        let seed = await GeoSeed.ensureGeoFiles(
            in: container,
            perFileTimeout: 6,
            skipFiles: ["ASN.mmdb"]
        )
        let geoMs = Int(Date().timeIntervalSince(geoStart) * 1000)
        appendStartupStep(
            "geo.seed: \(geoMs)ms seeded=[\(seed.seeded.joined(separator: ","))] present=[\(seed.alreadyPresent.joined(separator: ","))] skipped=[\(seed.skippedByCooldown.joined(separator: ","))] failed=[\(seed.failures.map(\.file).joined(separator: ","))]"
        )
        Self.log.info("geo seed: seeded \(seed.seeded.joined(separator: ","), privacy: .public), present \(seed.alreadyPresent.joined(separator: ","), privacy: .public), failed \(seed.failures.map(\.file).joined(separator: ","), privacy: .public)")

        guard concord_ios_start() == 0 else {
            appendStartupStep("concord_ios_start: failed, non-zero")
            throw TunnelSetupError.coreStartFailed
        }
        appendStartupStep("concord_ios_start: ok")
        let sessionID = concord_ios_open_session(
            Self.deliverCallback, context, Self.releaseCallback)
        guard sessionID != 0 else {
            throw TunnelSetupError.sessionFailed
        }
        session = sessionID
        Self.log.info("core session opened: \(sessionID)")

        // core.hello (protocol 1 = concord-proto PROTOCOL_VERSION).
        _ = try await sendCoreRequest(method: "core.hello", params: [
            "protocol": ["min": 1, "max": 1],
            "client": ["name": "concord-ios", "version": "0.2.0"],
        ], timeoutSeconds: 60)
        _ = try await sendCoreRequest(method: "core.init", params: [
            "home": container.path,
        ], timeoutSeconds: 60)

        // config.apply: the profile path is absolute (the staged file in
        // the App Group container) and its overlay is the built config
        // the Core merges over it — the same pair the in-app Core applies
        // (Core.setupConfig). Without the overlay a subscription profile
        // would apply raw, losing the built mitm / providers / rules.
        // The MITM + DNS overlays come from mitm.json / dns.json when the
        // user configured them in the app (see header comment).
        // Merge any legacy shared-file overrides on top of the forwarded
        // overlay (preserving Flutter's built mitm / dns / rules / hosts /
        // sniffer / mixed-port when no legacy files exist), and fold the
        // legacy mitm.json capture flag into the options only when
        // present, keeping Flutter's forwarded options otherwise.
        let legacyCapture = (readSharedJSON(name: mitmFileName)?["capture"] as? Bool)
        // Concord 7305c410 removed recipes: assemble the whole config
        // here (Dart's built overlay + legacy fragments) and apply
        // the file whole. No overlay forwarded: the staged profile
        // applies as-is.
        let assembled = TunnelBootSetup.assemble(
            overlay: profileOverlay,
            legacy: buildApplyOverlay(),
            homePath: container.path)
        var applyURL = configURL
        if !assembled.isEmpty {
            applyURL = try TunnelBootSetup.writeAssembled(assembled, in: container)
        }
        var applyOptions = bootOptions
        if let legacyCapture {
            var options = applyOptions ?? [:]
            options["mitmCapture"] = legacyCapture
            applyOptions = options
        }
        let applyParams = TunnelBootSetup.applyParams(
            configURL: applyURL,
            selection: selection,
            options: applyOptions)
        let overlay = assembled.isEmpty ? profileOverlay : assembled
        do {
            _ = try await sendCoreRequest(method: "config.apply", params: applyParams, timeoutSeconds: 60)
            appendStartupStep("config.apply: ok")
        } catch {
            appendStartupStep("config.apply: failed: \(error)")
            throw error
        }
        // Compute overlay CA fingerprint prefix now (pure in-memory); the
        // extension-side `mitm.certificate` RPC is deferred until after the
        // tunnel is up so a ~600ms diagnostic query does not delay VPN start.
        let overlayMitmFp = Self.fingerprintPrefix(overlayMitmFingerprint(overlay))
        // The rest of the authority the applied params carry, from the
        // final params themselves (after the legacy merge): enable /
        // decrypt-tls / hostname exclusions and order / the
        // mitmTrustedCa option. Matching CA fingerprints with no
        // decryption leaves exactly these gates, and none of them is
        // visible from the app side.
        appendStartupStep("mitm.overlay: \(TunnelBootSetup.mitmApplySummary(overlay: overlay, options: applyOptions))")
        do {
            _ = try await sendCoreRequest(method: "engine.start", params: [:], timeoutSeconds: 60)
            appendStartupStep("engine.start: ok")
        } catch {
            appendStartupStep("engine.start: failed: \(error)")
            throw error
        }
        recordStartup("core-configured")

        // General settings saved in the app (general.json) are patched
        // in once at startup, so they take effect on the next VPN start
        // without the user tapping "apply". A failure here must not fail
        // the tunnel: the settings can still be applied live later.
        // Kept for the B1 fingerprint below: the patch's ipv6 is part
        // of the core's (tun, tun_inet4, ipv6) triple.
        var startupPatchParams: [String: Any]?
        if let general = readSharedJSON(name: generalSettingsFileName), !general.isEmpty {
            do {
                // General overrides for the keys that also travel via
                // config.patch (ipv6, unified-delay, tcp-concurrent):
                // fold them into this patch, or it would clobber the
                // overlay values applied above.
                var patch = general
                // v0.2.190: ConfigPatchParams wire keys are camelCase
                // (the core's dto! macro applies serde(rename_all =
                // "camelCase"); snake_case keys are silently
                // ignored). Accept general.json files written
                // pre-190 with snake_case keys by renaming them —
                // but never overwrite a camelCase value that is
                // already present. The app migrates the file on
                // launch too (SettingsStore
                // .migrateGeneralPatchKeysToCamelCase); this repair
                // covers a file the migration has not rewritten
                // yet.
                for (snake, camel) in ["log_level": "logLevel", "mixed_port": "mixedPort",
                                       "allow_lan": "allowLan", "tcp_concurrent": "tcpConcurrent",
                                       "unified_delay": "unifiedDelay",
                                       "external_controller": "externalController"] {
                    if let legacy = patch.removeValue(forKey: snake), patch[camel] == nil {
                        patch[camel] = legacy
                    }
                }
                if let overrides = effectiveTopLevelOverrides(section: "general") {
                    for (key, wire) in ["ipv6": "ipv6", "unified-delay": "unifiedDelay", "tcp-concurrent": "tcpConcurrent"] {
                        if let value = overrides[key] {
                            patch[wire] = value
                        }
                    }
                }
                _ = try await sendCoreRequest(method: "config.patch", params: patch, timeoutSeconds: 60)
                // Only record the patch in the B1 fingerprint once
                // it actually applied: if it failed, a later live
                // patch of the same values is a real change and must
                // re-start the runner instead of being missed.
                startupPatchParams = patch
            } catch {
                Self.log.error("startup config.patch failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        // Apply scalar general settings (mixed-port, mode, log-level, etc.)
        // from Flutter's forwarded profileOverlay / shared-state.json at boot
        // so mixed-port is already listening before Dart attaches (avoids the
        // "混合端口不能是 0，已恢复为 7890" banner on every VPN start).
        let sharedVpnOptions = readSharedJSON(name: "shared-state.json")?["vpnOptions"] as? [String: Any]
        let fallbackMixedPort = (sharedVpnOptions?["port"] as? NSNumber)?.intValue
        let bootGeneralPatch = TunnelBootSetup.bootGeneralPatch(
            overlay: profileOverlay, fallbackMixedPort: fallbackMixedPort)
        do {
            _ = try await sendCoreRequest(
                method: "config.patch",
                params: bootGeneralPatch,
                timeoutSeconds: 15)
            let mixedPort = (bootGeneralPatch["mixedPort"] as? Int) ?? 0
            appendStartupStep("boot general: ok (mixedPort=\(mixedPort))")
        } catch {
            Self.log.error("boot general config.patch failed: \(error.localizedDescription, privacy: .public)")
            appendStartupStep("boot general: failed: \(error)")
        }

        // v0.2.128 item 2: enable the core's HTTP controller on the
        // loopback (127.0.0.1:9090) so the app can run the VPN-on
        // delay test over plain HTTP. The app<->extension JSON-RPC
        // channel is dead (TunnelError code 4), so delay.test cannot
        // travel over it; the controller is the working channel.
        // bins/ios spawns concord_controller::serve, and the host
        // owns the controller, so the profile's external-controller
        // is ignored — the address + secret must arrive here via
        // config.patch (api.json ConfigPatchParams:
        // externalController, secret; camelCase via the dto! macro).
        // The secret is the dedicated random one in the App Group
        // file tunnel-controller.json (NOT SettingsStore's
        // externalControllerSecret — that key belongs to the user's
        // own controller and must not be overwritten). Failure here
        // must not fail the tunnel: the delay test then falls back
        // to the old RPC path and surfaces its error.
        do {
            let secret = tunnelControllerSecret()
            _ = try await sendCoreRequest(
                method: "config.patch",
                params: ["externalController": "127.0.0.1:9090", "secret": secret],
                timeoutSeconds: 15)
            appendStartupStep("tunnel controller: ok (127.0.0.1:9090)")
        } catch {
            Self.log.error("tunnel controller config.patch failed: \(error.localizedDescription, privacy: .public)")
            appendStartupStep("tunnel controller: failed: \(error)")
        }

        // Trial v0.2.93: real-utun-fd data plane (MuYu's path), NOT the
        // packet channel (Option B). The packet-channel bridge (patch 02
        // ChannelDevice + Swift pump) does not deliver packets to the
        // tunnel core (empty core log, stale snapshot, DNS "no IP found"
        // even after the 198.18.0.2 fix), so this trial recovers the
        // real utun fd and hands it to the core's native Inherited TUN
        // path. The Swift packet pump was removed in v0.2.144 (never
        // invoked since trial v0.2.93); the old path is preserved in
        // the backup tree (concord-ios-ui-0.2.92-backup-packet-channel).
        // TUN must be enabled first: on iOS it is the only data plane,
        // and a disabled TUN fails the tunnel before any channel exists.
        let tun = readTunnelSettings(container: container)
        appendStartupStep("readTunnelSettings: enabled=\(tun.enabled), mtu=\(tun.mtu), stack=\(tun.stack)")
        guard tun.enabled else {
            appendStartupStep("readTunnelSettings: tun disabled")
            throw TunnelSetupError.tunDisabled
        }
        // MuYu's order: the utun interface only exists once the tunnel
        // network settings are applied, so setTunnelNetworkSettings
        // runs BEFORE the fd scan and tun.start below.
        // Tunnel interface: the system owns routing; the core must not
        // install routes (upstream: Os::Other -> NullBackend on iOS).
        // IPv6 is configured from tunnel.json when the user enabled it
        // in Settings: the same address the core got in tun.start, plus
        // the IPv6 default route, so IPv6 traffic enters the tunnel
        // instead of bypassing it.
        // tunnelRemoteAddress / IPv4 mask match FlClash
        // (PacketTunnelNetworkConfiguration): the remote address is a
        // dummy 127.0.0.1 and the interface is a /30 (198.18.0.1,
        // with 198.18.0.2 as the DNS address inside the same /30).
        // Our previous values (remote = the interface address itself,
        // mask /16) are not known to fail a start, but there is no
        // reason to differ from upstream here.
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.mtu = NSNumber(value: tun.mtu)
        var ipv4 = NEIPv4Settings(addresses: [tunnelAddress], subnetMasks: ["255.255.255.252"])
        // Included routes from tunnel.json "route-address" (FlClash
        // Network page "路由地址"): when the user named routes, only
        // those go through the tunnel; empty still means the default
        // route. Malformed entries are skipped, like the excluded
        // routes below. IPv6 entries only apply when the IPv6
        // interface itself is on (see the tun.ipv6 block below).
        var includedV4: [NEIPv4Route] = []
        var includedV6: [NEIPv6Route] = []
        for cidr in tun.routeAddress {
            let route = excludedRoute(from: cidr)
            if let v4 = route.v4 { includedV4.append(v4) }
            if let v6 = route.v6 { includedV6.append(v6) }
        }
        let loopbackV4 = tun.loopbackAddress.flatMap { ipv4ToUInt32($0) != nil ? $0 : nil }
        if let loopback = loopbackV4, !includedV4.isEmpty {
            includedV4.append(NEIPv4Route(destinationAddress: loopback, subnetMask: "255.255.255.255"))
        }
        ipv4.includedRoutes = includedV4.isEmpty ? [NEIPv4Route.default()] : includedV4
        // Local network settings (FlClash: 本地网络设置）: excluded
        // routes bypass the tunnel — the standard private ranges when
        // bypass-private-route is on, plus the user's list.
        var excludedV4: [NEIPv4Route] = []
        var excludedV6: [NEIPv6Route] = []
        var excludeCIDRs = tun.routeExcludeAddress
        if tun.bypassPrivateRoute {
            excludeCIDRs += ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"]
        }
        if let loopback = loopbackV4 {
            excludeCIDRs = subtractIPv4Host(loopback, from: excludeCIDRs)
        }
        for cidr in excludeCIDRs {
            let route = excludedRoute(from: cidr)
            if let v4 = route.v4 { excludedV4.append(v4) }
            if let v6 = route.v6 { excludedV6.append(v6) }
        }
        if !excludedV4.isEmpty { ipv4.excludedRoutes = excludedV4 }
        settings.ipv4Settings = ipv4
        if tun.ipv6 {
            let parts = tun.ipv6Address.split(separator: "/")
            if parts.count == 2, let prefixLength = Int(parts[1]) {
                let ipv6 = NEIPv6Settings(
                    addresses: [String(parts[0])],
                    networkPrefixLengths: [NSNumber(value: prefixLength)])
                ipv6.includedRoutes = includedV6.isEmpty ? [NEIPv6Route.default()] : includedV6
                if !excludedV6.isEmpty { ipv6.excludedRoutes = excludedV6 }
                settings.ipv6Settings = ipv6
            }
        }
        // DNS hijacking off (FlClash: DNS 劫持）: leave the system DNS
        // alone — the tunnel sets no DNS servers.
        if tun.dnsHijack {
            settings.dnsSettings = NEDNSSettings(servers: tun.dns)
        }
        // Snapshot the utun fds that already exist BEFORE the new
        // interface is created: in a reused extension process the
        // previous session's fd is still open, and the scan below
        // must not pick it over the new one.
        let staleFds = utunFileDescriptors()
        recordStartup("network-settings")
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.setTunnelNetworkSettings(settings) { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
            appendStartupStep("setTunnelNetworkSettings: ok")
        } catch {
            appendStartupStep("setTunnelNetworkSettings: failed: \(error)")
            throw error
        }
        // The utun fd only exists once the settings above are applied.
        // Prefer a fd that appeared with this boot (not in the
        // pre-settings snapshot): in a reused process the old fd is
        // still open and lower-numbered, so the plain first-match
        // scan would adopt the stale one. Fd numbers are allocated
        // lowest-free-first, so the newest fd is the highest.
        let currentFds = utunFileDescriptors()
        let newFds = currentFds.subtracting(staleFds)
        guard let tunFd = newFds.max() ?? currentFds.max() else {
            appendStartupStep("tunnelFileDescriptor: nil (stale=\(staleFds.sorted()), current=\(currentFds.sorted()))")
            throw TunnelSetupError.tunFdNotFound
        }
        appendStartupStep("tunnelFileDescriptor: fd=\(tunFd) (stale=\(staleFds.sorted()), current=\(currentFds.sorted()))")
        Self.log.info("tunnel fd: \(tunFd, privacy: .public)")
        // v0.1.17 (F1): hand the core a dup of the scanned fd and
        // keep the original in this process (see adoptDup(of:)), so
        // a later runner rebuild can dup it again after the core
        // closed the first dup with its runner. The raw adopt is
        // the pre-0.1.17 behaviour and stays as the fallback for a
        // failed dup only — boot must not fail for this.
        let dupHandle = adoptDup(of: tunFd)
        if dupHandle != nil {
            keptTunFd = tunFd
        }
        let handle = dupHandle ?? concord_ios_adopt_fd(tunFd)
        guard handle != 0 else {
            appendStartupStep("concord_ios_adopt_fd: returned 0")
            throw TunnelSetupError.tunAdoptFailed
        }
        // v0.2.174 (D3): which fd the core is reading.
        adoptedTunFd = tunFd
        appendStartupStep("concord_ios_adopt_fd: handle=\(handle)")
        let tunParams = tunStartParams(handle: handle, tun: tun)
        recordStartup("tun-start")
        // sendCoreRequest throws on a JSON-RPC error; capture the
        // result so a tun.start success is explicit, not discarded
        // with `_ =` (the old code's silent-continue hid failures).
        let tunStartResult: Any
        do {
            tunStartResult = try await sendCoreRequest(method: "tun.start", params: tunParams, timeoutSeconds: 60)
            appendStartupStep("tun.start: ok: \(String(String(describing: tunStartResult).prefix(200)))")
        } catch {
            appendStartupStep("tun.start: failed: \(error)")
            throw error
        }
        // v0.2.174 (D3/F3): record what tun.start returned and
        // when the data plane started; a reused extension process
        // must not carry the previous run's traffic totals into
        // the zero-traffic check.
        tunStartResultText = String(String(describing: tunStartResult).prefix(200))
        tunStartAt = Date()
        // P0-1: the data plane is up, so the extension core can
        // now actually reach module resource URLs. Schedule the
        // bounded missing/failed resource retry (async; the first
        // check is seconds out and nothing here awaits it). If
        // the rest of boot still fails, tearDownCore cancels it.
        scheduleMitmResourceRetry()
        zeroTrafficRestartAttempted = false
        lastTrafficTotals = nil
        lastTrafficEventAt = nil
        // v0.2.189 (G36): traffic.reset once per tunnel start —
        // the core's cumulative traffic counters survive a
        // tunnel restart inside a reused extension process, so
        // without this the app would carry the previous run's
        // totals into the new session (its day-total delta and
        // the Dashboard's "today" would start from the old
        // counters). Best-effort: a failed reset must not fail
        // the tunnel — the app's maintainDailyHistory drops a
        // negative delta anyway.
        do {
            _ = try await sendCoreRequest(method: "traffic.reset", params: [:], timeoutSeconds: 15)
            appendStartupStep("traffic.reset: ok")
        } catch {
            appendStartupStep("traffic.reset: failed (non-fatal): \(error)")
        }
        Self.log.info("tun.start ok: \(String(describing: tunStartResult), privacy: .public)")
        // Config B1: the runner this tun.start created is the
        // baseline — a later live apply/patch that moves the triple
        // kills it, and the fingerprint tells the re-start check
        // what "unchanged" looks like.
        channelTunFingerprint = tunTripleFingerprint(overlay: overlay, patchParams: startupPatchParams)
        clearTunRestartNeeded()

        do {
            try await subscribeToStreams()
            appendStartupStep("subscribeToStreams: ok")
        } catch {
            appendStartupStep("subscribeToStreams: failed: \(error)")
            throw error
        }
        // The core reads/writes the utun fd directly (Inherited
        // path); there is no Swift packet pump (removed in v0.2.144).
        startStabilityGuards()
        tunnelStartedAt = Date()
        // v0.2.194: a new run starts with a clean diagnostics
        // history — the extension process can survive a stop, so
        // without this the previous run's peak would pollute the
        // new run's file. (peakResidentBytes keeps its existing
        // behaviour and is intentionally not touched here.)
        peakExtensionCpuPct = 0
        peakExtensionCpuAt = nil
        peakHottestThreads = nil
        runningCpuSnapshots = []
        writeVPNDiagnostics(stage: "running")
        Task { [weak self] in
            guard let self else { return }
            let extFp = await self.extensionCaFingerprintPrefix()
            self.appendStartupStep("mitm.ca: overlay=\(overlayMitmFp), ext=\(extFp)")
        }
        Self.log.info("tunnel up: fd \(tunFd, privacy: .public), handle \(handle), stack \(tun.stack, privacy: .public), mtu \(tun.mtu)")
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        isStopping = true
        // P0-1: no resource retry round may fetch or log past stop.
        cancelMitmResourceRetry()
        if reason != .userInitiated && reason != .none && reason != .superceded {
            postLocalNotification(
                category: "vpnError",
                title: "FlClash VPN 意外断开",
                body: "系统停止原因代码：\(reason.rawValue)"
            )
        } else {
            postLocalNotification(
                category: "vpnConnection",
                title: "FlClash",
                body: "VPN 已断开"
            )
        }
        let stopError = NSError(domain: "NEProviderStopReason", code: reason.rawValue,
                                userInfo: [NSLocalizedDescriptionKey: "系统停止原因：\(reason.rawValue)"])
        recordStartup("stopped", error: stopError)
        writeVPNDiagnostics(stage: "stopped")
        // Snapshot coalescing (v0.2.101, Issue 3): stop flushes
        // BEFORE the snapshots are dropped below — a flush queued
        // at stop time must not resurrect logs/dns after B8 deleted
        // them. The timer is cancelled like watchdogTimer; the
        // flag covers a handler already queued on coreQueue.
        snapshotFlushTimer?.cancel()
        snapshotFlushTimer = nil
        snapshotFlushEnabled = false
        // Interface B8 (stop-part): drop the stale snapshots now,
        // while the files still belong to this run — the app must
        // never read last-round logs / DNS / route / engine data as
        // if it were current after the tunnel stops.
        deleteStaleSnapshots()
        // Long-run stability guards (Batch F): stop them here; the
        // watchdog must not fire while the tunnel is tearing down.
        watchdogTimer?.cancel()
        watchdogTimer = nil
        stopFastSampler()
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        coreQueue.async {
            // Await tun.stop so the old runner tears down and closes
            // its dup of the utun fd before the session closes (the
            // fd this process kept is closed in tearDownCore —
            // v0.1.17 F1; before the dup change the runner owned
            // the scanned fd itself): the old fire-and-forget stop
            // left the fd open, and the next boot in this reused
            // process adopted the stale fd. Bounded at 5 s; on
            // timeout the teardown proceeds anyway. engine.stop
            // stays fire-and-forget.
            Task {
                if self.session != 0 {
                    do {
                        _ = try await self.sendCoreRequest(method: "tun.stop", params: [:], timeoutSeconds: 5)
                        Self.log.info("tun.stop ok")
                    } catch {
                        Self.log.info("tun.stop await failed: \(error, privacy: .public)")
                    }
                    self.sendCoreNotification(method: "engine.stop", params: [:])
                }
                self.coreQueue.async {
                    Self.log.info(
                        "tunnel stopping (reason \(reason.rawValue)): in \(self.packetsIn) out \(self.packetsOut) dropped-full \(self.packetsDroppedFull)")
                    self.tearDownCore()
                    completionHandler()
                }
            }
        }
    }

    /// Must be called on coreQueue (all callers dispatch there):
    /// `pending` / `subscriptions` are only touched on that queue.
    private func tearDownCore() {
        // P0-1: the session is going away; its retry loop goes too.
        cancelMitmResourceRetry()
        rpcMailbox?.stop()
        rpcMailbox = nil
        locked { cancelledMailboxIDs.removeAll(); mailboxCancellationOverflowUntil = 0 }
        if session != 0 {
            concord_ios_close_session(session)
            session = 0
        }
        if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            CoreRPCMailbox(container: container).cleanupProfiles(nonce: nil, stopping: true)
        }
        for (_, request) in pending {
            request.continuation.resume(throwing: TunnelSetupError.rpcFailed("核心会话已关闭"))
        }
        pending.removeAll()
        subscriptions.removeAll()
        delayRun = nil
        // v0.1.17 (F4): the extIDs die with this session; a stale
        // mapping must never translate a cancel in the next run.
        clearForwardedIDs()
        // v0.1.17 (F1): close the utun fd this process kept (the
        // core only ever owned dups of it — see adoptDup(of:)), so
        // a reused extension process does not carry one open utun
        // fd per run. Nil when the core adopted the original
        // itself at boot: then it was the core's to close.
        if let kept = keptTunFd {
            close(kept)
            keptTunFd = nil
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    override func wake() {
    }

    // MARK: - App -> extension commands (sendProviderMessage)

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        coreQueue.async { self.handleCoreAppMessage(messageData, completionHandler: completionHandler) }
    }

    /// All checks and associated state changes run on coreQueue. A deadline
    /// failure is transport-uncertain: an earlier send may already have run.
    private func validateMailboxRequest(_ nonce: UUID?, _ generation: UUID?, _ deadline: TimeInterval?) throws {
        guard let nonce else { return }
        guard let deadline, deadline.isFinite, deadline > Date().timeIntervalSince1970 else {
            throw CoreRPCMailbox.Failure.expired
        }
        let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
        let lease = container.flatMap { CoreRPCMailbox(container: $0).lease() }
        guard !isStopping, rpcMailbox?.session == nonce, lease?.nonce == nonce,
              lease?.generation == generation else { throw CoreRPCMailbox.Failure.sessionChanged }
    }

    private func mailboxWork<T>(_ nonce: UUID?, _ generation: UUID?, _ deadline: TimeInterval?,
                                _ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            coreQueue.async {
                do {
                    try self.validateMailboxRequest(nonce, generation, deadline)
                    continuation.resume(returning: try work())
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func rememberMailboxCancellation(_ id: Int) {
        let now = Date().timeIntervalSince1970
        cancelledMailboxIDs = cancelledMailboxIDs.filter { $0.value > now }
        if cancelledMailboxIDs.count < CoreRPCMailbox.maximumPending * 2 {
            cancelledMailboxIDs[id] = now + CoreRPCMailbox.maximumLifetime + 5
        } else {
            // Never lose a pre-admission cancel merely because tombstones
            // are full: fail closed on further mailbox admissions instead.
            mailboxCancellationOverflowUntil = now + CoreRPCMailbox.maximumLifetime + 5
        }
    }

    private func handleCoreAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?,
                                      mailboxNonce: UUID? = nil, mailboxGeneration: UUID? = nil,
                                      mailboxDeadline: TimeInterval? = nil) {
        do { try validateMailboxRequest(mailboxNonce, mailboxGeneration, mailboxDeadline) }
        catch { completionHandler?(errorEnvelope(id: nil, message: error.localizedDescription)); return }
        guard session != 0 else {
            completionHandler?(errorEnvelope(id: nil, message: "核心未运行：请先启动 VPN"))
            return
        }
        guard var request = try? JSONSerialization.jsonObject(with: messageData) as? [String: Any],
              let method = request["method"] as? String else {
            // Return an explicit protocol error, never an indistinguishable nil reply.
            completionHandler?(errorEnvelope(id: nil, message: "无效的扩展请求：需要 method 和数字 id"))
            return
        }
        guard let appID = (request["id"] as? NSNumber)?.intValue else {
            // No numeric id: a JSON-RPC notification, not a request.
            // Dart's CoreClient sends exactly two (core_client.dart
            // `_notify`, fire-and-forget): $/credit — the flow-control
            // top-up every watch depends on (a watch opens with
            // credit 0; without the top-up the core pumps nothing
            // past the opening snapshot) — and $/cancel. Before
            // v0.1.15 the guard above rejected every id-less frame
            // with an error envelope, so once the feeds moved to the
            // extension core (v0.1.14) Dart's watches starved at
            // credit 0: connections pinned at 0 and the request/DNS
            // counters frozen at their in-app-core totals, while
            // id-carrying requests (delay tests, proxy groups) kept
            // working. Forward the two notifications verbatim over
            // sendCoreNotification — the same path the extension's
            // own stream top-ups use — and answer nothing: a
            // notification expects no reply, and the Runner drops a
            // nil reply instead of forwarding it to Dart. Any other
            // id-less frame is still rejected, exactly as before.
            if method == "$/credit" {
                sendCoreNotification(
                    method: method,
                    params: (request["params"] as? [String: Any]) ?? [:])
                completionHandler?(nil)
            } else if method == "$/cancel" {
                // v0.1.17 (F4): the cancel names the request in
                // Dart's id space, but the core only knows the
                // extID the request was forwarded under — forward
                // it translated through forwardedRequestIDs, or the
                // cancel misses and the subscription it meant to
                // kill leaks in the extension core. No mapping
                // (the request completed without a subscription,
                // or belongs to a dead session): drop silently,
                // which is what an untranslated forward amounted
                // to before. $/credit needs no translation: its
                // params name the core-assigned sub directly.
                let params = (request["params"] as? [String: Any]) ?? [:]
                if let dartID = (params["id"] as? NSNumber)?.intValue {
                    if let extID = takeForwardedID(appID: dartID) {
                        var translated = params
                        translated["id"] = extID
                        sendCoreNotification(method: method, params: translated)
                    } else if dartID < 0 {
                        rememberMailboxCancellation(dartID)
                    }
                }
                completionHandler?(nil)
            } else {
                completionHandler?(errorEnvelope(id: nil, message: "无效的扩展请求：需要 method 和数字 id"))
            }
            return
        }
        // v0.2.189 (G33): the app's onlyStatisticsProxy flip —
        // "host.*" is the extension's own namespace, never
        // forwarded to the core (the core has no such method).
        // Re-subscribes traffic.watch with the current
        // traffic.json flag and answers an empty result; the
        // app re-baselines its daily history on the flip (see
        // TrafficStore.refresh), so the totals jump does not
        // inflate one day.
        if (request["method"] as? String) == "host.resubscribeTraffic" {
            resubscribe(.traffic)
            completionHandler?(emptyResultEnvelope(id: appID))
            return
        }
        // Protect the extension's internal loopback controller (127.0.0.1:9090
        // + tunnel-controller.json), inherited utun runner, and provider cache
        // paths from Flutter's desktop host/tun/sandbox defaults carried on
        // forwarded config.patch / config.apply requests.
        let appGroupPath = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID)?.path
        request = TunnelBootSetup.sanitizeForwardedRequest(request, homePath: appGroupPath)
        // A forwarded whole-file apply names the assembled file in
        // the app sandbox; rebuild it in the App Group from the
        // staged setup overlay plus the legacy MITM + DNS fragments,
        // and fold the mitm.json capture flag into its options.
        if (request["method"] as? String) == "config.apply" {
            let container = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: appGroupID)
            request = TunnelBootSetup.mergeLegacyOverlay(
                request,
                stagedOverlay: stagedSetupOverlay(container: container),
                legacy: buildApplyOverlay(),
                capture: readSharedJSON(name: mitmFileName)?["capture"] as? Bool,
                container: container)
        }
        // delay.run is a stream, not a plain request: forward it, then
        // register the accumulator on the sub it returns so its Result /
        // Done events land in snapshots/delay.json for the app to poll
        // (see handleStreamEvent). The app gets the normal subscribe
        // reply back.
        if (request["method"] as? String) == "delay.run" {
            Task {
                do {
                    let response = try await self.forwardAppRequest(request, appID: appID, mailboxNonce: mailboxNonce, mailboxGeneration: mailboxGeneration, mailboxDeadline: mailboxDeadline)
                    if let object = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
                       let result = object["result"] as? [String: Any],
                       let sub = (result["sub"] as? NSNumber)?.intValue {
                        try await self.mailboxWork(mailboxNonce, mailboxGeneration, mailboxDeadline) {
                            self.delayRun = DelayRunAccumulator(sub: sub)
                            self.writeDelaySnapshot()
                        }
                    }
                    try await self.mailboxWork(mailboxNonce, mailboxGeneration, mailboxDeadline) { () }
                    completionHandler?(response)
                } catch {
                    completionHandler?(self.errorEnvelope(id: appID, message: error.localizedDescription))
                }
            }
            return
        }
        Task {
            do {
                let response = try await self.forwardAppRequest(request, appID: appID, mailboxNonce: mailboxNonce, mailboxGeneration: mailboxGeneration, mailboxDeadline: mailboxDeadline)
                // Config B1: a live config.apply / config.patch that
                // moved the core's (tun, tun_inet4, ipv6) triple
                // killed the channel TUN runner in reconcile_tun —
                // re-start it before answering, so the app's "已应用"
                // is not a lie about a dead data plane. A failed
                // re-start is reported via tun-restart-needed.json,
                // not by failing the apply (the apply itself
                // succeeded).
                try await self.mailboxWork(mailboxNonce, mailboxGeneration, mailboxDeadline) { () }
                let reply = (try? JSONSerialization.jsonObject(with: response)) as? [String: Any]
                if reply?["error"] == nil, let method = request["method"] as? String,
                   method == "config.apply" || method == "config.patch" {
                    await self.maybeRestartChannelTun(after: request, mailboxNonce: mailboxNonce,
                        mailboxGeneration: mailboxGeneration, mailboxDeadline: mailboxDeadline)
                }
                try await self.mailboxWork(mailboxNonce, mailboxGeneration, mailboxDeadline) { () }
                completionHandler?(response)
            } catch {
                completionHandler?(self.errorEnvelope(id: appID, message: error.localizedDescription))
            }
        }
    }

    /// Forwards one app JSON-RPC request to the core session. The
    /// request id is rewritten to the extension's own id space (the app
    /// and the extension share one core session) and restored in the
    /// reply by handleCoreMessage.
    private func forwardAppRequest(_ request: [String: Any], appID: Int,
                                   mailboxNonce: UUID? = nil, mailboxGeneration: UUID? = nil,
                                   mailboxDeadline: TimeInterval? = nil) async throws -> Data {
        let isMemory = request["method"] as? String == "core.stats"
        try await mailboxWork(mailboxNonce, mailboxGeneration, mailboxDeadline) {
            if isMemory { self.recordMemoryForwarding("received") }
        }
        let data: Data
        do {
            data = try await sendRawJSONRPC(request, appID: appID,
                mailboxNonce: mailboxNonce, mailboxGeneration: mailboxGeneration, mailboxDeadline: mailboxDeadline)
        } catch {
            try? await mailboxWork(mailboxNonce, mailboxGeneration, mailboxDeadline) {
                if isMemory { self.recordMemoryForwarding("failed") }
            }
            throw error
        }
        return try await mailboxWork(mailboxNonce, mailboxGeneration, mailboxDeadline) {
            if isMemory { self.recordMemoryForwarding("replied") }
            guard isMemory,
                  var response = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  var result = response["result"] as? [String: Any] else {
                if isMemory { self.recordMemoryForwarding("withoutResult") }
                return data
            }
            if let rss = self.residentMemoryBytes() {
                result["rss"] = rss
                self.recordMemoryForwarding("measured", rss: rss)
            } else { self.recordMemoryForwarding("measurementFailed") }
            result["hostProcess"] = "tunnel"
            response["result"] = result
            return try JSONSerialization.data(withJSONObject: response)
        }
    }

    private func errorEnvelope(id: Int?, message: String) -> Data {
        var envelope: [String: Any] = [
            "jsonrpc": "2.0",
            "error": ["code": -32001, "message": message,
                      "data": ["kind": "transport_error", "outcome": "unknown"]],
        ]
        envelope["id"] = id.map { NSNumber(value: $0) } ?? NSNull()
        return (try? JSONSerialization.data(withJSONObject: envelope)) ?? Data()
    }

    /// An empty success reply for the extension's own "host.*"
    /// methods (v0.2.189, G33): {"jsonrpc": "2.0", "result": {},
    /// "id": <app id>} — the shape the app's EmptyResult
    /// decoder expects.
    private func emptyResultEnvelope(id: Int) -> Data {
        let envelope: [String: Any] = ["jsonrpc": "2.0", "result": [String: Any](), "id": id]
        return (try? JSONSerialization.data(withJSONObject: envelope)) ?? Data()
    }

    // MARK: - JSON-RPC over the FFI session

    /// Sends one JSON-RPC request object and awaits its response bytes
    /// (with the app's original id restored when `appID` is set).
    private func sendRawJSONRPC(_ request: [String: Any], appID: Int? = nil, timeoutSeconds: TimeInterval = 15,
                                mailboxNonce: UUID? = nil, mailboxGeneration: UUID? = nil,
                                mailboxDeadline: TimeInterval? = nil,
                                prepare: (() throws -> [String: Any])? = nil) async throws -> Data {
        let extID = locked { () -> Int in
            let id = nextRequestID
            nextRequestID += 1
            return id
        }
        return try await withCheckedThrowingContinuation { continuation in
            coreQueue.async {
                guard self.session != 0 else {
                    continuation.resume(throwing: TunnelSetupError.rpcFailed("核心会话已关闭"))
                    return
                }
                let data: Data
                do {
                    try self.validateMailboxRequest(mailboxNonce, mailboxGeneration, mailboxDeadline)
                    let now = Date().timeIntervalSince1970
                    self.cancelledMailboxIDs = self.cancelledMailboxIDs.filter { $0.value > now }
                    if mailboxNonce != nil, self.mailboxCancellationOverflowUntil > now {
                        throw TunnelSetupError.rpcFailed("Tunnel RPC cancellation capacity exhausted; execution outcome may be unknown")
                    }
                    if let appID, self.cancelledMailboxIDs.removeValue(forKey: appID) != nil {
                        throw TunnelSetupError.rpcFailed("调用已取消")
                    }
                    // FD adoption for a guarded tun.start is prepared here,
                    // after scope validation and without an intervening await.
                    var object = try prepare?() ?? request
                    object["jsonrpc"] = "2.0"
                    object["id"] = extID
                    data = try JSONSerialization.data(withJSONObject: object)
                    try self.validateMailboxRequest(mailboxNonce, mailboxGeneration, mailboxDeadline)
                } catch { continuation.resume(throwing: error); return }
                self.pending[extID] = PendingRequest(appID: appID, continuation: continuation)
                if let appID {
                    // v0.1.17 (F4): remember the id translation for
                    // a later $/cancel (see forwardedRequestIDs).
                    self.recordForwardedID(appID: appID, extID: extID)
                }
                do { try self.validateMailboxRequest(mailboxNonce, mailboxGeneration, mailboxDeadline) }
                catch {
                    self.pending.removeValue(forKey: extID)
                    if let appID { self.dropForwardedID(appID: appID) }
                    continuation.resume(throwing: error)
                    return
                }
                let sent = data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return Int32(0) }
                    return concord_ios_send(self.session, base.assumingMemoryBound(to: UInt8.self), data.count)
                }
                if sent == 0 {
                    self.pending.removeValue(forKey: extID)
                    if let appID {
                        self.dropForwardedID(appID: appID)
                    }
                    continuation.resume(throwing: TunnelSetupError.rpcFailed("会话不存在"))
                    return
                }
                let remaining = mailboxDeadline.map { max(0, $0 - Date().timeIntervalSince1970) } ?? timeoutSeconds
                self.coreQueue.asyncAfter(deadline: .now() + min(timeoutSeconds, remaining)) {
                    if let request = self.pending.removeValue(forKey: extID) {
                        // The F4 id mapping is deliberately KEPT on
                        // timeout: the core may still hold this
                        // request, and Dart's own (longer) timeout
                        // sends the $/cancel that translates through
                        // it. Completed replies prune it in
                        // handleCoreMessage instead.
                        request.continuation.resume(
                            throwing: TunnelSetupError.rpcFailed("调用超时（\(Int(timeoutSeconds))s）；执行结果可能未知，请先核实当前状态"))
                    }
                }
            }
        }
    }

    /// Sends one request and returns its `result` value (throws on an
    /// error object). Used for the extension's own startup calls.
    /// The boot sequence uses a 60 s timeout (v0.2.32): a healthy
    /// but slow boot — config.apply loading GeoIP data, the core
    /// warming up — must not be aborted at 15 s and reported as a
    /// failure that feeds the On-Demand restart loop.
    private func sendCoreRequest(method: String, params: [String: Any], timeoutSeconds: TimeInterval = 15,
                                 mailboxNonce: UUID? = nil, mailboxGeneration: UUID? = nil,
                                 mailboxDeadline: TimeInterval? = nil,
                                 prepareParams: (() throws -> [String: Any])? = nil) async throws -> Any {
        let prepare: (() throws -> [String: Any])?
        if let prepareParams { prepare = { ["method": method, "params": try prepareParams()] } }
        else { prepare = nil }
        let data = try await sendRawJSONRPC(["method": method, "params": params], timeoutSeconds: timeoutSeconds,
            mailboxNonce: mailboxNonce, mailboxGeneration: mailboxGeneration,
            mailboxDeadline: mailboxDeadline, prepare: prepare)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TunnelSetupError.rpcFailed("核心返回了无法解析的响应（\(method)）")
        }
        if let error = object["error"] as? [String: Any] {
            throw TunnelSetupError.rpcFailed(
                (error["message"] as? String) ?? "未知错误（\(method)）")
        }
        return object["result"] ?? NSNull()
    }

    /// Sends a JSON-RPC notification (no id, no reply expected), e.g.
    /// `$/credit`. Fire-and-forget.
    private func sendCoreNotification(method: String, params: [String: Any]) {
        guard session != 0 else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "method": method, "params": params,
        ]) else { return }
        _ = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return Int32(0) }
            return concord_ios_send(session, base.assumingMemoryBound(to: UInt8.self), data.count)
        }
    }

    /// Runs on coreQueue. Routes replies to the pending request and
    /// `$/event` notifications to the stream handlers.
    private func handleCoreMessage(_ data: Data) {
        // Watchdog heartbeat (Batch F): every reply and every stream
        // event passes through here. (traffic.watch no longer ticks
        // once a second while idle — changesOnly, v0.2.119 — so a
        // quiet core is probed by the watchdog instead; see
        // startWatchdog.)
        lastCoreMessageAt = Date()
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            Self.log.error("dropping unparsable core message (\(data.count) bytes)")
            return
        }
        if (object["method"] as? String) == "$/event" {
            // v0.1.14: only forward events Dart itself subscribed to. The
            // extension's own streams (traffic/connection/log/dns/proxy/
            // route/events/engine, tracked in `subscriptions`) share the
            // sub-id space with Dart's in-app-core watches — both sessions
            // number subs from 1 — so forwarding them makes Dart misdecode
            // them (the dns.watch flood) and corrupts its feeds. delay.run
            // events are NOT in `subscriptions` (tracked via `delayRun`),
            // so they keep flowing to Dart.
            if let params = object["params"] as? [String: Any],
               let sub = (params["sub"] as? NSNumber)?.intValue,
               subscriptions[sub] == nil {
                enqueuePushedFrame(data)
            }
            handleStreamEvent(params: object["params"] as? [String: Any])
            return
        }
        guard let extID = (object["id"] as? NSNumber)?.intValue,
              let request = pending.removeValue(forKey: extID) else {
            return
        }
        // v0.2.174 (D3/F2): a REAL reply — the only place
        // lastRpcReplyAt moves. Stream events ($/event) return
        // above without touching it, so a core that chats but
        // never answers RPCs is now visible as RPC-dead.
        lastRpcReplyAt = Date()
        var response = object
        if let appID = request.appID {
            response["id"] = appID
            // v0.1.17 (F4): a reply that opened a subscription
            // (its result carries a `sub`) keeps its id mapping —
            // the subscription is cancelled later by request id.
            // Any other completed request can never be cancelled
            // again, so its mapping is dropped here.
            let result = object["result"] as? [String: Any]
            if result?["sub"] == nil {
                dropForwardedID(appID: appID)
            }
        }
        let out = (try? JSONSerialization.data(withJSONObject: response)) ?? data
        request.continuation.resume(returning: out)
    }

    // MARK: - Flutter frame queue (pushed $/event notifications)

    /// Queues one raw pushed frame for the Flutter Runner plugin.
    /// Only $/event messages come here — replies are never enqueued
    /// (they travel back through sendProviderMessage), so no frame is
    /// delivered twice. Runs on coreQueue; never throws (a missing
    /// container or a failed write just drops the frame — the next
    /// subscribe returns a fresh snapshot).
    private func enqueuePushedFrame(_ data: Data) {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) else { return }
        let dir = container.appendingPathComponent(framesDirName)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        frameSeq += 1
        let file = dir.appendingPathComponent(
            String(format: "%010d.frame", frameSeq))
        try? data.write(to: file, options: .atomic)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) else { return }
        let queued = files.filter { $0.pathExtension == "frame" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if queued.count > maxQueuedFrames {
            for stale in queued.dropLast(maxQueuedFrames) {
                try? FileManager.default.removeItem(at: stale)
            }
        }
    }

    /// Drops every queued frame. Called from resetRunState: a new run's
    /// frames carry fresh subscription ids, and the previous run's
    /// leftovers would be delivered to a Dart session that never asked
    /// for them.
    private func clearFrameQueue() {
        frameSeq = 0
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) else { return }
        let dir = container.appendingPathComponent(framesDirName)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "frame" {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: - Streams -> snapshot files

    /// The traffic.watch subscribe params (v0.2.189, G33):
    /// 1 s interval, changes-only, credit 8 — plus the
    /// onlyStatisticsProxy flag from the shared traffic.json
    /// (schema TrafficWatchParams.onlyProxy, camelCase bool,
    /// default false). Read fresh on every (re-)subscribe so
    /// a flip takes effect without restarting the tunnel.
    private func trafficWatchParams() -> [String: Any] {
        let onlyProxy = readSharedJSON(name: trafficFileName)?["onlyProxy"] as? Bool ?? false
        return ["intervalMs": 1000, "changesOnly": true, "credit": 8, "onlyProxy": onlyProxy]
    }

    private func subscribeToStreams() async throws {
        // traffic.watch snapshot is a Traffic value; connection.watch
        // snapshot is a ConnectionSnapshot; log/dns.watch have NO
        // snapshot (Subscription::new(None, ...)) — their entries only
        // arrive as events, so the extension accumulates them.
        let traffic = try await sendCoreRequest(method: "traffic.watch", params: trafficWatchParams(), timeoutSeconds: 60)
        registerStream(result: traffic, kind: .traffic)
        let connection = try await sendCoreRequest(method: "connection.watch", params: [
            "counters": true, "credit": 8,
        ], timeoutSeconds: 60)
        registerStream(result: connection, kind: .connection)
        let log = try await sendCoreRequest(method: "log.watch", params: ["credit": 8], timeoutSeconds: 60)
        registerStream(result: log, kind: .log)
        let dns = try await sendCoreRequest(method: "dns.watch", params: ["credit": 8], timeoutSeconds: 60)
        registerStream(result: dns, kind: .dns)
        // proxy.watch snapshot is the current ProxyGroups; its events
        // are ProxyDelta {order?, groups, nodes, removed}.
        let proxy = try await sendCoreRequest(method: "proxy.watch", params: ["credit": 8], timeoutSeconds: 60)
        registerStream(result: proxy, kind: .proxy)
        // route.watch snapshot is the current RouteStamp; its events
        // are RouteStamp values (latest policy).
        let route = try await sendCoreRequest(method: "route.watch", params: ["credit": 8], timeoutSeconds: 60)
        registerStream(result: route, kind: .route)
        // events.watch has NO snapshot — its CoreEvent items only
        // arrive as events, so the extension accumulates them like
        // log/dns.watch. delays + state are requested explicitly:
        // both default false in the 165154c schema
        // (EventsWatchParams), so a bare {credit: 8} never delivers
        // `delay` or `stateChanged` events at all.
        let events = try await sendCoreRequest(method: "events.watch", params: [
            "delays": true, "state": true, "credit": 8,
        ], timeoutSeconds: 60)
        registerStream(result: events, kind: .events)
        // engine.state snapshot is the current EngineStatus; its
        // events are EngineStatus values (latest policy).
        let engine = try await sendCoreRequest(method: "engine.state", params: ["credit": 8], timeoutSeconds: 60)
        registerStream(result: engine, kind: .engine)
        // mesh.watch snapshot is the current MeshStatus (tailscale);
        // best-effort so a mesh error never blocks tunnel startup.
        if let mesh = try? await sendCoreRequest(
            method: "mesh.watch",
            params: ["network": "tailscale", "credit": 8],
            timeoutSeconds: 60
        ) {
            registerStream(result: mesh, kind: .mesh)
        }
    }

    private func registerStream(result: Any, kind: StreamKind) {
        // Hop onto coreQueue: `subscriptions` and the snapshot tables
        // are only touched there, and a $/event for this sub can already
        // be in flight on that queue.
        coreQueue.async {
            guard let result = result as? [String: Any],
                  let sub = (result["sub"] as? NSNumber)?.intValue else {
                Self.log.error("subscribe \(kind.rawValue, privacy: .public) returned no sub id")
                return
            }
            self.subscriptions[sub] = kind
            if let snapshot = result["snapshot"] {
                self.applyStreamSnapshot(kind: kind, snapshot: snapshot)
            }
            Self.log.info("subscribed \(kind.rawValue, privacy: .public) (sub \(sub))")
        }
    }

    private func resubscribe(_ kind: StreamKind) {
        // A resync means events were dropped and the local table is
        // stale; a fresh subscribe returns a new snapshot to replace it.
        Task {
            // V8: the API has no unsubscribe, so drop the old sub's
            // entries first — otherwise its late deltas keep
            // applying to the replaced table after the new snapshot
            // lands (closed connections resurrecting, counters
            // double-counted). Enqueued on coreQueue ahead of the
            // new registerStream, so the order is deterministic.
            self.coreQueue.async { self.subscriptions = self.subscriptions.filter { $0.value != kind } }
            do {
                let params: [String: Any]
                switch kind {
                case .traffic: params = trafficWatchParams()
                case .connection: params = ["counters": true, "credit": 8]
                case .log: params = ["credit": 8]
                case .dns: params = ["credit": 8]
                case .proxy: params = ["credit": 8]
                case .route: params = ["credit": 8]
                // Like the startup subscribe: delays + state, or the
                // re-subscribed stream goes silent on delay /
                // stateChanged events again (interface B12).
                case .events: params = ["delays": true, "state": true, "credit": 8]
                case .engine: params = ["credit": 8]
                case .mesh: params = ["network": "tailscale", "credit": 8]
                }
                let result = try await self.sendCoreRequest(method: kind.methodName, params: params, timeoutSeconds: 60)
                self.coreQueue.async { self.registerStream(result: result, kind: kind) }
            } catch {
                Self.log.error("resubscribe \(kind.rawValue, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func handleStreamEvent(params: [String: Any]?) {
        guard let params,
              let sub = (params["sub"] as? NSNumber)?.intValue else {
            return
        }
        // delay.run events arrive on their own sub, separate from the
        // five startup subscriptions (see handleAppMessage).
        if delayRun?.sub == sub {
            guard let items = params["data"] as? [Any] else { return }
            handleDelayRunEvent(items: items, sub: sub)
            return
        }
        guard let kind = subscriptions[sub] else {
            return
        }
        if params["resync"] as? Bool == true {
            Self.log.info("stream \(kind.rawValue, privacy: .public) resync; re-subscribing")
            resubscribe(kind)
            return
        }
        guard let items = params["data"] as? [Any] else { return }
        switch kind {
        case .traffic:
            // Each event is a full Traffic value; keep the newest.
            if let last = items.last {
                noteTrafficTotals(last)
                writeSnapshot(name: "traffic", data: last)
            }
        case .connection:
            // Each event is a ConnectionDelta {opened, closed,
            // counters, ended} (upstream 0c9788f: `ended` carries
            // why each closed connection ended, and `counters`
            // carries every closed id's FINAL totals).
            for item in items {
                guard let delta = item as? [String: Any] else { continue }
                applyConnectionDelta(delta)
            }
            // v0.2.101, Issue 3: no whole-file rewrite per batch —
            // the table stays live in memory, the file flushes at
            // most once a second (see markSnapshotDirty).
            markSnapshotDirty("connections")
        case .log:
            for item in items {
                guard let entry = item as? [String: Any] else { continue }
                logBuffer.append(entry)
            }
            trimBuffer(&logBuffer)
            markSnapshotDirty("logs")
        case .dns:
            for item in items {
                guard let entry = item as? [String: Any] else { continue }
                dnsBuffer.append(entry)
            }
            trimBuffer(&dnsBuffer)
            markSnapshotDirty("dns")
        case .proxy:
            // Each event is a ProxyDelta {order?, groups, nodes, removed}.
            for item in items {
                guard let delta = item as? [String: Any] else { continue }
                applyProxyDelta(delta)
            }
            writeProxySnapshot()
        case .route:
            // Each event is a full RouteStamp; keep the newest.
            if let last = items.last {
                writeSnapshot(name: "route", data: last)
            }
        case .events:
            for item in items {
                guard let entry = item as? [String: Any] else { continue }
                eventBuffer.append(entry)
                if (entry["type"] as? String) == "scriptNotification" {
                    let title = (entry["title"] as? String) ?? ""
                    let subtitle = (entry["subtitle"] as? String) ?? ""
                    let body = (entry["body"] as? String) ?? ""
                    let url = (entry["url"] as? String) ?? ""
                    let script = (entry["script"] as? String) ?? "MITM 脚本"
                    postLocalNotification(
                        category: "scriptNotification",
                        title: title.isEmpty ? script : title,
                        subtitle: subtitle,
                        body: body,
                        url: url
                    )
                }
            }
            trimBuffer(&eventBuffer)
            markSnapshotDirty("events")
        case .engine:
            // Each event is a full EngineStatus; keep the newest.
            if let last = items.last {
                writeSnapshot(name: "engine", data: last)
            }
        case .mesh:
            // Each event is a full MeshStatus; keep the newest.
            if let last = items.last {
                writeSnapshot(name: "mesh", data: last)
                if let status = last as? [String: Any],
                   let state = status["state"] as? String,
                   state != lastNotifiedMeshState {
                    lastNotifiedMeshState = state
                    notifyMeshState(state: state, status: status)
                }
            }
        }
        // Refill one unit of credit per batch consumed; without this
        // the server pump stops after the initial credit.
        sendCoreNotification(method: "$/credit", params: ["sub": sub, "n": 1])
    }

    private func handleDelayRunEvent(items: [Any], sub: Int) {
        // Runs on coreQueue. Events are {type: "result", name, url,
        // value} and a final {type: "done"}; dropping the stream aborts
        // the remaining tests, so the app simply stops polling.
        guard var run = delayRun, run.sub == sub else { return }
        for item in items {
            guard let event = item as? [String: Any],
                  let type = event["type"] as? String else { continue }
            switch type {
            case "result":
                run.results.append(event)
            case "done":
                run.done = true
            default:
                break
            }
        }
        delayRun = run
        writeDelaySnapshot()
        // Refill one unit of credit per batch consumed, like the other
        // streams; without this the server pump stops after the
        // initial credit.
        sendCoreNotification(method: "$/credit", params: ["sub": sub, "n": 1])
    }

    private func writeDelaySnapshot() {
        guard let run = delayRun else { return }
        writeSnapshot(name: "delay", data: [
            "runId": run.sub,
            "done": run.done,
            "results": run.results,
        ])
    }

    private func applyProxyDelta(_ delta: [String: Any]) {
        // Whole changed groups / nodes replace the entry of the same
        // name (appended when new); removed names drop out of the
        // tables and the order list.
        if let order = delta["order"] as? [String] {
            proxyOrder = order
        }
        if let groups = delta["groups"] as? [[String: Any]] {
            for group in groups {
                upsertNamed(&proxyGroups, entry: group)
            }
        }
        if let nodes = delta["nodes"] as? [[String: Any]] {
            for node in nodes {
                upsertNamed(&proxyNodes, entry: node)
            }
        }
        if let removed = delta["removed"] as? [String] {
            for name in removed {
                proxyGroups.removeAll { ($0["name"] as? String) == name }
                proxyNodes.removeAll { ($0["name"] as? String) == name }
                proxyOrder.removeAll { $0 == name }
            }
        }
    }

    private func upsertNamed(_ table: inout [[String: Any]], entry: [String: Any]) {
        guard let name = entry["name"] as? String else { return }
        if let index = table.firstIndex(where: { ($0["name"] as? String) == name }) {
            table[index] = entry
        } else {
            table.append(entry)
        }
    }

    private func writeProxySnapshot() {
        writeSnapshot(name: "proxies", data: [
            "order": proxyOrder,
            "groups": proxyGroups,
            "nodes": proxyNodes,
        ])
    }

    /// v0.2.174 (F3): records the newest traffic totals from a
    /// traffic.watch value (subscribe snapshot or event). The
    /// keys are the same as the app's ConcordTraffic (up/down/
    /// totalUp/totalDown); a value without totals is ignored
    /// (no traffic seen yet, not zero traffic).
    private func noteTrafficTotals(_ value: Any) {
        guard let dict = value as? [String: Any],
              let up = (dict["totalUp"] as? NSNumber)?.int64Value,
              let down = (dict["totalDown"] as? NSNumber)?.int64Value else { return }
        lastTrafficTotals = (totalUp: up, totalDown: down)
        lastTrafficEventAt = Date()
    }

    private func applyStreamSnapshot(kind: StreamKind, snapshot: Any) {
        switch kind {
        case .traffic:
            noteTrafficTotals(snapshot)
            writeSnapshot(name: "traffic", data: snapshot)
        case .connection:
            guard let snapshot = snapshot as? [String: Any],
                  let connections = snapshot["connections"] as? [[String: Any]] else { return }
            connectionTable.removeAll()
            for connection in connections {
                if let id = (connection["id"] as? NSNumber)?.uint64Value {
                    connectionTable[id] = connection
                }
            }
            // A fresh snapshot replaces the table; the ended history
            // from before the resync belongs to the old table.
            endedBuffer.removeAll()
            writeSnapshot(name: "connections", data: ["connections": connections])
        case .log, .dns, .events:
            // log/dns/events.watch have no snapshot; nothing to apply.
            break
        case .proxy:
            guard let snapshot = snapshot as? [String: Any] else { return }
            proxyOrder = snapshot["order"] as? [String] ?? []
            proxyGroups = snapshot["groups"] as? [[String: Any]] ?? []
            proxyNodes = snapshot["nodes"] as? [[String: Any]] ?? []
            writeProxySnapshot()
        case .route:
            writeSnapshot(name: "route", data: snapshot)
        case .engine:
            writeSnapshot(name: "engine", data: snapshot)
        case .mesh:
            writeSnapshot(name: "mesh", data: snapshot)
        }
    }

    /// Applies one ConnectionDelta to the live table, in the order
    /// upstream documents (ConnectionDelta, 0c9788f): `opened` first,
    /// then `counters` and `ended`, then `closed`. The old order
    /// (opened, closed, counters) dropped the final totals of every
    /// closed connection — the counters guard needs the row still in
    /// the table — and `ended` was ignored entirely. Each `ended`
    /// entry is kept in endedBuffer with the connection's final
    /// ConnectionInfo (final totals already applied) nested under
    /// `connection`, so the app can show why it ended and its exact
    /// final up/down; a failed dial (opened + closed in the same
    /// delta) is captured here before the row is removed.
    private func applyConnectionDelta(_ delta: [String: Any]) {
        if let opened = delta["opened"] as? [[String: Any]] {
            for connection in opened {
                if let id = (connection["id"] as? NSNumber)?.uint64Value {
                    connectionTable[id] = connection
                }
            }
        }
        if let counters = delta["counters"] as? [[String: Any]] {
            for counter in counters {
                guard let id = (counter["id"] as? NSNumber)?.uint64Value,
                      var connection = connectionTable[id] else { continue }
                if let upload = counter["upload"] { connection["upload"] = upload }
                if let download = counter["download"] { connection["download"] = download }
                connectionTable[id] = connection
            }
        }
        if let ended = delta["ended"] as? [[String: Any]] {
            for entry in ended {
                guard let id = (entry["id"] as? NSNumber)?.uint64Value else { continue }
                // The connection may already be gone from the table
                // (a repeat delta, or a failed dial whose row a
                // previous batch removed) — without its ConnectionInfo
                // there is nothing to show, so skip it.
                guard let connection = connectionTable[id] else { continue }
                var record: [String: Any] = ["connection": connection]
                record["end_reason"] = entry["reason"] ?? "finished"
                record["ended_at"] = entry["ended_at"] ?? 0
                if let message = entry["message"] { record["end_message"] = message }
                // A repeat delta re-reports the same close: keep one
                // record per id, the newest.
                endedBuffer.removeAll {
                    guard let prior = $0["connection"] as? [String: Any],
                          let priorId = (prior["id"] as? NSNumber)?.uint64Value else { return false }
                    return priorId == id
                }
                endedBuffer.insert(record, at: 0)
            }
            if endedBuffer.count > 120 {
                endedBuffer.removeLast(endedBuffer.count - 120)
            }
        }
        if let closed = delta["closed"] as? [NSNumber] {
            for id in closed {
                connectionTable.removeValue(forKey: id.uint64Value)
            }
        }
    }

    private func trimBuffer(_ buffer: inout [[String: Any]]) {
        if buffer.count > maxBufferedEntries {
            buffer.removeFirst(buffer.count - maxBufferedEntries)
        }
    }

    /// Marks one snapshot file dirty and arms the 5 s coalescing
    /// timer when none is pending. Runs on coreQueue (all stream
    /// handling does). Under sustained load the timer fires once
    /// every 5 s and flushes everything pending, so each file is
    /// rewritten at most ~1/5s no matter how many event batches
    /// arrive; idle files are never rewritten. v0.2.197 (P2): was
    /// 1 s — the flush is not a heat source (the extension sits
    /// at 0–4% CPU), but a 5 s cadence is ample for snapshots and
    /// lowers the extension's wake-up rate.
    private func markSnapshotDirty(_ name: String) {
        pendingSnapshotFlushes.insert(name)
        guard snapshotFlushTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: coreQueue)
        timer.schedule(deadline: .now() + .seconds(5))
        timer.setEventHandler { [weak self] in self?.flushPendingSnapshots() }
        timer.resume()
        snapshotFlushTimer = timer
    }

    /// Writes every dirty snapshot file from the live in-memory
    /// tables, then disarms the timer. Runs on coreQueue via the
    /// coalescing timer. Drops the writes when the run is over
    /// (stopTunnel cleared the flag before deleting the snapshots),
    /// so a flush queued at stop time cannot resurrect them; the
    /// pending set is cleared either way. The connections write
    /// keeps the delta path's format (sorted table + endedBuffer),
    /// exactly as the old per-batch write did.
    private func flushPendingSnapshots() {
        snapshotFlushTimer?.cancel()
        snapshotFlushTimer = nil
        let pending = pendingSnapshotFlushes
        pendingSnapshotFlushes.removeAll()
        guard snapshotFlushEnabled, !pending.isEmpty else { return }
        if pending.contains("connections") {
            let connections = connectionTable.values.sorted {
                (($0["start"] as? NSNumber)?.int64Value ?? 0) > (($1["start"] as? NSNumber)?.int64Value ?? 0)
            }
            writeSnapshot(name: "connections", data: ["connections": connections, "ended": endedBuffer])
        }
        if pending.contains("logs") {
            writeSnapshot(name: "logs", data: ["entries": logBuffer])
        }
        if pending.contains("dns") {
            writeSnapshot(name: "dns", data: ["entries": dnsBuffer])
        }
        if pending.contains("events") {
            writeSnapshot(name: "events", data: ["entries": eventBuffer])
        }
    }

    private func writeSnapshot(name: String, data: Any) {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) else { return }
        let directory = container.appendingPathComponent("snapshots")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("\(name).json")
        let envelope: [String: Any] = [
            "updatedAt": Int64(Date().timeIntervalSince1970 * 1000),
            "data": data,
        ]
        guard let bytes = try? JSONSerialization.data(withJSONObject: envelope) else { return }
        try? bytes.write(to: file, options: .atomic)
    }

    // MARK: - Long-run stability (Batch F)

    /// Starts the watchdog and memory-pressure watch.
    /// Called once, after the tunnel is fully up.
    /// v0.2.168: no path monitor — upstream FlClash iOS applies the
    /// tunnel network settings once at boot and never re-applies
    /// them. The settings are built from static tunnel.json values
    /// only, so re-asserting them on a network change cannot change
    /// routing or DNS; the re-apply itself perturbs the path (utun
    /// flap) and stalls traffic, which is what a network switch
    /// must not add.
    private func startStabilityGuards() {
        startWatchdog()
        startFastSampler()
        startMemoryPressureWatch()
    }

    /// Health watchdog: every 30s, probes the core's RPC liveness
    /// and refreshes the diagnostics file. Two consecutive probe
    /// failures cancel the tunnel — conservative on purpose, so a
    /// scheduling stall cannot cause a reconnect loop. Cancelling
    /// lets the system restart the tunnel when On-Demand is enabled
    /// (the default); with On-Demand off, the tunnel stays down and
    /// the app shows the unexpected-disconnect banner instead.
    ///
    /// Liveness basis (v0.2.174, F2): EVERY tick probes core.stats
    /// unconditionally (side-effect-free read, 10 s timeout, well
    /// inside the 30 s tick). The old gate — probe only after 75 s
    /// of total core silence — let a core that "chats" (stream
    /// events refreshing lastCoreMessageAt) but never answers RPCs
    /// live forever: the silence never arrived. RPC liveness is
    /// now judged by lastRpcReplyAt, which only a real reply
    /// refreshes (see handleCoreMessage). A reply proves the core's
    /// JSON-RPC session and event loop are alive; a timeout / error
    /// counts as one failure. Only one probe is ever in flight
    /// (the 10 s timeout bounds it — sendRawJSONRPC resumes the
    /// continuation on timeout, so the flag cannot stick). An idle
    /// tunnel costs one tiny RPC per 30 s.
    ///
    /// Zero-traffic fallback (v0.2.174, F3): tun.start success with
    /// no traffic totals 90 s after boot rebuilds the TUN runner
    /// once through the inherited-fd restart path (see the tick body).
    private func startWatchdog() {
        lastCoreMessageAt = Date()
        lastRpcReplyAt = Date()
        watchdogFailures = 0
        watchdogProbeInFlight = false
        let timer = DispatchSource.makeTimerSource(queue: coreQueue)
        timer.schedule(deadline: .now() + .seconds(30), repeating: .seconds(30))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.session != 0, !self.isStopping else { return }
            // Refresh the diagnostics file on every tick so the
            // extension CPU / RPC health stays current for the
            // app's Diagnostics page even when the tunnel is
            // healthy.
            self.writeVPNDiagnostics(stage: "running")
            // v0.2.174 (F3): tun.start succeeded but the data
            // plane never moved — no traffic totals 90 s after
            // boot. Rebuild the runner ONCE through the
            // inherited-fd restart (restartChannelTun; before
            // v0.1.15 this rebuilt on a fresh packet channel —
            // a bridge that delivers no packets — and locked
            // the data plane onto that dead path for the rest
            // of the run); if traffic still does not move, the
            // F2 watchdog below cancels the tunnel when the
            // core also stops answering RPCs. A
            // healthy-but-idle tunnel can trip this once (a
            // live iPhone almost always moves some traffic
            // within 90 s of boot); the rebuild is transparent
            // — same tunnel, same fd, fresh core runner — and
            // the one-shot flag never repeats it.
            if !self.zeroTrafficRestartAttempted,
               let started = self.tunStartAt,
               Date().timeIntervalSince(started) >= 90,
               (self.lastTrafficTotals == nil ||
                (self.lastTrafficTotals?.totalUp == 0 && self.lastTrafficTotals?.totalDown == 0)) {
                self.zeroTrafficRestartAttempted = true
                Self.log.error("watchdog: zero traffic 90s after tun.start (totals \(String(describing: self.lastTrafficTotals))); rebuilding TUN runner once via inherited fd")
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await self.restartChannelTun()
                        Self.log.info("watchdog: zero-traffic TUN rebuild ok")
                    } catch {
                        Self.log.error("watchdog: zero-traffic TUN rebuild failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
            // v0.2.174 (F2): probe EVERY tick, not only after
            // 75 s of silence (see the doc comment). While a
            // probe is in flight, wait for its outcome.
            guard !self.watchdogProbeInFlight else { return }
            self.watchdogProbeInFlight = true
            Task { [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.sendCoreRequest(method: "core.stats", params: [:], timeoutSeconds: 10)
                    self.coreQueue.async {
                        // The probe reply refreshed lastRpcReplyAt
                        // via handleCoreMessage; the core is alive,
                        // so clear the failure count as a healthy
                        // tick would.
                        self.watchdogProbeInFlight = false
                        guard self.session != 0, !self.isStopping else { return }
                        self.watchdogFailures = 0
                    }
                } catch {
                    self.coreQueue.async {
                        self.watchdogProbeInFlight = false
                        guard self.session != 0, !self.isStopping else { return }
                        self.watchdogFailures += 1
                        Self.log.error("watchdog: core.stats probe failed (failure \(self.watchdogFailures)/2)")
                        if self.watchdogFailures >= 2 {
                            self.watchdogTimer?.cancel()
                            self.watchdogTimer = nil
                            Self.log.error("watchdog: core unresponsive, cancelling tunnel so On-Demand restarts it")
                            self.postLocalNotification(
                                category: "vpnError",
                                title: "FlClash 核心无响应",
                                body: "看门狗探测连续失败，VPN 已自动断开"
                            )
                            self.cancelTunnelWithError(TunnelSetupError.rpcFailed("核心无响应（看门狗：core.stats 探测连续两次失败）"))
                        }
                    }
                }
            }
        }
        timer.resume()
        watchdogTimer = timer
    }

    /// Memory-pressure shedding: on warning/critical, ask the core to
    /// release its caches (core.releaseMemory: resets outbound
    /// sessions and returns free pages to the OS) and drop this
    /// process's append-only buffers (log/dns/events; they refill
    /// from the next stream events). The MITM capture buffer itself
    /// is core-side and bounded by limits.capture-entries (default
    /// 64), so it is small; there is no separate "clear capture" RPC.
    private func startMemoryPressureWatch() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical], queue: coreQueue)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let event = source.data
            let level: Int
            if event.contains(.critical) {
                level = 3
            } else if event.contains(.warning) {
                level = 2
            } else {
                level = 0
            }
            if level > 0 {
                Self.log.error("memory pressure event (level \(level), data \(event.rawValue)); notifying core.setPressure, releasing memory, and dropping buffers")
                self.logBuffer.removeAll()
                self.dnsBuffer.removeAll()
                self.eventBuffer.removeAll()
                if level >= 3 {
                    let mb = self.residentMemoryBytes().map { $0 / 1_048_576 } ?? 0
                    let detail = mb > 0
                        ? "当前扩展内存约 \(mb) MB（接近 iOS 50 MB 上限），核心已自动降载保护。"
                        : "扩展内存接近 iOS 50 MB 上限，核心已自动降载保护。"
                    self.postLocalNotification(
                        category: "memoryWarning",
                        title: "FlClash 内存高压预警",
                        body: detail,
                        cooldownKey: "memoryWarning",
                        cooldownSeconds: 300
                    )
                }
            } else {
                Self.log.info("memory pressure returned to normal; notifying core.setPressure(0)")
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.sendCoreRequest(
                        method: "core.setPressure",
                        params: ["level": level]
                    )
                } catch {
                    Self.log.error("core.setPressure(\(level)) failed: \(error.localizedDescription, privacy: .public)")
                }
                guard level > 0 else { return }
                do {
                    _ = try await self.sendCoreRequest(method: "core.releaseMemory", params: [:])
                    Self.log.info("core.releaseMemory done after memory pressure")
                } catch {
                    Self.log.error("core.releaseMemory failed after memory pressure: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    private func notifyMeshState(state: String, status: [String: Any]) {
        let name = (status["name"] as? String) ?? ""
        let error = (status["error"] as? String) ?? ""
        switch state {
        case "needsLogin":
            postLocalNotification(
                category: "tailscaleStatus",
                title: "Tailscale 需要登录",
                body: "请打开 FlClash 完成 Tailscale 浏览器授权登录"
            )
        case "needsApproval":
            postLocalNotification(
                category: "tailscaleStatus",
                title: "Tailscale 等待审批",
                body: "当前设备正在等待 Tailnet 管理员批准加入"
            )
        case "running":
            postLocalNotification(
                category: "tailscaleStatus",
                title: "Tailscale 已连接",
                body: name.isEmpty ? "Tailnet 已就绪" : "已接入 \(name)"
            )
        case "failed":
            postLocalNotification(
                category: "tailscaleStatus",
                title: "Tailscale 连接失败",
                body: error.isEmpty ? "请打开 FlClash 查看 Tailscale 状态" : error
            )
        default:
            break
        }
    }

    private func postLocalNotification(
        category: String,
        title: String,
        subtitle: String = "",
        body: String,
        url: String = "",
        cooldownKey: String? = nil,
        cooldownSeconds: TimeInterval = 0
    ) {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID),
              let data = try? Data(contentsOf: container.appendingPathComponent("notification-settings.json")),
              let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (settings["enabled"] as? Bool) == true,
              (settings[category] as? Bool) == true else {
            return
        }
        if let key = cooldownKey, cooldownSeconds > 0 {
            let now = Date()
            if let last = notificationCooldowns[key], now.timeIntervalSince(last) < cooldownSeconds {
                return
            }
            notificationCooldowns[key] = now
        }
        let content = UNMutableNotificationContent()
        content.title = title.isEmpty ? "FlClash" : title
        if !subtitle.isEmpty { content.subtitle = subtitle }
        content.body = body
        content.sound = .default
        if !url.isEmpty { content.userInfo = ["url": url] }
        let request = UNNotificationRequest(
            identifier: "flclash.ext.\(category).\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    /// Local buffer-trimming watermark guard (runs on coreQueue from
    /// fastSampleTick): trims Swift diagnostics buffers without resetting
    /// live outbound proxy sessions.
    private func maybeShedMemoryForWatermark() {
        guard let rss = residentMemoryBytes(),
              rss >= memoryShedWatermarkBytes else { return }
        let now = Date()
        if let last = lastMemoryShedAt,
           now.timeIntervalSince(last) < memoryShedCooldownSeconds {
            return
        }
        lastMemoryShedAt = now
        if logBuffer.count > 50 { logBuffer.removeFirst(logBuffer.count - 50) }
        if dnsBuffer.count > 50 { dnsBuffer.removeFirst(dnsBuffer.count - 50) }
        if eventBuffer.count > 50 { eventBuffer.removeFirst(eventBuffer.count - 50) }
        if endedBuffer.count > 50 { endedBuffer.removeLast(endedBuffer.count - 50) }
    }

    // MARK: - Config B1: re-start the TUN runner after a live apply/patch
    //
    // Verified against the pinned core (165154c):
    //   * crates/engine/src/engine/tun.rs reconcile_tun(): after every
    //     config.apply (setup_as) and config.patch (update_as ->
    //     reconcile_listeners -> reconcile_tun), the core compares the
    //     desired triple (applied.tun, applied.tun_inet4, applied.
    //     general.ipv6) with the held tun_config. Any difference
    //     closes the TUN runner first; then, when applied.tun.enable
    //     is false it returns with NO runner, and when true it tries
    //     DeviceSource::Create — which cannot succeed on iOS
    //     (tun-rs has no DeviceBuilder there). Either way the
    //     TUN runner this extension started is dead, and
    //     nothing restarts it: the VPN still shows connected while
    //     traffic goes direct. tun_inet4 comes from the DNS
    //     fake-ip-range (crates/engine/src/tun.rs inet4_of), so a
    //     fake-ip-range change kills it too.
    //   * A consumed tun.start handle cannot be re-used (the device
    //     half is taken by the first tun.start), so a re-start must
    //     hand the core a FRESH device. On the inherited path that
    //     means re-adopting the utun fd (concord_ios_adopt_fd) and
    //     re-running tun.start with the boot params — what
    //     restartChannelTun does since v0.1.15. (Before v0.1.15 the
    //     re-start opened a fresh packet channel instead; that
    //     bridge delivers no packets, so the "restored" runner
    //     passed nothing.)
    //   * Re-verified against 39f7d9d for v0.1.17 (F1), from the
    //     core source two ways. (1) tun.start itself: a second
    //     start is a replace — Engine::start_inherited_tun closes
    //     the tun slot (old runner stopped, its generation fully
    //     closed) before admitting the new runner; there is never
    //     a dual runner. (2) Descriptor ownership: concord_adopt_fd
    //     does NOT dup (crates/ffi takes the raw fd into an
    //     OwnedFd), and Generation::close drops the device, which
    //     closes that fd number. So the v0.1.15–0.1.16 rebuild,
    //     which re-adopted the SAME raw fd the live runner owned,
    //     had tun.start's replace close the fd first and then
    //     build the new runner on the closed (or reused) number —
    //     the rebuild itself killed the data plane. Since v0.1.17
    //     every adopt hands the core a dup (adoptDup(of:)); the
    //     replace then closes only the old runner's dup.
    // The fingerprint below tracks the triple as the extension can
    // see it (profile bytes + overlay/patch tun fragment + effective
    // fake-ip-range + ipv6 sources + tunnel.json values feeding
    // tun.start). It is deliberately conservative: any component
    // moving triggers a re-start attempt, because a missed kill
    // silently drops the data plane while a spurious re-start costs
    // only a sub-second blip. The whole-file profile hash is safe
    // here: the app rewrites config.yaml only on profile switch /
    // edit (ProfileStore.applyProfile), never on a plain re-apply.
    // LIMITS, stated honestly: (a) a profile that explicitly sets
    // `tun: {enable: false}` is indistinguishable from the default
    // (no tun section) without a YAML parser, so the runner is
    // restarted anyway — matching startup, which also starts the
    // TUN runner regardless of the profile's tun.enable (only
    // tunnel.json's `enabled` gates it); (b) a live IPv6 flip is
    // only half-fixed — the runner is restarted with the new
    // addresses, but the NE interface's IPv6 settings are built at
    // startup, so IPv6 packets still cannot enter the tunnel until
    // the VPN itself restarts; IPv4 is restored immediately.

    /// Collects ALL utun file descriptors in this process whose peer
    /// is the `com.apple.net.utun_control` control socket. Same peer
    /// check as `tunnelFileDescriptor`, but returns the full set:
    /// in a reused extension process the previous session's fd is
    /// still open, so the caller must tell the stale fds apart from
    /// the one created by the current boot.
    private func utunFileDescriptors() -> Set<Int32> {
        var controlInfo = ctl_info()
        withUnsafeMutablePointer(to: &controlInfo.ctl_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: $0.pointee)) {
                _ = strcpy($0, "com.apple.net.utun_control")
            }
        }
        var found = Set<Int32>()
        for fileDescriptor: Int32 in 0...1024 {
            var address = sockaddr_ctl()
            var result: Int32 = -1
            var length = socklen_t(MemoryLayout.size(ofValue: address))
            withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    result = getpeername(fileDescriptor, $0, &length)
                }
            }
            if result != 0 || address.sc_family != AF_SYSTEM {
                continue
            }
            if controlInfo.ctl_id == 0 {
                result = ioctl(fileDescriptor, CTLIOCGINFO, &controlInfo)
                if result != 0 {
                    continue
                }
            }
            if address.sc_id == controlInfo.ctl_id {
                found.insert(fileDescriptor)
            }
        }
        return found
    }

    /// Recovers the real utun file descriptor for this tunnel, ported
    /// from MuYu (PacketTunnelNetworkConfiguration.tunnelFileDescriptor).
    /// iOS hands the extension only packetFlow, not the fd — but the
    /// utun socket IS in this process's fd table once the tunnel
    /// network settings are applied, so scan fds 0...1024 for the one
    /// whose peer is the `com.apple.net.utun_control` control socket.
    /// Returns nil when no such fd exists (settings not applied yet,
    /// or the tunnel is not up). Trial v0.2.93: this is the data-plane
    /// entry point; the packet channel is not used. The scan is
    /// ascending, so the first match is the lowest-numbered fd.
    private func tunnelFileDescriptor() -> Int32? {
        utunFileDescriptors().min()
    }

    /// v0.1.17 (F1): adopts a DUP of the utun fd into the core and
    /// returns the tun.start handle, or nil when the dup or the
    /// adopt failed. The ownership facts, verified against the
    /// pinned core (39f7d9d):
    ///   * `concord_adopt_fd` takes the raw descriptor WITHOUT
    ///     dup'ing it (crates/ffi `concord_adopt_fd`:
    ///     `OwnedFd::from_raw_fd`, "the core closes it"), and the
    ///     runner that consumes it closes it when it stops
    ///     (crates/tun Generation::close drops the device; tun-rs
    ///     closes its descriptor).
    ///   * A second `tun.start` is a clean REPLACE in the core, not
    ///     a second runner: `Engine::start_inherited_tun` first
    ///     closes the slot — the old runner is fully stopped —
    ///     and only then starts the new one on the taken fd.
    /// Together those two facts made the pre-0.1.17 rebuild fatal:
    /// it re-adopted the very fd number the live runner owned, so
    /// the replace sequence inside tun.start closed that fd (as
    /// part of stopping the old runner) BEFORE the new runner was
    /// built on it — the rebuilt runner started on a closed, or
    /// already reused, descriptor and passed nothing, while the
    /// process's only handle on the utun interface was gone too.
    /// Handing the core a dup per adopt removes the trap: stopping
    /// a runner closes only that runner's dup, the scanned original
    /// stays open in this process (keptTunFd), and a rebuild dups
    /// it again. A failed dup returns nil; a 0 from
    /// concord_ios_adopt_fd means the core is not up and the dup
    /// was already closed on the core side — never close it twice.
    private func adoptDup(of tunFd: Int32) -> UInt64? {
        let dupFd = dup(tunFd)
        guard dupFd >= 0 else { return nil }
        let handle = concord_ios_adopt_fd(dupFd)
        return handle != 0 ? handle : nil
    }

    /// The tun.start params for one tun handle, factored out of
    /// bootCore so a re-start builds exactly the same params from
    /// the current tunnel.json (FlClash: the tun address is
    /// 198.18.0.1/30; the core sorts each CIDR prefix into its
    /// inet4/inet6 address, crates/engine/src/tun.rs vpn_options).
    private func tunStartParams(handle: UInt64, tun: TunnelSettings) -> [String: Any] {
        var addresses = ["\(tunnelAddress)/30"]
        if tun.ipv6 {
            addresses.append(tun.ipv6Address)
        }
        var params: [String: Any] = [
            "source": ["kind": "inherited", "handle": handle],
            "stack": tun.stack,
            "mtu": tun.mtu,
            "address": addresses,
            "dns": tun.dns,
        ]
        if let congestionController = tun.congestionController {
            params["congestionController"] = congestionController
        }
        if let loopbackAddress = tun.loopbackAddress {
            params["loopback"] = loopbackAddress
        }
        return params
    }

    /// FNV-1a hex of a file's bytes — a cheap content hash for the
    /// profile component of the fingerprint (no CryptoKit import).
    private func fnv1aHex(_ data: Data) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    /// Canonical (sorted-key) JSON of the tun-relevant inputs, as a
    /// comparable string. `overlay` is the config.apply overlay the
    /// extension merged (or the app's own); `patchParams` is the
    /// config.patch params. Components: the profile bytes (its tun:
    //  section and dns.fake-ip-range), the tun fragment, the
    // effective fake-ip-range (-> tun_inet4), the resolved ipv6
    // value (overlay, then patch, then general.json — see the
    // F1a note in the body), and the tunnel.json values that feed
    // tun.start directly.
    /// FNV-1a of the staged profile file + its setupParams: the config in
    /// force. Nil when the staged profile is unreadable.
    private func stagedProfileDigest() -> String? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID),
              let profileData = try? Data(contentsOf: container.appendingPathComponent(tunnelProfileFileName))
        else { return nil }
        var bytes = profileData
        if let setupData = try? Data(contentsOf: container.appendingPathComponent(tunnelProfileSetupFileName)) {
            bytes.append(setupData)
        }
        return fnv1aHex(bytes)
    }

    private func tunTripleFingerprint(overlay: [String: Any]?, patchParams: [String: Any]?) -> String {
        var doc: [String: Any] = [:]
        doc["profile"] = stagedProfileDigest() ?? "missing"
        if let tun = overlay?["tun"] {
            doc["tun"] = tun
        } else if let tun = patchParams?["tun"] {
            doc["tun"] = tun
        } else if let tun = buildApplyOverlay()["tun"] {
            // v0.1.17 (F1a): a live patch that carries no tun
            // fragment of its own must compare against the same
            // fragment the boot baseline used — the extension's own
            // file-built overlay — not against "absent". Without
            // this, every tun-less live patch read as a tun change.
            doc["tun"] = tun
        } else {
            doc["tun"] = NSNull()
        }
        doc["fakeIpRange"] = effectiveSection(file: dnsFileName, section: "dns")?["fake-ip-range"] ?? NSNull()
        // v0.1.17 (F1a): ONE resolved ipv6 value, compared by value
        // rather than by which source carried it. Before, the
        // fingerprint stored a per-source dict ({overlay, patch,
        // general}); the boot baseline is computed from the
        // extension's own inputs (buildApplyOverlay + the
        // general.json startup patch) while a live check sees the
        // app's request, so the same effective ipv6 produced
        // differently-shaped dicts and the fingerprint reported a
        // change on the first live apply/patch of every run even
        // when nothing had moved. Resolution order matches how the
        // value settles for the core: the apply overlay, then the
        // patch, then the persisted general settings.
        doc["ipv6"] = overlay?["ipv6"]
            ?? patchParams?["ipv6"]
            ?? readSharedJSON(name: generalSettingsFileName)?["ipv6"]
            ?? NSNull()
        if let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) {
            let tun = readTunnelSettings(container: container)
            doc["tunnel"] = [
                "enabled": tun.enabled,
                "stack": tun.stack,
                "mtu": tun.mtu,
                "ipv6": tun.ipv6,
                "ipv6Address": tun.ipv6Address,
                "dns": tun.dns,
                "congestionController": tun.congestionController ?? NSNull(),
            ] as [String: Any]
        }
        if let data = try? JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return "\(doc)"
    }

    /// True when tunnel.json (the iOS VPN TUN switch, the same gate as the
    /// startup tunDisabled throw) disables TUN. On iOS the PacketTunnel owns
    /// the inherited utun via `tun.start`; Flutter's desktop-oriented
    /// `config.apply` overlays always carry `tun.enable = false` on iOS
    /// (`authorizedTunEnable` is desktop-only), so overlay/patch `tun.enable`
    /// must not suppress restarting the inherited runner after `reconcile_tun`.
    private func tunDisabledIn(overlay: [String: Any]?, patchParams: [String: Any]?) -> Bool {
        _ = overlay
        _ = patchParams
        if let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID),
           !readTunnelSettings(container: container).enabled { return true }
        return false
    }

    /// After a forwarded config.apply / config.patch succeeded,
    /// re-start the TUN runner when the triple moved.
    /// No-op when nothing tun-relevant changed, when TUN is
    /// intentionally off, or when there is no runner to restore.
    /// A failed re-start never fails the apply (it succeeded) —
    /// it records the honest "需要重启 VPN" state instead.
    private func maybeRestartChannelTun(after request: [String: Any], mailboxNonce: UUID? = nil,
                                        mailboxGeneration: UUID? = nil, mailboxDeadline: TimeInterval? = nil) async {
        let plan: (fingerprint: String, method: String)?
        do {
            plan = try await mailboxWork(mailboxNonce, mailboxGeneration, mailboxDeadline) {
                guard self.session != 0, self.channelTunFingerprint != nil, !self.isStopping else { return nil }
                let method = request["method"] as? String ?? ""
                // A forwarded whole-file apply carries no overlay;
                // the TUN triple reads from the staged setup overlay
                // the assembled file was rebuilt from.
                let overlay: [String: Any]? = method == "config.apply"
                    ? self.stagedSetupOverlay(
                        container: FileManager.default.containerURL(
                            forSecurityApplicationGroupIdentifier: self.appGroupID))
                    : nil
                let patchParams = method == "config.patch" ? (request["params"] as? [String: Any]) : nil
                let fingerprint = self.tunTripleFingerprint(overlay: overlay, patchParams: patchParams)
                guard fingerprint != self.channelTunFingerprint else { return nil }
                if self.tunDisabledIn(overlay: overlay, patchParams: patchParams) {
                    self.channelTunFingerprint = fingerprint
                    self.clearTunRestartNeeded()
                    Self.log.info("live \(method, privacy: .public) disabled TUN; runner stays stopped by design")
                    return nil
                }
                return (fingerprint, method)
            }
        } catch { return } // revoked/expired work must not touch a newer run
        guard let plan else { return }
        do {
            try await restartChannelTun(mailboxNonce: mailboxNonce, mailboxGeneration: mailboxGeneration,
                                        mailboxDeadline: mailboxDeadline)
            try await mailboxWork(mailboxNonce, mailboxGeneration, mailboxDeadline) {
                self.channelTunFingerprint = plan.fingerprint
                self.clearTunRestartNeeded()
                Self.log.info("TUN runner restarted after live \(plan.method, privacy: .public) (triple changed)")
            }
        } catch {
            try? await mailboxWork(mailboxNonce, mailboxGeneration, mailboxDeadline) {
                let reason = "配置已应用，但 TUN 数据面重启失败（\(error.localizedDescription)）：流量可能不再走代理，请重启 VPN 恢复"
                self.tunRestartNeeded = reason
                self.writeTunRestartNeeded(reason: reason)
                Self.log.error("TUN restart after live \(plan.method, privacy: .public) failed: \(error.localizedDescription, privacy: .public); restart the VPN to restore the data plane")
            }
        }
    }

    /// Rebuilds the TUN runner on the inherited-fd path — the same
    /// data path bootCore uses: re-scan the utun fds, adopt a fresh
    /// dup of one, and re-run tun.start with the boot params
    /// (tunStartParams). A consumed tun.start handle cannot be
    /// re-used, and neither can the fd number itself: the core
    /// closes the descriptor a runner owns when that runner stops,
    /// and tun.start stops the old runner before starting the new
    /// one (see adoptDup(of:) for the pinned-core evidence), so the
    /// rebuild hands over a fresh DUP of the still-open scanned fd
    /// and lets tun.start's own replace close the old runner's dup.
    /// No explicit tun.stop is sent first: start_inherited_tun
    /// performs that stop itself, and a host-side tun.stop
    /// (disable_tun) would additionally rewrite the core's desired
    /// tun state — and on a raw-fd boot it would close the only
    /// utun fd before the rebuild could dup it. A live apply never
    /// touches the network settings, so the interface — and its
    /// fd — is still there; prefer the fd boot adopted when it is
    /// still open (a mid-run scan cannot tell a "new" fd from a
    /// stale one the way boot's pre/post-settings snapshots can),
    /// else the highest current fd, mirroring boot's fallback.
    ///
    /// Before v0.1.15 this opened a FRESH packet channel and re-ran
    /// tun.start on it. That bridge does not deliver packets (its
    /// Swift pump was removed in v0.2.144 — see the boot comment),
    /// so a "successful" rebuild moved the data plane onto a path
    /// that passes nothing, for the rest of the run. From v0.1.15
    /// to v0.1.16 the rebuild re-adopted the raw fd instead, which
    /// the replace inside tun.start then closed under the new
    /// runner (see adoptDup(of:)).
    private func restartChannelTun(mailboxNonce: UUID? = nil, mailboxGeneration: UUID? = nil,
                                   mailboxDeadline: TimeInterval? = nil) async throws {
        let tunStartResult = try await sendCoreRequest(method: "tun.start", params: [:], timeoutSeconds: 60,
            mailboxNonce: mailboxNonce, mailboxGeneration: mailboxGeneration, mailboxDeadline: mailboxDeadline,
            prepareParams: {
                // Preparation and concord_ios_send share one coreQueue turn.
                // An old Task cannot adopt an fd or start TUN in a new boot.
                guard let container = FileManager.default.containerURL(
                    forSecurityApplicationGroupIdentifier: self.appGroupID) else {
                    throw TunnelSetupError.noAppGroup
                }
                let tun = self.readTunnelSettings(container: container)
                guard tun.enabled else { throw TunnelSetupError.tunDisabled }
                let currentFds = self.utunFileDescriptors()
                let tunFd: Int32
                if let adopted = self.adoptedTunFd, currentFds.contains(adopted) { tunFd = adopted }
                else if let highest = currentFds.max() { tunFd = highest }
                else { throw TunnelSetupError.tunFdNotFound }
                guard let handle = self.adoptDup(of: tunFd) else { throw TunnelSetupError.tunAdoptFailed }
                self.adoptedTunFd = tunFd
                return self.tunStartParams(handle: handle, tun: tun)
            })
        try await mailboxWork(mailboxNonce, mailboxGeneration, mailboxDeadline) {
            self.tunStartResultText = String(String(describing: tunStartResult).prefix(200))
            self.tunStartAt = Date()
            self.lastTrafficTotals = nil
            self.lastTrafficEventAt = nil
            Self.log.info("TUN runner rebuilt on inherited fd \(self.adoptedTunFd ?? -1, privacy: .public)")
        }
    }

    /// Writes the restart-needed flag for the app's Dashboard
    /// (TunnelManager.checkTunRestartNeeded reads it).
    private func writeTunRestartNeeded(reason: String) {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) else { return }
        let record: [String: Any] = [
            "reason": reason,
            "updatedAt": Int64(Date().timeIntervalSince1970 * 1000),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: record) else { return }
        try? data.write(to: container.appendingPathComponent(tunRestartNeededFileName), options: .atomic)
    }

    /// Clears the restart-needed flag (successful start / restart).
    private func clearTunRestartNeeded() {
        tunRestartNeeded = nil
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) else { return }
        try? FileManager.default.removeItem(at: container.appendingPathComponent(tunRestartNeededFileName))
    }

    /// Deletes stale snapshot files (interface B8, stop-part) so the
    /// app never shows last-round data as current after the tunnel
    /// stops. The ConcordClient maxAge part (another worker) is the
    /// backstop; deleting here removes the files at the source.
    /// Also clears the TUN restart-needed flag: with the VPN off
    /// there is no data plane to restart.
    private func deleteStaleSnapshots() {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) else { return }
        let snapshots = container.appendingPathComponent("snapshots")
        for name in ["logs", "dns", "route", "engine"] {
            try? FileManager.default.removeItem(at: snapshots.appendingPathComponent("\(name).json"))
        }
        try? FileManager.default.removeItem(at: container.appendingPathComponent(tunRestartNeededFileName))
        tunRestartNeeded = nil
    }

    // MARK: - Shared files (App Group)

    private struct TunnelSettings {
        let enabled: Bool
        let stack: String
        let mtu: Int
        let dns: [String]
        // IPv6 (Settings > 通用): disabled by default. When enabled, the
        // core gets the address below in tun.start and the interface gets
        // the same address plus the IPv6 default route. The default is
        // the core's own DEFAULT_INET6 (upstream crates/engine/src/tun.rs).
        let ipv6: Bool
        let ipv6Address: String
        // Local network (FlClash: 本地网络设置）: CIDRs excluded from
        // the tunnel routes, private-range bypass, DNS hijacking.
        let routeExcludeAddress: [String]
        let bypassPrivateRoute: Bool
        let dnsHijack: Bool
        // Included routes (FlClash Network page "路由地址",
        // tunnel.json "route-address"): the CIDRs that go through the
        // tunnel. Empty means the default route — everything goes
        // through it. Written by the Runner from
        // VpnOptions.routeAddress, which Dart already computed as the
        // user routes minus the excluded ranges, so it is consistent
        // with routeExcludeAddress by construction.
        let routeAddress: [String]
        // TUN override (FlClash tun.dart, via overrides.json): the
        // congestion controller for tun.start. mtu is overridden the
        // same way below; the other tun override keys travel in the
        // config.apply overlay's "tun" fragment, which the core
        // parses into TunConfig (strict-route, udp-timeout, …).
        let congestionController: String?
        // Optional L3 loopback reflection target (e.g. "10.7.0.1" for
        // SideStore / StikDebug / LiveContainer).
        let loopbackAddress: String?
    }

    private func readTunnelSettings(container: URL) -> TunnelSettings {
        let file = container.appendingPathComponent(tunnelSettingsFileName)
        if let data = try? Data(contentsOf: file),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let enabled = json["enabled"] as? Bool ?? true
            let stack = json["stack"] as? String ?? "gvisor"
            let tunOverrides = effectiveOverrides(section: "tun")
            // FlClash PacketTunnelSharedStateStore
            // (PacketTunnelVPNOptions.tunMTU): clamp into
            // 1280...65535 — below 1280 the system drops the IPv6
            // address.
            let mtu = max(1280, min(65535,
                (tunOverrides?["mtu"] as? NSNumber)?.intValue
                    ?? (json["mtu"] as? NSNumber)?.intValue ?? 1500))
            let ipv6 = json["ipv6"] as? Bool ?? false
            let ipv6Address = json["ipv6-address"] as? String ?? "fdfe:dcba:9876::1/126"
            // The tunnel DNS must be the core's own virtual address
            // (198.18.0.2, the next host after the 198.18.0.1/30
            // interface; fdfe:dcba:9876::2 for IPv6) — NOT a real
            // upstream server. The core hijacks every server in
            // tun.start's dns list, so listing a real upstream there
            // (223.5.5.5 / 8.8.8.8) makes the core hijack its OWN
            // upstream queries: they loop back into the tunnel instead
            // of reaching the real server, every lookup fails
            // ("no IP found"), and no traffic flows even though the
            // VPN shows as connected. FlClash/MuYu hardcode 198.18.0.2
            // (PacketTunnelNetworkConfiguration.ipv4DNS); the real
            // upstream stays in the profile's dns.nameserver (DoH).
            // tunnel.json's "dns" is therefore ignored here.
            var dns = ["198.18.0.2"]
            if ipv6 { dns.append("fdfe:dcba:9876::2") }
            let routeExcludeAddress = json["route-exclude-address"] as? [String] ?? []
            let routeAddress = json["route-address"] as? [String] ?? []
            let bypassPrivateRoute = json["bypass-private-route"] as? Bool ?? false
            let dnsHijack = json["dns-hijack"] as? Bool ?? true
            let congestionController = tunOverrides?["congestion-controller"] as? String
                ?? json["congestion-controller"] as? String
            let rawLoopback = (json["loopback-address"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let loopbackAddress = (rawLoopback?.isEmpty == false) ? rawLoopback : nil
            return TunnelSettings(enabled: enabled, stack: stack, mtu: mtu, dns: dns, ipv6: ipv6, ipv6Address: ipv6Address, routeExcludeAddress: routeExcludeAddress, bypassPrivateRoute: bypassPrivateRoute, dnsHijack: dnsHijack, routeAddress: routeAddress, congestionController: congestionController, loopbackAddress: loopbackAddress)
        }
        return TunnelSettings(enabled: true, stack: "gvisor", mtu: 1500, dns: ["198.18.0.2"], ipv6: false, ipv6Address: "fdfe:dcba:9876::1/126", routeExcludeAddress: [], bypassPrivateRoute: false, dnsHijack: true, routeAddress: [], congestionController: nil, loopbackAddress: nil)
    }

    /// Parse a CIDR ("10.0.0.0/8" or "::1/128") into an excluded
    /// route. IPv4 needs a dotted subnet mask; IPv6 takes the prefix
    /// length directly. Returns (nil, nil) for malformed input.
    private func excludedRoute(from cidr: String) -> (v4: NEIPv4Route?, v6: NEIPv6Route?) {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, let prefix = Int(parts[1]) else { return (nil, nil) }
        let address = String(parts[0])
        if address.contains(":") {
            guard (0...128).contains(prefix) else { return (nil, nil) }
            return (nil, NEIPv6Route(destinationAddress: address, networkPrefixLength: NSNumber(value: prefix)))
        }
        guard (0...32).contains(prefix) else { return (nil, nil) }
        let maskValue: UInt32 = prefix == 0 ? 0 : (~UInt32(0) << (32 - prefix))
        let mask = "\(maskValue >> 24 & 0xFF).\(maskValue >> 16 & 0xFF).\(maskValue >> 8 & 0xFF).\(maskValue & 0xFF)"
        return (NEIPv4Route(destinationAddress: address, subnetMask: mask), nil)
    }

    private func ipv4ToUInt32(_ address: String) -> UInt32? {
        let octets = address.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return nil }
        var result: UInt32 = 0
        for part in octets {
            guard let byte = UInt8(part) else { return nil }
            result = (result << 8) | UInt32(byte)
        }
        return result
    }

    private func uint32ToIPv4(_ value: UInt32) -> String {
        "\((value >> 24) & 0xFF).\((value >> 16) & 0xFF).\((value >> 8) & 0xFF).\(value & 0xFF)"
    }

    /// Removes a single IPv4 host (`/32`) from a list of exclude CIDRs by
    /// splitting any IPv4 CIDR that contains `host` into disjoint sibling
    /// prefixes. Non-IPv4 or non-matching CIDRs are kept verbatim.
    private func subtractIPv4Host(_ host: String, from cidrs: [String]) -> [String] {
        guard let hostIP = ipv4ToUInt32(host) else { return cidrs }
        var out: [String] = []
        for cidr in cidrs {
            let parts = cidr.split(separator: "/")
            guard parts.count == 2,
                  !parts[0].contains(":"),
                  let netIP = ipv4ToUInt32(String(parts[0])),
                  let prefix = Int(parts[1]),
                  (0...32).contains(prefix) else {
                out.append(cidr)
                continue
            }
            let mask: UInt32 = prefix == 0 ? 0 : (~UInt32(0) << (32 - prefix))
            let netStart = netIP & mask
            guard (hostIP & mask) == netStart else {
                out.append(cidr)
                continue
            }
            if prefix == 32 {
                continue
            }
            for bit in prefix..<32 {
                let siblingPrefix = bit + 1
                let siblingMask: UInt32 = ~UInt32(0) << (32 - siblingPrefix)
                let flipBit: UInt32 = 1 << (31 - bit)
                let siblingNet = (hostIP ^ flipBit) & siblingMask
                out.append("\(uint32ToIPv4(siblingNet))/\(siblingPrefix)")
            }
        }
        return out
    }

    /// The config.apply overlay, built from the shared files (see
    /// the header comment). Used identically by the startup apply
    /// in bootCore and by live re-applies in handleAppMessage, so
    /// both see the same fragments — including the "tun" fragment
    /// the B1 fingerprint compares.
    private func buildApplyOverlay() -> [String: Any] {
        var overlay: [String: Any] = [:]
        if let mitm = mergedMitmOverlay() {
            overlay["mitm"] = mitm
        }
        if let rules = overlayRules() {
            overlay["rules"] = rules
        }
        // Baked per-profile sections (v0.2.55): when config.yaml
        // carries a baked marker block for dns / ntp / sniffer, the
        // profile's own section IS the baked one — omit that
        // section's overlay key, or the overlay would replace the
        // baked section wholesale at every config.apply (upstream
        // merge.rs) and the baked values would never reach the
        // core. No marker block (today's state for every user)
        // leaves the overlay byte-identical. `tun:` needs no
        // change: no tun overlay exists unless overrides exist.
        let bakedLines = bakedBlockLines()
        if !hasBakedBlock(bakedLines, begin: "# concord-ios 自定义 DNS 开始", end: "# concord-ios 自定义 DNS 结束"),
           let dns = effectiveDnsWithModules() {
            overlay["dns"] = dns
        }
        if !hasBakedBlock(bakedLines, begin: "# concord-ios 自定义 NTP 开始", end: "# concord-ios 自定义 NTP 结束"),
           let ntp = effectiveSection(file: ntpFileName, section: "ntp") {
            overlay["ntp"] = ntp
        }
        if !hasBakedBlock(bakedLines, begin: "# concord-ios 自定义嗅探 开始", end: "# concord-ios 自定义嗅探 结束"),
           let sniffer = effectiveSection(file: snifferFileName, section: "sniffer") {
            overlay["sniffer"] = sniffer
        }
        if let tun = effectiveTunWithModules() {
            overlay["tun"] = tun
        }
        if let hosts = effectiveHostsWithModules() {
            overlay["hosts"] = hosts
        }
        // Module rule providers: the overlay replaces the profile's
        // rule-providers wholesale (upstream merge.rs), so the
        // merged map (profile ∪ module) travels here; see
        // moduleRuleProviders() for the stale-profile fallback.
        if let providers = moduleRuleProviders() {
            overlay["rule-providers"] = providers
        }
        if let generalOverlay = readSharedJSON(name: generalOverlayFileName) {
            for (key, value) in generalOverlay {
                overlay[key] = value
            }
        }
        // General overrides (test-url, geodata-loader, …) are
        // top-level RawConfig keys: they merge straight into the
        // overlay. ipv6 / unified-delay / tcp-concurrent overrides
        // are ALSO in the overlay (so a live re-apply honours them).
        if let generalOverrides = effectiveTopLevelOverrides(section: "general") {
            for (key, value) in generalOverrides {
                overlay[key] = value
            }
        }
        return overlay
    }

    /// The staged profile's lines, for baked-block detection
    /// below. Nil when the container or file is unreadable — then
    /// no block is detected and the overlay is unchanged.
    private func bakedBlockLines() -> [String]? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID),
              let data = try? Data(contentsOf: container.appendingPathComponent(tunnelProfileFileName)),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text.components(separatedBy: "\n")
    }

    /// Whether `lines` carry a baked scoped block between the two
    /// marker lines (both present, end after begin) — the same test
    /// CustomSubscriptionStore.reapplyBakedBlocks uses to carry a
    /// block over. Marker strings are duplicated here because the
    /// extension target cannot see the app's store; they must match
    /// CustomSubscriptionStore.dnsBegin/dnsEnd, ntpBegin/ntpEnd and
    /// snifferBegin/snifferEnd verbatim.
    private func hasBakedBlock(_ lines: [String]?, begin: String, end: String) -> Bool {
        guard let lines,
              let beginIndex = lines.firstIndex(of: begin),
              let endIndex = lines.firstIndex(of: end),
              endIndex > beginIndex else { return false }
        return true
    }

    /// module-mitm.json, deliberately never read on the Flutter path.
    ///
    /// Decision (v0.1.11, part 2 — Option C): the extension does NOT
    /// emit mitm.module-policy, and does NOT source any module state
    /// from this file. The reasons, all verified in code:
    ///
    /// - Dart never writes this file (lib/common/mitm_sync.dart).
    ///   Any copy in the App Group is Swift-era stale, and the app
    ///   already quarantines it at startup
    ///   (CoreController.cleanupLegacyOverlayFiles,
    ///   lib/core/controller.dart: the file is in
    ///   legacyOverlayFileNames). Reading it here would re-inject
    ///   stale module rules, lists, network edits and providers
    ///   into every config.apply — a stale rule naming a proxy or
    ///   policy the current config no longer has rejects the whole
    ///   apply (the 2026-12-04 13:24 failure mechanism).
    /// - The YAML already carries both halves of the module channel:
    ///   `mitm.modules[]` (lib/common/task.dart, _makeRealProfileTask)
    ///   and the resolved `mitm.module-policy` (same function), and
    ///   extensionConfigYaml (lib/common/yaml.dart) passes the `mitm`
    ///   section through untouched — only provider `path`s are
    ///   stripped. The Core parses the module texts itself out of
    ///   its own home (`<home>/mitm/modules/`, upstream
    ///   `module_texts`) on config.apply; the host only maps the
    ///   policy names the module rules leave to it
    ///   (MitmModuleRead.namedPolicies). The YAML's top-level
    ///   `rules` never carry module rules
    ///   (test/common/task_test.dart), so there is nothing here to
    ///   map a policy for.
    /// - Swift 249 needs the overlay path only because its YAML
    ///   carries neither `mitm.modules[]` nor `module-policy`
    ///   (CustomProfileStore.buildConfigYAML emits no `mitm`
    ///   section at all — its module flow is module-mitm.json plus
    ///   exit-targets.json, overlay-only). "Mirror Swift 249"
    ///   therefore does NOT mean copying its five `module-policy`
    ///   lines: emitting one here would need a non-empty overlay
    ///   `mitm`, and the overlay replaces the profile's `mitm`
    ///   wholesale (upstream merge.rs, per the header comment and
    ///   lib/common/mitm_sync.dart) — which would DROP the YAML's
    ///   own `modules[]` and `module-policy`, the opposite of the
    ///   goal. And the overlay's top-level module rules would
    ///   double-apply: the Core already applies them from
    ///   `module_texts`.
    /// - What the Core itself does with module rules / rule-sets
    ///   from `module_texts` is not verifiable from this VM (no
    ///   Rust core source here); this guard is chosen precisely
    ///   because it cannot break the YAML path — it only stops the
    ///   extension from adding a second, stale copy of it. The
    ///   in-app Core applies the built config itself
    ///   (CoreController.setupConfig passes the built rawConfig as
    ///   the apply overlay), so the extension must see the same
    ///   config, not a stale overlay of the module channel.
    ///
    /// Returns nil always. If a future Dart version ever writes
    /// this file, delete this guard and read it again.
    private func moduleMitmJSON() -> [String: Any]? { nil }

    /// The MITM overlay for config.apply.
    ///
    /// Returns nil always, deliberately. Flutter's generated YAML
    /// always carries a complete `mitm` section (coreJson + modules[]
    /// + resolved module-policy, task.dart), so an overlay mitm can
    /// only ever HURT: a non-empty overlay `mitm` replaces the
    /// profile's `mitm` wholesale (core merge.rs), dropping the
    /// YAML's own modules[] + module-policy. The only file this
    /// ever reads is a stale Swift-era mitm.json left in the shared
    /// container (Dart never writes it; the startup cleanup moves
    /// it to legacy-backup-* but init-skipped paths can leave it
    /// behind). The modules' half is always nil too
    /// (moduleMitmJSON() above; the YAML carries the modules).
    /// If a future Dart version ever needs an overlay mitm, delete
    /// this guard and read it again — with a freshness check.
    private func mergedMitmOverlay() -> [String: Any]? { nil }

    /// The enabled modules' merged rules, for the overlay's
    /// top-level "rules" (the core prepends them before the
    /// profile's own rules). Always nil on the Flutter path:
    /// moduleMitmJSON() never returns a file to read rules from.
    private func moduleRules() -> [String]? {
        guard let modules = moduleMitmJSON(),
              let rules = modules["rules"] as? [String], !rules.isEmpty else { return nil }
        return rules
    }

    /// The overlay's top-level "rules": the enabled modules' merged
    /// rules FIRST, then the user's added rules (FlClash
    /// rawConfig['rules'] = [...mitm.rules, ...rules] — rules here
    /// already has the added rules first). The core prepends overlay
    /// rules before the profile's own, so on a conflict the module
    /// rule wins, like FlClash. Nil when there are none.
    private func overlayRules() -> [String]? {
        var rules: [String] = []
        if let modules = moduleRules() {
            rules.append(contentsOf: modules)
        }
        if let added = readSharedJSONArray(name: addedRulesFileName) {
            rules.append(contentsOf: added)
        }
        // FINAL has no core branch (build_cond) — a FINAL line
        // makes the core reject the whole config. Rewrite it to
        // MATCH (same "last rule wins" position); the stored
        // strings keep FINAL so the editor still shows what the
        // author wrote (v0.2.188, G8). ExtendConfigStore has a
        // copy of this helper (separate target).
        rules = rules.map { Self.rewriteFinalRule($0) }
        return rules.isEmpty ? nil : rules
    }

    /// Rewrite a stored rule line's leading FINAL to MATCH (see
    /// overlayRules above).
    private static func rewriteFinalRule(_ line: String) -> String {
        guard let comma = line.firstIndex(of: ",") else { return line }
        let head = line[..<comma].trimmingCharacters(in: .whitespaces)
        guard head.uppercased() == "FINAL" else { return line }
        return "MATCH" + line[comma...]
    }

    // MARK: - Module network + rule providers (module-mitm.json)
    //
    // The store writes the enabled modules' merged network edits
    // ("network") and rule providers ("rule-providers" +
    // "module-rule-providers" + "profileDigest") into
    // module-mitm.json; this section applies them to the overlay
    // at every config.apply. The edits run over the overlay's OWN
    // effective sections (dns.json / hosts.json / the tun
    // overrides) — those ARE the profile's lists as the core sees
    // them, because the overlay replaces the profile's dns / hosts
    // / tun wholesale (upstream merge.rs: the merged document
    // keeps only the overlay's keys plus the profile's proxies,
    // proxy-groups, sub-rules and rules). The module's
    // bypass-domain has no such section: the core names it "the
    // host's proxy bypass list" (config/src/mitm/module/
    // network.rs), and this host is a packet tunnel with no proxy
    // bypass list, so it is carried for consent only and never
    // written here.

    /// The merged module network edits from module-mitm.json, if any.
    /// Always nil on the Flutter path (moduleMitmJSON()).
    private func moduleNetwork() -> [String: Any]? {
        guard let modules = moduleMitmJSON(),
              let network = modules["network"] as? [String: Any], !network.isEmpty else { return nil }
        return network
    }

    /// MitmListEdit.applyTo, over the overlay's own list: `before`
    /// ahead, `after` behind, `replace` dropping the current list;
    /// duplicates removed, order kept.
    private func applyModuleListEdit(_ edit: [String: Any], to current: [String]) -> [String] {
        let replace = edit["replace"] as? Bool ?? false
        let before = edit["before"] as? [String] ?? []
        let after = edit["after"] as? [String] ?? []
        var out: [String] = []
        for value in before + (replace ? [] : current) + after where !out.contains(value) {
            out.append(value)
        }
        return out
    }

    /// The effective dns section with the modules' network edits
    /// applied: the edits run over dns.json, then the dns overrides
    /// merge over the result, so a user's explicit override still
    /// wins on a key it sets. Nil when the section stays empty.
    private func effectiveDnsWithModules() -> [String: Any]? {
        var base = readSharedJSON(name: dnsFileName) ?? [:]
        if let network = moduleNetwork() {
            for key in ["nameserver", "default-nameserver", "fake-ip-filter"] {
                if let edit = network[key] as? [String: Any] {
                    base[key] = applyModuleListEdit(edit, to: base[key] as? [String] ?? [])
                }
            }
            if let policy = network["nameserver-policy"] as? [[String: Any]] {
                var map = base["nameserver-policy"] as? [String: Any] ?? [:]
                for entry in policy {
                    guard let domain = entry["domain"] as? String,
                          let values = entry["values"] as? [String], !values.isEmpty else { continue }
                    map[domain] = values.count == 1 ? values[0] : values
                }
                base["nameserver-policy"] = map
            }
        }
        if let overrides = effectiveOverrides(section: "dns") {
            deepMerge(into: &base, overrides)
        }
        return base.isEmpty ? nil : base
    }

    /// The effective hosts map with the modules' host entries
    /// applied: a module entry replaces the same-domain entry
    /// (the fork applies module hosts over the profile's, and
    /// hosts.json stands in for the profile's hosts here). One
    /// value writes as a string, several as a list — the core
    /// reads both (hosts.rs value_to_strings). Nil when empty.
    private func effectiveHostsWithModules() -> [String: Any]? {
        var base = readSharedJSON(name: hostsFileName) ?? [:]
        if let network = moduleNetwork(),
           let entries = network["hosts"] as? [[String: Any]] {
            for entry in entries {
                guard let domain = entry["domain"] as? String,
                      let values = entry["values"] as? [String], !values.isEmpty else { continue }
                base[domain] = values.count == 1 ? values[0] : values
            }
        }
        return base.isEmpty ? nil : base
    }

    /// The effective tun fragment with the modules' routes
    /// applied: included routes union with the fragment's
    /// (an override's routes are kept, the module's add to them),
    /// and the exclude edit runs over the fragment's list. Nil
    /// when the fragment stays empty, so a profile with no tun
    /// overrides and no module routes still sends no "tun" key.
    private func effectiveTunWithModules() -> [String: Any]? {
        var base = effectiveSection(file: nil, section: "tun") ?? [:]
        if let network = moduleNetwork() {
            if let routes = network["route-address"] as? [String], !routes.isEmpty {
                var current = base["route-address"] as? [String] ?? []
                for route in routes where !current.contains(route) { current.append(route) }
                base["route-address"] = current
            }
            if let edit = network["route-exclude-address"] as? [String: Any] {
                base["route-exclude-address"] = applyModuleListEdit(edit, to: base["route-exclude-address"] as? [String] ?? [])
            }
        }
        return base.isEmpty ? nil : base
    }

    /// The rule providers for the overlay: the merged map
    /// (profile ∪ module) from module-mitm.json when it was
    /// computed against the config.yaml in force, else the
    /// module-only map. The overlay REPLACES the profile's
    /// rule-providers wholesale (upstream merge.rs), so emitting
    /// only the module providers would drop the profile's own and
    /// break its RULE-SET rules — and emitting a rule without its
    /// provider fails config.apply outright (UnknownRuleSet). A
    /// stale merged map is never emitted: after a profile switch
    /// the module-only map keeps the module rules working while
    /// the profile's own providers wait for the next module
    /// refresh (nothing re-reads the new profile's providers on a
    /// switch — see the report). Always nil on the Flutter path
    /// (moduleMitmJSON()): the profile's own providers come from
    /// the YAML.
    private func moduleRuleProviders() -> [String: Any]? {
        guard let modules = moduleMitmJSON(),
              let merged = modules["rule-providers"] as? [String: Any], !merged.isEmpty else { return nil }
        if let digest = modules["profileDigest"] as? String,
           digest == profileDigestNow() {
            return merged
        }
        return modules["module-rule-providers"] as? [String: Any]
    }

    /// FNV-1a of the staged profile + setup bytes the next apply will use
    /// (nil when unreadable — treated as a digest mismatch).
    private func profileDigestNow() -> String? {
        stagedProfileDigest()
    }

    private func readSharedJSONArray(name: String) -> [String]? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) else { return nil }
        let file = container.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            return nil
        }
        return json
    }

    private func readSharedJSON(name: String) -> [String: Any]? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) else { return nil }
        let file = container.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json
    }

    /// The controller secret shared with the app (v0.2.128 item 2):
    /// read tunnel-controller.json from the App Group container,
    /// generate a random one and write it when the file is missing
    /// or holds no secret — the app runs the same ensure step, so
    /// whichever side runs first creates it.
    private func tunnelControllerSecret() -> String {
        let fileName = "tunnel-controller.json"
        if let existing = readSharedJSON(name: fileName),
           let secret = existing["secret"] as? String, !secret.isEmpty {
            return secret
        }
        let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        if let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID) {
            let file = container.appendingPathComponent(fileName)
            if let data = try? JSONSerialization.data(withJSONObject: ["secret": generated]) {
                try? data.write(to: file, options: .atomic)
            }
        }
        return generated
    }

    // MARK: - Override framework (OverrideStore / overrides.json)
    //
    // overrides.json holds the global overrides plus one entry per
    // profile UUID and the active profile id. A section's effective
    // value is its base file (if any) with the global overrides,
    // then the active profile's overrides, merged over it. Dotted
    // key paths ("fallback-filter.geoip", "sniff.HTTP") expand into
    // nested maps. The tun fragment has no base file: only overrides
    // exist (the device itself is owned by tun.start / tunnel.json).

    private func readOverrides() -> [String: Any]? {
        readSharedJSON(name: overridesFileName)
    }

    private func effectiveOverrides(section: String) -> [String: Any]? {
        guard let doc = readOverrides() else { return nil }
        var merged: [String: Any] = [:]
        if let global = doc["global"] as? [String: Any],
           let keys = global[section] as? [String: Any] {
            mergeDotted(into: &merged, keys)
        }
        if let active = doc["activeProfileId"] as? String,
           let profiles = doc["profiles"] as? [String: Any],
           let profile = profiles[active] as? [String: Any],
           let keys = profile[section] as? [String: Any] {
            mergeDotted(into: &merged, keys)
        }
        return merged.isEmpty ? nil : merged
    }

    private func effectiveSection(file: String?, section: String) -> [String: Any]? {
        var base = file.flatMap { readSharedJSON(name: $0) } ?? [:]
        if let overrides = effectiveOverrides(section: section) {
            deepMerge(into: &base, overrides)
        }
        return base.isEmpty ? nil : base
    }

    private func effectiveTopLevelOverrides(section: String) -> [String: Any]? {
        effectiveOverrides(section: section)
    }

    private func mergeDotted(into dict: inout [String: Any], _ keys: [String: Any]) {
        for (key, value) in keys {
            let parts = key.split(separator: ".").map(String.init)
            assignDotted(into: &dict, parts: parts, value: value)
        }
    }

    private func assignDotted(into dict: inout [String: Any], parts: [String], value: Any) {
        guard let first = parts.first else { return }
        if parts.count == 1 {
            dict[first] = value
            return
        }
        var child = dict[first] as? [String: Any] ?? [:]
        assignDotted(into: &child, parts: Array(parts.dropFirst()), value: value)
        dict[first] = child
    }

    private func deepMerge(into base: inout [String: Any], _ overrides: [String: Any]) {
        for (key, value) in overrides {
            if var baseChild = base[key] as? [String: Any],
               let overrideChild = value as? [String: Any] {
                deepMerge(into: &baseChild, overrideChild)
                base[key] = baseChild
            } else {
                base[key] = value
            }
        }
    }
}
