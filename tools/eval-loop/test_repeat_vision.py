"""Same-area movement is selected before learning the outcome."""

import unittest
from pathlib import Path

from repeat_vision import (
    BUILD,
    WINDOW,
    check_endpoint,
    clips,
    follow,
    jobs,
    review,
    route_input,
    ticks,
)
from test_worker_routes import unit
from trial_redirects import repeated_destinations


def order(t, target, tag=5, death=None):
    return {
        "tick": t,
        "group": True,
        "target": target,
        "tags": [tag],
        "deaths": [] if death is None else [{"tag": tag, "tick": t + 4, "xy": death}],
    }


def pair(moves):
    game = {
        "moves": moves,
        "side": 1,
        "base_build": BUILD,
        "end": WINDOW + 250,
        "replay": "evidence",
        "sha": "hash",
        "result": "Win",
    }
    return {
        "fixture": ["Mothman-T2", "opponent", "map", 2],
        "baseline": game,
        "candidate": dict(game, end=WINDOW + 400),
    }


class Repeats(unittest.TestCase):
    def test_original_shooter_must_stay_visible_until_arrival(self):
        frames = {t: {3: unit(3, "Marine", 10, enemy=True)} for t in (0, 4, 8)}
        row = {
            "alternative": [[2, 0], [0, 0]],
            "loop": 0,
            "travel": 8,
            "worker_xy": [4, 0],
            "enemy_xy": [10, 0],
            "enemy_tag": 3,
            "margin": 1,
        }
        self.assertEqual(check_endpoint(row, frames, 12)["margin"], 5)
        frames[8][3][3] = 4
        self.assertEqual(check_endpoint(row, frames, 12)["status"], "covered")
        self.assertEqual(check_endpoint(row, frames, 8)["status"], "unknown")
        frames[4][3][10] = 1
        self.assertEqual(check_endpoint(row, frames, 12)["status"], "unknown")

    def test_same_tags_prior_group_and_equal_opportunity(self):
        rows = [
            pair(
                [
                    order(5, [0, 0]),
                    order(6, [0, 0], 7),
                    order(229, [3, 4]),
                    order(232, [3, 4]),
                    order(240, [0, 0], 7),
                    order(251, [0, 0], 7, [0, 1]),
                ]
            )
        ]
        r = repeated_destinations(rows)
        for g in r["games"]:
            (v,) = g["visits"]
            self.assertEqual((v["worker"], v["tick"]), (5, 229))
            self.assertIsNone(v["death"])
        self.assertEqual(r["totals"]["candidate"]["workers"], 1)
        j, _, _ = next(jobs({"pairs": rows}))
        self.assertEqual(j["sample_ticks"], list(ticks(229)))

    def test_probe_starts_at_previous_move_without_future_evidence(self):
        rows = [pair([order(9, [1, 2]), order(17, [4, 5])])]
        job, _, game = next(jobs({"pairs": rows}, wire=True))
        self.assertEqual(job["sample_ticks"], job["wire_ticks"])
        self.assertEqual(job["wire_ticks"][:5], [0, 4, 8, 12, 16])
        frames = {t: {5: unit(5, "SCV", x)} for t, x in [(8, 1), (16, 2)]}
        request = route_input(Path("."), job, game["visits"], frames)
        a, b = request["visits"]
        self.assertEqual(
            a, {"worker": 5, "tick": 9, "end": 16, "target": [1, 2], "start": [1, 0]}
        )
        self.assertEqual(b["start"], [2, 0])
        self.assertEqual(b["end"], 17 + WINDOW)
        self.assertEqual(b["target"], [4, 5])
        self.assertNotIn("death", b)
        del frames[8][5]
        with self.assertRaises(ValueError):
            route_input(Path("."), job, game["visits"], frames)

    def test_death_location_and_destination_are_distinct(self):
        moves = [order(0, [1, 1]), order(4, [8, 1]), order(8, [8, 1], death=[8, 12])]
        rows = [pair(moves)]
        self.assertEqual(
            repeated_destinations(rows)["totals"]["baseline"]["lost_near_target"], 1
        )
        moves[-1]["deaths"][0]["xy"] = None
        result = repeated_destinations(rows)["totals"]["baseline"]
        self.assertEqual(result["lost_near_target"], 0)
        self.assertEqual(result["missing_location"], 1)
        self.assertEqual(result["lost"], 1)

    def test_vision_before_command_and_later_contact(self):
        v = {"worker": 5, "tick": 17, "target": [25, 0], "death": None}
        w = unit(5, "SCV", 20, order=[295, 0])
        frames = {
            t: {5: w, 7: unit(7, "Marine", 22, enemy=True, cloak=1)} for t in ticks(17)
        }
        frames[20][7][10] = 3
        r = follow(v, frames)
        self.assertIsNone(r["before"]["enemy_at_target"])
        self.assertEqual(r["before"]["workers_at_target"], 1)
        self.assertEqual(r["first_at_target"], 16)
        self.assertEqual(r["nearby_enemy"]["tick"], 20)
        self.assertEqual(r["outcome"], "mining_order")
        frames[ticks(17)[-1]] = {}
        self.assertEqual(follow(v, frames)["outcome"], "unknown")
        self.assertEqual(follow(dict(v, death={"tick": 18}), frames)["outcome"], "lost")
        self.assertIsNone(follow(dict(v, death={"tick": 18}), frames)["nearby_enemy"])

    def test_clip_preserves_fog_and_shares_the_order(self):
        visits = [{"worker": tag, "tick": 17, "target": [25, 0]} for tag in (5, 6)]
        frames = {
            t: {
                5: unit(5, "SCV", 20),
                6: unit(6, "SCV", 21),
                7: unit(7, "Marine", 22, enemy=True, cloak=1),
                8: unit(8, "Roach", 52, enemy=True),
            }
            for t in ticks(17)
        }
        frames[ticks(17)[-1]][7][10] = 3
        (c,) = clips(visits, frames)
        self.assertEqual(c["cohort"], [5, 6])
        self.assertEqual(c["frames"][0], [16, [[-50, 0, 0], [-40, 0, 0]]])
        self.assertEqual(c["frames"][-1][0], 17 + WINDOW - 1)
        self.assertEqual(c["frames"][-1][1][-1], [-30, 0, 1])
        self.assertEqual(c["names"], [("selected", "SCV"), ("enemy", "Marine")])

    def test_reject_mismatched_capture(self):
        job = {"sample_ticks": [3, 7], "mid": 9}
        data = {"build": BUILD, "game": job, "frames": [{"tick": 3}]}
        with self.assertRaises(ValueError):
            review(job, {}, data)
