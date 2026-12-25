import unittest
from collections import Counter
from unittest.mock import patch

from local_comparison import (
    Comparisons,
    distance,
    estimate,
    event,
    inventory,
    key,
    opening_at,
    worker_intervals,
    worker_killers,
)
from situations import WINDOW
from validate_local_comparison import construction_error


def contact():
    return {
        "role": "defend",
        "site": "expansion",
        "hit": 1,
        "threat": "Stalker",
        "sample": [{}, {}],
        "static": [],
        "front": [],
        "parallel": [0, 1, 0],
        "losses": [[[100, "SCV", 0, 0, "Stalker"]], []],
    }


class LocalComparison(unittest.TestCase):
    def test_event_requires_exact_tick_and_direction_even_without_positions(self):
        c = contact()
        self.assertEqual(event(c, 100), ((0, "Stalker", "SCV"),))
        self.assertIsNone(key("TvP", 99, c))
        self.assertEqual(key("TvP", 100, c), key("TvP", 100, dict(c, site="main")))
        self.assertNotEqual(
            key("TvP", 100, c), key("TvP", 100, dict(c, losses=c["losses"][::-1]))
        )
        self.assertNotEqual(
            key("TvP", 100, c), key("TvP", 100, dict(c, site="fallen base"))
        )
        self.assertNotEqual(key("TvP", 100, c), key("TvT", 100, c))
        self.assertGreater(distance(100, c, 100, dict(c, site="main")), 0)
        self.assertIsNone(distance(100, c, 100, dict(c, static=["Bunker"])))
        self.assertIsNone(distance(100, c, 100, dict(c, sample=[{}, {"Stalker": 10}])))

    def test_duplicate_views_and_self_never_inflate_a_comparison(self):
        m = Comparisons()
        g = {"bases": {"1": ["T"], "2": ["P"]}, "build": 42, "year": 2025}
        c = contact()
        for name, n in (("self", 99), ("a", 3), ("b", 2), ("c", 1)):
            with patch(
                "local_comparison.observations",
                return_value=[(1, 100, c, {"worker": [n, 0]})] * 2,
            ):
                m.add(name, g)
            found = m.find("self", "TvP", 100, c)
            if name == "self":
                self.assertIsNone(found)
            elif name != "c":
                self.assertIsNone(found["median"])
                self.assertIsNone(found["estimate"])
        self.assertEqual(found["available"], 3)
        self.assertEqual(found["median"], 2)
        self.assertEqual(found["values"], [3, 2, 1])
        self.assertEqual(found["prior"], 1)
        self.assertAlmostEqual(estimate("defend", [0, 1, 0, 1], 0.25), 4 / 12)

    def test_build_paths_and_observed_prefix(self):
        b = [
            [0, 1, "Nexus", 0, 0, 0, None],
            [20, 1, "Pylon", 1, 1, 150, None],
            [99, 1, "Gateway", 2, 2, 120, 100],
            [110, 1, "Forge", 0, 0, 120, None],
            [5, 2, "Barracks", 0, 0, 10, None],
        ]
        g = {"buildings": b}
        self.assertEqual(
            inventory(g, 1, 100), {"Nexus": 1, "Pylon": 1, "pending Pylon": 1}
        )
        with patch(
            "local_comparison.profile", return_value={"opening": "Unknown"}
        ) as read:
            opening_at(g, 1, 100)
            for args, _ in read.call_args_list:
                self.assertTrue(all(row[0] <= 100 for row in args[0]["buildings"]))
        c = {
            "role": "economy",
            "opening": ["Gateway first", "Pool by 0:30"],
            "ready": 1,
            "bases": 1,
            "stock": {},
            "workers": 2,
            "parallel": [0, 0, 0],
            "lost": 0,
        }
        d = dict(c, opening=["Nexus first", "Pool by 0:30"])
        self.assertEqual(key("PvZ", 100, c), key("PvZ", 100, d))
        self.assertNotEqual(
            key("PvZ", 100, c),
            key("PvZ", 100, dict(c, opening=["Gateway first", "Hatchery first"])),
        )
        self.assertIsNone(distance(WINDOW, c, 2 * WINDOW, d))
        self.assertGreater(distance(WINDOW, c, WINDOW, d), 0)
        self.assertGreater(distance(WINDOW, c, WINDOW, dict(c, stock={"Pylon": 1})), 0)
        self.assertAlmostEqual(
            construction_error(Counter({"Pylon": 1}), 2, {"Forge"}), 1.25
        )

    @staticmethod
    def add(model, name, t, c, build=1):
        g = {"bases": {"1": ["T"], "2": ["P"]}, "build": build}
        outcome = {
            "worker": [1, 0],
            "workers": 2,
            "starts": [["Factory" if build == 1 else "Starport"]],
        }
        with patch("local_comparison.observations", return_value=[(1, t, c, outcome)]):
            model.add(name, g)

    def test_only_widen_sparse_contacts_without_changing_interaction(self):
        model = Comparisons()
        c = contact()
        partial = dict(c, sample=[{}, {"Stalker": 5}])
        for ref, ctx in [
            ("partial", partial),
            ("one", c),
            ("two", c),
            ("missing", dict(c, sample=[{}, {"Stalker": 10}])),
            ("reverse", dict(c, losses=c["losses"][::-1])),
            ("fortified", dict(c, static=["Bunker"])),
            ("other", dict(c, losses=[[[100, "SCV", 0, 0, "Zealot"]], []])),
        ]:
            self.add(model, ref, 100, ctx)
        result = model.find("new", "TvP", 100, c, 2)
        self.assertEqual((result["close"], result["available"]), (2, 3))
        self.assertTrue(result["cross_build"])
        self.assertEqual([p["sha"] for p in result["peers"] if p["wider"]], ["partial"])
        self.assertIsNone(model.find("partial", "TvP", 100, c)["median"])
        self.add(model, "three", 100, c)
        self.assertEqual(model.find("new", "TvP", 100, c)["available"], 3)

    def test_wider_search_keeps_clock_and_composition_limits(self):
        c = dict(contact(), sample=[{"Marine": 4}, {"Stalker": 2}])
        t = 10 * WINDOW
        for n, allowed in [(6, True), (7, False)]:
            other = dict(c, sample=[{"Marine": 4}, {"Stalker": n}])
            self.assertEqual(distance(t, c, t, other, wider=True) is not None, allowed)
        other = dict(c, sample=[{"Marauder": 4}, {"Stalker": 2}])
        self.assertIsNone(distance(t, c, t, other, wider=True))
        self.assertIsNone(distance(t, c, 23 * WINDOW, c, wider=True))
        self.assertIsNone(distance(WINDOW, c, 4 * WINDOW, c, wider=True))

    def test_converged_economies_preserve_rush_response_and_base_status(self):
        model = Comparisons()
        c = {
            "role": "economy",
            "site": "global",
            "opening": ["Terran expansion", "Gateway first"],
            "bases": 2,
            "ready": 2,
            "stock": {"Barracks": 2},
            "workers": 3,
            "parallel": [0, 0, 0],
            "lost": 0,
        }
        for t in (4 * WINDOW, 8 * WINDOW, 15 * WINDOW):
            self.add(
                model,
                "factory",
                t,
                dict(c, opening=["Factory before expansion", "Gateway first"]),
            )
            self.add(
                model,
                "rush",
                t,
                dict(c, opening=["Multiple early Barracks", "Gateway first"]),
            )
            for name, changes in [
                ("base", {"ready": 1}),
                ("loss", {"lost": 1}),
                ("fight", {"parallel": [1, 0, 0]}),
                ("tech", {"stock": {"Factory": 4, "Starport": 4, "Armory": 2}}),
            ]:
                self.add(
                    model,
                    name,
                    t,
                    dict(
                        c,
                        opening=["Factory before expansion", "Gateway first"],
                        **changes,
                    ),
                )
        self.assertIsNone(model.find("new", "TvP", 4 * WINDOW, c))
        mid = model.find("new", "TvP", 8 * WINDOW, c)
        self.assertEqual([r["sha"] for r in mid["peers"]], ["factory"])
        self.assertIsNone(mid["estimate"])
        self.assertEqual(model.find("new", "TvP", 15 * WINDOW, c)["available"], 2)
        for n in range(3):
            for build in (1, 2):
                self.add(model, f"{build}-{n}", 8 * WINDOW, c, build)
        result = model.find("new", "TvP", 8 * WINDOW, c, 1)
        self.assertFalse(result["cross_build"])
        self.assertEqual([r["build"] for r in result["peers"]], [1, 1, 1])
        self.assertEqual(result["construction"], {"Factory": 1})

    def test_worker_intervals_exclude_contact_and_count_boundary_once(self):
        y = {
            "workerHits": [
                [[t, "Marine"] for t in [0, 1, 224, 225, 448, 449, 672, 673]],
                [],
            ]
        }
        self.assertEqual(worker_intervals("defend", y), [2, 2, 2])
        self.assertEqual(worker_intervals("raid", y), [0, 0, 0])
        self.assertIsNone(worker_intervals("raid", {}))
        self.assertEqual(worker_intervals("raid", {"worker": [1, 0]}), [0, 0, 0])
        self.assertIsNone(worker_intervals("defend", {"worker": [1, 0]}))

    def test_followup_credit_uses_the_target_side(self):
        y = {"workerHits": [[[1, "Marine"], [2, "Marine"]], [[3, "Roach"]]]}
        self.assertEqual(worker_killers("defend", y), {"Marine": 2})
        self.assertEqual(worker_killers("raid", y), {"Roach": 1})
        self.assertEqual(worker_killers("field", y), {})
        self.assertEqual(worker_killers("defend", {}), {})

    def test_situational_contact_keeps_the_deciding_pair(self):
        model = Comparisons()
        t = 14 * WINDOW
        c = dict(
            contact(),
            losses=[[[t, "SCV", 0, 0, "Stalker"]], []],
            sample=[{"Marine": 4}, {"Stalker": 2}],
        )
        for name in ("one", "two"):
            self.add(model, name, t, c)
        other = dict(c, sample=[{"Marauder": 3}, {"Stalker": 8}])
        for name, changes in [
            ("same hit", {}),
            ("fort", {"static": ["Bunker"]}),
            ("opposite", {"losses": c["losses"][::-1]}),
            ("different", {"losses": [[[t, "SCV", 0, 0, "Zealot"]], []]}),
            ("overwhelming", {"sample": [{"Marine": 3}, {"Stalker": 13}]}),
            ("fallen", {"site": "fallen base"}),
        ]:
            self.add(model, name, t, dict(other, **changes))
        found = model.find("self", "TvP", t, c, 2)
        self.assertEqual(
            (found["close"], found["situational"], found["available"]), (2, 1, 3)
        )
        self.assertEqual(found["peers"][-1]["sha"], "same hit")
        self.assertTrue(found["peers"][-1]["situational"])
        self.assertIsNone(model.find("same hit", "TvP", t, c, 2)["estimate"])
        self.add(model, "three", t, c)
        self.assertEqual(model.find("self", "TvP", t, c, 2)["situational"], 0)

    def test_situational_economy_allows_a_later_expansion_after_the_opening(self):
        c = {
            "role": "economy",
            "opening": ["Terran expansion", "Gateway first"],
            "site": "global",
            "ready": 2,
            "bases": 2,
            "stock": {"Barracks": 2, "CommandCenter": 2},
            "workers": 3,
            "lost": 0,
            "parallel": [0, 0, 0],
        }
        other = dict(
            c,
            bases=3,
            stock=dict(c["stock"], CommandCenter=3, **{"pending CommandCenter": 1}),
        )
        model = Comparisons()
        t = 16 * WINDOW
        for n in range(3):
            self.add(model, str(n), t - 3 * WINDOW, other)
            self.add(model, str(n), 5 * WINDOW, other)
        for name, changes in [
            ("pressure", {"parallel": [1, 0, 0]}),
            ("died", {"lost": 2}),
            ("capacity", {"ready": 3}),
            ("stalled", {"workers": 10}),
            ("tech", {"stock": {"Factory": 3, "Starport": 3}}),
        ]:
            self.add(model, name, t - 3 * WINDOW, dict(other, **changes))
        self.assertIsNone(model.find("self", "TvP", 5 * WINDOW, c, 2))
        found = model.find("self", "TvP", t, c, 2)
        self.assertEqual((found["available"], found["situational"]), (3, 3))
        self.assertTrue(found["cross_build"])
        self.assertEqual(found["peers"][0]["stock_difference"], 2)
        self.assertIsNone(found["construction"])
        for n in range(3):
            self.add(model, "same" + str(n), t, c, 2)
        found = model.find("self", "TvP", t, c, 2)
        self.assertFalse(found["cross_build"])
        self.assertEqual(found["construction"], {"Starport": 1})
