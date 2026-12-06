# iOS egress and runtime-control repair

## Baseline and scope

- Flutter fork: `de0c81626cc5f877113f9614b944365bcb4b3e41` (v0.1.27), not the SwiftUI repository.
- Concord core remains pinned to `core/UPSTREAM_REF`; new core changes are additive patches after the existing 01–13 sequence.
- A dedicated repair branch is used. This work does not require changing `main` or publishing a GitHub Release.

## Confirmed defects

1. The extension accepted the startup profile and overlay but discarded `setupParams.selection` before its real `config.apply`. AppCore and TunnelCore use different homes. An offline node selection was therefore not guaranteed to be the selection used when the VPN started.
2. v0.1.27 redirected `probe.outboundIp` to a Runner `URLSession` over the mixed proxy. A nonempty named `proxy` was not actually pinned; the answer's chain label and empty route-hit arrays were manufactured by the bridge. This violated the probe API even though a rule-routed dashboard request need not always exit through the node selected on one group page.
3. Snapshot and controller workarounds covered only part of the protocol. Runtime `config.*`, initialization and file operations could still use the provider-message channel whose failure had previously been observed on-device. Transport failures were localized as proof that the core engine was stopped, which is not what those failures establish.
4. A successful cached IP, or an older in-flight probe, could survive a node selection until a later route snapshot changed its version.

## Required semantics

- Runtime mutations must reach the serving TunnelCore while the VPN is connected. A failed tunnel command must not silently run against AppCore and return success.
- File-only operations may use an independently initialized AppCore without starting a second proxy engine.
- The replacement control transport must retain real JSON-RPC results and errors, isolate tunnel boot and Runner generations, bound disk/memory use, retain cancellation, and avoid replaying ambiguous writes.
- Startup selection must be consumed by the extension's actual core apply, including staged fallback, not only stored in a file.
- Outbound IP and route checking must use the serving core's prober and return its actual body, source, chain, hits and route stamp. No node name, flag or selected group can substitute for measured IP/GeoIP.
- A selection retires old IP answers immediately and triggers a new probe after settling. A pre-selection completion must not restore a stale IP.
- A transport error is reported as inability to communicate with the core, not as evidence that its engine is stopped.

## Validation layers

The workflow includes full Dart analysis/tests, extracted **production** Swift helper tests, a real patched-core controller route integration suite, and the complete arm64 iOS build. Mock URL responses or DTO round trips alone do not prove that a probe went through a requested node.

CI success is not physical-device acceptance. The delivered build report must identify the exact source SHA, required job results, artifact ID, app and extension versions, package checksum, and the limits of the verification actually performed.

## On-device acceptance

Use two distinguishable working exits A and B and record the actual core route/chain together with the echo response:

1. VPN off: select B, then start. Repeat with an older selection A already persisted by the tunnel.
2. VPN connected: change A→B and quickly A→B→A. Old in-flight IP results must not return after the pick; the next new connection must reflect the authoritative core selection.
3. Rule routing: distinguish `MATCH→G→B`, an echo-domain rule choosing A, explicit pinned B, and DIRECT. A rule-specific exit is not necessarily a routing bug.
4. Reopen the app while the VPN remains connected. Change mode and reload configuration: no false engine-stopped banner, no write acknowledged by the wrong core.
5. Test stop/restart, app relaunch, foreground/background and lock/unlock. Old commands and replies must not cross boot/generation boundaries, and pending files/mappings must eventually clear.
6. Inspect error diagnostics if IPC, controller authorization or mailbox readiness fails. Do not infer liveness from old RSS/snapshot files alone.

A node marketed as Japanese may have a different physical egress, and GeoIP databases may disagree. Preserve the measured answer rather than forcing it to match the node's display name.
