import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch

from maxout_production import STOP, decode, tracker, window
from play_review import FPS


def event(second, kind, index, name=None, *, recycle=1, side=1, creator=None):
    row = {
        "_gameloop": round(second * FPS),
        "_event": "NNet.Replay.Tracker.SUnit" + kind + "Event",
        "m_unitTagIndex": index,
        "m_unitTagRecycle": recycle,
        "m_controlPlayerId": side,
    }
    if name is not None:
        row["m_unitTypeName"] = name.encode()
    if creator is not None:
        row["m_creatorUnitTagIndex"], row["m_creatorUnitTagRecycle"] = creator
    return row


class ProductionWindowTest(unittest.TestCase):
    def test_worker_gaps_clip_to_nonzero_window_and_keep_prior_delivery(self):
        side = tracker(
            [
                event(0, "Born", 1, "Nexus"),
                event(0, "Born", 2, "Probe"),
                event(12, "Born", 3, "Probe", creator=(1, 1)),
                event(24, "Born", 4, "Probe", creator=(1, 1)),
                event(45, "Born", 5, "Probe", creator=(1, 1)),
                event(60, "Born", 6, "Probe", creator=(1, 1)),
            ]
        )[1]
        self.assertEqual(side["births"][0], (round(12 * FPS), "Probe"))
        self.assertEqual(side["unlinked"], 0)
        result = window(side, "Protoss", 40, 60)
        self.assertEqual(result["workers"], 2)
        self.assertEqual(result["worker_gap_seconds"], 8)
        self.assertEqual(result["longest_gap_seconds"], 5)
        self.assertEqual(result["facilities"]["Nexus"]["slot_seconds"], 20)
        self.assertIsNone(result["facilities"]["Nexus"]["nominal_pct"])
        self.assertEqual(window(side, "Protoss", 45, 60)["workers"], 1)
        self.assertEqual(window(side, "Protoss", 60, 75)["worker_gap_seconds"], 3)

    def test_reactor_adds_slot_and_flying_barracks_does_not(self):
        side = tracker(
            [
                event(0, "Born", 1, "CommandCenter"),
                event(2, "Init", 2, "Barracks"),
                event(9, "Done", 2),
                event(11, "Init", 3, "BarracksReactor"),
                event(20, "Done", 3),
                event(30, "Born", 4, "Marine"),
                event(40, "TypeChange", 2, "BarracksFlying"),
                event(40, "Died", 3),
                event(50, "TypeChange", 2, "Barracks"),
            ]
        )[1]
        result = window(side, "Terran", 10, 60)["facilities"]["Barracks"]
        self.assertEqual(
            result,
            {
                "slot_seconds": 60,
                "completions": 1,
                "nominal_pct": 30,
            },
        )

    def test_warp_completion_uses_cooldown_and_cancelled_warp_gets_no_credit(self):
        side = tracker(
            [
                event(0, "Born", 1, "Nexus"),
                event(10, "Init", 2, "Gateway"),
                event(20, "Done", 2),
                event(30, "TypeChange", 2, "WarpGate"),
                event(31, "Init", 3, "Stalker"),
                event(34, "Init", 4, "Zealot"),
                event(35, "Died", 4),
                event(36, "Done", 3),
                event(40, "Born", 5, "Stalker"),
            ]
        )[1]
        self.assertEqual(
            window(side, "Protoss", 30, 35)["facilities"]["Gateway"]["completions"], 0
        )
        self.assertEqual(
            window(side, "Protoss", 20, 60)["facilities"]["Gateway"],
            {
                "slot_seconds": 40,
                "completions": 2,
                "nominal_pct": 132.5,
            },
        )

    def test_zerg_uses_larva_equivalents_and_continues_hatchery_slot_after_morph(self):
        side = tracker(
            [
                event(0, "Born", 1, "Hatchery"),
                event(0, "Born", 2, "Drone"),
                event(10, "Born", 3, "Drone"),
                event(20, "Born", 4, "Overlord"),
                event(25, "Born", 5, "Zergling"),
                event(25, "Born", 6, "Zergling"),
                event(30, "TypeChange", 1, "Lair"),
                event(35, "Born", 7, "Queen"),
                event(40, "Init", 8, "Hatchery"),
                event(50, "Died", 8),
            ]
        )[1]
        result = window(side, "Zerg", 0, 60)
        self.assertEqual(result["workers"], 1)
        self.assertEqual(result["queens"], 1)
        self.assertEqual(result["larva_per_hatch_minute"], 3)
        self.assertEqual(
            result["facilities"]["Hatchery"],
            {"slot_seconds": 60},
        )

    def test_missing_creator_and_recycled_tag_leave_gaps_unknown(self):
        for creator in (None, (1, 1)):
            with self.subTest(creator=creator):
                side = tracker(
                    [
                        event(0, "Born", 1, "Nexus"),
                        event(1, "Died", 1),
                        event(2, "Born", 1, "Nexus", recycle=2),
                        event(16, "Born", 2, "Probe", creator=creator),
                    ]
                )[1]
                self.assertEqual(side["unlinked"], 1)
                result = window(side, "Protoss", 0, 40)
                self.assertEqual(result["workers"], 1)
                self.assertEqual(result["facilities"]["Nexus"]["completions"], 1)
                self.assertIsNone(result["worker_gap_seconds"])
                self.assertIsNone(result["longest_gap_seconds"])

    def test_no_slot_for_cancelled_structure_or_time_before_completion(self):
        side = tracker(
            [
                event(10, "Init", 1, "RoboticsFacility"),
                event(15, "Died", 1),
                event(20, "Init", 2, "RoboticsFacility"),
                event(35, "Done", 2),
            ]
        )[1]
        self.assertEqual(
            window(side, "Protoss", 10, 35)["facilities"]["Robo"],
            {
                "slot_seconds": 0,
                "completions": 0,
                "nominal_pct": None,
            },
        )
        self.assertEqual(
            window(side, "Protoss", 30, 45)["facilities"]["Robo"]["slot_seconds"], 10
        )

    def test_short_replay_excluded_before_streams_are_read(self):
        archive = Mock(header={"user_data_header": {"content": b""}})
        tools = Mock(
            StdlibMPQArchive=Mock(return_value=archive),
            StdlibS2Protocol=SimpleNamespace(
                decode_replay_header=Mock(
                    return_value={
                        "m_version": {"m_baseBuild": 95299},
                        "m_elapsedGameLoops": STOP - 1,
                    }
                ),
            ),
        )
        with (
            patch("maxout_production.sha256", return_value="fixture"),
            patch("maxout_production._replay_tools", return_value=tools),
        ):
            self.assertEqual(decode("short.SC2Replay", "fixture"), (95299, {}))
        archive.read_file.assert_not_called()


