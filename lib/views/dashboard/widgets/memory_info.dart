import 'dart:io';
import 'dart:math';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/views/dashboard/layout.dart';
import 'package:fl_clash/views/dashboard/style.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'card.dart';
import 'traffic_beat.dart';

@immutable
class MemorySnapshot {
  const MemorySnapshot({
    this.app = 0,
    this.coreTotal = 0,
    this.core,
    this.coreStats,
    this.coreInProcess = false,
    this.coreUnavailable = false,
  });

  final int app;
  final int coreTotal;
  final CoreMemoryStats? core;
  final CoreStats? coreStats;
  final bool coreInProcess;

  /// A connected Core whose sample failed is unknown, not a measured 0 B.
  final bool coreUnavailable;

  int get total => app + coreTotal;

  int get coreOther => max(0, coreTotal - (core?.runtimeTotal ?? 0));

  /// On Android the Core shares the app process, so its runtime accounting is
  /// carved out of the process RSS instead of added on top of it.
  static MemorySnapshot resolve({
    required int rss,
    required CoreMemoryStats? core,
    required bool coreInProcess,
    CoreStats? coreStats,
    bool coreUnavailable = false,
  }) {
    if (core == null) {
      return MemorySnapshot(
        app: rss,
        coreStats: coreStats,
        coreInProcess: coreInProcess,
        coreUnavailable: coreUnavailable,
      );
    }
    if (coreInProcess) {
      final runtime = core.runtimeTotal;
      return MemorySnapshot(
        app: max(0, rss - runtime),
        coreTotal: runtime,
        core: core,
        coreStats: coreStats,
        coreInProcess: true,
      );
    }
    return MemorySnapshot(
      app: rss,
      coreTotal: core.rss,
      core: core,
      coreStats: coreStats,
    );
  }
}

typedef MemoryReader = Future<MemorySnapshot> Function();

String? _lastMemorySampleState;

void _traceMemorySample(String state, String detail, {bool unavailable = false}) {
  if (state == _lastMemorySampleState) return;
  _lastMemorySampleState = state;
  commonPrint.log(
    'memory sample $detail',
    logLevel: unavailable ? LogLevel.warning : LogLevel.info,
  );
}

Future<MemorySnapshot?> _readMemory(
  WidgetRef ref,
  MemoryReader? reader, {
  CoreStatsView? view,
}) async {
  try {
    return reader != null ? await reader() : await _readSnapshot(ref, view: view);
  } catch (error) {
    commonPrint.log(
      'updateMemory error: $error',
      logLevel: coreFailureLogLevel(error),
    );
    return null;
  }
}

Future<MemorySnapshot> _readSnapshot(
  WidgetRef ref, {
  CoreStatsView? view,
}) async {
  final rss = ProcessInfo.currentRss;
  final coreConnected = ref.read(coreStatusProvider) == CoreStatus.connected;
  CoreMemoryStats? core;
  CoreStats? coreStats;
  var coreInProcess = system.isAndroid;
  var coreUnavailable = false;
  if (coreConnected) {
    try {
      // Read the DTO before mapping: the iOS host identifies the actual
      // answering process. Equal RSS values do not imply a shared process.
      final stats = await ref.read(coreHandlerProvider).api.stats(view: view);
      coreInProcess = system.isAndroid ||
          stats.hostProcess == CoreStatsProcess.app;
      core = memoryOf(stats);
      coreStats = stats;
      if (stats.rss == 0 ||
          (system.isIOS && stats.hostProcess == CoreStatsProcess.unknown)) {
        coreUnavailable = true;
        core = null;
        coreStats = null;
        _traceMemorySample(
          'invalid:${stats.hostProcess.name}',
          'unavailable: core.stats rss=${stats.rss} '
          'hostProcess=${stats.hostProcess.name}',
          unavailable: true,
        );
      } else {
        _traceMemorySample(
          'ok:${stats.hostProcess.name}',
          'received: core.stats rss=${stats.rss} '
          'hostProcess=${stats.hostProcess.name} appRSS=$rss',
        );
      }
    } catch (error) {
      coreUnavailable = true;
      // Keep the local app RSS live. A failed RPC must not masquerade as
      // measured 0 B or disappear from the exported warning-level log.
      _traceMemorySample(
        'failed:${error.runtimeType}',
        'unavailable: core.stats: ${compactError(error)}',
        unavailable: true,
      );
    }
  }
  if (!coreConnected && ref.read(runTimeProvider) != null) {
    coreUnavailable = true;
    _traceMemorySample(
      'skipped:${ref.read(coreStatusProvider).name}',
      'skipped: coreStatus=${ref.read(coreStatusProvider).name} '
      'while tunnel runtime is present',
      unavailable: true,
    );
  } else if (!coreConnected) {
    _traceMemorySample('stopped', 'skipped: Core disconnected and tunnel stopped');
  }
  return MemorySnapshot.resolve(
    rss: rss,
    core: core,
    coreStats: coreStats,
    coreInProcess: coreInProcess,
    coreUnavailable: coreUnavailable,
  );
}

