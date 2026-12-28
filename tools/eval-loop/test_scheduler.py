import functools
import operator
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import scheduler as s
from health import render
from ladder_worker import match_limits, reviewed_pairs
from loop import compare, digest, read
from pair import attack_rotation, chunk, delta, ladder_manifest, save


class ParallelArenaTests(unittest.TestCase):
    def test_legacy_plan_restores_rechecks_in_job_only(self):
        from pair import review_legacy_plan

        with tempfile.TemporaryDirectory() as tmp:
            plan = Path(tmp) / "plan"
            plan.mkdir()
            pins = {
                key: 1
                for key in (
                    "policy",
                    "incidents",
                    "catalog",
                    "roster",
                    "maps",
                    "changes",
                    "block",
                )
            }

            def write(folder, details, ids):
                folder.mkdir(parents=True, exist_ok=True)
                save(folder / "details.json", details)
                save(folder / "drills.json", {"scenario_ids": ids})
                save(folder / "shards.json", {"seed": 4})
                for name in ("attack", "external", "screen", "defense", "confirm"):
                    save(folder / (name + ".json"), {"matches": [{"bot": "A"}]})

            write(plan, pins, ["control"])
            (plan / "ready").touch()
            fresh = dict(pins, replay_evidence={})

            def rerun(lane, name, details, ids):
                def rebuild(_a, _b, d, block, *, external_batch):
                    self.assertEqual(block, pins["block"])
                    self.assertEqual(external_batch, 7 if lane == "external" else None)
                    write(d, details, ids)

                with patch("pair.make_plan", side_effect=rebuild):
                    return review_legacy_plan(
                        lane, None, None, plan, Path(tmp) / name, batch=7
                    )

            rerun("external", "regular", fresh, ["control"])
            job = rerun("target", "first", fresh, ["control", "lost"])
            self.assertEqual(
                read(job / "drills.json")["scenario_ids"], ["control", "lost"]
            )
            self.assertEqual(read(plan / "drills.json")["scenario_ids"], ["control"])
            self.assertEqual(rerun("target", "first", fresh, []), job)
            self.assertEqual(rerun("confirm", "check", fresh, []), plan)
            with self.assertRaisesRegex(ValueError, "input drift"):
                rerun("attack", "changed", dict(fresh, policy=2), ["control"])
            with self.assertRaisesRegex(ValueError, "lost planned drill"):
                rerun("external", "omitted", fresh, ["lost"])
            write(plan, fresh, ["control"])
            with patch("pair.make_plan") as make:
                self.assertEqual(
                    review_legacy_plan("target", None, None, plan, Path(tmp)), plan
                )
                make.assert_not_called()

    def test_shared_game_and_process_limits(self):
        import pair

        self.assertEqual(match_limits({}), (33600, 720))
        for minutes in [0, 30.0, "30", True, -1]:
            with self.assertRaises(ValueError):
                match_limits({"game_minutes": minutes})
        for lane, limits in (("screen", (40320, 900)), ("confirm", (60480, 1350))):
            with tempfile.TemporaryDirectory() as temp, patch("pair.invoke") as invoke:
                folder = Path(temp)
                save(folder / (lane + ".json"), {"matches": []})
                with patch("pair.ladder_manifest", return_value={"matches": []}):
                    pair.arena_pair(
                        lane,
                        [("baseline", folder), ("candidate", folder)],
                        folder,
                        0,
                        folder,
                        dry=True,
                    )
                self.assertEqual(len(invoke.call_args_list), 2)
                for args, _ in invoke.call_args_list:
                    self.assertEqual(match_limits(read(args[3])), limits)

    def test_proxy_timeouts_never_score_as_draws(self):
        from games import collect, verdict
        from scorecard import result

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            fixtures = [["A", "B", "map", i] for i in (1, 2, 3, 4)]
            save(
                root / "fixtures.json",
                {
                    "matches": [
                        {"bot": a, "opponent": b, "map": m, "random_seed": i}
                        for a, b, m, i in fixtures
                    ]
                },
            )
            for arm in ("baseline", "candidate"):
                logs = root / arm / "arena/runs/ladder/logs"
                logs.mkdir(parents=True)
                matches = [
                    {
                        "bot1": a,
                        "bot2": b,
                        "map": m,
                        "random_seed": i,
                        "slug": str(i),
                        "raw_result": "Tie",
                        "timed_out": False,
                        "exit_code": 0,
                        "game_steps": 50,
                    }
                    for a, b, m, i in fixtures
                ]
                if arm == "baseline":
                    (logs / "1_controller.log").write_text(
                        "[MATCH-PROXY 11:22:33] Graceful wall timeout (695.0s) reached at loop 50"
                    )
                else:
                    matches[1]["wall_timeout_tie"] = True
                save(
                    root / arm / "summary.json",
                    {"max_game_time": 100, "matches": matches},
                )
            cmp = {
                "expected": 4,
                "valid": 3,
                "gained": 1,
                "lost": 1,
                "delta": 0,
                "pairs": [
                    {"fixture": k, "delta": d} for k, d in zip(fixtures, [0.5, -0.5, 0])
                ],
                "missing_or_invalid": [[fixtures[-1], "different start"]],
            }
            save(root / "comparison.json", cmp)
            adjusted = reviewed_pairs(root, cmp)
            self.assertEqual(adjusted["pairs"], [cmp["pairs"][2]])
            self.assertEqual(
                (adjusted["valid"], adjusted["gained"], adjusted["lost"]), (1, 0, 0)
            )
            self.assertEqual(len(adjusted["missing_or_invalid"]), 3)
            self.assertEqual(read(root / "comparison.json"), cmp)
            self.assertEqual(reviewed_pairs(root, adjusted), adjusted)
            counts = result(root, 1)
            self.assertEqual(
                (counts["timeouts"], counts["valid"], counts["candidateTie"]), (2, 1, 1)
            )
            games, _ = collect(root, root)
            self.assertEqual(games[0]["baseline"]["result"], "Timeout")
            self.assertEqual(games[1]["candidate"]["result"], "Timeout")
            self.assertEqual(games[2]["candidate"]["result"], "Draw")
            self.assertIsNone(games[0]["delta"])
            self.assertEqual(
                verdict({"raw_result": "Tie", "game_steps": 1}, 100), "Checking draw"
            )

    def test_commands_require_both_players_and_ignore_camera_and_observers(self):
        from clips import missing_commands, ReplayCueError

        setup = [
            dict(_event="tracker.SPlayerSetupEvent", _gameloop=0, m_userId=u, m_playerId=p)
            for u, p in [(4, 2), (5, 1)]
        ]

        def action(uid, kind="SCmdEvent"):
            return dict(_event="game." + kind, _userid={"m_userId": uid})

        events = [action(5), action(4, "SCameraUpdateEvent"), action(0)]
        self.assertEqual(missing_commands(setup, events), [2])
        self.assertEqual(missing_commands(setup, events + [action(4)]), [])
        self.assertEqual(missing_commands(setup, []), [1, 2])
        with self.assertRaises(ReplayCueError):
            missing_commands(setup[:1], events)

    def test_walkover_cannot_turn_a_loss_into_a_gain(self):
        from games import verdict
        from ladder_worker import _sha, check_participation

        row = dict(
            bot1="A", bot2="B", map="m", random_seed=7, slug="game",
            game_steps=50, exit_code=0, replay_path="game.SC2Replay",
            p1_start_xy=[1, 1], p2_start_xy=[2, 2], bot2_race="T",
            our_telemetry={"actual_race_played": "Protoss"},
        )
        baseline = dict(
            image="a", max_game_time=100, max_frame_time=50, timeout_sec=1,
            mothman_mode="source", concurrency=1,
            matches=[dict(row, raw_result="Player2Win")],
        )
        candidate = dict(baseline, matches=[dict(row, raw_result="Player1Win")])
        prior = compare(baseline, candidate)
        self.assertEqual(prior["gained"], 1)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for arm, doc in (("baseline", baseline), ("candidate", candidate)):
                (root / arm).mkdir()
                save(root / arm / "summary.json", doc)
            path = root / "candidate"
            audit = dict(summary_sha256=_sha(path / "summary.json"),
                         issues={"game": "No opponent commands"})
            save(path / "command-checks.json", audit)
            reviewed = reviewed_pairs(root, prior)
            self.assertEqual((reviewed["valid"], reviewed["gained"]), (0, 0))
            self.assertIsNone(reviewed["delta"])
            self.assertEqual(prior["valid"], 1)
            save(path / "summary.json", dict(candidate, changed=True))
            self.assertEqual(reviewed_pairs(root, prior)["valid"], 1)
        for missing, expected in [([2], "No opponent commands"), ([1], "No bot commands"),
                                  ([1, 2], "No player commands")]:
            with patch("clips.check_commands", return_value=missing):
                check_participation(candidate)
            self.assertEqual(compare(baseline, candidate)["valid"], 0)
            self.assertEqual(verdict(candidate["matches"][0], 100), expected)
        with patch("clips.check_commands", side_effect=ValueError("bad replay")):
            check_participation(candidate)
        self.assertEqual(compare(baseline, candidate)["valid"], 0)
        self.assertEqual(verdict(candidate["matches"][0], 100), "Unverified commands")

    def test_capacity_is_shared_by_both_arms(self):
        import pair

        for cpus, expected in [(2, (1, 1)), (16, (4, 4)), (32, (6, 8)), (64, (6, 8))]:
            for lane, limit in zip(("screen", "target"), expected):
                with (
                    self.subTest(cpus=cpus, lane=lane),
                    tempfile.TemporaryDirectory() as tmp,
                ):
                    root = Path(tmp)
                    (root / "tools").mkdir()
                    (root / "tools/sc2-tactics-arena.py").write_text("--duel-seed")
                    with (
                        patch(
                            "pair.os.sched_getaffinity", return_value=set(range(cpus))
                        ) as affinity,
                        patch("pair.invoke") as invoke,
                        patch("pair.ladder_manifest", return_value={"matches": []}),
                    ):
                        pair.arena_pair(
                            lane,
                            [("baseline", root), ("candidate", root)],
                            root,
                            0,
                            root,
                            dry=True,
                        )
                        affinity.assert_called_once_with(0)
                        self.assertEqual(invoke.call_count, 2)
                        for args, _ in invoke.call_args_list:
                            self.assertEqual(args[args.index("--workers") + 1], limit)


