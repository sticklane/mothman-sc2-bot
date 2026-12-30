"""Publish from the loopback gallery. Only reviewed web data crosses the boundary."""

import argparse
import base64
import hashlib
import json
import subprocess
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime
from pathlib import Path

import requests
from objects import API, MEDIA, NOTES, Conflict, put, read

LOCAL = "http://127.0.0.1:8794"
LIMIT = 30 * 1024**3
ELO_LIMIT = 256 * 1024
STATE_LIMIT = 256 * 1024
LOCK = threading.Lock()
TOKEN = ["", 0]


def client():
    with LOCK:
        if TOKEN[1] <= time.monotonic():
            TOKEN[:] = [
                subprocess.check_output(
                    ["gcloud", "auth", "print-access-token"], text=True
                ).strip(),
                time.monotonic() + 2700,
            ]
        s = requests.Session()
        s.headers["Authorization"] = "Bearer " + TOKEN[0]
        return s


def local(path):
    r = requests.get(LOCAL + path, timeout=60, allow_redirects=False)
    r.raise_for_status()
    return r


def inventory(session):
    files = {}
    params = {"prefix": "media/", "fields": "items(name,size,md5Hash),nextPageToken"}
    while True:
        r = session.get(f"{API}/storage/v1/b/{MEDIA}/o", params=params, timeout=30)
        r.raise_for_status()
        data = r.json()
        for o in data.get("items", []):
            files[o["name"]] = (int(o["size"]), o["md5Hash"])
        if "nextPageToken" not in data:
            return files
        params["pageToken"] = data["nextPageToken"]


def _matches_latest_rev(row, latest_rev):
    if not latest_rev:
        return True
    rev = row.get("rev")
    arm = row.get("arm")
    return (
        rev == latest_rev
        or arm == latest_rev
        or (isinstance(rev, str) and rev.startswith(latest_rev))
    )


def choose(index, state, mode, *, latest_rev=None):
    for row in index["clips"]:
        key = row["key"]
        if mode == "playlist" and not row.get("position"):
            continue
        if mode == "followup" and not row.get("job"):
            continue
        if mode != "followup" and not _matches_latest_rev(row, latest_rev):
            continue
        if key not in state["ready"]:
            continue
        yield row


def _write_notes_watermark(session, min_note_id, *, archive_name=None):
    """Persist monotonic min_note_id in NOTES/notes_meta.json before pruning notes.json."""
    for _ in range(5):
        meta, gen = read(session, NOTES, "notes_meta.json", {})
        current = meta if isinstance(meta, dict) else {}
        existing_min = (
            current.get("min_note_id", 0)
            if type(current.get("min_note_id")) is int
            else 0
        )
        target_min = max(existing_min, min_note_id)
        if target_min == existing_min and archive_name is None and gen != "0":
            return target_min
        updated = dict(current, min_note_id=target_min)
        if archive_name is not None:
            updated["archived_at"] = (
                datetime.now(UTC).isoformat().replace("+00:00", "Z")
            )
            updated["last_archive"] = archive_name
        try:
            put(session, NOTES, "notes_meta.json", gen, updated)
            return target_min
        except Conflict:
            continue
    raise RuntimeError("Concurrent notes_meta.json updates. Will retry.")


def reconcile_cloud_notes(session, active_clip_keys):
    """Archive notes for retired clips, prune active notes.json, and advance monotonic watermark."""
    for _ in range(5):
        notes, gen = read(session, NOTES, "notes.json", [])
        if not isinstance(notes, list):
            notes = []
        kept = [
            n
            for n in notes
            if isinstance(n, dict) and n.get("clip") in active_clip_keys
        ]
        dropped = [
            n
            for n in notes
            if not (isinstance(n, dict) and n.get("clip") in active_clip_keys)
        ]
        max_id = max(
            (n["id"] for n in notes if isinstance(n, dict) and type(n.get("id")) is int),
            default=0,
        )
        archive_name = None
        if dropped:
            stamp = datetime.now(UTC).strftime("%Y%m%dT%H%M%SZ")
            digest = hashlib.sha256(
                json.dumps(dropped, sort_keys=True, separators=(",", ":")).encode()
            ).hexdigest()[:8]
            archive_name = f"archive/notes-{stamp}-{digest}.json"
            try:
                put(session, NOTES, archive_name, 0, dropped)
            except Conflict:
                pass
        watermark = _write_notes_watermark(
            session, max_id, archive_name=archive_name
        )
        if not dropped:
            return watermark, 0, None
        try:
            put(session, NOTES, "notes.json", gen, kept)
            print(
                f"Archived {len(dropped)} retired cloud notes to {archive_name}; "
                f"{len(kept)} active notes remain (min_note_id={watermark})"
            )
            return watermark, len(dropped), archive_name
        except Conflict:
            continue
    raise RuntimeError("Concurrent notes.json updates during archival. Will retry.")


