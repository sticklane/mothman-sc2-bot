import unittest

from maxout_cohorts import opening_matches


def side(buildings, supply, supply_tick, *, reaper=None):
    return {
        "builds": [(tick, name) for tick, name in buildings],
        "births": [] if reaper is None else [(reaper, "Reaper")],
        "stats": [(supply_tick, supply), (6720, 60)],
    }


class CohortTest(unittest.TestCase):
    def test_protoss_prefix_includes_first_tech_choice(self):
        opening = [
            (0, "Nexus"),
            (832, "Gateway"),
            (1080, "Assimilator"),
            (1800, "Nexus"),
            (2100, "CyberneticsCore"),
        ]
        stargate = side(opening + [(3350, "Stargate")], 19, 1800)
        twilight = side(opening + [(3350, "TwilightCouncil")], 19, 1800)
        self.assertTrue(opening_matches("PvZ", stargate))
        self.assertTrue(opening_matches("PvT", twilight))
        self.assertFalse(opening_matches("PvT", stargate))
        self.assertFalse(opening_matches("PvZ", twilight))
        self.assertFalse(opening_matches("PvP", stargate))
        opening.insert(3, (1350, "Gateway"))
        self.assertTrue(
            opening_matches(
                "PvP",
                side(
                    opening[:4]
                    + [
                        (2100, "CyberneticsCore"),
                        (2280, "Nexus"),
                    ],
                    22,
                    2280,
                ),
            )
        )

    def test_terran_prefix_uses_reaper_expand_and_second_gas(self):
        opening = [
            (0, "CommandCenter"),
            (840, "Barracks"),
            (1010, "Refinery"),
            (2100, "CommandCenter"),
            (2700, "Factory"),
        ]
        expand = side(opening, 20, 2100, reaper=1980)
        self.assertTrue(opening_matches("TvP", expand))
        self.assertTrue(opening_matches("TvZ", expand))
        self.assertFalse(opening_matches("TvT", expand))
        expand["builds"].append((2900, "Refinery"))
        self.assertTrue(opening_matches("TvT", expand))
        expand["births"].clear()
        self.assertFalse(opening_matches("TvT", expand))

    def test_zerg_prefix(self):
        opening = side(
            [
                (0, "Hatchery"),
                (1040, "Hatchery"),
                (1220, "Extractor"),
                (1600, "SpawningPool"),
            ],
            16,
            1060,
        )
        opening["stats"].insert(1, (1600, 17))
        bane = {**opening, "builds": opening["builds"] + [(3800, "BanelingNest")]}
        self.assertTrue(opening_matches("ZvT", opening))
        self.assertTrue(opening_matches("ZvP", opening))
        self.assertTrue(opening_matches("ZvZ", bane))
        self.assertFalse(opening_matches("ZvZ", opening))
