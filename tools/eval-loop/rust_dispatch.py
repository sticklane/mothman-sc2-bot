"""Validate and relay a Rust dispatcher's SC2 action requests."""

import asyncio
import json
import math
import struct
import subprocess
from collections import Counter
from contextlib import asynccontextmanager, contextmanager

from google.protobuf.message import DecodeError
from s2clientprotocol import error_pb2, sc2api_pb2


def _integer(value, low, high):
    return type(value) is int and low <= value <= high


def _tags(tags):
    tags = tuple(tags)
    if any(not _integer(tag, 1, 2**64 - 1) for tag in tags) or len(set(tags)) != len(tags):
        raise ValueError("expected distinct nonzero SC2 unit tags")
    return tags


def _float32(value):
    if type(value) not in (float, int):
        raise ValueError("expected numeric point coordinate")
    try:
        normalized = struct.unpack("<f", struct.pack("<f", value))[0]
    except (OverflowError, struct.error) as exc:
        raise ValueError("point coordinate exceeds SC2 float32 range") from exc
    if not math.isfinite(normalized):
        raise ValueError("point coordinate exceeds SC2 float32 range")
    return normalized


def _signature(order):
    ability = order.get("ability")
    queued = order.get("queued", False)
    point = order.get("point", False)
    if not _integer(ability, 1, 2**31 - 1) or type(queued) is not bool or type(point) is not bool:
        raise ValueError("invalid SC2 command ability, queue flag or point flag")
    target = order.get("target")
    if target is not None and target is not False and not _integer(target, 0, 2**64 - 1):
        raise ValueError("invalid SC2 unit target")
    if not target:
        target = (_float32(order["x"]), _float32(order["y"])) if (
            point or order.get("x") or order.get("y")
        ) else None
    return ability, queued, target


def _authorized(orders, guards):
    allowed = Counter()
    for order in orders:
        tags = _tags(order["units"])
        if not tags or guards.intersection(tags):
            raise ValueError("external order contains an empty selection or an assigned guard")
        signature = _signature(order)
        allowed.update((tag, signature) for tag in tags)
    return allowed


def _decode(message, payload, kind, tick):
    try:
        message.ParseFromString(payload)
    except DecodeError as exc:
        raise RuntimeError(f"invalid SC2 {kind} protobuf") from exc
    if not message.HasField("id") or message.id != tick:
        raise RuntimeError(f"SC2 {kind} has missing or unexpected ID at loop {tick}")
    if not message.HasField("action"):
        raise RuntimeError(f"SC2 {kind} is missing the action payload")
    return message


def _commands(payload, tick, count, guards, allowed):
    request = _decode(sc2api_pb2.Request(), payload, "request", tick)
    if len(request.action.actions) != count:
        raise RuntimeError("dispatcher action count does not match SC2 request")
    used_guards = set()
    commands = []
    for action in request.action.actions:
        if (
            [field.name for field, _ in action.ListFields()] != ["action_raw"]
            or action.action_raw.WhichOneof("action") != "unit_command"
        ):
            raise RuntimeError("dispatcher returned an action other than a raw unit command")
        raw = action.action_raw.unit_command
        try:
            tags = _tags(raw.unit_tags)
            order = {
                "ability": raw.ability_id,
                "queued": raw.queue_command,
                "units": list(tags),
                "target": 0,
                "x": 0.0,
                "y": 0.0,
            }
            target = raw.WhichOneof("target")
            if target == "target_unit_tag":
                if raw.target_unit_tag == 0:
                    raise ValueError("zero unit target")
                order["target"] = raw.target_unit_tag
            elif target == "target_world_space_pos":
                point = raw.target_world_space_pos
                order.update(point=True, x=point.x, y=point.y)
            signature = _signature(order)
        except (KeyError, TypeError, ValueError) as exc:
            raise RuntimeError("dispatcher returned an invalid raw unit command") from exc
        if not tags:
            raise RuntimeError("dispatcher returned an empty unit command")
        for tag in tags:
            if tag in guards:
                if tag in used_guards:
                    raise RuntimeError(f"dispatcher assigned more than one action to guard {tag}")
                used_guards.add(tag)
            else:
                key = tag, signature
                if not allowed[key]:
                    raise RuntimeError(f"dispatcher returned an unauthorized command for unit {tag}")
                allowed[key] -= 1
        commands.append(order)
    return commands


