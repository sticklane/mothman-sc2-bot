import copy
import unittest

from return_drill import generate


def unit(tag, kind, x, y, *, enemy=False):
    return [tag, enemy, kind, x, y, 35.0, 0.0, None]


def frame(tick, units, commands=()):
    return {
        "tick": tick,
        "units": units,
        "commands": list(commands),
        "digest": "state",
        "neutral_tags": "tags",
    }


class ReturnDrillTests(unittest.TestCase):
    def setUp(self):
        self.move = {"source": 2, "ability": 16, "code": 1, "tags": [42]}
        self.source = frame(
            100,
            [
                unit(40, 105, 85, 94),
                unit(42, 105, 86, 95),
                unit(41, 105, 98, 95),
                unit(44, 104, 84, 95),
                unit(43, 84, 87, 95, enemy=True),
                unit(45, 59, 72, 94, enemy=True),
            ],
        )
        decision = frame(108, [unit(42, 105, 89, 95), unit(45, 59, 94, 94, enemy=True)])
        self.control = {
            "map": "Map",
            "map_sha256": "map-hash",
            "race": "Zerg",
            "opponent": "Protoss",
            "seed": 817,
            "caps": [540, 260, 900],
            "difficulty": 7,
            "gas": True,
            "expand": True,
            "replay_sha256": "control",
            "study": {
                "frames": [frame(4, [unit(1, 86, 10, 12)]), self.source, decision]
            },
        }
        self.candidate = copy.deepcopy(self.control)
        self.candidate["replay_sha256"] = "candidate"
        self.candidate["study"]["frames"][-1]["commands"].append(self.move)
        self.opposite = dict(
            self.control,
            seed=789,
            replay_sha256="opposite",
            study={"frames": [frame(4, [unit(1, 86, 94, 94)])]},
        )

    def make_spec(self, **options):
        return generate(
            self.control, self.candidate, self.opposite, decision_tick=108, **options
        )

    def test_seeds_actor_then_local_allies_without_spawning_cpu_units(self):
        spec = self.make_spec(source_tick=100)
        self.assertEqual(spec["anchor"], [94, 94])
        self.assertEqual(spec["seed"], 817)
        self.assertEqual(spec["study_from"], 96)
        self.assertEqual(spec["limit"], 484)
        self.assertEqual(
            spec["waves"],
            [
                {"tick": 100, "kind": 105, "count": 1, "ally": True, "dx": -8, "dy": 1},
                {"tick": 100, "kind": 105, "count": 1, "ally": True, "dx": -9, "dy": 0},
            ],
        )
        self.assertEqual(spec["trace"]["actor"], 42)
        self.assertEqual(spec["trace"]["anchor_replay_sha256"], "opposite")
        self.assertFalse(spec["trace"]["anchor_visible_at_source"])
        self.assertEqual([u[0] for u in spec["trace"]["visible_near_actor"]], [43])

    def test_rejects_earlier_changes_or_queued_waypoints(self):
        self.candidate["study"]["frames"][1]["commands"].append(self.move)
        with self.assertRaisesRegex(ValueError, "before the requested decision"):
            self.make_spec()
        self.candidate["study"]["frames"][1]["commands"].clear()
        self.move["queue"] = True
        with self.assertRaisesRegex(ValueError, "no new accepted"):
            self.make_spec()

    def test_source_and_spawn_loops_can_differ(self):
        spec = self.make_spec(spawn_tick=500)
        self.assertEqual(spec["trace"]["source_tick"], 108)
        self.assertTrue(spec["trace"]["anchor_visible_at_source"])
        self.assertEqual(
            spec["waves"],
            [{"tick": 500, "kind": 105, "count": 1, "ally": True, "dx": -5, "dy": 1}],
        )

    def test_rejects_nonmatching_state_and_preexisting_or_rejected_moves(self):
        candidate = self.candidate["study"]["frames"][-1]
        candidate["digest"] = "different"
        with self.assertRaisesRegex(ValueError, "decision observations differ"):
            self.make_spec()
        candidate["digest"] = "state"
        candidate["commands"] = [dict(self.move, code=2)]
        with self.assertRaisesRegex(ValueError, "no new accepted"):
            self.make_spec()
        candidate["commands"] = [self.move]
        self.control["study"]["frames"][-1]["commands"] = [self.move]
        with self.assertRaisesRegex(ValueError, "no new accepted"):
            self.make_spec()

    def test_rejects_wrong_anchor_and_missing_earlier_actor(self):
        self.opposite["map_sha256"] = "changed"
        with self.assertRaisesRegex(ValueError, "same map hash"):
            self.make_spec()
        self.opposite["map_sha256"] = "map-hash"
        self.source["units"] = [u for u in self.source["units"] if u[0] != 42]
        with self.assertRaisesRegex(ValueError, "first mover is absent"):
            self.make_spec(source_tick=100)
