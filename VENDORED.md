# VENDORED.md — provenance of everything copied in

## Upstream FlClash (Dart) — v0.9.5-rs.2, commit a133a1e (2026-11-25)

Cloned from `https://github.com/concord-net/FlClash` (formerly
`chen08209/FlClash`) at `~/workspace/scratch/flutter/upstream-flclash/`.
Copied verbatim into this repo:

- `lib/` — 422 Dart files, 7.3 MB (the whole app: pages, models, core
  client, plugins' Dart side).
- `test/` — 457 files (upstream's test suite, used as-is).
- `plugins/` — `code_forge`, `dynamic_color`, `rust_api`, `setup`, plus
  `prism_ui`. The `prism_ui` submodule failed to clone over SSH
  (`git@github.com:chen08209/prism_ui.git` — no SSH key on this VM), so it
  was cloned over HTTPS to `plugins/prism_ui_https` in the scratch clone
  and copied from there (commit cae9a43).
- `assets/` (16 MB), `arb/` (560 KB, l10n), `l10n.yaml`,
  `analysis_options.yaml`, `lint_options.yaml`, `build.yaml`,
  `build_config.yaml`.
- `pubspec.yaml` — upstream's, verbatim (name `fl_clash`, version
  `0.1.0+1`, sdk `>=3.10.0 <4.0.0`, flutter `>=3.50.0`).

**Not vendored:** `android/`, `linux/`, `macos/`, `windows/` (upstream
platform dirs — iOS is new here), `tool/package.dart` and
`services/helper` (desktop packaging), the `concord/` core submodule
(the core comes from `core/` in this repo instead).

Vendored for tests only (the rest of upstream `tool/` is desktop release
tooling and stays out): `tool/src/concord_schema.dart`,
`tool/src/strip_rs_feature.dart`, `tool/generate_concord_tiers.dart`.
`test/tool/` (9 files) was deleted — it tests the unvendored desktop
`tool/` sources and is dead on iOS. Test fixtures fetched from
concord-net/concord @ pin (see `tools/fetch-concord-test-fixtures.sh`):
`concord/schema/config-schema.json`, `concord/schema/api.json`,
`concord/crates/config/tests/golden/empty.json`.

### prism_ui — bumped for v0.1.44 (FlClash v0.9.6-pre.1+1 shell)

`plugins/prism_ui` updated from cae9a43 to **753da5f** (7 commits:
segmented-control press/drag + connected tabs, page-transition/drag-back
cheap-cover fix, solid status fills, scaffold/glass/text perf, route
held-update keying, collapsible docs/refactor). Version stays 0.1.3.
Call-site adaptations for the new API, all following the tag:
`lib/features/connection/detail_tabs.dart` uses `SizedSegmentedControl`
(size/stretches live there now; bare `SegmentedControl` takes only
segments/value/onChanged); `test/common/color_test.dart` and
`test/widgets/liquid_glass_test.dart` copied from the tag (old
`onSuccess`/`onWarning` contrast expects, `liquidGlassProfile` and the
clipper pane test are gone with the old API; new solid status-fill tests
added). No other lib/ call site changed (`ConnectedButtonBar` API
unchanged; the other two `SegmentedControl` sites already match).

### Debug banner — already off upstream

`lib/application.dart:157` and `lib/pages/error.dart:38` both set
`debugShowCheckedModeBanner: false` on their `PrismApp`; `PrismApp`
forwards it to the inner `MaterialApp`
(`plugins/prism_ui/lib/app.dart:181`). No patch needed — the red DEBUG
ribbon the user saw came from a MuYu debug build, not upstream rs.2.

### Delete-extras audit cross-check (2026-12-02)

Checked the vendored `lib/` against
`~/workspace/scratch/v0.2.239/delete-extras-audit.md` (69 items of SwiftUI
extras vs upstream rs.2). None of the top 5 extras is present: no DNS
full-field editor (upstream override list instead), no traffic-stats card,
`ProxiesType` is only `{tab, list}`, no brand icons, General has only the
6 upstream zones, no Logs diagnostics zone. The 18 upstream-has-we-lack
items (§b) come along with the vendored code. `VpnSections` (system proxy
/ bypass domain / allow-bypass rows) is Android-gated upstream
(`network.dart:567`), so the rows deleted per the 219 user decision do not
come back on iOS. One item is DECIDED (done 2026-12-03): the About-page
contributors zone — upstream's June2/Arue replaced with the user (樹小沢,
GitHub @sunny-qwe, link only, in the "more" section); the avatar image
files and the `assets/images/avatar/` pubspec entry are gone too. See
`FLUTTER-PLAN.md` §7. The About-page update check is DECIDED (removed,
see below) — it is no longer pending.