class _Dispatch:
    def __init__(self, child):
        self._child = child
        self._tick = None
        self._request = b""
        self._count = 0
        self._counts = {"plans": 0, "requests": 0, "commands": 0, "accepted": 0, "rejected": 0}

    @property
    def pending(self):
        return self._tick is not None

    @property
    def request_bytes(self):
        return self._request

    def summary(self):
        return self._counts.copy()

    def _exchange(self, message):
        try:
            self._child.stdin.write(json.dumps(message, allow_nan=False) + "\n")
            self._child.stdin.flush()
            line = self._child.stdout.readline()
        except (OSError, ValueError) as exc:
            raise RuntimeError("could not exchange NDJSON with Rust dispatcher") from exc
        if not line:
            raise RuntimeError("Rust dispatcher closed its output before replying")
        try:
            reply = json.loads(line)
        except ValueError as exc:
            raise RuntimeError("Rust dispatcher returned invalid JSON") from exc
        if not isinstance(reply, dict):
            raise TypeError("Rust dispatcher reply must be an object")
        return reply

    def plan(
        self, tick, tags, orders, *, intercept_banelings=False, skip_duplicates=False
    ):
        if self.pending:
            raise RuntimeError("previous Rust dispatch is awaiting its SC2 acknowledgement")
        if not _integer(tick, 0, 2**32 - 1):
            raise ValueError("invalid SC2 observation loop")
        tags = _tags(tags)
        orders = list(orders)
        allowed = _authorized(orders, set(tags))
        message = {"tick": tick, "tags": tags, "orders": orders}
        if intercept_banelings:
            message["intercept_banelings"] = True
        if skip_duplicates:
            if intercept_banelings:
                raise ValueError("only one trial directive is allowed")
            message["skip_duplicates"] = True
        reply = self._exchange(message)
        if (
            reply.get("intercept_banelings", False) is not intercept_banelings
            or reply.get("skip_duplicates", False) is not skip_duplicates
        ):
            raise RuntimeError("dispatcher did not confirm the requested policy")
        count, values = reply.get("count"), reply.get("request")
        if not _integer(count, 0, 2**32 - 1) or not isinstance(values, list) or any(
            not _integer(byte, 0, 255) for byte in values
        ):
            raise RuntimeError("Rust dispatcher returned an invalid request or count")
        payload = bytes(values)
        if bool(payload) != bool(count):
            raise RuntimeError("Rust dispatcher request presence does not match action count")
        commands = _commands(payload, tick, count, set(tags), allowed) if count else []
        if count:
            self._tick, self._request, self._count = tick, payload, count
            self._counts["requests"] += 1
        self._counts["plans"] += 1
        self._counts["commands"] += count
        return commands

    def acknowledge(self, sc_response):
        if not self.pending:
            raise RuntimeError("no Rust dispatch is awaiting an SC2 acknowledgement")
        payload = (
            sc_response.SerializeToString()
            if isinstance(sc_response, sc2api_pb2.Response)
            else sc_response
        )
        if not isinstance(payload, bytes):
            raise TypeError("expected the SC2 response protobuf or its serialized bytes")
        response = _decode(sc2api_pb2.Response(), payload, "response", self._tick)
        if response.error or len(response.action.result) != self._count:
            raise RuntimeError("SC2 action response has errors or an unexpected result count")
        accepted = [code == error_pb2.Success for code in response.action.result]
        receipt = self._exchange({"response": list(payload)}).get("accepted")
        if (
            not isinstance(receipt, list)
            or any(type(result) is not bool for result in receipt)
            or receipt != accepted
        ):
            raise RuntimeError("Rust dispatcher receipt does not match SC2 action results")
        self._counts["accepted"] += sum(accepted)
        self._counts["rejected"] += self._count - sum(accepted)
        self._tick, self._request, self._count = None, b"", 0


@contextmanager
def dispatch(binary, root, caps):
    """Run one dispatcher. Forward pending request bytes unchanged to SC2."""
    child = subprocess.Popen(
        [str(binary), str(root), *(str(cap) for cap in caps)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
        encoding="utf-8",
    )
    instance = _Dispatch(child)
    try:
        yield instance
        if instance.pending:
            raise RuntimeError("Rust dispatcher closed with an unacknowledged action request")
        child.stdin.close()
        if code := child.wait(timeout=5):
            raise RuntimeError(f"Rust dispatcher exited with status {code}")
    finally:
        if child.poll() is None:
            child.terminate()
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
        child.stdin.close()
        child.stdout.close()


class _Socket:
    """Binary request/response framing to the native SC2 client."""

    def __init__(self, child):
        self.child = child
        self.pending = False
        self.calls = 0

    async def send_bytes(self, data):
        if self.pending or not 0 < len(data) <= 128 << 20:
            raise ValueError("expected one SC2 request at a time")
        self.pending = True
        self.child.stdin.write(struct.pack(">I", len(data)) + data)
        await asyncio.wait_for(self.child.stdin.drain(), 25)

    async def receive_bytes(self, timeout):
        if not self.pending:
            raise RuntimeError("no pending SC2 call")
        async def read():
            header = await self.child.stdout.readexactly(4)
            size, = struct.unpack(">I", header)
            if not 0 < size <= 128 << 20:
                raise RuntimeError("invalid SC2 reply size")
            return await self.child.stdout.readexactly(size)
        data = await asyncio.wait_for(read(), timeout + (5 if not self.calls else 0))
        self.pending = False
        self.calls += 1
        return data


@asynccontextmanager
async def native_socket(binary, port):
    child = await asyncio.create_subprocess_exec(
        binary, "--socket", str(port),
        stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
    )
    try:
        ws = _Socket(child)
        yield ws
        if ws.pending:
            raise RuntimeError("unread SC2 reply")
        child.stdin.close()
        if await asyncio.wait_for(child.wait(), 5):
            raise RuntimeError("Rust SC2 connection failed")
    finally:
        if child.returncode is None:
            child.kill()
            await child.wait()
