"""Offline M1-M4 promotion audit and pro-corpus calibration check for MacroMeta (v5/v6).

Performs ZERO SC2 launches and enforces strict zero-leakage offline evaluation on
held-out `val_pro` (`split == 1`, `source == 0`) with finer time buckets
(`0-5m`, `5-10m`, `10-15m`, `15m+`) and `matchup x own_strategy x opp_strategy`
stratification:
  - M1 (Late-Game Calibration & Eco Drift):
      * 15m+ intent ECE <= 0.040
      * 15m+ comp ECE <= 0.035
      * 15m+ max(ht_storm_archon ECE, liberator ECE) <= 0.055
      * |15m+ eco_gas bias| <= 0.012
      * 10-15m research AUROC >= 0.760
  - M2 (Posture / Intent Non-Collapse & Zero Dead Classes):
      * min(PvT posture acc, PvP posture acc) >= 0.780
      * two-base-timing recall >= 0.350 and defensive-anti-allin recall >= 0.450
      * zero dead classes (every declared posture/intent class has train>0 and val>0)
  - M3 (Stratified Strategy Coverage & Rare-Comp AP):
      * Across all matchup x own_strat x opp_strat cells with train>=500, val>=100,
        and val_games>=3: max(comp ECE) <= 0.120 and min(comp AUROC) >= 0.760
      * Rare-comp macro AP over (battlecruiser, disruptor, phoenix, broodlord, liberator)
        >= ref_ap + 0.060 when --ref-bundle is given, else >= 0.380
  - M4 (Zero Leakage, Bundle Budget & Golden/NumPy Export Parity):
      * Fail-closed split & leakage_audit guard (0 test/reserved/HSC28/2026/blind)
      * validate_macro_bundle pass, JSON <= 320 KB, finite predictions,
        NumPy/PyTorch & golden_vectors parity <= 1e-4
"""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

import numpy as np
import torch

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
for _p in (str(HERE), str(REPO / "tools")):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import train_pro_macro_meta as TMM

TIME_BUCKETS: tuple[tuple[str, int, int], ...] = (
    ("0-5m", 0, 6720),
    ("5-10m", 6720, 13440),
    ("10-15m", 13440, 20160),
    ("15m+", 20160, 10**9),
)

RARE_COMP_HEADS: tuple[str, ...] = (
    "battlecruiser",
    "disruptor",
    "phoenix",
    "broodlord",
    "liberator",
)

LEAKAGE_AUDIT_KEYS: tuple[str, ...] = (
    "test_origins",
    "reserved_origins",
    "hsc28_origins",
    "year_2026_plus",
    "blind_origins",
)


@dataclass(frozen=True)
class MacroAuditThresholds:
    """Fail-closed M1-M4 acceptance thresholds on held-out val_pro."""

    # M1: late-game calibration & eco drift
    max_15m_intent_ece: float = 0.040
    max_15m_comp_ece: float = 0.035
    max_15m_ht_lib_ece: float = 0.055
    max_15m_eco_gas_abs_bias: float = 0.012
    min_10_15m_research_auc: float = 0.760
    # M2: posture / intent non-collapse
    min_pvt_pvp_posture_acc: float = 0.780
    min_two_base_timing_recall: float = 0.350
    min_defensive_anti_allin_recall: float = 0.450
    require_zero_dead_classes: bool = True
    # M3: stratified strategy coverage & rare-comp discrimination
    strat_cell_min_train: int = 500
    strat_cell_min_val: int = 100
    strat_cell_min_val_games: int = 3
    max_strat_cell_comp_ece: float = 0.120
    min_strat_cell_comp_auc: float = 0.760
    min_rare_comp_macro_ap_abs: float = 0.380
    min_rare_comp_macro_ap_gain: float = 0.060
    # M4: bundle integrity, size & parity
    max_bundle_kb: float = 320.0
    max_parity_diff: float = 1e-4
    max_live_trace_z_shift: float = 3.5


def average_precision_score(y_true: np.ndarray, y_score: np.ndarray) -> float:
    """Exact pure-NumPy average precision (area under precision-recall curve)."""
    yt = np.asarray(y_true, dtype=np.float64) > 0.5
    n_pos = int(yt.sum())
    if n_pos <= 0:
        return 0.0
    ys = np.asarray(y_score, dtype=np.float64)
    order = np.argsort(-ys, kind="mergesort")
    yt_sorted = yt[order]
    tp = np.cumsum(yt_sorted, dtype=np.float64)
    ranks = np.arange(1, len(yt_sorted) + 1, dtype=np.float64)
    prec = tp / ranks
    return float(prec[yt_sorted].sum() / float(n_pos))


def _np_softmax_2d(logits: np.ndarray) -> np.ndarray:
    m = logits.max(axis=1, keepdims=True)
    e = np.exp(np.clip(logits - m, -60.0, 60.0))
    return e / np.maximum(e.sum(axis=1, keepdims=True), 1e-12)


def _np_sigmoid(logits: np.ndarray) -> np.ndarray:
    return 1.0 / (1.0 + np.exp(-np.clip(logits, -60.0, 60.0)))


def _safe_corr(a: np.ndarray, b: np.ndarray) -> float:
    if len(a) < 2 or float(np.std(a)) < 1e-8 or float(np.std(b)) < 1e-8:
        return 0.0
    return float(np.corrcoef(a, b)[0, 1])


def _bucket_indices(ticks: np.ndarray) -> np.ndarray:
    bidx = np.full((len(ticks),), len(TIME_BUCKETS) - 1, dtype=np.int64)
    for i, (_, lo, hi) in enumerate(TIME_BUCKETS):
        m = (ticks >= lo) & (ticks < hi)
        bidx[m] = i
    return bidx


def _extract_ticks(data: dict[str, np.ndarray]) -> np.ndarray:
    if "tick" in data:
        return np.asarray(data["tick"], dtype=np.int64)
    # Reconstruct from log_tick feature col 7: log1p(tick / 1344.0) / 3.0
    log_tick = np.asarray(data["X"][:, 7], dtype=np.float64)
    return np.rint(1344.0 * np.expm1(3.0 * log_tick)).astype(np.int64)


