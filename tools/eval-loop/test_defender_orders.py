import gzip
import hashlib
import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from defender_orders import compare, read_paths, stage, stage_paths
from observe_workers import BUILD


class DefenderOrderTests(unittest.TestCase):
    def test_staging_checks_identity_and_preserves_the_original_window(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / "trial"
            folder = src / "in"
            folder.mkdir(parents=True)
            (folder / "7.SC2Replay").write_bytes(b"game")
            game = {
                "side": 1,
                "mid": 7,
                "sample_ticks": [0, 4, 8, 12],
                "sha": hashlib.sha256(b"game").hexdigest(),
            }
            manifest = folder / "contacts.json"
            manifest.write_text(json.dumps({"games": [game]}))
            stage(root / "study", [src], 4, 10)
            copy = json.loads((root / "study/in/contacts.json").read_text())["games"][0]
            self.assertEqual(copy["wire_ticks"], [4, 8])
            self.assertEqual(copy["mid"], 0)
            self.assertEqual(json.loads(manifest.read_text())["games"], [game])
            with self.assertRaises(ValueError):
                stage(root / "bad", [src, src], 0, 12)
            (folder / "7.SC2Replay").write_bytes(b"different")
            with self.assertRaises(ValueError):
                stage(root / "bad", [src], 0, 12)

    def test_compare_by_tag_and_count_shared_click_once_per_frame(self):
        before = [{"tag": i, "hp": 5, "actions": []} for i in (1, 2)]
        after = [dict(u, actions=[["batch-move", 0, 1, 2]]) for u in reversed(before)]

        def run(units):
            return [
                {"folder": "x", "tick": 4, "units": units},
                {"folder": "x", "tick": 8, "units": []},
            ]

        keys = [("x", 4, "sha"), ("x", 8, "sha")]
        first = run(before)
        self.assertFalse(compare(first, run(before[::-1]), keys)["changes"])
        result = compare(first, run(after), keys)
        self.assertEqual(len(result["changes"]), 2)
        self.assertEqual(result["changed_frames"], 1)
        self.assertEqual(result["with_defenders"], 1)
        self.assertEqual(result["frames"], 2)
        for other in (
            first[:1],
            first[::-1],
            run([]),
            run([after[0]] * 2),
            run([dict(after[0], hp=6), after[1]]),
        ):
            with self.assertRaises(ValueError):
                compare(first, other, keys)

    def test_same_actor_path_queries_and_missing_results(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / "trial/in"
            source.mkdir(parents=True)
            (source / "1.SC2Replay").write_bytes(b"same")
            sha = hashlib.sha256(b"same").hexdigest()
            games = [{"sha": sha, "mid": 1, "sample_ticks": [4], "side": 1}]
            (source / "contacts.json").write_text(json.dumps({"games": games}))
            study = root / "study"
            stage(study, [source.parent], 4, 4)
            first = {
                "sha": sha,
                "tick": 4,
                "tag": 9,
                "before": [["batch-move", 0, 2, 3]],
                "after": [["batch-move", 0, 5, 6]],
            }
            second = dict(first, tag=10, after=[])
            report = study / "orders.json"
            report.write_text(
                json.dumps({"replays": [sha], "changes": [first, second]})
            )
            paths = root / "routes"
            stage_paths(study, paths)
            (game,) = json.loads((paths / "in/contacts.json").read_text())["games"]
            self.assertEqual(
                game["moves"], {"4": [["before", 9, [2, 3]], ["after", 9, [5, 6]]]}
            )

            def write(distances):
                with gzip.open(paths / "out/0.json.gz", "wt") as f:
                    json.dump(
                        {
                            "game": game,
                            "build": BUILD,
                            "frames": [{"tick": 4, "distances": distances}],
                        },
                        f,
                    )

            for bad in ([0], [0, -1], [0, None]):
                write(bad)
                with self.assertRaises(ValueError):
                    read_paths(study, paths)
            write([0, 2.5])
            read_paths(study, paths)
            a, b = json.loads(report.read_text())["changes"]
            self.assertEqual((a["before_path"], a["after_path"]), (0, 2.5))
            self.assertNotIn("after_path", b)
            game["moves"]["4"][0][1] = 111
            write([0, 2.5])
            with self.assertRaises(ValueError):
                read_paths(study, paths)
