#!/usr/bin/env bash
# Run local Rust v1 archives against their recorded Racket v2 controls.
set -euo pipefail
if [[ $# -lt 2 || $# -gt 4 ]]; then
    echo "Usage: $0 ARENA FROZEN_MATCHPLAY [smoke|full] [Mothman-{P,T,Z,X}]" >&2
    exit 2
fi
case "${3:-smoke}" in
    smoke) limit=1024 ;;
    full) limit=33600 ;;
    *) echo "Choose smoke or full." >&2; exit 2 ;;
esac
stage=()
review=(--require-four-exits)
games=4
if [[ $# -eq 4 ]]; then
    [[ "$4" =~ ^Mothman-[PTZX]$ ]] || { echo "Choose a v1 slot." >&2; exit 2; }
    stage=(--candidate "$4")
    review=("${stage[@]}")
    games=3
fi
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
    --map "$arena/maps/AcropolisAIE.SC2Map" --seed 6791 "${stage[@]}"
python3 -B tools/run-local-sc2-arena.py --repo-dir "$v" --arena-dir "$v" \
    --roster "$arena/bots/roster.json" --match-file "$v/matches.json" \
    --mothman-mode zip --maps all --container-runtime podman --network none \
    --concurrency "$games" --schedule-order sequential --max-game-time "$limit" \
    --timeout-sec 540 --run-id comparison
PYTHONPATH="$arena/pylibs" python3 -B tools/eval-loop/native_round_review.py \
    "$v/runs/comparison" "${review[@]}" > "$run/review.json"
echo "Verified all $games Rust reports against their replays in $run/review.json"
