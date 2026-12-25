"""Apply frozen tournament forecasts to the first interval of archived SC2 drills."""

import argparse
import json
from collections import Counter, defaultdict
from pathlib import Path
from statistics import mean

from drill_gallery import digest, recording, replay_index
from loss_sources import source_type
from spell_advisor import QUIET, SPELLS, WINDOW, keys, predict
from spell_review import perspectives
from spell_timeline import decode


def roster(counts):
    """Normalize the initial field roster to the replay catalog."""
    return {
        source_type(k.title().replace("-", "").replace("LurkerMp", "LurkerMP"))
        for k, n in counts.items()
        if n > 0
    }


def decisions(drill, events):
    """Short fights can establish an observed target, but cannot establish silence."""
    start, end = drill["start_loop"], drill["end_loop"]
    us, them = roster(drill["p1_start_types"]), roster(drill["p2_start_types"])
    matchup = drill["race"][0] + "v" + drill["enemy_race"][0]
    for caster in sorted(us.intersection(SPELLS)):
        orders = sorted(
            (
                e
                for e in events
                if start <= e[0] <= end
                and e[0] < start + WINDOW
                and e[2] == caster
                and e[1] in SPELLS[caster]
            ),
            key=lambda e: e[0],
        )
        common = {
            "caster": caster,
            "matchup": matchup,
            "complete": end - start >= WINDOW,
        }
        if common["complete"]:
            yield dict(
                **common,
                task="choice",
                group=caster,
                context="0|" + QUIET,
                label=orders[0][1] if orders else QUIET,
            )
        if orders and len(SPELLS[caster]) > 1:
            yield dict(
                **common,
                task="active",
                group=caster,
                context="0|" + QUIET,
                label=orders[0][1],
                tick=orders[0][0],
            )
        seen = set()
        for tick, spell, _, kind, target, relation, *_ in orders:
            if spell in seen:
                continue
            seen.add(spell)
            expected = "ally" if spell == "Transfuse" else "enemy"
            if kind == "unit" and target and relation == expected:
                yield dict(
                    **common,
                    task="target",
                    group=spell,
                    context="none",
                    label=source_type(target),
                    before=sorted(us if expected == "ally" else them),
                    tick=tick,
                )


def score(model, row):
    data = dict(row, task="choice") if row["task"] == "active" else row
    if not model.get(keys(data)[1]):
        return {"skip": "no matchup examples"}
    result = {}
    methods = [("advisor", False), ("baseline", True)]
    if row["task"] == "target":
        methods.append(("roster", True))
    for key, baseline in methods:
        p = predict(model, data, baseline)
        # Give the matchup prior exactly the same initial roster adjustment.
        if key == "roster" and any(k in row["before"] for k in p):
            p = {k: v if k in row["before"] else 0.1 * v for k, v in p.items()}
            total = sum(p.values())
            p = {k: v / total for k, v in p.items()}
        if row["task"] == "active":
            p.pop(QUIET, None)
            if not p:
                return {"skip": "no listed alternatives"}
            total = sum(p.values())
            p = {k: v / total for k, v in p.items()}
        result[key] = max(sorted(p), key=p.get)
        result[key + "_brier"] = (
            1 - 2 * p.get(row["label"], 0) + sum(v * v for v in p.values())
        )
    return result


def summary(rows):
    out = {}
    for task in ("choice", "active", "target"):
        cases = defaultdict(list)
        for row in rows:
            if row["task"] == task and not row.get("skip"):
                cases[row["scenario"]].append(row)
        if not cases:
            continue
        result = {"n": sum(map(len, cases.values())), "scenarios": len(cases)}
        methods = ["advisor", "baseline"]
        if task == "target":
            methods.append("roster")
        for method in methods:
            result[method + "_accuracy"] = mean(
                mean(r[method] == r["label"] for r in v) for v in cases.values()
            )
            result[method + "_brier"] = mean(
                mean(r[method + "_brier"] for r in v) for v in cases.values()
            )
        out[task] = result
    return out


def run(runs, weights, output):
    model = json.loads(weights.read_bytes())
    counts = Counter()
    rows = []
    seen = set()
    for report in sorted(runs.glob("*-drill/*/arena.json")):
        if report.parent.name not in ("candidate", "baseline"):
            continue
        raw = report.read_bytes()
        if b'"spellcasters"' not in raw:
            continue
        scenarios = json.loads(raw)["scenarios"]
        selected = [
            r
            for r in scenarios
            if r.get("category") == "spellcasters"
            and r["id"].startswith(("sc2-real-", "sc2-spl-", "sc2-pvp-"))
        ]
        if not selected:
            continue
        folder = report.parent / "replays"
        matches = Counter(
            (r.get("race"), r.get("enemy_race"), r.get("end_loop")) for r in scenarios
        )
        games = replay_index(folder)
        for drill in selected:
            counts["catalog_rows"] += 1
            if (
                drill.get("error")
                or not drill.get("end_loop")
                or drill.get("start_loop") is None
            ):
                counts["incomplete_report"] += 1
                continue
            if not roster(drill["p1_start_types"]).intersection(SPELLS):
                counts["no_modeled_caster"] += 1
                continue
            replay = recording(drill, folder, games, matches)
            if not replay:
                counts["no_unique_replay"] += 1
                continue
            sha = digest(replay)
            if sha in seen:
                counts["duplicate"] += 1
                continue
            seen.add(sha)
            stream = decode(replay)
            if not stream.get("commands") or stream["end"] != drill["end_loop"]:
                counts["no_commands_or_wrong_end"] += 1
                continue
            counts["decoded"] += 1
            if drill["end_loop"] - drill["start_loop"] < WINDOW:
                counts["short"] += 1
            events = perspectives(stream)[1]["events"]
            for row in decisions(drill, events):
                rows.append(
                    dict(
                        **row,
                        **score(model, row),
                        scenario=drill["id"],
                        sha=sha,
                        seed=drill.get("duel_seed"),
                        replay=str(replay.resolve()),
                        variant=report.parent.name,
                        winner=drill.get("winner"),
                    )
                )
    output.mkdir(parents=True, exist_ok=True)
    stats = {
        "weights_sha256": digest(weights),
        "coverage": counts,
        "all": summary(rows),
        "complete_only": summary([r for r in rows if r["complete"]]),
        "skips": Counter(r["skip"] for r in rows if "skip" in r),
    }
    for name, data in (("predictions", rows), ("evaluation", stats)):
        (output / (name + ".json")).write_text(
            json.dumps(data, sort_keys=True, indent=2) + "\n"
        )
    return stats


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("runs", "weights", "output"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    print(json.dumps(run(args.runs, args.weights, args.output), indent=2))
