"""Integration checks against a small replay cache and its real decisions schema."""

import json
import tempfile
import unittest
from pathlib import Path

from decision_mining import connect
from parallel_contacts import report

SHA = "a" * 64


class ParallelContactsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name) / "decisions"
        self.db = connect(self.folder)
        self.addCleanup(self.db.close)
        self.db.execute(
            "insert into games values(?, '', 'archive', 'train', 0, 'Arena', 2000, '')",
            (SHA,),
        )
        self.db.execute("insert into sides values(?,2,'Mothman-P','PvT',1,1)", (SHA,))
        row = {"entry": "Mothman-P", "games": {"12": [SHA, 2, 0]}}
        (self.folder / "exposure.js").write_text(
            "const EXPOSURE=" + json.dumps({"ladder": [row, row]})
        )
        self.game = {"buildings": [], "positions": []}

    def add(self, seq, x, tick=500, *, ready=0, dead=None, hit=0, kills=()):
        self.game["buildings"].append([0, 2, "Nexus", x, 30, ready, dead, seq + 100])
        self.game["positions"].append([500, 1, "Marine", x, 32, seq + 10])
        ctx = {
            "site": "expansion",
            "scout": False,
            "hit": hit,
            "parallel": [1, 0, 0],
            "static": [],
            "sample": [{}, {"Marine": 1}],
        }
        outcome = {
            "worker": [len(kills), 0],
            "workerHits": [[[i + 1, k] for i, k in enumerate(kills)], []],
        }
        self.db.execute(
            "insert into cases values(?,?,?, ?,?,30,'defend','Marine',1,?,?)",
            (SHA, 2, seq, tick, x, json.dumps(ctx), json.dumps(outcome)),
        )

    def run_report(self):
        self.db.commit()
        (self.folder.parent / (SHA + ".js")).write_text(
            f'storeGame("{SHA}",' + json.dumps(self.game) + ")"
        )
        return report(self.folder)

    def test_controls_and_same_tick_vs_prior_samples(self):
        self.add(0, 25)
        self.add(2, 65, 589)
        self.game["positions"].append([590, 1, "Marine", 69, 32, 82])
        result = self.run_report()
        self.assertEqual(result, self.run_report())
        self.assertEqual(result["counts"]["wins"], 1)
        self.assertEqual(result["counts"]["pairs_without_worker_loss"], 1)
        self.assertEqual(result["counts"]["cohort_games"], 1)
        game = result["games"][0]
        self.assertEqual(game["pairs"], [[0, 2]])
        a, b = game["contacts"]
        self.assertTrue(a["theirs"][0]["at_contact"])
        self.assertFalse(b["theirs"][0]["at_contact"])
        self.assertEqual(b["theirs"][0]["xy"], [65, 32])
        self.assertTrue(b["url"].endswith(f"index.html#{SHA}:2:2"))

    def test_three_bases_count_a_worker_only_once(self):
        self.add(0, 25, hit=1, kills=("Marine", "Reaper"))
        self.add(2, 65)
        self.add(4, 105)
        counts = self.run_report()["counts"]
        self.assertEqual(counts["pairs"], 3)
        self.assertEqual(counts["contacts"], 3)
        self.assertEqual(counts["pairs_without_worker_loss"], 1)
        self.assertEqual(counts["workers_lost_at_contact"], 1)
        self.assertEqual(counts["workers_lost"], 2)
        self.assertEqual(counts["credited"], 1)

    def test_overlapping_radii_cannot_reuse_a_marine(self):
        self.add(0, 25)
        self.add(2, 55)
        self.game["positions"] = [[500, 1, "Marine", 40, 30, 10]]
        counts = self.run_report()["counts"]
        self.assertEqual(counts["completed_pairs"], 1)
        self.assertEqual(counts["pairs"], 0)

    def test_require_two_complete_live_bases_at_both_contacts(self):
        self.add(0, 25)
        self.add(2, 65, 589, ready=501)
        self.add(4, 105, 589, dead=589)
        self.assertEqual(self.run_report()["games"], [])

    def test_ninety_loops_exceeds_four_seconds(self):
        self.add(0, 25)
        self.add(6, 145, 590)
        self.assertEqual(self.run_report()["games"], [])

    def test_refuse_validation_even_when_in_export(self):
        self.db.execute("update games set split='validation'")
        with self.assertRaisesRegex(ValueError, "training bot"):
            self.run_report()

    def test_reject_stale_archive(self):
        self.add(0, 25)
        self.add(2, 65)
        self.game["positions"].clear()
        with self.assertRaisesRegex(ValueError, "stale position"):
            self.run_report()
