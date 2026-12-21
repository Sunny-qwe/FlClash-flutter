# Core — shared Rust Concord core

This directory pins the same Concord commit and base patches 01–13 as the
SwiftUI app. Patches **14–16 are local Flutter-fork additions** for real
outbound-IP/route-check controller calls, echo-redirect isolation and test
signature adaptation; the
resulting core is no longer byte-identical to the SwiftUI baseline.

Sync rule: when importing a new base from concord-ios, update
`UPSTREAM_REF`, re-copy base `patches/`, `tools/` and
`rust/concord-ios-ffi/`, and **review/rebase local patches 14–16 explicitly**.
Do not silently overwrite local fixes or claim identical core binaries.
The two layout/path adaptations are noted below.

## What is here

- `UPSTREAM_REF` — the pinned upstream Concord commit:
  `01235aaff4deb4d4e4bd8050a25cc50272c86c8c` (concord-net/concord, v0.1.1).
  CI checks the checkout's HEAD against this file before applying patches.
- `patches/` — 31 patches, applied in order (`01`–`36`, gaps where upstream absorbed 03/06/16/23/31). Base `01`–`13`
  match concord-ios (the historical `patches/README.md` describes the base):
  `01` bins/ios crate (`cdylib` + `rlib`, the `concord_ios` dylib target),
  `02` packet channel, `03`–`07` iOS build fixes, `08` QUIC IPv4 fallback,
  `09` iOS resident-memory, `10` controller services route, `11` zombie-lock
  timeout, `12` iOS MITM limits (per-field caps, worst case ~13.7 MiB;
  upstream removed the `memory-budget` key at ff4eae92's parent rewrite),
  `13` tsnet Go static library (merged with upstream's own `build.rs`,
  which ff4eae92 added: iOS links the prebuilt archive, other targets run
  the Go build).
  Local `14` adds authenticated POST `/probe/outbound-ip` and `/route/check`
  using the same core control methods and DTOs as JSON-RPC, with offline
  real-exit integration tests; `15` prevents outbound echo redirects from
  escaping the source allowlist and includes an engine regression test.
  `16` only adapts three remaining engine test assertions to patch 11's
  `Result<Option<GeneralView>>` signature; it changes no production code.
  `17` adds QuickJS `setInterval`/`setTimeout` to MITM scripts; `18` tunes
  the iOS UDP timeout; `19` keeps obfuscated scripts working by evaluating
  flagged scripts from source instead of bytecode; `20` (v0.1.34) preserves
  the channel TUN on reconcile, fixes the MITM fetch User-Agent to
  Quantumult X, and bounds rule-provider memory on iOS.
  `21` (v0.1.36) infers REALITY TLS and maps Xray `fingerprint` names to
  `client-fingerprint`, parses dual-purpose QX `.js` module headers, and
  adds QUIC Initial SNI peek for MITM blocking.
  `22` (v0.1.39) is diagnostics only, no behaviour change: per-stage connection
  bytes (`tun_read`, `proxy_written`, `proxy_read`, `tun_written`), the first
  byte from the outbound, the address the outbound was dialed for, the
  outbound TLS state, and the error stage/direction on `ConnectionEnd`, plus
  the build identity (`core_pin`, `patches`) on `EngineStatus`, so an exported
  log shows where a stalled connection's bytes stopped. The `core_pin` and
  `patches` constants in `crates/api/src/control.rs` must be updated on every
  core rebase or patch-set change.
- `tools/build-tsnet-ios.sh` — builds the Tailscale Go library as a static
  archive (`libconcord_tsnet.a`) for iOS. Runs on the macOS CI runner before
  the dylib build; patch 13's `build.rs` fails loudly if the archive is
  absent. Path-adapted for this layout (upstream checkout at
  `core/upstream/`).
- `tools/package-framework.sh` — wraps the built dylib as
  `ios/build/Frameworks/ConcordCore.framework` (install name
  `@rpath/ConcordCore.framework/ConcordCore`, bundle id
  `com.lumen.ios.ConcordCore`, MinimumOSVersion 17.0) and verifies arm64 +
  the 9 real Concord C ABI symbols. Path-adapted for this layout.
- `../rust/concord-ios-ffi/` — the thin Rust wrapper crate exposing the 9
  `concord_ios_*` symbols Swift calls (see `rust/concord-ios-ffi/src/lib.rs`
  for the flow). The Xcode PacketTunnel target links both
  `libconcord_ios_ffi.a` and `ConcordCore.framework`.

## Build order (CI)

1. Checkout upstream Concord at `UPSTREAM_REF` into `core/upstream/`.
2. `git apply` all 31 patches in order.
3. Install CA certificates (`tools/fetch-ca-bundle.sh`).
4. Setup Go 1.27.3, run `core/tools/build-tsnet-ios.sh`.
5. `cargo build --release --target aarch64-apple-ios -p concord-ios`
   with the iOS SDK bindgen args and the `RUSTFLAGS` from the SwiftUI
   `ios.yml` (clang_rt + `-framework CoreFoundation -framework Security` —
   patch 13's `build.rs` link args do **not** propagate to the cdylib link;
   see the v0.2.237 lesson in the plan).
6. `core/tools/package-framework.sh`.
7. Build the FFI wrapper (`cargo build --release --target
   aarch64-apple-ios -p concord-ios-ffi`).
8. `flutter build ipa` (see `../FLUTTER-PLAN.md` / the CI section).

## Known stale text in the vendored FFI crate

`rust/concord-ios-ffi/Cargo.toml` (description: "NOT a working Concord
integration yet") and `rust/concord-ios-ffi/README.md` ("现状：桩函数")
predate the real wrapper and are stale in the source tree too. `src/lib.rs`
is the truth: the 9 `concord_ios_*` functions are implemented, and the
v0.2.237 release (same core + same patches + same FFI) built green on CI
and shipped. Do not "fix" the vendored text here — fix it in concord-ios
and re-sync.
