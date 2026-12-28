"""Run a two-player native SC2 smoke test inside one offline container."""

import argparse
import json
import math
import os
import subprocess
import sys
import uuid
from collections import Counter
from pathlib import Path

from native_match import RACES, RESULTS, publish_replay, replay_capture
from native_opening import IMAGE, MAP, SC2, SC2_HOME, resolve_map, sha256

STANDARD_GUEST = "MOTHMAN_NATIVE_DUEL_STANDARD_GUEST=1"
STANDARD_ZERG_GUEST_POLICY = {"gas": True, "expand": True, "wait_for_support": True}
STANDARD_GUEST_POLICY = {**STANDARD_ZERG_GUEST_POLICY, "support_tech": True}


def standard_guest_policy(race):
    return STANDARD_ZERG_GUEST_POLICY if race == "Zerg" else STANDARD_GUEST_POLICY


RUN_DUEL = """
set -eu
scratch=$(mktemp -d)
host_engine= guest_engine= host= guest=
cleanup() {
    for pid in "$host" "$guest" "$host_engine" "$guest_engine"; do
        if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || :; fi
    done
    for pid in "$host" "$guest" "$host_engine" "$guest_engine"; do
        if [ -n "$pid" ]; then wait "$pid" 2>/dev/null || :; fi
    done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
engine=$1 map=$2 seed=$3 host_race=$4 guest_race=$5
guest_bin=$6 host_option=$7 archive_loop_limit=$8
shift 8
host_extra=
host_modifier=
host_supply=
host_budget=
host_split=
case "$host_option" in
    *-split-fire) host_option=${host_option%-split-fire}; host_split=--split-fire ;;
esac
case "$host_option" in
    --guard-early-pair) host_option=--guard-expansion; host_extra=--early-pair ;;
    --guard-boost-pair) host_option=--guard-expansion; host_extra=--boost-pair ;;
    --guard-step) host_option=--guard-expansion; host_extra=--guard-step ;;
    --natural-battery) host_option=--guard-expansion; host_extra=--natural-battery ;;
    --escort-battery) host_option=--guard-expansion; host_extra=--natural-battery; host_modifier=--escort-battery ;;
    --pair-supply) host_option=--guard-expansion; host_extra=--natural-battery; host_supply=--pair-supply ;;
    --escort-pair-supply) host_option=--guard-expansion; host_extra=--natural-battery; host_modifier=--escort-battery; host_supply=--pair-supply ;;
    --pair-budget|--escort-pair-budget)
        if [ "$host_option" = --escort-pair-budget ]; then host_modifier=--escort-battery; fi
        host_option=--guard-expansion; host_extra=--natural-battery; host_supply=--pair-supply; host_budget=--pair-budget ;;
    --pylon-only) host_option=--guard-expansion; host_extra=--pylon-only ;;
    --twelve-pool-batch-waves) host_option=--twelve-pool; host_extra=--batch-waves ;;
    --support-tech) host_extra=--wait-for-support ;;
    --research-stim) host_option=--support-tech; host_extra=--wait-for-support; host_modifier=--research-stim ;;
    ""|--cohesion|--twelve-pool|--rush-goal|--guard-expansion|--wait-for-support) ;;
    *) exit 2 ;;
esac
mkdir "$scratch/host" "$scratch/guest"
"$engine" -listen 127.0.0.1 -port 5001 -dataDir "$PWD" -displayMode 0 -tempDir "$scratch/host" >"$scratch/host-engine.log" 2>&1 &
host_engine=$!
"$engine" -listen 127.0.0.1 -port 5002 -dataDir "$PWD" -displayMode 0 -tempDir "$scratch/guest" >"$scratch/guest-engine.log" 2>&1 &
guest_engine=$!
# AI Arena launches the archive with GamePort equal to StartPort.
start_port=5100
if [ -n "$archive_loop_limit" ]; then
    start_port=5002
fi
/matchplay --host "$map" --seed "$seed" --GamePort 5001 --StartPort "$start_port" --race "$host_race" ${host_option:+"$host_option"} ${host_extra:+"$host_extra"} ${host_modifier:+"$host_modifier"} ${host_supply:+"$host_supply"} ${host_budget:+"$host_budget"} ${host_split:+"$host_split"} "$@" >"$scratch/host.json" 2>"$scratch/host.log" &
host=$!
logs() {
    cat "$scratch/host.log" "$scratch/host-engine.log" "$scratch/guest-engine.log" >&2
}
while [ ! -f "$scratch/host.log" ] || ! grep -Fxq 'mothman: duel created' "$scratch/host.log"; do
    if ! kill -0 "$host" 2>/dev/null || ! kill -0 "$host_engine" 2>/dev/null || ! kill -0 "$guest_engine" 2>/dev/null; then
        logs
        exit 1
    fi
    sleep 0.1
done
unset MOTHMAN_REPLAY
if [ -n "$archive_loop_limit" ]; then
    "$guest_bin" --GamePort 5002 --StartPort "$start_port" --LadderServer 127.0.0.1 --OpponentId local-smoke --loop-limit "$archive_loop_limit" >"$scratch/guest.json" &
else
    if [ "${MOTHMAN_NATIVE_DUEL_STANDARD_GUEST:-}" = 1 ]; then
        set -- --wait-for-support "$@"
        if [ "$guest_race" != Zerg ]; then set -- --support-tech "$@"; fi
    fi
    "$guest_bin" --GamePort 5002 --StartPort "$start_port" --LadderServer 127.0.0.1 --race "$guest_race" "$@" >"$scratch/guest.json" &
fi
guest=$!
if ! wait "$guest" || ! wait "$host"; then
    logs
    exit 1
fi
guest= host=
cat "$scratch/host.json" "$scratch/guest.json"
"""


