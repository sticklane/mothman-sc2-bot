import copy
import json
import tempfile
import unittest
from pathlib import Path

from pool_drills import cases, prepare, review


def fixture():
    rows = []
    for start, case in cases("flank"):

        def units(team, case=case):
            return [
                {
                    "type": kind,
                    "tag": 10 * i + n,
                    "x": x + 80,
                    "y": y + 88,
                    "hp": 35,
                    "hp_max": 35,
                    "shield": 0,
                    "shield_max": 0,
                }
                for i, (kind, count, x, y) in enumerate(case[team + "_units"], 1)
                for n in range(count)
            ]

        before = {
            "loop": 20,
            "p2_loop": 20,
            "p2_source": "owner",
            "p1": units("p1"),
            "p2": units("p2"),
        }
        after = copy.deepcopy(before)
        after.update(loop=200, p2_loop=196)
        after["p1"][0]["hp"] -= 10
        after["p2"].pop()
        rows.append(
            {
                "id": case["id"],
                "p1_start_xy": start,
                "arena_cx": 80,
                "arena_cy": 88,
                "race": "Protoss",
                "enemy_race": "Zerg",
                "allow_macro": True,
                "opponent_mode": "dummy",
                "p1_bot": "Mothman-P",
                "p2_bot": "MicroDummy",
                "duel_seed": "1953",
                "applied_p1_upgrade_ids": [],
                "applied_p2_upgrade_ids": [],
                "start_loop": 20,
                "fight_snapshots": {"start": before, "end": after, "flags": []},
                "p1_order_samples": [
                    {"first_tag": 60, "result": 1, "loop": 24, "ability": 18}
                ],
                "p1_squad_events": [
                    {"frame": 88, "state": "retreat", "ally": [{"tag": 60}]}
                ],
                "p1_end_types": {"zealot": 1},
                "p2_end_types": {"zergling": len(after["p2"])},
                "winner": "Mothman",
            }
        )
    return {
        "mode": "duel",
        "opponent_mode": "dummy",
        "map": "AcropolisAIE.SC2Map",
        "engine": "sc2",
        "rev_id": "baseline",
        "scenarios": rows,
    }


class PoolDrills(unittest.TestCase):
    def test_prepare(self):
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp)
            prepare(dest, "front")
            rows = json.loads((dest / "cases.json").read_text())["scenarios"]
            starts = json.loads((dest / "starts.json").read_text())
            self.assertEqual(len(starts), 4)
            self.assertEqual(rows[0]["p2_units"], [["zergling", 4, -8, 3]])
            self.assertEqual(rows[-1]["p2_units"], [["zergling", 6, 8, -3]])
            self.assertEqual(starts[rows[-1]["id"]], [33.5, 138.5])

    def test_pair_by_id_and_use_original_tags(self):
        run = fixture()
        other = copy.deepcopy(run)
        other["scenarios"].reverse()
        end = other["scenarios"][-1]["fight_snapshots"]["end"]
        end["p1"][-2]["tag"] = 123
        pair = review({"a": run, "b": other}, "flank")["pool-south-4"]
        self.assertEqual(pair["a"]["first_sampled_ability"], 18)
        self.assertEqual(pair["a"]["retreat_loop"], 68)
        self.assertEqual(pair["a"]["first_pylon_damage"], 10)
        self.assertEqual(pair["a"]["zerglings_alive"], 3)
        self.assertEqual(pair["b"]["zealot_hp_shield"], 0)
        self.assertIsNone(pair["b"]["tiles_from_pylon"])

    def test_reject_mismatched_trials(self):
        for change in (
            lambda rows: rows.pop(),
            lambda rows: rows.append(rows[0]),
            lambda rows: rows[0].update(duel_seed="other"),
            lambda rows: rows[0].update(p1_start_xy=[0, 0]),
            lambda rows: rows[0]["fight_snapshots"]["start"]["p1"][1].update(x=81),
            lambda rows: rows[0]["fight_snapshots"]["start"]["p2"].pop(),
            lambda rows: rows[0]["fight_snapshots"]["end"].update(p2_source="visible"),
        ):
            run = fixture()
            change(run["scenarios"])
            with self.assertRaises(ValueError):
                review({"a": fixture(), "b": run}, "flank")
        with self.assertRaises(ValueError):
            review({"a": fixture()}, "front")

    def test_complete_visible_wave_only_allowed_at_start(self):
        run = fixture()
        shots = run["scenarios"][0]["fight_snapshots"]
        shots["flags"] = ["p2_missing"]
        shots["start"].update(p2_source="visible", p2_loop=None)
        data = review({"a": run}, "flank")
        self.assertEqual(data["pool-south-4"]["a"]["wave_source"], "visible")
        shots["start"]["p2"].pop()
        with self.assertRaises(ValueError):
            review({"a": run}, "flank")
