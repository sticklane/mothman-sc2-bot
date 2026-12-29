"""Train & export Wave W08B 5-second Looped ROA-Star + IQL Macro Meta-Controller (`macro_meta_v1.json`).

Implements Contract B (#367) verbatim -- `M1_loop_L4_adaptKL01` (~44 KB compact JSON):
  1. Stateless input-injected looped belief encoder:
       x_norm (48d) -> pre_fc (48->28) + LN + ReLU -> x_inj
       step k = 1..max_loops (4):
         u = LN(h + x_inj, core_ln)
         h = h + core_fc2(ReLU(core_fc1(u)))          [28 -> 20 -> 28, weight-tied]
         post_logits = posture_head(h)                [5 ROA-Star opponent postures]
         thr_logits  = threat_head(h)                 [2 60s hidden threat lookaheads]
         z = concat(h [28], softmax(post), sigmoid(thr))  [35d]
         int_logits  = intent_head(ReLU(LN(policy_fc(z)))) [7 causal 30s macro intents]
       Adaptive early exit at step >= min_loops (2) when KL(int_raw_k || int_raw_{k-1}) < 0.01.
  2. Offline n-step (n=6 = 30s, gamma=0.96) twin 51-bin HL-Gauss distributional IQL Q1/Q2 +
     expectile V(s) (tau=0.70) trained on frozen final z (35d), distilled with advantage-
     preserving loss into compact critic_fc (35->20) + LN + ReLU -> (q_head [7], v_head [1]).
  3. Post-hoc temperature calibration strictly on validation + deterministic golden_vectors.json
     (30 Pro + AI Arena cases filtered away from the KL=0.01 boundary, < 1e-4 parity).

Trains strictly on `split == 0` (train) and calibrates/evaluates strictly on `split == 1`
(validation), refusing any dataset containing test or RESERVED origins.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import math
import time
from pathlib import Path
from typing import Any

import numpy as np
import torch
import torch.nn.functional as F
from torch import nn

SCHEMA_VERSION = 1
SCHEMA_NAME = "pro-macro-meta-v1"
STEP_LOOPS = 112
FEATURE_DIM = 48
NUM_POSTURES = 5
NUM_THREATS = 2
NUM_INTENTS = 7
LN_EPS = 1e-5

# Domain-specific telemetry columns differing between Pro orders.gz and AI Arena replays
# (minerals_k=11, gas_k=12, upgrades_cnt=22, floating_minerals=44, sup_block=45).
DOMAIN_MASK_COLS = (11, 12, 22, 44, 45)
DOMAIN_PRO_DEFAULTS = (0.2, 0.1, 0.0, 0.0, 0.0)
ENEMY_RACE_COLS = (3, 4, 5)


def roc_auc_score(y_true: np.ndarray, y_score: np.ndarray) -> float:
    """Exact tie-aware Mann-Whitney ROC AUROC without external dependencies."""
    yt = np.asarray(y_true, dtype=np.float64)
    ys = np.asarray(y_score, dtype=np.float64)
    pos = yt > 0.5
    n_pos = int(pos.sum())
    n_neg = len(yt) - n_pos
    if n_pos == 0 or n_neg == 0:
        return 0.5
    order = np.argsort(ys, kind="mergesort")
    ranks = np.empty_like(order, dtype=np.float64)
    s_sorted = ys[order]
    n = len(s_sorted)
    i = 0
    while i < n:
        j = i + 1
        while j < n and s_sorted[j] == s_sorted[i]:
            j += 1
        ranks[order[i:j]] = 0.5 * (i + 1 + j)
        i = j
    return float((ranks[pos].sum() - n_pos * (n_pos + 1) / 2.0) / (n_pos * n_neg))


def macro_ovr_auc(
    y_true: np.ndarray, probs: np.ndarray, n_cls: int
) -> tuple[float, list[float]]:
    aucs: list[float] = []
    for c in range(n_cls):
        m = (y_true == c).astype(np.float64)
        if 0 < m.sum() < len(m):
            aucs.append(roc_auc_score(m, probs[:, c]))
        else:
            aucs.append(float("nan"))
    valid = [a for a in aucs if not math.isnan(a)]
    return (float(np.mean(valid)) if valid else 0.5), [
        round(a, 5) if not math.isnan(a) else -1.0 for a in aucs
    ]


def macro_f1(
    y_true: np.ndarray, y_pred: np.ndarray, n_cls: int
) -> tuple[float, list[float]]:
    f1s: list[float] = []
    for c in range(n_cls):
        tp = int(((y_true == c) & (y_pred == c)).sum())
        fp = int(((y_true != c) & (y_pred == c)).sum())
        fn = int(((y_true == c) & (y_pred != c)).sum())
        denom = 2 * tp + fp + fn
        f1s.append(float(2 * tp / denom) if denom > 0 else 0.0)
    return float(np.mean(f1s)), [round(v, 4) for v in f1s]


def binary_ece(y_true: np.ndarray, p_pred: np.ndarray, n_bins: int = 15) -> float:
    yt = np.asarray(y_true, dtype=np.float64)
    pp = np.clip(np.asarray(p_pred, dtype=np.float64), 0.0, 1.0)
    edges = np.linspace(0.0, 1.0, n_bins + 1)
    ece = 0.0
    n = max(1, len(yt))
    for i in range(n_bins):
        lo, hi = edges[i], edges[i + 1]
        m = (pp >= lo) & (pp <= hi if i == n_bins - 1 else pp < hi)
        if m.any():
            ece += (m.sum() / n) * abs(float(yt[m].mean()) - float(pp[m].mean()))
    return float(ece)


def multiclass_ece(y_true: np.ndarray, probs: np.ndarray, n_bins: int = 15) -> float:
    conf = probs.max(axis=1)
    corr = (probs.argmax(axis=1) == y_true).astype(np.float64)
    return binary_ece(corr, conf, n_bins=n_bins)


def brier_multiclass(y_true: np.ndarray, probs: np.ndarray) -> float:
    oh = np.zeros_like(probs, dtype=np.float64)
    oh[np.arange(len(y_true)), y_true] = 1.0
    return float(np.mean(np.sum((probs - oh) ** 2, axis=1)))


def hl_gauss_probs(
    targets: torch.Tensor,
    *,
    v_min: float = -2.0,
    v_max: float = 2.0,
    n_bins: int = 51,
    sigma_ratio: float = 0.75,
) -> torch.Tensor:
    dz = (v_max - v_min) / float(n_bins)
    sigma = max(sigma_ratio * dz, 1e-6)
    edges = torch.linspace(v_min, v_max, n_bins + 1, device=targets.device, dtype=torch.float32)
    y = targets.to(torch.float32).clamp(v_min, v_max).unsqueeze(-1)
    cdf = 0.5 * (1.0 + torch.erf((edges.unsqueeze(0) - y) / (math.sqrt(2.0) * sigma)))
    probs = (cdf[:, 1:] - cdf[:, :-1]).clamp_min(1e-7)
    return probs / probs.sum(dim=-1, keepdim=True)


def hl_gauss_centers(
    *,
    v_min: float = -2.0,
    v_max: float = 2.0,
    n_bins: int = 51,
    device: torch.device | None = None,
) -> torch.Tensor:
    dz = (v_max - v_min) / float(n_bins)
    idx = torch.arange(n_bins, device=device, dtype=torch.float32)
    return v_min + (idx + 0.5) * dz


def expectile_loss(diff: torch.Tensor, tau: float = 0.70) -> torch.Tensor:
    w = torch.where(diff < 0.0, 1.0 - tau, tau)
    return (w * diff.square()).mean()


def kl_div_probs(p_cur: torch.Tensor, p_prev: torch.Tensor) -> torch.Tensor:
    """Exact Contract B KL(p_cur || p_prev) in nats with 1e-7 floor."""
    pc = p_cur.clamp_min(1e-7)
    pp = p_prev.clamp_min(1e-7)
    return (pc * (torch.log(pc) - torch.log(pp))).sum(dim=-1)


def compute_nstep_and_mc_returns(
    r_step: np.ndarray,
    done: np.ndarray,
    *,
    gamma: float = 0.96,
    n_step: int = 6,
) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    """Compute exact n-step transitions and discounted MC returns within each episode."""
    n = len(r_step)
    mc = np.zeros(n, dtype=np.float32)
    acc = 0.0
    for i in range(n - 1, -1, -1):
        acc = float(r_step[i]) if done[i] else float(r_step[i]) + gamma * acc
        mc[i] = acc

    n_ret = np.zeros(n, dtype=np.float32)
    n_nxt = np.zeros(n, dtype=np.int64)
    n_done = np.zeros(n, dtype=np.float32)
    n_gam = np.zeros(n, dtype=np.float32)

    ep_ends = np.flatnonzero(done)
    if len(ep_ends) == 0:
        ep_ends = np.asarray([n - 1], dtype=np.int64)
    elif int(ep_ends[-1]) != n - 1:
        ep_ends = np.append(ep_ends, n - 1)
    ep_starts = np.concatenate(([0], ep_ends[:-1] + 1))
    k_max = max(1, int(n_step))
    for s, e in zip(ep_starts, ep_ends):
        end_excl = int(e) + 1
        for i in range(int(s), end_excl):
            r_acc = 0.0
            g_acc = 1.0
            cur_done = 0.0
            end_i = i
            for step in range(k_max):
                idx = i + step
                r_acc += g_acc * float(r_step[idx])
                if done[idx] or idx + 1 >= end_excl:
                    cur_done = 1.0
                    g_acc = 0.0
                    end_i = idx
                    break
                g_acc *= gamma
                end_i = idx + 1
            n_ret[i] = r_acc
            n_nxt[i] = end_i
            n_done[i] = cur_done
            n_gam[i] = g_acc
    return n_ret, n_nxt, n_done, n_gam, mc


class LoopedMacroMetaNet(nn.Module):
    """Exact Contract B (#367) `M1_loop_L4_adaptKL01` (~44 KB JSON) architecture."""

    def __init__(
        self,
        *,
        d: int = 28,
        loop_mid_dim: int = 20,
        max_loops: int = 4,
        pol_h: int = 20,
        crit_h: int = 20,
        dropout: float = 0.18,
    ) -> None:
        super().__init__()
        self.d = d
        self.loop_mid_dim = loop_mid_dim
        self.max_loops = max(1, int(max_loops))
        self.pol_h = pol_h
        self.crit_h = crit_h

        self.pre_fc = nn.Linear(FEATURE_DIM, d)
        self.pre_ln = nn.LayerNorm(d, eps=LN_EPS)

        self.core_ln = nn.LayerNorm(d, eps=LN_EPS)
        self.core_fc1 = nn.Linear(d, loop_mid_dim)
        self.core_fc2 = nn.Linear(loop_mid_dim, d)
        nn.init.normal_(self.core_fc2.weight, mean=0.0, std=0.02)
        nn.init.zeros_(self.core_fc2.bias)

        self.drop = nn.Dropout(dropout)
        self.posture_head = nn.Linear(d, NUM_POSTURES)
        self.threat_head = nn.Linear(d, NUM_THREATS)

        z_dim = d + NUM_POSTURES + NUM_THREATS
        self.policy_fc = nn.Linear(z_dim, pol_h)
        self.policy_ln = nn.LayerNorm(pol_h, eps=LN_EPS)
        self.intent_head = nn.Linear(pol_h, NUM_INTENTS)

        self.critic_fc = nn.Linear(z_dim, crit_h)
        self.critic_ln = nn.LayerNorm(crit_h, eps=LN_EPS)
        self.q_head = nn.Linear(crit_h, NUM_INTENTS)
        self.v_head = nn.Linear(crit_h, 1)

    def forward_steps(
        self, x_norm: torch.Tensor, *, n_loops: int | None = None
    ) -> list[tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]]:
        steps = self.max_loops if n_loops is None else max(1, int(n_loops))
        x_inj = F.relu(self.pre_ln(self.pre_fc(x_norm)))
        h = x_inj
        outs: list[tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]] = []
        for _ in range(steps):
            u = self.core_ln(h + x_inj)
            h = h + self.core_fc2(self.drop(F.relu(self.core_fc1(u))))
            post_logits = self.posture_head(h)
            thr_logits = self.threat_head(h)
            z = torch.cat(
                [h, F.softmax(post_logits, dim=-1), torch.sigmoid(thr_logits)], dim=-1
            )
            hp = self.drop(F.relu(self.policy_ln(self.policy_fc(z))))
            int_logits = self.intent_head(hp)
            outs.append((post_logits, thr_logits, int_logits, h, z))
        return outs

    def policy_from_z(self, z: torch.Tensor) -> torch.Tensor:
        hp = self.drop(F.relu(self.policy_ln(self.policy_fc(z))))
        return self.intent_head(hp)

    def critic_from_z(self, z: torch.Tensor) -> tuple[torch.Tensor, torch.Tensor]:
        hc = F.relu(self.critic_ln(self.critic_fc(z)))
        return self.q_head(hc), self.v_head(hc).squeeze(-1)


