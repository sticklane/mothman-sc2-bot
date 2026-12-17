"""Check that isolated order trials cannot leak into routine runs."""

import json
import tempfile
import unittest
from copy import deepcopy
from pathlib import Path
from unittest.mock import patch

import order_pairs
import pair
from test_order_score import sample


def report(arm, shift=0):
    row = sample(arm)
    trial = row["opening_trial"]
    trial["inputs"] = {"own": [], "visible": [], "selection": [0, 1]}
    trial["slots"] = [11, 12, 21, 22]
    for key in ("slots", "cohort", "observed"):
        trial[key] = [t + shift for t in trial[key]]
    for phase in ("start", "end"):
        for side in ("p1", "p2"):
            for unit in row["fight_snapshots"][phase][side]:
                unit["tag"] += shift
    return {"opponent_mode": "dummy", "scenarios": [row]}


class OrderPairTests(unittest.TestCase):
    def test_ids_may_change_across_clients_but_stay_fixed_after_spawn(self):
        reports = {"attack": report("attack"), "retreat": report("retreat", 100)}
        prior = deepcopy(reports)
        result = order_pairs.analyze(reports, ["opening", "missing"])
        self.assertEqual(reports, prior)
        self.assertEqual(result["executed_both"], 1)
        self.assertEqual(list(result["excluded"]), ["missing"])
        row = reports["attack"]["scenarios"][0]
        row["fight_snapshots"]["end"]["p1"][0]["tag"] = 42
        self.assertFalse(order_pairs.analyze(reports, ["opening"])["pairs"])

    def test_trial_omissions_and_duplicate_tags(self):
        for changes in (
            {"skipped": "blocked"},
            {"slots": [11, 11, 21, 22]},
            {"slots": [21, 12, 11, 22]},
            {"slots": [11, 12]},
        ):
            reports = {"attack": report("attack"), "retreat": report("retreat")}
            reports["attack"]["scenarios"][0]["opening_trial"].update(changes)
            self.assertIn(
                "opening", order_pairs.analyze(reports, ["opening"])["excluded"]
            )

    def test_only_finished_tactics_batches_run_followup(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(pair, "HOME", Path(tmp)),
            patch.object(pair, "arena_pair"),
            patch.object(order_pairs, "run") as follow,
        ):
            out = Path(tmp) / "runtime/runs/17-drill"
            args = ([("candidate", Path("frozen"))], out, 17, None)
            pair.arena_job("attack", *args)
            pair.arena_job("drill", *args, dry=True)
            follow.assert_not_called()
            pair.arena_job("target", *args)
            self.assertEqual(follow.call_args.kwargs["lane"], "target")
            pair.arena_job("drill", *args)
            self.assertEqual(
                follow.call_args.args[2], out.parents[1] / "order-trials/17-drill"
            )

    def test_frozen_inputs_launch_paired_and_reverse_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            identity = {"tools/opening_trial.py": "hash"}
            snap = root / ("candidate-" + order_pairs.digest(identity)[:20])
            (snap / "tools").mkdir(parents=True)
            (snap / "tools/opening_trial.py").touch()
            (snap / "identity.json").write_text(json.dumps(identity))

            def launch(snapshot, output, arena, manifest, selected, data, reference):
                output.mkdir()
                path = output / "arena.json"
                path.write_text(json.dumps(report(manifest["opening_trial"])))
                manifest["report_sha256"] = order_pairs.sha(path)
                return 0

            with (
                patch.object(order_pairs, "index", return_value=identity),
                patch.object(
                    order_pairs.drill_worker,
                    "prepare",
                    return_value=({}, {"opening": {}}, b""),
                ),
                patch.object(
                    order_pairs.drill_worker, "run", side_effect=launch
                ) as run,
                patch.object(order_pairs, "PILOT", ("opening",)),
            ):
                for n in (0, 1):
                    result = order_pairs.run(snap, root, root / str(n), n, 3)
                    first, second = [c.args for c in run.call_args_list[-2:]]
                    self.assertEqual(first[0], second[0])
                    self.assertIsNone(first[-1])
                    self.assertEqual(second[-1], first[1] / "arena.json")
                    self.assertEqual(first[3]["duel_seed"], second[3]["duel_seed"])
                    self.assertEqual(
                        first[3]["opening_trial"], ("attack", "retreat")[n]
                    )
                    self.assertEqual(result["executed_both"], 1)
                identity["tools/opening_trial.py"] = "changed"
                with self.assertRaisesRegex(ValueError, "snapshot changed"):
                    order_pairs.run(snap, root, root / "drift", 2, 2)