def validate_archive_policy(policy):
    if not isinstance(policy, dict) or any(
        type(enabled) is not bool for enabled in policy.values()
    ):
        raise ValueError("invalid archive policy")
    standard = {"gas", "expand"}
    optional = policy.keys() - standard
    if standard <= policy.keys() and (
        not optional
        or (
            optional <= {"support_tech", "wait_for_support"}
            and policy["gas"]
            and all(policy[flag] for flag in optional)
        )
    ):
        return policy
    if policy not in (
        {"gas": True, "expand": True, "twelve_pool": True},
        {"gas": True, "expand": True, "auto_opening": True},
    ):
        raise ValueError("invalid archive policy")
    return policy


def validate_guest_policy(policy, race):
    if policy is None:
        return
    validate_archive_policy(policy)
    if policy.get("twelve_pool") and race != "Zerg":
        raise ValueError("12 Pool archive requires Zerg")
    if policy.get("auto_opening") and race != "Random":
        raise ValueError("automatic XC archive requires Random")
    if policy.get("support_tech") and race == "Zerg":
        raise ValueError("support tech archive requires Terran, Protoss or Random")


def validate(
    stdout,
    host_race,
    guest_race,
    caps,
    loop_limit,
    options,
    host_cohesion=False,
    study_from=None,
    guest_archive_caps=None,
    guest_archive_policy=None,
    host_twelve_pool=False,
    host_batch_waves=False,
    guard_expansion=False,
    early_pair=False,
    boost_pair=False,
    guard_step=False,
    natural_battery=False,
    pylon_only=False,
    escort_battery=False,
    pair_supply=False,
    pair_budget=False,
    split_fire=False,
    host_rush_goal=False,
):
    validate_guest_policy(guest_archive_policy, guest_race)
    records = stdout.splitlines()
    if len(records) != 2:
        raise ValueError("expected one JSON line from each duel participant")
    host, guest = (json.loads(record) for record in records)
    for report, mode, race in ((host, "host", host_race), (guest, "join", guest_race)):
        expected = {
            "mode": mode,
            "requested": race,
            "caps": list(
                guest_archive_caps if mode == "join" and guest_archive_caps else caps
            ),
            "loop_limit": loop_limit,
            **options,
        }
        if host_twelve_pool or (isinstance(report, dict) and "twelve_pool" in report):
            expected["twelve_pool"] = mode == "host" and host_twelve_pool
        batching = mode == "host" and host_batch_waves
        if batching or (isinstance(report, dict) and "batch_waves" in report):
            expected["batch_waves"] = batching
        if guard_expansion or (
            isinstance(report, dict) and "guard_expansion" in report
        ):
            expected["guard_expansion"] = mode == "host" and guard_expansion
        for key, enabled in (
            ("rush_goal", host_rush_goal),
            ("early_pair", early_pair),
            ("boost_pair", boost_pair),
            ("guard_step", guard_step),
            ("natural_battery", natural_battery),
            ("pylon_only", pylon_only),
            ("escort_battery", escort_battery),
            ("pair_supply", pair_supply),
            ("pair_budget", pair_budget),
            ("split_fire", split_fire),
        ):
            enabled = mode == "host" and enabled
            if enabled or (isinstance(report, dict) and key in report):
                expected[key] = enabled
        if mode == "host" and host_cohesion:
            expected["cohesion"] = True
        if isinstance(report, dict) and "auto_opening" in report:
            expected["auto_opening"] = False
        if mode == "join" and guest_archive_policy is not None:
            expected.update(guest_archive_policy)
            support_tech = expected.pop("support_tech", False)
            if isinstance(report, dict) and (
                (support_tech and not isinstance(report.get("support_tech"), dict))
                or (not support_tech and "support_tech" in report)
            ):
                raise ValueError("join report does not match requested support tech")
            if (
                "wait_for_support" not in guest_archive_policy
                and isinstance(report, dict)
                and "wait_for_support" in report
            ):
                raise ValueError("join report does not match requested support wait")
            if guest_archive_policy.get("auto_opening") and isinstance(report, dict):
                expected["opponent_requested"] = host_race
                expected["twelve_pool"] = (
                    report.get("race") == "Zerg" and host_race == "Protoss"
                )
        if not isinstance(report, dict) or any(
            type(report.get(key)) is not type(value) or report[key] != value
            for key, value in expected.items()
        ):
            raise ValueError(f"{mode} report does not match requested duel settings")
        actual = report.get("race")
        end = report.get("end_tick")
        result = report.get("result")
        if (
            report.get("study", {}).get("start") != study_from
            or actual not in RACES[:-1]
            or (race != "Random" and actual != race)
            or type(report.get("player_id")) is not int
            or type(end) is not int
            or not 0 < end <= loop_limit
            or result not in RESULTS
            or (result == "Limit" and end != loop_limit)
            or not isinstance(report.get("stats"), dict)
            or not isinstance(report.get("checkpoints"), list)
        ):
            raise ValueError(f"invalid {mode} duel result")
    if host["end_tick"] != guest["end_tick"]:
        raise ValueError("duel clocks disagree")
    if {host["player_id"], guest["player_id"]} != {1, 2}:
        raise ValueError("duel participants did not occupy distinct player slots")
    if (host["result"], guest["result"]) not in {
        ("Limit", "Limit"),
        ("Victory", "Defeat"),
        ("Defeat", "Victory"),
        ("Tie", "Tie"),
    }:
        raise ValueError("duel results disagree")
    return {"host": host, "guest": guest}


PAYLOADS = {893: (9, 4), 54: (48, 8), 81: (73, 4)}


