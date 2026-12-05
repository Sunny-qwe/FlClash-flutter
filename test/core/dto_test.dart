import 'package:fl_clash/core/core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DnsEntry.fromJson', () {
    // v0.1.17: the Core can send null for these fields on a failed
    // or cached lookup; the hard casts dropped the whole dns.watch
    // event ("type 'Null' is not a subtype of type 'String'") and
    // the DNS page stayed blank. Nulls must degrade to defaults,
    // never throw.
    test('tolerates a null domain, type and initiator', () {
      final entry = DnsEntry.fromJson({
        'domain': null,
        'type': null,
        'initiator': null,
        'delay': 12,
        'time': 34,
      });

      expect(entry.domain, '');
      expect(entry.type, '');
      expect(entry.initiator, '');
      expect(entry.delay, 12);
      expect(entry.time, 34);
    });

    test('tolerates missing string and int fields alike', () {
      final entry = DnsEntry.fromJson({});

      expect(entry.domain, '');
      expect(entry.type, '');
      expect(entry.initiator, '');
      expect(entry.upstream, '');
      expect(entry.cached, isFalse);
      expect(entry.answers, isEmpty);
      expect(entry.rcode, '');
      expect(entry.error, '');
      expect(entry.delay, 0);
      expect(entry.time, 0);
    });

    test('filters null answers instead of failing the event', () {
      final entry = DnsEntry.fromJson({
        'domain': 'example.com',
        'type': 'A',
        'initiator': 'test',
        'answers': ['93.184.216.34', null, '93.184.216.35'],
        'delay': 3,
        'time': 4,
      });

      expect(entry.answers, ['93.184.216.34', '93.184.216.35']);
    });

    test('a complete event parses exactly as before', () {
      final entry = DnsEntry.fromJson({
        'id': 7,
        'domain': 'example.com',
        'type': 'A',
        'initiator': 'app',
        'upstream': 'https://dns.example/dns-query',
        'cached': true,
        'answers': ['93.184.216.34'],
        'rcode': 'NOERROR',
        'error': '',
        'delay': 21,
        'time': 1700000000,
      });

      expect(entry.id, 7);
      expect(entry.domain, 'example.com');
      expect(entry.type, 'A');
      expect(entry.initiator, 'app');
      expect(entry.upstream, 'https://dns.example/dns-query');
      expect(entry.cached, isTrue);
      expect(entry.answers, ['93.184.216.34']);
      expect(entry.rcode, 'NOERROR');
      expect(entry.delay, 21);
      expect(entry.time, 1700000000);
    });
  });
}
