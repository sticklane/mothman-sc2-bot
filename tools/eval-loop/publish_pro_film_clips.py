"""Publish live dual-bot before-vs-after micro_duels runs into the Film Room sidecar.

Writes exclusively to <root>/pro-comparison/{index.json,media/} (and optionally prepends
keys to <root>/playlist.json while keeping all existing entries underneath). Never edits
index.json, live-duels/, featured-drills/, or comments.sqlite.
"""

from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import os
import sys
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from datetime import UTC, datetime
from functools import partial
from pathlib import Path
from typing import Any

import storage_guard
from drill_gallery import (
    ROOT,
    additional_views,
    describe,
    digest,
    full_rate,
    render_one,
    save,
)

SIDECAR_DIR = "pro-comparison"
DEFAULT_MAX_LOOPS = 896


@dataclass(frozen=True)
class ArmSpec:
    """One comparison arm pointing to a micro_duels.py output directory."""

    label: str
    run_dir: Path
    p1_label: str | None = None
    p2_label: str | None = None


def parse_arm_spec(raw: str) -> ArmSpec:
    """Parse 'LABEL=RUN_DIR' or 'LABEL|P1_NAME|P2_NAME=RUN_DIR' into an ArmSpec."""
    if "=" not in raw:
        raise ValueError(f"Expected LABEL=RUN_DIR or LABEL|P1|P2=RUN_DIR, got {raw!r}")
    head, path_str = raw.split("=", 1)
    parts = [p.strip() for p in head.split("|")]
    if len(parts) == 1:
        label = parts[0]
        p1_label = None
        p2_label = None
    elif len(parts) == 3:
        label, p1_label, p2_label = parts
    else:
        raise ValueError(f"Expected 1 or 3 pipe-separated labels before '=', got {head!r}")
    if not label:
        raise ValueError(f"Arm label cannot be empty in {raw!r}")
    run_dir = Path(path_str).expanduser().resolve()
    if not run_dir.is_dir():
        raise FileNotFoundError(f"Arm run directory not found: {run_dir}")
    return ArmSpec(
        label=label,
        run_dir=run_dir,
        p1_label=p1_label or None,
        p2_label=p2_label or None,
    )


def _infer_controllers(arm: ArmSpec, row: dict[str, Any]) -> list[str]:
    if arm.p1_label and arm.p2_label:
        return [arm.p1_label, arm.p2_label]
    p1_pol = str(row.get("p1_combat_policy") or "").strip()
    p2_pol = str(row.get("p2_combat_policy") or "").strip()
    p1_base = str(row.get("p1_bot") or "P1")
    p2_base = str(row.get("p2_bot") or "P2")
    p1_tag = p1_pol or arm.label
    p2_tag = p2_pol or arm.label
    return [f"{p1_base} ({p1_tag})", f"{p2_base} ({p2_tag})"]


def _resolve_case_replay(case_dir: Path, row: dict[str, Any]) -> Path | None:
    replays_dir = case_dir / "replays"
    if not replays_dir.is_dir():
        return None
    for field in ("fight_replay", "breach_replay"):
        raw = row.get(field)
        if raw:
            cand = replays_dir / Path(str(raw)).name
            if not cand.is_file():
                return None
            expected_sha = row.get(f"{field}_sha256")
            if expected_sha and digest(cand) != expected_sha:
                return None
            return cand
    replays = sorted(replays_dir.glob("*.SC2Replay"))
    if len(replays) == 1 and replays[0].stat().st_size > 0:
        return replays[0]
    return None


def build_clip_from_case(
    case_dir: Path,
    arm: ArmSpec,
    *,
    collection: str = "Live duels",
    max_loops: int = DEFAULT_MAX_LOOPS,
) -> dict[str, Any] | None:
    """Convert one completed micro_duels.py case directory into a Film Room clip record."""
    report_path = case_dir / "arena.json"
    if not report_path.is_file():
        return None
    report = json.loads(report_path.read_text(encoding="utf-8"))
    scenarios = report.get("scenarios") or []
    if len(scenarios) != 1:
        return None
    row = dict(scenarios[0])
    start = row.get("start_loop")
    end = row.get("end_loop")
    if (
        row.get("error")
        or not row.get("id")
        or not row.get("race")
        or not row.get("enemy_race")
        or type(start) is not int
        or type(end) is not int
        or not 0 <= start < end
        or end - max(24, start) < 4
    ):
        return None
    replay = _resolve_case_replay(case_dir, row)
    if replay is None:
        return None
    if max_loops > 0:
        row["end_loop"] = min(end, start + max_loops)

    base = describe(report_path, report, row, replay, set())
    key = hashlib.sha256(
        f"pro-cmp/{arm.label}/{base['key']}".encode()
    ).hexdigest()[:24]
    controllers = _infer_controllers(arm, row)
    base_desc = str(base.get("description") or row["id"])
    return {
        **base,
        "key": key,
        "collection": collection,
        "controllers": controllers,
        "arm": arm.label,
        "checked": True,
        "quality": "qualified",
        "observed": f"Live comparison clip ({arm.label}).",
        "description": f"[{arm.label}] {base_desc}",
    }


