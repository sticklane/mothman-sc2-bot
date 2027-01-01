"""Stage-2 live-state KL-regularized Advantage-Weighted Regression (AWR) trainer.

Unlocks pro-combat-v2's live-only SC2 input slots:
  - actor_feats[37..42]: live_known, hp_frac, energy_frac, weapon_ready, high_ground_adv
  - enemy_feats[13..16]: live_known, enemy_hp_frac, enemy_shield_frac
  - ally_feats[8]: ally_hp_frac

Ingests per-side live decision logs (`p1_pro_traj.jsonl`, `p2_pro_traj.jsonl`) paired with
each duel's `arena.json` and `.SC2Replay` tracker events, assigns strictly per-front and
per-unit trade + micro credit, and jointly optimizes:
  L = L_AWR_live + lambda_BC * L_Pro_BC(data-v2.1/train) + lambda_KL * D_KL(pi || pi_v2.1)

Strictly refuses any duel whose origin_match_id is outside canonical splits.json `train`
or inside expansion_contacts.json RESERVED. Never inspects or trains on held-out 2026 test.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import math
import time
from collections import defaultdict
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

import numpy as np
import torch
from clips import ReplayCueError, _streams
from pro_combat_schema import (
    ACTION_TO_IDX,
    ACTOR_FEAT_DIM,
    ACTOR_FEAT_DIM_V4,
    ACTOR_FEAT_DIM_V5,
    ACTOR_LIVE_COLS,
    ACTOR_LIVE_COLS_V5,
    ALLY_FEAT_DIM,
    ALLY_LIVE_COLS,
    AOE_ABILITY_INDICES,
    ARMED_STATIC_DEFENSE_IDS,
    DEFAULT_SPELL_THRESHOLDS,
    ENEMY_FEAT_DIM,
    ENEMY_FEAT_DIM_V3,
    ENEMY_FEAT_DIM_V5,
    ENEMY_LIVE_COLS,
    ENGAGEMENT_RADIUS,
    K_ALLIES,
    K_ENEMIES,
    NAME_TO_UNIT_ID,
    NUM_ABILITIES,
    NUM_ACTIONS,
    NUM_WORKER_V2_ACTIONS,
    PREV_EMB_DIM,
    PREV_HISTORY_LEN,
    RACES,
    SPATIAL_ACTION_INDICES,
    UNIT_EMB_DIM,
    UNIT_IDS,
    UNIT_VOCAB_SIZE,
    WORKER_UNIT_IDS,
    WORKER_V2_ACTIONS,
    WORKER_V2_FEAT_DIM,
    WORKER_V2_LIVE_COLS,
    approx_max_ehp,
    approx_shot_damage,
    load_bundle,
    reference_forward,
    reference_worker_forward,
    reference_worker_v2_forward,
    schema_metadata,
    unit_idx,
    unit_spec,
    validate_bundle,
)
from torch import nn
from torch.nn import functional as F
from train_pro_combat_v2 import (
    DEFAULT_SPLITS,
    RESERVED_PATH,
    ProCombatV2Net,
    WorkerDefenseNet,
    WorkerPolicyV2Net,
    _batch_loss,
    _export_layernorm,
    _export_linear,
    _round_list,
    augment_worker_v2_race_swap,
    calibrate_on_validation,
    evaluate_predictions,
    load_combat_tensors,
    predict_dataset,
    probe_worker_v2_behaviors,
    train_worker_policy_v2,
    verify_zero_leakage,
)

DEFAULT_BASE_MODEL = Path(
    "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/"
    "pro-combat-v2-20261227/models-v2.1/pro_combat_v2.json"
)
DEFAULT_OFFLINE_DATA = Path(
    "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/"
    "pro-combat-v2-20261227/data-v2.1"
)

RACE_STR_TO_IDX: dict[str, int] = {
    "T": 0,
    "TERRAN": 0,
    "P": 1,
    "PROTOSS": 1,
    "Z": 2,
    "ZERG": 2,
}
ESCAPE_SELF_ABILITIES = frozenset({3, 7, 10})  # BurrowDown, MedivacBoost, CloakOn
BLINK_ABILITIES = frozenset({13})  # Blink / ShadowStride (HP-gated in Stage-2)
MOBILITY_POINT_ABILITIES = frozenset({13, 14})  # Blink, AdeptShade
ECON_SCORING_MODES = frozenset({"mineral-defense", "worker-runby"})
ECON_CATEGORIES = frozenset({"runby-defense", "mineral-defense", "worker-runby"})
CAST_ACTION_INDICES = (11, 12, 13)
DIRECT_TARGET_ACTION_IDX = 3
KEY_TRACKED_SPELLS: tuple[tuple[int, str, int], ...] = (
    (0, "Stimpack", 11),
    (13, "Blink", 12),
    (22, "CorrosiveBile", 12),
    (17, "PsiStorm", 12),
    (9, "Snipe", 13),
    (24, "FungalGrowth", 12),
    (14, "AdeptShade", 12),
    (11, "KD8Charge", 12),
    (23, "Transfuse", 13),
)
# Per-archetype live P(Cast | Act-13) preservation checks: (name, unit_ids, cast_cls, requires_u0).
CORE_LIVE_SPELL_ARCHETYPES: tuple[tuple[str, tuple[int, ...], int, bool], ...] = (
    ("Stimpack", (48, 51), 11, True),
    ("Blink", (74,), 12, True),
    ("AdeptShade", (311,), 12, False),
    ("KD8Charge", (49,), 12, False),
    ("FungalGrowth", (111,), 12, False),
    ("Transfuse", (126,), 13, False),
    ("Snipe", (50,), 13, False),
    ("CorrosiveBile", (688,), 12, False),
)
ENERGY_CASTER_UNIT_IDS = frozenset({50, 75, 77, 111, 126, 495, 499})
ARMED_STATIC_DEFENSE_IDXS = frozenset(unit_idx(uid) for uid in ARMED_STATIC_DEFENSE_IDS)
# Fortified ground threats: Bunker, AutoTurret, PhotonCannon, SpineCrawler, PlanetaryFortress,
# SiegeTankSieged, LurkerMPBurrowed, LiberatorAG, ShieldBattery.
FORTIFIED_GROUND_DEFENSE_IDXS = frozenset(
    unit_idx(uid) for uid in (24, 31, 66, 98, 130, 32, 503, 734, 1910)
)
# Fortified air threats: MissileTurret, Bunker, AutoTurret, PhotonCannon, SporeCrawler, ShieldBattery.
FORTIFIED_AIR_DEFENSE_IDXS = frozenset(
    unit_idx(uid) for uid in (23, 24, 31, 66, 99, 1910)
)
TAG32_MASK = 0xFFFFFFFF


@dataclass
class Stage2Config:
    """Hyperparameters for Stage-2 credit assignment and KL-AWR optimization."""

    # Credit assignment
    front_death_radius: float = 24.0
    front_match_radius: float = 20.0
    front_trade_scale: float = 0.60
    trade_paired_weight: float = 0.70
    trade_abs_weight: float = 0.30
    wounded_hp_thresh: float = 0.35
    wounded_horizon: int = 36
    wounded_save_bonus: float = 1.25
    wounded_die_penalty: float = 1.10
    weapon_ready_fire_bonus: float = 0.70
    weapon_ready_cancel_penalty: float = 0.90
    weapon_ready_idle_move_penalty: float = 0.45
    weapon_cd_kite_bonus: float = 0.40
    healthy_long_retreat_penalty: float = 0.30
    near_range_margin: float = 5.0
    near_range_close_bonus: float = 0.30
    near_range_retreat_penalty: float = 0.45
    melee_commit_bonus: float = 0.45
    melee_dance_penalty: float = 0.70
    focus_hp_thresh: float = 0.40
    focus_horizon: int = 24
    focus_kill_bonus: float = 1.25
    focus_intent_bonus: float = 0.30
    focus_missed_low_hp_penalty: float = 0.65
    focus_out_of_range_penalty: float = 0.75
    aux_in_range_target_weight: float = 0.06
    crushed_val_adv_thresh: float = -0.45
    disadv_attack_gate: float = -0.40
    fortified_attack_gate: float = -0.15
    home_defense_dist_norm: float = 0.25
    crushed_retreat_save_bonus: float = 0.65
    crushed_dive_die_penalty: float = 0.85
    protoss_near_range_hp_thresh: float = 0.42
    spell_horizon: int = 64
    spell_impact_bonus: float = 0.65
    spell_base_cast_bonus: float = 0.25
    blink_low_hp_thresh: float = 0.55
    blink_healthy_hp_thresh: float = 0.75
    wasted_healthy_blink_penalty: float = 0.55
    caster_death_horizon: int = 48
    caster_unused_energy_death_penalty: float = 0.85
    worker_save_bonus: float = 0.50
    worker_loss_unit_penalty: float = 0.30
    econ_score_bonus: float = 0.40
    keep_unemitted_awr: bool = False
    apply_emission_ipw: bool = True
    ipw_max_factor: float = 2.5
    target_noop_weight_share: float = 0.35
    disadv_fort_weight_share: float = 0.08
    disadv_fort_max_boost: float = 3.5
    disadv_live_kl_weight: float = 0.22

    # Optimization & regularization
    epochs: int = 12
    batch_size: int = 1024
    offline_batch_size: int = 2048
    lr: float = 3e-4
    live_lr_mult: float = 4.0
    weight_decay: float = 1e-2
    dropout: float = 0.05
    live_init_std: float = 0.01
    awr_beta: float = 1.0
    awr_min_weight: float = 0.05
    awr_max_weight: float = 10.0
    adv_clip: float = 4.0
    bc_weight: float = 1.0
    kl_weight: float = 0.25
    kl_live_frac: float = 0.70
    kl_target_weight: float = 0.05
    kl_ability_weight: float = 0.05
    cast_kl_mult: float = 4.0
    dt_kl_mult: float = 1.5
    history_drop: float = 0.50
    freeze_unit_emb: bool = True
    recalibrate_val: bool = True
    max_val_jsd: float = 0.005
    max_val_ll_drift_pct: float = 1.5
    min_live_cast_ratio: float = 0.70
    min_live_bio_stim_ratio: float = 0.65
    min_live_archetype_cast_ratio: float = 0.70
    expand_abilities: bool = False
    expand_units: bool = False
    align_offline_static_defenses: bool = True
    seed: int = 2026


def _sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _clean_name(raw: Any) -> str:
    if isinstance(raw, bytes):
        return raw.decode("utf-8", errors="ignore")
    return str(raw or "")


def _parse_race_idx(raw: Any) -> int:
    if isinstance(raw, int) and 0 <= raw <= 2:
        return raw
    if isinstance(raw, str):
        key = raw.strip().upper()
        if key in RACE_STR_TO_IDX:
            return RACE_STR_TO_IDX[key]
        if key in ("0", "1", "2"):
            return int(key)
    raise ValueError(f"Unsupported race value in trajectory record: {raw!r}")


def _unit_id_from_name(name: str) -> int:
    return NAME_TO_UNIT_ID.get(name.strip().lower(), 0)


def load_split_guard(
    splits_path: Path = DEFAULT_SPLITS,
    reserved_path: Path = RESERVED_PATH,
) -> tuple[dict[str, str], set[str], dict[str, Any]]:
    """Load canonical splits.json and RESERVED origins with checksum metadata."""
    splits_raw = splits_path.read_bytes()
    reserved_raw = reserved_path.read_bytes()
    splits = json.loads(splits_raw)
    reserved_doc = json.loads(reserved_raw)
    reserved = {
        str(s["origin_match_id"])
        for s in reserved_doc.get("scenarios", [])
        if s.get("origin_match_id")
    }
    meta = {
        "splits_path": str(splits_path),
        "splits_sha256": hashlib.sha256(splits_raw).hexdigest(),
        "reserved_path": str(reserved_path),
        "reserved_sha256": hashlib.sha256(reserved_raw).hexdigest(),
        "reserved_origin_count": len(reserved),
        "test_origin_count": sum(1 for v in splits.values() if v == "test"),
    }
    return splits, reserved, meta


def _is_explicit_synthetic_origin(origin: str) -> bool:
    low = origin.lower()
    if len(low) == 64 and all(c in "0123456789abcdef" for c in low):
        return False
    return low.startswith(("synthetic", "synth-", "synth_"))


def validate_duel_origin(
    origin_match_id: str | None,
    splits: dict[str, str],
    reserved: set[str],
    context: str,
    *,
    allow_synthetic: bool = False,
) -> str:
    """Hard leakage guard: accept ONLY canonical train origins (or explicit synthetic if opted in)."""
    if not origin_match_id or not isinstance(origin_match_id, str):
        raise ValueError(f"Leakage guard: missing origin_match_id in {context}")
    origin = origin_match_id.strip()
    if origin in reserved:
        raise ValueError(
            f"Leakage guard: {context} uses RESERVED origin {origin[:16]}"
        )
    fold = splits.get(origin)
    if fold == "train":
        return origin
    if allow_synthetic and fold is None and _is_explicit_synthetic_origin(origin):
        return origin
    raise ValueError(
        f"Leakage guard: {context} origin {origin[:16]} has fold={fold!r} "
        "(only 'train' is allowed for Stage-2 training)"
    )


def extract_replay_outcomes(
    replay_path: Path,
    start_loop: int = 0,
) -> dict[str, Any]:
    """Extract per-unit birth/death/value outcomes keyed by exact 32-bit unit tag.

    SC2 live API tags equal `(1 << 32) | (m_unitTagIndex << 18) | m_unitTagRecycle`,
    so masking both sides with `0xFFFFFFFF` produces an exact 1:1 tag join.
    """
    units: dict[int, dict[str, Any]] = {}
    deaths: dict[int, dict[str, Any]] = {}
    minerals_collected: dict[int, float] = {}

    with _streams(replay_path) as (archive, _header, protocol):
        raw_tracker = archive.read_file("replay.tracker.events")
        for ev in protocol.decode_replay_tracker_events(raw_tracker):
            kind = ev["_event"].rsplit(".", 1)[-1]
            tick = int(ev.get("_gameloop", 0))
            if kind in ("SUnitBornEvent", "SUnitInitEvent"):
                ti = ev.get("m_unitTagIndex")
                tr = ev.get("m_unitTagRecycle")
                if ti is None or tr is None:
                    continue
                tag32 = ((int(ti) << 18) | int(tr)) & TAG32_MASK
                name = _clean_name(ev.get("m_unitTypeName"))
                uid = _unit_id_from_name(name)
                spec = unit_spec(uid)
                owner = int(ev.get("m_controlPlayerId") or 0)
                units[tag32] = {
                    "owner": owner,
                    "unit_id": uid,
                    "name": name,
                    "value": spec.value_k * 1000.0,
                    "is_worker": uid in WORKER_UNIT_IDS or spec.is_worker,
                    "born_loop": tick,
                    "x": float(ev.get("m_x", 0.0)),
                    "y": float(ev.get("m_y", 0.0)),
                }
            elif kind == "SUnitTypeChangeEvent":
                ti = ev.get("m_unitTagIndex")
                tr = ev.get("m_unitTagRecycle")
                if ti is None or tr is None:
                    continue
                tag32 = ((int(ti) << 18) | int(tr)) & TAG32_MASK
                if tag32 in units:
                    name = _clean_name(ev.get("m_unitTypeName"))
                    uid = _unit_id_from_name(name)
                    if uid != 0:
                        spec = unit_spec(uid)
                        units[tag32]["unit_id"] = uid
                        units[tag32]["name"] = name
                        units[tag32]["value"] = spec.value_k * 1000.0
                        units[tag32]["is_worker"] = (
                            uid in WORKER_UNIT_IDS or spec.is_worker
                        )
            elif kind == "SUnitDiedEvent":
                if tick < start_loop:
                    continue
                ti = ev.get("m_unitTagIndex")
                tr = ev.get("m_unitTagRecycle")
                if ti is None or tr is None:
                    continue
                tag32 = ((int(ti) << 18) | int(tr)) & TAG32_MASK
                meta = units.get(tag32, {})
                deaths[tag32] = {
                    "loop": tick,
                    "x": float(ev.get("m_x", meta.get("x", 0.0))),
                    "y": float(ev.get("m_y", meta.get("y", 0.0))),
                    "owner": int(meta.get("owner", 0)),
                    "unit_id": int(meta.get("unit_id", 0)),
                    "value": float(meta.get("value", 100.0)),
                    "is_worker": bool(meta.get("is_worker", False)),
                }
            elif kind == "SPlayerStatsEvent":
                pid = int(ev.get("m_playerId") or 0)
                stats = ev.get("m_stats") or {}
                m_val = stats.get("m_scoreValueMineralsCollected")
                if pid in (1, 2) and m_val is not None:
                    minerals_collected[pid] = float(m_val)

    return {
        "units": units,
        "deaths": deaths,
        "minerals_collected": minerals_collected,
    }


def _load_duel_outcomes(duel_dir: Path, start_loop: int) -> dict[str, Any]:
    """Load replay outcomes from .SC2Replay, or optional synthetic deaths.json in tests."""
    replays_dir = duel_dir / "replays"
    replays = sorted(replays_dir.glob("*.SC2Replay")) if replays_dir.is_dir() else []
    if replays:
        try:
            return extract_replay_outcomes(replays[0], start_loop=start_loop)
        except (OSError, ValueError, KeyError, IndexError, EOFError, ReplayCueError) as exc:
            raise ValueError(f"Failed reading replay {replays[0]}: {exc}") from exc
    synth_path = duel_dir / "deaths.json"
    if synth_path.is_file():
        raw = json.loads(synth_path.read_bytes())
        deaths: dict[int, dict[str, Any]] = {}
        for item in raw.get("deaths", []):
            tag32 = int(item["tag"]) & TAG32_MASK
            uid = int(item.get("unit_id", 0))
            spec = unit_spec(uid)
            deaths[tag32] = {
                "loop": int(item["loop"]),
                "x": float(item.get("x", 0.0)),
                "y": float(item.get("y", 0.0)),
                "owner": int(item.get("owner", 0)),
                "unit_id": uid,
                "value": float(item.get("value", spec.value_k * 1000.0)),
                "is_worker": bool(
                    item.get("is_worker", uid in WORKER_UNIT_IDS or spec.is_worker)
                ),
            }
        return {"units": {}, "deaths": deaths, "minerals_collected": {}}
    return {"units": {}, "deaths": {}, "minerals_collected": {}}


def _resolve_move_target(
    chosen_action: int,
    move_pred: list[float],
    explicit_target: list[float] | None,
) -> tuple[list[float], float]:
    """Convert logged move_pred (or explicit move_target) to (cos, sin, log_stride) target."""
    if chosen_action not in SPATIAL_ACTION_INDICES:
        return [0.0, 0.0, 0.0], 0.0
    if explicit_target is not None and len(explicit_target) == 3:
        ca, sa, ls = (
            float(explicit_target[0]),
            float(explicit_target[1]),
            float(explicit_target[2]),
        )
        nrm = math.hypot(ca, sa)
        if nrm > 1e-6:
            ca, sa = ca / nrm, sa / nrm
        else:
            ca, sa = 1.0, 0.0
        return [ca, sa, min(4.0, max(0.0, ls))], 1.0

    raw_c = float(move_pred[0])
    raw_s = float(move_pred[1])
    raw_ls = float(move_pred[2])
    nrm = math.hypot(raw_c, raw_s)
    if nrm > 1e-6:
        ca, sa = raw_c / nrm, raw_s / nrm
    else:
        ca, sa = 1.0, 0.0
    stride = min(20.0, max(1.0, math.expm1(max(0.0, min(4.0, raw_ls)))))

    # Align with Rust execute_action cone enforcement on Move families (4..8).
    family_vec = {
        4: (1.0, 0.0),
        5: (-1.0, 0.0),
        6: (-1.0, 0.0),
        7: (0.0, 1.0),
        8: (0.0, -1.0),
    }.get(chosen_action)
    if family_vec is not None:
        fc, fs = family_vec
        if ca * fc + sa * fs < 0.35:
            ca, sa = fc, fs
        if chosen_action == 5:
            stride = min(4.5, max(1.5, stride))
        elif chosen_action == 6:
            stride = min(14.0, max(5.0, stride))
        else:
            stride = min(8.0, max(1.5, stride))
    return [ca, sa, math.log1p(stride)], 1.0


def reconstruct_causal_enemy_coord_v3(records: list[dict[str, Any]]) -> None:
    """Reconstruct strictly causal enemy_feats[:, 16:18] on 50d/16d v3.2 live logs in-place.

    Native 18d rows pass through untouched; legacy 42d/16d rows stay 16d.
    Col 16: planned_incoming_dmg_frac over same-tick prior units + 8L emitted DirectTarget volleys.
    Col 17: already_aoe_marked over 44L emitted allied CastPoint AoEs within 3.0t in local frame.
    """
    if not records:
        return
    needs_recon = any(
        len(r["actor_feats"]) >= ACTOR_FEAT_DIM_V4 and r["enemy_feats"].shape[-1] == ENEMY_FEAT_DIM
        for r in records
    )
    if not needs_recon:
        return

    order = sorted(range(len(records)), key=lambda i: int(records[i]["tick"]))
    active_focus: dict[int, list[tuple[int, float]]] = {}
    active_aoe_tags: dict[int, int] = {}

    for idx in order:
        r = records[idx]
        tk = int(r["tick"])
        ef = r["enemy_feats"]
        em = r["enemy_mask"]
        ek = r["enemy_idx"]
        etags = r.get("enemy_tags")

        # Prune expired causal coordination windows.
        if active_focus:
            expired_keys: list[int] = []
            for tg, evs in active_focus.items():
                kept = [(exp, dmg) for exp, dmg in evs if exp >= tk]
                if kept:
                    active_focus[tg] = kept
                else:
                    expired_keys.append(tg)
            for tg in expired_keys:
                del active_focus[tg]
        if active_aoe_tags:
            for tg in [t for t, exp in active_aoe_tags.items() if exp < tk]:
                del active_aoe_tags[tg]

        if ef.shape[-1] == ENEMY_FEAT_DIM:
            coord = np.zeros((K_ENEMIES, 2), dtype=np.float32)
            if etags is not None:
                for k in range(K_ENEMIES):
                    if float(em[k]) <= 0.5:
                        continue
                    et = int(etags[k]) & TAG32_MASK
                    if et == 0:
                        continue
                    evs = active_focus.get(et)
                    if evs:
                        e_uid = UNIT_IDS[ek[k]] if 0 <= ek[k] < UNIT_VOCAB_SIZE else 0
                        ehp = max(float(approx_max_ehp(e_uid)), 1.0)
                        coord[k, 0] = min(2.0, sum(d for _, d in evs) / ehp)
                    if et in active_aoe_tags:
                        coord[k, 1] = 1.0
            r["enemy_feats"] = np.concatenate([ef, coord], axis=-1).astype(np.float32)

        # Record strictly AFTER filling current row's features (causal ordering).
        if not r.get("emitted", False):
            continue
        chosen = int(r["chosen_action"])
        if chosen == DIRECT_TARGET_ACTION_IDX:
            t_tag = r.get("target_tag")
            if t_tag is None and etags is not None:
                ts = int(r.get("target_slot", -1))
                if 0 <= ts < K_ENEMIES and float(em[ts]) > 0.5 and int(etags[ts]) > 0:
                    t_tag = int(etags[ts])
            if t_tag is not None and int(t_tag) > 0:
                tg32 = int(t_tag) & TAG32_MASK
                dmg = float(approx_shot_damage(int(r.get("unit_kind", 0))))
                active_focus.setdefault(tg32, []).append((tk + 8, dmg))
        elif (
            chosen == 12
            and int(r.get("ability_idx", -1)) in AOE_ABILITY_INDICES
            and etags is not None
        ):
            mt = r.get("move_target") or [1.0, 0.0, 1.0]
            ca = float(mt[0])
            sa = float(mt[1])
            stride = min(20.0, max(0.0, math.expm1(max(0.0, min(4.0, float(mt[2]))))))
            c_along = ca * stride
            c_across = sa * stride
            ef_cur = r["enemy_feats"]
            for k in range(K_ENEMIES):
                if float(em[k]) <= 0.5:
                    continue
                et = int(etags[k]) & TAG32_MASK
                if et == 0:
                    continue
                e_along = float(ef_cur[k, 0]) * ENGAGEMENT_RADIUS
                e_across = float(ef_cur[k, 1]) * ENGAGEMENT_RADIUS
                if math.hypot(e_along - c_along, e_across - c_across) <= 3.0:
                    prev_exp = active_aoe_tags.get(et, 0)
                    if tk + 44 > prev_exp:
                        active_aoe_tags[et] = tk + 44


def parse_traj_jsonl(
    path: Path, side: int, *, reconstruct_v3_coord: bool = True
) -> tuple[list[dict[str, Any]], dict[str, int]]:
    """Parse one `p1_pro_traj.jsonl` or `p2_pro_traj.jsonl` file into normalized combat rows."""
    records: list[dict[str, Any]] = []
    stats = {
        "lines": 0,
        "combat_rows": 0,
        "worker_skipped": 0,
        "malformed_skipped": 0,
        "compact_reload_remapped": 0,
        "legacy_pf_idx_upgraded": 0,
        "legacy_bunker_val_upgraded": 0,
    }
    bunker_idx = unit_idx(24)
    pf_idx = unit_idx(130)
    if not path.is_file():
        return records, stats

    with path.open("r", encoding="utf-8") as fh:
        for raw_line in fh:
            line = raw_line.strip()
            if not line:
                continue
            stats["lines"] += 1
            try:
                rec = json.loads(line)
            except json.JSONDecodeError:
                stats["malformed_skipped"] += 1
                continue
            if not isinstance(rec, dict):
                stats["malformed_skipped"] += 1
                continue

            # Skip companion worker logs if interleaved in the same JSONL stream.
            rec_kind = str(rec.get("record_type") or rec.get("kind") or "combat").lower()
            if (
                rec_kind in ("worker", "worker_v2")
                or (("worker_feats" in rec or "worker_v2_feats" in rec) and "actor_feats" not in rec)
            ):
                stats["worker_skipped"] += 1
                continue

            try:
                actor_feats = rec["actor_feats"]
                enemy_feats = rec["enemy_feats"]
                ally_feats = rec["ally_feats"]
                enemy_idx = rec.get("enemy_idx", rec.get("enemy_kind_idx"))
                enemy_mask = rec["enemy_mask"]
                ally_idx = rec.get("ally_idx", rec.get("ally_kind_idx"))
                ally_mask = rec["ally_mask"]
                prev_orders = rec["prev_orders"]
                move_pred = rec.get("move_pred", [1.0, 0.0, 1.0])
                chosen_action = int(rec["chosen_action"])
                race_idx = _parse_race_idx(rec["race"])
                unit_kind = int(rec.get("unit_kind", 0))
                actor_idx_val = rec.get("actor_idx", rec.get("actor_kind_idx"))
                actor_idx = (
                    int(actor_idx_val)
                    if actor_idx_val is not None
                    else unit_idx(unit_kind)
                )
            except (KeyError, TypeError, ValueError):
                stats["malformed_skipped"] += 1
                continue

            if (
                not isinstance(actor_feats, list)
                or len(actor_feats) not in (ACTOR_FEAT_DIM, ACTOR_FEAT_DIM_V4, ACTOR_FEAT_DIM_V5)
                or len(enemy_idx) != K_ENEMIES
                or len(enemy_mask) != K_ENEMIES
                or len(enemy_feats) != K_ENEMIES
                or any(
                    not isinstance(row, list)
                    or len(row) not in (ENEMY_FEAT_DIM, ENEMY_FEAT_DIM_V3, ENEMY_FEAT_DIM_V5)
                    for row in enemy_feats
                )
                or len({len(row) for row in enemy_feats}) != 1
                or len(ally_idx) != K_ALLIES
                or len(ally_mask) != K_ALLIES
                or len(ally_feats) != K_ALLIES
                or any(len(row) != ALLY_FEAT_DIM for row in ally_feats)
                or len(prev_orders) != PREV_HISTORY_LEN
                or len(move_pred) != 3
                or not (0 <= chosen_action < NUM_ACTIONS)
            ):
                stats["malformed_skipped"] += 1
                continue

            # Optional additive v4/v5/v3 tail fields logged alongside base arrays.
            af_v4_ext = rec.get("actor_feats_v4")
            if (
                len(actor_feats) == ACTOR_FEAT_DIM
                and isinstance(af_v4_ext, list)
                and len(af_v4_ext) == ACTOR_FEAT_DIM_V4 - ACTOR_FEAT_DIM
            ):
                actor_feats = list(actor_feats) + list(af_v4_ext)
            af_v5_ext = rec.get("actor_feats_v5")
            if (
                len(actor_feats) == ACTOR_FEAT_DIM_V4
                and isinstance(af_v5_ext, list)
                and len(af_v5_ext) == ACTOR_FEAT_DIM_V5 - ACTOR_FEAT_DIM_V4
            ):
                actor_feats = list(actor_feats) + list(af_v5_ext)
            ef_v3_ext = rec.get("enemy_feats_v3")
            if (
                len(enemy_feats[0]) == ENEMY_FEAT_DIM
                and isinstance(ef_v3_ext, list)
                and len(ef_v3_ext) == K_ENEMIES
                and all(
                    isinstance(r_ext, list) and len(r_ext) == ENEMY_FEAT_DIM_V3 - ENEMY_FEAT_DIM
                    for r_ext in ef_v3_ext
                )
            ):
                enemy_feats = [
                    list(base_r) + list(ext_r)
                    for base_r, ext_r in zip(enemy_feats, ef_v3_ext)
                ]
            ef_v5_ext = rec.get("enemy_feats_v5")
            if (
                len(enemy_feats[0]) == ENEMY_FEAT_DIM_V3
                and isinstance(ef_v5_ext, list)
                and len(ef_v5_ext) == K_ENEMIES
                and all(
                    isinstance(r_ext, list) and len(r_ext) == ENEMY_FEAT_DIM_V5 - ENEMY_FEAT_DIM_V3
                    for r_ext in ef_v5_ext
                )
            ):
                enemy_feats = [
                    list(base_r) + list(ext_r)
                    for base_r, ext_r in zip(enemy_feats, ef_v5_ext)
                ]

            # Reject non-finite values to keep GPU loss strictly finite.
            af_arr = np.asarray(actor_feats, dtype=np.float32)
            ef_arr = np.asarray(enemy_feats, dtype=np.float32)
            ff_arr = np.asarray(ally_feats, dtype=np.float32)
            mp_arr = np.asarray(move_pred, dtype=np.float32)
            if not (
                np.all(np.isfinite(af_arr))
                and np.all(np.isfinite(ef_arr))
                and np.all(np.isfinite(ff_arr))
                and np.all(np.isfinite(mp_arr))
            ):
                stats["malformed_skipped"] += 1
                continue

            target_slot = int(rec.get("target_slot", -1))
            if not (0 <= target_slot < K_ENEMIES and float(enemy_mask[target_slot]) > 0.5):
                target_slot = -1
            ability_idx = int(rec.get("ability_idx", -1))
            if not (0 <= ability_idx < NUM_ABILITIES):
                ability_idx = -1

            emitted_raw = rec.get("emitted")
            emitted = bool(emitted_raw) if emitted_raw is not None else (chosen_action > 0)

            enemy_tags_raw = rec.get("enemy_tags")
            enemy_tags: list[int] | None = None
            if isinstance(enemy_tags_raw, list) and len(enemy_tags_raw) == K_ENEMIES:
                enemy_tags = [int(t) for t in enemy_tags_raw]
            target_tag_raw = rec.get("target_unit_tag", rec.get("target_tag"))
            target_tag = (
                int(target_tag_raw)
                if target_tag_raw is not None and int(target_tag_raw) > 0
                else None
            )

            e_idx_list = [int(v) for v in enemy_idx]
            a_idx_list = [int(v) for v in ally_idx]
            # v2.7a embeds the legacy 86-unit v2.6-model, which logs PF (130) under Bunker idx 5
            # (with PF props splash=1, struct=1, val=0.70) and Bunker (24) with legacy val=0.10.
            # Upgrade both cleanly on ingest so v2.7-model trains unit_emb[86] & Bunker val=0.30.
            n_legacy_e_bunk = 0
            if len(af_arr) == ACTOR_FEAT_DIM and ef_arr.shape[-1] == ENEMY_FEAT_DIM:
                for k in range(K_ENEMIES):
                    if float(enemy_mask[k]) <= 0.5:
                        continue
                    if e_idx_list[k] == bunker_idx:
                        if (
                            float(ef_arr[k, 8]) > 0.5
                            and float(ef_arr[k, 9]) > 0.5
                            and float(ef_arr[k, 10]) >= 0.65
                        ):
                            e_idx_list[k] = pf_idx
                            stats["legacy_pf_idx_upgraded"] += 1
                        elif (
                            float(ef_arr[k, 8]) < 0.5
                            and 0.05 <= float(ef_arr[k, 10]) < 0.25
                        ):
                            ef_arr[k, 10] = 0.30
                            n_legacy_e_bunk += 1
            if n_legacy_e_bunk > 0:
                stats["legacy_bunker_val_upgraded"] += 1
                ak_v = unit_spec(unit_kind).value_k
                if unit_kind == 24:
                    ak_v = 0.10
                ally_vis = sum(
                    (0.10 if a_idx_list[k] == bunker_idx else unit_spec(UNIT_IDS[a_idx_list[k]]).value_k)
                    for k in range(K_ALLIES)
                    if float(ally_mask[k]) > 0.5 and 0 <= a_idx_list[k] < UNIT_VOCAB_SIZE
                )
                enemy_vis = sum(
                    (0.10 if e_idx_list[k] == bunker_idx else unit_spec(UNIT_IDS[e_idx_list[k]]).value_k)
                    for k in range(K_ENEMIES)
                    if float(enemy_mask[k]) > 0.5 and 0 <= e_idx_list[k] < UNIT_VOCAB_SIZE
                )
                tot_old = max(ak_v + ally_vis + enemy_vis, 0.20)
                old_adv = max(-0.999, min(0.999, float(af_arr[18])))
                diff_old = old_adv * (tot_old + 0.10)
                ally_old = max(0.0, 0.5 * (tot_old + diff_old))
                enemy_old = max(0.0, 0.5 * (tot_old - diff_old))
                enemy_new = enemy_old + 0.20 * n_legacy_e_bunk
                af_arr[18] = (ally_old - enemy_new) / (ally_old + enemy_new + 0.10)

            explicit_mv = rec.get("move_target")
            hp_live = float(af_arr[38]) if float(af_arr[37]) > 0.5 else 1.0
            weapon_ready_live = (
                float(af_arr[40]) >= 0.5 if float(af_arr[37]) > 0.5 else False
            )
            val_adv_live = float(af_arr[18])
            u_spec = unit_spec(unit_kind)
            my_range_live = max(u_spec.ground_range, u_spec.air_range)
            # v2.7: Rust caps healthy reloading ranged MoveBackRetreat (6) into a compact <=3.5t
            # kite step while logging chosen_action=6 and raw pre-cap move_pred. Relabel non-outnumbered
            # executed reload steps as MoveBackShort (5) with <=3.0t stride to restore pro cadence.
            if (
                chosen_action == 6
                and emitted
                and float(af_arr[37]) > 0.5
                and my_range_live >= 3.0
                and hp_live >= 0.45
                and not weapon_ready_live
                and val_adv_live >= -0.35
                and (
                    explicit_mv is None
                    or (
                        isinstance(explicit_mv, list)
                        and len(explicit_mv) == 3
                        and math.expm1(max(0.0, min(4.0, float(explicit_mv[2])))) <= 4.0
                    )
                )
            ):
                chosen_action = 5
                stats["compact_reload_remapped"] += 1

            mv_tgt, mv_msk = _resolve_move_target(
                chosen_action,
                mp_arr.tolist(),
                explicit_mv if isinstance(explicit_mv, list) else None,
            )
            if chosen_action == 5 and explicit_mv is None and mv_msk > 0.5:
                mv_tgt[2] = min(mv_tgt[2], math.log1p(3.0))
            # If ProHybrid triggered defensive Blink on a wounded Stalker, move_pred still
            # holds the raw pre-override network vector; do not supervise a forward Blink vector.
            if (
                chosen_action == 12
                and ability_idx in MOBILITY_POINT_ABILITIES
                and hp_live < 0.35
                and explicit_mv is None
                and float(mp_arr[0]) > 0.25
            ):
                mv_msk = 0.0

            records.append(
                {
                    "side": side,
                    "tick": int(rec.get("tick", 0)),
                    "front_id": str(rec.get("front_id", 0)),
                    "unit_tag": int(rec.get("unit_tag", 0)),
                    "tag32": int(rec.get("unit_tag", 0)) & TAG32_MASK,
                    "unit_kind": unit_kind,
                    "race_idx": race_idx,
                    "actor_idx": actor_idx,
                    "prev_orders": [int(p) for p in prev_orders],
                    "actor_feats": af_arr,
                    "enemy_idx": e_idx_list,
                    "enemy_mask": [float(v) for v in enemy_mask],
                    "enemy_feats": ef_arr,
                    "ally_idx": a_idx_list,
                    "ally_mask": [float(v) for v in ally_mask],
                    "ally_feats": ff_arr,
                    "chosen_action": chosen_action,
                    "move_pred": mp_arr.tolist(),
                    "move_target": mv_tgt,
                    "move_mask": mv_msk,
                    "target_slot": target_slot,
                    "ability_idx": ability_idx,
                    "emitted": emitted,
                    "x": float(rec.get("x", 0.0)),
                    "y": float(rec.get("y", 0.0)),
                    "nearest_enemy_dist": float(
                        rec.get("nearest_enemy_dist", float(af_arr[9]) * ENGAGEMENT_RADIUS)
                    ),
                    "enemy_tags": enemy_tags,
                    "target_tag": target_tag,
                }
            )
            stats["combat_rows"] += 1

    if reconstruct_v3_coord:
        reconstruct_causal_enemy_coord_v3(records)
    return records, stats


def stack_padded_feature_rows(
    rows: list[dict[str, Any]], key: str
) -> np.ndarray:
    """Stack 1D/2D float32 feature arrays across rows, zero-padding narrower legacy rows."""
    arrs = [np.asarray(r[key], dtype=np.float32) for r in rows]
    max_d = max(a.shape[-1] for a in arrs)
    if all(a.shape[-1] == max_d for a in arrs):
        return np.stack(arrs, axis=0)
    padded: list[np.ndarray] = []
    for a in arrs:
        if a.shape[-1] < max_d:
            pad_shape = (*a.shape[:-1], max_d - a.shape[-1])
            a = np.concatenate([a, np.zeros(pad_shape, dtype=np.float32)], axis=-1)
        padded.append(a)
    return np.stack(padded, axis=0)


def _is_duel_dir(path: Path) -> bool:
    return (
        (path / "arena.json").is_file()
        or (path / "case.json").is_file()
        or (path / "p1_pro_traj.jsonl").is_file()
        or (path / "p2_pro_traj.jsonl").is_file()
    )


def discover_duels(
    rollout_dirs: list[Path],
    splits: dict[str, str],
    reserved: set[str],
    *,
    allow_synthetic: bool = False,
) -> list[dict[str, Any]]:
    """Discover duel directories and enforce strict train-only / non-RESERVED origins."""
    duel_paths: list[tuple[str, Path]] = []
    root_names = [r.parent.name if _is_duel_dir(r) else r.name for r in rollout_dirs if r.is_dir()]
    dup_names = {nm for nm in root_names if root_names.count(nm) > 1}
    for root in rollout_dirs:
        if not root.is_dir():
            raise FileNotFoundError(f"Rollout directory not found: {root}")
        if _is_duel_dir(root):
            base_nm = root.parent.name
            arm_nm = f"{root.parent.parent.name}/{base_nm}" if base_nm in dup_names else base_nm
            duel_paths.append((arm_nm, root))
        else:
            base_nm = root.name
            arm_nm = (
                f"{root.parent.parent.name}/{base_nm}"
                if base_nm in dup_names
                else base_nm
            )
            children = sorted(p for p in root.iterdir() if p.is_dir() and _is_duel_dir(p))
            for child in children:
                duel_paths.append((arm_nm, child))

    if not duel_paths:
        raise ValueError(f"No duel directories discovered in {[str(p) for p in rollout_dirs]}")

    duels: list[dict[str, Any]] = []
    for arm_name, duel_dir in duel_paths:
        case_meta: dict[str, Any] = {}
        arena_meta: dict[str, Any] = {}
        case_path = duel_dir / "case.json"
        arena_path = duel_dir / "arena.json"

        if case_path.is_file():
            c_doc = json.loads(case_path.read_bytes())
            c_list = c_doc.get("scenarios") or []
            if c_list:
                case_meta = c_list[0]
        if arena_path.is_file():
            a_doc = json.loads(arena_path.read_bytes())
            a_list = a_doc.get("scenarios") or []
            if a_list:
                arena_meta = a_list[0]

        c_origin = case_meta.get("origin_match_id")
        a_origin = arena_meta.get("origin_match_id")
        if c_origin and a_origin and str(c_origin) != str(a_origin):
            raise ValueError(
                f"origin_match_id mismatch between case.json ({c_origin}) and "
                f"arena.json ({a_origin}) in {duel_dir}"
            )
        scenario_id = str(
            arena_meta.get("id") or case_meta.get("id") or duel_dir.name
        )
        src_tag = str(case_meta.get("source") or arena_meta.get("source") or "").strip()
        low_meta = f"{duel_dir} {scenario_id} {src_tag}".lower()
        if "hsc28" in low_meta or "blind" in low_meta:
            raise ValueError(
                f"Leakage guard: forbidden held-out/HSC28/blind marker in {duel_dir}"
            )
        opp_mode = str(arena_meta.get("opponent_mode") or "").strip().lower()
        p2_bot_name = str(arena_meta.get("p2_bot") or "").strip().lower()
        if opp_mode == "dummy" or p2_bot_name == "microdummy":
            raise ValueError(
                f"Live-rollout guard: refusing dummy/MicroDummy duel {duel_dir} "
                "(re-run micro_duels.py with --mode live --rival-arena)"
            )
        raw_origin = c_origin or a_origin
        if raw_origin is None and allow_synthetic and src_tag.lower().startswith("synthetic-"):
            origin = f"synthetic:{scenario_id}"
        else:
            origin = validate_duel_origin(
                raw_origin,
                splits,
                reserved,
                str(duel_dir),
                allow_synthetic=allow_synthetic,
            )
        secondary_origins: list[str] = []
        for fight in case_meta.get("fights") or ():
            src = fight.get("source") if isinstance(fight, dict) else None
            sub_origin = (
                src.get("origin_sha") or src.get("origin_match_id")
                if isinstance(src, dict)
                else None
            )
            if sub_origin:
                secondary_origins.append(
                    validate_duel_origin(
                        str(sub_origin),
                        splits,
                        reserved,
                        f"{duel_dir}:fight_source",
                        allow_synthetic=allow_synthetic,
                    )
                )
        duels.append(
            {
                "arm": arm_name,
                "dir": duel_dir,
                "scenario_id": scenario_id,
                "origin_match_id": origin,
                "secondary_origins": secondary_origins,
                "case": case_meta,
                "arena": arena_meta,
            }
        )
    return duels


def _compute_front_summaries(
    side: int,
    records: list[dict[str, Any]],
    other_records: list[dict[str, Any]],
    deaths: dict[int, dict[str, Any]],
    duel_meta: dict[str, Any],
    cfg: Stage2Config,
) -> dict[str, dict[str, Any]]:
    """Compute strictly local per-front army/worker trade scores without cross-front leakage."""
    if not records:
        return {}

    # Track per-front unit membership, initial centroid, and last tick per unit.
    front_init_pts: dict[str, list[tuple[float, float]]] = defaultdict(list)
    front_first_tick: dict[str, int] = {}
    unit_last_front: dict[int, tuple[int, str]] = {}

    for r in records:
        fid = r["front_id"]
        tk = r["tick"]
        if fid not in front_first_tick:
            front_first_tick[fid] = tk
        if tk <= front_first_tick[fid] + 16:
            front_init_pts[fid].append((r["x"], r["y"]))
        t32 = r["tag32"]
        prev = unit_last_front.get(t32)
        if prev is None or tk >= prev[0]:
            unit_last_front[t32] = (tk, fid)

    # Also build fallback centroid from all points if a front had sparse opening frames.
    front_all_pts: dict[str, list[tuple[float, float]]] = defaultdict(list)
    for r in records:
        front_all_pts[r["front_id"]].append((r["x"], r["y"]))

    centroids: dict[str, tuple[float, float]] = {}
    for fid, all_pts in front_all_pts.items():
        pts = front_init_pts[fid] or all_pts
        cx = sum(p[0] for p in pts) / len(pts)
        cy = sum(p[1] for p in pts) / len(pts)
        centroids[fid] = (cx, cy)

    # Opposing unit last known positions from the rival's trajectory log (exact coordinates).
    other_last_xy: dict[int, tuple[int, float, float]] = {}
    for r in other_records:
        t32 = r["tag32"]
        prev = other_last_xy.get(t32)
        if prev is None or r["tick"] >= prev[0]:
            other_last_xy[t32] = (r["tick"], r["x"], r["y"])

    def _nearest_front(x: float, y: float) -> str | None:
        if len(centroids) == 1:
            return next(iter(centroids))
        best_fid = None
        best_d = cfg.front_death_radius
        for fid, (cx, cy) in centroids.items():
            d = math.hypot(x - cx, y - cy)
            if d <= best_d:
                best_d = d
                best_fid = fid
        return best_fid

    stats: dict[str, dict[str, Any]] = {
        fid: {
            "centroid": centroids[fid],
            "ally_lost_val": 0.0,
            "enemy_killed_val": 0.0,
            "workers_lost": 0,
            "enemy_workers_killed": 0,
        }
        for fid in centroids
    }

    for tag32, d in deaths.items():
        owner = d["owner"]
        if owner not in (1, 2):
            continue
        val = float(d["value"])
        if owner == side:
            # Exact unit->front ownership first; spatial fallback for unlogged workers/structures.
            owned = unit_last_front.get(tag32)
            fid = owned[1] if owned is not None else _nearest_front(d["x"], d["y"])
            if fid is not None:
                stats[fid]["ally_lost_val"] += val
                if d["is_worker"]:
                    stats[fid]["workers_lost"] += 1
        else:
            ox_oy = other_last_xy.get(tag32)
            dx, dy = (ox_oy[1], ox_oy[2]) if ox_oy is not None else (d["x"], d["y"])
            fid = _nearest_front(dx, dy)
            if fid is not None:
                stats[fid]["enemy_killed_val"] += val
                if d["is_worker"]:
                    stats[fid]["enemy_workers_killed"] += 1

    arena = duel_meta.get("arena") or {}
    case = duel_meta.get("case") or {}
    scoring_mode = str(
        arena.get("scoring_mode") or case.get("scoring_mode") or "combat"
    ).lower()
    category = str(arena.get("category") or case.get("category") or "").lower()
    is_econ_drill = (
        scoring_mode in ECON_SCORING_MODES
        or category in ECON_CATEGORIES
        or arena.get("pass_net_econ_min") is not None
    )

    # Fallback to arena.json aggregate trade ONLY when single front AND no replay deaths loaded.
    if len(stats) == 1 and not deaths and arena:
        only_fid = next(iter(stats))
        p1_lost = float(arena.get("p1_lost_val") or 0.0)
        p2_lost = float(arena.get("p2_lost_val") or 0.0)
        if side == 1:
            stats[only_fid]["ally_lost_val"] = p1_lost
            stats[only_fid]["enemy_killed_val"] = p2_lost
            stats[only_fid]["workers_lost"] = int(arena.get("workers_lost") or 0)
            stats[only_fid]["enemy_workers_killed"] = int(
                arena.get("enemy_workers_killed") or 0
            )
        else:
            stats[only_fid]["ally_lost_val"] = p2_lost
            stats[only_fid]["enemy_killed_val"] = p1_lost
            stats[only_fid]["workers_lost"] = int(
                arena.get("enemy_workers_killed") or 0
            )
            stats[only_fid]["enemy_workers_killed"] = int(
                arena.get("workers_lost") or 0
            )

    for st in stats.values():
        ek = st["enemy_killed_val"]
        al = st["ally_lost_val"]
        trade_score = (ek - al) / (ek + al + 150.0)
        econ_credit = 0.0
        if is_econ_drill:
            is_defender = (
                (scoring_mode == "mineral-defense" or category == "runby-defense")
                and side == 1
            ) or (scoring_mode == "worker-runby" and side == 2)
            if is_defender:
                w_lost = st["workers_lost"]
                if len(stats) == 1 and arena.get("workers_lost") is not None and side == 1:
                    w_lost = max(w_lost, int(arena["workers_lost"]))
                econ_credit += (
                    cfg.worker_save_bonus
                    if w_lost == 0
                    else -min(1.0, cfg.worker_loss_unit_penalty * w_lost)
                )
                net_econ = arena.get("net_econ_score")
                pass_min = arena.get("pass_net_econ_min")
                if side == 1 and net_econ is not None and pass_min is not None:
                    margin = (float(net_econ) - float(pass_min)) / max(
                        abs(float(pass_min)), 300.0
                    )
                    econ_credit += cfg.econ_score_bonus * max(-1.0, min(1.0, margin))
            else:
                w_killed = st["enemy_workers_killed"]
                if (
                    len(stats) == 1
                    and arena.get("enemy_workers_killed") is not None
                    and side == 1
                ):
                    w_killed = max(w_killed, int(arena["enemy_workers_killed"]))
                if w_killed > 0:
                    econ_credit += min(0.80, cfg.worker_loss_unit_penalty * w_killed)
                elif al > 0.0 and ek == 0.0:
                    econ_credit -= 0.25

        st["trade_score"] = trade_score
        st["econ_credit"] = econ_credit
        st["total_score"] = trade_score + econ_credit

    return stats


def _match_spatial_fronts(
    entries: list[tuple[int, str, tuple[float, float], float]],
    radius: float,
) -> dict[tuple[int, str], int]:
    """Cluster (duel_idx, front_id) across arms by spatial centroid so fronts pair cleanly."""
    clusters: list[tuple[float, float, int]] = []  # (cx, cy, count)
    assigned: dict[tuple[int, str], int] = {}
    for duel_idx, fid, (x, y), _score in entries:
        best_c = None
        best_d = radius
        for ci, (cx, cy, _cnt) in enumerate(clusters):
            d = math.hypot(x - cx, y - cy)
            if d <= best_d:
                best_d = d
                best_c = ci
        if best_c is None:
            best_c = len(clusters)
            clusters.append((x, y, 1))
        else:
            cx, cy, cnt = clusters[best_c]
            nc = cnt + 1
            clusters[best_c] = ((cx * cnt + x) / nc, (cy * cnt + y) / nc, nc)
        assigned[(duel_idx, fid)] = best_c
    return assigned


def _dense_micro_shaping(
    rec: dict[str, Any],
    deaths: dict[int, dict[str, Any]],
    opp_deaths_by_idx: dict[int, list[tuple[int, float, float]]],
    cfg: Stage2Config,
) -> tuple[float, float, float, float]:
    """Compute (wounded, weapon, focus, spell) micro credits strictly from live state + deaths."""
    af = rec["actor_feats"]
    ef = rec["enemy_feats"]
    e_mask = rec["enemy_mask"]
    e_idx = rec["enemy_idx"]
    act = rec["chosen_action"]
    tick = rec["tick"]
    tag32 = rec["tag32"]
    live_known = float(af[37]) > 0.5
    hp_frac = float(af[38]) if live_known else 1.0
    weapon_ready = float(af[40]) >= 0.5 if live_known else False
    val_adv = float(af[18])

    spec = unit_spec(rec["unit_kind"])
    my_range = max(spec.ground_range, spec.air_range)
    threat_fort_idxs = (
        FORTIFIED_AIR_DEFENSE_IDXS if spec.is_air else FORTIFIED_GROUND_DEFENSE_IDXS
    )
    enemy_has_fortified = any(
        e_mask[k] > 0.5 and e_idx[k] in threat_fort_idxs for k in range(K_ENEMIES)
    )
    defending_home = (float(af[25]) <= cfg.home_defense_dist_norm) and (not enemy_has_fortified)
    severely_outnumbered = (val_adv < cfg.crushed_val_adv_thresh) and (not defending_home)
    offensive_disadv_blocked = (not defending_home) and (
        val_adv < cfg.disadv_attack_gate
        or (enemy_has_fortified and val_adv < cfg.fortified_attack_gate)
    )

    # (a) Wounded-unit survival credit + crushed/outnumbered disengage credit
    wounded_credit = 0.0
    d_info = deaths.get(tag32)
    d_loop = int(d_info["loop"]) if d_info is not None else None
    died_soon = d_loop is not None and tick <= d_loop <= tick + cfg.wounded_horizon
    survived_soon = (d_loop is None) or (d_loop > tick + cfg.wounded_horizon)
    is_escape = (
        act in (5, 6)
        or (act == 12 and rec["ability_idx"] in MOBILITY_POINT_ABILITIES)
        or (act == 11 and rec["ability_idx"] in ESCAPE_SELF_ABILITIES)
    )
    if hp_frac < cfg.wounded_hp_thresh:
        is_stay = act in (0, 1, 2, 3, 4, 9, 10)
        if is_escape:
            wounded_credit = cfg.wounded_save_bonus if survived_soon else -0.15
        elif is_stay:
            wounded_credit = -cfg.wounded_die_penalty if died_soon else 0.0
    elif severely_outnumbered or (
        enemy_has_fortified and val_adv < cfg.disadv_attack_gate
    ):
        # Crushed disadvantage or outnumbered vs fortified line: reward preserving army
        # via retreat/escape and penalize suicidal forward dives.
        if is_escape:
            wounded_credit = cfg.crushed_retreat_save_bonus if survived_soon else 0.0
        elif act in (1, 2, 3, 4):
            wounded_credit = -cfg.crushed_dive_die_penalty if died_soon else -0.25

    # (b) Weapon-ready efficiency and healthy melee commitment (gated when outnumbered/fortified)
    weapon_credit = 0.0
    if (
        hp_frac >= cfg.wounded_hp_thresh
        and my_range > 0.0
        and not offensive_disadv_blocked
    ):
        is_melee_ground = (
            not spec.is_air
            and not spec.is_worker
            and 0.0 < spec.ground_range <= 1.5
        )
        is_protoss = (float(af[3]) > 0.5) or (float(af[4]) > 0.5) or (float(af[5]) > 0.5)
        near_range_hp_min = (
            cfg.protoss_near_range_hp_thresh
            if (is_protoss and not enemy_has_fortified)
            else 0.55
        )
        any_in_reach = any(
            e_mask[k] > 0.5 and float(ef[k, 4]) > 0.5 for k in range(K_ENEMIES)
        )
        in_range = (rec["nearest_enemy_dist"] <= my_range + 0.5) or any_in_reach
        if is_melee_ground and hp_frac >= 0.50 and rec["nearest_enemy_dist"] <= 8.0:
            if act in (1, 2, 3, 4):
                weapon_credit = cfg.melee_commit_bonus
            elif act in (5, 7, 8):
                weapon_credit = -cfg.melee_dance_penalty
        elif in_range:
            if weapon_ready:
                if act in (1, 2, 3, 11, 12, 13):
                    weapon_credit = cfg.weapon_ready_fire_bonus
                elif act in (4, 5, 6, 7, 8):
                    weapon_credit = -cfg.weapon_ready_cancel_penalty
                elif act == 0 and rec["prev_orders"][0] in (5, 6, 7, 8, 9, 11):
                    weapon_credit = -cfg.weapon_ready_idle_move_penalty
            elif my_range >= 3.0:
                if act in (5, 7, 8):
                    weapon_credit = cfg.weapon_cd_kite_bonus
                elif act == 6:
                    if hp_frac >= 0.55:
                        weapon_credit = -cfg.healthy_long_retreat_penalty
                    else:
                        weapon_credit = 0.5 * cfg.weapon_cd_kite_bonus
        elif (
            my_range >= 3.0
            and hp_frac >= near_range_hp_min
            and weapon_ready
            and rec["nearest_enemy_dist"] <= my_range + cfg.near_range_margin
        ):
            if act in (1, 2, 4):
                weapon_credit = cfg.near_range_close_bonus
            elif act in (5, 6):
                weapon_credit = -cfg.near_range_retreat_penalty

    # (c) Target-focus credit on low-HP IN-RANGE enemy deaths + out-of-range DirectTarget guard
    focus_credit = 0.0
    tslot = rec["target_slot"]
    if (
        act in (3, 13)
        and 0 <= tslot < K_ENEMIES
        and e_mask[tslot] > 0.5
        and float(ef[tslot, 13]) > 0.5
    ):
        tgt_hp = float(ef[tslot, 14])
        tgt_in_range = float(ef[tslot, 4]) > 0.5
        any_enemy_in_reach = any(
            e_mask[k] > 0.5 and float(ef[k, 4]) > 0.5 for k in range(K_ENEMIES)
        )
        died_within = False
        tgt_tag = rec["target_tag"]
        if tgt_tag is None and rec["enemy_tags"] is not None:
            et = int(rec["enemy_tags"][tslot])
            tgt_tag = et if et > 0 else None
        if tgt_tag is not None:
            td = deaths.get(int(tgt_tag) & TAG32_MASK)
            if td is not None and tick <= int(td["loop"]) <= tick + cfg.focus_horizon:
                died_within = True
        else:
            # Geometric fallback: opposing death of same unit_idx near logged target distance.
            tgt_dist = float(ef[tslot, 2]) * ENGAGEMENT_RADIUS
            ux_pos, uy_pos = rec["x"], rec["y"]
            for d_loop, dx, dy in opp_deaths_by_idx.get(e_idx[tslot], ()):
                if (
                    tick <= d_loop <= tick + cfg.focus_horizon
                    and abs(math.hypot(dx - ux_pos, dy - uy_pos) - tgt_dist) <= 3.5
                ):
                    died_within = True
                    break

        if act == 3 and (not tgt_in_range) and any_enemy_in_reach:
            focus_credit = -cfg.focus_out_of_range_penalty
        elif tgt_hp < cfg.focus_hp_thresh and (tgt_in_range or not any_enemy_in_reach):
            focus_credit = (
                cfg.focus_kill_bonus if died_within else cfg.focus_intent_bonus
            )
        elif act == 3 and tgt_hp > 0.85:
            has_low_hp_alt = any(
                k != tslot
                and e_mask[k] > 0.5
                and float(ef[k, 4]) > 0.5
                and float(ef[k, 13]) > 0.5
                and float(ef[k, 14]) < 0.35
                for k in range(K_ENEMIES)
            )
            if has_low_hp_alt:
                focus_credit = -cfg.focus_missed_low_hp_penalty

    # (d) Spell-impact credit (HP-gated for Blink) and unused-energy caster death penalty
    spell_credit = 0.0
    d_self = deaths.get(tag32)
    d_self_loop = int(d_self["loop"]) if d_self is not None else None
    if act in (11, 12, 13) and rec["emitted"]:
        ux_pos, uy_pos = rec["x"], rec["y"]
        enemy_killed_soon = False
        for d_list in opp_deaths_by_idx.values():
            for d_loop, dx, dy in d_list:
                if (
                    tick <= d_loop <= tick + cfg.spell_horizon
                    and math.hypot(dx - ux_pos, dy - uy_pos) <= 14.0
                ):
                    enemy_killed_soon = True
                    break
            if enemy_killed_soon:
                break
        caster_survived = (
            d_self_loop is None or d_self_loop > tick + cfg.spell_horizon
        )
        is_blink = act == 12 and rec["ability_idx"] in BLINK_ABILITIES
        if is_blink:
            if enemy_killed_soon or (hp_frac < cfg.blink_low_hp_thresh and caster_survived):
                spell_credit = cfg.spell_impact_bonus
            elif hp_frac >= cfg.blink_healthy_hp_thresh:
                spell_credit = -cfg.wasted_healthy_blink_penalty
            else:
                spell_credit = 0.0
        elif enemy_killed_soon or caster_survived:
            spell_credit = cfg.spell_impact_bonus
        else:
            spell_credit = cfg.spell_base_cast_bonus
    elif (
        rec["unit_kind"] in ENERGY_CASTER_UNIT_IDS
        and float(rec.get("energy", 0.0)) >= 75.0
        and act in (0, 4, 5, 6, 7, 8)
        and d_self_loop is not None
        and tick <= d_self_loop <= tick + cfg.caster_death_horizon
    ):
        spell_credit = -cfg.caster_unused_energy_death_penalty

    return wounded_credit, weapon_credit, focus_credit, spell_credit


def build_live_dataset(
    rollout_dirs: list[Path],
    splits_path: Path = DEFAULT_SPLITS,
    reserved_path: Path = RESERVED_PATH,
    config: Stage2Config | None = None,
) -> tuple[dict[str, torch.Tensor], dict[str, Any]]:
    """Load verified train-only live trajectories and compute per-front + dense AWR weights."""
    cfg = config or Stage2Config()
    splits, reserved, split_meta = load_split_guard(splits_path, reserved_path)
    duels = discover_duels(rollout_dirs, splits, reserved)

    duel_payloads: list[dict[str, Any]] = []
    parse_totals = defaultdict(int)
    unique_origins: set[str] = set()
    unique_scenarios: set[str] = set()
    unique_arms: set[str] = set()

    # Pass 1: parse trajectories, replay deaths, and local per-front scores.
    front_groups: dict[tuple[str, int], list[tuple[int, str, tuple[float, float], float]]] = (
        defaultdict(list)
    )
    for d_idx, duel in enumerate(duels):
        unique_origins.add(duel["origin_match_id"])
        unique_origins.update(duel.get("secondary_origins") or ())
        unique_scenarios.add(duel["scenario_id"])
        unique_arms.add(duel["arm"])

        start_loop = int((duel["arena"] or {}).get("start_loop") or 0)
        outcomes = _load_duel_outcomes(duel["dir"], start_loop=start_loop)
        p1_rows, st1 = parse_traj_jsonl(duel["dir"] / "p1_pro_traj.jsonl", side=1)
        p2_rows, st2 = parse_traj_jsonl(duel["dir"] / "p2_pro_traj.jsonl", side=2)
        for st in (st1, st2):
            for k, v in st.items():
                parse_totals[k] += v

        f1 = _compute_front_summaries(1, p1_rows, p2_rows, outcomes["deaths"], duel, cfg)
        f2 = _compute_front_summaries(2, p2_rows, p1_rows, outcomes["deaths"], duel, cfg)
        for fid, st in f1.items():
            front_groups[(duel["scenario_id"], 1)].append(
                (d_idx, fid, st["centroid"], st["total_score"])
            )
        for fid, st in f2.items():
            front_groups[(duel["scenario_id"], 2)].append(
                (d_idx, fid, st["centroid"], st["total_score"])
            )

        duel_payloads.append(
            {
                "duel": duel,
                "outcomes": outcomes,
                "rows": {1: p1_rows, 2: p2_rows},
                "fronts": {1: f1, 2: f2},
            }
        )

    # Pass 2: cross-arm paired baseline per (scenario_id, side, spatial_front_cluster).
    front_adv_map: dict[tuple[int, int, str], float] = {}
    paired_front_groups = 0
    for (_scen_id, side), entries in front_groups.items():
        cluster_of = _match_spatial_fronts(entries, radius=cfg.front_match_radius)
        by_cluster: dict[int, list[tuple[int, str, float]]] = defaultdict(list)
        for d_idx, fid, _xy, score in entries:
            by_cluster[cluster_of[(d_idx, fid)]].append((d_idx, fid, score))
        for members in by_cluster.values():
            scores = [m[2] for m in members]
            if len(scores) >= 2:
                paired_front_groups += 1
                mu = float(np.mean(scores))
                sd = max(float(np.std(scores)), 0.15)
                for d_idx, fid, sc in members:
                    paired = max(-2.5, min(2.5, (sc - mu) / sd))
                    front_adv_map[(d_idx, side, fid)] = (
                        cfg.trade_paired_weight * paired + cfg.trade_abs_weight * sc
                    )
            else:
                d_idx, fid, sc = members[0]
                front_adv_map[(d_idx, side, fid)] = sc

    # Pass 3: assemble per-row tensors and dense micro shaping credits.
    all_rows: list[dict[str, Any]] = []
    adv_front_list: list[float] = []
    adv_wounded_list: list[float] = []
    adv_weapon_list: list[float] = []
    adv_focus_list: list[float] = []
    adv_spell_list: list[float] = []
    adv_total_list: list[float] = []
    awr_eligible_list: list[float] = []
    unit_tag_total = 0
    unit_tag_matched = 0
    target_tag_total = 0
    target_tag_matched = 0

    for d_idx, payload in enumerate(duel_payloads):
        deaths = payload["outcomes"]["deaths"]
        replay_units = payload["outcomes"]["units"]
        seen_unit_tags: set[int] = set()
        seen_target_tags: set[int] = set()
        for side in (1, 2):
            rows = payload["rows"][side]
            if not rows:
                continue
            opp_side = 3 - side
            opp_deaths_by_idx: dict[int, list[tuple[int, float, float]]] = defaultdict(list)
            for d in deaths.values():
                if d["owner"] == opp_side:
                    opp_deaths_by_idx[unit_idx(d["unit_id"])].append(
                        (int(d["loop"]), float(d["x"]), float(d["y"]))
                    )

            for r in rows:
                seen_unit_tags.add(r["tag32"])
                if r["target_tag"] is not None:
                    seen_target_tags.add(r["target_tag"] & TAG32_MASK)
                f_adv = cfg.front_trade_scale * front_adv_map.get(
                    (d_idx, side, r["front_id"]), 0.0
                )
                w_cr, weap_cr, foc_cr, sp_cr = _dense_micro_shaping(
                    r, deaths, opp_deaths_by_idx, cfg
                )
                tot_adv = f_adv + w_cr + weap_cr + foc_cr + sp_cr
                eligible = (
                    1.0
                    if (cfg.keep_unemitted_awr or r["chosen_action"] == 0 or r["emitted"])
                    else 0.0
                )
                all_rows.append(r)
                adv_front_list.append(f_adv)
                adv_wounded_list.append(w_cr)
                adv_weapon_list.append(weap_cr)
                adv_focus_list.append(foc_cr)
                adv_spell_list.append(sp_cr)
                adv_total_list.append(tot_adv)
                awr_eligible_list.append(eligible)
        if replay_units:
            unit_tag_total += len(seen_unit_tags)
            unit_tag_matched += sum(1 for t in seen_unit_tags if t in replay_units)
            target_tag_total += len(seen_target_tags)
            target_tag_matched += sum(1 for t in seen_target_tags if t in replay_units)

    n = len(all_rows)
    if n == 0:
        raise ValueError("No valid live combat trajectory rows found in rollout_dirs")

    adv_arr = np.asarray(adv_total_list, dtype=np.float32)
    elig_arr = np.asarray(awr_eligible_list, dtype=np.float32)
    act_arr = np.asarray([r["chosen_action"] for r in all_rows], dtype=np.int64)
    elig_mask = elig_arr > 0.5
    if not elig_mask.any():
        elig_arr[:] = 1.0
        elig_mask = elig_arr > 0.5

    adv_mu = float(adv_arr[elig_mask].mean())
    adv_sd = max(float(adv_arr[elig_mask].std()), 1e-4)
    adv_std = np.clip((adv_arr - adv_mu) / adv_sd, -cfg.adv_clip, cfg.adv_clip)
    raw_w = np.clip(
        np.exp(adv_std / max(cfg.awr_beta, 1e-3)),
        cfg.awr_min_weight,
        cfg.awr_max_weight,
    ).astype(np.float32)

    # Exact per-action Inverse Propensity Weighting (IPW) compensates for Rust dedup/cooldown
    # suppressing active actions (emitted=False), preventing spurious NoOp inflation.
    ipw_per_action: dict[int, float] = {}
    if cfg.apply_emission_ipw and not cfg.keep_unemitted_awr:
        ipw_vec = np.ones(n, dtype=np.float32)
        for c in range(1, NUM_ACTIONS):
            n_all_c = int((act_arr == c).sum())
            n_elig_c = int(((act_arr == c) & elig_mask).sum())
            if n_all_c > 0 and n_elig_c > 0:
                fac = min(cfg.ipw_max_factor, max(1.0, float(n_all_c) / float(n_elig_c)))
                ipw_vec[act_arr == c] = fac
                ipw_per_action[c] = round(fac, 4)
        raw_w = raw_w * ipw_vec

    # Rebalance disadvantaged / fortified active AWR mass (excluding home-base defense) so
    # negative front trade scores on away/fortified attacks do not starve retreat gradients.
    if 0.0 < cfg.disadv_fort_weight_share < 0.8:
        fort_all_idxs = list(FORTIFIED_GROUND_DEFENSE_IDXS | FORTIFIED_AIR_DEFENSE_IDXS)
        af_np = stack_padded_feature_rows(all_rows, "actor_feats")
        ek_np = np.asarray([r["enemy_idx"] for r in all_rows], dtype=np.int64)
        em_np = np.asarray([r["enemy_mask"] for r in all_rows], dtype=np.float32) > 0.5
        has_fort = (np.isin(ek_np, fort_all_idxs) & em_np).any(axis=1)
        away_or_fort = (af_np[:, 25] > cfg.home_defense_dist_norm) | has_fort
        df_m = (
            away_or_fort
            & (
                (af_np[:, 18] < cfg.crushed_val_adv_thresh)
                | (has_fort & (af_np[:, 18] < cfg.fortified_attack_gate))
            )
            & (act_arr > 0)
            & elig_mask
        )
        other_act_m = (~df_m) & (act_arr > 0) & elig_mask
        if df_m.any() and other_act_m.any():
            df_sum = float(raw_w[df_m].sum())
            oth_sum = float(raw_w[other_act_m].sum())
            if df_sum > 1e-6 and oth_sum > 1e-6:
                cur_share = df_sum / (df_sum + oth_sum)
                if cur_share < cfg.disadv_fort_weight_share:
                    target_ratio = cfg.disadv_fort_weight_share / (1.0 - cfg.disadv_fort_weight_share)
                    boost = min(cfg.disadv_fort_max_boost, (target_ratio * oth_sum) / df_sum)
                    raw_w[df_m] *= boost

    # Rebalance NoOp vs Active total AWR mass to target_noop_weight_share (default 0.35)
    # so T=0.0 argmax rollouts (~80% NoOp) do not induce a spurious +NoOp bias on live_known.
    if 0.0 < cfg.target_noop_weight_share < 1.0:
        noop_m = (act_arr == 0) & elig_mask
        act_m = (act_arr > 0) & elig_mask
        if noop_m.any() and act_m.any():
            n_sum = float(raw_w[noop_m].sum())
            a_sum = float(raw_w[act_m].sum())
            tot_s = n_sum + a_sum
            if n_sum > 1e-6 and a_sum > 1e-6:
                raw_w[noop_m] *= (cfg.target_noop_weight_share * tot_s) / n_sum
                raw_w[act_m] *= ((1.0 - cfg.target_noop_weight_share) * tot_s) / a_sum

    mean_elig_w = float(raw_w[elig_mask].mean())
    awr_w = np.where(elig_mask, raw_w / max(mean_elig_w, 1e-6), 0.0).astype(np.float32)

    tensors = {
        "race_idx": torch.tensor([r["race_idx"] for r in all_rows], dtype=torch.int64),
        "actor_kind_idx": torch.tensor(
            [r["actor_idx"] for r in all_rows], dtype=torch.int64
        ),
        "prev_orders": torch.tensor(
            [r["prev_orders"] for r in all_rows], dtype=torch.int64
        ),
        "actor_feats": torch.from_numpy(
            stack_padded_feature_rows(all_rows, "actor_feats")
        ),
        "enemy_kind_idx": torch.tensor(
            [r["enemy_idx"] for r in all_rows], dtype=torch.int64
        ),
        "enemy_mask": torch.tensor(
            [r["enemy_mask"] for r in all_rows], dtype=torch.float32
        ),
        "enemy_feats": torch.from_numpy(
            stack_padded_feature_rows(all_rows, "enemy_feats")
        ),
        "ally_kind_idx": torch.tensor(
            [r["ally_idx"] for r in all_rows], dtype=torch.int64
        ),
        "ally_mask": torch.tensor(
            [r["ally_mask"] for r in all_rows], dtype=torch.float32
        ),
        "ally_feats": torch.from_numpy(
            np.stack([r["ally_feats"] for r in all_rows], axis=0).astype(np.float32)
        ),
        "action_label": torch.tensor(
            [r["chosen_action"] for r in all_rows], dtype=torch.int64
        ),
        "move_target": torch.tensor(
            [r["move_target"] for r in all_rows], dtype=torch.float32
        ),
        "move_mask": torch.tensor(
            [r["move_mask"] for r in all_rows], dtype=torch.float32
        ),
        "target_slot": torch.tensor(
            [r["target_slot"] for r in all_rows], dtype=torch.int64
        ),
        "ability_label": torch.tensor(
            [r["ability_idx"] for r in all_rows], dtype=torch.int64
        ),
        "advantage": torch.from_numpy(adv_arr),
        "awr_weight": torch.from_numpy(awr_w),
        "awr_eligible": torch.from_numpy(elig_arr),
    }

    def _credit_stats(vals: list[float]) -> dict[str, float]:
        a = np.asarray(vals, dtype=np.float64)
        return {
            "mean": round(float(a.mean()), 4),
            "std": round(float(a.std()), 4),
            "pos_frac": round(float((a > 1e-6).mean()), 4),
            "neg_frac": round(float((a < -1e-6).mean()), 4),
        }

    summary = {
        "leakage_audit": {
            **split_meta,
            "duels_loaded": len(duels),
            "unique_train_origins": len(unique_origins),
            "unique_scenarios": len(unique_scenarios),
            "arms": sorted(unique_arms),
            "validation_origins_used": 0,
            "test_origins_used": 0,
            "reserved_origins_used": 0,
        },
        "parse_stats": dict(parse_totals),
        "tag_join_stats": {
            "duel_unit_tags_logged": unit_tag_total,
            "duel_unit_tags_matched": unit_tag_matched,
            "unit_tag_join_rate": (
                round(unit_tag_matched / unit_tag_total, 5)
                if unit_tag_total > 0
                else None
            ),
            "duel_target_tags_logged": target_tag_total,
            "duel_target_tags_matched": target_tag_matched,
            "target_tag_join_rate": (
                round(target_tag_matched / target_tag_total, 5)
                if target_tag_total > 0
                else None
            ),
        },
        "emission_ipw_factors": ipw_per_action,
        "noop_share_all": round(float((act_arr == 0).mean()), 4),
        "noop_weight_share_after_ipw": round(
            float(awr_w[act_arr == 0].sum() / max(float(awr_w.sum()), 1e-6)), 4
        ),
        "rows_total": n,
        "rows_awr_eligible": int(elig_mask.sum()),
        "rows_with_move": int((tensors["move_mask"] > 0.5).sum()),
        "rows_with_target": int((tensors["target_slot"] >= 0).sum()),
        "rows_with_ability": int((tensors["ability_label"] >= 0).sum()),
        "paired_front_groups": paired_front_groups,
        "credit_breakdown": {
            "front_trade_and_econ": _credit_stats(adv_front_list),
            "wounded_survival": _credit_stats(adv_wounded_list),
            "weapon_ready": _credit_stats(adv_weapon_list),
            "target_focus": _credit_stats(adv_focus_list),
            "spell_impact": _credit_stats(adv_spell_list),
            "total_advantage": _credit_stats(adv_total_list),
        },
        "awr_weight_stats": {
            "min_eligible": round(float(awr_w[elig_mask].min()), 4),
            "median_eligible": round(float(np.median(awr_w[elig_mask])), 4),
            "p95_eligible": round(float(np.percentile(awr_w[elig_mask], 95)), 4),
            "max_eligible": round(float(awr_w[elig_mask].max()), 4),
        },
    }
    return tensors, summary


def align_offline_static_defense_features(
    data: dict[str, torch.Tensor],
) -> tuple[dict[str, torch.Tensor], dict[str, int]]:
    """Align legacy data-v2.1 offline tensors with v2.7 static-defense & Bunker semantics.

    In data-v2.1, armed static defenses (Turret/Bunker/AutoTurret/Cannon/Spine/Spore/PF)
    were excluded from ally_combat / enemy_combat (actor_feats[10, 11, 17]) and Bunker (24)
    used value_k=0.10 instead of 0.30. Updating affected rows keeps offline BC and validation
    aligned with live v2.7a Rust features without re-extracting 2.5M offline rows.
    """
    out = dict(data)
    af = data["actor_feats"].clone()
    ef = data["enemy_feats"].clone()
    ek = data["enemy_kind_idx"]
    em = data["enemy_mask"] > 0.5
    fk = data["ally_kind_idx"]
    fm = data["ally_mask"] > 0.5

    sd_lookup = torch.zeros(UNIT_VOCAB_SIZE, dtype=torch.bool)
    for idx_v in ARMED_STATIC_DEFENSE_IDXS:
        if 0 <= idx_v < UNIT_VOCAB_SIZE:
            sd_lookup[idx_v] = True
    val_lookup = torch.tensor(
        [unit_spec(uid).value_k for uid in UNIT_IDS], dtype=torch.float32
    )

    e_sd = em & sd_lookup[ek.clamp(0, UNIT_VOCAB_SIZE - 1)]
    a_sd = fm & sd_lookup[fk.clamp(0, UNIT_VOCAB_SIZE - 1)]
    add_enemy = e_sd.sum(dim=1).to(torch.float32)
    add_ally = a_sd.sum(dim=1).to(torch.float32)
    sd_rows = (add_enemy > 0.0) | (add_ally > 0.0)

    if sd_rows.any():
        ac_old = torch.round(torch.expm1((af[sd_rows, 10] * 4.0).clamp(0.0, 8.0)))
        ec_old = torch.round(torch.expm1((af[sd_rows, 11] * 4.0).clamp(0.0, 8.0)))
        ac_new = ac_old + add_ally[sd_rows]
        ec_new = ec_old + add_enemy[sd_rows]
        af[sd_rows, 10] = torch.log1p(ac_new) / 4.0
        af[sd_rows, 11] = torch.log1p(ec_new) / 4.0
        af[sd_rows, 17] = (ac_new + 1.0 - ec_new) / (ac_new + 1.0 + ec_new + 1e-5)

    bunker_idx = unit_idx(24)
    e_bunk_legacy = em & (ek == bunker_idx) & (ef[:, :, 10] < 0.25)
    a_bunk = fm & (fk == bunker_idx)
    if e_bunk_legacy.any():
        ef[:, :, 10] = torch.where(
            e_bunk_legacy, torch.full_like(ef[:, :, 10], 0.30), ef[:, :, 10]
        )
    n_e_bunk = e_bunk_legacy.sum(dim=1).to(torch.float32)
    n_a_bunk = a_bunk.sum(dim=1).to(torch.float32)
    bunk_rows = (n_e_bunk > 0.0) | (n_a_bunk > 0.0)
    if bunk_rows.any():
        legacy_val = val_lookup.clone()
        legacy_val[bunker_idx] = 0.10
        ak_v = legacy_val[data["actor_kind_idx"][bunk_rows].clamp(0, UNIT_VOCAB_SIZE - 1)]
        ally_vis = (
            legacy_val[fk[bunk_rows].clamp(0, UNIT_VOCAB_SIZE - 1)]
            * fm[bunk_rows].to(torch.float32)
        ).sum(dim=1)
        enemy_vis = (
            legacy_val[ek[bunk_rows].clamp(0, UNIT_VOCAB_SIZE - 1)]
            * em[bunk_rows].to(torch.float32)
        ).sum(dim=1)
        tot_old = (ak_v + ally_vis + enemy_vis).clamp_min(0.20)
        old_adv = af[bunk_rows, 18].clamp(-0.999, 0.999)
        diff_old = old_adv * (tot_old + 0.10)
        ally_old = (0.5 * (tot_old + diff_old)).clamp_min(0.0)
        enemy_old = (0.5 * (tot_old - diff_old)).clamp_min(0.0)
        ally_new = ally_old + 0.20 * n_a_bunk[bunk_rows]
        enemy_new = enemy_old + 0.20 * n_e_bunk[bunk_rows]
        af[bunk_rows, 18] = (ally_new - enemy_new) / (ally_new + enemy_new + 0.10)

    out["actor_feats"] = af
    out["enemy_feats"] = ef
    return out, {
        "static_defense_rows_aligned": int(sd_rows.sum().item()),
        "enemy_bunker_slots_upgraded": int(e_bunk_legacy.sum().item()),
        "bunker_val_adv_rows_updated": int(bunk_rows.sum().item()),
    }


def _load_linear(mod: nn.Linear, layer: dict[str, Any]) -> None:
    with torch.no_grad():
        mod.weight.copy_(torch.tensor(layer["w"], dtype=torch.float32))
        mod.bias.copy_(torch.tensor(layer["b"], dtype=torch.float32))


def _load_layernorm(mod: nn.LayerNorm, layer: dict[str, Any]) -> None:
    with torch.no_grad():
        mod.weight.copy_(torch.tensor(layer["w"], dtype=torch.float32))
        mod.bias.copy_(torch.tensor(layer["b"], dtype=torch.float32))


def load_bundle_into_net(
    bundle: dict[str, Any],
    *,
    dropout: float = 0.05,
    target_num_abilities: int | None = None,
    target_unit_vocab_size: int | None = None,
) -> tuple[ProCombatV2Net, WorkerDefenseNet | None, dict[str, dict[str, float]]]:
    """Hydrate a ProCombatV2Net (and optional WorkerDefenseNet) from pro_combat_v2.json."""
    validate_bundle(bundle)
    w = bundle["weights"]
    src_n_u = len(w["unit_emb"])
    n_u = (
        src_n_u
        if target_unit_vocab_size is None
        else max(src_n_u, int(target_unit_vocab_size))
    )
    src_n_ab = len(w["ability_head"]["b"])
    n_ab = src_n_ab if target_num_abilities is None else max(src_n_ab, int(target_num_abilities))
    net = ProCombatV2Net(dropout=dropout, num_abilities=n_ab, unit_vocab_size=n_u)
    with torch.no_grad():
        src_emb = torch.tensor(w["unit_emb"], dtype=torch.float32)
        net.unit_emb.weight[:src_n_u].copy_(src_emb)
        if n_u > src_n_u:
            # Initialize newly appended v2.7 PlanetaryFortress (130, idx 86) from the average
            # of Bunker (24) and SiegeTankSieged (32) embeddings (armed static splash fortress).
            bunk_i = unit_idx(24)
            tank_i = unit_idx(32)
            pf_i = unit_idx(130)
            for new_i in range(src_n_u, n_u):
                if new_i == pf_i and bunk_i < src_n_u and tank_i < src_n_u:
                    net.unit_emb.weight[new_i].copy_(
                        0.5 * (src_emb[bunk_i] + src_emb[tank_i])
                    )
                else:
                    net.unit_emb.weight[new_i].copy_(src_emb[0])
        net.prev_emb.weight.copy_(torch.tensor(w["prev_emb"], dtype=torch.float32))
    _load_linear(net.enemy_fc1, w["enemy_fc1"])
    _load_linear(net.enemy_fc2, w["enemy_fc2"])
    _load_linear(net.ally_fc1, w["ally_fc1"])
    _load_linear(net.fc0, w["fc0"])
    _load_layernorm(net.ln0, w["ln0"])
    _load_linear(net.fc1, w["fc1"])
    _load_layernorm(net.ln1, w["ln1"])
    _load_linear(net.fc2, w["fc2"])
    for h_mod, h_w in zip(net.action_heads, w["action_heads"]):
        _load_linear(h_mod, h_w)
    for h_mod, h_w in zip(net.move_heads, w["move_heads"]):
        _load_linear(h_mod, h_w)
    _load_linear(net.target_q, w["target_q"])
    _load_linear(net.target_k, w["target_k"])
    _load_linear(net.target_b, w["target_b"])
    if n_ab == src_n_ab:
        _load_linear(net.ability_head, w["ability_head"])
    else:
        with torch.no_grad():
            net.ability_head.weight.zero_()
            net.ability_head.bias.zero_()
            net.ability_head.weight[:src_n_ab].copy_(
                torch.tensor(w["ability_head"]["w"], dtype=torch.float32)
            )
            net.ability_head.bias[:src_n_ab].copy_(
                torch.tensor(w["ability_head"]["b"], dtype=torch.float32)
            )

    worker_net: WorkerDefenseNet | None = None
    if "worker_policy" in bundle:
        wp = bundle["worker_policy"]
        worker_net = WorkerDefenseNet()
        _load_linear(worker_net.fc1, wp["fc1"])
        _load_linear(worker_net.fc2, wp["fc2"])
        _load_linear(worker_net.out, wp["out"])

    cal = copy.deepcopy(
        bundle.get(
            "calibration",
            {r: {"temperature": 1.0, "noop_bias": 0.0, "cast_bias": 0.0} for r in RACES},
        )
    )
    return net, worker_net, cal


def unlock_live_columns(
    net: ProCombatV2Net,
    *,
    init_std: float = 0.01,
    seed: int = 2026,
) -> dict[str, float]:
    """Initialize Stage-1 zeroed live-only input columns with clean small Gaussian weights.

    Because offline Stage-1 features have exact 0.0 in all live columns, this breaks
    symmetry for Stage-2 gradients while causing exact 0.0 perturbation on offline data.
    """
    gen = torch.Generator(device=net.fc0.weight.device)
    gen.manual_seed(seed)
    actor_offset = UNIT_EMB_DIM + PREV_HISTORY_LEN * PREV_EMB_DIM
    a_live_cols = (
        ACTOR_LIVE_COLS_V5
        if getattr(net, "actor_feat_dim", ACTOR_FEAT_DIM) >= ACTOR_FEAT_DIM_V5
        else ACTOR_LIVE_COLS
    )
    with torch.no_grad():
        for col in a_live_cols:
            c = actor_offset + col
            net.fc0.weight[:, c].normal_(0.0, init_std, generator=gen)
        for col in ENEMY_LIVE_COLS:
            c = UNIT_EMB_DIM + col
            net.enemy_fc1.weight[:, c].normal_(0.0, init_std, generator=gen)
        for col in ALLY_LIVE_COLS:
            c = UNIT_EMB_DIM + col
            net.ally_fc1.weight[:, c].normal_(0.0, init_std, generator=gen)
    return live_column_norms(net)


def live_column_norms(net: ProCombatV2Net) -> dict[str, float]:
    """Report L2 weight norms on the unlocked live-only input columns."""
    actor_offset = UNIT_EMB_DIM + PREV_HISTORY_LEN * PREV_EMB_DIM
    a_live_cols = (
        ACTOR_LIVE_COLS_V5
        if getattr(net, "actor_feat_dim", ACTOR_FEAT_DIM) >= ACTOR_FEAT_DIM_V5
        else ACTOR_LIVE_COLS
    )
    a_cols = [actor_offset + c for c in a_live_cols]
    e_cols = [UNIT_EMB_DIM + c for c in ENEMY_LIVE_COLS]
    f_cols = [UNIT_EMB_DIM + c for c in ALLY_LIVE_COLS]
    with torch.no_grad():
        return {
            "actor_live_l2": round(float(net.fc0.weight[:, a_cols].norm()), 6),
            "enemy_live_l2": round(float(net.enemy_fc1.weight[:, e_cols].norm()), 6),
            "ally_live_l2": round(float(net.ally_fc1.weight[:, f_cols].norm()), 6),
        }


def register_live_grad_hooks(
    net: ProCombatV2Net,
    live_lr_mult: float,
) -> list[torch.utils.hooks.RemovableHandle]:
    """Scale gradients on live-only input columns so unlocked slots adapt rapidly."""
    if abs(live_lr_mult - 1.0) < 1e-6:
        return []
    actor_offset = UNIT_EMB_DIM + PREV_HISTORY_LEN * PREV_EMB_DIM
    a_live_cols = (
        ACTOR_LIVE_COLS_V5
        if getattr(net, "actor_feat_dim", ACTOR_FEAT_DIM) >= ACTOR_FEAT_DIM_V5
        else ACTOR_LIVE_COLS
    )
    a_cols = [actor_offset + c for c in a_live_cols]
    e_cols = [UNIT_EMB_DIM + c for c in ENEMY_LIVE_COLS]
    f_cols = [UNIT_EMB_DIM + c for c in ALLY_LIVE_COLS]

    def _make_hook(cols: list[int]):
        def _hook(grad: torch.Tensor) -> torch.Tensor:
            out = grad.clone()
            out[:, cols] *= live_lr_mult
            return out

        return _hook

    return [
        net.fc0.weight.register_hook(_make_hook(a_cols)),
        net.enemy_fc1.weight.register_hook(_make_hook(e_cols)),
        net.ally_fc1.weight.register_hook(_make_hook(f_cols)),
    ]


def kl_categorical(
    logits_p: torch.Tensor,
    logits_q: torch.Tensor,
    mask: torch.Tensor | None = None,
) -> torch.Tensor:
    """Compute mean D_KL(pi_p || pi_q) in nats with safe handling of masked slots."""
    if mask is not None:
        valid_rows = mask.sum(dim=-1) >= 1.5
        if not valid_rows.any():
            return logits_p.new_zeros(())
        m = mask[valid_rows] > 0.5
        lp = logits_p[valid_rows].masked_fill(~m, -1e9)
        lq = logits_q[valid_rows].masked_fill(~m, -1e9)
        log_p = F.log_softmax(lp, dim=-1)
        log_q = F.log_softmax(lq, dim=-1)
        p = log_p.exp().masked_fill(~m, 0.0)
        kl = (p * (log_p - log_q)).masked_fill(~m, 0.0).sum(dim=-1)
        return kl.mean()
    log_p = F.log_softmax(logits_p, dim=-1)
    log_q = F.log_softmax(logits_q, dim=-1)
    return (log_p.exp() * (log_p - log_q)).sum(dim=-1).mean()


def kl_bernoulli_classes(
    logits_p: torch.Tensor,
    logits_q: torch.Tensor,
    class_indices: tuple[int, ...],
    *,
    active13_only: bool = False,
) -> torch.Tensor:
    """Strictly non-negative mass-covering reverse Bernoulli KL on protected action classes.

    For each class c in class_indices, computes E[D_Bern(q_c || p_c)] >= 0, which equals 0
    iff p_c == q_c and diverges to +inf if p_c -> 0 while q_c > 0, preventing mode collapse
    of rare tactical spells (Stimpack, Blink, Bile, Storm, Snipe, Fungal, Shade) or DirectTarget.
    """
    if not class_indices:
        return logits_p.new_zeros(())
    eps = 1e-6
    if active13_only:
        p_all = F.softmax(logits_p[:, 1:], dim=-1)
        q_all = F.softmax(logits_q[:, 1:], dim=-1)
        idx = [c - 1 for c in class_indices if c >= 1]
    else:
        p_all = F.softmax(logits_p, dim=-1)
        q_all = F.softmax(logits_q, dim=-1)
        idx = list(class_indices)
    p = p_all[:, idx].clamp(eps, 1.0 - eps)
    q = q_all[:, idx].clamp(eps, 1.0 - eps)
    d_bern = q * (q.log() - p.log()) + (1.0 - q) * ((1.0 - q).log() - (1.0 - p).log())
    return d_bern.sum(dim=-1).mean()


def kl_spell_and_target_guard(
    logits_p: torch.Tensor,
    logits_q: torch.Tensor,
    cfg: Stage2Config,
) -> tuple[torch.Tensor, torch.Tensor]:
    """Compute mass-covering reverse KL penalties for Cast (11..13) and DirectTarget (3)."""
    kl_cast = logits_p.new_zeros(())
    if cfg.cast_kl_mult > 0.0:
        kl_cast = 0.5 * kl_bernoulli_classes(
            logits_p, logits_q, CAST_ACTION_INDICES, active13_only=False
        ) + 0.5 * kl_bernoulli_classes(
            logits_p, logits_q, CAST_ACTION_INDICES, active13_only=True
        )
    kl_dt = logits_p.new_zeros(())
    if cfg.dt_kl_mult > 0.0:
        kl_dt = 0.5 * kl_bernoulli_classes(
            logits_p, logits_q, (DIRECT_TARGET_ACTION_IDX,), active13_only=False
        ) + 0.5 * kl_bernoulli_classes(
            logits_p, logits_q, (DIRECT_TARGET_ACTION_IDX,), active13_only=True
        )
    return kl_cast, kl_dt


def stage2_live_awr_loss(
    net: ProCombatV2Net,
    anchor_net: ProCombatV2Net,
    live_data: dict[str, torch.Tensor],
    idx: torch.Tensor,
    device: torch.device,
    cfg: Stage2Config,
) -> tuple[torch.Tensor, torch.Tensor, dict[str, float]]:
    """Compute (awr_loss, kl_live_loss, diagnostics) on a live trajectory minibatch."""
    race = live_data["race_idx"][idx].to(device, non_blocking=True)
    ak = live_data["actor_kind_idx"][idx].to(device, non_blocking=True)
    prev = live_data["prev_orders"][idx].to(device, non_blocking=True)
    af = live_data["actor_feats"][idx].to(device, non_blocking=True)
    ek = live_data["enemy_kind_idx"][idx].to(device, non_blocking=True)
    em = live_data["enemy_mask"][idx].to(device, non_blocking=True)
    ef = live_data["enemy_feats"][idx].to(device, non_blocking=True)
    fk = live_data["ally_kind_idx"][idx].to(device, non_blocking=True)
    fm = live_data["ally_mask"][idx].to(device, non_blocking=True)
    ff = live_data["ally_feats"][idx].to(device, non_blocking=True)

    y_act = live_data["action_label"][idx].to(device, non_blocking=True)
    y_mv = live_data["move_target"][idx].to(device, non_blocking=True)
    m_mv = live_data["move_mask"][idx].to(device, non_blocking=True)
    y_tgt = live_data["target_slot"][idx].to(device, non_blocking=True)
    y_ab = live_data["ability_label"][idx].to(device, non_blocking=True)
    w = live_data["awr_weight"][idx].to(device, non_blocking=True)

    act_logits, mv_pred, tgt_logits, ab_logits = net(
        race, ak, prev, af, ek, em, ef, fk, fm, ff
    )
    with torch.no_grad():
        ref_act, _ref_mv, ref_tgt, ref_ab = anchor_net(
            race, ak, prev, af, ek, em, ef, fk, fm, ff
        )

    w_sum = w.sum()
    if w_sum > 1e-6:
        loss_act = (F.cross_entropy(act_logits, y_act, reduction="none") * w).sum() / w_sum

        mv_w = m_mv * w
        mv_w_sum = mv_w.sum()
        if mv_w_sum > 1e-6:
            raw_dir = mv_pred[:, :2]
            norm = torch.linalg.vector_norm(raw_dir, dim=-1).clamp_min(1e-6)
            unit_dir = raw_dir / norm.unsqueeze(-1)
            cos_err = 1.0 - (unit_dir * y_mv[:, :2]).sum(dim=-1)
            norm_reg = 0.05 * (norm - 1.0).square()
            stride_err = F.smooth_l1_loss(mv_pred[:, 2], y_mv[:, 2], reduction="none")
            loss_mv = ((cos_err + norm_reg + stride_err) * mv_w).sum() / mv_w_sum
        else:
            loss_mv = act_logits.new_zeros(())

        tgt_sel = (y_tgt >= 0) & (em.sum(dim=1) >= 1.5) & (w > 0.0)
        if tgt_sel.any():
            tw = w[tgt_sel]
            loss_tgt = (
                F.cross_entropy(tgt_logits[tgt_sel], y_tgt[tgt_sel], reduction="none")
                * tw
            ).sum() / tw.sum().clamp_min(1e-6)
        else:
            loss_tgt = act_logits.new_zeros(())

        loss_tgt_aux = act_logits.new_zeros(())
        if cfg.aux_in_range_target_weight > 0.0:
            valid_e = (em > 0.5) & (ef[:, :, 13] > 0.5)
            in_r_combat = valid_e & (ef[:, :, 4] > 0.5) & (ef[:, :, 9] < 0.5)
            n_valid = valid_e.sum(dim=1)
            n_in_r = in_r_combat.sum(dim=1)
            hp_for_min = ef[:, :, 14].masked_fill(~in_r_combat, 2.0)
            hp_for_max = ef[:, :, 14].masked_fill(~in_r_combat, -1.0)
            min_in_hp, best_in_slot = hp_for_min.min(dim=1)
            max_in_hp = hp_for_max.max(dim=1).values
            has_oor_e = (valid_e & (ef[:, :, 4] <= 0.5)).any(dim=1)
            not_sieged_tank = ak != unit_idx(32)
            aux_sel = (
                not_sieged_tank
                & (n_valid >= 2)
                & (n_in_r >= 1)
                & (min_in_hp <= 0.65)
                & (((n_in_r >= 2) & ((max_in_hp - min_in_hp) >= 0.15)) | has_oor_e)
            )
            if aux_sel.any():
                loss_tgt_aux = F.cross_entropy(tgt_logits[aux_sel], best_in_slot[aux_sel])

        ab_sel = (y_ab >= 0) & (w > 0.0)
        if ab_sel.any():
            aw = w[ab_sel]
            loss_ab = (
                F.cross_entropy(ab_logits[ab_sel], y_ab[ab_sel], reduction="none") * aw
            ).sum() / aw.sum().clamp_min(1e-6)
        else:
            loss_ab = act_logits.new_zeros(())

        loss_awr = (
            loss_act
            + 0.60 * loss_mv
            + 0.40 * loss_tgt
            + cfg.aux_in_range_target_weight * loss_tgt_aux
            + 0.50 * loss_ab
        )
    else:
        loss_act = act_logits.new_zeros(())
        loss_mv = act_logits.new_zeros(())
        loss_tgt = act_logits.new_zeros(())
        loss_tgt_aux = act_logits.new_zeros(())
        loss_ab = act_logits.new_zeros(())
        loss_awr = act_logits.new_zeros(())

    kl_act = kl_categorical(act_logits, ref_act)
    kl_cast, kl_dt = kl_spell_and_target_guard(act_logits, ref_act, cfg)
    kl_tgt = kl_categorical(tgt_logits, ref_tgt, mask=em)
    n_ref_ab = min(ab_logits.shape[-1], ref_ab.shape[-1])
    kl_ab = kl_categorical(ab_logits[:, :n_ref_ab], ref_ab[:, :n_ref_ab])
    kl_live = (
        kl_act
        + cfg.cast_kl_mult * kl_cast
        + cfg.dt_kl_mult * kl_dt
        + cfg.kl_target_weight * kl_tgt
        + cfg.kl_ability_weight * kl_ab
    )

    return loss_awr, kl_live, {
        "awr": float(loss_awr.detach()),
        "awr_act": float(loss_act.detach()),
        "awr_mv": float(loss_mv.detach()),
        "awr_tgt": float(loss_tgt.detach()),
        "awr_tgt_aux": float(loss_tgt_aux.detach()),
        "awr_ab": float(loss_ab.detach()),
        "kl_live_act_nats": float(kl_act.detach()),
        "kl_live_cast_nats": float(kl_cast.detach()),
        "kl_live_dt_nats": float(kl_dt.detach()),
        "kl_live_total_nats": float(kl_live.detach()),
    }


@torch.no_grad()
def evaluate_spell_preservation(
    net: ProCombatV2Net,
    anchor_net: ProCombatV2Net,
    live_data: dict[str, torch.Tensor],
    device: torch.device,
    *,
    val_off: dict[str, torch.Tensor] | None = None,
    val_act_logits: np.ndarray | None = None,
    anchor_val_act_logits: np.ndarray | None = None,
    val_cal: dict[str, dict[str, float]] | None = None,
    anchor_cal: dict[str, dict[str, float]] | None = None,
    max_live_rows: int = 16384,
) -> dict[str, Any]:
    """Measure spell and DirectTarget preservation on live (live_known=1) and offline val."""
    net.eval()
    anchor_net.eval()
    n = min(len(live_data["action_label"]), max_live_rows)
    live_report: dict[str, Any] = {}
    if n > 0:
        sl = slice(0, n)
        keys = (
            "race_idx",
            "actor_kind_idx",
            "prev_orders",
            "actor_feats",
            "enemy_kind_idx",
            "enemy_mask",
            "enemy_feats",
            "ally_kind_idx",
            "ally_mask",
            "ally_feats",
        )
        batch = [live_data[k][sl].to(device) for k in keys]
        lp = net(*batch)[0]
        lq = anchor_net(*batch)[0]
        p14 = F.softmax(lp, dim=-1)
        q14 = F.softmax(lq, dim=-1)
        p13 = F.softmax(lp[:, 1:], dim=-1)
        q13 = F.softmax(lq[:, 1:], dim=-1)

        p_cast = float(p14[:, 11:14].sum(dim=-1).mean().item())
        q_cast = float(q14[:, 11:14].sum(dim=-1).mean().item())
        p13_cast = float(p13[:, 10:13].sum(dim=-1).mean().item())
        q13_cast = float(q13[:, 10:13].sum(dim=-1).mean().item())
        p13_dt = float(p13[:, 2].mean().item())
        q13_dt = float(q13[:, 2].mean().item())

        live_report = {
            "live_rows_checked": n,
            "live_cast_prob_anchor": round(q_cast, 5),
            "live_cast_prob_stage2": round(p_cast, 5),
            "live_cast_active13_anchor": round(q13_cast, 5),
            "live_cast_active13_stage2": round(p13_cast, 5),
            "live_cast_active13_ratio": round(p13_cast / max(q13_cast, 1e-6), 4),
            "live_direct_target_active13_anchor": round(q13_dt, 5),
            "live_direct_target_active13_stage2": round(p13_dt, 5),
            "live_direct_target_active13_ratio": round(p13_dt / max(q13_dt, 1e-6), 4),
        }

        # Check live Terran Bio with Stimpack researched and healthy HP (>0.5)
        ak_all = live_data["actor_kind_idx"].numpy()
        af_all = live_data["actor_feats"].numpy()
        bio_idx = np.flatnonzero(
            ((ak_all == unit_idx(48)) | (ak_all == unit_idx(51)))
            & (af_all[:, 34] > 0.5)
            & (af_all[:, 38] > 0.5)
        )[:4096]
        live_report["live_bio_stim_rows"] = len(bio_idx)
        if len(bio_idx) > 0:
            b_t = torch.from_numpy(bio_idx)
            b_in = [live_data[k][b_t].to(device) for k in keys]
            bp = net(*b_in)[0]
            bq = anchor_net(*b_in)[0]
            bp14 = F.softmax(bp, dim=-1)[:, 11].mean().item()
            bq14 = F.softmax(bq, dim=-1)[:, 11].mean().item()
            bp13 = F.softmax(bp[:, 1:], dim=-1)[:, 10].mean().item()
            bq13 = F.softmax(bq[:, 1:], dim=-1)[:, 10].mean().item()
            live_report["live_bio_cast_self_prob_anchor"] = round(float(bq14), 5)
            live_report["live_bio_cast_self_prob_stage2"] = round(float(bp14), 5)
            live_report["live_bio_cast_self_active13_anchor"] = round(float(bq13), 5)
            live_report["live_bio_cast_self_active13_stage2"] = round(float(bp13), 5)
            live_report["live_bio_cast_self_active13_ratio"] = round(
                float(bp13) / max(float(bq13), 1e-6), 4
            )
        else:
            live_report["live_bio_cast_self_active13_ratio"] = 1.0

        # Per-archetype live P(Cast | Act-13) preservation checks across all core spells.
        live_arch: dict[str, Any] = {}
        min_arch_ratio = 1.0
        for arch_name, arch_uids, ccls, req_u0 in CORE_LIVE_SPELL_ARCHETYPES:
            u_mask = np.zeros(len(ak_all), dtype=np.bool_)
            for u_id in arch_uids:
                u_mask |= ak_all == unit_idx(u_id)
            if req_u0:
                u_mask &= af_all[:, 34] > 0.5
            a_idx = np.flatnonzero(u_mask)[:4096]
            if len(a_idx) == 0:
                continue
            a_t = torch.from_numpy(a_idx)
            a_in = [live_data[k][a_t].to(device) for k in keys]
            ap = F.softmax(net(*a_in)[0][:, 1:], dim=-1)[:, ccls - 1].mean().item()
            aq = F.softmax(anchor_net(*a_in)[0][:, 1:], dim=-1)[:, ccls - 1].mean().item()
            ratio = float(ap) / max(float(aq), 1e-6)
            live_arch[arch_name] = {
                "rows": len(a_idx),
                "anchor_p_cast_a13": round(float(aq), 5),
                "stage2_p_cast_a13": round(float(ap), 5),
                "ratio": round(ratio, 4),
            }
            if len(a_idx) >= 32 and aq >= 0.005:
                min_arch_ratio = min(min_arch_ratio, ratio)
        live_report["live_archetypes"] = live_arch
        live_report["live_min_archetype_cast_ratio"] = round(min_arch_ratio, 4)

    val_spells: dict[str, Any] = {}
    if (
        val_off is not None
        and val_act_logits is not None
        and anchor_val_act_logits is not None
        and val_cal is not None
        and anchor_cal is not None
    ):
        race = val_off["race_idx"].numpy()
        ab_lbl = val_off["ability_label"].numpy()
        w = val_off["weight"].numpy().astype(np.float64)

        def _cal_probs(raw_logits: np.ndarray, cal: dict[str, dict[str, float]]) -> tuple[np.ndarray, np.ndarray]:
            adj = raw_logits.copy()
            for r_i, r_nm in enumerate(RACES):
                s = race == r_i
                adj[s, 0] += cal[r_nm]["noop_bias"]
                cb = float(cal[r_nm].get("cast_bias", 0.0))
                if cb != 0.0:
                    adj[s, 11:14] += cb
                adj[s] /= max(float(cal[r_nm]["temperature"]), 1e-4)
            probs = torch.from_numpy(adj).softmax(dim=1).numpy()
            return probs, adj.argmax(axis=1)

        p_s2, pred_s2 = _cal_probs(val_act_logits, val_cal)
        p_anc, pred_anc = _cal_probs(anchor_val_act_logits, anchor_cal)

        for ab_i, ab_nm, act_c in KEY_TRACKED_SPELLS:
            st = ab_lbl == ab_i
            if not st.any():
                continue
            ws = w[st]
            w_sum = max(float(ws.sum()), 1e-9)
            rec_s2 = float(((pred_s2[st] == act_c) * ws).sum() / w_sum)
            rec_anc = float(((pred_anc[st] == act_c) * ws).sum() / w_sum)
            mp_s2 = float((p_s2[st, act_c] * ws).sum() / w_sum)
            mp_anc = float((p_anc[st, act_c] * ws).sum() / w_sum)
            val_spells[ab_nm] = {
                "rows": int(st.sum()),
                "anchor_recall": round(rec_anc, 4),
                "stage2_recall": round(rec_s2, 4),
                "anchor_mean_prob": round(mp_anc, 4),
                "stage2_mean_prob": round(mp_s2, 4),
                "prob_ratio": round(mp_s2 / max(mp_anc, 1e-6), 4),
            }

        w_tot = max(float(w.sum()), 1e-9)
        for cls_i, cls_nm in (
            (3, "DirectTarget"),
            (11, "CastSelf"),
            (12, "CastPoint"),
            (13, "CastUnit"),
        ):
            mp_s2 = float((p_s2[:, cls_i] * w).sum() / w_tot)
            mp_anc = float((p_anc[:, cls_i] * w).sum() / w_tot)
            val_spells[f"class_{cls_nm}"] = {
                "anchor_pred_rate": round(mp_anc, 5),
                "stage2_pred_rate": round(mp_s2, 5),
                "rate_ratio": round(mp_s2 / max(mp_anc, 1e-6), 4),
            }

    return {"live": live_report, "validation_spells": val_spells}


@torch.no_grad()
def probe_live_sensitivity(
    net: ProCombatV2Net,
    live_data: dict[str, torch.Tensor],
    device: torch.device,
    anchor_net: ProCombatV2Net | None = None,
    max_rows: int = 8192,
) -> dict[str, Any]:
    """Counterfactual probes verifying causal responsiveness to newly unlocked live slots."""
    net.eval()
    n = min(len(live_data["action_label"]), max_rows)
    if n == 0:
        return {}
    sl = slice(0, n)
    race = live_data["race_idx"][sl].to(device)
    ak = live_data["actor_kind_idx"][sl].to(device)
    prev = live_data["prev_orders"][sl].to(device)
    af = live_data["actor_feats"][sl].to(device)
    ek = live_data["enemy_kind_idx"][sl].to(device)
    em = live_data["enemy_mask"][sl].to(device)
    ef = live_data["enemy_feats"][sl].to(device)
    fk = live_data["ally_kind_idx"][sl].to(device)
    fm = live_data["ally_mask"][sl].to(device)
    ff = live_data["ally_feats"][sl].to(device)

    p_live = net(race, ak, prev, af, ek, em, ef, fk, fm, ff)[0].softmax(dim=-1)
    live_noop_stage2 = float(p_live[:, 0].mean().item())
    live_noop_anchor = (
        float(
            anchor_net(race, ak, prev, af, ek, em, ef, fk, fm, ff)[0]
            .softmax(dim=-1)[:, 0]
            .mean()
            .item()
        )
        if anchor_net is not None
        else live_noop_stage2
    )

    # Probe 1: Wounded hp_frac 0.95 -> 0.20 delta on MoveBackShort + MoveBackRetreat
    af_hi = af.clone()
    af_lo = af.clone()
    af_hi[:, 37] = 1.0
    af_lo[:, 37] = 1.0
    af_hi[:, 38] = 0.95
    af_lo[:, 38] = 0.20
    l_hi = net(race, ak, prev, af_hi, ek, em, ef, fk, fm, ff)[0]
    l_lo = net(race, ak, prev, af_lo, ek, em, ef, fk, fm, ff)[0]
    p_hi = l_hi.softmax(dim=-1)
    p_lo = l_lo.softmax(dim=-1)
    p13_hi = l_hi[:, 1:].softmax(dim=-1)
    p13_lo = l_lo[:, 1:].softmax(dim=-1)
    retreat_hi = (p_hi[:, 5] + p_hi[:, 6]).mean().item()
    retreat_lo = (p_lo[:, 5] + p_lo[:, 6]).mean().item()
    retreat13_hi = (p13_hi[:, 4] + p13_hi[:, 5]).mean().item()
    retreat13_lo = (p13_lo[:, 4] + p13_lo[:, 5]).mean().item()

    # Probe 2: Weapon-ready 0.0 -> 1.0 delta on Attack + DirectTarget (healthy)
    af_cd = af_hi.clone()
    af_rd = af_hi.clone()
    af_cd[:, 40] = 0.0
    af_rd[:, 40] = 1.0
    l_cd = net(race, ak, prev, af_cd, ek, em, ef, fk, fm, ff)[0]
    l_rd = net(race, ak, prev, af_rd, ek, em, ef, fk, fm, ff)[0]
    p_cd = l_cd.softmax(dim=-1)
    p_rd = l_rd.softmax(dim=-1)
    p13_cd = l_cd[:, 1:].softmax(dim=-1)
    p13_rd = l_rd[:, 1:].softmax(dim=-1)
    fire_cd = (p_cd[:, 1] + p_cd[:, 2] + p_cd[:, 3]).mean().item()
    fire_rd = (p_rd[:, 1] + p_rd[:, 2] + p_rd[:, 3]).mean().item()
    fire13_cd = p13_cd[:, 0:3].sum(dim=-1).mean().item()
    fire13_rd = p13_rd[:, 0:3].sum(dim=-1).mean().item()
    move13_cd = p13_cd[:, 3:8].sum(dim=-1).mean().item()
    move13_rd = p13_rd[:, 3:8].sum(dim=-1).mean().item()

    # Probe 3: Low-HP target focus (flip slot 1 hp 0.95 -> 0.15 vs slot 0 at 0.95)
    two_e = (em[:, 0] > 0.5) & (em[:, 1] > 0.5)
    focus_delta = 0.0
    if two_e.any():
        ef_eq = ef[two_e].clone()
        ef_low1 = ef[two_e].clone()
        ef_eq[:, 0, 13] = 1.0
        ef_eq[:, 1, 13] = 1.0
        ef_eq[:, 0, 14] = 0.95
        ef_eq[:, 1, 14] = 0.95
        ef_low1[:, 0, 13] = 1.0
        ef_low1[:, 1, 13] = 1.0
        ef_low1[:, 0, 14] = 0.95
        ef_low1[:, 1, 14] = 0.15
        t_eq = net(
            race[two_e],
            ak[two_e],
            prev[two_e],
            af_hi[two_e],
            ek[two_e],
            em[two_e],
            ef_eq,
            fk[two_e],
            fm[two_e],
            ff[two_e],
        )[2].softmax(dim=-1)
        t_low1 = net(
            race[two_e],
            ak[two_e],
            prev[two_e],
            af_hi[two_e],
            ek[two_e],
            em[two_e],
            ef_low1,
            fk[two_e],
            fm[two_e],
            ff[two_e],
        )[2].softmax(dim=-1)
        focus_delta = float((t_low1[:, 1] - t_eq[:, 1]).mean().item())

    # Probe 4 (v2.6): Stalker live p_act (ready), Blink HP selectivity, and out-of-range target rate
    stalker_m = ak == unit_idx(74)
    stalker_p_act_ready = 0.0
    stalker_blink_hp_sel = 0.0
    if stalker_m.any():
        p11_st_rd = l_rd[stalker_m, :11].softmax(dim=-1)
        stalker_p_act_ready = float((1.0 - p11_st_rd[:, 0]).mean().item())
        st_hi_cast = p13_hi[stalker_m, 10:13].sum(dim=-1).mean().item()
        st_lo_cast = p13_lo[stalker_m, 10:13].sum(dim=-1).mean().item()
        stalker_blink_hp_sel = float(st_lo_cast - st_hi_cast)

    has_in_range = ((em > 0.5) & (ef[:, :, 4] > 0.5)).any(dim=1)
    multi_in = (em.sum(dim=1) >= 2.0) & has_in_range
    target_oor_rate = 0.0
    if multi_in.any():
        t_lg = net(
            race[multi_in],
            ak[multi_in],
            prev[multi_in],
            af_rd[multi_in],
            ek[multi_in],
            em[multi_in],
            ef[multi_in],
            fk[multi_in],
            fm[multi_in],
            ff[multi_in],
        )[2]
        t_lg = t_lg.masked_fill(em[multi_in] <= 0.5, -1e9)
        picks = t_lg.argmax(dim=-1)
        row_i = torch.arange(picks.shape[0], device=device)
        picked_in = ef[multi_in][row_i, picks, 4] > 0.5
        target_oor_rate = float((~picked_in).float().mean().item())

    # Probe 5 (v2.7): Severely outnumbered live discipline (val_adv=-0.65) + MoveBackShort share
    af_crushed = af_rd.clone()
    af_crushed[:, 17] = -0.60
    af_crushed[:, 18] = -0.65
    l_cr = net(race, ak, prev, af_crushed, ek, em, ef, fk, fm, ff)[0]
    p_cr = l_cr.softmax(dim=-1)
    p13_cr = l_cr[:, 1:].softmax(dim=-1)
    crushed_atk = float((p_cr[:, 1] + p_cr[:, 2] + p_cr[:, 3]).mean().item())
    crushed_ret = float((p_cr[:, 5] + p_cr[:, 6]).mean().item())
    crushed_atk_a13 = float(p13_cr[:, 0:3].sum(dim=-1).mean().item())
    crushed_ret_a13 = float((p13_cr[:, 4] + p13_cr[:, 5]).mean().item())
    mbs_cd = float(p13_cd[:, 4].mean().item())
    mbr_cd = float(p13_cd[:, 5].mean().item())
    mbs_share_cd = mbs_cd / max(mbs_cd + mbr_cd, 1e-6)

    return {
        "live_weight_norms": live_column_norms(net),
        "live_noop_prob_anchor": round(live_noop_anchor, 5),
        "live_noop_prob_stage2": round(live_noop_stage2, 5),
        "live_noop_prob_delta": round(live_noop_stage2 - live_noop_anchor, 5),
        "wounded_retreat_prob_healthy": round(retreat_hi, 5),
        "wounded_retreat_prob_low_hp": round(retreat_lo, 5),
        "wounded_retreat_delta": round(retreat_lo - retreat_hi, 5),
        "wounded_retreat_active13_delta": round(retreat13_lo - retreat13_hi, 5),
        "weapon_ready_fire_prob_cd": round(fire_cd, 5),
        "weapon_ready_fire_prob_ready": round(fire_rd, 5),
        "weapon_ready_fire_delta": round(fire_rd - fire_cd, 5),
        "weapon_ready_fire_active13_delta": round(fire13_rd - fire13_cd, 5),
        "weapon_ready_move_active13_delta": round(move13_rd - move13_cd, 5),
        "low_hp_slot1_focus_delta": round(focus_delta, 5),
        "stalker_live_p_act_ready": round(stalker_p_act_ready, 5),
        "stalker_blink_hp_selectivity": round(stalker_blink_hp_sel, 5),
        "target_out_of_range_rate": round(target_oor_rate, 5),
        "crushed_live_atk_rate": round(crushed_atk, 5),
        "crushed_live_retreat_rate": round(crushed_ret, 5),
        "crushed_live_atk_active13": round(crushed_atk_a13, 5),
        "crushed_live_retreat_active13": round(crushed_ret_a13, 5),
        "move_back_short_share_cd": round(mbs_share_cd, 5),
    }


def export_stage2_bundle(
    net: ProCombatV2Net,
    calibration: dict[str, dict[str, float]],
    worker_net: WorkerDefenseNet | None = None,
    worker_v2_net: WorkerPolicyV2Net | None = None,
    spell_thresholds: dict[str, float] | None = None,
    worker_v2_raw: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Export schema=2 pro_combat_v2.json PRESERVING unlocked Stage-2 live input weights."""
    net.eval()
    bundle = schema_metadata()
    n_u = net.unit_emb.num_embeddings
    bundle["unit_ids"] = bundle["unit_ids"][:n_u]
    bundle["unit_props"] = bundle["unit_props"][:n_u]
    n_ab = net.ability_head.out_features
    bundle["abilities"] = bundle["abilities"][:n_ab]
    bundle["calibration"] = calibration
    bundle["spell_thresholds"] = (
        dict(spell_thresholds)
        if spell_thresholds is not None
        else dict(DEFAULT_SPELL_THRESHOLDS)
    )
    bundle["weights"] = {
        "unit_emb": _round_list(net.unit_emb.weight.detach().cpu().numpy()),
        "prev_emb": _round_list(net.prev_emb.weight.detach().cpu().numpy()),
        "enemy_fc1": _export_linear(net.enemy_fc1),
        "enemy_fc2": _export_linear(net.enemy_fc2),
        "ally_fc1": _export_linear(net.ally_fc1),
        "fc0": _export_linear(net.fc0),
        "ln0": _export_layernorm(net.ln0),
        "fc1": _export_linear(net.fc1),
        "ln1": _export_layernorm(net.ln1),
        "fc2": _export_linear(net.fc2),
        "action_heads": [_export_linear(h) for h in net.action_heads],
        "move_heads": [_export_linear(h) for h in net.move_heads],
        "target_q": _export_linear(net.target_q),
        "target_k": _export_linear(net.target_k),
        "target_b": _export_linear(net.target_b),
        "ability_head": _export_linear(net.ability_head),
    }
    if worker_net is not None:
        worker_net.eval()
        bundle["worker_policy"] = {
            "fc1": _export_linear(worker_net.fc1),
            "fc2": _export_linear(worker_net.fc2),
            "out": _export_linear(worker_net.out),
        }
    if worker_v2_net is not None:
        worker_v2_net.eval()
        bundle["worker_policy_v2"] = {
            "fc1": _export_linear(worker_v2_net.fc1),
            "fc2": _export_linear(worker_v2_net.fc2),
            "out": _export_linear(worker_v2_net.out),
        }
    elif worker_v2_raw is not None:
        bundle["worker_policy_v2"] = copy.deepcopy(worker_v2_raw)
    validate_bundle(bundle)
    return bundle


