import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import departure_drill as drill


class MatchedDrill(unittest.TestCase):
    def test_layouts_and_wave_clock(self):
        cases = json.loads(drill.CASES.read_text())
        self.assertEqual(len(cases), 20)
        for side in ("nw", "se"):
            self.assertTrue(cases["crossfire-" + side]["waves"][-1]["home"])
            self.assertTrue(cases["raid-" + side]["waves"][-2]["home"])
            self.assertEqual(
                cases["mobile-" + side]["waves"], cases["factory-" + side]["waves"][:-1]
            )
            self.assertEqual(cases["factory-" + side]["race"], "Terran")
            self.assertEqual(cases["pursuit-" + side]["opponent"], "Zerg")
        for name, case in cases.items():
            waves = case["waves"]
            self.assertTrue(waves)
            self.assertTrue(
                all(
                    w["tick"] % 4 == 0 and 4 <= w["tick"] < case["limit"] for w in waves
                )
            )
            other = cases[name[:-2] + ("se" if name.endswith("nw") else "nw")]
            self.assertNotEqual(case["anchor"], other["anchor"])
            self.assertEqual(
                [[w["kind"], w["count"], w["tick"]] for w in waves],
                [[w["kind"], w["count"], w["tick"]] for w in other["waves"]],
            )

    @patch("departure_drill.resolve_map", return_value="map")
    @patch("departure_drill.run_match")
    @patch("departure_drill.compare", return_value={"total_delta": 1})
    def test_spawns_must_match_and_output_is_immutable(self, compare, run, _):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            out = root / "paired"
            args = ("siege", root, out, "screen-nw", [1, 2, 3])
            run.return_value = {"siege": {"anchor": [33.5, 138.5]}}
            result = drill.pair(*args, shelter=True)
            self.assertEqual(json.loads(result.read_text())["case"], "screen-nw")
            a, b = run.call_args_list
            self.assertEqual(a.args, b.args)
            self.assertTrue(a.kwargs["shelter"] and b.kwargs["shelter"])
            self.assertFalse(a.kwargs["wait_for_support"])
            self.assertTrue(b.kwargs["wait_for_support"])
            self.assertNotEqual(a.kwargs["replay"], b.kwargs["replay"])
            with self.assertRaises(FileExistsError):
                drill.pair(*args)
            run.return_value = {"siege": {"anchor": [142.5, 33.5]}}
            with self.assertRaisesRegex(ValueError, "spawn"):
                drill.pair("siege", root, root / "wrong", "screen-nw", [1, 2, 3])
            compare.assert_called_once()

    @patch("departure_drill.resolve_map", return_value="map")
    @patch("departure_drill.run_match")
    @patch("departure_drill.compare_builds", return_value={})
    def test_build_pair_fixes_policy_and_uses_the_true_opponent(self, compare, run, _):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            run.return_value = {"siege": {"anchor": [142.5, 33.5]}}
            drill.pair(
                "after",
                root,
                root / "pair",
                "pursuit-se",
                [1, 2, 3],
                baseline_binary="before",
            )
            a, b = run.call_args_list
            self.assertEqual((a.args[0], b.args[0]), ("before", "after"))
            self.assertEqual(a.args[1:], b.args[1:])
            self.assertEqual((a.args[2], a.args[5]), ("Protoss", "Zerg"))
            self.assertTrue(
                a.kwargs["wait_for_support"] and b.kwargs["wait_for_support"]
            )
            compare.assert_called_once()
            run.reset_mock()
            drill.pair(
                "after",
                root,
                root / "early",
                "pursuit-se",
                [1, 2, 3],
                baseline_binary="before",
                loop_limit=11000,
                last_wave_offset=-224,
                production=True,
            )
            self.assertTrue(compare.call_args.kwargs["production"])
            for call in run.call_args_list:
                self.assertEqual(call.args[-1], 11000)
                self.assertEqual(call.kwargs["waves"][-1]["tick"], 5528)
            for shift in (-600, 1, 3200):
                with self.assertRaisesRegex(ValueError, "wave timing"):
                    drill.pair(
                        "after",
                        root,
                        root / "bad",
                        "pursuit-se",
                        [1, 2, 3],
                        baseline_binary="before",
                        last_wave_offset=shift,
                    )
