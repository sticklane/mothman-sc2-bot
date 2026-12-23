import unittest
from unittest.mock import patch

from strategy_review import review, score, trace_rows, tracker_labels, verify_replay


def tracker(kind, tick, **fields):
    return {"_event": f"NNet.Replay.Tracker.S{kind}Event", "_gameloop": tick, **fields}


def unit(kind, tick, index, recycle=1, **fields):
    return tracker(kind, tick, m_unitTagIndex=index, m_unitTagRecycle=recycle, **fields)


def spawn(kind, tick, index, name, side=2, recycle=1, **fields):
    return unit(
        kind,
        tick,
        index,
        recycle,
        m_controlPlayerId=side,
        m_unitTypeName=name.encode(),
        **fields,
    )


def stats(tick, minerals, gas, side=2):
    return tracker(
        "PlayerStats",
        tick,
        m_playerId=side,
        m_stats={
            "m_scoreValueMineralsUsedActiveForces": minerals,
            "m_scoreValueVespeneUsedActiveForces": gas,
        },
    )


def decision(tick, visible=0):
    return {
        "tick": tick,
        "visible_weighted": visible,
        "prediction": [1, 1, 0, 100, 120, 100, 0, 0, 0, 0, 0, 0],
    }


class StrategyReviewTests(unittest.TestCase):
    def test_lifetimes_use_full_tags_events_through_tick_and_completed_workers(self):
        events = [
            spawn("UnitBorn", 0, 1, "Nexus"),
            spawn("UnitBorn", 0, 2, "Probe"),
            spawn("UnitBorn", 0, 3, "Probe", side=1),
            spawn("UnitInit", 1, 4, "Nexus"),
            spawn("UnitInit", 2, 5, "Probe"),
            unit("UnitDone", 3, 5),
            unit("UnitOwnerChange", 4, 3, m_controlPlayerId=2),
            unit("UnitDied", 4, 2),
            spawn("UnitBorn", 5, 2, "Probe", recycle=2),
            unit("UnitDied", 6, 2),
            unit("UnitTypeChange", 7, 5, m_unitTypeName=b"Overlord"),
            spawn(
                "UnitBorn", 8, 6, "Probe", m_creatorAbilityName=b"HallucinationProbe"
            ),
            unit("UnitDone", 8, 4),
        ]
        labels = list(tracker_labels(events, 2, [0, 2, 4, 6, 8]))
        self.assertEqual([row["workers"] for row in labels], [1, 1, 2, 3, 2])
        self.assertEqual([row["town_halls"] for row in labels], [1, 2, 2, 2, 2])
        self.assertEqual(
            [row["completed_town_halls"] for row in labels], [1, 1, 1, 1, 2]
        )

    def test_army_proxy_uses_only_shared_ticks_and_keeps_empty_strata(self):
        rows = [decision(0), decision(4, 100), decision(8), decision(12)]
        events = [
            stats(1, 75, 0),
            stats(4, 75, 50),
            stats(8, 500, 50, side=1),
            stats(12, 0, 0),
        ]
        result = score(rows, events, 2)
        fog = result["no_valued_army_visible_after_contact"]
        self.assertEqual(result["first_valued_army_contact_tick"], 4)
        self.assertEqual(fog["decisions"], 2)
        self.assertEqual(fog["weighted_active_forces_proxy"]["samples"], 1)
        self.assertEqual(result["all"]["weighted_active_forces_proxy"]["mae"], 75)
        self.assertEqual(result["all"]["weighted_proxy_at_or_below_p80"], 0.5)
        self.assertEqual(fog["largest_army_error"]["tick"], 12)
        self.assertEqual(fog["largest_army_error"]["error"], 100)
        no_contact = score([decision(0)], [], 2)
        self.assertEqual(no_contact["at_or_after_contact"]["decisions"], 0)
        self.assertIsNone(no_contact["all"]["weighted_active_forces_proxy"]["mae"])
        self.assertIsNone(no_contact["all"]["largest_army_error"])

    def test_memory_is_separate_from_raw_predictions_and_never_double_counts(self):
        row = dict(decision(0), retained_unweighted=180, believed_army=180)
        match = {
            "strategy": [row],
            "shadow_models": True,
            "result": "Limit",
            "loop_limit": 4,
            "end_tick": 4,
        }
        result = score(trace_rows(match), [stats(0, 200, 0)], 2)["all"]
        self.assertEqual(result["unweighted_active_forces_proxy"]["mae"], 100)
        self.assertEqual(result["believed_active_forces_proxy"]["mae"], 20)
        row["believed_army"] = 280
        with self.assertRaisesRegex(ValueError, "remembered army"):
            trace_rows(match)

    def test_rejects_unlinked_replay_and_wrong_hash(self):
        match = {
            "shadow_models": True,
            "strategy": [decision(0)],
            "end_tick": 4,
            "loop_limit": 4,
            "result": "Limit",
        }
        with self.assertRaisesRegex(ValueError, "no linked replay"):
            review(match)
        with (
            patch("strategy_review.sha256", return_value="wrong"),
            self.assertRaisesRegex(ValueError, "hash differs"),
        ):
            review(dict(match, replay_path="trace.SC2Replay", replay_sha256="expected"))
        with self.assertRaisesRegex(ValueError, "unordered"):
            trace_rows(dict(match, strategy=[decision(4)]))

    def test_rejects_mismatched_replay_roster_or_cutoff(self):
        match = {
            "player_id": 1,
            "race": "Zerg",
            "requested": "Random",
            "opponent": "Protoss",
            "result": "Limit",
            "end_tick": 4,
        }
        game = {"bases": {"1": ["Z"], "2": ["P"]}, "end": 4, "result": [0, 0]}
        roster = [tracker("PlayerSetup", 0, m_playerId=i) for i in (1, 2)]
        self.assertEqual(verify_replay(match, game, roster), (2, "Protoss"))
        with self.assertRaisesRegex(ValueError, "roster"):
            verify_replay(match, game, roster[:1])
        with self.assertRaisesRegex(ValueError, "cutoff"):
            verify_replay(match, dict(game, end=8), roster)


if __name__ == "__main__":
    unittest.main()
