import copy
import gzip
import json
import math
import tempfile
import unittest
from importlib.util import find_spec
from pathlib import Path
from unittest.mock import patch

from micro_imitation import ACTIONS, PREVIOUS, contacts, extract

MARINE = 48
SCV = 45
STALKER = 74
ROACH = 110
KINDS = {"marine": MARINE, "scv": SCV, "stalker": STALKER, "roach": ROACH}


def replay(split="train", key="legacy", build=92440):
    return {
        "sha": key,
        "build": build,
        "sides": [[1, "TvZ", split, 600], [2, "ZvT", split, 600]],
        "units": {
            "1": [1, 0, "Marine", 10, 10, None, []],
            "2": [1, 0, "Marine", 10, 11, None, []],
            "3": [1, 0, "SCV", 11, 11, None, []],
            "4": [2, 0, "Roach", 14, 10, None, []],
            "5": [2, 0, "Roach", 15, 10, None, []],
        },
        "positions": [
            [120, 1, 10, 10],
            [120, 2, 10, 11],
            [120, 3, 11, 11],
            [120, 4, 14, 10],
            [120, 5, 15, 10],
        ],
        "orders": [
            [84, 1, [1], "hold", None, None, False, None],
            [110, 1, [1], "attack", None, [50, 50], True, None],
            [132, 1, [1, 2, 2, 3], "target", 5, None, False, [15, 10]],
        ],
    }


def compressed(path, rows):
    with gzip.open(path, "wt") as output:
        for row in rows:
            print(json.dumps(row), file=output)
    return path


class ContactExtraction(unittest.TestCase):
    def test_historical_and_modern_schema_and_group_weight(self):
        for split, key, build in (
            ("train", "historical", 92440),
            ("test", "modern", 95841),
        ):
            with self.subTest(split=split):
                rows = list(contacts(replay(split, key, build), KINDS))
                self.assertEqual(len(rows), 2)
                self.assertTrue(
                    all(
                        r[:8] == [key, split, "TvZ", 120, 1, 2, MARINE, ROACH]
                        for r in rows
                    )
                )
                self.assertEqual(
                    [r[8] for r in rows],
                    [PREVIOUS.index("hold"), PREVIOUS.index("unknown")],
                )
                self.assertEqual([r[10] for r in rows], [ACTIONS.index("target")] * 2)
                self.assertEqual([r[11] for r in rows], [0.5, 0.5])
                # Geometry includes nearby non-actor support and the two enemies, plus a separate worker count.
                f = rows[0][9]
                self.assertAlmostEqual(f[0], 4 / 12)
                self.assertAlmostEqual(f[1], math.log1p(1) / 4)
                self.assertAlmostEqual(f[2], math.log1p(2) / 4)
                self.assertAlmostEqual(f[4], math.log1p(1) / 4)

    def test_future_positions_and_target_coordinates_never_change_current_inputs(self):
        original = replay()
        rows = list(contacts(original, KINDS))
        changed = copy.deepcopy(original)
        changed["positions"].extend([[240, 1, 15, 15], [240, 4, 16, 16]])
        changed["orders"][-1][-1] = [200, 200]
        self.assertEqual(list(contacts(changed, KINDS)), rows)

    def test_first_unqueued_order_labels_direction_and_later_commands_do_not_replace_it(
        self,
    ):
        game = replay()
        game["orders"] = [
            [121, 1, [1], "attack", None, [999, 999], True, None],
            [122, 1, [1, 2], "move", None, [5, 10], False, None],
            [125, 1, [1, 2], "attack", None, [50, 10], False, None],
        ]
        rows = list(contacts(game, KINDS))
        self.assertEqual(len(rows), 2)
        self.assertEqual([r[5] for r in rows], [1, 1])
        self.assertEqual([r[10] for r in rows], [ACTIONS.index("back")] * 2)
        self.assertEqual([r[11] for r in rows], [0.5, 0.5])

    def test_bad_target_and_out_of_window_orders_are_not_used(self):
        game = replay()
        game["orders"] = [
            [121, 1, [1], "target", 2, None, False, [10, 11]],
            [157, 1, [2], "hold", None, None, False, None],
        ]
        self.assertEqual(list(contacts(game, KINDS)), [])

    def test_actor_and_target_must_still_be_alive_at_the_order(self):
        game = replay()
        game["units"]["1"][5] = 132
        rows = list(contacts(game, KINDS))
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0][8], PREVIOUS.index("unknown"))
        self.assertEqual(rows[0][11], 1)
        game["units"]["5"][5] = 132
        self.assertEqual(list(contacts(game, KINDS)), [])

        game = replay()
        game["units"]["5"][1] = 133
        self.assertEqual(list(contacts(game, KINDS)), [])

    def test_actor_form_must_remain_stable_even_if_it_changes_back(self):
        game = replay()
        game["units"]["1"][6] = [[124, "Marauder"], [129, "Marine"]]
        game["units"]["2"][6] = [[132, "Marauder"]]
        self.assertEqual(list(contacts(game, KINDS)), [])

    def test_dense_snapshots_keep_each_eligible_actor_once_at_its_freshest_sample(self):
        game = replay()
        game["positions"].extend(
            [
                [128, 1, 12, 10],
                [128, 4, 14, 10],
                [128, 5, 15, 10],
            ]
        )
        rows = list(contacts(game, KINDS))
        self.assertEqual(len(rows), 2)
        self.assertEqual({r[3] for r in rows}, {120, 128})
        self.assertEqual({r[5] for r in rows}, {2})
        self.assertEqual(sum(r[11] for r in rows), 1)
        (fresh,) = [r for r in rows if r[3] == 128]
        self.assertAlmostEqual(fresh[9][0], 2 / 12)

    def test_tighter_label_lag_does_not_shorten_prior_order_history(self):
        game = replay()
        self.assertEqual(list(contacts(game, KINDS, max_lag=11)), [])
        self.assertEqual(
            list(contacts(game, KINDS, max_lag=12)), list(contacts(game, KINDS))
        )
        with self.assertRaisesRegex(ValueError, "max_lag"):
            list(contacts(game, KINDS, max_lag=37))


