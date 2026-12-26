"""Compare observed completions and production capacity through minute five."""

import argparse
import json
import sys
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from html import escape
from pathlib import Path
from statistics import median

from clips import hallucinated
from maxout_cohorts import RACE, RULES, opening_matches
from native_opening import sha256
from play_review import FPS, _replay_tools, clean, played_year

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from production_facilities import (
    PROD_FACILITY_GROUP,
    RACE_FACILITY_GROUPS,
    REACTOR_SLOT_GROUP,
    TRAINED_UNIT_BUILD_SEC,
    ZERG_LARVA_CONSUMED,
)

STOP = round(300 * FPS)
WINDOWS = {
    **{f"{m}m": (0, 60 * m) for m in range(1, 6)},
    "third": (210, 240),
    "last": (240, 300),
}
WORKERS = {"Protoss": "Probe", "Terran": "SCV", "Zerg": "Drone"}


def group(name):
    if name.endswith("Flying") or name in {"Queen", "QueenBurrowed"}:
        return None
    if name in REACTOR_SLOT_GROUP:
        return REACTOR_SLOT_GROUP[name]
    if name in PROD_FACILITY_GROUP:
        return PROD_FACILITY_GROUP[name][1]
    return None


def tracker(events, *, through=STOP):
    """Use the producer tag, including its recycle generation, for birth gaps."""
    sides = {
        i: {
            "builds": [],
            "stats": [],
            "births": [],
            "slots": [],
            "deliveries": [],
            "delays": [],
            "unlinked": 0,
        }
        for i in (1, 2)
    }
    objects = {}
    active = {}

    def change(tag, side, name, tick):
        facility = group(name)
        before = active.get(tag)
        if before and (side, facility) != before[:2]:
            owner, old, start, births = active.pop(tag)
            sides[owner]["slots"].append((old, start, tick, births))
        if side in sides and facility and tag not in active:
            active[tag] = (side, facility, tick, [])

    def deliver(side, name, t, warp, creator):
        if t == 0:
            return
        s = sides[side]
        s["births"].append((t, name))
        if name in TRAINED_UNIT_BUILD_SEC:
            facility, normal, cooldown = TRAINED_UNIT_BUILD_SEC[name]
            s["deliveries"].append((t, facility, cooldown if warp else normal))
            linked = creator in active and active[creator][:2] == (side, facility)
            if name in {"Probe", "SCV"}:
                if linked:
                    active[creator][3].append(t)
                else:
                    s["unlinked"] += 1
            elif not warp and linked:
                # No fabricated lane assignment for a warp-in or reactor.
                # Count only pauses that end in a known normal delivery.
                _, _, opened, prior = active[creator]
                last = prior[-1] if prior else opened
                delay = max(0.0, (t - last) / FPS - normal)
                s["delays"].append((t, facility, name, creator, last, delay))
                prior.append(t)

    for e in events:
        tick = e["_gameloop"]
        if tick > through:
            break
        kind = e["_event"].rsplit(".", 1)[-1]
        if kind == "SPlayerStatsEvent" and e["m_playerId"] in sides:
            supply = e["m_stats"]["m_scoreValueFoodUsed"] / 4096
            sides[e["m_playerId"]]["stats"].append((tick, supply))
            continue
        if "m_unitTagIndex" not in e:
            continue
        tag = (e["m_unitTagIndex"], e["m_unitTagRecycle"])
        if kind in {"SUnitBornEvent", "SUnitInitEvent"}:
            side = e["m_controlPlayerId"]
            if side not in sides or hallucinated(e):
                continue
            name = clean(e["m_unitTypeName"])
            done = kind == "SUnitBornEvent"
            objects[tag] = (side, name, done)
            if not done or (not tick and name in RACE):
                sides[side]["builds"].append((tick, name))
            if done:
                change(tag, side, name, tick)
                creator = (
                    e.get("m_creatorUnitTagIndex"),
                    e.get("m_creatorUnitTagRecycle"),
                )
                deliver(side, name, tick, False, creator)
        elif tag in objects:
            side, name, done = objects[tag]
            if kind == "SUnitDiedEvent":
                change(tag, None, "", tick)
                del objects[tag]
                continue
            if kind == "SUnitDoneEvent" and not done:
                done = True
                # Warped units appear first as foundations. Do not credit a
                # cancelled warp or a normal train that finished after research
                # with a Warp Gate cooldown.
                if side in sides and name in TRAINED_UNIT_BUILD_SEC:
                    deliver(side, name, tick, True, None)
            elif kind == "SUnitTypeChangeEvent":
                name = clean(e["m_unitTypeName"])
            elif kind == "SUnitOwnerChangeEvent":
                side = e["m_controlPlayerId"]
            else:
                continue
            objects[tag] = (side, name, done)
            if done:
                change(tag, side, name, tick)
    for tag in list(active):
        change(tag, None, "", through)
    return sides


