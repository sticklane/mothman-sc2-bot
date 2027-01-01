"""Extract 2.5-second (56-loop) Spatial Operations Pointer dataset (`ops_pointer_v1.npz`).

Extracts leak-free fog-of-war-only MapGraph snapshots (<= 16 canonical nodes x 26 node
features + 12 global features) and causal multi-front pro-play supervision targets:
  - 6 per-node pointer tasks: main_push, flank_backstab, runby_target, rally_hub,
    defend_anchor, spot_target
  - 3-way reinforcement routing mode: stream, batch_hold, divert_home

Strictly gated by `splits.json` (`train` and `validation` ONLY), excludes all RESERVED
`expansion_contacts.json` origins, and refuses any HSC28 cohort/path replay.
"""

from __future__ import annotations

import argparse
import bisect
import json
import math
import os
import sys
from collections import defaultdict
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path
from typing import Any

import numpy as np

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import pro_macro_extract as PME
import map_terrain_cache as MTC

OPS_STEP_LOOPS: int = 56          # 2.5 seconds at Faster (22.4 loops/sec)
OPS_START_TICK: int = 2688        # >= 2:00 (v1/v2 backward-compatible start)
OPS_START_TICK_V3: int = 1344     # >= 1:00 (v3 early recon/harass/perimeter start)
OPS_LOOKAHEAD_20S: int = 448      # 20.0s causal pointer lookahead
OPS_LOOKAHEAD_15S: int = 336      # 15.0s reinforcement routing lookahead
OPS_RECENT_30S: int = 672         # 30.0s recently-attacked / mobile memory window
MAX_NODES: int = 16
MAX_BASE_NODES: int = 14
MAX_CHOKE_NODES: int = 2
MINERAL_CLUSTER_RADIUS: float = 14.0
MIN_CLUSTER_PATCHES: int = 4

NODE_FEATURE_NAMES: tuple[str, ...] = (
    # Node identity & geometry (6: 0..5)
    "node_type_own_base",
    "node_type_enemy_base",
    "node_type_neutral_exp",
    "node_type_watchtower_choke",
    "dist_to_own_main_norm",
    "dist_to_enemy_main_norm",
    # Own local presence (3: 6..8)
    "own_army_val_near",
    "own_worker_cnt_near",
    "own_static_def_val",
    # Partial-obs seen enemy local presence (3: 9..11)
    "seen_enemy_army_val_near",
    "seen_enemy_worker_cnt_near",
    "seen_enemy_static_def_val",
    # Proximity & scouting freshness (4: 12..15)
    "min_dist_own_army_to_node",
    "min_dist_seen_enemy_army_to_node",
    "time_since_scouted_norm",
    "recently_attacked_flag",
    # Operational affordances (4: 16..19)
    "is_forward_rally_cand",
    "remaining_minerals_frac",
    "runby_exposure_score",
    "flank_angle_score",
    # Split static defense & transit-tech coverage (6: 20..25)
    "own_ground_sustain_val",
    "own_aa_radar_val",
    "seen_enemy_ground_sustain_val",
    "seen_enemy_aa_radar_val",
    "own_transit_here_flag",
    "seen_enemy_transit_here_flag",
)
NODE_FEAT_DIM: int = len(NODE_FEATURE_NAMES)
assert NODE_FEAT_DIM == 26
NODE_FEATURE_NAMES_V2: tuple[str, ...] = (*NODE_FEATURE_NAMES, "remaining_gas_frac")
NODE_FEAT_DIM_V2: int = len(NODE_FEATURE_NAMES_V2)
assert NODE_FEAT_DIM_V2 == 27
NODE_FEATURE_NAMES_V3: tuple[str, ...] = (*NODE_FEATURE_NAMES_V2, "node_local_val_adv")
NODE_FEAT_DIM_V3: int = len(NODE_FEATURE_NAMES_V3)
assert NODE_FEAT_DIM_V3 == 28
NODE_FEATURE_NAMES_V4: tuple[str, ...] = (
    *NODE_FEATURE_NAMES_V3,
    "creep_or_vision_coverage_frac",
    "own_production_near_node_norm",
    "isolated_enemy_struct_flag",
    "prev_10s_own_army_centroid_dist_norm",
)
NODE_FEAT_DIM_V4: int = len(NODE_FEATURE_NAMES_V4)
assert NODE_FEAT_DIM_V4 == 32

NODE_FEATURE_NAMES_V5: tuple[str, ...] = (
    *NODE_FEATURE_NAMES_V4,
    "enemy_creep_coverage_frac",
    "node_elevation_rel_norm",
    "node_choke_openness",
    "node_has_ramp_access_flag",
    "seen_enemy_siege_val_near",
    "own_siege_val_near",
)
NODE_FEAT_DIM_V5: int = len(NODE_FEATURE_NAMES_V5)
assert NODE_FEAT_DIM_V5 == 38

SIEGE_ZONE_UNIT_TYPES: frozenset[str] = frozenset({
    "SiegeTank",
    "SiegeTankSieged",
    "Liberator",
    "LiberatorAG",
    "LurkerMP",
    "LurkerMPBurrowed",
    "Disruptor",
    "Colossus",
    "BroodLord",
    "SwarmHostMP",
    "SwarmHostBurrowedMP",
    "PlanetaryFortress",
})

EDGE_FEATURE_NAMES_V4: tuple[str, ...] = (
    "dist_ij_norm",
    "forward_delta_ij",
    "lateral_delta_ij",
    "same_half_flag",
    "neighbor_ring_flag",
    "flank_arc_score_ij",
)
EDGE_FEAT_DIM_V4: int = len(EDGE_FEATURE_NAMES_V4)
assert EDGE_FEAT_DIM_V4 == 6

CREEP_SOURCE_TYPES: frozenset[str] = frozenset({
    "CreepTumor",
    "CreepTumorBurrowed",
    "CreepTumorQueen",
    "Hatchery",
    "Lair",
    "Hive",
})

GLOBAL_FEATURE_NAMES: tuple[str, ...] = (
    "own_protoss",
    "own_terran",
    "own_zerg",
    "enemy_protoss",
    "enemy_terran",
    "enemy_zerg",
    "log_tick",
    "own_army_val_k",
    "seen_enemy_army_val_k",
    "army_val_adv",
    "home_threat_val_k",
    "supply_used_frac",
)
GLOBAL_FEAT_DIM: int = len(GLOBAL_FEATURE_NAMES)
assert GLOBAL_FEAT_DIM == 12
GLOBAL_FEATURE_NAMES_V2: tuple[str, ...] = (
    *GLOBAL_FEATURE_NAMES,
    "enemy_main_freshness",
    "mean_enemy_exp_freshness",
)
GLOBAL_FEAT_DIM_V2: int = len(GLOBAL_FEATURE_NAMES_V2)
assert GLOBAL_FEAT_DIM_V2 == 14
GLOBAL_FEATURE_NAMES_V3: tuple[str, ...] = (
    *GLOBAL_FEATURE_NAMES_V2,
    "own_bases_norm",
    "depleted_bases_frac",
    "enemy_race_known_flag",
    "phase_norm_main_staleness",
    "own_mobile_harass_frac",
    "own_siege_heavy_frac",
    "seen_enemy_mobile_harass_frac",
    "seen_enemy_siege_heavy_frac",
)
GLOBAL_FEAT_DIM_V3: int = len(GLOBAL_FEATURE_NAMES_V3)
assert GLOBAL_FEAT_DIM_V3 == 22
MATCHUP_CANONICAL_NAMES_V6: tuple[str, ...] = (
    "TvT",
    "TvP",
    "TvZ",
    "PvT",
    "PvP",
    "PvZ",
    "ZvT",
    "ZvP",
    "ZvZ",
)
GLOBAL_MATCHUP_NAMES_V6: tuple[str, ...] = (
    "matchup_tvt",
    "matchup_tvp",
    "matchup_tvz",
    "matchup_pvt",
    "matchup_pvp",
    "matchup_pvz",
    "matchup_zvt",
    "matchup_zvp",
    "matchup_zvz",
)
GLOBAL_FEATURE_NAMES_V6: tuple[str, ...] = (
    *GLOBAL_FEATURE_NAMES_V3,
    *GLOBAL_MATCHUP_NAMES_V6,
)
GLOBAL_FEAT_DIM_V6: int = len(GLOBAL_FEATURE_NAMES_V6)
assert GLOBAL_FEAT_DIM_V6 == 31


def append_ops_v6_matchup_global_features(gf_v5: np.ndarray) -> np.ndarray:
    """Deterministically append canonical 9-way matchup one-hot cols (22..30) to v5 global_feats [N,22]."""
    g = np.asarray(gf_v5, dtype=np.float32)
    if g.ndim != 2 or g.shape[1] != GLOBAL_FEAT_DIM_V3:
        raise ValueError(f"Expected v5 global_feats shape [N, 22], got {g.shape}")
    own_tpz = np.where(g[:, 1] > 0.5, 0, np.where(g[:, 0] > 0.5, 1, np.where(g[:, 2] > 0.5, 2, -1)))
    en_known = g[:, 16] > 0.5
    en_tpz = np.where(
        en_known & (g[:, 4] > 0.5),
        0,
        np.where(en_known & (g[:, 3] > 0.5), 1, np.where(en_known & (g[:, 5] > 0.5), 2, -1)),
    )
    mu_oh = np.zeros((len(g), 9), dtype=np.float32)
    valid = (own_tpz >= 0) & (en_tpz >= 0)
    if valid.any():
        mu_oh[valid, own_tpz[valid] * 3 + en_tpz[valid]] = 1.0
    return np.concatenate([g, mu_oh], axis=1)


def upgrade_ops_v5_to_v6_npz(
    v5_npz: Path,
    v6_npz: Path,
    *,
    v5_summary: Path | None = None,
    v6_summary: Path | None = None,
) -> dict[str, Any]:
    """Deterministically upgrade a verified zero-leakage v5 ops_pointer NPZ to v6 (G=31) with 0 leakage."""
    src_sum = v5_summary if v5_summary is not None else v5_npz.with_name(f"{v5_npz.stem}_summary.json")
    sdoc: dict[str, Any] = {}
    if src_sum.is_file():
        sdoc = json.loads(src_sum.read_text(encoding="utf-8"))
        la = sdoc.get("leakage_audit") or {}
        for k in ("test_origins", "reserved_origins", "hsc28_origins", "year_2026_plus", "blind_origins"):
            if int(la.get(k, 0)) != 0:
                raise ValueError(f"Refusing to upgrade leaked v5 ops dataset: {la}")
    raw = np.load(v5_npz, allow_pickle=False)
    save_kwargs = {k: raw[k] for k in raw.files}
    save_kwargs["global_feats"] = append_ops_v6_matchup_global_features(raw["global_feats"])
    save_kwargs["global_feature_names"] = np.asarray(GLOBAL_FEATURE_NAMES_V6)
    v6_npz.parent.mkdir(parents=True, exist_ok=True)
    np.savez_compressed(v6_npz, **save_kwargs)
    out_sum = dict(sdoc)
    out_sum["schema_version"] = 6
    out_sum["global_feat_dim"] = GLOBAL_FEAT_DIM_V6
    out_sum["matchup_canonical_names"] = list(MATCHUP_CANONICAL_NAMES_V6)
    out_sum["upgraded_from"] = str(v5_npz)
    out_sum["finite_check"] = bool(np.isfinite(save_kwargs["global_feats"]).all())
    dst_sum = v6_summary if v6_summary is not None else v6_npz.with_name(f"{v6_npz.stem}_summary.json")
    dst_sum.parent.mkdir(parents=True, exist_ok=True)
    dst_sum.write_text(json.dumps(out_sum, indent=2) + "\n", encoding="utf-8")
    return out_sum

MOBILE_HARASS_UNIT_TYPES: frozenset[str] = frozenset({
    "Zergling",
    "ZerglingBurrowed",
    "Baneling",
    "BanelingBurrowed",
    "Mutalisk",
    "Reaper",
    "Hellion",
    "HellionTank",
    "Cyclone",
    "Medivac",
    "Banshee",
    "Adept",
    "Oracle",
    "Phoenix",
    "WarpPrism",
    "WarpPrismPhasing",
    "DarkTemplar",
})
SIEGE_HEAVY_UNIT_TYPES: frozenset[str] = frozenset({
    "SiegeTank",
    "SiegeTankSieged",
    "Liberator",
    "LiberatorAG",
    "Thor",
    "ThorAP",
    "Colossus",
    "Immortal",
    "HighTemplar",
    "Disruptor",
    "LurkerMP",
    "LurkerMPBurrowed",
    "SwarmHostMP",
    "SwarmHostBurrowedMP",
    "BroodLord",
})

TASK_NAMES: tuple[str, ...] = (
    "main_push",
    "flank_backstab",
    "runby_target",
    "rally_hub",
    "defend_anchor",
    "spot_target",
)
NUM_TASKS: int = len(TASK_NAMES)
assert NUM_TASKS == 6
TASK_NAMES_V2: tuple[str, ...] = (
    *TASK_NAMES,
    "active_recon_target",
    "next_expand_or_anchor_target",
)
NUM_TASKS_V2: int = len(TASK_NAMES_V2)
assert NUM_TASKS_V2 == 8
OPS_LOOKAHEAD_60S: int = 1344
GEYSER_DEPLETE_LOOPS: float = 11200.0  # ~500s active mining lifetime per 2,250-gas geyser

REINFORCE_NAMES: tuple[str, ...] = (
    "stream",
    "batch_hold",
    "divert_home",
)
NUM_REINFORCE_MODES: int = len(REINFORCE_NAMES)
assert NUM_REINFORCE_MODES == 3

