import contextlib
import hashlib
import io
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from drill_orders import attack_summary, compare, main, plan, recorded_window, stage


class DrillOrders(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.replay = root / "game.SC2Replay"
        self.replay.write_bytes(b"fixture")
        self.folder = root / "capture"
        stage(self.folder, self.replay, "Terran", 2, 8, 4, 16)
        self.inputs = plan(self.folder, None, "Terran", 4, 12)

    def test_jump_counts_only_unmatched_direct_attack_proposals(self):
        attack = {
            "source": "tactical-viewport",
            "ability": 23,
            "target": 81,
            "units": [1, 2],
        }
        frame = {
            "focus": "base-build",
            "moved": True,
            "fixated": False,
            "proposals": [attack, dict(attack, target=0), dict(attack, source="macro")],
            "commands": [dict(attack, units=[3]), dict(attack, target=82)],
        }
        matched = dict(frame, commands=[dict(attack, units=[i]) for i in (1, 2)])
        self.assertEqual(
            attack_summary(
                [frame, matched, dict(frame, moved=False), dict(frame, fixated=True)]
            ),
            {
                "direct_attacks": 4,
                "sent_for_any_unit": 1,
                "unsent_during_jump_by_focus": {"base-build": 1},
            },
        )

    def test_attention_keeps_history_and_requires_continuous_output(self):
        args = [
            "drill_orders",
            "attention",
            "snapshot",
            str(self.folder),
            "--race",
            "Terran",
            "--since",
            "8",
            "--until",
            "12",
            "--macro",
        ]
        rows = [{"frames": [{"tick": t, "proposals": []} for t in (8, 12)]}]
        out = io.StringIO()
        with (
            patch("sys.argv", args),
            patch("drill_orders.run", return_value=rows) as replay,
            contextlib.redirect_stdout(out),
        ):
            main()
            self.assertEqual(
                json.loads(out.getvalue())[0]["summary"]["direct_attacks"], 0
            )
            snapshot, inputs = replay.call_args.args
            self.assertEqual(snapshot, Path("snapshot"))
            self.assertEqual(inputs["games"][0]["ticks"], [4, 8, 12])
            self.assertEqual(inputs["attention_since"], 8)
            self.assertTrue(inputs["allow_macro"])
            self.assertFalse(inputs["include_setup_deaths"])
            rows[0]["frames"].pop()
            with self.assertRaisesRegex(ValueError, "incomplete attention trace"):
                main()
            args[args.index("8")] = "7"
            with (
                contextlib.redirect_stderr(io.StringIO()),
                self.assertRaises(SystemExit),
            ):
                main()
            self.assertEqual(replay.call_count, 2)

    def test_staging(self):
        (game,) = self.inputs["games"]
        self.assertEqual(game["ticks"], [4, 8, 12])
        self.assertEqual(game["side"], 2)
        name = hashlib.sha256(b"fixture").hexdigest() + "-2"
        self.assertEqual(Path(game["data"]), self.folder / name / "data.pb")
        self.assertEqual((self.folder / (name + ".SC2Replay")).read_bytes(), b"fixture")
        self.assertTrue((self.folder / "observe_workers.py").is_file())
        with self.assertRaises(FileExistsError):
            stage(self.folder, self.replay, "Terran", 2, 8, 4, 16)

    def test_reject_missing_history_and_incorrect_race(self):
        with self.assertRaises(ValueError):
            plan(self.folder, None, "Zerg", 4, 12)
        with self.assertRaises(ValueError):
            plan(self.folder, None, "Terran", 4, 4)
        path = self.folder / "contacts.json"
        data = json.loads(path.read_text())
        data["games"][0]["wire_ticks"].remove(4)
        path.write_text(json.dumps(data))
        with self.assertRaises(ValueError):
            plan(self.folder, None, "Terran", 4, 12)

    def test_first_changed_order_includes_release_but_excludes_setup(self):
        a = [[[1], [2], []]]
        b = [[[], [], [3]]]
        (row,) = compare(self.inputs, a, b)
        self.assertEqual(row["changed"], 2)
        self.assertEqual(row["first"], {"tick": 8, "baseline": [2], "candidate": []})
        self.assertEqual(row["baseline_commands"], 1)
        self.assertEqual(row["candidate_commands"], 1)
        (row,) = compare(self.inputs, a, a)
        self.assertEqual(row["changed"], 0)
        self.assertIsNone(row["first"])

    def test_recorded_orders_use_next_step_and_distinguish_missing_window(self):
        a = [[[], [], []]]
        b = [[[], [1], []]]
        empty = {"through": 12, "commands": []}
        with patch("drill_orders.recorded_window", return_value=empty) as read:
            (row,) = compare(self.inputs, a, b, recorded=True)
            read.assert_called_once_with(self.inputs["games"][0], 8)
            self.assertEqual(row["first"]["recorded"], empty)
        (row,) = compare(self.inputs, a, [[[], [], [1]]], recorded=True)
        self.assertIsNone(row["first"]["recorded"])

    def test_recorded_commands_exclude_old_actions_and_camera_moves(self):
        with patch.dict(os.environ, PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION="python"):
            try:
                from s2clientprotocol import sc2api_pb2 as sc
            except ImportError:
                self.skipTest("requires the arena replay libraries")
        game = self.inputs["games"][0]
        response = sc.Response()
        obs = response.observation
        obs.observation.game_loop = 12
        obs.observation.player_common.player_id = 2
        obs.actions.add(game_loop=10).action_raw.camera_move.center_world_space.x = 20
        for tick in (8, 9, 12):
            cmd = obs.actions.add(game_loop=tick).action_raw.unit_command
            cmd.unit_tags.extend([23, 11])
            cmd.ability_id = 16
            cmd.target_world_space_pos.x = 39
        folder = Path(game["path"])
        folder.mkdir(exist_ok=True)
        (folder / "12.pb").write_bytes(response.SerializeToString())
        commands = recorded_window(game, 8)["commands"]
        self.assertEqual([c["loop"] for c in commands], [9, 12])
        self.assertEqual(commands[0]["units"], [11, 23])
        self.assertEqual(commands[0]["x"], 39)
        with self.assertRaises(ValueError):
            recorded_window(dict(game, side=1), 8)

    def test_setup_deaths_are_opt_in_and_scoped_to_requested_builds(self):
        def orders(repo, inputs):
            self.assertEqual(inputs["allow_macro"], mode == "baseline")
            include = inputs["include_setup_deaths"]
            return [[[int(include)]] * 3]

        argv = [
            "drill_orders",
            "compare",
            "old",
            "new",
            str(self.folder),
            "--race",
            "Terran",
            "--until",
            "12",
        ]
        for mode in ("neither", "baseline", "both"):
            args = [] if mode == "neither" else ["--include-setup-deaths", mode]
            if mode == "baseline":
                args.append("--macro")
            out = io.StringIO()
            with (
                patch("sys.argv", argv + args),
                patch("drill_orders.run", orders),
                contextlib.redirect_stdout(out),
            ):
                main()
            (row,) = json.loads(out.getvalue())
            self.assertEqual(row["include_setup_deaths"], mode)
            self.assertEqual(row["allow_macro"], mode == "baseline")
            if mode == "baseline":
                self.assertEqual(
                    row["first"], {"tick": 8, "baseline": [1], "candidate": [0]}
                )
            else:
                self.assertIsNone(row["first"])

    def test_missing_output_is_an_error(self):
        with self.assertRaises(ValueError):
            compare(self.inputs, [[[], [], []]], [[[]]])
        with self.assertRaises(ValueError):
            compare(self.inputs, [], [])


if __name__ == "__main__":
    unittest.main()
