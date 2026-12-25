part of '../action.dart';

enum _SetupTaskResult { completed, handoffToCoreRestart, failed }

typedef _SetupInputs = (
  SetupState,
  PatchClashConfig,
  NetworkProps,
  SetupParams,
  Tailscale,
);

typedef BuiltProfile = ({
  String yaml,
  String md5,
  ConfigCounts counts,
  SetupBase? base,
  // The built config as a map, straight from the build (no YAML
  // re-parse): a script or custom profile has no base, so its overlay
  // for the extension is this map, not a parse-back of the YAML.
  Map<String, dynamic>? overlay,
});

class _RunRequest {
  final bool running;
  final bool initialize;

  /// Adopts a run the Android service has, config and groups alike.
  final bool resume;
  final DateTime? previousStartTime;

  const _RunRequest({
    required this.running,
    required this.initialize,
    required this.resume,
    required this.previousStartTime,
  });
}

const _trafficLapse = Duration(milliseconds: 1500);

const _closestBeats = Duration(milliseconds: 500);

int _nextRunTime(int? shown, Duration elapsed) {
  final rounded = (elapsed.inMilliseconds / 1000).round() * 1000;
  if (shown == null) {
    return rounded;
  }
  final next = shown + 1000;
  return (next - elapsed.inMilliseconds).abs() > 1000 ? rounded : next;
}

@Riverpod(keepAlive: true)
class SetupAction extends _$SetupAction with ServiceListener {
  CoreController get _core => ref.read(coreHandlerProvider);

  Timer? _runtimeTimer;
  final _setupScheduler = SerialTaskScheduler();
  final _listenerScheduler = SerialTaskScheduler();
  _RunRequest? _latestRunRequest;
  Future<void>? _initialRun;
  DateTime? _startTime;
  DateTime? _runTimeMovedAt;
  var _resumeOnRestart = false;
  var _exiting = false;
  var _tunnelWasConnected = false;
  _SetupInputs? _appliedInputs;

  /// The Core rejected the last apply and fell back to its built-in
  /// default, so it no longer runs the last-good config: an unchanged
  /// config must be pushed again instead of skipped by its md5.
  var _coreFellBack = false;
  var _lastPushDuration = Duration.zero;
  var _pendingForceApply = false;

  /// The applied profile's base (MuYu appliedProfileBaseProvider): the
  /// profile file the Runner forwards to the extension in the tunnel
  /// start options, with the overlay the Core merges over it. Set by a
  /// successful _setupConfig; a failed build keeps the last-good base,
  /// so a VPN tap after it still boots the last-good config instead of
  /// nothing. Cleared only when there is genuinely no profile at all.
  /// When no _setupConfig has succeeded yet in this session, _start
  /// falls back to the current profile's file with an empty overlay —
  /// see [_ensureForwardableBase].
  SetupBase? _appliedBase;

  /// The last startup diagnostic already logged and shown, so the sync
  /// start failure and the Runner's stopped report for the same run do
  /// not produce two identical dialogs.
  String? _lastStartupDiagnosticKey;
  DateTime? _lastStartupDiagnosticAt;

  /// The Runner's full start error for the run in flight (domain +
  /// code + description): the init failure (e.g. saveToPreferences)
  /// or the stopped report's errorDetail. Cleared at the start of
  /// every run so a dialog never shows a previous run's cause.
  String? _latestStartErrorDetail;

