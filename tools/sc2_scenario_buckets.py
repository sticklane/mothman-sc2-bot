#!/usr/bin/env python3
"""
tools/sc2_scenario_buckets.py

Strategy-bucketed LotV Pro & Mothman replay stratification, scenario-conditional
trajectory curves (1:00..14:00 at 30s intervals), and pure-stdlib Blizzard MPQ +
S2Protocol VersionedDecoder fallback.

Provides:
  1. Pure-stdlib MPQ + S2Protocol VersionedDecoder (`StdlibMPQArchive`,
     `StdlibS2Protocol`) so `extract-pro-comparison-curves.py` and
     `pro-deep-comparison.py` run cleanly with or without external `mpyq` /
     `s2protocol` wheels and across all SC2 patch builds (38215..92440+).
  2. General observable early/midgame strategic scenario classifier across all
     9 matchups (`PvP`, `PvT`, `PvZ`, `TvP`, `TvT`, `TvZ`, `ZvP`, `ZvT`, `ZvZ`)
     into 5 canonical strategic scenario buckets:
       - `macro-3base`
       - `tech-harass-expand`
       - `two-base-timing`
       - `one-base-pressure-or-cheese`
       - `defensive-anti-allin`
     using zero opponent-name or map-name heuristics.
  3. Scenario-stratified Pro (`p25`, `p50`, `p75` + Empirical Bayes regularized
     curves for sparse cells) vs. Mothman vs. Opponent trajectory curves across:
       - `workers`
       - `bases`
       - `army_supply`
       - `army_value`
       - `tech_upgrades`
       - `gas_or_tech_progress`
       - `trade_or_unspent`
       - `trade_ratio`
"""

from __future__ import annotations

import argparse
import bz2
import concurrent.futures
import datetime as dt
import hashlib
import json
import math
import os
import sqlite3
import statistics
import struct
import zlib
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_PRO_DIR = REPO_ROOT / "replays" / "pro_corpus"
DEFAULT_ARENA_DB = Path("/home/sjaconette/sc2-local-arena/arena_replays.sqlite")
DEFAULT_OUT_SCENARIO_JSON = Path("/tmp/pro_strategy_bucket_curves.json")

GAME_LOOPS_PER_SEC = 22.4
LOTV_MIN_BASE_BUILD = 38215

RACES: tuple[str, ...] = ("Protoss", "Terran", "Zerg")
RACE_LETTER: dict[str, str] = {"Protoss": "P", "Terran": "T", "Zerg": "Z"}
MATCHUPS: tuple[str, ...] = ("PvT", "PvZ", "PvP", "TvZ", "TvP", "TvT", "ZvT", "ZvP", "ZvZ")

SCENARIO_IDS: tuple[str, ...] = (
    "macro-3base",
    "tech-harass-expand",
    "two-base-timing",
    "one-base-pressure-or-cheese",
    "defensive-anti-allin",
)

SCENARIO_DEFAULT_LABELS: dict[str, str] = {
    "macro-3base": "Macro 3-Base Scaling",
    "tech-harass-expand": "Tech / Harass Into Expand",
    "two-base-timing": "Two-Base Timing Attack",
    "one-base-pressure-or-cheese": "One-Base Pressure or Cheese",
    "defensive-anti-allin": "Defensive Anti-All-In Hold",
}

# Matchup-specific human-readable labels and descriptions grounded in LotV meta
MATCHUP_SCENARIO_META: dict[str, dict[str, tuple[str, str]]] = {
    "PvT": {
        "macro-3base": (
            "PvT Fast-3rd Blink / Robo Macro",
            "1-Gate Fast Expand into Robo or Blink safety with a timely 3rd Nexus (<=390s) and continuous Probe scaling.",
        ),
        "tech-harass-expand": (
            "PvT Stargate / DT / Fast-Twilight Harass Expand",
            "1-Gate Expand with early Stargate Oracle/Phoenix, Dark Shrine, or fast Twilight harass before establishing the 3rd Nexus.",
        ),
        "two-base-timing": (
            "PvT 2-Base Charge / Colossus / Gate Timing",
            "2-Nexus saturation holding off or delaying the 3rd base (>390s) to power a 4+ Gate Charge, Blink, or Colossus/Immortal push.",
        ),
        "one-base-pressure-or-cheese": (
            "PvT Proxy Gate / Robo / 1-Base All-In",
            "Forward proxy production or 1-Nexus multi-Gate/tech commitment skipping standard natural timing.",
        ),
        "defensive-anti-allin": (
            "PvT Anti-Proxy / 1-Base Terran Hold",
            "Standard Protoss opener forced into Shield Batteries, extra units, and delayed 3rd Nexus by early Terran proxy or 1-base pressure.",
        ),
    },
    "PvZ": {
        "macro-3base": (
            "PvZ Fast-3rd Ground / Robo Macro",
            "1-Gate Fast Expand into rapid 3rd Nexus (<=390s) without heavy Stargate/DT detour, scaling into Immortal-Archon-Storm.",
        ),
        "tech-harass-expand": (
            "PvZ Stargate Oracle / DT / Glaive Into 3rd",
            "1-Gate Expand into early Stargate (Oracle/Phoenix map control), Dark Shrine, or Twilight pressure securing a 3rd Nexus.",
        ),
        "two-base-timing": (
            "PvZ 2-Base Immortal / Glaive / Blink Timing",
            "2-Nexus saturation concentrating gas and 4-8 Gateways into a sharp pre-Hive 2-base timing attack.",
        ),
        "one-base-pressure-or-cheese": (
            "PvZ Cannon Rush / Proxy Gate / 1-Base Commit",
            "Forward Photon Cannon/Gateway proxy or 1-base all-in skipping standard natural expansion.",
        ),
        "defensive-anti-allin": (
            "PvZ Anti-Early-Pool / Ling-Ravager Hold",
            "Standard wall-expand forced into emergency wall plug, Shield Batteries, and worker/3rd-base delay against Zerg early pool or bust.",
        ),
    },
    "PvP": {
        "macro-3base": (
            "PvP 2-Gate Expand Into Fast 3rd Robo Macro",
            "2-Gateway expand into Robotics Facility safety and timely 3rd Nexus, scaling into Blink-Immortal-Disruptor/Archon.",
        ),
        "tech-harass-expand": (
            "PvP Stargate / Blink / DT Tech-Harass Expand",
            "Early Stargate Oracle/Phoenix, Dark Shrine, or 1-base tech-before-expand pressuring before transitioning to a 3rd Nexus.",
        ),
        "two-base-timing": (
            "PvP 2-Base Robo / Blink / Charge Push",
            "2-Nexus commitment skipping or heavily delaying the 3rd Nexus to hit a decisive 2-base Immortal-Archon-Blink timing.",
        ),
        "one-base-pressure-or-cheese": (
            "PvP Proxy Robo / 4-Gate / Cannon All-In",
            "1-Nexus multi-Gateway, proxy Robo/Stargate, or Cannon rush staying on 1 base past 4:35.",
        ),
        "defensive-anti-allin": (
            "PvP Anti-Proxy / 1-Base Defense Hold",
            "2-Gate expand forced into defensive Batteries, Stalkers/Immortals, and delayed expansion by opponent 1-base or proxy aggression.",
        ),
    },
    "TvZ": {
        "macro-3base": (
            "TvZ Fast-3CC Reaper-Hellion Into Bio/Mech Macro",
            "Reaper Fast Expand into rapid 3rd Command Center (<=255s or before Starport harass), scaling to 66+ SCVs and 5-8 Rax or Mech.",
        ),
        "tech-harass-expand": (
            "TvZ 1-1-1 Hellion-Starport (Banshee/Lib/Viking) Expand",
            "Reaper FE into 1-1-1 Starport harass/creep-denial before landing the 3rd Command Center (255s..380s).",
        ),
        "two-base-timing": (
            "TvZ 2-Base 2-1-1 / Marine-Tank / Hellbat Timing",
            "2-CC saturation holding off a 3rd base (>380s) or rushing 3-Rax/Factory push to punish Zerg's 3rd/4th Hatchery.",
        ),
        "one-base-pressure-or-cheese": (
            "TvZ Proxy Barracks / Bunker / 1-Base Mech Push",
            "Forward proxy Barracks/Factory or 1-base all-in omitting standard natural Command Center.",
        ),
        "defensive-anti-allin": (
            "TvZ Anti-Early-Pool / Roach-Bane Bust Hold",
            "Reaper FE forced onto high ground with Bunkers, Siege Tanks, and SCV repair against early Zerg pool or 2-base bust.",
        ),
    },
    "TvP": {
        "macro-3base": (
            "TvP Fast-3CC Bio-Ghost-Viking Macro",
            "Reaper Expand into early 3rd Command Center (<=300s or without Starport-first delay), scaling into multi-Rax Bio + upgrades.",
        ),
        "tech-harass-expand": (
            "TvP 1-1-1 Mine-Drop / Raven / Banshee Into 3rd CC",
            "Reaper FE into Factory + Starport tech harass or Raven safety before taking a 300s..440s 3rd Command Center.",
        ),
        "two-base-timing": (
            "TvP 2-Base 3-Rax Stim or Tank-Raven Push",
            "2-CC commitment delaying 3rd CC (>440s or 3-Rax <=220s) to hit a sharp Stim/+1 Combat Shield or Siege Tank-Raven timing.",
        ),
        "one-base-pressure-or-cheese": (
            "TvP Proxy Rax / Marauder-Cyclone / 1-Base 1-1-1",
            "Proxy Barracks/Factory/Starport or 1-CC all-in staying on 1 mining base past 4:05.",
        ),
        "defensive-anti-allin": (
            "TvP Anti-Proxy / Blink / Cannon Hold",
            "Terran expand forced into Bunkers, Siege Tanks, Cyclones, and SCV pulls by early Protoss proxy or 1-base pressure.",
        ),
    },
    "TvT": {
        "macro-3base": (
            "TvT Fast-3CC Tank-Viking Macro",
            "Gas-first or Reaper expand into rapid 3rd Command Center (<=300s) with defensive Siege Tank + Viking air control.",
        ),
        "tech-harass-expand": (
            "TvT 1-1-1 Raven-Viking-Banshee Into 3rd CC",
            "Standard 1-1-1 Reaper/Hellion-Cyclone into Starport Raven/Viking/Cloak Banshee control before establishing 3rd CC (300s..440s).",
        ),
        "two-base-timing": (
            "TvT 2-Base Tank-Raven-Viking Push",
            "2-CC saturation investing gas into Siege Tanks, Ravens, and Vikings for a decisive 2-base siege push before 3rd CC.",
        ),
        "one-base-pressure-or-cheese": (
            "TvT Proxy Reaper / 1-Base 1-1-1 Tank-Drop All-In",
            "Proxy 2-Rax Reaper or tight 1-base Factory-Starport push omitting natural expansion.",
        ),
        "defensive-anti-allin": (
            "TvT Anti-Reaper / 1-Base Tank-Bunker Hold",
            "Natural expand forced to lift or defend ramp with Tanks/Vikings/SCVs against opponent 1-base or proxy aggression.",
        ),
    },
    "ZvT": {
        "macro-3base": (
            "ZvT Rule-of-1-Gas 3-Hatch Queen-Ling 66-Drone Surge",
            "16-Hatch -> Pool -> Gas -> fast 3rd Hatchery (<=215s) with Queen/Zergling defense powering straight to 66-80 Drones and 4+ bases.",
        ),
        "tech-harass-expand": (
            "ZvT Fast-Lair / Spire / Roach-Bane Pressure Expand",
            "3-base opener investing early gas into Lair (<=265s), Spire, Roach Warren, or Baneling Nest pressure alongside expansion.",
        ),
        "two-base-timing": (
            "ZvT 2-Base Roach-Ravager / Ling-Bane / Nydus Bust",
            "2-Hatchery saturation cutting Drones (32-44) and delaying 3rd Hatchery (>270s) for an early Roach-Ravager or Baneling attack.",
        ),
        "one-base-pressure-or-cheese": (
            "ZvT 12-Pool / Ravager Rush / Early All-In",
            "Pool-before-Hatch early rush or 1-base Ravager/Baneling all-in disrupting Terran's natural wall.",
        ),
        "defensive-anti-allin": (
            "ZvT Anti-Proxy-Rax / Bunker / Hellbat Hold",
            "Hatch-first Zerg forced to cut Drones for Spines, Queens, Speedlings, or Roaches against early Terran proxy or bunker pressure.",
        ),
    },
    "ZvP": {
        "macro-3base": (
            "ZvP Fast 3-Hatch 66-Drone Ling-Roach-Hydra-Lurker",
            "Hatch-first into rapid 3rd Hatchery (<=215s) with clean Drone saturation into 4-base Roach-Ravager-Ling-Bane or Hydra-Lurker.",
        ),
        "tech-harass-expand": (
            "ZvP Early Roach-Speed / Ling-Drop / Spire Pressure Expand",
            "3-base opener adding early Roach Warren, Baneling Nest, Lair, or Spire pressure before full 3-base Drone saturation.",
        ),
        "two-base-timing": (
            "ZvP 2-Base Roach-Ravager / Queen-Walk / Nydus Timing",
            "2-Hatchery Drone cap holding off 3rd Hatchery (>270s) to hit Protoss's natural/3rd with Roach-Ravager-Ling.",
        ),
        "one-base-pressure-or-cheese": (
            "ZvP 12-Pool / Proxy Hatch / Early Speedling Flood",
            "Early Spawning Pool (<=52s) or proxy Hatchery pressuring Protoss's natural wall before standard macro.",
        ),
        "defensive-anti-allin": (
            "ZvP Anti-Cannon-Rush / Proxy-Gate / Adept Hold",
            "Zerg opener forced into Ravagers, Spines, Queens, and Drone cuts to break Protoss Cannon rush or early Gateway pressure.",
        ),
    },
    "ZvZ": {
        "macro-3base": (
            "ZvZ 3-Hatch Speedling -> Roach-Ravager Macro",
            "Hatch-first into timely 3rd Hatchery (<=280s) transitioning cleanly into upgraded Roach-Ravager-(Lurker) macro.",
        ),
        "tech-harass-expand": (
            "ZvZ Fast-Lair / Mutalisk / Early Bane-Pressure Expand",
            "2-to-3 Hatchery opener investing early gas into fast Lair/Spire Mutalisks or aggressive Baneling/Roach pressure before 3rd saturation.",
        ),
        "two-base-timing": (
            "ZvZ 2-Base +1 Roach / Ling-Bane Timing",
            "2-Hatchery saturation omitting or delaying 3rd Hatchery (>280s) for a concentrated +1 Missile Roach or Ling-Bane flood.",
        ),
        "one-base-pressure-or-cheese": (
            "ZvZ 12/13/14-Pool Ling-Bane / Spine Rush",
            "Early Pool before Hatchery or 1-base Ling-Baneling all-in aiming for immediate economic or game-ending damage.",
        ),
        "defensive-anti-allin": (
            "ZvZ Anti-12-Pool / Ling-Bane Flood Hold",
            "Hatch-first opener forced into defensive Baneling Nest, Spine Crawler, Queen ramp block, and Drone cuts against early ZvZ rush.",
        ),
    },
}

# 30-second checkpoint grid from 1:00 (60s) to 14:00 (840s)
SCENARIO_T_SEC: list[int] = list(range(60, 840 + 1, 30))

SCENARIO_METRICS: tuple[str, ...] = (
    "workers",
    "bases",
    "army_supply",
    "army_value",
    "tech_upgrades",
    "gas_or_tech_progress",
    "trade_or_unspent",
    "trade_ratio",
)

BAD_MAP_TOKENS: tuple[str, ...] = (
    "PCANP",
    "EnemyTower",
    "AI",
    "Mod",
    "Arcade",
    "Unit Tester",
    "Micro",
    "Sandbox",
    "星际",
    "Custom",
    "Practice",
    "Cheat",
    "BattlePoker",
    "Maze",
)

TOWN_HALLS = frozenset({
    "Nexus",
    "CommandCenter",
    "CommandCenterFlying",
    "OrbitalCommand",
    "OrbitalCommandFlying",
    "PlanetaryFortress",
    "Hatchery",
    "Lair",
    "Hive",
})

TERRAN_FLYING_TH = frozenset({"CommandCenterFlying", "OrbitalCommandFlying"})

GAS_STRUCTURES = frozenset({
    "Assimilator",
    "AssimilatorRich",
    "Refinery",
    "RefineryRich",
    "Extractor",
    "ExtractorRich",
})

PROXY_CANDIDATE_BLDGS = frozenset({
    "Barracks",
    "Factory",
    "Starport",
    "Gateway",
    "RoboticsFacility",
    "Stargate",
    "PhotonCannon",
    "ShieldBattery",
    "Bunker",
    "SpineCrawler",
    "Hatchery",
})

IGNORED_UPGRADE_PREFIXES = ("Spray", "Reward", "GameHeart", "Skin")
IGNORED_UPGRADE_SUFFIXES = ("Skin", "Alternate")


# =============================================================================
# 1. Pure-Stdlib Blizzard MPQ Archive + S2Protocol VersionedDecoder Fallback
# =============================================================================

def _build_storm_crypt() -> list[int]:
    crypt = [0] * 1280
    seed = 0x00100001
    for i in range(256):
        idx = i
        for _ in range(5):
            seed = (seed * 125 + 3) % 0x2AAAAB
            t1 = (seed & 0xFFFF) << 16
            seed = (seed * 125 + 3) % 0x2AAAAB
            t2 = seed & 0xFFFF
            crypt[idx] = (t1 | t2) & 0xFFFFFFFF
            idx += 256
    return crypt


_STORM_CRYPT = _build_storm_crypt()


def mpq_hash(s: str, hash_type: int) -> int:
    seed1, seed2 = 0x7FED7FED, 0xEEEEEEEE
    for ch in s.upper().encode("latin-1"):
        val = _STORM_CRYPT[(hash_type << 8) + ch]
        seed1 = (val ^ ((seed1 + seed2) & 0xFFFFFFFF)) & 0xFFFFFFFF
        seed2 = (ch + seed1 + seed2 + (seed2 << 5) + 3) & 0xFFFFFFFF
    return seed1


def mpq_decrypt(data: bytes, key: int) -> bytes:
    n = len(data) & ~3
    out = bytearray(n)
    seed1, seed2 = key & 0xFFFFFFFF, 0xEEEEEEEE
    for i in range(0, n, 4):
        seed2 = (seed2 + _STORM_CRYPT[0x400 + (seed1 & 0xFF)]) & 0xFFFFFFFF
        enc_val = struct.unpack_from("<I", data, i)[0]
        val = (enc_val ^ ((seed1 + seed2) & 0xFFFFFFFF)) & 0xFFFFFFFF
        struct.pack_into("<I", out, i, val)
        not_s1 = (~seed1) & 0xFFFFFFFF
        seed1 = ((((not_s1 << 0x15) + 0x11111111) & 0xFFFFFFFF) | (seed1 >> 11)) & 0xFFFFFFFF
        seed2 = (val + seed2 + (seed2 << 5) + 3) & 0xFFFFFFFF
    return bytes(out)


def _decompress_mpq_sector(raw: bytes, expected_size: int) -> bytes:
    if len(raw) >= expected_size or not raw:
        return raw
    ctype = raw[0]
    payload = raw[1:]
    if ctype == 0x02:
        return zlib.decompress(payload)
    if ctype == 0x10:
        return bz2.decompress(payload)
    raise ValueError(f"Unsupported MPQ compression mask 0x{ctype:x}")


class StdlibMPQArchive:
    """Zero-dependency Blizzard MPQ reader matching `mpyq.MPQArchive` interface."""

    def __init__(self, path_or_file: str | os.PathLike[str]) -> None:
        with open(path_or_file, "rb") as f:
            self._blob = f.read()
        blob = self._blob
        if len(blob) < 64:
            raise ValueError("MPQ archive shorter than 64 bytes")
        if blob[:4] == b"MPQ\x1b":
            mpq_off, ud_sz = struct.unpack_from("<II", blob, 8)
            ud = blob[16 : min(len(blob), 16 + ud_sz)]
        elif blob[:4] == b"MPQ\x1a":
            mpq_off, ud = 0, b""
        else:
            raise ValueError("Invalid MPQ magic header")
        if mpq_off + 32 > len(blob) or blob[mpq_off : mpq_off + 4] != b"MPQ\x1a":
            raise ValueError("Missing MPQ archive header at offset")

        self._mpq_off = mpq_off
        self.header: dict[str, Any] = {"user_data_header": {"content": ud}}

        sec_shift = struct.unpack_from("<H", blob, mpq_off + 14)[0]
        ht_off, bt_off, ht_n, bt_n = struct.unpack_from("<IIII", blob, mpq_off + 16)
        self._sec_sz = 512 << sec_shift
        if mpq_off + ht_off + ht_n * 16 > len(blob) or mpq_off + bt_off + bt_n * 16 > len(blob):
            raise ValueError("MPQ hash/block table out of bounds")

        ht = mpq_decrypt(blob[mpq_off + ht_off : mpq_off + ht_off + ht_n * 16], mpq_hash("(hash table)", 3))
        self._bt = mpq_decrypt(blob[mpq_off + bt_off : mpq_off + bt_off + bt_n * 16], mpq_hash("(block table)", 3))
        self._bt_n = bt_n
        self._hmap: dict[tuple[int, int], int] = {}
        for i in range(ht_n):
            ha, hb, _, blk = struct.unpack_from("<IIII", ht, i * 16)
            if blk < bt_n:
                self._hmap[(ha, hb)] = blk

    def read_file(self, filename: str) -> bytes | None:
        blk = self._hmap.get((mpq_hash(filename, 1), mpq_hash(filename, 2)))
        if blk is None:
            return None
        f_off, arch_sz, full_sz, flags = struct.unpack_from("<IIII", self._bt, blk * 16)
        if not (flags & 0x80000000):
            return None
        raw = self._blob[self._mpq_off + f_off : self._mpq_off + f_off + arch_sz]
        compressed = bool(flags & 0x00000200)
        single_unit = bool(flags & 0x01000000)
        if full_sz == 0:
            return b""
        if single_unit:
            return _decompress_mpq_sector(raw, full_sz) if compressed else raw[:full_sz]
        if compressed:
            n_sec = (full_sz + self._sec_sz - 1) // self._sec_sz
            offs = struct.unpack_from(f"<{n_sec + 1}I", raw, 0)
            parts: list[bytes] = []
            rem = full_sz
            for s in range(n_sec):
                want = min(self._sec_sz, rem)
                parts.append(_decompress_mpq_sector(raw[offs[s] : offs[s + 1]], want))
                rem -= want
            return b"".join(parts)
        return raw[:full_sz]


def _read_vint(buf: bytes, pos: int) -> tuple[int, int]:
    b0 = buf[pos]
    neg = b0 & 1
    res = (b0 >> 1) & 0x3F
    pos += 1
    bits = 6
    b = b0
    while b & 0x80:
        b = buf[pos]
        pos += 1
        res |= (b & 0x7F) << bits
        bits += 7
    return (-res if neg else res), pos


def decode_versioned(buf: bytes, pos: int = 0) -> tuple[Any, int]:
    t = buf[pos]
    pos += 1
    if t == 0:  # array
        n, pos = _read_vint(buf, pos)
        arr: list[Any] = []
        for _ in range(n):
            v, pos = decode_versioned(buf, pos)
            arr.append(v)
        return arr, pos
    if t == 1:  # bitarray
        nb, pos = _read_vint(buf, pos)
        nbytes = (nb + 7) >> 3
        return buf[pos : pos + nbytes], pos + nbytes
    if t == 2:  # blob
        n, pos = _read_vint(buf, pos)
        return buf[pos : pos + n], pos + n
    if t == 3:  # choice
        fl, pos = _read_vint(buf, pos)
        v, pos = decode_versioned(buf, pos)
        return ("choice", fl, v), pos
    if t == 4:  # optional
        has = buf[pos]
        pos += 1
        return (None, pos) if has == 0 else decode_versioned(buf, pos)
    if t == 5:  # struct
        nf, pos = _read_vint(buf, pos)
        d: dict[int, Any] = {}
        for _ in range(nf):
            ft, pos = _read_vint(buf, pos)
            v, pos = decode_versioned(buf, pos)
            d[ft] = v
        return d, pos
    if t == 6:  # u8
        return buf[pos], pos + 1
    if t == 7:  # u32 big-endian
        return struct.unpack_from(">I", buf, pos)[0], pos + 4
    if t == 8:  # u64 big-endian
        return struct.unpack_from(">Q", buf, pos)[0], pos + 8
    if t == 9:  # vint
        return _read_vint(buf, pos)
    raise ValueError(f"Unknown S2Protocol versioned tag {t} at byte {pos - 1}")


def _unwrap_choice(v: Any) -> Any:
    if isinstance(v, tuple) and len(v) == 3 and v[0] == "choice":
        return v[2]
    return v


class StdlibS2Protocol:
    """Drop-in self-describing S2Protocol VersionedDecoder matching `s2protocol` dicts."""

    @staticmethod
    def decode_replay_header(buf: bytes) -> dict[str, Any]:
        if not buf:
            return {"m_elapsedGameLoops": 0, "m_version": {"m_baseBuild": 0}}
        raw, _ = decode_versioned(buf, 0)
        if not isinstance(raw, dict):
            return {"m_elapsedGameLoops": 0, "m_version": {"m_baseBuild": 0}}
        ver = raw.get(1) if isinstance(raw.get(1), dict) else {}
        return {
            "m_version": {
                "m_flags": ver.get(0, 0),
                "m_major": ver.get(1, 0),
                "m_minor": ver.get(2, 0),
                "m_revision": ver.get(3, 0),
                "m_build": ver.get(4, 0),
                "m_baseBuild": ver.get(5, 0),
            },
            "m_elapsedGameLoops": raw.get(3, 0),
        }

    @staticmethod
    def decode_replay_details(buf: bytes) -> dict[str, Any]:
        raw, _ = decode_versioned(buf, 0)
        if not isinstance(raw, dict):
            return {"m_playerList": [], "m_title": b""}
        pls_out: list[dict[str, Any]] = []
        for p in raw.get(0) or []:
            if not isinstance(p, dict):
                continue
            toon = p.get(1) if isinstance(p.get(1), dict) else {}
            color = p.get(3) if isinstance(p.get(3), dict) else {}
            pls_out.append({
                "m_name": p.get(0, b""),
                "m_toon": {
                    "m_region": toon.get(0, 0),
                    "m_programId": toon.get(1, b""),
                    "m_realm": toon.get(2, 0),
                    "m_id": toon.get(3, 0),
                },
                "m_race": p.get(2, b""),
                "m_color": color,
                "m_control": p.get(4, 0),
                "m_teamId": p.get(5, 0),
                "m_handicap": p.get(6, 0),
                "m_observe": p.get(7, 0),
                "m_result": p.get(8, 0),
                "m_workingSetSlotId": p.get(9),
                "m_hero": p.get(10, b""),
            })
        return {
            "m_playerList": pls_out,
            "m_title": raw.get(1, b""),
            "m_isBlizzardMap": bool(raw.get(4, False)),
            "m_timeUTC": raw.get(5, 0),
        }

    @staticmethod
    def decode_replay_tracker_events(buf: bytes):
        pos = 0
        n = len(buf)
        gl = 0
        while pos < n:
            v0, pos = decode_versioned(buf, pos)
            ev_raw, pos = decode_versioned(buf, pos)
            pay, pos = decode_versioned(buf, pos)
            if isinstance(v0, dict):
                d_gl = _unwrap_choice(v0.get(0, 0))
            else:
                d_gl = _unwrap_choice(v0)
            gl += int(d_gl or 0)
            eid = _unwrap_choice(ev_raw)
            if not isinstance(pay, dict):
                continue

            if eid == 0:
                st = pay.get(1) if isinstance(pay.get(1), dict) else {}
                yield {
                    "_event": "NNet.Replay.Tracker.SPlayerStatsEvent",
                    "_gameloop": gl,
                    "m_playerId": pay.get(0, 0),
                    "m_stats": {
                        "m_scoreValueMineralsCurrent": st.get(0, 0),
                        "m_scoreValueVespeneCurrent": st.get(1, 0),
                        "m_scoreValueMineralsCollectionRate": st.get(2, 0),
                        "m_scoreValueVespeneCollectionRate": st.get(3, 0),
                        "m_scoreValueWorkersActiveCount": st.get(4, 0),
                        "m_scoreValueMineralsUsedInProgressArmy": st.get(5, 0),
                        "m_scoreValueMineralsUsedInProgressEconomy": st.get(6, 0),
                        "m_scoreValueMineralsUsedInProgressTechnology": st.get(7, 0),
                        "m_scoreValueVespeneUsedInProgressArmy": st.get(8, 0),
                        "m_scoreValueVespeneUsedInProgressEconomy": st.get(9, 0),
                        "m_scoreValueVespeneUsedInProgressTechnology": st.get(10, 0),
                        "m_scoreValueMineralsUsedCurrentArmy": st.get(11, 0),
                        "m_scoreValueMineralsUsedActiveForces": st.get(11, 0),
                        "m_scoreValueMineralsUsedCurrentEconomy": st.get(12, 0),
                        "m_scoreValueMineralsUsedCurrentTechnology": st.get(13, 0),
                        "m_scoreValueVespeneUsedCurrentArmy": st.get(14, 0),
                        "m_scoreValueVespeneUsedActiveForces": st.get(14, 0),
                        "m_scoreValueVespeneUsedCurrentEconomy": st.get(15, 0),
                        "m_scoreValueVespeneUsedCurrentTechnology": st.get(16, 0),
                        "m_scoreValueMineralsLostArmy": st.get(17, 0),
                        "m_scoreValueMineralsLostEconomy": st.get(18, 0),
                        "m_scoreValueMineralsLostTechnology": st.get(19, 0),
                        "m_scoreValueVespeneLostArmy": st.get(20, 0),
                        "m_scoreValueVespeneLostEconomy": st.get(21, 0),
                        "m_scoreValueVespeneLostTechnology": st.get(22, 0),
                        "m_scoreValueMineralsKilledArmy": st.get(23, 0),
                        "m_scoreValueMineralsKilledEconomy": st.get(24, 0),
                        "m_scoreValueMineralsKilledTechnology": st.get(25, 0),
                        "m_scoreValueVespeneKilledArmy": st.get(26, 0),
                        "m_scoreValueVespeneKilledEconomy": st.get(27, 0),
                        "m_scoreValueVespeneKilledTechnology": st.get(28, 0),
                        "m_scoreValueFoodUsed": st.get(29, 0),
                        "m_scoreValueFoodMade": st.get(30, 0),
                    },
                }
            elif eid == 1:
                yield {
                    "_event": "NNet.Replay.Tracker.SUnitBornEvent",
                    "_gameloop": gl,
                    "m_unitTagIndex": pay.get(0, 0),
                    "m_unitTagRecycle": pay.get(1, 0),
                    "m_unitTypeName": pay.get(2, b""),
                    "m_controlPlayerId": pay.get(3, 0),
                    "m_upkeepPlayerId": pay.get(4, 0),
                    "m_x": pay.get(5, 0),
                    "m_y": pay.get(6, 0),
                    "m_creatorUnitTagIndex": pay.get(7),
                    "m_creatorUnitTagRecycle": pay.get(8),
                    "m_creatorAbilityName": pay.get(9),
                }
            elif eid == 2:
                yield {
                    "_event": "NNet.Replay.Tracker.SUnitDiedEvent",
                    "_gameloop": gl,
                    "m_unitTagIndex": pay.get(0, 0),
                    "m_unitTagRecycle": pay.get(1, 0),
                    "m_killerPlayerId": pay.get(2),
                    "m_x": pay.get(3, 0),
                    "m_y": pay.get(4, 0),
                    "m_killerUnitTagIndex": pay.get(5),
                    "m_killerUnitTagRecycle": pay.get(6),
                }
            elif eid == 3:
                yield {
                    "_event": "NNet.Replay.Tracker.SUnitOwnerChangeEvent",
                    "_gameloop": gl,
                    "m_unitTagIndex": pay.get(0, 0),
                    "m_unitTagRecycle": pay.get(1, 0),
                    "m_controlPlayerId": pay.get(2, 0),
                    "m_upkeepPlayerId": pay.get(3, 0),
                }
            elif eid == 4:
                yield {
                    "_event": "NNet.Replay.Tracker.SUnitTypeChangeEvent",
                    "_gameloop": gl,
                    "m_unitTagIndex": pay.get(0, 0),
                    "m_unitTagRecycle": pay.get(1, 0),
                    "m_unitTypeName": pay.get(2, b""),
                }
            elif eid == 5:
                yield {
                    "_event": "NNet.Replay.Tracker.SUpgradeEvent",
                    "_gameloop": gl,
                    "m_playerId": pay.get(0, 0),
                    "m_upgradeTypeName": pay.get(1, b""),
                    "m_count": pay.get(2, 1),
                }
            elif eid == 6:
                yield {
                    "_event": "NNet.Replay.Tracker.SUnitInitEvent",
                    "_gameloop": gl,
                    "m_unitTagIndex": pay.get(0, 0),
                    "m_unitTagRecycle": pay.get(1, 0),
                    "m_unitTypeName": pay.get(2, b""),
                    "m_controlPlayerId": pay.get(3, 0),
                    "m_upkeepPlayerId": pay.get(4, 0),
                    "m_x": pay.get(5, 0),
                    "m_y": pay.get(6, 0),
                }
            elif eid == 7:
                yield {
                    "_event": "NNet.Replay.Tracker.SUnitDoneEvent",
                    "_gameloop": gl,
                    "m_unitTagIndex": pay.get(0, 0),
                    "m_unitTagRecycle": pay.get(1, 0),
                }
            elif eid == 8:
                yield {
                    "_event": "NNet.Replay.Tracker.SUnitPositionsEvent",
                    "_gameloop": gl,
                    "m_firstUnitIndex": pay.get(0, 0),
                    "m_items": pay.get(1) or [],
                }
            elif eid == 9:
                yield {
                    "_event": "NNet.Replay.Tracker.SPlayerSetupEvent",
                    "_gameloop": gl,
                    "m_playerId": pay.get(0, 0),
                    "m_type": pay.get(1, 0),
                    "m_userId": pay.get(2),
                    "m_slotId": pay.get(3),
                }

    @staticmethod
    def decode_replay_game_events(_buf: bytes):
        raise NotImplementedError("Game-event bitstream requires version-specific s2protocol wheel")


def open_mpq_archive(path: str | os.PathLike[str], pylibs_dir: Path | None = None) -> Any:
    """Open `.SC2Replay` via `mpyq` if installed, else pure-stdlib `StdlibMPQArchive`."""
    if pylibs_dir is not None and pylibs_dir.is_dir():
        p_str = str(pylibs_dir)
        import sys
        if p_str not in sys.path:
            sys.path.insert(0, p_str)
    try:
        import mpyq  # type: ignore
        return mpyq.MPQArchive(str(path))
    except Exception:
        return StdlibMPQArchive(path)


def load_s2_protocol(base_build: int = 75689, pylibs_dir: Path | None = None, rdb_mod: Any = None) -> Any:
    """Load `s2protocol` build decoder if available, else self-describing `StdlibS2Protocol`."""
    if rdb_mod is not None:
        try:
            return rdb_mod._load_protocol(base_build, pylibs_dir)
        except Exception:
            return StdlibS2Protocol
    return StdlibS2Protocol


# =============================================================================
# 2. General Observable Early/Midgame Strategic Scenario Classifier
# =============================================================================

def normalize_race_name(raw: Any) -> str | None:
    s = (raw.decode("utf-8", errors="ignore") if isinstance(raw, bytes) else str(raw or "")).strip()
    if not s:
        return None
    if any(tok in s for tok in ("Protoss", "프로토스", "星灵")) or s.lower() in ("p", "prot"):
        return "Protoss"
    if any(tok in s for tok in ("Terran", "테란", "人类")) or s.lower() in ("t", "terr"):
        return "Terran"
    if any(tok in s for tok in ("Zerg", "저그", "异虫")) or s.lower() == "z":
        return "Zerg"
    if "Random" in s or s.lower() in ("r", "rand"):
        return "Random"
    return s


def classify_strategic_scenario(
    our_race: str,
    enemy_race: str,
    *,
    time_or_dur_sec: float,
    nat_sec: float | None,
    third_sec: float | None,
    gases_at_150s: int = 0,
    tech_first_sec: dict[str, float] | None = None,
    has_own_proxy: bool = False,
    under_early_pressure: bool = False,
    early_offensive_kills: int = 0,
) -> str:
    """
    Classify a game perspective (or live in-game state at `time_or_dur_sec`) into one
    of the 5 canonical strategic scenario buckets using ONLY general observable
    expansion, gas, tech-root, and proxy/aggression features.

    Exact rules mirror `classify-live-strategic-scenario` in `lib/plan/pro-scenario-buckets.rkt`.
    """
    t_map = tech_first_sec or {}
    mu = f"{RACE_LETTER.get(our_race, 'T')}v{RACE_LETTER.get(enemy_race, 'Z')}"
    INF = 99999.0

    def _ts(keys: tuple[str, ...]) -> float:
        vals = [float(t_map[k]) for k in keys if k in t_map and t_map[k] is not None]
        return min(vals) if vals else INF

    pool_s = _ts(("SpawningPool", "spawning-pool", "early-pool"))
    sg_s = _ts(("Stargate", "stargate"))
    dt_s = _ts(("DarkShrine", "dark-shrine"))
    robo_s = _ts(("RoboticsFacility", "robotics-facility"))
    twi_s = _ts(("TwilightCouncil", "twilight-council"))
    sp_s = _ts(("Starport", "starport"))
    lair_s = _ts(("Lair", "lair"))
    spire_s = _ts(("Spire", "spire"))
    rw_s = _ts(("RoachWarren", "roach-warren"))
    bn_s = _ts(("BanelingNest", "baneling-nest"))
    rax3_s = _ts(("Barracks3", "three-rax"))
    gate3_s = _ts(("Gateway3", "three-gate"))
    gate4_s = _ts(("Gateway4", "four-gate"))

    # 1. One-Base Pressure or Cheese
    if our_race == "Protoss":
        nat_1b_cut = 275.0 if mu == "PvP" else 235.0
        is_1base = (
            has_own_proxy
            or (nat_sec is None and time_or_dur_sec >= 145.0 and (mu != "PvP" or time_or_dur_sec >= 225.0))
            or (nat_sec is not None and nat_sec > nat_1b_cut)
            or (gate3_s <= 175.0 and (nat_sec is None or nat_sec > 195.0))
        )
    elif our_race == "Terran":
        nat_1b_cut = 245.0
        is_1base = (
            has_own_proxy
            or (nat_sec is None and time_or_dur_sec >= 155.0)
            or (nat_sec is not None and nat_sec > nat_1b_cut)
            or (rax3_s <= 175.0 and (nat_sec is None or nat_sec > 195.0))
            or (gases_at_150s >= 2 and (nat_sec is None or nat_sec > 210.0) and time_or_dur_sec >= 165.0)
        )
    else:  # Zerg
        is_1base = (
            has_own_proxy
            or (nat_sec is None and time_or_dur_sec >= 95.0)
            or (nat_sec is not None and nat_sec > 175.0)
            or (pool_s <= 52.0 and (nat_sec is None or nat_sec > 95.0))
            or (pool_s <= 52.0 and early_offensive_kills >= 2 and (third_sec is None or third_sec > 240.0))
        )

    if is_1base:
        return "one-base-pressure-or-cheese"

    # 2. Defensive Anti-All-In Hold
    if under_early_pressure:
        return "defensive-anti-allin"

    # 3 / 4 / 5. Macro 3-Base vs Tech-Harass Expand vs Two-Base Timing
    if our_race == "Protoss":
        third_cut = 540.0 if mu == "PvP" else 390.0
        has_harass = (
            (sg_s <= (235.0 if mu == "PvP" else 215.0))
            or (dt_s <= (410.0 if mu == "PvP" else 295.0))
            or (mu == "PvP" and robo_s <= 170.0 and nat_sec is not None and nat_sec >= 190.0)
            or (twi_s <= (275.0 if mu == "PvP" else 190.0) and (third_sec is None or third_sec > (355.0 if mu == "PvP" else 270.0)))
        )
        # Live early-game check: if time < third_cut and 3rd not yet due, use tech root to separate macro vs harass
        if third_sec is None and time_or_dur_sec < (360.0 if mu == "PvP" else 260.0):
            if mu != "PvP" and gate4_s <= 245.0:
                return "two-base-timing"
            return "tech-harass-expand" if has_harass else "macro-3base"
        if (
            third_sec is None
            or third_sec > third_cut
            or (mu != "PvP" and gate4_s <= 245.0 and (third_sec is None or third_sec > 330.0))
        ):
            return "two-base-timing"
        return "tech-harass-expand" if has_harass else "macro-3base"

    if our_race == "Terran":
        third_cut = 380.0 if mu == "TvZ" else 440.0
        has_harass = sp_s <= 225.0 and (third_sec is None or third_sec > (255.0 if mu == "TvZ" else 300.0))
        if third_sec is None and time_or_dur_sec < (270.0 if mu == "TvZ" else 320.0):
            if rax3_s <= 220.0:
                return "two-base-timing"
            return "tech-harass-expand" if sp_s <= 225.0 else "macro-3base"
        if (
            third_sec is None
            or third_sec > third_cut
            or (rax3_s <= 220.0 and (third_sec is None or third_sec > 330.0))
        ):
            return "two-base-timing"
        return "tech-harass-expand" if has_harass else "macro-3base"

    # Zerg
    third_cut = 280.0 if mu == "ZvZ" else 270.0
    if mu == "ZvZ":
        has_harass = (
            lair_s <= 250.0
            or spire_s <= 330.0
            or (bn_s <= 145.0 and (third_sec is None or third_sec > 165.0))
            or (rw_s <= 165.0 and (third_sec is None or third_sec > 175.0))
        )
    else:
        has_harass = lair_s <= 265.0 or spire_s <= 340.0 or rw_s <= 205.0 or bn_s <= 195.0

    if third_sec is None and time_or_dur_sec < 195.0:
        if mu != "ZvZ" and rw_s <= 170.0:
            return "two-base-timing"
        return "tech-harass-expand" if has_harass else "macro-3base"
    if (
        third_sec is None
        or third_sec > third_cut
        or (mu != "ZvZ" and rw_s <= 170.0 and (third_sec is None or third_sec > 215.0))
    ):
        return "two-base-timing"
    return "tech-harass-expand" if has_harass else "macro-3base"


# =============================================================================
# 3. Single-Replay Scenario Trajectory Extractor
# =============================================================================

def _pctiles_round(vals: list[float], prec: int = 1) -> dict[str, Any]:
    if not vals:
        return {"n": 0, "p25": None, "p50": None, "p75": None, "mean": None}
    s = sorted(vals)
    n = len(s)

    def _q(p: float) -> float:
        pos = p * (n - 1)
        lo = int(math.floor(pos))
        hi = int(math.ceil(pos))
        if lo == hi:
            return s[lo]
        return s[lo] + (pos - lo) * (s[hi] - s[lo])

    return {
        "n": n,
        "p25": round(_q(0.25), prec),
        "p50": round(_q(0.50), prec),
        "p75": round(_q(0.75), prec),
        "mean": round(sum(s) / n, prec),
    }


def _sample_step_series(series: list[tuple[float, float]], t_grid: list[int], dur_sec: float) -> list[float | None]:
    """Step-hold sampler strictly within active game duration `t <= dur_sec`."""
    out: list[float | None] = [None] * len(t_grid)
    if not series:
        return out
    idx_s = 0
    n_s = len(series)
    cur_val = series[0][1]
    for i, t in enumerate(t_grid):
        if float(t) > dur_sec:
            break
        while idx_s < n_s and series[idx_s][0] <= float(t) + 1e-6:
            cur_val = series[idx_s][1]
            idx_s += 1
        out[i] = cur_val
    return out


def _cluster_mineral_centroids(pts: list[tuple[float, float]]) -> list[tuple[float, float]]:
    if not pts:
        return []
    n = len(pts)
    visited = [False] * n
    clusters: list[tuple[float, float]] = []
    for i in range(n):
        if visited[i]:
            continue
        comp = [i]
        visited[i] = True
        q = [i]
        while q:
            cur = q.pop()
            cx, cy = pts[cur]
            for j in range(n):
                if not visited[j] and math.hypot(pts[j][0] - cx, pts[j][1] - cy) <= 5.5:
                    visited[j] = True
                    comp.append(j)
                    q.append(j)
        if len(comp) >= 4:
            mx = sum(pts[k][0] for k in comp) / len(comp)
            my = sum(pts[k][1] for k in comp) / len(comp)
            clusters.append((mx, my))
    return clusters


def _match_mining_cluster(x: float, y: float, centroids: list[tuple[float, float]]) -> int | None:
    best_idx = None
    best_d = 11.0
    for idx, (cx, cy) in enumerate(centroids):
        d = math.hypot(x - cx, y - cy)
        if d <= best_d:
            best_d = d
            best_idx = idx
    return best_idx


def parse_replay_scenario_trajectories(args: tuple[str, str, int | None, float]) -> list[dict[str, Any]]:
    """
    Parse one `.SC2Replay` and emit scenario-classified 30s trajectory records
    across `SCENARIO_T_SEC` (60s..840s).
    `mode` in ("pro", "arena").
    """
    path_str, mode, forced_our_pid, min_dur_sec = args
    rname = os.path.basename(path_str)
    if mode == "arena":
        low = rname.lower()
        if "-sp_" in low or "-sp." in low or "_sp_" in low or "selfplay" in low:
            return []

    try:
        arch = StdlibMPQArchive(path_str)
        hdr = StdlibS2Protocol.decode_replay_header(arch.header["user_data_header"]["content"])
        bb = int(hdr["m_version"]["m_baseBuild"] or 0)
        if mode == "pro" and bb < LOTV_MIN_BASE_BUILD:
            return []

        det_bytes = arch.read_file("replay.details")
        trk_bytes = arch.read_file("replay.tracker.events")
        if not det_bytes or not trk_bytes:
            return []

        det = StdlibS2Protocol.decode_replay_details(det_bytes)
        pls = det.get("m_playerList") or []
        if len(pls) != 2:
            return []

        mname = (det.get("m_title") or b"").decode("utf-8", errors="ignore")
        if mode == "pro" and any(bad.lower() in mname.lower() for bad in BAD_MAP_TOKENS):
            return []
        if mode == "pro" and any(int(pl.get("m_control") or 0) == 3 for pl in pls):
            return []

        slot_to_pid: dict[int, int] = {}
        f0_race: dict[int, str] = {}
        w_f0: dict[int, int] = {1: 0, 2: 0}
        neutral_minerals: list[tuple[float, float]] = []
        home_xy: dict[int, tuple[float, float]] = {}

        init_tags: set[int] = set()
        done_tags: set[int] = set()
        canceled_tags: set[int] = set()
        tag_owner: dict[int, int] = {}
        tag_ut: dict[int, str] = {}

        # TownHall records: [tag, uidx, init_sec, done_sec, died_sec, x, y, flying, ever_flew, pos_hist]
        th_recs: dict[int, list[Any]] = {1: [], 2: []}
        th_by_idx: dict[int, list[Any]] = {}
        gas_recs: dict[int, list[list[Any]]] = {1: [], 2: []}
        gas_by_idx: dict[int, list[Any]] = {}

        bldg_inits: dict[int, dict[str, list[tuple[float, int]]]] = {1: defaultdict(list), 2: defaultdict(list)}
        morph_first: dict[int, dict[str, float]] = {1: {}, 2: {}}
        upgrades_list: dict[int, list[tuple[float, str]]] = {1: [], 2: []}
        proxies: dict[int, list[tuple[float, str]]] = {1: [], 2: []}
        home_enemy_deaths_250: dict[int, int] = {1: 0, 2: 0}

        # SPlayerStatsEvent time series per pid
        workers_ts: dict[int, list[tuple[float, float]]] = {1: [(0.0, 12.0)], 2: [(0.0, 12.0)]}
        army_sup_ts: dict[int, list[tuple[float, float]]] = {1: [(0.0, 0.0)], 2: [(0.0, 0.0)]}
        army_val_ts: dict[int, list[tuple[float, float]]] = {1: [(0.0, 0.0)], 2: [(0.0, 0.0)]}
        tech_val_ts: dict[int, list[tuple[float, float]]] = {1: [(0.0, 0.0)], 2: [(0.0, 0.0)]}
        unspent_ts: dict[int, list[tuple[float, float]]] = {1: [(0.0, 50.0)], 2: [(0.0, 50.0)]}
        trade_ts: dict[int, list[tuple[float, float]]] = {1: [(0.0, 1.0)], 2: [(0.0, 1.0)]}

        max_gl = int(hdr.get("m_elapsedGameLoops") or 0)

        for ev in StdlibS2Protocol.decode_replay_tracker_events(trk_bytes):
            et = ev["_event"]
            gl = int(ev["_gameloop"])
            if gl > max_gl:
                max_gl = gl
            sec = gl / GAME_LOOPS_PER_SEC

            if et == "NNet.Replay.Tracker.SPlayerSetupEvent":
                pid = int(ev.get("m_playerId") or 0)
                ptype = int(ev.get("m_type") or 0)
                slot = ev.get("m_slotId")
                if ptype in (1, 2) and isinstance(slot, int):
                    slot_to_pid[slot] = pid

            elif et in ("NNet.Replay.Tracker.SUnitBornEvent", "NNet.Replay.Tracker.SUnitInitEvent"):
                is_init = et == "NNet.Replay.Tracker.SUnitInitEvent"
                uidx = int(ev.get("m_unitTagIndex") or 0)
                urec = int(ev.get("m_unitTagRecycle") or 0)
                tag = (uidx << 18) | urec
                ut = (ev.get("m_unitTypeName") or b"").decode("utf-8", errors="ignore")
                cp = int(ev.get("m_controlPlayerId") or 0)
                ux = float(ev.get("m_x") or 0.0)
                uy = float(ev.get("m_y") or 0.0)

                if cp == 0 and gl == 0 and "Mineral" in ut and "Shield" not in ut and "Crystal" not in ut:
                    neutral_minerals.append((ux, uy))
                    continue

                if cp not in (1, 2):
                    continue

                tag_owner[tag] = cp
                tag_ut[tag] = ut

                if gl == 0:
                    if ut in ("Probe", "SCV", "Drone"):
                        w_f0[cp] += 1
                    if ut in ("Nexus", "CommandCenter", "Hatchery"):
                        home_xy[cp] = (ux, uy)
                        t_rec = [tag, uidx, 0.0, 0.0, float("inf"), ux, uy, False, False, [(0.0, ux, uy)]]
                        th_recs[cp].append(t_rec)
                        th_by_idx[uidx] = t_rec
                    if ut in ("Nexus", "Probe"):
                        f0_race[cp] = "Protoss"
                    elif ut in ("CommandCenter", "SCV"):
                        f0_race[cp] = "Terran"
                    elif ut in ("Hatchery", "Drone"):
                        f0_race[cp] = "Zerg"
                else:
                    if is_init:
                        init_tags.add(tag)
                    if ut in TOWN_HALLS and sec > 5.0:
                        done_t = None if is_init else sec
                        is_fly = ut in TERRAN_FLYING_TH
                        t_rec = [tag, uidx, sec, done_t, float("inf"), ux, uy, is_fly, is_fly, [(sec, ux, uy)]]
                        th_recs[cp].append(t_rec)
                        th_by_idx[uidx] = t_rec
                    elif ut in GAS_STRUCTURES and sec > 2.0:
                        g_rec = [tag, uidx, sec, None if is_init else sec, float("inf")]
                        gas_recs[cp].append(g_rec)
                        gas_by_idx[uidx] = g_rec
                    elif is_init and sec > 2.0:
                        bldg_inits[cp][ut].append((sec, tag))
                        if sec <= 195.0 and cp in home_xy and ut in PROXY_CANDIDATE_BLDGS:
                            hx, hy = home_xy[cp]
                            if math.hypot(ux - hx, uy - hy) > 54.0:
                                proxies[cp].append((round(sec, 1), ut))

            elif et == "NNet.Replay.Tracker.SUnitDoneEvent":
                uidx = int(ev.get("m_unitTagIndex") or 0)
                urec = int(ev.get("m_unitTagRecycle") or 0)
                tag = (uidx << 18) | urec
                done_tags.add(tag)
                tr = th_by_idx.get(uidx)
                if tr is not None and tr[0] == tag and tr[3] is None:
                    tr[3] = sec
                gr = gas_by_idx.get(uidx)
                if gr is not None and gr[0] == tag and gr[3] is None:
                    gr[3] = sec

            elif et == "NNet.Replay.Tracker.SUnitTypeChangeEvent":
                uidx = int(ev.get("m_unitTagIndex") or 0)
                urec = int(ev.get("m_unitTagRecycle") or 0)
                tag = (uidx << 18) | urec
                cp = tag_owner.get(tag)
                ut = (ev.get("m_unitTypeName") or b"").decode("utf-8", errors="ignore")
                if cp in (1, 2) and ut:
                    tag_ut[tag] = ut
                    morph_first[cp].setdefault(ut, sec)
                    tr = th_by_idx.get(uidx)
                    if tr is not None and tr[0] == tag:
                        is_fly = ut in TERRAN_FLYING_TH
                        tr[7] = is_fly
                        if is_fly:
                            tr[8] = True

            elif et == "NNet.Replay.Tracker.SUnitPositionsEvent":
                fidx = int(ev.get("m_firstUnitIndex") or 0)
                items = ev.get("m_items") or []
                cur_idx = fidx
                k = 0
                n_it = len(items)
                while k + 2 < n_it:
                    cur_idx += int(items[k])
                    nx = float(items[k + 1])
                    ny = float(items[k + 2])
                    tr = th_by_idx.get(cur_idx)
                    if tr is not None and tr[8]:  # ever flew (captures post-land SUnitPositionsEvent!)
                        tr[5] = nx
                        tr[6] = ny
                        tr[9].append((sec, nx, ny))
                    k += 3

            elif et == "NNet.Replay.Tracker.SUnitDiedEvent":
                uidx = int(ev.get("m_unitTagIndex") or 0)
                urec = int(ev.get("m_unitTagRecycle") or 0)
                tag = (uidx << 18) | urec
                k_pid = ev.get("m_killerPlayerId")
                owner = tag_owner.get(tag)
                if tag in init_tags and tag not in done_tags and (k_pid is None or k_pid == owner):
                    canceled_tags.add(tag)
                tr = th_by_idx.pop(uidx, None)
                if tr is not None and tr[0] == tag:
                    tr[4] = sec
                gr = gas_by_idx.pop(uidx, None)
                if gr is not None and gr[0] == tag:
                    gr[4] = sec
                if owner in (1, 2) and k_pid in (1, 2) and k_pid != owner and sec <= 250.0:
                    dx = float(ev.get("m_x") or 0.0)
                    dy = float(ev.get("m_y") or 0.0)
                    for hp in (1, 2):
                        if hp in home_xy and math.hypot(dx - home_xy[hp][0], dy - home_xy[hp][1]) <= 36.0:
                            home_enemy_deaths_250[hp] += 1

            elif et == "NNet.Replay.Tracker.SUpgradeEvent":
                pid = int(ev.get("m_playerId") or 0)
                if pid in (1, 2) and sec >= 5.0:
                    uname = (ev.get("m_upgradeTypeName") or b"").decode("utf-8", errors="ignore")
                    if (
                        uname
                        and not uname.startswith(IGNORED_UPGRADE_PREFIXES)
                        and not uname.endswith(IGNORED_UPGRADE_SUFFIXES)
                    ):
                        upgrades_list[pid].append((sec, uname))

            elif et == "NNet.Replay.Tracker.SPlayerStatsEvent":
                pid = int(ev.get("m_playerId") or 0)
                if pid not in (1, 2):
                    continue
                st = ev.get("m_stats") or {}
                w_cnt = float(st.get("m_scoreValueWorkersActiveCount") or 0.0)
                food_used = float(st.get("m_scoreValueFoodUsed") or 0.0) / 4096.0
                army_sup = max(0.0, round(food_used - w_cnt, 2))
                army_val = float(st.get("m_scoreValueMineralsUsedActiveForces") or 0.0) + float(
                    st.get("m_scoreValueVespeneUsedActiveForces") or 0.0
                )
                tech_val = (
                    float(st.get("m_scoreValueMineralsUsedCurrentTechnology") or 0.0)
                    + float(st.get("m_scoreValueVespeneUsedCurrentTechnology") or 0.0)
                    + float(st.get("m_scoreValueMineralsUsedInProgressTechnology") or 0.0)
                    + float(st.get("m_scoreValueVespeneUsedInProgressTechnology") or 0.0)
                )
                unspent = float(st.get("m_scoreValueMineralsCurrent") or 0.0) + float(
                    st.get("m_scoreValueVespeneCurrent") or 0.0
                )
                killed_tot = (
                    float(st.get("m_scoreValueMineralsKilledArmy") or 0.0)
                    + float(st.get("m_scoreValueMineralsKilledEconomy") or 0.0)
                    + float(st.get("m_scoreValueMineralsKilledTechnology") or 0.0)
                    + float(st.get("m_scoreValueVespeneKilledArmy") or 0.0)
                    + float(st.get("m_scoreValueVespeneKilledEconomy") or 0.0)
                    + float(st.get("m_scoreValueVespeneKilledTechnology") or 0.0)
                )
                lost_tot = (
                    float(st.get("m_scoreValueMineralsLostArmy") or 0.0)
                    + float(st.get("m_scoreValueMineralsLostEconomy") or 0.0)
                    + float(st.get("m_scoreValueMineralsLostTechnology") or 0.0)
                    + float(st.get("m_scoreValueVespeneLostArmy") or 0.0)
                    + float(st.get("m_scoreValueVespeneLostEconomy") or 0.0)
                    + float(st.get("m_scoreValueVespeneLostTechnology") or 0.0)
                )
                tr_ratio = min(5.0, killed_tot / max(150.0, lost_tot)) if (killed_tot + lost_tot) >= 150.0 else 1.0

                workers_ts[pid].append((sec, w_cnt))
                army_sup_ts[pid].append((sec, army_sup))
                army_val_ts[pid].append((sec, army_val))
                tech_val_ts[pid].append((sec, tech_val))
                unspent_ts[pid].append((sec, unspent))
                trade_ts[pid].append((sec, round(tr_ratio, 2)))

        dur_sec = max_gl / GAME_LOOPS_PER_SEC
        if dur_sec < float(min_dur_sec):
            return []

        # Enforce genuine LotV 12-worker + mineral-patch melee invariant
        if w_f0[1] != 12 or w_f0[2] != 12 or len(neutral_minerals) < 16:
            return []

        races: dict[int, str] = {}
        names: dict[int, str] = {}
        results: dict[int, int] = {}
        for s_idx, pl in enumerate(pls):
            pid = slot_to_pid.get(s_idx, s_idx + 1)
            rn = f0_race.get(pid) or normalize_race_name(pl.get("m_race"))
            if rn not in RACES:
                return []
            races[pid] = rn
            names[pid] = (pl.get("m_name") or b"").decode("utf-8", errors="ignore")
            results[pid] = int(pl.get("m_result") or 0)
        if set(races.keys()) != {1, 2}:
            return []

        if mode == "pro":
            cohort_by_pid = {1: "pros", 2: "pros"}
        else:
            p1m = "mothman" in names[1].lower()
            p2m = "mothman" in names[2].lower()
            if p1m and p2m:
                return []
            if forced_our_pid in (1, 2):
                our_pid = int(forced_our_pid)
            elif p1m:
                our_pid = 1
            elif p2m:
                our_pid = 2
            elif "mothman" in rname.lower():
                our_pid = 1
            else:
                return []
            cohort_by_pid = {our_pid: "mothman", (3 - our_pid): "opponents"}

        min_clusters = _cluster_mineral_centroids(neutral_minerals)

        # Precompute clean expansion timings & tech maps for both players first
        clean_ths: dict[int, list[list[Any]]] = {}
        clean_gases: dict[int, list[list[Any]]] = {}
        nat_by_p: dict[int, float | None] = {}
        third_by_p: dict[int, float | None] = {}
        g150_by_p: dict[int, int] = {}
        tech_map_by_p: dict[int, dict[str, float]] = {}

        for pid in (1, 2):
            cths = [tr for tr in th_recs[pid] if tr[0] not in canceled_tags]
            exp_inits = sorted(tr[2] for tr in cths if tr[2] > 5.0)
            clean_ths[pid] = cths
            nat_by_p[pid] = round(exp_inits[0], 1) if len(exp_inits) >= 1 else None
            third_by_p[pid] = round(exp_inits[1], 1) if len(exp_inits) >= 2 else None

            cgases = [gr for gr in gas_recs[pid] if gr[0] not in canceled_tags]
            clean_gases[pid] = cgases
            g150_by_p[pid] = sum(1 for gr in cgases if gr[2] <= 150.0)

            tm: dict[str, float] = {}
            for bname, lst in bldg_inits[pid].items():
                valid_s = sorted(s for s, tg in lst if tg not in canceled_tags)
                if valid_s:
                    tm[bname] = round(valid_s[0], 1)
                    if bname == "Barracks" and len(valid_s) >= 3:
                        tm["Barracks3"] = round(valid_s[2], 1)
                    if bname == "Gateway":
                        if len(valid_s) >= 3:
                            tm["Gateway3"] = round(valid_s[2], 1)
                        if len(valid_s) >= 4:
                            tm["Gateway4"] = round(valid_s[3], 1)
            for mname_u, msec in morph_first[pid].items():
                tm.setdefault(mname_u, round(msec, 1))
            tech_map_by_p[pid] = tm

        out_recs: list[dict[str, Any]] = []
        for pid in (1, 2):
            opid = 3 - pid
            our_r = races[pid]
            opp_r = races[opid]
            mu = f"{RACE_LETTER[our_r]}v{RACE_LETTER[opp_r]}"

            opp_1b_cut = (
                265.0
                if (opp_r == "Protoss" and our_r == "Protoss")
                else (210.0 if opp_r in ("Protoss", "Terran") else 115.0)
            )
            opp_nat = nat_by_p[opid]
            under_pressure = (
                len(proxies[opid]) > 0
                or ((opp_nat is None or opp_nat > opp_1b_cut) and home_enemy_deaths_250[pid] >= 2)
                or (home_enemy_deaths_250[pid] >= 5)
            )

            scen = classify_strategic_scenario(
                our_r,
                opp_r,
                time_or_dur_sec=dur_sec,
                nat_sec=nat_by_p[pid],
                third_sec=third_by_p[pid],
                gases_at_150s=g150_by_p[pid],
                tech_first_sec=tech_map_by_p[pid],
                has_own_proxy=len(proxies[pid]) > 0,
                under_early_pressure=under_pressure,
                early_offensive_kills=home_enemy_deaths_250[opid],
            )

            # Sample 30s curves over SCENARIO_T_SEC (60..840s)
            w_arr = _sample_step_series(workers_ts[pid], SCENARIO_T_SEC, dur_sec)
            as_arr = _sample_step_series(army_sup_ts[pid], SCENARIO_T_SEC, dur_sec)
            av_arr = _sample_step_series(army_val_ts[pid], SCENARIO_T_SEC, dur_sec)
            tv_arr = _sample_step_series(tech_val_ts[pid], SCENARIO_T_SEC, dur_sec)
            un_arr = _sample_step_series(unspent_ts[pid], SCENARIO_T_SEC, dur_sec)
            tr_arr = _sample_step_series(trade_ts[pid], SCENARIO_T_SEC, dur_sec)

            bases_arr: list[float | None] = [None] * len(SCENARIO_T_SEC)
            upgs_arr: list[float | None] = [None] * len(SCENARIO_T_SEC)
            gas_tech_arr: list[float | None] = [None] * len(SCENARIO_T_SEC)

            upgs_sorted = sorted(upgrades_list[pid], key=lambda z: z[0])
            seen_upg_names_by_t: list[tuple[float, str]] = []
            seen_u: set[str] = set()
            for usec, unm in upgs_sorted:
                if unm not in seen_u:
                    seen_u.add(unm)
                    seen_upg_names_by_t.append((usec, unm))

            for idx, t in enumerate(SCENARIO_T_SEC):
                tf = float(t)
                if tf > dur_sec:
                    break
                # Canonical active mining bases at time t (time-exact position for flying/landed Terran CCs)
                occ_clusters: set[int] = set()
                landed_flew_extra = 0
                fallback_th = 0
                for tr in clean_ths[pid]:
                    done_t = tr[3]
                    died_t = tr[4]
                    if done_t is not None and done_t <= tf < died_t and not tr[7]:
                        fallback_th += 1
                        tx, ty = tr[9][0][1], tr[9][0][2]
                        for p_sec, px, py in tr[9]:
                            if p_sec <= tf + 8.0:
                                tx, ty = px, py
                            else:
                                break
                        cid = _match_mining_cluster(tx, ty, min_clusters)
                        if cid is not None and cid not in occ_clusters:
                            occ_clusters.add(cid)
                        elif our_r == "Terran" and tr[8]:
                            # Peaceful Terran CC/OC built off-line, lifted (`ever_flew`), and landed (`not flying`)
                            landed_flew_extra += 1
                if fallback_th == 0 and (w_arr[idx] or 0.0) <= 0.0:
                    w_arr[idx] = None
                    as_arr[idx] = None
                    av_arr[idx] = None
                    un_arr[idx] = None
                    tr_arr[idx] = None
                    break
                eff_mining_bases = (
                    min(len(min_clusters), len(occ_clusters) + landed_flew_extra)
                    if min_clusters
                    else fallback_th
                )
                bases_arr[idx] = float(max(1 if fallback_th >= 1 else 0, eff_mining_bases))

                u_cnt = sum(1 for usec, _ in seen_upg_names_by_t if usec <= tf)
                # Count Lair / Hive tech morphs in tech progression count
                if morph_first[pid].get("Lair", 1e9) <= tf:
                    u_cnt += 1
                if morph_first[pid].get("Hive", 1e9) <= tf:
                    u_cnt += 1
                upgs_arr[idx] = float(u_cnt)

                act_gas = sum(
                    1 for gr in clean_gases[pid]
                    if gr[3] is not None and gr[3] <= tf < gr[4]
                )
                t_val_cur = tv_arr[idx] if tv_arr[idx] is not None else 0.0
                # Composite gas/tech progress index: active geysers + completed upgrades (and raw tech_val stored)
                gas_tech_arr[idx] = round(float(act_gas) + float(u_cnt), 2)
                _ = t_val_cur

            gas_starts = sorted(gr[2] for gr in clean_gases[pid])
            upg_dict = {unm: round(usec, 1) for usec, unm in seen_upg_names_by_t}

            out_recs.append({
                "replay": rname,
                "cohort": cohort_by_pid[pid],
                "matchup": mu,
                "race": our_r,
                "opp_race": opp_r,
                "scenario_bucket": scen,
                "win": 1 if results[pid] == 1 else (0 if results[pid] == 2 else None),
                "duration_sec": round(dur_sec, 1),
                "nat_sec": nat_by_p[pid],
                "third_sec": third_by_p[pid],
                "gas1_sec": round(gas_starts[0], 1) if len(gas_starts) >= 1 else None,
                "gas2_sec": round(gas_starts[1], 1) if len(gas_starts) >= 2 else None,
                "gases_at_150s": g150_by_p[pid],
                "has_own_proxy": len(proxies[pid]) > 0,
                "under_early_pressure": under_pressure,
                "tech_first_sec": tech_map_by_p[pid],
                "upgrades_sec": upg_dict,
                "series": {
                    "workers": w_arr,
                    "bases": bases_arr,
                    "army_supply": as_arr,
                    "army_value": av_arr,
                    "tech_upgrades": upgs_arr,
                    "gas_or_tech_progress": gas_tech_arr,
                    "trade_or_unspent": un_arr,
                    "trade_ratio": tr_arr,
                },
            })
        return out_recs
    except Exception:
        return []


# =============================================================================
# 4. Aggregation, Empirical Bayes Regularization & Callout Generation
# =============================================================================

KEY_UPGRADES_BY_RACE: dict[str, tuple[tuple[str, str], ...]] = {
    "Protoss": (
        ("WarpGateResearch", "warp-gate"),
        ("BlinkTech", "blink"),
        ("Charge", "charge"),
        ("ProtossGroundWeaponsLevel1", "protoss-ground-weapons-1"),
        ("ProtossGroundArmorsLevel1", "protoss-ground-armors-1"),
        ("ExtendedThermalLance", "extended-thermal-lance"),
        ("PsiStormTech", "psi-storm"),
    ),
    "Terran": (
        ("Stimpack", "stimpack"),
        ("ShieldWall", "combat-shield"),
        ("PunisherGrenades", "concussive-shells"),
        ("TerranInfantryWeaponsLevel1", "terran-infantry-weapons-1"),
        ("TerranInfantryArmorsLevel1", "terran-infantry-armors-1"),
        ("TerranInfantryWeaponsLevel2", "terran-infantry-weapons-2"),
        ("DrillClaws", "drilling-claws"),
    ),
    "Zerg": (
        ("zerglingmovementspeed", "metabolic-boost"),
        ("CentrificalHooks", "centrifical-hooks"),
        ("GlialReconstitution", "glial-reconstitution"),
        ("ZergMeleeWeaponsLevel1", "zerg-melee-weapons-1"),
        ("ZergMissileWeaponsLevel1", "zerg-missile-weapons-1"),
        ("ZergGroundArmorsLevel1", "zerg-ground-armors-1"),
        ("EvolveGroovedSpines", "grooved-spines"),
    ),
}


def _agg_cohort_series(recs: list[dict[str, Any]], metric: str, prec: int = 1) -> dict[str, list[Any]]:
    n_pts = len(SCENARIO_T_SEC)
    n_arr: list[int] = []
    p25_arr: list[float | None] = []
    p50_arr: list[float | None] = []
    p75_arr: list[float | None] = []
    mean_arr: list[float | None] = []

    for idx in range(n_pts):
        vals = [
            float(r["series"][metric][idx])
            for r in recs
            if r["series"][metric][idx] is not None
        ]
        st = _pctiles_round(vals, prec=prec)
        n_arr.append(st["n"])
        p25_arr.append(st["p25"])
        p50_arr.append(st["p50"])
        p75_arr.append(st["p75"])
        mean_arr.append(st["mean"])

    return {
        "n": n_arr,
        "p25": p25_arr,
        "p50": p50_arr,
        "p75": p75_arr,
        "mean": mean_arr,
    }


def _regularize_pro_band(
    emp_band: dict[str, list[Any]],
    race_scen_band: dict[str, list[Any]],
    mu_overall_band: dict[str, list[Any]],
    prior_strength: float = 3.0,
    prec: int = 1,
) -> dict[str, list[float]]:
    """
    Hierarchical Empirical Bayes shrinkage for runtime Racket curves (`PRO-SCENARIO-CURVES`):
    when `n_t >= 6`, empirical dominates (`w >= 0.67`); when a cell/late-minute has `n_t == 0..2`
    (e.g. sparse TvT buckets or short rush games past 10m), smoothly blends toward the same-race
    same-scenario curve and matchup baseline while preserving `p25 <= p50 <= p75` and forward carry.
    """
    n_pts = len(SCENARIO_T_SEC)
    out_p25: list[float] = []
    out_p50: list[float] = []
    out_p75: list[float] = []

    last_25, last_50, last_75 = 0.0, 0.0, 0.0
    for idx in range(n_pts):
        n_i = int(emp_band["n"][idx] or 0)
        w = n_i / (n_i + prior_strength) if n_i > 0 else 0.0

        # Prior from same-race same-scenario (70%) + same-matchup overall (30%)
        rs50 = race_scen_band["p50"][idx]
        mu50 = mu_overall_band["p50"][idx]
        rs25 = race_scen_band["p25"][idx]
        mu25 = mu_overall_band["p25"][idx]
        rs75 = race_scen_band["p75"][idx]
        mu75 = mu_overall_band["p75"][idx]

        def _blend_prior(a: float | None, b: float | None, fallback: float) -> float:
            if a is not None and b is not None:
                return 0.70 * float(a) + 0.30 * float(b)
            if a is not None:
                return float(a)
            if b is not None:
                return float(b)
            return fallback

        pr25 = _blend_prior(rs25, mu25, last_25)
        pr50 = _blend_prior(rs50, mu50, last_50)
        pr75 = _blend_prior(rs75, mu75, last_75)

        e25 = float(emp_band["p25"][idx]) if emp_band["p25"][idx] is not None else pr25
        e50 = float(emp_band["p50"][idx]) if emp_band["p50"][idx] is not None else pr50
        e75 = float(emp_band["p75"][idx]) if emp_band["p75"][idx] is not None else pr75

        v25 = round(w * e25 + (1.0 - w) * pr25, prec)
        v50 = round(w * e50 + (1.0 - w) * pr50, prec)
        v75 = round(w * e75 + (1.0 - w) * pr75, prec)

        # Enforce ordering p25 <= p50 <= p75
        lo, mid, hi = sorted((v25, v50, v75))
        last_25, last_50, last_75 = lo, mid, hi
        out_p25.append(lo)
        out_p50.append(mid)
        out_p75.append(hi)

    return {"p25": out_p25, "p50": out_p50, "p75": out_p75}


def _winrate_pct(recs: list[dict[str, Any]]) -> float | None:
    decided = [r["win"] for r in recs if r["win"] in (0, 1)]
    if not decided:
        return None
    return round(100.0 * sum(decided) / len(decided), 1)


def _fmt_mmss(sec: float | None) -> str:
    if sec is None:
        return "n/a"
    s = int(round(sec))
    return f"{s // 60}:{s % 60:02d}"


def _generate_divergence_callouts(
    matchup: str,
    scen_id: str,
    pro_recs: list[dict[str, Any]],
    moth_recs: list[dict[str, Any]],
    curves: dict[str, Any],
    pro_nat_med: float | None,
    moth_nat_med: float | None,
    pro_3rd_med: float | None,
    moth_3rd_med: float | None,
) -> list[str]:
    callouts: list[str] = []
    if not moth_recs:
        callouts.append(
            f"Zero local Mothman games classified into {matchup} {scen_id} (Pro sample n={len(pro_recs)}); Mothman either commits earlier or shifts into a different opening regime."
        )
        return callouts

    if pro_nat_med is not None and moth_nat_med is not None:
        d_nat = moth_nat_med - pro_nat_med
        if abs(d_nat) >= 15.0:
            dir_s = "later" if d_nat > 0 else "earlier"
            callouts.append(
                f"Natural timing gap: Mothman starts 2nd base {abs(d_nat):.0f}s {dir_s} than Pro median ({_fmt_mmss(moth_nat_med)} vs {_fmt_mmss(pro_nat_med)})."
            )

    if pro_3rd_med is not None and moth_3rd_med is not None:
        d_3rd = moth_3rd_med - pro_3rd_med
        if abs(d_3rd) >= 20.0:
            dir_s = "later" if d_3rd > 0 else "earlier"
            callouts.append(
                f"3rd-base timing gap: Mothman starts 3rd base {abs(d_3rd):.0f}s {dir_s} than Pro median ({_fmt_mmss(moth_3rd_med)} vs {_fmt_mmss(pro_3rd_med)})."
            )
    elif pro_3rd_med is not None and moth_3rd_med is None and scen_id in ("macro-3base", "tech-harass-expand"):
        callouts.append(
            f"3rd-base omission: Pros take 3rd base at {_fmt_mmss(pro_3rd_med)} median in {scen_id}, while Mothman had 0 completed 3rd-base samples."
        )

    # Check 6:00 (idx=10 -> 360s) and 8:00 (idx=14 -> 480s) worker & army_supply deltas
    for check_sec, label_t in ((360, "6:00"), (480, "8:00")):
        if check_sec not in SCENARIO_T_SEC:
            continue
        c_idx = SCENARIO_T_SEC.index(check_sec)
        pw = curves["workers"]["pro"]["p50"][c_idx]
        mw = curves["workers"]["mothman"]["p50"][c_idx]
        if pw is not None and mw is not None and abs(mw - pw) >= 6.0:
            sign = "+" if mw > pw else ""
            callouts.append(
                f"Worker trajectory at {label_t}: Mothman p50={mw:.1f} vs Pro p50={pw:.1f} ({sign}{mw - pw:.1f} workers; Pro IQR {curves['workers']['pro']['p25'][c_idx]}..{curves['workers']['pro']['p75'][c_idx]})."
            )
        pa = curves["army_supply"]["pro"]["p50"][c_idx]
        ma = curves["army_supply"]["mothman"]["p50"][c_idx]
        if pa is not None and ma is not None and abs(ma - pa) >= 6.0:
            sign = "+" if ma > pa else ""
            callouts.append(
                f"Standing army supply at {label_t}: Mothman p50={ma:.1f} vs Pro p50={pa:.1f} ({sign}{ma - pa:.1f} supply)."
            )

    # Check unspent bank float at 6:00 or 8:00
    for check_sec, label_t in ((360, "6:00"), (480, "8:00")):
        c_idx = SCENARIO_T_SEC.index(check_sec)
        pu = curves["trade_or_unspent"]["pro"]["p50"][c_idx]
        mu_u = curves["trade_or_unspent"]["mothman"]["p50"][c_idx]
        if pu is not None and mu_u is not None and (mu_u - pu) >= 350.0:
            callouts.append(
                f"Unspent resource float at {label_t}: Mothman floats {mu_u:.0f} (M+G) vs Pro {pu:.0f} (+{mu_u - pu:.0f} unspent bank)."
            )
            break

    if not callouts:
        callouts.append(
            f"Mothman tracks within Pro interquartile trajectory bands across early/midgame checkpoints in {matchup} {scen_id}."
        )
    return callouts[:4]


def aggregate_scenario_bucket_curves(
    records: list[dict[str, Any]],
    *,
    sources_meta: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """
    Build the complete 9-matchup x 5-scenario stratified dataset with Pro `p25/p50/p75`
    (+ Empirical Bayes regularized bands), Mothman trajectories, Opponent trajectories,
    milestone timings, and per-scenario divergence callouts.
    """
    pros_all = [r for r in records if r["cohort"] == "pros"]
    moth_all = [r for r in records if r["cohort"] == "mothman"]
    opp_all = [r for r in records if r["cohort"] == "opponents"]

    # Precompute race+scenario and matchup-overall Pro bands for Empirical Bayes shrinkage
    race_scen_pro_bands: dict[tuple[str, str, str], dict[str, list[Any]]] = {}
    for rc in RACES:
        for sc in SCENARIO_IDS:
            sub = [r for r in pros_all if r["race"] == rc and r["scenario_bucket"] == sc]
            for m in SCENARIO_METRICS:
                prec = 2 if m == "trade_ratio" else 1
                race_scen_pro_bands[(rc, sc, m)] = _agg_cohort_series(sub, m, prec=prec)

    mu_overall_pro_bands: dict[tuple[str, str], dict[str, list[Any]]] = {}
    for mu in MATCHUPS:
        sub = [r for r in pros_all if r["matchup"] == mu]
        for m in SCENARIO_METRICS:
            prec = 2 if m == "trade_ratio" else 1
            mu_overall_pro_bands[(mu, m)] = _agg_cohort_series(sub, m, prec=prec)

    matchups_out: dict[str, Any] = {}
    for mu in MATCHUPS:
        our_race = {"P": "Protoss", "T": "Terran", "Z": "Zerg"}[mu[0]]
        enemy_race = {"P": "Protoss", "T": "Terran", "Z": "Zerg"}[mu[2]]

        mu_pro = [r for r in pros_all if r["matchup"] == mu]
        mu_moth = [r for r in moth_all if r["matchup"] == mu]
        mu_opp = [r for r in opp_all if r["matchup"] == mu]

        overall_curves: dict[str, Any] = {}
        for m in SCENARIO_METRICS:
            prec = 2 if m == "trade_ratio" else 1
            overall_curves[m] = {
                "pro": mu_overall_pro_bands[(mu, m)],
                "mothman": _agg_cohort_series(mu_moth, m, prec=prec),
                "opponents": _agg_cohort_series(mu_opp, m, prec=prec),
            }

        buckets_list: list[dict[str, Any]] = []
        buckets_by_id: dict[str, Any] = {}

        for sc in SCENARIO_IDS:
            sc_pro = [r for r in mu_pro if r["scenario_bucket"] == sc]
            sc_moth = [r for r in mu_moth if r["scenario_bucket"] == sc]
            sc_opp = [r for r in mu_opp if r["scenario_bucket"] == sc]

            label, desc = MATCHUP_SCENARIO_META[mu][sc]

            curves_sc: dict[str, Any] = {}
            for m in SCENARIO_METRICS:
                prec = 2 if m == "trade_ratio" else 1
                emp_p = _agg_cohort_series(sc_pro, m, prec=prec)
                reg_p = _regularize_pro_band(
                    emp_p,
                    race_scen_pro_bands[(our_race, sc, m)],
                    mu_overall_pro_bands[(mu, m)],
                    prior_strength=3.0,
                    prec=prec,
                )
                curves_sc[m] = {
                    "pro": emp_p,
                    "pro_regularized": reg_p,
                    "mothman": _agg_cohort_series(sc_moth, m, prec=prec),
                    "opponents": _agg_cohort_series(sc_opp, m, prec=prec),
                }

            # Expansion & gas timing medians (empirical with fallback to race-scenario prior for regularized Racket constants)
            pro_nats = [r["nat_sec"] for r in sc_pro if r["nat_sec"] is not None]
            moth_nats = [r["nat_sec"] for r in sc_moth if r["nat_sec"] is not None]
            pro_3rds = [r["third_sec"] for r in sc_pro if r["third_sec"] is not None]
            moth_3rds = [r["third_sec"] for r in sc_moth if r["third_sec"] is not None]
            pro_g1s = [r["gas1_sec"] for r in sc_pro if r["gas1_sec"] is not None]
            pro_g2s = [r["gas2_sec"] for r in sc_pro if r["gas2_sec"] is not None]

            rs_pro = [r for r in pros_all if r["race"] == our_race and r["scenario_bucket"] == sc]
            rs_nats = [r["nat_sec"] for r in rs_pro if r["nat_sec"] is not None]
            rs_3rds = [r["third_sec"] for r in rs_pro if r["third_sec"] is not None]

            pro_nat_med = round(statistics.median(pro_nats), 1) if pro_nats else None
            moth_nat_med = round(statistics.median(moth_nats), 1) if moth_nats else None
            pro_3rd_med = round(statistics.median(pro_3rds), 1) if pro_3rds else None
            moth_3rd_med = round(statistics.median(moth_3rds), 1) if moth_3rds else None

            # Regularized scalar timings for Racket `PRO-SCENARIO-CURVES`
            default_nat = 240.0 if sc == "one-base-pressure-or-cheese" else (110.0 if our_race != "Zerg" else 53.0)
            default_3rd = (
                540.0
                if sc in ("one-base-pressure-or-cheese", "two-base-timing")
                else (300.0 if our_race != "Zerg" else 185.0)
            )
            reg_nat_sec = (
                pro_nat_med
                if pro_nat_med is not None and len(pro_nats) >= 2
                else (round(statistics.median(rs_nats), 1) if rs_nats else default_nat)
            )
            reg_3rd_sec = (
                pro_3rd_med
                if pro_3rd_med is not None and len(pro_3rds) >= 2
                else (round(statistics.median(rs_3rds), 1) if rs_3rds else default_3rd)
            )

            # Upgrade milestones per scenario
            upg_milestones: dict[str, dict[str, Any]] = {}
            for raw_u, racket_sym in KEY_UPGRADES_BY_RACE[our_race]:
                u_pro = [r["upgrades_sec"][raw_u] for r in sc_pro if raw_u in r["upgrades_sec"]]
                u_rs = [r["upgrades_sec"][raw_u] for r in rs_pro if raw_u in r["upgrades_sec"]]
                u_moth = [r["upgrades_sec"][raw_u] for r in sc_moth if raw_u in r["upgrades_sec"]]
                p_med = round(statistics.median(u_pro), 1) if u_pro else None
                rs_med = round(statistics.median(u_rs), 1) if u_rs else None
                m_med = round(statistics.median(u_moth), 1) if u_moth else None
                if p_med is not None or rs_med is not None:
                    upg_milestones[racket_sym] = {
                        "raw_upgrade": raw_u,
                        "pro_n": len(u_pro),
                        "pro_adopt_pct": round(100.0 * len(u_pro) / len(sc_pro), 1) if sc_pro else 0.0,
                        "pro_p50_sec": p_med,
                        "pro_regularized_sec": p_med if (p_med is not None and len(u_pro) >= 2) else rs_med,
                        "mothman_n": len(u_moth),
                        "mothman_p50_sec": m_med,
                    }

            callouts = _generate_divergence_callouts(
                mu, sc, sc_pro, sc_moth, curves_sc, pro_nat_med, moth_nat_med, pro_3rd_med, moth_3rd_med
            )

            b_entry = {
                "id": sc,
                "label": label,
                "short_label": SCENARIO_DEFAULT_LABELS[sc],
                "description": desc,
                "pro_n": len(sc_pro),
                "pro_share_pct": round(100.0 * len(sc_pro) / len(mu_pro), 1) if mu_pro else 0.0,
                "pro_winrate_pct": _winrate_pct(sc_pro),
                "mothman_n": len(sc_moth),
                "mothman_share_pct": round(100.0 * len(sc_moth) / len(mu_moth), 1) if mu_moth else 0.0,
                "mothman_winrate_pct": _winrate_pct(sc_moth),
                "opponent_n": len(sc_opp),
                "opponent_winrate_pct": _winrate_pct(sc_opp),
                "timings_sec": {
                    "pro_nat_p50": pro_nat_med,
                    "mothman_nat_p50": moth_nat_med,
                    "pro_third_p50": pro_3rd_med,
                    "mothman_third_p50": moth_3rd_med,
                    "pro_gas1_p50": round(statistics.median(pro_g1s), 1) if pro_g1s else None,
                    "pro_gas2_p50": round(statistics.median(pro_g2s), 1) if pro_g2s else None,
                    "expected_nat_sec": reg_nat_sec,
                    "expected_third_sec": reg_3rd_sec,
                },
                "upgrade_milestones": upg_milestones,
                "t_sec": SCENARIO_T_SEC,
                "curves": curves_sc,
                "divergence_callouts": callouts,
            }
            buckets_list.append(b_entry)
            buckets_by_id[sc] = b_entry

        matchups_out[mu] = {
            "matchup": mu,
            "our_race": our_race,
            "enemy_race": enemy_race,
            "pro_total_n": len(mu_pro),
            "pro_winrate_pct": _winrate_pct(mu_pro),
            "mothman_total_n": len(mu_moth),
            "mothman_winrate_pct": _winrate_pct(mu_moth),
            "opponent_total_n": len(mu_opp),
            "t_sec": SCENARIO_T_SEC,
            "overall_curves": overall_curves,
            "scenario_buckets": buckets_list,
            "scenarios_by_id": buckets_by_id,
        }

    return {
        "schema_version": 1,
        "generated_at": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "t_sec": SCENARIO_T_SEC,
        "t_labels": [f"{t // 60}:{t % 60:02d}" for t in SCENARIO_T_SEC],
        "scenario_ids": list(SCENARIO_IDS),
        "metrics": list(SCENARIO_METRICS),
        "corpus_summary": {
            "pro_perspectives": len(pros_all),
            "mothman_perspectives": len(moth_all),
            "opponent_perspectives": len(opp_all),
            "sources": sources_meta or {},
        },
        "matchups": matchups_out,
    }


def collect_mothman_replay_tasks(
    repo_root: Path = REPO_ROOT,
    arena_db: Path = DEFAULT_ARENA_DB,
    run_prefixes: tuple[str, ...] = (),
    min_dur_sec: float = 75.0,
) -> tuple[list[tuple[str, str, int | None, float]], dict[str, Any]]:
    """
    Collect deduplicated non-selfplay Mothman `.SC2Replay` paths from:
      1) Read-only `arena_replays.sqlite` (`?mode=ro`, zero write locks) when accessible, plus
      2) Repository replay directories (`replays/local_real_matches`, `data/aiarena_latest`,
         `replays/aiarena_matches`, `replays/*.SC2Replay`).
    """
    seen_sha: set[str] = set()
    tasks: list[tuple[str, str, int | None, float]] = []
    sqlite_rows_used = 0

    if arena_db.is_file():
        try:
            uri = arena_db.resolve().as_uri() + "?mode=ro"
            conn = sqlite3.connect(uri, uri=True)
            conn.row_factory = sqlite3.Row
            try:
                if run_prefixes:
                    clause = " AND (" + " OR ".join("run_id LIKE ?" for _ in run_prefixes) + ")"
                    params: list[Any] = [float(min_dur_sec)] + [f"%{p}%" for p in run_prefixes]
                else:
                    clause = ""
                    params = [float(min_dur_sec)]
                rows = conn.execute(
                    f"""
                    SELECT replay_path, replay_sha256, our_player_id
                    FROM matches
                    WHERE COALESCE(is_selfplay, 0) = 0
                      AND COALESCE(duration_sec, 0) >= ?
                      {clause}
                    ORDER BY replay_mtime DESC
                    """,
                    params,
                ).fetchall()
            finally:
                conn.close()

            for r in rows:
                rp = str(r["replay_path"] or "")
                if rp and os.path.isfile(rp):
                    sha = str(r["replay_sha256"] or "") or hashlib.sha256(open(rp, "rb").read()).hexdigest()
                    if sha not in seen_sha:
                        seen_sha.add(sha)
                        pid = int(r["our_player_id"]) if r["our_player_id"] in (1, 2) else None
                        tasks.append((rp, "arena", pid, min_dur_sec))
                        sqlite_rows_used += 1
        except Exception:
            pass

    repo_dirs = [
        repo_root / "replays" / "local_real_matches",
        repo_root / "data" / "aiarena_latest",
        repo_root / "replays" / "aiarena_matches",
        repo_root / "replays",
    ]
    repo_files_used = 0
    for d in repo_dirs:
        if not d.is_dir():
            continue
        it = d.glob("*.SC2Replay") if d.name == "replays" else d.rglob("*.SC2Replay")
        for rp_p in sorted(it):
            if "/pro_corpus/" in str(rp_p):
                continue
            try:
                sha = hashlib.sha256(rp_p.read_bytes()).hexdigest()
            except Exception:
                continue
            if sha not in seen_sha:
                seen_sha.add(sha)
                tasks.append((str(rp_p), "arena", None, min_dur_sec))
                repo_files_used += 1

    meta = {
        "arena_sqlite_checked": str(arena_db),
        "arena_sqlite_accessible": arena_db.is_file(),
        "arena_sqlite_replays": sqlite_rows_used,
        "repo_replays_deduped": repo_files_used,
    }
    return tasks, meta


def mine_scenario_bucket_corpus(
    *,
    pro_dir: Path = DEFAULT_PRO_DIR,
    repo_root: Path = REPO_ROOT,
    arena_db: Path = DEFAULT_ARENA_DB,
    min_dur_sec: float = 75.0,
    jobs: int = 8,
) -> dict[str, Any]:
    pro_replays = sorted(pro_dir.glob("*.SC2Replay")) if pro_dir.is_dir() else []
    pro_tasks = [(str(rp), "pro", None, min_dur_sec) for rp in pro_replays]
    moth_tasks, moth_meta = collect_mothman_replay_tasks(
        repo_root=repo_root, arena_db=arena_db, min_dur_sec=min_dur_sec
    )

    all_tasks = pro_tasks + moth_tasks
    records: list[dict[str, Any]] = []
    if all_tasks:
        with concurrent.futures.ProcessPoolExecutor(max_workers=max(1, jobs)) as ex:
            for batch in ex.map(parse_replay_scenario_trajectories, all_tasks, chunksize=16):
                if batch:
                    records.extend(batch)

    # Attach latest Loop 89C dashboard_state rollup metadata when present for reference
    dash_path = repo_root / "scratch" / "dashboard_state.json"
    latest_eval_ref: dict[str, Any] = {}
    if dash_path.is_file():
        try:
            ds = json.loads(dash_path.read_text(encoding="utf-8"))
            cvp = ds.get("curves_vs_pro") or {}
            if isinstance(cvp, dict) and cvp.get("run_id"):
                latest_eval_ref = {
                    "latest_arena_run_id": cvp.get("run_id"),
                    "latest_arena_cohorts": cvp.get("cohorts"),
                }
        except Exception:
            pass

    sources_meta = {
        "pro_corpus_dir": str(pro_dir),
        "pro_files_scanned": len(pro_replays),
        **moth_meta,
        **latest_eval_ref,
    }
    return aggregate_scenario_bucket_curves(records, sources_meta=sources_meta)


def main() -> int:
    ap = argparse.ArgumentParser(description="Mine strategy-bucketed Pro & Mothman trajectory curves.")
    ap.add_argument("--pro-dir", type=Path, default=DEFAULT_PRO_DIR)
    ap.add_argument("--arena-db", type=Path, default=DEFAULT_ARENA_DB)
    ap.add_argument("--min-dur-sec", type=float, default=75.0)
    ap.add_argument("--jobs", type=int, default=max(1, (os.cpu_count() or 4)))
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT_SCENARIO_JSON)
    args = ap.parse_args()

    out_data = mine_scenario_bucket_corpus(
        pro_dir=args.pro_dir,
        repo_root=REPO_ROOT,
        arena_db=args.arena_db,
        min_dur_sec=args.min_dur_sec,
        jobs=args.jobs,
    )
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(out_data, indent=2), encoding="utf-8")

    cs = out_data["corpus_summary"]
    print(
        f"[sc2_scenario_buckets] Wrote {args.out} | "
        f"pro={cs['pro_perspectives']} mothman={cs['mothman_perspectives']} opponents={cs['opponent_perspectives']}"
    )
    for mu in MATCHUPS:
        m = out_data["matchups"][mu]
        parts = [f"{b['id']}:{b['pro_n']}P/{b['mothman_n']}M" for b in m["scenario_buckets"]]
        print(f"  {mu} (P={m['pro_total_n']}, M={m['mothman_total_n']}): " + " | ".join(parts))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
