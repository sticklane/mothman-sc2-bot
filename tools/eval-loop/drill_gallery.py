"""Index recorded tactical drills, render native WebPs and host a local review.

Run render for all cameras, or views to backfill only the extra cameras.
The primary WebP keeps the original clip key. Additional WebPs use the key
plus a one-based front number, e.g. <key>-2.webp. All share one replay clock.
"""

import argparse
import hashlib
import importlib.util
import json
import math
import os
import re
import shutil
import sqlite3
import sys
import threading
import time
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from functools import lru_cache
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import film_copy
import film_feedback
import film_media
from drill_camera import opening, refocus

TOOLS = Path(__file__).resolve().parents[1]
ARENA = Path.home() / "sc2-local-arena"
RUNTIME = ARENA / "eval-loop/runtime"
ROOT = RUNTIME / "drill-gallery"
sys.path.append(str(ARENA / "pylibs"))
sys.path.append(str(TOOLS / "iteration-loop"))
FPS = 22.4


def save(file, data):
    tmp = file.with_suffix(f".{os.getpid()}.tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False))
    tmp.replace(file)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def replay_index(folder):
    from clips import _streams

    games = defaultdict(list)
    for f in (*folder.glob("arena_dummy_*.SC2Replay"), *folder.glob("arena_self_*.SC2Replay")):
        match = re.search(r"(Protoss|Terran|Zerg)_vs_(Protoss|Terran|Zerg)_", f.name)
        if match:
            try:
                with _streams(f) as (_, header, _):
                    games[(*match.groups(), header["m_elapsedGameLoops"])].append(f)
            except Exception as e:  # noqa: BLE001 - malformed third-party archives
                print("Unreadable replay", f, e, flush=True)
    return games


@lru_cache(maxsize=1)
def arena():
    spec = importlib.util.spec_from_file_location(
        "review_arena", TOOLS / "sc2-tactics-arena.py"
    )
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def paired_replays(path, rounds, games, map_name):
    # With a fixed duel seed the arena starts a new replay per scenario.
    # Rebuild its ordering only when the complete batch agrees with the archive.
    cases = path.parent / "cases.json"
    if not cases.is_file() or not all(g.get("duel_seed") is not None for g in rounds):
        return {}
    specs = arena().load_scenarios(str(cases))
    rows = {g["id"]: g for g in rounds}
    if set(rows) != {s.id for s in specs} or len(specs) != len(rounds):
        return {}
    result = {}
    for _, race, enemy, index, batch in arena().partition_duel_batches(
        specs, 1, map_name
    ):
        name = batch[0].id
        file = (
            path.parent
            / "replays"
            / f"arena_{rows[name].get('opponent_mode', 'dummy')}_{race}_vs_{enemy}_b{index}.SC2Replay"
        )
        if file not in games.get((race, enemy, rows[name]["end_loop"]), []):
            return {}
        result[name] = file
    return result


def recording(row, folder, games, counts):
    for field in ("fight_replay", "breach_replay"):
        if row.get(field):
            f = folder / Path(row[field]).name
            if f.is_file() and row.get(field + "_sha256") == digest(f):
                return f
    if row.get("fight_replay") or row.get("breach_replay"):
        return None
    key = row["race"], row["enemy_race"], row["end_loop"]
    choices = games.get(key, [])
    if counts[key] == 1 and len(choices) == 1:
        return choices[0]


def reports(runtime):
    for root in ("runs", "order-trials"):
        for kind in ("candidate", "baseline"):
            yield from (runtime / root).glob(f"*/{kind}/arena.json")
    for file in (runtime / "checks").rglob("result.json"):
        if (file.parent / "replays").is_dir():
            yield file


def map_name(replay, default):
    # Arena batches can override the report's default map for individual drills.
    match = re.fullmatch(r"arena_(?:dummy|self)_(.+)_(?:Protoss|Terran|Zerg)_vs_.*", replay.name)
    return match[1] + ".SC2Map" if match else Path(default).name


def recorded_map(title, default, maps):
    # Standalone drills can predate the command manifest. SC2's title omits
    # the file version, so only infer one when the match is unambiguous.
    def slug(name):
        return re.sub(r"[^a-z0-9]", "", name.lower())

    choices = [
        m.name
        for m in maps.glob("*.SC2Map")
        if slug(re.sub(r"_v[0-9]+$", "", m.stem)) == slug(title)
    ]
    return choices[0] if len(choices) == 1 else default


def describe(file, report, row, replay, catalog):
    name = row["id"]
    start, end = row["start_loop"], row["end_loop"]
    fights = (row.get("concurrent") or {}).get("fights", [])
    fronts = [
        {
            "xy": g["site"],
            "result": g["result"],
            "first": g.get("first_damage"),
            "last": g.get("last_damage"),
        }
        for g in fights
    ]
    winner = row.get("winner")
    result = {"Mothman": "Win", "MicroDummy": "Loss", "Mothman-P1": "Win", "Mothman-P2": "Loss"}.get(winner, "Draw")
    fingerprint = digest(replay)
    key = hashlib.sha256(f"{name}/{fingerprint}/{start}/{end}".encode()).hexdigest()[
        :24
    ]
    return {
        "key": key,
        "name": name,
        "description": row.get("description") or name,
        **({"controllers": [row["p1_bot"], row["p2_bot"]]}
           if row.get("opponent_mode")=="self" and row.get("p1_bot") and row.get("p2_bot") else {}),
        "collection": "Catalog" if name in catalog else "Additional",
        "category": row.get("category") or "Other",
        "race": row["race"],
        "enemy": row["enemy_race"],
        "result": result,
        "reason": row.get("win_type"),
        "start": start,
        "end": end,
        "p1": row.get("p1_start_types"),
        "p2": row.get("p2_start_types"),
        "center": [row.get("arena_cx"), row.get("arena_cy")],
        "fronts": fronts,
        "replay": str(replay.resolve()),
        "sha": fingerprint,
        "report": str(file.resolve()),
        "map": map_name(replay, report["map"]),
        "rev": report.get("rev_id") or report.get("commit_id"),
        "recorded": int(replay.stat().st_mtime),
    }


def standalone(runtime, existing):
    # Early experiments contain one replay and one streamed result. The clock
    # includes a variable setup period. Recover the actual release from the end.
    from clips import _streams

    paths = list((runtime / "checks").rglob("stream.jsonl"))
    paths.sort(
        key=lambda f: ((f.parent / "duel.json").is_file(), f.stat().st_mtime),
        reverse=True,
    )
    for path in paths:
        folder = path.parent
        games = list((folder / "replays").glob("arena_*.SC2Replay"))
        if len(games) != 1:
            continue
        lines = path.read_text().splitlines()
        if len(lines) != 1:
            continue
        row = json.loads(lines[0])
        name = row.get("id")
        if not name or name in existing or row.get("error"):
            continue
        f = games[0]
        if f"{row['race']}_vs_{row['enemy_race']}" not in f.name:
            continue
        report = {"map": "AcropolisAIE.SC2Map", "rev_id": row.get("rev_id")}
        cmd = folder / "command.json"
        if cmd.is_file():
            args = json.loads(cmd.read_text())
            if "--map" in args:
                report["map"] = args[args.index("--map") + 1]
        with _streams(f) as (archive, header, protocol):
            end = header["m_elapsedGameLoops"]
            title = protocol.decode_replay_details(archive.read_file("replay.details"))[
                "m_title"
            ]
            report["map"] = recorded_map(title.decode(), report["map"], ARENA / "maps")
            detail = folder / "duel.json"
            if detail.is_file():
                saved = json.loads(detail.read_text())["scenarios"]
                if (
                    len(saved) == 1
                    and saved[0].get("id") == name
                    and saved[0].get("end_loop") == end
                ):
                    row.update(saved[0])
            if not row.get("end_loop"):
                duration = row.get("elapsed_frames") or row.get("loops_simulated")
                if not duration or duration > end:
                    continue
                start = end - duration
                row.update(start_loop=start, end_loop=end)
                # Anchor the observer on the earliest opposing-player kill.
                # If neither player lost a unit, follow the staged enemy spawn.
                spawns = [Counter(), Counter()]
                points = []
                first = None
                events = list(protocol.decode_replay_tracker_events(
                    archive.read_file("replay.tracker.events")
                ))
                for event in events:
                    t = event["_gameloop"]
                    side = event.get("m_controlPlayerId")
                    if (
                        event["_event"].endswith("SUnitBornEvent")
                        and side in (1, 2)
                        and abs(t - start) <= 12
                    ):
                        unit = event["m_unitTypeName"].decode(errors="replace")
                        spawns[side - 1][unit] += 1
                        if side == 2:
                            points.append([event["m_x"], event["m_y"]])
                    if (
                        t >= start
                        and first is None
                        and event["_event"].endswith("SUnitDiedEvent")
                        and event.get("m_killerPlayerId") in (1, 2)
                    ):
                        first = (event["m_x"], event["m_y"])
                x, y = first or (points[0] if points else (80, 88))
                # A setup Broodling can die before either army arrives.
                # Keep the renderer's local tracking window on the deployed units.
                target = refocus(
                    {"center": [x, y], "start": start, "category": row.get("category")},
                    opening(events, max(24, start)),
                )
                if target:
                    x, y = target
                row.update(
                    arena_cx=x,
                    arena_cy=y,
                    p1_start_types=spawns[0],
                    p2_start_types=spawns[1],
                )
                label = " vs ".join(
                    ", ".join(f"{n} {unit}" for unit, n in group.most_common(5)) or race
                    for group, race in zip(spawns, [row["race"], row["enemy_race"]])
                )
                row["description"] = label
        yield describe(path, report, row, f, set())


def inventory(runtime, root):
    root.mkdir(parents=True, exist_ok=True)
    catalog = {
        x["id"]
        for x in json.loads((TOOLS / "arena-scenarios.json").read_text())["scenarios"]
    }
    pending = set(catalog)
    rows = {}
    for path in sorted(reports(runtime), key=lambda f: f.stat().st_mtime, reverse=True):
        folder = path.parent / "replays"
        if not folder.is_dir():
            continue
        data = json.loads(path.read_text())
        rounds = [
            r
            for r in data.get("scenarios", [])
            if r.get("end_loop")
            and r.get("start_loop") is not None
            and r.get("enemy_race")
            and not r.get("error")
        ]
        if not rounds:
            continue
        pending.update(r["id"] for r in rounds)
        needed = [r for r in rounds if r["id"] not in rows]
        if not needed:
            continue
        counts = Counter((r["race"], r["enemy_race"], r["end_loop"]) for r in rounds)
        games = replay_index(folder)
        paired = None
        for row in needed:
            replay = recording(row, folder, games, counts)
            if replay is None and not (
                row.get("fight_replay") or row.get("breach_replay")
            ):
                if paired is None:
                    paired = paired_replays(path, rounds, games, data["map"])
                replay = paired.get(row["id"])
            if replay:
                rows[row["id"]] = describe(path, data, row, replay, catalog)
    for detail in standalone(runtime, rows):
        rows[detail["name"]] = detail
    missing = sorted(pending - rows.keys())
    print(
        "Catalog",
        len(catalog),
        "matched",
        len(catalog & rows.keys()),
        "unique",
        len(rows),
        "missing",
        len(missing),
        missing[:15],
    )
    save(root / "index.json", {"clips": list(rows.values()), "missing": missing})


def focus(row):
    if row["fronts"]:

        def priority(front):
            return (
                front["first"] is not None,
                front["result"] == "loss",
                (front["last"] or 0) - (front["first"] or 0),
            )

        return max(range(len(row["fronts"])), key=lambda i: priority(row["fronts"][i]))
    return None


# The private player accepts 24 MB including the poster and metadata.
# Its frame controls decode one complete VP8 frame at a time.
WEBP_LIMIT = 23_750_000


def full_rate(done, row):
    try:
        meta = json.loads(done.read_text())
        first = max(24, row["start"])
        size = done.with_suffix(".webp").stat().st_size
        return (
            meta["step"] == 1
            and ("camera" not in row or meta.get("camera") == row["camera"])
            and ("view" not in row or meta.get("site") == row["view"])
            and ("replay_sha256" not in meta or meta["replay_sha256"] == row.get("sha"))
            and (
                "gameplay_digest" not in row
                or "gameplay_digest" not in meta
                or meta["gameplay_digest"] == row["gameplay_digest"]
            )
            and meta["first"] == first
            and row["end"] - 3 <= meta["last"] < row["end"]
            and meta["frames"] == meta["last"] - first + 1
            and 0 < meta["bytes"] == size <= WEBP_LIMIT
            and done.with_suffix(".jpg").is_file()
        )
    except (OSError, KeyError, TypeError, ValueError):
        return False


def frame_size(scale):
    # Preserve 4:3 and even dimensions for the encoder.
    units = max(1, min(80, int(80 * scale)))
    return 8 * units, 6 * units


def fit_webp(path, length):
    """Keep every game loop, shrinking only oversized animations."""
    from PIL import Image
    from sc2_3d_renderer import WebPStreamEncoder

    size = path.stat().st_size
    if size <= WEBP_LIMIT:
        return
    small = path.with_suffix(".small.webp")
    scale = math.sqrt(WEBP_LIMIT / size) * 0.9
    try:
        with Image.open(path) as image:
            for _ in range(3):
                width, height = frame_size(scale * image.width / 640)
                encoder = WebPStreamEncoder(
                    small,
                    in_w=width,
                    in_h=height,
                    out_w=width,
                    out_h=height,
                    fps=FPS,
                    quality=64,
                )
                try:
                    for index in range(length):
                        image.seek(index)
                        encoder.write_frame(image)
                finally:
                    size = encoder.finish(hold_last_frames=0)
                if size <= WEBP_LIMIT:
                    break
                scale *= 0.8
            else:
                raise ValueError("Animation exceeds the phone upload limit")
        small.replace(path)
    finally:
        small.unlink(missing_ok=True)


def additional_views(row):
    """Preserve the original camera and its comment key."""
    primary = focus(row)
    for site in range(len(row["fronts"])):
        if site != primary:
            yield dict(row, key=f"{row['key']}-{site + 1}", view=site)


def render_one(root, row):
    from PIL import Image
    from sc2_3d_renderer import render_replay_clip_sync

    key = row["key"]
    assets = root / "media"
    done = assets / (key + ".json")
    if full_rate(done, row):
        return
    tmp = assets / (key + ".part.webp")
    poster = assets / (key + ".part.png")
    try:
        replay = Path(row["replay"])
        if digest(replay) != row["sha"]:
            raise ValueError("replay changed since indexing")
        site = row["view"] if "view" in row else focus(row)
        xy = row["fronts"][site]["xy"] if site is not None else row.get("camera", row["center"])
        first = max(24, row["start"])
        frames = row["end"] - first
        # Allow about 30 kB per 640x480 frame before checking the actual size.
        size = frame_size(math.sqrt(WEBP_LIMIT / (30_000 * frames)))
        spec = render_replay_clip_sync(
            replay_path=replay,
            out_webp=tmp,
            out_png=poster,
            map_path=ARENA / "maps" / row["map"],
            video_format="webp",
            start_loop=row["start"],
            step=1,
            num_frames=frames,
            fps=FPS,
            focus_hint=tuple(xy),
            camera_distance=36,
            render_size=(640, 480),
            webp_size=size,
            title=f"Front {site + 1}" if site is not None else "Tactical drill",
            p1_name=(row.get("controllers") or ["Mothman", "Opponent"])[0],
            p2_name=(row.get("controllers") or ["Mothman", "Opponent"])[1],
        )
        length = spec["frames"]
        if (
            spec["start_loop"] != first
            or spec["end_loop"] != first + length - 1
            or not frames - 2 <= length <= frames
        ):
            raise ValueError("Missing game loops in the recording")
        fit_webp(tmp, length)
        with Image.open(tmp) as image:
            if not image.is_animated or image.n_frames < length:
                raise ValueError(f"short animation {image.n_frames}/{frames}")
            image.seek(image.n_frames - 1)
            image.load()
        with Image.open(poster) as image:
            image.thumbnail((320, 240))
            image.convert("RGB").save(done.with_suffix(".jpg"), quality=85)
        tmp.replace(done.with_suffix(".webp"))
        meta_out = {
            "first": spec["start_loop"],
            "last": spec["end_loop"],
            "step": 1,
            "frames": length,
            "site": site,
            "camera": list(xy),
            "bytes": done.with_suffix(".webp").stat().st_size,
            "replay_sha256": row["sha"],
        }
        gameplay_digest = row.get("gameplay_digest")
        if isinstance(gameplay_digest, str) and gameplay_digest:
            meta_out["gameplay_digest"] = gameplay_digest
        save(done, meta_out)
        print("OK", row["name"], length, spec["wall_sec"], flush=True)
    except Exception as e:  # noqa: BLE001 - keep rendering independent games
        print("ERROR", row["name"], str(e)[:300], flush=True)
    finally:
        tmp.unlink(missing_ok=True)
        poster.unlink(missing_ok=True)


def render(root, jobs, *, views_only=False):
    os.environ.setdefault("PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION", "python")
    (root / "media").mkdir(exist_ok=True)
    clips = json.loads((root / "index.json").read_text())["clips"]
    # Give reviewers a mix of races and situations while the queue runs.
    counts = Counter()

    def order(row):
        group = row["category"], row["race"]
        counts[group] += 1
        return counts[group], -row["recorded"]

    ordered = sorted(clips, key=order)
    extra = [view for row in ordered for view in additional_views(row)]
    clips = extra if views_only else ordered + extra
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        list(pool.map(lambda r: render_one(root, r), clips))
    failed = [
        r["name"]
        for r in clips
        if not full_rate(root / "media" / (r["key"] + ".json"), r)
    ]
    if failed:
        raise SystemExit(f"Missing {len(failed)} animations: {failed[:10]}")


def connect(root):
    db = sqlite3.connect(root / "comments.sqlite")
    db.row_factory = sqlite3.Row
    db.execute(
        "CREATE TABLE IF NOT EXISTS notes (id INTEGER PRIMARY KEY, clip TEXT, name TEXT, loop INTEGER, body TEXT, created INTEGER)"
    )
    film_feedback.setup(db)
    return db


def notes(root, *, active_keys=None):
    with closing(connect(root)) as db:
        rows = film_feedback.read_notes(db)
    if active_keys is None:
        return rows
    return [row for row in rows if row.get("clip") in active_keys]


def add_note(root, rows, request, scenarios=None):
    key = request["clip"]
    row = rows[key]
    loop = request["loop"]
    text = request["text"]
    if not isinstance(text, str) or not text.strip() or len(text) > 4000:
        raise ValueError("Enter a comment up to 4,000 characters")
    if type(loop) is not int or not row["start"] <= loop <= row["end"]:
        raise ValueError("Outside the recording")
    with closing(connect(root)) as db, db:
        cursor = db.execute(
            "INSERT INTO notes(clip,name,loop,body,created) VALUES(?,?,?,?,?)",
            (key, row["name"], loop, text.strip(), int(time.time())),
        )
        film_feedback.attach(
            db,
            cursor.lastrowid,
            row,
            text,
            request,
            film_feedback.catalog() if scenarios is None else scenarios,
        )


def corrected_opening(audit):
    """Clear a camera warning only after publishing its corrected film."""
    flags = dict(audit.get("flags", {}))
    if "camera" not in flags:
        return audit
    del flags["camera"]
    if "remote" in flags:
        flags["remote"] = "Setup Broodlings spawned away from the deployed armies."
    status = next((label for key, label in (
        ("invalid", "Priority"), ("local", "Priority"), ("power", "Priority"),
        ("contact", "Check spacing"), ("late", "Timing"), ("remote", "Distant"),
        ("line", "Formation"),
    ) if key in flags), "No flag")
    return dict(audit, flags=flags, status=status)


class FilmRequests:
    """Only known, verified local replays can be rendered. Publish the primary last."""

    def __init__(self, root):
        self.root = root / "live-duels"
        self.lock = threading.Lock()
        self.pool = ThreadPoolExecutor(max_workers=1)
        self.jobs = {}

    def request(self, row):
        key = row["key"]
        if not row.get("checked") or not row.get("controllers"):
            raise ValueError("Unknown live replay")
        with self.lock:
            if self.jobs.get(key) == "pending":
                return
            if list(self.jobs.values()).count("pending") >= 5:
                raise ValueError("Render queue is full")
            self.jobs[key] = "pending"
            self.pool.submit(self.render, row)

    def render(self, row):
        status = "failed"
        try:
            if shutil.disk_usage(self.root).free < 8 * 1024**3:
                raise OSError("Insufficient space for rendering")
            for view in [*additional_views(row), row]:
                render_one(self.root, view)
                if not full_rate(self.root / "media" / (view["key"] + ".json"), view):
                    raise ValueError("Incomplete recording")
            status = "ready"
        finally:
            with self.lock:
                self.jobs[row["key"]] = status

    def snapshot(self):
        with self.lock:
            return dict(self.jobs)


def sanitize_elo_snapshot(raw):
    """Allowlist only public-safe ladder and rolling synthetic Elo fields."""
    if not isinstance(raw, dict):
        return {}
    at = raw.get("at")
    if not isinstance(at, str) or not at:
        return {}

    def _clean_record(rec):
        if not isinstance(rec, dict):
            return {"count": 0, "scores": {}}
        count = rec.get("count")
        scores_raw = rec.get("scores")
        scores = {}
        if isinstance(scores_raw, dict):
            for k, v in scores_raw.items():
                if isinstance(k, str) and type(v) is int:
                    scores[k] = v
        return {
            "count": count if type(count) is int and count >= 0 else 0,
            "scores": scores,
        }

    bots = []
    for b in raw.get("bots") or ():
        if not isinstance(b, dict) or not isinstance(b.get("name"), str):
            continue
        elo = b.get("elo")
        entry = {
            "name": b["name"],
            "elo": elo if type(elo) is int and elo > 0 else None,
            "updated": b["updated"] if isinstance(b.get("updated"), str) else None,
            "engine": b["engine"] if isinstance(b.get("engine"), str) else None,
        }
        if isinstance(b.get("cohort"), str):
            entry["cohort"] = b["cohort"]
        if isinstance(b.get("cohort_label"), str):
            entry["cohort_label"] = b["cohort_label"]
        bots.append(entry)
    rolling = {}
    if isinstance(raw.get("rolling"), dict):
        for bot, rec in sorted(raw["rolling"].items()):
            if isinstance(bot, str):
                rolling[bot] = _clean_record(rec)
    rm_raw = raw.get("rolling_matchups")
    rm = {}
    if isinstance(rm_raw, dict):
        cohorts = {}
        if isinstance(rm_raw.get("cohorts"), dict):
            for cohort, table in rm_raw["cohorts"].items():
                if isinstance(cohort, str) and isinstance(table, dict):
                    cohorts[cohort] = {
                        k: _clean_record(v)
                        for k, v in table.items()
                        if isinstance(k, str)
                    }
        by_bot = {}
        if isinstance(rm_raw.get("by_bot"), dict):
            for bot, races in sorted(rm_raw["by_bot"].items()):
                if isinstance(bot, str) and isinstance(races, dict):
                    by_bot[bot] = {
                        r: _clean_record(v)
                        for r, v in races.items()
                        if r in ("P", "T", "Z")
                    }
        rm = {
            "windows": [w for w in (rm_raw.get("windows") or ()) if type(w) is int],
            "bot_windows": [
                w for w in (rm_raw.get("bot_windows") or ()) if type(w) is int
            ],
            "cohorts": cohorts,
            "by_bot": by_bot,
        }
    target = raw.get("target")
    return {
        "at": at,
        "target": target if type(target) is int else 1700,
        "bots": sorted(bots, key=lambda b: b["name"]),
        "rolling": rolling,
        "rolling_matchups": rm,
    }


def elo_snapshot(arena_root=ARENA):
    """Build a sanitized live ladder and per-matchup synthetic Elo snapshot."""
    import matchup_priorities
    import scorecard

    snapshot = scorecard.replay_snapshot(Path(arena_root))
    if not snapshot:
        return {}
    at, _, bots, _ = snapshot
    report = matchup_priorities.current_report(snapshot)
    if not report:
        return {}
    rolling_mu = report.get("rolling_matchups")
    if not rolling_mu and isinstance(report.get("games"), dict) and report["games"]:
        rolling_mu = matchup_priorities.rolling_matchups(
            list(report["games"].values()), report["games"]
        )
    return sanitize_elo_snapshot(
        {
            "at": report.get("at") or at.isoformat(),
            "target": report.get("target", matchup_priorities.TARGET),
            "bots": [
                dict(
                    b,
                    engine=b.get("engine") or scorecard.ENGINES.get(b["name"]),
                    cohort=b.get("cohort") or scorecard.COHORTS.get(b["name"]),
                    cohort_label=b.get("cohort_label")
                    or scorecard.COHORT_LABELS.get(
                        b.get("cohort") or scorecard.COHORTS.get(b["name"])
                    ),
                )
                for b in bots
            ],
            "rolling": report.get("rolling") or {},
            "rolling_matchups": rolling_mu or {},
        }
    )


def state_snapshot(repo_root=None):
    """Build sanitized mothman-state/v1 + recent wave/decision digest for /atlas."""
    import mem

    target = TOOLS.parent if repo_root is None else Path(repo_root)
    return mem.web_state_snapshot(target)


def handler(root, arena_root=ARENA, repo_root=None, *, latest_only=False):
    requests = FilmRequests(root)
    index = json.loads((root / "index.json").read_text())
    rows = film_media.library(root, index, latest_only=latest_only)
    scenarios = film_feedback.catalog()
    movies = film_media.videos(rows)
    folders = [
        root / n
        for n in (
            "refocused/media",
            "pro-comparison/media",
            "live-duels/media",
            "featured-drills/media",
            "full-rate",
            "angles",
            "media",
            "followup/media",
        )
    ]

    def asset(name):
        return next((d / name for d in folders if (d / name).is_file()), None)

    audit_path = root / "openings.json"
    openings = json.loads(audit_path.read_bytes()) if audit_path.exists() else {}
    labels = {k: film_copy.scenario_label(v) for k, v in scenarios.items()}

    totals = Counter(labels.values())
    variants = Counter()
    for key, label in labels.items():
        if totals[label] > 1:
            variants[label] += 1
            labels[key] = f"{label} · Variation {variants[label]}"

    def public(row):
        audit = openings.get(row["key"], {})
        patch = root / "refocused/media" / (row["key"] + ".json")
        if patch.is_file():
            camera = json.loads(patch.read_bytes()).get("camera")
            if camera:
                row = dict(row, center=camera)
                audit = corrected_opening(audit)
        return {
            "review": film_copy.describe(row, audit),
            **{
                k: v
                for k, v in row.items()
                if k not in ("replay", "report", "video", "poster")
            },
        }

    def cameras(clips):
        return {
            view["key"]: view["view"] for g in clips for view in additional_views(g)
        }

    views = cameras(rows.values())
    followup = root / "followup/index.json"

    def refresh():
        # The renderer publishes a complete pair via atomic rename. Swap dicts
        # so concurrent playback never iterates a partially updated collection.
        nonlocal rows, views
        if not followup.is_file():
            return []
        clips = json.loads(followup.read_bytes())["clips"]
        new = {g["key"]: g for g in clips if g["key"] not in rows}
        if new:
            views = views | cameras(new.values())
            rows = rows | new
        return [public(g) for g in clips]

    def available(keys):
        return {
            key: json.loads(f.read_bytes())
            for key in keys
            if key not in movies and (f := asset(key + ".json"))
        }

    class Review(BaseHTTPRequestHandler):
        def local(self):
            return self.headers.get("Host") == f"127.0.0.1:{self.server.server_port}"

        def send(self, data, kind="application/json"):
            body = data if isinstance(data, bytes) else json.dumps(data).encode()
            self.send_response(200)
            self.send_header("Content-Type", kind)
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header(
                "Cache-Control",
                "private, max-age=86400" if kind.startswith("image/") else "no-store",
            )
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            try:
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def do_GET(self):
            if not self.local():
                return self.send_error(403)
            url = self.path.split("?", 1)[0]
            if url == "/":
                return self.send(
                    Path(__file__).with_name("drill_gallery.html").read_bytes(),
                    "text/html; charset=utf-8",
                )
            if url == "/atlas":
                atlas_file = Path(__file__).with_name("cloud") / "atlas.html"
                if not atlas_file.is_file():
                    return self.send_error(404)
                return self.send(
                    atlas_file.read_text(encoding="utf-8")
                    .replace(' nonce="@NONCE@"', "")
                    .encode("utf-8"),
                    "text/html; charset=utf-8",
                )
            if url == "/elo.json":
                return self.send(elo_snapshot(arena_root))
            if url == "/state.json":
                return self.send(state_snapshot(repo_root))
            if url == "/index":
                refresh()
                return self.send(
                    {
                        "clips": [public(row) for row in rows.values()],
                        "missing": index.get("missing", []),
                        "scenarios": labels,
                    }
                )
            if url == "/state":
                followup_rows = refresh()
                return self.send(
                    {
                        "followup": followup_rows,
                        "ready": movies | available(rows),
                        "renders": requests.snapshot(),
                        "views": available(views),
                        "notes": notes(root, active_keys=rows),
                    }
                )
            if url == "/comments.json":
                refresh()
                return self.send(notes(root, active_keys=rows))
            m = re.fullmatch(
                r"/media/([0-9a-f]{24}(?:-[1-9][0-9]*)?)\.(webp|jpg|mp4|SC2Replay)", url
            )
            if m and (m[1] in rows or (m[1] in views and m[2] != "SC2Replay")):
                if m[2] == "SC2Replay":
                    f = Path(rows[m[1]]["replay"])
                    if f.is_file() and digest(f) == rows[m[1]]["sha"]:
                        return self.send(f.read_bytes(), "application/octet-stream")
                elif m[1] in movies:
                    row = rows[m[1]]
                    if m[2] == "mp4":
                        return film_media.movie(self, Path(row["video"]))
                    if m[2] == "jpg":
                        poster = Path(row["poster"])
                        return self.send(
                            poster.read_bytes(),
                            "image/png" if poster.suffix == ".png" else "image/jpeg",
                        )
                elif m[2] in ("webp", "jpg"):
                    f = asset(url.split("/")[-1])
                    if f:
                        return self.send(
                            f.read_bytes(),
                            "image/webp" if m[2] == "webp" else "image/jpeg",
                        )
            self.send_error(404)

        def do_POST(self):
            if (
                not self.local()
                or self.headers.get("Origin") != "http://" + self.headers["Host"]
            ):
                return self.send_error(403)
            if (
                self.path not in ("/comment", "/status", "/render")
                or self.headers.get_content_type() != "application/json"
            ):
                return self.send_error(400)
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= 32000:
                    raise ValueError("Invalid length")
                request = json.loads(self.rfile.read(size))
                if not isinstance(request, dict):
                    raise TypeError("Expected a JSON object")
                if self.path == "/render":
                    requests.request(rows[request["clip"]])
                    return self.send({"queued": True})
                if self.path == "/status":
                    if request["status"] not in ("withdraw", "reopen"):
                        raise ValueError("Invalid status")
                    with closing(connect(root)) as db, db:
                        clip_row = db.execute(
                            "SELECT clip FROM notes WHERE id=?", (request["id"],)
                        ).fetchone()
                        if not clip_row or clip_row["clip"] not in rows:
                            raise ValueError("Note is not active in current gallery")
                        film_feedback.update(
                            db,
                            request["id"],
                            "Withdrawn" if request["status"] == "withdraw" else None,
                        )
                else:
                    add_note(root, rows, request, scenarios)
            except (ValueError, TypeError, KeyError):
                return self.send_error(400)
            return self.send(notes(root, active_keys=rows))

    return Review


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["index", "render", "views", "serve"])
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--port", type=int, default=8794)
    parser.add_argument(
        "--latest-only",
        action="store_true",
        help="Serve only active latest-version playlist clips and their notes",
    )
    args = parser.parse_args()
    os.environ.setdefault("PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION", "python")
    if args.action == "index":
        inventory(RUNTIME, args.root)
    elif args.action in ("render", "views"):
        render(args.root, args.jobs, views_only=args.action == "views")
    else:
        latest_only = args.latest_only or os.environ.get(
            "MOTHMAN_GALLERY_LATEST_ONLY", ""
        ).strip().lower() in ("1", "true", "yes")
        ThreadingHTTPServer(
            ("127.0.0.1", args.port), handler(args.root, latest_only=latest_only)
        ).serve_forever()
