"""Train & export Wave W09 Looped Graph-Attention Ops Pointer (`ops_pointer_v1.json`).

Implements Contract D (`pro-ops-pointer-v1`, ~54.6 KB compact JSON):
  - Input: <= 16 canonical MapGraph nodes (`node_feats [16, 20]`, `node_mask [16]`)
    + global context (`global_feats [12]`), sampled every 56 loops (2.5s).
  - Prelude: `x_inj[i] = ReLU(LN(node_fc(concat(xn[i], xg)), node_ln, 1e-5))` (masked = 0).
  - Core (weight-tied, strictly `loop_steps = L_train = 3`, NO L > L_train extrapolation):
      Pre-LN input-injected 4-head self-attention (`LN(h + x_inj)`) + Pre-LN FFN residual.
  - Readouts (run ONCE after loop 3):
      1. 6 per-node pointer heads (`pointer_head(concat(h[i], x_inj[i]))` -> zero identity blur):
         `main_push, flank_backstab, runby_target, rally_hub, defend_anchor, spot_target`
      2. Global 3-class reinforce mode (`stream, batch_hold, divert_home`) from
         `concat(masked_mean(h), masked_max(h), xg)`.
  - Post-hoc validation temperature calibration (`pointer_temps[6]`, `reinforce_temp`) +
    30 deterministic golden vectors (`< 1e-4` PyTorch vs NumPy/Rust parity).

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

SCHEMA_VERSION_V1 = 1
SCHEMA_NAME_V1 = "pro-ops-pointer-v1"
NODE_FEAT_DIM_V1 = 26
GLOBAL_FEAT_DIM_V1 = 12
NUM_POINTER_TASKS_V1 = 6

SCHEMA_VERSION_V2 = 2
SCHEMA_NAME_V2 = "pro-ops-pointer-v2"
NODE_FEAT_DIM_V2 = 27
GLOBAL_FEAT_DIM_V2 = 14
NUM_POINTER_TASKS_V2 = 8

SCHEMA_VERSION_V3 = 3
SCHEMA_NAME_V3 = "pro-ops-pointer-v3"
NODE_FEAT_DIM_V3 = 28
GLOBAL_FEAT_DIM_V3 = 22
NUM_POINTER_TASKS_V3 = 8

SCHEMA_VERSION_V4 = 4
SCHEMA_NAME_V4 = "pro-ops-pointer-v4"
NODE_FEAT_DIM_V4 = 32
GLOBAL_FEAT_DIM_V4 = 22
EDGE_FEAT_DIM_V4 = 6
NUM_POINTER_TASKS_V4 = 8
DEFAULT_EDGE_H_V4 = 16

SCHEMA_VERSION_V5 = 5
SCHEMA_NAME_V5 = "pro-ops-pointer-v5"
NODE_FEAT_DIM_V5 = 38
GLOBAL_FEAT_DIM_V5 = 22
EDGE_FEAT_DIM_V5 = 6
NUM_POINTER_TASKS_V5 = 8

SCHEMA_VERSION_V6 = 6
SCHEMA_NAME_V6 = "pro-ops-pointer-v6"
NODE_FEAT_DIM_V6 = 38
GLOBAL_FEAT_DIM_V6 = 31
EDGE_FEAT_DIM_V6 = 6
NUM_POINTER_TASKS_V6 = 8

NUM_MATCHUPS = 9
MATCHUP_NAMES_V6: tuple[str, ...] = (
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
MATCHUP_GLOBAL_COL_START_V6 = 22
MATCHUP_GLOBAL_COL_END_V6 = 31


def _matchup_idx_from_gf_row(gf: np.ndarray) -> int:
    """Return canonical matchup index 0..8 (TvT..ZvZ) from v6 global cols 22..30, or -1 if unrevealed."""
    if len(gf) < MATCHUP_GLOBAL_COL_END_V6:
        return -1
    sl = gf[MATCHUP_GLOBAL_COL_START_V6:MATCHUP_GLOBAL_COL_END_V6]
    idx = int(np.argmax(sl))
    return idx if float(sl[idx]) > 0.5 else -1


def _matchup_indices_from_gf(gf_all: np.ndarray) -> np.ndarray:
    """Vectorized canonical matchup index 0..8 (TvT..ZvZ) from v6 global cols 22..30, or -1 if unrevealed."""
    n = len(gf_all)
    if gf_all.ndim != 2 or gf_all.shape[1] < MATCHUP_GLOBAL_COL_END_V6:
        return np.full((n,), -1, dtype=np.int64)
    sl = gf_all[:, MATCHUP_GLOBAL_COL_START_V6:MATCHUP_GLOBAL_COL_END_V6]
    idx = np.argmax(sl, axis=1).astype(np.int64)
    mx = np.max(sl, axis=1)
    return np.where(mx > 0.5, idx, -1).astype(np.int64)


def _fit_calibrated_pointer_conf_threshold(probs: np.ndarray, targets: np.ndarray) -> float:
    """Calibrated top-1 confidence cutoff maximizing Youden's J (correct vs wrong) on val."""
    if len(targets) < 20:
        return 0.45
    pred = probs.argmax(axis=1)
    conf = probs.max(axis=1)
    ok = pred == targets
    n_ok = int(ok.sum())
    n_bad = int((~ok).sum())
    if n_ok < 5 or n_bad < 5:
        return round(float(np.clip(np.median(conf), 0.15, 0.90)), 4)
    best_j = -2.0
    best_tau = 0.45
    for tau in np.linspace(0.15, 0.90, 31):
        tpr = float((conf[ok] >= tau).mean())
        fpr = float((conf[~ok] >= tau).mean())
        j = tpr - fpr
        if j > best_j:
            best_j = j
            best_tau = float(tau)
    return round(best_tau, 4)

NUM_PHASE_BUCKETS = 4
PHASE_BUCKET_BOUNDS: tuple[tuple[int, int], ...] = (
    (0, 6720),
    (6720, 13440),
    (13440, 20160),
    (20160, 10**9),
)

DEFAULT_EDGE_FEATURE_NAMES_V4: tuple[str, ...] = (
    "dist_ij_norm",
    "forward_delta_ij",
    "lateral_delta_ij",
    "same_half_flag",
    "neighbor_ring_flag",
    "flank_arc_score_ij",
)


def _phase_bucket_from_log_tick(log_tick: float) -> int:
    """Map global_feats col 6 (`log1p(tick / 1344.0) / 3.0`) to 0..3 (`0-5m/5-10m/10-15m/15m+`)."""
    tick_est = int(round(1344.0 * math.expm1(3.0 * float(log_tick))))
    for b, (lo, hi) in enumerate(PHASE_BUCKET_BOUNDS):
        if lo <= tick_est < hi:
            return b
    return NUM_PHASE_BUCKETS - 1


def _phase_buckets_array(ticks: np.ndarray | None, gf: np.ndarray) -> np.ndarray:
    if ticks is not None:
        tk = np.asarray(ticks, dtype=np.int64)
    else:
        tk = np.rint(1344.0 * np.expm1(3.0 * gf[:, 6].astype(np.float64))).astype(np.int64)
    out = np.full((len(tk),), NUM_PHASE_BUCKETS - 1, dtype=np.int64)
    for b, (lo, hi) in enumerate(PHASE_BUCKET_BOUNDS):
        out[(tk >= lo) & (tk < hi)] = b
    return out

# Backward-compatible aliases imported by v1 tests
SCHEMA_VERSION = SCHEMA_VERSION_V1
SCHEMA_NAME = SCHEMA_NAME_V1
STEP_LOOPS = 56
MAX_NODES = 16
NODE_FEAT_DIM = NODE_FEAT_DIM_V1
GLOBAL_FEAT_DIM = GLOBAL_FEAT_DIM_V1
NUM_POINTER_TASKS = NUM_POINTER_TASKS_V1
NUM_REINFORCE_MODES = 3
LN_EPS = 1e-5

ENEMY_RACE_GLOBAL_COLS = (3, 4, 5)
ENEMY_RACE_KNOWN_GLOBAL_COL_V3 = 16
PROGRESSION_WINDOWS: tuple[tuple[str, int, int], ...] = (
    ("0-4m", 0, 5376),
    ("4-8m", 5376, 10752),
    ("8-12m", 10752, 16128),
    ("12-18m", 16128, 24192),
    ("18m+", 24192, 10**9),
)
STATE_MILESTONE_NAMES: tuple[str, ...] = (
    "at_2base",
    "at_3base",
    "at_180_supply",
    "at_depleted_main",
)

DEFAULT_TASK_NAMES_V1: tuple[str, ...] = (
    "main_push",
    "flank_backstab",
    "runby_target",
    "rally_hub",
    "defend_anchor",
    "spot_target",
)
DEFAULT_TASK_NAMES_V2: tuple[str, ...] = (
    *DEFAULT_TASK_NAMES_V1,
    "active_recon_target",
    "next_expand_or_anchor_target",
)
DEFAULT_TASK_NAMES: tuple[str, ...] = DEFAULT_TASK_NAMES_V1
DEFAULT_REINFORCE_NAMES: tuple[str, ...] = ("stream", "batch_hold", "divert_home")


def multiclass_ece(y_true: np.ndarray, probs: np.ndarray, n_bins: int = 15) -> float:
    """Exact reliability ECE on multiclass predictions."""
    if len(y_true) == 0:
        return 0.0
    conf = np.clip(probs.max(axis=1).astype(np.float64), 0.0, 1.0)
    corr = (probs.argmax(axis=1) == y_true).astype(np.float64)
    edges = np.linspace(0.0, 1.0, n_bins + 1)
    ece = 0.0
    n = max(1, len(y_true))
    for i in range(n_bins):
        lo, hi = edges[i], edges[i + 1]
        m = (conf >= lo) & (conf <= hi if i == n_bins - 1 else conf < hi)
        if m.any():
            ece += (m.sum() / n) * abs(float(corr[m].mean()) - float(conf[m].mean()))
    return float(ece)


def macro_f1(y_true: np.ndarray, y_pred: np.ndarray, n_cls: int) -> tuple[float, list[float]]:
    f1s: list[float] = []
    for c in range(n_cls):
        tp = int(((y_true == c) & (y_pred == c)).sum())
        fp = int(((y_true != c) & (y_pred == c)).sum())
        fn = int(((y_true == c) & (y_pred != c)).sum())
        denom = 2 * tp + fp + fn
        f1s.append(float(2 * tp / denom) if denom > 0 else 0.0)
    return float(np.mean(f1s)), [round(v, 4) for v in f1s]


