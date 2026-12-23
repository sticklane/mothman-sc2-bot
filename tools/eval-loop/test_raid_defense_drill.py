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

    def report(self, seed, replay, guard):
        replay.write_bytes(b"native replay fixture")
        return {
            "binary_sha256": sha256(self.binary),
            "map_sha256": sha256(self.map),
            "seed": seed,
            "replay_path": str(replay),
            "replay_sha256": sha256(replay),
            "guard_expansion": guard,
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
            **self.report(args[3], kwargs["replay"], kwargs["guard_expansion"]),
            "siege": {"home": self.meta["target_home"]},
        }

    def duel_report(self, *args, **kwargs):
        host = self.report(kwargs["seed"], kwargs["replay"], kwargs["guard_expansion"])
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
