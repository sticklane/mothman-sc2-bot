import io
import json
from pathlib import Path
import unittest
from unittest.mock import patch

try:
    from s2clientprotocol import sc2api_pb2
except ModuleNotFoundError as error:
    raise unittest.SkipTest("requires the arena SC2 client") from error

from rust_dispatch import dispatch


def request(tick, commands):
    packet = sc2api_pb2.Request()
    if tick is not None:
        packet.id = tick
    for ability, tags, target, queued in commands:
        raw = packet.action.actions.add().action_raw.unit_command
        raw.ability_id = ability
        raw.unit_tags.extend(tags)
        raw.queue_command = queued
        if isinstance(target, tuple):
            raw.target_world_space_pos.x, raw.target_world_space_pos.y = target
        elif target is not None:
            raw.target_unit_tag = target
    return packet


def response(tick, codes):
    packet = sc2api_pb2.Response(id=tick)
    packet.action.result.extend(codes)
    return packet


def batch(packet, count=None):
    return {
        "request": list(packet.SerializeToString()),
        "count": len(packet.action.actions) if count is None else count,
    }


class Child:
    def __init__(self, replies):
        self.stdin = io.StringIO()
        self.stdout = io.StringIO("".join(json.dumps(reply) + "\n" for reply in replies))
        self.status = None

    def poll(self):
        return self.status

    def wait(self, timeout=None):
        if self.status is None:
            self.status = 0
        return self.status

    def terminate(self):
        self.status = -15


