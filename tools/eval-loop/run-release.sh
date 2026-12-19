#!/usr/bin/env bash
# Invoked by the arena account. This workspace is reserved for the publisher.
set -euo pipefail
umask 077
cd "$(dirname "$0")"
loop=$PWD
state="$loop/runtime/release"
arena=$(dirname "$loop")
workspace="$arena/arena-release-ws"
mkdir -p "$state"
exec 9>"$state/lock"
flock -n 9 || exit 0
step="Checking host access"
zo=
show_release_step() {
    step=$1
    printf '%s\n' "$step"
    python3 -B "$loop/arena_release.py" status "$state" "$step"
}
finish_release() {
    code=$?
    if [[ -n "${zo:-}" ]]; then
        rm -rf -- "$zo"
        rm -f -- "$workspace/ladder/.cache/mothman_standalone_elf"
    fi
    if ((code != 0)); then
        python3 -B "$loop/arena_release.py" status "$state" "Held during $step. See the mothman-release service log."
    fi
}
trap finish_release EXIT
show_release_step "Checking host access"
gh auth status --hostname github.com >/dev/null 2>&1
python3 -B - <<'PY'
import socket
with socket.socket() as s:
    s.bind(("127.0.0.1", 0))
    s.listen()
PY
cd "$HOME/repos/mothman-sc2-bot"
jj git remote list >"$state/remotes"
grep -Eq '^origin[[:space:]]+(https://github.com/|git@github.com:)sticklane/mothman-sc2-bot(\.git)?$' "$state/remotes"
if [[ ! -d "$workspace/.jj" ]]; then
    jj workspace add --name arena-release -r main "$workspace"
fi
cd "$workspace"
jj log -r main --no-graph -T 'commit_id ++ "\n"' >"$state/main"
read -r head <"$state/main"
[[ "$head" =~ ^[a-f0-9]{40}$ && $(wc -l <"$state/main") == 1 ]]
show_release_step "Checking for an unfinished upload"
python3 -B "$loop/arena_release.py" mode "$state" "$head" >"$state/mode"
read -r mode <"$state/mode"
if [[ "$mode" == resume ]]; then
    show_release_step "Resuming upload verification"
    python3 -B - "$state/pending.json" >"$state/committed" <<'PYTHON'
import json, sys
from pathlib import Path
print(json.loads(Path(sys.argv[1]).read_text())["head"])
PYTHON
else
    [[ "$mode" == build ]]
    show_release_step "Checking the committed bot source"
    jj diff --summary >"$state/changes"
    if [[ -s "$state/changes" ]]; then
        echo "The release workspace contains existing changes. Inspect $state/changes before retrying." >&2
        exit 1
    fi
    jj log -r '@-' --no-graph -T 'commit_id ++ "\n"' >"$state/base"
    if ! cmp -s "$state/main" "$state/base"; then
        jj new main
    fi
    python3 -B "$loop/rollout.py" prepare "$state" "$head" >"$state/selection"
    read -r selection <"$state/selection"
    if [[ "$selection" == hold ]]; then exit 0; fi
    files=(ladder/Mothman-{Z,T,P,X}.zip)
    build=$head
    if [[ "$selection" == repair ]]; then
        build=a548758c6715f8db62264c16b53a106171b117f6
    else
        [[ "$selection" =~ ^[a-f0-9]{40}$ ]]
        build=$selection
        files+=(ladder/challenger.json)
    fi
    if [[ "$build" != "$head" ]]; then jj new "$build"; fi
    show_release_step "Reviewing gameplay changes and running bot tests"
    jj diff --git --from main@origin --to "$build" lib builds bots sim >"$state/game.diff"
    python3 tools/audit-generality-layering.py --diff-file "$state/game.diff" --require-all-owm-dims --strict-pro-constants --require-perception
    zo=$(mktemp -d /tmp/lane_release_XXXXXXXX_zo)
    export TMPDIR="$zo" PLTCOMPILEDROOTS="$zo:" MOTHMAN_BUILD_VERSION="${build:0:12}"
    # Racket CS otherwise interprets large functions in the runtime and
    # tactics modules. Compile tests and the packaged bot with the same limit.
    export PLT_CS_COMPILE_LIMIT=1000000
    # Compile the same dynamic sub-suites the full runner will load.
    checks=(tests/{patch-valuation,chrono-priorities,first-wall-pylon,air-raid-shelter,spine-recovery,worker-defense-rotation,defender-return,l87-owm-full-belief-telemetry,owm-upgrade-evidence,evac-arrival,l89-transport-nydus,l91-protoss-energy-wall-prism,opening-raider,wall-builder,proxy-production}-test.rkt)
    raco make -j 3 ladder/build-aiarena-zip.rkt tests/run-all-tests.rkt
    racket tests/run-all-tests.rkt --list >"$state/suites"
    mapfile -t tests <"$state/suites"
    raco make -j 3 "${checks[@]}" "${tests[@]}"
    # Top-level RackUnit failures and custom runners must both stop packaging.
    # The native smoke tests append match summaries even on failed runs.
    # Preserve the pinned source tree for packaging and for the next attempt.
    (
        telemetry=data/racket_native_match_telemetry.jsonl
        cp -p -- "$telemetry" "$zo/telemetry"
        trap 'cp -p -- "$zo/telemetry" "$telemetry"' EXIT
        raco test --direct ++arg --full tests/run-all-tests.rkt &&
        raco test "${checks[@]}"
    ) 2>&1 | tee "$state/test.log"
    if grep -Eq '^FAILURE|^ERROR|^FAIL |[1-9][0-9]* failed|[1-9][0-9]* failure\(s\)' "$state/test.log"; then exit 1; fi
    show_release_step "Building $MOTHMAN_BUILD_VERSION and verifying SC2 startup"
    racket ladder/build-aiarena-zip.rkt --all-races
    show_release_step "Checking all four races and their cheese packages"
    python3 -B "$loop/arena_release.py" smoke "$state" "$MOTHMAN_BUILD_VERSION"
    if [[ "$selection" != repair ]]; then
        python3 -B "$loop/rollout.py" certify "$state" "$head"
    fi
    jj status
    jj diff --summary >"$state/changes"
    python3 -B - "$state/changes" "$selection" <<'PY'