TRANSIT_NODE_TYPES: frozenset[str] = frozenset({
    "NydusCanal",
    "WarpPrism",
    "WarpPrismPhasing",
    "Medivac",
    "OverlordTransport",
})

SPOTTER_UNIT_TYPES: frozenset[str] = frozenset({
    "Zergling",
    "ZerglingBurrowed",
    "Overlord",
    "Overseer",
    "OverseerSiegeMode",
    "Changeling",
    "ChangelingZealot",
    "ChangelingZergling",
    "ChangelingZerglingWings",
    "ChangelingMarine",
    "ChangelingMarineShield",
    "Marine",
    "Reaper",
    "Hellion",
    "WidowMine",
    "WidowMineBurrowed",
    "SCV",
    "Probe",
    "Zealot",
    "Adept",
    "AdeptPhaseShift",
    "Stalker",
    "Observer",
    "ObserverSiegeMode",
    "Phoenix",
    "HallucinatedPhoenix",
    "Oracle",
    "OracleStasisTrap",
    "Raven",
})
DEEP_RECON_UNIT_TYPES: frozenset[str] = frozenset({
    "Observer",
    "ObserverSiegeMode",
    "Overseer",
    "OverseerSiegeMode",
    "Overlord",
    "Oracle",
    "Reaper",
    "Raven",
})
EXP_BLOCKER_UNIT_TYPES: frozenset[str] = frozenset({
    "ZerglingBurrowed",
    "WidowMineBurrowed",
    "OracleStasisTrap",
})


def _cluster_mineral_bases(
    minerals: list[tuple[int, float, float, int | None]],
) -> list[dict[str, Any]]:
    """Cluster neutral mineral patches into canonical expansion base sites."""
    clusters: list[list[tuple[int, float, float, int | None]]] = []
    r2 = MINERAL_CLUSTER_RADIUS * MINERAL_CLUSTER_RADIUS
    for item in minerals:
        _, mx, my, _ = item
        placed = False
        for cl in clusters:
            cx = cl[0][1]
            cy = cl[0][2]
            if (mx - cx) * (mx - cx) + (my - cy) * (my - cy) <= r2:
                cl.append(item)
                placed = True
                break
        if not placed:
            clusters.append([item])

    bases: list[dict[str, Any]] = []
    for cl in clusters:
        if len(cl) < MIN_CLUSTER_PATCHES:
            continue
        cx = sum(m[1] for m in cl) / len(cl)
        cy = sum(m[2] for m in cl) / len(cl)
        died_ticks = sorted(m[3] for m in cl if m[3] is not None)
        bases.append({
            "x": cx,
            "y": cy,
            "kind": "base",
            "mineral_total": len(cl),
            "mineral_died_ticks": died_ticks,
            "ever_occupied": False,
        })
    return bases


def build_canonical_map_nodes(
    bases: list[dict[str, Any]],
    watchtowers: list[tuple[float, float]],
    all_halls: list[tuple[int, float, float]],
    home_xy: tuple[float, float],
    opp_xy: tuple[float, float],
) -> list[dict[str, Any]]:
    """Build deterministic <= 16-node MapGraph sorted along own_main -> enemy_main axis."""
    hx, hy = home_xy
    ox, oy = opp_xy
    nodes: list[dict[str, Any]] = [
        {
            "x": b["x"],
            "y": b["y"],
            "kind": "base",
            "mineral_total": b["mineral_total"],
            "mineral_died_ticks": b["mineral_died_ticks"],
            "ever_occupied": False,
            "is_main_anchor": False,
        }
        for b in bases
    ]

    # Snap base nodes to actual townhall centers where built, and mark occupied bases
    for _, tx, ty in all_halls:
        best_i = -1
        best_d = 14.0
        for i, nd in enumerate(nodes):
            d = math.hypot(nd["x"] - tx, nd["y"] - ty)
            if d < best_d:
                best_d = d
                best_i = i
        if best_i >= 0:
            if not nodes[best_i]["ever_occupied"]:
                nodes[best_i]["x"] = tx
                nodes[best_i]["y"] = ty
            nodes[best_i]["ever_occupied"] = True
        else:
            nodes.append({
                "x": tx,
                "y": ty,
                "kind": "base",
                "mineral_total": 0,
                "mineral_died_ticks": [],
                "ever_occupied": True,
                "is_main_anchor": False,
            })

    # Guarantee own main and enemy main exist as anchored base nodes
    for ax, ay in ((hx, hy), (ox, oy)):
        best_i = -1
        best_d = 14.0
        for i, nd in enumerate(nodes):
            d = math.hypot(nd["x"] - ax, nd["y"] - ay)
            if d < best_d:
                best_d = d
                best_i = i
        if best_i >= 0:
            nodes[best_i]["is_main_anchor"] = True
            nodes[best_i]["ever_occupied"] = True
        else:
            nodes.append({
                "x": ax,
                "y": ay,
                "kind": "base",
                "mineral_total": 0,
                "mineral_died_ticks": [],
                "ever_occupied": True,
                "is_main_anchor": True,
            })

    # Trim to <= MAX_BASE_NODES keeping mains + occupied bases + closest mid-map expansions
    if len(nodes) > MAX_BASE_NODES:
        nodes.sort(
            key=lambda nd: (
                0 if nd["is_main_anchor"] else (1 if nd["ever_occupied"] else 2),
                math.hypot(nd["x"] - hx, nd["y"] - hy) + math.hypot(nd["x"] - ox, nd["y"] - oy),
            )
        )
        nodes = nodes[:MAX_BASE_NODES]

    # Sort base nodes canonically from own main (slot 0) to enemy main (last base slot)
    nodes.sort(
        key=lambda nd: (
            math.hypot(nd["x"] - hx, nd["y"] - hy) - math.hypot(nd["x"] - ox, nd["y"] - oy),
            math.hypot(nd["x"] - hx, nd["y"] - hy),
            nd["x"],
            nd["y"],
        )
    )

    # Add up to MAX_CHOKE_NODES watchtowers or central mid-map choke
    mid_x, mid_y = 0.5 * (hx + ox), 0.5 * (hy + oy)
    chokes: list[dict[str, Any]] = []
    if watchtowers:
        wt_sorted = sorted(
            watchtowers,
            key=lambda p: (math.hypot(p[0] - mid_x, p[1] - mid_y), p[0], p[1]),
        )[:MAX_CHOKE_NODES]
        for wx, wy in wt_sorted:
            chokes.append({
                "x": wx,
                "y": wy,
                "kind": "choke",
                "mineral_total": 0,
                "mineral_died_ticks": [],
                "ever_occupied": False,
                "is_main_anchor": False,
            })
    if not chokes:
        chokes.append({
            "x": mid_x,
            "y": mid_y,
            "kind": "choke",
            "mineral_total": 0,
            "mineral_died_ticks": [],
            "ever_occupied": False,
            "is_main_anchor": False,
        })
    chokes.sort(
        key=lambda nd: (
            math.hypot(nd["x"] - hx, nd["y"] - hy) - math.hypot(nd["x"] - ox, nd["y"] - oy),
            math.hypot(nd["x"] - hx, nd["y"] - hy),
        )
    )
    return (nodes + chokes)[:MAX_NODES]


def _parse_ops_replay(
    rpath: Path,
    *,
    parse_game_events: bool = False,
) -> dict[str, Any] | None:
    """Parse one .SC2Replay via clips._streams including neutral minerals, geysers, watchtowers, and recon cmds."""
    if not rpath.is_file():
        return None
    pylibs = Path.home() / "sc2-local-arena" / "pylibs"
    if pylibs.is_dir() and str(pylibs) not in sys.path:
        sys.path.insert(0, str(pylibs))
    tools_dir = Path(__file__).resolve().parents[2] / "tools"
    if tools_dir.is_dir() and str(tools_dir) not in sys.path:
        sys.path.insert(0, str(tools_dir))
    try:
        from clips import _streams, hallucinated
        from replay_commands import record_player

        with _streams(rpath) as (archive, header, proto):
            end_tick = int(header["m_elapsedGameLoops"])
            if end_tick < OPS_START_TICK_V3 + OPS_LOOKAHEAD_20S:
                return None
            tracker_raw = archive.read_file("replay.tracker.events")
            if not tracker_raw:
                return None

            unit_map: dict[int, list[Any]] = {}
            tag_by_index: dict[int, int] = {}
            mineral_map: dict[int, list[Any]] = {}
            geysers: list[tuple[float, float]] = []
            watchtowers: list[tuple[float, float]] = []
            users: dict[int, int] = {}
            raw_pos_by_tag: dict[int, list[tuple[int, float, float]]] = defaultdict(list)
            econ_by_side: dict[int, list[tuple[int, float]]] = defaultdict(list)
            upgrade_events_by_side: dict[int, list[tuple[int, str]]] = defaultdict(list)

            for ev in proto.decode_replay_tracker_events(tracker_raw):
                et = ev["_event"]
                t = int(ev["_gameloop"])
                if et == "NNet.Replay.Tracker.SPlayerSetupEvent":
                    record_player(users, ev)
                elif et in ("NNet.Replay.Tracker.SUnitBornEvent", "NNet.Replay.Tracker.SUnitInitEvent"):
                    pid = int(ev.get("m_controlPlayerId") or 0)
                    idx_u = int(ev["m_unitTagIndex"])
                    tag = (idx_u << 18) | int(ev["m_unitTagRecycle"])
                    ut = ev["m_unitTypeName"].decode("utf-8", errors="replace")
                    ux = float(ev["m_x"])
                    uy = float(ev["m_y"])
                    if pid == 0:
                        if "MineralField" in ut:
                            mineral_map[tag] = [tag, ux, uy, None]
                        elif "VespeneGeyser" in ut:
                            geysers.append((ux, uy))
                        elif ut == "XelNagaTower":
                            watchtowers.append((ux, uy))
                        continue
                    if pid not in (1, 2):
                        continue
                    if et == "NNet.Replay.Tracker.SUnitBornEvent" and hallucinated(ev):
                        ut = "HallucinatedPhoenix" if ut == "Phoenix" else "Hallucination"
                    unit_map[tag] = [tag, pid, t, None, ut, ux, uy, []]
                    tag_by_index[idx_u] = tag
                elif et == "NNet.Replay.Tracker.SUnitDiedEvent":
                    tag = (int(ev["m_unitTagIndex"]) << 18) | int(ev["m_unitTagRecycle"])
                    if tag in mineral_map:
                        mineral_map[tag][3] = t
                    elif tag in unit_map:
                        unit_map[tag][3] = t
                elif et == "NNet.Replay.Tracker.SUnitTypeChangeEvent":
                    tag = (int(ev["m_unitTagIndex"]) << 18) | int(ev["m_unitTagRecycle"])
                    if tag in unit_map:
                        ut = ev["m_unitTypeName"].decode("utf-8", errors="replace")
                        unit_map[tag][7].append((t, ut))
                elif et == "NNet.Replay.Tracker.SUnitPositionsEvent":
                    first_idx = int(ev.get("m_firstUnitIndex") or 0)
                    items = ev.get("m_items") or ()
                    cur_idx = first_idx
                    for j in range(0, len(items) - 2, 3):
                        cur_idx += int(items[j])
                        tag = tag_by_index.get(cur_idx)
                        if tag is not None:
                            raw_pos_by_tag[tag].append((t, float(items[j + 1]), float(items[j + 2])))
                elif et == "NNet.Replay.Tracker.SPlayerStatsEvent":
                    pid = int(ev.get("m_playerId") or 0)
                    if pid in (1, 2):
                        st = ev.get("m_stats") or {}
                        econ_by_side[pid].append((t, float(st.get("m_scoreValueFoodUsed", 0)) / 4096.0))
                elif et == "NNet.Replay.Tracker.SUpgradeEvent":
                    pid = int(ev.get("m_playerId") or 0)
                    un = (ev.get("m_upgradeTypeName") or b"").decode("utf-8", errors="replace")
                    if pid in (1, 2) and PME.is_real_upgrade(un):
                        upgrade_events_by_side[pid].append((t, un))

            recon_cmds = (
                PME.parse_recon_game_events(archive, header, proto, users)
                if parse_game_events
                else {1: [], 2: []}
            )

        pos_ticks: dict[int, list[int]] = {}
        pos_xy: dict[int, list[tuple[float, float]]] = {}
        for itag, rows in raw_pos_by_tag.items():
            rows.sort(key=lambda r: r[0])
            pos_ticks[itag] = [r[0] for r in rows]
            pos_xy[itag] = [(r[1], r[2]) for r in rows]

        minerals = [tuple(v) for v in mineral_map.values()]
        bases = _cluster_mineral_bases(minerals)
        for b in bases:
            b["geyser_total"] = sum(
                1 for gx, gy in geysers if (gx - b["x"]) ** 2 + (gy - b["y"]) ** 2 <= 196.0
            )
        return {
            "end_tick": end_tick,
            "units": [tuple(v) for v in unit_map.values()],
            "pos_ticks": pos_ticks,
            "pos_xy": pos_xy,
            "econ_by_side": dict(econ_by_side),
            "bases": bases,
            "watchtowers": watchtowers,
            "recon_cmds_by_side": recon_cmds,
            "upgrade_events_by_side": dict(upgrade_events_by_side),
        }
    except (OSError, KeyError, ValueError, TypeError, RuntimeError):
        return None


