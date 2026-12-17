"""Render timestamped casualty maps, or use native SC2 footage on a graphics host."""

import argparse
import fcntl
import hashlib
import math
import os
import subprocess
import sys
import tempfile
from collections import Counter
from functools import lru_cache
from pathlib import Path

from clips import WORKERS, cues
from games import clock, document, unit_label
from play_review import TRACKER_VERSION, encode, parse, save

HOME = Path(__file__).resolve().parent
ROOT = HOME / "runtime"
FPS = 22.4
MINT = "#69e1bf"
CORAL = "#ff9c7c"


@lru_cache(maxsize=20)
def font(size, bold=False):
    from PIL import ImageFont

    weight = "Bold" if bold else "Regular"
    return ImageFont.truetype(f"/usr/share/fonts/truetype/lato/Lato-{weight}.ttf", size)


def layout(g, job, t):
    from PIL import Image, ImageDraw

    im = Image.new("RGB", (960, 540), "#101d27")
    d = ImageDraw.Draw(im)

    def label(x, y, s, size=18, color="#f1f7fa", bold=False):
        d.text((x, y), s, fill=color, font=font(size, bold))

    label(24, 12, job["title"], 23, bold=True)
    label(850, 10, clock(t), 25, MINT, True)
    d.rectangle((20, 58, 603, 500), fill="#0b151d")
    cx, cy = job["focus_hint"]
    scale = job.get("scale", 9)

    def xy(x, y):
        return round(312 + (x - cx) * scale), round(279 - (y - cy) * scale)

    for x in range(0, 256, 4):
        for y in range(0, 256, 4):
            a, b = xy(x, y)
            if 25 < a < 600 and 64 < b < 495:
                d.point((a, b), fill="#577283")
    for a in range(1, 4):
        rad = 6 * scale * a
        if rad > 210:
            break
        d.ellipse((312 - rad, 279 - rad, 312 + rad, 279 + rad), outline="#1a303a")
    labels = []
    for born, p, n, x, y, done, gone, _ in g["buildings"]:
        if born > t or (gone and gone <= t):
            continue
        a, b = xy(x, y)
        if not (31 < a < 592 and 71 < b < 485):
            continue
        col = MINT if p == 1 else CORAL
        d.rectangle(
            (a - 7, b - 7, a + 7, b + 7),
            outline=col,
            fill=col if done is not None and done <= t else None,
            width=2,
        )
        if n.startswith("CreepTumor"):
            continue
        if not any(abs(a - i) < 128 and abs(b - j) < 23 for i, j in labels):
            label(min(a + 10, 465), b - 11, unit_label(n)[:17], 15, col)
            labels.append((a, b))
    if "order" in job:
        ox, oy, caption = job["order"]
        a, b = xy(ox, oy)
        gold = "#ffda80"
        d.ellipse((a - 11, b - 11, a + 11, b + 11), outline=gold, width=2)
        d.line((a, b - 11, a, 110), fill=gold, width=2)
        label(38, 74, caption, 21, gold, True)
    lost = {1: Counter(), 2: Counter()}
    for tick, p, name, x, y, _, _ in job["events"]:
        if tick > t:
            break
        lost[p][unit_label(name)] += 1
        if t - tick > 134:
            continue
        a, b = xy(x, y)
        col = MINT if p == 1 else CORAL
        radius = round(6 + min(1, (t - tick) / 20) * 14)
        if t - tick < 20:
            d.ellipse(
                (a - radius, b - radius, a + radius, b + radius), outline=col, width=2
            )
        for s in (-1, 1):
            d.line((a - 5, b - s * 5, a + 5, b + s * 5), fill=col, width=3)
    label(625, 63, "LOSSES IN THIS VIEW", 16, "#9ab6c7", True)
    for p, top in [(1, 99), (2, 283)]:
        col = MINT if p == 1 else CORAL
        label(625, top, g["names"][p - 1][:22], 22, col, True)
        label(878, top, str(sum(lost[p].values())), 23, col, True)
        items = lost[p].most_common()
        for i, (name, count) in enumerate(items[:4]):
            label(628, top + 37 + 29 * i, name[:23], 17)
            label(884, top + 37 + 29 * i, str(count), 17)
        if len(items) > 4:
            label(627, top + 151, f"+ {len(items) - 4} other types", 15, "#b6c9d5")
    label(626, 474, "×  Loss      □  Building site", 17, "#afc4d3")
    label(20, 507, "Replay events  /  " + g["map"][:30], 16, "#9fb9c9")
    d.rectangle((534, 518, 934, 522), fill="#364957")
    d.rectangle(
        (
            534,
            518,
            534
            + int(400 * (t - job["start_loop"]) / (job["stop"] - job["start_loop"])),
            522,
        ),
        fill=MINT,
    )
    return im