def _active_followup_pairs(session, active_clip_keys):
    notes, _ = read(session, NOTES, "notes.json", [])
    pairs = set()
    for n in notes if isinstance(notes, list) else ():
        if (
            not isinstance(n, dict)
            or n.get("clip") not in active_clip_keys
            or n.get("resolution") is not None
        ):
            continue
        report = n.get("report")
        if isinstance(report, dict) and report.get("job") and n.get("scenario"):
            pairs.add((report["job"], n["scenario"]))
    return pairs


def build_elo_snapshot(arena_root=None, *, use_local=False):
    """Build a compact, allowlisted elo.json snapshot with zero private paths or notes."""
    import sys

    parent = str(Path(__file__).resolve().parent.parent)
    if parent not in sys.path:
        sys.path.insert(0, parent)
    import drill_gallery

    if use_local:
        try:
            data = drill_gallery.sanitize_elo_snapshot(local("/elo.json").json())
            if data:
                return data
        except (requests.RequestException, ValueError):
            pass
    target = drill_gallery.ARENA if arena_root is None else Path(arena_root)
    return drill_gallery.elo_snapshot(target)


def publish_elo(session=None, *, arena_root=None, use_local=False):
    """Upload sanitized live ladder and per-matchup synthetic Elo to MEDIA/elo.json."""
    data = build_elo_snapshot(arena_root=arena_root, use_local=use_local)
    if not data:
        print("No verified Elo snapshot available; skipping elo.json publish")
        return False
    encoded = json.dumps(data, separators=(",", ":"), allow_nan=False).encode()
    if len(encoded) > ELO_LIMIT:
        raise ValueError(f"Elo snapshot too large ({len(encoded)} bytes)")
    s = client() if session is None else session
    for _ in range(5):
        existing, gen = read(s, MEDIA, "elo.json", {})
        if existing == data:
            print(f"elo.json already up to date ({len(encoded)} bytes)")
            return True
        try:
            put(s, MEDIA, "elo.json", gen, data)
            print(f"Published elo.json ({len(encoded)} bytes, {len(data.get('bots', []))} bots)")
            return True
        except Conflict:
            continue
    raise RuntimeError("Concurrent elo.json updates. Will retry.")


def build_state_snapshot(repo_root=None, *, use_local=False):
    """Build a sanitized mothman-state/v1 + recent wave/decision digest for MEDIA/state.json."""
    import sys

    parent = str(Path(__file__).resolve().parent.parent)
    if parent not in sys.path:
        sys.path.insert(0, parent)
    import mem

    if use_local:
        try:
            data = mem.sanitize_web_state(local("/state.json").json())
            if data:
                return data
        except (requests.RequestException, ValueError):
            pass
    target = mem.REPO_ROOT_DEFAULT if repo_root is None else Path(repo_root)
    return mem.web_state_snapshot(target)


def publish_state(session=None, *, repo_root=None, use_local=False):
    """Upload sanitized memory/state.json + recent wave/decision digest to MEDIA/state.json."""
    data = build_state_snapshot(repo_root=repo_root, use_local=use_local)
    if not data:
        print("No verified memory state snapshot available; skipping state.json publish")
        return False
    encoded = json.dumps(data, separators=(",", ":"), ensure_ascii=True, allow_nan=False).encode("ascii")
    if len(encoded) > STATE_LIMIT:
        raise ValueError(f"State snapshot too large ({len(encoded)} bytes)")
    s = client() if session is None else session
    for _ in range(5):
        existing, gen = read(s, MEDIA, "state.json", {})
        if existing == data:
            print(f"state.json already up to date ({len(encoded)} bytes)")
            return True
        try:
            put(s, MEDIA, "state.json", gen, data)
            print(
                f"Published state.json ({len(encoded)} bytes, "
                f"live={(data.get('live_production') or {}).get('wave_id') or '-'})"
            )
            return True
        except Conflict:
            continue
    raise RuntimeError("Concurrent state.json updates. Will retry.")


