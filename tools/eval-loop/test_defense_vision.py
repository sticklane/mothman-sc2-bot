import gzip
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace as NS

import defense_vision as vision
from observe_workers import BUILD, force_frame, save_frames


class CaptureTests(unittest.TestCase):
    def test_frames_are_written_before_requesting_the_next_observation(self):
        with tempfile.TemporaryDirectory() as root:
            output = Path(root) / "replay.json.gz"
            metadata = {"game": {"side": 1}, "build": BUILD, "map_sha256": "map"}

            def observations():
                sample = {"tick": 0, "units": []}
                yield sample
                self.assertFalse(output.exists())
                sample["tick"] = 16
                yield sample

            self.assertEqual(save_frames(output, metadata, observations()), (2, 0, 16))
            with self.assertRaises(FileExistsError):
                save_frames(output, {}, iter([{"tick": 32}]))
            with gzip.open(output) as stream:
                frames = [{"tick": 0, "units": []}, {"tick": 16, "units": []}]
                self.assertEqual(json.load(stream), dict(metadata, frames=frames))

    def test_broken_stream_never_publishes_a_prefix(self):
        def broken():
            yield {"tick": 0}
            raise ConnectionError("interrupted")

        with tempfile.TemporaryDirectory() as root:
            output = Path(root) / "replay.json.gz"
            with self.assertRaises(ConnectionError):
                save_frames(output, {}, broken())
            with self.assertRaisesRegex(ValueError, "no observations"):
                save_frames(output, {}, iter(()))
            self.assertEqual(list(Path(root).iterdir()), [])

    def test_use_only_visible_units_and_our_observer(self):
        def unit(tag, alliance=4, display=1, fake=False):
            return NS(
                tag=tag,
                alliance=alliance,
                display_type=display,
                is_hallucination=fake,
                unit_type=48,
                pos=NS(x=1.23, y=4.5678),
                is_flying=False,
                build_progress=1,
                health=20,
                shield=5,
                health_max=45,
                shield_max=10,
            )

        units = [
            unit(3),
            unit(4, 1),
            unit(5, 3),
            unit(6, display=2),
            unit(7, fake=True),
        ]
        obs = NS(game_loop=123, player_common=NS(player_id=1), raw_data=NS(units=units))
        types = {48: ("Marine", False)}
        self.assertEqual(
            force_frame(obs, 1, types),
            {
                "tick": 123,
                "units": [
                    [3, 1, "Marine", 1.23, 4.5678, False, False, True, 25, 55],
                    [4, 0, "Marine", 1.23, 4.5678, False, False, True, 25, 55],
                ],
            },
        )
        with self.assertRaises(ValueError):
            force_frame(obs, 2, types)

    def test_sampling_includes_both_times_no_lookahead(self):
        rows = [{"side": 2, "tick": t} for t in (120, 15, 120)]
        job = vision.request(9, "r", rows)
        self.assertEqual(job["sample_ticks"], [0, 15, 75, 120])
        self.assertEqual(job["side"], 2)
        for bad in ([], rows + [{"side": 1, "tick": 2}]):
            with self.assertRaises(ValueError):
                vision.request(9, "r", bad)

    def test_no_partial_or_unrelated_capture(self):
        job = vision.request(9, "r", [{"side": 1, "tick": 90}])
        frames = [{"tick": t, "units": []} for t in (45, 90)]
        base = {"build": BUILD, "game": job, "map_sha256": "map", "frames": frames}
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "9.json.gz"

            def write(record):
                with gzip.open(path, "wt") as f:
                    json.dump(record, f)

            write(base)
            self.assertEqual(vision.verified(path, job, "map"), {45: [], 90: []})
            for change in (
                {"game": dict(job, side=2)},
                {"game": dict(job, sha="other")},
                {"map_sha256": "other"},
                {"build": BUILD + 1},
                {"frames": frames[:1]},
                {"frames": frames[::-1]},
                {"frames": [frames[0], {"tick": 90}]},
            ):
                write(dict(base, **change))
                with self.assertRaises(ValueError):
                    vision.verified(path, job, "map")
