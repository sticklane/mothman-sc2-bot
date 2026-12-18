import hashlib
import json
import tempfile
import unittest
from pathlib import Path

from redirect_study import CYCLONE, REACH, checked, report


class StopTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def job(self, folder, arm, xs, tick=240):
        digest = hashlib.sha256((folder + arm).encode()).hexdigest()
        sample = {
            "sha": digest,
            "tick": tick,
            "enemies": [[CYCLONE, x, 10, i] for i, x in enumerate(xs)]
            + [[48, 1, 10, 99]],
        }
        (self.root / (digest + ".json")).write_text(json.dumps(sample))
        return {
            "folder": folder,
            "arm": arm,
            "sha": digest,
            "group": {"loop": 241, "point": [0, 10]},
        }

    def test_both_arms_require_a_unique_visible_threat(self):
        jobs = [
            self.job("A", "baseline", [REACH]),
            self.job("A", "candidate", [REACH + 0.001]),
            self.job("B", "baseline", []),
            self.job("B", "candidate", [30]),
            self.job("C", "baseline", [20, 21]),
            self.job("C", "candidate", [25]),
        ]
        result = report(jobs, self.root)
        self.assertEqual(result["both_observed"], 1)
        self.assertEqual(result["beyond"], {"baseline": 0, "candidate": 1})
        self.assertEqual(report(jobs[2:], self.root)["beyond"]["candidate"], None)
        self.assertEqual(report(jobs[1:], self.root)["both_observed"], 0)

    def test_reject_changed_inputs_and_mistimed_observations(self):
        job = self.job("A", "baseline", [26], tick=241)
        with self.assertRaisesRegex(ValueError, "observation loop"):
            report([job], self.root)
        with self.assertRaisesRegex(ValueError, "changed file"):
            checked(self.root / (job["sha"] + ".json"), job["sha"])
