import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock

from study_formations import MATCHUPS, net_trade, run_study, sha
from test_engagement_comparison import trial


def formation(tick):
    return {
        "key": "local",
        "tick": tick,
        "side": 1,
        "patch": "test",
        "units": [
            [1, 48, 0, 0],
            [1, 48, 0, 1],
            [2, 49, 4, 0],
            [2, 49, 4, 1],
            [2, 49, 4, 2],
        ],
    }


def result(fixture, race="Terran"):
    defend, assess = trial(), trial("passive")
    for report, policy in ((defend, "defend"), (assess, "assess")):
        report.pop("binary_sha256")
        report.update(
            fixture=fixture,
            policy=policy,
            caps=list(map(str, report["caps"])),
            race=race,
            requested=race,
        )
    return {"fixture": fixture, "defend": defend, "assess": assess}


class StudyFormations(unittest.TestCase):
    def test_resource_deltas_include_gas_and_saved_losses(self):
        delta = {
            "killed_minerals": {"army": -50, "economy": 0},
            "lost_minerals": {"army": -100, "economy": 50},
            "killed_vespene": {"army": 25},
            "lost_vespene": {"army": 50},
        }
        self.assertEqual(net_trade(delta), -25)
        delta["lost_vespene"]["army"] = None
        self.assertIsNone(net_trade(delta))
        del delta["lost_vespene"]
        self.assertIsNone(net_trade(delta))

    def setUp(self):
        folder = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.binary = folder / "binary"
        self.binary.write_text("frozen executable")
        self.map = folder / "game.SC2Map"
        self.map.write_text("frozen map")
        self.input = folder / "fixtures"
        self.input.mkdir()
        self.output = folder / "results"
        for i in range(3):
            (self.input / f"{i}.json").write_text(json.dumps(formation(i)))

    def runner(self, missing=False):
        def fake(
            binary, map_path, race, seed, caps, timeout, fronts, *, observe_until, study
        ):
            self.assertEqual(
                (binary, map_path, race, seed, caps, timeout, fronts, observe_until),
                (self.binary, self.map, "Terran", 123, [540, 260, 900], 180, 1, 12),
            )
            trials = [
                result(fixture)
                for fixture in reversed(study)
                if not missing or fixture["tick"] != 1
            ]
            return {"binary_sha256": sha(binary), "trials": trials}

        return Mock(side_effect=fake)

    def study(self, runner, **opts):
        return run_study(
            self.binary,
            self.input,
            self.output,
            map_path=self.map,
            seed=123,
            caps=[540, 260, 900],
            fronts=1,
            observe_until=12,
            chunk_size=2,
            runner=runner,
            **opts,
        )

    def test_matches_out_of_order_rows_and_reuses_frozen_successes(self):
        runner = self.runner()
        summary = self.study(runner, jobs=2)
        self.assertEqual(runner.call_count, 2)
        self.assertEqual(summary["errors"], 0)
        self.assertEqual(summary["aggregate"]["changed_commands"], 3)
        self.assertEqual(
            summary["aggregate"]["deltas"]["score"]["total_damage_dealt"]["life"][
                "sum"
            ],
            -18,
        )
        self.assertEqual(
            summary["trials"][0]["comparison"]["binary_sha256"], sha(self.binary)
        )
        self.assertTrue(Path(summary["trials"][0]["raw_batch"]).is_file())
        self.assertEqual(self.study(runner, jobs=1), summary)
        self.assertEqual(runner.call_count, 2)
        self.binary.write_text("new executable")
        self.assertEqual(self.study(runner)["aggregate"]["paired"], 3)
        self.assertEqual(runner.call_count, 4)

    def test_records_missing_rows_and_retries_only_errors(self):
        summary = self.study(self.runner(missing=True))
        self.assertEqual(summary["errors"], 1)
        self.assertEqual(summary["trials"][1]["error"], "missing trial")
        raw = json.loads(Path(summary["trials"][1]["raw_batch"]).read_text())
        self.assertEqual(raw["errors"][0]["fixture"], formation(1))
        self.assertEqual(len(raw["response"]["trials"]), 1)
        runner = self.runner()
        summary = self.study(runner, retry_errors=True)
        self.assertEqual(summary["aggregate"]["paired"], 3)
        self.assertEqual(runner.call_count, 1)
        self.assertEqual(runner.call_args.kwargs["study"], [formation(1)])

    def test_rejects_duplicate_and_mismatched_policy_identity(self):
        def broken(binary, *args, study, **kwargs):
            rows = [result(study[0]), result(study[0])]
            if len(study) > 1:
                mismatch = result(study[1])
                mismatch["assess"]["fixture"] = formation(999)
                rows.append(mismatch)
            return {"binary_sha256": sha(binary), "trials": rows}

        summary = self.study(broken)
        self.assertEqual(summary["errors"], 3)
        self.assertEqual(summary["trials"][0]["error"], "duplicate returned trial")
        self.assertIn("assess report does not match", summary["trials"][1]["error"])
        self.assertEqual(summary["aggregate"]["paired"], 0)

    def test_routes_all_matchups_by_own_race_and_separates_cache(self):
        completed = []

        def fake(binary, _map, race, *args, study, **kwargs):
            completed.append(race)
            return {
                "binary_sha256": sha(binary),
                "trials": [result(f, race) for f in study],
            }

        for i, matchup in enumerate(MATCHUPS):
            for path in self.input.glob("*.json"):
                path.unlink()
            self.input.joinpath("match.json").write_text(
                json.dumps(
                    dict(
                        formation(i),
                        **({"matchup": matchup} if matchup != "TvT" else {}),
                    )
                )
            )
            summary = self.study(fake, matchup=matchup)
            self.assertEqual(summary["config"]["matchup"], matchup)
            self.assertEqual(summary["aggregate"]["paired"], 1)
            self.assertEqual(
                summary["trials"][0]["comparison"]["race"], MATCHUPS[matchup]
            )
            self.assertEqual(self.study(fake, matchup=matchup), summary)
        self.assertEqual(completed, list(MATCHUPS.values()))

    def test_rejects_mismatched_fixture_and_report_race(self):
        self.input.joinpath("0.json").write_text(
            json.dumps(dict(formation(0), matchup="PvZ"))
        )
        runner = Mock(
            return_value={
                "binary_sha256": sha(self.binary),
                "trials": [result(dict(formation(0), matchup="PvZ"), "Zerg")],
            }
        )
        summary = self.study(runner, matchup="PvZ")
        self.assertEqual(runner.call_args.args[2], "Protoss")
        self.assertEqual(summary["errors"], 3)
        self.assertIn("defend report does not match", summary["trials"][0]["error"])
        self.assertIn("fixture matchup 'TvT'", summary["trials"][1]["error"])
        self.assertEqual(
            runner.call_args.kwargs["study"], [dict(formation(0), matchup="PvZ")]
        )
