#!/bin/sh
# fetch-concord-test-fixtures.sh — download the two Concord core files the
# config-golden tests read from disk (tool/src/concord_schema.dart loads
# them by relative path; they live in the core repo, not in FlClash).
#
#   concord/schema/config-schema.json
#   concord/schema/api.json
#   concord/crates/config/tests/golden/empty.json
#
# All are pinned to core/UPSTREAM_REF. These are test fixtures only — the
# real core checkout for CI goes to core/upstream/ (see core/README.md).
#
# Usage: sh tools/fetch-concord-test-fixtures.sh
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
PIN=$(cat "$ROOT/core/UPSTREAM_REF")
BASE="https://raw.githubusercontent.com/concord-net/concord/$PIN"

mkdir -p "$ROOT/concord/schema" "$ROOT/concord/crates/config/tests/golden"
curl -fsSL "$BASE/schema/config-schema.json" -o "$ROOT/concord/schema/config-schema.json"
curl -fsSL "$BASE/schema/api.json" -o "$ROOT/concord/schema/api.json"
curl -fsSL "$BASE/crates/config/tests/golden/empty.json" -o "$ROOT/concord/crates/config/tests/golden/empty.json"
ls -lh "$ROOT/concord/schema/config-schema.json" "$ROOT/concord/schema/api.json" "$ROOT/concord/crates/config/tests/golden/empty.json"
