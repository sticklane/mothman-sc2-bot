#!/usr/bin/env python3
"""Unit tests for deterministic LPT-invariant map & SC2 random_seed assignment."""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import itertools
import json
import py_compile
import sys
import tempfile
import unittest
import zipfile
from collections import Counter
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
RUNNER_PATH = REPO_ROOT / "tools" / "run-local-sc2-arena.py"
PROXY_PATH = REPO_ROOT / "tools" / "sc2-match-proxy.py"

SEASON_MAPS = [
    "IncorporealAIE_v4",
    "LeyLinesAIE_v3",
    "MagannathaAIE_v2",
    "PersephoneAIE_v4",
    "PylonAIE_v4",
    "TorchesAIE_v4",
    "UltraloveAIE_v2",
]


def _load_runner():
    mod_name = "run_local_sc2_arena_under_test"
    if mod_name in sys.modules:
        return sys.modules[mod_name]
    spec = importlib.util.spec_from_file_location(mod_name, RUNNER_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[mod_name] = mod
    spec.loader.exec_module(mod)
    return mod


def _load_proxy():
    # These dependencies are normally available inside the SC2 container.
    spec = importlib.util.spec_from_file_location("test_lobby_proxy", PROXY_PATH)
    assert spec is not None and spec.loader is not None
    proxy = importlib.util.module_from_spec(spec)
    with mock.patch.dict(sys.modules, {
        spec.name: proxy,
        "aiohttp": mock.Mock(),
        "s2clientprotocol": mock.Mock(),
    }):
        spec.loader.exec_module(proxy)
    return proxy


def _make_synthetic_roster(rla) -> dict:
    """26-bot roster matching the real 14 core + 12 unseen structure (offline-safe)."""
    core_names = [
        "12PoolBot", "Chance", "Creepy_strategies", "RustyNikolaj", "SmoothBrain",
        "Thssprtssbt", "mini-puck", "monsterbot", "oberon", "onlyfans",
        "puck", "sludgement2-revived", "titania", "who",
    ]
    unseen_names = [
        "AxeFighter", "Clicadinha", "CryptBotRevival", "ModBotNewBuilds", "Mulebot",
        "PolyMorph", "QueenBot", "Thessaloniki", "VeTerran-revived", "norman",
        "sc2ai_protoss", "zig-reapers",
    ]
    roster = {}
    for idx, name in enumerate(core_names + unseen_names, start=1):
        roster[name] = rla.BotSpec(
            name=name,
            race=("Z", "T", "P")[idx % 3],
            bot_type="cpplinux",
            source_dir=Path("/tmp/fake-bot"),
            is_mothman=False,
            elo=1000 + idx * 15,
            gauntlet_core=(name in core_names),
        )
    return roster


def _make_args(
    *,
    bots: str = "Mothman-Z,Mothman-T,Mothman-P",
    opponents: str = "all",
    include_selfplay: bool = True,
    schedule_order: str = "lpt",
    bench_seed: str = "mothman-v1",
    matches_per_pair: int = 1,
    match_file: str | None = None,
) -> argparse.Namespace:
    return argparse.Namespace(
        bots=bots,
        opponents=opponents,
        include_selfplay=include_selfplay,
        selfplay_matches=6,
        selfplay_limit=None,
        selfplay_baseline=False,
        matches_per_pair=matches_per_pair,
        match_file=match_file,
        mothman_mode="source",
        schedule_order=schedule_order,
        bench_seed=bench_seed,
    )


class TestDeterministicArenaSeeding(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.rla = _load_runner()
        cls.roster = _make_synthetic_roster(cls.rla)
        cls.arena_dir = Path("/tmp/fake-arena")

    def _task_map(self, tasks) -> dict[tuple[str, str, str], tuple[str, int]]:
        out: dict[tuple[str, str, str], tuple[str, int]] = {}
        for t in tasks:
            key = (t.bot1.name, t.bot2.name, t.cohort)
            self.assertNotIn(key, out, f"Duplicate matchup key {key}")
            out[key] = (t.map_name, t.random_seed)
        return out

    def test_lpt_wall_estimate_invariance(self) -> None:
        args = _make_args(schedule_order="lpt", bench_seed="mothman-v1")
        est_a = (
            {("mothman-z", "oberon"): 600.0, ("mothman-p", "titania"): 50.0},
            {"oberon": 500.0, "titania": 60.0},
        )
        est_b = (
            {("mothman-z", "oberon"): 40.0, ("mothman-p", "titania"): 620.0},
            {"oberon": 45.0, "titania": 610.0},
        )
        with mock.patch.object(self.rla, "load_historical_wall_estimates", return_value=est_a):
            tasks_a = self.rla.build_match_tasks(
                args, self.roster, list(SEASON_MAPS), self.arena_dir, REPO_ROOT, stage_mothman=False
            )
        with mock.patch.object(self.rla, "load_historical_wall_estimates", return_value=est_b):
            tasks_b = self.rla.build_match_tasks(
                args, self.roster, list(reversed(SEASON_MAPS)), self.arena_dir, REPO_ROOT, stage_mothman=False
            )

        self.assertEqual(len(tasks_a), 84)
        self.assertEqual(len(tasks_b), 84)
        # Execution order MUST differ when LPT estimates invert,
        # while (map_name, random_seed) MUST stay 100% identical!
        order_a = [(t.bot1.name, t.bot2.name) for t in tasks_a]
        order_b = [(t.bot1.name, t.bot2.name) for t in tasks_b]
        self.assertNotEqual(order_a, order_b)
        self.assertEqual(self._task_map(tasks_a), self._task_map(tasks_b))

    def test_schedule_order_invariance(self) -> None:
        with mock.patch.object(self.rla, "load_historical_wall_estimates", return_value=({}, {})):
            t_lpt = self.rla.build_match_tasks(
                _make_args(schedule_order="lpt"),
                self.roster, SEASON_MAPS, self.arena_dir, REPO_ROOT, stage_mothman=False,
            )
            t_int = self.rla.build_match_tasks(
                _make_args(schedule_order="interleaved"),
                self.roster, SEASON_MAPS, self.arena_dir, REPO_ROOT, stage_mothman=False,
            )
            t_seq = self.rla.build_match_tasks(
                _make_args(schedule_order="sequential"),
                self.roster, SEASON_MAPS, self.arena_dir, REPO_ROOT, stage_mothman=False,
            )
        m_lpt = self._task_map(t_lpt)
        self.assertEqual(m_lpt, self._task_map(t_int))
        self.assertEqual(m_lpt, self._task_map(t_seq))

    def test_subset_vs_full_invariance(self) -> None:
        with mock.patch.object(self.rla, "load_historical_wall_estimates", return_value=({}, {})):
            full = self._task_map(
                self.rla.build_match_tasks(
                    _make_args(opponents="all", include_selfplay=True),
                    self.roster, SEASON_MAPS, self.arena_dir, REPO_ROOT, stage_mothman=False,
                )
            )
            for opp_preset, inc_sp in (
                ("oberon", False),
                ("canary", False),
                ("core", False),
                ("self_6", True),
            ):
                sub = self._task_map(
                    self.rla.build_match_tasks(
                        _make_args(opponents=opp_preset, include_selfplay=inc_sp),
                        self.roster, SEASON_MAPS, self.arena_dir, REPO_ROOT, stage_mothman=False,
                    )
                )
                self.assertGreater(len(sub), 0)
                for k, v in sub.items():
                    self.assertIn(k, full)
                    self.assertEqual(v, full[k], f"Mismatch for {k} under preset={opp_preset}")

    def test_random_bench_seed_disables_rng_seeding(self) -> None:
        with mock.patch.object(self.rla, "load_historical_wall_estimates", return_value=({}, {})):
            for raw_seed in ("random", "0", ""):
                tasks = self.rla.build_match_tasks(
                    _make_args(opponents="canary", include_selfplay=False, bench_seed=raw_seed),
                    self.roster, SEASON_MAPS, self.arena_dir, REPO_ROOT, stage_mothman=False,
                )
                self.assertEqual(len(tasks), 18)
                self.assertTrue(all(t.random_seed == 0 for t in tasks))
                self.assertTrue(all(t.map_name in SEASON_MAPS for t in tasks))

    def test_match_file_explicit_and_default_seeding(self) -> None:
        payload = [
            {"bot": "Mothman-P", "opponent": "titania", "map": "PylonAIE_v4", "random_seed": 424242},
            {"bot": "Mothman-T", "opponent": "oberon"},
        ]
        with tempfile.TemporaryDirectory() as td:
            mf = Path(td) / "matches.json"
            mf.write_text(json.dumps(payload), encoding="utf-8")
            tasks = self.rla.build_match_tasks(
                _make_args(match_file=str(mf), bench_seed="mothman-v1"),
                self.roster, SEASON_MAPS, self.arena_dir, REPO_ROOT, stage_mothman=False,
            )
        self.assertEqual(len(tasks), 2)
        self.assertEqual(tasks[0].map_name, "PylonAIE_v4")
        self.assertEqual(tasks[0].random_seed, 424242)
        exp_mp, exp_seed = self.rla.deterministic_map_and_seed(
            "mothman-v1", "Mothman-T", "oberon", 0, SEASON_MAPS
        )
        self.assertEqual(tasks[1].map_name, exp_mp)
        self.assertEqual(tasks[1].random_seed, exp_seed)

    def test_map_balance_and_seed_uniqueness_across_84_games(self) -> None:
        with mock.patch.object(self.rla, "load_historical_wall_estimates", return_value=({}, {})):
            tasks = self.rla.build_match_tasks(
                _make_args(opponents="all", include_selfplay=True, bench_seed="mothman-v1"),
                self.roster, SEASON_MAPS, self.arena_dir, REPO_ROOT, stage_mothman=False,
            )
        self.assertEqual(len(tasks), 84)
        seeds = [t.random_seed for t in tasks]
        self.assertTrue(all(1 <= s <= 2147483647 for s in seeds))
        self.assertEqual(len(set(seeds)), 84, "Expected all 84 matchup seeds to be unique")

        per_bot: dict[str, Counter] = {b: Counter() for b in ("Mothman-Z", "Mothman-T", "Mothman-P")}
        total = Counter()
        for t in tasks:
            total[t.map_name] += 1
            if t.cohort != "selfplay":
                per_bot[t.bot1.name][t.map_name] += 1

        for b, cnt in per_bot.items():
            counts = [cnt[m] for m in SEASON_MAPS]
            self.assertGreaterEqual(min(counts), 2, f"{b} map distribution too low: {dict(cnt)}")
            self.assertLessEqual(max(counts), 5, f"{b} map distribution too high: {dict(cnt)}")
        tot_counts = [total[m] for m in SEASON_MAPS]
        self.assertGreaterEqual(min(tot_counts), 9, f"Total map distribution too low: {dict(total)}")
        self.assertLessEqual(max(tot_counts), 15, f"Total map distribution too high: {dict(total)}")

    def test_reference_only_matches_the_exact_fixture(self) -> None:
        row = {"bot1": "Mothman-XC", "bot2": "rival", "map": "map", "random_seed": 91,
               "bot2_race": "P", "p1_start_xy": [23.5, 90.5],
               "our_telemetry": {"actual_race_played": "Zerg"}}
        key = ("Mothman-XC", "rival", "map", 91)
        expected = {key: [23.5, 90.5, "Zerg"]}
        for outcome in ("Player1Win", "Player2Win", "Tie", "Player1Crash"):
            self.assertEqual(self.rla.reference_starts([dict(row, raw_result=outcome)]), expected)
        for change in ({"p1_start_xy": None}, {"our_telemetry": {}}, {"bot2_race": "R"}, {"random_seed": 0}):
            self.assertFalse(self.rla.reference_starts([row | change]))
        with self.assertRaises(ValueError):
            self.rla.reference_starts([row, row])

    def test_random_opponent_needs_the_recorded_replay(self) -> None:
        import hashlib
        with tempfile.TemporaryDirectory() as directory:
            replay = Path(directory) / "game"
            replay.write_bytes(b"replay")
            key = ("Mothman-X", "other", "map", 87)
            evidence = {"opponent": "Zerg", "sha256": hashlib.sha256(b"replay").hexdigest()}
            row = {
                "bot1": key[0], "bot2": key[1], "map": key[2], "random_seed": key[3],
                "p1_start_xy": [23.5, 75.5], "bot2_race": "R", "replay_path": str(replay),
                "random_start": evidence, "our_telemetry": {"actual_race_played": "Terran"},
            }
            actual = self.rla.reference_starts([row])
            self.assertEqual(actual, {key: [23.5, 75.5, "Terran", "Zerg"]})
            task = argparse.Namespace(bot1=argparse.Namespace(name=key[0], race="R"),
                                      bot2=argparse.Namespace(name=key[1], race="R"),
                                      map_name=key[2], random_seed=key[3])
            launch = mock.Mock(side_effect=[
                {"rejected_lobby": [23.5, 75.5, "Terran", "Protoss"]},
                {"game_steps": 300},
            ])
            result = self.rla.play_paired_start(task, actual, launch)
            self.assertEqual(len(result["rejected_lobbies"]), 1)
            self.assertEqual((task.bot1.race, task.bot2.race), ("R", "R"))
            self.assertEqual(launch.call_args_list, [mock.call(actual[key], i) for i in (0, 1)])
            self.assertFalse(self.rla.reference_starts([dict(row, random_start=["Zerg"])]))
            replay.write_bytes(b"different")
            self.assertFalse(self.rla.reference_starts([row]))
            replay.unlink()
            self.assertFalse(self.rla.reference_starts([row]))

    def test_match_enforces_roster_races_at_join(self) -> None:
        rla = self.rla
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "logs").mkdir()
            task = rla.MatchTask(1, rla.BotSpec("A", "R", "python", root),
                                 rla.BotSpec("B", "P", "python", root), "map", "match")

            class StopBeforeLaunch(BaseException):
                pass

            with (mock.patch.object(rla, "clone_bot_dir"),
                  mock.patch.object(rla.subprocess, "Popen", side_effect=StopBeforeLaunch) as launch,
                  self.assertRaises(StopBeforeLaunch)):
                rla.run_single_match(task, 1, root, root, root, "source", "image", "runtime",
                                     900, 40320, 50, 3, False, False, "test")
            cmd = launch.call_args.args[0]
            self.assertIn("--validate-race", cmd)
            self.assertEqual(cmd[cmd.index("--bot1-race") + 1], "R")
            self.assertEqual(cmd[cmd.index("--bot2-race") + 1], "P")

    def test_opponent_start_uses_only_own_units_at_loop_zero(self) -> None:
        import asyncio
        from types import SimpleNamespace as NS

        proxy = _load_proxy()

        def reply(unit, loop=0, owner=1):
            hall = NS(alliance=owner, unit_type=unit, pos=NS(x=23.5, y=75.5))
            obs = NS(game_loop=loop, raw_data=NS(units=[hall]))
            return NS(HasField=lambda field: field == "observation", observation=NS(observation=obs))

        expected = [23.5, 75.5, "Terran", "Zerg"]
        for first, second, socket, wanted, count in [
            (reply(18), reply(86), "two", None, 2),
            (reply(18), reply(59), "two", [23.5, 75.5, "Terran", "Protoss"], 2),
            (reply(59), reply(86), "two", [23.5, 75.5, "Protoss"], 1),
            (reply(18), reply(59, loop=1), "two", None, 2),
            (reply(18), reply(59, owner=4), "two", None, 2),
            (reply(18), reply(59), None, None, 1),
            (reply(18, loop=1), reply(59), "two", None, 1),
        ]:
            proxy.sc2_rpc = mock.AsyncMock(side_effect=[first, second])
            result = asyncio.run(proxy.mismatched_start(expected, "one", socket))
            self.assertEqual(result, wanted)
            self.assertEqual([c.args[0] for c in proxy.sc2_rpc.await_args_list], ["one","two"][:count])
        proxy.sc2_rpc = mock.AsyncMock(return_value=reply(18))
        self.assertIsNone(asyncio.run(proxy.mismatched_start(expected[:3], "one", "two")))
        self.assertEqual(proxy.sc2_rpc.await_count, 1)

    def test_only_native_archives_receive_the_controller_loop_cap(self) -> None:
        proxy = _load_proxy()
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            cfg = proxy.BotCfg(1, "Mothman-Z", "Z", "cpplinux", root, root / "log",
                               8081, 5001, "Mothman-Z2")
            manifest = root / "native_manifest.json"
            plain = proxy.build_bot_command(cfg, max_game_time=33600)
            self.assertNotIn("--loop-limit", plain)
            (root / "matchplay").touch()
            manifest.write_text(json.dumps({
                "format_version": 1, "name": cfg.name, "matchplay_sha256": "a" * 64,
            }), encoding="utf-8")
            for cap, limit in [(33600, 33600), (33599, 33600), (1, 4)]:
                with self.subTest(cap=cap):
                    self.assertEqual(proxy.build_bot_command(cfg, max_game_time=cap),
                                     plain + ["--loop-limit", str(limit)])
            for cap in [0, -1, 2**32 - 1]:
                with self.subTest(cap=cap):
                    self.assertEqual(proxy.build_bot_command(cfg, max_game_time=cap), plain)
            manifest.write_text("{}", encoding="utf-8")
            self.assertEqual(proxy.build_bot_command(cfg, max_game_time=33600), plain)

    def test_native_limit_report_is_kept_as_arena_telemetry(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "bot.log"
            report = {"mode": "join", "result": "Limit", "end_tick": 33600,
                      "loop_limit": 33600, "player_results": [], "stats": {}}
            path.write_text(json.dumps(report) + "\n", encoding="utf-8")
            self.assertEqual(self.rla.parse_mothman_telemetry(path), report)
            path.write_text('Error: "expected a binary SC2 response"\n', encoding="utf-8")
            self.assertEqual(self.rla.parse_mothman_telemetry(path), {})

    def test_only_a_preplay_rejection_can_retry(self) -> None:
        task = argparse.Namespace(bot1=argparse.Namespace(name="Mothman-XC", race="R"),
                                  bot2=argparse.Namespace(name="rival"), map_name="map", random_seed=91)
        key = ("Mothman-XC", "rival", "map", 91)
        expected = [23.5, 90.5, "Zerg"]
        wrong = [23.5, 90.5, "Terran"]
        for outcome in ("Player2Win", "Tie", "Player1Crash", "ContainerError", "HarnessTimeout"):
            launch = mock.Mock(side_effect=[{"rejected_lobby": wrong}, {"raw_result": outcome}])
            result = self.rla.play_paired_start(task, {key: expected}, launch)
            self.assertEqual(result["rejected_lobbies"], [wrong])
            self.assertEqual(result["raw_result"], outcome)
            self.assertEqual(launch.call_args_list, [mock.call(expected, 0), mock.call(expected, 1)])
        task.random_seed = 92
        launch = mock.Mock(return_value={"raw_result": "Tie"})
        self.rla.play_paired_start(task, {key: expected}, launch)
        launch.assert_called_once_with(None, 0)

    def test_final_lobby_plays_even_if_starts_never_match(self) -> None:
        def launch(start, attempt):
            if start:
                return {"rejected_lobby": [12.5, 33.5, "Protoss"]}
            return {"game_steps": 9000, "attempt": attempt}

        key = ("bot", "rival", "map", 1)
        for race, limit in (("P", 6), ("R", 25)):
            task = argparse.Namespace(bot1=argparse.Namespace(name="bot", race=race),
                                      bot2=argparse.Namespace(name="rival"), map_name="map", random_seed=1)
            row = self.rla.play_paired_start(task, {key: [33.5, 12.5, "Protoss"]}, launch)
            self.assertEqual((row["attempt"], row["game_steps"]), (limit, 9000))
            self.assertEqual(len(row["rejected_lobbies"]), limit)
            self.assertEqual(row["lobby_limit"], "draws")

    def test_slow_lobby_plays_next_draw_without_more_filtering(self) -> None:
        task = argparse.Namespace(bot1=argparse.Namespace(name="X", race="R"),
                                  bot2=argparse.Namespace(name="rival"), map_name="map", random_seed=1)
        expected = [12.5, 33.5, "Zerg"]
        ref = {("X", "rival", "map", 1): expected}
        launch = mock.Mock(side_effect=[{"rejected_lobby": [12.5, 33.5, "Terran"]},
                                        {"raw_result": "Player2Win"}])
        with mock.patch.object(self.rla.time, "monotonic", side_effect=[4, 185]):
            row = self.rla.play_paired_start(task, ref, launch)
        self.assertEqual(launch.call_args_list, [mock.call(expected, 0), mock.call(None, 1)])
        self.assertEqual(row["lobby_limit"], "time")
        self.assertEqual(row["lobby_wait_sec"], 181)
        self.assertEqual(row["raw_result"], "Player2Win")

    def test_match_after_old_limit_keeps_random_and_first_played_outcome(self) -> None:
        task = argparse.Namespace(bot1=argparse.Namespace(name="XC", race="R"),
                                  bot2=argparse.Namespace(name="rival"), map_name="map", random_seed=1)
        expected = [12.5, 33.5, "Terran"]
        ref = {("XC", "rival", "map", 1): expected}
        rejected = {"rejected_lobby": [12.5, 33.5, "Zerg"]}
        launch = mock.Mock(side_effect=[rejected] * 9 + [{"raw_result": "Player1Crash"}])
        row = self.rla.play_paired_start(task, ref, launch)
        self.assertEqual(launch.call_args_list, [mock.call(expected, i) for i in range(10)])
        self.assertIsNone(row["lobby_limit"])
        self.assertEqual(row["raw_result"], "Player1Crash")
        self.assertEqual((task.random_seed, task.bot1.race), (1, "R"))
        mixed = mock.Mock(return_value={**rejected, "raw_result": "Player2Win"})
        with self.assertRaises(RuntimeError):
            self.rla.play_paired_start(task, ref, mixed)
        self.assertEqual(mixed.call_count, 1)

    def test_syntax_and_proxy_seed_contract(self) -> None:
        py_compile.compile(str(RUNNER_PATH), doraise=True)
        py_compile.compile(str(PROXY_PATH), doraise=True)
        proxy_src = PROXY_PATH.read_text(encoding="utf-8")
        for token in ("--random-seed", "random_seed", "p1_start_xy", "p2_start_xy"):
            self.assertIn(token, proxy_src)

    def test_spawn_balance_aggregation_and_summary_line(self) -> None:
        records = [
            {"bot1": "Mothman-P", "p1_start_xy": [117.5, 20.5], "p2_start_xy": [14.5, 115.5]},  # SE (South)
            {"bot1": "Mothman-P", "p1_start_xy": [14.5, 115.5], "p2_start_xy": [117.5, 20.5]},  # NW (North)
            {"bot1": "Mothman-Z", "p1_start_xy": [150.0, 140.0], "p2_start_xy": [30.0, 40.0]},  # NE (North)
            {"bot1": "Mothman-T", "p1_start_xy": [30.0, 40.0], "p2_start_xy": [150.0, 140.0]},  # SW (South)
            {"bot1": "Mothman-T", "p1_start_xy": None, "p2_start_xy": None},                    # unobserved
        ]
        sb = self.rla.aggregate_spawn_balance(records)
        ov = sb["overall"]
        self.assertEqual(ov["observed"], 4)
        self.assertEqual(ov["north"], 2)
        self.assertEqual(ov["south"], 2)
        self.assertEqual(ov["north_pct"], 50.0)
        self.assertEqual(ov["quadrants"], {"NE": 1, "NW": 1, "SE": 1, "SW": 1})
        self.assertEqual(sb["by_bot"]["Mothman-P"]["north"], 1)
        self.assertEqual(sb["by_bot"]["Mothman-P"]["south"], 1)
        self.assertEqual(sb["by_bot"]["Mothman-Z"]["north_pct"], 100.0)
        self.assertEqual(sb["by_bot"]["Mothman-T"]["south_pct"], 100.0)

        dummy_summary = {
            "run_id": "test_run",
            "repo_commit": "abc12345",
            "mothman_mode": "source",
            "schedule_order": "lpt",
            "concurrency": 4,
            "wall_elapsed_sec": 10.0,
            "image": "img",
            "totals": {
                "wins": 2, "losses": 2, "ties": 0, "errors": 0,
                "win_rate_pct": 50.0, "clean_wins": 2, "clean_losses": 2,
                "opp_crash_or_timeout_wins": 0, "our_crash_or_timeout_losses": 0,
                "avg_game_minutes": 10.0, "avg_bot1_step_ms": 12.0,
            },
            "spawn_balance": sb,
            "by_bot": {},
            "by_opponent": {},
            "by_cohort": {},
            "matches": [],
        }
        txt = self.rla.format_summary_text(dummy_summary)
        self.assertIn("Spawn balance: 2N/2S (50.0%N) [NE=1 NW=1 SE=1 SW=1]", txt)
        self.assertIn("P:1N/1S(50%N)", txt)
        self.assertIn("Z:1N/0S(100%N)", txt)
        self.assertIn("T:0N/1S(0%N)", txt)


class FrozenControlTests(unittest.TestCase):
    def test_record_inputs_rejects_aliases_and_tracks_both_packages(self):
        runner = _load_runner()
        def bot(name, source):
            return runner.BotSpec(name, "Z", "cpplinux", is_mothman=True,
                                  bot_mode="zip", source_bot_name=source)

        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / "ladder"
            folder.mkdir()
            names = ("Mothman-ZR", "Mothman-Z2")
            for name in names:
                (folder / (name + ".zip")).write_bytes(name.encode())
            left, right = [bot(name, name) for name in names]
            pair = runner.MatchTask(1, left, right, "map", "test")
            self.assertEqual(runner.record_archive_inputs(Path(tmp), [pair]),
                             {n: hashlib.sha256(n.encode()).hexdigest() for n in names})
            alias = runner.MatchTask(2, left, bot(names[1], "Mothman-Z"), "map", "alias")
            with self.assertRaisesRegex(ValueError, "named Mothman ZIPs"):
                runner.record_archive_inputs(Path(tmp), [alias])

    def test_checkpoint_only_counts_finished_matches(self):
        runner = _load_runner()
        saved = []
        rows, _ = runner.execute_arena_matches(
            [1, 2, 3], 1, lambda index, *_: {"index": index, "skipped_early_stop": index == 2},
            on_progress=lambda results: saved.append([r["index"] for r in results]),
        )
        self.assertEqual([len(batch) for batch in saved], [1, 2])
        self.assertCountEqual(saved[-1], [1, 3])
        self.assertEqual([r["index"] for r in rows], [1, 3])

    def test_frozen_archives_require_their_own_packages_and_preserve_identity(self):
        runner = _load_runner()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "ladder").mkdir()
            for race, suffix in itertools.product("PTZX", "2R"):
                base = "Mothman-" + race
                name = base + suffix
                self.assertIsNone(runner.mothman_variant(name, "source"))
                self.assertEqual(runner.mothman_variant(name, "zip")["race"],
                                 runner.MOTHMAN_VARIANTS[base]["race"])
                with zipfile.ZipFile(root / "ladder" / (base + ".zip"), "w") as archive:
                    archive.writestr(base, "candidate")
                with self.assertRaisesRegex(RuntimeError, "Missing Mothman zip"):
                    runner.stage_mothman_cache(name, "zip", root, root)
                with zipfile.ZipFile(root / "ladder" / (name + ".zip"), "w") as archive:
                    archive.writestr(name, "control")
                staged = runner.stage_mothman_cache(name, "zip", root, root)
                self.assertEqual((staged / name).read_text(), "control")
                with self.assertRaisesRegex(ValueError, "cheese profile"):
                    runner.stage_mothman_cache(name, "zip", root, root, "auto")


if __name__ == "__main__":
    unittest.main(verbosity=2)