def build_stage2_golden_vectors(
    bundle: dict[str, Any],
    net: ProCombatV2Net,
    val_data: dict[str, torch.Tensor],
    live_data: dict[str, torch.Tensor] | None = None,
    val_worker: Path | None = None,
) -> dict[str, Any]:
    """Generate offline (live_known=0) + live-populated (live_known=1) golden vectors."""
    # Verify exact PyTorch(exported_bundle) vs NumPy(exported_bundle) parity (the exact
    # weights Rust loads from pro_combat_v2.json), and separately track rounding delta.
    bundle_net, _, _ = load_bundle_into_net(bundle, dropout=0.0)
    bundle_net.cpu().eval()
    net_cpu = copy.deepcopy(net).cpu().eval()
    cases: list[dict[str, Any]] = []
    max_diff = 0.0
    unrounded_max_diff = 0.0

    def _add_case(
        label: str,
        r_i: int,
        ak: int,
        prev: list[int],
        af: np.ndarray,
        ek: list[int],
        em: list[float],
        ef: np.ndarray,
        fk: list[int],
        fm: list[float],
        ff: np.ndarray,
    ) -> None:
        nonlocal max_diff, unrounded_max_diff
        ref_raw = reference_forward(
            bundle, r_i, ak, prev, af, ek, em, ef, fk, fm, ff, apply_calibration=False
        )
        ref_cal = reference_forward(
            bundle, r_i, ak, prev, af, ek, em, ef, fk, fm, ff, apply_calibration=True
        )
        inputs = (
            torch.tensor([r_i]),
            torch.tensor([ak]),
            torch.tensor([prev]),
            torch.from_numpy(af.astype(np.float32)).unsqueeze(0),
            torch.tensor([ek]),
            torch.tensor([em], dtype=torch.float32),
            torch.from_numpy(ef.astype(np.float32)).unsqueeze(0),
            torch.tensor([fk]),
            torch.tensor([fm], dtype=torch.float32),
            torch.from_numpy(ff.astype(np.float32)).unsqueeze(0),
        )
        with torch.no_grad():
            b_al, b_mv, b_tg, b_ab = bundle_net(*inputs)
            t_al, t_mv, t_tg, t_ab = net_cpu(*inputs)
        for key, pt_arr, un_arr in (
            ("action_logits", b_al[0].numpy(), t_al[0].numpy()),
            ("move_params", b_mv[0].numpy(), t_mv[0].numpy()),
            ("target_logits", b_tg[0].numpy(), t_tg[0].numpy()),
            ("ability_logits", b_ab[0].numpy(), t_ab[0].numpy()),
        ):
            ref_arr = np.asarray(ref_raw[key])
            max_diff = max(max_diff, float(np.max(np.abs(ref_arr - pt_arr))))
            unrounded_max_diff = max(
                unrounded_max_diff, float(np.max(np.abs(ref_arr - un_arr)))
            )

        cases.append(
            {
                "name": label,
                "race_idx": r_i,
                "actor_kind_idx": ak,
                "prev_orders": prev,
                "actor_feats": [round(float(v), 6) for v in af.tolist()],
                "enemy_kind_idx": ek,
                "enemy_mask": [round(float(v), 6) for v in em],
                "enemy_feats": [[round(float(v), 6) for v in row] for row in ef.tolist()],
                "ally_kind_idx": fk,
                "ally_mask": [round(float(v), 6) for v in fm],
                "ally_feats": [[round(float(v), 6) for v in row] for row in ff.tolist()],
                "expected_raw": ref_raw,
                "expected_calibrated": ref_cal,
            }
        )

    # 1. Offline validation cases (live_known=0) across all 3 races.
    race_np = val_data["race_idx"].numpy()
    act_np = val_data["action_label"].numpy()
    ab_np = val_data["ability_label"].numpy()
    tgt_np = val_data["target_slot"].numpy()
    offline_selectors = [
        ("offline_T_attack_near", (race_np == 0) & (act_np == ACTION_TO_IDX["AttackPointNear"])),
        ("offline_T_move_back", (race_np == 0) & (act_np == ACTION_TO_IDX["MoveBackShort"])),
        ("offline_T_direct_target", (race_np == 0) & (tgt_np >= 0)),
        ("offline_T_cast_self", (race_np == 0) & (ab_np >= 0)),
        ("offline_P_blink_or_cast", (race_np == 1) & (ab_np >= 0)),
        ("offline_P_move_retreat", (race_np == 1) & (act_np == ACTION_TO_IDX["MoveBackRetreat"])),
        ("offline_P_direct_target", (race_np == 1) & (tgt_np >= 0)),
        ("offline_P_noop", (race_np == 1) & (act_np == 0)),
        ("offline_Z_attack_advance", (race_np == 2) & (act_np == ACTION_TO_IDX["AttackPointAdvance"])),
        ("offline_Z_move_side", (race_np == 2) & ((act_np == 7) | (act_np == 8))),
        ("offline_Z_cast", (race_np == 2) & (ab_np >= 0)),
        ("offline_Z_noop", (race_np == 2) & (act_np == 0)),
    ]
    used_val: set[int] = set()
    for label, cond in offline_selectors:
        matches = np.flatnonzero(cond)
        pick = next((int(i) for i in matches if int(i) not in used_val), None)
        if pick is None and len(race_np) > 0:
            pick = next((i for i in range(len(race_np)) if i not in used_val), None)
        if pick is not None:
            used_val.add(pick)
            _add_case(
                label,
                int(val_data["race_idx"][pick]),
                int(val_data["actor_kind_idx"][pick]),
                val_data["prev_orders"][pick].tolist(),
                val_data["actor_feats"][pick].numpy().copy(),
                val_data["enemy_kind_idx"][pick].tolist(),
                val_data["enemy_mask"][pick].tolist(),
                val_data["enemy_feats"][pick].numpy().copy(),
                val_data["ally_kind_idx"][pick].tolist(),
                val_data["ally_mask"][pick].tolist(),
                val_data["ally_feats"][pick].numpy().copy(),
            )

    # 2. Live-populated cases (live_known=1, varied hp/shield/energy/weapon_ready/high_ground).
    if live_data is not None and len(live_data["action_label"]) > 0:
        l_race = live_data["race_idx"].numpy()
        l_af = live_data["actor_feats"].numpy()
        live_selectors = [
            ("live_T_wounded", (l_race == 0) & (l_af[:, 38] < 0.45)),
            ("live_T_weapon_ready", (l_race == 0) & (l_af[:, 40] >= 0.5)),
            ("live_P_wounded", (l_race == 1) & (l_af[:, 38] < 0.45)),
            ("live_P_high_energy", (l_race == 1) & (l_af[:, 39] > 0.25)),
            ("live_Z_wounded", (l_race == 2) & (l_af[:, 38] < 0.45)),
            ("live_Z_healthy", (l_race == 2) & (l_af[:, 38] >= 0.7)),
        ]
        used_live: set[int] = set()
        for label, cond in live_selectors:
            matches = np.flatnonzero(cond)
            pick = next((int(i) for i in matches if int(i) not in used_live), None)
            if pick is None:
                pick = next(
                    (i for i in range(len(l_race)) if i not in used_live), None
                )
            if pick is not None:
                used_live.add(pick)
                _add_case(
                    label,
                    int(live_data["race_idx"][pick]),
                    int(live_data["actor_kind_idx"][pick]),
                    live_data["prev_orders"][pick].tolist(),
                    live_data["actor_feats"][pick].numpy().copy(),
                    live_data["enemy_kind_idx"][pick].tolist(),
                    live_data["enemy_mask"][pick].tolist(),
                    live_data["enemy_feats"][pick].numpy().copy(),
                    live_data["ally_kind_idx"][pick].tolist(),
                    live_data["ally_mask"][pick].tolist(),
                    live_data["ally_feats"][pick].numpy().copy(),
                )

    # 3. Synthetic boundary live-populated vectors (wounded high-ground, solo 0-allies,
    # fortified static-defense line, and v2.7 PlanetaryFortress idx 86).
    n_bundle_u = len(bundle["unit_ids"])
    syn_live_specs = [
        (
            "live_synth_wounded_stalker_highground",
            1,
            unit_idx(74),
            [2, 5, 0],
            [1.0, 0.18, 0.0, 0.0, 0.75],
            [(unit_idx(48), 0.15, 0.0), (unit_idx(51), 0.90, 0.0)],
            [(unit_idx(74), 0.65)],
            0.0,
            0.0,
        ),
        (
            "live_synth_solo_ghost_ready_lowground",
            0,
            unit_idx(50),
            [0, 0, 0],
            [1.0, 0.85, 0.70, 1.0, -0.50],
            [(unit_idx(75), 0.30, 0.80)],
            [],
            0.0,
            0.0,
        ),
        (
            "live_synth_terran_vs_bunker_cannon_fortified",
            0,
            unit_idx(48),
            [1, 0, 0],
            [1.0, 0.95, 0.0, 1.0, 0.0],
            [(unit_idx(24), 0.95, 0.0), (unit_idx(66), 0.90, 0.90)],
            [(unit_idx(48), 0.90)],
            -0.33,
            -0.55,
        ),
    ]
    if n_bundle_u > unit_idx(130):
        syn_live_specs.append(
            (
                "live_synth_zerg_vs_planetary_fortress_outnumbered",
                2,
                unit_idx(110),
                [1, 1, 0],
                [1.0, 0.92, 0.0, 1.0, 0.0],
                [(unit_idx(130), 0.95, 0.0), (unit_idx(48), 0.85, 0.0)],
                [(unit_idx(110), 0.90)],
                -0.45,
                -0.60,
            )
        )
    live_vs_offline_max_delta = 0.0
    for (
        label,
        r_i,
        ak_i,
        prev_o,
        live_actor,
        live_enemies,
        live_allies,
        count_adv,
        val_adv,
    ) in syn_live_specs:
        af = np.zeros(ACTOR_FEAT_DIM, dtype=np.float32)
        af[r_i * 3] = 1.0
        af[9] = 0.25
        af[10] = math.log1p(len(live_allies)) / 4.0
        af[11] = math.log1p(len(live_enemies)) / 4.0
        af[17] = count_adv
        af[18] = val_adv
        af[37:42] = live_actor
        ek = [0] * K_ENEMIES
        em = [0.0] * K_ENEMIES
        ef = np.zeros((K_ENEMIES, ENEMY_FEAT_DIM), dtype=np.float32)
        for k, (e_u, e_hp, e_sh) in enumerate(live_enemies):
            ek[k] = e_u
            em[k] = 1.0
            e_sp = unit_spec(UNIT_IDS[e_u])
            ef[k, :6] = [0.25 + 0.05 * k, 0.05 * k, 0.25 + 0.05 * k, 0.4, 1.0, 1.0]
            ef[k, 8] = 1.0 if e_sp.is_caster_or_splash else 0.0
            ef[k, 9] = 1.0 if e_sp.is_structure else 0.0
            ef[k, 10] = min(e_sp.value_k, 1.0)
            ef[k, 13:16] = [1.0, e_hp, e_sh]
        fk = [0] * K_ALLIES
        fm = [0.0] * K_ALLIES
        ff = np.zeros((K_ALLIES, ALLY_FEAT_DIM), dtype=np.float32)
        for k, (a_u, a_hp) in enumerate(live_allies):
            fk[k] = a_u
            fm[k] = 1.0
            ff[k, :3] = [-0.15, 0.10, 0.18]
            ff[k, 8] = a_hp
        _add_case(label, r_i, ak_i, prev_o, af, ek, em, ef, fk, fm, ff)

        # Measure live-vs-offline sensitivity on this vector.
        af_off = af.copy()
        af_off[37:42] = 0.0
        ef_off = ef.copy()
        ef_off[:, 13:16] = 0.0
        ff_off = ff.copy()
        ff_off[:, 8] = 0.0
        out_live = reference_forward(bundle, r_i, ak_i, prev_o, af, ek, em, ef, fk, fm, ff)
        out_off = reference_forward(
            bundle, r_i, ak_i, prev_o, af_off, ek, em, ef_off, fk, fm, ff_off
        )
        delta = float(
            np.max(
                np.abs(
                    np.asarray(out_live["action_logits"])
                    - np.asarray(out_off["action_logits"])
                )
            )
        )
        live_vs_offline_max_delta = max(live_vs_offline_max_delta, delta)

    if max_diff > 1e-4:
        raise RuntimeError(f"PyTorch vs NumPy reference parity exceeded 1e-4: {max_diff}")

    worker_cases: list[dict[str, Any]] = []
    if "worker_policy" in bundle and val_worker is not None and val_worker.is_file():
        vw = np.load(val_worker, allow_pickle=False)
        for r_i, r_name in enumerate(RACES):
            m = np.flatnonzero(vw["race_idx"] == r_i)
            if len(m) > 0:
                idx = int(m[0])
                ek_i = int(vw["enemy_kind_idx"][idx])
                wf = vw["worker_feats"][idx].tolist()
                worker_cases.append(
                    {
                        "name": f"worker_{r_name}",
                        "enemy_kind_idx": ek_i,
                        "worker_feats": [round(float(v), 6) for v in wf],
                        "expected_logits": reference_worker_forward(bundle, ek_i, wf),
                    }
                )

    worker_v2_cases: list[dict[str, Any]] = []
    if "worker_policy_v2" in bundle:
        wp2 = bundle["worker_policy_v2"]
        wnet2 = WorkerPolicyV2Net()
        _load_linear(wnet2.fc1, wp2["fc1"])
        _load_linear(wnet2.fc2, wp2["fc2"])
        _load_linear(wnet2.out, wp2["out"])
        wnet2.eval()
        emb_cpu = torch.tensor(bundle["weights"]["unit_emb"], dtype=torch.float32)
        syn_wv2 = [
            (
                "worker_v2_offline_defend_12drone",
                unit_idx(104),
                [
                    0.0, 1.0, 0.0, 0.16, 0.64, 0.0, 0.66, 0.0, 1.0, 0.0, 0.0, 0.05,
                    0.12, -1.0, 0.0, 1.0, 0.0, 0.0, 0.17, 0.07, 0.0, 0.0, 1.0,
                    0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
                ],
            ),
            (
                "worker_v2_live_low_hp_escape",
                unit_idx(104),
                [
                    0.0, 1.0, 0.0, 0.12, 0.64, 0.0, 0.66, 0.0, 1.0, 0.0, 0.0, 0.05,
                    0.12, -1.0, 0.0, 1.0, 0.0, 0.0, 0.17, 0.07, 0.0, 0.0, 1.0,
                    1.0, 0.25, 0.0, 0.0, 0.67, 0.80, 0.0,
                ],
            ),
            (
                "worker_v2_live_scv_repair",
                unit_idx(73),
                [
                    1.0, 0.0, 0.0, 0.25, 0.0, 0.40, 0.55, 0.0, 0.0, 0.0, 0.0, 0.10,
                    0.12, -1.0, 0.0, 1.0, 0.0, 0.0, 0.25, 1.0, 0.0, 0.0, 1.0,
                    1.0, 0.90, 0.0, 1.0, 0.17, 0.70, 0.55,
                ],
            ),
            (
                "worker_v2_live_drone_vs_drone",
                unit_idx(104),
                [
                    0.0, 0.0, 1.0, 0.45, 0.677, 0.0, 0.621, 0.0, 1.0, 0.0, 0.0, 0.05,
                    1.0, 0.0, 0.0, 0.229, 1.0, 0.0, 0.667, -0.077, 0.0, 0.0, 0.0,
                    1.0, 1.0, 0.0, 1.0, 0.0, 1.0, 0.0,
                ],
            ),
        ]
        for wname, e_i, wf_list in syn_wv2:
            ref_w = reference_worker_v2_forward(bundle, e_i, wf_list)
            with torch.no_grad():
                pt_w = wnet2(
                    emb_cpu[e_i : e_i + 1],
                    torch.tensor([wf_list], dtype=torch.float32),
                )[0].numpy()
            w_diff = float(np.max(np.abs(np.asarray(ref_w) - pt_w)))
            max_diff = max(max_diff, w_diff)
            worker_v2_cases.append(
                {
                    "name": wname,
                    "enemy_kind_idx": e_i,
                    "worker_v2_feats": [round(float(v), 6) for v in wf_list],
                    "expected_logits": ref_w,
                }
            )
        if max_diff > 1e-4:
            raise RuntimeError(
                f"worker_policy_v2 PyTorch vs NumPy parity exceeded 1e-4: {max_diff}"
            )

    return {
        "schema": bundle["schema"],
        "name": bundle["name"],
        "stage": 2,
        "pytorch_numpy_max_abs_diff": max_diff,
        "unrounded_vs_json_max_abs_diff": unrounded_max_diff,
        "live_vs_offline_max_logit_delta": round(live_vs_offline_max_delta, 6),
        "combat_cases": cases,
        "worker_cases": worker_cases,
        "worker_v2_cases": worker_v2_cases,
    }


