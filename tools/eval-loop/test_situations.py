import io
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

from host_replays import RECENT, download
from play_library import import_packs
from play_review import encode, exclusion, played_year, separate_warp_ins, warp_arrivals
from replay_archive import VERSION, connect, inventory, load, migrate_warp_ins, scan
from report import shade_table, warp_reviews, warp_table
from situations import (
    describe,
    encounters,
    grade,
    hall_sites,
    index_pro,
    shade_peers,
    shade_raids,
    shade_signature,
)


class SituationTests(unittest.TestCase):
    def test_review_pages_explain_issues_and_label_data_downloads(self):
        from play_library import publish_browser
        from report import render

        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            publish_browser(folder, [["bad</script>.SC2Replay", "missing tracker"]])
            browser = (folder / "index.html").read_text()
            self.assertIn("missing tracker", browser)
            self.assertNotIn("bad</script>", browser)
            self.assertNotIn('href="coverage.json"', browser)
            self.assertNotIn('href="practice.json"', browser)
            self.assertIn('href="#practice">suggested drills', browser)
            render(dict(runs=[], valid=0, expected=0, gained=0, lost=0,
                        missing_or_invalid=[], faults=[], reviews=[], drills=[],
                        library=[]), folder)
            report = (folder / "index.html").read_text()
            self.assertIn('<a download href="report.json">Download', report)

    def parse_events(self, events):
        from types import SimpleNamespace

        from play_review import parse
        archive = SimpleNamespace(header={"user_data_header": {"content": b""}},
                                  read_file=lambda _: b"")
        protocol = SimpleNamespace(
            decode_replay_header=lambda _: {"m_version": {"m_baseBuild": 75689}, "m_elapsedGameLoops": 13},
            decode_replay_details=lambda _: {"m_title": b"Map", "m_playerList": [
                {"m_observe": 0, "m_name": name, "m_result": 0} for name in ("A", "B")]},
            decode_replay_tracker_events=lambda _: iter(events),
        )
        tools = SimpleNamespace(StdlibMPQArchive=lambda _: archive, StdlibS2Protocol=protocol,
                                decode_versioned=lambda *_: ({}, 0))
        with patch("play_review._replay_tools", return_value=tools):
            return parse("test")

    def test_lift_closes_only_that_site_until_grounded_evidence(self):
        def event(kind, tick, idx, recycle=1, **fields):
            return dict(_event=kind, _gameloop=tick, m_unitTagIndex=idx,
                        m_unitTagRecycle=recycle, **fields)

        def born(tick, idx, x, recycle=1):
            return event("SUnitBornEvent", tick, idx, recycle, m_controlPlayerId=1,
                         m_unitTypeName=b"CommandCenter", m_x=x, m_y=10)

        def position(tick, x):
            return {"_event": "SUnitPositionsEvent", "_gameloop": tick,
                    "m_firstUnitIndex": 2, "m_items": [0, x, 10]}

        game = self.parse_events([
            born(0, 1, 10), born(1, 2, 40),
            event("SUnitTypeChangeEvent", 2, 2, m_unitTypeName=b"CommandCenterFlying"),
            position(3, 55),
            event("SUnitTypeChangeEvent", 4, 2, m_unitTypeName=b"CommandCenter"),
            position(5, 80),
            event("SUnitTypeChangeEvent", 6, 2, m_unitTypeName=b"OrbitalCommand"),
            position(7, 80),
            event("SUnitTypeChangeEvent", 8, 2, m_unitTypeName=b"OrbitalCommandFlying"),
            event("SUnitTypeChangeEvent", 9, 2, m_unitTypeName=b"OrbitalCommand"),
            event("SUnitDiedEvent", 10, 2, m_x=120, m_y=10, m_killerPlayerId=2),
            born(11, 2, 150, recycle=2),
        ])
        sites = list(hall_sites(game))
        self.assertEqual([(first, stop, b[3], b[6]) for first, stop, b in sites], [
            (0, float("inf"), 10, None), (1, 2, 40, None), (5, 8, 80, None),
            (10, float("inf"), 120, 10), (11, float("inf"), 150, None),
        ])
        self.assertEqual(game["buildings"][1][3:7], [40, 10, 1, 10])
        game["shades"] = [[tick, 2, x, 10, None, None, None]
                          for tick, x in ((2, 40), (3, 55), (4, 80), (5, 80), (9, 120))]
        self.assertEqual([r["start"] for r in shade_raids(game, 2)], [5])

    def test_delayed_kills_use_the_full_attacker_tag_after_reuse(self):
        def event(kind, t, idx, recycle=1, **fields):
            return dict(_event=kind, _gameloop=t, m_unitTagIndex=idx,
                        m_unitTagRecycle=recycle, m_x=12, m_y=30, **fields)

        game = self.parse_events([
            event("SUnitBornEvent", 1, 9, m_unitTypeName=b"Baneling", m_controlPlayerId=2),
            *(event("SUnitBornEvent", 2, i, m_unitTypeName=b"Drone", m_controlPlayerId=1)
              for i in (1, 2, 3)),
            event("SUnitDiedEvent", 3, 9, m_killerPlayerId=2),
            event("SUnitPositionsEvent", 4, 0, m_firstUnitIndex=0, m_items=[9, 23, 20]),
            event("SUnitBornEvent", 5, 9, 2, m_unitTypeName=b"Roach", m_controlPlayerId=2),
            *(event("SUnitDiedEvent", 6, i, m_killerPlayerId=2,
                    m_killerUnitTagIndex=9, m_killerUnitTagRecycle=i) for i in (1, 2, 3)),
        ])
        self.assertEqual(game["positions"], [])
        self.assertEqual([kill[5] for kill in game["kills"]], ["Baneling", "Roach", ""])

    def test_scout_hallucinations_preserve_endpoints_but_never_score_as_army(self):
        from clips import _deaths

        def event(kind, t, idx=5, recycle=1, **fields):
            return dict(_event=kind, _gameloop=t, m_unitTagIndex=idx,
                        m_unitTagRecycle=recycle, m_x=t, m_y=30, **fields)

        oracle = dict(m_unitTypeName=b"Oracle", m_controlPlayerId=1)
        enemy = dict(m_killerPlayerId=2, m_killerUnitTagIndex=9, m_killerUnitTagRecycle=1)
        events = [
            event("SUnitBornEvent", 1, 9, m_unitTypeName=b"Queen", m_controlPlayerId=2),
            event("SUnitBornEvent", 2, **oracle, m_creatorAbilityName=b"HallucinationOracle"),
            event("SUnitBornEvent", 3, 8, **oracle, m_creatorAbilityName="HallucinationOracle"),
            event("SUnitPositionsEvent", 4, m_firstUnitIndex=0, m_items=[5, 20, 21]),
            event("SUnitDiedEvent", 5, recycle=2, **enemy),  # stale tag
            event("SUnitDiedEvent", 6, **enemy),
            event("SUnitDiedEvent", 7, 8, m_killerPlayerId=1),
            event("SUnitBornEvent", 8, recycle=2, **oracle),
            event("SUnitPositionsEvent", 9, m_firstUnitIndex=0, m_items=[5, 24, 26]),
            event("SUnitDiedEvent", 10, recycle=2, **enemy),
            event("SUnitBornEvent", 11, 7, **oracle, m_creatorAbilityName=b"StargateTrain"),
            event("SUnitBornEvent", 12, 6, **oracle, m_creatorAbilityName=b"HallucinationOracle"),
        ]
        game = self.parse_events(events)
        self.assertEqual([r[0] for r in game["born"]], [1, 8, 11])
        self.assertEqual(game["positions"], [[9, 1, "Oracle", 24, 26, 5]])
        self.assertEqual(game["kills"], [[10, 1, "Oracle", 10, 30, "Queen", False]])
        self.assertEqual([r[6:] for r in game["hallucinations"]], [
            [6, 6, 30, True, [[4, 20, 21]]], [7, 7, 30, False, []],
            [None, None, None, None, []]])
        self.assertEqual([d.loop for d in _deaths(events, 13)], [10])

    def test_siege_fire_checks_owner_mode_and_recycled_tags(self):
        def unit(idx, side=1, name=b"Marine"):
            return dict(_event="SUnitBornEvent", _gameloop=1, m_unitTagIndex=idx,
                        m_unitTagRecycle=1, m_unitTypeName=name, m_controlPlayerId=side)

        def death(idx, owner=1, recycle=1):
            return dict(_event="SUnitDiedEvent", _gameloop=10, m_unitTagIndex=idx,
                        m_unitTagRecycle=1, m_killerUnitTagIndex=9, m_killerPlayerId=owner,
                        m_killerUnitTagRecycle=recycle, m_x=138, m_y=42)

        events = [
            unit(9, name=b"SiegeTank"), unit(1), unit(2, 2, b"Zergling"),
            unit(3), unit(4), unit(5), death(5),
            dict(_event="SUnitTypeChangeEvent", _gameloop=10, m_unitTagIndex=9,
                 m_unitTagRecycle=1, m_unitTypeName=b"SiegeTankSieged"),
            death(1), death(2), death(3, recycle=2), death(4, owner=2), death(9),
        ]
        game = self.parse_events(events)
        self.assertEqual(game["siege_fire"], [
            [10, 1, "Marine", 138, 42, 1, "9.1"], [10, 2, "Zergling", 138, 42, 1, "9.1"]])
        self.assertEqual([r[2] for r in game["kills"]], ["Zergling", "Marine"])

    def setUp(self):
        self.game = {
            "build": 75689,
            "end": 9000,
            "buildings": [
                [0, 1, "Nexus", 20, 20, 0, None, 1],
                [900, 1, "Nexus", 50, 20, 1700, None, 2],
            ],
            "positions": [
                [2400, 2, "Zergling", 20, 21, 3],
                [2401, 2, "Zergling", 50, 20, 4],
            ],
            "kills": [
                [2500, 1, "Probe", 20, 20, "Zergling", False],
                [2510, 2, "Zergling", 50, 20, "Zealot", False],
            ],
        }
        self.scenes = describe(self.game, encounters(self.game), 1)

    def test_warp_ins_are_not_buildings_and_cache_repair_is_repeatable(self):
        self.game["buildings"].extend(
            [
                [100, 1, "Adept", 20, 22, 180, 900, 10],
                [102, 1, "Zealot", 21, 21, None, 110, 11],
            ]
        )
        self.game["born"] = [[300, 1, "Probe", 19, 22, 44]]
        self.game["kills"].append([900, 1, "Adept", 34, 21, "Zergling", True])
        with tempfile.TemporaryDirectory() as folder:
            out = Path(folder)
            db = connect(out)
            db.execute("insert into games values('key', 'ready', '', 1)")
            (out / "key.js").write_text(f'storeGame("key",{encode(self.game)})')
            migrate_warp_ins(db, out)
            migrated = load(out, "key")
            db.close()
        self.assertTrue(separate_warp_ins(self.game))
        self.assertFalse(separate_warp_ins(self.game))
        self.assertEqual(migrated, self.game)
        self.assertEqual([b[2] for b in migrated["buildings"]], ["Nexus", "Nexus"])
        self.assertEqual([b[0] for b in migrated["born"]], [180, 300])
        self.assertFalse(migrated["kills"][-1][-1])

    def test_warp_windows_are_local_to_the_warp_and_live_nexus(self):
        self.game["born"] = []
        self.game["buildings"].extend([
            [1000, 1, "Stalker", 21, 20, 1256, 1800, 5],
            [1000, 1, "Adept", 51, 20, 1081, None, 6],
            [1000, 1, "Zealot", 21, 21, None, 1100, 7],
            [1000, 2, "Sentry", 21, 22, 1081, None, 8],
            [1000, 1, "Archon", 20, 22, 1200, None, 9],
            [1800, 1, "Stalker", 51, 20, 1886, None, 10],
            [1900, 1, "Stalker", 51, 20, 1981, None, 11],
        ])
        self.game["buildings"][1][6] = 1900
        self.game["kills"].extend([
            [1000, 1, "Probe", 20, 20, "Oracle", False],
            [1001, 1, "Probe", 51, 20, "Oracle", False],
            [1081, 1, "Probe", 51, 20, "Oracle", False],
            [1256, 1, "Probe", 20, 20, "Oracle", False],
            [1050, 2, "Probe", 20, 20, "Oracle", False],
        ])
        separate_warp_ins(self.game)
        rows = list(warp_arrivals(self.game, 1))
        self.assertEqual([r["duration"] for r in rows],
                         ["slow", "fast", "unfinished", "other", "fast"])
        self.assertEqual([r["near_nexus"] for r in rows], [True, False, True, True, False])
        self.assertEqual([r["nearby_worker_losses"] for r in rows],
                         [[1000], [1001], [], [], []])

    def test_prism_switch_counts_each_interrupted_unit_and_excludes_combat(self):
        self.game["born"] = [
            [1004, 1, "WarpPrism", None, None, 33],
            [2004, 2, "WarpPrism", None, None, 34],
            [3004, 1, "WarpPrism", 12, 15, 35],
        ]
        self.game["kills"].append([1005, 1, "Zealot", 82, 40, "Marine", False])
        self.game["warp_ins"] = [
            [1000, 1, "Zealot", 80, 40, None, 1005, 10],
            [1000, 1, "Zealot", 81, 40, None, 1005, 11],
            [1000, 1, "Zealot", 82, 40, None, 1005, 12],
            [1000, 1, "Zealot", 83, 40, None, 1006, 13],
            [900, 1, "Zealot", 84, 40, 981, 1005, 14],
            [2000, 1, "Zealot", 85, 40, None, 2005, 15],
            [3000, 1, "Zealot", 86, 40, None, 3005, 16],
            [3100, 1, "Zealot", 87, 40, None, None, 17],
        ]
        rows = list(warp_arrivals(self.game, 1))
        self.assertEqual([r["prism_switch_loop"] for r in rows], [1004, 1004] + [None] * 6)
        review = dict(fixture=["us", "them", "map", 1], arm="Candidate", result="Win", arrivals=rows)
        self.assertIn("2 (first at 0:44)", warp_table([review]))
        del rows[0]["prism_switch_loop"]
        self.assertIn("Not scored", warp_table([review]))

    def test_expansion_warps_require_the_original_main_and_a_full_window(self):
        self.game["buildings"][0][6] = 5000
        self.game["buildings"].append([2500, 1, "Nexus", 20, 55, 3000, None, 3])
        self.game["warp_ins"] = [
            [t, 1, "Stalker", x, 20, finish, None, i]
            for i, (t, x, finish) in enumerate([
                (1600, 50, 1681), (1700, 50, 1781), (1700, 21, 1781),
                (2000, 64, 2256), (2100, 65, 2181), (2500, 50, None),
                (3000, 50, 3081), (5000, 50, 5081),
            ])
        ]
        def attempts():
            return [a for a in warp_arrivals(self.game, 1) if a["two_base_expansion"]]

        self.assertEqual([a["start"] for a in attempts()], [1700, 2000, 2500])
        review = dict(fixture=["us", "them", "map", 1], arm="Candidate",
                      result="Win", arrivals=attempts())
        self.assertIn("1 / 3", warp_table([review]))
        del review["arrivals"][0]["two_base_expansion"]
        self.assertIn("Not scored", warp_table([review]))
        self.game["end"] = 2755
        self.assertEqual([a["start"] for a in attempts()], [1700, 2000])

    def test_warp_review_keeps_wins_and_reports_missing_replays(self):
        pair = dict(fixture=["Mothman-X", "other", "arena", 4], race="Protoss", delta=1)
        match = dict(bot1="Mothman-X", bot2="other", map="arena", random_seed=4)
        docs = [dict(matches=[dict(match, outcome="Loss")]),
                dict(matches=[dict(match, outcome="Win", replay_path=__file__)])]
        with patch("report.parse", return_value=self.game):
            rows = list(warp_reviews([pair, dict(pair, race="Zerg")], docs))
        self.assertEqual(len(rows), 2)
        self.assertIn("error", rows[0])
        self.assertEqual(rows[1]["arrivals"], [])
        self.assertIn("Unavailable", warp_table(rows))
        self.assertIn("No standard arrivals", warp_table(rows))

    def test_shades_separate_concurrent_bases_and_overlapping_casts(self):
        self.game["shades"] = [
            [2400, 2, 30, 22, 2560, 33, 31],
            [2400, 2, 29, 22, 2480, 25, 21],
            [2400, 2, 45, 24, 2560, 51, 19],
            [2520, 2, 31, 22, None, None, None],
            [2400, 1, 22, 20, 2560, 21, 22],
        ]
        self.game["kills"].extend([
            [2430, 1, "Probe", 52, 20, "Adept", False],
            [2431, 1, "Probe", 20, 20, "Oracle", False],
            [2432, 1, "Probe", 21, 20, "Adept", False],
            [2433, 1, "Probe", 21, 67, "Adept", False],
            [2519, 2, "Adept", 24, 20, "Stalker", False],
            [2520, 1, "Probe", 21, 20, "Adept", False],
            [2624, 1, "Probe", 50, 20, "Adept", False],
        ])
        self.game["end"] = 2700
        start, expansion, follow = shade_raids(self.game, 2)
        self.assertEqual(start["shades"], 2)
        self.assertEqual(start["started_near"], 2)
        self.assertEqual(start["ended_near"], 1)
        self.assertEqual(start["adept_losses"], 1)
        self.assertEqual([r["worker_kills"] for r in (start, expansion, follow)], [1, 1, 1])
        self.assertEqual([r["window"] for r in (start, expansion, follow)], [120, 224, 180])
        self.assertEqual(follow["unresolved"], 1)
        self.assertEqual(shade_raids(self.game, 1), [])
        self.assertIn("unresolved", shade_table([dict(
            fixture=["Mothman-P", "other", "arena", 4], arm="Candidate",
            result="Win", shade_raids=[follow])]))

    def test_shades_ignore_unfinished_destroyed_and_distant_bases(self):
        self.game["buildings"][0][6] = 100
        self.game["shades"] = [
            [100, 2, 20, 20, 240, 22, 20],
            [1600, 2, 50, 20, 1760, 52, 20],
            [2000, 2, 80, 20, 2160, 52, 20],
        ]
        self.assertEqual(shade_raids(self.game, 2), [])

    def test_shade_examples_require_matching_local_conditions_and_distinct_games(self):
        self.game["shades"] = [[30, 2, 35, 20, 190, 25, 20]]
        self.game["buildings"].append([0, 1, "PhotonCannon", 22, 20, 10, 90, 42])
        raid, = shade_raids(self.game, 2)
        self.assertEqual((raid["started_near"], raid["static"]), (0, 1))
        key = shade_signature("PvP", raid)
        def example(name, build=75689, **changes):
            return dict(key=name, build=build, year=2025, side=2), dict(raid, **changes)

        index = {key: [example("old", 1), example("self"), example("same", start=80),
                       example("partial", window=100), example("same")]}
        def find(row):
            return shade_peers(index, "PvP", 75689, row, "self")
        self.assertEqual([(x["key"], x["start"]) for x in find(raid)],
                         [("same", 30), ("old", 30)])
        for field, value in [("started_near", 1), ("main", False), ("static", 0),
                             ("shades", 2), ("window", 100)]:
            self.assertEqual(find(dict(raid, **{field: value})), [])
        index[key].extend([example("second"), example("third")])
        self.assertEqual({x["key"] for x in find(raid)}, {"same", "second", "third"})

    def test_reference_rules(self):
        self.assertEqual(played_year(133801632000000000), 2025)
        self.assertIsNone(played_year(None))
        game = dict(
            self.game,
            year=2025,
            patch="5.0.14",
            born=[
                [0, s, n] for s, n in [(1, "Drone"), (2, "Probe")] for _ in range(12)
            ],
        )
        self.assertFalse(exclusion(game))
        self.assertFalse(exclusion(dict(game, year=2024)))
        for change in [
            {"year": 2023},
            {"year": None},
            {"patch": None},
            {"patch": "5.0.16"},
            {"born": game["born"][4:]},
        ]:
            self.assertTrue(exclusion(dict(game, **change)))

    def test_parallel(self):
        self.assertEqual(
            [(a["area"], a["w"], a["took"]) for a in self.scenes],
            [("Home main", 1, 0), ("Home expansion", 0, 1)],
        )
        self.assertEqual(len(describe(self.game, encounters(self.game), 2)), 2)

    def test_attacker_death_does_not_consume_the_next_raid(self):
        self.game["kills"].append([2390, 2, "Reaper", 22, 21, "Stalker", False])
        scenes = describe(self.game, encounters(self.game), 1)
        lost, active = scenes[:2]
        self.assertEqual(
            (lost["kind"], lost["took"], lost["w"]), ("Attacker lost", 1, 0)
        )
        self.assertEqual((active["t"], active["w"]), (2400, 1))
        index = index_pro(
            [({"match": "PvT", "side": 1, "key": str(i)}, [lost]) for i in range(4)]
        )
        self.assertFalse(index)
        grade(index, "PvT", lost)
        self.assertNotIn("gap", lost)

    def test_matched(self):
        a, b = self.scenes
        records = [
            ({"key": str(k), "side": 1, "match": "PvZ"}, [b, b]) for k in range(3)
        ]
        ix = index_pro(records)
        grade(ix, "PvZ", a)
        self.assertEqual(a["gap"], 1)
        self.assertEqual(len(a["peers"]), 3)
        for change in [
            {"complete": False},
            {"threat": "Reaper"},
            {"area": "Away main"},
            {"t": 8500},
        ]:
            row = dict(describe(self.game, encounters(self.game), 1)[0], **change)
            grade(ix, "PvZ", row)
            self.assertNotIn("gap", row)
        grade(ix, "PvZ", b, "0")
        self.assertEqual(len(b["peers"]), 2)
        self.assertNotIn("median", b)

    def test_inventory_changes(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            db = connect(p)
            for name in ["a.SC2Replay", "b.sc2replay"]:
                (p / name).write_bytes(b"one")
            self.assertEqual(len(inventory(db, [p])), 1)
            (p / "a.SC2Replay").write_bytes(b"another")
            self.assertEqual(len(inventory(db, [p])), 2)
            db.close()

    def test_restored_replay_is_retried_without_reparsing_invalid_games(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            db = connect(root)
            missing = root / "missing.SC2Replay"
            invalid = root / "invalid.SC2Replay"
            missing.write_bytes(b"restored")
            invalid.write_bytes(b"invalid")
            keys = {path: key for key, path in inventory(db, [root]).items()}
            db.executemany(
                "insert into games values(?, 'error', ?, ?)",
                [
                    (keys[missing], "FileNotFoundError moved", VERSION),
                    (keys[invalid], "ValueError Expected two players", VERSION),
                ],
            )
            db.commit()
            db.close()
            restored = missing.rename(root / "restored.SC2Replay")
            with patch("replay_archive.ProcessPoolExecutor") as pool:
                worker = pool.return_value.__enter__.return_value
                worker.map.return_value = [(keys[missing], "ready", "")]
                scan(root, [root])
                self.assertEqual(worker.map.call_args.args[1], [(restored, keys[missing], root)])
                (root / (keys[missing] + ".js")).write_text("storeGame()")
                scan(root, [root])
                worker.map.assert_called_once()

    def test_recent_download_rejects_html_and_preserves_existing_zip(self):
        with tempfile.TemporaryDirectory() as d:
            folder = Path(d)
            name = next(iter(RECENT))
            dest = folder / name
            with (
                patch(
                    "host_replays.urllib.request.urlopen",
                    return_value=io.BytesIO(b"<html>Sign in</html>"),
                ),
                self.assertRaises(zipfile.BadZipFile),
            ):
                download(folder, name, None)
            self.assertFalse(dest.exists())
            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w") as z:
                z.writestr("replays/game.SC2Replay", b"data")
            raw = buf.getvalue()
            with patch(
                "host_replays.urllib.request.urlopen", return_value=io.BytesIO(raw)
            ) as fetch:
                download(folder, name, None)
                download(folder, name, None)
                fetch.assert_called_once()
                self.assertEqual(dest.read_bytes(), raw)

    def test_pack(self):
        with tempfile.TemporaryDirectory() as d:
            folder = Path(d)
            with zipfile.ZipFile(folder / "tournament.zip", "w") as archive:
                archive.writestr("../../outside.SC2Replay", b"example")
                archive.writestr("copy.sc2replay", b"example")
                archive.writestr("ignore.sh", b"ignore")
            with patch(
                "play_library.parse",
                return_value={"speed": 4, "bases": {"1": [], "2": []}, "build": 75689},
            ):
                import_packs(folder)
            entries = list(folder.rglob("*.SC2Replay"))
            self.assertEqual(len(entries), 1)
            self.assertEqual(entries[0].parent, folder / "tournament")
            self.assertFalse(list(folder.rglob("*.sh")))
