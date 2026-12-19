import 'dart:async';
import 'dart:convert';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/mitm_sync.dart';
import 'package:fl_clash/core/api/channels/android_frames.dart';
import 'package:fl_clash/core/api/channels/ffi_channel.dart';
import 'package:fl_clash/core/api/frame_channel.dart';
import 'package:fl_clash/core/ios/ios_frames.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

abstract mixin class ServiceListener {
  void onServiceStopped([
    ServiceStartFailure? failure,
    String? errorDetail,
  ]) {}

  /// The actual tunnel status flipped (v0.1.14): true when the tunnel is
  /// connected and RPCs route to the extension core, false when they route
  /// back to the in-app core. Fired from the Runner plugin's NEVPN status
  /// observer; the Service dedupes repeats.
  void onTunnelStatus(bool connected) {}
}

class Service {
  static Service? _instance;
  late MethodChannel methodChannel;
  static const _coreChannel = MethodChannel('$packageName/core');

  @visibleForTesting
  static SessionFrameChannel Function(
    MethodChannel coreChannel, {
    void Function(int session)? onSession,
  })
  framesFactory = _defaultFramesFactory;

  static SessionFrameChannel _defaultFramesFactory(
    MethodChannel coreChannel, {
    void Function(int session)? onSession,
  }) => system.isIOS
      ? createIosFrames(coreChannel, onSession: onSession)
      : createAndroidFrames(coreChannel, onSession: onSession);

  /// The frames of the Core's JSON-RPC session.
  late final SessionFrameChannel frames = framesFactory(
    _coreChannel,
    onSession: _attachSession,
  );

  final ObserverList<ServiceListener> _listeners =
      ObserverList<ServiceListener>();

  int _commandRevision = 0;
  bool _startRequested = false;

  /// Last tunnel status dispatched to listeners (v0.1.14). The Runner
  /// plugin's status observer is registered per start, so the same status
  /// can arrive repeatedly — only a change is dispatched.
  bool? _lastTunnelStatus;

  @visibleForTesting
  static void resetInstance() {
    _instance = null;
  }

  factory Service() {
    _instance ??= Service._internal();
    return _instance!;
  }

