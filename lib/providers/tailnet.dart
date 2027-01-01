import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:prism_ui/banner.dart';
import 'package:url_launcher/url_launcher.dart';

import 'action.dart';
import 'app.dart';
import 'config.dart';
import 'core.dart';
import 'state.dart';

final tailnetEnabledProvider = Provider<bool>(
  (ref) => ref.watch(tailscaleSettingProvider.select((s) => s.enable)),
);

extension TailnetSnapshot on AsyncValue<MeshStatus?> {
  MeshStatus? get current => isLoading || hasError ? null : value;
}

final tailnetStatusProvider = StreamProvider.autoDispose<MeshStatus?>((ref) {
  final enabled = ref.watch(tailnetEnabledProvider);
  if (!enabled ||
      !ref.watch(isStartProvider) ||
      ref.watch(coreStatusProvider) != CoreStatus.connected) {
    return Stream.value(null);
  }
  return ref.watch(coreHandlerProvider).api.watchTailnet();
});

const _linkTimeout = Duration(seconds: 30);

class TailnetSignIn extends Notifier<MeshLoginBy?> {
  /// What the login under way signs in with.
  @override
  MeshLoginBy? build() => null;

  Future<void> signIn([MeshLoginBy by = MeshLoginBy.link]) async {
    if (state != null ||
        ref.read(tailnetStatusProvider).current?.state !=
            MeshState.needsLogin) {
      return;
    }
    state = by;
    final ready = Completer<String?>();
    late final ProviderSubscription<AsyncValue<MeshStatus?>> watch;
    late final Timer timeout;
    void stop() {
      timeout.cancel();
      if (watch.closed) return;
      watch.close();
      if (!ready.isCompleted) ready.complete(null);
      if (ref.mounted) state = null;
    }

    watch = ref.listen(tailnetStatusProvider, (previous, next) {
      final status = next.current;
      if (status == null || status.state != MeshState.needsLogin) {
        stop();
      } else if (by == MeshLoginBy.authKey) {
        final error = status.loginError;
        if (error.isNotEmpty && previous?.current?.loginError != error) stop();
      } else if (!ready.isCompleted &&
          status.login is MeshLoginReady &&
          previous?.current?.loginUrl != status.loginUrl) {
        ready.complete(status.loginUrl);
      }
    });
    timeout = Timer(_linkTimeout, stop);
    final unregister = ref.onDispose(() {
      timeout.cancel();
      if (!ready.isCompleted) ready.complete(null);
    });
    try {
      await ref.read(coreHandlerProvider).api.loginTailnet(by: by);
      final url = await ready.future;
      timeout.cancel();
      if (watch.closed ||
          url == null ||
          url.isEmpty ||
          watch.read().current?.loginUrl != url) {
        return;
      }
      if (!url.startsWith(RegExp('https?://'))) {
        final l = currentAppLocalizations;
        final confirmed = await dialogs.showMessage(
          message: TextSpan(text: url),
          title: l.externalLink,
          confirmText: l.go,
        );
        if (confirmed != true ||
            !ref.mounted ||
            watch.closed ||
            watch.read().current?.loginUrl != url) {
          return;
        }
      }
      await launchUrl(Uri.parse(url));
    } catch (error) {
      if (ref.mounted && !watch.closed) {
        dialogs.showBanner(
          userFacingErrorMessage(error, currentAppLocalizations),
          level: BannerLevel.error,
        );
      }
    } finally {
      unregister();
      stop();
    }
  }
}

final tailnetSignInProvider = NotifierProvider<TailnetSignIn, MeshLoginBy?>(
  TailnetSignIn.new,
);

class TailnetExit extends Notifier<String?> {
  @override
  String? build() => null;

  Future<void> select(MeshPeer? peer) =>
      selectAddress(peer?.addrs.firstOrNull ?? peer?.name ?? '');

  Future<void> selectAddress(String address) async {
    if (state != null) return;
    state = address;
    try {
      // mesh.setExitNode is gone (be7821a7): the exit node travels in
      // mesh.tailscale.exit-node and takes effect on the re-apply the
      // config update below triggers.
      ref
          .read(tailscaleSettingProvider.notifier)
          .update((s) => s.copyWith(exitNode: address));
      unawaited(ref.read(setupActionProvider.notifier).updateConfigDebounce());
    } catch (error) {
      dialogs.showBanner(compactError(error), level: BannerLevel.error);
    } finally {
      if (ref.mounted) state = null;
    }
  }
}

final tailnetExitProvider = NotifierProvider<TailnetExit, String?>(
  TailnetExit.new,
);

final tailnetPhaseProvider = Provider<TailnetPhase>((ref) {
  if (!ref.watch(tailnetEnabledProvider)) {
    return TailnetPhase.off;
  }
  if (!ref.watch(isStartProvider)) {
    return TailnetPhase.idle;
  }
  final status = ref.watch(tailnetStatusProvider);
  if (status.hasError) return TailnetPhase.failed;
  return switch (status.current?.state) {
    null || MeshState.starting || MeshState.stopped => TailnetPhase.connecting,
    MeshState.needsLogin => TailnetPhase.needsLogin,
    MeshState.needsApproval => TailnetPhase.needsApproval,
    MeshState.running => TailnetPhase.connected,
    MeshState.failed => TailnetPhase.failed,
  };
});

final tailnetLiveProvider = Provider<bool>((ref) {
  final phase = ref.watch(tailnetPhaseProvider);
  return phase != TailnetPhase.off &&
      phase != TailnetPhase.idle &&
      ref.watch(heldCoreStatusProvider) != CoreStatus.disconnected;
});

extension TailnetPhaseLabel on TailnetPhase {
  String get label => switch (this) {
    TailnetPhase.off => currentAppLocalizations.tailnetOff,
    TailnetPhase.idle => currentAppLocalizations.tailnetIdle,
    TailnetPhase.connecting => currentAppLocalizations.tailnetConnecting,
    TailnetPhase.needsLogin => currentAppLocalizations.tailnetNeedsLogin,
    TailnetPhase.needsApproval => currentAppLocalizations.tailnetNeedsApproval,
    TailnetPhase.connected => currentAppLocalizations.tailnetConnected,
    TailnetPhase.failed => currentAppLocalizations.tailnetFailed,
  };
}