def window(side, race, start, end):
    """Clip exposures to the window and credit output at delivery, not order."""
    left, right = round(start * FPS), round(end * FPS)
    ready = Counter()
    work = Counter()
    count = Counter()
    worker = WORKERS[race]
    gap = 0.0
    longest = 0.0
    for facility, opened, closed, births in side["slots"]:
        a, b = max(left, opened), min(right, closed)
        if b <= a:
            continue
        ready[facility] += (b - a) / FPS
        if facility in {"Nexus", "CommandCenter"}:
            # Time beyond a nominal worker cycle since a delivery or
            # opening. Include the censored tail. Preserve the prior
            # delivery when an interval straddles a window boundary.
            cycle = TRAINED_UNIT_BUILD_SEC[worker][1] * FPS
            last = opened
            for tick in (*births, closed):
                interval = max(0, min(b, tick) - max(a, last + cycle)) / FPS
                longest = max(longest, interval)
                gap += interval
                last = tick
    for tick, facility, seconds in side["deliveries"]:
        if left < tick <= right:
            count[facility] += 1
            work[facility] += seconds
    groups = {}
    for facility in RACE_FACILITY_GROUPS[race]:
        if facility == "Queen":
            continue
        sec = ready[facility]
        if facility == "Hatchery":
            groups[facility] = {"slot_seconds": round(sec, 2)}
            continue
        groups[facility] = {
            "slot_seconds": round(sec, 2),
            "completions": count[facility],
            "nominal_pct": (
                round(100 * work[facility] / sec, 2) if sec >= 30 else None
            ),
        }
    births = Counter(name for tick, name in side["births"] if left < tick <= right)
    result = {
        "facilities": groups,
        "workers": births[worker],
        "units": {
            unit: n
            for unit, n in births.items()
            if unit in TRAINED_UNIT_BUILD_SEC
            or unit in ZERG_LARVA_CONSUMED
            or unit == "Queen"
        },
    }
    if race == "Zerg":
        equivalents = sum(
            n * ZERG_LARVA_CONSUMED.get(unit, 0) for unit, n in births.items()
        )
        result.update(
            queens=births["Queen"],
            larva_per_hatch_minute=(
                round(60 * equivalents / ready["Hatchery"], 2)
                if ready["Hatchery"] >= 60
                else None
            ),
        )
    else:
        waits = defaultdict(list)
        for tick, facility, name, producer, last, delay in side["delays"]:
            if left < tick <= right:
                waits[facility].append(
                    {
                        "unit": name,
                        "producer": producer,
                        "from": last,
                        "delivery": tick,
                        "excess_seconds": round(delay, 2),
                    }
                )
        result.update(
            production_gaps=dict(waits),
            worker_gap_seconds=round(gap, 2) if not side["unlinked"] else None,
            longest_gap_seconds=round(longest, 2) if not side["unlinked"] else None,
        )
    return result


