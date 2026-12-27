"""Replay the P1 proxy transcript until a native bot's first different request."""

import argparse
import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path

from micro_duels import entrypoint, load_roster
from micro_receipts import basename, capture_games, load


def decode(value):
    if not isinstance(value, str):
        raise TypeError("expected a base64 string")
    try:
        return base64.b64decode(value, validate=True)
    except ValueError as exc:
        raise ValueError("invalid base64 payload") from exc


def reply(root, row):
    name = row["file"]
    if name is None:
        data = decode(row["response"])
    else:
        if not basename(name) or not name.endswith(".pb"):
            raise ValueError("invalid response file")
        path = root / name
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"invalid response file: {name}")
        if row["response"] is not None:
            raise ValueError("file-backed response also has inline bytes")
        data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != row["sha256"]:
        raise ValueError("response differs from the capture")
    return data


def validate(frames, exchanges, wire_ticks):
    from google.protobuf.message import DecodeError
    from s2clientprotocol import sc2api_pb2

    if not isinstance(exchanges, list) or not exchanges:
        raise ValueError("empty or invalid duel transcript")
    if (
        not isinstance(wire_ticks, list)
        or not wire_ticks
        or any(type(tick) is not int or tick < 0 for tick in wire_ticks)
    ):
        raise ValueError("invalid captured observation ticks")

    last = None
    observed = []
    seen_files = set()
    for index, row in enumerate(exchanges):
        try:
            request = sc2api_pb2.Request.FromString(decode(row["request"]))
            response = sc2api_pb2.Response.FromString(reply(frames, row))
            kind = request.WhichOneof("request")
            response_kind = response.WhichOneof("response")
            if kind is None or response_kind != kind:
                raise ValueError("request and response types differ")
            name = row["file"]
            if name is not None:
                if name in seen_files:
                    raise ValueError("response file appears more than once")
                seen_files.add(name)
            if kind == "observation":
                frame = response.observation.observation
                tick = frame.game_loop
                if (
                    not frame.HasField("game_loop")
                    or frame.player_common.player_id != 1
                    or name != f"{tick}.pb"
                    or (last is not None and tick <= last)
                ):
                    raise ValueError("invalid player-one observation or order")
                observed.append(tick)
                last = tick
            elif kind == "game_info":
                if name != "info.pb":
                    raise ValueError("invalid game info file")
            elif kind == "data":
                if name is None or (name != "data.pb" and not name.startswith("data-")):
                    raise ValueError("invalid unit data file")
            elif name is not None:
                raise ValueError("unexpected response file")

            tick = row["tick"]
            if (tick is not None and type(tick) is not int) or tick != last:
                raise ValueError("exchange tick differs from its observation")
        except (DecodeError, KeyError, OSError, TypeError, ValueError) as exc:
            raise ValueError(f"invalid exchange {index}: {exc}") from exc

    if observed != wire_ticks:
        raise ValueError("proxy transcript is missing observations")
    if not {"info.pb", "data.pb"} <= seen_files:
        raise ValueError("proxy transcript is missing game info or unit data")


def describe(payload):
    from google.protobuf.json_format import MessageToDict
    from s2clientprotocol import sc2api_pb2

    return MessageToDict(
        sc2api_pb2.Request.FromString(payload), preserving_proto_field_name=True
    )


async def compare(ws, root, exchanges):
    last = None
    for index, row in enumerate(exchanges):
        expected = decode(row["request"])
        actual = await ws.recv()
        if not isinstance(actual, bytes):
            raise TypeError("expected a binary SC2 request")
        if actual != expected:
            return {
                "identical": index,
                "first_difference": {
                    "tick": last,
                    "recorded": describe(expected),
                    "alternate": describe(actual),
                },
            }
        await ws.send(reply(root, row))
        last = row["tick"]
    return {"identical": len(exchanges), "first_difference": None}


