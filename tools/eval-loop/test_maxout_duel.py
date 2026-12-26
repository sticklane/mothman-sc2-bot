import json
import subprocess
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from maxout_duel import CAPS, run, validate
from native_duel import RUN_DUEL
from native_opening import SC2, sha256

BOOK = "TvZ-REAPER-FE-111-BIO-TANK"
POLICY = {"gas": True, "expand": True, "support_tech": True, "wait_for_support": True}


def reports():
    return (
        {
            "mode": "host",
            "seed": 789,
            "requested": "Random",
            "race": "Terran",
            "caps": list(CAPS),
            "maxout": True,
            "loop_limit": 2048,
            "result": "Maxed",
            "end_tick": 1792,
            "checkpoints": [{"tick": 1792, "used": 200, "cap": 200, "enemy": 0}],
            "stats": {},
        },
        {"mode": "idle", "requested": "Zerg", "actions": 0, "end_tick": 1796},
    )


def lines(host, guest):
    return "\n".join(map(json.dumps, (host, guest))) + "\n"


class ValidateTests(unittest.TestCase):
    def validate(self, host, guest):
        return validate(lines(host, guest), 789, "Random", "Zerg", 2048)

    def test_accepts_resolved_race_and_different_guest_end(self):
        host, guest = reports()
        self.assertEqual(self.validate(host, guest), {"host": host, "guest": guest})

    def test_named_book_requires_exact_metadata_and_a_pinned_matchup(self):
        host, guest = reports()
        host.update(requested="Terran", opponent_requested="Zerg", play_book=BOOK)
        self.assertEqual(
            validate(lines(host, guest), 789, "Terran", "Zerg", 2048, play_book=BOOK),
            {"host": host, "guest": guest},
        )
        with self.assertRaisesRegex(ValueError, "unexpected maxout macro book"):
            validate(lines(host, guest), 789, "Terran", "Zerg", 2048)
        for change in (
            {"play_book": None},
            {"play_book": BOOK.lower()},
            {"opponent_requested": "Protoss"},
            {"requested": "Random"},
            {"race": "Zerg"},
        ):
            with self.subTest(change=change), self.assertRaises(ValueError):
                validate(
                    lines(host | change, guest),
                    789,
                    "Terran",
                    "Zerg",
                    2048,
                    play_book=BOOK,
                )

    def test_limit_is_a_valid_outcome_only_at_the_requested_tick(self):
        host, guest = reports()
        host.update(
            result="Limit",
            end_tick=2048,
            checkpoints=[{"tick": 2048, "used": 160, "cap": 200, "enemy": 0}],
        )
        guest["end_tick"] = 2048
        self.assertEqual(self.validate(host, guest)["host"]["result"], "Limit")
        host["end_tick"] = 2044
        with self.assertRaisesRegex(ValueError, "host outcome"):
            self.validate(host, guest)

    def test_rejects_contact_and_early_disconnect(self):
        host, guest = reports()
        with self.assertRaisesRegex(ValueError, "idle guest"):
            self.validate(host, guest | {"end_tick": 4})
        host["checkpoints"][0]["enemy"] = 1
        with self.assertRaisesRegex(ValueError, "enemy contact"):
            self.validate(host, guest)

    def test_rejects_cap_only_and_non_idle_guest(self):
        host, guest = reports()
        host["checkpoints"][-1]["used"] = 199
        with self.assertRaisesRegex(ValueError, "200 used supply"):
            self.validate(host, guest)
        host["checkpoints"][-1]["used"] = 200
        guest["actions"] = 1
        with self.assertRaisesRegex(ValueError, "idle guest"):
            self.validate(host, guest)

    def test_rejects_unexpected_metadata_or_extra_output(self):
        host, guest = reports()
        for key, value in (
            ("maxout", 1),
            ("mode", "join"),
            ("seed", 790),
            ("race", "Random"),
            ("caps", [540, 260, 899]),
        ):
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.validate({**host, key: value}, guest)
        with self.assertRaisesRegex(ValueError, "one idle guest"):
            validate(lines(host, guest) + "{}\n", 789, "Random", "Zerg", 2048)


