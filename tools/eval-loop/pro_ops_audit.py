"""Offline O1-O4 promotion audit and pro-corpus calibration check for OpsPointer (v3/v4).

Performs ZERO SC2 launches and enforces strict zero-leakage offline evaluation on
held-out `val_pro` (`split == 1`) with finer time buckets
(`0-5m`, `5-10m`, `10-15m`, `15m+`), race/matchup parity, and
`matchup x own_strategy x opp_strategy` stratification:
  - O1 (Late-Game Spatial Accuracy & Calibration):
      * 15m+ next_expand_or_anchor_target top-1 >= 0.430
      * 15m+ runby_target top-1 >= 0.560
      * 15m+ flank_backstab top-1 >= 0.530
      * 15m+ max per-task ECE <= 0.045
  - O2 (Zerg Branching Parity):
      * min(ZvT, ZvP, ZvZ) mean task top-1 >= 0.470
      * 15m+ Zerg rally_hub top-1 >= 0.480
  - O3 (Reinforce Mode Non-Collapse & Calibration):
      * 10-15m reinforce_mode acc >= 0.680
      * 10-15m reinforce_mode ECE <= 0.035
      * Global reinforce_mode macro-F1 >= 0.550 and min active class recall >= 0.150
  - O4 (Zero Leakage, Bundle Size & Golden/NumPy Export Parity):
      * Fail-closed split & leakage_audit guard (0 test/reserved/HSC28/2026/blind)
      * validate_ops_bundle pass, JSON <= 220 KB, finite predictions,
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

import train_pro_ops_pointer as TOP

TIME_BUCKETS: tuple[tuple[str, int, int], ...] = (
    ("0-5m", 0, 6720),
    ("5-10m", 6720, 13440),
    ("10-15m", 13440, 20160),
    ("15m+", 20160, 10**9),
)

LEAKAGE_AUDIT_KEYS: tuple[str, ...] = (
    "test_origins",
    "reserved_origins",
    "hsc28_origins",
    "year_2026_plus",
    "blind_origins",
)


@dataclass(frozen=True)
class OpsAuditThresholds:
    """Fail-closed O1-O4 acceptance thresholds on held-out val_pro."""

    # O1: late-game spatial accuracy & calibration
    min_15m_next_expand_t1: float = 0.430
    min_15m_runby_t1: float = 0.560
    min_15m_flank_t1: float = 0.530
    max_15m_task_ece: float = 0.045
    # O2: Zerg branching parity
    min_zerg_matchup_mean_t1: float = 0.470
    min_15m_zerg_rally_t1: float = 0.480
    # O3: reinforce_mode non-collapse & calibration
    min_10_15m_reinf_acc: float = 0.680
    max_10_15m_reinf_ece: float = 0.035
    min_global_reinf_macro_f1: float = 0.550
    min_reinf_class_recall: float = 0.150
    # O4: bundle integrity, size & parity
    max_bundle_kb: float = 220.0
    max_parity_diff: float = 1e-4


def _np_softmax_2d(logits: np.ndarray) -> np.ndarray:
    m = logits.max(axis=1, keepdims=True)
    e = np.exp(np.clip(logits - m, -60.0, 60.0))
    return e / np.maximum(e.sum(axis=1, keepdims=True), 1e-12)


def _bucket_indices(ticks: np.ndarray) -> np.ndarray:
    bidx = np.full((len(ticks),), len(TIME_BUCKETS) - 1, dtype=np.int64)
    for i, (_, lo, hi) in enumerate(TIME_BUCKETS):
        m = (ticks >= lo) & (ticks < hi)
        bidx[m] = i
    return bidx


def _extract_ticks(data: dict[str, np.ndarray]) -> np.ndarray:
    if "tick" in data:
        return np.asarray(data["tick"], dtype=np.int64)
    # Reconstruct from global_feats col 6: log1p(tick / 1344.0) / 3.0
    log_tick = np.asarray(data["global_feats"][:, 6], dtype=np.float64)
    return np.rint(1344.0 * np.expm1(3.0 * log_tick)).astype(np.int64)


def verify_ops_dataset_leakage(
    data: dict[str, np.ndarray],
    *,
    dataset_path: Path | None = None,
    summary_json: Path | None = None,
) -> dict[str, Any]:
    """Fail-closed split and origin-leakage guard for OpsPointer datasets."""
    issues: list[str] = []
    if "split" not in data:
        raise ValueError("OpsPointer dataset missing required 'split' array")
    split = np.asarray(data["split"])
    uniq_splits = sorted(int(v) for v in np.unique(split).tolist())
    bad_splits = [s for s in uniq_splits if s not in (0, 1)]
    if bad_splits:
        issues.append(f"unexpected split values {bad_splits} (only 0=train, 1=validation allowed)")

    val_count = int((split == 1).sum())
    if val_count == 0:
        issues.append("val_pro (split==1) has 0 rows")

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
        "val_pro_rows": val_count,
        "summary_path": str(resolved_summary) if resolved_summary is not None else None,
        "summary_leakage_audit": summary_audit,
    }


@torch.no_grad()
def _predict_ops_batched(
    bundle: dict[str, Any],
    node_feats: np.ndarray,
    node_mask: np.ndarray,
    global_feats: np.ndarray,
    ticks: np.ndarray,
    *,
    edge_feats: np.ndarray | None = None,
    graph_edge_feats: np.ndarray | None = None,
    graph_id: np.ndarray | None = None,
    batch_size: int = 2048,
    device: torch.device | None = None,
) -> dict[str, np.ndarray]:
    """Run exact batched OpsPointer inference matching reference_ops_forward / Rust."""
    dev = device if device is not None else torch.device("cpu")
    net = TOP.load_ops_net_from_bundle(bundle).to(dev)
    net.eval()

    n_mean = np.asarray(bundle["norm"]["node_mean"], dtype=np.float32)
    n_inv = np.asarray(bundle["norm"]["node_inv_std"], dtype=np.float32)
    g_mean = np.asarray(bundle["norm"]["global_mean"], dtype=np.float32)
    g_inv = np.asarray(bundle["norm"]["global_inv_std"], dtype=np.float32)

    nf_clean = np.where(np.isfinite(node_feats), node_feats, 0.0).astype(np.float32)
    gf_clean = np.where(np.isfinite(global_feats), global_feats, 0.0).astype(np.float32)
    nm_clean = np.asarray(node_mask, dtype=np.float32)

    xn_all = (nf_clean - n_mean[None, None, :]) * n_inv[None, None, :]
    xg_all = (gf_clean - g_mean[None, :]) * g_inv[None, :]

    nl_list: list[np.ndarray] = []
    rl_list: list[np.ndarray] = []
    n = len(xn_all)
    for i0 in range(0, n, batch_size):
        xn_b = torch.from_numpy(xn_all[i0 : i0 + batch_size]).to(dev)
        nm_b = torch.from_numpy(nm_clean[i0 : i0 + batch_size]).to(dev)
        xg_b = torch.from_numpy(xg_all[i0 : i0 + batch_size]).to(dev)
        if getattr(net, "edge_feat_dim", 0) > 0 and (
            edge_feats is not None or (graph_edge_feats is not None and graph_id is not None)
        ):
            if edge_feats is not None:
                ef_np = edge_feats[i0 : i0 + batch_size]
            else:
                assert graph_edge_feats is not None and graph_id is not None
                ef_np = graph_edge_feats[graph_id[i0 : i0 + batch_size]]
            ef_b = torch.from_numpy(ef_np.astype(np.float32)).to(dev)
            nl_b, rl_b = net(xn_b, xg_b, nm_b, edge_feats=ef_b)
        else:
            nl_b, rl_b = net(xn_b, xg_b, nm_b)
        nl_list.append(nl_b.cpu().numpy())
        rl_list.append(rl_b.cpu().numpy())

    node_logits = np.concatenate(nl_list, axis=0)
    reinf_logits = np.concatenate(rl_list, axis=0)

    bidx = _bucket_indices(ticks)
    mu_idx = TOP._matchup_indices_from_gf(gf_clean) if int(bundle.get("schema", 0)) >= 6 else None
    cal = bundle["calibration"]
    num_tasks = node_logits.shape[1]
    node_probs = np.zeros_like(node_logits, dtype=np.float32)
    valid = nm_clean > 0.5

    m_pt_arr = (
        np.asarray(cal["matchup_pointer_temps"], dtype=np.float32)
        if (mu_idx is not None and cal.get("matchup_pointer_temps") is not None)
        else None
    )
    if "phase_pointer_temps" in cal and cal["phase_pointer_temps"] is not None:
        p_temps = np.asarray(cal["phase_pointer_temps"], dtype=np.float32)  # [4, T]
        for t in range(num_tasks):
            t_row = np.maximum(p_temps[np.clip(bidx, 0, p_temps.shape[0] - 1), t], 1e-4)
            if m_pt_arr is not None and mu_idx is not None:
                known = (mu_idx >= 0) & (mu_idx < m_pt_arr.shape[0])
                if known.any():
                    t_row = t_row.copy()
                    t_row[known] = t_row[known] * np.maximum(m_pt_arr[mu_idx[known], t], 1e-4)
            scaled = np.where(valid, node_logits[:, t, :] / t_row[:, None], -1e9)
            pt = _np_softmax_2d(scaled)
            node_probs[:, t, :] = np.where(valid, pt, 0.0)
    else:
        p_temps = [max(1e-4, float(v)) for v in cal["pointer_temps"]]
        for t in range(num_tasks):
            t_row = np.full((len(node_logits),), p_temps[t], dtype=np.float32)
            if m_pt_arr is not None and mu_idx is not None:
                known = (mu_idx >= 0) & (mu_idx < m_pt_arr.shape[0])
                if known.any():
                    t_row[known] = t_row[known] * np.maximum(m_pt_arr[mu_idx[known], t], 1e-4)
            scaled = np.where(valid, node_logits[:, t, :] / t_row[:, None], -1e9)
            pt = _np_softmax_2d(scaled)
            node_probs[:, t, :] = np.where(valid, pt, 0.0)

    if "phase_reinforce_temps" in cal and cal["phase_reinforce_temps"] is not None:
        r_temps = np.asarray(cal["phase_reinforce_temps"], dtype=np.float32)
        rt_row = np.maximum(r_temps[np.clip(bidx, 0, len(r_temps) - 1)], 1e-4)
    else:
        rt_row = np.full((len(reinf_logits),), max(1e-4, float(cal["reinforce_temp"])), dtype=np.float32)
    if mu_idx is not None and cal.get("matchup_reinforce_temps") is not None:
        m_rt = np.asarray(cal["matchup_reinforce_temps"], dtype=np.float32)
        known = (mu_idx >= 0) & (mu_idx < len(m_rt))
        if known.any():
            rt_row = rt_row.copy()
            rt_row[known] = rt_row[known] * np.maximum(m_rt[mu_idx[known]], 1e-4)
    reinf_probs = _np_softmax_2d(reinf_logits / rt_row[:, None])

    return {
        "node_logits": node_logits,
        "node_probs": node_probs,
        "reinforce_logits": reinf_logits,
        "reinforce_probs": reinf_probs,
    }


def _eval_ops_subset(
    sel: np.ndarray,
    node_probs: np.ndarray,
    reinf_probs: np.ndarray,
    y_node: np.ndarray,
    y_valid: np.ndarray,
    y_reinf: np.ndarray,
    y_reinf_valid: np.ndarray,
    task_names: list[str],
    reinforce_names: list[str],
) -> dict[str, Any]:
    n_sub = int(sel.sum())
    if n_sub == 0:
        return {"n": 0}

    tasks_out: dict[str, dict[str, float | int]] = {}
    t1s: list[float] = []
    t2s: list[float] = []
    eces: list[float] = []

    for t, tname in enumerate(task_names):
        tm = sel & y_valid[:, t] & (y_node[:, t] >= 0)
        nt = int(tm.sum())
        if nt == 0:
            continue
        yt = y_node[tm, t]
        pt = node_probs[tm, t, :]
        pred1 = pt.argmax(axis=1)
        t1 = float((pred1 == yt).mean())
        top2 = np.argsort(-pt, axis=1)[:, :2]
        t2 = float(((top2[:, 0] == yt) | (top2[:, 1] == yt)).mean())
        ece = float(TOP.multiclass_ece(yt, pt))
        wrong = pred1 != yt
        conf_err = float(pt[wrong].max(axis=1).mean()) if wrong.any() else 0.0
        tasks_out[tname] = {
            "n": nt,
            "top1": round(t1, 5),
            "top2": round(t2, 5),
            "ece": round(ece, 5),
            "conf_err": round(conf_err, 5),
        }
        t1s.append(t1)
        t2s.append(t2)
        eces.append(ece)

    rm = sel & y_reinf_valid
    n_rm = int(rm.sum())
    reinf_out: dict[str, Any] = {"n": n_rm}
    if n_rm > 0:
        yr = y_reinf[rm]
        pr = reinf_probs[rm]
        pred_r = pr.argmax(axis=1)
        n_cls = len(reinforce_names)
        mf1, per_f1 = TOP.macro_f1(yr, pred_r, n_cls)
        per_cls: dict[str, dict[str, float | int]] = {}
        for c, cname in enumerate(reinforce_names):
            gt = yr == c
            pd = pred_r == c
            tp = int((gt & pd).sum())
            supp = int(gt.sum())
            p_cnt = int(pd.sum())
            per_cls[cname] = {
                "n": supp,
                "pred_n": p_cnt,
                "recall": round(float(tp / supp), 5) if supp > 0 else 0.0,
                "precision": round(float(tp / p_cnt), 5) if p_cnt > 0 else 0.0,
                "f1": round(float(per_f1[c]), 5),
            }
        reinf_out.update(
            {
                "acc": round(float((pred_r == yr).mean()), 5),
                "macro_f1": round(float(mf1), 5),
                "ece": round(float(TOP.multiclass_ece(yr, pr)), 5),
                "per_class": per_cls,
            }
        )

    return {
        "n": n_sub,
        "mean_top1": round(float(np.mean(t1s)), 5) if t1s else None,
        "mean_top2": round(float(np.mean(t2s)), 5) if t2s else None,
        "mean_ece": round(float(np.mean(eces)), 5) if eces else None,
        "max_task_ece": round(float(np.max(eces)), 5) if eces else None,
        "tasks": tasks_out,
        "reinforce": reinf_out,
    }


def _check_ops_parity(
    bundle: dict[str, Any],
    nf_val: np.ndarray,
    nm_val: np.ndarray,
    gf_val: np.ndarray,
    preds_val: dict[str, np.ndarray],
    *,
    edge_feats_val: np.ndarray | None = None,
    graph_edge_feats: np.ndarray | None = None,
    graph_id_val: np.ndarray | None = None,
    golden_json: Path | None = None,
    n_sample_check: int = 16,
) -> dict[str, Any]:
    """Verify exact NumPy/Rust reference parity against PyTorch + golden vectors."""
    max_diff = 0.0
    worst_field = ""
    checked_samples = 0

    if len(nf_val) > 0:
        idx = np.linspace(0, len(nf_val) - 1, min(n_sample_check, len(nf_val)), dtype=np.int64)
        for i in idx:
            ef_i = None
            if edge_feats_val is not None:
                ef_i = edge_feats_val[i]
            elif graph_edge_feats is not None and graph_id_val is not None:
                ef_i = graph_edge_feats[int(graph_id_val[i])]
            ref = TOP.reference_ops_forward(bundle, nf_val[i], gf_val[i], nm_val[i], edge_feats_raw=ef_i)
            valid = nm_val[i] > 0.5
            for k in ("node_probs", "reinforce_probs", "reinforce_logits"):
                arr_ref = np.asarray(ref[k], dtype=np.float64)
                arr_pt = np.asarray(preds_val[k][i], dtype=np.float64)
                if k == "node_probs":
                    d = float(np.max(np.abs(arr_ref[:, valid] - arr_pt[:, valid]))) if valid.any() else 0.0
                else:
                    d = float(np.max(np.abs(arr_ref - arr_pt)))
                if d > max_diff:
                    max_diff = d
                    worst_field = f"sample.{k}"
            checked_samples += 1

    golden_checked = 0
    golden_max_diff = 0.0
    golden_expected_nonempty = False
    if golden_json is not None and golden_json.is_file():
        golden_expected_nonempty = True
        gdoc = json.loads(golden_json.read_text(encoding="utf-8"))
        vectors = gdoc.get("cases", gdoc.get("vectors", gdoc if isinstance(gdoc, list) else []))
        for row in vectors:
            nf_in = row.get("node_feats")
            gf_in = row.get("global_feats")
            nm_in = row.get("node_mask")
            ef_in = row.get("edge_feats")
            if nf_in is None or gf_in is None or nm_in is None:
                continue
            ref = TOP.reference_ops_forward(bundle, nf_in, gf_in, nm_in, edge_feats_raw=ef_in)
            exp = row.get("expected", row.get("output", row))
            for k in ("node_probs", "reinforce_probs", "reinforce_logits"):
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
                        worst_field = f"golden.{k}"
            golden_checked += 1

    return {
        "checked_val_samples": checked_samples,
        "checked_golden_vectors": golden_checked,
        "golden_file_present": golden_expected_nonempty,
        "golden_max_diff": round(golden_max_diff, 8),
        "max_abs_diff": round(max_diff, 8),
        "worst_field": worst_field,
    }


def evaluate_ops_bundle(
    bundle_path: Path,
    dataset_path: Path,
    *,
    summary_json: Path | None = None,
    golden_json: Path | None = None,
    batch_size: int = 2048,
    device: torch.device | None = None,
) -> dict[str, Any]:
    """Run full stratified held-out val_pro evaluation for an OpsPointer JSON bundle."""
    raw_bytes = bundle_path.read_bytes()
    bundle_sha = hashlib.sha256(raw_bytes).hexdigest()[:12]
    bundle_kb = len(raw_bytes) / 1024.0
    bundle = json.loads(raw_bytes.decode("utf-8"))
    TOP.validate_ops_bundle(bundle)

    raw_npz = np.load(dataset_path, allow_pickle=False)
    data = {k: raw_npz[k] for k in raw_npz.files}
    leakage = verify_ops_dataset_leakage(
        data, dataset_path=dataset_path, summary_json=summary_json
    )

    split = np.asarray(data["split"])
    tr_m = split == 0
    va_m = split == 1

    nf_va = np.asarray(data["node_feats"][va_m], dtype=np.float32)
    nm_va = np.asarray(data["node_mask"][va_m], dtype=np.float32)
    gf_va = np.asarray(data["global_feats"][va_m], dtype=np.float32)
    ef_va = np.asarray(data["edge_feats"][va_m], dtype=np.float32) if "edge_feats" in data else None
    gef_all = np.asarray(data["graph_edge_feats"], dtype=np.float32) if "graph_edge_feats" in data else None
    gid_va = np.asarray(data["graph_id"][va_m], dtype=np.int32) if "graph_id" in data else None

    if nf_va.shape[2] != int(bundle["node_feat_dim"]):
        raise ValueError(
            f"Dataset node_feat_dim={nf_va.shape[2]} != bundle {bundle['node_feat_dim']}"
        )
    if gf_va.shape[1] != int(bundle["global_feat_dim"]):
        raise ValueError(
            f"Dataset global_feat_dim={gf_va.shape[1]} != bundle {bundle['global_feat_dim']}"
        )

    ticks_va = _extract_ticks(data)[va_m]
    preds = _predict_ops_batched(
        bundle,
        nf_va,
        nm_va,
        gf_va,
        ticks_va,
        edge_feats=ef_va,
        graph_edge_feats=gef_all,
        graph_id=gid_va,
        batch_size=batch_size,
        device=device,
    )
    all_finite = all(bool(np.isfinite(v).all()) for v in preds.values())

    y_node_va = np.asarray(data["y_node_target"][va_m], dtype=np.int64)
    y_val_va = np.asarray(data["y_node_valid"][va_m], dtype=np.bool_)
    y_reinf_va = np.asarray(data["y_reinforce_mode"][va_m], dtype=np.int64)
    y_rval_va = np.asarray(data["y_reinforce_valid"][va_m], dtype=np.bool_)

    task_names = [str(s) for s in bundle["task_names"]]
    reinf_names = [str(s) for s in bundle["reinforce_names"]]

    all_sel = np.ones((len(nf_va),), dtype=np.bool_)
    overall = _eval_ops_subset(
        all_sel,
        preds["node_probs"],
        preds["reinforce_probs"],
        y_node_va,
        y_val_va,
        y_reinf_va,
        y_rval_va,
        task_names,
        reinf_names,
    )
    by_time_bucket = {
        bname: _eval_ops_subset(
            (ticks_va >= lo) & (ticks_va < hi),
            preds["node_probs"],
            preds["reinforce_probs"],
            y_node_va,
            y_val_va,
            y_reinf_va,
            y_rval_va,
            task_names,
            reinf_names,
        )
        for bname, lo, hi in TIME_BUCKETS
    }

    # Per-own-race and 15m+ per-own-race breakdown (global_feats cols 0=P, 1=T, 2=Z)
    by_race: dict[str, dict[str, Any]] = {}
    by_race_15m: dict[str, dict[str, Any]] = {}
    m15 = ticks_va >= 20160
    for r_idx, r_name in ((0, "P"), (1, "T"), (2, "Z")):
        rsel = gf_va[:, r_idx] > 0.5
        by_race[r_name] = _eval_ops_subset(
            rsel,
            preds["node_probs"],
            preds["reinforce_probs"],
            y_node_va,
            y_val_va,
            y_reinf_va,
            y_rval_va,
            task_names,
            reinf_names,
        )
        by_race_15m[r_name] = _eval_ops_subset(
            rsel & m15,
            preds["node_probs"],
            preds["reinforce_probs"],
            y_node_va,
            y_val_va,
            y_reinf_va,
            y_rval_va,
            task_names,
            reinf_names,
        )

    by_matchup: dict[str, dict[str, Any]] = {}
    if "matchup_id" in data and "matchup_names" in data:
        mu_names = [str(s) for s in data["matchup_names"]]
        mu_va = np.asarray(data["matchup_id"][va_m], dtype=np.int64)
        for mi, mname in enumerate(mu_names):
            msel = mu_va == mi
            if int(msel.sum()) > 0:
                by_matchup[mname] = _eval_ops_subset(
                    msel,
                    preds["node_probs"],
                    preds["reinforce_probs"],
                    y_node_va,
                    y_val_va,
                    y_reinf_va,
                    y_rval_va,
                    task_names,
                    reinf_names,
                )

    strat_cells: list[dict[str, Any]] = []
    if all(k in data for k in ("matchup_id", "own_strat_id", "opp_strat_id", "matchup_names", "strategy_names")):
        mu_names = [str(s) for s in data["matchup_names"]]
        st_names = [str(s) for s in data["strategy_names"]]
        mu_tr = np.asarray(data["matchup_id"][tr_m], dtype=np.int64)
        os_tr = np.asarray(data["own_strat_id"][tr_m], dtype=np.int64)
        es_tr = np.asarray(data["opp_strat_id"][tr_m], dtype=np.int64)
        mu_va = np.asarray(data["matchup_id"][va_m], dtype=np.int64)
        os_va = np.asarray(data["own_strat_id"][va_m], dtype=np.int64)
        es_va = np.asarray(data["opp_strat_id"][va_m], dtype=np.int64)

        tr_counts: dict[tuple[int, int, int], int] = {}
        for key_tuple in zip(mu_tr.tolist(), os_tr.tolist(), es_tr.tolist()):
            tr_counts[key_tuple] = tr_counts.get(key_tuple, 0) + 1

        for mi, oi, ei in sorted(set(zip(mu_va.tolist(), os_va.tolist(), es_va.tolist()))):
            csel = (mu_va == mi) & (os_va == oi) & (es_va == ei)
            vn = int(csel.sum())
            if vn < 100:
                continue
            sub = _eval_ops_subset(
                csel,
                preds["node_probs"],
                preds["reinforce_probs"],
                y_node_va,
                y_val_va,
                y_reinf_va,
                y_rval_va,
                task_names,
                reinf_names,
            )
            strat_cells.append(
                {
                    "cell": f"{mu_names[mi]} | {st_names[oi]} vs {st_names[ei]}",
                    "matchup": mu_names[mi],
                    "own_strategy": st_names[oi],
                    "opp_strategy": st_names[ei],
                    "train_n": tr_counts.get((mi, oi, ei), 0),
                    "val_n": vn,
                    "mean_top1": sub["mean_top1"],
                    "mean_ece": sub["mean_ece"],
                    "task_top1": {k: v["top1"] for k, v in sub["tasks"].items()},
                }
            )

    resolved_golden = golden_json
    if resolved_golden is None:
        cand_g = bundle_path.parent / "golden_vectors.json"
        if cand_g.is_file():
            resolved_golden = cand_g
    parity = _check_ops_parity(
        bundle,
        nf_va,
        nm_va,
        gf_va,
        preds,
        edge_feats_val=ef_va,
        graph_edge_feats=gef_all,
        graph_id_val=gid_va,
        golden_json=resolved_golden,
    )

    return {
        "model_path": str(bundle_path),
        "model_sha256": bundle_sha,
        "schema": int(bundle["schema"]),
        "bundle_kb": round(bundle_kb, 2),
        "dataset_path": str(dataset_path),
        "train_pro_rows": int(tr_m.sum()),
        "val_pro_rows": int(va_m.sum()),
        "all_finite": all_finite,
        "leakage": leakage,
        "overall": overall,
        "by_time_bucket": by_time_bucket,
        "by_race": by_race,
        "by_race_15m": by_race_15m,
        "by_matchup": by_matchup,
        "strat_cells": strat_cells,
        "parity": parity,
    }


def score_ops_gates(
    ev: dict[str, Any],
    *,
    thresholds: OpsAuditThresholds | None = None,
) -> dict[str, Any]:
    """Evaluate fail-closed O1-O4 gates on an evaluated OpsPointer report."""
    thr = thresholds if thresholds is not None else OpsAuditThresholds()
    gates: dict[str, bool] = {}
    failures: list[str] = []

    b10 = ev["by_time_bucket"].get("10-15m", {})
    b15 = ev["by_time_bucket"].get("15m+", {})
    t15 = b15.get("tasks", {})

    # O1: Late-Game Spatial Accuracy & Calibration
    nx15 = t15.get("next_expand_or_anchor_target", {}).get("top1")
    g_o1a = nx15 is not None and float(nx15) >= thr.min_15m_next_expand_t1
    gates["O1a_15m_next_expand_t1"] = g_o1a
    if not g_o1a:
        failures.append(f"O1a_15m_next_expand_t1: {nx15} < {thr.min_15m_next_expand_t1}")

    rb15 = t15.get("runby_target", {}).get("top1")
    g_o1b = rb15 is not None and float(rb15) >= thr.min_15m_runby_t1
    gates["O1b_15m_runby_t1"] = g_o1b
    if not g_o1b:
        failures.append(f"O1b_15m_runby_t1: {rb15} < {thr.min_15m_runby_t1}")

    fl15 = t15.get("flank_backstab", {}).get("top1")
    g_o1c = fl15 is not None and float(fl15) >= thr.min_15m_flank_t1
    gates["O1c_15m_flank_t1"] = g_o1c
    if not g_o1c:
        failures.append(f"O1c_15m_flank_t1: {fl15} < {thr.min_15m_flank_t1}")

    max_ece15 = b15.get("max_task_ece")
    g_o1d = max_ece15 is not None and float(max_ece15) <= thr.max_15m_task_ece
    gates["O1d_15m_max_task_ece"] = g_o1d
    if not g_o1d:
        failures.append(f"O1d_15m_max_task_ece: {max_ece15} > {thr.max_15m_task_ece}")

    # O2: Zerg Branching Parity
    z_mus = {m: ev["by_matchup"].get(m, {}).get("mean_top1") for m in ("ZvT", "ZvP", "ZvZ")}
    z_vals = [float(v) for v in z_mus.values() if v is not None]
    min_z_mu = min(z_vals) if len(z_vals) == 3 else None
    g_o2a = min_z_mu is not None and min_z_mu >= thr.min_zerg_matchup_mean_t1
    gates["O2a_zerg_matchup_mean_t1"] = g_o2a
    if not g_o2a:
        failures.append(
            f"O2a_zerg_matchup_mean_t1: {z_mus} (min={min_z_mu}) < {thr.min_zerg_matchup_mean_t1}"
        )

    z_rally_15 = ev["by_race_15m"].get("Z", {}).get("tasks", {}).get("rally_hub", {}).get("top1")
    g_o2b = z_rally_15 is not None and float(z_rally_15) >= thr.min_15m_zerg_rally_t1
    gates["O2b_15m_zerg_rally_t1"] = g_o2b
    if not g_o2b:
        failures.append(
            f"O2b_15m_zerg_rally_t1: {z_rally_15} < {thr.min_15m_zerg_rally_t1}"
        )

    # O3: Reinforce Mode Non-Collapse & Calibration
    r10 = b10.get("reinforce", {})
    r10_acc = r10.get("acc")
    g_o3a = r10_acc is not None and float(r10_acc) >= thr.min_10_15m_reinf_acc
    gates["O3a_10_15m_reinf_acc"] = g_o3a
    if not g_o3a:
        failures.append(f"O3a_10_15m_reinf_acc: {r10_acc} < {thr.min_10_15m_reinf_acc}")

    r10_ece = r10.get("ece")
    g_o3b = r10_ece is not None and float(r10_ece) <= thr.max_10_15m_reinf_ece
    gates["O3b_10_15m_reinf_ece"] = g_o3b
    if not g_o3b:
        failures.append(f"O3b_10_15m_reinf_ece: {r10_ece} > {thr.max_10_15m_reinf_ece}")

    r_all = ev["overall"].get("reinforce", {})
    r_mf1 = r_all.get("macro_f1")
    r_per = r_all.get("per_class", {})
    active_recs = [float(info["recall"]) for info in r_per.values() if int(info["n"]) > 0]
    min_r_rec = min(active_recs) if active_recs else 0.0
    g_o3c = (
        r_mf1 is not None
        and len(active_recs) > 0
        and float(r_mf1) >= thr.min_global_reinf_macro_f1
        and min_r_rec >= thr.min_reinf_class_recall
    )
    gates["O3c_reinf_macro_f1_noncollapse"] = g_o3c
    if not g_o3c:
        failures.append(
            f"O3c_reinf_macro_f1_noncollapse: macro_f1={r_mf1} "
            f"(min {thr.min_global_reinf_macro_f1}), "
            f"min_class_recall={min_r_rec:.4f} (min {thr.min_reinf_class_recall})"
        )

    # O4: Zero Leakage, Bundle Size & Parity
    g_o4a = bool(ev["leakage"]["passed"])
    gates["O4a_zero_leakage"] = g_o4a
    if not g_o4a:
        failures.append(f"O4a_zero_leakage: {ev['leakage']['issues']}")

    max_diff = float(ev["parity"]["max_abs_diff"])
    b_kb = float(ev["bundle_kb"])
    golden_ok = (not bool(ev["parity"].get("golden_file_present", False))) or (
        int(ev["parity"].get("checked_golden_vectors", 0)) > 0
    )
    g_o4b = (
        bool(ev["all_finite"])
        and golden_ok
        and b_kb <= thr.max_bundle_kb
        and max_diff <= thr.max_parity_diff
    )
    gates["O4b_bundle_size_and_parity"] = g_o4b
    if not g_o4b:
        failures.append(
            f"O4b_bundle_size_and_parity: finite={ev['all_finite']}, golden_ok={golden_ok}, "
            f"kb={b_kb:.2f}/{thr.max_bundle_kb}, diff={max_diff:.2e}/{thr.max_parity_diff:.1e}"
        )

    o1_passed = all(gates[k] for k in ("O1a_15m_next_expand_t1", "O1b_15m_runby_t1", "O1c_15m_flank_t1", "O1d_15m_max_task_ece"))
    o2_passed = all(gates[k] for k in ("O2a_zerg_matchup_mean_t1", "O2b_15m_zerg_rally_t1"))
    o3_passed = all(gates[k] for k in ("O3a_10_15m_reinf_acc", "O3b_10_15m_reinf_ece", "O3c_reinf_macro_f1_noncollapse"))
    o4_passed = gates["O4a_zero_leakage"] and gates["O4b_bundle_size_and_parity"]

    return {
        "all_passed": all(gates.values()),
        "pillars": {
            "O1_late_spatial": o1_passed,
            "O2_zerg_branching": o2_passed,
            "O3_reinforce_calibration": o3_passed,
            "O4_leakage_and_parity": o4_passed,
        },
        "gates": gates,
        "passed_count": sum(1 for v in gates.values() if v),
        "total_gates": len(gates),
        "failures": failures,
        "summary": {
            "15m_next_expand_t1": nx15,
            "15m_runby_t1": rb15,
            "15m_flank_t1": fl15,
            "15m_max_task_ece": max_ece15,
            "zerg_matchups": z_mus,
            "15m_zerg_rally_t1": z_rally_15,
            "10_15m_reinf_acc": r10_acc,
            "10_15m_reinf_ece": r10_ece,
            "global_reinf_macro_f1": r_mf1,
            "min_reinf_class_recall": round(min_r_rec, 5),
            "max_parity_diff": max_diff,
            "bundle_kb": b_kb,
        },
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", type=Path, required=True, help="Candidate OpsPointer JSON bundle")
    parser.add_argument("--dataset", type=Path, required=True, help="Verified ops_pointer_v{3,4}.npz")
    parser.add_argument("--summary-json", type=Path, default=None, help="Optional dataset summary JSON for leakage audit")
    parser.add_argument("--golden-json", type=Path, default=None, help="Optional golden_vectors.json")
    parser.add_argument("--out-json", type=Path, default=None, help="Optional JSON report output path")
    parser.add_argument("--cpu-threads", type=int, default=2)
    parser.add_argument("--strict", action="store_true", help="Exit with code 2 when any O1-O4 gate fails")
    args = parser.parse_args()

    if args.cpu_threads > 0:
        torch.set_num_threads(int(args.cpu_threads))
    dev = torch.device("cpu")

    ev = evaluate_ops_bundle(
        args.bundle,
        args.dataset,
        summary_json=args.summary_json,
        golden_json=args.golden_json,
        device=dev,
    )
    thresholds = OpsAuditThresholds()
    scored = score_ops_gates(ev, thresholds=thresholds)

    print(
        f"[OpsPointer sha={ev['model_sha256']} schema={ev['schema']} {ev['bundle_kb']:.1f}KB] "
        f"O1-O4={scored['passed_count']}/{scored['total_gates']} all_passed={scored['all_passed']}",
        flush=True,
    )
    for bname, _, _ in TIME_BUCKETS:
        b = ev["by_time_bucket"].get(bname, {})
        if b.get("n", 0) == 0:
            continue
        r = b.get("reinforce", {})
        print(
            f"  {bname:>5s} (n={b['n']:6d}): "
            f"mean_t1={b['mean_top1']:.3f} ece={b['mean_ece']:.4f} "
            f"max_ece={b['max_task_ece']:.4f} "
            f"reinf_acc={r.get('acc')} mf1={r.get('macro_f1')} rece={r.get('ece')}",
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