from pathlib import Path
import sys
files = set(Path(sys.argv[1]).read_text().splitlines())
if sys.argv[2] != "repair":
    if not ({"A ladder/challenger.json", "M ladder/challenger.json"} & files):
        sys.exit("Missing release evidence")
    files = {name for name in files if not name.endswith(" ladder/challenger.json")}
if files != {"M ladder/Mothman-" + k + ".zip" for k in "ZPTX"}:
    sys.exit("Unexpected package changes")
PY
    jj log -r main --no-graph -T 'commit_id ++ "\n"' >"$state/current"
    sha256sum -- "${files[@]}" >"$state/verified-files"
    if ! cmp -s "$state/main" "$state/current"; then
        read -r current <"$state/current"
        [[ $(wc -l <"$state/current") == 1 ]]
        python3 -B "$loop/arena_release.py" same-release "$state" "$head" "$current"
        head=$current
    fi
    if [[ "$build" != "$head" ]]; then
        jj rebase -r @ -d "$head"
        jj log -r '@ & conflicts()' --no-graph -T commit_id >"$state/conflicts"
        [[ ! -s "$state/conflicts" ]]
    fi
    jj diff --summary >"$state/rechecked"
    cmp "$state/changes" "$state/rechecked"
    sha256sum --check "$state/verified-files"
    jj log -r main --no-graph -T 'commit_id ++ "\n"' >"$state/precommit"
    cmp "$state/current" "$state/precommit"
    jj commit -m "Release verified Mothman packages from $MOTHMAN_BUILD_VERSION" "${files[@]}"
    jj log -r @- --no-graph -T 'commit_id ++ "\n"' >"$state/committed"
    read -r head <"$state/committed"
    [[ "$head" =~ ^[a-f0-9]{40}$ && $(wc -l <"$state/committed") == 1 ]]
    jj bookmark set main -r @-
    python3 -B "$loop/arena_release.py" pending "$state" "$head" "$MOTHMAN_BUILD_VERSION" "$selection"
fi
jj log -r main --no-graph -T 'commit_id ++ "\n"' >"$state/prepush"
if cmp -s "$state/committed" "$state/prepush"; then
    show_release_step "Pushing verified packages and checking GitHub Actions"
    jj git push --bookmark main
else
    # An ordinary main push may already have carried this release. Never
    # publish a later checkout just to recover an earlier upload receipt.
    [[ $(wc -l <"$state/prepush") == 1 ]]
    read -r head <"$state/prepush"
    python3 -B "$loop/arena_release.py" mode "$state" "$head" >"$state/mode"
    grep -qx resume "$state/mode"
fi
show_release_step "Verifying all twelve uploads and refreshing official ratings"
python3 -B "$loop/arena_release.py" verify "$state" "$head"
show_release_step "Checked all 12 active AI Arena bots after ${head:0:12}"

