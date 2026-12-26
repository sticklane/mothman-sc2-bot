import unittest
from collections import Counter

from maxout_pace import compare, core_result, deadlines, missing, score, summarize


class DeadlinesTest(unittest.TestCase):
    def test_both_profiles_and_common_follow_up_are_required(self):
        row = {
            "minute": 5,
            "local_prefix": True,
            "pro_sha": "a",
            "pro_side": 1,
            "id": "P-v-P",
            "pro_core": 6000,
            "core": 6000,
            "local_end": 9000,
        }
        random = dict(row, id="X-P-v-P", core=8064)
        rows = [
            row,
            random,
            dict(row, pro_side=2),
            dict(random, pro_side=2, local_prefix=False),
        ]
        self.assertEqual(
            list(deadlines(rows)),
            [("Pro time", 0, 1), ("5:00", 0, 1), ("6:00", 1, 1), ("7:00", 0, 0)],
        )
        with self.assertRaisesRegex(ValueError, "duplicate profile"):
            list(deadlines([row, row]))


def replay(frames, matchup="PvZ", **other):
    return {
        "matchup": matchup,
        "frames": frames,
        "end": 6720,
        "sha": "one",
        "side": 1,
        "context": {"prefix": True},
        "build": 1,
        "map": "test",
        "seed": 1,
        "book": None,
        "id": "P-v-Z",
        "first_loss": None,
        "year": 2025,
        "cohort": "fixture",
    } | other


class RosterTests(unittest.TestCase):
    def test_disjoint_peaks_are_not_a_joint_match(self):
        goal = Counter(Drone=13, Hatchery=2)
        frames = [
            (0, Counter(Drone=13, Hatchery=1)),
            (80, Counter(Drone=12, Hatchery=2)),
        ]
        row = compare(frames, 100, goal, 80)
        self.assertIsNone(row["core"])
        self.assertIsNone(row["joint"])
        self.assertEqual(row["first_by_group"], {"workers": 0, "bases": 80})
        self.assertEqual(row["never_filled"], {})
        self.assertEqual(core_result(row), "different times")
        self.assertEqual(row["missing_at_deadline"], {"Drone": 1})

    def test_tier_substitution_consumes_one_spare_only(self):
        self.assertEqual(
            missing(Counter(Hatchery=1, Lair=1), Counter(Hive=1)), Counter(Hatchery=1)
        )
        self.assertFalse(missing(Counter(Hatchery=2, Lair=1), Counter(Hive=1, Lair=2)))
        self.assertEqual(
            missing(Counter(OrbitalCommand=1), Counter(CommandCenter=1)),
            Counter(OrbitalCommand=1),
        )
        self.assertFalse(missing(Counter(Gateway=1), Counter(WarpGate=1)))
        self.assertEqual(
            missing(Counter(Stalker=1), Counter(Adept=2)), Counter(Stalker=1)
        )

    def test_timing_and_missing_roster_counts_are_distinct(self):
        target = Counter(Probe=16, Nexus=1, Gateway=1, Adept=2, Pylon=2)
        initial = Counter(Probe=16, Nexus=1, Gateway=1, Adept=1)
        short = compare([(0, initial)], 500, target, 300)
        self.assertEqual(core_result(short), "count missing")
        late = compare(
            [(0, initial), (350, initial + Counter(Adept=1))], 500, target, 300
        )
        self.assertEqual(late["never_filled"], {"Pylon": 2})
        self.assertEqual(core_result(dict(late, pro_core=300)), "late")
        self.assertEqual(core_result(dict(late, pro_core=350)), "on time")

    def test_full_can_lag_after_core_and_unmet_types_remain(self):
        a = Counter(Probe=16, Nexus=1, Gateway=1, Adept=1)
        goal = a + Counter(Assimilator=1)
        row = compare([(0, a), (3300, goal)], 3300, goal, 2900)
        self.assertEqual((row["core"], row["joint"]), (0, 3300))
        self.assertEqual(row["missing_at_deadline"], {"Assimilator": 1})
        self.assertEqual(row["never_filled"], {})
        self.assertEqual(
            compare([(0, a)], 3200, goal, 2900)["never_filled"], {"Assimilator": 1}
        )
        with self.assertRaises(ValueError):
            compare([(0, a)], 2800, goal, 2900)

    def test_compare_first_attainment_not_sample_time(self):
        initial = Counter(Probe=12, Nexus=1)
        goal = initial + Counter(Probe=1)
        pro = replay([(0, initial), (1000, goal)], first_loss=2688)
        bot = replay([(0, initial), (900, goal)], context={"prefix": False})
        (row,) = score([bot], [pro, replay(pro["frames"], "PvP")], (2,))
        self.assertEqual(row["pro_core"], 1000)
        self.assertEqual(row["core_lead_seconds"], 4.46)
        self.assertFalse(row["before_loss"])
        self.assertFalse(row["local_prefix"])
        self.assertEqual(summarize([row, row], 10)["sides"], 1)
        self.assertEqual(summarize([row], 10)["core_ahead"], 1)
        self.assertEqual(summarize([row], 11)["core_ahead"], 0)
        slower = replay([(0, initial), (1300, goal)])
        (late,) = score([slower], [pro], (2,))
        self.assertLess(late["lead_seconds"], 0)
        self.assertEqual(summarize([late], 10)["core_on_time"], 0)
        self.assertEqual(summarize([late], 10)["on_time_by_group"]["workers"], [0, 1])

    def test_initial_state_never_counts_as_a_time_saving(self):
        same = replay([(0, Counter(Probe=12, Nexus=1))])
        (row,) = score([same], [same], (2,))
        self.assertTrue(row["before_loss"])
        self.assertEqual(summarize([row], 10)["core_ahead"], 0)
