"""Compare frozen bot revisions in the six withdrawal drills on recorded starts."""

import argparse
import json
from collections import defaultdict
from pathlib import Path

END = 560
STEP = 4
TARGETS = ("target_natural", "target_main", "target_unknown")
SCENARIOS = {
    f"sc2-def-dual-{race}vt-{mode}": [56, back]
    for race in "zpt"
    for mode, back in (("leave", END), ("return", 280))
}


def start_key(row):
    sid = row["scenario_id"]
    schedule = SCENARIOS[sid]
    setup = row["two_base_setup"]
    natural = setup["natural"]
    drill = row["two_base"]["natural"]["withdrawal"]
    if not (
        row["opponent_mode"] == "dummy"
        and row["two_base_valid"]
        and row["end_reason"] == "mineral_defense_complete"
        and drill["schedule"] == schedule
        and natural.get("seed")
        and natural.get("map")
        and natural["start_loop"] >= 0
    ):
        raise ValueError("invalid drill, map, seed or schedule")
    for name, attackers in (("main", 1), ("natural", 3)):
        site = setup[name]
        if not (
            site["workers"] == len(site["miners"]) == 12
            and site["attackers"] == attackers
            and site["positions"]
            and site["xy"]
            and 0 < site["first_attack_loop"] < schedule[0]
        ):
            raise ValueError("incomplete setup")
    phases = ["attack", "withdraw"]
    if schedule[1] < END:
        phases.append("return")
    if any(drill["orders"].get(p, 0) <= 0 for p in phases):
        raise ValueError("unconfirmed phase")
    samples = drill["observations"]
    if [s["loop"] for s in samples] != list(range(0, END + 1, STEP)):
        raise ValueError("incomplete observations")
    has_targets = any(k in obs for obs in samples for k in TARGETS)
    for obs in samples:
        if has_targets and (
            not all(type(obs.get(k)) is int and obs[k] >= 0 for k in TARGETS)
            or sum(obs[k] for k in TARGETS) != obs["local_mining"]
        ):
            raise ValueError("inconsistent mining destinations")
        if not (
            0 <= obs["local_mining"] <= 12
            and 0 <= obs["visible"] <= 3
            and (obs["nearest"] is None if not obs["visible"] else obs["nearest"] >= 0)
            and obs["minerals"] >= 0
        ):
            raise ValueError("invalid observation")
    for site in ("main", "natural"):
        if not 0 <= row["two_base"][site]["workers_lost"] <= 12:
            raise ValueError("invalid losses")
    return json.dumps(
        [sid, setup, schedule, drill["destination"], has_targets], sort_keys=True
    )


def measures(row):
    lines = row["two_base"]
    drill = lines["natural"]["withdrawal"]
    samples = drill["observations"]
    leave, back = drill["schedule"]
    away = [s for s in samples if leave <= s["loop"] < back]
    seen_outside = any(s["visible"] == 3 and s["nearest"] > 16 for s in away)
    seen_back = any(
        s["loop"] > back and s["visible"] and s["nearest"] <= 11 for s in samples
    )
    recovery = [s for s in samples if s["loop"] >= leave]
    first = next((s["loop"] for s in recovery if s["local_mining"] >= 6), None)

    def worker_loops(key):
        if any(key not in s for s in recovery):
            return None
        return STEP * sum(s[key] for s in recovery[:-1])

    return {
        "all_seen_outside": seen_outside,
        "seen_inside_after_return": seen_back if back < END else None,
        "first_half_mining_loop": first,
        "first_half_targeting_natural_loop": next(
            (s["loop"] for s in recovery if s.get("target_natural", 0) >= 6), None
        ),
        "later_zero_local_mining": (
            any(s["loop"] > first and s["local_mining"] == 0 for s in recovery)
            if first is not None
            else None
        ),
        "local_mining_worker_loops": worker_loops("local_mining"),
        "local_target_worker_loops": worker_loops("target_natural"),
        "main_target_worker_loops": worker_loops("target_main"),
        "unknown_target_worker_loops": worker_loops("target_unknown"),
        "cohort_mining_worker_loops": worker_loops("cohort_mining"),
        "at_main_worker_loops": worker_loops("at_main"),
        "mining_at_main_worker_loops": worker_loops("mining_at_main"),
        "incoming_mining_worker_loops": worker_loops("incoming_mining"),
        "minerals": samples[-1]["minerals"] - samples[0]["minerals"],
        "natural_lost": lines["natural"]["workers_lost"],
        "main_lost": lines["main"]["workers_lost"],
    }


def replay_path(path, row):
    folder = path.parents[1] if path.name == "scenarios.jsonl" else path.parent
    directory = folder / "replays"
    name = row["two_base"]["natural"]["withdrawal"].get("replay")
    if name:
        replay = directory / Path(name).name
        return str(replay) if replay.is_file() else None
    # Single-game pilot folders predate replay names in the stream.
    games = list(directory.glob("*.SC2Replay"))
    return str(games[0]) if len(games) == 1 else None


