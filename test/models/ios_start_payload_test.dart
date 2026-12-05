import 'dart:convert';

import 'package:fl_clash/models/models.dart';
import 'package:test/test.dart';

void main() {
  const params = SetupParams(
    selectedMap: {'Proxy': 'Node A'},
    options: CoreOptions(testUrl: 'https://example.com'),
    host: {'mode': 'rule'},
  );
  const state = SharedState(
    setupParams: params,
    stopTip: 'stop',
    startTip: 'start',
    currentProfileName: 'subscription',
    stopText: 'stop',
    onlyStatisticsProxy: false,
  );
  const base = SetupBase(
    path: '/app/profiles/112.yaml',
    overlay: {
      'dns': {'enable': true},
    },
  );

  Map<String, dynamic> wire(Map<String, dynamic> payload) =>
      jsonDecode(jsonEncode(payload)) as Map<String, dynamic>;

  test('first start forwards applied profile path and overlay to Runner', () {
    // Exercise the real generated serializer, not an already-expanded map.
    // The old Map type guard skipped base injection for this exact input.
    expect(state.toJson()['setupParams'], isA<SetupParams>());
    final payload = wire(state.toIOSStartJson(base: base));
    final setup = payload['setupParams'] as Map<String, dynamic>;
    expect(setup['base'], {
      'path': base.path,
      'overlay': base.overlay,
    });
    expect(setup['selection'], {'Proxy': 'Node A'});
    expect(setup['options']['testUrl'], 'https://example.com');
    expect(setup['host'], {'mode': 'rule'});
    expect(payload['currentProfileName'], 'subscription');
  });

  test('fallback and custom built config paths use the same handoff', () {
    for (final path in ['/app/profiles/112.yaml', '/app/config.yaml']) {
      final payload = wire(state.toIOSStartJson(
        base: SetupBase(path: path, overlay: const {}),
      ));
      expect(payload['setupParams']['base'], {'path': path, 'overlay': {}});
    }
  });

  test('ordinary Core serialization continues to omit base', () {
    final withBase = state.copyWith(setupParams: params.copyWith(base: base));
    withBase.toIOSStartJson(base: base);
    final ordinary = wire(withBase.toJson());
    expect(ordinary['setupParams'].containsKey('base'), isFalse);
    expect(ordinary.containsKey('clearProfile'), isFalse);
  });

  test('lifecycle sync without applied base does not clear stored profile', () {
    final payload = wire(state.toIOSStartJson());
    expect(payload['setupParams'].containsKey('base'), isFalse);
    expect(payload.containsKey('clearProfile'), isFalse);
  });

  test('state without setupParams never gains a partial setup object', () {
    final payload = wire(state.needSyncSharedState.toIOSStartJson(base: base));
    expect(payload.containsKey('setupParams'), isFalse);
  });

  test('explicit profile removal cannot carry a stale applied base', () {
    final payload = wire(state.toIOSStartJson(base: base, clearProfile: true));
    expect(payload['clearProfile'], isTrue);
    expect(payload['setupParams'].containsKey('base'), isFalse);
  });
}