class MemoryInfo extends ConsumerStatefulWidget {
  final MemoryReader? memoryReader;

  const MemoryInfo({super.key, @visibleForTesting this.memoryReader});

  @override
  ConsumerState<MemoryInfo> createState() => _MemoryInfoState();
}

class _MemoryInfoState extends ConsumerState<MemoryInfo>
    with
        WidgetsBindingObserver,
        ActivePollingMixin<MemoryInfo>,
        TrafficBeatMixin<MemoryInfo> {
  final _memoryStateNotifier = ValueNotifier<MemorySnapshot>(
    const MemorySnapshot(),
  );
  var _detailOpen = false;

  @override
  Duration get pollInterval => const Duration(seconds: 2);

  @override
  bool get canPoll => super.canPoll && !_detailOpen;

  @override
  void dispose() {
    _memoryStateNotifier.dispose();
    super.dispose();
  }

  @override
  Future<void> poll(PollGuard isCurrent) async {
    final memory = await _readMemory(ref, widget.memoryReader);
    if (memory == null || !isCurrent()) {
      return;
    }
    showOnBeat(() => _memoryStateNotifier.value = memory);
  }

  // The sheet outlives the card when a resize swaps the dashboard layout, so it
  // reads on its own and the card rests until it closes.
  Future<void> _showDetail() async {
    if (_detailOpen) {
      return;
    }
    _detailOpen = true;
    stopPolling();
    await showNestedSheet(
      context,
      builder: (_) => MemoryDetailSheet(
        initial: _memoryStateNotifier.value,
        memoryReader: widget.memoryReader,
      ),
    );
    if (!mounted) {
      return;
    }
    _detailOpen = false;
    restartPolling();
  }

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final density = DashboardDensityScope.of(context);
    final mobile = !density.isDesktop;
    final summary = ValueListenableBuilder(
      valueListenable: _memoryStateNotifier,
      builder: (_, memory, _) =>
          _MemorySummary(memory: memory, density: density),
    );
    return DashboardCard(
      semanticLabel: appLocalizations.memoryInfo,
      onTap: mobile ? _showDetail : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: mobile ? MainAxisSize.min : MainAxisSize.max,
        children: [
          DashboardCardHeader(
            glyph: AppGlyphs.memory,
            title: appLocalizations.memoryInfo,
            chevron: mobile,
            trailing: [
              if (!mobile)
                Transform.translate(
                  offset: const Offset(8, 0),
                  child: DashboardIconButton(
                    glyph: AppGlyphs.chevronForward,
                    tooltip: appLocalizations.details(
                      appLocalizations.memoryInfo,
                    ),
                    onPressed: _showDetail,
                  ),
                ),
            ],
          ),
          SizedBox(
            height: mobile
                ? 12
                : density.isCompact
                ? 4
                : 6,
          ),
          if (mobile) summary else Expanded(child: summary),
        ],
      ),
    );
  }
}

class _MemorySummary extends StatelessWidget {
  const _MemorySummary({required this.memory, required this.density});

