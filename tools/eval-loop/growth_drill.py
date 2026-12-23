"""Compare economic expansion, production and defense under the same opening."""

import argparse
import json
from pathlib import Path

from assault_study import frames, replay, score
from breakoff_review import SETTINGS
from cohesion_review import PRODUCTION_SOURCE, first_change
from expansion_review import HALL, tracker_index
from native_match import resolve_map, run_match


def run(binary_dir, output, arena, race, seed, raid):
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
        race,
        5,
        11200,
        gas=True,
        expand=True,
        study_from=4,
        waves=waves,
        support_tech=support,
        wait_for_support=support,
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


def compare(before, after):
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
    change = first_change(frames(before), frames(after), 4, source=PRODUCTION_SOURCE)
    a, b = map(replay, (before, after))
    if any(a[k] != b[k] for k in ("map", "patch", "build", "bases")):
        raise ValueError("different replay maps, patches or starts")
    return {
        "race": before["race"],
        "seed": before["seed"],
        "through": a["end"],
        "siege": before.get("siege"),
        "first_change": change,
        "before": economy(before, a),
        "after": economy(after, b),
    }


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    commands = cli.add_subparsers(dest="action", required=True)
    for name in ("run", "review"):
        parser = commands.add_parser(name)
        parser.add_argument("before", type=Path)
        parser.add_argument("after", type=Path)
        if name == "run":
            parser.add_argument("output", type=Path)
            parser.add_argument(
                "--arena", type=Path, default=Path.home() / "sc2-local-arena"
            )
            parser.add_argument("--race", choices=tuple(HALL), required=True)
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
            )
            for name, binary in (("before", args.before), ("after", args.after))
        ]
    else:
        reports = [json.loads(p.read_text()) for p in (args.before, args.after)]
    print(json.dumps(compare(*reports), indent=2))
