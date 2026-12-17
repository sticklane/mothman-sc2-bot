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
            blobs = "".join(f"{name} {'c' * 40}\n" for name in release.ARCHIVES)
            jj.side_effect = [old, blobs, blobs]
            self.assertEqual(release.release_mode(state, head), "resume")
            self.assertIn(f"{old} & ancestors({head})", jj.call_args_list[-3].args[0])
            self.assertEqual(json.loads((state / "pending.json").read_text()), receipt)
            self.assertFalse((state / "superseded").exists())

    def test_moved_main_requires_exact_artifacts_and_no_uncertain_dispatch(self):
        old, head = "a" * 40, "b" * 40
        blobs = {path: "c" * 40 for path in (*release.ARCHIVES, release.MANIFEST)}
        with (
            tempfile.TemporaryDirectory() as d,
            patch("subprocess.check_output", return_value=old),
            patch("arena_release.release_blobs") as files,
            patch("arena_release.watch") as watch,
        ):
            state = Path(d)
            pending = state / "pending.json"
            receipt = {"head": old, "scope": "v2"}
            release.save(pending, receipt)
            for name in blobs:
                files.side_effect = [blobs, {**blobs, name: "d" * 40}]
                with self.assertRaisesRegex(RuntimeError, "packages or challenger"):
                    release.verify(state, head)
            files.side_effect = None
            files.return_value = blobs
            for held in ({"scope": "v1"}, {"retry_upload": True}):
                release.save(pending, {**receipt, **held})
                with self.assertRaisesRegex(RuntimeError, "Reconcile"):
                    release.verify(state, head)
            watch.assert_not_called()
            self.assertTrue(pending.exists())

    def test_descendant_fetch_uses_original_push_and_does_not_pollute_selection(self):
        old, head, latest = (c * 40 for c in "abc")
        with (
            tempfile.TemporaryDirectory() as d,
            patch("arena_release.require_same_release") as same,
            patch("subprocess.check_output", return_value=latest),
            patch("arena_release.watch", side_effect=["44", "45"]) as watch,
            patch("arena_release.uploaded", return_value=self.hashes) as logs,
            patch("arena_release.gh") as gh,
            patch("sys.stdout") as out,
        ):

            def download(*args):
                release.save(Path(args[-1]) / "all_bots_summary.json", self.summary)

            gh.side_effect = download
            state = Path(d) / "release"
            release.save(state / "pending.json", {"head": old})
            release.verify(state, head)
            out.write.assert_not_called()
            same.assert_any_call(old, head, require_manifest=False)
            same.assert_any_call(old, latest)
            self.assertEqual(
                [c.args for c in watch.call_args_list],
                [
                    (release.DEPLOY, old, "push"),
                    (release.FETCH, latest, "workflow_dispatch"),
                ],
            )
            self.assertEqual(logs.call_args.args[0], "44")
            verified = json.loads((state / "verified.json").read_text())
            self.assertEqual((verified["head"], verified["push_run"]), (old, "44"))

    def test_changed_tip_cannot_dispatch_legacy_upload(self):
        old, head = "a" * 40, "b" * 40
        with (
            tempfile.TemporaryDirectory() as d,
            patch("arena_release.require_same_release"),
            patch(
                "arena_release.uploaded",
                return_value={b: self.hashes[b] for b in release.NAMES - release.BASE},
            ),
            patch("arena_release.watch") as watch,
        ):
            state = Path(d)
            release.save(state / "pending.json", {"head": old, "push_run": "44"})
            with self.assertRaisesRegex(RuntimeError, "missing v1"):
                release.verify(state, head)
            watch.assert_not_called()

    def test_workflow_dispatch_stays_on_the_verified_revision(self):
        old, head = "a" * 40, "b" * 40
        with (
            patch("subprocess.check_output", return_value=head),
            patch("arena_release.gh") as gh,
        ):
            with self.assertRaisesRegex(RuntimeError, "GitHub main changed"):
                release.watch(release.DEPLOY, old, "workflow_dispatch", bots="v2")
            gh.assert_not_called()

    def test_dispatch_stops_if_ref_changes_during_run_lookup(self):
        old, head = "a" * 40, "b" * 40
        with (
            patch("subprocess.check_output", side_effect=[old, head]),
            patch("arena_release.latest", return_value=None),
            patch("arena_release.gh") as gh,
        ):
            with self.assertRaisesRegex(RuntimeError, "GitHub main changed"):
                release.watch(release.DEPLOY, old, "workflow_dispatch", bots="v2")
            gh.assert_not_called()

    def test_v1_receipt_resumes_only_with_challenger_manifest(self):
        old, head = "a" * 40, "b" * 40
        blobs = {path: "c" * 40 for path in release.ARCHIVES}
        with (
            tempfile.TemporaryDirectory() as d,
            patch("subprocess.check_output", return_value=old),
            patch("arena_release.release_blobs", return_value=blobs),
        ):
            state = Path(d)
            release.save(
                state / "pending.json", {"head": old, "scope": "v1", "push_run": "1"}
            )
            with self.assertRaisesRegex(RuntimeError, "packages or challenger"):
                release.release_mode(state, head)
            blobs[release.MANIFEST] = "d" * 40
            self.assertEqual(release.release_mode(state, head), "resume")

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
                [c.args[0] for c in watch.call_args_list],
                [release.DEPLOY, release.FETCH],
            )
            result = json.loads((state / "verified.json").read_text())
            self.assertEqual(result["verified"], 12)
            self.assertNotIn("original_run", result)
            self.assertFalse((state / "pending.json").exists())

    def test_incomplete_or_duplicate_uploads_cannot_pass_as_a_release(self):
        rows = [
            f"OK {b} (id): remote_md5={h} match=True" for b, h in self.hashes.items()
        ]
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