  final MemorySnapshot memory;
  final DashboardDensity density;

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final colorScheme = context.colorScheme;
    final mobile = !density.isDesktop;
    final compact = density.isCompact;
    final total = memory.total.traffic;
    final figure = mobile ? AppTextStyle.title1 : AppTextStyle.title2;
    final parts = [
      (
        label: memory.coreInProcess
            ? appLocalizations.memoryAppShared
            : appLocalizations.app,
        bytes: memory.app,
        unavailable: false,
        color: colorScheme.primary,
      ),
      if (!memory.coreInProcess || memory.coreTotal > 0 || memory.coreUnavailable)
        (
          label: appLocalizations.core,
          bytes: memory.coreTotal,
          unavailable: memory.coreUnavailable,
          color: DashboardColors.of(context).series2,
        ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: mobile ? MainAxisSize.min : MainAxisSize.max,
      children: [
        Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: total.value,
                style: DashboardText.figure(context, figure),
              ),
              TextSpan(
                text: ' ${total.unit}',
                style: DashboardText.unit(context, AppTextStyle.footnote),
              ),
            ],
          ),
          maxLines: 1,
        ),
        if (mobile) const SizedBox(height: 14) else const Spacer(),
        ProportionBar(
          segments: [
            for (final part in parts) (value: part.bytes, color: part.color),
          ],
        ),
        SizedBox(height: compact ? 8 : 10),
        Wrap(
          spacing: 16,
          runSpacing: 4,
          children: [
            for (final part in parts)
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6,
                children: [
                  DecoratedBox(
                    decoration: ShapeDecoration(
                      color: part.color,
                      shape: AppShape.circle,
                    ),
                    child: const SizedBox.square(dimension: 8),
                  ),
                  Text(part.label, style: DashboardText.label(context)),
                  Text(
                    part.unavailable
                        ? appLocalizations.unknown
                        : '${part.bytes.traffic.value} ${part.bytes.traffic.unit}',
                    style: AppTextStyle.footnote
                        .of(context, emphasized: true)
                        .toTabular,
                  ),
                ],
              ),
          ],
        ),
      ],
    );
  }
}

class MemoryDetailSheet extends ConsumerStatefulWidget {
  const MemoryDetailSheet({
    super.key,
    required this.initial,
    @visibleForTesting this.memoryReader,
  });

  final MemorySnapshot initial;
  final MemoryReader? memoryReader;

  @override
  ConsumerState<MemoryDetailSheet> createState() => _MemoryDetailSheetState();
}