def decode(path, digest):
    path = Path(path)
    if sha256(path) != digest:
        raise ValueError(f"replay hash mismatch for {path}")
    tools = _replay_tools()
    archive = tools.StdlibMPQArchive(str(path))
    protocol = tools.StdlibS2Protocol
    header = protocol.decode_replay_header(
        archive.header["user_data_header"]["content"]
    )
    build = header["m_version"]["m_baseBuild"]
    if header["m_elapsedGameLoops"] < STOP:
        return build, {}
    details = archive.read_file("replay.details")
    raw, _ = tools.decode_versioned(details, 0)
    players = protocol.decode_replay_details(details)["m_playerList"]
    if raw.get(12) != 4 or sum(p["m_observe"] == 0 for p in players) != 2:
        raise ValueError(f"expected a faster 1v1 for {path}")
    sides = tracker(
        protocol.decode_replay_tracker_events(
            archive.read_file("replay.tracker.events")
        )
    )
    races = {}
    for i, side in sides.items():
        starts = [name for tick, name in side["builds"] if not tick and name in RACE]
        # The lobby can outlast a resignation. Require a live tracker
        # sample for each player at the actual five minute boundary.
        if not side["stats"] or side["stats"][-1][0] < STOP:
            return build, {}
        if len(starts) != 1:
            raise ValueError(f"unexpected starting halls in {path}")
        races[i] = PROD_FACILITY_GROUP[starts[0]][0]
    rows = {}
    for i, side in sides.items():
        matchup = races[i][0] + "v" + races[3 - i][0]
        rows[i] = {
            "side": i,
            "matchup": matchup,
            "build": build,
            "year": played_year(raw.get(5)),
            "unlinked": side["unlinked"],
            "prefix": opening_matches(matchup, side),
            "windows": {
                name: window(side, races[i], *bounds)
                for name, bounds in WINDOWS.items()
            },
        }
    return build, rows


def pro_replay(entry):
    build, sides = decode(entry["path"], entry["sha"])
    return {**entry, "build": build, "sides": list(sides.values())}


def reference(manifest, jobs):
    if len({r["sha"] for r in manifest}) != len(manifest):
        raise ValueError("duplicate pro replay across input rows")
    if not manifest or any(r["split"] not in {"validation", "train"} for r in manifest):
        raise ValueError("expected frozen training and validation replay rows")
    with ProcessPoolExecutor(max_workers=jobs) as pool:
        return list(pool.map(pro_replay, manifest, chunksize=5))


def local_cases(values):
    """Cross-check paired maxout_value observations against their original replays."""
    if values["loop"] != STOP or not values["cases"]:
        raise ValueError("expected paired cases through five minutes")
    arms = values["cases"][0]["arms"].keys()
    seen = set()
    rows = []
    for case in values["cases"]:
        c = case["controls"]
        matchup = c["case"]["id"].replace("-", "")
        key = matchup, c["seed"], c["map_sha256"]
        if key in seen or len(arms) < 2 or case["arms"].keys() != arms:
            raise ValueError(f"duplicate case or different arms for {key}")
        seen.add(key)
        for label, arm in case["arms"].items():
            _, sides = decode(arm["replay"], arm["replay_sha256"])
            side = sides.get(c["player_id"])
            if not side or side["matchup"] != matchup or matchup not in RULES:
                raise ValueError(f"wrong or incomplete replay for {key} {label}")
            if side["windows"]["5m"]["workers"] != arm["workers_completed"]:
                raise ValueError(f"worker count disagreement for {key} {label}")
            rows.append(dict(**side, arm=label, map=c["map"], seed=c["seed"], **arm))
    return rows


# The season and split stay separate even when a particular cell is empty.
COHORTS = {
    "Held out 2025/26": ("validation", (2025, 2026)),
    "Held out 2024": ("validation", (2024,)),
    "Train 2025/26": ("train", (2025, 2026)),
    "Train 2024": ("train", (2024,)),
}
PERIODS = {
    **{f"{m}m": f"Start to {m}:00" for m in (5, 1, 2, 3, 4)},
    "third": "3:30 to 4:00",
    "last": "4:00 to 5:00",
}


def matched_sides(pro):
    groups = defaultdict(list)
    for game in pro:
        for side in game["sides"]:
            if not side["prefix"]:
                continue
            for name, (split, years) in COHORTS.items():
                if game["split"] == split and side["year"] in years:
                    groups[side["matchup"], name].append(side)
                    break
            else:
                raise ValueError(f"no season group for {game['sha']}")
    return groups


def measures(row, period):
    sample = row["windows"][period]
    yield "New workers", sample["workers"]
    if "queens" in sample:
        yield "New Queens", sample["queens"]
        yield "Larva equivalents per hatch-minute", sample["larva_per_hatch_minute"]
    else:
        yield "Worker gaps, hall-seconds", sample["worker_gap_seconds"]
        yield "Longest worker gap, s", sample["longest_gap_seconds"]
    for facility, metrics in sample["facilities"].items():
        yield f"{facility} slot-seconds", metrics["slot_seconds"]
        if "nominal_pct" in metrics:
            yield f"{facility} completions", metrics["completions"]
            yield f"{facility} nominal load, %", metrics["nominal_pct"]
            if facility not in {"Nexus", "CommandCenter"}:
                gaps = sample["production_gaps"].get(facility, [])
                yield (
                    f"{facility} longest gap, s",
                    max((g["excess_seconds"] for g in gaps), default=None),
                )


