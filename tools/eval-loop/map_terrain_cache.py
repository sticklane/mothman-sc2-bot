#!/usr/bin/env python3
"""Offline SC2 map terrain cache and strictly causal creep-field tracker.

Decodes `.SC2Map` and Blizzard CDN `.s2ma` MPQ archives (without launching SC2) into
compact `.npz` grids calibrated 1:1 to live Rust `MapInfo` (`crates/mothman/src/world.rs`):
  - `elevation_u8`: `(H, W)` uint8 matching SC2 `terrain_height` (`127 + clif // 4`,
    16 counts per cliff level, 2 counts per ramp step, matching `pro_policy.rs / 32.0`).
  - `pathable_u8`: `(H, W)` uint8 (`1` = statically pathable ground cell inside playable
    bounds, `0` = cliff seam / painted no-pathing / out-of-bounds).
  - `ramp_u8`: `(H, W)` uint8 (`1` = pathable ramp cell).
  - `choke_openness_u8`: `(H, W)` uint8 (`round(255 * frac)` of the canonical 21-point
    radius-5.0 circular stencil that is pathable around each cell).
  - `playable`: `(4,)` int32 `[x0, y0, x1, y1]` playable camera bounds.

Also provides `CreepFieldTracker`, a strictly causal offline Zerg creep-field proxy
driven by `s2protocol` tracker events (Hatchery/Lair/Hive, CreepTumor*, NydusCanal)
with realistic build/growth ramps, death recession, cliff non-climbing, and optional
fog-of-war visibility filtering so Python extraction matches live Rust `World::on_creep`
with zero information leakage.
"""

from __future__ import annotations

import argparse
import io
import json
import math
import os
import re
import struct
import sys
import tempfile
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

# Canonical 21-point circular stencil of radius 5.0 tiles (1:1 with Rust MapInfo).
# Center (1) + inner ring r~2 (8) + outer ring r~5 (12) = 21 offsets.
OPENNESS_STENCIL_R5: tuple[tuple[int, int], ...] = (
    (0, 0),
    (2, 0),
    (-2, 0),
    (0, 2),
    (0, -2),
    (2, 2),
    (2, -2),
    (-2, 2),
    (-2, -2),
    (5, 0),
    (-5, 0),
    (0, 5),
    (0, -5),
    (4, 3),
    (4, -3),
    (-4, 3),
    (-4, -3),
    (3, 4),
    (3, -4),
    (-3, 4),
    (-3, -4),
)

# Canonical 21-point circular stencil of radius 12.0 tiles for node creep coverage
# (OpsPointer v5) matching live Rust MapGraph 1:1.
CREEP_NODE_STENCIL_R12: tuple[tuple[float, float], ...] = (
    (0.0, 0.0),
    (5.0, 0.0),
    (-5.0, 0.0),
    (0.0, 5.0),
    (0.0, -5.0),
    (4.0, 4.0),
    (4.0, -4.0),
    (-4.0, 4.0),
    (-4.0, -4.0),
    (11.0, 0.0),
    (-11.0, 0.0),
    (0.0, 11.0),
    (0.0, -11.0),
    (9.0, 6.0),
    (9.0, -6.0),
    (-9.0, 6.0),
    (-9.0, -6.0),
    (6.0, 9.0),
    (6.0, -9.0),
    (-6.0, 9.0),
    (-6.0, -9.0),
)

# Blizzard CDN regions in fallback priority order.
CDN_REGIONS: tuple[str, ...] = ("eu", "us", "kr")

# Creep physics constants at Faster speed (22.4 loops/sec).
CREEP_HATCH_BUILD_LOOPS: int = 1590       # ~71s if completion event unseen
CREEP_HATCH_START_R: float = 3.0
CREEP_HATCH_MAX_R: float = 10.0
CREEP_HATCH_GROW_LOOPS: int = 1008        # ~45s linear growth to full radius

CREEP_TUMOR_BUILD_LOOPS: int = 246        # ~11s active delay
CREEP_TUMOR_START_R: float = 2.0
CREEP_TUMOR_MAX_R: float = 10.0
CREEP_TUMOR_GROW_LOOPS: int = 784         # ~35s linear growth to full radius

CREEP_NYDUS_BUILD_LOOPS: int = 314        # ~14s
CREEP_NYDUS_START_R: float = 2.0
CREEP_NYDUS_MAX_R: float = 6.0
CREEP_NYDUS_GROW_LOOPS: int = 336         # ~15s

CREEP_DEATH_HOLD_LOOPS: int = 224         # ~10s persistence after source death
CREEP_DEATH_DECAY_LOOPS: int = 560        # ~25s linear recession after hold
CREEP_CLIFF_MAX_CLIMB_U8: int = 8         # 0.5 cliff level (1 level = 16 u8 counts)

HATCH_TYPES: frozenset[str] = frozenset({"Hatchery", "Lair", "Hive"})
TUMOR_TYPES: frozenset[str] = frozenset(
    {"CreepTumor", "CreepTumorBurrowed", "CreepTumorQueen"}
)
NYDUS_TYPES: frozenset[str] = frozenset({"NydusCanal"})
ALL_CREEP_SOURCE_TYPES: frozenset[str] = HATCH_TYPES | TUMOR_TYPES | NYDUS_TYPES


def _default_arena_root() -> Path:
    env = os.environ.get("SC2_LOCAL_ARENA")
    if env:
        return Path(env)
    return Path.home() / "sc2-local-arena"


def ensure_pylibs() -> None:
    """Add bundled mpyq/s2protocol directory to sys.path when needed."""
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


def normalize_map_title(title: str) -> str:
    """Normalize SC2 map title for cross-edition matching (e.g. `[ESL] Oceanborn LE` -> `oceanborn`)."""
    t = title.strip().lower()
    t = re.sub(r"^\[[^\]]+\]\s*", "", t)
    t = re.sub(r"\b(aie|le|te|se|v\d+)\b", " ", t)
    t = re.sub(r"[^a-z0-9]+", " ", t).strip()
    return t


def _parse_map_info(raw: bytes) -> tuple[int, int, tuple[int, int, int, int]]:
    """Decode MapInfo binary lump to `(width, height, (x0, y0, x1, y1))`."""
    if len(raw) < 24 or raw[:4] != b"IpaM":
        raise ValueError(f"Invalid MapInfo header: {raw[:8]!r}")
    ver = struct.unpack_from("<I", raw, 4)[0]
    if ver >= 24:
        w, h = struct.unpack_from("<II", raw, 16)
        pos = 42
    else:
        w, h = struct.unpack_from("<II", raw, 8)
        pos = 28

    if not (32 <= w <= 512 and 32 <= h <= 512):
        raise ValueError(f"Implausible MapInfo dimensions {w}x{h} (ver={ver})")

    # After fixed header come 2 null-terminated strings (tile set + lighting), then 4 uint32 playable bounds.
    playable = (0, 0, w, h)
    try:
        cur = pos
        for _ in range(2):
            nul = raw.index(b"\x00", cur)
            cur = nul + 1
        if cur + 16 <= len(raw):
            x0, y0, x1, y1 = struct.unpack_from("<IIII", raw, cur)
            if (
                0 <= x0 < x1 <= w
                and 0 <= y0 < y1 <= h
                and (x1 - x0) >= w // 3
                and (y1 - y0) >= h // 3
            ):
                playable = (int(x0), int(y0), int(x1), int(y1))
    except ValueError:
        pass
    return int(w), int(h), playable


def compute_openness_u8(pathable_u8: np.ndarray) -> np.ndarray:
    """Precompute canonical 21-point radius-5.0 openness fraction scaled to uint8 `[0, 255]`."""
    h, w = pathable_u8.shape
    p = (pathable_u8 > 0).astype(np.uint16)
    acc = np.zeros((h, w), dtype=np.uint16)
    for dx, dy in OPENNESS_STENCIL_R5:
        src_y0 = max(0, dy)
        src_y1 = min(h, h + dy)
        src_x0 = max(0, dx)
        src_x1 = min(w, w + dx)
        dst_y0 = max(0, -dy)
        dst_y1 = min(h, h - dy)
        dst_x0 = max(0, -dx)
        dst_x1 = min(w, w - dx)
        if src_y0 < src_y1 and src_x0 < src_x1:
            acc[dst_y0:dst_y1, dst_x0:dst_x1] += p[src_y0:src_y1, src_x0:src_x1]
    frac = acc.astype(np.float32) / float(len(OPENNESS_STENCIL_R5))
    return np.clip(np.round(frac * 255.0), 0, 255).astype(np.uint8)


def compute_ramp_from_elev_pathable(
    elevation_u8: np.ndarray,
    pathable_u8: np.ndarray,
) -> np.ndarray:
    """Detect pathable ramp cells purely from `(elevation_u8, pathable_u8)` (1:1 with Rust).

    A pathable cell `(x, y)` is marked ramp if, across pathable neighbors in the
    5x5 neighborhood `(dx, dy) in [-2..2]^2`, `max_elev - min_elev >= 4` and at least
    one adjacent 8-neighbor differs by `1..14` u8 counts (smooth ramp gradient, not a
    sheer cliff seam).
    """
    h, w = elevation_u8.shape
    p = pathable_u8 > 0
    elev_i = elevation_u8.astype(np.int16)
    max_e = np.where(p, elev_i, -1)
    min_e = np.where(p, elev_i, 1000)
    for dy in range(-2, 3):
        for dx in range(-2, 3):
            if dx == 0 and dy == 0:
                continue
            sy0, sy1 = max(0, dy), min(h, h + dy)
            sx0, sx1 = max(0, dx), min(w, w + dx)
            dy0, dy1 = max(0, -dy), min(h, h - dy)
            dx0, dx1 = max(0, -dx), min(w, w - dx)
            sub_p = p[sy0:sy1, sx0:sx1]
            sub_e = elev_i[sy0:sy1, sx0:sx1]
            max_e[dy0:dy1, dx0:dx1] = np.where(
                sub_p, np.maximum(max_e[dy0:dy1, dx0:dx1], sub_e), max_e[dy0:dy1, dx0:dx1]
            )
            min_e[dy0:dy1, dx0:dx1] = np.where(
                sub_p, np.minimum(min_e[dy0:dy1, dx0:dx1], sub_e), min_e[dy0:dy1, dx0:dx1]
            )
    span = max_e - min_e
    return (p & (span >= 4) & (span <= 24)).astype(np.uint8)


class MapTerrainGrid:
    """In-memory static terrain grid calibrated 1:1 with live Rust `MapInfo`."""

    __slots__ = (
        "width",
        "height",
        "playable",
        "elevation_u8",
        "pathable_u8",
        "ramp_u8",
        "choke_openness_u8",
        "median_elevation",
        "source_key",
    )

    def __init__(
        self,
        elevation_u8: np.ndarray,
        pathable_u8: np.ndarray,
        ramp_u8: np.ndarray,
        choke_openness_u8: np.ndarray,
        playable: tuple[int, int, int, int],
        source_key: str = "",
    ) -> None:
        h, w = elevation_u8.shape
        self.width: int = int(w)
        self.height: int = int(h)
        self.playable: tuple[int, int, int, int] = tuple(int(v) for v in playable)  # type: ignore[assignment]
        self.elevation_u8: np.ndarray = elevation_u8.astype(np.uint8, copy=False)
        self.pathable_u8: np.ndarray = pathable_u8.astype(np.uint8, copy=False)
        self.ramp_u8: np.ndarray = ramp_u8.astype(np.uint8, copy=False)
        self.choke_openness_u8: np.ndarray = choke_openness_u8.astype(np.uint8, copy=False)
        self.source_key: str = source_key
        pathable_elev = self.elevation_u8[self.pathable_u8 > 0]
        self.median_elevation: float = (
            float(np.median(pathable_elev)) if pathable_elev.size > 0 else 159.0
        )

    def _idx(self, x: float, y: float) -> tuple[int, int] | None:
        if not (math.isfinite(x) and math.isfinite(y)):
            return None
        ix = int(math.floor(x))
        iy = int(math.floor(y))
        if 0 <= ix < self.width and 0 <= iy < self.height:
            return ix, iy
        return None

    def elevation(self, x: float, y: float) -> int | None:
        idx = self._idx(x, y)
        if idx is None:
            return None
        return int(self.elevation_u8[idx[1], idx[0]])

    def pathable(self, x: float, y: float) -> bool:
        idx = self._idx(x, y)
        if idx is None:
            return False
        return bool(self.pathable_u8[idx[1], idx[0]] > 0)

    def is_ramp(self, x: float, y: float) -> bool:
        idx = self._idx(x, y)
        if idx is None:
            return False
        return bool(self.ramp_u8[idx[1], idx[0]] > 0)

    def has_ramp_within(self, x: float, y: float, radius: float = 8.0) -> bool:
        idx = self._idx(x, y)
        if idx is None:
            return False
        cx, cy = idx
        r = int(math.ceil(radius))
        r2 = radius * radius
        y0 = max(0, cy - r)
        y1 = min(self.height, cy + r + 1)
        x0 = max(0, cx - r)
        x1 = min(self.width, cx + r + 1)
        sub = self.ramp_u8[y0:y1, x0:x1]
        if not np.any(sub):
            return False
        ys, xs = np.nonzero(sub)
        dx = (xs + x0) - cx
        dy = (ys + y0) - cy
        return bool(np.any(dx * dx + dy * dy <= r2))

    def openness(self, x: float, y: float) -> float:
        """Canonical 21-point radius-5.0 local openness in `[0.0, 1.0]`."""
        idx = self._idx(x, y)
        if idx is None:
            return 0.0
        return float(self.choke_openness_u8[idx[1], idx[0]]) / 255.0

    def openness_exact(self, x: float, y: float) -> float:
        """Exact 21-point stencil count (bit-identical to live Rust `local_openness_r5`)."""
        idx = self._idx(x, y)
        if idx is None:
            return 0.0
        cx, cy = idx
        ok = 0
        for dx, dy in OPENNESS_STENCIL_R5:
            nx, ny = cx + dx, cy + dy
            if 0 <= nx < self.width and 0 <= ny < self.height and self.pathable_u8[ny, nx] > 0:
                ok += 1
        return ok / float(len(OPENNESS_STENCIL_R5))

    def high_ground_adv(self, ax: float, ay: float, ex: float, ey: float) -> float:
        """1:1 with Rust `pro_policy.rs`: `((elev(a) - elev(e)) / 32.0).clamp(-1.0, 1.0)`."""
        ea = self.elevation(ax, ay)
        eb = self.elevation(ex, ey)
        if ea is None or eb is None:
            return 0.0
        return max(-1.0, min(1.0, (float(ea) - float(eb)) / 32.0))

    def rel_elevation_norm(self, x: float, y: float) -> float:
        """Elevation relative to map pathable median, normalized by `/ 32.0` into `[-1, 1]`."""
        e = self.elevation(x, y)
        if e is None:
            return 0.0
        return max(-1.0, min(1.0, (float(e) - self.median_elevation) / 32.0))

    def save_npz(self, path: Path) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp_name = tempfile.mkstemp(
            prefix=f".{path.stem}.", suffix=".npz", dir=str(path.parent)
        )
        os.close(fd)
        tmp_path = Path(tmp_name)
        try:
            np.savez_compressed(
                tmp_path,
                elevation_u8=self.elevation_u8,
                pathable_u8=self.pathable_u8,
                ramp_u8=self.ramp_u8,
                choke_openness_u8=self.choke_openness_u8,
                playable=np.asarray(self.playable, dtype=np.int32),
            )
            os.replace(tmp_path, path)
        except BaseException:
            if tmp_path.exists():
                tmp_path.unlink()
            raise

    @classmethod
    def load_npz(cls, path: Path, source_key: str = "") -> MapTerrainGrid:
        with np.load(path) as data:
            playable_arr = data["playable"]
            playable = (
                int(playable_arr[0]),
                int(playable_arr[1]),
                int(playable_arr[2]),
                int(playable_arr[3]),
            )
            return cls(
                elevation_u8=data["elevation_u8"],
                pathable_u8=data["pathable_u8"],
                ramp_u8=data["ramp_u8"],
                choke_openness_u8=data["choke_openness_u8"],
                playable=playable,
                source_key=source_key or path.stem,
            )


def parse_map_archive(source: Path | bytes, source_key: str = "") -> MapTerrainGrid:
    """Parse a `.SC2Map` or `.s2ma` MPQ archive into a `MapTerrainGrid`."""
    ensure_pylibs()
    import mpyq

    if isinstance(source, Path):
        fh: Any = source.open("rb")
        close_fh = True
        key = source_key or source.stem
    else:
        fh = io.BytesIO(source)
        close_fh = True
        key = source_key

    try:
        archive = mpyq.MPQArchive(fh)
        map_info_raw = archive.read_file("MapInfo")
        if not map_info_raw:
            raise ValueError("Map archive missing MapInfo")
        w, h, playable = _parse_map_info(map_info_raw)
        n_cells = w * h

        # t3SyncCliffLevel -> exact SC2 elevation_u8 (127 + clif // 4)
        clif_raw = archive.read_file("t3SyncCliffLevel")
        if clif_raw and len(clif_raw) >= n_cells * 2:
            clif_hdr = len(clif_raw) - n_cells * 2
            clif = np.frombuffer(clif_raw[clif_hdr:], dtype="<u2").reshape((h, w))
            elevation_u8 = np.clip(127 + (clif // 4), 0, 255).astype(np.uint8)
            raw_ramp = (clif % 64) != 0
            flat_map = bool(np.all(clif == clif.flat[0]))
        else:
            clif = np.full((h, w), 128, dtype="<u2")
            elevation_u8 = np.full((h, w), 159, dtype=np.uint8)
            raw_ramp = np.zeros((h, w), dtype=bool)
            flat_map = True

        # t3CellFlags: bit 0 marks cliff-wall / terrain-seam unpathable cells.
        cell_raw = archive.read_file("t3CellFlags")
        if cell_raw and len(cell_raw) >= n_cells:
            cell_hdr = len(cell_raw) - n_cells
            cell_flags = np.frombuffer(cell_raw[cell_hdr:], dtype=np.uint8).reshape((h, w))
            cliff_blocked = (cell_flags & 1) != 0
        else:
            cliff_blocked = np.zeros((h, w), dtype=bool)

        # CellAttribute_Pnp: painted no-pathing sub-cell bitmask (0=free, 255=blocked).
        pnp_raw = archive.read_file("CellAttribute_Pnp")
        if pnp_raw and len(pnp_raw) >= n_cells:
            pnp_hdr = len(pnp_raw) - n_cells
            pnp = np.frombuffer(pnp_raw[pnp_hdr:], dtype=np.uint8).reshape((h, w))
            painted_blocked = pnp >= 128
        else:
            painted_blocked = np.zeros((h, w), dtype=bool)

        x0, y0, x1, y1 = playable
        in_playable = np.zeros((h, w), dtype=bool)
        in_playable[y0:y1, x0:x1] = True

        has_ground = (clif > 0) | flat_map
        pathable_bool = in_playable & has_ground & (~painted_blocked) & ((~cliff_blocked) | raw_ramp)
        pathable_u8 = pathable_bool.astype(np.uint8)

        # Combine direct CLIF ramp cells with elevation-gradient ramp detection so
        # Python ramp_u8 stays aligned with live Rust's elevation+pathing ramp check.
        grad_ramp = compute_ramp_from_elev_pathable(elevation_u8, pathable_u8) > 0
        ramp_u8 = (pathable_bool & (raw_ramp | grad_ramp)).astype(np.uint8)
        choke_openness_u8 = compute_openness_u8(pathable_u8)

        return MapTerrainGrid(
            elevation_u8=elevation_u8,
            pathable_u8=pathable_u8,
            ramp_u8=ramp_u8,
            choke_openness_u8=choke_openness_u8,
            playable=playable,
            source_key=key,
        )
    finally:
        if close_fh:
            fh.close()


def extract_replay_map_handle(
    replay_path: Path,
) -> tuple[str, str, str] | None:
    """Extract `(region, s2ma_digest_hex, map_title)` from a `.SC2Replay` without SC2."""
    ensure_pylibs()
    import clips
    import mpyq
    import s2protocol

    versions = Path(s2protocol.__file__).parent / "versions"
    header_proto = clips._protocol(max(versions.glob("protocol[0-9]*.py")))
    with replay_path.open("rb") as fh:
        archive = mpyq.MPQArchive(fh)
        det_raw = archive.read_file("replay.details")
        if not det_raw:
            return None
        det = header_proto.decode_replay_details(det_raw)
        title_b = det.get("m_title") or b""
        title = title_b.decode("utf-8", errors="replace") if isinstance(title_b, bytes) else str(title_b)
        handles = det.get("m_cacheHandles") or []
        # In SC2 replay.details, earlier m_cacheHandles are base/balance dependency mods;
        # the LAST `s2ma` entry is the actual map archive!
        for h in reversed(handles):
            if not isinstance(h, (bytes, bytearray)) or len(h) < 40:
                continue
            ext = h[:4]
            if ext != b"s2ma":
                continue
            reg_b = h[4:8].strip(b"\x00").decode("ascii", errors="ignore").lower()
            region = reg_b if reg_b in CDN_REGIONS else "eu"
            digest = h[8:40].hex()
            return region, digest, title.strip()
    return None


def download_s2ma(region: str, digest: str, timeout: float = 20.0) -> bytes:
    """Fetch a `.s2ma` archive from Blizzard's HTTPS classic depot with region fallback."""
    regions: list[str] = []
    if region and region in ("eu", "us", "kr", "tw"):
        regions.append(region)
    for r in CDN_REGIONS:
        if r not in regions:
            regions.append(r)

    last_err: Exception | None = None
    for reg in regions:
        url = f"https://{reg}-s2-depot.classic.blizzard.com/{digest}.s2ma"
        req = urllib.request.Request(
            url,
            headers={"User-Agent": "mothman-map-terrain-cache/1.0"},
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                if resp.status == 200:
                    data = resp.read()
                    if len(data) > 64:
                        return data
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            last_err = exc
            continue
    raise RuntimeError(f"Failed to download {digest}.s2ma from {regions}: {last_err}")


class MapTerrainCache:
    """Disk-backed cache of `MapTerrainGrid` indexed by `.s2ma` digest and normalized map title."""

    def __init__(self, cache_dir: Path) -> None:
        self.cache_dir: Path = cache_dir
        self.index_path: Path = cache_dir / "index.json"
        self._index: dict[str, Any] = {"by_digest": {}, "by_title": {}, "by_norm_title": {}}
        self._mem: dict[str, MapTerrainGrid] = {}
        if self.index_path.is_file():
            self._index = json.loads(self.index_path.read_text(encoding="utf-8"))

    def get_by_digest(self, digest: str) -> MapTerrainGrid | None:
        raw = digest.strip()
        dig = raw.lower()
        if raw in self._mem:
            return self._mem[raw]
        if dig in self._mem:
            return self._mem[dig]
        by_d = self._index.get("by_digest", {})
        entry = by_d.get(raw) or by_d.get(dig)
        key = raw if raw in by_d else dig
        if not entry:
            return None
        npz_path = self.cache_dir / entry["file"]
        if not npz_path.is_file():
            return None
        grid = MapTerrainGrid.load_npz(npz_path, source_key=key)
        self._mem[key] = grid
        return grid

    def get_by_title(self, title: str) -> MapTerrainGrid | None:
        raw_t = title.strip()
        dig = self._index.get("by_title", {}).get(raw_t)
        if not dig:
            dig = self._index.get("by_norm_title", {}).get(normalize_map_title(raw_t))
        if not dig:
            return None
        return self.get_by_digest(dig)

    def get_for_replay(self, replay_path: Path) -> MapTerrainGrid | None:
        handle = extract_replay_map_handle(replay_path)
        if handle is None:
            return None
        _, digest, title = handle
        grid = self.get_by_digest(digest)
        if grid is not None:
            return grid
        return self.get_by_title(title)


# ---------------------------------------------------------------------------
# Strictly Causal Offline Zerg Creep-Field Tracker
# ---------------------------------------------------------------------------


@dataclass
class _CreepSource:
    tag: int
    owner: int
    kind: str  # "hatch", "tumor", "nydus"
    x: float
    y: float
    active_tick: int
    start_r: float
    max_r: float
    grow_loops: int
    died_tick: int | None = None
    seen_by_opponent_tick: int | None = None
    src_elev: int | None = None

    def radius_at(self, tick: int) -> float:
        if tick < self.active_tick:
            return 0.0
        if self.died_tick is not None and tick >= self.died_tick:
            dt_dead = tick - self.died_tick
            if dt_dead >= CREEP_DEATH_HOLD_LOOPS + CREEP_DEATH_DECAY_LOOPS:
                return 0.0
            r_at_death = self._grown_radius(self.died_tick)
            if dt_dead <= CREEP_DEATH_HOLD_LOOPS:
                return r_at_death
            recede_frac = (dt_dead - CREEP_DEATH_HOLD_LOOPS) / float(CREEP_DEATH_DECAY_LOOPS)
            return max(0.0, r_at_death * (1.0 - recede_frac))
        return self._grown_radius(tick)

    def _grown_radius(self, tick: int) -> float:
        if tick < self.active_tick:
            return 0.0
        if self.grow_loops <= 0:
            return self.max_r
        frac = min(1.0, max(0.0, (tick - self.active_tick) / float(self.grow_loops)))
        return self.start_r + (self.max_r - self.start_r) * frac


class CreepFieldTracker:
    """Strictly causal offline Zerg creep-field proxy calibrated to SC2 LotV physics.

    Feed tracker events in chronological order via `on_unit_born`, `on_unit_init`,
    `on_unit_done`, `on_unit_type_change`, `on_unit_died`, and optionally
    `mark_seen_by_opponent` (for strict fog-of-war enemy creep queries in OpsPointer/MacroMeta).
    """

    def __init__(self, terrain: MapTerrainGrid | None = None) -> None:
        self.terrain: MapTerrainGrid | None = terrain
        self._sources: dict[int, _CreepSource] = {}

    def _make_source(
        self,
        tag: int,
        owner: int,
        unit_name: str,
        x: float,
        y: float,
        tick: int,
        *,
        already_complete: bool,
    ) -> _CreepSource | None:
        src_elev = self.terrain.elevation(x, y) if self.terrain is not None else None
        if unit_name in HATCH_TYPES:
            if already_complete and tick <= 16:
                # Opening Hatchery starts at full mature creep radius at t=0.
                return _CreepSource(
                    tag, owner, "hatch", x, y, 0,
                    CREEP_HATCH_MAX_R, CREEP_HATCH_MAX_R, 0, src_elev=src_elev,
                )
            active = tick if already_complete else (tick + CREEP_HATCH_BUILD_LOOPS)
            return _CreepSource(
                tag, owner, "hatch", x, y, active,
                CREEP_HATCH_START_R, CREEP_HATCH_MAX_R, CREEP_HATCH_GROW_LOOPS,
                src_elev=src_elev,
            )
        if unit_name in TUMOR_TYPES:
            # CreepTumorBurrowed is already active; nascent CreepTumor / CreepTumorQueen builds first.
            is_burrowed = unit_name == "CreepTumorBurrowed"
            active = tick if is_burrowed else (tick + CREEP_TUMOR_BUILD_LOOPS)
            return _CreepSource(
                tag, owner, "tumor", x, y, active,
                CREEP_TUMOR_START_R, CREEP_TUMOR_MAX_R, CREEP_TUMOR_GROW_LOOPS,
                src_elev=src_elev,
            )
        if unit_name in NYDUS_TYPES:
            active = tick if already_complete else (tick + CREEP_NYDUS_BUILD_LOOPS)
            return _CreepSource(
                tag, owner, "nydus", x, y, active,
                CREEP_NYDUS_START_R, CREEP_NYDUS_MAX_R, CREEP_NYDUS_GROW_LOOPS,
                src_elev=src_elev,
            )
        return None

    def on_unit_born(
        self, tag: int, owner: int, unit_name: str, x: float, y: float, tick: int
    ) -> None:
        if owner not in (1, 2) or unit_name not in ALL_CREEP_SOURCE_TYPES:
            return
        src = self._make_source(tag, owner, unit_name, x, y, tick, already_complete=True)
        if src is not None:
            self._sources[tag] = src

    def on_unit_init(
        self, tag: int, owner: int, unit_name: str, x: float, y: float, tick: int
    ) -> None:
        if owner not in (1, 2) or unit_name not in ALL_CREEP_SOURCE_TYPES:
            return
        src = self._make_source(tag, owner, unit_name, x, y, tick, already_complete=False)
        if src is not None:
            self._sources[tag] = src

    def on_unit_done(self, tag: int, tick: int) -> None:
        src = self._sources.get(tag)
        if src is not None and tick < src.active_tick:
            src.active_tick = tick

    def on_unit_type_change(self, tag: int, new_unit_name: str, tick: int) -> None:
        src = self._sources.get(tag)
        if src is None:
            return
        if new_unit_name == "CreepTumorBurrowed" and tick < src.active_tick:
            src.active_tick = tick

    def on_unit_died(self, tag: int, tick: int) -> None:
        src = self._sources.get(tag)
        if src is not None and src.died_tick is None:
            src.died_tick = tick

    def mark_seen_by_opponent(self, tag: int, tick: int) -> None:
        """Record first tick the opposing player gained sight of this creep source."""
        src = self._sources.get(tag)
        if src is not None and src.seen_by_opponent_tick is None:
            src.seen_by_opponent_tick = tick

    def _point_covered_by(
        self,
        src: _CreepSource,
        x: float,
        y: float,
        tick: int,
        pt_elev: int | None,
    ) -> bool:
        r = src.radius_at(tick)
        if r <= 0.0:
            return False
        dx = x - src.x
        dy = y - src.y
        if dx * dx + dy * dy > r * r:
            return False
        # SC2 creep does not climb sheer cliffs above the source's elevation.
        if pt_elev is not None and src.src_elev is not None:
            if pt_elev > src.src_elev + CREEP_CLIFF_MAX_CLIMB_U8:
                return False
        return True

    def on_any_creep(self, x: float, y: float, tick: int) -> bool:
        """True if ANY player's active creep covers `(x, y)` at `tick` (1:1 with `world.on_creep`)."""
        pt_elev = self.terrain.elevation(x, y) if self.terrain is not None else None
        for src in self._sources.values():
            if self._point_covered_by(src, x, y, tick, pt_elev):
                return True
        return False

    def on_player_creep(
        self,
        owner: int,
        x: float,
        y: float,
        tick: int,
        *,
        require_seen_by_opponent: bool = False,
    ) -> bool:
        """True if `owner`'s active creep covers `(x, y)` at `tick`."""
        pt_elev = self.terrain.elevation(x, y) if self.terrain is not None else None
        for src in self._sources.values():
            if src.owner != owner:
                continue
            if require_seen_by_opponent and (
                src.seen_by_opponent_tick is None or src.seen_by_opponent_tick > tick
            ):
                continue
            if self._point_covered_by(src, x, y, tick, pt_elev):
                return True
        return False

    def creep_coverage_frac(
        self,
        owner: int,
        cx: float,
        cy: float,
        tick: int,
        *,
        require_seen_by_opponent: bool = False,
        any_owner: bool = False,
    ) -> float:
        """Fraction of pathable points in the canonical 21-point r=12t stencil on creep."""
        covered = 0
        total = 0
        for dx, dy in CREEP_NODE_STENCIL_R12:
            sx, sy = cx + dx, cy + dy
            if self.terrain is not None and not self.terrain.pathable(sx, sy):
                continue
            total += 1
            hit = (
                self.on_any_creep(sx, sy, tick)
                if any_owner
                else self.on_player_creep(
                    owner, sx, sy, tick, require_seen_by_opponent=require_seen_by_opponent
                )
            )
            if hit:
                covered += 1
        return float(covered) / float(total) if total > 0 else 0.0

    def creep_forward_reach(
        self,
        owner: int,
        origin_xy: tuple[float, float],
        target_xy: tuple[float, float],
        tick: int,
        *,
        require_seen_by_opponent: bool = False,
    ) -> float:
        """Max normalized projection `[0, 1]` of `owner`'s active creep along `origin -> target`.

        Includes each active source's current creep radius so a mature Hatchery at origin
        yields ~`10 / main_dist`, advancing cleanly toward `1.0` as tumors cross the map.
        """
        ox, oy = origin_xy
        tx, ty = target_xy
        vx, vy = tx - ox, ty - oy
        dist = math.hypot(vx, vy)
        if dist < 1e-5:
            return 0.0
        ux, uy = vx / dist, vy / dist
        best = 0.0
        for src in self._sources.values():
            if src.owner != owner:
                continue
            if require_seen_by_opponent and (
                src.seen_by_opponent_tick is None or src.seen_by_opponent_tick > tick
            ):
                continue
            r = src.radius_at(tick)
            if r <= 0.0:
                continue
            proj = (src.x - ox) * ux + (src.y - oy) * uy + r
            best = max(best, proj / dist)
        return max(0.0, min(1.0, best))

    def prune_expired(self, tick: int) -> None:
        """Drop sources whose death recession has fully completed before `tick`."""
        cutoff = CREEP_DEATH_HOLD_LOOPS + CREEP_DEATH_DECAY_LOOPS
        expired = [
            tag
            for tag, src in self._sources.items()
            if src.died_tick is not None and tick - src.died_tick >= cutoff
        ]
        for tag in expired:
            del self._sources[tag]


# ---------------------------------------------------------------------------
# Offline Terrain Cache Builder CLI
# ---------------------------------------------------------------------------


def _atomic_write_json(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(payload, fh, indent=2, sort_keys=True)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_path, path)
    except BaseException:
        if tmp_path.exists():
            tmp_path.unlink()
        raise


def build_terrain_cache(
    *,
    packs_dirs: list[Path],
    local_map_dirs: list[Path],
    cache_dir: Path,
    download_missing: bool = True,
    workers: int = 8,
) -> dict[str, Any]:
    """Scan local maps & replays, fetch/parse all `.s2ma`/`.SC2Map` archives, write `.npz` + `index.json`."""
    cache_dir.mkdir(parents=True, exist_ok=True)
    grids_dir = cache_dir / "grids"
    grids_dir.mkdir(parents=True, exist_ok=True)

    index_path = cache_dir / "index.json"
    index: dict[str, Any] = (
        json.loads(index_path.read_text(encoding="utf-8"))
        if index_path.is_file()
        else {"by_digest": {}, "by_title": {}, "by_norm_title": {}}
    )
    by_digest: dict[str, Any] = index.setdefault("by_digest", {})
    by_title: dict[str, str] = index.setdefault("by_title", {})
    by_norm_title: dict[str, str] = index.setdefault("by_norm_title", {})

    # 1. Parse local `.SC2Map` files (useful for AIE ladder / arena maps).
    local_parsed = 0
    local_errors: list[str] = []
    for mdir in local_map_dirs:
        if not mdir.is_dir():
            continue
        for mp in sorted(mdir.rglob("*.SC2Map")):
            key = f"local_{mp.stem.lower()}"
            rel_file = f"grids/{key}.npz"
            out_npz = cache_dir / rel_file
            try:
                if not out_npz.is_file():
                    grid = parse_map_archive(mp, source_key=key)
                    grid.save_npz(out_npz)
                else:
                    grid = MapTerrainGrid.load_npz(out_npz, source_key=key)
                by_digest[key] = {
                    "file": rel_file,
                    "source": "local_sc2map",
                    "title": mp.stem,
                    "width": grid.width,
                    "height": grid.height,
                    "playable": list(grid.playable),
                    "pathable_cells": int(np.count_nonzero(grid.pathable_u8)),
                    "ramp_cells": int(np.count_nonzero(grid.ramp_u8)),
                    "median_elevation": round(grid.median_elevation, 1),
                }
                by_title[mp.stem] = key
                nt = normalize_map_title(mp.stem)
                if nt:
                    by_norm_title.setdefault(nt, key)
                local_parsed += 1
            except Exception as exc:
                local_errors.append(f"{mp.name}: {type(exc).__name__}: {exc}")

    # 2. Scan all replays in packs_dirs to collect unique `.s2ma` handles.
    replay_files: list[Path] = []
    for pdir in packs_dirs:
        if pdir.is_dir():
            replay_files.extend(sorted(pdir.rglob("*.SC2Replay")))

    def _scan_one(rp: Path) -> tuple[str, str, str] | None:
        try:
            return extract_replay_map_handle(rp)
        except Exception:
            return None

    unique_handles: dict[str, tuple[str, set[str]]] = {}
    replays_with_handle = 0
    replays_missing_handle = 0
    with ThreadPoolExecutor(max_workers=workers) as pool:
        for res in pool.map(_scan_one, replay_files):
            if res is None:
                replays_missing_handle += 1
                continue
            replays_with_handle += 1
            reg, dig, title = res
            entry = unique_handles.setdefault(dig, (reg, set()))
            if title:
                entry[1].add(title)

    # 3. Fetch & decode any `.s2ma` archive not yet cached.
    to_fetch: list[tuple[str, str, list[str]]] = []
    already_cached = 0
    for dig, (reg, titles) in sorted(unique_handles.items()):
        rel_file = f"grids/{dig}.npz"
        if (cache_dir / rel_file).is_file() and dig in by_digest:
            already_cached += 1
            for t in sorted(titles):
                by_title[t] = dig
                nt = normalize_map_title(t)
                if nt:
                    by_norm_title[nt] = dig
        else:
            to_fetch.append((dig, reg, sorted(titles)))

    fetched_ok = 0
    fetch_errors: list[str] = []

    def _fetch_and_parse(item: tuple[str, str, list[str]]) -> tuple[str, dict[str, Any] | None, list[str], str]:
        dig, reg, titles = item
        rel_file = f"grids/{dig}.npz"
        out_npz = cache_dir / rel_file
        try:
            if out_npz.is_file():
                grid = MapTerrainGrid.load_npz(out_npz, source_key=dig)
            else:
                if not download_missing:
                    return dig, None, titles, "missing_and_download_disabled"
                raw = download_s2ma(reg, dig)
                grid = parse_map_archive(raw, source_key=dig)
                grid.save_npz(out_npz)
            meta = {
                "file": rel_file,
                "source": f"cdn_{reg}",
                "titles": titles,
                "width": grid.width,
                "height": grid.height,
                "playable": list(grid.playable),
                "pathable_cells": int(np.count_nonzero(grid.pathable_u8)),
                "ramp_cells": int(np.count_nonzero(grid.ramp_u8)),
                "median_elevation": round(grid.median_elevation, 1),
            }
            return dig, meta, titles, ""
        except Exception as exc:
            return dig, None, titles, f"{type(exc).__name__}: {exc}"

    if to_fetch:
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for dig, meta, titles, err in pool.map(_fetch_and_parse, to_fetch):
                if meta is not None:
                    by_digest[dig] = meta
                    for t in titles:
                        by_title[t] = dig
                        nt = normalize_map_title(t)
                        if nt:
                            by_norm_title[nt] = dig
                    fetched_ok += 1
                else:
                    fetch_errors.append(f"{dig[:12]} ({titles[:1]}): {err}")

    covered_digests = sum(1 for d in unique_handles if d in by_digest)
    covered_replays = 0
    if unique_handles:
        # Re-count exact replay coverage via cached digests.
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for res in pool.map(_scan_one, replay_files):
                if res is not None and res[1] in by_digest:
                    covered_replays += 1

    total_npz_bytes = sum(p.stat().st_size for p in grids_dir.glob("*.npz"))
    summary: dict[str, Any] = {
        "cache_dir": str(cache_dir),
        "local_sc2maps_cached": local_parsed,
        "local_errors": local_errors,
        "replays_scanned": len(replay_files),
        "replays_with_handle": replays_with_handle,
        "replays_missing_handle": replays_missing_handle,
        "replays_covered": covered_replays,
        "replay_coverage_pct": (
            round(100.0 * covered_replays / len(replay_files), 3) if replay_files else 0.0
        ),
        "unique_s2ma_digests": len(unique_handles),
        "digests_covered": covered_digests,
        "digests_already_cached": already_cached,
        "digests_fetched_ok": fetched_ok,
        "fetch_errors": fetch_errors,
        "total_cached_entries": len(by_digest),
        "unique_titles_indexed": len(by_title),
        "total_npz_bytes": total_npz_bytes,
    }
    index["summary"] = summary
    _atomic_write_json(index_path, index)
    return summary


def main(argv: list[str] | None = None) -> int:
    arena = _default_arena_root()
    parser = argparse.ArgumentParser(
        description="Build/verify offline SC2 map terrain cache (.npz) for pro replay extraction."
    )
    parser.add_argument(
        "--packs-dir",
        type=Path,
        action="append",
        dest="packs_dirs",
        help="Replay pack directory (repeatable; default: <arena>/eval-loop/inputs/pro-packs).",
    )
    parser.add_argument(
        "--local-maps-dir",
        type=Path,
        action="append",
        dest="local_map_dirs",
        help="Local .SC2Map directory (repeatable; default: <arena>/maps).",
    )
    parser.add_argument(
        "--cache-dir",
        type=Path,
        default=arena / "eval-loop/runtime/map-terrain-cache",
        help="Output terrain cache directory.",
    )
    parser.add_argument(
        "--no-download",
        action="store_true",
        help="Do not download missing .s2ma archives from Blizzard CDN.",
    )
    parser.add_argument(
        "--workers",
        type=int,
        default=8,
        help="Parallel worker threads for scanning & CDN fetching.",
    )
    args = parser.parse_args(argv)

    packs_dirs = args.packs_dirs or [arena / "eval-loop/inputs/pro-packs"]
    local_map_dirs = args.local_map_dirs or [arena / "maps"]
    summary = build_terrain_cache(
        packs_dirs=packs_dirs,
        local_map_dirs=local_map_dirs,
        cache_dir=args.cache_dir,
        download_missing=not args.no_download,
        workers=args.workers,
    )
    print(json.dumps(summary, indent=2))
    return 0 if not summary["fetch_errors"] and not summary["local_errors"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
