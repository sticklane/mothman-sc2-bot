import hashlib
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from micro_receipts import receipts
from s2clientprotocol import sc2api_pb2


def write_frame(path, tick, tags=(101, 102)):
    response = sc2api_pb2.Response()
    frame = response.observation.observation
    frame.game_loop = tick
    frame.player_common.player_id = 1
    visibility = frame.raw_data.map_state.visibility
    visibility.bits_per_pixel = 8
    visibility.size.x = 30
    visibility.size.y = 30
    cells = bytearray([2] * 900)
    cells[7 * 30 + 10] = 1  # This unit has a stale visible flag on a fogged tile.
    visibility.data = bytes(cells)
    frame.raw_data.player.upgrade_ids.append(15)

    def add(tag, kind, alliance, x, y, display=1):
        unit = frame.raw_data.units.add(
            tag=tag,
            unit_type=kind,
            alliance=alliance,
            display_type=display,
        )
        unit.pos.x, unit.pos.y = x, y
        return unit

    actor = add(tags[0], 48, 1, 10, 10)
    actor.health = 30
    actor.shield = 0
    actor.weapon_cooldown = 5
    add(tags[1], 48, 1, 10, 11).health = 40
    add(201, 105, 4, 14, 10).health = 30
    add(202, 110, 4, 11, 10, 2)
    add(203, 110, 4, 10, 7)
    path.write_bytes(response.SerializeToString())


def make_order(ability, tags, *, result=1, queued=False, target=0, point=(0, 0)):
    return {
        "ability": ability,
        "units": tags,
        "queued": queued,
        "result": result,
        "target": target,
        "x": point[0],
        "y": point[1],
    }


class ReceiptExamples(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.replays = self.folder / "replays"
        self.replays.mkdir()
        self.log = {
            "map": "Example",
            "scenarios": [
                {
                    "id": "duel",
                    "race": "Terran",
                    "enemy_race": "Zerg",
                    "duel_inputs": "arena.inputs-abc",
                    "start_loop": 10,
                    "end_loop": 100,
                    "p1_start_tags": [101, 102],
                    "p1_start_xy": [10, 10],
                }
            ],
        }
        self.report = self.folder / "arena.json"
        self.report.write_text(json.dumps(self.log))
        replay_bytes = b"raw replay fixture"
        self.sha = hashlib.sha256(replay_bytes).hexdigest()
        (self.replays / "arena.SC2Replay").write_bytes(replay_bytes)
        capture = self.replays / "arena.inputs-abc"
        self.frames = capture / f"{self.sha}-1"
        self.frames.mkdir(parents=True)
        (capture / "contacts.json").write_text(
            json.dumps(
                {
                    "games": [
                        {
                            "mid": self.frames.name,
                            "sha": self.sha,
                            "name": "duel",
                            "side": 1,
                            "start": 10,
                            "source": "duel-proxy",
                        }
                    ]
                }
            )
        )
        for tick in (10, 14, 18, 22, 60):
            write_frame(self.frames / f"{tick}.pb", tick)
        self.mock_vocab = patch(
            "micro_imitation.vocabulary",
            return_value={
                "marine": 48,
                "zergling": 105,
                "roach": 110,
            },
        )
        self.mock_vocab.start()
        self.addCleanup(self.mock_vocab.stop)

    def write_sent(self, data):
        (self.frames / "sent.json").write_text(json.dumps(data))

    def test_accepted_group_orders_share_weight_and_keep_visible_foe(self):
        group = make_order(23, [101, 102, 102], target=201)
        self.write_sent(
            {
                10: [
                    make_order(23, [101], target=201, result=None),
                    make_order(23, [102], target=201, queued=True),
                    make_order(23, [101], target=202),
                    group,
                    group,
                ],
                14: [group],
                18: [make_order(16, [101], point=(8, 10))],
            }
        )
        rows = list(receipts(self.folder))
        self.assertEqual([r["label"] for r in rows], ["target", "target", "back"])
        one, two, three = rows
        self.assertEqual(one["event_key"], two["event_key"])
        self.assertEqual(one["weight"] + two["weight"], 1)
        self.assertEqual(three["inputs"][:3], [48, 105, 1])
        self.assertEqual(one["inputs"][:3], [48, 105, 0])
        self.assertEqual(one["setup_signature"], three["setup_signature"])
        self.assertEqual(one["setup"]["starting_actor_tags"], [101, 102])
        self.assertEqual(one["observation"]["owned_upgrade_ids"], [15])
        self.assertEqual(one["observation"]["actor"]["weapon_cooldown"], 5)
        self.assertEqual([r["tag"] for r in one["observation"]["enemies"]], [201])
        self.assertIsNone(one["observation"]["enemies"][0]["weapon_cooldown"])

    def test_queues_and_rejections_do_not_change_prior_order_and_history_expires(self):
        self.write_sent(
            {
                10: [make_order(18, [101])],
                14: [make_order(16, [101], point=(18, 10), queued=True)],
                18: [make_order(23, [101], point=(20, 10), result=20)],
                22: [make_order(23, [101], point=(20, 10))],
                60: [make_order(16, [101], point=(18, 10))],
            }
        )
        rows = list(receipts(self.folder))
        self.assertEqual(
            [(r["label"], r["inputs"][2]) for r in rows],
            [("hold", 0), ("attack", 4), ("close", 0)],
        )

    def test_same_frame_different_commands_never_appear_in_prior_features(self):
        self.write_sent(
            {
                10: [
                    make_order(18, [101]),
                    make_order(16, [101], point=(10, 17)),
                ]
            }
        )
        rows = list(receipts(self.folder))
        self.assertEqual(
            [(r["label"], r["inputs"][2]) for r in rows], [("hold", 0), ("side", 0)]
        )

    def test_returns_nothing_without_a_capture_and_check_mismatched_recording(self):
        self.assertEqual(list(receipts(self.folder / "absent")), [])
        self.assertEqual(list(receipts(self.folder)), [])
        (self.replays / "arena.SC2Replay").write_bytes(b"changed replay")
        with self.assertRaisesRegex(ValueError, "does not match"):
            list(receipts(self.folder))


if __name__ == "__main__":
    unittest.main()
