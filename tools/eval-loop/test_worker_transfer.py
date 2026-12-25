import unittest
from importlib.util import find_spec
from math import log1p

from duel_advisor import history
from map_orders import records
from worker_orders import score
from worker_orders import train_model as train_worker_orders
from worker_risk import (
    COUNTS,
    continuous,
    features,
    neighborhood,
    on_drills,
    train_model,
)
from worker_transfer import transfer


def game(key, killed):
    row = {
        "tick": 144,
        "tag": 1,
        "zone": "own base 2",
        "unit": "probe",
        "role": "miner",
        "contact": ["zergling", 1, 0, 1],
        "killed": killed,
    }
    return {
        "map_sha256": key,
        "map": key,
        "case": "support",
        "start": 144,
        "replay": key,
        "matchup": "PvZ",
        "samples": [row],
    }


class TransferTest(unittest.TestCase):
    def setUp(self):
        base = {"terms": [], "bias": 0.0}
        self.model = {"train_games": ["pro"], "distance": base, "risk": base}

    def test_no_map_leakage_even_for_renamed_copy(self):
        a, b, c = game("a", True), game("b", False), game("c", True)
        c["map_sha256"] = "a"
        before = transfer(self.model, [a, b, c])["folds"]["a"]
        after = transfer(self.model, [game("a", False), b, c])["folds"]["a"]
        self.assertEqual(before["calibration_samples"], 1)
        self.assertEqual(before["intercepts"], after["intercepts"])
        self.assertEqual(before["scores"]["risk"]["positive"], 2)
        self.assertAlmostEqual(before["scores"]["risk_adjusted"]["expected"], 0.5)

    def test_invalid_reports(self):
        a, b = game("a", True), game("b", False)
        for games in (
            [a],
            [a, b, a],
            [a, game("pro", True)],
            [a, b | {"samples": []}],
            [a, b | {"map_sha256": ""}],
        ):
            with self.assertRaises(ValueError):
                transfer(self.model, games)
        with self.assertRaisesRegex(ValueError, "neighborhood"):
            on_drills(self.model | {"context": self.model["risk"]}, [a])
        with self.assertRaisesRegex(ValueError, "mineral orders"):
            score(self.model | {"worker_orders": True}, [a])

    def test_friends_exclude_self_and_composition_includes_second_threat(self):
        allies = [(1, "probe", (0, 0)), (2, "probe", (4, 0)), (3, "zealot", (12, 0))]
        foes = [("zergling", (2, 0)), ("baneling", (6, 0)), ("drone", (13, 0))]
        local = neighborhood((0, 0), 1, allies, foes)
        self.assertEqual(local["counts"], [1, 0, 1, 1, 0, 1, 0, 2])
        self.assertEqual(local["types"], {"zergling": 1, "baneling": 1})
        self.assertEqual(continuous(local)[COUNTS.index("baneling")], log1p(1))

    @unittest.skipUnless(find_spec("torch"), "training requires torch")
    def test_holdout_labels_do_not_change_weights(self):
        x = features("PvZ", "probe", ("zergling", 1, 0, 1))
        rows = []
        for digest, name in [("a", "baneling"), ("b", "zergling"), ("c", "baneling")]:
            neighbors = neighborhood(
                (0, 0), 1, [], [("zergling", (3, 0)), (name, (4, 0))]
            )
            rows.append(
                (
                    "train" if digest != "c" else "validation",
                    digest,
                    x + continuous(neighbors),
                    name == "baneling",
                )
            )
        model = train_model(rows)
        changed = train_model(rows[:2] + [(*rows[2][:-1], False)])
        self.assertEqual(model["context"], changed["context"])
        self.assertGreater(model["validation"]["context"]["expected"], 0.5)


class WorkerOrdersTest(unittest.TestCase):
    @unittest.skipUnless(find_spec("torch"), "training requires torch")
    def test_worker_score_uses_previous_command_and_separate_labels(self):
        context = (
            "PvZ",
            "probe",
            "unknown",
            None,
            True,
            "zergling",
            1,
            0,
            1,
            "own base 2",
        )
        row = (context, [0] * 9, "mineral", "own base 2")
        model = train_worker_orders([("train", "a", *row), ("validation", "b", *row)])
        case = game("c", False)
        sample = case["samples"][0]
        sample.update(
            nearby=True,
            spatial={},
            actual="target",
            worker_command={
                "previous": "unknown",
                "prior_goal": None,
                "motion": [0] * 9,
                "actual": "mineral",
                "order_tick": 153,
            },
        )
        case["samples"].append(sample | {"tick": 180})
        result = score(model, [case])
        self.assertEqual(result["first_contact"]["observed"], {"mineral": 1})
        self.assertEqual(result["predictions"][0]["predicted"], "mineral")
        with self.assertRaisesRegex(ValueError, "training replay"):
            score(model, [case | {"replay": "a"}])

    def test_mineral_tag_requires_the_right_target_and_accepted_order(self):
        log = [
            (1, 3666, 1, [2], 99),
            (2, 3666, 2, [2], 100),
            (3, 1, 1, [2], 2**32 + 100),
        ]
        self.assertEqual(
            history(log, lambda _: set(), minerals={100})[2], [(3, "mineral", None)]
        )

    def test_worker_labels_keep_gather_separate_from_general_motion(self):
        data = {
            "units": {
                1: [1, 0, "Nexus", 0, 0, None, []],
                2: [2, 0, "Hatchery", 100, 0, None, []],
                3: [1, 0, "Probe", 1, 1, None, []],
                4: [1, 0, "Stalker", 1, 2, None, []],
            },
            "positions": [(240, 3, 1, 1), (240, 4, 1, 2)],
        }
        commands = [
            (230, 1, [3], "mineral", 55, None),
            (241, 1, [3, 4], "blink", None, (2, 3)),
            (243, 1, [3], "mineral", 55, None),
        ]
        (row,) = records(data, commands, 1, 500, "PvZ", worker_orders=True)
        self.assertEqual(row[7], "mineral")
        self.assertEqual(row[-1]["order"], "mineral")
        self.assertEqual(len(list(records(data, commands, 1, 500, "PvZ"))), 2)