def publish(mode, jobs, limit=LIMIT, *, pairs=None, latest_rev=None):
    if mode == "elo":
        publish_elo(client(), use_local=True)
        return set()
    if mode == "state":
        publish_state(client(), use_local=True)
        return set()
    index = local("/index").json()
    state = local("/state").json()
    s = client()
    existing_doc, gen = read(
        s, MEDIA, "library.json", {"clips": [], "ready": {}, "files": {}, "views": {}}
    )
    rows = list(choose(index, state, mode, latest_rev=latest_rev))
    if mode == "followup":
        active_keys = {
            c["key"]
            for c in existing_doc.get("clips", ())
            if isinstance(c, dict) and isinstance(c.get("key"), str)
        }
        active_pairs = _active_followup_pairs(s, active_keys)
        allowed_pairs = active_pairs if pairs is None else (set(pairs) & active_pairs)
        rows = [r for r in rows if (r.get("job"), r["name"]) in allowed_pairs]
    elif pairs is not None:
        rows = [r for r in rows if (r.get("job"), r["name"]) in pairs]
    if not rows:
        return set()

    if mode in ("playlist", "all"):
        doc = {
            "clips": [],
            "ready": {},
            "files": {},
            "views": {},
            "scenarios": index["scenarios"],
        }
        if mode == "playlist":
            rows = [
                dict(row, position=pos)
                for pos, row in enumerate(rows, start=1)
            ]
    else:
        doc = existing_doc

    files = inventory(s)
    remaining = limit - sum(v[0] for v in files.values())
    written = 0
    # Local responses strip source filesystem paths. Never upload the replay
    # file, source manifest, exports, reviewer database, or arbitrary assets.
    paths = {}
    for row in rows:
        k = row["key"]
        paths[k + ".jpg"] = None
        paths[k + (".mp4" if row.get("format") else ".webp")] = state["ready"][k][
            "bytes"
        ]
        for view, meta in state["views"].items():
            if view.startswith(k + "-"):
                paths[view + ".webp"] = meta["bytes"]
                doc["views"][view] = meta
        doc["ready"][k] = state["ready"][k]

    def upload(pair):
        nonlocal remaining, written
        path, size = pair
        r = local("/media/" + path)
        b = r.content
        if (size is not None and size != len(b)) or not 0 < len(b) <= 32 * 1024 * 1024:
            raise ValueError("Unexpected media size " + path)
        name = "media/" + hashlib.sha256(b).hexdigest() + Path(path).suffix
        digest = base64.b64encode(
            hashlib.md5(b, usedforsecurity=False).digest()
        ).decode()
        if name not in files:
            with LOCK:
                if remaining < len(b):
                    raise ValueError("Film bucket upload limit reached")
                remaining -= len(b)
            for attempt in range(4):
                try:
                    obj = put(client(), MEDIA, name, 0, b, r.headers["Content-Type"])
                    if obj["md5Hash"] != digest:
                        raise ValueError("Checksum mismatch " + path)
                    break
                except Conflict:
                    from objects import get

                    stored = get(client(), MEDIA, name)
                    stored.raise_for_status()
                    if stored.content != b:
                        raise ValueError("Conflicting object " + path) from None
                    break
                except requests.RequestException:
                    if attempt == 3:
                        raise
                    time.sleep(2**attempt)
            with LOCK:
                written += len(b)
        elif files[name] != (len(b), digest):
            raise ValueError("Invalid stored object " + name)
        return path, name

    with ThreadPoolExecutor(jobs) as pool:
        for n, (p, name) in enumerate(pool.map(upload, paths.items()), 1):
            doc["files"][p] = name
            if n % 100 == 0:
                print(n, len(paths), written, flush=True)

    if mode in ("playlist", "all"):
        doc["clips"] = list(rows)
        doc["scenarios"] = index["scenarios"]
        active_keys = {row["key"] for row in rows}
        watermark, _, _ = reconcile_cloud_notes(s, active_keys)
        doc["min_note_id"] = watermark
        put(client(), MEDIA, "library.json", gen, doc)
        print(
            f"Replaced active library with {len(doc['clips'])} latest-version clips, "
            f"{len(paths)} files checked, {written} bytes uploaded (min_note_id={watermark})"
        )
        publish_elo(client(), use_local=True)
        publish_state(client(), use_local=True)
    else:
        merged = {g["key"]: g for g in doc["clips"]}
        merged.update((g["key"], g) for g in rows)
        doc["clips"] = list(merged.values())
        doc["scenarios"] = index["scenarios"]
        put(client(), MEDIA, "library.json", gen, doc)
        print(
            f"Published {len(rows)} active followup clips ({len(merged)} total), "
            f"{len(paths)} files checked, {written} bytes uploaded"
        )
    return {row["key"] for row in rows}


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("selection", choices=("playlist", "all", "followup", "elo", "state"))
    p.add_argument("--jobs", type=int, choices=range(1, 17), default=6)
    p.add_argument(
        "--latest-rev",
        default=None,
        help="Optional revision or arm tag to scope active clips strictly to one version",
    )
    args = p.parse_args()
    publish(args.selection, args.jobs, latest_rev=args.latest_rev)
