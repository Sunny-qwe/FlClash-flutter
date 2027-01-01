import 'package:fl_clash/core/api/dto.dart';
import 'package:fl_clash/core/api/lookup_dto.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/views/lookup/lookup_run.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../../helpers/core_mocks.dart';

DnsQueryResultDto _result(int rcode, List<DnsRecordDto> answers) =>
    DnsQueryResultDto(
      rcode: rcode,
      truncated: false,
      answers: answers,
      authorities: const [],
      additionals: const [],
    );

DnsRecordDto _record(int rtype, String data) =>
    DnsRecordDto(name: 'example.com', rtype: rtype, ttl: 60, data: data);

void main() {
  test('a rule match reads its rule, chains and unknown rules', () {
    final match = RuleMatch.fromJson({
      'mode': 'rule',
      'rule': 'DOMAIN-SUFFIX',
      'payload': 'example.com',
      'index': 3,
      'chains': ['node', 'group'],
      'ip': '192.0.2.1',
      'unknown': [
        {
          'rule': 'PROCESS-NAME',
          'payload': 'app',
          'index': 0,
          'needs': ['process', 'bogus'],
        },
        {'rule': 'MATCH', 'needs': <String>[]},
      ],
    });

    expect(match.mode, Mode.rule);
    expect(match.rule?.text, 'DOMAIN-SUFFIX,example.com');
    expect(match.rule?.index, 3);
    expect(match.chains, ['node', 'group']);
    expect(match.ip, '192.0.2.1');
    expect(match.unknown.first.needs, [RuleNeed.process]);
    expect(match.unknown.last.text, 'MATCH');
  });

  test('a minimal rule match has no rule', () {
    final match = RuleMatch.fromJson({
      'mode': 'global',
      'rule': '',
      'chains': ['node'],
    });

    expect(match.mode, Mode.global);
    expect(match.rule, isNull);
    expect(match.unknown, isEmpty);
  });

  test('addresses come from both families, without repeats or CNAMEs',
      () async {
    final api = MockCoreApi();
    when(() => api.queryDns('example.com', qtype: 'A')).thenAnswer(
      (_) async =>
          _result(0, [_record(5, 'alias.example'), _record(1, '192.0.2.1')]),
    );
    when(() => api.queryDns('example.com', qtype: 'AAAA')).thenAnswer(
      (_) async =>
          _result(0, [_record(28, '2001:db8::1'), _record(1, '192.0.2.1')]),
    );

    expect(await resolveLookupAddresses(api, 'example.com'), [
      '192.0.2.1',
      '2001:db8::1',
    ]);
  });

  test('one family answering is enough', () async {
    final api = MockCoreApi();
    when(
      () => api.queryDns('example.com', qtype: 'A'),
    ).thenAnswer((_) async => _result(3, const []));
    when(() => api.queryDns('example.com', qtype: 'AAAA')).thenAnswer(
      (_) async => _result(0, [_record(28, '2001:db8::1')]),
    );

    expect(await resolveLookupAddresses(api, 'example.com'), ['2001:db8::1']);
  });

  test('neither family answering reports the rcode', () async {
    final api = MockCoreApi();
    when(
      () => api.queryDns(any(), qtype: any(named: 'qtype')),
    ).thenAnswer((_) async => _result(3, const []));

    await expectLater(
      resolveLookupAddresses(api, 'example.com'),
      throwsA(
        isA<DnsCodeException>().having(
          (error) => error.name,
          'name',
          'NXDOMAIN',
        ),
      ),
    );
  });
}
