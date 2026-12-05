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
    this.coreInProcess = false,
    this.coreUnavailable = false,
  });

  final int app;
  final int coreTotal;
  final CoreMemoryStats? core;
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
    bool coreUnavailable = false,
  }) {
    if (core == null) {
      return MemorySnapshot(
        app: rss,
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
        coreInProcess: true,
      );
    }
    return MemorySnapshot(app: rss, coreTotal: core.rss, core: core);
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

Future<MemorySnapshot?> _readMemory(WidgetRef ref, MemoryReader? reader) async {
  try {
    return reader != null ? await reader() : await _readSnapshot(ref);
  } catch (error) {
    commonPrint.log(
      'updateMemory error: $error',
      logLevel: coreFailureLogLevel(error),
    );
    return null;
  }
}

Future<MemorySnapshot> _readSnapshot(WidgetRef ref) async {
  final rss = ProcessInfo.currentRss;
  final coreConnected = ref.read(coreStatusProvider) == CoreStatus.connected;
  CoreMemoryStats? core;
  var coreInProcess = system.isAndroid;
  var coreUnavailable = false;
  if (coreConnected) {
    try {
      // Read the DTO before mapping: the iOS host identifies the actual
      // answering process. Equal RSS values do not imply a shared process.
      final stats = await ref.read(coreHandlerProvider).api.stats();
      coreInProcess = system.isAndroid ||
          stats.hostProcess == CoreStatsProcess.app;
      core = memoryOf(stats);
      if (stats.rss == 0 ||
          (system.isIOS && stats.hostProcess == CoreStatsProcess.unknown)) {
        coreUnavailable = true;
        core = null;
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
    final memory = await _readMemory(ref, widget.memoryReader);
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
    final memory = await _readMemory(ref, widget.memoryReader);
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
        ],
      ),
    );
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
