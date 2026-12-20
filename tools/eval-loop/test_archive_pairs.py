import json
import tempfile
import unittest
from collections import Counter, defaultdict
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from archive_pairs import compare, matcher, recover, scan
from archive_review import review
from archive_vision import capture_job, perspectives, study_queue
from interactions import windows
from observe_workers import BUILD
from pair_audit import add_reference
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
            seed("second")
            (root / "bad.SC2Replay").write_text("bad")
            scan(work, play, [root], 1)
            stats = json.loads((work / "progress.json").read_text())
            self.assertEqual(
                (stats["requested"], stats["processed"], stats["failed"]), (3, 3, 1)
            )
            self.assertEqual(stats["counts"]["other"]["sites"], 10)
            self.assertEqual(stamp, dest.stat().st_mtime_ns)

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
