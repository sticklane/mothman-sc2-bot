import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import MagicMock, patch

from native_opening import sha256
from rust_evidence import (
    ARMS,
    STARTS,
    check_game,
    check_opening_health,
    extract_opening_milestones,
    verify,
    verify_random_scouting_and_pivot,
)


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

    def test_random_opponent_check_game_and_opening_milestones(self):
        level, _, seed = STARTS[0]
        fixture = (level, sha256(self.level), "Random", seed)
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
            "opponent": "Zerg",
            "opponent_requested": "Random",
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
            protocol.decode_replay_initdata.return_value = {
                "m_syncLobbyState": {
                    "m_gameDescription": {"m_mapFileName": level.encode()},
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
            self.write(path, {**game, "opponent": "Random"})
            with self.assertRaisesRegex(ValueError, "resolved Random opponent"):
                check_game(path, fixture, self.manifest, "candidate")

        # Verify extract_opening_milestones tracks nat, g2, upgrades, and worker scout travel
        tracker_events = [
            {
                "_event": "NNet.Replay.Tracker.SUnitBornEvent",
                "_gameloop": 0,
                "m_controlPlayerId": 1,
                "m_unitTagIndex": 1,
                "m_unitTagRecycle": 1,
                "m_unitTypeName": b"Nexus",
                "m_x": 30,
                "m_y": 30,
            },
            {
                "_event": "NNet.Replay.Tracker.SUnitBornEvent",
                "_gameloop": 0,
                "m_controlPlayerId": 2,
                "m_unitTagIndex": 2,
                "m_unitTagRecycle": 1,
                "m_unitTypeName": b"Hatchery",
                "m_x": 150,
                "m_y": 150,
            },
            {
                "_event": "NNet.Replay.Tracker.SUnitBornEvent",
                "_gameloop": 0,
                "m_controlPlayerId": 1,
                "m_unitTagIndex": 10,
                "m_unitTagRecycle": 1,
                "m_unitTypeName": b"Probe",
                "m_x": 32,
                "m_y": 30,
            },
            {
                "_event": "NNet.Replay.Tracker.SUnitInitEvent",
                "_gameloop": 1900,
                "m_controlPlayerId": 1,
                "m_unitTagIndex": 20,
                "m_unitTagRecycle": 1,
                "m_unitTypeName": b"Nexus",
                "m_x": 50,
                "m_y": 30,
            },
            {
                "_event": "NNet.Replay.Tracker.SUnitInitEvent",
                "_gameloop": 1200,
                "m_controlPlayerId": 1,
                "m_unitTagIndex": 21,
                "m_unitTagRecycle": 1,
                "m_unitTypeName": b"Assimilator",
                "m_x": 28,
                "m_y": 28,
            },
            {
                "_event": "NNet.Replay.Tracker.SUnitInitEvent",
                "_gameloop": 2400,
                "m_controlPlayerId": 1,
                "m_unitTagIndex": 22,
                "m_unitTagRecycle": 1,
                "m_unitTypeName": b"Assimilator",
                "m_x": 34,
                "m_y": 28,
            },
            {
                "_event": "NNet.Replay.Tracker.SUnitInitEvent",
                "_gameloop": 2600,
                "m_controlPlayerId": 1,
                "m_unitTagIndex": 23,
                "m_unitTagRecycle": 1,
                "m_unitTypeName": b"Stargate",
                "m_x": 38,
                "m_y": 32,
            },
            {
                "_event": "NNet.Replay.Tracker.SUnitInitEvent",
                "_gameloop": 4500,
                "m_controlPlayerId": 1,
                "m_unitTagIndex": 24,
                "m_unitTagRecycle": 1,
                "m_unitTypeName": b"ShieldBattery",
                "m_x": 48,
                "m_y": 34,
            },
            {
                "_event": "NNet.Replay.Tracker.SUpgradeEvent",
                "_gameloop": 5200,
                "m_playerId": 1,
                "m_upgradeTypeName": b"WarpGateResearch",
            },
            {
                "_event": "NNet.Replay.Tracker.SUnitPositionsEvent",
                "_gameloop": 1800,
                "m_firstUnitIndex": 10,
                "m_items": [0, 80, 80],
            },
            {
                "_event": "NNet.Replay.Tracker.SUnitPositionsEvent",
                "_gameloop": 2600,
                "m_firstUnitIndex": 10,
                "m_items": [0, 142, 142],
            },
        ]
        with patch("rust_evidence._streams") as streams:
            archive, _, protocol = streams.return_value.__enter__.return_value = (
                MagicMock(),
                {},
                MagicMock(),
            )
            archive.read_file.return_value = b"tracker"
            protocol.decode_replay_tracker_events.return_value = tracker_events
            ms = extract_opening_milestones(
                path.with_suffix(".SC2Replay"),
                1,
                "Protoss",
                game={"opening_id": "PvZ-19-NEXUS-STARGATE", "enemy_race_reveal_tick": 2550},
            )
        self.assertEqual(ms["nat_tick"], 1900)
        self.assertEqual(ms["g1_tick"], 1200)
        self.assertEqual(ms["g2_tick"], 2400)
        self.assertEqual(ms["gas_by_5m"], 2)
        self.assertEqual(ms["shield_batteries_by_5m"], 1)
        self.assertEqual(ms["first_tech_building"], "Stargate")
        self.assertEqual(ms["core_upgrades"]["WarpGateResearch"], 5200)
        self.assertEqual(ms["early_worker_scout_dispatch_tick"], 1800)
        self.assertEqual(ms["early_worker_scout_contact_tick"], 2600)
        self.assertEqual(ms["opening_id"], "PvZ-19-NEXUS-STARGATE")
        self.assertEqual(ms["enemy_race_reveal_tick"], 2550)

    def test_opening_health_floors_and_random_scout_pivot_verification(self):
        good_pair = {
            "race": "Protoss",
            "opponent": "Zerg",
            "comparison_tick": 8064,
            "candidate": {"result": "Limit", "end_tick": 8064, "rejections": {"1414/41": 0}},
            "metrics": {
                "workers": {"candidate": 44},
                "supply": {"candidate": 68},
                "vespene_collected": {"candidate": 620},
                "first_army_tick": {"candidate": 2800},
            },
            "opening_milestones": {
                "our_race": "Protoss",
                "nat_tick": 2050,
                "g2_tick": 2400,
                "workers_at_5m": 42,
            },
        }
        check_opening_health("Mothman-P", good_pair, strict_pro_openings=True)

        # Defeat, worker stall, low supply, 0 gas, late army, excessive rejections, and late g2 must fail
        for desc, mutate in (
            ("defeat", lambda p: p["candidate"].update(result="Defeat")),
            ("rejections", lambda p: p["candidate"].update(rejections={"41/1": 5})),
            ("workers", lambda p: p["metrics"]["workers"].update(candidate=22)),
            ("supply", lambda p: p["metrics"]["supply"].update(candidate=30)),
            ("vespene", lambda p: p["metrics"]["vespene_collected"].update(candidate=0)),
            ("first_army", lambda p: p["metrics"]["first_army_tick"].update(candidate=7200)),
            ("late_nat", lambda p: p["opening_milestones"].update(nat_tick=3500)),
            ("late_g2", lambda p: p["opening_milestones"].update(g2_tick=6900)),
        ):
            bad = json.loads(json.dumps(good_pair))
            mutate(bad)
            with self.subTest(desc=desc), self.assertRaises(ValueError):
                check_opening_health("Mothman-P", bad, strict_pro_openings=True)

        # PvP natural at 2:45 (3696L) is valid for PvP under strict pro openings
        pvp_pair = json.loads(json.dumps(good_pair))
        pvp_pair["opponent"] = "Protoss"
        pvp_pair["opening_milestones"]["nat_tick"] = 3696
        check_opening_health("Mothman-P", pvp_pair, strict_pro_openings=True)

        # Random-opponent scouting + race-pivot verification
        rand_records = {
            "Mothman-P": [
                {
                    "opponent_requested": "Random",
                    "opponent": "Protoss",
                    "result": "Limit",
                    "accepted_unit_orders_per_minute": 140.0,
                    "opening_milestones": {
                        "opening_id": "PvP-2GATE-EXPAND",
                        "nat_tick": 3696,
                        "g2_tick": 1240,
                        "first_tech_building": "CyberneticsCore",
                        "early_worker_scout_dispatch_tick": 1400,
                        "early_worker_scout_contact_tick": 2450,
                        "worker_losses_by_3m": 0,
                    },
                },
                {
                    "opponent_requested": "Random",
                    "opponent": "Zerg",
                    "result": "Limit",
                    "accepted_unit_orders_per_minute": 152.0,
                    "opening_milestones": {
                        "opening_id": "PvZ-19-NEXUS-STARGATE",
                        "nat_tick": 1950,
                        "g2_tick": 2350,
                        "first_tech_building": "Stargate",
                        "early_worker_scout_dispatch_tick": 1420,
                        "early_worker_scout_contact_tick": 2500,
                        "worker_losses_by_3m": 0,
                    },
                },
            ]
        }
        res = verify_random_scouting_and_pivot(rand_records)
        self.assertTrue(res["passed"])
        self.assertEqual(res["profiles"]["Mothman-P"]["resolved_races"], ["Protoss", "Zerg"])

        # Missing scout dispatch or identical unpivoted openings must fail
        no_scout = json.loads(json.dumps(rand_records))
        no_scout["Mothman-P"][0]["opening_milestones"]["early_worker_scout_dispatch_tick"] = None
        with self.assertRaisesRegex(ValueError, "early worker scout dispatch"):
            verify_random_scouting_and_pivot(no_scout)

        no_pivot = json.loads(json.dumps(rand_records))
        no_pivot["Mothman-P"][1]["opening_milestones"].update(
            opening_id="PvP-2GATE-EXPAND",
            nat_tick=3696,
            g2_tick=1240,
            first_tech_building="CyberneticsCore",
        )
        with self.assertRaisesRegex(ValueError, "no opening pivot"):
            verify_random_scouting_and_pivot(no_pivot)

    def test_drone_morph_deaths_ignored_and_worker_scout_tick_fallback(self):
        """Zerg Drone-to-building morphs (m_killerPlayerId=None) are not worker losses,
        and matchplay's worker_scout_tick fills early_worker_scout_dispatch_tick when
        sparse SUnitPositionsEvent has no early samples."""
        path = self.runs[0] / self.name / "candidate.SC2Replay"
        tracker_events = [
            {
                "_event": "NNet.Replay.Tracker.SUnitBornEvent",
                "_gameloop": 0,
                "m_controlPlayerId": 1,
                "m_unitTagIndex": 1,
                "m_unitTagRecycle": 1,
                "m_unitTypeName": b"Hatchery",
                "m_x": 30,
                "m_y": 30,
            },
            *[
                {
                    "_event": "NNet.Replay.Tracker.SUnitBornEvent",
                    "_gameloop": 0,
                    "m_controlPlayerId": 1,
                    "m_unitTagIndex": 10 + i,
                    "m_unitTagRecycle": 1,
                    "m_unitTypeName": b"Drone",
                    "m_x": 32,
                    "m_y": 30,
                }
                for i in range(4)
            ],
            # 3 Zerg building morphs (m_killerPlayerId=None) -> must NOT count
            {
                "_event": "NNet.Replay.Tracker.SUnitDiedEvent",
                "_gameloop": 1900,
                "m_unitTagIndex": 10,
                "m_unitTagRecycle": 1,
                "m_killerPlayerId": None,
            },
            {
                "_event": "NNet.Replay.Tracker.SUnitDiedEvent",
                "_gameloop": 2400,
                "m_unitTagIndex": 11,
                "m_unitTagRecycle": 1,
                "m_killerPlayerId": None,
            },
            {
                "_event": "NNet.Replay.Tracker.SUnitDiedEvent",
                "_gameloop": 2900,
                "m_unitTagIndex": 12,
                "m_unitTagRecycle": 1,
                "m_killerPlayerId": None,
            },
            # 1 true enemy-killed Drone (m_killerPlayerId=2) -> MUST count
            {
                "_event": "NNet.Replay.Tracker.SUnitDiedEvent",
                "_gameloop": 3100,
                "m_unitTagIndex": 13,
                "m_unitTagRecycle": 1,
                "m_killerPlayerId": 2,
            },
        ]
        with patch("rust_evidence._streams") as streams:
            archive, _, protocol = streams.return_value.__enter__.return_value = (
                MagicMock(),
                {},
                MagicMock(),
            )
            archive.read_file.return_value = b"tracker"
            protocol.decode_replay_tracker_events.return_value = tracker_events
            ms = extract_opening_milestones(
                path,
                1,
                "Zerg",
                game={
                    "opening_id": "ZvT-16-HATCH-MACRO",
                    "worker_scout_tick": 12,
                    "enemy_race_reveal_tick": 960,
                    "enemy_race_resolved": "Terran",
                },
            )
        self.assertEqual(ms["worker_losses_by_3m"], 1)
        self.assertEqual(ms["worker_scout_tick"], 12)
        self.assertEqual(ms["early_worker_scout_dispatch_tick"], 12)
        self.assertEqual(ms["enemy_race_reveal_tick"], 960)
        self.assertEqual(ms["resolved_opponent"], "Terran")

        # verify_random_scouting_and_pivot also accepts record-level worker_scout_tick
        # and enemy_race_reveal_tick when milestone tracker fields are None
        res = verify_random_scouting_and_pivot(
            {
                "Mothman-Z": [
                    {
                        "opponent_requested": "Random",
                        "opponent": "Terran",
                        "result": "Limit",
                        "accepted_unit_orders_per_minute": 130.0,
                        "worker_scout_tick": 12,
                        "enemy_race_reveal_tick": 960,
                        "opening_milestones": {
                            "opening_id": "ZvT-16-HATCH-MACRO",
                            "early_worker_scout_dispatch_tick": None,
                            "early_worker_scout_contact_tick": None,
                            "worker_losses_by_3m": 0,
                        },
                    },
                    {
                        "opponent_requested": "Random",
                        "opponent": "Protoss",
                        "result": "Limit",
                        "accepted_unit_orders_per_minute": 135.0,
                        "opening_milestones": {
                            "opening_id": "ZvP-16-HATCH-ROACH-HYDRA",
                            "worker_scout_tick": 8,
                            "early_worker_scout_dispatch_tick": None,
                            "early_worker_scout_contact_tick": None,
                            "enemy_race_reveal_tick": 940,
                            "worker_losses_by_3m": 0,
                        },
                    },
                ]
            }
        )
        self.assertTrue(res["passed"])
        self.assertEqual(res["profiles"]["Mothman-Z"]["scout_dispatch_sec_max"], 0.5)
        self.assertEqual(res["profiles"]["Mothman-Z"]["scout_reveal_sec_max"], 42.9)
