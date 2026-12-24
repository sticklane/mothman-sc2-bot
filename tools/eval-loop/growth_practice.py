"""Run short economy drills on the maps of slow, matched ladder openings."""

import argparse
import json
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from assault_study import replay, score
from growth_learning import external_rust_standard, split
from growth_study import FIELDS, HALLS
from native_match import run_match
from native_opening import sha256
from resource_evidence import measure

RACES = {"T": "Terran", "P": "Protoss", "Z": "Zerg"}
MINUTE = 1344


def curriculum(rows, rank=1):
    if rank < 1:
        raise ValueError("rank must be positive")
    training, _ = split(rows)
    cases = {}
    for r in sorted(training, key=lambda x: (x["gap"]["growth"], x["id"], x["minute"])):
        if external_rust_standard(r) and r["label"]:
            cases.setdefault(r["mu"], {}).setdefault(r["id"], r)
    return {
        mu: list(games.values())[rank - 1]
        for mu, games in cases.items()
        if len(games) >= rank
    }


def capture(binary, root, maps, case):
    mu = case["mu"]
    name = case["map"].replace(" ", "")
    paths = [p for p in maps.glob("*.SC2Map") if p.stem.split("_v")[0] == name]
    if len(paths) != 1:
        raise ValueError(f"expected one local map for {name}")
    support = mu[0] != "Z"
    h = run_match(
        binary,
        paths[0],
        RACES[mu[0]],
        case["id"],
        [540, 260, 900],
        RACES[mu[2]],
        4,
        8 * MINUTE,
        gas=True,
        expand=True,
        support_tech=support,
        wait_for_support=True,
        study_from=4,
        replay=root / (mu + ".SC2Replay"),
    )
    (root / (mu + ".json")).write_text(json.dumps(h))
    return h


def worker_orders(race, frames, sites):
    """Bracket construction with accepted worker orders, even on lost sites."""
    ability = {"Terran": 524, "Protoss": 1006, "Zerg": 1342}[race]
    ticks = [
        frame["tick"]
        for frame in frames
        if any(c["ability"] == ability and c["code"] == 1 for c in frame["commands"])
    ]
    rows = []
    for name, start, done, lost in sites:
        if not start or name not in ("Nexus", "CommandCenter", "Hatchery"):
            continue
        end = done if done is not None else lost
        if end is None:
            end = frames[-1]["tick"] + 1
        rows.append(
            {
                "start": start,
                "completed": done,
                "lost": lost,
                "previous": max((t for t in ticks if t < start), default=None),
                "during": [t for t in ticks if start <= t < end],
                "next": min((t for t in ticks if t >= end), default=None),
            }
        )
    return rows


def opening_orders(race, frames, enemy_start):
    """Measure accepted orders. Local defense also uses the army command source."""
    hall, basic = {
        "Zerg": (1152, 1343),
        "Terran": (318, 560),
        "Protoss": (880, 916),
    }[race]
    result = {
        "expansion": None,
        "bank_at_expansion": None,
        "first_basic": None,
        "army_point": None,
        "enemy_main": None,
        "main_group": None,
        "basic_orders_by_main": None,
    }
    basic_orders = 0
    for frame in frames:
        tick = frame["tick"]
        for cmd in frame["commands"]:
            if cmd["code"] != 1:
                continue
            if cmd["source"] == 1:
                if cmd["ability"] == hall and result["expansion"] is None:
                    result["expansion"] = tick
                    result["bank_at_expansion"] = frame.get("bank")
                if cmd["ability"] == basic:
                    if result["first_basic"] is None:
                        result["first_basic"] = tick
                    basic_orders += 1
            if (
                cmd["source"] != 2
                or cmd["ability"] != 23
                or not cmd.get("point")
                or result["enemy_main"] is not None
            ):
                continue
            if result["army_point"] is None:
                result["army_point"] = tick
            # Replay tracker positions use the integer tile of the town hall.
            if tuple(map(int, cmd["point"])) == tuple(enemy_start):
                result.update(
                    enemy_main=tick,
                    main_group=len(cmd["tags"]),
                    basic_orders_by_main=basic_orders,
                )
    return result


