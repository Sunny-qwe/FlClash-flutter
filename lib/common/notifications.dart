import 'dart:async';
import 'dart:convert';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/plugins/service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

@immutable
class NotificationSettings {
  const NotificationSettings({
    this.enabled = false,
    this.vpnError = true,
    this.memoryWarning = true,
    this.scriptNotification = true,
    this.subscriptionAlert = true,
    this.tailscaleStatus = true,
    this.vpnConnection = false,
  });

  final bool enabled;
  final bool vpnError;
  final bool memoryWarning;
  final bool scriptNotification;
  final bool subscriptionAlert;
  final bool tailscaleStatus;
  final bool vpnConnection;

  NotificationSettings copyWith({
    bool? enabled,
    bool? vpnError,
    bool? memoryWarning,
    bool? scriptNotification,
    bool? subscriptionAlert,
    bool? tailscaleStatus,
    bool? vpnConnection,
  }) {
    return NotificationSettings(
      enabled: enabled ?? this.enabled,
      vpnError: vpnError ?? this.vpnError,
      memoryWarning: memoryWarning ?? this.memoryWarning,
      scriptNotification: scriptNotification ?? this.scriptNotification,
      subscriptionAlert: subscriptionAlert ?? this.subscriptionAlert,
      tailscaleStatus: tailscaleStatus ?? this.tailscaleStatus,
      vpnConnection: vpnConnection ?? this.vpnConnection,
    );
  }

  Map<String, Object?> toJson() => {
    'enabled': enabled,
    'vpnError': vpnError,
    'memoryWarning': memoryWarning,
    'scriptNotification': scriptNotification,
    'subscriptionAlert': subscriptionAlert,
    'tailscaleStatus': tailscaleStatus,
    'vpnConnection': vpnConnection,
  };

  factory NotificationSettings.fromJson(Map<String, Object?> json) {
    return NotificationSettings(
      enabled: json['enabled'] as bool? ?? false,
      vpnError: json['vpnError'] as bool? ?? true,
      memoryWarning: json['memoryWarning'] as bool? ?? true,
      scriptNotification: json['scriptNotification'] as bool? ?? true,
      subscriptionAlert: json['subscriptionAlert'] as bool? ?? true,
      tailscaleStatus: json['tailscaleStatus'] as bool? ?? true,
      vpnConnection: json['vpnConnection'] as bool? ?? false,
    );
  }
}

class NotificationSettingsNotifier extends Notifier<NotificationSettings> {
  @override
  NotificationSettings build() {
    unawaited(_load());
    return const NotificationSettings();
  }

  Future<void> _load() async {
    final raw = await preferences.getNotificationSettingsJson();
    NotificationSettings loaded = const NotificationSettings();
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = json.decode(raw);
        if (decoded is Map<String, Object?>) {
          loaded = NotificationSettings.fromJson(decoded);
        }
      } catch (_) {}
    }
    if (!ref.mounted) return;
    state = loaded;
    final svc = service;
    if (system.isIOS && svc != null) {
      unawaited(svc.saveNotificationSettings(loaded.toJson()));
    }
  }

  Future<bool> setEnabled(bool value) async {
    if (value && system.isIOS) {
      final granted = await service?.requestNotificationPermission() ?? false;
      if (!granted) {
        return false;
      }
    }
    await update((s) => s.copyWith(enabled: value));
    return true;
  }

  Future<void> update(
    NotificationSettings Function(NotificationSettings) transform,
  ) async {
    final next = transform(state);
    state = next;
    await preferences.setNotificationSettingsJson(json.encode(next.toJson()));
    if (system.isIOS) {
      await service?.saveNotificationSettings(next.toJson());
    }
  }
}

final notificationSettingsProvider =
    NotifierProvider<NotificationSettingsNotifier, NotificationSettings>(
      NotificationSettingsNotifier.new,
    );

final Map<String, DateTime> _subscriptionAlertDedup = {};
const _subscriptionAlertCooldown = Duration(hours: 24);

Future<void> maybeNotifySubscriptionAlert({
  required String profileName,
  SubscriptionInfo? info,
  String? failureError,
}) async {
  if (!system.isIOS) return;
  final raw = await preferences.getNotificationSettingsJson();
  if (raw == null || raw.isEmpty) return;
  NotificationSettings settings;
  try {
    final decoded = json.decode(raw);
    if (decoded is! Map<String, Object?>) return;
    settings = NotificationSettings.fromJson(decoded);
  } catch (_) {
    return;
  }
  if (!settings.enabled || !settings.subscriptionAlert) return;

  final label = profileName.trim().isEmpty ? '订阅' : profileName.trim();
  if (failureError != null && failureError.isNotEmpty) {
    await service?.postLocalNotification(
      title: '订阅更新失败',
      subtitle: label,
      body: failureError,
    );
    return;
  }
  if (info == null) return;

  final now = DateTime.now();
  bool allow(String key) {
    final last = _subscriptionAlertDedup[key];
    if (last != null && now.difference(last) < _subscriptionAlertCooldown) {
      return false;
    }
    _subscriptionAlertDedup[key] = now;
    return true;
  }

  if (info.total > 0) {
    final used = info.upload + info.download;
    final remaining = info.total > used ? info.total - used : 0;
    final ratio = remaining / info.total;
    if (ratio <= 0.1 && allow('traffic:$label')) {
      final pct = (ratio * 100).toStringAsFixed(0);
      await service?.postLocalNotification(
        title: '订阅流量不足提醒',
        subtitle: label,
        body: '剩余流量约 ${remaining.traffic.show}（$pct%），请注意及时续费或切换节点。',
      );
    }
  }

  if (info.expire > 0) {
    final expireAt = DateTime.fromMillisecondsSinceEpoch(info.expire * 1000);
    final diff = expireAt.difference(now);
    if (diff.inSeconds > 0 &&
        diff.inDays <= 3 &&
        allow('expire:$label')) {
      final days = diff.inDays == 0 ? '不足 1 天' : '约 ${diff.inDays} 天';
      await service?.postLocalNotification(
        title: '订阅即将到期提醒',
        subtitle: label,
        body: '该订阅剩余有效期$days，请提前续费以免断网。',
      );
    }
  }
}