class _MemoryDetailSheetState extends ConsumerState<MemoryDetailSheet>
    with WidgetsBindingObserver, ActivePollingMixin<MemoryDetailSheet> {
  static const _minReleaseFeedback = Duration(milliseconds: 500);

  late MemorySnapshot _snapshot = widget.initial;
  bool _isReleasing = false;

  @override
  Duration get pollInterval => const Duration(seconds: 2);

  @override
  Future<void> poll(PollGuard isCurrent) async {
    final memory = await _readMemory(
      ref,
      widget.memoryReader,
      view: CoreStatsView.detail,
    );
    if (memory == null || !isCurrent()) {
      return;
    }
    setState(() => _snapshot = memory);
  }

  /// Resolves to the bytes freed.
  Future<int> _release() async {
    final before = _snapshot.total;
    await ref.read(coreHandlerProvider).api.releaseMemory();
    if (!mounted) {
      return 0;
    }
    final memory = await _readMemory(
      ref,
      widget.memoryReader,
      view: CoreStatsView.detail,
    );
    if (memory == null || !mounted) {
      return 0;
    }
    setState(() => _snapshot = memory);
    return max(0, before - memory.total);
  }

  Future<void> _handleRelease() async {
    if (_isReleasing) {
      return;
    }
    setState(() => _isReleasing = true);
    final appLocalizations = context.appLocalizations;
    String message;
    var level = BannerLevel.success;
    try {
      final (freed, _) = await (
        _release(),
        Future<void>.delayed(_minReleaseFeedback),
      ).wait;
      message = freed > 0
          ? appLocalizations.memoryReleasedSize(freed.traffic.show)
          : appLocalizations.memoryReleased;
    } catch (error) {
      commonPrint.log(
        'releaseMemory error: $error',
        logLevel: coreFailureLogLevel(error),
      );
      message = appLocalizations.releaseMemoryFailed;
      level = BannerLevel.error;
    }
    if (!mounted) {
      return;
    }
    setState(() => _isReleasing = false);
    dialogs.showBanner(message, level: level);
  }

  List<Widget> _appItems(
    AppLocalizations appLocalizations,
    MemorySnapshot snapshot,
  ) {
    return [
      _MemoryRow(
        label: appLocalizations.memoryAppResident,
        bytes: snapshot.app,
        total: snapshot.app,
      ),
    ];
  }

  List<Widget> _coreItems(
    AppLocalizations appLocalizations,
    MemorySnapshot snapshot,
  ) {
    final core = snapshot.core;
    if (core == null) {
      return [
        ListItem(
          title: Text(
            snapshot.coreUnavailable
                ? appLocalizations.unknown
                : appLocalizations.memoryCoreNotRunning,
          ),
        ),
      ];
    }
    final total = snapshot.coreTotal;
    final reported = [
      (appLocalizations.memoryCoreHeapInuse, core.heapInuse),
      (appLocalizations.memoryCoreHeapIdle, core.heapIdle),
      (appLocalizations.memoryCoreStack, core.stackInuse),
      (appLocalizations.memoryCoreRuntime, core.runtimeOther),
      (
        core.runtimeTotal > 0
            ? appLocalizations.other
            : appLocalizations.memoryAppResident,
        snapshot.coreOther,
      ),
    ];
    return [
      for (final (label, bytes) in reported)
        if (bytes > 0) _MemoryRow(label: label, bytes: bytes, total: total),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final coreItems = _coreItems(appLocalizations, _snapshot);
    final detailStats = _snapshot.coreStats;
    final isZh = Localizations.localeOf(context).languageCode == 'zh';
    return Scaffold(
      title: appLocalizations.memoryInfo,
      actions: [
        AppBarActionButton(
          data: IconButtonData(
            glyph: AppGlyphs.broom,
            tooltip: appLocalizations.releaseMemory,
            isLoading: _isReleasing,
            onPressed: _handleRelease,
          ),
        ),
      ],
      body: ListView(
        padding: context.listInsets.page().copyWith(
          top: context.contentTopPadding,
          bottom: 20 + context.bottomInset,
        ),
        children: [
          _MemoryOverview(snapshot: _snapshot),
          _MemorySection(
            title: _snapshot.coreInProcess
                ? appLocalizations.memoryAppShared
                : appLocalizations.app,
            bytes: _snapshot.app,
            items: _appItems(appLocalizations, _snapshot),
          ),
          if (coreItems.isNotEmpty)
            _MemorySection(
              title: appLocalizations.core,
              bytes: _snapshot.coreTotal,
              unavailable: _snapshot.coreUnavailable,
              contentKey: ValueKey(_snapshot.core != null),
              items: coreItems,
            ),
          if (detailStats != null && detailStats.hasDetail)
            ..._buildDetailSections(detailStats, isZh: isZh),
        ],
      ),
    );
  }

  List<Widget> _buildDetailSections(CoreStats stats, {required bool isZh}) {
    final sections = <Widget>[];
    String budgetBytes(CoreBudget b) =>
        '${b.used.traffic.show} / ${b.limit.traffic.show}';
    String budgetCount(CoreBudget b) => '${b.used} / ${b.limit}';

    final process = stats.process;
    if (process != null) {
      final rows = <Widget>[
        if (process.physicalFootprintBytes != null)
          _DetailRow(
            label: isZh
                ? (system.isIOS ? '物理占用 (Jetsam 50 MB 上限)' : '物理占用')
                : (system.isIOS
                      ? 'Physical footprint (50 MB cap)'
                      : 'Physical footprint'),
            value: process.physicalFootprintBytes!.traffic.show,
          ),
        if (process.nativeHeapInUseBytes != null)
          _DetailRow(
            label: isZh ? '原生堆已用' : 'Native heap in use',
            value: process.nativeHeapInUseBytes!.traffic.show,
          ),
        if (process.nativeHeapReservedBytes != null)
          _DetailRow(
            label: isZh ? '原生堆保留' : 'Native heap reserved',
            value: process.nativeHeapReservedBytes!.traffic.show,
          ),
        if (process.rssAnonBytes != null)
          _DetailRow(
            label: isZh ? '匿名 RSS' : 'Anonymous RSS',
            value: process.rssAnonBytes!.traffic.show,
          ),
        if (process.rssFileBytes != null)
          _DetailRow(
            label: isZh ? '文件映射 RSS' : 'File RSS',
            value: process.rssFileBytes!.traffic.show,
          ),
        if (process.privateCommitBytes != null)
          _DetailRow(
            label: isZh ? '私有提交' : 'Private commit',
            value: process.privateCommitBytes!.traffic.show,
          ),
      ];
      if (rows.isNotEmpty) {
        sections.add(
          _DetailSection(
            title: isZh ? '核心进程内存' : 'Core process memory',
            items: rows,
          ),
        );
      }
    }

    final componentRows = <Widget>[];
    final rules = stats.rules;
    if (rules != null) {
      componentRows.add(
        _DetailRow(
          label: isZh
              ? '主规则表${rules.mainCount != null ? ' (${rules.mainCount})' : ''}'
              : 'Rules table${rules.mainCount != null ? ' (${rules.mainCount})' : ''}',
          value: rules.mainTableBytes.traffic.show,
        ),
      );
      if (rules.providerEstimatedBytes != null) {
        componentRows.add(
          _DetailRow(
            label: isZh
                ? '规则集${rules.providerCount != null ? ' (${rules.providerCount})' : ''}'
                : 'Rule providers${rules.providerCount != null ? ' (${rules.providerCount})' : ''}',
            value: rules.providerEstimatedBytes!.traffic.show,
          ),
        );
      }
      if (rules.programEstimatedBytes != null) {
        componentRows.add(
          _DetailRow(
            label: isZh ? '规则程序估算' : 'Rule program',
            value: rules.programEstimatedBytes!.traffic.show,
          ),
        );
      }
    }
    final geo = stats.geo;
    if (geo != null) {
      if (geo.ipSourceBytes != null) {
        componentRows.add(
          _DetailRow(
            label: 'GeoIP',
            value: geo.ipSourceBytes!.traffic.show,
          ),
        );
      }
      if (geo.asnSourceBytes != null) {
        componentRows.add(
          _DetailRow(
            label: 'GeoASN',
            value: geo.asnSourceBytes!.traffic.show,
          ),
        );
      }
      if (geo.siteEstimatedBytes != null) {
        componentRows.add(
          _DetailRow(
            label:
                'GeoSite${geo.siteCount != null ? ' (${geo.siteCount})' : ''}',
            value: geo.siteEstimatedBytes!.traffic.show,
          ),
        );
      }
    }
    final mitm = stats.mitm;
    if (mitm != null) {
      if (mitm.bodyBytes != null) {
        componentRows.add(
          _DetailRow(
            label: isZh ? 'MITM 正文池' : 'MITM body pool',
            value: budgetBytes(mitm.bodyBytes!),
          ),
        );
      }
      if (mitm.captureBytes != null) {
        componentRows.add(
          _DetailRow(
            label: isZh ? 'MITM 抓包池' : 'MITM capture pool',
            value: budgetBytes(mitm.captureBytes!),
          ),
        );
      }
      if (mitm.cachedLeafDerBytes != null) {
        componentRows.add(
          _DetailRow(
            label: isZh
                ? 'MITM 证书缓存${mitm.cachedLeafCount != null ? ' (${mitm.cachedLeafCount})' : ''}'
                : 'MITM cert cache${mitm.cachedLeafCount != null ? ' (${mitm.cachedLeafCount})' : ''}',
            value: mitm.cachedLeafDerBytes!.traffic.show,
          ),
        );
      }
    }
    final scripts = stats.scripts;
    if (scripts != null) {
      if (scripts.quickJsBytes != null) {
        componentRows.add(
          _DetailRow(
            label: isZh ? 'QuickJS 内存' : 'QuickJS memory',
            value: budgetBytes(scripts.quickJsBytes!),
          ),
        );
      }
      if (scripts.quickJsSlots != null) {
        componentRows.add(
          _DetailRow(
            label: isZh ? 'QuickJS 槽位' : 'QuickJS slots',
            value: budgetCount(scripts.quickJsSlots!),
          ),
        );
      }
      if (scripts.jqTreeBytes != null) {
        componentRows.add(
          _DetailRow(
            label: isZh ? 'jq 解析树' : 'jq tree',
            value: budgetBytes(scripts.jqTreeBytes!),
          ),
        );
      }
    }
    final dns = stats.dns;
    if (dns != null) {
      if (dns.cacheStorageEstimatedBytes != null) {
        componentRows.add(
          _DetailRow(
            label: isZh
                ? 'DNS 缓存${dns.cacheEntries != null ? ' (${dns.cacheEntries})' : ''}'
                : 'DNS cache${dns.cacheEntries != null ? ' (${dns.cacheEntries})' : ''}',
            value: dns.cacheStorageEstimatedBytes!.traffic.show,
          ),
        );
      }
      if (dns.fakeIpStorageEstimatedBytes != null) {
        componentRows.add(
          _DetailRow(
            label: isZh ? 'Fake-IP 映射' : 'Fake-IP table',
            value: dns.fakeIpStorageEstimatedBytes!.traffic.show,
          ),
        );
      }
    }
    final conns = stats.connections;
    if (conns != null) {
      if (conns.recordEstimatedBytes != null) {
        componentRows.add(
          _DetailRow(
            label: isZh ? '连接记录估算' : 'Connection records',
            value: conns.recordEstimatedBytes!.traffic.show,
          ),
        );
      }
      if (conns.udpStateEstimatedBytes != null) {
        componentRows.add(
          _DetailRow(
            label: isZh ? 'UDP NAT 状态' : 'UDP NAT state',
            value: conns.udpStateEstimatedBytes!.traffic.show,
          ),
        );
      }
    }
    if (stats.sharedIdleBytes != null) {
      componentRows.add(
        _DetailRow(
          label: isZh ? '共享空闲缓冲' : 'Shared idle buffers',
          value: stats.sharedIdleBytes!.traffic.show,
        ),
      );
    }
    if (stats.tailscale != null) {
      componentRows.add(
        _DetailRow(
          label: 'Tailscale (Go)',
          value: stats.tailscale!.goBytes.traffic.show,
        ),
      );
    }
    if (componentRows.isNotEmpty) {
      sections.add(
        _DetailSection(
          title: isZh ? '核心组件内存' : 'Core components',
          items: componentRows,
        ),
      );
    }

    final runtimeRows = <Widget>[];
    if (conns != null) {
      runtimeRows.add(
        _DetailRow(
          label: isZh ? '连接 / UDP 流 / NAT' : 'Open / UDP / NAT',
          value: '${conns.open} / ${conns.udpFlows} / ${conns.natSlots}',
        ),
      );
    }
    final runtime = stats.runtime;
    if (runtime != null) {
      runtimeRows.add(
        _DetailRow(
          label: isZh ? '工作线程 / 活跃任务' : 'Workers / Tasks',
          value: '${runtime.workers} / ${runtime.aliveTasks}',
        ),
      );
    }
    final tun = stats.tun;
    if (tun != null) {
      runtimeRows.add(
        _DetailRow(
          label: isZh ? 'TUN TCP 活跃 / 接受 / 拒绝' : 'TUN TCP active / ok / ref',
          value: '${tun.tcpActive} / ${tun.tcpAccepted} / ${tun.tcpRefused}',
        ),
      );
      runtimeRows.add(
        _DetailRow(
          label: isZh ? 'TUN 收包 / 丢包 / DNS 劫持' : 'TUN rx / drop / dns',
          value: '${tun.rxPackets} / ${tun.rxDropped} / ${tun.dnsHijacked}',
        ),
      );
    }
    if (runtimeRows.isNotEmpty) {
      sections.add(
        _DetailSection(
          title: isZh ? '运行时与 TUN 状态' : 'Runtime & TUN',
          items: runtimeRows,
        ),
      );
    }
    return sections;
  }
}

class _MemorySection extends StatelessWidget {
  const _MemorySection({
    required this.title,
    required this.bytes,
    required this.items,
    this.contentKey,
    this.unavailable = false,
  });

  final String title;
  final int bytes;
  final List<Widget> items;
  final bool unavailable;

  /// A change cross-fades the rows instead of swapping them in place.
  final Key? contentKey;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        ListHeader(
          title: title,
          trailing: Text(
            unavailable ? context.appLocalizations.unknown : bytes.traffic.show,
            style: AppTextStyle.footnote
                .of(context)
                .copyWith(color: context.colorScheme.onSurfaceVariant),
          ),
        ),
        AnimatedSize(
          alignment: Alignment.topCenter,
          duration: context.motionDuration(commonDuration),
          curve: Easing.standard,
          child: FadeThroughBox(
            alignment: Alignment.topCenter,
            child: KeyedSubtree(key: contentKey, child: generateGroup(items)),
          ),
        ),
      ],
    );
  }
}

