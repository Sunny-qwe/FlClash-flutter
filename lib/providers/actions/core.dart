part of '../action.dart';

@Riverpod(keepAlive: true)
class CoreAction extends _$CoreAction {
  CoreController get _core => ref.read(coreHandlerProvider);

  int _requestedRestartRevision = 0;
  Future<bool>? _restartOperation;

  /// Idle in-app Core shutdown (v0.1.7, iOS memory): while the VPN is off
  /// the in-app Core sits in the app process holding its applied config, DNS
  /// cache and runtime state. After the app has been in the background for
  /// the grace period, close the session to free that memory; restart
  /// transparently when the app foregrounds. The memory release comes from
  /// the session close, not from an engine RPC — the Core exposes no such
  /// shutdown call (see CoreApi). Never fires while the tunnel is up or
  /// traffic is flowing.
  static const _idleShutdownGrace = Duration(minutes: 5);

  Timer? _idleShutdownTimer;
  bool _idleShutdown = false;

  /// Overridden in tests: the idle shutdown only runs on iOS, where the
  /// Core lives in the app process. Defaults to the real platform check.
  @visibleForTesting
  bool idleShutdownEnabled = system.isIOS;

  /// Overridden in tests to shorten the wait: the production grace is 5 min.
  @visibleForTesting
  Duration idleShutdownGrace = _idleShutdownGrace;

  @override
  void build() {
    ref.listen(appVisibleProvider, (_, _) => _updateIdleShutdown());
    ref.listen(isStartProvider, (_, _) => _updateIdleShutdown());
    ref.listen(coreStatusProvider, (_, _) => _updateIdleShutdown());
  }

  void _updateIdleShutdown() {
    // Only the in-app Core (iOS) is idle-shut-down: the desktop Core lives
    // in its own process and the extension Core is owned by the tunnel.
    if (!idleShutdownEnabled) return;
    final visible = ref.read(appVisibleProvider);
    final vpnOn = ref.read(isStartProvider);
    final connected = ref.read(coreStatusProvider) == CoreStatus.connected;
    if (!visible && !vpnOn && connected) {
      // Backgrounded, VPN off, Core up: start (or keep) the grace timer.
      _idleShutdownTimer ??= Timer(
        idleShutdownGrace,
        () => unawaited(_onIdleShutdownTimer()),
      );
      return;
    }
    // Foreground / VPN on / Core down: cancel the timer.
    _idleShutdownTimer?.cancel();
    _idleShutdownTimer = null;
    if (visible && _idleShutdown) {
      // Foreground after an idle shutdown: bring the Core back.
      _idleShutdown = false;
      unawaited(_restartAfterIdleShutdown());
    }
  }