def verify_macro_dataset_leakage(
    data: dict[str, np.ndarray],
    *,
    dataset_path: Path | None = None,
    summary_json: Path | None = None,
) -> dict[str, Any]:
    """Fail-closed split and origin-leakage check for MacroMeta datasets."""
    issues: list[str] = []
    if "split" not in data:
        raise ValueError("MacroMeta dataset missing required 'split' array")
    split = np.asarray(data["split"])
    uniq_splits = sorted(int(v) for v in np.unique(split).tolist())
    bad_splits = [s for s in uniq_splits if s not in (0, 1)]
    if bad_splits:
        issues.append(f"unexpected split values {bad_splits} (only 0=train, 1=validation allowed)")

    src = np.asarray(data["source"]) if "source" in data else np.zeros_like(split)
    val_pro_count = int(((split == 1) & (src == 0)).sum())
    if val_pro_count == 0:
        issues.append("val_pro (split==1 & source==0) has 0 rows")

    resolved_summary: Path | None = summary_json
    if resolved_summary is None and dataset_path is not None:
        cand = dataset_path.with_name(f"{dataset_path.stem}_summary.json")
        if cand.is_file():
            resolved_summary = cand
    elif resolved_summary is not None and not resolved_summary.is_file():
        raise ValueError(f"Requested summary_json not found: {resolved_summary}")

    summary_audit: dict[str, int] | None = None
    if resolved_summary is not None:
        sdoc = json.loads(resolved_summary.read_text(encoding="utf-8"))
        la = sdoc.get("leakage_audit")
        if not isinstance(la, dict):
            issues.append(f"summary {resolved_summary.name} missing leakage_audit block")
        else:
            summary_audit = {}
            for k in LEAKAGE_AUDIT_KEYS:
                if k not in la:
                    issues.append(f"summary leakage_audit missing key '{k}'")
                    continue
                val = int(la[k])
                summary_audit[k] = val
                if val != 0:
                    issues.append(f"leakage detected in {resolved_summary.name}: {k}={val}")

    return {
        "passed": len(issues) == 0,
        "issues": issues,
        "unique_splits": uniq_splits,
        "val_pro_rows": val_pro_count,
        "summary_path": str(resolved_summary) if resolved_summary is not None else None,
        "summary_leakage_audit": summary_audit,
    }


def _apply_phase_or_global_multiclass(
    logits: np.ndarray,
    bucket_idx: np.ndarray,
    cal: dict[str, Any],
    *,
    global_key: str,
    phase_key: str,
    matchup_idx: np.ndarray | None = None,
    matchup_key: str | None = None,
) -> np.ndarray:
    if phase_key in cal and cal[phase_key] is not None:
        temps = np.asarray(cal[phase_key], dtype=np.float32)
        t_row = np.maximum(temps[np.clip(bucket_idx, 0, len(temps) - 1)], 1e-4)
    else:
        t_row = np.full((len(logits),), max(1e-4, float(cal[global_key])), dtype=np.float32)
    if matchup_idx is not None and matchup_key and cal.get(matchup_key) is not None:
        m_temps = np.asarray(cal[matchup_key], dtype=np.float32)
        known = (matchup_idx >= 0) & (matchup_idx < len(m_temps))
        if known.any():
            t_row = t_row.copy()
            t_row[known] = t_row[known] * np.maximum(m_temps[matchup_idx[known]], 1e-4)
    return _np_softmax_2d(logits / t_row[:, None])


def _apply_phase_or_global_multilabel(
    logits: np.ndarray,
    bucket_idx: np.ndarray,
    cal: dict[str, Any],
    *,
    global_key: str,
    phase_temp_key: str,
    phase_bias_key: str | None = None,
    matchup_idx: np.ndarray | None = None,
    matchup_temp_key: str | None = None,
    matchup_bias_key: str | None = None,
) -> np.ndarray:
    if phase_temp_key in cal and cal[phase_temp_key] is not None:
        temps = np.asarray(cal[phase_temp_key], dtype=np.float32)
        idx = np.clip(bucket_idx, 0, temps.shape[0] - 1)
        scaled = logits / np.maximum(temps[idx], 1e-4)
        if phase_bias_key and phase_bias_key in cal and cal[phase_bias_key] is not None:
            biases = np.asarray(cal[phase_bias_key], dtype=np.float32)
            scaled = scaled + biases[idx]
    else:
        temps = np.asarray(cal[global_key], dtype=np.float32)
        scaled = logits / np.maximum(temps[None, :], 1e-4)
    if matchup_idx is not None and matchup_temp_key and cal.get(matchup_temp_key) is not None:
        m_temps = np.asarray(cal[matchup_temp_key], dtype=np.float32)
        known = (matchup_idx >= 0) & (matchup_idx < m_temps.shape[0])
        if known.any():
            scaled = scaled.copy()
            mk = matchup_idx[known]
            scaled[known] = scaled[known] / np.maximum(m_temps[mk], 1e-4)
            if matchup_bias_key and cal.get(matchup_bias_key) is not None:
                m_biases = np.asarray(cal[matchup_bias_key], dtype=np.float32)
                scaled[known] = scaled[known] + m_biases[mk]
    return _np_sigmoid(scaled)


