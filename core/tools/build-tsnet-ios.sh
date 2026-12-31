#!/bin/sh
# Stub: Concord be7821a7 replaced the Go tsnet library with a Rust
# Tailscale node (crates/tailscale), so there is no Go archive to
# build. Kept as a no-op so existing CI steps that call this script
# keep working until the workflow drops them.
echo "build-tsnet-ios.sh: no-op (Rust Tailscale since be7821a7)"
exit 0
