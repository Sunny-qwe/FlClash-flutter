import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

part 'tailscale_status.dart';

void _updateTailscale(WidgetRef ref, Tailscale Function(Tailscale) update) {
  ref.read(tailscaleSettingProvider.notifier).update(update);
  final setup = ref.read(setupActionProvider.notifier);
  setup.updateConfigDebounce();
  setup.applyProfileDebounce(silence: true, force: true);
}

ConfigToggleItem _tailscaleToggle({
  Widget? leading,
  required ConfigLabel title,
  required bool Function(Tailscale state) select,
  required Tailscale Function(Tailscale state, bool value) update,
}) {
  return ConfigToggleItem(
    leading: leading,
    title: title,
    selector: tailscaleSettingProvider.select(select),
    onChanged: (ref, value) =>
        _updateTailscale(ref, (state) => update(state, value)),
  );
}

/// The Core refuses the whole config for any other scheme.
String? validateControlUrl(String? value, AppLocalizations appLocalizations) {
  final uri = Uri.tryParse(value ?? '');
  return uri != null &&
          (uri.isScheme('http') || uri.isScheme('https')) &&
          uri.host.isNotEmpty
      ? null
      : appLocalizations.urlTip(appLocalizations.controlServer);
}

class TailscaleEntry extends ConsumerWidget {
  const TailscaleEntry({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final phase = ref.watch(tailnetPhaseProvider);
    return ListItem.open(
      title: Text(context.appLocalizations.tailscale),
      subtitle: Text(phase.label),
      leading: const GlyphIcon(AppGlyphs.computer),
      widget: const TailscaleView(),
    );
  }
}

class TailscaleView extends StatelessWidget {
  const TailscaleView({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    return Scaffold(
      title: l.tailnetSettings,
      body: ListView(
        padding: context.listInsets.page(
          top: context.sectionsTopPadding,
          bottom: context.listInsets.margin + context.bottomInset,
        ),
        children: [
          generateSection(
            footer: l.tailnetReconnectNote,
            items: [
              _tailscaleToggle(
                leading: const GlyphIcon(AppGlyphs.computer),
                title: (l) => l.enableTailscale,
                select: (s) => s.enable,
                update: (s, value) => s.copyWith(enable: value),
              ),
              const _StatusItem(),
            ],
          ),
          generateSection(
            title: l.tailnetThisDevice,
            items: [
              const _ServerOrName(hostname: true),
              _tailscaleToggle(
                title: (l) => l.ephemeralDevice,
                select: (s) => s.ephemeral,
                update: (s, value) => s.copyWith(ephemeral: value),
              ),
            ],
          ),
          generateSection(
            title: l.tailnetRouting,
            items: [
              _tailscaleToggle(
                title: (l) => l.acceptSubnetRoutes,
                select: (s) => s.acceptRoutes,
                update: (s, value) => s.copyWith(acceptRoutes: value),
              ),
              _tailscaleToggle(
                title: (l) => l.exitNodeLanAccess,
                select: (s) => s.exitNodeAllowLanAccess,
                update: (s, value) => s.copyWith(exitNodeAllowLanAccess: value),
              ),
            ],
          ),
          generateSection(
            title: l.tailnetLogin,
            items: const [_ServerOrName(hostname: false), _AuthKeyItem()],
          ),
          const _SignOutSection(),
        ],
      ),
    );
  }
}

class _StatusItem extends ConsumerWidget {
  const _StatusItem();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final phase = ref.watch(tailnetPhaseProvider);
    return ListItem.open(
      title: Text(context.appLocalizations.status),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4,
        children: [
          Text(phase.label, style: context.listValueStyle),
          const GlyphIcon(AppGlyphs.chevronForward),
        ],
      ),
      widget: const TailnetStatusView(),
    );
  }
}

class _ServerOrName extends ConsumerWidget {
  const _ServerOrName({required this.hostname});

  final bool hostname;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.appLocalizations;
    String select(Tailscale s) => hostname ? s.hostname : s.controlUrl;
    final value = ref.watch(tailscaleSettingProvider.select(select));
    final title = hostname ? l.deviceName : l.controlServer;
    final empty = hostname ? l.optional : l.tailnetOfficial;
    return ListItem.input(
      title: Text(title),
      trailing: Text(
        value.isEmpty ? empty : value,
        style: context.listValueStyle,
      ),
      dialogTitle: title,
      value: value,
      keyboardType: hostname ? null : TextInputType.url,
      validator: (text) {
        final input = text?.trim() ?? '';
        if (input.isEmpty) return null;
        return hostname ? validateHost(input, l) : validateControlUrl(input, l);
      },
      onChanged: (input) {
        if (input == null) return;
        final text = input.trim();
        _updateTailscale(
          ref,
          (s) => hostname
              ? s.copyWith(hostname: text)
              : s.copyWith(controlUrl: text),
        );
      },
    );
  }
}

class _SignOutSection extends ConsumerWidget {
  const _SignOutSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.appLocalizations;
    if (!ref.watch(tailnetEnabledProvider) ||
        ref.watch(tailnetStatusProvider.select((v) => v.current?.state)) !=
            MeshState.running) {
      return const SizedBox.shrink();
    }
    return generateSection(
      last: true,
      items: [
        ListItem(
          title: Text(
            l.tailnetLogout,
            style: TextStyle(color: context.colorScheme.error),
          ),
          onTap: () => unawaited(
            ref
                .read(coreHandlerProvider)
                .api
                .logoutTailnet()
                .catchError(
                  (Object error) => dialogs.showBanner(
                    compactError(error),
                    level: BannerLevel.error,
                  ),
                ),
          ),
        ),
      ],
    );
  }
}

class _AuthKeyItem extends ConsumerWidget {
  const _AuthKeyItem();

  Future<void> _edit(BuildContext context, WidgetRef ref, String value) async {
    final result = await dialogs.showCommonDialog<String>(
      child: InputDialog(
        title: context.appLocalizations.authKey,
        value: value,
        hintText: context.appLocalizations.optional,
        obscureText: true,
      ),
    );
    if (result == null || !context.mounted) return;
    _updateTailscale(ref, (state) => state.copyWith(authKey: result.trim()));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final authKey = ref.watch(
      tailscaleSettingProvider.select((state) => state.authKey),
    );
    return ListItem(
      title: Text(context.appLocalizations.authKey),
      trailing: Text(
        authKey.isEmpty ? context.appLocalizations.tailnetBrowser : '••••••••',
        style: context.listValueStyle,
      ),
      onTap: () => unawaited(_edit(context, ref, authKey)),
    );
  }
}
