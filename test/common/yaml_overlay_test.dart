import 'package:fl_clash/common/yaml.dart';
import 'package:test/test.dart';

void main() {
  group('mitmHostnamesOf', () {
    test('reads the hostname list out of a built config map', () {
      const config = {
        'mitm': {
          'enable': true,
          'hostname': ['bd-api.example.com', '-skip.example.com', '*.example.*'],
        },
      };
      expect(mitmHostnamesOf(config), [
        'bd-api.example.com',
        '-skip.example.com',
        '*.example.*',
      ]);
    });

    test('reads it out of a YAML-parsed map too', () {
      const built = '''
mitm:
  enable: true
  hostname:
    - bd-api.example.com
    - buy.example.com
''';
      final parsed = loadPlainYaml(built);
      expect(parsed, isA<Map>());
      expect(
        mitmHostnamesOf(parsed as Map),
        ['bd-api.example.com', 'buy.example.com'],
      );
    });

    test('an absent section or list reads as empty, not a crash', () {
      expect(mitmHostnamesOf({}), isEmpty);
      expect(mitmHostnamesOf({'mitm': null}), isEmpty);
      expect(mitmHostnamesOf({'mitm': {'hostname': 'not-a-list'}}), isEmpty);
      expect(
        mitmHostnamesOf({
          'mitm': {
            'hostname': ['a.example.com', 42, null],
          },
        }),
        ['a.example.com'],
      );
    });
  });

  group('overlayOfBuiltConfig', () {
    test('keeps a script-added rule-provider beside its RULE-SET rule', () {
      const built = '''
proxies:
  - name: "Node A"
    type: ss
    server: 1.2.3.4
    port: 8388
    cipher: aes-128-gcm
    password: secret
proxy-groups:
  - name: AdBlock
    type: select
    proxies:
      - Node A
      - DIRECT
rule-providers:
  category-ads:
    type: http
    format: mrs
    behavior: domain
    url: https://fastly.jsdelivr.net/gh/appshubcc/bett-rules@meta/geo/geosite/category-ads.mrs
    path: ./ruleset/category-ads.mrs
    interval: 86400
rules:
  - RULE-SET,category-ads,AdBlock
  - MATCH,DIRECT
''';
      final overlay = overlayOfBuiltConfig(built);
      final providers = overlay['rule-providers'] as Map<String, dynamic>;
      expect(providers['category-ads']['url'], contains('category-ads.mrs'));
      expect(providers['category-ads']['format'], 'mrs');
      expect(overlay['rules'], [
        'RULE-SET,category-ads,AdBlock',
        'MATCH,DIRECT',
      ]);
      // The profile file already carries these; the overlay keeps the rest.
      expect(overlay['proxy-groups'], isNotEmpty);
    });

    test('a build with no rule-providers yields an overlay without them',
        () {
      const built = '''
proxies:
  - name: "Node A"
    type: ss
    server: 1.2.3.4
    port: 8388
    cipher: aes-128-gcm
    password: secret
rules:
  - MATCH,DIRECT
''';
      final overlay = overlayOfBuiltConfig(built);
      expect(overlay.containsKey('rule-providers'), isFalse);
      expect(overlay['rules'], ['MATCH,DIRECT']);
    });

    test('unparseable input falls back to an empty overlay', () {
      expect(overlayOfBuiltConfig(''), isEmpty);
      expect(overlayOfBuiltConfig('not: [valid: yaml'), isEmpty);
      expect(overlayOfBuiltConfig('- just\n- a\n- list'), isEmpty);
    });
  });

  group('quoteUnquotedShortIds', () {
    test('keeps unquoted REALITY short-id scalars as strings', () {
      const yaml = '''
proxies:
  - name: a
    reality-opts:
      short-id: 01234567
  - name: b
    reality-opts:
      short-id: 00
  - {name: c, reality-opts: {public-key: k, short-id: 1e5}}
  - name: d
    reality-opts:
      short-id: null
''';
      final parsed = loadPlainYaml(yaml) as Map<String, Object?>;
      final proxies = parsed['proxies'] as List<Object?>;
      final a = (proxies[0] as Map)['reality-opts'] as Map;
      final b = (proxies[1] as Map)['reality-opts'] as Map;
      final c = (proxies[2] as Map)['reality-opts'] as Map;
      final d = (proxies[3] as Map)['reality-opts'] as Map;
      expect(a['short-id'], '01234567');
      expect(b['short-id'], '00');
      expect(c['short-id'], '1e5');
      expect(d['short-id'], isNull);
    });
  });
}
