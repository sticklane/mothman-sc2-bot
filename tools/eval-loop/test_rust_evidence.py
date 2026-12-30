import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import MagicMock, patch

from native_opening import sha256
from rust_evidence import ARMS, STARTS, check_game, verify


class RustEvidenceTests(unittest.TestCase):
    def setUp(self):
        workspace = TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        root = Path(workspace.name)
        self.folder = root / "release"
        self.folder.mkdir()
        self.name = "Mothman-P"
        self.runs = [root / str(index) for index in range(len(STARTS))]
        self.level = root / "level.SC2Map"
        self.level.write_bytes(b"map")
        self.executable = root / "binary"
        self.executable.write_bytes(b"executable")
        self.binary = sha256(self.executable)
        self.pins = {
            "source": "a" * 40,
            **{side: {self.name: {"sha256": side}} for side in ARMS},
        }
        self.manifest = {
            "matchplay_sha256": self.binary,
            "race": "Protoss",
            "policy": {"gas": True},
            "caps": {"apm": 540, "epm": 260, "burst_apm": 900},
        }
        self.write(self.folder / "plan.json", self.pins)
        for index, run in enumerate(self.runs):
            (run / self.name).mkdir(parents=True)
            (run / self.binary).write_bytes(self.executable.read_bytes())
            self.write(run / "pins.json", self.pins)
            self.write(run / "job.json", {"number": index})
            for side in ARMS:
                self.write(run / self.name / f"{side}.json", {})

    @staticmethod
    def write(path, value):
        path.write_text(json.dumps(value))

    def test_every_profile_requires_all_three_openings_and_matching_pins(self):
        manifests = {(self.name, side): self.manifest for side in ARMS}
        with (
            patch("rust_evidence.package_manifests", return_value=manifests),
            patch("rust_evidence.RUST", {self.name: 1}),
            patch("rust_evidence.resolve_map", return_value=self.level),
            patch("rust_evidence.check_game") as check,
            patch("rust_evidence.compare_pair") as compare,
            patch(
                "rust_evidence.pair_summary",
                side_effect=lambda _: {
                    "first_changed_order": None,
                    **{side: {} for side in ARMS},
                },
            ),
            patch("rust_evidence.select"),
        ):
            compare.return_value = {
                arm: {"apm": {"accepted_unit_orders_per_minute": 1}}
                for arm in ("before", "after")
            }
            verified = verify(self.folder, self.runs[::-1])
            self.assertEqual(verified["pair_count"], 3)
            self.assertEqual(verified["plan_sha256"], sha256(self.folder / "plan.json"))
            self.assertEqual(check.call_count, 6)
            self.assertEqual(compare.call_count, 3)
            with self.assertRaisesRegex(ValueError, "Missing scheduled"):
                verify(self.folder, self.runs[:2])
            with self.assertRaisesRegex(ValueError, "duplicate"):
                verify(self.folder, [*self.runs[:2], self.runs[0]])
            self.write(self.runs[2] / "pins.json", {"source": self.pins["source"]})
            with self.assertRaisesRegex(ValueError, "different release pins"):
                verify(self.folder, self.runs)

    def test_game_report_must_describe_the_actual_package_and_fixture(self):
        level, opponent, seed = STARTS[0]
        fixture = (level, sha256(self.level), opponent, seed)
        path = self.runs[0] / self.name / "candidate.json"
        game = {
            "archive_sha256": "candidate",
            "binary_sha256": self.binary,
            "requested": "Protoss",
            "race": "Protoss",
            "caps": [540, 260, 900],
            "player_id": 1,
            "map": level,
            "map_sha256": sha256(self.level),
            "opponent": opponent,
            "opponent_requested": opponent,
            "seed": seed,
            "difficulty": 3,
            "loop_limit": 8064,
            "end_tick": 8064,
            "result": "Limit",
            "gas": True,
            "replay_path": str(path.with_suffix(".SC2Replay")),
        }
        self.write(path, game)
        with patch("rust_evidence._streams") as streams:
            archive, _, protocol = streams.return_value.__enter__.return_value = (
                MagicMock(),
                {},
                MagicMock(),
            )
            archive.read_file.return_value = b"init"
            description = {"m_mapFileName": level.encode()}
            protocol.decode_replay_initdata.return_value = {
                "m_syncLobbyState": {
                    "m_gameDescription": description,
                    "m_lobbyState": {
                        "m_slots": [
                            {"m_control": 2, "m_userId": 0},
                            {"m_control": 3, "m_difficulty": 3},
                        ]
                    },
                }
            }
            protocol.decode_replay_game_events.return_value = [
                {"_event": "NNet.Game.SCmdEvent", "_userid": {"m_userId": 0}}
            ]
            check_game(path, fixture, self.manifest, "candidate")
            protocol.decode_replay_game_events.return_value = []
            with self.assertRaisesRegex(ValueError, "replay lacks orders"):
                check_game(path, fixture, self.manifest, "candidate")
            description["m_mapFileName"] = b"wrong map"
            with self.assertRaisesRegex(ValueError, "replay map"):
                check_game(path, fixture, self.manifest, "candidate")
        for field, invalid in (
            ("archive_sha256", "previous"),
            ("binary_sha256", "wrong"),
            ("seed", seed + 1),
            ("gas", False),
            ("end_tick", 8048),
            ("replay_path", str(path.parent / "previous.SC2Replay")),
        ):
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.write(path, {**game, field: invalid})
                check_game(path, fixture, self.manifest, "candidate")

    def test_migration_certifies_candidate_for_racket_and_rush_to_timing_cutover(self):
        for transition, expected_prev in (
            ("racket", {"archive_sha256": "previous", "migrated_from_racket": True}),
            (
                "rush-goal",
                {"archive_sha256": "previous", "migrated_from_profile": "rush-goal"},
            ),
        ):
            with self.subTest(transition=transition):
                manifests = {
                    (self.name, "previous"): {"transition": transition},
                    (self.name, "candidate"): self.manifest,
                }
                with (
                    patch("rust_evidence.package_manifests", return_value=manifests),
                    patch("rust_evidence.RUST", {self.name: 1604}),
                    patch("rust_evidence.resolve_map", return_value=self.level),
                    patch("rust_evidence.check_game") as check,
                    patch("rust_evidence.compare_pair") as compare,
                    patch(
                        "rust_evidence.pair_summary",
                        side_effect=lambda _: {
                            "first_changed_order": None,
                            "metrics": {
                                "accepted_unit_orders_per_minute": {
                                    "previous": 1.0,
                                    "candidate": 2.0,
                                    "delta": 1.0,
                                }
                            },
                            **{side: {} for side in ARMS},
                        },
                    ),
                    patch("rust_evidence.select"),
                ):
                    compare.return_value = {
                        arm: {"apm": {"accepted_unit_orders_per_minute": 2.0}}
                        for arm in ("before", "after")
                    }
                    verified = verify(self.folder, self.runs)
                self.assertEqual(verified["pair_count"], 3)
                self.assertEqual(check.call_count, 3)
                pair = verified["profiles"][self.name]["pairs"][0]
                self.assertTrue(pair["migration"])
                self.assertEqual(pair["previous"], expected_prev)
                self.assertEqual(pair["candidate"]["archive_sha256"], "candidate")
                self.assertIsNone(
                    pair["metrics"]["accepted_unit_orders_per_minute"]["previous"]
                )