  Future<void> _onIdleShutdownTimer() async {
    _idleShutdownTimer = null;
    if (ref.read(appVisibleProvider) ||
        ref.read(isStartProvider) ||
        ref.read(coreStatusProvider) != CoreStatus.connected) {
      return; // Conditions changed while the timer was pending.
    }
    final rssBefore = ProcessInfo.currentRss;
    try {
      await _core.stop();
    } catch (error) {
      commonPrint.log(
        'idle core shutdown: stop failed: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
      return;
    }
    _idleShutdown = true;
    ref.read(coreStatusProvider.notifier).value = CoreStatus.disconnected;
    final rssAfter = ProcessInfo.currentRss;
    // Mirrors the Swift app's idle-shutdown record: the exported diagnostics
    // carry the before/after so the user can compare on their device.
    commonPrint.log(
      'idle core shutdown: RSS ${(rssBefore / 1048576).toStringAsFixed(1)} MB'
      ' -> ${(rssAfter / 1048576).toStringAsFixed(1)} MB',
    );
  }

  Future<void> _restartAfterIdleShutdown() async {
    try {
      await restartCore();
    } catch (error) {
      // restartCore already marks the Core stopped and shows a banner.
      commonPrint.log(
        'idle core restart failed: ${compactError(error)}',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }

  Future<void> initCore() async {
    final isInit =
        (await _core.api.engineStatus()).state != EngineState.created;
    await _loadCapabilities();

    final version = ref.read(versionProvider);
    if (!isInit) {
      await _core.init(version);
    } else {
      // The engine is already initialized, so _core.init() — and with it
      // ensureAppGroupGeo() — is skipped: geo files missing from the App
      // Group stay missing until the next cold start. That is the
      // existing behaviour; this log just makes the skip visible instead
      // of silent.
      commonPrint.log(
        'engine already initialized — skipping _core.init, geo seeding '
        'not re-run',
        logLevel: LogLevel.warning,
      );
      await ref.read(proxiesActionProvider.notifier).updateGroups();
      await ref.read(providersProvider.notifier).syncProviders();
    }
  }

  Future<void> _loadCapabilities() async {
    try {
      final capabilities = await _core.api.getCapabilities();
      ref.read(coreCapabilitiesStateProvider.notifier).value = capabilities;
    } catch (error) {
      commonPrint.log(
        'core capabilities unavailable: ${compactError(error)}',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }

  Future<void> startCore() async {
    ref.read(coreStatusProvider.notifier).value = CoreStatus.connecting;
    try {
      final result = await startLifecycle();
      await _applyLifecycleResult(result);
    } catch (error) {
      _markStopped(error);
      dialogs.showBanner(
        ref.read(coreStopReasonProvider) ?? '',
        level: BannerLevel.error,
      );
    }
  }

  void _markStopped(Object error) {
    ref.read(coreStatusProvider.notifier).value = CoreStatus.disconnected;
    final reason = userFacingErrorMessage(error, currentAppLocalizations);
    ref.read(coreStopReasonProvider.notifier).value = reason.isEmpty
        ? null
        : reason;
  }

  @protected
  Future<CoreLifecycleResult> startLifecycle() {
    return _core.start();
  }

  @protected
  Future<CoreLifecycleResult> restartLifecycle() {
    return _core.restart();
  }

  // Nothing in lib/ calls CoreController.stop(); only close() (app exit)
  // supersedes a start/restart. statusFirst lets _onCrash catch a crash
  // during initCore itself (it early-returns unless status is connected).
  Future<bool> _applyLifecycleResult(
    CoreLifecycleResult result, {
    bool statusFirst = false,
  }) async {
    if (result.outcome == CoreLifecycleOutcome.superseded) {
      return false;
    }
    if (statusFirst) {
      ref.read(coreStatusProvider.notifier).value = CoreStatus.connected;
      await initCore();
    } else {
      await initCore();
      ref.read(coreStatusProvider.notifier).value = CoreStatus.connected;
    }
    if (ref.read(patchClashConfigProvider).mitm.enable) {
      unawaited(ref.read(mitmTrustStateProvider.notifier).refresh());
    }
    return true;
  }

  Future<void> closeConnection(int id) async {
    await _core.api.closeConnections(ids: [id]);
  }

  Future<void> closeConnections() async {
    await _core.api.closeConnections();
  }

  Future<void> reportNetworkChange() async {
    if (ref.read(coreStatusProvider) != CoreStatus.connected) {
      return;
    }
    try {
      await _core.api.updateNetwork(interfaceChanged: true);
    } catch (error) {
      commonPrint.log(
        'reportNetworkChange error: $error',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }

  Future<void> forceGc() async {
    await _core.api.releaseMemory();
  }

  Future<void> crash() async {
    await _core.api.debugCrash();
  }

  Future<bool> restartCore() {
    _requestedRestartRevision++;
    final activeOperation = _restartOperation;
    if (activeOperation != null) {
      return activeOperation;
    }

    final operation = _runRestartWorker();
    _restartOperation = operation;
    return operation;
  }

  Future<bool> _runRestartWorker() async {
    final setup = ref.read(setupActionProvider.notifier);
    var authorizedNow = false;
    try {
      if (ref.read(coreStatusProvider) == CoreStatus.connected) {
        await ref.read(usageActionProvider.notifier).collectLast();
      }
      ref.read(coreStatusProvider.notifier).value = CoreStatus.connecting;
      authorizedNow = await setup._authorizeTunBeforeRestart();
      final result = await restartLifecycle();
      if (!await _applyLifecycleResult(result, statusFirst: true)) {
        return false;
      }

      var appliedRevision = 0;
      var applied = true;
      while (appliedRevision < _requestedRestartRevision) {
        final revision = _requestedRestartRevision;
        if (ref.read(setupActionProvider.notifier).wantsRunning) {
          applied = await ref
              .read(setupActionProvider.notifier)
              .setRunning(true, initialize: true);
        } else {
          applied = await ref
              .read(setupActionProvider.notifier)
              .applyProfile(force: true);
        }
        appliedRevision = revision;
      }
      return applied;
    } catch (error) {
      if (authorizedNow) {
        setup._forgetTunAuthorization();
      }
      _markStopped(error);
      rethrow;
    } finally {
      _restartOperation = null;
    }
  }
}