def flight_orders(flight, log, defenders):
    ships = [w for w in defenders if w["kind"] in PAYLOADS]
    cargo = [w for w in defenders if w not in ships and w["kind"] != 110]
    if flight is None and not ships and log is None:
        return 0
    if (
        flight not in ("drop", "flyby")
        or len(ships) != 1
        or ships[0]["count"] != 1
        or not isinstance(log, dict)
        or len(cargo) > 1
        or (flight == "drop" and not cargo)
        or any(
            w["kind"] != PAYLOADS[ships[0]["kind"]][0]
            or not 1 <= w["count"] <= PAYLOADS[ships[0]["kind"]][1]
            or w["tick"] != ships[0]["tick"]
            for w in cargo
        )
    ):
        raise ValueError("missing or unexpected transport")
    tags, landed = log.get("cargo"), log.get("landed")
    if (
        not isinstance(tags, list)
        or len(tags) != sum(w["count"] for w in cargo)
        or any(type(t) is not int or t < 1 for t in [log.get("ship"), *tags])
        or len(set(tags)) != len(tags)
        or log["ship"] in tags
        or log.get("board") != ships[0]["tick"] + 4
        or type(log.get("depart")) is not int
        or log["depart"] % 4
        or log["depart"] <= log["board"]
        or not isinstance(landed, list)
        or (flight == "flyby" and landed)
    ):
        raise ValueError("inconsistent boarding evidence")
    remaining = set(tags)
    for row in landed:
        if (
            not isinstance(row, list)
            or len(row) != 3
            or type(row[0]) is not int
            or row[0] % 4
            or row[0] <= log["depart"]
            or type(row[1]) is not int
            or row[1] not in remaining
            or not isinstance(row[2], list)
            or len(row[2]) != 2
            or any(type(x) not in (float, int) or not math.isfinite(x) for x in row[2])
        ):
            raise ValueError("inconsistent landing evidence")
        remaining.remove(row[1])
    return len(landed)


def breach_waves(front, breach_at, *, home, advance, attack_base, incompatible):
    attackers = [wave for wave in front if not wave["ally"]]
    if (
        type(breach_at) is not int
        or breach_at % 4
        or advance is not True
        or attack_base is not True
        or incompatible
        or not attackers
        or not isinstance(home, list)
        or len(home) != 2
        or any(type(v) not in (int, float) or not math.isfinite(v) for v in home)
        or any(
            type(wave.get("tick")) is not int or wave["tick"] <= 0 or wave["tick"] % 4
            for wave in front
        )
    ):
        raise ValueError("invalid breach settings")
    first = min(wave["tick"] for wave in attackers)
    if first + 4 >= breach_at or any(
        first < wave["tick"] <= breach_at for wave in front
    ):
        raise ValueError("invalid breach wave timing")
    later = Counter()
    for wave in attackers:
        if wave["tick"] > breach_at:
            later[wave["tick"] + 4] += wave["count"]
    return (
        first,
        sum(wave["count"] for wave in attackers if wave["tick"] == first),
        later,
    )


def validate_breach_orders(base, advances, first, breach_at, later, home):
    initial = {row[1] for row in base}
    if (
        any(not first + 4 <= row[0] < breach_at for row in base)
        or len({row[2] for row in base}) != 1
        or not isinstance(advances, list)
        or any(
            not isinstance(row, list)
            or len(row) != 3
            or type(row[0]) is not int
            or type(row[1]) is not int
            or row[1] <= 0
            or row[2] != home
            or any(type(v) not in (int, float) for v in row[2])
            or ((row[0] == breach_at) != (row[1] in initial))
            for row in advances
        )
        or len({row[1] for row in advances}) != len(advances)
        or Counter(row[0] for row in advances if row[0] != breach_at) != later
    ):
        raise ValueError("missing or inconsistent breach orders")


def validate_worker_walk(evidence, plan):
    expected = {
        (tick, walk["spawn"], ability)
        for walk in plan
        for gather, attack in walk["cycles"]
        for tick, ability in ((gather, 3666), (attack, 23))
    }
    # The first shot may land on a different observation in each run.
    # A reactive plan permits a single Gather and fixes the return offset.
    reactive = {w["spawn"]: w["after_hit"] for w in plan if "after_hit" in w}
    if any(
        type(duration) is not int or duration <= 0 or duration % 4
        for duration in reactive.values()
    ) or any(w["cycles"] for w in plan if w["spawn"] in reactive):
        raise ValueError("invalid reactive worker walk")
    orders = evidence.get("worker_walk_orders", [])
    observations = evidence.get("worker_walk_observed", [])
    if not all(isinstance(rows, list) for rows in (orders, observations)):
        raise ValueError("invalid worker walk evidence")
    actors = {}
    due = set()
    for row in orders:
        if (
            not isinstance(row, list)
            or len(row) != 5
            or any(type(n) is not int or n <= 0 for n in row)
        ):
            raise ValueError("invalid worker walk order")
        tick, spawn, actor, ability, _ = row
        key = (tick, spawn, ability)
        if spawn in reactive and ability == 3666:
            if tick % 4 or tick <= spawn + 4:
                raise ValueError("worker walk before attack")
            expected.add(key)
            expected.add((tick + reactive.pop(spawn), spawn, 23))
        if key not in expected or actors.setdefault(spawn, actor) != actor:
            raise ValueError("unexpected worker walk order")
        expected.remove(key)
        due.add((tick + 4, actor))
    if len(set(actors.values())) != len(actors):
        raise ValueError("worker walk actor shared between arrivals")
    for row in observations:
        if (
            not isinstance(row, list)
            or len(row) != 5
            or any(type(n) is not int or n < 0 for n in row[:4])
            or type(row[4]) not in (int, float)
            or not math.isfinite(row[4])
            or row[4] < 0
            or tuple(row[:2]) not in due
        ):
            raise ValueError("invalid worker walk observation")
        due.remove(tuple(row[:2]))
    return orders


