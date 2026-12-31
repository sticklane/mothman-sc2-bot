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


def _round_canonical(value: Any) -> Any:
    if isinstance(value, float):
        return round(value, 3)
    if isinstance(value, list):
        return [_round_canonical(item) for item in value]
    if isinstance(value, dict):
        return {str(k): _round_canonical(v) for k, v in sorted(value.items())}
    return value


def _canonicalize_command_transcript(path: Path) -> list[list[Any]] | None:
    """Canonicalize a sent.json / p2_sent.json action log into wall-clock-free tuples.

    Unit tags are mapped to deterministic first-appearance ordinal indices so exact
    per-unit command grouping is preserved even if SC2 shifts tag base offsets across runs.
    """
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(raw, dict):
        return None
    tag_ordinals: dict[int, int] = {}

    def _ord_tag(tag: Any) -> int:
        if not isinstance(tag, int) or tag <= 0:
            return 0
        existing = tag_ordinals.get(tag)
        if existing is None:
            existing = len(tag_ordinals) + 1
            tag_ordinals[tag] = existing
        return existing

    ticks_out: list[list[Any]] = []
    try:
        sorted_ticks = sorted(raw.keys(), key=lambda k: int(k))
    except (TypeError, ValueError):
        return None
    for tick_key in sorted_ticks:
        events = raw[tick_key]
        if not isinstance(events, list):
            return None
        canon_events: list[list[Any]] = []
        for ev in events:
            if not isinstance(ev, dict):
                return None
            ability = ev.get("ability")
            if ability is None:
                ability = ev.get("ability_id")
            units_raw = ev.get("units") or []
            if not isinstance(units_raw, list):
                return None
            unit_ords = sorted(_ord_tag(u) for u in units_raw)
            target_raw = ev.get("target")
            target_sig = _ord_tag(target_raw) if isinstance(target_raw, int) else 0
            x_val = round(float(ev["x"]), 3) if ev.get("x") is not None else None
            y_val = round(float(ev["y"]), 3) if ev.get("y") is not None else None
            canon_events.append(
                [
                    ability,
                    unit_ords,
                    bool(ev.get("queued", False)),
                    target_sig,
                    x_val,
                    y_val,
                    ev.get("result"),
                ]
            )
        canon_events.sort(key=lambda item: json.dumps(item, separators=(",", ":")))
        ticks_out.append([int(tick_key), canon_events])
    return ticks_out


def _locate_case_transcripts(case_dir: Path, row: dict[str, Any]) -> tuple[Path | None, Path | None]:
    replays_dir = case_dir / "replays"
    if not replays_dir.is_dir():
        return None, None
    duel_inputs = row.get("duel_inputs")
    search_root = (
        replays_dir / str(duel_inputs)
        if isinstance(duel_inputs, str) and duel_inputs and (replays_dir / duel_inputs).is_dir()
        else replays_dir
    )
    sent_matches = sorted(search_root.rglob("sent.json"))
    p2_matches = sorted(search_root.rglob("p2_sent.json"))
    sent_path = sent_matches[0] if len(sent_matches) == 1 else None
    p2_path = p2_matches[0] if len(p2_matches) == 1 else None
    return sent_path, p2_path


