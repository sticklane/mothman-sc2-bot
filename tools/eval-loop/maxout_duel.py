"""Run a frozen Rust macro build against its idle SC2 participant."""

import json
import math
import os
import subprocess
import uuid
from pathlib import Path

from maxout_books import RACE_KEYS, _references
from native_duel import RUN_DUEL
from native_match import RACES, publish_replay, replay_capture
from native_opening import IMAGE, SC2, SC2_HOME, sha256

CAPS = (540, 260, 900)
POLICY_FLAGS = (
    "gas",
    "expand",
    "support_tech",
    "wait_for_support",
    "rush_goal",
    "macro_greed",
    "timing_attack",
    "twelve_pool",
    "auto_opening",
)


def macro_book(race, opponent):
    """Select the exact catalog ID for a pinned standard matchup."""
    races = RACE_KEYS.get(race), RACE_KEYS.get(opponent)
    books, _ = _references()
    book = books.get(f"{races[0]}v{races[1]}") if all(races) else None
    if book is None:
        raise ValueError(f"no standard macro book for {race} vs {opponent}")
    return book["id"]


def validate(stdout, seed, race, opponent, limit, *, play_book=None):
    records = stdout.splitlines()
    if len(records) != 2:
        raise ValueError("expected a host report and one idle guest report")
    host, guest = (json.loads(record) for record in records)
    verify(host, guest, seed, race, opponent, limit, play_book=play_book)
    return {"host": host, "guest": guest}


def verify(host, guest, seed, race, opponent, limit, *, play_book=None):
    expected = {
        "mode": "host",
        "seed": seed,
        "requested": race,
        "caps": list(CAPS),
        "maxout": True,
        "loop_limit": limit,
    }
    if not isinstance(host, dict) or any(
        type(host.get(key)) is not type(value) or host[key] != value
        for key, value in expected.items()
    ):
        raise ValueError("maxout host report differs from the requested settings")
    actual = host.get("race")
    if actual not in RACES[:-1] or (race != "Random" and actual != race):
        raise ValueError("unexpected resolved host race")
    if play_book is None:
        if "play_book" in host:
            raise ValueError("unexpected maxout macro book")
    elif (
        play_book != macro_book(race, opponent)
        or host.get("play_book") != play_book
        or host.get("opponent_requested") != opponent
    ):
        raise ValueError(
            "maxout macro book or declared matchup differs from the request"
        )

    result = host.get("result")
    tick = host.get("end_tick")
    checkpoints = host.get("checkpoints")
    if (
        result not in ("Maxed", "Limit")
        or type(tick) is not int
        or not 0 <= tick <= limit
        or (result == "Limit" and tick != limit)
        or not isinstance(checkpoints, list)
        or not checkpoints
        or not isinstance(host.get("stats"), dict)
    ):
        raise ValueError("invalid maxout host outcome")
    terminal = checkpoints[-1]
    if not isinstance(terminal, dict) or terminal.get("tick") != tick:
        raise ValueError("missing terminal maxout checkpoint")
    if result == "Maxed" and (terminal.get("used"), terminal.get("cap")) != (200, 200):
        raise ValueError("Maxed requires 200 used supply out of 200 at the final tick")

    if (
        not isinstance(guest, dict)
        or guest.get("mode") != "idle"
        or guest.get("requested") != opponent
        or type(guest.get("actions")) is not int
        or guest["actions"] != 0
        or type(guest.get("end_tick")) is not int
        or guest["end_tick"] != min(tick + 4, limit)
    ):
        raise ValueError("invalid idle guest report")
    if host["stats"].get("first_contact") is not None or any(
        sample.get("enemy") != 0 for sample in checkpoints
    ):
        raise ValueError("enemy contact invalidates an unchallenged drill")


def run(
    binary,
    map_path,
    seed,
    race,
    opponent,
    policy,
    limit,
    replay,
    timeout=480,
    *,
    play_book=None,
):
    """Run one maxout fixture and publish a validated replay."""
    if (
        type(seed) is not int
        or not 0 < seed < 2**32
        or race not in RACES
        or opponent not in RACES
        or type(limit) is not int
        or not 0 < limit < 2**32
        or limit % 4
        or type(timeout) not in (int, float)
        or not math.isfinite(timeout)
        or timeout <= 0
    ):
        raise ValueError("invalid maxout seed, races, loop limit or timeout")
    if (
        not isinstance(policy, dict)
        or policy.keys() - set(POLICY_FLAGS)
        or any(type(value) is not bool for value in policy.values())
        or not policy.get("gas")
        or not policy.get("expand")
    ):
        raise ValueError(
            "expected a supported maxout macro policy with gas and expansion"
        )

    if play_book is not None and (
        play_book != macro_book(race, opponent)
        or any(
            policy.get(flag) for flag in ("rush_goal", "twelve_pool", "auto_opening")
        )
    ):
        raise ValueError("maxout macro book requires its pinned standard matchup")

    binary, map_path = Path(binary).resolve(), Path(map_path).resolve()
    if ":" in str(binary) or not binary.is_file() or not os.access(binary, os.X_OK):
        raise ValueError("expected a frozen executable")
    if ":" in str(map_path) or map_path.suffix != ".SC2Map" or not map_path.is_file():
        raise ValueError("expected an SC2Map file")
    if replay is None or Path(replay).suffix != ".SC2Replay":
        raise ValueError("expected an SC2Replay output path")
    binary_digest, map_digest = sha256(binary), sha256(map_path)
    arena = map_path.parent.parent
    name = f"mothman-maxout-{uuid.uuid4().hex}"
    command = [
        "podman",
        "run",
        "--rm",
        "--name",
        name,
        "--network",
        "none",
        "--pull=never",
        "--workdir",
        SC2_HOME,
        "--entrypoint",
        "/bin/sh",
        "-v",
        f"{binary}:/matchplay:ro",
        "-v",
        f"{map_path}:{SC2_HOME}/Maps/{map_path.name}:ro",
        IMAGE,
        "-c",
        RUN_DUEL,
        "maxout-duel",
        SC2,
        map_path.name,
        str(seed),
        race,
        opponent,
        "/matchplay",
        "",
        "",
        "--maxout",
        "--caps",
        *map(str, CAPS),
        "--loop-limit",
        str(limit),
        *(f"--{flag.replace('_', '-')}" for flag in POLICY_FLAGS if policy.get(flag)),
    ]
    if play_book is not None:
        command.extend(("--maxout-book", play_book))
    with replay_capture(command, replay, arena) as capture:
        try:
            result = subprocess.run(
                command, check=True, timeout=timeout, stdout=subprocess.PIPE, text=True
            )
        except (subprocess.TimeoutExpired, KeyboardInterrupt):
            try:
                subprocess.run(
                    ["podman", "rm", "--force", name],
                    timeout=15,
                    check=False,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
            except (OSError, subprocess.TimeoutExpired):
                pass
            raise
        report = validate(
            result.stdout, seed, race, opponent, limit, play_book=play_book
        )
        if sha256(binary) != binary_digest or sha256(map_path) != map_digest:
            raise ValueError(
                "the frozen maxout executable or map changed during the run"
            )
        return {
            **report,
            "map": map_path.name,
            "map_sha256": map_digest,
            "binary_sha256": binary_digest,
            **publish_replay(*capture),
        }