def typical(values):
    data = [v for v in values if v is not None]
    if not data:
        return "n/a"
    label = f"{median(data):.1f}"
    return label if len(data) == len(values) else f"{label} ({len(data)})"


def tables(pro, local):
    groups = matched_sides(pro)
    labels = list(dict.fromkeys(r["arm"] for r in local))
    if set(labels).intersection(COHORTS):
        raise ValueError("arm label overlaps a pro cohort")
    for matchup in RULES:
        cases = [r for r in local if r["matchup"] == matchup]
        if not cases:
            continue
        columns = {
            k: group for k in labels if (group := [r for r in cases if r["arm"] == k])
        }
        columns.update({k: groups[matchup, k] for k in COHORTS})
        header = ["Measure", *columns]
        rows = [
            ["Sides", *[len(v) for v in columns.values()]],
            [
                "Opening matched",
                *[sum(r["prefix"] for r in v) for v in columns.values()],
            ],
        ]
        for period, name in PERIODS.items():
            data = [[dict(measures(r, period)) for r in v] for v in columns.values()]
            body = [
                [metric, *[typical([r[metric] for r in col]) for col in data]]
                for metric in data[0][0]
            ]
            yield matchup, name, header, rows + body
        units = sorted(
            {
                unit
                for col in columns.values()
                for r in col
                for unit in r["windows"]["5m"]["units"]
            }
        )
        body = []
        for unit in units:
            cells = []
            for column in columns.values():
                totals = [r["windows"]["5m"]["units"].get(unit, 0) for r in column]
                made = sum(n > 0 for n in totals)
                cells.append(
                    f"{made}/{len(totals)} · {typical(totals)}" if totals else "n/a"
                )
            body.append([unit, *cells])
        yield (
            matchup,
            "Units by 5:00 (sides producing / sides observed · median output)",
            header,
            body,
        )
        if matchup[0] != "Z":
            body = []
            for r in cases:
                for minute in r["worker_idle"]:
                    idle = r["worker_idle"][minute]
                    fields = (
                        "idle_hall_loops",
                        "below_target_open_idle_hall_loops",
                        "gross_funded_below_target_idle_hall_loops",
                        "gross_funded_at_target_idle_hall_loops",
                    )
                    body.append(
                        [
                            r["arm"],
                            r["map"].removesuffix(".SC2Map"),
                            r["seed"],
                            minute,
                            *[f"{idle[key] / FPS:.1f}" for key in fields],
                        ]
                    )
            yield (
                matchup,
                "Sampled local queues",
                [
                    "Arm",
                    "Map",
                    "Seed",
                    "Minute",
                    "Idle hall-s",
                    "Open below target",
                    "Funded below target",
                    "Funded at or above target",
                ],
                body,
            )