def validate_front_evidence(
    evidence,
    front,
    *,
    advance=False,
    focus=False,
    worker_focus=None,
    worker_walk=(),
    attack_base=False,
    kite=False,
    withdraw=None,
    flight=None,
    breach_at=None,
    home=None,
):
    defenders = [wave for wave in front if not wave["ally"]]
    extra = flight_orders(
        flight,
        evidence.get("flight") if isinstance(evidence, dict) else None,
        defenders,
    )
    planned = sum(wave["count"] for wave in defenders)
    base_count = planned if attack_base else 0
    if breach_at is not None:
        first, base_count, later = breach_waves(
            front,
            breach_at,
            home=home,
            advance=advance,
            attack_base=attack_base,
            incompatible=(focus or kite or withdraw is not None or flight is not None),
        )
    steps = evidence.get("kite_orders", []) if isinstance(evidence, dict) else []
    if (
        not isinstance(steps, list)
        or bool(steps) != kite
        or (kite and (advance or focus or attack_base))
    ):
        raise ValueError("missing or unexpected kiting orders")
    last = {}
    for row in steps:
        if (
            not isinstance(row, list)
            or len(row) != 3
            or any(type(n) is not int or n <= 0 for n in row)
        ):
            raise ValueError("invalid kiting order")
        tick, actor, ability = row
        prior, action = last.get(actor, (0, 4))
        if tick % 4 or tick <= prior or ability != (16 if action == 4 else 4):
            raise ValueError("invalid kiting sequence")
        last[actor] = tick, ability
    # Only the ranged defenders can kite. A mixed front can also contain
    # stationary buildings and melee escorts (see raider::can_kite).
    if last and len(last) > sum(
        wave["count"]
        for wave in defenders
        if wave["kind"] in (48, 49, 53, 74, 110, 496)
    ):
        raise ValueError("unexpected kiting actor")
    base = evidence.get("base_targets", []) if isinstance(evidence, dict) else []
    if (
        not isinstance(base, list)
        or len(base) != base_count
        or (attack_base and (not advance or focus or not planned))
        or any(
            not isinstance(row, list)
            or len(row) != 3
            or any(type(n) is not int or n <= 0 for n in row)
            or row[0] % 4
            for row in base
        )
        or len({row[1] for row in base}) != len(base)
    ):
        raise ValueError("missing or unexpected town hall attack evidence")
    # Production buildings on a mixed front supply scouting information.
    # They are observed but receive no attack orders.
    issued = sum(w["count"] for w in defenders if w["kind"] not in (62, 67, 72))
    if advance and not issued:
        raise ValueError("expected a mobile attacker")
    if breach_at is not None:
        advances = evidence.get("advance_targets", [])
        validate_breach_orders(base, advances, first, breach_at, later, home)
        issued = len(base) + len(advances)
    oracles = sum(wave["count"] for wave in defenders if wave["kind"] == 495)
    beams = evidence.get("beam_confirmed", {}) if isinstance(evidence, dict) else {}
    if (
        not isinstance(beams, dict)
        or len(beams) != oracles
        or (oracles and not advance)
        or any(
            not isinstance(tag, str)
            or not tag.isascii()
            or not tag.isdecimal()
            or tag.startswith("0")
            or type(tick) is not int
            or tick <= 0
            or tick % 4
            for tag, tick in beams.items()
        )
    ):
        raise ValueError("missing Oracle beam confirmation")
    worker_raid = bool(
        advance and defenders and all(w["kind"] in (45, 84, 104) for w in defenders)
    )
    targets = evidence.get("worker_targets", []) if isinstance(evidence, dict) else []
    if (
        not isinstance(targets, list)
        or bool(targets) != focus
        or (focus and not worker_raid and oracles != planned)
        or any(
            not isinstance(row, list)
            or len(row) != 3
            or any(type(n) is not int or n <= 0 for n in row)
            or row[0] % 4
            or (
                not worker_raid
                and (str(row[1]) not in beams or row[0] <= beams[str(row[1])])
            )
            or (worker_raid and row[0] <= min(w["tick"] for w in defenders) + 4)
            for row in targets
        )
    ):
        raise ValueError("missing or unexpected worker attack evidence")
    if worker_raid and len({row[1] for row in targets}) > planned:
        raise ValueError("unexpected worker raiders")
    worker_waves = [wave for wave in defenders if wave["kind"] in (45, 84, 104)]
    group_targets = (
        evidence.get("worker_focus_targets", []) if isinstance(evidence, dict) else []
    )
    recorded_focus = (
        evidence.get("worker_focus") if isinstance(evidence, dict) else None
    )
    walk_orders = validate_worker_walk(evidence if isinstance(evidence, dict) else {}, worker_walk)
    walk_attacks = {}
    for tick, _, actor, ability, target in walk_orders:
        if ability == 23:
            walk_attacks.setdefault(actor, []).append((tick, target))
    if recorded_focus != worker_focus or not isinstance(group_targets, list):
        raise ValueError("missing or unexpected worker group focus evidence")
    if worker_focus is not None:
        if (
            worker_focus not in ("combat", "worker")
            or not advance
            or focus
            or not worker_waves
            or not group_targets
        ):
            raise ValueError("missing or unexpected worker group focus evidence")
        # A worker gets its advance order on the first observation after
        # spawning. It can take a named target on the observation after that.
        ready = sorted(
            wave["tick"] + 8 for wave in worker_waves for _ in range(wave["count"])
        )
        last = {}
        prior_event = 0
        for row in group_targets:
            if (
                not isinstance(row, list)
                or len(row) != 4
                or any(type(value) is not int or value <= 0 for value in row)
            ):
                raise ValueError("invalid worker group focus order")
            tick, actor, target, kind = row
            prior_tick, prior_target = last.get(actor, (0, None))
            if (
                tick % 4
                or tick < prior_event
                or tick <= prior_tick
                or (
                    target == prior_target
                    and not any(
                        prior_tick < when < tick and other != target
                        for when, other in walk_attacks.get(actor, ())
                    )
                )
                or ((kind in (45, 84, 104, 268)) != (worker_focus == "worker"))
            ):
                raise ValueError("invalid worker group focus order")
            prior_event = tick
            last[actor] = tick, target
            if len(last) > len(ready) or tick < ready[len(last) - 1]:
                raise ValueError("unexpected worker group focus actor")
    elif group_targets:
        raise ValueError("unexpected worker group focus evidence")
    moves = evidence.get("withdrawals", []) if isinstance(evidence, dict) else []
    if withdraw is not None:
        if (
            not advance
            or attack_base
            or focus
            or not defenders
            or not isinstance(withdraw, list)
            or len(withdraw) != 2
            or not all(type(v) in (float, int) and math.isfinite(v) for v in withdraw)
        ):
            raise ValueError("invalid withdrawal settings")
        first = min(w["tick"] for w in defenders)
        count = sum(w["count"] for w in defenders if w["tick"] == first)
        if (
            not isinstance(moves, list)
            or len(moves) != count
            or any(
                not isinstance(row, list)
                or len(row) != 3
                or row[0] != first + 4
                or type(row[1]) is not int
                or row[1] <= 0
                or row[2] != withdraw
                for row in moves
            )
            or len({row[1] for row in moves}) != count
        ):
            raise ValueError("missing or inconsistent withdrawal evidence")
    elif moves != []:
        raise ValueError("unexpected withdrawal evidence")
    total = sum(wave["count"] for wave in front)
    if (
        not isinstance(evidence, dict)
        or any(
            type(evidence.get(key)) is not int or evidence[key] != value
            for key, value in (
                ("spawned", planned),
                ("observed", planned),
                ("front_spawned", total),
                (
                    "issued",
                    issued + len(targets) + len(group_targets) + len(walk_orders) + extra
                    if advance
                    else len(steps),
                ),
            )
        )
        or evidence.get("focus") is not focus
        or type(evidence.get("burrowed_frames")) is not int
        or evidence["burrowed_frames"] < 0
        or (
            any(wave["kind"] == 503 for wave in defenders)
            and evidence["burrowed_frames"] == 0
        )
    ):
        raise ValueError("missing guest raid evidence")


