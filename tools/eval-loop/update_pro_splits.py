#!/usr/bin/env python3
"""Append-only pro-replay splits.json updater with strict 2026 & RESERVED quarantine.

Safely incorporates new valid 1v1 LotV Faster pro replays (e.g. 2023-2025 packs) into
`splits.json` while enforcing hard zero-leakage invariants:
  1. Strict append-only preservation: 100% of existing keys in `splits.json` retain
     their exact existing fold (`train`, `validation`, or `test`). Zero deletions,
     zero fold reassignments, and zero additions to `test`.
  2. Strict quarantine: excludes all `RESERVED` origins from `expansion_contacts.json`,
     any path/cohort matching HSC28 / HSC29 / blind / 2026 tokens, and ANY replay
     whose embedded `replay.details` `m_timeUTC` decodes to `year >= 2026` (or
     outside `[min_year, max_year]`).
  3. Deterministic ~80/20 train/validation assignment derived purely from SHA-256 so
     results are order-independent across future pack drops.
  4. Safe `--dry-run` default; `--apply` performs atomic writes and updates
     `pro-reference/manifest.json`'s `splits` receipt cleanly.
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
import sys
import tempfile
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

ALLOWED_FOLDS: frozenset[str] = frozenset({"train", "validation", "test"})
QUARANTINE_PATH_TOKENS: tuple[str, ...] = (
    "hsc28",
    "hsc29",
    "homestory cup xxviii",
    "homestory cup xxix",
    "blind",
    "2026",
)
DEFAULT_MIN_YEAR: int = 2023
DEFAULT_MAX_YEAR: int = 2025
DEFAULT_MIN_LOOPS: int = 1344  # 1:00 at Faster (22.4 loops/sec)
DEFAULT_VAL_PCT: int = 20
FASTER_GAME_SPEED: int = 4

# Windows FILETIME epoch (1601-01-01 UTC) used by SC2 replay.details m_timeUTC.
_FILETIME_EPOCH = datetime.datetime(1601, 1, 1, tzinfo=datetime.timezone.utc)

# Locale-independent SC2 race string normalization covering EN/DE/FR/ES/IT/PL/PT/RU/KO/ZH/JA.
_RACE_ALIASES: dict[str, str] = {
    "terran": "T",
    "terraner": "T",
    "terrans": "T",
    "terrano": "T",
    "terranos": "T",
    "terranie": "T",
    "t": "T",
    "\u0442\u0435\u0440\u0440\u0430\u043d\u044b": "T",
    "\u0442\u0435\u0440\u0440\u0430\u043d": "T",
    "\ud14c\ub780": "T",
    "\u4eba\u7c7b": "T",
    "\u4eba\u985e": "T",
    "\u30c6\u30e9\u30f3": "T",
    "protoss": "P",
    "protosi": "P",
    "p": "P",
    "\u043f\u0440\u043e\u0442\u043e\u0441\u0441\u044b": "P",
    "\u043f\u0440\u043e\u0442\u043e\u0441\u0441": "P",
    "\ud504\ub85c\ud1a0\uc2a4": "P",
    "\u661f\u7075": "P",
    "\u795e\u65cf": "P",
    "\u30d7\u30ed\u30c8\u30b9": "P",
    "zerg": "Z",
    "zergs": "Z",
    "zergi": "Z",
    "zergowie": "Z",
    "z": "Z",
    "\u0437\u0435\u0440\u0433\u0438": "Z",
    "\u0437\u0435\u0440\u0433": "Z",
    "\uc800\uadf8": "Z",
    "\u5f02\u866b": "Z",
    "\u87f2\u65cf": "Z",
    "\u30b6\u30fc\u30b0": "Z",
}

_TOWNHALL_TO_RACE: dict[str, str] = {
    "CommandCenter": "T",
    "OrbitalCommand": "T",
    "PlanetaryFortress": "T",
    "Nexus": "P",
    "Hatchery": "Z",
    "Lair": "Z",
    "Hive": "Z",
}


def _default_arena_root() -> Path:
    env = os.environ.get("SC2_LOCAL_ARENA")
    if env:
        return Path(env)
    return Path.home() / "sc2-local-arena"


def ensure_pylibs() -> None:
    """Add bundled mpyq/s2protocol directory to sys.path when not already importable."""
    candidates: list[Path] = []
    env_pylibs = os.environ.get("MOTHMAN_PYLIBS")
    if env_pylibs:
        candidates.append(Path(env_pylibs))
    here = Path(__file__).resolve()
    for depth in (1, 2, 3, 4):
        if depth < len(here.parents):
            candidates.append(here.parents[depth] / "pylibs")
    candidates.append(_default_arena_root() / "pylibs")
    for cand in candidates:
        if cand.is_dir() and str(cand) not in sys.path:
            sys.path.append(str(cand))
            return


def _decode_str(val: Any) -> str:
    if isinstance(val, bytes):
        return val.decode("utf-8", errors="replace")
    return str(val or "")


def normalize_race(raw: Any) -> str:
    text = _decode_str(raw).strip().lower()
    return _RACE_ALIASES.get(text, "")


def filetime_to_utc(filetime: int) -> datetime.datetime | None:
    """Convert SC2 Windows FILETIME (100ns ticks since 1601-01-01) to UTC datetime."""
    if not isinstance(filetime, int) or filetime <= 0:
        return None
    try:
        dt = _FILETIME_EPOCH + datetime.timedelta(microseconds=filetime // 10)
    except OverflowError:
        return None
    if dt.year < 2010 or dt.year > 2100:
        return None
    return dt


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(1 << 20)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def assign_fold(sha: str, val_pct: int = DEFAULT_VAL_PCT) -> str:
    """Deterministically assign a new SHA-256 to `train` or `validation` (never `test`)."""
    if not (0 <= val_pct <= 100):
        raise ValueError(f"val_pct must be in [0, 100], got {val_pct}")
    digest = hashlib.sha256(f"mothman-pro-split-v1:{sha}".encode("ascii")).hexdigest()
    bucket = int(digest[:8], 16) % 100
    return "validation" if bucket < val_pct else "train"


def path_quarantine_token(path_str: str, cohort: str = "") -> str | None:
    """Return matching quarantine token if path or cohort belongs to a forbidden holdout."""
    haystack = f"{cohort} {path_str}".lower()
    for token in QUARANTINE_PATH_TOKENS:
        if token in haystack:
            return token
    return None


def load_reserved_origins(
    expansion_contacts_path: Path | None,
    extra_exclude_shas: set[str] | None = None,
) -> set[str]:
    reserved: set[str] = set()
    if expansion_contacts_path is not None and expansion_contacts_path.is_file():
        data = json.loads(expansion_contacts_path.read_text(encoding="utf-8"))
        for sc in data.get("scenarios") or ():
            oid = sc.get("origin_match_id")
            if oid:
                reserved.add(str(oid).strip().lower())
    if extra_exclude_shas:
        reserved |= {s.strip().lower() for s in extra_exclude_shas if s.strip()}
    return reserved


@dataclass(frozen=True)
class ReplayInspection:
    sha256: str
    path: str
    cohort: str
    year: int
    utc_iso: str
    base_build: int
    elapsed_loops: int
    game_speed: int
    num_human_players: int
    races: dict[str, str]
    outcomes: dict[str, str]
    map_title: str
    is_valid_1v1: bool
    reject_reason: str


def inspect_replay(
    path: Path,
    cohort: str,
    *,
    min_loops: int = DEFAULT_MIN_LOOPS,
) -> ReplayInspection:
    """Inspect a single `.SC2Replay` file without launching SC2."""
    ensure_pylibs()
    import clips
    import mpyq
    import s2protocol

    sha = sha256_file(path)
    versions = Path(s2protocol.__file__).parent / "versions"
    header_proto = clips._protocol(max(versions.glob("protocol[0-9]*.py")))

    base_build = 0
    elapsed_loops = 0
    game_speed = 0
    year = 0
    utc_iso = ""
    map_title = ""
    races: dict[str, str] = {}
    outcomes: dict[str, str] = {}
    num_humans = 0

    try:
        with path.open("rb") as fh:
            archive = mpyq.MPQArchive(fh)
            header = header_proto.decode_replay_header(
                archive.header["user_data_header"]["content"]
            )
            base_build = int(header["m_version"]["m_baseBuild"])
            elapsed_loops = int(header.get("m_elapsedGameLoops") or 0)

            details_raw = archive.read_file("replay.details")
            if not details_raw:
                return ReplayInspection(
                    sha, str(path), cohort, 0, "", base_build, elapsed_loops,
                    0, 0, {}, {}, "", False, "missing_details",
                )
            details = header_proto.decode_replay_details(details_raw)
            map_title = _decode_str(details.get("m_title")).strip()
            game_speed = int(details.get("m_gameSpeed") or 0)
            dt = filetime_to_utc(int(details.get("m_timeUTC") or 0))
            if dt is not None:
                year = dt.year
                utc_iso = dt.strftime("%Y-%m-%dT%H:%M:%SZ")

            player_list = details.get("m_playerList") or []
            human_players = [p for p in player_list if int(p.get("m_control") or 0) == 2]
            num_humans = len(human_players)
            for idx, p in enumerate(player_list, start=1):
                slot_id = int(p.get("m_workingSetSlotId") or (idx - 1))
                # Replay player IDs for standard 1v1 are 1 and 2 in m_playerList order.
                pid = idx
                _ = slot_id
                r = normalize_race(p.get("m_race"))
                if r:
                    races[str(pid)] = r
                res = int(p.get("m_result") or 0)
                outcomes[str(pid)] = "win" if res == 1 else ("loss" if res == 2 else "unknown")

            # Check protocol availability and tracker/game streams.
            try:
                proto_file = clips.protocol_path(versions, base_build)
            except clips.ReplayCueError:
                return ReplayInspection(
                    sha, str(path), cohort, year, utc_iso, base_build, elapsed_loops,
                    game_speed, num_humans, races, outcomes, map_title, False,
                    f"unsupported_build_{base_build}",
                )

            tracker_raw = archive.read_file("replay.tracker.events")
            game_raw = archive.read_file("replay.game.events")
            if not tracker_raw or not game_raw:
                return ReplayInspection(
                    sha, str(path), cohort, year, utc_iso, base_build, elapsed_loops,
                    game_speed, num_humans, races, outcomes, map_title, False,
                    "missing_tracker_or_game_events",
                )

            # Fallback race inference from starting town hall if locale unknown.
            if len(races) < 2 or "1" not in races or "2" not in races:
                proto = clips._protocol(proto_file)
                for ev in proto.decode_replay_tracker_events(tracker_raw):
                    if ev.get("_gameloop", 0) > 16:
                        break
                    if ev.get("_event", "").endswith(".SUnitBornEvent"):
                        uname = _decode_str(ev.get("m_unitTypeName"))
                        pid = int(ev.get("m_controlPlayerId") or 0)
                        if pid in (1, 2) and uname in _TOWNHALL_TO_RACE:
                            races.setdefault(str(pid), _TOWNHALL_TO_RACE[uname])
    except Exception as exc:
        return ReplayInspection(
            sha, str(path), cohort, year, utc_iso, base_build, elapsed_loops,
            game_speed, num_humans, races, outcomes, map_title, False,
            f"decode_error:{type(exc).__name__}",
        )

    if len(player_list) != 2 or num_humans != 2:
        return ReplayInspection(
            sha, str(path), cohort, year, utc_iso, base_build, elapsed_loops,
            game_speed, num_humans, races, outcomes, map_title, False,
            f"not_1v1_humans_{num_humans}_players_{len(player_list)}",
        )
    if game_speed != FASTER_GAME_SPEED:
        return ReplayInspection(
            sha, str(path), cohort, year, utc_iso, base_build, elapsed_loops,
            game_speed, num_humans, races, outcomes, map_title, False,
            f"non_faster_speed_{game_speed}",
        )
    if elapsed_loops < min_loops:
        return ReplayInspection(
            sha, str(path), cohort, year, utc_iso, base_build, elapsed_loops,
            game_speed, num_humans, races, outcomes, map_title, False,
            f"too_short_loops_{elapsed_loops}",
        )
    if "1" not in races or "2" not in races:
        return ReplayInspection(
            sha, str(path), cohort, year, utc_iso, base_build, elapsed_loops,
            game_speed, num_humans, races, outcomes, map_title, False,
            "unknown_race",
        )
    return ReplayInspection(
        sha, str(path), cohort, year, utc_iso, base_build, elapsed_loops,
        game_speed, num_humans, races, outcomes, map_title, True, "",
    )


def _inspect_worker(args: tuple[str, str, int]) -> ReplayInspection:
    path_s, cohort, min_loops = args
    return inspect_replay(Path(path_s), cohort, min_loops=min_loops)


def discover_replays(pack_dirs: list[Path]) -> list[tuple[Path, str]]:
    """Discover all `.SC2Replay` files across pack_dirs with deterministic ordering."""
    found: list[tuple[Path, str]] = []
    for root in pack_dirs:
        if not root.exists():
            continue
        if root.is_file() and root.suffix.lower() == ".sc2replay":
            found.append((root, root.parent.name))
            continue
        for p in sorted(root.rglob("*.SC2Replay")):
            try:
                rel = p.relative_to(root)
                cohort = rel.parts[0] if len(rel.parts) > 1 else root.name
            except ValueError:
                cohort = p.parent.name
            found.append((p, cohort))
    found.sort(key=lambda item: str(item[0]))
    return found


def plan_split_updates(
    existing_splits: dict[str, str],
    inspections: list[ReplayInspection],
    reserved_origins: set[str],
    *,
    min_year: int = DEFAULT_MIN_YEAR,
    max_year: int = DEFAULT_MAX_YEAR,
    val_pct: int = DEFAULT_VAL_PCT,
) -> tuple[dict[str, str], dict[str, Any], list[dict[str, Any]]]:
    """Compute strictly append-only split updates, audit report, and eligible manifest rows.

    Returns:
        updated_splits: full dict preserving 100% of `existing_splits` verbatim + new entries.
        report: structured audit summary by fold, cohort, year, quarantine reason, and skip reason.
        manifest_rows: 2-rows-per-game JSONL rows for all eligible `train`/`validation` replays
            present in `inspections` (strictly excluding `test`, `RESERVED`, and quarantined items).
    """
    for sha, fold in existing_splits.items():
        if fold not in ALLOWED_FOLDS:
            raise ValueError(f"Invalid existing fold {fold!r} for sha {sha!r}")

    updated: dict[str, str] = dict(existing_splits)
    dedup_by_sha: dict[str, ReplayInspection] = {}
    duplicate_files = 0
    for item in sorted(inspections, key=lambda r: (r.path, r.sha256)):
        if item.sha256 in dedup_by_sha:
            duplicate_files += 1
            continue
        dedup_by_sha[item.sha256] = item

    already_counts: Counter[str] = Counter()
    added_counts: Counter[str] = Counter()
    quarantine_counts: Counter[str] = Counter()
    skip_counts: Counter[str] = Counter()
    cohort_breakdown: dict[str, dict[str, Any]] = defaultdict(
        lambda: {
            "total": 0,
            "already_in_splits": 0,
            "added_train": 0,
            "added_validation": 0,
            "quarantined": 0,
            "skipped": 0,
            "years": Counter(),
            "quarantine_reasons": Counter(),
            "skip_reasons": Counter(),
        }
    )
    quarantined_examples: list[dict[str, Any]] = []
    manifest_rows: list[dict[str, Any]] = []

    for sha in sorted(dedup_by_sha.keys()):
        rec = dedup_by_sha[sha]
        cb = cohort_breakdown[rec.cohort]
        cb["total"] += 1
        cb["years"][str(rec.year)] += 1

        q_token = path_quarantine_token(rec.path, rec.cohort)
        is_reserved = sha.lower() in reserved_origins

        if sha in existing_splits:
            fold = existing_splits[sha]
            already_counts[fold] += 1
            cb["already_in_splits"] += 1
            # Emit manifest row only for clean train/validation games (never test/quarantined).
            if (
                fold in ("train", "validation")
                and not is_reserved
                and q_token is None
                and (min_year <= rec.year <= max_year)
                and rec.is_valid_1v1
            ):
                _append_manifest_pair(manifest_rows, rec, fold)
            continue

        # New SHA: enforce strict quarantine gates BEFORE admission.
        q_reason = ""
        if is_reserved:
            q_reason = "reserved_origin"
        elif q_token is not None:
            q_reason = f"path_token:{q_token}"
        elif rec.year <= 0:
            q_reason = "missing_timestamp"
        elif rec.year >= 2026 or rec.year > max_year:
            q_reason = f"year_ge_{max_year + 1}:{rec.year}"
        elif rec.year < min_year:
            q_reason = f"year_lt_{min_year}:{rec.year}"

        if q_reason:
            quarantine_counts[q_reason] += 1
            cb["quarantined"] += 1
            cb["quarantine_reasons"][q_reason] += 1
            if len(quarantined_examples) < 50:
                quarantined_examples.append(
                    {
                        "sha256": sha,
                        "cohort": rec.cohort,
                        "year": rec.year,
                        "reason": q_reason,
                        "path": rec.path,
                    }
                )
            continue

        if not rec.is_valid_1v1:
            reason = rec.reject_reason or "invalid_replay"
            skip_counts[reason] += 1
            cb["skipped"] += 1
            cb["skip_reasons"][reason] += 1
            continue

        new_fold = assign_fold(sha, val_pct=val_pct)
        assert new_fold in ("train", "validation")
        updated[sha] = new_fold
        added_counts[new_fold] += 1
        cb[f"added_{new_fold}"] += 1
        _append_manifest_pair(manifest_rows, rec, new_fold)

    # Hard append-only & frozen-test verification before returning.
    for old_sha, old_fold in existing_splits.items():
        if updated.get(old_sha) != old_fold:
            raise AssertionError(
                f"Append-only invariant violated for {old_sha}: {old_fold} -> {updated.get(old_sha)}"
            )
    old_test_cnt = sum(1 for v in existing_splits.values() if v == "test")
    new_test_cnt = sum(1 for v in updated.values() if v == "test")
    if old_test_cnt != new_test_cnt:
        raise AssertionError(
            f"Frozen-test invariant violated: {old_test_cnt} -> {new_test_cnt}"
        )

    before_by_fold = dict(sorted(Counter(existing_splits.values()).items()))
    after_by_fold = dict(sorted(Counter(updated.values()).items()))

    cohorts_serializable: dict[str, Any] = {}
    for cname in sorted(cohort_breakdown.keys()):
        c = cohort_breakdown[cname]
        cohorts_serializable[cname] = {
            "total": c["total"],
            "already_in_splits": c["already_in_splits"],
            "added_train": c["added_train"],
            "added_validation": c["added_validation"],
            "quarantined": c["quarantined"],
            "skipped": c["skipped"],
            "years": dict(sorted(c["years"].items())),
            "quarantine_reasons": dict(sorted(c["quarantine_reasons"].items())),
            "skip_reasons": dict(sorted(c["skip_reasons"].items())),
        }

    report: dict[str, Any] = {
        "policy": {
            "min_year": min_year,
            "max_year": max_year,
            "val_pct": val_pct,
            "reserved_origins_count": len(reserved_origins),
            "quarantine_tokens": list(QUARANTINE_PATH_TOKENS),
        },
        "scanned": {
            "total_files": len(inspections),
            "unique_shas": len(dedup_by_sha),
            "duplicate_files": duplicate_files,
        },
        "splits_before": {
            "total": len(existing_splits),
            "by_fold": before_by_fold,
        },
        "splits_after": {
            "total": len(updated),
            "by_fold": after_by_fold,
        },
        "delta": {
            "added_total": sum(added_counts.values()),
            "added_by_fold": dict(sorted(added_counts.items())),
            "already_in_splits_by_fold": dict(sorted(already_counts.items())),
            "quarantined_total": sum(quarantine_counts.values()),
            "quarantined_by_reason": dict(sorted(quarantine_counts.items())),
            "skipped_total": sum(skip_counts.values()),
            "skipped_by_reason": dict(sorted(skip_counts.items())),
        },
        "eligible_manifest_rows": len(manifest_rows),
        "eligible_manifest_games": len(manifest_rows) // 2,
        "cohorts": cohorts_serializable,
        "quarantined_examples": quarantined_examples,
    }
    return updated, report, manifest_rows


def _append_manifest_pair(
    rows: list[dict[str, Any]],
    rec: ReplayInspection,
    fold: str,
) -> None:
    r1 = rec.races.get("1", "")
    r2 = rec.races.get("2", "")
    if not r1 or not r2:
        return
    for side, own_r, opp_r in ((1, r1, r2), (2, r2, r1)):
        rows.append(
            {
                "sha": rec.sha256,
                "split": fold,
                "cohort": rec.cohort,
                "year": rec.year,
                "path": rec.path,
                "side": side,
                "matchup": f"{own_r}v{opp_r}",
                "outcome": rec.outcomes.get(str(side), "unknown"),
            }
        )


def _atomic_write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_path, path)
    except BaseException:
        if tmp_path.exists():
            tmp_path.unlink()
        raise


def apply_split_update(
    splits_path: Path,
    updated_splits: dict[str, str],
    manifest_path: Path | None = None,
    *,
    emit_pro_manifest_path: Path | None = None,
    manifest_rows: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Atomically write updated `splits.json` and update `pro-reference/manifest.json` receipt."""
    # Re-verify against on-disk splits right before writing to guard against race/drift.
    if splits_path.is_file():
        on_disk = json.loads(splits_path.read_text(encoding="utf-8"))
        for k, v in on_disk.items():
            if updated_splits.get(k) != v:
                raise RuntimeError(
                    f"Refusing to overwrite splits.json: key {k} drifted ({v} -> {updated_splits.get(k)})"
                )

    ordered = {k: updated_splits[k] for k in sorted(updated_splits.keys())}
    splits_text = json.dumps(ordered, indent=2, sort_keys=True) + "\n"
    _atomic_write_text(splits_path, splits_text)
    splits_sha = hashlib.sha256(splits_text.encode("utf-8")).hexdigest()
    by_fold = dict(sorted(Counter(ordered.values()).items()))

    receipt: dict[str, Any] = {
        "splits_path": str(splits_path),
        "splits_sha256": splits_sha,
        "total_games": len(ordered),
        "by_fold": by_fold,
    }

    if manifest_path is not None and manifest_path.is_file():
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["rebuilt_at"] = datetime.datetime.now(datetime.timezone.utc).strftime(
            "%Y-%m-%dT%H:%M:%SZ"
        )
        manifest["splits"] = {
            "path": str(splits_path),
            "sha256": splits_sha,
            "total_games": len(ordered),
            "by_fold": by_fold,
        }
        _atomic_write_text(manifest_path, json.dumps(manifest, indent=2) + "\n")
        receipt["manifest_updated"] = str(manifest_path)

    if emit_pro_manifest_path is not None and manifest_rows is not None:
        lines = [json.dumps(r, separators=(", ", ": ")) for r in manifest_rows]
        _atomic_write_text(emit_pro_manifest_path, "\n".join(lines) + ("\n" if lines else ""))
        receipt["pro_manifest_written"] = str(emit_pro_manifest_path)
        receipt["pro_manifest_rows"] = len(manifest_rows)

    return receipt


