import json
import tempfile
import unittest
from copy import deepcopy
from pathlib import Path
from types import SimpleNamespace

from action_catalog import manifest
from action_drill import choose, example, validate
from action_study import collect, group
from recipient_weapons import catalogue, visible
from s2clientprotocol import sc2api_pb2 as sc
from test_recipient_weapons import observation, unit


def trial():
    frame = {
        1: [22, 8, 5, 5, 2],
        2: [40, 0, 8, 5, None],
        3: [20, 0, 8, 6, None],
    }
    arms = {}
    for name, action in (
        ("hold", None),
        ("switch", {"ability": 23, "target": 3}),
        ("step", {"ability": 16, "x": 4, "y": 5}),
    ):
        frames = {t: deepcopy(frame) for t in range(0, 241, 4)}
        commands = [] if not action else [[20, [dict(action, units=[1], queued=False)]]]
        arms[name] = {
            "commands": commands,
            "frames": frames,
            "deaths": {},
            "prefix": "ok",
            "visible_foes": {t: [2, 3] for t in frames},
            "weapon_state": {},
            "start_tick": 8,
            "ours": [1],
            "theirs": [2, 3],
        }
    return arms, (12, 1, 2, 3, (4, 5))


class ActionTest(unittest.TestCase):
    def test_reload_only_visible_reachable_and_no_queue(self):
        obs = observation(48)
        actor = unit(obs, 1, 48, 5, 5, health_max=40, weapon_cooldown=6)
        actor.orders.add(ability_id=23, target_unit_tag=2)
        unit(obs, 2, 48, 8, 5, alliance=4)
        other = unit(obs, 3, 48, 8, 6, alliance=4)
        data = sc.ResponseData()
        data.units.add(unit_id=48, name="Marine", movement_speed=3).weapons.add(
            type=1, range=5
        )
        types, _ = catalogue(data)

        def choice():
            return choose(visible(obs), types, [1])

        self.assertEqual(choice(), (1, 2, 3, (4, 5)))
        other.pos.x = 13
        self.assertIsNone(choice())
        other.pos.x = 8
        other.display_type = 2
        self.assertIsNone(choice())
        other.display_type = 1
        actor.weapon_cooldown = 0
        self.assertIsNone(choice())
        actor.weapon_cooldown = 6
        actor.orders.add(ability_id=16)
        self.assertIsNone(choice())

    def test_guard_against_simultaneous_order_and_observation_changes(self):
        arms, choice = trial()
        validate(arms, choice)
        bad = deepcopy(arms)
        bad["step"]["frames"][8][2][0] -= 1
        with self.assertRaisesRegex(ValueError, "pre-command"):
            validate(bad, choice)
        arms["switch"]["commands"][0][1][0]["units"].append(4)
        with self.assertRaisesRegex(ValueError, "unrelated"):
            validate(arms, choice)

    def test_score_prices_and_no_future_information(self):
        arms, choice = trial()
        before = example(arms, choice, {})
        arms["switch"]["deaths"][2] = 20
        for t, frame in arms["switch"]["frames"].items():
            if t >= 20:
                del frame[2]
        result = example(arms, choice, {2: (100, 25)})
        self.assertEqual(result["features"], before["features"])
        self.assertEqual(result["outcomes"]["switch"]["16"]["gas_killed"], 25)
        self.assertEqual(result["outcomes"]["switch"]["final"]["net"], 40)
        later = example(arms, choice, {2: (100, 25)}, origin=0)
        self.assertEqual(set(later["outcomes"]["hold"]), {"final"})

    def test_no_related_replay_or_duplicate_synthetic_cases(self):
        self.assertEqual(
            group("contact-pro123456abcdef78-40"), group("sc2-pair-123456abcdef-320-2")
        )
        self.assertEqual(group("formationagain"), group("formation"))
        row = {
            "category": "kiting-concave",
            "p1_units": [["marine", 3]],
            "p2_units": [["marine", 4]],
            "our_race": "Terran",
            "enemy_race": "Terran",
        }
        cases = manifest(
            {"duels": [{"scenario": "old"}]},
            {"scenarios": [dict(row, id=k) for k in ["old", "fresh", "duplicate"]]},
            {"marine": SimpleNamespace(unit_id=48, movement_speed=3)},
            1,
        )
        self.assertEqual(list(cases), ["fresh"])
        self.assertEqual(len(cases["fresh"]["units"]), 7)

    def test_reject_mixed_or_duplicate_captures(self):
        item = {
            "example": {
                "scenario": "case",
                "seed": 1,
                "relative": 12,
                "outcomes": dict.fromkeys(["hold", "step", "switch"]),
            },
            "build": 1,
            "before_sha256": "bot",
            "map_sha256": "map",
            "caps": [1, 2, 3],
        }
        with tempfile.TemporaryDirectory() as tmp:
            a, b = Path(tmp) / "a", Path(tmp) / "b"
            a.write_text(json.dumps(item))
            with self.assertRaisesRegex(ValueError, "duplicate"):
                collect([a, a])
            item["build"] = 2
            item["example"]["seed"] = 2
            b.write_text(json.dumps(item))
            with self.assertRaisesRegex(ValueError, "mixed"):
                collect([a, b])
