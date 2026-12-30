import json
import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import patch

from native_match import SC2_HOME, main, run_match


class NativeMatch(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.arena = Path(temp.name)
        maps = self.arena / "maps"
        maps.mkdir()
        self.map = maps / "Alternate Map.SC2Map"
        self.map.write_bytes(b"test map")
        self.binary = Path(sys.executable).resolve()
        self.expected = {
            "requested": "Random",
            "race": "Zerg",
            "opponent": "Random",
            "difficulty": 10,
            "seed": 790,
            "loop_limit": 256,
            "end_tick": 256,
            "result": "Limit",
            "counterattack": False,
            "workers": 17,
        }

    def arguments(self):
        return self.binary, self.map, "Random", 790, [540, 260, 900], "Random", 10, 256

    def response(self, **changes):
        return SimpleNamespace(stdout=json.dumps({**self.expected, **changes}))

    def test_mounts_hashes_and_exact_binary_arguments(self):
        with patch(
            "native_match.subprocess.run", return_value=self.response()
        ) as launch:
            report = run_match(*self.arguments())
        command = launch.call_args.args[0]
        self.assertEqual(
            command[-10:],
            [
                "5001",
                self.map.name,
                "Random",
                "790",
                "540",
                "260",
                "900",
                "Random",
                "10",
                "256",
            ],
        )
        self.assertEqual(command[command.index("--network") + 1], "none")
        self.assertIn("--pull=never", command)
        self.assertEqual(
            [x for x in command if x.endswith(":ro")],
            [
                f"{self.binary}:/matchplay:ro",
                f"{self.map}:{SC2_HOME}/Maps/{self.map.name}:ro",
            ],
        )
        self.assertIn('/matchplay "$@"', command[command.index("-c") + 1])
        self.assertEqual(report["map"], self.map.name)
        self.assertEqual(len(report["map_sha256"]), 64)
        self.assertEqual(len(report["binary_sha256"]), 64)
        self.assertEqual(report["workers"], 17)

    def test_gas_choice_is_explicit_and_checked(self):
        with patch(
            "native_match.subprocess.run", return_value=self.response(gas=True)
        ) as launch:
            run_match(*self.arguments(), gas=True)
            self.assertEqual(launch.call_args.args[0][-1], "--gas")
            with self.assertRaises(ValueError):
                run_match(*self.arguments())
        with (
            patch("native_match.subprocess.run", return_value=self.response()),
            self.assertRaises(ValueError),
        ):
            run_match(*self.arguments(), gas=True)

    def test_rush_profile_requires_sole_control_and_receipt(self):
        args = self.arguments()
        for flags in ({"twelve_pool": True}, {"guard_expansion": True, "expand": True}):
            with self.assertRaises(ValueError):
                run_match(*args, rush_goal=True, **flags)
        with patch("native_match.subprocess.run") as launch:
            launch.return_value = self.response(rush_goal=True)
            run_match(*args, rush_goal=True)
            self.assertIn("--rush-goal", launch.call_args.args[0])
            with self.assertRaises(ValueError):
                run_match(*args)
            launch.return_value = self.response()
            with self.assertRaises(ValueError):
                run_match(*args, rush_goal=True)

    def test_playstyle_flags_macro_greed_timing_attack_and_auto_opening(self):
        args = self.arguments()
        for bad in (
            {"rush_goal": True, "macro_greed": True},
            {"rush_goal": True, "timing_attack": True},
            {"macro_greed": True, "timing_attack": True},
            {"gas": True, "expand": True, "macro_greed": True, "auto_opening": True},
            {"gas": True, "expand": True, "timing_attack": True, "auto_opening": True},
            {"gas": True, "expand": True, "auto_opening": True, "wait_for_support": True},
        ):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                run_match(*args, **bad)
        with patch("native_match.subprocess.run") as launch:
            launch.return_value = self.response(
                gas=True, expand=True, macro_greed=True, timing_attack=False
            )
            run_match(*args, gas=True, expand=True, macro_greed=True)
            self.assertIn("--macro-greed", launch.call_args.args[0])

            launch.return_value = self.response(
                gas=True,
                expand=True,
                support_tech={},
                wait_for_support=True,
                timing_attack=True,
                macro_greed=False,
            )
            run_match(
                *args,
                gas=True,
                expand=True,
                support_tech=True,
                wait_for_support=True,
                timing_attack=True,
            )
            cmd = launch.call_args.args[0]
            self.assertIn("--timing-attack", cmd)
            self.assertIn("--wait-for-support", cmd)

            # Auto opening tolerates dynamic twelve_pool=True on Zerg roll
            launch.return_value = self.response(
                gas=True,
                expand=True,
                auto_opening=True,
                twelve_pool=True,
            )
            run_match(
                *args,
                gas=True,
                expand=True,
                auto_opening=True,
            )
            self.assertIn("--auto-opening", launch.call_args.args[0])

    def test_batch_waves_requires_explicit_build_and_matching_report(self):
        args = list(self.arguments())
        args[2], args[5] = "Zerg", "Protoss"
        flags = {"gas": True, "expand": True, "twelve_pool": True, "batch_waves": True}
        with self.assertRaisesRegex(ValueError, "batching"):
            run_match(*args, batch_waves=True)
        reply = self.response(requested="Zerg", opponent="Protoss", **flags)
        with patch("native_match.subprocess.run", return_value=reply) as launch:
            run_match(*args, **flags)
            self.assertEqual(
                launch.call_args.args[0][-2:], ["--twelve-pool", "--batch-waves"]
            )
            with self.assertRaises(ValueError):
                run_match(*args, **(flags | {"batch_waves": False}))

    def test_mineral_support_is_opt_in_and_reported_as_true(self):
        with patch("native_match.subprocess.run") as launch:
            launch.return_value = self.response()
            report = run_match(*self.arguments())
            self.assertNotIn("mineral_support", report)
            self.assertNotIn("--mineral-support", launch.call_args.args[0])

            with self.assertRaisesRegex(ValueError, "requested settings"):
                run_match(*self.arguments(), mineral_support=True)
            launch.return_value = self.response(mineral_support=True)
            report = run_match(*self.arguments(), mineral_support=True)
            self.assertIs(report["mineral_support"], True)
            self.assertEqual(launch.call_args.args[0][-1], "--mineral-support")
            with self.assertRaisesRegex(ValueError, "unexpected mineral_support"):
                run_match(*self.arguments())

            launch.return_value = self.response(mineral_support=False)
            with self.assertRaisesRegex(ValueError, "requested settings"):
                run_match(*self.arguments(), mineral_support=True)
            with self.assertRaisesRegex(TypeError, "boolean"):
                run_match(*self.arguments(), mineral_support=1)

    def test_departure_requires_gas_and_matching_report(self):
        with patch("native_match.subprocess.run") as launch:
            with self.assertRaisesRegex(ValueError, "standard gas"):
                run_match(*self.arguments(), wait_for_support=True)
            launch.assert_not_called()
            launch.return_value = self.response(
                gas=True, support_tech={}, wait_for_support=True
            )
            run_match(
                *self.arguments(), gas=True, support_tech=True, wait_for_support=True
            )
            self.assertEqual(
                launch.call_args.args[0][-3:],
                ["--gas", "--support-tech", "--wait-for-support"],
            )
            with self.assertRaisesRegex(ValueError, "unexpected wait_for_support"):
                run_match(*self.arguments(), gas=True, support_tech=True)
            launch.return_value = self.response(gas=True)
            with self.assertRaisesRegex(ValueError, "requested settings"):
                run_match(*self.arguments(), gas=True, wait_for_support=True)

    def test_glial_requires_a_standard_gas_trial_and_matching_report(self):
        with patch("native_match.subprocess.run") as launch:
            for options in ({}, {"gas": True, "twelve_pool": True}):
                with self.assertRaisesRegex(ValueError, "Glial requires"):
                    run_match(*self.arguments(), **options, research_glial=True)
            launch.assert_not_called()
            launch.return_value = self.response(gas=True, research_glial=True)
            run_match(*self.arguments(), gas=True, research_glial=True)
            self.assertEqual(launch.call_args.args[0][-1], "--research-glial")
            with self.assertRaisesRegex(ValueError, "unexpected research_glial"):
                run_match(*self.arguments(), gas=True)

    def test_stim_needs_support_tech_and_a_matching_local_report(self):
        with patch("native_match.subprocess.run") as launch:
            with self.assertRaisesRegex(ValueError, "support-tech"):
                run_match(*self.arguments(), gas=True, research_stim=True)
            launch.assert_not_called()
            launch.return_value = self.response(
                gas=True, support_tech={}, research_stim=True, wait_for_support=True
            )
            run_match(
                *self.arguments(),
                gas=True,
                support_tech=True,
                research_stim=True,
                wait_for_support=True,
            )
            self.assertEqual(
                launch.call_args.args[0][-3:],
                ["--support-tech", "--research-stim", "--wait-for-support"],
            )
            with self.assertRaisesRegex(ValueError, "unexpected research_stim"):
                run_match(
                    *self.arguments(),
                    gas=True,
                    support_tech=True,
                    wait_for_support=True,
                )
            launch.return_value = self.response(gas=True, support_tech={})
            with self.assertRaisesRegex(ValueError, "requested settings"):
                run_match(
                    *self.arguments(), gas=True, support_tech=True, research_stim=True
                )

    def test_support_tech_requires_gas_and_an_opt_in_report_object(self):
        with patch("native_match.subprocess.run") as launch:
            with self.assertRaisesRegex(ValueError, "requires --gas"):
                run_match(*self.arguments(), support_tech=True)
            with self.assertRaisesRegex(TypeError, "boolean"):
                run_match(*self.arguments(), gas=True, support_tech=1)
            launch.assert_not_called()

            launch.return_value = self.response(gas=True, support_tech={})
            report = run_match(*self.arguments(), gas=True, support_tech=True)
            self.assertEqual(report["support_tech"], {})
            self.assertEqual(launch.call_args.args[0][-2:], ["--gas", "--support-tech"])
            with self.assertRaisesRegex(ValueError, "unexpected support_tech"):
                run_match(*self.arguments(), gas=True)

            for settings in ({}, {"support_tech": True}, {"support_tech": None}):
                launch.return_value = self.response(gas=True, **settings)
                with self.assertRaisesRegex(ValueError, "expected a support_tech"):
                    run_match(*self.arguments(), gas=True, support_tech=True)

    def test_frozen_expansion_models_and_cohesion(self):
        choices = {"expand": True, "neural": True, "cohesion": True}
        with (
            patch(
                "native_match.verify_models",
                return_value={"neural": "one", "owm": "two"},
            ) as verify,
            patch(
                "native_match.subprocess.run", return_value=self.response(**choices)
            ) as launch,
        ):
            report = run_match(
                *self.arguments(), expand=True, models=self.arena, cohesion=True
            )
            self.assertEqual(verify.call_count, 2)
            self.assertEqual(report["model_sha256"], verify.return_value)
            cmd = launch.call_args.args[0]
            for name in ("neural.bin", "owm.bin"):
                self.assertIn(f"{self.arena / name}:/{name}:ro", cmd)
            self.assertEqual(cmd[-3:], ["--expand", "--models", "--cohesion"])
        with (
            patch(
                "native_match.verify_models", side_effect=[{"a": "old"}, {"a": "new"}]
            ),
            patch("native_match.subprocess.run", return_value=self.response(**choices)),
            self.assertRaisesRegex(ValueError, "model changed"),
        ):
            run_match(*self.arguments(), expand=True, models=self.arena, cohesion=True)

    def test_reject_implicit_or_missing_match_choices(self):
        with self.assertRaisesRegex(ValueError, "require --expand"):
            run_match(*self.arguments(), models=self.arena)
        for key in ("expand", "cohesion"):
            with (
                patch("native_match.subprocess.run", return_value=self.response()),
                self.assertRaises(ValueError),
            ):
                run_match(*self.arguments(), **{key: True})

    def test_shadow_models_use_frozen_weights_without_expansion(self):
        with (
            patch(
                "native_match.verify_models",
                return_value={"neural": "one", "owm": "two"},
            ) as verify,
            patch("native_match.subprocess.run") as launch,
        ):
            launch.return_value = self.response(
                shadow_models=True,
                neural=False,
                expand=False,
                strategy=[{"tick": t} for t in range(0, 256, 4)],
            )
            report = run_match(*self.arguments(), shadow_models=self.arena)
            self.assertEqual(verify.call_count, 2)
            self.assertEqual(report["model_sha256"], verify.return_value)
            command = launch.call_args.args[0]
            for name in ("neural.bin", "owm.bin"):
                self.assertIn(f"{self.arena / name}:/{name}:ro", command)
            self.assertEqual(command[-2:], ["256", "--shadow-models"])
            launch.return_value = self.response()
            with self.assertRaisesRegex(ValueError, "settings"):
                run_match(*self.arguments(), shadow_models=self.arena)

    def test_potential_model_requires_marker_and_finite_shadow_prices(self):
        legacy = {"neural": "one", "owm": "two"}
        all_models = {**legacy, "potential": "three"}
        rows = [
            {"tick": tick, "shadow_prices": [0, 1.25, 0, -2.5, 0]}
            for tick in range(0, 256, 4)
        ]
        report = {
            "shadow_models": True,
            "neural": False,
            "potential_model": True,
            "strategy": rows,
        }
        with (
            patch("native_match.verify_models", return_value=all_models) as verify,
            patch("native_match.subprocess.run") as launch,
        ):
            launch.return_value = self.response(**report)
            accepted = run_match(*self.arguments(), shadow_models=self.arena)
            self.assertEqual(accepted["model_sha256"], all_models)
            self.assertIn(
                f"{self.arena}/potential.bin:/potential.bin:ro",
                launch.call_args.args[0],
            )
            launch.return_value = self.response(
                shadow_models=True, neural=False, strategy=rows
            )
            with self.assertRaisesRegex(ValueError, "potential model"):
                run_match(*self.arguments(), shadow_models=self.arena)
            for prices in (None, [0] * 4, [False] * 5, [float("inf")] * 5):
                with self.subTest(prices=prices):
                    invalid = [dict(rows[0], shadow_prices=prices), *rows[1:]]
                    launch.return_value = self.response(
                        **(report | {"strategy": invalid})
                    )
                    with self.assertRaisesRegex(
                        ValueError, "invalid strategy shadow prices"
                    ):
                        run_match(*self.arguments(), shadow_models=self.arena)
            verify.return_value = legacy
            launch.return_value = self.response(**report)
            with self.assertRaisesRegex(ValueError, "potential model"):
                run_match(*self.arguments(), shadow_models=self.arena)
            launch.return_value = self.response(
                shadow_models=True, neural=False, strategy=rows
            )
            with self.assertRaisesRegex(
                ValueError, "unexpected strategy shadow prices"
            ):
                run_match(*self.arguments(), shadow_models=self.arena)
            report_without_prices = [{"tick": row["tick"]} for row in rows]
            launch.return_value = self.response(
                shadow_models=True, neural=False, strategy=report_without_prices
            )
            run_match(*self.arguments(), shadow_models=self.arena)
            self.assertNotIn(
                f"{self.arena}/potential.bin:/potential.bin:ro",
                launch.call_args.args[0],
            )

    def test_shadow_models_allow_twelve_pool_and_exclude_active_models(self):
        args = list(self.arguments())
        args[2], args[5] = "Zerg", "Protoss"
        reply = self.response(
            requested="Zerg",
            opponent="Protoss",
            gas=True,
            expand=True,
            twelve_pool=True,
            neural=False,
            shadow_models=True,
            strategy=[{"tick": t} for t in range(0, 256, 4)],
        )
        with (
            patch("native_match.verify_models", return_value={}),
            patch("native_match.subprocess.run", return_value=reply) as launch,
        ):
            run_match(
                *args, gas=True, expand=True, twelve_pool=True, shadow_models=self.arena
            )
            self.assertEqual(
                launch.call_args.args[0][-4:],
                ["--gas", "--expand", "--shadow-models", "--twelve-pool"],
            )
            with self.assertRaisesRegex(ValueError, "choose either"):
                run_match(
                    *args, expand=True, models=self.arena, shadow_models=self.arena
                )
            self.assertEqual(launch.call_count, 1)

    def test_strategy_trace_covers_decisions_and_requires_opt_in(self):
        with (
            patch("native_match.verify_models", return_value={}),
            patch("native_match.subprocess.run") as launch,
        ):
            rows = [{"tick": t} for t in range(0, 256, 4)]
            for invalid in (
                [],
                rows[:-1],
                rows[1:],
                rows[:5] + rows[4:],
                [{"tick": False}] + rows[1:],
            ):
                launch.return_value = self.response(
                    shadow_models=True, neural=False, strategy=invalid
                )
                with self.assertRaisesRegex(ValueError, "strategy trace"):
                    run_match(*self.arguments(), shadow_models=self.arena)
            launch.return_value = self.response(strategy=rows)
            with self.assertRaisesRegex(ValueError, "unexpected strategy"):
                run_match(*self.arguments())

    def test_active_models_trace_requires_a_study_and_covers_the_full_history(self):
        rows = [{"tick": t} for t in range(0, 256, 4)]
        options = {"expand": True, "models": self.arena}
        report = {"expand": True, "neural": True}
        study = {"start": 128}
        with (
            patch("native_match.verify_models", return_value={}),
            patch("native_match.subprocess.run") as launch,
        ):
            launch.return_value = self.response(**report, study=study, strategy=rows)
            accepted = run_match(*self.arguments(), **options, study_from=128)
            self.assertEqual(accepted["strategy"], rows)
            for invalid in (None, rows[32:], rows[:-1]):
                launch.return_value = self.response(
                    **report, study=study, strategy=invalid
                )
                with self.assertRaisesRegex(ValueError, "incomplete strategy trace"):
                    run_match(*self.arguments(), **options, study_from=128)
            launch.return_value = self.response(**report)
            run_match(*self.arguments(), **options)
            launch.return_value = self.response(**report, strategy=rows)
            with self.assertRaisesRegex(ValueError, "unexpected strategy trace"):
                run_match(*self.arguments(), **options)

    def test_reinforce_models_require_explicit_twelve_pool_and_complete_trace(self):
        args = list(self.arguments())
        args[2], args[5] = "Zerg", "Protoss"
        options = {
            "gas": True,
            "expand": True,
            "twelve_pool": True,
            "reinforce_models": self.arena,
        }
        rows = [{"tick": tick} for tick in range(0, 256, 4)]
        settings = {
            "requested": "Zerg",
            "opponent": "Protoss",
            "gas": True,
            "expand": True,
            "twelve_pool": True,
            "neural": False,
            "reinforce_models": True,
            "strategy": rows,
        }
        with (
            patch(
                "native_match.verify_models",
                return_value={"neural": "one", "owm": "two"},
            ) as verify,
            patch(
                "native_match.subprocess.run", return_value=self.response(**settings)
            ) as launch,
        ):
            report = run_match(*args, **options)
            self.assertEqual(verify.call_count, 2)
            self.assertEqual(report["model_sha256"], verify.return_value)
            command = launch.call_args.args[0]
            self.assertEqual(
                command[-4:],
                ["--gas", "--expand", "--reinforce-models", "--twelve-pool"],
            )
            for name in ("neural.bin", "owm.bin"):
                self.assertIn(f"{self.arena / name}:/{name}:ro", command)
            with self.assertRaisesRegex(ValueError, "requires --twelve-pool"):
                run_match(*args, **(options | {"twelve_pool": False}))
            for flag in ("models", "shadow_models"):
                with self.assertRaisesRegex(ValueError, "choose either"):
                    run_match(*args, **options, **{flag: self.arena})
            self.assertEqual(launch.call_count, 1)
            for invalid, reason in (
                ({"reinforce_models": False}, "settings"),
                ({"neural": True}, "settings"),
                ({"shadow_models": False}, "shadow model flag"),
                ({"strategy": rows[:-1]}, "strategy trace"),
            ):
                launch.return_value = self.response(**(settings | invalid))
                with self.assertRaisesRegex(ValueError, reason):
                    run_match(*args, **options)

    def test_shadow_book_requires_matching_production_history(self):
        args = list(self.arguments())
        args[2], args[5] = "Zerg", "Protoss"
        book = "zvp-12pool-ling-flood"
        frames = [{"tick": 0, "commands": []}]
        trace = [
            {
                "world": {"frame": 0},
                "id": book,
                "front": {"active_id": book, "handoff": True},
                "orders": [],
            }
        ]

        def reply(**kw):
            return self.response(
                requested="Zerg",
                opponent="Protoss",
                gas=True,
                study={"start": 4, "frames": frames},
                book_trace=trace,
                **kw,
            )

        with patch("native_match.subprocess.run") as launch:
            launch.return_value = reply()
            run_match(*args, gas=True, study_from=4, shadow_book=book)
            self.assertEqual(
                launch.call_args.args[0][-4:],
                ["--shadow-book", book, "--study-from", "4"],
            )
            launch.return_value = reply(mineral_support=True, support_tech={})
            run_match(
                *args,
                gas=True,
                mineral_support=True,
                support_tech=True,
                study_from=4,
                shadow_book=book,
            )
            self.assertEqual(
                launch.call_args.args[0][-6:],
                [
                    "--mineral-support",
                    "--support-tech",
                    "--shadow-book",
                    book,
                    "--study-from",
                    "4",
                ],
            )
            launch.return_value = reply()
            with self.assertRaisesRegex(ValueError, "book gas"):
                run_match(*args, gas=True, study_from=4, book_gas=book)
            launch.return_value = reply(book_gas=True)
            run_match(*args, gas=True, study_from=4, book_gas=book)
            with self.assertRaisesRegex(ValueError, "book gas"):
                run_match(*args, gas=True, study_from=4, shadow_book=book)
            trace[0]["front"]["handoff"] = False
            launch.return_value = reply()
            with self.assertRaisesRegex(ValueError, "truncated book"):
                run_match(*args, gas=True, study_from=4, shadow_book=book)
            frames[0]["commands"].append(
                {"source": 1, "ability": 1155, "tags": [1], "queue": False, "code": 1}
            )
            launch.return_value = reply()
            with self.assertRaisesRegex(ValueError, "production differs"):
                run_match(*args, gas=True, study_from=4, shadow_book=book)

    def test_delayed_study_settings(self):
        with patch(
            "native_match.subprocess.run",
            return_value=self.response(detachment=True, study={"start": 128}),
        ) as launch:
            run_match(*self.arguments(), detachment=True, study_from=128)
            self.assertEqual(
                launch.call_args.args[0][-3:], ["--study-from", "128", "--detachment"]
            )
            with self.assertRaises(ValueError):
                run_match(*self.arguments(), study_from=124, detachment=True)
            with self.assertRaises(ValueError):
                run_match(*self.arguments(), study_from=128)
        with patch("native_match.subprocess.run") as launch:
            for tick in (-4, 0, 5, 256, 260, 4.0, True):
                with self.assertRaises(ValueError):
                    run_match(*self.arguments(), study_from=tick)
            with self.assertRaises(ValueError):
                run_match(*self.arguments(), detachment=True, counterattack=True)
            launch.assert_not_called()

    def test_counterattack_is_explicit_and_reported(self):
        with patch("native_match.subprocess.run") as launch:
            launch.return_value = self.response()
            with self.assertRaisesRegex(ValueError, "settings"):
                run_match(*self.arguments(), counterattack=True)
            launch.return_value = self.response(counterattack=True)
            run_match(*self.arguments(), counterattack=True)
            self.assertEqual(launch.call_args.args[0][-1], "--counterattack")

    def test_expansion_guard_needs_a_base_and_only_one_reserve(self):
        for options in (
            {},
            {"reserve": True, "expand": True},
            {"guard_expansion": 1, "expand": True},
        ):
            with self.assertRaisesRegex(ValueError, "expansion guards"):
                run_match(*self.arguments(), **({"guard_expansion": True} | options))
        with patch(
            "native_match.subprocess.run",
            return_value=self.response(expand=True, guard_expansion=True),
        ) as launch:
            run_match(*self.arguments(), expand=True, guard_expansion=True)
        self.assertIn("--guard-expansion", launch.call_args.args[0])

    def test_early_pair_only_for_gas_expansion_with_a_guard(self):
        settings = {
            "expand": True,
            "gas": True,
            "guard_expansion": True,
            "early_pair": True,
        }
        for bad in ({"gas": False}, {"guard_expansion": False}, {"early_pair": 1}):
            with self.assertRaisesRegex(ValueError, "early pair"):
                run_match(*self.arguments(), **(settings | bad))
        with patch("native_match.subprocess.run") as launch:
            launch.return_value = self.response(**settings)
            run_match(*self.arguments(), **settings)
            self.assertEqual(
                launch.call_args.args[0][-2:], ["--guard-expansion", "--early-pair"]
            )
            launch.return_value = self.response(**(settings | {"early_pair": False}))
            with self.assertRaisesRegex(ValueError, "settings"):
                run_match(*self.arguments(), **settings)

    def test_boost_pair_requires_protoss_and_exclusive_guarded_expansion(self):
        settings = {
            "expand": True,
            "gas": True,
            "guard_expansion": True,
            "boost_pair": True,
        }
        args = list(self.arguments())
        with self.assertRaisesRegex(ValueError, "boost pair requires Protoss"):
            run_match(*args, **settings)
        args[2] = "Protoss"
        for bad in (
            {"gas": False},
            {"guard_expansion": False},
            {"expand": False},
            {"early_pair": True},
            {"boost_pair": 1},
        ):
            with (
                self.subTest(bad=bad),
                self.assertRaisesRegex(ValueError, "boost pair"),
            ):
                run_match(*args, **(settings | bad))
        with patch("native_match.subprocess.run") as launch:
            launch.return_value = self.response(
                requested="Protoss", race="Protoss", **settings
            )
            run_match(*args, **settings)
            self.assertEqual(
                launch.call_args.args[0][-2:], ["--guard-expansion", "--boost-pair"]
            )
            for report_value in ({"boost_pair": False}, {"boost_pair": 1}):
                launch.return_value = self.response(
                    requested="Protoss", race="Protoss", **(settings | report_value)
                )
                with self.assertRaisesRegex(ValueError, "settings"):
                    run_match(*args, **settings)

    def test_guard_step_requires_guard_and_excludes_other_directives_without_needing_gas(
        self,
    ):
        settings = {"expand": True, "guard_expansion": True, "guard_step": True}
        for bad in (
            {"guard_expansion": False},
            {"guard_step": 1},
            {"gas": True, "early_pair": True},
            {"counterattack": True},
            {"finish_site": True},
        ):
            with (
                self.subTest(bad=bad),
                self.assertRaisesRegex(ValueError, "guard step"),
            ):
                run_match(*self.arguments(), **(settings | bad))
        args = (*self.arguments()[:2], "Protoss", *self.arguments()[3:])
        with self.assertRaisesRegex(ValueError, "guard step"):
            run_match(*args, **settings, gas=True, boost_pair=True)
        with patch(
            "native_match.subprocess.run", return_value=self.response(**settings)
        ) as launch:
            run_match(*self.arguments(), **settings)
            self.assertEqual(
                launch.call_args.args[0][-2:], ["--guard-expansion", "--guard-step"]
            )
            launch.return_value = self.response(expand=True, guard_expansion=True)
            with self.assertRaisesRegex(ValueError, "settings"):
                run_match(*self.arguments(), **settings)

    def test_natural_battery_is_protoss_only_and_excludes_other_directives(self):
        settings = {
            "expand": True,
            "gas": True,
            "guard_expansion": True,
            "natural_battery": True,
        }
        args = (*self.arguments()[:2], "Protoss", *self.arguments()[3:])
        with self.assertRaisesRegex(ValueError, "natural battery"):
            run_match(*self.arguments(), **settings)
        for bad in (
            {"gas": False},
            {"guard_expansion": False},
            {"natural_battery": 1},
            {"early_pair": True},
            {"boost_pair": True},
            {"guard_step": True},
            {"counterattack": True},
            {"finish_site": True},
        ):
            with (
                self.subTest(bad=bad),
                self.assertRaisesRegex(ValueError, "natural battery"),
            ):
                run_match(*args, **(settings | bad))
        with patch("native_match.subprocess.run") as launch:
            launch.return_value = self.response(
                requested="Protoss", race="Protoss", **settings
            )
            run_match(*args, **settings)
            self.assertEqual(
                launch.call_args.args[0][-2:],
                ["--guard-expansion", "--natural-battery"],
            )
            launch.return_value = self.response(
                requested="Protoss",
                race="Protoss",
                **(settings | {"natural_battery": False}),
            )
            with self.assertRaisesRegex(ValueError, "settings"):
                run_match(*args, **settings)

    def test_pylon_only_uses_guarded_protoss_and_excludes_natural_battery(self):
        settings = {
            "expand": True,
            "gas": True,
            "guard_expansion": True,
            "pylon_only": True,
        }
        args = (*self.arguments()[:2], "Protoss", *self.arguments()[3:])
        with self.assertRaisesRegex(ValueError, "pylon only"):
            run_match(*self.arguments(), **settings)
        for bad in (
            {"natural_battery": True},
            {"guard_step": True},
            {"guard_expansion": False},
            {"gas": False},
            {"pylon_only": 1},
        ):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                run_match(*args, **(settings | bad))
        with patch("native_match.subprocess.run") as launch:
            launch.return_value = self.response(
                requested="Protoss", race="Protoss", **settings
            )
            run_match(*args, **settings)
            self.assertEqual(
                launch.call_args.args[0][-2:], ["--guard-expansion", "--pylon-only"]
            )
            launch.return_value = self.response(
                requested="Protoss",
                race="Protoss",
                **(settings | {"pylon_only": False}),
            )
            with self.assertRaisesRegex(ValueError, "settings"):
                run_match(*args, **settings)

    def test_escort_battery_follows_natural_battery_and_requires_matching_report(self):
        args = (*self.arguments()[:2], "Protoss", *self.arguments()[3:])
        settings = {
            "expand": True,
            "gas": True,
            "guard_expansion": True,
            "natural_battery": True,
            "escort_battery": True,
        }
        for bad in (
            {"natural_battery": False},
            {"escort_battery": 1},
            {"pylon_only": True},
        ):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                run_match(*args, **(settings | bad))
        with patch("native_match.subprocess.run") as launch:
            launch.return_value = self.response(
                requested="Protoss", race="Protoss", **settings
            )
            run_match(*args, **settings)
            self.assertEqual(
                launch.call_args.args[0][-3:],
                ["--guard-expansion", "--natural-battery", "--escort-battery"],
            )
            launch.return_value = self.response(
                requested="Protoss",
                race="Protoss",
                **(settings | {"escort_battery": False}),
            )
            with self.assertRaisesRegex(ValueError, "settings"):
                run_match(*args, **settings)

    def test_pair_supply_follows_natural_battery_and_optional_escort(self):
        args = (*self.arguments()[:2], "Protoss", *self.arguments()[3:])
        settings = {
            "expand": True,
            "gas": True,
            "guard_expansion": True,
            "natural_battery": True,
            "pair_supply": True,
        }
        for bad in (
            {"natural_battery": False},
            {"pair_supply": 1},
            {"pylon_only": True},
        ):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                run_match(*args, **(settings | bad))
        for escort in (False, True):
            with (
                self.subTest(escort=escort),
                patch("native_match.subprocess.run") as launch,
            ):
                options = {**settings, "escort_battery": escort}
                launch.return_value = self.response(
                    requested="Protoss", race="Protoss", **options
                )
                run_match(*args, **options)
                flags = ["--guard-expansion", "--natural-battery"]
                if escort:
                    flags.append("--escort-battery")
                flags.append("--pair-supply")
                self.assertEqual(launch.call_args.args[0][-len(flags) :], flags)
                launch.return_value = self.response(
                    requested="Protoss",
                    race="Protoss",
                    **(options | {"pair_supply": False}),
                )
                with self.assertRaisesRegex(ValueError, "settings"):
                    run_match(*args, **options)

    def test_pair_budget_requires_supply_and_follows_it_in_arguments(self):
        args = (*self.arguments()[:2], "Protoss", *self.arguments()[3:])
        settings = {
            "expand": True,
            "gas": True,
            "guard_expansion": True,
            "natural_battery": True,
            "escort_battery": True,
            "pair_supply": True,
            "pair_budget": True,
        }
        with self.assertRaisesRegex(ValueError, "pair budget requires pair supply"):
            run_match(*args, **(settings | {"pair_supply": False}))
        with patch("native_match.subprocess.run") as launch:
            launch.return_value = self.response(
                requested="Protoss", race="Protoss", **settings
            )
            run_match(*args, **settings)
            self.assertEqual(
                launch.call_args.args[0][-5:],
                [
                    "--guard-expansion",
                    "--natural-battery",
                    "--escort-battery",
                    "--pair-supply",
                    "--pair-budget",
                ],
            )
            launch.return_value = self.response(
                requested="Protoss",
                race="Protoss",
                **(settings | {"pair_budget": False}),
            )
            with self.assertRaisesRegex(ValueError, "settings"):
                run_match(*args, **settings)

    def test_split_fire_requires_battery_and_follows_existing_arm_flags(self):
        args = (*self.arguments()[:2], "Protoss", *self.arguments()[3:])
        with self.assertRaisesRegex(ValueError, "split fire requires natural battery"):
            run_match(*args, split_fire=True)
        settings = {
            "expand": True,
            "gas": True,
            "guard_expansion": True,
            "natural_battery": True,
            "escort_battery": True,
            "pair_supply": True,
            "pair_budget": True,
            "split_fire": True,
        }
        with patch("native_match.subprocess.run") as launch:
            launch.return_value = self.response(
                requested="Protoss", race="Protoss", **settings
            )
            run_match(*args, **settings)
            self.assertEqual(
                launch.call_args.args[0][-6:],
                [
                    "--guard-expansion",
                    "--natural-battery",
                    "--escort-battery",
                    "--pair-supply",
                    "--pair-budget",
                    "--split-fire",
                ],
            )
            launch.return_value = self.response(
                requested="Protoss",
                race="Protoss",
                **(settings | {"split_fire": False}),
            )
            with self.assertRaisesRegex(ValueError, "settings"):
                run_match(*args, **settings)

    def test_route_recovery_is_separate_from_targeting_and_acknowledged(self):
        with patch("native_match.subprocess.run") as launch:
            launch.return_value = self.response(route_recovery=True, ranged_volley=True)
            run_match(*self.arguments(), route_recovery=True, ranged_volley=True)
            self.assertEqual(
                launch.call_args.args[0][-2:], ["--route-recovery", "--ranged-volley"]
            )
            launch.return_value = self.response()
            with self.assertRaises(ValueError):
                run_match(*self.arguments(), route_recovery=True)

    def test_ranged_volley_requires_acknowledgement_and_is_exclusive(self):
        with patch("native_match.subprocess.run") as launch:
            launch.return_value = self.response(ranged_volley=True)
            run_match(*self.arguments(), ranged_volley=True)
            self.assertEqual(launch.call_args.args[0][-1], "--ranged-volley")
            launch.return_value = self.response()
            with self.assertRaises(ValueError):
                run_match(*self.arguments(), ranged_volley=True)
            with self.assertRaisesRegex(ValueError, "one assault policy"):
                run_match(*self.arguments(), ranged_volley=True, break_chase=True)

    def test_objective_assignment_is_independent_of_chase_policy(self):
        with patch(
            "native_match.subprocess.run",
            return_value=self.response(break_chase=True, finish_site=True),
        ) as launch:
            run_match(*self.arguments(), break_chase=True, finish_site=True)
        self.assertEqual(
            launch.call_args.args[0][-2:], ["--finish-site", "--break-chase"]
        )
        with (
            patch("native_match.subprocess.run", return_value=self.response()),
            self.assertRaises(ValueError),
        ):
            run_match(*self.arguments(), finish_site=True)

    def test_intercept_is_explicit_and_reported(self):
        with patch("native_match.subprocess.run") as launch:
            launch.return_value = self.response()
            run_match(*self.arguments())
            self.assertNotIn("--intercept", launch.call_args.args[0])
            with self.assertRaisesRegex(ValueError, "settings"):
                run_match(*self.arguments(), intercept=True)
            launch.return_value = self.response(intercept=True)
            run_match(*self.arguments(), intercept=True)
            self.assertEqual(launch.call_args.args[0][-1], "--intercept")
            with self.assertRaisesRegex(ValueError, "settings"):
                run_match(*self.arguments())

    def test_pursuit_requires_matching_receipt_and_spawn_requires_waves(self):
        with patch("native_match.subprocess.run") as launch:
            with self.assertRaisesRegex(ValueError, "at_opponent"):
                run_match(*self.arguments(), at_opponent=True)
            launch.assert_not_called()
            launch.return_value = self.response()
            with self.assertRaisesRegex(ValueError, "settings"):
                run_match(*self.arguments(), pursue_worker=True)
            launch.return_value = self.response(pursue_worker=True)
            run_match(*self.arguments(), pursue_worker=True)
            self.assertEqual(launch.call_args.args[0][-1], "--pursue-worker")

    def test_intercept_rejects_conflicting_policies(self):
        with patch("native_match.subprocess.run") as launch:
            for other in ("counterattack", "detachment", "steady", "pursue_worker"):
                with (
                    self.subTest(other=other),
                    self.assertRaisesRegex(
                        ValueError, "choose at most one assault policy"
                    ),
                ):
                    run_match(*self.arguments(), intercept=True, **{other: True})
            with self.assertRaisesRegex(
                ValueError, "choose at most one assault policy"
            ):
                run_match(*self.arguments(), intercept=1)
            launch.assert_not_called()

    def test_rejects_invalid_match_setup_and_bad_reports(self):
        with patch("native_match.subprocess.run") as launch:
            for index, bad in (
                (2, "Invalid"),
                (3, 0),
                (4, [0, 2, 3]),
                (5, "Invalid"),
                (6, 11),
                (7, 255),
            ):
                args = list(self.arguments())
                args[index] = bad
                with self.subTest(index=index), self.assertRaises(ValueError):
                    run_match(*args)
            launch.assert_not_called()
            for bad in (
                {"seed": 1},
                {"difficulty": "10"},
                {"opponent": "Zerg"},
                {"result": "Lost"},
                {"race": "Random"},
                {"end_tick": 252},
                {"end_tick": 260},
            ):
                launch.return_value = self.response(**bad)
                with self.subTest(bad=bad), self.assertRaises(ValueError):
                    run_match(*self.arguments())
            launch.return_value = self.response(result="Victory", end_tick=148)
            self.assertEqual(run_match(*self.arguments())["result"], "Victory")

    def test_timeout_removes_container_and_map_mutation_rejects_report(self):
        error = subprocess.TimeoutExpired("podman", 1)
        with (
            patch("native_match.subprocess.run", side_effect=[error, None]) as launch,
            self.assertRaises(subprocess.TimeoutExpired),
        ):
            run_match(*self.arguments(), timeout=1)
        start, cleanup = launch.call_args_list
        command = start.args[0]
        self.assertEqual(
            cleanup.args[0],
            ["podman", "rm", "--force", command[command.index("--name") + 1]],
        )

        def change_map(*args, **kwargs):
            self.map.write_bytes(b"changed")
            return self.response()

        with (
            patch("native_match.subprocess.run", side_effect=change_map),
            self.assertRaisesRegex(ValueError, "changed"),
        ):
            run_match(*self.arguments())

    def test_cli_resolves_custom_map_under_arena(self):
        argv = [
            "native_match",
            str(self.binary),
            "--arena-dir",
            str(self.arena),
            "--map",
            self.map.name,
            "--race",
            "Random",
            "--opponent",
            "Random",
            "--seed",
            "790",
            "--caps",
            "540",
            "260",
            "900",
            "--difficulty",
            "10",
            "--loop-limit",
            "256",
            "--shadow-models",
            str(self.arena),
            "--gas",
            "--support-tech",
        ]
        with (
            patch.object(sys, "argv", argv),
            patch("native_match.run_match", return_value=self.expected) as run,
            patch("builtins.print"),
        ):
            main()
        self.assertEqual(run.call_args.args[:8], self.arguments())
        self.assertEqual(run.call_args.kwargs["shadow_models"], self.arena)
        self.assertIs(run.call_args.kwargs["support_tech"], True)
        with (
            patch.object(
                sys, "argv", argv[:-4] + ["--reinforce-models", str(self.arena)]
            ),
            patch("native_match.run_match", return_value=self.expected) as run,
            patch("builtins.print"),
        ):
            main()
        self.assertEqual(run.call_args.kwargs["reinforce_models"], self.arena)
        wave_file = self.arena / "waves.json"
        waves = [{"tick": 96, "kind": 73, "dx": 6, "dy": 1, "count": 1}]
        wave_file.write_text(json.dumps(waves))
        with (
            patch.object(
                sys,
                "argv",
                argv
                + [
                    "--study-from",
                    "4",
                    "--siege-waves",
                    str(wave_file),
                    "--recall",
                    "--reserve",
                ],
            ),
            patch("native_match.run_match", return_value=self.expected) as run,
            patch("builtins.print"),
        ):
            main()
        self.assertEqual(run.call_args.kwargs["waves"], waves)
        self.assertTrue(run.call_args.kwargs["recall"])
        self.assertTrue(run.call_args.kwargs["reserve"])

    def test_replay_capture_is_mounted_privately_and_published(self):
        output = self.arena / "result.SC2Replay"
        staged = []
        content = b"MPQ\x1bfixture"

        def capture(command, **_):
            self.assertIn("MOTHMAN_REPLAY=/captures/match.SC2Replay", command)
            mount = next(s for s in command if s.endswith(":/captures:rw"))
            parent = Path(mount.removesuffix(":/captures:rw"))
            self.assertEqual(parent.parent, output.parent)
            self.assertEqual(parent.stat().st_mode & 0o777, 0o700)
            staged.append(parent)
            (parent / "match.SC2Replay").write_bytes(content)
            return self.response()

        with patch("native_match.subprocess.run", side_effect=capture) as run:
            result = run_match(*self.arguments(), replay=output)
            with self.assertRaises(FileExistsError):
                run_match(*self.arguments(), replay=output)
            self.assertEqual(run.call_count, 1)
        self.assertEqual(output.read_bytes(), content)
        self.assertEqual(result["replay_path"], str(output))
        self.assertEqual(len(result["replay_sha256"]), 64)
        self.assertFalse(staged[0].exists())

    def test_bad_replay_and_racing_output_are_not_published(self):
        output = self.arena / "result.SC2Replay"
        staged = []
        payload = b"not a replay"
        race = False

        def capture(command, **_):
            mount = next(s for s in command if s.endswith(":/captures:rw"))
            parent = Path(mount.removesuffix(":/captures:rw"))
            staged.append(parent)
            (parent / "match.SC2Replay").write_bytes(payload)
            if race:
                output.write_bytes(b"keep me")
            return self.response()

        with patch("native_match.subprocess.run", side_effect=capture):
            with self.assertRaisesRegex(ValueError, "MPQ header"):
                run_match(*self.arguments(), replay=output)
            self.assertFalse(output.exists())
            payload = b"MPQ\x1a"
            race = True
            with self.assertRaises(FileExistsError):
                run_match(*self.arguments(), replay=output)

        self.assertEqual(output.read_bytes(), b"keep me")
        self.assertTrue(all(not path.exists() for path in staged))
