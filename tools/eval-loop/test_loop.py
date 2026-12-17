import json
import tempfile
import unittest
from pathlib import Path

from ladder_worker import _runner, record_random_starts
from loop import HOME, add_practice, compare, plan, previous_losses, read


class LoopTests(unittest.TestCase):
    def test_recheck_only_latest_comparable_losses(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for job, scores in [
                ("001-target", {"old": -1}),
                ("002-target", {"resolved": -1, "keep": -0.5, "retired": -1}),
                ("003-drill", {"resolved": 0, "keep": None, "new": -1}),
            ]:
                (root / job).mkdir()
                (root / job / "comparison.json").write_text(
                    json.dumps([{"id": k, "delta": v} for k, v in scores.items()])
                )
            (root / "004-target").mkdir()
            self.assertEqual(
                dict(previous_losses(root, {"resolved", "keep", "new", "old"})),
                {"new": "003-drill", "keep": "002-target"},
            )

    def test_rotate_pressure_drills_preserving_anchor_and_general_coverage(self):
        item = {"games": 3, "match": "TvZ", "threat": "Zergling"}
        priority = dict(item, parallel=["field"], examples=[{"tick": 6300}])
        items = {
            "other": item,
            "rare": dict(item, games=2),
            "unknown": priority,
            **dict.fromkeys("abcdef", priority),
        }
        for block, new in [(0, "bcd"), (1, "efb")]:
            picks = {"a": ["anchor"]}
            evidence = add_practice(picks, items.keys() - {"unknown"}, items, block)
            self.assertEqual(set(picks), {"a", "other", *new})
            self.assertEqual(picks.keys(), evidence.keys())
            self.assertEqual(picks["a"], ["anchor", "parallel/TvZ/Zergling"])
            self.assertEqual(evidence["a"]["examples"], [{"tick": 6300}])
        self.assertEqual(len(add_practice({}, set("abcdef"), items, 0)), 4)

    @unittest.skipUnless(
        (HOME.parent / "bots/roster.json").is_file(), "needs local arena roster"
    )
    def test_rotation(self):
        def make(n, path):
            return plan(
                Path.home() / "repos/mothman-sc2-bot",
                HOME.parent,
                [path],
                n,
                read(HOME / "policy.json"),
                read(HOME / "incidents.json"),
            )

        a = make(0, "lib/macro/econ.rkt")
        b = make(1, "lib/tactics/transport.rkt")
        self.assertEqual(a, make(0, "lib/macro/econ.rkt"))
        self.assertEqual(a["screen"]["matches"][:3], b["screen"]["matches"][:3])
        self.assertNotEqual(a["screen"], b["screen"])
        for i in read(HOME / "incidents.json"):
            if i["status"] == "active":
                for x in [a, b]:
                    self.assertTrue(
                        {i["scenario"], i["control"]}
                        <= set(x["drills"]["scenario_ids"])
                    )
        self.assertFalse(
            {r["opponent"] for r in a["screen"]["matches"]}
            & {r["opponent"] for r in a["confirm"]["matches"]}
        )
        entries = {f"Mothman-{race}{v}" for race in "PTZX" for v in ("", "2", "C")}
        self.assertCountEqual((r["bot"] for r in a["screen"]["matches"]), entries)
        self.assertCountEqual(
            ((r["bot"], r["opponent"]) for r in a["confirm"]["matches"]),
            [
                (b, o)
                for b in entries
                for o in read(HOME / "policy.json")["confirmation_opponents"]
            ],
        )

    def test_v2_uses_own_standard_entrypoint_and_preserves_native_definitions(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "tools").mkdir()
            variants = {
                "Mothman-" + slot: {
                    "race": race,
                    "bot_path": race + ".rkt",
                    "cheese_mode": False,
                }
                for slot, race in zip("PTZX", "PTZR", strict=True)
            }
            variants["Mothman-P2"] = {"bot_path": "special.rkt"}
            (root / "tools/run-local-sc2-arena.py").write_text(
                f"MOTHMAN_VARIANTS = {variants!r}"
            )
            resolved = _runner(root).MOTHMAN_VARIANTS
            self.assertEqual(resolved["Mothman-P2"], variants["Mothman-P2"])
            for slot in "TZX":
                name = "Mothman-" + slot
                self.assertEqual(
                    resolved[name + "2"], {**variants[name], "base_zip": name}
                )
                self.assertEqual(resolved[name], variants[name])

    def test_compare(self):
        def arm(seed=3, **kwargs):
            m = {
                "bot1": "A",
                "bot2": "B",
                "map": "M",
                "random_seed": seed,
                "p1_start_xy": [1, 2],
                "p2_start_xy": [3, 4],
                "bot2_race": "P",
                "our_telemetry": {"actual_race_played": "Zerg"},
                "game_steps": 100,
                "raw_result": "Player1Win",
                "exit_code": 0,
            }
            return {
                "image": "image",
                "max_game_time": 200,
                "max_frame_time": 0,
                "timeout_sec": 20,
                "mothman_mode": "zip",
                "concurrency": 1,
                "matches": [{**m, **kwargs}],
            }

        self.assertEqual(compare(arm(), arm(raw_result="Player2Win"))["delta"], -1)
        for b in [
            arm(4),
            arm(p1_start_xy=[3, 4]),
            arm(game_steps=200),
            arm(timed_out=True),
            arm(raw_result="Player1Crash"),
            arm(raw_result="Player2Crash"),
            arm(our_telemetry={}),
        ]:
            self.assertEqual(compare(arm(), b)["valid"], 0)
        # The declared opponent stays Random. Use only the observed starts
        # stamped from each arm's own replay and reject stale evidence.
        from unittest.mock import patch

        def random_arm(path, bases, names=None):
            game = {
                "names": names or ["A", "B"],
                "bases": {"1": bases[0], "2": bases[1]},
                "born": [[0, i, "Drone"] for i in (1, 2) for _ in range(12)],
            }
            doc = arm(bot2_race="R", replay_path=str(path))
            with patch("play_review.parse", return_value=game):
                record_random_starts(doc, path.parent)
            return doc

        with tempfile.TemporaryDirectory() as folder:
            a_path = Path(folder) / "a"
            b_path = Path(folder) / "b"
            a_path.write_bytes(b"baseline")
            b_path.write_bytes(b"candidate")
            bases = [["Z", 16, 42], ["P", 78, 91]]
            left = random_arm(a_path, bases)
            right = random_arm(b_path, bases)
            self.assertEqual(compare(left, right)["valid"], 1)
            self.assertEqual(left["matches"][0]["bot2_race"], "R")
            for changed in (
                random_arm(b_path, [bases[0], ["T", 78, 91]]),
                random_arm(b_path, [bases[0], ["P", 60, 91]]),
                random_arm(b_path, [["T",16,42], bases[1]]),
                random_arm(b_path, bases, ["A","other"]),
                arm(bot2_race="R"),
                arm(bot2_race="P"),
            ):
                self.assertEqual(compare(left, changed)["valid"], 0)
            b_path.write_bytes(b"replaced")
            self.assertEqual(compare(left, right)["valid"], 0)
        b = arm()
        b["matches"] *= 2
        self.assertEqual(compare(arm(), b)["valid"], 0)
        with self.assertRaises(ValueError):
            compare(arm(), dict(arm(), image="other"))


if __name__ == "__main__":
    unittest.main()
