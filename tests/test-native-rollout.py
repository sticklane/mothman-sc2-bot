import hashlib
import json
import os
import runpy
import subprocess
import sys
import tempfile
import textwrap
import unittest
import zipfile
from contextlib import chdir
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools import native_deploy
from tools.native_rollout import expected_hashes, verify_plan


class NativeRolloutTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.name = "Mothman-X"
        self.bot_id = 1461
        self.native = self.root / "native" / f"{self.name}.zip"
        self.rollback = self.root / "rollback" / f"{self.name}.zip"
        self.native.parent.mkdir()
        self.rollback.parent.mkdir()
        self.write_archive(self.rollback, native=False)
        self.write_archive(self.native, native=True)
        self.before = {
            f"Mothman-{race}{suffix}": f"{i:032x}"
            for i, (race, suffix) in enumerate(
                (r, s) for r in "ZTPX" for s in ("", "2", "C")
            )
        }
        self.before[self.name] = self.digests(self.rollback)["md5"]
        self.plan = {
            "format_version": 1,
            "bot_id": self.bot_id,
            "name": self.name,
            "before": self.before,
            "native": self.digests(self.native),
            "rollback": self.digests(self.rollback),
        }
        self.write_plan()

    def write_archive(self, path, *, native, config=None, manifest=None):
        bot_path = self.name if native else "bots/Mothman-R.rkt"
        archive_config = {
            "BotName": self.name,
            "BotRace": "Random",
            "BotPath": bot_path,
            **(config or {}),
        }
        with zipfile.ZipFile(path, "w") as archive:
            archive.writestr(self.name, "launcher")
            for key in ("config.json", "bot_config.json"):
                archive.writestr(key, json.dumps(archive_config))
            if native:
                archive.writestr("matchplay", "native matchplay")
                archive.writestr(
                    "native_manifest.json",
                    json.dumps(
                        {
                            "format_version": 1,
                            "name": self.name,
                            "race": "Random",
                            "ladder_bot_id": self.bot_id,
                            **(manifest or {}),
                        }
                    ),
                )
            else:
                archive.writestr(bot_path, "racket player")

    def write_plan(self):
        (self.root / "plan.json").write_text(json.dumps(self.plan))

    @staticmethod
    def digests(path):
        data = path.read_bytes()
        return {kind: hashlib.new(kind, data).hexdigest() for kind in ("sha256", "md5")}

    def prepare_deploy(self):
        repo = self.root / "repo"
        plan = repo / "ladder/native" / str(self.bot_id)
        plan.mkdir(parents=True)
        for part in ("plan.json", "native", "rollback"):
            (self.root / part).rename(plan / part)
        self.root = plan
        self.bots = [
            {
                "name": name,
                "id": bot_id,
                "bot_zip_updated": "old",
                "bot_zip_md5hash": self.before[name],
            }
            for name, bot_id in native_deploy.ROSTER.items()
        ]
        self.entries = {
            f"competition-participations/?bot={b['id']}&competition=38": {
                "results": [{"bot": b["id"], "competition": 38, "active": True}]
            }
            for b in self.bots
        }
        self.entries["bots/?user=3871&limit=100"] = {"results": self.bots}
        return repo

    def test_sync_keeps_racket_control_and_rejects_unrelated_reupload(self):
        self.prepare_deploy()
        after = expected_hashes(self.root)
        reference = {
            "snapshot": "prior",
            "source": "racket",
            "review": True,
            "md5": self.before,
            "uploads": {name: "old" for name in self.before},
        }
        ratings = {
            "competition_id": 38,
            "bots": [
                {
                    "name": n,
                    "id": i,
                    "active": True,
                    "md5": after[n],
                    "updated": "new" if n == self.name else "old",
                }
                for n, i in native_deploy.ROSTER.items()
            ],
        }
        updated = native_deploy.reconcile(
            reference, ratings, self.name, self.before, after
        )
        self.assertEqual(
            updated,
            dict(
                reference,
                md5=after,
                racket_sources={self.name: self.before[self.name]},
                uploads=reference["uploads"] | {self.name: "new"},
            ),
        )
        ratings["bots"][0]["updated"] = "unexpected"
        with self.assertRaisesRegex(ValueError, "Unexpected live entry"):
            native_deploy.reconcile(reference, ratings, self.name, self.before, after)

    def test_cohort_resumes_and_checks_other_slots_after_every_patch(self):
        repo = self.prepare_deploy()
        archives = {
            name: Path(name + ".zip") for name, _ in native_deploy.V1_SLOTS.values()
        }
        target = self.before | {
            name: hashlib.md5(name.encode(), usedforsecurity=False).hexdigest()
            for name in archives
        }
        calls = []

        def upload(bot_id, archive):
            calls.append(bot_id)
            bot = next(b for b in self.bots if b["id"] == bot_id)
            self.assertEqual(archive.stem, bot["name"])
            bot["bot_zip_md5hash"] = target[archive.stem]

        with patch.object(
            native_deploy, "cohort", return_value=(self.before, target, archives)
        ):

            def interrupted(bot_id, archive):
                upload(bot_id, archive)
                raise TimeoutError

            with self.assertRaises(TimeoutError):
                native_deploy.publish(repo, "deploy-v1", self.entries.get, interrupted)
            native_deploy.publish(repo, "deploy-v1", self.entries.get, upload)
            self.assertEqual(calls, list(native_deploy.V1_SLOTS))
            native_deploy.publish(repo, "deploy-v1", self.entries.get, self.fail)
            control = next(b for b in self.bots if b["name"] == "Mothman-ZC")
            control["bot_zip_md5hash"] = "a" * 32
            with self.assertRaisesRegex(ValueError, "Mothman-ZC"):
                native_deploy.publish(repo, "deploy-v1", self.entries.get, self.fail)
            control["bot_zip_md5hash"] = self.before["Mothman-ZC"]
            for b in self.bots:
                b["bot_zip_md5hash"] = self.before[b["name"]]

            def drift(bot_id, archive):
                upload(bot_id, archive)
                control["bot_zip_updated"] = "replaced"

            with self.assertRaisesRegex(ValueError, "after updating"):
                native_deploy.publish(repo, "deploy-v1", self.entries.get, drift)
            self.assertEqual(len(calls), 5)

    def test_workflow_single_patch_survives_lost_response(self):
        repo = self.prepare_deploy()
        path = (
            Path(__file__).resolve().parents[1] / ".github/workflows/deploy-aiarena.yml"
        )
        body = textwrap.dedent(
            path.read_text()
            .split("python3 - <<'PY'\n", 1)[1]
            .rsplit("\n          PY", 1)[0]
        )
        sent = []

        def curl(command, **kwargs):
            self.assertEqual(command[0], "curl")
            endpoint = command[-1].removeprefix("https://aiarena.net/api/")
            if "PATCH" in command:
                self.assertEqual(endpoint, "bots/1461/")
                self.assertIn(f"bot_zip=@{self.root}/native/{self.name}.zip", command)
                sent.append(endpoint)
                row = next(b for b in self.bots if b["id"] == self.bot_id)
                row["bot_zip_md5hash"] = self.plan["native"]["md5"]
                return subprocess.CompletedProcess(command, 28, "000")
            return subprocess.CompletedProcess(
                command, 0, json.dumps(self.entries[endpoint]) + "\n200"
            )

        workflow = repo / "deploy.py"
        workflow.write_text(body)
        with (
            chdir(repo),
            patch.dict(
                os.environ,
                EVENT_NAME="workflow_dispatch",
                GITHUB_REF="refs/heads/main",
                NATIVE_ACTION="deploy-1461",
                DISPATCH_BOTS="all",
                REQUEST_MATCHES="8",
                AIARENA_API_TOKEN="fixture",
            ),
            patch("subprocess.run", side_effect=curl),
            self.assertRaises(SystemExit) as exit_code,
        ):
            runpy.run_path(str(workflow))
        self.assertEqual(exit_code.exception.code, 0)
        self.assertEqual(sent, ["bots/1461/"])

    def test_change_one_slot_then_verify_rollback(self):
        repo = self.prepare_deploy()
        sent = []

        def upload(bot_id, path):
            self.assertEqual(bot_id, self.bot_id)
            sent.append(path.parent.name)
            bot = next(b for b in self.bots if b["id"] == bot_id)
            bot.update(bot_zip_md5hash=self.digests(path)["md5"], bot_zip_updated="now")

        for action in ("deploy-1461", "deploy-1461", "rollback-1461"):
            native_deploy.publish(repo, action, self.entries.get, upload)
        self.assertEqual(sent, ["native", "rollback"])
        self.assertEqual(
            {b["name"]: b["bot_zip_md5hash"] for b in self.bots}, self.before
        )

    def test_never_repackage_rust_as_a_control(self):
        native_deploy.require_racket_source(self.rollback)
        with self.assertRaisesRegex(ValueError, "shared Racket"):
            native_deploy.require_racket_source(self.native)

    def test_reserved_racket_dispatch_and_mixed_requests_fail_closed(self):
        repo = self.prepare_deploy()
        specs = [(1, "T", "v1"), (2, "T2", "v2"), (3, "TC", "vc")]
        self.assertEqual(native_deploy.racket_targets(repo, specs[1:]), specs[1:])
        for group in (specs, specs[:1]):
            with self.assertRaises(ValueError):
                native_deploy.racket_targets(repo, group)
        for action in ("deploy-1505", "deploy-1461,vc", "deploy-1461 ", "1461", ""):
            with self.assertRaises(ValueError):
                native_deploy.publish(repo, action, self.entries.get, self.fail)
        self.root.rename(self.root.with_name("1458"))
        with self.assertRaisesRegex(ValueError, "another slot"):
            native_deploy.publish(repo, "deploy-1458", self.entries.get, self.fail)

    def test_require_correct_competition_membership_before_sending(self):
        repo = self.prepare_deploy()
        row = next(iter(self.entries.values()))["results"][0]
        for key, bad in [("active", False), ("bot", 1461), ("competition", 37)]:
            previous = row[key]
            row[key] = bad
            with self.assertRaises(ValueError):
                native_deploy.publish(repo, "deploy-1461", self.entries.get, self.fail)
            row[key] = previous
        self.bots[0]["id"] = 999
        with self.assertRaises(ValueError):
            native_deploy.publish(repo, "deploy-1461", self.entries.get, self.fail)

    def test_reject_stale_roster_and_detect_other_reupload(self):
        repo = self.prepare_deploy()
        self.bots[0]["bot_zip_md5hash"] = "f" * 32
        with self.assertRaises(ValueError):
            native_deploy.publish(repo, "deploy-1461", self.entries.get, self.fail)
        self.bots[0]["bot_zip_md5hash"] = self.before[self.bots[0]["name"]]

        def upload(bot_id, path):
            next(b for b in self.bots if b["id"] == bot_id)["bot_zip_md5hash"] = (
                self.digests(path)["md5"]
            )
            self.bots[0]["bot_zip_updated"] = "different"

        with self.assertRaisesRegex(ValueError, "Unexpected live roster"):
            native_deploy.publish(repo, "deploy-1461", self.entries.get, upload)

    def test_rollout_and_rollback_change_only_one_slot(self):
        post = self.before | {self.name: self.plan["native"]["md5"]}
        self.assertEqual(expected_hashes(self.root), post)
        self.assertEqual(expected_hashes(self.root, rollback=True), self.before)
        self.assertEqual(
            verify_plan(self.root, self.before), (self.bot_id, self.name, self.native)
        )
        self.assertEqual(
            verify_plan(self.root, post, rollback=True),
            (self.bot_id, self.name, self.rollback),
        )
        with self.assertRaisesRegex(ValueError, self.name):
            verify_plan(self.root, post)
        with self.assertRaisesRegex(ValueError, self.name):
            verify_plan(self.root, self.before, rollback=True)

    def test_requires_complete_matching_live_roster(self):
        with self.assertRaisesRegex(ValueError, "all 12"):
            verify_plan(self.root, {self.name: self.before[self.name]})
        unrelated = "Mothman-P2"
        with self.assertRaisesRegex(ValueError, unrelated):
            verify_plan(self.root, self.before | {unrelated: "f" * 32})

    def test_exact_target_and_archive_pair(self):
        self.plan["bot_id"] = 1508
        self.write_plan()
        with self.assertRaisesRegex(ValueError, "exact v1 bot ID"):
            verify_plan(self.root, self.before)
        self.plan["bot_id"] = 1458
        self.write_plan()
        with self.assertRaisesRegex(ValueError, "name does not match"):
            verify_plan(self.root, self.before)
        self.plan["bot_id"] = self.bot_id
        self.write_plan()
        (self.native.parent / "Mothman-X2.zip").touch()
        with self.assertRaisesRegex(ValueError, "single native archive"):
            verify_plan(self.root, self.before)

    def test_rejects_changed_archive_and_incorrect_rollback_digest(self):
        self.plan["rollback"]["md5"] = "f" * 32
        self.write_plan()
        with self.assertRaisesRegex(ValueError, "rollback archive MD5 mismatch"):
            expected_hashes(self.root)
        self.plan["rollback"] = self.digests(self.rollback)
        self.before[self.name] = "e" * 32
        self.write_plan()
        with self.assertRaisesRegex(ValueError, "baseline"):
            verify_plan(self.root, self.before)
        self.native.write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "native archive SHA256 mismatch"):
            verify_plan(self.root, self.before)

    def test_config_manifest_and_archive_role_must_match(self):
        for args, error in (
            ({"config": {"BotName": "Mothman-X2"}}, "config"),
            ({"manifest": {"ladder_bot_id": 1508}}, "manifest"),
            ({"manifest": {"race": "Terran"}}, "manifest"),
        ):
            with self.subTest(args=args):
                self.write_archive(self.native, native=True, **args)
                self.plan["native"] = self.digests(self.native)
                self.write_plan()
                with self.assertRaisesRegex(ValueError, error):
                    verify_plan(self.root, self.before)
        self.write_archive(self.native, native=True)
        self.write_archive(self.rollback, native=True)
        self.plan["native"] = self.digests(self.native)
        self.plan["rollback"] = self.digests(self.rollback)
        self.write_plan()
        with self.assertRaisesRegex(ValueError, "Racket rollback"):
            verify_plan(self.root, self.before)


if __name__ == "__main__":
    unittest.main()
