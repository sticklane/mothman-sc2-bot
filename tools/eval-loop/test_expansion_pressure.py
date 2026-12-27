import copy
import unittest
from unittest.mock import patch

from expansion_pressure import (
    REQUIRED_SETTINGS,
    STRATEGY,
    WAVE_END,
    WAVE_START,
    compare,
    native_compare,
    native_front,
    native_scenario,
    native_wave_evidence,
)


def report():
    result = dict.fromkeys(REQUIRED_SETTINGS, False)
    result.update(
        expand=True,
        neural=True,
        binary_sha256="binary",
        replay_path="fake.SC2Replay",
        replay_sha256="digest",
        map_sha256="map",
        model_sha256={"neural": "weights1", "owm": "weights2"},
        player_id=1,
        loop_limit=12,
        end_tick=12,
        result="Limit",
        expansion_base=42,
        siege={"home": [10.5, 15.5], "waves": [{"tick": 4, "kind": 73}]},
        study={
            "start": 4,
            "frames": [
                {"tick": tick, "digest": str(tick), "commands": [], "units": []}
                for tick in range(0, 13, 4)
            ],
        },
        strategy=[
            {"tick": tick, **{key: [tick] for key in STRATEGY}}
            for tick in range(0, 12, 4)
        ],
        stats={
            "expansion_order": 4,
            "expansion_complete": None,
            "rejected": {},
            "delayed_errors": {},
        },
        checkpoints=[
            {
                "tick": 12,
                "halls": 1,
                "bases": [
                    {"assigned": 4, "in_transit": 0},
                    {"assigned": 1, "in_transit": 1},
                ],
                "workers": 4,
                "hidden_workers": 1,
                "gas_workers": 1,
                "minerals": 55,
                "gas": 5,
            }
        ],
        score={"collected_minerals": 300},
    )
    return result


def shadow_pair():
    treatment = report()
    control = copy.deepcopy(treatment)
    control.update(neural=False, shadow_models=True)
    return control, treatment


class ExpansionPressureTest(unittest.TestCase):
    def setUp(self):
        self.game = {
            **dict.fromkeys(("patch", "build", "map", "speed"), "fixed"),
            "bases": {"1": ["Protoss", 10, 15]},
            "result": [0, 0],
            "kills": [],
        }

    def test_identical_commands_are_reported_without_a_causal_change(self):
        control, treatment = shadow_pair()
        with patch("expansion_pressure.replay", return_value=self.game):
            result = compare(control, treatment)
        self.assertEqual(result["intervention"], "models")
        self.assertEqual(result["control"]["economy"]["mineral_workers"], 4)
        self.assertEqual(result["control"]["replay_sha256"], "digest")
        self.assertIsNone(result["first_command_change"]["tick"])
        self.assertEqual(result["treatment"]["economy"]["mining_halls"], 1)
        self.assertEqual(result["treatment"]["economy"]["workers"], 5)
        self.assertEqual(result["treatment"]["economy"]["collected_minerals"], 300)

    def test_mineral_support_reports_command_tail_and_errors(self):
        control = report()
        treatment = copy.deepcopy(control)
        treatment["mineral_support"] = True
        for match in (control, treatment):
            match["study"]["frames"][1]["commands"].append({"ability": 16, "code": 1})
        command = {"ability": 880, "code": 12}
        treatment["study"]["frames"][1]["commands"].append(command)
        treatment["stats"].update(rejected={"12": 1}, delayed_errors={"Other": 1})
        game = {**self.game, "kills": [[8, 1, "Probe", 10, 15, None, False]]}
        with patch("expansion_pressure.replay", side_effect=[self.game, game]):
            result = compare(control, treatment)
        self.assertEqual(result["intervention"], "mineral_support")
        self.assertEqual(result["first_command_change"]["tick"], 4)
        self.assertEqual(result["first_command_change"]["command_index"], 1)
        self.assertEqual(result["first_command_change"]["treatment"], [command])
        self.assertEqual(result["treatment"]["losses"]["worker_losses"], 1)
        self.assertEqual(
            result["treatment"]["rejected_commands"], [{"tick": 4, **command}]
        )
        self.assertEqual(result["treatment"]["delayed_errors"], {"Other": 1})

    def test_earlier_defeat_truncates_both_loss_histories(self):
        control, treatment = shadow_pair()
        treatment.update(result="Defeat", end_tick=8)
        treatment["study"]["frames"].pop()
        treatment["study"]["frames"][1]["commands"].append({"ability": 16, "code": 1})
        treatment["checkpoints"][0]["tick"] = 8
        game = {**self.game, "kills": [[9, 1, "Probe", 10, 15, None, False]]}
        defeat = {**self.game, "result": [2, 1]}
        with patch("expansion_pressure.replay", side_effect=[game, defeat]):
            result = compare(control, treatment)
        self.assertFalse(result["equal_end_tick"])
        self.assertEqual(result["control"]["losses"]["worker_losses"], 1)
        self.assertEqual(result["matched_losses"]["tick"], 8)
        self.assertEqual(
            result["matched_losses"]["control"]["losses"]["worker_losses"], 0
        )

    def test_rejects_provenance_and_wave_differences(self):
        for key, expected in (
            ("binary_sha256", "binary_sha256"),
            ("model_sha256", "model_sha256"),
            ("map_sha256", "map_sha256"),
            ("siege", "siege waves"),
        ):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, expected):
                control, treatment = shadow_pair()
                treatment[key] = {}
                compare(control, treatment)

    def test_rejects_observation_and_prediction_drift_at_first_changed_command(self):
        for field in ("digest", "prediction"):
            with (
                self.subTest(field=field),
                self.assertRaisesRegex(ValueError, "diverged.*4"),
            ):
                control, treatment = shadow_pair()
                treatment["study"]["frames"][1]["commands"] = [
                    {"ability": 880, "code": 1}
                ]
                if field == "digest":
                    treatment["study"]["frames"][1][field] = "other"
                else:
                    treatment["strategy"][1][field] = [100]
                compare(control, treatment)

    def test_rejects_result_only_drift_and_missing_strategy(self):
        control, treatment = shadow_pair()
        control["study"]["frames"][1]["commands"] = [{"ability": 880, "code": 1}]
        treatment["study"]["frames"][1]["commands"] = [{"ability": 880, "code": 12}]
        with self.assertRaisesRegex(ValueError, "command result diverged"):
            compare(control, treatment)
        treatment["strategy"].pop(1)
        with self.assertRaisesRegex(ValueError, "missing shared strategy"):
            compare(control, treatment)


