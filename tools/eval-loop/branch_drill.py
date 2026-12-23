"""Compare two frozen controllers in a seeded SC2 raid.

Play through the baseline uninterrupted. Restart the seeded game for
the candidate and both repeats. Check that the same commands reproduce
the observed states, including the common history before divergence.
This measures a short tactical response, not ladder strength.
"""

import argparse
import asyncio
import hashlib
import itertools
import json
import math
import struct
import subprocess
import tempfile
from contextlib import ExitStack, asynccontextmanager, contextmanager
from pathlib import Path
from typing import NamedTuple

MAP = "AcropolisAIE.SC2Map"
IMAGE = "docker.io/aiarena/arenaclient-combined:v0.8.0"
STEP = 4
HORIZON = 400
MOVE_WINDOW = 28
RELEASE = 144
PROBE, DRONE, LING = 84, 104, 105
SCV, MARINE, ADEPT = 45, 48, 311
SHADE = 801
REAPER = 49
SHIELD_BATTERY = 1910
CAST_SHADE = 2544
CANCEL_SHADE = 2594
CANCEL_AT = 112  # Fixture timing in loops from release, before the transfer.


class Defense(NamedTuple):
    race: str
    worker: int
    hall: int
    miners: int
    attacker: int
    count: int
    withdraw_hp: int = 0
    shade: bool = False
    guards_first: bool = False


DEFAULT = Defense("Protoss", PROBE, 59, 12, LING, 22)


def defense(args):
    if args.probes is not None:
        return Defense("Zerg", DRONE, 86, 16, PROBE, args.probes)
    if args.adepts is not None:
        return Defense(
            "Terran",
            SCV,
            18,
            16,
            ADEPT,
            args.adepts,
            args.withdraw_hp,
            args.shade,
            args.guards_first,
        )
    if args.reapers is not None:
        return DEFAULT._replace(miners=18, attacker=REAPER, count=args.reapers)
    return DEFAULT._replace(count=args.lings)


def validate_mining(miners, hall, patch_tags):
    """Require a local harvest or a mineral delivery at the instant of release."""
    returning_count = 0
    for miner in miners:
        if math.hypot(miner.pos.x - hall.pos.x, miner.pos.y - hall.pos.y) > 12:
            raise RuntimeError("worker away from mineral line at release")
        if not miner.orders:
            raise RuntimeError("idle worker at release")
        order = miner.orders[0]
        gathering = (
            order.ability_id in (295, 298, 1183, 3666)
            and order.target_unit_tag in patch_tags
        )
        returning = (
            order.ability_id in (296, 299, 1184, 3667)
            and order.target_unit_tag in (0, hall.tag)
            and any(buff in (271, 272) for buff in miner.buff_ids)
        )
        if not (gathering or returning):
            raise RuntimeError("worker is not mining locally at release")
        returning_count += int(returning)
    return {"workers": len(miners), "gathering": len(miners) - returning_count, "returning": returning_count}


def visible(obs, owner, kind):
    return [
        u
        for u in obs.raw_data.units
        if u.owner == owner and u.unit_type == kind and u.display_type == 1
    ]


def death_events(obs):
    event = getattr(obs.raw_data, "event", None)
    return tuple(sorted(event.dead_units)) if event is not None else ()


def state(obs):
    """The caller checks the clock. Ignore enumeration order. Keep exact values."""
    units = sorted(
        (
            u.tag,
            u.owner,
            u.unit_type,
            u.pos.x,
            u.pos.y,
            u.facing,
            u.health,
            u.shield,
            u.energy,
            u.weapon_cooldown,
            u.engaged_target_tag,
            tuple(u.buff_ids),
            tuple(order.SerializeToString() for order in u.orders),
            u.is_powered if u.unit_type == SHIELD_BATTERY else None,
        )
        for u in obs.raw_data.units
        if u.owner in (1, 2) and u.display_type == 1
    )
    return obs.player_common.minerals, units, death_events(obs)


def summary(obs, case=DEFAULT):
    miners = visible(obs, 1, case.worker)
    pack = visible(obs, 2, case.attacker)
    result = {
        "workers": len(miners),
        "health_and_shields": sum(u.health + u.shield for u in miners),
        "attacking": sum(
            bool(u.orders) and u.orders[0].ability_id == 23 for u in miners
        ),
        {ADEPT: "visible_adepts", REAPER: "visible_reapers", LING: "visible_lings", PROBE: "visible_probes"}[case.attacker]: len(pack),
        "minerals": obs.player_common.minerals,
    }

    if case.worker == DRONE:
        result["visible_probe_hp_shields"] = sum(u.health + u.shield for u in pack)
    if case.worker == SCV:
        guns = visible(obs, 1, MARINE)
        result.update(
            marines=len(guns),
            marine_hp=sum(u.health for u in guns),
            visible_adept_hp_shields=sum(u.health + u.shield for u in pack),
        )
    if case.attacker == REAPER:
        guards = visible(obs, 1, ADEPT)
        result.update(
            adepts=len(guards),
            adept_hp_shields=sum(u.health + u.shield for u in guards),
            visible_reaper_hp=sum(u.health for u in pack),
        )
    return result


def details(obs, case):
    if case.worker == DRONE:
        return {"drones": units(obs, 1, DRONE), "raiders": units(obs, 2, PROBE)}
    if case.attacker == REAPER:
        return {
            "probes": units(obs, 1, PROBE),
            "guards": units(obs, 1, ADEPT),
            "raiders": units(obs, 2, REAPER),
            "batteries": units(obs, 1, SHIELD_BATTERY),
            "dead_units": list(death_events(obs)),
        }
    if case.worker == PROBE:
        return {"probes": units(obs, 1, PROBE)}
    return {
        "scvs": units(obs, 1, SCV),
        "guards": units(obs, 1, MARINE),
        "raiders": units(obs, 2, ADEPT),
        **({"shades": units(obs, 2, SHADE)} if case.shade else {}),
    }


