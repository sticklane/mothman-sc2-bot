"""Compare the two opponent openings in scored local games."""

import json
import math
from collections import Counter
from datetime import UTC, datetime
from html import escape
from pathlib import Path

from ladder_worker import reviewed_pairs
from play_review import FPS, PRODUCTION, parse, profile, save
from replay_archive import digest, load

ARMS = ("baseline", "candidate")
LANES = ("attack", "defense", "external", "screen")


def opening(game):
    """Describe early production relative to the two starting locations."""
    race, x, y = game["bases"]["2"]
    _, a, b = game["bases"]["1"]
    dx, dy = a - x, b - y
    norm = dx * dx + dy * dy
    if not norm or game["end"] < 120 * FPS:
        return None
    expansion = {"P": "Nexus", "T": "CommandCenter", "Z": "Hatchery"}[race]
    structures = [r for r in game["buildings"] if r[1] == 2 and 0 < r[0] <= 120 * FPS]
    production = [r for r in structures if r[2] in PRODUCTION]
    sites = [r for r in structures if r[2] in PRODUCTION or r[2] == expansion]
    if not sites:
        return None
    name = profile(dict(game, buildings=structures), 1)["opening"]
    if name == "Unknown":
        return None

    # A proxy near midfield can still be closer to the opponent's start.
    # Use progress along the map axis so a sideways wall stays at home.
    def depth(r):
        return ((r[3] - x) * dx + (r[4] - y) * dy) / norm

    front = max(sites, key=depth)
    forward = [r[2] for r in sites if depth(r) >= 1 / 3]
    if expansion in forward:
        # Keep build order distinctions when both opponents proxy a hall.
        name = "Forward " + expansion + (" (" + name + ")" if production else "")
    return {
        "opening": name,
        "production": dict(Counter(r[2] for r in production)),
        "forward": dict(Counter(forward)),
        "expanded": any(r[2] == expansion for r in structures),
        "focus": [int(front[0]), front[3], front[4]],
        "distance": round(math.hypot(front[3] - x, front[4] - y), 1),
    }


def changes(left, right):
    if not left or not right:
        return None
    return [
        key
        for key in ("opening", "production", "forward", "expanded")
        if left[key] != right[key]
    ]


def opponent_evidence(game):
    """Keep the full-game evidence separate from the two-minute comparison."""
    events = {"starts": {}, "completed": {}, "kills_by": {}}

    def first(group, unit, tick):
        if tick and unit:
            events[group][unit] = min(tick, events[group].get(unit, tick))

    for tick, player, unit, *rest in game["buildings"]:
        if player == 2 and tick and not unit.startswith("CreepTumor"):
            first("starts", unit, tick)
            if len(rest) >= 3:
                first("completed", unit, rest[2])
    for tick, player, _, _, _, killer, *_ in game["kills"]:
        if player == 1:
            first("kills_by", killer, tick)
    return events


def inspect_game(root, row):
    path = Path(row["replay_path"])
    if not path.is_file():
        raise FileNotFoundError()
    key = digest(path)
    try:
        game = load(root / "play", key)
    except (OSError, ValueError, IndexError):
        game = parse(path)
    result = opening(game)
    if result:
        result["sha"] = key
    # A proxy can omit production at home or start after the comparison
    # window. Keep its tracker evidence even if the opening is unknown.
    evidence = opponent_evidence(game) if row.get("bot2_cheese_profile") else None
    return result, evidence


def matches(root):
    for folder in sorted((root / "runs").glob("*-*"), reverse=True):
        if folder.name.rsplit("-", 1)[-1] not in LANES:
            continue
        comparison = folder / "comparison.json"
        if not comparison.exists():
            continue
        docs = {
            arm: json.loads((folder / arm / "summary.json").read_text()) for arm in ARMS
        }
        scored = reviewed_pairs(folder, json.loads(comparison.read_text()), docs)
        index = {
            (arm, tuple(r[k] for k in ("bot1", "bot2", "map", "random_seed"))): r
            for arm, doc in docs.items()
            for r in doc["matches"]
        }
        for pair in scored["pairs"]:
            fixture = tuple(pair["fixture"])
            record = {"run": folder.name, **pair}
            for arm in ARMS:
                try:
                    row = index[arm, fixture]
                    if row.get("bot2_cheese_profile"):
                        record.setdefault("requested", {})[arm] = row[
                            "bot2_cheese_profile"
                        ]
                    record[arm], evidence = inspect_game(root, row)
                    if evidence:
                        record.setdefault("evidence", {})[arm] = evidence
                except (
                    OSError,
                    ValueError,
                    KeyError,
                    TypeError,
                    IndexError,
                    EOFError,
                ) as err:
                    record[arm] = None
                    record[arm + "_error"] = type(err).__name__
            record["differences"] = changes(record["baseline"], record["candidate"])
            yield record


