import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock

from study_formations import MATCHUPS, aggregate, net_trade, run_study, sha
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


def result(fixture, race="Terran", alternative="assess"):
    defend, candidate = (
        trial(),
        trial()
        if alternative in ("assess-raid", "break-off", "stop-on-loss")
        else trial("passive"),
    )
    for report, policy in ((defend, "defend"), (candidate, alternative)):
        report.pop("binary_sha256")
        report["decisions"] = [
            {
                "tick": tick,
                "observation": f"{tick:016x}",
                "actions": ([[None, "camera"]] if tick < 12 else [])
                + ([[1, "worker"]] if tick == 0 else [])
                + [
                    [2, str(order)]
                    for order in report["fronts"][0]["orders"]
                    if order[0] == tick
                ],
                "setup": ["spawn roster"] if not tick else [],
            }
            for tick in range(0, 16, 4)
        ]
        report.update(
            fixture=fixture,
            policy=policy,
            caps=list(map(str, report["caps"])),
            race=race,
            requested=race,
        )
    return {"fixture": fixture, "defend": defend, alternative: candidate}


class StudyFormations(unittest.TestCase):
    def test_resource_deltas_include_gas_and_saved_losses(self):
        delta = {
            "killed_minerals": {"army": -50, "economy": 0},
            "lost_minerals": {"army": -100, "economy": 50},
            "killed_vespene": {"army": 25},
            "lost_vespene": {"army": 50},
        }
        self.assertEqual(net_trade(delta), -25)
        self.assertIsNone(net_trade(delta, include_friendly_fire=True))
        delta["friendly_fire_minerals"] = {"army": 100, "economy": 0}
        delta["friendly_fire_vespene"] = {"army": -25}
        self.assertEqual(net_trade(delta, include_friendly_fire=True), -100)
        self.assertEqual(net_trade(delta), -25)
        delta["friendly_fire_minerals"]["army"] = None
        self.assertIsNone(net_trade(delta, include_friendly_fire=True))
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

    def test_old_or_damaged_cache_does_not_bypass_prefix_check(self):
        runner = self.runner()
        summary = self.study(runner)
        self.assertEqual(summary["config"]["schema"], 2)
        record = next(
            Path(summary["trials"][0]["raw_batch"]).parent.parent.glob("*.json")
        )
        obj = json.loads(record.read_text())
        del obj["comparison"]["policies"]["assess"]["matched_prefix"]
        record.write_text(json.dumps(obj))
        self.assertEqual(self.study(runner)["errors"], 0)
        self.assertEqual(runner.call_count, 3)

    def test_unchanged_commands_require_matching_terminal_observation(self):
        from study_formations import identity, summarize_trial

        fixture = formation(0)
        config = self.study(self.runner())["config"]
        row = result(fixture, alternative="break-off")
        config["alternative"] = "break-off"
        row["break-off"]["decisions"][-1]["observation"] = "d" * 16
        with self.assertRaisesRegex(ValueError, "observations differ at loop 12"):
            summarize_trial(row, identity(fixture), config)

    def test_native_pairs_verify_command_and_observation_history(self):
        from study_formations import identity, summarize_trial

        fixture = formation(0)
        config = self.study(self.runner())["config"]

        def run(row):
            return summarize_trial(row, identity(fixture), config)["comparison"][
                "policies"
            ]["assess"]

        row = result(fixture)
        row["assess"]["decisions"][2]["observation"] = "f" * 16
        self.assertEqual(run(row)["first_changed_sites"], [1])
        self.assertEqual(
            run(row)["matched_prefix"],
            {"coverage": "player_history", "through": 4, "frames": 2},
        )
        for tick, field, value, error in [
            (0, "observation", "a" * 16, "player observations"),
            (4, "observation", "a" * 16, "player observations"),
            (0, "actions", [[None, "camera"], [1, "different"]], "earlier action"),
            (4, "actions", [[None, "different"]], "noncombat action"),
            (0, "setup", ["spawn different"], "setup changed"),
            (4, "tick", 5, "invalid decision"),
            (0, "setup", [], "missing or mistimed"),
            (4, "actions", [], "action receipts"),
        ]:
            row = result(fixture)
            row["assess"]["decisions"][tick // 4][field] = value
            with (
                self.subTest(field=field, tick=tick),
                self.assertRaisesRegex(ValueError, error),
            ):
                run(row)
        for arm in ("defend", "assess"):
            del row[arm]["decisions"]
        with self.assertRaisesRegex(ValueError, "missing decision"):
            run(row)

    def test_legacy_friendly_fire_counters_remain_unknown_when_resuming(self):
        records = self.study(self.runner())["trials"]
        first, second, third = [
            record["comparison"]["paired_deltas"][0]["score"] for record in records
        ]
        del first["friendly_fire_minerals"]
        second["friendly_fire_minerals"]["army"] = 100
        self.assertIsNone(third["friendly_fire_minerals"]["army"])
        for rows in (records, records[::-1]):
            deltas = aggregate(rows)["deltas"]
            army = deltas["score"]["friendly_fire_minerals"]["army"]
            self.assertEqual((army["sum"], army["n"]), (100, 1))
            self.assertEqual(deltas["net_trade_including_friendly_fire"]["n"], 0)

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

    def test_skirmish_labels_and_cache_are_isolated_from_default(self):
        def fake(binary, *args, study, alternative, observe_until):
            self.assertEqual(observe_until, 12)
            return {
                "binary_sha256": sha(binary),
                "trials": [
                    result(fixture, alternative=alternative) for fixture in study
                ],
            }

        default = self.runner()
        assess = self.study(default)
        self.assertNotIn("alternative", assess["config"])
        skirmish_runner = Mock(side_effect=fake)
        skirmish = self.study(skirmish_runner, alternative="skirmish")
        self.assertEqual(skirmish_runner.call_args.kwargs["alternative"], "skirmish")
        self.assertEqual(skirmish["errors"], 0)
        self.assertEqual(skirmish["config"]["alternative"], "skirmish")
        self.assertEqual(skirmish["aggregate"]["changed_commands"], 3)
        comparison = skirmish["trials"][0]["comparison"]
        self.assertEqual(set(comparison["policies"]), {"defend", "skirmish"})
        self.assertEqual(comparison["paired_deltas"][0]["after"], "skirmish")
        aggregate = skirmish["aggregate"]["deltas"]["score"]["total_damage_dealt"][
            "life"
        ]
        self.assertIn("skirmish_higher", aggregate)
        self.assertNotIn("assess_higher", aggregate)
        self.assertNotEqual(
            Path(assess["trials"][0]["raw_batch"]).parent.parent,
            Path(skirmish["trials"][0]["raw_batch"]).parent.parent,
        )
        for left, right in zip(assess["trials"], skirmish["trials"], strict=True):
            self.assertEqual(
                left["comparison"]["defend_history_sha256"],
                right["comparison"]["defend_history_sha256"],
            )
        self.assertEqual(self.study(default), assess)
        self.assertEqual(self.study(skirmish_runner, alternative="skirmish"), skirmish)
        self.assertEqual(default.call_count, 2)
        self.assertEqual(skirmish_runner.call_count, 2)
        for mode in (
            "passive",
            "split-fire",
            "ranged-volley",
            "skip-duplicates",
            "focus-fire",
            "bonus-fire",
            "idle-attack-move",
            "covered-withdrawal",
            "exposed-volley",
            "exposed-withdrawal",
            "steady-fire",
            "stop-on-loss",
            "assess-raid",
            "break-off",
            "intercept",
            "coordinated-fire",
        ):
            alternative = self.study(fake, alternative=mode)
            self.assertEqual(alternative["errors"], 0)
            pair = alternative["trials"][0]["comparison"]["paired_deltas"][0]
            self.assertEqual((pair["before"], pair["after"]), ("defend", mode))

    def test_skirmish_rejects_assess_record_or_mislabeled_policy(self):
        def fake(binary, *args, study, **kwargs):
            wrong_policy = [
                result(fixture, alternative="skirmish") for fixture in study[1:]
            ]
            for row in wrong_policy:
                row["skirmish"]["policy"] = "assess"
            return {
                "binary_sha256": sha(binary),
                "trials": [result(study[0]), *wrong_policy],
            }

        summary = self.study(fake, alternative="skirmish")
        self.assertEqual(summary["errors"], 3)
        self.assertIn("only the skirmish alternative", summary["trials"][0]["error"])
        self.assertIn("skirmish report does not match", summary["trials"][1]["error"])