def units(obs, owner, kind):
    return {
        u.tag: {
            "xy": [u.pos.x, u.pos.y],
            "health": u.health,
            "shield": u.shield,
            "cooldown": u.weapon_cooldown,
            "engaged": u.engaged_target_tag,
            **({"energy": u.energy, "powered": u.is_powered}
               if kind == SHIELD_BATTERY else {}),
            "order": u.orders[0].ability_id if u.orders else None,
            "target": u.orders[0].target_unit_tag if u.orders else None,
        }
        for u in visible(obs, owner, kind)
    }


def raid_order(obs, case=DEFAULT, retreat=None):
    """Send wounded attackers back and focus the rest on the nearest priority target."""
    pack = visible(obs, 2, case.attacker)
    guards = visible(obs, 1, MARINE) if case.guards_first else []
    targets = guards or visible(obs, 1, case.worker)
    if case.attacker == REAPER:
        targets.extend(visible(obs, 1, ADEPT))
    orders = []
    if case.withdraw_hp:
        # The healthier attackers keep pressuring the line. Use current
        # HP so the decision is reproducible on replay.
        leaving = sorted(u.tag for u in pack if u.health + u.shield <= case.withdraw_hp)
        if leaving:
            x, y = retreat
            orders.append({"ability": 16, "units": leaving, "x": x, "y": y})
            pack = [u for u in pack if u.health + u.shield > case.withdraw_hp]
    if not targets or not pack:
        return orders
    if case.attacker in (PROBE, REAPER):
        # Each attacker chooses a nearby target. Stable ties matter on restart.
        groups = {}
        for attacker in sorted(pack, key=lambda u: u.tag):
            target = min(targets, key=lambda u: (
                math.hypot(u.pos.x - attacker.pos.x, u.pos.y - attacker.pos.y),
                u.health + u.shield, u.tag,
            ))
            groups.setdefault(target.tag, []).append(attacker.tag)
        return [{"ability": 23, "units": tags, "target": tag} for tag, tags in groups.items()]
    x = sum(u.pos.x for u in pack) / len(pack)
    y = sum(u.pos.y for u in pack) / len(pack)
    target = min(
        targets,
        key=lambda u: (
            math.hypot(u.pos.x - x, u.pos.y - y),
            u.health + u.shield,
            u.tag,
        ),
    )
    return orders + [
        {"ability": 23, "units": sorted(u.tag for u in pack), "target": target.tag}
    ]


def raid_step(obs, case, retreat, base, age):
    if not case.shade or age > CANCEL_AT:
        return raid_order(obs, case, retreat)
    if age == CANCEL_AT:
        tags = sorted(u.tag for u in visible(obs, 2, ADEPT))
        return [{"ability": CANCEL_SHADE, "units": tags}] if tags else []
    shades = sorted(u.tag for u in visible(obs, 2, SHADE))
    orders = raid_order(obs, case, retreat)
    if shades:
        orders.append({"ability": 16, "units": shades, "x": base[0], "y": base[1]})
    return orders


def command_target(cmd):
    if cmd.get("target"):
        return cmd["target"]
    if cmd.get("point") or cmd.get("x") or cmd.get("y"):
        return cmd["x"], cmd["y"]
    return None


def command_key(cmd):
    target = command_target(cmd)
    if isinstance(target, tuple):
        target = struct.pack("<ff", *target)
    return cmd["ability"], tuple(cmd["units"]), bool(cmd.get("queued")), target


def command_results(game):
    return {
        "rejected": game.rejected,
        "raid_orders": game.raid_orders,
        "raid_fallback": game.fallback,
    }


async def replay_prefix(game, prefix):
    response = await game.restart()
    for i, (expected, orders, actions) in enumerate(prefix):
        tick = RELEASE + i * STEP
        obs = response.observation.observation
        if obs.game_loop != tick or state(obs) != expected:
            raise RuntimeError(f"common prefix state mismatch at {tick}")
        response = await game.advance(orders, STEP)
        if command_results(game) != actions:
            raise RuntimeError(f"common prefix order mismatch at {tick}")
    return response


