import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace as NS
from unittest.mock import patch

from transport_flights import build, measure, review


class TransportFlightsTest(unittest.TestCase):
    def test_moving_the_approach_leaves_passengers_and_defense_intact(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            build(root)
            build(root / "held", shifted=True)
            original = json.loads((root / "cases.json").read_text())["scenarios"]
            shifted = json.loads((root / "held/cases.json").read_text())["scenarios"]
            self.assertEqual(len(original), 6)
            for case, variant in zip(original, shifted, strict=True):
                a, b = (x["p1_loaded_transports"][0] for x in (case, variant))
                self.assertEqual(a["cargo"], b["cargo"])
                self.assertNotEqual(a["dy"], b["dy"])
                self.assertEqual(case["p2_units"], variant["p2_units"])
            (root / "results.jsonl").write_text("")
            with self.assertRaises(ValueError):
                list(review(root))

    def test_landing_changes_only_the_screen(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            build(root, shifted=True, landing=True)
            rows = json.loads((root / "cases.json").read_text())["scenarios"]
            self.assertEqual(len(rows), 7)
            self.assertEqual(len({r["id"] for r in rows}), 7)
            for row in rows:
                self.assertEqual(row["p1_loaded_transports"], rows[0]["p1_loaded_transports"])
                self.assertEqual(row["p2_units"][0], rows[0]["p2_units"][0])
            self.assertEqual({sum(e[1] for e in r["p2_units"][1:]) for r in rows}, {0, 1, 2, 4})

    def test_disappearance_is_not_delivery(self):
        base = NS(tag=2, alliance=4, unit_type=59, pos=NS(x=10, y=20))
        mine = NS(tag=3, alliance=1, unit_type=498, pos=NS(x=13, y=24))

        def ship(loaded, buffs):
            return NS(tag=1, alliance=1, unit_type=54, pos=NS(x=4, y=6),
                      cargo_space_taken=2 if loaded else 0, health=150,
                      passengers=[mine] if loaded else [], buff_ids=buffs)

        def run(final):
            frames = [[base, ship(True, [])], [base, ship(True, [89])], final]
            observations = [NS(observation=NS(raw_data=NS(units=u))) for u in frames]
            with patch("transport_flights.observation", side_effect=observations):
                return measure(dict(name="a", start=40, ticks=[36, 40, 44, 48]))

        lost = run([base])
        self.assertEqual(lost["ship_lost"], 8)
        self.assertIsNone(lost["first_exit"])
        self.assertIsNone(lost["empty"])
        arrived = run([base, ship(False, []), mine])
        self.assertEqual(arrived["boost"], 4)
        self.assertEqual(arrived["first_exit"], 8)
        self.assertEqual(arrived["exit_to_hall"], 5)
        self.assertIsNone(arrived["ship_lost"])
        self.assertIsNone(arrived["first_worker_order"])
        mine.orders = [NS(ability_id=23, target_unit_tag=9)]
        probe = NS(alliance=4, tag=9, unit_type=84)
        self.assertEqual(run([mine, probe])["first_worker_order"], 8)
        mine.orders[0].ability_id = 16
        self.assertIsNone(run([mine, probe])["first_worker_order"])
