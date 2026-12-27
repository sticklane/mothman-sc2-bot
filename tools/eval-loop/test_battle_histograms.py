import unittest

from battle_histograms import (
    battles,
    build,
    expansion_windows,
    home_comparison,
    local_orders,
    starting_armies,
)


class BattleCounts(unittest.TestCase):
    def setUp(self):
        self.a = [100, 1, "SCV", 10, 10, "Zergling", False]
        self.b = [104, 2, "Zergling", 10, 10, "Marine", False]
        self.c = [110, 1, "Marine", 40, 10, "Zergling", False]

    def test_each_paid_loss_has_one_group_and_the_clock_is_half_open(self):
        free = [100, 1, "Broodling", 10, 10, "Marine", False]
        late = [772, *self.a[1:]]
        self.assertEqual(
            battles([late, self.a, free, self.b, self.c]),
            [[self.a, self.b], [self.c], [late]],
        )

    def test_point_order_attributed_once_without_guessing_self_casts(self):
        orders = [
            {"point": pt, "ability": name, "loop": tick}
            for pt, name, tick in [
                ([24, 10], "Blink", 101),
                ([24, 10], "Blink", 102),
                (None, "Stimpack", 104),
                ([10, 10], "Scan", 800),
            ]
        ]
        self.assertEqual(local_orders([[self.a], [self.c]], orders), [{"Blink"}, set()])

    def test_map_army_uses_prior_state_and_handles_morphs(self):
        changes = [[1, 1, "Roach", 1], [100, 1, "Roach", -1], [106, 1, "Ravager", 1]]
        states = list(starting_armies(changes, [[self.a], [self.c]]))
        self.assertEqual(states[0][1], {"Roach": 1})
        self.assertEqual(states[1][1], {"Ravager": 1})

    def test_perspectives_mirror_trade_and_missing_orders_do_not_count_as_zero(self):
        game = {
            "cohort": "pro",
            "sha": "x",
            "replay": "x",
            "map": "site",
            "patch": "5",
            "start": 0,
            "end": 1000,
            "kills": [self.a, self.b, self.c],
            "changes": [],
            "halls": [],
            "players": [{"side": 1}, {"side": 2}],
        }
        left, right = build([game], {})
        self.assertIsNone(left["orders"])
        self.assertEqual([b[2] for b in left["rows"]], [-25, -50])
        self.assertEqual([b[2] for b in right["rows"]], [25, 50])
        self.assertEqual(left["rows"][0][3:6], [1, 0, 2])
        self.assertEqual(right["rows"][0][3:6], [0, 1, 2])
        self.assertEqual(left["rows"][0][10], 1)

    def test_matched_home_rates_require_five_independent_replays(self):
        def home(region, net):
            return [50, region, net, 0, 0, 1, [], [], {"Viking": 1, "Lurker": 1}]

        main = home("Home main", -500)
        natural = home("Home expansion", 300)
        games = [
            {"cohort": "pro", "match": "TvZ", "sha": k, "rows": [main, natural]}
            for k in range(4)
        ]
        games.extend(
            [
                {
                    "cohort": "pro",
                    "match": "TvZ",
                    "sha": 4,
                    "rows": [home("Home main", 0)],
                },
                {"cohort": "ladder", "match": "TvZ", "sha": 5, "rows": [main, natural]},
            ]
        )
        self.assertEqual(
            next(iter(home_comparison(games[:4] + games[:4] + games[-1:])))["covered"],
            0,
        )
        result = next(iter(home_comparison(games)))
        self.assertEqual(result["covered"], 1)
        self.assertEqual(result["covered_rust_rate"], 1.0)
        self.assertEqual(result["weighted_pro_rate"], 0.8)

    def test_expansion_index_uses_contact_coordinates_and_marks_unknown_commands(self):
        battle = [
            224,
            "Home expansion",
            200,
            1,
            0,
            3,
            ["SCV"],
            ["Oracle"],
            {},
            [],
            1,
            40,
            30,
        ]
        p = {
            "match": "TvP",
            "cohort": "pro",
            "sha": "sha",
            "id": "id",
            "patch": "5",
            "name": "A",
            "side": 2,
            "result": "win",
            "orders": None,
            "rows": [battle, [100, "Field"]],
        }
        (record,) = expansion_windows([p])
        self.assertEqual((record["seconds"], record["x"], record["y"]), (10, 40, 30))
        self.assertEqual(record["nearby_orders"], "unknown")
        self.assertEqual(record["net"], 200)
