import io
import json
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

import host_replays
from scorecard import (
    ENGINES,
    ENTRIES,
    comparison,
    gallery,
    ladder,
    new_references,
    order_panel,
    scorecard,
    standings,
    summarize,
)
from worker_drills import mining_start, paired_losses, panel, replay_loss


class ReviewTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / "arena/eval-loop/runtime"
        self.root.mkdir(parents=True)

    def test_report_missing_recent_matchups(self):
        folder = self.root / "play"
        folder.mkdir()
        rows = [
            {"key": "pro1", "side": 1, "year": 2024, "match": "TvT"},
            {"key": "pro2", "side": 1, "year": 2026, "match": "PvP"},
            {"key": "pro2", "side": 2, "year": 2026, "match": "PvP"},
        ]
        (folder / "players.json").write_text(
            json.dumps({"rows": rows, "stamp": [0, []]})
        )
        (folder / "coverage.json").write_text(
            json.dumps({"stats": {"graded": 0, "episodes": 0}})
        )
        report = new_references(self.root)
        self.assertIn("2026 (1)", report)
        self.assertIn("No 2025 or 2026 examples for PvT, PvZ, TvT, TvZ, ZvZ.", report)

    def test_download_staging(self):
        path = self.root / "pack.zip"
        with zipfile.ZipFile(path, "w") as pack:
            pack.writestr("game.SC2Replay", b"test")
        digest = host_replays.checksum(path)
        data = path.read_bytes()
        path.unlink()
        with (
            patch("urllib.request.urlopen", return_value=io.BytesIO(data)),
            self.assertRaises(ValueError),
        ):
            host_replays.download(self.root, path.name, "bad")
        self.assertFalse(path.exists())
        with patch("urllib.request.urlopen", return_value=io.BytesIO(data)) as request:
            for _ in range(2):
                host_replays.download(self.root, path.name, digest)
            request.assert_called_once()
        self.assertEqual(path.read_bytes(), data)

    def test_order_review_needs_both_native_clips_for_synchronized_playback(self):
        folder = self.root / "highlights"
        folder.mkdir()
        rows = [
            {
                "title": "A & B",
                "video": key,
                "sha": key,
                "side": 1,
                "label": "Drill",
                "loop": 224,
                "losses": [6, 2],
                "decision": "Attack",
                "note": "",
            }
            for key in ("a" * 64, "b" * 64)
        ]
        (folder / "orders.json").write_text(
            json.dumps(
                {
                    "question": "What happened?",
                    "examples": rows,
                    "test": "",
                    "seconds": 12,
                }
            )
        )
        (folder / (rows[0]["video"] + ".mp4")).touch()
        self.assertNotIn("<video", order_panel(self.root))
        (folder / (rows[0]["video"] + ".game.mp4")).write_bytes(b"native")
        self.assertNotIn('id="play-pair"', order_panel(self.root))
        (folder / (rows[1]["video"] + ".game.mp4")).write_bytes(b"native")
        (folder / (rows[1]["video"] + ".mp4")).touch()
        html = order_panel(self.root)
        self.assertEqual(html.count("<video"), 2)
        self.assertIn('id="play-pair"', html)
        self.assertIn("A &amp; B", html)
        self.assertIn("6 defenders and 2 attackers", html)

    def test_worker_income_is_visible_even_on_a_tied_result(self):
        pair = {"id": "raid", "delta": 0, "baseline_result": "win", "result": "win"}
        (self.root / "comparison.json").write_text(json.dumps([pair]))
        for arm in ("candidate", "baseline"):
            row = {
                "id": "raid", "terrain": "mineral-line-harass", "allow_macro": False,
                "p1_start_types": {"drone": 16}, "workers_lost": 3,
                "mining_uptime_pct": 81.2, "minerals_gathered": 450,
            }
            if arm == "candidate":
                row.update(defended_hall={"status": "undefended_under_fire", "remaining": 136.2},
                           mining_uptime_basis="active-order", minerals_gathered=370,
                           idle_mineral_carriers_end=4, max_idle_cargo_loops=619)
            dest = self.root / arm
            dest.mkdir()
            (dest / "arena.json").write_text(json.dumps({"scenarios": [row]}))
        html = panel(paired_losses(self.root, 1))
        self.assertLess(html.index("450 minerals gathered"), html.index("370 minerals gathered"))
        self.assertEqual(html.count("81.2% mining orders"), 1)
        self.assertIn("4 idle with minerals at end", html)
        self.assertIn("619 loops", html)
        self.assertIn("136 HP including shields", html)
        self.assertIn("Under fire with no armed defender", html)
        self.assertEqual(html.count("Start unverified"), 2)

    def test_worker_start_checks_each_mineral_line(self):
        main = dict(loop=36, halls=1, patches=8, geysers=2, workers=18, expected=18, mining=18)
        natural = dict(main, workers=16, expected=16, mining=16)
        row = dict(start_loop=36, mining_line=main, two_base_setup={
            "main": dict(workers=18, mining_line=main),
            "natural": dict(workers=16, mining_line=natural),
        })
        row["two_base"] = dict(main={"workers_lost": 18}, natural={"workers_lost": 1})
        self.assertNotIn("picked up minerals here", mining_start(row, 34))
        row["two_base"]["natural"]["local_pickups"] = {"workers": 15, "loads": 56}
        self.assertIn("15 picked up minerals here (56 loads)", mining_start(row, 34))
        row["two_base"]["main"]["transfer_pickups"] = {"workers": 3, "surviving": 0}
        self.assertIn("3 picked up minerals at the other base (0 survived)", mining_start(row, 34))
        self.assertNotIn("delivered", mining_start(row, 34))
        row["two_base"]["main"]["transfer_deposits"] = dict(workers=0, loads=0)
        row["two_base"]["natural"]["local_deposits"] = dict(workers=14, loads=51)
        self.assertIn("no delivery confirmed", mining_start(row, 34))
        self.assertIn("14 delivered (51 loads)", mining_start(row, 34))
        row["two_base"]["natural"]["local_deposits"]["workers"] = 16
        self.assertNotIn("delivered", mining_start(row, 34))
        self.assertIn("all starting workers lost", mining_start(row, 34))
        self.assertIn("1 lost", mining_start(row, 34))
        self.assertIn("Main · 18 of 18", mining_start(row, 34))
        self.assertIn("Natural · 16 of 16", mining_start(row, 34))
        self.assertIn("Check worker count", mining_start(row, 18))
        natural["loop"] = 40
        self.assertIn("Natural · Start unverified", mining_start(row, 34))
        del row["two_base_setup"]["natural"]["mining_line"]
        self.assertIn("Natural · Start unverified", mining_start(row, 34))

    def test_damage_and_stops_after_moving_follow_the_starting_cohort(self):
        row = {
            "two_base_setup": {"main": {"workers": 18}, "natural": {"workers": 16}},
            "two_base": {"main": {"workers_lost": 18}, "natural": {"workers_lost": 1}},
        }
        self.assertNotIn("idle after moving", mining_start(row, 34))
        pauses = [
            dict(tag=4, from_loop=20, last_idle_loop=244, outcome="open"),
            dict(tag=8, from_loop=8, last_idle_loop=16, outcome="ordered", hp_drops=7),
            dict(tag=8, from_loop=28, last_idle_loop=40, outcome="absent", hp_drops=3),
            dict(tag=7, from_loop=244, last_idle_loop=244, outcome="open"),
            dict(tag=9, from_loop=4, last_idle_loop=200, outcome="ordered", exit_hp_drop=5),
        ]
        row["two_base"]["natural"]["pauses_after_move"] = pauses
        self.assertIn("1 took damage while idle", mining_start(row, 34))
        self.assertIn("1 still idle after moving (longest 10.0s)", mining_start(row, 34))
        pauses.append(dict(tag=5, from_loop=188, last_idle_loop=244, outcome="open"))
        self.assertIn("2 still idle after moving", mining_start(row, 34))
        pauses.append(pauses[0])
        self.assertNotIn("idle after moving", mining_start(row, 34))
        row["two_base"]["main"]["pauses_after_move"] = pauses[:1]
        self.assertNotIn("idle after moving", mining_start(row, 34))

    def test_worker_start_uses_the_release_observation(self):
        line = {
            "loop": 76,
            "halls": 1,
            "patches": 8,
            "geysers": 2,
            "expected": 16,
            "workers": 16,
            "mining": 16,
        }
        row = {"start_loop": 76, "mining_line": line}
        self.assertEqual(
            mining_start(row, 16),
            "16 of 16 starting workers mining, 8 patches, 2 geysers",
        )
        self.assertIn("Check worker count", mining_start(row, 17))
        line.update(mining=10)
        self.assertIn("10 of 16", mining_start(row, 16))
        line.update(geysers=1)
        self.assertIn("Check layout", mining_start(row, 16))
        line.update(loop=72)
        self.assertEqual(mining_start(row, 16), "Start unverified")

    def test_wave(self):
        row = {"start_loop": 120, "end_loop": 220, "p2_start_types": {"zergling": 1}}
        game = {
            "born": [[118, 2, "Zergling"]],
            "end": 230,
            "kills": [
                [119, 1, "Probe"],
                [140, 2, "Drone"],
                [156, 1, "Stalker"],
                [160, 1, "Probe"],
                [221, 1, "Probe"],
            ],
        }
        self.assertEqual(replay_loss(game, row), 1)
        self.assertIsNone(replay_loss(dict(game, end=202), row))
        self.assertIsNone(replay_loss(dict(game, born=[[118, 2, "Roach"]]), row))

    def test_comparable_only(self):
        root = self.root
        event = {
            "event": "completed",
            "revision": "abc",
            "lane": "screen",
            "path": str(root),
        }
        events = [event, dict(event, revision="old"), event]
        (root / "events.jsonl").write_text("\n".join(map(json.dumps, events)))
        fixture = ["A", "B", "Arena", 1]
        first = {
            "bot1": "A",
            "bot2": "B",
            "map": "Arena",
            "random_seed": 1,
            "raw_result": "Player1Win",
        }
        for arm, pos in [("candidate", 1), ("baseline", 2)]:
            (root / arm).mkdir()
            (root / arm / "summary.json").write_text(
                json.dumps(
                    {
                        "matches": [
                            first,
                            dict(first, random_seed=2, p1_start_xy=[pos, 5]),
                        ]
                    }
                )
            )
        (root / "comparison.json").write_text(
            json.dumps(
                {
                    "expected": 2,
                    "valid": 1,
                    "gained": 0,
                    "lost": 0,
                    "pairs": [{"fixture": fixture}],
                    "missing_or_invalid": [[fixture[:3] + [2], "invalid"]],
                }
            )
        )
        counts = summarize(root, "abc")["screen"]
        self.assertEqual(
            (counts["candidatePlayer1Win"], counts["valid"], counts["spawns"]),
            (1, 1, 1),
        )
        self.assertFalse(summarize(root, "other"))

    def test_random_openings_are_distinct_from_comparable_outcomes(self):
        root = self.root
        (root / "events.jsonl").write_text(
            json.dumps(
                {
                    "event": "completed",
                    "revision": "abc",
                    "lane": "screen",
                    "path": str(root),
                }
            )
        )
        row = {
            "bot1": "X",
            "bot1_race": "R",
            "bot2": "B",
            "map": "Arena",
            "p1_start_xy": [1, 2],
            "raw_result": "Tie",
            "our_telemetry": {"actual_race_played": "Terran"},
        }
        for arm in ("baseline", "candidate"):
            (root / arm).mkdir()
            rows = [dict(row, random_seed=i) for i in (1, 2)]
            if arm == "candidate":
                for game in rows:
                    game.update(
                        paired_start=[1, 2, "Terran"],
                        lobby_wait_sec=7.5,
                        rejected_lobbies=[[3, 4, "Zerg"]],
                    )
                rows[1].update(
                    lobby_limit="draws", our_telemetry={"actual_race_played": "Zerg"}
                )
            (root / arm / "summary.json").write_text(json.dumps({"matches": rows}))
        (root / "comparison.json").write_text(
            json.dumps(
                {
                    "expected": 2,
                    "valid": 0,
                    "gained": 0,
                    "lost": 0,
                    "pairs": [],
                    "missing_or_invalid": [
                        [["X", "B", "Arena", i], "invalid"] for i in (1, 2)
                    ],
                }
            )
        )
        page = scorecard(root, "abc", {"screen": "Screen"})
        self.assertIn("Among Random entries, 1 of 2 matched", page)
        self.assertIn("15 seconds", page)
        self.assertIn("retry limit", page)
        self.assertIn("0 counted", page)

    def test_latest_complete_replay_refresh_supersedes_older_actions_report(self):
        ratings = self.root / "ratings"
        ratings.mkdir()
        (ratings / "old.json").write_text(
            json.dumps(
                {
                    "run_id": 3,
                    "at": "2026-12-14T00:00:00Z",
                    "bots": [{"name": "Mothman-X", "active": True, "elo": 1500}],
                }
            )
        )
        bots = {
            name: {
                "active": True,
                "version": version,
                "elo": 1420,
                "uploaded_at": "2026-12-17T18:21:27+01:00",
            }
            for name, version in ENTRIES.items()
        }

        def snapshot(key, time, entries):
            path = self.root.parent.parent / ("replay-review-" + key)
            path.mkdir()
            (path / "coverage.json").write_text(
                json.dumps({"updated_at": time, "bots": entries})
            )

        snapshot("complete", "2026-12-17T20:41:05+00:00", bots)
        snapshot(
            "earlier",
            "2026-12-17T21:00:00+01:00",
            {k: v | {"elo": 1450} for k, v in bots.items()},
        )
        snapshot("partial", "2026-12-17T21:12:12Z", {"Mothman-X": bots["Mothman-X"]})
        for i, change in enumerate(
            [
                {"active": False},
                {"elo": True},
                {"uploaded_at": "broken"},
                {"uploaded_at": "2026-12-18T02:00:00Z"},
                {"version": "vc"},
            ]
        ):
            snapshot(
                str(i),
                "2026-12-17T22:00:00Z",
                bots | {"Mothman-X": bots["Mothman-X"] | change},
            )
        report = standings(self.root)
        self.assertEqual(len(report["bots"]), 12)
        self.assertEqual(report["source"], "replay-review-complete")
        page = ladder(self.root)
        self.assertIn("1,420", page)
        self.assertIn("2026-12-17 20:41", page)
        self.assertIn("2026-12-17 17:21:27", page)
        self.assertNotIn("actions/runs", page)

    def test_latest_standings_exclude_inactive_bots(self):
        folder = self.root / "ratings"
        folder.mkdir()
        report = {
            "run_id": 1,
            "at": "2026-12-14T05:59:04Z",
            "bots": [
                {"active": True, "name": "Mothman-Z", "elo": 1480},
                {"active": False, "name": "Mothman-R", "elo": 1600},
            ],
        }
        (folder / "report.json").write_text(json.dumps(report))
        page = ladder(self.root)
        self.assertIn("220 points to go", page)
        self.assertNotIn("Mothman-R", page)

    def test_expanded_standings_keep_unranked_entries_and_inherited_ratings(self):
        folder = self.root / "ratings"
        folder.mkdir()
        at = "2026-12-23T18:30:00Z"
        bots = {
            name: {"active": True, "name": name, "elo": 1450, "engine": engine}
            for name, engine in ENGINES.items()
        }
        bots["Mothman-Z"]["elo"] = 1700
        bots["Mothman-ZR"]["elo"] = None
        bots["Mothman-XR"]["elo"] = 0
        report = {"at": at, "competition_id": 38, "bots": list(bots.values())}
        (folder / "expanded.json").write_text(json.dumps(report))
        (folder / "later-legacy.json").write_text(
            json.dumps(
                {
                    "at": "2026-12-24T00:00:00Z",
                    "run_id": 2,
                    "bots": [
                        {"active": True, "name": name, "elo": 1750} for name in ENTRIES
                    ],
                }
            )
        )
        (self.root / "performance.html").touch()
        (self.root / "performance.json").write_text(
            json.dumps(
                {
                    "games": [{"bot": "Mothman-Z"}],
                    "recent": {
                        "at": at,
                        "since": at,
                        "games": [{"result": "win", "delta": 5, "after_upload": False}],
                    },
                }
            )
        )

        latest = standings(self.root)
        self.assertEqual(latest["at"], at)
        self.assertEqual(len(latest["bots"]), 16)
        self.assertCountEqual(
            [b["name"] for b in latest["bots"] if b["elo"] is None],
            ["Mothman-ZR", "Mothman-XR"],
        )
        page = ladder(self.root)
        self.assertIn("1 of 16 entries at 1,700 or higher", page)
        for heading in ("Standard", "Greedy Macro", "Cheese", "Timing"):
            self.assertIn(f"<th>{heading}</th>", page)
        self.assertIn("inherited their existing AI Arena account Elo", page)
        self.assertIn("Mothman-ZR</td><td>Unranked</td>", page)
        self.assertIn("Mothman-XR</td><td>Unranked</td>", page)
        self.assertIn('href="performance.html#Mothman-Z">1,700</a>', page)
        self.assertNotIn("performance.html#Mothman-PR", page)
        self.assertNotIn("games against other teams", page)
        self.assertNotIn("actions/runs", page)
        self.assertNotIn("1,750", page)

        # Historical 8-Rust / 8-Racket snapshots remain valid and preserve legacy headings.
        legacy_racket_bots = {
            name: row | {"engine": "racket" if name[-1] in ("2", "C") else "rust"}
            for name, row in bots.items()
        }
        (folder / "expanded.json").write_text(
            json.dumps(
                {"at": at, "competition_id": 38, "bots": list(legacy_racket_bots.values())}
            )
        )
        legacy_page = ladder(self.root)
        for heading in ("Rust v1", "Racket v2", "Racket cheese", "Rust cheese"):
            self.assertIn(f"<th>{heading}</th>", legacy_page)

    def test_incomplete_or_mislabeled_expanded_standings_do_not_replace_legacy(self):
        folder = self.root / "ratings"
        folder.mkdir()
        legacy = {"at": "2026-12-23T18:30:00Z", "run_id": 1, "bots": []}
        legacy["bots"] = [
            {"name": name, "active": True, "elo": 1650} for name in ENTRIES
        ]
        (folder / "legacy.json").write_text(json.dumps(legacy))
        expanded = [
            {"name": name, "active": True, "elo": 1700, "engine": engine}
            for name, engine in ENGINES.items()
        ]
        invalid_rows = (
            expanded[:-1],
            [*expanded[:-1], expanded[0]],
            [*expanded[:-1], expanded[-1] | {"engine": "racket"}],
            [*expanded[:-1], expanded[-1] | {"active": False}],
            [*expanded[:-1], expanded[-1] | {"elo": True}],
            [{k: v for k, v in b.items() if k != "engine"} for b in expanded],
        )
        for bots in invalid_rows:
            with self.subTest(bots=bots[-1]):
                report = legacy | {"at": "2026-12-24T00:00:00Z", "bots": bots}
                (folder / "expanded.json").write_text(json.dumps(report))
                self.assertEqual(standings(self.root)["run_id"], 1)
        page = ladder(self.root)
        self.assertIn("0 of 12 entries at 1,700 or higher", page)
        self.assertNotIn("<th>Timing</th>", page)

    def test_ladder_uses_date(self):
        location = self.root.parent.parent / "prod_aiarena/run_2/aiarena-replays"
        location.mkdir(parents=True)
        for i, date, score in [(1, "2026-01-04", 1524), (2, "2026-01-01", 1610)]:
            (location / f"{i}_meta.json").write_text(
                json.dumps(
                    {
                        "created": date,
                        "our_bot_name": "Mothman-P",
                        "resultant_elo": score,
                    }
                )
            )
        self.assertIn("1,524", ladder(self.root))

    def test_featured_replay_survives_playlist_rotation(self):
        folder = self.root / "highlights"
        folder.mkdir()
        row = {"key": "early-pull", "title": "A & B", "caption": "<tag>", "report": "situations-2.html"}
        (folder / "studies.json").write_text(json.dumps({"items": [
            row, dict(row, key="../early-pull"), dict(row, report="https://example.com")
        ]}))
        (self.root / row["report"]).touch()
        (folder / "early-pull.mp4").touch()
        self.assertNotIn("<video", gallery(self.root))
        (folder / "early-pull.jpg").touch()
        (folder / "playlist.json").write_text('{"items":[]}')
        html = gallery(self.root)
        self.assertNotIn("<video", html)
        (folder / "early-pull.game.mp4").write_bytes(b"native")
        self.assertEqual(gallery(self.root).count("<video"), 1)
        self.assertIn("A &amp; B", html)
        self.assertIn("&lt;tag&gt;", html)
        self.assertIn('href="situations-2.html#early-pull"', html)

    def test_clip_only_compares_same_place_and_time(self):
        job = {
            "key": "game",
            "start_loop": 800,
            "stop": 1200,
            "focus_hint": [30, 20],
            "title": "A & B",
            "result": "Win",
            "revision": "abc",
            "caption": "Here",
        }
        place = self.root / "play"
        place.mkdir()
        a = {
            "t": 780,
            "x": 30,
            "y": 20,
            "area": "Home main",
            "threat": "Stalker",
            "metric": "Workers lost",
            "value": 4,
            "median": 1,
            "peers": [1, 2, 3],
            "gap": 3,
        }
        scenes = [dict(a, t=50, value=8), dict(a, x=51, value=9), a]
        (place / "game.review.js").write_text(
            'storeReview("game",' + json.dumps([[], {"1": scenes}]) + ")"
        )
        self.assertIn("Workers lost 4", comparison(self.root, job)[0])
        out = self.root / "highlights"
        out.mkdir()
        (out / "playlist.json").write_text(json.dumps({"items": [job]}))
        (out / "game.mp4").touch()
        self.assertNotIn("<video", gallery(self.root))
        (out / "game.game.mp4").touch()
        self.assertNotIn("<video", gallery(self.root))
        (out / "game.game.mp4").write_bytes(b"native")
        (out / "game.game.jpg").write_bytes(b"frame")
        self.assertIn("SC2 footage", gallery(self.root))
        self.assertIn('poster="highlights/game.game.jpg"', gallery(self.root))
        self.assertIn('src="highlights/game.game.mp4"', gallery(self.root))
        self.assertIn("A &amp; B", gallery(self.root))


class NativeCameraTests(unittest.TestCase):
    def test_camera_tracks_cluster_even_if_another_base_is_under_attack(self):
        from run_clips import camera_track

        events = [
            (80, 1, "SCV", 27, 125),
            (100, 1, "SCV", 28, 124),
            (100, 2, "Tank", 45, 160),
            (510, 1, "SCV", 42, 123),
            (530, 1, "SCV", 40, 125),
        ]
        aim = camera_track(events)
        self.assertEqual(aim(100), (27.5, 124.5))
        self.assertEqual(aim(500), (41, 124))
        with self.assertRaises(ValueError):
            camera_track([])
