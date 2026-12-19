import json
import tempfile
import unittest
from pathlib import Path

from ladder_worker import _runner, record_random_starts
from loop import HOME, add_practice, compare, plan, previous_losses, read


class LoopTests(unittest.TestCase):
    def test_target_supplement_is_frozen_bounded_and_rotates_past_passing_cases(self):
        from unittest.mock import patch

        import pair
        from loop import digest

        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            leads = root / "runtime/play/decisions/ladder-drills.json"
            for p in (leads.parent, root / "tools", root / "job", root / "next", root / "last"):
                p.mkdir(parents=True)
            rows = [{"id": k, "patterns": ["ladder-defense"]} for k in "abcde"]
            pair.save(root / "tools/arena-scenarios.json", {"scenarios": rows})
            pair.save(root / "details.json", {"catalog": digest(rows), "practice_rotation": True})
            pair.save(root / "drills.json", {"scenario_ids": ["a"]})
            (root / "ready").touch()
            items = {
                s["id"]: {"games": 5, "matching_games": 1, "credited": 1, "scenario": digest(s)}
                for s in rows
            }
            items["b"]["scenario"] = "stale"
            items["e"]["games"] = 2
            pair.save(leads, items)
            done = {"starts": 3, "last": "01", "retest": False}
            with patch.object(pair,"HOME",root), patch("situation_exposure.drill_progress") as history:
                history.return_value = {"c": done}
                ids = pair.target_ids(root,root,root / "job")
                self.assertEqual(read(ids)["scenario_ids"], ["a","d"])
                self.assertEqual(set(history.call_args.args[2]), {"c","d"})
                history.return_value = {"d": done}
                self.assertEqual(pair.target_ids(root,root,root / "job"), ids)
                self.assertEqual(read(ids)["scenario_ids"], ["a","d"])
                self.assertEqual(read(pair.target_ids(root,root,root / "next"))["scenario_ids"], ["a","c"])
                history.return_value = {"d": done, "c": done}
                self.assertEqual(pair.target_ids(root,root,root / "last"), root / "drills.json")

    def test_old_target_gets_one_recheck_frozen_for_both_arms(self):
        from unittest.mock import patch

        import pair
        from loop import digest

        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            out = root / "job"
            for folder in [out, root / "runtime/play/decisions", root / "tools"]:
                folder.mkdir(parents=True)
            catalog = [{"id": k} for k in "abcde"]
            pair.save(root / "tools/arena-scenarios.json", {"scenarios": catalog})
            pins = {"catalog": digest(catalog), "replay_evidence": {"a": {}}}
            pair.save(root / "details.json", pins)
            ids = root / "drills.json"
            pair.save(ids, {"scenario_ids": ["a"]})
            (root / "ready").touch()
            picks = {k: {"games": 3 if k != "e" else 2} for k in "abcde"}
            pair.save(root / "runtime/play/decisions/practice.json", picks)
            reports = {
                "b": {"last": "03", "retest": True},
                "c": {"last": "02", "retest": True},
                "d": {"last": "01", "retest": False},
            }
            with (
                patch("pair.HOME", root),
                patch(
                    "situation_exposure.drill_progress", return_value=reports
                ) as progress,
            ):
                selected = pair.target_ids(root, root, out)
                self.assertEqual(set(progress.call_args.args[2]), set("bcd"))
                self.assertEqual(read(selected)["scenario_ids"], ["a", "c"])
                self.assertEqual(read(ids)["scenario_ids"], ["a"])
                self.assertEqual(pair.target_ids(root, root, out), selected)
                pair.save(root / "details.json", dict(pins, practice_rotation=True))
                self.assertEqual(pair.target_ids(root, root, root), ids)
                progress.assert_called_once()

    def test_retest_oldest_issue_without_starving_rotation(self):
        item = {"games": 4, "match": "PvT", "threat": "Reaper"}
        items = {k: dict(item, parallel=["field"]) for k in "abcdef"}
        items["other"] = item
        for k, stamp in [("e", "02"), ("f", "01")]:
            items[k]["practice_history"] = {"last": stamp, "retest": True}
        covered = set()
        for block in range(3):
            picks = add_practice({}, set(items), items, block)
            self.assertEqual(len(picks), 4)
            self.assertIn("other", picks)
            self.assertIn("f", picks)
            covered.update(picks)
        self.assertEqual(covered, set(items))
        items["f"]["practice_history"]["last"] = "03"
        self.assertIn("e", add_practice({}, set(items), items, 0))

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

    def test_selfplay_rotation_and_capacity(self):
        from pair import add_selfplay

        policy = read(HOME / "policy.json")
        held = policy["confirmation_maps"][0]
        levels = ["first", "second", held]
        regular = [{"profile": n} for n in range(3)] + [{"retry": "fixed"}]

        def batch(n, workers=6):
            doc = {"matches": regular.copy()}
            add_selfplay(doc, policy, levels, n, workers)
            self.assertEqual(doc["matches"][:4], regular)
            return doc["matches"][4:]

        self.assertFalse(batch(0, 3))
        self.assertEqual(len(batch(0, 5)), 1)
        self.assertEqual(batch(3), batch(3))
        rows = [item for n in range(18) for item in batch(n)]
        self.assertEqual(len(rows), 36)
        self.assertEqual(
            {(x["bot"][8:], x["opponent"][8]) for x in rows},
            {(slot, race) for slot in policy["slots"] for race in "PTZ"},
        )
        for item in rows:
            self.assertNotEqual(item["bot"], item["opponent"])
            self.assertNotEqual(item["map"], held)
            self.assertEqual(item["cohort"], "selfplay")
            self.assertEqual(item["p2_mode"], "zip")
            self.assertEqual(bool(item["cheese_profile"]), item["bot"].endswith("C"))
        later = [item for n in range(18, 36) for item in batch(n)]
        self.assertEqual(len({x["random_seed"] for x in rows + later}), 72)
        self.assertTrue(all(0 < x["random_seed"] < 2**32 for x in rows + later))
        self.assertNotEqual(batch(0)[0]["map"], batch(18)[1]["map"])
        single = [batch(n, 5)[0] for n in range(36)]
        self.assertEqual({(x["bot"], x["opponent"]) for x in single},
                         {(x["bot"], x["opponent"]) for x in rows})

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

        def practice(pin, **changes):
            doc = arm(bot2="Mothman-P", cohort="selfplay", **changes)
            doc["mothman_mode"] = "source"
            doc["ladder_worker"] = {"baseline_zip_pins": {"Mothman-P": {"sha256": pin}}}
            return doc

        expected = {"matches": [{
            "bot": "A", "opponent": "Mothman-P", "map": "M", "random_seed": 3,
            "cohort": "selfplay", "p1_mode": "source", "p2_mode": "zip",
        }]}
        left = practice("same")
        self.assertEqual(compare(left, left)["valid"], 0)
        self.assertEqual(compare(left, left, expected)["valid"], 1)
        for wrong in (practice("other"), practice("same", timed_out=True),
                      practice("same", p1_start_xy=[3, 4]),
                      practice("same", command_issue="No opponent commands")):
            self.assertEqual(compare(left, wrong, expected)["valid"], 0)
        self.assertEqual(compare(practice(""), practice(""), expected)["valid"], 0)
        changed = practice("same")
        changed["matches"][0]["cohort"] = "core"
        self.assertEqual(compare(left, changed, expected)["valid"], 0)
        expected["matches"][0]["p2_mode"] = "source"
        self.assertEqual(compare(left, left, expected)["valid"], 0)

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
        from unittest.mock import patch

        from ladder_worker import check_participation

        for players, issue in [
            ([("A", "Zerg"), ("B", "Protoss")], None),
            ([("A", "Zerg"), ("B", "Terran")], "Replay race mismatch"),
            ([("A", "Terran"), ("B", "Protoss")], "Replay race mismatch"),
            ([("B", "Zerg"), ("A", "Protoss")], "Replay player mismatch"),
            (None, "Unverified matchup"),
        ]:
            doc = arm(bot1_race="R", replay_path="game.SC2Replay")
            with (
                patch("clips.check_commands", return_value=[]),
                patch("ladder_worker.replay_players", return_value=players),
            ):
                check_participation(doc)
            self.assertEqual(doc["matches"][0].get("command_issue"), issue)
            self.assertEqual(compare(arm(), doc)["valid"], int(issue is None))

        # The declared opponent stays Random. Use only the observed starts
        # stamped from each arm's own replay and reject stale evidence.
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


