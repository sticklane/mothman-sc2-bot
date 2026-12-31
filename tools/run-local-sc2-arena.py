#!/usr/bin/env python3
"""
Parallel Local Real-Engine StarCraft II Match Runner (`tools/run-local-sc2-arena.py`)

Runs N concurrent real SC2_x64 (Blizzard 4.10) bot-vs-bot matches using the official
AI Arena combined container image (`docker.io/aiarena/arenaclient-combined:v0.8.0`)
under rootless Podman (or Docker).

Key properties:
  - 100% faithful to AI Arena production (exact SC2 4.10 + multi-language bot runtimes:
    python, cpplinux, dotnetcore, java, nodejs + Rust proxy/sc2/bot controllers).
  - Full per-match network & filesystem isolation: each match runs in its own container
    with isolated loopback ports, isolated CoW-cloned bot directories (`cp --reflink=auto`),
    per-match replay/log capture, and hard wall-clock timeout with forced container cleanup.
  - Supports three Mothman execution modes (`--mothman-mode`):
      * `zip`    (default): unpacks `ladder/Mothman-{P,T,Z,X}.zip` (cached & mtime-checked).
      * `elf`             : stages `ladder/.cache/mothman_standalone_elf` + `config.json`.
      * `source`          : zero-rebuild dev mode mounting repo `:ro` + portable Racket 8.16.
  - All heavy artifacts (maps, opponent bots, caches, replays, logs) live strictly OUTSIDE
    the repository under `/home/sjaconette/sc2-local-arena/`.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import hashlib
import json
import math
import os
import re
import shutil
import signal
import sqlite3
import stat
import subprocess
import sys
import threading
import time
import zipfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any


DEFAULT_IMAGE = "docker.io/aiarena/arenaclient-combined:v0.8.0"
DEFAULT_ARENA_DIR = Path(os.environ.get("SC2_LOCAL_ARENA_DIR", "/home/sjaconette/sc2-local-arena"))
REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_BENCH_SEED = "mothman-v1"
MAP_HASH_SALT = "map-171"
RANDOM_BENCH_SEEDS = frozenset({"", "0", "none", "random", "off", "false"})

MOTHMAN_VARIANTS: dict[str, dict[str, Any]] = {
    "Mothman-P": {"race": "P", "race_full": "Protoss", "bot_path": "bots/Mothman-P.rkt", "cheese_mode": False, "cheese_profile": ""},
    "Mothman-T": {"race": "T", "race_full": "Terran", "bot_path": "bots/Mothman-T.rkt", "cheese_mode": False, "cheese_profile": ""},
    "Mothman-Z": {"race": "Z", "race_full": "Zerg", "bot_path": "bots/Mothman-Z.rkt", "cheese_mode": False, "cheese_profile": ""},
    "Mothman-X": {"race": "R", "race_full": "Random", "bot_path": "bots/Mothman-R.rkt", "cheese_mode": False, "cheese_profile": ""},
    "Mothman-PC": {"race": "P", "race_full": "Protoss", "bot_path": "bots/Mothman-P.rkt", "base_zip": "Mothman-P", "cheese_mode": True, "cheese_profile": "auto"},
    "Mothman-TC": {"race": "T", "race_full": "Terran", "bot_path": "bots/Mothman-T.rkt", "base_zip": "Mothman-T", "cheese_mode": True, "cheese_profile": "auto"},
    "Mothman-ZC": {"race": "Z", "race_full": "Zerg", "bot_path": "bots/Mothman-Z.rkt", "base_zip": "Mothman-Z", "cheese_mode": True, "cheese_profile": "auto"},
    "Mothman-XC": {"race": "R", "race_full": "Random", "bot_path": "bots/Mothman-R.rkt", "base_zip": "Mothman-X", "cheese_mode": True, "cheese_profile": "auto"},
}

# V2 controls and native rush builds carry their own policy in the ZIP.
# Never fall back to v1 or inject a Racket cheese profile into their launcher.
FROZEN_ARCHIVES = {
    name + suffix: meta
    for name, meta in MOTHMAN_VARIANTS.items()
    if not meta["cheese_mode"]
    for suffix in ("2", "R")
}


def mothman_variant(name: str, mode: str) -> dict[str, Any] | None:
    if mode == "zip" and name in FROZEN_ARCHIVES:
        return FROZEN_ARCHIVES[name]
    return MOTHMAN_VARIANTS.get(name)


CHEESE_DEFAULT_MAX_GAME_TIME = 16128  # 12m (12 * 60 * 22.4 loops)
STANDARD_DEFAULT_MAX_GAME_TIME = 33600  # 25m (25 * 60 * 22.4 loops)

# 18-match Cheese Defense Drill (9 matchups x 2 pro <6:00 cheeses each):
# P1 = Main Macro Mothman-{Z,T,P} vs P2 = Version C Mothman-{ZC,TC,PC}
CHEESE_DEFENSE_DRILL_18: tuple[tuple[str, str, str], ...] = (
    # ZvZ (P2 = Mothman-ZC)
    ("Mothman-Z", "Mothman-ZC", "zvz-13-12-ling-bane"),
    ("Mothman-Z", "Mothman-ZC", "zvz-12pool-proxy-spine"),
    # PvZ defense (P2 = Mothman-ZC plays ZvP)
    ("Mothman-P", "Mothman-ZC", "zvp-19d-speedling-roach-ravager"),
    ("Mothman-P", "Mothman-ZC", "zvp-12pool-ling-flood"),
    # TvZ defense (P2 = Mothman-ZC plays ZvT)
    ("Mothman-T", "Mothman-ZC", "zvt-26d-roach-ravager-bust"),
    ("Mothman-T", "Mothman-ZC", "zvt-42d-queen-ling-nydus"),
    # PvT defense (P2 = Mothman-TC plays TvP)
    ("Mothman-P", "Mothman-TC", "tvp-proxy-2rax-marauder"),
    ("Mothman-P", "Mothman-TC", "tvp-1base-2gas-cyclone"),
    # TvT defense (P2 = Mothman-TC plays TvT)
    ("Mothman-T", "Mothman-TC", "tvt-proxy-2rax-reaper"),
    ("Mothman-T", "Mothman-TC", "tvt-1base-111-tank-bunker"),
    # ZvT defense (P2 = Mothman-TC plays TvZ)
    ("Mothman-Z", "Mothman-TC", "tvz-proxy-2rax-bunker"),
    ("Mothman-Z", "Mothman-TC", "tvz-reaper-fe-hellion-banshee"),
    # ZvP defense (P2 = Mothman-PC plays PvZ)
    ("Mothman-Z", "Mothman-PC", "pvz-32p-8gate-chargelot-prism"),
    ("Mothman-Z", "Mothman-PC", "pvz-cannon-rush"),
    # TvP defense (P2 = Mothman-PC plays PvT)
    ("Mothman-T", "Mothman-PC", "pvt-proxy-4gate-zealot-stalker"),
    ("Mothman-T", "Mothman-PC", "pvt-proxy-stargate-voidray"),
    # PvP defense (P2 = Mothman-PC plays PvP)
    ("Mothman-P", "Mothman-PC", "pvp-proxy-robo-immortal"),
    ("Mothman-P", "Mothman-PC", "pvp-cannon-rush"),
)

# Full-game Self-Play schedule covering all 6 canonical SC2 matchups (3 mirrors + 3 cross-race)
SELFPLAY_MATCHUPS_6: list[tuple[str, str]] = [
    ("Mothman-Z", "Mothman-Z"),  # ZvZ
    ("Mothman-T", "Mothman-T"),  # TvT
    ("Mothman-P", "Mothman-P"),  # PvP
    ("Mothman-P", "Mothman-T"),  # PvT
    ("Mothman-P", "Mothman-Z"),  # PvZ
    ("Mothman-T", "Mothman-Z"),  # TvZ
]
SELFPLAY_MATCHUPS_REV: list[tuple[str, str]] = [
    ("Mothman-Z", "Mothman-Z"),  # ZvZ
    ("Mothman-T", "Mothman-T"),  # TvT
    ("Mothman-P", "Mothman-P"),  # PvP
    ("Mothman-T", "Mothman-P"),  # TvP
    ("Mothman-Z", "Mothman-P"),  # ZvP
    ("Mothman-Z", "Mothman-T"),  # ZvT
]

RACE_NORMALIZE = {
    "P": "P",
    "PROTOSS": "P",
    "T": "T",
    "TERRAN": "T",
    "Z": "Z",
    "ZERG": "Z",
    "R": "R",
    "RANDOM": "R",
}

SUPPORTED_BOT_TYPES = {"python", "cpplinux", "dotnetcore", "java", "nodejs", "cppwin32"}


@dataclass(frozen=True)
class BotSpec:
    name: str
    race: str  # P, T, Z, R
    bot_type: str  # python, cpplinux, dotnetcore, java, nodejs
    source_dir: Path | None = None
    is_mothman: bool = False
    source_bot_name: str = ""  # underlying Mothman variant when aliased (e.g. Mothman-P-SP -> Mothman-P)
    bot_mode: str = ""         # zip | elf | source (allows mixed source-vs-zip selfplay baseline!)
    cheese_mode: bool = False
    cheese_profile: str = ""
    elo: int | float | None = None
    aiarena_id: int | str | None = None
    gauntlet_core: bool = False
    active_comp38: bool = False
    archetype: str = ""
    tier: str = ""


@dataclass(frozen=True)
class MatchTask:
    index: int
    bot1: BotSpec
    bot2: BotSpec
    map_name: str
    slug: str
    cohort: str = "core"  # core | unseen | selfplay | custom
    est_wall_sec: float | None = None
    random_seed: int = 0
    suite: str = ""
    max_game_time: int | None = None
    timeout_sec: int | None = None


def normalize_bench_seed(raw: str | None) -> str:
    s = (raw or "").strip()
    if s.lower() in RANDOM_BENCH_SEEDS:
        return "random"
    return s


def deterministic_map_and_seed(
    bench_seed: str | None,
    bot1_name: str,
    bot2_name: str,
    rep: int,
    maps: list[str],
) -> tuple[str, int]:
    """Deterministically assign (map_name, sc2_random_seed) from canonical matchup key.

    Uses SHA-256 of (bench_seed, bot1_name, bot2_name, rep) against sorted(maps)
    BEFORE any scheduling sort (LPT/interleaved/sequential) so map and SC2 RNG seed
    are 100% invariant to historical wall-time drift, schedule order, and opponent subsetting.
    When bench_seed is 'random' / '0' / '', returns random_seed=0 (SC2 random) while keeping
    deterministic map selection under DEFAULT_BENCH_SEED.
    """
    if not maps:
        raise ValueError("maps list must be non-empty")
    canonical_maps = sorted(maps)
    norm_seed = normalize_bench_seed(bench_seed)
    map_seed_key = DEFAULT_BENCH_SEED if norm_seed == "random" else norm_seed
    map_digest = hashlib.sha256(
        f"{map_seed_key}|{MAP_HASH_SALT}|{bot1_name}|{bot2_name}|{int(rep)}".encode("utf-8")
    ).digest()
    map_name = canonical_maps[int.from_bytes(map_digest[:8], "big") % len(canonical_maps)]
    if norm_seed == "random":
        return map_name, 0
    rng_digest = hashlib.sha256(
        f"{norm_seed}|rng|{bot1_name}|{bot2_name}|{int(rep)}".encode("utf-8")
    ).digest()
    sc2_seed = (int.from_bytes(rng_digest[:4], "big") % 2147483647) + 1
    return map_name, sc2_seed


ACTIVE_CONTAINERS: set[str] = set()
ACTIVE_LOCK = threading.Lock()
PRINT_LOCK = threading.Lock()
SHUTDOWN_EVENT = threading.Event()
ACTIVE_BENCH_LOCK_RELPATH = Path("continuous_eval") / "active_bench.lock"


def log(msg: str) -> None:
    with PRINT_LOCK:
        print(msg, flush=True)


def default_active_bench_lock_path(arena_dir: Path | str) -> Path:
    return Path(arena_dir) / ACTIVE_BENCH_LOCK_RELPATH


def _is_pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def read_active_bench_lock(lock_path: Path | str, clean_stale: bool = True) -> dict[str, Any] | None:
    """Return active lock metadata if held by a live PID; clean stale dead-PID lockfiles."""
    lp = Path(lock_path)
    if not lp.is_file():
        return None
    try:
        raw = json.loads(lp.read_text(encoding="utf-8"))
    except Exception:
        if clean_stale:
            try:
                lp.unlink(missing_ok=True)
            except OSError:
                pass
        return None
    if not isinstance(raw, dict):
        if clean_stale:
            try:
                lp.unlink(missing_ok=True)
            except OSError:
                pass
        return None
    try:
        pid = int(raw["pid"])
    except Exception:
        if clean_stale:
            try:
                lp.unlink(missing_ok=True)
            except OSError:
                pass
        return None
    if not _is_pid_alive(pid):
        if clean_stale:
            try:
                lp.unlink(missing_ok=True)
            except OSError:
                pass
        return None
    return {
        "pid": pid,
        "started_at": str(raw.get("started_at") or ""),
        "tag": str(raw.get("tag") or ""),
    }


def is_active_bench_locked(lock_path: Path | str) -> bool:
    """Verify active_bench.lock PID liveness via os.kill(pid, 0) and clean stale lockfiles."""
    return read_active_bench_lock(lock_path, clean_stale=True) is not None


def acquire_active_bench_lock(
    lock_path: Path | str,
    tag: str = "",
    pid: int | None = None,
    started_at: str | None = None,
) -> dict[str, Any]:
    """Write active_bench.lock JSON atomically so background daemons yield cleanly."""
    lp = Path(lock_path)
    lp.parent.mkdir(parents=True, exist_ok=True)
    eff_pid = os.getpid() if pid is None else int(pid)
    eff_started = started_at or dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    payload: dict[str, Any] = {
        "pid": eff_pid,
        "started_at": eff_started,
        "tag": str(tag or ""),
    }
    tmp = lp.parent / f".{lp.name}.tmp.{os.getpid()}.{threading.get_ident()}"
    tmp.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, lp)
    return payload


def release_active_bench_lock(lock_path: Path | str, expected_pid: int | None = None) -> bool:
    """Release active_bench.lock (optionally checking expected_pid ownership)."""
    lp = Path(lock_path)
    if not lp.is_file():
        return False
    if expected_pid is not None:
        info = read_active_bench_lock(lp, clean_stale=True)
        if info is None:
            return False
        if info.get("pid") != int(expected_pid):
            return False
    try:
        lp.unlink(missing_ok=True)
        return True
    except OSError:
        return False


def normalize_sprt_outcome(raw: Any) -> str | None:
    tok = str(raw or "").strip().upper()
    if tok in ("W", "WIN", "VICTORY", "PLAYER1WIN", "PLAYER2CRASH", "PLAYER2TIMEOUT"):
        return "W"
    if tok in ("L", "LOSS", "DEFEAT", "PLAYER2WIN", "PLAYER1CRASH", "PLAYER1TIMEOUT"):
        return "L"
    if tok in ("T", "TIE", "DRAW"):
        return "T"
    return None


def _outcome_win_points(code: str) -> float:
    if code == "W":
        return 1.0
    if code == "T":
        return 0.5
    return 0.0


def _coerce_finite_float(raw: Any) -> float | None:
    if raw is None or isinstance(raw, bool):
        return None
    try:
        val = float(raw)
    except (TypeError, ValueError):
        return None
    return val if math.isfinite(val) else None


def _normalize_gs_pair(cand_gs: float | None, base_gs: float | None) -> tuple[float, float] | None:
    if cand_gs is None or base_gs is None:
        return None
    if not (math.isfinite(cand_gs) and math.isfinite(base_gs)):
        return None
    if 0.0 <= cand_gs <= 1.0 and 0.0 <= base_gs <= 1.0:
        return (cand_gs * 100.0, base_gs * 100.0)
    return (float(cand_gs), float(base_gs))


def _canonical_sprt_key(bot: Any, opponent: Any, map_name: Any = "") -> tuple[str, str, str]:
    b = str(bot or "").strip().lower()
    o = str(opponent or "").strip().lower()
    m = str(map_name or "").strip()
    if m.lower().endswith(".sc2map"):
        m = m[:-7]
    if m == "*":
        m = ""
    return (b, o, m.lower())


def _parse_sprt_key_string(raw_key: str) -> tuple[str, str, str] | None:
    s = raw_key.strip()
    if s.startswith("(") and s.endswith(")"):
        s = s[1:-1].strip()
    for sep in ("|", "/", ","):
        if sep in s:
            parts = [p.strip().strip("'\"") for p in s.split(sep)]
            if len(parts) >= 3:
                return _canonical_sprt_key(parts[0], parts[1], parts[2])
            if len(parts) == 2:
                return _canonical_sprt_key(parts[0], parts[1], "")
    return None


def _extract_baseline_entry(rec: dict[str, Any]) -> dict[str, Any]:
    out = normalize_sprt_outcome(
        rec.get("outcome")
        or rec.get("state_outcome")
        or rec.get("adjudicated_outcome")
        or rec.get("result")
        or rec.get("raw_result")
    )
    gs = _coerce_finite_float(
        rec.get("game_state_score")
        if rec.get("game_state_score") is not None
        else rec.get("game_score")
    )
    return {"outcome": out, "game_state_score": gs}


def _ingest_baseline_matches_list(
    matches: list[Any],
    store: dict[tuple[str, str, str], list[dict[str, Any]]],
) -> None:
    for item in matches:
        if not isinstance(item, dict):
            continue
        bot = item.get("bot1") or item.get("our_bot") or item.get("bot")
        opp = item.get("bot2") or item.get("opp_bot") or item.get("opponent")
        mp = item.get("map") or item.get("map_canon") or item.get("map_name") or ""
        if not bot or not opp:
            continue
        key = _canonical_sprt_key(bot, opp, mp)
        entry = _extract_baseline_entry(item)
        store.setdefault(key, []).append(entry)


def _merge_score_into_baseline_store(
    score_matches: list[Any],
    store: dict[tuple[str, str, str], list[dict[str, Any]]],
) -> None:
    by_key_idx: dict[tuple[str, str, str], int] = {}
    by_bo_idx: dict[tuple[str, str], int] = {}
    for item in score_matches:
        if not isinstance(item, dict):
            continue
        bot = item.get("our_bot") or item.get("bot1") or item.get("bot")
        opp = item.get("opp_bot") or item.get("bot2") or item.get("opponent")
        mp = item.get("map_canon") or item.get("map_name") or item.get("map") or ""
        if not bot or not opp:
            continue
        key = _canonical_sprt_key(bot, opp, mp)
        entry = _extract_baseline_entry(item)
        if key in store:
            idx = by_key_idx.get(key, 0)
            by_key_idx[key] = idx + 1
            if idx < len(store[key]):
                if entry["game_state_score"] is not None:
                    store[key][idx]["game_state_score"] = entry["game_state_score"]
                if store[key][idx].get("outcome") is None and entry["outcome"] is not None:
                    store[key][idx]["outcome"] = entry["outcome"]
            else:
                store[key].append(entry)
        else:
            bo = (key[0], key[1])
            matched_keys = [k for k in store if k[0] == bo[0] and k[1] == bo[1]]
            if len(matched_keys) == 1:
                mk = matched_keys[0]
                idx = by_bo_idx.get(bo, 0)
                by_bo_idx[bo] = idx + 1
                if idx < len(store[mk]) and entry["game_state_score"] is not None:
                    store[mk][idx]["game_state_score"] = entry["game_state_score"]
            else:
                store.setdefault(key, []).append(entry)


def load_sprt_baseline(
    source: Path | str | dict[Any, Any] | list[dict[str, Any]] | None,
) -> dict[tuple[str, str, str], list[dict[str, Any]]]:
    """Load baseline match outcomes & game_state_score from run dir, summary/score JSON, or mapping."""
    store: dict[tuple[str, str, str], list[dict[str, Any]]] = {}
    if source is None:
        return store

    if isinstance(source, list):
        _ingest_baseline_matches_list(source, store)
        return store

    if isinstance(source, dict):
        if isinstance(source.get("matches"), list):
            _ingest_baseline_matches_list(source["matches"], store)
            return store
        for k, v in source.items():
            if isinstance(k, tuple):
                if len(k) >= 3 and isinstance(v, dict):
                    ck = _canonical_sprt_key(k[0], k[1], k[2])
                    store.setdefault(ck, []).append(_extract_baseline_entry(v))
                elif len(k) == 2 and isinstance(v, dict):
                    ck = _canonical_sprt_key(k[0], k[1], "")
                    store.setdefault(ck, []).append(_extract_baseline_entry(v))
            elif isinstance(k, str):
                parsed = _parse_sprt_key_string(k)
                if parsed is not None and isinstance(v, dict):
                    store.setdefault(parsed, []).append(_extract_baseline_entry(v))
                elif isinstance(v, dict):
                    for opp_k, opp_v in v.items():
                        if isinstance(opp_v, dict) and ("outcome" in opp_v or "result" in opp_v or "game_state_score" in opp_v or "game_score" in opp_v):
                            ck = _canonical_sprt_key(k, opp_k, opp_v.get("map") or opp_v.get("map_name") or "")
                            store.setdefault(ck, []).append(_extract_baseline_entry(opp_v))
                        elif isinstance(opp_v, dict):
                            for map_k, map_v in opp_v.items():
                                if isinstance(map_v, dict):
                                    ck = _canonical_sprt_key(k, opp_k, map_k)
                                    store.setdefault(ck, []).append(_extract_baseline_entry(map_v))
        return store

    p = Path(source)
    if p.is_dir():
        summary_file = p / "summary.json"
        if not summary_file.is_file():
            summary_file = p / "results.json"
        score_file = p / "score.json"
        if summary_file.is_file():
            doc = json.loads(summary_file.read_text(encoding="utf-8"))
            if isinstance(doc, dict) and isinstance(doc.get("matches"), list):
                _ingest_baseline_matches_list(doc["matches"], store)
        if score_file.is_file():
            sdoc = json.loads(score_file.read_text(encoding="utf-8"))
            if isinstance(sdoc, dict) and isinstance(sdoc.get("matches"), list):
                if store:
                    _merge_score_into_baseline_store(sdoc["matches"], store)
                else:
                    _ingest_baseline_matches_list(sdoc["matches"], store)
        return store

    if not p.is_file():
        raise FileNotFoundError(f"Baseline results path not found: {p}")

    raw_doc = json.loads(p.read_text(encoding="utf-8"))
    store = load_sprt_baseline(raw_doc)
    sib_score = p.parent / "score.json"
    if p.name in ("results.json", "summary.json") and sib_score.is_file():
        try:
            sdoc = json.loads(sib_score.read_text(encoding="utf-8"))
            if isinstance(sdoc, dict) and isinstance(sdoc.get("matches"), list):
                _merge_score_into_baseline_store(sdoc["matches"], store)
        except Exception:
            pass
    return store


class MatchedPairEarlyStopper:
    """Matched-pair sequential / SPRT-style early-stop gate for local SC2 arena runs."""

    def __init__(
        self,
        baseline: Path | str | dict[Any, Any] | list[dict[str, Any]] | None = None,
        min_matches: int = 10,
        max_net_loss: float = 3.0,
        gs_ucb_threshold: float = -1.5,
        standalone_max_net_loss: int | None = None,
    ) -> None:
        self._lock = threading.Lock()
        self._baseline_store = load_sprt_baseline(baseline)
        self._consumed_counts: dict[tuple[str, str, str], int] = {}
        self.has_baseline = bool(self._baseline_store)
        self.min_matches = max(1, int(min_matches))
        self.max_net_loss = abs(float(max_net_loss))
        self.gs_ucb_threshold = float(gs_ucb_threshold)
        self.standalone_max_net_loss = (
            max(1, int(standalone_max_net_loss))
            if standalone_max_net_loss is not None
            else max(1, int(round(2.0 * self.max_net_loss)))
        )

        self.completed_matches = 0
        self.wins = 0
        self.losses = 0
        self.ties = 0
        self.paired_matches = 0
        self.paired_outcome_matches = 0
        self.paired_net_wins = 0.0
        self.delta_gs_samples: list[float] = []
        self.triggered = False
        self.trigger_reason: str | None = None

    def _lookup_baseline(self, bot: str, opponent: str, map_name: str) -> dict[str, Any] | None:
        if not self._baseline_store:
            return None
        exact = _canonical_sprt_key(bot, opponent, map_name)
        wildcard = (exact[0], exact[1], "")
        chosen_key: tuple[str, str, str] | None = None
        if exact in self._baseline_store:
            chosen_key = exact
        elif wildcard in self._baseline_store:
            chosen_key = wildcard
        else:
            candidates = [k for k in self._baseline_store if k[0] == exact[0] and k[1] == exact[1]]
            if len(candidates) == 1:
                chosen_key = candidates[0]
        if chosen_key is None:
            return None
        entries = self._baseline_store[chosen_key]
        if not entries:
            return None
        idx = self._consumed_counts.get(chosen_key, 0)
        self._consumed_counts[chosen_key] = idx + 1
        return entries[idx] if idx < len(entries) else entries[-1]

    def _compute_gs_stats_unlocked(self) -> tuple[float | None, float | None, float | None]:
        n = len(self.delta_gs_samples)
        if n == 0:
            return (None, None, None)
        mean_dgs = sum(self.delta_gs_samples) / float(n)
        if n >= 2:
            var = sum((x - mean_dgs) ** 2 for x in self.delta_gs_samples) / float(n - 1)
            se_dgs = math.sqrt(max(0.0, var)) / math.sqrt(float(n))
        else:
            se_dgs = 0.0
        gs_ucb = mean_dgs + 1.96 * se_dgs
        return (mean_dgs, se_dgs, gs_ucb)

    def _status_unlocked(self, skipped_matches: int = 0) -> dict[str, Any]:
        mean_dgs, se_dgs, gs_ucb = self._compute_gs_stats_unlocked()
        paired_nw: float | None
        if self.paired_outcome_matches > 0:
            paired_nw = round(self.paired_net_wins, 2)
        elif self.has_baseline:
            paired_nw = 0.0
        else:
            paired_nw = None
        return {
            "triggered": self.triggered,
            "verdict": "HOLD-ZIP" if self.triggered else "CONTINUE",
            "reason": self.trigger_reason,
            "completed_matches": self.completed_matches,
            "paired_matches": self.paired_matches,
            "paired_net_wins": paired_nw,
            "standalone_net_losses": self.losses - self.wins,
            "mean_delta_gs": round(mean_dgs, 3) if mean_dgs is not None else None,
            "std_err_delta_gs": round(se_dgs, 3) if se_dgs is not None else None,
            "gs_ucb": round(gs_ucb, 3) if gs_ucb is not None else None,
            "skipped_matches": int(skipped_matches),
        }

    def status(self, skipped_matches: int = 0) -> dict[str, Any]:
        with self._lock:
            return self._status_unlocked(skipped_matches=skipped_matches)

    def observe(
        self,
        bot: str,
        opponent: str,
        map_name: str = "",
        outcome: str = "T",
        game_state_score: float | None = None,
    ) -> dict[str, Any]:
        return self.update(
            {
                "bot1": bot,
                "bot2": opponent,
                "map": map_name,
                "outcome": outcome,
                "game_state_score": game_state_score,
            }
        )

    def update(self, record: dict[str, Any]) -> dict[str, Any]:
        if record.get("skipped_early_stop"):
            return self.status()
        norm_out = normalize_sprt_outcome(
            record.get("outcome")
            or record.get("state_outcome")
            or record.get("result")
            or record.get("raw_result")
        )
        if norm_out is None:
            return self.status()

        bot = str(record.get("bot1") or record.get("our_bot") or record.get("bot") or "").strip()
        opp = str(record.get("bot2") or record.get("opp_bot") or record.get("opponent") or "").strip()
        mp = str(record.get("map") or record.get("map_canon") or record.get("map_name") or "").strip()
        cand_gs = _coerce_finite_float(
            record.get("game_state_score")
            if record.get("game_state_score") is not None
            else record.get("game_score")
        )

        with self._lock:
            self.completed_matches += 1
            if norm_out == "W":
                self.wins += 1
            elif norm_out == "L":
                self.losses += 1
            else:
                self.ties += 1

            base_entry = self._lookup_baseline(bot, opp, mp) if (bot and opp) else None
            if base_entry is not None:
                self.paired_matches += 1
                base_out = base_entry.get("outcome")
                if base_out in ("W", "L", "T"):
                    self.paired_outcome_matches += 1
                    self.paired_net_wins += _outcome_win_points(norm_out) - _outcome_win_points(base_out)
                norm_gs = _normalize_gs_pair(cand_gs, base_entry.get("game_state_score"))
                if norm_gs is not None:
                    self.delta_gs_samples.append(norm_gs[0] - norm_gs[1])

            if not self.triggered and self.completed_matches >= self.min_matches:
                if (
                    self.paired_outcome_matches >= self.min_matches
                    and self.paired_net_wins <= (-self.max_net_loss + 1e-9)
                ):
                    self.triggered = True
                    self.trigger_reason = (
                        f"paired_net_wins={self.paired_net_wins:+.1f} <= -{self.max_net_loss:.1f} "
                        f"across n={self.paired_outcome_matches} paired matches"
                    )
                elif len(self.delta_gs_samples) >= self.min_matches:
                    mean_dgs, se_dgs, gs_ucb = self._compute_gs_stats_unlocked()
                    if gs_ucb is not None and gs_ucb < self.gs_ucb_threshold:
                        assert mean_dgs is not None and se_dgs is not None
                        self.triggered = True
                        self.trigger_reason = (
                            f"gs_ucb={gs_ucb:+.2f} < {self.gs_ucb_threshold:+.2f} "
                            f"(mean_delta_gs={mean_dgs:+.2f}, se={se_dgs:.2f}, n={len(self.delta_gs_samples)})"
                        )
                if (
                    not self.triggered
                    and (not self.has_baseline or self.paired_matches == 0)
                    and (self.losses - self.wins) >= self.standalone_max_net_loss
                ):
                    net_loss = self.losses - self.wins
                    self.triggered = True
                    self.trigger_reason = (
                        f"standalone losses-wins={net_loss} >= {self.standalone_max_net_loss} "
                        f"({self.wins}W-{self.losses}L-{self.ties}T across n={self.completed_matches})"
                    )

            return self._status_unlocked()


def format_sprt_banner(sprt_info: dict[str, Any]) -> str:
    pnw = sprt_info.get("paired_net_wins")
    pnw_s = f"{pnw:+.1f}" if isinstance(pnw, (int, float)) else "n/a"
    ucb = sprt_info.get("gs_ucb")
    ucb_s = f"{ucb:+.2f}" if isinstance(ucb, (int, float)) else "n/a"
    skipped = int(sprt_info.get("skipped_matches") or 0)
    skip_s = f" | skipped={skipped}" if skipped > 0 else ""
    return (
        f"[SPRT EARLY-STOP] HOLD-ZIP | {sprt_info.get('reason') or 'threshold breached'} | "
        f"completed={sprt_info.get('completed_matches', 0)} | "
        f"paired_net_wins={pnw_s} | gs_ucb={ucb_s}{skip_s}"
    )


def normalize_race(raw: str) -> str:
    key = (raw or "").strip().upper()
    if key not in RACE_NORMALIZE:
        raise ValueError(f"Unsupported SC2 race: {raw!r}")
    return RACE_NORMALIZE[key]


def normalize_bot_type(raw: str) -> str:
    key = (raw or "").strip().lower()
    if key not in SUPPORTED_BOT_TYPES:
        raise ValueError(f"Unsupported AI Arena bot type: {raw!r}")
    return key


def sanitize_slug(s: str) -> str:
    return re.sub(r"[^A-Za-z0-9._-]+", "_", s).strip("_")


def detect_container_runtime(preferred: str | None = None) -> str:
    candidates = [preferred] if preferred else ["podman", "docker"]
    for c in candidates:
        if c and shutil.which(c):
            return c
    raise RuntimeError("Neither podman nor docker was found in PATH.")


def get_repo_commit(repo_dir: Path) -> str:
    snap_meta = repo_dir / ".snapshot_meta.json"
    if snap_meta.is_file():
        try:
            meta = json.loads(snap_meta.read_text(encoding="utf-8"))
            if isinstance(meta, dict):
                val = str(meta.get("rev_id") or meta.get("commit_id") or "").strip()
                if val:
                    return val
        except Exception:
            pass
    for cmd in (["git", "rev-parse", "--short=8", "HEAD"],
                ["jj", "log", "-r", "@-", "--no-graph", "-T", "commit_id.short(8)"]):
        try:
            out = subprocess.check_output(cmd, cwd=repo_dir, stderr=subprocess.DEVNULL, text=True).strip()
            if out:
                return out
        except Exception:
            pass
    return "unknown"


def load_roster(bots_dir: Path, roster_path: Path | None = None) -> dict[str, BotSpec]:
    specs: dict[str, BotSpec] = {}
    rp = roster_path or (bots_dir / "roster.json")
    if rp.exists():
        raw = json.loads(rp.read_text(encoding="utf-8"))
        if isinstance(raw, dict):
            entries = raw.get("bots") or raw.get("opponents") or raw.get("roster")
            if isinstance(entries, list):
                items = entries
            else:
                items = [{"name": k, **v} for k, v in raw.items() if isinstance(v, dict)]
        elif isinstance(raw, list):
            items = raw
        else:
            items = []

        for entry in items:
            if not isinstance(entry, dict):
                continue
            name = str(entry.get("name") or entry.get("bot_name") or "").strip()
            if not name:
                continue
            bot_dir = bots_dir / name
            if not bot_dir.is_dir():
                continue
            try:
                race = normalize_race(str(entry.get("race") or entry.get("plays_race") or "R"))
                btype = normalize_bot_type(str(entry.get("type") or entry.get("bot_type") or infer_bot_type(bot_dir, name)))
            except ValueError:
                continue
            specs[name] = BotSpec(
                name=name,
                race=race,
                bot_type=btype,
                source_dir=bot_dir,
                is_mothman=False,
                elo=entry.get("elo"),
                aiarena_id=entry.get("aiarena_id") or entry.get("id"),
                gauntlet_core=bool(entry.get("gauntlet_core", False)),
                active_comp38=bool(entry.get("active_comp38", False)),
                archetype=str(entry.get("archetype") or ""),
                tier=str(entry.get("tier") or ""),
            )

    # Also auto-discover any unpacked bot directories not in roster.json
    if bots_dir.is_dir():
        for child in sorted(bots_dir.iterdir()):
            if not child.is_dir() or child.name in specs or child.name.startswith("."):
                continue
            inferred = infer_bot_type(child, child.name)
            if inferred:
                specs[child.name] = BotSpec(
                    name=child.name,
                    race="R",
                    bot_type=inferred,
                    source_dir=child,
                    is_mothman=False,
                )
    return specs


def infer_bot_type(bot_dir: Path, name: str) -> str | None:
    if (bot_dir / "run.py").is_file():
        return "python"
    if (bot_dir / f"{name}.dll").is_file():
        return "dotnetcore"
    if (bot_dir / f"{name}.jar").is_file():
        return "java"
    if (bot_dir / f"{name}.js").is_file():
        return "nodejs"
    if (bot_dir / f"{name}.exe").is_file():
        return "cppwin32"
    if (bot_dir / name).is_file():
        return "cpplinux"
    return None


def discover_maps(maps_dir: Path, selection: str) -> list[str]:
    available = {p.stem: p for p in sorted(maps_dir.glob("*.SC2Map"))}
    if not available:
        raise RuntimeError(f"No .SC2Map files found in {maps_dir}")

    sel = selection.strip()
    if sel.lower() == "season":
        manifest = maps_dir / "maps_manifest.json"
        if manifest.is_file():
            data = json.loads(manifest.read_text(encoding="utf-8"))
            names = [
                Path(m["filename"]).stem if "filename" in m else str(m["name"]).replace(".SC2Map", "")
                for m in data.get("maps", [])
            ]
            chosen = [n for n in names if n in available]
            if chosen:
                return chosen
        return sorted(available.keys())

    if sel.lower() == "all":
        return sorted(available.keys())

    chosen: list[str] = []
    for item in [x.strip() for x in sel.split(",") if x.strip()]:
        stem = item[:-7] if item.lower().endswith(".sc2map") else item
        if stem not in available:
            # Case-insensitive fallback
            ci = {k.lower(): k for k in available}
            if stem.lower() in ci:
                stem = ci[stem.lower()]
            else:
                raise ValueError(f"Map {item!r} not found in {maps_dir}. Available: {sorted(available.keys())}")
        chosen.append(stem)
    if not chosen:
        raise ValueError("No maps selected.")
    return chosen


def ensure_portable_racket_etc(arena_dir: Path, repo_dir: Path) -> Path:
    etc_dir = arena_dir / "cache" / "racket-etc"
    etc_dir.mkdir(parents=True, exist_ok=True)
    cfg_out = etc_dir / "config.rktd"
    host_cfg = Path("/etc/racket/config.rktd")
    portable_cfg = repo_dir / "ladder" / ".cache" / "portable-etc" / "config.rktd"
    src_cfg = portable_cfg if portable_cfg.is_file() else host_cfg
    if not src_cfg.is_file():
        raise RuntimeError(f"Cannot locate Racket config.rktd at {portable_cfg} or {host_cfg}")
    text = src_cfg.read_text(encoding="utf-8")
    text = re.sub(r'\(bin-dir\s*\.\s*"[^"]+"\)', '(bin-dir . "/usr/local/bin")', text)
    cfg_out.write_text(text, encoding="utf-8")
    return etc_dir


def _apply_cheese_to_config_json(cfg_path: Path, bot_name: str, cheese_mode: bool, cheese_profile: str) -> None:
    if not cfg_path.is_file():
        return
    try:
        cfg_obj = json.loads(cfg_path.read_text(encoding="utf-8"))
        if not isinstance(cfg_obj, dict):
            return
        cfg_obj["BotName"] = bot_name
        if cheese_mode or cheese_profile:
            cfg_obj["CheeseMode"] = True
            cfg_obj["CheeseProfile"] = cheese_profile or "auto"
        cfg_path.write_text(json.dumps(cfg_obj, indent=2) + "\n", encoding="utf-8")
    except Exception:
        pass


def _apply_cheese_to_launcher(exe_script: Path, cheese_mode: bool, cheese_profile: str) -> None:
    if not (cheese_mode or cheese_profile) or not exe_script.is_file():
        return
    try:
        raw_head = exe_script.read_bytes()[:16]
        if not raw_head.startswith(b"#!/bin/sh"):
            return
        txt = exe_script.read_text(encoding="utf-8")
        # Strip any existing --cheese-mode / --cheese-profile flags before re-inserting
        txt = re.sub(r"\s+--cheese-mode\b", "", txt)
        txt = re.sub(r"\s+--cheese-profile\s+\S+", "", txt)
        eff_prof = cheese_profile or "auto"
        flags = f" --cheese-mode --cheese-profile {eff_prof}"
        if ' "$@"' in txt:
            txt = txt.replace(' "$@"', f'{flags} "$@"', 1)
        else:
            txt = txt.rstrip() + flags + "\n"
        exe_script.write_text(txt, encoding="utf-8")
    except Exception:
        pass


def stage_mothman_cache(
    bot_name: str,
    mode: str,
    arena_dir: Path,
    repo_dir: Path,
    cheese_profile: str | None = None,
) -> Path:
    meta = mothman_variant(bot_name, mode)
    if meta is None:
        raise ValueError(f"Unknown Mothman variant: {bot_name}")
    if bot_name in FROZEN_ARCHIVES and cheese_profile:
        raise ValueError("Cannot override a frozen archive with a cheese profile")
    is_cheese = bool(meta.get("cheese_mode", False)) or bool(cheese_profile)
    eff_profile = (cheese_profile or str(meta.get("cheese_profile") or "") or ("auto" if is_cheese else "")).strip()
    cache_sub = f"{bot_name}__{sanitize_slug(eff_profile)}" if (is_cheese and eff_profile and eff_profile != "auto") else bot_name

    if mode == "zip":
        zip_path = repo_dir / "ladder" / f"{bot_name}.zip"
        base_zip_name = str(meta.get("base_zip") or "")
        used_base_zip = False
        if not zip_path.is_file() and base_zip_name:
            zip_path = repo_dir / "ladder" / f"{base_zip_name}.zip"
            used_base_zip = True
        if not zip_path.is_file():
            raise RuntimeError(f"Missing Mothman zip: {zip_path} (run ladder/build-aiarena-zip.rkt or use --mothman-mode source)")
        st = zip_path.stat()
        sig = f"{st.st_size}:{st.st_mtime_ns}:{int(is_cheese)}:{eff_profile}"
        dest = arena_dir / "cache" / "mothman_zip" / cache_sub
        stamp = dest / ".zip_stamp"
        if stamp.is_file() and stamp.read_text(encoding="utf-8").strip() == sig and (dest / bot_name).is_file():
            return dest
        if dest.exists():
            shutil.rmtree(dest)
        dest.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(zip_path, "r") as zf:
            zf.extractall(dest)
        if used_base_zip and base_zip_name and (dest / base_zip_name).is_file() and not (dest / bot_name).exists():
            (dest / base_zip_name).rename(dest / bot_name)
        exe = dest / bot_name
        if not exe.is_file():
            raise RuntimeError(f"Expected executable {exe} inside {zip_path}")
        exe.chmod(0o755)
        is_native_rust = (dest / "native_manifest.json").is_file()
        if (is_cheese or used_base_zip) and not is_native_rust:
            _apply_cheese_to_config_json(dest / "config.json", bot_name, is_cheese, eff_profile)
            _apply_cheese_to_config_json(dest / "bot_config.json", bot_name, is_cheese, eff_profile)
        (dest / "data").mkdir(exist_ok=True)
        stamp.write_text(sig, encoding="utf-8")
        return dest

    if mode == "elf":
        elf_path = repo_dir / "ladder" / ".cache" / "mothman_standalone_elf"
        if not elf_path.is_file():
            raise RuntimeError(f"Missing standalone ELF: {elf_path}")
        st = elf_path.stat()
        sig = f"{st.st_size}:{st.st_mtime_ns}:{int(is_cheese)}:{eff_profile}"
        dest = arena_dir / "cache" / "mothman_elf" / cache_sub
        stamp = dest / ".elf_stamp"
        if stamp.is_file() and stamp.read_text(encoding="utf-8").strip() == sig and (dest / bot_name).is_file():
            return dest
        if dest.exists():
            shutil.rmtree(dest)
        dest.mkdir(parents=True, exist_ok=True)
        cfg_obj: dict[str, Any] = {
            "BotName": bot_name,
            "BotRace": meta["race_full"],
            "BotPath": meta["bot_path"],
        }
        if is_cheese:
            cfg_obj["CheeseMode"] = True
            cfg_obj["CheeseProfile"] = eff_profile or "auto"
            # Place ELF alongside a thin `exec` launcher so both config.json AND CLI flags are passed
            elf_bin = dest / f"{bot_name}.elf"
            copy_file_cow(elf_path, elf_bin)
            elf_bin.chmod(0o755)
            launcher = dest / bot_name
            launcher.write_text(
                "#!/bin/sh\n"
                'DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)\n'
                f'exec "$DIR/{bot_name}.elf" --BotName {bot_name} --cheese-mode --cheese-profile {eff_profile or "auto"} "$@"\n',
                encoding="utf-8",
            )
            launcher.chmod(0o755)
        else:
            copy_file_cow(elf_path, dest / bot_name)
            (dest / bot_name).chmod(0o755)
        (dest / "config.json").write_text(json.dumps(cfg_obj, indent=2) + "\n", encoding="utf-8")
        (dest / "data").mkdir(exist_ok=True)
        (dest / "data" / "mirror_mind_opponents.json").write_text(
            json.dumps({"bot_name": bot_name, "opponents": {}}, indent=2) + "\n",
            encoding="utf-8",
        )
        stamp.write_text(sig, encoding="utf-8")
        return dest

    if mode == "source":
        portable_racket = repo_dir / "ladder" / ".cache" / "racket_runtime" / "bin" / "racket"
        if not portable_racket.is_file():
            raise RuntimeError(f"Missing portable Racket binary at {portable_racket}")
        ensure_portable_racket_etc(arena_dir, repo_dir)
        dest = arena_dir / "cache" / "mothman_source" / cache_sub
        if dest.exists():
            shutil.rmtree(dest)
        dest.mkdir(parents=True, exist_ok=True)
        cfg_obj = {
            "BotName": bot_name,
            "BotRace": meta["race_full"],
            "BotPath": f"/mothman-repo/{meta['bot_path']}",
        }
        if is_cheese:
            cfg_obj["CheeseMode"] = True
            cfg_obj["CheeseProfile"] = eff_profile or "auto"
        (dest / "config.json").write_text(json.dumps(cfg_obj, indent=2) + "\n", encoding="utf-8")
        launcher = dest / bot_name
        cheese_cli = f" --cheese-mode --cheese-profile {eff_profile or 'auto'}" if is_cheese else ""
        # CRITICAL: `exec` replaces the shell so `bot_controller`'s PID-to-TCP-port lookup sees `racket`!
        launcher.write_text(
            "#!/bin/sh\n"
            "export MOTHMAN_TRACE_SQUADS=1\n"
            f"exec /usr/local/bin/racket -U -X /usr/share/racket/collects -G /etc/racket-portable "
            f"/mothman-repo/sim/racket-sc2-ladder-main.rkt --BotName {bot_name}{cheese_cli} \"$@\"\n",
            encoding="utf-8",
        )
        launcher.chmod(0o755)
        (dest / "data").mkdir(exist_ok=True)
        (dest / "data" / "mirror_mind_opponents.json").write_text(
            json.dumps({"bot_name": bot_name, "opponents": {}}, indent=2) + "\n",
            encoding="utf-8",
        )
        return dest

    raise ValueError(f"Unknown mothman mode: {mode}")


def copy_file_cow(src: Path, dst: Path) -> None:
    try:
        subprocess.run(["cp", "--reflink=auto", "-p", str(src), str(dst)], check=True)
    except Exception:
        shutil.copy2(src, dst)


def clone_bot_dir(
    src: Path,
    dst: Path,
    orig_name: str,
    alias_name: str,
    bot_type: str,
    cheese_mode: bool = False,
    cheese_profile: str = "",
) -> None:
    if dst.exists():
        shutil.rmtree(dst)
    try:
        subprocess.run(["cp", "--reflink=auto", "-a", str(src), str(dst)], check=True)
    except Exception:
        shutil.copytree(src, dst, symlinks=True)

    # Ensure isolated writable data dir
    (dst / "data").mkdir(exist_ok=True)

    # If aliased for a mirror / self-play match, rename the expected entry binary & update BotName metadata
    if alias_name != orig_name:
        ext_map = {
            "cpplinux": "",
            "dotnetcore": ".dll",
            "java": ".jar",
            "nodejs": ".js",
            "cppwin32": ".exe",
        }
        if bot_type in ext_map:
            ext = ext_map[bot_type]
            orig_file = dst / f"{orig_name}{ext}"
            alias_file = dst / f"{alias_name}{ext}"
            if orig_file.is_file() and not alias_file.exists():
                orig_file.rename(alias_file)
        # Update config.json BotName & source-mode shell launcher --BotName flag if present
        cfg_json = dst / "config.json"
        if cfg_json.is_file():
            try:
                cfg_obj = json.loads(cfg_json.read_text(encoding="utf-8"))
                if isinstance(cfg_obj, dict) and "BotName" in cfg_obj:
                    cfg_obj["BotName"] = alias_name
                    cfg_json.write_text(json.dumps(cfg_obj, indent=2) + "\n", encoding="utf-8")
            except Exception:
                pass
        mm_json = dst / "data" / "mirror_mind_opponents.json"
        if mm_json.is_file():
            try:
                mm_obj = json.loads(mm_json.read_text(encoding="utf-8"))
                if isinstance(mm_obj, dict) and "bot_name" in mm_obj:
                    mm_obj["bot_name"] = alias_name
                    mm_json.write_text(json.dumps(mm_obj, indent=2) + "\n", encoding="utf-8")
            except Exception:
                pass
        if bot_type == "cpplinux":
            exe_script = dst / alias_name
            if exe_script.is_file():
                try:
                    raw_head = exe_script.read_bytes()[:16]
                    if raw_head.startswith(b"#!/bin/sh"):
                        txt = exe_script.read_text(encoding="utf-8")
                        txt = txt.replace(f"--BotName {orig_name} ", f"--BotName {alias_name} ")
                        exe_script.write_text(txt, encoding="utf-8")
                except Exception:
                    pass

    is_native_rust = (dst / "native_manifest.json").is_file()
    if (cheese_mode or cheese_profile) and not is_native_rust:
        _apply_cheese_to_config_json(dst / "config.json", alias_name, True, cheese_profile or "auto")
        _apply_cheese_to_config_json(dst / "bot_config.json", alias_name, True, cheese_profile or "auto")
        if bot_type == "cpplinux":
            _apply_cheese_to_launcher(dst / alias_name, True, cheese_profile or "auto")

    if bot_type == "cpplinux":
        exe = dst / alias_name
        if exe.is_file():
            mode = exe.stat().st_mode
            exe.chmod(mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def write_config_toml(path: Path, max_game_time: int, max_frame_time: int, strikes: int, realtime: bool) -> None:
    content = f"""ARENA_CLIENT_ID = "aiarenaclient_local"
