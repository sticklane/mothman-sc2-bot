import unittest
from types import SimpleNamespace
from unittest.mock import patch

from duel_advisor import damage
from map_orders import HISTORY, order_history, records
from motion_opening import observations
from rally_drill import MEET, pull_point
from risk_drills import features, ranking, separate
from risk_pull import check, reloading, select
from risk_pull_results import exchange, score
from support_features import FIELDS, support
from support_risk import killed, mask
from support_training import paired


class SupportTest(unittest.TestCase):
    def test_ally_orders_and_rotation(self):
        def capture(v):
            origin = (0, 0)
            return dict(
                zip(
                    FIELDS,
                    support(
                        1,
                        "marine",
                        origin,
                        [
                            (1, "marine", origin),
                            (2, "marine", v(8)),
                            (3, "marine", v(13)),
                        ],
                        [("roach", v(-6))],
                        {2: ("attack", v(-12))},
                        {2: v(10)},
                    ),
                    strict=True,
                )
            )

        a = capture(lambda x: (x, 0))
        self.assertEqual(a, capture(lambda y: (0, -y)))
        self.assertEqual(a["closing_order"], 0.2)
        self.assertEqual(a["closing_motion"], 0.2)
        self.assertEqual(a["allies"], 0.2)
        self.assertEqual(a["withdrawing_order"], 0)
        self.assertEqual(a["withdrawing_motion"], 0)

    def test_shared_replay_and_drill_features(self):
        data = {
            "units": {
                1: [1, 0, "Nexus", 0, 0, None, []],
                2: [2, 0, "Hatchery", 100, 0, None, []],
                3: [1, 0, "Stalker", 40, 10, None, []],
                4: [2, 0, "Roach", 45, 10, None, []],
                5: [1, 0, "Stalker", 30, 10, None, []],
            },
            "positions": [(240, 3, 40, 10), (240, 4, 45, 10), (240, 5, 30, 10)],
        }

        def sample(future, history=False):
            orders = [
                (232, 1, [5], "attack", None, (42, 10)),
                (future, 1, [3], "hold", None, None),
                (future, 1, [5], "move", None, (12, 10)),
            ]
            return next(
                records(
                    data,
                    orders,
                    1,
                    340,
                    "PvZ",
                    with_motion=True,
                    spawn_only=True,
                    with_support=True,
                    with_history=history,
                )
            )[1]

        rows = observations(
            "PvZ",
            ((0.5, 0.5), (100.5, 0.5)),
            [(3, "stalker", (40, 10)), (5, "stalker", (30, 10))],
            [("roach", (45, 10))],
            previous={5: ("attack", (42, 10))},
            ally_history={},
        )
        self.assertEqual(sample(241, True)[-len(HISTORY) :], order_history([], 240))
        self.assertEqual(
            sample(240, True)[-len(HISTORY) :], order_history([(240, "hold", 1)], 240)
        )
        self.assertEqual(sample(241), rows[0][3])
        self.assertNotEqual(sample(239), rows[0][3])
        masked = mask(rows)[0][3]
        self.assertEqual(masked[:9], rows[0][3][:9])
        self.assertFalse(any(masked[9:]))

    def test_confirmed_casualty(self):
        self.assertTrue(killed(40, 130, 130))
        self.assertFalse(killed(40, 131, 131))
        self.assertFalse(killed(40, None, None))
        self.assertIsNone(killed(40, 80, None))
        self.assertIsNone(killed(40, 40, 40))

    def test_health_and_shields(self):
        def actor(shield):
            return SimpleNamespace(
                health=50, health_max=50, shield=shield, shield_max=50, unit_type=74
            )

        self.assertEqual(damage(actor(25), actor(50)), [0.25, 0.25])
        self.assertEqual(damage(actor(25), None), [0.25, None])
        self.assertEqual(features(0.5, [0.25, None]), [1, 0, 0.25, 0, 1])
        self.assertEqual(features(0.5, [0.25, 0]), [1, 0, 0.25, 0, 0])

    def test_rank_matches_only_inside_frame(self):
        result = ranking(
            {
                "a": [(0.2, True), (0.2, False)],
                "b": [(0.1, True), (0.05, False), (0.04, False)],
                "c": [(0.8, False)],
            }
        )
        self.assertEqual((result["groups"], result["pairs"], result["tied"]), (2, 3, 1))
        self.assertEqual(result["mean"], 0.75)

    def test_scenarios_stay_disjoint(self):
        a, b = {"scenario": "x"}, {"scenario": "y"}
        self.assertEqual(separate([a, b, a], [a]), [b])
        with self.assertRaises(ValueError):
            separate([a, a], [a])

    def test_paired_by_replay(self):
        rows = [("validation", game, (), (), "move") for game in ("a", "a", "b")]
        a, b = ("move",), ("attack",)
        result = paired(rows, [a, b, b], [b, a, a], ["order"])["order"]
        self.assertEqual(
            (result["better"], result["worse"], result["gained"]), (1, 0, 2)
        )

    def test_step_toward_meet(self):
        start = (MEET[0] + 3, MEET[1] + 4)
        self.assertEqual(pull_point(start, None), MEET)
        self.assertEqual(pull_point(start, 8), MEET)
        self.assertEqual(pull_point(MEET, 1), MEET)
        self.assertEqual(pull_point(start, 2.5), (MEET[0] + 1.5, MEET[1] + 2))
        with self.assertRaises(ValueError):
            pull_point(start, -1)

    def test_reloading_requires_damage(self):
        frames = {"1": [50, 5.5], "2": [70, 8], "3": [60, 12]}
        self.assertEqual(
            reloading(frames, {1: (0.5, 0.5), 2: (0, 0), 3: (0.4, 0)}), [3]
        )

    def test_reload_agreement(self):
        base = {
            "line": [1, 2],
            "frames": {
                "0": {"1": [50, 0], "2": [50, 0]},
                "16": {"1": [45, 9], "2": [30, 0]},
            },
        }
        with (
            patch("risk_pull.inputs", return_value=[(0, 0, [0, 0, 0, 0, True])] * 2),
            patch("risk_pull.risk", return_value=[0.1, 0.9]),
        ):
            c = select("PvZ", base, {}, {}, [0, 1, 0, 0, 0], on_reload=True)
        self.assertEqual((c["tick"], c["wounded"], c["risk"]), (16, 1, 1))

    def test_exchange_separates_fire_and_health(self):
        row = {
            "line": [1],
            "reserve": [2],
            "deaths": {"2": 8},
            "frames": {str(t): {"1": [40, 0]} for t in range(0, 92, 4)},
        }
        row["frames"]["0"] = {"1": [50, 4], "2": [20, 0]}
        row["frames"]["4"] = {"1": [39, 5], "2": [15, 1]}
        stats = exchange(row, 0, 1)
        self.assertEqual(
            stats,
            {
                "selected_drops": 11,
                "selected_shots": 1,
                "teammates_drops": 20,
                "teammates_shots": 1,
            },
        )
        row["deaths"].clear()
        with self.assertRaisesRegex(ValueError, "missing defender"):
            exchange(row, 0, 1)

    def test_exchange_excludes_deaths_before_pull(self):
        choice = {"tick": 20, "risk": 2, "wounded": 3}
        row = {
            "line": [1, 2, 3],
            "reserve": [4],
            "foes": [5, 6, 7],
            "deaths": {"1": 20, "2": 110, "3": 111, "5": 8, "6": 50, "7": 125},
        }
        with (
            patch("risk_pull_results.outcome", return_value={}),
            patch("risk_pull_results.exchange", return_value={}),
        ):
            stats = score(row, choice)
        self.assertEqual((stats["lost_90"], stats["kills_90"]), (1, 1))
        self.assertEqual((stats["risk_dead_90"], stats["wounded_dead_90"]), (1, 0))
        self.assertEqual(stats["wounded_dead"], 1)
        with self.assertRaisesRegex(ValueError, "short follow-up"):
            score(row, {**choice, "tick": 600})

    def test_disagreement_uses_current_frame(self):
        base = {
            "prefix": "a",
            "commands": [],
            "line": [1, 2],
            "frames": {
                str(t): {"1": [100 if not t else 80], "2": [100]}
                for t in range(0, 21, 4)
            },
        }
        with (
            patch("risk_pull.inputs", return_value=[(0, 0, [0, 0, 0, 0, True])] * 2),
            patch("risk_pull.risk", side_effect=[[0.8, 0.1], [0.2, 0.9]]),
        ):
            choice = select("PvZ", base, {}, {}, [0, 1, 0, 0, 0])
        self.assertEqual(
            (choice["tick"], choice["wounded"], choice["risk"]), (20, 1, 2)
        )
        with self.assertRaisesRegex(ValueError, "before pull"):
            check(base, {**base, "commands": [[12, []]]}, 20)
