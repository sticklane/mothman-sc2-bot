"""Test worker protection against two simultaneous attacks on working bases."""

import argparse
import gzip
import json
import shutil
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from math import dist
from pathlib import Path

import evacuation_drill as persephone
import expansion_contact as magannatha
import observe_workers
from expansion_advisor import evaluate, labeled_windows, visible
from expansion_mining import measure, task
from front_drill import checked_front
from native_duel import run_duel
from native_opening import resolve_map, sha256
from play_review import save
from worker_risk import on_drills

# The second layout pairs a main and an expansion. The first uses two expansions.
LAYOUTS = {
    "north": (persephone.MAP, persephone.HOME, [persephone.NORTH, persephone.SOUTH]),
    "main": (magannatha.MAP, magannatha.HOME, [magannatha.HOME, magannatha.SITE]),
}
ROSTERS = {"Terran": (18, 45), "Protoss": (59, 84), "Zerg": (86, 104)}
CAPS = {"usual": (540, 260, 900), "tight": (270, 130, 450), "burst": (270, 130, 144)}
RELIEF = {"Terran": (48, 3), "Protoss": (74, 2), "Zerg": (110, 2)}
START = 328
SUPPORT = START + 112
END = 872
SEED = 6791


def scenario(layout, race, attack):
    if attack not in ("blast", "screen", "relief", "melee", "mixed"):
        raise ValueError("unknown attack")
    _, home, sites = LAYOUTS[layout]
    hall, worker = ROSTERS[race]
    waves = []

    def add(tick, kind, count, x, y, ally):
        waves.append(
            {
                "tick": tick,
                "kind": kind,
                "count": count,
                "dx": x - home[0],
                "dy": y - home[1],
                "ally": ally,
            }
        )

    for x, y in sites:
        if [x, y] != list(home):
            add(8, hall, 1, x, y, True)
            add(12, worker, 9, x - 3, y - 3, True)
    targets = []
    for i, (x, y) in enumerate(sites):
        # Send each attack across its hall toward the mineral patches.
        dx, dy = {"north": [(7, 4), (-3, 8)], "main": [(-8, 1), (-2, 8)]}[layout][i]
        targets.append([x - dx / 2, y - dy / 2])
        if attack != "melee":
            add(START, 9, 2 if attack == "mixed" else 5, x + dx, y + dy, False)
        if attack != "blast":
            add(START, 105, 4, x + dx / 2, y + dy / 2, False)
    if attack == "relief":
        # Bring ranged cover from the side after the split. Keep both enemy starts fixed.
        for (x, y), (tx, ty) in zip(sites, targets, strict=True):
            add(SUPPORT, *RELIEF[race], x + 2 * (y - ty), y - 2 * (x - tx), True)
    return {
        "home": list(home),
        "natural": targets[0],
        "advance_points": targets[1:],
        "focus": False,
        "advance": True,
        "waves": [],
        "front": waves,
    }


def run(arena, binary, raider, folder, case, shadow=None, *, limit=END):
    layout, race, attack, budget = case.split("-")
    folder.mkdir(parents=True, exist_ok=True)
    raid = folder / (case + ".raid")
    with raid.open("x") as stream:
        json.dump(scenario(layout, race, attack), stream)
    match = run_duel(
        binary,
        resolve_map(arena, LAYOUTS[layout][0]),
        host_race=race,
        guest_race="Zerg",
        seed=SEED,
        caps=CAPS[budget],
        loop_limit=limit,
        gas=True,
        expand=True,
        study_from=4,
        raid=raid,
        guest_binary=raider,
        shadow=shadow,
        replay=raid.with_suffix(".SC2Replay"),
    )
    path = raid.with_suffix(".json")
    path.write_text(json.dumps(match))
    return path


