import gzip
import json
import tempfile
import unittest
from pathlib import Path

import worker_vision as vision


def sample(tick, point, ability=16, raw=(1 << 32) + 4):
    return {
        "tick": tick,
        "workers": [[raw, 1, 2, ability, 0, []]],
        "active": [[raw, 20, point]],
    }


class VisionTests(unittest.TestCase):
    def test_capture_each_previous_order_and_siege_history(self):
        move = {"tick": 210, "redirects": [{"from_tick": 170}, {"from_tick": 198}]}
        game = {"moves": [move], "end": 250}
        samples = vision.obs.redirect_samples(game, 672)
        wire = vision.obs.order_ticks(game)
        for t in (170, 198, 210):
            self.assertTrue({t - 1, t, t + 1}.issubset(samples))
            self.assertTrue(set(range(t - 97, t, 4)).issubset(wire))
        self.assertLess(max(samples), 250)

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        replay = self.root / "source.SC2Replay"
        replay.write_bytes(b"trial")
        self.game = {
            "sha": vision.digest(b"trial"),
            "entry": "Mothman-X2",
            "side": 1,
            "base_build": vision.obs.BUILD,
            "replay": str(replay),
            "end": 820,
            "redirects": {"workers": 1, "selections": 1, "lost": 1},
            "moves": [
                {
                    "tick": 100,
                    "target": [30, 20],
                    "tags": [4, 7],
                    "complete": True,
                    "redirects": [
                        {"from_tick": 20, "from_target": [5, 20], "tags": [4]}
                    ],
                    "deaths": [{"tag": 4, "tick": 772}, {"tag": 7, "tick": 200}],
                }
            ],
        }
        self.frames = [
            sample(19, None, 0),
            sample(21, [5, 20]),
            sample(99, [5, 20]),
            sample(101, [30, 20]),
        ]
        self.source = self.root / "trial.json"
        vision.save(
            self.source,
            {
                "candidate": "new",
                "baseline": "old",
                "follow_up_loops": 672,
                "pairs": [
                    {
                        "fixture": ["Mothman-X2", "other", "map", 345],
                        "candidate": self.game,
                        "baseline": dict(self.game, sha=vision.digest(b"old")),
                    }
                ],
            },
        )

    def test_staging_to_route_packets(self):
        staged = self.root / "input"
        vision.stage(self.source, staged, [345])
        self.assertEqual((staged / "1.SC2Replay").read_bytes(), b"trial")
        (job,) = json.loads((staged / "contacts.json").read_text())["games"]
        self.assertTrue({19, 21, 99, 101}.issubset(job["sample_ticks"]))
        self.assertEqual(job["wire_ticks"], vision.obs.order_ticks(self.game))
        out = self.root / "capture"
        folder = out / "1"
        folder.mkdir(parents=True)
        for t in ["info", *job["wire_ticks"]]:
            (folder / f"{t}.pb").write_bytes(b"obs")
        with gzip.open(out / "1.json.gz", "wt") as f:
            json.dump(
                {
                    "game": job,
                    "map_sha256": "hash",
                    "build": vision.obs.BUILD,
                    "frames": self.frames,
                },
                f,
            )
        report = self.root / "out"
        counts = vision.report(self.source, out, report)
        for key in (
            "lost",
            "workers",
            "previous_exact",
            "after_exact",
            "previous_unchanged",
        ):
            self.assertEqual(counts[key], 1)
        self.assertEqual(
            json.loads((report / "1.json").read_text()),
            {
                "folder": str(folder),
                "side": 1,
                "rows": [
                    {"tick": t, "target": point, "workers": [[(1 << 32) + 4, 1, 2]]}
                    for t, point in ((20, [5, 20]), (100, [30, 20]))
                ],
            },
        )
        (folder / "19.pb").unlink()
        with self.assertRaisesRegex(ValueError, "wire"):
            vision.report(self.source, out, self.root / "bad")
        self.source.write_bytes(self.source.read_bytes() + b" ")
        with self.assertRaisesRegex(ValueError, "match"):
            vision.report(self.source, out, self.root / "bad")

    def test_offsets_and_missing_targets_are_not_exact_matches(self):
        frames = [
            self.frames[0],
            sample(21, [5, 19]),
            sample(99, [5, 19]),
            sample(101, [29, 20]),
        ]
        result, _ = vision.inspect(self.game, frames, 672)
        counts = result["counts"]
        self.assertEqual(
            (counts["previous_exact"], counts["previous_unchanged"]), (0, 1)
        )
        self.assertEqual((counts["after_exact"], counts["after_offset"]), (0, 1))
        frames = [self.frames[0], sample(99, [5, 20], 23)]
        result, _ = vision.inspect(self.game, frames, 672)
        counts = result["counts"]
        self.assertEqual(
            (
                counts["previous_exact"],
                counts["original_missing"],
                counts["after_missing"],
            ),
            (0, 1, 1),
        )

    def test_partial_windows_do_not_count_as_survival(self):
        self.game["moves"][0]["complete"] = False
        self.game["end"] = 700
        self.game["moves"][0]["deaths"][0]["tick"] = 400
        result, _ = vision.inspect(self.game, self.frames, 672)
        counts = result["counts"]
        self.assertEqual(
            (counts["workers"], counts["lost"], counts["incomplete_selections"]),
            (0, 0, 1),
        )

    def test_no_ambiguous_joins(self):
        for rows in (
            [*self.frames, self.frames[0]],
            [*self.frames, sample(105, [30, 20], raw=(2 << 32) + 4)],
            [sample(19, None, 0, raw=7), *self.frames[1:]],
        ):
            with self.assertRaises(ValueError):
                vision.inspect(self.game, rows, 672)

    def test_stage_rejects_duplicates_missing_or_changed_replays(self):
        for seeds in ([345, 345], [777]):
            with self.assertRaises(ValueError):
                vision.stage(self.source, self.root / "bad", seeds)
        Path(self.game["replay"]).write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError, "invalid"):
            vision.stage(self.source, self.root / "bad", [345])
        self.assertFalse((self.root / "bad").exists())
