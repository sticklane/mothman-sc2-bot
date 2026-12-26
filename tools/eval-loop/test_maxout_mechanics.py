import unittest

from maxout_mechanics import attempts, confirmations, opportunities
from maxout_mechanics_report import chrono_targets, summarize
from spell_timeline import ability_catalog, tracker_facts


def event(kind, tick, **fields):
    return {
        "_event": f"NNet.Replay.Tracker.S{kind}Event",
        "_gameloop": tick,
        **fields,
    }


def unit(kind, tick, unit_index, name, side=1, **extra):
    return event(
        f"Unit{kind}",
        tick,
        m_unitTagIndex=unit_index,
        m_unitTagRecycle=1,
        m_unitTypeName=name.encode(),
        m_controlPlayerId=side,
        m_x=7,
        m_y=10,
        **extra,
    )


def command(tick, link, dest, *, kind="SCmdEvent"):
    return {
        "_event": f"NNet.Game.{kind}",
        "_gameloop": tick,
        "_userid": {"m_userId": 0},
        "m_abil": {"m_abilLink": link, "m_abilCmdIndex": 0},
        "m_data": dest,
    }


class MacroMechanics(unittest.TestCase):
    def test_patch_links_keep_queen_tumors_separate_from_recursive_spread(self):
        setup = [event("PlayerSetup", 0, m_userId=0, m_playerId=1)]
        facts = tracker_facts(setup)
        for build, queen, tumor in [(75689, 260, 265), (94137, 262, 267)]:
            with self.subTest(build=build):
                self.assertEqual(ability_catalog(build)[queen, 0].casters, {"Queen"})
                point = {"TargetPoint": {"x": 4096, "y": 8192}}
                orders = [
                    command(40, queen, point),
                    command(41, queen, point, kind="SCmdUpdateTargetPointEvent"),
                    command(44, tumor, point),
                ]
                result = attempts(orders, facts, build)[1]
                self.assertEqual(
                    [(row["tick"], row["mechanic"], row["status"]) for row in result],
                    [(40, "tumor", "attempt"), (44, "tumor_spread", "attempt")],
                )

    def test_tracker_tumor_foundation_and_mule_birth_count_once(self):
        caster = {"m_creatorUnitTagIndex": 3, "m_creatorUnitTagRecycle": 1}
        events = [
            unit("Born", 0, 3, "OrbitalCommand"),
            unit("Init", 20, 4, "CreepTumorQueen", side=2),
            unit("Born", 21, 4, "CreepTumorQueen", side=2),
            unit("Init", 24, 5, "CreepTumor", side=2),
            unit("Born", 31, 6, "MULE", m_creatorAbilityName=b"CalldownMULE", **caster),
            unit("Born", 33, 7, "MULE", m_creatorAbilityName=b"other", **caster),
        ]
        result = confirmations(events, tracker_facts(events), {1: [], 2: []})
        self.assertEqual([row["mechanic"] for row in result[1]], ["mule"])
        self.assertEqual(
            [row["mechanic"] for row in result[2]], ["tumor", "tumor_spread"]
        )

    def test_inject_needs_a_same_hall_attempt_and_larval_burst(self):
        hatchery = {"m_creatorUnitTagIndex": 3, "m_creatorUnitTagRecycle": 1}
        events = [
            unit("Born", 0, 3, "Hatchery"),
            unit("Born", 70, 4, "Larva", **hatchery),
        ]
        events.extend(
            unit("Born", tick, n, "Larva", **hatchery)
            for n, tick in enumerate((700, 704, 708), 5)
        )
        facts = tracker_facts(events)
        cast = {"tick": 56, "mechanic": "inject", "target_tag": (3 << 18) | 1}
        result = confirmations(events, facts, {1: [cast], 2: []})[1]
        self.assertEqual(
            [(row["tick"], row["cast_tick"]) for row in result], [(708, 56)]
        )
        cast["target_tag"] += 1
        self.assertEqual(confirmations(events, facts, {1: [cast], 2: []})[1], [])

    def test_opportunities_count_completed_fighters_and_grounded_casters(self):
        events = [
            unit("Init", 0, 1, "Nexus"),
            event("UnitDone", 8, m_unitTagIndex=1, m_unitTagRecycle=1),
            unit("Born", 10, 2, "OrbitalCommand", side=2),
            unit("TypeChange", 15, 2, "OrbitalCommandFlying", side=2),
            unit("Born", 16, 3, "Queen", side=2),
            unit("TypeChange", 20, 2, "OrbitalCommand", side=2),
            event("UnitDied", 25, m_unitTagIndex=3, m_unitTagRecycle=1),
        ]
        result = opportunities(events, 30)
        self.assertEqual(result[1][-1]["loops"]["nexus"], 22)
        self.assertEqual(result[2][-1]["loops"]["orbital"], 15)
        self.assertEqual(result[2][-1]["loops"]["queen"], 9)
        self.assertEqual(result[2][-1]["count"]["queen"], 0)


class MechanicsReport(unittest.TestCase):
    def test_uses_only_observable_attempts_and_keeps_post_cutoff_cast_out(self):
        row = {
            "through": 1344,
            "commands_available": True,
            "mechanics_available": ["mule"],
            "opportunities": [
                {"tick": 0, "count": {"orbital": 2}, "loops": {"orbital": 0}}
            ],
            "events": [
                {"tick": 672, "mechanic": "mule", "status": "attempt"},
                {"tick": 700, "mechanic": "mule", "status": "confirmed"},
            ],
        }
        unavailable = {**row, "commands_available": False, "events": []}
        censored = {**row, "through": 12}
        rows = [row, unavailable, censored]
        stats = summarize(rows, "mule", "attempt", 672)
        self.assertEqual((stats["n"], stats["median"], stats["total"]), (1, 1, 1))
        self.assertAlmostEqual(stats["minutes"], 1)
        self.assertAlmostEqual(stats["rate"], 1)
        self.assertEqual(summarize(rows, "mule", "confirmed", 672)["n"], 2)
        self.assertIsNone(summarize(rows, "scan", "confirmed", 672))

    def test_first_and_later_chrono_targets_do_not_include_unobserved_rows(self):
        casts = [
            {
                "tick": 500,
                "mechanic": "chrono",
                "status": "attempt",
                "target_type": "Nexus",
            },
            {
                "tick": 550,
                "mechanic": "chrono",
                "status": "attempt",
                "target_type": "Gateway",
            },
        ]
        row = {
            "race": "Protoss",
            "through": 600,
            "commands_available": True,
            "mechanics_available": ["chrono"],
            "events": casts,
        }
        rows = [row, {**row, "events": []}, {**row, "commands_available": False}]
        n, first, later, time = chrono_targets(rows, 600)
        self.assertEqual(
            (n, first, later),
            (2, {"Nexus": 1, "No decoded attempt": 1}, {"Gateway": 1}),
        )
        self.assertAlmostEqual(time, 500 / 22.4)
