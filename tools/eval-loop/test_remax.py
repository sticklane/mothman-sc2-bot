"""Regression checks for replay recovery, composition, and reporting."""

import unittest
from collections import Counter

import remax
from remax_report import cohort, recovery, stock


def event(kind, tick, name, tag=1, recycle=0, **fields):
    return {
        "_event": "NNet.Replay.Tracker." + kind,
        "_gameloop": tick,
        "m_unitTagIndex": tag,
        "m_unitTagRecycle": recycle,
        "m_unitTypeName": name,
        "m_controlPlayerId": 1,
        **fields,
    }


class InventoryTest(unittest.TestCase):
    def test_completed_stock_mode_changes_and_recycled_ids(self):
        snapshots, _ = remax.inventory(
            [
                event("SUnitInitEvent", 22, "Ultralisk"),
                event("SUnitDoneEvent", 44, "Ultralisk"),
                event("SUnitTypeChangeEvent", 66, "UltraliskBurrowed"),
                event("SUnitDiedEvent", 88, "UltraliskBurrowed"),
                event(
                    "SUnitBornEvent",
                    110,
                    "Carrier",
                    recycle=1,
                    m_creatorAbilityName="HallucinationCarrier",
                ),
            ]
        )
        self.assertEqual(snapshots[1][0], (0, {}))
        self.assertEqual(
            [stock for _, stock in snapshots[1]], [{}, {"Ultralisk": 1}, {}]
        )

    def test_lurker_only_counts_after_upgrade(self):
        snapshots, _ = remax.inventory(
            [
                event("SUnitBornEvent", 22, "LurkerMP"),
                {
                    "_event": "NNet.Replay.Tracker.SUpgradeEvent",
                    "_gameloop": 44,
                    "m_playerId": 1,
                    "m_upgradeTypeName": "LurkerRange",
                },
            ]
        )
        self.assertEqual([stock for _, stock in snapshots[1]], [{}, {"LurkerMP": 1}])


class PerspectiveTest(unittest.TestCase):
    def test_recovery_never_uses_the_next_fight(self):
        def frame(t, army, supply):
            return t, 50, army, 700, 300, supply, 200, 0, {"training": 0, "rate": 0}

        stats = [
            frame(95, 5000, 200),
            frame(110, 2900, 170),
            frame(140, 5000, 185),
            frame(170, 5200, 200),
        ]
        fight = (
            [(100, True, "Roach", "Thor"), (108, False, "Thor", "Roach")],
            Counter({1: 2200, 2: 1200}),
        )
        tech = {1: [(0, {})], 2: [(0, {}), (90, {"Thor": 3})]}
        row = remax.perspective(stats, fight, 1, tech, 165)
        self.assertEqual(row["contact"], ["Thor"])
        self.assertEqual(row["army_s"], 32)
        self.assertIsNone(row["remax_s"])
        self.assertEqual(row["stopped_by"], "next_fight")
        self.assertNotIn("60", row)


class ReportTest(unittest.TestCase):
    def test_older_period_is_exact_and_rust_is_independent_of_year(self):
        self.assertEqual(cohort({"source": "older", "year": 2024}), "Pro 2024")
        self.assertIsNone(cohort({"source": "older", "year": 2023}))
        self.assertEqual(cohort({"source": "rush", "year": 2024}), "Rust rush")

    def test_censoring_is_distinct_from_observed_nonrecovery(self):
        row = {"after": {"supply": 180}, "follow_s": 20, "previous_max": True}
        rows = [
            {**row, "remax_s": 10, "stopped_by": "next_fight"},
            {**row, "stopped_by": "next_fight"},
            {**row, "stopped_by": "game_end"},
            {**row, "follow_s": 75, "remax_s": 65},
            {**row, "previous_max": False},
            {**row, "after": None},
        ]
        self.assertEqual(
            recovery(rows, "remax_s"),
            Counter(
                recovered=1,
                observed_unrecovered=1,
                next_fight=1,
                game_end=1,
                ineligible=1,
                missing=1,
            ),
        )

    def test_transition_distinguishes_new_type_and_stock_growth(self):
        rows = [
            {
                "advanced": {"Thor": 2},
                "advanced_at_end": {},
                "60": {"advanced": {"Battlecruiser": 1}},
            },
            {"advanced": {}},
        ]
        self.assertEqual(
            stock(rows), Counter(new_type=1, above_end=1, observed=1, missing=1)
        )


if __name__ == "__main__":
    unittest.main()
