import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/mitm_mobileconfig.dart';
import 'package:fl_clash/common/mitm_trust.dart';
import 'package:flutter_test/flutter_test.dart';

/// A fake CA DER: the builder only needs bytes, not a real certificate.
final _der = List<int>.generate(64, (i) => (i * 3) % 256);

/// The profile's own identifiers, kept identical to the Swift app's.
final _uuidPattern = RegExp(
  r'[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}',
);

void main() {
  final defaultLauncher = mitmProfileLauncher;

  tearDown(() async {
    mitmProfileLauncher = defaultLauncher;
    await MitmMobileConfigServer.stopActive();
  });

  group('buildMitmMobileConfig', () {
    test('builds a Configuration profile with the CA in the root payload', () {
      final xml = buildMitmMobileConfig(der: _der, displayName: 'FlClash CA');

      expect(xml, startsWith('<?xml version="1.0" encoding="UTF-8"?>'));
      expect(xml, contains('<plist version="1.0">'));
      expect(xml, contains('<string>Configuration</string>'));
      expect(xml, contains('<string>com.apple.security.root</string>'));
      expect(xml, contains('<string>com.concord.ios.ca-profile</string>'));
      expect(xml, contains('<string>com.concord.ios.ca</string>'));
      expect(xml, contains('<string>FlClash CA</string>'));
    });

    test('the <data> payload decodes back to the DER', () {
      final xml = buildMitmMobileConfig(der: _der);
      final match = RegExp(
        r'<data>([\s\S]*?)</data>',
      ).firstMatch(xml);

      expect(match, isNotNull);
      final decoded = base64.decode(
        match!.group(1)!.replaceAll(RegExp(r'\s'), ''),
      );
      expect(decoded, _der);
    });

    test('every build gets fresh version 4 UUIDs', () {
      final first = buildMitmMobileConfig(der: _der);
      final second = buildMitmMobileConfig(der: _der);
      final uuids = [
        ..._uuidPattern.allMatches(first).map((m) => m.group(0)),
        ..._uuidPattern.allMatches(second).map((m) => m.group(0)),
      ];

      expect(uuids, hasLength(4));
      expect(uuids.toSet(), hasLength(4));
    });

    test('display names are XML-escaped', () {
      final xml = buildMitmMobileConfig(der: _der, displayName: 'A & B <C>');

      expect(xml, contains('A &amp; B &lt;C&gt;'));
      expect(xml, isNot(contains('A & B <C>')));
    });
  });

  group('MitmMobileConfigServer', () {
    test('answers the profile as application/x-apple-aspen-config', () async {
      final xml = buildMitmMobileConfig(der: _der);
      final uri = await MitmMobileConfigServer.serve(utf8.encode(xml));

      expect(uri.scheme, 'http');
      expect(uri.host, '127.0.0.1');
      expect(uri.path, '/$mitmMobileConfigFileName');

      final request = await HttpClient().getUrl(uri);
      final response = await request.close();
      final body = await response.transform(utf8.decoder).join();

      expect(response.statusCode, HttpStatus.ok);
      expect(response.headers.contentType?.mimeType,
          'application/x-apple-aspen-config');
      expect(body, xml);
    });
  });

  group('openMitmMobileConfig', () {
    test('hands the loopback URL to the launcher', () async {
      Uri? opened;
      mitmProfileLauncher = (uri) async {
        opened = uri;
        final request = await HttpClient().getUrl(uri);
        final response = await request.close();
        final body = await response.transform(utf8.decoder).join();

        expect(response.statusCode, HttpStatus.ok);
        // The <data> payload wraps base64 at 68 columns, so strip the
        // whitespace before looking for the DER.
        expect(
          body.replaceAll(RegExp(r'\s'), ''),
          contains(base64.encode(_der)),
        );
        return true;
      };

      expect(await openMitmMobileConfig(_der), isTrue);
      expect(opened, isNotNull);
      expect(opened!.host, '127.0.0.1');
    });

    test('a refused open answers false', () async {
      mitmProfileLauncher = (_) async => false;

      expect(await openMitmMobileConfig(_der), isFalse);
    });
  });

  group('derFromPem', () {
    test('decodes the PEM body and round-trips the DER', () {
      const pem = '''-----BEGIN CERTIFICATE-----
MIIBxjCCAW2gAwIBAgIUE7mKNCkR6iuATGzZPqCqjJNFbKswCgYIKoZIzj0EAwIw
MDEQMA4GA1UECgwHRmxDbGFzaDEcMBoGA1UEAwwTRmxDbGFzaCBDQSBURVNUMDAw
MTAgFw0yNjEwMjQxNjUzMTRaGA8yMTI2MDkzMDE2NTMxNFowMDEQMA4GA1UECgwH
RmxDbGFzaDEcMBoGA1UEAwwTRmxDbGFzaCBDQSBURVNUMDAwMTBZMBMGByqGSM49
AgEGCCqGSM49AwEHA0IABNn15sIzPbxvIn77jfHEL4v74KwWE39G7UhONuQavnNQ
Z8ozH+LJNXhfZ6E990ijPShyDUPcbGz8IUs0FkW46qWjYzBhMB0GA1UdDgQWBBTB
xMV0LGSPvHhH2n4Mg4I8o7ZSYjAfBgNVHSMEGDAWgBTBxMV0LGSPvHhH2n4Mg4I8
o7ZSYjAPBgNVHRMBAf8EBTADAQH/MA4GA1UdDwEB/wQEAwIBBjAKBggqhkjOPQQD
AgNHADBEAiBjQdoVkwyA4Zdcrh1gSvx2PDQO6AxrH90fxTt4ZvNEIAIgBg80krDn
billN9o10i2kxHN/yZkuSW4xpVUtd6kxP2s=
-----END CERTIFICATE-----
''';

      final der = derFromPem(pem);
      final body = const LineSplitter()
          .convert(pem)
          .where((line) => line.isNotEmpty && !line.startsWith('-----'))
          .join();
      expect(base64.encode(der), body);
      expect(buildMitmMobileConfig(der: der), contains('FlClash CA'));
    });
  });
}