async def compare(
    game,
    controllers,
    response,
    case=DEFAULT,
    *,
    omissions=False,
    from_release=False,
    horizon=None,
    runtime=None,
):
    """Continue matching controllers from the same observations and runtime history."""
    if horizon is None:
        horizon = HORIZON
    controls = ("before", "after")
    prefix = []
    rejected = []
    for tick in range(RELEASE, RELEASE + 720, STEP):
        initial = controllers(response, tick, controls)
        if response.observation.observation.game_loop != tick:
            raise RuntimeError("drill clock drifted in common prefix")
        if from_release or game.order_keys(initial["before"]) != game.order_keys(initial["after"]):
            break
        if not visible(response.observation.observation, 1, case.worker):
            return {"status": "unchanged", "rejected": rejected}
        previous = state(response.observation.observation)
        response = await game.advance(initial["before"], STEP)
        prefix.append((previous, initial["before"], command_results(game)))
        if game.rejected:
            rejected.append([tick, game.rejected])
    else:
        return {"status": "unchanged", "rejected": rejected}

    obs = response.observation.observation
    result = {
        "tick": tick,
        "start": summary(obs, case),
        "orders": initial,
        "rejected": rejected,
        "trace": {},
    }
    checkpoint = state(obs)
    # QuickLoad can swallow the order issued on its first tick. Compare
    # every restart with the uninterrupted run, including its first move.
    histories = {}
    for side in controls:
        frames = []
        actions = []
        trace = result["trace"][side] = []
        for repeat in (False, True):
            if repeat or side != "before":
                response = await replay_prefix(game, prefix)
            for elapsed in range(0, horizon + STEP, STEP):
                obs = response.observation.observation
                if obs.game_loop != tick + elapsed:
                    raise RuntimeError("drill clock drifted during raid")
                current = state(obs)
                if elapsed == 0 and current != checkpoint:
                    return dict(
                        result, status="restore_mismatch", side=side, repeat=repeat
                    )
                index = elapsed // STEP
                if repeat:
                    if current != frames[index]:
                        return dict(
                            result, status="repeat_mismatch", side=side, elapsed=elapsed
                        )
                else:
                    frames.append(current)
                if elapsed == horizon:
                    break
                if not repeat:
                    out = (
                        initial
                        if not elapsed
                        else controllers(response, tick + elapsed, (side,))
                    )
                    actions.append(out[side])
                if runtime and side == "after" and not repeat:
                    response = await game.advance(actions[index], STEP, runtime=runtime)
                else:
                    response = await game.advance(actions[index], STEP)
                if repeat:
                    if any(
                        trace[index][k] != v for k, v in command_results(game).items()
                    ):
                        return dict(
                            result, status="order_mismatch", side=side, elapsed=elapsed
                        )
                else:
                    trace.append(
                        dict(
                            summary(obs, case),
                            raid_fallback=game.fallback,
                            raid_orders=game.raid_orders,
                            **details(obs, case),
                            elapsed=elapsed,
                            orders=actions[index],
                            rejected=game.rejected,
                        )
                    )
        histories[side] = frames
        result[side] = dict(summary(obs, case), **details(obs, case))
        if case.attacker == REAPER:
            raiders = set(trace[0]["raiders"])
            deaths = {}
            for row in [*trace, result[side]]:
                for tag in raiders.intersection(row["dead_units"]):
                    deaths.setdefault(tag, row.get("elapsed", horizon))
            result[side]["reaper_deaths"] = deaths
    result["first_order_change"] = None
    for a, b in zip(result["trace"]["before"], result["trace"]["after"], strict=True):
        if game.order_keys(a["orders"]) != game.order_keys(b["orders"]):
            result["first_order_change"] = a["elapsed"]
            break
        if (
            dict(a, orders=None, rejected=None) != dict(b, orders=None, rejected=None)
            or game.rejection_keys(a["rejected"]) != game.rejection_keys(b["rejected"])
        ):
            return dict(result, status="prefix_mismatch", elapsed=a["elapsed"])
    change = first_change(histories["before"], histories["after"])
    first = result["first_order_change"]
    if change and (first is None or change["elapsed"] <= first):
        return dict(result, status="prefix_mismatch", elapsed=change["elapsed"])
    result["first_observed_change"] = change
    if omissions:
        result["move_window"] = MOVE_WINDOW
        result["omissions"] = {
            side: await omit_moves(
                game, case, result["trace"][side], histories[side], result[side], prefix
            )
            for side in controls
        }
    return dict(result, status="verified")


def movement_outcome(rows, tags):
    """An observed cooldown increase is evidence of firing, not of a hit."""
    end = rows[-1]
    return {
        "cooldown_rises": [
            [i * STEP, tag]
            for i, (a, b) in enumerate(itertools.pairwise(rows), 1)
            for tag in tags
            if tag in a["guards"]
            and tag in b["guards"]
            and b["guards"][tag]["cooldown"] > a["guards"][tag]["cooldown"]
        ],
        "marine_hp": end["marine_hp"],
        "workers": end["workers"],
        "worker_hp": end["health_and_shields"],
        "visible_raider_hp_shields": {
            t: u["health"] + u["shield"] for t, u in end["raiders"].items()
        },
    }


async def replay_omission(game, case, trace, frames, start, cut, stop, prefix):
    """Keep later friendly commands fixed. Let the scripted attackers react."""
    response = await replay_prefix(game, prefix)
    branch, states = [], []
    for i in range(stop + 1):
        obs = response.observation.observation
        current = state(obs)
        if obs.game_loop != RELEASE + STEP * (len(prefix) + i) or (
            i <= start and current != frames[i]
        ):
            raise RuntimeError(f"omission prefix or clock mismatch at {i * STEP}")
        if i >= start:
            states.append(current)
            branch.append(dict(summary(obs, case), **details(obs, case)))
        if i == stop:
            break
        row = trace[i]
        orders = row["orders"]
        if i == start:
            orders = orders[:cut] + orders[cut + 1 :]
        response = await game.advance(orders, STEP)
        actions = command_results(game)
        if i >= start:
            branch[-1].update(actions)
        elif any(row[key] != value for key, value in actions.items()):
            raise RuntimeError(f"omission prefix orders differ at {i * STEP}")
    return states, branch


def first_rejection(rows):
    for i, row in enumerate(rows[:-1]):
        if row["rejected"]:
            return {"offset": i * STEP, "orders": row["rejected"]}
    return None


async def omit_moves(game, case, trace, frames, final, prefix=()):
    """Replay each guard-only Move separately, twice, over a fixed window."""
    trials = []
    for start, row in enumerate(trace):
        for cut, cmd in enumerate(row["orders"]):
            tags = cmd["units"]
            if (
                cmd["ability"] != 16
                or not tags
                or not all(t in row["guards"] for t in tags)
            ):
                continue
            trial = {"elapsed": row["elapsed"], "index": cut, "units": tags}
            trials.append(trial)
            stop = start + MOVE_WINDOW // STEP
            if stop > len(trace):
                trial["status"] = "truncated"
                continue
            original = trace[start:stop] + [trace[stop] if stop < len(trace) else final]
            if rejection := first_rejection(original):
                trial.update(status="rejected_original", rejection=rejection)
                continue
            args = game, case, trace, frames, start, cut, stop, prefix
            first = await replay_omission(*args)
            if first != await replay_omission(*args):
                raise RuntimeError(
                    f"omission repeat mismatch for {start * STEP}, order {cut}"
                )
            _, branch = first
            if rejection := first_rejection(branch):
                trial.update(status="rejected_omission", rejection=rejection)
                continue
            trial.update(
                status="verified",
                original=movement_outcome(original, tags),
                omitted=movement_outcome(branch, tags),
                branch=branch,
            )
    return trials