class LoopedOpsPointerNet(nn.Module):
    """Exact Contract D (`schema=1`), W11 (`schema=2`), W16 (`schema=3`), and W21 (`schema=4`, pairwise edge bias)."""

    def __init__(
        self,
        *,
        d: int = 24,
        n_heads: int = 4,
        ff_dim: int = 24,
        loop_steps: int = 3,
        reinforce_h: int = 16,
        node_feat_dim: int = NODE_FEAT_DIM_V1,
        global_feat_dim: int = GLOBAL_FEAT_DIM_V1,
        num_pointer_tasks: int = NUM_POINTER_TASKS_V1,
        edge_feat_dim: int = 0,
        edge_h: int = DEFAULT_EDGE_H_V4,
        use_step_emb: bool = False,
        dropout: float = 0.12,
    ) -> None:
        super().__init__()
        if d % n_heads != 0:
            raise ValueError(f"d={d} must be divisible by n_heads={n_heads}")
        self.d = d
        self.n_heads = n_heads
        self.head_dim = d // n_heads
        self.ff_dim = ff_dim
        self.loop_steps = max(1, int(loop_steps))
        self.reinforce_h = reinforce_h
        self.node_feat_dim = int(node_feat_dim)
        self.global_feat_dim = int(global_feat_dim)
        self.num_pointer_tasks = int(num_pointer_tasks)
        self.edge_feat_dim = int(edge_feat_dim)
        self.edge_h = int(edge_h) if self.edge_feat_dim > 0 else 0
        self.use_step_emb = bool(use_step_emb)

        self.node_fc = nn.Linear(self.node_feat_dim + self.global_feat_dim, d)
        self.node_ln = nn.LayerNorm(d, eps=LN_EPS)

        self.attn_ln = nn.LayerNorm(d, eps=LN_EPS)
        self.attn_qkv = nn.Linear(d, 3 * d)
        self.attn_proj = nn.Linear(d, d)
        nn.init.normal_(self.attn_proj.weight, mean=0.0, std=0.02)
        nn.init.zeros_(self.attn_proj.bias)

        if self.edge_feat_dim > 0:
            self.edge_fc1: nn.Linear | None = nn.Linear(self.edge_feat_dim, self.edge_h)
            self.edge_fc2: nn.Linear | None = nn.Linear(self.edge_h, self.n_heads)
            nn.init.zeros_(self.edge_fc2.weight)
            nn.init.zeros_(self.edge_fc2.bias)
        else:
            self.edge_fc1 = None
            self.edge_fc2 = None

        self.ffn_ln = nn.LayerNorm(d, eps=LN_EPS)
        self.ffn_fc1 = nn.Linear(d, ff_dim)
        self.ffn_fc2 = nn.Linear(ff_dim, d)
        nn.init.normal_(self.ffn_fc2.weight, mean=0.0, std=0.02)
        nn.init.zeros_(self.ffn_fc2.bias)

        self.step_emb: nn.Parameter | None = (
            nn.Parameter(torch.zeros(self.loop_steps, d)) if self.use_step_emb else None
        )
        if self.step_emb is not None:
            nn.init.normal_(self.step_emb, mean=0.0, std=0.02)

        self.drop = nn.Dropout(dropout)
        self.pointer_head = nn.Linear(2 * d, self.num_pointer_tasks)

        self.reinforce_fc = nn.Linear(2 * d + self.global_feat_dim, reinforce_h)
        self.reinforce_ln = nn.LayerNorm(reinforce_h, eps=LN_EPS)
        self.reinforce_head = nn.Linear(reinforce_h, NUM_REINFORCE_MODES)

    def _readouts(
        self,
        h: torch.Tensor,
        x_inj: torch.Tensor,
        xg: torch.Tensor,
        node_mask: torch.Tensor,
    ) -> tuple[torch.Tensor, torch.Tensor]:
        # Per-node 6 pointer heads with direct x_inj skip (zero per-node identity blur)
        p_in = torch.cat([h, x_inj], dim=-1)  # (B, N, 2*d)
        raw_p = self.pointer_head(self.drop(p_in)).transpose(1, 2)  # (B, 6, N)
        pad_mask = node_mask.unsqueeze(1) <= 0.5  # (B, 1, N)
        node_logits = raw_p.masked_fill(pad_mask, -1e9)

        # Global reinforce readout from masked mean + max pool + xg
        m3 = node_mask.unsqueeze(-1)  # (B, N, 1)
        valid_cnt = m3.sum(dim=1)  # (B, 1)
        has_any = (valid_cnt > 0.5).to(h.dtype)
        h_mean = ((h * m3).sum(dim=1) / valid_cnt.clamp_min(1.0)) * has_any
        h_max = h.masked_fill(m3 <= 0.5, -1e9).max(dim=1).values * has_any
        r_in = torch.cat([h_mean, h_max, xg], dim=-1)
        hr = self.drop(F.relu(self.reinforce_ln(self.reinforce_fc(r_in))))
        reinforce_logits = self.reinforce_head(hr)
        return node_logits, reinforce_logits

    def forward_steps(
        self,
        xn: torch.Tensor,
        xg: torch.Tensor,
        node_mask: torch.Tensor,
        edge_feats: torch.Tensor | None = None,
    ) -> list[tuple[torch.Tensor, torch.Tensor]]:
        """Run exact `loop_steps` weight-tied iterations returning per-step outputs for deep supervision."""
        bsz, n_nodes, _ = xn.shape
        m3 = node_mask.unsqueeze(-1)
        xg_exp = xg.unsqueeze(1).expand(bsz, n_nodes, self.global_feat_dim)
        node_in = torch.cat([xn, xg_exp], dim=-1)
        x_inj = F.relu(self.node_ln(self.node_fc(node_in))) * m3
        h = x_inj

        edge_bias: torch.Tensor | None = None
        if self.edge_feat_dim > 0 and self.edge_fc1 is not None and self.edge_fc2 is not None:
            if edge_feats is None:
                raise ValueError("edge_feats is required when edge_feat_dim > 0")
            edge_bias = self.edge_fc2(self.drop(F.relu(self.edge_fc1(edge_feats)))).permute(0, 3, 1, 2)
            if self.training and self.drop.p > 0.0:
                edge_bias = F.dropout(edge_bias, p=0.20, training=True)

        km = node_mask[:, None, None, :] <= 0.5  # (B, 1, 1, N)
        has_any = (node_mask.sum(dim=1) > 0.5)[:, None, None, None]
        scale = 1.0 / math.sqrt(self.head_dim)
        outs: list[tuple[torch.Tensor, torch.Tensor]] = []

        for step in range(self.loop_steps):
            u_in = h + x_inj
            if self.step_emb is not None:
                u_in = u_in + self.step_emb[step].view(1, 1, self.d)
            u = self.attn_ln(u_in)
            # Explicit [Q, K, V] split layout matching Contract D: Q=0..d, K=d..2d, V=2d..3d
            qkv = self.attn_qkv(u).view(bsz, n_nodes, 3, self.n_heads, self.head_dim)
            q = qkv[:, :, 0].transpose(1, 2)  # (B, H, N, hd)
            k = qkv[:, :, 1].transpose(1, 2)
            v = qkv[:, :, 2].transpose(1, 2)
            scores = (q @ k.transpose(-2, -1)) * scale
            if edge_bias is not None:
                scores = scores + edge_bias
            scores = scores.masked_fill(km & has_any, -1e9)
            attn = F.softmax(scores, dim=-1)
            attn = attn * (node_mask[:, None, None, :] * has_any.to(attn.dtype))
            ctx = (attn @ v).transpose(1, 2).contiguous().view(bsz, n_nodes, self.d)
            h = (h + self.attn_proj(self.drop(ctx))) * m3

            fu = self.ffn_ln(h)
            h = (h + self.ffn_fc2(self.drop(F.relu(self.ffn_fc1(fu))))) * m3
            outs.append(self._readouts(h, x_inj, xg, node_mask))

        return outs

    def forward(
        self,
        xn: torch.Tensor,
        xg: torch.Tensor,
        node_mask: torch.Tensor,
        edge_feats: torch.Tensor | None = None,
    ) -> tuple[torch.Tensor, torch.Tensor]:
        return self.forward_steps(xn, xg, node_mask, edge_feats=edge_feats)[-1]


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


def validate_ops_bundle(bundle: dict[str, Any]) -> None:
    """Validate Contract D (`schema=1`), W11 (`schema=2`), W16 (`schema=3`), or W21 (`schema=4`) ops_pointer JSON bundle."""
    schema = bundle.get("schema")
    name = bundle.get("name")
    is_v4 = False
    exp_edim = 0
    if schema == SCHEMA_VERSION_V1 and name == SCHEMA_NAME_V1:
        exp_ndim = NODE_FEAT_DIM_V1
        exp_gdim = GLOBAL_FEAT_DIM_V1
        min_tasks = NUM_POINTER_TASKS_V1
        max_tasks = NUM_POINTER_TASKS_V1
    elif schema == SCHEMA_VERSION_V2 and name == SCHEMA_NAME_V2:
        exp_ndim = NODE_FEAT_DIM_V2
        exp_gdim = GLOBAL_FEAT_DIM_V2
        min_tasks = NUM_POINTER_TASKS_V1 + 1
        max_tasks = 10
    elif schema == SCHEMA_VERSION_V3 and name == SCHEMA_NAME_V3:
        exp_ndim = NODE_FEAT_DIM_V3
        exp_gdim = GLOBAL_FEAT_DIM_V3
        min_tasks = NUM_POINTER_TASKS_V1 + 1
        max_tasks = 10
    elif schema == SCHEMA_VERSION_V4 and name == SCHEMA_NAME_V4:
        exp_ndim = NODE_FEAT_DIM_V4
        exp_gdim = GLOBAL_FEAT_DIM_V4
        exp_edim = EDGE_FEAT_DIM_V4
        min_tasks = NUM_POINTER_TASKS_V1 + 1
        max_tasks = 10
        is_v4 = True
    elif schema == SCHEMA_VERSION_V5 and name == SCHEMA_NAME_V5:
        exp_ndim = NODE_FEAT_DIM_V5
        exp_gdim = GLOBAL_FEAT_DIM_V5
        exp_edim = EDGE_FEAT_DIM_V5
        min_tasks = NUM_POINTER_TASKS_V1 + 1
        max_tasks = 10
        is_v4 = True
    elif schema == SCHEMA_VERSION_V6 and name == SCHEMA_NAME_V6:
        exp_ndim = NODE_FEAT_DIM_V6
        exp_gdim = GLOBAL_FEAT_DIM_V6
        exp_edim = EDGE_FEAT_DIM_V6
        min_tasks = NUM_POINTER_TASKS_V1 + 1
        max_tasks = 10
        is_v4 = True
    else:
        raise ValueError(f"unexpected ops_pointer schema={schema!r} name={name!r}")
    is_v6 = schema == SCHEMA_VERSION_V6
    if is_v6:
        if list(bundle.get("matchup_names", ())) != list(MATCHUP_NAMES_V6):
            raise ValueError(f"schema=6 requires canonical matchup_names={list(MATCHUP_NAMES_V6)}")
    if int(bundle.get("step_loops", 0)) != STEP_LOOPS:
        raise ValueError(f"step_loops must be {STEP_LOOPS}")
    if int(bundle.get("max_nodes", 0)) != MAX_NODES:
        raise ValueError(f"max_nodes must be {MAX_NODES}")
    if int(bundle.get("node_feat_dim", 0)) != exp_ndim:
        raise ValueError(f"node_feat_dim must be {exp_ndim}")
    if int(bundle.get("global_feat_dim", 0)) != exp_gdim:
        raise ValueError(f"global_feat_dim must be {exp_gdim}")
    num_tasks = len(bundle.get("task_names", ()))
    if not (min_tasks <= num_tasks <= max_tasks):
        raise ValueError(f"task_names length {num_tasks} outside [{min_tasks}, {max_tasks}]")
    if len(bundle.get("reinforce_names", ())) != NUM_REINFORCE_MODES:
        raise ValueError("reinforce_names length mismatch")

    dims = bundle["dims"]
    d = int(dims["d"])
    n_heads = int(dims["n_heads"])
    ff_dim = int(dims["ff_dim"])
    loop_steps = int(dims["loop_steps"])
    reinforce_h = int(dims["reinforce_h"])
    edge_h = int(dims.get("edge_h", 0))
    if min(d, n_heads, ff_dim, loop_steps, reinforce_h) < 1 or d % n_heads != 0:
        raise ValueError(f"invalid dims: {dims}")
    if is_v4:
        if int(bundle.get("edge_feat_dim", 0)) != exp_edim:
            raise ValueError(f"edge_feat_dim must be {exp_edim}")
        if len(bundle.get("edge_feature_names", ())) != exp_edim:
            raise ValueError("edge_feature_names length mismatch")
        if edge_h < 1:
            raise ValueError(f"schema=4 requires positive dims.edge_h: {dims}")

    norm = bundle["norm"]
    if (
        np.asarray(norm["node_mean"]).shape != (exp_ndim,)
        or np.asarray(norm["node_inv_std"]).shape != (exp_ndim,)
        or np.asarray(norm["global_mean"]).shape != (exp_gdim,)
        or np.asarray(norm["global_inv_std"]).shape != (exp_gdim,)
    ):
        raise ValueError("norm shape mismatch")

    w = bundle["weights"]
    lin_shapes = {
        "node_fc": (d, exp_ndim + exp_gdim),
        "attn_qkv": (3 * d, d),
        "attn_proj": (d, d),
        "ffn_fc1": (ff_dim, d),
        "ffn_fc2": (d, ff_dim),
        "pointer_head": (num_tasks, 2 * d),
        "reinforce_fc": (reinforce_h, 2 * d + exp_gdim),
        "reinforce_head": (NUM_REINFORCE_MODES, reinforce_h),
    }
    if is_v4:
        lin_shapes["edge_fc1"] = (edge_h, exp_edim)
        lin_shapes["edge_fc2"] = (n_heads, edge_h)
    for key, (r_o, c_i) in lin_shapes.items():
        if np.asarray(w[key]["w"]).shape != (r_o, c_i) or np.asarray(w[key]["b"]).shape != (r_o,):
            raise ValueError(f"weights.{key} shape mismatch")

    ln_shapes = {"node_ln": d, "attn_ln": d, "ffn_ln": d, "reinforce_ln": reinforce_h}
    for key, dim in ln_shapes.items():
        if np.asarray(w[key]["w"]).shape != (dim,) or np.asarray(w[key]["b"]).shape != (dim,):
            raise ValueError(f"weights.{key} shape mismatch")
    if w.get("step_emb") is not None and np.asarray(w["step_emb"]).shape != (loop_steps, d):
        raise ValueError("weights.step_emb shape mismatch")

    cal = bundle["calibration"]
    if (
        len(cal["pointer_temps"]) != num_tasks
        or any(float(t) <= 0.0 for t in cal["pointer_temps"])
        or float(cal["reinforce_temp"]) <= 0.0
    ):
        raise ValueError(f"invalid calibration: {cal}")
    if is_v4:
        pt_ph = np.asarray(cal.get("phase_pointer_temps", ()), dtype=np.float32)
        if pt_ph.shape != (NUM_PHASE_BUCKETS, num_tasks) or bool((pt_ph <= 0.0).any()):
            raise ValueError(f"invalid calibration.phase_pointer_temps shape={pt_ph.shape}")
        rt_ph = cal.get("phase_reinforce_temps", ())
        if len(rt_ph) != NUM_PHASE_BUCKETS or any(float(t) <= 0.0 for t in rt_ph):
            raise ValueError(f"invalid calibration.phase_reinforce_temps: {rt_ph}")
    if is_v6:
        m_pt = np.asarray(cal.get("matchup_pointer_temps", ()), dtype=np.float32)
        if m_pt.shape != (NUM_MATCHUPS, num_tasks) or bool((m_pt <= 0.0).any()) or not bool(np.isfinite(m_pt).all()):
            raise ValueError(f"invalid calibration.matchup_pointer_temps shape={m_pt.shape}")
        m_rt = cal.get("matchup_reinforce_temps", ())
        if len(m_rt) != NUM_MATCHUPS or any(float(t) <= 0.0 for t in m_rt):
            raise ValueError(f"invalid calibration.matchup_reinforce_temps: {m_rt}")
        m_thr = np.asarray(cal.get("matchup_pointer_calibrated_thresholds", ()), dtype=np.float32)
        if (
            m_thr.shape != (NUM_MATCHUPS, num_tasks)
            or not bool(np.isfinite(m_thr).all())
            or bool(((m_thr < 0.0) | (m_thr > 1.0)).any())
        ):
            raise ValueError(f"invalid calibration.matchup_pointer_calibrated_thresholds shape={m_thr.shape}")
        m_rb = np.asarray(cal.get("matchup_reinforce_base_rates", ()), dtype=np.float32)
        if (
            m_rb.shape != (NUM_MATCHUPS, NUM_REINFORCE_MODES)
            or not bool(np.isfinite(m_rb).all())
            or bool(((m_rb < 0.0) | (m_rb > 1.0)).any())
        ):
            raise ValueError(f"invalid calibration.matchup_reinforce_base_rates shape={m_rb.shape}")