class NativePressureTest(unittest.TestCase):
    def test_split_uses_two_targets_and_controls_share_the_start(self):
        split = native_scenario("split", "Terran")
        initial = [w for w in split["front"] if w["ally"]]
        self.assertEqual(len(initial), 2)
        for branch in ("quiet", "main", "natural", "held-out"):
            self.assertEqual(
                [w for w in native_scenario(branch, "Terran")["front"] if w["ally"]],
                initial,
            )
        one, two = split["natural"], split["advance_points"][0]
        orders = [
            [WAVE_START + 4, tag, one if tag <= 4 else two] for tag in range(1, 9)
        ]
        self.assertEqual(
            len(native_wave_evidence(split, {"advance_targets": orders})), 2
        )
        with self.assertRaisesRegex(ValueError, "duplicate"):
            native_wave_evidence(split, {"advance_targets": [*orders[:-1], orders[0]]})
        with self.assertRaisesRegex(ValueError, "misdirected"):
            native_wave_evidence(
                split, {"advance_targets": [*orders[:-1], [WAVE_START + 4, 8, one]]}
            )
        self.assertFalse(native_wave_evidence(native_scenario("quiet", "Terran"), {}))

    def test_only_local_return_orders_and_visible_attackers_count(self):
        units = [[1, False, 18, 0, 0, 100, 0, None]]
        units.extend([tag, False, 45, 1, 0, 45, 0, 1] for tag in range(2, 7))
        samples = [
            {"tick": tick, "units": units, "commands": []}
            for tick in range(0, WAVE_END + 1, 4)
        ]
        foe = [19, True, 105, 6, 0, 35, 0, None]
        frame = samples[WAVE_START // 4 + 1]
        frame.update(units=[*units, foe], enemy_cells=[[19, 1]])
        frame = samples[WAVE_START // 4 + 2]
        frame.update(units=[*units, foe], enemy_cells=[[19, 2]])
        samples[-1]["units"] = units[:-1]
        result = native_front(samples, {"kills": []}, 1, (0, 0), (25, 0), "Terran")
        self.assertEqual(result["first_visible_threat"], WAVE_START + 8)
        self.assertEqual(result["pre_wave_workers_targeting_hall"], 5)
        self.assertEqual(result["checkpoints"][-1]["workers_targeting_local_hall"], 4)
        self.assertEqual(result["checkpoints"][-1]["original_workers_alive"], 4)

    def test_comparison_rejects_branch_leak_and_preserves_paired_deltas(self):
        quiet = {
            "branch": "quiet",
            "shared_prefix": ["same"],
            "opening": {"roster_at_wave": {45: 12}},
            "economy": {"collected_minerals": 20},
            "fronts": {
                "main": {
                    "checkpoints": [
                        {
                            "tick": 20,
                            "original_workers_alive": 12,
                            "workers_targeting_local_hall": 8,
                            "live_local_halls": 1,
                        }
                    ]
                }
            },
        }
        split = copy.deepcopy(quiet)
        split.update(
            branch="split", economy={"collected_minerals": 6}, shared_prefix=["changed"]
        )
        split["opening"] = {"roster_at_wave": {45: 13}}
        with self.assertRaisesRegex(ValueError, "pre-wave roster"):
            native_compare([quiet, split])
        split["opening"] = quiet["opening"]
        split["fronts"]["main"]["checkpoints"][0]["original_workers_alive"] = 7
        _, result = native_compare([quiet, split])
        self.assertEqual(result["economy_vs_quiet"], {"collected_minerals": -14})
        self.assertEqual(result["first_observation_difference_from_reference"], 0)
        self.assertEqual(
            result["fronts"]["main"]["checkpoints_vs_quiet"][0][
                "original_workers_alive"
            ],
            -5,
        )


if __name__ == "__main__":
    unittest.main()
