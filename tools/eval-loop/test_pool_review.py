import unittest
from unittest.mock import patch

from pool_review import (
    MIN_TICK,
    launch_review,
    require_launch,
    review,
    tracker_evidence,
)


def event(kind, tick, tag=None, **fields):
    if tag is not None:
        fields.update(m_unitTagIndex=tag[0], m_unitTagRecycle=tag[1])
    return {"_event": "NNet.Replay.Tracker." + kind, "_gameloop": tick, **fields}


def birth(tick, tag, name, side=2, creator=(None, None)):
    return event(
        "SUnitBornEvent",
        tick,
        tag,
        m_controlPlayerId=side,
        m_unitTypeName=name,
        m_creatorUnitTagIndex=creator[0],
        m_creatorUnitTagRecycle=creator[1],
    )


class PoolReviewTest(unittest.TestCase):
    def test_strict_launch_requires_both_receipts_and_tracker_production(self):
        report = {
            "build": "zvp-12pool-ling-flood",
            "opponent": "Protoss",
            "delayed_errors": {},
            "rejected": {},
            "pool": {
                "structures": [{"start": 415, "complete": 1455}],
                "receipt": {"live_drones": 12},
                "checks": {"at_12_supply": True, "replay_started_after_order": True},
            },
            "launch": {"status": "pass", "receipt": {"tick": 2328}},
            "drone_overlord_production": [{"start": 493, "born": 765}],
            "first_ten_lings": [{"start": 1457}] * 10,
        }
        require_launch(report)
        for change in [
            {"build": None},
            {"delayed_errors": {"16": 1}},
            {"first_ten_lings": [{"start": None}] * 10},
            {"first_ten_lings": []},
            {"launch": {"status": "unknown"}},
            {"drone_overlord_production": [{"start": 4, "born": 276}]},
        ]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                require_launch(report | change)

    def test_egg_matching_recycled_tags_and_ling_roster(self):
        egg = (15, 1)
        other_egg = (15, 2)
        events = [
            birth(0, egg, b"Larva"),
            event("SUnitTypeChangeEvent", 25, egg, m_unitTypeName=b"Egg"),
            event("SUnitDiedEvent", 400, egg),
            birth(400, (40, 1), b"Zergling", creator=egg),
            birth(400, (41, 1), b"Zergling", creator=egg),
            birth(401, other_egg, b"Larva"),
            event("SUnitTypeChangeEvent", 402, other_egg, m_unitTypeName=b"Egg"),
            event(
                "SUnitTypeChangeEvent", 405, (41, 1), m_unitTypeName=b"ZerglingBurrowed"
            ),
            event("SUnitDiedEvent", 420, (40, 1)),
            event(
                "SUnitTypeChangeEvent", 421, (41, 1), m_unitTypeName=b"BanelingCocoon"
            ),
            birth(674, (50, 1), b"Drone", creator=other_egg),
            birth(675, (51, 1), b"Zergling", creator=other_egg, side=1),
            birth(1000, (52, 1), b"Overlord", creator=(15, 3)),
            birth(1101, (53, 1), b"Drone", creator=other_egg),
        ]
        births, changes, _ = tracker_evidence(events, 2, 1100)
        self.assertEqual(
            [(row["unit"], row["start"], row["born"]) for row in births],
            [
                ("Zergling", 25, 400),
                ("Zergling", 25, 400),
                ("Drone", 402, 674),
                ("Overlord", None, 1000),
            ],
        )
        self.assertEqual(changes, {400: 2, 420: -1, 421: -1})

    def test_launch_uses_live_count_and_exact_time_threshold(self):
        stats = {
            "cheese_launch": {
                "tick": MIN_TICK + 4,
                "live_lings": 10,
                "ordered_lings": 10,
            }
        }
        changes = {MIN_TICK - 50: 10, MIN_TICK - 1: -1, MIN_TICK + 3: 1}
        report = launch_review(stats, changes, MIN_TICK + 100)
        self.assertEqual(report["status"], "pass")
        self.assertEqual(report["replay_first_eligible_tick"], MIN_TICK + 3)
        stats["cheese_launch"]["tick"] = MIN_TICK
        report = launch_review(stats, changes, MIN_TICK + 100)
        self.assertEqual(report["status"], "fail")
        self.assertEqual(report["replay_live_lings_at_launch"], 9)
        stats["cheese_launch"]["tick"] = MIN_TICK - 2
        report = launch_review(stats, changes, MIN_TICK + 100)
        self.assertFalse(report["checks"]["time_met"])
        self.assertTrue(report["checks"]["replay_agrees"])

    def test_missing_launch_distinguishes_unavailable_from_negative_receipt(self):
        changes = {MIN_TICK - 1: 10}
        for stats, status in (
            ({}, "unknown"),
            ({"cheese_launch": None}, "not_dispatched"),
        ):
            with self.subTest(status=status):
                report = launch_review(stats, changes, MIN_TICK + 1)
                self.assertEqual(report["replay_first_eligible_tick"], MIN_TICK)
                self.assertEqual(report["status"], status)
                self.assertIsNone(report["receipt"])
        self.assertIsNone(
            launch_review({}, changes, MIN_TICK - 1)["replay_first_eligible_tick"]
        )

    @patch("pool_review.sha256", return_value="replay-digest")
    @patch("pool_review.parse")
    def test_review_checks_identity_and_reports_replay_milestones(self, parse, _hash):
        common = {
            "replay_path": "trial.SC2Replay",
            "replay_sha256": "replay-digest",
            "map_sha256": "map-digest",
            "map": "Trial.SC2Map",
            "seed": 647,
        }
        end = 4200
        limits = {"end_tick": end, "loop_limit": end, "result": "Limit"}
        host = {
            **common,
            **limits,
            "mode": "host",
            "race": "Protoss",
            "requested": "Protoss",
            "opponent": "Zerg",
            "player_id": 1,
            "binary_sha256": "host-digest",
            "opponent_binary_sha256": "guest-digest",
            "stats": {},
        }
        guest = {
            **common,
            **limits,
            "mode": "join",
            "race": "Zerg",
            "requested": "Zerg",
            "opponent": "Protoss",
            "player_id": 2,
            "binary_sha256": "guest-digest",
            "opponent_binary_sha256": "host-digest",
            "stats": {
                "pool_order": {"tick": 200, "food_used": 12, "live_drones": 12},
                "speed_order": 3000,
                "speed_complete": 3792,
            },
        }
        duel = {**common, "binary_sha256": "host-digest", "host": host, "guest": guest}
        game = {
            "bases": {"1": ["P", 20, 20], "2": ["Z", 40, 40]},
            "result": [0, 0],
            "end": end,
            "map": "Trial",
            "patch": "4.10.0",
            "buildings": [
                [0, 2, "Hatchery", 40, 40, 0, None, 10],
                [201, 2, "SpawningPool", 42, 42, 1241, None, 20],
                [1801, 2, "Hatchery", 48, 48, 3401, None, 21],
                [2401, 2, "Extractor", 48, 41, 2881, None, 22],
            ],
            "upgrades": [[3789, 2, "zerglingmovementspeed"]],
            "kills": [[4000, 1, "Probe", 20, 20, "Zergling", False]],
        }

        def decoded(_path, *, on_tracker_event):
            on_tracker_event(birth(2450, (64, 1), b"Queen"))
            on_tracker_event(
                event(
                    "SPlayerStatsEvent",
                    2960,
                    m_playerId=2,
                    m_stats={"m_scoreValueVespeneCollectionRate": 80},
                )
            )
            return game

        parse.side_effect = decoded
        result = review(duel, player="guest")
        self.assertTrue(result["pool"]["checks"]["at_12_supply"])
        self.assertEqual(result["hatchery_expansions"][0]["start"], 1801)
        self.assertEqual(result["gas"]["first_positive_tracker_sample"], 2960)
        self.assertEqual(result["queens"][0]["born"], 2450)
        self.assertEqual(result["metabolic_boost"]["replay_completion_tick"], 3789)
        self.assertEqual(
            result["enemy_credited_deaths"]["opponent"][0]["unit"], "Probe"
        )
        with self.assertRaisesRegex(ValueError, "expected Zerg in the host slot"):
            review(duel)
        game["bases"]["2"][0] = "T"
        with self.assertRaisesRegex(ValueError, "differs from replay"):
            review(duel, player="guest")
        with self.assertRaisesRegex(ValueError, "hash differs"):
            review({**duel, "replay_sha256": "different"}, player="guest")


if __name__ == "__main__":
    unittest.main()