  Service._internal() {
    methodChannel = const MethodChannel('$packageName/service');
    methodChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'event':
          frames.receive(call.arguments as Uint8List);
          break;
        case 'stopped':
          final report = call.arguments as Map<Object?, Object?>;
          // A report stamped before the newest command no longer describes it.
          if (report['revision'] != _commandRevision || !_startRequested) {
            break;
          }
          _startRequested = false;
          final failure = ServiceStartFailure.fromCode(report['failure']);
          final detail = report['errorDetail'];
          final errorDetail =
              detail is String && detail.isNotEmpty ? detail : null;
          if (errorDetail != null) {
            // The Runner's full start error (domain + code +
            // description): without this line the app log only ever
            // shows the generic banner, and the cause is lost.
            commonPrint.log(
              'tunnel start failed: $errorDetail',
              logLevel: LogLevel.error,
            );
          }
          _dispatch(
            'stop report',
            (listener) => listener.onServiceStopped(failure, errorDetail),
          );
          break;
        case 'status':
          // v0.1.14: the Runner plugin reports the actual tunnel status
          // (true = connected, RPCs route to the extension core). A
          // non-bool argument is ignored; repeats are deduped.
          final connected = call.arguments;
          if (connected is bool && connected != _lastTunnelStatus) {
            _lastTunnelStatus = connected;
            _dispatch(
              'tunnel status',
              (listener) => listener.onTunnelStatus(connected),
            );
          }
          break;
        default:
          throw MissingPluginException();
      }
    });
  }

  void _dispatch(String label, void Function(ServiceListener) deliver) {
    for (final listener in List.of(_listeners)) {
      try {
        deliver(listener);
      } catch (error) {
        commonPrint.log(
          'Unable to dispatch Android $label: $error',
          logLevel: LogLevel.error,
        );
      }
    }
  }

  Future<bool> start() async {
    _startRequested = true;
    return await methodChannel.invokeMethod<bool>(
          'start',
          ++_commandRevision,
        ) ??
        false;
  }

  Future<bool> stop() async {
    _startRequested = false;
    return await methodChannel.invokeMethod<bool>('stop', ++_commandRevision) ??
        false;
  }

  Future<String> init() async {
    return await methodChannel.invokeMethod<String>(
          'init',
          frames is FfiFrameChannel ? 'ffi' : 'method',
        ) ??
        '';
  }

  /// Tells the platform which session the engine owns, so that it ends with the engine.
  void _attachSession(int session) {
    unawaited(
      methodChannel.invokeMethod<void>('session', session).catchError((
        Object error,
      ) {
        commonPrint.log(
          'Unable to report the Core session: $error',
          logLevel: LogLevel.debug,
        );
      }),
    );
  }

  Future<String> syncState(SharedState state) async {
    return syncStateJson(json.encode(state));
  }

  /// Sends an already-encoded shared-state JSON string on the same
  /// `syncState` channel. Used by the setup action, which merges the
  /// applied profile base into the state before sending: SetupParams
  /// never serializes its base (see models/core.dart), so the plain
  /// [syncState] encoding cannot carry it, and the Runner needs the
  /// base path to forward the profile in the tunnel start options.
  Future<String> syncStateJson(String rawJson) async {
    var payload = rawJson;
    if (system.isIOS) {
      try {
        final decoded = json.decode(rawJson);
        if (decoded is Map<String, dynamic> &&
            decoded['vpnOptions'] is Map<String, dynamic>) {
          final vpnOptions = Map<String, dynamic>.from(
            decoded['vpnOptions'] as Map<String, dynamic>,
          );
          vpnOptions['localDevLoopback'] = await preferences
              .getLocalDevLoopbackEnabled();
          vpnOptions['localDevLoopbackAddress'] = await preferences
              .getLocalDevLoopbackAddress();
          decoded['vpnOptions'] = vpnOptions;
          payload = json.encode(decoded);
        }
      } catch (_) {}
    }
    return await methodChannel.invokeMethod<String>('syncState', payload) ?? '';
  }

  /// Writes the MITM module files the extension Core reads out of the
  /// App Group into it (see [MitmExtensionSync]). The Runner copies the
  /// files and sweeps what no module names any more, in one call. The
  /// config itself no longer travels here: the extension boots from the
  /// profile the Runner forwards in the tunnel start options, so the
  /// `configYaml` argument is ignored by the Runner and kept only so the
  /// channel shape does not change.
  Future<String> syncConfig(
    String configYaml, {
    MitmExtensionSync? mitmSync,
  }) async {
    return await methodChannel.invokeMethod<String>('syncConfig', {
          'yaml': configYaml,
          'moduleFiles': [
            for (final file in mitmSync?.moduleFiles ?? const <MitmExtensionFile>[])
              file.toJson(),
          ],
          'resourceFiles': [
            for (final file
                in mitmSync?.resourceFiles ?? const <MitmExtensionFile>[])
              file.toJson(),
          ],
        }) ??
        '';
  }

  Future<bool> shutdown() async {
    return await methodChannel.invokeMethod<bool>('shutdown') ?? true;
  }

  Future<bool> requestNotificationPermission() async {
    if (!system.isIOS) return false;
    return await methodChannel.invokeMethod<bool>(
          'requestNotificationPermission',
        ) ??
        false;
  }

  Future<String> getNotificationPermission() async {
    if (!system.isIOS) return 'denied';
    return await methodChannel.invokeMethod<String>(
          'getNotificationPermission',
        ) ??
        'notDetermined';
  }

  Future<bool> saveNotificationSettings(Map<String, Object?> settings) async {
    if (!system.isIOS) return false;
    return await methodChannel.invokeMethod<bool>(
          'saveNotificationSettings',
          settings,
        ) ??
        false;
  }

  Future<bool> postLocalNotification({
    required String title,
    String subtitle = '',
    required String body,
    String url = '',
  }) async {
    if (!system.isIOS) return false;
    return await methodChannel.invokeMethod<bool>('postLocalNotification', {
          'title': title,
          'subtitle': subtitle,
          'body': body,
          'url': url,
        }) ??
        false;
  }

  Future<DateTime?> getRunTime() async {
    final ms = await methodChannel.invokeMethod<int>('getRunTime') ?? 0;
    if (ms == 0) {
      return null;
    }
    return DateTime.fromMillisecondsSinceEpoch(ms);
  }

  bool get hasListeners {
    return _listeners.isNotEmpty;
  }

  void addListener(ServiceListener listener) {
    _listeners.add(listener);
  }

  void removeListener(ServiceListener listener) {
    _listeners.remove(listener);
  }
}

Service? get service => system.isAndroid || system.isIOS ? Service() : null;
