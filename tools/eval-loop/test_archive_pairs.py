import json
import sqlite3
import tempfile
import unittest
from collections import Counter, defaultdict
from contextlib import closing
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from archive_pairs import compare, direct_coverage, matcher, recover, scan
from archive_review import review
from archive_scenarios import command_evidence, inputs
from archive_vision import capture_job, perspectives, source_copy, study_queue
from interactions import windows
from observe_workers import BUILD
from pair_audit import add_reference
from pair_events import extract
from play_review import NonDuel
from replay_archive import digest
from test_pair_audit import actor


def example():
    game = {
        "names": ["A", "B"],
        "patch": "5",
        "build": BUILD,
        "map": "Map",
        "end": 600,
        "bases": {"1": ["T"], "2": ["P"]},
        "buildings": [],
        "positions": [],
        "result": [1, 2],
    }
    data = {"units": {}, "positions": [], "events": [], "orders": True, "build": BUILD}
    for site in range(5):
        tags = []
        for side, name in enumerate(("Marine", "Stalker"), 1):
            slot = site * 2 + side
            tag = (slot << 18) | 1
            tags.append(tag)
            x = site * 40 + side
            game["positions"].append([240, side, name, x, 20, slot])
            data["units"][tag] = [side, 0, name, x, 20, None, []]
            data["positions"].append([240, tag, x, 20])
        data["events"].append([300, "target", 1, *tags, x, 20, None])
        data["events"].append([330, "kill", 1, *tags, x, 20, None])
    return game, data