class _MemoryOverview extends StatelessWidget {
  const _MemoryOverview({required this.snapshot});

  final MemorySnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final colorScheme = context.colorScheme;
    final total = snapshot.total.traffic;
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: context.listInsets.leading,
      ).copyWith(top: infoSectionContentGap),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            appLocalizations.total,
            style: AppTextStyle.headline
                .of(context)
                .copyWith(color: colorScheme.onSurfaceVariant),
          ),
          const SizedBox(height: 4),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                total.value,
                style: AppTextStyle.title1
                    .of(context, emphasized: true)
                    .copyWith(color: colorScheme.onSurface),
              ),
              const SizedBox(width: 6),
              Text(
                total.unit,
                style: AppTextStyle.headline
                    .of(context)
                    .copyWith(color: colorScheme.onSurfaceVariant),
              ),
            ],
          ),
          const SizedBox(height: 16),
          ProportionBar(
            segments: [
              (value: snapshot.app, color: colorScheme.primary),
              (
                value: snapshot.coreTotal,
                color: DashboardColors.of(context).series2,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            snapshot.coreInProcess && snapshot.coreTotal > 0
                ? appLocalizations.memoryEstimateSharedDesc
                : appLocalizations.memoryEstimateDesc,
            style: AppTextStyle.footnote
                .of(context)
                .copyWith(color: colorScheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

class _MemoryRow extends StatelessWidget {
  const _MemoryRow({
    required this.label,
    required this.bytes,
    required this.total,
  });

  final String label;
  final int bytes;
  final int total;

  @override
  Widget build(BuildContext context) {
    final percent = total == 0 ? 0 : bytes * 100 / total;
    return ListItem(
      title: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        spacing: 20,
        children: [
          Flexible(child: Text(label)),
          Text(
            '${percent.fixed(decimals: 1)}%',
            style: AppTextStyle.subheadline
                .of(context)
                .copyWith(color: context.colorScheme.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

class _DetailSection extends StatelessWidget {
  const _DetailSection({required this.title, required this.items});

  final String title;
  final List<Widget> items;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        ListHeader(title: title),
        generateGroup(items),
      ],
    );
  }
}

class _DetailRow extends StatelessWidget {
  const _DetailRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return ListItem(
      title: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        spacing: 16,
        children: [
          Flexible(child: Text(label)),
          Text(
            value,
            style: AppTextStyle.subheadline
                .of(context)
                .copyWith(color: context.colorScheme.onSurfaceVariant)
                .toTabular,
          ),
        ],
      ),
    );
  }
}
