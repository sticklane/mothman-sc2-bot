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
