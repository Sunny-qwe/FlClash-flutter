import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/api/core_api.dart';
import 'package:fl_clash/core/api/core_client.dart';
import 'package:fl_clash/core/api/errors.dart';
import 'package:fl_clash/core/api/frame_channel.dart';
import 'package:fl_clash/core/api/rpc_core_api.dart';
import 'package:fl_clash/core/backend.dart';
import 'package:fl_clash/core/desktop/model.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/plugins/service.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'ios_frames.dart';

/// The iOS Core backend: the Core runs inside the PacketTunnel extension,
/// Dart talks JSON-RPC to it over [IosFrameChannel], and lifecycle commands
/// cross the service MethodChannel to the Swift plugin (NEVPNManager).
class CoreIos extends CoreBackend {
  static CoreIos? _instance;

  final Service? _service;

  @override
  final CoreApi api;

  final StreamController<String> _crashController =
      StreamController<String>.broadcast();
  StreamSubscription<ChannelEvent>? _sessionEvents;
  // Re-syncs shared-state.json / tunnel.json when a tunnel input changes
  // (see _watchTunnelSettings). Cancelled when the backend closes.
  ProviderSubscription<AsyncValue<VpnOptions>>? _tunnelSettingsSub;
  bool _tunnelSettingsListening = false;
  // The VpnOptions of the last successful sync. The listener compares
  // against this instead of the previous emission: a rebuild passes
  // through a loading state whose previous value is not guaranteed to
  // survive, so comparing emissions could miss the change entirely.
  VpnOptions? _lastSyncedTunnelOptions;
  Completer<bool> _connectedCompleter = Completer<bool>();
  Future<CoreLifecycleResult>? _closeOperation;
  Future<void> _lastOperation = Future<void>.value();
  int _lifecycleRevision = 0;
  bool _wantsSession = false;
  bool _closed = false;

  CoreIos._internal() : this._(service);

  @visibleForTesting
  CoreIos.scoped(Service this._service, {CoreApi? api})
    : api = api ?? RpcCoreApi(CoreClient(_service.frames)) {
    _watchSession();
  }

  CoreIos._(Service? service)
    : _service = service,
      api = RpcCoreApi(CoreClient(service!.frames)) {
    _watchSession();
  }

  @override
  Stream<String> get crashes => _crashController.stream;

  void _watchSession() {
    _sessionEvents = _service?.frames.events.listen((event) {
      if (event is ChannelDisconnected &&
          _connectedCompleter.isCompleted &&
          !_closed) {
        _crashController.add(
          coreSessionLostMessage(event.error, currentAppLocalizations),
        );
      }
    });
  }

  @visibleForTesting
  static void resetInstance() {
    _instance = null;
  }

  factory CoreIos() {
    _instance ??= CoreIos._internal();
    return _instance!;
  }