def load_ops_net_from_bundle(bundle: dict[str, Any]) -> LoopedOpsPointerNet:
    """Hydrate LoopedOpsPointerNet from a validated Contract D / W11 / W16 / W21 JSON bundle."""
    validate_ops_bundle(bundle)
    dims = bundle["dims"]
    w = bundle["weights"]
    has_step_emb = w.get("step_emb") is not None
    edge_feat_dim = int(bundle.get("edge_feat_dim", 0))
    edge_h = int(dims.get("edge_h", DEFAULT_EDGE_H_V4))
    net = LoopedOpsPointerNet(
        d=int(dims["d"]),
        n_heads=int(dims["n_heads"]),
        ff_dim=int(dims["ff_dim"]),
        loop_steps=int(dims["loop_steps"]),
        reinforce_h=int(dims["reinforce_h"]),
        node_feat_dim=int(bundle["node_feat_dim"]),
        global_feat_dim=int(bundle["global_feat_dim"]),
        num_pointer_tasks=len(bundle["task_names"]),
        edge_feat_dim=edge_feat_dim,
        edge_h=edge_h,
        use_step_emb=has_step_emb,
        dropout=0.0,
    )
    with torch.no_grad():
        if has_step_emb and net.step_emb is not None:
            net.step_emb.copy_(torch.tensor(w["step_emb"], dtype=torch.float32))
        lin_list = [
            "node_fc",
            "attn_qkv",
            "attn_proj",
            "ffn_fc1",
            "ffn_fc2",
            "pointer_head",
            "reinforce_fc",
            "reinforce_head",
        ]
        if edge_feat_dim > 0:
            lin_list.extend(["edge_fc1", "edge_fc2"])
        for name in lin_list:
            mod = getattr(net, name)
            mod.weight.copy_(torch.tensor(w[name]["w"], dtype=torch.float32))
            mod.bias.copy_(torch.tensor(w[name]["b"], dtype=torch.float32))
        for name in ("node_ln", "attn_ln", "ffn_ln", "reinforce_ln"):
            mod = getattr(net, name)
            mod.weight.copy_(torch.tensor(w[name]["w"], dtype=torch.float32))
            mod.bias.copy_(torch.tensor(w[name]["b"], dtype=torch.float32))
    return net


def reference_ops_forward(
    bundle: dict[str, Any],
    node_feats_raw: list[list[float]] | np.ndarray,
    global_feats_raw: list[float] | np.ndarray,
    node_mask_raw: list[float] | np.ndarray,
    edge_feats_raw: list[list[list[float]]] | np.ndarray | None = None,
) -> dict[str, Any]:
    """Exact zero-PyTorch NumPy forward pass matching Contract D/W11/W16/W21 Rust 1:1."""
    nf = np.asarray(node_feats_raw, dtype=np.float32)
    gf = np.asarray(global_feats_raw, dtype=np.float32)
    nm = np.asarray(node_mask_raw, dtype=np.float32)
    nf = np.where(np.isfinite(nf), nf, 0.0)
    gf = np.where(np.isfinite(gf), gf, 0.0)

    n_mean = np.asarray(bundle["norm"]["node_mean"], dtype=np.float32)
    n_inv = np.asarray(bundle["norm"]["node_inv_std"], dtype=np.float32)
    g_mean = np.asarray(bundle["norm"]["global_mean"], dtype=np.float32)
    g_inv = np.asarray(bundle["norm"]["global_inv_std"], dtype=np.float32)

    xg = (gf - g_mean) * g_inv
    xn = (nf - n_mean) * n_inv

    dims = bundle["dims"]
    d = int(dims["d"])
    n_heads = int(dims["n_heads"])
    hd = d // n_heads
    loop_steps = int(dims["loop_steps"])
    w = bundle["weights"]

    valid = nm > 0.5
    has_any = bool(valid.any())

    x_inj = np.zeros((MAX_NODES, d), dtype=np.float32)
    for i in range(MAX_NODES):
        if valid[i]:
            cat_i = np.concatenate([xn[i], xg], axis=-1)
            x_inj[i] = np.maximum(_np_layernorm(_np_linear(cat_i, w["node_fc"]), w["node_ln"]), 0.0)
    h = x_inj.copy()

    step_emb = (
        np.asarray(w["step_emb"], dtype=np.float32) if w.get("step_emb") is not None else None
    )
    edge_bias: np.ndarray | None = None
    if int(bundle.get("edge_feat_dim", 0)) > 0:
        if edge_feats_raw is None:
            raise ValueError("edge_feats_raw is required for schema=4 reference_ops_forward")
        ef = np.asarray(edge_feats_raw, dtype=np.float32)
        ef = np.where(np.isfinite(ef), ef, 0.0)
        eh = np.maximum(_np_linear(ef, w["edge_fc1"]), 0.0)
        edge_bias = _np_linear(eh, w["edge_fc2"])
    scale = 1.0 / math.sqrt(hd)
    for step in range(loop_steps):
        q = np.zeros((MAX_NODES, n_heads, hd), dtype=np.float32)
        k = np.zeros((MAX_NODES, n_heads, hd), dtype=np.float32)
        v = np.zeros((MAX_NODES, n_heads, hd), dtype=np.float32)
        for i in range(MAX_NODES):
            if valid[i]:
                u_in = h[i] + x_inj[i]
                if step_emb is not None:
                    u_in = u_in + step_emb[step]
                u_i = _np_layernorm(u_in, w["attn_ln"])
                qkv_i = _np_linear(u_i, w["attn_qkv"])
                q[i] = qkv_i[:d].reshape(n_heads, hd)
                k[i] = qkv_i[d : 2 * d].reshape(n_heads, hd)
                v[i] = qkv_i[2 * d :].reshape(n_heads, hd)

        for i in range(MAX_NODES):
            if not valid[i]:
                continue
            ctx_i = np.zeros((n_heads, hd), dtype=np.float32)
            for m in range(n_heads):
                scores = np.full((MAX_NODES,), -1e9, dtype=np.float32)
                for j in range(MAX_NODES):
                    if valid[j]:
                        sc = float(np.dot(q[i, m], k[j, m])) * scale
                        if edge_bias is not None:
                            sc += float(edge_bias[i, j, m])
                        scores[j] = sc
                if has_any:
                    attn = _np_softmax(scores)
                    attn = np.where(valid, attn, 0.0)
                    ctx_i[m] = attn @ v[:, m, :]
            h[i] = h[i] + _np_linear(ctx_i.reshape(d), w["attn_proj"])

        for i in range(MAX_NODES):
            if valid[i]:
                fu = _np_layernorm(h[i], w["ffn_ln"])
                h[i] = h[i] + _np_linear(
                    np.maximum(_np_linear(fu, w["ffn_fc1"]), 0.0), w["ffn_fc2"]
                )

    num_tasks = len(bundle["task_names"])
    node_logits = np.full((num_tasks, MAX_NODES), -1e9, dtype=np.float32)
    for i in range(MAX_NODES):
        if valid[i]:
            pi = _np_linear(np.concatenate([h[i], x_inj[i]], axis=-1), w["pointer_head"])
            node_logits[:, i] = pi

    cal = bundle["calibration"]
    pb = _phase_bucket_from_log_tick(float(gf[6]))
    mu = _matchup_idx_from_gf_row(gf) if int(bundle.get("schema", 0)) >= SCHEMA_VERSION_V6 else -1
    if cal.get("phase_pointer_temps") is not None:
        p_temps = [float(t) for t in cal["phase_pointer_temps"][pb]]
    else:
        p_temps = [float(t) for t in cal["pointer_temps"]]
    if mu >= 0 and cal.get("matchup_pointer_temps") is not None:
        m_pt = cal["matchup_pointer_temps"][mu]
        p_temps = [p_temps[t] * float(m_pt[t]) for t in range(num_tasks)]
    node_probs = np.zeros((num_tasks, MAX_NODES), dtype=np.float32)
    if has_any:
        for t in range(num_tasks):
            scaled = np.where(valid, node_logits[t] / p_temps[t], -1e9)
            pt = _np_softmax(scaled)
            node_probs[t] = np.where(valid, pt, 0.0)

    if has_any:
        h_valid = h[valid]
        h_mean = h_valid.mean(axis=0)
        h_max = h_valid.max(axis=0)
    else:
        h_mean = np.zeros((d,), dtype=np.float32)
        h_max = np.zeros((d,), dtype=np.float32)

    r_in = np.concatenate([h_mean, h_max, xg], axis=-1)
    hr = np.maximum(_np_layernorm(_np_linear(r_in, w["reinforce_fc"]), w["reinforce_ln"]), 0.0)
    r_logits = _np_linear(hr, w["reinforce_head"])
    r_temp = (
        float(cal["phase_reinforce_temps"][pb])
        if cal.get("phase_reinforce_temps") is not None
        else float(cal["reinforce_temp"])
    )
    if mu >= 0 and cal.get("matchup_reinforce_temps") is not None:
        r_temp *= float(cal["matchup_reinforce_temps"][mu])
    r_probs = _np_softmax(r_logits / r_temp)

    return {
        "node_logits": [[round(float(v), 6) for v in row] for row in node_logits],
        "node_probs": [[round(float(v), 6) for v in row] for row in node_probs],
        "reinforce_logits": [round(float(v), 6) for v in r_logits],
        "reinforce_probs": [round(float(v), 6) for v in r_probs],
    }


def fit_temperature_masked_ce(
    logits: np.ndarray,
    targets: np.ndarray,
    mask: np.ndarray | None = None,
    *,
    min_temp: float = 0.25,
    max_temp: float = 5.0,
) -> float:
    """Fit positive scalar temperature via LBFGS on masked validation logits."""
    if len(targets) < 10:
        return 1.0
    lt = torch.from_numpy(logits.astype(np.float32))
    yt = torch.from_numpy(targets.astype(np.int64))
    m_t = torch.from_numpy(mask <= 0.5) if mask is not None else None
    log_t = torch.zeros(1, requires_grad=True)
    opt = torch.optim.LBFGS([log_t], lr=0.2, max_iter=50)

    def closure() -> torch.Tensor:
        opt.zero_grad()
        temp = torch.exp(log_t).clamp(min_temp, max_temp)
        scaled = lt / temp
        if m_t is not None:
            scaled = scaled.masked_fill(m_t, -1e9)
        loss = F.cross_entropy(scaled, yt)
        loss.backward()
        return loss

    opt.step(closure)
    t_lbfgs = float(torch.exp(log_t).clamp(min_temp, max_temp).item())
    if not math.isfinite(t_lbfgs):
        return 1.0
    # Strictly monotone ECE-aware refinement (preserves 100% of top-1/top-2 ranking)
    lg_np = np.asarray(logits, dtype=np.float64)
    yt_np = np.asarray(targets, dtype=np.int64)
    m_np = (np.asarray(mask, dtype=np.float64) > 0.5) if mask is not None else None

    def _eval_t(t_v: float) -> tuple[float, float]:
        sc = lg_np / t_v
        if m_np is not None:
            sc = np.where(m_np, sc, -1e9)
        pr = _np_softmax(sc)
        if m_np is not None:
            pr = np.where(m_np, pr, 0.0)
        p_true = np.clip(pr[np.arange(len(yt_np)), yt_np], 1e-7, 1.0)
        nll_v = float(-np.mean(np.log(p_true)))
        ece_v = float(multiclass_ece(yt_np, pr))
        return nll_v, ece_v

    nll0, ece0 = _eval_t(t_lbfgs)
    best_t = t_lbfgs
    best_obj = nll0 + 3.0 * ece0
    for tc in np.geomspace(min_temp, max_temp, 41):
        t_f = float(tc)
        nll_c, ece_c = _eval_t(t_f)
        if nll_c > nll0 + 0.05:
            continue
        obj_c = nll_c + 3.0 * ece_c
        if obj_c < best_obj:
            best_obj = obj_c
            best_t = t_f
    return round(best_t, 4)


