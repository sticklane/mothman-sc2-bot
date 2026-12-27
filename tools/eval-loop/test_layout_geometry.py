import unittest

from layout_geometry import home_geometry

WIDTHS = {"Gateway": 3, "Pylon": 2, "SupplyDepot": 2, "Nexus": 5}


def site(kind, x, y, done=10, until=100, forward=False):
    return {
        "kind": kind,
        "point": [x, y],
        "tick": 1,
        "completed": done,
        "until": until,
        "forward_proxy": forward,
    }


def geometry(*sites, depots=(), through=100, end=100):
    return home_geometry(
        {"locations": sites, "depots": depots, "end": end}, WIDTHS, through
    )


class LayoutGeometryTests(unittest.TestCase):
    def test_needs_simultaneous_completed_home_non_hall_sites(self):
        result = geometry(
            site("Gateway", 4.5, 4.5, until=20),
            site("Pylon", 7, 5, done=20),
            site("Pylon", 9, 5, done=None),
            site("Pylon", 9, 5, forward=True),
            site("Nexus", 12.5, 5.5),
            site("Unknown", 12, 7),
        )
        self.assertTrue(all(value is None for value in result.values()))

    def test_touching_connected_chain_needs_three_coexisting_footprints(self):
        a = site("Gateway", 4.5, 4.5, until=30)
        b = site("Pylon", 7, 5)
        c = site("Pylon", 9, 5, done=25)
        result = geometry(a, b, c)
        self.assertTrue(result["touching_pair"])
        self.assertEqual(
            result["contacts"], {"Gateway + Pylon": 10, "Pylon + Pylon": 25}
        )
        self.assertTrue(result["chain"])
        self.assertFalse(result["one_tile_gap"])
        c["completed"] = 30
        self.assertFalse(geometry(a, b, c)["chain"])

    def test_only_face_contact_and_one_tile_gap(self):
        a = site("Pylon", 4, 4)
        diagonal = site("Pylon", 6, 6)
        result = geometry(a, diagonal)
        self.assertFalse(result["touching_pair"])
        self.assertFalse(result["one_tile_gap"])
        gap_site = site("Pylon", 7, 4, done=21)
        self.assertIsNone(geometry(a, gap_site, through=20)["one_tile_gap"])
        self.assertTrue(geometry(a, gap_site, through=21)["one_tile_gap"])

    def test_first_lower_adjacency_is_a_time_specific_observation(self):
        base_depot = site("SupplyDepot", 4, 4)
        adjacent = site("Pylon", 6, 4, done=20)
        passing = {"point": [4, 4], "done": 10, "end": 100, "switches": [[20, True]]}
        self.assertTrue(
            geometry(base_depot, adjacent, depots=[passing])["first_lower_adjacent"]
        )
        passing["switches"] = [[19, True], [20, False], [24, True]]
        self.assertFalse(
            geometry(base_depot, adjacent, depots=[passing])["first_lower_adjacent"]
        )
        passing["switches"] = []
        self.assertFalse(geometry(base_depot, depots=[passing])["first_lower_adjacent"])
        self.assertIsNone(geometry(adjacent)["first_lower_adjacent"])

    def test_lowering_uses_home_lifetime_and_keeps_structural_footprint(self):
        depot = site("SupplyDepot", 4, 4)
        lifted = site("Gateway", 6.5, 4.5, until=25)
        switch = {"point": [4, 4], "done": 10, "end": 100, "switches": [[25, True]]}
        result = geometry(depot, lifted, depots=[switch])
        self.assertTrue(result["touching_pair"])
        self.assertFalse(result["first_lower_adjacent"])
        depot["forward_proxy"] = True
        self.assertIsNone(
            geometry(depot, lifted, depots=[switch])["first_lower_adjacent"]
        )
