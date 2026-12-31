"""Offline stratified ablation & G1 live-trace feature parity audit for W16 models.

Performs ZERO SC2 launches and enforces strict leak-free validation:
  1. Head-to-head apples-to-apples ablation of MacroMeta v5 vs live MacroMeta v4
     on identical held-out val_pro rows across overall, 9 matchups, per-strategy-cluster,
     5 progression windows (0-4m .. 18m+), 4 state milestones, and Random-race masking.
  2. Head-to-head apples-to-apples ablation of OpsPointer v3 vs live OpsPointer v2
     (BOTH canonical layout AND faithful simulation of Rust map_graph.rs's 13-slot scramble!)
     across all 8 pointer tasks, reinforce modes, windows, milestones, matchups, strategies,
     and Random-race masking.
  3. G1 live-trace feature parity audit on real W14 (v3.4-rc3) replays_24 games (Mothman
     perspective), checking finite/range/nonzero/z-shift coverage on all 90 MacroMeta v5
     features + 28 OpsPointer v3 node features + 22 global features, plus live prediction
     agreement/TV divergence and exact quantification of OpsPointer v2 live corruption
     under map_graph.rs's scrambled layout.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path
from typing import Any

import numpy as np
import torch

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
for _p in (str(HERE), str(REPO / "tools")):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import pro_macro_extract as PME
import pro_ops_extract as POE
import train_pro_macro_meta as TMM
import train_pro_ops_pointer as TOP


def _ensure_pylibs() -> None:
    pylibs = Path.home() / "sc2-local-arena" / "pylibs"
    if pylibs.is_dir() and str(pylibs) not in sys.path:
        sys.path.insert(0, str(pylibs))


def _tv_dist(p: np.ndarray, q: np.ndarray) -> float:
    return float(0.5 * np.abs(p - q).sum(axis=-1).mean()) if len(p) > 0 else 0.0


def _kl_dist(p: np.ndarray, q: np.ndarray) -> float:
    if len(p) == 0:
        return 0.0
    pc = np.clip(p.astype(np.float64), 1e-7, 1.0)
    qc = np.clip(q.astype(np.float64), 1e-7, 1.0)
    return float(np.sum(pc * (np.log(pc) - np.log(qc)), axis=-1).mean())


def scramble_ops_for_rust_map_graph_v2(
    nf_v3: np.ndarray,
    gf_v3: np.ndarray,
    nm: np.ndarray,
) -> tuple[np.ndarray, np.ndarray]:
    """Map canonical v3 OpsPointer features into the exact scrambled layout Rust map_graph.rs v2 emits."""
    n_rows, n_nodes, _ = nf_v3.shape
    nf_r = np.zeros((n_rows, n_nodes, 27), dtype=np.float32)
    valid = nm > 0.5

    # Slots 0..3: static map-role tags in map_graph.rs (0..1 OwnMainNat, 2..3 EnemyMainNat, choke, else Expansion)
    is_choke = nf_v3[:, :, 3] > 0.5
    for slot in range(n_nodes):
        if slot in (0, 1):
            nf_r[:, slot, 0] = np.where(~is_choke[:, slot], 1.0, 0.0)
        elif slot in (2, 3):
            nf_r[:, slot, 1] = np.where(~is_choke[:, slot], 1.0, 0.0)
        else:
            nf_r[:, slot, 2] = np.where(~is_choke[:, slot], 1.0, 0.0)
        nf_r[:, slot, 3] = np.where(is_choke[:, slot], 1.0, 0.0)

    # Slots 4..5: Rust divides by 120.0 (clamped 2.0) vs Python 140.0 (clamped 1.5)
    nf_r[:, :, 4] = np.clip(nf_v3[:, :, 4] * (140.0 / 120.0), 0.0, 2.0)
    nf_r[:, :, 5] = np.clip(nf_v3[:, :, 5] * (140.0 / 120.0), 0.0, 2.0)

    # Slots 6..16 & 18..19: exact 13-slot scramble from crates/mothman/src/local/map_graph.rs:658-678
    nf_r[:, :, 6] = nf_v3[:, :, 0]                                         # own_base -> own_army slot
    nf_r[:, :, 7] = nf_v3[:, :, 1]                                         # enemy_base -> own_workers slot
    nf_r[:, :, 8] = np.clip(nf_v3[:, :, 7] * (24.0 / 20.0), 0.0, 2.0)      # own_workers/20 -> own_static slot
    nf_r[:, :, 9] = np.clip(nf_v3[:, :, 10] * (24.0 / 20.0), 0.0, 2.0)     # enemy_workers/20 -> enemy_army slot
    nf_r[:, :, 10] = np.clip(nf_v3[:, :, 6] * (2500.0 / 3000.0), 0.0, 2.0) # own_army/3000 -> enemy_workers slot
    nf_r[:, :, 11] = np.clip(nf_v3[:, :, 9] * (2500.0 / 3000.0), 0.0, 2.0) # enemy_army/3000 -> enemy_static slot
    nf_r[:, :, 12] = np.clip(nf_v3[:, :, 8] * (800.0 / 1000.0), 0.0, 2.0)  # own_static/1000 -> min_d_own slot
    nf_r[:, :, 13] = np.clip(nf_v3[:, :, 11] * (800.0 / 1000.0), 0.0, 2.0) # enemy_static/1000 -> min_d_enemy slot
    nf_r[:, :, 14] = 0.0                                                   # own_heading_frac -> t_scout slot
    nf_r[:, :, 15] = (nf_v3[:, :, 18] > 0.35).astype(np.float32)           # exposure -> rec_atk slot
    nf_r[:, :, 16] = np.clip(1.0 - nf_v3[:, :, 14], 0.0, 1.0)              # INVERTED freshness -> fwd_rally slot
    nf_r[:, :, 17] = nf_v3[:, :, 17]                                       # min_ratio (MATCH)
    nf_r[:, :, 18] = nf_v3[:, :, 15] * 0.4                                 # deaths_val proxy -> runby_exp slot
    nf_r[:, :, 19] = nf_v3[:, :, 27]                                       # local_val_adv -> flank_angle slot
    nf_r[:, :, 20:27] = nf_v3[:, :, 20:27]                                 # 20..26 (MATCH)
    nf_r *= valid[:, :, None].astype(np.float32)

    gf_r = gf_v3[:, :14].copy()
    gf_r[:, 7] = np.clip(gf_r[:, 7], 0.0, 2.0)
    gf_r[:, 8] = np.clip(gf_r[:, 8], 0.0, 2.0)
    gf_r[:, 10] = np.clip(gf_r[:, 10] * 2.0, 0.0, 2.0)  # Rust /1000 vs Python /2000
    return nf_r, gf_r


@torch.no_grad()
def _run_macro_bundle_batch(
    bundle: dict[str, Any],
    x_raw: np.ndarray,
    device: torch.device,
    *,
    batch_size: int = 8192,
) -> dict[str, np.ndarray]:
    fdim = int(bundle["feature_dim"])
    net = TMM.load_macro_net_from_bundle(bundle).to(device).eval()
    mean = np.asarray(bundle["norm"]["mean"], dtype=np.float32)
    inv_std = np.asarray(bundle["norm"]["inv_std"], dtype=np.float32)
    ae = bundle["adaptive_exit"]
    max_loops = int(bundle["dims"]["max_loops"])
    kl_thresh = float(ae["kl_thresh"])
    min_loops = int(ae["min_loops"])
    fixedpt_eps = float(ae.get("fixedpt_eps", 0.0))

    x_in = x_raw[:, :fdim].astype(np.float32)
    x_norm = ((x_in - mean) * inv_std).astype(np.float32)

    pls, tls, ils, qvs, vvs, lps = [], [], [], [], [], []
    rls, cls, els, inls, ecls = [], [], [], [], []
    has_strat = int(bundle["schema"]) in (3, 4, 5)
    has_v4 = int(bundle["schema"]) in (4, 5)

    for s in range(0, len(x_norm), batch_size):
        bx = torch.from_numpy(x_norm[s : s + batch_size]).to(device)
        pl, tl, il, z, loops = TMM._infer_adaptive_batch(
            net,
            bx,
            max_loops=max_loops,
            kl_thresh=kl_thresh,
            min_loops=min_loops,
            fixedpt_eps=fixedpt_eps,
        )
        qv, vv = net.critic_from_z(z)
        pls.append(pl.cpu().numpy())
        tls.append(tl.cpu().numpy())
        ils.append(il.cpu().numpy())
        qvs.append(qv.cpu().numpy())
        vvs.append(vv.cpu().numpy())
        lps.append(loops.cpu().numpy())
        if has_strat:
            rl, cl, el, inl, ecl = net.strat_and_intel_from_z(z)
            rls.append(rl.cpu().numpy())
            cls.append(cl.cpu().numpy())
            els.append(el.cpu().numpy())
            if has_v4 and inl is not None and ecl is not None:
                inls.append(inl.cpu().numpy())
                ecls.append(ecl.cpu().numpy())

    out: dict[str, np.ndarray] = {
        "posture_logits": np.concatenate(pls, axis=0),
        "threat_logits": np.concatenate(tls, axis=0),
        "intent_logits": np.concatenate(ils, axis=0),
        "q_values": np.concatenate(qvs, axis=0),
        "v_values": np.concatenate(vvs, axis=0),
        "loops_used": np.concatenate(lps, axis=0),
    }
    if has_strat:
        out["research_logits"] = np.concatenate(rls, axis=0)
        out["comp_logits"] = np.concatenate(cls, axis=0)
        out["endgame_logits"] = np.concatenate(els, axis=0)
    if has_v4:
        out["intel_logits"] = np.concatenate(inls, axis=0)
        out["eco_raw"] = np.concatenate(ecls, axis=0)
    return out


@torch.no_grad()
def _run_ops_bundle_batch(
    bundle: dict[str, Any],
    nf_raw: np.ndarray,
    gf_raw: np.ndarray,
    nm_raw: np.ndarray,
    device: torch.device,
    *,
    batch_size: int = 4096,
) -> tuple[np.ndarray, np.ndarray]:
    ndim = int(bundle["node_feat_dim"])
    gdim = int(bundle["global_feat_dim"])
    net = TOP.load_ops_net_from_bundle(bundle).to(device).eval()
    n_mean = np.asarray(bundle["norm"]["node_mean"], dtype=np.float32)
    n_inv = np.asarray(bundle["norm"]["node_inv_std"], dtype=np.float32)
    g_mean = np.asarray(bundle["norm"]["global_mean"], dtype=np.float32)
    g_inv = np.asarray(bundle["norm"]["global_inv_std"], dtype=np.float32)

    xn = (((nf_raw[:, :, :ndim].astype(np.float32) - n_mean) * n_inv) * nm_raw[:, :, None]).astype(
        np.float32
    )
    xg = ((gf_raw[:, :gdim].astype(np.float32) - g_mean) * g_inv).astype(np.float32)

    nls, rls = [], []
    for s in range(0, len(xn), batch_size):
        nl, rl = net(
            torch.from_numpy(xn[s : s + batch_size]).to(device),
            torch.from_numpy(xg[s : s + batch_size]).to(device),
            torch.from_numpy(nm_raw[s : s + batch_size].astype(np.float32)).to(device),
        )
        nls.append(nl.cpu().numpy())
        rls.append(rl.cpu().numpy())
    return np.concatenate(nls, axis=0), np.concatenate(rls, axis=0)


def _eval_macro_slice(
    bundle: dict[str, Any],
    preds: dict[str, np.ndarray],
    mask: np.ndarray,
    x_va: np.ndarray,
    yp_va: np.ndarray,
    yt_va: np.ndarray,
    yi_va: np.ndarray,
    mc_va: np.ndarray,
    y_res_va: np.ndarray,
    y_res_m_va: np.ndarray,
    y_cmp_va: np.ndarray,
    y_cmp_m_va: np.ndarray,
    y_end_va: np.ndarray,
    y_end_m_va: np.ndarray,
    y_int_va: np.ndarray,
    y_int_m_va: np.ndarray,
    y_eco_va: np.ndarray,
    y_eco_m_va: np.ndarray,
    res_names: list[str],
    cmp_names: list[str],
    end_names: list[str],
    int_names: list[str],
    eco_names: list[str],
) -> dict[str, Any]:
    n_rows = int(mask.sum())
    if n_rows < 20:
        return {"rows": n_rows}
    cal = bundle["calibration"]
    t_post = float(cal["posture_temp"])
    t_thr = np.asarray(cal["threat_temps"], dtype=np.float32)
    t_int = float(cal["intent_temp"])

    pp = TMM._np_softmax(preds["posture_logits"][mask] / t_post)
    tp = TMM._np_sigmoid(preds["threat_logits"][mask] / t_thr)
    ip = TMM._np_softmax(preds["intent_logits"][mask] / t_int)

    yp_s = yp_va[mask]
    yt_s = yt_va[mask]
    yi_s = yi_va[mask]
    x_s = x_va[mask]
    ucl = x_s[:, 31] < 0.5
    uair = x_s[:, 30] < 1e-4

    p_auc = TMM.macro_ovr_auc(yp_s, pp, TMM.NUM_POSTURES)[0]
    i_auc = TMM.macro_ovr_auc(yi_s, ip, TMM.NUM_INTENTS)[0]
    top2 = np.argsort(ip, axis=1)[:, -2:]
    i_top2 = float(np.mean((top2[:, 0] == yi_s) | (top2[:, 1] == yi_s)))

    # Shared-head metrics (exact overlapping indices between v4 and v5)
    n_res_b = len(cal["research_temps"])
    n_cmp_b = len(cal["comp_temps"])
    n_int_b = len(cal["intel_temps"])

    r_shared = TMM._eval_multilabel_head(
        preds["research_logits"][mask, :7],
        y_res_va[mask, :7],
        y_res_m_va[mask, :7],
        cal["research_temps"][:7],
        res_names[:7],
    )
    r_full = TMM._eval_multilabel_head(
        preds["research_logits"][mask, :n_res_b],
        y_res_va[mask, :n_res_b],
        y_res_m_va[mask, :n_res_b],
        cal["research_temps"][:n_res_b],
        res_names[:n_res_b],
    )
    c_shared = TMM._eval_multilabel_head(
        preds["comp_logits"][mask, :17],
        y_cmp_va[mask, :17],
        y_cmp_m_va[mask, :17],
        cal["comp_temps"][:17],
        cmp_names[:17],
    )
    c_full = TMM._eval_multilabel_head(
        preds["comp_logits"][mask, :n_cmp_b],
        y_cmp_va[mask, :n_cmp_b],
        y_cmp_m_va[mask, :n_cmp_b],
        cal["comp_temps"][:n_cmp_b],
        cmp_names[:n_cmp_b],
    )
    e_full = TMM._eval_multilabel_head(
        preds["endgame_logits"][mask],
        y_end_va[mask],
        y_end_m_va[mask],
        cal["endgame_temps"],
        end_names,
    )
    in_shared = TMM._eval_multilabel_head(
        preds["intel_logits"][mask, :8],
        y_int_va[mask, :8],
        y_int_m_va[mask, :8],
        cal["intel_temps"][:8],
        int_names[:8],
    )
    in_full = TMM._eval_multilabel_head(
        preds["intel_logits"][mask, :n_int_b],
        y_int_va[mask, :n_int_b],
        y_int_m_va[mask, :n_int_b],
        cal["intel_temps"][:n_int_b],
        int_names[:n_int_b],
    )
    eco_res = TMM._eval_eco_targets(
        preds["eco_raw"][mask],
        y_eco_va[mask],
        y_eco_m_va[mask],
        eco_names,
    )

    q_tk = preds["q_values"][mask][np.arange(n_rows), yi_s]
    mc_s = mc_va[mask]
    q_corr = (
        round(float(np.corrcoef(q_tk, mc_s)[0, 1]), 5)
        if float(np.std(q_tk)) > 1e-8 and float(np.std(mc_s)) > 1e-8
        else 0.0
    )

    return {
        "rows": n_rows,
        "mean_loops": round(float(preds["loops_used"][mask].mean()), 3),
        "posture_acc": round(float((pp.argmax(axis=1) == yp_s).mean()), 5),
        "posture_ovr_auc": round(p_auc, 5),
        "posture_ece": round(TMM.multiclass_ece(yp_s, pp), 5),
        "cloak_unseen_auroc": round(TMM.roc_auc_score(yt_s[ucl, 0], tp[ucl, 0]), 5) if ucl.any() else 0.5,
        "air_unseen_auroc": round(TMM.roc_auc_score(yt_s[uair, 1], tp[uair, 1]), 5) if uair.any() else 0.5,
        "intent_top1": round(float((ip.argmax(axis=1) == yi_s).mean()), 5),
        "intent_top2": round(i_top2, 5),
        "intent_ovr_auc": round(i_auc, 5),
        "intent_ece": round(TMM.multiclass_ece(yi_s, ip), 5),
        "research_shared7_auc": r_shared["macro_auroc"],
        "research_full_auc": r_full["macro_auroc"],
        "research_full_ece": r_full["macro_ece"],
        "comp_shared17_auc": c_shared["macro_auroc"],
        "comp_full_auc": c_full["macro_auroc"],
        "comp_full_ece": c_full["macro_ece"],
        "endgame_auc": e_full["macro_auroc"],
        "endgame_ece": e_full["macro_ece"],
        "intel_shared8_auc": in_shared["macro_auroc"],
        "intel_full_auc": in_full["macro_auroc"],
        "intel_full_ece": in_full["macro_ece"],
        "eco_mae": eco_res["mean_mae"],
        "eco_r2": eco_res["mean_r2"],
        "critic_corr_q_mc": q_corr,
        "new_v5_per_class_auc": {
            **(
                {"research:overlord_speed": r_full["per_class_auroc"].get("overlord_speed", -1.0)}
                if n_res_b >= 8
                else {}
            ),
            **(
                {"intel:terran_spotter_depot": in_full["per_class_auroc"].get("terran_spotter_depot", -1.0)}
                if n_int_b >= 9
                else {}
            ),
            **{
                f"comp:{cn}": c_full["per_class_auroc"].get(cn, -1.0)
                for cn in cmp_names[17:]
                if n_cmp_b >= 25
            },
        },
    }


def _eval_ops_slice(
    bundle: dict[str, Any],
    nl: np.ndarray,
    rl: np.ndarray,
    mask: np.ndarray,
    nm_va: np.ndarray,
    yn_va: np.ndarray,
    ynv_va: np.ndarray,
    yr_va: np.ndarray,
    yrv_va: np.ndarray,
    task_names: list[str],
    reinf_names: list[str],
) -> dict[str, Any]:
    n_rows = int(mask.sum())
    if n_rows < 20:
        return {"rows": n_rows}
    cal = bundle["calibration"]
    p_temps = [float(v) for v in cal["pointer_temps"]]
    r_temp = float(cal["reinforce_temp"])

    task_top1: dict[str, float] = {}
    task_top2: dict[str, float] = {}
    task_ece: dict[str, float] = {}
    top1_vals: list[float] = []
    ece_vals: list[float] = []
    for t, tname in enumerate(task_names):
        tm = mask & ynv_va[:, t] & (yn_va[:, t] >= 0)
        if int(tm.sum()) < 10:
            continue
        yt_s = yn_va[tm, t]
        m_s = nm_va[tm] > 0.5
        lt_cal = np.where(m_s, nl[tm, t, :] / p_temps[t], -1e9)
        probs = np.where(m_s, TOP._np_softmax(lt_cal), 0.0)
        top2 = np.argsort(lt_cal, axis=1)[:, -2:]
        a1 = float((top2[:, -1] == yt_s).mean())
        a2 = float(((top2[:, -1] == yt_s) | (top2[:, -2] == yt_s)).mean())
        ec = TOP.multiclass_ece(yt_s, probs)
        task_top1[tname] = round(a1, 5)
        task_top2[tname] = round(a2, 5)
        task_ece[tname] = round(ec, 5)
        top1_vals.append(a1)
        ece_vals.append(ec)

    rm = mask & yrv_va
    reinf_out: dict[str, Any] = {"rows": int(rm.sum())}
    if int(rm.sum()) >= 20:
        yr_s = yr_va[rm]
        rp = TOP._np_softmax(rl[rm] / r_temp)
        rf1, r_per = TOP.macro_f1(yr_s, rp.argmax(axis=1), TOP.NUM_REINFORCE_MODES)
        reinf_out.update({
            "acc": round(float((rp.argmax(axis=1) == yr_s).mean()), 5),
            "macro_f1": round(rf1, 5),
            "per_class_f1": dict(zip(reinf_names, r_per)),
            "ece_cal": round(TOP.multiclass_ece(yr_s, rp), 5),
        })

    return {
        "rows": n_rows,
        "mean_task_top1": round(float(np.mean(top1_vals)) if top1_vals else 0.0, 5),
        "mean_task_ece": round(float(np.mean(ece_vals)) if ece_vals else 0.0, 5),
        "task_top1": task_top1,
        "task_top2": task_top2,
        "task_ece": task_ece,
        "reinforce": reinf_out,
    }


def _detect_mothman_side_and_matchup(rpath: Path) -> tuple[int, str, float] | None:
    """Read replay.details from a real W14 replay to get (mothman_side, matchup, outcome)."""
    _ensure_pylibs()
    from clips import _streams

    race_letter = {"Protoss": "P", "Terran": "T", "Zerg": "Z"}
    try:
        with _streams(rpath) as (archive, _header, proto):
            det_raw = archive.read_file("replay.details")
            if not det_raw:
                return None
            det = proto.decode_replay_details(det_raw)
            plist = det.get("m_playerList") or ()
            if len(plist) < 2:
                return None
            sides: list[tuple[int, str, str, int]] = []
            for idx, p in enumerate(plist[:2]):
                name = (p.get("m_name") or b"").decode("utf-8", errors="replace")
                race = (p.get("m_race") or b"").decode("utf-8", errors="replace")
                res = int(p.get("m_result") or 0)
                sides.append((idx + 1, name, race_letter.get(race, "?"), res))
            moth = next((s for s in sides if "mothman" in s[1].lower()), None)
            if moth is None:
                return None
            opp = next(s for s in sides if s[0] != moth[0])
            if moth[2] not in ("P", "T", "Z") or opp[2] not in ("P", "T", "Z"):
                return None
            outcome = 1.0 if moth[3] == 1 else (-1.0 if moth[3] == 2 else 0.0)
            return moth[0], f"{moth[2]}v{opp[2]}", outcome
    except (OSError, KeyError, ValueError, TypeError, StopIteration):
        return None


def _feature_parity_table(
    live_mat: np.ndarray,
    pro_mat: np.ndarray,
    names: list[str],
) -> dict[str, Any]:
    """Compare per-feature live distribution against val_pro for G1 feature parity."""
    per_feat: list[dict[str, Any]] = []
    flagged: list[dict[str, Any]] = []
    for i, fname in enumerate(names):
        lv = live_mat[:, i].astype(np.float64)
        pv = pro_mat[:, i].astype(np.float64)
        finite_ok = bool(np.isfinite(lv).all())
        lv_f = lv[np.isfinite(lv)]
        pv_f = pv[np.isfinite(pv)]
        l_mean = float(lv_f.mean()) if len(lv_f) else 0.0
        p_mean = float(pv_f.mean()) if len(pv_f) else 0.0
        p_std = float(pv_f.std()) if len(pv_f) else 0.0
        z_shift = abs(l_mean - p_mean) / max(p_std, 1e-3)
        l_nz = float((np.abs(lv_f) > 1e-6).mean()) if len(lv_f) else 0.0
        p_nz = float((np.abs(pv_f) > 1e-6).mean()) if len(pv_f) else 0.0
        entry = {
            "idx": i,
            "name": fname,
            "finite_ok": finite_ok,
            "live_min": round(float(lv_f.min()), 4) if len(lv_f) else 0.0,
            "live_p50": round(float(np.percentile(lv_f, 50)), 4) if len(lv_f) else 0.0,
            "live_p95": round(float(np.percentile(lv_f, 95)), 4) if len(lv_f) else 0.0,
            "live_max": round(float(lv_f.max()), 4) if len(lv_f) else 0.0,
            "live_mean": round(l_mean, 4),
            "pro_mean": round(p_mean, 4),
            "live_nz": round(l_nz, 4),
            "pro_nz": round(p_nz, 4),
            "z_shift": round(z_shift, 3),
        }
        per_feat.append(entry)
        dead_in_live = (p_nz >= 0.05) and (l_nz < 0.005)
        if (not finite_ok) or dead_in_live or z_shift >= 2.0:
            flagged.append({
                "idx": i,
                "name": fname,
                "reason": (
                    "non_finite"
                    if not finite_ok
                    else ("dead_in_live" if dead_in_live else "z_shift>=2.0")
                ),
                "live_mean": entry["live_mean"],
                "pro_mean": entry["pro_mean"],
                "live_nz": entry["live_nz"],
                "pro_nz": entry["pro_nz"],
                "z_shift": entry["z_shift"],
            })
    return {
        "feature_count": len(names),
        "all_finite": all(e["finite_ok"] for e in per_feat),
        "max_z_shift": round(max((e["z_shift"] for e in per_feat), default=0.0), 3),
        "flagged_count": len(flagged),
        "flagged": flagged,
        "per_feature": per_feat,
    }


def run_audit(
    *,
    macro_v5_npz: Path,
    macro_v5_json: Path,
    macro_v4_json: Path,
    ops_v3_npz: Path,
    ops_v3_json: Path,
    ops_v2_json: Path,
    live_replays_dir: Path | None,
    out_json: Path,
    out_md: Path,
    device_str: str = "auto",
    cpu_threads: int = 4,
) -> dict[str, Any]:
    t0 = time.monotonic()
    if cpu_threads > 0:
        torch.set_num_threads(int(cpu_threads))
    device = (
        torch.device("cuda" if torch.cuda.is_available() else "cpu")
        if device_str == "auto"
        else torch.device(device_str)
    )

    # =========================================================================
    # Part 1: MacroMeta v5 vs live MacroMeta v4 on identical val_pro
    # =========================================================================
    m_raw = np.load(macro_v5_npz, allow_pickle=False)
    m_split = m_raw["split"].astype(np.int8)
    m_src = m_raw["source"].astype(np.int8)
    m_va = (m_split == 1) & (m_src == 0)

    r_step = m_raw["r_step"].astype(np.float32)
    done = m_raw["done"].astype(np.bool_)
    _, _, _, _, mc_all = TMM.compute_nstep_and_mc_returns(r_step, done, gamma=0.96, n_step=6)

    x_m_va = m_raw["X"][m_va].astype(np.float32)
    yp_va = m_raw["y_posture"][m_va].astype(np.int64)
    yt_va = m_raw["y_threats"][m_va].astype(np.float32)
    yi_va = m_raw["y_intent"][m_va].astype(np.int64)
    mc_va = mc_all[m_va]
    y_res_va = m_raw["y_research"][m_va].astype(np.float32)
    y_res_m_va = m_raw["y_research_mask"][m_va].astype(np.bool_)
    y_cmp_va = m_raw["y_comp"][m_va].astype(np.float32)
    y_cmp_m_va = m_raw["y_comp_mask"][m_va].astype(np.bool_)
    y_end_va = m_raw["y_endgame"][m_va].astype(np.float32)
    y_end_m_va = m_raw["y_endgame_mask"][m_va].astype(np.bool_)
    y_int_va = m_raw["y_intel"][m_va].astype(np.float32)
    y_int_m_va = m_raw["y_intel_mask"][m_va].astype(np.bool_)
    y_eco_va = m_raw["y_eco_targets"][m_va].astype(np.float32)
    y_eco_m_va = m_raw["y_eco_target_mask"][m_va].astype(np.bool_)

    m_tick_va = m_raw["tick"][m_va].astype(np.int32)
    m_mu_va = m_raw["matchup_id"][m_va].astype(np.int8)
    m_st_va = m_raw["own_strat_id"][m_va].astype(np.int8)
    m_ms_va = m_raw["milestone_flags"][m_va].astype(np.uint8)
    m_feat_names = [str(v) for v in m_raw["feature_names"].tolist()]
    res_names = [str(v) for v in m_raw["research_names"].tolist()]
    cmp_names = [str(v) for v in m_raw["comp_names"].tolist()]
    end_names = [str(v) for v in m_raw["endgame_names"].tolist()]
    int_names = [str(v) for v in m_raw["intel_names"].tolist()]
    eco_names = [str(v) for v in m_raw["eco_target_names"].tolist()]
    mu_names = [str(v) for v in m_raw["matchup_names"].tolist()]
    strat_names = [str(v) for v in m_raw["strategy_names"].tolist()]

    b_m5 = json.loads(macro_v5_json.read_bytes())
    b_m4 = json.loads(macro_v4_json.read_bytes())
    TMM.validate_macro_bundle(b_m5)
    TMM.validate_macro_bundle(b_m4)

    p_m5 = _run_macro_bundle_batch(b_m5, x_m_va, device)
    p_m4 = _run_macro_bundle_batch(b_m4, x_m_va, device)

    # Random-race masking ablation (opponent race unseen: cols 3..5=0 + col 88=0)
    x_m_rand = x_m_va.copy()
    x_m_rand[:, 3:6] = 0.0
    x_m_rand[:, 88] = 0.0
    p_m5_rand = _run_macro_bundle_batch(b_m5, x_m_rand, device)
    p_m4_rand = _run_macro_bundle_batch(b_m4, x_m_rand, device)

    m_all = np.ones(len(x_m_va), dtype=bool)
    m_eval_args = (
        x_m_va, yp_va, yt_va, yi_va, mc_va,
        y_res_va, y_res_m_va, y_cmp_va, y_cmp_m_va, y_end_va, y_end_m_va,
        y_int_va, y_int_m_va, y_eco_va, y_eco_m_va,
        res_names, cmp_names, end_names, int_names, eco_names,
    )

    macro_ablation: dict[str, Any] = {
        "val_pro_rows": len(x_m_va),
        "overall": {
            "v5": _eval_macro_slice(b_m5, p_m5, m_all, *m_eval_args),
            "v4": _eval_macro_slice(b_m4, p_m4, m_all, *m_eval_args),
        },
        "random_opp_masked": {
            "v5": _eval_macro_slice(b_m5, p_m5_rand, m_all, *m_eval_args),
            "v4": _eval_macro_slice(b_m4, p_m4_rand, m_all, *m_eval_args),
        },
        "by_window": {
            wn: {
                "v5": _eval_macro_slice(b_m5, p_m5, (m_tick_va >= lo) & (m_tick_va < hi), *m_eval_args),
                "v4": _eval_macro_slice(b_m4, p_m4, (m_tick_va >= lo) & (m_tick_va < hi), *m_eval_args),
            }
            for wn, lo, hi in PME.PROGRESSION_WINDOWS
        },
        "by_milestone": {
            mn: {
                "v5": _eval_macro_slice(b_m5, p_m5, (m_ms_va & (1 << bi)) != 0, *m_eval_args),
                "v4": _eval_macro_slice(b_m4, p_m4, (m_ms_va & (1 << bi)) != 0, *m_eval_args),
            }
            for bi, mn in enumerate(PME.STATE_MILESTONE_NAMES)
        },
        "by_matchup": {
            mn: {
                "v5": _eval_macro_slice(b_m5, p_m5, m_mu_va == mi, *m_eval_args),
                "v4": _eval_macro_slice(b_m4, p_m4, m_mu_va == mi, *m_eval_args),
            }
            for mi, mn in enumerate(mu_names)
        },
        "by_own_strategy": {
            sn: {
                "v5": _eval_macro_slice(b_m5, p_m5, m_st_va == si, *m_eval_args),
                "v4": _eval_macro_slice(b_m4, p_m4, m_st_va == si, *m_eval_args),
            }
            for si, sn in enumerate(strat_names)
            if int((m_st_va == si).sum()) >= 100
        },
    }

    # =========================================================================
    # Part 2: OpsPointer v3 vs live OpsPointer v2 (canonical AND Rust-scrambled!)
    # =========================================================================
    o_raw = np.load(ops_v3_npz, allow_pickle=False)
    o_va = o_raw["split"].astype(np.int8) == 1
    nf_va = o_raw["node_feats"][o_va].astype(np.float32)
    gf_va = o_raw["global_feats"][o_va].astype(np.float32)
    nm_va = o_raw["node_mask"][o_va].astype(np.float32)
    yn_va = o_raw["y_node_target"][o_va].astype(np.int64)
    ynv_va = o_raw["y_node_valid"][o_va].astype(np.bool_)
    yr_va = o_raw["y_reinforce_mode"][o_va].astype(np.int64)
    yrv_va = o_raw["y_reinforce_valid"][o_va].astype(np.bool_)
    o_tick_va = o_raw["tick"][o_va].astype(np.int32)
    o_mu_va = o_raw["matchup_id"][o_va].astype(np.int8)
    o_st_va = o_raw["own_strat_id"][o_va].astype(np.int8)
    o_ms_va = o_raw["milestone_flags"][o_va].astype(np.uint8)
    o_nf_names = [str(v) for v in o_raw["node_feature_names"].tolist()]
    o_gf_names = [str(v) for v in o_raw["global_feature_names"].tolist()]
    o_task_names = [str(v) for v in o_raw["task_names"].tolist()]
    o_reinf_names = [str(v) for v in o_raw["reinforce_names"].tolist()]

    b_o3 = json.loads(ops_v3_json.read_bytes())
    b_o2 = json.loads(ops_v2_json.read_bytes())
    TOP.validate_ops_bundle(b_o3)
    TOP.validate_ops_bundle(b_o2)

    nl_o3, rl_o3 = _run_ops_bundle_batch(b_o3, nf_va, gf_va, nm_va, device)
    nl_o2_can, rl_o2_can = _run_ops_bundle_batch(b_o2, nf_va, gf_va, nm_va, device)
    nf_va_scr, gf_va_scr = scramble_ops_for_rust_map_graph_v2(nf_va, gf_va, nm_va)
    nl_o2_scr, rl_o2_scr = _run_ops_bundle_batch(b_o2, nf_va_scr, gf_va_scr, nm_va, device)

    # Random-race masking ablation for OpsPointer
    gf_va_rand = gf_va.copy()
    gf_va_rand[:, 3:6] = 0.0
    gf_va_rand[:, 16] = 0.0
    nl_o3_rand, rl_o3_rand = _run_ops_bundle_batch(b_o3, nf_va, gf_va_rand, nm_va, device)
    nl_o2_rand, rl_o2_rand = _run_ops_bundle_batch(b_o2, nf_va, gf_va_rand, nm_va, device)

    o_all = np.ones(len(nf_va), dtype=bool)
    o_ge2m = o_tick_va >= POE.OPS_START_TICK
    o_eval_args = (nm_va, yn_va, ynv_va, yr_va, yrv_va, o_task_names, o_reinf_names)

    ops_ablation: dict[str, Any] = {
        "val_pro_rows_all_ge1m": len(nf_va),
        "val_pro_rows_shared_ge2m": int(o_ge2m.sum()),
        "overall_ge1m": {
            "v3": _eval_ops_slice(b_o3, nl_o3, rl_o3, o_all, *o_eval_args),
            "v2_canonical": _eval_ops_slice(b_o2, nl_o2_can, rl_o2_can, o_all, *o_eval_args),
            "v2_rust_scrambled": _eval_ops_slice(b_o2, nl_o2_scr, rl_o2_scr, o_all, *o_eval_args),
        },
        "overall_shared_ge2m": {
            "v3": _eval_ops_slice(b_o3, nl_o3, rl_o3, o_ge2m, *o_eval_args),
            "v2_canonical": _eval_ops_slice(b_o2, nl_o2_can, rl_o2_can, o_ge2m, *o_eval_args),
            "v2_rust_scrambled": _eval_ops_slice(b_o2, nl_o2_scr, rl_o2_scr, o_ge2m, *o_eval_args),
        },
        "random_opp_masked": {
            "v3": _eval_ops_slice(b_o3, nl_o3_rand, rl_o3_rand, o_ge2m, *o_eval_args),
            "v2_canonical": _eval_ops_slice(b_o2, nl_o2_rand, rl_o2_rand, o_ge2m, *o_eval_args),
        },
        "by_window": {
            wn: {
                "v3": _eval_ops_slice(b_o3, nl_o3, rl_o3, (o_tick_va >= lo) & (o_tick_va < hi), *o_eval_args),
                "v2_canonical": _eval_ops_slice(b_o2, nl_o2_can, rl_o2_can, (o_tick_va >= lo) & (o_tick_va < hi), *o_eval_args),
                "v2_rust_scrambled": _eval_ops_slice(b_o2, nl_o2_scr, rl_o2_scr, (o_tick_va >= lo) & (o_tick_va < hi), *o_eval_args),
            }
            for wn, lo, hi in PME.PROGRESSION_WINDOWS
        },
        "by_milestone": {
            mn: {
                "v3": _eval_ops_slice(b_o3, nl_o3, rl_o3, (o_ms_va & (1 << bi)) != 0, *o_eval_args),
                "v2_canonical": _eval_ops_slice(b_o2, nl_o2_can, rl_o2_can, (o_ms_va & (1 << bi)) != 0, *o_eval_args),
                "v2_rust_scrambled": _eval_ops_slice(b_o2, nl_o2_scr, rl_o2_scr, (o_ms_va & (1 << bi)) != 0, *o_eval_args),
            }
            for bi, mn in enumerate(PME.STATE_MILESTONE_NAMES)
        },
        "by_matchup": {
            mn: {
                "v3": _eval_ops_slice(b_o3, nl_o3, rl_o3, o_mu_va == mi, *o_eval_args),
                "v2_canonical": _eval_ops_slice(b_o2, nl_o2_can, rl_o2_can, o_mu_va == mi, *o_eval_args),
                "v2_rust_scrambled": _eval_ops_slice(b_o2, nl_o2_scr, rl_o2_scr, o_mu_va == mi, *o_eval_args),
            }
            for mi, mn in enumerate(mu_names)
        },
        "by_own_strategy": {
            sn: {
                "v3": _eval_ops_slice(b_o3, nl_o3, rl_o3, o_st_va == si, *o_eval_args),
                "v2_canonical": _eval_ops_slice(b_o2, nl_o2_can, rl_o2_can, o_st_va == si, *o_eval_args),
                "v2_rust_scrambled": _eval_ops_slice(b_o2, nl_o2_scr, rl_o2_scr, o_st_va == si, *o_eval_args),
            }
            for si, sn in enumerate(strat_names)
            if int((o_st_va == si).sum()) >= 100
        },
    }

    # =========================================================================
    # Part 3: G1 Live-Trace Feature Parity Audit on Real W14 replays_24
    # =========================================================================
    g1_live: dict[str, Any] = {"replays_parsed": 0}
    if live_replays_dir is not None and live_replays_dir.is_dir():
        replay_files = sorted(live_replays_dir.glob("*.SC2Replay"))
        live_mx_parts: list[np.ndarray] = []
        live_nf_parts: list[np.ndarray] = []
        live_gf_parts: list[np.ndarray] = []
        live_nm_parts: list[np.ndarray] = []
        parsed_cnt = 0
        for rp in replay_files:
            meta = _detect_mothman_side_and_matchup(rp)
            if meta is None:
                continue
            our_side, matchup, outcome = meta
            pm = PME._parse_tracker_replay(rp, parse_game_events=True)
            if pm is not None:
                opp_post = PME._infer_posture(pm["units"], 3 - our_side)
                ext = PME._extract_perspective_rows(
                    units=pm["units"],
                    pos_ticks_by_tag=pm["pos_ticks"],
                    pos_xy_by_tag=pm["pos_xy"],
                    econ_by_side=pm["econ_by_side"],
                    upgrades_by_side=pm["upgrades_by_side"],
                    our_side=our_side,
                    matchup=matchup,
                    outcome=outcome,
                    opp_posture_idx=opp_post,
                    is_rush_profile=False,
                    end_tick=pm["end_tick"],
                    upgrade_events_by_side=pm["upgrade_events_by_side"],
                    mineral_born_total=pm["mineral_born_total"],
                    mineral_died_ticks=pm["mineral_died_ticks"],
                    mineral_patches=pm["mineral_patches"],
                    recon_cmds_by_side=pm["recon_cmds_by_side"],
                    is_pro_source=False,
                    schema_version=5,
                )
                if ext is not None and len(ext[0]) > 0:
                    live_mx_parts.append(ext[0])

            po = POE._parse_ops_replay(rp, parse_game_events=True)
            if po is not None:
                o_res = POE._extract_ops_perspective(
                    units=po["units"],
                    pos_ticks_by_tag=po["pos_ticks"],
                    pos_xy_by_tag=po["pos_xy"],
                    econ_by_side=po["econ_by_side"],
                    bases=po["bases"],
                    watchtowers=po["watchtowers"],
                    our_side=our_side,
                    matchup=matchup,
                    end_tick=po["end_tick"],
                    recon_cmds_by_side=po["recon_cmds_by_side"],
                    upgrade_events_by_side=po.get("upgrade_events_by_side"),
                    schema_version=3,
                )
                if len(o_res[0]) > 0:
                    live_nf_parts.append(o_res[0])
                    live_nm_parts.append(o_res[1])
                    live_gf_parts.append(o_res[2])
            parsed_cnt += 1

        g1_live["replays_found"] = len(replay_files)
        g1_live["replays_parsed"] = parsed_cnt

        if live_mx_parts:
            x_live = np.concatenate(live_mx_parts, axis=0)
            g1_live["macro_live_rows"] = len(x_live)
            g1_live["macro_feature_parity"] = _feature_parity_table(x_live, x_m_va, m_feat_names)

            p5_l = _run_macro_bundle_batch(b_m5, x_live, device)
            p4_l = _run_macro_bundle_batch(b_m4, x_live, device)
            ip5 = TMM._np_softmax(p5_l["intent_logits"] / float(b_m5["calibration"]["intent_temp"]))
            ip4 = TMM._np_softmax(p4_l["intent_logits"] / float(b_m4["calibration"]["intent_temp"]))
            pp5 = TMM._np_softmax(p5_l["posture_logits"] / float(b_m5["calibration"]["posture_temp"]))
            pp4 = TMM._np_softmax(p4_l["posture_logits"] / float(b_m4["calibration"]["posture_temp"]))
            g1_live["macro_live_pred_comparison"] = {
                "v5_mean_loops": round(float(p5_l["loops_used"].mean()), 3),
                "v4_mean_loops": round(float(p4_l["loops_used"].mean()), 3),
                "intent_tv_v5_vs_v4": round(_tv_dist(ip5, ip4), 4),
                "intent_top1_agree_v5_vs_v4": round(float((ip5.argmax(axis=1) == ip4.argmax(axis=1)).mean()), 4),
                "posture_tv_v5_vs_v4": round(_tv_dist(pp5, pp4), 4),
                "v5_all_outputs_finite": bool(all(np.isfinite(v).all() for v in p5_l.values())),
            }

        if live_nf_parts:
            nf_live = np.concatenate(live_nf_parts, axis=0)
            nm_live = np.concatenate(live_nm_parts, axis=0)
            gf_live = np.concatenate(live_gf_parts, axis=0)
            g1_live["ops_live_rows"] = len(nf_live)
            g1_live["ops_node_feature_parity"] = _feature_parity_table(
                nf_live[nm_live > 0.5], nf_va[nm_va > 0.5], o_nf_names
            )
            g1_live["ops_global_feature_parity"] = _feature_parity_table(
                gf_live, gf_va, o_gf_names
            )

            nl3_l, rl3_l = _run_ops_bundle_batch(b_o3, nf_live, gf_live, nm_live, device)
            nl2_can_l, rl2_can_l = _run_ops_bundle_batch(b_o2, nf_live, gf_live, nm_live, device)
            nf_l_scr, gf_l_scr = scramble_ops_for_rust_map_graph_v2(nf_live, gf_live, nm_live)
            nl2_scr_l, rl2_scr_l = _run_ops_bundle_batch(b_o2, nf_l_scr, gf_l_scr, nm_live, device)

            m_l = nm_live > 0.5
            pt2 = [float(v) for v in b_o2["calibration"]["pointer_temps"]]
            pt3 = [float(v) for v in b_o3["calibration"]["pointer_temps"]]
            scramble_impact: dict[str, Any] = {}
            v3_vs_v2_can: dict[str, Any] = {}
            for t, tname in enumerate(o_task_names):
                p2c = np.where(m_l, TOP._np_softmax(np.where(m_l, nl2_can_l[:, t, :] / pt2[t], -1e9)), 0.0)
                p2s = np.where(m_l, TOP._np_softmax(np.where(m_l, nl2_scr_l[:, t, :] / pt2[t], -1e9)), 0.0)
                p3 = np.where(m_l, TOP._np_softmax(np.where(m_l, nl3_l[:, t, :] / pt3[t], -1e9)), 0.0)
                scramble_impact[tname] = {
                    "top1_agree_canonical_vs_rust_scrambled": round(
                        float((p2c.argmax(axis=1) == p2s.argmax(axis=1)).mean()), 4
                    ),
                    "tv_canonical_vs_rust_scrambled": round(_tv_dist(p2c, p2s), 4),
                }
                v3_vs_v2_can[tname] = {
                    "top1_agree_v3_vs_v2_canonical": round(
                        float((p3.argmax(axis=1) == p2c.argmax(axis=1)).mean()), 4
                    ),
                    "tv_v3_vs_v2_canonical": round(_tv_dist(p3, p2c), 4),
                }
            rp2c = TOP._np_softmax(rl2_can_l / float(b_o2["calibration"]["reinforce_temp"]))
            rp2s = TOP._np_softmax(rl2_scr_l / float(b_o2["calibration"]["reinforce_temp"]))
            rp3 = TOP._np_softmax(rl3_l / float(b_o3["calibration"]["reinforce_temp"]))
            g1_live["ops_live_pred_comparison"] = {
                "v3_all_outputs_finite": bool(np.isfinite(nl3_l).all() and np.isfinite(rl3_l).all()),
                "v2_rust_scramble_corruption": {
                    "mean_top1_agree": round(
                        float(np.mean([v["top1_agree_canonical_vs_rust_scrambled"] for v in scramble_impact.values()])),
                        4,
                    ),
                    "mean_tv": round(
                        float(np.mean([v["tv_canonical_vs_rust_scrambled"] for v in scramble_impact.values()])),
                        4,
                    ),
                    "reinforce_top1_agree": round(
                        float((rp2c.argmax(axis=1) == rp2s.argmax(axis=1)).mean()), 4
                    ),
                    "reinforce_tv": round(_tv_dist(rp2c, rp2s), 4),
                    "per_task": scramble_impact,
                },
                "v3_vs_v2_canonical_live": {
                    "mean_top1_agree": round(
                        float(np.mean([v["top1_agree_v3_vs_v2_canonical"] for v in v3_vs_v2_can.values()])),
                        4,
                    ),
                    "mean_tv": round(
                        float(np.mean([v["tv_v3_vs_v2_canonical"] for v in v3_vs_v2_can.values()])),
                        4,
                    ),
                    "reinforce_dist_v3": {
                        o_reinf_names[i]: round(float((rp3.argmax(axis=1) == i).mean()), 4)
                        for i in range(TOP.NUM_REINFORCE_MODES)
                    },
                    "reinforce_dist_v2_canonical": {
                        o_reinf_names[i]: round(float((rp2c.argmax(axis=1) == i).mean()), 4)
                        for i in range(TOP.NUM_REINFORCE_MODES)
                    },
                    "per_task": v3_vs_v2_can,
                },
            }

    report = {
        "elapsed_sec": round(time.monotonic() - t0, 2),
        "macro_ablation": macro_ablation,
        "ops_ablation": ops_ablation,
        "g1_live_parity": g1_live,
    }
    out_json.parent.mkdir(parents=True, exist_ok=True)
    out_json.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf-8")

    # Compact ASCII markdown summary
    mv5 = macro_ablation["overall"]["v5"]
    mv4 = macro_ablation["overall"]["v4"]
    ov3 = ops_ablation["overall_shared_ge2m"]["v3"]
    ov2c = ops_ablation["overall_shared_ge2m"]["v2_canonical"]
    ov2s = ops_ablation["overall_shared_ge2m"]["v2_rust_scrambled"]

    lines = [
        "# W16 Offline Stratified Ablation & G1 Live-Parity Audit",
        "",
        "## 1. MacroMeta v5 vs Live MacroMeta v4 (Identical val_pro)",
        "",
        "| Metric | v4 (live) | v5 (pure-pro) | Delta |",
        "| --- | ---: | ---: | ---: |",
    ]
    for label, key in (
        ("Posture OVR AUC", "posture_ovr_auc"),
        ("Posture ECE (lower better)", "posture_ece"),
        ("Cloak unseen AUROC", "cloak_unseen_auroc"),
        ("Air unseen AUROC", "air_unseen_auroc"),
        ("Intent top-1", "intent_top1"),
        ("Intent top-2", "intent_top2"),
        ("Intent OVR AUC", "intent_ovr_auc"),
        ("Research shared-7 AUROC", "research_shared7_auc"),
        ("Research full-8 AUROC", "research_full_auc"),
        ("Comp shared-17 AUROC", "comp_shared17_auc"),
        ("Comp full-25 AUROC", "comp_full_auc"),
        ("Endgame AUROC", "endgame_auc"),
        ("Intel shared-8 AUROC", "intel_shared8_auc"),
        ("Intel full-9 AUROC", "intel_full_auc"),
        ("Eco MAE (lower better)", "eco_mae"),
        ("Eco R2", "eco_r2"),
        ("Critic corr(Q, MC)", "critic_corr_q_mc"),
    ):
        a = float(mv4.get(key, 0.0))
        b = float(mv5.get(key, 0.0))
        lines.append(f"| {label} | {a:.4f} | {b:.4f} | {b - a:+.4f} |")

    lines.extend([
        "",
        "## 2. OpsPointer v3 vs Live OpsPointer v2 (Shared >= 2:00 val_pro)",
        "",
        "| Metric | v2 (Rust-scrambled!) | v2 (canonical) | v3 (canonical) | v3 - v2(can) | v3 - v2(scr) |",
        "| --- | ---: | ---: | ---: | ---: | ---: |",
        f"| Mean 8-task top-1 | {ov2s['mean_task_top1']:.4f} | {ov2c['mean_task_top1']:.4f} | {ov3['mean_task_top1']:.4f} | {ov3['mean_task_top1'] - ov2c['mean_task_top1']:+.4f} | {ov3['mean_task_top1'] - ov2s['mean_task_top1']:+.4f} |",
        f"| Mean 8-task ECE | {ov2s['mean_task_ece']:.4f} | {ov2c['mean_task_ece']:.4f} | {ov3['mean_task_ece']:.4f} | {ov3['mean_task_ece'] - ov2c['mean_task_ece']:+.4f} | {ov3['mean_task_ece'] - ov2s['mean_task_ece']:+.4f} |",
        f"| Reinforce macro F1 | {ov2s['reinforce'].get('macro_f1', 0.0):.4f} | {ov2c['reinforce'].get('macro_f1', 0.0):.4f} | {ov3['reinforce'].get('macro_f1', 0.0):.4f} | {ov3['reinforce'].get('macro_f1', 0.0) - ov2c['reinforce'].get('macro_f1', 0.0):+.4f} | {ov3['reinforce'].get('macro_f1', 0.0) - ov2s['reinforce'].get('macro_f1', 0.0):+.4f} |",
    ])
    for tname in o_task_names:
        s2 = float(ov2s["task_top1"].get(tname, 0.0))
        c2 = float(ov2c["task_top1"].get(tname, 0.0))
        c3 = float(ov3["task_top1"].get(tname, 0.0))
        lines.append(f"| task:{tname} | {s2:.4f} | {c2:.4f} | {c3:.4f} | {c3 - c2:+.4f} | {c3 - s2:+.4f} |")

    if g1_live.get("replays_parsed", 0) > 0:
        lines.extend([
            "",
            f"## 3. G1 Live-Trace Feature Parity ({g1_live['replays_parsed']} W14 replays)",
            "",
            f"- MacroMeta v5 (90d): finite={g1_live['macro_feature_parity']['all_finite']}, flagged={g1_live['macro_feature_parity']['flagged_count']}/90, max_z_shift={g1_live['macro_feature_parity']['max_z_shift']}",
            f"- OpsPointer v3 node (28d): finite={g1_live['ops_node_feature_parity']['all_finite']}, flagged={g1_live['ops_node_feature_parity']['flagged_count']}/28, max_z_shift={g1_live['ops_node_feature_parity']['max_z_shift']}",
            f"- OpsPointer v3 global (22d): finite={g1_live['ops_global_feature_parity']['all_finite']}, flagged={g1_live['ops_global_feature_parity']['flagged_count']}/22, max_z_shift={g1_live['ops_global_feature_parity']['max_z_shift']}",
            f"- OpsPointer v2 live Rust-scramble corruption: mean top-1 agreement={100.0 * g1_live['ops_live_pred_comparison']['v2_rust_scramble_corruption']['mean_top1_agree']:.1f}%, mean TV={g1_live['ops_live_pred_comparison']['v2_rust_scramble_corruption']['mean_tv']:.4f}",
        ])

    out_md.parent.mkdir(parents=True, exist_ok=True)
    out_md.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return report


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--macro-v5-npz", type=Path, required=True)
    ap.add_argument("--macro-v5-json", type=Path, required=True)
    ap.add_argument("--macro-v4-json", type=Path, required=True)
    ap.add_argument("--ops-v3-npz", type=Path, required=True)
    ap.add_argument("--ops-v3-json", type=Path, required=True)
    ap.add_argument("--ops-v2-json", type=Path, required=True)
    ap.add_argument("--live-replays-dir", type=Path, default=None)
    ap.add_argument("--out-json", type=Path, required=True)
    ap.add_argument("--out-md", type=Path, required=True)
    ap.add_argument("--device", default="auto")
    ap.add_argument("--cpu-threads", type=int, default=4)
    args = ap.parse_args()

    rep = run_audit(
        macro_v5_npz=args.macro_v5_npz,
        macro_v5_json=args.macro_v5_json,
        macro_v4_json=args.macro_v4_json,
        ops_v3_npz=args.ops_v3_npz,
        ops_v3_json=args.ops_v3_json,
        ops_v2_json=args.ops_v2_json,
        live_replays_dir=args.live_replays_dir,
        out_json=args.out_json,
        out_md=args.out_md,
        device_str=args.device,
        cpu_threads=args.cpu_threads,
    )
    print(f"W16 audit complete in {rep['elapsed_sec']}s -> {args.out_json}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