def report(pro, local):
    retained = [g for g in pro if g["sides"]]
    eligible = [s for g in retained for s in g["sides"]]
    validation = [g for g in pro if g["split"] == "validation"]
    title = "Opening production through five minutes"
    notes = [
        (
            f"{len(retained)} of {len(pro)} verified professional games had both sides tracked "
            f"through 5:00, including {sum(bool(g['sides']) for g in validation)} of "
            f"{len(validation)} held-out games. {sum(s['prefix'] for s in eligible)} of "
            f"{len(eligible)} player openings matched. Local builds "
            f"{sorted({s['build'] for s in local})}. Pro builds {sorted({g['build'] for g in retained})}."
        ),
        (
            "Compare medians within an opening. Only matching professional sides enter the tables. "
            "Local results include all paired controls. A local column with unmatched openings is "
            "context only. Parentheses give the usable count if smaller than the column total. "
            "Training games are descriptive. Patches, maps and opponent pressure differ."
        ),
        (
            "Workers count new completions, including those later lost or consumed. Worker gaps sum "
            "time beyond 12 seconds since each grounded hall opened or last delivered a worker, "
            "including the unfinished tail. Unlinked births make gaps unknown. Morphs can extend gaps."
        ),
        (
            "Nominal load credits each delivery its standard training time or Warp Gate cooldown "
            "per completed slot-second. At least 30 slot-seconds are required. Chrono Boost and "
            "orders that cross boundaries can give over 100%. Reactors add slots while assigned "
            "by tracker type. Swaps and research can distort capacity. Replay load and gaps "
            "are proxies. Zerg output uses completed units in Larva equivalents "
            "per completed Hatchery, Lair or Hive minute, with at least 60 hatch-seconds."
        ),
        (
            "Army gaps measure the time from a building opening or last delivery to its next "
            "delivery beyond the new unit’s nominal training time. The delivery determines the "
            "window. They exclude warp-ins, unfinished orders and buildings with no deliveries. "
            "Overlapping reactor orders can hide pauses. Check completions and slot-seconds too."
        ),
        (
            "Local queues use four-loop observations, crediting worker starts in the same step. "
            "Hall-seconds add across bases. Funded means minerals and supply before escrow or "
            "other purchases. Below target, count up to the worker deficit. Once the target is met, "
            "show affordable idle capacity separately. Some waits protect other orders."
        ),
    ]
    md = [f"# {title}", *notes]
    html = [
        """<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>
body{font:16px/1.45 system-ui;color:#1c3042;margin:1rem auto;padding:0 1rem;max-width:72rem}
nav{display:flex;flex-wrap:wrap;gap:.55rem;position:sticky;top:0;background:white;padding:.6rem 0;z-index:1}
a{color:#075b72;padding:.3rem .65rem;border-radius:.4rem;background:#dbf2ec}
h2{scroll-margin-top:8rem}div{overflow-x:auto}summary{cursor:pointer;font-weight:650;padding:.6rem 0}
table{width:100%;font-size:.89rem;border-collapse:collapse;font-variant-numeric:tabular-nums}
td,th{padding:.38rem .65rem;white-space:nowrap;text-align:right;border-bottom:1px solid #d8e1e7}
tr>*:first-child{position:sticky;left:0;text-align:left;white-space:normal;min-width:8rem;background:white}
th,tr:first-child th:first-child{background:#173c50;color:white}
tr:hover td{background:#e1f6f1}details{border-top:1px solid #b9ccd4}
</style>""",
        f"<title>{title}</title><h1>{title}</h1><p>{escape(notes[0])}</p>",
        "<details><summary>How to read the comparisons</summary>",
        *[f"<p>{escape(n)}</p>" for n in notes[1:]],
        "</details><nav>",
        *[
            f'<a href="#{m}">{m}</a>'
            for m in RULES
            if any(s["matchup"] == m for s in local)
        ],
        "</nav>",
    ]
    for matchup, name, header, rows in tables(pro, local):
        if name == PERIODS["5m"]:
            md.extend([f"## {matchup}", RULES[matchup]])
            html.append(
                f'<h2 id="{matchup}">{matchup}</h2><p>{escape(RULES[matchup])}</p>'
            )
        lines = [
            "| " + " | ".join(str(c).replace("|", "&#124;") for c in r) + " |"
            for r in [header, *rows]
        ]
        lines.insert(1, "|---|" + "---:|" * (len(header) - 1))
        md.extend([f"### {name}", "\n".join(lines)])
        opened = " open" if name == PERIODS["5m"] else ""
        html.append(f"<details{opened}><summary>{name}</summary><div><table>")
        for i, row in enumerate([header, *rows]):
            tag = "td" if i else "th"
            html.append(
                "<tr>"
                + "".join(f"<{tag}>{escape(str(c))}</{tag}>" for c in row)
                + "</tr>"
            )
        html.append("</table></div></details>")
    return "\n\n".join(md) + "\n", "\n".join(html) + "</html>\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path, help="output of maxout_manifest.py")
    parser.add_argument("value", type=Path, help="paired maxout_value.py output")
    parser.add_argument("output", type=Path)
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()
    local = local_cases(json.loads(args.value.read_bytes()))
    pro = reference(json.loads(args.manifest.read_bytes()), args.jobs)
    markdown, html = report(pro, local)
    args.output.mkdir(parents=True, exist_ok=True)
    (args.output / "reference.json").write_text(json.dumps(pro))
    (args.output / "local.json").write_text(json.dumps(local, indent=2))
    (args.output / "report.md").write_text(markdown)
    (args.output / "report.html").write_text(html)
    print(markdown.splitlines()[2])


if __name__ == "__main__":
    main()