def first_change(before, after):
    """First different sampled state, relative to the first different order."""
    for index, (left, right) in enumerate(zip(before, after, strict=True)):
        if left == right:
            continue
        units_a = {u[0]: u for u in left[1]}
        units_b = {u[0]: u for u in right[1]}
        deaths = set(left[2] if len(left) > 2 else ()) ^ set(right[2] if len(right) > 2 else ())
        return {
            "elapsed": index * STEP,
            "minerals_changed": left[0] != right[0],
            "changed_tags": sorted(
                tag
                for tag in units_a.keys() | units_b.keys() | deaths
                if tag in deaths or units_a.get(tag) != units_b.get(tag)
            ),
        }
    return None


@contextmanager
def controller(build, root, case, *, ladder=None):
    proc = subprocess.Popen(
        [
            "racket",
            "-U",
            "-X",
            "/usr/share/racket/collects",
            "-G",
            "/etc/racket-portable",
            "-S",
            build,
            "/study/drill-orders.rkt",
        ],
        cwd=build,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
    )
    try:
        game = {
            "side": 1,
            "start": RELEASE,
            "path": str(root),
            "data": str(root / "data.pb"),
            "interactive": True,
            "proxy_macro": False,
        }
        if ladder:
            del game["proxy_macro"]
            game["ladder"] = ladder
        print(
            json.dumps({"race": case.race, "games": [game]}),
            file=proc.stdin,
            flush=True,
        )
        yield proc
    finally:
        try:
            proc.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            raise
        if proc.returncode:
            raise RuntimeError(f"controller exited with {proc.returncode} in {build}")


def assign_guards(original, tags, replacement):
    """One owner for guard orders, including mixed worker/guard selections."""
    assigned = set(tags)
    seen = set()
    for cmd in replacement:
        if not cmd["units"]:
            raise ValueError("empty guard selection")
        for tag in cmd["units"]:
            if tag not in assigned or tag in seen:
                raise ValueError("invalid or repeated guard")
            seen.add(tag)
    remaining = []
    for cmd in original:
        others = [tag for tag in cmd["units"] if tag not in assigned]
        if others:
            remaining.append(dict(cmd, units=others))
    return remaining + replacement


def guard_assignment(obs, orders, keep_spells):
    casting = {tag for cmd in orders if keep_spells and cmd["ability"] in (CAST_SHADE, CANCEL_SHADE)
               for tag in cmd["units"]}
    return sorted(u.tag for u in visible(obs, 1, ADEPT) if u.tag not in casting)


def drive(root, clients, guards=None, *, keep_spells=False, runtime=None):
    def step(response, tick, sides):
        if response.observation.observation.game_loop != tick:
            raise RuntimeError("controller clock mismatch")
        (root / f"{tick}.pb").write_bytes(response.SerializeToString())
        for side in sides:
            print(tick, file=clients[side].stdin, flush=True)
        commands = {side: json.loads(clients[side].stdout.readline()) for side in sides}
        if (guards or runtime) and "after" in commands and tick >= RELEASE:
            tags = guard_assignment(response.observation.observation, commands["after"], keep_spells)
            if runtime:
                others = assign_guards(commands["after"], tags, [])
                commands["after"] = runtime.plan(tick, tags, others)
                return commands
            print(json.dumps({"tick": tick, "tags": tags}), file=guards.stdin, flush=True)
            replacement = json.loads(guards.stdout.readline())
            for cmd in replacement:
                if cmd["ability"] == 16 and not cmd.get("target"):
                    cmd["point"] = True
            commands["after"] = assign_guards(commands["after"], tags, replacement)
        return commands

    return step