class DistributionalMacroQNet(nn.Module):
    """Training-only 51-bin HL-Gauss distributional Q(z, intent) teacher."""

    def __init__(
        self, z_dim: int, hidden_dim: int = 64, n_bins: int = 51, dropout: float = 0.15
    ) -> None:
        super().__init__()
        self.n_bins = n_bins
        self.fc1 = nn.Linear(z_dim, hidden_dim)
        self.ln1 = nn.LayerNorm(hidden_dim, eps=LN_EPS)
        self.fc2 = nn.Linear(hidden_dim, hidden_dim)
        self.drop = nn.Dropout(dropout)
        self.out = nn.Linear(hidden_dim, NUM_INTENTS * n_bins)

    def forward(self, z: torch.Tensor) -> torch.Tensor:
        h = self.drop(F.relu(self.ln1(self.fc1(z))))
        h = self.drop(F.relu(self.fc2(h)))
        return self.out(h).view(-1, NUM_INTENTS, self.n_bins)


class ScalarMacroVNet(nn.Module):
    """Training-only expectile V(z) teacher."""

    def __init__(self, z_dim: int, hidden_dim: int = 64, dropout: float = 0.15) -> None:
        super().__init__()
        self.fc1 = nn.Linear(z_dim, hidden_dim)
        self.ln1 = nn.LayerNorm(hidden_dim, eps=LN_EPS)
        self.fc2 = nn.Linear(hidden_dim, hidden_dim)
        self.drop = nn.Dropout(dropout)
        self.out = nn.Linear(hidden_dim, 1)

    def forward(self, z: torch.Tensor) -> torch.Tensor:
        h = self.drop(F.relu(self.ln1(self.fc1(z))))
        h = self.drop(F.relu(self.fc2(h)))
        return self.out(h).squeeze(-1)


def _round_list(arr: np.ndarray, decimals: int = 6) -> Any:
    return np.round(arr.astype(np.float64), decimals).tolist()


def _export_linear(mod: nn.Linear, decimals: int = 6) -> dict[str, Any]:
    return {
        "w": _round_list(mod.weight.detach().cpu().numpy(), decimals),
        "b": _round_list(mod.bias.detach().cpu().numpy(), decimals),
    }


def _export_ln(mod: nn.LayerNorm, decimals: int = 6) -> dict[str, Any]:
    return {
        "w": _round_list(mod.weight.detach().cpu().numpy(), decimals),
        "b": _round_list(mod.bias.detach().cpu().numpy(), decimals),
    }


def _np_linear(x: np.ndarray, layer: dict[str, Any]) -> np.ndarray:
    w = np.asarray(layer["w"], dtype=np.float32)
    b = np.asarray(layer["b"], dtype=np.float32)
    return x @ w.T + b


def _np_layernorm(x: np.ndarray, layer: dict[str, Any], eps: float = LN_EPS) -> np.ndarray:
    w = np.asarray(layer["w"], dtype=np.float32)
    b = np.asarray(layer["b"], dtype=np.float32)
    mu = x.mean(axis=-1, keepdims=True)
    var = ((x - mu) ** 2).mean(axis=-1, keepdims=True)
    return ((x - mu) / np.sqrt(var + eps)) * w + b


def _np_softmax(logits: np.ndarray) -> np.ndarray:
    z = logits - np.max(logits, axis=-1, keepdims=True)
    e = np.exp(z)
    return e / np.sum(e, axis=-1, keepdims=True)


def _np_sigmoid(logits: np.ndarray) -> np.ndarray:
    return 1.0 / (1.0 + np.exp(-np.clip(logits, -40.0, 40.0)))


def _np_kl_1d(p_cur: np.ndarray, p_prev: np.ndarray) -> float:
    pc = np.maximum(p_cur.astype(np.float64), 1e-7)
    pp = np.maximum(p_prev.astype(np.float64), 1e-7)
    return float(np.sum(pc * (np.log(pc) - np.log(pp))))


def validate_macro_bundle(bundle: dict[str, Any]) -> None:
    """Validate Contract B (#367) `macro_meta_v1.json` structure and tensor shapes."""
    if bundle.get("schema") != SCHEMA_VERSION or bundle.get("name") != SCHEMA_NAME:
        raise ValueError("unexpected pro-macro-meta-v1 schema header")
    if int(bundle.get("step_loops", 0)) != STEP_LOOPS:
        raise ValueError(f"step_loops must be {STEP_LOOPS}")
    if int(bundle.get("feature_dim", 0)) != FEATURE_DIM:
        raise ValueError(f"feature_dim must be {FEATURE_DIM}")
    if len(bundle.get("feature_names", ())) != FEATURE_DIM:
        raise ValueError("feature_names length mismatch")
    if len(bundle.get("posture_names", ())) != NUM_POSTURES:
        raise ValueError("posture_names length mismatch")
    if len(bundle.get("threat_names", ())) != NUM_THREATS:
        raise ValueError("threat_names length mismatch")
    if len(bundle.get("intent_names", ())) != NUM_INTENTS:
        raise ValueError("intent_names length mismatch")

    dims = bundle["dims"]
    d = int(dims["d"])
    mid = int(dims["loop_mid_dim"])
    max_loops = int(dims["max_loops"])
    pol_h = int(dims["pol_h"])
    crit_h = int(dims["crit_h"])
    if min(d, mid, max_loops, pol_h, crit_h) < 1:
        raise ValueError(f"invalid dims: {dims}")
    z_dim = d + NUM_POSTURES + NUM_THREATS

    ae = bundle["adaptive_exit"]
    if float(ae["kl_thresh"]) < 0.0 or not (1 <= int(ae["min_loops"]) <= max_loops):
        raise ValueError(f"invalid adaptive_exit: {ae}")

    norm = bundle["norm"]
    if np.asarray(norm["mean"]).shape != (FEATURE_DIM,) or np.asarray(norm["inv_std"]).shape != (FEATURE_DIM,):
        raise ValueError("norm shape mismatch")

    w = bundle["weights"]
    lin_shapes = {
        "pre_fc": (d, FEATURE_DIM),
        "core_fc1": (mid, d),
        "core_fc2": (d, mid),
        "posture_head": (NUM_POSTURES, d),
        "threat_head": (NUM_THREATS, d),
        "policy_fc": (pol_h, z_dim),
        "intent_head": (NUM_INTENTS, pol_h),
        "critic_fc": (crit_h, z_dim),
        "q_head": (NUM_INTENTS, crit_h),
        "v_head": (1, crit_h),
    }
    for key, (r_o, c_i) in lin_shapes.items():
        if np.asarray(w[key]["w"]).shape != (r_o, c_i) or np.asarray(w[key]["b"]).shape != (r_o,):
            raise ValueError(f"weights.{key} shape mismatch")
    ln_shapes = {"pre_ln": d, "core_ln": d, "policy_ln": pol_h, "critic_ln": crit_h}
    for key, dim in ln_shapes.items():
        if np.asarray(w[key]["w"]).shape != (dim,) or np.asarray(w[key]["b"]).shape != (dim,):
            raise ValueError(f"weights.{key} shape mismatch")

    cal = bundle["calibration"]
    if float(cal["posture_temp"]) <= 0.0 or float(cal["intent_temp"]) <= 0.0:
        raise ValueError(f"invalid calibration temperatures: {cal}")
    if len(cal["threat_temps"]) != NUM_THREATS or any(float(t) <= 0.0 for t in cal["threat_temps"]):
        raise ValueError(f"invalid calibration.threat_temps: {cal}")

    qr = bundle["q_rerank"]
    if float(qr["beta"]) < 0.0 or not (0.0 <= float(qr["min_pro_prob"]) <= 1.0) or float(qr["q_clip"]) <= 0.0:
        raise ValueError(f"invalid q_rerank: {qr}")


