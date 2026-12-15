part of 'tailscale.dart';

class TailnetStatusView extends ConsumerWidget {
  const TailnetStatusView({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = context.appLocalizations;
    final phase = ref.watch(tailnetPhaseProvider);
    final status = ref.watch(tailnetStatusProvider).current;
    final signingIn = ref.watch(tailnetSignInProvider);
    final exitBusy = ref.watch(tailnetExitProvider);
    return Scaffold(
      title: l.tailscale,
      body: ListView(
        padding: context.listInsets.page(
          top: context.sectionsTopPadding,
          bottom: context.listInsets.margin + context.bottomInset,
        ),
        children: [
          generateSection(
            items: [
              ListItem(
                title: Text(l.status),
                subtitle: Text(
                  [
                    phase.label,
                    if (status != null && status.name.isNotEmpty) status.name,
                    if (status?.own case final own?)
                      [own.name, ...own.addrs].join(' · '),
                    if (status != null && status.error.isNotEmpty) status.error,
                    if (status != null && status.loginError.isNotEmpty)
                      status.loginError,
                  ].join('\n'),
                ),
              ),
              if (phase == TailnetPhase.needsLogin)
                ListItem(
                  title: Text(
                    signingIn ? l.tailnetSignInPending : l.tailnetLogin,
                  ),
                  onTap: signingIn
                      ? null
                      : () => unawaited(
                          ref.read(tailnetSignInProvider.notifier).signIn(),
                        ),
                ),
            ],
          ),
          if (status != null && status.peers.isNotEmpty)
            generateSection(
              title: l.tailnetPeers,
              items: [
                for (final peer in status.peers)
                  ListItem(
                    title: Text(peer.name),
                    subtitle: Text(
                      [
                        if (peer.addrs.isNotEmpty) peer.addrs.first,
                        peer.online ? l.tailnetOnline : l.tailnetOffline,
                        if (peer.id == status.exitNode) l.exitNode,
                      ].join(' · '),
                    ),
                    trailing: peer.exitOption
                        ? Text(
                            peer.id == status.exitNode
                                ? l.exitNode
                                : l.tailnetNoExit,
                            style: context.listValueStyle,
                          )
                        : null,
                    onTap: peer.exitOption && exitBusy == null
                        ? () => unawaited(
                            ref
                                .read(tailnetExitProvider.notifier)
                                .select(
                                  peer.id == status.exitNode ? null : peer,
                                ),
                          )
                        : null,
                  ),
              ],
            )
          else
            generateSection(
              title: l.tailnetPeers,
              last: true,
              items: [ListItem(title: Text(l.tailnetEmpty))],
            ),
        ],
      ),
    );
  }
}