  Future<void> _loadConfigWarnings() async {
    try {
      final warnings = await _core.getConfigWarnings();
      ref.read(configWarningsStateProvider.notifier).report(warnings);
    } catch (error) {
      commonPrint.log(
        'config warnings unavailable: ${compactError(error)}',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }

  /// Log the Core's own MITM module verdict after an apply / tunnel start:
  /// which modules are in force and why the rest are not. The YAML and the
  /// file sync can both look right while the Core still refuses a module
  /// (unreadable file, duplicate name, unmet requirement), and only the
  /// Core's own status tells which. Best-effort: a failed query only logs.
  ///
  /// Also logs what the app merged into the profile's `mitm.hostname` for
  /// each enabled module (`; merged: BodianMusic[22]:bd-api.kuwo.cn, ...`):
  /// the count is the decrypt-list entries the config build produced for
  /// that module, and the host after the colon is the first of them. A
  /// module in force with `[0]` here means the merge produced nothing for
  /// it — the decrypt list is empty even though the Core loaded the module
  /// — which is exactly the v0.1.51/v0.1.52 failure (bd-api.kuwo.cn stayed
  /// `mitm=false`). This line is in the exported log on every apply and
  /// tunnel start, unlike the `MITM modules:` line, which only appears
  /// while `_setupConfig` builds and so is missing from a log exported
  /// after a plain VPN restart.
  ///
  /// And whether those merged hostnames reached the config the extension
  /// boots from (`; synced: overlay[22]:bd-api.kuwo.cn=yes,
  /// file[22]:bd-api.kuwo.cn=yes`): the synced overlay's and the forwarded
  /// profile file's `mitm.hostname` counts, and whether the first merged
  /// hostname is in each. This is the half the `merged:` part cannot see —
  /// a merged [22] with a synced overlay[0] means the merge never left
  /// the app, and a synced overlay[22] with `mitm=false` on-device means
  /// the break is past the sync, in the extension or the Core.
  ///
  /// And the MITM authority the built config carries (`; auth:
  /// decrypt-tls=true, fp=XXXXXXXX, mitm=on`): the trust gate is the one
  /// thing that blocks ALL 443 decryption regardless of the hostname list
  /// (the Core's `match_tcp` returns false without authority), so a
  /// `fp=none` here with `mitm=false` on-device means the break is the
  /// trust gate, not the merge or the sync.
  Future<void> _logMitmModuleStatus() async {
    // Only ask when the Core is actually connected. CoreClient.call waits
    // for the transport (a 10s timer) before it answers, and in tests that
    // timer never fires under fakeAsync, so an unguarded query fails the
    // suite with a pending Timer. In production the apply / tunnel start
    // that just succeeded means the Core is connected, so the guard costs
    // nothing there.
    if (ref.read(coreStatusProvider) != CoreStatus.connected) return;
    try {
      final modules = await _core.api.getMitmModuleStatus();
      if (modules.isEmpty) {
        commonPrint.log('MITM module status: Core reports no modules');
        return;
      }
      final merged = await _mergedMitmHostnames();
      final synced = await _syncedMitmHostnames();
      final auth = mitmAuthSummary(ref.read(patchClashConfigProvider).mitm);
      // The CA the 选项 card names (app-core certificate), as the
      // same fingerprint prefix: card/auth/overlay/mirror must all
      // agree, and the card's subject suffix is serial-derived, so
      // only this prefix can be compared with the rest.
      final card = mitmFingerprintPrefix(
        ref.read(mitmCaProvider).value?.fingerprint,
      );
      // The overlay half of the authority: `auth:` reads the patch
      // config, so only this proves what the extension was actually
      // handed (enable / decrypt-tls / pinned fingerprint / the
      // hostname list's exclusions and order).
      final overlay = mitmOverlaySummary(_appliedBase?.overlay);
      final status = modules.map((module) {
        final parts = <String>['${module.name}:inForce=${module.inForce}'];
        if (module.problem != null) {
          parts.add('problem=${module.problem}(${module.problemDetail ?? ''})');
        }
        if (module.off != null) parts.add('off=${module.off}');
        if (module.refusedRules.isNotEmpty) {
          parts.add('refused=${module.refusedRules.length}');
        }
        return parts.join(',');
      }).join('; ');
      commonPrint.log(
        'MITM module status: $status${merged == null ? '' : '; merged: $merged'}${synced == null ? '' : '; synced: $synced'}; auth: $auth; card: $card; overlay: $overlay',
      );
    } catch (error) {
      commonPrint.log(
        'MITM module status: query failed: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
  }

  /// Whether the merged hostnames reached the config the extension boots
  /// from, as `overlay[N]:<firstHost>=yes/no, file[M]:<firstHost>=yes/no`,
  /// or null when there is no applied base or no merged hostname to check.
  /// The overlay is the map `_syncSharedState` forwards; the file is the
  /// profile the Runner reads and forwards as the `profile` start option.
  /// Best-effort: a failed read only drops this part of the log.
  Future<String?> _syncedMitmHostnames() async {
    try {
      final base = _appliedBase;
      if (base == null) return null;
      final profileId = ref.read(currentProfileIdProvider);
      final setupState = await ref.read(
        setupStateProvider(profileId).future,
      );
      final firstMerged = setupState.mitmModules
          .where((module) => module.enabled)
          .expand((module) => module.hostname)
          .firstOrNull;
      if (firstMerged == null) return null;
      final overlayHosts = mitmHostnamesOf(base.overlay);
      final overlayPart =
          'overlay[${overlayHosts.length}]:$firstMerged=${overlayHosts.contains(firstMerged) ? 'yes' : 'no'}';
      var filePart = 'file[?]:$firstMerged=no';
      try {
        final fileText = await File(base.path).readAsString();
        final fileConfig = loadPlainYaml(fileText);
        if (fileConfig is Map) {
          final fileHosts = mitmHostnamesOf(fileConfig);
          filePart =
              'file[${fileHosts.length}]:$firstMerged=${fileHosts.contains(firstMerged) ? 'yes' : 'no'}';
        }
      } catch (_) {
        // A missing or unreadable file leaves the file part unknown.
      }
      return '$overlayPart, $filePart';
    } catch (_) {
      return null;
    }
  }

  /// What the config build merged into `mitm.hostname` per enabled module,
  /// as `Name[count]:firstHost`, or null when the setup state cannot be
  /// read. Best-effort: a failed read only drops this part of the log.
  Future<String?> _mergedMitmHostnames() async {
    try {
      final profileId = ref.read(currentProfileIdProvider);
      final setupState = await ref.read(
        setupStateProvider(profileId).future,
      );
      final names = {
        for (final module in ref.read(mitmModulesProvider).value ??
            const <MitmModule>[])
          '${module.id}': module.name,
      };
      final parts = [
        for (final source in setupState.mitmModules)
          if (source.enabled)
            '${names[source.name] ?? source.name}[${source.hostname.length}]:${source.hostname.firstOrNull ?? '-'}',
      ];
      return parts.isEmpty ? null : parts.join(', ');
    } catch (_) {
      return null;
    }
  }

  @override
  void build() {
    ref.onDispose(_stopRuntimeTicker);
    // iOS only: AndroidManager owns the stopped report on Android. On
    // iOS no one else listens, and the report is the only signal that a
    // tunnel which started (startVPNTunnel returned true) later died in
    // the extension — e.g. config.apply rejected — with the cause in
    // vpn-startup.json.
    if (system.isIOS) {
      service?.addListener(this);
      ref.onDispose(() => service?.removeListener(this));
    }
    ref.listen(trafficsProvider, (_, _) => _tickWithTraffic());
    ref.listen(appVisibleProvider, (_, _) => _syncRuntimeTicker());
    ref.listen(screensSeenProvider, (_, _) => _syncRuntimeTicker());
    ref.listen(
      appSettingProvider.select((state) => state.showTrayTitle),
      (_, _) => _syncRuntimeTicker(),
    );
  }

  /// The clock and the chart move with every sample; the macOS menu bar title,
  /// all a hidden window shows, needs only the samples that change it.
  TrafficFeed get _trafficFeed {
    if (_exiting || _startTime == null || !ref.read(screensSeenProvider)) {
      return TrafficFeed.off;
    }
    if (ref.read(appVisibleProvider)) {
      return TrafficFeed.everySecond;
    }
    final titled =
        system.isMacOS &&
        !ref.read(safeModeProvider) &&
        ref.read(appSettingProvider).showTrayTitle;
    return titled ? TrafficFeed.changesOnly : TrafficFeed.off;
  }

  SetupParams get _setupParams => SetupParams(
    selectedMap: ref.read(selectedMapProvider),
    options: ref.read(coreOptionsProvider),
    host: hostSettingsOf(
      ref.read(patchClashConfigProvider),
      credential: ref.read(hostCredentialProvider),
      safeMode: ref.read(safeModeProvider),
    ),
  );

  // The selection reaches the Core through changeProxy and the host settings
  // through a patch, not through an apply.
  SetupParams get _appliedParams =>
      _setupParams.copyWith(selectedMap: const {}, host: null);

  Future<bool> fullSetup() async {
    if (!ref.read(initProvider)) return true;
    ref.read(proxiesActionProvider.notifier).cancelDelayTests();
    ref.read(delayDataSourceProvider.notifier).value = {};
    final setupResult = applyProfile(force: true);
    ref.read(logsProvider.notifier).value = FixedList(maxLogsLength);
    ref.read(requestsProvider.notifier).value = ConnectionLog(
      maxRequestsLength,
    );
    ref.read(dnsQueriesProvider.notifier).value = FixedList(
      maxDnsQueriesLength,
    );
    ref.read(dnsQueryCountProvider.notifier).value = 0;
    ref.read(requestCountProvider.notifier).value = 0;
    try {
      return await setupResult;
    } catch (e, s) {
      commonPrint.log('fullSetup ===> ${compactError(e)}, $s');
      return false;
    }
  }

  void _setLocalRunning(bool running) {
    _stopRuntimeTicker();
    if (!running) {
      _startTime = null;
      ref.read(commonActionProvider.notifier).setTrafficFeed(TrafficFeed.off);
      debouncer.cancel(FunctionTag.applyProfile);
      _pendingForceApply = false;
      _updateRunTime();
      return;
    }

    _startTime ??= clock.now();
    _updateRunTime();
    _syncRuntimeTicker();
  }

  /// Exit closes the window before the Core; a hidden window would otherwise
  /// open a fresh menu bar title watch on a Core that is about to go.
  void endTrafficFeedForExit() {
    _exiting = true;
    _syncRuntimeTicker();
  }

  void _syncRuntimeTicker() {
    final feed = _trafficFeed;
    ref.read(commonActionProvider.notifier).setTrafficFeed(feed);
    if (feed != TrafficFeed.everySecond) {
      _stopRuntimeTicker();
      return;
    }
    if (_runtimeTimer != null) {
      return;
    }
    _tickOnItsOwn();
  }

  void _tickOnItsOwn() {
    _refreshRunningState();
    _runtimeTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _refreshRunningState(),
    );
  }

  void _tickWithTraffic() {
    final timer = _runtimeTimer;
    if (timer == null) {
      return;
    }
    timer.cancel();
    _refreshRunningState();
    _runtimeTimer = Timer(_trafficLapse, _tickOnItsOwn);
  }

  void _stopRuntimeTicker() {
    _runtimeTimer?.cancel();
    _runtimeTimer = null;
  }

  void _refreshRunningState() {
    _updateRunTime();
  }

  void _updateRunTime() {
    final startTime = _startTime;
    final runTime = ref.read(runTimeProvider.notifier);
    if (startTime == null) {
      _runTimeMovedAt = null;
      runTime.value = null;
      return;
    }
    final now = clock.now();
    final movedAt = _runTimeMovedAt;
    // A sample landing just after the ticker's own beat is the same second.
    if (movedAt != null && now.difference(movedAt) < _closestBeats) {
      return;
    }
    _runTimeMovedAt = now;
    runTime.value = _nextRunTime(runTime.value, now.difference(startTime));
  }

  @protected
  Future<DateTime?> serviceStartTime() async => service?.getRunTime();

  /// Writes the MITM module files the extension Core reads out of the
  /// App Group into it (see [MitmExtensionSync]). The config itself no
  /// longer travels this way: the extension boots from the profile the
  /// Runner forwards in the tunnel start options (see [_syncSharedState]),
  /// so this sync carries no config file any more. Best-effort: a failure
  /// is logged and the in-app Core apply below still runs.
  Future<void> _syncExtensionConfig(
    String yamlString, {
    MitmExtensionSync? mitmSync,
  }) async {
    if (!system.isIOS) return;
    // The extension Core decrypts with the CA in the App Group home:
    // mirror the app-private CA first, so the tunnel never starts
    // with a forked CA (Swift 251 mirrorCAFiles at
    // TunnelManager.start:603; MuYu syncIOSSharedFiles at
    // setupConfig). Best-effort: a mirror failure only logs.
    try {
      await mirrorMitmCAFiles();
    } catch (error) {
      commonPrint.log(
        'mirror MITM CA: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
    // A sync that could not be built must not run with empty file lists:
    // the Runner sweeps what no module names, so an empty list would
    // delete every module text from the App Group and the extension Core
    // would read them all as unreadable. Keep the files that are there
    // instead; the next successful setup re-syncs them.
    if (mitmSync == null) {
      commonPrint.log(
        'sync extension config: no module sync built, keeping App Group files',
        logLevel: LogLevel.warning,
      );
      return;
    }
    String error = '';
    try {
      error =
          await service?.syncConfig(
            extensionConfigYaml(yamlString),
            mitmSync: mitmSync,
          ) ??
          '';
    } catch (e) {
      error = e.toString();
    }
    if (error.isNotEmpty) {
      commonPrint.log(
        'sync extension config: $error',
        logLevel: LogLevel.error,
      );
    }
  }

  /// Guarantees a tap can forward a profile even when no _setupConfig
  /// has succeeded yet in this session: _appliedBase is only set by a
  /// successful _setupConfig, and the launch-time one fails silently
  /// (safeRun swallows a failed profile build, _restoreStatus ignores
  /// the result), so a first tap after such a launch reaches _start
  /// with no base, _syncSharedState merges nothing, and — with no
  /// staged profile on a fresh install — the extension fails loudly
  /// with TunnelSetupError.noConfig ("尚未导入订阅") even though the app
  /// has a subscription. Worse, the _startCoreRunning exception skips
  /// the inputsApplied repair below, so retapping never heals it.
  ///
  /// The fallback is deliberately cheap — no profile rebuild, no Core
  /// call, no apply — so it cannot disturb start/stop sequencing the
  /// way the abandoned full-apply F2 did: the current profile's file
  /// with an empty overlay. The extension applies the subscription
  /// file as-is (its own proxies/groups/rules) plus its
  /// buildApplyOverlay (MITM/DNS fragments), so the tunnel comes up;
  /// the post-start inputsApplied repair then runs the full _setupConfig
  /// in the background and the next start forwards the built overlay.
  /// Only for plain file/url profiles: a custom profile has no file,
  /// and a script profile's file is not its config (the script
  /// transforms it) — for those there is nothing safe to forward, and
  /// the start fails loudly as before. Best-effort: any failure here
  /// leaves the start exactly as it was.
  Future<void> _ensureForwardableBase() async {
    if (_appliedBase != null || !system.isIOS) {
      return;
    }
    try {
      final profile = ref.read(currentProfileProvider);
      final profileId = profile?.id;
      if (profileId == null ||
          profile?.type == ProfileType.custom ||
          profile?.scriptId != null) {
        return;
      }
      final path = await appPath.getProfilePath(profileId.toString());
      final file = File(path);
      if (!await file.exists() || await file.length() == 0) {
        return;
      }
      // The extension assembles the whole file from the overlay, so
      // the fallback forwards the profile parsed whole; an
      // unparseable file forwards an empty overlay and the extension
      // applies the staged file as-is.
      Map<String, dynamic> overlay;
      try {
        overlay = await _core.readConfig(profileId);
      } catch (_) {
        overlay = const {};
      }
      _appliedBase = SetupBase(path: path, overlay: overlay);
      commonPrint.log(
        'start without an applied base: forwarding the profile file '
        'as-is (the next successful setup replaces it)',
        logLevel: LogLevel.warning,
      );
    } catch (_) {
      // Best-effort only: a missing profile or unreadable file leaves
      // the start to fail loudly as before.
    }
  }

  /// Syncs the shared state the extension boots from (MuYu
  /// _syncSharedState): the Runner stores it in the App Group
  /// UserDefaults and forwards the profile it names in the tunnel start
  /// options, so the tunnel boots from the config of this start — not
  /// from a file an earlier, possibly failed build synced. Cheap (one
  /// state serialization + defaults write): it never rebuilds the
  /// profile or touches the Core, so unlike the abandoned full-apply F2
  /// it cannot disturb start/stop sequencing. Best-effort: a failure is
  /// logged and the start goes on — the extension then falls back to
  /// the profile it staged at the previous start.
  Future<void> _syncSharedState({bool clearProfile = false}) async {
    if (!system.isIOS) {
      return;
    }
    try {
      final state = ref.read(sharedStateProvider);
      final jsonMap = state.toIOSStartJson(
        base: _appliedBase,
        clearProfile: clearProfile,
      );
      final syncError =
          await service?.syncStateJson(json.encode(jsonSafe(jsonMap))) ?? '';
      if (syncError.isNotEmpty) {
        commonPrint.log(
          'sync shared state failed: $syncError',
          logLevel: LogLevel.warning,
        );
      }
    } catch (error) {
      commonPrint.log(
        'sync shared state failed: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
  }

  Future<void> initStatus() async {
    if (_initialRun == null) {
      await _restoreStatus();
    }
    Future<void>? joined;
    while (!identical(joined, _initialRun)) {
      joined = _initialRun;
      await joined;
    }
  }

  Future<void> _restoreStatus() async {
    final startTime = await serviceStartTime();
    final running = startTime?.isBeforeNow ?? false;
    final digest = running ? await preferences.getAppliedConfigMd5() : null;
    if (_initialRun != null) {
      return;
    }
    _startTime = startTime;
    if (running) {
      globalState.lastConfigMd5 = digest;
      await _run(true, initialize: true, resume: true);
    } else if (ref.read(appSettingProvider).autoRun) {
      await setRunning(true, initialize: true);
    } else {
      await globalState.safeRun(() => applyProfile(force: true));
    }
  }

  bool get wantsRunning => ref.read(isStartProvider) || _resumeOnRestart;

  /// The lost session gets no stop; work begun for the old run stops counting.
  void onCoreLost() {
    if (_startTime == null) {
      return;
    }
    _resumeOnRestart = true;
    _latestRunRequest = null;
    _setLocalRunning(false);
    ref.read(runningVpnOptionsProvider.notifier).value = null;
  }

  void resumeOnRestart() {
    _resumeOnRestart = true;
  }

  Future<bool> setRunning(bool running, {bool initialize = false}) {
    if (running && !initialize && !ref.read(initProvider)) {
      return Future.value(true);
    }
    return _run(running, initialize: running && initialize);
  }

  Future<bool> _run(
    bool running, {
    required bool initialize,
    bool resume = false,
  }) {
    final request = _RunRequest(
      running: running,
      initialize: initialize,
      resume: resume,
      previousStartTime: _startTime,
    );
    _latestRunRequest = request;
    _resumeOnRestart = false;
    _setLocalRunning(running);
    final task = running ? _start(request) : _stop(request);
    if (initialize || _initialRun != null && !ref.read(initProvider)) {
      // The caller reports the outcome. Bootstrap waits for the transition to settle.
      _initialRun = task.then<void>((_) {}, onError: (Object _) {});
    }
    return task;
  }

  Future<bool> _start(_RunRequest request) async {
    if (request.initialize) {
      var applied = false;
      try {
        applied = await applyProfile(
          force: !request.resume,
          preloadInvoke: () => _startCoreRunning(request),
        );
      } catch (error) {
        if (_isCurrent(request)) {
          dialogs.showBanner(
            userFacingErrorMessage(error, currentAppLocalizations),
            level: BannerLevel.error,
          );
        }
      }
      if (!applied && _isCurrent(request)) {
        await globalState.safeRun(() => setRunning(false));
      }
      return applied;
    }

    // MuYu _start: the extension boots from the config this start
    // forwards, so sync the shared state (with the applied profile base)
    // first. The base is ensured first (cheap file fallback when no
    // _setupConfig has succeeded yet — see _ensureForwardableBase);
    // otherwise the sync is unchanged: no profile rebuild, no core
    // apply, and no effect on the start sequencing below or on the
    // "apply only when inputs changed" rule.
    try {
      await _ensureForwardableBase();
      if (system.isIOS) {
        // A plain restart runs no setup, so without this the extension
        // could boot with a CA pair that forked from the app's (stale
        // App Group copy) and refuse all 443 decryption under the
        // config's pinned fingerprint. Content-compared and cheap;
        // best-effort, never fails the start.
        await mirrorMitmCAFiles();
      }
      await _syncSharedState();
      await _startCoreRunning(request);
      // The tunnel is up, so the RPC now answers from the extension Core:
      // its module verdict is the one that decides VPN traffic.
      // Fire-and-forget: never hold up the start on this query.
      unawaited(_logMitmModuleStatus());
    } catch (_) {
      _rollbackRunning(request);
      rethrow;
    }
    final applied = await inputsApplied();
    if (_isCurrent(request) && !applied) {
      applyProfileDebounce(force: true, silence: true);
    }
    return true;
  }

  Future<void> _startCoreRunning(_RunRequest request) async {
    _latestStartErrorDetail = null;
    try {
      await _setCoreRunning(request);
    } catch (error) {
      // Both start paths funnel through here — the initialize path via
      // preloadInvoke and the plain path directly — so a tunnel that
      // refuses to start is diagnosed once, at the source. The generic
      // banner in _start's catch still shows; this adds the cause.
      if (_isCurrent(request)) {
        // The init error carries the Runner's full start detail (e.g.
        // the saveToPreferences domain/code): log it here, or the
        // exported log only ever has the generic banner. A
        // 'service_refused' error is the generic one — the Runner's
        // stopped report already set the detail for that path, so
        // it must not overwrite it.
        if (!_isUnanswered(error)) {
          _latestStartErrorDetail = compactError(error);
        }
        commonPrint.log(
          'tunnel start failed: ${compactError(error)}',
          logLevel: LogLevel.error,
        );
        unawaited(_reportStartupFailure());
      }
      if (_isCurrent(request) || !_isUnanswered(error)) {
        rethrow;
      }
    }
  }

  /// Keeps the dashboard timer/running state aligned with the real iOS
  /// tunnel state even when a drop happens without an active start report.
  @override
  void onTunnelStatus(bool connected) {
    if (!system.isIOS) {
      return;
    }
    if (connected) {
      _tunnelWasConnected = true;
      return;
    }
    if (_tunnelWasConnected) {
      _tunnelWasConnected = false;
      if (ref.read(isStartProvider)) {
        unawaited(setRunning(false));
      }
    }
  }

  /// The Runner's stopped report: a start the tunnel dropped, either
  /// synchronously (startVPNTunnel threw, so _startCoreRunning already
  /// reported it — the dedupe below drops the repeat) or after it came
  /// up (the extension died, e.g. config.apply rejected). The tunnel
  /// is down either way, so the run ends here; only a start failure
  /// gets the diagnostic dialog.
  @override
  void onServiceStopped([
    ServiceStartFailure? failure,
    String? errorDetail,
  ]) {
    if (!system.isIOS) {
      return;
    }
    if (errorDetail != null && errorDetail.isNotEmpty) {
      _latestStartErrorDetail = errorDetail;
    }
    unawaited(setRunning(false));
    unawaited(_reportStoppedTunnel());
    super.onServiceStopped(failure, errorDetail);
  }

  /// A tunnel start that failed synchronously: the tunnel never came up
  /// this run, so a record saying it was running then stopped can only
  /// be stale — from the previous run — and reads as "no record".
  Future<void> _reportStartupFailure() async {
    final record = await readStartupDiagnostic();
    await _showStartupDiagnostic(
      record?.stoppedAfterRunning == true ? null : record,
    );
  }

  /// A tunnel the Runner reports stopped after the start call returned:
  /// only a start failure if it never reached running. A tunnel that
  /// was up and then stopped (user/system stop) is not a failure and
  /// gets no dialog — the run just ends.
  Future<void> _reportStoppedTunnel() async {
    final record = await readStartupDiagnostic();
    if (record?.stoppedAfterRunning == true) {
      return;
    }
    await _showStartupDiagnostic(record);
  }

  /// Logs the extension's startup record (or its absence) into the app
  /// log and shows it in a copyable dialog. Never throws: without a
  /// navigator context yet the log still carries the cause.
  Future<void> _showStartupDiagnostic(StartupDiagnostic? record) async {
    final key = record == null
        ? 'none'
        : '${record.id}:${record.stage}:${record.date.millisecondsSinceEpoch}';
    final now = DateTime.now();
    final lastAt = _lastStartupDiagnosticAt;
    if (key == _lastStartupDiagnosticKey &&
        lastAt != null &&
        now.difference(lastAt) < const Duration(seconds: 60)) {
      return;
    }
    _lastStartupDiagnosticKey = key;
    _lastStartupDiagnosticAt = now;
    commonPrint.log(
      record == null
          ? 'vpn-startup: no record for this run (the extension never '
                'started, or the Runner never handed it the tunnel)'
          : startupDiagnosticLogText(record),
      logLevel: LogLevel.error,
    );
    // The Runner's start error (init failure or stopped report) joins
    // the dialog: when the record is null it is the ONLY cause the
    // user can see or copy.
    final detail = _latestStartErrorDetail;
    final guidance = startupFailureGuidance(detail);
    final text = startupDiagnosticDialogText(record) +
        (detail == null || detail.isEmpty ? '' : '\n启动错误：$detail') +
        (guidance == null ? '' : '\n\n$guidance');
    bool? copyIt;
    try {
      copyIt = await dialogs.showMessage(
        title: 'VPN 启动失败原因',
        message: TextSpan(text: text),
        confirmText: currentAppLocalizations.copy,
        cancelText: currentAppLocalizations.close,
      );
    } catch (_) {
      return;
    }
    if (copyIt == true) {
      await dialogs.copy(text);
    }
  }

  Future<bool> _stop(_RunRequest request) async {
    (Object, StackTrace)? unanswered;
    try {
      await _setCoreRunning(request);
    } catch (error, stackTrace) {
      if (!_isUnanswered(error)) {
        _rollbackRunning(request);
        rethrow;
      }
      unanswered = (error, stackTrace);
    }
    if (!_isCurrent(request)) {
      return true;
    }
    resetCoreTraffic();
    ref.read(trafficsProvider.notifier).clear();
    ref.read(totalTrafficProvider.notifier).value = const Traffic();
    // A silent Core is gone or hung; running again would proxy traffic to it.
    if (unanswered case (final error, final stackTrace)) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    return true;
  }

  Future<void> _setCoreRunning(_RunRequest request) {
    return _listenerScheduler.run(() async {
      if (!_isCurrent(request) ||
          request.running && ref.read(suspendProvider) ||
          ref.read(safeModeProvider)) {
        return;
      }
      await _setListening(request.running);
    });
  }

  Future<void> _setListening(bool running) async {
    final vpnOptions = await ref.read(vpnOptionsProvider.future);
    try {
      await setCoreRunning(running);
    } catch (error) {
      if (_isUnanswered(error)) {
        ref.read(runningVpnOptionsProvider.notifier).value = null;
      }
      rethrow;
    }
    ref.read(runningVpnOptionsProvider.notifier).value = running
        ? vpnOptions
        : null;
  }

  bool _isUnanswered(Object error) =>
      isUnansweredCoreError(error) ||
      error is CoreMethodException && error.code == 'service_refused';

  /// An excluded SSID parks the listener without ending the run.
  void syncSuspend() {
    debouncer.call(FunctionTag.suspend, () {
      return _listenerScheduler.run(() async {
        if (!ref.read(isStartProvider) || ref.read(safeModeProvider)) {
          return;
        }
        try {
          await _setListening(!ref.read(suspendProvider));
        } catch (error) {
          if (!_isUnanswered(error)) {
            rethrow;
          }
        }
      });
    });
  }

  Future<void> restartVpn() async {
    if (!ref.read(isStartProvider)) {
      return;
    }
    await setRunning(false);
    await setRunning(true);
  }

  void _rollbackRunning(_RunRequest request) {
    if (!_isCurrent(request)) {
      return;
    }
    _startTime = request.previousStartTime;
    _setLocalRunning(!request.running);
  }

  bool _isCurrent(_RunRequest request) => identical(_latestRunRequest, request);

  Future<void> updateConfigDebounce() async {
    ref.read(coreStateSyncProvider).patchScheduled();
    debouncer.call(FunctionTag.updateConfig, updateConfig);
  }

  @protected
  Future<void> setCoreRunning(bool running) {
    return running ? _core.startListener() : _core.stopListener();
  }

  @protected
  void resetCoreTraffic() {
    _core.api.resetTraffic();
  }

  @visibleForTesting
  Future<void> updateConfig() async {
    await globalState.safeRun(() async {
      final patchConfig = ref.read(patchClashConfigProvider);
      final shouldContinueSetup = await requestAdmin(patchConfig.tun.enable);
      if (!shouldContinueSetup) {
        await _restartCoreAfterAuthorization();
        return;
      }
      final networkSetting = ref.read(networkSettingProvider);
      final sync = ref.read(coreStateSyncProvider);
      final token = sync.patchStarted();
      final seq = await _core.updateConfig(
        configPatchOf(
          _effectivePatchConfig(patchConfig),
          authentication: networkSetting.authentication.credentials,
          hostCredential: ref.read(hostCredentialProvider),
          options: ref.read(coreOptionsProvider),
        ),
      );
      sync.patched(token, seq);
    });
  }

  @protected
  Duration get minApplyDebounce => const Duration(seconds: 2);

  /// A push held up by a rule-set download or a Core timeout says little
  /// about the load, yet would hold back every apply after it.
  @protected
  Duration get maxApplyDebounce => const Duration(seconds: 10);

  void applyProfileDebounce({bool silence = false, bool force = false}) {
    _pendingForceApply |= force;
    debouncer.call(
      FunctionTag.applyProfile,
      (silence) {
        final force = _pendingForceApply;
        _pendingForceApply = false;
        applyProfile(silence: silence, force: force);
      },
      args: [silence],
      duration: Duration(
        microseconds: _lastPushDuration.inMicroseconds.clamp(
          minApplyDebounce.inMicroseconds,
          maxApplyDebounce.inMicroseconds,
        ),
      ),
    );
  }

  void adoptCoreGeneral(GeneralChange change) {
    if (Mode.values.asNameMap()[change.mode] case final mode?
        when mode != ref.read(patchClashConfigProvider).mode) {
      changeMode(mode);
    }
    final mixedPort = change.mixedPort;
    final refusedPort =
        mixedPort != null && mixedPort != 0 && !isUsableMixedPort(mixedPort);
    final keptPort = ref.read(patchClashConfigProvider).mixedPort;
    if (mixedPort != null && mixedPort != 0 && !refusedPort && mixedPort != keptPort) {
      commonPrint.log('mixed-port $keptPort -> $mixedPort from the Core');
    }
    ref.read(patchClashConfigProvider.notifier).update((state) {
      final overrides = state.generalOverrideKeys;
      return state.copyWith(
        logLevel:
            LogLevel.values.asNameMap()[change.logLevel] ?? state.logLevel,
        allowLan: change.allowLan ?? state.allowLan,
        mixedPort: refusedPort || mixedPort == null || mixedPort == 0
            ? state.mixedPort
            : mixedPort,
        findProcessMode: switch (change.findProcessMode) {
          null => state.findProcessMode,
          final name =>
            FindProcessMode.values.asNameMap()[name] ?? FindProcessMode.strict,
        },
        ipv6: overrides.contains(GeneralOverrideKey.ipv6)
            ? change.ipv6 ?? state.ipv6
            : state.ipv6,
        tcpConcurrent: overrides.contains(GeneralOverrideKey.tcpConcurrent)
            ? change.tcpConcurrent ?? state.tcpConcurrent
            : state.tcpConcurrent,
      );
    });
    if (refusedPort) {
      dialogs.showMixedPortReset(mixedPort, keptPort);
      updateConfigDebounce();
    }
  }

  void changeMode(Mode mode) {
    ref
        .read(patchClashConfigProvider.notifier)
        .update((state) => state.copyWith(mode: mode));
    if (mode == Mode.global) {
      ref
          .read(proxiesActionProvider.notifier)
          .updateCurrentGroupName(GroupName.GLOBAL.name);
    }
  }

  /// For leaving an editor: a profile whose inputs match the config the Core
  /// already runs is not rebuilt, which on a large profile takes a while.
  void autoApplyProfile() {
    runAfterFrame(() async {
      if (!await inputsApplied()) {
        await applyProfile();
      }
    });
  }

  void applyIfGlobalRulesUsed() {
    final profile = ref.read(currentProfileProvider);
    if (profile == null || profile.type == ProfileType.custom) {
      return;
    }
    applyProfileDebounce(silence: true);
  }

  /// Whether the Core runs what the current profile and settings make now.
  Future<bool> inputsApplied() async {
    if (_coreFellBack) return false;
    final applied = _appliedInputs;
    if (applied == null) {
      return false;
    }
    final profileId = ref.read(currentProfileIdProvider);
    final SetupState setupState;
    try {
      setupState = await ref.read(setupStateProvider(profileId).future);
    } catch (_) {
      return false;
    }
    return applied ==
        (
          setupState,
          _effectivePatchConfig(ref.read(patchClashConfigProvider)),
          ref.read(networkSettingProvider),
          _appliedParams,
          ref.read(tailscaleSettingProvider),
        );
  }

  // False means building the profile, the config write, or the Core setup
  // step failed; a profile that fails to build is still pushed to the Core
  // as the empty config so it never keeps serving the previous one.
  // authorizeCore failures still throw.
  Future<bool> applyProfile({
    bool silence = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
  }) async {
    final result = await _runSetup(
      force: force,
      silence: silence,
      preloadInvoke: preloadInvoke,
    );
    return result != _SetupTaskResult.failed;
  }

  Future<_SetupTaskResult> _runSetup({
    bool silence = false,
    bool force = false,
    Future<void> Function()? preloadInvoke,
  }) async {
    final result = await _setupScheduler.run(() {
      return _setupConfig(
        force: force,
        silence: silence,
        preloadInvoke: preloadInvoke,
        onUpdated: () async {
          await ref.read(proxiesActionProvider.notifier).updateGroups();
          await ref.read(providersProvider.notifier).syncProviders();
        },
      );
    });
    if (result != _SetupTaskResult.handoffToCoreRestart) {
      return result;
    }
    // Release the current serial task before restartCore reapplies the profile.
    final restarted = await _restartCoreAfterAuthorization();
    return restarted ? _SetupTaskResult.completed : _SetupTaskResult.failed;
  }

  Future<bool> _restartCoreAfterAuthorization() async {
    try {
      return await ref.read(coreActionProvider.notifier).restartCore();
    } catch (_) {
      _forgetTunAuthorization();
      rethrow;
    }
  }

  /// A restart asks first, as [_setupConfig] would before handing off to it:
  /// the apply inside the restart must not hand off to the restart it runs in.
  /// Returns whether it was granted now.
  Future<bool> _authorizeTunBeforeRestart() async {
    return !await requestAdmin(ref.read(patchClashConfigProvider).tun.enable);
  }

  void _forgetTunAuthorization() {
    ref.read(authorizedTunEnableProvider.notifier).value =
        TunAuthorizationState.none;
  }

  /// With a base, [BuiltProfile.yaml] is only the overlay the Core applies.
  Future<BuiltProfile> getProfile({
    required SetupState setupState,
    required PatchClashConfig patchConfig,
  }) async {
    final profileId = setupState.profileId;
    final defaultUA = globalState.packageInfo.ua;
    final networkSetting = ref.read(
      networkSettingProvider.select(
        (state) => (
          appendSystemDns: state.appendSystemDns,
          bypassPrivateRoute: state.bypassPrivateRoute,
          authentication: state.authentication,
        ),
      ),
    );
    final appendSystemDns = networkSetting.appendSystemDns;
    final isCustom = setupState.profileType == ProfileType.custom;
    final scriptContent = isCustom ? null : await setupState.script?.content;
    final hasScript = scriptContent?.isNotEmpty == true;
    final profileBase = profileId != null && !isCustom && !hasScript
        ? await _core.getProfileBase(profileId)
        : null;
    // Concord 7305c410 removed recipes: the host assembles the whole
    // profile itself, so the build starts from the full profile file
    // (proxies/groups/rules included), not profile.inspect's light
    // config whose bulk sections the compose source used to supply.
    // profileBase still carries the digest/match rules for the md5
    // and the missing-`流媒体` fallback's default exit.
    Map<String, dynamic> rawConfig = isCustom
        ? {
            'proxies': appProxiesPayload(
              setupState.appProxies,
              dialers: setupState.proxyDialers,
              groups: setupState.proxyGroups,
            ),
          }
        : profileId == null
        ? {}
        : await _core.readConfig(profileId);
    final proxyGroups = isCustom ? setupState.proxyGroups : <ProxyGroup>[];
    final rules = isCustom ? setupState.rules : <Rule>[];
    if (hasScript) {
      rawConfig = await handleEvaluate(scriptContent!, rawConfig);
    }
    final directory = await appPath.profilesPath;
    final injected = await _resolveInjectedProviders(
      setupState,
      proxyGroups: proxyGroups,
      rules: rules,
    );
    final res = await makeRealProfileTask(
      MakeRealProfileState(
        rules: rules,
        proxyGroups: proxyGroups,
        injectedProxyProviders: injected.proxies,
        injectedRuleProviders: injected.rules,
        profilesPath: directory,
        profileId: profileId,
        rawConfig: rawConfig,
        realPatchConfig: patchConfig,
        overrides: setupState.overrides,
        bypassPrivateRoute: networkSetting.bypassPrivateRoute,
        appendSystemDns: appendSystemDns,
        addedRules: setupState.addedRules,
        defaultUA: defaultUA,
        authentication: networkSetting.authentication.credentials,
        exitTargets: setupState.exitTargets,
        // The full profile is in hand, so ensureStreamingGroup reads
        // the outbound names out of it and appends the missing
        // `流媒体` group directly (no x-append overlay key).
        outboundNames: null,
        defaultExitTarget: profileBase == null
            ? null
            : lastMatchTarget(profileBase.base.matchRules),
        safeMode: ref.read(safeModeProvider),
        mitmModules: setupState.mitmModules,
        tailscale: ref.read(tailscaleSettingProvider),
        // Always keep the built map: a script or custom profile has no
        // base, so _setupConfig forwards this map as its overlay instead
        // of parsing the YAML back (a parse-back that fails yields an
        // empty overlay and the extension Core loses the whole mitm
        // section, not just the module hostnames).
        keepOverlay: true,
      ),
    );
    if (profileBase == null) {
      return (
        yaml: res.yaml,
        md5: res.md5,
        counts: res.counts,
        base: null,
        overlay: res.overlay,
      );
    }
    final (:base, :path) = profileBase;
    return (
      yaml: res.yaml,
      md5: '${res.md5}${base.digest}'.toMd5(),
      // The built config is the whole profile now; its counts
      // already include the profile's proxies/groups/rules.
      counts: res.counts,
      base: SetupBase(path: path, overlay: res.overlay ?? const {}),
      overlay: res.overlay,
    );
  }

  /// Only what the custom profile actually references is injected, so an
  /// app-level provider costs nothing in the profiles that never name it.
  Future<({Map<String, dynamic> proxies, Map<String, dynamic> rules})>
  _resolveInjectedProviders(
    SetupState setupState, {
    required List<ProxyGroup> proxyGroups,
    required List<Rule> rules,
  }) async {
    final usedProxyProviders = <String>{
      for (final proxyGroup in proxyGroups) ...?proxyGroup.use,
    };
    final usedRuleProviders = <String>{
      for (final rule in rules) ...rule.ruleSets,
      for (final rule in setupState.addedRules) ...rule.ruleSets,
      if (setupState.profileType == ProfileType.custom)
        ...setupState.overrides.ruleSets,
    };
    if (usedProxyProviders.isEmpty && usedRuleProviders.isEmpty) {
      return (
        proxies: const <String, dynamic>{},
        rules: const <String, dynamic>{},
      );
    }
    final options = setupState.overrides.proxyProviders;
    final proxies = <String, dynamic>{};
    for (final entry in setupState.profileProviders.entries) {
      if (!usedProxyProviders.contains(entry.key)) {
        continue;
      }
      proxies[entry.key] = {
        'type': 'file',
        'path': await appPath.getProfilePath(entry.value.toString()),
        ...?options[entry.key]?.definition,
      };
    }
    final clashProvidersAction = ref.read(
      clashProvidersActionProvider.notifier,
    );
    final ruleProviders = <String, dynamic>{};
    for (final provider in setupState.clashProviders) {
      if (!usedRuleProviders.contains(provider.label)) {
        continue;
      }
      final prepared = await clashProvidersAction.prepare(provider);
      ruleProviders[prepared.label] = prepared.definition(
        await prepared.corePath,
      );
    }
    return (proxies: proxies, rules: ruleProviders);
  }

  Future<String> getProfileWithId(int profileId) async {
    try {
      final setupState = await ref.read(setupStateProvider(profileId).future);
      final patchClashConfig = ref.read(patchClashConfigProvider);
      final res = await getProfile(
        setupState: setupState,
        patchConfig: patchClashConfig,
      );
      return switch (res.base) {
        final base? => await _core.buildProfile(base),
        null => res.yaml,
      };
    } catch (e) {
      dialogs.showBanner(e.toString(), level: BannerLevel.error);
    }
    return '';
  }

  PatchClashConfig _effectivePatchConfig(PatchClashConfig patchConfig) {
    if (ref.read(safeModeProvider)) {
      return patchConfig.copyWith(
        tun: patchConfig.tun.copyWith(enable: false),
        externalController: ExternalControllerStatus.close,
      );
    }
    final authorized =
        ref.read(authorizedTunEnableProvider) ==
        TunAuthorizationState.authorized;
    return patchConfig.copyWith(
      tun: patchConfig.tun.copyWith(
        enable:
            patchConfig.tun.enable &&
            authorized &&
            !ref.read(tunDisabledThisRunProvider),
      ),
      externalController: effectiveControllerOf(patchConfig, safeMode: false),
    );
  }

  /// An apply carries the host settings; a resume that applies nothing sends
  /// them too, for a Core that started from params saved before they did, and
  /// the options, which hand the CA trust a native start checked back to the
  /// app's own check.
  Future<void> _patchHostSettings(PatchClashConfig config) async {
    try {
      await _core.updateConfig(
        ConfigPatch(
          externalController: config.externalController.value,
          secret: config.secret,
          externalControllerCors: controllerCorsOf(
            config.externalControllerCors,
          ),
          hostCredential: ref.read(hostCredentialProvider),
          options: coreOptionsArgOf(ref.read(coreOptionsProvider)),
        ),
      );
    } catch (error) {
      commonPrint.log(
        'host settings: ${compactError(error)}',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }

  @protected
  Future<AuthorizeCode> authorizeCore() {
    return system.authorizeCore();
  }

  /// Android's TUN comes from VpnService or the root mode, never from the
  /// app's TUN setting, which a desktop backup can still carry there.
  @protected
  bool get tunNeedsAuthorization => system.isDesktop;

  @visibleForTesting
  Future<bool> requestAdmin(bool enableTun) async {
    if (!enableTun ||
        !tunNeedsAuthorization ||
        ref.read(safeModeProvider) ||
        ref.read(tunDisabledThisRunProvider)) {
      return true;
    }
    final authorizationState = ref.read(authorizedTunEnableProvider);
    if (authorizationState != TunAuthorizationState.none) {
      return true;
    }

    final authorizationNotifier = ref.read(
      authorizedTunEnableProvider.notifier,
    );
    authorizationNotifier.value = TunAuthorizationState.unauthorized;

    final code = await authorizeCore();

    switch (code) {
      case AuthorizeCode.success:
        authorizationNotifier.value = TunAuthorizationState.authorized;
        return false;
      case AuthorizeCode.none:
        authorizationNotifier.value = TunAuthorizationState.authorized;
        return true;
      case AuthorizeCode.error:
        authorizationNotifier.value = TunAuthorizationState.none;
        ref.read(tunDisabledThisRunProvider.notifier).value = true;
        dialogs.showBanner(
          currentAppLocalizations.tunAuthorizationFailed,
          level: BannerLevel.error,
        );
        return true;
    }
  }

  /// An empty profile list is left alone: it is the first-run state, and it is
  /// what the profile stream holds before its first emission.
  @visibleForTesting
  Profile? recoverMissingProfile() {
    final profileId = ref.read(currentProfileIdProvider);
    if (profileId == null) return null;
    final profiles = ref.read(profilesProvider);
    if (profiles.isEmpty) return null;
    final fallback = profiles.first;
    commonPrint.log(
      'profile $profileId is missing, falling back to ${fallback.id}',
      logLevel: LogLevel.warning,
    );
    ref.read(currentProfileIdProvider.notifier).value = fallback.id;
    return fallback;
  }

  Future<_SetupTaskResult> _setupConfig({
    bool force = false,
    bool silence = false,
    Future<void> Function()? preloadInvoke,
    FutureOr Function()? onUpdated,
  }) async {
    var profile = ref.read(currentProfileProvider) ?? recoverMissingProfile();
    // A refresh failure is surfaced by safeRun; setup keeps the old profile.
    final nextProfile = await globalState.safeRun(
      () => profile?.checkAndUpdateAndCopy(
        validate: (path, key) => _core.validateProfile(path, key),
      ),
    );
    if (nextProfile != null) {
      profile = nextProfile;
      ref.read(profilesProvider.notifier).put(nextProfile);
    }
    commonPrint.log('setup ===> ${profile?.realLabel}');
    final patchConfig = ref.read(patchClashConfigProvider);
    final shouldContinueSetup = await requestAdmin(patchConfig.tun.enable);
    if (!shouldContinueSetup) {
      return _SetupTaskResult.handoffToCoreRestart;
    }
    final pushWatch = Stopwatch()..start();
    final realPatchConfig = _effectivePatchConfig(patchConfig);
    final networkSetting = ref.read(networkSettingProvider);
    SetupState? setupState;
    final realProfile = await globalState.safeRun(() async {
      final state = await ref.read(setupStateProvider(profile?.id).future);
      setupState = state;
      return getProfile(setupState: state, patchConfig: realPatchConfig);
    }, title: 'build profile');
    final profileFailed = realProfile == null;
    final setupParams = _setupParams.copyWith(base: realProfile?.base);
    // MuYu _setupConfig: remember the base the extension boots from. A
    // script or custom profile has no base, so the built config file
    // (written below when setupParams.base is null) stands in as the
    // base — and the full built config stands in as the overlay: the
    // Core only takes proxies/proxy-groups/sub-rules from the profile
    // file, everything else (rule-providers, proxy-providers, dns, ...)
    // comes from the overlay, so an empty overlay dropped every
    // rule-provider a script or custom profile added while its RULE-SET
    // rules stayed, failing VPN start with "rule set [<name>] not
    // found". A failed build keeps the last-good base: the next start
    // still forwards it instead of booting nothing.
    if (!profileFailed) {
      // realProfile is non-null here (profileFailed is false); only its
      // base may be null (script / custom profile). The overlay is the
      // built map itself, not a parse-back of the YAML: the parse-back
      // is only the fallback for a build that produced no map.
      _appliedBase = realProfile.base ??
          SetupBase(
            path: await appPath.configFilePath,
            overlay: realProfile.overlay ??
                overlayOfBuiltConfig(realProfile.yaml),
          );
    }
    final inputs = switch (setupState) {
      final state? when !profileFailed => (
        state,
        realPatchConfig,
        networkSetting,
        _appliedParams,
        ref.read(tailscaleSettingProvider),
      ),
      _ => null,
    };
    final yamlString = realProfile?.yaml ?? '';
    final yamlMd5 = realProfile?.md5 ?? '';
    // Materialize config.yaml before anything that can return or throw
    // (md5-unchanged early return, extension sync): the null-profile
    // apply and the proxies preview read it whole, and v0.1.80 wrote it
    // only inside the apply, so an unchanged-md5 launch with the file
    // missing (v0.1.79 never wrote it) stayed "file not found:
    // config.yaml" with empty proxies. A failed build still writes
    // the empty config (fail-closed: the Core must not keep serving
    // the previous profile), just earlier than v0.1.80 did.
    if (yamlString.isNotEmpty || profileFailed) {
      try {
        final configFilePath = await appPath.configFilePath;
        await File(configFilePath).writeAsStringAtomically(yamlString);
        commonPrint.log(
          'config.yaml materialized: ${yamlString.length} chars',
        );
      } catch (error) {
        // Same verdict the in-apply write gave: setup failed, the
        // Core is never called with a config file it cannot read.
        commonPrint.log(
          'config.yaml write failed: ${compactError(error)}',
          logLevel: LogLevel.error,
        );
        return _SetupTaskResult.failed;
      }
    }
    // The module files travel with the config: the extension Core reads
    // them out of the App Group when it applies this config, so they must
    // already be there. A file the sync cannot build leaves the previous
    // files in place; the config still syncs, and the next apply retries.
    MitmExtensionSync? mitmSync;
    final setupModules = setupState?.mitmModules;
    if (setupModules != null) {
      try {
        mitmSync = await buildMitmExtensionSync(modules: setupModules);
      } catch (error) {
        commonPrint.log(
          'sync extension module files: ${compactError(error)}',
          logLevel: LogLevel.warning,
        );
      }
      // The built config's `mitm.modules` and the files the extension
      // Core will read: visible in the exported log, so a module that
      // stays off can be traced to the YAML or to the sync, not guessed.
      commonPrint.log(
        'MITM modules: ${setupModules.map((module) => '${module.name}:${module.enabled ? 'on' : 'off'}[${module.hostname.length}]').join(', ')}; '
        'sync module files: ${mitmSync?.moduleFiles.length ?? 0}',
      );
    }
    // Before the apply (and its concurrent tunnel start): the extension
    // Core reads the module files out of the App Group, so they must
    // already be there. A failed build syncs nothing: the extension
    // keeps booting the last-good staged profile. Only a genuine
    // no-profile state clears it, so a removed profile is never
    // resurrected as a staged boot.
    if (profile == null || !profileFailed) {
      await _syncExtensionConfig(yamlString, mitmSync: mitmSync);
      if (profile == null) {
        _appliedBase = null;
        await _syncSharedState(clearProfile: true);
      }
    }
    if (!profileFailed &&
        !_coreFellBack &&
        yamlMd5 == globalState.lastConfigMd5 &&
        !force) {
      _appliedInputs = inputs;
      globalState.lastConfigCounts = realProfile.counts;
      if (preloadInvoke != null) {
        await _syncSharedState();
      }
      await preloadInvoke?.call();
      await _loadConfigWarnings();
      await _patchHostSettings(realPatchConfig);
      return _SetupTaskResult.completed;
    }
    // Keep the last-good applied state until this push succeeds: clearing
    // it here made every foreground return re-apply an unchanged config,
    // and a rejected apply then left the UI with no proxies at all.
    final lastGoodInputs = _appliedInputs;
    final lastGoodMd5 = globalState.lastConfigMd5;
    if (system.isAndroid) {
      await ref.read(vpnOptionsProvider.future);
      await preferences.saveShareState(ref.read(sharedStateProvider));
      await preferences.saveAppliedConfigMd5(null);
    }
    // Recaptured so _start's catch can roll back after safeRun swallows it.
    (Object, StackTrace)? handoffFailure;
    var setupFailed = false;
    await globalState.loadingRun(
      () async {
        try {
          final profileId = profile?.id;
          if (profileId != null) {
            // A Core that ran elevated may have left these root-owned; it
            // reclaims them once it runs elevated again, so the config goes on.
            try {
              await appPath.ensureProviderDirs(profileId);
            } on FileSystemException catch (error) {
              commonPrint.log(
                'provider directories unavailable: ${compactError(error)}',
                logLevel: LogLevel.warning,
              );
            }
          }
          // The tunnel reads the shared state when it starts, so sync
          // the new base before the preload starts it (MuYu _setupConfig).
          if (preloadInvoke != null) {
            await _syncSharedState();
          }
          final sync = ref.read(coreStateSyncProvider);
          int? appliedProfileId;
          sync.applyStarted();
          try {
            await _core.setupConfig(
              params: setupParams,
              preloadInvoke: preloadInvoke,
            );
            appliedProfileId = profileId;
          } on CoreMethodException catch (error) {
            if (error.code != 'config_rejected') {
              rethrow;
            }
            await _loadConfigWarnings();
            globalState.lastConfigCounts = configCountsOf(const {});
            await globalState.safeRun(() => onUpdated?.call());
            throw MessageException(error.message);
          } finally {
            sync.applyEnded(appliedProfileId);
          }
        } catch (e, s) {
          setupFailed = true;
          if (preloadInvoke != null) {
            handoffFailure = (e, s);
          }
          rethrow;
        }
        await _loadConfigWarnings();
        globalState.lastConfigMd5 = yamlMd5;
        ref.invalidate(activeRulesProvider);
        globalState.lastConfigCounts =
            realProfile?.counts ?? configCountsOf(const {});
        _appliedInputs = inputs;
        if (system.isAndroid) {
          await preferences.saveAppliedConfigMd5(yamlMd5);
        }
        await onUpdated?.call();
        if (preloadInvoke == null) {
          await _syncSharedState();
        }
      },
      silence: true,
      tag: !silence ? LoadingTag.proxies : null,
    );
    _lastPushDuration = pushWatch.elapsed;
    if (handoffFailure != null) {
      Error.throwWithStackTrace(handoffFailure!.$1, handoffFailure!.$2);
    }
    if (setupFailed || profileFailed) {
      _appliedInputs = lastGoodInputs;
      globalState.lastConfigMd5 = lastGoodMd5;
      _coreFellBack = true;
      return _SetupTaskResult.failed;
    }
    _coreFellBack = false;
    // The Core's own verdict on the modules it just loaded: the YAML and
    // the file sync can both look right while the Core still refuses one.
    // Fire-and-forget: the query must never hold up the apply (in tests
    // the Core RPC has no peer, so awaiting it here stalled the suite).
    unawaited(_logMitmModuleStatus());
    return _SetupTaskResult.completed;
  }
}
