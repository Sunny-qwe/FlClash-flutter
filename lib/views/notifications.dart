import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/notifications.dart';
import 'package:fl_clash/plugins/service.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class NotificationsView extends ConsumerStatefulWidget {
  const NotificationsView({super.key});

  @override
  ConsumerState<NotificationsView> createState() => _NotificationsViewState();
}

class _NotificationsViewState extends ConsumerState<NotificationsView> {
  String _permission = 'notDetermined';

  @override
  void initState() {
    super.initState();
    unawaited(_refreshPermission());
  }

  Future<void> _refreshPermission() async {
    final status = await service?.getNotificationPermission() ?? 'denied';
    if (!mounted) return;
    setState(() => _permission = status);
  }

  Future<void> _toggleMaster(bool value, bool isZh) async {
    final ok = await ref
        .read(notificationSettingsProvider.notifier)
        .setEnabled(value);
    await _refreshPermission();
    if (!mounted) return;
    if (value && !ok) {
      dialogs.showBanner(
        isZh
            ? '未获得系统通知权限，请在 iOS 设置 → 通知 → FlClash 中开启'
            : 'Notification permission denied. Enable it in iOS Settings → Notifications → FlClash.',
        level: BannerLevel.warning,
      );
    }
  }

  Future<void> _sendTest(bool isZh) async {
    final sent =
        await service?.postLocalNotification(
          title: 'FlClash',
          subtitle: isZh ? '系统通知测试' : 'Notification test',
          body: isZh
              ? '通知功能已就绪，VPN 异常、内存预警及脚本通知将通过此渠道推送。'
              : 'Notifications are active for VPN alerts, memory warnings, and scripts.',
        ) ??
        false;
    if (!mounted) return;
    dialogs.showBanner(
      sent
          ? (isZh ? '测试通知已发送' : 'Test notification sent')
          : (isZh ? '发送失败，请检查系统通知权限' : 'Failed to send test notification'),
      level: sent ? BannerLevel.success : BannerLevel.error,
    );
  }

  @override
  Widget build(BuildContext context) {
    final isZh = Localizations.localeOf(context).languageCode == 'zh';
    final settings = ref.watch(notificationSettingsProvider);
    final notifier = ref.read(notificationSettingsProvider.notifier);
    return Scaffold(
      title: isZh ? '系统通知' : 'Notifications',
      body: ListView(
        padding: context.listInsets.page(
          top: context.sectionsTopPadding,
          bottom: 20 + context.bottomInset,
        ),
        children: [
          generateSection(
            footer: _permission == 'denied'
                ? (isZh
                      ? '当前 iOS 系统通知权限已关闭，请前往系统「设置 → 通知 → FlClash」开启。'
                      : 'System notification permission is denied. Enable it in iOS Settings.')
                : (isZh
                      ? '纯事件触发，零常驻内存与功耗开销；主 App 在后台时 VPN 扩展也可直接推送横幅。'
                      : 'Event-driven with zero background overhead; extension alerts work even when the app is closed.'),
            items: [
              ListItem.toggle(
                title: Text(isZh ? '启用系统通知' : 'Enable notifications'),
                value: settings.enabled,
                onChanged: (value) => unawaited(_toggleMaster(value, isZh)),
              ),
            ],
          ),
          if (settings.enabled) ...[
            generateSection(
              title: isZh ? '通知类型' : 'Alert categories',
              items: [
                ListItem.toggle(
                  title: Text(
                    isZh ? 'VPN 异常断连与启动失败' : 'VPN errors & unexpected stops',
                  ),
                  subtitle: Text(
                    isZh
                        ? '启动失败、看门狗断开或被系统异常停止时立即提醒'
                        : 'Alert on startup failure, watchdog stop, or unexpected disconnect',
                  ),
                  value: settings.vpnError,
                  onChanged: (v) =>
                      unawaited(notifier.update((s) => s.copyWith(vpnError: v))),
                ),
                ListItem.toggle(
                  title: Text(isZh ? '内存高压预警' : 'High memory warning'),
                  subtitle: Text(
                    isZh
                        ? '扩展逼近 iOS 50 MB 红线触发降载时提醒（5 分钟冷却）'
                        : 'Alert when extension approaches the 50 MB iOS limit (5 min cooldown)',
                  ),
                  value: settings.memoryWarning,
                  onChanged: (v) => unawaited(
                    notifier.update((s) => s.copyWith(memoryWarning: v)),
                  ),
                ),
                ListItem.toggle(
                  title: Text(isZh ? 'MITM 脚本通知' : 'MITM script notifications'),
                  subtitle: Text(
                    isZh
                        ? '透传脚本内 \$notification.post / \$notify 弹窗（支持点击跳转链接）'
                        : 'Forward \$notification.post / \$notify alerts from MITM scripts',
                  ),
                  value: settings.scriptNotification,
                  onChanged: (v) => unawaited(
                    notifier.update((s) => s.copyWith(scriptNotification: v)),
                  ),
                ),
                ListItem.toggle(
                  title: Text(
                    isZh ? '订阅更新与流量/到期提醒' : 'Subscription & quota alerts',
                  ),
                  subtitle: Text(
                    isZh
                        ? '订阅更新失败、剩余流量低于 10% 或 3 天内到期时提醒'
                        : 'Alert on update failure, <10% traffic left, or expiring within 3 days',
                  ),
                  value: settings.subscriptionAlert,
                  onChanged: (v) => unawaited(
                    notifier.update((s) => s.copyWith(subscriptionAlert: v)),
                  ),
                ),
                ListItem.toggle(
                  title: Text(isZh ? 'Tailscale 状态提醒' : 'Tailscale status'),
                  subtitle: Text(
                    isZh
                        ? '需要授权登录、等待审批、已连接或失败时提醒'
                        : 'Alert on login required, approval pending, connected, or failed',
                  ),
                  value: settings.tailscaleStatus,
                  onChanged: (v) => unawaited(
                    notifier.update((s) => s.copyWith(tailscaleStatus: v)),
                  ),
                ),
                ListItem.toggle(
                  title: Text(
                    isZh ? 'VPN 正常连接与断开' : 'VPN connected / disconnected',
                  ),
                  subtitle: Text(
                    isZh
                        ? '每次手动连接或断开 VPN 时发送横幅提示'
                        : 'Notify on every normal VPN connect or disconnect',
                  ),
                  value: settings.vpnConnection,
                  onChanged: (v) => unawaited(
                    notifier.update((s) => s.copyWith(vpnConnection: v)),
                  ),
                ),
              ],
            ),
            generateSection(
              last: true,
              items: [
                ListItem(
                  leading: const GlyphIcon(AppGlyphs.info),
                  title: Text(isZh ? '发送测试通知' : 'Send test notification'),
                  onTap: () => unawaited(_sendTest(isZh)),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
