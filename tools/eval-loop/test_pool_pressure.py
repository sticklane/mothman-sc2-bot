import contextlib
import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from pool_pressure import CASES, PROBE, run, scenario, verify_exit


def report_for(case):
    tick = CASES[case]
    home = [30.0, 40.0]
    waves = scenario(case)
    units = [
        [
            100 + index * 10 + i,
            not wave["ally"],
            wave["kind"],
            home[0] + wave["dx"],
            home[1] + wave["dy"],
            50.0,
            0.0,
            None,
        ]
        for index, wave in enumerate(waves)
        for i in range(wave["count"])
    ]
    return {
        "twelve_pool": True,
        "opening_exit": [tick + 4, case],
        "siege": {"home": home, "waves": waves},
        "study": {
            "frames": [{"tick": tick, "units": []}, {"tick": tick + 4, "units": units}]
        },
    }


class PoolPressure(unittest.TestCase):
    def test_all_four_exits_require_the_whole_wave_in_player_vision(self):
        for case in CASES:
            with self.subTest(case=case):
                report = report_for(case)
                outcome = verify_exit(report, case, scenario(case))
                self.assertTrue(outcome["passed"])
                self.assertEqual(outcome["opening_exit"], [CASES[case] + 4, case])
                self.assertEqual(
                    outcome["first_visible_wave"]["tick"], outcome["opening_exit"][0]
                )
                report["study"]["frames"][1]["units"].pop()
                self.assertIn(
                    "never visible",
                    verify_exit(report, case, scenario(case))["failure"],
                )

    def test_rejects_non_wave_units_in_the_exit_frame(self):
        case = "worker_rush"
        waves = scenario(case)
        for index, value in ((1, False), (3, 90.0), (5, 0.0)):
            with self.subTest(index=index):
                report = report_for(case)
                report["study"]["frames"][1]["units"][0][index] = value
                self.assertFalse(verify_exit(report, case, waves)["passed"])
        report = report_for(case)
        baseline, exit_frame = report["study"]["frames"]
        baseline["units"] = [exit_frame["units"][0]]
        self.assertFalse(verify_exit(report, case, waves)["passed"])

    def test_wrong_or_early_exit_is_not_credited(self):
        case = "rush"
        waves = scenario(case)
        report = report_for(case)
        report["opening_exit"] = [3700, "natural_unsafe"]
        failed = verify_exit(report, case, waves)
        self.assertEqual(failed["failure"], "expected rush, observed natural_unsafe")
        report["opening_exit"] = [3696, case]
        self.assertIn("did not exit after", verify_exit(report, case, waves)["failure"])

    def test_visibility_after_exit_does_not_validate_exit(self):
        case = "worker_rush"
        report = report_for(case)
        exit_frame = report["study"]["frames"][1]
        report["study"]["frames"].append({"tick": 908, "units": exit_frame["units"]})
        exit_frame["units"] = []
        failed = verify_exit(report, case, scenario(case))
        self.assertEqual(failed["first_visible_wave"]["tick"], 908)
        self.assertIn("missing from the exit observation", failed["failure"])

    def test_launcher_writes_requested_waves_and_checks_opening_mode(self):
        with tempfile.TemporaryDirectory() as tmp:
            arena = Path(tmp)
            out = arena / "run"
            with (
                patch(
                    "pool_pressure.run_match", return_value=report_for("worker_rush")
                ) as launch,
                contextlib.redirect_stdout(io.StringIO()),
            ):
                verdicts = run(Path("siege"), out, arena, "Map.SC2Map", ["worker_rush"])
            self.assertTrue(verdicts[0]["passed"])
            inputs = launch.call_args.kwargs
            self.assertTrue(
                inputs["twelve_pool"] and inputs["gas"] and inputs["expand"]
            )
            self.assertEqual(inputs["waves"][0]["kind"], PROBE)
            self.assertEqual(inputs["loop_limit"], 964)
            written = json.loads((out / "worker_rush" / "scenario.json").read_text())
            self.assertEqual(written["waves"], inputs["waves"])
            self.assertEqual(written["study_from"], inputs["study_from"])

    def test_launcher_rejects_a_cutoff_without_pressure_observation(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch("pool_pressure.run_match") as launch,
        ):
            arena = Path(tmp)
            with self.assertRaisesRegex(ValueError, "post-spawn observation"):
                run(
                    Path("siege"),
                    arena / "run",
                    arena,
                    "Map.SC2Map",
                    ["rush"],
                    until=3696,
                )
            launch.assert_not_called()


if __name__ == "__main__":
    unittest.main()
