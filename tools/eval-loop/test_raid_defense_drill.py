import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from native_opening import sha256
from raid_defense_drill import run


class RaidDefenseDrillTest(unittest.TestCase):
    def setUp(self):
        self.arena = Path(self.enterContext(tempfile.TemporaryDirectory()))
        maps = self.arena / "maps"
        maps.mkdir()
        self.map = maps / "Raid.SC2Map"
        self.map.write_bytes(b"map")
        self.binary = self.arena / "host"
        self.binary.write_bytes(b"host")
        self.raider = self.arena / "guest"
        self.raider.write_bytes(b"guest")
        self.out = self.arena / "out"
        self.meta = {
            "map": self.map.name,
            "target_home": [10, 12],
            "target_natural": [16, 20],
            "offset_origin": "target_home",
            "seed": 789,
            "caps": [540.0, 260, 900],
            "difficulty": 6,
            "limit": 6800,
        }
        self.waves = [
            {"tick": 5000, "kind": 49, "count": 1, "dx": 8.0, "dy": 12.0, "ally": False}
        ]
        self.cpu = self.enterContext(
            patch("raid_defense_drill.run_match", side_effect=self.cpu_report)
        )
        self.duel = self.enterContext(
            patch("raid_defense_drill.run_duel", side_effect=self.duel_report)
        )
        self.review = self.enterContext(
            patch("raid_defense_drill.review", return_value={"paired": True})
        )

    def report(
        self, seed, replay, guard, early_pair=False, boost_pair=False, guard_step=False
    ):
        replay.write_bytes(b"native replay fixture")
        return {
            "binary_sha256": sha256(self.binary),
            "map_sha256": sha256(self.map),
            "seed": seed,
            "replay_path": str(replay),
            "replay_sha256": sha256(replay),
            "guard_expansion": guard,
            **({"early_pair": True} if early_pair else {}),
            **({"boost_pair": True} if boost_pair else {}),
            **({"guard_step": True} if guard_step else {}),
            "study": {
                "frames": [
                    {
                        "tick": 5000,
                        "units": [
                            [1, False, 59, 10, 12, 2000],
                            [2, False, 59, 16, 20, 1900],
                        ],
                    }
                ]
            },
        }

    def cpu_report(self, *args, **kwargs):
        return {
            **self.report(
                args[3],
                kwargs["replay"],
                kwargs["guard_expansion"],
                kwargs.get("early_pair", False),
                kwargs.get("boost_pair", False),
                kwargs.get("guard_step", False),
            ),
            "siege": {"home": self.meta["target_home"]},
        }

    def duel_report(self, *args, **kwargs):
        host = self.report(
            kwargs["seed"],
            kwargs["replay"],
            kwargs["guard_expansion"],
            kwargs.get("early_pair", False),
            kwargs.get("boost_pair", False),
            kwargs.get("guard_step", False),
        )
        host["raid_sha256"] = sha256(kwargs["raid"])
        guest = {
            "binary_sha256": sha256(self.raider),
            "map_sha256": sha256(self.map),
            "raid_sha256": host["raid_sha256"],
        }
        return {"host": host, "guest": guest}

    def run_pair(self, **kwargs):
        return run(self.waves, self.meta, self.binary, self.arena, self.out, **kwargs)

    def read(self, name):
        return json.loads((self.out / name).read_text())

    def test_time_shift_preserves_intervals_and_checks_the_shifted_anchor(self):
        self.waves[0]["tick"] = 5224
        self.waves.append(dict(self.waves[0], tick=5300))
        for bad in (2, -5224, 5000):
            with self.assertRaises(ValueError):
                self.run_pair(shift_loops=bad)
        self.duel.assert_not_called()
        self.cpu.assert_not_called()
        self.run_pair(shift_loops=-224)
        self.assertEqual([w["tick"] for w in self.read("waves.json")], [5000, 5076])
        self.assertEqual(self.read("spec.json")["shift_loops"], -224)
        self.assertEqual(self.waves[0]["tick"], 5224)

    def test_cpu_forwards_shared_setup_offsets_all_waves_and_changes_only_guard(self):
        self.assertEqual(self.run_pair(dx=1, dy=-2), {"paired": True})
        self.duel.assert_not_called()
        original = self.waves[0]
        shifted = {**original, "dx": 9.0, "dy": 10.0}
        self.assertEqual(self.read("waves.json"), [shifted])
        self.assertEqual((original["dx"], original["dy"]), (8.0, 12.0))
        for call, name in zip(
            self.cpu.call_args_list, ("control", "candidate"), strict=True
        ):
            self.assertEqual(
                call.args,
                (
                    self.binary,
                    self.map,
                    "Protoss",
                    789,
                    [540, 260, 900],
                    "Terran",
                    6,
                    6800,
                ),
            )
            self.assertEqual(
                call.kwargs,
                {
                    "gas": True,
                    "expand": True,
                    "study_from": 4,
                    "timeout": 180,
                    "replay": self.out / f"{name}.SC2Replay",
                    "waves": [shifted],
                    "guard_expansion": name == "candidate",
                },
            )
        self.review.assert_called_once_with(
            self.read("control.json"), self.read("candidate.json")
        )
        self.assertEqual(self.read("comparison.json"), {"paired": True})
        with self.assertRaises(FileExistsError):
            self.run_pair()
        self.assertEqual(self.cpu.call_count, 2)

    def test_duel_uses_scripted_raider_and_saves_each_full_duel(self):
        self.run_pair(
            raider=self.raider, focus=True, seed=817, caps=[400, 200, 800], limit=6500
        )
        self.cpu.assert_not_called()
        self.assertEqual(
            self.read("raid.json"),
            {"waves": self.waves, "home": [10, 12], "natural": [16, 20], "focus": True},
        )
        for call, name in zip(
            self.duel.call_args_list, ("control", "candidate"), strict=True
        ):
            self.assertEqual(call.args, (self.binary, self.map))
            self.assertEqual(
                call.kwargs,
                {
                    "host_race": "Protoss",
                    "guest_race": "Terran",
                    "seed": 817,
                    "caps": [400, 200, 800],
                    "loop_limit": 6500,
                    "raid": self.out / "raid.json",
                    "guest_binary": self.raider,
                    "timeout": 180,
                    "gas": True,
                    "expand": True,
                    "study_from": 4,
                    "guard_expansion": name == "candidate",
                    "replay": self.out / f"{name}.SC2Replay",
                },
            )
            self.assertEqual(
                self.read(f"{name}.duel.json")["host"], self.read(f"{name}.json")
            )
        self.review.assert_called_once()

    def test_rejects_missing_natural_at_first_wave_before_review(self):
        self.meta["target_natural"] = [16, 19]
        with self.assertRaisesRegex(
            ValueError, "both anchored Nexuses at first wave loop 5000"
        ):
            self.run_pair()
        self.cpu.assert_called_once()
        self.review.assert_not_called()

    def test_early_pair_retains_guard_and_enables_only_candidate_in_cpu_and_duel(self):
        for name, engine, options in (
            ("cpu", self.cpu, {}),
            ("duel", self.duel, {"raider": self.raider}),
        ):
            with self.subTest(name=name):
                self.out = self.arena / name
                self.run_pair(early_pair=True, **options)
                control, experiment = engine.call_args_list
                self.assertEqual(control.args[0], self.binary)
                self.assertEqual(experiment.args[0], self.binary)
                self.assertIs(control.kwargs["guard_expansion"], True)
                self.assertIs(experiment.kwargs["guard_expansion"], True)
                self.assertNotIn("early_pair", control.kwargs)
                self.assertIs(experiment.kwargs["early_pair"], True)
                self.assertFalse(self.read("control.json").get("early_pair", False))
                self.assertIs(self.read("candidate.json")["early_pair"], True)
                self.assertEqual(self.read("spec.json")["experiment"], "early_pair")

    def test_rejects_candidate_that_did_not_report_early_pair(self):
        def missing_early_pair(*args, **kwargs):
            report = self.cpu_report(*args, **kwargs)
            report.pop("early_pair", None)
            return report

        self.cpu.side_effect = missing_early_pair
        with self.assertRaisesRegex(
            ValueError, "candidate did not use its assigned early pair policy"
        ):
            self.run_pair(early_pair=True)
        self.review.assert_not_called()

    def test_boost_pair_keeps_guards_in_both_arms_and_boosts_only_candidate(self):
        for name, engine, options in (
            ("cpu", self.cpu, {}),
            ("duel", self.duel, {"raider": self.raider}),
        ):
            with self.subTest(name=name):
                self.out = self.arena / name
                self.run_pair(boost_pair=True, **options)
                control, candidate = engine.call_args_list
                self.assertIs(control.kwargs["guard_expansion"], True)
                self.assertIs(candidate.kwargs["guard_expansion"], True)
                self.assertNotIn("boost_pair", control.kwargs)
                self.assertIs(candidate.kwargs["boost_pair"], True)
                self.assertNotIn("early_pair", candidate.kwargs)
                self.assertEqual(self.read("spec.json")["experiment"], "boost_pair")
                self.assertIs(self.read("candidate.json")["boost_pair"], True)

    def test_pair_experiments_are_mutually_exclusive(self):
        for options in (
            {"early_pair": True, "boost_pair": True},
            {"guard_step": True, "boost_pair": True},
            {"guard_step": True, "early_pair": True},
        ):
            with (
                self.subTest(options=options),
                self.assertRaisesRegex(ValueError, "choose either"),
            ):
                self.run_pair(**options)
        self.cpu.assert_not_called()
        self.duel.assert_not_called()

    def test_guard_step_keeps_guards_in_both_arms_and_changes_only_candidate(self):
        for name, engine, options in (
            ("cpu", self.cpu, {}),
            ("duel", self.duel, {"raider": self.raider}),
        ):
            with self.subTest(name=name):
                self.out = self.arena / name
                self.run_pair(guard_step=True, **options)
                control, candidate = engine.call_args_list
                self.assertIs(control.kwargs["guard_expansion"], True)
                self.assertIs(candidate.kwargs["guard_expansion"], True)
                self.assertNotIn("guard_step", control.kwargs)
                self.assertIs(candidate.kwargs["guard_step"], True)
                self.assertEqual(self.read("spec.json")["experiment"], "guard_step")
                self.assertIs(self.read("candidate.json")["guard_step"], True)

    def test_rejects_changed_guest_binary_before_review(self):
        def wrong_guest(*args, **kwargs):
            report = self.duel_report(*args, **kwargs)
            report["guest"]["binary_sha256"] = "wrong binary"
            return report

        self.duel.side_effect = wrong_guest
        with self.assertRaisesRegex(ValueError, "raider, map or raid differs"):
            self.run_pair(raider=self.raider)
        self.duel.assert_called_once()
        self.review.assert_not_called()

    def test_rejects_focus_without_a_raider_and_invalid_wave_ticks_before_launch(self):
        with self.assertRaisesRegex(ValueError, "--focus requires --raider"):
            self.run_pair(focus=True)
        self.waves[0]["tick"] = 6800
        with self.assertRaisesRegex(ValueError, "between study start and limit"):
            self.run_pair()
        self.assertFalse(self.out.exists())
        self.cpu.assert_not_called()
        self.duel.assert_not_called()
