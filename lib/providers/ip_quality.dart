import 'dart:async';

import 'package:dio/dio.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/ip_quality.dart';
import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'generated/ip_quality.g.dart';

Duration? _noRetry(int retryCount, Object error) => null;

@Riverpod(keepAlive: true)
Duration ipQualityFailureCooldown(Ref ref) => const Duration(minutes: 5);

@Riverpod(keepAlive: true)
Duration ipQualityMaxAge(Ref ref) => const Duration(days: 3);

/// Invalidating skips the stored record and asks the sources again.
@Riverpod(retry: _noRetry)
Future<IpQuality> ipQuality(Ref ref, String ip) async {
  final maxAge = ref.read(ipQualityMaxAgeProvider);
  if (!ref.isRefresh) {
    final record = await _orNull(
      'read',
      database.ipQualitiesDao.fresh(ip, maxAge),
    );
    if (record != null) {
      _expireAt(ref, record.checkedAt.add(maxAge));
      return record.quality;
    }
  }
  final cancelToken = CancelToken();
  ref.onDispose(cancelToken.cancel);
  try {
    final quality = await _lookupWithFallback(ip, cancelToken);
    final checkedAt = DateTime.now();
    await _orNull(
      'write',
      database.ipQualitiesDao.put(quality, checkedAt, maxAge),
    );
    _expireAt(ref, checkedAt.add(maxAge));
    return quality;
  } on IpQualityLookupException catch (error) {
    if (!ref.mounted) {
      rethrow;
    }
    commonPrint.log(
      'ip quality lookup failed for $ip: ${_describeFailures(error)}',
      logLevel: LogLevel.warning,
    );
    final link = ref.keepAlive();
    final timer = Timer(ref.read(ipQualityFailureCooldownProvider), link.close);
    ref.onDispose(timer.cancel);
    rethrow;
  }
}

/// The mixed proxy is the path subscriptions, rule files, modules and
/// scripts already use; the plain Dio's IPv4-only sockets fail on this
/// phone for every source (Safari through the same VPN reaches the same
/// services, and the core-side probe works). The direct Dio stays as a
/// fallback so a proxy outage alone cannot hide the type.
Future<IpQuality> _lookupWithFallback(
  String ip,
  CancelToken cancelToken,
) async {
  try {
    return await lookupIpQuality(
      request.clashDio,
      ip,
      cancelToken: cancelToken,
    );
  } on IpQualityLookupException catch (error) {
    commonPrint.log(
      'ip quality lookup via mixed proxy failed for $ip: '
      '${_describeFailures(error)}',
      logLevel: LogLevel.warning,
    );
    return lookupIpQuality(request.dioV4, ip, cancelToken: cancelToken);
  }
}

String _describeFailures(IpQualityLookupException error) {
  final details = error.details;
  return error.failures.indexed.map((entry) {
    final index = entry.$1;
    final failure = entry.$2;
    final detail = index < details.length ? details[index] : null;
    final base = '${failure.source.label} ${failure.status.name}';
    return detail == null ? base : '$base (${compactError(detail)})';
  }).join(', ');
}

Future<T?> _orNull<T>(String action, Future<T> future) async {
  try {
    return await future;
  } catch (error) {
    commonPrint.log(
      'ip quality $action failed: ${compactError(error)}',
      logLevel: LogLevel.warning,
    );
    return null;
  }
}

void _expireAt(Ref ref, DateTime expiry) {
  if (!ref.mounted) {
    return;
  }
  ref.keepAlive();
  final timer = Timer(expiry.difference(DateTime.now()), ref.invalidateSelf);
  ref.onDispose(timer.cancel);
}
