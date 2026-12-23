#!/usr/bin/env python3
"""Run inside the offline SC2 container. Only the host controls the game."""

import asyncio
import json
import os
import sys
from contextlib import asynccontextmanager


@asynccontextmanager
async def player(binary, port, args):
    from aiohttp import web

    ready = asyncio.get_running_loop().create_future()
    finished = asyncio.Event()

    async def connect(request):
        socket = web.WebSocketResponse(compress=False)
        await socket.prepare(request)
        ready.set_result(socket)
        await finished.wait()
        return socket

    app = web.Application()
    app.router.add_get("/sc2api", connect)
    runner = web.AppRunner(app, access_log=None)
    await runner.setup()
    await web.TCPSite(runner, "127.0.0.1", port).start()
    argv = list(args)
    argv[argv.index("--GamePort") + 1] = str(port)
    env = os.environ.copy()
    if binary == "/shadow" and "MOTHMAN_REPLAY" in env:
        env["MOTHMAN_REPLAY"] = "/tmp/shadow.SC2Replay"
    proc = await asyncio.create_subprocess_exec(
        binary, *argv, env=env, stdout=asyncio.subprocess.PIPE
    )
    output = asyncio.create_task(proc.communicate())
    try:
        await asyncio.wait(
            [output, ready], timeout=20, return_when=asyncio.FIRST_COMPLETED
        )
        if not ready.done():
            raise RuntimeError(f"{binary} did not connect")
        yield ready.result(), proc, output
    finally:
        if proc.returncode is None:
            proc.kill()
        await output
        finished.set()
        await runner.cleanup()


async def finish(proc, output):
    stdout, _ = await asyncio.wait_for(output, 10)
    if proc.returncode:
        raise RuntimeError(f"player exited with status {proc.returncode}")
    return json.loads(stdout)


async def compare(engine, control, shadow):
    from aiohttp import WSMsgType
    from google.protobuf.json_format import MessageToDict
    from s2clientprotocol import sc2api_pb2 as sc

    host, proc, output = control
    other, alternate, alternate_output = shadow
    tick = None
    same = 0
    difference = None
    while True:
        message = await host.receive(timeout=20)
        if message.type != WSMsgType.BINARY:
            break
        request = message.data
        if difference is None:
            proposed = await other.receive_bytes(timeout=20)
            if proposed == request:
                same += 1
            else:
                difference = {
                    "tick": tick,
                    "host": MessageToDict(sc.Request.FromString(request)),
                    "shadow": MessageToDict(sc.Request.FromString(proposed)),
                }
                alternate.kill()
        await engine.send_bytes(request)
        reply = await engine.receive_bytes(timeout=20)
        if difference is None:
            if sc.Request.FromString(request).HasField("observation"):
                tick = sc.Response.FromString(reply).observation.observation.game_loop
            await other.send_bytes(reply)
        await host.send_bytes(reply)
    report = await finish(proc, output)
    if difference is None:
        await finish(alternate, alternate_output)
    report["shadow"] = {"identical_requests": same, "first_difference": difference}
    return report


async def main(args):
    import aiohttp

    async with aiohttp.ClientSession() as session:
        for attempt in range(100):
            try:
                engine = await session.ws_connect(
                    "http://127.0.0.1:5001/sc2api", max_msg_size=128 << 20
                )
                break
            except aiohttp.ClientConnectorError:
                if attempt == 99:
                    raise
                await asyncio.sleep(0.2)
        async with (
            engine,
            player("/control", 8081, args) as host,
            player("/shadow", 8082, args) as other,
        ):
            return await compare(engine, host, other)


if __name__ == "__main__":
    print(json.dumps(asyncio.run(main(sys.argv[1:]))))
