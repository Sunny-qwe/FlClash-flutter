import 'package:fl_clash/common/mitm_trust.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/mitm.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../helpers/core_mocks.dart';

class _FakeTrustStore implements MitmTrustStore {
  _FakeTrustStore(this.trust);

  MitmTrust trust;

  @override
  Future<MitmTrustCheck> check(
    MitmCertificate ca,
    Future<String> Function() issueLeaf,
  ) async {
    return MitmTrustCheck(trust);
  }

  @override
  Future<MitmInstallOutcome> install(MitmCertificate ca) async =>
      MitmInstallOutcome.installed;

  @override
  Future<MitmRemoveOutcome> remove(MitmCertificate ca) async =>
      MitmRemoveOutcome.removed;
}

final _ca = MitmCertificate(
  pem: '-----BEGIN CERTIFICATE-----\n',
  fingerprint: 'AA:BB:CC:DD:EE:FF:00:11',
  subject: 'FlClash CA 0000AABB',
  notBefore: DateTime.utc(2026, 10, 20, 12),
  notAfter: DateTime.utc(2036, 10, 22, 12),
);

void main() {
  late ProviderContainer container;
  late CoreMocks mocks;
  late _FakeTrustStore store;

  setUp(() {
    mocks = coreMocks();
    store = _FakeTrustStore(MitmTrust.ready);
    container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(mocks.controller),
        mitmTrustStoreProvider.overrideWithValue(store),
      ],
    );
    addTearDown(container.dispose);
    container.listen(patchClashConfigProvider, (_, _) {});
  });

  void setStoredFingerprint(String? fingerprint) {
    container.read(patchClashConfigProvider.notifier).update(
      (state) => state.copyWith(
        mitm: state.mitm.copyWith(trustedFingerprint: fingerprint),
      ),
    );
  }

  String? storedFingerprint() =>
      container.read(patchClashConfigProvider).mitm.trustedFingerprint;

  test('a check that never sees a CA keeps the stored fingerprint', () async {
    // The Core reports no CA (the missing-CA-card case): the check has
    // nothing to say about the CA the device already trusts, so the
    // stored fingerprint must survive. Clearing it would set
    // `decrypt-tls` false on the next config build and stop all 443
    // decryption even though the hostname list is right.
    when(() => mocks.api.mitmCertificate()).thenAnswer((_) async => null);
    setStoredFingerprint('11:22:33:44:55:66:77:88');
    await container.read(mitmTrustStateProvider.future);
    expect(storedFingerprint(), '11:22:33:44:55:66:77:88');
  });

  test('a trusted CA records its fingerprint', () async {
    when(
      () => mocks.api.mitmCertificate(),
    ).thenAnswer((_) async => _ca.toJson());
    store.trust = MitmTrust.ready;
    await container.read(mitmTrustStateProvider.future);
    expect(storedFingerprint(), _ca.fingerprint);
  });

  test('a presented but untrusted CA clears the fingerprint', () async {
    when(
      () => mocks.api.mitmCertificate(),
    ).thenAnswer((_) async => _ca.toJson());
    store.trust = MitmTrust.untrusted;
    setStoredFingerprint('11:22:33:44:55:66:77:88');
    await container.read(mitmTrustStateProvider.future);
    expect(storedFingerprint(), isNull);
  });

  test('generating a CA clears the previous trusted fingerprint', () async {
    // The new CA is not device-trusted yet; keeping the old pin would
    // let a config built before the trust check re-runs pin the old
    // CA while the extension already signs with the new one.
    when(() => mocks.api.mitmCertificate()).thenAnswer((_) async => null);
    when(
      () => mocks.api.generateMitmCertificate(),
    ).thenAnswer((_) async => _ca.toJson());
    setStoredFingerprint('11:22:33:44:55:66:77:88');
    await container.read(mitmCaProvider.future);
    await container.read(mitmCaProvider.notifier).generate();
    expect(storedFingerprint(), isNull);
    expect(container.read(mitmCaProvider).value?.fingerprint, _ca.fingerprint);
  });

  group('mitmFingerprintPrefix', () {
    test('is the fingerprint prefix, never the subject suffix', () {
      expect(mitmFingerprintPrefix(_ca.fingerprint), 'AABBCCDD');
      expect(mitmFingerprintPrefix(null), 'none');
      expect(mitmFingerprintPrefix(''), 'none');
    });
  });

  group('mitmAuthSummary', () {
    test('a fingerprint means decrypt-tls is on', () {
      expect(
        mitmAuthSummary(
          const Mitm(
            enable: true,
            trustedFingerprint: 'AA:BB:CC:DD:EE:FF:00:11',
          ),
        ),
        'decrypt-tls=true, fp=AABBCCDD, mitm=on',
      );
    });

    test('no fingerprint means decrypt-tls is off', () {
      expect(
        mitmAuthSummary(const Mitm(enable: true)),
        'decrypt-tls=false, fp=none, mitm=on',
      );
    });

    test('decrypt-untrusted turns decrypt-tls on without a fingerprint', () {
      expect(
        mitmAuthSummary(const Mitm(decryptUntrusted: true)),
        'decrypt-tls=true, fp=none, mitm=off',
      );
    });
  });

  group('mitmOverlaySummary', () {
    test('reads the overlay section, exclusions and order included', () {
      expect(
        mitmOverlaySummary({
          'mitm': {
            'enable': true,
            'decrypt-tls': true,
            'ca-fingerprint': 'AA:BB:CC:DD:EE:FF:00:11',
            'hostname': [
              '-*.excluded.example',
              'api.example.test',
              '*.example.test',
            ],
          },
        }),
        'enable=true, decrypt-tls=true, h2=null, skip-verify=null, '
        'fp=AABBCCDD, hosts=3, '
        'excl=[-*.excluded.example], '
        'head=[-*.excluded.example,api.example.test,*.example.test]',
      );
    });

    test('a missing section or overlay is absent, not healthy', () {
      expect(mitmOverlaySummary(null), 'mitm=absent');
      expect(mitmOverlaySummary(const {}), 'mitm=absent');
    });

    test('decrypt-tls off with no fingerprint shows both', () {
      expect(
        mitmOverlaySummary({
          'mitm': {'enable': true, 'decrypt-tls': false, 'hostname': []},
        }),
        'enable=true, decrypt-tls=false, h2=null, skip-verify=null, '
        'fp=none, hosts=0, '
        'excl=[], head=[]',
      );
    });
  });
}
