#!/bin/sh
# fetch-ca-bundle.sh — download the Mozilla CA bundle the Dart side trusts
# for the core's HTTPS (rule-provider / GeoIP downloads).
#
# Dart loads it in lib/common/http.dart (trustCoreRoots) from the asset
# `concord/assets/ca-certificates.crt`. The file does not exist in the
# FlClash repo; CI downloads it before `flutter build` (same source and
# checksum as the SwiftUI ios.yml step).
#
# Usage: sh tools/fetch-ca-bundle.sh
# Output: concord/assets/ca-certificates.crt
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT="$ROOT/concord/assets/ca-certificates.crt"
URL="https://curl.se/ca/cacert-2026-09-25.pem"
SHA256="a41b5d356aea97a529fe27e0f7316d2f9d946d75927476cf9cf1b90637d00505"

mkdir -p "$(dirname "$OUT")"
curl -fsSL "$URL" -o "$OUT"
echo "$SHA256  $OUT" | sha256sum -c -
ls -lh "$OUT"