@torch.no_grad()
def _predict_macro_batched(
    bundle: dict[str, Any],
    x_raw: np.ndarray,
    ticks: np.ndarray,
    *,
    batch_size: int = 4096,
    device: torch.device | None = None,
) -> dict[str, np.ndarray]:
    """Run exact batched MacroMeta inference matching reference_macro_forward / Rust."""
    dev = device if device is not None else torch.device("cpu")
    net = TMM.load_macro_net_from_bundle(bundle).to(dev)
    net.eval()

    mean = np.asarray(bundle["norm"]["mean"], dtype=np.float32)
    inv_std = np.asarray(bundle["norm"]["inv_std"], dtype=np.float32)
    x_clean = np.where(np.isfinite(x_raw), x_raw, 0.0).astype(np.float32)
    x_norm = (x_clean - mean[None, :]) * inv_std[None, :]

    max_loops = int(bundle["dims"]["max_loops"])
    ae = bundle["adaptive_exit"]
    kl_thresh = float(ae["kl_thresh"])
    min_loops = int(ae["min_loops"])
    fixedpt_eps = float(ae.get("fixedpt_eps", 0.0))

    n = len(x_norm)
    pl_list: list[np.ndarray] = []
    tl_list: list[np.ndarray] = []
    il_list: list[np.ndarray] = []
    q_list: list[np.ndarray] = []
    v_list: list[np.ndarray] = []
    rl_list: list[np.ndarray] = []
    cl_list: list[np.ndarray] = []
    el_list: list[np.ndarray] = []
    itl_list: list[np.ndarray] = []
    eco_list: list[np.ndarray] = []
    loops_list: list[np.ndarray] = []

    has_strat = net.strat_h > 0
    has_v4 = net.num_intel > 0 and net.num_eco_targets > 0

    for i0 in range(0, n, batch_size):
        xb = torch.from_numpy(x_norm[i0 : i0 + batch_size]).to(dev)
        pl, tl, il, z, loops_used = TMM._infer_adaptive_batch(
            net,
            xb,
            max_loops=max_loops,
            kl_thresh=kl_thresh,
            min_loops=min_loops,
            fixedpt_eps=fixedpt_eps,
        )
        qb, vb = net.critic_from_z(z)
        pl_list.append(pl.cpu().numpy())
        tl_list.append(tl.cpu().numpy())
        il_list.append(il.cpu().numpy())
        q_list.append(qb.cpu().numpy())
        v_list.append(vb.cpu().numpy())
        loops_list.append(loops_used.cpu().numpy())
        if has_v4:
            rl, cl, el, itl, eco = net.strat_and_intel_from_z(z)
            rl_list.append(rl.cpu().numpy())
            cl_list.append(cl.cpu().numpy())
            el_list.append(el.cpu().numpy())
            itl_list.append(itl.cpu().numpy())
            eco_list.append(np.clip(eco.cpu().numpy(), 0.0, TMM.ECO_TARGET_CLAMP_MAX))
        elif has_strat:
            rl, cl, el = net.strat_from_z(z)
            rl_list.append(rl.cpu().numpy())
            cl_list.append(cl.cpu().numpy())
            el_list.append(el.cpu().numpy())

    pl_all = np.concatenate(pl_list, axis=0)
    tl_all = np.concatenate(tl_list, axis=0)
    il_all = np.concatenate(il_list, axis=0)
    q_all = np.concatenate(q_list, axis=0)
    v_all = np.concatenate(v_list, axis=0)
    loops_all = np.concatenate(loops_list, axis=0)

    bidx = _bucket_indices(ticks)
    mu_idx = TMM._matchup_indices_from_x(x_clean) if int(bundle.get("schema", 0)) >= 9 else None
    cal = bundle["calibration"]
    out: dict[str, np.ndarray] = {
        "posture_logits": pl_all,
        "threat_logits": tl_all,
        "intent_logits": il_all,
        "posture_probs": _apply_phase_or_global_multiclass(
            pl_all,
            bidx,
            cal,
            global_key="posture_temp",
            phase_key="phase_posture_temps",
            matchup_idx=mu_idx,
            matchup_key="matchup_posture_temps",
        ),
        "threat_probs": _apply_phase_or_global_multilabel(
            tl_all,
            bidx,
            cal,
            global_key="threat_temps",
            phase_temp_key="phase_threat_temps",
            matchup_idx=mu_idx,
            matchup_temp_key="matchup_threat_temps",
        ),
        "intent_probs": _apply_phase_or_global_multiclass(
            il_all,
            bidx,
            cal,
            global_key="intent_temp",
            phase_key="phase_intent_temps",
            matchup_idx=mu_idx,
            matchup_key="matchup_intent_temps",
        ),
        "q_values": q_all,
        "v_values": v_all,
        "loops_used": loops_all,
    }
    if has_strat:
        rl_all = np.concatenate(rl_list, axis=0)
        cl_all = np.concatenate(cl_list, axis=0)
        el_all = np.concatenate(el_list, axis=0)
        out["research_logits"] = rl_all
        out["comp_logits"] = cl_all
        out["endgame_logits"] = el_all
        out["research_probs"] = _apply_phase_or_global_multilabel(
            rl_all,
            bidx,
            cal,
            global_key="research_temps",
            phase_temp_key="phase_research_temps",
            phase_bias_key="phase_research_biases",
            matchup_idx=mu_idx,
            matchup_temp_key="matchup_research_temps",
            matchup_bias_key="matchup_research_biases",
        )
        out["comp_probs"] = _apply_phase_or_global_multilabel(
            cl_all,
            bidx,
            cal,
            global_key="comp_temps",
            phase_temp_key="phase_comp_temps",
            phase_bias_key="phase_comp_biases",
            matchup_idx=mu_idx,
            matchup_temp_key="matchup_comp_temps",
            matchup_bias_key="matchup_comp_biases",
        )
        out["endgame_probs"] = _apply_phase_or_global_multilabel(
            el_all,
            bidx,
            cal,
            global_key="endgame_temps",
            phase_temp_key="phase_endgame_temps",
            phase_bias_key="phase_endgame_biases",
            matchup_idx=mu_idx,
            matchup_temp_key="matchup_endgame_temps",
            matchup_bias_key="matchup_endgame_biases",
        )
    if has_v4:
        itl_all = np.concatenate(itl_list, axis=0)
        eco_all = np.concatenate(eco_list, axis=0)
        out["intel_logits"] = itl_all
        out["intel_probs"] = _apply_phase_or_global_multilabel(
            itl_all,
            bidx,
            cal,
            global_key="intel_temps",
            phase_temp_key="phase_intel_temps",
            phase_bias_key="phase_intel_biases",
            matchup_idx=mu_idx,
            matchup_temp_key="matchup_intel_temps",
            matchup_bias_key="matchup_intel_biases",
        )
        out["eco_targets"] = eco_all
    return out


def _multilabel_summary(
    y_true: np.ndarray,
    probs: np.ndarray,
    mask: np.ndarray,
    names: list[str],
    row_sel: np.ndarray,
) -> dict[str, Any]:
    per_head: dict[str, dict[str, float | int]] = {}
    aucs: list[float] = []
    aps: list[float] = []
    eces: list[float] = []
    for k, name in enumerate(names):
        mk = row_sel & (mask[:, k] if mask.ndim == 2 else mask)
        n_k = int(mk.sum())
        if n_k == 0:
            continue
        yt = y_true[mk, k]
        yp = probs[mk, k]
        pos = int((yt > 0.5).sum())
        ece = float(TMM.binary_ece(yt, yp))
        bias = float(yp.mean() - yt.mean())
        rec: dict[str, float | int] = {
            "n": n_k,
            "pos": pos,
            "pos_rate": round(float(pos / n_k), 5),
            "ece": round(ece, 5),
            "bias": round(bias, 5),
        }
        eces.append(ece)
        if 0 < pos < n_k:
            auc = float(TMM.roc_auc_score(yt, yp))
            ap = average_precision_score(yt, yp)
            rec["auc"] = round(auc, 5)
            rec["ap"] = round(ap, 5)
            aucs.append(auc)
            aps.append(ap)
        per_head[name] = rec
    return {
        "macro_auc": round(float(np.mean(aucs)), 5) if aucs else None,
        "macro_ap": round(float(np.mean(aps)), 5) if aps else None,
        "mean_ece": round(float(np.mean(eces)), 5) if eces else None,
        "per_head": per_head,
    }


def _eco_summary(
    y_true: np.ndarray,
    y_pred: np.ndarray,
    mask: np.ndarray,
    names: list[str],
    row_sel: np.ndarray,
) -> dict[str, Any]:
    per_head: dict[str, dict[str, float | int]] = {}
    maes: list[float] = []
    r2s: list[float] = []
    for k, name in enumerate(names):
        mk = row_sel & mask[:, k]
        n_k = int(mk.sum())
        if n_k == 0:
            continue
        yt = y_true[mk, k].astype(np.float64)
        yp = y_pred[mk, k].astype(np.float64)
        mae = float(np.mean(np.abs(yp - yt)))
        bias = float(np.mean(yp - yt))
        ss_res = float(np.sum((yp - yt) ** 2))
        ss_tot = float(np.sum((yt - yt.mean()) ** 2))
        r2 = float(1.0 - ss_res / ss_tot) if ss_tot > 1e-12 else 0.0
        maes.append(mae)
        r2s.append(r2)
        per_head[name] = {
            "n": n_k,
            "true_mean": round(float(yt.mean()), 5),
            "pred_mean": round(float(yp.mean()), 5),
            "mae": round(mae, 5),
            "bias": round(bias, 5),
            "r2": round(r2, 5),
        }
    return {
        "mean_mae": round(float(np.mean(maes)), 5) if maes else None,
        "mean_r2": round(float(np.mean(r2s)), 5) if r2s else None,
        "per_head": per_head,
    }


def _class_recall_table(
    y_true: np.ndarray,
    y_pred: np.ndarray,
    names: list[str],
    y_train: np.ndarray | None = None,
) -> dict[str, dict[str, float | int]]:
    out: dict[str, dict[str, float | int]] = {}
    for c, name in enumerate(names):
        gt = y_true == c
        pr = y_pred == c
        tp = int((gt & pr).sum())
        supp = int(gt.sum())
        pred_n = int(pr.sum())
        tr_n = int((y_train == c).sum()) if y_train is not None else -1
        rec = float(tp / supp) if supp > 0 else 0.0
        prec = float(tp / pred_n) if pred_n > 0 else 0.0
        f1 = (2.0 * prec * rec / (prec + rec)) if (prec + rec) > 0 else 0.0
        out[name] = {
            "train_n": tr_n,
            "val_n": supp,
            "pred_n": pred_n,
            "recall": round(rec, 5),
            "precision": round(prec, 5),
            "f1": round(f1, 5),
        }
    return out


def _check_macro_parity(
    bundle: dict[str, Any],
    x_val: np.ndarray,
    preds_val: dict[str, np.ndarray],
    *,
    golden_json: Path | None = None,
    n_sample_check: int = 16,
) -> dict[str, Any]:
    """Verify exact NumPy/Rust reference parity against PyTorch + golden vectors."""
    max_diff = 0.0
    worst_key = ""
    checked_samples = 0

    if len(x_val) > 0:
        idx = np.linspace(0, len(x_val) - 1, min(n_sample_check, len(x_val)), dtype=np.int64)
        for i in idx:
            ref = TMM.reference_macro_forward(bundle, x_val[i], adaptive=True)
            for k in (
                "posture_logits",
                "threat_logits",
                "intent_logits",
                "q_values",
                "research_logits",
                "comp_logits",
                "endgame_logits",
                "intel_logits",
                "eco_targets",
            ):
                if k in ref and k in preds_val:
                    d = float(np.max(np.abs(np.asarray(ref[k], dtype=np.float64) - preds_val[k][i])))
                    if d > max_diff:
                        max_diff = d
                        worst_key = f"sample.{k}"
            dv = abs(float(ref["v_value"]) - float(preds_val["v_values"][i]))
            if dv > max_diff:
                max_diff = dv
                worst_key = "sample.v_value"
            checked_samples += 1

    golden_checked = 0
    golden_max_diff = 0.0
    golden_expected_nonempty = False
    if golden_json is not None and golden_json.is_file():
        golden_expected_nonempty = True
        gdoc = json.loads(golden_json.read_text(encoding="utf-8"))
        vectors = gdoc.get("cases", gdoc.get("vectors", gdoc if isinstance(gdoc, list) else []))
        for row in vectors:
            x_in = row.get("x", row.get("x_raw", row.get("input")))
            if x_in is None:
                continue
            ref = TMM.reference_macro_forward(bundle, x_in, adaptive=True)
            exp = row.get("expected_adaptive", row.get("expected", row.get("output", row)))
            for k in (
                "posture_probs",
                "threat_probs",
                "intent_probs",
                "q_values",
                "reranked_intent_probs",
                "research_probs",
                "comp_probs",
                "endgame_probs",
                "intel_probs",
                "eco_targets",
            ):
                if k in ref and k in exp:
                    d = float(
                        np.max(
                            np.abs(
                                np.asarray(ref[k], dtype=np.float64)
                                - np.asarray(exp[k], dtype=np.float64)
                            )
                        )
                    )
                    if d > golden_max_diff:
                        golden_max_diff = d
                    if d > max_diff:
                        max_diff = d
                        worst_key = f"golden.{k}"
            if "v_value" in ref and "v_value" in exp:
                dv = abs(float(ref["v_value"]) - float(exp["v_value"]))
                if dv > golden_max_diff:
                    golden_max_diff = dv
                if dv > max_diff:
                    max_diff = dv
                    worst_key = "golden.v_value"
            golden_checked += 1

    return {
        "checked_val_samples": checked_samples,
        "checked_golden_vectors": golden_checked,
        "golden_file_present": golden_expected_nonempty,
        "golden_max_diff": round(golden_max_diff, 8),
        "max_abs_diff": round(max_diff, 8),
        "worst_field": worst_key,
    }


def _check_live_trace_parity(
    bundle: dict[str, Any],
    live_trace_npz: Path,
) -> dict[str, Any]:
    raw = np.load(live_trace_npz, allow_pickle=False)
    x_live = np.asarray(raw["X"], dtype=np.float32)
    finite_ok = bool(np.isfinite(x_live).all())
    mean = np.asarray(bundle["norm"]["mean"], dtype=np.float64)
    inv_std = np.asarray(bundle["norm"]["inv_std"], dtype=np.float64)
    if x_live.shape[1] != len(mean):
        raise ValueError(f"live_trace feature dim {x_live.shape[1]} != bundle {len(mean)}")
    z = (np.where(np.isfinite(x_live), x_live, 0.0) - mean[None, :]) * inv_std[None, :]
    col_abs_mean = np.abs(z.mean(axis=0))
    worst_i = int(np.argmax(col_abs_mean))
    fnames = bundle.get("feature_names", [])
    worst_name = str(fnames[worst_i]) if worst_i < len(fnames) else f"col_{worst_i}"
    return {
        "rows": int(len(x_live)),
        "finite": finite_ok,
        "max_abs_z_mean": round(float(col_abs_mean[worst_i]), 5),
        "worst_feature": worst_name,
    }


def evaluate_macro_bundle(
    bundle_path: Path,
    dataset_path: Path,
    *,
    summary_json: Path | None = None,
    golden_json: Path | None = None,
    live_trace_npz: Path | None = None,
    batch_size: int = 4096,
    device: torch.device | None = None,
) -> dict[str, Any]:
    """Run full stratified held-out val_pro evaluation for a MacroMeta JSON bundle."""
    raw_bytes = bundle_path.read_bytes()
    bundle_sha = hashlib.sha256(raw_bytes).hexdigest()[:12]
    bundle_kb = len(raw_bytes) / 1024.0
    bundle = json.loads(raw_bytes.decode("utf-8"))
    TMM.validate_macro_bundle(bundle)

    raw_npz = np.load(dataset_path, allow_pickle=False)
    data = {k: raw_npz[k] for k in raw_npz.files}
    leakage = verify_macro_dataset_leakage(
        data, dataset_path=dataset_path, summary_json=summary_json
    )

    split = np.asarray(data["split"])
    src = np.asarray(data["source"]) if "source" in data else np.zeros_like(split)
    tr_pro = (split == 0) & (src == 0)
    va_pro = (split == 1) & (src == 0)

    x_all = np.asarray(data["X"], dtype=np.float32)
    b_dim = int(bundle["feature_dim"])
    if x_all.shape[1] < b_dim:
        raise ValueError(
            f"Dataset feature_dim={x_all.shape[1]} < bundle feature_dim={b_dim}"
        )
    if x_all.shape[1] > b_dim:
        ds_fnames = [str(v) for v in data["feature_names"].tolist()] if "feature_names" in data else []
        b_fnames = [str(v) for v in (bundle.get("feature_names") or [])]
        if ds_fnames and b_fnames and ds_fnames[:b_dim] != b_fnames:
            raise ValueError(
                f"Dataset feature prefix mismatch for cross-schema ref eval ({x_all.shape[1]} -> {b_dim})"
            )
        x_all = x_all[:, :b_dim]

    ticks_all = _extract_ticks(data)
    x_va = x_all[va_pro]
    ticks_va = ticks_all[va_pro]
    if int(bundle.get("schema", 0)) >= TMM.SCHEMA_VERSION_V7 and "done" in data:
        dev_r = device if device is not None else torch.device("cuda" if torch.cuda.is_available() else "cpu")
        net_r = TMM.load_macro_net_from_bundle(bundle).to(dev_r).eval()
        ae_r = bundle["adaptive_exit"]
        x_va = TMM.rollout_prev_posture_features(
            net_r,
            x_va,
            np.asarray(data["done"][va_pro], dtype=np.bool_),
            ticks_va,
            np.asarray(bundle["norm"]["mean"], dtype=np.float32),
            np.asarray(bundle["norm"]["inv_std"], dtype=np.float32),
            max_loops=int(bundle["dims"]["max_loops"]),
            kl_thresh=float(ae_r.get("kl_thresh", 0.0)),
            min_loops=int(ae_r.get("min_loops", 1)),
            fixedpt_eps=float(ae_r.get("fixedpt_eps", 0.0)),
            device=dev_r,
        )
    preds = _predict_macro_batched(bundle, x_va, ticks_va, batch_size=batch_size, device=device)

    all_finite = all(bool(np.isfinite(v).all()) for v in preds.values())

    # Compute exact MC returns on full dataset, then slice to val_pro
    mc_va: np.ndarray | None = None
    if all(k in data for k in ("r_step", "done")):
        _, _, _, _, mc_all = TMM.compute_nstep_and_mc_returns(
            np.asarray(data["r_step"], dtype=np.float32),
            np.asarray(data["done"], dtype=np.bool_),
        )
        mc_va = mc_all[va_pro]

    y_post_all = np.asarray(data["y_posture"], dtype=np.int64)
    y_int_all = np.asarray(data["y_intent"], dtype=np.int64)
    y_post_va = y_post_all[va_pro]
    y_int_va = y_int_all[va_pro]
    y_post_tr = y_post_all[tr_pro]
    y_int_tr = y_int_all[tr_pro]

    post_names = [str(s) for s in data.get("posture_names", bundle.get("posture_names", []))]
    int_names = [str(s) for s in data.get("intent_names", bundle.get("intent_names", []))]
    res_names = [str(s) for s in bundle.get("research_names", [])]
    cmp_names = [str(s) for s in bundle.get("comp_names", [])]
    end_names = [str(s) for s in bundle.get("endgame_names", [])]
    itl_names = [str(s) for s in bundle.get("intel_names", [])]
    eco_names = [str(s) for s in bundle.get("eco_target_names", [])]

    y_res_va = np.asarray(data["y_research"][va_pro], dtype=np.float32) if "y_research" in data else None
    if "y_research_mask" in data:
        m_res_va = np.asarray(data["y_research_mask"][va_pro], dtype=np.bool_)
    elif "y_research_valid" in data:
        m_res_va = np.asarray(data["y_research_valid"][va_pro], dtype=np.bool_)
    else:
        m_res_va = None
    y_cmp_va = np.asarray(data["y_comp"][va_pro], dtype=np.float32) if "y_comp" in data else None
    m_cmp_va = np.asarray(data["y_comp_mask"][va_pro], dtype=np.bool_) if "y_comp_mask" in data else None
    y_end_va = np.asarray(data["y_endgame"][va_pro], dtype=np.float32) if "y_endgame" in data else None
    m_end_va = np.asarray(data["y_endgame_mask"][va_pro], dtype=np.bool_) if "y_endgame_mask" in data else None
    y_itl_va = np.asarray(data["y_intel"][va_pro], dtype=np.float32) if "y_intel" in data else None
    m_itl_va = np.asarray(data["y_intel_mask"][va_pro], dtype=np.bool_) if "y_intel_mask" in data else None
    y_eco_va = np.asarray(data["y_eco_targets"][va_pro], dtype=np.float32) if "y_eco_targets" in data else None
    m_eco_va = np.asarray(data["y_eco_target_mask"][va_pro], dtype=np.bool_) if "y_eco_target_mask" in data else None
    if y_eco_va is not None and m_eco_va is not None and eco_names and y_eco_va.shape[1] > len(eco_names):
        y_eco_va = y_eco_va[:, : len(eco_names)]
        m_eco_va = m_eco_va[:, : len(eco_names)]

    p_post = preds["posture_probs"]
    p_int = preds["intent_probs"]
    pred_post = p_post.argmax(axis=1)
    pred_int = p_int.argmax(axis=1)
    q_taken = preds["q_values"][np.arange(len(y_int_va)), y_int_va]

    def _eval_subset(sel: np.ndarray) -> dict[str, Any]:
        n_sub = int(sel.sum())
        if n_sub == 0:
            return {"n": 0}
        rec: dict[str, Any] = {
            "n": n_sub,
            "posture_acc": round(float((pred_post[sel] == y_post_va[sel]).mean()), 5),
            "posture_ece": round(float(TMM.multiclass_ece(y_post_va[sel], p_post[sel])), 5),
            "intent_acc": round(float((pred_int[sel] == y_int_va[sel]).mean()), 5),
            "intent_ece": round(float(TMM.multiclass_ece(y_int_va[sel], p_int[sel])), 5),
            "mean_loops": round(float(preds["loops_used"][sel].mean()), 4),
        }
        if mc_va is not None:
            rec["corr_q_mc"] = round(_safe_corr(q_taken[sel], mc_va[sel]), 5)
        if y_res_va is not None and m_res_va is not None and "research_probs" in preds:
            rec["research"] = _multilabel_summary(
                y_res_va, preds["research_probs"], m_res_va, res_names, sel
            )
        if y_cmp_va is not None and m_cmp_va is not None and "comp_probs" in preds:
            rec["comp"] = _multilabel_summary(
                y_cmp_va, preds["comp_probs"], m_cmp_va, cmp_names, sel
            )
        if y_end_va is not None and m_end_va is not None and "endgame_probs" in preds:
            rec["endgame"] = _multilabel_summary(
                y_end_va, preds["endgame_probs"], m_end_va, end_names, sel
            )
        if y_itl_va is not None and m_itl_va is not None and "intel_probs" in preds:
            rec["intel"] = _multilabel_summary(
                y_itl_va, preds["intel_probs"], m_itl_va, itl_names, sel
            )
        if y_eco_va is not None and m_eco_va is not None and "eco_targets" in preds:
            rec["eco"] = _eco_summary(
                y_eco_va, preds["eco_targets"], m_eco_va, eco_names, sel
            )
        return rec

    all_sel = np.ones((len(x_va),), dtype=np.bool_)
    overall = _eval_subset(all_sel)
    by_time_bucket = {
        bname: _eval_subset((ticks_va >= lo) & (ticks_va < hi))
        for bname, lo, hi in TIME_BUCKETS
    }

    posture_classes = _class_recall_table(y_post_va, pred_post, post_names, y_post_tr)
    intent_classes = _class_recall_table(y_int_va, pred_int, int_names, y_int_tr)

    by_matchup: dict[str, dict[str, Any]] = {}
    if "matchup_id" in data and "matchup_names" in data:
        mu_names = [str(s) for s in data["matchup_names"]]
        mu_va = np.asarray(data["matchup_id"][va_pro], dtype=np.int64)
        for mi, mname in enumerate(mu_names):
            msel = mu_va == mi
            if int(msel.sum()) > 0:
                by_matchup[mname] = {
                    "n": int(msel.sum()),
                    "posture_acc": round(float((pred_post[msel] == y_post_va[msel]).mean()), 5),
                    "intent_acc": round(float((pred_int[msel] == y_int_va[msel]).mean()), 5),
                }

    # Stratified matchup x own_strategy x opp_strategy table
    strat_cells: list[dict[str, Any]] = []
    if all(k in data for k in ("matchup_id", "own_strat_id", "opp_strat_id", "matchup_names", "strategy_names")):
        mu_names = [str(s) for s in data["matchup_names"]]
        st_names = [str(s) for s in data["strategy_names"]]
        mu_tr = np.asarray(data["matchup_id"][tr_pro], dtype=np.int64)
        os_tr = np.asarray(data["own_strat_id"][tr_pro], dtype=np.int64)
        es_tr = np.asarray(data["opp_strat_id"][tr_pro], dtype=np.int64)
        mu_va = np.asarray(data["matchup_id"][va_pro], dtype=np.int64)
        os_va = np.asarray(data["own_strat_id"][va_pro], dtype=np.int64)
        es_va = np.asarray(data["opp_strat_id"][va_pro], dtype=np.int64)

        tr_counts: dict[tuple[int, int, int], int] = {}
        for key_tuple in zip(mu_tr.tolist(), os_tr.tolist(), es_tr.tolist()):
            tr_counts[key_tuple] = tr_counts.get(key_tuple, 0) + 1

        va_keys = sorted(set(zip(mu_va.tolist(), os_va.tolist(), es_va.tolist())))
        for mi, oi, ei in va_keys:
            csel = (mu_va == mi) & (os_va == oi) & (es_va == ei)
            vn = int(csel.sum())
            if vn < 50:
                continue
            tn = tr_counts.get((mi, oi, ei), 0)
            ct = ticks_va[csel]
            v_games = (1 + int(np.sum(np.diff(ct) < 0))) if len(ct) > 0 else 0
            cell: dict[str, Any] = {
                "cell": f"{mu_names[mi]} | {st_names[oi]} vs {st_names[ei]}",
                "matchup": mu_names[mi],
                "own_strategy": st_names[oi],
                "opp_strategy": st_names[ei],
                "train_n": tn,
                "val_n": vn,
                "val_games": v_games,
                "posture_acc": round(float((pred_post[csel] == y_post_va[csel]).mean()), 5),
                "intent_acc": round(float((pred_int[csel] == y_int_va[csel]).mean()), 5),
            }
            if y_cmp_va is not None and m_cmp_va is not None and "comp_probs" in preds:
                cs = _multilabel_summary(y_cmp_va, preds["comp_probs"], m_cmp_va, cmp_names, csel)
                cell["comp_auc"] = cs["macro_auc"]
                cell["comp_ece"] = cs["mean_ece"]
            if y_res_va is not None and m_res_va is not None and "research_probs" in preds:
                rs = _multilabel_summary(y_res_va, preds["research_probs"], m_res_va, res_names, csel)
                cell["research_auc"] = rs["macro_auc"]
            if y_eco_va is not None and m_eco_va is not None and "eco_targets" in preds:
                es = _eco_summary(y_eco_va, preds["eco_targets"], m_eco_va, eco_names, csel)
                cell["eco_mae"] = es["mean_mae"]
            strat_cells.append(cell)

    rare_comp_aps: dict[str, float] = {}
    if "comp" in overall:
        for h in RARE_COMP_HEADS:
            hinfo = overall["comp"]["per_head"].get(h)
            if hinfo is not None and "ap" in hinfo:
                rare_comp_aps[h] = float(hinfo["ap"])
    rare_comp_macro_ap = (
        round(float(np.mean(list(rare_comp_aps.values()))), 5) if rare_comp_aps else 0.0
    )

    resolved_golden = golden_json
    if resolved_golden is None:
        cand_g = bundle_path.parent / "golden_vectors.json"
        if cand_g.is_file():
            resolved_golden = cand_g
    parity = _check_macro_parity(bundle, x_va, preds, golden_json=resolved_golden)

    live_parity = (
        _check_live_trace_parity(bundle, live_trace_npz) if live_trace_npz is not None else None
    )

    anti_stall: dict[str, Any] | None = None
    if (
        y_eco_va is not None
        and m_eco_va is not None
        and "eco_targets" in preds
        and y_eco_va.shape[1] >= TMM.DEFAULT_NUM_ECO_TARGETS_V7
        and x_va.shape[1] >= 100
    ):
        anti_stall = TMM.compute_anti_stall_metrics(
            x_va, y_eco_va, preds["eco_targets"], m_eco_va, ticks_va
        )

    return {
        "model_path": str(bundle_path),
        "model_sha256": bundle_sha,
        "schema": int(bundle["schema"]),
        "bundle_kb": round(bundle_kb, 2),
        "dataset_path": str(dataset_path),
        "train_pro_rows": int(tr_pro.sum()),
        "val_pro_rows": int(va_pro.sum()),
        "all_finite": all_finite,
        "leakage": leakage,
        "overall": overall,
        "by_time_bucket": by_time_bucket,
        "by_matchup": by_matchup,
        "posture_classes": posture_classes,
        "intent_classes": intent_classes,
        "rare_comp_aps": rare_comp_aps,
        "rare_comp_macro_ap": rare_comp_macro_ap,
        "strat_cells": strat_cells,
        "parity": parity,
        "live_trace_parity": live_parity,
        "anti_stall": anti_stall,
    }