ROUNDS_PER_RUN = -1
BASE_WEBSITE_URL = ""
DEBUG_MODE = true
PYTHON = "python"
RUN_TYPE = "local"
SECURE_MODE = false

LOGGING_LEVEL = "info"
LOG_ROOT = "/logs"

REPLAYS_DIRECTORY = "/replays"
BOTS_DIRECTORY = "/bots"

MAX_GAME_TIME = {max_game_time}
MAX_REAL_TIME = 7200
MAX_FRAME_TIME = {max_frame_time}
STRIKES = {strikes}
REALTIME = {"true" if realtime else "false"}
VISUALIZE = false

DISABLE_DEBUG = true
VALIDATE_RACE = false

MATCHES_FILE = "/app/matches"
RESULTS_FILE = "/app/results.json"

BOT_CONT_1_HOST = "127.0.0.1"
BOT_CONT_1_PORT = 8081
BOT_CONT_2_HOST = "127.0.0.1"
BOT_CONT_2_PORT = 8082
SC2_CONT_HOST = "127.0.0.1"
SC2_CONT_PORT = 8083
"""
    path.write_text(content, encoding="utf-8")


def parse_mothman_telemetry(log_path: Path) -> dict[str, Any]:
    if not log_path.is_file():
        return {}
    try:
        lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
    except Exception:
        return {}
    for line in reversed(lines):
        s = line.strip()
        if s.startswith("{") and s.endswith("}"):
            try:
                obj = json.loads(s)
                if isinstance(obj, dict):
                    if "status" in obj or "engine" in obj or "bot_name" in obj:
                        return obj
                    if (
                        obj.get("mode") == "join"
                        and obj.get("result") in ("Victory", "Defeat", "Tie", "Undecided", "Limit")
                        and type(obj.get("end_tick")) is int
                        and isinstance(obj.get("player_results"), list)
                        and isinstance(obj.get("stats"), dict)
                    ):
                        return obj
            except Exception:
                continue
    return {}


APM_DROP_TIERS = ("P0", "P1", "P2", "P3", "P4")


def _normalize_ability_counts(raw: Any) -> dict[str, int]:
    counts: dict[str, int] = {}
    if isinstance(raw, dict):
        for k, v in raw.items():
            key = str(k).strip()
            if not key:
                continue
            try:
                iv = int(v)
            except Exception:
                continue
            if iv > 0:
                counts[key] = counts.get(key, 0) + iv
    elif isinstance(raw, list):
        for item in raw:
            if isinstance(item, (list, tuple)) and len(item) >= 2:
                key = str(item[0]).strip()
                try:
                    iv = int(item[1])
                except Exception:
                    continue
                if key and iv > 0:
                    counts[key] = counts.get(key, 0) + iv
            elif isinstance(item, dict):
                key = str(item.get("ability") or item.get("id") or "").strip()
                try:
                    iv = int(item.get("count", 0))
                except Exception:
                    continue
                if key and iv > 0:
                    counts[key] = counts.get(key, 0) + iv
    return dict(sorted(counts.items(), key=lambda kv: (-kv[1], kv[0])))


def parse_apm_cap_drops_line(line: str) -> dict[str, Any] | None:
    """Parse a single `[APM_CAP_DROPS] ...` stderr line."""
    idx = line.find("[APM_CAP_DROPS]")
    if idx < 0:
        return None
    tail = line[idx + len("[APM_CAP_DROPS]"):].strip()
    if not tail:
        return None

    def _int_field(names: tuple[str, ...]) -> int:
        for nm in names:
            m = re.search(rf"\b{re.escape(nm)}=(-?\d+)\b", tail)
            if m:
                return int(m.group(1))
        return 0

    total = _int_field(("total",))
    tok = _int_field(("tok", "token_bucket"))
    cap = _int_field(("cap", "rolling_hard_cap"))
    by_tier = {t: _int_field((t, t.lower())) for t in APM_DROP_TIERS}

    top_abilities: dict[str, int] = {}
    m_top = re.search(r"\btop=([^\s]+)", tail)
    if m_top:
        raw_top = m_top.group(1).strip()
        if raw_top and raw_top.lower() not in ("none", "-", "()", "null"):
            for entry in raw_top.split(","):
                entry = entry.strip()
                if ":" not in entry:
                    continue
                ab, cnt_s = entry.rsplit(":", 1)
                ab = ab.strip()
                try:
                    cnt = int(cnt_s.strip())
                except Exception:
                    continue
                if ab and cnt > 0:
                    top_abilities[ab] = top_abilities.get(ab, 0) + cnt
            top_abilities = dict(sorted(top_abilities.items(), key=lambda kv: (-kv[1], kv[0])))

    return {
        "total": total,
        "tok": tok,
        "cap": cap,
        "by_tier": by_tier,
        "top_abilities": top_abilities,
    }


def parse_apm_cap_drops(log_path: Path, telemetry: dict[str, Any] | None = None) -> dict[str, Any] | None:
    """Extract per-match APM-cap drop telemetry from JSON summary or `[APM_CAP_DROPS]` stderr line."""
    if isinstance(telemetry, dict) and isinstance(telemetry.get("apm_cap_drops"), dict):
        raw = telemetry["apm_cap_drops"]
        bt_raw = raw.get("by_tier") if isinstance(raw.get("by_tier"), dict) else {}
        by_tier = {
            t: int(bt_raw.get(t, bt_raw.get(t.lower(), 0)) or 0)
            for t in APM_DROP_TIERS
        }
        top_src = raw.get("top_abilities") if raw.get("top_abilities") is not None else raw.get("by_ability")
        out: dict[str, Any] = {
            "total": int(raw.get("total", 0) or 0),
            "tok": int(raw.get("token_bucket", raw.get("tok", 0)) or 0),
            "cap": int(raw.get("rolling_hard_cap", raw.get("cap", 0)) or 0),
            "by_tier": by_tier,
            "top_abilities": _normalize_ability_counts(top_src),
        }
        if isinstance(raw.get("by_minute"), dict):
            bm: dict[str, int] = {}
            for k, v in raw["by_minute"].items():
                try:
                    iv = int(v)
                except Exception:
                    continue
                if iv > 0:
                    bm[str(k)] = iv
            if bm:
                out["by_minute"] = dict(sorted(bm.items(), key=lambda kv: int(kv[0]) if kv[0].isdigit() else 9999))
        return out

    if not log_path.is_file():
        return None
    try:
        lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
    except Exception:
        return None
    for line in reversed(lines):
        if "[APM_CAP_DROPS]" in line:
            parsed = parse_apm_cap_drops_line(line)
            if parsed is not None:
                return parsed
    return None


def aggregate_apm_cap_drops(records: list[dict[str, Any]]) -> dict[str, Any]:
    """Aggregate per-match APM-cap drop stats across a run."""
    matches_parsed = 0
    matches_with_drops = 0
    total_drops = 0
    total_tok = 0
    total_cap = 0
    by_tier = {t: 0 for t in APM_DROP_TIERS}
    ability_totals: dict[str, int] = {}
    minute_totals: dict[str, int] = {}
    worst: list[dict[str, Any]] = []

    for r in records:
        d = r.get("apm_cap_drops")
        if not isinstance(d, dict):
            telem = r.get("our_telemetry")
            if isinstance(telem, dict) and isinstance(telem.get("apm_cap_drops"), dict):
                d = parse_apm_cap_drops(Path(), telem)
        if not isinstance(d, dict):
            continue
        matches_parsed += 1
        tot = int(d.get("total", 0) or 0)
        tok = int(d.get("tok", d.get("token_bucket", 0)) or 0)
        cap = int(d.get("cap", d.get("rolling_hard_cap", 0)) or 0)
        total_drops += tot
        total_tok += tok
        total_cap += cap
        bt = d.get("by_tier") if isinstance(d.get("by_tier"), dict) else {}
        tier_row: dict[str, int] = {}
        for t in APM_DROP_TIERS:
            v = int(bt.get(t, bt.get(t.lower(), 0)) or 0)
            by_tier[t] += v
            tier_row[t] = v
        ab_map = _normalize_ability_counts(d.get("top_abilities") if d.get("top_abilities") is not None else d.get("by_ability"))
        for ab, cnt in ab_map.items():
            ability_totals[ab] = ability_totals.get(ab, 0) + cnt
        if isinstance(d.get("by_minute"), dict):
            for mk, mv in d["by_minute"].items():
                try:
                    iv = int(mv)
                except Exception:
                    continue
                if iv > 0:
                    minute_totals[str(mk)] = minute_totals.get(str(mk), 0) + iv
        if tot > 0:
            matches_with_drops += 1
            worst.append({
                "index": r.get("index"),
                "bot1": r.get("bot1"),
                "bot2": r.get("bot2"),
                "map": r.get("map"),
                "outcome": r.get("outcome"),
                "total": tot,
                "tok": tok,
                "cap": cap,
                "by_tier": tier_row,
                "top_abilities": dict(list(ab_map.items())[:5]),
            })

    top_abilities = dict(sorted(ability_totals.items(), key=lambda kv: (-kv[1], kv[0]))[:12])
    worst.sort(key=lambda item: (-item["total"], item.get("index") or 0))
    out: dict[str, Any] = {
        "matches_parsed": matches_parsed,
        "matches_with_drops": matches_with_drops,
        "total_drops": total_drops,
        "tok": total_tok,
        "cap": total_cap,
        "by_tier": by_tier,
        "top_abilities": top_abilities,
        "worst_matches": worst[:5],
    }
    if minute_totals:
        out["by_minute"] = dict(sorted(minute_totals.items(), key=lambda kv: int(kv[0]) if kv[0].isdigit() else 9999))
    return out


def classify_result(raw_result: str) -> str:
    if raw_result in ("Player1Win", "Player2Crash", "Player2TimeOut"):
        return "Win"
    if raw_result in ("Player2Win", "Player1Crash", "Player1TimeOut"):
        return "Loss"
    if raw_result == "Tie":
        return "Tie"
    return "Error"


def force_rm_container(runtime: str, cname: str) -> None:
    try:
        subprocess.run(
            [runtime, "rm", "-f", cname],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=20,
        )
    except Exception:
        pass


def _score_single_replay_gs(
    replay_path: Path,
    our_log_path: Path | None,
    repo_dir: Path,
    scratch_root: Path,
    slug: str,
) -> float | None:
    """Score a single replay via score-replay-batch.rkt when SPRT early-stop needs live GS."""
    score_rkt = repo_dir / "tools" / "score-replay-batch.rkt"
    if not replay_path.is_file() or not score_rkt.is_file() or not shutil.which("racket"):
        return None
    tmp_dir = scratch_root / f".sprt_score_{slug}"
    tmp_replays = tmp_dir / "replays"
    tmp_logs = tmp_dir / "logs"
    out_json = tmp_dir / "score.json"
    try:
        tmp_replays.mkdir(parents=True, exist_ok=True)
        tmp_logs.mkdir(parents=True, exist_ok=True)
        copy_file_cow(replay_path, tmp_replays / replay_path.name)
        if our_log_path is not None and our_log_path.is_file():
            copy_file_cow(our_log_path, tmp_logs / our_log_path.name)
        subprocess.run(
            ["racket", str(score_rkt), "-j", "1", "--json", str(out_json), str(tmp_dir)],
            cwd=repo_dir,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=60,
            check=False,
        )
        if out_json.is_file():
            doc = json.loads(out_json.read_text(encoding="utf-8"))
            matches = doc.get("matches") if isinstance(doc, dict) else None
            if isinstance(matches, list) and matches and isinstance(matches[0], dict):
                return _coerce_finite_float(matches[0].get("game_state_score"))
    except Exception:
        return None
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)
    return None


def _wait_with_stop_events(
    delay_sec: float,
    stop_event: threading.Event | None,
) -> bool:
    """Wait up to delay_sec, returning True immediately if SHUTDOWN_EVENT or stop_event fires."""
    deadline = time.monotonic() + max(0.0, delay_sec)
    while True:
        if SHUTDOWN_EVENT.is_set() or (stop_event is not None and stop_event.is_set()):
            return True
        rem = deadline - time.monotonic()
        if rem <= 0.0:
            return False
        SHUTDOWN_EVENT.wait(timeout=min(0.05, rem))


def play_paired_start(task: MatchTask, reference: dict, launch) -> dict[str, Any]:
    """Condition on the reference opening before either bot plays a step."""
    key = task.bot1.name, task.bot2.name, task.map_name, task.random_seed
    expected = reference.get(key)
    if not expected:
        return launch(None, 0)
    # Two spawns, with three possible races for Random. Under independent
    # uniform rolls, 7 or 26 draws leave <1% unmatched with at most one
    # Random player. Keep the same caps for two Random players.
    draws = 26 if task.bot1.race == "R" or len(expected) == 4 else 7
    rejected = []
    started = time.monotonic()
    discarded_sec = 0.0
    for attempt in range(draws):
        # Always play the last draw. Keep the original fixture seed, never
        # retry a played game, and let post-game verification decide eligibility.
        limit = ("time" if discarded_sec >= 180 else
                 "draws" if attempt == draws - 1 else None)
        row = launch(None if limit else expected, attempt)
        if "rejected_lobby" not in row:
            row["paired_start"] = expected
            row["rejected_lobbies"] = rejected
            row["lobby_wait_sec"] = round(discarded_sec, 2)
            row["lobby_limit"] = limit
            return row
        if limit or set(row) != {"rejected_lobby"}:
            raise RuntimeError("Ambiguous lobby rejection")
        rejected.append(row["rejected_lobby"])
        discarded_sec = time.monotonic() - started
    raise RuntimeError("Unexpected lobby rejection without an active start filter")


def reference_starts(rows) -> dict:
    result = {}
    for row in rows:
        xy = row.get("p1_start_xy")
        race = (row.get("our_telemetry") or {}).get("actual_race_played")
        if (not isinstance(xy, list) or len(xy) != 2 or
                not all(type(x) in (float, int) and math.isfinite(x) for x in xy)
                or race not in ("Protoss", "Terran", "Zerg")
                or not row.get("random_seed")):
            continue
        start = [*xy, race]
        if row.get("bot2_race") in ("R", "Random"):
            evidence = row.get("random_start")
            if not isinstance(evidence, dict):
                continue
            opponent = evidence.get("opponent")
            if opponent not in ("Protoss", "Terran", "Zerg"):
                continue
            try:
                if hashlib.sha256(Path(row["replay_path"]).read_bytes()).hexdigest() != evidence.get("sha256"):
                    continue
            except (KeyError, OSError, TypeError):
                continue
            start.append(opponent)
        elif row.get("bot2_race") not in ("P", "T", "Z"):
            continue
        key = row["bot1"], row["bot2"], row["map"], row["random_seed"]
        if key in result:
            raise ValueError(f"Duplicate reference fixture: {key}")
        result[key] = start
    return result


def run_single_match(
    task: MatchTask,
    total_matches: int,
    run_dir: Path,
    arena_dir: Path,
    repo_dir: Path,
    mothman_mode: str,
    image: str,
    runtime: str,
    timeout_sec: int,
    max_game_time: int,
    max_frame_time: int,
    strikes: int,
    realtime: bool,
    keep_workdirs: bool,
    run_id_short: str,
    network_mode: str = "none",
    launch_delay_sec: float = 0.0,
    stop_event: threading.Event | None = None,
    score_single_replay: bool = False,
    paired_start: list | None = None,
    lobby_attempt: int = 0,
) -> dict[str, Any]:
    if launch_delay_sec > 0.0:
        _wait_with_stop_events(launch_delay_sec, stop_event)
    if stop_event is not None and stop_event.is_set() and not SHUTDOWN_EVENT.is_set():
        return {
            "index": task.index,
            "slug": task.slug,
            "cohort": task.cohort,
            "bot1": task.bot1.name,
            "bot1_race": task.bot1.race,
            "bot2": task.bot2.name,
            "bot2_race": task.bot2.race,
            "bot2_type": task.bot2.bot_type,
            "bot2_elo": task.bot2.elo,
            "map": task.map_name,
            "raw_result": "SkippedEarlyStop",
            "outcome": "Skipped",
            "skipped_early_stop": True,
            "game_steps": 0,
            "game_minutes": 0.0,
            "wall_sec": 0.0,
        }
    if SHUTDOWN_EVENT.is_set():
        return {
            "index": task.index,
            "slug": task.slug,
            "cohort": task.cohort,
            "bot1": task.bot1.name,
            "bot1_race": task.bot1.race,
            "bot2": task.bot2.name,
            "bot2_race": task.bot2.race,
            "bot2_type": task.bot2.bot_type,
            "bot2_elo": task.bot2.elo,
            "map": task.map_name,
            "raw_result": "Cancelled",
            "outcome": "Error",
            "game_steps": 0,
            "game_minutes": 0.0,
            "wall_sec": 0.0,
        }

    workdir = run_dir / "workdirs" / (task.slug if not lobby_attempt else f"{task.slug}.lobby{lobby_attempt}")
    bots_dir = workdir / "bots"
    logs_dir = workdir / "logs"
    replays_dir = workdir / "replays"
    for d in (bots_dir, logs_dir, replays_dir):
        d.mkdir(parents=True, exist_ok=True)

    bot1_alias = task.bot1.name
    bot2_alias = f"{task.bot2.name}_p2" if task.bot2.name == task.bot1.name else task.bot2.name
    bot1_orig = task.bot1.source_bot_name or task.bot1.name
    bot2_orig = task.bot2.source_bot_name or task.bot2.name

    assert task.bot1.source_dir is not None and task.bot2.source_dir is not None
    clone_bot_dir(
        task.bot1.source_dir,
        bots_dir / bot1_alias,
        bot1_orig,
        bot1_alias,
        task.bot1.bot_type,
        cheese_mode=task.bot1.cheese_mode,
        cheese_profile=task.bot1.cheese_profile,
    )
    clone_bot_dir(
        task.bot2.source_dir,
        bots_dir / bot2_alias,
        bot2_orig,
        bot2_alias,
        task.bot2.bot_type,
        cheese_mode=task.bot2.cheese_mode,
        cheese_profile=task.bot2.cheese_profile,
    )

    eff_max_game_time = task.max_game_time if task.max_game_time is not None else max_game_time
    eff_timeout_sec = task.timeout_sec if task.timeout_sec is not None else timeout_sec

    cfg_path = workdir / "config.toml"
    write_config_toml(cfg_path, eff_max_game_time, max_frame_time, strikes, realtime)

    matches_path = workdir / "matches"
    matches_path.write_text(
        f"1,{bot1_alias},{task.bot1.race},{task.bot1.bot_type},"
        f"2,{bot2_alias},{task.bot2.race},{task.bot2.bot_type},"
        f"{task.map_name}\n",
        encoding="utf-8",
    )

    results_path = workdir / "results.json"
    results_path.write_text("", encoding="utf-8")

    cname = f"sc2a-{run_id_short}-m{task.index:03d}-{os.getpid()}"
    maps_host_dir = arena_dir / "maps"
    proxy_script = Path(__file__).resolve().parent / "sc2-match-proxy.py"

    cmd = [
        runtime,
        "run",
        "--rm",
        "--name",
        cname,
        "--entrypoint",
        "python",
    ]
    if network_mode:
        cmd.extend(["--network", network_mode])
    cmd.extend([
        "-v",
        f"{maps_host_dir}:/root/StarCraftII/Maps:ro",
        "-v",
        f"{bots_dir}:/bots:rw",
        "-v",
        f"{logs_dir}:/logs:rw",
        "-v",
        f"{replays_dir}:/replays:rw",
        "-v",
        f"{results_path}:/app/results.json:rw",
        "-v",
        f"{proxy_script}:/harness/sc2-match-proxy.py:ro",
    ])

    need_source_racket = (
        task.bot1.bot_mode == "source"
        or task.bot2.bot_mode == "source"
        or (mothman_mode == "source" and (task.bot1.is_mothman or task.bot2.is_mothman))
    )
    if need_source_racket:
        racket_etc = arena_dir / "cache" / "racket-etc"
        portable_racket = repo_dir / "ladder" / ".cache" / "racket_runtime" / "bin" / "racket"
        cmd.extend([
            "-v", f"{racket_etc}:/etc/racket-portable:ro",
            "-v", f"{portable_racket}:/usr/local/bin/racket:ro",
            "-v", "/usr/share/racket:/usr/share/racket:ro",
            "-v", "/usr/lib/x86_64-linux-gnu/racket:/usr/lib/x86_64-linux-gnu/racket:ro",
            "-v", f"{repo_dir}:/mothman-repo:ro",
        ])

    cmd.extend([
        image,
        "/harness/sc2-match-proxy.py",
        "--validate-race",  # Enforce the roster even if a bot requests Random.
        "--bot1-name", bot1_alias,
        "--bot1-race", task.bot1.race,
        "--bot1-type", task.bot1.bot_type,
        "--bot1-id", sanitize_slug(task.bot1.name),
        "--bot2-name", bot2_alias,
        "--bot2-race", task.bot2.race,
        "--bot2-type", task.bot2.bot_type,
        "--bot2-id", sanitize_slug(task.bot2.name),
        "--map", task.map_name,
        "--replay-path", f"/replays/{task.slug}.SC2Replay",
        "--results-path", "/app/results.json",
        "--max-game-time", str(eff_max_game_time),
        "--wall-timeout-sec", str(max(30, eff_timeout_sec - 25)),
    ])
    if task.random_seed > 0:
        cmd.extend(["--random-seed", str(task.random_seed)])
    if paired_start:
        cmd.extend(["--paired-start", json.dumps(paired_start)])
    if realtime:
        cmd.append("--realtime")

    controller_log_dest = run_dir / "logs" / f"{task.slug}_controller.log"
    our_log_dest = run_dir / "logs" / f"{task.slug}_{sanitize_slug(task.bot1.name)}.log"
    opp_log_dest = run_dir / "logs" / f"{task.slug}_{sanitize_slug(task.bot2.name)}.log"
    replay_dest = run_dir / "replays" / f"{task.slug}.SC2Replay"

    t0 = time.monotonic()
    timed_out = False
    exit_code = -1

    with ACTIVE_LOCK:
        ACTIVE_CONTAINERS.add(cname)

    try:
        with controller_log_dest.open("ab" if lobby_attempt else "wb") as clog:
            proc = subprocess.Popen(cmd, stdout=clog, stderr=subprocess.STDOUT)
            try:
                exit_code = proc.wait(timeout=eff_timeout_sec)
            except subprocess.TimeoutExpired:
                timed_out = True
                force_rm_container(runtime, cname)
                try:
                    proc.kill()
                    proc.wait(timeout=10)
                except Exception:
                    pass
    except Exception as exc:
        with controller_log_dest.open("ab") as clog:
            clog.write(f"\n[HARNESS_ERROR] {exc!r}\n".encode("utf-8"))
        force_rm_container(runtime, cname)
    finally:
        with ACTIVE_LOCK:
            ACTIVE_CONTAINERS.discard(cname)
        # Belt-and-suspenders: make sure container is gone
        if timed_out or SHUTDOWN_EVENT.is_set():
            force_rm_container(runtime, cname)

    wall_sec = round(time.monotonic() - t0, 2)

    if paired_start and exit_code == 0 and not timed_out and not any(replays_dir.glob("*.SC2Replay")):
        try:
            marker = json.loads(results_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            marker = {}
        if isinstance(marker, dict) and set(marker) == {"rejected_lobby"}:
            if not keep_workdirs:
                shutil.rmtree(workdir, ignore_errors=True)
            return marker

    # Collect replay
    replay_saved = ""
    found_replays = sorted(replays_dir.glob("*.SC2Replay"))
    if found_replays:
        shutil.copy2(found_replays[0], replay_dest)
        replay_saved = str(replay_dest)

    # Collect bot logs
    our_src_log = logs_dir / bot1_alias / "stderr.log"
    opp_src_log = logs_dir / bot2_alias / "stderr.log"
    our_log_saved = ""
    opp_log_saved = ""
    if our_src_log.is_file():
        shutil.copy2(our_src_log, our_log_dest)
        our_log_saved = str(our_log_dest)
    if opp_src_log.is_file():
        shutil.copy2(opp_src_log, opp_log_dest)
        opp_log_saved = str(opp_log_dest)

    # Parse results.json
    wall_timeout_tie = False
    raw_result = "HarnessTimeout" if timed_out else "ContainerError"
    game_steps = 0
    bot1_avg_step_ms: float | None = None
    bot2_avg_step_ms: float | None = None
    p1_start_xy: list[float] | None = None
    p2_start_xy: list[float] | None = None
    if results_path.is_file():
        txt = results_path.read_text(encoding="utf-8", errors="replace").strip()
        if txt:
            try:
                rdata = json.loads(txt)
                res_list = rdata.get("results", [])
                if res_list:
                    r0 = res_list[0]
                    raw_result = str(r0.get("type", raw_result))
                    wall_timeout_tie = raw_result == "Tie" and any(
                        str(r0.get(field, "")).startswith("WallTimeout(")
                        for field in ("p1_error", "p2_error")
                    )
                    game_steps = int(r0.get("game_steps", 0) or 0)
                    if r0.get("bot1_avg_step_time") is not None:
                        bot1_avg_step_ms = round(float(r0["bot1_avg_step_time"]) * 1000.0, 2)
                    if r0.get("bot2_avg_step_time") is not None:
                        bot2_avg_step_ms = round(float(r0["bot2_avg_step_time"]) * 1000.0, 2)
                    if isinstance(r0.get("p1_start_xy"), list) and len(r0["p1_start_xy"]) == 2:
                        p1_start_xy = [float(r0["p1_start_xy"][0]), float(r0["p1_start_xy"][1])]
                    if isinstance(r0.get("p2_start_xy"), list) and len(r0["p2_start_xy"]) == 2:
                        p2_start_xy = [float(r0["p2_start_xy"][0]), float(r0["p2_start_xy"][1])]
            except Exception:
                pass

    our_telemetry = parse_mothman_telemetry(our_log_dest) if our_log_saved else {}
    opp_telemetry = parse_mothman_telemetry(opp_log_dest) if (opp_log_saved and task.bot2.is_mothman) else {}
    our_apm_cap_drops = parse_apm_cap_drops(our_log_dest, our_telemetry) if our_log_saved else None
    opp_apm_cap_drops = parse_apm_cap_drops(opp_log_dest, opp_telemetry) if (opp_log_saved and task.bot2.is_mothman) else None
    outcome = classify_result(raw_result)
    game_minutes = round(game_steps / (22.4 * 60.0), 2) if game_steps > 0 else 0.0

    # Clean up bulky cloned bots workdir unless requested to keep
    if not keep_workdirs:
        try:
            shutil.rmtree(workdir)
        except Exception:
            pass

    step_str = f"{bot1_avg_step_ms:.2f}ms" if bot1_avg_step_ms is not None else "n/a"
    pw = our_telemetry.get("peak_workers", "-")
    pb = our_telemetry.get("peak_bases", "-")
    pa = our_telemetry.get("peak_army_supply", "-")
    apm_drop_str = f" | apmDrop={our_apm_cap_drops['total']}" if (our_apm_cap_drops and our_apm_cap_drops.get("total", 0) > 0) else ""
    coh_tag = f"[{task.cohort.upper()}] " if task.cohort == "selfplay" else ""
    log(
        f"[{task.index:02d}/{total_matches:02d}] {coh_tag}{task.bot1.name}({task.bot1.race}) vs "
        f"{task.bot2.name}({task.bot2.race},{task.bot2.bot_type}) on {task.map_name} -> "
        f"{outcome} ({raw_result}) | {game_steps} loops ({game_minutes:.1f}m) | "
        f"{wall_sec:.1f}s | step={step_str} | pkW={pw} pkB={pb} pkA={pa}{apm_drop_str}"
    )

    rec: dict[str, Any] = {
        "index": task.index,
        "slug": task.slug,
        "cohort": task.cohort,
        "bot1": task.bot1.name,
        "bot1_race": task.bot1.race,
        "bot2": task.bot2.name,
        "bot2_race": task.bot2.race,
        "bot2_type": task.bot2.bot_type,
        "bot2_elo": task.bot2.elo,
        "map": task.map_name,
        "random_seed": task.random_seed,
        "max_game_time": eff_max_game_time,
        "p1_start_xy": p1_start_xy,
        "p2_start_xy": p2_start_xy,
        "raw_result": raw_result,
        "outcome": outcome,
        "exit_code": exit_code,
        "timed_out": timed_out or wall_timeout_tie,
        "game_steps": game_steps,
        "game_minutes": game_minutes,
        "wall_sec": wall_sec,
        "bot1_avg_step_ms": bot1_avg_step_ms,
        "bot2_avg_step_ms": bot2_avg_step_ms,
        "our_telemetry": our_telemetry,
        "replay_path": replay_saved,
        "our_log_path": our_log_saved,
        "opp_log_path": opp_log_saved,
        "controller_log_path": str(controller_log_dest),
    }
    if task.suite:
        rec["suite"] = task.suite
    if wall_timeout_tie:
        rec.update(wall_timeout_tie=True, tie_cause="cpu_wall_timeout")
    if task.bot1.cheese_mode or task.bot1.cheese_profile:
        rec["bot1_cheese_mode"] = True
        rec["bot1_cheese_profile"] = task.bot1.cheese_profile or "auto"
    if task.bot2.cheese_mode or task.bot2.cheese_profile:
        rec["bot2_cheese_mode"] = True
        rec["bot2_cheese_profile"] = task.bot2.cheese_profile or "auto"
    if our_apm_cap_drops is not None:
        rec["apm_cap_drops"] = our_apm_cap_drops
    if opp_telemetry:
        rec["opp_telemetry"] = opp_telemetry
    if opp_apm_cap_drops is not None:
        rec["opp_apm_cap_drops"] = opp_apm_cap_drops
    if score_single_replay and replay_saved:
        gs_val = _score_single_replay_gs(
            replay_dest,
            our_log_dest if our_log_saved else None,
            repo_dir,
            run_dir,
            task.slug,
        )
        if gs_val is not None:
            rec["game_state_score"] = gs_val
    return rec


def aggregate_records(records: list[dict[str, Any]]) -> dict[str, Any]:
    wins = sum(1 for r in records if r["outcome"] == "Win")
    clean_wins = sum(1 for r in records if r["raw_result"] == "Player1Win")
    opp_fault_wins = wins - clean_wins
    losses = sum(1 for r in records if r["outcome"] == "Loss")
    clean_losses = sum(1 for r in records if r["raw_result"] == "Player2Win")
    our_fault_losses = losses - clean_losses
    ties = sum(1 for r in records if r["outcome"] == "Tie")
    errors = sum(1 for r in records if r["outcome"] == "Error")
    decided = wins + losses + ties
    win_rate = round(100.0 * wins / decided, 1) if decided > 0 else 0.0
    avg_wall = round(sum(r["wall_sec"] for r in records) / len(records), 1) if records else 0.0
    avg_min = round(sum(r["game_minutes"] for r in records) / len(records), 2) if records else 0.0
    step_vals = [r["bot1_avg_step_ms"] for r in records if r.get("bot1_avg_step_ms") is not None]
    avg_step_ms = round(sum(step_vals) / len(step_vals), 2) if step_vals else None
    mm_avg = [r["our_telemetry"]["avg_step_ms"] for r in records if isinstance(r.get("our_telemetry"), dict) and r["our_telemetry"].get("avg_step_ms") is not None]
    mm_p95 = [r["our_telemetry"]["p95_step_ms"] for r in records if isinstance(r.get("our_telemetry"), dict) and r["our_telemetry"].get("p95_step_ms") is not None]
    mm_max = [r["our_telemetry"]["max_step_ms"] for r in records if isinstance(r.get("our_telemetry"), dict) and r["our_telemetry"].get("max_step_ms") is not None]
    return {
        "matches": len(records),
        "wins": wins,
        "clean_wins": clean_wins,
        "opp_crash_or_timeout_wins": opp_fault_wins,
        "losses": losses,
        "clean_losses": clean_losses,
        "our_crash_or_timeout_losses": our_fault_losses,
        "ties": ties,
        "errors": errors,
        "win_rate_pct": win_rate,
        "avg_game_minutes": avg_min,
        "avg_wall_sec": avg_wall,
        "avg_bot1_step_ms": avg_step_ms,
        "mothman_avg_step_ms": round(sum(mm_avg) / len(mm_avg), 2) if mm_avg else None,
        "mothman_p95_step_ms": round(sum(mm_p95) / len(mm_p95), 2) if mm_p95 else None,
        "mothman_max_step_ms": round(max(mm_max), 2) if mm_max else None,
    }


def aggregate_spawn_balance(records: list[dict[str, Any]]) -> dict[str, Any]:
    """Compute North/South and quadrant spawn balance from (p1_start_xy, p2_start_xy).

    Uses relative placement (p1_y >= p2_y -> North, p1_x >= p2_x -> East) so it works
    cleanly on any map size without needing map dimensions.
    """
    def _bucket(rows: list[dict[str, Any]]) -> dict[str, Any]:
        north = south = 0
        quads = {"NE": 0, "NW": 0, "SE": 0, "SW": 0}
        for r in rows:
            p1 = r.get("p1_start_xy")
            p2 = r.get("p2_start_xy")
            if not (isinstance(p1, list) and len(p1) == 2 and isinstance(p2, list) and len(p2) == 2):
                continue
            is_n = float(p1[1]) >= float(p2[1])
            is_e = float(p1[0]) >= float(p2[0])
            if is_n:
                north += 1
            else:
                south += 1
            q = ("N" if is_n else "S") + ("E" if is_e else "W")
            quads[q] += 1
        n = north + south
        return {
            "observed": n,
            "north": north,
            "south": south,
            "north_pct": round(100.0 * north / n, 1) if n > 0 else 0.0,
            "south_pct": round(100.0 * south / n, 1) if n > 0 else 0.0,
            "quadrants": quads,
        }

    by_bot: dict[str, Any] = {}
    for b in sorted({str(r.get("bot1") or "") for r in records if r.get("bot1")}):
        by_bot[b] = _bucket([r for r in records if r.get("bot1") == b])
    return {
        "overall": _bucket(records),
        "by_bot": by_bot,
    }


def aggregate_cheese_vulnerability(records: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Aggregate per-opponent Cheese Vulnerability table for Version C Cheese Radar runs.

    Ranks opponents by vulnerability (highest cheese win-rate first, then fastest avg win time).
    """
    by_opp: dict[str, list[dict[str, Any]]] = {}
    for r in records:
        if r.get("cohort") == "selfplay":
            continue
        opp = str(r.get("bot2") or "").strip()
        if not opp:
            continue
        by_opp.setdefault(opp, []).append(r)

    rows: list[dict[str, Any]] = []
    for opp, grp in by_opp.items():
        w = sum(1 for r in grp if r.get("outcome") == "Win")
        l = sum(1 for r in grp if r.get("outcome") == "Loss")
        t = sum(1 for r in grp if r.get("outcome") == "Tie")
        e = sum(1 for r in grp if r.get("outcome") == "Error")
        dec = w + l + t
        wr = round(100.0 * w / dec, 1) if dec > 0 else 0.0
        win_mins = [float(r["game_minutes"]) for r in grp if r.get("outcome") == "Win" and r.get("game_minutes")]
        avg_win_min = round(sum(win_mins) / len(win_mins), 2) if win_mins else None
        sub6_wins = sum(1 for m in win_mins if m <= 6.0)
        by_race: dict[str, str] = {}
        for r in grp:
            rc = str(r.get("bot1_race") or "?")
            oc = str(r.get("outcome") or "?")[0]
            by_race[rc] = oc
        rows.append({
            "opponent": opp,
            "opp_race": str(grp[0].get("bot2_race") or "?"),
            "cohort": str(grp[0].get("cohort") or "unknown"),
            "elo": grp[0].get("bot2_elo"),
            "matches": len(grp),
            "wins": w,
            "losses": l,
            "ties": t,
            "errors": e,
            "cheese_wr_pct": wr,
            "sub6_wins": sub6_wins,
            "avg_win_minutes": avg_win_min,
            "by_cheese_race": dict(sorted(by_race.items())),
        })
    rows.sort(key=lambda x: (-x["cheese_wr_pct"], -x["wins"], x["avg_win_minutes"] if x["avg_win_minutes"] is not None else 999.0, x["opponent"].lower()))
    return rows