### Update check — removed, deliberately unlike upstream (user rule)

Upstream rs.2 has in-app update checking; the user ruled it out for this
app (old hard rule, re-confirmed 2026-12-02). Removed:
`AboutView._checkUpdate` + the update section + hero check button
(`lib/views/about.dart`), the `autoCheckUpdate()` call in
`lib/bootstrap.dart`, `CommonAction.autoCheckUpdate()` /
`checkUpdateResultHandle()` / `_releaseSpan` / `_changelogSpans`
(`lib/providers/actions/common.dart`), `request.checkForUpdate()`
(`lib/common/request.dart`), `lib/common/changelog.dart` + barrel export.
Tests removed/rewritten: `test/widgets/update_dialog_test.dart` (deleted),
`test/common/changelog_test.dart` (deleted), the autoCheckUpdate group in
`test/providers/common_action_test.dart` (deleted), the About update tests
in `test/widgets/uncovered_views_test.dart` (rewritten as "about view shows
no update section"). Dormant leftovers, no entry point:
`AppSettingProps.autoCheckUpdate`/`updateChannel` (removing them needs a
freezed regen), l10n `checkUpdate`/`autoCheckUpdate`/`checkUpdateError`
strings, `LoadingTag.checkUpdate` (still used by the developer download-test
row), `lib/models/changelog.dart` + generated files, and the self-update
download chain (`testUpdateDownload`/`_downloadUpdate`/
`settleUpdateDownloads`/`_showUpdateFailure`/`openReleasePage` — the
download flow itself was not in scope; on iOS `selfUpdateAsset` is always
null so the developer row stays hidden).

### Core-schema drift (pin 742e309e vs upstream's 4d58934)

`lib/features/editor/generated/concord_tiers.dart` was regenerated from
`concord/schema/config-schema.json` at our pin
(`dart run tool/generate_concord_tiers.dart`). Notable drift:
`tun.stack` t0→inert (read without effect; `concordTunStack` gone —
`clash_schema.dart` keeps the key as free `_str`, same for proxy
`ip-stack.mode`, whose `concordProxyIpStackMode` is gone);
`mesh`/`mesh.tailscale` are new sections; `profile.store-selected`
INERT→T0. `.agents/sent-config-keys.md` was regenerated the same way
(`flutter test --update-goldens test/core/sent_config_golden_test.dart`);
it differs from upstream's golden by one line (`profile.store-selected`).

### iOS backend tests

`test/core/ios_test.dart` (new, mirrors `test/core/lib_test.dart`):
16 tests for `CoreIos` — start/stop/close lifecycle, crash reporting,
and the iOS-only listener start/stop with the `service_refused` tunnel
errors. This is what keeps `lib/core/ios/ios_backend.dart` alive for the
`dead_file` lint test (`CoreIos` is only referenced from its own file and
the test otherwise).

### Tests removed for scope, not for failure

- `test/tool/` (9 files): tests for unvendored desktop `tool/` sources.
- `test/android_tv_launcher_icon_test.dart`: reads `android/app/src/main/res`
  launcher assets; this repo intentionally does not vendor `android/`.
- `test/widgets/update_dialog_test.dart`, `test/common/changelog_test.dart`:
  tested the removed update-check feature (see above).

### iOS patches applied on top of the vendored Dart code

1. `lib/core/ios/ios_frames.dart` (new) — `IosFrameChannel implements
   SessionFrameChannel`, mirroring upstream's `MethodChannelFrameChannel`.
2. `lib/core/ios/ios_backend.dart` (new) — `CoreIos extends CoreBackend`,
   mirroring upstream's `CoreLib`.
3. `lib/common/system.dart` — added `isIOS`, iOS branch in `System.init()`
   (upstream calls `rust_api.osMajorVersion()` on non-Android — must not
   run on iOS, where the native lib is never loaded).
4. `lib/core/core.dart` — export `ios/ios_backend.dart`.
5. `lib/core/controller.dart` — factory selects `coreIos` on iOS.
6. `lib/plugins/service.dart` — `framesFactory` defaults to iOS frames on
   iOS; `service` getter returns `Service()` on iOS too.
7. `lib/main.dart` — `RustLib.init()` gated on `!Platform.isIOS`.
8. `lib/views/logs.dart` — giant entries truncated in the list
   (`_maxListLogChars = 500`, `…` suffix) and foldable in the detail sheet
   (`_ExpandableLogText`, `_maxDetailLogChars = 2000`, expand/collapse via
   existing l10n `showMore`/`showLess`); the 1s log refresh gated on page
   activity (`PageActivityScope.isActiveOf`, re-activating catches up once).
   Truncated rows open the detail sheet even on desktop.

### rust_api — native build disabled on iOS

`plugins/rust_api` (flutter_rust_bridge 2.13.0) provides desktop-only OS
features (tray, window, hotkey, ...). Its Rust crate builds `interprocess`,
`tokio` and `global-hotkey` for every non-Android target — `global-hotkey`
cannot compile for iOS. So the native build is disabled on iOS:
`plugins/rust_api/hook/build.dart` skips the build when
`input.config.code.targetOS == OS.iOS`, and `pubspec.yaml`
`hooks.user_defines` sets `build_assets: false` for both `setup` and
`rust_api` (this repo builds iOS only; both hooks skip on iOS anyway, and
Dart tests run on a Linux host where no native lib loads). `RustLib.init()`
is skipped (done in `main.dart`). Dart imports of `rust_api` are
compile-safe on iOS; only the native library loading is the issue.
**No `rust_api` Dart call may run on iOS until its call sites are audited
(phase 2) — a call would throw a missing-library error at runtime.**

## SwiftUI app (concord-ios) — the iOS platform layer and core

Copied from `~/workspace/concord-ios-ui-0.2.102/` (HEAD b00732d content;
the `concord-ios-cleanup/` tree for the PacketTunnel files, post
junk-removal):

- `ios/PacketTunnel/` — `PacketTunnelProvider.swift`,
  `SsidDirectController.swift`, `GeoSeed.swift`, `MinimalConfig.swift`,
  `ConfigStore.swift`, `ConcordFFI.h`, `Info.plist`,
  `PacketTunnel.entitlements`. See `ios/PacketTunnel/README.md`.
- `ios/Runner/Runner.entitlements` — copied from
  `ConcordiOS/ConcordiOS.entitlements`.
- `core/patches/` — all 13 patches, byte-identical (verified with
  `diff -r`).
- `core/tools/build-tsnet-ios.sh`, `core/tools/package-framework.sh` —
  path-adapted for this layout only (upstream checkout at
  `core/upstream/`, framework output at `ios/build/Frameworks/`).
- `rust/concord-ios-ffi/` — the whole crate, byte-identical (verified
  with `diff -r`). Note its Cargo.toml description and README.md are stale
  placeholders predating the real wrapper (stale in the source tree too);
  `src/lib.rs` is the truth — see `core/README.md`.

## Re-sync procedure

- **Upstream FlClash moves** (new rs. tag): re-clone at the new tag,
  re-copy `lib/`, `test/`, `plugins/`, `assets/`, `arb/` and the config
  files, then re-apply the 7 iOS patches listed above (they are small and
  localized; keep them in a patch series if they grow).
- **Core moves** (new pin or patch change in concord-ios): re-copy
  `core/patches/`, `core/tools/`, `rust/concord-ios-ffi/` and update
  `core/UPSTREAM_REF`. The SwiftUI app is the source of truth.
- **PacketTunnel changes in concord-ios**: re-copy `ios/PacketTunnel/`
  from the cleanup tree and re-run `tools/add-packet-tunnel-target.py`
  (it is a no-op if already applied; the script is the source of truth
  for the Xcode wiring).