def train_and_export(
    dataset_path: Path,
    out_dir: Path,
    *,
    summary_path: Path | None = None,
    d: int = 24,
    n_heads: int = 4,
    ff_dim: int = 24,
    loop_steps: int = 3,
    reinforce_h: int = 16,
    edge_h: int = DEFAULT_EDGE_H_V4,
    use_step_emb: bool = False,
    epochs: int = 22,
    batch_size: int = 1024,
    lr: float = 1.5e-3,
    dropout: float = 0.12,
    weight_decay: float = 5e-3,
    enemy_race_mask_prob: float | None = None,
    reinforce_class_power: float = 0.50,
    reinforce_max_weight: float = 3.5,
    late_weight: float = 1.0,
    seed: int = 2026,
    device_str: str = "auto",
    cpu_threads: int = 4,
) -> dict[str, Any]:
    """Train and export Contract D/W11/W16 `ops_pointer_v{1,2,3}.json` + golden vectors + evaluation."""
    t0 = time.monotonic()
    if cpu_threads > 0:
        torch.set_num_threads(int(cpu_threads))
    torch.manual_seed(seed)
    np.random.seed(seed)
    device = (
        torch.device("cuda" if torch.cuda.is_available() else "cpu")
        if device_str == "auto"
        else torch.device(device_str)
    )

    leakage_audit: dict[str, Any] = {"test_origins": 0, "reserved_origins": 0}
    cand_summary = summary_path
    if cand_summary is None:
        for name in (
            dataset_path.with_suffix(".summary.json"),
            dataset_path.with_name(f"{dataset_path.stem}_summary.json"),
            dataset_path.parent / "ops_pointer_v6_summary.json",
            dataset_path.parent / "ops_pointer_v5_summary.json",
            dataset_path.parent / "ops_pointer_v4_summary.json",
            dataset_path.parent / "ops_pointer_v3_summary.json",
            dataset_path.parent / "ops_pointer_v2_summary.json",
            dataset_path.parent / "ops_pointer_v1_summary.json",
            dataset_path.parent / "ops_pointer_summary.json",
        ):
            if name.is_file():
                cand_summary = name
                break
    if cand_summary is not None and cand_summary.is_file():
        sdoc = json.loads(cand_summary.read_bytes())
        la = sdoc.get("leakage_audit") or {}
        if (
            int(la.get("test_origins", 0)) != 0
            or int(la.get("reserved_origins", 0)) != 0
            or int(la.get("hsc28_origins", 0)) != 0
            or int(la.get("year_2026_plus", 0)) != 0
            or int(la.get("blind_origins", 0)) != 0
        ):
            raise ValueError(f"Refusing leaked ops_pointer dataset: {la}")
        leakage_audit = dict(la)

    raw = np.load(dataset_path, allow_pickle=False)
    nf = raw["node_feats"].astype(np.float32)
    gf = raw["global_feats"].astype(np.float32)
    nm = raw["node_mask"].astype(np.float32)
    y_node = raw["y_node_target"].astype(np.int64)
    y_nval = raw["y_node_valid"].astype(np.bool_)
    y_reinf = raw["y_reinforce_mode"].astype(np.int64)
    y_rval = raw["y_reinforce_valid"].astype(np.bool_)
    split = raw["split"].astype(np.int8)

    tick_all = raw["tick"].astype(np.int32) if "tick" in raw.files else None
    matchup_id_all = raw["matchup_id"].astype(np.int8) if "matchup_id" in raw.files else None
    own_strat_all = raw["own_strat_id"].astype(np.int8) if "own_strat_id" in raw.files else None
    milestone_all = raw["milestone_flags"].astype(np.uint8) if "milestone_flags" in raw.files else None
    strategy_names = (
        [str(v) for v in raw["strategy_names"].tolist()] if "strategy_names" in raw.files else []
    )
    matchup_names = (
        [str(v) for v in raw["matchup_names"].tolist()] if "matchup_names" in raw.files else []
    )

    n_dim = int(nf.shape[2])
    g_dim = int(gf.shape[1])
    num_tasks = int(y_node.shape[1])
    is_v6 = (n_dim == NODE_FEAT_DIM_V6) and (g_dim == GLOBAL_FEAT_DIM_V6)
    is_v5 = (not is_v6) and (n_dim == NODE_FEAT_DIM_V5)
    is_v4 = is_v6 or is_v5 or (n_dim == NODE_FEAT_DIM_V4) or ("graph_edge_feats" in raw.files) or ("edge_feats" in raw.files)
    is_v3 = (not is_v4) and ((n_dim == NODE_FEAT_DIM_V3) or (g_dim == GLOBAL_FEAT_DIM_V3))
    is_v3_plus = is_v3 or is_v4
    is_v2 = (not is_v3_plus) and (
        (n_dim == NODE_FEAT_DIM_V2)
        or (g_dim == GLOBAL_FEAT_DIM_V2)
        or (num_tasks > NUM_POINTER_TASKS_V1)
    )
    has_v2_tasks = is_v2 or is_v3_plus
    schema_ver = (
        SCHEMA_VERSION_V6
        if is_v6
        else (
            SCHEMA_VERSION_V5
            if is_v5
            else (
                SCHEMA_VERSION_V4
                if is_v4
                else (SCHEMA_VERSION_V3 if is_v3 else (SCHEMA_VERSION_V2 if is_v2 else SCHEMA_VERSION_V1))
            )
        )
    )
    schema_name = (
        SCHEMA_NAME_V6
        if is_v6
        else (
            SCHEMA_NAME_V5
            if is_v5
            else (
                SCHEMA_NAME_V4
                if is_v4
                else (SCHEMA_NAME_V3 if is_v3 else (SCHEMA_NAME_V2 if is_v2 else SCHEMA_NAME_V1))
            )
        )
    )
    exp_ndim = (
        NODE_FEAT_DIM_V6
        if is_v6
        else (
            NODE_FEAT_DIM_V5
            if is_v5
            else (
                NODE_FEAT_DIM_V4
                if is_v4
                else (NODE_FEAT_DIM_V3 if is_v3 else (NODE_FEAT_DIM_V2 if is_v2 else NODE_FEAT_DIM_V1))
            )
        )
    )
    exp_gdim = (
        GLOBAL_FEAT_DIM_V6
        if is_v6
        else (
            GLOBAL_FEAT_DIM_V5
            if is_v5
            else (
                GLOBAL_FEAT_DIM_V4
                if is_v4
                else (GLOBAL_FEAT_DIM_V3 if is_v3 else (GLOBAL_FEAT_DIM_V2 if is_v2 else GLOBAL_FEAT_DIM_V1))
            )
        )
    )
    e_dim = EDGE_FEAT_DIM_V4 if is_v4 else 0
    erm_prob = (0.15 if is_v3_plus else 0.0) if enemy_race_mask_prob is None else float(enemy_race_mask_prob)

    graph_edge_feats_np: np.ndarray | None = None
    graph_id_np: np.ndarray | None = None
    edge_feats_dense_np: np.ndarray | None = None
    edge_feature_names: list[str] = []
    if is_v4:
        if "graph_edge_feats" in raw.files and "graph_id" in raw.files:
            graph_edge_feats_np = raw["graph_edge_feats"].astype(np.float32)
            graph_id_np = raw["graph_id"].astype(np.int64)
            if graph_edge_feats_np.shape[1:] != (MAX_NODES, MAX_NODES, EDGE_FEAT_DIM_V4):
                raise ValueError(f"Unexpected graph_edge_feats shape: {graph_edge_feats_np.shape}")
            if not np.isfinite(graph_edge_feats_np).all():
                raise ValueError("Non-finite values in graph_edge_feats")
        elif "edge_feats" in raw.files:
            edge_feats_dense_np = raw["edge_feats"].astype(np.float32)
            if edge_feats_dense_np.shape[1:] != (MAX_NODES, MAX_NODES, EDGE_FEAT_DIM_V4):
                raise ValueError(f"Unexpected edge_feats shape: {edge_feats_dense_np.shape}")
            if not np.isfinite(edge_feats_dense_np).all():
                raise ValueError("Non-finite values in edge_feats")
        else:
            raise ValueError("v4 ops_pointer dataset requires graph_edge_feats+graph_id or edge_feats")
        edge_feature_names = (
            [str(v) for v in raw["edge_feature_names"].tolist()]
            if "edge_feature_names" in raw.files
            else list(DEFAULT_EDGE_FEATURE_NAMES_V4)
        )

    print(
        f"Training {schema_name} (N={exp_ndim}, G={exp_gdim}, E={e_dim}, d={d}, H={n_heads}, ff={ff_dim}, "
        f"L={loop_steps}, step_emb={use_step_emb}, erm={erm_prob}) on {device}",
        flush=True,
    )

    if nf.shape[1:] != (MAX_NODES, exp_ndim) or g_dim != exp_gdim:
        raise ValueError(f"Unexpected shapes: node_feats={nf.shape} global_feats={gf.shape}")
    if not (np.isfinite(nf).all() and np.isfinite(gf).all() and np.isfinite(nm).all()):
        raise ValueError("Non-finite values in ops_pointer dataset")

    default_tn = DEFAULT_TASK_NAMES_V2[:num_tasks] if has_v2_tasks else DEFAULT_TASK_NAMES_V1
    task_names = (
        [str(v) for v in raw["task_names"].tolist()]
        if "task_names" in raw.files
        else list(default_tn)
    )
    if len(task_names) != num_tasks:
        raise ValueError(f"task_names length {len(task_names)} != y_node cols {num_tasks}")
    reinforce_names = (
        [str(v) for v in raw["reinforce_names"].tolist()]
        if "reinforce_names" in raw.files
        else list(DEFAULT_REINFORCE_NAMES)
    )
    node_feature_names = (
        [str(v) for v in raw["node_feature_names"].tolist()]
        if "node_feature_names" in raw.files
        else [f"nf{i}" for i in range(n_dim)]
    )
    global_feature_names = (
        [str(v) for v in raw["global_feature_names"].tolist()]
        if "global_feature_names" in raw.files
        else [f"gf{i}" for i in range(g_dim)]
    )

    tr_m = split == 0
    va_m = split == 1
    if not tr_m.any() or not va_m.any():
        raise ValueError("ops_pointer dataset requires both train (split=0) and val (split=1) rows")

    # Train-only normalization computed strictly over valid (unmasked) nodes!
    # Constant columns use inv_std=1.0 to avoid 1000x OOD spikes; actively masked
    # enemy_race_known_flag uses symmetric {-1,+1} scaling (mean=0.5, inv_std=2.0).
    tr_valid_nodes = nm[tr_m] > 0.5
    if not tr_valid_nodes.any():
        raise ValueError("No valid nodes found in train split")
    nf_tr_valid = nf[tr_m][tr_valid_nodes]
    node_mean = nf_tr_valid.mean(axis=0).astype(np.float32)
    n_std = nf_tr_valid.std(axis=0).astype(np.float32)
    node_inv_std = (1.0 / np.where(n_std < 1e-3, 1.0, n_std)).astype(np.float32)
    global_mean = gf[tr_m].mean(axis=0).astype(np.float32)
    g_std = gf[tr_m].std(axis=0).astype(np.float32)
    global_inv_std = (1.0 / np.where(g_std < 1e-3, 1.0, g_std)).astype(np.float32)
    if is_v3_plus and erm_prob > 0.0:
        global_mean[ENEMY_RACE_KNOWN_GLOBAL_COL_V3] = 0.5
        global_inv_std[ENEMY_RACE_KNOWN_GLOBAL_COL_V3] = 2.0
    if is_v6:
        # Exact identity scaling on canonical 9-way matchup one-hot (all-0 when Random unrevealed)
        global_mean[MATCHUP_GLOBAL_COL_START_V6:MATCHUP_GLOBAL_COL_END_V6] = 0.0
        global_inv_std[MATCHUP_GLOBAL_COL_START_V6:MATCHUP_GLOBAL_COL_END_V6] = 1.0

    xn_all = (((nf - node_mean) * node_inv_std) * nm[:, :, None]).astype(np.float32)
    xg_all = ((gf - global_mean) * global_inv_std).astype(np.float32)
    phase_all = _phase_buckets_array(tick_all, gf)
    if is_v4:
        phase_mult_ops = np.asarray([1.0, 1.05, 1.30 if is_v6 else 1.25, 1.45 if is_v6 else 1.35], dtype=np.float32)
        sw_v4 = phase_mult_ops[phase_all].copy()
        is_zerg = gf[:, 2] > 0.5
        sw_v4[is_zerg] *= 1.50
        tr_mean = float(sw_v4[tr_m].mean()) if tr_m.any() else 1.0
        if tr_mean > 1e-6:
            sw_v4[tr_m] /= tr_mean
        sw_v4[va_m] = 1.0
        sw_all = sw_v4
    else:
        sw_all = (
            np.where(tick_all >= 16128, float(late_weight), 1.0).astype(np.float32)
            if (tick_all is not None and float(late_weight) > 1.0)
            else np.ones((len(nf),), dtype=np.float32)
        )

    race_cols_g = (
        (*ENEMY_RACE_GLOBAL_COLS, ENEMY_RACE_KNOWN_GLOBAL_COL_V3, *range(MATCHUP_GLOBAL_COL_START_V6, MATCHUP_GLOBAL_COL_END_V6))
        if is_v6
        else ((*ENEMY_RACE_GLOBAL_COLS, ENEMY_RACE_KNOWN_GLOBAL_COL_V3) if is_v3_plus else ENEMY_RACE_GLOBAL_COLS)
    )
    g_noise_mask_np = np.ones((g_dim,), dtype=np.float32)
    if is_v6:
        g_noise_mask_np[:6] = 0.0
        g_noise_mask_np[ENEMY_RACE_KNOWN_GLOBAL_COL_V3] = 0.0
        g_noise_mask_np[MATCHUP_GLOBAL_COL_START_V6:MATCHUP_GLOBAL_COL_END_V6] = 0.0
    g_noise_mask_d = torch.from_numpy(g_noise_mask_np).to(device)
    race_cols_gt = torch.tensor(race_cols_g, dtype=torch.long, device=device)
    race_zero_gn = torch.tensor(
        [(0.0 - float(global_mean[c])) * float(global_inv_std[c]) for c in race_cols_g],
        dtype=torch.float32,
        device=device,
    )

    # Balanced class weights for reinforce mode computed strictly on train valid rows
    tr_rv_mask = tr_m & y_rval
    if tr_rv_mask.any():
        r_freq = np.bincount(y_reinf[tr_rv_mask], minlength=NUM_REINFORCE_MODES) / float(
            tr_rv_mask.sum()
        )
        rw_np = np.clip(
            1.0 / np.power(np.maximum(r_freq, 1e-3), float(reinforce_class_power)),
            0.4,
            float(reinforce_max_weight),
        )
        rw_t = torch.tensor(rw_np / rw_np.mean(), dtype=torch.float32, device=device)
    else:
        rw_t = torch.ones((NUM_REINFORCE_MODES,), dtype=torch.float32, device=device)

    xn_d = torch.from_numpy(xn_all).to(device)
    xg_d = torch.from_numpy(xg_all).to(device)
    nm_d = torch.from_numpy(nm).to(device)
    yn_d = torch.from_numpy(y_node).to(device)
    ynv_d = torch.from_numpy(y_nval).to(device)
    yr_d = torch.from_numpy(y_reinf).to(device)
    yrv_d = torch.from_numpy(y_rval).to(device)
    sw_d = torch.from_numpy(sw_all).to(device)
    ge_d = torch.from_numpy(graph_edge_feats_np).to(device) if graph_edge_feats_np is not None else None
    gid_d = torch.from_numpy(graph_id_np).to(device) if graph_id_np is not None else None
    ef_dense_d = torch.from_numpy(edge_feats_dense_np).to(device) if edge_feats_dense_np is not None else None

    def _batch_edges(idx_t: torch.Tensor) -> torch.Tensor | None:
        if not is_v4:
            return None
        if ge_d is not None and gid_d is not None:
            return ge_d[gid_d[idx_t]]
        assert ef_dense_d is not None
        return ef_dense_d[idx_t]

    def _row_edge_np(row_idx: int) -> np.ndarray | None:
        if not is_v4:
            return None
        if graph_edge_feats_np is not None and graph_id_np is not None:
            return graph_edge_feats_np[int(graph_id_np[row_idx])]
        assert edge_feats_dense_np is not None
        return edge_feats_dense_np[row_idx]

    tr_idx = torch.from_numpy(np.flatnonzero(tr_m)).to(device)
    va_idx = torch.from_numpy(np.flatnonzero(va_m)).to(device)

    net = LoopedOpsPointerNet(
        d=d,
        n_heads=n_heads,
        ff_dim=ff_dim,
        loop_steps=loop_steps,
        reinforce_h=reinforce_h,
        node_feat_dim=n_dim,
        global_feat_dim=g_dim,
        num_pointer_tasks=num_tasks,
        edge_feat_dim=e_dim,
        edge_h=edge_h,
        use_step_emb=use_step_emb,
        dropout=dropout,
    ).to(device)
    opt = torch.optim.AdamW(net.parameters(), lr=lr, weight_decay=weight_decay)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(
        opt, T_max=max(1, epochs), eta_min=lr * 0.05
    )

    step_w = [float(k + 1) / float(loop_steps * (loop_steps + 1) / 2) for k in range(loop_steps)]
    # Emphasize high-leverage rare tactical + info-gathering tasks evenly with main_push
    if is_v4:
        base_tw = [1.0, 1.55 if is_v6 else 1.4, 1.50 if is_v6 else 1.4, 1.3, 1.2, 0.8, 1.1, 1.5]
        task_loss_w = tuple(base_tw[:num_tasks] + [1.3] * max(0, num_tasks - len(base_tw)))
    else:
        base_tw = [1.0, 1.2, 1.3, 1.0, 1.2, 0.8]
        task_loss_w = tuple(base_tw + [1.3] * max(0, num_tasks - len(base_tw)))

    best_score = -1e9
    best_ep = 0
    best_state = copy.deepcopy(net.state_dict())
    ema_net = copy.deepcopy(net).eval() if is_v4 else None
    if ema_net is not None:
        for p_e in ema_net.parameters():
            p_e.requires_grad_(False)
    bs = min(batch_size, max(32, len(tr_idx)))

    for ep in range(1, epochs + 1):
        net.train()
        perm = tr_idx[torch.randperm(len(tr_idx), device=device)]
        for bi in perm.split(bs):
            b_xn = xn_d[bi]
            b_xg = xg_d[bi]
            b_nm = nm_d[bi]
            b_ef = _batch_edges(bi)
            if is_v4:
                b_xn = (b_xn + 0.035 * torch.randn_like(b_xn)) * b_nm.unsqueeze(-1)
                b_xg = b_xg + (0.05 * torch.randn_like(b_xg)) * g_noise_mask_d
                if b_ef is not None:
                    b_ef = b_ef + 0.06 * torch.randn_like(b_ef)
            if erm_prob > 0.0:
                rm_g = torch.rand((len(bi),), device=device) < erm_prob
                if rm_g.any():
                    b_xg = b_xg.clone()
                    b_xg[:, race_cols_gt] = torch.where(rm_g.unsqueeze(-1), race_zero_gn, b_xg[:, race_cols_gt])
            outs = net.forward_steps(b_xn, b_xg, b_nm, edge_feats=b_ef)
            loss = xg_d.new_zeros(())
            yn_b = yn_d[bi]
            ynv_b = ynv_d[bi]
            yr_b = yr_d[bi]
            yrv_b = yrv_d[bi]
            bsw = sw_d[bi]
            for wk, (nl, rl) in zip(step_w, outs):
                step_l = xg_d.new_zeros(())
                for t in range(num_tasks):
                    tm = ynv_b[:, t] & (yn_b[:, t] >= 0) & (yn_b[:, t] < MAX_NODES)
                    if tm.any():
                        tw_b = bsw[tm]
                        ce_t = F.cross_entropy(
                            nl[tm, t, :],
                            yn_b[tm, t],
                            label_smoothing=(0.05 if is_v4 else 0.02),
                            reduction="none",
                        )
                        step_l = step_l + task_loss_w[t] * (ce_t * tw_b).sum() / tw_b.sum().clamp_min(1e-6)
                if yrv_b.any():
                    rw_b = bsw[yrv_b]
                    ce_r = F.cross_entropy(
                        rl[yrv_b], yr_b[yrv_b], weight=rw_t, label_smoothing=0.02, reduction="none"
                    )
                    reinf_w = 2.2 if is_v4 else 1.0
                    step_l = step_l + reinf_w * (ce_r * rw_b).sum() / rw_b.sum().clamp_min(1e-6)
                loss = loss + wk * step_l

            opt.zero_grad(set_to_none=True)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(net.parameters(), 2.0)
            opt.step()
            if ema_net is not None:
                with torch.no_grad():
                    for p_e, p_s in zip(ema_net.parameters(), net.parameters()):
                        p_e.data.lerp_(p_s.data, 0.01)
        sched.step()

        eval_net = ema_net if (ema_net is not None and ep >= 4) else net
        eval_net.eval()
        with torch.no_grad():
            nl_chunks: list[np.ndarray] = []
            rl_chunks: list[np.ndarray] = []
            for s in range(0, len(va_idx), 4096):
                b = va_idx[s : s + 4096]
                nl_v, rl_v = eval_net(xn_d[b], xg_d[b], nm_d[b], edge_feats=_batch_edges(b))
                nl_chunks.append(nl_v.cpu().numpy())
                rl_chunks.append(rl_v.cpu().numpy())
            nl_va = np.concatenate(nl_chunks, axis=0)
            rl_va = np.concatenate(rl_chunks, axis=0)

        t_accs: list[float] = []
        for t in range(num_tasks):
            tm = y_nval[va_m, t] & (y_node[va_m, t] >= 0)
            if tm.any():
                t_accs.append(float((nl_va[tm, t, :].argmax(axis=1) == y_node[va_m, t][tm]).mean()))
        mean_t_acc = float(np.mean(t_accs)) if t_accs else 0.0
        rm = y_rval[va_m]
        r_f1 = macro_f1(y_reinf[va_m][rm], rl_va[rm].argmax(axis=1), NUM_REINFORCE_MODES)[0] if rm.any() else 0.0
        v4_diag = ""
        if is_v4:
            z_va = gf[va_m, 2] > 0.5
            z_accs = []
            for t in range(num_tasks):
                tm = z_va & y_nval[va_m, t] & (y_node[va_m, t] >= 0)
                if tm.any():
                    z_accs.append(float((nl_va[tm, t, :].argmax(axis=1) == y_node[va_m, t][tm]).mean()))
            zerg_t1 = float(np.mean(z_accs)) if z_accs else mean_t_acc
            pb_va_ep = phase_all[va_m]
            m15_ep = pb_va_ep == 3
            l15_accs = []
            for t in (1, 2, 7):
                if t < num_tasks:
                    tm = m15_ep & y_nval[va_m, t] & (y_node[va_m, t] >= 0)
                    if tm.any():
                        l15_accs.append(float((nl_va[tm, t, :].argmax(axis=1) == y_node[va_m, t][tm]).mean()))
            l15_t1 = float(np.mean(l15_accs)) if l15_accs else mean_t_acc
            rm10 = (pb_va_ep == 2) & rm
            r10_acc = float((rl_va[rm10].argmax(axis=1) == y_reinf[va_m][rm10]).mean()) if rm10.any() else r_f1
            sel_score = 0.40 * mean_t_acc + 0.25 * zerg_t1 + 0.15 * l15_t1 + 0.10 * r_f1 + 0.10 * r10_acc
            v4_diag = f" zerg={100 * zerg_t1:5.2f}% l15={100 * l15_t1:5.2f}% r10={100 * r10_acc:5.2f}%"
        else:
            sel_score = 0.75 * mean_t_acc + 0.25 * r_f1
        if sel_score > best_score:
            best_score = sel_score
            best_ep = ep
            best_state = copy.deepcopy(eval_net.state_dict())
        if ep in (1, 5, 10, 15, 20, epochs):
            print(
                f"OpsPointer Ep {ep:2d}/{epochs} | mean_node_top1={100 * mean_t_acc:5.2f}% "
                f"reinf_f1={r_f1:.4f}{v4_diag} score={sel_score:.4f}",
                flush=True,
            )

    net.load_state_dict(best_state)
    net.eval()
    print(f"Selected OpsPointer checkpoint epoch={best_ep} (score={best_score:.4f})", flush=True)

    # Validation logits for post-hoc temperature calibration & honest evaluation
    with torch.no_grad():
        nl_chunks = []
        rl_chunks = []
        for s in range(0, len(va_idx), 4096):
            b = va_idx[s : s + 4096]
            nl_v, rl_v = net(xn_d[b], xg_d[b], nm_d[b], edge_feats=_batch_edges(b))
            nl_chunks.append(nl_v.cpu().numpy())
            rl_chunks.append(rl_v.cpu().numpy())
        nl_va = np.concatenate(nl_chunks, axis=0)
        rl_va = np.concatenate(rl_chunks, axis=0)

    pointer_temps: list[float] = []
    for t in range(num_tasks):
        tm = y_nval[va_m, t] & (y_node[va_m, t] >= 0)
        pointer_temps.append(
            fit_temperature_masked_ce(nl_va[tm, t, :], y_node[va_m, t][tm], nm[va_m][tm])
            if tm.any()
            else 1.0
        )
    rm_va = y_rval[va_m]
    reinforce_temp = (
        fit_temperature_masked_ce(
            rl_va[rm_va], y_reinf[va_m][rm_va], min_temp=(0.50 if is_v4 else 0.25), max_temp=(6.0 if is_v4 else 5.0)
        )
        if rm_va.any()
        else 1.0
    )

    calibration: dict[str, Any] = {
        "pointer_temps": pointer_temps,
        "reinforce_temp": reinforce_temp,
    }
    if is_v4:
        pb_va = phase_all[va_m]
        phase_pointer_temps: list[list[float]] = []
        phase_reinforce_temps: list[float] = []
        for b in range(NUM_PHASE_BUCKETS):
            bm = pb_va == b
            pt_row: list[float] = []
            for t in range(num_tasks):
                tm = bm & y_nval[va_m, t] & (y_node[va_m, t] >= 0)
                if int(tm.sum()) >= 20:
                    pt_row.append(
                        fit_temperature_masked_ce(
                            nl_va[tm, t, :], y_node[va_m, t][tm], nm[va_m][tm], min_temp=0.50, max_temp=6.0
                        )
                    )
                else:
                    pt_row.append(pointer_temps[t])
            phase_pointer_temps.append(pt_row)
            rm_b = bm & rm_va
            if int(rm_b.sum()) >= 20:
                phase_reinforce_temps.append(
                    fit_temperature_masked_ce(
                        rl_va[rm_b], y_reinf[va_m][rm_b], min_temp=0.50, max_temp=6.0
                    )
                )
            else:
                phase_reinforce_temps.append(reinforce_temp)
        calibration["phase_pointer_temps"] = phase_pointer_temps
        calibration["phase_reinforce_temps"] = phase_reinforce_temps
        if is_v6:
            mu_va = _matchup_indices_from_gf(gf[va_m])
            pt_ph_arr = np.asarray(phase_pointer_temps, dtype=np.float32)
            rt_ph_arr = np.asarray(phase_reinforce_temps, dtype=np.float32)
            mu_ptr_t: list[list[float]] = []
            mu_ptr_thr: list[list[float]] = []
            mu_reinf_t: list[float] = []
            mu_reinf_br: list[list[float]] = []
            global_rb = (
                [round(float((y_reinf[va_m][rm_va] == c).mean()), 5) for c in range(NUM_REINFORCE_MODES)]
                if rm_va.any()
                else [round(1.0 / NUM_REINFORCE_MODES, 5)] * NUM_REINFORCE_MODES
            )
            for m in range(NUM_MATCHUPS):
                mm = mu_va == m
                mt_row: list[float] = []
                mthr_row: list[float] = []
                for t in range(num_tasks):
                    tm = mm & y_nval[va_m, t] & (y_node[va_m, t] >= 0)
                    if int(tm.sum()) >= 25:
                        nl_pb = nl_va[tm, t, :] / np.maximum(pt_ph_arr[pb_va[tm], t][:, None], 1e-4)
                        mt = fit_temperature_masked_ce(
                            nl_pb, y_node[va_m, t][tm], nm[va_m][tm], min_temp=0.50, max_temp=2.50
                        )
                        mt_row.append(mt)
                        m_valid = nm[va_m][tm] > 0.5
                        sc_fin = np.where(m_valid, nl_pb / max(mt, 1e-4), -1e9)
                        pr_fin = _np_softmax(sc_fin)
                        pr_fin = np.where(m_valid, pr_fin, 0.0)
                        mthr_row.append(_fit_calibrated_pointer_conf_threshold(pr_fin, y_node[va_m, t][tm]))
                    else:
                        mt_row.append(1.0)
                        mthr_row.append(0.45)
                mu_ptr_t.append(mt_row)
                mu_ptr_thr.append(mthr_row)
                rm_m = mm & rm_va
                if int(rm_m.sum()) >= 25:
                    rl_pb = rl_va[rm_m] / np.maximum(rt_ph_arr[pb_va[rm_m]][:, None], 1e-4)
                    mu_reinf_t.append(
                        fit_temperature_masked_ce(rl_pb, y_reinf[va_m][rm_m], min_temp=0.50, max_temp=2.50)
                    )
                    mu_reinf_br.append(
                        [round(float((y_reinf[va_m][rm_m] == c).mean()), 5) for c in range(NUM_REINFORCE_MODES)]
                    )
                else:
                    mu_reinf_t.append(1.0)
                    mu_reinf_br.append(list(global_rb))
            calibration["matchup_pointer_temps"] = mu_ptr_t
            calibration["matchup_reinforce_temps"] = mu_reinf_t
            calibration["matchup_pointer_calibrated_thresholds"] = mu_ptr_thr
            calibration["matchup_reinforce_base_rates"] = mu_reinf_br

    weights_doc: dict[str, Any] = {
        "node_fc": _export_linear(net.node_fc, 6),
        "node_ln": _export_ln(net.node_ln, 6),
        "attn_ln": _export_ln(net.attn_ln, 6),
        "attn_qkv": _export_linear(net.attn_qkv, 6),
        "attn_proj": _export_linear(net.attn_proj, 6),
        "ffn_ln": _export_ln(net.ffn_ln, 6),
        "ffn_fc1": _export_linear(net.ffn_fc1, 6),
        "ffn_fc2": _export_linear(net.ffn_fc2, 6),
        "pointer_head": _export_linear(net.pointer_head, 6),
        "reinforce_fc": _export_linear(net.reinforce_fc, 6),
        "reinforce_ln": _export_ln(net.reinforce_ln, 6),
        "reinforce_head": _export_linear(net.reinforce_head, 6),
    }
    if is_v4 and net.edge_fc1 is not None and net.edge_fc2 is not None:
        weights_doc["edge_fc1"] = _export_linear(net.edge_fc1, 6)
        weights_doc["edge_fc2"] = _export_linear(net.edge_fc2, 6)
    if net.step_emb is not None:
        weights_doc["step_emb"] = _round_list(net.step_emb.detach().cpu().numpy(), 6)

    dims_doc: dict[str, Any] = {
        "d": net.d,
        "n_heads": net.n_heads,
        "ff_dim": net.ff_dim,
        "loop_steps": net.loop_steps,
        "reinforce_h": net.reinforce_h,
    }
    extra_meta: dict[str, Any] = {}
    if is_v4:
        dims_doc["edge_h"] = net.edge_h
        extra_meta["edge_feat_dim"] = e_dim
        extra_meta["edge_feature_names"] = edge_feature_names
    if is_v6:
        extra_meta["matchup_names"] = list(MATCHUP_NAMES_V6)

    bundle: dict[str, Any] = {
        "schema": schema_ver,
        "name": schema_name,
        "step_loops": STEP_LOOPS,
        "max_nodes": MAX_NODES,
        "node_feat_dim": n_dim,
        "global_feat_dim": g_dim,
        **extra_meta,
        "node_feature_names": node_feature_names,
        "global_feature_names": global_feature_names,
        "task_names": task_names,
        "reinforce_names": reinforce_names,
        "dims": dims_doc,
        "norm": {
            "node_mean": _round_list(node_mean, 6),
            "node_inv_std": _round_list(node_inv_std, 6),
            "global_mean": _round_list(global_mean, 6),
            "global_inv_std": _round_list(global_inv_std, 6),
        },
        "weights": weights_doc,
        "calibration": calibration,
    }
    validate_ops_bundle(bundle)

    out_dir.mkdir(parents=True, exist_ok=True)
    model_path = out_dir / (
        "ops_pointer_v6.json"
        if is_v6
        else (
            "ops_pointer_v5.json"
            if is_v5
            else (
                "ops_pointer_v4.json"
                if is_v4
                else ("ops_pointer_v3.json" if is_v3 else ("ops_pointer_v2.json" if is_v2 else "ops_pointer_v1.json"))
            )
        )
    )
    model_bytes = (
        json.dumps(bundle, separators=(",", ":"), allow_nan=False) + "\n"
    ).encode("utf-8")
    model_path.write_bytes(model_bytes)
    model_sha = hashlib.sha256(model_bytes).hexdigest()

    # Build 30 deterministic golden vectors spanning varied active node counts (testing mask padding!)
    reloaded = load_ops_net_from_bundle(bundle).eval()
    va_global = np.flatnonzero(va_m)
    rng = np.random.default_rng(seed + 29)
    n_cnts = nm[va_global].sum(axis=1)
    # Prioritize diverse node counts including masked (< 16) graphs
    masked_pool = va_global[n_cnts < MAX_NODES]
    full_pool = va_global[n_cnts >= MAX_NODES]
    chosen_g: list[int] = []
    if len(masked_pool) > 0:
        pick_m = rng.choice(masked_pool, size=min(20, len(masked_pool)), replace=False)
        chosen_g.extend(int(v) for v in pick_m)
    rem = max(0, 30 - len(chosen_g))
    if rem > 0 and len(full_pool) > 0:
        pick_f = rng.choice(full_pool, size=min(rem, len(full_pool)), replace=False)
        chosen_g.extend(int(v) for v in pick_f)
    if len(chosen_g) < min(30, len(va_global)):
        used = set(chosen_g)
        extra = [int(v) for v in rng.permutation(va_global) if int(v) not in used]
        chosen_g.extend(extra[: min(30, len(va_global)) - len(chosen_g)])

    n_mean_t = torch.tensor(bundle["norm"]["node_mean"], dtype=torch.float32)
    n_inv_t = torch.tensor(bundle["norm"]["node_inv_std"], dtype=torch.float32)
    g_mean_t = torch.tensor(bundle["norm"]["global_mean"], dtype=torch.float32)
    g_inv_t = torch.tensor(bundle["norm"]["global_inv_std"], dtype=torch.float32)
    pt_t = torch.tensor(pointer_temps, dtype=torch.float32)

    golden_cases: list[dict[str, Any]] = []
    max_diff = 0.0
    for idx_g in chosen_g:
        nf_i = nf[idx_g]
        gf_i = gf[idx_g]
        nm_i = nm[idx_g]
        ef_i = _row_edge_np(idx_g)
        ref = reference_ops_forward(bundle, nf_i, gf_i, nm_i, edge_feats_raw=ef_i)
        with torch.no_grad():
            nm_t = torch.from_numpy(nm_i).unsqueeze(0)
            xn_t = (((torch.from_numpy(nf_i) - n_mean_t) * n_inv_t) * nm_t[0].unsqueeze(-1)).unsqueeze(0)
            xg_t = ((torch.from_numpy(gf_i) - g_mean_t) * g_inv_t).unsqueeze(0)
            ef_t = torch.from_numpy(ef_i).unsqueeze(0) if ef_i is not None else None
            nl_p, rl_p = reloaded(xn_t, xg_t, nm_t, edge_feats=ef_t)
            valid_np = nm_i > 0.5
            nl_ref = np.asarray(ref["node_logits"], dtype=np.float32)
            np_ref = np.asarray(ref["node_probs"], dtype=np.float32)
            pb_g = _phase_bucket_from_log_tick(float(gf_i[6]))
            mu_g = _matchup_idx_from_gf_row(gf_i) if is_v6 else -1
            pt_use = (
                torch.tensor(calibration["phase_pointer_temps"][pb_g], dtype=torch.float32)
                if is_v4
                else pt_t
            )
            if mu_g >= 0 and calibration.get("matchup_pointer_temps") is not None:
                pt_use = pt_use * torch.tensor(calibration["matchup_pointer_temps"][mu_g], dtype=torch.float32)
            rt_use = (
                float(calibration["phase_reinforce_temps"][pb_g])
                if is_v4
                else float(reinforce_temp)
            )
            if mu_g >= 0 and calibration.get("matchup_reinforce_temps") is not None:
                rt_use *= float(calibration["matchup_reinforce_temps"][mu_g])
            if valid_np.any():
                d_nl = float(np.max(np.abs(nl_ref[:, valid_np] - nl_p[0, :, valid_np].numpy())))
                scaled = (nl_p[0] / pt_use.unsqueeze(-1)).masked_fill(nm_t[0].unsqueeze(0) <= 0.5, -1e9)
                probs_pt = F.softmax(scaled, dim=-1).numpy()
                probs_pt[:, ~valid_np] = 0.0
                d_np = float(np.max(np.abs(np_ref - probs_pt)))
            else:
                d_nl = 0.0
                d_np = float(np.max(np.abs(np_ref)))
            d_rl = float(np.max(np.abs(np.asarray(ref["reinforce_logits"]) - rl_p[0].numpy())))
            d_rp = float(
                np.max(
                    np.abs(
                        np.asarray(ref["reinforce_probs"])
                        - F.softmax(rl_p[0] / rt_use, dim=-1).numpy()
                    )
                )
            )
            max_diff = max(max_diff, d_nl, d_np, d_rl, d_rp)

        g_case: dict[str, Any] = {
            "active_nodes": int((nm_i > 0.5).sum()),
            "node_feats": [[round(float(v), 6) for v in row] for row in nf_i],
            "global_feats": [round(float(v), 6) for v in gf_i],
            "node_mask": [round(float(v), 1) for v in nm_i],
            "expected": ref,
        }
        if ef_i is not None:
            g_case["edge_feats"] = _round_list(ef_i, 6)
        golden_cases.append(g_case)

    # For schema=6, also include 2 unrevealed-Random fallback golden cases (all-0 matchup cols)
    if is_v6 and len(chosen_g) >= 2:
        for idx_g in chosen_g[:2]:
            nf_i = nf[idx_g]
            gf_u = gf[idx_g].copy()
            gf_u[3:6] = 0.0
            gf_u[ENEMY_RACE_KNOWN_GLOBAL_COL_V3] = 0.0
            gf_u[MATCHUP_GLOBAL_COL_START_V6:MATCHUP_GLOBAL_COL_END_V6] = 0.0
            nm_i = nm[idx_g]
            ef_i = _row_edge_np(idx_g)
            ref_u = reference_ops_forward(bundle, nf_i, gf_u, nm_i, edge_feats_raw=ef_i)
            with torch.no_grad():
                nm_t = torch.from_numpy(nm_i).unsqueeze(0)
                xn_t = (((torch.from_numpy(nf_i) - n_mean_t) * n_inv_t) * nm_t[0].unsqueeze(-1)).unsqueeze(0)
                xg_t = ((torch.from_numpy(gf_u) - g_mean_t) * g_inv_t).unsqueeze(0)
                ef_t = torch.from_numpy(ef_i).unsqueeze(0) if ef_i is not None else None
                nl_p, rl_p = reloaded(xn_t, xg_t, nm_t, edge_feats=ef_t)
                valid_np = nm_i > 0.5
                pb_u = _phase_bucket_from_log_tick(float(gf_u[6]))
                pt_u = torch.tensor(calibration["phase_pointer_temps"][pb_u], dtype=torch.float32)
                rt_u = float(calibration["phase_reinforce_temps"][pb_u])
                if valid_np.any():
                    scaled_u = (nl_p[0] / pt_u.unsqueeze(-1)).masked_fill(nm_t[0].unsqueeze(0) <= 0.5, -1e9)
                    probs_pu = F.softmax(scaled_u, dim=-1).numpy()
                    probs_pu[:, ~valid_np] = 0.0
                    max_diff = max(max_diff, float(np.max(np.abs(np.asarray(ref_u["node_probs"], dtype=np.float32) - probs_pu))))
                max_diff = max(
                    max_diff,
                    float(
                        np.max(
                            np.abs(
                                np.asarray(ref_u["reinforce_probs"], dtype=np.float32)
                                - F.softmax(rl_p[0] / rt_u, dim=-1).numpy()
                            )
                        )
                    ),
                )
            gu_case: dict[str, Any] = {
                "source": "random_unrevealed",
                "active_nodes": int((nm_i > 0.5).sum()),
                "node_feats": [[round(float(v), 6) for v in row] for row in nf_i],
                "global_feats": [round(float(v), 6) for v in gf_u],
                "node_mask": [round(float(v), 1) for v in nm_i],
                "expected": ref_u,
            }
            if ef_i is not None:
                gu_case["edge_feats"] = _round_list(ef_i, 6)
            golden_cases.append(gu_case)

    if not golden_cases or max_diff > 1e-4:
        raise RuntimeError(
            f"OpsPointer golden parity failed: cases={len(golden_cases)} max_diff={max_diff}"
        )

    golden_doc = {
        "schema": schema_ver,
        "name": schema_name,
        "model_sha256": model_sha,
        "pytorch_numpy_max_abs_diff": max_diff,
        "cases": golden_cases,
    }
    golden_bytes = (json.dumps(golden_doc, indent=2, allow_nan=False) + "\n").encode("utf-8")
    (out_dir / "golden_vectors.json").write_bytes(golden_bytes)
    golden_sha = hashlib.sha256(golden_bytes).hexdigest()

    # Comprehensive validation evaluation
    task_eval: dict[str, Any] = {}
    nm_va = nm[va_m]
    for t, tname in enumerate(task_names):
        tm = y_nval[va_m, t] & (y_node[va_m, t] >= 0)
        if not tm.any():
            task_eval[tname] = {"rows": 0}
            continue
        yt_s = y_node[va_m, t][tm]
        lt_s = nl_va[tm, t, :]
        m_s = nm_va[tm] > 0.5
        lt_cal = np.where(m_s, lt_s / pointer_temps[t], -1e9)
        probs = _np_softmax(lt_cal)
        probs = np.where(m_s, probs, 0.0)
        top2 = np.argsort(lt_cal, axis=1)[:, -2:]
        top3 = np.argsort(lt_cal, axis=1)[:, -3:]
        nll = float(
            F.cross_entropy(torch.from_numpy(lt_cal.astype(np.float32)), torch.from_numpy(yt_s)).item()
        )
        task_eval[tname] = {
            "rows": int(tm.sum()),
            "top1_acc": round(float((top2[:, -1] == yt_s).mean()), 5),
            "top2_acc": round(float(((top2[:, -1] == yt_s) | (top2[:, -2] == yt_s)).mean()), 5),
            "top3_acc": round(
                float(((top3[:, -1] == yt_s) | (top3[:, -2] == yt_s) | (top3[:, -3] == yt_s)).mean()),
                5,
            ),
            "nll_cal": round(nll, 5),
            "ece_cal": round(multiclass_ece(yt_s, probs), 5),
            "temp": pointer_temps[t],
        }

    reinf_eval: dict[str, Any] = {"rows": int(rm_va.sum())}
    if rm_va.any():
        yr_s = y_reinf[va_m][rm_va]
        rl_cal = rl_va[rm_va] / reinforce_temp
        rp = _np_softmax(rl_cal)
        rf1, r_per_f1 = macro_f1(yr_s, rp.argmax(axis=1), NUM_REINFORCE_MODES)
        reinf_eval.update(
            {
                "acc": round(float((rp.argmax(axis=1) == yr_s).mean()), 5),
                "macro_f1": round(rf1, 5),
                "per_class_f1": dict(zip(reinforce_names, r_per_f1)),
                "ece_cal": round(multiclass_ece(yr_s, rp), 5),
                "temp": reinforce_temp,
            }
        )

    # Name-indexed counterfactual spatial probes (aligned with canonical pro_ops_extract.py layout!)
    counterfactual_probes: dict[str, float] = {}
    nf_col = {name: i for i, name in enumerate(node_feature_names)}
    gf_col = {name: i for i, name in enumerate(global_feature_names)}
    with torch.no_grad():
        sub_idx = va_global[: min(2048, len(va_global))]
        nf_sub = nf[sub_idx].copy()
        gf_sub = gf[sub_idx].copy()
        nm_sub = nm[sub_idx].copy()
        ok_m = (nm_sub[:, 1] > 0.5) & (nm_sub[:, 3] > 0.5)
        if ok_m.any():
            nf0 = nf_sub[ok_m].copy()
            gf0 = gf_sub[ok_m].copy()
            nm0 = nm_sub[ok_m].copy()
            ef0_t = (
                _batch_edges(torch.from_numpy(sub_idx[ok_m]).to(device))
                if is_v4
                else None
            )

            def _run_probe(
                nf_in: np.ndarray, gf_in: np.ndarray | None = None
            ) -> tuple[np.ndarray, np.ndarray]:
                xn_p = (((nf_in - node_mean) * node_inv_std) * nm0[:, :, None]).astype(np.float32)
                gf_use = gf0 if gf_in is None else gf_in
                xg_p = ((gf_use - global_mean) * global_inv_std).astype(np.float32)
                nl_p, rl_p = net(
                    torch.from_numpy(xn_p).to(device),
                    torch.from_numpy(xg_p).to(device),
                    torch.from_numpy(nm0).to(device),
                    edge_feats=ef0_t,
                )
                return F.softmax(nl_p, dim=-1).cpu().numpy(), F.softmax(rl_p / reinforce_temp, dim=-1).cpu().numpy()

            c_own_b = nf_col.get("node_type_own_base", 0)
            c_en_b = nf_col.get("node_type_enemy_base", 1)
            c_neu_b = nf_col.get("node_type_neutral_exp", 2)
            c_en_army = nf_col.get("seen_enemy_army_val_near", 9)
            c_t_scout = nf_col.get("time_since_scouted_norm", 14)
            c_rec_atk = nf_col.get("recently_attacked_flag", 15)
            c_rem_min = nf_col.get("remaining_minerals_frac", 17)
            c_runby = nf_col.get("runby_exposure_score", 18)
            c_en_tr = nf_col.get("seen_enemy_transit_here_flag", 25)
            c_rem_gas = nf_col.get("remaining_gas_frac")
            c_val_adv = nf_col.get("node_local_val_adv")

            # Probe 1: exposed enemy_nat (slot 3) vs fortified -> lifts runby_target (task 2)
            nf_exp = nf0.copy()
            nf_exp[:, 3, c_own_b] = 0.0
            nf_exp[:, 3, c_en_b] = 1.0
            nf_exp[:, 3, c_neu_b] = 0.0
            nf_exp[:, 3, c_en_army] = 0.0
            nf_exp[:, 3, c_runby] = 1.5
            if c_val_adv is not None:
                nf_exp[:, 3, c_val_adv] = 0.5
            nf_fort = nf0.copy()
            nf_fort[:, 3, c_own_b] = 0.0
            nf_fort[:, 3, c_en_b] = 1.0
            nf_fort[:, 3, c_neu_b] = 0.0
            nf_fort[:, 3, c_en_army] = 1.0
            nf_fort[:, 3, c_runby] = 0.0
            if c_val_adv is not None:
                nf_fort[:, 3, c_val_adv] = -0.5
            p_exp, _ = _run_probe(nf_exp)
            p_fort, _ = _run_probe(nf_fort)
            counterfactual_probes["exposed_nat_delta_p_runby_slot3"] = round(
                float((p_exp[:, 2, 3] - p_fort[:, 2, 3]).mean()), 4
            )

            # Probe 2: enemy army attacking own_nat (slot 1) vs quiet -> lifts defend_anchor (task 4)
            nf_atk = nf0.copy()
            nf_atk[:, 1, c_own_b] = 1.0
            nf_atk[:, 1, c_en_b] = 0.0
            nf_atk[:, 1, c_en_army] = 0.8
            nf_atk[:, 1, c_rec_atk] = 1.0
            if c_val_adv is not None:
                nf_atk[:, 1, c_val_adv] = -0.6
            nf_quiet = nf0.copy()
            nf_quiet[:, 1, c_own_b] = 1.0
            nf_quiet[:, 1, c_en_b] = 0.0
            nf_quiet[:, 1, c_en_army] = 0.0
            nf_quiet[:, 1, c_rec_atk] = 0.0
            if c_val_adv is not None:
                nf_quiet[:, 1, c_val_adv] = 0.2
            p_atk, _ = _run_probe(nf_atk)
            p_quiet, _ = _run_probe(nf_quiet)
            counterfactual_probes["attacked_own_nat_delta_p_defend_slot1"] = round(
                float((p_atk[:, 4, 1] - p_quiet[:, 4, 1]).mean()), 4
            )

            # Probe 3: enemy transit (Nydus/Prism/Medivac) in own_main (slot 0) -> lifts defend_anchor
            nf_nyd = nf0.copy()
            nf_nyd[:, 0, c_own_b] = 1.0
            nf_nyd[:, 0, c_en_tr] = 1.0
            nf_nyd[:, 0, c_rec_atk] = 1.0
            nf_cln = nf0.copy()
            nf_cln[:, 0, c_own_b] = 1.0
            nf_cln[:, 0, c_en_tr] = 0.0
            nf_cln[:, 0, c_rec_atk] = 0.0
            p_nyd, _ = _run_probe(nf_nyd)
            p_cln, _ = _run_probe(nf_cln)
            counterfactual_probes["enemy_transit_own_main_delta_p_defend_slot0"] = round(
                float((p_nyd[:, 4, 0] - p_cln[:, 4, 0]).mean()), 4
            )

            # Probe 4 (v2/v3): stale enemy_main (slot 2) lifts active_recon_target (task 6) -> slot 2!
            if has_v2_tasks and num_tasks >= 7 and bool((nm0[:, 2] > 0.5).all()):
                c_g_mf = gf_col.get("enemy_main_freshness", 12)
                c_g_ps = gf_col.get("phase_norm_main_staleness")
                nf_st = nf0.copy()
                gf_st = gf0.copy()
                nf_st[:, 2, c_t_scout] = 1.0
                gf_st[:, c_g_mf] = 0.0
                if c_g_ps is not None:
                    gf_st[:, c_g_ps] = 1.0
                nf_fr = nf0.copy()
                gf_fr = gf0.copy()
                nf_fr[:, 2, c_t_scout] = 0.0
                gf_fr[:, c_g_mf] = 1.0
                if c_g_ps is not None:
                    gf_fr[:, c_g_ps] = 0.0
                p_st, _ = _run_probe(nf_st, gf_st)
                p_fr, _ = _run_probe(nf_fr, gf_fr)
                counterfactual_probes["stale_enemy_main_delta_p_recon_slot2"] = round(
                    float((p_st[:, 6, 2] - p_fr[:, 6, 2]).mean()), 4
                )
                if num_tasks >= 8 and bool((nm0[:, 4] > 0.5).all()):
                    # Probe 5 (v2/v3): fresh mineral+gas neutral outer expansion (slot 4) lifts next_expand
                    nf_fe = nf0.copy()
                    nf_fe[:, 4, c_own_b] = 0.0
                    nf_fe[:, 4, c_en_b] = 0.0
                    nf_fe[:, 4, c_neu_b] = 1.0
                    nf_fe[:, 4, c_rem_min] = 1.0
                    if c_rem_gas is not None:
                        nf_fe[:, 4, c_rem_gas] = 1.0
                    nf_de = nf0.copy()
                    nf_de[:, 4, c_own_b] = 0.0
                    nf_de[:, 4, c_en_b] = 0.0
                    nf_de[:, 4, c_neu_b] = 1.0
                    nf_de[:, 4, c_rem_min] = 0.0
                    if c_rem_gas is not None:
                        nf_de[:, 4, c_rem_gas] = 0.0
                    p_fe, _ = _run_probe(nf_fe)
                    p_de, _ = _run_probe(nf_de)
                    counterfactual_probes["fresh_exp_delta_p_next_expand_slot4"] = round(
                        float((p_fe[:, 7, 4] - p_de[:, 7, 4]).mean()), 4
                    )

            # Probe 6 (v3): mobile harass vs siege-heavy army composition -> reinforce stream/batch_hold
            if is_v3 and "own_mobile_harass_frac" in gf_col and "own_siege_heavy_frac" in gf_col:
                c_mh = gf_col["own_mobile_harass_frac"]
                c_sh = gf_col["own_siege_heavy_frac"]
                gf_mh = gf0.copy()
                gf_mh[:, c_mh] = 0.8
                gf_mh[:, c_sh] = 0.0
                gf_sh = gf0.copy()
                gf_sh[:, c_mh] = 0.0
                gf_sh[:, c_sh] = 0.8
                _, r_mh = _run_probe(nf0, gf_mh)
                _, r_sh = _run_probe(nf0, gf_sh)
                counterfactual_probes["harass_minus_siege_delta_p_stream"] = round(
                    float((r_mh[:, 0] - r_sh[:, 0]).mean()), 4
                )

    def _eval_ops_slice(sl_mask: np.ndarray) -> dict[str, Any]:
        if int(sl_mask.sum()) < 20:
            return {"rows": int(sl_mask.sum())}
        t_top1s: dict[str, float] = {}
        valid_vals: list[float] = []
        for t, tname in enumerate(task_names):
            tm = sl_mask & y_nval[va_m, t] & (y_node[va_m, t] >= 0)
            if int(tm.sum()) < 10:
                continue
            yt_s = y_node[va_m, t][tm]
            lt_s = np.where(nm_va[tm] > 0.5, nl_va[tm, t, :] / pointer_temps[t], -1e9)
            acc = float((lt_s.argmax(axis=1) == yt_s).mean())
            t_top1s[tname] = round(acc, 5)
            valid_vals.append(acc)
        rm_s = sl_mask & rm_va
        rf1_s = (
            round(
                macro_f1(
                    y_reinf[va_m][rm_s],
                    (rl_va[rm_s] / reinforce_temp).argmax(axis=1),
                    NUM_REINFORCE_MODES,
                )[0],
                5,
            )
            if int(rm_s.sum()) >= 20
            else -1.0
        )
        return {
            "rows": int(sl_mask.sum()),
            "mean_task_top1": round(float(np.mean(valid_vals)) if valid_vals else 0.0, 5),
            "task_top1": t_top1s,
            "reinforce_macro_f1": rf1_s,
        }

    val_stratified: dict[str, Any] = {}
    if tick_all is not None:
        tk_va = tick_all[va_m]
        val_stratified["by_window"] = {
            wname: _eval_ops_slice((tk_va >= lo) & (tk_va < hi))
            for wname, lo, hi in PROGRESSION_WINDOWS
        }
    if milestone_all is not None:
        ms_va = milestone_all[va_m]
        val_stratified["by_milestone"] = {
            mname: _eval_ops_slice((ms_va & (1 << bi)) != 0)
            for bi, mname in enumerate(STATE_MILESTONE_NAMES)
        }
    if matchup_id_all is not None and matchup_names:
        mu_va = matchup_id_all[va_m]
        val_stratified["by_matchup"] = {
            mname: _eval_ops_slice(mu_va == mi)
            for mi, mname in enumerate(matchup_names)
        }
    if own_strat_all is not None and strategy_names:
        st_va = own_strat_all[va_m]
        val_stratified["by_own_strategy"] = {
            sname: _eval_ops_slice(st_va == si)
            for si, sname in enumerate(strategy_names)
            if int((st_va == si).sum()) >= 50
        }

    param_count = int(sum(p.numel() for p in net.parameters()) + 2 * (n_dim + g_dim))
    report = {
        "schema": schema_ver,
        "name": schema_name,
        "elapsed_sec": round(time.monotonic() - t0, 2),
        "param_count": param_count,
        "model_size_bytes": len(model_bytes),
        "model_sha256": model_sha,
        "golden_size_bytes": len(golden_bytes),
        "golden_sha256": golden_sha,
        "golden_cases": len(golden_cases),
        "golden_parity_max_abs_diff": max_diff,
        "leakage_audit": leakage_audit,
        "dims": bundle["dims"],
        "best_epoch": best_ep,
        "calibration": calibration,
        "val_tasks": task_eval,
        "val_reinforce": reinf_eval,
        "val_stratified": val_stratified,
        "counterfactual_probes": counterfactual_probes,
    }
    (out_dir / "evaluation.json").write_text(
        json.dumps(report, indent=2, allow_nan=False) + "\n"
    )
    print(
        f"Exported {model_path} ({len(model_bytes) / 1024:.1f} KB, sha={model_sha[:12]}, "
        f"golden_diff={max_diff:.2e}) in {report['elapsed_sec']:.1f}s",
        flush=True,
    )
    return report


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--dataset", type=Path, required=True)
    p.add_argument("--out-dir", type=Path, required=True)
    p.add_argument("--summary-path", type=Path, default=None)
    p.add_argument("--d", type=int, default=24)
    p.add_argument("--n-heads", type=int, default=4)
    p.add_argument("--ff-dim", type=int, default=24)
    p.add_argument("--loop-steps", type=int, default=3)
    p.add_argument("--reinforce-h", type=int, default=16)
    p.add_argument("--edge-h", type=int, default=DEFAULT_EDGE_H_V4)
    p.add_argument("--use-step-emb", action="store_true")
    p.add_argument("--epochs", type=int, default=22)
    p.add_argument("--batch-size", type=int, default=1024)
    p.add_argument("--lr", type=float, default=1.5e-3)
    p.add_argument("--dropout", type=float, default=0.12)
    p.add_argument("--weight-decay", type=float, default=5e-3)
    p.add_argument("--enemy-race-mask-prob", type=float, default=None)
    p.add_argument("--reinforce-class-power", type=float, default=0.50)
    p.add_argument("--reinforce-max-weight", type=float, default=3.5)
    p.add_argument("--late-weight", type=float, default=1.0)
    p.add_argument("--seed", type=int, default=2026)
    p.add_argument("--device", default="auto")
    p.add_argument("--cpu-threads", type=int, default=4)
    args = p.parse_args()

    train_and_export(
        args.dataset,
        args.out_dir,
        summary_path=args.summary_path,
        d=args.d,
        n_heads=args.n_heads,
        ff_dim=args.ff_dim,
        loop_steps=args.loop_steps,
        reinforce_h=args.reinforce_h,
        edge_h=args.edge_h,
        use_step_emb=args.use_step_emb,
        epochs=args.epochs,
        batch_size=args.batch_size,
        lr=args.lr,
        dropout=args.dropout,
        weight_decay=args.weight_decay,
        enemy_race_mask_prob=args.enemy_race_mask_prob,
        reinforce_class_power=args.reinforce_class_power,
        reinforce_max_weight=args.reinforce_max_weight,
        late_weight=args.late_weight,
        seed=args.seed,
        device_str=args.device,
        cpu_threads=args.cpu_threads,
    )


if __name__ == "__main__":
    main()