def save_live_cache(
    cache_path: Path,
    tensors: dict[str, torch.Tensor],
    summary: dict[str, Any],
) -> None:
    """Save verified train-only live tensors and summary for fast repeated Stage-2 runs."""
    cache_path.parent.mkdir(parents=True, exist_ok=True)
    np.savez_compressed(
        cache_path,
        **{k: v.cpu().numpy() for k, v in tensors.items()},
    )
    summary_path = cache_path.with_suffix(".summary.json")
    summary_path.write_text(json.dumps(summary, indent=2, allow_nan=False) + "\n")


def load_live_cache(
    cache_path: Path,
    config: Stage2Config,
) -> tuple[dict[str, torch.Tensor], dict[str, Any]]:
    """Load cached train-only live dataset and recompute AWR weights for config.awr_beta."""
    summary_path = cache_path.with_suffix(".summary.json")
    summary = json.loads(summary_path.read_bytes())
    audit = summary.get("leakage_audit") or {}
    if (
        audit.get("validation_origins_used") != 0
        or audit.get("test_origins_used") != 0
        or audit.get("reserved_origins_used") != 0
    ):
        raise ValueError(f"Refusing live cache with invalid leakage_audit: {audit}")
    raw = np.load(cache_path, allow_pickle=False)
    tensors = {k: torch.from_numpy(raw[k]) for k in raw.files}

    # Recompute awr_weight from stored raw advantages so different beta/max_weight sweeps reuse cache.
    adv_arr = tensors["advantage"].numpy().astype(np.float32)
    elig_mask = tensors["awr_eligible"].numpy() > 0.5
    act_arr = tensors["action_label"].numpy()
    adv_mu = float(adv_arr[elig_mask].mean())
    adv_sd = max(float(adv_arr[elig_mask].std()), 1e-4)
    adv_std = np.clip((adv_arr - adv_mu) / adv_sd, -config.adv_clip, config.adv_clip)
    raw_w = np.clip(
        np.exp(adv_std / max(config.awr_beta, 1e-3)),
        config.awr_min_weight,
        config.awr_max_weight,
    ).astype(np.float32)
    if config.apply_emission_ipw and not config.keep_unemitted_awr:
        ipw_vec = np.ones(len(act_arr), dtype=np.float32)
        for c in range(1, NUM_ACTIONS):
            n_all_c = int((act_arr == c).sum())
            n_elig_c = int(((act_arr == c) & elig_mask).sum())
            if n_all_c > 0 and n_elig_c > 0:
                ipw_vec[act_arr == c] = min(
                    config.ipw_max_factor, max(1.0, float(n_all_c) / float(n_elig_c))
                )
        raw_w = raw_w * ipw_vec
    if 0.0 < config.disadv_fort_weight_share < 0.8:
        fort_all_idxs = list(FORTIFIED_GROUND_DEFENSE_IDXS | FORTIFIED_AIR_DEFENSE_IDXS)
        af_np = tensors["actor_feats"].numpy()
        ek_np = tensors["enemy_kind_idx"].numpy()
        em_np = tensors["enemy_mask"].numpy() > 0.5
        has_fort = (np.isin(ek_np, fort_all_idxs) & em_np).any(axis=1)
        away_or_fort = (af_np[:, 25] > config.home_defense_dist_norm) | has_fort
        df_m = (
            away_or_fort
            & (
                (af_np[:, 18] < config.crushed_val_adv_thresh)
                | (has_fort & (af_np[:, 18] < config.fortified_attack_gate))
            )
            & (act_arr > 0)
            & elig_mask
        )
        other_act_m = (~df_m) & (act_arr > 0) & elig_mask
        if df_m.any() and other_act_m.any():
            df_sum = float(raw_w[df_m].sum())
            oth_sum = float(raw_w[other_act_m].sum())
            if df_sum > 1e-6 and oth_sum > 1e-6:
                cur_share = df_sum / (df_sum + oth_sum)
                if cur_share < config.disadv_fort_weight_share:
                    target_ratio = config.disadv_fort_weight_share / (
                        1.0 - config.disadv_fort_weight_share
                    )
                    boost = min(
                        config.disadv_fort_max_boost, (target_ratio * oth_sum) / df_sum
                    )
                    raw_w[df_m] *= boost
    if 0.0 < config.target_noop_weight_share < 1.0:
        noop_m = (act_arr == 0) & elig_mask
        act_m = (act_arr > 0) & elig_mask
        if noop_m.any() and act_m.any():
            n_sum = float(raw_w[noop_m].sum())
            a_sum = float(raw_w[act_m].sum())
            tot_s = n_sum + a_sum
            if n_sum > 1e-6 and a_sum > 1e-6:
                raw_w[noop_m] *= (config.target_noop_weight_share * tot_s) / n_sum
                raw_w[act_m] *= ((1.0 - config.target_noop_weight_share) * tot_s) / a_sum
    mean_elig_w = float(raw_w[elig_mask].mean())
    awr_w = np.where(elig_mask, raw_w / max(mean_elig_w, 1e-6), 0.0).astype(np.float32)
    tensors["awr_weight"] = torch.from_numpy(awr_w)
    summary = copy.deepcopy(summary)
    summary["noop_weight_share_after_ipw"] = round(
        float(awr_w[act_arr == 0].sum() / max(float(awr_w.sum()), 1e-6)), 4
    )
    summary["awr_weight_stats"] = {
        "min_eligible": round(float(awr_w[elig_mask].min()), 4),
        "median_eligible": round(float(np.median(awr_w[elig_mask])), 4),
        "p95_eligible": round(float(np.percentile(awr_w[elig_mask], 95)), 4),
        "max_eligible": round(float(awr_w[elig_mask].max()), 4),
    }
    return tensors, summary


