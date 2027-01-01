import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/ui/ui.dart';
import 'package:fl_clash/views/config/tailscale.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'live_status.dart';

final class TailnetLiveStatus extends LiveStatus {
  const TailnetLiveStatus(this.phase, {this.status, super.preview});

  final TailnetPhase phase;
  final MeshStatus? status;

  @override
  String? pillNumber(int count) => null;

  String _title(AppLocalizations appLocalizations) => switch (phase) {
    TailnetPhase.needsLogin => appLocalizations.tailnetSignInTitle,
    TailnetPhase.needsApproval => appLocalizations.tailnetApprovalTitle,
    TailnetPhase.connected => appLocalizations.tailnetConnectedTitle,
    TailnetPhase.failed => appLocalizations.tailnetFailedTitle,
    TailnetPhase.off ||
    TailnetPhase.idle ||
    TailnetPhase.connecting => appLocalizations.tailnetConnectingTitle,
  };

  @override
  LiveStatusPill pillOf(BuildContext context) {
    final colorScheme = context.colorScheme;
    return (
      fill: colorScheme.primary,
      content: colorScheme.onPrimary,
      label: _title(context.appLocalizations),
      glyph: const GlyphIcon(AppGlyphs.computer, fill: 0),
    );
  }

  String _body(AppLocalizations appLocalizations) {
    final status = this.status;
    return switch (phase) {
      TailnetPhase.needsLogin => switch (status?.loginError) {
        final error? when error.isNotEmpty => error,
        _ => appLocalizations.tailnetSignInDesc,
      },
      TailnetPhase.needsApproval => appLocalizations.tailnetApprovalDesc,
      TailnetPhase.connected => [
        if (status != null && status.name.isNotEmpty) status.name,
        if (status?.exitPeer case final exit?)
          appLocalizations.exitNodeNamed(exit.name),
      ].join('\n'),
      TailnetPhase.failed => status?.error ?? '',
      TailnetPhase.off ||
      TailnetPhase.idle ||
      TailnetPhase.connecting => appLocalizations.tailnetConnectingDesc,
    };
  }

  void _openPage(BuildContext context) {
    Navigator.of(context).pop();
    unawaited(pushNestedPage(context, const TailscaleView()));
  }

  @override
  LiveStatusCard cardOf(
    BuildContext context,
    WidgetRef ref,
    LiveStatusCardScope scope,
  ) {
    final colorScheme = context.colorScheme;
    final appLocalizations = context.appLocalizations;
    final action = switch (phase) {
      TailnetPhase.needsLogin => (
        label: switch (ref.watch(tailnetSignInProvider)) {
          MeshLoginBy.link => appLocalizations.tailnetSignInPending,
          MeshLoginBy.authKey => appLocalizations.connecting,
          null => appLocalizations.tailnetLogin,
        },
        onPressed: scope.effect(
          () => unawaited(ref.read(tailnetSignInProvider.notifier).signIn()),
        ),
        background: scope.neutral,
        foreground: colorScheme.onSurface,
      ),
      TailnetPhase.connecting ||
      TailnetPhase.needsApproval ||
      TailnetPhase.connected ||
      TailnetPhase.failed => (
        label: appLocalizations.view,
        onPressed: scope.effect(() => _openPage(context)),
        background: scope.neutral,
        foreground: colorScheme.onSurface,
      ),
      TailnetPhase.off || TailnetPhase.idle => null,
    };
    return (
      tint: scope.neutral,
      hero: Center(
        child: GlyphIcon(
          AppGlyphs.computer,
          size: 48,
          color: colorScheme.primary,
        ),
      ),
      title: _title(appLocalizations),
      body: _body(appLocalizations),
      action: action,
      ask: null,
    );
  }
}

List<LiveStatus> watchTailnetStatuses(
  WidgetRef ref, {
  required bool separateCore,
}) {
  if (!ref.watch(tailnetLiveProvider)) return const [];
  return [
    TailnetLiveStatus(
      ref.watch(tailnetPhaseProvider),
      status: ref.watch(tailnetStatusProvider).current,
    ),
  ];
}

const _previewStatus = MeshStatus(
  state: MeshState.running,
  name: 'example.ts.net',
  error: 'control server unreachable',
  own: MeshPeer(id: '1', name: 'this', addrs: ['100.101.2.3']),
  exitNode: '2',
  peers: [
    MeshPeer(id: '2', name: 'router', online: true),
    MeshPeer(id: '3', name: 'nas', online: true),
    MeshPeer(id: '4', name: 'laptop'),
  ],
);

const tailnetStatusPreviews = <LiveStatus>[
  TailnetLiveStatus(
    TailnetPhase.connected,
    status: _previewStatus,
    preview: 'tailnet',
  ),
  TailnetLiveStatus(TailnetPhase.connecting, preview: 'tailnetConnecting'),
  TailnetLiveStatus(TailnetPhase.needsLogin, preview: 'tailnetSignIn'),
  TailnetLiveStatus(
    TailnetPhase.needsApproval,
    status: _previewStatus,
    preview: 'tailnetApproval',
  ),
  TailnetLiveStatus(
    TailnetPhase.failed,
    status: _previewStatus,
    preview: 'tailnetFailed',
  ),
];
