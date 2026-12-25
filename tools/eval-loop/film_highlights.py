"""Index browser-playable recordings from the local replay highlight archive."""

import hashlib
import json
import re
import subprocess
from datetime import UTC, datetime
from functools import lru_cache
from pathlib import Path

from clips import ReplayCueError, _streams

DIGEST = re.compile(r"[0-9a-f]{64}")
RESULTS = {1: "Win", 2: "Loss", 3: "Tie"}
RACES = {"Protoss", "Terran", "Zerg", "Random"}
FILETIME_UNIX = 11644473600


def read_sidecar(path):
    try:
        value = json.loads(path.read_text())
    except (ValueError, OSError):
        return {}
    return value if isinstance(value, dict) else {}


def bytes_hash(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


@lru_cache(maxsize=512)
def _video_frames(path, modified_ns, size):
    """Cache the probe across gallery requests while the file is unchanged."""
    del modified_ns, size
    try:
        output = subprocess.run(
            [
                "ffprobe",
                "-v",
                "error",
                "-select_streams",
                "v:0",
                "-show_entries",
                "stream=codec_name,nb_frames,avg_frame_rate,width,height",
                "-of",
                "json",
                str(path),
            ],
            check=True,
            capture_output=True,
            timeout=4,
        )
        stream = json.loads(output.stdout)["streams"][0]
        numerator, denominator = map(int, stream["avg_frame_rate"].split("/"))
        if (
            stream["codec_name"] == "h264"
            and min(stream["width"], stream["height"], numerator, denominator) > 0
        ):
            return int(stream["nb_frames"]), numerator / denominator
    except (
        OSError,
        subprocess.SubprocessError,
        KeyError,
        IndexError,
        ValueError,
        TypeError,
    ):
        return None
    return None


@lru_cache(maxsize=512)
def _replay_details(replay, modified_ns, size):
    del modified_ns, size
    with _streams(replay) as (archive, header, protocol):
        details = protocol.decode_replay_details(archive.read_file("replay.details"))
    return (
        bytes_hash(replay),
        header["m_elapsedGameLoops"],
        details["m_title"].decode(),
        details.get("m_timeUTC", 0) // 10000000 - FILETIME_UNIX,
        details["m_playerList"],
    )


def _recorded(value, replay_time, video):
    if isinstance(value, int) and value > 0:
        return value
    if isinstance(value, str):
        try:
            return int(datetime.fromisoformat(value).astimezone(UTC).timestamp())
        except ValueError:
            pass
    return replay_time if replay_time > 0 else int(video.stat().st_mtime)


def _entry(metadata, video, poster, featured):
    title = metadata.get("title")
    if not isinstance(title, str):
        return None
    name, opponent = title.split(" vs ", 1)
    replay = Path(metadata["replay_path"]).resolve(strict=True)
    replay_stat = replay.stat()
    actual_digest, total, map_name, recorded, players = _replay_details(
        replay,
        replay_stat.st_mtime_ns,
        replay_stat.st_size,
    )
    expected = metadata.get("sha", metadata.get("key"))
    if (
        not isinstance(expected, str)
        or not DIGEST.fullmatch(expected)
        or expected != actual_digest
    ):
        return None
    player_by_name = {p["m_name"].decode(): p for p in players}
    if len(players) != 2 or set(player_by_name) != {name, opponent}:
        return None
    player, rival = player_by_name[name], player_by_name[opponent]
    race, enemy = player["m_race"].decode(), rival["m_race"].decode()
    if race not in RACES or enemy not in RACES:
        return None
    result = RESULTS.get(player["m_result"])
    expected_result = metadata.get("result", result)
    if not isinstance(expected_result, str) or result != expected_result.capitalize():
        return None
    match_id = metadata.get("match_id")
    if not featured and match_id is None and "_vs_" not in replay.name:
        return None
    start = metadata["start_loop"]
    step = metadata.get("step", 2)
    hold = metadata.get("hold_frames", 8)
    if not all(type(n) is int for n in (start, step, hold)) or step < 1 or hold < 0:
        return None
    stat = video.stat()
    timing = _video_frames(video, stat.st_mtime_ns, stat.st_size)
    if timing is None:
        return None
    frames, fps = timing
    captured = frames - hold
    end = start + (captured - 1) * step
    if not 0 <= start < end <= total:
        return None
    if "end_loop" in metadata and metadata["end_loop"] != end:
        return None
    if "stop" in metadata and not end < metadata["stop"] <= end + step:
        return None

    identity = f"{actual_digest}/{start}/{end}"
    focus = metadata.get("focus_hint") or []
    row = {
        "key": hashlib.sha256(identity.encode()).hexdigest()[:24],
        "name": title,
        "description": f"vs {opponent}"
        + (f": {metadata['caption']}" if metadata.get("caption") else ""),
        "collection": "Ladder",
        "category": metadata.get("category", "match-highlight"),
        "race": race,
        "enemy": enemy,
        "result": result,
        "reason": metadata.get("reason", "Played game"),
        "start": start,
        "end": end,
        "p1": {},
        "p2": {},
        "center": focus,
        "fronts": [],
        "replay": str(replay),
        "sha": actual_digest,
        "map": map_name,
        "rev": metadata.get("revision", ""),
        "recorded": _recorded(metadata.get("recorded"), recorded, video),
        "video": str(video),
        "poster": str(poster),
        "player_slot": 1 if player is players[0] else 2,
        "video_fps": fps,
        "video_step": step,
        "video_frames": captured,
    }
    if type(match_id) is int and match_id > 0:
        row["match_id"] = match_id
    return row


def highlights(runtime: Path) -> list[dict]:
    """Return verified match clips, ordered by the date they were played."""
    rows = {}
    runtime = runtime.resolve()
    for folder in (runtime / "drill-gallery/featured", runtime / "highlights"):
        featured = folder.name == "featured"
        for video in sorted(folder.glob("*.game.mp4")):
            if not video.is_file():
                continue
            stem = video.name.removesuffix(".game.mp4")
            metadata = read_sidecar(folder / (stem + ".json"))
            if not metadata:
                continue
            poster = next(
                (
                    video.with_suffix(suffix)
                    for suffix in (".jpg", ".png")
                    if video.with_suffix(suffix).is_file()
                    and video.with_suffix(suffix).stat().st_size > 0
                ),
                None,
            )
            if poster is None:
                continue
            try:
                row = _entry(metadata, video, poster, featured)
            except (KeyError, OSError, TypeError, ValueError, ReplayCueError):
                continue
            if row:
                rows.setdefault(row["key"], row)
    return sorted(rows.values(), key=lambda row: (-row["recorded"], row["key"]))