def tactical(game, job, video):
    start, stop = job["start_loop"], job["stop"]
    with tempfile.TemporaryDirectory(dir=video.parent) as scratch:
        tmp = Path(scratch) / video.name
        cmd = [
            "ffmpeg",
            "-v",
            "error",
            "-nostdin",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgb24",
            "-s",
            "960x540",
            "-r",
            "10",
            "-i",
            "pipe:0",
            "-an",
            "-c:v",
            "libx264",
            "-preset",
            "veryfast",
            "-threads",
            "2",
            "-crf",
            "19",
            "-pix_fmt",
            "yuv420p",
            "-movflags",
            "+faststart",
            str(tmp),
        ]
        duration = math.ceil((stop - start) / FPS * 10)
        with subprocess.Popen(cmd, stdin=subprocess.PIPE) as proc:
            for i in range(duration + 1):
                tick = round(start + (stop - start) * i / duration)
                frame = layout(game, job, tick)
                if i == round(duration * 0.75):
                    frame.save(tmp.with_suffix(".jpg"), quality=92)
                proc.stdin.write(frame.tobytes())
            proc.stdin.close()
            if proc.wait():
                raise RuntimeError("Video encoding failed")
        tmp.with_suffix(".jpg").replace(video.with_suffix(".jpg"))
        tmp.replace(video)


def prepare(root=ROOT):
    out = root / "highlights"
    out.mkdir(exist_ok=True)
    items = []
    used = set()
    for summary in sorted(
        (root / "runs").glob("*/candidate/summary.json"), reverse=True
    ):
        folder = summary.parents[1]
        meta = document(folder / "job.json")
        if meta.get("lane") in used:
            continue
        games = document(summary).get("matches", [])
        for row in games:
            path = Path(row.get("replay_path") or "")
            if (
                not path.is_file()
                or row.get("raw_result") not in ("Player1Win", "Player2Win")
                or row.get("timed_out")
                or row.get("exit_code") != 0
            ):
                continue
            result = "Win" if row["raw_result"] == "Player1Win" else "Loss"
            if len(items) == 1 and items[0]["result"] == result:
                continue
            key = hashlib.sha256(path.read_bytes()).hexdigest()
            info = out / (key + ".json")
            if document(info).get("tracker") != TRACKER_VERSION:
                game = parse(path)
                if game["names"][0] != row["bot1"]:
                    continue
                marks = cues(path)
                clash = next((c for c in marks if c["kind"] == "main_clash"), None)
                if not clash:
                    continue
                x, y = clash["x"], clash["y"]
                start = max(0, min(clash["focus_loop"] - 224, game["end"] - 448))
                stop = min(game["end"], start + 448)
                events = [
                    e
                    for e in game["kills"]
                    if start <= e[0] <= stop
                    and abs(e[3] - x) <= 29
                    and abs(e[4] - y) <= 21
                ]
                if len(events) < 4:
                    continue
                title = f"{row['bot1']} vs {row['bot2']}"
                job = {
                    "title": title,
                    "start_loop": start,
                    "stop": stop,
                    "focus_hint": [x, y],
                    "events": events,
                }
                count = Counter(e[1] for e in events)
                workers = sum(e[1] == 1 and e[2] in WORKERS for e in events)
                caption = f"{clock(start)} to {clock(stop)} · {count[1]} losses for {row['bot1']}, {count[2]} for {row['bot2']}."
                if workers:
                    caption += f" {workers} of ours were workers."
                save(
                    info,
                    encode(
                        dict(
                            job,
                            key=key,
                            tracker=TRACKER_VERSION,
                            replay_path=str(path),
                            result=result,
                            revision=meta["revision"],
                            caption=caption,
                        )
                    ),
                )
            items.append(document(info))
            used.add(meta["lane"])
            break
        if len(items) >= 3:
            break
    if items and items != document(out / "playlist.json").get("items"):
        save(out / "playlist.json", encode({"items": items}))
    return items


def order_review(spec, root=ROOT):
    """Render two annotated decisions over the same duration and local area."""
    import sqlite3

    folder = root / "highlights"
    folder.mkdir(exist_ok=True)
    database = (root / "play/archive.sqlite").resolve().as_uri() + "?mode=ro"
    duration = round(spec["seconds"] * FPS)
    if len(spec["examples"]) != 2 or not 0 < duration <= 60 * FPS:
        raise ValueError("Expected two examples and up to one minute of play")
    items = []
    with sqlite3.connect(database, uri=True) as db:
        for row in spec["examples"]:
            key = row["sha"]
            path = next(
                (
                    Path(p)
                    for (p,) in db.execute("select path from files where sha=?", (key,))
                    if Path(p).is_file()
                    and hashlib.sha256(Path(p).read_bytes()).hexdigest() == key
                ),
                None,
            )
            if not path:
                raise ValueError(f"Replay missing or changed: {key}")
            game = parse(path)
            start = row["loop"]
            end = start + duration
            if not 0 <= start < end <= game["end"]:
                raise ValueError("Incomplete replay window")
            x, y = row["center"]
            events = [
                e
                for e in game["kills"]
                if start <= e[0] <= end and abs(e[3] - x) <= 14 and abs(e[4] - y) <= 10
            ]
            # Keep the defender green across both clips regardless of lobby slot.
            if row["side"] == 2:
                game["names"].reverse()
                for e in game["buildings"] + events:
                    e[1] = 3 - e[1]
            job = {
                "title": row["title"],
                "start_loop": start,
                "stop": end,
                "focus_hint": [x, y],
                "scale": 19,
                "events": events,
                "order": row["order"],
            }
            name = hashlib.sha256(
                encode([TRACKER_VERSION, key, job]).encode()
            ).hexdigest()
            tactical(game, job, folder / (name + ".mp4"))
            losses = [sum(e[1] == side for e in events) for side in (1, 2)]
            items.append(dict(row, video=name, losses=losses))
    save(folder / "orders.json", encode(dict(spec, examples=items)))


