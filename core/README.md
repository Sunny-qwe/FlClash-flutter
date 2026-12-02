# Core — shared Rust Concord core

This directory vendors the **exact same core** the SwiftUI app uses, so the
Flutter app and the SwiftUI app stay byte-identical at the core layer. The
source of truth is the concord-ios repo; this directory is a copy. **Sync
rule: on every core rebase or patch change in concord-ios, re-copy
`patches/`, `tools/` and `rust/concord-ios-ffi/` here and update
`UPSTREAM_REF`.** Never edit a vendored file in place except the two
path-adaptation edits noted below.

## What is here

- `UPSTREAM_REF` — the pinned upstream Concord commit:
  `742e309e4e3a2ad92cd75324485b74a4eeddd0d2` (concord-net/concord).
  CI checks the checkout's HEAD against this file before applying patches.
- `patches/` — 13 patches, applied in order (`01`–`13`), byte-identical to
  concord-ios `patches/` (see `patches/README.md` for what each does):
  `01` bins/ios crate (`cdylib` + `rlib`, the `concord_ios` dylib target),
  `02` packet channel, `03`–`07` iOS build fixes, `08` QUIC IPv4 fallback,
  `09` iOS resident-memory, `10` controller services route, `11` zombie-lock
  timeout, `12` iOS MITM budget (32 MiB), `13` tsnet Go static library.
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
2. `git apply` the 13 patches in order.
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