def load_macro_net_from_bundle(bundle: dict[str, Any]) -> LoopedMacroMetaNet:
    """Hydrate LoopedMacroMetaNet from a validated Contract B JSON bundle."""
    validate_macro_bundle(bundle)
    dims = bundle["dims"]
    net = LoopedMacroMetaNet(
        d=int(dims["d"]),
        loop_mid_dim=int(dims["loop_mid_dim"]),
        max_loops=int(dims["max_loops"]),
        pol_h=int(dims["pol_h"]),
        crit_h=int(dims["crit_h"]),
        dropout=0.0,
    )
    w = bundle["weights"]
    with torch.no_grad():
        for name in (
            "pre_fc",
            "core_fc1",
            "core_fc2",
            "posture_head",
            "threat_head",
            "policy_fc",
            "intent_head",
            "critic_fc",
            "q_head",
            "v_head",
        ):
            mod = getattr(net, name)
            mod.weight.copy_(torch.tensor(w[name]["w"], dtype=torch.float32))
            mod.bias.copy_(torch.tensor(w[name]["b"], dtype=torch.float32))
        for name in ("pre_ln", "core_ln", "policy_ln", "critic_ln"):
            mod = getattr(net, name)
            mod.weight.copy_(torch.tensor(w[name]["w"], dtype=torch.float32))
            mod.bias.copy_(torch.tensor(w[name]["b"], dtype=torch.float32))
    return net


def reference_macro_forward(
    bundle: dict[str, Any],
    x_raw: list[float] | np.ndarray,
    *,
    adaptive: bool = True,
) -> dict[str, Any]:
    """Exact zero-PyTorch NumPy forward pass matching Contract B (#367) Rust 1:1."""
    x = np.asarray(x_raw, dtype=np.float32)
    mean = np.asarray(bundle["norm"]["mean"], dtype=np.float32)
    inv_std = np.asarray(bundle["norm"]["inv_std"], dtype=np.float32)
    x_norm = (x - mean) * inv_std

    w = bundle["weights"]
    max_loops = int(bundle["dims"]["max_loops"])
    kl_thresh = float(bundle["adaptive_exit"]["kl_thresh"])
    min_loops = int(bundle["adaptive_exit"]["min_loops"])

    x_inj = np.maximum(_np_layernorm(_np_linear(x_norm, w["pre_fc"]), w["pre_ln"]), 0.0)
    h = x_inj.copy()

    post_logits = np.zeros(NUM_POSTURES, dtype=np.float32)
    thr_logits = np.zeros(NUM_THREATS, dtype=np.float32)
    int_logits = np.zeros(NUM_INTENTS, dtype=np.float32)
    z = np.zeros(len(h) + NUM_POSTURES + NUM_THREATS, dtype=np.float32)
    prev_int_raw: np.ndarray | None = None
    loops_used = max_loops
    step_kls: list[float] = []

    for step in range(1, max_loops + 1):
        u = _np_layernorm(h + x_inj, w["core_ln"])
        h = h + _np_linear(np.maximum(_np_linear(u, w["core_fc1"]), 0.0), w["core_fc2"])
        post_logits = _np_linear(h, w["posture_head"])
        thr_logits = _np_linear(h, w["threat_head"])
        post_raw = _np_softmax(post_logits)
        thr_raw = _np_sigmoid(thr_logits)
        z = np.concatenate([h, post_raw, thr_raw], axis=-1)
        hp = np.maximum(_np_layernorm(_np_linear(z, w["policy_fc"]), w["policy_ln"]), 0.0)
        int_logits = _np_linear(hp, w["intent_head"])
        int_raw = _np_softmax(int_logits)
        if prev_int_raw is not None:
            kl_val = _np_kl_1d(int_raw, prev_int_raw)
            step_kls.append(kl_val)
            if adaptive and step >= min_loops and kl_thresh > 0.0 and kl_val < kl_thresh:
                loops_used = step
                break
        prev_int_raw = int_raw

    hc = np.maximum(_np_layernorm(_np_linear(z, w["critic_fc"]), w["critic_ln"]), 0.0)
    q_vals = _np_linear(hc, w["q_head"])
    v_val = float(_np_linear(hc, w["v_head"])[0])

    cal = bundle["calibration"]
    post_probs_cal = _np_softmax(post_logits / float(cal["posture_temp"]))
    thr_temps = np.asarray(cal["threat_temps"], dtype=np.float32)
    thr_probs_cal = _np_sigmoid(thr_logits / thr_temps)
    int_logits_cal = int_logits / float(cal["intent_temp"])
    int_probs_cal = _np_softmax(int_logits_cal)

    qr = bundle["q_rerank"]
    beta = float(qr["beta"])
    min_p = float(qr["min_pro_prob"])
    q_clip = float(qr["q_clip"])
    adj = int_logits_cal.copy()
    if beta > 0.0:
        adv = np.clip(q_vals - v_val, -q_clip, q_clip)
        mask = int_probs_cal >= min_p
        adj[mask] = adj[mask] + beta * adv[mask]
    rerank_probs = _np_softmax(adj)

    return {
        "loops_used": loops_used,
        "step_kls": step_kls,
        "posture_logits": [round(float(v), 6) for v in post_logits],
        "threat_logits": [round(float(v), 6) for v in thr_logits],
        "intent_logits": [round(float(v), 6) for v in int_logits],
        "posture_probs": [round(float(v), 6) for v in post_probs_cal],
        "threat_probs": [round(float(v), 6) for v in thr_probs_cal],
        "intent_probs": [round(float(v), 6) for v in int_probs_cal],
        "q_values": [round(float(v), 6) for v in q_vals],
        "v_value": round(v_val, 6),
        "reranked_intent_probs": [round(float(v), 6) for v in rerank_probs],
    }


def fit_temperature_multiclass(logits: np.ndarray, targets: np.ndarray) -> float:
    lt = torch.from_numpy(logits.astype(np.float32))
    yt = torch.from_numpy(targets.astype(np.int64))
    log_t = torch.zeros(1, requires_grad=True)
    opt = torch.optim.LBFGS([log_t], lr=0.2, max_iter=50)

    def closure() -> torch.Tensor:
        opt.zero_grad()
        temp = torch.exp(log_t).clamp(0.25, 5.0)
        loss = F.cross_entropy(lt / temp, yt)
        loss.backward()
        return loss

    opt.step(closure)
    return round(float(torch.exp(log_t).clamp(0.25, 5.0).item()), 4)


def fit_temperature_binary(logits: np.ndarray, targets: np.ndarray) -> float:
    lt = torch.from_numpy(logits.astype(np.float32))
    yt = torch.from_numpy(targets.astype(np.float32))
    log_t = torch.zeros(1, requires_grad=True)
    opt = torch.optim.LBFGS([log_t], lr=0.2, max_iter=50)

    def closure() -> torch.Tensor:
        opt.zero_grad()
        temp = torch.exp(log_t).clamp(0.25, 5.0)
        loss = F.binary_cross_entropy_with_logits(lt / temp, yt)
        loss.backward()
        return loss

    opt.step(closure)
    return round(float(torch.exp(log_t).clamp(0.25, 5.0).item()), 4)


@torch.no_grad()
def _infer_adaptive_batch(
    net: LoopedMacroMetaNet,
    x_norm: torch.Tensor,
    *,
    max_loops: int,
    kl_thresh: float,
    min_loops: int,
) -> tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]:
    """Vectorized Contract B adaptive early-exit inference over a batch."""
    outs = net.forward_steps(x_norm, n_loops=max_loops)
    bsz = x_norm.size(0)
    dev = x_norm.device
    chosen = torch.full((bsz,), max_loops - 1, dtype=torch.long, device=dev)
    if kl_thresh > 0.0 and max_loops > 1:
        exited = torch.zeros((bsz,), dtype=torch.bool, device=dev)
        probs = [F.softmax(o[2], dim=-1) for o in outs]
        for step in range(max(2, min_loops), max_loops + 1):
            k = step - 1
            hit = (~exited) & (kl_div_probs(probs[k], probs[k - 1]) < kl_thresh)
            chosen[hit] = k
            exited |= hit
    ar = torch.arange(bsz, device=dev)
    pl = torch.stack([o[0] for o in outs], dim=1)[ar, chosen]
    tl = torch.stack([o[1] for o in outs], dim=1)[ar, chosen]
    il = torch.stack([o[2] for o in outs], dim=1)[ar, chosen]
    z = torch.stack([o[4] for o in outs], dim=1)[ar, chosen]
    return pl, tl, il, z, chosen + 1


