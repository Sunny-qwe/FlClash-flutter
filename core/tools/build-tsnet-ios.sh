#!/bin/sh
# build-tsnet-ios.sh — builds the Go Tailscale library as a static archive for iOS.
#
# Upstream's crates/tsnet/go/build.sh only builds c-shared (.dylib/.so): a dynamic
# library cannot load on iOS outside the signed bundle, and the staged temp-dir copy
# the dlopen path uses is unsigned code. So iOS links the library statically into
# the Concord cdylib instead (patch 13, crates/tsnet/build.rs). This script builds
# that archive: GOOS=ios GOARCH=arm64, -buildmode=c-archive, with a clang wrapper
# that targets the iphoneos SDK. It runs on the macOS CI runner, before the
# "Build Concord dylib" step — patch 13's build.rs fails the dylib build loudly
# when the archive is absent.
#
# Usage: bash core/tools/build-tsnet-ios.sh
#   Env: UPSTREAM_DIR (default: core/upstream, the upstream Concord checkout),
#        TSNET_OUT_DIR (default: $UPSTREAM_DIR/target/tsnet-ios),
#        GO (default: go), GOFLAGS / GOPROXY pass through.
#   Output: $TSNET_OUT_DIR/libconcord_tsnet.a (+ the generated .h, removed).
set -eu

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
UPSTREAM_DIR=${UPSTREAM_DIR:-"$ROOT/core/upstream"}
GO_DIR="$UPSTREAM_DIR/crates/tsnet/go"
OUT_DIR=${TSNET_OUT_DIR:-"$UPSTREAM_DIR/target/tsnet-ios"}
GO=${GO:-go}

command -v "$GO" >/dev/null || { echo "build-tsnet-ios.sh: the Tailscale library needs a Go toolchain (go on PATH, or GO)" >&2; exit 1; }
command -v xcrun >/dev/null || { echo "build-tsnet-ios.sh: xcrun not found; this script runs on a macOS runner with Xcode selected" >&2; exit 1; }
[ -d "$GO_DIR" ] || { echo "build-tsnet-ios.sh: no Go sources at $GO_DIR (upstream checkout missing or patches not applied)" >&2; exit 1; }

# The library's bytes depend on the compiler: go.mod's toolchain line names the
# one release builds use (same check as upstream crates/tsnet/go/build.sh).
want=$(sed -n 's/^toolchain //p' "$GO_DIR/go.mod")
have=$(GOTOOLCHAIN=local "$GO" env GOVERSION)
# The workflow pins an older Go than go.mod's toolchain (7305c410 wants
# go1.27.5, the workflow installs 1.27.3 and cannot be API-pushed):
# let Go fetch the named toolchain instead of failing the build.
if [ "$have" != "$want" ]; then
  echo "build-tsnet-ios.sh: fetching $want (have $have)"
  GOTOOLCHAIN="$want" "$GO" version >/dev/null
fi

SDKROOT=$(xcrun --sdk iphoneos --show-sdk-path)
test -n "$SDKROOT" || { echo "build-tsnet-ios.sh: iphoneos SDK not found" >&2; exit 1; }

# cgo needs a C compiler that targets arm64-apple-ios; the stock clang targets
# the macOS host. A wrapper keeps the target and sysroot in one place.
WRAPPER_DIR=$(mktemp -d)
trap 'rm -rf "$WRAPPER_DIR"' EXIT
WRAPPER="$WRAPPER_DIR/clang-ios.sh"
cat > "$WRAPPER" <<EOF
#!/bin/sh
exec xcrun --sdk iphoneos clang --target=arm64-apple-ios -isysroot "$SDKROOT" "\$@"
EOF
chmod +x "$WRAPPER"

mkdir -p "$OUT_DIR"
out=$(cd "$OUT_DIR" && pwd)
cd "$GO_DIR"
tags=$(tr '\n' ' ' < omit-tags.txt)
CGO_ENABLED=1 GOOS=ios GOARCH=arm64 GOTOOLCHAIN="$want" CC="$WRAPPER" "$GO" build \
    -buildmode=c-archive -trimpath -buildvcs=false -tags "$tags" \
    -ldflags "-s -w -buildid=" -o "$out/libconcord_tsnet.a" .
rm -f "$out/libconcord_tsnet.h"

test -f "$out/libconcord_tsnet.a" || { echo "build-tsnet-ios.sh: archive not produced" >&2; exit 1; }
lipo -info "$out/libconcord_tsnet.a" | grep -q "arm64" || { echo "build-tsnet-ios.sh: archive is not arm64:" >&2; lipo -info "$out/libconcord_tsnet.a" >&2; exit 1; }
# The eleven CTS ABI entry points patch 13 binds (crates/tsnet/src/static_link.rs).
missing=""
for sym in cts_abi_version cts_rx_ring_layout cts_start cts_rx_ring_acquire cts_rx_ring_release cts_rx_space cts_send cts_query_dns cts_control cts_link_changed cts_stop; do
    nm -gU "$out/libconcord_tsnet.a" 2>/dev/null | grep -q " _${sym}$" || missing="$missing $sym"
done
if [ -n "$missing" ]; then
    echo "build-tsnet-ios.sh: archive is missing CTS symbols:$missing" >&2
    exit 1
fi
ls -lh "$out/libconcord_tsnet.a"
echo "$out/libconcord_tsnet.a"