def validate_raid_evidence(evidence, spec, host):
    zone = spec.get("zone")
    zone_drill = isinstance(zone, dict)
    planned = sum(wave["count"] for wave in spec["waves"])
    if (
        not isinstance(evidence, dict)
        or evidence.get("spawned") != planned
        or evidence.get("observed") != planned
        or evidence.get("focus") is not spec.get("focus", False)
        or evidence.get("worker_first", False) is not spec.get("worker_first", False)
        or evidence.get("sentries") != (zone.get("sentries", 3) if zone_drill else 3)
        or type(evidence.get("issued")) is not int
        or (planned > 0 and evidence["issued"] <= 0)
        or (not planned and not zone_drill)
        or (
            zone_drill
            and (
                evidence.get("zone_orders") != [zone["tick"] + 4, zone["release"]]
                or not isinstance(host.get("support_tech"), dict)
                or host.get("wait_for_support") is not True
            )
        )
    ):
        raise ValueError("missing guest raid evidence")


def run_duel(
    binary,
    map_path,
    *,
    host_race="Terran",
    guest_race="Protoss",
    seed=789,
    caps=(540, 260, 900),
    loop_limit=1024,
    timeout=180,
    gas=False,
    expand=False,
    cohesion=False,
    guest_binary=None,
    replay=None,
    study_from=None,
    host_cohesion=False,
    guest_archive_entry=None,
    guest_archive_caps=None,
    guest_archive_policy=None,
    host_twelve_pool=False,
    host_batch_waves=False,
    guard_expansion=False,
    raid=None,
    early_pair=False,
    boost_pair=False,
    guard_step=False,
    natural_battery=False,
    pylon_only=False,
    escort_battery=False,
    pair_supply=False,
    pair_budget=False,
    split_fire=False,
    shadow=None,
    host_rush_goal=False,
    host_support=False,
    host_research_stim=False,
    host_wait_for_support=False,
    guest_standard_opening=False,
):
    options = {"gas": gas, "expand": expand, "cohesion": cohesion}
    if type(host_wait_for_support) is not bool or (
        host_wait_for_support
        and (
            host_race != "Zerg"
            or not gas
            or not expand
            or any(
                (
                    host_rush_goal,
                    host_twelve_pool,
                    host_cohesion,
                    cohesion,
                    guard_expansion,
                    host_support,
                )
            )
        )
    ):
        raise ValueError(
            "host wait for support requires a standard Zerg gas opening with expansion"
        )
    if type(guest_standard_opening) is not bool or (
        guest_standard_opening
        and (
            guest_race not in ("Protoss", "Terran", "Zerg")
            or guest_archive_entry is not None
            or not gas
            or not expand
            or cohesion
        )
    ):
        raise ValueError(
            "standard opening requires a local fixed-race guest with gas and expansion without cohesion"
        )
    guest_policy = (
        standard_guest_policy(guest_race)
        if guest_standard_opening
        else guest_archive_policy
    )
    if type(escort_battery) is not bool or (escort_battery and not natural_battery):
        raise ValueError("escort battery requires natural battery")
    if type(pair_supply) is not bool or (pair_supply and not natural_battery):
        raise ValueError("pair supply requires natural battery")
    if type(pair_budget) is not bool or (pair_budget and not pair_supply):
        raise ValueError("pair budget requires pair supply")
    if type(split_fire) is not bool or (split_fire and not natural_battery):
        raise ValueError("split fire requires natural battery")
    for policy, enabled, alternate in (
        ("natural battery", natural_battery, pylon_only),
        ("pylon only", pylon_only, natural_battery),
    ):
        if type(enabled) is not bool or (
            enabled
            and (
                host_race != "Protoss"
                or not (gas and expand and guard_expansion)
                or any((alternate, early_pair, boost_pair, guard_step))
            )
        ):
            raise ValueError(
                f"{policy} requires a Protoss host, gas and expansion guards without another guard experiment"
            )
    if type(guard_step) is not bool or (
        guard_step and (not guard_expansion or early_pair or boost_pair)
    ):
        raise ValueError(
            "guard step requires expansion guards without another guard experiment"
        )
    if type(boost_pair) is not bool or (
        boost_pair
        and (
            host_race != "Protoss"
            or not (gas and guard_expansion and expand)
            or early_pair
        )
    ):
        raise ValueError(
            "boost pair requires a Protoss host, gas, expansion and expansion guards without early pair"
        )
    if (
        type(early_pair) is not bool
        or (early_pair and (not guard_expansion or not gas))
        or type(guard_expansion) is not bool
        or (
            guard_expansion
            and (not expand or cohesion or host_cohesion or host_twelve_pool)
        )
        or (
            raid is not None
            and (
                guest_binary is None
                or guest_race not in ("Terran", "Zerg", "Protoss")
                or host_twelve_pool
                or host_race == "Random"
                or (host_race == "Zerg" and guest_race == "Terran")
                or study_from != 4
                or not gas
                or not expand
                or host_cohesion
                or cohesion
                or replay is None
            )
        )
        or type(host_rush_goal) is not bool
        or (
            host_rush_goal
            and (
                (
                    raid is None
                    and (
                        not guest_standard_opening
                        or host_race != "Zerg"
                        or host_cohesion
                    )
                )
                or (raid is not None and guest_race not in ("Zerg", "Protoss"))
                or host_twelve_pool
                or guard_expansion
            )
        )
        or type(host_twelve_pool) is not bool
        or type(host_batch_waves) is not bool
        or (host_batch_waves and not host_twelve_pool)
        or (
            host_twelve_pool
            and (
                host_race != "Zerg"
                or guest_race not in ("Protoss", "Terran", "Zerg")
                or (guest_race == "Zerg" and not guest_standard_opening)
                or not gas
                or not expand
                or cohesion
                or host_cohesion
                or guest_archive_policy is not None
            )
        )
        or type(host_cohesion) is not bool
        or (host_cohesion and cohesion)
        or any(type(value) is not bool for value in options.values())
        or host_race not in RACES
        or guest_race not in RACES
        or type(seed) is not int
        or not 0 < seed < 2**32
        or len(caps) != 3
        or any(type(cap) is not int or not 0 < cap < 2**32 for cap in caps)
        or type(loop_limit) is not int
        or not 0 < loop_limit < 2**32
        or loop_limit % 4
        or type(timeout) is not int
        or not 0 < timeout
    ):
        raise ValueError(
            "invalid duel options, races, seed, caps, loop limit or timing"
        )
    if study_from is not None and (
        type(study_from) is not int or not 0 < study_from < loop_limit or study_from % 4
    ):
        raise ValueError("invalid study start")
    archive_entry = (
        Path(guest_archive_entry).resolve() if guest_archive_entry is not None else None
    )
    if (
        (archive_entry is None) != (guest_archive_caps is None)
        or (archive_entry is None and guest_archive_policy is not None)
        or (
            archive_entry is not None
            and (
                guest_binary is not None
                or host_cohesion
                or any(options.values())
                or study_from is not None
                or len(guest_archive_caps) != 3
                or any(
                    type(cap) not in (int, float) or not math.isfinite(cap) or cap <= 0
                    for cap in guest_archive_caps
                )
                or ":" in str(archive_entry)
                or not archive_entry.is_file()
                or not os.access(archive_entry, os.X_OK)
            )
        )
    ):
        raise ValueError("invalid archive guest settings")
    validate_guest_policy(guest_archive_policy, guest_race)
    arena = Path(map_path).parent.parent.resolve()
    binary, map_path = Path(binary).resolve(), Path(map_path).resolve()
    guest = binary if guest_binary is None else Path(guest_binary).resolve()
    if archive_entry is not None:
        guest = archive_entry.with_name("matchplay")
        launcher_digest = sha256(archive_entry)
    if ":" in str(guest) or not guest.is_file() or not os.access(guest, os.X_OK):
        raise ValueError("expected a frozen guest executable")
    guest_digest = sha256(guest)
    if any(":" in str(path) for path in (binary, map_path)):
        raise ValueError("mount source paths cannot contain colons")
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise ValueError(f"expected an executable frozen binary at {binary}")
    if not map_path.is_file():
        raise ValueError(f"missing SC2 map {map_path}")

    binary_digest, map_digest = sha256(binary), sha256(map_path)
    if archive_entry is not None:
        guest_mount = ["-v", f"{archive_entry.parent}:/bot-archive:ro"]
        guest_command = f"/bot-archive/{archive_entry.name}"
    elif guest != binary:
        guest_mount = ["-v", f"{guest}:/guest:ro"]
        guest_command = "/guest"
    else:
        guest_mount = []
        guest_command = "/matchplay"
    front_drill = raid is not None and guest_race in ("Zerg", "Protoss")
    # The Liberator scenario enables support production implicitly. An
    # ordinary TvT Reaper raid explicitly requests the ladder opening.
    zone_drill = (
        raid is not None
        and guest_race == "Terran"
        and host_race == "Terran"
        and not host_support
    )
    if type(host_support) is not bool or (
        host_support
        and (
            host_race != "Terran"
            or guard_expansion
            or host_rush_goal
            or (raid is None and (not guest_standard_opening or host_cohesion))
        )
    ):
        raise ValueError("support production requires a Terran host drill or standard guest")
    if type(host_research_stim) is not bool or (
        host_research_stim and (not host_support or raid is not None)
    ):
        raise ValueError("Stim requires a standard Terran duel with host support")
    if raid is not None:
        raid = Path(raid).resolve()
        if (
            guest == binary
            or not raid.is_file()
            or not raid.is_relative_to(arena)
            or ":" in str(raid)
        ):
            raise ValueError(
                "expected a distinct raider executable and a local raid file"
            )
        raid_digest = sha256(raid)
        spec = json.loads(raid.read_text())
        if not isinstance(spec, dict):
            raise ValueError("expected a raid specification object")
        zone = spec.get("zone")
        front = spec.get("front")
        worker_focus = spec.get("worker_focus")
        if type(spec.get("worker_first", False)) is not bool or (
            spec.get("worker_first")
            and (front_drill or zone_drill or spec.get("focus") is not True)
        ):
            raise ValueError("worker priority requires a focused Reaper raid")
        if type(spec.get("attack_base", False)) is not bool or (
            spec.get("attack_base")
            and (not front_drill or guest_race != "Zerg" or not spec.get("advance"))
        ):
            raise ValueError("base attack requires a mobile ground front")
        if front_drill:
            air_raid = guest_race == "Protoss"
            if (
                type(spec.get("advance", False)) is not bool
                or type(spec.get("kite", False)) is not bool
                or "zone" in spec
                or type(spec.get("focus")) is not bool
                or spec.get("waves") != []
                or not isinstance(front, list)
                or not front
                or any(
                    not isinstance(wave, dict)
                    or type(wave.get("ally")) is not bool
                    or type(wave.get("count")) is not int
                    or wave["count"] <= 0
                    or type(wave.get("kind")) is not int
                    for wave in front
                )
                or air_raid != any(w["kind"] == 495 and not w["ally"] for w in front)
                or (air_raid and not spec.get("advance"))
                or (
                    spec["focus"]
                    and not air_raid
                    and (
                        not spec.get("advance")
                        or any(
                            w["kind"] not in (45, 84, 104)
                            for w in front
                            if not w["ally"]
                        )
                    )
                )
            ):
                raise ValueError("invalid front drill specification")
        elif (
            front
            or zone_drill != isinstance(zone, dict)
            or (zone_drill and guard_expansion)
        ):
            raise ValueError("expected a Terran host for the Liberator drill")
        if worker_focus is not None:
            guest_kinds = (
                {wave["kind"] for wave in front if not wave["ally"]}
                if front_drill
                else set()
            )
            if (
                worker_focus not in ("combat", "worker")
                or guest_race != "Zerg"
                or spec.get("advance") is not True
                or spec.get("focus")
                or spec.get("attack_base")
                or spec.get("advance_points")
                or any(spec.get(key) is not None for key in ("withdraw", "flight"))
                or not guest_kinds.intersection((45, 84, 104))
            ):
                raise ValueError("worker focus requires an advancing worker group")
        breach_at = spec.get("breach_at")
        if breach_at is not None:
            if not front_drill or guest_race != "Zerg":
                raise ValueError("breach requires a Zerg front drill")
            _, _, later = breach_waves(
                front,
                breach_at,
                home=spec.get("home"),
                advance=spec.get("advance"),
                attack_base=spec.get("attack_base"),
                incompatible=(
                    any(
                        spec.get(key)
                        for key in (
                            "focus",
                            "kite",
                            "worker_first",
                            "warp",
                            "additional_bases",
                            "advance_points",
                        )
                    )
                    or any(spec.get(key) is not None for key in ("withdraw", "flight"))
                ),
            )
            if max(later, default=breach_at) >= loop_limit:
                raise ValueError("breach orders must precede the drill limit")
        guest_mount.extend(["-v", f"{raid}:/raid.json:ro"])
    name = f"mothman-duel-{uuid.uuid4().hex}"
    host_option = ""
    if host_research_stim:
        host_option = "--research-stim"
    elif zone_drill or host_support:
        host_option = "--support-tech"
    elif host_wait_for_support:
        host_option = "--wait-for-support"
    elif host_rush_goal:
        host_option = "--rush-goal"
    elif host_batch_waves:
        host_option = "--twelve-pool-batch-waves"
    elif host_twelve_pool:
        host_option = "--twelve-pool"
    elif host_cohesion:
        host_option = "--cohesion"
    elif boost_pair:
        host_option = "--guard-boost-pair"
    elif early_pair:
        host_option = "--guard-early-pair"
    elif guard_step:
        host_option = "--guard-step"
    elif pair_budget:
        host_option = "--escort-pair-budget" if escort_battery else "--pair-budget"
    elif pair_supply:
        host_option = "--escort-pair-supply" if escort_battery else "--pair-supply"
    elif natural_battery:
        host_option = "--escort-battery" if escort_battery else "--natural-battery"
    elif pylon_only:
        host_option = "--pylon-only"
    elif guard_expansion:
        host_option = "--guard-expansion"
    if split_fire:
        host_option += "-split-fire"
    command = [
        "podman",
        "run",
        "--rm",
        "--name",
        name,
        "--network",
        "none",
        "--pull=never",
        "--workdir",
        SC2_HOME,
        "--entrypoint",
        "/bin/sh",
        "-v",
        f"{binary}:/matchplay:ro",
        "-v",
        f"{map_path}:{SC2_HOME}/Maps/{map_path.name}:ro",
        *guest_mount,
        *(["--env", STANDARD_GUEST] if guest_standard_opening else []),
        IMAGE,
        "-c",
        RUN_DUEL,
        "native-duel",
        SC2,
        map_path.name,
        str(seed),
        host_race,
        guest_race,
        guest_command,
        host_option,
        str(loop_limit) if archive_entry is not None else "",
        "--caps",
        *map(str, caps),
        "--loop-limit",
        str(loop_limit),
        *(f"--{flag}" for flag, enabled in options.items() if enabled),
        *(["--study-from", str(study_from)] if study_from is not None else []),
    ]
    if shadow is not None:
        shadow = Path(shadow).resolve()
        if (
            raid is None
            or zone_drill
            or not shadow.is_file()
            or ":" in str(shadow)
            or not os.access(shadow, os.X_OK)
        ):
            raise ValueError(
                "expected a frozen shadow executable for a front drill or Reaper raid"
            )
        shadow_digest = sha256(shadow)
        script = Path(__file__).resolve().with_name("duel_shadow.py")
        script_digest = sha256(script)
        command[command.index(f"{binary}:/matchplay:ro")] = f"{binary}:/control:ro"
        command[command.index(IMAGE) : command.index(IMAGE)] = [
            "-v",
            f"{shadow}:/shadow:ro",
            "-v",
            f"{script}:/matchplay:ro",
        ]
    with replay_capture(command, replay, arena) as capture:
        try:
            # Multiplayer can reverse the start locations even with a fixed
            # requested seed. Only retry the guest's loop-zero anchor check.
            for attempt in range(1, 9):
                try:
                    result = subprocess.run(
                        command,
                        check=True,
                        timeout=timeout,
                        stdout=subprocess.PIPE,
                        text=True,
                        **({"stderr": subprocess.PIPE} if raid is not None else {}),
                    )
                    break
                except subprocess.CalledProcessError as exc:
                    if raid is None:
                        raise
                    error = exc.stderr or ""
                    if (
                        attempt == 8
                        or 'Error: "raid home differs from the unique opponent map start"'
                        not in error.splitlines()
                    ):
                        print(error, file=sys.stderr)
                        raise
                    print(
                        f"Discarded reversed raid start {attempt} before play",
                        file=sys.stderr,
                    )
        except (subprocess.TimeoutExpired, KeyboardInterrupt):
            try:
                subprocess.run(
                    ["podman", "rm", "--force", name],
                    timeout=15,
                    check=False,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
            except (OSError, subprocess.TimeoutExpired):
                pass
            raise
        report = validate(
            result.stdout,
            host_race,
            guest_race,
            caps,
            loop_limit,
            options,
            host_cohesion,
            study_from,
            guest_archive_caps,
            guest_policy,
            host_twelve_pool,
            host_batch_waves,
            guard_expansion,
            early_pair,
            boost_pair,
            guard_step,
            natural_battery,
            pylon_only,
            escort_battery,
            pair_supply,
            pair_budget,
            split_fire,
            host_rush_goal,
        )
        if host_wait_for_support and report["host"].get("wait_for_support") is not True:
            raise ValueError("missing host wait for support policy")
        if host_support and (
            not isinstance(report["host"].get("support_tech"), dict)
            or report["host"].get("wait_for_support") is not True
        ):
            raise ValueError("missing host support policy")
        if (
            report["host"].get("research_stim", False) is not host_research_stim
            or report["guest"].get("research_stim", False) is not False
        ):
            raise ValueError("unexpected Stim research policy")
        if (
            sha256(guest) != guest_digest
            or sha256(binary) != binary_digest
            or sha256(map_path) != map_digest
            or (archive_entry is not None and sha256(archive_entry) != launcher_digest)
        ):
            raise ValueError("frozen binary or map changed during the duel")
        if shadow is not None:
            check = report["host"]["shadow"]
            if (
                check["identical_requests"] < 1
                or sha256(shadow) != shadow_digest
                or sha256(script) != script_digest
            ):
                raise ValueError("missing comparison or changed shadow binary")
            check["binary_sha256"] = shadow_digest
        if raid is not None:
            if sha256(raid) != raid_digest:
                raise ValueError("raid file changed during the duel")
            report["start_attempts"] = attempt
            evidence = report["guest"].get("raid", {})
            if front_drill:
                validate_front_evidence(
                    evidence,
                    front,
                    advance=spec.get("advance", False),
                    focus=spec["focus"],
                    worker_focus=worker_focus,
                    worker_walk=spec.get("worker_walk", ()),
                    attack_base=spec.get("attack_base", False),
                    kite=spec.get("kite", False),
                    withdraw=spec.get("withdraw"),
                    flight=spec.get("flight"),
                    breach_at=spec.get("breach_at"),
                    home=spec.get("home"),
                )
            else:
                validate_raid_evidence(evidence, spec, report["host"])
            for side in ("host", "guest"):
                report[side]["raid_sha256"] = raid_digest
        if report["host"].get("seed") != seed:
            raise ValueError("unexpected host seed")
        if capture:
            report.update(publish_replay(*capture))
        for name, peer, digest, other in (
            ("host", "guest", binary_digest, guest_digest),
            ("guest", "host", guest_digest, binary_digest),
        ):
            report[name].update(
                map=map_path.name,
                map_sha256=map_digest,
                seed=seed,
                binary_sha256=digest,
                opponent=report[peer]["race"],
                opponent_binary_sha256=other,
                difficulty=None,
            )
            if capture:
                report[name].update(
                    replay_path=report["replay_path"],
                    replay_sha256=report["replay_sha256"],
                )
    return {
        **report,
        "seed": seed,
        "map": map_path.name,
        "map_sha256": map_digest,
        "binary_sha256": binary_digest,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument(
        "--arena-dir", type=Path, default=Path.home() / "sc2-local-arena"
    )
    parser.add_argument("--map", default=MAP)
    parser.add_argument("--guest-binary", type=Path)
    parser.add_argument("--raid", type=Path)
    parser.add_argument("--replay", type=Path)
    parser.add_argument("--study-from", type=int)
    parser.add_argument("--host-cohesion", action="store_true")
    parser.add_argument("--host-support", action="store_true")
    parser.add_argument("--host-research-stim", action="store_true")
    parser.add_argument(
        "--host-twelve-pool",
        action="store_true",
        help="Use the native Zerg 12 Pool against Protoss, Terran or a standard Zerg guest.",
    )
    parser.add_argument(
        "--guest-standard-opening",
        action="store_true",
        help="Use standard support and departure policy for a local fixed-race guest with --gas --expand.",
    )
    parser.add_argument("--host-batch-waves", action="store_true")
    parser.add_argument("--guard-expansion", action="store_true")
    pair_experiment = parser.add_mutually_exclusive_group()
    pair_experiment.add_argument("--early-pair", action="store_true")
    pair_experiment.add_argument("--boost-pair", action="store_true")
    pair_experiment.add_argument("--guard-step", action="store_true")
    pair_experiment.add_argument("--natural-battery", action="store_true")
    pair_experiment.add_argument("--pylon-only", action="store_true")
    parser.add_argument("--escort-battery", action="store_true")
    parser.add_argument("--pair-supply", action="store_true")
    parser.add_argument("--pair-budget", action="store_true")
    parser.add_argument("--split-fire", action="store_true")
    parser.add_argument("--host-race", choices=RACES, default="Terran")
    parser.add_argument("--guest-race", choices=RACES, default="Protoss")
    parser.add_argument("--seed", type=int, default=789)
    parser.add_argument("--caps", nargs=3, type=int, default=(540, 260, 900))
    parser.add_argument("--loop-limit", type=int, default=1024)
    parser.add_argument("--timeout", type=int, default=180)
    for flag in ("gas", "expand", "cohesion"):
        parser.add_argument(f"--{flag}", action="store_true")
    args = vars(parser.parse_args())
    try:
        args["map_path"] = resolve_map(args.pop("arena_dir"), args.pop("map"))
        report = run_duel(**args)
    except (ValueError, OSError, subprocess.SubprocessError) as exc:
        parser.error(str(exc))
    print(json.dumps(report))


if __name__ == "__main__":
    main()
