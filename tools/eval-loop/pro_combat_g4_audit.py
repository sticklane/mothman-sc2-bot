"""G1-G4 v3 offline gating and Rust-exact audit for ProCombat v4 (schema=4).

Performs ZERO SC2 launches and enforces zero-leakage offline checks against a live
reference bundle (e.g. live ProCombat v4.1) on verified train-only live_v33 transitions
and held-out worker_v2 validation datasets:
  - G1: Live prediction JSD vs reference (14-class and post-Q active-10 <= 0.005 bits).
  - G2: Live-only input column L2 norms in [0.90x, 1.15x] of reference.
  - G3: Shipped Q-rerank config (beta_by_race=[3.0, 3.0, 3.8], active_only=True) plus
        strict held-out 15% live_v33 duel Q-critic corr(Q, MC) / corr(V, MC).
  - G4 v2/v3 Pillar A: Rust-exact calibrated per-caster trigger check across all 12 core
        casters (Bio/Stim, Stalker/Blink, Adept/Shade, Reaper/KD8, Ghost/EMP+Snipe,
        HT/PsiStorm+Feedback, Sentry/GS+FF, Ravager/Bile, Queen/Transfuse,
        Infestor/Fungal, Viper/Abduct+BlindingCloud, Lurker502/BurrowDown +
        Lurker503/BurrowUp), evaluating BOTH legacy `p / tau` ratio and W17 `p - tau`
        margin cross-slot tie-break rules, PLUS per-race cast-slot mass preservation
        (total cast >= 0.92x, active cast slots >= 0.80x) and upward spell-threshold
        drift cap (<= 1.05x) on primary combat spells.
  - G4 v2/v3 Pillar B: Post-Q live kiting gate on live_v33 (Rust-exact apply_q_rerank
        with schema>=3 Protoss beta<=1.25 clamp): kite_wnd >= 39.8%, kite_cd >= 19.5%,
        global APA within +/- 2.0 pp, PLUS G4 v3 fixedpt_eps <= 0.15, per-race
        KeepCurrent (NoOp) delta in [-1.0, +0.75] pp, per-race greedy pick10
        AttackPointAdvance <= +0.80 pp, MoveBackRetreat >= -0.50 pp,
        (MoveBackShort+MoveBackRetreat)/(AttackPointAdvance+MoveForward) >= 0.97x ref,
        and per-race greedy argmax14 JSD <= 0.008 bits.
  - G4 v2/v3 Pillar C: Companion worker_policy_v2 two-sided recall gate on pro_val and
        extra_wvw_val: ContinueMine >= 0.98x, MineralStackDrill >= 0.85x,
        MineralWalkEscape >= 0.90x, and FleeAway in [0.90x, 1.20x] of reference.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
import time
from dataclasses import asdict, dataclass, replace
from pathlib import Path
from typing import Any

import numpy as np
import torch
import torch.nn.functional as F

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
for _p in (str(HERE), str(REPO / "tools")):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import pro_combat_schema as pcs
import train_pro_combat_v2 as tv2
import train_pro_combat_v3 as tv3
from pro_combat_iql import live_column_norms_v3, load_q_critic_into_net

# Canonical 12 core combat casters (Lurker tracked as unburrowed 502 + burrowed 503).
# Tuple format:
#   (name, unit_ids, require_upgrade0, slot_to_ability_indices, primary_ability_name,
#    extra_tracked_abilities)
CASTER_SPECS_G4_V2: tuple[
    tuple[str, tuple[int, ...], bool, dict[int, tuple[int, ...]], str, tuple[str, ...]], ...
] = (
    ("Bio_Stimpack", (48, 51), True, {11: (0,)}, "Stimpack", ()),
    ("Stalker_Blink", (74,), True, {12: (13,)}, "Blink", ()),
    ("Adept_Shade", (311,), False, {12: (14,)}, "AdeptShade", ()),
    ("Reaper_KD8", (49,), False, {12: (11,)}, "KD8Charge", ()),
    ("Ghost_EMP_Snipe", (50,), False, {11: (10,), 12: (8,), 13: (9,)}, "EMP", ("Snipe", "CloakOn")),
    ("HT_Storm", (75,), False, {12: (17,), 13: (18,)}, "PsiStorm", ("Feedback",)),
    ("Sentry_GS_FF", (77,), False, {11: (16,), 12: (15,)}, "GuardianShield", ("ForceField",)),
    ("Ravager_Bile", (688,), False, {12: (22,)}, "CorrosiveBile", ()),
    ("Queen_Transfuse", (126,), False, {13: (23,)}, "Transfuse", ()),
    ("Infestor_Fungal", (111,), False, {12: (24,), 13: (29,)}, "FungalGrowth", ("NeuralParasite",)),
    ("Viper_Abduct", (499,), False, {12: (26,), 13: (25, 27)}, "Abduct", ("BlindingCloud", "ParasiticBomb")),
    ("Lurker502_Burrow", (502,), False, {11: (3,)}, "BurrowDown", ()),
    ("Lurker503_Unburrow", (503,), False, {11: (4,)}, "BurrowUp", ()),
)

# Primary casters checked against [min_primary_fire_ratio, max_primary_fire_ratio] vs reference.
# (Lurker502 and Lurker503 have their own asymmetric lower/upper gates.)
PRIMARY_RATIO_GATED_CASTERS: tuple[tuple[str, str], ...] = (
    ("Bio_Stimpack", "Stimpack"),
    ("Stalker_Blink", "Blink"),
    ("Adept_Shade", "AdeptShade"),
    ("Reaper_KD8", "KD8Charge"),
    ("Ghost_EMP_Snipe", "EMP"),
    ("Ghost_EMP_Snipe", "Snipe"),
    ("HT_Storm", "PsiStorm"),
    ("Sentry_GS_FF", "GuardianShield"),
    ("Ravager_Bile", "CorrosiveBile"),
    ("Queen_Transfuse", "Transfuse"),
    ("Infestor_Fungal", "FungalGrowth"),
    ("Viper_Abduct", "Abduct"),
)


# Primary combat spells whose trigger threshold must not drift upward above
# max_primary_spell_thr_ratio of reference (excludes steal/spam-suppression
# abilities Feedback, BlindingCloud, and BurrowUp).
UPWARD_THR_CAPPED_SPELLS: tuple[tuple[str, str], ...] = (
    ("3675", "Stimpack"),
    ("3687", "Blink"),
    ("2544", "AdeptShade"),
    ("2588", "KD8Charge"),
    ("1628", "EMP"),
    ("2714", "Snipe"),
    ("1036", "PsiStorm"),
    ("76", "GuardianShield"),
    ("1526", "ForceField"),
    ("2338", "CorrosiveBile"),
    ("1664", "Transfuse"),
    ("74", "FungalGrowth"),
    ("2067", "Abduct"),
    ("3661", "BurrowDown"),
)
UPWARD_THR_CAPPED_API_IDS: frozenset[str] = frozenset(k for k, _ in UPWARD_THR_CAPPED_SPELLS)


@dataclass(frozen=True)
class G4V2Thresholds:
    """Explicit G1-G4 v3 acceptance thresholds against live reference (ProCombat v4.1)."""

    # G1: live distribution drift vs reference
    max_live_jsd14_bits: float = 0.005
    max_live_jsd10_reranked_bits: float = 0.005
    # G2: live-only input column L2 norms vs reference
    min_live_norm_ratio: float = 0.90
    max_live_norm_ratio: float = 1.15
    # G3: shipped Q-rerank config
    expected_beta_by_race: tuple[float, float, float] = (3.0, 3.0, 3.8)
    # G4 v2 Pillar A: 12-caster calibrated winner check
    min_primary_fire_ratio: float = 0.85
    max_primary_fire_ratio: float = 1.35
    max_ht_fb_win_pct: float = 4.6
    max_ht_fb_steal_margin_pct: float = 4.6
    max_viper_bc_steal_pct: float = 35.0
    min_lurker502_ratio: float = 0.90
    max_lurker503_ratio: float = 1.15
    # G4 v3 Pillar A-v3: per-race cast-slot mass + upward spell-threshold cap
    min_race_cast_mass_ratio: float = 0.92
    min_active_cast_slot_ref: float = 0.005
    min_race_cast_slot_ratio: float = 0.80
    max_primary_spell_thr_ratio: float = 1.05
    # G4 v2 Pillar B: post-Q live kiting on live_v33
    min_kite_wnd_pct: float = 39.8
    min_kite_cd_pct: float = 19.5
    max_apa_delta_pp: float = 2.0
    # G4 v3 Pillar B-v3: fixedpt_eps, per-race KeepCurrent, per-race greedy pick10 & argmax14
    max_fixedpt_eps: float = 0.15
    min_keep_current_delta_pp: float = -1.0
    max_keep_current_delta_pp: float = 0.75
    max_race_apa_delta_pp: float = 0.80
    min_race_retreat_delta_pp: float = -0.50
    min_race_back_to_push_ratio: float = 0.97
    max_race_argmax14_jsd_bits: float = 0.008
    # G4 v2/v3 Pillar C: companion worker_policy_v2 two-sided recall ratio vs reference
    min_worker_flee_ratio: float = 0.90
    max_worker_flee_ratio: float = 1.20
    min_worker_escape_ratio: float = 0.90
    min_worker_mine_ratio: float = 0.98
    min_worker_drill_ratio: float = 0.85


G4V3Thresholds = G4V2Thresholds


def jsd_bits_from_probs(p: np.ndarray, q: np.ndarray) -> float:
    """Jensen-Shannon divergence in bits between two discrete distributions."""
    p64 = np.clip(np.asarray(p, dtype=np.float64), 0.0, 1.0)
    q64 = np.clip(np.asarray(q, dtype=np.float64), 0.0, 1.0)
    p64 = p64 / max(float(p64.sum()), 1e-12)
    q64 = q64 / max(float(q64.sum()), 1e-12)
    m64 = 0.5 * (p64 + q64)
    kl_pm = float(np.sum(np.where(p64 > 1e-12, p64 * np.log2(np.maximum(p64, 1e-12) / np.maximum(m64, 1e-12)), 0.0)))
    kl_qm = float(np.sum(np.where(q64 > 1e-12, q64 * np.log2(np.maximum(q64, 1e-12) / np.maximum(m64, 1e-12)), 0.0)))
    return max(0.0, 0.5 * (kl_pm + kl_qm))


def apply_calibration_np(
    raw_logits: np.ndarray,
    race_idx: np.ndarray,
    calibration: dict[str, dict[str, float]],
) -> np.ndarray:
    """Apply per-race noop_bias, cast_bias, and temperature matching Rust apply_calibration()."""
    out = np.asarray(raw_logits, dtype=np.float32).copy()
    for r_i, r_name in enumerate(pcs.RACES):
        rm = race_idx == r_i
        if not np.any(rm):
            continue
        c = calibration[r_name]
        out[rm, 0] += float(c["noop_bias"])
        cb = float(c.get("cast_bias", 0.0))
        if cb != 0.0:
            out[rm, 11:14] += cb
        out[rm] /= max(float(c["temperature"]), 1e-4)
    return out


def apply_q_rerank_np(
    cal_logits: np.ndarray,
    q_values: np.ndarray,
    v_values: np.ndarray | None,
    race_idx: np.ndarray,
    q_rerank_cfg: dict[str, Any],
    *,
    schema: int = 4,
    clamp_protoss_beta: bool = True,
) -> np.ndarray:
    """Apply Q-reranking to active-10 logits (1..11) matching Rust pro_policy.rs::apply_q_rerank()."""
    a10 = np.asarray(cal_logits[:, 1:11], dtype=np.float32).copy()
    q10 = np.asarray(q_values[:, 1:11], dtype=np.float32)
    bbr_raw = q_rerank_cfg.get("beta_by_race")
    if bbr_raw is not None and len(bbr_raw) == 3:
        b_vec = [float(bbr_raw[0]), float(bbr_raw[1]), float(bbr_raw[2])]
    else:
        b0 = float(q_rerank_cfg.get("beta", 0.0))
        b_vec = [b0, b0, b0]
    if clamp_protoss_beta and schema >= 3:
        b_vec[1] = min(b_vec[1], 1.25)
    beta_arr = np.asarray(b_vec, dtype=np.float32)[race_idx][:, None]

    mx = a10.max(axis=1, keepdims=True)
    ex = np.exp(np.clip(a10 - mx, -80.0, 0.0))
    pi10 = ex / np.maximum(ex.sum(axis=1, keepdims=True), 1e-12)
    if v_values is not None:
        v_base = np.asarray(v_values, dtype=np.float32)[:, None]
    else:
        v_base = (pi10 * q10).sum(axis=1, keepdims=True)
    q_clip = max(float(q_rerank_cfg.get("q_clip", 1.0)), 0.0)
    min_prob = float(q_rerank_cfg.get("min_pro_prob", 0.03))
    adv = np.clip(q10 - v_base, -q_clip, q_clip)
    return a10 + np.where((beta_arr > 0.0) & (pi10 >= min_prob), beta_arr * adv, 0.0)


def _softmax_active_13_masked(cal_logits: np.ndarray) -> np.ndarray:
    """Exact Rust softmax_active_13() ignoring slots masked to <= -1e8."""
    lg13 = cal_logits[:, 1:14]
    valid = lg13 > -1e8
    masked = np.where(valid, lg13, -1e9)
    mx = masked.max(axis=1, keepdims=True)
    ex = np.where(valid, np.exp(np.clip(masked - mx, -80.0, 0.0)), 0.0)
    return ex / np.maximum(ex.sum(axis=1, keepdims=True), 1e-12)


def evaluate_caster_triggers_np(
    cal_logits: np.ndarray,
    ab_logits: np.ndarray,
    uids: np.ndarray,
    actor_feats: np.ndarray,
    spell_thresholds: dict[str, float],
) -> dict[str, Any]:
    """Rust-exact calibrated per-caster trigger check across all 12 core casters.

    Evaluates BOTH legacy `ratio` (`p / max(tau, 1e-4)`) and W17 `margin` (`p - tau`)
    cross-slot tie-break rules on masked `softmax_active_13` probabilities.
    """
    out: dict[str, Any] = {}
    for cname, cuids, req_u0, slot_abs, primary_name, extra_names in CASTER_SPECS_G4_V2:
        m = np.isin(uids, list(cuids))
        if req_u0:
            m &= actor_feats[:, 34] > 0.5
        idx = np.flatnonzero(m)
        n = int(len(idx))
        if n == 0:
            out[cname] = {"rows": 0}
            continue
        lg = cal_logits[idx].copy()
        ab_c = ab_logits[idx]
        for sl in (11, 12, 13):
            if sl not in slot_abs:
                lg[:, sl] = -1e9
        p13 = _softmax_active_13_masked(lg)

        # Resolve per-slot winning ability index matching Rust `la.total_cmp(&lb).then(b.index.cmp(&a.index))`.
        slot_chosen_ab: dict[int, np.ndarray] = {}
        slot_tau: dict[int, np.ndarray] = {}
        for sl, c_idxs in slot_abs.items():
            if len(c_idxs) == 1:
                c0 = c_idxs[0]
                slot_chosen_ab[sl] = np.full(n, c0, dtype=np.int32)
                t0 = float(spell_thresholds.get(str(pcs.ABILITIES[c0].base75689_api_id), 0.08))
                slot_tau[sl] = np.full(n, t0, dtype=np.float32)
            else:
                # Reverse tie-break preference so smaller ability index wins exact ties.
                ordered = tuple(sorted(c_idxs))
                sub = ab_c[:, ordered]
                best_pos = np.argmax(sub, axis=1)
                chosen = np.asarray(ordered, dtype=np.int32)[best_pos]
                taus_tbl = np.asarray(
                    [float(spell_thresholds.get(str(pcs.ABILITIES[ci].base75689_api_id), 0.08)) for ci in ordered],
                    dtype=np.float32,
                )
                slot_chosen_ab[sl] = chosen
                slot_tau[sl] = taus_tbl[best_pos]

        rule_reports: dict[str, Any] = {}
        for rule in ("ratio", "margin"):
            best_sc = np.full(n, -1e9, dtype=np.float32)
            win_ab = np.full(n, -1, dtype=np.int32)
            fired_by_ab: dict[str, np.ndarray] = {}
            for sl, c_idxs in slot_abs.items():
                p_row = p13[:, sl - 1]
                tau_row = slot_tau[sl]
                chosen = slot_chosen_ab[sl]
                ok = p_row >= tau_row
                if rule == "ratio":
                    sc = np.where(ok, p_row / np.maximum(tau_row, 1e-4), -1e9)
                else:
                    sc = np.where(ok, p_row - tau_row, -1e9)
                for ci in c_idxs:
                    fired_by_ab[pcs.ABILITIES[ci].name] = ok & (chosen == ci)
                better = sc > best_sc
                best_sc = np.where(better, sc, best_sc)
                win_ab = np.where(better, chosen, win_ab)

            rates: dict[str, float] = {}
            for aname in (primary_name, *extra_names):
                a_idx = pcs.ABILITY_BY_NAME[aname].index
                rates[aname] = round(float((win_ab == a_idx).mean()), 6)
            entry: dict[str, Any] = {
                "primary_ability": primary_name,
                "primary_fire_rate": rates[primary_name],
                "ability_fire_rates": rates,
                "any_cast_rate": round(float((win_ab >= 0).mean()), 6),
            }
            if cname == "HT_Storm":
                fb_idx = pcs.ABILITY_BY_NAME["Feedback"].index
                st_ok = fired_by_ab.get("PsiStorm", np.zeros(n, dtype=bool))
                entry["fb_win_pct"] = round(100.0 * float((win_ab == fb_idx).mean()), 3)
                entry["fb_steal_cond_pct"] = (
                    round(100.0 * float((win_ab[st_ok] == fb_idx).mean()), 3)
                    if np.any(st_ok)
                    else 0.0
                )
                entry["storm_eligible_rows"] = int(st_ok.sum())
            elif cname == "Viper_Abduct":
                bc_idx = pcs.ABILITY_BY_NAME["BlindingCloud"].index
                ab_ok = fired_by_ab.get("Abduct", np.zeros(n, dtype=bool))
                entry["bc_win_pct"] = round(100.0 * float((win_ab == bc_idx).mean()), 3)
                entry["bc_steal_cond_pct"] = (
                    round(100.0 * float((win_ab[ab_ok] == bc_idx).mean()), 3)
                    if np.any(ab_ok)
                    else 0.0
                )
                entry["abduct_eligible_rows"] = int(ab_ok.sum())
            rule_reports[rule] = entry

        c_report: dict[str, Any] = {
            "rows": n,
            "primary_ability": primary_name,
            "ratio": rule_reports["ratio"],
            "margin": rule_reports["margin"],
        }
        if 11 in slot_abs:
            c_report["mean_p_self"] = round(float(p13[:, 10].mean()), 6)
        if 12 in slot_abs:
            c_report["mean_p_point"] = round(float(p13[:, 11].mean()), 6)
        if 13 in slot_abs:
            c_report["mean_p_unit"] = round(float(p13[:, 12].mean()), 6)
        out[cname] = c_report
    return out


def evaluate_kiting_np(
    cal_logits: np.ndarray,
    race_idx: np.ndarray,
    actor_feats: np.ndarray,
    *,
    q_values: np.ndarray | None = None,
    v_values: np.ndarray | None = None,
    q_rerank_cfg: dict[str, Any] | None = None,
    schema: int = 4,
    mask: np.ndarray | None = None,
) -> dict[str, Any]:
    """Compute pre-Q and Rust-exact post-Q live kiting and action-share metrics."""
    if mask is not None:
        cal_logits = cal_logits[mask]
        race_idx = race_idx[mask]
        actor_feats = actor_feats[mask]
        if q_values is not None:
            q_values = q_values[mask]
        if v_values is not None:
            v_values = v_values[mask]

    n = int(len(race_idx))
    if n == 0:
        return {"rows": 0}

    wnd = (actor_feats[:, 37] > 0.5) & (actor_feats[:, 38] < 0.45)
    cd = (actor_feats[:, 37] > 0.5) & (actor_feats[:, 40] < 0.5)

    def _summarize_picks(picks: np.ndarray, logits_a10: np.ndarray) -> dict[str, Any]:
        ex = np.exp(np.clip(logits_a10 - logits_a10.max(axis=1, keepdims=True), -80.0, 0.0))
        pi10 = ex / np.maximum(ex.sum(axis=1, keepdims=True), 1e-12)
        pick_counts = np.bincount(picks - 1, minlength=10).astype(np.float64)
        pick_dist = pick_counts / max(float(pick_counts.sum()), 1.0)
        by_race_pick10: dict[str, dict[str, float]] = {}
        by_race_b2p: dict[str, float] = {}
        for r_i, r_name in enumerate(pcs.RACES):
            rm = race_idx == r_i
            if not np.any(rm):
                continue
            rc = np.bincount(picks[rm] - 1, minlength=10).astype(np.float64)
            rd = rc / max(float(rc.sum()), 1.0)
            shares = {pcs.ACTION_FAMILIES[a + 1]: round(float(rd[a]), 5) for a in range(10)}
            by_race_pick10[r_name] = shares
            back_s = float(rd[4] + rd[5])
            push_s = float(rd[1] + rd[3])
            by_race_b2p[r_name] = round(back_s / max(push_s, 1e-6), 5)
        return {
            "kite_wnd_pct": round(100.0 * float(np.isin(picks[wnd], (5, 6)).mean()), 3) if np.any(wnd) else 0.0,
            "kite_cd_pct": round(100.0 * float(np.isin(picks[cd], (5, 6)).mean()), 3) if np.any(cd) else 0.0,
            "apa_pct": round(100.0 * float((picks == 2).mean()), 3),
            "mean_prob10": [round(float(v), 6) for v in pi10.mean(axis=0).tolist()],
            "pick10_shares": {
                pcs.ACTION_FAMILIES[a + 1]: round(float(pick_dist[a]), 5) for a in range(10)
            },
            "by_race_pick10": by_race_pick10,
            "by_race_back_to_push": by_race_b2p,
        }

    # Overall 14-class calibrated mean probability vector (for G1 JSD) and greedy argmax14 per race
    ex14 = np.exp(np.clip(cal_logits - cal_logits.max(axis=1, keepdims=True), -80.0, 0.0))
    p14 = ex14 / np.maximum(ex14.sum(axis=1, keepdims=True), 1e-12)
    mean_p14 = [round(float(v), 6) for v in p14.mean(axis=0).tolist()]
    arg14 = cal_logits.argmax(axis=1)
    by_race_p14 = {}
    by_race_argmax14 = {}
    for r_i, r_name in enumerate(pcs.RACES):
        rm = race_idx == r_i
        if np.any(rm):
            by_race_p14[r_name] = [round(float(v), 6) for v in p14[rm].mean(axis=0).tolist()]
            ac14 = np.bincount(arg14[rm], minlength=pcs.NUM_ACTIONS).astype(np.float64)
            ad14 = ac14 / max(float(ac14.sum()), 1.0)
            by_race_argmax14[r_name] = [round(float(v), 6) for v in ad14.tolist()]

    a10_pre = cal_logits[:, 1:11]
    pick_pre = a10_pre.argmax(axis=1) + 1
    report: dict[str, Any] = {
        "rows": n,
        "wounded_rows": int(wnd.sum()),
        "cd_rows": int(cd.sum()),
        "mean_p14": mean_p14,
        "by_race_p14": by_race_p14,
        "by_race_argmax14": by_race_argmax14,
        "pre_q": _summarize_picks(pick_pre, a10_pre),
    }

    if q_values is not None and q_rerank_cfg is not None:
        a10_rust = apply_q_rerank_np(
            cal_logits, q_values, v_values, race_idx, q_rerank_cfg,
            schema=schema, clamp_protoss_beta=True,
        )
        pick_rust = a10_rust.argmax(axis=1) + 1
        report["post_q_rust"] = _summarize_picks(pick_rust, a10_rust)

        a10_raw = apply_q_rerank_np(
            cal_logits, q_values, v_values, race_idx, q_rerank_cfg,
            schema=schema, clamp_protoss_beta=False,
        )
        pick_raw = a10_raw.argmax(axis=1) + 1
        report["post_q_raw_bbr"] = _summarize_picks(pick_raw, a10_raw)

        by_race_post = {}
        ex_r = np.exp(np.clip(a10_rust - a10_rust.max(axis=1, keepdims=True), -80.0, 0.0))
        pi_r = ex_r / np.maximum(ex_r.sum(axis=1, keepdims=True), 1e-12)
        for r_i, r_name in enumerate(pcs.RACES):
            rm = race_idx == r_i
            if np.any(rm):
                by_race_post[r_name] = [round(float(v), 6) for v in pi_r[rm].mean(axis=0).tolist()]
        report["by_race_post_q_rust_prob10"] = by_race_post

    return report


@torch.no_grad()
def evaluate_worker_v2_bundle(
    bundle: dict[str, Any],
    worker_v2_data_dir: Path | None,
    device: torch.device,
) -> dict[str, Any]:
    """Evaluate companion worker_policy_v2 on pro_val and extra_wvw_val."""
    if worker_v2_data_dir is None or "worker_policy_v2" not in bundle:
        return {"status": "missing"}
    emb = torch.tensor(bundle["weights"]["unit_emb"], dtype=torch.float32, device=device)
    wnet = tv2.WorkerPolicyV2Net().to(device).eval()
    wp2 = bundle["worker_policy_v2"]
    for nm, mod in (("fc1", wnet.fc1), ("fc2", wnet.fc2), ("out", wnet.out)):
        mod.weight.copy_(torch.tensor(wp2[nm]["w"], dtype=torch.float32, device=device))
        mod.bias.copy_(torch.tensor(wp2[nm]["b"], dtype=torch.float32, device=device))

    out: dict[str, Any] = {}
    for slice_key, fname in (
        ("pro_val", "validation_worker_v2.npz"),
        ("extra_wvw_val", "validation_worker_v2_wvw.npz"),
    ):
        fpath = worker_v2_data_dir / fname
        if not fpath.is_file():
            continue
        va = np.load(fpath, allow_pickle=False)
        e_t = torch.from_numpy(va["enemy_kind_idx"].astype(np.int64)).to(device)
        x_t = torch.from_numpy(va["worker_v2_feats"].astype(np.float32)).to(device)
        y_t = torch.from_numpy(va["worker_v2_label"].astype(np.int64)).to(device)
        w_t = torch.from_numpy(va["weight"].astype(np.float32)).to(device)
        lg = wnet(emb[e_t], x_t)
        pred = lg.argmax(dim=1)
        w_sum = w_t.sum().clamp_min(1e-6)
        ll = float((F.cross_entropy(lg, y_t, reduction="none") * w_t).sum() / w_sum)
        acc = float(((pred == y_t).float() * w_t).sum() / w_sum)
        per_cls: dict[str, dict[str, float]] = {}
        for c, cname in enumerate(pcs.WORKER_V2_ACTIONS):
            tw = float(w_t[y_t == c].sum())
            tp = float(w_t[(y_t == c) & (pred == c)].sum())
            per_cls[cname] = {
                "weight": round(tw, 1),
                "recall": round(tp / tw, 4) if tw > 0.0 else 0.0,
            }
        out[slice_key] = {
            "rows": int(len(y_t)),
            "accuracy": round(acc, 4),
            "log_loss": round(ll, 4),
            "per_class": per_cls,
        }
    return out


def compute_heldout_duel_mask(
    duel_ids: np.ndarray, *, holdout_frac: float = 0.15, seed: int = 2026
) -> np.ndarray:
    """Deterministic 15% whole-duel holdout mask matching pro_combat_iql.py."""
    uniq_duels = np.unique(duel_ids)
    if len(uniq_duels) < 4 or holdout_frac <= 0.0:
        return np.ones(len(duel_ids), dtype=bool)
    rng = np.random.default_rng(seed)
    perm = rng.permutation(uniq_duels)
    n_val = max(1, round(holdout_frac * len(uniq_duels)))
    return np.isin(duel_ids, perm[:n_val].tolist())


@torch.no_grad()
def evaluate_bundle_on_live(
    bundle_path: Path,
    live_npz: dict[str, np.ndarray],
    device: torch.device,
    *,
    worker_v2_data_dir: Path | None = None,
    holdout_frac: float = 0.15,
    seed: int = 2026,
    batch_size: int = 8192,
) -> dict[str, Any]:
    """Run full Rust-exact forward + Q-critic + 12-caster + kiting + worker_v2 audit for one bundle."""
    t0 = time.monotonic()
    raw_bytes = bundle_path.read_bytes()
    sha256 = hashlib.sha256(raw_bytes).hexdigest()
    bundle = json.loads(raw_bytes)
    tv3.validate_v3_bundle(bundle)
    net = tv3.load_v3_net_from_bundle(bundle, dropout=0.0).to(device).eval()
    q_net = load_q_critic_into_net(bundle).to(device).eval() if "q_critic" in bundle else None

    ae = bundle.get("adaptive_exit") or {}
    eps = float(ae.get("fixedpt_eps", tv3.DEFAULT_FIXEDPT_EPS))
    minl = int(ae.get("min_loops", tv3.DEFAULT_MIN_LOOPS))
    cal = bundle["calibration"]
    thr = bundle["spell_thresholds"]
    qr = bundle.get("q_rerank")
    schema = int(bundle.get("schema", 4))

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
    tensors = {k: torch.from_numpy(live_npz[k]) for k in keys}
    n = len(live_npz["race_idx"])
    al_raw = np.zeros((n, pcs.NUM_ACTIONS), dtype=np.float32)
    ab_raw = np.zeros((n, net.num_abilities), dtype=np.float32)
    qv_all = np.zeros((n, pcs.NUM_ACTIONS), dtype=np.float32) if q_net is not None else None
    vv_all = np.zeros(n, dtype=np.float32) if q_net is not None else None
    loops_sum = 0.0

    for s in range(0, n, batch_size):
        sl = slice(s, min(n, s + batch_size))
        inp = [tensors[k][sl].to(device, non_blocking=True) for k in keys]
        out = net.forward_adaptive(*inp, adaptive=True, fixedpt_eps=eps, min_loops=minl)
        al_raw[sl] = out["action_logits"].cpu().numpy()
        ab_raw[sl] = out["ability_logits"].cpu().numpy()
        loops_sum += float(out["loops_used"].sum().item())
        if q_net is not None and qv_all is not None and vv_all is not None:
            qv, vv = q_net(out["h2"], inp[0])
            qv_all[sl] = qv.cpu().numpy()
            vv_all[sl] = vv.cpu().numpy()

    race_np = live_npz["race_idx"]
    af_np = live_npz["actor_feats"]
    uids = np.asarray(pcs.UNIT_IDS, dtype=np.int32)[live_npz["actor_kind_idx"]]
    cal_logits = apply_calibration_np(al_raw, race_np, cal)

    casters = evaluate_caster_triggers_np(cal_logits, ab_raw, uids, af_np, thr)
    kiting_all = evaluate_kiting_np(
        cal_logits, race_np, af_np,
        q_values=qv_all, v_values=vv_all, q_rerank_cfg=qr, schema=schema,
    )

    # Strict held-out 15% live_v33 duel metrics (Q-critic corr + held-out kiting).
    heldout_report: dict[str, Any] = {}
    if "duel_id" in live_npz:
        vmask = compute_heldout_duel_mask(live_npz["duel_id"], holdout_frac=holdout_frac, seed=seed)
        heldout_report["rows"] = int(vmask.sum())
        heldout_report["duels"] = int(len(np.unique(live_npz["duel_id"][vmask])))
        heldout_report["kiting"] = evaluate_kiting_np(
            cal_logits, race_np, af_np,
            q_values=qv_all, v_values=vv_all, q_rerank_cfg=qr, schema=schema, mask=vmask,
        )
        if qv_all is not None and vv_all is not None and "mc_return" in live_npz and "action_label" in live_npz:
            vi = np.flatnonzero(vmask)
            q_tk = qv_all[vi, live_npz["action_label"][vi]]
            v_v = vv_all[vi]
            mc = live_npz["mc_return"][vi].astype(np.float64)
            if float(np.std(q_tk)) > 1e-8 and float(np.std(mc)) > 1e-8:
                heldout_report["corr_q_mc"] = round(float(np.corrcoef(q_tk, mc)[0, 1]), 5)
                heldout_report["mc_rmse_q"] = round(float(np.sqrt(np.mean((q_tk - mc) ** 2))), 5)
            if float(np.std(v_v)) > 1e-8 and float(np.std(mc)) > 1e-8:
                heldout_report["corr_v_mc"] = round(float(np.corrcoef(v_v, mc)[0, 1]), 5)
                heldout_report["mc_rmse_v"] = round(float(np.sqrt(np.mean((v_v - mc) ** 2))), 5)

    worker_v2_report = evaluate_worker_v2_bundle(bundle, worker_v2_data_dir, device)

    return {
        "bundle_name": bundle_path.name,
        "model_sha256": sha256[:12],
        "model_sha256_full": sha256,
        "model_size_kb": round(len(raw_bytes) / 1024.0, 1),
        "schema": schema,
        "fixedpt_eps": eps,
        "live_mean_loops": round(loops_sum / max(1, n), 4),
        "live_weight_norms": live_column_norms_v3(net),
        "q_rerank": dict(qr) if qr is not None else None,
        "calibration": cal,
        "spell_thresholds": {str(k): float(v) for k, v in thr.items()},
        "casters": casters,
        "kiting_live_all": kiting_all,
        "heldout_15pct": heldout_report,
        "worker_v2": worker_v2_report,
        "elapsed_sec": round(time.monotonic() - t0, 2),
    }


def score_g1_g4_v2(
    cand: dict[str, Any],
    ref: dict[str, Any],
    thresholds: G4V2Thresholds = G4V2Thresholds(),
) -> dict[str, Any]:
    """Compare candidate evaluation against reference (ProCombat v4.1) on all G1-G4 v2 gates."""
    gates: dict[str, bool] = {}
    failures: list[str] = []

    def _rec(name: str, ok: bool, detail: str) -> None:
        gates[name] = bool(ok)
        if not ok:
            failures.append(f"{name}: {detail}")

    # --- G1: Live distribution JSD vs reference ---
    c_k = cand["kiting_live_all"]
    r_k = ref["kiting_live_all"]
    jsd14 = jsd_bits_from_probs(c_k["mean_p14"], r_k["mean_p14"])
    _rec(
        "G1_live_jsd14_le_0005",
        jsd14 <= thresholds.max_live_jsd14_bits,
        f"jsd14={jsd14:.6f} > {thresholds.max_live_jsd14_bits}",
    )

    jsd10_rr: float | None = None
    if "post_q_rust" in c_k and "post_q_rust" in r_k:
        jsd10_rr = jsd_bits_from_probs(c_k["post_q_rust"]["mean_prob10"], r_k["post_q_rust"]["mean_prob10"])
        _rec(
            "G1_live_jsd10_rr_le_0005",
            jsd10_rr <= thresholds.max_live_jsd10_reranked_bits,
            f"jsd10_rr={jsd10_rr:.6f} > {thresholds.max_live_jsd10_reranked_bits}",
        )

    # --- G2: Live column weight norm ratios vs reference ---
    norm_ratios: dict[str, float] = {}
    norms_ok = True
    for k, r_val in ref["live_weight_norms"].items():
        c_val = float(cand["live_weight_norms"][k])
        rat = c_val / max(float(r_val), 1e-6)
        norm_ratios[k] = round(rat, 4)
        if not (thresholds.min_live_norm_ratio <= rat <= thresholds.max_live_norm_ratio):
            norms_ok = False
    _rec(
        "G2_live_norms_in_090_115",
        norms_ok,
        f"ratios={norm_ratios} outside [{thresholds.min_live_norm_ratio}, {thresholds.max_live_norm_ratio}]",
    )

    # --- G3: Shipped Q-rerank config ---
    qr = cand.get("q_rerank") or {}
    bbr = qr.get("beta_by_race")
    bbr_ok = (
        isinstance(bbr, list)
        and len(bbr) == 3
        and all(abs(float(a) - float(b)) <= 1e-4 for a, b in zip(bbr, thresholds.expected_beta_by_race))
        and bool(qr.get("active_only", False))
    )
    _rec("G3_beta_shipped_30_30_38", bbr_ok, f"q_rerank={qr}")

    # --- G4 v2 Pillar A: 12-caster calibrated winner check (ratio AND margin) ---
    caster_ratios: dict[str, dict[str, float]] = {"ratio": {}, "margin": {}}
    all_prim_ok = True
    prim_fails: list[str] = []
    for cname, ab_name in PRIMARY_RATIO_GATED_CASTERS:
        if cand["casters"].get(cname, {}).get("rows", 0) == 0:
            continue
        for rule in ("ratio", "margin"):
            c_rate = float(cand["casters"][cname][rule]["ability_fire_rates"][ab_name])
            r_rate = float(ref["casters"][cname][rule]["ability_fire_rates"][ab_name])
            rat = c_rate / max(r_rate, 1e-6)
            key = f"{cname}:{ab_name}"
            caster_ratios[rule][key] = round(rat, 4)
            if not (thresholds.min_primary_fire_ratio <= rat <= thresholds.max_primary_fire_ratio):
                all_prim_ok = False
                prim_fails.append(f"{key}[{rule}]={rat:.3f}x ({c_rate*100:.2f}% vs {r_rate*100:.2f}%)")
    _rec(
        "G4v2_A_primary_12caster_ratios",
        all_prim_ok,
        "; ".join(prim_fails) if prim_fails else "ok",
    )

    ht_c = cand["casters"].get("HT_Storm", {})
    if ht_c.get("rows", 0) > 0:
        ht_fb_win_r = float(ht_c["ratio"]["fb_win_pct"])
        ht_fb_steal_m = float(ht_c["margin"]["fb_steal_cond_pct"])
        _rec(
            "G4v2_A_ht_fb_steal",
            ht_fb_win_r <= thresholds.max_ht_fb_win_pct
            and ht_fb_steal_m <= thresholds.max_ht_fb_steal_margin_pct,
            f"fb_win[ratio]={ht_fb_win_r:.2f}% (<= {thresholds.max_ht_fb_win_pct}%), "
            f"fb_steal_cond[margin]={ht_fb_steal_m:.2f}% (<= {thresholds.max_ht_fb_steal_margin_pct}%)",
        )

    vp_c = cand["casters"].get("Viper_Abduct", {})
    if vp_c.get("rows", 0) > 0:
        vp_bc_r = float(vp_c["ratio"]["bc_steal_cond_pct"])
        vp_bc_m = float(vp_c["margin"]["bc_steal_cond_pct"])
        _rec(
            "G4v2_A_viper_bc_steal",
            vp_bc_r <= thresholds.max_viper_bc_steal_pct
            and vp_bc_m <= thresholds.max_viper_bc_steal_pct,
            f"bc_steal[ratio]={vp_bc_r:.2f}%, [margin]={vp_bc_m:.2f}% (<= {thresholds.max_viper_bc_steal_pct}%)",
        )

    l502_c = cand["casters"].get("Lurker502_Burrow", {})
    l502_r = ref["casters"].get("Lurker502_Burrow", {})
    lurker502_ratios: dict[str, float] = {}
    if l502_c.get("rows", 0) > 0 and l502_r.get("rows", 0) > 0:
        p_rat = float(l502_c["mean_p_self"]) / max(float(l502_r["mean_p_self"]), 1e-6)
        f_rat = float(l502_c["ratio"]["primary_fire_rate"]) / max(
            float(l502_r["ratio"]["primary_fire_rate"]), 1e-6
        )
        lurker502_ratios = {"mean_p_self_ratio": round(p_rat, 4), "fire_rate_ratio": round(f_rat, 4)}
        _rec(
            "G4v2_A_lurker502_burrow",
            p_rat >= thresholds.min_lurker502_ratio and f_rat >= thresholds.min_lurker502_ratio,
            f"mean_p_self={p_rat:.3f}x, fire_rate={f_rat:.3f}x (>= {thresholds.min_lurker502_ratio}x)",
        )

    l503_c = cand["casters"].get("Lurker503_Unburrow", {})
    l503_r = ref["casters"].get("Lurker503_Unburrow", {})
    lurker503_ratios: dict[str, float] = {}
    if l503_c.get("rows", 0) > 0 and l503_r.get("rows", 0) > 0:
        f_rat = float(l503_c["ratio"]["primary_fire_rate"]) / max(
            float(l503_r["ratio"]["primary_fire_rate"]), 1e-6
        )
        p_rat = float(l503_c["mean_p_self"]) / max(float(l503_r["mean_p_self"]), 1e-6)
        lurker503_ratios = {"fire_rate_ratio": round(f_rat, 4), "mean_p_self_ratio": round(p_rat, 4)}
        _rec(
            "G4v2_A_lurker503_unburrow",
            f_rat <= thresholds.max_lurker503_ratio,
            f"fire_rate={f_rat:.3f}x (<= {thresholds.max_lurker503_ratio}x)",
        )

    # --- G4 v3 Pillar A-v3: Per-race cast-slot mass + upward spell-threshold cap ---
    race_cast_mass_ratios: dict[str, float] = {}
    race_cast_slot_ratios: dict[str, dict[str, float]] = {}
    c_rp14 = c_k.get("by_race_p14")
    r_rp14 = r_k.get("by_race_p14")
    if r_rp14 is not None or c_rp14 is not None:
        cm_ok = bool(isinstance(c_rp14, dict) and isinstance(r_rp14, dict))
        cm_fails: list[str] = []
        if not cm_ok:
            cm_fails.append("missing by_race_p14")
        else:
            for r_name in pcs.RACES:
                if r_name not in r_rp14:
                    continue
                if r_name not in c_rp14:
                    cm_ok = False
                    cm_fails.append(f"{r_name} missing in cand by_race_p14")
                    continue
                c_vec = [float(v) for v in c_rp14[r_name]]
                r_vec = [float(v) for v in r_rp14[r_name]]
                c_cm = sum(c_vec[11:14])
                r_cm = sum(r_vec[11:14])
                if r_cm >= 1e-4:
                    rat = c_cm / r_cm
                    race_cast_mass_ratios[r_name] = round(rat, 4)
                    if rat < thresholds.min_race_cast_mass_ratio:
                        cm_ok = False
                        cm_fails.append(
                            f"{r_name}.cast_mass={rat:.3f}x ({c_cm*100:.2f}% vs {r_cm*100:.2f}% < {thresholds.min_race_cast_mass_ratio}x)"
                        )
                slot_rats: dict[str, float] = {}
                for sl in (11, 12, 13):
                    r_sv = r_vec[sl]
                    if r_sv < thresholds.min_active_cast_slot_ref:
                        continue
                    c_sv = c_vec[sl]
                    s_rat = c_sv / max(r_sv, 1e-6)
                    sl_name = pcs.ACTION_FAMILIES[sl]
                    slot_rats[sl_name] = round(s_rat, 4)
                    if s_rat < thresholds.min_race_cast_slot_ratio:
                        cm_ok = False
                        cm_fails.append(
                            f"{r_name}.{sl_name}={s_rat:.3f}x ({c_sv*100:.2f}% vs {r_sv*100:.2f}% < {thresholds.min_race_cast_slot_ratio}x)"
                        )
                race_cast_slot_ratios[r_name] = slot_rats
        _rec("G4v3_A_race_cast_mass", cm_ok, "; ".join(cm_fails) if cm_fails else "ok")

    primary_spell_thr_ratios: dict[str, float] = {}
    c_thr = cand.get("spell_thresholds")
    r_thr = ref.get("spell_thresholds")
    if r_thr is not None or c_thr is not None:
        thr_ok = bool(isinstance(c_thr, dict) and isinstance(r_thr, dict))
        thr_fails: list[str] = []
        if not thr_ok:
            thr_fails.append("missing spell_thresholds")
        else:
            for api_id, sname in UPWARD_THR_CAPPED_SPELLS:
                if api_id not in r_thr:
                    continue
                r_v = float(r_thr[api_id])
                if r_v <= 1e-6:
                    continue
                if api_id not in c_thr:
                    thr_ok = False
                    thr_fails.append(f"{sname}({api_id}) missing in cand spell_thresholds")
                    continue
                c_v = float(c_thr[api_id])
                rat = c_v / r_v
                primary_spell_thr_ratios[sname] = round(rat, 4)
                if rat > thresholds.max_primary_spell_thr_ratio:
                    thr_ok = False
                    thr_fails.append(
                        f"{sname}({api_id})={rat:.3f}x ({c_v:.4f} vs {r_v:.4f} > {thresholds.max_primary_spell_thr_ratio}x)"
                    )
        _rec("G4v3_A_primary_spell_thr_cap", thr_ok, "; ".join(thr_fails) if thr_fails else "ok")

    # --- G4 v2 Pillar B: Post-Q live kiting on live_v33 ---
    k_mode = "post_q_rust" if "post_q_rust" in c_k and "post_q_rust" in r_k else "pre_q"
    ck_m = c_k[k_mode]
    rk_m = r_k[k_mode]
    kw = float(ck_m["kite_wnd_pct"])
    kc = float(ck_m["kite_cd_pct"])
    apa_delta = float(ck_m["apa_pct"]) - float(rk_m["apa_pct"])
    _rec(
        "G4v2_B_kite_wnd_ge_398",
        kw >= thresholds.min_kite_wnd_pct,
        f"kite_wnd={kw:.2f}% < {thresholds.min_kite_wnd_pct}%",
    )
    _rec(
        "G4v2_B_kite_cd_ge_195",
        kc >= thresholds.min_kite_cd_pct,
        f"kite_cd={kc:.2f}% < {thresholds.min_kite_cd_pct}%",
    )
    _rec(
        "G4v2_B_apa_within_2pp",
        abs(apa_delta) <= thresholds.max_apa_delta_pp,
        f"APA={ck_m['apa_pct']:.2f}% vs ref {rk_m['apa_pct']:.2f}% (delta={apa_delta:+.2f} pp)",
    )

    # --- G4 v3 Pillar B-v3: fixedpt_eps, per-race KeepCurrent, per-race greedy pick10 & argmax14 ---
    cand_eps: float | None = None
    if "fixedpt_eps" in cand or "fixedpt_eps" in ref:
        if "fixedpt_eps" not in cand:
            _rec("G4v3_B_fixedpt_eps", False, "missing fixedpt_eps in cand")
        else:
            cand_eps = float(cand["fixedpt_eps"])
            _rec(
                "G4v3_B_fixedpt_eps",
                cand_eps <= thresholds.max_fixedpt_eps + 1e-9,
                f"fixedpt_eps={cand_eps:.4f} > {thresholds.max_fixedpt_eps}",
            )

    race_kc_delta_pp: dict[str, float] = {}
    if isinstance(c_rp14, dict) and isinstance(r_rp14, dict):
        kc_ok = True
        kc_fails: list[str] = []
        for r_name in pcs.RACES:
            if r_name not in r_rp14:
                continue
            if r_name not in c_rp14:
                kc_ok = False
                kc_fails.append(f"{r_name} missing in cand by_race_p14")
                continue
            c_kc = 100.0 * float(c_rp14[r_name][0])
            r_kc = 100.0 * float(r_rp14[r_name][0])
            d_kc = c_kc - r_kc
            race_kc_delta_pp[r_name] = round(d_kc, 3)
            if not (thresholds.min_keep_current_delta_pp <= d_kc <= thresholds.max_keep_current_delta_pp):
                kc_ok = False
                kc_fails.append(
                    f"{r_name}.KeepCurrent={c_kc:.2f}% vs {r_kc:.2f}% ({d_kc:+.2f}pp outside [{thresholds.min_keep_current_delta_pp:+.2f}, {thresholds.max_keep_current_delta_pp:+.2f}])"
                )
        _rec("G4v3_B_race_keep_current_delta", kc_ok, "; ".join(kc_fails) if kc_fails else "ok")

    race_apa_delta_pp: dict[str, float] = {}
    race_retreat_delta_pp: dict[str, float] = {}
    race_b2p_ratios: dict[str, float] = {}
    c_rpick = ck_m.get("by_race_pick10")
    r_rpick = rk_m.get("by_race_pick10")
    if r_rpick is not None or c_rpick is not None:
        apa_ok = bool(isinstance(c_rpick, dict) and isinstance(r_rpick, dict))
        ret_ok = apa_ok
        b2p_ok = apa_ok
        apa_fails: list[str] = [] if apa_ok else ["missing by_race_pick10"]
        ret_fails: list[str] = [] if ret_ok else ["missing by_race_pick10"]
        b2p_fails: list[str] = [] if b2p_ok else ["missing by_race_pick10"]
        if isinstance(c_rpick, dict) and isinstance(r_rpick, dict):
            for r_name in pcs.RACES:
                if r_name not in r_rpick:
                    continue
                if r_name not in c_rpick:
                    apa_ok = ret_ok = b2p_ok = False
                    apa_fails.append(f"{r_name} missing")
                    ret_fails.append(f"{r_name} missing")
                    b2p_fails.append(f"{r_name} missing")
                    continue
                crp = c_rpick[r_name]
                rrp = r_rpick[r_name]
                c_apa = 100.0 * float(crp["AttackPointAdvance"])
                r_apa = 100.0 * float(rrp["AttackPointAdvance"])
                d_apa = c_apa - r_apa
                race_apa_delta_pp[r_name] = round(d_apa, 3)
                if d_apa > thresholds.max_race_apa_delta_pp or abs(d_apa) > thresholds.max_apa_delta_pp:
                    apa_ok = False
                    apa_fails.append(
                        f"{r_name}.APA={c_apa:.2f}% vs {r_apa:.2f}% ({d_apa:+.2f}pp > +{thresholds.max_race_apa_delta_pp:.2f}pp)"
                    )

                c_ret = 100.0 * float(crp["MoveBackRetreat"])
                r_ret = 100.0 * float(rrp["MoveBackRetreat"])
                d_ret = c_ret - r_ret
                race_retreat_delta_pp[r_name] = round(d_ret, 3)
                if d_ret < thresholds.min_race_retreat_delta_pp:
                    ret_ok = False
                    ret_fails.append(
                        f"{r_name}.MoveBackRetreat={c_ret:.2f}% vs {r_ret:.2f}% ({d_ret:+.2f}pp < {thresholds.min_race_retreat_delta_pp:+.2f}pp)"
                    )

                c_b2p = (float(crp["MoveBackShort"]) + float(crp["MoveBackRetreat"])) / max(
                    float(crp["AttackPointAdvance"]) + float(crp["MoveForward"]), 1e-6
                )
                r_b2p = (float(rrp["MoveBackShort"]) + float(rrp["MoveBackRetreat"])) / max(
                    float(rrp["AttackPointAdvance"]) + float(rrp["MoveForward"]), 1e-6
                )
                b2p_rat = c_b2p / max(r_b2p, 1e-6)
                race_b2p_ratios[r_name] = round(b2p_rat, 4)
                if b2p_rat < thresholds.min_race_back_to_push_ratio:
                    b2p_ok = False
                    b2p_fails.append(
                        f"{r_name}.back/push={b2p_rat:.3f}x ({c_b2p:.4f} vs {r_b2p:.4f} < {thresholds.min_race_back_to_push_ratio}x)"
                    )
        _rec("G4v3_B_race_apa_delta", apa_ok, "; ".join(apa_fails) if apa_fails else "ok")
        _rec("G4v3_B_race_retreat_delta", ret_ok, "; ".join(ret_fails) if ret_fails else "ok")
        _rec("G4v3_B_race_back_to_push", b2p_ok, "; ".join(b2p_fails) if b2p_fails else "ok")

    race_argmax14_jsd_bits: dict[str, float] = {}
    c_rarg14 = c_k.get("by_race_argmax14")
    r_rarg14 = r_k.get("by_race_argmax14")
    if r_rarg14 is not None or c_rarg14 is not None:
        a14_ok = bool(isinstance(c_rarg14, dict) and isinstance(r_rarg14, dict))
        a14_fails: list[str] = [] if a14_ok else ["missing by_race_argmax14"]
        if isinstance(c_rarg14, dict) and isinstance(r_rarg14, dict):
            for r_name in pcs.RACES:
                if r_name not in r_rarg14:
                    continue
                if r_name not in c_rarg14:
                    a14_ok = False
                    a14_fails.append(f"{r_name} missing in cand by_race_argmax14")
                    continue
                jsd_r = jsd_bits_from_probs(c_rarg14[r_name], r_rarg14[r_name])
                race_argmax14_jsd_bits[r_name] = round(jsd_r, 6)
                if jsd_r > thresholds.max_race_argmax14_jsd_bits:
                    a14_ok = False
                    a14_fails.append(
                        f"{r_name}.argmax14_jsd={jsd_r:.5f} > {thresholds.max_race_argmax14_jsd_bits}"
                    )
        _rec("G4v3_B_race_argmax14_jsd", a14_ok, "; ".join(a14_fails) if a14_fails else "ok")

    # --- G4 v2/v3 Pillar C: Companion worker_policy_v2 two-sided recall gate ---
    worker_ratios: dict[str, dict[str, float]] = {}
    worker_v3_ratios: dict[str, dict[str, float]] = {}
    cw = cand.get("worker_v2") or {}
    rw = ref.get("worker_v2") or {}
    if isinstance(cw, dict) and isinstance(rw, dict) and "pro_val" in cw and "pro_val" in rw:
        w_ok = True
        w_fails: list[str] = []
        w3_ok = True
        w3_fails: list[str] = []
        for s_key in ("pro_val", "extra_wvw_val"):
            if s_key not in cw or s_key not in rw:
                continue
            worker_ratios[s_key] = {}
            worker_v3_ratios[s_key] = {}
            c_pc = cw[s_key]["per_class"]
            r_pc = rw[s_key]["per_class"]
            for cls_name, min_r in (
                ("FleeAway", thresholds.min_worker_flee_ratio),
                ("MineralWalkEscape", thresholds.min_worker_escape_ratio),
            ):
                c_rec = float(c_pc[cls_name]["recall"])
                r_rec = float(r_pc[cls_name]["recall"])
                rat = c_rec / max(r_rec, 1e-6)
                worker_ratios[s_key][cls_name] = round(rat, 4)
                if rat < min_r:
                    w_ok = False
                    w_fails.append(f"{s_key}.{cls_name}={rat:.3f}x ({c_rec:.4f} vs {r_rec:.4f})")

            for cls_name, lo_r, hi_r in (
                ("ContinueMine", thresholds.min_worker_mine_ratio, None),
                ("MineralStackDrill", thresholds.min_worker_drill_ratio, None),
                ("MineralWalkEscape", thresholds.min_worker_escape_ratio, None),
                ("FleeAway", thresholds.min_worker_flee_ratio, thresholds.max_worker_flee_ratio),
            ):
                if cls_name not in r_pc:
                    continue
                r_ent = r_pc[cls_name]
                if float(r_ent.get("weight", 0.0)) <= 0.0 or float(r_ent.get("recall", 0.0)) <= 0.0:
                    continue
                if cls_name not in c_pc:
                    w3_ok = False
                    w3_fails.append(f"{s_key}.{cls_name} missing in cand")
                    continue
                c_rec = float(c_pc[cls_name]["recall"])
                r_rec = float(r_ent["recall"])
                rat = c_rec / max(r_rec, 1e-6)
                worker_v3_ratios[s_key][cls_name] = round(rat, 4)
                if rat < lo_r:
                    w3_ok = False
                    w3_fails.append(
                        f"{s_key}.{cls_name}={rat:.3f}x ({c_rec:.4f} vs {r_rec:.4f} < {lo_r}x)"
                    )
                if hi_r is not None and rat > hi_r:
                    w3_ok = False
                    w3_fails.append(
                        f"{s_key}.{cls_name}={rat:.3f}x ({c_rec:.4f} vs {r_rec:.4f} > {hi_r}x)"
                    )
        _rec("G4v2_C_worker_v2_recall", w_ok, "; ".join(w_fails) if w_fails else "ok")
        _rec("G4v3_C_worker_v2_twosided", w3_ok, "; ".join(w3_fails) if w3_fails else "ok")

    all_passed = all(gates.values())
    return {
        "all_passed": all_passed,
        "g4_v2_passed": all(v for k, v in gates.items() if k.startswith("G4v2_")),
        "g4_v3_passed": all(v for k, v in gates.items() if k.startswith(("G4v2_", "G4v3_"))),
        "gates": gates,
        "failures": failures,
        "summary": {
            "live_jsd14_bits": round(jsd14, 6),
            "live_jsd10_rr_bits": round(jsd10_rr, 6) if jsd10_rr is not None else None,
            "live_norm_ratios": norm_ratios,
            "fixedpt_eps": cand_eps,
            "kiting_mode": k_mode,
            "kite_wnd_pct": round(kw, 3),
            "kite_cd_pct": round(kc, 3),
            "apa_pct": round(float(ck_m["apa_pct"]), 3),
            "apa_delta_pp": round(apa_delta, 3),
            "lurker502_ratios": lurker502_ratios,
            "lurker503_ratios": lurker503_ratios,
            "caster_primary_ratios": caster_ratios,
            "race_cast_mass_ratios": race_cast_mass_ratios,
            "race_cast_slot_ratios": race_cast_slot_ratios,
            "primary_spell_thr_ratios": primary_spell_thr_ratios,
            "race_keep_current_delta_pp": race_kc_delta_pp,
            "race_apa_delta_pp": race_apa_delta_pp,
            "race_retreat_delta_pp": race_retreat_delta_pp,
            "race_back_to_push_ratios": race_b2p_ratios,
            "race_argmax14_jsd_bits": race_argmax14_jsd_bits,
            "worker_v2_ratios": worker_ratios,
            "worker_v2_v3_ratios": worker_v3_ratios,
        },
    }


score_g1_g4_v3 = score_g1_g4_v2


def calibrate_spell_thresholds_vs_ref(
    cal_cand: np.ndarray,
    cal_ref: np.ndarray,
    uids: np.ndarray,
    actor_feats: np.ndarray,
    ref_thresholds: dict[str, float],
    *,
    train_mask: np.ndarray | None = None,
    drift_tol: float = 0.08,
    min_tau: float = 0.015,
    max_tau: float = 0.75,
    max_primary_spell_thr_ratio: float = 1.05,
) -> tuple[dict[str, float], dict[str, dict[str, float]]]:
    """Quantile-match shifted core caster spell_thresholds to reference rates strictly on train rows.

    A sharper (lower-entropy) ProCombat model produces crisper spell probabilities, so legacy
    v2.5 thresholds can shift calibrated trigger rates even when per-caster pro log-loss improves.
    This fits exact 1D quantile-matched thresholds strictly on train_mask (never held-out duels)
    for core caster abilities whose uncalibrated slot trigger rate drifts beyond +/- drift_tol.
    """
    out_thr = dict(ref_thresholds)
    changes: dict[str, dict[str, float]] = {}
    base_mask = np.ones(len(uids), dtype=bool) if train_mask is None else np.asarray(train_mask, dtype=bool)

    # Core caster (slot, ability_index) pairs to audit and quantile-match if drifted.
    # Ordered so each shared-slot primary spell is calibrated cleanly against its legal slot mask.
    cal_specs: tuple[tuple[str, tuple[int, ...], bool, dict[int, tuple[int, ...]], int, int], ...] = (
        ("Bio_Stimpack:Stimpack", (48, 51), True, {11: (0,)}, 11, 0),
        ("Stalker_Blink:Blink", (74,), True, {12: (13,)}, 12, 13),
        ("Adept_Shade:AdeptShade", (311,), False, {12: (14,)}, 12, 14),
        ("Reaper_KD8:KD8Charge", (49,), False, {12: (11,)}, 12, 11),
        ("Ghost:EMP", (50,), False, {11: (10,), 12: (8,), 13: (9,)}, 12, 8),
        ("Ghost:Snipe", (50,), False, {11: (10,), 12: (8,), 13: (9,)}, 13, 9),
        ("HT:PsiStorm", (75,), False, {12: (17,), 13: (18,)}, 12, 17),
        ("HT:Feedback", (75,), False, {12: (17,), 13: (18,)}, 13, 18),
        ("Sentry:GuardianShield", (77,), False, {11: (16,), 12: (15,)}, 11, 16),
        ("Sentry:ForceField", (77,), False, {11: (16,), 12: (15,)}, 12, 15),
        ("Ravager:CorrosiveBile", (688,), False, {12: (22,)}, 12, 22),
        ("Queen:Transfuse", (126,), False, {13: (23,)}, 13, 23),
        ("Infestor:FungalGrowth", (111,), False, {12: (24,), 13: (29,)}, 12, 24),
        ("Viper:Abduct", (499,), False, {12: (26,), 13: (25, 27)}, 13, 25),
        ("Viper:BlindingCloud", (499,), False, {12: (26,), 13: (25, 27)}, 12, 26),
        ("Lurker503:BurrowUp", (503,), False, {11: (4,)}, 11, 4),
    )

    for label, cuids, req_u0, slot_abs, sl, ab_idx in cal_specs:
        m = base_mask & np.isin(uids, list(cuids))
        if req_u0:
            m &= actor_feats[:, 34] > 0.5
        idx = np.flatnonzero(m)
        if len(idx) < 32:
            continue
        api_key = str(pcs.ABILITIES[ab_idx].base75689_api_id)
        old_tau = float(ref_thresholds.get(api_key, 0.08))
        lg_r = cal_ref[idx].copy()
        lg_c = cal_cand[idx].copy()
        for s_i in (11, 12, 13):
            if s_i not in slot_abs:
                lg_r[:, s_i] = -1e9
                lg_c[:, s_i] = -1e9
        p_r = _softmax_active_13_masked(lg_r)[:, sl - 1]
        p_c = _softmax_active_13_masked(lg_c)[:, sl - 1]
        r_rate = float((p_r >= old_tau).mean())
        c_rate = float((p_c >= old_tau).mean())
        if r_rate < 0.005:
            continue
        ratio = c_rate / max(r_rate, 1e-6)
        if abs(ratio - 1.0) <= drift_tol:
            continue
        q_val = float(np.quantile(p_c, max(0.001, min(0.999, 1.0 - r_rate))))
        lo_bound = max(min_tau, old_tau * 0.45)
        hi_mult = max_primary_spell_thr_ratio if api_key in UPWARD_THR_CAPPED_API_IDS else 4.50
        hi_bound = min(max_tau, float(int(old_tau * hi_mult * 10000.0)) / 10000.0)
        new_tau = round(max(lo_bound, min(hi_bound, q_val)), 4)
        out_thr[api_key] = new_tau
        changes[label] = {
            "api_id": int(api_key),
            "old_tau": round(old_tau, 4),
            "new_tau": new_tau,
            "ref_train_rate": round(r_rate, 4),
            "raw_cand_train_rate": round(c_rate, 4),
            "cal_cand_train_rate": round(float((p_c >= new_tau).mean()), 4),
        }
    return out_thr, changes


@torch.no_grad()
def evaluate_net_epoch_g4_v2(
    net: tv3.ProCombatV3Net,
    cal: dict[str, dict[str, float]],
    spell_thresholds: dict[str, float],
    live_tensors: dict[str, torch.Tensor],
    uids_np: np.ndarray,
    ref_eval: dict[str, Any],
    device: torch.device,
    *,
    ref_cal_logits: np.ndarray | None = None,
    train_mask_for_thr: np.ndarray | None = None,
    calibrate_thresholds: bool = False,
    fixedpt_eps: float = tv3.DEFAULT_FIXEDPT_EPS,
    min_loops: int = tv3.DEFAULT_MIN_LOOPS,
    thresholds: G4V2Thresholds = G4V2Thresholds(),
    pre_q_kite_wnd_floor: float = 39.5,
    pre_q_kite_cd_floor: float = 19.2,
    batch_size: int = 8192,
) -> dict[str, Any]:
    """Fast in-training GPU G1/G2/G4-v2 epoch check for Stage-2b epoch selection."""
    net.eval()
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
    n = int(len(uids_np))
    al_raw = np.zeros((n, pcs.NUM_ACTIONS), dtype=np.float32)
    ab_raw = np.zeros((n, net.num_abilities), dtype=np.float32)
    for s in range(0, n, batch_size):
        sl = slice(s, min(n, s + batch_size))
        inp = [live_tensors[k][sl].to(device, non_blocking=True) for k in keys]
        out = net.forward_adaptive(*inp, adaptive=True, fixedpt_eps=fixedpt_eps, min_loops=min_loops)
        al_raw[sl] = out["action_logits"].cpu().numpy()
        ab_raw[sl] = out["ability_logits"].cpu().numpy()

    race_np = live_tensors["race_idx"].cpu().numpy()
    af_np = live_tensors["actor_feats"].cpu().numpy()
    cal_logits = apply_calibration_np(al_raw, race_np, cal)
    eff_thr = dict(spell_thresholds)
    thr_changes: dict[str, Any] = {}
    if calibrate_thresholds and ref_cal_logits is not None:
        eff_thr, thr_changes = calibrate_spell_thresholds_vs_ref(
            cal_logits,
            ref_cal_logits,
            uids_np,
            af_np,
            spell_thresholds,
            train_mask=train_mask_for_thr,
            max_primary_spell_thr_ratio=thresholds.max_primary_spell_thr_ratio,
        )
    casters = evaluate_caster_triggers_np(cal_logits, ab_raw, uids_np, af_np, eff_thr)
    kiting = evaluate_kiting_np(cal_logits, race_np, af_np)

    # Pre-Q kiting uses slightly relaxed floors (Q-rerank adds ~+0.33 pp wnd / +0.41 pp cd).
    ep_thr = replace(
        thresholds,
        min_kite_wnd_pct=pre_q_kite_wnd_floor,
        min_kite_cd_pct=pre_q_kite_cd_floor,
    )
    cand_stub = {
        "fixedpt_eps": float(fixedpt_eps),
        "live_weight_norms": live_column_norms_v3(net),
        "q_rerank": {"beta_by_race": list(thresholds.expected_beta_by_race), "active_only": True},
        "spell_thresholds": dict(eff_thr),
        "casters": casters,
        "kiting_live_all": kiting,
    }
    scored = score_g1_g4_v2(cand_stub, ref_eval, thresholds=ep_thr)
    return {
        "all_passed": scored["all_passed"],
        "g4_v2_passed": scored["g4_v2_passed"],
        "g4_v3_passed": scored["g4_v3_passed"],
        "gates": scored["gates"],
        "failures": scored["failures"],
        "summary": scored["summary"],
        "spell_thresholds": eff_thr,
        "spell_threshold_changes": thr_changes,
        "ht_fb_win_ratio_pct": casters.get("HT_Storm", {}).get("ratio", {}).get("fb_win_pct", 0.0),
        "viper_bc_steal_ratio_pct": casters.get("Viper_Abduct", {}).get("ratio", {}).get("bc_steal_cond_pct", 0.0),
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ref-model", type=Path, required=True, help="Reference model (live ProCombat v4.1)")
    parser.add_argument("--candidates", type=Path, nargs="+", required=True, help="Candidate model bundle(s)")
    parser.add_argument("--labels", type=str, nargs="*", default=None, help="Optional short labels for candidates")
    parser.add_argument("--live-npz", type=Path, required=True, help="Verified live_v33_transitions.npz")
    parser.add_argument("--worker-v2-data-dir", type=Path, default=None, help="worker-v2 validation data dir")
    parser.add_argument("--out-json", type=Path, default=None, help="Optional JSON output report path")
    parser.add_argument("--cpu-threads", type=int, default=4)
    parser.add_argument("--device", default="auto")
    parser.add_argument(
        "--strict",
        action="store_true",
        help="Exit non-zero (2) if reference self-check or any candidate fails G1-G4 v3 gates",
    )
    args = parser.parse_args()

    if args.cpu_threads > 0:
        torch.set_num_threads(int(args.cpu_threads))
    device = (
        torch.device("cuda" if torch.cuda.is_available() else "cpu")
        if args.device == "auto"
        else torch.device(args.device)
    )

    raw_live = np.load(args.live_npz, allow_pickle=False)
    live_npz = {k: raw_live[k] for k in raw_live.files}
    thresholds = G4V3Thresholds()

    ref_eval = evaluate_bundle_on_live(
        args.ref_model, live_npz, device, worker_v2_data_dir=args.worker_v2_data_dir
    )
    ref_self = score_g1_g4_v2(ref_eval, ref_eval, thresholds=thresholds)

    labels = args.labels if args.labels and len(args.labels) == len(args.candidates) else [
        p.parent.name for p in args.candidates
    ]
    results: dict[str, Any] = {
        "thresholds": asdict(thresholds),
        "live_rows": int(len(live_npz["race_idx"])),
        "reference": {
            "label": args.ref_model.parent.name,
            "eval": ref_eval,
            "self_check": ref_self,
        },
        "candidates": {},
    }

    any_failed = not bool(ref_self["all_passed"])
    print(
        f"[REF {args.ref_model.parent.name} sha={ref_eval['model_sha256']}] "
        f"self_all_passed={ref_self['all_passed']} g4_v2={ref_self['g4_v2_passed']} "
        f"g4_v3={ref_self['g4_v3_passed']} eps={ref_eval['fixedpt_eps']:.2f} | "
        f"kite_wnd={ref_self['summary']['kite_wnd_pct']:.2f}% "
        f"kite_cd={ref_self['summary']['kite_cd_pct']:.2f}% "
        f"APA={ref_self['summary']['apa_pct']:.2f}% "
        f"corrQ={ref_eval['heldout_15pct'].get('corr_q_mc', 0.0):.4f}",
        flush=True,
    )
    if ref_self["failures"]:
        for fail in ref_self["failures"]:
            print(f"  REF_FAIL: {fail}", flush=True)
    for lbl, cpath in zip(labels, args.candidates):
        ceval = evaluate_bundle_on_live(
            cpath, live_npz, device, worker_v2_data_dir=args.worker_v2_data_dir
        )
        cscore = score_g1_g4_v2(ceval, ref_eval, thresholds=thresholds)
        results["candidates"][lbl] = {"eval": ceval, "score": cscore}
        if not cscore["all_passed"]:
            any_failed = True
        print(
            f"[CAND {lbl} sha={ceval['model_sha256']}] "
            f"all_passed={cscore['all_passed']} g4_v2={cscore['g4_v2_passed']} "
            f"g4_v3={cscore['g4_v3_passed']} eps={ceval['fixedpt_eps']:.2f} | "
            f"jsd14={cscore['summary']['live_jsd14_bits']:.5f} "
            f"jsd10_rr={cscore['summary']['live_jsd10_rr_bits']} "
            f"kite_wnd={cscore['summary']['kite_wnd_pct']:.2f}% "
            f"kite_cd={cscore['summary']['kite_cd_pct']:.2f}% "
            f"APA={cscore['summary']['apa_pct']:.2f}% ({cscore['summary']['apa_delta_pp']:+.2f}pp) "
            f"corrQ={ceval['heldout_15pct'].get('corr_q_mc', 0.0):.4f}",
            flush=True,
        )
        if cscore["failures"]:
            for fail in cscore["failures"]:
                print(f"  FAIL: {fail}", flush=True)

    if args.out_json is not None:
        args.out_json.parent.mkdir(parents=True, exist_ok=True)
        args.out_json.write_text(json.dumps(results, indent=2, allow_nan=False) + "\n")

    if args.strict and any_failed:
        sys.exit(2)


if __name__ == "__main__":
    main()