def _existing_non_sidecar_keys(root: Path) -> set[str]:
    keys: set[str] = set()
    for rel in ("index.json", "live-duels/index.json", "featured-drills/index.json"):
        path = root / rel
        if path.is_file():
            doc = json.loads(path.read_text(encoding="utf-8"))
            for row in doc.get("clips", []):
                if row.get("key"):
                    keys.add(str(row["key"]))
    return keys


def _matches_filters(scenario_id: str, patterns: list[str]) -> bool:
    if not patterns:
        return True
    return any(
        fnmatch.fnmatch(scenario_id, pat) or pat in scenario_id
        for pat in patterns
    )


def collect_comparison_clips(
    arms: list[ArmSpec],
    *,
    scenario_filters: list[str] | None = None,
    collection: str = "Live duels",
    max_loops: int = DEFAULT_MAX_LOOPS,
) -> list[dict[str, Any]]:
    """Collect clips across arms, ordered side-by-side by scenario ID then arm order."""
    patterns = list(scenario_filters or [])
    by_scenario: dict[str, dict[str, dict[str, Any]]] = {}
    for arm in arms:
        for child in sorted(arm.run_dir.iterdir()):
            if not child.is_dir():
                continue
            try:
                clip = build_clip_from_case(
                    child,
                    arm,
                    collection=collection,
                    max_loops=max_loops,
                )
            except (OSError, ValueError, KeyError, TypeError) as exc:
                print(
                    f"Skipping unreadable case {child}: {exc}",
                    file=sys.stderr,
                )
                continue
            if clip is None:
                continue
            if not _matches_filters(str(clip["name"]), patterns):
                continue
            by_scenario.setdefault(str(clip["name"]), {})[arm.label] = clip

    ordered: list[dict[str, Any]] = []
    seen_keys: set[str] = set()
    for scen_id in sorted(by_scenario):
        per_arm = by_scenario[scen_id]
        for arm in arms:
            clip = per_arm.get(arm.label)
            if clip is None:
                continue
            if clip["key"] in seen_keys:
                raise ValueError(f"Duplicate sidecar clip key: {clip['key']}")
            seen_keys.add(clip["key"])
            ordered.append(clip)
    return ordered


def prepend_playlist(root: Path, new_keys: list[str]) -> list[Any]:
    """Prepend new clip keys to playlist.json while preserving all existing entries below."""
    playlist_path = root / "playlist.json"
    existing: list[Any] = (
        json.loads(playlist_path.read_text(encoding="utf-8"))
        if playlist_path.is_file()
        else []
    )
    new_unique: list[str] = []
    seen: set[Any] = set()
    for key in new_keys:
        if key not in seen:
            seen.add(key)
            new_unique.append(key)
    preserved = [item for item in existing if item not in seen]
    merged = new_unique + preserved
    save(playlist_path, merged)
    return merged


def replace_playlist(
    root: Path, new_keys: list[str], *, archive: bool = True
) -> tuple[list[str], Path | None]:
    """Replace active playlist.json with ONLY new_keys, archiving prior entries off-site."""
    playlist_path = root / "playlist.json"
    new_unique: list[str] = []
    seen: set[str] = set()
    for key in new_keys:
        if key not in seen:
            seen.add(key)
            new_unique.append(key)
    archived_path: Path | None = None
    if archive and playlist_path.is_file():
        existing = json.loads(playlist_path.read_text(encoding="utf-8"))
        if existing and existing != new_unique:
            archive_dir = root / "archive"
            archive_dir.mkdir(parents=True, exist_ok=True)
            stamp = datetime.now(UTC).strftime("%Y%m%dT%H%M%SZ")
            digest_tag = hashlib.sha256(
                json.dumps(existing, separators=(",", ":")).encode()
            ).hexdigest()[:8]
            archived_path = archive_dir / f"playlist-{stamp}-{digest_tag}.json"
            if not archived_path.exists():
                save(archived_path, existing)
    save(playlist_path, new_unique)
    return new_unique, archived_path


