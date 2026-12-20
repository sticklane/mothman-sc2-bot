import unittest
from collections import Counter

from drill_comparison import contacts
from interactions import Evidence, windows
from pair_events import extract, targeted
from pair_vision import leadup
from spell_drills import probes


class InteractionTests(unittest.TestCase):
    def setUp(self):
        self.data = {
            "units": {
                10: [1, 1, "Reaper", 1, 1, None, []],
                11: [2, 1, "Drone", 2, 1, None, []],
            },
            "positions": [
                [240, 10, 10, 20],
                [240, 11, 22, 20],
                [480, 10, 10, 20],
                [480, 11, 15, 20],
            ],
            "events": [
                [470, "target", 1, 10, 11, 15, 20, None],
                [490, "kill", 1, 10, 11, 15, 20, None],
            ],
        }
        self.game = {
            "build": 1,
            "year": 2025,
            "map": "Map",
            "patch": "patch",
            "names": ["p1", "p2"],
            "bases": {"1": ["T", 0, 0], "2": ["Z", 80, 80]},
            "born": [],
            "buildings": [],
            "kills": [],
            "positions": [
                [480, 1, "Reaper", 10, 20, 10],
                [480, 2, "Drone", 15, 20, 11],
            ],
        }

    def test_history_stops_before_event(self):
        order, near, kill = windows(self.data, 11)
        self.assertEqual(order["before"][1], [[240, 22, 20]])
        self.assertEqual(near["prior"], [470, "target"])
        self.assertEqual(near["range"], [240, 12, 5])
        self.assertEqual(kill["prior"], [480, "near"])
        self.assertFalse(list(contacts("g", self.game, None)))
        sites = list(contacts("g", self.game, None, [near]))
        self.assertEqual([s["origin"] for s in sites], ["near"])
        self.assertIsNone(sites[0]["loss"])

    def test_opponents_behind_a_screen(self):
        # Each of the original units now has another, closer opponent.
        self.data["units"].update(
            {
                12: [2, 1, "Zergling", 1, 1, None, []],
                13: [1, 1, "Marine", 2, 1, None, []],
            }
        )
        self.data["positions"].extend([[480, 12, 11, 20], [480, 13, 14, 20]])
        events = list(windows(self.data, 11))
        self.assertTrue(
            any(e["kind"] == "near" and e["tags"] == [10, 11] for e in events)
        )
        # If both screens have the same types as the pair, the shortlist
        # misses it. The credited event must still recover the exact tags.
        self.data["units"][12][2] = "Drone"
        self.data["units"][13][2] = "Reaper"
        events = list(windows(self.data, 11))
        self.assertFalse(
            any(e["kind"] == "near" and e["tags"] == [10, 11] for e in events)
        )
        self.assertEqual(events[-1]["separation"], [[240, 12], [480, 5]])

    def test_only_synchronized_positions_before_the_order(self):
        self.data["positions"][1][0] = 241
        self.data["events"][0][0] = 480
        order, _, kill = windows(self.data, 11)
        self.assertEqual(order["separation"], [])
        self.assertEqual(kill["separation"], [[480, 5]])

    def test_slot_reuse(self):
        def event(t, kind, **fields):
            return dict(_event=kind, _gameloop=t, **fields)

        def birth(t, recycle):
            return event(
                t,
                "SUnitBornEvent",
                m_unitTagIndex=1,
                m_unitTagRecycle=recycle,
                m_controlPlayerId=1,
                m_unitTypeName=b"Reaper",
                m_x=1,
                m_y=2,
            )

        def position(t):
            return event(
                t, "SUnitPositionsEvent", m_firstUnitIndex=0, m_items=[1, 10, 20]
            )

        data = extract([birth(1, 1), position(240), birth(250, 2), position(480)], [])
        self.assertEqual([row[1] for row in data["positions"]], [262145, 262146])
        data["units"][11] = self.data["units"][11]
        data["positions"] += [(240, 11, 15, 20), (480, 11, 15, 20)]
        first, second = windows(data, 11)
        self.assertNotEqual(first["tags"], second["tags"])
        self.assertIsNone(second["range"])
        self.assertIsNone(second["prior"])

    def test_order_requires_singleton(self):
        def event(kind, **kw):
            return dict(
                _event="NNet.Game." + kind, _userid={"m_userId": 3}, _gameloop=22, **kw
            )

        def select(tags):
            return event(
                "SSelectionDeltaEvent",
                m_controlGroupId=10,
                m_delta={"m_removeMask": {"ZeroIndices": []}, "m_addUnitTags": tags},
            )

        target = {
            "m_snapshotControlPlayerId": 2,
            "m_tag": 11,
            "m_snapshotPoint": {"x": 4096, "y": 8192},
        }
        cmd = event("SCmdEvent", m_data={"TargetUnit": target})
        repeat = event("SCmdUpdateTargetUnitEvent", m_target=target)
        events = [
            cmd,
            select([10, 12]),
            cmd,
            select([10]),
            cmd,
            repeat,
            event("SControlGroupUpdateEvent"),
            cmd,
        ]
        self.assertEqual(
            list(targeted(events, {3: 1})), [(22, "target", 1, 10, 11, 1, 2, None)] * 2
        )

    def test_worker_defense_is_directional(self):
        evidence = Evidence()
        evidence.record(
            "g", self.game, windows(self.data, 11), [], str.lower, Counter(), 11
        )
        row = {
            "our": ["drone"],
            "enemy": ["reaper"],
            "matchup": "ZvT",
            "role": "defend",
            "expected_effects": [],
        }
        result = evidence.lookup(row, {"drone"}, set())
        self.assertEqual(set(result["actions"]), {"worker kill", "worker target"})
        row.update(our=["reaper"], enemy=["drone"], matchup="TvZ")
        self.assertFalse(evidence.lookup(row, {"drone"}, set())["actions"])

    def test_worker_movement_without_attacks_from_either_side(self):
        self.data["events"] = []
        row = {
            "our": ["drone"],
            "enemy": ["reaper"],
            "matchup": "ZvT",
            "role": "defend",
            "expected_effects": [],
        }
        for swap in (False, True):
            if swap:
                for unit in self.data["units"].values():
                    unit[0] = 3 - unit[0]
                for pos in self.game["positions"]:
                    pos[1] = 3 - pos[1]
                bases = self.game["bases"]
                bases["1"], bases["2"] = bases["2"], bases["1"]
            evidence = Evidence()
            evidence.record(
                "g", self.game, windows(self.data, 11), [], str.lower, Counter(), 11
            )
            result = evidence.lookup(row, {"drone"}, set())
            self.assertEqual(result["actions"], {})
            self.assertEqual(result["movement"]["example"]["range"], [240, 12, 5])
            self.assertEqual(
                result["movement"]["example"]["perspective"], 1 if swap else 2
            )
            reverse = dict(row, our=["reaper"], enemy=["drone"], matchup="TvZ")
            self.assertIsNone(evidence.lookup(reverse, {"drone"}, set())["movement"])
            self.assertIsNone(evidence.lookup(row, {"scv"}, set())["movement"])

    def test_neutral_product_uses_exact_caster(self):
        self.game["bases"]["1"][0] = "P"
        self.data["units"][10][2] = self.game["positions"][0][2] = "Sentry"
        self.data["units"][11][2] = self.game["positions"][1][2] = "Zergling"
        self.data["events"] = [[490, "product", 0, 10, 15, 12, 20, "ForceField"]]
        index = {"build": 1, "events": [[490, 0, "ForceField", "ForceField", 12, 20]]}

        def drills():
            return list(
                probes(
                    self.game,
                    "pro1",
                    index,
                    {"sentry": "sentry", "zergling": "zergling"},
                    {},
                    list(windows(self.data, 11)),
                )
            )

        self.assertEqual(drills()[0]["reference"]["product"][1], 1)
        self.data["units"][20] = self.data["units"][10]
        self.data["events"][0][3] = 20
        self.assertEqual(drills(), [])

    def test_player_vision_rejects_blips_and_wrong_victim(self):
        kill = {"tags": [10, 11], "loop": 8, "target": "Drone"}

        def unit(tag, enemy, name, cloak=0, blip=False):
            return [
                (1 << 32) + tag,
                enemy,
                name,
                1,
                2,
                False,
                False,
                True,
                20,
                20,
                cloak,
                blip,
                0,
                None,
                [[23, (1 << 32) + 10]],
            ]

        victim = unit(11, 0, "Drone")
        mine = unit(10, 1, "WidowMineBurrowed")
        frames = {0: [victim, unit(10, 1, "WidowMine", blip=True)], 4: [victim, mine]}
        gap, seen = leadup(kill, frames)
        self.assertEqual(gap, [8, None, None, None, 1, 2, [[23, "attacker", 10, None]]])
        self.assertEqual(
            seen,
            [
                4,
                "WidowMineBurrowed",
                1,
                2,
                1,
                2,
                [[23, "attacker", 10, "WidowMineBurrowed"]],
            ],
        )
        frames[4] = [victim, unit(10, 1, "WidowMineBurrowed", cloak=1)]
        self.assertIsNone(leadup(kill, frames)[1][1])
        victim[14] = [[23, (1 << 32) + 13]]
        frames[4] = [victim, mine, unit(13, 1, "Marine")]
        self.assertEqual(leadup(kill, frames)[1][6], [[23, "other unit", 13, "Marine"]])
        with self.assertRaises(ValueError):
            leadup(dict(kill, tags=[10, 12]), frames)
