"""Read a local film-room library and serve seekable game excerpts."""

import json
import re
from pathlib import Path


def library(root, index, *, latest_only=False):
    from film_highlights import highlights

    bonus = root / "featured-drills/index.json"
    experiments = json.loads(bonus.read_bytes())["clips"] if bonus.is_file() else []
    ladder = highlights(root.parent)
    for g in ladder:
        g["format"] = "mp4"
    live_path = root / "live-duels/index.json"
    live = json.loads(live_path.read_bytes())["clips"] if live_path.is_file() else []
    pro_cmp_path = root / "pro-comparison/index.json"
    pro_cmp = (
        json.loads(pro_cmp_path.read_bytes())["clips"]
        if pro_cmp_path.is_file()
        else []
    )
    clips = pro_cmp + live + experiments + ladder + index["clips"]
    rows = {g["key"]: g for g in clips}
    if len(rows) != len(clips):
        raise ValueError("Duplicate clip key")
    # A local playlist can link a ladder incident to its control and candidate.
    playlist = root / "playlist.json"
    if playlist.is_file():
        order = json.loads(playlist.read_bytes())
        for g in clips:
            key = g.get("match_id", g["key"])
            if key in order:
                g["position"] = order.index(key) + 1
        if latest_only and order:
            rows = {
                k: v for k, v in rows.items() if v.get("position") is not None
            }
        rows = dict(
            sorted(rows.items(), key=lambda kv: kv[1].get("position", len(order) + 1))
        )
    elif latest_only and pro_cmp:
        rows = {g["key"]: g for g in pro_cmp}
    return rows


def videos(rows):
    return {
        key: {
            "first": r["start"],
            "last": r["end"],
            "step": r["video_step"],
            "site": None,
            "bytes": Path(r["video"]).stat().st_size,
        }
        for key, r in rows.items()
        if r.get("format") == "mp4"
    }


def span(header, size):
    if not header:
        return 0, size - 1
    m = re.fullmatch(r"bytes=(\d*)-(\d*)", header)
    if not m or not any(m.groups()):
        raise ValueError("Invalid byte range")
    a, b = m.groups()
    start = int(a) if a else max(0, size - int(b))
    end = min(int(b), size - 1) if a and b else size - 1
    if not 0 <= start <= end < size:
        raise ValueError("Unsatisfiable byte range")
    return start, end


def movie(handler, path):
    size = path.stat().st_size
    header = handler.headers.get("Range")
    try:
        start, end = span(header, size)
    except ValueError:
        handler.send_response(416)
        handler.send_header("Content-Range", f"bytes */{size}")
        handler.end_headers()
        return
    handler.send_response(206 if header else 200)
    if header:
        handler.send_header("Content-Range", f"bytes {start}-{end}/{size}")
    handler.send_header("Accept-Ranges", "bytes")
    handler.send_header("Content-Length", str(end - start + 1))
    handler.send_header("Content-Type", "video/mp4")
    handler.send_header("Cache-Control", "private, max-age=86400")
    handler.end_headers()
    with path.open("rb") as source:
        source.seek(start)
        try:
            while source.tell() <= end:
                data = source.read(min(128 * 1024, end - source.tell() + 1))
                if not data:
                    break
                handler.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass
