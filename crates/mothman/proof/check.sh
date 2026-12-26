#!/usr/bin/env bash
# Run with ANTT_ROOT pointing at the antt directory of anthropics/rattle.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${ANTT_ROOT:?Set ANTT_ROOT to the pinned Rattle checkout under antt}"
root=$(realpath "$ANTT_ROOT")
test -d "$root/lib/src"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ANTT_CACHE_DIR="$work/cache"
mkdir -p "$work/src" "$ANTT_CACHE_DIR"
python3 - "$root" > "$work/antt-project.json" <<'PY'
import json, sys
print(json.dumps({"name": "mothman", "mounts": {"std": sys.argv[1] + "/lib", "native": sys.argv[1] + "/lib/native"}, "native-extensions": ["nat"]}))
PY
cp proof/src/*.antt "$work/src/"
cargo run --locked --quiet --example proof_cases >> "$work/src/Lib.antt"
test "$(grep -c '^ahead[0-9]* :' "$work/src/Lib.antt")" -eq 8
test "$(grep -c '^ledger[0-9]* :' "$work/src/Lib.antt")" -eq 16
test "$(grep -c '^charge[0-9]* :' "$work/src/Lib.antt")" -eq 5
test "$(grep -c '^case[0-9]* :' "$work/src/Lib.antt")" -eq 40
test "$(grep -c '^ack[0-9]*[a-z]* :' "$work/src/Lib.antt")" -eq 80
test "$(grep -c '^waypoint[0-9]* :' "$work/src/Lib.antt")" -eq 8
test "$(grep -c '^exit[0-9]* :' "$work/src/Lib.antt")" -eq 16
test "$(grep -c '^supply[0-9]* :' "$work/src/Lib.antt")" -eq 12
test "$(grep -c '^step[0-9]* :' "$work/src/Lib.antt")" -eq 16
test "$(grep -c '^shot[0-9]* :' "$work/src/Lib.antt")" -eq 16
test "$(grep -c '^armyCase[0-9]* :' "$work/src/Lib.antt")" -eq 176
test "$(grep -c '^raidCase[0-9]* :' "$work/src/Lib.antt")" -eq 16
test "$(grep -c '^placementCase[0-9]* :' "$work/src/Lib.antt")" -eq 16
test "$(grep -c '^recallCase[0-9]* :' "$work/src/Lib.antt")" -eq 16
cd "$work"
antt check src
antt-core --allow-native-ext nat --show mothman.protected "$ANTT_CACHE_DIR" > "$work/checked"
antt-core --allow-native-ext nat --show mothman.armyExactPair "$ANTT_CACHE_DIR" > "$work/checked-army"
antt-core --allow-native-ext nat --show mothman.OpeningProgress.openingProgress "$ANTT_CACHE_DIR" > "$work/checked-opening"
antt-core --allow-native-ext nat --show mothman.keepWhenFinishable "$ANTT_CACHE_DIR" > "$work/checked-raid"
antt-core --allow-native-ext nat --show mothman.rejectExactCenter "$ANTT_CACHE_DIR" > "$work/checked-placement"
antt-core --allow-native-ext nat --show mothman.keepFighting "$ANTT_CACHE_DIR" > "$work/checked-regroup"
echo 'AnTT checked the order and budget invariants, 8 spending forecasts, 16 paired purchases, 5 metering rules, 40 decisions, 80 acknowledgements, 8 waypoint cases, 16 releases, 12 supply transitions, 16 reload decisions, 16 splash comparisons, 176 first-army transitions, the conditional opening progress theorem, and all 16 cases each for Rust raid withdrawal, placement rejection and army recall. Core checked the proof cache.'