def train_stage2(
    rollout_dirs: list[Path],
    out_dir: Path,
    *,
    base_model_path: Path = DEFAULT_BASE_MODEL,
    init_weights_path: Path | None = None,
    kl_anchor_path: Path | None = None,
    offline_data_dir: Path = DEFAULT_OFFLINE_DATA,
    splits_path: Path = DEFAULT_SPLITS,
    reserved_path: Path = RESERVED_PATH,
    live_cache_path: Path | None = None,
    worker_v2_rollout_dirs: list[Path] | None = None,
    worker_v2_data_dir: Path | None = None,
    allow_synthetic_worker_drills: bool = False,
    config: Stage2Config | None = None,
    device_str: str = "auto",
) -> dict[str, Any]:
    """Fine-tune pro-combat-v2 on live SC2 rollouts with KL anchor + offline BC.

    Supports multi-round warm-starting via separate `init_weights_path` (e.g. v2.2-balanced,
    preserving already-learned live weights) and `kl_anchor_path` (always Stage-1 v2.1 so KL
    and val LL drift never ratchet across rounds).
    """
    t0 = time.monotonic()
    cfg = config or Stage2Config()
    device = (
        torch.device("cuda" if torch.cuda.is_available() else "cpu")
        if device_str == "auto"
        else torch.device(device_str)
    )
    print(f"Stage-2 KL-AWR using device: {device}", flush=True)

    # 1. Load & verify live trajectories (hard train-only / non-RESERVED guard).
    if live_cache_path is not None and live_cache_path.is_file():
        live_data, live_summary = load_live_cache(live_cache_path, cfg)
        print(f"Loaded verified live cache: {live_cache_path}", flush=True)
    else:
        live_data, live_summary = build_live_dataset(
            rollout_dirs, splits_path=splits_path, reserved_path=reserved_path, config=cfg
        )
        if live_cache_path is not None:
            save_live_cache(live_cache_path, live_data, live_summary)
            print(f"Saved verified live cache: {live_cache_path}", flush=True)
    print(
        f"Loaded {live_summary['rows_total']:,} live rows "
        f"({live_summary['rows_awr_eligible']:,} AWR-eligible) from "
        f"{live_summary['leakage_audit']['duels_loaded']} duels / "
        f"{live_summary['leakage_audit']['unique_train_origins']} train origins",
        flush=True,
    )

    # 2. Load & verify offline Stage-1 train + validation sets.
    train_off, train_shas = load_combat_tensors(offline_data_dir / "train_combat.npz")
    val_off, val_shas = load_combat_tensors(offline_data_dir / "validation_combat.npz")
    offline_split_audit = verify_zero_leakage(
        set(train_shas), set(val_shas), splits_path, reserved_path
    )
    off_tr_align: dict[str, int] = {}
    off_va_align: dict[str, int] = {}
    if cfg.align_offline_static_defenses:
        train_off, off_tr_align = align_offline_static_defense_features(train_off)
        val_off, off_va_align = align_offline_static_defense_features(val_off)
        print(
            f"Aligned offline static defenses: train={off_tr_align}, val={off_va_align}",
            flush=True,
        )

    # 3. Load frozen KL anchor (Stage-1 v2.1) and trainable init weights (v2.1 or warm-start).
    anchor_path = kl_anchor_path or base_model_path
    init_path = init_weights_path or base_model_path
    anchor_bundle = load_bundle(anchor_path)
    anchor_sha256 = _sha256_file(anchor_path)
    init_bundle = anchor_bundle if init_path == anchor_path else load_bundle(init_path)
    init_sha256 = anchor_sha256 if init_path == anchor_path else _sha256_file(init_path)

    src_n_u = len(init_bundle["weights"]["unit_emb"])
    target_n_u = (
        max(src_n_u, UNIT_VOCAB_SIZE)
        if cfg.expand_units
        else max(src_n_u, len(anchor_bundle["weights"]["unit_emb"]))
    )
    max_live_u = int(
        max(
            int(live_data["actor_kind_idx"].max().item()),
            int(live_data["enemy_kind_idx"].max().item()),
            int(live_data["ally_kind_idx"].max().item()),
        )
    )
    if max_live_u >= target_n_u:
        target_n_u = max(target_n_u, UNIT_VOCAB_SIZE)

    anchor_net, _, base_cal = load_bundle_into_net(
        anchor_bundle, dropout=cfg.dropout, target_unit_vocab_size=target_n_u
    )
    anchor_net = anchor_net.to(device).eval()
    for p in anchor_net.parameters():
        p.requires_grad_(False)

    target_n_ab = NUM_ABILITIES if cfg.expand_abilities else None
    net, worker_net, _init_cal = load_bundle_into_net(
        init_bundle,
        dropout=cfg.dropout,
        target_num_abilities=target_n_ab,
        target_unit_vocab_size=target_n_u,
    )
    net = net.to(device)
    torch.manual_seed(cfg.seed)
    np.random.seed(cfg.seed)

    pre_norms = live_column_norms(net)
    warm_started_live = sum(pre_norms.values()) > 1e-8
    if warm_started_live:
        init_norms = pre_norms
    else:
        init_norms = unlock_live_columns(net, init_std=cfg.live_init_std, seed=cfg.seed)
    hooks = register_live_grad_hooks(net, cfg.live_lr_mult)
    frozen_unit_emb_prefix: torch.Tensor | None = None
    partial_freeze_unit_emb = cfg.freeze_unit_emb and (target_n_u > src_n_u)
    if cfg.freeze_unit_emb:
        if partial_freeze_unit_emb:
            # Keep legacy unit_emb[0..src_n_u] bit-for-bit identical (preserving worker_policy_v2
            # and worker_policy) while letting appended rows (e.g. PlanetaryFortress idx 86) learn.
            frozen_unit_emb_prefix = net.unit_emb.weight[:src_n_u].detach().clone()

            def _zero_legacy_unit_emb_grad(grad: torch.Tensor) -> torch.Tensor:
                out_g = grad.clone()
                out_g[:src_n_u].zero_()
                return out_g

            hooks.append(net.unit_emb.weight.register_hook(_zero_legacy_unit_emb_grad))
        else:
            net.unit_emb.weight.requires_grad_(False)

    # Measure exact Stage-1 anchor baseline on validation_combat.npz.
    base_val_act, base_val_mv, base_val_tgt, base_val_ab = predict_dataset(
        anchor_net, val_off, device
    )
    base_val_eval = evaluate_predictions(
        val_off, base_val_act, base_val_mv, base_val_tgt, base_val_ab, base_cal
    )
    base_val_ll = float(base_val_eval["overall_14"]["log_loss"])
    base_val_jsd = float(base_val_eval["overall_14"]["jsd_14_bits"])
    print(
        f"KL anchor ({anchor_sha256[:12]}) val: LL={base_val_ll:.5f} JSD={base_val_jsd:.5f} | "
        f"init ({init_sha256[:12]}, warm_live={warm_started_live}, norms={init_norms})",
        flush=True,
    )

    # Preload tensors onto GPU for fast epochs.
    live_gpu = (
        {k: v.to(device) for k, v in live_data.items()}
        if device.type == "cuda"
        else live_data
    )
    off_gpu = (
        {
            k: v.to(device)
            for k, v in train_off.items()
            if k not in ("game_idx", "tracker_lag")
        }
        if device.type == "cuda"
        else train_off
    )

    trainable_params = [p for p in net.parameters() if p.requires_grad]
    if partial_freeze_unit_emb:
        other_params = [p for p in trainable_params if p is not net.unit_emb.weight]
        opt = torch.optim.AdamW(
            [
                {"params": other_params, "weight_decay": cfg.weight_decay},
                {"params": [net.unit_emb.weight], "weight_decay": 0.0},
            ],
            lr=cfg.lr,
        )
    else:
        opt = torch.optim.AdamW(
            trainable_params, lr=cfg.lr, weight_decay=cfg.weight_decay
        )
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(
        opt, T_max=max(1, cfg.epochs), eta_min=cfg.lr * 0.1
    )

    n_live = len(live_data["action_label"])
    n_off = len(train_off["action_label"])
    idx_dev = device if device.type == "cuda" else torch.device("cpu")
    fort_lookup_dev = torch.zeros(target_n_u, dtype=torch.bool, device=device)
    for f_idx in FORTIFIED_GROUND_DEFENSE_IDXS | FORTIFIED_AIR_DEFENSE_IDXS:
        if 0 <= f_idx < target_n_u:
            fort_lookup_dev[f_idx] = True

    best_feasible_obj = float("inf")
    best_feasible_state: dict[str, torch.Tensor] | None = None
    best_feasible_epoch = 0
    best_fallback_viol = float("inf")
    best_fallback_state = copy.deepcopy(net.state_dict())
    best_fallback_epoch = 0
    history: list[dict[str, Any]] = []

    try:
        eff_off_bs = min(cfg.offline_batch_size, n_off)
        off_perm = torch.randperm(n_off, device=idx_dev)
        off_cursor = 0

        for epoch in range(1, cfg.epochs + 1):
            ep_t0 = time.monotonic()
            net.train()
            live_perm = torch.randperm(n_live, device=idx_dev)
            acc = defaultdict(float)
            steps = 0

            for l_batch in live_perm.split(cfg.batch_size):
                if off_cursor + eff_off_bs > n_off:
                    off_perm = torch.randperm(n_off, device=idx_dev)
                    off_cursor = 0
                o_batch = off_perm[off_cursor : off_cursor + eff_off_bs]
                off_cursor += eff_off_bs

                loss_awr, kl_live, parts = stage2_live_awr_loss(
                    net, anchor_net, live_gpu, l_batch, device, cfg
                )
                loss_bc, _ = _batch_loss(
                    net, off_gpu, o_batch, device, history_drop=cfg.history_drop
                )

                # Offline KL anchor on the same offline minibatch.
                o_race = off_gpu["race_idx"][o_batch].to(device, non_blocking=True)
                o_ak = off_gpu["actor_kind_idx"][o_batch].to(device, non_blocking=True)
                o_prev = off_gpu["prev_orders"][o_batch].to(device, non_blocking=True)
                o_af = off_gpu["actor_feats"][o_batch].to(device, non_blocking=True)
                o_ek = off_gpu["enemy_kind_idx"][o_batch].to(device, non_blocking=True)
                o_em = off_gpu["enemy_mask"][o_batch].to(device, non_blocking=True)
                o_ef = off_gpu["enemy_feats"][o_batch].to(device, non_blocking=True)
                o_fk = off_gpu["ally_kind_idx"][o_batch].to(device, non_blocking=True)
                o_fm = off_gpu["ally_mask"][o_batch].to(device, non_blocking=True)
                o_ff = off_gpu["ally_feats"][o_batch].to(device, non_blocking=True)
                o_act_p = net(o_race, o_ak, o_prev, o_af, o_ek, o_em, o_ef, o_fk, o_fm, o_ff)[0]
                with torch.no_grad():
                    o_act_q = anchor_net(
                        o_race, o_ak, o_prev, o_af, o_ek, o_em, o_ef, o_fk, o_fm, o_ff
                    )[0]
                kl_off_act = kl_categorical(o_act_p, o_act_q)
                kl_off_cast, kl_off_dt = kl_spell_and_target_guard(o_act_p, o_act_q, cfg)
                kl_off = (
                    kl_off_act
                    + cfg.cast_kl_mult * kl_off_cast
                    + cfg.dt_kl_mult * kl_off_dt
                )

                # v2.7c Pro Crushed/Fortified Active-13 Healthy-Live KL Anchor: prevents open-field
                # live_known/weapon_ready weights from overriding Stage-1 pro retreat discipline
                # on away-from-home crushed (val_adv < -0.45) or fortified-disadvantage states,
                # using active-13 KL ONLY (zero NoOp inflation) and never pulling home defenders.
                kl_disadv_live = o_act_p.new_zeros(())
                if cfg.disadv_live_kl_weight > 0.0:
                    o_has_fort = (
                        (o_em > 0.5) & fort_lookup_dev[o_ek.clamp(0, target_n_u - 1)]
                    ).any(dim=1)
                    o_away = o_af[:, 25] > cfg.home_defense_dist_norm
                    o_disadv = (o_away & (o_af[:, 18] < cfg.crushed_val_adv_thresh)) | (
                        o_has_fort & (o_af[:, 18] < -0.10)
                    )
                    if o_disadv.any():
                        nd = int(o_disadv.sum().item())
                        d_af = o_af[o_disadv].clone()
                        d_ef = o_ef[o_disadv].clone()
                        d_ff = o_ff[o_disadv].clone()
                        d_em = o_em[o_disadv]
                        d_fm = o_fm[o_disadv]
                        d_af[:, 37] = 1.0
                        d_af[:, 38] = 0.60 + 0.40 * torch.rand(nd, device=device)
                        d_af[:, 40] = (torch.rand(nd, device=device) < 0.75).to(d_af.dtype)
                        d_ef[:, :, 13] = d_em
                        d_ef[:, :, 14] = (
                            0.60 + 0.40 * torch.rand((nd, K_ENEMIES), device=device)
                        ) * d_em
                        d_ff[:, :, 8] = (
                            0.60 + 0.40 * torch.rand((nd, K_ALLIES), device=device)
                        ) * d_fm
                        d_act_p = net(
                            o_race[o_disadv],
                            o_ak[o_disadv],
                            o_prev[o_disadv],
                            d_af,
                            o_ek[o_disadv],
                            d_em,
                            d_ef,
                            o_fk[o_disadv],
                            d_fm,
                            d_ff,
                        )[0]
                        d_act_q = o_act_q[o_disadv]
                        kl_disadv_live = kl_categorical(d_act_p[:, 1:], d_act_q[:, 1:])

                kl_comb = cfg.kl_live_frac * kl_live + (1.0 - cfg.kl_live_frac) * kl_off
                loss = (
                    loss_awr
                    + cfg.bc_weight * loss_bc
                    + cfg.kl_weight * kl_comb
                    + cfg.disadv_live_kl_weight * kl_disadv_live
                )

                opt.zero_grad(set_to_none=True)
                loss.backward()
                torch.nn.utils.clip_grad_norm_(trainable_params, 2.0)
                opt.step()
                if frozen_unit_emb_prefix is not None:
                    with torch.no_grad():
                        net.unit_emb.weight[:src_n_u].copy_(frozen_unit_emb_prefix)

                acc["total"] += float(loss.detach())
                acc["awr"] += parts["awr"]
                acc["bc"] += float(loss_bc.detach())
                acc["kl_live"] += parts["kl_live_act_nats"]
                acc["kl_cast"] += parts["kl_live_cast_nats"]
                acc["kl_off"] += float(kl_off_act.detach())
                steps += 1

            sched.step()

            # Evaluate validation drift + live spell retention against Stage-1 anchor every epoch.
            v_act, v_mv, v_tgt, v_ab = predict_dataset(net, val_off, device)
            v_eval = evaluate_predictions(val_off, v_act, v_mv, v_tgt, v_ab, base_cal)
            v_ll = float(v_eval["overall_14"]["log_loss"])
            v_jsd = float(v_eval["overall_14"]["jsd_14_bits"])
            ll_drift_pct = 100.0 * (v_ll - base_val_ll) / max(base_val_ll, 1e-6)
            ep_spells = evaluate_spell_preservation(
                net, anchor_net, live_data, device, max_live_rows=8192
            )["live"]
            live_cast_ratio = float(ep_spells.get("live_cast_active13_ratio", 1.0))
            live_bio_stim_ratio = float(
                ep_spells.get("live_bio_cast_self_active13_ratio", 1.0)
            )
            live_min_arch_ratio = float(
                ep_spells.get("live_min_archetype_cast_ratio", 1.0)
            )
            has_bio_stim = int(ep_spells.get("live_bio_stim_rows", 0)) > 0
            spell_guard_ok = (
                (live_cast_ratio >= cfg.min_live_cast_ratio)
                and (
                    (not has_bio_stim)
                    or (live_bio_stim_ratio >= cfg.min_live_bio_stim_ratio)
                )
                and (live_min_arch_ratio >= cfg.min_live_archetype_cast_ratio)
            )
            feasible = (
                (v_jsd <= cfg.max_val_jsd)
                and (ll_drift_pct <= cfg.max_val_ll_drift_pct)
                and spell_guard_ok
            )

            mean_awr = acc["awr"] / max(1, steps)
            mean_kl_live = acc["kl_live"] / max(1, steps)
            sel_obj = mean_awr + cfg.kl_weight * mean_kl_live
            viol = (
                max(0.0, v_jsd - cfg.max_val_jsd) * 100.0
                + max(0.0, ll_drift_pct - cfg.max_val_ll_drift_pct)
                + max(0.0, cfg.min_live_cast_ratio - live_cast_ratio) * 10.0
                + max(0.0, cfg.min_live_archetype_cast_ratio - live_min_arch_ratio) * 10.0
                + (
                    max(0.0, cfg.min_live_bio_stim_ratio - live_bio_stim_ratio) * 10.0
                    if has_bio_stim
                    else 0.0
                )
            )
            if feasible and sel_obj < best_feasible_obj:
                best_feasible_obj = sel_obj
                best_feasible_epoch = epoch
                best_feasible_state = copy.deepcopy(net.state_dict())
            if viol < best_fallback_viol:
                best_fallback_viol = viol
                best_fallback_epoch = epoch
                best_fallback_state = copy.deepcopy(net.state_dict())

            rec = {
                "epoch": epoch,
                "loss_total": round(acc["total"] / max(1, steps), 5),
                "loss_awr": round(mean_awr, 5),
                "loss_bc": round(acc["bc"] / max(1, steps), 5),
                "kl_live_nats": round(mean_kl_live, 5),
                "kl_cast_nats": round(acc["kl_cast"] / max(1, steps), 5),
                "kl_off_nats": round(acc["kl_off"] / max(1, steps), 5),
                "val_ll_14": round(v_ll, 5),
                "val_ll_drift_pct": round(ll_drift_pct, 3),
                "val_jsd_14_bits": round(v_jsd, 5),
                "live_cast_a13_ratio": round(live_cast_ratio, 4),
                "live_bio_stim_a13_ratio": round(live_bio_stim_ratio, 4),
                "spell_guard_ok": spell_guard_ok,
                "val_guard_ok": feasible,
                "lr": round(sched.get_last_lr()[0], 6),
                "sec": round(time.monotonic() - ep_t0, 2),
            }
            history.append(rec)
            print(
                f"Epoch {epoch:2d}/{cfg.epochs} | awr={rec['loss_awr']:.4f} "
                f"bc={rec['loss_bc']:.4f} kl_live={rec['kl_live_nats']:.4f} "
                f"val_ll={rec['val_ll_14']:.5f} ({rec['val_ll_drift_pct']:+.2f}%) "
                f"val_jsd={rec['val_jsd_14_bits']:.5f} "
                f"cast_r={rec['live_cast_a13_ratio']:.2f} stim_r={rec['live_bio_stim_a13_ratio']:.2f} "
                f"ok={feasible} ({rec['sec']:.1f}s)",
                flush=True,
            )
    finally:
        for h in hooks:
            h.remove()

    if best_feasible_state is not None:
        net.load_state_dict(best_feasible_state)
        best_epoch = best_feasible_epoch
        val_guard_passed = True
    else:
        net.load_state_dict(best_fallback_state)
        best_epoch = best_fallback_epoch
        val_guard_passed = False

    # Final validation evaluation + calibration.
    val_act, val_mv, val_tgt, val_ab = predict_dataset(net, val_off, device)
    final_cal = (
        calibrate_on_validation(
            val_act,
            val_off["race_idx"].numpy(),
            val_off["action_label"].numpy(),
            val_off["prev_orders"].numpy(),
            val_off["weight"].numpy(),
        )
        if cfg.recalibrate_val
        else base_cal
    )
    final_val_eval = evaluate_predictions(
        val_off, val_act, val_mv, val_tgt, val_ab, final_cal
    )
    final_val_ll = float(final_val_eval["overall_14"]["log_loss"])
    final_val_jsd = float(final_val_eval["overall_14"]["jsd_14_bits"])
    final_ll_drift_pct = 100.0 * (final_val_ll - base_val_ll) / max(base_val_ll, 1e-6)

    # Counterfactual live-slot sensitivity probe + spell preservation audit.
    live_probes = probe_live_sensitivity(net, live_data, device, anchor_net=anchor_net)
    spell_preservation = evaluate_spell_preservation(
        net,
        anchor_net,
        live_data,
        device,
        val_off=val_off,
        val_act_logits=val_act,
        anchor_val_act_logits=base_val_act,
        val_cal=final_cal,
        anchor_cal=base_cal,
    )

    # Optional Stage-2 worker_policy_v2 live KL-AWR (if worker_v2 rollouts & data provided).
    worker_v2_net: WorkerPolicyV2Net | None = None
    worker_v2_report: dict[str, Any] | None = None
    worker_v2_raw = init_bundle.get("worker_policy_v2")
    if worker_v2_rollout_dirs and worker_v2_data_dir is not None and worker_v2_raw is not None:
        worker_v2_net, worker_v2_report = train_worker_v2_stage2(
            worker_v2_rollout_dirs,
            init_bundle,
            worker_v2_data_dir,
            device,
            splits_path=splits_path,
            reserved_path=reserved_path,
            allow_synthetic_worker_drills=allow_synthetic_worker_drills,
            seed=cfg.seed,
        )

    # Export bundle (live columns preserved!) + live-populated golden vectors.
    out_dir.mkdir(parents=True, exist_ok=True)
    bundle = export_stage2_bundle(
        net,
        final_cal,
        worker_net,
        worker_v2_net=worker_v2_net,
        spell_thresholds=init_bundle.get("spell_thresholds"),
        worker_v2_raw=worker_v2_raw,
    )
    model_path = out_dir / "pro_combat_v2.json"
    model_bytes = (
        json.dumps(bundle, separators=(",", ":"), allow_nan=False) + "\n"
    ).encode("utf-8")
    model_path.write_bytes(model_bytes)

    golden = build_stage2_golden_vectors(
        bundle,
        net,
        val_off,
        live_data=live_data,
        val_worker=offline_data_dir / "validation_worker.npz",
    )
    (out_dir / "golden_vectors.json").write_text(
        json.dumps(golden, indent=2, allow_nan=False) + "\n"
    )
    if golden.get("worker_v2_cases"):
        (out_dir / "worker_v2_golden_vectors.json").write_text(
            json.dumps(
                {
                    "worker_v2_cases": golden["worker_v2_cases"],
                    "max_abs_diff": golden["pytorch_numpy_max_abs_diff"],
                },
                indent=2,
                allow_nan=False,
            )
            + "\n"
        )

    report = {
        "schema": bundle["schema"],
        "name": bundle["name"],
        "stage": 2,
        "device": str(device),
        "elapsed_sec": round(time.monotonic() - t0, 2),
        "base_model_path": str(anchor_path),
        "base_model_sha256": anchor_sha256,
        "kl_anchor_path": str(anchor_path),
        "kl_anchor_sha256": anchor_sha256,
        "init_weights_path": str(init_path),
        "init_weights_sha256": init_sha256,
        "warm_started_live": warm_started_live,
        "model_size_bytes": len(model_bytes),
        "model_sha256": hashlib.sha256(model_bytes).hexdigest(),
        "unit_vocab_size": net.unit_emb.num_embeddings,
        "param_count": sum(p.numel() for p in net.parameters()),
        "best_epoch": best_epoch,
        "val_guard_passed": val_guard_passed,
        "config": asdict(cfg),
        "offline_split_audit": offline_split_audit,
        "offline_static_defense_alignment": {
            "train": off_tr_align,
            "val": off_va_align,
        },
        "live_dataset_summary": live_summary,
        "calibration": final_cal,
        "anchor_vs_stage2_validation": {
            "anchor_val_ll_14": round(base_val_ll, 5),
            "stage2_val_ll_14": round(final_val_ll, 5),
            "val_ll_drift_pct": round(final_ll_drift_pct, 3),
            "anchor_val_jsd_14_bits": round(base_val_jsd, 5),
            "stage2_val_jsd_14_bits": round(final_val_jsd, 5),
            "max_val_jsd_limit": cfg.max_val_jsd,
            "max_val_ll_drift_pct_limit": cfg.max_val_ll_drift_pct,
        },
        "live_sensitivity_probes": live_probes,
        "spell_preservation": spell_preservation,
        "worker_v2_stage2": worker_v2_report,
        "training_curve": history,
        "validation_metrics": final_val_eval,
        "golden_parity_max_abs_diff": golden["pytorch_numpy_max_abs_diff"],
        "golden_live_vs_offline_max_logit_delta": golden[
            "live_vs_offline_max_logit_delta"
        ],
    }
    (out_dir / "evaluation.json").write_text(
        json.dumps(report, indent=2, allow_nan=False) + "\n"
    )
    print(
        f"Saved Stage-2 {model_path} ({len(model_bytes) / 1024:.1f} KB, "
        f"sha={report['model_sha256'][:12]}) in {report['elapsed_sec']:.1f}s | "
        f"val_jsd={final_val_jsd:.5f} ll_drift={final_ll_drift_pct:+.2f}% "
        f"golden_diff={golden['pytorch_numpy_max_abs_diff']:.2e}",
        flush=True,
    )
    return report