class ProductionComparisonTest(unittest.TestCase):
    def test_linked_normal_deliveries_use_their_own_site_and_unit_duration(self):
        side = tracker(
            [
                event(0, "Born", 1, "Factory"),
                event(10, "Born", 2, "Factory"),
                event(25, "Born", 3, "Hellion", creator=(1, 1)),
                event(31, "Born", 4, "Hellion", creator=(2, 1)),
                event(75, "Born", 5, "SiegeTank", creator=(1, 1)),
                event(82, "Born", 6, "SiegeTank"),
            ]
        )[1]
        waits = window(side, "Terran", 30, 90)["production_gaps"]["Factory"]
        self.assertEqual([x["excess_seconds"] for x in waits], [0, 18])
        self.assertEqual(waits[-1]["from"], round(25 * FPS))

    def test_matches_split_by_season_and_frozen_model_split(self):
        from maxout_production import matched_sides, reference, typical

        row = {"matchup": "PvZ", "prefix": True, "year": 2026}
        pro = [
            {
                "sha": "a",
                "split": "validation",
                "sides": [row, {**row, "prefix": False}],
            },
            {"sha": "b", "split": "train", "sides": [row]},
            {"sha": "c", "split": "validation", "sides": [{**row, "year": 2024}]},
        ]
        cohorts = matched_sides(pro)
        self.assertEqual(len(cohorts["PvZ", "Held out 2025/26"]), 1)
        self.assertEqual(len(cohorts["PvZ", "Train 2025/26"]), 1)
        self.assertEqual(len(cohorts["PvZ", "Held out 2024"]), 1)
        self.assertEqual(typical([None, 0, 1]), "0.5 (2)")
        self.assertEqual(typical([]), "n/a")
        with self.assertRaisesRegex(ValueError, "duplicate"):
            reference([*pro, pro[0]], 1)

    def test_local_replay_identity_and_worker_counts_must_agree(self):
        from maxout_production import local_cases

        control = {
            "case": {"id": "P-v-Z"},
            "seed": 7,
            "map": "test",
            "map_sha256": "m",
            "player_id": 2,
        }
        arm = {"replay": "test", "replay_sha256": "s", "workers_completed": 26}
        case = {"controls": control, "arms": {"previous": arm, "trial": arm}}
        values = {"loop": STOP, "cases": [case]}
        side = {"matchup": "PvZ", "windows": {"5m": {"workers": 26}}}
        with patch("maxout_production.decode", return_value=(75689, {2: side})):
            self.assertEqual(
                [r["arm"] for r in local_cases(values)], ["previous", "trial"]
            )
            with self.assertRaisesRegex(ValueError, "duplicate"):
                local_cases({**values, "cases": [case, case]})
            side["matchup"] = "PvT"
            with self.assertRaisesRegex(ValueError, "wrong"):
                local_cases(values)
            side["matchup"] = "PvZ"
            arm["workers_completed"] = 25
            with self.assertRaisesRegex(ValueError, "worker count"):
                local_cases(values)

    def test_report_shows_unmatched_locals_and_excludes_unmatched_pros(self):
        from maxout_production import WINDOWS, report

        side = tracker(
            [event(0, "Born", 1, "Hatchery"), event(25, "Born", 3, "Drone")]
        )[1]
        row = {
            "matchup": "ZvT",
            "build": 91115,
            "year": 2025,
            "prefix": False,
            "windows": {k: window(side, "Zerg", *t) for k, t in WINDOWS.items()},
        }
        pro = [
            {
                "build": 91115,
                "split": "validation",
                "sides": [row, {**row, "prefix": True}],
            }
        ]
        md, html = report(pro, [{**row, "arm": "<control>"}])
        self.assertIn("| Opening matched | 0 | 1 | 0 | 0 | 0 |", md)
        self.assertIn("| Drone | 1/1 · 1.0 | 1/1 · 1.0 |", md)
        self.assertNotIn("<control>", html)
        self.assertIn("&lt;control&gt;", html)
        self.assertIn('href="#ZvT"', html)
        self.assertNotIn("Sampled local queues", html)