def pair(left, right):
    return {
        "scenario": left[1]["scenario_id"],
        "seed": left[1]["two_base_setup"]["natural"]["seed"],
        "paths": [left[0], right[0]],
        "replays": [left[2], right[2]],
        "scores": [measures(left[1]), measures(right[1])],
    }


def compare(paths, baseline, candidate):
    if not baseline or not candidate or baseline == candidate:
        raise ValueError("two distinct frozen revisions required")
    groups = defaultdict(lambda: defaultdict(list))
    seen = set()
    excluded = {}
    for path in sorted(paths):
        for index, line in enumerate(path.read_text().splitlines(), 1):
            label = f"{path}:{index}"
            try:
                row = json.loads(line)
                rev = row["rev_id"]
                if rev not in (baseline, candidate):
                    raise ValueError("unexpected revision")
                # The first pilot recorded its map in the saved invocation.
                site = row["two_base_setup"]["natural"]
                if "map" not in site:
                    cmd = json.loads(path.with_name("command.json").read_text())
                    site["map"] = cmd[cmd.index("--map") + 1]
                fixture = None
                if path.name == "scenarios.jsonl":
                    manifest = json.loads(
                        (path.parents[1] / "manifest.json").read_text()
                    )
                    if (
                        manifest["status"] != "complete"
                        or manifest["duel_seed"] != site["seed"]
                    ):
                        raise ValueError("incomplete or inconsistent run")
                    fixture = tuple(
                        manifest[k]
                        for k in ("image", "runner_sha256", "catalog_sha256")
                    ) + (manifest["map_sha256"][site["map"]],)
                key = (start_key(row), json.dumps(fixture))
                ident = (rev, row["scenario_id"], row["finished_at"])
                if ident in seen:
                    raise ValueError("duplicate run")
                seen.add(ident)
                groups[key][rev].append((label, row, replay_path(path, row)))
            except (KeyError, ValueError, TypeError, IndexError, OSError) as exc:
                excluded[label] = str(exc)
    matched, unmatched, controls = [], [], []
    for key, arms in sorted(groups.items()):
        a, b = arms[baseline], arms[candidate]
        n = min(len(a), len(b))
        matched.extend(pair(x, y) for x, y in zip(a, b))
        unmatched.extend(item[0] for item in a[n:] + b[n:])
        # Reuse baseline games only to describe same-bot variation.
        controls.extend(pair(x, y) for x, y in zip(a[::2], a[1::2]))
    return {
        "revisions": [baseline, candidate],
        "pairs": matched,
        "baseline_repeats": controls,
        "unmatched": unmatched,
        "excluded": excluded,
    }


def summarize(pairs):
    totals = {"pairs": len(pairs)}
    for arm, name in enumerate(("left", "right")):
        scores = [p["scores"][arm] for p in pairs]
        totals[name] = {
            k: sum(s[k] for s in scores if s[k] is not None)
            for k in (
                "all_seen_outside",
                "later_zero_local_mining",
                "seen_inside_after_return",
                "local_mining_worker_loops",
                "minerals",
                "natural_lost",
                "main_lost",
            )
        }
        for key in (
            "local_target_worker_loops",
            "main_target_worker_loops",
            "unknown_target_worker_loops",
        ):
            observed = [s[key] for s in scores if s[key] is not None]
            totals[name][key] = sum(observed) if observed else None
    for name in (
        "minerals",
        "local_mining_worker_loops",
        "natural_lost",
        "main_lost",
        "local_target_worker_loops",
        "main_target_worker_loops",
        "unknown_target_worker_loops",
    ):
        changes = [
            b[name] - a[name]
            for a, b in (p["scores"] for p in pairs)
            if a[name] is not None and b[name] is not None
        ]
        totals.setdefault("differences", {})[name] = {
            "observed_pairs": len(changes),
            "increase": sum(x > 0 for x in changes),
            "decrease": sum(x < 0 for x in changes),
            "net": sum(changes) if changes else None,
            "mean_absolute": sum(map(abs, changes)) / len(changes) if changes else None,
        }
    return totals


def analyze(root, baseline, candidate):
    paths = [
        *root.rglob("stream.jsonl"),
        *root.rglob("stream/scenarios.jsonl"),
    ]
    result = compare(paths, baseline, candidate)
    result["overall"] = summarize(result["pairs"])
    result["repeat_variation"] = summarize(result["baseline_repeats"])
    result["by_drill"] = {
        sid: summarize([p for p in result["pairs"] if p["scenario"] == sid])
        for sid in sorted(SCENARIOS)
    }
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("baseline")
    parser.add_argument("candidate")
    args = parser.parse_args()
    result = analyze(args.root, args.baseline, args.candidate)
    print(json.dumps(result, indent=2))
    if not result["pairs"] or result["excluded"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