async def run(package, opponent, frames, exchanges):
    from websockets.asyncio.server import serve

    done = asyncio.get_running_loop().create_future()
    accepted = False

    async def connected(ws):
        nonlocal accepted
        if accepted:
            await ws.close(code=1008, reason="one replay client allowed")
            return
        accepted = True
        try:
            result = await compare(ws, frames, exchanges)
        except Exception as exc:  # noqa: BLE001 - forward handler errors to the caller.
            if not done.done():
                done.set_exception(exc)
        else:
            if not done.done():
                done.set_result(result)

    async with serve(
        connected, "127.0.0.1", 0, compression=None, close_timeout=1
    ) as server:
        port = server.sockets[0].getsockname()[1]
        executable = package.resolve()
        proc = await asyncio.create_subprocess_exec(
            str(executable),
            "--GamePort",
            str(port),
            "--LadderServer",
            "127.0.0.1",
            "--StartPort",
            "8090",
            "--OpponentId",
            opponent,
            cwd=executable.parent,
            env={k: v for k, v in os.environ.items() if not k.startswith("MOTHMAN_")},
            stdout=asyncio.subprocess.DEVNULL,
            stderr=asyncio.subprocess.DEVNULL,
        )
        finished = asyncio.create_task(proc.wait())
        try:
            await asyncio.wait(
                [finished, done], timeout=30, return_when=asyncio.FIRST_COMPLETED
            )
            if not done.done():
                if proc.returncode is None:
                    raise RuntimeError("native player timed out during replay")
                raise RuntimeError(
                    f"native player failed to replay, exit status {proc.returncode}"
                )
            return done.result()
        finally:
            if proc.returncode is None:
                try:
                    proc.kill()
                except ProcessLookupError:
                    pass
            await finished
            done.cancel()


async def replay(folder, packages):
    if not packages:
        raise ValueError("a control package is required")
    ((_, scenario, game, frames),) = capture_games(folder)
    if not frames.resolve().is_relative_to(folder.resolve()):
        raise ValueError("capture frames are outside the case directory")
    transcript = frames / "exchanges.json"
    if transcript.is_symlink() or not transcript.is_file():
        raise ValueError("invalid duel transcript path")
    exchanges = load(transcript)
    validate(frames, exchanges, game["wire_ticks"])
    result = {
        "case": game["name"],
        "sha": game["sha"],
        "start": game["start"],
        "requests": len(exchanges),
        "runs": [],
    }
    for idx, package in enumerate(packages):
        report = await run(package, scenario["p2_bot"], frames, exchanges)
        if idx == 0 and (
            report["first_difference"] is not None
            or report["identical"] != len(exchanges)
        ):
            raise ValueError(
                f"control did not reproduce the recorded requests: {report}"
            )
        result["runs"].append({"package": str(package), **report})
    return result


async def batch(root, arenas):
    """Report which cases merit a new game. Reject missing or invalid captures."""
    profiles = [load_roster(arena) for arena in arenas]
    cases = []
    changed = []
    for folder in sorted(p for p in root.iterdir() if p.is_dir()):
        (row,) = load(folder / "arena.json")["scenarios"]
        if (
            row["id"] != folder.name
            or not row.get("two_base_valid")
            or row.get("two_base_errors")
        ):
            raise ValueError(f"invalid two-base case {folder.name}")
        packages = [
            entrypoint(arena, roster[row["p1_bot"]])
            for arena, roster in zip(arenas, profiles, strict=True)
        ]
        case = await replay(folder, packages)
        if any(r["first_difference"] is not None for r in case["runs"][1:]):
            changed.append(case["case"])
        cases.append(case)
    if not cases:
        raise ValueError("no recorded cases")
    return {"changed": changed, "cases": cases}


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("case", type=Path)
    p.add_argument("control", type=Path)
    p.add_argument("alternates", nargs="+", type=Path)
    p.add_argument(
        "--batch",
        action="store_true",
        help="pass a two-base run directory and trusted arena roots instead of executables",
    )
    p.add_argument("--out", type=Path)
    args = p.parse_args()
    compare_cases = batch if args.batch else replay
    report = asyncio.run(compare_cases(args.case, [args.control, *args.alternates]))
    output = json.dumps(report, indent=2)
    if args.out:
        args.out.write_text(output)
    else:
        print(output)