class RustDispatchTest(unittest.TestCase):
    def adapter(self, *replies):
        child = Child(replies)
        launch = patch("rust_dispatch.subprocess.Popen", return_value=child)
        return child, launch, dispatch(Path("rust"), Path("observations"), (30.0, 20.0, 80.0))

    def test_forwards_exact_request_and_real_acknowledgement(self):
        packet = request(200, [
            (16, [7], (0.0, 0.0), False),
            (23, [9], 50, False),
            (16, [11], (1.234567834, -2.0), True),
        ])
        external = [
            dict(ability=23, units=[9], target=50, x=0.0, y=0.0),
            dict(ability=16, units=[11, 12], target=False, x=1.234567834, y=-2.0, queued=True),
        ]
        child, launch, adapter = self.adapter(batch(packet), {"accepted": [True, False, True]})
        with launch as popen, adapter as rust:
            self.assertFalse(rust.pending)
            commands = rust.plan(200, [7], external)
            self.assertEqual(rust.request_bytes, packet.SerializeToString())
            self.assertTrue(rust.pending)
            self.assertTrue(commands[0]["point"])
            self.assertEqual((commands[0]["x"], commands[0]["y"]), (0, 0))
            self.assertEqual(commands[1]["target"], 50)
            self.assertTrue(commands[2]["queued"])
            reply = response(200, [1, 162, 1])
            rust.acknowledge(reply)
            self.assertFalse(rust.pending)
            self.assertEqual(rust.request_bytes, b"")
            self.assertEqual(rust.summary(), dict(plans=1, requests=1, commands=3, accepted=2, rejected=1))
            messages = [json.loads(line) for line in child.stdin.getvalue().splitlines()]
            self.assertEqual(messages, [
                dict(tick=200, tags=[7], orders=external),
                dict(response=list(reply.SerializeToString())),
            ])
            self.assertEqual(popen.call_args.args[0], ["rust", "observations", "30.0", "20.0", "80.0"])

    def test_empty_batch_does_not_need_acknowledgement(self):
        empty = {"request": [], "count": 0}
        _, launch, adapter = self.adapter(empty, empty)
        with launch, adapter as rust:
            self.assertEqual(rust.plan(200, [7], []), [])
            self.assertEqual(rust.plan(204, [], []), [])
            self.assertFalse(rust.pending)
            with self.assertRaisesRegex(RuntimeError, "no Rust dispatch"):
                rust.acknowledge(response(204, [1]))
            self.assertEqual(rust.summary(), dict(plans=2, requests=0, commands=0, accepted=0, rejected=0))

    def test_rejects_invalid_request_before_relay(self):
        camera = request(200, [])
        camera.action.actions.add().action_raw.camera_move.SetInParent()
        wrong_type = sc2api_pb2.Request(id=200)
        wrong_type.step.count = 1
        fixtures = [
            (batch(request(204, [(16, [7], (1.0, 2.0), False)])), "ID"),
            (batch(request(None, [(16, [7], (1.0, 2.0), False)])), "ID"),
            (batch(request(200, [(16, [7], None, False)]), 2), "count"),
            (batch(wrong_type, 1), "action payload"),
            (batch(camera), "raw unit command"),
            (batch(request(200, [(16, [7, 7], None, False)])), "invalid raw"),
            (batch(request(200, [(16, [0], None, False)])), "invalid raw"),
            (batch(request(200, [(16, [], None, False)])), "empty unit"),
            (batch(request(200, [(16, [7], 0, False)])), "invalid raw"),
            (batch(request(200, [(16, [7], (float("nan"), 0), False)])), "invalid raw"),
            (batch(request(200, [(16, [7], None, False), (23, [7], 50, False)])), "one action"),
            (batch(request(200, [(16, [8], None, False)])), "unauthorized"),
            ({"count": 0, "request": [10]}, "presence"),
            ({"count": 1, "request": [256]}, "request or count"),
            ({"count": True, "request": []}, "request or count"),
        ]
        for fixture, message in fixtures:
            with self.subTest(message=message):
                _, launch, adapter = self.adapter(fixture)
                with launch, adapter as rust:
                    with self.assertRaisesRegex(RuntimeError, message):
                        rust.plan(200, [7], [])
                    self.assertFalse(rust.pending)

    def test_rejects_mutated_or_repeated_external_order(self):
        for unauthorized in [
            [(16, [9], 71, False)],
            [(16, [9], (0.0, 0.0), True)],
            [(16, [9], (0.0, 0.0), False)] * 2,
        ]:
            with self.subTest(unauthorized=unauthorized):
                _, launch, adapter = self.adapter(batch(request(200, unauthorized)))
                external = [dict(ability=16, units=[9], x=0.0, y=0.0, point=True)]
                with launch, adapter as rust:
                    with self.assertRaisesRegex(RuntimeError, "unauthorized"):
                        rust.plan(200, [7], external)

    def test_rejects_external_order_addressing_guard_before_exchange(self):
        child, launch, adapter = self.adapter()
        with launch, adapter as rust:
            with self.assertRaisesRegex(ValueError, "assigned guard"):
                rust.plan(200, [7], [dict(ability=23, units=[7], target=50)])
            self.assertEqual(child.stdin.getvalue(), "")

    def test_pending_blocks_plan_and_rejects_mismatched_responses(self):
        payload = batch(request(200, [(23, [7], 50, False)]))
        _, launch, adapter = self.adapter(payload, {"accepted": [True]})
        with launch, adapter as rust:
            rust.plan(200, [7], [])
            with self.assertRaisesRegex(RuntimeError, "awaiting"):
                rust.plan(204, [7], [])
            with self.assertRaisesRegex(RuntimeError, "ID"):
                rust.acknowledge(response(204, [1]))
            with self.assertRaisesRegex(RuntimeError, "result count"):
                rust.acknowledge(response(200, [1, 1]))
            rust.acknowledge(response(200, [1]).SerializeToString())

    def test_child_receipt_matches_real_result_codes_and_boolean_types(self):
        payload = batch(request(200, [(23, [7], 50, False)]))
        for bad in [[True], [False, True], [0]]:
            with self.subTest(receipt=bad):
                child, launch, adapter = self.adapter(payload, {"accepted": bad})
                with launch, self.assertRaisesRegex(RuntimeError, "receipt"), adapter as rust:
                    rust.plan(200, [7], [])
                    rust.acknowledge(response(200, [162]))
                self.assertEqual(child.status, -15)

    def test_closing_with_pending_request_is_an_error(self):
        payload = batch(request(200, [(23, [7], 50, False)]))
        child, launch, adapter = self.adapter(payload)
        with launch, self.assertRaisesRegex(RuntimeError, "unacknowledged"), adapter as rust:
            rust.plan(200, [7], [])
        self.assertEqual(child.status, -15)


if __name__ == "__main__":
    unittest.main()
