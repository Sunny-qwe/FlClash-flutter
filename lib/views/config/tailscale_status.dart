part of 'tailscale.dart';

class TailnetStatusView extends ConsumerStatefulWidget {
  const TailnetStatusView({super.key});

  @override
  ConsumerState<TailnetStatusView> createState() => _TailnetStatusViewState();
}

class _TailnetStatusViewState extends ConsumerState<TailnetStatusView> {
  final Map<String, MeshPingResult> _pings = {};
  final Map<String, String> _pingErrors = {};
  final Set<String> _pinging = {};

  Future<void> _pingPeer(MeshPeer peer) async {
    final addr = peer.addrs.firstOrNull;
    if (addr == null || addr.isEmpty || _pinging.contains(peer.id)) return;
    setState(() {
      _pinging.add(peer.id);
      _pingErrors.remove(peer.id);
    });
    try {
      final result = await ref
          .read(coreHandlerProvider)
          .api
          .pingPeer(addr, timeout: const Duration(seconds: 5));
      if (!mounted) return;
      setState(() => _pings[peer.id] = result);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _pings.remove(peer.id);
        _pingErrors[peer.id] = compactError(error);
      });
    } finally {
      if (mounted) {
        setState(() => _pinging.remove(peer.id));
      }
    }
  }

  String _formatPing(MeshPingResult ping, bool isZh) {
    final ms = (ping.latency.inMicroseconds / 1000).toStringAsFixed(1);
    final path = switch (ping.path) {
      MeshPath.direct => isZh ? '直连' : 'Direct',
      MeshPath.relay => isZh ? '中继' : 'Relay',
    };
    return ping.via.isEmpty ? '$ms ms · $path' : '$ms ms · $path (${ping.via})';
  }

  @override
  Widget build(BuildContext context) {
    final l = context.appLocalizations;
    final isZh = Localizations.localeOf(context).languageCode == 'zh';
    final phase = ref.watch(tailnetPhaseProvider);
    final status = ref.watch(tailnetStatusProvider).current;
    final signingIn = ref.watch(tailnetSignInProvider);
    final hasAuthKey = ref.watch(
      tailscaleSettingProvider.select((s) => s.authKey.isNotEmpty),
    );
    final exitBusy = ref.watch(tailnetExitProvider);
    final configuredExit = ref.watch(
      tailscaleSettingProvider.select((s) => s.exitNode),
    );
    final exitPeers = [
      for (final peer in status?.peers ?? const <MeshPeer>[])
        if (peer.exitOption) peer,
    ];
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
              if (phase == TailnetPhase.needsLogin) ...[
                if (hasAuthKey)
                  ListItem(
                    title: Text(
                      signingIn == MeshLoginBy.authKey
                          ? l.tailnetSignInPending
                          : (isZh ? '使用已保存密钥登录' : 'Sign in with auth key'),
                    ),
                    trailing: signingIn == MeshLoginBy.authKey
                        ? const ActivityIndicator(size: 18)
                        : null,
                    onTap: signingIn != null
                        ? null
                        : () => unawaited(
                            ref
                                .read(tailnetSignInProvider.notifier)
                                .signIn(MeshLoginBy.authKey),
                          ),
                  ),
                ListItem(
                  title: Text(
                    signingIn == MeshLoginBy.link
                        ? l.tailnetSignInPending
                        : l.tailnetLogin,
                  ),
                  trailing: signingIn == MeshLoginBy.link
                      ? const ActivityIndicator(size: 18)
                      : null,
                  onTap: signingIn != null
                      ? null
                      : () => unawaited(
                          ref.read(tailnetSignInProvider.notifier).signIn(),
                        ),
                ),
              ],
              if (status != null &&
                  status.state == MeshState.running &&
                  exitPeers.isNotEmpty)
                Builder(
                  builder: (context) {
                    final selectedExit = switch (status.exitPeer) {
                      final active? => active.addrs.firstOrNull ?? active.name,
                      null => configuredExit == 'auto:any' ? 'auto:any' : '',
                    };
                    final options = <String>{
                      '',
                      'auto:any',
                      for (final peer in exitPeers)
                        peer.addrs.firstOrNull ?? peer.name,
                      selectedExit,
                    }.toList();
                    return ListItem<String>.options(
                      title: Text(l.exitNode),
                      options: options,
                      value: selectedExit,
                      textBuilder: (value) {
                        if (value.isEmpty) return l.tailnetNoExit;
                        if (value == 'auto:any') {
                          return isZh ? '自动选择 (auto:any)' : 'Auto (auto:any)';
                        }
                        final match = exitPeers
                            .where(
                              (p) => (p.addrs.firstOrNull ?? p.name) == value,
                            )
                            .firstOrNull;
                        return match?.name ?? value;
                      },
                      onChanged: (value) {
                        if (exitBusy != null) return;
                        unawaited(
                          ref
                              .read(tailnetExitProvider.notifier)
                              .selectAddress(value),
                        );
                      },
                    );
                  },
                ),
            ],
          ),
          if (status != null && status.peers.isNotEmpty)
            generateSection(
              title: l.tailnetPeers,
              footer: isZh
                  ? '点击在线节点可测速（查看直连/中继与延迟）。'
                  : 'Tap an online peer to ping (latency & direct/relay path).',
              items: [
                for (final peer in status.peers)
                  ListItem(
                    title: Text(peer.name),
                    subtitle: Text(
                      [
                        [
                          if (peer.addrs.isNotEmpty) peer.addrs.first,
                          if (peer.os.isNotEmpty) peer.os,
                          peer.online ? l.tailnetOnline : l.tailnetOffline,
                          if (peer.id == status.exitNode) l.exitNode,
                        ].join(' · '),
                        if (peer.dnsName.isNotEmpty) peer.dnsName,
                        if (peer.routes.isNotEmpty)
                          '${isZh ? '子网路由' : 'Routes'}: ${peer.routes.join(', ')}',
                        if (peer.rx > 0 || peer.tx > 0)
                          '↓ ${peer.rx.traffic.show}  ↑ ${peer.tx.traffic.show}',
                        if (_pings[peer.id] case final ping?)
                          _formatPing(ping, isZh),
                        if (_pingErrors[peer.id] case final err?)
                          '${isZh ? '测速失败' : 'Ping failed'}: $err',
                      ].join('\n'),
                    ),
                    trailing: _pinging.contains(peer.id)
                        ? const ActivityIndicator(size: 18)
                        : (peer.exitOption
                              ? Text(
                                  peer.id == status.exitNode
                                      ? l.exitNode
                                      : (isZh ? '可作出口' : 'Exit'),
                                  style: context.listValueStyle,
                                )
                              : null),
                    onTap: peer.online && peer.addrs.isNotEmpty
                        ? () => unawaited(_pingPeer(peer))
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
