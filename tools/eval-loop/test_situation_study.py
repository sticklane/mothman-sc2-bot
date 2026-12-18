import json
import tempfile
import unittest
from io import StringIO
from pathlib import Path
from unittest.mock import patch

import freeze
from parallel_practice import check_start, plan, snapshot
from situation_study import main, study


class StudyTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.folder = self.root / "eval-loop/runtime/play/decisions"
        self.folder.mkdir(parents=True)
        (self.folder / "sync.lock").touch()
        (self.folder / "review.js").write_text('const REVIEW={"risk":{}}')
        (self.folder / "exposure.js").write_text(
            'const EXPOSURE={"ladder":[],"history":[],"rows":[]}'
        )

    def test_unfinished_review_cannot_be_saved(self):
        (self.folder / "pending").touch()
        with self.assertRaisesRegex(ValueError, "unfinished"):
            study(self.root, 10)

    def test_matchups_table_is_optional(self):
        row = {
            "visits": 12,
            "total": {"detail": 4, "repeat": 2},
            "latest": {"detail": 1},
        }
        entry = dict(
            row,
            build=75689,
            entry="Mothman-X",
            match="PvT",
            games=3,
            busy_defense=dict(row, visits=5, latest={"detail": 0}),
        )
        practice = {
            "local": {"latest": {"games": 3, "batches": 1, "visits": 6, "novel": 2}},
            "ladder": {
                "all": row,
                "by_role": {},
                "by_role_parallel": [],
                "by_entry_matchup": [entry],
            },
            "defense_priorities": [],
        }
        fights = {"counts": {"pairs": 0, "games": 0, "pairs_without_worker_loss": 0}}
        (self.root / "contacts.json").write_text('{"games":[]}')
        for flags in ([], ["--matchups", "--redirects"]):
            with (
                patch(
                    "situation_study.study", return_value=(self.root, practice, fights)
                ),
                patch("sys.argv", ["situation_study.py", str(self.root), *flags]),
                patch("sys.stdout", new_callable=StringIO) as output,
            ):
                main()
            redirect_file = self.root / "redirects.json"
            self.assertEqual(redirect_file.exists(), "--redirects" in flags)
            if redirect_file.exists():
                self.assertEqual(
                    json.loads(redirect_file.read_text())["included_games"], 0
                )
                self.assertIn("0 excluded", output.getvalue())
            lines = [
                " ".join(r.split())
                for r in output.getvalue().splitlines()
                if "Mothman-X" in r
            ]
            self.assertEqual(
                lines,
                ["75689 Mothman-X PvT 3 12 4 2 1 5 4 2 0"] if flags else [],
            )

    def test_changed_exports_are_rejected(self):
        with (
            patch(
                "parallel_contacts.report",
                return_value={"source_sha256": {"exposure.js": "stale"}},
            ),
            self.assertRaisesRegex(ValueError, "sample changed"),
        ):
            study(self.root, 10)

    def test_both_bots_use_pinned_harness_and_only_control_gets_requested_start(self):
        for name in ("old", "new", "shared"):
            path = self.root / "snapshots/eval-loop" / name
            (path / "tools").mkdir(parents=True)
            if name == "shared":
                (path / "tools/withdrawal.json").write_bytes(
                    (Path(__file__).parents[1] / "withdrawal.json").read_bytes()
                )
                (path / "tools/parallel-defense.json").write_text(
                    '{"scenarios":[{"id":"dual"}]}'
                )
                (path / "tools/parallel-guards.json").write_text(
                    '{"scenarios":[{"id":"first"},{"id":"second"}]}'
                )
                (path / "tools/parallel-transfer.json").write_text(
                    json.dumps(
                        {
                            "scenarios": [
                                {"id": "a", "our_race": "Terran"},
                                {"id": "b", "our_race": "Zerg"},
                            ]
                        }
                    )
                )
            (path / ".snapshot_meta.json").write_text(json.dumps({"rev_id": name}))
            (path / "identity.json").write_text(json.dumps(freeze.index(path)))
        with (
            patch.object(freeze, "BASE"),
            patch.object(freeze, "ROOT"),
            patch("parallel_practice.subprocess.run"),
            patch("parallel_practice.subprocess.check_output", return_value="{}"),
        ):
            with self.assertRaisesRegex(ValueError, "expected one"):
                plan(self.root, 2, "old", "new", "shared", guard="missing")
            for choice, count in (("all", 6), ("sc2-def-dual-pvt-return", 1)):
                folder, arms = plan(
                    self.root, 2, "old", "new", "shared", withdrawal=choice
                )
                ids = json.loads((folder / "ids.json").read_text())["scenario_ids"]
                self.assertEqual(len(ids), count)
                self.assertIn("sc2-def-dual-pvt-return", ids)
                self.assertIn("--paired-reference", arms["candidate"])
            selected, _ = plan(self.root, 2, "old", "new", "shared", guard="second")
            self.assertEqual(
                json.loads((selected / "ids.json").read_text()),
                {"scenario_ids": ["second"]},
            )
            for race, expected in (("Terran", "a"), ("Zerg", "b")):
                folder, arms = plan(self.root, 2, "old", "new", "shared", [1, 2], race)
                self.assertEqual(
                    json.loads((folder / "ids.json").read_text()),
                    {"scenario_ids": [expected]},
                )
                for cmd in arms.values():
                    self.assertEqual(
                        Path(cmd[cmd.index("--catalog") + 1]).name,
                        "parallel-transfer.json",
                    )
            out, commands = plan(self.root, 2, "old", "new", "shared", [1, 2])
        self.assertEqual(
            json.loads((out / "starts.json").read_text()), {"dual": [1, 2]}
        )
        self.assertIn("--repeat-starts", commands["baseline"])
        self.assertNotIn("--repeat-starts", commands["candidate"])
        self.assertIn("--paired-reference", commands["candidate"])
        for cmd in commands.values():
            runner = cmd[cmd.index("--paired-runner") + 1]
            self.assertEqual(Path(runner).parents[1].name, "shared")
        with self.assertRaisesRegex(ValueError, "coordinates"):
            plan(self.root, 2, "old", "new", "shared", [1, float("nan")])

    def test_final_lobby_must_still_match_the_requested_side(self):
        check_start(self.root)
        (self.root / "baseline").mkdir()
        (self.root / "starts.json").write_text('{"dual":[1,2]}')
        report = self.root / "baseline/arena.json"
        report.write_text('{"scenarios":[{"id":"dual","p1_start_xy":[2,1]}]}')
        with self.assertRaisesRegex(RuntimeError, "missed requested spawn"):
            check_start(self.root)
        report.write_text('{"scenarios":[{"id":"dual","p1_start_xy":[1,2]}]}')
        check_start(self.root)

    def test_snapshot_rejects_changes_and_paths(self):
        name = "candidate-test"
        path = self.root / name
        (path / "tools").mkdir(parents=True)
        (path / ".snapshot_meta.json").write_text(json.dumps({"rev_id": name}))
        (path / "identity.json").write_text(json.dumps(freeze.index(path)))
        self.assertEqual(snapshot(self.root, name), path)
        with self.assertRaises(ValueError):
            snapshot(self.root, "../outside")
        (path / "tools/runner.py").write_text("changed")
        with self.assertRaisesRegex(ValueError, "snapshot changed"):
            snapshot(self.root, name)