def _point_to_segment_perp(px: float, py: float, ax: float, ay: float, bx: float, by: float) -> float:
    dx, dy = bx - ax, by - ay
    seg_len2 = dx * dx + dy * dy
    if seg_len2 < 1e-6:
        return 0.0
    t = max(0.0, min(1.0, ((px - ax) * dx + (py - ay) * dy) / seg_len2))
    proj_x = ax + t * dx
    proj_y = ay + t * dy
    return math.hypot(px - proj_x, py - proj_y)


def compute_pairwise_edge_feats(
    node_xy: list[tuple[float, float]],
    k_nodes: int,
    home_xy: tuple[float, float],
    opp_xy: tuple[float, float],
) -> np.ndarray:
    """Compute rotation/reflection-invariant [MAX_NODES, MAX_NODES, 6] pairwise spatial edge features.

    Channels (EDGE_FEATURE_NAMES_V4):
      0: dist_ij_norm       min(1.5, ||p_j - p_i|| / 140.0)
      1: forward_delta_ij   clip(dot(p_j - p_i, u_fwd) / 140.0, -1.5, 1.5)
      2: lateral_delta_ij   clip(|dot(p_j - p_i, u_perp)| / 140.0, 0.0, 1.5)
      3: same_half_flag     1.0 if i and j lie on the same half of the map
      4: neighbor_ring_flag 1.0 if 0 < dist_ij <= 42.0
      5: flank_arc_score_ij staging-to-target flank arc score in [0, 1]
    """
    edges = np.zeros((MAX_NODES, MAX_NODES, EDGE_FEAT_DIM_V4), dtype=np.float32)
    n_act = min(k_nodes, MAX_NODES)
    if n_act <= 0:
        return edges
    hx, hy = home_xy
    ox, oy = opp_xy
    ax_dx = ox - hx
    ax_dy = oy - hy
    ax_len = max(1e-6, math.hypot(ax_dx, ax_dy))
    ux = ax_dx / ax_len
    uy = ax_dy / ax_len
    vx = -uy
    vy = ux

    is_own_half = [
        math.hypot(node_xy[i][0] - hx, node_xy[i][1] - hy)
        <= math.hypot(node_xy[i][0] - ox, node_xy[i][1] - oy)
        for i in range(n_act)
    ]

    for i in range(n_act):
        xi, yi = node_xy[i]
        for j in range(n_act):
            xj, yj = node_xy[j]
            dx = xj - xi
            dy = yj - yi
            dist = math.hypot(dx, dy)
            fwd = (dx * ux + dy * uy) / 140.0
            lat = abs(dx * vx + dy * vy) / 140.0
            same_half = 1.0 if is_own_half[i] == is_own_half[j] else 0.0
            nbr_ring = 1.0 if (0.0 < dist <= 42.0) else 0.0

            flank_arc = 0.0
            if 18.0 <= dist <= 55.0:
                # Angle between ray (j -> i) and ray (j -> home): wide off-axis staging scores high
                hj_x = hx - xj
                hj_y = hy - yj
                hj_len = math.hypot(hj_x, hj_y)
                if hj_len > 1e-6:
                    cos_th = ((-dx) * hj_x + (-dy) * hj_y) / (dist * hj_len)
                    if cos_th < 0.5:
                        flank_arc = min(1.0, (0.5 - cos_th) * (2.0 / 3.0) * 1.5)

            edges[i, j, 0] = min(1.5, dist / 140.0)
            edges[i, j, 1] = max(-1.5, min(1.5, fwd))
            edges[i, j, 2] = min(1.5, lat)
            edges[i, j, 3] = same_half
            edges[i, j, 4] = nbr_ring
            edges[i, j, 5] = flank_arc
    return edges


