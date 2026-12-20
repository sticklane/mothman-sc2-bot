import copy
import json
import tempfile
import unittest
from pathlib import Path

from pool_drills import cases, prepare, review


def fixture(split=False):
    rows = []
    for start, case in cases("flank", split=split):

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

    def test_gap_comparison_changes_only_the_core(self):
        original = self.split_fixture()
        compact = copy.deepcopy(original)
        for row in compact["scenarios"]:
            for point in ("start", "end"):
                core = next(
                    u
                    for u in row["fight_snapshots"][point]["p1"]
                    if u["type"] == "cybernetics-core"
                )
                core["x"] += 2 if "south" in row["id"] else -2
        runs = {"a": original, "b": compact}
        data = review(runs, "flank", split=True, core_gap=[2, 0])
        for case in data.values():
            self.assertEqual((case["a"]["core_gap"], case["b"]["core_gap"]), (2, 0))
        for gap in ([2], [2, 1], 2, [2, 3]):
            with self.assertRaises(ValueError):
                review(runs, "flank", split=True, core_gap=gap)
        compact["rev_id"] = "other"
        with self.assertRaisesRegex(ValueError, "same build"):
            review(runs, "flank", split=True, core_gap=[2, 0])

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

    def test_core_raid_needs_an_observed_order_and_reports_interception(self):
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp)
            prepare(dest, "flank", raid_core=True)
            rows = json.loads((dest / "cases.json").read_text())["scenarios"]
            self.assertEqual({r["p2_raid_target"] for r in rows}, {"cybernetics-core"})
        run = fixture()
        for row in run["scenarios"]:
            row["raid_orders"] = {"target": "cybernetics-core", "attack_loop": 24}
        row = run["scenarios"][0]
        row["raid_orders"]["contact_loop"] = 48
        row["fight_snapshots"]["end"]["p1"][3]["hp"] = 11
        data = review({"a": run}, "flank", raid_core=True)
        self.assertEqual(data["pool-south-4"]["a"]["core_damage"], 24)
        self.assertEqual(data["pool-south-4"]["a"]["intercept_loop"], 28)
        self.assertIsNone(data["pool-north-4"]["a"]["intercept_loop"])
        with self.assertRaises(ValueError):
            review({"a": run}, "flank")
        row["raid_orders"].pop("attack_loop")
        with self.assertRaises(ValueError):
            review({"a": run}, "flank", raid_core=True)

    def split_fixture(self):
        run = fixture(split=True)
        for row in run["scenarios"]:
            before = row["fight_snapshots"]["start"]
            zealot = before["p1"][-1]
            row["end_loop"] = 468
            row["raid_orders"] = {
                "target": "cybernetics-core",
                "target_tag": 40,
                "tags": [u["tag"] for u in before["p2"][:-2]],
                "attack_loop": 24,
                "group_attack_loop": 24,
                "final_hp_shield": 0,
                "spawn": {"60": dict(zealot)},
                "defender_orders": {
                    "60": [
                        {"elapsed": 4, "command": [16, 0, [81, 88]]},
                        {"elapsed": 28, "command": [23, 21, None]},
                        {"elapsed": 32, "command": [16, 0, [85, 84]], "hp_shield": 31},
                    ]
                },
                "secondary": {
                    "target": "pylon",
                    "target_tag": 10,
                    "tags": [20, 21],
                    "group_attack_loop": 24,
                    "contact_loop": 36,
                    "final_hp_shield": 10,
                },
                "economy": {
                    "workers_start": 8,
                    "workers_end": 9,
                    "mining_end": 8,
                    "elapsed": 448,
                    "mined_at_8s": 15,
                    "mined": 110,
                },
            }
            zealot["x"] += 0.55
        return run

    def test_reinforcement_after_the_original_checkpoint(self):
        run = self.split_fixture()
        for row in run["scenarios"]:
            row["end_loop"] = 692
            row["raid_orders"]["economy"].update(
                elapsed=672, mined_at_20s=110, mined=195
            )
        control = review({"a": run}, "flank", split=True, reinforce_at=0)
        self.assertEqual(control["pool-south-4-split"]["a"]["mined_at_20s"], 110)
        for row in run["scenarios"]:
            spawn = row["raid_orders"]["spawn"]["60"]
            row["raid_orders"]["relief"] = {
                "requested": 420,
                "arrived": 420,
                "tag": 90,
                "prior": [60],
                "x": spawn["x"],
                "y": spawn["y"],
                "initial_hp_shield": 150,
                "core_at_arrival": 35,
                "guard_at_arrival": True,
                "original_alive": False,
                "reinforcement_alive": True,
            }
        data = review({"a": run}, "flank", split=True, reinforce_at=420)
        result = data["pool-south-4-split"]["a"]
        self.assertEqual(result["mined_at_30s"], 195)
        self.assertFalse(result["original_alive"])
        self.assertTrue(result["reinforcement_alive"])
        self.assertNotIn("first_cycles_after_arrival", result)
        for row in run["scenarios"]:
            row["raid_orders"]["relief"]["cycles"] = {
                "first": {"starts": [428], "absent": 456},
                "second": {"starts": [432, 464]},
            }
        data = review({"a": run}, "flank", split=True, reinforce_at=420)
        result = data["pool-south-4-split"]["a"]
        self.assertEqual(result["first_cycles_after_arrival"], 1)
        self.assertEqual(result["second_cycles_after_arrival"], 2)
        self.assertTrue(result["both_attacked_before_first_loss"])
        late = copy.deepcopy(run)
        late["scenarios"][0]["raid_orders"]["relief"]["cycles"]["second"]["starts"] = [
            464
        ]
        data = review({"a": late}, "flank", split=True, reinforce_at=420)
        self.assertFalse(
            data["pool-south-4-split"]["a"]["both_attacked_before_first_loss"]
        )
        for starts in ([420], [425], [428, 428], [456], [472]):
            bad = copy.deepcopy(run)
            bad["scenarios"][0]["raid_orders"]["relief"]["cycles"]["first"][
                "starts"
            ] = starts
            with self.assertRaisesRegex(ValueError, "invalid defender cycle"):
                review({"a": bad}, "flank", split=True, reinforce_at=420)
        for invalid in (None, 0, 22, 396, 417, 700):
            with self.assertRaises(ValueError):
                review({"a": run}, "flank", split=True, reinforce_at=invalid)
        with self.assertRaises(ValueError):
            list(cases("flank", reinforce_at=420))
        for key, value in (
            ("tag", 60),
            ("arrived", 424),
            ("x", 0),
            ("initial_hp_shield", 50),
        ):
            bad = copy.deepcopy(run)
            bad["scenarios"][0]["raid_orders"]["relief"][key] = value
            with self.assertRaises(ValueError):
                review({"a": bad}, "flank", split=True, reinforce_at=420)

    def test_follow_up_checks_owner_tags_times_and_positions(self):
        run = self.split_fixture()
        options = {"split": True, "reinforce_at": 0, "follow_up": True}
        with self.assertRaises(ValueError):
            list(cases("flank", split=True, follow_up=True))
        for row, (_, case) in zip(
            run["scenarios"], cases("flank", **options), strict=True
        ):
            row["end_loop"] = 692
            raid = row["raid_orders"]
            raid["economy"].update(elapsed=672, mined_at_20s=110, mined=195)
            raid["objective_xy"] = [75.5, 87.5]
            raid["secondary"]["objective_xy"] = [80, 88]
            raid["pairs"] = [
                {
                    "requested": t,
                    "arrived": t,
                    "tags": [100 + t, 101 + t],
                    "xy": [[80 + x, 88 + y], [80 + x, 88.5 + y]],
                }
                for t, x, y in case["p2_raid_pairs"]
            ]
            row["fight_snapshots"]["end"]["p2"].append(
                {"tag": 140, "hp": 35, "shield": 0}
            )
        result = review({"a": run}, "flank", **options)["pool-south-4-split"]["a"]
        self.assertEqual(result["follow_up_at_8s"], 1)
        self.assertEqual(result["follow_up_total"], 6)
        for key, value in (
            ("arrived", 44),
            ("tags", [10, 140]),
            ("tags", [140, 140]),
            ("xy", [[0, 0], [0, 1]]),
        ):
            bad = copy.deepcopy(run)
            bad["scenarios"][0]["raid_orders"]["pairs"][0][key] = value
            with self.assertRaises(ValueError):
                review({"a": bad}, "flank", **options)
        shifted = copy.deepcopy(run)
        for xy in shifted["scenarios"][0]["raid_orders"]["pairs"][0]["xy"]:
            xy[0] += 1
        with self.assertRaisesRegex(ValueError, "changed follow-up positions"):
            review({"a": run, "b": shifted}, "flank", **options)

    def test_split_verifies_assignments_and_fixed_economy_window(self):
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp)
            prepare(dest, "flank", split=True)
            cases_data = json.loads((dest / "cases.json").read_text())["scenarios"]
            self.assertTrue(
                all(
                    c["home_workers"]
                    and c["p2_raid_target"] == "cybernetics-core"
                    and c["p2_raid_secondary"] == "pylon"
                    for c in cases_data
                )
            )
        run = self.split_fixture()
        result = review({"a": run}, "flank", split=True)["pool-south-4-split"]["a"]
        self.assertEqual(result["pylon_intercept_loop"], 16)
        self.assertEqual(result["first_attack_loop"], 28)
        self.assertEqual(result["first_pylon_attacker_target_loop"], 28)
        self.assertIsNone(result["first_core_attacker_target_loop"])
        self.assertEqual(result["move_after_attack_loop"], 32)
        self.assertEqual(result["move_after_attack_hp_shield"], 31)
        self.assertEqual(result["final_probes"], 9)
        self.assertEqual(result["pylon_attackers_at_8s"], 1)
        self.assertEqual(result["core_attackers_at_8s"], 2)
        self.assertEqual(result["mined_at_20s"], 110)
        self.assertEqual(result["final_first_pylon_hp_shield"], 10)
        for field, key, value in (
            ("secondary", "target_tag", 50),
            ("secondary", "group_attack_loop", 40),
            ("secondary", "tags", [10, 21]),
            ("economy", "elapsed", 300),
            ("economy", "workers_start", 7),
            ("economy", "mined", 10),
            ("spawn", "60", None),
        ):
            with self.subTest(key=key):
                bad = copy.deepcopy(run)
                bad["scenarios"][0]["raid_orders"][field][key] = value
                with self.assertRaises(ValueError):
                    review({"a": bad}, "flank", split=True)

    def test_partial_shields_must_be_observed_on_the_original_zealot(self):
        run = fixture()
        for row in run["scenarios"]:
            shots = row["fight_snapshots"]
            shots["flags"] = ["health_override"]
            guard = shots["start"]["p1"][-2]
            guard.update(shield=35, shield_max=50)
            row["p1_hp_override_tags"] = [guard["tag"]]
        data = review({"a": run}, "flank", shields=35)
        self.assertEqual(data["pool-south-4"]["a"]["initial_zealot_shields"], 35)
        with self.assertRaises(ValueError):
            review({"a": run}, "flank", shields=30)
        shots["start"].update(loop=24, p2_loop=24)
        shots["end"].update(loop=204, p2_loop=204)
        guard["shield"] = 35.25
        data = review({"a": run}, "flank", shields=35)
        self.assertEqual(data[row["id"]]["a"]["initial_zealot_shields"], 35.25)
        other = copy.deepcopy(run)
        other["scenarios"][-1]["fight_snapshots"]["start"]["p1"][-2]["shield"] = 35
        with self.assertRaises(ValueError):
            review({"a": run, "b": other}, "flank", shields=35)
        row["p1_hp_override_tags"] = []
        with self.assertRaises(ValueError):
            review({"a": run}, "flank", shields=35)

    def test_damaged_core_uses_actual_hull_and_reports_its_loss(self):
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp)
            prepare(dest, "flank", raid_core=True, shields=20, core_hp=263)
            case = json.loads((dest / "cases.json").read_text())["scenarios"][0]
            self.assertEqual(case["p1_shields"], {"zealot": 20, "cybernetics-core": 1})
            self.assertEqual(case["p1_hp_pct"], {"cybernetics-core": 263 / 550})
        run = fixture()
        for row in run["scenarios"]:
            shots = row["fight_snapshots"]
            shots["flags"] = ["health_override"]
            core = shots["start"]["p1"][3]
            core.update(hp=263, hp_max=550, shield=1, shield_max=550)
            row["p1_hp_override_tags"] = [core["tag"]]
            shots["end"]["p1"].pop(3)
        data = review({"a": run}, "flank", core_hp=263)
        self.assertEqual(data[row["id"]]["a"]["core_damage"], 264)
        self.assertEqual(data[row["id"]]["a"]["core_hp_shield"], 0)
        with self.assertRaises(ValueError):
            review({"a": run}, "flank", core_hp=265)
        core["shield"] = 550
        with self.assertRaises(ValueError):
            review({"a": run}, "flank", core_hp=263)
