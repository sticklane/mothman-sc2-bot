import unittest

from micro_orders import assign_fold


class WholeReplayFolds(unittest.TestCase):
    def setUp(self):
        self.train_sha = f"{1:064x}"
        self.validation_sha = f"{5:064x}"

    def test_fixed_split_for_unknown_2025_replays(self):
        self.assertEqual(assign_fold(self.train_sha, 2025, {}, {}), ("train", None))
        self.assertEqual(
            assign_fold(self.validation_sha, 2025, {}, {}), ("validation", None)
        )

    def test_historical_replays_are_not_exported_twice(self):
        self.assertEqual(
            assign_fold(self.train_sha, 2025, {self.train_sha: "train"}, {}),
            (None, "already_in_historical_corpus"),
        )
        self.assertEqual(
            assign_fold(
                self.train_sha,
                2025,
                {self.train_sha: "train"},
                {self.train_sha: "validation"},
            ),
            (None, "conflicting_historical_fold"),
        )

    def test_known_folds_override_hash_while_reserved_folds_stay_reserved(self):
        self.assertEqual(
            assign_fold(self.validation_sha, 2025, {}, {self.validation_sha: "train"}),
            ("train", None),
        )
        self.assertEqual(
            assign_fold(self.train_sha, 2025, {}, {self.train_sha: "validation"}),
            ("validation", None),
        )
        self.assertEqual(
            assign_fold(self.train_sha, 2025, {}, {self.train_sha: "test"}),
            (None, "reserved_existing_fold"),
        )

    def test_2026_uses_only_test_with_previously_assigned_rows_excluded(self):
        self.assertEqual(assign_fold(self.train_sha, 2026, {}, {}), ("test", None))
        self.assertEqual(
            assign_fold(self.validation_sha, 2026, {}, {self.validation_sha: "test"}),
            ("test", None),
        )
        self.assertEqual(
            assign_fold(self.train_sha, 2026, {}, {self.train_sha: "train"}),
            (None, "2026_already_assigned"),
        )


if __name__ == "__main__":
    unittest.main()