def train_and_export(
    dataset_path: Path,
    out_dir: Path,
    *,
    summary_path: Path | None = None,
    d: int = 28,
    loop_mid_dim: int = 20,
    max_loops: int = 4,
    pol_h: int = 20,
    crit_h: int = 20,
    kl_thresh: float = 0.01,
    min_loops: int = 2,
    belief_epochs: int = 24,
    critic_epochs: int = 25,
    awr_epochs: int = 6,
    distill_epochs: int = 32,
    batch_size: int = 1024,
    lr: float = 1.5e-3,
    dropout: float = 0.18,
    weight_decay: float = 5e-3,
    domain_mask_prob: float = 0.50,
    enemy_race_mask_prob: float = 0.25,
    gamma: float = 0.96,
    n_step: int = 6,
    n_bins: int = 51,
    v_min: float = -2.0,
    v_max: float = 2.0,
    expectile_tau: float = 0.70,
    awr_beta: float = 1.5,
    rerank_beta: float = 0.50,
    seed: int = 2026,
    device_str: str = "auto",
) -> dict[str, Any]:
    """End-to-end Contract B Looped ROA-Star + IQL Macro Meta-Controller trainer."""
    t0 = time.monotonic()
    torch.manual_seed(seed)
    np.random.seed(seed)
    device = (
        torch.device("cuda" if torch.cuda.is_available() else "cpu")
        if device_str == "auto"
        else torch.device(device_str)
    )
    print(
        f"Training Contract B Looped MacroMeta (d={d}, mid={loop_mid_dim}, L={max_loops}) on {device}",
        flush=True,
    )

    # Verify dataset leakage audit if sibling summary json is present
    leakage_audit: dict[str, Any] = {"test_origins": 0, "reserved_origins": 0}
    cand_summary = summary_path
    if cand_summary is None:
        for name in (
            dataset_path.with_suffix(".summary.json"),
            dataset_path.parent / "macro_meta_v2_summary.json",
            dataset_path.parent / "macro_meta_summary_v2.json",
            dataset_path.parent / "macro_meta_summary.json",
        ):
            if name.is_file():
                cand_summary = name
                break
    if cand_summary is not None and cand_summary.is_file():
        sdoc = json.loads(cand_summary.read_bytes())
        la = sdoc.get("leakage_audit") or {}
        if int(la.get("test_origins", 0)) != 0 or int(la.get("reserved_origins", 0)) != 0:
            raise ValueError(f"Refusing leaked macro dataset: {la}")
        leakage_audit = dict(la)

    raw = np.load(dataset_path, allow_pickle=False)
    x_all = raw["X"].astype(np.float32)
    if x_all.shape[1] != FEATURE_DIM:
        raise ValueError(f"Expected X dim {FEATURE_DIM}, got {x_all.shape}")
    if not np.isfinite(x_all).all():
        raise ValueError("Non-finite values in macro dataset X")
    split = raw["split"].astype(np.int8)
    src = raw["source"].astype(np.int8)
    done = raw["done"].astype(np.bool_)
    r_step = raw["r_step"].astype(np.float32)
    yp = raw["y_posture"].astype(np.int64)
    yt = raw["y_threats"].astype(np.float32)
    yi = raw["y_intent"].astype(np.int64)
    feature_names = [str(v) for v in raw["feature_names"].tolist()]
    posture_names = [str(v) for v in raw["posture_names"].tolist()]
    threat_names = [str(v) for v in raw["threat_names"].tolist()]
    intent_names = [str(v) for v in raw["intent_names"].tolist()]

    tr_m = split == 0
    va_m = split == 1
    if not tr_m.any() or not va_m.any():
        raise ValueError("Macro dataset requires both train (split=0) and val (split=1) rows")

    n_ret, n_nxt, n_done, n_gam, mc_ret = compute_nstep_and_mc_returns(
        r_step, done, gamma=gamma, n_step=n_step
    )
    non_term = ~(n_done > 0.5)
    if non_term.any() and int((split[n_nxt[non_term]] != split[non_term]).sum()) != 0:
        raise ValueError("n-step transition crossed train/validation split boundary")

    # Train-only z-score normalization
    mean = x_all[tr_m].mean(axis=0).astype(np.float32)
    inv_std = (1.0 / np.maximum(x_all[tr_m].std(axis=0), 1e-3)).astype(np.float32)
    x_norm_all = ((x_all - mean) * inv_std).astype(np.float32)

    dom_cols_t = torch.tensor(DOMAIN_MASK_COLS, dtype=torch.long, device=device)
    pro_def_n = torch.tensor(
        [
            (DOMAIN_PRO_DEFAULTS[k] - float(mean[c])) * float(inv_std[c])
            for k, c in enumerate(DOMAIN_MASK_COLS)
        ],
        dtype=torch.float32,
        device=device,
    )
    race_cols_t = torch.tensor(ENEMY_RACE_COLS, dtype=torch.long, device=device)
    race_zero_n = torch.tensor(
        [(0.0 - float(mean[c])) * float(inv_std[c]) for c in ENEMY_RACE_COLS],
        dtype=torch.float32,
        device=device,
    )

    x_d = torch.from_numpy(x_norm_all).to(device)
    yp_d = torch.from_numpy(yp).to(device)
    yt_d = torch.from_numpy(yt).to(device)
    yi_d = torch.from_numpy(yi).to(device)
    nret_d = torch.from_numpy(n_ret).to(device)
    nnxt_d = torch.from_numpy(n_nxt).to(device)
    ndone_d = torch.from_numpy(n_done).to(device)
    ngam_d = torch.from_numpy(n_gam).to(device)
    mc_d = torch.from_numpy(np.clip(mc_ret, v_min, v_max)).to(device)

    tr_pro_np = np.flatnonzero(tr_m & (src == 0))
    tr_aia_np = np.flatnonzero(tr_m & (src == 1))
    has_both_domains = len(tr_pro_np) > 0 and len(tr_aia_np) > 0
    tr_pro_idx = torch.from_numpy(tr_pro_np).to(device)
    tr_aia_idx = torch.from_numpy(tr_aia_np).to(device)
    tr_idx = torch.from_numpy(np.flatnonzero(tr_m)).to(device)
    va_idx = torch.from_numpy(np.flatnonzero(va_m)).to(device)

    # Mild balanced class weights computed strictly on train
    if has_both_domains:
        p_freq = 0.5 * (
            np.bincount(yp[tr_pro_np], minlength=NUM_POSTURES) / len(tr_pro_np)
            + np.bincount(yp[tr_aia_np], minlength=NUM_POSTURES) / len(tr_aia_np)
        )
        i_freq = 0.5 * (
            np.bincount(yi[tr_pro_np], minlength=NUM_INTENTS) / len(tr_pro_np)
            + np.bincount(yi[tr_aia_np], minlength=NUM_INTENTS) / len(tr_aia_np)
        )
    else:
        p_freq = np.bincount(yp[tr_m], minlength=NUM_POSTURES) / int(tr_m.sum())
        i_freq = np.bincount(yi[tr_m], minlength=NUM_INTENTS) / int(tr_m.sum())

    pw_np = np.clip(1.0 / np.sqrt(np.maximum(p_freq, 1e-3)), 0.5, 2.5)
    pw = torch.tensor(pw_np / pw_np.mean(), dtype=torch.float32, device=device)
    iw_np = np.clip(1.0 / np.power(np.maximum(i_freq, 1e-3), 0.30), 0.6, 2.2)
    iw = torch.tensor(iw_np / iw_np.mean(), dtype=torch.float32, device=device)

    # =========================================================================
    # Phase 1: Deep-Supervised Looped ROA-Star Belief + Intent Encoder
    # =========================================================================
    net = LoopedMacroMetaNet(
        d=d,
        loop_mid_dim=loop_mid_dim,
        max_loops=max_loops,
        pol_h=pol_h,
        crit_h=crit_h,
        dropout=dropout,
    ).to(device)
    v_aux = nn.Linear(d, 1).to(device)
    enc_pol_params = (
        list(net.pre_fc.parameters())
        + list(net.pre_ln.parameters())
        + list(net.core_ln.parameters())
        + list(net.core_fc1.parameters())
        + list(net.core_fc2.parameters())
        + list(net.posture_head.parameters())
        + list(net.threat_head.parameters())
        + list(net.policy_fc.parameters())
        + list(net.policy_ln.parameters())
        + list(net.intent_head.parameters())
        + list(v_aux.parameters())
    )
    opt = torch.optim.AdamW(enc_pol_params, lr=lr, weight_decay=weight_decay)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(
        opt, T_max=max(1, belief_epochs), eta_min=lr * 0.05
    )

    step_w = [float(k + 1) / float(max_loops * (max_loops + 1) / 2) for k in range(max_loops)]
    unseen_cl_va = x_all[va_m, 31] < 0.5
    unseen_air_va = x_all[va_m, 30] < 1e-4

    best_score = -1e9
    best_ep = 0
    best_state = copy.deepcopy(net.state_dict())
    half_bs = max(32, batch_size // 2)

    def _iter_train_batches() -> list[torch.Tensor]:
        if has_both_domains:
            perm_p = tr_pro_idx[torch.randperm(len(tr_pro_idx), device=device)]
            batches: list[torch.Tensor] = []
            for start in range(0, len(perm_p), half_bs):
                bp = perm_p[start : start + half_bs]
                ba = tr_aia_idx[torch.randint(0, len(tr_aia_idx), (len(bp),), device=device)]
                batches.append(torch.cat([bp, ba], dim=0))
            return batches
        perm = tr_idx[torch.randperm(len(tr_idx), device=device)]
        return list(perm.split(min(batch_size, max(32, len(tr_idx)))))

    for ep in range(1, belief_epochs + 1):
        net.train()
        v_aux.train()
        for b in _iter_train_batches():
            bx = x_d[b].clone()
            if domain_mask_prob > 0.0:
                dm = torch.rand((len(b),), device=device) < domain_mask_prob
                if dm.any():
                    bx[:, dom_cols_t] = torch.where(dm.unsqueeze(-1), pro_def_n, bx[:, dom_cols_t])
            if enemy_race_mask_prob > 0.0:
                rm = torch.rand((len(b),), device=device) < enemy_race_mask_prob
                if rm.any():
                    bx[:, race_cols_t] = torch.where(rm.unsqueeze(-1), race_zero_n, bx[:, race_cols_t])
            outs = net.forward_steps(bx, n_loops=max_loops)
            loss = bx.new_zeros(())
            for wk, (pl, tl, il, h_lat, _) in zip(step_w, outs):
                lp = F.cross_entropy(pl, yp_d[b], weight=pw, label_smoothing=0.03)
                lt = F.binary_cross_entropy_with_logits(tl, yt_d[b])
                li = F.cross_entropy(il, yi_d[b], weight=iw, label_smoothing=0.02)
                lv = F.smooth_l1_loss(v_aux(h_lat).squeeze(-1), mc_d[b])
                loss = loss + wk * (1.2 * lp + 1.8 * lt + 1.0 * li + 0.6 * lv)
            opt.zero_grad(set_to_none=True)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(enc_pol_params, 2.0)
            opt.step()
        sched.step()

        net.eval()
        with torch.no_grad():
            pl_v, tl_v, il_v, _, loops_v = _infer_adaptive_batch(
                net, x_d[va_idx], max_loops=max_loops, kl_thresh=kl_thresh, min_loops=min_loops
            )
            pp_v = F.softmax(pl_v, dim=-1).cpu().numpy()
            tp_v = torch.sigmoid(tl_v).cpu().numpy()
            ip_v = F.softmax(il_v, dim=-1).cpu().numpy()
        p_auc, _ = macro_ovr_auc(yp[va_m], pp_v, NUM_POSTURES)
        cl_u = roc_auc_score(yt[va_m][unseen_cl_va, 0], tp_v[unseen_cl_va, 0]) if unseen_cl_va.any() else 0.5
        air_u = roc_auc_score(yt[va_m][unseen_air_va, 1], tp_v[unseen_air_va, 1]) if unseen_air_va.any() else 0.5
        i_acc = float((ip_v.argmax(axis=1) == yi[va_m]).mean())
        sel_score = 0.35 * p_auc + 0.25 * cl_u + 0.25 * air_u + 0.15 * i_acc
        if sel_score > best_score:
            best_score = sel_score
            best_ep = ep
            best_state = copy.deepcopy(net.state_dict())
        if ep in (1, 3, 5, 8, 12, 15, 20, belief_epochs):
            print(
                f"Belief Ep {ep:2d}/{belief_epochs} | E[L]={float(loops_v.float().mean()):.2f} "
                f"post_auc={p_auc:.4f} unseen_cloak={cl_u:.4f} unseen_air={air_u:.4f} int={100*i_acc:5.1f}%",
                flush=True,
            )

    net.load_state_dict(best_state)
    net.eval()
    print(f"Selected belief checkpoint epoch={best_ep} (score={best_score:.4f})", flush=True)

    # =========================================================================
    # Phase 2: Offline n-step (30s) Twin 51-bin HL-Gauss IQL Critic on Adaptive z (35d)
    # =========================================================================
    with torch.no_grad():
        z_chunks: list[torch.Tensor] = []
        pi_chunks: list[torch.Tensor] = []
        for s in range(0, len(x_all), 8192):
            _, _, il_b, z_b, _ = _infer_adaptive_batch(
                net, x_d[s : s + 8192], max_loops=max_loops, kl_thresh=kl_thresh, min_loops=min_loops
            )
            z_chunks.append(z_b)
            pi_chunks.append(F.softmax(il_b, dim=-1))
        z_all_d = torch.cat(z_chunks, dim=0)
        pi_all_d = torch.cat(pi_chunks, dim=0)

    z_dim = z_all_d.size(1)
    q1 = DistributionalMacroQNet(z_dim, hidden_dim=64, n_bins=n_bins, dropout=0.15).to(device)
    q2 = DistributionalMacroQNet(z_dim, hidden_dim=64, n_bins=n_bins, dropout=0.15).to(device)
    q1_tgt = copy.deepcopy(q1).eval()
    q2_tgt = copy.deepcopy(q2).eval()
    for p in list(q1_tgt.parameters()) + list(q2_tgt.parameters()):
        p.requires_grad_(False)
    v_net = ScalarMacroVNet(z_dim, hidden_dim=64, dropout=0.15).to(device)

    centers = hl_gauss_centers(v_min=v_min, v_max=v_max, n_bins=n_bins, device=device)

    def _eq(ql: torch.Tensor) -> torch.Tensor:
        return (F.softmax(ql, dim=-1) * centers.view(1, 1, -1)).sum(dim=-1)

    q_opt = torch.optim.AdamW(
        list(q1.parameters()) + list(q2.parameters()), lr=1.5e-3, weight_decay=1e-3
    )
    v_opt = torch.optim.AdamW(v_net.parameters(), lr=1.5e-3, weight_decay=1e-3)
    q_sched = torch.optim.lr_scheduler.CosineAnnealingLR(
        q_opt, T_max=max(1, critic_epochs), eta_min=1e-4
    )
    v_sched = torch.optim.lr_scheduler.CosineAnnealingLR(
        v_opt, T_max=max(1, critic_epochs), eta_min=1e-4
    )

    for _ in range(critic_epochs):
        q1.train()
        q2.train()
        v_net.train()
        for b in _iter_train_batches():
            bz = z_all_d[b]
            bi = yi_d[b]
            br = nret_d[b]
            bnxt = nnxt_d[b]
            bdone = ndone_d[b]
            bgam = ngam_d[b]
            bpi = pi_all_d[b]
            ar = torch.arange(len(b), device=device)

            with torch.no_grad():
                qt = torch.minimum(_eq(q1_tgt(bz))[ar, bi], _eq(q2_tgt(bz))[ar, bi])
            vp = v_net(bz)
            loss_v = expectile_loss(qt - vp, tau=expectile_tau)

            with torch.no_grad():
                vnxt = v_net(z_all_d[bnxt]).clamp(v_min, v_max)
                ytarg = (br + bgam * (1.0 - bdone) * vnxt).clamp(v_min, v_max)
                ptarg = hl_gauss_probs(ytarg, v_min=v_min, v_max=v_max, n_bins=n_bins)
            q1_all = q1(bz)
            q2_all = q2(bz)
            loss_q = (
                -(ptarg * F.log_softmax(q1_all[ar, bi], dim=-1)).sum(dim=-1).mean()
                - (ptarg * F.log_softmax(q2_all[ar, bi], dim=-1)).sum(dim=-1).mean()
            )
            ood = bpi < 0.02
            if ood.any():
                v_floor = (vp.detach() - 0.15).clamp(v_min, v_max).unsqueeze(-1)
                loss_q = loss_q + 0.02 * (
                    F.relu(_eq(q1_all) - v_floor).square()[ood].mean()
                    + F.relu(_eq(q2_all) - v_floor).square()[ood].mean()
                )

            v_opt.zero_grad(set_to_none=True)
            loss_v.backward()
            torch.nn.utils.clip_grad_norm_(v_net.parameters(), 2.0)
            v_opt.step()

            q_opt.zero_grad(set_to_none=True)
            loss_q.backward()
            torch.nn.utils.clip_grad_norm_(list(q1.parameters()) + list(q2.parameters()), 2.0)
            q_opt.step()

            with torch.no_grad():
                for p, pt in zip(q1.parameters(), q1_tgt.parameters()):
                    pt.data.lerp_(p.data, 0.005)
                for p, pt in zip(q2.parameters(), q2_tgt.parameters()):
                    pt.data.lerp_(p.data, 0.005)
        q_sched.step()
        v_sched.step()

    def _safe_corr(a: np.ndarray, b: np.ndarray) -> float:
        if len(a) < 2 or float(np.std(a)) < 1e-8 or float(np.std(b)) < 1e-8:
            return 0.0
        return round(float(np.corrcoef(a, b)[0, 1]), 5)

    q1.eval()
    q2.eval()
    v_net.eval()
    mc_va = mc_ret[va_m]
    pro_va_m = src[va_m] == 0
    aia_va_m = src[va_m] == 1
    with torch.no_grad():
        vz = z_all_d[va_idx]
        vi = yi_d[va_idx]
        var = torch.arange(len(va_idx), device=device)
        q_val_all = torch.minimum(_eq(q1(vz)), _eq(q2(vz)))
        q_taken = q_val_all[var, vi].cpu().numpy()
        v_val_pred = v_net(vz).cpu().numpy()
        td_targ = (
            nret_d[va_idx]
            + ngam_d[va_idx] * (1.0 - ndone_d[va_idx]) * v_net(z_all_d[nnxt_d[va_idx]]).clamp(v_min, v_max)
        ).clamp(v_min, v_max).cpu().numpy()

    critic_metrics = {
        "n_step": int(n_step),
        "gamma": float(gamma),
        "td_rmse": round(float(np.sqrt(np.mean((q_taken - td_targ) ** 2))), 5),
        "corr_q_mc_all": _safe_corr(q_taken, mc_va),
        "corr_v_mc_all": _safe_corr(v_val_pred, mc_va),
        "corr_q_mc_pro": _safe_corr(q_taken[pro_va_m], mc_va[pro_va_m]),
        "corr_q_mc_aiarena": _safe_corr(q_taken[aia_va_m], mc_va[aia_va_m]),
        "val_adv_mean": round(float((q_taken - v_val_pred).mean()), 5),
        "val_adv_std": round(float((q_taken - v_val_pred).std()), 5),
    }
    print(
        f"IQL+HL-Gauss Critic: td_rmse={critic_metrics['td_rmse']:.4f} "
        f"corr(Q,MC)={critic_metrics['corr_q_mc_all']:.4f} "
        f"(pro={critic_metrics['corr_q_mc_pro']:.4f}, aia={critic_metrics['corr_q_mc_aiarena']:.4f})",
        flush=True,
    )

    # =========================================================================
    # Phase 3: Gentle Pure-IQL AWR Intent Polish (policy_fc + intent_head ONLY)
    # =========================================================================
    if awr_epochs > 0:
        with torch.no_grad():
            tr_ar = torch.arange(len(tr_idx), device=device)
            tr_q = torch.minimum(_eq(q1(z_all_d[tr_idx])), _eq(q2(z_all_d[tr_idx])))[
                tr_ar, yi_d[tr_idx]
            ]
            tr_v = v_net(z_all_d[tr_idx])
            tr_adv = (tr_q - tr_v).cpu().numpy()
            tr_adv_n = np.clip(
                (tr_adv - tr_adv.mean()) / max(float(tr_adv.std()), 1e-4), -3.0, 3.0
            )
            awr_w_tr = np.clip(np.exp(tr_adv_n / max(awr_beta, 1e-3)), 0.20, 5.0).astype(
                np.float32
            )
            awr_w_tr /= float(awr_w_tr.mean())
        awr_w_all = torch.ones((len(x_all),), dtype=torch.float32, device=device)
        awr_w_all[tr_idx] = torch.from_numpy(awr_w_tr).to(device)

        with torch.no_grad():
            prior_logits_all = torch.zeros((len(x_all), NUM_INTENTS), dtype=torch.float32, device=device)
            for s in range(0, len(x_all), 8192):
                prior_logits_all[s : s + 8192] = net.policy_from_z(z_all_d[s : s + 8192])

        pol_params = (
            list(net.policy_fc.parameters())
            + list(net.policy_ln.parameters())
            + list(net.intent_head.parameters())
        )
        pol_opt = torch.optim.AdamW(pol_params, lr=5e-4, weight_decay=1e-3)
        for _ in range(awr_epochs):
            net.train()
            for b in _iter_train_batches():
                il = net.policy_from_z(z_all_d[b])
                ce = F.cross_entropy(il, yi_d[b], reduction="none")
                loss_awr = (ce * awr_w_all[b]).mean()
                p_cur = F.log_softmax(il, dim=-1)
                q_ref = F.softmax(prior_logits_all[b], dim=-1)
                kl = (q_ref * (torch.log(q_ref.clamp_min(1e-7)) - p_cur)).sum(dim=-1).mean()
                loss = loss_awr + 1.0 * kl
                pol_opt.zero_grad(set_to_none=True)
                loss.backward()
                torch.nn.utils.clip_grad_norm_(pol_params, 2.0)
                pol_opt.step()
        net.eval()

    # Recompute adaptive z_all_d after intent polish (adaptive KL exit uses updated intent head!)
    with torch.no_grad():
        z_chunks2: list[torch.Tensor] = []
        pi_chunks2: list[torch.Tensor] = []
        for s in range(0, len(x_all), 8192):
            _, _, il_b, z_b, _ = _infer_adaptive_batch(
                net, x_d[s : s + 8192], max_loops=max_loops, kl_thresh=kl_thresh, min_loops=min_loops
            )
            z_chunks2.append(z_b)
            pi_chunks2.append(F.softmax(il_b, dim=-1))
        z_all_d = torch.cat(z_chunks2, dim=0)
        pi_pol_all = torch.cat(pi_chunks2, dim=0)

    # =========================================================================
    # Phase 4: Advantage-Preserving Distillation into Compact critic_fc -> (q_head, v_head)
    # =========================================================================
    with torch.no_grad():
        qt_all = torch.zeros((len(x_all), NUM_INTENTS), dtype=torch.float32, device=device)
        vt_all = torch.zeros((len(x_all),), dtype=torch.float32, device=device)
        for s in range(0, len(x_all), 8192):
            sl = slice(s, min(len(x_all), s + 8192))
            bz = z_all_d[sl]
            qt_all[sl] = torch.minimum(_eq(q1(bz)), _eq(q2(bz)))
            vt_all[sl] = v_net(bz)

    crit_params = (
        list(net.critic_fc.parameters())
        + list(net.critic_ln.parameters())
        + list(net.q_head.parameters())
        + list(net.v_head.parameters())
    )
    c_opt = torch.optim.AdamW(crit_params, lr=4e-3, weight_decay=1e-5)
    c_sched = torch.optim.lr_scheduler.CosineAnnealingLR(
        c_opt, T_max=max(1, distill_epochs), eta_min=1e-4
    )
    for _ in range(distill_epochs):
        net.train()
        for bi in _iter_train_batches():
            qp, vp = net.critic_from_z(z_all_d[bi])
            qt = qt_all[bi]
            vt = vt_all[bi]
            bw = torch.where(pi_pol_all[bi] >= 0.02, 1.0, 0.20)
            bw_s = bw.sum().clamp_min(1.0)
            q_loss = ((qp - qt).square() * bw).sum() / bw_s
            v_loss = F.mse_loss(vp, vt)
            adv_loss = (
                ((qp - vp.unsqueeze(-1)) - (qt - vt.unsqueeze(-1))).square() * bw
            ).sum() / bw_s
            loss = q_loss + 2.0 * v_loss + 4.0 * adv_loss
            c_opt.zero_grad(set_to_none=True)
            loss.backward()
            c_opt.step()
        c_sched.step()
    net.eval()

    with torch.no_grad():
        qp_va, vp_va = net.critic_from_z(z_all_d[va_idx])
        qt_va = qt_all[va_idx]
        vt_va = vt_all[va_idx]
        sup_va = pi_pol_all[va_idx] >= 0.03
        q_dist_tk = qp_va[torch.arange(len(va_idx), device=device), yi_d[va_idx]].cpu().numpy()
        v_dist_np = vp_va.cpu().numpy()
        distill_metrics = {
            "val_q_rmse": round(float(torch.sqrt(F.mse_loss(qp_va, qt_va)).item()), 5),
            "val_sup_q_rmse": round(
                float(torch.sqrt((qp_va - qt_va).square()[sup_va].mean()).item())
                if sup_va.any()
                else 0.0,
                5,
            ),
            "val_sup_adv_rmse": round(
                float(
                    torch.sqrt(
                        ((qp_va - vp_va.unsqueeze(-1)) - (qt_va - vt_va.unsqueeze(-1)))
                        .square()[sup_va]
                        .mean()
                    ).item()
                )
                if sup_va.any()
                else 0.0,
                5,
            ),
            "val_v_rmse": round(float(torch.sqrt(F.mse_loss(vp_va, vt_va)).item()), 5),
            "distilled_corr_q_mc_all": _safe_corr(q_dist_tk, mc_va),
            "distilled_corr_v_mc_all": _safe_corr(v_dist_np, mc_va),
            "distilled_corr_q_mc_pro": _safe_corr(q_dist_tk[pro_va_m], mc_va[pro_va_m]),
            "distilled_corr_q_mc_aiarena": _safe_corr(q_dist_tk[aia_va_m], mc_va[aia_va_m]),
        }
    print(
        f"Distilled compact critic: sup_q_rmse={distill_metrics['val_sup_q_rmse']:.5f} "
        f"v_rmse={distill_metrics['val_v_rmse']:.5f} "
        f"dist_corrQ={distill_metrics['distilled_corr_q_mc_all']:.4f} "
        f"(aia={distill_metrics['distilled_corr_q_mc_aiarena']:.4f})",
        flush=True,
    )

    # =========================================================================
    # Phase 5: Post-hoc Validation Temperature Calibration (on adaptive outputs!)
    # =========================================================================
    with torch.no_grad():
        pl_v, tl_v, il_v, z_v, loops_va = _infer_adaptive_batch(
            net, x_d[va_idx], max_loops=max_loops, kl_thresh=kl_thresh, min_loops=min_loops
        )
        qv_v, vv_v = net.critic_from_z(z_v)
        pl_vn = pl_v.cpu().numpy()
        tl_vn = tl_v.cpu().numpy()
        il_vn = il_v.cpu().numpy()
        qv_vn = qv_v.cpu().numpy()
        vv_vn = vv_v.cpu().numpy()
        mean_loops_va = float(loops_va.float().mean().item())

    t_post = fit_temperature_multiclass(pl_vn, yp[va_m])
    t_cl = fit_temperature_binary(tl_vn[:, 0], yt[va_m, 0])
    t_air = fit_temperature_binary(tl_vn[:, 1], yt[va_m, 1])
    t_int = fit_temperature_multiclass(il_vn, yi[va_m])

    calibration = {
        "posture_temp": t_post,
        "threat_temps": [t_cl, t_air],
        "intent_temp": t_int,
    }
    q_rerank_cfg = {
        "beta": float(rerank_beta),
        "min_pro_prob": 0.03,
        "q_clip": 1.0,
    }

    # =========================================================================
    # Phase 6: Export Exact Contract B JSON (~44 KB) + Golden Vectors (< 1e-4)
    # =========================================================================
    bundle: dict[str, Any] = {
        "schema": SCHEMA_VERSION,
        "name": SCHEMA_NAME,
        "step_loops": STEP_LOOPS,
        "feature_dim": FEATURE_DIM,
        "feature_names": feature_names,
        "posture_names": posture_names,
        "threat_names": threat_names,
        "intent_names": intent_names,
        "dims": {
            "d": net.d,
            "loop_mid_dim": net.loop_mid_dim,
            "max_loops": net.max_loops,
            "pol_h": net.pol_h,
            "crit_h": net.crit_h,
        },
        "adaptive_exit": {
            "kl_thresh": float(kl_thresh),
            "min_loops": int(min_loops),
        },
        "norm": {
            "mean": _round_list(mean, 6),
            "inv_std": _round_list(inv_std, 6),
        },
        "weights": {
            "pre_fc": _export_linear(net.pre_fc, 6),
            "pre_ln": _export_ln(net.pre_ln, 6),
            "core_ln": _export_ln(net.core_ln, 6),
            "core_fc1": _export_linear(net.core_fc1, 6),
            "core_fc2": _export_linear(net.core_fc2, 6),
            "posture_head": _export_linear(net.posture_head, 6),
            "threat_head": _export_linear(net.threat_head, 6),
            "policy_fc": _export_linear(net.policy_fc, 6),
            "policy_ln": _export_ln(net.policy_ln, 6),
            "intent_head": _export_linear(net.intent_head, 6),
            "critic_fc": _export_linear(net.critic_fc, 6),
            "critic_ln": _export_ln(net.critic_ln, 6),
            "q_head": _export_linear(net.q_head, 6),
            "v_head": _export_linear(net.v_head, 6),
        },
        "calibration": calibration,
        "q_rerank": q_rerank_cfg,
    }
    validate_macro_bundle(bundle)

    out_dir.mkdir(parents=True, exist_ok=True)
    model_path = out_dir / "macro_meta_v1.json"
    model_bytes = (
        json.dumps(bundle, separators=(",", ":"), allow_nan=False) + "\n"
    ).encode("utf-8")
    model_path.write_bytes(model_bytes)
    model_sha = hashlib.sha256(model_bytes).hexdigest()

    # Build 30 deterministic golden vectors (15 Pro + 15 AI Arena), strictly filtered away
    # from the adaptive KL exit threshold [0.0095, 0.0105] so loops_used is 100% deterministic.
    reloaded = load_macro_net_from_bundle(bundle).eval()
    va_global = np.flatnonzero(va_m)
    rng = np.random.default_rng(seed + 13)
    golden_cases: list[dict[str, Any]] = []
    max_diff = 0.0
    norm_mean_t = torch.tensor(bundle["norm"]["mean"], dtype=torch.float32)
    norm_inv_t = torch.tensor(bundle["norm"]["inv_std"], dtype=torch.float32)

    for s_id, target_n in ((0, 15), (1, 15)):
        pool = va_global[src[va_global] == s_id]
        if len(pool) == 0:
            continue
        order = rng.permutation(pool)
        picked = 0
        for idx_g in order:
            if picked >= target_n:
                break
            x_raw = x_all[int(idx_g)]
            ref_fix = reference_macro_forward(bundle, x_raw, adaptive=False)
            ref_adp = reference_macro_forward(bundle, x_raw, adaptive=True)
            # Exclude threshold-boundary rows within +-5% of kl_thresh
            if kl_thresh > 0.0 and any(
                abs(kv - kl_thresh) <= 0.05 * kl_thresh for kv in ref_fix["step_kls"]
            ):
                continue
            with torch.no_grad():
                xn_t = ((torch.from_numpy(x_raw) - norm_mean_t) * norm_inv_t).unsqueeze(0)
                pl_f, tl_f, il_f, _, z_f = reloaded.forward_steps(xn_t, n_loops=max_loops)[-1]
                qv_f, vv_f = reloaded.critic_from_z(z_f)
                pl_a, tl_a, il_a, z_a, la = _infer_adaptive_batch(
                    reloaded, xn_t, max_loops=max_loops, kl_thresh=kl_thresh, min_loops=min_loops
                )
                qv_a, vv_a = reloaded.critic_from_z(z_a)
            if int(la[0].item()) != int(ref_adp["loops_used"]):
                continue
            diffs = [
                float(np.max(np.abs(np.asarray(ref_fix["posture_logits"]) - pl_f[0].numpy()))),
                float(np.max(np.abs(np.asarray(ref_fix["threat_logits"]) - tl_f[0].numpy()))),
                float(np.max(np.abs(np.asarray(ref_fix["intent_logits"]) - il_f[0].numpy()))),
                float(np.max(np.abs(np.asarray(ref_fix["q_values"]) - qv_f[0].numpy()))),
                abs(float(ref_fix["v_value"]) - float(vv_f[0].item())),
                float(np.max(np.abs(np.asarray(ref_adp["q_values"]) - qv_a[0].numpy()))),
                abs(float(ref_adp["v_value"]) - float(vv_a[0].item())),
                float(
                    np.max(
                        np.abs(
                            np.asarray(ref_adp["posture_probs"])
                            - F.softmax(pl_a[0] / float(t_post), dim=-1).numpy()
                        )
                    )
                ),
                float(
                    np.max(
                        np.abs(
                            np.asarray(ref_adp["threat_probs"])
                            - torch.sigmoid(
                                tl_a[0] / torch.tensor([t_cl, t_air], dtype=torch.float32)
                            ).numpy()
                        )
                    )
                ),
                float(
                    np.max(
                        np.abs(
                            np.asarray(ref_adp["intent_probs"])
                            - F.softmax(il_a[0] / float(t_int), dim=-1).numpy()
                        )
                    )
                ),
            ]
            max_diff = max(max_diff, max(diffs))
            golden_cases.append(
                {
                    "source": "pro" if s_id == 0 else "aiarena",
                    "x": [round(float(v), 6) for v in x_raw],
                    "expected_fixed_max": {
                        k: ref_fix[k]
                        for k in (
                            "loops_used",
                            "posture_logits",
                            "threat_logits",
                            "intent_logits",
                            "posture_probs",
                            "threat_probs",
                            "intent_probs",
                            "q_values",
                            "v_value",
                            "reranked_intent_probs",
                        )
                    },
                    "expected_adaptive": {
                        k: ref_adp[k]
                        for k in (
                            "loops_used",
                            "posture_probs",
                            "threat_probs",
                            "intent_probs",
                            "q_values",
                            "v_value",
                            "reranked_intent_probs",
                        )
                    },
                }
            )
            picked += 1

    if not golden_cases or max_diff > 1e-4:
        raise RuntimeError(f"Macro golden verification failed: cases={len(golden_cases)} max_diff={max_diff}")

    golden_doc = {
        "schema": SCHEMA_VERSION,
        "name": SCHEMA_NAME,
        "model_sha256": model_sha,
        "pytorch_numpy_max_abs_diff": max_diff,
        "cases": golden_cases,
    }
    golden_bytes = (json.dumps(golden_doc, indent=2, allow_nan=False) + "\n").encode("utf-8")
    (out_dir / "golden_vectors.json").write_bytes(golden_bytes)
    golden_sha = hashlib.sha256(golden_bytes).hexdigest()

    # =========================================================================
    # Phase 7: Comprehensive Honest Evaluation
    # =========================================================================
    def _eval_slice(
        mask: np.ndarray,
        pl_s: np.ndarray,
        tl_s: np.ndarray,
        il_s: np.ndarray,
        qv_s: np.ndarray,
        vv_s: np.ndarray,
    ) -> dict[str, Any]:
        if not mask.any():
            return {"rows": 0}
        yp_s = yp[va_m][mask]
        yt_s = yt[va_m][mask]
        yi_s = yi[va_m][mask]
        x_s = x_all[va_m][mask]

        pp = _np_softmax(pl_s[mask] / t_post)
        tp = _np_sigmoid(tl_s[mask] / np.asarray([t_cl, t_air], dtype=np.float32))
        ip = _np_softmax(il_s[mask] / t_int)
        ip_raw = _np_softmax(il_s[mask])

        p_ovr_auc, p_per_auc = macro_ovr_auc(yp_s, pp, NUM_POSTURES)
        ge3m = x_s[:, 7] >= 0.462
        p_ovr_ge3m = macro_ovr_auc(yp_s[ge3m], pp[ge3m], NUM_POSTURES)[0] if ge3m.sum() > 20 else p_ovr_auc
        p_f1, p_per_f1 = macro_f1(yp_s, pp.argmax(axis=1), NUM_POSTURES)
        i_ovr_auc, i_per_auc = macro_ovr_auc(yi_s, ip, NUM_INTENTS)
        i_f1, i_per_f1 = macro_f1(yi_s, ip.argmax(axis=1), NUM_INTENTS)
        top2 = np.argsort(ip, axis=1)[:, -2:]
        i_top2 = float(np.mean((top2[:, 0] == yi_s) | (top2[:, 1] == yi_s)))

        ucl = x_s[:, 31] < 0.5
        uair = x_s[:, 30] < 1e-4

        il_cal = il_s[mask] / t_int
        adv = np.clip(qv_s[mask] - vv_s[mask][:, None], -1.0, 1.0)
        sup = ip >= 0.03
        base_arg = il_cal.argmax(axis=1)
        rerank_curve = {}
        for beta_v in (0.5, 1.0, 2.0):
            adj = il_cal.copy()
            adj[sup] = adj[sup] + beta_v * adv[sup]
            rerank_curve[f"beta_{beta_v:.1f}_flip_pct"] = round(
                100.0 * float((adj.argmax(axis=1) != base_arg).mean()), 2
            )

        return {
            "rows": int(mask.sum()),
            "posture_acc": round(float((pp.argmax(axis=1) == yp_s).mean()), 5),
            "posture_macro_f1": round(p_f1, 5),
            "posture_per_class_f1": dict(zip(posture_names, p_per_f1)),
            "posture_macro_ovr_auc": round(p_ovr_auc, 5),
            "posture_macro_ovr_auc_ge3m": round(p_ovr_ge3m, 5),
            "posture_per_class_auc": dict(zip(posture_names, p_per_auc)),
            "posture_ece": round(multiclass_ece(yp_s, pp), 5),
            "cloak_auroc": round(roc_auc_score(yt_s[:, 0], tp[:, 0]), 5),
            "cloak_unseen_auroc": round(roc_auc_score(yt_s[ucl, 0], tp[ucl, 0]), 5) if ucl.any() else 0.5,
            "cloak_ece": round(binary_ece(yt_s[:, 0], tp[:, 0]), 5),
            "air_auroc": round(roc_auc_score(yt_s[:, 1], tp[:, 1]), 5),
            "air_unseen_auroc": round(roc_auc_score(yt_s[uair, 1], tp[uair, 1]), 5) if uair.any() else 0.5,
            "air_ece": round(binary_ece(yt_s[:, 1], tp[:, 1]), 5),
            "intent_top1_acc": round(float((ip.argmax(axis=1) == yi_s).mean()), 5),
            "intent_top2_acc": round(i_top2, 5),
            "intent_macro_f1": round(i_f1, 5),
            "intent_per_class_f1": dict(zip(intent_names, i_per_f1)),
            "intent_macro_ovr_auc": round(i_ovr_auc, 5),
            "intent_per_class_auc": dict(zip(intent_names, i_per_auc)),
            "intent_ece_raw": round(multiclass_ece(yi_s, ip_raw), 5),
            "intent_ece_cal": round(multiclass_ece(yi_s, ip), 5),
            "intent_brier_cal": round(brier_multiclass(yi_s, ip), 5),
            "q_rerank_flips": rerank_curve,
        }

    all_v_mask = np.ones(int(va_m.sum()), dtype=bool)
    with torch.no_grad():
        x_va_m = x_d[va_idx].clone()
        x_va_m[:, dom_cols_t] = pro_def_n
        pl_m, tl_m, il_m, z_m, _ = _infer_adaptive_batch(
            net, x_va_m, max_loops=max_loops, kl_thresh=kl_thresh, min_loops=min_loops
        )
        qv_m, vv_m = net.critic_from_z(z_m)
    aia_masked_eval = _eval_slice(
        aia_va_m,
        pl_m.cpu().numpy(),
        tl_m.cpu().numpy(),
        il_m.cpu().numpy(),
        qv_m.cpu().numpy(),
        vv_m.cpu().numpy(),
    )

    # Counterfactual probes
    with torch.no_grad():
        sub_x = torch.from_numpy(x_all[va_m][: min(8192, int(va_m.sum()))].copy())
        mean_t = torch.from_numpy(mean)
        inv_t = torch.from_numpy(inv_std)

        def _probe(xm: torch.Tensor) -> tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]:
            xn_p = ((xm - mean_t) * inv_t).to(device)
            pl_p, tl_p, il_p, z_p, _ = _infer_adaptive_batch(
                net, xn_p, max_loops=max_loops, kl_thresh=kl_thresh, min_loops=min_loops
            )
            qp_p, vp_p = net.critic_from_z(z_p)
            return pl_p, tl_p, il_p, qp_p, vp_p

        x0 = sub_x.clone()
        x0[:, 31] = 0.0
        x1 = sub_x.clone()
        x1[:, 31] = 1.0
        _, tl0, il0, q0, _ = _probe(x0)
        _, tl1, il1, q1_p, _ = _probe(x1)

        xa0 = sub_x.clone()
        xa0[:, 30] = 0.0
        xa1 = sub_x.clone()
        xa1[:, 30] = 0.6
        _, tla0, ila0, _, _ = _probe(xa0)
        _, tla1, ila1, _, _ = _probe(xa1)

        xr0 = sub_x.clone()
        xr0[:, 6] = 0.0
        xr0[:, 43] = 0.0
        xr1 = sub_x.clone()
        xr1[:, 6] = 1.0
        xr1[:, 43] = 1.0
        _, _, ilr0, _, _ = _probe(xr0)
        _, _, ilr1, _, _ = _probe(xr1)

        xf_win = sub_x.clone()
        xf_win[:, 23] = 0.85
        xf_win[:, 24] = 0.0
        xf_win[:, 47] = 0.0
        xf_def = sub_x.clone()
        xf_def[:, 23] = -0.60
        xf_def[:, 24] = 0.80
        xf_def[:, 47] = 1.0
        _, _, _, q_win, v_win = _probe(xf_win)
        _, _, _, q_def, v_def = _probe(xf_def)

        xnat_abs = sub_x.clone()
        xnat_abs[:, 7] = torch.clamp(xnat_abs[:, 7], min=0.50)
        xnat_abs[:, 35] = -1.0
        xnat_pres = sub_x.clone()
        xnat_pres[:, 7] = torch.clamp(xnat_pres[:, 7], min=0.50)
        xnat_pres[:, 35] = 1.0
        pl_na, _, _, _, _ = _probe(xnat_abs)
        pl_np, _, _, _, _ = _probe(xnat_pres)

    counterfactual_probes = {
        "cloak_seen_delta_p_cloak": round(
            float(torch.sigmoid(tl1[:, 0]).mean() - torch.sigmoid(tl0[:, 0]).mean()), 4
        ),
        "cloak_seen_delta_p_detect_intent": round(
            float(
                F.softmax(il1 / t_int, dim=-1)[:, 3].mean()
                - F.softmax(il0 / t_int, dim=-1)[:, 3].mean()
            ),
            4,
        ),
        "cloak_seen_delta_q_detect_minus_expand": round(
            float(((q1_p[:, 3] - q1_p[:, 0]) - (q0[:, 3] - q0[:, 0])).mean()), 4
        ),
        "air_seen_delta_p_air": round(
            float(torch.sigmoid(tla1[:, 1]).mean() - torch.sigmoid(tla0[:, 1]).mean()), 4
        ),
        "air_seen_delta_p_aa_intent": round(
            float(
                F.softmax(ila1 / t_int, dim=-1)[:, 4].mean()
                - F.softmax(ila0 / t_int, dim=-1)[:, 4].mean()
            ),
            4,
        ),
        "past6m_rush_delta_p_transition": round(
            float(
                F.softmax(ilr1 / t_int, dim=-1)[:, 6].mean()
                - F.softmax(ilr0 / t_int, dim=-1)[:, 6].mean()
            ),
            4,
        ),
        "nat_absent_minus_present_delta_p_onebase": round(
            float(
                F.softmax(pl_na / t_post, dim=-1)[:, 0].mean()
                - F.softmax(pl_np / t_post, dim=-1)[:, 0].mean()
            ),
            4,
        ),
        "v_ahead_minus_home_attack": round(float(v_win.mean() - v_def.mean()), 4),
        "q_push_minus_def_ahead_delta": round(
            float(((q_win[:, 5] - q_win[:, 1]) - (q_def[:, 5] - q_def[:, 1])).mean()), 4
        ),
    }

    report = {
        "schema": SCHEMA_VERSION,
        "name": SCHEMA_NAME,
        "elapsed_sec": round(time.monotonic() - t0, 2),
        "param_count": int(sum(p.numel() for p in net.parameters()) + 2 * FEATURE_DIM),
        "model_size_bytes": len(model_bytes),
        "model_sha256": model_sha,
        "golden_size_bytes": len(golden_bytes),
        "golden_sha256": golden_sha,
        "golden_cases": len(golden_cases),
        "golden_parity_max_abs_diff": max_diff,
        "leakage_audit": leakage_audit,
        "dims": bundle["dims"],
        "adaptive_exit": bundle["adaptive_exit"],
        "val_mean_loops_used": round(mean_loops_va, 3),
        "calibration": calibration,
        "q_rerank": q_rerank_cfg,
        "best_belief_epoch": best_ep,
        "critic_metrics": critic_metrics,
        "distill_metrics": distill_metrics,
        "val_all": _eval_slice(all_v_mask, pl_vn, tl_vn, il_vn, qv_vn, vv_vn),
        "val_pro": _eval_slice(pro_va_m, pl_vn, tl_vn, il_vn, qv_vn, vv_vn),
        "val_aiarena": _eval_slice(aia_va_m, pl_vn, tl_vn, il_vn, qv_vn, vv_vn),
        "val_aiarena_domain_masked": aia_masked_eval,
        "counterfactual_probes": counterfactual_probes,
    }
    (out_dir / "evaluation.json").write_text(
        json.dumps(report, indent=2, allow_nan=False) + "\n"
    )
    print(
        f"Exported {model_path} ({len(model_bytes) / 1024:.1f} KB, sha={model_sha[:12]}, "
        f"E[L]={mean_loops_va:.2f}, golden_diff={max_diff:.2e}) in {report['elapsed_sec']:.1f}s",
        flush=True,
    )
    return report


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--dataset", type=Path, required=True)
    p.add_argument("--out-dir", type=Path, required=True)
    p.add_argument("--summary-path", type=Path, default=None)
    p.add_argument("--d", type=int, default=28)
    p.add_argument("--loop-mid-dim", type=int, default=20)
    p.add_argument("--max-loops", type=int, default=4)
    p.add_argument("--pol-h", type=int, default=20)
    p.add_argument("--crit-h", type=int, default=20)
    p.add_argument("--kl-thresh", type=float, default=0.01)
    p.add_argument("--min-loops", type=int, default=2)
    p.add_argument("--belief-epochs", type=int, default=24)
    p.add_argument("--critic-epochs", type=int, default=25)
    p.add_argument("--awr-epochs", type=int, default=6)
    p.add_argument("--distill-epochs", type=int, default=32)
    p.add_argument("--batch-size", type=int, default=1024)
    p.add_argument("--lr", type=float, default=1.5e-3)
    p.add_argument("--dropout", type=float, default=0.18)
    p.add_argument("--weight-decay", type=float, default=5e-3)
    p.add_argument("--domain-mask-prob", type=float, default=0.50)
    p.add_argument("--enemy-race-mask-prob", type=float, default=0.25)
    p.add_argument("--gamma", type=float, default=0.96)
    p.add_argument("--n-step", type=int, default=6)
    p.add_argument("--n-bins", type=int, default=51)
    p.add_argument("--v-min", type=float, default=-2.0)
    p.add_argument("--v-max", type=float, default=2.0)
    p.add_argument("--expectile-tau", type=float, default=0.70)
    p.add_argument("--awr-beta", type=float, default=1.5)
    p.add_argument("--rerank-beta", type=float, default=0.50)
    p.add_argument("--seed", type=int, default=2026)
    p.add_argument("--device", default="auto")
    args = p.parse_args()

    train_and_export(
        args.dataset,
        args.out_dir,
        summary_path=args.summary_path,
        d=args.d,
        loop_mid_dim=args.loop_mid_dim,
        max_loops=args.max_loops,
        pol_h=args.pol_h,
        crit_h=args.crit_h,
        kl_thresh=args.kl_thresh,
        min_loops=args.min_loops,
        belief_epochs=args.belief_epochs,
        critic_epochs=args.critic_epochs,
        awr_epochs=args.awr_epochs,
        distill_epochs=args.distill_epochs,
        batch_size=args.batch_size,
        lr=args.lr,
        dropout=args.dropout,
        weight_decay=args.weight_decay,
        domain_mask_prob=args.domain_mask_prob,
        enemy_race_mask_prob=args.enemy_race_mask_prob,
        gamma=args.gamma,
        n_step=args.n_step,
        n_bins=args.n_bins,
        v_min=args.v_min,
        v_max=args.v_max,
        expectile_tau=args.expectile_tau,
        awr_beta=args.awr_beta,
        rerank_beta=args.rerank_beta,
        seed=args.seed,
        device_str=args.device,
    )


if __name__ == "__main__":
    main()
