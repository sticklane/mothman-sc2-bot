"""Describe the force that actually deployed on each side."""

from unittest import TestCase

from film_copy import describe


class FilmCopyTests(TestCase):
    def test_scout_faces_the_queen_and_her_zerglings(self):
        row = dict(
            name="sc2-pair-20fdba22e5c7-5040-2-70254596-79429633",
            p1={"zergling": 1},
            p2={"zergling": 3, "queen": 1},
            category="regression",
            fronts=[],
            description="",
        )
        review = describe(row, {})
        self.assertEqual(review["title"], "Escape with one Zergling")
        self.assertIn("3 Zerglings, 1 Queen", review["summary"])
        self.assertIn("source replay", review["summary"])

    def test_scout_objective_does_not_replace_other_drills(self):
        row = dict(
            name="other",
            p1={"siege-tank": 1},
            p2={"marine": 6, "marauder": 2},
            category="regression",
            fronts=[],
            description="",
        )
        review = describe(row, {})
        self.assertNotIn("Escape", review["title"])
        self.assertIn("2 Marauders", review["title"])