class Game:
    def __init__(self, ws, case):
        self.case = case
        self.separate_raid = False
        self.raid_age = 0
        from s2clientprotocol import sc2api_pb2

        self.ws = ws
        self.api = sc2api_pb2

    async def call(self, **kw):
        await self.ws.send_bytes(self.api.Request(**kw).SerializeToString())
        response = self.api.Response.FromString(await self.ws.receive_bytes(timeout=20))
        if response.error or not response.HasField(next(iter(kw))):
            raise RuntimeError(str(response.error) or f"missing response to {list(kw)}")
        return response

    async def observe(self, count=0):
        if count:
            await self.call(step=self.api.RequestStep(count=count))
        self.response = await self.call(observation=self.api.RequestObservation())
        return self.response

    async def restart(self):
        await self.call(restart_game=self.api.RequestRestartGame())
        self.raid_age = 0
        if await self.populate() != self.spawn:
            raise RuntimeError("restart changed spawn")
        await self.release()
        return self.response

    @staticmethod
    def order_keys(commands):
        return [command_key(cmd) for cmd in commands]

    @staticmethod
    def rejection_keys(rejected):
        return [(command_key(row), row["result"], row["target_type"]) for row in rejected]

    async def submit(self, commands, runtime=None):
        from s2clientprotocol import raw_pb2

        if runtime:
            if runtime.pending != bool(commands):
                raise RuntimeError("pending Rust request does not match the action count")
            if runtime.pending:
                await self.ws.send_bytes(runtime.request_bytes)
                response = self.api.Response.FromString(await self.ws.receive_bytes(timeout=20))
                runtime.acknowledge(response)
                return list(response.action.result)
        if not commands:
            return []
        request = self.api.RequestAction()
        for cmd in commands:
            order = raw_pb2.ActionRawUnitCommand(
                ability_id=cmd["ability"],
                unit_tags=cmd["units"],
                queue_command=cmd.get("queued", False),
            )
            target = command_target(cmd)
            if isinstance(target, tuple):
                order.target_world_space_pos.x, order.target_world_space_pos.y = target
            elif target is not None:
                order.target_unit_tag = target
            request.actions.add().action_raw.unit_command.CopyFrom(order)
        return list((await self.call(action=request)).action.result)

    async def send(self, commands, bot_count=None, *, runtime=None):
        self.rejected = []
        self.fallback = False
        if self.separate_raid and bot_count is not None:
            # Keep scripted raiders out of the player's request and reply.
            # Both branches and all restarts use the same split at the same loop.
            codes = await self.submit(commands[:bot_count], runtime)
            codes.extend(await self.submit(commands[bot_count:]))
        else:
            if runtime:
                raise RuntimeError("Rust dispatch needs a separate scripted opponent")
            codes = await self.submit(commands)
        for i, (code, cmd) in enumerate(zip(codes, commands, strict=True)):
            if code == 1:
                continue
            if (
                bot_count is not None
                and i >= bot_count
                and code == 162
                and cmd.get("target")
            ):
                # MustTargetDetectedUnits. A worker can leave the pack's
                # vision. Attack the original base instead of tracking it.
                fallback = self.api.RequestAction()
                order = fallback.actions.add().action_raw.unit_command
                order.ability_id = 23
                order.unit_tags.extend(cmd["units"])
                order.target_world_space_pos.x, order.target_world_space_pos.y = (
                    self.base
                )
                if list((await self.call(action=fallback)).action.result) != [1]:
                    raise RuntimeError("raid fallback rejected")
                self.fallback = True
                continue
            if bot_count is None or i >= bot_count:
                tick = self.response.observation.observation.game_loop
                raise RuntimeError(
                    f"fixture order rejected at loop {tick} with code {code}: {cmd}"
                )
            target = next(
                (
                    u.unit_type
                    for u in self.response.observation.observation.raw_data.units
                    if u.tag == cmd.get("target")
                ),
                None,
            )
            self.rejected.append(dict(cmd, result=code, target_type=target))

    async def advance(self, orders, count, *, runtime=None):
        self.raid_orders = raid_step(
            self.response.observation.observation,
            self.case,
            self.retreat,
            self.base,
            self.raid_age,
        )
        await self.send(orders + self.raid_orders, len(orders), runtime=runtime)
        response = await self.observe(count)
        self.raid_age += count
        if (
            self.case.shade
            and self.raid_age == STEP
            and not visible(response.observation.observation, 2, SHADE)
        ):
            raise RuntimeError("no shade observed after cast")
        return response

    async def setup(self, args, root):
        from s2clientprotocol import common_pb2 as c

        s = self.api
        create = s.RequestCreateGame(
            local_map=s.LocalMap(map_path=MAP), random_seed=args.seed
        )
        case = self.case
        race = getattr(c, case.race)
        other = {LING: c.Zerg, REAPER: c.Terran}.get(case.attacker, c.Protoss)
        create.player_setup.add(type=s.Participant, race=race)
        create.player_setup.add(type=s.Computer, race=other, difficulty=s.VeryEasy)
        result = (await self.call(create_game=create)).create_game
        if result.HasField("error"):
            raise RuntimeError(result.error_details)
        join = s.RequestJoinGame(
            race=race, options=s.InterfaceOptions(raw=True, score=True)
        )
        if (await self.call(join_game=join)).join_game.player_id != 1:
            raise RuntimeError("expected player one")
        for name, request in (
            ("info", {"game_info": s.RequestGameInfo()}),
            (
                "data",
                {
                    "data": s.RequestData(
                        unit_type_id=True,
                        ability_id=True,
                        upgrade_id=True,
                        buff_id=True,
                        effect_id=True,
                    )
                },
            ),
        ):
            (root / f"{name}.pb").write_bytes(
                (await self.call(**request)).SerializeToString()
            )
        self.flank = args.flank
        self.split = args.split
        self.guard_start = args.guard_start
        self.no_battery = args.no_battery
        self.spawn = await self.populate()
        return self.spawn

    async def populate(self):
        from s2clientprotocol import common_pb2 as c
        from s2clientprotocol import debug_pb2 as d

        s = self.api
        case = self.case
        (hall,) = visible(
            (await self.observe(STEP)).observation.observation, 1, case.hall
        )
        x, y = hall.pos.x, hall.pos.y
        self.base = x, y
        direction = 1 if x < 80 else -1

        def spawn(kind, n, dx, dy, owner=1):
            pos = c.Point2D(x=x + dx * direction, y=y + dy * direction)
            return d.DebugCommand(
                create_unit=d.DebugCreateUnit(
                    unit_type=kind, owner=owner, pos=pos, quantity=n
                )
            )

        await self.call(
            debug=s.RequestDebug(debug=[d.DebugCommand(game_state=d.control_enemy)])
        )
        if case.worker == DRONE:
            defenses = [spawn(DRONE, 4, -3, 0)]
        elif case.worker == SCV:
            formations = {
                "front": [(2, 4, 0)],
                "split": [(1, 1, -3), (1, 1, 3)],
                "side": [(2, 0, 4)],
                "behind": [(2, -4, 0)],
            }
            defenses = [spawn(MARINE, *pos) for pos in formations[self.guard_start]]
            defenses.append(spawn(SCV, 4, -3, 0))
        elif case.attacker == REAPER:
            defenses = [spawn(PROBE, case.miners - 12, -3, 0), spawn(60, 1, 3.5, 3.5),
                        spawn(ADEPT, 2, 2.2, -2.0)]
            if not self.no_battery:
                defenses.append(spawn(SHIELD_BATTERY, 1, -1.5, 3.5))
        else:
            defenses = [spawn(60, 1, 2, -3), spawn(62, 1, 4, -2), spawn(72, 1, 4, 2)]
            if not self.no_battery:
                defenses.append(spawn(SHIELD_BATTERY, 1, 2, 0))
            defenses.extend([spawn(311, 1, 4, 0), spawn(74, 2, 3, 1)])
        await self.call(debug=s.RequestDebug(debug=defenses))
        obs = (await self.observe(STEP)).observation.observation
        patches = sorted(
            (
                u
                for u in obs.raw_data.units
                if u.alliance == 3
                and u.mineral_contents > 0
                and math.hypot(u.pos.x - x, u.pos.y - y) < 11
            ),
            key=lambda u: u.tag,
        )
        geysers = [
            u for u in obs.raw_data.units
            if u.alliance == 3 and u.vespene_contents > 0
            and math.hypot(u.pos.x - x, u.pos.y - y) < 11
        ]
        if len(patches) != 8 or len(geysers) != 2:
            raise RuntimeError("expected eight mineral patches and two geysers")
        self.patch_tags = {u.tag for u in patches}
        self.geysers = len(geysers)
        miners = sorted(visible(obs, 1, case.worker), key=lambda u: u.tag)
        if len(miners) != case.miners:
            raise RuntimeError("missing workers or minerals")
        # Pair the first sixteen miners, then send extras to separate patches.
        slots = [p.tag for p in patches for _ in range(2)] + [p.tag for p in patches]
        await self.send([
            {"ability": 3666, "units": [u.tag], "target": slots[i]}
            for i, u in enumerate(miners)
        ])
        # Move to the same playable approach used to spawn this wave.
        dx, dy = (10 if case.attacker == ADEPT else 7), 0
        if case.attacker == REAPER:
            # Relative to the Acropolis Nexus in the two-Adept defense captures.
            dx, dy = (2.8, -10.5) if self.flank else (8.2, -7.3)
        self.retreat = (x + direction * dx, y + direction * dy)
        wave = [spawn(case.attacker, case.count - int(self.split), dx, dy, 2)]
        if self.split:
            # One raider has already crossed the line. The others engage the guards.
            wave.append(spawn(REAPER, 1, -5, 2, 2))
        self.wave = s.RequestDebug(debug=wave)
        return [x, y]

    async def release(self, step=None, clients=None):
        case = self.case
        if step is not None:
            self.setup_states = []
        for tick in range(2 * STEP, RELEASE, STEP):
            obs = self.response.observation.observation
            if obs.game_loop != tick:
                raise RuntimeError("setup clock mismatch")
            if step is not None:
                self.setup_states.append(state(obs))
                step(self.response, tick, clients)
            elif state(obs) != self.setup_states[tick // STEP - 2]:
                raise RuntimeError(f"setup state mismatch at {tick}")
            if tick == RELEASE - STEP:
                await self.call(debug=self.wave)
            await self.observe(STEP)
        obs = self.response.observation.observation
        if case.worker == DRONE:
            expected = {DRONE: case.miners, case.hall: 1}
        elif case.worker == SCV:
            expected = {SCV: 16, MARINE: 2, case.hall: 1}
        elif case.attacker == REAPER:
            expected = {PROBE: case.miners, ADEPT: 2, case.hall: 1, 60: 1,
                        SHIELD_BATTERY: int(not self.no_battery)}
        else:
            expected = {
                PROBE: 12,
                74: 2,
                311: 1,
                59: 1,
                60: 1,
                62: 1,
                72: 1,
                SHIELD_BATTERY: int(not self.no_battery),
            }
        if (
            obs.game_loop != RELEASE
            or len(visible(obs, 2, case.attacker)) != case.count
            or any(len(visible(obs, 1, k)) != v for k, v in expected.items())
        ):
            raise RuntimeError("incomplete starting roster or release clock")
        (hall,) = visible(obs, 1, case.hall)
        self.mining_line = dict(
            loop=obs.game_loop, patches=len(self.patch_tags), geysers=self.geysers,
            **validate_mining(visible(obs, 1, case.worker), hall, self.patch_tags),
        )
        if case.shade:
            tags = sorted(u.tag for u in visible(obs, 2, ADEPT))
            await self.send(
                [
                    {
                        "ability": CAST_SHADE,
                        "units": tags,
                        "x": self.base[0],
                        "y": self.base[1],
                    }
                ]
            )


async def stale_target_check(root, game, runtime, result):
    """Exercise rejection and retry after recording both scored trajectories."""
    deaths = result["after"]["reaper_deaths"]
    obs = game.response.observation.observation
    workers = visible(obs, 1, PROBE)
    if not deaths or not workers:
        return {"status": "unavailable"}
    target = min(deaths)
    worker = min(workers, key=lambda u: u.tag)
    commands = [
        {"ability": 23, "units": [worker.tag], "target": target},
        {"ability": 16, "units": [worker.tag], "x": worker.pos.x, "y": worker.pos.y},
    ]
    codes = []
    for order in commands:
        tick = game.response.observation.observation.game_loop
        (root / f"{tick}.pb").write_bytes(game.response.SerializeToString())
        batch = runtime.plan(tick, [], [order])
        if game.order_keys(batch) != game.order_keys([order]):
            raise RuntimeError("post-drill probe did not reach the wire")
        code, = await game.submit(batch, runtime)
        codes.append(code)
        await game.observe(STEP)
    return {"status": "verified" if codes[0] != 1 and codes[1] == 1 else "inconclusive",
            "target": target, "actor": worker.tag, "results": codes}


@asynccontextmanager
async def connection(args):
    if args.rust_socket:
        from rust_dispatch import native_socket
        async with native_socket(args.rust_guards, 5001) as ws:
            yield ws
        return
    import aiohttp

    async with aiohttp.ClientSession() as session:
        for _ in range(100):
            try:
                ws = await session.ws_connect(
                    "ws://127.0.0.1:5001/sc2api", max_msg_size=128 << 20
                )
                break
            except aiohttp.ClientConnectorError:
                await asyncio.sleep(0.2)
        else:
            raise RuntimeError("SC2 did not start")
        async with ws:
            yield ws


async def run(args, root):
    async with connection(args) as ws:
        case = defense(args)
        game = Game(ws, case)
        start = await game.setup(args, root)
        with ExitStack() as stack:
            clients = {
                name: stack.enter_context(controller("/" + name, root, case))
                for name in ("before", "after")
            }
            guards = runtime = None
            if args.dispatch_caps:
                from rust_dispatch import dispatch
                runtime = stack.enter_context(dispatch(args.rust_guards, root, tuple(args.dispatch_caps)))
                game.separate_raid = True
            elif args.rust_guards:
                guards = stack.enter_context(await asyncio.to_thread(
                    subprocess.Popen,
                    [args.rust_guards, root], stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE, text=True,
                ))
            step = drive(root, clients, guards, keep_spells=args.keep_guard_spells, runtime=runtime)
            await game.release(step, clients)
            result = dict(
                await compare(
                    game,
                    step,
                    game.response,
                    case,
                    omissions=args.omit_moves,
                    from_release=args.from_release,
                    horizon=args.horizon,
                    runtime=runtime,
                ),
                spawn=start,
                mining_line=game.mining_line,
                **({"dispatch": runtime.summary(), "caps": args.dispatch_caps} if runtime else {}),
            )
            if args.check_stale_target and result["status"] == "verified":
                # Use a fresh budget after the final replay. Keep this receipt
                # separate from the measured player and attacker commands.
                with dispatch(args.rust_guards, root, tuple(args.dispatch_caps)) as probe:
                    result["stale_target"] = await stale_target_check(root, game, probe, result)
            if args.rust_socket:
                result["native_exchanges"] = ws.calls
            return result


def launch(args):
    arena = args.arena_dir.resolve()
    before, after = args.before.resolve(), args.after.resolve()
    bindings = [
        (before, "/before"),
        (after, "/after"),
        (before / "ladder/.cache/racket_runtime/bin/racket", "/usr/local/bin/racket"),
        (arena / "cache/racket-etc", "/etc/racket-portable"),
        (arena / "maps" / MAP, "/root/StarCraftII/Maps/" + MAP),
        (Path("/usr/share/racket"), "/usr/share/racket"),
        (Path("/usr/lib/x86_64-linux-gnu/racket"), "/usr/lib/x86_64-linux-gnu/racket"),
        (Path(__file__).resolve(), "/study/branch_drill.py"),
        (
            Path(__file__).resolve().with_name("drill-orders.rkt"),
            "/study/drill-orders.rkt",
        ),
    ]
    rust_guards = args.rust_guards.resolve() if args.rust_guards else None
    if rust_guards:
        bindings.append((rust_guards, "/study/guards"))
    if args.dispatch_caps:
        bindings.append((Path(__file__).with_name("rust_dispatch.py").resolve(), "/study/rust_dispatch.py"))
    for path, _ in bindings:
        if not path.exists():
            raise FileNotFoundError(path)
    cmd = [
        "podman",
        "run",
        "--rm",
        "--network",
        "none",
        *[arg for src, dst in bindings for arg in ("-v", f"{src}:{dst}:ro")],
        IMAGE,
        "python3",
        "/study/branch_drill.py",
        "--inside",
        "--seed",
        str(args.seed),
    ]
    if args.probes is not None:
        cmd.extend(["--probes", str(args.probes)])
    elif args.adepts is not None:
        cmd.extend(
            ["--adepts", str(args.adepts), "--withdraw-hp", str(args.withdraw_hp)]
        )
    elif args.reapers is not None:
        cmd.extend(["--reapers", str(args.reapers)])
    else:
        cmd.extend(["--lings", str(args.lings)])
    if args.rust_guards:
        cmd.extend(["--rust-guards", "/study/guards"])
        if args.keep_guard_spells:
            cmd.append("--keep-guard-spells")
        if args.dispatch_caps:
            cmd.extend(["--dispatch-caps", *map(str, args.dispatch_caps)])
            if args.rust_socket:
                cmd.append("--rust-socket")
            if args.check_stale_target:
                cmd.append("--check-stale-target")
    if args.split:
        cmd.append("--split")
    if args.flank:
        cmd.append("--flank")
    if args.no_battery:
        cmd.append("--no-battery")
    cmd.extend(["--horizon", str(args.horizon)])
    if args.from_release:
        cmd.append("--from-release")
    if args.guard_start:
        cmd.extend(["--guard-start", args.guard_start])
    if args.guards_first:
        cmd.append("--guards-first")
    if args.shade:
        cmd.append("--shade")
    if args.omit_moves:
        cmd.append("--omit-moves")
    rust_sha256 = hashlib.sha256(rust_guards.read_bytes()).hexdigest() if rust_guards else None
    data = subprocess.check_output(
        cmd,
        text=True,
        timeout=(600 if args.omit_moves else 150) * max(1, args.horizon / HORIZON),
    )
    result = dict(json.loads(data), before_build=str(before), after_build=str(after))
    if rust_guards:
        result["rust_guards"] = str(rust_guards)
        result["rust_guards_sha256"] = rust_sha256
        result["keep_guard_spells"] = args.keep_guard_spells
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path, nargs="?")
    parser.add_argument("after", type=Path, nargs="?")
    parser.add_argument(
        "--arena-dir", type=Path, default=Path.home() / "sc2-local-arena"
    )
    parser.add_argument("--inside", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--seed", type=int, required=True)
    parser.add_argument("--rust-socket", action="store_true",
                        help="Use the Rust WebSocket client for both arms and restarts")
    parser.add_argument("--check-stale-target", action="store_true",
                        help="After scoring, try a dead target and then a valid move")
    parser.add_argument("--dispatch-caps", nargs=3, type=float, metavar=("APM", "EPM", "BURST_APM"),
                        help="Use Rust for combined scheduling, SC2 requests and responses")
    parser.add_argument("--keep-guard-spells", action="store_true",
                        help="Keep any Shade casts from the candidate controller")
    parser.add_argument("--rust-guards", type=Path,
                        help="Use a frozen Rust binary for candidate guard micro only")
    group = parser.add_mutually_exclusive_group()
    group.add_argument(
        "--lings", type=int, default=22, help="Protoss vs Zerglings (default 22)"
    )
    group.add_argument("--reapers", type=int, help="18 mining Probes and two Adepts vs Reapers")
    group.add_argument("--probes", type=int, help="16 mining Drones vs this many Probes")
    group.add_argument(
        "--adepts", type=int, help="Terran with two Marines vs this many Adepts"
    )
    parser.add_argument(
        "--withdraw-hp",
        type=int,
        default=0,
        help="Adept health plus shields at which to move back (0 disables)",
    )
    parser.add_argument("--split", action="store_true", help="Start one Reaper at the miners")
    parser.add_argument("--flank", action="store_true", help="Use the flanking Reaper approach")
    parser.add_argument("--no-battery", action="store_true")
    parser.add_argument(
        "--omit-moves",
        action="store_true",
        help="Replay each Marine-only Move omission twice over 28 loops (requires --adepts)",
    )
    parser.add_argument(
        "--shade",
        action="store_true",
        help="Cast toward the mineral line and cancel after 112 loops (requires --adepts)",
    )
    parser.add_argument(
        "--guards-first",
        action="store_true",
        help="Focus Marines while visible, then attack SCVs (requires --adepts)",
    )
    parser.add_argument(
        "--from-release",
        action="store_true",
        help="Start scoring at raid release even when the controllers agree",
    )
    parser.add_argument(
        "--guard-start",
        choices=("front", "split", "side", "behind"),
        help="Starting formation relative to the town hall (requires --adepts)",
    )
    parser.add_argument(
        "--horizon",
        type=int,
        default=HORIZON,
        help="Measured loops after the comparison starts (default 400)",
    )
    args = parser.parse_args()
    if args.rust_socket and not args.dispatch_caps:
        parser.error("--rust-socket requires --dispatch-caps")
    if args.check_stale_target and not args.dispatch_caps:
        parser.error("--check-stale-target requires --dispatch-caps")
    if args.dispatch_caps and (not args.rust_guards or not args.from_release
                               or any(not math.isfinite(c) or c <= 0 for c in args.dispatch_caps)):
        parser.error("--dispatch-caps requires positive rates, --rust-guards and --from-release")
    if args.keep_guard_spells and not args.rust_guards:
        parser.error("--keep-guard-spells requires --rust-guards")
    if args.rust_guards and args.reapers is None:
        parser.error("--rust-guards requires --reapers")
    if args.horizon <= 0 or args.horizon % STEP:
        parser.error("--horizon requires a positive multiple of four loops")
    if args.split and (args.reapers is None or args.reapers < 2):
        parser.error("--split requires at least two Reapers")
    if args.flank and args.reapers is None:
        parser.error("--flank requires --reapers")
    if args.guard_start and args.adepts is None:
        parser.error("--guard-start requires --adepts")
    if args.adepts is not None and not args.guard_start:
        args.guard_start = "front"
    if args.guards_first and args.adepts is None:
        parser.error("--guards-first requires --adepts")
    if args.shade and args.adepts is None:
        parser.error("--shade requires --adepts")
    if args.omit_moves and args.adepts is None:
        parser.error("--omit-moves requires --adepts")
    if not (0 < args.seed < 2**32 and 0 < defense(args).count <= 40):
        parser.error("expected a positive uint32 seed and 1 to 40 attackers")
    if args.no_battery and (args.adepts is not None or args.probes is not None):
        parser.error("--no-battery applies only to Protoss defense")
    if args.withdraw_hp and (args.adepts is None or not 0 < args.withdraw_hp < 140):
        parser.error("--withdraw-hp requires --adepts and a threshold of 1 to 139")
    if args.inside:
        base = Path("/root/StarCraftII")
        with tempfile.TemporaryDirectory() as tmp:
            command = [
                str(base / "Versions/Base75689/SC2_x64"),
                "-listen",
                "127.0.0.1",
                "-port",
                "5001",
                "-dataDir",
                str(base),
                "-displayMode",
                "0",
                "-tempDir",
                tmp,
            ]
            engine = subprocess.Popen(
                command, cwd=base, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
            )
            try:
                result = asyncio.run(run(args, Path(tmp)))
            finally:
                engine.terminate()
                engine.wait(timeout=10)
        result.update(
            seed=args.seed,
            horizon=args.horizon,
            replay="restart",
            from_release=args.from_release,
        )
        if args.probes is not None:
            result.update(probes=args.probes)
        elif args.adepts is not None:
            result.update(
                adepts=args.adepts,
                withdraw_hp=args.withdraw_hp,
                guard_start=args.guard_start,
            )
            if args.guards_first:
                result.update(guards_first=True)
            if args.shade:
                result.update(shade_cancel_at=CANCEL_AT)
        elif args.reapers is not None:
            result.update(reapers=args.reapers, flank=args.flank, split=args.split, battery=not args.no_battery)
        else:
            result.update(lings=args.lings, battery=not args.no_battery)
    elif args.before and args.after:
        result = launch(args)
    else:
        parser.error("two frozen bot paths are required")
    print(json.dumps(result))


if __name__ == "__main__":
    main()
