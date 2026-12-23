"""Compare frozen bots on the same duel or ladder observations."""

import argparse
import hashlib
import json
import math
import shutil
import struct
import subprocess
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from area_orders import area_orders, attach_tracker


def stage(
    dest, replay, race, side, start, step, until, *,
    ladder_bot=None, opponent=None, cheese_profile=None,
):
    if not 0 < step <= until or not 0 <= start <= until or start % step or until % step:
        raise ValueError("release and cutoff must be on the observation clock")
    if ladder_bot:
        slots = {f"Mothman-{r}{v}" for r in (race[0], "X") for v in ("", "2", "C")}
        if ladder_bot not in slots or start != 0:
            raise ValueError("ladder bot must match the played race and start at loop zero")
        if cheese_profile and not ladder_bot.endswith("C"):
            raise ValueError("cheese profile requires a cheese bot")
    elif not start or opponent or cheese_profile:
        raise ValueError("loop zero and ladder settings require a ladder bot")
    raw = replay.read_bytes()
    sha = hashlib.sha256(raw).hexdigest()
    mid = f"{sha}-{side}"
    game = {
        "mid": mid,
        "sha": sha,
        "side": side,
        "name": replay.name,
        "race": race,
        "start": start,
        "capture_runtime_data": True,
        "sample_ticks": [],
        "wire_ticks": list(range(0 if ladder_bot else step, until + 1, step)),
    }
    if ladder_bot:
        game["ladder"] = {
            "bot": ladder_bot,
            "opponent": opponent or ladder_bot,
            "profile": cheese_profile or "auto",
        }
    dest.mkdir()
    (dest / f"{mid}.SC2Replay").write_bytes(raw)
    shutil.copyfile(
        Path(__file__).with_name("observe_workers.py"), dest / "observe_workers.py"
    )
    (dest / "contacts.json").write_text(json.dumps({"games": [game]}))


def plan(root, data, race, step, until):
    if step <= 0 or until <= 0 or until % step:
        raise ValueError("need a positive step and aligned cutoff")
    games = []
    manifest = root / "contacts.json"
    if manifest.exists():
        rows = json.loads(manifest.read_text())["games"]
    else:
        rows = json.loads((root / "games.json").read_text())
    for row in rows:
        if row.get("race", race) != race:
            raise ValueError("race differs from staged drill")
        start = row["start"]
        proxy = row.get("source") == "duel-proxy"
        ladder = row.get("ladder")
        if ladder and (proxy or start != 0):
            raise ValueError("ladder observations must begin at zero without duel setup")
        ticks = [t for t in row["wire_ticks"] if t <= until]
        if (
            not ticks
            or ticks != list(range(0 if proxy or ladder else step, until + 1, step))
            or start not in ticks
        ):
            raise ValueError(
                f"need continuous observations through release and cutoff for {row['mid']}"
            )
        folder = (root / row["mid"]).resolve()
        if folder.parent != root.resolve() or row["side"] not in (1, 2):
            raise ValueError("invalid observation folder or player")
        games.append(
            {
                "path": str(folder),
                "data": str(data.resolve() if data else folder / "data.pb"),
                "name": row["name"],
                "side": row["side"],
                "start": start,
                "ticks": ticks,
                **({"proxy_macro": row["allow_macro"]} if proxy else {}),
                **({"ladder": ladder} if ladder else {}),
            }
        )
    if not games:
        raise ValueError("no drills")
    return {"race": race, "games": games}


def run(repo, inputs):
    driver = Path(__file__).with_name("drill-orders.rkt").resolve()
    result = subprocess.run(
        ["racket", "-S", str(repo.resolve()), str(driver)],
        cwd=repo,
        input=json.dumps(inputs),
        text=True,
        capture_output=True,
        check=False,
    )
    if result.returncode:
        raise RuntimeError(f"{repo}: {result.stderr[-1400:]}")
    return json.loads(result.stdout)


def observation(game, tick):
    from s2clientprotocol import sc2api_pb2 as sc

    simulated = "feedback_dir" in game and tick > game["feedback_after"]
    path = Path(game["feedback_dir" if simulated else "path"]) / f"{tick}.pb"
    response = sc.Response.FromString(path.read_bytes()).observation
    obs = response.observation
    if obs.game_loop != tick or obs.player_common.player_id != game["side"]:
        raise ValueError(f"wrong clock or player in {path}")
    return response


def arrivals(game, unit_type):
    """Measure uninterrupted waits from first sight, including unfinished waits."""
    rows, waiting = {}, {}
    for tick in game["ticks"]:
        response = observation(game, tick)
        commands = {}
        for action in response.actions:
            for tag in action.action_raw.unit_command.unit_tags:
                commands.setdefault(tag, action.game_loop)
        seen = set()
        for u in response.observation.raw_data.units:
            if u.alliance != 1 or u.unit_type != unit_type or u.build_progress < 1:
                continue
            tag = u.tag
            seen.add(tag)
            if tag not in rows:
                rows[tag] = waiting[tag] = {
                    "tag": tag, "first_seen": tick, "xy": [u.pos.x, u.pos.y],
                    "wait_loops": 0, "max_displacement": 0, "event": "cutoff",
                }
            row = waiting.get(tag)
            if row is None:
                continue
            if tag in commands or u.orders or u.weapon_cooldown > 0:
                row["event"] = ("command" if tag in commands else
                                "order" if u.orders else "cooldown")
                row["observed_at"] = tick
                if tag in commands:
                    row["command_loop"] = commands[tag]
                del waiting[tag]
            else:
                row["wait_loops"] = tick - row["first_seen"]
                row["max_displacement"] = max(
                    row["max_displacement"], math.dist(row["xy"], [u.pos.x, u.pos.y])
                )
        for tag in waiting.keys() - seen:
            waiting.pop(tag)["event"] = "left_view"
    return list(rows.values())


