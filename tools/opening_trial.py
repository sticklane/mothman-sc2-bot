"""One action substitution for isolated, seeded games against the arena dummy."""

import hashlib
import json
import math


def centre(units):
    return tuple(
        sum(getattr(u.pos, axis) for u in units) / len(units) for axis in ("x", "y")
    )


class OpeningTrial:
    """Keep the bot's timing, selection, queue and subsequent policy intact."""

    def __init__(self, arm, loop, step):
        self.arm = arm
        self.loop = loop
        self.step = step
        self.row = {"arm": arm, "skipped": "no opening order"}
        self.attempted = False
        self.index = None
        self.units = {}
        self.state = {}
        self.superseded = set()

    @staticmethod
    def key(u):
        # New SC2 processes assign new tags. Match by exact initial state, then
        # keep the resulting identity through movement, damage and death.
        return (
            u.unit_type,
            u.pos.x,
            u.pos.y,
            u.pos.z,
            u.facing,
            u.health,
            u.health_max,
            u.shield,
            u.shield_max,
            u.energy,
            u.weapon_cooldown,
            u.is_flying,
            u.is_burrowed,
            tuple(sorted(u.buff_ids)),
        )

    def setup(self, owner, opponent, opponent_loop):
        # Only the matching key uses the other client's observation. The policy
        # below receives exactly the units visible on the bot's own connection.
        self.tags = []
        self.roster = {u.tag for u in owner}
        self.setup_errors = []
        if opponent_loop != self.loop:
            self.setup_errors.append("opponent observation loop mismatch")
            self.row.update(owner_loop=self.loop, opponent_loop=opponent_loop)
        for name, units in (("own", owner), ("enemy", opponent)):
            ordered = sorted(units, key=self.key)
            keys = [self.key(u) for u in ordered]
            if not keys:
                self.setup_errors.append(f"empty {name} roster")
            if len(set(keys)) != len(keys):
                self.setup_errors.append(f"ambiguous {name} unit states")
            if any(u.orders for u in ordered):
                self.setup_errors.append(f"existing {name} orders")
            self.state[name] = keys
            self.tags.extend(u.tag for u in ordered)
        if len(set(self.tags)) != len(self.tags):
            self.setup_errors.append("duplicate starting tags")
        if self.setup_errors:
            self.row["skipped"] = ", ".join(self.setup_errors)

    def _decision_state(self, opponent, opponent_loop):
        """Record both owners in release order. Keep hidden state out of targeting."""
        if opponent_loop != self.tick or opponent is None:
            return None
        others = {u.tag: u for u in opponent}
        if (
            set(others) != set(self.tags) - self.roster
            or self.units.keys() != self.roster
        ):
            return None
        actors = {**self.units, **others}
        result = []
        for tag in self.tags:
            u = actors[tag]
            orders = []
            for order in u.orders:
                canonical = type(order)()
                canonical.CopyFrom(order)
                if order.HasField("target_unit_tag"):
                    if order.target_unit_tag not in actors:
                        return None
                    canonical.target_unit_tag = (
                        self.tags.index(order.target_unit_tag) + 1
                    )
                orders.append(canonical.SerializeToString().hex())
            result.append((self.key(u), orders))
        return result

    def observe(self, obs, combat_ids, opponent=None, opponent_loop=None):
        if not self.attempted:
            self.units = {
                u.tag: u
                for u in obs.raw_data.units
                if u.tag in self.roster and u.alliance == 1
            }
            self.enemies = [
                u
                for u in obs.raw_data.units
                if u.alliance == 4
                and u.display_type == 1
                and u.unit_type in combat_ids
                and not u.is_hallucination
            ]
            self.tick = obs.game_loop
            self.state["visible"] = sorted(self.key(u) for u in self.enemies)
            self.decision = self._decision_state(opponent, opponent_loop)
            return
        if (
            "cohort" not in self.row
            or not 0 < obs.game_loop - self.tick <= self.step * 2
        ):
            return
        seen = set(self.row["observed"])
        translated = set(self.row["translated"])
        queued = set(self.row["queued"])
        advances = []
        for u in obs.raw_data.units:
            if u.alliance != 1 or u.tag not in self.row["cohort"]:
                continue
            old_x, old_y = self.positions[u.tag]
            if u.tag not in self.superseded:
                # SC2 may preserve the formation by translating each unit's
                # destination by its starting offset from the group center.
                x, y = self.row["origin"]
                tx, ty = self.row["target"]
                shifted = tx + old_x - x, ty + old_y - y
                for i, order in enumerate(u.orders):
                    if order.ability_id != self.row["ability"] or not order.HasField(
                        "target_world_space_pos"
                    ):
                        continue
                    point = order.target_world_space_pos
                    xy = point.x, point.y
                    direct = math.dist(xy, self.row["target"]) < 0.1
                    if not direct and math.dist(xy, shifted) >= 0.1:
                        continue
                    if i:
                        queued.add(u.tag)
                    elif direct:
                        seen.add(u.tag)
                    else:
                        translated.add(u.tag)
            advances.append((u.pos.x - old_x) * self.dx + (u.pos.y - old_y) * self.dy)
        self.row["observed"] = sorted(seen)
        self.row["translated"] = sorted(translated - seen)
        self.row["queued"] = sorted(queued - translated - seen)
        if advances:
            self.row.update(
                advance=sum(advances) / len(advances), advance_loop=obs.game_loop
            )

    def substitute(self, actions, terrain):
        self.index = None
        if not self.units:
            return
        commands = [
            (i, a.action_raw.unit_command)
            for i, a in enumerate(actions)
            if a.HasField("action_raw") and a.action_raw.HasField("unit_command")
        ]
        if not commands:
            return
        if self.attempted:
            # A later command may use the same target. Do not credit the
            # experimental order for an acknowledgment of its replacement.
            for _, command in commands:
                self.superseded.update(command.unit_tags)
            return
        self.attempted = True
        if self.setup_errors:
            return
        offset = self.tick - self.loop
        if offset != 0:
            if offset != self.step or self.decision is None:
                self.row.update(skipped="delayed opening order", offset=offset)
                return
            self.state["decision"] = self.decision
        self.state["tick"] = self.tick
        self.state["offset"] = offset
        self.row["skipped"] = "not an isolated opening combat order"
        i, cmd = commands[0]
        tags = sorted(cmd.unit_tags)
        if (
            cmd.ability_id not in (16, 23)
            or cmd.queue_command
            or not tags
            or len(set(tags)) != len(tags)
            or not set(tags) <= self.units.keys()
            or self.units.keys() != self.roster
            or any(set(tags).intersection(other.unit_tags) for _, other in commands[1:])
        ):
            return
        self.row["skipped"] = "no visible combat units"
        if not self.enemies:
            return
        group = [self.units[tag] for tag in tags]
        x, y = centre(group)
        ex, ey = centre(self.enemies)
        distance = math.hypot(ex - x, ey - y)
        self.row["skipped"] = "no single visible front"
        if not distance:
            return
        self.dx, self.dy = (ex - x) / distance, (ey - y) / distance
        # No single retreat direction when enemies surround the centre.
        if any(
            (u.pos.x - x) * self.dx + (u.pos.y - y) * self.dy <= 0 for u in self.enemies
        ):
            return
        # Reflect the observed distance to contact. Both points must be legal
        # in either arm, so the treatment cannot change eligibility.
        retreat = (2 * x - ex, 2 * y - ey)
        if not all(u.is_flying for u in group):
            for sign in (-1, 1):
                for n in range(1, math.ceil(distance) + 1):
                    d = sign * min(distance, n)
                    cell = (math.floor(x + self.dx * d), math.floor(y + self.dy * d))
                    if not terrain.is_pathable(*cell, margin=0):
                        side = "retreat" if sign < 0 else "attack"
                        self.row.update(
                            skipped=f"blocked {side} path", blocked_cell=cell
                        )
                        return
        if not (0 <= retreat[0] < terrain.w and 0 <= retreat[1] < terrain.h):
            self.row["skipped"] = "retreat outside map"
            return
        self.row["skipped"] = "unmatched unit or target in opening commands"
        # Normalize generated tags only for comparison. Never mutate another
        # command or move a unit the bot did not select.
        self.state["orders"] = []
        for _, order in commands:
            if not set(order.unit_tags) <= self.roster:
                return
            canonical = type(order)()
            canonical.CopyFrom(order)
            del canonical.unit_tags[:]
            canonical.unit_tags.extend(
                sorted(self.tags.index(t) + 1 for t in order.unit_tags)
            )
            if order.HasField("target_unit_tag"):
                match = [u for u in self.enemies if u.tag == order.target_unit_tag]
                if len(match) != 1:
                    return
                self.state["orders"].append(self.key(match[0]))
                canonical.ClearField("target_unit_tag")
            self.state["orders"].append(canonical.SerializeToString().hex())
        digest = hashlib.sha256(
            json.dumps(self.state, sort_keys=True, allow_nan=False).encode()
        )
        target = (ex, ey) if self.arm == "attack" else retreat
        self.positions = {u.tag: (u.pos.x, u.pos.y) for u in group}
        self.index = i
        # Only use this secondary digest for a setup diagnostic. Random spawn
        # facing changes turn time and remains part of the strict state hash.
        layout = {
            side: [key[:4] + key[5:] for key in self.state[side]]
            for side in ("own", "enemy")
        }
        self.row = {
            "arm": self.arm,
            "release_layout": hashlib.sha256(
                json.dumps(layout, allow_nan=False).encode()
            ).hexdigest(),
            "decision_loop": self.tick,
            "owner_loop": self.tick,
            "step": self.step,
            "release_facing": [
                key[4] for side in ("own", "enemy") for key in self.state[side]
            ],
            "cohort": tags,
            "offset": self.tick - self.loop,
            "start_sha256": digest.hexdigest(),
            "slots": self.tags,
            "original_ability": cmd.ability_id,
            # The opponent owner's state belongs only in the matching hash.
            "inputs": {
                "own": [self.key(self.units[t]) for t in self.tags if t in self.roster],
                "visible": self.state["visible"],
                "selection": sorted(self.tags.index(t) for t in tags),
            },
            "accepted": False,
            "observed": [],
            "translated": [],
            "queued": [],
            "advance": None,
            "origin": [x, y],
            "front": [ex, ey],
        }
        cmd.ability_id = 23 if self.arm == "attack" else 16
        cmd.ClearField("target_unit_tag")
        point = cmd.target_world_space_pos
        point.x, point.y = target
        self.row.update(ability=cmd.ability_id, target=[point.x, point.y])

    def receipt(self, results):
        if self.index is not None:
            self.row["accepted"] = (
                self.index < len(results) and results[self.index] == 1
            )
            self.index = None
