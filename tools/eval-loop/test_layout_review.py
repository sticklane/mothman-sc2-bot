import unittest

from layout_drills import first_pair, layout_cohort, opening_pairs, timing_table
from layout_review import activity, attach, cards, placement


def scene():
    return {
        "names": ["Us", "Them"],
        "map": "Home LE",
        "build": 7,
        "year": 2026,
        "end": 200,
        "profiles": [
            {"match": "TvZ", "base": [10, 10], "opening": "Pool first"},
            {"match": "ZvT", "base": [90, 90], "opening": "Barracks first"},
        ],
        "buildings": [
            [0, 1, "CommandCenter", 10, 10, 0, None, 9],
            [1, 1, "SupplyDepot", 17, 10, 4, None, 5],
            [2, 1, "Barracks", 19, 10, 5, None, 6],
            [6, 1, "SupplyDepot", 22, 10, 8, None, 7],
            [12, 1, "Barracks", 19, 10, None, 19, 8],
            [25, 1, "CreepTumor", 12, 11, 26, None, 2],
        ],
        "positions": [
            [4, 2, "Zergling", 17, 11],
            [7, 2, "Drone", 18, 11],
            [11, 1, "SCV", 17, 11],
        ],
        "moves": [
            [6, 5, "SupplyDepotLowered"],
            [10, 6, "BarracksFlying"],
            [14, 5, "SupplyDepot"],
        ],
    }


class LayoutTests(unittest.TestCase):
    def test_timing_requires_the_verified_replay_side_and_actual_deployment(self):
        def entry(sha, side, split):
            return dict(placement(scene(), 1), sha=sha, side=side, split=split)

        def row(game, matched):
            return dict(game, context={"prefix": matched}, id="T-v-Z", book="TvZ")

        us = entry("local", 1, "drill")
        other = entry("a", 1, "validation")
        reference = entry("a", 2, "validation")
        proxy = entry("b", 1, "validation")
        proxy["locations"][1]["forward_proxy"] = True
        sides = [us, other, reference, proxy, entry("a", 2, "train")]
        verified = [row(other, False), row(reference, True), row(proxy, True)]
        result = list(
            opening_pairs(
                sides, [row(us, True), row(us, False)], verified, "validation"
            )
        )
        self.assertEqual(
            [(p["sha"], p["side"]) for p in result[0]["peers"]], [("a", 2)]
        )
        self.assertEqual(result[1]["peers"], [])
        self.assertIn("no comparison", list(timing_table(result))[-1])
        # A cancelled first site cannot be replaced by a later one.
        us["locations"][0]["completed"] = None
        self.assertIsNone(first_pair(us))

    def test_opening_intervals_preserve_race_specific_order(self):
        for match, anchor, producer, expected in [
            ("TvP", "SupplyDepot", "Barracks", 12),
            ("PvZ", "Pylon", "Gateway", 12),
            ("ZvZ", "Hatchery", "SpawningPool", 16),
        ]:
            game = placement(scene(), 1)
            game["matchup"] = match
            game.update(sha="a", side=1)
            a, b = game["locations"][:2]
            game["locations"] = [a, b]
            a.update(kind=anchor, tick=1, completed=5)
            b.update(kind=producer, tick=17, completed=20)
            self.assertEqual(first_pair(game)["interval"], expected)
            self.assertEqual(first_pair(game)["production"], 17)
        b["tick"] = 0
        self.assertEqual(first_pair(game)["interval"], -1)

    def test_geometry_keeps_the_split_but_allows_different_production_sequences(self):
        alternate = {"split": "validation", "sha": "a", "sides": [{"prefix": False}]}
        train = {"split": "train", "sha": "b"}
        refs = [alternate, train]
        self.assertEqual(layout_cohort(refs, [], "validation"), [alternate])
        with self.assertRaises(ValueError):
            layout_cohort(refs, [train], "validation")
        with self.assertRaises(ValueError):
            layout_cohort(refs + [alternate], [], "train")

    def test_tracker_faces_lift_and_depot_state(self):
        g = placement(scene(), 1)
        a, b, c, d = g["locations"]
        self.assertEqual(b["point"], (19.5, 10.5))
        self.assertEqual(a["faces"], 0)
        self.assertEqual(b["faces"], 1)
        self.assertTrue(c["chain"])
        self.assertEqual(d["n"], 2)
        self.assertEqual(b["until"], 10)
        self.assertEqual(d["faces"], 2)
        self.assertEqual(activity(g)[:5], [2, 1, 1, 2, 1])
        self.assertEqual(g["opening"], "Barracks first")
        self.assertEqual(g["against"], "Pool first")
        self.assertEqual(g["unknown"], {"CreepTumor": 1})

    def test_guard_requires_coincident_evidence(self):
        game = scene()
        game["buildings"] = [
            [1, 1, "Gateway", 10, 10, 2, None, 1],
            [1, 1, "Gateway", 14, 10, 2, None, 2],
        ]
        game["positions"] = [[5, 2, "Zergling", 13, 12], [6, 1, "Zealot", 12, 10]]
        self.assertEqual(activity(placement(game, 1))[-1], 0)
        game["positions"].append([6, 2, "Zergling", 13, 12])
        self.assertEqual(activity(placement(game, 1))[-1], 1)

    def test_comparison_never_crosses_race_split_or_replay(self):
        g = placement(scene(), 1)

        def side(key, split="train", matchup="TvZ", player=1):
            return {
                **placement(scene(), 1),
                "sha": key,
                "split": split,
                "matchup": matchup,
                "side": player,
            }

        trial = side("local", "ladder")
        trial.update(
            name="Mothman-X", id=1, key="1-1", outcome="WIN", time="2026", enemy="guest"
        )
        peers = [
            side("a"),
            side("b"),
            side("b", player=2),
            side("c", "validation"),
            side("d", matchup="TvP"),
        ]
        games = [trial, *peers]
        attach(games)
        self.assertEqual(len(trial["peers"]), 2)
        self.assertNotIn("pro", trial["locations"][0])
        extra = side("e")
        extra["locations"][1]["forward_proxy"] = True
        games.append(extra)
        attach(games)
        self.assertEqual(
            trial["locations"][0]["pro"]["distance"], g["locations"][0]["distance"]
        )
        self.assertNotIn("pro", trial["locations"][1])
        info = cards({"games": games, "requested": 1, "errors": []})
        self.assertEqual(info["games"][0]["sites"][0][-1], 3)
        self.assertEqual(info["games"][0]["them"], activity(g))