def arm_cell(item):
    t, x, y = item["focus"]
    link = f"play/index.html#{item['sha']}:1:{max(0, t - int(10 * FPS))}:{x}:{y}:field"

    def counts(group):
        return ", ".join(f"{v} × {escape(k)}" for k, v in sorted(group.items()))

    location = counts(item["forward"]) + " forward" if item["forward"] else "Home side"
    expand = "Additional town hall started" if item["expanded"] else "One base"
    return (
        f'<a href="{link}">{escape(item["opening"])} ↗</a><br>'
        f"{counts(item['production']) or 'No other tracked buildings'}<br>{location} · {item['distance']} tiles from start<br>{expand}"
    )


def evidence_cell(row, arm):
    requested = row["requested"].get(arm)
    if not requested:
        return "No strategy requested"
    evidence = row.get("evidence", {}).get(arm)
    heading = f"<strong>{escape(requested)}</strong>"
    if not evidence:
        return heading + "<br>Replay evidence unavailable"

    def listing(group):
        items = sorted(evidence[group].items(), key=lambda x: x[1])
        return (
            ", ".join(
                f"{escape(unit)} {sec // 60}:{sec % 60:02d}"
                for unit, tick in items
                for sec in [int(tick / FPS)]
            )
            or "None recorded"
        )

    return (
        heading
        + "<br>Started "
        + listing("starts")
        + "<br>Completed "
        + listing("completed")
        + "<br>First credited kills by unit type "
        + listing("kills_by")
    )


def report(rows):
    changed = [r for r in rows if r["differences"]]
    changed.sort(key=lambda r: r["delta"] == 0)
    unknown = sum(r["differences"] is None for r in rows)
    total = sum(bool(r["delta"]) for r in rows)
    swings = sum(bool(r["delta"]) for r in changed)
    page = [
        f"""<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Mothman | Opponent openings</title><style>
body{{margin:2rem auto;padding:0 4vw 4rem;max-width:1100px;background:#10191e;color:#e0eceb;font:16px/1.5 system-ui}}
h1{{line-height:1.14}}p{{max-width:78ch}}a,strong{{color:#93e4ce}}small{{color:#acc5ce}}
table{{border-collapse:collapse;text-align:left;width:100%}}td,th{{padding:12px 9px;vertical-align:top;border-bottom:1px solid #3d545d}}section{{overflow:auto}}td{{min-width:180px}}
</style><h1>Did we face the same opening?</h1>
<p><strong>{swings} of {total} score changes</strong> came against different opponent openings.
A better or worse result still counts in local testing. Replay both sides before attributing the difference to the bot.</p>
<p>{len(rows)} scored pairs across local practice builds · {len(changed)} with differences ·
{len(rows) - len(changed) - unknown} with similar openings · {unknown} without enough evidence.</p>
<p>Compare the opponent’s opening label and the production buildings, early defenses and additional town halls started by 2:00. A forward town hall can block our expansion.
Forward in the placement count means at least a third of the way from their starting base toward ours along the line between bases.
Distances refer to the building furthest along that line. These checks can miss differences in unit orders, scouting or timing.</p>
<p><small>Includes repeat fixtures. Confirmation games stay separate. Links open each replay near the building placement.</small></p>
<section><table><thead><tr><th>Changed opening</th><th>Reference opponent</th><th>Test opponent</th></tr></thead><tbody>"""
    ]
    for row in changed:
        bot, opp, arena, _ = row["fixture"]
        start, lane = row["run"].split("-", 1)
        label = (
            datetime.fromtimestamp(int(start) / 1e9, UTC).strftime("%b %d %H:%M UTC")
            + " · "
            + lane
        )
        result = (
            "Worse" if row["delta"] < 0 else "Better" if row["delta"] else "Same score"
        )
        page.append(
            f"<tr><td><strong>{result}</strong><br>{escape(bot)} vs {escape(opp)}"
            f"<br>{escape(arena)}<br><small>{escape(label)}</small></td>"
            f"<td>{arm_cell(row['baseline'])}</td><td>{arm_cell(row['candidate'])}</td></tr>"
        )
    page.append("</tbody></table></section>")
    drills = [r for r in rows if r.get("requested")]
    if drills:
        page.append(
            "<h2>Scheduled attacks and replay evidence</h2>"
            "<p>Each pair lists the requested opponent strategy, first building starts, "
            "first completions and first credited kills over the entire game. "
            "A building alone cannot establish that an attack reached our base. "
            "These events do not change the opening comparison or match score.</p>"
            "<section><table><thead><tr><th>Fixture</th><th>Reference opponent</th>"
            "<th>Test opponent</th></tr></thead><tbody>"
        )
        for row in drills:
            bot, opp, arena, _ = row["fixture"]
            page.append(
                f"<tr><td>{escape(bot)} vs {escape(opp)}<br>{escape(arena)}"
                f"<br><small>{escape(row['run'])}</small></td>"
                f"<td>{evidence_cell(row, 'baseline')}</td>"
                f"<td>{evidence_cell(row, 'candidate')}</td></tr>"
            )
        page.append("</tbody></table></section>")
    return "".join(page) + "</html>"


def publish(root):
    rows = list(matches(root))
    save(root / "opening-pairs.json", json.dumps(rows, allow_nan=False))
    save(root / "opening-pairs.html", report(rows))


if __name__ == "__main__":
    publish(Path(__file__).resolve().parent / "runtime")
