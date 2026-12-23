#!/usr/bin/env bash
# Run four local Rust v1 archives against their recorded Racket v2 controls.
set -euo pipefail
if [[ $# -lt 2 || $# -gt 3 ]]; then
    echo "Usage: $0 ARENA FROZEN_MATCHPLAY [smoke|full]" >&2
    exit 2
fi
case "${3:-smoke}" in
    smoke) limit=1024 ;;
    full) limit=33600 ;;
    *) echo "Choose smoke or full." >&2; exit 2 ;;
esac
arena=$(realpath -e "$1")
binary=$(realpath -e "$2")
root=$(realpath "$(dirname "$0")/../..")
cd "$root"
checks="$arena/eval-loop/runtime/checks"
run=$(mktemp -d "$checks/side-by-side.XXXXXXXX")
echo "Local run in $run"
tools=crates/mothman/tools
options=(--support-tech --wait-for-support)
python3 -B "$tools/stage_native_v1.py" "$binary" "$run/slots" "${options[@]}"
v="$run/versus"
python3 -B "$tools/stage_comparison.py" "$run/slots" "$v" "${options[@]}" \
    --reference "$arena/eval-loop/runtime/release/reference.json" \
    --map "$arena/maps/AcropolisAIE.SC2Map" --seed 6791
python3 -B tools/run-local-sc2-arena.py --repo-dir "$v" --arena-dir "$v" \
    --roster "$arena/bots/roster.json" --match-file "$v/matches.json" \
    --mothman-mode zip --maps all --container-runtime podman --network none \
    --concurrency 4 --schedule-order sequential --max-game-time "$limit" \
    --timeout-sec 540 --run-id comparison
PYTHONPATH="$arena/pylibs" python3 -B tools/eval-loop/native_round_review.py \
    "$v/runs/comparison" --require-four-exits > "$run/review.json"
echo "Verified all four Rust reports against their replays in $run/review.json"