def format_summary_text(summary: dict[str, Any]) -> str:
    t = summary["totals"]
    lines = [
        "=" * 96,
        f"LOCAL REAL-SC2 PARALLEL BENCHMARK SUMMARY | run_id={summary['run_id']}",
        f"commit={summary['repo_commit']} | mode={summary['mothman_mode']} | "
        f"order={summary.get('schedule_order', 'unknown')} | "
        f"concurrency={summary['concurrency']} | wall={summary['wall_elapsed_sec']}s | "
        f"image={summary['image']}",
        "=" * 96,
        f"OVERALL: {t['wins']}W - {t['losses']}L - {t['ties']}T ({t['errors']} err) | "
        f"WR={t['win_rate_pct']}% | clean={t['clean_wins']}W-{t['clean_losses']}L | "
        f"oppFault={t['opp_crash_or_timeout_wins']} | ourFault={t['our_crash_or_timeout_losses']} | "
        f"avgGame={t['avg_game_minutes']}m | avgStep={t['avg_bot1_step_ms']}ms",
    ]
    sprt_info = summary.get("sprt_early_stop")
    if isinstance(sprt_info, dict) and sprt_info.get("triggered"):
        lines.append(format_sprt_banner(sprt_info))
    apm_drops = summary.get("apm_cap_drops")
    if isinstance(apm_drops, dict) and apm_drops.get("matches_parsed", 0) > 0:
        bt = apm_drops.get("by_tier") or {}
        top_ab = apm_drops.get("top_abilities") or {}
        top_str = ",".join(f"{k}:{v}" for k, v in list(top_ab.items())[:6]) or "none"
        worst_list = apm_drops.get("worst_matches") or []
        worst_str = (
            " | worst=" + ",".join(f"#{w['index']}({w['total']})" for w in worst_list[:3])
            if worst_list
            else ""
        )
        lines.append(
            f"APM_CAP_DROPS: total={apm_drops.get('total_drops', 0)} "
            f"(tok={apm_drops.get('tok', 0)}, cap={apm_drops.get('cap', 0)}) | "
            f"matches={apm_drops.get('matches_with_drops', 0)}/{apm_drops.get('matches_parsed', 0)} | "
            f"P0={bt.get('P0', 0)} P1={bt.get('P1', 0)} P2={bt.get('P2', 0)} "
            f"P3={bt.get('P3', 0)} P4={bt.get('P4', 0)} | top={top_str}{worst_str}"
        )
    sb = summary.get("spawn_balance")
    if isinstance(sb, dict):
        ov = sb.get("overall") or {}
        if ov.get("observed", 0) > 0:
            q = ov.get("quadrants") or {}
            per_bot_parts = []
            for bname, bv in sorted((sb.get("by_bot") or {}).items()):
                if bv.get("observed", 0) > 0:
                    short = bname.replace("Mothman-", "")
                    per_bot_parts.append(f"{short}:{bv['north']}N/{bv['south']}S({bv['north_pct']:.0f}%N)")
            per_bot_str = (" | " + " ".join(per_bot_parts)) if per_bot_parts else ""
            lines.append(
                f"Spawn balance: {ov['north']}N/{ov['south']}S ({ov['north_pct']:.1f}%N) "
                f"[NE={q.get('NE', 0)} NW={q.get('NW', 0)} SE={q.get('SE', 0)} SW={q.get('SW', 0)}]"
                f"{per_bot_str}"
            )
    lines.extend([
        "",
        "--- Per Our Bot ---",
    ])
    for k, v in sorted(summary["by_bot"].items()):
        lines.append(
            f"  {k:<12} {v['wins']:>2}W-{v['losses']:<2}L-{v['ties']:<2}T "
            f"(err={v['errors']}) WR={v['win_rate_pct']:>5.1f}% | "
            f"clean={v['clean_wins']}W-{v['clean_losses']}L | avgGame={v['avg_game_minutes']:.1f}m"
        )
    lines.append("")
    lines.append("--- Per Opponent ---")
    for k, v in sorted(summary["by_opponent"].items()):
        lines.append(
            f"  {k:<22} {v['wins']:>2}W-{v['losses']:<2}L-{v['ties']:<2}T "
            f"(err={v['errors']}) WR={v['win_rate_pct']:>5.1f}% | "
            f"clean={v['clean_wins']}W-{v['clean_losses']}L | oppFault={v['opp_crash_or_timeout_wins']}"
        )
    if summary.get("by_cohort"):
        lines.append("")
        lines.append("--- Per Cohort ---")
        for k, v in sorted(summary["by_cohort"].items()):
            lines.append(
                f"  {k:<12} {v['wins']:>2}W-{v['losses']:<2}L-{v['ties']:<2}T "
                f"(err={v['errors']}) WR={v['win_rate_pct']:>5.1f}% | "
                f"clean={v['clean_wins']}W-{v['clean_losses']}L | avgGame={v['avg_game_minutes']:.1f}m"
            )
    cv_rows = summary.get("cheese_vulnerability")
    if isinstance(cv_rows, list) and cv_rows:
        lines.append("")
        lines.append("--- Cheese Vulnerability (by Opponent) ---")
        lines.append(f"  {'Opponent':<22} {'Race':<4} {'Coh':<7} {'W-L-T':<7} {'CheeseWR':>8} {'<6m':>4} {'AvgWin':>7}  {'ByRace'}")
        for row in cv_rows:
            wlt = f"{row['wins']}-{row['losses']}-{row['ties']}"
            avg_w = f"{row['avg_win_minutes']:.1f}m" if row.get("avg_win_minutes") is not None else "-"
            br = " ".join(f"{k}:{v}" for k, v in sorted((row.get("by_cheese_race") or {}).items()))
            lines.append(
                f"  {row['opponent']:<22} {row['opp_race']:<4} {row['cohort'][:7]:<7} "
                f"{wlt:<7} {row['cheese_wr_pct']:>7.1f}% {row['sub6_wins']:>4} {avg_w:>7}  {br}"
            )
    lines.append("")
    lines.append("--- Match Details ---")
    lines.append(f"{'#':>3} {'Cohort':<8} {'Bot':<10} {'Opponent':<20} {'Map':<20} {'Outcome':<7} {'RawResult':<16} {'Loops':>6} {'Min':>5} {'Wall':>6} {'Step':>6}")
    for m in summary["matches"]:
        st = f"{m['bot1_avg_step_ms']:.1f}ms" if m.get("bot1_avg_step_ms") is not None else "n/a"
        coh = str(m.get("cohort") or "-")[:8]
        lines.append(
            f"{m['index']:>3} {coh:<8} {m['bot1']:<10} {m['bot2']:<20} {m['map']:<20} "
            f"{m['outcome']:<7} {m['raw_result']:<16} {m['game_steps']:>6} "
            f"{m['game_minutes']:>5.1f} {m['wall_sec']:>5.1f}s {st:>6}"
        )
    lines.append("=" * 96)
    return "\n".join(lines) + "\n"


def resolve_bot_spec(
    name: str,
    roster: dict[str, BotSpec],
    mothman_mode: str,
    arena_dir: Path,
    repo_dir: Path,
    mothman_cache: dict[tuple[str, ...], Path],
    alias_name: str = "",
    stage_mothman: bool = True,
    cheese_profile: str | None = None,
) -> BotSpec:
    if (meta := mothman_variant(name, mothman_mode)) is not None:
        is_cheese = bool(meta.get("cheese_mode", False)) or bool(cheese_profile)
        eff_profile = (cheese_profile or str(meta.get("cheese_profile") or "") or ("auto" if is_cheese else "")).strip()
        src_dir: Path | None = None
        if stage_mothman:
            ckey = (name, mothman_mode, eff_profile if is_cheese else "")
            if ckey not in mothman_cache:
                mothman_cache[ckey] = stage_mothman_cache(
                    name, mothman_mode, arena_dir, repo_dir,
                    cheese_profile=eff_profile if is_cheese else None,
                )
            src_dir = mothman_cache[ckey]
        eff_name = alias_name or name
        return BotSpec(
            name=eff_name,
            race=meta["race"],
            bot_type="cpplinux",
            source_dir=src_dir,
            is_mothman=True,
            source_bot_name=name,
            bot_mode=mothman_mode,
            cheese_mode=is_cheese,
            cheese_profile=eff_profile,
        )
    if name in roster:
        return roster[name]
    ci = {k.lower(): k for k in roster}
    if name.lower() in ci:
        return roster[ci[name.lower()]]
    raise ValueError(f"Unknown bot {name!r}. Known Mothman: {sorted(MOTHMAN_VARIANTS)}; Roster: {sorted(roster)}")