def camera_track(events):
    """Follow a recorded fight even when a larger army is fighting elsewhere."""
    if not events:
        raise ValueError("Missing camera cues")
    # Choose a real event in the densest neighborhood of the next casualty.
    # Keep outlying losses across cliffs from dragging the camera between bases.
    samples = []
    for tick, _, _, x, y, *_ in events:
        local = [(a, b) for t, _, _, a, b, *_ in events
                 if abs(t - tick) <= 3 * FPS and math.hypot(x - a, y - b) <= 12]
        samples.append((tick, len(local), sum(a for a, _ in local) / len(local),
                        sum(b for _, b in local) / len(local)))

    def target(loop):
        _, _, x, y = max(samples, key=lambda p: p[1] / (1 + ((p[0] - loop) / (2 * FPS)) ** 2))
        return x, y
    return target


def render_job(job, folder, render):
    key = job["key"]
    if len(key) != 64 or any(c not in "0123456789abcdef" for c in key):
        raise ValueError("Invalid replay digest")
    file = folder / (key + ".game.mp4")
    stamp = folder / (key + ".camera")
    poster = file.with_suffix(".jpg")
    if stamp.is_file() and file.is_file() and file.stat().st_size and poster.is_file() and poster.stat().st_size:
        return
    with tempfile.TemporaryDirectory(dir=folder) as scratch:
        tmp = Path(scratch) / file.name
        if not stamp.is_file() or not file.exists() or not file.stat().st_size:
            replay = Path(job["replay_path"])
            if hashlib.sha256(replay.read_bytes()).hexdigest() != key:
                raise ValueError("Replay changed")
            render(
                replay_path=str(replay),
                out_video=tmp,
                out_png=tmp.with_suffix(".png"),
                title=job["title"],
                start_loop=job["start_loop"],
                step=2,
                fps=11,
                num_frames=(job["stop"] - job["start_loop"]) // 2,
                focus_hint=job["focus_hint"],
                camera_target=camera_track(job["events"]),
                camera_distance=34.0,
            )
        source = tmp if tmp.exists() else file
        subprocess.run(
            ["ffmpeg", "-nostdin", "-v", "error", "-xerror", "-i", str(source), "-f", "null", "-"],
            check=True, timeout=90,
        )
        # A poster must come from the same game footage, including on upgrades.
        frame = tmp.with_suffix(".jpg")
        subprocess.run(
            ["ffmpeg", "-nostdin", "-v", "error", "-i", str(source),
             "-frames:v", "1", "-q:v", "2", str(frame)], check=True, timeout=30,
        )
        frame.replace(poster)
        if source == tmp:
            tmp.replace(file)
        stamp.touch()


def native(items):
    if not Path("/dev/dri").exists():
        raise RuntimeError("SC2 requires a graphics device for native rendering")
    sys.path[:0] = [
        str(Path.home() / "repos/mothman-sc2-bot/tools/iteration-loop"),
        str(HOME.parent / "pylibs"),
    ]
    os.environ.setdefault("PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION", "python")
    from sc2_3d_renderer import render_replay_clip_sync

    folder = ROOT / "highlights"
    failures = []
    with (folder / "render.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        for job in items:
            try:
                render_job(job, folder, render_replay_clip_sync)
            except Exception as error:  # noqa: BLE001 - retry each replay independently
                failures.append(job.get("key"))
                print(job.get("title"), error, file=sys.stderr)
    if failures:
        raise RuntimeError(f"Unable to render {len(failures)} highlights")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--native", action="store_true")
    parser.add_argument("--playlist", action="store_true", help="Render the published highlights without rescanning games")
    parser.add_argument(
        "--orders", type=Path, help="Pair of annotated local replay moments"
    )
    opts = parser.parse_args()
    if opts.orders:
        order_review(document(opts.orders))
        sys.exit(0)
    if opts.playlist:
        items = document(ROOT / "highlights/playlist.json").get("items", [])
        if items:
            native(items)
        sys.exit(0)
    selected = prepare()
    if opts.native:
        native(selected)
