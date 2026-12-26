import unittest
from collections import Counter

from maxout_roster import category, rosters


def event(tick, kind, index, name=None, *, recycle=1, side=1, ability=None):
    row = {
        "_gameloop": tick,
        "_event": f"NNet.Replay.Tracker.SUnit{kind}Event",
        "m_unitTagIndex": index,
        "m_unitTagRecycle": recycle,
        "m_controlPlayerId": side,
    }
    if name:
        row["m_unitTypeName"] = name.encode()
    if ability:
        row["m_creatorAbilityName"] = ability.encode()
    return row


class RosterTest(unittest.TestCase):
    def test_separate_tracker_drone_is_excluded_until_retirement(self):
        foundation = dict(event(4, "Init", 3, "Extractor"), m_x=12, m_y=12)
        retirement = dict(event(9, "Died", 2), m_x=11, m_y=14)
        canceled = dict(event(12, "Init", 4, "SpawningPool"), m_x=8, m_y=8)
        states = rosters(
            [
                event(0, "Born", 1, "Drone"),
                event(0, "Born", 2, "Drone"),
                foundation,
                event(8, "Done", 3),
                retirement,
                canceled,
                event(13, "Died", 4),
            ],
            14,
        )[1]
        self.assertEqual(
            states,
            [
                (0, Counter(Drone=2)),
                (4, Counter(Drone=1)),
                (8, Counter(Drone=1, Extractor=1)),
                (12, Counter(Extractor=1)),
                (13, Counter(Drone=1, Extractor=1)),
                (14, Counter(Drone=1, Extractor=1)),
            ],
        )

    def test_completions_worker_consumption_and_cutoff(self):
        states = rosters(
            [
                event(0, "Born", 1, "Hatchery"),
                event(0, "Born", 2, "Drone"),
                event(4, "Init", 2, "Extractor"),
                event(8, "Done", 2),
                event(8, "Init", 3, "Stalker", side=2),
                event(8, "Init", 4, "CyberneticsCore", side=2),
                event(12, "Done", 3),
                event(13, "Died", 4),
                event(16, "Died", 3),
                event(17, "Born", 5, "Roach"),
            ],
            16,
        )
        self.assertEqual(
            states[1],
            [
                (0, Counter(Hatchery=1, Drone=1)),
                (4, Counter(Hatchery=1)),
                (8, Counter(Hatchery=1, Extractor=1)),
                (16, Counter(Hatchery=1, Extractor=1)),
            ],
        )
        self.assertEqual(
            states[2], [(0, Counter()), (12, Counter(Stalker=1)), (16, Counter())]
        )

    def test_modes_do_not_hide_completed_morphs_or_addon_attachment(self):
        states = rosters(
            [
                event(0, "Born", 1, "CommandCenter"),
                event(0, "Born", 2, "SiegeTank"),
                event(0, "Born", 3, "Overlord"),
                event(1, "TypeChange", 1, "CommandCenterFlying"),
                event(2, "TypeChange", 2, "SiegeTankSieged"),
                event(3, "TypeChange", 1, "OrbitalCommand"),
                event(4, "TypeChange", 3, "OverlordCocoon"),
                event(5, "TypeChange", 3, "OverseerSiegeMode"),
                event(6, "Init", 4, "FactoryTechLab"),
                event(7, "Done", 4),
                event(8, "TypeChange", 4, "TechLab"),
            ],
            8,
        )[1]
        self.assertEqual([tick for tick, _ in states], [0, 3, 4, 5, 7, 8])
        self.assertEqual(
            states[-1][1], Counter(OrbitalCommand=1, SiegeTank=1, Overseer=1, TechLab=1)
        )

    def test_ownership_recycling_and_same_loop_groups(self):
        states = rosters(
            [
                event(0, "Born", 1, "Drone"),
                event(1, "OwnerChange", 1, side=2),
                event(2, "Born", 1, "Probe", recycle=2),
                event(3, "Died", 1),
                event(4, "Born", 2, "Probe"),
                event(4, "Died", 1, recycle=2),
            ],
            5,
        )
        self.assertEqual(
            states[1],
            [
                (0, Counter(Drone=1)),
                (1, Counter()),
                (2, Counter(Probe=1)),
                (5, Counter(Probe=1)),
            ],
        )
        self.assertEqual(
            states[2],
            [(0, Counter()), (1, Counter(Drone=1)), (2, Counter()), (5, Counter())],
        )

    def test_skips_hallucinations_summons_and_unknown_objects(self):
        rows = [event(0, "Born", 1, "Phoenix", ability="HallucinationPhoenix")]
        rows.append(event(1, "TypeChange", 1, "ObserverSiegeMode"))
        for index, name in enumerate(
            (
                "Larva",
                "Egg",
                "Changeling",
                "CreepTumorQueen",
                "Interceptor",
                "MULE",
                "Dummy",
            ),
            start=2,
        ):
            rows.append(event(1, "Born", index, name))
        rows.append(event(2, "Born", 10, "Phoenix"))
        self.assertEqual(rosters(rows, 2)[1], [(0, Counter()), (2, Counter(Phoenix=1))])

    def test_categories_use_mode_normalization(self):
        self.assertEqual(category("DroneBurrowed"), "workers")
        self.assertEqual(category("OrbitalCommandFlying"), "bases")
        self.assertEqual(category("WarpGate"), "production")
        self.assertEqual(category("WarpPrismPhasing"), "units")
        self.assertEqual(category("SupplyDepotLowered"), "infrastructure")
        self.assertIsNone(category("CreepTumorBurrowed"))


if __name__ == "__main__":
    unittest.main()