def recorded_window(game, tick):
    """Prefer actual requests, including rejections, before replay observations."""
    if "proxy_macro" in game:
        sent = json.loads((Path(game["path"]) / "sent.json").read_text())
        return {
            "source": "proxy_requests",
            "through": tick,
            "commands": sent.get(str(tick), []),
        }
    following = next((t for t in game["ticks"] if t > tick), None)
    if following is None:
        return None
    response = observation(game, following)
    commands = []
    for action in response.actions:
        if not tick < action.game_loop <= following:
            continue
        if not action.action_raw.HasField("unit_command"):
            continue
        cmd = action.action_raw.unit_command
        point = cmd.target_world_space_pos
        commands.append(
            {
                "loop": action.game_loop,
                "units": sorted(cmd.unit_tags),
                "ability": cmd.ability_id,
                "target": cmd.target_unit_tag,
                "x": point.x if cmd.HasField("target_world_space_pos") else None,
                "y": point.y if cmd.HasField("target_world_space_pos") else None,
                "queued": cmd.queue_command,
            }
        )
    return {"through": following, "commands": commands}


def request_changes(game, baseline, candidate, sent):
    """Attribute responses only to requests reproduced by the baseline."""
    counts = Counter()
    for tick, left, right in zip(game["ticks"], baseline, candidate, strict=True):
        if tick < game["start"]:
            continue
        actual = {}
        for cmd in sent.get(str(tick), []):
            actual.setdefault(command_signature(cmd), []).append(cmd.get("result"))
        old = Counter(map(command_signature, left))
        new = Counter(map(command_signature, right))
        for sig in old.keys() | new.keys() | actual.keys():
            results = actual.get(sig, [])
            kept = min(old[sig], new[sig])
            counts[sig[0], "added", None] += new[sig] - kept
            counts[sig[0], "unreproduced", None] += max(0, len(results) - old[sig])
            # Identical commands can receive different responses. With a
            # partial match, assigning a specific response would be a guess.
            if len(results) != old[sig] or (0 < kept < old[sig] and len(set(results)) > 1):
                counts[sig[0], "kept", None] += kept
                counts[sig[0], "removed", None] += old[sig] - kept
            else:
                for i, result in enumerate(results):
                    counts[sig[0], "kept" if i < kept else "removed", result] += 1
    return [
        {"ability": ab, "change": change, "recorded_result": code, "orders": n}
        for (ab, change, code), n in sorted(counts.items(), key=lambda kv: (
            kv[0][0], kv[0][1], str(kv[0][2])
        ))
        if n
    ]


def compare(inputs, baseline, candidate, setup_deaths="neither", recorded=False, *, area=None):
    rows = []
    for game, a, b in zip(inputs["games"], baseline, candidate, strict=True):
        changes = [
            {"tick": tick, "baseline": left, "candidate": right}
            for tick, left, right in zip(game["ticks"], a, b, strict=True)
            if tick >= game["start"] and left != right
        ]
        if changes and recorded:
            first = changes[0]
            first["recorded"] = recorded_window(game, first["tick"])
        rows.append(
            {
                "name": game["name"],
                "include_setup_deaths": setup_deaths,
                "allow_macro": inputs.get("allow_macro", False),
                "start": game["start"],
                "baseline_commands": sum(
                    len(cmds) for t, cmds in zip(game["ticks"], a) if t >= game["start"]
                ),
                "candidate_commands": sum(
                    len(cmds) for t, cmds in zip(game["ticks"], b) if t >= game["start"]
                ),
                "changed": len(changes),
                "first": changes[0] if changes else None,
            }
        )
        if area and "proxy_macro" not in game:
            raise ValueError("area comparisons need a live proxy capture")
        if (recorded or area) and "proxy_macro" in game:
            sent = json.loads((Path(game["path"]) / "sent.json").read_text())
            rows[-1]["request_changes"] = request_changes(game, a, b, sent)
            if area:
                rows[-1]["area_orders"] = list(area_orders(game, a, b, sent, observation, *area))
                rows[-1]["area_replay_sha256"] = attach_tracker(game, rows[-1]["area_orders"])
    return rows


def recall_shape(tags, roster):
    """Describe membership only. A type match doesn't imply Tab isolates a Move."""
    groups = [dict(g["members"]) for g in roster]
    covering = [g for g in groups if tags <= g.keys()]
    if any(tags == g.keys() for g in covering):
        return "whole_group"
    if tags == set().union(*(g.keys() for g in groups if g.keys() <= tags)):
        return "combined_groups"
    if not covering:
        return "no_single_group"
    for group in covering:
        kinds = {group[t] for t in tags}
        if (
            len(kinds) == 1
            and all(group.values())
            and tags == {t for t, kind in group.items() if kind in kinds}
        ):
            return "whole_type"
    return "partial_group"


def actor_access(frame, actor):
    xy = actor["xy"]
    if not xy:
        return "missing"
    cx, cy = frame["command_view"]
    w, h = frame["viewport"]
    if frame["fixated"] and abs(xy[0] - cx) <= w / 2 and abs(xy[1] - cy) <= h / 2:
        return "in_view"
    return "remote_bound" if actor["groups"] else "remote_unbound"


def selection_summary(frames):
    """Count actors per command using the controller's view at issue time."""
    counts = Counter()
    recalls = Counter()
    by_ability = {}
    unresolved = []
    for frame in frames:
        actors = {a["tag"]: a for a in frame["actors"]}
        for cmd in frame["commands"]:
            remote = False
            for tag in cmd["units"]:
                actor = actors[tag]
                access = actor_access(frame, actor)
                counts[access] += 1
                if access == "remote_bound":
                    remote = True
                elif access == "remote_unbound":
                    # Larva selection via a bound Hatchery needs separate review.
                    unresolved.append(
                        dict(tick=frame["tick"], ability=cmd["ability"], **actor)
                    )
            if remote and "roster" in frame:
                shape = recall_shape(set(cmd["units"]), frame["roster"])
                recalls[shape] += 1
                by_ability.setdefault(str(cmd["ability"]), Counter())[shape] += 1
    return {
        "counts": dict(counts),
        "review": unresolved,
        "commands_with_remote_members": dict(recalls),
        "remote_by_ability": by_ability,
        "estimated_events": sum(f["estimated_events"] for f in frames)
        if all("estimated_events" in f for f in frames)
        else None,
    }


