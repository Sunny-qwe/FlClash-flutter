# concord-flutter — FlClash (Flutter) for iOS

A Flutter build of the same FlClash-style iOS app as `concord-ios`
(SwiftUI). Same Rust Concord core, same VPN tunnel, same App Group —
only the UI layer is Flutter instead of SwiftUI. The two codebases are
kept apart; this one does not touch the SwiftUI tree.

**Status: scaffold + minimal-working path.** The Dart UI is vendored from
upstream, the iOS platform layer is written (Runner plugin + PacketTunnel
target + frame-queue hook), the core is vendored, and the CI workflow is
written. It does **not** build an IPA yet — no GitHub repo exists yet, and
only macOS CI (`xcodebuild`) can prove the Swift/extension build. See
`../scratch/flutter/FLUTTER-PLAN.md` for the full plan, the 8-item
must-have list for the first release, and the NOT YET IMPLEMENTED list.
Do not present this as a working app.

## Layout

| Path | What it is |
| --- | --- |
| `lib/`, `test/`, `assets/`, `arb/` | Upstream FlClash Dart code, vendored verbatim from v0.9.5-rs.2 (see `VENDORED.md`) |
| `lib/core/ios/` | New iOS backend: `CoreIos` + `IosFrameChannel` (the iOS equivalent of upstream's `CoreLib` / `MethodChannelFrameChannel`) |
| `lib/plugins/service.dart` | Patched: `framesFactory` picks iOS frames on iOS |
| `lib/main.dart` | Patched: `RustLib.init()` skipped on iOS |
| `lib/common/system.dart` | Patched: `isIOS`, iOS branch in `System.init()` |
| `lib/core/core.dart`, `lib/core/controller.dart` | Patched: export + select `coreIos` on iOS |
| `ios/Runner/` | Flutter app target + `ConcordTunnelPlugin.swift` (method channels `com.follow.clash/service` and `com.follow.clash/core` → NEVPNManager + `sendProviderMessage`) |
| `ios/PacketTunnel/` | Vendored SwiftUI tunnel provider (5 Swift files + `ConcordFFI.h`), wired by `tools/add-packet-tunnel-target.py` |
| `core/` | The shared Rust core: `UPSTREAM_REF` (be7821a7), 29 patches, build + packaging tools |
| `rust/concord-ios-ffi/` | Thin Rust wrapper exposing the 9 `concord_ios_*` symbols |
| `concord/assets/` | CA bundle (`ca-certificates.crt`, fetched by `tools/fetch-ca-bundle.sh`) |
| `plugins/` | Upstream Flutter plugins (`rust_api` native build **disabled** on iOS — see `VENDORED.md`) |
| `lib/views/logs.dart` | Patched: giant log entries truncated (500 chars in list, foldable 2000-char detail) + page-activity gate so the 1s refresh only runs while the Logs page is visible (see `VENDORED.md`) |
| `lib/common/constant.dart` | Upstream caps, inherited as-is: `maxLogsLength = 1024`, `maxRequestsLength = 2000`, `maxDnsQueriesLength = 1024` — history is bounded from the start |
| `lib/views/config/dns.dart`, `lib/views/config/rules.dart` | Upstream as-is: DNS = override list (15 `normalProfileKeys`, empty state + add sheet), 附加规则 = upstream list design |
| `tool/src/concord_schema.dart`, `tool/src/strip_rs_feature.dart`, `tool/generate_concord_tiers.dart` | Vendored for tests only (upstream `tool/` is desktop release tooling, not vendored) |
| `tools/` | `add-packet-tunnel-target.py`, `fetch-ca-bundle.sh`, `fetch-concord-test-fixtures.sh`, `adhoc-sign.sh` |
| `.github/workflows/flutter-ios.yml` | CI: dart-checks → unsigned-ipa → signed-ipa; uploads the IPA artifact (7d) and the `Runner.app.dSYM` (30d) |

## Build (macOS CI only — this Linux VM cannot run xcodebuild)

1. Checkout upstream Concord at `core/UPSTREAM_REF` into `core/upstream/`,
   apply `core/patches/*.patch` in order.
2. `sh tools/fetch-ca-bundle.sh`.
3. (No Go step: Tailscale is Rust since be7821a7;
   `core/tools/build-tsnet-ios.sh` is a no-op stub.)
4. Build the dylib (`cargo build --release --target aarch64-apple-ios
   -p concord-ios`, iOS SDK bindgen args, `RUSTFLAGS` with clang_rt +
   CoreFoundation + Security), then `core/tools/package-framework.sh`.
5. Build the FFI wrapper (`cargo build --release --target
   aarch64-apple-ios -p concord-ios-ffi`).
6. `flutter pub get`, then `flutter build ipa` (unsigned, ad-hoc sign,
   export unsigned IPA — same pattern as the SwiftUI `ios.yml`).

Local checks that **do** run on Linux: `flutter pub get`,
`flutter analyze --no-fatal-infos`, `flutter test`. These validate the
Dart side only; the Swift/extension side needs CI.

## First-release must-haves (user-decided, all ship in v1 — not later)

1. Logs page scrolls, never freezes: upstream throttling + row memoization +
   estimated heights; giant entries truncated/folded; no diagnostics JSON
   rendered as a log row; no full redraw every second.
2. Log export verified by tapping it once on a real device (code exists;
   the tap is still owed).
3. Top-bar buttons exactly as upstream (bare icons / `TonalButtonGroup`) —
   no self-invented white circles.
4. Polling only on the currently visible page (upstream `ActivePollingMixin`
   / `PageActivityScope` + the Logs activity gate).
5. Request/log history capped from the start (see above).
6. DNS page = upstream override list (max 15 items, empty state + add sheet),
   no big editor.
7. 附加规则 page = upstream design.
8. **Release name always carries the version, e.g. `FlClash v0.1.0`.**
9. **No in-app update checking** (deliberate deviation from upstream, user
   rule 2026-12-02): no check button or auto-check switch on the About page,
   no auto-check at startup. Removed: `_checkUpdate`, `autoCheckUpdate()`,
   `checkUpdateResultHandle()`, `request.checkForUpdate()`,
   `lib/common/changelog.dart`. Dormant leftovers (no entry point):
   `autoCheckUpdate`/`updateChannel` settings fields, l10n strings,
   `LoadingTag.checkUpdate`, `lib/models/changelog.dart`. The self-update
   download chain stays (developer row only, hidden on iOS). A test asserts
   the About page shows no update section.

Also: the red DEBUG ribbon + DEBUG letters never appear on any page.
Upstream already sets `debugShowCheckedModeBanner: false` in the main app
(`lib/application.dart:157`) and the error screen (`lib/pages/error.dart:38`);
`PrismApp` forwards it to the inner `MaterialApp`. The ribbon the user saw
was a MuYu debug build, not upstream. Re-confirm on the first real device
build.

## Version

`pubspec.yaml` says `0.1.0+1` (placeholder). Whether the Flutter app
tracks the SwiftUI `0.2.x` numbering is an open question for the user —
see the plan. The **release name** rule is settled: it always includes the
version (item 8 above).

## Standing rule

A displayed function must be implemented at the underlying layer or
removed — no empty-shell UI. Anything not yet wired is marked
NOT YET IMPLEMENTED in the plan, never presented as finished.
