import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:url_launcher/url_launcher.dart';

/// The file name Safari fetches from the loopback server.
const mitmMobileConfigFileName = 'FlClashCA.mobileconfig';

/// The profile identifiers, kept identical to the Swift app's
/// MobileConfigInstaller so reinstalling replaces its profile instead of
/// adding a second one for the same CA.
const _profileIdentifier = 'com.concord.ios.ca-profile';
const _certificateIdentifier = 'com.concord.ios.ca';

/// The .mobileconfig plist (XML) that installs one CA certificate.
///
/// The shape mirrors the Swift app's MobileConfigInstaller.profileData: a
/// "Configuration" profile whose PayloadContent holds a single
/// com.apple.security.root payload whose PayloadContent is the CA DER as
/// <data> (base64). Both PayloadUUIDs are fresh on every generation, so
/// reinstalling after a CA regeneration never collides with the old
/// profile. Keys are emitted in alphabetical order, as
/// PropertyListSerialization does.
String buildMitmMobileConfig({
  required List<int> der,
  String displayName = 'FlClash CA',
}) {
  final certificateUuid = _uuidV4();
  final profileUuid = _uuidV4();
  final name = _xmlEscape(displayName);
  const certificateDescription =
      'FlClash MITM 根证书，用于解密 HTTPS 流量。安装后还需在「设置 → 通用 → 关于本机 → 证书信任设置」里打开完全信任。';
  const profileDescription =
      '安装 FlClash MITM 根证书（CA）。安装后还需在「设置 → 通用 → 关于本机 → 证书信任设置」里打开完全信任，MITM 才能解密 HTTPS。';
  final data = _wrapBase64(base64.encode(der));
  return '''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
\t<key>PayloadContent</key>
\t<array>
\t\t<dict>
\t\t\t<key>PayloadContent</key>
\t\t\t<data>
$data
\t\t\t</data>
\t\t\t<key>PayloadDescription</key>
\t\t\t<string>$certificateDescription</string>
\t\t\t<key>PayloadDisplayName</key>
\t\t\t<string>$name</string>
\t\t\t<key>PayloadIdentifier</key>
\t\t\t<string>$_certificateIdentifier</string>
\t\t\t<key>PayloadType</key>
\t\t\t<string>com.apple.security.root</string>
\t\t\t<key>PayloadUUID</key>
\t\t\t<string>$certificateUuid</string>
\t\t\t<key>PayloadVersion</key>
\t\t\t<integer>1</integer>
\t\t</dict>
\t</array>
\t<key>PayloadDescription</key>
\t<string>$profileDescription</string>
\t<key>PayloadDisplayName</key>
\t<string>$name</string>
\t<key>PayloadIdentifier</key>
\t<string>$_profileIdentifier</string>
\t<key>PayloadType</key>
\t<string>Configuration</string>
\t<key>PayloadUUID</key>
\t<string>$profileUuid</string>
\t<key>PayloadVersion</key>
\t<integer>1</integer>
</dict>
</plist>
''';
}

/// A random version 4 UUID, as PropertyListSerialization writes one.
String _uuidV4() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

/// The characters plist element text must escape, in order.
String _xmlEscape(String text) => text
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

/// Base64 wrapped at 68 columns, as PropertyListSerialization writes
/// <data>. The wrapping is cosmetic: plist parsers ignore the whitespace.
String _wrapBase64(String encoded) {
  final lines = <String>[];
  for (var i = 0; i < encoded.length; i += 68) {
    lines.add(encoded.substring(i, min(i + 68, encoded.length)));
  }
  return lines.map((line) => '\t\t\t$line').join('\n');
}