def score_macro_gates(
    ev: dict[str, Any],
    *,
    ref_ev: dict[str, Any] | None = None,
    thresholds: MacroAuditThresholds | None = None,
) -> dict[str, Any]:
    """Evaluate fail-closed M1-M4 gates on an evaluated MacroMeta report."""
    thr = thresholds if thresholds is not None else MacroAuditThresholds()
    gates: dict[str, bool] = {}
    failures: list[str] = []

    b10 = ev["by_time_bucket"].get("10-15m", {})
    b15 = ev["by_time_bucket"].get("15m+", {})

    # M1: Late-Game Calibration & Eco Drift
    int_15_ece = b15.get("intent_ece")
    g_m1a = int_15_ece is not None and float(int_15_ece) <= thr.max_15m_intent_ece
    gates["M1a_15m_intent_ece"] = g_m1a
    if not g_m1a:
        failures.append(f"M1a_15m_intent_ece: {int_15_ece} > {thr.max_15m_intent_ece}")

    cmp_15_ece = b15.get("comp", {}).get("mean_ece")
    g_m1b = cmp_15_ece is not None and float(cmp_15_ece) <= thr.max_15m_comp_ece
    gates["M1b_15m_comp_ece"] = g_m1b
    if not g_m1b:
        failures.append(f"M1b_15m_comp_ece: {cmp_15_ece} > {thr.max_15m_comp_ece}")

    cmp15_heads = b15.get("comp", {}).get("per_head", {})
    ht_ece = cmp15_heads.get("ht_storm_archon", {}).get("ece")
    lib_ece = cmp15_heads.get("liberator", {}).get("ece")
    ht_lib_vals = [float(v) for v in (ht_ece, lib_ece) if v is not None]
    worst_ht_lib = max(ht_lib_vals) if ht_lib_vals else None
    g_m1c = worst_ht_lib is not None and worst_ht_lib <= thr.max_15m_ht_lib_ece
    gates["M1c_15m_ht_lib_ece"] = g_m1c
    if not g_m1c:
        failures.append(
            f"M1c_15m_ht_lib_ece: ht={ht_ece}, lib={lib_ece} > {thr.max_15m_ht_lib_ece}"
        )

    gas_bias = (
        b15.get("eco", {})
        .get("per_head", {})
        .get("target_active_gas_geysers_norm", {})
        .get("bias")
    )
    g_m1d = gas_bias is not None and abs(float(gas_bias)) <= thr.max_15m_eco_gas_abs_bias
    gates["M1d_15m_eco_gas_bias"] = g_m1d
    if not g_m1d:
        failures.append(
            f"M1d_15m_eco_gas_bias: |{gas_bias}| > {thr.max_15m_eco_gas_abs_bias}"
        )

    res_10_auc = b10.get("research", {}).get("macro_auc")
    g_m1e = res_10_auc is not None and float(res_10_auc) >= thr.min_10_15m_research_auc
    gates["M1e_10_15m_res_auc"] = g_m1e
    if not g_m1e:
        failures.append(
            f"M1e_10_15m_res_auc: {res_10_auc} < {thr.min_10_15m_research_auc}"
        )

    # M2: Posture / Intent Non-Collapse & Zero Dead Classes
    pvt_acc = ev["by_matchup"].get("PvT", {}).get("posture_acc")
    pvp_acc = ev["by_matchup"].get("PvP", {}).get("posture_acc")
    g_m2a = (
        pvt_acc is not None
        and pvp_acc is not None
        and min(float(pvt_acc), float(pvp_acc)) >= thr.min_pvt_pvp_posture_acc
    )
    gates["M2a_pvt_pvp_posture_acc"] = g_m2a
    if not g_m2a:
        failures.append(
            f"M2a_pvt_pvp_posture_acc: PvT={pvt_acc}, PvP={pvp_acc} < {thr.min_pvt_pvp_posture_acc}"
        )

    tbt_rec = ev["posture_classes"].get("two-base-timing", {}).get("recall")
    def_rec = ev["posture_classes"].get("defensive-anti-allin", {}).get("recall")
    g_m2b = (
        tbt_rec is not None
        and def_rec is not None
        and float(tbt_rec) >= thr.min_two_base_timing_recall
        and float(def_rec) >= thr.min_defensive_anti_allin_recall
    )
    gates["M2b_minority_posture_recall"] = g_m2b
    if not g_m2b:
        failures.append(
            f"M2b_minority_posture_recall: two-base-timing={tbt_rec} "
            f"(min {thr.min_two_base_timing_recall}), "
            f"defensive-anti-allin={def_rec} (min {thr.min_defensive_anti_allin_recall})"
        )

    dead_classes: list[str] = []
    for cname, info in ev["posture_classes"].items():
        if int(info["train_n"]) == 0 or int(info["val_n"]) == 0:
            dead_classes.append(f"posture:{cname}(tr={info['train_n']},va={info['val_n']})")
    for cname, info in ev["intent_classes"].items():
        if int(info["train_n"]) == 0 or int(info["val_n"]) == 0:
            dead_classes.append(f"intent:{cname}(tr={info['train_n']},va={info['val_n']})")
    g_m2c = (not thr.require_zero_dead_classes) or (len(dead_classes) == 0)
    gates["M2c_zero_dead_classes"] = g_m2c
    if not g_m2c:
        failures.append(f"M2c_zero_dead_classes: dead={dead_classes}")

    # M3: Stratified Strategy Coverage & Rare-Comp AP
    pop_cells = [
        c
        for c in ev["strat_cells"]
        if int(c["train_n"]) >= thr.strat_cell_min_train
        and int(c["val_n"]) >= thr.strat_cell_min_val
        and int(c.get("val_games", thr.strat_cell_min_val_games)) >= thr.strat_cell_min_val_games
    ]
    ece_cells = [c for c in pop_cells if c.get("comp_ece") is not None]
    auc_cells = [c for c in pop_cells if c.get("comp_auc") is not None]
    worst_ece_cell = max(ece_cells, key=lambda c: float(c["comp_ece"])) if ece_cells else None
    worst_auc_cell = min(auc_cells, key=lambda c: float(c["comp_auc"])) if auc_cells else None

    g_m3a = (
        worst_ece_cell is not None
        and float(worst_ece_cell["comp_ece"]) <= thr.max_strat_cell_comp_ece
    )
    gates["M3a_strat_cell_comp_ece"] = g_m3a
    if not g_m3a:
        if worst_ece_cell is None:
            failures.append("M3a_strat_cell_comp_ece: no populated strategy cells found")
        else:
            failures.append(
                f"M3a_strat_cell_comp_ece: {worst_ece_cell['cell']} "
                f"ece={worst_ece_cell['comp_ece']} > {thr.max_strat_cell_comp_ece}"
            )

    g_m3b = (
        worst_auc_cell is not None
        and float(worst_auc_cell["comp_auc"]) >= thr.min_strat_cell_comp_auc
    )
    gates["M3b_strat_cell_comp_auc"] = g_m3b
    if not g_m3b:
        if worst_auc_cell is None:
            failures.append("M3b_strat_cell_comp_auc: no populated strategy cells found")
        else:
            failures.append(
                f"M3b_strat_cell_comp_auc: {worst_auc_cell['cell']} "
                f"auc={worst_auc_cell['comp_auc']} < {thr.min_strat_cell_comp_auc}"
            )

    rare_ap = float(ev["rare_comp_macro_ap"])
    if ref_ev is not None:
        ref_ap = float(ref_ev["rare_comp_macro_ap"])
        req_ap = ref_ap + thr.min_rare_comp_macro_ap_gain
    else:
        ref_ap = None
        req_ap = thr.min_rare_comp_macro_ap_abs
    g_m3c = rare_ap >= req_ap
    gates["M3c_rare_comp_macro_ap"] = g_m3c
    if not g_m3c:
        failures.append(
            f"M3c_rare_comp_macro_ap: {rare_ap:.4f} < {req_ap:.4f}"
            + (f" (ref={ref_ap:.4f} + {thr.min_rare_comp_macro_ap_gain:.3f})" if ref_ap is not None else "")
        )

    # M4: Leakage, Bundle Budget & Golden/NumPy Parity
    g_m4a = bool(ev["leakage"]["passed"])
    gates["M4a_zero_leakage"] = g_m4a
    if not g_m4a:
        failures.append(f"M4a_zero_leakage: {ev['leakage']['issues']}")

    max_diff = float(ev["parity"]["max_abs_diff"])
    b_kb = float(ev["bundle_kb"])
    golden_ok = (not bool(ev["parity"].get("golden_file_present", False))) or (
        int(ev["parity"].get("checked_golden_vectors", 0)) > 0
    )
    g_m4b = (
        bool(ev["all_finite"])
        and golden_ok
        and b_kb <= thr.max_bundle_kb
        and max_diff <= thr.max_parity_diff
    )
    gates["M4b_bundle_size_and_parity"] = g_m4b
    if not g_m4b:
        failures.append(
            f"M4b_bundle_size_and_parity: finite={ev['all_finite']}, golden_ok={golden_ok}, "
            f"kb={b_kb:.2f}/{thr.max_bundle_kb}, diff={max_diff:.2e}/{thr.max_parity_diff:.1e}"
        )

    if ev.get("live_trace_parity") is not None:
        lt = ev["live_trace_parity"]
        g_m4c = bool(lt["finite"]) and float(lt["max_abs_z_mean"]) <= thr.max_live_trace_z_shift
        gates["M4c_live_trace_parity"] = g_m4c
        if not g_m4c:
            failures.append(
                f"M4c_live_trace_parity: finite={lt['finite']}, "
                f"max_z={lt['max_abs_z_mean']} ({lt['worst_feature']}) > {thr.max_live_trace_z_shift}"
            )

    m1_passed = all(gates[k] for k in ("M1a_15m_intent_ece", "M1b_15m_comp_ece", "M1c_15m_ht_lib_ece", "M1d_15m_eco_gas_bias", "M1e_10_15m_res_auc"))
    m2_passed = all(gates[k] for k in ("M2a_pvt_pvp_posture_acc", "M2b_minority_posture_recall", "M2c_zero_dead_classes"))
    m3_passed = all(gates[k] for k in ("M3a_strat_cell_comp_ece", "M3b_strat_cell_comp_auc", "M3c_rare_comp_macro_ap"))
    m4_passed = gates["M4a_zero_leakage"] and gates["M4b_bundle_size_and_parity"] and gates.get("M4c_live_trace_parity", True)

    return {
        "all_passed": all(gates.values()),
        "pillars": {
            "M1_late_calibration": m1_passed,
            "M2_posture_intent_noncollapse": m2_passed,
            "M3_stratified_coverage": m3_passed,
            "M4_leakage_and_parity": m4_passed,
        },
        "gates": gates,
        "passed_count": sum(1 for v in gates.values() if v),
        "total_gates": len(gates),
        "failures": failures,
        "summary": {
            "15m_intent_ece": int_15_ece,
            "15m_comp_ece": cmp_15_ece,
            "15m_worst_ht_lib_ece": worst_ht_lib,
            "15m_eco_gas_bias": gas_bias,
            "10_15m_research_auc": res_10_auc,
            "pvt_posture_acc": pvt_acc,
            "pvp_posture_acc": pvp_acc,
            "two_base_timing_recall": tbt_rec,
            "defensive_anti_allin_recall": def_rec,
            "dead_classes": dead_classes,
            "worst_strat_comp_ece_cell": worst_ece_cell["cell"] if worst_ece_cell else None,
            "worst_strat_comp_ece": worst_ece_cell["comp_ece"] if worst_ece_cell else None,
            "worst_strat_comp_auc_cell": worst_auc_cell["cell"] if worst_auc_cell else None,
            "worst_strat_comp_auc": worst_auc_cell["comp_auc"] if worst_auc_cell else None,
            "rare_comp_macro_ap": rare_ap,
            "max_parity_diff": max_diff,
            "bundle_kb": b_kb,
            "anti_stall_ramp_rate": (
                ev["anti_stall"]["anti_stall_ramp_rate"]
                if isinstance(ev.get("anti_stall"), dict)
                else None
            ),
        },
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", type=Path, required=True, help="Candidate MacroMeta JSON bundle")
    parser.add_argument("--dataset", type=Path, required=True, help="Verified macro_meta_v{5,6}.npz")
    parser.add_argument("--ref-bundle", type=Path, default=None, help="Optional reference bundle for rare-comp AP delta")
    parser.add_argument("--summary-json", type=Path, default=None, help="Optional dataset summary JSON for leakage audit")
    parser.add_argument("--golden-json", type=Path, default=None, help="Optional golden_vectors.json")
    parser.add_argument("--live-trace-npz", type=Path, default=None, help="Optional live trace npz for M4c feature parity")
    parser.add_argument("--out-json", type=Path, default=None, help="Optional JSON report output path")
    parser.add_argument("--cpu-threads", type=int, default=2)
    parser.add_argument("--strict", action="store_true", help="Exit with code 2 when any M1-M4 gate fails")
    args = parser.parse_args()

    if args.cpu_threads > 0:
        torch.set_num_threads(int(args.cpu_threads))
    dev = torch.device("cpu")

    ref_ev = None
    if args.ref_bundle is not None:
        ref_ev = evaluate_macro_bundle(
            args.ref_bundle,
            args.dataset,
            summary_json=args.summary_json,
            device=dev,
        )

    ev = evaluate_macro_bundle(
        args.bundle,
        args.dataset,
        summary_json=args.summary_json,
        golden_json=args.golden_json,
        live_trace_npz=args.live_trace_npz,
        device=dev,
    )
    thresholds = MacroAuditThresholds()
    scored = score_macro_gates(ev, ref_ev=ref_ev, thresholds=thresholds)

    print(
        f"[MacroMeta sha={ev['model_sha256']} schema={ev['schema']} {ev['bundle_kb']:.1f}KB] "
        f"M1-M4={scored['passed_count']}/{scored['total_gates']} all_passed={scored['all_passed']}",
        flush=True,
    )
    for bname, _, _ in TIME_BUCKETS:
        b = ev["by_time_bucket"].get(bname, {})
        if b.get("n", 0) == 0:
            continue
        print(
            f"  {bname:>5s} (n={b['n']:6d}): "
            f"post={b['posture_acc']:.3f}({b['posture_ece']:.3f}) "
            f"int={b['intent_acc']:.3f}({b['intent_ece']:.3f}) "
            f"res={b.get('research', {}).get('macro_auc')} "
            f"cmp={b.get('comp', {}).get('macro_auc')}({b.get('comp', {}).get('mean_ece')}) "
            f"eco_mae={b.get('eco', {}).get('mean_mae')} "
            f"corrQ={b.get('corr_q_mc')}",
            flush=True,
        )
    for fail in scored["failures"]:
        print(f"  FAIL: {fail}", flush=True)

    if args.out_json is not None:
        args.out_json.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "thresholds": asdict(thresholds),
            "eval": ev,
            "score": scored,
        }
        args.out_json.write_text(json.dumps(payload, indent=2, allow_nan=False) + "\n", encoding="utf-8")

    if args.strict and not scored["all_passed"]:
        sys.exit(2)


if __name__ == "__main__":
    main()