def response_history(game, frames, source):
    """Track each requested actor until any outgoing order, observed death or cutoff."""
    pending = {}
    episodes = []
    for frame in frames:
        tick = frame["tick"]
        if tick < game["start"]:
            continue
        requested = [p for p in frame["proposals"] if p["source"] == source]
        if not requested and not pending:
            continue
        raw = observation(game, tick).observation.raw_data
        own = {u.tag: u for u in raw.units if u.owner == game["side"]}
        dead = set(raw.event.dead_units)
        for p in requested:
            for tag in p["units"]:
                if tag in pending:
                    pending[tag]["last_request"] = tick
                    continue
                unit = own.get(tag)
                row = {
                    "tag": tag,
                    "type": unit.unit_type if unit else None,
                    "group": p["group"],
                    "first": tick,
                    "last_request": tick,
                    "requested_ability": p["ability"],
                    "prior_ability": unit.orders[0].ability_id
                    if unit and unit.orders
                    else None,
                    "first_in_view": None,
                    "first_hp_drop": None,
                    "initial_hp": unit.health + unit.shield if unit else None,
                    "status": "pending" if unit else "missing",
                    "wait_loops": 0,
                }
                episodes.append(row)
                if unit:
                    pending[tag] = row

        # The observation precedes commands. A disappearing tag alone could
        # mean a transport pickup. Only a death event closes the wait.
        for tag, row in list(pending.items()):
            row["wait_loops"] = tick - row["first"]
            if tag in dead:
                row["status"] = "died"
                del pending[tag]
                continue
            u = own.get(tag)
            if not u:
                continue
            if row["first_hp_drop"] is None and u.health + u.shield < row["initial_hp"]:
                row["first_hp_drop"] = tick
            actor = {"xy": [u.pos.x, u.pos.y], "groups": []}
            if row["first_in_view"] is None and actor_access(frame, actor) == "in_view":
                row["first_in_view"] = tick

        for cmd in frame["commands"]:
            for tag in cmd["units"]:
                row = pending.pop(tag, None)
                if row is not None:
                    row.update(
                        status="command",
                        ability=cmd["ability"],
                        queued=cmd.get("queued"),
                    )
    return {
        "source": source,
        "counts": dict(Counter(row["status"] for row in episodes)),
        "episodes": episodes,
    }


def gather_waits(frames):
    """Follow each worker through consecutive gather proposals in the trace."""
    pending = {}
    gather_ids = {166, 295, 298, 1183, 3666}
    for f in frames:
        tick = f["tick"]
        sent = {
            (tag, cmd["target"])
            for cmd in f["commands"]
            if cmd["ability"] in gather_ids
            for tag in cmd["units"]
        }
        requests = {}
        for p in f["proposals"]:
            if p["source"] != "macro-sat" or p["ability"] not in gather_ids:
                continue
            for tag in p["units"]:
                # Prefer the admitted target if proposals overlap.
                if tag not in requests or (tag, p["target"]) in sent:
                    requests[tag] = p
        for tag in sorted(pending.keys() - requests.keys()):
            yield dict(pending.pop(tag), status="withdrawn")
        for tag, proposal in requests.items():
            target = proposal["target"]
            if tag not in pending:
                pending[tag] = {
                    "worker": tag,
                    "first": tick,
                    "target": target,
                    "retargets": 0,
                    "empty_view_ticks": [],
                }
            row = pending[tag]
            row["last"] = tick
            row["wait_loops"] = tick - row["first"]
            if target != row["target"]:
                row["retargets"] += 1
                row["target"] = target
            if (tag, target) in sent:
                yield dict(pending.pop(tag), status="sent")
            elif f["fixated"] and f.get("event_budget_before") == 0:
                cx, cy = f["command_view"]
                w, h = f["viewport"]
                if (
                    abs(proposal["x"] - cx) <= w / 2
                    and abs(proposal["y"] - cy) <= h / 2
                ):
                    row["empty_view_ticks"].append(tick)
    for row in pending.values():
        yield dict(row, status="pending")


