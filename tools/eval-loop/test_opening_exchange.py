import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace as NS
from unittest.mock import patch

from opening_exchange import compare, exchange, read_run


def unit(tag, hp=45, shield=0, cooldown=0, kind=48):
    return NS(
        tag=tag,
        health=hp,
        shield=shield,
        weapon_cooldown=cooldown,
        unit_type=kind,
        display_type=1,
        alliance=1 if tag < 10 else 4,
        pos=NS(x=tag, y=0),
    )


class Exchanges(unittest.TestCase):
    def test_simultaneous_changes_are_excluded(self):
        frames = [
            (0, {1: unit(1), 10: unit(10, shield=10)}, set()),
            (4, {1: unit(1, cooldown=12), 10: unit(10, shield=3)}, set()),
            (8, {1: unit(1, hp=35, cooldown=13)}, {10}),
        ]
        r = exchange(frames, [[1], [10]])
        self.assertEqual(
            (r["first_fire"], r["first_enemy_loss"], r["first_loss"]), (4, 4, 8)
        )
        self.assertEqual(r["cooldown_rises_before_loss"], 1)
        self.assertEqual(r["observed_enemy_hp_and_shield_lost_before_loss"], 7)

    def test_fog_and_morph_do_not_create_firing_or_loss(self):
        frames = [
            (0, {1: unit(1), 10: unit(10)}, set()),
            (4, {1: unit(1, hp=30, kind=49, cooldown=5)}, set()),
            (8, {1: unit(1, hp=30, kind=49), 10: unit(10, hp=20)}, set()),
            (12, {1: unit(1, hp=30, kind=49)}, {10}),
        ]
        r = exchange(frames, [[1], [10]])
        self.assertIsNone(r["first_fire"])
        self.assertIsNone(r["first_loss"])
        self.assertEqual(r["incomplete_enemy_samples_before_loss"], 1)
        self.assertEqual(r["first_enemy_loss"], 12)
        self.assertEqual(r["observed_enemy_hp_and_shield_lost_before_loss"], 20)

    def test_comparison_keeps_mismatches(self):
        a = ({"duel_seed": 10}, [[(48, 1, 1)]], {})
        b = ({"duel_seed": 11}, [[(48, 2, 1)]], {})
        c = ({"duel_seed": 10}, [None], {})
        rows = list(compare({"a": a, "b": a, "c": c}, {"a": b, "c": c}))
        self.assertEqual(
            rows[0]["differences"],
            ["duel_seed", "different starting units or positions"],
        )
        self.assertIsNone(rows[1]["after"])
        self.assertEqual(rows[2]["differences"], ["incomplete starting view"])
        self.assertFalse(any(r["matched"] for r in rows))

    @patch("opening_exchange.observation")
    def test_parallel_tags_and_cutoffs(self, obs):
        def sample(_, t):
            units = [
                unit(1, cooldown=t - 20),
                unit(2),
                unit(10, 45 - (t - 20)),
                unit(11),
            ]
            return NS(observation=NS(raw_data=NS(units=units, event=NS(dead_units=[]))))

        obs.side_effect = sample
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "result.json"
            root = path.parent / "replays" / "inputs"
            (root / "game").mkdir(parents=True)
            (root / "contacts.json").write_text(
                json.dumps(
                    {
                        "games": [
                            {
                                "mid": "game",
                                "name": "fight",
                                "start": 20,
                                "side": 1,
                                "wire_ticks": [16, 20, 24, 28],
                            }
                        ]
                    }
                )
            )
            (root / "game" / "sent.json").write_text(
                json.dumps({"24": [{"units": [2]}]})
            )
            fights = [
                {
                    "starting_tags": [[i], [i + 9]],
                    "site": [i, 0],
                    "result": "draw",
                    "end_loop": 4 * i,
                }
                for i in (1, 2)
            ]
            row = {
                "id": "fight",
                "start_loop": 20,
                "duel_inputs": "inputs",
                "concurrent": {"fights": fights},
                "winner": "Draw",
                "end_reason": "timeout",
                "duel_seed": 77,
                "opponent_mode": "dummy",
                "p1_start_xy": [1, 2],
                "arena_cx": 1,
                "arena_cy": 2,
                "p1_spec": "A",
                "p2_spec": "B",
                "p1_upgrades": [],
                "p2_upgrades": [],
                "applied_p1_upgrade_ids": [],
                "applied_p2_upgrade_ids": [],
            }
            data = {"engine": "test", "map": "map", "scenarios": [row]}
            path.write_text(json.dumps(data))
            a, b = read_run(path, {})["fight"][2]["contacts"]
            self.assertEqual(a["observed_enemy_hp_and_shield_lost_before_loss"], 4)
            self.assertIsNone(a["first_order"])
            self.assertEqual(
                a["observed_before_first_order"], ["first_fire", "first_enemy_loss"]
            )
            self.assertIsNone(b["first_fire"])
            self.assertEqual(b["first_order"], 4)
            self.assertEqual(b["observed_before_first_order"], [])
            (root / "game" / "sent.json").write_text(
                json.dumps({"20": [{"units": [1]}]})
            )
            first = read_run(path, {})["fight"][2]["contacts"][0]
            self.assertEqual(first["observed_before_first_order"], [])
            fights[1]["starting_tags"][0] = [1]
            path.write_text(json.dumps(data))
            with self.assertRaisesRegex(ValueError, "Overlapping"):
                read_run(path, {})
