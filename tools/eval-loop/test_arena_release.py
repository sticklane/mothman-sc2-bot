import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import arena_release as release


class ReleaseChecks(unittest.TestCase):
    def setUp(self):
        self.hashes = {
            name: f"{i:032x}" for i, name in enumerate(sorted(release.NAMES))
        }
        self.summary = {
            "competition_id": 38,
            "bots": [
                {
                    "name": name,
                    "id": i,
                    "bot_zip_updated": "2026-12-15",
                    "bot_zip_md5hash": h,
                    "competition_participation": {
                        "active": True,
                        "competition": 38,
                        "bot": i,
                        "elo": 1400,
                    },
                }
                for i, (name, h) in enumerate(self.hashes.items())
            ],
        }

    def test_pending_release_requires_unbroken_main_history(self):
        old, head = "a" * 40, "b" * 40
        with tempfile.TemporaryDirectory() as d, patch("subprocess.check_output") as jj:
            state = Path(d)
            self.assertEqual(release.release_mode(state, head), "build")
            receipt = {"head": old, "push_run": "33"}
            release.save(state / "pending.json", receipt)
            self.assertEqual(release.release_mode(state, old), "resume")
            jj.assert_not_called()
            jj.return_value = ""
            with self.assertRaises(RuntimeError):
                release.release_mode(state, head)
            self.assertFalse((state / "superseded").exists())
            jj.return_value = old
            self.assertEqual(release.release_mode(state, head), "rebuild")
            self.assertIn(f"{old} & ancestors({head})", jj.call_args.args[0])
            archived = state / "superseded" / (old + ".json")
            self.assertEqual(json.loads(archived.read_text()), receipt)
            self.assertEqual(json.loads((state / "pending.json").read_text()), receipt)

    def test_only_terminal_push_failure_triggers_upload_retry(self):
        with (
            tempfile.TemporaryDirectory() as d,
            patch("arena_release.check_head"),
            patch("arena_release.latest") as latest,
        ):
            state = Path(d)
            pending = state / "pending.json"
            release.save(pending, {"head": "a"})
            latest.side_effect = TimeoutError()
            with self.assertRaises(TimeoutError):
                release.verify(state, "a")
            self.assertNotIn("retry_upload", json.loads(pending.read_text()))
            latest.side_effect = None
            latest.return_value = {
                "databaseId": 42,
                "status": "completed",
                "conclusion": "failure",
            }
            with self.assertRaises(release.FailedUpload):
                release.verify(state, "a")
            self.assertTrue(json.loads(pending.read_text())["retry_upload"])
            with patch("arena_release.watch", side_effect=TimeoutError()) as watch:
                with self.assertRaises(TimeoutError):
                    release.verify(state, "a")
                watch.assert_called_once_with(
                    release.DEPLOY,
                    "a",
                    "workflow_dispatch",
                    bots="all",
                    request_matches="0",
                    activate_competition="true",
                )
            self.assertFalse((state / "verified.json").exists())

    def test_missing_inactive_wrong_or_duplicate(self):
        for key in ("missing", "inactive", "bad", "dup", "wrong competition"):
            s = json.loads(json.dumps(self.summary))
            bots = s["bots"]
            if key == "missing":
                bots.pop()
            if key == "inactive":
                bots[0]["competition_participation"]["active"] = False
            if key == "bad":
                bots[3]["bot_zip_md5hash"] = "old"
            if key == "dup":
                bots[0] = bots[1]
            if key == "wrong competition":
                s["competition_id"] = 37
            with self.assertRaises(ValueError):
                release.verified_snapshot(s, self.hashes, 12)

    def test_one_push_updates_every_entry_without_second_upload(self):
        with (
            tempfile.TemporaryDirectory() as d,
            patch("arena_release.check_head"),
            patch("arena_release.gh") as gh,
            patch("arena_release.watch", side_effect=["44", "45"]) as watch,
        ):
            def respond(*args):
                if args[:2] == ("run", "download"):
                    release.save(Path(args[-1]) / "all_bots_summary.json", self.summary)
                    return ""
                self.assertEqual(args[:3], ("run", "view", "44"))
                return "\n".join(
                    f"OK {b} (id): remote_md5={h} match=True"
                    for b, h in self.hashes.items()
                )

            gh.side_effect = respond
            state = Path(d) / "release"
            release.save(state / "pending.json", {"head": "a"})
            release.verify(state, "a")
            self.assertEqual(
                [c.args[0] for c in watch.call_args_list], [release.DEPLOY, release.FETCH]
            )
            result = json.loads((state / "verified.json").read_text())
            self.assertEqual(result["verified"], 12)
            self.assertNotIn("original_run", result)
            self.assertFalse((state / "pending.json").exists())

    def test_incomplete_or_duplicate_uploads_cannot_pass_as_a_release(self):
        rows = [f"OK {b} (id): remote_md5={h} match=True" for b, h in self.hashes.items()]
        for bad in (rows[1:], rows + rows[:1]):
            with (
                tempfile.TemporaryDirectory() as d,
                patch("arena_release.check_head"),
                patch("arena_release.gh", return_value="\n".join(bad)),
                patch("arena_release.watch", return_value="44") as watch,
            ):
                state = Path(d)
                release.save(state / "pending.json", {"head": "a"})
                with self.assertRaises(ValueError):
                    release.verify(state, "a")
                watch.assert_called_once()
                self.assertTrue((state / "pending.json").exists())

    def test_original_bots_follow_successful_v2_and_cheese_push(self):
        calls = []

        def gh(*args):
            if args[:2] == ("run", "download"):
                release.save(Path(args[-1]) / "all_bots_summary.json", self.summary)
                return ""
            self.assertEqual(args[:2], ("run", "view"))
            first = args[2] == "45"
            return "\n".join(
                f"OK {b} (id): remote_md5={h} match=True"
                for b, h in self.hashes.items()
                if (b in release.BASE) == first
            )

        def watch(workflow, head, event, **options):
            calls.append((workflow, event, options))
            return str(43 + len(calls))

        with (
            tempfile.TemporaryDirectory() as d,
            patch("arena_release.check_head"),
            patch("arena_release.gh", gh),
            patch("arena_release.watch", watch),
        ):
            state = Path(d) / "release"
            release.save(state / "pending.json", {"head": "a"})
            release.verify(state, "a")
            self.assertEqual(
                [i[1] for i in calls],
                ["push", "workflow_dispatch", "workflow_dispatch"],
            )
            self.assertEqual(calls[1][2]["bots"], "v1")
            self.assertEqual(calls[1][2]["request_matches"], "0")
            self.assertEqual(
                json.loads((state / "verified.json").read_text())["verified"], 12
            )
            self.assertFalse((state / "pending.json").exists())
            self.assertEqual(
                len(json.loads((Path(d) / "ratings/46.json").read_text())["bots"]), 12
            )

    def test_failure_leaves_pending_before_original_upload(self):
        with (
            tempfile.TemporaryDirectory() as d,
            patch("arena_release.check_head"),
            patch("arena_release.gh", return_value="match=False"),
            patch("arena_release.watch", return_value="44") as watch,
        ):
            state = Path(d)
            release.save(state / "pending.json", {"head": "a"})
            with self.assertRaises(ValueError):
                release.verify(state, "a")
            watch.assert_called_once()
            self.assertTrue((state / "pending.json").exists())
            self.assertFalse((state / "verified.json").exists())