class LadderDispatchTests(unittest.TestCase):
    def test_both_arms_keep_one_order_when_timing_history_changes(self):
        from unittest.mock import patch

        import ladder_worker as worker

        with (
            tempfile.TemporaryDirectory() as tmp,
            patch.object(worker, "RUNS", Path(tmp) / "eval-loop/runtime/runs"),
        ):
            runs = Path(tmp) / "eval-loop/runtime/runs"
            screen = runs / "12-screen"
            (screen / "baseline").mkdir(parents=True)
            (screen / "comparison.json").touch()
            rows = [{"opponent": name} for name in ("fast", "unknown", "slow", "slow")]
            path = runs.parent / "release/trials/runs/15-external/fixtures.json"

            def submit(previous=None):
                return worker.launch_order(path, rows, 2, previous)

            archive = screen / "baseline/summary.json"
            archive.write_text(
                json.dumps(
                    {
                        "max_game_time": 40320,
                        "matches": [
                            {"bot2": "fast", "wall_sec": 60},
                            {"bot2": "slow", "wall_sec": 240},
                        ],
                    }
                )
            )
            first = submit()
            self.assertEqual(first, [3, 4, 2, 1])
            self.assertEqual(
                worker.launch_order(runs / "13-screen/fixtures.json", rows, 2, None),
                first,
            )
            for name in ["15-confirm", "15-defense", "15-attack"]:
                self.assertEqual(
                    worker.launch_order(runs / name / "fixtures.json", rows, 2, None),
                    [1, 2, 3, 4],
                )
            # In-flight pairs may be using a baseline from before this feature.
            self.assertEqual(submit({"ladder_worker": {}}), [1, 2, 3, 4])
            archive.write_text("{")
            self.assertEqual(submit(), [1, 2, 3, 4])
            self.assertEqual(submit({"ladder_worker": {"launch_order": first}}), first)
            for bad in ([1, 1, 2, 3], [1, 2, 3], [True, 2, 3, 4], [1, 2, 3, 5]):
                with self.assertRaises(ValueError):
                    submit({"ladder_worker": {"launch_order": bad}})

    def test_dispatch_keeps_native_task_ids_and_restores_runner_on_failure(self):
        from types import SimpleNamespace
        from unittest.mock import Mock

        from ladder_worker import _native_args

        execute = Mock(side_effect=RuntimeError("runner failed"))
        runner = SimpleNamespace(
            __file__="ladder", stage_mothman_cache=Mock(), execute_arena_matches=execute
        )
        tasks = [SimpleNamespace(index=i, random_seed=70 + i) for i in (1, 2, 3)]
        with (
            self.assertRaisesRegex(RuntimeError, "runner failed"),
            _native_args(runner, [], None, {}, [2, 3, 1]),
        ):
            runner.execute_arena_matches(tasks=tasks, concurrency=2)
        execute.assert_called_once_with([tasks[1], tasks[2], tasks[0]], concurrency=2)
        self.assertIs(runner.execute_arena_matches, execute)
        self.assertEqual([t.random_seed for t in tasks], [71, 72, 73])
        with (
            _native_args(runner, [], None, {}, [2, 3, 1]),
            self.assertRaises(ValueError),
        ):
            runner.execute_arena_matches(tasks[:2])


if __name__ == "__main__":
    unittest.main()
