# patches/ — upstream Concord changes for the iOS port

These patches are the ONLY upstream changes. The upstream tree itself is
never copied into this repo: the GitHub workflow checks out
`Vialibrex/concord` at the pinned commit below and applies these patches at
build time. A local inspection copy lives at `../upstream/` (gitignored,
never uploaded).

- **Pinned upstream commit:** `be7821a704ab58f889bb95b0b7f0fe2d121dac87`
  Rebased 2026-12-31 to `be7821a7` (v0.2.1): Rust Tailscale replaces Go
  tsnet, iOS MITM budget raised upstream (256 sessions), decryption outcome
  replaces mitmRefused, setPressure two-level (1 warning / 2 critical), and
  seven RPC methods removed upstream (profile.inspect, convert.subscription,
  ruleSet.compile, delay.run, provider.healthCheck, config.decrypt,
  mesh.setExitNode) — the app adapts locally. Patches 04 (nix vendoring),
  09 (iOS resident memory) and 13 (tsnet static archive) DELETED as
  absorbed/obsolete upstream. Remaining set is 29 patches:
  01,02,07,08,10,11,12,14,15,17,18,19,20,21,22,24,25,26,27,28,29,30,32,33,
  34,35,36,37,38, applied in numeric order. Integration fixes where the
  refreshed groups had been verified without each other: 19 re-anchored
  after 17 (prelude timers / tests), 28 after 27 (engine_tests import),
  29 merged over 26 (BODY_RESERVE_UPFRONT 128 KiB -> 16 KiB, coding-agnostic
  admission, pool log, test expectations), 37 test module appended after
  21's tests (module renamed, 21 already had one), 30 also passes
  loopback on the channel-TUN path (patch 02). CORE_PIN=`be7821a7` (patch 22) and PATCHES (patch 38) match
  this set. Verification: sequential `git apply` of all 29 on a clean
  be7821a7 tree. Previous pin:
  `7305c410cbba7d09e75aef7f9e74c8cf85f375c3`
  (2026-12-25, v0.1.83: recipes removed upstream — `config.compose` /
  `profile.preview` / `profile.clearEffect` gone, the host assembles the
  whole file and applies it whole; official iOS MITM on with small limits
  — patch 12 adopts the official ceilings, keeping max-sessions 96;
  EasyTier built in; patch 05 dropped, upstream carries the rquickjs fix)
  Rebased 2026-12-12 to `b7828ab3` (v0.1.64): 30 commits since 17a674fd — upstream deleted the MITM limits profiles and unified every platform on large defaults (c979ca13: concurrency 4, body 10 MiB, body-buffer 80 MiB, script-memory 480 MiB, capture 2000/64 MiB, sessions unlimited), jq parse-tree quota (c5724103, JQ_MEMORY 128 MiB), memory-pressure pause for cron/event scripts (a51f8bef), QX binary bodies (512de432), unchanged compressed-body forwarding (6fa4dc94), multi-part gzip capture (1bdc0d29), QuickJS opt-level 2 (fbc2e658), rule-set behavior/format inference (23d9c2c6) + compiled rule-set cache and new `ruleSet.inspect` API (1f0d8bae), faster GEOSITE/.mrs (c9d737dc), UDP relay socket connect (832ba3b6), leaf validity 45d/renewal 15d (f5e751b0), MITM load perf (75f46b8b single automaton, 917ae9c8 simdutf8, 552c5ba3 two-thread script compile), script line validation (b7828ab3). Patch 12 REWRITTEN — profiles no longer exist; `Limits::defaults()` returns the small iOS values under `cfg(target_os = "ios")` (body 512 KiB, body-buffer 1 MiB, script-memory 6 MiB, concurrency 1, cert-cache 128, capture 128/7_051_648), `DEFAULT_CERTIFICATE_CACHE` and `JQ_MEMORY` (8 MiB) cfg'd likewise; max-sessions 64 -> 96 and session idle timeout 30 s -> 10 s on iOS (session-limit declines saturated bursts on device, 2026-12-12). Patch 04 REFRESHED — upstream added vendor/cpufeatures to the workspace exclude list; nix row re-anchored in vendor/PATCHES.md. Patch 19 REFRESHED — `program()` reshaped upstream; preserves-source bytecode skip re-anchored, plus iOS caps script compile to one thread (second compile runtime holds another script slot's heap inside the extension cap). Patch 20 REFRESHED — rule-provider parse gained compiled-cache and optional behavior/format; iOS parse gate + initial-load slots re-anchored. Patch 24 gains host/open-count on the session-limit decline. Patches 22/25-29 regenerated for CORE_PIN `b7828ab3` (26 test hunk re-appended, 28 ca.rs hunks re-anchored on 45d/15d leaf validity, 29 admission-reserve hunk re-anchored on `shared.jq.slots`). All other patches byte-identical. Verification: sequential `git apply` 01-29 on a fresh b7828ab3 worktree producing a tree byte-identical to the rebase tree; cargo check -p concord-mitm -p concord-api pass; targeted mitm tests 57/57 pass; clippy clean except pre-existing concord-dns unused-variable warnings upstream.
  Rebased 2026-12-10 to `999a740b` (v0.1.48): 11 commits since 21c79090 — non-UTF-8 subscription line lossy import (18482e6d), MITM script top-level return as function body (a8048ef2), module single-file hold-back (999a740b), macOS utun receive buffer (e4a35ac1, macOS-only, no iOS runtime effect), dns.listen with applied config ahead of health checks (0697983f), config warnings/info split (84ab0b02), flow owner by arrival address (b5415d61), hijacked DNS query bound + geo file concurrency guard (6b2ffd91), bootstrap runtime system DNS (ab8bcd7b), tests ×2. Patch 03 REFRESHED — context only: upstream e4a35ac1 inserted 11 macOS-only utun lines above the patched cfg lines in `TunDevice::wrap`. Patch 11 REFRESHED — upstream 0697983f moved the `sync_dns_server` call out of `start_admitted` into `update.rs::start_applied_services` (signature now takes `runtime`, no timeout upstream); patch 11's single 30 s timeout on it moves to the new home with the error message reworded, the `reconcile_listeners` 30 s timeout stays in `start_admitted`. Patch 19 REFRESHED — one word: upstream a8048ef2 renamed `bytecode::compile` to `bytecode::compile_script` in `crates/mitm/src/quickjs/mod.rs`. Patch 20 REFRESHED — one hunk: upstream 0697983f removed the dns_server stop + `set_dns(None)` from `stop_admitted`, so the TUN-close guard hunk is re-anchored on `listeners.stop_all` + `set_listeners`. Patch 22 regenerated for the new CORE_PIN (`999a740b`). All other patches byte-identical to the 21c79090 versions. Verification: real sequential `git apply` 01–22 on a fresh 999a740b worktree (all clean). No new API methods, no new config keys, tsnet ABI still 10; `schema/api.json` unchanged upstream in this batch, no regen.
  Rebased 2026-12-09 to `21c79090` (v0.1.43): 12 commits since 21298c6d — MITM TLS session resumption (1581c021), listener start-fault reporting with names (d3c0ca1b), TUN direct UDP replies held until they fit (907dcd09), DoH3/Hy2 answers kept (ae6559ca), mihomo-style per-rune domain lowercasing (042aaab4), smart-group pick reporting (43db446a), perf: DNS/task futures (91ec215c), rules fewer copies (aec7365e), compact node storage (4869d822), UDP relay batching (7d60c07f), IPC host-end limits (e8f592c0), fuzz lockfile (21c79090). Patch 20 REGENERATED — one hunk: upstream d3c0ca1b rewrote the `set_listeners` block in `crates/engine/src/engine/reconcile.rs`, so the `if !self.shared.android` context is now the `let failed = ...` + `set_listeners(failed.chain(...))` form; the guarded line itself is unchanged. Patch 22 regenerated for the new CORE_PIN (`21c79090`). All other patches byte-identical to the 21298c6d versions. Verification: real sequential `git apply` 01–22 on a fresh 21c79090 worktree (all clean), plus a second round-trip (manual --reject merge of patch 20, then regenerated patch file) producing a tree that differs from the manual tree only in patches 21+22's files. API: methods still 80 (see verification log); `schema/api.json` gains Fault.name + FaultService "listener" (d3c0ca1b) — $defs count read from the file, not assumed.
  Rebased again 2026-12-01 to `cc0aa10` (v0.2.217): 2 commits since fbdee05 — inbound HTTP keep-alive per-request auth + raw-byte credential compare + SOCKS5 UDP association isolation (304f4de, server-side, app never opens listeners, no iOS effect) and AnyTLS session lifecycle unification: cancel-dial leak/deadlock fix, monotonic server sid, stream-ID exhaustion retires session (cc0aa10, crates/proxy/anytls — directly helps iOS AnyTLS stability). All 11 patches apply clean with NO rework — the watch's expected failures at patch 02 and patch 04 did NOT materialize (ninth time); patch files are byte-identical to the fbdee05 versions. API unchanged (72 methods, $defs 210 — `schema/api.json` byte-identical to fbdee05, both unpatched sha256 `6443cee2…` and patched sha256 `2b51772c…`). No Swift changes, no schema regen. Overlap check: upstream touched only crates/inbound, crates/proxy/anytls, tests, docs — none of the patch files. Tailscale note unchanged: the core builds `concord-tsnet` but the Go library is NOT built or packaged by the iOS workflow — `type: tailscale` nodes stay unusable on iOS until the Go-lib follow-up (see HANDOFF.md). Verification this round: real sequential `git apply` 01–11 on a fresh cc0aa10 worktree (all clean), host cargo check -p concord-api -p concord-ffi -p concord-engine -p concord-tun -p concord-dns PASS in 2m 26s (only pre-existing warnings; 2 in concord-dns + future-incompat note for proc-macro-error2), plus a second fresh worktree round-trip producing a byte-identical tree (tree hash `1b26767cf1f4933c00fb8a89099aace0ba25ebf7` in both) — see ~/workspace/scratch/v0.2.217/. NOTE: the CI run on the 217 push builds against the OLD UPSTREAM_REF fbdee05; UPSTREAM_REF must be updated to cc0aa10 via the browser web UI after the push lands, and the ios-core-check run after that update is the first real compile of the new core.
  Rebased again 2026-11-29 to `969212c`: 32 commits since f212426 — inbound-server features (REALITY on VLESS/VMess/Trojan listeners 81cd63b + ClientHello mirror 33d3168 + handshake finish 31cba66 + fallback/limits c1690e7; Snell v1–v6 listeners c0a6922; hysteria2-realm rendezvous API 55d9004 + Gecko obfuscation/realm NAT traversal 70435b9; simple-obfs on SS listeners 5104202; ss-option on trojan listeners 686dcd9), QUIC/Hysteria/TUN fixes (Hysteria port-hop socket rotation 057bbfa; Hysteria2 dead-connection redial ce23f21; Brutal RTT reset on migration f5b7fea; per-connection congestion switch 5f1b98f; QUIC congestion alignment df4ceb9; NaiveProxy whole-stream read 7a482c4; split H2 close 768dd8c + in-flight frame ownership 969212c; delay-probe cap 99c90bc; TUN tunables aligned to sing-tun 0b48806), rule stats + disable (9ea984c, 0cd9a18), MITM script storage framed format + standalone group-selection persistence (74fdf2b), store-fake-ip framed append log (9b15a9f), non-hot-path limits/timeouts (f37ae0b, c012a5f), failed-dial delta + DNS port release (c936ce7), docs ×2, tests ×2, refactors ×2. Patch 02 REWORKED — one hunk: the `crates/api/src/lib.rs` export hunk (upstream 9ea984c changed `pub use concord_engine::ControllerCors;` to `pub use concord_engine::{ControllerCors, RuleView};`, so the `pub use channels::PacketChannels;` insertion is re-anchored on the new line; index lines updated to the 969212c blobs `5b41ec5..69f4e78`). The two hunks the watch report expected to fail — `crates/api/Cargo.toml:19` and `crates/engine/src/engine/tun.rs:105` — did NOT fail: both files are byte-identical between f212426 and 969212c (blobs `4a191e9`/`f9f31cd` at both pins, verified via `git rev-parse`). Patch 04 REWORKED — one hunk: the `vendor/PATCHES.md` table hunk (upstream added 4 h3 rows above the table region and reworded the h2 split-I/O row's route text and the quinn `MAX_TRANSMIT_DATAGRAMS` row; the nix row now follows the two mio rows at the new position `@@ -48,6 +48,7 @@`; the `## nix-0.31.3-ios` section hunk re-anchored at `@@ -222,6 +223,18 @@`; index lines updated to the 969212c blobs `bb1e9a4..54e656b`). The root `Cargo.toml` hunk the watch flagged applies as-is (byte-identical between pins, blob `627fb60`). Patches 01, 03, 05, 06, 07, 08, 09, 10 apply clean with no rework. API unchanged (72 methods, $defs 210 — `schema/api.json` byte-identical to f212426, sha256 `6443cee2…`; the patched tree's api.json still has 72 methods / $defs 210). Tailscale note unchanged: the core builds `concord-tsnet` but the Go library is NOT built or packaged by the iOS workflow — `type: tailscale` nodes stay unusable on iOS until the Go-lib follow-up (see HANDOFF.md). Verification this round: real sequential `git apply` 01–10 on a fresh 969212c worktree (02/04 via `--reject` + manual merge of the single failing hunk each, then committed per patch), plus a SECOND fresh 969212c worktree applying the regenerated 02/04 patch files with the other 8 unchanged — all 10 clean, and both worktrees' final trees are byte-identical (tree hash `c7b93776db1e56242267184a74b20db965741966`). `git diff --check` on the patched tree flags only pre-existing trailing whitespace inside the vendored nix files (carried verbatim by patch 04). No local `cargo check` was run — the runtime flags git/build operations inside the upstream checkout for execution risk, and the d9abaad rebase set the precedent: the ios-core-check CI run is the first real compile (see the d9abaad note). Worktrees: `~/workspace/scratch/rebase-969212c/worktree` (manual-merge tree) and `~/workspace/scratch/rebase-969212c/verify-worktree` (regenerated-patch tree).
  Rebased again 2026-11-30 to `2c4459b` (v0.2.195): 10 commits since 0a3bd24 — mesh/Tailscale layer (0592809, 106 files), 6 inbound-server feats (JLS/VLESS-encryption/ECH/ShadowQUIC/xhttp), QUIC send window (317a54c), home-dir guard (0846b3a), Linux THP (2b4b31c), 32-bit Android build fix (2c4459b). Patch 08 REWORKED — one hunk: the dialer.rs hunk (upstream 0592809 rewrote dialer.rs:222 — quic_socket moved, tunnel() gained a dialer arg; adapted to the new context, same stat 3 files +44/-16). Patches 01–07, 09, 10 apply clean; 02/04 clean as-is (the watch's expected failures did NOT materialize — sixth time). API unchanged (72 methods). Verification: real sequential git apply 01–10 on 2c4459b, verified twice (full reset + re-apply), plus host cargo check (concord-dns + concord-mesh) PASS.
  Rebased again 2026-12-01 to `c973d57` (v0.2.206): 9 commits since 2c4459b — curve25519-dalek 5.1.0 security fix (705597e, removes x25519-dalek), Tailscale inbound C ring + CTS ABI v6 (6fd62cc), shared Shadowsocks UDP codec (bfb704f), AWS-LC for mieru PBKDF2 / OpenVPN HMAC / TLS SHA-256 (92d4ac2) and VLESS X25519 (1475e12), shared v2ray helpers + unified VMess AEAD header codec (c867ef8), typed VMess/VLESS UDP modes and stream state machines (c973d57); Windows-only home-owner fix (2e69ad7) and docs (8062536). All 11 patches apply clean with NO rework — the watch's expected failures at patch 02 and patch 04 did NOT materialize (seventh time); patch files are byte-identical to the 2c4459b versions. API unchanged (72 methods, $defs 210 — `schema/api.json` byte-identical to 2c4459b, both unpatched and patched). No Swift changes, no schema regen. Overlap check: upstream touched Cargo.toml (x25519-dalek removal, deps region), crates/engine/src/engine.rs (Windows-gated init guard) and Cargo.lock (cargo-regenerated, not a patch) — all benign, different regions from the patch hunks. Tailscale note unchanged: the core builds `concord-tsnet` but the Go library is NOT built or packaged by the iOS workflow — `type: tailscale` nodes stay unusable on iOS until the Go-lib follow-up (see HANDOFF.md). Verification this round: real sequential `git apply` 01–11 on a fresh c973d57 worktree (all clean), `git diff --check` clean, host cargo check -p concord-api -p concord-ffi -p concord-engine -p concord-tun -p concord-dns PASS in 4m 24s (only pre-existing warnings; libclang-dev installed on the VM for the boring-sys bindgen step), plus a second fresh worktree round-trip producing a byte-identical tree — see ~/workspace/scratch/v0.2.206/REBASE-LOG.md. NOTE: the CI run on the 206 push builds against the OLD UPSTREAM_REF 2c4459b; UPSTREAM_REF must be updated to c973d57 via the browser web UI after the push lands, and the ios-core-check run after that update is the first real compile of the new core.
  Rebased again 2026-12-01 to `fbdee05` (v0.2.213): 1 commit since c973d57 — REALITY SessionID auth unification + ServerHelloView parsing + typed ClientHello handshake states (fbdee05, crates/tls only, 23 files, +2,828/−542). All 11 patches apply clean with NO rework — the watch's expected failures at patch 02 and patch 04 did NOT materialize (eighth time); patch files are byte-identical to the c973d57 versions. API unchanged (72 methods, $defs 210 — `schema/api.json` byte-identical to c973d57, both unpatched sha256 `6443cee2…` and patched sha256 `2b51772c…`). No Swift changes, no schema regen. Overlap check: upstream touched only crates/tls + .agents/reference-choices.md + xtask/ratchets.txt — none of the patch files. Tailscale note unchanged: the core builds `concord-tsnet` but the Go library is NOT built or packaged by the iOS workflow — `type: tailscale` nodes stay unusable on iOS until the Go-lib follow-up (see HANDOFF.md). Verification this round: real sequential `git apply` 01–11 on a fresh fbdee05 worktree (all clean), `git diff --check` flags only pre-existing trailing whitespace inside the vendored nix files (carried verbatim by patch 04), host cargo check -p concord-api -p concord-ffi -p concord-engine -p concord-tun -p concord-dns PASS in 2m 23s (only pre-existing warnings; 2 in concord-dns + future-incompat note for proc-macro-error2), plus a second fresh worktree round-trip producing a byte-identical tree (tree hash `1d4c73d7223b4cacc544c718f02cb544b29e7f8b` in both) — see ~/workspace/scratch/v0.2.213/. NOTE: the CI run on the 213 push builds against the OLD UPSTREAM_REF c973d57; UPSTREAM_REF must be updated to fbdee05 via the browser web UI after the push lands, and the ios-core-check run after that update is the first real compile of the new core.
  Rebased again 2026-11-29 to `f212426` (v0.2.173): 10 commits since bd0feab — Tailscale ×3 (d8138c2, 1bfaad9, 712de82), ShadowTLS v1/v2/v3 server (791723d, listeners only), naive H3 tunnels (3b4f317), REALITY server auth + handshake refactor (4d9b04f, 0986881), UDP-over-TCP loop fix + IP-CIDR unification (f212426), bench ×2 (25769fd, b786bc9). All 10 patches apply clean with NO rework — the watch report's expected failures at patch 02 (`crates/api/Cargo.toml:19`, `crates/api/src/lib.rs:11`, `engine/tun.rs:105`) and patch 04 (`Cargo.toml:32`, `vendor/PATCHES.md:32`) did NOT materialize (fifth time; the three patch-02 files are byte-identical between bd0feab and f212426, blobs `4a191e9`/`50f678f`/`f9f31cd` at both pins, verified via the GitHub contents API; 3b4f317's new h3 rows sit above the h2 rows in `vendor/PATCHES.md`, outside patch 04's hunk context). API unchanged (72 methods, $defs 210 — `schema/api.json` byte-identical to bd0feab). Tailscale note unchanged: the core builds `concord-tsnet` but the Go library is NOT built or packaged by the iOS workflow — `type: tailscale` nodes stay unusable on iOS until the Go-lib follow-up (see HANDOFF.md). Verification this round: real sequential `git apply` 01–10 on a fresh f212426 tarball tree (all clean) + both local `cargo check` runs (iOS target + host) PASS (only pre-existing upstream warnings) — see HANDOFF.md.
  Rebased again 2026-11-28 to `bd0feab` (v0.2.163): 2 commits since d9abaad — naive H2 fingerprint alignment (fa70f1d), RustCrypto 2026 deps upgrade (bd0feab). Patch 04 REWORKED — one hunk: the `vendor/PATCHES.md` table hunk (upstream added 4 h2 rows inside the hunk's context; the rows are now context lines). The `Cargo.toml` exclude/`[patch.crates-io]` hunks, the `## nix-0.31.3-ios` section hunk and the `UPSTREAM.sha256` hunk apply as-is; index lines updated to the bd0feab blobs (Cargo.toml `0443af2..a17e59b`, PATCHES.md `79b89a3..e248cf1`, UPSTREAM.sha256 `62b6cbe..74ffe9c` — the old UPSTREAM.sha256 index line was stale since an earlier pin; `git apply` does not verify index lines). Patches 01, 02, 03, 05, 06, 07, 08, 09, 10 apply clean with no rework; patch 02 applies clean too — the watch report's expected failures at `crates/api/Cargo.toml:19`, `crates/api/src/lib.rs:11`, `engine/tun.rs:105` did NOT materialize (fourth time; the three files are byte-identical between d9abaad and bd0feab, blobs `4a191e9`/`50f678f`/`f9f31cd` at both pins). API unchanged (72 methods, $defs 210 — `schema/api.json` byte-identical to d9abaad). Tailscale note unchanged: the core builds `concord-tsnet` but the Go library is NOT built or packaged by the iOS workflow — `type: tailscale` nodes stay unusable on iOS until the Go-lib follow-up (see HANDOFF.md). Verification this round: real sequential `git apply` 01–10 on a fresh bd0feab tarball tree (all clean) + both local `cargo check` runs (iOS target + host) PASS (only pre-existing upstream warnings) — see HANDOFF.md.
  Rebased again 2026-11-28 to `d9abaad` (v0.2.162): 32 commits since faaadad, all 2026-11-28 —
  naive outbound (1d24023), Tailscale outbound via Go tsnet lib (3ac8976 + c995c82 + d9abaad),
  tuic/hy2/anytls listeners (6bc4606), sing-mux/Mux.Cool on listeners (ec2e1db), TLS record-layer
  split + VLESS Vision (6dec412, 1441806), hy2 masquerade (de82aea), MITM signing-pool 15 s
  deadline fix (e3fee8f), URL-REGEX perf trio (b54971a/d10b767/6100d36), DNS/TUN perf (0dc5608),
  group-refresh perf (4ffbb75), h2 perf/fixes (76a0baf/4bd551e/1716e8e/9b1084d/9c2117f),
  rand 0.10 + base64 0.23. Patches 01, 03, 05, 06, 07, 08, 09, 10 apply clean with no
  rework; patch 02 applies clean too — the watch report's expected failures at
  `crates/api/Cargo.toml:19`, `crates/api/src/lib.rs:11`, `engine/tun.rs:105` did NOT
  materialize (third time; the `/// StopTun.` doc line the report claimed the tun.rs hunk
  anchored on exists in NEITHER faaadad's nor d9abaad's `tun.rs`, and the three files are
  byte-identical between the pins). Patch 04 REWORKED — two hunks: the root `Cargo.toml`
  workspace `exclude` line (upstream added `"vendor/h3-quinn"` in 4d0c3b7, so the removed
  line no longer matches; the nix entry keeps its alphabetical spot after `vendor/mio`)
  and the `vendor/PATCHES.md` table hunk (upstream inserted the h2 `poll_drained` row
  between the h2 split-I/O row and the mio rows, inside the hunk's context; the row is
  now a context line). The `[patch.crates-io]` hunk, the `## nix-0.31.3-ios` section hunk
  and the `UPSTREAM.sha256` hunk apply as-is; vendored nix copy unchanged. API unchanged
  (72 methods, $defs 210, identical method-name sets; `config.general` gains the `fellBack`
  boolean and a new `nodeLogin` core event — both optional for the Swift side, see the
  d9abaad note on patch 02). Tailscale note: the core now builds the `concord-tsnet`
  crate, but the Go library it loads at runtime is NOT built or packaged by the iOS
  workflow — `type: tailscale` nodes stay unusable on iOS until a separate Go-lib
  build+package follow-up lands (see HANDOFF.md). Verification this round was by
  blob-hash comparison + a pure-text mini `git apply` simulator over the pristine
  d9abaad files (all 10 patches PASS); `git apply --check` and the cargo checks were
  NOT run locally — the runtime flagged git/build operations inside the upstream
  checkout for execution risk, so the parent must get the user's go-ahead and run
  them, with the ios-core-check CI run as the first real compile (see HANDOFF.md).
- **Produced from:** the rebase tree at `/home/hatch/workspace/scratch/v0.2.142/regen` (fresh clone at
  `382aeab`, the 10 patches below applied in order), rebased
  2026-11-27 from the previous pin `78e16c10550b87d43aec203fd828241215ddc8b0`.
  Verified: the 10 patches apply to a fresh clone at `382aeab`
  with zero rejects (see the "Rebase to 382aeab" section). The local inspection copy at `../upstream/` (branch `ios-port`)
  still points at the old pin until it is refreshed; the patches in this
  directory are the authority for the new pin.
  Rebased again 2026-11-27 to `debef6e` (v0.2.149): all 10 patches
  apply clean with no rework, API unchanged (72 methods).
- **Apply order:** `01`, then `02`, then `03`, then `04`, then `05`, then `06`, then `07`, then `08`, then `09`, then `10` (filenames sort in order). The OLD patch `09` (driver-coop-budget) was removed in this rebase: its content (`2e2cc02`) is now in the core. A NEW patch `09` (ios-resident-memory) was added in v0.2.134; the number was reused because the slot was free. Patch `10` (controller /services route) was added in v0.2.135.

## The patches

| # | File | What it does |
|---|---|---|
| `01-bins-ios.patch` | `bins/ios/*` (new), `Cargo.toml` | New iOS cdylib crate mirroring `bins/android`: `crate-type = ["cdylib", "rlib"]`, lib name `concord_ios`, `concord_start()` with no thread hook, `Core` with `EngineConfig { android: false }` and capabilities `["tun.inherited", "tun.channel"]`, an `IosPlatform` with no host callbacks (`protect` is a no-op `true`, `find_owner` is `None`), the Option A `SOCK_DGRAM` socketpair bridge (`concord_ios_bridge_open/close`), and the hand-written C header `concord_ios.h`. Also adds `"bins/ios"` to the workspace members. Builds the FULL upstream workspace — no feature trimming (see below). **Rebase note (5f1d090):** upstream refactored `Hub` to hold the `Server<Control>` instead of a separate `Control`, so `Hub::new` now takes 2 arguments `(handle, server)`; `core.rs` drops the third argument. **Rebase note (01d7a13):** no changes — patch content identical to the 5f1d090 version. **Rebase note (73d6530):** no changes — patch content identical to the 01d7a13 version. **Rebase note (4e3f9db):** no content changes — only the workspace-members hunk shifted by one line (upstream added `crates/quic` above `bins/ios`). **Rebase note (165154c):** no content changes — only the index hash shifted (upstream added `boring-sys` to the workspace deps and a `[profile.dev.package.boring-sys]` section in a region away from this patch's hunks). **Rebase note (382aeab): REWORKED** — `f74d2b9` changed `concord_controller::serve(control)` to `serve(control, stop: CancellationToken)` (it now returns once `stop` is cancelled and every session has ended), so `core.rs` would not compile (E0061, caught by the local host `cargo check` — the 78e16c1 rebase never re-ran it). iOS mirrors Android (`bins/android/src/core.rs`): pass a fresh `CancellationToken::new()` that is never cancelled (the Core lives for the process lifetime; shutdown goes through the engine/FFI path), plus `tokio-util = { workspace = true }` in `bins/ios/Cargo.toml`. |
| `02-packet-channel.patch` | `crates/tun/src/channel.rs` (new), `crates/tun/src/{lib,runner}.rs`, `crates/proto/src/types/live.rs`, `schema/api.json`, `crates/api/src/{channels.rs (new),lib.rs,control.rs,control/tun.rs}`, `crates/api/Cargo.toml`, `crates/engine/src/engine/tun.rs`, `crates/ffi/src/{abi,hub,lib}.rs` | Option B (correct fix): promotes the `FakeDevice` pattern of `crates/tun/src/testing.rs` to a production channel device; adds `DeviceSource::Channel` and `TunSource::channel` (`{"kind": "channel", "handle": …}`); a `PacketChannels` registry in `crates/api`; `Engine::start_channel_tun`; and the `concord_packet_channel_open/write/read/close` FFI. The iOS host pumps `packetFlow` packets through the channel — no file descriptor involved. **Rebase note (5f1d090):** upstream REMOVED the `TunSource::channel` variant (`crates/proto/src/types/live.rs`), so this patch now re-adds it (with a doc comment marking it as the iOS packet-channel variant) and re-adds the `TunSource::Channel { handle }` arm in `tun.start` (`crates/api/src/control.rs`). `Hub` no longer holds a `Control`, so the four `packet_channel_*` methods go through `self.server.service().packet_channels()` instead of `self.control.packet_channels()`, and the `pub use channels::PacketChannels;` export in `crates/api/src/lib.rs` sits after the new `pub use concord_engine::ControllerCors;`. The tun-side `channel.rs` / `runner.rs` / `lib.rs` hunks applied cleanly. **Rebase note (01d7a13):** no content changes — the patch applied cleanly despite the watch report flagging it: upstream `b3744f7` only added a Linux/Android-gated `pub mod provision;` to `crates/tun/src/lib.rs` and moved `rtnetlink` under the combined linux/android target section of `crates/tun/Cargo.toml` (no iOS effect); `702bac2` / `5e353de` touched `crates/api/src/control.rs` and `schema/api.json` in regions away from the patch hunks, so only the hunk line numbers shifted. The `TunSource::Channel` variant, the `tun.start` arm, and the `concord_packet_channel_open` / `concord_packet_write` / `concord_packet_read` / `concord_packet_channel_close` FFI are unchanged. **Rebase note (73d6530): REWORKED** — upstream split the control surface by domain (`9fd36ab`: `crates/api/src/control.rs` became a thin `Control` struct plus `control/{config,lifecycle,mitm,network,profile,provider,proxy,tun}.rs`) and split `crates/engine/src/engine.rs` into child modules (`232e3a8`), and dropped `VpnTunRequest`. The `TunSource::Channel { handle }` arm in `tun.start` therefore moved from `control.rs` to the new `crates/api/src/control/tun.rs`, next to the `Inherited` arm it mirrors: it takes the device with `self.packet_channels().take_device(handle)` and calls `engine.start_channel_tun(device, InheritedTun { mtu, address, dns, congestion_controller })`, mapping errors with `tun_error` (the old arm built a JSON options string into the now-removed `VpnTunRequest` and checked a `bool`). `Engine::start_channel_tun` moved from `engine.rs` to the new `crates/engine/src/engine/tun.rs`, next to `start_inherited_tun`: it now takes `(ChannelDevice, InheritedTun)` and returns `Result<(), TunStartError>` (was `(ChannelDevice, VpnTunRequest) -> bool`), using `vpn_options(&tun)?` + `start_runner(..., DeviceSource::Channel(device), ...).await?` exactly like `start_inherited_tun` uses `DeviceSource::Adopt(fd)`; the `stack` field is no longer passed (`InheritedTun` has none — the `Inherited` arm ignores `params.stack` too). The `channels` field / init / `packet_channels()` accessor are still added to `Control` in `control.rs`; the import is now ungated (the old patch had it under `#[cfg(unix)]`, a latent inconsistency — the field is ungated and the FFI calls it on all platforms, and `channel.rs` itself has no cfg gates). Everything else in the patch is unchanged (`channels.rs`, `lib.rs`, `Cargo.toml`, `ffi` `abi`/`hub`/`lib`, `proto` `live.rs`, tun `channel.rs`/`runner.rs`/`lib.rs`, `api.json`). **Rebase note (4e3f9db): REWORKED** — upstream split `TunRunner::start`'s tail into `start_with` taking `TunDeps` (`0192321`, `6c459a2`): `platform_backend` now takes `&deps.tasks`, and `start_runner` gained a `tasks` parameter, so `start_with_device` calls `platform_backend(&deps.tasks)` and `start_with(options, device, platform, deps, dns)`, and `start_channel_tun` passes `self.shared.proxy_tasks.tasks()` to `start_runner` like `start_inherited_tun` does. The per-arm `start` shape (needed because `ChannelDevice` is not a `TunDevice`) and everything else in the patch are unchanged. **Rebase note (165154c):** no content changes — only the index hash and one hunk line number shifted (upstream's `api.json` grew by the `mitm.readModule` method in a region away from this patch's hunks). The watch report's expected failure at `crates/tun/src/runner.rs:135` did NOT materialize: the patch applies cleanly at `165154c`, as it does at `145c9e7`. **Rebase note (0c9788f):** no content changes — only hunk line numbers shifted (`live.rs` 299 → 410 and 311 → 422, `api.json` 4370 → 4624; upstream added ~111 lines above the `TunSource` hunk and 254 lines above the `api.json` hunk). The watch report's expected manual merge at `api.json` / `live.rs` did NOT materialize: the 721-line `api.json` growth (`mitm.query` + new connection fields) and the 131-line `live.rs` growth are all in regions away from the patch hunks, so the patch applies cleanly at `0c9788f`, as it does at `4db36a4`. **Rebase note (78e16c1):** REWORKED — upstream inserted `pub use concord_common::options::is_tun_stack;` in `crates/api/src/lib.rs`, so the `pub use channels::PacketChannels;` hunk needed a one-line context fix; every other hunk applies cleanly (the two hunks the watch flagged — `crates/api/Cargo.toml`, `crates/engine/src/engine/tun.rs` — apply as-is). **Rebase note (382aeab): REWORKED** — `crates/api/Cargo.toml`: `f74d2b9` inserted `tokio-util` between `tokio` and `futures-util`, breaking the after-context; re-anchored with `tokio-util` as a context line. `crates/api/src/lib.rs`: `5fff3e4` deleted the `is_tun_stack` export (and the `concord_common::sync` re-export is gone); `f74d2b9` added `pub use concord_engine::ControllerCors;` in the same region; re-anchored `mod channels;` / `pub use channels::PacketChannels;` against the new context. The `engine/tun.rs` hunk the watch flagged applies as-is. **Rebase note (faaadad):** no rework needed — the watch report's expected failures at `crates/api/Cargo.toml:19`, `crates/api/src/lib.rs:11` and `engine/tun.rs:105` did NOT materialize; the patch applies cleanly at faaadad, as it did at 382aeab. **Rebase note (d9abaad):** no rework needed — the same three expected failures did NOT materialize a third time: the three files are byte-identical between faaadad and d9abaad (blob SHAs `4a191e9` / `50f678f` / `f9f31cd` at both pins), and the claimed `/// StopTun.` anchor line exists in neither pin's `tun.rs`. The other hunks apply clean too: upstream's only changes to patch-02 files are the `NodeLogin` variant added to `CoreEvent` in `live.rs` (~line 476, ~50 lines below the `TunSource` hunk) and the `fellBack` field + `nodeLogin` event in `api.json` (changed regions at lines ~1832 and ~4168, both above the `TunSource` hunk at ~4596, so it only shifts). Swift impact of the API additions: none required — `ConcordGeneralState` gains an optional `fellBack` (a hint could be added later; see HANDOFF.md — left OUT of this rebase as it needs multi-file + layout work), and the new `nodeLogin` event decodes fine through the flat `ConcordCoreEvent` struct (`type` is a plain string). **Rebase note (bd0feab):** no rework needed — the same three expected failures did NOT materialize a fourth time: the three files are byte-identical between d9abaad and bd0feab (blob SHAs `4a191e9` / `50f678f` / `f9f31cd` at both pins), and `schema/api.json` is byte-identical to d9abaad (72 methods, $defs 210). **Rebase note (f212426):** no rework needed — the same three expected failures did NOT materialize a fifth time: the three files are byte-identical between bd0feab and f212426 (blob SHAs `4a191e9`/`50f678f`/`f9f31cd` at both pins, verified via the GitHub contents API), and `schema/api.json` is byte-identical to bd0feab (72 methods, $defs 210). |
| `03-tun-wrap-ios-fix.patch` | `crates/tun/src/device/mod.rs` | Prerequisite for ANY iOS build: `TunDevice::wrap` calls `inner.name()` / `inner.if_index()`, which do not exist on the generic unix `DeviceImpl` used on iOS (`vendor/tun-rs`), so `concord-tun` does not compile for `aarch64-apple-ios` as-is. Cfg-gates the lookup to the targets that have it; iOS/illumos get the empty name / `None` index the Android path already uses. Needed by Option A too, not just Option B. **Rebase note (01d7a13):** no changes — patch content identical to the 5f1d090 version. **Rebase note (73d6530):** no changes — patch content identical to the 01d7a13 version. **Rebase note (4e3f9db):** no changes — only the hunk line number shifted (332 → 331). |
| `04-nix-ios-fix.patch` | `vendor/nix-0.31.3-ios/*` (new, 127 files), `Cargo.toml`, `vendor/PATCHES.md`, `vendor/UPSTREAM.sha256` | Vendors nix 0.31.3 and gates its macOS-only utun/kern-control items to macOS. nix gates `KextControl` / `UtunIfname` on `apple_targets` (any of iOS/macOS/watchOS/tvOS/visionOS), but libc defines `SYSPROTO_CONTROL` / `UTUN_OPT_IFNAME` only on macOS, so nix fails for `aarch64-apple-ios` with E0425 (run #2 of `ios-core-check`, log lines 819-843). The chain: `concord-proxy` (WireGuard stack) → `gotatun` 0.10.2 → its unix `nix` dependency with `net`/`socket` features. `GetCString` (only used by `UtunIfname`) is gated the same way, or nix's `#![deny(unused)]` fails the build. Follows upstream's own vendoring discipline: `[patch.crates-io]` entry, `vendor/PATCHES.md` section + table row, `UPSTREAM.sha256` manifest (validated by `cargo test -p xtask vendor_patches`). No workflow change needed: the patch carries the whole vendored copy, so the runner just applies patches and builds. **Rebase note (5f1d090):** upstream added `vendor/h3` (new vendored crate), so the workspace `exclude` list, the `[patch.crates-io]` section, `vendor/PATCHES.md` table and `vendor/UPSTREAM.sha256` all shifted; the patch hunks were re-based onto the new line numbers. The vendored nix copy itself is unchanged (124/126 `UPSTREAM.sha256` hashes verify against the vendored files; the 2 mismatches are exactly the two intentionally modified files `src/sys/socket/mod.rs` and `src/sys/socket/sockopt.rs`, whose hashes record the pristine archive). **Rebase note (01d7a13):** no changes — patch content identical to the 5f1d090 version. **Rebase note (73d6530):** no changes — patch content identical to the 01d7a13 version. **Rebase note (4e3f9db):** no content changes — the vendored nix copy is unchanged; only hunk line numbers shifted (upstream added `crates/quic` and edited `vendor/PATCHES.md` in a region away from this patch's hunks). **Rebase note (165154c):** no content changes — only the index hash and one hunk line number shifted (upstream added lines above the `Cargo.toml` hunk). **Rebase note (0c9788f):** no content changes — only one hunk line number shifted (`Cargo.toml` 304 → 302, because upstream dropped the `aes-cfb` / `cfb-mode` workspace deps in a region away from this patch's hunks); the vendored nix copy is unchanged. **Rebase note (78e16c1):** REWORKED — upstream vendored `gotatun` + `tokio`, so the `Cargo.toml` workspace `exclude` line, the `[patch.crates-io]` section and the `vendor/PATCHES.md` table row all needed mechanical context updates; the vendored nix copy itself is unchanged (the 127 files, the `## nix-0.31.3-ios` section and the `UPSTREAM.sha256` hunks apply as-is). **Rebase note (382aeab):** no rework needed — the watch report's expected failures at root `Cargo.toml:32` and `vendor/PATCHES.md:32` did not materialize; the `a8950b3` tokio `yield_now` rows are upstream content already in `vendor/PATCHES.md` at the pin. **Rebase note (faaadad): REWORKED** — `vendor/PATCHES.md` table hunk only: upstream added the h2 split-I/O row (69423a8) and the mio epoll_pwait2 row (a88d546) since debef6e, so the nix-row insertion context shifted; the nix row now follows both mio rows. The `Cargo.toml` gotatun-exclusion hunk the watch flagged applies as-is; vendored nix copy unchanged (124/126 `UPSTREAM.sha256` hashes verify; the 2 mismatches are exactly the two intentionally modified files). **Rebase note (d9abaad): REWORKED** — two hunks: (1) root `Cargo.toml` workspace `exclude` line — upstream added `"vendor/h3-quinn"` (4d0c3b7), so the old removed line no longer matches; reworked to the d9abaad line with the nix entry kept after `vendor/mio`; (2) `vendor/PATCHES.md` table hunk — upstream inserted the h2 `SendStream::poll_drained` row between the h2 split-I/O row and the mio rows, inside the hunk's context run, so the row is now a context line (`@@ -37,9 +37,10 @@`). The `[patch.crates-io]` hunk, the `## nix-0.31.3-ios` section hunk and the `UPSTREAM.sha256` hunk apply as-is (their context lines are byte-identical at d9abaad; upstream's h3-quinn `UPSTREAM.sha256` additions sit below the hunk). The `index` lines of the two reworked hunks were updated to the d9abaad pre-image blobs (`40e09fb` / `2fbed4a`) and the computed post-image blobs (`c1c6926` / `3364128`). Vendored nix copy unchanged. **Rebase note (bd0feab): REWORKED** — one hunk: the `vendor/PATCHES.md` table hunk (upstream added 4 h2 rows — Request priority / Huffman-only-when-shorter / `index_pseudo_headers` / `send_reset_padded` — between the `poll_drained` row and the mio rows, inside the hunk's context; the rows are now context lines, `@@ -37,13 +37,14 @@`). The `Cargo.toml` hunks apply as-is (bd0feab's `Cargo.toml` changes are in the workspace deps section only, lines ~118–150); the `## nix-0.31.3-ios` section hunk and the `UPSTREAM.sha256` hunk apply as-is. Index lines updated to bd0feab blobs (`0443af2..a17e59b` / `79b89a3..e248cf1` / `62b6cbe..74ffe9c`). Vendored nix copy unchanged. **Rebase note (f212426):** no rework needed — the watch report's expected failures at root `Cargo.toml:32` and `vendor/PATCHES.md:32` did NOT materialize: 3b4f317's new h3 rows (QPACK Huffman-only-when-shorter, `open_qpack_streams`/`grease_control_only`/`priority_update`, `poll_acked`) sit above the h2 rows in the table, outside patch 04's hunk context, and the `Cargo.toml` exclude line is unchanged since d9abaad. Vendored nix copy unchanged. |
| `05-rquickjs-ios-fix.patch` | `crates/mitm/Cargo.toml` | Enables the `bindgen` feature of `rquickjs` for `target_os = "ios"`, mirroring the Android block in the same file. `rquickjs-sys` 0.14.0 ships pre-generated bindings for darwin/linux/windows/wasm only — there is no `bindings/aarch64-apple-ios.rs`, so the build fails in `src/lib.rs:19` (`include!(concat!("bindings/", bindings_env!("TARGET"), ".rs"))`) with "couldn't find file .../aarch64-apple-ios.rs" (run #4 of `ios-core-check`, log lines 920-930). With `bindgen` on, `rquickjs-sys/build.rs` generates the bindings at build time from `quickjs.bind.h`. The chain: `concord-ios` → `concord-engine` (default `mitm`) → `concord-mitm` (default `script`) → `rquickjs` 0.14, used by the MITM script engine (`crates/mitm/src/quickjs/`, `mitm.runScript`). No vendoring: bindgen finds Xcode's libclang itself — `clang-sys` 1.9.1 (the locked version) searches `xcode-select --print-path`/Toolchains/`XcodeDefault.xctoolchain/usr/lib` and the hardcoded `/Applications/Xcode.app/...` path, and the workflow already selects that Xcode — so no `LIBCLANG_PATH` is needed. **Workflow change still needed (one line, in the "Build Concord staticlib" step of both `ios-core-check.yml` and `ios.yml`):** `export BINDGEN_EXTRA_CLANG_ARGS_aarch64_apple_ios="--sysroot=$(xcrun --sdk iphoneos --show-sdk-path) --target=arm64-apple-ios"` so bindgen parses against the iOS SDK headers instead of the macOS SDK (same mechanism upstream CI uses for Android: `BINDGEN_EXTRA_CLANG_ARGS_aarch64_linux_android` in `ci.yaml`). Verified locally: `cargo tree --target aarch64-apple-ios -p concord-mitm -e features -i rquickjs-sys` shows `bindgen` enabled, and with a local libclang the build script ran bindgen and wrote a 2,334-line `bindings.rs` for `arm64-apple-ios` that is identical to the bundled `aarch64-apple-darwin.rs` except for one typedef alias (`size_t` vs `__darwin_size_t` — a header-stub artifact, not a real difference); the build then stops only at `cc-rs` needing `xcrun` for the iOS SDK, which exists only on the runner. **Rebase note (01d7a13):** no changes — patch content identical to the 5f1d090 version. **Rebase note (73d6530):** no changes — patch content identical to the 01d7a13 version. **Rebase note (4e3f9db):** no changes — only the hunk line number shifted (58 → 60). |
| `06-tun-devicebuilder-ios-fix.patch` | `crates/tun/src/device/mod.rs` | Gates `TunDevice::create` / `build` off iOS and adds an iOS `create` stub returning `Unsupported`, mirroring the Android stub. Root cause: tun-rs 2.8.16 compiles its `builder` module only for windows/linux/macos/freebsd/openbsd/netbsd/illumos (`vendor/tun-rs/src/lib.rs`), so `tun_rs::DeviceBuilder::new()` in `build` fails for `aarch64-apple-ios` with E0433 (run #8 of `ios-core-check`, 2026-11-16 15:01). iOS never creates a device anyway: the NetworkExtension owns the interface and the core gets packets through the packet channel (patch 02) or an adopted descriptor (`AsyncDevice::from_fd`, which tun-rs DOES export on iOS via its generic unix `DeviceImpl`). No vendoring: this touches Concord's own code, not tun-rs. Verified locally: `cargo check -p concord-tun --target aarch64-apple-ios` passes, `cargo check -p concord-tun --target x86_64-apple-darwin` passes (no macOS regression), and patches 01–06 applied to a fresh clone at 5f1d090 produce a tree byte-identical to the rebase tree (see below). **Rebase note (01d7a13):** no changes — patch content identical to the 5f1d090 version. **Rebase note (73d6530):** upstream added a `TunDevice::OFFLOADS` const (3 lines) at the top of `impl TunDevice` in `crates/tun/src/device/mod.rs`, so only hunk line numbers/context shifted; the added/removed lines are identical to the 01d7a13 version. **Rebase note (4e3f9db):** no changes — only the hunk line number shifted (319 → 318). |
| `07-sock-cloexec-ios-fix.patch` | `bins/ios/src/bridge.rs` | Drops `SOCK_CLOEXEC` from the `socketpair` call in `concord_ios_bridge_open` on Apple targets (`#[cfg(target_vendor = "apple")]` → plain `SOCK_DGRAM`). Root cause: `libc::SOCK_CLOEXEC` exists on Linux but is not defined in libc for Apple targets, so the `concord-ios` lib fails for `aarch64-apple-ios` with E0425 (`cannot find value 'SOCK_CLOEXEC' in crate 'libc'`, `bins/ios/src/bridge.rs:101`, run #9 of `ios-core-check` attempt 2, 2026-11-17 09:33). This is a bug in our own patch-01 bridge code, not upstream code. The fds stay in-process (one end is adopted by the core, the other is held by the extension), so nothing can leak them into a spawned process anyway. Verified locally: `rustfmt --check` passes; `cargo check -p concord-ios --target aarch64-apple-ios` still stops at `cc-rs` needing `xcrun`/iOS SDK (absent on Linux, present on the runner), so the runner build is the verification for this one. Patches 01–07 applied to a fresh clone at 5f1d090 produce a tree byte-identical to the rebase tree (see below). **Rebase note (01d7a13):** no changes — patch content identical to the 5f1d090 version. **Rebase note (73d6530):** no changes — patch content identical to the 01d7a13 version. **Rebase note (4e3f9db):** no changes — patch content identical to the 73d6530 version. |
| `08-quic-ipv4-fallback.patch` | `crates/dns/src/{dialer,doq,doh3}.rs` | QUIC DNS upstreams (`quic://` DoQ, `h3://` DoH3) try every resolved address: `quic_socket` took only the first IP while `tcp()` iterates all, so a nameserver hostname resolving to IPv6 first never fell back to IPv4 on a network with no IPv6 route. A loop inside `quic_socket` alone would NOT fix it — binding a UDP socket never tests the route (`Sockets::bind_udp` only creates the socket in the peer's family and binds the wildcard), so the bind succeeds for every address and the first one would still be picked. The retry therefore spans the handshake, where the unreachable address actually fails: `quic_socket` becomes the per-address `quic_socket_for`, and `DoqClient::dial` / `Doh3Client::dial` try each resolved address with a full socket + handshake, keeping the last error, exactly like `Connector::tcp`. Verified: applies cleanly to the pristine pinned tree and on top of 01–07 (fresh clone at `4db36a4`, sequential `git apply --check` + apply for 01–08, `git diff --check` clean). **Scope note (v0.2.58):** `quic_socket` serves only the DNS upstreams — proxy QUIC nodes (hysteria2/tuic/shadowquic/xhttp) already fall back over all addresses via `dial_each` (`QuicLink::connect_any`, `crates/net/src/dial.rs`, happy-eyeballs with a 300 ms family head start, and EHOSTUNREACH is not in `no_retry` so it does not abort the dial); only hysteria v1 (`QuicLink::connect`) and MASQUE (`connect_endpoint`) still dial the first address only — deliberate mihomo alignment, not changed here. If the user's failing nodes are hysteria v1, that is a separate follow-up. **Item 7 (anchor-count log) DROPPED:** the only honest call site is `TrustCache::store` (`crates/engine/src/apply.rs:393`), but `TrustStore::len()` forces the `LazyLock` anchors, which synchronously reads the OS trust store on the config-apply path — upstream deliberately made that lazy (`with_system_roots`: "Never waits for the OS store", ~90 ms on macOS) — so a startup log line would change startup behaviour on every platform for a diagnostic aid; dropped, not shipped. **Rebase note (0c9788f): STILL NEEDED, carried forward unchanged** — upstream did NOT fix the `quic_socket` first-IP-only issue: at `0c9788f` it still takes only `first_ip(&ips)` (`crates/dns/src/dialer.rs:262`), and the DNS commits since the old pin (`92ac3c2` lists a client-handed query as the app's; `a20883f` documents the tunnel's single dial and its per-address attempts) do not touch `quic_socket`'s address selection. The patch applies cleanly at `0c9788f`, byte-identical to its `4db36a4` version. |
| ~~09-driver-coop-budget.patch~~ (REMOVED in the 33904fff rebase) | `crates/tun/src/{stack/driver.rs, device/apple.rs}`, `xtask/{tunables.txt, src/tunables/mod.rs}` | Backported upstream `2e2cc02` ("refactor(tun): end a busy driver pass on the cooperative budget instead of a round count", 2026-11-24) onto the pinned `fdea08a` (v0.2.101, phone-heating fix). REMOVED 2026-11-25: `2e2cc02` is now in the core at `33904fff` (driver ends a pass on `has_budget_remaining()`, Apple I/O draws budget in `poll_recv_batch`, `MAX_ROUNDS` gone, tunables ratchet 76) — leaving the patch would fail to apply. Verified in the rebase tree: `MAX_ROUNDS` count 0, `has_budget_remaining()` in `driver.rs`, `poll_proceed` + `made_progress()` in `apple.rs`, 76 tunables entries against the 76 ceiling. |
| `09-ios-resident-memory.patch` | `crates/platform/src/mem.rs` | iOS `resident_memory()` returned 0 always: the `proc_pidinfo` branch was cfg-gated to `target_os = "macos"` only, and iOS (`target_os = "ios"`) matched only the fallback stub returning 0 — so `engine.memory_stats().rss`, the `core.stats` RPC, and the controller's `/memory` stream all reported 0 on iOS, and the app's core-memory display (Dashboard card + memory sheet) could never show a number with the VPN on or off. v3 (current): keeps the macOS branch macOS-only and adds a separate `#[cfg(target_os = "ios")]` branch using Mach `task_info` (`mach_task_basic_info.resident_size`, via `libc::mach_task_self()`), because v2 FAILED CI: `libc::proc_pidinfo` sits inside a `cfg_if target_os = "macos"` block in libc 0.2.191 (pinned in `Cargo.lock`; `src/unix/bsd/apple/mod.rs` ~5458, "Prohibited on iOS/tvOS/watchOS/visionOS"), so the iOS build failed with E0425. Every Mach item used was verified ungated for iOS in the pinned libc 0.2.191 source: `mach_task_basic_info` struct with `resident_size` (mod.rs:1774), `MACH_TASK_BASIC_INFO` = 20 (4245), `MACH_TASK_BASIC_INFO_COUNT` (4547), `task_info()` extern (5333), `task_info_t`/`task_flavor_t` (38/40), `KERN_SUCCESS` (3711), `mach_task_self()` (5452) — the `mod apple` itself is included for all `target_vendor = "apple"` targets (bsd/mod.rs:923). `mach_task_self()` is deprecated in libc (use the `mach2` crate instead) — the branch carries `#[allow(deprecated)]`; concord-platform sets no deny-warnings, so it is warning-only. Also adds `target_os = "ios"` to the fallback stub's exclusion list — without it the ios branch and the stub would BOTH compile on iOS (E0428 duplicate definitions). Verified: applies cleanly to a fresh clone at `33904fff` on top of 01–08 (sequential `git apply --check` + apply), `git diff --check` clean, and exactly one `resident_memory` definition compiles on every target (iOS: Mach task_info; macOS: proc_pidinfo; linux/android: /proc; windows: K32GetProcessMemoryInfo; anything else: 0 stub). Added in v0.2.134 (v2 failed CI, replaced by v3 same version). |
| `10-controller-services-route.patch` | `crates/controller/src/routes.rs` | Adds GET /services to the core's HTTP controller (127.0.0.1:9090): runs the core's own probeServices (crates/api/src/control/proxy.rs:145, via the ControlService trait the controller already uses) pinned to the `proxy` query param, with optional comma-separated `names` and `timeout` (ms) — an empty proxy routes by the rules, empty names runs every check, absent timeout keeps the core's 10 s default (DEFAULT_PROBE_TIMEOUT, concurrency 4, sweep budget 6x, crates/engine/src/probe/services.rs). The answer is the RPC result's own JSON ({"items": [...]}), so the app decodes it with the existing ConcordServiceList. Why: the app-side URLSession probe (v0.2.127, ServiceProbeLocal.swift) routes by the rules instead of pinning, so the 服务状态 sheet sat at 6 项异常 on 130–134 even through a good node; upstream FlClash runs the probe inside the core via core.api.probeServices (lib/common/service_probe.dart checkServices). Verified: applies cleanly to a fresh clone at `33904fff` on top of 01–09 (sequential `git apply --check` + apply in a worktree), `git diff --check` clean, round-trips byte-identical; no other patch touches routes.rs. Added in v0.2.135. **Rebase note (382aeab): REWORKED** — `f74d2b9` replaced the controller's `CancellationToken` `stop` field with a `Tasks` `sessions` field, so the route-insertion hunk's `self.stop.clone()` context became `&self.sessions`; re-anchored on that line, added lines identical. |
| `13-tsnet-ios-static.patch` | `crates/tsnet/{Cargo.toml,build.rs (new),src/lib.rs,src/static_link.rs (new)}` | iOS links the Go Tailscale library as a static archive instead of dlopen: a dynamic library cannot load on iOS outside the signed bundle, and the staged temp-dir copy the dlopen path uses is unsigned code. `static_link.rs` declares the eleven `cts_*` entry points (`go/cts.h` signatures) as ordinary external symbols and resolves them for the existing `bind_with`, so the ABI-version and RX-ring-layout checks still run before any of them; `load()` dispatches to a static `load_static()` on iOS and the unchanged `load_dynamic()` elsewhere, and the dlopen-only pieces (`mod stage`, `candidates`, `bind`, `kept_on_error`, `test-support`, `concord-platform`/`sha2`/`tracing` deps, `Bound::into_library`) are cfg-gated off iOS so the iOS build is warning-free. New `build.rs` fails the build loudly when `libconcord_tsnet.a` is absent (default `target/tsnet-ios/`, or `CONCORD_TSNET_LIB_DIR`), emits the link search + `static=concord_tsnet`, and adds `-framework CoreFoundation -framework Security` (the archive's `certstore` dependency needs them — its `#cgo LDFLAGS`, verified with `go list -deps` on the exact package + omit-tags). No Go changes: the ABI (v6, same 11 symbols, same `nodeConfig` JSON) is unchanged; the archive itself is built by the host repo's `tools/build-tsnet-ios.sh` (GOOS=ios, c-archive, clang wrapper on the iphoneos SDK), added by the workflow diff in `~/workspace/scratch/v0.2.237/workflow-diff.md`. Only `mesh.tailscale` is usable at this pin — the `type: tailscale` proxy node was deleted upstream (feab656); see `~/workspace/scratch/v0.2.237/auth-key.md`. Added in v0.2.237. NOTE: rows for 11/12 are missing from this table (pre-existing gap — those patches landed without README rows); 13 is documented here. |

## How to apply (manual)

```bash
git clone https://github.com/chen08209/concord upstream-checkout
cd upstream-checkout
git checkout c973d57d86eee063663b48d7bf09c101d1185ce8
git apply /path/to/concord-ios/patches/01-bins-ios.patch
git apply /path/to/concord-ios/patches/02-packet-channel.patch
git apply /path/to/concord-ios/patches/03-tun-wrap-ios-fix.patch
git apply /path/to/concord-ios/patches/04-nix-ios-fix.patch
git apply /path/to/concord-ios/patches/05-rquickjs-ios-fix.patch
git apply /path/to/concord-ios/patches/06-tun-devicebuilder-ios-fix.patch
git apply /path/to/concord-ios/patches/07-sock-cloexec-ios-fix.patch
git apply /path/to/concord-ios/patches/08-quic-ipv4-fallback.patch
git apply /path/to/concord-ios/patches/09-ios-resident-memory.patch
cargo build --release --target aarch64-apple-ios -p concord-ios
# -> target/aarch64-apple-ios/release/libconcord_ios.a
```

`git apply --check` first if you only want to test. The patches were
verified against a fresh clone at the pinned commit with zero rejects
(see the build report).

## No feature trimming

`bins/ios` depends on the same workspace crates as `bins/android`, with
default features on: `concord-engine` default `mitm`, `concord-mitm`
default `script` (rquickjs). All protocols, transports, DNS, rules, TUN
and MITM come along. Deliberately NOT included, with reasons:

- `tun.device` capability — not a Cargo feature; excluded because the core
  must not create its own TUN device inside a NetworkExtension (the system
  owns the tunnel interface). `tun.inherited` + `tun.channel` are the iOS
  paths.
- `concord-ipc` (desktop child-process IPC) — the desktop out-of-process
  model; iOS forbids spawning a helper process, so the core runs
  in-process and the app talks to the extension via App Groups /
  `NEProviderManager`, not via this crate.
- Android host callbacks (`protect` / `resolve_uid` / `resolve_package`)
  — there is no `VpnService` on iOS; replaced by no-ops in `IosPlatform`
  (see `bins/ios/src/platform.rs`).
- Linux/macOS/Windows-only code (rtnetlink, vnet, wintun, route_manager,
  core-foundation) — target-gated upstream, simply not compiled for iOS.

Unverified iOS build risks (nothing trimmed to dodge them — they must be
proven on a macOS runner): `boring-sys` 5.4 and `aws-lc-sys` compiled for
`aarch64-apple-ios` in `ios-core-check` run #2, so BoringSSL is no longer
the risk. The run then failed on nix 0.31.3
(`SYSPROTO_CONTROL` / `UTUN_OPT_IFNAME` missing on iOS), fixed by patch
`04` (vendored nix with macOS-only gating; verified locally with
`cargo check --target aarch64-apple-ios` on nix itself and on
`concord-proxy`, which stops afterwards only at `aws-lc-sys` needing the
Apple SDK's `xcrun` — absent on Linux, present on the runner). Run #4
then failed on `rquickjs-sys` 0.14.0 (no pre-generated bindings for
`aarch64-apple-ios`), fixed by patch `05` (`bindgen` feature for iOS, as
Android already does; local bindgen run produces bindings identical to
the bundled darwin ones — see the `05` row above). Run #8 then failed on
`concord-tun` (`tun_rs::DeviceBuilder` does not exist on iOS — tun-rs
compiles its builder only for windows/linux/macos/BSD/illumos), fixed by
patch `06` (device creation cfg-gated off iOS in Concord's own code, with
an `Unsupported` stub like Android's; `cargo check -p concord-tun` passes
for both `aarch64-apple-ios` and `x86_64-apple-darwin` — see the `06` row
above). Run #9 attempt 2 (2026-11-17 09:33, after the repo went public so
the job could start again) then failed on `concord-ios` itself:
`libc::SOCK_CLOEXEC` does not exist on Apple targets
(`bins/ios/src/bridge.rs:101`, E0425) — a bug in our own patch-01 bridge
code, fixed by patch `07` (plain `SOCK_DGRAM` on Apple targets; the fds
stay in-process so CLOEXEC is moot there — see the `07` row above). Still unverified: the rest of the staticlib build after
concord-ios, the Xcode archive with the staticlib linked, the Swift side
compiling, and the packet-channel bridge forwarding real traffic on a
device.

## Rebase to 5f1d090 (2026-11-17)

Patches `01`, `02` and `04` were reworked for the new pin; `03`, `05`, `06`,
`07` applied cleanly. `schema/api.json` at the new HEAD still has **68
methods with the same names** — no added/removed/renamed methods. Param-level
additions only: `ConfigPatchParams` gains `externalControllerCors`
(nullable `ControllerCorsPatch` with `allowOrigins` / `allowPrivateNetwork`),
`ConnectionInfo` gains `rematchName` (`string | null`), and the
`DelayRunParams.concurrency` description was reworded ("mihomo" → "the Clash
API"). The Swift side does not need changes for these (both new fields are
optional), but `config.patch` could now send `externalControllerCors` and
connections can carry `rematchName`.

Local verification at the new pin (Linux, Rust 1.100.0; the iOS `std` target
had to be added for the 1.100.0 toolchain with
`rustup target add aarch64-apple-ios --toolchain 1.100.0`):

- `cargo check -p concord-proto --target aarch64-apple-ios` — passes.
- `cargo check -p concord-tun --target aarch64-apple-ios` — passes (covers
  the patch-02 channel code, patch 03, patch 06 and the vendored nix).
- `cargo check -p concord-api -p concord-ffi -p concord-engine`
  (host) — passes; this type-checks the patch-02 `channels.rs` /
  `control.rs` / `hub.rs` / `abi.rs` rework and the patch-01 `core.rs`
  `Hub::new` fix. (Host check needed `libclang-dev` installed for the
  `boring-sys` bindgen step, and the work area moved from `/tmp` to
  `/home/hatch/concord-rebase` because `/tmp` is a 512 MB tmpfs that the
  `target/` directory filled.)
- `cargo check -p concord-ios` (host) — passes after the `Hub::new`
  two-argument fix (it initially failed with E0061, 3 arguments supplied).
- `cargo check -p concord-api / -p concord-ffi / -p concord-ios
  --target aarch64-apple-ios` — all three stop at the known SDK wall:
  `aws-lc-sys v0.47.0`'s build script fails with `cc-rs: failed to find
  tool "xcrun"`. No Rust code is reached past that point on Linux; the
  macOS runner (which has `xcrun` and the iOS SDK) is the verification for
  the full staticlib build, as before.

Patches 01–07 applied to a fresh clone at `5f1d090` produce a tree
byte-identical to the rebase tree (`/home/hatch/concord-rebase`).

Note: `Cargo.lock` in the upstream tree is stale against the patched
manifests (patch `01` adds the `bins/ios` member, patch `04` re-sources
nix — neither commit regenerates the lock). Any `cargo` invocation in the
patched tree rewrites it. That is harmless here: the workflows run
`cargo build` without `--locked`, so the runner regenerates the lock
itself. Do not commit a locally regenerated lock into a patch unless the
build is switched to `--locked`.

## Rebase to 01d7a13 (2026-11-18)

All 7 patches applied cleanly with **zero conflicts and zero content
changes** — every patch's diff is byte-identical to its 5f1d090 version
(only the hunk line numbers in patch `02` shifted, because upstream added
lines above the patched hunks). The watch report's expected patch-02
conflict did not materialize: `b3744f7` only added a Linux/Android-gated
`pub mod provision;` to `crates/tun/src/lib.rs` and moved `rtnetlink`
under the combined linux/android target section of
`crates/tun/Cargo.toml` (no iOS effect), and `702bac2` / `5e353de`
touched `crates/api/src/control.rs` and `schema/api.json` in regions away
from the patch hunks. New patch commits `0f282a9`–`494057f` on top of
`01d7a13` (`git rebase origin/main`, `git fetch` worked this time — the
egress-proxy stall seen by the watch job on 2026-11-17 ~23:51 CST did not
recur).

`schema/api.json` at the new HEAD still has **68 methods with the same
names** — no added/removed/renamed methods. Param-level additions only:
`Inbound` / `InboundPatch` gain `bindAddress` (`string | null`),
`lanAllowedIps` / `lanDisallowedIps` (arrays of CIDR strings, nullable in
the config form) from `702bac2` — all optional, the Swift side does not
need changes for them (it does not send them yet). The one change the
Swift side SHOULD track: `5e353de` retyped `mitm.validate`'s result.
`MitmValidateResult` was `{issues: <untyped JSON>}` and is now
`{issues: {<list>: MitmIssue[]}, views: {<list>: MitmLineEntry[]}}`,
where `MitmIssue = {index: u32, kind: MitmIssueKind, message: string}`
with `kind` in `syntax | missing | unknown | unsupported | invalid |
pattern | jq | resource | script`, and `MitmLineEntry = {index: u32,
view: MitmLineView}` where `MitmLineView` is an internally-tagged
(`type`) union of the parsed rule structs (`urlRewrite`,
`headerRewrite`, `bodyRewrite`, `mapLocal`, `script`, `hosts`,
`sources`). The old engine returned the issues map directly with
`Issue {index, message}`; the new engine returns
`Validation {issues, views}` and the handler converts it with
`serde_json::from_value`. **The current Swift code does NOT break
against the new core**: `ConcordMitmIssue {index, message}` and
`ConcordMitmValidateResult {issues}` decode fine because Swift's
synthesized `Codable` ignores the unknown `kind` and `views` keys — the
new data is just dropped. To surface it, add an optional `kind` to
`ConcordMitmIssue` and an optional-with-default `views` to
`ConcordMitmValidateResult` (plus `ConcordMitmLineEntry` /
`ConcordMitmLineView` types, decoding `view` by its `type` tag, or as
`JSONValue` for a minimal change); `ConcordSampleData.swift` builds
`ConcordMitmValidateResult(issues: [:])`, so give `views` a default of
`[:]` to avoid touching that call site. Call sites:
`ConcordClient.swift:626-634` (types), `SettingsStore.swift:606-621`
(`validateMitmConfig`, flattens issues to `"key：message"` strings),
`MitmModulesView.swift:232,305,352-357` (`validateIssues`, same flattening).

Local verification at the new pin (Linux, Rust 1.100.0):

- `cargo check -p concord-proto --target aarch64-apple-ios` — passes.
- `cargo check -p concord-tun --target aarch64-apple-ios` — passes (covers
  the patch-02 channel code, patch 03, patch 06 and the vendored nix).
- `cargo check -p concord-api -p concord-ffi -p concord-engine`
  (host) — passes; this type-checks the patch-02 `channels.rs` /
  `control.rs` / `hub.rs` / `abi.rs`.
- `cargo check -p concord-ios` (host) — passes.
- `cargo check -p concord-api / -p concord-ffi / -p concord-ios
  --target aarch64-apple-ios` — all three were run and all three stop at
  the known SDK wall: `cc-rs: failed to find tool "xcrun"` (exit 101).
  No Rust code is reached past that point on Linux; the macOS runner
  (which has `xcrun` and the iOS SDK) is the verification for the full
  staticlib build, as before.

Environment note for the host checks: this VM no longer has `libclang-dev`
installed (the 5f1d090 rebase relied on it), so the host checks initially
failed in `boring-sys`'s bindgen step for all four crates — first
"Unable to find libclang", then (with a libclang path set) "'stddef.h'
file not found". They pass with the Python `clang` package's bundled
libclang plus the gcc headers:
`LIBCLANG_PATH=$HOME/.local/lib/python3.12/site-packages/clang/native`
and
`BINDGEN_EXTRA_CLANG_ARGS="-I/usr/lib/gcc/x86_64-linux-gnu/13/include -I/usr/include/x86_64-linux-gnu -I/usr/include"`.
(Only warnings: `proc-macro-error2 v2.0.1` future-incompat notice and 9
`h3` lib warnings — both pre-existing upstream, unrelated to the patches.)

Patches 01–07 applied to a fresh clone at `01d7a13` produce a tree
byte-identical to the rebase tree (`/home/hatch/concord-rebase`) once the
regenerated `Cargo.lock` is reverted (see the note below).

Note: `Cargo.lock` in the upstream tree is stale against the patched
manifests (patch `01` adds the `bins/ios` member, patch `04` re-sources
nix — neither commit regenerates the lock). Any `cargo` invocation in the
patched tree rewrites it. That is harmless here: the workflows run
`cargo build` without `--locked`, so the runner regenerates the lock
itself. Do not commit a locally regenerated lock into a patch unless the
build is switched to `--locked`.

## Rebase to 73d6530 (2026-11-19)

Patch `02` was reworked for the new pin; patch `06` only shifted hunk
positions; `01`, `03`, `04`, `05`, `07` are byte-identical to their
01d7a13 versions. 24 commits since `01d7a13`, dominated by a refactor
wave: the control surface split by domain (`9fd36ab`), `engine.rs`
split into child modules (`232e3a8`), the platform branches moved into
`platform`/`tun` (`34150d5`), and shared DNS-dial / MITM / resource
types moved into `concord-config` (`d7e7837`, `ef9a065`) — plus
shutdown-ownership fixes for the engine's background tasks (`73d6530`,
`515261c`, `cc4ceee`), DNS dial fixes (`43d7ff3`, `9601799`,
`1d94227`, `96eeb2d`) and proxy-layer fixes (`d6172d9`, `4f51ff5`,
`32f8e75`, `022c838`).

`schema/api.json` at the new HEAD still has **68 methods with the same
names** — and the file is byte-identical to the one at `01d7a13`, so
there are no added/removed/renamed methods and no param changes at
all. **The Swift side needs no changes for this rebase.** The only
schema change is in `schema/config-schema.json`: a new `"proxy-groups"`
tier entry (`t0` lists the main proxy-group keys, `t2` lists
`routing-mark` / `interface-name` / `dialer-proxy`, `t1` and `inert`
are empty) — documentation of which proxy-group keys take effect under
`concord -t`, not an API change; the Swift client does not read it.
(The `mitm.validate` result retyping from the 01d7a13 rebase still
stands and still needs no Swift change — see above.)

Local verification at the new pin (Linux, Rust 1.100.0; same libclang
workaround as the 01d7a13 rebase — Python `clang` package's bundled
libclang + gcc headers):

- `cargo check -p concord-proto -p concord-tun --target
  aarch64-apple-ios` — passes (covers the patch-02 channel code and
  `TunSource::Channel`, patch 03, patch 06 and the vendored nix).
- `cargo check -p concord-api -p concord-ffi -p concord-engine
  -p concord-ios` (host) — all pass; this type-checks the patch-02
  rework (`channels.rs` / `control.rs` / `control/tun.rs` /
  `engine/tun.rs` / `hub.rs` / `abi.rs`). (Only warnings:
  `proc-macro-error2 v2.0.1` future-incompat notice and 9 `h3` lib
  warnings — both pre-existing upstream, unrelated to the patches.)
- `cargo check -p concord-api --target aarch64-apple-ios` — stops at
  the known SDK wall: `cc-rs: failed to find tool "xcrun"`. No Rust
  code is reached past that point on Linux; the macOS runner (which has
  `xcrun` and the iOS SDK) is the verification for the full staticlib
  build, as before. (The `concord-ffi` / `concord-ios` iOS-target checks
  were not re-run this time — they stop at the same wall; the host
  checks above cover the reworked code.)

Patches 01–07 applied to a fresh clone at `73d6530` produce a tree
byte-identical to the rebase tree (`/home/hatch/concord-rebase`) once
the regenerated `Cargo.lock` is reverted. Note: the fresh clone must be
pinned to `73d6530` explicitly (`git fetch --depth 1 origin
73d6530...` + checkout) — a plain `--branch main` clone already pulls
a newer HEAD (upstream has since added a `crates/quic` crate), and the
patches do not apply to that newer tree.

Note: `Cargo.lock` in the upstream tree is stale against the patched
manifests (patch `01` adds the `bins/ios` member, patch `04` re-sources
nix — neither commit regenerates the lock). Any `cargo` invocation in the
patched tree rewrites it. That is harmless here: the workflows run
`cargo build` without `--locked`, so the runner regenerates the lock
itself. Do not commit a locally regenerated lock into a patch unless the
build is switched to `--locked`.

## Rebase to 4e3f9db (2026-11-19)

Patch `02` was reworked for the new pin; `01`, `03`, `04`, `05`, `06`,
`07` are content-identical to their 73d6530 versions (only hunk line
numbers shifted). 18 commits since `73d6530`, dominated by a QUIC
refactor into a new `crates/quic` crate (`ea02b34`, `50cb078`), the
`TunRunner::start` / `start_runner` signature changes (`0192321`,
`6c459a2`), the Android privileged-TUN removal (`9fd449d`), a UDP
relay codec fold into `dgram` (`79acbc2`), host settings via
`config.apply` (`493fe6f`), MITM changes (`6daf337`, `099c97c`,
`cc9db4d`) and a public-suffix-table refactor (`0623847`).

`schema/api.json` at the new HEAD still has **68 methods with the same
names** — no added/removed/renamed methods. Param-level additions only,
all optional: `ConfigApplyParams` gains `host` (nullable new
`HostSettings` with `externalController` / `externalControllerCors` /
`hostCredential` / `secret` — the settings only a host gives a core it
drives, applied with the profile); `ConfigPatchParams` gains
`hostCredential` (`string | null`); `Options` gains `mitmTrustedCa`
(`string | null` — the fingerprint of the CA the host has just found
the device trusting; TLS is decrypted under a pinned `ca-fingerprint`
only while this agrees with it). **The Swift side needs no changes for
this rebase**: every new field is optional, and the Swift client does
not send any of them yet. (To use them later: `config.apply` could
send `host` so the core holds host settings from its first connection,
and `config.patch` could send `hostCredential`; the MITM CA-trust
handshake would need the app to report the device's trusted CA
fingerprint as `mitmTrustedCa`.)

Local verification at the new pin (Linux, Rust 1.100.0; same libclang
workaround as the 01d7a13 rebase — Python `clang` package's bundled
libclang + gcc headers):

- `cargo check -p concord-proto -p concord-tun --target
  aarch64-apple-ios` — passes (covers the patch-02 channel code and
  `TunSource::Channel`, patch 03, patch 06 and the vendored nix).
- `cargo check -p concord-api -p concord-ffi -p concord-engine
  -p concord-ios` (host) — all pass; this type-checks the patch-02
  rework (`channels.rs` / `control.rs` / `control/tun.rs` /
  `engine/tun.rs` / `hub.rs` / `abi.rs`) and the new `crates/quic`
  crate. (Only warning: `proc-macro-error2 v2.0.1` future-incompat
  notice — pre-existing upstream, unrelated to the patches.)
- `cargo check -p concord-api --target aarch64-apple-ios` — stops at
  the known SDK wall: `cc-rs: failed to find tool "xcrun"`. No Rust
  code is reached past that point on Linux; the macOS runner (which has
  `xcrun` and the iOS SDK) is the verification for the full staticlib
  build, as before. (The `concord-ffi` / `concord-ios` iOS-target checks
  were not re-run this time — they stop at the same wall; the host
  checks above cover the reworked code.)

Patches 01–07 applied to a fresh clone at `4e3f9db` produce a tree
byte-identical to the rebase tree (`/home/hatch/concord-rebase`) once
the regenerated `Cargo.lock` is reverted.

Note: `Cargo.lock` in the upstream tree is stale against the patched
manifests (patch `01` adds the `bins/ios` member, patch `04` re-sources
nix — neither commit regenerates the lock). Any `cargo` invocation in the
patched tree rewrites it. That is harmless here: the workflows run
`cargo build` without `--locked`, so the runner regenerates the lock
itself. Do not commit a locally regenerated lock into a patch unless the
build is switched to `--locked`.

## Rebase to 165154c (2026-11-19)

All 7 patches applied cleanly with **zero conflicts and zero content
changes** — the diff bodies of `03`, `05`, `06`, `07` are byte-identical
to their `145c9e7` versions, and `01`, `02`, `04` differ only in the
`index` hashes and hunk line numbers (upstream added lines above the
patched hunks). The watch report's expected patch-02 failure at
`crates/tun/src/runner.rs:135` did NOT materialize: the patch applies
cleanly at `165154c`, as it does at `145c9e7`. New patch commits on top
of `165154c` in `/home/hatch/concord-rebase-165154c`, regenerated with
`git format-patch 165154c`; the regenerated patches applied to a fresh
clone at `165154c` produce a tree byte-identical to the rebase tree
(`diff -r --exclude=.git`, no `Cargo.lock` regeneration involved —
no cargo invocation ran in either tree before the comparison).

9 commits since `145c9e7`, all 2026-11-19: the core reads MITM modules
itself — Surge (`038f1ab`), Loon (`d839bbb`), Quantumult X snippets
and Stash overrides (`f1de7da`) — plus `mitm.readModule`; URL-REGEX /
USER-AGENT rules and per-request routing inside decrypted sessions
(`f3e49e2`); a MITM jq fix (`1ff8283`: module lines using jq 1.7
builtins or a `\cX` escape now load); two TLS fixes (`d9b1847`: ECH
retry configs read only after BoringSSL rejected ECH; `7e9d333`:
BoringSSL ex_data slots initialized once per process); NDEBUG for the
C dependencies of release builds (`3096509`); docs only (`165154c`).

`schema/api.json` at the new HEAD has **69 methods** — the only
addition is `mitm.readModule` (unary, concurrent, capability `mitm`;
params `MitmModuleReadParams {text, arguments, attachments,
language}`; result `MitmModuleView {format, meta, off, arguments,
resources, declaredScripts, asksConsent, issues, views, rules,
ruleSets, network, ignored}`). No method removed or changed; 19 new
`MitmModule*` types, no type removed or changed. Upstream also added
`boring-sys = "5.4"` to the workspace deps, a
`[profile.dev.package.boring-sys] opt-level = 0` section, and
`fancy-regex` to `crates/rules` (for URL-REGEX) — all in regions away
from the patch hunks, so no patch needed changes.

**The Swift side changes for this rebase:**
- `mitm.readModule` is wired as the 69th method (`ConcordClient.
  mitmReadModule` + `ConcordMitmModuleView` et al.; sample data returns
  an empty view). When the VPN is running, `MitmModuleStore.
  coreParsedContent` calls it on the imported module text with the
  user-set arguments and builds the module content from the view
  (`MitmModuleParser.parseWithCore`): the core's meta, arguments,
  Clash rules, declared scripts and resources are authoritative, and
  the core's ignored lines / off-reason / issue count are shown in the
  module detail view. The MITM line lists still come from the Swift
  parser — the core's views are the parsed forms of those lines and
  have no line form to send back. When the VPN is off (or the call
  fails) the Swift parser reads the module alone, as before; the
  merged files (`refreshModuleFiles` → `mergedListsLive`) and the
  validate flow (`mergedConfigLive`) use the core where live. The
  Swift parser is NOT removed.
- URL-REGEX / USER-AGENT are recognized everywhere the app handles
  rule types: `AddedRulesStore.knownTypes` (validation accepts them;
  URL-REGEX must compile as a regex; payloads may be quoted since a
  regex or glob may contain commas — the core's `QUOTED_PAYLOAD`),
  `CustomSubscriptionStore.types` (rule editor picker; a content
  with a comma is quoted when emitted), and `MitmModuleParser`
  (`ruleTypes` + `qxFilterTypes` gains QX `user-agent`). The module
  parser no longer maps URL-REGEX + REJECT to a url-rewrite line
  (FlClash-era, from before the core had URL-REGEX rules) — the core
  keeps it as a profile rule, so the Swift parser does the same and
  the two parsers agree. Both types are undecided before the request
  is read; inside a decrypted session each request is routed on URL +
  UA after rewrites (noted in code at each site).
- Top bar (v0.2.28 user report, folded into this version): the ⋯
  menu card is now content-sized (`.frame(minWidth: 160,
  maxWidth: 280)`, 12pt row padding, `.subheadline` labels) instead
  of forced 280pt — FlClash's `_menuMinWidth = 160`; and the pill
  and the ⋯ are two separate toolbar items so the popover arrow
  points at the ⋯ circle instead of the whole bar.

Local verification at the new pin (Linux, Rust 1.100.0; same libclang
workaround as the 01d7a13 rebase — Python `clang` package's bundled
libclang + gcc headers):

- `cargo check -p concord-proto -p concord-tun --target
  aarch64-apple-ios` — passes (covers the patch-02 channel code and
  `TunSource::Channel`, patch 03, patch 06 and the vendored nix).
- `cargo check -p concord-api -p concord-ffi -p concord-engine
  -p concord-ios` (host) — all pass (11m56s; only warning:
  `proc-macro-error2 v2.0.1` future-incompat notice — pre-existing
  upstream, unrelated to the patches).
- `cargo check -p concord-api --target aarch64-apple-ios` — stops at
  the known SDK wall: `cc-rs: failed to find tool "xcrun"` in
  `aws-lc-sys`'s build script. No Rust code is reached past that point
  on Linux; the macOS runner (which has `xcrun` and the iOS SDK) is
  the verification for the full staticlib build, as before. (The
  `concord-ffi` / `concord-ios` iOS-target checks were not re-run this
  time — they stop at the same wall; the host checks above cover the
  reworked code.)

Note: `Cargo.lock` in the upstream tree is stale against the patched
manifests (patch `01` adds the `bins/ios` member, patch `04` re-sources
nix — neither commit regenerates the lock). Any `cargo` invocation in the
patched tree rewrites it. That is harmless here: the workflows run
`cargo build` without `--locked`, so the runner regenerates the lock
itself. Do not commit a locally regenerated lock into a patch unless the
build is switched to `--locked`.

## Rebase to b0806a8 (2026-11-20)

All 7 patches applied cleanly with **zero conflicts and zero content
changes** — `01`, `03`, `04`, `05`, `06`, `07` are byte-identical to
their `165154c` versions, and `02` differs only in the `index` blob
hashes and one hunk line number (`schema/api.json` 4306 → 4370, because
the 2 new methods below added 64 lines above it); the added/removed
lines are identical. 15 commits since `165154c`, dominated by the
netstack work in the pin subject (BBR on the TUN and WireGuard/MASQUE
IP stacks) plus the MITM module work the Swift side must catch up on
(see below). New patch commits on top of `b0806a8` in
`/home/hatch/concord-rebase-b0806a8`, regenerated with
`git format-patch b0806a8`; the regenerated patches applied to a fresh
clone at `b0806a8` produce a tree byte-identical to the rebase tree
(0 diff lines, after reverting the cargo-regenerated `Cargo.lock`).

`schema/api.json` at the new HEAD has **71 methods** — the only
additions are `mitm.moduleStatus` (params `{}`, result
`MitmModuleStatusList`: per-module `enabled` / `inForce` / `problem` /
`off` / per-resource fetch state / `refusedRules` / `hostNetwork`) and
`mitm.fetchModule` (params `{name?: string | null}` — absent/null
re-fetches every module's remote files; result `{}`). No method
removed or changed. Also new: `CoreEvent` gains a `scriptNotification`
variant (`$notification.post` from MITM scripts); `MitmModuleRule`
gains optional `requiresResolve`; `MitmModuleRuleSet` gains optional
`provider` (`behavior`/`format`); `MitmScriptKind` gains `rule` and
`dns`; `ResourceKind` gains `mitmModule`.

**The Swift side changes for this rebase** (additive — nothing in the
new core breaks the existing Swift client at decode time; every new
field is optional or ignored by Swift's synthesized `Codable`):
- Wire the 2 new methods as the 70th/71st (`ConcordClient.
  mitmModuleStatus` + `mitmFetchModule`, following the `mitm.readModule`
  pattern), with `ConcordMitmModuleStatusList` et al. and sample-data
  cases; the natural UI home is a per-module status row in
  `MitmModulesView` (enabled / inForce / problem / per-resource state /
  refused rules) plus a re-fetch action.
- Module parser catch-up (offline fallback only — the core's
  `mitm.readModule` is the primary path when the tunnel runs): `SCRIPT`
  rules with a `requires-resolve` option; `dns` / `rule` scripts are
  now runnable by the core (the parser's "not supported" comment is
  now false); `[MITM] hostname-disabled`; Stash rule-provider
  `behavior`/`format` and payload-only scripts; ignore URL rewrites
  naming `{{{GATEWAY_ADDRESS}}}`.

Local verification at the new pin (Linux, Rust 1.100.0; same libclang
workaround as the 01d7a13 rebase — Python `clang` package's bundled
libclang + gcc headers):

- `cargo check -p concord-proto -p concord-tun --target
  aarch64-apple-ios` — passes (covers the patch-02 channel code and
  `TunSource::Channel`, patch 03, patch 06 and the vendored nix).
- `cargo check -p concord-api -p concord-ffi -p concord-engine
  -p concord-ios` (host) — all pass (12m59s; only warning:
  `proc-macro-error2 v2.0.1` future-incompat notice — pre-existing
  upstream, unrelated to the patches).
- `cargo check -p concord-api --target aarch64-apple-ios` — stops at
  the known SDK wall: `cc-rs: failed to find tool "xcrun"`. No Rust
  code is reached past that point on Linux; the macOS runner (which has
  `xcrun` and the iOS SDK) is the verification for the full staticlib
  build, as before. (The `concord-ffi` / `concord-ios` iOS-target checks
  were not re-run this time — they stop at the same wall; the host
  checks above cover the reworked code.)

Note: `Cargo.lock` in the upstream tree is stale against the patched
manifests (patch `01` adds the `bins/ios` member, patch `04` re-sources
nix — neither commit regenerates the lock). Any `cargo` invocation in the
patched tree rewrites it. That is harmless here: the workflows run
`cargo build` without `--locked`, so the runner regenerates the lock
itself. Do not commit a locally regenerated lock into a patch unless the
build is switched to `--locked`.

## Rebase to 4db36a4 (2026-11-21)

All 7 patches applied cleanly with **zero conflicts and zero content
changes** — `01`, `02`, `03`, `05`, `06`, `07` are byte-identical to
their `b0806a8` versions, and `04` differs only in one hunk line number
(`vendor/PATCHES.md` 96 → 97, because upstream added a quinn GRO-socket
row above it). 6 commits since `b0806a8`, all perf/docs/bench:
`4db36a4` GeoSite update hands memory back (by-value `GeoSiteEntry` in
`crates/rules/src/geo/dat.rs`); `140639c` one shared GRO socket for
QUIC (vendor/quinn `src/runtime/tokio.rs` + `vendor/PATCHES.md` row);
`06978e3` MITM serves large map-local files from disk and streams geo
updates (`crates/mitm/src/{body,exchange,forward,rules}.rs`,
`crates/engine/src/resources/{fetch,geo}.rs`, tokio gains the `fs`
feature and tokio-util the `io` feature in `crates/mitm/Cargo.toml` —
in a region away from patch 05's rquickjs hunk); `36424ef` Windows-only
bench `--keep-awake`; `73ebdda` + `fb5436f` bench docs only. New patch
commits on top of `4db36a4` in `/home/hatch/concord-rebase-4db36a4`,
regenerated with `git format-patch 4db36a4`; the regenerated patches
applied to a fresh clone at `4db36a4` produce a tree byte-identical to
the rebase tree (0 diff lines, verified before any `cargo` invocation;
the rebase tree's `Cargo.lock` was later rewritten by the local cargo
checks below and is NOT part of the patches — never commit it).

`schema/api.json` at the new HEAD is **byte-identical to the `b0806a8`
version: still 71 methods, none added, removed, or changed** (no `$defs`
changes either). **No Swift wiring is needed for this rebase.** The
only behaviour changes that could surface on-device: GeoSite updates
should use less memory, and large MITM map-local files are now served
from disk instead of memory.

Local verification at the new pin (Linux, same libclang workaround as
the 01d7a13 rebase — Python `clang` package's bundled libclang + gcc
headers):

- `cargo check -p concord-proto -p concord-tun --target
  aarch64-apple-ios` — passes (covers the patch-02 channel code and
  `TunSource::Channel`, patch 03, patch 06 and the vendored nix).
- `cargo check -p concord-api -p concord-ffi -p concord-engine
  -p concord-ios` (host) — passes.
- `cargo check -p concord-api --target aarch64-apple-ios` — stops at
  the known SDK wall: `cc-rs: failed to find tool "xcrun"`. No Rust
  code is reached past that point on Linux; the macOS runner (which has
  `xcrun` and the iOS SDK) is the verification for the full staticlib
  build, as before.

## Rebase to 0c9788f (2026-11-22)

All 8 patches applied cleanly with **zero conflicts and zero content
changes** — `01`, `03`, `05`, `06`, `07`, `08` are byte-identical to
their `4db36a4` versions, `02` differs only in hunk line numbers
(`live.rs` 299 → 410 and 311 → 422, `api.json` 4370 → 4624), and `04`
differs only in one hunk line number (`Cargo.toml` 304 → 302). The
watch report's expected patch-02 manual merge did NOT materialize:
the 721-line `api.json` growth and the 131-line `live.rs` growth are
all in regions away from the patch hunks. New patch commits on top of
`0c9788f` in `/home/hatch/workspace/scratch/v0.2.60/rebase`,
regenerated with `git format-patch 0c9788f`; the regenerated patches
applied to a fresh clone at `0c9788f` produce a tree byte-identical to
the rebase tree (0 diff lines, verified before any `cargo` invocation;
the rebase tree's `Cargo.lock` was later rewritten by the local cargo
checks below and is NOT part of the patches — never commit it).

Upstream REWROTE HISTORY since the last pin: the old pin object
`4db36a4` is no longer in the clone at all. The commit carrying the
same subject (`perf(engine): hand memory back after a GeoSite update`)
is now `02ef135`, and 34 genuinely new commits sit on top of it. The
new work is dominated by `connection.watch` enrichment — setup timing
(`0b88c44`), failed dials (`04ec6f2`), why and when each watched
connection ended (`4d8205f`), final totals on close (`90fa866`), the
deciding rule's position (`4a2b8fd`) and the DNS queries behind an
address (`1505211`) — plus `mitm.query` (`e9e9390`), script
notifications naming their connection and exchange (`c542475`), smart
groups that pick a member per site and redial the next one (`c4bc31d`),
a DNS fix listing a client-handed query as the app's (`92ac3c2`),
vmess legacy AES-128-CFB moved onto aws-lc (`e19a306`, which drops the
`aes-cfb` / `cfb-mode` workspace deps — no patch impact), AnyTLS
session-writer perf (`d459b99`, `5cad680`, `e6d11b9`), netstack/TLS
perf, and bench/docs/test-only commits.

`schema/api.json` at the new HEAD has **72 methods** — the only
addition is `mitm.query` (unary, concurrent, capability `mitm`;
params `MitmQueryParams {filter, before, limit, since, facets,
rateFrom}`; result `MitmQueryAnswer {capturing, since, version,
oldest, held, matched, exchanges, next, unmatched, facets, rate}`).
No method removed or changed. 14 new `$defs`, none removed:
`ConnectionEnd`, `ConnectionEndReason`, `ConnectionFailure`,
`ConnectionFailureKind`, `ConnectionTiming`, `MitmApp`,
`MitmExchangeSummary`, `MitmFacets`, `MitmFilter`, `MitmKind`,
`MitmQueryAnswer`, `MitmQueryParams`, `MitmRateBucket`, `MitmStatus`.
6 changed `$defs`, all additive or descriptive:
- `ConnectionInfo` gains `ruleIndex` (`u32 | null` — the deciding
  rule's position in the list `rule.list` gave), `failure`
  (`ConnectionFailure | null` — only on a connection whose dial
  failed; never in `connection.list`), `timing`
  (`ConnectionTiming | null` — `accepted` plus `dnsStart` /
  `dnsEnd` / `routed` / `dialStart` / `connected` / `tls` /
  `dialEnd` / `targetTls` / `decrypted`, in microseconds after
  `accepted`), and `dnsQueries` (`u64[]` — the `dns.watch` entry ids
  that gave out the destination's address).
- `ConnectionDelta` gains `ended` (`ConnectionEnd[]` — every id in
  `closed` has an entry with `reason` in `local | remote | finished |
  timeout | reset | core | error | failed`, `endedAt` and `message`);
  `counters` now always carries the final totals for closed ids,
  even when the watch asked for `counters` off.
- `ConnectionWatchParams`: `counters` description only (closes still
  carry their final totals).
- `CoreEvent` `scriptNotification` gains `at` (Unix ms when the
  script posted it), `connection` (the `connection.watch` id) and
  `exchange` (the `mitm.exchanges` id).
- `DnsEntry` gains `id` (`u64`, counting up from 1 — what a
  connection's `dnsQueries` names); `initiator` is now documented:
  `app` for a query a client sent the core (DNS `listen`,
  `dns-hijack`, a `dns` outbound).
- `ServiceItem` gains `ip` (the address the service saw the check
  come from — a node that sends the service out another way does not
  share it with its other traffic).

**The Swift side changes for this rebase** (additive — nothing in the
new core breaks the existing Swift client at decode time; every new
field is optional or ignored by Swift's synthesized `Codable`):
- Wire `mitm.query` as the 72nd method (`ConcordClient.mitmQuery` +
  `ConcordMitmQueryParams` / `ConcordMitmQueryAnswer` et al., with
  sample-data cases), following the `mitm.readModule` pattern. The
  natural UI home is a capture browser across connections: filter by
  status (`1xx`–`5xx` / `failed` / `pending`), method, kind (`json` /
  `html` / `script` / `css` / `image` / `font` / `media` / `text` /
  `other`), host, app and free text, with paging via `next` →
  `before`, live follow via `version` → `since`, and the facet counts
  + per-second rate for summary rows. `MitmExchangeSummary` carries
  `connection-id` and `app`, so rows link back to the Connections
  list.
- `ConnectionInfo`: add optional `ruleIndex`, `failure` (`kind` in
  `timeout | refused | unreachable | dns | handshake | other` +
  `message`), `timing` (the setup-step timestamps) and `dnsQueries`
  (ids into `dns.watch`); `ConnectionDelta`: add `ended` and treat a
  closed id's final `counters` entry as authoritative — the
  per-connection up/down differencing (v0.2.53) should use it rather
  than dropping the connection's last second. `DnsEntry`: add `id`;
  `initiator == "app"` marks a client-handed query. `ServiceItem`:
  add optional `ip` (the exit address the probe saw). `CoreEvent`
  `scriptNotification`: add optional `at` / `connection` /
  `exchange` to attribute a notification to its connection and its
  captured exchange.

Local verification at the new pin (Linux, Rust 1.100.0; same libclang
workaround as the 01d7a13 rebase — Python `clang` package's bundled
libclang + gcc headers):

- `cargo check -p concord-proto -p concord-tun --target
  aarch64-apple-ios` — passes (1m44s; covers the patch-02 channel code
  and `TunSource::Channel`, patch 03, patch 06 and the vendored nix).
- `cargo check -p concord-api -p concord-ffi -p concord-engine
  -p concord-ios` (host) — passes (13m10s; only warnings: the
  pre-existing `proc-macro-error2 v2.0.1` future-incompat notice and 2
  `concord-dns` unused-variable warnings, both upstream, unrelated to
  the patches).
- `cargo check -p concord-api --target aarch64-apple-ios` — stops at
  the known SDK wall: `aws-lc-sys v0.47.0`'s build script fails with
  `cc-rs: failed to find tool "xcrun"` (exit 101). No Rust code is
  reached past that point on Linux; the macOS runner (which has
  `xcrun` and the iOS SDK) is the verification for the full staticlib
  build, as before. (The `concord-ffi` / `concord-ios` iOS-target checks
  were not re-run this time — they stop at the same wall; the host
  checks above cover the reworked code.)

Note: `Cargo.lock` in the upstream tree is stale against the patched
manifests (patch `01` adds the `bins/ios` member, patch `04` re-sources
nix — neither commit regenerates the lock). Any `cargo` invocation in the
patched tree rewrites it. That is harmless here: the workflows run
`cargo build` without `--locked`, so the runner regenerates the lock
itself. Do not commit a locally regenerated lock into a patch unless the
build is switched to `--locked`.

## v0.2.11 signing experiment (FlClash-style placeholder entitlements)

`tools/adhoc-sign.sh` now embeds team `UNKNOWN000` (the FlClash
placeholder) instead of the real team `65ZBN43KNV`, and the unsigned
job in `.github/workflows/ios.yml` deletes `embedded.mobileprovision`
from each bundle and strips both binaries (`strip -S`) before the
ad-hoc sign — both copied from FlClash's `setup.dart`
`packageIOSNoSign`. Rationale: profile JUMJJ8's
`application-identifier` is exactly
`65ZBN43KNV.app.forest5669.sapodilla72` (no wildcard), so it does not
cover `.PacketTunnel`; baking the real team into the tunnel's
entitlements gives the re-signer a real-but-profile-mismatched
identifier to preserve. The placeholder forces the re-signer to
rewrite team + bundle identifiers consistently from the profile it
signs with. Unchanged: bundle IDs, App Group
`group.434fff4c253add77.1`, `packet-tunnel-provider`, the per-bundle
signing order (tunnel first, then app) and `--generate-entitlement-der`.
This is an EXPERIMENT, not a proven fix: v0.2.9 / v0.2.10 with the
tunnel do not install via SideKite, and this build has the same tunnel
structure.

## Dashboard size (v0.2.11 — no change)

The user reported the dashboard "还是太大，跟参考图不一样"
(2026-11-19). Verified against the reference screenshots (IMG_1082 /
IMG_1083) and the remote `DashboardView.swift`: the remote file is
already the v0.2.7-tightened version — play button 88pt (was 112pt),
title 30pt, edit button 44pt, card padding 16, gaps 12 — and the
first-viewport stack (title + status ~209pt + speed ~180pt + mode
~135pt + VPN 76pt ≈ 692pt) is 33pt SHORTER than the reference layout
(~725pt), which demonstrably fits a 390×844 screen with the VPN card
fully visible. The user has only ever installed the old no-tunnel
test build, whose 112pt button renders at 136pt under the 1.22x
compatibility scale (measured in their IMG_1095 screenshot) — that
is what looked too large, not the current code. No layout change was
made in v0.2.11; the fix is delivering an installable build so the
user finally sees the tightened UI. `LaunchScreen.storyboard` is still
referenced (`UILaunchStoryboardName` in `ConcordiOS/Info.plist`,
`PBXBuildFile` in `project.pbxproj`) — its absence was the cause of
the 1.22x scaling.

## Rebase to 9d1f485 (2026-11-23)

All 8 patches applied cleanly with **zero conflicts and zero content
changes** — `01`, `02`, `03`, `05`, `06`, `07`, `08` are byte-identical
to their `0c9788f` versions (only the `index` hashes and hunk line
numbers shifted), and `04` differs only in two hunk line numbers
(`vendor/PATCHES.md` 32 → 33 and 97 → 98, because upstream added an
h3 row above them). The watch report's expected clean rebase held:
no patch touches the files this batch changed. New patch commits on
top of `9d1f485` in `/home/hatch/workspace/scratch/v0.2.60/rebase`,
regenerated with `git format-patch 9d1f485`; the regenerated patches
applied to a fresh clone at `9d1f485` produce a tree byte-identical to
the rebase tree (0 diff lines, verified before any `cargo` invocation;
no `Cargo.lock` regeneration involved — never commit it).

15 commits since `0c9788f`, in two batches. `b678d79` (7 commits,
2026-11-22 20:43–22:10) is all MITM capture records: `152f632`
action kinds + local answer on each record, `21958e3` the response
reason phrase, `2de2c17` each header/body rewrite rule as its own
action, `aaa0f27` the capture wire types moved to their own module
(`crates/mitm/src/capture/wire.rs`), docs (`8b64e39`, `8c32b58`) and
a test (`b678d79`). `9d1f485` (8 commits, 2026-11-23 00:16) is the
`url` 2.5.9 security upgrade (`RUSTSEC-2026-0592`, `Cargo.lock`
only), test/docs/build-config fixes, and a TUN compile fix
(`3e9887f`: `tun-rs` `into_sync` only on Linux/Android — no iOS
effect).

`schema/api.json` at the new HEAD still has **72 methods** — none
added, removed, or changed. The only schema change is two fields on
`MitmExchangeSummary`: `action-kinds` (array of strings, each kind
once, in the order they first acted) and `answer` (`MitmAnswer` or
null: `reject` | `redirect` | `map-local` | `script` — what answered
in place of the server; absent when the request went to the server).
The full exchange (`mitm.exchange`, Rust `Exchange`) also gains
`reason` (the response reason phrase, e.g. "OK") — the schema does
not type the detail result, so it shows up only in the wire type.
The `Action` shape is unchanged (`kind`, `phase`, `detail`,
`module`); `2de2c17` is behavioural — each header/body rewrite rule
is now its own action instead of being merged per kind.

**The Swift side changes for this rebase (v0.2.71):**
- `MitmExchangeSummary` gains `actionKinds: [String]?` and
  `answer: ConcordMitmAnswer?` (new enum, kebab-case raw values
  with Chinese labels), both `var` with `nil` defaults so older
  cores and the sample data still decode.
- `MitmExchangeDetail` gains `reason: String?`; `MitmExchangeAction`
  gains `module: String?` (the module whose line acted) plus a
  static `kindLabel(for:)` so the summary's action kinds can reuse
  the same labels.
- The capture detail page (`MitmExchangeDetailView`) shows the
  reason phrase with the status ("200 OK"), the local answer
  ("本地拒绝" / "本地重定向" / "本地映射" / "脚本应答", or "服务器"
  when the request went to it), the action kinds ("处理动作"), and
  the module on each matched-rule row.

Local verification at the new pin (Linux): the rebase itself is the
verification for the Rust side (all 8 patches apply cleanly, fresh
clone + patches byte-identical to the rebase tree). The `cargo check`
host verification was not re-run this time — the patches are
content-identical to the `0c9788f` versions that passed it, and the
upstream changes in this batch do not touch any patched file. The
macOS runner (which has `xcrun` and the iOS SDK) is the verification
for the full staticlib build, as before.

Note: `Cargo.lock` in the upstream tree is stale against the patched
manifests (patch `01` adds the `bins/ios` member, patch `04` re-sources
nix — neither commit regenerates the lock). Any `cargo` invocation in the
patched tree rewrites it. That is harmless here: the workflows run
`cargo build` without `--locked`, so the runner regenerates the lock
itself. Do not commit a locally regenerated lock into a patch unless the
build is switched to `--locked`.

## Rebase to 646f8c9 (2026-11-23)

Patch `02` needed one hand-resolved conflict; `01`, `03`, `04`, `05`,
`06`, `07`, `08` are content-identical to their `9d1f485` versions
(only the `From` hashes, `index` hashes and hunk line numbers
shifted). The `04` conflict the watch report expected (one context-line
offset) did NOT materialize — the `Cargo.toml` hunk only shifted
302 → 300. New patch commits on top of `646f8c9` in
`/home/hatch/workspace/scratch/v0.2.60/rebase`, regenerated with
`git format-patch 646f8c9`; the regenerated patches applied to a fresh
clone at `646f8c9` produce a tree byte-identical to the rebase tree
(0 diff lines, verified before any `cargo` invocation; no
`Cargo.lock` regeneration involved — never commit it).

Patch `02` conflict, `crates/engine/src/engine/tun.rs`: upstream
deleted the `/// StopTun.` doc comment above `stop_vpn_tun`
(9d1f485 line 108 → 646f8c9 line 108 is the bare `pub async fn`),
and our hunk carried that line as context after the inserted
`start_channel_tun`. Resolved by keeping our `start_channel_tun`
verbatim and NOT re-adding the comment. The `crates/api/Cargo.toml`
hunk auto-merged: upstream added a dependency (`base64`) and gave
`concord-engine` a `features = ["mitm"]` in the region the patch
touches, so only the hunk context lines changed. The patch intent
(`start_channel_tun`, `DeviceSource::Channel`, the packet-channel
FFI) is unchanged.

55 commits since `9d1f485` (2026-11-23 00:45–06:34), dominated by an
API-typing refactor wave (`50ef2b9`, `fd82eed`, `2cff326`: MITM
validate / module views / module status, capture / certificate /
script answers and the probe + profile answers are now typed on the
wire), the engine split into modules (`af2e894`, `171bb13`,
`148c93f`), a QUIC refactor (`462b2e8`, `e1e1b0c`, `4f5e32e`,
`ac0430f`), the TUN/netstack tidy (`f316190`, `2ea8e31`, `bc22dbf`,
`4553f21`), and YAML rulesets moving to `concord-config`
(`1ac6125`). User-visible: `646f8c9` Hysteria / Hysteria2 /
ShadowQUIC send to the peer's credit window (QUIC stability);
`335673c` Hysteria2's initial receive window now takes effect;
`f30896f` a DNS query error names the bad field; `b6e129c` a config
key that defines a YAML anchor is treated as a template (no more
`unknown_key` warning for `rule-anchor` style keys); `02730c7`
building a config no longer drags geo addresses, UA and trust
config into `force`; `f169d89` MITM capture builds the header list
only while capturing; `c00991f` the config schema now lists each
fixed option's legal values. TUN changes are Linux/Android only
(`bc22dbf`, `10e2dbf`, `f316190`, `2ea8e31`); iOS is unaffected.

`schema/api.json` at the new HEAD still has **72 methods** — none
added, removed, or renamed. The change that matters: the 4 MITM
capture methods' results are now strong types instead of the generic
`MitmResult` (`{result: <untyped JSON>}`) — `mitm.runScript` →
`MitmScriptResult` (`{result: MitmScriptOutput {logs: string[],
result?: string, error?: string}}`), `mitm.exchanges` →
`MitmExchangesResult` (`{result: MitmExchangeList}`),
`mitm.exchange` → `MitmExchangeResult` (`{result: MitmExchange |
null}` — null when the capture no longer holds the exchange),
`mitm.body` → `MitmBodyResult` (`{result: MitmBody | null}` —
null when the capture no longer holds the body). `MitmExchangeList`
gains `closed` (the connection had closed when its list was taken,
so the list is whole); `MitmExchange` gains `route`
(`MitmRouteNote`: the rule that decided the request and the chain
it left through, exit first). The v0.2.71 fields are all still on
the wire (`action-kinds`, `answer`, `reason`, per-rule `actions`
with `module`). Also new in the schema: `c00991f` puts each fixed
option's legal values in the config schema — the core side of a
future config-editor dropdown; the App does not build that UI in
this version.

**The Swift side changes for this rebase (v0.2.75):**
- The 4 capture methods now decode typed result wrappers
  (`MitmScriptResult` / `MitmExchangesResult` /
  `MitmExchangeResult` / `MitmBodyResult`, in ConcordClient.swift)
  instead of the generic `ConcordMitmResult` + open-JSON re-decode
  (`JSONValue.decoded(as:)`, removed as unused). `MitmScriptOutput`
  is new (`logs`, optional `result` / `error`).
- `MitmExchangeList` gains `closed: Bool?` (optional-with-default
  so sample data that omits it still decodes).
- `MitmExchangeDetail` (MitmStore.swift) now mirrors the full
  `MitmExchange` wire shape: it gains `actionKinds`, `answer`,
  `host`, `path`, `contentType`, `statusClass`, `kind`, `rewritten`,
  `connectionId`, `app`, and `route` (`ConcordMitmRouteNote`:
  `rule`, `rule-payload`, `chains`), all optional-with-default.
  The v0.2.71 detail fields keep working through it (`reason`,
  per-rule `actions` with `module`) and through the summary
  (`answer`, `actionKinds`).
- `MitmStore` handles the new nulls: `mitm.exchange` / `mitm.body`
  returning `null` now shows "该记录已不在抓包缓存中" /
  "该正文已不在抓包缓存中" instead of a generic decode failure.
  The raw-JSON sections still show the full detail (the typed
  detail round-trips back to JSONValue).
- Sample data returns the typed wrappers (`MitmScriptResult` /
  `MitmExchangesResult` / `MitmExchangeResult` / `MitmBodyResult`);
  `sampleExchangeDetail` (open JSON) is replaced by
  `sampleExchangeDetailTyped` (a `MitmExchangeDetail` with the same
  values). The script-run displays in MitmStore / MitmModulesView /
  MitmScriptsView convert the typed output back to JSONValue, so
  the displayed JSON is unchanged in shape.
- No other Swift changes: every other new schema field is optional
  or ignored by the existing decoders, and no App UI changed.

Local verification at the new pin (Linux): the rebase itself is the
verification for the Rust side (all 8 patches apply cleanly, fresh
clone + patches byte-identical to the rebase tree). The `cargo check`
host verification was not re-run this time — patches `01` / `03` /
`04` / `05` / `06` / `07` / `08` are content-identical to the
`9d1f485` versions that passed it, and patch `02`'s only change is
the deleted `StopTun` comment line (the `start_channel_tun` body
and the `Cargo.toml` additions are unchanged). The macOS runner
(which has `xcrun` and the iOS SDK) is the verification for the full
staticlib build, as before.

Note: `Cargo.lock` in the upstream tree is stale against the patched
manifests (patch `01` adds the `bins/ios` member, patch `04` re-sources
nix — neither commit regenerates the lock). Any `cargo` invocation in the
patched tree rewrites it. That is harmless here: the workflows run
`cargo build` without `--locked`, so the runner regenerates the lock
itself. Do not commit a locally regenerated lock into a patch unless the
build is switched to `--locked`.

## Rebase to b3fab9e (2026-11-23)

All 8 patches apply cleanly to a fresh clone at `b3fab9e`, in order,
with zero rejects and zero hand fixes — every patch is
content-identical to its `646f8c9` version (only the `From` / `index`
hashes and hunk line numbers shifted). Verified in
`/home/hatch/workspace/scratch/v0.2.87/rebase` (fresh clone,
`git checkout b3fab9e`, sequential `git apply --check` + `git apply`
for `01`–`08`, all exit 0; `git diff --check` clean;
`git status --porcelain` shows 24 changed files — 20 modified + 4
new — and no `Cargo.lock` change). The patches were NOT regenerated.

8 commits since `646f8c9` (all 2026-11-23):

- `808d641` perf(anytls): hand received data frames to the relay
  without a copy (zero-copy relay path for AnyTLS).
- `43413e1` style(anytls): order the stream module's imports as
  rustfmt does (import ordering only).
- `92dfece` docs(agents): note the round-position effect on
  Hysteria2 CRR (agent guidance only).
- `b6f59c7` fix(android): link libconcord.so without identical code
  folding (Android link fix; no iOS effect).
- `e32ef81` fix(mitm): say a resource path that is still a URL has
  not been downloaded.
- `2436ece` fix(mitm): read a module's stored files in its preview.
- `7b33294` test(config): keep a module's USER-AGENT and URL-REGEX
  rules (test-only).
- `b3fab9e` test(mitm): write the module samples of the stored-file
  tests neutrally (test-only).

`schema/api.json` is byte-identical between `646f8c9` and `b3fab9e`
(`git diff 646f8c9 b3fab9e -- schema/api.json` empty) — still **72
methods**, none added, removed, or renamed.

Worth adding (both ride along with this rebase, no separate work):

- `2436ece`: `Mitm::read_module` now shows stored local file names
  for downloaded module resources — before, the module preview
  named every fetched script / map-local / jq file by its URL, so
  the host's module page showed them all as missing even though the
  section in force reads the stored files. The preview now names
  them by the files the store keeps (through the same
  `name_stored_files` that `compose` uses); a file not stored yet
  still shows as not downloaded. Verified present in the rebase
  tree: `name_stored_files` in `crates/config/src/mitm/modules.rs`.
- `e32ef81`: an un-downloaded resource error now says "has not been
  downloaded" — before, a module/profile line naming a remote file
  by URL produced a confusing error when the file had not been
  fetched yet. Verified present in the rebase tree: the
  `"{param} {} has not been downloaded"` format string in
  `crates/mitm/src/rules.rs`.

Not necessary: `808d641` (AnyTLS zero-copy — a perf-only core change
that rides along with the rebase; no API or UI surface, no Swift
work), `43413e1` (style only), `92dfece` (docs only),
`b6f59c7` (Android-only), `7b33294` and `b3fab9e` (test-only).

**No Swift changes needed for this rebase.** `api.json` is unchanged
(72 methods, no signature changes), so no new methods to wire and no
decoder changes. The two worth-adding items are core-side behaviour
that the existing Swift MITM module views already display through
`mitm.readModule`.

Local verification approach (Linux): fresh clone + `git apply`, as
above. No `cargo check` re-run — the patches are content-identical
to the `646f8c9` versions that passed host cargo checks, and the
macOS runner (which has `xcrun` and the iOS SDK) is the verification
for the full staticlib build, as before.

## Rebase to fdea08a (2026-11-24)

All 8 patches apply cleanly to a fresh clone at `fdea08a`, in order,
with zero rejects and zero hand fixes — every patch is
content-identical to its `b3fab9e` version. The two known manual
merge points from the `646f8c9` batch did NOT materialize this time:
patch `02`'s `crates/engine/src/engine/tun.rs` doc line and patch
`04`'s `vendor/PATCHES.md` one-line context offset both applied
cleanly, because this batch touches neither file. Verified in
`/home/hatch/workspace/scratch/v0.2.90/rebase` (fresh clone,
`git checkout fdea08a92b5da4c93171161715e48e7f72fcb9a5`, sequential
`git apply` for `01`–`08`, all exit 0; `git diff --check` clean;
`git status --porcelain` shows 24 changed files — 20 modified + 4
new — and no `Cargo.lock` change). The patches were NOT regenerated.

11 commits since `b3fab9e` (2026-11-23 09:54 – 2026-11-24 06:04):

- `0866812` feat(bench): add a page-load workload of concurrent
  HTTPS fetches (bench only).
- `8011658` refactor(tun,netstack): separate queue I/O and TCP
  output scheduling — the 564-line `driver.rs` is split into
  `driver/{rx,tx,dispatch}.rs`; replies/fragments built once, two
  slot strategies shared.
- `cfd9666` perf(tun,netstack): reuse the local TCP lookup when
  delivering a segment; a forwarded packet needs no send resource;
  a TIME_WAIT local connection keeps its owner on a replacement SYN.
- `a0e419e` perf(anytls): let a draining stream read its frames
  with the session's read half — a single draining stream borrows
  the session's read half in its own relay task, saving one Tokio
  task wakeup handoff per frame; the read half is returned on other
  frames, writes, stream end, or session close.
- `8949183` refactor(anytls): box the session's lent read half
  (pure refactor, follows `a0e419e`).
- `c226ca1` feat(bench): report the share of tcp-rr transactions
  slower than `--rr-slow-ms` (bench only).
- `8574eb9` + `2b52539` docs(agents): TUIC send-window measurement
  vs Go; UDP round session hash std vs foldhash (docs only).
- `a9602b8` perf(tunnel): evict one UDP flow per insert into a full
  table, least recently active first — replaces a full-table scan
  evicting the oldest 1/16th; a recency queue tracks last-seen
  activity per flow.
- `edb2924` docs(tunnel): shorten the UDP eviction comments.
- `fdea08a` feat(bench): add udp-multi and udp-crr workloads
  (bench only).

`schema/api.json` is byte-identical between `b3fab9e` and `fdea08a`
(`git diff b3fab9e fdea08a -- schema/api.json` empty) — still **72
methods**, none added, removed, or renamed. No file changed by this
batch is touched by any patch (`git diff --name-only
b3fab9e..fdea08a` vs the patch file list: zero overlap).

Worth adding (all ride along with this rebase, no separate work):

- `a0e419e`: anytls single-stream direct read — download-type
  traffic on anytls nodes is faster with lower CPU on iOS.
  Verified present in the rebase tree: the lent reader in
  `crates/proxy/src/anytls/session.rs` (`poll_lent`).
- `cfd9666`: TCP ingress reuses the local lookup + TIME_WAIT
  replacement-SYN ownership — TUN/TCP hot-path optimisation and a
  correctness fix on the same path iOS uses. Verified present:
  `TIME_WAIT` handling in `crates/netstack/src/tcp/mod.rs`.
- `a9602b8`: UDP NAT per-insert LRU eviction — cheaper and fairer
  when the table is full; DNS, QUIC, game and voice traffic share
  the same UDP NAT on iOS. Verified present: the recency queue and
  `evict_oldest` in `crates/tunnel/src/udp/nat.rs`.
- `8011658`: driver split refactor — no visible function by itself,
  but it is the structural basis for `cfd9666`; rebase after it
  needs a TUN test. Verified present:
  `crates/tun/src/stack/driver/{rx,tx,dispatch}.rs`.

Not necessary: `0866812`, `c226ca1`, `fdea08a` (bench only);
`8574eb9`, `2b52539`, `edb2924` (docs/comments only); `8949183`
(pure refactor, rides along with `a0e419e`).

**No Swift changes needed for this rebase.** `api.json` is unchanged
(72 methods, no signature changes), so no new methods to wire and no
decoder changes. The worth-adding items are core-side behaviour
(performance on paths the existing Swift client already uses).

Local verification approach (Linux): fresh clone + `git apply`, as
above. No `cargo check` re-run — the patches are content-identical
to the `b3fab9e` versions that passed host cargo checks, and the
upstream changes in this batch touch no patched file; the macOS
runner (which has `xcrun` and the iOS SDK) is the verification for
the full staticlib build, as before.

## Rebase to 33904fff (2026-11-25)

All 8 patches apply cleanly to a fresh clone at `33904fff`, in order,
with zero rejects and zero hand fixes — every patch is
content-identical to its `fdea08a` version (only the `From` / `index`
hashes and hunk line numbers shifted: patch `02`'s `live.rs` hunks
410 → 415 and 422 → 427 and its `api.json` hunk 4608 → 4613, patch
`03`'s `device/mod.rs` hunk 315 → 327, patch `06`'s `device/mod.rs`
hunks +5/+5/+12 — all from upstream lines added above the patched
regions). The two known manual merge points from the `646f8c9` batch
did NOT materialize again: patch `02`'s `crates/engine/src/engine/tun.rs`
doc line and patch `04`'s `vendor/PATCHES.md` context offset both
applied cleanly, because this batch touches neither file. Patch `09`
was REMOVED: its content (`2e2cc02`) is now in the core, so leaving
it would fail to apply. Verified in
`/home/hatch/workspace/scratch/v0.2.109/rebase` (fresh clone,
`git checkout 33904fff812041498a5a647930138f5ad4f26013`, sequential
`git apply` for `01`–`08`, all exit 0; `git diff --check` clean;
`git status --porcelain` shows 24 changed files — 20 modified + 4
new — and no `Cargo.lock` change). The patches were regenerated with
`git format-patch 33904fff` from 8 commits on top of the pin; the
regenerated patches applied to a fresh clone at `33904fff` produce a
tree byte-identical to the rebase tree (0 diff lines).

19 commits since `fdea08a` (2026-11-24 – 2026-11-25 12:11), in two
batches. `a5e4e5c` (10 commits, 2026-11-24) is the TUN/driver batch:
`2e2cc02` ends a busy driver pass on the cooperative budget instead
of a round count (the v0.2.101 phone-heating fix, now upstream);
`823b6b6` draws the cooperative budget for each Windows TUN read and
write (Windows only); `9954810` / `01a92a6` / `5aa255b` / `564f71e`
let macOS name the utun when the device name is not a utun unit
(macOS only — iOS never names a device, the NetworkExtension owns
it); `a5e4e5c` lowers the tunables ratchet to 76 (build-only);
`708b55f` / `5aa255b` style, `ca48b70` / `9308b84` docs. `33904fff`
(9 commits, 2026-11-25) is the downloads/URL-test + API batch:
`33904ff` (see below), `ccdca6a` + `b5410bf` (downloads), `1392a8a`
(traffic watch), `78ee46f` / `40631b2` (MITM hostname view),
`09a46c1` / `be665be` (perf), `b55e9b7` (test-only).

`schema/api.json` at the new HEAD still has **72 methods** — none
added, removed, or renamed. Two additive changes, both optional:
`TrafficWatchParams` gains `changesOnly` (`boolean`, default
`false` — from `1392a8a`: send a sample only when it differs from
the last one sent; the default stays one sample per interval), and
`MitmHostItem` gains `reason` (`string | null` — from `78ee46f`:
why a hostname item could not be read) with a reworded description.

Worth adding (all ride along with this rebase, no separate work):

- `33904ff`: group downloads and URL tests now speak HTTP/1.1
  without ALPN, headers in canonical case, as mihomo does — before,
  Concord offered h2 on downloads and wrote lowercase names over
  HTTP/1.1, a request shape no client that passed the same firewall
  rule had. This is the most valuable commit in the range: it
  directly affects the delay test (URL test) and subscription /
  rule-set downloads, the paths most exposed to firewall
  fingerprinting. Verified present in the rebase tree: the
  HTTP/2 path is gone from `crates/group/src/http.rs`
  (`http1::Builder::new().title_case_headers(true)` only, no ALPN
  offered).
- `ccdca6a`: downloads add `Accept: */*` and `Accept-Encoding: gzip`
  and unpack gzip when asked for — a provider behind a web-firewall
  rule answered 403 to Concord alone (missing both headers flags a
  bot); headers a provider names win, and the size limit holds the
  unpacked body. Verified present: the `Accept` / `Accept-Encoding`
  defaults in `crates/engine/src/resources/fetch.rs`.
- `b5410bf`: a refused download (outside 2xx) now logs each hop's
  status + host and the first 4 KiB of the body — a 403 can now be
  told apart as a firewall refusal page vs the origin's, and a
  redirect chain is visible. The error itself keeps mihomo's status
  text, which the host reads.
- `2e2cc02`: the driver cooperative budget (the v0.2.101
  phone-heating fix) is now upstream — no longer a local patch.
  Verified present in the rebase tree: `MAX_ROUNDS` count 0,
  `has_budget_remaining()` in `crates/tun/src/stack/driver.rs`,
  `poll_proceed` + `made_progress()` in
  `crates/tun/src/device/apple.rs`, 76 tunables entries against the
  76 ceiling.
- `78ee46f` + `40631b2`: a MITM hostname line's view lists every
  item in the order written, and an item that could not be read
  carries its `reason` and takes no effect; whitespace in a host is
  named by code point (U+0020 / U+00A0 / U+3000) instead of an
  unreadable `' '`. Surfaces through `mitm.readModule` views the
  app already displays.
- `09a46c1` / `be665be`: perf-only (jq prelude parsed once; a
  regex's syntax tree checked without translating where that cannot
  fail).
- `1392a8a`: `changesOnly` is available (opt-in) — the app does not
  send it yet, so behaviour is unchanged; a future Dashboard
  optimisation (fewer wakeups when the link is idle).

Not necessary: `823b6b6` (Windows TUN only); `9954810` / `01a92a6` /
`564f71e` (macOS utun naming only); `708b55f` / `5aa255b` (style);
`ca48b70` / `9308b84` (docs); `b55e9b7` (test-only); `a5e4e5c`
(xtask ratchet, build-only).

**No Swift changes needed for this rebase.** `api.json` is unchanged
(72 methods, no signature changes), so no new methods to wire and no
decoder changes. `changesOnly` is opt-in with default `false` and
the app does not send it; `MitmHostItem.reason` is optional and
ignored by Swift's synthesized `Codable` (surfacing it in the MITM
hostname view is a future UI touch, not required). The worth-adding
items are core-side behaviour on paths the existing Swift client
already uses.

Local verification approach (Linux): fresh clone + `git apply`, as
above, plus the byte-identical check against the rebase tree. No
`cargo check` re-run — the patches are content-identical to the
`fdea08a` versions that passed host cargo checks, and the upstream
changes in this batch touch no patched file's logic (only line
numbers above the hunks); the macOS runner (which has `xcrun` and
the iOS SDK) is the verification for the full staticlib build, as
before.

## Rebase to 78e16c1 (2026-11-27)

Patches `01` / `03` / `05` / `06` / `07` / `08` / `09` / `10` apply
cleanly to a fresh clone at `78e16c1`, in order, with zero rejects —
every one is content-identical to its `33904fff` version (only the
`From` / `index` hashes and hunk line numbers shifted). Patches `02`
and `04` were reworked (see their rows): `02` needs a one-line
context fix in `crates/api/src/lib.rs` (upstream inserted the
`is_tun_stack` export between `Origin` and `sync`); `04` needs three
mechanical context updates (`Cargo.toml` workspace `exclude` line,
the `[patch.crates-io]` section, the `vendor/PATCHES.md` table row —
upstream vendored `gotatun` + `tokio`). The patches were regenerated
with `git format-patch 78e16c1` from 10 commits on top of the pin in
`/home/hatch/workspace/scratch/rebase-20261127/regen`; the regenerated
patches applied to a fresh clone at `78e16c1` produce a tree
byte-identical to the rebase trial tree
(`/home/hatch/workspace/scratch/v0.2.134/concord-33904fff`, branch
`rebase-trial-78e16c1`, 0 diff lines, `git diff -r --exclude=.git`).
The exact pushed set (repo `01`/`03`/`05`/`06`/`07`/`08`/`09`/`10` +
regenerated `02`/`04`) was verified the same way in a second fresh
clone. The regenerated `02`/`04` diff bodies match the hand-fixed
copies from prep (`02-packet-channel-fixed.patch`,
`04-nix-ios-fix-fixed.patch`) in every added/removed line — the only
differences are hunk-header line numbers and context-window width.

21 commits since `33904fff` (2026-11-21 – 2026-11-26), dominated by
the WireGuard batch (`dada14d` / `f500813` / `5e60fdc` / `4d58934` —
effectively Linux/Android-only on iOS, `UdpBatch` is cfg-gated), the
MITM/config perf batch (`ecde696` / `86b048f` / `addf221` /
`9510bed`), and `daf855b` + `78e16c1`.

`schema/api.json` at the new HEAD still has **72 methods** — none
added, removed, or renamed. Two changes only: the `tun.stack` /
`tunStack` fields are removed (`78e16c1`) and `log.watch` gains an
optional `ignoreLogLevel` (`616b481`, default `false`).

Worth adding (all ride along with this rebase, no separate work):

- `269be55`: the engine drops the DNS upstream connections on a
  network change — the Wi-Fi↔cellular case. The most valuable
  commit in this range for iOS: a network change no longer leaves
  the core dialling DNS over a dead interface.
- `daf855b`: tokio 1.54.1 vendored plus two multi-thread scheduler
  fixes (self-notify on driver wake, spurious wakeup on empty
  queues) — the largest runtime change in this batch, strictly a
  fix, but the one to watch in CI/on-device behaviour.
- `78e16c1`: the core stops reporting mihomo's Mips as its own TUN
  stack — `tun.stack` honesty; the Dashboard "已启用（gvisor）"
  label is a local-setting string and is unaffected.
- `bc75672`: QUIC uses zero-length connection IDs on single-use
  client endpoints — Hysteria2 / TUIC / ShadowQUIC dials.
- `616b481`: `log.watch` can pass the profile's log level and use
  it for `/logs` — a future opt-in (`ignoreLogLevel: true`) so
  `/logs` bypasses the profile's log level like mihomo.
- `3a8dc89`: Hysteria v1 Brutal pacing batched for Quinn timers.
- `3942eb4`: the WireGuard device is stopped before the stack
  channels close (graceful teardown).
- `6f6e982`: an empty rule-provider file parses instead of being
  taken as loaded.

Not necessary: the WireGuard batch (Linux/Android-only on iOS);
`812aa65` (docs); `5e60fdc` / `43ec107` (tests).

**No Swift changes needed for this rebase.** `api.json` is
unchanged (72 methods, no signature changes), so no new methods to
wire and no decoder changes: Swift's synthesized `Codable` ignores
the removed `tun.stack` field (`ConcordTunState.stack` is
`String?`, decodes fine), and `ignoreLogLevel` is optional and the
app does not send it yet.

**141 capabilities: this rebase unblocks nothing new.** `C20-b3`
provider delete/rename, `C21-b1` GEOIP, and `D-RV-X2` rule
`hasMatch` are still absent in the new core; `D-MM-D3/B42` core
module parse (`mitm.readModule` → `asksConsent`,
`mitm.moduleStatus`) and `N1` network changes
(`MitmModuleStatus.hostNetwork`) were already present at the pin;
`D-MV-D2` has no watch API, but `mitm.exchanges` documents a
`since` + `version` incremental-follow protocol, so the 1 s poll
can become a follow loop with no core change.

`Cargo.lock`: 5 lines only (`gotatun`/`tokio` now vendored,
`+ tracing-subscriber`); no version bumps.
`rust-toolchain.toml`: unchanged, Rust 1.100.0. Untouched between
pin and HEAD: `crates/ffi/`, `crates/tun/`, `.github/workflows/`,
`bins/ios/` — zero diff.

Notes: `git diff --check` flags trailing whitespace in the
pristine vendored nix files (doc comments in the upstream nix
0.31.3 archive, e.g.
`vendor/nix-0.31.3-ios/src/sys/socket/addr.rs`) — pre-existing
upstream content, the same as shipped at `33904fff`, not
introduced by our edits; `git apply` warns only. The optional
`ChannelDevice` cooperative-budget draw (upstream macOS/Windows
devices draw on the budget; the channel device does not) was NOT
added in this rebase — future work.

Local verification approach (Linux): fresh clone + `git apply`, as
above, plus the byte-identical check against the rebase trial
tree. No `cargo check` re-run — `01`/`03`/`05`/`06`/`07`/`08`/
`09`/`10` are content-identical to the versions that passed host
cargo checks, and the `02`/`04` rework touches context lines only,
no logic; the macOS runner (which has `xcrun` and the iOS SDK) is
the verification for the full staticlib build, as before.

## Rebase to 382aeab (2026-11-27)

Patches `01` / `03` / `04` / `05` / `06` / `07` / `08` / `09` apply
cleanly to a fresh clone at `382aeab`, in order, with zero rejects.
Patches `02` and `10` were reworked (see below); every other patch
is content-identical to its `78e16c1` version (only the `From` /
`index` hashes and hunk line numbers shifted). The patches were
regenerated with `git format-patch 382aeab` from 10 commits on top
of the pin in
`/home/hatch/workspace/scratch/v0.2.134/concord-33904fff` (branch
`rebase-trial-382aeab`); the regenerated patches applied to a fresh
clone at `382aeab` produce a tree byte-identical to the rebase
trial tree (`diff -r --exclude=.git`, 0 lines). The exact pushed
set (the regenerated files in this directory) was verified the
same way in a second fresh clone.

- `02` REWORKED (2 hunks): `crates/api/Cargo.toml` — `f74d2b9`
  inserted `tokio-util` between `tokio` and `futures-util`, breaking
  the after-context; re-anchored with `tokio-util` as a context
  line, the added `concord-tun` line unchanged.
  `crates/api/src/lib.rs` — `5fff3e4` deleted the
  `is_tun_stack` export (and the `concord_common::sync` re-export
  is gone too); `f74d2b9` added `pub use
  concord_engine::ControllerCors;` in the same region.
  Re-anchored `mod channels;` / `pub use channels::PacketChannels;`
  against the new context. The `engine/tun.rs` hunk the watch
  report flagged applies as-is — no third conflict.
- `04` NO REWORK NEEDED: the watch report's expected failures at
  root `Cargo.toml:32` and `vendor/PATCHES.md:32` did not
  materialize — neither context moved between `78e16c1` and
  `382aeab` (OpenVPN only added `lzokay-native` to the deps
  section; the `a8950b3` tokio `yield_now` rows are upstream
  content already present in `vendor/PATCHES.md` at the pin,
  preserved intact). The vendored nix copy is unchanged.
- `10` REWORKED (1 hunk, NOT in the watch report): `f74d2b9`
  replaced the controller's `CancellationToken` `stop` field with
  a `Tasks` `sessions` field, so `stream::respond(request, values,
  self.stop.clone())` became `stream::respond(request, values,
  &self.sessions)` in the traffic/memory/logs arms — the
  route-insertion hunk's context no longer matched. Re-anchored
  on the `&self.sessions` line; the added lines are identical
  (import, route, match arm, `services` fn). `ServicesParams`
  (`crates/proto/src/types/probe.rs:43`) and `probe_services`
  (`crates/api/src/control/proxy.rs:145`) are unchanged upstream.

8 commits since `78e16c1` (2026-11-26 – 2026-11-27): the OpenVPN
outbound (`b6443a4`, ~3800 lines, new dep `lzokay-native` 0.2.1
for comp-lzo decompression), the tokio `yield_now` wake fix
(`a8950b3`, TUN UDP CPU/GB −12%), trust-boundary hardening
(`9ba20ac`, MITM body streamed, FFI null guards), VMess / gun /
XHTTP / mux perf alignment (`382aeab`, `904b497`), Go-only config
keys inert (`5fff3e4`), refactor (`f74d2b9`), OpenVPN perf docs
(`3f32c03`).

`schema/api.json` at the new HEAD still has **72 methods** —
byte-identical method-name set to `78e16c1`, none added, removed,
or renamed. **The Swift side needs no changes for this rebase.**
`schema/config-schema.json` only moves the Go-only keys
(`geodata-mode`, `geodata-loader`, `geosite-matcher`,
`etag-support`, `tun.stack`, `gso-max-size`) to the `inert` tier
(`5fff3e4`); the Swift client does not read it, and our config
sends none of those keys.

`Cargo.lock`: 24 lines (`+23/−1`, `lzokay-native` 0.2.1 added;
no other version bumps). `rust-toolchain.toml`: unchanged, Rust
1.100.0. Untouched between pin and HEAD: `bins/ios/` — zero
diff. `crates/ffi/` changed only by `9ba20ac` (null guards in
`abi.rs`, `Cargo.toml` +1 line) — patch `07` touches only
`bins/ios/src/bridge.rs`, so no conflict.

Notes: `git diff --check` flags trailing whitespace in the
pristine vendored nix files (doc comments in the upstream nix
0.31.3 archive) — pre-existing upstream content, the same as
shipped at `78e16c1` and `33904fff`, not introduced by our edits;
`git apply` warns only.
