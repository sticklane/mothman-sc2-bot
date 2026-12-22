"""Exercise tracker accounting and opportunity matching with synthetic replays."""

import unittest

from matchup_gaps import BAND, PER_MINUTE, Rate, compare_rates, replay_evidence


def change(kind, tick, index, **fields):
    return dict(fields, _event="NNet.Replay.Tracker.SUnit" + kind + "Event",
                _gameloop=tick, m_unitTagIndex=index, m_unitTagRecycle=1)


def born(tick, index, player, name, **fields):
    return change("Born", tick, index, m_controlPlayerId=player,
                  m_unitTypeName=name, **fields)


def death(tick, victim, owner, killer):
    return change("Died", tick, victim, m_killerPlayerId=owner,
                  m_killerUnitTagIndex=killer, m_killerUnitTagRecycle=1)


class TrackerTest(unittest.TestCase):
    def test_exposure_spans_modes_and_stops_at_death(self):
        events = [
            born(0, 1, 1, "Nexus"),
            born(0, 2, 2, "CommandCenter"),
            born(0, 3, 1, "Probe"),
            born(10, 4, 2, "WidowMine"),
            change("TypeChange", 14, 4, m_unitTypeName="WidowMineBurrowed"),
            death(20, 4, 1, 3),
            death(21, 3, 2, 4),
        ]
        evidence = replay_evidence(events, 30)
        mine = evidence[2]["entities"]["WidowMine"]["bands"][0]
        probe = evidence[1]["entities"]["Probe"]["bands"][0]
        self.assertEqual(evidence[2]["matchup"], "TvP")
        self.assertEqual(mine["entries"], 1)
        self.assertEqual(mine["alive_loops"], 10)
        self.assertEqual(mine["worker_kills"], 1)
        self.assertEqual(probe["alive_loops"], 21)
        self.assertEqual(probe["losses"], 1)

    def test_construction_hallucination_and_friendly_credit(self):
        events = [
            born(0, 1, 1, "Nexus"),
            born(0, 2, 2, "Hatchery"),
            born(0, 3, 2, "Drone"),
            change("Init", BAND - 5, 4, m_controlPlayerId=1, m_unitTypeName="Pylon"),
            change("Done", BAND + 5, 4),
            born(BAND + 6, 5, 1, "Phoenix", m_creatorAbilityName="HallucinationPhoenix"),
            change("Init", BAND + 7, 6, m_controlPlayerId=1, m_unitTypeName="Forge"),
            death(BAND + 8, 5, 2, 3),
            death(BAND + 9, 6, 2, 3),
            death(BAND + 10, 4, 1, 4),
        ]
        evidence = replay_evidence(events, BAND + 15)
        entities = evidence[1]["entities"]
        self.assertNotIn("Phoenix", entities)
        self.assertEqual(entities["Pylon"]["bands"][0]["construction_loops"], 5)
        self.assertEqual(entities["Pylon"]["bands"][1]["construction_loops"], 5)
        self.assertEqual(entities["Pylon"]["bands"][1]["alive_loops"], 5)
        self.assertEqual(entities["Pylon"]["bands"][1]["losses"], 0)
        self.assertEqual(entities["Forge"]["bands"][1]["unfinished_losses"], 1)
        self.assertIsNone(entities["Forge"]["first"])
        self.assertEqual(evidence[2]["entities"]["Drone"]["bands"][1]["building_kills"], 1)


    def test_interceptor_kill_exposes_direct_and_verified_carrier_credit(self):
        events = [
            born(0, 1, 1, "Nexus"),
            born(0, 2, 2, "Hatchery"),
            born(0, 3, 2, "Drone"),
            born(1, 4, 1, "Carrier"),
            born(2, 5, 1, "Interceptor", m_creatorUnitTagIndex=4, m_creatorUnitTagRecycle=1),
            death(20, 3, 1, 5),
        ]
        evidence = replay_evidence(events, 30)
        carrier = evidence[1]["entities"]["Carrier"]["bands"][0]
        interceptor = evidence[1]["entities"]["Interceptor"]["bands"][0]
        self.assertEqual(carrier["product_worker_kills"], 1)
        self.assertEqual(interceptor["worker_kills"], 1)
        self.assertEqual(interceptor["alive_loops"], 28)
        self.assertEqual(evidence[2]["losses"], [(20, "Drone", "Interceptor", 50, "Carrier")])


class RatesTest(unittest.TestCase):
    def test_shared_phase_weights_ignore_one_sided_exposure(self):
        data = {}
        for opening, phase, cohorts in [
            ("Pool first", 0, {"bot": (2, 1), "pro": (4, 2)}),
            ("Pool first", 1, {"bot": (1, 2), "pro": (1, 1)}),
            ("Hatchery first", 0, {"bot": (20, 20)}),
        ]:
            rates = data[opening, phase] = {}
            for cohort, (minutes, kills) in cohorts.items():
                rate = rates[cohort] = Rate()
                for i in range(5):
                    rate.add(str(i), {"alive_loops": minutes * PER_MINUTE,
                                     "worker_kills": kills}, "worker_kills")
        result = compare_rates(data, "worker_kills")
        self.assertEqual(result["bot"]["active_games"], 5)
        self.assertEqual(result["bot"]["count"], 115)
        self.assertEqual(result["bot"]["common_count"], 15)
        self.assertEqual(result["bot"]["matched_rate"], 1.0)
        self.assertEqual(result["pro"]["matched_rate"], 0.6667)
        self.assertEqual(len(result["strata"]), 2)

    def test_unknown_opening_is_visible_without_a_matched_rate(self):
        data = {cohort: Rate() for cohort in ("bot", "pro")}
        for cohort in data:
            for i in range(5):
                data[cohort].add(str(i), {"alive_loops": PER_MINUTE, "kills": i}, "kills")
        result = compare_rates({("Unknown", 0): data}, "kills")
        self.assertEqual(result["bot"]["active_games"], 5)
        self.assertEqual(result["bot"]["count"], 10)
        self.assertIsNone(result["bot"]["matched_rate"])

    def test_tiny_sample_has_no_matched_rate(self):
        a, b = Rate(), Rate()
        a.add("one", {"alive_loops": PER_MINUTE, "losses": 5}, "losses")
        b.add("two", {"alive_loops": 2 * PER_MINUTE, "losses": 1}, "losses")
        result = compare_rates({("Pool first", 0): {"bot": a, "pro": b}}, "losses")
        self.assertEqual(result["bot"]["count"], 5)
        self.assertIsNone(result["bot"]["matched_rate"])


if __name__ == "__main__":
    unittest.main()