class SchedulerTests(unittest.TestCase):
    def setUp(self):
        self.state = {
            "jobs": {},
            "revision": "r",
            "active": {},
            "heartbeat": s.utc(),
            "status": "running",
        }

    def test_cpu_due_and_fairness(self):
        state = self.state
        self.assertEqual(s.choose("cpu", state, 100), "macro")
        state["jobs"]["macro"] = {"started": 2, "finished": 3, "revision": "r"}
        self.assertEqual(s.choose("cpu", state, 100), "histogram")
        state["jobs"]["histogram"] = {"started": 4, "finished": 5, "revision": "r"}
        self.assertIsNone(s.choose("cpu", state, 100))
        self.assertIsNone(s.choose("cpu", state, 86400))
        state["revision"] = "new"
        self.assertEqual(s.choose("cpu", state, 86401), "macro")
        state["jobs"]["macro"].update(target="new", retry=86500)
        self.assertEqual(s.choose("cpu", state, 86402), "histogram")
        state["jobs"]["histogram"].update(revision="new")
        self.assertIsNone(s.choose("cpu", state, 86499))
        self.assertEqual(s.choose("cpu", state, 86500), "macro")

    def test_drills_first_spends_time_even_across_catalog_rollover(self):
        state = self.state
        state.update(drills_first=True, shard_count=2, practice_batches=1000,
                     practice_seconds=86399)
        self.assertEqual(s.choose("sc2", state, 100), "target")
        state["jobs"]["target"] = {"revision": "r"}
        self.assertEqual(s.choose("sc2", state, 100), "drill")
        state["jobs"]["drill"] = {"target": "r", "retry": 101}
        self.assertIsNone(s.choose("sc2", state, 100))
        self.assertEqual(s.choose("sc2", state, 101), "drill")
        state["practice_seconds"] += 1
        self.assertEqual(s.choose("sc2", state, 101), "screen")
        state["revision"] = "next"
        self.assertEqual(s.choose("sc2", state, 101), "target")
        self.assertEqual(s.choose("cpu", state, 101), "macro")

    def test_drills_first_throttles_confirmations_and_failed_attempts(self):
        state = self.state
        state.update(drills_first=True, confirm="r", confirmations=[{"revision":"r"}],
                     practice_batches=100, practice_seconds=90000)
        state["jobs"]["target"] = {"revision": "r"}
        state["jobs"]["screen"] = {"started": 1, "finished": 5401}
        self.assertEqual(s.drill_floor(state), 19 * 5400)
        self.assertEqual(s.choose("sc2", state, 100), "drill")
        state["jobs"]["external"] = {"started": 6000}
        state["active"]["sc2"] = {"lane":"external", "path":".", "start":6000}
        with patch.object(s,"event"), patch.object(s.time,"time",return_value=6010):
            s.finish(state,"sc2",1)
        self.assertEqual(state["practice_seconds"], 0)
        self.assertEqual(s.choose("sc2", state, 6011), "drill")

    def test_drills_lead_but_matches_keep_rotating(self):
        state = self.state
        with tempfile.TemporaryDirectory() as tmp, patch.object(s, "STATE", Path(tmp)):
            save(Path(tmp) / "comparison.json", {"valid": 1, "expected": 1, "faults": [], "delta": 0})
            lanes = []
            for now in range(16):
                lane = s.choose("sc2", state, now)
                lanes.append(lane)
                job = state["jobs"].setdefault(lane, {})
                job.update(started=now + 1, target="r")
                state["active"]["sc2"] = {
                    "lane": lane, "number": job.get("count", 0), "revision": "r", "path": "."
                }
                s.finish(state, "sc2", 0)
        self.assertEqual(lanes[:3], ["target", "drill", "drill"])
        self.assertEqual(lanes[3::4], ["screen", "external", "attack", "defense"])
        self.assertEqual(lanes.count("drill"), 11)
        self.assertEqual(s.choose("sc2", state, 20), "drill")
        state["revision"] = "next"
        self.assertEqual(s.choose("sc2", state, 21), "target")
        state["practice_batches"] = 3
        self.assertEqual(s.choose("sc2", state, 22), "screen")

    def test_practice_budget_accounts_for_long_games_and_stops_at_one_pass(self):
        state = self.state
        state["shard_count"] = 5
        state["jobs"]["target"] = {"revision": "r"}
        with tempfile.TemporaryDirectory() as tmp, patch.object(s, "STATE", Path(tmp)):
            save(Path(tmp) / "comparison.json", {"valid": 1, "expected": 1, "faults": [], "delta": 0})

            def complete(lane, duration):
                state["jobs"].setdefault(lane, {}).update(started=1)
                state["active"]["sc2"] = {
                    "lane": lane, "number": 0, "revision": "r", "path": ".", "start": 1
                }
                with patch.object(s.time, "time", return_value=1 + duration):
                    s.finish(state, "sc2", 0)

            complete("screen", 100)
            self.assertEqual(state.pop("practice_goal_seconds"), 200)
            self.assertEqual(s.practice_goal(state), 200)
            for _ in range(3):
                complete("drill", 50)
            self.assertEqual(s.choose("sc2", state, 500), "drill")
            complete("drill", 50)
            self.assertEqual(s.choose("sc2", state, 500), "external")
            complete("external", 500)
            for _ in range(5):
                self.assertEqual(s.choose("sc2", state, 600), "drill")
                complete("drill", 1)
            self.assertEqual(s.choose("sc2", state, 600), "attack")

    def test_drill_failure_does_not_spend_a_batch_or_block_games(self):
        state = self.state
        state["jobs"]["target"] = {"revision": "r"}
        state["jobs"]["drill"] = {"target": "r"}
        state["active"]["sc2"] = {"lane": "drill", "revision": "r", "path": "absent"}
        with patch.object(s, "event"):
            s.finish(state, "sc2", 1)
        self.assertEqual(state.get("practice_batches", 0), 0)
        self.assertEqual(s.choose("sc2", state, 100), "screen")
        self.assertEqual(s.choose("sc2", state, state["jobs"]["drill"]["retry"]), "drill")

    def test_sweep(self):
        for total, size in [(184, 4), (276, 4), (18, 3), (24, 4), (36, 4)]:
            rows = list(range(total))
            self.assertEqual(
                functools.reduce(
                    operator.iadd,
                    (chunk(rows, i, size) for i in range(total // size)),
                    [],
                ),
                rows,
            )
            self.assertEqual(chunk(rows, total // size, size), rows[:size])

    def test_changed_openings_move_forward_without_losing_the_sweep(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            rows = [
                {"cheese_profile": f"p{i}", "random_seed": i + 1} for i in range(18)
            ]
            old = {f"builds/cheese/p{i}.rkt": "old" for i in range(18)}

            def finish(number, fixtures, snapshot, complete=True):
                run = root / f"{number:03}-attack"
                run.mkdir()
                source = root / f"source-{number}"
                source.mkdir()
                save(source / "identity.json", snapshot)
                save(run / "job.json", {"number": number, "candidate": source.name})
                save(run / "fixtures.json", {"matches": fixtures})
                if complete:
                    save(run / "comparison.json", {"valid": 3})

            self.assertEqual(attack_rotation(rows, old, root, root)[0], rows)
            for n in range(7):
                finish(n, chunk(rows, n, 3), old)
            edited = dict(old)
            for i in (0, 3):
                edited[f"builds/cheese/p{i}.rkt"] = "new"
            finish(8, rows[:3], edited, complete=False)

            ordered, info = attack_rotation(rows, edited, root, root)
            self.assertEqual(info["next_batch"], 7)
            self.assertEqual(
                info["changed_since"], {"p0": "006-attack", "p3": "001-attack"}
            )
            sweep = [r for n in range(7, 13) for r in chunk(ordered, n, 3)]
            self.assertEqual(sweep[:3], [rows[0], rows[3], rows[4]])
            self.assertEqual(sweep[3], rows[5])
            self.assertCountEqual(sweep, rows)

            # A new candidate plan must still pick up the displaced game.
            finish(7, sweep[:3], edited)
            upcoming, info = attack_rotation(rows, edited, root, root)
            self.assertFalse(info["changed_since"])
            self.assertEqual(chunk(upcoming, 8, 3), rows[5:8])
            self.assertEqual(chunk(ordered, 7, 3), sweep[:3])

    def test_defense_replays_only_a_regular_loss_after_gameplay_changes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            candidate = root / "current"
            previous = root / "previous"
            candidate.mkdir()
            previous.mkdir()
            save(previous / "identity.json", {"lib/econ.rkt": "old"})
            save(candidate / "identity.json", {"lib/econ.rkt": "new"})
            rows = [
                dict(bot="Z", opponent="PC", map="arena", random_seed=i,
                     p2_cheese_profile=f"opener-{i}")
                for i in range(9)
            ]
            run = root / "runtime/runs/100-defense"
            for arm in ("baseline", "candidate"):
                (run / arm).mkdir(parents=True)
                save(run / arm / "summary.json", {"matches": []})
            save(run / "job.json", {"number": 0, "candidate": previous.name})
            save(run / "fixtures.json", {"matches": rows[:3] + [rows[7]]})
            save(run / "comparison.json", {"missing_or_invalid": [], "pairs": [
                {"fixture": ["Z", "PC", "arena", i], "delta": -1}
                for i in (7, 1)
            ]})

            def batch(pool, n=1, snap=candidate):
                save(root / "defense.json", {"matches": pool})
                with patch("pair.HOME", root), patch("pair.ROOT", root):
                    return ladder_manifest("defense", root, n, snap)

            retry = batch(rows)
            self.assertEqual(retry["matches"], rows[3:6] + [rows[1]])
            self.assertEqual(retry["recheck"], run.name)
            self.assertEqual(batch(rows, 2), {"matches": rows[6:]})
            self.assertEqual(batch(rows, snap=previous), {"matches": rows[3:6]})
            changed = [rows[0], dict(rows[1], p2_cheese_profile="changed"), *rows[2:]]
            self.assertEqual(batch(changed), {"matches": rows[3:6]})
            self.assertEqual(batch(rows[:3]), {"matches": rows[:3]})
            save(run / "candidate/summary.json", {"matches": [
                dict(bot1="Z", bot2="PC", map="arena", random_seed=1, timed_out=True)
            ]})
            self.assertEqual(batch(rows), {"matches": rows[3:6]})

    def test_attack_retry_is_a_bonus_game_once_after_a_gameplay_edit(self):
        with tempfile.TemporaryDirectory() as tmp, patch("pair.HOME", Path(tmp)):
            root = Path(tmp)
            run = root / "100-attack"
            run.mkdir()
            rows = [
                {
                    "cheese_profile": str(i),
                    "bot": "TC",
                    "opponent": "opp",
                    "map": "m",
                    "random_seed": i,
                }
                for i in range(1, 10)
            ]
            for arm in ("baseline", "candidate"):
                (run / arm).mkdir()
                save(run / arm / "summary.json", {"matches": []})
            old = {"lib/model.rkt": "a"}
            new = {"lib/model.rkt": "b"}
            save(root / "identity.json", old)
            save(run / "job.json", {"number": 0, "candidate": "."})
            save(run / "fixtures.json", {"matches": rows[:3]})
            save(
                run / "comparison.json",
                {
                    "missing_or_invalid": [],
                    "pairs": [
                        {"fixture": ["TC", "opp", "m", 1], "delta": 0},
                        {"fixture": ["TC", "opp", "m", 2], "delta": -1},
                    ],
                },
            )
            for pool, revision in [
                (rows, dict(old, **{"tools/report.py": "b"})),
                ([rows[0], dict(rows[1], opponent="other"), *rows[2:]], new),
                ([rows[0], dict(rows[1], cheese_profile="other"), *rows[2:]], new),
            ]:
                self.assertNotIn(
                    "recheck", attack_rotation(pool, revision, root, root)[1]
                )
            ordered, info = attack_rotation(rows, new, root, root)
            save(root / "attack.json", {"matches": ordered, "rotation": info})
            save(root / "policy.json", {})
            save(root / "details.json", {"policy": digest({})})
            first = ladder_manifest("attack", root, 1, root)
            self.assertEqual(first["recheck"], run.name)
            self.assertEqual(first["matches"], rows[3:6] + [rows[1]])
            for n in (2, 3, 4):
                self.assertEqual(
                    ladder_manifest("attack", root, n, root)["matches"],
                    chunk(rows, n, 3),
                )
            save(
                run / "candidate/summary.json",
                {
                    "matches": [
                        {
                            "bot1": "TC",
                            "bot2": "opp",
                            "map": "m",
                            "random_seed": 2,
                            "raw_result": "Tie",
                            "wall_timeout_tie": True,
                        }
                    ]
                },
            )
            self.assertNotIn("recheck", attack_rotation(rows, new, root, root)[1])
            # Even when planning anew, a bonus game cannot delay the next sweep.
            second = root / "101-attack"
            second.mkdir()
            save(second / "job.json", {"number": 1, "candidate": "."})
            save(second / "fixtures.json", first)
            save(second / "comparison.json", {"pairs": []})
            following, meta = attack_rotation(rows, new, root, root)
            self.assertNotIn("recheck", meta)
            self.assertEqual(chunk(following, 3, 3), rows[:3])

    def test_attack_retry_can_revisit_a_shared_loss_without_repeating_a_bonus(self):
        from pair import paired_recheck

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            rows = [
                dict(bot="P", opponent="Z", map="m", random_seed=i, cheese_profile=str(i))
                for i in range(4)
            ]
            save(root / "fixtures.json", {"matches": rows, "recheck": "prior"})
            pairs = [{"fixture": ["P", "Z", "m", i], "delta": 0} for i in range(4)]
            save(root / "comparison.json", {"pairs": pairs, "missing_or_invalid": []})
            games = [
                dict(bot1="P", bot2="Z", map="m", random_seed=i,
                     raw_result="Player2Win", game_steps=steps)
                for i, steps in enumerate([6000, 3000, 2000, 1000])
            ]
            for arm in ("baseline", "candidate"):
                (root / arm).mkdir()
                save(root / arm / "summary.json", {"matches": games})

            def retry(remaining):
                return paired_recheck(root, {"lib/x": "a"}, {"lib/x": "b"}, remaining, 3)

            self.assertEqual(retry(rows)["match"], rows[2])
            self.assertEqual(retry(rows)["reason"], "shared-loss")
            self.assertIsNone(retry(rows[3:]))
            games[2]["raw_result"] = "Player1Win"
            save(root / "baseline/summary.json", {"matches": games})
            self.assertEqual(retry(rows)["match"], rows[1])
            pairs[0]["delta"] = -1
            save(root / "comparison.json", {"pairs": pairs, "missing_or_invalid": []})
            self.assertEqual(retry(rows)["match"], rows[0])
            save(root / "comparison.json", {"pairs": pairs[:1], "missing_or_invalid": []})
            self.assertIsNone(retry(rows[1:]))

    def test_external_recheck_keeps_schedule_and_never_reuses_a_screen(self):
        from pair import external_rotation

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            screen = root / "100-screen"
            screen.mkdir()
            rows = [
                {"bot": "P", "opponent": str(i), "map": "m", "random_seed": i}
                for i in range(8)
            ]
            fixtures = [dict(row, random_seed=i + 10) for i, row in enumerate(rows)]
            fixtures[6]["cohort"] = "core"
            save(screen / "fixtures.json", {"matches": fixtures})
            save(screen / "job.json", {"candidate": "."})
            games = [
                {
                    "bot1": "P",
                    "bot2": str(i),
                    "map": "m",
                    "random_seed": i + 10,
                    "raw_result": "Player2Win",
                    "game_steps": 100 + i,
                }
                for i in range(8)
            ]
            for arm in ("baseline", "candidate"):
                (screen / arm).mkdir()
                save(screen / arm / "summary.json", {"matches": games})
            # The first four opponents are scheduled, 4 is reserved, 5 invalid.
            pairs = [
                {"fixture": ["P", str(i), "m", i + 10], "delta": 0}
                for i in range(8)
                if i != 5
            ]
            save(screen / "comparison.json", {"pairs": pairs, "missing_or_invalid": []})
            policy = {"confirmation_maps": [], "confirmation_opponents": ["4"]}
            old, new = {"lib/x": "a"}, {"lib/x": "b"}

            def plan(identity=new):
                return external_rotation(rows, identity, root, root, ["m"], policy)

            self.assertEqual(plan(), {})
            save(root / "identity.json", old)
            self.assertEqual(plan(old), {})
            self.assertEqual(plan()["recheck"]["match"], fixtures[6])
            self.assertNotIn("shared_loss", plan())
            policy["confirmation_maps"] = ["m"]
            self.assertEqual(plan(), {})
            policy["confirmation_maps"] = []
            pairs[-1]["delta"] = -1
            save(screen / "comparison.json", {"pairs": pairs, "missing_or_invalid": []})
            save(root / "external.json", {"matches": rows, "rotation": plan()})
            save(root / "policy.json", policy)
            save(root / "details.json", {"policy": digest(policy)})
            with patch("pair.HOME", root):
                first = ladder_manifest("external", root, 0, root)
                self.assertEqual(first["matches"], rows[:4] + [fixtures[7], fixtures[6]])
                self.assertEqual(first["shared_loss"], screen.name)
                self.assertEqual(
                    ladder_manifest("external", root, 1, root)["matches"], rows[4:]
                )
            run = root / "101-external"
            run.mkdir()
            save(run / "fixtures.json", first)
            save(run / "job.json", {"number": 0})
            self.assertEqual(plan(), {})
            # A previous worker only played the drop. Preserve the shared
            # loss after the next screen arrives, then consume it once.
            save(run / "fixtures.json", {"matches": first["matches"][:5], "recheck": screen.name})
            newer = root / "102-screen"
            newer.mkdir()
            save(newer / "job.json", {"candidate": "."})
            save(newer / "fixtures.json", {"matches": []})
            save(newer / "comparison.json", {"pairs": []})
            self.assertEqual(plan(), {})  # Already due in the regular rotation.
            save(run / "job.json", {"number": 1})
            self.assertEqual(plan()["shared_loss"]["match"], fixtures[6])
            save(run / "fixtures.json", first)
            self.assertEqual(plan(), {})

    def test_external_regressions_get_one_reviewed_rematch(self):
        from pair import external_rotation

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            rows = [
                {"bot": "T", "opponent": str(i), "map": "m", "random_seed": i}
                for i in range(8)
            ]
            policy = {"confirmation_maps": [], "confirmation_opponents": []}
            old, new = {"lib/x": "a"}, {"lib/x": "b"}
            save(root / "identity.json", old)

            def plan(identity=new):
                return external_rotation(rows, identity, root, root, ["m"], policy)

            run = root / "100-external"
            run.mkdir()
            save(run / "job.json", {"number": 0, "candidate": "."})
            fixtures = [dict(r, random_seed=10 + r["random_seed"]) for r in rows[:5]]
            save(run / "fixtures.json", {"matches": fixtures})
            pairs = [
                {"fixture": ["T", str(i), "m", 10 + i], "delta": -1}
                for i in (0, 1, 4)
            ]
            save(run / "comparison.json", {"pairs": pairs, "missing_or_invalid": []})
            for arm in ("baseline", "candidate"):
                (run / arm).mkdir()
                save(run / arm / "summary.json", {"matches": [
                    {"bot1": "T", "bot2": "0", "map": "m", "random_seed": 10,
                     "command_issue": "No opponent commands"}
                ]})
            self.assertEqual(plan(old), {})
            self.assertEqual(plan(), {"next_batch": 1, "recheck": {
                "run": run.name, "match": fixtures[1]
            }})
            # launch() saves the current job before its worker rebuilds an
            # older plan. A failed run can also leave a manifest without a
            # comparison. Neither one advances the regular schedule.
            active = root / "101-external"
            active.mkdir()
            save(active / "job.json", {"number": 1, "candidate": "."})
            save(root / "policy.json", policy)
            save(root / "details.json", {"policy": digest(policy)})
            for stage in ("launched", "fixtures"):
                with self.subTest(stage=stage), patch("pair.HOME", root):
                    rotation = external_rotation(
                        rows, new, root, root, ["m"], policy, batch=1
                    )
                    save(root / "external.json", {"matches": rows, "rotation": rotation})
                    dispatch = ladder_manifest("external", root, 1, root)
                    self.assertEqual(dispatch["matches"], rows[4:] + [fixtures[1]])
                    self.assertEqual(dispatch["recheck"], run.name)
                    save(active / "fixtures.json", {"matches": rows[4:]})
            policy["confirmation_opponents"] = ["1"]
            self.assertEqual(plan(), {})
            policy["confirmation_opponents"] = []
            later = root / "102-external"
            later.mkdir()
            save(later / "job.json", {"number": 2})
            save(later / "fixtures.json", {"matches": [], "recheck": run.name})
            self.assertEqual(plan(), {})
            # With no regular regressions, a bonus loss alone is ineligible.
            save(later / "fixtures.json", {"matches": []})
            save(run / "comparison.json", {"pairs": pairs[-1:], "missing_or_invalid": []})
            self.assertEqual(plan(), {})

    def test_attack_rotation_retains_old_games_when_snapshots_expire(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            rows = [{"cheese_profile": str(i)} for i in range(6)]
            run = root / "100-attack"
            run.mkdir()
            save(run / "job.json", {"number": 0, "candidate": "expired"})
            save(run / "fixtures.json", {"matches": rows[:3]})
            save(run / "comparison.json", {"valid": 0})
            ordered, info = attack_rotation(rows, {}, root, root)
            self.assertFalse(info["changed_since"])
            self.assertEqual(chunk(ordered, 1, 3), rows[3:])
            self.assertEqual(chunk(ordered, 2, 3), rows[:3])

    def test_map_compatibility_is_pinned_and_preserves_both_arms(self):
        with tempfile.TemporaryDirectory() as tmp, patch("pair.HOME", Path(tmp)):
            root = Path(tmp)
            policy = {
                "map_replacements": {"opponent": {"broken": "supported"}},
                "confirmation_maps": ["reserved"],
                "confirmation_opponents": ["held"],
            }
            original = {
                "bot": "Mothman-T",
                "opponent": "opponent",
                "map": "broken",
                "random_seed": 314,
                "cheese_profile": "",
                "p1_mode": "source",
            }
            other = dict(original, opponent="another")
            planned = {"matches": [original, other]}
            meta = {
                "policy": digest(policy),
                "maps": dict.fromkeys(["broken", "supported", "reserved"]),
            }
            save(root / "details.json", meta)
            save(root / "policy.json", policy)
            for lane in ("screen", "attack", "external", "defense", "confirm"):
                save(root / (lane + ".json"), planned)
                doc = ladder_manifest(lane, root, 0, root)
                if lane in ("defense", "confirm"):
                    self.assertEqual(doc, planned)
                else:
                    self.assertEqual(
                        doc["matches"], [dict(original, map="supported"), other]
                    )
                    self.assertEqual(
                        doc["map_replacements"],
                        [
                            {
                                "index": 1,
                                "opponent": "opponent",
                                "from": "broken",
                                "to": "supported",
                            }
                        ],
                    )
                self.assertEqual(read(root / (lane + ".json")), planned)

            # An update after scheduling must not change the selected map.
            frozen = root / "tools/eval-loop"
            frozen.mkdir(parents=True)
            save(frozen / "policy.json", policy)
            save(root / "policy.json", {})
            self.assertEqual(
                ladder_manifest("screen", root, 0, root)["matches"][0]["map"],
                "supported",
            )
            save(frozen / "policy.json", {})
            with self.assertRaisesRegex(ValueError, "planned policy"):
                ladder_manifest("screen", root, 0, root)

            for name in ("reserved", "missing"):
                policy["map_replacements"]["opponent"]["broken"] = name
                save(root / "policy.json", policy)
                save(root / "details.json", dict(meta, policy=digest(policy)))
                with self.assertRaisesRegex(ValueError, "reserved|unknown"):
                    ladder_manifest("screen", root, 0, root)

    def test_confirm(self):
        state = self.state
        for k in s.LANES["sc2"][:-1]:
            state["jobs"][k] = {"retry": 200, "target": "r"}
        self.assertIsNone(s.choose("sc2", state, 100))
        state["confirm"] = "r"
        # A revision string from an older scheduler cannot pin a plan.
        self.assertIsNone(s.choose("sc2", state, 100))
        state["confirmations"] = [{"revision": "r"}]
        self.assertEqual(s.choose("sc2", state, 100), "confirm")
        state["jobs"]["confirm"] = {"target": "r", "retry": 200}
        self.assertIsNone(s.choose("sc2", state, 100))

    @patch("scheduler.event")
    @patch("scheduler.queue_confirmation")
    def test_completion(self, queue, _):
        with tempfile.TemporaryDirectory() as tmp:
            state = self.state
            job = state["jobs"]["screen"] = {"target": "r"}
            meta = {"lane": "screen", "revision": "r", "path": tmp, "number": 0}
            state["active"]["sc2"] = meta
            s.finish(state, "sc2", 2)
            self.assertEqual(job["failures"], 1)
            self.assertNotIn("count", job)
            for valid, faults in [(1, []), (2, ["crash"]), (2, [])]:
                state["active"]["sc2"] = meta
                save(
                    Path(tmp) / "comparison.json",
                    {"valid": valid, "expected": 2, "delta": 1, "faults": faults},
                )
                s.finish(state, "sc2", 0)
                self.assertEqual(queue.called, valid == 2 and not faults)
            queue.assert_called_once_with(state, meta)
            self.assertEqual(job["failures"], 0)
            state["sc2_blocker"] = "<script>unsafe</script>"
            render(state, s.LANES, Path(tmp))
            self.assertNotIn("<script>unsafe", (Path(tmp) / "index.html").read_text())

    def test_latest_opening_review_link(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            render(self.state, s.LANES, root)
            self.assertNotIn("Opening review", (root / "index.html").read_text())
            for day in ("15", "12"):
                (root / f"opening-review-2026-12-{day}.html").touch()
            render(self.state, s.LANES, root)
            page = (root / "index.html").read_text()
            self.assertIn('href="opening-review-2026-12-15.html"', page)
            self.assertNotIn("opening-review-2026-12-12.html", page)

    def test_earlier_follow_up_remains_visible(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.state["confirmations"] = [{"revision": "earlier", "played": 4, "total": 36}]
            render(self.state, s.LANES, Path(tmp))
            page = (Path(tmp) / "index.html").read_text()
            self.assertIn("Follow-up matchups</td><td>queued", page)
            self.assertIn("<code>earlier</code> · 4 / 36 pairs", page)

    def test_macro_failure_is_data(self):
        row = {
            "selection": {},
            "trajectories_run": 1,
            "trajectories": [{"race": "Protoss", "script": "test", "passed": False}],
        }
        control = dict(row, trajectories=[dict(row["trajectories"][0], passed=True)])
        self.assertEqual(
            delta("macro", control, row)["regressions"], [("Protoss", "test")]
        )
        with self.assertRaises(ValueError):
            delta("macro", control, dict(row, selection={"x": 1}))

    def test_source_mode(self):
        data = {
            "image": "x",
            "max_game_time": 100,
            "max_frame_time": 100,
            "timeout_sec": 1,
            "mothman_mode": "source",
            "concurrency": 1,
            "matches": [],
        }
        plan = {
            "matches": [
                {
                    "bot": "a",
                    "opponent": "b",
                    "map": "m",
                    "random_seed": 3,
                    "p1_mode": "source",
                }
            ]
        }
        self.assertEqual(compare(data, data, plan)["valid"], 0)
        plan["matches"][0]["p1_mode"] = "zip"
        with self.assertRaises(ValueError):
            compare(data, data, plan)


class DashboardTests(unittest.TestCase):
    def test_actual_outcomes(self):
        from health import outcome

        axis = "axis_C_multiprong_rotation"
        metric = "enemy_workers_killed_pre10m"
        data = {
            arm: {axis: {metric: {"n": 5, "mean": mean}}}
            for arm, mean in [("baseline", 12), ("candidate", 0)]
        }
        self.assertIn("12 → 0", outcome("histogram", data))
        self.assertIn(
            "New failures in Z early rush",
            outcome("macro", {"regressions": [["Z", "early-rush"]], "recoveries": []}),
        )
        drills = [
            {
                "id": "sc2-real-t01-rush",
                "result": "loss",
                "baseline_result": "loss",
                "delta": 0,
            },
            {"delta": None},
        ]
        self.assertIn("Both lost rush", outcome("target", drills))
        self.assertIn("could not be compared", outcome("target", drills))

    def test_recent_results(self):
        import json

        from health import history

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            event = {
                "time": s.utc(),
                "lane": "macro",
                "path": tmp,
                "revision": "older",
                "event": "completed",
            }
            save(
                root / "comparison.json",
                {"regressions": [], "recoveries": [], "candidate_failed": 0},
            )
            (root / "events.jsonl").write_text(
                json.dumps(event)
                + "\n"
                + json.dumps(dict(event, event="failed", revision="new"))
                + "\n{"
            )
            page = history(root, "new")
            self.assertLess(
                page.index("Run failed"), page.index("Both versions passed")
            )
            self.assertIn("No completed comparison", page)


class GameTests(unittest.TestCase):
    def test_decision_link_uses_player_sequence_and_concurrent_pressure(self):
        import json

        from games import decision_link

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            folder = root / "play/decisions"
            folder.mkdir(parents=True)
            (folder / "index.html").touch()
            sha = "a" * 64
            path = folder / (sha + ".js")
            row = [
                1344,
                0,
                0,
                7,
                {"role": "defend", "parallel": [0, 0, 0]},
                {"worker": [5, 1]},
                {"gap": 4, "median": 1, "n": 4},
                [],
            ]
            overlap = [
                2688,
                0,
                0,
                48,
                {"role": "raid", "parallel": [1, 0, 0]},
                {"worker": [4, 0]},
                {"gap": 2, "median": 2, "n": 6},
                [],
            ]
            raw = [sha, 4000, "train", [[row], [row, overlap]]]
            path.write_text("showGame(" + json.dumps(raw) + ")")
            self.assertIn("workers lost 5", decision_link(root, sha, 1))
            second = decision_link(root, sha, 2)
            self.assertIn(f"#{sha}:2:48", second)
            self.assertIn("workers killed 0", second)
            self.assertIn("2 worse", second)
            self.assertIn("2:00", second)
            path.write_text("showGame(")
            self.assertEqual(decision_link(root, sha, 1), "")

    def test_focus_compares_most_recent_distinct_bot(self):
        from games import overview

        state = {"candidate": "new", "active": {}, "jobs": {}, "revision": "abcd"}
        events = [{"candidate": "other", "start": 1}, {"candidate": "old", "start": 2}]
        with patch(
            "games.changes", return_value=(["a"], ["<li>Long walk</li>"])
        ) as mocked:
            top, _ = overview(state, Path("."), iter(events))
            mocked.assert_called_once_with("old", "new")
            self.assertIn("Long walk", top)

    def test_invalid(self):
        from games import verdict

        self.assertEqual(
            verdict({"game_steps": 20, "raw_result": "Player2Crash"}, 100),
            "Opponent crashed",
        )
        self.assertEqual(
            verdict({"game_steps": 100, "raw_result": "Tie"}, 100), "Time limit"
        )
        self.assertEqual(
            verdict({"game_steps": 20, "raw_result": "Player2Win"}, 100), "Loss"
        )
        self.assertEqual(verdict({}, 100), "Pending")

    def test_matched_results(self):
        from games import collect, game_card, score

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            f = {
                "bot": "Mothman-P",
                "opponent": "<opponent>",
                "map": "A",
                "random_seed": 12,
            }
            save(root / "fixtures.json", {"matches": [f]})
            for a, raw in [("baseline", "Player2Win"), ("candidate", "Player1Win")]:
                (root / a).mkdir()
                save(
                    root / a / "summary.json",
                    {
                        "matches": [
                            {
                                "bot1": "Mothman-P",
                                "bot2": "<opponent>",
                                "map": "A",
                                "random_seed": 12,
                                "raw_result": raw,
                                "game_steps": 100,
                            }
                        ]
                    },
                )
            games, cmp = collect(root, root)
            self.assertIn("provisional", score(games, cmp))
            self.assertIn("pending won", game_card(games[0]))
            self.assertNotIn("<opponent>", game_card(games[0]))
            save(
                root / "comparison.json",
                {"pairs": [{"fixture": list(f.values()), "delta": 1}]},
            )
            games, cmp = collect(root, root)
            self.assertIn("Better", game_card(games[0]))
            self.assertIn("win won", game_card(games[0]))
            self.assertIn("1W / 0L", score(games, cmp))

    def test_replay_side(self):
        from clips import _Death
        from games import highlights

        with patch(
            "games._decode",
            return_value=(
                1,
                7000,
                [_Death(112, 2, 1, "Drone", 0, 0), _Death(6720, 2, 1, "Drone", 0, 0)],
            ),
        ):
            text, early = highlights(Path("test-replay"), 2, 1, 0)
            self.assertEqual(early, 1)
            self.assertIn("0:05", text)
            self.assertIn("Mothman 2", text)


class ConfirmationTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(
            patch.multiple(
                s, STATE=self.root, ROOT=self.root, HOME=self.root, ARENA=self.root
            )
        )
        self.worker = self.enterContext(patch("scheduler.subprocess.Popen"))
        for folder in ("bots", "maps", "base", "candidate", "new"):
            (self.root / folder).mkdir()
        for filename in (
            "bots/roster.json",
            "policy.json",
            "maps/m.SC2Map",
            "base/identity.json",
            "candidate/identity.json",
            "new/identity.json",
        ):
            save(self.root / filename, {})
        self.state = {"active": {}, "jobs": {"screen": {}}}
        self.screen("candidate", 36)

    def screen(self, name, n):
        plan = self.root / (name + "-plan")
        plan.mkdir()
        (plan / "ready").touch()
        save(
            plan / "details.json",
            {
                "maps": {"m": s.sha(self.root / "maps/m.SC2Map")},
                "policy": digest({}),
                "roster": digest({}),
            },
        )
        save(
            plan / "confirm.json",
            {"matches": [{"map": "m", "random_seed": i} for i in range(n)]},
        )
        save(
            plan / "comparison.json",
            {"valid": 12, "expected": 12, "delta": 1, "faults": []},
        )
        self.state["active"]["sc2"] = {
            "lane": "screen",
            "number": 0,
            "revision": "revision-" + name,
            "candidate": name,
            "baseline": "base",
            "plan": str(plan),
            "path": str(plan),
        }
        # The working tree and the screen plan have already advanced.
        self.state.update(
            revision="latest", baseline="base", candidate="edited", plan="next"
        )
        s.finish(self.state, "sc2", 0)

    def launch(self):
        with (self.root / "lock").open("a") as lock:
            return s.launch("sc2", "confirm", self.state, lock)

    def batch(self, name, n, *, invalid=False, package="pkg"):
        self.launch()
        meta = self.state["active"]["sc2"]
        self.assertEqual((meta["candidate"], meta["number"]), (name, n))
        plan = self.root / (name + "-plan")
        command = self.worker.call_args.args[0]
        self.assertEqual(command[-5:-3], [self.root / "base", self.root / name])
        self.assertEqual(command[-2:], [str(n), str(plan)])
        out = Path(meta["path"])
        rows = chunk(read(plan / "confirm.json")["matches"], n)
        save(out / "fixtures.json", {"matches": rows})
        save(
            out / "comparison.json",
            {
                "valid": len(rows) - int(invalid),
                "expected": len(rows),
                "faults": [],
            },
        )
        (out / "baseline").mkdir()
        pins = {
            "roster_sha256": "r",
            "maps": {"m": "a"},
            "opponents": {"enemy": package},
        }
        save(out / "baseline/summary.json", {"ladder_worker": {"asset_pins": pins}})
        s.finish(self.state, "sc2", 0)

    def test_migrate_unstarted_qualified_revision_only_once(self):
        panel = self.state.pop("confirmations")[0]
        screen = self.root / "runs" / "001-screen"
        screen.mkdir(parents=True)
        meta = {k: panel[k] for k in s.INPUTS}
        save(screen / "job.json", dict(meta, lane="screen"))
        result = read(Path(meta["plan"]) / "comparison.json")
        save(screen / "comparison.json", result)
        s.migrate_confirmation(self.state)
        self.assertEqual(self.state["confirmations"], [panel])
        self.state["confirmations"].clear()
        s.migrate_confirmation(self.state)
        self.assertFalse(self.state["confirmations"])
        del self.state["confirmations"]
        save(screen / "comparison.json", dict(result, valid=11))
        s.migrate_confirmation(self.state)
        self.assertFalse(self.state["confirmations"])
        del self.state["confirmations"]
        save(screen / "comparison.json", result)
        prior = screen.parent / "002-confirm"
        prior.mkdir()
        save(prior / "job.json", dict(meta, lane="confirm"))
        s.migrate_confirmation(self.state)
        self.assertFalse(self.state["confirmations"])

    def test_pinned_panel_survives_edits_retry_restart_and_a_second_screen(self):
        for lane in s.LANES["sc2"][:-1]:
            self.state["jobs"].setdefault(lane, {})["started"] = 1
        self.assertEqual(s.choose("sc2", self.state, 100), "confirm")
        self.launch()
        s.finish(self.state, "sc2", 1)
        self.assertNotEqual(s.choose("sc2", self.state, 100), "confirm")
        self.batch("candidate", 0)
        self.screen("new", 5)
        save(self.root / "incidents.json", ["another tactical drill"])
        save(self.root / "status.json", self.state)
        self.state = read(self.root / "status.json")
        job = self.state["jobs"]["confirm"]
        for n in range(1, 9):
            self.assertNotIn("confirmed", job)
            self.batch("candidate", n)
        self.assertEqual(job["confirmed"], "revision-candidate")
        self.batch("new", 0)
        self.batch("new", 1)
        self.assertEqual(job["confirmed"], "revision-new")
        self.assertFalse(self.state["confirmations"])

    def test_missing_snapshot_never_substitutes_current_source(self):
        self.screen("new", 4)
        (self.root / "candidate/identity.json").unlink()
        self.assertIsNone(self.launch())
        self.worker.assert_not_called()
        self.assertFalse(self.state["active"])
        self.assertIn(
            "confirmation_unavailable", (self.root / "events.jsonl").read_text()
        )
        self.batch("new", 0)

    def test_changed_plan_never_launches(self):
        save(
            self.root / "candidate-plan/confirm.json",
            {"matches": [{"map": "m", "random_seed": 900}]},
        )
        self.assertIsNone(self.launch())
        self.worker.assert_not_called()

    def test_changed_map_never_launches(self):
        (self.root / "maps/m.SC2Map").write_bytes(b"new")
        self.assertIsNone(self.launch())
        self.worker.assert_not_called()

    def test_invalid_pair_cannot_complete_panel(self):
        self.batch("candidate", 0, invalid=True)
        self.assertNotIn("confirmed", self.state["jobs"]["confirm"])
        self.assertFalse(self.state["confirmations"])

    def test_changed_opponent_between_batches_disqualifies_panel(self):
        self.batch("candidate", 0)
        self.batch("candidate", 1, package="updated")
        self.assertFalse(self.state["confirmations"])
        self.assertIn("opponents changed", (self.root / "events.jsonl").read_text())


if __name__ == "__main__":
    unittest.main()