CORE_12_HISTORICAL = frozenset({
    "12PoolBot", "Chance", "Creepy_strategies", "RustyNikolaj", "SmoothBrain",
    "Thssprtssbt", "mini-puck", "monsterbot", "oberon", "puck",
    "sludgement2-revived", "titania",
})

# High-signal 6-opponent canary preset (18 matches across Z/T/P; 6 matches for single race)
CANARY_6_OPPONENTS: tuple[str, ...] = (
    "oberon",
    "zig-reapers",
    "AxeFighter",
    "puck",
    "Creepy_strategies",
    "QueenBot",
)

# Built-in fallback wall-clock estimates (seconds) when no historical data exists.
# Preserves known slow-tier priority:
# QueenBot > AxeFighter > puck > Clicadinha > mini-puck > PolyMorph > onlyfans > RustyNikolaj
BUILTIN_SLOW_TIER_WALL_SEC: dict[str, float] = {
    "queenbot": 640.0,
    "axefighter": 610.0,
    "puck": 560.0,
    "clicadinha": 460.0,
    "mini-puck": 410.0,
    "polymorph": 370.0,
    "onlyfans": 310.0,
    "rustynikolaj": 270.0,
}
DEFAULT_FALLBACK_WALL_SEC = 150.0


def _percentile(values: list[float], pct: float) -> float:
    ordered = sorted(values)
    if not ordered:
        return DEFAULT_FALLBACK_WALL_SEC
    idx = int(round(pct * (len(ordered) - 1)))
    idx = max(0, min(len(ordered) - 1, idx))
    return float(ordered[idx])


def load_historical_wall_estimates(
    arena_dir: Path,
    max_recent_runs: int = 20,
    percentile: float = 0.75,
) -> tuple[dict[tuple[str, str], float], dict[str, float]]:
    """Load per-(bot1, bot2) and per-bot2 expected wall_sec estimates for LPT scheduling.

    Sources (highest fidelity first):
      1. Exact `wall_sec` from `arena_replays.sqlite` (read-only `?mode=ro`) if column exists.
      2. Exact `wall_sec` from up to `max_recent_runs` most recent `<arena_dir>/runs/*/results.json`.
      3. Scaled `duration_sec` fallback from `arena_replays.sqlite` (read-only `?mode=ro`) for pairs
         or opponents absent from exact wall-clock logs.
    Keys are normalized to lowercase strings for resilient lookup.
    """
    pair_wall_samples: dict[tuple[str, str], list[float]] = {}
    opp_wall_samples: dict[str, list[float]] = {}
    pair_dur_samples: dict[tuple[str, str], list[float]] = {}
    opp_dur_samples: dict[str, list[float]] = {}

    db_path = arena_dir / "arena_replays.sqlite"
    if db_path.is_file():
        con: sqlite3.Connection | None = None
        try:
            con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
            cur = con.cursor()
            cols = {str(row[1]).lower() for row in cur.execute("PRAGMA table_info(matches)").fetchall()}
            has_wall = "wall_sec" in cols
            has_dur = "duration_sec" in cols
            if has_wall and "bot" in cols and "opponent" in cols:
                rows = cur.execute(
                    "SELECT bot, opponent, wall_sec FROM matches "
                    "WHERE wall_sec IS NOT NULL AND wall_sec > 0 "
                    "ORDER BY rowid DESC LIMIT 2500"
                ).fetchall()
                for b1, b2, ws in rows:
                    if not b1 or not b2:
                        continue
                    try:
                        val = float(ws)
                    except Exception:
                        continue
                    if val > 0:
                        k1, k2 = str(b1).strip().lower(), str(b2).strip().lower()
                        pair_wall_samples.setdefault((k1, k2), []).append(val)
                        opp_wall_samples.setdefault(k2, []).append(val)
            if has_dur and "bot" in cols and "opponent" in cols:
                rows = cur.execute(
                    "SELECT bot, opponent, duration_sec FROM matches "
                    "WHERE duration_sec IS NOT NULL AND duration_sec > 0 "
                    "ORDER BY rowid DESC LIMIT 2500"
                ).fetchall()
                for b1, b2, ds in rows:
                    if not b1 or not b2:
                        continue
                    try:
                        val = float(ds) * 0.35
                    except Exception:
                        continue
                    if val > 0:
                        k1, k2 = str(b1).strip().lower(), str(b2).strip().lower()
                        pair_dur_samples.setdefault((k1, k2), []).append(val)
                        opp_dur_samples.setdefault(k2, []).append(val)
        except Exception:
            pass
        finally:
            if con is not None:
                try:
                    con.close()
                except Exception:
                    pass

    runs_dir = arena_dir / "runs"
    if runs_dir.is_dir():
        run_results = sorted(
            (p / "results.json" for p in runs_dir.iterdir() if p.is_dir() and (p / "results.json").is_file()),
            key=lambda p: p.parent.name,
            reverse=True,
        )[:max_recent_runs]
        for rp in run_results:
            try:
                data = json.loads(rp.read_text(encoding="utf-8"))
            except Exception:
                continue
            matches = data.get("matches") if isinstance(data, dict) else None
            if not isinstance(matches, list):
                continue
            for m in matches:
                if not isinstance(m, dict):
                    continue
                b1 = str(m.get("bot1") or "").strip().lower()
                b2 = str(m.get("bot2") or "").strip().lower()
                ws = m.get("wall_sec")
                if not b1 or not b2 or not isinstance(ws, (int, float)) or ws <= 0:
                    continue
                val = float(ws)
                pair_wall_samples.setdefault((b1, b2), []).append(val)
                opp_wall_samples.setdefault(b2, []).append(val)

    pair_est: dict[tuple[str, str], float] = {}
    opp_est: dict[str, float] = {}

    for k, vals in pair_dur_samples.items():
        pair_est[k] = _percentile(vals, percentile)
    for k, vals in opp_dur_samples.items():
        opp_est[k] = _percentile(vals, percentile)

    # Exact wall_sec samples override duration_sec heuristic
    for k, vals in pair_wall_samples.items():
        pair_est[k] = _percentile(vals, percentile)
    for k, vals in opp_wall_samples.items():
        opp_est[k] = _percentile(vals, percentile)

    return pair_est, opp_est


def estimate_match_wall_sec(
    bot1_name: str,
    bot2_name: str,
    pair_est: dict[tuple[str, str], float],
    opp_est: dict[str, float],
) -> float:
    k1 = bot1_name.strip().lower()
    k2 = bot2_name.strip().lower()
    if (k1, k2) in pair_est:
        return pair_est[(k1, k2)]
    if k2 in opp_est:
        return opp_est[k2]
    return BUILTIN_SLOW_TIER_WALL_SEC.get(k2, DEFAULT_FALLBACK_WALL_SEC)


def _infer_cohort(b2: BotSpec) -> str:
    if b2.is_mothman:
        return "selfplay"
    if b2.gauntlet_core:
        return "core"
    return "unseen"


def build_selfplay_pairs(n_matches: int) -> list[tuple[str, str]]:
    """Build `n_matches` Mothman-vs-Mothman pairs covering all 6 SC2 matchups first."""
    out: list[tuple[str, str]] = []
    round_idx = 0
    while len(out) < n_matches:
        seq = SELFPLAY_MATCHUPS_6 if (round_idx % 2 == 0) else SELFPLAY_MATCHUPS_REV
        for pair in seq:
            out.append(pair)
            if len(out) >= n_matches:
                break
        round_idx += 1
    return out


def build_match_tasks(
    args: argparse.Namespace,
    roster: dict[str, BotSpec],
    maps: list[str],
    arena_dir: Path,
    repo_dir: Path,
    stage_mothman: bool = True,
) -> list[MatchTask]:
    mothman_cache: dict[tuple[str, ...], Path] = {}
    tasks: list[MatchTask] = []
    bench_seed = normalize_bench_seed(getattr(args, "bench_seed", DEFAULT_BENCH_SEED))
    p1_cheese_profile = (getattr(args, "cheese_profile", None) or "").strip() or None
    p2_cheese_profile = (getattr(args, "p2_cheese_profile", None) or "").strip() or None

    if bool(getattr(args, "cheese_defense_drill", False)):
        for idx, (p1_var, p2_var, prof_id) in enumerate(CHEESE_DEFENSE_DRILL_18, start=1):
            eff_p2_prof = p2_cheese_profile or prof_id
            b1 = resolve_bot_spec(
                p1_var, roster, args.mothman_mode, arena_dir, repo_dir, mothman_cache,
                stage_mothman=stage_mothman,
                cheese_profile=p1_cheese_profile,
            )
            b2 = resolve_bot_spec(
                p2_var, roster, args.mothman_mode, arena_dir, repo_dir, mothman_cache,
                stage_mothman=stage_mothman,
                cheese_profile=eff_p2_prof,
            )
            mp, rseed = deterministic_map_and_seed(bench_seed, b1.name, f"{b2.name}:{eff_p2_prof}", 0, maps)
            slug = f"{idx:03d}_{sanitize_slug(b1.name)}_vs_{sanitize_slug(b2.name)}_{sanitize_slug(eff_p2_prof)}_{sanitize_slug(mp)}"
            tasks.append(MatchTask(idx, b1, b2, mp, slug, cohort="cheese_drill", random_seed=rseed))
        return tasks

    if args.match_file:
        mf = Path(args.match_file)
        raw = json.loads(mf.read_text(encoding="utf-8"))
        entries = raw["matches"] if isinstance(raw, dict) and "matches" in raw else raw
        schedule_order = str(getattr(args, "schedule_order", "sequential") or "sequential").lower()
        default_mgt = int(getattr(args, "max_game_time", STANDARD_DEFAULT_MAX_GAME_TIME) or STANDARD_DEFAULT_MAX_GAME_TIME)
        pair_est, opp_est = load_historical_wall_estimates(arena_dir) if schedule_order == "lpt" else ({}, {})
        pair_reps: dict[tuple[str, str], int] = {}
        for idx, item in enumerate(entries, start=1):
            p1_mode = str(item.get("p1_mode") or args.mothman_mode).strip()
            p2_mode = str(item.get("p2_mode") or args.mothman_mode).strip()
            p1_alias = str(item.get("p1_alias") or "").strip()
            p2_alias = str(item.get("p2_alias") or "").strip()
            b1 = resolve_bot_spec(
                item["bot"], roster, p1_mode, arena_dir, repo_dir, mothman_cache,
                alias_name=p1_alias,
                stage_mothman=stage_mothman,
                cheese_profile=item.get("cheese_profile") or p1_cheese_profile,
            )
            b2 = resolve_bot_spec(
                item["opponent"], roster, p2_mode, arena_dir, repo_dir, mothman_cache,
                alias_name=p2_alias,
                stage_mothman=stage_mothman,
                cheese_profile=item.get("p2_cheese_profile") or p2_cheese_profile,
            )
            rep_k = (b1.name, b2.name)
            rep_i = pair_reps.get(rep_k, 0)
            pair_reps[rep_k] = rep_i + 1
            det_mp, det_seed = deterministic_map_and_seed(bench_seed, b1.name, b2.name, rep_i, maps)
            mp = item.get("map") or det_mp
            mp = mp[:-7] if mp.lower().endswith(".sc2map") else mp
            rseed = int(item["random_seed"]) if item.get("random_seed") is not None else det_seed
            coh = str(item.get("cohort") or _infer_cohort(b2))
            suite = str(item.get("suite") or "").strip()
            item_mgt: int | None = None
            if item.get("max_game_time") is not None:
                item_mgt = int(item["max_game_time"])
                if item_mgt <= 0:
                    raise ValueError(f"match-file entry {idx} max_game_time must be positive")
            item_timeout: int | None = None
            if item.get("timeout_sec") is not None:
                item_timeout = int(item["timeout_sec"])
                if item_timeout <= 0:
                    raise ValueError(f"match-file entry {idx} timeout_sec must be positive")
            est = estimate_match_wall_sec(b1.name, b2.name, pair_est, opp_est) if schedule_order == "lpt" else None
            suite_prefix = f"{sanitize_slug(suite)}_" if suite else ""
            slug = f"{idx:03d}_{suite_prefix}{sanitize_slug(b1.name)}_vs_{sanitize_slug(b2.name)}_{sanitize_slug(mp)}"
            tasks.append(
                MatchTask(
                    idx,
                    b1,
                    b2,
                    mp,
                    slug,
                    cohort=coh,
                    est_wall_sec=round(est, 1) if est is not None else None,
                    random_seed=rseed,
                    suite=suite,
                    max_game_time=item_mgt,
                    timeout_sec=item_timeout,
                )
            )
        if schedule_order == "lpt":
            tasks.sort(
                key=lambda t: (
                    -(t.max_game_time if t.max_game_time is not None else default_mgt),
                    -(t.est_wall_sec if t.est_wall_sec is not None else 0.0),
                    t.index,
                )
            )
            tasks = [
                MatchTask(
                    new_idx,
                    t.bot1,
                    t.bot2,
                    t.map_name,
                    t.slug,
                    cohort=t.cohort,
                    est_wall_sec=t.est_wall_sec,
                    random_seed=t.random_seed,
                    suite=t.suite,
                    max_game_time=t.max_game_time,
                    timeout_sec=t.timeout_sec,
                )
                for new_idx, t in enumerate(tasks, start=1)
            ]
        return tasks

    if bool(getattr(args, "cheese_radar", False)):
        bot_names = ["Mothman-PC", "Mothman-TC", "Mothman-ZC"]
        opp_arg = "all"
    else:
        if args.bots.strip().lower() == "all":
            bot_names = ["Mothman-P", "Mothman-T", "Mothman-Z", "Mothman-X"]
        else:
            bot_names = [x.strip() for x in args.bots.split(",") if x.strip()]
        opp_arg = args.opponents.strip()
    opp_low = opp_arg.lower()
    want_selfplay = bool(getattr(args, "include_selfplay", False)) or (opp_low in ("self_6", "selfplay", "self"))
    if opp_low in ("self_6", "selfplay", "self", "none", ""):
        opp_names: list[str] = []
    elif opp_low == "all":
        opp_names = sorted(roster.keys(), key=lambda n: (roster[n].elo or 0, n))
    elif opp_low in ("canary", "canary_6"):
        ci = {k.lower(): k for k in roster}
        opp_names = [ci[name.lower()] for name in CANARY_6_OPPONENTS if name.lower() in ci]
        if not opp_names:
            raise ValueError(f"Canary preset matched 0 bots in roster. Expected subset of {list(CANARY_6_OPPONENTS)}.")
    elif opp_low in ("core", "core_14"):
        opp_names = sorted([n for n, s in roster.items() if s.gauntlet_core], key=lambda n: (roster[n].elo or 0, n))
    elif opp_low == "core_12":
        opp_names = sorted([n for n in roster.keys() if n in CORE_12_HISTORICAL], key=lambda n: (roster[n].elo or 0, n))
    elif opp_low in ("unseen", "unseen_12", "unseen_6"):
        opp_names = sorted([n for n, s in roster.items() if not s.gauntlet_core], key=lambda n: (roster[n].elo or 0, n))
    elif opp_low == "active":
        opp_names = sorted([n for n, s in roster.items() if s.active_comp38], key=lambda n: (roster[n].elo or 0, n))
    else:
        opp_names = [x.strip() for x in opp_arg.split(",") if x.strip()]

    if not opp_names and not want_selfplay:
        raise ValueError("No opponents selected. Specify --opponents <names|canary|core|core_14|core_12|unseen|all|self_6>, --include-selfplay, or --match-file <path>.")

    schedule_order = str(getattr(args, "schedule_order", "lpt") or "lpt").lower()
    race_priority = {"Z": 0, "T": 1, "P": 2, "R": 3}

    if schedule_order == "lpt":
        pair_est, opp_est = load_historical_wall_estimates(arena_dir)
        raw_entries: list[tuple[BotSpec, BotSpec, int, str, float, str, int]] = []

        if opp_names:
            bot_specs = [
                resolve_bot_spec(
                    bname, roster, args.mothman_mode, arena_dir, repo_dir, mothman_cache,
                    stage_mothman=stage_mothman,
                    cheese_profile=p1_cheese_profile,
                )
                for bname in bot_names
            ]
            opp_specs = [
                resolve_bot_spec(
                    oname, roster, args.mothman_mode, arena_dir, repo_dir, mothman_cache,
                    stage_mothman=stage_mothman,
                    cheese_profile=p2_cheese_profile,
                )
                for oname in opp_names
            ]
            for rep in range(args.matches_per_pair):
                for b2 in opp_specs:
                    for b1 in bot_specs:
                        est = estimate_match_wall_sec(b1.name, b2.name, pair_est, opp_est)
                        mp, rseed = deterministic_map_and_seed(bench_seed, b1.name, b2.name, rep, maps)
                        raw_entries.append((b1, b2, rep, _infer_cohort(b2), est, mp, rseed))

        if want_selfplay:
            sp_n = int(getattr(args, "selfplay_matches", 6) or 6)
            sp_lim = getattr(args, "selfplay_limit", None)
            if sp_lim is not None:
                sp_n = min(sp_n, max(0, int(sp_lim)))
            use_base = bool(getattr(args, "selfplay_baseline", False))
            p2_mode = "zip" if use_base else args.mothman_mode
            p2_suffix = "-Base" if use_base else "-SP"
            for sp_i, (p1_var, p2_var) in enumerate(build_selfplay_pairs(sp_n)):
                b1 = resolve_bot_spec(
                    p1_var, roster, args.mothman_mode, arena_dir, repo_dir, mothman_cache,
                    stage_mothman=stage_mothman,
                    cheese_profile=p1_cheese_profile,
                )
                b2 = resolve_bot_spec(
                    p2_var,
                    roster,
                    p2_mode,
                    arena_dir,
                    repo_dir,
                    mothman_cache,
                    alias_name=f"{p2_var}{p2_suffix}",
                    stage_mothman=stage_mothman,
                    cheese_profile=p2_cheese_profile,
                )
                est = estimate_match_wall_sec(b1.name, b2.name, pair_est, opp_est)
                mp, rseed = deterministic_map_and_seed(bench_seed, b1.name, b2.name, sp_i, maps)
                raw_entries.append((b1, b2, sp_i, "selfplay", est, mp, rseed))

        # Longest-Processing-Time-First: schedule slowest expected matches in Wave 1
        # so 640s stragglers never sit at the tail of parallel runs.
        # Map and random_seed were already assigned deterministically BEFORE sorting!
        raw_entries.sort(
            key=lambda item: (
                -item[4],
                race_priority.get(item[0].race, 9),
                item[1].name.lower(),
                item[0].name,
                item[2],
            )
        )
        for idx, (b1, b2, _rep, coh, est, mp, rseed) in enumerate(raw_entries, start=1):
            slug = f"{idx:03d}_{sanitize_slug(b1.name)}_vs_{sanitize_slug(b2.name)}_{sanitize_slug(mp)}"
            tasks.append(MatchTask(idx, b1, b2, mp, slug, cohort=coh, est_wall_sec=round(est, 1), random_seed=rseed))
        return tasks

    if opp_names:
        bot_specs = [
            resolve_bot_spec(
                bname, roster, args.mothman_mode, arena_dir, repo_dir, mothman_cache,
                stage_mothman=stage_mothman,
                cheese_profile=p1_cheese_profile,
            )
            for bname in bot_names
        ]
        opp_specs = [
            resolve_bot_spec(
                oname, roster, args.mothman_mode, arena_dir, repo_dir, mothman_cache,
                stage_mothman=stage_mothman,
                cheese_profile=p2_cheese_profile,
            )
            for oname in opp_names
        ]

        # Interleaved ordering spreads each Mothman race (with typically longer Zerg macro games first)
        # across waves so slow 20-30m matches start early instead of creating a late straggler tail.
        if schedule_order == "interleaved":
            ordered_bots = sorted(bot_specs, key=lambda b: (race_priority.get(b.race, 9), b.name))
            pairs = [
                (b1, b2, rep)
                for rep in range(args.matches_per_pair)
                for b2 in opp_specs
                for b1 in ordered_bots
            ]
        else:
            pairs = [
                (b1, b2, rep)
                for b1 in bot_specs
                for b2 in opp_specs
                for rep in range(args.matches_per_pair)
            ]

        for b1, b2, rep in pairs:
            idx = len(tasks) + 1
            mp, rseed = deterministic_map_and_seed(bench_seed, b1.name, b2.name, rep, maps)
            slug = f"{idx:03d}_{sanitize_slug(b1.name)}_vs_{sanitize_slug(b2.name)}_{sanitize_slug(mp)}"
            tasks.append(MatchTask(idx, b1, b2, mp, slug, cohort=_infer_cohort(b2), random_seed=rseed))

    if want_selfplay:
        sp_n = int(getattr(args, "selfplay_matches", 6) or 6)
        sp_lim = getattr(args, "selfplay_limit", None)
        if sp_lim is not None:
            sp_n = min(sp_n, max(0, int(sp_lim)))
        use_base = bool(getattr(args, "selfplay_baseline", False))
        p2_mode = "zip" if use_base else args.mothman_mode
        p2_suffix = "-Base" if use_base else "-SP"
        for sp_i, (p1_var, p2_var) in enumerate(build_selfplay_pairs(sp_n)):
            idx = len(tasks) + 1
            b1 = resolve_bot_spec(
                p1_var, roster, args.mothman_mode, arena_dir, repo_dir, mothman_cache,
                stage_mothman=stage_mothman,
                cheese_profile=p1_cheese_profile,
            )
            b2 = resolve_bot_spec(
                p2_var,
                roster,
                p2_mode,
                arena_dir,
                repo_dir,
                mothman_cache,
                alias_name=f"{p2_var}{p2_suffix}",
                stage_mothman=stage_mothman,
                cheese_profile=p2_cheese_profile,
            )
            mp, rseed = deterministic_map_and_seed(bench_seed, b1.name, b2.name, sp_i, maps)
            slug = f"{idx:03d}_{sanitize_slug(b1.name)}_vs_{sanitize_slug(b2.name)}_{sanitize_slug(mp)}"
            tasks.append(MatchTask(idx, b1, b2, mp, slug, cohort="selfplay", random_seed=rseed))

    return tasks


def record_archive_inputs(repo: Path, tasks: list[MatchTask]) -> dict[str, str]:
    """Pin each exact local ZIP. No inferred aliases or base-package fallbacks."""
    names = set()
    for task in tasks:
        for bot in (task.bot1, task.bot2):
            if (not bot.is_mothman or bot.bot_mode != "zip"
                    or bot.name != bot.source_bot_name or mothman_variant(bot.name, "zip") is None):
                raise ValueError("Recording requires named Mothman ZIPs")
            names.add(bot.name)
    hashes = {}
    for name in sorted(names):
        with (repo / "ladder" / (name + ".zip")).open("rb") as f:
            hashes[name] = hashlib.file_digest(f, "sha256").hexdigest()
    return hashes


def execute_arena_matches(
    tasks: list[MatchTask],
    concurrency: int,
    match_runner: Any,
    stagger_sec: float = 0.0,
    stopper: MatchedPairEarlyStopper | None = None,
    stop_event: threading.Event | None = None,
    on_progress: Any = None,
) -> tuple[list[dict[str, Any]], dict[str, Any] | None]:
    """Run match tasks in ThreadPoolExecutor with optional SPRT early-stop gating."""
    eff_concurrency = max(1, min(int(concurrency), max(1, len(tasks))))
    eff_stop = stop_event if stop_event is not None else threading.Event()
    results: list[dict[str, Any]] = []
    skipped_count = 0

    with concurrent.futures.ThreadPoolExecutor(max_workers=eff_concurrency) as pool:
        futs = [
            pool.submit(
                match_runner,
                task,
                len(tasks),
                (idx * stagger_sec) if idx < eff_concurrency else 0.0,
                eff_stop,
            )
            for idx, task in enumerate(tasks)
        ]
        for fut in concurrent.futures.as_completed(futs):
            rec = fut.result()
            if rec.get("skipped_early_stop"):
                skipped_count += 1
                continue
            results.append(rec)
            if on_progress is not None:
                on_progress(results)
            if stopper is not None:
                was_triggered = stopper.triggered
                st = stopper.update(rec)
                if st["triggered"] and not was_triggered:
                    eff_stop.set()
                    log("\n" + "=" * 96 + "\n" + format_sprt_banner(st) + "\n" + "=" * 96)

    results.sort(key=lambda r: r["index"])
    sprt_summary = stopper.status(skipped_matches=skipped_count) if stopper is not None else None
    return results, sprt_summary