/// One-shot loopback HTTP server for a single .mobileconfig.
///
/// The app cannot hand Safari a file inside its sandbox (opening the tmp
/// .mobileconfig file URL fails silently, the same bug the Swift app hit
/// in v0.2.40), so the profile is served over http://127.0.0.1 instead.
/// The server answers every request with the profile bytes as
/// application/x-apple-aspen-config and stops itself 60 s after starting,
/// or 10 s after the app backgrounds — Safari only fetches the profile
/// AFTER the app has already backgrounded, so cancelling the listener the
/// instant the app backgrounds would kill the fetch. The payload is only
/// the public CA certificate (no private key), and the served URL is
/// loopback-only: the listener never leaves the device.
class MitmMobileConfigServer with WidgetsBindingObserver {
  MitmMobileConfigServer._(this._server, this._bytes);

  /// Hard cap on the server lifetime, from start.
  static const _maxLifetime = Duration(seconds: 60);

  /// Grace after backgrounding, for Safari to fetch the profile.
  static const _backgroundGrace = Duration(seconds: 10);

  /// The live server, kept alive while Safari fetches — the open handoff
  /// returns long before Safari connects. Cleared when the server stops.
  static MitmMobileConfigServer? _active;

  final HttpServer _server;
  final List<int> _bytes;
  Timer? _stopTimer;

  /// Binds an ephemeral loopback port, starts serving [bytes], and returns
  /// the URL to open. A previous server, if any, is stopped first.
  static Future<Uri> serve(List<int> bytes) async {
    await _active?.stop();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final instance = MitmMobileConfigServer._(server, bytes);
    _active = instance;
    instance._armStop(_maxLifetime);
    instance._observeBackground();
    server.listen(instance._handle);
    return Uri.parse(
      'http://127.0.0.1:${server.port}/$mitmMobileConfigFileName',
    );
  }

  /// Stops the live server, if any. Tests only: the app never calls this
  /// (the server stops itself after its lifetime or the background grace).
  @visibleForTesting
  static Future<void> stopActive() async {
    await _active?.stop();
  }

  void _observeBackground() {
    try {
      WidgetsBinding.instance.addObserver(this);
    } catch (_) {
      // No binding yet (unit tests without one): the 60 s cap still stops
      // the server, so the grace is best-effort here.
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      // Safari fetches only after we backgrounded: give it a short grace
      // instead of stopping instantly.
      _armStop(_backgroundGrace);
    }
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      await request.drain<void>();
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.parse(
          'application/x-apple-aspen-config',
        )
        ..headers.contentLength = _bytes.length
        ..headers.add('Connection', 'close')
        ..add(_bytes);
      await request.response.close();
    } catch (_) {
      // The fetch already failed on the client; nothing to report.
    }
  }

  void _armStop(Duration after) {
    _stopTimer?.cancel();
    _stopTimer = Timer(after, () => unawaited(stop()));
  }

  /// Stops listening and releases the timer and observer. Safe to call
  /// more than once.
  Future<void> stop() async {
    _stopTimer?.cancel();
    _stopTimer = null;
    try {
      WidgetsBinding.instance.removeObserver(this);
    } catch (_) {
      // Never registered (see _observeBackground).
    }
    if (_active == this) {
      _active = null;
    }
    await _server.close(force: true);
  }
}

/// Opens the .mobileconfig profile for [der] in Safari, which hands it to
/// the profile installer. True when iOS accepted the open — NOT when the
/// user finished installing, which the app cannot observe. False when the
/// profile could not be served or the system refused the open; the caller
/// falls back to saving the .crt file.
@visibleForTesting
Future<bool> Function(Uri uri) mitmProfileLauncher =
    (uri) => launchUrl(uri, mode: LaunchMode.externalApplication);

Future<bool> openMitmMobileConfig(
  List<int> der, {
  String displayName = 'FlClash CA',
}) async {
  try {
    final xml = buildMitmMobileConfig(der: der, displayName: displayName);
    final uri = await MitmMobileConfigServer.serve(utf8.encode(xml));
    return await mitmProfileLauncher(uri);
  } catch (_) {
    return false;
  }
}
