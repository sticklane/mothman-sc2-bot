"""Compare economic expansion, production and defense under the same opening."""

import argparse
import json
from pathlib import Path

from assault_study import replay, score
from breakoff_review import SETTINGS, trace_until_end
from cohesion_review import ARMY_SOURCE, PRODUCTION_SOURCE, first_change
from expansion_review import HALL, tracker_index
from native_match import resolve_map, run_match


def run(binary_dir, output, arena, race, seed, raid, *, opponent=None, wait=True):
    support = race != "Zerg"
    waves = None
    if raid:
        waves = [
            {"tick": 6480, "kind": 49, "count": 2, "ally": False, "dx": 4, "dy": 4}
        ]
    output.mkdir(parents=True)
    match = run_match(
        binary_dir / ("siege" if raid else "matchplay"),
        resolve_map(arena, "AcropolisAIE.SC2Map"),
        race,
        seed,
        [540, 260, 900],
        opponent or race,
        5,
        11200,
        gas=True,
        expand=True,
        study_from=4,
        waves=waves,
        support_tech=support,
        wait_for_support=support or wait,
        replay=output / "game.SC2Replay",
    )
    (output / "trial.json").write_text(json.dumps(match))
    return match


def economy(match, game):
    side = match["player_id"]
    stats = match["stats"]
    own, enemy = (score(game["kills"], i) for i in (side, 3 - side))
    checkpoints = match["checkpoints"]
    final = checkpoints[-1]
    if final["tick"] != game["end"]:
        raise ValueError("missing final economy checkpoint")
    sites = []
    for start, owner, kind, x, y, done, lost, index in game["buildings"]:
        if owner != side or kind != HALL[match["race"]]:
            continue
        # Tracker indices can be reused. Only join samples inside this hall's lifetime.
        jobs = []
        for c in checkpoints:
            if (
                done is None
                or c["tick"] < done
                or (lost is not None and c["tick"] >= lost)
            ):
                continue
            for b in c["bases"]:
                if tracker_index(b["base"]) == index:
                    local = b["assigned"] - b["in_transit"]
                    if local < 0:
                        raise ValueError("inconsistent mining assignments")
                    jobs.append((c["tick"], local))
        sites.append(
            {
                "xy": [x, y],
                "started": start,
                "complete": done,
                "lost": lost,
                "first_sample_with_local_workers": next(
                    (t for t, n in jobs if n), None
                ),
                "local_workers_at_cutoff": next(
                    (n for t, n in jobs if t == game["end"]), None
                ),
            }
        )
    return {
        "binary": match["binary_sha256"],
        "replay": match["replay_sha256"],
        "orders": stats.get("expansion_ticks"),
        "halls": sites,
        "workers": final["workers"] + final["hidden_workers"],
        "worker_losses": own["worker_losses"],
        "army_units": final["army"],
        "minerals": final["minerals"],
        "known_net_trade": enemy["known_value"] - own["known_value"],
        "unpriced": [own["unpriced"], enemy["unpriced"]],
        "rejected": stats["rejected"],
        "delayed_errors": stats["delayed_errors"],
    }


def compare(before, after, *, army=False):
    if (
        not before["expand"]
        or not before["map_sha256"]
        or before["binary_sha256"] == after["binary_sha256"]
        or any(
            before.get(key) != after.get(key)
            for key in (*SETTINGS, "siege", "wait_for_support")
        )
        or ("support_tech" in before) != ("support_tech" in after)
        or any(m["study"]["start"] != 4 for m in (before, after))
    ):
        raise ValueError("expected two builds under matching expansion settings")
    x, y = map(trace_until_end, (before, after))
    size = min(len(x), len(y))
    change = first_change(
        x[:size], y[:size], 4, source=ARMY_SOURCE if army else PRODUCTION_SOURCE
    )
    a, b = map(replay, (before, after))
    if any(a[k] != b[k] for k in ("map", "patch", "build", "bases")):
        raise ValueError("different replay maps, patches or starts")
    through = min(a["end"], b["end"])
    if change["tick"] is None and (before["result"], a["end"]) != (
        after["result"],
        b["end"],
    ):
        raise ValueError("endpoint changed without an order change")
    terminal = before["result"] != "Limit" or after["result"] != "Limit"

    def outcome(match, game):
        if not terminal:
            return economy(match, game)
        # Early wins need not land on a mining sample. Never use a late
        # economy snapshot from one side or invent one for the other.
        side = match["player_id"]
        result = match["result"]
        if result != "Limit" and game["result"][side - 1] != (
            1 if result == "Victory" else 2
        ):
            raise ValueError("replay outcome differs")
        rows = [r for r in game["kills"] if r[0] <= through]
        own, enemy = (score(rows, i) for i in (side, 3 - side))
        return {
            "result": result,
            "end_tick": game["end"],
            "binary": match["binary_sha256"],
            "replay": match["replay_sha256"],
            "worker_losses": own["worker_losses"],
            "known_net_trade": enemy["known_value"] - own["known_value"],
            "unpriced": [own["unpriced"], enemy["unpriced"]],
        }

    return {
        "race": before["race"],
        "opponent": before.get("opponent"),
        "seed": before["seed"],
        "through": through,
        "siege": before.get("siege"),
        "command_source": "army" if army else "production",
        "first_change": change,
        "before": outcome(before, a),
        "after": outcome(after, b),
    }


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    commands = cli.add_subparsers(dest="action", required=True)
    for name in ("run", "review"):
        parser = commands.add_parser(name)
        parser.add_argument("before", type=Path)
        parser.add_argument("after", type=Path)
        parser.add_argument(
            "--army",
            action="store_true",
            help="check an army order as the first change",
        )
        if name == "run":
            parser.add_argument("output", type=Path)
            parser.add_argument(
                "--arena", type=Path, default=Path.home() / "sc2-local-arena"
            )
            parser.add_argument("--race", choices=tuple(HALL), required=True)
            parser.add_argument("--opponent", choices=tuple(HALL))
            parser.add_argument(
                "--wait-for-support",
                action=argparse.BooleanOptionalAction,
                default=True,
                help="use --no-wait-for-support to reproduce legacy Zerg drills",
            )
            parser.add_argument("--seed", type=int, required=True)
            parser.add_argument("--raid", action="store_true")
    args = cli.parse_args()
    if args.action == "run":
        root = args.output.resolve()
        if not root.is_relative_to(args.arena.resolve()):
            cli.error("keep captures under the arena directory")
        root.mkdir(parents=True)
        reports = [
            run(
                binary.resolve(),
                root / name,
                args.arena.resolve(),
                args.race,
                args.seed,
                args.raid,
                opponent=args.opponent,
                wait=args.wait_for_support,
            )
            for name, binary in (("before", args.before), ("after", args.after))
        ]
    else:
        reports = [json.loads(p.read_text()) for p in (args.before, args.after)]
    print(json.dumps(compare(*reports, army=args.army), indent=2))