def format_human_summary(report: dict[str, Any], *, applied: bool) -> str:
    mode = "APPLIED" if applied else "DRY-RUN (no files modified)"
    sb = report["splits_before"]
    sa = report["splits_after"]
    d = report["delta"]
    lines = [
        f"=== Pro Splits Update [{mode}] ===",
        f"Scanned files: {report['scanned']['total_files']} "
        f"(unique SHAs: {report['scanned']['unique_shas']}, dupes: {report['scanned']['duplicate_files']})",
        f"Splits BEFORE: total={sb['total']} {sb['by_fold']}",
        f"Splits AFTER : total={sa['total']} {sa['by_fold']}",
        f"Added        : +{d['added_total']} {d['added_by_fold']}",
        f"Quarantined  : {d['quarantined_total']} {d['quarantined_by_reason']}",
        f"Skipped      : {d['skipped_total']} {d['skipped_by_reason']}",
        f"Eligible train/val manifest: {report['eligible_manifest_games']} games "
        f"({report['eligible_manifest_rows']} side-rows)",
        "",
        "Per-cohort breakdown:",
    ]
    for cname, c in report["cohorts"].items():
        lines.append(
            f"  {cname:40s} total={c['total']:4d} existing={c['already_in_splits']:4d} "
            f"+tr={c['added_train']:4d} +va={c['added_validation']:3d} "
            f"quar={c['quarantined']:3d} skip={c['skipped']:3d} years={c['years']}"
        )
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    arena = _default_arena_root()
    parser = argparse.ArgumentParser(
        description="Append-only pro-replay splits.json updater with strict 2026/RESERVED quarantine."
    )
    parser.add_argument(
        "--packs-dir",
        type=Path,
        action="append",
        dest="packs_dirs",
        help="Replay pack directory (repeatable; default: <arena>/eval-loop/inputs/pro-packs).",
    )
    parser.add_argument(
        "--splits",
        type=Path,
        default=arena / "eval-loop/runtime/pro-reference/splits.json",
        help="Path to canonical splits.json.",
    )
    parser.add_argument(
        "--manifest",
        type=Path,
        default=arena / "eval-loop/runtime/pro-reference/manifest.json",
        help="Path to pro-reference/manifest.json receipt to update on --apply.",
    )
    parser.add_argument(
        "--expansion-contacts",
        type=Path,
        default=HERE / "expansion_contacts.json",
        help="Path to expansion_contacts.json for RESERVED origin exclusion.",
    )
    parser.add_argument(
        "--exclude-shas",
        type=Path,
        default=None,
        help="Optional newline-delimited list of extra SHA-256 hashes to quarantine.",
    )
    parser.add_argument(
        "--min-year",
        type=int,
        default=DEFAULT_MIN_YEAR,
        help=f"Minimum UTC replay year eligible for admission (default: {DEFAULT_MIN_YEAR}).",
    )
    parser.add_argument(
        "--max-year",
        type=int,
        default=DEFAULT_MAX_YEAR,
        help=f"Maximum UTC replay year eligible for admission (default: {DEFAULT_MAX_YEAR}; >=2026 always quarantined).",
    )
    parser.add_argument(
        "--min-loops",
        type=int,
        default=DEFAULT_MIN_LOOPS,
        help=f"Minimum elapsed game loops (default: {DEFAULT_MIN_LOOPS} = 1:00).",
    )
    parser.add_argument(
        "--val-pct",
        type=int,
        default=DEFAULT_VAL_PCT,
        help=f"Validation split percentage for newly added games (default: {DEFAULT_VAL_PCT}).",
    )
    parser.add_argument(
        "--workers",
        type=int,
        default=min(8, max(1, (os.cpu_count() or 4) // 2)),
        help="Parallel worker processes for replay inspection.",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        default=True,
        help="Preview changes without writing any files (default).",
    )
    parser.add_argument(
        "--apply",
        action="store_true",
        help="Atomically apply append-only updates to splits.json and manifest.json.",
    )
    parser.add_argument(
        "--emit-pro-manifest",
        type=Path,
        default=None,
        help="Optional output path for train/validation JSONL replay manifest (written only with --apply).",
    )
    parser.add_argument(
        "--json-report",
        type=Path,
        default=None,
        help="Optional path to write full JSON audit report.",
    )
    args = parser.parse_args(argv)

    if args.max_year >= 2026:
        parser.error("--max-year must be <= 2025 (2026+ replays are strictly quarantined)")

    pack_dirs = args.packs_dirs or [arena / "eval-loop/inputs/pro-packs"]
    existing_splits = (
        json.loads(args.splits.read_text(encoding="utf-8"))
        if args.splits.is_file()
        else {}
    )
    extra_excl: set[str] = set()
    if args.exclude_shas is not None and args.exclude_shas.is_file():
        extra_excl = {
            ln.strip()
            for ln in args.exclude_shas.read_text(encoding="utf-8").splitlines()
            if ln.strip() and not ln.strip().startswith("#")
        }
    reserved = load_reserved_origins(args.expansion_contacts, extra_excl)

    discovered = discover_replays(pack_dirs)
    tasks = [(str(p), cohort, args.min_loops) for p, cohort in discovered]
    if args.workers > 1 and len(tasks) > 8:
        with ProcessPoolExecutor(max_workers=args.workers) as pool:
            inspections = list(pool.map(_inspect_worker, tasks, chunksize=8))
    else:
        inspections = [_inspect_worker(t) for t in tasks]

    updated, report, manifest_rows = plan_split_updates(
        existing_splits,
        inspections,
        reserved,
        min_year=args.min_year,
        max_year=args.max_year,
        val_pct=args.val_pct,
    )

    if args.apply:
        receipt = apply_split_update(
            args.splits,
            updated,
            args.manifest,
            emit_pro_manifest_path=args.emit_pro_manifest,
            manifest_rows=manifest_rows,
        )
        report["apply_receipt"] = receipt

    if args.json_report is not None:
        _atomic_write_text(args.json_report, json.dumps(report, indent=2) + "\n")

    print(format_human_summary(report, applied=args.apply))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