def check_targets(orders, spec, frame):
    destinations = [spec["natural"], *spec["advance_points"]]
    expected = Counter()
    for wave in spec["front"]:
        if wave["ally"]:
            continue
        point = [spec["home"][0] + wave["dx"], spec["home"][1] + wave["dy"]]
        assigned = min(destinations, key=lambda p: dist(p, point))
        expected[tuple(assigned)] += wave["count"]
    # A count alone cannot distinguish two armies swapping destinations.
    actors = {u[0]: u for u in frame["units"] if u[1] and u[2] in (9, 105)}
    if (
        any(
            tag not in actors
            or point
            != min(destinations, key=lambda p, tag=tag: dist(p, actors[tag][3:5]))
            for _, tag, point in orders
        )
        or len(expected) != len(destinations)
        or any(t != START + 4 or tag <= 0 for t, tag, _ in orders)
        or len({tag for _, tag, _ in orders}) != len(orders)
        or Counter(tuple(point) for _, _, point in orders) != expected
    ):
        raise ValueError("missing or misdirected simultaneous attack orders")


def local(frame, point, kind, enemy=False):
    return {
        u[0]
        for u in frame["units"]
        if u[1] == enemy and u[2] == kind and dist(point, u[3:5]) <= 12
    }


def reinforcement(trace, site, race):
    kind, expected = RELIEF[race]
    before, after = trace[SUPPORT // 4 : SUPPORT // 4 + 2]
    tags = local(after, site, kind) - {u[0] for u in before["units"]}
    if len(tags) != expected:
        raise ValueError("missing local defenders")
    return {
        "tags": sorted(tags),
        "alive": sum(u[0] in tags for u in trace[-1]["units"]),
        "first_order": next(
            (
                f["tick"]
                for f in trace[SUPPORT // 4 + 1 :]
                for c in f["commands"]
                if c["code"] == 1 and tags.intersection(c["tags"])
            ),
            None,
        ),
    }


def line(trace, site, race, *, threat=9):
    initial = trace[START // 4]
    hall, worker = ROSTERS[race]
    (base,) = local(initial, site, hall)
    miners = local(initial, site, worker)
    if len(miners) < 7:
        raise ValueError("mineral line lacks workers")
    times, moves, refused = [], [], []
    for frame in trace[START // 4 :]:
        tick = frame["tick"]
        visible = {tag for tag, cell in frame.get("enemy_cells", []) if cell == 2}
        if visible & local(frame, site, threat, True):
            times.append(tick)
        for c in frame["commands"]:
            if c["code"] == 1 and c["ability"] == 16:
                moves.extend([tick, tag] for tag in c["tags"] if tag in miners)
        for omission in frame.get("omissions", []):
            if omission["tag"] in miners and omission["reason"].startswith("Budget"):
                refused.append([tick, omission["tag"], omission["ability"]])
    return {
        "hall": base,
        "site": site,
        "complete": START,
        "limit": trace[-1]["tick"],
        "workers": len(miners),
        "alive": sum(u[0] in miners for u in trace[-1]["units"]),
        "hall_alive": base in local(trace[-1], site, hall),
        "moves": moves,
        "budget_omissions": refused,
    }, set(times)


def receiving_base(trace, home, worker, sites, kills, side):
    """Separate arrivals, visible pursuit and losses around an unraided main."""
    original = set().union(*(local(trace[START // 4], p, worker) for p in sites))
    arrivals, attackers = {}, {}
    for frame in trace[START // 4 :]:
        for tag in local(frame, home, worker) & original:
            arrivals.setdefault(tag, frame["tick"])
        for tag, u in visible(frame).items():
            if u[2] in (9, 105) and dist(home, u[3:5]) <= 12:
                attackers.setdefault(tag, frame["tick"])
    return {
        "arrivals": arrivals,
        "still_local": sorted(local(trace[-1], home, worker) & original),
        "visible_raiders": attackers,
        "local_worker_kills": [
            k[0]
            for k in kills
            if k[0] >= START
            and k[1] == side
            and k[2] in ("Drone", "SCV", "Probe")
            and dist(home, k[3:5]) <= 12
        ],
    }


def model_sample(host, game, trace, layout, *, threat=9):
    """Use the first simultaneous sighting, before the raiders make contact."""
    race = host["race"]
    hall, worker = ROSTERS[race]
    _, home, points = LAYOUTS[layout]
    frames = {f["tick"]: f for f in trace if f["tick"] > 0}
    miners = set().union(*(local(frames[START], p, worker) for p in points))
    start = START + 4
    enemies = set(visible(frames[start]))
    if not all(enemies & local(frames[start], p, threat, True) for p in points):
        raise ValueError("no simultaneous sighting at model anchor")
    halls = {}
    for tick, frame in frames.items():
        if tick > start:
            break
        for u in frame["units"]:
            if not u[1] and u[2] == hall:
                halls.setdefault(u[0], (tick, u[3:5]))
    own = list(halls.values())
    if dist(own[0][1], home) > 1:
        raise ValueError("unexpected home base")
    _, x, y = game["bases"][str(3 - host["player_id"])]
    sites = {1: own, 2: [(0, (x + 0.5, y + 0.5))]}
    name = {"Terran": "SCV", "Protoss": "Probe", "Zerg": "Drone"}[race]
    return {
        "map": host["map"],
        "map_sha256": host["map_sha256"],
        "replay": host["replay_sha256"],
        "binary": host["binary_sha256"],
        "matchup": race[0] + "vZ",
        "start": start,
        "end": host["end_tick"],
        "samples": labeled_windows(host, frames, sites, miners, set(), start, name),
    }


def review(path, arena, binary, raider, shadow, vision=None, score=False, *, limit=END):
    layout, race, attack, budget = path.stem.split("-")
    name, _, sites = LAYOUTS[layout]
    spec = scenario(layout, race, attack)
    hashes = {
        "host": sha256(binary),
        "guest": sha256(raider),
        "map": sha256(resolve_map(arena, name)),
        "shadow": sha256(shadow) if shadow else None,
    }
    host, game, trace, evidence = checked_front(
        path, limit, hashes, spec, arena=name, seed=SEED, race=race
    )
    if host["caps"] != list(CAPS[budget]):
        raise ValueError("unexpected event caps")
    check_targets(evidence.get("advance_targets", []), spec, trace[START // 4 + 1])
    threat = 105 if attack == "melee" else 9
    reports, times = zip(
        *(line(trace, site, race, threat=threat) for site in sites), strict=True
    )
    simultaneous = len(set.intersection(*times))
    if not simultaneous:
        raise ValueError("no overlapping visible attacks")
    if attack == "relief":
        for row in reports:
            row["reinforcement"] = reinforcement(trace, row["site"], race)
    observations = []
    if vision:
        capture = vision / "out" / (str(task(reports[0], host)["mid"]) + ".json.gz")
        with gzip.open(capture) as stream:
            observations = json.load(stream)["frames"]
            before = observations[0]
        for row in reports:
            working = {
                u[0]
                for u in before["workers"]
                if dist(u[1:3], row["site"]) <= 12
                and u[3] in (295, 296, 298, 299, 1183, 1184)
            }
            original = local(trace[START // 4], row["site"], ROSTERS[race][1])
            row["mining"] = len(working & original)
            if row["mining"] < 7:
                raise ValueError(f"not enough active miners in {path}")
        reports = [measure(row, host, capture) for row in reports]
    diff = (host.get("shadow") or {}).get("first_difference")
    result = {
        "case": path.stem,
        "path": str(path),
        "binary": host["binary_sha256"],
        "replay": host["replay_sha256"],
        "first_change": diff and diff["tick"],
        "overlap_frames": simultaneous,
        "sites": reports,
        "worker_deaths": sorted(
            k[0]
            for k in game["kills"]
            if k[1] == host["player_id"] and k[2] in ("Drone", "Probe", "SCV")
        ),
        "losses": Counter(k[2] for k in game["kills"] if k[1] == host["player_id"]),
        "charged": host["stats"]["charged_events"],
        "minerals": host["score"]["collected_minerals"],
        "budget_omissions": sum(
            o["reason"].startswith("Budget")
            for f in trace[START // 4 :]
            for o in f.get("omissions", [])
        ),
    }

    if spec["home"] not in [list(p) for p in sites]:
        result["receiving_base"] = receiving_base(
            trace,
            spec["home"],
            ROSTERS[race][1],
            sites,
            game["kills"],
            host["player_id"],
        )
        if vision:
            (main,) = local(trace[START // 4], spec["home"], ROSTERS[race][0])
            result["receiving_base"].update(
                measure(
                    {
                        "site": spec["home"],
                        "hall": main,
                        "complete": START,
                        "limit": limit,
                    },
                    host,
                    capture,
                )
            )
    result["final_workers"] = sum(
        not u[1] and u[2] == ROSTERS[race][1] for u in trace[-1]["units"]
    )
    if score:
        result["model"] = {
            "case": path.stem,
            **model_sample(host, game, trace, layout, threat=threat),
        }
        last_orders(result["model"], observations)
    return result


def last_orders(game, observations):
    """Read the actual player order in the final sample before a credited kill."""
    by_tick = {f["tick"]: {u[0]: u[3] for u in f["workers"]} for f in observations}
    for row in game["samples"]:
        if (
            row["role"] != "miner"
            or row["tick"] != game["start"]
            or row["death_tick"] is None
        ):
            continue
        tick = (row["death_tick"] - 1) // 4 * 4
        row["last_ability"] = by_tick.get(tick, {}).get(row["tag"])


def follow_up(games):
    """Track the same original miners even if they leave the attacked site."""
    result = {}
    for game in games:
        start = game["start"]
        group = game["case"].split("-")[2]
        totals = result.setdefault(
            group,
            {
                "miners": 0,
                "deaths": Counter(),
                "late_killers": Counter(),
                "late_orders": {},
            },
        )
        for row in game["samples"]:
            if row["tick"] != start or row["role"] != "miner":
                continue
            totals["miners"] += 1
            death = row["death_tick"]
            for horizon in sorted({90, 240, END - start, game.get("end", END) - start}):
                totals["deaths"][horizon] += int(
                    death is not None and death <= start + horizon
                )
            if death is not None and death > start + 240:
                killer = row["killer_initial_type"]
                totals["late_killers"][killer] += 1
                ability = row.get("last_ability")
                if ability in (295, 298, 1183, 3666):
                    order = "gather"
                elif ability in (296, 299, 1184, 3667):
                    order = "return"
                elif ability is None:
                    order = "missing"
                else:
                    order = str(ability)
                totals["late_orders"].setdefault(killer, Counter())[order] += 1
    return result


def score_models(motion, risk, games, out):
    result = evaluate(motion, games)
    result["worker_risk"] = on_drills(json.loads(risk.read_bytes()), games)
    result["follow_up"] = follow_up(games)
    result["risk_weights"] = sha256(risk)
    save(out, json.dumps(result, indent=2))


def decision_window(control, candidate, frames_a, frames_b):
    """Both runs can diverge before a shadow policy changes a command."""
    tick = candidate["first_change"]
    drift = None
    for a, b in zip(frames_a, frames_b, strict=True):
        if a["tick"] != b["tick"]:
            raise ValueError("unaligned drill frames")
        if drift is None and a.get("units") != b.get("units"):
            drift = a["tick"]
    if tick is not None and tick not in {f["tick"] for f in frames_b}:
        raise ValueError("missing decision frame")
    result = {"first_unit_difference": drift, "decision_tick": tick}
    if tick is None:
        return result
    result["units_matched_through_decision"] = drift is None or drift > tick
    for key, arm in (("control", control), ("candidate", candidate)):
        deaths = arm["worker_deaths"]
        before = sum(t <= tick for t in deaths)
        result[key] = {"already_lost": before, "lost_after": len(deaths) - before}
    return result


def paired_window(control, candidate):
    def frames(row):
        return json.loads(Path(row["path"]).read_bytes())["host"]["study"]["frames"]

    if control["case"] != candidate["case"] or control["replay"] == candidate["replay"]:
        raise ValueError("expected distinct recordings of the same case")
    return decision_window(control, candidate, frames(control), frames(candidate))


def stage(folder, paths):
    source = folder / "in"
    source.mkdir(parents=True, exist_ok=False)
    (folder / "out").mkdir()
    shutil.copyfile(observe_workers.__file__, source / "observe_workers.py")
    jobs = {}
    for path in paths:
        host = json.loads(path.read_bytes())["host"]
        job = task({"complete": START, "limit": host["loop_limit"]}, host)
        key = str(job["mid"])
        if key in jobs or sha256(Path(host["replay_path"])) != job["sha"]:
            raise ValueError("duplicate or mismatched replay")
        jobs[key] = job
        shutil.copyfile(host["replay_path"], source / (key + ".SC2Replay"))
    (source / "contacts.json").write_text(json.dumps({"games": list(jobs.values())}))
    (folder / "jobs.txt").write_text("".join(k + "\n" for k in jobs))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["run", "stage", "report"])
    for key in ("arena", "control", "candidate", "raider", "out"):
        parser.add_argument(key, type=Path)
    parser.add_argument(
        "--cases",
        nargs="+",
        default=[
            f"{layout}-{race}-{attack}-{budget}"
            for layout in LAYOUTS
            for race in ROSTERS
            for attack in ("blast", "screen")
            for budget in CAPS
        ],
    )
    parser.add_argument("--jobs", type=int, default=1)
    parser.add_argument("--limit", type=int, default=END)
    parser.add_argument("--motion", type=Path)
    parser.add_argument("--risk", type=Path)
    args = parser.parse_args()
    if args.limit < END or args.limit % 4:
        parser.error("use a multiple of four at least 872 loops long")
    if (args.motion or args.risk) and not (
        args.motion and args.risk and args.action == "report"
    ):
        parser.error("use both --motion and --risk with report")
    if len(set(args.cases)) != len(args.cases) or args.jobs < 1:
        parser.error("choose distinct cases and a positive job count")
    paths = []
    vision = args.out / "observations"

    def one(job):
        case, binary, shadow, folder = job
        path = folder / (case + ".json")
        if args.action == "run":
            run(args.arena, binary, args.raider, folder, case, shadow, limit=args.limit)
        return review(
            path,
            args.arena,
            binary,
            args.raider,
            shadow,
            vision if args.action == "report" else None,
            score=bool(args.motion),
            limit=args.limit,
        )

    jobs = [
        (case, binary, shadow, args.out / arm)
        for case in args.cases
        for arm, binary, shadow in (
            ("base", args.control, None),
            ("clean", args.candidate, args.control),
        )
    ]
    samples = {"base": [], "clean": []}
    controls = {}
    with ThreadPoolExecutor(args.jobs) as pool:
        for result in pool.map(one, jobs):
            paths.append(Path(result["path"]))
            if args.motion:
                samples[paths[-1].parent.name].append(result.pop("model"))
            if args.action == "report":
                if paths[-1].parent.name == "base":
                    controls[result["case"]] = result
                else:
                    result["comparison"] = paired_window(
                        controls.pop(result["case"]), result
                    )
            print(json.dumps(result), flush=True)
    if args.motion:
        for arm, games in samples.items():
            score_models(
                args.motion, args.risk, games, args.out / (arm + "-models.json")
            )
    if args.action == "stage":
        stage(vision, paths)


if __name__ == "__main__":
    main()
