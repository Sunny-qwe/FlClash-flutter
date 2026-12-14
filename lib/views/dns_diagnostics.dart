import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class DnsDiagnosticsView extends ConsumerStatefulWidget {
  const DnsDiagnosticsView({super.key});

  @override
  ConsumerState<DnsDiagnosticsView> createState() => _DnsDiagnosticsViewState();
}

class _DnsDiagnosticsViewState extends ConsumerState<DnsDiagnosticsView> {
  static const _qtypes = ['A', 'AAAA', 'CNAME', 'HTTPS', 'TXT', 'MX'];

  String _domain = 'www.google.com';
  String _qtype = 'A';
  bool _querying = false;
  bool _busyCache = false;
  DnsQueryResultDto? _result;
  String? _error;

  String _rcodeLabel(int rcode) => switch (rcode) {
    0 => 'NOERROR (0)',
    1 => 'FORMERR (1)',
    2 => 'SERVFAIL (2)',
    3 => 'NXDOMAIN (3)',
    4 => 'NOTIMP (4)',
    5 => 'REFUSED (5)',
    _ => 'RCODE $rcode',
  };

  Future<void> _runQuery() async {
    final name = _domain.trim();
    if (name.isEmpty || _querying) return;
    setState(() {
      _querying = true;
      _error = null;
    });
    try {
      final result = await ref
          .read(coreHandlerProvider)
          .api
          .queryDns(name, qtype: _qtype);
      if (!mounted) return;
      setState(() => _result = result);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _result = null;
        _error = compactError(error);
      });
    } finally {
      if (mounted) {
        setState(() => _querying = false);
      }
    }
  }

  Future<void> _clearDnsCache(bool isZh) async {
    if (_busyCache) return;
    setState(() => _busyCache = true);
    try {
      await ref.read(coreHandlerProvider).api.clearDnsCache();
      if (!mounted) return;
      dialogs.showBanner(
        isZh ? 'DNS 缓存已清除' : 'DNS cache cleared',
        level: BannerLevel.success,
      );
    } catch (error) {
      if (!mounted) return;
      dialogs.showBanner(
        isZh
            ? '清除 DNS 缓存失败: ${compactError(error)}'
            : 'Clear DNS cache failed: ${compactError(error)}',
        level: BannerLevel.error,
      );
    } finally {
      if (mounted) setState(() => _busyCache = false);
    }
  }

  Future<void> _flushFakeIp(bool isZh) async {
    if (_busyCache) return;
    setState(() => _busyCache = true);
    try {
      await ref.read(coreHandlerProvider).api.flushFakeIp();
      if (!mounted) return;
      dialogs.showBanner(
        isZh ? 'Fake-IP 缓存已清除' : 'Fake-IP cache flushed',
        level: BannerLevel.success,
      );
    } catch (error) {
      if (!mounted) return;
      dialogs.showBanner(
        isZh
            ? '清除 Fake-IP 缓存失败: ${compactError(error)}'
            : 'Flush Fake-IP failed: ${compactError(error)}',
        level: BannerLevel.error,
      );
    } finally {
      if (mounted) setState(() => _busyCache = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isZh = Localizations.localeOf(context).languageCode == 'zh';
    final result = _result;
    return Scaffold(
      title: isZh ? 'DNS 诊断' : 'DNS Diagnostics',
      body: ListView(
        padding: context.listInsets.page().copyWith(
          top: context.sectionsTopPadding,
          bottom: 20 + context.bottomInset,
        ),
        children: [
          generateSection(
            title: isZh ? '域名查询' : 'DNS Query',
            items: [
              ListItem.input(
                title: Text(isZh ? '域名' : 'Domain'),
                subtitle: Text(_domain),
                dialogTitle: isZh ? '输入要查询的域名' : 'Enter domain',
                value: _domain,
                resetValue: 'www.google.com',
                maxLength: 253,
                validator: (value) {
                  final text = value?.trim() ?? '';
                  if (text.isEmpty) {
                    return isZh ? '域名不能为空' : 'Domain cannot be empty';
                  }
                  return null;
                },
                onChanged: (value) {
                  if (value == null) return;
                  setState(() => _domain = value.trim());
                },
              ),
              ListItem<String>.options(
                title: Text(isZh ? '记录类型' : 'Record type'),
                subtitle: Text(_qtype),
                options: _qtypes,
                value: _qtype,
                textBuilder: (v) => v,
                onChanged: (v) {
                  if (v == null) return;
                  setState(() => _qtype = v);
                },
              ),
              ListItem(
                leading: const GlyphIcon(AppGlyphs.search),
                title: Text(
                  _querying
                      ? (isZh ? '查询中…' : 'Querying…')
                      : (isZh ? '立即查询' : 'Run query'),
                ),
                onTap: _querying ? null : () => unawaited(_runQuery()),
              ),
            ],
          ),
          if (_error != null)
            generateSection(
              title: isZh ? '查询错误' : 'Error',
              items: [ListItem(title: Text(_error!))],
            ),
          if (result != null)
            generateSection(
              title: isZh
                  ? '查询结果 · ${_rcodeLabel(result.rcode)}'
                  : 'Result · ${_rcodeLabel(result.rcode)}',
              items: [
                if (result.answers.isEmpty)
                  ListItem(
                    title: Text(isZh ? '无应答记录' : 'No answer records'),
                  )
                else
                  for (final record in result.answers)
                    ListItem(
                      title: Text(record.data),
                      subtitle: Text(
                        '${record.name} · TTL ${record.ttl}s',
                      ),
                    ),
                for (final record in result.authorities)
                  ListItem(
                    title: Text(record.data),
                    subtitle: Text(
                      'AUTH · ${record.name} · TTL ${record.ttl}s',
                    ),
                  ),
              ],
            ),
          generateSection(
            title: isZh ? '缓存维护' : 'Cache',
            items: [
              ListItem(
                leading: const GlyphIcon(AppGlyphs.broom),
                title: Text(isZh ? '清除 DNS 缓存' : 'Clear DNS cache'),
                onTap: _busyCache ? null : () => unawaited(_clearDnsCache(isZh)),
              ),
              ListItem(
                leading: const GlyphIcon(AppGlyphs.bolt),
                title: Text(isZh ? '清除 Fake-IP 缓存' : 'Flush Fake-IP cache'),
                subtitle: Text(
                  isZh
                      ? '解决切网或换配置后部分 App 卡在旧 Fake-IP 的问题'
                      : 'Fix apps stuck on stale Fake-IP mappings',
                ),
                onTap: _busyCache ? null : () => unawaited(_flushFakeIp(isZh)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