class ArchiveTests(unittest.TestCase):
    def test_staging_falls_back_after_a_trial_is_removed_or_replaced(self):
        with tempfile.TemporaryDirectory() as tmp:
            saved, changed, gone = (Path(tmp) / n for n in ("saved", "changed", "gone"))
            saved.write_bytes(b"one")
            changed.write_bytes(b"two")
            key = digest(saved)
            self.assertEqual(source_copy(key, [saved, changed, gone]), saved)
            with self.assertRaises(FileNotFoundError):
                source_copy(key, [changed, gone])

    def test_legacy_orders_require_matching_header_and_explicit_empty_result(self):
        header = {"m_version": {"m_baseBuild": 1}, "m_elapsedGameLoops": 69}
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            (work / "scenarios").mkdir()
            package = SimpleNamespace(__file__=str(work / "__init__.py"))
            with (
                patch.dict("sys.modules", s2protocol=package),
                patch("archive_scenarios.legacy_orders") as decode,
            ):
                decode.return_value = (1, 70, [], Counter(leaves=2))
                with self.assertRaisesRegex(ValueError, "header mismatch"):
                    inputs(work, "key", None, None, header)
                decode.return_value = (1, 69, [], Counter(camera_updates=2))
                with self.assertRaisesRegex(ValueError, "no recorded commands"):
                    inputs(work, "key", None, None, header)
                decode.return_value = (1, 69, [], Counter(leaves=2))
                counts = inputs(work, "key", None, None, header)
                self.assertEqual(counts["no_orders"], 1)

    def test_scenario_keeps_scripted_controllers_out_of_duels(self):
        def birth(slot, owner):
            return {
                "_event": "SUnitBornEvent",
                "_gameloop": 0,
                "m_unitTagIndex": slot,
                "m_unitTagRecycle": 1,
                "m_controlPlayerId": owner,
                "m_unitTypeName": b"Marine",
                "m_x": slot,
                "m_y": 10,
            }

        tracker = [birth(1, 3), birth(2, 7), birth(3, 0), birth(4, 3)]
        for tick, x in ((240, 6), (480, 4)):
            tracker.append(
                {
                    "_event": "SUnitPositionsEvent",
                    "_gameloop": tick,
                    "m_firstUnitIndex": 0,
                    "m_items": [1, 1, 10, 1, x, 10, 1, 2, 10, 1, 50, 10],
                }
            )
        for slot in (2, 4):
            tracker.append(
                {
                    "_event": "SUnitDiedEvent",
                    "_gameloop": 500,
                    "m_unitTagIndex": slot,
                    "m_unitTagRecycle": 1,
                    "m_killerPlayerId": 3,
                    "m_killerUnitTagIndex": 1,
                    "m_killerUnitTagRecycle": 1,
                    "m_x": 4,
                    "m_y": 10,
                }
            )
        self.assertFalse(extract(tracker, [])["units"])
        data = extract(tracker, [], scenario=True)
        self.assertEqual(len(data["units"]), 3)
        first, second, kill = windows(data, 11, scenario=True)
        self.assertIsNone(first["range"])
        self.assertEqual(second["range"], [240, 5, 3])
        self.assertEqual((kill["side"], kill["kind"]), (3, "kill"))
        self.assertEqual(kill["separation"], [[240, 5], [480, 3]])

    def test_partial_orders_distinguish_retargeting_from_new_commands(self):
        base = {"_userid": {"m_userId": 7}, "_gameloop": 10}
        orders, counts = command_evidence(
            [
                dict(
                    base,
                    _event="NNet.Game.SCmdEvent",
                    m_abil={"m_abilLink": 3},
                    m_data={"TargetUnit": {"m_tag": 8}},
                ),
                dict(
                    base,
                    _event="NNet.Game.SCmdUpdateTargetUnitEvent",
                    m_target={"m_tag": 9},
                ),
            ]
        )
        self.assertEqual([row["unit"]["m_tag"] for row in orders], [8, 9])
        self.assertEqual(counts["unit_commands"], 1)
        self.assertEqual(counts["unit_updates"], 1)
        self.assertEqual(orders[1]["ability"], orders[0]["ability"])

    def test_scenario_cache_is_isolated_and_repaired(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            play, work = root / "play", root / "work"
            play.mkdir()
            (play / "players.json").write_text('{"rows":[]}')
            path = root / "solo.SC2Replay"
            path.write_bytes(b"drill")
            dest = work / "scenarios" / (digest(path) + ".json.gz")
            with (
                patch("archive_pairs.cache_game", side_effect=NonDuel(1, "test")),
                patch("archive_scenarios._replay_tools") as tools,
            ):
                protocol = tools.return_value.StdlibS2Protocol
                protocol.decode_replay_header.return_value = {
                    "m_version": {"m_baseBuild": BUILD}
                }
                protocol.decode_replay_tracker_events.return_value = [
                    {
                        "_event": "SUnitBornEvent",
                        "_gameloop": 0,
                        "m_unitTagIndex": 1,
                        "m_unitTagRecycle": 1,
                        "m_controlPlayerId": 1,
                        "m_unitTypeName": b"SCV",
                        "m_x": 1,
                        "m_y": 1,
                    }
                ]
                scan(work, play, [root], 1)
                stamp = dest.stat().st_mtime_ns
                scan(work, play, [root], 1)
                self.assertEqual(stamp, dest.stat().st_mtime_ns)
                dest.unlink()
                scan(work, play, [root], 1)
            self.assertTrue(dest.is_file())
            stats = json.loads((work / "progress.json").read_text())
            self.assertEqual(stats["counts"]["solo"]["games"], 1)
            self.assertNotIn("other", stats["counts"])
            self.assertFalse(list((work / "sites").iterdir()))

    def test_direct_sites_share_a_frame_and_can_mix_reference_years(self):
        def site(y, cohort, loop=1, kind="kill", evidence="direct"):
            return {
                "loop": loop,
                "xy": [0, y],
                "interaction": {"kind": kind},
                "peers": {cohort: {evidence: {"key": "p"}}},
            }

        a = site(0, "recent")
        counts = direct_coverage(
            [
                a,
                a,
                site(32, "2024", kind="target"),
                site(64, "recent", kind="near"),
                site(96, "recent", evidence="movement"),
                site(128, "recent", loop=2),
            ]
        )
        self.assertEqual(counts["direct_games_3"], 1)
        self.assertEqual(counts["direct_games_4"], 0)
        self.assertEqual(counts["either_games_2"], 1)
        self.assertEqual(counts["either_games_3"], 0)
        self.assertEqual(counts["recent_games_2"], 0)
        self.assertEqual(counts["recent_games_1"], 1)
        self.assertEqual(counts["recent_frames_1"], 2)

    def test_central_site_does_not_hide_two_separated_flanks(self):
        points = [[0, 0], [1, -16], [1, 16]]
        sites = [
            {"loop": 1, "xy": p, "interaction": {"kind": "target"}} for p in points
        ]
        self.assertEqual(direct_coverage(sites)["direct_games_2"], 1)

    def test_simultaneous_sites_are_distinct_from_repeat_evidence(self):
        game, data = example()
        sites, stats = recover("test", game, list(windows(data, 11)))
        self.assertEqual(
            (stats["kill"], stats["target"], stats["sites"], stats["ticks_5"]),
            (5, 5, 5, 1),
        )
        self.assertEqual(len(sites), 5)
        groups = defaultdict(list)
        for site in sites:
            add_reference(groups, game, dict(site, key="pro"))
        match = matcher(groups)
        self.assertEqual(sum(map(len, groups.values())), 1)
        compare(game, sites, stats, {"recent": match})
        self.assertEqual(direct_coverage(sites)["recent_games_5"], 1)
        self.assertEqual(stats["recent_target_direct"], 5)
        self.assertEqual(sites[0]["peers"]["recent"]["direct"]["overlap"], 1)
        self.assertFalse(match("PvT", sites[0]))
        missing = Counter()
        compare(dict(game, bases={}), sites, missing, {"recent": match})
        self.assertEqual(missing, {"unknown_matchup": 1})

    def test_scan_deduplicates_and_resumes_with_new_and_invalid_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            play, work = root / "play", root / "work"
            play.mkdir()
            (work / "pairs").mkdir(parents=True)
            (play / "players.json").write_text('{"rows":[]}')
            game, data = example()

            def seed(name):
                p = root / (name + ".SC2Replay")
                p.write_text(name)
                key = digest(p)
                (play / (key + ".js")).write_text(
                    f'storeGame("{key}",{json.dumps(game)})'
                )
                (work / "pairs" / (key + ".json")).write_text(json.dumps(data))
                return work / "sites" / (key + ".json.gz")

            dest = seed("first")
            (root / "clone.sc2replay").write_text("first")
            scan(work, play, [root], 1)
            stamp = dest.stat().st_mtime_ns
            with closing(sqlite3.connect(work / "archive.sqlite")) as db:
                db.execute("update results set counts='{}'")
                db.commit()
            seed("second")
            (root / "bad.SC2Replay").write_text("bad")
            scan(work, play, [root], 1)
            stats = json.loads((work / "progress.json").read_text())
            self.assertEqual(
                (stats["requested"], stats["processed"], stats["failed"]), (3, 3, 1)
            )
            self.assertEqual(stats["counts"]["other"]["sites"], 10)
            self.assertEqual(stats["counts"]["other"]["direct_games_5"], 2)
            self.assertEqual(stamp, dest.stat().st_mtime_ns)
            scan(work, play, [root], 1)
            again = json.loads((work / "progress.json").read_text())
            self.assertEqual(again["counts"], stats["counts"])

    def test_partial_vision_never_credits_an_unobserved_outcome(self):
        job = {"side": 1, "sha": "abc", "name": "A", "end": 300}
        game = {
            "sha": "abc",
            "players": ["A", "B"],
            "build": BUILD,
            "end": 300,
            "bases": {},
            "year": None,
        }
        data = {"build": BUILD, "units": {}, "events": [], "positions": []}
        capture = {
            "game": dict(job, sample_ticks=list(range(0, 300, 16))),
            "build": BUILD,
            "frames": [
                {"tick": 0, "units": [actor(1, 10, target=2), actor(2, 12, True)]}
            ],
        }
        result = review(job, capture, game, data, {})
        self.assertEqual(result["stop"], 16)
        self.assertEqual(result["counts"]["truncated"], 1)
        self.assertEqual(result["attacks"][0]["loss"], "short")
        with self.assertRaisesRegex(ValueError, "mismatch"):
            review(job, capture, dict(game, sha="changed"), data, {})

    def test_retry_only_revisits_failed_observations(self):
        with (
            tempfile.TemporaryDirectory() as root,
            patch("archive_vision.capture") as capture,
        ):
            args = SimpleNamespace(out=Path(root))
            job = {"mid": "abc-1", "end": 40}
            error = args.out / "abc-1.error"
            capture_job(args, job, retry_failed=True)
            capture.assert_not_called()
            capture.side_effect = ConnectionError("worker stopped")
            capture_job(args, job)
            self.assertIn("worker stopped", error.read_text())
            capture_job(args, job)
            capture.assert_called_once()
            capture.side_effect = None
            capture_job(args, job, retry_failed=True)
            self.assertFalse(error.exists())
            self.assertEqual(capture.call_args.args[1]["sample_ticks"], [0, 16, 32])
            (args.out / "abc-1.json.gz").touch()
            capture_job(args, job)
            self.assertEqual(capture.call_count, 2)

    def test_priority_capture_matches_side_and_hash_across_id_schemes(self):
        jobs = [{"mid": f"abc-{i}", "sha": "abc", "side": i} for i in (1, 2)]
        wanted = {"mid": 42, "sha": "abc", "side": 2}
        self.assertEqual(study_queue(jobs, [wanted, wanted]), jobs[1:])
        with self.assertRaisesRegex(ValueError, "missing sides"):
            study_queue(jobs[:1], [wanted])

    def test_both_sides_of_self_play(self):
        self.assertEqual(perspectives(["Mothman-X", "Mothman-Z"]), [1, 2])
        self.assertEqual(perspectives(["A", "Mothman-P"]), [2])
        self.assertEqual(perspectives(["A", "B"]), [1, 2])