def _extract_ops_perspective(
    units: list[tuple[int, int, int, int | None, str, float, float, list[Any]]],
    pos_ticks_by_tag: dict[int, list[int]],
    pos_xy_by_tag: dict[int, list[tuple[float, float]]],
    econ_by_side: dict[int, list[tuple[int, float]]],
    bases: list[dict[str, Any]],
    watchtowers: list[tuple[float, float]],
    *,
    our_side: int,
    matchup: str,
    end_tick: int,
    step_loops: int = OPS_STEP_LOOPS,
    recon_cmds_by_side: dict[int, list[tuple[int, str, float | None, float | None]]] | None = None,
    upgrade_events_by_side: dict[int, list[tuple[int, str]]] | None = None,
    terrain: MTC.MapTerrainGrid | None = None,
    schema_version: int = 1,
) -> tuple[Any, ...]:
    """Extract 2.5s spatial operations snapshots & causal targets for one replay perspective."""
    opp_side = 3 - our_side
    nf_dim = (
        NODE_FEAT_DIM_V5
        if schema_version >= 5
        else (
            NODE_FEAT_DIM_V4
            if schema_version >= 4
            else (
                NODE_FEAT_DIM_V3
                if schema_version >= 3
                else (NODE_FEAT_DIM_V2 if schema_version >= 2 else NODE_FEAT_DIM)
            )
        )
    )
    n_tasks = NUM_TASKS_V2 if schema_version >= 2 else NUM_TASKS
    start_tick_ops = OPS_START_TICK_V3 if schema_version >= 3 else OPS_START_TICK
    if end_tick < start_tick_ops + OPS_LOOKAHEAD_20S:
        return _empty_ops_arrays(schema_version)

    def _pos_at(tag: int, tick: int, bx: float, by: float) -> tuple[float, float]:
        ts = pos_ticks_by_tag.get(tag)
        if not ts:
            return bx, by
        idx = bisect.bisect_right(ts, tick) - 1
        if idx < 0:
            return bx, by
        return pos_xy_by_tag[tag][idx]

    own_halls0 = [(born, ux, uy) for _, o, born, _, ut, ux, uy, _ in units if o == our_side and ut in PME.TOWNHALL_TYPES]
    opp_halls0 = [(born, ux, uy) for _, o, born, _, ut, ux, uy, _ in units if o == opp_side and ut in PME.TOWNHALL_TYPES]
    if not own_halls0 or not opp_halls0:
        return _empty_ops_arrays(schema_version)
    own_halls0.sort()
    opp_halls0.sort()
    home_xy = (own_halls0[0][1], own_halls0[0][2])
    opp_xy = (opp_halls0[0][1], opp_halls0[0][2])
    hx, hy = home_xy
    ox, oy = opp_xy
    main_dist = max(25.0, math.hypot(hx - ox, hy - oy))

    all_halls = [(born, ux, uy) for _, o, born, _, ut, ux, uy, _ in units if o in (1, 2) and ut in PME.TOWNHALL_TYPES]
    nodes = build_canonical_map_nodes(bases, watchtowers, all_halls, home_xy, opp_xy)
    k_nodes = len(nodes)
    if k_nodes == 0:
        return _empty_ops_arrays(schema_version)

    # Match geyser counts onto canonical base nodes
    node_geyser_total = [0] * k_nodes
    for ni, nd in enumerate(nodes):
        if nd["kind"] == "choke":
            continue
        best_g = 0
        for b in bases:
            if math.hypot(b["x"] - nd["x"], b["y"] - nd["y"]) <= 14.0:
                best_g = max(best_g, int(b.get("geyser_total", 0)))
        node_geyser_total[ni] = best_g if best_g > 0 else 2

    # Precompute static node geometry
    node_xy = [(nd["x"], nd["y"]) for nd in nodes]
    node_is_choke = [nd["kind"] == "choke" for nd in nodes]
    node_d_home = [math.hypot(nx - hx, ny - hy) for nx, ny in node_xy]
    node_d_opp = [math.hypot(nx - ox, ny - oy) for nx, ny in node_xy]
    opp_main_idx = min(range(k_nodes), key=lambda i: (1 if node_is_choke[i] else 0, node_d_opp[i]))
    opp_exp_indices = [
        i
        for i in range(k_nodes)
        if not node_is_choke[i] and i != opp_main_idx and node_d_opp[i] < node_d_home[i] and node_d_opp[i] >= 10.0
    ]
    node_flank = [
        min(1.0, _point_to_segment_perp(nx, ny, hx, hy, ox, oy) / max(15.0, 0.45 * main_dist))
        for nx, ny in node_xy
    ]
    edge_mat_v4 = (
        compute_pairwise_edge_feats(node_xy, k_nodes, home_xy, opp_xy)
        if schema_version >= 4
        else None
    )

    # Precompute W29 v5 static node terrain attributes & causal CreepFieldTracker
    node_elev_rel_v5: list[float] = [0.0] * k_nodes
    node_openness_v5: list[float] = [1.0] * k_nodes
    node_has_ramp_v5: list[float] = [0.0] * k_nodes
    creep_tracker_v5: MTC.CreepFieldTracker | None = None
    node_stencil_pts_v5: list[list[tuple[float, float]]] = []
    node_stencil_explored_v5: list[list[bool]] = []
    if schema_version >= 5:
        for ni in range(k_nodes):
            nx_s, ny_s = node_xy[ni]
            if terrain is not None:
                node_elev_rel_v5[ni] = terrain.rel_elevation_norm(nx_s, ny_s)
                node_openness_v5[ni] = terrain.openness_exact(nx_s, ny_s)
                node_has_ramp_v5[ni] = 1.0 if terrain.has_ramp_within(nx_s, ny_s, 8.0) else 0.0
            pts: list[tuple[float, float]] = []
            for sdx, sdy in MTC.CREEP_NODE_STENCIL_R12:
                sx_p, sy_p = nx_s + sdx, ny_s + sdy
                if terrain is None or terrain.pathable(sx_p, sy_p):
                    pts.append((sx_p, sy_p))
            node_stencil_pts_v5.append(pts)
            node_stencil_explored_v5.append([False] * len(pts))
        if matchup[2] == "Z":
            creep_tracker_v5 = MTC.CreepFieldTracker(terrain=terrain)
            for tag_c, o_c, born_c, died_c, ut_c, ux_c, uy_c, morphs_c in units:
                if o_c != opp_side:
                    continue
                if ut_c in MTC.ALL_CREEP_SOURCE_TYPES:
                    if ut_c in MTC.HATCH_TYPES and born_c <= 16:
                        creep_tracker_v5.on_unit_born(tag_c, o_c, ut_c, ux_c, uy_c, born_c)
                    elif ut_c == "CreepTumorBurrowed":
                        creep_tracker_v5.on_unit_born(tag_c, o_c, ut_c, ux_c, uy_c, born_c)
                    else:
                        creep_tracker_v5.on_unit_init(tag_c, o_c, ut_c, ux_c, uy_c, born_c)
                    for mt_c, mtype_c in morphs_c:
                        creep_tracker_v5.on_unit_type_change(tag_c, mtype_c, mt_c)
                    if died_c is not None:
                        creep_tracker_v5.on_unit_died(tag_c, died_c)

    # Precompute gas-extractor active spans per node for remaining_gas_frac (schema v2)
    node_gas_spans: list[list[tuple[int, int]]] = [[] for _ in range(k_nodes)]
    if schema_version >= 2:
        for _, _, b_g, d_g, ut_g, gx_u, gy_u, _ in units:
            if ut_g not in PME.GAS_STRUCT_TYPES:
                continue
            best_ni = -1
            best_d = 16.0
            for ni in range(k_nodes):
                if node_is_choke[ni]:
                    continue
                d_n = math.hypot(gx_u - node_xy[ni][0], gy_u - node_xy[ni][1])
                if d_n < best_d:
                    best_d = d_n
                    best_ni = ni
            if best_ni >= 0:
                node_gas_spans[best_ni].append((b_g, d_g if d_g is not None else end_tick))

    # Pre-index recon game commands and own build/morph events for schema v2
    own_recon_cmds = sorted((recon_cmds_by_side or {}).get(our_side) or (), key=lambda r: r[0])
    own_scan_cmds: list[tuple[int, float, float]] = [
        (t_c, sx, sy)
        for t_c, ab_n, sx, sy in own_recon_cmds
        if ab_n == "Scanner Sweep" and sx is not None and sy is not None
    ]
    own_info_scans: list[tuple[int, float, float]] = []
    own_rev_cmds: list[tuple[int, float, float]] = []
    if schema_version >= 2:
        for t_c, ab_n, sx, sy in own_recon_cmds:
            if ab_n == "Revelation" and sx is not None and sy is not None:
                own_rev_cmds.append((t_c, sx, sy))
            elif ab_n == "Scanner Sweep" and sx is not None and sy is not None:
                ally_near = False
                cloak_near = False
                for tag_u, o_u, b_u, d_u, ut_u, ux_u, uy_u, ms_u in units:
                    if b_u > t_c or (d_u is not None and d_u <= t_c):
                        continue
                    px_u, py_u = _pos_at(tag_u, t_c, ux_u, uy_u)
                    d2_s = (px_u - sx) * (px_u - sx) + (py_u - sy) * (py_u - sy)
                    if o_u == our_side and d2_s <= 196.0:
                        ally_near = True
                        break
                    if o_u == opp_side and d2_s <= 196.0:
                        cur_u = PME._unit_type_at(ut_u, ms_u, t_c)
                        if cur_u in PME.CLOAK_BURROW_THREAT_TYPES or cur_u in PME.CREEP_TUMOR_TYPES:
                            cloak_near = True
                if not ally_near and not cloak_near:
                    own_info_scans.append((t_c, sx, sy))

    own_events_sorted: list[tuple[int, str, float, float]] = []
    if schema_version >= 2:
        for tag_e, o_e, b_e, _, ut_e, ux_e, uy_e, ms_e in units:
            if o_e != our_side:
                continue
            own_events_sorted.append((b_e, ut_e, ux_e, uy_e))
            for mt_e, mtype_e in ms_e:
                mx_e, my_e = _pos_at(tag_e, mt_e, ux_e, uy_e)
                own_events_sorted.append((mt_e, mtype_e, mx_e, my_e))
        own_events_sorted.sort(key=lambda r: r[0])
    own_event_ticks = [r[0] for r in own_events_sorted]
    info_scan_ticks = [r[0] for r in own_info_scans]
    rev_cmd_ticks = [r[0] for r in own_rev_cmds]

    # Pre-index deaths sorted by tick for O(log N) causal & recent-attack windows
    deaths_sorted: list[tuple[int, int, str, float, float, float]] = []
    for tag, o, _, died, ut, ux, uy, morphs in units:
        if died is None:
            continue
        cur = PME._unit_type_at(ut, morphs, died)
        dx, dy = _pos_at(tag, died, ux, uy)
        val = PME.COMBAT_UNIT_VALUE.get(cur, 0.0)
        if cur in PME.WORKER_TYPES:
            val = max(val, 50.0)
        elif cur in PME.TOWNHALL_TYPES:
            val = max(val, 400.0)
        deaths_sorted.append((died, o, cur, dx, dy, val))
    deaths_sorted.sort(key=lambda r: r[0])
    death_ticks = [r[0] for r in deaths_sorted]

    # Incremental active-unit tracking by birth/death tick
    units_by_born = sorted(units, key=lambda u: u[2])
    born_ptr = 0
    active_by_tag: dict[int, tuple[int, int, int, int | None, str, float, float, list[Any]]] = {}

    econ_rows = econ_by_side.get(our_side) or []
    econ_ticks = [r[0] for r in econ_rows]

    ticks = list(range(start_tick_ops, end_tick - OPS_LOOKAHEAD_15S + 1, step_loops))
    if len(ticks) < 2:
        return _empty_ops_arrays(schema_version)

    # Fog-of-war state across steps
    seen_struct_tags: set[int] = set()
    seen_mobile_last: dict[int, tuple[int, str, float, float]] = {}
    node_last_scouted = [-99999] * k_nodes

    own_r = matchup[0]
    opp_r = matchup[2]
    own_strat_id = (
        PME.classify_side_strategy_from_units(
            own_r,
            units,
            our_side,
            (upgrade_events_by_side or {}).get(our_side),
            (hx, hy),
        )
        if schema_version >= 3
        else 0
    )
    opp_strat_id = (
        PME.classify_side_strategy_from_units(
            opp_r,
            units,
            opp_side,
            (upgrade_events_by_side or {}).get(opp_side),
            (ox, oy),
        )
        if schema_version >= 3
        else 0
    )
    matchup_id = PME.MATCHUP_TO_IDX.get(matchup, -1)
    out_ticks: list[int] = []
    out_milestones: list[int] = []
    r_onehot = [
        1.0 if own_r == "P" else 0.0,
        1.0 if own_r == "T" else 0.0,
        1.0 if own_r == "Z" else 0.0,
        1.0 if opp_r == "P" else 0.0,
        1.0 if opp_r == "T" else 0.0,
        1.0 if opp_r == "Z" else 0.0,
    ]

    out_node_feats: list[np.ndarray] = []
    out_node_mask: list[np.ndarray] = []
    out_global: list[list[float]] = []
    out_y_target: list[list[int]] = []
    out_y_valid: list[list[bool]] = []
    out_y_reinf: list[int] = []
    out_y_reinf_v: list[bool] = []
    army_centroid_hist: list[tuple[float, float]] = []

    fog_r2 = PME.FOG_SIGHT_RADIUS * PME.FOG_SIGHT_RADIUS
    scout_node_r2 = 12.0 * 12.0

    # Pre-index mobile/transit units for fast future lookahead
    # Collect future-relevant units sorted by born tick too
    for tick in ticks:
        # Advance incremental active set to `tick`
        while born_ptr < len(units_by_born) and units_by_born[born_ptr][2] <= tick:
            u = units_by_born[born_ptr]
            if u[3] is None or u[3] > tick:
                active_by_tag[u[0]] = u
            born_ptr += 1
        dead_now = [tg for tg, u in active_by_tag.items() if u[3] is not None and u[3] <= tick]
        for tg in dead_now:
            del active_by_tag[tg]

        own_live: list[tuple[int, str, float, float, int]] = []
        opp_live: list[tuple[int, str, float, float, int]] = []
        own_army_val = 0.0
        own_supply_est = 0.0

        for tag, o, born, _, ut, ux, uy, morphs in active_by_tag.values():
            cur = PME._unit_type_at(ut, morphs, tick)
            px, py = _pos_at(tag, tick, ux, uy)
            if o == our_side:
                own_live.append((tag, cur, px, py, born))
                val = PME.COMBAT_UNIT_VALUE.get(cur, 0.0)
                if val > 0.0 and cur not in PME.STATIC_DEF_TYPES:
                    own_army_val += val
                own_supply_est += PME.UNIT_SUPPLY.get(cur, 0.0)
            elif o == opp_side:
                opp_live.append((tag, cur, px, py, born))

        # Coarsen own vision cells for fast fog-of-war queries
        vis_cells: dict[tuple[int, int], tuple[float, float]] = {}
        for _, _, ax, ay, _ in own_live:
            vis_cells[(int(ax // 4), int(ay // 4))] = (ax, ay)
        vis_pts = list(vis_cells.values())
        scan_vis_pts: list[tuple[float, float]] = (
            [(sx, sy) for t_s, sx, sy in own_scan_cmds if t_s <= tick <= t_s + PME.SCAN_VISION_LOOPS]
            if schema_version >= 2
            else []
        )
        scan_r2 = PME.SCAN_VISION_RADIUS * PME.SCAN_VISION_RADIUS

        # Update node scouted timestamps (refreshed by units AND active Scanner Sweep!)
        for ni in range(k_nodes):
            nx, ny = node_xy[ni]
            if any((ax - nx) * (ax - nx) + (ay - ny) * (ay - ny) <= scout_node_r2 for ax, ay in vis_pts) or (
                scan_vis_pts
                and any((sx - nx) * (sx - nx) + (sy - ny) * (sy - ny) <= scan_r2 for sx, sy in scan_vis_pts)
            ):
                node_last_scouted[ni] = tick
            if schema_version >= 5 and creep_tracker_v5 is not None and own_r != "Z":
                pts_ni = node_stencil_pts_v5[ni]
                exp_ni = node_stencil_explored_v5[ni]
                if not all(exp_ni):
                    near_vis = [
                        (ax, ay) for ax, ay in vis_pts if (ax - nx) * (ax - nx) + (ay - ny) * (ay - ny) <= 625.0
                    ]
                    near_scan = (
                        [(sx, sy) for sx, sy in scan_vis_pts if (sx - nx) * (sx - nx) + (sy - ny) * (sy - ny) <= 676.0]
                        if scan_vis_pts
                        else []
                    )
                    if near_vis or near_scan:
                        for si, (px_s, py_s) in enumerate(pts_ni):
                            if exp_ni[si]:
                                continue
                            if any(
                                (ax - px_s) * (ax - px_s) + (ay - py_s) * (ay - py_s) <= fog_r2
                                for ax, ay in near_vis
                            ) or (
                                near_scan
                                and any(
                                    (sx - px_s) * (sx - px_s) + (sy - py_s) * (sy - py_s) <= scan_r2
                                    for sx, sy in near_scan
                                )
                            ):
                                exp_ni[si] = True

        # Update seen enemy structures & mobile memory
        opp_live_map: dict[int, tuple[str, float, float]] = {}
        for tag, cur, ex, ey, _ in opp_live:
            opp_live_map[tag] = (cur, ex, ey)
            if any((ax - ex) * (ax - ex) + (ay - ey) * (ay - ey) <= fog_r2 for ax, ay in vis_pts) or (
                scan_vis_pts
                and any((sx - ex) * (sx - ex) + (sy - ey) * (sy - ey) <= scan_r2 for sx, sy in scan_vis_pts)
            ):
                if schema_version >= 5 and creep_tracker_v5 is not None and cur in MTC.ALL_CREEP_SOURCE_TYPES:
                    creep_tracker_v5.mark_seen_by_opponent(tag, tick)
                if (
                    cur in PME.TOWNHALL_TYPES
                    or cur in PME.STATIC_DEF_TYPES
                    or cur in PME.PROD_STRUCT_TYPES
                    or cur in PME.TIER2_TECH_TYPES
                    or cur in PME.TIER3_TECH_TYPES
                    or cur in TRANSIT_NODE_TYPES
                    or cur == "Pylon"
                ):
                    seen_struct_tags.add(tag)
                else:
                    seen_mobile_last[tag] = (tick, cur, ex, ey)

        # Gather seen enemy structures and recent mobile units
        seen_e_structs: list[tuple[str, float, float]] = []
        for stag in list(seen_struct_tags):
            item = opp_live_map.get(stag)
            if item is None:
                continue
            seen_e_structs.append(item)

        seen_e_mobiles: list[tuple[str, float, float]] = []
        seen_e_army_val = 0.0
        home_threat_val = 0.0
        for mtag, (st, cur, ex, ey) in list(seen_mobile_last.items()):
            if tick - st > OPS_RECENT_30S or mtag not in opp_live_map:
                continue
            seen_e_mobiles.append((cur, ex, ey))
            val = PME.COMBAT_UNIT_VALUE.get(cur, 0.0)
            if val > 0.0:
                seen_e_army_val += val
                if math.hypot(ex - hx, ey - hy) <= 28.0:
                    home_threat_val += val

        # Own combat unit positions for nearest-distance feature
        own_combat_pts = [
            (px, py, PME.COMBAT_UNIT_VALUE.get(cur, 0.0))
            for _, cur, px, py, _ in own_live
            if PME.COMBAT_UNIT_VALUE.get(cur, 0.0) > 0.0 and cur not in PME.STATIC_DEF_TYPES
        ]
        if own_combat_pts:
            tot_cv = sum(v for _, _, v in own_combat_pts)
            cur_cx = sum(px * v for px, _, v in own_combat_pts) / max(1.0, tot_cv)
            cur_cy = sum(py * v for _, py, v in own_combat_pts) / max(1.0, tot_cv)
        else:
            cur_cx, cur_cy = hx, hy
        prev_10s_cx, prev_10s_cy = (
            army_centroid_hist[-4]
            if len(army_centroid_hist) >= 4
            else (army_centroid_hist[0] if army_centroid_hist else (cur_cx, cur_cy))
        )
        army_centroid_hist.append((cur_cx, cur_cy))
        seen_e_combat_pts = [
            (ex, ey, PME.COMBAT_UNIT_VALUE.get(cur, 0.0))
            for cur, ex, ey in seen_e_mobiles
            if PME.COMBAT_UNIT_VALUE.get(cur, 0.0) > 0.0
        ]

        # Recent 30s own losses per node
        d_lo_30 = bisect.bisect_right(death_ticks, tick - OPS_RECENT_30S)
        d_hi_30 = bisect.bisect_right(death_ticks, tick)
        recent_own_deaths = [
            (deaths_sorted[di][3], deaths_sorted[di][4])
            for di in range(d_lo_30, d_hi_30)
            if deaths_sorted[di][1] == our_side
        ]

        # Build [MAX_NODES, nf_dim] node features & mask
        nf = np.zeros((MAX_NODES, nf_dim), dtype=np.float32)
        nm = np.zeros((MAX_NODES,), dtype=np.float32)
        node_is_own_base = [False] * k_nodes
        node_is_seen_e_base = [False] * k_nodes
        node_is_fwd_rally = [False] * k_nodes

        for ni in range(k_nodes):
            nm[ni] = 1.0
            nx, ny = node_xy[ni]
            is_choke = node_is_choke[ni]

            own_base_here = False
            own_val_near = 0.0
            own_w_near = 0
            own_stat_val = 0.0
            own_g_stat_val = 0.0
            own_aa_stat_val = 0.0
            own_transit_here = 0.0
            own_creep_or_vis_cnt = 0
            own_prod_near = 0
            for _, cur, ax, ay, _ in own_live:
                d = math.hypot(ax - nx, ay - ny)
                if d > 16.0:
                    continue
                if cur in PME.TOWNHALL_TYPES and d <= 12.0:
                    own_base_here = True
                if cur in PME.WORKER_TYPES and d <= 12.0:
                    own_w_near += 1
                if cur in PME.STATIC_DEF_TYPES and d <= 14.0:
                    sv = PME.COMBAT_UNIT_VALUE.get(cur, 125.0)
                    own_stat_val += sv
                    if cur in PME.GROUND_SUSTAIN_STATIC_TYPES:
                        own_g_stat_val += sv
                    if cur in PME.AA_RADAR_STATIC_TYPES:
                        own_aa_stat_val += sv
                elif PME.COMBAT_UNIT_VALUE.get(cur, 0.0) > 0.0:
                    own_val_near += PME.COMBAT_UNIT_VALUE[cur]
                if cur in TRANSIT_NODE_TYPES or (cur == "Pylon" and math.hypot(ax - hx, ay - hy) > 45.0):
                    own_transit_here = 1.0
                if schema_version >= 4:
                    if own_r == "Z":
                        if cur in CREEP_SOURCE_TYPES:
                            own_creep_or_vis_cnt += 1
                    else:
                        if cur in ("Pylon", "SupplyDepot", "SupplyDepotLowered", "SensorTower") or cur in SPOTTER_UNIT_TYPES:
                            own_creep_or_vis_cnt += 1
                    if cur in PME.PROD_STRUCT_TYPES or (own_r == "Z" and cur in PME.TOWNHALL_TYPES):
                        own_prod_near += 1

            seen_e_base_here = False
            seen_e_stat_val = 0.0
            seen_e_g_stat_val = 0.0
            seen_e_aa_stat_val = 0.0
            seen_e_transit_here = 0.0
            seen_e_struct_cnt = 0
            for cur, ex, ey in seen_e_structs:
                d = math.hypot(ex - nx, ey - ny)
                if d > 16.0:
                    continue
                seen_e_struct_cnt += 1
                if cur in PME.TOWNHALL_TYPES and d <= 12.0:
                    seen_e_base_here = True
                if cur in PME.STATIC_DEF_TYPES and d <= 14.0:
                    sv = PME.COMBAT_UNIT_VALUE.get(cur, 125.0)
                    seen_e_stat_val += sv
                    if cur in PME.GROUND_SUSTAIN_STATIC_TYPES:
                        seen_e_g_stat_val += sv
                    if cur in PME.AA_RADAR_STATIC_TYPES:
                        seen_e_aa_stat_val += sv
                if cur in TRANSIT_NODE_TYPES or (cur == "Pylon" and math.hypot(ex - ox, ey - oy) > 45.0):
                    seen_e_transit_here = 1.0

            seen_e_val_near = 0.0
            seen_e_w_near = 0
            for cur, ex, ey in seen_e_mobiles:
                d = math.hypot(ex - nx, ey - ny)
                if d > 16.0:
                    continue
                if cur in PME.WORKER_TYPES and d <= 12.0:
                    seen_e_w_near += 1
                val = PME.COMBAT_UNIT_VALUE.get(cur, 0.0)
                if val > 0.0:
                    seen_e_val_near += val
                if cur in TRANSIT_NODE_TYPES:
                    seen_e_transit_here = 1.0

            node_is_own_base[ni] = (not is_choke) and own_base_here
            node_is_seen_e_base[ni] = (not is_choke) and (not own_base_here) and seen_e_base_here
            is_neutral_exp = (not is_choke) and (not own_base_here) and (not seen_e_base_here)

            min_d_own = (
                min(math.hypot(ax - nx, ay - ny) for ax, ay, _ in own_combat_pts)
                if own_combat_pts
                else 210.0
            )
            min_d_opp = (
                min(math.hypot(ex - nx, ey - ny) for ex, ey, _ in seen_e_combat_pts)
                if seen_e_combat_pts
                else 210.0
            )
            t_scout = min(1.0, max(0, tick - node_last_scouted[ni]) / 2688.0)
            rec_atk = 1.0 if any((dx - nx) ** 2 + (dy - ny) ** 2 <= 256.0 for dx, dy in recent_own_deaths) else 0.0
            fwd_rally = (
                (node_is_own_base[ni] and node_d_home[ni] >= 12.0 and node_d_opp[ni] < main_dist)
                or (is_choke and node_d_home[ni] <= 0.60 * main_dist)
            )
            node_is_fwd_rally[ni] = fwd_rally

            m_tot = nodes[ni]["mineral_total"]
            if (not is_choke) and m_tot > 0:
                m_died = bisect.bisect_right(nodes[ni]["mineral_died_ticks"], tick)
                rem_min = max(0.0, min(1.0, (m_tot - m_died) / float(m_tot)))
            else:
                rem_min = 0.0

            own_val_norm = min(3.0, own_val_near / 2500.0)
            seen_e_val_norm = min(3.0, seen_e_val_near / 2500.0)
            seen_e_stat_norm = min(2.0, seen_e_stat_val / 800.0)
            if (not node_is_own_base[ni]) and (
                node_is_seen_e_base[ni] or (is_neutral_exp and node_d_opp[ni] < 0.55 * main_dist)
            ):
                runby_exp = min(
                    2.0,
                    (seen_e_w_near / 16.0 + (0.5 if node_is_seen_e_base[ni] else 0.0))
                    / (1.0 + seen_e_stat_norm + seen_e_val_norm),
                )
            else:
                runby_exp = 0.0

            nf[ni, 0] = 1.0 if node_is_own_base[ni] else 0.0
            nf[ni, 1] = 1.0 if node_is_seen_e_base[ni] else 0.0
            nf[ni, 2] = 1.0 if is_neutral_exp else 0.0
            nf[ni, 3] = 1.0 if is_choke else 0.0
            nf[ni, 4] = min(1.5, node_d_home[ni] / 140.0)
            nf[ni, 5] = min(1.5, node_d_opp[ni] / 140.0)
            nf[ni, 6] = own_val_norm
            nf[ni, 7] = min(1.5, own_w_near / 24.0)
            nf[ni, 8] = min(2.0, own_stat_val / 800.0)
            nf[ni, 9] = seen_e_val_norm
            nf[ni, 10] = min(1.5, seen_e_w_near / 24.0)
            nf[ni, 11] = seen_e_stat_norm
            nf[ni, 12] = min(1.5, min_d_own / 140.0)
            nf[ni, 13] = min(1.5, min_d_opp / 140.0)
            nf[ni, 14] = t_scout
            nf[ni, 15] = rec_atk
            nf[ni, 16] = 1.0 if fwd_rally else 0.0
            nf[ni, 17] = rem_min
            nf[ni, 18] = runby_exp
            nf[ni, 19] = node_flank[ni]
            nf[ni, 20] = min(2.0, own_g_stat_val / 800.0)
            nf[ni, 21] = min(2.0, own_aa_stat_val / 600.0)
            nf[ni, 22] = min(2.0, seen_e_g_stat_val / 800.0)
            nf[ni, 23] = min(2.0, seen_e_aa_stat_val / 600.0)
            nf[ni, 24] = own_transit_here
            nf[ni, 25] = seen_e_transit_here
            if schema_version >= 2:
                if is_choke:
                    rem_gas = 0.0
                else:
                    cum_gl = sum(max(0, min(tick, g_end) - g_beg) for g_beg, g_end in node_gas_spans[ni] if g_beg < tick)
                    tot_cap = max(1, node_geyser_total[ni]) * GEYSER_DEPLETE_LOOPS
                    rem_gas = max(0.0, min(1.0, 1.0 - cum_gl / tot_cap))
                nf[ni, 26] = rem_gas
            if schema_version >= 3:
                nf[ni, 27] = math.tanh(
                    math.log((own_val_near + own_stat_val + 200.0) / (seen_e_val_near + seen_e_stat_val + 200.0))
                )
            if schema_version >= 4:
                nf[ni, 28] = min(1.0, own_creep_or_vis_cnt / 3.0)
                nf[ni, 29] = min(1.5, own_prod_near / 4.0)
                nf[ni, 30] = (
                    1.0
                    if (seen_e_struct_cnt > 0 and seen_e_val_near <= 300.0 and seen_e_stat_val <= 200.0)
                    else 0.0
                )
                nf[ni, 31] = min(1.5, math.hypot(nx - prev_10s_cx, ny - prev_10s_cy) / 140.0)
            if schema_version >= 5:
                if creep_tracker_v5 is None:
                    enemy_creep_cov = 0.0
                elif own_r == "Z":
                    enemy_creep_cov = creep_tracker_v5.creep_coverage_frac(
                        opp_side, nx, ny, tick, require_seen_by_opponent=True
                    )
                else:
                    pts_ni = node_stencil_pts_v5[ni]
                    exp_ni = node_stencil_explored_v5[ni]
                    if pts_ni:
                        cov_cnt = sum(
                            1
                            for si, (px_s, py_s) in enumerate(pts_ni)
                            if exp_ni[si] and creep_tracker_v5.on_player_creep(opp_side, px_s, py_s, tick)
                        )
                        enemy_creep_cov = float(cov_cnt) / float(len(pts_ni))
                    else:
                        enemy_creep_cov = 0.0
                seen_e_siege_val = sum(
                    PME.COMBAT_UNIT_VALUE.get(cur_s, 0.0)
                    for cur_s, ex_s, ey_s in seen_e_mobiles
                    if cur_s in SIEGE_ZONE_UNIT_TYPES and math.hypot(ex_s - nx, ey_s - ny) <= 16.0
                ) + sum(
                    PME.COMBAT_UNIT_VALUE.get(cur_s, 0.0)
                    for cur_s, ex_s, ey_s in seen_e_structs
                    if cur_s in SIEGE_ZONE_UNIT_TYPES and math.hypot(ex_s - nx, ey_s - ny) <= 16.0
                )
                own_siege_val_n = sum(
                    PME.COMBAT_UNIT_VALUE.get(cur_s, 0.0)
                    for _, cur_s, ax_s, ay_s, _ in own_live
                    if cur_s in SIEGE_ZONE_UNIT_TYPES and math.hypot(ax_s - nx, ay_s - ny) <= 16.0
                )
                nf[ni, 32] = max(0.0, min(1.0, enemy_creep_cov))
                nf[ni, 33] = node_elev_rel_v5[ni]
                nf[ni, 34] = node_openness_v5[ni]
                nf[ni, 35] = node_has_ramp_v5[ni]
                nf[ni, 36] = min(2.0, seen_e_siege_val / 1500.0)
                nf[ni, 37] = min(2.0, own_siege_val_n / 1500.0)

        # Global features (12 in v1, 14 in v2, 22 in v3)
        if econ_ticks:
            eidx = max(0, bisect.bisect_right(econ_ticks, tick) - 1)
            s_used = econ_rows[eidx][1]
        else:
            s_used = own_supply_est
        army_adv = math.tanh(math.log((own_army_val + 250.0) / (seen_e_army_val + 250.0)))
        g_row = [
            *r_onehot,
            math.log1p(tick / 1344.0) / 3.0,
            min(3.0, own_army_val / 5000.0),
            min(3.0, seen_e_army_val / 5000.0),
            army_adv,
            min(3.0, home_threat_val / 2000.0),
            min(1.0, s_used / 200.0),
        ]
        if schema_version >= 2:
            e_main_f = max(0.0, 1.0 - min(1.0, max(0, tick - node_last_scouted[opp_main_idx]) / PME.FRESHNESS_DECAY_LOOPS))
            if opp_exp_indices:
                e_exp_f = sum(
                    max(0.0, 1.0 - min(1.0, max(0, tick - node_last_scouted[ei]) / PME.FRESHNESS_DECAY_LOOPS))
                    for ei in opp_exp_indices
                ) / len(opp_exp_indices)
            else:
                e_exp_f = e_main_f
            g_row.extend([e_main_f, e_exp_f])
        if schema_version >= 3:
            own_base_indices = [ni for ni in range(k_nodes) if node_is_own_base[ni]]
            own_bases_cnt = len(own_base_indices)
            act_bases_cnt = sum(1 for ni in own_base_indices if nf[ni, 17] > 0.05)
            depl_frac = (
                max(0.0, min(1.0, (own_bases_cnt - act_bases_cnt) / float(own_bases_cnt)))
                if own_bases_cnt > 0
                else 0.0
            )
            own_mob_val = sum(
                PME.COMBAT_UNIT_VALUE.get(cur, 0.0)
                for _, cur, _, _, _ in own_live
                if cur in MOBILE_HARASS_UNIT_TYPES
            )
            own_siege_val = sum(
                PME.COMBAT_UNIT_VALUE.get(cur, 0.0)
                for _, cur, _, _, _ in own_live
                if cur in SIEGE_HEAVY_UNIT_TYPES
            )
            e_mob_val = sum(
                PME.COMBAT_UNIT_VALUE.get(cur, 0.0)
                for cur, _, _ in seen_e_mobiles
                if cur in MOBILE_HARASS_UNIT_TYPES
            )
            e_siege_val = sum(
                PME.COMBAT_UNIT_VALUE.get(cur, 0.0)
                for cur, _, _ in seen_e_mobiles
                if cur in SIEGE_HEAVY_UNIT_TYPES
            )
            own_denom = max(1.0, own_army_val)
            e_denom = max(1.0, seen_e_army_val)
            g_row.extend([
                min(2.0, own_bases_cnt / 5.0),
                depl_frac,
                1.0,
                (1.0 - e_main_f) * min(1.0, tick / 4032.0),
                min(1.0, own_mob_val / own_denom) if own_army_val > 1e-6 else 0.0,
                min(1.0, own_siege_val / own_denom) if own_army_val > 1e-6 else 0.0,
                min(1.0, e_mob_val / e_denom) if seen_e_army_val > 1e-6 else 0.0,
                min(1.0, e_siege_val / e_denom) if seen_e_army_val > 1e-6 else 0.0,
            ])
            if schema_version >= 6:
                g_row.extend(PME.matchup_onehot_9(own_r, opp_r, enemy_race_known=True))
            m_bits = 0
            if own_bases_cnt == 2:
                m_bits |= 1
            elif own_bases_cnt >= 3:
                m_bits |= 2
            if s_used >= 180.0:
                m_bits |= 4
            if depl_frac > 0.0:
                m_bits |= 8
            out_ticks.append(int(tick))
            out_milestones.append(m_bits)

        # =====================================================================
        # CAUSAL MULTI-FRONT TARGETS OVER [tick, tick + 448 (20s)]
        # =====================================================================
        t_fut = min(end_tick, tick + OPS_LOOKAHEAD_20S)
        t_reinf = min(end_tick, tick + OPS_LOOKAHEAD_15S)

        own_val_fut = [0.0] * k_nodes
        own_delta_in = [0.0] * k_nodes
        own_new_rally_cnt = [0] * k_nodes
        own_transit_fut = [0.0] * k_nodes
        own_spotter_cnt = [0] * k_nodes
        own_spotter_val = [0.0] * k_nodes
        opp_true_base = [False] * k_nodes
        opp_true_val_near = [0.0] * k_nodes
        opp_transit_here = [0.0] * k_nodes

        # Track fresh combat units born in (tick - 336, tick] for reinforcement routing
        fresh_reinf_moves: list[tuple[float, float, float, float]] = []

        # Evaluate units alive at `tick` (plus newly spawned transit/halls up to `t_fut`)
        for tag, cur_now, ax0, ay0, born in own_live:
            u = active_by_tag[tag]
            died = u[3]
            if died is not None and died <= t_fut:
                continue
            cur_f = PME._unit_type_at(u[4], u[7], t_fut)
            fx, fy = _pos_at(tag, t_fut, u[5], u[6])
            val = PME.COMBAT_UNIT_VALUE.get(cur_f, 0.0)
            is_combat = val > 0.0 and cur_f not in PME.STATIC_DEF_TYPES
            is_transit = cur_f in TRANSIT_NODE_TYPES
            is_fresh = is_combat and (tick - OPS_LOOKAHEAD_15S < born <= tick)
            is_rally_new = is_combat and (tick - OPS_LOOKAHEAD_20S < born <= tick)

            if is_fresh and (died is None or died > t_reinf):
                rx, ry = _pos_at(tag, t_fut if schema_version >= 4 else t_reinf, u[5], u[6])
                fresh_reinf_moves.append((ax0, ay0, rx, ry))

            if not (is_combat or is_transit or cur_f in SPOTTER_UNIT_TYPES):
                continue

            for ni in range(k_nodes):
                nx, ny = node_xy[ni]
                d_f = math.hypot(fx - nx, fy - ny)
                if d_f <= 16.0:
                    if is_combat:
                        own_val_fut[ni] += val
                        if math.hypot(ax0 - nx, ay0 - ny) > 18.0:
                            own_delta_in[ni] += val
                        if is_rally_new:
                            own_new_rally_cnt[ni] += 1
                    if is_transit and d_f <= 16.0:
                        own_transit_fut[ni] = 1.0
                    if cur_f in SPOTTER_UNIT_TYPES and d_f <= 12.0 and math.hypot(ax0 - nx, ay0 - ny) > 14.0:
                        own_spotter_cnt[ni] += 1
                        own_spotter_val[ni] += val

        # Also check enemy true bases, enemy threats near own bases, and enemy transit arriving in [tick, t_fut]
        for tag, cur_now, ex0, ey0, _ in opp_live:
            u = active_by_tag[tag]
            died = u[3]
            t_q = t_fut if (died is None or died > t_fut) else tick
            cur_q = PME._unit_type_at(u[4], u[7], t_q)
            ex, ey = _pos_at(tag, t_q, u[5], u[6])
            val = PME.COMBAT_UNIT_VALUE.get(cur_q, 0.0)
            is_e_combat = val > 0.0 and cur_q not in PME.STATIC_DEF_TYPES
            is_e_transit = cur_q in TRANSIT_NODE_TYPES
            for ni in range(k_nodes):
                nx, ny = node_xy[ni]
                d = math.hypot(ex - nx, ey - ny)
                if d <= 16.0:
                    if cur_q in PME.TOWNHALL_TYPES and d <= 12.0:
                        opp_true_base[ni] = True
                    if is_e_combat:
                        opp_true_val_near[ni] += val
                    if is_e_transit:
                        opp_transit_here[ni] = 1.0

        # Check newly-spawned transit structures (e.g. NydusCanal popping during (tick, t_fut])
        p_scan = born_ptr
        while p_scan < len(units_by_born) and units_by_born[p_scan][2] <= t_fut:
            u_new = units_by_born[p_scan]
            if u_new[4] in TRANSIT_NODE_TYPES:
                ux, uy = u_new[5], u_new[6]
                for ni in range(k_nodes):
                    nx, ny = node_xy[ni]
                    if math.hypot(ux - nx, uy - ny) <= 18.0:
                        if u_new[1] == our_side:
                            own_transit_fut[ni] = 1.0
                        elif u_new[1] == opp_side:
                            opp_transit_here[ni] = 1.0
            p_scan += 1

        # Deaths in (tick, t_fut] mapped to nodes
        d_lo_f = bisect.bisect_right(death_ticks, tick)
        d_hi_f = bisect.bisect_right(death_ticks, t_fut)
        combat_here = [0.0] * k_nodes
        opp_w_killed = [0] * k_nodes
        own_loss_here = [0.0] * k_nodes
        for di in range(d_lo_f, d_hi_f):
            _, o_d, cur_d, dx, dy, val_d = deaths_sorted[di]
            if val_d <= 0.0:
                continue
            best_ni = -1
            best_d = 18.0
            for ni in range(k_nodes):
                d = math.hypot(dx - node_xy[ni][0], dy - node_xy[ni][1])
                if d < best_d:
                    best_d = d
                    best_ni = ni
            if best_ni >= 0:
                combat_here[best_ni] += val_d
                if o_d == opp_side and cur_d in PME.WORKER_TYPES:
                    opp_w_killed[best_ni] += 1
                if o_d == our_side:
                    own_loss_here[best_ni] += val_d

        y_t = [0] * n_tasks
        y_v = [False] * n_tasks

        # Task 0: main_push
        best_mp_i = -1
        best_mp_sc = 0.0
        for ni in range(k_nodes):
            if node_d_home[ni] < 20.0:
                continue
            engaged = combat_here[ni] >= 150.0 and own_val_fut[ni] >= 400.0
            staging_fwd = own_val_fut[ni] >= 1000.0 and node_d_opp[ni] < 0.75 * main_dist
            if engaged or staging_fwd:
                sc = own_val_fut[ni] + 1.5 * combat_here[ni]
                if sc > best_mp_sc:
                    best_mp_sc = sc
                    best_mp_i = ni
        if best_mp_i >= 0:
            y_t[0] = best_mp_i
            y_v[0] = True

        # Task 1: flank_backstab (distinct secondary front / pincer / side-lane drop)
        best_fl_i = -1
        best_fl_sc = 0.0
        for ni in range(k_nodes):
            if node_is_own_base[ni]:
                continue
            if best_mp_i >= 0:
                if ni == best_mp_i:
                    continue
                if math.hypot(node_xy[ni][0] - node_xy[best_mp_i][0], node_xy[ni][1] - node_xy[best_mp_i][1]) < 18.0:
                    continue
                if (
                    node_d_opp[ni] <= 0.80 * main_dist
                    and (
                        (own_val_fut[ni] >= 250.0 and (combat_here[ni] >= 100.0 or own_transit_fut[ni] > 0.5))
                        or (own_val_fut[ni] >= 400.0 and node_flank[ni] >= 0.30)
                    )
                ):
                    sc = own_val_fut[ni] + 2.0 * combat_here[ni] + 400.0 * own_transit_fut[ni]
                    if sc > best_fl_sc:
                        best_fl_sc = sc
                        best_fl_i = ni
            else:
                if (
                    node_flank[ni] >= 0.35
                    and node_d_opp[ni] <= 0.70 * main_dist
                    and own_val_fut[ni] >= 300.0
                    and (combat_here[ni] >= 100.0 or own_transit_fut[ni] > 0.5)
                ):
                    sc = own_val_fut[ni] + 2.0 * combat_here[ni] + 400.0 * own_transit_fut[ni]
                    if sc > best_fl_sc:
                        best_fl_sc = sc
                        best_fl_i = ni
        if best_fl_i >= 0:
            y_t[1] = best_fl_i
            y_v[1] = True

        # Task 2: runby_target (harass/runby/drop/Nydus into enemy economy)
        best_rb_i = -1
        best_rb_sc = 0.0
        for ni in range(k_nodes):
            if node_is_own_base[ni] or node_is_choke[ni]:
                continue
            is_e_econ = opp_true_base[ni] or node_is_seen_e_base[ni]
            if not is_e_econ:
                continue
            is_worker_raid = opp_w_killed[ni] >= 2
            is_small_raid = (
                100.0 <= own_val_fut[ni] <= 0.45 * max(own_army_val, 800.0)
                and (combat_here[ni] >= 100.0 or own_transit_fut[ni] > 0.5)
            )
            is_transit_hit = own_transit_fut[ni] > 0.5
            if is_worker_raid or is_small_raid or is_transit_hit:
                seen_mult = 1.25 if (schema_version >= 4 and node_is_seen_e_base[ni]) else 1.0
                sc = seen_mult * (400.0 * opp_w_killed[ni] + combat_here[ni] + 500.0 * own_transit_fut[ni])
                if sc > best_rb_sc:
                    best_rb_sc = sc
                    best_rb_i = ni
        if best_rb_i >= 0:
            y_t[2] = best_rb_i
            y_v[2] = True

        # Task 3: rally_hub (where newly produced combat units & staging army gather)
        best_rl_i = -1
        best_rl_sc = 0.0
        for ni in range(k_nodes):
            if not (node_is_own_base[ni] or node_is_fwd_rally[ni]):
                continue
            if schema_version >= 4:
                if own_new_rally_cnt[ni] >= 2 or own_val_fut[ni] >= 400.0:
                    fwd_bonus = 1.45 if node_is_fwd_rally[ni] else 1.0
                    sc = (own_val_fut[ni] / 120.0 + own_new_rally_cnt[ni]) * fwd_bonus
                    if sc > best_rl_sc:
                        best_rl_sc = sc
                        best_rl_i = ni
            elif own_new_rally_cnt[ni] >= 2:
                # Prefer forward rally bases over back-corner main when counts are comparable
                fwd_bonus = 1.25 if node_is_fwd_rally[ni] else 1.0
                sc = own_new_rally_cnt[ni] * fwd_bonus + 0.0005 * own_val_fut[ni]
                if sc > best_rl_sc:
                    best_rl_sc = sc
                    best_rl_i = ni
        if best_rl_i >= 0:
            y_t[3] = best_rl_i
            y_v[3] = True

        # Task 4: defend_anchor (own base under threat / enemy drop / Nydus where pro defends)
        best_df_i = -1
        best_df_sc = 0.0
        for ni in range(k_nodes):
            if not node_is_own_base[ni]:
                continue
            under_threat = (
                opp_true_val_near[ni] >= 150.0
                or own_loss_here[ni] >= 100.0
                or opp_transit_here[ni] > 0.5
            )
            defended = own_val_fut[ni] >= 150.0 or own_delta_in[ni] >= 100.0
            if under_threat and defended:
                sc = own_loss_here[ni] + opp_true_val_near[ni] + 600.0 * opp_transit_here[ni]
                if sc > best_df_sc:
                    best_df_sc = sc
                    best_df_i = ni
        if best_df_i >= 0:
            y_t[4] = best_df_i
            y_v[4] = True

        # Task 5: spot_target (passive perimeter spotters + exp-blockers: Serral lings, Overlord spread,
        # Spotter Pylons/Depots, Sensor Towers, watchtower/unscouted exp spotters, Ling/Mine/StasisTrap blocks)
        spot_bonus_v2 = [0.0] * k_nodes
        if schema_version >= 2:
            own_hall_pts_t = [(ax, ay) for _, cur_h, ax, ay, _ in own_live if cur_h in PME.TOWNHALL_TYPES]
            if not own_hall_pts_t:
                own_hall_pts_t = [(hx, hy)]
            ev_lo_sp = bisect.bisect_right(own_event_ticks, tick)
            ev_hi_sp = bisect.bisect_right(own_event_ticks, t_fut)
            for ei in range(ev_lo_sp, ev_hi_sp):
                _, tn_e, ex_e, ey_e = own_events_sorted[ei]
                is_blk = tn_e in EXP_BLOCKER_UNIT_TYPES
                is_perim_bldg = tn_e == "SensorTower" or (
                    tn_e in ("Pylon", "SupplyDepot")
                    and min(math.hypot(ex_e - h_x, ey_e - h_y) for h_x, h_y in own_hall_pts_t) > 18.0
                )
                if not (is_blk or is_perim_bldg):
                    continue
                best_ni = -1
                best_d = 16.0
                for ni in range(k_nodes):
                    if node_is_own_base[ni]:
                        continue
                    d_n = math.hypot(ex_e - node_xy[ni][0], ey_e - node_xy[ni][1])
                    if d_n < best_d:
                        best_d = d_n
                        best_ni = ni
                if best_ni >= 0:
                    if is_blk and not opp_true_base[best_ni] and not node_is_choke[best_ni]:
                        spot_bonus_v2[best_ni] += 2.5
                    elif is_perim_bldg:
                        spot_bonus_v2[best_ni] += 2.0

        best_sp_i = -1
        best_sp_sc = 0.0
        for ni in range(k_nodes):
            if node_is_own_base[ni] or node_d_home[ni] < 25.0:
                continue
            sc = 0.0
            if 1 <= own_spotter_cnt[ni] <= 3 and own_spotter_val[ni] <= 350.0:
                stale_bonus = 1.5 if (tick - node_last_scouted[ni] >= 672) else 1.0
                choke_bonus = 1.3 if node_is_choke[ni] else 1.0
                sc += stale_bonus * choke_bonus * (1.0 + 0.1 * own_spotter_cnt[ni])
            sc += spot_bonus_v2[ni]
            if sc > best_sp_sc:
                best_sp_sc = sc
                best_sp_i = ni
        if best_sp_i >= 0:
            y_t[5] = best_sp_i
            y_v[5] = True

        if schema_version >= 2:
            # Task 6: active_recon_target (15s deep active recon: info Scanner Sweep, Changeling,
            # HallucinatedPhoenix, AdeptPhaseShift, Revelation, or deep Observer/Overseer/Overlord/Oracle/Reaper)
            recon_sc = [0.0] * k_nodes
            s_lo = bisect.bisect_right(info_scan_ticks, tick)
            s_hi = bisect.bisect_right(info_scan_ticks, t_reinf)
            for si in range(s_lo, s_hi):
                _, sx, sy = own_info_scans[si]
                best_ni = min(range(k_nodes), key=lambda i: math.hypot(sx - node_xy[i][0], sy - node_xy[i][1]))
                if not node_is_own_base[best_ni] and math.hypot(sx - node_xy[best_ni][0], sy - node_xy[best_ni][1]) <= 18.0:
                    recon_sc[best_ni] += 3.0
            r_lo = bisect.bisect_right(rev_cmd_ticks, tick)
            r_hi = bisect.bisect_right(rev_cmd_ticks, t_reinf)
            for ri in range(r_lo, r_hi):
                _, rx_c, ry_c = own_rev_cmds[ri]
                best_ni = min(range(k_nodes), key=lambda i: math.hypot(rx_c - node_xy[i][0], ry_c - node_xy[i][1]))
                if not node_is_own_base[best_ni] and math.hypot(rx_c - node_xy[best_ni][0], ry_c - node_xy[best_ni][1]) <= 18.0:
                    recon_sc[best_ni] += 2.5
            for tag_r, cur_r, ax0, ay0, _ in own_live:
                is_active_tag = cur_r in PME.CHANGELING_TYPES or cur_r in ("HallucinatedPhoenix", "AdeptPhaseShift")
                is_deep_unit = cur_r in DEEP_RECON_UNIT_TYPES
                if not (is_active_tag or is_deep_unit):
                    continue
                u_r = active_by_tag[tag_r]
                t_q_r = t_reinf if (u_r[3] is None or u_r[3] > t_reinf) else max(tick, u_r[3] - 4)
                fx_r, fy_r = _pos_at(tag_r, t_q_r, u_r[5], u_r[6])
                for ni in range(k_nodes):
                    if node_is_own_base[ni]:
                        continue
                    d_end = math.hypot(fx_r - node_xy[ni][0], fy_r - node_xy[ni][1])
                    d_beg = math.hypot(ax0 - node_xy[ni][0], ay0 - node_xy[ni][1])
                    if is_active_tag and d_end <= 16.0 and d_beg > 12.0:
                        recon_sc[ni] += 2.5
                    elif is_deep_unit and d_end <= 14.0 and d_beg > 14.0 and (tick - node_last_scouted[ni]) >= OPS_LOOKAHEAD_15S:
                        t_sc_n = min(1.0, max(0, tick - node_last_scouted[ni]) / PME.FRESHNESS_DECAY_LOOPS)
                        recon_sc[ni] += 1.5 * (1.0 + t_sc_n)
            # Also newly born Changeling / HallucinatedPhoenix / AdeptPhaseShift heading toward a node in (tick, t_reinf]
            ev_lo_r = bisect.bisect_right(own_event_ticks, tick)
            ev_hi_r = bisect.bisect_right(own_event_ticks, t_reinf)
            for ei in range(ev_lo_r, ev_hi_r):
                _, tn_r, ex_r, ey_r = own_events_sorted[ei]
                if tn_r in PME.CHANGELING_TYPES or tn_r in ("HallucinatedPhoenix", "AdeptPhaseShift"):
                    best_ni = min(range(k_nodes), key=lambda i: math.hypot(ex_r - node_xy[i][0], ey_r - node_xy[i][1]))
                    if not node_is_own_base[best_ni] and math.hypot(ex_r - node_xy[best_ni][0], ey_r - node_xy[best_ni][1]) <= 20.0:
                        recon_sc[best_ni] += 2.0
            best_rc_i = max(range(k_nodes), key=lambda i: recon_sc[i])
            if recon_sc[best_rc_i] > 0.0:
                y_t[6] = best_rc_i
                y_v[6] = True

            # Task 7: next_expand_or_anchor_target (60s causal lookahead: next TownHall expansion or outer fortification)
            exp_sc = [0.0] * k_nodes
            fort_cnt = [0] * k_nodes
            t_exp_hi = min(end_tick, tick + OPS_LOOKAHEAD_60S)
            ev_lo_ex = bisect.bisect_right(own_event_ticks, tick)
            ev_hi_ex = bisect.bisect_right(own_event_ticks, t_exp_hi)
            for ei in range(ev_lo_ex, ev_hi_ex):
                _, tn_x, ex_x, ey_x = own_events_sorted[ei]
                is_th_x = tn_x in PME.TOWNHALL_TYPES
                is_pf_x = tn_x == "PlanetaryFortress"
                is_fort_x = tn_x in PME.STATIC_DEF_TYPES
                if not (is_th_x or is_fort_x):
                    continue
                best_ni = -1
                best_d = 16.0
                for ni in range(k_nodes):
                    if node_is_choke[ni]:
                        continue
                    d_n = math.hypot(ex_x - node_xy[ni][0], ey_x - node_xy[ni][1])
                    if d_n < best_d:
                        best_d = d_n
                        best_ni = ni
                if best_ni < 0:
                    continue
                if schema_version >= 4:
                    if is_th_x and not node_is_own_base[best_ni]:
                        exp_sc[best_ni] += 5.0
                    elif is_pf_x and node_d_home[best_ni] >= 24.0:
                        exp_sc[best_ni] += 3.0
                    elif is_fort_x and node_d_home[best_ni] >= 24.0:
                        fort_cnt[best_ni] += 1
                else:
                    if is_th_x and not node_is_own_base[best_ni]:
                        exp_sc[best_ni] += 3.0
                    elif is_fort_x and node_d_home[best_ni] >= 20.0:
                        exp_sc[best_ni] += 1.5
            if schema_version >= 4:
                for ni in range(k_nodes):
                    if fort_cnt[ni] >= 2:
                        exp_sc[ni] += 1.5 * fort_cnt[ni]
            best_ex_i = max(range(k_nodes), key=lambda i: exp_sc[i])
            if exp_sc[best_ex_i] > 0.0:
                y_t[7] = best_ex_i
                y_v[7] = True

        # Reinforcement routing mode (0=stream, 1=batch_hold, 2=divert_home)
        reinf_mode = 1
        reinf_valid = False
        if len(fresh_reinf_moves) >= 2 and own_army_val >= 400.0:
            reinf_valid = True
            diverted = False
            if best_df_i >= 0:
                dx_b, dy_b = node_xy[best_df_i]
                near_def = sum(
                    1 for _, _, rx, ry in fresh_reinf_moves if math.hypot(rx - dx_b, ry - dy_b) <= 22.0
                )
                if schema_version >= 4:
                    # Ground divert_home in observable home threat/recent attack + defensive response
                    home_alarm = (
                        float(nf[best_df_i, 9]) >= 0.075
                        or float(nf[best_df_i, 15]) >= 0.5
                        or home_threat_val >= 200.0
                    )
                    if home_alarm:
                        reinf_mode = 2  # divert_home
                        diverted = True
                elif near_def >= max(2, len(fresh_reinf_moves) // 2):
                    reinf_mode = 2  # divert_home
                    diverted = True
            if not diverted:
                if schema_version >= 4:
                    # v4: stream fires when our forward army is actively pushing (`best_mp_i >= 0`)
                    # OR fresh units advance toward the forward army / enemy main.
                    fwd_pts = [
                        (px, py, v)
                        for px, py, v in own_combat_pts
                        if math.hypot(px - hx, py - hy) >= 18.0
                    ]
                    fwd_val = sum(v for _, _, v in fwd_pts)
                    opp_deltas = sorted(
                        math.hypot(rx - ox, ry - oy) - math.hypot(ax0 - ox, ay0 - oy)
                        for ax0, ay0, rx, ry in fresh_reinf_moves
                    )
                    med_opp_delta = opp_deltas[len(opp_deltas) // 2]
                    stream_to_army = False
                    if fwd_val >= 500.0:
                        ac_x = sum(px * v for px, _, v in fwd_pts) / fwd_val
                        ac_y = sum(py * v for _, py, v in fwd_pts) / fwd_val
                        army_deltas = sorted(
                            math.hypot(rx - ac_x, ry - ac_y) - math.hypot(ax0 - ac_x, ay0 - ac_y)
                            for ax0, ay0, rx, ry in fresh_reinf_moves
                        )
                        med_army_delta = army_deltas[len(army_deltas) // 2]
                        if med_army_delta <= -5.0:
                            stream_to_army = True
                    active_push_flow = best_mp_i >= 0 and fwd_val >= 500.0
                    reinf_mode = (
                        0 if (active_push_flow or stream_to_army or (fwd_val >= 500.0 and med_opp_delta <= -7.0)) else 1
                    )
                else:
                    deltas = sorted(
                        math.hypot(rx - ox, ry - oy) - math.hypot(ax0 - ox, ay0 - oy)
                        for ax0, ay0, rx, ry in fresh_reinf_moves
                    )
                    med_delta = deltas[len(deltas) // 2]
                    reinf_mode = 0 if med_delta <= -12.0 else 1

        out_node_feats.append(nf)
        out_node_mask.append(nm)
        out_global.append(g_row)
        out_y_target.append(y_t)
        out_y_valid.append(y_v)
        out_y_reinf.append(reinf_mode)
        out_y_reinf_v.append(reinf_valid)

    if not out_node_feats:
        return _empty_ops_arrays(schema_version)
    base_res = (
        np.stack(out_node_feats, axis=0),
        np.stack(out_node_mask, axis=0),
        np.asarray(out_global, dtype=np.float32),
        np.asarray(out_y_target, dtype=np.int64),
        np.asarray(out_y_valid, dtype=np.bool_),
        np.asarray(out_y_reinf, dtype=np.int64),
        np.asarray(out_y_reinf_v, dtype=np.bool_),
    )
    if schema_version >= 3:
        n_rows = len(out_node_feats)
        v3_res = (
            *base_res,
            np.asarray(out_ticks, dtype=np.int32),
            np.full((n_rows,), matchup_id, dtype=np.int8),
            np.full((n_rows,), own_strat_id, dtype=np.int8),
            np.full((n_rows,), opp_strat_id, dtype=np.int8),
            np.asarray(out_milestones, dtype=np.uint8),
        )
        if schema_version >= 4:
            assert edge_mat_v4 is not None
            return (*v3_res, edge_mat_v4)
        return v3_res
    return base_res


def _empty_ops_arrays(
    schema_version: int = 1,
) -> tuple[Any, ...]:
    nf_dim = (
        NODE_FEAT_DIM_V5
        if schema_version >= 5
        else (
            NODE_FEAT_DIM_V4
            if schema_version >= 4
            else (
                NODE_FEAT_DIM_V3
                if schema_version >= 3
                else (NODE_FEAT_DIM_V2 if schema_version >= 2 else NODE_FEAT_DIM)
            )
        )
    )
    gf_dim = (
        GLOBAL_FEAT_DIM_V6
        if schema_version >= 6
        else (
            GLOBAL_FEAT_DIM_V3
            if schema_version >= 3
            else (GLOBAL_FEAT_DIM_V2 if schema_version >= 2 else GLOBAL_FEAT_DIM)
        )
    )
    n_tasks = NUM_TASKS_V2 if schema_version >= 2 else NUM_TASKS
    base = (
        np.zeros((0, MAX_NODES, nf_dim), dtype=np.float32),
        np.zeros((0, MAX_NODES), dtype=np.float32),
        np.zeros((0, gf_dim), dtype=np.float32),
        np.zeros((0, n_tasks), dtype=np.int64),
        np.zeros((0, n_tasks), dtype=np.bool_),
        np.zeros((0,), dtype=np.int64),
        np.zeros((0,), dtype=np.bool_),
    )
    if schema_version >= 3:
        v3_empty = (
            *base,
            np.zeros((0,), dtype=np.int32),
            np.zeros((0,), dtype=np.int8),
            np.zeros((0,), dtype=np.int8),
            np.zeros((0,), dtype=np.int8),
            np.zeros((0,), dtype=np.uint8),
        )
        if schema_version >= 4:
            return (*v3_empty, np.zeros((MAX_NODES, MAX_NODES, EDGE_FEAT_DIM_V4), dtype=np.float32))
        return v3_empty
    return base


def _ops_replay_worker(
    job: tuple[str, str, str, list[tuple[int, str]], int, str],
) -> tuple[str, str, list[tuple[Any, ...]]] | None:
    sha, sp, rpath_str, sides_info, schema_version, terrain_cache_str = job
    rpath = Path(rpath_str)
    parsed = _parse_ops_replay(rpath, parse_game_events=(schema_version >= 2))
    if parsed is None:
        return None
    terrain: MTC.MapTerrainGrid | None = None
    if schema_version >= 5 and terrain_cache_str:
        cdir = Path(terrain_cache_str)
        if (cdir / "index.json").is_file():
            terrain = MTC.MapTerrainCache(cdir).get_for_replay(rpath)
    sp_id = 0 if sp == "train" else 1
    persp: list[tuple[Any, ...]] = []
    for side_i, mu in sides_info:
        if len(mu) != 3 or mu[0] not in ("P", "T", "Z") or mu[2] not in ("P", "T", "Z"):
            continue
        res = _extract_ops_perspective(
            units=parsed["units"],
            pos_ticks_by_tag=parsed["pos_ticks"],
            pos_xy_by_tag=parsed["pos_xy"],
            econ_by_side=parsed["econ_by_side"],
            bases=parsed["bases"],
            watchtowers=parsed["watchtowers"],
            our_side=side_i,
            matchup=mu,
            end_tick=parsed["end_tick"],
            recon_cmds_by_side=parsed["recon_cmds_by_side"],
            upgrade_events_by_side=parsed.get("upgrade_events_by_side"),
            terrain=terrain,
            schema_version=schema_version,
        )
        nf = res[0]
        if len(nf) > 0:
            sp_arr = np.full((len(nf),), sp_id, dtype=np.int8)
            if schema_version >= 4:
                nf, nm, gf, yt, yv, yr, yrv, tk, mu_a, ost, epst, ms, edge_m = res
                persp.append((nf, nm, gf, yt, yv, yr, yrv, sp_arr, tk, mu_a, ost, epst, ms, edge_m))
            elif schema_version >= 3:
                nf, nm, gf, yt, yv, yr, yrv, tk, mu_a, ost, epst, ms = res
                persp.append((nf, nm, gf, yt, yv, yr, yrv, sp_arr, tk, mu_a, ost, epst, ms))
            else:
                nf, nm, gf, yt, yv, yr, yrv = res
                persp.append((nf, nm, gf, yt, yv, yr, yrv, sp_arr))
    if not persp:
        return None
    return sha, sp, persp


def build_ops_dataset(
    pro_manifest_path: Path,
    splits_path: Path,
    expansion_contacts_path: Path,
    out_npz: Path,
    *,
    summary_out: Path | None = None,
    exclude_shas: set[str] | None = None,
    max_pro_games: int = 0,
    workers: int = 8,
    schema_version: int = 1,
    terrain_cache_dir: Path | None = None,
) -> dict[str, Any]:
    """Build leak-free OpsPointer v1/v2 spatial graph dataset from train/val pro replays."""
    splits_map = json.loads(splits_path.read_text(encoding="utf-8"))
    reserved: set[str] = set()
    if expansion_contacts_path.is_file():
        ec = json.loads(expansion_contacts_path.read_text(encoding="utf-8"))
        for sc in ec.get("scenarios") or ():
            if sc.get("origin_match_id"):
                reserved.add(str(sc["origin_match_id"]))
    if exclude_shas:
        reserved |= set(exclude_shas)

    by_sha: dict[str, dict[str, Any]] = {}
    with pro_manifest_path.open("r", encoding="utf-8") as fh:
        for line in fh:
            if not line.strip():
                continue
            row = json.loads(line)
            sha = str(row.get("sha") or row.get("sha256") or "")
            sp = splits_map.get(sha)
            coh = str(row.get("cohort") or "")
            rpath = str(row.get("path") or row.get("replay") or "")
            coh_l = coh.lower()
            rpath_l = rpath.lower()
            year_val = int(row.get("year") or 0)
            if (
                not sha
                or sp not in ("train", "validation")
                or sha in reserved
                or "hsc28" in coh_l
                or "hsc28" in rpath_l
                or "blind" in coh_l
                or "blind" in rpath_l
                or year_val >= 2026
                or not rpath
                or not Path(rpath).is_file()
            ):
                continue
            side = int(row.get("side") or 0)
            mu = str(row.get("matchup") or "")
            entry = by_sha.setdefault(sha, {"sp": sp, "path": rpath, "sides": {}})
            if side in (1, 2) and len(mu) == 3:
                entry["sides"][side] = (side, mu)

    default_tcache = MTC._default_arena_root() / "eval-loop/runtime/map-terrain-cache"
    tcache_str = (
        str(terrain_cache_dir)
        if terrain_cache_dir is not None
        else (str(default_tcache) if default_tcache.is_dir() else "")
    )
    jobs: list[tuple[str, str, str, list[tuple[int, str]], int, str]] = []
    for sha in sorted(by_sha.keys()):
        entry = by_sha[sha]
        sides_list = [entry["sides"][k] for k in sorted(entry["sides"].keys())]
        if not sides_list:
            continue
        jobs.append((sha, entry["sp"], entry["path"], sides_list, schema_version, tcache_str))
        if max_pro_games > 0 and len(jobs) >= max_pro_games:
            break

    nf_p, nm_p, gf_p, yt_p, yv_p, yr_p, yrv_p, sp_p = [], [], [], [], [], [], [], []
    tk_p, mu_p, ost_p, epst_p, ms_p = [], [], [], [], []
    ge_p, gid_p = [], []
    used_shas: dict[str, str] = {}
    games_parsed = 0

    def _consume(res: tuple[str, str, list[tuple[Any, ...]]] | None) -> None:
        nonlocal games_parsed
        if res is None:
            return
        sha_r, sp_r, persp = res
        for item in persp:
            nf_p.append(item[0])
            nm_p.append(item[1])
            gf_p.append(item[2])
            yt_p.append(item[3])
            yv_p.append(item[4])
            yr_p.append(item[5])
            yrv_p.append(item[6])
            sp_p.append(item[7])
            if schema_version >= 3:
                tk_p.append(item[8])
                mu_p.append(item[9])
                ost_p.append(item[10])
                epst_p.append(item[11])
                ms_p.append(item[12])
            if schema_version >= 4:
                gid = len(ge_p)
                ge_p.append(item[13])
                gid_p.append(np.full((len(item[0]),), gid, dtype=np.int32))
        used_shas[sha_r] = sp_r
        games_parsed += 1

    if workers > 1 and len(jobs) > 4:
        with ProcessPoolExecutor(max_workers=min(workers, os.cpu_count() or 4)) as pool:
            for out in pool.map(_ops_replay_worker, jobs, chunksize=4):
                _consume(out)
    else:
        for job in jobs:
            _consume(_ops_replay_worker(job))

    if not nf_p:
        raise ValueError("No spatial ops graphs extracted from supplied pro replays")

    # Strict leakage guard
    for sha, sp in used_shas.items():
        if splits_map.get(sha) != sp or sp not in ("train", "validation"):
            raise ValueError(f"Split leakage detected on pro origin {sha}: {sp}")

    node_feats = np.concatenate(nf_p, axis=0)
    node_mask = np.concatenate(nm_p, axis=0)
    global_feats = np.concatenate(gf_p, axis=0)
    y_node_target = np.concatenate(yt_p, axis=0)
    y_node_valid = np.concatenate(yv_p, axis=0)
    y_reinforce_mode = np.concatenate(yr_p, axis=0)
    y_reinforce_valid = np.concatenate(yrv_p, axis=0)
    split = np.concatenate(sp_p, axis=0)

    nf_names = (
        NODE_FEATURE_NAMES_V5
        if schema_version >= 5
        else (
            NODE_FEATURE_NAMES_V4
            if schema_version >= 4
            else (
                NODE_FEATURE_NAMES_V3
                if schema_version >= 3
                else (NODE_FEATURE_NAMES_V2 if schema_version >= 2 else NODE_FEATURE_NAMES)
            )
        )
    )
    gf_names = (
        GLOBAL_FEATURE_NAMES_V6
        if schema_version >= 6
        else (
            GLOBAL_FEATURE_NAMES_V3
            if schema_version >= 3
            else (GLOBAL_FEATURE_NAMES_V2 if schema_version >= 2 else GLOBAL_FEATURE_NAMES)
        )
    )
    t_names = TASK_NAMES_V2 if schema_version >= 2 else TASK_NAMES
    n_tasks = len(t_names)

    save_kwargs: dict[str, Any] = {
        "node_feats": node_feats,
        "node_mask": node_mask,
        "global_feats": global_feats,
        "y_node_target": y_node_target,
        "y_node_valid": y_node_valid,
        "y_reinforce_mode": y_reinforce_mode,
        "y_reinforce_valid": y_reinforce_valid,
        "split": split,
        "node_feature_names": np.asarray(nf_names),
        "global_feature_names": np.asarray(gf_names),
        "task_names": np.asarray(t_names),
        "reinforce_names": np.asarray(REINFORCE_NAMES),
    }
    if schema_version >= 3:
        save_kwargs.update({
            "tick": np.concatenate(tk_p, axis=0),
            "matchup_id": np.concatenate(mu_p, axis=0),
            "own_strat_id": np.concatenate(ost_p, axis=0),
            "opp_strat_id": np.concatenate(epst_p, axis=0),
            "milestone_flags": np.concatenate(ms_p, axis=0),
            "strategy_names": np.asarray(PME.STRATEGY_ARCHETYPE_NAMES),
            "matchup_names": np.asarray(PME.MATCHUP_NAMES),
        })
    if schema_version >= 4:
        graph_edge_feats = np.stack(ge_p, axis=0).astype(np.float32)
        graph_id = np.concatenate(gid_p, axis=0)
        save_kwargs.update({
            "graph_edge_feats": graph_edge_feats,
            "graph_id": graph_id,
            "edge_feature_names": np.asarray(EDGE_FEATURE_NAMES_V4),
        })

    out_npz.parent.mkdir(parents=True, exist_ok=True)
    np.savez_compressed(out_npz, **save_kwargs)

    tr_m = split == 0
    va_m = split == 1
    valid_nodes_per_row = node_mask.sum(axis=1)
    reinf_counts = {
        REINFORCE_NAMES[i]: int(((y_reinforce_mode == i) & y_reinforce_valid).sum())
        for i in range(NUM_REINFORCE_MODES)
    }
    summary: dict[str, Any] = {
        "out_npz": str(out_npz),
        "schema_version": int(schema_version),
        "max_nodes": MAX_NODES,
        "node_feat_dim": len(nf_names),
        "global_feat_dim": len(gf_names),
        "num_tasks": n_tasks,
        "total_rows": len(node_feats),
        "train_rows": int(tr_m.sum()),
        "val_rows": int(va_m.sum()),
        "pro_games_parsed": games_parsed,
        "pro_train_games": sum(1 for v in used_shas.values() if v == "train"),
        "pro_val_games": sum(1 for v in used_shas.values() if v == "validation"),
        "mean_valid_nodes": round(float(valid_nodes_per_row.mean()), 2),
        "min_valid_nodes": int(valid_nodes_per_row.min()),
        "max_valid_nodes": int(valid_nodes_per_row.max()),
        "task_valid_counts": {
            t_names[t]: int(y_node_valid[:, t].sum()) for t in range(n_tasks)
        },
        "task_valid_rates": {
            t_names[t]: round(float(y_node_valid[:, t].mean()), 4) for t in range(n_tasks)
        },
        "reinforce_valid_rows": int(y_reinforce_valid.sum()),
        "reinforce_valid_rate": round(float(y_reinforce_valid.mean()), 4),
        "reinforce_counts": reinf_counts,
        "finite_check": bool(
            np.isfinite(node_feats).all()
            and np.isfinite(node_mask).all()
            and np.isfinite(global_feats).all()
        ),
        "target_in_mask_check": bool(
            all(
                bool((node_mask[y_node_valid[:, t], y_node_target[y_node_valid[:, t], t]] > 0.5).all())
                if y_node_valid[:, t].any()
                else True
                for t in range(n_tasks)
            )
        ),
        "leakage_audit": {
            "test_origins": 0,
            "reserved_origins": 0,
            "hsc28_origins": 0,
            "year_2026_plus": 0,
            "blind_origins": 0,
        },
    }
    if schema_version >= 3:
        tk_a = save_kwargs["tick"]
        ost_a = save_kwargs["own_strat_id"]
        summary["v3_stratification"] = {
            "window_counts": {
                wn: int(((tk_a >= lo) & (tk_a < hi)).sum()) for wn, lo, hi in PME.PROGRESSION_WINDOWS
            },
            "own_strategy_counts": {
                PME.STRATEGY_ARCHETYPE_NAMES[i]: int((ost_a == i).sum())
                for i in range(len(PME.STRATEGY_ARCHETYPE_NAMES))
                if int((ost_a == i).sum()) > 0
            },
        }
    if schema_version >= 4:
        ge_a = save_kwargs["graph_edge_feats"]
        summary["edge_feat_dim"] = EDGE_FEAT_DIM_V4
        summary["num_unique_graphs"] = int(len(ge_a))
        summary["finite_check"] = bool(summary["finite_check"] and np.isfinite(ge_a).all())
    if summary_out is not None:
        summary_out.parent.mkdir(parents=True, exist_ok=True)
        summary_out.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    return summary


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--pro-manifest", type=Path, required=True, help="Path to professional.jsonl")
    ap.add_argument("--splits", type=Path, required=True, help="Path to splits.json")
    ap.add_argument("--expansion-contacts", type=Path, required=True, help="Path to expansion_contacts.json")
    ap.add_argument("--out-npz", type=Path, required=True, help="Output compressed NPZ dataset path")
    ap.add_argument("--summary-out", type=Path, default=None, help="Optional JSON summary path")
    ap.add_argument("--schema-version", type=int, choices=(1, 2, 3, 4, 5, 6), default=1, help="OpsPointer schema version (1..6)")
    ap.add_argument("--terrain-cache-dir", type=Path, default=None, help="Optional offline map terrain cache dir for schema v5")
    ap.add_argument("--max-pro-games", type=int, default=0, help="Optional cap on pro games (0 = all train/val)")
    ap.add_argument("--workers", type=int, default=8, help="Worker processes")
    args = ap.parse_args(argv)

    summary = build_ops_dataset(
        args.pro_manifest,
        args.splits,
        args.expansion_contacts,
        args.out_npz,
        summary_out=args.summary_out,
        max_pro_games=args.max_pro_games,
        workers=args.workers,
        schema_version=args.schema_version,
        terrain_cache_dir=args.terrain_cache_dir,
    )
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
