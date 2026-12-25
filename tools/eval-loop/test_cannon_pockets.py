"""Synthetic regressions for three-Pylon pocket proofs."""

import unittest

from cannon_pockets import flood, footprint, pockets, stand_cells


def cell(position):
    return tuple(int(2 * coordinate) for coordinate in position)


class CannonPocketTest(unittest.TestCase):
    def setUp(self):
        self.ground = {(x, y) for x in range(62) for y in range(62)} - footprint(
            (15.5, 15.5), 2.5, 2.5
        )
        self.outside = {p for p in self.ground if 0 in p or 61 in p}
        self.cannon = (12, 15)
        self.pylons = {(8, 14), (11, 11), (11, 17)}

    def test_three_pylons_are_necessary_and_builder_can_escape(self):
        found = pockets(
            self.ground, self.outside, self.pylons | {self.cannon}, [self.cannon], 1
        )
        self.assertEqual(len(found), 1)
        plan = found[0]
        self.assertEqual({tuple(p["pylon"]) for p in plan["pylons"]}, self.pylons)
        self.assertEqual(len(plan["necessity"]), 3)
        for proof in plan["necessity"]:
            self.assertIn(cell(proof["leak"][0]), self.outside)
            removed = proof["removed_pylon"]
            blocked = footprint(self.cannon)
            for pylon in self.pylons - {removed}:
                blocked |= footprint(pylon)
            self.assertTrue(all(cell(point) not in blocked for point in proof["leak"]))
        ground = self.ground
        prior = None
        for step in plan["pylons"]:
            walk = [cell(pos) for pos in step["approach"]]
            self.assertTrue(set(walk) <= ground)
            if prior is not None:
                self.assertEqual(walk[0], prior)
            ground = ground - footprint(step["pylon"])
            prior = cell(step["stand"])
            self.assertIn(prior, ground)
            self.assertEqual(prior, walk[-1])
        ground -= footprint(self.cannon)
        ring = stand_cells(ground, self.cannon, 0.875)
        _, leak = flood(ring, ground, self.outside)
        self.assertIsNone(leak)
        self.assertNotIn(cell(plan["cannon_stand"]), self.outside)
        self.assertIn(cell(plan["release_after_cancel_last"][-1]), self.outside)

    def test_a_two_pylon_candidate_does_not_qualify(self):
        centers = self.pylons - {(11, 11)} | {self.cannon}
        self.assertEqual(
            pockets(self.ground, self.outside, centers, [self.cannon], 1), []
        )

    def test_four_neighbors_do_not_cross_a_diagonal_only_gap(self):
        allowed = {(0, 0), (1, 1), (2, 2)}
        walked, reached = flood({(0, 0)}, allowed, {(2, 2)})
        self.assertEqual(walked, {(0, 0): None})
        self.assertIsNone(reached)


if __name__ == "__main__":
    unittest.main()