def site_attention(frames, game, result, *, all_groups=False):
    """Measure access to each objective independently of its squad name."""
    if game["side"] != 1 or game["start"] != result["start_loop"]:
        raise ValueError("site attribution needs player one and matching release")
    drill = result["concurrent"]
    if not drill["valid"] or not drill["fights"]:
        raise ValueError("invalid concurrent drill")
    groups = [set(f["starting_tags"][0]) for f in drill["fights"]]
    if not all(groups) or len(set.union(*groups)) != sum(map(len, groups)):
        raise ValueError("missing or overlapping site membership")
    sites = []
    tracks_bids = bool(frames) and all(f.get("tracks_field_bids") for f in frames)
    for i, fight in enumerate(drill["fights"]):
        x, y = fight["site"]
        end = fight.get("end_loop")
        ticks = []
        visits = []
        waiting = longest = shared = 0
        previous = {}
        field_samples = relabels = longest_unseen = 0
        local = []
        first_proposal = first_command = first_binding = None
        first_sight = first_fire = previous_binding = None
        enemy_tags = set(fight["starting_tags"][1])
        fire_loop = min(
            (
                t
                for t in (fight.get("ours_first_reset"), fight.get("enemy_first_reset"))
                if t is not None
            ),
            default=None,
        )
        first_remote = None
        recalls = Counter()
        for f in frames:
            elapsed = f["tick"] - game["start"]
            if elapsed < 0 or (end is not None and elapsed >= end):
                continue
            ticks.append(elapsed)
            # Sight and weapon cooldowns belong to the incoming observation.
            # The current step can still add hotkeys in response to either.
            if first_sight is None and not enemy_tags.isdisjoint(
                f.get("visible_enemies", ())
            ):
                first_sight = {"loop": elapsed, "prior_binding": previous_binding}
            if elapsed == fire_loop:
                first_fire = {"loop": elapsed, "prior_binding": previous_binding}
            if first_proposal is None:
                for proposal in f.get("proposals", ()):
                    members = groups[i].intersection(proposal["units"])
                    if members:
                        first_proposal = {
                            "loop": elapsed,
                            "source": proposal["source"],
                            "ability": proposal["ability"],
                            "units": sorted(members),
                        }
                        break
            # The ordinary roster omits keys unrelated to issued commands.
            # Complete rosters describe membership after this step's actions.
            if all_groups:
                slots = [
                    {"slot": g["slot"], "units": sorted(members)}
                    for g in f["roster"]
                    if (members := groups[i].intersection(dict(g["members"])))
                ]
                previous_binding = {"loop": elapsed, "slots": slots}
                if slots and first_binding is None:
                    first_binding = previous_binding
            cx, cy = f["command_view"]
            w, h = f["viewport"]
            if tracks_bids:
                current = {}
                changed = False
                for bid in f["bids"]["explicit"]:
                    for tag in groups[i].intersection(bid.get("units", ())):
                        old, gap = previous.get(tag, (bid["region"], 0))
                        changed |= old != bid["region"]
                        visible = (
                            f["fixated"]
                            and abs(bid["x"] - cx) <= w / 2
                            and abs(bid["y"] - cy) <= h / 2
                        )
                        gap = 0 if visible else gap + 1
                        current[tag] = (bid["region"], gap)
                        longest_unseen = max(longest_unseen, gap)
                relabels += changed
                field_samples += bool(current)
                previous = current
            if f["fixated"] and abs(x - cx) <= w / 2 and abs(y - cy) <= h / 2:
                visits.append(elapsed)
                waiting = 0
            else:
                waiting += 1
                longest = max(longest, waiting)
            remote = {
                a["tag"]
                for a in f.get("actors", ())
                if a["tag"] in groups[i] and actor_access(f, a) == "remote_bound"
            }
            for cmd in f["commands"]:
                if groups[i].isdisjoint(cmd["units"]):
                    continue
                if not remote.isdisjoint(cmd["units"]) and "roster" in f:
                    # Price/selection applies to the entire order, even if
                    # only one member belongs to this fight.
                    shape = recall_shape(set(cmd["units"]), f["roster"])
                    recalls[shape] += 1
                    if first_remote is None:
                        first_remote = {
                            "loop": elapsed,
                            "ability": cmd["ability"],
                            "units": sorted(remote.intersection(cmd["units"])),
                            "shape": shape,
                        }
                if first_command is None:
                    first_command = {
                        "loop": elapsed,
                        "ability": cmd["ability"],
                        "units": sorted(groups[i].intersection(cmd["units"])),
                    }
                shared += any(
                    j != i and not tags.isdisjoint(cmd["units"])
                    for j, tags in enumerate(groups)
                )
                if cmd["ability"] == 23 and cmd["target"] in fight["starting_tags"][1]:
                    local.append(elapsed)
        sites.append(
            {
                "site": i + 1,
                "samples": len(ticks),
                "first_sample": ticks[0] if ticks else None,
                "last_sample": ticks[-1] if ticks else None,
                "fixated_samples": len(visits),
                "first_fixation": visits[0] if visits else None,
                "first_enemy_sight": first_sight,
                "first_weapon_reset": first_fire,
                "first_proposal": first_proposal,
                "first_command": first_command,
                "first_remote_bound_command": first_remote,
                "commands_with_remote_members": dict(recalls),
                **({"first_binding": first_binding} if all_groups else {}),
                "longest_gap_samples": longest,
                "field_request_samples": field_samples if tracks_bids else None,
                "field_relabels": relabels if tracks_bids else None,
                "longest_unseen_field_samples": longest_unseen if tracks_bids else None,
                "shared_commands": shared,
                "direct_attacks_on_local_enemy": len(local),
                "first_direct_attack": local[0] if local else None,
            }
        )
    return sites


def site_weapons(frames, game, result):
    """Observed local cooldown rises by current form of the starting units."""
    return site_activity(frames, game, result)[0]


def move_change(unit, cmd):
    """Compare a point Move with the current order, before SC2 processes it."""
    if not unit.orders:
        return None
    prior = unit.orders[0]
    if prior.ability_id in (23, 3674):
        return "attack"
    if prior.ability_id != 16 or not prior.HasField("target_world_space_pos"):
        return None
    old = prior.target_world_space_pos
    x, y = unit.pos.x, unit.pos.y
    if (old.x - x) * (cmd["x"] - x) + (old.y - y) * (cmd["y"] - y) < 0:
        return "reverse"
    return None


def start_pathing(game):
    if not game.get("path"):
        return None
    path = Path(game["path"]) / "info.pb"
    if not path.is_file():
        return None
    from s2clientprotocol import sc2api_pb2 as sc

    return sc.Response.FromString(path.read_bytes()).game_info.start_raw.pathing_grid