def summarize(h):
    game = replay(h)
    side = h["player_id"]
    stats = h["stats"]
    own, enemy = (score(game["kills"], i) for i in (side, 3 - side))
    sites = [
        (kind, t, done, lost)
        for t, p, kind, x, y, done, lost, idx in game["buildings"]
        if p == side and kind in (HALLS + " " + FIELDS).split()
    ]
    jobs = {}
    for c in h["checkpoints"]:
        if c["tick"] % MINUTE or not 3 * MINUTE <= c["tick"] <= 8 * MINUTE:
            continue
        jobs[c["tick"] // MINUTE] = {
            "workers": c["workers"] + c["hidden_workers"],
            "supply": c["used"],
            "cap": c["cap"],
            "fields": sum(
                name in FIELDS.split()
                and done is not None
                and done <= c["tick"]
                and (lost is None or lost > c["tick"])
                for name, _, done, lost in sites
            ),
            "gas_jobs": c["gas_workers"],
            "mineral_jobs": sum(b["assigned"] - b["in_transit"] for b in c["bases"]),
            "minerals": c["minerals"],
            "gas": c["gas"],
            "army": c["army"],
            "advanced": c["advanced"],
        }
    return {
        "jobs": jobs,
        "sites": sites,
        "opening_orders": opening_orders(
            h["race"], h["study"]["frames"], game["bases"][str(3 - side)][1:]
        ),
        "worker_orders": worker_orders(h["race"], h["study"]["frames"], sites),
        "worker_losses": own["worker_losses"],
        "net_trade": enemy["known_value"] - own["known_value"],
        "unpriced": [own["unpriced"], enemy["unpriced"]],
        "errors": [stats["rejected"], stats["delayed_errors"]],
        "peak_gas_rate": measure(Path(h["replay_path"]), side)["peak_rate"],
        "end": h["end_tick"],
        "result": h["result"],
        "wait_for_support": h.get("wait_for_support", False),
        "support_tech": h.get("support_tech") is not None,
        "binary": h["binary_sha256"],
        "replay": h["replay_sha256"],
    }


def check_profile(report):
    # Zerg waits for a ranged partner without using the support tech path.
    if not report.get("wait_for_support") or (
        report.get("support_tech") is not None
    ) != (report["race"] != "Zerg"):
        raise ValueError(
            "opening settings differ from standard profile, use a fresh output directory"
        )


def check_pair(a, b):
    for key in (
        "race",
        "opponent",
        "map_sha256",
        "seed",
        "difficulty",
        "loop_limit",
        "gas",
        "expand",
        "caps",
    ):
        if a[key] != b[key]:
            raise ValueError("mismatched " + key)

    if (a.get("support_tech") is None) != (b.get("support_tech") is None) or a.get(
        "wait_for_support", False
    ) != b.get("wait_for_support", False):
        raise ValueError("mismatched support tech mode")

    def orders(h):
        return [
            (f["tick"], c["ability"])
            for f in h["study"]["frames"]
            for c in f["commands"]
            if c["code"] == 1 and c["source"] == 1 and c["ability"]
        ]

    aa, bb = orders(a), orders(b)
    for i in range(max(len(aa), len(bb))):
        if aa[i : i + 1] != bb[i : i + 1]:
            return [aa[i : i + 1], bb[i : i + 1]]
    return None


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("windows", type=Path)
    p.add_argument("output", type=Path)
    p.add_argument("--arena", type=Path, required=True)
    p.add_argument("--binary", type=Path)
    p.add_argument("--baseline", type=Path)
    p.add_argument("--resume", action="store_true")
    p.add_argument("--rank", type=int, default=1)
    p.add_argument("--jobs", type=int, default=3)
    a = p.parse_args()
    cases = curriculum(json.loads(a.windows.read_bytes()), a.rank)
    if not cases:
        p.error("no qualifying games for this rank")
    root = a.output.resolve()
    if a.resume and not a.binary:
        p.error("--resume requires the original --binary")
    if a.binary and not a.resume:
        root.mkdir(parents=True, exist_ok=False)
        (root / "cases.json").write_text(json.dumps(cases))
    if cases != json.loads((root / "cases.json").read_bytes()):
        raise ValueError("changed practice set")
    if a.baseline and cases != json.loads((a.baseline / "cases.json").read_bytes()):
        raise ValueError("changed baseline cases")

    def run(key):
        case = cases[key]
        name = key + ".json"
        h = (
            capture(a.binary.resolve(), root, a.arena.resolve() / "maps", case)
            if a.binary and not (a.resume and (root / name).is_file())
            else json.loads((root / name).read_bytes())
        )
        if a.binary:
            check_profile(h)
        if a.binary and sha256(a.binary) != h["binary_sha256"]:
            raise ValueError("inconsistent binary")
        if (h["seed"], h["race"], h["opponent"], h["loop_limit"]) != (
            case["id"],
            RACES[key[0]],
            RACES[key[2]],
            8 * MINUTE,
        ):
            raise ValueError("capture does not match source")
        row = {"source": case["id"], "minute": case["minute"], "trial": summarize(h)}
        if a.baseline:
            ref = json.loads((a.baseline / name).read_bytes())
            row.update(
                baseline=summarize(ref), first_macro_difference=check_pair(ref, h)
            )
        return key, row

    with ThreadPoolExecutor(a.jobs) as pool:
        result = dict(pool.map(run, sorted(cases)))
    if len({row["trial"]["binary"] for row in result.values()}) != 1:
        raise ValueError("expected one candidate binary")
    (root / "results.json").write_text(json.dumps(result, indent=2))
    print("Completed", sorted(result))


if __name__ == "__main__":
    main()
