import csv
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

from choice_coverage import Coverage
from contact_drills import scenario
from contact_results import audit, health
from drill_choices import review


class ProCoverage(unittest.TestCase):
    def setUp(self):
        self.scene = {
            "key": "pro1",
            "patch": "5.0.14",
            "year": 2025,
            "t": 100,
            "xy": [10, 10],
            "side": 2,
            "match": "PvT",
            "role": "field",
            "parallel": 1,
            "own": {"zealot": 2},
            "enemy": {"marine": 2},
            "upgrades": ["Charge", "ProtossGroundWeaponsLevel1", "BlinkTech"],
            "opposing": ["Stimpack"],
            "evidence": {
                "actions": ["withdraw_order"],
                "selected": 2,
                "gap": 5,
                "arc": None,
            },
            "after": {"deaths": [0, 1], "products": []},
        }
        self.drill = dict(
            self.scene,
            key="clip",
            name="fight",
            front=None,
            tick=100,
            start_verified=True,
            parallel=False,
            own_ids=[86],
            enemy_ids=[15],
            own_upgrades=["Charge"],
            enemy_upgrades=["Stim"],
            noncombat=False,
            outcome="win",
            window=90,
        )
        self.coverage = Coverage()

    def records(self, scenes, drills):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            for drill in drills:
                review(drill, {("PvT", "field"): scenes}, self.coverage)
            self.coverage.write(path, [dict(self.scene, rows=scenes)])
            with (path / "pro_windows.csv").open() as f:
                rows = list(csv.DictReader(f))
            with (path / "pro_coverage.csv").open() as f:
                summary = {r["signal"]: r for r in csv.DictReader(f)}
            return rows, summary

    def test_no_extra_votes_or_dropped_contacts(self):
        scenes = [
            self.scene,
            dict(self.scene, t=200),
            dict(self.scene, t=300, evidence=None),
            dict(self.scene, t=400, evidence=dict(self.scene["evidence"], gap=10)),
            dict(self.scene, t=500, upgrades=[]),
            dict(self.scene, t=600, own={"stalker": 1}),
        ]
        rows, summary = self.records(
            scenes, [self.drill, dict(self.drill, name="repeat")]
        )
        self.assertEqual(
            [r["status"] for r in rows],
            [
                "paired",
                "paired",
                "pro_evidence",
                "geometry_or_fronts",
                "research",
                "roster",
            ],
        )
        self.assertEqual(summary["withdraw_order"]["also_present"], "2")
        self.assertEqual(summary["Charge_on"]["paired"], "2")
        self.assertEqual(summary["Charge_off"]["paired"], "0")
        self.assertEqual(summary["all"]["pro_evidence"], "1")

    def test_incomplete_and_source_are_never_independent(self):
        incomplete = dict(self.drill, phase="later", unlocated=[{}, {"marine": 1}])
        source = dict(self.drill, name="probe-p1-86-contact-pro1-100-2")
        rows, _ = self.records([self.scene], [source, incomplete])
        self.assertEqual(rows[0]["status"], "local_evidence")
        self.assertEqual(rows[0]["our_signals"], "")

    def test_rebuild_field_offsets_and_research_from_player_two(self):
        rows, _ = self.records([self.scene], [])
        pts = {
            1: (1, "marine", 15, 10),
            2: (1, "marine", 16, 10),
            3: (2, "zealot", 10, 10),
            4: (2, "zealot", 9, 10),
            5: (2, "stalker", 40, 10),
        }
        case = scenario(rows[0], pts)
        self.assertEqual(case["p1_units"], [["zealot", 1, -1, 0], ["zealot", 1, 0, 0]])
        self.assertEqual(case["p1_upgrades"], ["Charge", "ProtossGroundWeapons1"])
        self.assertEqual(case["p2_upgrades"], ["Stim"])
        self.assertNotIn("expected_abilities", case)
        with self.assertRaises(ValueError):
            scenario(dict(rows[0], fronts="2"), pts)
        with self.assertRaises(ValueError):
            scenario(rows[0], dict(pts, extra=(1, "marine", 11, 10)))

    def test_unobserved_health_is_not_a_death(self):
        start = {
            "p1": [{"tag": 1, "type": "zealot", "hp": 100, "shield": 50}],
            "p2": [{"tag": 2, "type": "marine", "hp": 45, "shield": 0}],
            "loop": 4,
            "p2_source": "owner",
        }
        result = {"fight_snapshots": {"start": start}, "end_loop": 100, "id": "trial"}
        game = {"wire_ticks": [0, 4, 8, 96, 100]}

        def observe(game, t):
            units = [
                SimpleNamespace(
                    tag=1, health=100, shield=20 if t == 8 else 40, display_type=1
                ),
                SimpleNamespace(tag=2, health=0, shield=0, display_type=2),
            ]
            return SimpleNamespace(
                observation=SimpleNamespace(raw_data=SimpleNamespace(units=units))
            )

        units = health(game, result, 4, observe)
        self.assertEqual(units[1]["max_observed_drop"], 30)
        self.assertEqual(units[1]["sample"], 96)
        self.assertEqual(units[1]["shields_after"], 40)
        self.assertIsNone(units[2]["hp_after"])
        self.assertIsNone(units[2]["max_observed_drop"])
        self.assertFalse(health(game, result, 8, observe))

    def test_source_comparison_flags_wrong_research(self):
        rows, _ = self.records([self.scene], [])
        local = dict(self.drill, end_reason="ko")
        self.assertEqual(audit(rows[0], local)["check"], "")
        self.assertEqual(audit(rows[0], dict(local, own_ids=[]))["check"], "research")
