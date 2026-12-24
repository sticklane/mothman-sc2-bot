import unittest

from role_orders import analyze, contact, geometry, role, target_class


class RoleOrdersTest(unittest.TestCase):
    def test_roles_and_targets(self):
        self.assertEqual(role({"zealot", "zergling"}), "melee")
        self.assertEqual(role({"marine", "roach"}), "ranged")
        self.assertEqual(role({"marine", "zealot"}), "mixed")
        self.assertIsNone(role({"zealot", "probe"}))
        self.assertEqual(target_class("probe", False), "worker")
        self.assertEqual(target_class("nexus", False), "structure")
        self.assertEqual(target_class("marine", False), "other_ground")
        self.assertEqual(target_class(None, False), "unknown")

    def test_same_live_selection_once_per_order(self):
        game = {
            "units": {
                i: [side, 0, name, 0, 0, death, []]
                for i, side, name, death in [
                    (1, 1, "Zealot", None),
                    (2, 1, "Zealot", None),
                    (3, 2, "Marine", None),
                    (4, 1, "Stalker", 90),
                ]
            },
            "events": [],
            "positions": [(t, i, i, 1) for t in (100, 120) for i in (1, 2, 3)],
        }
        acts = [
            (98, 1, [1, 2, 4], "move", None, (3, 1)),
            (110, 1, [2, 1], "attack", None, (3, 1)),
            (111, 1, [1], "other", None, None),
            (112, 1, [1, 2], "target", 3, None),
        ]
        rows = [r for r in analyze(game, acts) if r["sample"] == "order"]
        self.assertEqual([r["t"] for r in rows], [100, 120, 120])
        self.assertEqual([r["previous"] for r in rows], [None, "move", None])
        self.assertEqual(rows[0]["role"], "melee")
        self.assertEqual(rows[-1]["target_class"], "local_ground")

    def test_common_tags_and_wings(self):
        snap = {k: (1, "marine", int(abs(k) > 1) * 2, k) for k in [-3, -2, -1, 1, 2, 3]}
        before = {k: (1, "marine", -2, k / 2) for k in snap}
        r = geometry(snap, [(8, 0)], before, {1: snap[1]})
        self.assertEqual(r["approach"]["widening"], 3)
        self.assertEqual(r["wings"], 2)
        self.assertIsNone(r["follow"])

    def test_front_and_losses(self):
        snap = {
            1: (1, "zealot", 4, 0),
            2: (1, "zealot", 4, 2),
            3: (1, "stalker", 1, 0),
            4: (1, "stalker", 1, 2),
            5: (2, "marine", 8, 1),
        }
        (row,) = contact(
            100,
            snap,
            {},
            {},
            [(90, 9, 6, 1), (110, 1, 5, 0), (150, 5, 8, 1), (190, 2, 3, 0)],
        )
        self.assertEqual(row["front"], 3)
        self.assertEqual(
            [row[k] for k in ("prior_deaths_nearby", "own_losses", "enemy_losses")],
            [1, 1, 1],
        )
