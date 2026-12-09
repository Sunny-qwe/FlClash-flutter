These are protocol-conformant replay examples, not captured real-device frames.
They follow Concord pinned by core/UPSTREAM_REF:
21298c6d858202f06d9576e16a225b0997058a26.

Sources verified from that exact upstream tarball:
- crates/rpc/src/envelope.rs: result/error envelopes; $/event params use sub, seq, data.
- crates/rpc/src/session.rs: stream reply result has sub and optional snapshot;
  credit params are sub,n; cancel params name the opening request id.
- crates/api/src/control/network.rs: route.watch returns Some(RouteStamp).
- crates/api/src/control/proxy.rs: delay.run returns None snapshot.
- crates/proto/src/types/common.rs: RouteStamp epoch,version,running.
- crates/proto/src/types/live.rs: DelayRunEvent type=result/done with flat result fields.
- crates/proto/src/types/probe.rs and crates/api/src/convert/probe.rs:
  outboundIp route epoch/version are flat, nodeHits is camelCase;
  route.check returns epoch,version,held (no running).

The example names/IP/body/delay values are deterministic test data. 203.0.113.7
is a documentation address: tests exercise decoding, not the Rust public-IP
filter or live connectivity. These tests replay complete envelopes through
CoreClient and RpcCoreApi rather than bypassing them with pre-decoded DTOs.

memory_stats.json follows the same pin plus local patches 09 and 11:
- crates/api/src/control/lifecycle.rs::core_stats returns CoreStats directly.
- crates/engine/src/engine/views.rs::memory_stats reads platform resident_memory.
- crates/proto/src/types/config.rs defines rss as u64; patch 11 adds tun_rx_packets.
- crates/proto/src/types/mod.rs dto! serializes field names with camelCase.
- Patch 09 supplies the iOS Mach RSS implementation; neither patch nests stats.
The 48 MiB/99 numbers are deterministic examples, not captured device values.
hostProcess is not a Rust field: the iOS bridge adds app/tunnel after routing.
Desktop/Rust replies legitimately omit it and continue to decode as unknown.