def blocked_cell(grid, x, y):
    """Check the clicked tile on the initial map, independent of unit pathfinding."""
    if grid is None or grid.bits_per_pixel not in (1, 8):
        return None
    if not (0 <= x < grid.size.x and 0 <= y < grid.size.y):
        return None
    index = math.floor(y) * grid.size.x + math.floor(x)
    if grid.bits_per_pixel == 1:
        return not (grid.data[index // 8] & (128 >> (index % 8)))
    return grid.data[index] == 0


def site_activity(frames, game, result):
    """Use the same local observation window for firing and order changes."""
    fights = result["concurrent"]["fights"]
    sites = [{} for _ in fights]
    moves = [[] for _ in fights]
    grid = start_pathing(game)
    owner = {
        tag: i for i, fight in enumerate(fights) for tag in fight["starting_tags"][0]
    }
    previous = {}
    previous_local = {}
    for frame in frames:
        tick = frame["tick"]
        elapsed = tick - game["start"]
        if elapsed < 0:
            continue
        current = {}
        present = {}
        local = [Counter() for _ in fights]
        rising = Counter()
        for unit in observation(game, tick).observation.raw_data.units:
            if unit.alliance != 1 or unit.tag not in owner:
                continue
            i = owner[unit.tag]
            fight = fights[i]
            end = fight.get("end_loop")
            if end is not None and elapsed >= end:
                continue
            kind = str(unit.unit_type)
            key = (unit.tag, kind)
            current[key] = unit.weapon_cooldown
            # Match the arena's 12-tile local weapon window.
            if math.dist((unit.pos.x, unit.pos.y), fight["site"]) > 12:
                continue
            present[unit.tag] = unit
            local[i][kind] += 1
            row = sites[i].setdefault(
                kind,
                {
                    "samples": 0,
                    "rises": 0,
                    "first": None,
                    "last": None,
                    "first_damage": None,
                },
            )
            row["samples"] += 1
            prior = previous_local.get(unit.tag)
            if prior is not None and prior.unit_type == unit.unit_type:
                drop = (prior.health + prior.shield) - (unit.health + unit.shield)
                if drop > 0:
                    if row["first_damage"] is None:
                        row["first_damage"] = {"loop": elapsed, "actors": []}
                    event = row["first_damage"]
                    if event["loop"] == elapsed:
                        event["actors"].append(
                            {
                                "tag": unit.tag,
                                "drop": drop,
                                "prior_order": prior.orders[0].ability_id
                                if prior.orders
                                else None,
                                "order": unit.orders[0].ability_id
                                if unit.orders
                                else None,
                                "prior_cooldown": prior.weapon_cooldown,
                            }
                        )
            if key in previous and current[key] > previous[key]:
                rising[i, kind] += 1
        for (i, kind), count in rising.items():
            row = sites[i][kind]
            row["rises"] += count
            row["last"] = elapsed
            if row["first"] is None:
                row["first"] = {"loop": elapsed, "present": dict(local[i])}
        for cmd in frame.get("commands", ()):
            if (
                cmd["queued"]
                or cmd["target"]
                or cmd["ability"] != 16
                or cmd["x"] is None
                or cmd["y"] is None
            ):
                continue
            changes = {}
            blocked = blocked_cell(grid, cmd["x"], cmd["y"])
            for tag in sorted(set(cmd["units"]).intersection(present)):
                reason = move_change(present[tag], cmd)
                if reason:
                    changes.setdefault(owner[tag], {}).setdefault(reason, []).append(
                        tag
                    )
                if blocked and not present[tag].is_flying:
                    changes.setdefault(owner[tag], {}).setdefault(
                        "blocked_ground", []
                    ).append(tag)
            for i, affected in changes.items():
                moves[i].append(
                    {"loop": elapsed, "to": [cmd["x"], cmd["y"]], **affected}
                )
        previous = current
        previous_local = present
    return sites, moves


def shared_moves(frames, result, *, regroup=False):
    """Find moves across active sites, or between active and finished sites."""
    groups = [
        (set(f["starting_tags"][0]), f.get("end_loop"))
        for f in result["concurrent"]["fights"]
    ]
    for frame in frames:
        elapsed = frame["tick"] - result["start_loop"]
        if elapsed < 0:
            continue
        for cmd in frame["commands"]:
            if cmd["ability"] != 16 or cmd.get("queued") or cmd["target"]:
                continue
            sites, finished = [], []
            for i, (group, end) in enumerate(groups, 1):
                if group.isdisjoint(cmd["units"]):
                    continue
                if end is None or elapsed < end:
                    sites.append(i)
                else:
                    finished.append(i)
            if regroup and sites and finished:
                yield {
                    "tick": frame["tick"],
                    "sites": sites,
                    "finished_sites": finished,
                    "command": cmd,
                }
            elif not regroup and len(sites) > 1:
                yield {"tick": frame["tick"], "sites": sites, "command": cmd}


def command_signature(cmd):
    return (
        cmd["ability"],
        tuple(sorted(cmd["units"])),
        cmd["target"],
        # Unit-target requests omit the bot's cached target position.
        None if cmd["target"] else struct.pack("<ff", cmd["x"] or 0, cmd["y"] or 0),
        cmd["queued"],
    )


def site_order_changes(frames, actual, start, fight):
    """Compare the part of each order that reaches this site's starting units."""
    tags = set(fight["starting_tags"][0])
    end = fight.get("end_loop")

    def local(commands):
        return [
            dict(cmd, units=sorted(tags.intersection(cmd["units"])))
            for cmd in commands
            if not tags.isdisjoint(cmd["units"])
        ]

    compared = missing = changed = 0
    first = None
    for frame in frames:
        tick = frame["tick"]
        elapsed = tick - start
        if elapsed < 0 or (end is not None and elapsed >= end):
            continue
        if tick not in actual:
            missing += 1
            continue
        compared += 1
        before = local(actual[tick])
        after = local(frame["commands"])
        if Counter(map(command_signature, before)) != Counter(
            map(command_signature, after)
        ):
            changed += 1
            if first is None:
                first = {"loop": elapsed, "recorded": before, "reconstructed": after}
    return {
        "compared": compared,
        "missing": missing,
        "changed": changed,
        "first": first,
    }


def compare_recorded(game, frames):
    """Compare the reconstructed output with the proxy or subsequent observation."""
    sent = None
    if "proxy_macro" in game:
        sent = json.loads((Path(game["path"]) / "sent.json").read_text())

    matched = reconstructed = recorded = 0
    missing = []
    differences = []
    actual = []
    for frame in frames:
        tick = frame["tick"]
        if tick < game["start"]:
            continue
        if sent is None:
            window = recorded_window(game, tick)
            if window is None:
                missing.append(tick)
                continue
            commands = window["commands"]
        else:
            commands = sent.get(str(tick), [])
        actual.append({"tick": tick, "commands": commands})
        a = Counter(map(command_signature, frame["commands"]))
        b = Counter(map(command_signature, commands))
        matched += sum((a & b).values())
        reconstructed += len(frame["commands"])
        recorded += len(commands)
        if a != b:
            differences.append(tick)
    return {
        "source": "proxy_requests" if sent is not None else "observed_actions",
        "matched": matched,
        "reconstructed": reconstructed,
        "recorded": recorded,
        "missing_ticks": missing,
        "different_ticks": differences,
        "frames": actual,
    }


def reload_turns(game, frames, recorded):
    """Find accepted Move, targeted Attack, Move sequences inside one reload.

    An attack during cooldown can intentionally close distance. Review the
    route and target before attributing a mistake. An observed order alone
    can also be automatic target acquisition, with no new request.
    """
    if recorded["source"] != "proxy_requests":
        raise ValueError("reload turns require recorded proxy requests")
    trace = {f["tick"]: f for f in frames}
    history = {}
    # A different controller can emit the same command later by coincidence.
    diverged = min(recorded["different_ticks"], default=math.inf)
    for frame in recorded["frames"]:
        tick = frame["tick"]
        units = None
        for cmd in frame["commands"]:
            if cmd.get("result") != 1 or cmd["queued"]:
                continue
            if units is None:
                raw = observation(game, tick).observation.raw_data
                units = {u.tag: u for u in raw.units if u.owner == game["side"]}
            for tag in cmd["units"]:
                u = units.get(tag)
                move = cmd["ability"] == 16 and not cmd["target"]
                attack = cmd["ability"] in (23, 3674) and cmd["target"]
                if not u or not (move or attack) or u.weapon_cooldown <= 0:
                    history.pop(tag, None)
                    continue
                order = u.orders[0] if u.orders else None
                row = {
                    "tick": tick, "ability": cmd["ability"], "target": cmd["target"],
                    "point": [cmd["x"], cmd["y"]] if move else None,
                    "xy": [u.pos.x, u.pos.y], "hp_shields": u.health + u.shield,
                    "cooldown": u.weapon_cooldown,
                    "active_order": order.ability_id if order else None,
                    "active_target": order.target_unit_tag if order else None,
                    "matching_proposals": [
                        [p["source"], p["group"]] for p in trace[tick]["proposals"]
                        if p["ability"] == cmd["ability"] and tag in p["units"]
                        and p["target"] == cmd["target"]
                        and (attack or struct.pack("<ff", p["x"] or 0, p["y"] or 0)
                             == struct.pack("<ff", cmd["x"], cmd["y"]))
                    ] if tick < diverged else None,
                }
                recent = history.get(tag, [])
                history[tag] = [*recent[-1:], row]
                if not move or len(recent) < 2:
                    continue
                a, b = recent
                if (a["ability"] == 16 and b["target"]
                        and a["tick"] < b["tick"] < tick < a["tick"] + a["cooldown"]
                        and a["cooldown"] > b["cooldown"] > row["cooldown"]
                        and b["active_order"] == 16
                        and row["active_order"] in (23, 3674)
                        and row["active_target"] == b["target"]):
                    yield {"tag": tag, "type": u.unit_type, "orders": [a, b, row]}


def pursuit_windows(game, frames):
    """Flag sustained pursuit in the observations, independent of new proposals."""
    from s2clientprotocol import sc2api_pb2 as sc

    data = sc.Response.FromString(Path(game["data"]).read_bytes()).data
    if not data.units:
        raise ValueError("missing unit data for pursuit analysis")
    guns = {u.unit_id: u.weapons for u in data.units if u.weapons}

    def gap(unit, enemy):
        layer = 2 if enemy.is_flying else 1  # Air or Ground, Any is 3
        reach = max((w.range for w in guns.get(unit.unit_type, ())
                     if w.type in (layer, 3)), default=0)
        if reach <= 0:
            return None
        return (math.hypot(unit.pos.x - enemy.pos.x, unit.pos.y - enemy.pos.y)
                - unit.radius - enemy.radius - reach)

    active = {}
    for f in frames:
        tick = f["tick"]
        units = observation(game, tick).observation.raw_data.units
        enemies = {e.tag: e for e in units if e.alliance == 4 and e.display_type == 1
                   and e.cloak not in (1, 4) and not e.is_hallucination}
        current = {}
        for u in units:
            if (u.alliance != 1 or u.owner != game["side"] or u.is_hallucination
                    or u.weapon_cooldown > 0 or not u.orders
                    or u.orders[0].ability_id not in (23, 3674)):
                continue
            target = enemies.get(u.orders[0].target_unit_tag)
            if target is None:
                continue
            distance = gap(u, target)
            if distance is None or distance <= 0:
                continue
            options = [(g, e.tag) for e in enemies.values() if e.unit_type in guns
                       and (g := gap(u, e)) is not None and g <= 0]
            if not options:
                continue
            key = (u.tag, target.tag)
            row = active.pop(key, None)
            if row is None:
                near, tag = min(options)
                row = dict(start=tick, unit=u.tag, unit_type=u.unit_type,
                           target=target.tag, target_type=target.unit_type,
                           initial_gap=distance, first_alternative=tag,
                           alternative_type=enemies[tag].unit_type,
                           initial_margin=-near, samples=0)
            row["last"] = tick
            row["samples"] += 1
            current[key] = row
        yield from (r for r in active.values() if r["samples"] > 1)
        active = current
    yield from (r for r in active.values() if r["samples"] > 1)


def attack_history(game, frames):
    """Compare reconstructed decisions with original observations at that tick."""
    attacks, moves = {}, {}
    for f in frames:
        tick = f["tick"]
        actors = None
        for p in f["proposals"]:
            target = p["target"]
            if p["source"] != "tactical-viewport" or p["ability"] != 23 or not target:
                continue
            if actors is None:
                obs = observation(game, tick).observation
                actors = {
                    u.tag: u for u in obs.raw_data.units if u.owner == game["side"]
                }
            tags = tuple(sorted(p["units"]))
            units = [actors[t] for t in tags if t in actors]
            prior = attacks.get((tags, target))
            delivered = [
                cmd
                for cmd in f["commands"]
                if cmd["ability"] == 23 and cmd["target"] == target
            ]
            sent = {tag for cmd in delivered for tag in cmd["units"]}
            yield {
                "tick": tick,
                "target": target,
                "units": tags,
                "sent": len(sent.intersection(tags)),
                "shooters": [
                    {
                        "tag": unit.tag,
                        "type": unit.unit_type,
                        "order": unit.orders[0].ability_id if unit.orders else None,
                        "engaged_target": unit.engaged_target_tag or None,
                        "cooldown": unit.weapon_cooldown,
                        "command_sizes": [
                            len(cmd["units"])
                            for cmd in delivered
                            if not cmd["queued"] and unit.tag in cmd["units"]
                        ],
                    }
                    for unit in units
                ],
                "jump": f["moved"] and not f["fixated"],
                "prior_attack": prior,
                "moved_since_attack": None
                if prior is None
                else sum(moves.get(t, prior) > prior for t in tags),
                "observed": len(units),
                "observed_same_attack": sum(
                    1
                    for u in units
                    if u.orders
                    and u.orders[0].ability_id in (23, 3674)
                    and u.orders[0].target_unit_tag == target
                ),
                "observed_moving": sum(
                    1 for u in units if u.orders and u.orders[0].ability_id == 16
                ),
                "observed_reloading": sum(u.weapon_cooldown > 0 for u in units),
            }
        for cmd in f["commands"]:
            if cmd["queued"]:
                continue
            if cmd["ability"] == 23 and cmd["target"]:
                attacks[tuple(sorted(cmd["units"])), cmd["target"]] = tick
            elif cmd["ability"] in (16, 19, 3666) and not cmd["target"]:
                for tag in cmd["units"]:
                    moves[tag] = tick


def attack_summary(frames):
    """Count squad proposals once, even if the controller split the command."""
    total = matched = 0
    jumps = Counter()
    for frame in frames:
        for proposal in frame["proposals"]:
            if (
                proposal["source"] != "tactical-viewport"
                or proposal["ability"] != 23
                or not proposal["target"]
            ):
                continue
            total += 1
            if any(
                cmd["ability"] == proposal["ability"]
                and cmd["target"] == proposal["target"]
                and not set(cmd["units"]).isdisjoint(proposal["units"])
                for cmd in frame["commands"]
            ):
                matched += 1
            elif frame["moved"] and not frame["fixated"]:
                jumps[frame["focus"]] += 1
    return {
        "direct_attacks": total,
        "sent_for_any_unit": matched,
        "unsent_during_jump_by_focus": dict(jumps),
    }


def main():
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest="action", required=True)
    prepare = sub.add_parser(
        "stage", help="prepare a duel or ladder replay for observe_workers.py"
    )
    prepare.add_argument("replay", type=Path)
    prepare.add_argument(
        "--start", type=int, required=True, help="duel release loop or zero for ladder"
    )
    prepare.add_argument("--side", type=int, choices=(1, 2), default=1)
    prepare.add_argument("--ladder-bot", help="use ladder coordinates and runtime from --start 0")
    prepare.add_argument("--opponent", help="opponent ID used for opening selection")
    prepare.add_argument("--cheese-profile", help="requested opening from the match manifest")
    waits = sub.add_parser("arrivals", help="measure initial waits in recorded observations")
    waits.add_argument("--unit-type", type=int, required=True, help="raw SC2 unit type ID")
    check = sub.add_parser("compare", help="reconstruct orders from saved observations")
    check.add_argument("baseline", type=Path)
    check.add_argument("candidate", type=Path)
    check.add_argument(
        "--recorded",
        action="store_true",
        help="show proxy requests or subsequent replay commands for the first difference",
    )
    check.add_argument(
        "--area", nargs=3, metavar=("ABILITY", "RADIUS", "LOOPS"),
        help="follow unit overlap with point commands in a live proxy capture",
    )
    trace = sub.add_parser(
        "attention", help="trace competing camera requests and orders"
    )
    trace.add_argument("snapshot", type=Path)
    trace.add_argument(
        "--all-groups",
        action="store_true",
        help="include every bound group even on frames without commands",
    )
    trace.add_argument(
        "--recorded",
        action="store_true",
        help="compare reconstructed orders with proxy requests or observed actions",
    )
    trace.add_argument(
        "--preserve-wings",
        action="store_true",
        help="keep saved subgroups when their parent squad refreshes its hotkey",
    )
    trace.add_argument(
        "--separate-retreats",
        action="store_true",
        help="test preserving favorable contacts during a shared withdrawal",
    )
    trace.add_argument(
        "--response-source",
        help="follow each proposed actor to its next command, e.g. urgent-retreat",
    )
    trace.add_argument(
        "--attack-history",
        action="store_true",
        help="include observed orders and reconstructed attack interruptions",
    )
    trace.add_argument(
        "--field-scheduling",
        choices=("region", "units", "handoff"),
        help="override the snapshot's camera scheduling policy for comparison",
    )
    trace.add_argument(
        "--sites",
        type=Path,
        help="arena result JSON for the captured concurrent drills",
    )
    trace.add_argument("--since", required=True, type=int, help="first loop to report")
    trace.add_argument(
        "--feedback-dir", type=Path,
        help="create a fresh directory for SC2 orders and observations after --since",
    )
    trace.add_argument("--include-setup-deaths", action="store_true")
    check.add_argument(
        "--include-setup-deaths",
        choices=("neither", "baseline", "both"),
        default="neither",
        help="reproduce old arena debug losses for these bots",
    )
    for parser in (check, trace):
        parser.add_argument(
            "--macro",
            action="store_true",
            help="enable build orders for economy drills",
        )
        parser.add_argument(
            "--data", type=Path, help="matching SC2 ResponseData for older captures"
        )
    for parser in (prepare, check, trace, waits):
        parser.add_argument("capture", type=Path)
        parser.add_argument(
            "--race", choices=("Zerg", "Terran", "Protoss"), required=True
        )
        parser.add_argument("--step", type=int, default=4)
        parser.add_argument("--until", type=int, required=True)
    args = p.parse_args()
    if args.action == "stage":
        stage(
            args.capture,
            args.replay,
            args.race,
            args.side,
            args.start,
            args.step,
            args.until,
            ladder_bot=args.ladder_bot,
            opponent=args.opponent,
            cheese_profile=args.cheese_profile,
        )
        return
    inputs = plan(args.capture, getattr(args, "data", None), args.race, args.step, args.until)
    if args.action == "arrivals":
        print(json.dumps([
            {"name": g["name"], "unit_type": args.unit_type,
             "arrivals": arrivals(g, args.unit_type)} for g in inputs["games"]
        ], indent=2))
        return
    inputs["allow_macro"] = args.macro
    for game in inputs["games"]:
        if "ladder" in game and not args.macro:
            p.error("ladder replays require --macro")
        if "proxy_macro" in game and game["proxy_macro"] != args.macro:
            p.error("use the same --macro setting as the live duel")
    mode = args.include_setup_deaths
    if any("proxy_macro" in g or "ladder" in g for g in inputs["games"]) and mode not in (
        False,
        "neither",
    ):
        p.error("setup death overrides apply only to standalone duels")
    if args.action == "attention":
        if args.since not in inputs["games"][0]["ticks"]:
            trace.error("--since must be a captured step through --until")
        inputs.update(attention_since=args.since, include_setup_deaths=mode)
        if args.field_scheduling:
            inputs["field_scheduling"] = args.field_scheduling
        inputs["separate_retreats"] = args.separate_retreats
        inputs["all_groups"] = args.all_groups
        inputs["preserve_wings"] = args.preserve_wings
        if args.feedback_dir is not None:
            if len(inputs["games"]) != 1 or args.since >= args.until:
                trace.error("feedback needs one game and at least one step after --since")
            if args.recorded or args.sites:
                trace.error("feedback cannot use recorded outcomes")
            game = inputs["games"][0]
            if args.since < game["start"]:
                trace.error("start feedback at or after the drill release")
            directory = args.feedback_dir.resolve()
            try:
                directory.mkdir()
            except FileExistsError:
                trace.error("feedback needs a new directory to avoid stale observations")
            game["feedback_dir"] = str(directory)
            game["feedback_after"] = args.since
        if args.sites:
            results = {
                r["fight_replay_sha256"]: r
                for r in json.loads(args.sites.read_text())["scenarios"]
            }
        rows = run(args.snapshot, inputs)
        for game, row in zip(inputs["games"], rows, strict=True):
            expected = [t for t in game["ticks"] if t >= args.since]
            if [f["tick"] for f in row["frames"]] != expected:
                raise ValueError(f"incomplete attention trace for {game['name']}")
            if "feedback_dir" in game:
                row["feedback_after"] = args.since
            row["summary"] = attack_summary(row["frames"])
            row["selection"] = selection_summary(row["frames"])
            row["gather_waits"] = list(gather_waits(row["frames"]))
            if args.recorded:
                row["recorded"] = compare_recorded(game, row["frames"])
            if args.response_source:
                row["responses"] = response_history(game, row["frames"], args.response_source)
            if args.attack_history:
                row["pursuit_windows"] = list(pursuit_windows(game, row["frames"]))
                row["attack_history"] = list(attack_history(game, row["frames"]))
                if args.recorded and row["recorded"]["source"] == "proxy_requests":
                    row["reload_turns"] = list(reload_turns(game, row["frames"], row["recorded"]))
            row["separate_retreats"] = args.separate_retreats
            row["preserve_wings"] = args.preserve_wings
            if args.sites:
                key = Path(game["path"]).name
                result = results.get(key.removesuffix("-1"))
                if not result or key != result["fight_replay_sha256"] + "-1":
                    raise ValueError(f"no matching player one replay for {key}")
                row["sites"] = site_attention(
                    row["frames"], game, result, all_groups=args.all_groups
                )
                if args.recorded:
                    actual = {
                        f["tick"]: f["commands"] for f in row["recorded"]["frames"]
                    }
                    samples = (
                        {"tick": f["tick"], "commands": actual.get(f["tick"], ())}
                        for f in row["frames"]
                    )
                    weapons, moves = site_activity(samples, game, result)
                    for site, observed, changes, fight in zip(
                        row["sites"],
                        weapons,
                        moves,
                        result["concurrent"]["fights"],
                        strict=True,
                    ):
                        site["observed_weapons"] = observed
                        site["recorded_move_changes"] = changes
                        site["order_comparison"] = site_order_changes(
                            row["frames"], actual, game["start"], fight
                        )
                for stream in [row, row["recorded"]] if args.recorded else [row]:
                    stream["shared_moves"] = list(
                        shared_moves(stream["frames"], result)
                    )
                    stream["regroup_moves"] = list(
                        shared_moves(stream["frames"], result, regroup=True)
                    )
        print(json.dumps(rows, indent=2))
        return
    area = None
    if args.area:
        try:
            area = (int(args.area[0]), float(args.area[1]), int(args.area[2]))
        except ValueError:
            check.error("expected an ability ID, radius in tiles and loop count")
        if not all(math.isfinite(n) and n > 0 for n in area):
            check.error("area arguments must be positive and finite")
        if any("proxy_macro" not in g for g in inputs["games"]):
            check.error("area comparisons need a live proxy capture")
    with ThreadPoolExecutor(max_workers=2) as pool:
        left, right = pool.map(
            run,
            (args.baseline, args.candidate),
            (
                dict(inputs, include_setup_deaths=mode != "neither"),
                dict(inputs, include_setup_deaths=mode == "both"),
            ),
        )
    print(json.dumps(compare(inputs, left, right, mode, args.recorded, area=area), indent=2))


if __name__ == "__main__":
    main()