class SplitAndEncoding(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)

    def test_checked_extractor_rejects_duplicate_games_and_mixed_side_folds(self):
        old = compressed(self.folder / "old.gz", [replay()])
        new = compressed(self.folder / "modern.gz", [replay()])
        target = self.folder / "samples.gz"
        with patch("micro_imitation.vocabulary", return_value=KINDS):
            with self.assertRaisesRegex(ValueError, "duplicate replay"):
                extract([old, new], target)
            crossed = replay()
            crossed["sides"][1][2] = "validation"
            compressed(new, [crossed])
            with self.assertRaisesRegex(ValueError, "crossed split"):
                extract([new], target)

    @unittest.skipUnless(find_spec("torch"), "training requires PyTorch")
    def test_coverage_weights_and_actor_metrics_respect_splits_and_orders(self):
        import torch
        from train_micro import actor_scores, coverage_weights

        first = next(contacts(replay(), KINDS))
        first[6], first[10], first[11] = MARINE, 0, 0.5
        rare = first.copy()
        rare[6] = STALKER
        test = first.copy()
        test[1] = "test"
        rows = [first] * 40 + [rare, test]
        w = torch.tensor([r[11] for r in rows])
        self.assertIs(coverage_weights(rows, w, 0), w)
        balanced = coverage_weights(rows, w, 1)
        self.assertAlmostEqual(float(balanced[0]), 0.5 / 20)
        self.assertAlmostEqual(float(balanced[-2]), 0.5 / 10)
        self.assertEqual(float(balanced[-1]), 0.5)
        with self.assertRaises(ValueError):
            coverage_weights(rows, w, -1)
        scores = actor_scores(
            [first, first, rare],
            torch.zeros((3, len(ACTIONS))),
            torch.tensor([0, 1, 0]),
            w[:3],
        )
        self.assertEqual(scores[MARINE]["games"], 1)
        self.assertEqual(scores[MARINE]["weight"], 1)
        self.assertEqual(scores[MARINE]["accuracy"], 0.5)
        self.assertEqual(scores[STALKER]["accuracy"], 1)

    @unittest.skipUnless(find_spec("torch"), "training requires PyTorch")
    def test_train_reader_detects_crossed_split_and_repeated_game_across_files(self):
        from train_micro import read

        row, sibling = list(contacts(replay(), KINDS))
        another_fold = sibling.copy()
        another_fold[1] = "test"
        both = compressed(self.folder / "both.gz", [row, another_fold])
        with self.assertRaisesRegex(ValueError, "split overlap"):
            read([both])
        old = compressed(self.folder / "old.gz", [row, sibling])
        new = compressed(self.folder / "modern.gz", [sibling])
        self.assertEqual(read([old]), [row, sibling])
        with self.assertRaisesRegex(ValueError, "Duplicate replay"):
            read([old, new])

    @unittest.skipUnless(find_spec("torch"), "training requires PyTorch")
    def test_encoder_reads_only_type_history_and_preaction_geometry(self):
        from train_micro import encode

        row = next(contacts(replay(), KINDS))
        metadata = row.copy()
        metadata[:6] = ["different", "test", "PvT", 999, 2, 872]
        metadata[10:] = [ACTIONS.index("hold"), 0.1]
        types = [ROACH, MARINE, STALKER]
        tensor = encode([row, metadata], types)
        first, second = tensor.tolist()
        self.assertEqual(first, second)
        self.assertEqual(first[:6], [0, 1, 0, 1, 0, 0])
        self.assertEqual(first[6:12], [0, 0, 0, 0, 1, 0])
        self.assertEqual(len(first), 22)
        for encoded, expected in zip(first[12:], row[9], strict=True):
            self.assertAlmostEqual(encoded, expected)


if __name__ == "__main__":
    unittest.main()
