"""Train pro-combat-v3 full-coverage multi-head entity-set imitation model on GPU/CPU.

Architecture (Wave W10-v3.0, schema=3):
  - Full-SC2 expanded vocabulary from pro_combat_schema (117 units/structures, 56 abilities).
  - 18-dim enemy features: slots 0..12 causal, 13..15 live-only (zeroed in Stage-1),
    slots 16 (planned_incoming_dmg_frac) and 17 (already_aoe_marked) ACTIVE in Stage-1 & live.
  - L=1 4-head d=48 Residual-Skip MAT-lite enemy attention (direct e_self skip + gated context
    into target_k/target_b so per-enemy identity never blurs).
  - L=4 Pre-LN Huginn looped trunk with per-step learned step_emb and latent fixed-point
    adaptive exit (||h_l - h_{l-1}|| / (||h_l|| + 1e-6) < fixedpt_eps, min_loops=2), running
    fc2 and all output heads ONCE after loop exit.
  - Action-Conditioned 24-bin polar+stride VQ-BeT move head (8 angles x 3 strides + bounded
    tanh residuals) conditioned on the chosen/Q-reranked action a*.
  - Optional companion worker_policy, worker_policy_v2, and L=4+step_emb q_critic.

Trains strictly on `train` (with expansion_contacts.json RESERVED excluded), calibrates
strictly on unweighted `validation`, exports pure-Rust `pro_combat_v3.json` + boundary-filtered
`golden_vectors.json`, and NEVER reads `test`.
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
import pro_combat_schema as pcs
import torch
from torch import nn
from torch.nn import functional as F
from train_pro_combat_v2 import (
    LEGACY_ACTIONS,
    V1_VAL_POOLED_LL,
    WorkerDefenseNet,
    WorkerPolicyV2Net,
    _export_layernorm,
    _export_linear,
    _jsd_tv_bits,
    _legacy_label,
    _project_to_legacy_7,
    _round_list,
    train_worker_policy,
    train_worker_policy_v2,
    verify_zero_leakage,
)

SCHEMA_VERSION_V3 = 3
SCHEMA_NAME_V3 = "pro-combat-v3"
SCHEMA_VERSION_V4 = int(getattr(pcs, "SCHEMA_VERSION_V4", 4))
SCHEMA_NAME_V4 = str(getattr(pcs, "SCHEMA_NAME_V4", "pro-combat-v4"))
SCHEMA_VERSION_V5 = int(getattr(pcs, "SCHEMA_VERSION_V5", 5))
SCHEMA_NAME_V5 = str(getattr(pcs, "SCHEMA_NAME_V5", "pro-combat-v5"))

ACTOR_FEAT_DIM_V4 = int(getattr(pcs, "ACTOR_FEAT_DIM_V4", 50))
ACTOR_FEAT_DIM_V5 = int(getattr(pcs, "ACTOR_FEAT_DIM_V5", 61))
ACTOR_LIVE_COLS_V5: tuple[int, ...] = tuple(
    getattr(pcs, "ACTOR_LIVE_COLS_V5", (37, 38, 39, 40))
)
ACTOR_HAZARD_COLS_V4: tuple[int, ...] = tuple(
    getattr(pcs, "ACTOR_HAZARD_COLS_V4", (42, 43, 44, 45, 46, 47, 48, 49))
)
ACTOR_FIGHT_COND_COLS_V5: tuple[int, ...] = tuple(
    getattr(pcs, "ACTOR_FIGHT_COND_COLS_V5", (50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60))
)
ENEMY_FEAT_DIM_V3 = int(getattr(pcs, "ENEMY_FEAT_DIM_V3", 18))
ENEMY_FEAT_DIM_V5 = int(getattr(pcs, "ENEMY_FEAT_DIM_V5", 20))
ENEMY_LIVE_COLS_V3: tuple[int, ...] = (13, 14, 15)
ENEMY_FIGHT_COND_COLS_V5: tuple[int, ...] = tuple(
    getattr(pcs, "ENEMY_FIGHT_COND_COLS_V5", (18, 19))
)
HIGH_THREAT_UNIT_IDS_V4: tuple[int, ...] = tuple(
    sorted(
        int(u)
        for u in getattr(
            pcs,
            "HIGH_THREAT_CASTER_SIEGE_CAPITAL_IDS",
            (
                4, 10, 32, 33, 50, 52, 54, 56, 57, 75, 77, 79, 80, 81,
                109, 111, 114, 127, 130, 136, 141, 495, 496, 499, 500,
                502, 503, 688, 689, 691, 694, 733, 734,
            ),
        )
    )
)

MAT_HEADS = 4
MAT_D_ATTN = 48
LOOP_MID_DIM = 128
MAX_LOOPS = 4
DEFAULT_FIXEDPT_EPS = 0.25
DEFAULT_KL_THRESH = 0.0
DEFAULT_MIN_LOOPS = 2

ACT_EMB_DIM = 16
MV_COND_DIM = 64
VQ_ANGLE_BINS = 8
VQ_STRIDE_BINS = 3
NUM_VQ_BINS = VQ_ANGLE_BINS * VQ_STRIDE_BINS  # 24

ANGLE_CENTERS_RAD: tuple[float, ...] = tuple(
    round(a, 6)
    for a in (
        0.0,
        0.25 * math.pi,
        0.50 * math.pi,
        0.75 * math.pi,
        math.pi,
        -0.75 * math.pi,
        -0.50 * math.pi,
        -0.25 * math.pi,
    )
)
STRIDE_CENTERS_LOG: tuple[float, ...] = (1.50, 2.26, 2.82)
DTHETA_MAX = round(math.pi / 8.0, 6)  # 0.392699 rad (+-22.5 deg)
DSTRIDE_MAX = 0.85
MIN_STRIDE_TILES = 1.0
MAX_STRIDE_TILES = 20.0

DEFAULT_SPLITS_V3 = (
    Path.home()
    / "sc2-local-arena"
    / "eval-loop"
    / "runtime"
    / "checks"
    / "foundation-1801"
    / "combat"
    / "army"
    / "splits.json"
)
RESERVED_PATH = Path(__file__).with_name("expansion_contacts.json")

# Rare high-value units/structures tracked in W10 evaluation slices (by Base75689 unit_id).
RARE_TRACKED_UNIT_IDS: tuple[int, ...] = (
    24,   # Bunker
    25,   # SensorTower
    50,   # Ghost
    55,   # Banshee
    58,   # Nuke
    76,   # DarkTemplar
    79,   # Carrier
    95,   # NydusNetwork
    108,  # Mutalisk
    111,  # Infestor
    114,  # BroodLord
    130,  # PlanetaryFortress
    142,  # NydusCanal
    496,  # Tempest
    499,  # Viper
    500,  # WidowMineBurrowed
    503,  # LurkerMPBurrowed
    732,  # OracleStasisTrap
    734,  # LiberatorAG
    893,  # OverlordTransport
    1910,  # ShieldBattery
)


def _race_linear(
    x: torch.Tensor, layers: nn.ModuleList, race_idx: torch.Tensor
) -> torch.Tensor:
    """Zero-sync batched per-race linear via native BLAS/rocBLAS GEMM."""
    w_cat = torch.cat([m.weight for m in layers], dim=0)
    b_cat = torch.cat([m.bias for m in layers], dim=0)
    out_all = F.linear(x, w_cat, b_cat).view(x.size(0), 3, -1)
    return out_all[torch.arange(x.size(0), device=x.device), race_idx]


def _wrap_pi_torch(angle: torch.Tensor) -> torch.Tensor:
    return torch.atan2(torch.sin(angle), torch.cos(angle))


def encode_vqbet_targets(
    move_target: torch.Tensor,
    angle_centers: torch.Tensor,
    stride_centers: torch.Tensor,
) -> tuple[torch.Tensor, torch.Tensor, torch.Tensor]:
    """Encode (cos, sin, log_stride) into (bin_idx [0..23], d_theta, d_stride)."""
    theta = torch.atan2(move_target[:, 1], move_target[:, 0])
    stride = move_target[:, 2]
    a_idx = torch.remainder(
        torch.floor((theta + (math.pi / 8.0)) / (math.pi / 4.0)).long(),
        VQ_ANGLE_BINS,
    )
    s_idx = (stride.unsqueeze(-1) - stride_centers.unsqueeze(0)).abs().argmin(dim=-1)
    b_idx = a_idx * VQ_STRIDE_BINS + s_idx
    d_theta = _wrap_pi_torch(theta - angle_centers[a_idx])
    d_stride = stride - stride_centers[s_idx]
    return b_idx, d_theta, d_stride


def decode_vqbet_torch(
    bin_logits: torch.Tensor,
    off_raw: torch.Tensor,
    angle_centers: torch.Tensor,
    stride_centers: torch.Tensor,
    *,
    dtheta_max: float = DTHETA_MAX,
    dstride_max: float = DSTRIDE_MAX,
) -> tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]:
    """Decode argmax VQ-BeT mode to (cos_local, sin_local, log_stride, bin_idx)."""
    b_hat = bin_logits.argmax(dim=-1)
    a_hat = torch.div(b_hat, VQ_STRIDE_BINS, rounding_mode="floor")
    s_hat = torch.remainder(b_hat, VQ_STRIDE_BINS)
    off = off_raw.view(-1, NUM_VQ_BINS, 2)
    ar = torch.arange(b_hat.size(0), device=b_hat.device)
    chosen = off[ar, b_hat]
    d_theta = float(dtheta_max) * torch.tanh(chosen[:, 0])
    d_stride = float(dstride_max) * torch.tanh(chosen[:, 1])
    theta = angle_centers[a_hat] + d_theta
    log_stride = (stride_centers[s_hat] + d_stride).clamp(0.0, 4.0)
    return torch.cos(theta), torch.sin(theta), log_stride, b_hat


def decode_vqbet_numpy(
    bin_logits: np.ndarray,
    off_raw: np.ndarray,
    codebook: dict[str, Any],
    ux: float = 1.0,
    uy: float = 0.0,
) -> dict[str, Any]:
    """Decode single-example VQ-BeT output into local & world move parameters matching Rust."""
    ang_c = np.asarray(codebook["angle_centers_rad"], dtype=np.float32)
    str_c = np.asarray(codebook["stride_centers_log"], dtype=np.float32)
    n_s = len(str_c)
    dth_max = float(codebook["dtheta_max"])
    dst_max = float(codebook["dstride_max"])
    min_st = float(codebook.get("min_stride_tiles", MIN_STRIDE_TILES))
    max_st = float(codebook.get("max_stride_tiles", MAX_STRIDE_TILES))

    b_hat = int(np.argmax(bin_logits))
    a_hat = b_hat // n_s
    s_hat = b_hat % n_s
    d_theta = dth_max * math.tanh(float(off_raw[2 * b_hat]))
    d_stride = dst_max * math.tanh(float(off_raw[2 * b_hat + 1]))
    theta = float(ang_c[a_hat]) + d_theta
    log_stride = min(4.0, max(0.0, float(str_c[s_hat]) + d_stride))
    ca = math.cos(theta)
    sa = math.sin(theta)
    stride = min(max_st, max(min_st, math.expm1(log_stride)))
    wdx = (ca * ux - sa * uy) * stride
    wdy = (ca * uy + sa * ux) * stride
    return {
        "bin_idx": b_hat,
        "cos_local": round(ca, 6),
        "sin_local": round(sa, 6),
        "log_stride": round(log_stride, 6),
        "stride_tiles": round(stride, 6),
        "world_dx": round(wdx, 6),
        "world_dy": round(wdy, 6),
    }


class ResidualSkipMATLite(nn.Module):
    """L=1 multi-head self-attention over K enemies with direct e_self skip into target_k."""

    def __init__(
        self,
        d_model: int = pcs.ENEMY_HIDDEN_DIM,
        d_attn: int = MAT_D_ATTN,
        n_heads: int = MAT_HEADS,
    ) -> None:
        super().__init__()
        if d_attn % n_heads != 0:
            raise ValueError(f"d_attn={d_attn} must be divisible by n_heads={n_heads}")
        self.d_model = int(d_model)
        self.d_attn = int(d_attn)
        self.n_heads = int(n_heads)
        self.head_dim = self.d_attn // self.n_heads

        self.ln = nn.LayerNorm(self.d_model, eps=pcs.LN_EPS)
        # Non-interleaved block layout: Q = [0..d_attn], K = [d_attn..2*d_attn], V = [2*d_attn..3*d_attn].
        self.qkv = nn.Linear(self.d_model, 3 * self.d_attn)
        self.proj = nn.Linear(self.d_attn, self.d_model)
        nn.init.normal_(self.proj.weight, 0.0, 0.02)
        nn.init.zeros_(self.proj.bias)
        self.tgt_ctx_gate = nn.Parameter(torch.full((self.d_model,), -2.0))

    def forward(
        self, e_self: torch.Tensor, enemy_mask: torch.Tensor
    ) -> tuple[torch.Tensor, torch.Tensor]:
        bsz, k_len, _ = e_self.shape
        u = self.ln(e_self)
        qkv = self.qkv(u).view(bsz, k_len, 3, self.n_heads, self.head_dim)
        q = qkv[:, :, 0].transpose(1, 2)
        k = qkv[:, :, 1].transpose(1, 2)
        v = qkv[:, :, 2].transpose(1, 2)

        scores = (q @ k.transpose(-2, -1)) / math.sqrt(self.head_dim)
        km = enemy_mask[:, None, None, :] <= 0.5
        has_any = (enemy_mask.sum(dim=1) > 0.5)[:, None, None, None]
        scores = scores.masked_fill(km & has_any, -1e9)
        attn = F.softmax(scores, dim=-1)
        ctx = (attn @ v).transpose(1, 2).contiguous().view(bsz, k_len, self.d_attn)
        delta = self.proj(ctx) * enemy_mask.unsqueeze(-1)
        e_pool = e_self + delta
        gate = torch.sigmoid(self.tgt_ctx_gate).view(1, 1, -1)
        e_tgt = e_self + gate * delta
        return e_pool, e_tgt


class ProCombatV3Net(nn.Module):
    """Exact PyTorch implementation matching pro_combat_v3.json (schema=3) and v4 (schema=4)."""

    def __init__(
        self,
        *,
        dropout: float = 0.10,
        num_abilities: int | None = None,
        unit_vocab_size: int | None = None,
        actor_feat_dim: int = pcs.ACTOR_FEAT_DIM,
        enemy_feat_dim: int = ENEMY_FEAT_DIM_V3,
        max_loops: int = MAX_LOOPS,
        loop_mid_dim: int = LOOP_MID_DIM,
        mat_d_attn: int = MAT_D_ATTN,
        mat_heads: int = MAT_HEADS,
        use_step_emb: bool = True,
    ) -> None:
        super().__init__()
        self.dropout = float(dropout)
        self.num_abilities = int(pcs.NUM_ABILITIES if num_abilities is None else num_abilities)
        self.unit_vocab_size = int(
            pcs.UNIT_VOCAB_SIZE if unit_vocab_size is None else unit_vocab_size
        )
        self.actor_feat_dim = int(actor_feat_dim)
        self.enemy_feat_dim = int(enemy_feat_dim)
        self.fusion_in_dim = (
            pcs.UNIT_EMB_DIM
            + pcs.PREV_HISTORY_LEN * pcs.PREV_EMB_DIM
            + self.actor_feat_dim
            + 2 * pcs.ENEMY_HIDDEN_DIM
            + 2 * pcs.ALLY_HIDDEN_DIM
        )
        self.max_loops = max(1, int(max_loops))
        self.loop_mid_dim = int(loop_mid_dim)
        self.mat_d_attn = int(mat_d_attn)
        self.mat_heads = int(mat_heads)
        self.use_step_emb = bool(use_step_emb)

        self.unit_emb = nn.Embedding(self.unit_vocab_size, pcs.UNIT_EMB_DIM)
        self.prev_emb = nn.Embedding(pcs.PREV_VOCAB_SIZE, pcs.PREV_EMB_DIM)

        self.enemy_fc1 = nn.Linear(
            pcs.UNIT_EMB_DIM + self.enemy_feat_dim, pcs.ENEMY_HIDDEN_DIM
        )
        self.enemy_fc2 = nn.Linear(pcs.ENEMY_HIDDEN_DIM, pcs.ENEMY_HIDDEN_DIM)
        self.mat = (
            ResidualSkipMATLite(
                pcs.ENEMY_HIDDEN_DIM, d_attn=self.mat_d_attn, n_heads=self.mat_heads
            )
            if self.mat_d_attn > 0
            else None
        )
        self.ally_fc1 = nn.Linear(
            pcs.UNIT_EMB_DIM + pcs.ALLY_FEAT_DIM, pcs.ALLY_HIDDEN_DIM
        )

        self.fc0 = nn.Linear(self.fusion_in_dim, pcs.BACKBONE_DIM)
        self.ln0 = nn.LayerNorm(pcs.BACKBONE_DIM, eps=pcs.LN_EPS)
        self.core_ln = nn.LayerNorm(pcs.BACKBONE_DIM, eps=pcs.LN_EPS)
        self.core_fc1 = nn.Linear(pcs.BACKBONE_DIM, self.loop_mid_dim)
        self.core_fc2 = nn.Linear(self.loop_mid_dim, pcs.BACKBONE_DIM)
        nn.init.normal_(self.core_fc2.weight, 0.0, 0.02)
        nn.init.zeros_(self.core_fc2.bias)

        if self.use_step_emb:
            se = torch.empty(self.max_loops, pcs.BACKBONE_DIM)
            nn.init.normal_(se, 0.0, 0.02)
            self.step_emb: nn.Parameter | None = nn.Parameter(se)
        else:
            self.step_emb = None

        self.fc2 = nn.Linear(pcs.BACKBONE_DIM, pcs.HEAD_HIDDEN_DIM)
        self.action_heads = nn.ModuleList(
            [nn.Linear(pcs.HEAD_HIDDEN_DIM, pcs.NUM_ACTIONS) for _ in range(3)]
        )

        self.act_cond_emb = nn.Embedding(pcs.NUM_ACTIONS, ACT_EMB_DIM)
        self.mv_cond_fc = nn.Linear(
            pcs.HEAD_HIDDEN_DIM + ACT_EMB_DIM + 3, MV_COND_DIM
        )
        self.mv_cond_ln = nn.LayerNorm(MV_COND_DIM, eps=pcs.LN_EPS)
        self.move_bin_heads = nn.ModuleList(
            [nn.Linear(MV_COND_DIM, NUM_VQ_BINS) for _ in range(3)]
        )
        self.move_off_head = nn.Linear(MV_COND_DIM, NUM_VQ_BINS * 2)

        self.target_q = nn.Linear(pcs.HEAD_HIDDEN_DIM, pcs.ENEMY_HIDDEN_DIM)
        self.target_k = nn.Linear(pcs.ENEMY_HIDDEN_DIM, pcs.ENEMY_HIDDEN_DIM)
        self.target_b = nn.Linear(pcs.ENEMY_HIDDEN_DIM, 1)
        self.ability_head = nn.Linear(pcs.HEAD_HIDDEN_DIM, self.num_abilities)

    def zero_stage1_live_columns(self) -> None:
        """Zero Stage-2-only live columns (actor 37..41 for v3/v4, 37..40 for v5; enemy 13..15; ally 8)."""
        with torch.no_grad():
            actor_offset = pcs.UNIT_EMB_DIM + pcs.PREV_HISTORY_LEN * pcs.PREV_EMB_DIM
            a_live_cols = (
                ACTOR_LIVE_COLS_V5
                if self.actor_feat_dim >= ACTOR_FEAT_DIM_V5
                else pcs.ACTOR_LIVE_COLS
            )
            for col in a_live_cols:
                self.fc0.weight[:, actor_offset + col].zero_()
            for col in ENEMY_LIVE_COLS_V3:
                if col < self.enemy_feat_dim:
                    self.enemy_fc1.weight[:, pcs.UNIT_EMB_DIM + col].zero_()
            for col in pcs.ALLY_LIVE_COLS:
                self.ally_fc1.weight[:, pcs.UNIT_EMB_DIM + col].zero_()

    def _pad_actor_feats(self, actor_feats: torch.Tensor) -> torch.Tensor:
        d_in = actor_feats.size(-1)
        if d_in == self.actor_feat_dim:
            return actor_feats
        if d_in < self.actor_feat_dim:
            pad = actor_feats.new_zeros((actor_feats.size(0), self.actor_feat_dim - d_in))
            return torch.cat([actor_feats, pad], dim=-1)
        raise ValueError(
            f"actor_feats last dim {d_in} exceeds model actor_feat_dim {self.actor_feat_dim}"
        )

    def _pad_enemy_feats(self, enemy_feats: torch.Tensor) -> torch.Tensor:
        d_in = enemy_feats.size(-1)
        if d_in == self.enemy_feat_dim:
            return enemy_feats
        if d_in < self.enemy_feat_dim:
            pad = enemy_feats.new_zeros(
                (enemy_feats.size(0), enemy_feats.size(1), self.enemy_feat_dim - d_in)
            )
            return torch.cat([enemy_feats, pad], dim=-1)
        raise ValueError(
            f"enemy_feats last dim {d_in} exceeds model enemy_feat_dim {self.enemy_feat_dim}"
        )

    def encode_entities(
        self,
        actor_kind_idx: torch.Tensor,
        prev_orders: torch.Tensor,
        actor_feats: torch.Tensor,
        enemy_kind_idx: torch.Tensor,
        enemy_mask: torch.Tensor,
        enemy_feats: torch.Tensor,
        ally_kind_idx: torch.Tensor,
        ally_mask: torch.Tensor,
        ally_feats: torch.Tensor,
    ) -> tuple[torch.Tensor, torch.Tensor]:
        ef = self._pad_enemy_feats(enemy_feats)
        e_in = torch.cat([self.unit_emb(enemy_kind_idx), ef], dim=-1)
        e0 = F.relu(self.enemy_fc1(e_in)) * enemy_mask.unsqueeze(-1)
        e_self = F.relu(self.enemy_fc2(e0)) * enemy_mask.unsqueeze(-1)
        if self.mat is not None:
            e_pool, e_tgt = self.mat(e_self, enemy_mask)
        else:
            e_pool, e_tgt = e_self, e_self

        e_sum = enemy_mask.sum(dim=1, keepdim=True)
        e_has = (e_sum > 0.5).float()
        e_mean = (e_pool.sum(dim=1) / e_sum.clamp_min(1.0)) * e_has
        e_max = (
            e_pool.masked_fill(enemy_mask.unsqueeze(-1) <= 0.5, -1e9).max(dim=1).values
            * e_has
        )

        a_in = torch.cat([self.unit_emb(ally_kind_idx), ally_feats], dim=-1)
        a1 = F.relu(self.ally_fc1(a_in)) * ally_mask.unsqueeze(-1)
        a_sum = ally_mask.sum(dim=1, keepdim=True)
        a_has = (a_sum > 0.5).float()
        a_mean = (a1.sum(dim=1) / a_sum.clamp_min(1.0)) * a_has
        a_max = (
            a1.masked_fill(ally_mask.unsqueeze(-1) <= 0.5, -1e9).max(dim=1).values
            * a_has
        )

        af = self._pad_actor_feats(actor_feats)
        a_emb = self.unit_emb(actor_kind_idx)
        p_emb = self.prev_emb(prev_orders).reshape(af.size(0), -1)
        fused = torch.cat([a_emb, p_emb, af, e_max, e_mean, a_max, a_mean], dim=-1)
        return fused, e_tgt

    def move_from_h2_action(
        self, h2: torch.Tensor, cond_action: torch.Tensor, race_idx: torch.Tensor
    ) -> tuple[torch.Tensor, torch.Tensor]:
        """Compute action-conditioned 24-bin VQ-BeT logits & offsets from post-ReLU h2."""
        h2d = F.dropout(h2, p=self.dropout, training=self.training)
        a_emb = self.act_cond_emb(cond_action)
        r_oh = F.one_hot(race_idx, num_classes=3).to(h2d.dtype)
        hm = F.relu(self.mv_cond_ln(self.mv_cond_fc(torch.cat([h2d, a_emb, r_oh], dim=-1))))
        bin_logits = _race_linear(hm, self.move_bin_heads, race_idx)
        off_raw = self.move_off_head(hm)
        return bin_logits, off_raw

    def heads_from_h2(
        self,
        h2: torch.Tensor,
        e_tgt: torch.Tensor,
        enemy_mask: torch.Tensor,
        race_idx: torch.Tensor,
        cond_action: torch.Tensor | None = None,
    ) -> tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]:
        h2d = F.dropout(h2, p=self.dropout, training=self.training)
        act_logits = _race_linear(h2d, self.action_heads, race_idx)
        ca = cond_action if cond_action is not None else (act_logits[:, 1:].argmax(dim=-1) + 1)
        mv_bin, mv_off = self.move_from_h2_action(h2, ca, race_idx)
        q = self.target_q(h2d)
        k = self.target_k(e_tgt)
        tb = self.target_b(e_tgt).squeeze(-1)
        tgt_logits = (k * q.unsqueeze(1)).sum(dim=-1) / math.sqrt(pcs.ENEMY_HIDDEN_DIM) + tb
        tgt_logits = tgt_logits.masked_fill(enemy_mask <= 0.5, -1e9)
        ab_logits = self.ability_head(h2d)
        return act_logits, mv_bin, mv_off, tgt_logits, ab_logits

    def loop_step(
        self, h: torch.Tensor, x_inj: torch.Tensor, step_idx: int
    ) -> torch.Tensor:
        u_in = h + x_inj
        if self.step_emb is not None:
            se_idx = min(step_idx, self.step_emb.size(0) - 1)
            u_in = u_in + self.step_emb[se_idx]
        u = self.core_ln(u_in)
        delta = self.core_fc2(
            F.dropout(F.relu(self.core_fc1(u)), p=self.dropout, training=self.training)
        )
        return h + delta

    def forward_steps(
        self,
        race_idx: torch.Tensor,
        actor_kind_idx: torch.Tensor,
        prev_orders: torch.Tensor,
        actor_feats: torch.Tensor,
        enemy_kind_idx: torch.Tensor,
        enemy_mask: torch.Tensor,
        enemy_feats: torch.Tensor,
        ally_kind_idx: torch.Tensor,
        ally_mask: torch.Tensor,
        ally_feats: torch.Tensor,
        *,
        cond_action: torch.Tensor | None = None,
        n_loops: int | None = None,
    ) -> list[tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]]:
        """Run all loop steps returning per-step head outputs for deep-supervised training."""
        fused, e_tgt = self.encode_entities(
            actor_kind_idx,
            prev_orders,
            actor_feats,
            enemy_kind_idx,
            enemy_mask,
            enemy_feats,
            ally_kind_idx,
            ally_mask,
            ally_feats,
        )
        steps = self.max_loops if n_loops is None else max(1, int(n_loops))
        x_inj = F.relu(self.ln0(self.fc0(fused)))
        h = x_inj
        outs = []
        for s in range(steps):
            h = self.loop_step(h, x_inj, s)
            h2 = F.relu(self.fc2(h))
            al, mb, mo, tl, abl = self.heads_from_h2(
                h2, e_tgt, enemy_mask, race_idx, cond_action=cond_action
            )
            outs.append((al, mb, mo, tl, abl, h2))
        return outs

    def forward_adaptive(
        self,
        race_idx: torch.Tensor,
        actor_kind_idx: torch.Tensor,
        prev_orders: torch.Tensor,
        actor_feats: torch.Tensor,
        enemy_kind_idx: torch.Tensor,
        enemy_mask: torch.Tensor,
        enemy_feats: torch.Tensor,
        ally_kind_idx: torch.Tensor,
        ally_mask: torch.Tensor,
        ally_feats: torch.Tensor,
        *,
        cond_action: torch.Tensor | None = None,
        adaptive: bool = True,
        fixedpt_eps: float = DEFAULT_FIXEDPT_EPS,
        kl_thresh: float = DEFAULT_KL_THRESH,
        min_loops: int = DEFAULT_MIN_LOOPS,
        n_loops: int | None = None,
    ) -> dict[str, torch.Tensor]:
        """Batched inference matching Rust adaptive fixed-point exit & post-loop head pass."""
        fused, e_tgt = self.encode_entities(
            actor_kind_idx,
            prev_orders,
            actor_feats,
            enemy_kind_idx,
            enemy_mask,
            enemy_feats,
            ally_kind_idx,
            ally_mask,
            ally_feats,
        )
        steps = self.max_loops if n_loops is None else max(1, int(n_loops))
        x_inj = F.relu(self.ln0(self.fc0(fused)))
        h = x_inj
        bsz = h.size(0)
        device = h.device

        chosen_h = h.clone()
        loops_used = torch.full((bsz,), steps, dtype=torch.long, device=device)
        exited = torch.zeros((bsz,), dtype=torch.bool, device=device)
        prev_probs: torch.Tensor | None = None

        for step in range(1, steps + 1):
            h_prev = h
            h = self.loop_step(h, x_inj, step - 1)
            rel = torch.linalg.vector_norm(h - h_prev, dim=-1) / (
                torch.linalg.vector_norm(h, dim=-1) + 1e-6
            )

            hit = torch.zeros((bsz,), dtype=torch.bool, device=device)
            if adaptive and step >= min_loops and fixedpt_eps > 0.0:
                hit = (~exited) & (rel < fixedpt_eps)
            elif adaptive and fixedpt_eps <= 0.0 and kl_thresh > 0.0:
                h2_tmp = F.relu(self.fc2(h))
                p_cur = F.softmax(_race_linear(h2_tmp, self.action_heads, race_idx), dim=-1)
                if prev_probs is not None and step >= min_loops:
                    kl = (
                        p_cur.clamp_min(1e-7)
                        * (p_cur.clamp_min(1e-7).log() - prev_probs.clamp_min(1e-7).log())
                    ).sum(dim=-1)
                    hit = (~exited) & (kl < kl_thresh)
                prev_probs = p_cur

            if hit.any():
                chosen_h = torch.where(hit.unsqueeze(-1), h, chosen_h)
                loops_used = torch.where(hit, torch.full_like(loops_used, step), loops_used)
                exited = exited | hit

        final_h = torch.where(exited.unsqueeze(-1), chosen_h, h)
        h2 = F.relu(self.fc2(final_h))
        al, mb, mo, tl, abl = self.heads_from_h2(
            h2, e_tgt, enemy_mask, race_idx, cond_action=cond_action
        )
        return {
            "action_logits": al,
            "move_bin_logits": mb,
            "move_off": mo,
            "target_logits": tl,
            "ability_logits": abl,
            "h2": h2,
            "loops_used": loops_used,
        }

    def forward(
        self,
        race_idx: torch.Tensor,
        actor_kind_idx: torch.Tensor,
        prev_orders: torch.Tensor,
        actor_feats: torch.Tensor,
        enemy_kind_idx: torch.Tensor,
        enemy_mask: torch.Tensor,
        enemy_feats: torch.Tensor,
        ally_kind_idx: torch.Tensor,
        ally_mask: torch.Tensor,
        ally_feats: torch.Tensor,
        *,
        cond_action: torch.Tensor | None = None,
    ) -> tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]:
        out = self.forward_adaptive(
            race_idx,
            actor_kind_idx,
            prev_orders,
            actor_feats,
            enemy_kind_idx,
            enemy_mask,
            enemy_feats,
            ally_kind_idx,
            ally_mask,
            ally_feats,
            cond_action=cond_action,
            adaptive=False,
        )
        return (
            out["action_logits"],
            out["move_bin_logits"],
            out["move_off"],
            out["target_logits"],
            out["ability_logits"],
        )


def _np_linear(x: np.ndarray, layer: dict[str, Any]) -> np.ndarray:
    w = np.asarray(layer["w"], dtype=np.float32)
    b = np.asarray(layer["b"], dtype=np.float32)
    return x @ w.T + b


def _np_layernorm(x: np.ndarray, layer: dict[str, Any], eps: float = pcs.LN_EPS) -> np.ndarray:
    g = np.asarray(layer["w"], dtype=np.float32)
    b = np.asarray(layer["b"], dtype=np.float32)
    mean = x.mean(axis=-1, keepdims=True)
    var = ((x - mean) ** 2).mean(axis=-1, keepdims=True)
    return (x - mean) / np.sqrt(var + eps) * g + b


def _np_softmax(x: np.ndarray, axis: int = -1) -> np.ndarray:
    z = x - np.max(x, axis=axis, keepdims=True)
    e = np.exp(z)
    return e / np.sum(e, axis=axis, keepdims=True)


def _np_sigmoid(x: np.ndarray) -> np.ndarray:
    return 1.0 / (1.0 + np.exp(-np.clip(x, -40.0, 40.0)))


def reference_v3_q_critic_from_h2(
    bundle: dict[str, Any], race_idx: int, h2: np.ndarray
) -> tuple[list[float], float | None] | None:
    """Pure-NumPy forward pass for optional q_critic head (supports L>=1 and optional step_emb)."""
    qc = bundle.get("q_critic")
    if qc is None:
        return None
    n_bins = int(qc["n_bins"])
    v_min = float(qc["v_min"])
    v_max = float(qc["v_max"])
    loop_steps = int(qc.get("loop_steps", 1))
    head = qc["heads"][race_idx]

    x_inj = np.maximum(_np_linear(h2, head["fc1"]), 0.0)
    h_q = x_inj
    if (
        head.get("loop_ln") is not None
        and head.get("loop_fc1") is not None
        and head.get("loop_fc2") is not None
        and loop_steps >= 1
    ):
        se = (
            np.asarray(head["step_emb"], dtype=np.float32)
            if head.get("step_emb") is not None
            else None
        )
        for s in range(loop_steps):
            u_in = h_q + x_inj
            if se is not None:
                u_in = u_in + se[min(s, len(se) - 1)]
            u = _np_layernorm(u_in, head["loop_ln"])
            h_q = h_q + _np_linear(
                np.maximum(_np_linear(u, head["loop_fc1"]), 0.0), head["loop_fc2"]
            )
    q_raw = _np_linear(h_q, head["q_bins"]).astype(np.float32)
    if n_bins == 1:
        q_vals = q_raw.tolist()
    else:
        dz = (v_max - v_min) / float(n_bins)
        z = np.asarray([v_min + (i + 0.5) * dz for i in range(n_bins)], dtype=np.float32)
        q_mat = q_raw.reshape(pcs.NUM_ACTIONS, n_bins)
        q_vals = [float(np.dot(_np_softmax(q_mat[a]), z)) for a in range(pcs.NUM_ACTIONS)]

    v_val: float | None = None
    if head.get("v_bins") is not None:
        v_raw = _np_linear(h_q, head["v_bins"]).astype(np.float32)
        if n_bins == 1:
            v_val = float(v_raw[0])
        else:
            dz = (v_max - v_min) / float(n_bins)
            z = np.asarray([v_min + (i + 0.5) * dz for i in range(n_bins)], dtype=np.float32)
            v_val = float(np.dot(_np_softmax(v_raw), z))
    return q_vals, v_val


def reference_v3_forward(
    bundle: dict[str, Any],
    race_idx: int,
    actor_kind_idx: int,
    prev_orders: list[int] | tuple[int, ...],
    actor_feats: list[float] | np.ndarray,
    enemy_kind_idx: list[int] | np.ndarray,
    enemy_mask: list[float] | np.ndarray,
    enemy_feats: list[list[float]] | np.ndarray,
    ally_kind_idx: list[int] | np.ndarray,
    ally_mask: list[float] | np.ndarray,
    ally_feats: list[list[float]] | np.ndarray,
    *,
    cond_action: int | None = None,
    ux: float = 1.0,
    uy: float = 0.0,
    adaptive: bool = True,
) -> dict[str, Any]:
    """Pure-NumPy single-example reference forward pass matching Rust pro_policy_v3 1:1."""
    dims = bundle["dims"]
    w = bundle["weights"]
    unit_emb = np.asarray(w["unit_emb"], dtype=np.float32)
    prev_emb = np.asarray(w["prev_emb"], dtype=np.float32)

    a_vec = np.asarray(actor_feats, dtype=np.float32)
    a_dim = int(dims.get("actor_feat_dim", bundle.get("actor_feat_dim", pcs.ACTOR_FEAT_DIM)))
    if len(a_vec) < a_dim:
        a_vec = np.concatenate([a_vec, np.zeros(a_dim - len(a_vec), dtype=np.float32)], axis=0)
    e_idx = np.asarray(enemy_kind_idx, dtype=np.int64)
    e_msk = np.asarray(enemy_mask, dtype=np.float32)
    e_ft = np.asarray(enemy_feats, dtype=np.float32)
    e_dim_b = int(dims.get("enemy_feat_dim", bundle.get("enemy_feat_dim", ENEMY_FEAT_DIM_V3)))
    if e_ft.shape[-1] < e_dim_b:
        e_ft = np.concatenate(
            [e_ft, np.zeros((e_ft.shape[0], e_dim_b - e_ft.shape[-1]), dtype=np.float32)],
            axis=-1,
        )
    f_idx = np.asarray(ally_kind_idx, dtype=np.int64)
    f_msk = np.asarray(ally_mask, dtype=np.float32)
    f_ft = np.asarray(ally_feats, dtype=np.float32)

    # 1. Enemy encoder + optional Residual-Skip MAT-lite
    e_in = np.concatenate([unit_emb[e_idx], e_ft], axis=-1)
    e0 = np.maximum(_np_linear(e_in, w["enemy_fc1"]), 0.0) * e_msk[:, None]
    e_self = np.maximum(_np_linear(e0, w["enemy_fc2"]), 0.0) * e_msk[:, None]

    e_count = float(e_msk.sum())
    mat_w = w.get("mat")
    if mat_w is not None and e_count > 0.5:
        n_heads = int(dims["mat_heads"])
        d_attn = int(dims["mat_d_attn"])
        head_dim = d_attn // n_heads
        u = _np_layernorm(e_self, mat_w["ln"])
        qkv = _np_linear(u, mat_w["qkv"])  # (K, 3 * d_attn), non-interleaved Q|K|V
        q = qkv[:, 0:d_attn].reshape(-1, n_heads, head_dim)
        k = qkv[:, d_attn : 2 * d_attn].reshape(-1, n_heads, head_dim)
        v = qkv[:, 2 * d_attn : 3 * d_attn].reshape(-1, n_heads, head_dim)
        ctx_heads = np.zeros_like(q)
        inv_s = 1.0 / math.sqrt(head_dim)
        for m in range(n_heads):
            scores = (q[:, m, :] @ k[:, m, :].T) * inv_s
            scores = np.where(e_msk[None, :] > 0.5, scores, -1e9)
            attn = _np_softmax(scores, axis=-1)
            ctx_heads[:, m, :] = attn @ v[:, m, :]
        ctx = ctx_heads.reshape(-1, d_attn)
        delta = _np_linear(ctx, mat_w["proj"]) * e_msk[:, None]
        e_pool = e_self + delta
        gate = _np_sigmoid(np.asarray(mat_w["tgt_ctx_gate"], dtype=np.float32))
        e_tgt = e_self + gate[None, :] * delta
    else:
        e_pool = e_self
        e_tgt = e_self

    if e_count > 0.5:
        e_mean = e_pool.sum(axis=0) / e_count
        e_max = np.where(e_msk[:, None] > 0.5, e_pool, -1e9).max(axis=0)
    else:
        e_mean = np.zeros(int(dims["enemy_hidden"]), dtype=np.float32)
        e_max = np.zeros(int(dims["enemy_hidden"]), dtype=np.float32)

    # 2. Ally encoder
    f_in = np.concatenate([unit_emb[f_idx], f_ft], axis=-1)
    a1 = np.maximum(_np_linear(f_in, w["ally_fc1"]), 0.0) * f_msk[:, None]
    a_count = float(f_msk.sum())
    if a_count > 0.5:
        a_mean = a1.sum(axis=0) / a_count
        a_max = np.where(f_msk[:, None] > 0.5, a1, -1e9).max(axis=0)
    else:
        a_mean = np.zeros(int(dims["ally_hidden"]), dtype=np.float32)
        a_max = np.zeros(int(dims["ally_hidden"]), dtype=np.float32)

    # 3. Fusion & Looped Huginn Trunk
    p_vecs = [prev_emb[int(p)] for p in prev_orders]
    fused = np.concatenate(
        [unit_emb[int(actor_kind_idx)], *p_vecs, a_vec, e_max, e_mean, a_max, a_mean],
        axis=0,
    )
    x_inj = np.maximum(_np_layernorm(_np_linear(fused, w["fc0"]), w["ln0"]), 0.0)
    h = x_inj.copy()

    max_loops = int(dims["max_loops"])
    ae = bundle["adaptive_exit"]
    fixedpt_eps = float(ae.get("fixedpt_eps", DEFAULT_FIXEDPT_EPS))
    kl_thresh = float(ae.get("kl_thresh", DEFAULT_KL_THRESH))
    min_loops = int(ae.get("min_loops", DEFAULT_MIN_LOOPS))
    step_emb = (
        np.asarray(w["step_emb"], dtype=np.float32)
        if w.get("step_emb") is not None
        else None
    )

    loops_used = max_loops
    step_rels: list[float] = []
    prev_probs: np.ndarray | None = None
    for step in range(1, max_loops + 1):
        h_prev = h
        u_in = h + x_inj
        if step_emb is not None:
            u_in = u_in + step_emb[min(step - 1, len(step_emb) - 1)]
        u = _np_layernorm(u_in, w["core_ln"])
        h = h + _np_linear(np.maximum(_np_linear(u, w["core_fc1"]), 0.0), w["core_fc2"])
        rel = float(np.linalg.norm(h - h_prev) / (np.linalg.norm(h) + 1e-6))
        step_rels.append(round(rel, 6))
        if adaptive and step >= min_loops and fixedpt_eps > 0.0 and rel < fixedpt_eps:
            loops_used = step
            break
        if adaptive and fixedpt_eps <= 0.0 and kl_thresh > 0.0:
            h2_tmp = np.maximum(_np_linear(h, w["fc2"]), 0.0)
            p_cur = _np_softmax(_np_linear(h2_tmp, w["action_heads"][race_idx]))
            if prev_probs is not None and step >= min_loops:
                pc = np.clip(p_cur, 1e-7, 1.0)
                pp = np.clip(prev_probs, 1e-7, 1.0)
                kl = float(np.sum(pc * (np.log(pc) - np.log(pp))))
                if kl < kl_thresh:
                    loops_used = step
                    break
            prev_probs = p_cur

    # 4. Output heads ONCE after loop exit
    h2 = np.maximum(_np_linear(h, w["fc2"]), 0.0)
    act_raw = _np_linear(h2, w["action_heads"][race_idx]).astype(np.float32)
    act_cal = act_raw.copy()
    if "calibration" in bundle:
        cal = bundle["calibration"][pcs.RACES[race_idx]]
        act_cal[0] += float(cal.get("noop_bias", 0.0))
        cb = float(cal.get("cast_bias", 0.0))
        if cb != 0.0:
            act_cal[11:14] += cb
        temp = max(float(cal.get("temperature", 1.0)), 1e-4)
        act_cal = act_cal / temp

    ca = int(cond_action) if cond_action is not None else int(np.argmax(act_raw[1:]) + 1)
    act_emb = np.asarray(w["act_cond_emb"], dtype=np.float32)[ca]
    r_oh = np.zeros(3, dtype=np.float32)
    r_oh[race_idx] = 1.0
    hm = np.maximum(
        _np_layernorm(
            _np_linear(np.concatenate([h2, act_emb, r_oh], axis=0), w["mv_cond_fc"]),
            w["mv_cond_ln"],
        ),
        0.0,
    )
    mv_bins = _np_linear(hm, w["move_bin_heads"][race_idx]).astype(np.float32)
    mv_off = _np_linear(hm, w["move_off_head"]).astype(np.float32)
    decoded_mv = decode_vqbet_numpy(mv_bins, mv_off, bundle["vq_codebook"], ux=ux, uy=uy)

    tq = _np_linear(h2, w["target_q"])
    tk = _np_linear(e_tgt, w["target_k"])
    tb = _np_linear(e_tgt, w["target_b"]).squeeze(-1)
    tgt_logits = (tk @ tq) / math.sqrt(int(dims["enemy_hidden"])) + tb
    tgt_logits = np.where(e_msk > 0.5, tgt_logits, -1e9).astype(np.float32)

    ab_logits = _np_linear(h2, w["ability_head"]).astype(np.float32)

    out: dict[str, Any] = {
        "loops_used": loops_used,
        "step_rels": step_rels,
        "cond_action_used": ca,
        "action_logits_raw": [round(float(v), 6) for v in act_raw.tolist()],
        "action_logits_calibrated": [round(float(v), 6) for v in act_cal.tolist()],
        "move_bin_logits": [round(float(v), 6) for v in mv_bins.tolist()],
        "move_off": [round(float(v), 6) for v in mv_off.tolist()],
        "decoded_move": decoded_mv,
        "target_logits": [round(float(v), 6) for v in tgt_logits.tolist()],
        "ability_logits": [round(float(v), 6) for v in ab_logits.tolist()],
    }
    q_res = reference_v3_q_critic_from_h2(bundle, race_idx, h2)
    if q_res is not None:
        qv, vv = q_res
        out["q_values"] = [round(float(v), 6) for v in qv]
        if vv is not None:
            out["v_value"] = round(float(vv), 6)
    return out


def validate_v3_bundle(bundle: dict[str, Any]) -> None:
    """Strictly validate structure and tensor shapes of a schema=3 (v3), schema=4 (v4), or schema=5 (v5) bundle."""
    sch = bundle.get("schema")
    nm = bundle.get("name")
    if (sch, nm) not in (
        (SCHEMA_VERSION_V3, SCHEMA_NAME_V3),
        (SCHEMA_VERSION_V4, SCHEMA_NAME_V4),
        (SCHEMA_VERSION_V5, SCHEMA_NAME_V5),
    ):
        raise ValueError(f"unexpected pro-combat v3/v4/v5 schema header: schema={sch!r}, name={nm!r}")
    if tuple(bundle.get("actions", ())) != pcs.ACTION_FAMILIES:
        raise ValueError("action family mismatch")
    n_u = len(bundle.get("unit_ids", ()))
    if n_u < pcs.LEGACY_UNIT_VOCAB_SIZE or len(bundle.get("unit_props", ())) != n_u:
        raise ValueError(f"unit_ids/unit_props length mismatch: {n_u}")

    dims = bundle["dims"]
    a_dim = int(dims.get("actor_feat_dim", bundle.get("actor_feat_dim", pcs.ACTOR_FEAT_DIM)))
    e_dim = int(dims["enemy_feat_dim"])
    e_hid = int(dims["enemy_hidden"])
    a_hid = int(dims["ally_hidden"])
    f_in = int(dims["fusion_in"])
    b_dim = int(dims["backbone"])
    l_mid = int(dims["loop_mid_dim"])
    max_l = int(dims["max_loops"])
    h_dim = int(dims["head_hidden"])
    ae_dim = int(dims["act_emb_dim"])
    mc_dim = int(dims["mv_cond_dim"])
    n_ang = int(dims["vq_angle_bins"])
    n_str = int(dims["vq_stride_bins"])
    n_vq = n_ang * n_str

    if a_dim != int(bundle.get("actor_feat_dim", a_dim)):
        raise ValueError("actor_feat_dim mismatch between header and dims")
    if sch == SCHEMA_VERSION_V4:
        if a_dim != ACTOR_FEAT_DIM_V4:
            raise ValueError(f"schema=4 requires actor_feat_dim={ACTOR_FEAT_DIM_V4}, got {a_dim}")
        if tuple(bundle.get("actor_hazard_cols", ())) != ACTOR_HAZARD_COLS_V4:
            raise ValueError("schema=4 actor_hazard_cols mismatch")
    elif sch == SCHEMA_VERSION_V5:
        if a_dim != ACTOR_FEAT_DIM_V5:
            raise ValueError(f"schema=5 requires actor_feat_dim={ACTOR_FEAT_DIM_V5}, got {a_dim}")
        if e_dim != ENEMY_FEAT_DIM_V5:
            raise ValueError(f"schema=5 requires enemy_feat_dim={ENEMY_FEAT_DIM_V5}, got {e_dim}")
        if tuple(bundle.get("actor_hazard_cols", ())) != ACTOR_HAZARD_COLS_V4:
            raise ValueError("schema=5 actor_hazard_cols mismatch")
        if tuple(bundle.get("actor_fight_cond_cols", ())) != ACTOR_FIGHT_COND_COLS_V5:
            raise ValueError("schema=5 actor_fight_cond_cols mismatch")
        if tuple(bundle.get("enemy_fight_cond_cols", ())) != ENEMY_FIGHT_COND_COLS_V5:
            raise ValueError("schema=5 enemy_fight_cond_cols mismatch")
    expected_f_in = (
        pcs.UNIT_EMB_DIM
        + pcs.PREV_HISTORY_LEN * pcs.PREV_EMB_DIM
        + a_dim
        + 2 * e_hid
        + 2 * a_hid
    )
    if f_in != expected_f_in:
        raise ValueError(f"fusion_in mismatch: {f_in} != {expected_f_in}")
    if e_dim != int(bundle.get("enemy_feat_dim", 0)):
        raise ValueError("enemy_feat_dim mismatch between header and dims")
    if max_l < 1 or l_mid < 1:
        raise ValueError(f"invalid loop dims: max_loops={max_l}, loop_mid_dim={l_mid}")

    ae = bundle.get("adaptive_exit", {})
    if int(ae.get("min_loops", 0)) < 1 or int(ae.get("min_loops", 0)) > max_l:
        raise ValueError(f"invalid adaptive_exit.min_loops: {ae}")
    if float(ae.get("fixedpt_eps", -1.0)) < 0.0 or float(ae.get("kl_thresh", -1.0)) < 0.0:
        raise ValueError(f"negative adaptive_exit threshold: {ae}")

    cb = bundle.get("vq_codebook", {})
    if len(cb.get("angle_centers_rad", ())) != n_ang:
        raise ValueError("vq_codebook.angle_centers_rad length mismatch")
    if len(cb.get("stride_centers_log", ())) != n_str:
        raise ValueError("vq_codebook.stride_centers_log length mismatch")

    w = bundle["weights"]

    def _chk_lin(layer: dict[str, Any], out_d: int, in_d: int, label: str) -> None:
        wt = np.asarray(layer["w"])
        bt = np.asarray(layer["b"])
        if wt.shape != (out_d, in_d) or bt.shape != (out_d,):
            raise ValueError(f"{label} shape {wt.shape}/{bt.shape} != ({out_d},{in_d})/({out_d},)")

    def _chk_ln(layer: dict[str, Any], d: int, label: str) -> None:
        wt = np.asarray(layer["w"])
        bt = np.asarray(layer["b"])
        if wt.shape != (d,) or bt.shape != (d,):
            raise ValueError(f"{label} shape {wt.shape}/{bt.shape} != ({d},)")

    if np.asarray(w["unit_emb"]).shape != (n_u, pcs.UNIT_EMB_DIM):
        raise ValueError("unit_emb shape mismatch")
    if np.asarray(w["prev_emb"]).shape != (pcs.PREV_VOCAB_SIZE, pcs.PREV_EMB_DIM):
        raise ValueError("prev_emb shape mismatch")
    _chk_lin(w["enemy_fc1"], e_hid, pcs.UNIT_EMB_DIM + e_dim, "enemy_fc1")
    _chk_lin(w["enemy_fc2"], e_hid, e_hid, "enemy_fc2")
    if w.get("mat") is not None:
        mat_w = w["mat"]
        d_attn = int(dims["mat_d_attn"])
        n_heads = int(dims["mat_heads"])
        if d_attn <= 0 or n_heads <= 0 or d_attn % n_heads != 0:
            raise ValueError(f"invalid MAT dims: d_attn={d_attn}, heads={n_heads}")
        _chk_ln(mat_w["ln"], e_hid, "mat.ln")
        _chk_lin(mat_w["qkv"], 3 * d_attn, e_hid, "mat.qkv")
        _chk_lin(mat_w["proj"], e_hid, d_attn, "mat.proj")
        if np.asarray(mat_w["tgt_ctx_gate"]).shape != (e_hid,):
            raise ValueError("mat.tgt_ctx_gate shape mismatch")
    _chk_lin(w["ally_fc1"], a_hid, pcs.UNIT_EMB_DIM + pcs.ALLY_FEAT_DIM, "ally_fc1")
    _chk_lin(w["fc0"], b_dim, f_in, "fc0")
    _chk_ln(w["ln0"], b_dim, "ln0")
    _chk_ln(w["core_ln"], b_dim, "core_ln")
    _chk_lin(w["core_fc1"], l_mid, b_dim, "core_fc1")
    _chk_lin(w["core_fc2"], b_dim, l_mid, "core_fc2")
    if w.get("step_emb") is not None:
        se_arr = np.asarray(w["step_emb"])
        if se_arr.shape != (max_l, b_dim):
            raise ValueError(f"step_emb shape {se_arr.shape} != ({max_l}, {b_dim})")
    _chk_lin(w["fc2"], h_dim, b_dim, "fc2")

    if len(w["action_heads"]) != 3 or len(w["move_bin_heads"]) != 3:
        raise ValueError("expected 3 race heads for action_heads and move_bin_heads")
    for r in range(3):
        _chk_lin(w["action_heads"][r], pcs.NUM_ACTIONS, h_dim, f"action_heads[{r}]")
        _chk_lin(w["move_bin_heads"][r], n_vq, mc_dim, f"move_bin_heads[{r}]")
    if np.asarray(w["act_cond_emb"]).shape != (pcs.NUM_ACTIONS, ae_dim):
        raise ValueError("act_cond_emb shape mismatch")
    _chk_lin(w["mv_cond_fc"], mc_dim, h_dim + ae_dim + 3, "mv_cond_fc")
    _chk_ln(w["mv_cond_ln"], mc_dim, "mv_cond_ln")
    _chk_lin(w["move_off_head"], 2 * n_vq, mc_dim, "move_off_head")
    _chk_lin(w["target_q"], e_hid, h_dim, "target_q")
    _chk_lin(w["target_k"], e_hid, e_hid, "target_k")
    _chk_lin(w["target_b"], 1, e_hid, "target_b")

    n_ab = len(bundle.get("abilities", ()))
    _chk_lin(w["ability_head"], n_ab, h_dim, "ability_head")

    if "spell_thresholds" in bundle:
        for k, v in bundle["spell_thresholds"].items():
            if not isinstance(k, str) or not k.isdigit():
                raise ValueError(f"invalid spell_thresholds key: {k!r}")
            if not (0.0 <= float(v) <= 1.0):
                raise ValueError(f"spell_thresholds[{k}] out of [0,1]: {v}")

    if "worker_policy" in bundle:
        wp = bundle["worker_policy"]
        _chk_lin(wp["fc1"], pcs.WORKER_HIDDEN_DIM, pcs.UNIT_EMB_DIM + pcs.WORKER_FEAT_DIM, "worker.fc1")
        _chk_lin(wp["fc2"], pcs.WORKER_HIDDEN_DIM, pcs.WORKER_HIDDEN_DIM, "worker.fc2")
        _chk_lin(wp["out"], pcs.NUM_WORKER_ACTIONS, pcs.WORKER_HIDDEN_DIM, "worker.out")

    if "worker_policy_v2" in bundle:
        wp2 = bundle["worker_policy_v2"]
        _chk_lin(
            wp2["fc1"],
            pcs.WORKER_V2_HIDDEN1_DIM,
            pcs.UNIT_EMB_DIM + pcs.WORKER_V2_FEAT_DIM,
            "worker_v2.fc1",
        )
        _chk_lin(
            wp2["fc2"],
            pcs.WORKER_V2_HIDDEN2_DIM,
            pcs.WORKER_V2_HIDDEN1_DIM,
            "worker_v2.fc2",
        )
        _chk_lin(
            wp2["out"],
            pcs.NUM_WORKER_V2_ACTIONS,
            pcs.WORKER_V2_HIDDEN2_DIM,
            "worker_v2.out",
        )

    if bundle.get("q_critic") is not None:
        qc = bundle["q_critic"]
        qh = int(qc.get("hidden_dim", 0))
        nb = int(qc.get("n_bins", 0))
        ls = int(qc.get("loop_steps", 1))
        lm = qc.get("loop_mid_dim")
        if qh < 1 or nb < 1 or ls < 1:
            raise ValueError(f"invalid q_critic header: {qc}")
        if not (float(qc["v_min"]) < float(qc["v_max"])):
            raise ValueError("q_critic invalid support")
        heads = qc.get("heads", ())
        if len(heads) != 3:
            raise ValueError("q_critic.heads length != 3")
        for r_i, head in enumerate(heads):
            _chk_lin(head["fc1"], qh, h_dim, f"q_critic[{r_i}].fc1")
            _chk_lin(head["q_bins"], pcs.NUM_ACTIONS * nb, qh, f"q_critic[{r_i}].q_bins")
            if head.get("v_bins") is not None:
                _chk_lin(head["v_bins"], nb, qh, f"q_critic[{r_i}].v_bins")
            lp = (head.get("loop_ln"), head.get("loop_fc1"), head.get("loop_fc2"))
            if any(p is not None for p in lp):
                if not all(p is not None for p in lp):
                    raise ValueError(f"q_critic[{r_i}] incomplete loop layers")
                mid_d = int(lm) if lm is not None else len(head["loop_fc1"]["b"])
                _chk_ln(head["loop_ln"], qh, f"q_critic[{r_i}].loop_ln")
                _chk_lin(head["loop_fc1"], mid_d, qh, f"q_critic[{r_i}].loop_fc1")
                _chk_lin(head["loop_fc2"], qh, mid_d, f"q_critic[{r_i}].loop_fc2")
            if head.get("step_emb") is not None:
                se_q = np.asarray(head["step_emb"])
                if se_q.shape != (ls, qh):
                    raise ValueError(
                        f"q_critic[{r_i}].step_emb shape {se_q.shape} != ({ls}, {qh})"
                    )

    if bundle.get("q_rerank") is not None:
        qr = bundle["q_rerank"]
        if float(qr["beta"]) < 0.0 or not (0.0 <= float(qr["min_pro_prob"]) <= 1.0):
            raise ValueError(f"invalid q_rerank: {qr}")
        if float(qr["q_clip"]) <= 0.0 or not isinstance(qr["active_only"], bool):
            raise ValueError(f"invalid q_rerank: {qr}")
        if qr.get("beta_by_race") is not None:
            bbr = qr["beta_by_race"]
            if len(bbr) != 3 or any(
                isinstance(v, bool) or not math.isfinite(float(v)) or float(v) < 0.0
                for v in bbr
            ):
                raise ValueError(f"invalid q_rerank.beta_by_race: {bbr!r}")


def load_v3_bundle(path: Path) -> dict[str, Any]:
    data = json.loads(path.read_bytes())
    validate_v3_bundle(data)
    return data


def load_v3_net_from_bundle(
    bundle: dict[str, Any], *, dropout: float = 0.0
) -> ProCombatV3Net:
    """Hydrate ProCombatV3Net from a validated pro_combat_v3.json bundle."""
    validate_v3_bundle(bundle)
    dims = bundle["dims"]
    w = bundle["weights"]
    has_mat = w.get("mat") is not None
    has_se = w.get("step_emb") is not None
    net = ProCombatV3Net(
        dropout=dropout,
        num_abilities=len(bundle["abilities"]),
        unit_vocab_size=len(bundle["unit_ids"]),
        actor_feat_dim=int(
            bundle.get("actor_feat_dim", dims.get("actor_feat_dim", pcs.ACTOR_FEAT_DIM))
        ),
        enemy_feat_dim=int(dims["enemy_feat_dim"]),
        max_loops=int(dims["max_loops"]),
        loop_mid_dim=int(dims["loop_mid_dim"]),
        mat_d_attn=int(dims["mat_d_attn"]) if has_mat else 0,
        mat_heads=int(dims["mat_heads"]) if has_mat else MAT_HEADS,
        use_step_emb=has_se,
    )

    def _copy_lin(mod: nn.Linear, d: dict[str, Any]) -> None:
        mod.weight.copy_(torch.tensor(d["w"], dtype=torch.float32))
        mod.bias.copy_(torch.tensor(d["b"], dtype=torch.float32))

    def _copy_ln(mod: nn.LayerNorm, d: dict[str, Any]) -> None:
        mod.weight.copy_(torch.tensor(d["w"], dtype=torch.float32))
        mod.bias.copy_(torch.tensor(d["b"], dtype=torch.float32))

    with torch.no_grad():
        net.unit_emb.weight.copy_(torch.tensor(w["unit_emb"], dtype=torch.float32))
        net.prev_emb.weight.copy_(torch.tensor(w["prev_emb"], dtype=torch.float32))
        _copy_lin(net.enemy_fc1, w["enemy_fc1"])
        _copy_lin(net.enemy_fc2, w["enemy_fc2"])
        if has_mat and net.mat is not None:
            _copy_ln(net.mat.ln, w["mat"]["ln"])
            _copy_lin(net.mat.qkv, w["mat"]["qkv"])
            _copy_lin(net.mat.proj, w["mat"]["proj"])
            net.mat.tgt_ctx_gate.copy_(
                torch.tensor(w["mat"]["tgt_ctx_gate"], dtype=torch.float32)
            )
        _copy_lin(net.ally_fc1, w["ally_fc1"])
        _copy_lin(net.fc0, w["fc0"])
        _copy_ln(net.ln0, w["ln0"])
        _copy_ln(net.core_ln, w["core_ln"])
        _copy_lin(net.core_fc1, w["core_fc1"])
        _copy_lin(net.core_fc2, w["core_fc2"])
        if has_se and net.step_emb is not None:
            net.step_emb.copy_(torch.tensor(w["step_emb"], dtype=torch.float32))
        _copy_lin(net.fc2, w["fc2"])
        for r in range(3):
            _copy_lin(net.action_heads[r], w["action_heads"][r])
            _copy_lin(net.move_bin_heads[r], w["move_bin_heads"][r])
        net.act_cond_emb.weight.copy_(torch.tensor(w["act_cond_emb"], dtype=torch.float32))
        _copy_lin(net.mv_cond_fc, w["mv_cond_fc"])
        _copy_ln(net.mv_cond_ln, w["mv_cond_ln"])
        _copy_lin(net.move_off_head, w["move_off_head"])
        _copy_lin(net.target_q, w["target_q"])
        _copy_lin(net.target_k, w["target_k"])
        _copy_lin(net.target_b, w["target_b"])
        _copy_lin(net.ability_head, w["ability_head"])
    return net


def load_combat_v3_tensors(
    path: Path, *, sample_weight_power: float = 1.0
) -> tuple[dict[str, torch.Tensor], list[str]]:
    """Load train/validation_combat_v3.npz (or legacy v2 npz, padding enemy_feats 16->18)."""
    raw = np.load(path, allow_pickle=False)
    shas = [str(s) for s in raw["game_shas"].tolist()]
    ef = raw["enemy_feats"].astype(np.float32)
    if ef.shape[-1] == 16 and ENEMY_FEAT_DIM_V3 == 18:
        pad = np.zeros((ef.shape[0], ef.shape[1], 2), dtype=np.float32)
        ef = np.concatenate([ef, pad], axis=-1)

    base_w = raw["weight"].astype(np.float32)
    if "sample_weight" in raw.files:
        sw_raw = raw["sample_weight"].astype(np.float32)
        if abs(sample_weight_power - 1.0) > 1e-6:
            ratio = np.clip(sw_raw / np.maximum(base_w, 1e-6), 0.1, 16.0)
            sw = (base_w * (ratio ** float(sample_weight_power))).astype(np.float32)
        else:
            sw = sw_raw
    else:
        sw = base_w.copy()

    tensors = {
        "race_idx": torch.from_numpy(raw["race_idx"].astype(np.int64)),
        "actor_kind_idx": torch.from_numpy(raw["actor_kind_idx"].astype(np.int64)),
        "prev_orders": torch.from_numpy(raw["prev_orders"].astype(np.int64)),
        "actor_feats": torch.from_numpy(raw["actor_feats"].astype(np.float32)),
        "enemy_kind_idx": torch.from_numpy(raw["enemy_kind_idx"].astype(np.int64)),
        "enemy_mask": torch.from_numpy(raw["enemy_mask"].astype(np.float32)),
        "enemy_feats": torch.from_numpy(ef),
        "ally_kind_idx": torch.from_numpy(raw["ally_kind_idx"].astype(np.int64)),
        "ally_mask": torch.from_numpy(raw["ally_mask"].astype(np.float32)),
        "ally_feats": torch.from_numpy(raw["ally_feats"].astype(np.float32)),
        "action_label": torch.from_numpy(raw["action_label"].astype(np.int64)),
        "move_target": torch.from_numpy(raw["move_target"].astype(np.float32)),
        "move_mask": torch.from_numpy(raw["move_mask"].astype(np.float32)),
        "target_slot": torch.from_numpy(raw["target_slot"].astype(np.int64)),
        "ability_label": torch.from_numpy(raw["ability_label"].astype(np.int64)),
        "weight": torch.from_numpy(base_w),
        "sample_weight": torch.from_numpy(sw),
        "game_idx": torch.from_numpy(raw["game_idx"].astype(np.int64)),
        "tracker_lag": torch.from_numpy(raw["tracker_lag"].astype(np.int64)),
    }
    return tensors, shas


def _v3_batch_loss(
    net: ProCombatV3Net,
    data: dict[str, torch.Tensor],
    idx: torch.Tensor,
    device: torch.device,
    angle_centers: torch.Tensor,
    stride_centers: torch.Tensor,
    *,
    history_drop: float = 0.0,
    use_sample_weight: bool = True,
) -> tuple[torch.Tensor, dict[str, float]]:
    race = data["race_idx"][idx].to(device, non_blocking=True)
    ak = data["actor_kind_idx"][idx].to(device, non_blocking=True)
    prev = data["prev_orders"][idx].to(device, non_blocking=True)
    af = data["actor_feats"][idx].to(device, non_blocking=True)
    ek = data["enemy_kind_idx"][idx].to(device, non_blocking=True)
    em = data["enemy_mask"][idx].to(device, non_blocking=True)
    ef = data["enemy_feats"][idx].to(device, non_blocking=True)
    fk = data["ally_kind_idx"][idx].to(device, non_blocking=True)
    fm = data["ally_mask"][idx].to(device, non_blocking=True)
    ff = data["ally_feats"][idx].to(device, non_blocking=True)

    y_act = data["action_label"][idx].to(device, non_blocking=True)
    y_mv = data["move_target"][idx].to(device, non_blocking=True)
    m_mv = data["move_mask"][idx].to(device, non_blocking=True)
    y_tgt = data["target_slot"][idx].to(device, non_blocking=True)
    y_ab = data["ability_label"][idx].to(device, non_blocking=True)
    w_key = "sample_weight" if (use_sample_weight and "sample_weight" in data) else "weight"
    w = data[w_key][idx].to(device, non_blocking=True)

    if history_drop > 0.0:
        u = torch.rand(len(idx), device=device)
        full_drop = u < history_drop
        part_drop = (u >= history_drop) & (u < history_drop + 0.15)
        if full_drop.any():
            prev = prev.clone()
            prev[full_drop] = 0
            af = af.clone()
            af[full_drop, 29] = 1.0
        if part_drop.any():
            if not full_drop.any():
                prev = prev.clone()
            prev[part_drop, 1:] = 0

    outs = net.forward_steps(
        race,
        ak,
        prev,
        af,
        ek,
        em,
        ef,
        fk,
        fm,
        ff,
        cond_action=y_act,
        n_loops=net.max_loops,
    )
    n_l = len(outs)
    step_w = [float(k + 1) / float(n_l * (n_l + 1) / 2) for k in range(n_l)]
    w_sum = w.sum().clamp_min(1e-6)

    mv_sel = m_mv > 0.5
    if mv_sel.any():
        mw = w[mv_sel]
        mw_sum = mw.sum().clamp_min(1e-6)
        b_idx, d_th, d_st = encode_vqbet_targets(y_mv[mv_sel], angle_centers, stride_centers)
        ar_mv = torch.arange(b_idx.size(0), device=device)
    else:
        mw = mw_sum = b_idx = d_th = d_st = ar_mv = None

    tgt_sel = y_tgt >= 0
    tw = w[tgt_sel] if tgt_sel.any() else None
    tw_sum = tw.sum().clamp_min(1e-6) if tw is not None else None

    ab_sel = y_ab >= 0
    aw = w[ab_sel] if ab_sel.any() else None
    aw_sum = aw.sum().clamp_min(1e-6) if aw is not None else None

    total = af.new_zeros(())
    last_parts: dict[str, float] = {}
    for wk, (al, mb, mo, tl, abl, _) in zip(step_w, outs):
        l_act = (F.cross_entropy(al, y_act, reduction="none") * w).sum() / w_sum
        if mv_sel.any():
            assert mw is not None and mw_sum is not None and b_idx is not None
            assert d_th is not None and d_st is not None and ar_mv is not None
            l_bin = (F.cross_entropy(mb[mv_sel], b_idx, reduction="none") * mw).sum() / mw_sum
            off = mo[mv_sel].view(-1, NUM_VQ_BINS, 2)[ar_mv, b_idx]
            p_dth = DTHETA_MAX * torch.tanh(off[:, 0])
            p_dst = DSTRIDE_MAX * torch.tanh(off[:, 1])
            l_th = (
                F.smooth_l1_loss(p_dth, d_th, beta=0.10, reduction="none") * mw
            ).sum() / mw_sum
            l_st = (
                F.smooth_l1_loss(p_dst, d_st, beta=0.15, reduction="none") * mw
            ).sum() / mw_sum
            l_mv = 0.35 * l_bin + 1.20 * l_th + 1.00 * l_st
        else:
            l_mv = af.new_zeros(())

        if tgt_sel.any():
            assert tw is not None and tw_sum is not None
            l_tgt = (
                F.cross_entropy(tl[tgt_sel], y_tgt[tgt_sel], reduction="none") * tw
            ).sum() / tw_sum
        else:
            l_tgt = af.new_zeros(())

        if ab_sel.any():
            assert aw is not None and aw_sum is not None
            l_ab = (
                F.cross_entropy(abl[ab_sel], y_ab[ab_sel], reduction="none") * aw
            ).sum() / aw_sum
        else:
            l_ab = af.new_zeros(())

        step_tot = l_act + l_mv + 0.40 * l_tgt + 0.50 * l_ab
        total = total + wk * step_tot
        last_parts = {
            "total": float(step_tot.detach()),
            "action": float(l_act.detach()),
            "move": float(l_mv.detach()),
            "target": float(l_tgt.detach()),
            "ability": float(l_ab.detach()),
        }

    return total, last_parts


@torch.no_grad()
def predict_v3_dataset(
    net: ProCombatV3Net,
    data: dict[str, torch.Tensor],
    device: torch.device,
    *,
    adaptive: bool = True,
    fixedpt_eps: float = DEFAULT_FIXEDPT_EPS,
    min_loops: int = DEFAULT_MIN_LOOPS,
    batch_size: int = 8192,
) -> dict[str, np.ndarray]:
    """Predict action, target, ability, and BOTH pred_act & chosen_act VQ-BeT move outputs."""
    net.eval()
    n = len(data["action_label"])
    act_all = np.empty((n, pcs.NUM_ACTIONS), dtype=np.float32)
    tgt_all = np.empty((n, pcs.K_ENEMIES), dtype=np.float32)
    ab_all = np.empty((n, net.num_abilities), dtype=np.float32)
    mv_bin_ch = np.empty((n, NUM_VQ_BINS), dtype=np.float32)
    mv_off_ch = np.empty((n, NUM_VQ_BINS * 2), dtype=np.float32)
    mv_bin_pr = np.empty((n, NUM_VQ_BINS), dtype=np.float32)
    mv_off_pr = np.empty((n, NUM_VQ_BINS * 2), dtype=np.float32)
    loops_all = np.empty(n, dtype=np.int64)

    for start in range(0, n, batch_size):
        sl = slice(start, min(n, start + batch_size))
        race = data["race_idx"][sl].to(device)
        y_act = data["action_label"][sl].to(device)
        out = net.forward_adaptive(
            race,
            data["actor_kind_idx"][sl].to(device),
            data["prev_orders"][sl].to(device),
            data["actor_feats"][sl].to(device),
            data["enemy_kind_idx"][sl].to(device),
            data["enemy_mask"][sl].to(device),
            data["enemy_feats"][sl].to(device),
            data["ally_kind_idx"][sl].to(device),
            data["ally_mask"][sl].to(device),
            data["ally_feats"][sl].to(device),
            cond_action=y_act,
            adaptive=adaptive,
            fixedpt_eps=fixedpt_eps,
            min_loops=min_loops,
        )
        act_all[sl] = out["action_logits"].cpu().numpy()
        tgt_all[sl] = out["target_logits"].cpu().numpy()
        ab_all[sl] = out["ability_logits"].cpu().numpy()
        mv_bin_ch[sl] = out["move_bin_logits"].cpu().numpy()
        mv_off_ch[sl] = out["move_off"].cpu().numpy()
        loops_all[sl] = out["loops_used"].cpu().numpy()

        pred_a = out["action_logits"][:, 1:].argmax(dim=-1) + 1
        mb_p, mo_p = net.move_from_h2_action(out["h2"], pred_a, race)
        mv_bin_pr[sl] = mb_p.cpu().numpy()
        mv_off_pr[sl] = mo_p.cpu().numpy()

    return {
        "action_logits": act_all,
        "target_logits": tgt_all,
        "ability_logits": ab_all,
        "mv_bin_chosen": mv_bin_ch,
        "mv_off_chosen": mv_off_ch,
        "mv_bin_pred": mv_bin_pr,
        "mv_off_pred": mv_off_pr,
        "loops_used": loops_all,
    }


def calibrate_v3_on_validation(
    act_logits: np.ndarray,
    race_idx: np.ndarray,
    y_act: np.ndarray,
    prev_orders: np.ndarray,
    weights: np.ndarray,
) -> dict[str, dict[str, float]]:
    """Tune per-race temperature, noop_bias, and wide-range cast_bias strictly on unweighted val."""
    calibration: dict[str, dict[str, float]] = {}
    cast_mask = np.isin(y_act, (11, 12, 13))
    prev_cast = np.isin(prev_orders[:, 0], (12, 13, 14))
    for r_i, race in enumerate(pcs.RACES):
        sel = race_idx == r_i
        if not sel.any():
            calibration[race] = {"temperature": 1.0, "noop_bias": 0.0, "cast_bias": 0.0}
            continue
        logits_r = torch.from_numpy(act_logits[sel])
        y_r = torch.from_numpy(y_act[sel])
        w_r = torch.from_numpy(weights[sel])
        w_sum = w_r.sum().clamp_min(1e-6)

        best_temp = 1.0
        best_ll = float("inf")
        for temp in np.linspace(0.65, 1.45, 33):
            ll = float(
                (F.cross_entropy(logits_r / float(temp), y_r, reduction="none") * w_r).sum()
                / w_sum
            )
            if ll < best_ll:
                best_ll = ll
                best_temp = float(temp)

        emp_noop = float(w_r[y_r == 0].sum() / w_sum)
        best_bias = 0.0
        best_obj = float("inf")
        for bias in np.linspace(-0.80, 0.80, 65):
            adj = logits_r.clone()
            adj[:, 0] += float(bias)
            scaled = adj / best_temp
            probs = scaled.softmax(dim=1)
            pred_noop = float((probs[:, 0] * w_r).sum() / w_sum)
            ll = float((F.cross_entropy(scaled, y_r, reduction="none") * w_r).sum() / w_sum)
            obj = ll + 2.0 * abs(pred_noop - emp_noop)
            if obj < best_obj:
                best_obj = obj
                best_bias = float(bias)

        fresh_r = torch.from_numpy((~prev_cast)[sel])
        wf = w_r[fresh_r]
        wf_sum = wf.sum().clamp_min(1e-6)
        emp_fc = float(w_r[fresh_r & torch.from_numpy(cast_mask[sel])].sum() / wf_sum)
        base_adj = logits_r.clone()
        base_adj[:, 0] += best_bias
        best_cb = 0.0
        best_cb_obj = float("inf")
        # Wide cast_bias range [-1.50, 0.60] corrects stratified 3x spell oversampling cleanly.
        for cb in np.linspace(-1.50, 0.60, 85):
            adj = base_adj.clone()
            adj[:, 11:14] += float(cb)
            scaled = adj / best_temp
            ll = float((F.cross_entropy(scaled, y_r, reduction="none") * w_r).sum() / w_sum)
            probs = scaled.softmax(dim=1)
            pred_fc = float((probs[fresh_r, 11:14].sum(dim=1) * wf).sum() / wf_sum)
            argmax_fc = float(
                ((scaled[fresh_r].argmax(dim=1) >= 11).float() * wf).sum() / wf_sum
            )
            obj = ll + 2.0 * abs(pred_fc - emp_fc) + 1.0 * abs(argmax_fc - emp_fc)
            if obj < best_cb_obj:
                best_cb_obj = obj
                best_cb = float(cb)

        # Final temperature polish after noop_bias + cast_bias absorption
        adj_f = base_adj.clone()
        adj_f[:, 11:14] += best_cb
        best_temp_f = best_temp
        best_ll_f = float("inf")
        for temp in np.linspace(0.65, 1.45, 33):
            ll = float(
                (F.cross_entropy(adj_f / float(temp), y_r, reduction="none") * w_r).sum()
                / w_sum
            )
            if ll < best_ll_f:
                best_ll_f = ll
                best_temp_f = float(temp)

        calibration[race] = {
            "temperature": round(best_temp_f, 4),
            "noop_bias": round(best_bias, 4),
            "cast_bias": round(best_cb, 4),
        }
    return calibration


def build_v3_spell_thresholds(
    val_data: dict[str, torch.Tensor],
    act_logits: np.ndarray,
    ab_logits: np.ndarray,
    calibration: dict[str, dict[str, float]],
) -> dict[str, float]:
    """Preserve calibrated v2.5 thresholds and calibrate any new v3 abilities on validation."""
    thresholds: dict[str, float] = dict(pcs.DEFAULT_SPELL_THRESHOLDS)
    n_ab = ab_logits.shape[1]
    race = val_data["race_idx"].numpy()
    y_ab = val_data["ability_label"].numpy()
    prev = val_data["prev_orders"].numpy()

    cal_logits = act_logits.copy()
    for r_i, r_name in enumerate(pcs.RACES):
        sel = race == r_i
        cal_logits[sel, 0] += calibration[r_name]["noop_bias"]
        cal_logits[sel, 11:14] += calibration[r_name].get("cast_bias", 0.0)
        cal_logits[sel] /= calibration[r_name]["temperature"]
    act13_probs = torch.from_numpy(cal_logits[:, 1:]).softmax(dim=1).numpy()
    p_cast_act13 = act13_probs[:, 10:13].sum(axis=1)
    fresh = ~np.isin(prev[:, 0], (12, 13, 14))

    for ab in pcs.ABILITIES[:n_ab]:
        key = str(ab.base75689_api_id)
        if key in thresholds:
            continue
        sel = (y_ab == ab.index) & fresh
        if int(sel.sum()) >= 20:
            q35 = float(np.quantile(p_cast_act13[sel], 0.35))
            thresholds[key] = round(min(0.35, max(0.025, q35)), 4)
        else:
            thresholds[key] = 0.08
    return thresholds


def evaluate_v3_predictions(
    data: dict[str, torch.Tensor],
    preds: dict[str, np.ndarray],
    calibration: dict[str, dict[str, float]],
) -> dict[str, Any]:
    """Full validation audit: 14-class, Act-13, VQ-BeT move (pred & chosen), target, spells, rare units."""
    race = data["race_idx"].numpy()
    y_act = data["action_label"].numpy()
    y_mv = data["move_target"].numpy()
    m_mv = data["move_mask"].numpy() > 0.5
    y_tgt = data["target_slot"].numpy()
    y_ab = data["ability_label"].numpy()
    ak = data["actor_kind_idx"].numpy()
    ek = data["enemy_kind_idx"].numpy()
    w = data["weight"].numpy().astype(np.float64)
    lag = data["tracker_lag"].numpy()
    e_feats = data["enemy_feats"].numpy()
    e_mask = data["enemy_mask"].numpy()

    act_logits = preds["action_logits"]
    tgt_logits = preds["target_logits"]
    ab_logits = preds["ability_logits"]
    loops_used = preds["loops_used"]

    cal_logits = act_logits.copy()
    for r_i, r_name in enumerate(pcs.RACES):
        sel = race == r_i
        if sel.any():
            cal_logits[sel, 0] += calibration[r_name]["noop_bias"]
            cal_logits[sel, 11:14] += float(calibration[r_name].get("cast_bias", 0.0))
            cal_logits[sel] /= calibration[r_name]["temperature"]

    cal_t = torch.from_numpy(cal_logits)
    y_t = torch.from_numpy(y_act)
    probs_14 = cal_t.softmax(dim=1).numpy()
    ll_14_all = F.cross_entropy(cal_t, y_t, reduction="none").numpy()
    pred_14 = cal_logits.argmax(axis=1)
    w_sum = max(float(w.sum()), 1e-9)

    active_sel = y_act > 0
    if active_sel.any():
        act13_logits = torch.from_numpy(cal_logits[active_sel, 1:])
        act13_y = torch.from_numpy(y_act[active_sel] - 1)
        act13_w = w[active_sel]
        act13_ll = float(
            (F.cross_entropy(act13_logits, act13_y, reduction="none").numpy() * act13_w).sum()
            / max(float(act13_w.sum()), 1e-9)
        )
        act13_acc = float(
            ((act13_logits.argmax(dim=1).numpy() == act13_y.numpy()) * act13_w).sum()
            / max(float(act13_w.sum()), 1e-9)
        )
    else:
        act13_ll = 0.0
        act13_acc = 0.0

    per_class = {}
    obs_14 = np.zeros(pcs.NUM_ACTIONS, dtype=np.float64)
    exp_14 = np.zeros(pcs.NUM_ACTIONS, dtype=np.float64)
    for c in range(pcs.NUM_ACTIONS):
        obs_w = float(w[y_act == c].sum())
        pred_w = float(w[pred_14 == c].sum())
        tp_w = float(w[(y_act == c) & (pred_14 == c)].sum())
        obs_14[c] = obs_w
        exp_14[c] = float((probs_14[:, c] * w).sum())
        per_class[pcs.ACTION_FAMILIES[c]] = {
            "true_weight": round(obs_w, 1),
            "pred_weight": round(pred_w, 1),
            "recall": round(tp_w / obs_w, 4) if obs_w > 0 else 0.0,
            "precision": round(tp_w / pred_w, 4) if pred_w > 0 else 0.0,
        }

    jsd_14, tv_14 = _jsd_tv_bits(obs_14, exp_14)
    jsd_13, tv_13 = _jsd_tv_bits(obs_14[1:], exp_14[1:])

    by_race: dict[str, Any] = {}
    for r_i, r_name in enumerate(pcs.RACES):
        rs = race == r_i
        if not rs.any():
            continue
        rw = w[rs]
        r_obs = np.array([rw[y_act[rs] == c].sum() for c in range(pcs.NUM_ACTIONS)])
        r_exp = (probs_14[rs] * rw[:, None]).sum(axis=0)
        r_jsd14, r_tv14 = _jsd_tv_bits(r_obs, r_exp)
        r_jsd13, r_tv13 = _jsd_tv_bits(r_obs[1:], r_exp[1:])
        by_race[r_name] = {
            "rows": int(rs.sum()),
            "weight": round(float(rw.sum()), 1),
            "acc_14": round(float(((pred_14[rs] == y_act[rs]) * rw).sum() / rw.sum()), 4),
            "ll_14": round(float((ll_14_all[rs] * rw).sum() / rw.sum()), 5),
            "jsd_14_bits": round(r_jsd14, 5),
            "tv_14": round(r_tv14, 5),
            "jsd_active13_bits": round(r_jsd13, 5),
            "tv_active13": round(r_tv13, 5),
        }

    # Legacy 7-class projection (apples-to-apples vs v1/v2)
    ab_probs = torch.from_numpy(ab_logits).softmax(dim=1).numpy()
    leg_y = _legacy_label(y_act, y_ab)
    leg_sel = leg_y >= 0
    legacy_report: dict[str, Any] = {}
    if leg_sel.any():
        leg_probs = _project_to_legacy_7(probs_14[leg_sel], ab_probs[leg_sel])
        leg_w = w[leg_sel]
        leg_truth = leg_y[leg_sel]
        leg_ll_rows = -np.log(
            np.clip(leg_probs[np.arange(len(leg_truth)), leg_truth], 1e-12, 1.0)
        )
        leg_pred = leg_probs.argmax(axis=1)
        legacy_report["all_causal"] = {
            "weight": round(float(leg_w.sum()), 1),
            "accuracy": round(
                float(((leg_pred == leg_truth) * leg_w).sum() / max(float(leg_w.sum()), 1e-9)), 4
            ),
            "log_loss": round(
                float((leg_ll_rows * leg_w).sum() / max(float(leg_w.sum()), 1e-9)), 5
            ),
            "v1_val_pooled_ll": V1_VAL_POOLED_LL,
            "per_class_recall": {
                LEGACY_ACTIONS[c_i]: (
                    round(
                        float(leg_w[(leg_truth == c_i) & (leg_pred == c_i)].sum())
                        / float(leg_w[leg_truth == c_i].sum()),
                        4,
                    )
                    if float(leg_w[leg_truth == c_i].sum()) > 0
                    else 0.0
                )
                for c_i in range(len(LEGACY_ACTIONS))
            },
        }
        lag36 = lag[leg_sel] <= 36
        if lag36.any():
            lw = leg_w[lag36]
            legacy_report["lag_le_36"] = {
                "weight": round(float(lw.sum()), 1),
                "accuracy": round(
                    float(((leg_pred[lag36] == leg_truth[lag36]) * lw).sum() / lw.sum()), 4
                ),
                "log_loss": round(float((leg_ll_rows[lag36] * lw).sum() / lw.sum()), 5),
            }

    # VQ-BeT move metrics for BOTH chosen_act (Rust post-Q-rerank execution) and pred_act
    move_metrics: dict[str, Any] = {}
    if m_mv.any():
        mw = w[m_mv]
        mw_sum = max(float(mw.sum()), 1e-9)
        flank_m = m_mv & ((y_act == 7) | (y_act == 8))
        fw = w[flank_m]
        fw_sum = max(float(fw.sum()), 1e-9)
        ang_c = torch.tensor(ANGLE_CENTERS_RAD, dtype=torch.float32)
        str_c = torch.tensor(STRIDE_CENTERS_LOG, dtype=torch.float32)
        b_true, _, _ = encode_vqbet_targets(torch.from_numpy(y_mv[m_mv]), ang_c, str_c)
        a_true_np = (b_true.numpy() // VQ_STRIDE_BINS)
        flank_in_mv = (y_act[m_mv] == 7) | (y_act[m_mv] == 8)

        for mode, b_key, o_key in (
            ("chosen_act", "mv_bin_chosen", "mv_off_chosen"),
            ("pred_act", "mv_bin_pred", "mv_off_pred"),
        ):
            mb = torch.from_numpy(preds[b_key][m_mv])
            mo = torch.from_numpy(preds[o_key][m_mv])
            px, py, ps, _ = decode_vqbet_torch(mb, mo, ang_c, str_c)
            dx = px.numpy()
            dy = py.numpy()
            st = ps.numpy()
            cos_sim = np.clip(dx * y_mv[m_mv, 0] + dy * y_mv[m_mv, 1], -1.0, 1.0)
            ang_err = np.degrees(np.arccos(cos_sim))
            st_tiles = np.abs(
                np.clip(np.expm1(st), MIN_STRIDE_TILES, MAX_STRIDE_TILES)
                - np.clip(np.expm1(y_mv[m_mv, 2]), MIN_STRIDE_TILES, MAX_STRIDE_TILES)
            )
            vq_nll = float(
                (F.cross_entropy(mb, b_true, reduction="none").numpy() * mw).sum() / mw_sum
            )
            probs24 = F.softmax(mb, dim=-1).numpy().reshape(-1, VQ_ANGLE_BINS, VQ_STRIDE_BINS)
            ang_p = probs24.sum(axis=2)
            a_top2 = np.argsort(ang_p, axis=1)[:, -2:]
            a_t1 = float(((a_top2[:, -1] == a_true_np) * mw).sum() / mw_sum) * 100.0
            a_t2 = (
                float(
                    (((a_top2[:, -1] == a_true_np) | (a_top2[:, -2] == a_true_np)) * mw).sum()
                    / mw_sum
                )
                * 100.0
            )
            rec_m: dict[str, Any] = {
                "rows": int(m_mv.sum()),
                "mean_angle_deg": round(float((ang_err * mw).sum() / mw_sum), 2),
                "median_angle_deg": round(float(np.median(ang_err)), 2),
                "within_22_5_pct": round(100.0 * float(((ang_err <= 22.5) * mw).sum() / mw_sum), 2),
                "within_45_pct": round(100.0 * float(((ang_err <= 45.0) * mw).sum() / mw_sum), 2),
                "stride_mae_tiles": round(float((st_tiles * mw).sum() / mw_sum), 2),
                "vq_bin_nll": round(vq_nll, 4),
                "vq_angle_top1_pct": round(a_t1, 2),
                "vq_angle_top2_pct": round(a_t2, 2),
            }
            if flank_m.any():
                f_dx = dx[flank_in_mv]
                f_dy = dy[flank_in_mv]
                f_cos = np.clip(
                    f_dx * y_mv[flank_m, 0] + f_dy * y_mv[flank_m, 1], -1.0, 1.0
                )
                f_ang = np.degrees(np.arccos(f_cos))
                rec_m["flank_angle_mae_deg"] = round(float((f_ang * fw).sum() / fw_sum), 2)
                rec_m["flank_center_collapse_pct"] = round(
                    100.0 * float(((np.abs(f_dy) < 0.40) * fw).sum() / fw_sum), 2
                )
                rec_m["vq_flank_angle_top2_pct"] = round(
                    100.0
                    * float(
                        (
                            (
                                (a_top2[flank_in_mv, -1] == a_true_np[flank_in_mv])
                                | (a_top2[flank_in_mv, -2] == a_true_np[flank_in_mv])
                            )
                            * fw
                        ).sum()
                        / fw_sum
                    ),
                    2,
                )
            move_metrics[mode] = rec_m

    # Target ranking metrics
    tgt_sel = y_tgt >= 0
    tgt_metrics: dict[str, Any] = {}
    if tgt_sel.any():
        tl = torch.from_numpy(tgt_logits[tgt_sel])
        ty = torch.from_numpy(y_tgt[tgt_sel])
        tw = w[tgt_sel]
        tw_sum = max(float(tw.sum()), 1e-9)
        tgt_pred = tl.argmax(dim=1).numpy()
        nearest_hit = (y_tgt[tgt_sel] == 0).astype(np.float64)
        prior_col = e_feats[tgt_sel, :, 11] * e_mask[tgt_sel]
        repeat_pick = np.where(prior_col.max(axis=1) > 0.5, prior_col.argmax(axis=1), 0)
        repeat_hit = (repeat_pick == y_tgt[tgt_sel]).astype(np.float64)
        learned_hit = (tgt_pred == y_tgt[tgt_sel]).astype(np.float64)
        tgt_ll = float((F.cross_entropy(tl, ty, reduction="none").numpy() * tw).sum() / tw_sum)
        tgt_metrics = {
            "rows": int(tgt_sel.sum()),
            "weight": round(tw_sum, 1),
            "nearest_acc": round(float((nearest_hit * tw).sum() / tw_sum), 4),
            "repeat_acc": round(float((repeat_hit * tw).sum() / tw_sum), 4),
            "learned_acc": round(float((learned_hit * tw).sum() / tw_sum), 4),
            "log_loss": round(tgt_ll, 4),
        }

    # Ability cast metrics (all N abilities + rare v3 spells)
    ab_sel = y_ab >= 0
    ab_metrics: dict[str, Any] = {}
    if ab_sel.any():
        al = ab_logits[ab_sel]
        ay = y_ab[ab_sel]
        aw = w[ab_sel]
        a_kinds = ak[ab_sel]
        aw_sum = max(float(aw.sum()), 1e-9)
        unmasked_acc = float(((al.argmax(axis=1) == ay) * aw).sum() / aw_sum)
        n_ab_cols = al.shape[1]
        n_u = len(pcs.UNIT_IDS)
        legal_mask = np.full((n_u, n_ab_cols), -1e9, dtype=np.float32)
        for ab in pcs.ABILITIES[:n_ab_cols]:
            for uid in ab.actor_unit_ids:
                u_i = pcs.UNIT_ID_TO_IDX.get(uid)
                if u_i is not None:
                    legal_mask[u_i, ab.index] = 0.0
        masked_logits = al + legal_mask[np.clip(a_kinds, 0, n_u - 1)]
        masked_pred = masked_logits.argmax(axis=1)
        masked_acc = float(((masked_pred == ay) * aw).sum() / aw_sum)
        n_legal = (legal_mask[np.clip(a_kinds, 0, n_u - 1)] > -1e5).sum(axis=1)
        multi = n_legal >= 2
        multi_acc = (
            float(((masked_pred[multi] == ay[multi]) * aw[multi]).sum() / aw[multi].sum())
            if multi.any()
            else 0.0
        )
        new_v3_ab = ay >= 31
        new_v3_acc = (
            float(
                ((masked_pred[new_v3_ab] == ay[new_v3_ab]) * aw[new_v3_ab]).sum()
                / aw[new_v3_ab].sum()
            )
            if new_v3_ab.any()
            else 0.0
        )
        ab_metrics = {
            "rows": int(ab_sel.sum()),
            "weight": round(aw_sum, 1),
            "num_abilities": int(n_ab_cols),
            "unmasked_acc": round(unmasked_acc, 4),
            "actor_masked_acc": round(masked_acc, 4),
            "multi_spell_caster_acc": round(multi_acc, 4),
            "multi_spell_rows": int(multi.sum()),
            "v3_new_abilities_rows": int(new_v3_ab.sum()),
            "v3_new_abilities_masked_acc": round(new_v3_acc, 4),
        }

    # Rare unit/structure slice + causal slots 16/17 coverage audit
    rare_idxs = {
        pcs.UNIT_ID_TO_IDX[uid]
        for uid in RARE_TRACKED_UNIT_IDS
        if uid in pcs.UNIT_ID_TO_IDX
    }
    rare_mask = np.isin(ak, list(rare_idxs)) | np.any(
        np.isin(ek, list(rare_idxs)) & (e_mask > 0.5), axis=1
    )
    rare_metrics: dict[str, Any] = {"rows": int(rare_mask.sum())}
    if rare_mask.any():
        rw = w[rare_mask]
        rw_s = max(float(rw.sum()), 1e-9)
        rare_metrics["acc_14"] = round(
            float(((pred_14[rare_mask] == y_act[rare_mask]) * rw).sum() / rw_s), 4
        )
        rare_metrics["ll_14"] = round(float((ll_14_all[rare_mask] * rw).sum() / rw_s), 5)

    # First-cast & transition diagnostics
    prev_np = data["prev_orders"].numpy()
    first_cast_sel = np.isin(y_act, (11, 12, 13)) & (~np.isin(prev_np[:, 0], (12, 13, 14)))
    first_cast_rec = (
        float(
            (np.isin(pred_14[first_cast_sel], (11, 12, 13)) * w[first_cast_sel]).sum()
            / w[first_cast_sel].sum()
        )
        if first_cast_sel.any()
        else 0.0
    )

    slot16_active = float(((e_feats[:, :, 16] > 1e-4) & (e_mask > 0.5)).any(axis=1).mean())
    slot17_active = float(((e_feats[:, :, 17] > 0.5) & (e_mask > 0.5)).any(axis=1).mean())

    a_feats = data["actor_feats"].numpy()
    hazard_slice: dict[str, Any] = {}
    if a_feats.shape[-1] >= ACTOR_FEAT_DIM_V4:
        in_haz = a_feats[:, 42] > 0.5
        near_haz = (a_feats[:, 46] > 1e-4) | in_haz
        hazard_slice = {
            "near_hazard_rows": int(near_haz.sum()),
            "near_hazard_frac": round(float(near_haz.mean()), 5),
            "in_hazard_rows": int(in_haz.sum()),
            "in_hazard_frac": round(float(in_haz.mean()), 5),
        }
        if in_haz.any():
            hw = w[in_haz]
            hw_s = max(float(hw.sum()), 1e-9)
            hazard_slice["in_hazard_acc_14"] = round(
                float(((pred_14[in_haz] == y_act[in_haz]) * hw).sum() / hw_s), 4
            )
            hazard_slice["in_hazard_ll_14"] = round(
                float((ll_14_all[in_haz] * hw).sum() / hw_s), 5
            )
            mv_cls = np.isin(y_act[in_haz], (4, 5, 6, 7, 8))
            hazard_slice["in_hazard_emp_move_rate"] = round(
                float((mv_cls * hw).sum() / hw_s), 4
            )
            hazard_slice["in_hazard_pred_move_prob"] = round(
                float((probs_14[in_haz, 4:9].sum(axis=1) * hw).sum() / hw_s), 4
            )

    ht_idxs = {
        pcs.UNIT_ID_TO_IDX[uid]
        for uid in HIGH_THREAT_UNIT_IDS_V4
        if uid in pcs.UNIT_ID_TO_IDX
    }
    backline_ht = np.any(np.isin(ek[:, 4:], list(ht_idxs)) & (e_mask[:, 4:] > 0.5), axis=1)
    backline_slice: dict[str, Any] = {
        "rows": int(backline_ht.sum()),
        "frac": round(float(backline_ht.mean()), 5),
    }
    if backline_ht.any():
        bw = w[backline_ht]
        bw_s = max(float(bw.sum()), 1e-9)
        backline_slice["acc_14"] = round(
            float(((pred_14[backline_ht] == y_act[backline_ht]) * bw).sum() / bw_s), 4
        )
        backline_slice["ll_14"] = round(
            float((ll_14_all[backline_ht] * bw).sum() / bw_s), 5
        )

    out_eval: dict[str, Any] = {
        "overall_14": {
            "rows": len(y_act),
            "weight": round(w_sum, 1),
            "accuracy": round(float(((pred_14 == y_act) * w).sum() / w_sum), 4),
            "log_loss": round(float((ll_14_all * w).sum() / w_sum), 5),
            "jsd_14_bits": round(jsd_14, 5),
            "tv_14": round(tv_14, 5),
            "active_13_accuracy": round(act13_acc, 4),
            "active_13_log_loss": round(act13_ll, 5),
            "jsd_active13_bits": round(jsd_13, 5),
            "tv_active13": round(tv_13, 5),
            "first_cast_recall": round(first_cast_rec, 4),
            "mean_loops_used": round(float(loops_used.mean()), 4),
            "slot16_focus_active_frac": round(slot16_active, 5),
            "slot17_aoe_marked_frac": round(slot17_active, 5),
        },
        "by_race": by_race,
        "per_class_14": per_class,
        "legacy_7_comparison": legacy_report,
        "move_vqbet": move_metrics,
        "target_rank": tgt_metrics,
        "ability_cast": ab_metrics,
        "rare_units_slice": rare_metrics,
        "backline_high_threat_slice": backline_slice,
    }
    if hazard_slice:
        out_eval["hazard_active_slice"] = hazard_slice
    return out_eval


@torch.no_grad()
def probe_v4_hazards_and_backline(
    net: ProCombatV3Net,
    val_data: dict[str, torch.Tensor],
    device: torch.device,
    *,
    adaptive: bool = True,
    fixedpt_eps: float = DEFAULT_FIXEDPT_EPS,
    min_loops: int = DEFAULT_MIN_LOOPS,
    max_rows: int = 4096,
) -> dict[str, float]:
    """Causal counterfactual probes for v4 ground-hazard dodging and backline-caster awareness."""
    if net.actor_feat_dim < ACTOR_FEAT_DIM_V4:
        return {}
    net.eval()
    af_all = val_data["actor_feats"]
    clean_idx = torch.nonzero(
        (af_all[:, 42] < 0.5) & (af_all[:, 46] < 1e-4), as_tuple=False
    ).squeeze(-1)
    if len(clean_idx) == 0:
        clean_idx = torch.arange(len(af_all))
    sel = clean_idx[: min(len(clean_idx), max_rows)]

    race = val_data["race_idx"][sel].to(device)
    ak = val_data["actor_kind_idx"][sel].to(device)
    prev = val_data["prev_orders"][sel].to(device)
    af0 = val_data["actor_feats"][sel].to(device)
    ek = val_data["enemy_kind_idx"][sel].to(device)
    em = val_data["enemy_mask"][sel].to(device)
    ef = val_data["enemy_feats"][sel].to(device)
    fk = val_data["ally_kind_idx"][sel].to(device)
    fm = val_data["ally_mask"][sel].to(device)
    ff = val_data["ally_feats"][sel].to(device)

    ang_c = torch.tensor(ANGLE_CENTERS_RAD, dtype=torch.float32, device=device)
    str_c = torch.tensor(STRIDE_CENTERS_LOG, dtype=torch.float32, device=device)

    def _run(
        af_in: torch.Tensor,
        ek_in: torch.Tensor | None = None,
        em_in: torch.Tensor | None = None,
        ef_in: torch.Tensor | None = None,
    ) -> tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]:
        out = net.forward_adaptive(
            race,
            ak,
            prev,
            af_in,
            ek if ek_in is None else ek_in,
            em if em_in is None else em_in,
            ef if ef_in is None else ef_in,
            fk,
            fm,
            ff,
            adaptive=adaptive,
            fixedpt_eps=fixedpt_eps,
            min_loops=min_loops,
        )
        probs = F.softmax(out["action_logits"], dim=-1)
        cx, cy, _, _ = decode_vqbet_torch(out["move_bin_logits"], out["move_off"], ang_c, str_c)
        return probs, cx, cy, out["target_logits"]

    p_base, cx_base, _cy_base, _ = _run(af0)
    p_move_base = p_base[:, 4:9].sum(dim=-1)
    p_back_base = p_base[:, 5:7].sum(dim=-1)
    p_left_base = p_base[:, 7]
    p_right_base = p_base[:, 8]

    results: dict[str, float] = {}
    # 1. Ground-hazard probes across DoT AoE (0), Delayed Burst (1), Zone CC (2)
    for cname, cat_col, urg in (
        ("dot_aoe", 47, 0.85),
        ("delayed_burst", 48, 0.90),
        ("zone_cc", 49, 0.80),
    ):
        # Hazard centered slightly in front (dx=+0.15, dy=0.0): unit inside should retreat/move away
        af_f = af0.clone()
        af_f[:, 42:50] = 0.0
        af_f[:, 42] = 1.0
        af_f[:, 43] = 0.15
        af_f[:, 44] = 0.0
        af_f[:, 45] = -0.15
        af_f[:, 46] = urg
        af_f[:, cat_col] = 1.0
        pf, cxf, _, _ = _run(af_f)
        results[f"{cname}_front_delta_p_move"] = round(
            float((pf[:, 4:9].sum(dim=-1) - p_move_base).mean()), 5
        )
        results[f"{cname}_front_delta_p_back"] = round(
            float((pf[:, 5:7].sum(dim=-1) - p_back_base).mean()), 5
        )
        results[f"{cname}_front_vq_away_cos_delta"] = round(
            float(((-cxf) - (-cx_base)).mean()), 5
        )

    # Directional lateral dodge probe (DoT AoE on left vs right -> dodge opposite lateral!)
    af_l = af0.clone()
    af_l[:, 42:50] = 0.0
    af_l[:, 42] = 1.0
    af_l[:, 43] = 0.0
    af_l[:, 44] = 0.18
    af_l[:, 45] = -0.15
    af_l[:, 46] = 0.90
    af_l[:, 47] = 1.0
    pl, _, cyl, _ = _run(af_l)

    af_r = af_l.clone()
    af_r[:, 44] = -0.18
    pr, _, cyr, _ = _run(af_r)

    results["lateral_left_haz_delta_p_right_minus_left"] = round(
        float(((pl[:, 8] - pl[:, 7]) - (p_right_base - p_left_base)).mean()), 5
    )
    results["lateral_right_haz_delta_p_left_minus_right"] = round(
        float(((pr[:, 7] - pr[:, 8]) - (p_left_base - p_right_base)).mean()), 5
    )
    results["lateral_vq_dodge_sep"] = round(float((cyr - cyl).mean()), 5)

    # 2. Backline high-threat awareness probe: replace slot 4 with HT (75) / Lurker (503) vs Zergling (105)
    sling_idx = pcs.UNIT_ID_TO_IDX.get(105, 1)
    ht_idx = pcs.UNIT_ID_TO_IDX.get(75, 1)
    lurker_idx = pcs.UNIT_ID_TO_IDX.get(503, 1)
    ek_ling = ek.clone()
    em_4 = em.clone()
    ef_4 = ef.clone()
    em_4[:, 4] = 1.0
    ef_4[:, 4, :] = 0.0
    ef_4[:, 4, 0] = 0.55  # dx/16 ~ 8.8t
    ef_4[:, 4, 1] = 0.10
    ef_4[:, 4, 2] = 0.56  # dist/16
    ef_4[:, 4, 3] = 0.50
    ef_4[:, 4, 4] = 1.0
    ek_ling[:, 4] = sling_idx
    ef_ling = ef_4.clone()
    ef_ling[:, 4, 6] = 0.025  # value_k Zergling
    ef_ling[:, 4, 9] = 0.0    # not caster/splash

    ek_ht = ek_ling.clone()
    ek_ht[:, 4] = ht_idx
    ef_ht = ef_4.clone()
    ef_ht[:, 4, 6] = 0.20     # value_k HighTemplar
    ef_ht[:, 4, 9] = 1.0      # caster/splash

    ek_lk = ek_ling.clone()
    ek_lk[:, 4] = lurker_idx
    ef_lk = ef_4.clone()
    ef_lk[:, 4, 6] = 0.30     # value_k LurkerMPBurrowed
    ef_lk[:, 4, 9] = 1.0      # caster/splash

    p_ling, _, _, t_ling = _run(af0, ek_ling, em_4, ef_ling)
    p_ht, _, _, t_ht = _run(af0, ek_ht, em_4, ef_ht)
    p_lk, _, _, t_lk = _run(af0, ek_lk, em_4, ef_lk)

    results["backline_ht_slot4_target_logit_lift"] = round(
        float((t_ht[:, 4] - t_ling[:, 4]).mean()), 5
    )
    results["backline_lurker_slot4_target_logit_lift"] = round(
        float((t_lk[:, 4] - t_ling[:, 4]).mean()), 5
    )
    results["backline_ht_action_tv"] = round(
        float(0.5 * (p_ht - p_ling).abs().sum(dim=-1).mean()), 5
    )
    results["backline_lurker_action_tv"] = round(
        float(0.5 * (p_lk - p_ling).abs().sum(dim=-1).mean()), 5
    )
    return results


@torch.no_grad()
def probe_v5_fight_conditions(
    net: ProCombatV3Net,
    val_data: dict[str, torch.Tensor],
    device: torch.device,
    *,
    adaptive: bool = True,
    fixedpt_eps: float = DEFAULT_FIXEDPT_EPS,
    min_loops: int = DEFAULT_MIN_LOOPS,
    max_rows: int = 4096,
) -> dict[str, float]:
    """Causal counterfactual sensitivity probes for W29 v5 fight conditions:
    on-creep vs off-creep (Zerg & non-Zerg), high-ground vs low-ground,
    ramp/choke vs open plains, concave vs surround, and detected vs undetected cloak.
    """
    if net.actor_feat_dim < ACTOR_FEAT_DIM_V5 or net.enemy_feat_dim < ENEMY_FEAT_DIM_V5:
        return {}
    net.eval()
    n_tot = len(val_data["actor_feats"])
    sel = torch.arange(min(n_tot, max_rows))
    race = val_data["race_idx"][sel].to(device)
    ak = val_data["actor_kind_idx"][sel].to(device)
    prev = val_data["prev_orders"][sel].to(device)
    af0 = val_data["actor_feats"][sel].to(device)
    ek = val_data["enemy_kind_idx"][sel].to(device)
    em = val_data["enemy_mask"][sel].to(device)
    ef0 = val_data["enemy_feats"][sel].to(device)
    fk = val_data["ally_kind_idx"][sel].to(device)
    fm = val_data["ally_mask"][sel].to(device)
    ff = val_data["ally_feats"][sel].to(device)

    def _probs(af_in: torch.Tensor, ef_in: torch.Tensor | None = None) -> torch.Tensor:
        out = net.forward_adaptive(
            race,
            ak,
            prev,
            af_in,
            ek,
            em,
            ef0 if ef_in is None else ef_in,
            fk,
            fm,
            ff,
            adaptive=adaptive,
            fixedpt_eps=fixedpt_eps,
            min_loops=min_loops,
        )
        return F.softmax(out["action_logits"], dim=-1)

    def _p_fight(p: torch.Tensor) -> torch.Tensor:
        # AttackPointNear(1), AttackPointAdvance(2), DirectTarget(3), MoveForward(4)
        return p[:, 1:5].sum(dim=-1)

    def _p_retreat(p: torch.Tensor) -> torch.Tensor:
        # MoveBackShort(5), MoveBackRetreat(6)
        return p[:, 5:7].sum(dim=-1)

    results: dict[str, float] = {}

    # 1. On-creep vs off-creep (stratified by Zerg vs non-Zerg actors)
    af_off_creep = af0.clone()
    af_off_creep[:, 50] = 0.0
    af_off_creep[:, 51] = 0.0
    af_on_creep = af0.clone()
    af_on_creep[:, 50] = 1.0
    af_on_creep[:, 51] = 1.0
    p_off_c = _probs(af_off_creep)
    p_on_c = _probs(af_on_creep)
    is_z = race == 2
    is_nz = ~is_z
    if bool(is_z.any()):
        results["creep_zerg_delta_p_fight"] = round(
            float((_p_fight(p_on_c[is_z]) - _p_fight(p_off_c[is_z])).mean()), 5
        )
        results["creep_zerg_delta_p_retreat"] = round(
            float((_p_retreat(p_on_c[is_z]) - _p_retreat(p_off_c[is_z])).mean()), 5
        )
        results["creep_zerg_action_tv"] = round(
            float(0.5 * (p_on_c[is_z] - p_off_c[is_z]).abs().sum(dim=-1).mean()), 5
        )
    if bool(is_nz.any()):
        results["creep_non_zerg_delta_p_fight"] = round(
            float((_p_fight(p_on_c[is_nz]) - _p_fight(p_off_c[is_nz])).mean()), 5
        )
        results["creep_non_zerg_delta_p_retreat"] = round(
            float((_p_retreat(p_on_c[is_nz]) - _p_retreat(p_off_c[is_nz])).mean()), 5
        )
        results["creep_non_zerg_action_tv"] = round(
            float(0.5 * (p_on_c[is_nz] - p_off_c[is_nz]).abs().sum(dim=-1).mean()), 5
        )

    # 2. High-ground (+0.5) vs low-ground (-0.5) across BOTH actor[41] and enemy[:, 18]
    af_low = af0.clone()
    af_low[:, 41] = -0.5
    ef_low = ef0.clone()
    ef_low[:, :, 18] = -0.5 * (em > 0.5).float()
    af_high = af0.clone()
    af_high[:, 41] = 0.5
    ef_high = ef0.clone()
    ef_high[:, :, 18] = 0.5 * (em > 0.5).float()
    p_low = _probs(af_low, ef_low)
    p_high = _probs(af_high, ef_high)
    results["high_ground_delta_p_fight"] = round(
        float((_p_fight(p_high) - _p_fight(p_low)).mean()), 5
    )
    results["high_ground_delta_p_retreat"] = round(
        float((_p_retreat(p_high) - _p_retreat(p_low)).mean()), 5
    )
    results["high_ground_action_tv"] = round(
        float(0.5 * (p_high - p_low).abs().sum(dim=-1).mean()), 5
    )

    # 3. Ramp/choke (openness=0.35, on_ramp=1) vs open plains (openness=1.0, on_ramp=0)
    af_ramp = af0.clone()
    af_ramp[:, 52] = 0.35
    af_ramp[:, 53] = 1.0
    af_open = af0.clone()
    af_open[:, 52] = 1.0
    af_open[:, 53] = 0.0
    p_ramp = _probs(af_ramp)
    p_open = _probs(af_open)
    results["open_vs_ramp_delta_p_fight"] = round(
        float((_p_fight(p_open) - _p_fight(p_ramp)).mean()), 5
    )
    results["open_vs_ramp_delta_p_retreat"] = round(
        float((_p_retreat(p_open) - _p_retreat(p_ramp)).mean()), 5
    )
    results["open_vs_ramp_action_tv"] = round(
        float(0.5 * (p_open - p_ramp).abs().sum(dim=-1).mean()), 5
    )

    # 4. Concave arc (0.05 -> 0.55) and enemy surround (0.05 -> 0.75)
    af_clump = af0.clone()
    af_clump[:, 54] = 0.05
    af_conc = af0.clone()
    af_conc[:, 54] = 0.55
    p_clump = _probs(af_clump)
    p_conc = _probs(af_conc)
    results["concave_delta_p_fight"] = round(
        float((_p_fight(p_conc) - _p_fight(p_clump)).mean()), 5
    )
    results["concave_action_tv"] = round(
        float(0.5 * (p_conc - p_clump).abs().sum(dim=-1).mean()), 5
    )

    af_front = af0.clone()
    af_front[:, 55] = 0.05
    af_surr = af0.clone()
    af_surr[:, 55] = 0.75
    p_front = _probs(af_front)
    p_surr = _probs(af_surr)
    results["surround_delta_p_retreat"] = round(
        float((_p_retreat(p_surr) - _p_retreat(p_front)).mean()), 5
    )
    results["surround_action_tv"] = round(
        float(0.5 * (p_surr - p_front).abs().sum(dim=-1).mean()), 5
    )

    # 5. Cloak with detector vs without detector
    af_clk_nodet = af0.clone()
    af_clk_nodet[:, 59] = 1.0
    af_clk_nodet[:, 60] = 0.0
    ef_clk = ef0.clone()
    ef_clk[:, 0, 19] = (em[:, 0] > 0.5).float()
    af_clk_det = af_clk_nodet.clone()
    af_clk_det[:, 60] = 1.0
    p_nodet = _probs(af_clk_nodet, ef_clk)
    p_det = _probs(af_clk_det, ef_clk)
    results["cloak_det_vs_nodet_delta_p_fight"] = round(
        float((_p_fight(p_det) - _p_fight(p_nodet)).mean()), 5
    )
    results["cloak_det_vs_nodet_delta_p_retreat"] = round(
        float((_p_retreat(p_det) - _p_retreat(p_nodet)).mean()), 5
    )
    results["cloak_det_action_tv"] = round(
        float(0.5 * (p_det - p_nodet).abs().sum(dim=-1).mean()), 5
    )

    # 6. fc0 column L2 norms proving high_ground_adv[41] & fight-cond[50..60] are live Stage-1 signals
    actor_off = pcs.UNIT_EMB_DIM + pcs.PREV_HISTORY_LEN * pcs.PREV_EMB_DIM
    col_norms = torch.linalg.norm(net.fc0.weight[:, actor_off : actor_off + net.actor_feat_dim], dim=0)
    results["fc0_high_ground_col41_l2"] = round(float(col_norms[41].item()), 4)
    results["fc0_fight_cond_mean_l2"] = round(float(col_norms[50:61].mean().item()), 4)
    results["fc0_stage1_core_median_l2"] = round(float(col_norms[:37].median().item()), 4)
    return results


def export_v3_bundle(
    net: ProCombatV3Net,
    calibration: dict[str, dict[str, float]],
    *,
    spell_thresholds: dict[str, float] | None = None,
    fixedpt_eps: float = DEFAULT_FIXEDPT_EPS,
    kl_thresh: float = DEFAULT_KL_THRESH,
    min_loops: int = DEFAULT_MIN_LOOPS,
    worker_net: WorkerDefenseNet | None = None,
    worker_v2_net: WorkerPolicyV2Net | None = None,
    zero_stage1_live: bool = True,
) -> dict[str, Any]:
    """Export validated schema=3 pro_combat_v3.json dict."""
    net.eval()
    if zero_stage1_live:
        net.zero_stage1_live_columns()

    meta = pcs.schema_metadata()
    n_u = net.unit_vocab_size
    n_ab = net.num_abilities
    is_v5 = net.actor_feat_dim >= ACTOR_FEAT_DIM_V5
    is_v4 = net.actor_feat_dim >= ACTOR_FEAT_DIM_V4
    sch_ver = SCHEMA_VERSION_V5 if is_v5 else (SCHEMA_VERSION_V4 if is_v4 else SCHEMA_VERSION_V3)
    sch_name = SCHEMA_NAME_V5 if is_v5 else (SCHEMA_NAME_V4 if is_v4 else SCHEMA_NAME_V3)
    bundle: dict[str, Any] = {
        "schema": sch_ver,
        "name": sch_name,
        "races": list(pcs.RACES),
        "matchups": list(pcs.MATCHUPS),
        "engagement_radius": pcs.ENGAGEMENT_RADIUS,
        "k_enemies": pcs.K_ENEMIES,
        "k_allies": pcs.K_ALLIES,
        "ln_eps": pcs.LN_EPS,
        "actions": list(pcs.ACTION_FAMILIES),
        "prev_vocab_size": pcs.PREV_VOCAB_SIZE,
        "prev_history_len": pcs.PREV_HISTORY_LEN,
        "actor_feat_dim": net.actor_feat_dim,
        "enemy_feat_dim": net.enemy_feat_dim,
        "ally_feat_dim": pcs.ALLY_FEAT_DIM,
        "actor_live_cols": list(ACTOR_LIVE_COLS_V5 if is_v5 else pcs.ACTOR_LIVE_COLS),
        "enemy_live_cols": list(ENEMY_LIVE_COLS_V3),
        "ally_live_cols": list(pcs.ALLY_LIVE_COLS),
        "unit_ids": meta["unit_ids"][:n_u],
        "unit_props": meta["unit_props"][:n_u],
        "race_upgrade_ids": meta["race_upgrade_ids"],
        "abilities": meta["abilities"][:n_ab],
        "worker_actions": list(pcs.WORKER_ACTIONS),
        "worker_feat_dim": pcs.WORKER_FEAT_DIM,
        "worker_v2_actions": list(pcs.WORKER_V2_ACTIONS),
        "worker_v2_feat_dim": pcs.WORKER_V2_FEAT_DIM,
        "worker_v2_live_cols": list(pcs.WORKER_V2_LIVE_COLS),
        "dims": {
            "unit_emb": pcs.UNIT_EMB_DIM,
            "prev_emb": pcs.PREV_EMB_DIM,
            "actor_feat_dim": net.actor_feat_dim,
            "enemy_feat_dim": net.enemy_feat_dim,
            "enemy_hidden": pcs.ENEMY_HIDDEN_DIM,
            "mat_heads": net.mat_heads if net.mat is not None else 0,
            "mat_d_attn": net.mat_d_attn if net.mat is not None else 0,
            "ally_hidden": pcs.ALLY_HIDDEN_DIM,
            "fusion_in": net.fusion_in_dim,
            "backbone": pcs.BACKBONE_DIM,
            "loop_mid_dim": net.loop_mid_dim,
            "max_loops": net.max_loops,
            "head_hidden": pcs.HEAD_HIDDEN_DIM,
            "act_emb_dim": ACT_EMB_DIM,
            "mv_cond_dim": MV_COND_DIM,
            "vq_angle_bins": VQ_ANGLE_BINS,
            "vq_stride_bins": VQ_STRIDE_BINS,
            "worker_hidden": pcs.WORKER_HIDDEN_DIM,
            "worker_v2_hidden1": pcs.WORKER_V2_HIDDEN1_DIM,
            "worker_v2_hidden2": pcs.WORKER_V2_HIDDEN2_DIM,
        },
        "adaptive_exit": {
            "fixedpt_eps": round(float(fixedpt_eps), 6),
            "kl_thresh": round(float(kl_thresh), 6),
            "min_loops": int(min_loops),
        },
        "vq_codebook": {
            "angle_centers_rad": list(ANGLE_CENTERS_RAD),
            "stride_centers_log": list(STRIDE_CENTERS_LOG),
            "dtheta_max": DTHETA_MAX,
            "dstride_max": DSTRIDE_MAX,
            "min_stride_tiles": MIN_STRIDE_TILES,
            "max_stride_tiles": MAX_STRIDE_TILES,
        },
        "calibration": calibration,
        "spell_thresholds": (
            dict(spell_thresholds)
            if spell_thresholds is not None
            else dict(pcs.DEFAULT_SPELL_THRESHOLDS)
        ),
    }
    if is_v4:
        bundle["actor_hazard_cols"] = list(ACTOR_HAZARD_COLS_V4)
        bundle["enemy_slot_policy"] = "threat_stratified_v4"
        bundle["high_threat_unit_ids"] = list(HIGH_THREAT_UNIT_IDS_V4)
    if is_v5:
        bundle["actor_fight_cond_cols"] = list(ACTOR_FIGHT_COND_COLS_V5)
        bundle["enemy_fight_cond_cols"] = list(ENEMY_FIGHT_COND_COLS_V5)

    weights: dict[str, Any] = {
        "unit_emb": _round_list(net.unit_emb.weight.detach().cpu().numpy()),
        "prev_emb": _round_list(net.prev_emb.weight.detach().cpu().numpy()),
        "enemy_fc1": _export_linear(net.enemy_fc1),
        "enemy_fc2": _export_linear(net.enemy_fc2),
        "ally_fc1": _export_linear(net.ally_fc1),
        "fc0": _export_linear(net.fc0),
        "ln0": _export_layernorm(net.ln0),
        "core_ln": _export_layernorm(net.core_ln),
        "core_fc1": _export_linear(net.core_fc1),
        "core_fc2": _export_linear(net.core_fc2),
        "fc2": _export_linear(net.fc2),
        "action_heads": [_export_linear(h) for h in net.action_heads],
        "act_cond_emb": _round_list(net.act_cond_emb.weight.detach().cpu().numpy()),
        "mv_cond_fc": _export_linear(net.mv_cond_fc),
        "mv_cond_ln": _export_layernorm(net.mv_cond_ln),
        "move_bin_heads": [_export_linear(h) for h in net.move_bin_heads],
        "move_off_head": _export_linear(net.move_off_head),
        "target_q": _export_linear(net.target_q),
        "target_k": _export_linear(net.target_k),
        "target_b": _export_linear(net.target_b),
        "ability_head": _export_linear(net.ability_head),
    }
    if net.mat is not None:
        weights["mat"] = {
            "ln": _export_layernorm(net.mat.ln),
            "qkv": _export_linear(net.mat.qkv),
            "proj": _export_linear(net.mat.proj),
            "tgt_ctx_gate": _round_list(net.mat.tgt_ctx_gate.detach().cpu().numpy()),
        }
    if net.step_emb is not None:
        weights["step_emb"] = _round_list(net.step_emb.detach().cpu().numpy())
    bundle["weights"] = weights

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
    validate_v3_bundle(bundle)
    return bundle


def _near_fixedpt_boundary(step_rels: list[float], eps: float, min_loops: int) -> bool:
    if eps <= 0.0:
        return False
    lo = 0.95 * eps
    hi = 1.05 * eps
    for step_idx, rel in enumerate(step_rels, start=1):
        if step_idx >= min_loops and lo <= rel <= hi:
            return True
    return False


def build_v3_golden_vectors(
    bundle: dict[str, Any],
    val_data: dict[str, torch.Tensor],
    *,
    val_worker: Path | None = None,
    val_worker_v2: Path | None = None,
) -> dict[str, Any]:
    """Generate boundary-filtered golden vectors verifying fixed & adaptive PyTorch==NumPy <1e-4."""
    net_cpu = load_v3_net_from_bundle(bundle, dropout=0.0).cpu().eval()
    ae = bundle["adaptive_exit"]
    eps = float(ae["fixedpt_eps"])
    kl_th = float(ae["kl_thresh"])
    min_l = int(ae["min_loops"])
    max_l = int(bundle["dims"]["max_loops"])

    race_np = val_data["race_idx"].numpy()
    act_np = val_data["action_label"].numpy()
    ab_np = val_data["ability_label"].numpy()
    tgt_np = val_data["target_slot"].numpy()
    ef_np = val_data["enemy_feats"].numpy()
    em_np = val_data["enemy_mask"].numpy()

    af_np = val_data["actor_feats"].numpy()
    ek_np = val_data["enemy_kind_idx"].numpy()
    ht_idxs = {
        pcs.UNIT_ID_TO_IDX[uid]
        for uid in HIGH_THREAT_UNIT_IDS_V4
        if uid in pcs.UNIT_ID_TO_IDX
    }

    selectors = [
        ("T_attack_near", (race_np == 0) & (act_np == pcs.ACTION_TO_IDX["AttackPointNear"])),
        ("T_move_back_short", (race_np == 0) & (act_np == pcs.ACTION_TO_IDX["MoveBackShort"])),
        ("T_direct_target", (race_np == 0) & (tgt_np >= 0)),
        ("T_cast_self_stim", (race_np == 0) & (ab_np == 0)),
        ("T_cast_unit_snipe", (race_np == 0) & (ab_np == 9)),
        ("P_blink_point", (race_np == 1) & (ab_np == 13)),
        ("P_move_retreat", (race_np == 1) & (act_np == pcs.ACTION_TO_IDX["MoveBackRetreat"])),
        ("P_move_left", (race_np == 1) & (act_np == pcs.ACTION_TO_IDX["MoveLeft"])),
        ("P_direct_target", (race_np == 1) & (tgt_np >= 0)),
        ("P_noop", (race_np == 1) & (act_np == 0)),
        ("Z_attack_advance", (race_np == 2) & (act_np == pcs.ACTION_TO_IDX["AttackPointAdvance"])),
        ("Z_move_right", (race_np == 2) & (act_np == pcs.ACTION_TO_IDX["MoveRight"])),
        ("Z_cast_bile", (race_np == 2) & (ab_np == 22)),
        ("Z_cast_transfuse", (race_np == 2) & (ab_np == 23)),
        (
            "v3_focus_slot16",
            ((ef_np[:, :, 16] > 0.10) & (em_np > 0.5)).any(axis=1),
        ),
        (
            "v3_aoe_slot17",
            ((ef_np[:, :, 17] > 0.5) & (em_np > 0.5)).any(axis=1),
        ),
        ("v3_new_ability", ab_np >= 31),
    ]
    if af_np.shape[-1] >= ACTOR_FEAT_DIM_V4:
        selectors.extend(
            [
                ("v4_hazard_dot", (af_np[:, 42] > 0.5) & (af_np[:, 47] > 0.5)),
                ("v4_hazard_burst", (af_np[:, 42] > 0.5) & (af_np[:, 48] > 0.5)),
                ("v4_hazard_zone", (af_np[:, 46] > 0.1) & (af_np[:, 49] > 0.5)),
                (
                    "v4_backline_high_threat",
                    np.any(np.isin(ek_np[:, 4:], list(ht_idxs)) & (em_np[:, 4:] > 0.5), axis=1),
                ),
            ]
        )

    chosen: list[tuple[str, int]] = []
    used: set[int] = set()
    has_early = False
    has_max = False
    for label, cond in selectors:
        matches = np.flatnonzero(cond)
        for m in matches[:64]:
            idx = int(m)
            if idx in used:
                continue
            ref_probe = reference_v3_forward(
                bundle,
                int(val_data["race_idx"][idx]),
                int(val_data["actor_kind_idx"][idx]),
                val_data["prev_orders"][idx].tolist(),
                val_data["actor_feats"][idx].numpy(),
                val_data["enemy_kind_idx"][idx].tolist(),
                val_data["enemy_mask"][idx].tolist(),
                val_data["enemy_feats"][idx].numpy(),
                val_data["ally_kind_idx"][idx].tolist(),
                val_data["ally_mask"][idx].tolist(),
                val_data["ally_feats"][idx].numpy(),
                adaptive=True,
            )
            if not _near_fixedpt_boundary(ref_probe["step_rels"], eps, min_l):
                chosen.append((label, idx))
                used.add(idx)
                if ref_probe["loops_used"] < max_l:
                    has_early = True
                else:
                    has_max = True
                break

    if af_np.shape[-1] >= ACTOR_FEAT_DIM_V5:
        selectors.extend(
            [
                ("v5_on_creep", af_np[:, 50] > 0.5),
                ("v5_high_ground_ramp", (np.abs(af_np[:, 41]) > 0.25) | (af_np[:, 53] > 0.5)),
                ("v5_cloak_detector", af_np[:, 59] > 0.5),
            ]
        )
    # preserving exact selector count (21 real + 2 synthetic = 23 cases on v4) so Rust
    # golden-parity tests see both adaptive branches without changing case count.
    if (not has_early or not has_max) and eps > 0.0 and max_l > min_l:
        n_val = len(race_np)
        batch_sz = 4096
        mutated_labels = {"T_attack_near", "P_blink_point"}
        fallback_early: int | None = None
        fallback_max: int | None = None
        with torch.no_grad():
            for start in range(0, n_val, batch_sz):
                end = min(n_val, start + batch_sz)
                out_b = net_cpu.forward_adaptive(
                    val_data["race_idx"][start:end],
                    val_data["actor_kind_idx"][start:end],
                    val_data["prev_orders"][start:end],
                    val_data["actor_feats"][start:end],
                    val_data["enemy_kind_idx"][start:end],
                    val_data["enemy_mask"][start:end],
                    val_data["enemy_feats"][start:end],
                    val_data["ally_kind_idx"][start:end],
                    val_data["ally_mask"][start:end],
                    val_data["ally_feats"][start:end],
                    adaptive=True,
                    fixedpt_eps=eps,
                    kl_thresh=kl_th,
                    min_loops=min_l,
                )
                lu_b = out_b["loops_used"].numpy()
                want_mask = np.zeros(end - start, dtype=bool)
                if not has_early:
                    want_mask |= lu_b < max_l
                if not has_max:
                    want_mask |= lu_b == max_l
                for off in np.flatnonzero(want_mask):
                    idx = start + int(off)
                    if idx in used:
                        continue
                    ref_probe = reference_v3_forward(
                        bundle,
                        int(val_data["race_idx"][idx]),
                        int(val_data["actor_kind_idx"][idx]),
                        val_data["prev_orders"][idx].tolist(),
                        val_data["actor_feats"][idx].numpy(),
                        val_data["enemy_kind_idx"][idx].tolist(),
                        val_data["enemy_mask"][idx].tolist(),
                        val_data["enemy_feats"][idx].numpy(),
                        val_data["ally_kind_idx"][idx].tolist(),
                        val_data["ally_mask"][idx].tolist(),
                        val_data["ally_feats"][idx].numpy(),
                        adaptive=True,
                    )
                    if _near_fixedpt_boundary(ref_probe["step_rels"], eps, min_l):
                        continue
                    is_early = ref_probe["loops_used"] < max_l
                    if is_early and not has_early:
                        if len(chosen) < len(selectors):
                            chosen.append(("adaptive_early_exit", idx))
                            used.add(idx)
                            has_early = True
                        else:
                            replaced = False
                            for j, (lbl, cond) in enumerate(selectors):
                                if lbl in mutated_labels or not bool(cond[idx]):
                                    continue
                                chosen[j] = (lbl, idx)
                                used.add(idx)
                                has_early = True
                                replaced = True
                                break
                            if not replaced and fallback_early is None:
                                fallback_early = idx
                    elif (not is_early) and not has_max:
                        if len(chosen) < len(selectors):
                            chosen.append(("adaptive_max_loop", idx))
                            used.add(idx)
                            has_max = True
                        else:
                            replaced = False
                            for j, (lbl, cond) in enumerate(selectors):
                                if lbl in mutated_labels or not bool(cond[idx]):
                                    continue
                                chosen[j] = (lbl, idx)
                                used.add(idx)
                                has_max = True
                                replaced = True
                                break
                            if not replaced and fallback_max is None:
                                fallback_max = idx
                    if has_early and has_max:
                        break
                if has_early and has_max:
                    break
        if not has_early and fallback_early is not None and chosen:
            chosen[-1] = ("adaptive_early_exit", fallback_early)
            used.add(fallback_early)
            has_early = True
        if not has_max and fallback_max is not None and chosen:
            chosen[-1] = ("adaptive_max_loop", fallback_max)
            used.add(fallback_max)
            has_max = True

    q_net_cpu = None
    if bundle.get("q_critic") is not None:
        from pro_combat_iql import load_q_critic_into_net

        q_net_cpu = load_q_critic_into_net(bundle).cpu().eval()

    cases: list[dict[str, Any]] = []
    max_diff = 0.0

    def _pack_case(
        name: str,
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
        cond_act: int,
        ux: float,
        uy: float,
    ) -> dict[str, Any]:
        nonlocal max_diff
        exp_fix = reference_v3_forward(
            bundle, r_i, ak, prev, af, ek, em, ef, fk, fm, ff,
            cond_action=cond_act, ux=ux, uy=uy, adaptive=False,
        )
        exp_adp = reference_v3_forward(
            bundle, r_i, ak, prev, af, ek, em, ef, fk, fm, ff,
            cond_action=cond_act, ux=ux, uy=uy, adaptive=True,
        )
        for is_adp, ref in ((False, exp_fix), (True, exp_adp)):
            with torch.no_grad():
                pt = net_cpu.forward_adaptive(
                    torch.tensor([r_i]),
                    torch.tensor([ak]),
                    torch.tensor([prev]),
                    torch.from_numpy(af).unsqueeze(0),
                    torch.tensor([ek]),
                    torch.tensor([em], dtype=torch.float32),
                    torch.from_numpy(ef).unsqueeze(0),
                    torch.tensor([fk]),
                    torch.tensor([fm], dtype=torch.float32),
                    torch.from_numpy(ff).unsqueeze(0),
                    cond_action=torch.tensor([cond_act]),
                    adaptive=is_adp,
                    fixedpt_eps=eps,
                    kl_thresh=kl_th,
                    min_loops=min_l,
                )
            if int(pt["loops_used"][0].item()) != int(ref["loops_used"]):
                raise RuntimeError(
                    f"Golden loops_used mismatch on {name} (adaptive={is_adp}): "
                    f"pt={int(pt['loops_used'][0])} vs np={ref['loops_used']}"
                )
            for ref_k, pt_k in (
                ("action_logits_raw", "action_logits"),
                ("move_bin_logits", "move_bin_logits"),
                ("move_off", "move_off"),
                ("target_logits", "target_logits"),
                ("ability_logits", "ability_logits"),
            ):
                diff = float(np.max(np.abs(np.asarray(ref[ref_k]) - pt[pt_k][0].numpy())))
                max_diff = max(max_diff, diff)
            if q_net_cpu is not None and "q_values" in ref:
                with torch.no_grad():
                    q_pt, v_pt = q_net_cpu(pt["h2"], torch.tensor([r_i]))
                q_diff = float(np.max(np.abs(np.asarray(ref["q_values"]) - q_pt[0].numpy())))
                max_diff = max(max_diff, q_diff)
                if "v_value" in ref:
                    max_diff = max(max_diff, abs(float(ref["v_value"]) - float(v_pt[0].item())))

        return {
            "name": name,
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
            "cond_action": cond_act,
            "ux": round(ux, 6),
            "uy": round(uy, 6),
            "expected_fixed_max": exp_fix,
            "expected_adaptive": exp_adp,
        }

    for k_i, (label, idx) in enumerate(chosen):
        r_i = int(val_data["race_idx"][idx])
        ak = int(val_data["actor_kind_idx"][idx])
        prev = val_data["prev_orders"][idx].tolist()
        af = val_data["actor_feats"][idx].numpy().copy()
        ek = val_data["enemy_kind_idx"][idx].tolist()
        em = val_data["enemy_mask"][idx].tolist()
        ef = val_data["enemy_feats"][idx].numpy().copy()
        fk = val_data["ally_kind_idx"][idx].tolist()
        fm = val_data["ally_mask"][idx].tolist()
        ff = val_data["ally_feats"][idx].numpy().copy()
        raw_act = int(val_data["action_label"][idx])
        cond_act = raw_act if raw_act > 0 else 5

        if label in ("T_attack_near", "P_blink_point"):
            af[37:42] = [1.0, 0.45, 0.70, 1.0, 0.5]
            ef[0, 13:16] = [1.0, 0.35, 0.80]
            ff[0, 8] = 0.60
        ang = 0.37 * k_i
        cases.append(
            _pack_case(
                label, r_i, ak, prev, af, ek, em, ef, fk, fm, ff,
                cond_act, math.cos(ang), math.sin(ang),
            )
        )

    # Synthetic edge case 1: 0 allies, 1 enemy with active slots 16 & 17 (+ hazard cols on v4)
    a_dim = int(bundle.get("actor_feat_dim", bundle["dims"].get("actor_feat_dim", pcs.ACTOR_FEAT_DIM)))
    e_dim = int(bundle["dims"]["enemy_feat_dim"])
    syn_af = np.zeros(a_dim, dtype=np.float32)
    syn_af[1] = 1.0
    syn_af[9] = 0.25
    syn_af[37:42] = [1.0, 0.8, 0.0, 1.0, -0.5]
    if a_dim >= ACTOR_FEAT_DIM_V4:
        syn_af[42:50] = [1.0, 0.25, -0.15, -0.12, 0.85, 1.0, 0.0, 0.0]
    if a_dim >= ACTOR_FEAT_DIM_V5:
        syn_af[50:61] = [1.0, 1.0, 0.62, 1.0, 0.42, 0.18, 0.55, 1.0, 0.0, 1.0, 1.0]
    syn_ek = [12, 0, 0, 0, 0, 0, 0, 0]
    syn_em = [1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
    syn_ef = np.zeros((pcs.K_ENEMIES, e_dim), dtype=np.float32)
    syn_ef[0, :6] = [0.25, 0.0, 0.25, 0.4, 1.0, 1.0]
    if e_dim >= 18:
        syn_ef[0, 16] = 0.85
        syn_ef[0, 17] = 1.0
    if e_dim >= ENEMY_FEAT_DIM_V5:
        syn_ef[0, 18] = 0.5
        syn_ef[0, 19] = 1.0
    syn_fk = [0] * pcs.K_ALLIES
    syn_fm = [0.0] * pcs.K_ALLIES
    syn_ff = np.zeros((pcs.K_ALLIES, pcs.ALLY_FEAT_DIM), dtype=np.float32)
    cases.append(
        _pack_case(
            "synthetic_solo_zero_allies",
            0, 12, [0, 0, 0], syn_af, syn_ek, syn_em, syn_ef, syn_fk, syn_fm, syn_ff,
            6, 0.6, 0.8,
        )
    )

    # Synthetic edge case 2: 0 enemies (proves MAT-lite skips safely with zero NaNs)
    zero_ek = [0] * pcs.K_ENEMIES
    zero_em = [0.0] * pcs.K_ENEMIES
    zero_ef = np.zeros((pcs.K_ENEMIES, e_dim), dtype=np.float32)
    cases.append(
        _pack_case(
            "synthetic_zero_enemies",
            1, 20, [0, 0, 0], syn_af, zero_ek, zero_em, zero_ef, syn_fk, syn_fm, syn_ff,
            4, 1.0, 0.0,
        )
    )

    if max_diff > 1e-4:
        raise RuntimeError(f"v3 PyTorch vs NumPy reference parity exceeded 1e-4: {max_diff}")

    worker_cases = []
    if "worker_policy" in bundle and val_worker is not None and val_worker.is_file():
        vw = np.load(val_worker, allow_pickle=False)
        for r_i, r_name in enumerate(pcs.RACES):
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
                        "expected_logits": pcs.reference_worker_forward(bundle, ek_i, wf),
                    }
                )

    worker_v2_cases = []
    if "worker_policy_v2" in bundle and val_worker_v2 is not None and val_worker_v2.is_file():
        vw2 = np.load(val_worker_v2, allow_pickle=False)
        for r_i, r_name in enumerate(pcs.RACES):
            m = np.flatnonzero(vw2["race_idx"] == r_i)
            if len(m) > 0:
                idx = int(m[0])
                ek_i = int(vw2["enemy_kind_idx"][idx])
                wf2 = vw2["worker_v2_feats"][idx].copy()
                if r_i == 1:
                    wf2[23:30] = [1.0, 0.40, 0.25, 1.0, 0.50, 0.35, 0.0]
                worker_v2_cases.append(
                    {
                        "name": f"worker_v2_{r_name}",
                        "enemy_kind_idx": ek_i,
                        "worker_v2_feats": [round(float(v), 6) for v in wf2.tolist()],
                        "expected_logits": pcs.reference_worker_v2_forward(bundle, ek_i, wf2),
                    }
                )

    early_cnt = sum(1 for c in cases if c["expected_adaptive"]["loops_used"] < max_l)
    max_cnt = sum(1 for c in cases if c["expected_adaptive"]["loops_used"] == max_l)

    return {
        "schema": int(bundle["schema"]),
        "name": str(bundle["name"]),
        "pytorch_numpy_max_abs_diff": max_diff,
        "adaptive_early_exit_cases": early_cnt,
        "adaptive_max_loop_cases": max_cnt,
        "combat_cases": cases,
        "worker_cases": worker_cases,
        "worker_v2_cases": worker_v2_cases,
    }


def train_v3(
    data_dir: Path,
    out_dir: Path,
    *,
    splits_path: Path = DEFAULT_SPLITS_V3,
    reserved_path: Path = RESERVED_PATH,
    worker_data_dir: Path | None = None,
    worker_v2_data_dir: Path | None = None,
    epochs: int = 12,
    batch_size: int = 4096,
    lr: float = 2.0e-3,
    weight_decay: float = 1e-2,
    history_drop: float = 0.50,
    sample_weight_power: float = 1.0,
    max_loops: int = MAX_LOOPS,
    loop_mid_dim: int = LOOP_MID_DIM,
    mat_d_attn: int = MAT_D_ATTN,
    fixedpt_eps: float = DEFAULT_FIXEDPT_EPS,
    min_loops: int = DEFAULT_MIN_LOOPS,
    use_step_emb: bool = True,
    ema_decay: float = 0.0,
    worker_v2_wvw_flee_boost: float = 1.0,
    worker_v2_wvw_escape_boost: float = 1.0,
    cpu_threads: int = 4,
    seed: int = 2026,
    device_str: str = "auto",
) -> dict[str, Any]:
    """End-to-end Stage-1 training, validation calibration, export, and golden verification."""
    t0 = time.monotonic()
    if cpu_threads > 0:
        torch.set_num_threads(int(cpu_threads))
    device = (
        torch.device("cuda" if torch.cuda.is_available() else "cpu")
        if device_str == "auto"
        else torch.device(device_str)
    )
    tr_path = data_dir / "train_combat_v5.npz"
    va_path = data_dir / "validation_combat_v5.npz"
    if not tr_path.is_file():
        tr_path = data_dir / "train_combat_v4.npz"
    if not va_path.is_file():
        va_path = data_dir / "validation_combat_v4.npz"
    if not tr_path.is_file():
        tr_path = data_dir / "train_combat_v3.npz"
    if not va_path.is_file():
        va_path = data_dir / "validation_combat_v3.npz"
    if not tr_path.is_file():
        tr_path = data_dir / "train_combat.npz"
    if not va_path.is_file():
        va_path = data_dir / "validation_combat.npz"

    train_data, train_shas = load_combat_v3_tensors(
        tr_path, sample_weight_power=sample_weight_power
    )
    val_data, val_shas = load_combat_v3_tensors(va_path, sample_weight_power=1.0)
    actor_feat_dim = int(train_data["actor_feats"].shape[-1])
    enemy_feat_dim = int(train_data["enemy_feats"].shape[-1])
    is_v5 = actor_feat_dim >= ACTOR_FEAT_DIM_V5
    is_v4 = actor_feat_dim >= ACTOR_FEAT_DIM_V4
    sch_ver = SCHEMA_VERSION_V5 if is_v5 else (SCHEMA_VERSION_V4 if is_v4 else SCHEMA_VERSION_V3)
    sch_name = SCHEMA_NAME_V5 if is_v5 else (SCHEMA_NAME_V4 if is_v4 else SCHEMA_NAME_V3)
    print(
        f"{sch_name} Stage-1 using device: {device} "
        f"(actor_feat_dim={actor_feat_dim}, enemy_feat_dim={enemy_feat_dim})",
        flush=True,
    )
    split_audit = verify_zero_leakage(
        set(train_shas), set(val_shas), splits_path, reserved_path
    )
    print("Split audit OK:", split_audit, flush=True)

    torch.manual_seed(seed)
    np.random.seed(seed)
    net = ProCombatV3Net(
        dropout=0.10,
        num_abilities=pcs.NUM_ABILITIES,
        unit_vocab_size=pcs.UNIT_VOCAB_SIZE,
        actor_feat_dim=actor_feat_dim,
        enemy_feat_dim=enemy_feat_dim,
        max_loops=max_loops,
        loop_mid_dim=loop_mid_dim,
        mat_d_attn=mat_d_attn,
        use_step_emb=use_step_emb,
    ).to(device)
    net.zero_stage1_live_columns()

    opt = torch.optim.AdamW(net.parameters(), lr=lr, weight_decay=weight_decay)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(
        opt, T_max=max(1, epochs), eta_min=lr * 0.08
    )

    angle_centers = torch.tensor(ANGLE_CENTERS_RAD, dtype=torch.float32, device=device)
    stride_centers = torch.tensor(STRIDE_CENTERS_LOG, dtype=torch.float32, device=device)

    n_train = len(train_data["action_label"])
    n_val = len(val_data["action_label"])
    train_gpu = (
        {
            k: v.to(device)
            for k, v in train_data.items()
            if k not in ("game_idx", "tracker_lag")
        }
        if device.type == "cuda"
        else train_data
    )
    val_gpu = (
        {
            k: v.to(device)
            for k, v in val_data.items()
            if k not in ("game_idx", "tracker_lag")
        }
        if device.type == "cuda"
        else val_data
    )
    idx_dev = device if device.type == "cuda" else torch.device("cpu")
    val_indices = torch.arange(n_val, device=idx_dev)

    best_val = float("inf")
    best_epoch = 0
    best_state = copy.deepcopy(net.state_dict())
    live_params: list[torch.Tensor] = [p for p in net.parameters() if p.is_floating_point()]
    ema_params: list[torch.Tensor] | None = (
        [p.detach().clone() for p in live_params] if ema_decay > 0.0 else None
    )
    global_step = 0
    history: list[dict[str, Any]] = []

    for epoch in range(1, epochs + 1):
        ep_t0 = time.monotonic()
        net.train()
        perm = torch.randperm(n_train, device=idx_dev)
        tr_loss = 0.0
        steps = 0
        for batch in perm.split(batch_size):
            loss, _ = _v3_batch_loss(
                net,
                train_gpu,
                batch,
                device,
                angle_centers,
                stride_centers,
                history_drop=history_drop,
                use_sample_weight=True,
            )
            opt.zero_grad(set_to_none=True)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(net.parameters(), 2.0)
            opt.step()
            net.zero_stage1_live_columns()
            global_step += 1
            if ema_params is not None:
                d_eff = min(float(ema_decay), float(1 + global_step) / float(10 + global_step))
                with torch.no_grad():
                    torch._foreach_lerp_(ema_params, live_params, 1.0 - d_eff)
            tr_loss += float(loss.detach())
            steps += 1
        sched.step()

        saved_live_params: list[torch.Tensor] | None = None
        if ema_params is not None:
            with torch.no_grad():
                saved_live_params = [p.detach().clone() for p in live_params]
                for p, ep in zip(live_params, ema_params):
                    p.copy_(ep)
            net.zero_stage1_live_columns()

        net.eval()
        with torch.no_grad():
            v_tot = 0.0
            v_act = 0.0
            v_steps = 0
            for vbatch in val_indices.split(8192):
                vl, parts = _v3_batch_loss(
                    net,
                    val_gpu,
                    vbatch,
                    device,
                    angle_centers,
                    stride_centers,
                    history_drop=0.0,
                    use_sample_weight=False,
                )
                v_tot += float(vl)
                v_act += parts["action"]
                v_steps += 1
            v_tot /= max(1, v_steps)
            v_act /= max(1, v_steps)

        rec = {
            "epoch": epoch,
            "train_loss": round(tr_loss / max(1, steps), 5),
            "val_total_loss": round(v_tot, 5),
            "val_action_loss": round(v_act, 5),
            "lr": round(sched.get_last_lr()[0], 6),
            "sec": round(time.monotonic() - ep_t0, 2),
        }
        history.append(rec)
        print(
            f"Epoch {epoch:2d}/{epochs} | train={rec['train_loss']:.4f} "
            f"val_tot={rec['val_total_loss']:.4f} val_act={rec['val_action_loss']:.4f} "
            f"({rec['sec']:.1f}s)",
            flush=True,
        )
        if v_tot < best_val:
            best_val = v_tot
            best_epoch = epoch
            best_state = copy.deepcopy(net.state_dict())
        if saved_live_params is not None:
            with torch.no_grad():
                for p, sp in zip(live_params, saved_live_params):
                    p.copy_(sp)
        if epoch - best_epoch >= 5:
            print(f"Early stopping at epoch {epoch} (best={best_epoch})", flush=True)
            break

    net.load_state_dict(best_state)
    net.zero_stage1_live_columns()

    # Evaluate BOTH fixed-max and adaptive fixed-point exit strictly on unweighted validation
    val_preds_adp = predict_v3_dataset(
        net,
        val_data,
        device,
        adaptive=True,
        fixedpt_eps=fixedpt_eps,
        min_loops=min_loops,
    )
    calibration = calibrate_v3_on_validation(
        val_preds_adp["action_logits"],
        val_data["race_idx"].numpy(),
        val_data["action_label"].numpy(),
        val_data["prev_orders"].numpy(),
        val_data["weight"].numpy(),
    )
    spell_thresholds = build_v3_spell_thresholds(
        val_data,
        val_preds_adp["action_logits"],
        val_preds_adp["ability_logits"],
        calibration,
    )
    val_eval_adp = evaluate_v3_predictions(val_data, val_preds_adp, calibration)

    val_preds_fix = predict_v3_dataset(
        net, val_data, device, adaptive=False, fixedpt_eps=fixedpt_eps, min_loops=min_loops
    )
    val_eval_fix = evaluate_v3_predictions(val_data, val_preds_fix, calibration)

    # Optional companion worker policies trained directly on v3's frozen unit_emb
    w_dir = worker_data_dir if worker_data_dir is not None else data_dir
    worker_net, worker_report = train_worker_policy(w_dir, net.unit_emb.weight, device)

    w2_dir = worker_v2_data_dir if worker_v2_data_dir is not None else data_dir
    worker_v2_net, worker_v2_report = train_worker_policy_v2(
        w2_dir,
        net.unit_emb.weight,
        device,
        wvw_flee_boost=worker_v2_wvw_flee_boost,
        wvw_escape_boost=worker_v2_wvw_escape_boost,
        seed=seed,
    )

    out_dir.mkdir(parents=True, exist_ok=True)
    bundle = export_v3_bundle(
        net,
        calibration,
        spell_thresholds=spell_thresholds,
        fixedpt_eps=fixedpt_eps,
        min_loops=min_loops,
        worker_net=worker_net,
        worker_v2_net=worker_v2_net,
        zero_stage1_live=True,
    )
    model_filename = (
        "pro_combat_v5.json" if is_v5 else ("pro_combat_v4.json" if is_v4 else "pro_combat_v3.json")
    )
    model_path = out_dir / model_filename
    model_bytes = (
        json.dumps(bundle, separators=(",", ":"), allow_nan=False) + "\n"
    ).encode("utf-8")
    model_path.write_bytes(model_bytes)

    v4_probes = probe_v4_hazards_and_backline(
        net,
        val_data,
        device,
        adaptive=True,
        fixedpt_eps=fixedpt_eps,
        min_loops=min_loops,
    )
    v5_probes = probe_v5_fight_conditions(
        net,
        val_data,
        device,
        adaptive=True,
        fixedpt_eps=fixedpt_eps,
        min_loops=min_loops,
    )

    golden = build_v3_golden_vectors(
        bundle,
        val_data,
        val_worker=w_dir / "validation_worker.npz",
        val_worker_v2=w2_dir / "validation_worker_v2.npz",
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

    gate_stats = {}
    if net.mat is not None:
        g_sig = torch.sigmoid(net.mat.tgt_ctx_gate.detach().cpu()).numpy()
        gate_stats = {
            "median": round(float(np.median(g_sig)), 4),
            "mean": round(float(np.mean(g_sig)), 4),
            "min": round(float(np.min(g_sig)), 4),
            "max": round(float(np.max(g_sig)), 4),
        }

    report = {
        "schema": sch_ver,
        "name": sch_name,
        "device": str(device),
        "elapsed_sec": round(time.monotonic() - t0, 2),
        "best_epoch": best_epoch,
        "param_count": sum(p.numel() for p in net.parameters()),
        "model_size_bytes": len(model_bytes),
        "model_sha256": hashlib.sha256(model_bytes).hexdigest(),
        "actor_feat_dim": net.actor_feat_dim,
        "unit_vocab_size": net.unit_vocab_size,
        "num_abilities": net.num_abilities,
        "mat_tgt_ctx_gate_sigmoid": gate_stats,
        "split_audit": split_audit,
        "calibration": calibration,
        "training_curve": history,
        "validation_adaptive": val_eval_adp,
        "validation_fixed_max": val_eval_fix,
        "v4_counterfactual_probes": v4_probes,
        "v5_fight_condition_probes": v5_probes,
        "worker_policy_metrics": worker_report,
        "worker_policy_v2_metrics": worker_v2_report,
        "golden_parity_max_abs_diff": golden["pytorch_numpy_max_abs_diff"],
        "golden_adaptive_early_exit_cases": golden["adaptive_early_exit_cases"],
        "golden_adaptive_max_loop_cases": golden["adaptive_max_loop_cases"],
    }
    (out_dir / "evaluation.json").write_text(
        json.dumps(report, indent=2, allow_nan=False) + "\n"
    )
    print(
        f"Saved {model_path} ({len(model_bytes) / 1024:.1f} KB, "
        f"{report['param_count']:,} params, sha={report['model_sha256'][:12]}, "
        f"E[L]={val_eval_adp['overall_14']['mean_loops_used']:.3f}, "
        f"golden_diff={golden['pytorch_numpy_max_abs_diff']:.2e}) in {report['elapsed_sec']:.1f}s",
        flush=True,
    )
    return report


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("data_dir", type=Path)
    parser.add_argument("out_dir", type=Path)
    parser.add_argument("--splits", type=Path, default=DEFAULT_SPLITS_V3)
    parser.add_argument("--reserved", type=Path, default=RESERVED_PATH)
    parser.add_argument("--worker-data-dir", type=Path, default=None)
    parser.add_argument("--worker-v2-data-dir", type=Path, default=None)
    parser.add_argument("--epochs", type=int, default=12)
    parser.add_argument("--batch-size", type=int, default=4096)
    parser.add_argument("--lr", type=float, default=2.0e-3)
    parser.add_argument("--weight-decay", type=float, default=1e-2)
    parser.add_argument("--history-drop", type=float, default=0.50)
    parser.add_argument("--sample-weight-power", type=float, default=1.0)
    parser.add_argument("--max-loops", type=int, default=MAX_LOOPS)
    parser.add_argument("--loop-mid-dim", type=int, default=LOOP_MID_DIM)
    parser.add_argument("--mat-d-attn", type=int, default=MAT_D_ATTN)
    parser.add_argument("--fixedpt-eps", type=float, default=DEFAULT_FIXEDPT_EPS)
    parser.add_argument("--min-loops", type=int, default=DEFAULT_MIN_LOOPS)
    parser.add_argument("--no-step-emb", action="store_true")
    parser.add_argument("--ema-decay", type=float, default=0.0)
    parser.add_argument("--worker-v2-wvw-flee-boost", type=float, default=1.0)
    parser.add_argument("--worker-v2-wvw-escape-boost", type=float, default=1.0)
    parser.add_argument("--cpu-threads", type=int, default=4)
    parser.add_argument("--seed", type=int, default=2026)
    parser.add_argument("--device", default="auto")
    args = parser.parse_args()
    train_v3(
        args.data_dir,
        args.out_dir,
        splits_path=args.splits,
        reserved_path=args.reserved,
        worker_data_dir=args.worker_data_dir,
        worker_v2_data_dir=args.worker_v2_data_dir,
        epochs=args.epochs,
        batch_size=args.batch_size,
        lr=args.lr,
        weight_decay=args.weight_decay,
        history_drop=args.history_drop,
        sample_weight_power=args.sample_weight_power,
        max_loops=args.max_loops,
        loop_mid_dim=args.loop_mid_dim,
        mat_d_attn=args.mat_d_attn,
        fixedpt_eps=args.fixedpt_eps,
        min_loops=args.min_loops,
        use_step_emb=not args.no_step_emb,
        ema_decay=args.ema_decay,
        worker_v2_wvw_flee_boost=args.worker_v2_wvw_flee_boost,
        worker_v2_wvw_escape_boost=args.worker_v2_wvw_escape_boost,
        cpu_threads=args.cpu_threads,
        seed=args.seed,
        device_str=args.device,
    )


if __name__ == "__main__":
    main()
