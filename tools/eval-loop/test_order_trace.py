import gzip
import json
import tempfile
import unittest
from pathlib import Path

import order_trace as trace
from observe_workers import BUILD

MOVE = {"tags": [1], "ability": 16, "queue": False, "point": [2, 3]}


def raw(tag, enemy, orders):
    return [
        tag,
        enemy,
        "Unit",
        1,
        1,
        False,
        False,
        True,
        100,
        100,
        0,
        False,
        0,
        0,
        orders,
    ]


def actor(tag, ability, cd):
    return {
        "tag": tag,
        "hp": 50,
        "type": "stalker",
        "observed": {"orders": [{"ability": ability, "target": 0}], "cooldown": cd},
    }


def samples():
    rows = []
    frames = {}
    for t in range(0, 20, 4):
        moving = t >= 12
        ally = [actor(1, 16 if moving else 23, 0), actor(2, 23, 20 if t == 16 else 0)]
        frames[t] = {
            u["tag"]: raw(
                u["tag"],
                False,
                [[o["ability"], o["target"]] for o in u["observed"]["orders"]],
            )
            for u in ally
        }
        if t != 4:
            frames[t][3] = raw(3, True, [])
        rows.append(
            {
                "event": "orders",
                "frame": t,
                "reset": False,
                "ally": ally,
                "proposal": [dict(MOVE, source="micro")] if t == 8 else [],
                "admitted": [MOVE] if t == 8 else [],
                "wire": [dict(MOVE, result=1, point=[2, 2])] if t == 8 else [],
                "squads": [{"tags": [1, 2]}],
            }
        )
    pressure = {0: {3: 1}, 4: {3: 1}, 8: {3: 1}, 12: {3: 2}, 16: {3: 2}}
    return rows, pressure, frames


class TestOrders(unittest.TestCase):
    def test_target_uses_active_order_and_player_visibility(self):
        unit = raw(3, False, [[16, 0], [23, 1]])
        enemy = raw(1, True, [])
        view = {1: enemy, 3: unit}
        self.assertEqual(trace.targets(view), {})
        unit[14].pop(0)
        self.assertEqual(trace.targets(view), {3: 1})
        enemy[11] = True
        self.assertEqual(trace.targets(view), {})

    def test_continuous_history_switch_and_cover(self):
        rows, pressure, frames = samples()
        trace.validate(rows, frames, 0, 20)
        frames[12][1][3] += 1
        (event,) = trace.review(rows, pressure, frames, "stalker")
        self.assertEqual(
            event["attackers"],
            [
                {
                    "enemy": 3,
                    "visible_since": 8,
                    "targeted_since": 0,
                    "gap": 0.0,
                    "gap_change": 1.0,
                }
            ],
        )
        self.assertEqual(event["displacement"], 1.0)
        self.assertEqual(event["points"]["wire"], [2, 2])
        self.assertEqual(event["delivery"], "accepted")
        self.assertEqual(
            event["switches"],
            [{"enemy": 3, "teammate": 2, "frame": 12, "cooldown_rise": 16}],
        )
        pressure[16] = {}
        self.assertIsNone(
            trace.review(rows, pressure, frames, "stalker")[0]["switches"][0][
                "cooldown_rise"
            ]
        )
        rows[2]["squads"] = [{"tags": [1]}, {"tags": [2]}]
        self.assertFalse(trace.review(rows, pressure, frames, "stalker")[0]["switches"])

    def test_unconfirmed_or_queued_move(self):
        rows, pressure, frames = samples()
        for result, status in [(False, "unknown response"), (4, "rejected")]:
            rows[2]["wire"][0]["result"] = result
            (event,) = trace.review(rows, pressure, frames, "stalker")
            self.assertEqual(event["delivery"], status)
            self.assertFalse(event["switches"])
        rows[2]["wire"][0]["queue"] = True
        self.assertEqual(trace.delivery(rows[2], 1)[0], "no wire move")
        rows[2]["admitted"] = []
        self.assertEqual(trace.delivery(rows[2], 1)[0], "no admitted move")
        rows[2]["proposal"] *= 2
        self.assertEqual(trace.delivery(rows[2], 1)[0], "ambiguous")

    def test_mismatched_clock_and_orders(self):
        rows, _, frames = samples()
        with self.assertRaises(ValueError):
            trace.validate(rows[1:], frames, 0, 20)
        frames[12][1][14] = []
        with self.assertRaises(ValueError):
            trace.validate(rows, frames, 0, 20)

    def test_replay_identity_and_zero_distance(self):
        events = trace.review(*samples(), "stalker")
        with tempfile.TemporaryDirectory() as root:
            folder = Path(root) / "trial"
            play = folder / "scenario/replays/one.SC2Replay"
            play.parent.mkdir(parents=True)
            play.write_bytes(b"first")
            dest = Path(root) / "study"
            trace.stage_paths(dest, [folder], {"trial": events})
            (game,) = json.loads((dest / "in/contacts.json").read_text())["games"]
            self.assertEqual(game["moves"], {"8": [["move", 1, [2, 2]]]})
            with gzip.open(dest / "out/0.json.gz", "wt") as stream:
                json.dump(
                    {
                        "game": game,
                        "build": BUILD,
                        "frames": [{"tick": 8, "distances": [0.0]}],
                    },
                    stream,
                )
            trace.attach_paths(dest, folder, 0, events)
            self.assertEqual(events[0]["path_distance"], 0.0)
            play.write_bytes(b"second")
            with self.assertRaises(ValueError):
                trace.attach_paths(dest, folder, 0, events)