def main() -> int:
    parser = argparse.ArgumentParser(description="Parallel Local Real-SC2 Match Runner (AI Arena Combined Container)")
    parser.add_argument("--record-archives", action="store_true",
                        help="Pin every named Mothman ZIP and checkpoint each completed game in partial.json")
    parser.add_argument("--bots", default="Mothman-Z,Mothman-T,Mothman-P",
                        help="Comma-separated Mothman variants (or 'all' for P,T,Z,X)")
    parser.add_argument("--opponents", default="core",
                        help="Comma-separated opponent names from roster, 'canary' (6 swing opponents: oberon, zig-reapers, AxeFighter, puck, Creepy_strategies, QueenBot), 'core'/'core_14' (dynamic gauntlet_core), 'core_12' (historical 12-bot core), 'unseen'/'unseen_12' (non-core holdouts), 'active' (Comp#38), 'all', 'self_6' (6 full-game self-play matchups), or 'none'")
    parser.add_argument("--include-selfplay", action="store_true",
                        help="Append full-game Mothman-vs-Mothman Self-Play matches (default 6: ZvZ, TvT, PvP, PvT, PvZ, TvZ) tagged cohort='selfplay'")
    parser.add_argument("--selfplay-matches", type=int, default=6,
                        help="Number of full-game Self-Play matches to run with --include-selfplay or --opponents self_6 (default: 6)")
    parser.add_argument("--selfplay-limit", type=int, default=None,
                        help="Optional cap on Self-Play matches appended (e.g. 1 for quick smoke verification)")
    parser.add_argument("--selfplay-baseline", action="store_true",
                        help="Pit live P1 Mothman (--mothman-mode) against committed ladder/Mothman-{P,T,Z}.zip as P2 (Mothman-*-Base)")
    parser.add_argument("--cheese-profile", default=None,
                        help="Explicit Version C cheese profile ID (or 'auto') for P1 (enables cheese_mode on P1)")
    parser.add_argument("--p2-cheese-profile", default=None,
                        help="Explicit Version C cheese profile ID (or 'auto') for P2 (enables cheese_mode on P2)")
    parser.add_argument("--cheese-defense-drill", action="store_true",
                        help="Preset: 18 deterministic matches (9 matchups x 2 pro cheeses) pitting P1 Main Macro Mothman-{P,T,Z} vs P2 Version C Mothman-{PC,TC,ZC} on season maps (default max-game-time=16128 / 12m)")
    parser.add_argument("--cheese-radar", action="store_true",
                        help="Preset: 78 deterministic matches (Mothman-{PC,TC,ZC} vs all 26 local AI Arena bots) with per-opponent Cheese Vulnerability table (default max-game-time=16128 / 12m)")
    parser.add_argument("--maps", default="season",
                        help="Comma-separated map names, 'season' (maps_manifest.json), or 'all'")
    parser.add_argument("--matches-per-pair", type=int, default=1,
                        help="Matches to play per (bot, opponent) pair (rotates maps)")
    parser.add_argument("--match-file", default=None,
                        help="Optional JSON file with explicit match schedule [{bot, opponent, map}, ...]")
    parser.add_argument("--paired-reference", help="Baseline summary for pre-play spawn and Random race matching")
    parser.add_argument("--mothman-mode", choices=["zip", "elf", "source"], default="zip",
                        help="How to run Mothman: 'zip' (ladder/*.zip), 'elf' (standalone ELF), or 'source' (live repo .rkt)")
    parser.add_argument("-j", "--concurrency", type=int, default=14,
                        help="Number of concurrent real SC2 matches (default: 14; empirically tuned for 16C/32T 125GiB host)")
    parser.add_argument("--schedule-order", choices=["lpt", "interleaved", "sequential"], default="lpt",
                        help="Match queue order: 'lpt' schedules longest expected matches first from historical wall_sec (default: lpt); 'interleaved' spreads Z/T/P; 'sequential' runs in bot-major order")
    parser.add_argument("--bench-seed", default=DEFAULT_BENCH_SEED,
                        help=f"Deterministic seed string for LPT-invariant map + SC2 random_seed assignment (default: '{DEFAULT_BENCH_SEED}'; pass 'random' or '0' to disable deterministic SC2 RNG seeding)")
    parser.add_argument("--timeout-sec", type=int, default=480,
                        help="Per-match wall-clock timeout in seconds (default: 480)")
    # Temporary local-loop 25m cap (33600 = 25 * 60 * 22.4 loops) paired with end-of-game
    # state scoring for faster iteration; cheese presets default to 16128 (12m).
    parser.add_argument("--max-game-time", type=int, default=33600,
                        help="SC2 MAX_GAME_TIME in loops (default: 33600=25m, or 16128=12m for --cheese-defense-drill / --cheese-radar; 40320=30m, 60480=45m AI Arena std)")
    parser.add_argument("--max-frame-time", type=int, default=1000,
                        help="AI Arena MAX_FRAME_TIME in ms (default: 1000)")
    parser.add_argument("--strikes", type=int, default=10,
                        help="AI Arena frame timeout strike limit (default: 10)")
    parser.add_argument("--realtime", action="store_true",
                        help="Run SC2 in real-time mode (default: false for max speed)")
    parser.add_argument("--arena-dir", type=Path, default=DEFAULT_ARENA_DIR,
                        help=f"External SC2 arena data directory (default: {DEFAULT_ARENA_DIR})")
    parser.add_argument("--repo-dir", type=Path, default=REPO_ROOT,
                        help=f"Mothman repo root (default: {REPO_ROOT})")
    parser.add_argument("--roster", type=Path, default=None,
                        help="Optional path to roster.json (default: <arena-dir>/bots/roster.json)")
    parser.add_argument("--run-id", default=None,
                        help="Explicit run directory name under <arena-dir>/runs/")
    parser.add_argument("--tag", default=None,
                        help="Optional tag appended to auto-generated run_id")
    parser.add_argument("--image", default=DEFAULT_IMAGE,
                        help=f"Container image (default: {DEFAULT_IMAGE})")
    parser.add_argument("--container-runtime", default=None,
                        help="Force 'podman' or 'docker' (default: auto-detect)")
    parser.add_argument("--network", default="none",
                        help="Container network mode (default: 'none' for zero-overhead loopback isolation; pass '' for runtime default)")
    parser.add_argument("--stagger-sec", type=float, default=0.25,
                        help="Delay in seconds between initial concurrent container spawns to prevent podman startup spikes (default: 0.25)")
    parser.add_argument("--no-bench-lock", action="store_true",
                        help="Do not acquire <arena-dir>/continuous_eval/active_bench.lock during match execution")
    parser.add_argument("--early-stop-sprt", action="store_true",
                        help="Enable matched-pair sequential / SPRT early-stop gate (default: off)")
    parser.add_argument("--baseline-results", type=Path, default=None,
                        help="Baseline run directory, summary.json/results.json, or score.json for paired SPRT deltas")
    parser.add_argument("--sprt-min-matches", type=int, default=10,
                        help="Minimum completed matches before SPRT early-stop can trigger (default: 10)")
    parser.add_argument("--sprt-max-net-loss", type=float, default=3.0,
                        help="Abort HOLD-ZIP when paired net win delta <= -N (or standalone losses-wins >= 2*N without baseline; default: 3)")
    parser.add_argument("--sprt-gs-ucb", type=float, default=-1.5,
                        help="Abort HOLD-ZIP when mean(delta_gs) + 1.96 * std_err(delta_gs) < threshold (default: -1.5)")
    parser.add_argument("--keep-workdirs", action="store_true",
                        help="Keep per-match cloned /bots workdirs after match finishes")
    parser.add_argument("--list", action="store_true",
                        help="List discovered opponents, maps, and planned matches for current flags and exit")
    parser.add_argument("--dry-run", action="store_true",
                        help="Print match plan and exit without running matches")
    args = parser.parse_args()
    if args.cheese_defense_drill and args.cheese_radar:
        parser.error("--cheese-defense-drill and --cheese-radar are mutually exclusive")
    explicit_max_game_time = any(a == "--max-game-time" or a.startswith("--max-game-time=") for a in sys.argv[1:])
    if (args.cheese_defense_drill or args.cheese_radar) and not explicit_max_game_time:
        args.max_game_time = CHEESE_DEFAULT_MAX_GAME_TIME

    arena_dir = args.arena_dir.resolve()
    repo_dir = args.repo_dir.resolve()
    bots_dir = arena_dir / "bots"
    maps_dir = arena_dir / "maps"

    roster = load_roster(bots_dir, args.roster)
    maps = discover_maps(maps_dir, args.maps)

    if args.list:
        core_n = sum(1 for s in roster.values() if s.gauntlet_core)
        unseen_n = len(roster) - core_n
        canary_set = {n.lower() for n in CANARY_6_OPPONENTS}
        print(f"Arena dir: {arena_dir}")
        print(f"Maps ({len(maps)}): {', '.join(maps)}")
        print(f"Opponents ({len(roster)} total: {core_n} CORE, {unseen_n} UNSEEN):")
        for name, spec in sorted(roster.items(), key=lambda kv: (kv[1].elo or 0, kv[0])):
            core_tag = " [CORE]" if spec.gauntlet_core else " [UNSEEN]"
            canary_tag = " [CANARY]" if name.lower() in canary_set else ""
            print(f"  - {name:<22} race={spec.race} type={spec.bot_type:<10} elo={str(spec.elo):<5} id={str(spec.aiarena_id):<5}{core_tag}{canary_tag} {spec.archetype}")
        tasks = build_match_tasks(args, roster, maps, arena_dir, repo_dir, stage_mothman=False)
        bench_seed_norm = normalize_bench_seed(args.bench_seed)
        print(f"Planned matches ({len(tasks)}): schedule_order={args.schedule_order} | bench_seed={bench_seed_norm} | bots={args.bots} | opponents={args.opponents}")
        for t in tasks:
            est_s = f" | est={t.est_wall_sec:.0f}s" if t.est_wall_sec is not None else ""
            p1_ch = f",cheese={t.bot1.cheese_profile}" if t.bot1.cheese_mode else ""
            p2_ch = f",cheese={t.bot2.cheese_profile}" if t.bot2.cheese_mode else ""
            print(f"  [{t.index:03d}] [{t.cohort:<12}] {t.bot1.name}({t.bot1.race},{t.bot1.bot_mode or t.bot1.bot_type}{p1_ch}) vs "
                  f"{t.bot2.name}({t.bot2.race},{t.bot2.bot_mode or t.bot2.bot_type}{p2_ch}) on {t.map_name} | seed={t.random_seed}{est_s}")
        return 0

    if args.dry_run:
        try:
            runtime = detect_container_runtime(args.container_runtime)
        except RuntimeError:
            runtime = "unavailable"
        tasks = build_match_tasks(args, roster, maps, arena_dir, repo_dir, stage_mothman=False)
        bench_seed_norm = normalize_bench_seed(args.bench_seed)
        print(f"Dry run: {len(tasks)} matches | mode={args.mothman_mode} | schedule_order={args.schedule_order} | bench_seed={bench_seed_norm} | j={args.concurrency} | max_game_time={args.max_game_time} | runtime={runtime}")
        for t in tasks:
            est_s = f" | est={t.est_wall_sec:.0f}s" if t.est_wall_sec is not None else ""
            p1_ch = f",cheese={t.bot1.cheese_profile}" if t.bot1.cheese_mode else ""
            p2_ch = f",cheese={t.bot2.cheese_profile}" if t.bot2.cheese_mode else ""
            print(f"  [{t.index:03d}] [{t.cohort:<12}] {t.bot1.name}({t.bot1.race},{t.bot1.bot_mode or t.bot1.bot_type}{p1_ch}) vs "
                  f"{t.bot2.name}({t.bot2.race},{t.bot2.bot_mode or t.bot2.bot_type}{p2_ch}) on {t.map_name} | seed={t.random_seed}{est_s}")
        return 0

    runtime = detect_container_runtime(args.container_runtime)
    tasks = build_match_tasks(args, roster, maps, arena_dir, repo_dir)

    now_utc = dt.datetime.now(dt.timezone.utc)
    ts_str = now_utc.strftime("%Y%m%d_%H%M%S")
    run_id = args.run_id or (f"{ts_str}_{sanitize_slug(args.tag)}" if args.tag else ts_str)
    run_id_short = re.sub(r"[^a-zA-Z0-9]", "", run_id)[-12:].lower() or "run"

    run_dir = arena_dir / "runs" / run_id
    (run_dir / "replays").mkdir(parents=True, exist_ok=True)
    (run_dir / "logs").mkdir(parents=True, exist_ok=True)
    (run_dir / "workdirs").mkdir(parents=True, exist_ok=True)

    def handle_signal(signum: int, _frame: Any) -> None:
        SHUTDOWN_EVENT.set()
        log(f"\n[SIGNAL {signum}] Stopping active SC2 containers...")
        with ACTIVE_LOCK:
            to_kill = list(ACTIVE_CONTAINERS)
        for cname in to_kill:
            force_rm_container(runtime, cname)

    signal.signal(signal.SIGINT, handle_signal)
    signal.signal(signal.SIGTERM, handle_signal)

    archive_inputs = record_archive_inputs(repo_dir, tasks) if args.record_archives else {}

    def checkpoint(rows: list[dict[str, Any]]) -> None:
        data = {"archive_sha256": archive_inputs, "matches": rows,
                "mothman_mode": args.mothman_mode, "max_game_time": args.max_game_time}
        tmp = run_dir / "partial.json.tmp"
        tmp.write_text(json.dumps(data) + "\n", encoding="utf-8")
        tmp.replace(run_dir / "partial.json")

    commit = get_repo_commit(repo_dir)
    bench_seed_norm = normalize_bench_seed(args.bench_seed)
    concurrency = max(1, min(args.concurrency, len(tasks)))
    log(
        f"[SC2-ARENA] Starting {len(tasks)} real SC2 matches (concurrency={concurrency}, "
        f"mode={args.mothman_mode}, schedule_order={args.schedule_order}, bench_seed={bench_seed_norm}, "
        f"commit={commit}, max_game_time={args.max_game_time}, timeout={args.timeout_sec}s)\n"
        f"[SC2-ARENA] Run directory: {run_dir}"
    )

    t_start = time.monotonic()
    results: list[dict[str, Any]] = []
    sprt_summary: dict[str, Any] | None = None
    stopper: MatchedPairEarlyStopper | None = None
    if args.early_stop_sprt:
        stopper = MatchedPairEarlyStopper(
            baseline=args.baseline_results,
            min_matches=args.sprt_min_matches,
            max_net_loss=args.sprt_max_net_loss,
            gs_ucb_threshold=args.sprt_gs_ucb,
        )
    need_live_gs_score = bool(
        stopper is not None
        and stopper.has_baseline
    )

    dash_stop = threading.Event()
    dash_script = repo_dir / "tools" / "update-dashboard-state.py"

    def _dash_pulse() -> None:
        while not dash_stop.wait(timeout=5.0):
            if dash_script.is_file():
                try:
                    subprocess.run(
                        [sys.executable, str(dash_script), "--auto"],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        timeout=8,
                    )
                except Exception:
                    pass

    reference = {}
    if args.paired_reference and not args.realtime:
        reference = reference_starts(json.loads(Path(args.paired_reference).read_text())["matches"])

    def _runner(
        task: MatchTask,
        total_n: int,
        launch_delay: float,
        stop_ev: threading.Event,
    ) -> dict[str, Any]:
        def launch(start, attempt):
            return run_single_match(
                task,
                total_n,
                run_dir,
                arena_dir,
                repo_dir,
                args.mothman_mode,
                args.image,
                runtime,
                args.timeout_sec,
                args.max_game_time,
                args.max_frame_time,
                args.strikes,
                args.realtime,
                args.keep_workdirs,
                run_id_short,
                args.network,
                launch_delay if not attempt else 0.0,
                stop_event=stop_ev,
                score_single_replay=need_live_gs_score,
                paired_start=start,
                lobby_attempt=attempt,
            )
        return play_paired_start(task, reference, launch)

    bench_lock_path = default_active_bench_lock_path(arena_dir)
    bench_lock_acquired = False
    if not args.no_bench_lock:
        acquire_active_bench_lock(bench_lock_path, tag=args.tag or run_id)
        bench_lock_acquired = True

    dash_thread = threading.Thread(target=_dash_pulse, daemon=True)
    dash_thread.start()
    try:
        results, sprt_summary = execute_arena_matches(
            tasks=tasks,
            concurrency=concurrency,
            match_runner=_runner,
            stagger_sec=args.stagger_sec,
            stopper=stopper,
            on_progress=checkpoint if args.record_archives else None,
        )
    finally:
        if bench_lock_acquired:
            release_active_bench_lock(bench_lock_path, expected_pid=os.getpid())
        dash_stop.set()
        dash_thread.join(timeout=2.0)

    wall_elapsed = round(time.monotonic() - t_start, 2)

    if not args.keep_workdirs:
        try:
            wd_root = run_dir / "workdirs"
            if wd_root.is_dir() and not any(wd_root.iterdir()):
                wd_root.rmdir()
        except Exception:
            pass

    by_bot: dict[str, Any] = {}
    for b in sorted({r["bot1"] for r in results}):
        by_bot[b] = aggregate_records([r for r in results if r["bot1"] == b])

    by_opponent: dict[str, Any] = {}
    for o in sorted({r["bot2"] for r in results}):
        by_opponent[o] = aggregate_records([r for r in results if r["bot2"] == o])

    by_matchup: dict[str, Any] = {}
    for mu in sorted({f"{r['bot1_race']}v{r['bot2_race']}" for r in results}):
        by_matchup[mu] = aggregate_records([r for r in results if f"{r['bot1_race']}v{r['bot2_race']}" == mu])

    by_cohort: dict[str, Any] = {}
    for c in sorted({str(r.get("cohort") or "unknown") for r in results}):
        by_cohort[c] = aggregate_records([r for r in results if str(r.get("cohort") or "unknown") == c])

    ext_results = [r for r in results if r.get("cohort") != "selfplay"]
    all_p1_cheese = bool(results) and all(bool(r.get("bot1_cheese_mode")) for r in results)
    cheese_vuln = (
        aggregate_cheese_vulnerability(results)
        if (args.cheese_radar or all_p1_cheese)
        else None
    )
    preset_name = (
        "cheese_defense_drill" if args.cheese_defense_drill
        else ("cheese_radar" if args.cheese_radar else None)
    )
    summary = {
        "run_id": run_id,
        "run_dir": str(run_dir),
        "timestamp_utc": now_utc.isoformat(),
        "repo_commit": commit,
        "mothman_mode": args.mothman_mode,
        "preset": preset_name,
        "schedule_order": args.schedule_order,
        "bench_seed": bench_seed_norm,
        "image": args.image,
        "concurrency": concurrency,
        "max_game_time": args.max_game_time,
        "max_frame_time": args.max_frame_time,
        "timeout_sec": args.timeout_sec,
        "wall_elapsed_sec": wall_elapsed,
        "totals": aggregate_records(results),
        "totals_external": aggregate_records(ext_results) if ext_results else None,
        "apm_cap_drops": aggregate_apm_cap_drops(results),
        "spawn_balance": aggregate_spawn_balance(results),
        "by_cohort": by_cohort,
        "by_bot": by_bot,
        "by_opponent": by_opponent,
        "by_matchup": by_matchup,
        "cheese_vulnerability": cheese_vuln,
        "sprt_early_stop": sprt_summary,
        "matches": results,
    }

    summary_json_path = run_dir / "summary.json"
    if args.record_archives:
        if record_archive_inputs(repo_dir, tasks) != archive_inputs:
            raise ValueError("ZIPs changed during the round")
        summary["archive_sha256"] = archive_inputs
    results_json_path = run_dir / "results.json"
    summary_txt_path = run_dir / "summary.txt"
    summary_payload = json.dumps(summary, indent=2) + "\n"
    summary_json_path.write_text(summary_payload, encoding="utf-8")
    results_json_path.write_text(summary_payload, encoding="utf-8")
    summary_txt = format_summary_text(summary)
    summary_txt_path.write_text(summary_txt, encoding="utf-8")

    print("\n" + summary_txt, end="", flush=True)
    print(f"Summary JSON : {summary_json_path}")
    print(f"Replays dir  : {run_dir / 'replays'}")
    print(f"Logs dir     : {run_dir / 'logs'}")
    if isinstance(sprt_summary, dict) and sprt_summary.get("triggered"):
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