def parse_worker_v2_traj_jsonl(
    path: Path, side: int
) -> tuple[list[dict[str, Any]], dict[str, int]]:
    """Parse kind=='worker_v2' live trajectory rows emitted by Rust pro_policy.rs."""
    records: list[dict[str, Any]] = []
    stats = {
        "lines_total": 0,
        "worker_v2_rows": 0,
        "non_worker_v2_skipped": 0,
        "malformed_skipped": 0,
    }
    if not path.is_file():
        return records, stats
    with path.open("r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            stats["lines_total"] += 1
            s = line.strip()
            if not s or '"worker_v2"' not in s:
                stats["non_worker_v2_skipped"] += 1
                continue
            try:
                rec = json.loads(s)
            except json.JSONDecodeError:
                stats["malformed_skipped"] += 1
                continue
            if rec.get("kind") != "worker_v2":
                stats["non_worker_v2_skipped"] += 1
                continue
            try:
                feats = np.asarray(rec["worker_v2_feats"], dtype=np.float32)
                act = int(rec["chosen_action"])
                e_idx = int(rec["enemy_idx"])
                race_i = _parse_race_idx(rec["race"])
            except (KeyError, TypeError, ValueError):
                stats["malformed_skipped"] += 1
                continue
            if (
                feats.shape != (WORKER_V2_FEAT_DIM,)
                or not np.all(np.isfinite(feats))
                or not (0 <= act < NUM_WORKER_V2_ACTIONS)
            ):
                stats["malformed_skipped"] += 1
                continue
            emitted_raw = rec.get("emitted")
            emitted = bool(emitted_raw) if emitted_raw is not None else (act > 0)
            records.append(
                {
                    "side": side,
                    "tick": int(rec.get("tick", 0)),
                    "unit_tag": int(rec.get("unit_tag", 0)),
                    "tag32": int(rec.get("unit_tag", 0)) & TAG32_MASK,
                    "unit_kind": int(rec.get("unit_kind", 0)),
                    "race_idx": race_i,
                    "enemy_idx": e_idx,
                    "feats": feats,
                    "chosen_action": act,
                    "emitted": emitted,
                    "hp": float(rec.get("hp", 0.0)),
                    "shield": float(rec.get("shield", 0.0)),
                    "x": float(rec.get("x", 0.0)),
                    "y": float(rec.get("y", 0.0)),
                    "nearest_enemy_dist": float(rec.get("nearest_enemy_dist", 0.0)),
                }
            )
            stats["worker_v2_rows"] += 1
    return records, stats


def discover_worker_v2_duels(
    rollout_dirs: list[Path],
    splits: dict[str, str],
    reserved: set[str],
    *,
    allow_synthetic: bool = False,
) -> list[dict[str, Any]]:
    """Discover duels containing worker_v2 logs with strict zero-test/val/RESERVED leakage."""
    duel_dirs: list[tuple[str, Path]] = []
    seen_dirs: set[Path] = set()
    for root in rollout_dirs:
        if not root.exists():
            raise FileNotFoundError(f"worker_v2 rollout dir not found: {root}")
        candidates = (
            [root]
            if (root / "p1_pro_traj.jsonl").is_file() or (root / "p2_pro_traj.jsonl").is_file()
            else sorted(p for p in root.iterdir() if p.is_dir())
        )
        for cand in candidates:
            if (
                not (cand / "p1_pro_traj.jsonl").is_file()
                and not (cand / "p2_pro_traj.jsonl").is_file()
            ):
                continue
            resolved = cand.resolve()
            if resolved in seen_dirs:
                continue
            seen_dirs.add(resolved)
            duel_dirs.append((root.name, cand))

    duels: list[dict[str, Any]] = []
    for arm, ddir in duel_dirs:
        case_path = ddir / "case.json"
        if not case_path.is_file():
            continue
        case_doc = json.loads(case_path.read_bytes())
        scenarios = case_doc.get("scenarios") or []
        if not scenarios:
            continue
        sc = scenarios[0]
        origin = sc.get("origin_match_id")
        if origin:
            validate_duel_origin(str(origin), splits, reserved, str(ddir))
        elif not allow_synthetic:
            raise ValueError(
                f"Leakage guard: {ddir} has no origin_match_id (pass --allow-synthetic-worker-drills)"
            )
        for sec in sc.get("secondary_origin_match_ids") or []:
            if sec:
                validate_duel_origin(str(sec), splits, reserved, f"{ddir} secondary")
        arena = (
            json.loads((ddir / "arena.json").read_bytes())
            if (ddir / "arena.json").is_file()
            else None
        )
        duels.append(
            {
                "arm": arm,
                "dir": ddir,
                "scenario_id": str(sc.get("id", ddir.name)),
                "origin_match_id": str(origin or "synthetic-worker-rush"),
                "arena": arena,
            }
        )
    return duels


def build_live_worker_v2_dataset(
    rollout_dirs: list[Path],
    splits_path: Path = DEFAULT_SPLITS,
    reserved_path: Path = RESERVED_PATH,
    *,
    allow_synthetic: bool = False,
    awr_beta: float = 1.0,
) -> tuple[dict[str, torch.Tensor], dict[str, Any]]:
    """Build Stage-2 live worker_policy_v2 dataset with per-worker survival/focus/repair credits."""
    splits, reserved, split_meta = load_split_guard(splits_path, reserved_path)
    duels = discover_worker_v2_duels(
        rollout_dirs, splits, reserved, allow_synthetic=allow_synthetic
    )
    all_rows: list[dict[str, Any]] = []
    adv_list: list[float] = []
    elig_list: list[float] = []

    for duel in duels:
        arena = duel["arena"] or {}
        start_loop = int(arena.get("start_loop") or 0)
        outcomes = _load_duel_outcomes(duel["dir"], start_loop=start_loop)
        deaths = outcomes["deaths"]
        results = arena.get("results") or []
        winner = str(results[0].get("winner", "")) if results else ""
        p1_tag = str(results[0].get("p1_tag", "")) if results else ""
        p2_tag = str(results[0].get("p2_tag", "")) if results else ""

        for side in (1, 2):
            fp = duel["dir"] / f"p{side}_pro_traj.jsonl"
            rows, _ = parse_worker_v2_traj_jsonl(fp, side=side)
            if not rows:
                continue
            own_tag = p1_tag if side == 1 else p2_tag
            opp_tag = p2_tag if side == 1 else p1_tag
            ep_bonus = (
                0.60 if (winner and winner == own_tag)
                else (-0.60 if (winner and winner == opp_tag) else 0.0)
            )
            opp_w_deaths = [
                (int(d["loop"]), float(d["x"]), float(d["y"]))
                for d in deaths.values()
                if d["owner"] == (3 - side) and d["unit_id"] in WORKER_UNIT_IDS
            ]
            for r in rows:
                f = r["feats"]
                act = r["chosen_action"]
                tick = r["tick"]
                d_self = deaths.get(r["tag32"])
                d_loop = int(d_self["loop"]) if d_self is not None else None
                died_soon = d_loop is not None and tick <= d_loop <= tick + 32
                survived_soon = d_loop is None or d_loop > tick + 32

                hp_f = float(f[24]) if float(f[23]) > 0.5 else 1.0
                weap_ready = float(f[26]) >= 0.5 if float(f[23]) > 0.5 else False
                melee_sur = float(f[27]) if float(f[23]) > 0.5 else 0.0
                min_e_hp = float(f[28]) if float(f[23]) > 0.5 else 1.0
                dmg_struct = float(f[29]) if float(f[23]) > 0.5 else 0.0

                cr = ep_bonus
                # (1) Low-HP escape vs suicidal dive
                if hp_f <= 0.35:
                    if act in (1, 5):
                        cr += 0.85 if survived_soon else -0.20
                    elif act in (3, 4) and died_soon:
                        cr -= 0.75
                # (2) Weapon-ready focus-finish on wounded reachable worker
                if weap_ready and min_e_hp <= 0.55 and hp_f > 0.30:
                    if act == 3:
                        kill_near = any(
                            tick <= dl <= tick + 24 and math.hypot(dx - r["x"], dy - r["y"]) <= 4.0
                            for dl, dx, dy in opp_w_deaths
                        )
                        cr += 0.95 if kill_near else 0.45
                    elif act in (0, 5):
                        cr -= 0.40
                # (3) Surround stack-drill or mineral-walk escape under >=3 melee threats
                if melee_sur >= 0.45 and act in (1, 2):
                    cr += 0.50 if survived_soon else 0.10
                # (4) Terran SCV repair near damaged friendly structure
                if r["race_idx"] == 0 and dmg_struct >= 0.15:
                    if act == 6:
                        cr += 1.00
                    elif act in (0, 5):
                        cr -= 0.45
                # (5) Healthy workers in mass worker-vs-worker brawls must fight, never flee at full HP
                if float(f[4]) >= 0.34 and float(f[6]) >= 0.34 and hp_f >= 0.65:
                    if act == 5:
                        cr -= 1.25
                    elif act in (3, 4):
                        cr += 0.35

                all_rows.append(r)
                adv_list.append(cr)
                elig_list.append(1.0 if (act == 0 or r["emitted"]) else 0.0)

    n = len(all_rows)
    if n == 0:
        raise ValueError("No kind=='worker_v2' rows found in worker_v2_rollout_dirs")
    adv_arr = np.asarray(adv_list, dtype=np.float32)
    elig_arr = np.asarray(elig_list, dtype=np.float32)
    elig_mask = elig_arr > 0.5
    if not elig_mask.any():
        elig_arr[:] = 1.0
        elig_mask = elig_arr > 0.5
    mu = float(adv_arr[elig_mask].mean())
    sd = max(float(adv_arr[elig_mask].std()), 1e-4)
    adv_std = np.clip((adv_arr - mu) / sd, -4.0, 4.0)
    raw_w = np.clip(np.exp(adv_std / max(awr_beta, 1e-3)), 0.05, 8.0).astype(np.float32)
    awr_w = np.where(elig_mask, raw_w / max(float(raw_w[elig_mask].mean()), 1e-6), 0.0).astype(
        np.float32
    )
    tensors = {
        "race_idx": torch.tensor([r["race_idx"] for r in all_rows], dtype=torch.int64),
        "enemy_kind_idx": torch.tensor([r["enemy_idx"] for r in all_rows], dtype=torch.int64),
        "worker_v2_feats": torch.from_numpy(
            np.stack([r["feats"] for r in all_rows], axis=0).astype(np.float32)
        ),
        "worker_v2_label": torch.tensor([r["chosen_action"] for r in all_rows], dtype=torch.int64),
        "awr_weight": torch.from_numpy(awr_w),
    }
    summary = {
        "leakage_audit": {**split_meta, "duels_loaded": len(duels), "allow_synthetic": allow_synthetic},
        "rows_total": n,
        "rows_eligible": int(elig_mask.sum()),
        "action_counts": {
            WORKER_V2_ACTIONS[c]: int((tensors["worker_v2_label"] == c).sum().item())
            for c in range(NUM_WORKER_V2_ACTIONS)
        },
    }
    return tensors, summary


def train_worker_v2_stage2(
    rollout_dirs: list[Path],
    base_bundle: dict[str, Any],
    worker_v2_data_dir: Path,
    device: torch.device,
    *,
    splits_path: Path = DEFAULT_SPLITS,
    reserved_path: Path = RESERVED_PATH,
    allow_synthetic_worker_drills: bool = False,
    epochs: int = 16,
    lr: float = 8e-4,
    bc_weight: float = 1.0,
    kl_weight: float = 0.25,
    race_swap_prob: float = 1.0,
    seed: int = 2026,
) -> tuple[WorkerPolicyV2Net, dict[str, Any]]:
    """Unlock live slots [23..29] of worker_policy_v2 via live KL-AWR + Stage-1 BC."""
    if "worker_policy_v2" not in base_bundle:
        raise ValueError("base_bundle missing Stage-1 worker_policy_v2 weights")
    live_data, live_summary = build_live_worker_v2_dataset(
        rollout_dirs,
        splits_path=splits_path,
        reserved_path=reserved_path,
        allow_synthetic=allow_synthetic_worker_drills,
    )
    tr_off = np.load(worker_v2_data_dir / "train_worker_v2.npz", allow_pickle=False)
    va_off = np.load(worker_v2_data_dir / "validation_worker_v2.npz", allow_pickle=False)
    emb_table = torch.tensor(base_bundle["weights"]["unit_emb"], dtype=torch.float32, device=device)

    wp2_raw = base_bundle["worker_policy_v2"]
    anchor = WorkerPolicyV2Net().to(device)
    _load_linear(anchor.fc1, wp2_raw["fc1"])
    _load_linear(anchor.fc2, wp2_raw["fc2"])
    _load_linear(anchor.out, wp2_raw["out"])
    anchor.eval()
    for p in anchor.parameters():
        p.requires_grad_(False)

    net = copy.deepcopy(anchor).to(device)
    for p in net.parameters():
        p.requires_grad_(True)

    torch.manual_seed(seed)
    with torch.no_grad():
        live_norm = sum(
            float(net.fc1.weight[:, UNIT_EMB_DIM + col].norm().item())
            for col in WORKER_V2_LIVE_COLS
        )
        if live_norm <= 1e-8:
            gen = torch.Generator(device=device).manual_seed(seed)
            for col in WORKER_V2_LIVE_COLS:
                net.fc1.weight[:, UNIT_EMB_DIM + col].normal_(0.0, 0.01, generator=gen)

    # Boost live-column gradients 4x so [23..29] learn clean HP/cd/surround/repair reflexes.
    live_mask = torch.ones_like(net.fc1.weight)
    for col in WORKER_V2_LIVE_COLS:
        live_mask[:, UNIT_EMB_DIM + col] = 4.0
    hook = net.fc1.weight.register_hook(lambda g: g * live_mask)

    l_e = live_data["enemy_kind_idx"].to(device)
    l_x = live_data["worker_v2_feats"].to(device)
    l_y = live_data["worker_v2_label"].to(device)
    l_w = live_data["awr_weight"].to(device)
    l_wvw_t = (l_x[:, 4] >= 0.34) & (l_x[:, 6] >= 0.34)

    o_e = torch.from_numpy(tr_off["enemy_kind_idx"].astype(np.int64)).to(device)
    o_x = torch.from_numpy(tr_off["worker_v2_feats"].astype(np.float32)).to(device)
    o_y = torch.from_numpy(tr_off["worker_v2_label"].astype(np.int64)).to(device)
    o_w_adj = tr_off["weight"].astype(np.float32).copy()
    o_wvw = tr_off["is_mass_wvw"].astype(np.bool_)
    o_w_adj[o_wvw] *= 1.5
    o_w_adj[tr_off["worker_v2_label"] == 2] *= 5.0
    o_w_adj[tr_off["worker_v2_label"] == 4] *= 1.5
    o_w_adj[tr_off["worker_v2_label"] == 6] *= 3.0
    o_w = torch.from_numpy(o_w_adj).to(device)
    o_wvw_t = torch.from_numpy(o_wvw).to(device)

    v_e = torch.from_numpy(va_off["enemy_kind_idx"].astype(np.int64)).to(device)
    v_x = torch.from_numpy(va_off["worker_v2_feats"].astype(np.float32)).to(device)
    v_y = torch.from_numpy(va_off["worker_v2_label"].astype(np.int64)).to(device)
    v_w = torch.from_numpy(va_off["weight"].astype(np.float32)).to(device)

    opt = torch.optim.AdamW(net.parameters(), lr=lr, weight_decay=1e-2)
    n_live = len(l_y)
    n_off = len(o_y)
    bs = min(512, max(32, n_live))
    obs = min(1024, max(32, n_off))
    try:
        for _ in range(epochs):
            net.train()
            l_perm = torch.randperm(n_live, device=device)
            o_perm = torch.randperm(n_off, device=device)
            oc = 0
            for lb in l_perm.split(bs):
                if oc + obs > n_off:
                    o_perm = torch.randperm(n_off, device=device)
                    oc = 0
                ob = o_perm[oc : oc + obs]
                oc += obs

                bx_l, be_l = augment_worker_v2_race_swap(
                    l_x[lb], l_e[lb], l_y[lb], l_wvw_t[lb], prob=race_swap_prob
                )
                u_ldrop = torch.rand(len(lb), device=device)
                bx_l[u_ldrop < 0.50, 20:23] = 0.0
                lg_l = net(emb_table[be_l], bx_l)
                with torch.no_grad():
                    ref_l = anchor(emb_table[be_l], bx_l)
                lw_s = l_w[lb].sum().clamp_min(1e-6)
                loss_awr = (
                    F.cross_entropy(lg_l, l_y[lb], reduction="none") * l_w[lb]
                ).sum() / lw_s
                kl_l = kl_categorical(lg_l, ref_l)

                bx_o = o_x[ob].clone()
                u_drop = torch.rand(len(ob), device=device)
                bx_o[u_drop < 0.60, 20:23] = 0.0
                cold_pull = (
                    (u_drop >= 0.60)
                    & (u_drop < 0.90)
                    & o_wvw_t[ob]
                    & (bx_o[:, 12] < 0.45)
                    & (o_y[ob] != 0)
                )
                if cold_pull.any():
                    bx_o[cold_pull, 20] = 1.0
                    bx_o[cold_pull, 21:23] = 0.0
                bx_o, be_o = augment_worker_v2_race_swap(
                    bx_o, o_e[ob], o_y[ob], o_wvw_t[ob], prob=race_swap_prob
                )
                lg_o = net(emb_table[be_o], bx_o)
                with torch.no_grad():
                    ref_o = anchor(emb_table[be_o], bx_o)
                ow_s = o_w[ob].sum().clamp_min(1e-6)
                loss_bc = (
                    F.cross_entropy(lg_o, o_y[ob], reduction="none") * o_w[ob]
                ).sum() / ow_s
                kl_o = kl_categorical(lg_o, ref_o)

                loss = loss_awr + bc_weight * loss_bc + kl_weight * (0.7 * kl_l + 0.3 * kl_o)
                opt.zero_grad()
                loss.backward()
                torch.nn.utils.clip_grad_norm_(net.parameters(), 2.0)
                opt.step()
    finally:
        hook.remove()

    net.eval()
    with torch.no_grad():
        va_lg = net(emb_table[v_e], v_x)
        anc_lg = anchor(emb_table[v_e], v_x)
        vw_s = v_w.sum().clamp_min(1e-6)
        va_ll = float((F.cross_entropy(va_lg, v_y, reduction="none") * v_w).sum() / vw_s)
        anc_ll = float((F.cross_entropy(anc_lg, v_y, reduction="none") * v_w).sum() / vw_s)
        va_acc = float(((va_lg.argmax(dim=1) == v_y).float() * v_w).sum() / vw_s)

        # Counterfactual live-slot probes: low-HP escape delta & low-HP focus delta
        x_hi = l_x[: min(2048, n_live)].clone()
        x_lo = x_hi.clone()
        e_pr = l_e[: min(2048, n_live)]
        x_hi[:, 23] = 1.0
        x_lo[:, 23] = 1.0
        x_hi[:, 24] = 0.95
        x_lo[:, 24] = 0.20
        p_hi = net(emb_table[e_pr], x_hi).softmax(dim=-1)
        p_lo = net(emb_table[e_pr], x_lo).softmax(dim=-1)
        low_hp_escape_delta = float(
            ((p_lo[:, 1] + p_lo[:, 5]) - (p_hi[:, 1] + p_hi[:, 5])).mean().item()
        )

        x_nf = x_hi.clone()
        x_fo = x_hi.clone()
        x_nf[:, 26] = 0.0
        x_nf[:, 28] = 0.95
        x_fo[:, 26] = 1.0
        x_fo[:, 28] = 0.25
        focus_delta = float(
            (
                net(emb_table[e_pr], x_fo).softmax(dim=-1)[:, 3]
                - net(emb_table[e_pr], x_nf).softmax(dim=-1)[:, 3]
            )
            .mean()
            .item()
        )

    report = {
        "live_summary": live_summary,
        "anchor_val_ll": round(anc_ll, 4),
        "stage2_val_ll": round(va_ll, 4),
        "val_accuracy": round(va_acc, 4),
        "low_hp_escape_delta": round(low_hp_escape_delta, 5),
        "low_hp_focus_delta": round(focus_delta, 5),
        "behavioral_probes": probe_worker_v2_behaviors(net, emb_table, device),
    }
    return net, report


def refresh_worker_v2_stage2_bundle(
    base_model_path: Path,
    worker_v2_data_dir: Path,
    worker_v2_rollout_dirs: list[Path],
    out_dir: Path,
    *,
    offline_data_dir: Path = DEFAULT_OFFLINE_DATA,
    splits_path: Path = DEFAULT_SPLITS,
    reserved_path: Path = RESERVED_PATH,
    allow_synthetic_worker_drills: bool = False,
    stage1_epochs: int = 26,
    stage2_epochs: int = 16,
    race_swap_prob: float = 1.0,
    seed: int = 2026,
    device_str: str = "auto",
) -> dict[str, Any]:
    """Refresh ONLY worker_policy_v2 (Stage-1 race-symmetric anchor -> Stage-2 live KL-AWR).

    Preserves base_model's combat weights, ability head, calibration, spell_thresholds, and
    legacy worker_policy bit-for-bit while exporting full golden_vectors.json +
    worker_v2_golden_vectors.json verified to <1e-4 PyTorch==NumPy parity.
    """
    t0 = time.monotonic()
    device = (
        torch.device("cuda" if torch.cuda.is_available() else "cpu")
        if device_str == "auto"
        else torch.device(device_str)
    )
    base_bundle = load_bundle(base_model_path)
    base_sha256 = _sha256_file(base_model_path)
    unit_emb = torch.tensor(base_bundle["weights"]["unit_emb"], dtype=torch.float32)

    # 1. Train unbiased race-symmetric Stage-1 worker_policy_v2 anchor on frozen unit_emb.
    s1_wnet, s1_report = train_worker_policy_v2(
        worker_v2_data_dir,
        unit_emb,
        device,
        epochs=stage1_epochs,
        race_swap_prob=race_swap_prob,
        seed=seed,
    )
    if s1_wnet is None:
        raise RuntimeError(f"Stage-1 worker_policy_v2 training failed: {s1_report}")

    anchor_bundle = copy.deepcopy(base_bundle)
    anchor_bundle["worker_v2_actions"] = list(WORKER_V2_ACTIONS)
    anchor_bundle["worker_v2_feat_dim"] = WORKER_V2_FEAT_DIM
    anchor_bundle["worker_v2_live_cols"] = list(WORKER_V2_LIVE_COLS)
    anchor_bundle["worker_policy_v2"] = {
        "fc1": _export_linear(s1_wnet.fc1),
        "fc2": _export_linear(s1_wnet.fc2),
        "out": _export_linear(s1_wnet.out),
    }

    # 2. Unlock live slots [23..29] via Stage-2 live KL-AWR anchored to symmetric Stage-1.
    s2_wnet, s2_report = train_worker_v2_stage2(
        worker_v2_rollout_dirs,
        anchor_bundle,
        worker_v2_data_dir,
        device,
        splits_path=splits_path,
        reserved_path=reserved_path,
        allow_synthetic_worker_drills=allow_synthetic_worker_drills,
        epochs=stage2_epochs,
        race_swap_prob=race_swap_prob,
        seed=seed,
    )

    # 3. Splice refreshed Stage-2 worker_policy_v2 into base_bundle without touching combat weights!
    out_bundle = copy.deepcopy(base_bundle)
    out_bundle["worker_v2_actions"] = list(WORKER_V2_ACTIONS)
    out_bundle["worker_v2_feat_dim"] = WORKER_V2_FEAT_DIM
    out_bundle["worker_v2_live_cols"] = list(WORKER_V2_LIVE_COLS)
    out_bundle["worker_policy_v2"] = {
        "fc1": _export_linear(s2_wnet.fc1),
        "fc2": _export_linear(s2_wnet.fc2),
        "out": _export_linear(s2_wnet.out),
    }
    validate_bundle(out_bundle)

    out_dir.mkdir(parents=True, exist_ok=True)
    model_path = out_dir / "pro_combat_v2.json"
    model_bytes = (
        json.dumps(out_bundle, separators=(",", ":"), allow_nan=False) + "\n"
    ).encode("utf-8")
    model_path.write_bytes(model_bytes)

    # 4. Build full golden_vectors.json (combat + worker + worker_v2) + worker_v2_golden_vectors.json.
    reloaded = load_bundle(model_path)
    net, _, _ = load_bundle_into_net(reloaded, dropout=0.0)
    val_off, _ = load_combat_tensors(offline_data_dir / "validation_combat.npz")
    golden = build_stage2_golden_vectors(
        reloaded,
        net,
        val_off,
        live_data=None,
        val_worker=offline_data_dir / "validation_worker.npz",
    )
    (out_dir / "golden_vectors.json").write_text(
        json.dumps(golden, indent=2, allow_nan=False) + "\n"
    )
    if golden.get("worker_v2_cases"):
        (out_dir / "worker_v2_golden_vectors.json").write_text(
            json.dumps(
                {
                    "worker_v2_cases": golden["worker_v2_cases"],
                    "max_abs_diff": golden["pytorch_numpy_max_abs_diff"],
                },
                indent=2,
                allow_nan=False,
            )
            + "\n"
        )

    # Also write dedicated worker_v2_golden_vectors.json covering real val + live Drone-vs-Drone.
    wnet_cpu = WorkerPolicyV2Net()
    with torch.no_grad():
        for name, mod in (("fc1", wnet_cpu.fc1), ("fc2", wnet_cpu.fc2), ("out", wnet_cpu.out)):
            mod.weight.copy_(
                torch.tensor(reloaded["worker_policy_v2"][name]["w"], dtype=torch.float32)
            )
            mod.bias.copy_(
                torch.tensor(reloaded["worker_policy_v2"][name]["b"], dtype=torch.float32)
            )
    wnet_cpu.eval()
    emb_cpu = torch.tensor(reloaded["weights"]["unit_emb"], dtype=torch.float32)
    va = np.load(worker_v2_data_dir / "validation_worker_v2.npz", allow_pickle=False)
    wv2_cases = []
    wv2_max_diff = 0.0
    for r_i, r_nm in enumerate(RACES):
        m = np.flatnonzero(va["race_idx"] == r_i)
        if len(m) == 0:
            continue
        idx = int(m[0])
        e_i = int(va["enemy_kind_idx"][idx])
        wf = va["worker_v2_feats"][idx].copy()
        if r_i == 1:
            wf[23:30] = [1.0, 0.40, 0.25, 1.0, 0.50, 0.35, 0.0]
        ref = reference_worker_v2_forward(reloaded, e_i, wf)
        with torch.no_grad():
            pt = wnet_cpu(
                emb_cpu[e_i : e_i + 1], torch.from_numpy(wf).unsqueeze(0)
            )[0].numpy()
        wv2_max_diff = max(wv2_max_diff, float(np.max(np.abs(np.asarray(ref) - pt))))
        wv2_cases.append(
            {
                "name": f"worker_v2_{r_nm}",
                "enemy_kind_idx": e_i,
                "worker_v2_feats": [round(float(v), 6) for v in wf.tolist()],
                "expected_logits": ref,
            }
        )
    if wv2_max_diff > 1e-4:
        raise RuntimeError(f"worker_v2_golden_vectors parity exceeded 1e-4: {wv2_max_diff}")
    (out_dir / "worker_v2_golden_vectors.json").write_text(
        json.dumps({"worker_v2_cases": wv2_cases, "max_abs_diff": wv2_max_diff}, indent=2) + "\n"
    )

    report = {
        "schema": out_bundle["schema"],
        "name": out_bundle["name"],
        "stage": 2,
        "mode": "worker_v2_only_refresh",
        "device": str(device),
        "elapsed_sec": round(time.monotonic() - t0, 2),
        "base_model_path": str(base_model_path),
        "base_model_sha256": base_sha256,
        "combat_weights_preserved": True,
        "race_swap_prob": race_swap_prob,
        "model_size_bytes": len(model_bytes),
        "model_sha256": hashlib.sha256(model_bytes).hexdigest(),
        "worker_v2_stage1_anchor": s1_report,
        "worker_v2_stage2": s2_report,
        "golden_parity_max_abs_diff": max(golden["pytorch_numpy_max_abs_diff"], wv2_max_diff),
    }
    (out_dir / "evaluation.json").write_text(
        json.dumps(report, indent=2, allow_nan=False) + "\n"
    )
    print(
        f"Saved worker-v2 refreshed {model_path} ({len(model_bytes) / 1024:.1f} KB, "
        f"sha={report['model_sha256'][:12]}) in {report['elapsed_sec']:.1f}s | "
        f"golden_diff={report['golden_parity_max_abs_diff']:.2e}",
        flush=True,
    )
    return report


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--rollout-dirs",
        type=Path,
        nargs="+",
        required=False,
        default=None,
        help="One or more rollout arm dirs or individual duel dirs containing *_pro_traj.jsonl",
    )
    parser.add_argument("--out-dir", type=Path, required=True)
    parser.add_argument("--base-model", type=Path, default=DEFAULT_BASE_MODEL)
    parser.add_argument(
        "--init-weights",
        type=Path,
        default=None,
        help="Optional warm-start model path (defaults to --base-model); preserves existing live weights",
    )
    parser.add_argument(
        "--kl-anchor",
        type=Path,
        default=None,
        help="Optional frozen KL/val-drift anchor model path (defaults to --base-model)",
    )
    parser.add_argument("--offline-data", type=Path, default=DEFAULT_OFFLINE_DATA)
    parser.add_argument("--splits", type=Path, default=DEFAULT_SPLITS)
    parser.add_argument("--reserved", type=Path, default=RESERVED_PATH)
    parser.add_argument(
        "--live-cache",
        type=Path,
        default=None,
        help="Optional .npz cache path (saves if missing, reuses with beta recompute if present)",
    )
    parser.add_argument("--epochs", type=int, default=12)
    parser.add_argument("--batch-size", type=int, default=1024)
    parser.add_argument("--offline-batch-size", type=int, default=2048)
    parser.add_argument("--lr", type=float, default=3e-4)
    parser.add_argument("--live-lr-mult", type=float, default=4.0)
    parser.add_argument("--awr-beta", type=float, default=1.0)
    parser.add_argument("--awr-max-weight", type=float, default=10.0)
    parser.add_argument("--bc-weight", type=float, default=1.0)
    parser.add_argument("--kl-weight", type=float, default=0.25)
    parser.add_argument("--cast-kl-mult", type=float, default=4.0)
    parser.add_argument("--dt-kl-mult", type=float, default=1.5)
    parser.add_argument("--ipw-max-factor", type=float, default=2.5)
    parser.add_argument("--live-init-std", type=float, default=0.01)
    parser.add_argument("--max-val-jsd", type=float, default=0.005)
    parser.add_argument("--max-val-ll-drift-pct", type=float, default=1.5)
    parser.add_argument("--min-live-cast-ratio", type=float, default=0.70)
    parser.add_argument("--min-live-bio-stim-ratio", type=float, default=0.65)
    parser.add_argument("--min-live-archetype-cast-ratio", type=float, default=0.70)
    parser.add_argument("--expand-abilities", action="store_true")
    parser.add_argument("--expand-units", action="store_true")
    parser.add_argument("--no-align-offline-static-defenses", action="store_true")
    parser.add_argument("--train-worker-v2", action="store_true")
    parser.add_argument(
        "--worker-v2-only",
        action="store_true",
        help="Refresh ONLY worker_policy_v2 (Stage-1 symmetric anchor -> Stage-2 live KL-AWR), preserving base combat weights",
    )
    parser.add_argument("--worker-v2-data", type=Path, default=None)
    parser.add_argument("--worker-v2-rollout-dirs", type=Path, nargs="*", default=None)
    parser.add_argument("--allow-synthetic-worker-drills", action="store_true")
    parser.add_argument("--race-swap-prob", type=float, default=1.0)
    parser.add_argument("--unfreeze-unit-emb", action="store_true")
    parser.add_argument("--keep-v21-calibration", action="store_true")
    parser.add_argument("--keep-unemitted-awr", action="store_true")
    parser.add_argument("--noop-weight-share", type=float, default=0.35)
    parser.add_argument("--disadv-fort-weight-share", type=float, default=0.08)
    parser.add_argument("--disadv-live-kl-weight", type=float, default=0.22)
    parser.add_argument("--seed", type=int, default=2026)
    parser.add_argument("--device", default="auto")
    args = parser.parse_args()

    if args.worker_v2_only:
        if args.worker_v2_data is None:
            raise ValueError("--worker-v2-only requires --worker-v2-data")
        wv2_dirs = args.worker_v2_rollout_dirs or args.rollout_dirs
        if not wv2_dirs:
            raise ValueError("--worker-v2-only requires --worker-v2-rollout-dirs or --rollout-dirs")
        refresh_worker_v2_stage2_bundle(
            args.base_model,
            args.worker_v2_data,
            wv2_dirs,
            args.out_dir,
            offline_data_dir=args.offline_data,
            splits_path=args.splits,
            reserved_path=args.reserved,
            allow_synthetic_worker_drills=args.allow_synthetic_worker_drills,
            stage2_epochs=args.epochs,
            race_swap_prob=args.race_swap_prob,
            seed=args.seed,
            device_str=args.device,
        )
        return
    if not args.rollout_dirs:
        raise ValueError("--rollout-dirs is required unless --worker-v2-only is set")

    cfg = Stage2Config(
        epochs=args.epochs,
        batch_size=args.batch_size,
        offline_batch_size=args.offline_batch_size,
        lr=args.lr,
        live_lr_mult=args.live_lr_mult,
        awr_beta=args.awr_beta,
        awr_max_weight=args.awr_max_weight,
        bc_weight=args.bc_weight,
        kl_weight=args.kl_weight,
        cast_kl_mult=args.cast_kl_mult,
        dt_kl_mult=args.dt_kl_mult,
        ipw_max_factor=args.ipw_max_factor,
        live_init_std=args.live_init_std,
        max_val_jsd=args.max_val_jsd,
        max_val_ll_drift_pct=args.max_val_ll_drift_pct,
        min_live_cast_ratio=args.min_live_cast_ratio,
        min_live_bio_stim_ratio=args.min_live_bio_stim_ratio,
        min_live_archetype_cast_ratio=args.min_live_archetype_cast_ratio,
        expand_abilities=args.expand_abilities,
        expand_units=args.expand_units,
        align_offline_static_defenses=not args.no_align_offline_static_defenses,
        freeze_unit_emb=not args.unfreeze_unit_emb,
        recalibrate_val=not args.keep_v21_calibration,
        keep_unemitted_awr=args.keep_unemitted_awr,
        target_noop_weight_share=args.noop_weight_share,
        disadv_fort_weight_share=args.disadv_fort_weight_share,
        disadv_live_kl_weight=args.disadv_live_kl_weight,
        seed=args.seed,
    )
    wv2_rollouts = (
        (args.worker_v2_rollout_dirs or args.rollout_dirs)
        if args.train_worker_v2
        else None
    )
    train_stage2(
        args.rollout_dirs,
        args.out_dir,
        base_model_path=args.base_model,
        init_weights_path=args.init_weights,
        kl_anchor_path=args.kl_anchor,
        offline_data_dir=args.offline_data,
        splits_path=args.splits,
        reserved_path=args.reserved,
        live_cache_path=args.live_cache,
        worker_v2_rollout_dirs=wv2_rollouts,
        worker_v2_data_dir=args.worker_v2_data,
        allow_synthetic_worker_drills=args.allow_synthetic_worker_drills,
        config=cfg,
        device_str=args.device,
    )


if __name__ == "__main__":
    main()
