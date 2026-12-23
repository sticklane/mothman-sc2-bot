import unittest
from unittest.mock import patch

from cohesion_review import (
    MATCH_KEYS,
    combat_metrics,
    compare,
    compare_reports,
    first_change,
)

FAST = [10, False, 49, 0, 0, 60, 0, None]
SUPPORT = [11, False, 48, 3, 4, 45, 0, None]


def frame(tick, *, units=(), commands=(), digest="digest"):
    return {
        "tick": tick,
        "digest": digest,
        "neutral_tags": "n",
        "units": list(units),
        "commands": list(commands),
    }


def point(x, code=1):
    return {
        "ability": 23,
        "source": 2,
        "target": None,
        "tags": [10],
        "code": code,
        "action": f"UnitCommand {{ ability: 23, target: Point {{ x: {x}, y: 0 }}, tags: [10], queue: false }}",
    }


class CohesionReviewTest(unittest.TestCase):
    def test_detects_point_only_change_and_checks_change_frame(self):
        solo = [frame(4, units=[FAST], commands=[point(1)])]
        group = [frame(4, units=[FAST], commands=[point(2)])]
        self.assertEqual(first_change(solo, group, 4)["actors"][0]["tag"], 10)
        group[0]["digest"] = "other"
        with self.assertRaisesRegex(ValueError, "observation changed"):
            first_change(solo, group, 4)

    def test_rejects_unaccepted_intervention(self):
        solo = [frame(4, units=[FAST], commands=[point(1)])]
        group = [frame(4, units=[FAST], commands=[point(2, 208)])]
        with self.assertRaisesRegex(ValueError, "rejected"):
            first_change(solo, group, 4)

    def test_cooldown_rise_uses_current_nearest_support_and_skips_first_sighting(self):
        enemy = [22, True, 105, 1, 0, 20, 0, None]
        charged = [*FAST[:6], 16, 22]
        faster_support = [*SUPPORT[:6], 12, 22]
        frames = [
            frame(4, units=[FAST, SUPPORT]),
            frame(8, units=[charged, faster_support, enemy]),
            frame(12, units=[[30, False, 49, 1, 1, 50, 16, 22]]),
            frame(16, units=[charged]),
        ]
        metrics = combat_metrics(frames, {49}, {48})
        self.assertEqual(metrics["first_support_shot_tick"], 8)
        self.assertEqual(metrics["fast_shot_count"], 1)
        self.assertEqual(metrics["median_support_distance_at_fast_shot"], 5)
        self.assertEqual(metrics["fast_shots"][0]["visible_order_target_distance"], 1)

    def test_multiplayer_seed_is_checked_before_attributing_a_change(self):
        duel = {"host": {"replay_path": "host.SC2Replay"}}
        with (
            patch("cohesion_review.lobby_seed", side_effect=[1, 2]),
            self.assertRaisesRegex(ValueError, "lobby seeds"),
        ):
            compare_reports(duel, duel, {49}, {48})

    def test_duel_checks_guest_prefix_through_changed_command(self):
        def duel():
            common = {
                "loop_limit": 8,
                "end_tick": 8,
                "result": "Limit",
                "replay_sha256": "r",
            }
            return {
                "host": {
                    **common,
                    "mode": "host",
                    "binary_sha256": "h",
                    "opponent_binary_sha256": "g",
                    "player_id": 1,
                    "study": {"start": 4},
                    "replay_path": "game",
                },
                "guest": {
                    **common,
                    "mode": "join",
                    "binary_sha256": "g",
                    "opponent_binary_sha256": "h",
                    "player_id": 2,
                    "study": {"start": 4, "frames": [frame(0), frame(4), frame(8)]},
                },
            }

        a, b = duel(), duel()
        result = {"first_change": {"tick": 4}, "end": 8}
        with (
            patch("cohesion_review.lobby_seed", return_value=42),
            patch("cohesion_review.compare", return_value=result),
        ):
            b["guest"]["study"]["frames"][2]["digest"] = "later"
            self.assertEqual(
                compare_reports(a, b, {49}, {48})["guest_verified_through"], 4
            )
            b["guest"]["study"]["frames"][1]["digest"] = "earlier"
            with self.assertRaisesRegex(ValueError, "guest diverged"):
                compare_reports(a, b, {49}, {48})

    def test_matched_pair_uses_tracker_trade_and_charged_events(self):
        solo = dict.fromkeys(MATCH_KEYS, "same")
        solo.update(
            player_id=1,
            loop_limit=8,
            end_tick=8,
            result="Limit",
            cohesion=False,
            replay_sha256="solo",
            stats={"charged_events": 5},
            study={
                "start": 4,
                "frames": [frame(0), frame(4, units=[FAST]), frame(8, units=[FAST])],
            },
        )
        group = {
            **solo,
            "cohesion": True,
            "replay_sha256": "group",
            "stats": {"charged_events": 6},
            "study": {
                "start": 4,
                "frames": [
                    frame(0),
                    frame(4, units=[FAST], commands=[point(2)]),
                    frame(8),
                ],
            },
        }
        replay = {"patch": "x", "bases": {}, "kills": []}
        loss = [8, 2, "Marine", 0, 0, 0, False]
        with patch(
            "cohesion_review.replay", side_effect=[replay, {**replay, "kills": [loss]}]
        ):
            summary = compare(solo, group, {49}, {48})
        self.assertEqual(
            summary["group_minus_solo"], {"known_trade_value": 50, "charged_events": 1}
        )
        with self.assertRaisesRegex(ValueError, "matched settings"):
            compare(solo, {**group, "gas": True}, {49}, {48})


if __name__ == "__main__":
    unittest.main()
