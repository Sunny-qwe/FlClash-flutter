import 'package:fl_clash/common/lookup_target.dart';
import 'package:fl_clash/core/core.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class LookupRun {
  LookupRun(this.text, this.target);

  /// What was typed for it.
  final String text;
  final LookupTarget target;

  /// Whether it has taken long enough to show what is still missing.
  bool slow = false;
  AsyncValue<RuleMatch> route = const AsyncLoading();
  AsyncValue<List<String>> addresses = const AsyncLoading();

  void start(CoreApi api, void Function(void Function() change) answer) {
    AsyncValue.guard(
      () => api.matchRule(target.host, port: target.port),
    ).then((value) => answer(() => route = value));
    if (!target.isAddress) {
      AsyncValue.guard(
        () => resolveLookupAddresses(api, target.host),
      ).then((value) => answer(() => addresses = value));
    }
  }
}

class DnsCodeException implements Exception {
  const DnsCodeException(this.rcode);

  final int rcode;

  String get name => switch (rcode) {
    1 => 'FORMERR',
    2 => 'SERVFAIL',
    3 => 'NXDOMAIN',
    4 => 'NOTIMP',
    5 => 'REFUSED',
    _ => 'RCODE$rcode',
  };

  @override
  String toString() => name;
}

/// A failure counts only once neither family has an address.
Future<List<String>> resolveLookupAddresses(CoreApi api, String name) async {
  final answers = await Future.wait([
    for (final type in const ['A', 'AAAA'])
      AsyncValue.guard(() => api.queryDns(name, qtype: type)),
  ]);
  final addresses = <String>[];
  for (final answer in answers) {
    for (final record in answer.value?.answers ?? const <DnsRecordDto>[]) {
      if ((record.rtype == 1 || record.rtype == 28) &&
          record.data.isNotEmpty &&
          !addresses.contains(record.data)) {
        addresses.add(record.data);
      }
    }
  }
  if (addresses.isEmpty) {
    for (final answer in answers) {
      switch (answer) {
        case AsyncError(:final error, :final stackTrace):
          Error.throwWithStackTrace(error, stackTrace);
        case AsyncData(value: DnsQueryResultDto(rcode: final rcode))
            when rcode != 0:
          throw DnsCodeException(rcode);
        default:
      }
    }
  }
  return addresses;
}
