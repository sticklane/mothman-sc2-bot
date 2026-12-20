import gzip
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from air_contacts import contacts, scan, summarize
from line_support import STEP, WINDOW
from observe_workers import BUILD
from test_pair_audit import actor


def scenario():
    frames = {}
    for tick in range(0, WINDOW * 3 + STEP, STEP):
        frame = {}
        for tag, x in ((1, 0), (2, 40)):
            hall = actor(tag, x)
            hall[2], hall[5] = "OrbitalCommand", True
            frame[tag] = hall
        for tag in (3, 4, 5, 6):
            worker = actor(tag, tag)
            worker[2], worker[14] = "SCV", [[295, 0]]
            frame[tag] = worker
        if tick:
            tempest = actor(7, 18, True)
            tempest[2], tempest[6] = "Tempest", True
            frame[7] = tempest
        frames[tick] = frame
    return frames


class AirTests(unittest.TestCase):
    def test_scan_retries_missing_tracker_and_reuses_finished_view(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = root / "study"
            for d in ("pairs", "sites", "vision/in", "vision/out"):
                (root / d).mkdir(parents=True)
            job = {
                "name": "Mothman-T",
                "mid": "abc-1",
                "sha": "abc",
                "side": 1,
                "end": 32,
            }
            (root / "vision/in/queue.json").write_text(json.dumps([job]))
            frames = scenario()
            capture = {
                "build": BUILD,
                "game": dict(job, sample_ticks=[0, STEP]),
                "frames": [
                    {"tick": t, "units": list(frames[t].values())} for t in (0, STEP)
                ],
            }
            with gzip.open(root / "vision/out/abc-1.json.gz", "wt") as f:
                json.dump(capture, f)
            scan(root, out, 1)
            self.assertEqual(
                json.loads((out / "progress.json").read_text())["errors"], 1
            )
            game = {
                "build": BUILD,
                "sha": "abc",
                "players": ["Mothman-T", "A"],
                "end": 32,
                "result": [1, 2],
            }
            with gzip.open(root / "sites/abc.json.gz", "wt") as f:
                json.dump(game, f)
            (root / "pairs/abc.json").write_text(
                json.dumps({"build": BUILD, "events": []})
            )
            scan(root, out, 1)
            with patch("air_contacts.ProcessPoolExecutor") as pool:
                scan(root, out, 1)
                pool.assert_not_called()
            progress = json.loads((out / "progress.json").read_text())
            self.assertEqual(progress["views"], 1)
            self.assertEqual(progress["groups"]["arrival"]["short"], 1)
            self.assertNotIn("errors", progress)

    def test_count_each_game_once_in_each_applicable_group(self):
        frames = scenario()
        for tick in (STEP, STEP + WINDOW):
            for tag in (3, 4):
                frames[tick][tag][14] = [[16, 0]]
        rows = list(contacts(frames, {}, 3 * WINDOW))
        job = {"name": "Mothman-T2", "sha": "id", "side": 2, "end": 3 * WINDOW}
        row = {
            "job": job,
            "players": ["other", "Mothman-T2"],
            "result": 1,
            "stop": 3 * WINDOW,
            "events": rows,
        }
        groups = summarize([row])["completed_moves"]
        self.assertEqual(groups["external_Tempest"]["games"], 1)
        self.assertEqual(groups["external_win"]["events"], 2)
        self.assertEqual(groups["external"]["miners"], 4)
        row["players"][0] = "Mothman-P"
        self.assertEqual(set(summarize([row])["completed_moves"]), {"self"})

    def test_late_group_move_tracks_only_miners_that_moved(self):
        frames = scenario()
        for tag in (3, 4):
            frames[WINDOW + 2 * STEP][tag][14] = [[16, 0]]
            frames[WINDOW + 3 * STEP][tag][14] = []
        end = 2 * WINDOW + 2 * STEP
        frames[end][3][3] = 40
        first, move = list(contacts(frames, {}, 3 * WINDOW))
        self.assertEqual((first["kind"], first["tick"]), ("arrival", STEP))
        self.assertEqual(first["outcome"]["workers"], {"mining_here": 4})
        self.assertEqual((move["kind"], move["tick"]), ("move", WINDOW + 2 * STEP))
        self.assertEqual(move["prior_miners"], 4)
        self.assertEqual(move["miners"], [3, 4])
        self.assertEqual(move["outcome"]["peak_idle"], 2)
        self.assertEqual(move["outcome"]["idle_samples"], 2)
        self.assertEqual(
            move["outcome"]["workers"], {"mining_here": 1, "mining_elsewhere": 1}
        )

    def test_blips_out_of_range_and_unarmed_aircraft_are_excluded(self):
        frames = scenario()
        for tick, frame in frames.items():
            if tick == STEP:
                frame[7][11] = True
            elif tick == STEP * 2:
                frame[7][3] = 22
            elif tick:
                frame[7][2] = "Medivac"
        self.assertEqual(list(contacts(frames, {}, 3 * WINDOW)), [])

    def test_missing_workers_do_not_count_as_dead_or_idle(self):
        frames = scenario()
        end = STEP + WINDOW
        del frames[end][3]
        del frames[end][4]
        frames[end][5][0] += 1 << 32
        (visit,) = contacts(frames, {3: end, 1: end + 1}, 3 * WINDOW)
        self.assertEqual(
            visit["outcome"]["workers"], {"lost": 1, "missing": 2, "mining_here": 1}
        )
        self.assertFalse(visit["outcome"]["hall_lost"])

    def test_short_window_does_not_count_as_a_success(self):
        frames = scenario()
        rows = list(contacts(frames, {}, WINDOW))
        self.assertIsNone(rows[0]["outcome"])
        result = summarize([{"job": {"end": 1200}, "stop": WINDOW, "events": rows}])
        self.assertEqual(result["groups"]["arrival"], {"events": 1, "short": 1})
        self.assertEqual(result["truncated"], 1)

    def test_overlapping_bases_do_not_duplicate_workers(self):
        frames = scenario()
        for frame in frames.values():
            frame[2][3] = 9
        rows = list(contacts(frames, {}, 3 * WINDOW))
        self.assertEqual([r["miners"] for r in rows], [[3, 4], [5, 6]])
