"""No outcome, version, or duplicate-lineup leakage into held-out fights."""

import sys
import unittest
from pathlib import Path

import numpy as np

tools = Path(__file__).resolve().parents[1] / "tools"
sys.path[:0] = [str(tools), str(tools / "eval-loop")]
from fight_orders import opening
from learn_fights import (
    compare,
    features,
    first_orders,
    lineup,
    matched,
    metrics,
    splits,
    weights,
)


def event(kind, tick=5, user=0, **data):
    return dict(
        _gameloop=tick, _event="NNet.Game." + kind, _userid={"m_userId": user}, **data
    )


def select(tags, mask=None):
    return event(
        "SSelectionDeltaEvent",
        m_controlGroupId=10,
        m_delta={"m_removeMask": mask or {"None": None}, "m_addUnitTags": tags},
    )


def attack(target=91, tick=5):
    return event(
        "SCmdEvent",
        tick=tick,
        m_abil={"m_abilLink": 45},
        m_data={"TargetUnit": {"m_tag": target}},
    )


def sample():
    p = {
        "hp": 45,
        "flying": False,
        "ground_dps": 8,
        "air_dps": 8,
        "ground_range": 5,
        "air_range": 5,
        "speed": 3.2,
        "detector": False,
        "cloak": False,
        "splash_radius": 0,
        "value": 50,
    }
    row = {
        "p1": [{"id": 1, "x": 5, "y": 3, "type": "marine"}],
        "p2": [{"id": 91, "x": 6, "y": 2, "type": "marine"}],
        "opening": [{"tags": [1], "ability": 45, "target": 91, "point": None}],
    }
    return row, {"p1_profiles": [p], "p2_profiles": [p]}


def trial(i):
    return {
        "id": str(i),
        "category": str(i // 2),
        "lineup": str(i + 10),
        "replay": "f" + str(i),
        "x": np.array([i, i % 2], dtype=float),
        "trade": (i - 3) / 20,
        "sim": 0.25,
        "value": 0,
    }


class Orders(unittest.TestCase):
    def test_selection_and_target_update(self):
        events = [
            select([1, 2]),
            attack(),
            select([], {"ZeroIndices": []}),
            select([3]),
            event("SCmdUpdateTargetUnitEvent", m_target={"m_tag": 92}),
            event("SCmdEvent", user=1),
            attack(93, 6),
        ]
        groups = opening(events, 0, 5, {1, 2, 3})
        self.assertEqual(
            [(r["tags"], r["target"], r["ability"]) for r in groups],
            [((1, 2), 91, 45), ((3,), 92, 45)],
        )

    def test_unverified_group_is_not_no_action(self):
        self.assertEqual(
            opening(
                [select([1]), event("SControlGroupUpdateEvent"), attack()], 0, 5, {1}
            ),
            "unverified selection",
        )
        self.assertEqual(
            opening([select([77]), attack()], 0, 5, {1}), "unverified selection"
        )
        self.assertEqual(
            opening([select([1]), attack(tick=6)], 0, 5, {1}), "no opening command"
        )

    def test_redacted_target_is_excluded(self):
        self.assertEqual(
            opening([select([1]), attack(0)], 0, 5, {1}), "missing target tag"
        )

    def test_first_order_only(self):
        raw, pred = sample()
        base = first_orders(raw, pred)
        self.assertEqual(base[3], 1)
        raw["opening"].append({"tags": [1], "ability": 42, "point": [0, 0]})
        np.testing.assert_allclose(base, first_orders(raw, pred))
        raw["opening"].pop(0)
        self.assertEqual(first_orders(raw, pred)[3], 0)

    def test_labels_and_metadata_never_supply_features(self):
        raw, pred = sample()
        changed = dict(
            raw,
            winner="win",
            p1_dead=[1],
            p2_dead=[],
            id="bad",
            arm="candidate",
            revision="xyz",
            p1_remaining={},
            loops=1,
            category="test",
        )
        np.testing.assert_allclose(features(raw, pred), features(changed, pred))
        np.testing.assert_allclose(first_orders(raw, pred), first_orders(changed, pred))
        changed["p1"] = raw["p1"] * 3
        self.assertEqual(lineup(raw), lineup(changed))


class Validation(unittest.TestCase):
    def test_category_split_purges_shared_armies_files_and_scenarios(self):
        rows = [trial(i) for i in range(6)]
        for i, k in enumerate(("id", "lineup", "replay"), 2):
            rows[i][k] = rows[0][k]
        _, train, test = next(splits(rows))
        self.assertEqual(train, [5])
        self.assertEqual(test, [0, 1])

    def test_neural_and_linear_outputs_ignore_held_out_labels(self):
        rows = [dict(trial(i), order=np.array([i / 4])) for i in range(8)]
        models, folds = compare(rows)
        rows[0]["trade"] = 30
        rows[1]["trade"] = -50
        other, _ = compare(rows)
        self.assertEqual(len(folds), 4)
        self.assertIn("with_orders", models)
        for k, pred in models.items():
            np.testing.assert_array_equal(pred[:2], other[k][:2])

    def test_repetitions_do_not_dominate_score(self):
        np.testing.assert_equal(weights(["a", "a", "b"]), [0.25, 0.25, 0.5])
        rows = [
            dict(trial(i), id=str(i // 2), trade=1 if i < 2 else -1) for i in range(3)
        ]
        result = metrics(rows, {"test": np.ones(3)}, [0, 1, 2])["test"]
        self.assertEqual(result["direction"], 0.5)
        self.assertEqual(result["false_gain"], 0.5)
        self.assertEqual(result["balanced"], 0.5)

    def test_comparisons_reverse_sign_and_do_not_read_test_labels(self):
        rows = []
        for i in range(8):
            r = dict(
                trial(i),
                run="one",
                start=str(i),
                arm="baseline",
                order=np.array([0.0]),
                winner="win",
                trade=0.0,
            )
            rows += [
                r,
                dict(
                    r,
                    arm="candidate",
                    order=np.array([float(i + 1)]),
                    trade=(i + 1) * 0.01,
                    replay="test" + str(i),
                ),
            ]

        def rank():
            return matched(rows, {"with_orders": np.zeros(len(rows))})["ranking"][
                "details"
            ]

        old = rank()
        self.assertEqual(len(old), 8)
        rows[1]["trade"] = -0.3
        current = rank()
        self.assertAlmostEqual(old[0]["paired"], current[0]["paired"])
        rows[0]["arm"], rows[1]["arm"] = "candidate", "baseline"
        self.assertAlmostEqual(-old[0]["paired"], rank()[0]["paired"])
        rows[1]["order"] = rows[0]["order"]
        self.assertEqual(len(rank()), 7)

    def test_only_comparable_starts_are_paired(self):
        one = dict(trial(0), run="r", arm="baseline", start="a", winner="loss")
        two = dict(one, arm="candidate", trade=0.1)
        three = dict(two, start="b")
        p = matched([one, two, three], {"with_orders": np.array([0.2, 0.3, 0.1])})
        self.assertEqual(p["pairs"], 1)
        self.assertEqual(p["changed_same_result"], 1)
        self.assertEqual(p["calls"], 1)
        self.assertEqual(p["correct"], 1)


if __name__ == "__main__":
    unittest.main()
