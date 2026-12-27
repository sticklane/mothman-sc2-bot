import unittest

from layout_drills import first_pair, layout_cohort, opening_pairs, timing_table
from layout_review import activity, attach, cards, opening_timing, placement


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
    def test_live_timing_separates_exact_benchmarks_from_spatial_peers(self):
        def replay(sha, *, split="train", side=1, delay=0):
            game = scene()
            game["end"] = 700
            game["buildings"] = [
                [0, 1, "CommandCenter", 10, 10, 0, None, 9],
                [1, 1, "SupplyDepot", 17, 10, 4, None, 5],
                [10 + delay, 1, "Barracks", 19, 10, 25 + delay, None, 6],
                [50, 1, "Barracks", 24, 10, 80, None, 10],
                [90, 1, "SupplyDepot", 22, 10, 110, None, 7],
                [110, 1, "Refinery", 14, 13, 150, None, 11],
                [160, 1, "Barracks", 26, 10, 190, None, 12],
            ]
            return dict(
                placement(game, 1),
                sha=sha,
                split=split,
                side=side,
                name="Mothman-XR",
                id=1,
                key="1-1",
                outcome="WIN",
                time="2026",
                enemy="Other",
            )

        local = replay("local", split="ladder")
        other_plan = replay("other-plan")
        other_plan["locations"][2]["kind"] = "Factory"
        other_plan["locations"][2]["tick"] = 2
        different_future = replay("future")
        different_future["locations"][2]["kind"] = "Factory"
        other_stage = replay("other-stage")
        other_stage["locations"][5]["tick"] = 2
        other_site = replay("other-site")
        other_site["locations"][1]["lateral"] += 6
        other_role = replay("other-role")
        other_role["locations"][1]["base"] = (22.5, 27.5)
        unknown = replay("unknown-opponent")
        unknown["against"] = "Unknown"
        simultaneous = replay("simultaneous")
        simultaneous["locations"][4]["tick"] = simultaneous["locations"][1]["tick"]
        matchup = replay("other-matchup")
        matchup["matchup"] = "TvP"
        incomplete = replay("incomplete")
        incomplete["locations"][1]["completed"] = None
        sparse = replay("sparse", split="ladder")
        sparse["locations"][2]["kind"] = "Factory"
        sparse["locations"][2]["tick"] = 2
        mixed = replay("mixed", split="ladder")
        mixed["against"] = "Unknown"
        games = [
            local,
            sparse,
            mixed,
            replay("a", delay=5),
            replay("a", side=2),
            replay("b"),
            replay("c"),
            replay("held-out", split="validation"),
            other_plan,
            different_future,
            other_stage,
            other_site,
            other_role,
            unknown,
            simultaneous,
            matchup,
            incomplete,
        ]
        attach(games)
        timing = local["timing"]
        self.assertEqual(timing["stages"], (0, 1))
        self.assertEqual(timing["interval"], 6)
        self.assertEqual(
            [(p["sha"], p["side"], p["interval"]) for p in timing["peers"]],
            [("a", 1, 11), ("b", 1, 6), ("c", 1, 6), ("future", 1, 6)],
        )
        self.assertIn("pro", local["locations"][1])
        self.assertEqual([p["sha"] for p in sparse["timing"]["peers"]], ["other-plan"])
        self.assertEqual(local["timing_status"], "matched")
        self.assertEqual(sparse["timing_status"], "sparse")
        self.assertEqual(mixed["timing_status"], "matched_mixed")
        self.assertEqual(mixed["timing"]["same_opponent_peers"], 0)
        self.assertIn("unknown-opponent", [p["sha"] for p in mixed["timing"]["peers"]])
        self.assertIsNone(opening_timing(incomplete))
        payload = cards({"games": games, "requested": 3, "errors": []})
        self.assertEqual(payload["games"][0]["matchup"], "TvZ")
        self.assertEqual(payload["games"][0]["timing"], timing)
        self.assertEqual(payload["games"][1]["timing_status"], "sparse")

    def test_live_timing_uses_hatchery_start_even_if_pool_started_first(self):
        game = placement(scene(), 1)
        game["matchup"] = "ZvT"
        pool, hatchery = game["locations"][:2]
        pool.update(kind="SpawningPool", tick=3, completed=20)
        hatchery.update(kind="Hatchery", tick=7, completed=25)
        timing = opening_timing(game)
        self.assertEqual(timing["anchor"], 7)
        self.assertEqual(timing["production"], 3)
        self.assertEqual(timing["interval"], -4)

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