  /// Runs one transition at a time, so a stop or close waits for a start in
  /// flight to give back what it had already opened.
  Future<CoreLifecycleResult> _enqueue(
    Future<CoreLifecycleResult> Function(int revision) transition,
  ) {
    final revision = ++_lifecycleRevision;
    final result = _lastOperation.then((_) => transition(revision));
    _lastOperation = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  @override
  Future<CoreLifecycleResult> start() {
    if (_closed) {
      return Future.error(StateError('Core lifecycle is closed'));
    }
    _wantsSession = true;
    return _enqueue(_start);
  }

  Future<CoreLifecycleResult> _start(int revision) async {
    if (_connectedCompleter.isCompleted) {
      return CoreLifecycleResult(
        revision: revision,
        outcome: CoreLifecycleOutcome.coalesced,
      );
    }
    if (!_wantsSession) {
      return _superseded(revision);
    }
    final initializationError = await _service?.init() ?? '';
    if (initializationError.isNotEmpty) {
      throw StateError(initializationError);
    }
    if (!_wantsSession) {
      await _service?.shutdown();
      return _superseded(revision);
    }
    try {
      _service?.frames.connect();
    } catch (_) {
      await _service?.shutdown();
      rethrow;
    }
    _connectedCompleter.complete(true);
    final String syncError;
    SharedState? syncedState;
    try {
      await globalState.container.read(vpnOptionsProvider.future);
      final state = globalState.container.read(sharedStateProvider);
      syncError = await _service?.syncState(state) ?? '';
      syncedState = state;
    } catch (_) {
      await _disconnect();
      rethrow;
    }
    if (syncError.isNotEmpty) {
      await _disconnect();
      throw StateError(syncError);
    }
    if (!_wantsSession) {
      return _superseded(revision);
    }
    _lastSyncedTunnelOptions = syncedState.vpnOptions;
    _watchTunnelSettings();
    return CoreLifecycleResult(
      revision: revision,
      outcome: CoreLifecycleOutcome.applied,
    );
  }

  /// Keeps `tunnel.json` current after the session started. `syncState`
  /// alone only runs at Core start, and a Network-page edit (MTU /
  /// congestion controller / route addresses) triggers no config apply
  /// at all — `setupPatch` resets `tun` to its defaults and the patch
  /// carries only enable/device/auto-route — so without this listener
  /// an edit made while the VPN runs would sit stale until the next
  /// app relaunch, while a VPN restart in between reads `tunnel.json`
  /// without any fresh sync. `vpnOptionsProvider` is the exact signal:
  /// it rebuilds on every tunnel input (patch `tun`, VPN settings,
  /// bypass-private-route, MITM-module routes). The write is
  /// idempotent, and a failure is only logged — it must never drop a
  /// live session the way a failed start sync does. The new values
  /// apply at the next VPN start (the extension reads `tunnel.json`
  /// in `startTunnel`); a running tunnel keeps its current settings.
  void _watchTunnelSettings() {
    if (_tunnelSettingsListening) {
      return;
    }
    _tunnelSettingsListening = true;
    _tunnelSettingsSub = globalState.container.listen(
      vpnOptionsProvider,
      (_, next) {
        final currentOptions = next.value;
        if (currentOptions == null ||
            currentOptions == _lastSyncedTunnelOptions) {
          return;
        }
        // Before the first start, and after a stop, the next _start
        // syncs the current values itself.
        if (!_connectedCompleter.isCompleted || _closed) {
          return;
        }
        unawaited(_resyncSharedState());
      },
    );
  }

  Future<void> _resyncSharedState() async {
    try {
      final state = globalState.container.read(sharedStateProvider);
      final error = await _service?.syncState(state) ?? '';
      if (error.isNotEmpty) {
        commonPrint.log(
          'sync tunnel settings: $error',
          logLevel: LogLevel.warning,
        );
        return;
      }
      _lastSyncedTunnelOptions = state.vpnOptions;
    } catch (error) {
      commonPrint.log(
        'sync tunnel settings: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
  }

  Future<void> _disconnect() async {
    _connectedCompleter = Completer<bool>();
    _service?.frames.disconnect();
    await _service?.shutdown();
  }

  CoreLifecycleResult _superseded(int revision) => CoreLifecycleResult(
    revision: revision,
    outcome: CoreLifecycleOutcome.superseded,
  );

  @override
  Future<CoreLifecycleResult> restart() async {
    await stop();
    return start();
  }

  @override
  Future<CoreLifecycleResult> stop() {
    if (_closed) {
      return Future.error(StateError('Core lifecycle is closed'));
    }
    _wantsSession = false;
    return _enqueue(_stop);
  }

  Future<CoreLifecycleResult> _stop(int revision) async {
    if (!_connectedCompleter.isCompleted) {
      return CoreLifecycleResult(
        revision: revision,
        outcome: CoreLifecycleOutcome.coalesced,
      );
    }
    _connectedCompleter = Completer<bool>();
    _service?.frames.disconnect();
    final stopped = await _service?.shutdown() ?? true;
    if (!stopped) {
      throw StateError('iOS Core service shutdown failed');
    }
    return CoreLifecycleResult(
      revision: revision,
      outcome: CoreLifecycleOutcome.applied,
    );
  }

  @override
  Future<CoreLifecycleResult> close() {
    return _closeOperation ??= _close();
  }

  Future<CoreLifecycleResult> _close() async {
    _closed = true;
    _wantsSession = false;
    try {
      return await _enqueue(_stop);
    } finally {
      _tunnelSettingsSub?.close();
      await _sessionEvents?.cancel();
      await _crashController.close();
    }
  }

  // The extension opens and closes the Core's listeners itself and reports
  // a run that ends, so the Core is not asked to.
  @override
  Future<void> startListener() async {
    if (!await _service!.start()) {
      throw const CoreMethodException(
        code: 'service_refused',
        message: 'The iOS tunnel did not start',
      );
    }
    // On-Demand (audit #6, v0.1.10): an explicit stop suspends the
    // installed rules (Runner `handleStop` -> `OnDemandManager.suspendRules`,
    // the Swift v0.2.31 "VPN 关不了" fix), so a manual start must re-arm
    // them — otherwise the switch stays on in the UI while the system
    // holds no rules. Best-effort and log-only: a failed re-arm must
    // never fail a start that already succeeded.
    await _reapplyOnDemandRules();
  }

  /// Re-installs the standing On-Demand rules after a manual VPN start,
  /// when the switch is on. The Dart-side preference is the single source
  /// of truth; the manager only ever holds the installed copy, and the
  /// toggle itself already applies on enable / list change, so this only
  /// covers the start-after-suspend case.
  Future<void> _reapplyOnDemandRules() async {
    final container = globalState.container;
    if (!container.read(onDemandEnabledProvider)) {
      return;
    }
    final pause = container.read(onDemandPauseProvider);
    final rules = buildOnDemandRules(
      enabled: true,
      excludeSSIDs: container.read(excludeSSIDsProvider),
      wifiPause: pause.wifiPause,
      cellularPause: pause.cellularPause,
    );
    final applied = await const OnDemandRuleChannel().apply(
      enabled: true,
      rules: rules,
    );
    if (!applied) {
      commonPrint.log(
        'setOnDemand re-apply after start not applied',
        logLevel: LogLevel.warning,
      );
    }
  }

  @override
  Future<void> stopListener() async {
    if (!await _service!.stop()) {
      throw const CoreMethodException(
        code: 'service_refused',
        message: 'The iOS tunnel did not stop',
      );
    }
  }
}

CoreIos? get coreIos => system.isIOS ? CoreIos() : null;