class RunTests(unittest.TestCase):
    def setUp(self):
        arena = Path(self.enterContext(TemporaryDirectory()))
        self.binary = arena / "matchplay"
        self.binary.write_bytes(b"binary")
        self.binary.chmod(0o755)
        self.sc2map = arena / "maps" / "Map.SC2Map"
        self.sc2map.parent.mkdir()
        self.sc2map.write_bytes(b"map")
        self.replay = arena / "run.SC2Replay"

    def run_fixture(self, policy=POLICY):
        return run(
            self.binary, self.sc2map, 789, "Random", "Zerg", policy, 2048, self.replay
        )

    def fake_sc2(self, command, *, report=None, **kwargs):
        mount = next(arg for arg in command if arg.endswith(":/captures:rw"))
        capture = Path(mount.removesuffix(":/captures:rw")) / "match.SC2Replay"
        capture.write_bytes(b"MPQreplay")
        return subprocess.CompletedProcess(command, 0, lines(*(report or reports())))

    @patch("maxout_duel.subprocess.run")
    def test_launches_same_binary_and_publishes_replay(self, launch):
        launch.side_effect = self.fake_sc2
        report = self.run_fixture()
        command = launch.call_args.args[0]
        self.assertEqual(
            command[command.index(RUN_DUEL) + 2 :],
            [
                SC2,
                "Map.SC2Map",
                "789",
                "Random",
                "Zerg",
                "/matchplay",
                "",
                "",
                "--maxout",
                "--caps",
                "540",
                "260",
                "900",
                "--loop-limit",
                "2048",
                "--gas",
                "--expand",
                "--support-tech",
                "--wait-for-support",
            ],
        )
        self.assertEqual(report["binary_sha256"], sha256(self.binary))
        self.assertEqual(report["map_sha256"], sha256(self.sc2map))
        self.assertEqual(report["map"], "Map.SC2Map")
        self.assertEqual(report["replay_path"], str(self.replay))
        self.assertEqual(report["replay_sha256"], sha256(self.replay))

    @patch("maxout_duel.subprocess.run")
    def test_named_book_option_follows_shared_duel_flags(self, launch):
        host, guest = reports()
        host.update(requested="Terran", opponent_requested="Zerg", play_book=BOOK)
        launch.side_effect = lambda command, **kwargs: self.fake_sc2(
            command, report=(host, guest), **kwargs
        )
        report = run(
            self.binary,
            self.sc2map,
            789,
            "Terran",
            "Zerg",
            POLICY,
            2048,
            self.replay,
            play_book=BOOK,
        )
        command = launch.call_args.args[0]
        shared = command[command.index(RUN_DUEL) + 10 :]
        self.assertEqual(shared[0], "--maxout")
        self.assertEqual(shared[-2:], ["--maxout-book", BOOK])
        self.assertEqual(report["host"]["play_book"], BOOK)

    @patch("maxout_duel.subprocess.run")
    def test_refuses_mismatched_or_rush_book_before_launch(self, launch):
        for race, policy, book in (
            ("Terran", POLICY, "TvT-DOUBLE-GAS-111-RAVEN-TANK"),
            ("Terran", POLICY | {"rush_goal": True}, BOOK),
            ("Random", POLICY, BOOK),
        ):
            with self.subTest(race=race, policy=policy), self.assertRaises(ValueError):
                run(
                    self.binary,
                    self.sc2map,
                    789,
                    race,
                    "Zerg",
                    policy,
                    2048,
                    self.replay,
                    play_book=book,
                )
        launch.assert_not_called()

    @patch("maxout_duel.subprocess.run")
    def test_does_not_publish_on_invalid_report(self, launch):
        launch.return_value = subprocess.CompletedProcess([], 0, "{}\n")
        with self.assertRaisesRegex(ValueError, "idle guest report"):
            self.run_fixture()
        self.assertFalse(self.replay.exists())

    @patch("maxout_duel.subprocess.run")
    def test_refuses_unknown_policy_or_existing_replay_before_launch(self, launch):
        with self.assertRaisesRegex(ValueError, "macro policy"):
            self.run_fixture({**POLICY, "archive": True})
        self.replay.touch()
        with self.assertRaises(FileExistsError):
            self.run_fixture()
        launch.assert_not_called()

    @patch("maxout_duel.subprocess.run")
    def test_timeout_cleans_up_the_named_container(self, launch):
        launch.side_effect = [
            subprocess.TimeoutExpired("podman", 480),
            subprocess.CompletedProcess([], 0),
        ]
        with self.assertRaises(subprocess.TimeoutExpired):
            self.run_fixture()
        command = launch.call_args_list[0].args[0]
        self.assertEqual(
            launch.call_args_list[1].args[0],
            ["podman", "rm", "--force", command[command.index("--name") + 1]],
        )
        self.assertFalse(self.replay.exists())
