import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from gas_pressure import (
    EARLY_REAPERS,
    FOUNDATION_RAIDS,
    PRODUCTION,
    REAPERS,
    compare,
    first_divergence,
    main,
    mine_exchange,
    opening_cohort,
    opening_wait,
    production_starts,
    production_wait,
    raid_outcomes,
    trial,
)


class GasPressure(unittest.TestCase):
    def test_only_interpret_changed_commands_on_matched_states(self):
        a = {"tick": 0, "digest": "seen", "commands": []}
        b = dict(a, tick=4)
        self.assertIsNone(first_divergence([a, b], [a, b]))
        c = dict(b, commands=[{"ability": 321}])
        self.assertEqual(first_divergence([a, b], [a, c]), 4)
        with self.assertRaises(ValueError):
            first_divergence([a, b], [a, dict(c, digest="different")])
        with self.assertRaises(ValueError):
            first_divergence([a, b], [a])
        with self.assertRaises(ValueError):
            first_divergence([a, b], [a, dict(b, tick=8)])

    def test_early_pressure_cannot_reuse_another_start_or_later_arrivals(self):
        for key, (seed, _) in EARLY_REAPERS.items():
            with self.assertRaises(ValueError):
                trial(None, None, None, seed + 1, early_reapers=key)
            with self.assertRaises(ValueError):
                trial(
                    None,
                    None,
                    None,
                    seed,
                    early_reapers=key,
                    reapers="incorporeal-terran",
                )

    def test_foundation_raid_starts_and_families(self):
        self.assertEqual(len(FOUNDATION_RAIDS), 96)
        self.assertEqual(
            {settings[0] for settings in FOUNDATION_RAIDS.values()},
            {5229465, 5233356, 5228800, 5232149, 5233450, 5232806, 5233444, 5232998},
        )
        name = "leylines-blind-zerg"
        with self.assertRaisesRegex(ValueError, "Wrong start"):
            trial(None, None, None, 5229465, foundation_raids=name)
        with self.assertRaisesRegex(ValueError, "one drill family"):
            trial(
                None,
                None,
                None,
                5232806,
                foundation_raids=name,
                early_reapers="incorporeal",
            )

    def test_foundation_raid_cli_matches_simultaneous_waves_across_arms(self):
        def match(binary, level, race, seed, caps, opponent, difficulty, limit, **kw):
            return {
                "binary_sha256": str(binary),
                "map_sha256": str(level),
                "replay_sha256": "recorded",
                "race": race,
                "seed": seed,
                "caps": caps,
                "opponent": opponent,
                "difficulty": difficulty,
                "loop_limit": limit,
                "gas": kw["gas"],
                "expand": kw["expand"],
                "support_tech": {},
                "wait_for_support": kw["wait_for_support"],
                "siege": {"waves": kw["waves"]},
                "study": {"start": kw["study_from"]},
            }

        name = "incorporeal-5232998-simultaneous-protoss"
        waves = [
            {"tick": 2608, "kind": 49, "count": 2, "dx": 30, "dy": -8, "ally": False},
            {"tick": 2608, "kind": 49, "count": 1, "dx": 5, "dy": 2, "ally": False},
        ]
        with (
            TemporaryDirectory() as folder,
            patch(
                "sys.argv",
                ["gas_pressure", "old", "new", folder, "--foundation-raids", name],
            ),
            patch("gas_pressure.release_caps", return_value=[50]),
            patch("gas_pressure.resolve_map", side_effect=lambda _, name: Path(name)),
            patch("gas_pressure.sha256", side_effect=str),
            patch("gas_pressure.run_match", side_effect=match) as run,
            patch(
                "gas_pressure.compare", return_value={"baseline": {}, "candidate": {}}
            ) as compare_arms,
            redirect_stdout(StringIO()) as output,
        ):
            main()
            self.assertEqual(run.call_count, 2)
            for arm, binary, call in zip(
                ("baseline", "candidate"), ("old", "new"), run.call_args_list
            ):
                self.assertEqual(
                    call.args,
                    (
                        Path(binary),
                        Path("IncorporealAIE_v4.SC2Map"),
                        "Protoss",
                        5232998,
                        [50],
                        "Terran",
                        3,
                        5040,
                    ),
                )
                self.assertEqual(call.kwargs["waves"], waves)
                self.assertEqual(call.kwargs["study_from"], 4)
                self.assertEqual(
                    call.kwargs["replay"],
                    Path(folder)
                    / arm
                    / "foundation_raids"
                    / name
                    / "5232998.SC2Replay",
                )
            self.assertEqual(compare_arms.call_args.kwargs["raid_ticks"], (5040,))
            left, right = compare_arms.call_args.args
            self.assertEqual({**left, "binary_sha256": "new"}, right)
            self.assertIn(f'"foundation_raids": "{name}"', output.getvalue())

    def test_raid_checkpoints_censor_later_completion_and_kills(self):
        game = {
            "end": 12,
            "kills": [(8, 1, "Marine", 0, 0, 0, False), (12, 2, "SCV", 1, 2, 0, False)],
        }
        match = {
            "end_tick": 12,
            "loop_limit": 12,
            "result": "Limit",
            "player_id": 1,
            "stats": {"expansion_complete": 12},
            "study": {
                "start": 4,
                "frames": [
                    {"tick": i, "digest": "a", "units": [], "commands": []}
                    for i in range(0, 16, 4)
                ],
            },
            "checkpoints": [{"tick": i, "workers": 18, "used": 22} for i in (8, 12)],
        }
        first, last = raid_outcomes(match, game, (8, 12))
        self.assertIsNone(first["expansion_complete"])
        self.assertEqual(first["enemy"]["worker_losses"], 0)
        self.assertEqual(first["estimated_net_trade"], -50)
        self.assertEqual(last["expansion_complete"], 12)
        self.assertEqual(last["enemy"]["worker_losses"], 1)
        self.assertEqual(last["estimated_net_trade"], 0)
        with self.assertRaisesRegex(ValueError, "Missing raid checkpoint"):
            raid_outcomes(match, game, (4,))
        with self.assertRaisesRegex(ValueError, "requires a foundation raid"):
            trial(None, None, None, 5229465, follow_through=True)

    def test_reaper_openings_and_idle_evidence(self):
        self.assertEqual(len(REAPERS), 6)
        for key, (seed, _) in REAPERS.items():
            with self.assertRaisesRegex(ValueError, "Wrong start"):
                trial(None, None, None, seed + 1, reapers=key)

        def frame(t, source, code):
            return {"tick": t, "commands": [{"source": source, "code": code}]}

        frames = [
            frame(0, 1, 1),
            frame(4, 1, 41),
            frame(8, None, 1),
            frame(12, 1, 1),
            frame(60, 1, 1),
        ]
        frames[2].update(bank=105, first_gas="blocked_by_incomplete_production_site")
        result = opening_wait({"study": {"frames": frames}, "stats": {}}, 60)
        self.assertEqual(result["first_funded_gas_block"], {"tick": 8, "minerals": 105})
        self.assertEqual(result["max_gap_between_purchases"], 12)
        self.assertEqual(result["accepted_purchase_frames"], 2)

    def test_pressure_plans_guard_against_wrong_replays(self):
        for name, (seed, count, times) in PRODUCTION.items():
            self.assertTrue(all(t % 4 == 0 and 2800 <= t < 13440 for t in times))
            self.assertLessEqual(len(times) * count, 256)
            with self.assertRaisesRegex(ValueError, "Wrong start"):
                trial(None, None, None, seed + 1, production=name)
            with self.assertRaisesRegex(ValueError, "one drill family"):
                trial(None, None, None, seed, production=name, mines="one")

    def test_measure_wait_only_for_continuous_requests(self):
        def denied(tick):
            return {
                "tick": tick,
                "commands": [],
                "omissions": [
                    {
                        "tag": 9,
                        "source": 1,
                        "ability": 10,
                        "reason": "Budget { epm: true }",
                    }
                ],
            }

        final = {
            "tick": 28,
            "commands": [{"tags": [9], "source": 1, "code": 1, "ability": 10}],
        }
        self.assertEqual(
            production_wait([denied(4), denied(20), denied(24), final]),
            {"blocked_frames": 3, "longest_completed_wait": (8, 20, 28, 9, 10)},
        )
        final["commands"][0]["code"] = 3
        self.assertIsNone(
            production_wait([denied(24), final])["longest_completed_wait"]
        )

    def test_opening_cohort_reports_birth_kind_and_censors_later_events(self):
        def worker_order(tick, code=1):
            return {
                "tick": tick,
                "commands": [{"ability": 524, "source": 1, "code": code}],
            }

        match = {
            "race": "Terran",
            "player_id": 1,
            "end_tick": 3600,
            "stats": {"expansion_order": 2008, "expansion_complete": 3700},
            "study": {
                "frames": [
                    worker_order(900),
                    worker_order(1188),
                    worker_order(1460, 44),
                    worker_order(2008),
                ]
            },
            "checkpoints": [{"tick": 2688, "workers": 18, "hidden_workers": 1}],
        }
        game = {
            "end": 3600,
            "buildings": [
                [0, 1, "CommandCenter", 1, 1, 0, None],
                [955, 1, "Barracks", 2, 2, 2008, None],
                [2050, 2, "Nexus", 3, 3, 2300, None],
                [2180, 1, "CommandCenter", 1, 3, 3388, None],
            ],
            "born": [
                [1100, 1, "SCV", 1, 1, 1],
                [1650, 2, "SCV", 1, 1, 2],
                [2100, 1, "SCV", 2, 2, 3],
                [2416, 1, "Marine", 2, 2, 4],
                [2500, 1, "Marine", None, None, 4],
                [2780, 1, "Reaper", 2, 2, 5],
                [3250, 1, "Marine", 2, 2, 6],
            ],
        }
        result = opening_cohort(match, game, 3270)
        self.assertEqual(
            result,
            {
                "first_production": {
                    "kind": "Barracks",
                    "start": 955,
                    "complete": 2008,
                    "lost": None,
                },
                "workers_during_construction": {
                    "order_ticks": [1188],
                    "birth_ticks": [1100],
                },
                "first_fighters": [
                    {"kind": "Marine", "tick": 2416},
                    {"kind": "Reaper", "tick": 2780},
                    {"kind": "Marine", "tick": 3250},
                ],
                "workers_at_2m": {"visible": 18, "hidden": 1},
                "expansion_order": 2008,
                "expansion_complete": None,
            },
        )
        short = opening_cohort(match, game, 1200)
        self.assertIsNone(short["first_production"]["complete"])
        self.assertEqual(short["first_fighters"], [])
        self.assertIsNone(short["workers_at_2m"])
        self.assertIsNone(short["expansion_order"])
        self.assertEqual(opening_cohort(match, game, 3500)["expansion_complete"], 3388)

    def test_opening_cohort_does_not_extend_destroyed_first_foundation(self):
        match = {
            "race": "Zerg",
            "player_id": 1,
            "end_tick": 2600,
            "stats": {},
            "checkpoints": [],
            "study": {"frames": []},
        }
        game = {
            "end": 2600,
            "buildings": [
                [780, 1, "SpawningPool", 1, 1, None, 1344],
                [1420, 1, "SpawningPool", 2, 2, 2400, None],
            ],
            "born": [[1500, 1, "Drone", 1, 1, 1]],
        }
        result = opening_cohort(match, game, 2600)
        self.assertEqual(result["first_production"]["lost"], 1344)
        self.assertEqual(result["workers_during_construction"]["birth_ticks"], [])

    def test_construction_cutoff_preserves_pending_sites(self):
        g = {
            "buildings": [
                [0, 1, "CommandCenter", 1, 1, 0, None],
                [60, 1, "Barracks", 1, 1, 150, None],
                [70, 1, "Refinery", 2, 2, None, 100],
                [80, 2, "Factory", 1, 1, 90, None],
                [101, 1, "Starport", 1, 1, 120, None],
            ]
        }
        self.assertEqual(
            production_starts(g, 1, 100),
            [[0, "CommandCenter", 0], [60, "Barracks", None], [70, "Refinery", None]],
        )

    def test_match_settings_and_common_tick(self):
        a = {
            "binary_sha256": "a",
            "siege": {"waves": [{"tick": 320}]},
            "player_id": 1,
            "seed": 1,
            "study": {"frames": []},
            "result": "Limit",
            "stats": {"peak_gas_workers": 3, "rejected": {}, "delayed_errors": {}},
        }
        b = dict(a, binary_sha256="b")
        with self.assertRaises(ValueError):
            compare(a, a)
        with self.assertRaises(ValueError):
            compare(a, dict(b, siege={"waves": [{"tick": 340}]}))
        game = {
            "map": "Test",
            "patch": "a",
            "build": 42,
            "bases": {},
            "end": 800,
            "buildings": [
                [0, 1, "CommandCenter", 5, 5, 0, 440],
                [90, 1, "Barracks", 7, 5, None, 410],
                [0, 2, "Nexus", 1, 2, 0, 340],
                [20, 1, "Refinery", 4, 3, 200, 300],
                [20, 1, "Refinery", 7, 2, 200, 520],
                [20, 1, "Refinery", 7, 8, 200, None],
            ],
            "kills": [[520, 1, "Drone", 1, 1, "Marine", False]],
        }

        def sample(n):
            return {"used": n, "cap": n, "minerals": n, "army": n}

        camera = {"ability": None, "code": 1}
        pylon = {"ability": 881, "code": 1}
        b["study"] = {"frames": [{"tick": 440, "commands": [camera, pylon]}]}
        with (
            patch("gas_pressure.replay", return_value=game),
            patch(
                "gas_pressure.tracker",
                side_effect=[
                    {160: sample(100), 480: sample(200), 640: sample(120)},
                    {160: sample(110), 480: sample(115), 800: sample(140)},
                ],
            ),
        ):
            result = compare(a, b)
            self.assertEqual(result["candidate"]["workers_lost_since_wave"], 0)
            self.assertEqual(
                result["candidate"]["structures_lost_since_wave"],
                [[440, "CommandCenter"]],
            )
            self.assertFalse(result["candidate"]["enemy_structure_kills_since_wave"])
            game["kills"].extend(
                [
                    [240, 1, "Drone", 1, 1, "Marine", False],
                    [440, 1, "Drone", 1, 1, "Marine", False],
                ]
            )
        with (
            patch("gas_pressure.replay", return_value=game),
            patch(
                "gas_pressure.tracker",
                return_value={160: sample(100), 480: sample(110)},
            ),
        ):
            clipped = compare(a, b)["candidate"]
            self.assertEqual(clipped["workers_lost_since_wave"], 1)
            self.assertEqual(clipped["workers_lost_through_sample"], 2)
        self.assertEqual(result["ticks"], [160, 480])
        self.assertEqual(result["candidate"]["after"], sample(115))
        self.assertEqual(
            result["first_changed_commands"], (None, dict(pylon, tick=440))
        )
        self.assertEqual(result["spending_ticks"], [160, 480])
        self.assertEqual(result["baseline"]["spending"]["capped"], 1)
        self.assertEqual(result["candidate"]["spending"]["capped"], 2)
        self.assertEqual(result["candidate"]["spending"]["mean_army"], 112.5)
        self.assertEqual(result["baseline"]["workers_lost_through_sample"], 0)

    def test_mine_exchange_is_local_and_uses_the_common_end(self):
        mine = "WidowMineBurrowed"
        kills = [
            [99, 1, "Probe", 0, 0, mine],
            [100, 1, "Probe", 0, 0, mine],
            [324, 1, "Probe", 0, 1, mine],
            [325, 1, "Probe", 0, 2, mine],
            [326, 1, "Probe", 30, 0, mine],
            [327, 1, "Probe", 0, 0, "Marine"],
            [328, 2, "SCV", 0, 0, mine],
            [330, 2, mine, 0, 0, "Stalker"],
            [331, 2, mine, 0, 0, "Probe"],
        ]
        self.assertEqual(
            mine_exchange({"kills": kills}, 1, (0, 0), 100, 330),
            {
                "worker_loss_offsets": [0, 224, 225],
                "after_ten_seconds": 1,
                "mines_cleared": [[230, "Stalker"]],
            },
        )
