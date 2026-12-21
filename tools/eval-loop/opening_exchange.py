"""Compare the first exchange in two captured SC2 drill runs."""

import argparse
import itertools
import json
from collections import Counter
from pathlib import Path

from drill_orders import observation
from mix_drills import arena_module


def visible(units):
    return {u.tag: u for u in units if u.alliance in (1, 4) and u.display_type == 1}


def roster(units, scenario, names):
    """Keep the staged units, excluding unrelated starting structures."""
    teams = []
    for side, alliance in [(1, 1), (2, 4)]:
        expected = scenario[f"p{side}_start_types"]
        tags = []
        seen = Counter()
        for tag, u in units.items():
            name = names.get(u.unit_type, str(u.unit_type))
            if u.alliance == alliance and name in expected:
                seen[name] += 1
                tags.append(tag)
        if seen != expected:
            return None
        teams.append(tags)
    return teams


def describe(u):
    return (u.unit_type, u.pos.x, u.pos.y, u.health, u.shield, u.weapon_cooldown)


def drop(tags, previous, current, dead):
    total = 0
    for tag in tags & previous.keys():
        prior = previous[tag]
        if tag in dead:
            total += prior.health + prior.shield
        elif tag in current and current[tag].unit_type == prior.unit_type:
            u = current[tag]
            total += max(0, prior.health + prior.shield - u.health - u.shield)
    return total


def exchange(samples, teams):
    """Follow starting tags through retreat. Never count a gap in vision as a kill."""
    ours, theirs = map(set, teams)
    previous = {}
    first_fire = first_hit = first_enemy_hit = None
    rises = losses = fog = 0
    for elapsed, current, dead in samples:
        firing = sum(
            current[t].unit_type == previous[t].unit_type
            and current[t].weapon_cooldown > previous[t].weapon_cooldown
            for t in ours & previous.keys() & current.keys()
        )
        enemy_drop = drop(theirs, previous, current, dead)
        if first_fire is None and firing:
            first_fire = elapsed
        if first_enemy_hit is None and enemy_drop:
            first_enemy_hit = elapsed
        if first_hit is None and drop(ours, previous, current, dead):
            first_hit = elapsed
        # Observations cannot establish the order of two simultaneous changes.
        if first_hit is None:
            rises += firing
            losses += enemy_drop
            fog += bool(theirs - current.keys() - dead)
        theirs.difference_update(dead)
        previous = current
        if all(t is not None for t in (first_fire, first_enemy_hit, first_hit)):
            break
    return {
        "first_fire": first_fire,
        "first_loss": first_hit,
        "first_enemy_loss": first_enemy_hit,
        "cooldown_rises_before_loss": rises,
        "observed_enemy_hp_and_shield_lost_before_loss": losses,
        "incomplete_enemy_samples_before_loss": fog,
    }


def read_run(path, names):
    data = json.loads(path.read_text())
    results = {}
    for row in data["scenarios"]:
        name = row["id"]
        if name in results:
            raise ValueError(f"Duplicate scenario {name}")
        capture = row.get("duel_inputs")
        if not capture or capture == ".." or Path(capture).name != capture:
            raise ValueError(f"Need --capture-inputs for {name}")
        root = path.parent / "replays" / capture
        (game,) = json.loads((root / "contacts.json").read_text())["games"]
        if (game["name"], game["start"], game["side"]) != (name, row["start_loop"], 1):
            raise ValueError(f"Capture mismatch for {name}")
        if Path(game["mid"]).name != game["mid"] or game["mid"] in ("", ".."):
            raise ValueError(f"Invalid capture folder for {name}")
        game["path"] = root / game["mid"]
        orders = json.loads((game["path"] / "sent.json").read_text())
        ticks = [t for t in game["wire_ticks"] if t >= game["start"]]
        if (
            len(ticks) < 2
            or ticks[0] != game["start"]
            or len({b - a for a, b in itertools.pairwise(ticks)}) != 1
            or ticks[1] <= ticks[0]
        ):
            raise ValueError(f"Missing or irregular observations for {name}")
        frames = []
        for t in ticks:
            raw = observation(game, t).observation.raw_data
            frames.append(
                (t - game["start"], visible(raw.units), set(raw.event.dead_units))
            )
        initial = frames[0][1]
        fights = (row.get("concurrent") or {}).get("fights", [])
        groups = [f["starting_tags"] for f in fights] or [roster(initial, row, names)]
        assigned = [t for teams in groups if teams for side in teams for t in side]
        if len(set(assigned)) != len(assigned):
            raise ValueError(f"Overlapping start groups for {name}")
        layout = []
        contacts = []
        for i, teams in enumerate(groups):
            if (
                not teams
                or not all(teams)
                or any(
                    t not in initial or initial[t].alliance != alliance
                    for alliance, side in zip((1, 4), teams, strict=True)
                    for t in side
                )
            ):
                layout.append(None)
                contacts.append(None)
                continue
            layout.append(
                [sorted(describe(initial[t]) for t in side) for side in teams]
            )
            end = fights[i].get("end_loop") if fights else None
            stats = exchange((f for f in frames if end is None or f[0] <= end), teams)
            own = set(teams[0])
            stats["first_order"] = next(
                (
                    t - game["start"]
                    for t in ticks
                    if end is None or t - game["start"] < end
                    if any(
                        not own.isdisjoint(cmd["units"])
                        for cmd in orders.get(str(t), [])
                    )
                ),
                None,
            )
            # Each observation precedes the commands issued on its tick.
            order = stats["first_order"]
            stats["observed_before_first_order"] = [
                event
                for event in ("first_fire", "first_loss", "first_enemy_loss")
                if stats[event] is not None and (order is None or stats[event] <= order)
            ]
            stats["site"] = (
                fights[i]["site"] if fights else [row["arena_cx"], row["arena_cy"]]
            )
            stats["outcome"] = fights[i]["result"] if fights else row["winner"]
            contacts.append(stats)
        setup = dict(
            map=data["map"],
            engine=data["engine"],
            step=ticks[1] - ticks[0],
            sites=[f["site"] for f in fights],
            **{
                k: row[k]
                for k in (
                    "duel_seed",
                    "opponent_mode",
                    "p1_start_xy",
                    "arena_cx",
                    "arena_cy",
                    "p1_spec",
                    "p2_spec",
                    "p1_upgrades",
                    "p2_upgrades",
                    "applied_p1_upgrade_ids",
                    "applied_p2_upgrade_ids",
                )
            },
        )
        results[name] = (
            setup,
            layout,
            {
                "winner": row["winner"],
                "end_reason": row["end_reason"],
                "start_loop": game["start"],
                "contacts": contacts,
            },
        )
    return results


def compare(a, b):
    for name in sorted(a.keys() | b.keys()):
        problems = []
        if name not in a or name not in b:
            problems.append("missing scenario")
        else:
            left, right = a[name], b[name]
            problems.extend(k for k, v in left[0].items() if right[0][k] != v)
            if left[0].get("duel_seed") is None:
                problems.append("unknown seed")
            if None in left[1] or None in right[1]:
                problems.append("incomplete starting view")
            elif left[1] != right[1]:
                problems.append("different starting units or positions")
        yield {
            "scenario": name,
            "matched": not problems,
            "differences": problems,
            "before": a[name][2] if name in a else None,
            "after": b[name][2] if name in b else None,
        }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    args = parser.parse_args()
    names = arena_module().CANONICAL_UNIT_NAMES
    print(
        json.dumps(
            list(compare(read_run(args.before, names), read_run(args.after, names))),
            indent=2,
        )
    )
