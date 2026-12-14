#!/bin/bash
# Package the Concord core dylib as ConcordCore.framework for Xcode.
# Input : core/upstream/target/aarch64-apple-ios/release/libconcord_ios.dylib
# Output: ios/build/Frameworks/ConcordCore.framework/{ConcordCore, Info.plist}
#   (ios/build/Frameworks is what the Runner project's FRAMEWORK_SEARCH_PATHS
#   points at: $(SRCROOT)/build/Frameworks.)
# Run in CI after `cargo build -p concord-ios`, before xcodebuild.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DYLIB="$REPO_DIR/core/upstream/target/aarch64-apple-ios/release/libconcord_ios.dylib"
OUT="$REPO_DIR/ios/build/Frameworks/ConcordCore.framework"
VERSION="${MARKETING_VERSION:-${FLUTTER_BUILD_NAME:-0.1.0}}"

test -f "$DYLIB" || { echo "missing dylib: $DYLIB"; exit 1; }
mkdir -p "$OUT"
cp "$DYLIB" "$OUT/ConcordCore"

# The dylib must be found through @rpath from both the app and the appex.
install_name_tool -id "@rpath/ConcordCore.framework/ConcordCore" "$OUT/ConcordCore"

cat > "$OUT/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>ConcordCore</string>
	<key>CFBundleIdentifier</key>
	<string>com.flclash.ios.sunny.ConcordCore</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>ConcordCore</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>$VERSION</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>MinimumOSVersion</key>
	<string>17.0</string>
</dict>
</plist>
EOF

# Verify: arm64, install name, and the 9 C ABI symbols Swift needs
# (concord_start + the concord_* the FFI wrapper forwards to).
lipo -info "$OUT/ConcordCore"
otool -D "$OUT/ConcordCore"
for sym in _concord_start _concord_open_callback _concord_send _concord_close \
           _concord_adopt_fd _concord_packet_channel_open _concord_packet_write \
           _concord_packet_read _concord_packet_channel_close; do
  nm -gU "$OUT/ConcordCore" | grep -q " $sym\$" || { echo "MISSING SYMBOL: $sym"; exit 1; }
done
echo "ConcordCore.framework OK: $(ls -lh "$OUT/ConcordCore" | awk '{print $5}') bytes"
