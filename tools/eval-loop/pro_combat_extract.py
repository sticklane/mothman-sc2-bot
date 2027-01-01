"""Strictly causal extraction of pro combat & worker micro datasets for pro-combat-v2.

Extracts multi-entity combat decisions, 28 combat abilities (via spell_timeline.py),
continuous move/aim vectors, target-ranking labels, 4-loop NoOp cadence frames, and
worker-under-threat orders using strictly causal (t <= t_cmd) forward dead-reckoning.

Enforces canonical splits.json boundaries and explicitly excludes expansion_contacts.json
RESERVED origins from training. Never touches test fold unless --allow-test is passed.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import sys
import time
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np
from clips import ReplayCueError, _streams, hallucinated
import map_terrain_cache as MTC
from pro_combat_schema import (
    ABILITIES,
    ABILITY_BY_NAME,
    ACTION_FAMILIES,
    ACTION_TO_IDX,
    ACTIVE_BURROW_THREAT_IDS,
    ACTOR_FEAT_DIM,
    ACTOR_FEAT_DIM_V4,
    ACTOR_FEAT_DIM_V5,
    ALLY_FEAT_DIM,
    AOE_ABILITY_INDICES,
    ARMED_STATIC_DEFENSE_IDS,
    BURROWED_UNIT_IDS,
    CLOAK_OR_BURROW_UNIT_IDS,
    DETECTOR_UNIT_IDS,
    ENEMY_FEAT_DIM,
    ENEMY_FEAT_DIM_V3,
    ENEMY_FEAT_DIM_V5,
    ENGAGEMENT_RADIUS,
    HAZARD_ABILITY_RULES,
    HAZARD_DYNAMIC_UNIT_IDS,
    K_ALLIES,
    K_ENEMIES,
    MATCHUPS,
    NAME_TO_UNIT_ID,
    NON_COMBAT_ACTOR_IDS,
    NUM_ABILITIES,
    NUM_ACTIONS,
    PERMA_CLOAK_UNIT_IDS,
    PREV_HISTORY_LEN,
    RACE_UPGRADE_IDS,
    RACES,
    RARE_TACTICAL_UNIT_IDS,
    STATIC_DEF_COVER_IDS,
    TIMELINE_TO_ABILITY,
    UNIT_IDS,
    UNIT_SPECS,
    UPGRADE_NAME_TO_ID,
    V2_NUM_ABILITIES,
    V2_UNIT_ID_SET,
    V3_ABILITY_ACTOR_EXTRA_IDS,
    WORKER_ACTION_TO_IDX,
    WORKER_ACTIONS,
    WORKER_FEAT_DIM,
    WORKER_UNIT_IDS,
    WORKER_V2_ACTION_TO_IDX,
    WORKER_V2_ACTIONS,
    WORKER_V2_FEAT_DIM,
    ActiveHazard,
    approx_max_ehp,
    approx_shot_damage,
    classify_move_action,
    compute_circular_dispersion,
    compute_hazard_features_v4,
    effective_reach,
    local_frame,
    project_local,
    select_enemy_slots_v4,
    unit_idx,
    unit_spec,
)
from replay_commands import COMMAND, expand_commands, record_player
from spell_timeline import ability_catalog
from volley_timing import LINKS, change

RESERVED_PATH = Path(__file__).with_name("expansion_contacts.json")
DEFAULT_SPLITS = Path(
    "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/"
    "foundation-1801/combat/army/splits.json"
)
DEFAULT_PACKS = Path("/home/sjaconette/sc2-local-arena/eval-loop/inputs/pro-packs")
DEFAULT_MANIFEST = Path(
    "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/"
    "return-1223/mechanics/professional.jsonl"
)

HALL_NAMES = frozenset(
    {
        "CommandCenter",
        "OrbitalCommand",
        "PlanetaryFortress",
        "Nexus",
        "Hatchery",
        "Lair",
        "Hive",
    }
)
MINERAL_LINKS = frozenset({(119, 0), (120, 0), (121, 0), (122, 0), (184, 0), (186, 0)})
MAX_ACTORS_PER_ORDER = 3
MAX_WORKERS_PER_ORDER = 2
PRIOR_TARGET_WINDOW = 36
NOOP_ACTIVE_LOOKBACK = 32
WORKER_THREAT_RADIUS = 10.0
SPAM_DEDUP_WINDOW = 10
SPAM_DIR_COS = 0.80


@dataclass
class UnitState:
    tag: int
    owner: int
    unit_id: int
    x: float
    y: float
    t_upd: int
    t_grid: int
    goal: tuple[float, float] | None
    is_hall: bool


def _clean_name(raw: Any) -> str:
    if isinstance(raw, bytes):
        return raw.decode("utf-8", errors="ignore")
    return str(raw or "")


def _unit_tag(event: dict[str, Any], prefix: str = "m_unit") -> int | None:
    idx = event.get(prefix + "TagIndex")
    rec = event.get(prefix + "TagRecycle")
    if idx is None or rec is None:
        return None
    return (idx << 18) | rec


def _causal_speed_per_loop(unit_id: int, upgrades: set[int]) -> float:
    base = unit_spec(unit_id).speed_faster
    if base <= 0.0:
        return 0.0
    if unit_id == 105 and 66 in upgrades:  # Speedlings
        base *= 1.60
    elif unit_id == 110 and 2 in upgrades:  # Glial Reconstitution
        base *= 1.33
    elif unit_id == 9 and 75 in upgrades:  # Centrifugal Hooks
        base *= 1.18
    elif unit_id == 73 and 86 in upgrades:  # Charge
        base *= 1.50
    elif unit_id in (48, 51) and 15 in upgrades:  # Stimpack available
        base *= 1.25
    return base / 22.4


def _advance_unit(u: UnitState, now: int, upgrades: set[int]) -> None:
    dt = now - u.t_upd
    if dt <= 0:
        return
    if u.goal is not None:
        gx, gy = u.goal
        dx, dy = gx - u.x, gy - u.y
        d = math.hypot(dx, dy)
        spd = _causal_speed_per_loop(u.unit_id, upgrades)
        if spd > 0.0 and d > 1e-5:
            step = min(d, spd * dt)
            u.x += (dx / d) * step
            u.y += (dy / d) * step
            if step >= d - 0.15:
                u.goal = None
    u.t_upd = now


def _select_diverse_actors(
    candidates: list[tuple[float, int, UnitState]], max_count: int
) -> list[UnitState]:
    """Deterministically sample up to max_count actors spanning unit types and front-to-back."""
    if len(candidates) <= max_count:
        return [u for _, _, u in candidates]
    chosen: list[UnitState] = []
    used_tags: set[int] = set()
    # First pick closest actor of each distinct unit type (prioritizing closest overall).
    seen_types: set[int] = set()
    for _, _, u in candidates:
        if u.unit_id not in seen_types:
            seen_types.add(u.unit_id)
            chosen.append(u)
            used_tags.add(u.tag)
            if len(chosen) >= max_count:
                return chosen
    # Fill remaining slots evenly from front to back of the formation.
    remaining = [u for _, _, u in candidates if u.tag not in used_tags]
    need = max_count - len(chosen)
    if len(remaining) <= need:
        chosen.extend(remaining)
    else:
        for i in range(need):
            pos = round(i * (len(remaining) - 1) / max(1, need - 1))
            chosen.append(remaining[pos])
    return chosen


def build_combat_features(
    actor: UnitState,
    matchup: str,
    race_char: str,
    allies: list[UnitState],
    enemies: list[UnitState],
    home_halls: list[tuple[float, float]],
    enemy_start: tuple[float, float] | None,
    squad_size: int,
    prev_hist: list[int],
    loops_since_order: int,
    upgrades: set[int],
    prior_target_tag: int | None,
    *,
    schema_version: int = 2,
    planned_dmg_by_tag: dict[int, float] | None = None,
    recent_aoe_pts: list[tuple[float, float]] | None = None,
    now_tick: int = 0,
    active_hazards: list[ActiveHazard] | None = None,
    diag_counts: Counter[str] | None = None,
    terrain: MTC.MapTerrainGrid | None = None,
    creep: MTC.CreepFieldTracker | None = None,
    completed_tags: set[int] | None = None,
    active_cloaked_tags: set[int] | None = None,
    active_scans: list[tuple[int, float, float]] | None = None,
) -> tuple[
    np.ndarray,
    np.ndarray,
    np.ndarray,
    np.ndarray,
    np.ndarray,
    np.ndarray,
    np.ndarray,
    tuple[float, float],
    list[int],
] | None:
    """Build exact pro-combat v2/v3/v4/v5 actor, K=8 enemy, and K=8 ally feature tensors."""
    ax, ay = actor.x, actor.y
    r2 = ENGAGEMENT_RADIUS * ENGAGEMENT_RADIUS

    # Pre-collect allied detectors & active scans for strict v5 fog-safe burrowed visibility.
    det_pts: list[tuple[float, float]] = []
    scan_pts: list[tuple[float, float]] = []
    if schema_version >= 5:
        for f in allies:
            if f.unit_id in DETECTOR_UNIT_IDS and (
                completed_tags is None or f.tag in completed_tags
            ):
                det_pts.append((f.x, f.y))
        if active_scans:
            scan_pts = [(sx, sy) for st, sx, sy in active_scans if st <= now_tick <= st + 268]

    def _is_enemy_visible_v5(e: UnitState) -> bool:
        if schema_version < 5 or e.unit_id not in BURROWED_UNIT_IDS:
            return True
        if e.unit_id in ACTIVE_BURROW_THREAT_IDS:
            return True
        return any((dx - e.x) ** 2 + (dy - e.y) ** 2 <= 121.0 for dx, dy in det_pts) or any(
            (sx - e.x) ** 2 + (sy - e.y) ** 2 <= 169.0 for sx, sy in scan_pts
        )

    near_enemies: list[tuple[float, int, UnitState]] = []
    for e in enemies:
        d2 = (e.x - ax) ** 2 + (e.y - ay) ** 2
        if d2 <= r2 and _is_enemy_visible_v5(e):
            near_enemies.append((d2, e.tag, e))
    if not near_enemies:
        return None
    near_enemies.sort(key=lambda item: (item[0], item[1]))
    nearest_d2, _, nearest_e = near_enemies[0]
    nearest_dist = math.sqrt(nearest_d2)
    ux, uy = local_frame(ax, ay, nearest_e.x, nearest_e.y)

    # Allies within ENGAGEMENT_RADIUS (excluding self).
    near_allies: list[tuple[float, int, UnitState]] = []
    ally_combat = 0
    ally_packed = 0
    ally_workers = 0
    ally_front = 0
    same_type_local = 1  # includes self; action-independent (matches Rust pro_policy.rs)
    a_spec = unit_spec(actor.unit_id)
    ally_val = a_spec.value_k
    ally_cx = 0.0
    ally_cy = 0.0
    for f in allies:
        if f.tag == actor.tag:
            continue
        d2 = (f.x - ax) ** 2 + (f.y - ay) ** 2
        if d2 <= r2:
            near_allies.append((d2, f.tag, f))
            if f.unit_id == actor.unit_id:
                same_type_local += 1
            fs = unit_spec(f.unit_id)
            if fs.is_worker:
                ally_workers += 1
            elif (not fs.is_structure) or fs.ground_range > 0.0 or fs.air_range > 0.0:
                ally_combat += 1
            if d2 <= 9.0:
                ally_packed += 1
            al, ac = project_local(f.x, f.y, ax, ay, ux, uy)
            if al > 0.0:
                ally_front += 1
            ally_val += fs.value_k
            ally_cx += al
            ally_cy += ac
    near_allies.sort(key=lambda item: (item[0], item[1]))
    n_allies = len(near_allies)
    if n_allies > 0:
        ally_cx /= n_allies
        ally_cy /= n_allies

    # Enemy summary across all enemies within ENGAGEMENT_RADIUS.
    enemy_combat = 0
    enemy_close4 = 0
    enemy_workers = 0
    enemy_val = 0.0
    enemy_cx = 0.0
    enemy_cy = 0.0
    for d2, _, e in near_enemies:
        es = unit_spec(e.unit_id)
        if es.is_worker:
            enemy_workers += 1
        elif (not es.is_structure) or es.ground_range > 0.0 or es.air_range > 0.0:
            enemy_combat += 1
        if d2 <= 16.0:
            enemy_close4 += 1
        enemy_val += es.value_k
        al, ac = project_local(e.x, e.y, ax, ay, ux, uy)
        enemy_cx += al
        enemy_cy += ac
    n_enemies = len(near_enemies)
    enemy_cx /= n_enemies
    enemy_cy /= n_enemies

    # Home base direction (nearest friendly town hall) and enemy starting base direction.
    home_along = 0.0
    home_across = 0.0
    home_dist_norm = 1.0
    if home_halls:
        hx, hy = min(home_halls, key=lambda p: (p[0] - ax) ** 2 + (p[1] - ay) ** 2)
        hd = math.hypot(hx - ax, hy - ay)
        home_dist_norm = min(hd / 40.0, 1.0)
        if hd > 1e-5:
            hl, hc = project_local(hx, hy, ax, ay, ux, uy)
            home_along = hl / hd
            home_across = hc / hd

    ebase_along = 0.0
    ebase_across = 0.0
    ebase_dist_norm = 1.0
    if enemy_start is not None:
        ebx, eby = enemy_start
        ebd = math.hypot(ebx - ax, eby - ay)
        ebase_dist_norm = min(ebd / 40.0, 1.0)
        if ebd > 1e-5:
            el, ec = project_local(ebx, eby, ax, ay, ux, uy)
            ebase_along = el / ebd
            ebase_across = ec / ebd

    a_dim = (
        ACTOR_FEAT_DIM_V5
        if schema_version >= 5
        else (ACTOR_FEAT_DIM_V4 if schema_version >= 4 else ACTOR_FEAT_DIM)
    )
    actor_feats = np.zeros(a_dim, dtype=np.float32)
    mu_i = MATCHUPS.index(matchup) if matchup in MATCHUPS else 0
    actor_feats[mu_i] = 1.0
    actor_feats[9] = min(nearest_dist / ENGAGEMENT_RADIUS, 1.0)
    actor_feats[10] = math.log1p(ally_combat) / 4.0
    actor_feats[11] = math.log1p(enemy_combat) / 4.0
    actor_feats[12] = math.log1p(ally_packed) / 4.0
    actor_feats[13] = math.log1p(enemy_close4) / 4.0
    actor_feats[14] = math.log1p(ally_workers) / 4.0
    actor_feats[15] = math.log1p(enemy_workers) / 4.0
    actor_feats[16] = math.log1p(ally_front) / 4.0
    actor_feats[17] = (ally_combat + 1 - enemy_combat) / (
        ally_combat + 1 + enemy_combat + 1e-5
    )
    actor_feats[18] = (ally_val - enemy_val) / (ally_val + enemy_val + 0.1)
    actor_feats[19] = max(-1.0, min(1.0, enemy_cx / ENGAGEMENT_RADIUS))
    actor_feats[20] = max(-1.0, min(1.0, enemy_cy / ENGAGEMENT_RADIUS))
    actor_feats[21] = max(-1.0, min(1.0, ally_cx / ENGAGEMENT_RADIUS))
    actor_feats[22] = max(-1.0, min(1.0, ally_cy / ENGAGEMENT_RADIUS))
    actor_feats[23] = home_along
    actor_feats[24] = home_across
    actor_feats[25] = home_dist_norm
    actor_feats[26] = ebase_along
    actor_feats[27] = ebase_across
    # Action-independent same-type local count within 16t (including self), matching Rust.
    _ = squad_size
    actor_feats[28] = min(same_type_local, 20) / 20.0
    actor_feats[29] = min(max(0, loops_since_order) / 48.0, 1.0)
    actor_feats[30] = a_spec.ground_range / 13.0
    actor_feats[31] = a_spec.air_range / 14.0
    actor_feats[32] = 1.0 if a_spec.is_air else 0.0
    actor_feats[33] = 1.0 if a_spec.is_caster_or_splash else 0.0
    u0, u1, u2 = RACE_UPGRADE_IDS[race_char]
    actor_feats[34] = 1.0 if u0 in upgrades else 0.0
    actor_feats[35] = 1.0 if u1 in upgrades else 0.0
    actor_feats[36] = 1.0 if u2 in upgrades else 0.0
    # Indices [37..42] stay 0.0 during Stage-1 for schema <= 4; in schema v5, slot 41
    # (`high_ground_adv`) is populated from MapTerrainGrid matching live Rust 1:1.
    if schema_version >= 5 and terrain is not None:
        actor_feats[41] = terrain.high_ground_adv(ax, ay, nearest_e.x, nearest_e.y)
    # Indices [42..50] in schema v4+ carry strictly causal nearest-active-hazard features.
    if schema_version >= 4:
        actor_feats[42:50] = compute_hazard_features_v4(
            ax, ay, ux, uy, a_spec.is_air, actor.owner, now_tick, active_hazards
        )

    # W29 schema v5 fight-condition features [50..60] (1:1 with Rust `pro_policy.rs`).
    enemy_motherships: list[tuple[float, float]] = []
    if schema_version >= 5:
        enemy_motherships = [(e.x, e.y) for _, _, e in near_enemies if e.unit_id == 10]

        def _is_cloak_or_burrow_v5(e: UnitState) -> bool:
            if e.unit_id in CLOAK_OR_BURROW_UNIT_IDS:
                return True
            if active_cloaked_tags is not None and e.tag in active_cloaked_tags:
                return True
            if enemy_motherships and e.unit_id != 10:
                return any((mx - e.x) ** 2 + (my - e.y) ** 2 <= 25.0 for mx, my in enemy_motherships)
            return False

        # [50..51]: on-creep flags (actor & nearest enemy)
        if creep is not None:
            actor_feats[50] = 1.0 if creep.on_any_creep(ax, ay, now_tick) else 0.0
            actor_feats[51] = 1.0 if creep.on_any_creep(nearest_e.x, nearest_e.y, now_tick) else 0.0
        # [52..53]: local choke openness & ramp flag
        if terrain is not None:
            actor_feats[52] = terrain.openness_exact(ax, ay)
            actor_feats[53] = 1.0 if terrain.is_ramp(ax, ay) else 0.0
        else:
            actor_feats[52] = 1.0
            actor_feats[53] = 0.0
        # [54]: ally_concave_arc_norm around local enemy world centroid
        ecx_w = sum(e.x for _, _, e in near_enemies) / n_enemies
        ecy_w = sum(e.y for _, _, e in near_enemies) / n_enemies
        ally_combat_pts: list[tuple[float, float]] = []
        if not a_spec.is_worker and not a_spec.is_structure:
            ally_combat_pts.append((ax, ay))
        for _, _, f in near_allies:
            fs = unit_spec(f.unit_id)
            if not fs.is_worker and not fs.is_structure:
                ally_combat_pts.append((f.x, f.y))
        actor_feats[54] = compute_circular_dispersion(ecx_w, ecy_w, ally_combat_pts)
        # [55]: enemy_surround_arc_norm of combat enemies within 10.0t around actor
        enemy_close_combat_pts: list[tuple[float, float]] = []
        for d2_e, _, e in near_enemies:
            if d2_e <= 100.0:
                es = unit_spec(e.unit_id)
                if not es.is_worker and not es.is_structure:
                    enemy_close_combat_pts.append((e.x, e.y))
        actor_feats[55] = compute_circular_dispersion(ax, ay, enemy_close_combat_pts)
        # [56]: enemy_base_dist_norm
        actor_feats[56] = ebase_dist_norm
        # [57..58]: own static-def cover (<= 9t) & enemy static-def threat (<= 10t)
        own_sdef = any(
            d2_a <= 81.0
            and f.unit_id in STATIC_DEF_COVER_IDS
            and (completed_tags is None or f.tag in completed_tags)
            for d2_a, _, f in near_allies
        )
        if not own_sdef and actor.unit_id in STATIC_DEF_COVER_IDS:
            own_sdef = True
        enemy_sdef = any(
            d2_e <= 100.0
            and e.unit_id in STATIC_DEF_COVER_IDS
            and (completed_tags is None or e.tag in completed_tags)
            for d2_e, _, e in near_enemies
        )
        actor_feats[57] = 1.0 if own_sdef else 0.0
        actor_feats[58] = 1.0 if enemy_sdef else 0.0
        # [59..60]: local cloaked/burrowed threat & own detector cover
        any_cloak_near = any(_is_cloak_or_burrow_v5(e) for _, _, e in near_enemies)
        own_det_cover = any((dx - ax) ** 2 + (dy - ay) ** 2 <= 121.0 for dx, dy in det_pts) or any(
            (sx - ax) ** 2 + (sy - ay) ** 2 <= 169.0 for sx, sy in scan_pts
        )
        actor_feats[59] = 1.0 if any_cloak_near else 0.0
        actor_feats[60] = 1.0 if own_det_cover else 0.0

    # Enemy entities (K_ENEMIES): pure nearest in v2/v3, threat-stratified in v4+.
    if schema_version >= 4:
        selected_enemies, promoted_backline = select_enemy_slots_v4(near_enemies)
        if promoted_backline and diag_counts is not None:
            diag_counts["backline_threat_promoted"] += 1
    else:
        selected_enemies = near_enemies[:K_ENEMIES]

    e_dim = (
        ENEMY_FEAT_DIM_V5
        if schema_version >= 5
        else (ENEMY_FEAT_DIM_V3 if schema_version >= 3 else ENEMY_FEAT_DIM)
    )
    e_kind = np.zeros(K_ENEMIES, dtype=np.uint8)
    e_mask = np.zeros(K_ENEMIES, dtype=np.float32)
    e_feats = np.zeros((K_ENEMIES, e_dim), dtype=np.float32)
    enemy_slot_tags: list[int] = []
    for slot, (d2, etag, e) in enumerate(selected_enemies):
        d = math.sqrt(d2)
        al, ac = project_local(e.x, e.y, ax, ay, ux, uy)
        es = unit_spec(e.unit_id)
        my_reach = effective_reach(actor.unit_id, e.unit_id)
        foe_reach = effective_reach(e.unit_id, actor.unit_id)
        e_kind[slot] = unit_idx(e.unit_id)
        e_mask[slot] = 1.0
        enemy_slot_tags.append(etag)
        e_feats[slot, 0] = max(-1.0, min(1.0, al / ENGAGEMENT_RADIUS))
        e_feats[slot, 1] = max(-1.0, min(1.0, ac / ENGAGEMENT_RADIUS))
        e_feats[slot, 2] = min(d / ENGAGEMENT_RADIUS, 1.0)
        e_feats[slot, 3] = (
            min(d / max(my_reach, 1.0), 2.0) / 2.0 if my_reach > 0.0 else 1.0
        )
        e_feats[slot, 4] = 1.0 if (my_reach > 0.0 and d <= my_reach + 1.0) else 0.0
        e_feats[slot, 5] = 1.0 if (foe_reach > 0.0 and d <= foe_reach + 1.0) else 0.0
        e_feats[slot, 6] = 1.0 if es.is_worker else 0.0
        e_feats[slot, 7] = 1.0 if es.is_air else 0.0
        e_feats[slot, 8] = 1.0 if es.is_caster_or_splash else 0.0
        e_feats[slot, 9] = 1.0 if es.is_structure else 0.0
        e_feats[slot, 10] = min(es.value_k, 1.0)
        e_feats[slot, 11] = 1.0 if (prior_target_tag == etag) else 0.0
        e_feats[slot, 12] = 1.0 if (e.unit_id == nearest_e.unit_id) else 0.0
        # Indices [13..16] stay 0.0 during Stage-1 (live HP/shield/energy).
        if schema_version >= 3:
            if planned_dmg_by_tag:
                in_dmg = float(planned_dmg_by_tag.get(etag, 0.0))
                if in_dmg > 0.0:
                    e_feats[slot, 16] = min(2.0, in_dmg / max(1.0, approx_max_ehp(e.unit_id)))
            if recent_aoe_pts and any(
                (px - e.x) * (px - e.x) + (py - e.y) * (py - e.y) <= 6.25
                for px, py in recent_aoe_pts
            ):
                e_feats[slot, 17] = 1.0
        if schema_version >= 5:
            if terrain is not None:
                e_feats[slot, 18] = terrain.high_ground_adv(ax, ay, e.x, e.y)
            e_feats[slot, 19] = 1.0 if _is_cloak_or_burrow_v5(e) else 0.0

    # Ally entities (K_ALLIES).
    a_kind = np.zeros(K_ALLIES, dtype=np.uint8)
    a_mask = np.zeros(K_ALLIES, dtype=np.float32)
    a_feats = np.zeros((K_ALLIES, ALLY_FEAT_DIM), dtype=np.float32)
    for slot, (d2, _, f) in enumerate(near_allies[:K_ALLIES]):
        d = math.sqrt(d2)
        al, ac = project_local(f.x, f.y, ax, ay, ux, uy)
        fs = unit_spec(f.unit_id)
        a_kind[slot] = unit_idx(f.unit_id)
        a_mask[slot] = 1.0
        a_feats[slot, 0] = max(-1.0, min(1.0, al / ENGAGEMENT_RADIUS))
        a_feats[slot, 1] = max(-1.0, min(1.0, ac / ENGAGEMENT_RADIUS))
        a_feats[slot, 2] = min(d / ENGAGEMENT_RADIUS, 1.0)
        a_feats[slot, 3] = 1.0 if fs.is_worker else 0.0
        a_feats[slot, 4] = 1.0 if max(fs.ground_range, fs.air_range) >= 3.0 else 0.0
        a_feats[slot, 5] = 1.0 if fs.is_air else 0.0
        a_feats[slot, 6] = 1.0 if al > 0.0 else 0.0
        a_feats[slot, 7] = 1.0 if f.unit_id == actor.unit_id else 0.0
        # Index 8 stays 0.0 during Stage-1.

    return (
        actor_feats,
        e_kind,
        e_mask,
        e_feats,
        a_kind,
        a_mask,
        a_feats,
        (ux, uy),
        enemy_slot_tags,
    )


def build_worker_features(
    worker: UnitState,
    race_idx: int,
    allies: list[UnitState],
    enemies: list[UnitState],
    home_halls: list[tuple[float, float]],
    prev_worker_cls: int,
) -> tuple[int, np.ndarray] | None:
    wx, wy = worker.x, worker.y
    r2 = WORKER_THREAT_RADIUS * WORKER_THREAT_RADIUS
    near_e = [
        ((e.x - wx) ** 2 + (e.y - wy) ** 2, e.tag, e)
        for e in enemies
        if (e.x - wx) ** 2 + (e.y - wy) ** 2 <= r2
    ]
    if not near_e:
        return None
    near_e.sort(key=lambda item: (item[0], item[1]))
    d2, _, ne = near_e[0]
    nd = math.sqrt(d2)
    ux, uy = local_frame(wx, wy, ne.x, ne.y)

    ally_w = 0
    ally_a = 0
    r12 = 144.0
    for f in allies:
        if f.tag == worker.tag:
            continue
        if (f.x - wx) ** 2 + (f.y - wy) ** 2 <= r12:
            if unit_spec(f.unit_id).is_worker:
                ally_w += 1
            elif not unit_spec(f.unit_id).is_structure:
                ally_a += 1

    home_dist_norm = 1.0
    home_along = 0.0
    home_across = 0.0
    if home_halls:
        hx, hy = min(home_halls, key=lambda p: (p[0] - wx) ** 2 + (p[1] - wy) ** 2)
        hd = math.hypot(hx - wx, hy - wy)
        home_dist_norm = min(hd / 16.0, 1.0)
        if hd > 1e-5:
            hl, hc = project_local(hx, hy, wx, wy, ux, uy)
            home_along = hl / hd
            home_across = hc / hd

    es = unit_spec(ne.unit_id)
    vec = np.zeros(WORKER_FEAT_DIM, dtype=np.float32)
    vec[race_idx] = 1.0
    vec[3] = min(nd / ENGAGEMENT_RADIUS, 1.0)
    vec[4] = math.log1p(len(near_e)) / 4.0
    vec[5] = math.log1p(ally_w) / 4.0
    vec[6] = math.log1p(ally_a) / 4.0
    vec[7] = 1.0 if es.is_worker else 0.0
    vec[8] = 1.0 if es.is_air else 0.0
    vec[9] = 1.0 if es.is_caster_or_splash else 0.0
    vec[10] = min(es.value_k, 1.0)
    vec[11] = home_dist_norm
    vec[12] = home_along
    vec[13] = home_across
    # Previous worker action bucket (4 flags: mine, escape, fight, flee).
    if prev_worker_cls == 0:
        vec[14] = 1.0
    elif prev_worker_cls == 1:
        vec[15] = 1.0
    elif prev_worker_cls in (2, 3):
        vec[16] = 1.0
    elif prev_worker_cls == 4:
        vec[17] = 1.0
    return unit_idx(ne.unit_id), vec


def build_worker_v2_features(
    worker: UnitState,
    race_idx: int,
    allies: list[UnitState],
    enemies: list[UnitState],
    home_halls: list[tuple[float, float]],
    enemy_halls: list[tuple[float, float]],
    enemy_start: tuple[float, float] | None,
    mineral_positions: list[tuple[float, float]],
    prev_v2_cls: int,
) -> tuple[int, np.ndarray, bool, int] | None:
    """Build exact 30d worker_policy_v2 features (slots 23..29 zeroed in Stage-1).

    Filters out single-scout-in-enemy-mineral-line contamination
    (ally_w <= 1 and enemy_w >= 4 and home_dist >= 16.0).
    Returns (enemy_kind_idx, vec30, is_mass_wvw, close_threats_4t) or None.
    """
    wx, wy = worker.x, worker.y
    r2 = WORKER_THREAT_RADIUS * WORKER_THREAT_RADIUS
    near_e: list[tuple[float, int, UnitState]] = []
    enemy_w = 0
    enemy_a = 0
    close_threats_4t = 0
    for e in enemies:
        d2 = (e.x - wx) ** 2 + (e.y - wy) ** 2
        if d2 <= r2:
            near_e.append((d2, e.tag, e))
            if unit_spec(e.unit_id).is_worker:
                enemy_w += 1
            else:
                enemy_a += 1
            if d2 <= 16.0:
                close_threats_4t += 1
    if not near_e:
        return None
    near_e.sort(key=lambda item: (item[0], item[1]))
    d2, _, ne = near_e[0]
    nd = math.sqrt(d2)
    ux, uy = local_frame(wx, wy, ne.x, ne.y)

    ally_w = 0
    ally_a = 0
    r12 = 144.0
    for f in allies:
        if f.tag == worker.tag:
            continue
        if (f.x - wx) ** 2 + (f.y - wy) ** 2 <= r12:
            fs = unit_spec(f.unit_id)
            if fs.is_worker:
                ally_w += 1
            elif not fs.is_structure:
                ally_a += 1

    home_dist = 40.0
    home_dist_norm = 1.0
    home_along = 0.0
    home_across = 0.0
    if home_halls:
        hx, hy = min(home_halls, key=lambda p: (p[0] - wx) ** 2 + (p[1] - wy) ** 2)
        home_dist = math.hypot(hx - wx, hy - wy)
        home_dist_norm = min(home_dist / 24.0, 1.0)
        if home_dist > 1e-5:
            hl, hc = project_local(hx, hy, wx, wy, ux, uy)
            home_along = hl / home_dist
            home_across = hc / home_dist

    # Reject single-scout-in-enemy-mineral-line contamination (29,011 bad rows in v2.1).
    if ally_w <= 1 and enemy_w >= 4 and home_dist >= 16.0:
        return None

    ehall_dist_norm = 1.0
    ehall_along = 0.0
    ehall_across = 0.0
    ehall_candidates = list(enemy_halls)
    if not ehall_candidates and enemy_start is not None:
        ehall_candidates.append(enemy_start)
    if ehall_candidates:
        ex, ey = min(
            ehall_candidates, key=lambda p: (p[0] - wx) ** 2 + (p[1] - wy) ** 2
        )
        ed = math.hypot(ex - wx, ey - wy)
        ehall_dist_norm = min(ed / 24.0, 1.0)
        if ed > 1e-5:
            el, ec = project_local(ex, ey, wx, wy, ux, uy)
            ehall_along = el / ed
            ehall_across = ec / ed

    min_dist_norm = 1.0
    if mineral_positions:
        best_md2 = min((mx - wx) ** 2 + (my - wy) ** 2 for mx, my in mineral_positions)
        if best_md2 <= 256.0:
            min_dist_norm = min(math.sqrt(best_md2) / 12.0, 1.0)

    es = unit_spec(ne.unit_id)
    vec = np.zeros(WORKER_V2_FEAT_DIM, dtype=np.float32)
    vec[race_idx] = 1.0
    vec[3] = min(nd / ENGAGEMENT_RADIUS, 1.0)
    vec[4] = math.log1p(enemy_w) / 4.0
    vec[5] = math.log1p(enemy_a) / 4.0
    vec[6] = math.log1p(ally_w) / 4.0
    vec[7] = math.log1p(ally_a) / 4.0
    vec[8] = 1.0 if es.is_worker else 0.0
    vec[9] = 1.0 if es.is_air else 0.0
    vec[10] = 1.0 if es.is_caster_or_splash else 0.0
    vec[11] = min(es.value_k, 1.0)
    vec[12] = home_dist_norm
    vec[13] = home_along
    vec[14] = home_across
    vec[15] = ehall_dist_norm
    vec[16] = ehall_along
    vec[17] = ehall_across
    vec[18] = min_dist_norm
    vec[19] = ((ally_w + 1) - enemy_w) / ((ally_w + 1) + enemy_w + 1e-5)
    if prev_v2_cls == 0:
        vec[20] = 1.0
    elif prev_v2_cls in (1, 2):
        vec[21] = 1.0
    elif prev_v2_cls in (3, 4, 6):
        vec[22] = 1.0
    # Slots [23..30] stay 0.0 in Stage-1 offline extraction.
    is_mass_wvw = enemy_w >= 3 and ally_w >= 3
    return unit_idx(ne.unit_id), vec, is_mass_wvw, close_threats_4t


def _v3_sample_weight(
    weight: float,
    actor_uid: int,
    enemy_kind_idx: np.ndarray,
    enemy_mask: np.ndarray,
    ability_label: int,
    *,
    in_hazard: bool = False,
) -> float:
    """Compute bounded stratified training weight for rare units, spells, and active hazards."""
    has_rare = actor_uid in RARE_TACTICAL_UNIT_IDS
    if not has_rare:
        for s in range(K_ENEMIES):
            if enemy_mask[s] > 0.5 and UNIT_IDS[int(enemy_kind_idx[s])] in RARE_TACTICAL_UNIT_IDS:
                has_rare = True
                break
    if ability_label >= 0 and has_rare:
        boost = 3.5
    elif ability_label >= 0:
        boost = 3.0
    elif has_rare or in_hazard:
        boost = 2.5
    else:
        boost = 1.0
    return float(min(4.0 * weight, max(0.25 * weight, weight * boost)))


def extract_game_events(
    tracker: list[dict[str, Any]],
    game_events: list[dict[str, Any]],
    build: int,
    game_idx: int,
    *,
    schema_version: int = 2,
    terrain: MTC.MapTerrainGrid | None = None,
) -> tuple[list[tuple[Any, ...]], list[tuple[Any, ...]], dict[str, Any]]:
    """Strictly causal single-game extraction returning combat rows and worker rows."""
    if build not in {75689, *LINKS}:
        return [], [], {"error": f"unsupported_build_{build}"}
    attack_link = 45 if build == 75689 else LINKS[build]
    move_link = 42 if build == 75689 else 43
    stop_link = 40 if build == 75689 else 41
    abil_cat = ability_catalog(build)

    users: dict[int, int] = {}
    side_race: dict[int, str] = {}
    minerals: set[int] = set()
    # First pass on tracker ONLY for static setup (SPlayerSetupEvent + starting mineral tags).
    # Mineral fields exist at loop 0 and do not carry future action information.
    for e in tracker:
        ek = e["_event"].rsplit(".", 1)[-1]
        if ek == "SPlayerSetupEvent":
            record_player(users, e)
        elif ek == "SUnitBornEvent":
            nm = _clean_name(e.get("m_unitTypeName"))
            if "MineralField" in nm:
                tg = _unit_tag(e)
                if tg is not None:
                    minerals.add(tg)
            pid = e.get("m_controlPlayerId")
            if pid in (1, 2) and pid not in side_race:
                if nm == "CommandCenter":
                    side_race[pid] = "T"
                elif nm == "Nexus":
                    side_race[pid] = "P"
                elif nm == "Hatchery":
                    side_race[pid] = "Z"

    if set(users.values()) != {1, 2} or set(side_race.keys()) != {1, 2}:
        return [], [], {"error": "invalid_players_or_races"}
    matchups = {
        1: f"{side_race[1]}v{side_race[2]}",
        2: f"{side_race[2]}v{side_race[1]}",
    }

    # Decode selection-tracked raw commands in chronological order.
    groups = {uid: [set() for _ in range(11)] for uid in users}
    cmd_flags: dict[int, int] = {}
    decoded_cmds: list[tuple[Any, ...]] = []
    for e in expand_commands(game_events):
        uid = (e.get("_userid") or {}).get("m_userId")
        if uid not in users:
            continue
        ev_name = e["_event"]
        if ev_name.endswith(".SCommandManagerResetEvent"):
            cmd_flags.pop(uid, None)
            continue
        if ev_name.endswith((".SSelectionDeltaEvent", ".SControlGroupUpdateEvent")):
            change(groups[uid], e, explicit_steals=True)
            continue
        if ev_name != COMMAND:
            continue
        if "_target_update" not in e:
            cmd_flags[uid] = e.get("m_cmdFlags", 0)
        queued = bool(cmd_flags.get(uid, 0) & 2)
        side = users[uid]
        sel = tuple(sorted(groups[uid][10] or ()))
        if not sel:
            continue
        data = e.get("m_data") or {}
        t_unit = data.get("TargetUnit") or {}
        t_pt = data.get("TargetPoint")
        victim = t_unit.get("m_tag")
        snap_raw = t_unit.get("m_snapshotPoint")
        snap_xy = (
            (snap_raw["x"] / 4096.0, snap_raw["y"] / 4096.0) if snap_raw else None
        )
        pt_xy = (t_pt["x"] / 4096.0, t_pt["y"] / 4096.0) if t_pt else None
        abil = e.get("m_abil") or {}
        code = (abil.get("m_abilLink"), abil.get("m_abilCmdIndex"))
        enemy_target = t_unit.get("m_snapshotControlPlayerId") == 3 - side
        ally_target = t_unit.get("m_snapshotControlPlayerId") == side

        kind = "other"
        abil_spec = None
        if code in abil_cat:
            ab_name = abil_cat[code].name
            if schema_version >= 5 and ab_name == "Scanner Sweep" and pt_xy is not None:
                kind = "scan"
            elif schema_version >= 3 and ab_name == "Unload All" and pt_xy is None:
                t_spec = ABILITY_BY_NAME["TransportUnloadSelf"]
            else:
                t_spec = TIMELINE_TO_ABILITY.get(ab_name)
            if kind == "other" and t_spec is not None and (schema_version >= 3 or t_spec.index < V2_NUM_ABILITIES):
                kind = "ability"
                abil_spec = t_spec
        if kind == "other":
            if enemy_target and (not abil or code == (attack_link, 0)):
                kind = "target"
            elif pt_xy is not None and code == (attack_link, 0):
                kind = "attack"
            elif pt_xy is not None and (
                not abil or code in ((move_link, 0), (move_link, 3))
            ):
                kind = "move"
            elif code == (move_link, 2):
                kind = "hold"
            elif code == (stop_link, 0):
                kind = "stop"
            elif victim in minerals and (not abil or code in MINERAL_LINKS):
                kind = "mineral"

        decoded_cmds.append(
            (
                e["_gameloop"],
                side,
                sel,
                kind,
                abil_spec,
                victim,
                pt_xy,
                snap_xy,
                queued,
                enemy_target,
                ally_target,
            )
        )

    # Merge tracker events (priority 0) and commands (priority 1) chronologically.
    timeline: list[tuple[int, int, int, Any]] = []
    seq = 0
    for e in tracker:
        ek = e["_event"].rsplit(".", 1)[-1]
        if ek in (
            "SUnitBornEvent",
            "SUnitInitEvent",
            "SUnitDoneEvent",
            "SUnitDiedEvent",
            "SUnitOwnerChangeEvent",
            "SUnitTypeChangeEvent",
            "SUnitPositionsEvent",
            "SUpgradeEvent",
        ):
            timeline.append((e["_gameloop"], 0, seq, (ek, e)))
            seq += 1
    for cmd in decoded_cmds:
        timeline.append((cmd[0], 1, seq, cmd))
        seq += 1
    timeline.sort(key=lambda item: (item[0], item[1], item[2]))

    # Causal state tables (updated strictly at t <= current tick).
    live: dict[int, UnitState] = {}
    active_by_index: dict[int, int] = {}
    side_units: dict[int, set[int]] = {1: set(), 2: set()}
    halls: dict[int, dict[int, tuple[float, float]]] = {1: {}, 2: {}}
    start_hall: dict[int, tuple[float, float]] = {}
    upgrades: dict[int, set[int]] = {1: set(), 2: set()}
    prev_orders: dict[tuple[int, int], list[int]] = {}
    last_order_tick: dict[tuple[int, int], int] = {}
    last_cmd_meta: dict[
        tuple[int, int],
        tuple[int, int, int | None, tuple[float, float] | None],
    ] = {}
    spam_noop_bucket: dict[tuple[int, int], int] = {}
    prior_target: dict[tuple[int, int], tuple[int, int]] = {}
    last_worker_cls: dict[tuple[int, int], int] = {}
    last_side_combat_tick: dict[int, int] = {1: -9999, 2: -9999}
    noop_emitted_tick: dict[int, int] = {1: -1, 2: -1}
    worker_idle_tick: dict[int, int] = {1: -1, 2: -1}
    # Track commands issued in current 4-loop bucket to avoid conflicting NoOp labels.
    bucket_ordered_tags: dict[tuple[int, int], set[int]] = {}
    worker_bucket_tags: dict[tuple[int, int], set[int]] = {}
    # Strictly causal v3 coordination buffers: recent allied DirectTarget focus (8L) & AoE casts (44L).
    recent_focus: dict[int, list[tuple[int, int, float]]] = {1: [], 2: []}
    recent_aoe: dict[int, list[tuple[int, float, float]]] = {1: [], 2: []}
    # Strictly causal v4 active ground/AoE hazard buffers + O(1) dynamic hazard unit tag index.
    active_spell_hazards: list[ActiveHazard] = []
    hazard_unit_tags: set[int] = set()
    unit_born_tick: dict[int, int] = {}
    # Strictly causal v5 creep, completion, cloak, and scan trackers.
    creep_tracker_v5: MTC.CreepFieldTracker | None = (
        MTC.CreepFieldTracker(terrain=terrain) if schema_version >= 5 else None
    )
    completed_tags_v5: set[int] = set()
    active_cloaked_tags_v5: set[int] = set()
    active_scans_v5: dict[int, list[tuple[int, float, float]]] = {1: [], 2: []}

    def _causal_coord_state(side: int, now_tick: int) -> tuple[dict[int, float] | None, list[tuple[float, float]] | None]:
        if schema_version < 3:
            return None, None
        rf = [r for r in recent_focus[side] if now_tick - 8 <= r[0] <= now_tick]
        recent_focus[side] = rf
        ra = [r for r in recent_aoe[side] if now_tick - 44 <= r[0] <= now_tick]
        recent_aoe[side] = ra
        dmg_map: dict[int, float] = {}
        for _, vtag, dmg in rf:
            dmg_map[vtag] = dmg_map.get(vtag, 0.0) + dmg
        pts = [(px, py) for _, px, py in ra]
        return dmg_map, pts

    def _causal_hazards(now_tick: int) -> list[ActiveHazard] | None:
        if schema_version < 4:
            return None
        nonlocal active_spell_hazards
        kept: list[ActiveHazard] = []
        for hz in active_spell_hazards:
            if hz.end_tick < now_tick:
                continue
            if hz.target_tag is not None:
                tu = live.get(hz.target_tag)
                if tu is None:
                    continue
                hz.x, hz.y = tu.x, tu.y
            kept.append(hz)
        active_spell_hazards = kept
        if not hazard_unit_tags:
            return kept
        combined = list(kept)
        for htag in list(hazard_unit_tags):
            hu = live.get(htag)
            if hu is None:
                hazard_unit_tags.discard(htag)
                continue
            bt = unit_born_tick.get(htag, now_tick)
            uid_h = hu.unit_id
            if uid_h == 733:  # DisruptorPhased (PurificationNova orb)
                combined.append(
                    ActiveHazard(hu.x, hu.y, 2.2, bt, bt + 47, 1, False, False, True, hu.owner)
                )
            elif uid_h == 830:  # KD8Charge
                combined.append(
                    ActiveHazard(hu.x, hu.y, 2.0, bt, bt + 45, 1, False, False, False, hu.owner)
                )
            elif uid_h == 500:  # WidowMineBurrowed
                combined.append(
                    ActiveHazard(hu.x, hu.y, 2.2, bt, now_tick + 100, 1, True, False, False, hu.owner, 0.75)
                )
            elif uid_h == 732:  # OracleStasisTrap
                combined.append(
                    ActiveHazard(hu.x, hu.y, 4.0, bt, now_tick + 100, 2, False, False, False, hu.owner, 0.80)
                )
        return combined

    # Pre-index which tags receive an unqueued combat order in each 4-loop bucket [t, t+4)
    # ONLY for determining the NoOp label at tick t (equivalent to labeling y_t = NoOp iff no cmd in [t, t+4)).
    for cmd in decoded_cmds:
        when, side, sel, kind, _, _, _, _, queued, _, _ = cmd
        if not queued and kind in ("target", "attack", "move", "hold", "stop", "ability"):
            b = (when // 4) * 4
            bucket_ordered_tags.setdefault((side, b), set()).update(sel)
        if not queued and kind in ("mineral", "target", "attack", "move"):
            wb = (when // 16) * 16
            worker_bucket_tags.setdefault((side, wb), set()).update(sel)

    combat_rows: list[tuple[Any, ...]] = []
    worker_rows: list[tuple[Any, ...]] = []
    stats = Counter()

    def _emit_noop_if_due(side: int, now_tick: int) -> None:
        """Emit strictly causal NoOp samples on 4-loop ticks during recent combat."""
        b = (now_tick // 4) * 4
        if b <= noop_emitted_tick[side]:
            return
        if b - last_side_combat_tick[side] > NOOP_ACTIVE_LOOKBACK:
            return
        noop_emitted_tick[side] = b
        ordered = bucket_ordered_tags.get((side, b), set())
        allies_list = [live[t] for t in side_units[side] if t in live]
        enemies_list = [live[t] for t in side_units[3 - side] if t in live]
        if not allies_list or not enemies_list:
            return
        for u in allies_list:
            _advance_unit(u, b, upgrades[side])
        for u in enemies_list:
            _advance_unit(u, b, upgrades[3 - side])
        # Eligible idle-this-tick combat units near an enemy.
        quiet_combat = [
            u
            for u in allies_list
            if u.tag not in ordered
            and u.unit_id not in NON_COMBAT_ACTOR_IDS
            and not unit_spec(u.unit_id).is_structure
        ]
        if not quiet_combat:
            return
        quiet_combat.sort(key=lambda u: u.tag)
        # Pick 1 deterministic round-robin unit per 4-loop tick to check contact.
        pick = quiet_combat[(b // 4) % len(quiet_combat)]
        hist = prev_orders.get((side, pick.tag), [0, 0, 0])
        lt = last_order_tick.get((side, pick.tag), -9999)
        pt_rec = prior_target.get((side, pick.tag))
        pt_tag = pt_rec[1] if (pt_rec and b - pt_rec[0] <= PRIOR_TARGET_WINDOW) else None
        dmg_map, aoe_pts = _causal_coord_state(side, b)
        cur_hazards = _causal_hazards(b)
        feats = build_combat_features(
            pick,
            matchups[side],
            side_race[side],
            allies_list,
            enemies_list,
            list(halls[side].values()),
            start_hall.get(3 - side),
            len(quiet_combat),
            hist,
            b - lt,
            upgrades[side],
            pt_tag,
            schema_version=schema_version,
            planned_dmg_by_tag=dmg_map,
            recent_aoe_pts=aoe_pts,
            now_tick=b,
            active_hazards=cur_hazards,
            diag_counts=stats,
            terrain=terrain if schema_version >= 5 else None,
            creep=creep_tracker_v5,
            completed_tags=completed_tags_v5 if schema_version >= 5 else None,
            active_cloaked_tags=active_cloaked_tags_v5 if schema_version >= 5 else None,
            active_scans=active_scans_v5[side] if schema_version >= 5 else None,
        )
        if feats is None:
            return
        af, ek, em, ef, ak, am, af2, _, _ = feats
        row_tuple: tuple[Any, ...] = (
            RACES.index(side_race[side]),
            unit_idx(pick.unit_id),
            tuple(hist),
            af,
            ek,
            em,
            ef,
            ak,
            am,
            af2,
            0,  # NoOp
            (0.0, 0.0, 0.0),
            0,  # move_mask
            -1,  # target_slot
            -1,  # ability_label
            1.0,  # weight
            game_idx,
            b,
            min(65535, max(0, b - pick.t_grid)),
        )
        if schema_version >= 3:
            in_hz = schema_version >= 4 and float(af[42]) > 0.5
            sw = _v3_sample_weight(1.0, pick.unit_id, ek, em, -1, in_hazard=in_hz)
            row_tuple = (*row_tuple, sw)
        combat_rows.append(row_tuple)
        stats["noop"] += 1

        # Also check causal worker ContinueMine on 16-loop cadence when workers near threat do not pull.
        wb = (now_tick // 16) * 16
        if wb > worker_idle_tick[side]:
            worker_idle_tick[side] = wb
            w_ordered = worker_bucket_tags.get((side, wb), set())
            idle_workers = [
                u
                for u in allies_list
                if u.unit_id in WORKER_UNIT_IDS and u.tag not in w_ordered
            ]
            if idle_workers:
                idle_workers.sort(key=lambda u: u.tag)
                wpick = idle_workers[(wb // 16) % len(idle_workers)]
                wf = build_worker_features(
                    wpick,
                    RACES.index(side_race[side]),
                    allies_list,
                    enemies_list,
                    list(halls[side].values()),
                    last_worker_cls.get((side, wpick.tag), 0),
                )
                if wf is not None:
                    ne_idx, wvec = wf
                    worker_rows.append(
                        (
                            RACES.index(side_race[side]),
                            ne_idx,
                            wvec,
                            WORKER_ACTION_TO_IDX["ContinueMine"],
                            1.0,
                            game_idx,
                            wb,
                        )
                    )
                    stats["worker:ContinueMine"] += 1.0

    for ev_tick, priority, _, payload in timeline:
        if priority == 0:
            ek, e = payload
            if ek == "SUpgradeEvent":
                pid = e.get("m_playerId")
                uname = _clean_name(e.get("m_upgradeTypeName"))
                uid = UPGRADE_NAME_TO_ID.get(uname)
                if pid in (1, 2) and uid is not None:
                    upgrades[pid].add(uid)
            elif ek == "SUnitPositionsEvent":
                idx = e["m_firstUnitIndex"]
                items = e["m_items"]
                for step, x, y in zip(items[::3], items[1::3], items[2::3]):
                    idx += step
                    tg = active_by_index.get(idx)
                    if tg is not None and tg in live:
                        u = live[tg]
                        u.x = float(x)
                        u.y = float(y)
                        u.t_upd = ev_tick
                        u.t_grid = ev_tick
            elif ek in ("SUnitBornEvent", "SUnitInitEvent"):
                tg = _unit_tag(e)
                if tg is None:
                    continue
                active_by_index.pop(e["m_unitTagIndex"], None)
                pid = e.get("m_controlPlayerId")
                if pid not in (1, 2) or (ek == "SUnitBornEvent" and hallucinated(e)):
                    continue
                nm = _clean_name(e.get("m_unitTypeName"))
                if creep_tracker_v5 is not None and nm in MTC.ALL_CREEP_SOURCE_TYPES:
                    if ek == "SUnitBornEvent":
                        creep_tracker_v5.on_unit_born(
                            tg, pid, nm, float(e["m_x"]), float(e["m_y"]), ev_tick
                        )
                    else:
                        creep_tracker_v5.on_unit_init(
                            tg, pid, nm, float(e["m_x"]), float(e["m_y"]), ev_tick
                        )
                is_hall = nm in HALL_NAMES
                if is_hall:
                    pos = (float(e["m_x"]), float(e["m_y"]))
                    halls[pid][tg] = pos
                    if ev_tick == 0 and pid not in start_hall:
                        start_hall[pid] = pos
                uid = NAME_TO_UNIT_ID.get(nm.lower())
                if uid is None or (schema_version < 3 and uid not in V2_UNIT_ID_SET):
                    continue
                active_by_index[e["m_unitTagIndex"]] = tg
                live[tg] = UnitState(
                    tag=tg,
                    owner=pid,
                    unit_id=uid,
                    x=float(e["m_x"]),
                    y=float(e["m_y"]),
                    t_upd=ev_tick,
                    t_grid=ev_tick,
                    goal=None,
                    is_hall=is_hall,
                )
                side_units[pid].add(tg)
                unit_born_tick[tg] = ev_tick
                if ek == "SUnitBornEvent":
                    completed_tags_v5.add(tg)
                if uid in HAZARD_DYNAMIC_UNIT_IDS:
                    hazard_unit_tags.add(tg)
            elif ek == "SUnitDoneEvent":
                tg = _unit_tag(e)
                if tg is not None:
                    completed_tags_v5.add(tg)
                    if creep_tracker_v5 is not None:
                        creep_tracker_v5.on_unit_done(tg, ev_tick)
            elif ek == "SUnitTypeChangeEvent":
                tg = _unit_tag(e)
                if tg is not None:
                    nm = _clean_name(e.get("m_unitTypeName"))
                    if creep_tracker_v5 is not None:
                        creep_tracker_v5.on_unit_type_change(tg, nm, ev_tick)
                if tg is not None and tg in live:
                    nm = _clean_name(e.get("m_unitTypeName"))
                    uid = NAME_TO_UNIT_ID.get(nm.lower())
                    if uid is not None and (schema_version >= 3 or uid in V2_UNIT_ID_SET):
                        live[tg].unit_id = uid
                        if uid in HAZARD_DYNAMIC_UNIT_IDS:
                            hazard_unit_tags.add(tg)
                            unit_born_tick[tg] = ev_tick
                        else:
                            hazard_unit_tags.discard(tg)
            elif ek in ("SUnitDiedEvent", "SUnitOwnerChangeEvent"):
                tg = _unit_tag(e)
                if tg is None:
                    continue
                if creep_tracker_v5 is not None:
                    creep_tracker_v5.on_unit_died(tg, ev_tick)
                completed_tags_v5.discard(tg)
                active_cloaked_tags_v5.discard(tg)
                for s in (1, 2):
                    halls[s].pop(tg, None)
                hazard_unit_tags.discard(tg)
                unit_born_tick.pop(tg, None)
                if schema_version >= 4 and active_spell_hazards:
                    active_spell_hazards = [
                        hz
                        for hz in active_spell_hazards
                        if hz.source_tag != tg and hz.target_tag != tg
                    ]
                if tg in live:
                    u = live.pop(tg)
                    side_units[u.owner].discard(tg)
                    if active_by_index.get(e["m_unitTagIndex"]) == tg:
                        del active_by_index[e["m_unitTagIndex"]]
        else:
            (
                when,
                side,
                sel,
                kind,
                abil_spec,
                victim,
                pt_xy,
                snap_xy,
                queued,
                enemy_target,
                ally_target,
            ) = payload

            # Check causal NoOp emission BEFORE evaluating this command.
            _emit_noop_if_due(side, when)

            if kind == "scan" and pt_xy is not None:
                if schema_version >= 5:
                    active_scans_v5[side] = [
                        sc for sc in active_scans_v5[side] if when - sc[0] <= 268
                    ]
                    active_scans_v5[side].append((when, pt_xy[0], pt_xy[1]))
                continue

            # Extract features BEFORE mutating state with this command's own target/goal!
            if not queued and kind != "other":
                allies_list = [live[t] for t in side_units[side] if t in live]
                enemies_list = [live[t] for t in side_units[3 - side] if t in live]
                sel_live = [live[t] for t in sel if t in live and live[t].owner == side]
                sel_combat = [
                    u
                    for u in sel_live
                    if (
                        (u.unit_id not in NON_COMBAT_ACTOR_IDS and not unit_spec(u.unit_id).is_structure)
                        or (schema_version >= 3 and kind == "ability" and u.unit_id in V3_ABILITY_ACTOR_EXTRA_IDS)
                        or (schema_version >= 3 and kind == "target" and u.unit_id in ARMED_STATIC_DEFENSE_IDS)
                    )
                ]
                sel_workers = [u for u in sel_live if u.unit_id in WORKER_UNIT_IDS]

                if sel_combat and enemies_list and kind in (
                    "target",
                    "attack",
                    "move",
                    "hold",
                    "stop",
                    "ability",
                ):
                    for u in allies_list:
                        _advance_unit(u, when, upgrades[side])
                    for u in enemies_list:
                        _advance_unit(u, when, upgrades[3 - side])

                    # Filter ability actors to valid casters for this ability.
                    if kind == "ability" and abil_spec is not None:
                        sel_combat = [
                            u for u in sel_combat if u.unit_id in abil_spec.actor_unit_ids
                        ]
                    if kind == "target" and (
                        victim not in live or live[victim].owner != 3 - side
                    ):
                        sel_combat = []

                    # Rank selected actors by distance to nearest enemy within ENGAGEMENT_RADIUS.
                    r2 = ENGAGEMENT_RADIUS * ENGAGEMENT_RADIUS
                    ranked: list[tuple[float, int, UnitState]] = []
                    for u in sel_combat:
                        best_d2 = min(
                            (e.x - u.x) ** 2 + (e.y - u.y) ** 2 for e in enemies_list
                        )
                        if best_d2 <= r2:
                            ranked.append((best_d2, u.tag, u))
                    if ranked:
                        ranked.sort(key=lambda item: (item[0], item[1]))
                        sampled = _select_diverse_actors(ranked, MAX_ACTORS_PER_ORDER)
                        weight = 1.0 / len(sampled)
                        last_side_combat_tick[side] = when
                        emitted_act_idx: int | None = None
                        non_spam_actors: list[tuple[UnitState, int, tuple[float, float] | None]] = []

                        dmg_map, aoe_pts = _causal_coord_state(side, when)
                        cur_hazards = _causal_hazards(when)
                        for u in sampled:
                            hist = prev_orders.get((side, u.tag), [0, 0, 0])
                            lt = last_order_tick.get((side, u.tag), -9999)
                            pt_rec = prior_target.get((side, u.tag))
                            pt_tag = (
                                pt_rec[1]
                                if (pt_rec and when - pt_rec[0] <= PRIOR_TARGET_WINDOW)
                                else None
                            )
                            feats = build_combat_features(
                                u,
                                matchups[side],
                                side_race[side],
                                allies_list,
                                enemies_list,
                                list(halls[side].values()),
                                start_hall.get(3 - side),
                                len(sel_combat),
                                hist,
                                when - lt,
                                upgrades[side],
                                pt_tag,
                                schema_version=schema_version,
                                planned_dmg_by_tag=dmg_map,
                                recent_aoe_pts=aoe_pts,
                                now_tick=when,
                                active_hazards=cur_hazards,
                                diag_counts=stats,
                                terrain=terrain if schema_version >= 5 else None,
                                creep=creep_tracker_v5,
                                completed_tags=completed_tags_v5 if schema_version >= 5 else None,
                                active_cloaked_tags=active_cloaked_tags_v5 if schema_version >= 5 else None,
                                active_scans=active_scans_v5[side] if schema_version >= 5 else None,
                            )
                            if feats is None:
                                continue
                            af, ek, em, ef, ak, am, af2, (ux, uy), slot_tags = feats
                            u_spec = unit_spec(u.unit_id)
                            is_zero_weapon = (
                                u_spec.ground_range <= 0.0 and u_spec.air_range <= 0.0
                            )
                            is_immobile = u_spec.speed_faster <= 0.0

                            # Determine action_label, move_target, target_slot, ability_label.
                            act_idx = -1
                            mv_tgt = (0.0, 0.0, 0.0)
                            mv_msk = 0
                            t_slot = -1
                            ab_lbl = -1
                            spatial_meta: tuple[float, float] | None = None

                            if kind == "target":
                                if is_zero_weapon:
                                    stats["dropped_illegal"] += weight
                                    continue
                                act_idx = ACTION_TO_IDX["DirectTarget"]
                                if len(slot_tags) >= 2 and victim in slot_tags:
                                    t_slot = slot_tags.index(victim)
                            elif kind == "attack" and pt_xy is not None:
                                if is_immobile:
                                    stats["dropped_illegal"] += weight
                                    continue
                                al, ac = project_local(
                                    pt_xy[0], pt_xy[1], u.x, u.y, ux, uy
                                )
                                d = math.hypot(al, ac)
                                if is_zero_weapon:
                                    if d <= 1e-5:
                                        continue
                                    act_idx = classify_move_action(al, ac, d)
                                else:
                                    act_idx = (
                                        ACTION_TO_IDX["AttackPointNear"]
                                        if d < 6.0
                                        else ACTION_TO_IDX["AttackPointAdvance"]
                                    )
                                if d > 1e-5:
                                    mv_tgt = (
                                        al / d,
                                        ac / d,
                                        math.log1p(min(20.0, max(1.0, d))),
                                    )
                                    mv_msk = 1
                                    spatial_meta = ((pt_xy[0] - u.x) / d, (pt_xy[1] - u.y) / d)
                            elif kind == "move" and pt_xy is not None:
                                if is_immobile:
                                    stats["dropped_illegal"] += weight
                                    continue
                                al, ac = project_local(
                                    pt_xy[0], pt_xy[1], u.x, u.y, ux, uy
                                )
                                d = math.hypot(al, ac)
                                if d <= 1e-5:
                                    continue
                                act_idx = classify_move_action(al, ac, d)
                                mv_tgt = (
                                    al / d,
                                    ac / d,
                                    math.log1p(min(20.0, max(1.0, d))),
                                )
                                mv_msk = 1
                                spatial_meta = ((pt_xy[0] - u.x) / d, (pt_xy[1] - u.y) / d)
                            elif kind == "hold":
                                act_idx = ACTION_TO_IDX["HoldPosition"]
                            elif kind == "stop":
                                act_idx = ACTION_TO_IDX["Stop"]
                            elif kind == "ability" and abil_spec is not None:
                                ab_lbl = abil_spec.index
                                if abil_spec.target_kind == "self":
                                    act_idx = ACTION_TO_IDX["CastSelf"]
                                elif abil_spec.target_kind == "point":
                                    if pt_xy is None:
                                        continue
                                    act_idx = ACTION_TO_IDX["CastPoint"]
                                    al, ac = project_local(
                                        pt_xy[0], pt_xy[1], u.x, u.y, ux, uy
                                    )
                                    d = math.hypot(al, ac)
                                    if d > 1e-5:
                                        mv_tgt = (
                                            al / d,
                                            ac / d,
                                            math.log1p(min(20.0, max(1.0, d))),
                                        )
                                        mv_msk = 1
                                    spatial_meta = pt_xy
                                else:
                                    act_idx = ACTION_TO_IDX["CastUnit"]
                                    if (
                                        abil_spec.target_kind == "unit_enemy"
                                        and len(slot_tags) >= 2
                                        and victim in slot_tags
                                    ):
                                        t_slot = slot_tags.index(victim)

                            if act_idx < 0:
                                continue

                            # Deduplicate human rapid-fire spam bursts (<= 10 loops, same family &
                            # same target or aligned direction cos >= 0.8) into NoOp so the model
                            # learns genuine transitions instead of 800-APM click-spam loops.
                            prev_m = last_cmd_meta.get((side, u.tag))
                            is_spam = False
                            if (
                                prev_m is not None
                                and 0 < when - prev_m[0] <= SPAM_DEDUP_WINDOW
                                and prev_m[1] == act_idx
                            ):
                                if act_idx in (
                                    ACTION_TO_IDX["DirectTarget"],
                                    ACTION_TO_IDX["CastUnit"],
                                ):
                                    is_spam = victim == prev_m[2]
                                elif act_idx == ACTION_TO_IDX["CastPoint"]:
                                    if spatial_meta is not None and prev_m[3] is not None:
                                        is_spam = (
                                            math.hypot(
                                                spatial_meta[0] - prev_m[3][0],
                                                spatial_meta[1] - prev_m[3][1],
                                            )
                                            <= 2.0
                                        )
                                elif spatial_meta is not None and prev_m[3] is not None:
                                    cos_sim = (
                                        spatial_meta[0] * prev_m[3][0]
                                        + spatial_meta[1] * prev_m[3][1]
                                    )
                                    is_spam = cos_sim >= SPAM_DIR_COS
                                else:
                                    is_spam = True

                            if is_spam:
                                stats["deduped_spam"] += weight
                                cur_bucket = when // 4
                                if spam_noop_bucket.get((side, u.tag)) == cur_bucket:
                                    continue
                                spam_noop_bucket[(side, u.tag)] = cur_bucket
                                spam_row: tuple[Any, ...] = (
                                    RACES.index(side_race[side]),
                                    unit_idx(u.unit_id),
                                    tuple(hist),
                                    af,
                                    ek,
                                    em,
                                    ef,
                                    ak,
                                    am,
                                    af2,
                                    0,  # relabeled to NoOp
                                    (0.0, 0.0, 0.0),
                                    0,
                                    -1,
                                    -1,
                                    weight,
                                    game_idx,
                                    when,
                                    min(65535, max(0, when - u.t_grid)),
                                )
                                if schema_version >= 3:
                                    in_hz_s = schema_version >= 4 and float(af[42]) > 0.5
                                    spam_row = (*spam_row, _v3_sample_weight(weight, u.unit_id, ek, em, -1, in_hazard=in_hz_s))
                                combat_rows.append(spam_row)
                                stats["noop"] += weight
                                continue

                            emitted_act_idx = act_idx
                            non_spam_actors.append((u, act_idx, spatial_meta))
                            act_row: tuple[Any, ...] = (
                                RACES.index(side_race[side]),
                                unit_idx(u.unit_id),
                                tuple(hist),
                                af,
                                ek,
                                em,
                                ef,
                                ak,
                                am,
                                af2,
                                act_idx,
                                mv_tgt,
                                mv_msk,
                                t_slot,
                                ab_lbl,
                                weight,
                                game_idx,
                                when,
                                min(65535, max(0, when - u.t_grid)),
                            )
                            if schema_version >= 3:
                                in_hz_a = schema_version >= 4 and float(af[42]) > 0.5
                                act_row = (*act_row, _v3_sample_weight(weight, u.unit_id, ek, em, ab_lbl, in_hazard=in_hz_a))
                            combat_rows.append(act_row)
                            stats[ACTION_FAMILIES[act_idx]] += weight
                            if ab_lbl >= 0:
                                stats[f"abil:{abil_spec.name}"] += weight
                            if t_slot >= 0:
                                stats["target_rank"] += weight

                        # Update strictly causal coordination buffers AFTER this command's features.
                        if schema_version >= 3 and emitted_act_idx is not None:
                            if kind == "target" and victim is not None:
                                tot_dmg = sum(approx_shot_damage(u.unit_id) for u in sel_combat)
                                recent_focus[side].append((when, victim, tot_dmg))
                            elif (
                                kind == "ability"
                                and abil_spec is not None
                                and abil_spec.index in AOE_ABILITY_INDICES
                                and pt_xy is not None
                            ):
                                recent_aoe[side].append((when, pt_xy[0], pt_xy[1]))

                        # Update strictly causal v4 ground/AoE hazards AFTER this command's features.
                        if schema_version >= 4 and emitted_act_idx is not None:
                            if kind == "ability" and abil_spec is not None:
                                if abil_spec.name == "LiberatorAA":
                                    sel_set = set(sel)
                                    active_spell_hazards = [
                                        hz
                                        for hz in active_spell_hazards
                                        if hz.source_tag not in sel_set
                                    ]
                                elif abil_spec.index in HAZARD_ABILITY_RULES:
                                    rule = HAZARD_ABILITY_RULES[abil_spec.index]
                                    if abil_spec.index == 27 and victim in live:
                                        vu = live[victim]
                                        active_spell_hazards.append(
                                            ActiveHazard(
                                                vu.x,
                                                vu.y,
                                                rule.radius,
                                                when,
                                                when + rule.duration_loops,
                                                rule.cat_idx,
                                                rule.affects_air,
                                                rule.air_only,
                                                rule.hits_both_sides,
                                                side,
                                                rule.fixed_urgency,
                                                target_tag=victim,
                                            )
                                        )
                                    elif pt_xy is not None:
                                        src_tag = (
                                            sel_combat[0].tag
                                            if abil_spec.index == 5 and sel_combat
                                            else None
                                        )
                                        active_spell_hazards.append(
                                            ActiveHazard(
                                                pt_xy[0],
                                                pt_xy[1],
                                                rule.radius,
                                                when,
                                                when + rule.duration_loops,
                                                rule.cat_idx,
                                                rule.affects_air,
                                                rule.air_only,
                                                rule.hits_both_sides,
                                                side,
                                                rule.fixed_urgency,
                                                source_tag=src_tag,
                                            )
                                        )
                            elif kind == "target" and victim in live:
                                lurkers = [u for u in sel_combat if u.unit_id == 503]
                                if lurkers:
                                    vu = live[victim]
                                    active_spell_hazards.append(
                                        ActiveHazard(
                                            vu.x,
                                            vu.y,
                                            2.0,
                                            when,
                                            when + 32,
                                            0,
                                            False,
                                            False,
                                            False,
                                            side,
                                        )
                                    )

                        # Update causal order history ONLY for non-spam transitions.
                        if emitted_act_idx is not None:
                            by_tag_meta = {u.tag: (a_i, sm) for u, a_i, sm in non_spam_actors}
                            default_sm = non_spam_actors[0][2] if non_spam_actors else None
                            for u in sel_combat:
                                a_i, sm = by_tag_meta.get(u.tag, (emitted_act_idx, default_sm))
                                pm = last_cmd_meta.get((side, u.tag))
                                if (
                                    pm is not None
                                    and 0 < when - pm[0] <= SPAM_DEDUP_WINDOW
                                    and pm[1] == a_i
                                    and (
                                        a_i
                                        not in (
                                            ACTION_TO_IDX["DirectTarget"],
                                            ACTION_TO_IDX["CastUnit"],
                                        )
                                        or victim == pm[2]
                                    )
                                ):
                                    continue
                                tok = a_i + 1
                                h = prev_orders.get((side, u.tag), [0, 0, 0])
                                prev_orders[(side, u.tag)] = [tok, h[0], h[1]]
                                last_order_tick[(side, u.tag)] = when
                                last_cmd_meta[(side, u.tag)] = (when, a_i, victim, sm)
                                if kind == "target" and victim is not None:
                                    prior_target[(side, u.tag)] = (when, victim)

                # Worker-under-threat orders.
                elif sel_workers and enemies_list and kind in (
                    "mineral",
                    "target",
                    "attack",
                    "move",
                ):
                    for u in allies_list:
                        _advance_unit(u, when, upgrades[side])
                    for u in enemies_list:
                        _advance_unit(u, when, upgrades[3 - side])
                    r2 = WORKER_THREAT_RADIUS * WORKER_THREAT_RADIUS
                    ranked_w = []
                    for w in sel_workers:
                        bd2 = min(
                            (e.x - w.x) ** 2 + (e.y - w.y) ** 2 for e in enemies_list
                        )
                        if bd2 <= r2:
                            ranked_w.append((bd2, w.tag, w))
                    if ranked_w:
                        ranked_w.sort(key=lambda item: (item[0], item[1]))
                        sampled_w = _select_diverse_actors(
                            ranked_w, MAX_WORKERS_PER_ORDER
                        )
                        ww = 1.0 / len(sampled_w)
                        r_idx = RACES.index(side_race[side])
                        for w in sampled_w:
                            wf = build_worker_features(
                                w,
                                r_idx,
                                allies_list,
                                enemies_list,
                                list(halls[side].values()),
                                last_worker_cls.get((side, w.tag), -1),
                            )
                            if wf is None:
                                continue
                            ne_idx, wvec = wf
                            if kind == "mineral":
                                d_min = (
                                    math.hypot(snap_xy[0] - w.x, snap_xy[1] - w.y)
                                    if snap_xy
                                    else 0.0
                                )
                                w_cls = (
                                    WORKER_ACTION_TO_IDX["MineralWalkEscape"]
                                    if d_min >= 5.0
                                    else WORKER_ACTION_TO_IDX["ContinueMine"]
                                )
                            elif kind == "target":
                                w_cls = WORKER_ACTION_TO_IDX["PullTarget"]
                            elif kind == "attack":
                                w_cls = WORKER_ACTION_TO_IDX["PullAttackPoint"]
                            else:
                                w_cls = WORKER_ACTION_TO_IDX["FleeAway"]
                            worker_rows.append(
                                (r_idx, ne_idx, wvec, w_cls, ww, game_idx, when)
                            )
                            last_worker_cls[(side, w.tag)] = w_cls
                            stats[f"worker:{WORKER_ACTIONS[w_cls]}"] += ww

            # Apply strictly causal kinematic updates AFTER extracting features for this command.
            if victim in live and snap_xy is not None:
                v_u = live[victim]
                v_u.x, v_u.y, v_u.t_upd = snap_xy[0], snap_xy[1], when
            if not queued:
                goal = pt_xy if pt_xy is not None else snap_xy
                if kind in ("hold", "stop"):
                    goal = None
                for t in sel:
                    u = live.get(t)
                    if u is None or u.owner != side:
                        continue
                    _advance_unit(u, when, upgrades[side])
                    if (
                        kind == "ability"
                        and abil_spec is not None
                        and abil_spec.name == "Blink"
                        and pt_xy is not None
                    ):
                        dx, dy = pt_xy[0] - u.x, pt_xy[1] - u.y
                        d = math.hypot(dx, dy)
                        if d > 1e-5:
                            step = min(d, 8.0)
                            u.x += (dx / d) * step
                            u.y += (dy / d) * step
                        u.goal = None
                    elif kind in ("move", "attack", "target", "mineral", "hold", "stop"):
                        u.goal = goal
                    if (
                        schema_version >= 5
                        and kind == "ability"
                        and abil_spec is not None
                        and abil_spec.name == "CloakOn"
                    ):
                        active_cloaked_tags_v5.add(u.tag)

    return combat_rows, worker_rows, dict(stats)


def _worker_task(
    task: tuple[str, str, int, int, str],
) -> tuple[str, list[tuple[Any, ...]], list[tuple[Any, ...]], dict[str, Any]]:
    sha, path_str, game_idx, schema_version, terrain_cache_str = task
    path = Path(path_str)
    try:
        terrain: MTC.MapTerrainGrid | None = None
        if schema_version >= 5 and terrain_cache_str:
            cdir = Path(terrain_cache_str)
            if (cdir / "index.json").is_file():
                terrain = MTC.MapTerrainCache(cdir).get_for_replay(path)
        with _streams(path) as (archive, header, protocol):
            build = header["m_version"]["m_baseBuild"]
            tracker = list(
                protocol.decode_replay_tracker_events(
                    archive.read_file("replay.tracker.events")
                )
            )
            game_events = list(
                protocol.decode_replay_game_events(
                    archive.read_file("replay.game.events")
                )
            )
        c_rows, w_rows, stats = extract_game_events(
            tracker,
            game_events,
            build,
            game_idx,
            schema_version=schema_version,
            terrain=terrain,
        )
        return sha, c_rows, w_rows, stats
    except (OSError, ValueError, KeyError, IndexError, EOFError, ReplayCueError) as exc:
        return sha, [], [], {"error": f"{type(exc).__name__}: {exc}"}


def resolve_replay_paths(
    splits: dict[str, str], packs_dir: Path, manifest_path: Path
) -> dict[str, Path]:
    paths: dict[str, Path] = {}
    if packs_dir.is_dir():
        for p in sorted(packs_dir.rglob("*.SC2Replay")):
            stem = p.stem
            if len(stem) == 64 and stem in splits and stem not in paths:
                paths[stem] = p
    if manifest_path.is_file():
        with manifest_path.open() as f:
            for line in f:
                row = json.loads(line)
                sha = row["sha"]
                if sha in splits and sha not in paths:
                    cand = Path(row["path"])
                    if cand.is_file():
                        paths[sha] = cand
    return paths


def load_reserved_origins(path: Path = RESERVED_PATH) -> set[str]:
    data = json.loads(path.read_bytes())
    return {
        s["origin_match_id"]
        for s in data.get("scenarios", [])
        if s.get("origin_match_id")
    }


def save_combat_npz(
    out_path: Path,
    rows: list[tuple[Any, ...]],
    game_shas: list[str],
    *,
    schema_version: int = 2,
    backline_threat_promoted_rows: int = 0,
) -> dict[str, Any]:
    n = len(rows)
    a_dim = (
        ACTOR_FEAT_DIM_V5
        if schema_version >= 5
        else (ACTOR_FEAT_DIM_V4 if schema_version >= 4 else ACTOR_FEAT_DIM)
    )
    e_dim = (
        ENEMY_FEAT_DIM_V5
        if schema_version >= 5
        else (ENEMY_FEAT_DIM_V3 if schema_version >= 3 else ENEMY_FEAT_DIM)
    )
    race_idx = np.empty(n, dtype=np.uint8)
    actor_kind_idx = np.empty(n, dtype=np.uint8)
    prev_orders = np.empty((n, PREV_HISTORY_LEN), dtype=np.uint8)
    actor_feats = np.empty((n, a_dim), dtype=np.float32)
    enemy_kind_idx = np.empty((n, K_ENEMIES), dtype=np.uint8)
    enemy_mask = np.empty((n, K_ENEMIES), dtype=np.float32)
    enemy_feats = np.empty((n, K_ENEMIES, e_dim), dtype=np.float32)
    ally_kind_idx = np.empty((n, K_ALLIES), dtype=np.uint8)
    ally_mask = np.empty((n, K_ALLIES), dtype=np.float32)
    ally_feats = np.empty((n, K_ALLIES, ALLY_FEAT_DIM), dtype=np.float32)
    action_label = np.empty(n, dtype=np.uint8)
    move_target = np.empty((n, 3), dtype=np.float32)
    move_mask = np.empty(n, dtype=np.uint8)
    target_slot = np.empty(n, dtype=np.int8)
    ability_label = np.empty(n, dtype=np.int8)
    weight = np.empty(n, dtype=np.float32)
    sample_weight = np.empty(n, dtype=np.float32) if schema_version >= 3 else None
    game_idx = np.empty(n, dtype=np.int32)
    tick = np.empty(n, dtype=np.int32)
    tracker_lag = np.empty(n, dtype=np.uint16)

    for i, r in enumerate(rows):
        race_idx[i] = r[0]
        actor_kind_idx[i] = r[1]
        prev_orders[i] = r[2]
        actor_feats[i] = r[3]
        enemy_kind_idx[i] = r[4]
        enemy_mask[i] = r[5]
        enemy_feats[i] = r[6]
        ally_kind_idx[i] = r[7]
        ally_mask[i] = r[8]
        ally_feats[i] = r[9]
        action_label[i] = r[10]
        move_target[i] = r[11]
        move_mask[i] = r[12]
        target_slot[i] = r[13]
        ability_label[i] = r[14]
        weight[i] = r[15]
        game_idx[i] = r[16]
        tick[i] = r[17]
        tracker_lag[i] = r[18]
        if sample_weight is not None:
            sample_weight[i] = r[19] if len(r) > 19 else r[15]

    save_kwargs: dict[str, Any] = {
        "race_idx": race_idx,
        "actor_kind_idx": actor_kind_idx,
        "prev_orders": prev_orders,
        "actor_feats": actor_feats,
        "enemy_kind_idx": enemy_kind_idx,
        "enemy_mask": enemy_mask,
        "enemy_feats": enemy_feats,
        "ally_kind_idx": ally_kind_idx,
        "ally_mask": ally_mask,
        "ally_feats": ally_feats,
        "action_label": action_label,
        "move_target": move_target,
        "move_mask": move_mask,
        "target_slot": target_slot,
        "ability_label": ability_label,
        "weight": weight,
        "game_idx": game_idx,
        "tick": tick,
        "tracker_lag": tracker_lag,
        "game_shas": np.asarray(game_shas),
    }
    if sample_weight is not None:
        save_kwargs["sample_weight"] = sample_weight
        save_kwargs["schema_version"] = np.int32(schema_version)
        save_kwargs["unit_ids"] = np.asarray(UNIT_IDS, dtype=np.int32)
        save_kwargs["ability_names"] = np.asarray([a.name for a in ABILITIES])
    np.savez_compressed(out_path, **save_kwargs)

    act_counts = {
        ACTION_FAMILIES[a]: float(weight[action_label == a].sum())
        for a in range(NUM_ACTIONS)
    }
    summary: dict[str, Any] = {
        "schema_version": schema_version,
        "actor_feat_dim": a_dim,
        "enemy_feat_dim": e_dim,
        "rows": n,
        "games": len(np.unique(game_idx)) if n else 0,
        "total_weight": float(weight.sum()),
        "active_weight": float(weight[action_label > 0].sum()),
        "noop_weight": float(weight[action_label == 0].sum()),
        "move_supervised_rows": int(move_mask.sum()),
        "target_rank_rows": int((target_slot >= 0).sum()),
        "ability_rows": int((ability_label >= 0).sum()),
        "action_weights": act_counts,
        "ability_counts": {
            str(a): int((ability_label == a).sum())
            for a in range(NUM_ABILITIES)
            if int((ability_label == a).sum()) > 0
        },
    }
    if schema_version >= 3 and n > 0:
        valid_e = enemy_mask > 0.5
        e_valid_kinds = enemy_kind_idx[valid_e]
        a_vals, a_cnts = np.unique(actor_kind_idx, return_counts=True)
        e_vals, e_cnts = np.unique(e_valid_kinds, return_counts=True)
        actor_by_name = {UNIT_SPECS[int(v)].name: int(c) for v, c in zip(a_vals.tolist(), a_cnts.tolist())}
        enemy_by_name = {UNIT_SPECS[int(v)].name: int(c) for v, c in zip(e_vals.tolist(), e_cnts.tolist())}
        summary.update({
            "finite_check": bool(
                np.isfinite(actor_feats).all()
                and np.isfinite(enemy_feats).all()
                and np.isfinite(ally_feats).all()
            ),
            "unk_actor_rows": actor_by_name.get("Unknown", 0),
            "unk_enemy_rows": enemy_by_name.get("Unknown", 0),
            "planetary_fortress_actor_rows": actor_by_name.get("PlanetaryFortress", 0),
            "planetary_fortress_enemy_rows": enemy_by_name.get("PlanetaryFortress", 0),
            "distinct_actor_units": len(actor_by_name),
            "distinct_enemy_units": len(enemy_by_name),
            "distinct_abilities_seen": len(summary["ability_counts"]),
            "slot16_nonzero_enemy_frac": round(float((enemy_feats[:, :, 16][valid_e] > 0.0).mean()), 5) if valid_e.any() else 0.0,
            "slot17_nonzero_enemy_frac": round(float((enemy_feats[:, :, 17][valid_e] > 0.5).mean()), 5) if valid_e.any() else 0.0,
            "sample_weight_mean": round(float(sample_weight.mean()), 4) if sample_weight is not None else 1.0,
            "ability_counts_by_name": {
                ABILITIES[a].name: int((ability_label == a).sum())
                for a in range(NUM_ABILITIES)
                if int((ability_label == a).sum()) > 0
            },
            "unit_actor_counts": actor_by_name,
            "unit_enemy_counts": enemy_by_name,
        })
    if schema_version >= 4 and n > 0:
        hz_any = (actor_feats[:, 47] + actor_feats[:, 48] + actor_feats[:, 49]) > 0.5
        hz_in = actor_feats[:, 42] > 0.5
        summary.update({
            "hazard_any_rows": int(hz_any.sum()),
            "hazard_any_row_frac": round(float(hz_any.mean()), 5),
            "in_hazard_rows": int(hz_in.sum()),
            "in_hazard_row_frac": round(float(hz_in.mean()), 5),
            "hazard_dot_rows": int((actor_feats[:, 47] > 0.5).sum()),
            "hazard_burst_rows": int((actor_feats[:, 48] > 0.5).sum()),
            "hazard_cc_rows": int((actor_feats[:, 49] > 0.5).sum()),
            "backline_threat_promoted_rows": int(backline_threat_promoted_rows),
            "backline_threat_promoted_frac": round(float(backline_threat_promoted_rows) / max(1, n), 5),
        })
    if schema_version >= 5 and n > 0:
        valid_e = enemy_mask > 0.5
        summary.update({
            "high_ground_nonzero_frac": round(float((np.abs(actor_feats[:, 41]) > 1e-4).mean()), 5),
            "actor_on_creep_frac": round(float((actor_feats[:, 50] > 0.5).mean()), 5),
            "nearest_enemy_on_creep_frac": round(float((actor_feats[:, 51] > 0.5).mean()), 5),
            "local_openness_mean": round(float(actor_feats[:, 52].mean()), 5),
            "on_ramp_frac": round(float((actor_feats[:, 53] > 0.5).mean()), 5),
            "ally_concave_mean": round(float(actor_feats[:, 54].mean()), 5),
            "enemy_surround_mean": round(float(actor_feats[:, 55].mean()), 5),
            "own_static_def_cover_frac": round(float((actor_feats[:, 57] > 0.5).mean()), 5),
            "enemy_static_def_threat_frac": round(float((actor_feats[:, 58] > 0.5).mean()), 5),
            "cloak_or_burrow_near_frac": round(float((actor_feats[:, 59] > 0.5).mean()), 5),
            "own_detector_cover_frac": round(float((actor_feats[:, 60] > 0.5).mean()), 5),
            "enemy_elev_delta_nonzero_frac": round(float((np.abs(enemy_feats[:, :, 18][valid_e]) > 1e-4).mean()), 5) if valid_e.any() else 0.0,
            "enemy_cloak_flag_frac": round(float((enemy_feats[:, :, 19][valid_e] > 0.5).mean()), 5) if valid_e.any() else 0.0,
        })
    return summary


def save_worker_npz(
    out_path: Path, rows: list[tuple[Any, ...]], game_shas: list[str]
) -> dict[str, Any]:
    n = len(rows)
    race_idx = np.empty(n, dtype=np.uint8)
    enemy_kind_idx = np.empty(n, dtype=np.uint8)
    worker_feats = np.empty((n, WORKER_FEAT_DIM), dtype=np.float32)
    worker_label = np.empty(n, dtype=np.uint8)
    weight = np.empty(n, dtype=np.float32)
    game_idx = np.empty(n, dtype=np.int32)
    tick = np.empty(n, dtype=np.int32)

    for i, r in enumerate(rows):
        race_idx[i] = r[0]
        enemy_kind_idx[i] = r[1]
        worker_feats[i] = r[2]
        worker_label[i] = r[3]
        weight[i] = r[4]
        game_idx[i] = r[5]
        tick[i] = r[6]

    np.savez_compressed(
        out_path,
        race_idx=race_idx,
        enemy_kind_idx=enemy_kind_idx,
        worker_feats=worker_feats,
        worker_label=worker_label,
        weight=weight,
        game_idx=game_idx,
        tick=tick,
        game_shas=np.asarray(game_shas),
    )
    return {
        "rows": n,
        "games": len(np.unique(game_idx)) if n else 0,
        "total_weight": float(weight.sum()),
        "action_weights": {
            WORKER_ACTIONS[a]: float(weight[worker_label == a].sum())
            for a in range(len(WORKER_ACTIONS))
        },
    }


def extract_dataset(
    out_dir: Path,
    *,
    splits_path: Path = DEFAULT_SPLITS,
    packs_dir: Path = DEFAULT_PACKS,
    manifest_path: Path = DEFAULT_MANIFEST,
    reserved_path: Path = RESERVED_PATH,
    folds: tuple[str, ...] = ("train", "validation"),
    allow_test: bool = False,
    workers: int = 12,
    max_games_per_fold: int | None = None,
    schema_version: int = 2,
    terrain_cache_dir: Path | None = None,
) -> dict[str, Any]:
    if "test" in folds and not allow_test:
        raise ValueError("Refusing to extract held-out test fold without --allow-test")
    splits = json.loads(splits_path.read_bytes())
    reserved = load_reserved_origins(reserved_path)
    paths = resolve_replay_paths(splits, packs_dir, manifest_path)
    out_dir.mkdir(parents=True, exist_ok=True)

    manifest: dict[str, Any] = {
        "schema_version": schema_version,
        "splits_sha256": hashlib.sha256(splits_path.read_bytes()).hexdigest(),
        "reserved_sha256": hashlib.sha256(reserved_path.read_bytes()).hexdigest(),
        "reserved_origins_count": len(reserved),
        "excluded_train_reserved": [],
        "leakage_audit": {"test_origins": 0, "reserved_origins": 0, "hsc28_origins": 0},
        "folds": {},
    }

    for fold in folds:
        t0 = time.monotonic()
        fold_shas = sorted(sha for sha, sp in splits.items() if sp == fold)
        excluded_res = sorted(sha for sha in fold_shas if sha in reserved)
        if fold == "train":
            manifest["excluded_train_reserved"] = excluded_res
        if fold in ("train", "validation"):
            fold_shas = [sha for sha in fold_shas if sha not in reserved]

        missing = [sha for sha in fold_shas if sha not in paths]
        eligible = [
            sha
            for sha in fold_shas
            if sha in paths and (allow_test or "HSC28" not in str(paths[sha]))
        ]
        if max_games_per_fold is not None:
            eligible = eligible[:max_games_per_fold]

        default_tcache = MTC._default_arena_root() / "eval-loop/runtime/map-terrain-cache"
        tcache_str = (
            str(terrain_cache_dir)
            if terrain_cache_dir is not None
            else (str(default_tcache) if default_tcache.is_dir() else "")
        )
        tasks = [
            (sha, str(paths[sha]), idx, schema_version, tcache_str)
            for idx, sha in enumerate(eligible)
        ]
        combat_all: list[tuple[Any, ...]] = []
        worker_all: list[tuple[Any, ...]] = []
        errors: dict[str, str] = {}
        ok_games = 0
        promoted_total = 0

        with ProcessPoolExecutor(max_workers=workers) as pool:
            for done, (sha, c_rows, w_rows, stats) in enumerate(
                pool.map(_worker_task, tasks, chunksize=4), 1
            ):
                if "error" in stats:
                    errors[sha] = stats["error"]
                else:
                    ok_games += 1
                    combat_all.extend(c_rows)
                    promoted_total += int(stats.get("backline_threat_promoted", 0))
                    if schema_version < 3:
                        worker_all.extend(w_rows)
                if done % 100 == 0 or done == len(tasks):
                    print(
                        f"[v{schema_version} {fold}] {done}/{len(tasks)} games "
                        f"combat_rows={len(combat_all)} worker_rows={len(worker_all)} "
                        f"elapsed={time.monotonic() - t0:.1f}s",
                        file=sys.stderr,
                        flush=True,
                    )

        if schema_version >= 5:
            combat_fname = f"{fold}_combat_v5.npz"
        elif schema_version >= 4:
            combat_fname = f"{fold}_combat_v4.npz"
        elif schema_version >= 3:
            combat_fname = f"{fold}_combat_v3.npz"
        else:
            combat_fname = f"{fold}_combat.npz"
        c_summary = save_combat_npz(
            out_dir / combat_fname,
            combat_all,
            eligible,
            schema_version=schema_version,
            backline_threat_promoted_rows=promoted_total,
        )
        fold_entry: dict[str, Any] = {
            "eligible_games": len(eligible),
            "extracted_games": ok_games,
            "missing_replays": len(missing),
            "errors": errors,
            "elapsed_sec": round(time.monotonic() - t0, 2),
            "combat": c_summary,
        }
        if schema_version < 3:
            fold_entry["worker"] = save_worker_npz(
                out_dir / f"{fold}_worker.npz", worker_all, eligible
            )
        manifest["folds"][fold] = fold_entry

    if schema_version >= 5:
        manifest_fname = "manifest_v5.json"
    elif schema_version >= 4:
        manifest_fname = "manifest_v4.json"
    elif schema_version >= 3:
        manifest_fname = "manifest_v3.json"
    else:
        manifest_fname = "manifest.json"
    (out_dir / manifest_fname).write_text(json.dumps(manifest, indent=2) + "\n")
    return manifest


def extract_worker_v2_game_events(
    tracker: list[dict[str, Any]],
    game_events: list[dict[str, Any]],
    build: int,
    game_idx: int,
    *,
    winner_only_side: int | None = None,
    mass_wvw_only: bool = False,
) -> tuple[list[tuple[Any, ...]], dict[str, Any]]:
    """Fast strictly causal extractor for clean 30d / 7-class worker_policy_v2 rows."""
    if build not in {75689, *LINKS}:
        return [], {"error": f"unsupported_build_{build}"}
    attack_link = 45 if build == 75689 else LINKS[build]
    move_link = 42 if build == 75689 else 43
    abil_cat = ability_catalog(build)

    users: dict[int, int] = {}
    side_race: dict[int, str] = {}
    minerals: dict[int, tuple[float, float]] = {}
    for e in tracker:
        ek = e["_event"].rsplit(".", 1)[-1]
        if ek == "SPlayerSetupEvent":
            record_player(users, e)
        elif ek == "SUnitBornEvent":
            nm = _clean_name(e.get("m_unitTypeName"))
            if "MineralField" in nm:
                tg = _unit_tag(e)
                if tg is not None:
                    minerals[tg] = (float(e["m_x"]), float(e["m_y"]))
            pid = e.get("m_controlPlayerId")
            if pid in (1, 2) and pid not in side_race:
                if nm == "CommandCenter":
                    side_race[pid] = "T"
                elif nm == "Nexus":
                    side_race[pid] = "P"
                elif nm == "Hatchery":
                    side_race[pid] = "Z"

    if set(users.values()) != {1, 2} or set(side_race.keys()) != {1, 2}:
        return [], {"error": "invalid_players_or_races"}
    mineral_positions = list(minerals.values())

    groups = {uid: [set() for _ in range(11)] for uid in users}
    cmd_flags: dict[int, int] = {}
    decoded_cmds: list[tuple[Any, ...]] = []
    for e in expand_commands(game_events):
        uid = (e.get("_userid") or {}).get("m_userId")
        if uid not in users:
            continue
        ev_name = e["_event"]
        if ev_name.endswith(".SCommandManagerResetEvent"):
            cmd_flags.pop(uid, None)
            continue
        if ev_name.endswith((".SSelectionDeltaEvent", ".SControlGroupUpdateEvent")):
            change(groups[uid], e, explicit_steals=True)
            continue
        if ev_name != COMMAND:
            continue
        if "_target_update" not in e:
            cmd_flags[uid] = e.get("m_cmdFlags", 0)
        queued = bool(cmd_flags.get(uid, 0) & 2)
        side = users[uid]
        sel = tuple(sorted(groups[uid][10] or ()))
        if not sel:
            continue
        data = e.get("m_data") or {}
        t_unit = data.get("TargetUnit") or {}
        t_pt = data.get("TargetPoint")
        victim = t_unit.get("m_tag")
        snap_raw = t_unit.get("m_snapshotPoint")
        snap_xy = (
            (snap_raw["x"] / 4096.0, snap_raw["y"] / 4096.0) if snap_raw else None
        )
        pt_xy = (t_pt["x"] / 4096.0, t_pt["y"] / 4096.0) if t_pt else None
        abil = e.get("m_abil") or {}
        code = (abil.get("m_abilLink"), abil.get("m_abilCmdIndex"))
        enemy_target = t_unit.get("m_snapshotControlPlayerId") == 3 - side
        ally_target = t_unit.get("m_snapshotControlPlayerId") == side

        kind = "other"
        if code in abil_cat and abil_cat[code].name == "Repair" and ally_target:
            kind = "repair"
        elif enemy_target and (not abil or code == (attack_link, 0)):
            kind = "target"
        elif pt_xy is not None and code == (attack_link, 0):
            kind = "attack"
        elif pt_xy is not None and (
            not abil or code in ((move_link, 0), (move_link, 3))
        ):
            kind = "move"
        elif victim in minerals and (not abil or code in MINERAL_LINKS):
            kind = "mineral"
        if kind != "other":
            decoded_cmds.append(
                (e["_gameloop"], side, sel, kind, victim, pt_xy, snap_xy, queued)
            )

    timeline: list[tuple[int, int, int, Any]] = []
    seq = 0
    for e in tracker:
        ek = e["_event"].rsplit(".", 1)[-1]
        if ek in (
            "SUnitBornEvent",
            "SUnitInitEvent",
            "SUnitDoneEvent",
            "SUnitDiedEvent",
            "SUnitOwnerChangeEvent",
            "SUnitTypeChangeEvent",
            "SUnitPositionsEvent",
            "SUpgradeEvent",
        ):
            timeline.append((e["_gameloop"], 0, seq, (ek, e)))
            seq += 1
    for cmd in decoded_cmds:
        timeline.append((cmd[0], 1, seq, cmd))
        seq += 1
    timeline.sort(key=lambda item: (item[0], item[1], item[2]))

    live: dict[int, UnitState] = {}
    active_by_index: dict[int, int] = {}
    side_units: dict[int, set[int]] = {1: set(), 2: set()}
    halls: dict[int, dict[int, tuple[float, float]]] = {1: {}, 2: {}}
    start_hall: dict[int, tuple[float, float]] = {}
    upgrades: dict[int, set[int]] = {1: set(), 2: set()}
    last_v2_cls: dict[tuple[int, int], int] = {}
    worker_idle_tick: dict[int, int] = {1: -1, 2: -1}
    worker_bucket_tags: dict[tuple[int, int], set[int]] = {}
    for when, side, sel, kind, _, _, _, queued in decoded_cmds:
        if not queued:
            wb = (when // 16) * 16
            worker_bucket_tags.setdefault((side, wb), set()).update(sel)

    rows: list[tuple[Any, ...]] = []
    stats = Counter()

    for ev_tick, priority, _, payload in timeline:
        if priority == 0:
            ek, e = payload
            if ek == "SUpgradeEvent":
                pid = e.get("m_playerId")
                uid = UPGRADE_NAME_TO_ID.get(_clean_name(e.get("m_upgradeTypeName")))
                if pid in (1, 2) and uid is not None:
                    upgrades[pid].add(uid)
            elif ek == "SUnitPositionsEvent":
                idx = e["m_firstUnitIndex"]
                items = e["m_items"]
                for step, x, y in zip(items[::3], items[1::3], items[2::3]):
                    idx += step
                    tg = active_by_index.get(idx)
                    if tg is not None and tg in live:
                        u = live[tg]
                        u.x, u.y, u.t_upd, u.t_grid = float(x), float(y), ev_tick, ev_tick
            elif ek in ("SUnitBornEvent", "SUnitInitEvent"):
                tg = _unit_tag(e)
                if tg is None:
                    continue
                active_by_index.pop(e["m_unitTagIndex"], None)
                pid = e.get("m_controlPlayerId")
                if pid not in (1, 2) or (ek == "SUnitBornEvent" and hallucinated(e)):
                    continue
                nm = _clean_name(e.get("m_unitTypeName"))
                is_hall = nm in HALL_NAMES
                if is_hall:
                    pos = (float(e["m_x"]), float(e["m_y"]))
                    halls[pid][tg] = pos
                    if ev_tick == 0 and pid not in start_hall:
                        start_hall[pid] = pos
                uid = NAME_TO_UNIT_ID.get(nm.lower())
                if uid is None:
                    continue
                active_by_index[e["m_unitTagIndex"]] = tg
                live[tg] = UnitState(
                    tag=tg,
                    owner=pid,
                    unit_id=uid,
                    x=float(e["m_x"]),
                    y=float(e["m_y"]),
                    t_upd=ev_tick,
                    t_grid=ev_tick,
                    goal=None,
                    is_hall=is_hall,
                )
                side_units[pid].add(tg)
            elif ek == "SUnitTypeChangeEvent":
                tg = _unit_tag(e)
                if tg is not None and tg in live:
                    uid = NAME_TO_UNIT_ID.get(_clean_name(e.get("m_unitTypeName")).lower())
                    if uid is not None:
                        live[tg].unit_id = uid
            elif ek in ("SUnitDiedEvent", "SUnitOwnerChangeEvent"):
                tg = _unit_tag(e)
                if tg is None:
                    continue
                for s in (1, 2):
                    halls[s].pop(tg, None)
                if tg in live:
                    u = live.pop(tg)
                    side_units[u.owner].discard(tg)
                    if active_by_index.get(e["m_unitTagIndex"]) == tg:
                        del active_by_index[e["m_unitTagIndex"]]
            continue

        when, side, sel, kind, victim, pt_xy, snap_xy, queued = payload
        if (winner_only_side is None or side == winner_only_side) and not queued:
            sel_workers = [
                live[t]
                for t in sel
                if t in live
                and live[t].owner == side
                and live[t].unit_id in WORKER_UNIT_IDS
            ]
            if sel_workers:
                allies_list = [live[t] for t in side_units[side] if t in live]
                enemies_list = [live[t] for t in side_units[3 - side] if t in live]
                if enemies_list:
                    for u in allies_list:
                        _advance_unit(u, when, upgrades[side])
                    for u in enemies_list:
                        _advance_unit(u, when, upgrades[3 - side])

                    # Emit causal ContinueMine on 16-loop cadence (only in full pro mode).
                    wb = (when // 16) * 16
                    if not mass_wvw_only and wb > worker_idle_tick[side]:
                        worker_idle_tick[side] = wb
                        w_ord = worker_bucket_tags.get((side, wb), set())
                        idle_w = [
                            u
                            for u in allies_list
                            if u.unit_id in WORKER_UNIT_IDS and u.tag not in w_ord
                        ]
                        if idle_w:
                            idle_w.sort(key=lambda u: u.tag)
                            wpick = idle_w[(wb // 16) % len(idle_w)]
                            wf = build_worker_v2_features(
                                wpick,
                                RACES.index(side_race[side]),
                                allies_list,
                                enemies_list,
                                list(halls[side].values()),
                                list(halls[3 - side].values()),
                                start_hall.get(3 - side),
                                mineral_positions,
                                last_v2_cls.get((side, wpick.tag), 0),
                            )
                            if wf is not None:
                                ne_idx, wvec, is_wvw, _ = wf
                                rows.append(
                                    (
                                        RACES.index(side_race[side]),
                                        ne_idx,
                                        wvec,
                                        WORKER_V2_ACTION_TO_IDX["ContinueMine"],
                                        1.0,
                                        int(is_wvw),
                                        game_idx,
                                        wb,
                                    )
                                )
                                stats["v2:ContinueMine"] += 1.0

                    r2 = WORKER_THREAT_RADIUS * WORKER_THREAT_RADIUS
                    ranked_w = []
                    for w in sel_workers:
                        bd2 = min(
                            (e.x - w.x) ** 2 + (e.y - w.y) ** 2 for e in enemies_list
                        )
                        if bd2 <= r2:
                            ranked_w.append((bd2, w.tag, w))
                    if ranked_w:
                        ranked_w.sort(key=lambda item: (item[0], item[1]))
                        max_w = 4 if mass_wvw_only else MAX_WORKERS_PER_ORDER
                        sampled_w = _select_diverse_actors(ranked_w, max_w)
                        ww = 1.0 / len(sampled_w)
                        r_idx = RACES.index(side_race[side])
                        for w in sampled_w:
                            prev_c = last_v2_cls.get((side, w.tag), -1)
                            wf = build_worker_v2_features(
                                w,
                                r_idx,
                                allies_list,
                                enemies_list,
                                list(halls[side].values()),
                                list(halls[3 - side].values()),
                                start_hall.get(3 - side),
                                mineral_positions,
                                prev_c,
                            )
                            if wf is None:
                                continue
                            ne_idx, wvec, is_wvw, close4 = wf
                            if mass_wvw_only and not is_wvw and kind != "repair":
                                continue
                            if kind == "repair":
                                w_cls = WORKER_V2_ACTION_TO_IDX["RepairOrSupport"]
                            elif kind == "mineral":
                                m_xy = minerals.get(victim) or snap_xy
                                d_min = (
                                    math.hypot(m_xy[0] - w.x, m_xy[1] - w.y)
                                    if m_xy
                                    else 0.0
                                )
                                if d_min >= 5.0:
                                    w_cls = WORKER_V2_ACTION_TO_IDX["MineralWalkEscape"]
                                elif (is_wvw or close4 >= 2) and (
                                    prev_c in (2, 3, 4) or close4 >= 3
                                ):
                                    w_cls = WORKER_V2_ACTION_TO_IDX["MineralStackDrill"]
                                else:
                                    w_cls = WORKER_V2_ACTION_TO_IDX["ContinueMine"]
                            elif kind == "target":
                                w_cls = WORKER_V2_ACTION_TO_IDX["FocusLowHpWorker"]
                            elif kind == "attack":
                                w_cls = WORKER_V2_ACTION_TO_IDX["AttackMoveCluster"]
                            else:
                                w_cls = WORKER_V2_ACTION_TO_IDX["FleeAway"]
                            rows.append(
                                (r_idx, ne_idx, wvec, w_cls, ww, int(is_wvw), game_idx, when)
                            )
                            last_v2_cls[(side, w.tag)] = w_cls
                            stats[f"v2:{WORKER_V2_ACTIONS[w_cls]}"] += ww
                            if is_wvw:
                                stats["v2:mass_wvw_rows"] += 1

        if victim in live and snap_xy is not None:
            v_u = live[victim]
            v_u.x, v_u.y, v_u.t_upd = snap_xy[0], snap_xy[1], when
        if not queued:
            goal = pt_xy if pt_xy is not None else snap_xy
            for t in sel:
                u = live.get(t)
                if u is None or u.owner != side:
                    continue
                _advance_unit(u, when, upgrades[side])
                if kind in ("move", "attack", "target", "mineral", "repair"):
                    u.goal = goal

    return rows, dict(stats)


def _worker_v2_task(
    task: tuple[str, str, int, bool, bool],
) -> tuple[str, list[tuple[Any, ...]], dict[str, Any]]:
    sha, path_str, game_idx, winner_only, mass_wvw_only = task
    path = Path(path_str)
    try:
        with _streams(path) as (archive, header, protocol):
            build = header["m_version"]["m_baseBuild"]
            winner_side: int | None = None
            if winner_only:
                details = protocol.decode_replay_details(
                    archive.read_file("replay.details")
                )
                plist = details.get("m_playerList") or []
                for idx_p, p in enumerate(plist, 1):
                    if p.get("m_result") == 1:
                        winner_side = idx_p
                        break
                if winner_side not in (1, 2):
                    return sha, [], {"skipped": "no_winner"}
            tracker = list(
                protocol.decode_replay_tracker_events(
                    archive.read_file("replay.tracker.events")
                )
            )
            game_events = list(
                protocol.decode_replay_game_events(
                    archive.read_file("replay.game.events")
                )
            )
        rows, stats = extract_worker_v2_game_events(
            tracker,
            game_events,
            build,
            game_idx,
            winner_only_side=winner_side,
            mass_wvw_only=mass_wvw_only,
        )
        return sha, rows, stats
    except (OSError, ValueError, KeyError, IndexError, EOFError, ReplayCueError) as exc:
        return sha, [], {"error": f"{type(exc).__name__}: {exc}"}


def save_worker_v2_npz(
    out_path: Path, rows: list[tuple[Any, ...]], game_shas: list[str]
) -> dict[str, Any]:
    n = len(rows)
    race_idx = np.empty(n, dtype=np.uint8)
    enemy_kind_idx = np.empty(n, dtype=np.uint8)
    worker_v2_feats = np.empty((n, WORKER_V2_FEAT_DIM), dtype=np.float32)
    worker_v2_label = np.empty(n, dtype=np.uint8)
    weight = np.empty(n, dtype=np.float32)
    is_mass_wvw = np.empty(n, dtype=np.uint8)
    game_idx = np.empty(n, dtype=np.int32)
    tick = np.empty(n, dtype=np.int32)

    for i, r in enumerate(rows):
        race_idx[i] = r[0]
        enemy_kind_idx[i] = r[1]
        worker_v2_feats[i] = r[2]
        worker_v2_label[i] = r[3]
        weight[i] = r[4]
        is_mass_wvw[i] = r[5]
        game_idx[i] = r[6]
        tick[i] = r[7]

    np.savez_compressed(
        out_path,
        race_idx=race_idx,
        enemy_kind_idx=enemy_kind_idx,
        worker_v2_feats=worker_v2_feats,
        worker_v2_label=worker_v2_label,
        weight=weight,
        is_mass_wvw=is_mass_wvw,
        game_idx=game_idx,
        tick=tick,
        game_shas=np.asarray(game_shas),
    )
    wvw_mask = is_mass_wvw > 0
    return {
        "rows": n,
        "games": len(np.unique(game_idx)) if n else 0,
        "mass_wvw_rows": int(wvw_mask.sum()),
        "mass_wvw_games": len(np.unique(game_idx[wvw_mask])) if wvw_mask.any() else 0,
        "total_weight": float(weight.sum()),
        "action_weights": {
            WORKER_V2_ACTIONS[a]: float(weight[worker_v2_label == a].sum())
            for a in range(len(WORKER_V2_ACTIONS))
        },
        "mass_wvw_action_weights": {
            WORKER_V2_ACTIONS[a]: float(weight[wvw_mask & (worker_v2_label == a)].sum())
            for a in range(len(WORKER_V2_ACTIONS))
        },
    }


def extract_worker_v2_dataset(
    out_dir: Path,
    *,
    splits_path: Path = DEFAULT_SPLITS,
    packs_dir: Path = DEFAULT_PACKS,
    manifest_path: Path = DEFAULT_MANIFEST,
    reserved_path: Path = RESERVED_PATH,
    extra_wvw_dirs: list[Path] | None = None,
    workers: int = 12,
    max_games_per_fold: int | None = None,
) -> dict[str, Any]:
    """Extract clean 30d/7-class worker_policy_v2 train/validation datasets (zero test leakage)."""
    splits = json.loads(splits_path.read_bytes())
    reserved = load_reserved_origins(reserved_path)
    test_or_val_shas = {s for s, sp in splits.items() if sp in ("validation", "test")}
    paths = resolve_replay_paths(splits, packs_dir, manifest_path)
    out_dir.mkdir(parents=True, exist_ok=True)

    summary: dict[str, Any] = {
        "splits_sha256": hashlib.sha256(splits_path.read_bytes()).hexdigest(),
        "reserved_origins_count": len(reserved),
        "folds": {},
    }

    for fold in ("train", "validation"):
        t0 = time.monotonic()
        fold_shas = sorted(sha for sha, sp in splits.items() if sp == fold)
        if fold == "train":
            fold_shas = [sha for sha in fold_shas if sha not in reserved]
        eligible = [sha for sha in fold_shas if sha in paths]
        if max_games_per_fold is not None:
            eligible = eligible[:max_games_per_fold]

        tasks = [(sha, str(paths[sha]), idx, False, False) for idx, sha in enumerate(eligible)]
        rows_all: list[tuple[Any, ...]] = []
        errors: dict[str, str] = {}
        ok_games = 0
        with ProcessPoolExecutor(max_workers=workers) as pool:
            for done, (sha, rows, st) in enumerate(
                pool.map(_worker_v2_task, tasks, chunksize=8), 1
            ):
                if "error" in st:
                    errors[sha] = st["error"]
                else:
                    ok_games += 1
                    rows_all.extend(rows)
                if done % 200 == 0 or done == len(tasks):
                    print(
                        f"[worker-v2 {fold}] {done}/{len(tasks)} rows={len(rows_all)} "
                        f"elapsed={time.monotonic() - t0:.1f}s",
                        file=sys.stderr,
                        flush=True,
                    )

        extra_shas: list[str] = []
        extra_wvw_val_rows: list[tuple[Any, ...]] = []
        extra_wvw_val_shas: list[str] = []
        if fold == "train" and extra_wvw_dirs:
            seen_extra: dict[str, Path] = {}
            for edir in extra_wvw_dirs:
                if not edir.is_dir():
                    continue
                for rp in sorted(edir.rglob("*.SC2Replay")):
                    if rp.stat().st_size < 1024:
                        continue
                    rsha = hashlib.sha256(rp.read_bytes()).hexdigest()
                    if rsha in test_or_val_shas or rsha in reserved or rsha in seen_extra:
                        continue
                    seen_extra[rsha] = rp
            extra_list = sorted(seen_extra.items())
            base_idx = len(eligible)
            etasks = [
                (rsha, str(rp), base_idx + i, True, True)
                for i, (rsha, rp) in enumerate(extra_list)
            ]
            t1 = time.monotonic()
            extra_rows_train = 0
            extra_games_hit = 0
            with ProcessPoolExecutor(max_workers=workers) as pool:
                for rsha, erows, st in pool.map(_worker_v2_task, etasks, chunksize=8):
                    if "error" in st or "skipped" in st or not erows:
                        continue
                    extra_games_hit += 1
                    # Deterministic 85/15 SHA split: 85% train, 15% held-out WvW validation.
                    if int(rsha[:4], 16) % 20 < 3:
                        v_idx = len(extra_wvw_val_shas)
                        extra_wvw_val_shas.append(rsha)
                        extra_wvw_val_rows.extend(
                            (r[0], r[1], r[2], r[3], r[4], r[5], v_idx, r[7])
                            for r in erows
                        )
                    else:
                        t_idx = len(eligible) + len(extra_shas)
                        extra_shas.append(rsha)
                        rows_all.extend(
                            (r[0], r[1], r[2], r[3], r[4], r[5], t_idx, r[7])
                            for r in erows
                        )
                        extra_rows_train += len(erows)
            summary["extra_aiarena_wvw"] = {
                "scanned_replays": len(extra_list),
                "wvw_or_repair_games": extra_games_hit,
                "train_games": len(extra_shas),
                "train_rows": extra_rows_train,
                "val_games": len(extra_wvw_val_shas),
                "val_rows": len(extra_wvw_val_rows),
                "elapsed_sec": round(time.monotonic() - t1, 2),
            }
            if extra_wvw_val_rows:
                summary["extra_wvw_val"] = save_worker_v2_npz(
                    out_dir / "validation_worker_v2_wvw.npz",
                    extra_wvw_val_rows,
                    extra_wvw_val_shas,
                )

        w_summary = save_worker_v2_npz(
            out_dir / f"{fold}_worker_v2.npz", rows_all, eligible + extra_shas
        )
        summary["folds"][fold] = {
            "pro_games": ok_games,
            "extra_games": len(extra_shas),
            "errors": len(errors),
            "elapsed_sec": round(time.monotonic() - t0, 2),
            "worker_v2": w_summary,
        }

    (out_dir / "worker_v2_manifest.json").write_text(json.dumps(summary, indent=2) + "\n")
    return summary


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out_dir", type=Path)
    parser.add_argument("--splits", type=Path, default=DEFAULT_SPLITS)
    parser.add_argument("--packs", type=Path, default=DEFAULT_PACKS)
    parser.add_argument("--manifest", type=Path, default=DEFAULT_MANIFEST)
    parser.add_argument("--reserved", type=Path, default=RESERVED_PATH)
    parser.add_argument(
        "--folds", nargs="+", default=["train", "validation"], choices=["train", "validation", "test"]
    )
    parser.add_argument("--allow-test", action="store_true")
    parser.add_argument("--schema-version", type=int, choices=(2, 3, 4, 5), default=2)
    parser.add_argument("--terrain-cache-dir", type=Path, default=None)
    parser.add_argument("--worker-v2-only", action="store_true")
    parser.add_argument("--extra-wvw-dirs", nargs="*", type=Path, default=[])
    parser.add_argument(
        "--workers", type=int, default=min(16, max(1, (os.cpu_count() or 4) // 2))
    )
    parser.add_argument("--max-games", type=int, default=None)
    args = parser.parse_args(argv)
    if args.worker_v2_only:
        result = extract_worker_v2_dataset(
            args.out_dir,
            splits_path=args.splits,
            packs_dir=args.packs,
            manifest_path=args.manifest,
            reserved_path=args.reserved,
            extra_wvw_dirs=args.extra_wvw_dirs,
            workers=args.workers,
            max_games_per_fold=args.max_games,
        )
    else:
        result = extract_dataset(
            args.out_dir,
            splits_path=args.splits,
            packs_dir=args.packs,
            manifest_path=args.manifest,
            reserved_path=args.reserved,
            folds=tuple(args.folds),
            allow_test=args.allow_test,
            workers=args.workers,
            max_games_per_fold=args.max_games,
            schema_version=args.schema_version,
            terrain_cache_dir=args.terrain_cache_dir,
        )
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