def seed_view_from_media_dirs(
    sidecar_root: Path,
    view: dict[str, Any],
    seed_media_dirs: list[Path],
) -> bool:
    """Zero-copy stage a pre-rendered clip view if full_rate() AND replay_sha256 match.

    Strictly fail-closed: requires non-empty view['sha'] matching meta['replay_sha256']
    so stale or differently-replayed clips never alias across waves.
    """
    expected_sha = view.get("sha")
    if not isinstance(expected_sha, str) or not expected_sha:
        return False
    key = str(view["key"])
    dst_media = sidecar_root / "media"
    dst_json = dst_media / f"{key}.json"
    if full_rate(dst_json, view):
        return False
    for seed_dir in seed_media_dirs:
        src_json = seed_dir / f"{key}.json"
        src_webp = seed_dir / f"{key}.webp"
        src_jpg = seed_dir / f"{key}.jpg"
        if not (src_json.is_file() and src_webp.is_file() and src_jpg.is_file()):
            continue
        try:
            meta = json.loads(src_json.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if meta.get("replay_sha256") != expected_sha:
            continue
        if not full_rate(src_json, view):
            continue
        dst_webp = dst_media / f"{key}.webp"
        dst_jpg = dst_media / f"{key}.jpg"
        if dst_webp.exists():
            dst_webp.unlink()
        if dst_jpg.exists():
            dst_jpg.unlink()
        storage_guard.stage_asset(src_webp, dst_webp)
        storage_guard.stage_asset(src_jpg, dst_jpg)
        save(dst_json, meta)
        if full_rate(dst_json, view):
            return True
    return False


def render_sidecar_clips(
    sidecar_root: Path,
    clips: list[dict[str, Any]],
    *,
    jobs: int = 4,
    renderer: Any = render_one,
    seed_media_dirs: list[Path] | None = None,
) -> tuple[list[str], int, int]:
    """Render primary and additional multi-front cameras into <sidecar_root>/media/.

    Seeds matching verified assets from seed_media_dirs first, then drains remaining
    unrendered views in longest-clip-first (LPT) order through one flat worker pool.
    """
    (sidecar_root / "media").mkdir(parents=True, exist_ok=True)
    views = [
        view
        for row in clips
        for view in (row, *additional_views(row))
    ]
    seeded_count = 0
    to_render: list[dict[str, Any]] = []
    seed_dirs = [Path(d).resolve() for d in (seed_media_dirs or [])]
    for view in views:
        done = sidecar_root / "media" / f"{view['key']}.json"
        if full_rate(done, view):
            continue
        if seed_dirs and seed_view_from_media_dirs(sidecar_root, view, seed_dirs):
            seeded_count += 1
            continue
        to_render.append(view)
    to_render.sort(
        key=lambda v: (
            -(int(v.get("end", 0)) - max(24, int(v.get("start", 0)))),
            str(v.get("key", "")),
        )
    )
    if to_render:
        with ThreadPoolExecutor(max_workers=max(1, jobs)) as pool:
            list(pool.map(partial(renderer, sidecar_root), to_render))
    missing = [
        str(v["key"])
        for v in views
        if not full_rate(sidecar_root / "media" / f"{v['key']}.json", v)
    ]
    return missing, seeded_count, len(to_render)


def publish_pro_comparison(
    root: Path,
    arms: list[ArmSpec],
    *,
    scenario_filters: list[str] | None = None,
    collection: str = "Live duels",
    max_loops: int = DEFAULT_MAX_LOOPS,
    merge: bool = False,
    render: bool = False,
    jobs: int = 4,
    prepend_to_playlist: bool = False,
    replace_active_playlist: bool = False,
    renderer: Any = render_one,
    seed_media_dirs: list[Path] | None = None,
) -> dict[str, Any]:
    """Index paired pro comparison runs into <root>/pro-comparison/ without touching other indices."""
    if prepend_to_playlist and replace_active_playlist:
        raise ValueError(
            "Choose at most one of prepend_to_playlist or replace_active_playlist"
        )
    clips = collect_comparison_clips(
        arms,
        scenario_filters=scenario_filters,
        collection=collection,
        max_loops=max_loops,
    )
    sidecar_root = root / SIDECAR_DIR
    sidecar_root.mkdir(parents=True, exist_ok=True)
    index_path = sidecar_root / "index.json"

    final_clips = list(clips)
    if merge and index_path.is_file():
        existing_doc = json.loads(index_path.read_text(encoding="utf-8"))
        new_keys = {c["key"] for c in clips}
        kept = [c for c in existing_doc.get("clips", []) if c.get("key") not in new_keys]
        final_clips = clips + kept

    blocked_keys = _existing_non_sidecar_keys(root)
    collisions = [c["key"] for c in final_clips if c["key"] in blocked_keys]
    if collisions:
        raise ValueError(f"Sidecar clip keys collide with existing gallery indices: {collisions}")

    missing_renders: list[str] = []
    seeded_count = 0
    rendered_count = 0
    if render and clips:
        missing_renders, seeded_count, rendered_count = render_sidecar_clips(
            sidecar_root,
            clips,
            jobs=jobs,
            renderer=renderer,
            seed_media_dirs=seed_media_dirs,
        )

    save(index_path, {"clips": final_clips})

    playlist_len: int | None = None
    archived_playlist: str | None = None
    if replace_active_playlist and clips:
        playlist, archived = replace_playlist(root, [c["key"] for c in clips])
        playlist_len = len(playlist)
        archived_playlist = str(archived) if archived is not None else None
    elif prepend_to_playlist and clips:
        playlist = prepend_playlist(root, [c["key"] for c in clips])
        playlist_len = len(playlist)

    return {
        "index_path": str(index_path),
        "published_count": len(clips),
        "total_sidecar_clips": len(final_clips),
        "arms": [a.label for a in arms],
        "rendered": render,
        "seeded_count": seeded_count,
        "rendered_count": rendered_count,
        "missing_renders": missing_renders,
        "playlist_length": playlist_len,
        "archived_playlist": archived_playlist,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT, help="Film Room root directory")
    parser.add_argument(
        "--arm",
        action="append",
        default=[],
        help="Comparison arm as LABEL=RUN_DIR or LABEL|P1_NAME|P2_NAME=RUN_DIR (repeatable)",
    )
    parser.add_argument(
        "--arms-manifest",
        type=Path,
        default=None,
        help="Optional JSON list of arm specs (strings or {label, run_dir, p1_label, p2_label}) for single-batch rendering",
    )
    parser.add_argument(
        "--seed-media-dir",
        type=Path,
        action="append",
        default=[],
        help="Pre-rendered media directory to reuse verified matching <key>.{webp,jpg,json} assets (repeatable, fail-closed on replay_sha256)",
    )
    parser.add_argument(
        "--scenario",
        action="append",
        default=[],
        help="Optional scenario ID glob or substring filter (repeatable)",
    )
    parser.add_argument(
        "--collection",
        default="Live duels",
        help="Gallery collection name (default: 'Live duels')",
    )
    parser.add_argument(
        "--max-loops",
        type=int,
        default=DEFAULT_MAX_LOOPS,
        help="Cap clip duration in loops from start_loop (0 disables cap)",
    )
    parser.add_argument(
        "--merge",
        action="store_true",
        help="Merge into existing pro-comparison/index.json instead of replacing it",
    )
    parser.add_argument(
        "--render",
        action="store_true",
        help="Pre-render primary and multi-front WebP/JPG assets into pro-comparison/media/",
    )
    parser.add_argument("--jobs", type=int, default=4, help="Parallel render workers")
    playlist_mode = parser.add_mutually_exclusive_group()
    playlist_mode.add_argument(
        "--prepend-playlist",
        action="store_true",
        help="Prepend published clip keys to playlist.json while preserving existing entries below",
    )
    playlist_mode.add_argument(
        "--replace-playlist",
        action="store_true",
        help="Replace active playlist.json with ONLY this wave's clip keys (archiving old playlist)",
    )
    args = parser.parse_args(argv)
    os.environ.setdefault("PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION", "python")
    arms = [parse_arm_spec(raw) for raw in args.arm]
    if args.arms_manifest is not None:
        raw_manifest = json.loads(args.arms_manifest.read_text(encoding="utf-8"))
        if not isinstance(raw_manifest, list):
            raise ValueError("--arms-manifest must contain a JSON list of arm specs")
        for item in raw_manifest:
            if isinstance(item, str):
                arms.append(parse_arm_spec(item))
            elif isinstance(item, dict):
                run_dir = Path(str(item["run_dir"])).expanduser().resolve()
                if not run_dir.is_dir():
                    raise FileNotFoundError(f"Arm run directory not found: {run_dir}")
                arms.append(
                    ArmSpec(
                        label=str(item["label"]),
                        run_dir=run_dir,
                        p1_label=item.get("p1_label"),
                        p2_label=item.get("p2_label"),
                    )
                )
            else:
                raise ValueError(f"Unsupported arm entry in manifest: {item!r}")
    if not arms:
        parser.error("provide at least one --arm or --arms-manifest entry")
    summary = publish_pro_comparison(
        args.root.resolve(),
        arms,
        scenario_filters=args.scenario,
        collection=args.collection,
        max_loops=args.max_loops,
        merge=args.merge,
        render=args.render,
        jobs=args.jobs,
        prepend_to_playlist=args.prepend_playlist,
        replace_active_playlist=args.replace_playlist,
        seed_media_dirs=args.seed_media_dir,
    )
    print(json.dumps(summary, indent=2))
    return 1 if summary["missing_renders"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