def compute_case_gameplay_digest(case_dir: Path, row: dict[str, Any]) -> str | None:
    """Compute a fail-closed gameplay equivalence SHA-256 digest for one drill case.

    Hashes scenario definition, simulation window/outcomes, casualties/survivor HP,
    and canonicalized P1+P2 action transcripts (excluding wall-clock replay headers).
    Returns None if mandatory action transcripts are missing or unreadable.
    """
    sent_path, p2_path = _locate_case_transcripts(case_dir, row)
    if sent_path is None:
        return None
    p1_cmds = _canonicalize_command_transcript(sent_path)
    if p1_cmds is None:
        return None
    is_live_self = row.get("opponent_mode") == "self"
    p2_cmds: list[list[Any]] | None = None
    if p2_path is not None:
        p2_cmds = _canonicalize_command_transcript(p2_path)
        if p2_cmds is None:
            return None
    elif is_live_self:
        return None

    case_def: dict[str, Any] = {}
    case_json = case_dir / "case.json"
    if case_json.is_file():
        try:
            loaded = json.loads(case_json.read_text(encoding="utf-8"))
            scenarios = loaded.get("scenarios") or []
            if len(scenarios) == 1 and isinstance(scenarios[0], dict):
                sc = scenarios[0]
                for key in (
                    "id",
                    "map",
                    "our_race",
                    "enemy_race",
                    "duel_seed",
                    "origin_match_id",
                    "scoring_mode",
                    "max_loops",
                    "terrain",
                    "p1_units",
                    "p2_units",
                    "p1_upgrades",
                    "p2_upgrades",
                    "p1_natural_units",
                    "p2_natural_units",
                ):
                    if key in sc:
                        case_def[key] = sc[key]
        except (OSError, ValueError):
            return None

    outcome_keys = (
        "id",
        "race",
        "enemy_race",
        "opponent_mode",
        "duel_seed",
        "start_loop",
        "end_loop",
        "p1_start_xy",
        "p2_start_xy",
        "winner",
        "win_type",
        "end_reason",
        "p1_lost_val",
        "p2_lost_val",
        "our_surviving_val",
        "enemy_surviving_val",
        "net_econ_score",
        "non_combat_score",
        "p1_alive_cnt",
        "p2_alive_cnt",
        "p1_combat_alive_cnt",
        "p2_combat_alive_cnt",
        "workers_lost",
        "enemy_workers_killed",
        "minerals_gathered",
        "pf_destroyed_cnt",
        "detectors_destroyed",
        "p1_end_types",
        "p2_end_types",
        "p1_survivor_hp_shortfall",
        "p2_survivor_hp_shortfall",
        "fronts",
        "fight_snapshots",
    )
    outcomes = {k: row.get(k) for k in outcome_keys if k in row}
    payload = _round_canonical(
        {
            "version": 1,
            "case_def": case_def,
            "outcomes": outcomes,
            "p1_commands": p1_cmds,
            "p2_commands": p2_cmds,
        }
    )
    encoded = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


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
    gameplay_digest = compute_case_gameplay_digest(case_dir, row)
    key = hashlib.sha256(
        f"pro-cmp/{arm.label}/{base['key']}".encode()
    ).hexdigest()[:24]
    controllers = _infer_controllers(arm, row)
    base_desc = str(base.get("description") or row["id"])
    clip = {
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
    if gameplay_digest is not None:
        clip["gameplay_digest"] = gameplay_digest
    return clip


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


def _view_camera_key(view: dict[str, Any]) -> tuple[float, ...] | None:
    site = view["view"] if "view" in view else None
    if site is not None:
        fronts = view.get("fronts") or []
        if 0 <= site < len(fronts) and isinstance(fronts[site], dict):
            xy = fronts[site].get("xy")
            if isinstance(xy, (list, tuple)) and len(xy) == 2:
                return (round(float(xy[0]), 3), round(float(xy[1]), 3))
    cam = view.get("camera")
    if isinstance(cam, (list, tuple)) and len(cam) == 2:
        return (round(float(cam[0]), 3), round(float(cam[1]), 3))
    return None


def _meta_camera_key(meta: dict[str, Any]) -> tuple[float, ...] | None:
    cam = meta.get("camera")
    if isinstance(cam, (list, tuple)) and len(cam) == 2:
        try:
            return (round(float(cam[0]), 3), round(float(cam[1]), 3))
        except (TypeError, ValueError):
            return None
    return None


def _meta_matches_view_frame(src_json: Path, meta: dict[str, Any], view: dict[str, Any]) -> bool:
    """Verify non-SHA rendering invariants (step, site, camera, frame window, bytes, jpg)."""
    try:
        first = max(24, int(view["start"]))
        end = int(view["end"])
        webp_path = src_json.with_suffix(".webp")
        jpg_path = src_json.with_suffix(".jpg")
        if not (webp_path.is_file() and jpg_path.is_file()):
            return False
        size = webp_path.stat().st_size
        if meta.get("step") != 1:
            return False
        if "view" in view and meta.get("site") != view["view"]:
            return False
        if "view" not in view and meta.get("site") is not None:
            # Primary view for multi-front clips may have an integer site; allow matching camera.
            pass
        if "camera" in view and _meta_camera_key(meta) != _view_camera_key(view):
            return False
        last = meta.get("last")
        frames = meta.get("frames")
        return (
            meta.get("first") == first
            and isinstance(last, int)
            and end - 3 <= last < end
            and frames == last - first + 1
            and 0 < meta.get("bytes", 0) == size <= 23_750_000
        )
    except (OSError, KeyError, TypeError, ValueError):
        return False


def _build_seed_media_index(seed_media_dirs: list[Path]) -> dict[str, dict[Any, list[tuple[Path, str, dict[str, Any]]]]]:
    by_key: dict[str, list[tuple[Path, str, dict[str, Any]]]] = {}
    by_sha: dict[str, list[tuple[Path, str, dict[str, Any]]]] = {}
    by_gd: dict[str, list[tuple[Path, str, dict[str, Any]]]] = {}
    for seed_dir in seed_media_dirs:
        if not seed_dir.is_dir():
            continue
        for src_json in sorted(seed_dir.glob("*.json")):
            src_key = src_json.stem
            if not (src_json.with_suffix(".webp").is_file() and src_json.with_suffix(".jpg").is_file()):
                continue
            try:
                meta = json.loads(src_json.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                continue
            if not isinstance(meta, dict):
                continue
            entry = (src_json, src_key, meta)
            by_key.setdefault(src_key, []).append(entry)
            rsha = meta.get("replay_sha256")
            if isinstance(rsha, str) and rsha:
                by_sha.setdefault(rsha, []).append(entry)
            gd = meta.get("gameplay_digest")
            if isinstance(gd, str) and gd:
                by_gd.setdefault(gd, []).append(entry)
    return {"by_key": by_key, "by_sha": by_sha, "by_gd": by_gd}


def _stage_seeded_view(
    dst_media: Path,
    dst_key: str,
    view: dict[str, Any],
    src_json: Path,
    src_key: str,
    src_meta: dict[str, Any],
    match_kind: str,
) -> bool:
    dst_json = dst_media / f"{dst_key}.json"
    dst_webp = dst_media / f"{dst_key}.webp"
    dst_jpg = dst_media / f"{dst_key}.jpg"
    if dst_webp.exists():
        dst_webp.unlink()
    if dst_jpg.exists():
        dst_jpg.unlink()
    storage_guard.stage_asset(src_json.with_suffix(".webp"), dst_webp)
    storage_guard.stage_asset(src_json.with_suffix(".jpg"), dst_jpg)
    staged_meta = dict(src_meta)
    staged_meta["replay_sha256"] = view["sha"]
    if isinstance(view.get("gameplay_digest"), str) and view["gameplay_digest"]:
        staged_meta["gameplay_digest"] = view["gameplay_digest"]
    staged_meta["seeded_by"] = match_kind
    if src_key != dst_key:
        staged_meta["seeded_from_key"] = src_key
    save(dst_json, staged_meta)
    if full_rate(dst_json, view):
        return True
    dst_json.unlink(missing_ok=True)
    dst_webp.unlink(missing_ok=True)
    dst_jpg.unlink(missing_ok=True)
    return False


def seed_view_from_media_dirs(
    sidecar_root: Path,
    view: dict[str, Any],
    seed_media_dirs: list[Path],
    *,
    seed_index: dict[str, dict[Any, list[tuple[Path, str, dict[str, Any]]]]] | None = None,
) -> str | None:
    """Zero-copy stage a pre-rendered clip view if full_rate() AND replay_sha256 OR gameplay_digest match.

    Strictly fail-closed:
    1. Exact key + exact replay_sha256 match -> returns 'replay_sha256'.
    2. Cross-key exact replay_sha256 + matching frame/camera/site -> returns 'replay_sha256'.
    3. Cross-wave exact gameplay_digest + matching frame/camera/site -> returns 'gameplay_digest'.
    Returns None when neither digest matches or metadata is missing/incomplete.
    """
    expected_sha = view.get("sha")
    if not isinstance(expected_sha, str) or not expected_sha:
        return None
    expected_gd = view.get("gameplay_digest")
    if not isinstance(expected_gd, str) or not expected_gd:
        expected_gd = None
    key = str(view["key"])
    dst_media = sidecar_root / "media"
    dst_json = dst_media / f"{key}.json"
    if full_rate(dst_json, view):
        return None

    idx = seed_index if seed_index is not None else _build_seed_media_index(seed_media_dirs)

    # 1. Exact key + exact replay_sha256 match.
    for src_json, src_key, meta in idx["by_key"].get(key, ()):
        if meta.get("replay_sha256") != expected_sha:
            continue
        if not full_rate(src_json, view):
            continue
        if _stage_seeded_view(dst_media, key, view, src_json, src_key, meta, "replay_sha256"):
            return "replay_sha256"

    # 2. Cross-key exact replay_sha256 match (same replay file under different arm label).
    for src_json, src_key, meta in idx["by_sha"].get(expected_sha, ()):
        if src_key == key:
            continue
        if not _meta_matches_view_frame(src_json, meta, view):
            continue
        if _stage_seeded_view(dst_media, key, view, src_json, src_key, meta, "replay_sha256"):
            return "replay_sha256"

    # 3. Cross-wave exact gameplay_digest match (wall-clock-free canonicalized gameplay equivalence).
    if expected_gd is not None:
        for src_json, src_key, meta in idx["by_gd"].get(expected_gd, ()):
            if meta.get("gameplay_digest") != expected_gd:
                continue
            if not _meta_matches_view_frame(src_json, meta, view):
                continue
            if _stage_seeded_view(
                dst_media, key, view, src_json, src_key, meta, "gameplay_digest"
            ):
                return "gameplay_digest"

    return None


def render_sidecar_clips(
    sidecar_root: Path,
    clips: list[dict[str, Any]],
    *,
    jobs: int = 4,
    renderer: Any = render_one,
    seed_media_dirs: list[Path] | None = None,
    stats_out: dict[str, int] | None = None,
) -> tuple[list[str], int, int]:
    """Render primary and additional multi-front cameras into <sidecar_root>/media/.

    Seeds matching verified assets from seed_media_dirs first (by replay_sha256 or
    canonical gameplay_digest), then drains remaining unrendered views in longest-clip-first
    (LPT) order through one flat worker pool.
    """
    (sidecar_root / "media").mkdir(parents=True, exist_ok=True)
    views = [
        view
        for row in clips
        for view in (row, *additional_views(row))
    ]
    seeded_by_replay_sha = 0
    seeded_by_gameplay_digest = 0
    already_ready = 0
    to_render: list[dict[str, Any]] = []
    seed_dirs = [Path(d).resolve() for d in (seed_media_dirs or [])]
    seed_index = _build_seed_media_index(seed_dirs) if seed_dirs else None
    for view in views:
        done = sidecar_root / "media" / f"{view['key']}.json"
        if full_rate(done, view):
            already_ready += 1
            continue
        if seed_dirs:
            match_kind = seed_view_from_media_dirs(
                sidecar_root, view, seed_dirs, seed_index=seed_index
            )
            if match_kind == "replay_sha256":
                seeded_by_replay_sha += 1
                continue
            if match_kind == "gameplay_digest":
                seeded_by_gameplay_digest += 1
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
    seeded_total = seeded_by_replay_sha + seeded_by_gameplay_digest
    if stats_out is not None:
        stats_out.update(
            {
                "seeded_by_replay_sha": seeded_by_replay_sha,
                "seeded_by_gameplay_digest": seeded_by_gameplay_digest,
                "rendered_fresh": len(to_render),
                "already_ready": already_ready,
            }
        )
    print(
        f"Film render summary: seeded_by_replay_sha={seeded_by_replay_sha} "
        f"seeded_by_gameplay_digest={seeded_by_gameplay_digest} "
        f"rendered_fresh={len(to_render)} already_ready={already_ready}",
        flush=True,
    )
    return missing, seeded_total, len(to_render)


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
    render_stats: dict[str, int] = {
        "seeded_by_replay_sha": 0,
        "seeded_by_gameplay_digest": 0,
        "rendered_fresh": 0,
        "already_ready": 0,
    }
    if render and clips:
        missing_renders, seeded_count, rendered_count = render_sidecar_clips(
            sidecar_root,
            clips,
            jobs=jobs,
            renderer=renderer,
            seed_media_dirs=seed_media_dirs,
            stats_out=render_stats,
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
        "seeded_by_replay_sha": render_stats["seeded_by_replay_sha"],
        "seeded_by_gameplay_digest": render_stats["seeded_by_gameplay_digest"],
        "rendered_fresh": render_stats["rendered_fresh"],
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
