"""Unit tests for fail-closed wave scope classifier and macro_canary escalation."""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

EVAL_DIR = Path(__file__).resolve().parent
if str(EVAL_DIR) not in sys.path:
    sys.path.insert(0, str(EVAL_DIR))

import classify_wave_scope as cws  # noqa: E402


class ClassifyWaveScopeTests(unittest.TestCase):
    def test_pure_macro_and_book_files_classify_as_macro_canary(self):
        files = [
            "crates/mothman/src/books/transitions.rs",
            "crates/mothman/src/books.json",
            "crates/mothman/src/bin/matchplay/macro_plan.rs",
            "crates/mothman/src/bin/matchplay/support_tech.rs",
            "crates/mothman/src/economy/workers.rs",
            "crates/mothman/src/economy/harvest.rs",
            "crates/mothman/src/local/building.rs",
            "crates/mothman/src/bin/matchplay/opening_job_tests.rs",
            "memory/waves.jsonl",
            "docs/PRO-MICRO.md",
        ]
        res = cws.classify_changed_files(files)
        self.assertEqual(res["scope"], "macro_canary")
        self.assertEqual(res["blocking_files"], [])
        self.assertEqual(len(res["allowed_files"]), len(files))

    def test_combat_neural_ops_or_w20_paths_force_full_gates(self):
        must_block = [
            "crates/mothman/src/defense/pro_policy.rs",
            "crates/mothman/src/defense/blink.rs",
            "crates/mothman/src/arbitration.rs",
            "crates/mothman/src/bin/matchplay/operations.rs",
            "crates/mothman/src/bin/matchplay/operations/squads.rs",
            "crates/mothman/src/bin/matchplay/threats.rs",
            "crates/mothman/src/bin/matchplay/player.rs",
            "crates/mothman/src/local/map_graph.rs",
            "crates/mothman/src/local/macro_meta.rs",
            "crates/mothman/src/local/ops_pointer.rs",
            "crates/mothman/src/economy/combat_production.rs",
            "models/pro-combat-v4.5/pro_combat_v4.json",
            "crates/mothman/src/unit_data.rs",
            "crates/mothman/src/world.rs",
        ]
        for path in must_block:
            res = cws.classify_changed_files(
                ["crates/mothman/src/bin/matchplay/macro_plan.rs", path]
            )
            self.assertEqual(res["scope"], "full_gates", f"Expected full_gates for {path}")
            self.assertIn(path, res["blocking_files"])

    def test_unrecognized_or_empty_paths_fail_closed_to_full_gates(self):
        self.assertEqual(cws.classify_changed_files([])["scope"], "full_gates")
        unknown = "crates/mothman/src/brand_new_module.rs"
        res = cws.classify_changed_files([unknown])
        self.assertEqual(res["scope"], "full_gates")
        self.assertEqual(res["blocking_files"], [unknown])

    def test_jj_error_fails_closed_to_full_gates(self):
        with patch.object(cws, "changed_files_for_revset", side_effect=RuntimeError("bad rev")):
            rc = cws.main(["--revset", "nonexistent"])
            self.assertEqual(rc, 0)

    def test_canary_escalation_passes_clean_and_escalates_on_any_violation(self):
        clean = {
            "real_combat_diff_count": 0,
            "p1_caster_red": [],
            "p2_caster_red": [],
            "d7_mismatches": 0,
            "worker_rush_red": 0,
            "baseline_dev27_jsd": 0.1615,
            "candidate_dev27_jsd": 0.1620,
            "baseline_dev27_engaged_pct": 96.3,
            "candidate_dev27_engaged_pct": 96.3,
        }
        ok = cws.evaluate_canary_escalation(clean)
        self.assertFalse(ok["escalate_to_full_gates"])
        self.assertEqual(ok["recommended_scope"], "macro_canary_passed")

        # Each single violation MUST escalate to full_gates.
        violations = [
            {"real_combat_diff_count": 1},
            {"p1_caster_red": ["case-1"]},
            {"p2_caster_red": 1},
            {"d7_mismatches": 1},
            {"worker_rush_red": 1},
            {"candidate_dev27_jsd": 0.1700},
            {"candidate_dev27_engaged_pct": 92.6},
        ]
        for patch_fields in violations:
            bad = dict(clean, **patch_fields)
            res = cws.evaluate_canary_escalation(bad)
            self.assertTrue(res["escalate_to_full_gates"], f"Failed to escalate for {patch_fields}")
            self.assertEqual(res["recommended_scope"], "full_gates")

        # Missing required metric must fail closed.
        missing_metric = dict(clean)
        del missing_metric["real_combat_diff_count"]
        self.assertTrue(cws.evaluate_canary_escalation(missing_metric)["escalate_to_full_gates"])

        # CLI returns exit code 0 on pass and 2 on escalation.
        with tempfile.TemporaryDirectory() as tmp:
            ok_p = Path(tmp) / "ok.json"
            bad_p = Path(tmp) / "bad.json"
            ok_p.write_text(json.dumps(clean))
            bad_p.write_text(json.dumps(dict(clean, real_combat_diff_count=2)))
            self.assertEqual(cws.main(["--check-canary-results", str(ok_p)]), 0)
            self.assertEqual(cws.main(["--check-canary-results", str(bad_p)]), 2)


if __name__ == "__main__":
    unittest.main()
