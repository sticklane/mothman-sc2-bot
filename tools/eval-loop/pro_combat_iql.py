"""Experiment 8A: Implicit Q-Learning (IQL) + HL-Gauss Distributional Critic trainer.

Trains twin 51-bin HL-Gauss distributional Q-critics and an IQL expectile V-network
on frozen ProCombatV2Net h2 (128d) embeddings using:
  1. Pure-physics telescoping per-step local trade rewards from live SC2 rollouts
     (zero hand-tuned micro shaping bonuses).
  2. Causal 7-second (H=160 loops) local SUnitDiedEvent trade returns from canonical
     Stage-1 Pro train replays (50/50 mix, strictly zero validation/test/RESERVED leakage).

Exports backward-compatible schema=2 pro_combat_v2.json bundles matching the locked
#309/#313 q_critic + q_rerank contract:
  - v2.8a-qrerank: bit-for-bit preserved base actor + distilled scalar q_critic + q_rerank
  - v2.8a-awr: gentle pure-IQL-AWR actor polish (A = Q - V, zero manual shaping) + q_critic
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import itertools
import json
import math
import time
from collections import defaultdict
from concurrent.futures import ProcessPoolExecutor
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any

import numpy as np
import torch
from clips import ReplayCueError, _streams
from pro_combat_extract import DEFAULT_MANIFEST, DEFAULT_PACKS, resolve_replay_paths
from pro_combat_schema import (
    ACTOR_LIVE_COLS,
    ALLY_LIVE_COLS,
    ENGAGEMENT_RADIUS,
    HEAD_HIDDEN_DIM,
    K_ENEMIES,
    LN_EPS,
    NUM_ACTIONS,
    PREV_EMB_DIM,
    PREV_HISTORY_LEN,
    Q_CRITIC_HIDDEN_DIM,
    UNIT_EMB_DIM,
    UNIT_IDS,
    UNIT_VOCAB_SIZE,
    load_bundle,
    reference_q_forward,
    unit_spec,
    validate_bundle,
)
from pro_combat_stage2 import (
    CORE_LIVE_SPELL_ARCHETYPES,
    DEFAULT_BASE_MODEL,
    DEFAULT_OFFLINE_DATA,
    ECON_CATEGORIES,
    ECON_SCORING_MODES,
    ENERGY_CASTER_UNIT_IDS,
    TAG32_MASK,
    Stage2Config,
    _clean_name,
    _load_duel_outcomes,
    _sha256_file,
    _unit_id_from_name,
    align_offline_static_defense_features,
    build_stage2_golden_vectors,
    discover_duels,
    evaluate_spell_preservation,
    export_stage2_bundle,
    kl_bernoulli_classes,
    kl_categorical,
    kl_spell_and_target_guard,
    live_column_norms,
    load_bundle_into_net,
    load_split_guard,
    parse_traj_jsonl,
    probe_live_sensitivity,
    register_live_grad_hooks,
    stack_padded_feature_rows,
    stage2_live_awr_loss,
)
from torch import nn
from torch.nn import functional as F
from train_pro_combat_v2 import (
    DEFAULT_SPLITS,
    RESERVED_PATH,
    ProCombatV2Net,
    _batch_loss,
    _export_layernorm,
    _export_linear,
    _round_list,
    calibrate_on_validation,
    evaluate_predictions,
    load_combat_tensors,
    predict_dataset,
    train_worker_policy_v2,
    verify_zero_leakage,
)
from train_pro_combat_v3 import (
    ACTOR_FEAT_DIM_V4,
    ACTOR_FEAT_DIM_V5,
    ACTOR_LIVE_COLS_V5,
    ENEMY_FEAT_DIM_V5,
    ANGLE_CENTERS_RAD,
    DEFAULT_FIXEDPT_EPS,
    DEFAULT_KL_THRESH,
    DEFAULT_MIN_LOOPS,
    DSTRIDE_MAX,
    DTHETA_MAX,
    ENEMY_LIVE_COLS_V3,
    NUM_VQ_BINS,
    STRIDE_CENTERS_LOG,
    ProCombatV3Net,
    _v3_batch_loss,
    build_v3_golden_vectors,
    calibrate_v3_on_validation,
    encode_vqbet_targets,
    evaluate_v3_predictions,
    export_v3_bundle,
    load_combat_v3_tensors,
    load_v3_bundle,
    load_v3_net_from_bundle,
    predict_v3_dataset,
    probe_v4_hazards_and_backline,
    probe_v5_fight_conditions,
    reference_v3_q_critic_from_h2,
    validate_v3_bundle,
)

HALL_TO_RACE_IDX: dict[str, int] = {
    "commandcenter": 0,
    "orbitalcommand": 0,
    "planetaryfortress": 0,
    "nexus": 1,
    "hatchery": 2,
    "lair": 2,
    "hive": 2,
}


@dataclass
class IQLConfig:
    """Hyperparameters for HL-Gauss distributional IQL critic & pure-IQL AWR polish."""

    # Transition & reward physics
    gamma: float = 0.96
    n_step: int = 8
    max_step_gap: int = 16
    trade_radius: float = ENGAGEMENT_RADIUS
    team_reward_weight: float = 0.65
    self_loss_weight: float = 0.35
    death_loss_share: float = 0.50
    reward_scale: float = 1.50
    econ_worker_mult: float = 1.5
    pro_return_horizon: int = 160
    pro_quiet_weight: float = 0.25

    # Distributional HL-Gauss critic + IQL expectile
    n_bins: int = 51
    v_min: float = -1.0
    v_max: float = 1.0
    hl_sigma_ratio: float = 0.75
    hidden_dim: int = Q_CRITIC_HIDDEN_DIM
    loop_steps: int = 1
    loop_mid_dim: int = 0
    use_step_emb: bool = False
    teacher_hidden_dim: int = 0
    teacher_loop_mid_dim: int = 0
    expectile_tau: float = 0.70
    polyak: float = 0.005
    cql_ood_alpha: float = 0.02
    cql_ood_prob_thresh: float = 0.01
    cql_ood_margin: float = 0.10
    cql_ood_exclude_cast: bool = True
    offline_critic_weight: float = 0.50
    critic_epochs: int = 25
    critic_batch_size: int = 1024
    critic_lr: float = 1e-3
    critic_weight_decay: float = 1e-4

    # Scalar distillation for compact Rust export (n_bins=1)
    distill_epochs: int = 24
    distill_batch_size: int = 2048
    distill_lr: float = 2e-3
    distill_adv_weight: float = 4.0
    distill_unsupported_weight: float = 0.15

    # Test-time Rust Q-rerank config written into bundle["q_rerank"]
    rerank_beta: float = 0.50
    rerank_beta_by_race: tuple[float, float, float] | None = None
    rerank_min_pro_prob: float = 0.03
    rerank_q_clip: float = 1.0
    rerank_active_only: bool = True

    # Optional gentle pure-IQL AWR actor polish (zero manual shaping constants)
    awr_epochs: int = 5
    awr_batch_size: int = 1024
    awr_offline_batch_size: int = 2048
    awr_lr: float = 1.5e-4
    awr_live_lr_mult: float = 2.0
    awr_beta: float = 1.0
    awr_min_weight: float = 0.05
    awr_max_weight: float = 10.0
    awr_adv_clip: float = 4.0
    awr_noop_weight_share: float = 0.32
    awr_bc_weight: float = 1.0
    awr_kl_weight: float = 0.35
    awr_kl_target_weight: float = 0.0
    awr_per_race_norm: bool = True
    awr_cast_kl_mult: float = 4.0
    awr_dt_kl_mult: float = 1.5
    awr_retreat_kl_mult: float = 0.0
    awr_max_val_jsd: float = 0.005
    awr_max_val_ll_drift_pct: float = 1.5
    awr_min_live_cast_ratio: float = 0.70
    awr_min_live_archetype_cast_ratio: float = 0.70
    live_norm_cap_ratio: float = 0.0
    holdout_primary_live_frac: float = 0.0
    target_mean_loops: float = 0.0
    max_fixedpt_eps: float = 0.0
    live_kl_anchor_ref: bool = False
    calibrate_spell_thresholds_vs_ref: bool = False
    retrain_worker_v2: bool = False
    worker_v2_stack_boost: float = 5.0
    worker_v2_wvw_flee_boost: float = 1.0
    worker_v2_wvw_escape_boost: float = 1.0
    pro_return_workers: int = 4
    align_offline_static_defenses: bool = True
    seed: int = 2026


def hl_gauss_probs(
    targets: torch.Tensor,
    *,
    v_min: float = -1.0,
    v_max: float = 1.0,
    n_bins: int = 51,
    sigma_ratio: float = 0.75,
) -> torch.Tensor:
    """Exact Farebrother et al. (2024) HL-Gauss Gaussian-smoothed categorical targets."""
    dz = (v_max - v_min) / float(n_bins)
    sigma = max(sigma_ratio * dz, 1e-6)
    edges = torch.linspace(v_min, v_max, n_bins + 1, device=targets.device, dtype=torch.float32)
    y = targets.to(torch.float32).clamp(v_min, v_max).unsqueeze(-1)
    cdf = 0.5 * (1.0 + torch.erf((edges.unsqueeze(0) - y) / (math.sqrt(2.0) * sigma)))
    probs = (cdf[:, 1:] - cdf[:, :-1]).clamp_min(1e-7)
    return probs / probs.sum(dim=-1, keepdim=True)


def hl_gauss_centers(
    *,
    v_min: float = -1.0,
    v_max: float = 1.0,
    n_bins: int = 51,
    device: torch.device | None = None,
) -> torch.Tensor:
    """Mid-bin support centers z_i = v_min + (i + 0.5) * (v_max - v_min) / n_bins."""
    dz = (v_max - v_min) / float(n_bins)
    idx = torch.arange(n_bins, device=device, dtype=torch.float32)
    return v_min + (idx + 0.5) * dz


def expectile_loss(diff: torch.Tensor, tau: float = 0.70) -> torch.Tensor:
    """Asymmetric IQL expectile regression loss: E[|tau - I(diff < 0)| * diff^2]."""
    weight = torch.where(diff < 0.0, 1.0 - tau, tau)
    return (weight * diff.square()).mean()


@torch.no_grad()
def extract_h2_backbone(
    net: ProCombatV2Net | ProCombatV3Net,
    data: dict[str, torch.Tensor],
    device: torch.device,
    *,
    batch_size: int = 4096,
    return_action_logits: bool = False,
    adaptive: bool = True,
    fixedpt_eps: float = DEFAULT_FIXEDPT_EPS,
    kl_thresh: float = DEFAULT_KL_THRESH,
    min_loops: int = DEFAULT_MIN_LOOPS,
) -> tuple[torch.Tensor, torch.Tensor | None]:
    """Compute exact post-ReLU h2 (128d) embeddings matching ProCombatV2Net or ProCombatV3Net."""
    net.eval()
    n = len(data["race_idx"])
    h2_chunks: list[torch.Tensor] = []
    act_chunks: list[torch.Tensor] = []
    is_v3 = isinstance(net, ProCombatV3Net)
    for start in range(0, n, batch_size):
        sl = slice(start, min(n, start + batch_size))
        race = data["race_idx"][sl].to(device, non_blocking=True)
        ak = data["actor_kind_idx"][sl].to(device, non_blocking=True)
        prev = data["prev_orders"][sl].to(device, non_blocking=True)
        af = data["actor_feats"][sl].to(device, non_blocking=True)
        ek = data["enemy_kind_idx"][sl].to(device, non_blocking=True)
        em = data["enemy_mask"][sl].to(device, non_blocking=True)
        ef = data["enemy_feats"][sl].to(device, non_blocking=True)
        fk = data["ally_kind_idx"][sl].to(device, non_blocking=True)
        fm = data["ally_mask"][sl].to(device, non_blocking=True)
        ff = data["ally_feats"][sl].to(device, non_blocking=True)

        if is_v3:
            assert isinstance(net, ProCombatV3Net)
            out = net.forward_adaptive(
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
                adaptive=adaptive,
                fixedpt_eps=fixedpt_eps,
                kl_thresh=kl_thresh,
                min_loops=min_loops,
            )
            h2_chunks.append(out["h2"].cpu())
            if return_action_logits:
                act_chunks.append(out["action_logits"].cpu())
            continue

        e_emb = net.unit_emb(ek)
        e_in = torch.cat([e_emb, ef], dim=-1)
        e1 = F.relu(net.enemy_fc1(e_in))
        e2 = F.relu(net.enemy_fc2(e1)) * em.unsqueeze(-1)
        e_cnt = em.sum(dim=1, keepdim=True).clamp_min(1.0)
        e_mean = e2.sum(dim=1) / e_cnt
        e_max = e2.masked_fill(em.unsqueeze(-1) <= 0.5, -1e9).max(dim=1).values
        e_max = torch.where(em.sum(dim=1, keepdim=True) > 0.5, e_max, torch.zeros_like(e_max))

        f_emb = net.unit_emb(fk)
        f_in = torch.cat([f_emb, ff], dim=-1)
        a1 = F.relu(net.ally_fc1(f_in)) * fm.unsqueeze(-1)
        f_cnt = fm.sum(dim=1, keepdim=True).clamp_min(1.0)
        a_mean = a1.sum(dim=1) / f_cnt
        a_max = a1.masked_fill(fm.unsqueeze(-1) <= 0.5, -1e9).max(dim=1).values
        a_max = torch.where(fm.sum(dim=1, keepdim=True) > 0.5, a_max, torch.zeros_like(a_max))

        a_emb = net.unit_emb(ak)
        p_emb = net.prev_emb(prev).flatten(1)
        fused = torch.cat([a_emb, p_emb, af, e_max, e_mean, a_max, a_mean], dim=-1)

        h0 = F.relu(net.ln0(net.fc0(fused)))
        h1 = F.relu(net.ln1(net.fc1(h0) + h0))
        h2 = F.relu(net.fc2(h1))
        h2_chunks.append(h2.cpu())

        if return_action_logits:
            act_stack = torch.stack([head(h2) for head in net.action_heads], dim=1)
            b_idx = torch.arange(h2.size(0), device=device)
            act_chunks.append(act_stack[b_idx, race].cpu())

    h2_all = torch.cat(h2_chunks, dim=0)
    act_all = torch.cat(act_chunks, dim=0) if return_action_logits else None
    return h2_all, act_all


def _race_step_emb(
    step_embs: nn.ParameterList, race_idx: torch.Tensor, step_idx: int
) -> torch.Tensor:
    """Zero-sync batched per-race step embedding slice for loop step `step_idx`."""
    s = min(step_idx, step_embs[0].size(0) - 1)
    return torch.stack([p[s] for p in step_embs], dim=0)[race_idx]


def _race_linear(
    x: torch.Tensor, layers: nn.ModuleList, race_idx: torch.Tensor
) -> torch.Tensor:
    """Zero-sync batched per-race linear using native BLAS/rocBLAS GEMM."""
    w_cat = torch.cat([m.weight for m in layers], dim=0)
    b_cat = torch.cat([m.bias for m in layers], dim=0)
    out_all = F.linear(x, w_cat, b_cat).view(x.size(0), 3, -1)
    return out_all[torch.arange(x.size(0), device=x.device), race_idx]


def _race_layernorm(
    x: torch.Tensor, layers: nn.ModuleList, race_idx: torch.Tensor
) -> torch.Tensor:
    """Zero-sync batched per-race LayerNorm matching nn.LayerNorm(dim, eps=LN_EPS)."""
    d = x.size(-1)
    xn = F.layer_norm(x, (d,), eps=LN_EPS)
    w_r = torch.stack([m.weight for m in layers], dim=0)[race_idx]
    b_r = torch.stack([m.bias for m in layers], dim=0)[race_idx]
    return xn * w_r + b_r


class DistributionalRaceQNet(nn.Module):
    """Per-race distributional Q head over frozen 128d h2 (supports L=1 and looped L>=1 + step_emb)."""

    def __init__(
        self,
        hidden_dim: int = 64,
        n_bins: int = 51,
        *,
        in_dim: int = HEAD_HIDDEN_DIM,
        loop_steps: int = 1,
        loop_mid_dim: int = 0,
        use_step_emb: bool = False,
    ) -> None:
        super().__init__()
        self.in_dim = int(in_dim)
        self.hidden_dim = hidden_dim
        self.n_bins = n_bins
        self.loop_steps = max(1, int(loop_steps))
        self.loop_mid_dim = max(0, int(loop_mid_dim))
        self.use_step_emb = bool(use_step_emb) and self.loop_mid_dim > 0
        self.fc1 = nn.ModuleList([nn.Linear(self.in_dim, hidden_dim) for _ in range(3)])
        if self.loop_mid_dim > 0:
            self.loop_ln = nn.ModuleList(
                [nn.LayerNorm(hidden_dim, eps=LN_EPS) for _ in range(3)]
            )
            self.loop_fc1 = nn.ModuleList(
                [nn.Linear(hidden_dim, self.loop_mid_dim) for _ in range(3)]
            )
            self.loop_fc2 = nn.ModuleList(
                [nn.Linear(self.loop_mid_dim, hidden_dim) for _ in range(3)]
            )
            for m in self.loop_fc2:
                nn.init.normal_(m.weight, 0.0, 0.02)
                nn.init.zeros_(m.bias)
            if self.use_step_emb:
                self.step_emb: nn.ParameterList | None = nn.ParameterList(
                    [nn.Parameter(torch.empty(self.loop_steps, hidden_dim)) for _ in range(3)]
                )
                for p in self.step_emb:
                    nn.init.normal_(p, 0.0, 0.02)
            else:
                self.step_emb = None
        else:
            self.loop_ln = None
            self.loop_fc1 = None
            self.loop_fc2 = None
            self.step_emb = None
        self.q_bins = nn.ModuleList(
            [nn.Linear(hidden_dim, NUM_ACTIONS * n_bins) for _ in range(3)]
        )

    def forward_steps(
        self, h2: torch.Tensor, race_idx: torch.Tensor
    ) -> list[torch.Tensor]:
        x_inj = F.relu(_race_linear(h2, self.fc1, race_idx))
        if self.loop_mid_dim <= 0 or self.loop_ln is None:
            return [_race_linear(x_inj, self.q_bins, race_idx).view(-1, NUM_ACTIONS, self.n_bins)]
        assert self.loop_fc1 is not None and self.loop_fc2 is not None
        h = x_inj
        outs: list[torch.Tensor] = []
        for s in range(self.loop_steps):
            u_in = h + x_inj
            if self.step_emb is not None:
                u_in = u_in + _race_step_emb(self.step_emb, race_idx, s)
            u = _race_layernorm(u_in, self.loop_ln, race_idx)
            h = h + _race_linear(F.relu(_race_linear(u, self.loop_fc1, race_idx)), self.loop_fc2, race_idx)
            outs.append(_race_linear(h, self.q_bins, race_idx).view(-1, NUM_ACTIONS, self.n_bins))
        return outs

    def forward(self, h2: torch.Tensor, race_idx: torch.Tensor) -> torch.Tensor:
        """Return final-step (B, NUM_ACTIONS, n_bins) distributional logits selected by race_idx."""
        return self.forward_steps(h2, race_idx)[-1]


class ScalarRaceVNet(nn.Module):
    """Per-race scalar expectile V(s) head over frozen 128d h2 (supports L=1 and looped L>=1 + step_emb)."""

    def __init__(
        self,
        hidden_dim: int = 64,
        *,
        in_dim: int = HEAD_HIDDEN_DIM,
        loop_steps: int = 1,
        loop_mid_dim: int = 0,
        use_step_emb: bool = False,
    ) -> None:
        super().__init__()
        self.in_dim = int(in_dim)
        self.hidden_dim = hidden_dim
        self.loop_steps = max(1, int(loop_steps))
        self.loop_mid_dim = max(0, int(loop_mid_dim))
        self.use_step_emb = bool(use_step_emb) and self.loop_mid_dim > 0
        self.fc1 = nn.ModuleList([nn.Linear(self.in_dim, hidden_dim) for _ in range(3)])
        if self.loop_mid_dim > 0:
            self.loop_ln = nn.ModuleList(
                [nn.LayerNorm(hidden_dim, eps=LN_EPS) for _ in range(3)]
            )
            self.loop_fc1 = nn.ModuleList(
                [nn.Linear(hidden_dim, self.loop_mid_dim) for _ in range(3)]
            )
            self.loop_fc2 = nn.ModuleList(
                [nn.Linear(self.loop_mid_dim, hidden_dim) for _ in range(3)]
            )
            for m in self.loop_fc2:
                nn.init.normal_(m.weight, 0.0, 0.02)
                nn.init.zeros_(m.bias)
            if self.use_step_emb:
                self.step_emb: nn.ParameterList | None = nn.ParameterList(
                    [nn.Parameter(torch.empty(self.loop_steps, hidden_dim)) for _ in range(3)]
                )
                for p in self.step_emb:
                    nn.init.normal_(p, 0.0, 0.02)
            else:
                self.step_emb = None
        else:
            self.loop_ln = None
            self.loop_fc1 = None
            self.loop_fc2 = None
            self.step_emb = None
        self.out = nn.ModuleList([nn.Linear(hidden_dim, 1) for _ in range(3)])

    def forward_steps(
        self, h2: torch.Tensor, race_idx: torch.Tensor
    ) -> list[torch.Tensor]:
        x_inj = F.relu(_race_linear(h2, self.fc1, race_idx))
        if self.loop_mid_dim <= 0 or self.loop_ln is None:
            return [_race_linear(x_inj, self.out, race_idx).squeeze(-1)]
        assert self.loop_fc1 is not None and self.loop_fc2 is not None
        h = x_inj
        outs: list[torch.Tensor] = []
        for s in range(self.loop_steps):
            u_in = h + x_inj
            if self.step_emb is not None:
                u_in = u_in + _race_step_emb(self.step_emb, race_idx, s)
            u = _race_layernorm(u_in, self.loop_ln, race_idx)
            h = h + _race_linear(F.relu(_race_linear(u, self.loop_fc1, race_idx)), self.loop_fc2, race_idx)
            outs.append(_race_linear(h, self.out, race_idx).squeeze(-1))
        return outs

    def forward(self, h2: torch.Tensor, race_idx: torch.Tensor) -> torch.Tensor:
        return self.forward_steps(h2, race_idx)[-1]


class ExportQCriticNet(nn.Module):
    """Exact #309/#313 + #367 Contract A + #416 step_emb exportable q_critic module."""

    def __init__(
        self,
        *,
        hidden_dim: int = Q_CRITIC_HIDDEN_DIM,
        n_bins: int = 1,
        v_min: float = -1.0,
        v_max: float = 1.0,
        loop_steps: int = 1,
        loop_mid_dim: int = 0,
        use_step_emb: bool = False,
    ) -> None:
        super().__init__()
        self.hidden_dim = hidden_dim
        self.n_bins = n_bins
        self.v_min = float(v_min)
        self.v_max = float(v_max)
        self.loop_steps = max(1, int(loop_steps))
        self.loop_mid_dim = max(0, int(loop_mid_dim))
        self.use_step_emb = bool(use_step_emb) and self.loop_mid_dim > 0
        self.fc1 = nn.ModuleList([nn.Linear(HEAD_HIDDEN_DIM, hidden_dim) for _ in range(3)])
        if self.loop_mid_dim > 0:
            self.loop_ln = nn.ModuleList(
                [nn.LayerNorm(hidden_dim, eps=LN_EPS) for _ in range(3)]
            )
            self.loop_fc1 = nn.ModuleList(
                [nn.Linear(hidden_dim, self.loop_mid_dim) for _ in range(3)]
            )
            self.loop_fc2 = nn.ModuleList(
                [nn.Linear(self.loop_mid_dim, hidden_dim) for _ in range(3)]
            )
            for m in self.loop_fc2:
                nn.init.normal_(m.weight, 0.0, 0.02)
                nn.init.zeros_(m.bias)
            if self.use_step_emb:
                self.step_emb: nn.ParameterList | None = nn.ParameterList(
                    [nn.Parameter(torch.empty(self.loop_steps, hidden_dim)) for _ in range(3)]
                )
                for p in self.step_emb:
                    nn.init.normal_(p, 0.0, 0.02)
            else:
                self.step_emb = None
        else:
            self.loop_ln = None
            self.loop_fc1 = None
            self.loop_fc2 = None
            self.step_emb = None
        self.q_bins = nn.ModuleList(
            [nn.Linear(hidden_dim, NUM_ACTIONS * n_bins) for _ in range(3)]
        )
        self.v_bins = nn.ModuleList([nn.Linear(hidden_dim, n_bins) for _ in range(3)])

    def forward(
        self, h2: torch.Tensor, race_idx: torch.Tensor
    ) -> tuple[torch.Tensor, torch.Tensor]:
        """Return (q_values: (B, 14), v_value: (B,)) matching Rust pro_policy bit-for-bit."""
        x_inj = F.relu(_race_linear(h2, self.fc1, race_idx))
        h = x_inj
        if self.loop_mid_dim > 0 and self.loop_ln is not None:
            assert self.loop_fc1 is not None and self.loop_fc2 is not None
            for s in range(self.loop_steps):
                u_in = h + x_inj
                if self.step_emb is not None:
                    u_in = u_in + _race_step_emb(self.step_emb, race_idx, s)
                u = _race_layernorm(u_in, self.loop_ln, race_idx)
                h = h + _race_linear(
                    F.relu(_race_linear(u, self.loop_fc1, race_idx)), self.loop_fc2, race_idx
                )
        qr = _race_linear(h, self.q_bins, race_idx)
        vr = _race_linear(h, self.v_bins, race_idx)
        if self.n_bins == 1:
            return qr, vr.squeeze(-1)
        z = hl_gauss_centers(
            v_min=self.v_min, v_max=self.v_max, n_bins=self.n_bins, device=h2.device
        )
        qp = F.softmax(qr.view(-1, NUM_ACTIONS, self.n_bins), dim=-1)
        q_out = (qp * z.view(1, 1, -1)).sum(dim=-1)
        vp = F.softmax(vr, dim=-1)
        v_out = (vp * z.view(1, -1)).sum(dim=-1)
        return q_out, v_out

    def export_dict(self) -> dict[str, Any]:
        """Export exact #309/#313 + #367 Contract A + optional #416 step_emb JSON structure."""
        out: dict[str, Any] = {
            "hidden_dim": self.hidden_dim,
            "n_bins": self.n_bins,
            "v_min": self.v_min,
            "v_max": self.v_max,
        }
        if self.loop_mid_dim > 0 and self.loop_ln is not None:
            assert self.loop_fc1 is not None and self.loop_fc2 is not None
            out["loop_steps"] = self.loop_steps
            out["loop_mid_dim"] = self.loop_mid_dim
            heads = []
            for r in range(3):
                hd: dict[str, Any] = {
                    "fc1": _export_linear(self.fc1[r]),
                    "loop_ln": _export_layernorm(self.loop_ln[r]),
                    "loop_fc1": _export_linear(self.loop_fc1[r]),
                    "loop_fc2": _export_linear(self.loop_fc2[r]),
                    "q_bins": _export_linear(self.q_bins[r]),
                    "v_bins": _export_linear(self.v_bins[r]),
                }
                if self.step_emb is not None:
                    hd["step_emb"] = _round_list(self.step_emb[r].detach().cpu().numpy())
                heads.append(hd)
            out["heads"] = heads
        else:
            out["heads"] = [
                {
                    "fc1": _export_linear(self.fc1[r]),
                    "q_bins": _export_linear(self.q_bins[r]),
                    "v_bins": _export_linear(self.v_bins[r]),
                }
                for r in range(3)
            ]
        return out


def load_q_critic_into_net(bundle: dict[str, Any]) -> ExportQCriticNet:
    """Hydrate ExportQCriticNet from bundle['q_critic'] (supports L=1, looped L>=1, and step_emb)."""
    qc = bundle["q_critic"]
    h0 = qc["heads"][0]
    has_loop = h0.get("loop_ln") is not None and h0.get("loop_fc1") is not None
    has_se = has_loop and h0.get("step_emb") is not None
    loop_mid_dim = (
        int(qc.get("loop_mid_dim") or len(h0["loop_fc1"]["b"])) if has_loop else 0
    )
    net = ExportQCriticNet(
        hidden_dim=int(qc["hidden_dim"]),
        n_bins=int(qc["n_bins"]),
        v_min=float(qc["v_min"]),
        v_max=float(qc["v_max"]),
        loop_steps=int(qc.get("loop_steps", 1)),
        loop_mid_dim=loop_mid_dim,
        use_step_emb=has_se,
    )
    with torch.no_grad():
        for r in range(3):
            head = qc["heads"][r]
            net.fc1[r].weight.copy_(torch.tensor(head["fc1"]["w"], dtype=torch.float32))
            net.fc1[r].bias.copy_(torch.tensor(head["fc1"]["b"], dtype=torch.float32))
            if has_loop and net.loop_ln is not None:
                assert net.loop_fc1 is not None and net.loop_fc2 is not None
                net.loop_ln[r].weight.copy_(torch.tensor(head["loop_ln"]["w"], dtype=torch.float32))
                net.loop_ln[r].bias.copy_(torch.tensor(head["loop_ln"]["b"], dtype=torch.float32))
                net.loop_fc1[r].weight.copy_(torch.tensor(head["loop_fc1"]["w"], dtype=torch.float32))
                net.loop_fc1[r].bias.copy_(torch.tensor(head["loop_fc1"]["b"], dtype=torch.float32))
                net.loop_fc2[r].weight.copy_(torch.tensor(head["loop_fc2"]["w"], dtype=torch.float32))
                net.loop_fc2[r].bias.copy_(torch.tensor(head["loop_fc2"]["b"], dtype=torch.float32))
                if has_se and net.step_emb is not None:
                    net.step_emb[r].copy_(torch.tensor(head["step_emb"], dtype=torch.float32))
            net.q_bins[r].weight.copy_(torch.tensor(head["q_bins"]["w"], dtype=torch.float32))
            net.q_bins[r].bias.copy_(torch.tensor(head["q_bins"]["b"], dtype=torch.float32))
            if head.get("v_bins") is not None:
                net.v_bins[r].weight.copy_(
                    torch.tensor(head["v_bins"]["w"], dtype=torch.float32)
                )
                net.v_bins[r].bias.copy_(
                    torch.tensor(head["v_bins"]["b"], dtype=torch.float32)
                )
    return net


def _decode_replay_death_timeline(args: tuple[str, str]) -> tuple[str, dict[int, int], list[tuple[int, int, float]]]:
    """Decode player races and combat/worker death timeline from one replay's tracker events."""
    sha, path_str = args
    replay_path = Path(path_str)
    units: dict[int, tuple[int, float]] = {}
    player_races: dict[int, int] = {}
    deaths: list[tuple[int, int, float]] = []

    try:
        with _streams(replay_path) as (archive, _header, protocol):
            raw_tracker = archive.read_file("replay.tracker.events")
            for ev in protocol.decode_replay_tracker_events(raw_tracker):
                kind = ev["_event"].rsplit(".", 1)[-1]
                tick = int(ev.get("_gameloop", 0))
                if kind in ("SUnitBornEvent", "SUnitInitEvent"):
                    ti = ev.get("m_unitTagIndex")
                    tr = ev.get("m_unitTagRecycle")
                    owner = int(ev.get("m_controlPlayerId") or 0)
                    if ti is None or tr is None or owner not in (1, 2):
                        continue
                    name = _clean_name(ev.get("m_unitTypeName"))
                    lname = name.strip().lower()
                    if owner not in player_races and lname in HALL_TO_RACE_IDX:
                        player_races[owner] = HALL_TO_RACE_IDX[lname]
                    uid = _unit_id_from_name(name)
                    if uid != 0:
                        val = float(unit_spec(uid).value_k)
                        units[((int(ti) << 18) | int(tr)) & TAG32_MASK] = (owner, val)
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
                            units[tag32] = (units[tag32][0], float(unit_spec(uid).value_k))
                elif kind == "SUnitDiedEvent":
                    ti = ev.get("m_unitTagIndex")
                    tr = ev.get("m_unitTagRecycle")
                    if ti is None or tr is None:
                        continue
                    tag32 = ((int(ti) << 18) | int(tr)) & TAG32_MASK
                    meta = units.pop(tag32, None)
                    if meta is not None:
                        deaths.append((tick, meta[0], meta[1]))
    except (OSError, ValueError, KeyError, IndexError, EOFError, ReplayCueError):
        return sha, {}, []

    deaths.sort(key=lambda item: item[0])
    return sha, player_races, deaths


def extract_offline_pro_returns(
    offline_data_dir: Path,
    out_path: Path,
    *,
    splits_path: Path = DEFAULT_SPLITS,
    reserved_path: Path = RESERVED_PATH,
    packs_dir: Path = DEFAULT_PACKS,
    manifest_path: Path = DEFAULT_MANIFEST,
    horizon_loops: int = 160,
    quiet_weight: float = 0.25,
    workers: int = 8,
) -> tuple[np.ndarray, np.ndarray, dict[str, Any]]:
    """Extract causal H-loop local trade returns strictly for canonical train replays."""
    splits, reserved, split_meta = load_split_guard(splits_path, reserved_path)
    tr_path = offline_data_dir / "train_combat_v5.npz"
    if not tr_path.is_file():
        tr_path = offline_data_dir / "train_combat_v4.npz"
    if not tr_path.is_file():
        tr_path = offline_data_dir / "train_combat_v3.npz"
    if not tr_path.is_file():
        tr_path = offline_data_dir / "train_combat.npz"
    tr = np.load(tr_path, allow_pickle=False)
    game_shas = [str(s) for s in tr["game_shas"].tolist()]
    for sha in game_shas:
        if sha in reserved:
            raise ValueError(f"Leakage guard: RESERVED origin in train_combat.npz: {sha[:16]}")
        if splits.get(sha) != "train":
            raise ValueError(
                f"Leakage guard: non-train origin in train_combat.npz: {sha[:16]} "
                f"(fold={splits.get(sha)!r})"
            )

    replay_paths = resolve_replay_paths(splits, packs_dir, manifest_path)
    tasks = [(sha, str(replay_paths[sha])) for sha in game_shas if sha in replay_paths]
    timelines: dict[str, tuple[dict[int, int], list[tuple[int, int, float]]]] = {}
    if workers > 1 and len(tasks) > 1:
        with ProcessPoolExecutor(max_workers=workers) as pool:
            for sha, races, deaths in pool.map(_decode_replay_death_timeline, tasks, chunksize=8):
                timelines[sha] = (races, deaths)
    else:
        for item in tasks:
            sha, races, deaths = _decode_replay_death_timeline(item)
            timelines[sha] = (races, deaths)

    game_idx = tr["game_idx"].astype(np.int64)
    tick = tr["tick"].astype(np.int64)
    race_idx = tr["race_idx"].astype(np.int64)
    n = len(game_idx)
    pro_ret = np.zeros(n, dtype=np.float32)
    pro_val = np.zeros(n, dtype=np.float32)

    non_mirror_games = 0
    mirror_games = 0
    missing_games = 0
    for gi, sha in enumerate(game_shas):
        entry = timelines.get(sha)
        if entry is None:
            missing_games += 1
            continue
        races, deaths = entry
        if 1 not in races or 2 not in races or races[1] == races[2]:
            mirror_games += 1
            continue
        non_mirror_games += 1
        row_mask = np.flatnonzero(game_idx == gi)
        if len(row_mask) == 0:
            continue
        if not deaths:
            pro_val[row_mask] = quiet_weight
            continue

        d_loops = np.asarray([d[0] for d in deaths], dtype=np.int64)
        p1_vals = np.asarray([d[2] if d[1] == 1 else 0.0 for d in deaths], dtype=np.float64)
        p2_vals = np.asarray([d[2] if d[1] == 2 else 0.0 for d in deaths], dtype=np.float64)
        p1_cs = np.concatenate([[0.0], np.cumsum(p1_vals)])
        p2_cs = np.concatenate([[0.0], np.cumsum(p2_vals)])

        t_rows = tick[row_mask]
        lo = np.searchsorted(d_loops, t_rows, side="right")
        hi = np.searchsorted(d_loops, t_rows + horizon_loops, side="right")
        p1_lost = p1_cs[hi] - p1_cs[lo]
        p2_lost = p2_cs[hi] - p2_cs[lo]

        r_rows = race_idx[row_mask]
        is_p1 = r_rows == races[1]
        is_p2 = r_rows == races[2]
        known = is_p1 | is_p2
        ally_lost = np.where(is_p1, p1_lost, p2_lost)
        enemy_lost = np.where(is_p1, p2_lost, p1_lost)
        tot_lost = ally_lost + enemy_lost
        ret = (enemy_lost - ally_lost) / (tot_lost + 0.35)
        w_valid = np.where(tot_lost > 1e-6, 1.0, quiet_weight)
        pro_ret[row_mask] = np.where(known, np.clip(ret, -1.0, 1.0), 0.0).astype(np.float32)
        pro_val[row_mask] = np.where(known, w_valid, 0.0).astype(np.float32)

    out_path.parent.mkdir(parents=True, exist_ok=True)
    summary = {
        "leakage_audit": {
            **split_meta,
            "train_games": len(game_shas),
            "validation_origins_used": 0,
            "test_origins_used": 0,
            "reserved_origins_used": 0,
        },
        "horizon_loops": horizon_loops,
        "non_mirror_games": non_mirror_games,
        "mirror_games_skipped": mirror_games,
        "missing_games": missing_games,
        "rows_total": n,
        "rows_valid": int((pro_val > 0.0).sum()),
        "rows_active_trade": int((pro_val >= 0.99).sum()),
        "mean_return_active": (
            round(float(pro_ret[pro_val >= 0.99].mean()), 5)
            if (pro_val >= 0.99).any()
            else 0.0
        ),
        "std_return_active": (
            round(float(pro_ret[pro_val >= 0.99].std()), 5)
            if (pro_val >= 0.99).any()
            else 0.0
        ),
    }
    np.savez_compressed(
        out_path,
        pro_return=pro_ret,
        pro_valid=pro_val,
        game_shas=np.asarray(game_shas),
    )
    out_path.with_suffix(".summary.json").write_text(
        json.dumps(summary, indent=2, allow_nan=False) + "\n"
    )
    return pro_ret, pro_val, summary


def build_live_transitions(
    rollout_dirs: list[Path],
    *,
    splits_path: Path = DEFAULT_SPLITS,
    reserved_path: Path = RESERVED_PATH,
    config: IQLConfig | None = None,
    allow_synthetic: bool = False,
) -> tuple[dict[str, torch.Tensor], dict[str, Any]]:
    """Build pure-physics telescoping transition tuples (s_t, a_t, r_t, s_{t+1}, done).

    Reward uses strictly per-step local HP/shield/death trade delta and unit self-survival
    with ZERO hand-tuned micro shaping bonuses.
    """
    cfg = config or IQLConfig()
    splits, reserved, split_meta = load_split_guard(splits_path, reserved_path)
    duels = discover_duels(rollout_dirs, splits, reserved, allow_synthetic=allow_synthetic)

    all_rows: list[dict[str, Any]] = []
    duel_ids: list[int] = []
    rewards: list[float] = []
    next_indices: list[int] = []
    dones: list[float] = []
    gamma_steps: list[float] = []
    n_step_returns: list[float] = []
    n_step_next_indices: list[int] = []
    n_step_dones: list[float] = []
    n_step_gammas: list[float] = []
    mc_returns: list[float] = []
    parse_totals: dict[str, int] = defaultdict(int)
    unique_origins: set[str] = set()
    unique_scenarios: set[str] = set()
    unique_arms: set[str] = set()
    r2_trade = cfg.trade_radius * cfg.trade_radius
    death_share = float(np.clip(cfg.death_loss_share, 0.0, 1.0))
    hp_share = 1.0 - death_share
    n_k = max(1, int(cfg.n_step))

    for d_idx, duel in enumerate(duels):
        unique_origins.add(duel["origin_match_id"])
        unique_origins.update(duel.get("secondary_origins") or ())
        unique_scenarios.add(duel["scenario_id"])
        unique_arms.add(duel["arm"])

        arena = duel.get("arena") or {}
        case = duel.get("case") or {}
        start_loop = int(arena.get("start_loop") or 0)
        scoring_mode = str(
            arena.get("scoring_mode") or case.get("scoring_mode") or "combat"
        ).lower()
        category = str(arena.get("category") or case.get("category") or "").lower()
        is_econ = (
            scoring_mode in ECON_SCORING_MODES
            or category in ECON_CATEGORIES
            or arena.get("pass_net_econ_min") is not None
        )

        outcomes = _load_duel_outcomes(duel["dir"], start_loop=start_loop)
        deaths = outcomes["deaths"]
        p1_rows, st1 = parse_traj_jsonl(duel["dir"] / "p1_pro_traj.jsonl", side=1)
        p2_rows, st2 = parse_traj_jsonl(duel["dir"] / "p2_pro_traj.jsonl", side=2)
        for st in (st1, st2):
            for k, v in st.items():
                parse_totals[k] += v

        # Build exact telescoping loss events: (event_tick, owner, x, y, val_lost)
        loss_events: list[tuple[int, int, float, float, float]] = []
        logged_tags: set[int] = set()
        side_unit_seqs: dict[int, dict[int, list[dict[str, Any]]]] = {1: defaultdict(list), 2: defaultdict(list)}

        for side, s_rows in ((1, p1_rows), (2, p2_rows)):
            for r in s_rows:
                logged_tags.add(r["tag32"])
                side_unit_seqs[side][r["tag32"]].append(r)
            for tag32, seq in side_unit_seqs[side].items():
                seq.sort(key=lambda item: item["tick"])
                u_val = max(float(unit_spec(seq[0]["unit_kind"]).value_k), 0.025)
                for cur, nxt in itertools.pairwise(seq):
                    dt = nxt["tick"] - cur["tick"]
                    if 1 <= dt <= cfg.max_step_gap:
                        hp0 = float(cur["actor_feats"][38]) if float(cur["actor_feats"][37]) > 0.5 else 1.0
                        hp1 = float(nxt["actor_feats"][38]) if float(nxt["actor_feats"][37]) > 0.5 else 1.0
                        dhp = max(0.0, hp0 - hp1)
                        if dhp > 1e-6 and hp_share > 0.0:
                            loss_events.append(
                                (nxt["tick"], side, nxt["x"], nxt["y"], dhp * hp_share * u_val)
                            )
                last_r = seq[-1]
                d_info = deaths.get(tag32)
                if d_info is not None and last_r["tick"] <= int(d_info["loop"]) <= last_r["tick"] + 24:
                    hp_last = (
                        float(last_r["actor_feats"][38])
                        if float(last_r["actor_feats"][37]) > 0.5
                        else 1.0
                    )
                    death_val = (hp_last * hp_share + death_share) * u_val
                    if death_val > 1e-6:
                        loss_events.append(
                            (int(d_info["loop"]), side, float(d_info["x"]), float(d_info["y"]), death_val)
                        )

        # Recover enemy damage from P1 observations if P2 has no trajectory file (e.g. vs default).
        obs_enemy_tags: set[int] = set()
        if p1_rows and not p2_rows:
            enemy_obs: dict[int, dict[int, tuple[float, float, float, float]]] = defaultdict(dict)
            for r in p1_rows:
                etags = r.get("enemy_tags")
                if not etags:
                    continue
                tk = r["tick"]
                ef = r["enemy_feats"]
                em = r["enemy_mask"]
                ek = r["enemy_idx"]
                for k in range(K_ENEMIES):
                    if em[k] <= 0.5 or float(ef[k, 13]) <= 0.5:
                        continue
                    et = int(etags[k]) & TAG32_MASK
                    if et == 0 or et in logged_tags:
                        continue
                    obs_enemy_tags.add(et)
                    ehp = float(ef[k, 14])
                    e_uid = UNIT_IDS[ek[k]] if 0 <= ek[k] < UNIT_VOCAB_SIZE else 0
                    ev_k = max(float(unit_spec(e_uid).value_k), 0.025)
                    prev_o = enemy_obs[et].get(tk)
                    if prev_o is None or ehp < prev_o[0]:
                        enemy_obs[et][tk] = (ehp, r["x"], r["y"], ev_k)
            for et, tk_map in enemy_obs.items():
                pts = sorted(tk_map.items())
                for (t0, (hp0, _, _, ev_k)), (t1, (hp1, x1, y1, _)) in itertools.pairwise(pts):
                    if 1 <= t1 - t0 <= cfg.max_step_gap:
                        dhp = max(0.0, hp0 - hp1)
                        if dhp > 1e-6 and hp_share > 0.0:
                            loss_events.append((t1, 2, x1, y1, dhp * hp_share * ev_k))
                t_last, (hp_last, _xl, _yl, ev_k) = pts[-1]
                d_info = deaths.get(et)
                if d_info is not None and t_last <= int(d_info["loop"]) <= t_last + 24:
                    death_val = (hp_last * hp_share + death_share) * ev_k
                    if death_val > 1e-6:
                        loss_events.append(
                            (int(d_info["loop"]), 2, float(d_info["x"]), float(d_info["y"]), death_val)
                        )

        # Add deaths of unlogged units (workers, static defenses, default units not observed).
        for tag32, d_info in deaths.items():
            owner = int(d_info["owner"])
            if owner not in (1, 2) or tag32 in logged_tags or tag32 in obs_enemy_tags:
                continue
            val_k = max(float(d_info["value"]) / 1000.0, 0.025)
            if is_econ and d_info["is_worker"]:
                val_k *= cfg.econ_worker_mult
            loss_events.append(
                (int(d_info["loop"]), owner, float(d_info["x"]), float(d_info["y"]), val_k)
            )

        loss_events.sort(key=lambda item: item[0])
        ev_ticks = np.asarray([e[0] for e in loss_events], dtype=np.int64) if loss_events else np.empty(0, dtype=np.int64)

        # Assemble transitions per unit sequence.
        for side in (1, 2):
            for tag32, seq in side_unit_seqs[side].items():
                if not seq:
                    continue
                d_self = deaths.get(tag32)
                d_self_loop = int(d_self["loop"]) if d_self is not None else None
                base_idx = len(all_rows)
                seq_rewards: list[float] = []
                seq_gammas: list[float] = []
                seq_dones: list[float] = []

                for j, r in enumerate(seq):
                    tk = r["tick"]
                    hp0 = float(r["actor_feats"][38]) if float(r["actor_feats"][37]) > 0.5 else 1.0
                    has_next = (j + 1 < len(seq)) and (1 <= seq[j + 1]["tick"] - tk <= cfg.max_step_gap)
                    if has_next:
                        nxt = seq[j + 1]
                        t_end = nxt["tick"]
                        dt = t_end - tk
                        hp1 = float(nxt["actor_feats"][38]) if float(nxt["actor_feats"][37]) > 0.5 else 1.0
                        self_loss_frac = hp_share * max(0.0, hp0 - hp1)
                        nxt_global = base_idx + j + 1
                        done_f = 0.0
                        g_step = cfg.gamma ** (dt / 4.0)
                    else:
                        if d_self_loop is not None and tk <= d_self_loop <= tk + 24:
                            t_end = max(tk + 4, d_self_loop)
                            self_loss_frac = hp_share * hp0 + death_share
                        else:
                            t_end = tk + 4
                            self_loss_frac = 0.0
                        nxt_global = base_idx + j
                        done_f = 1.0
                        g_step = 0.0

                    # Local enemy & ally value losses in (tk, t_end] within trade_radius.
                    e_loss = 0.0
                    a_loss = 0.0
                    if len(ev_ticks) > 0:
                        lo = int(np.searchsorted(ev_ticks, tk, side="right"))
                        hi = int(np.searchsorted(ev_ticks, t_end, side="right"))
                        ux, uy = r["x"], r["y"]
                        for ei in range(lo, hi):
                            _, own, ex, ey, dv = loss_events[ei]
                            if (ex - ux) * (ex - ux) + (ey - uy) * (ey - uy) <= r2_trade:
                                if own == side:
                                    a_loss += dv
                                else:
                                    e_loss += dv

                    # Estimate local value scale from actor + visible allies + visible enemies.
                    a_vis = float(unit_spec(r["unit_kind"]).value_k) + sum(
                        float(unit_spec(UNIT_IDS[r["ally_idx"][k]]).value_k)
                        for k in range(len(r["ally_idx"]))
                        if r["ally_mask"][k] > 0.5 and 0 <= r["ally_idx"][k] < UNIT_VOCAB_SIZE
                    )
                    e_vis = sum(
                        float(unit_spec(UNIT_IDS[r["enemy_idx"][k]]).value_k)
                        for k in range(len(r["enemy_idx"]))
                        if r["enemy_mask"][k] > 0.5 and 0 <= r["enemy_idx"][k] < UNIT_VOCAB_SIZE
                    )
                    local_scale = max(a_vis + e_vis, 0.50)

                    rew = float(
                        np.clip(
                            cfg.reward_scale
                            * (
                                cfg.team_reward_weight * (e_loss - a_loss) / local_scale
                                - cfg.self_loss_weight * self_loss_frac
                            ),
                            -1.0,
                            1.0,
                        )
                    )

                    all_rows.append(r)
                    duel_ids.append(d_idx)
                    rewards.append(rew)
                    next_indices.append(nxt_global)
                    dones.append(done_f)
                    gamma_steps.append(g_step)
                    seq_rewards.append(rew)
                    seq_gammas.append(g_step)
                    seq_dones.append(done_f)

                # Compute exact n-step truncated pure-physics returns (stopping at terminal/gap).
                seq_len = len(seq_rewards)
                for j in range(seq_len):
                    r_acc = 0.0
                    g_acc_n = 1.0
                    cur_done = 0.0
                    end_j = j
                    for step in range(n_k):
                        idx_s = j + step
                        r_acc += g_acc_n * seq_rewards[idx_s]
                        if seq_dones[idx_s] > 0.5 or idx_s + 1 >= seq_len:
                            cur_done = 1.0
                            g_acc_n = 0.0
                            end_j = idx_s
                            break
                        g_acc_n *= seq_gammas[idx_s]
                        end_j = idx_s + 1
                    n_step_returns.append(float(np.clip(r_acc, -2.0, 2.0)))
                    n_step_next_indices.append(base_idx + end_j)
                    n_step_dones.append(cur_done)
                    n_step_gammas.append(g_acc_n)

                # Back-propagate realized discounted MC return G_t for critic correlation audits.
                g_acc = 0.0
                seq_mc = [0.0] * len(seq_rewards)
                for j in range(len(seq_rewards) - 1, -1, -1):
                    if seq_dones[j] > 0.5:
                        g_acc = seq_rewards[j]
                    else:
                        g_acc = seq_rewards[j] + seq_gammas[j] * g_acc
                    seq_mc[j] = float(np.clip(g_acc, -1.0, 1.0))
                mc_returns.extend(seq_mc)

    n = len(all_rows)
    if n == 0:
        raise ValueError("No valid live transition rows discovered in rollout_dirs")

    emitted_arr = np.asarray(
        [1.0 if (r["chosen_action"] == 0 or r["emitted"]) else 0.0 for r in all_rows],
        dtype=np.float32,
    )
    rew_arr = np.asarray(rewards, dtype=np.float32)
    mc_arr = np.asarray(mc_returns, dtype=np.float32)
    done_arr = np.asarray(dones, dtype=np.float32)

    af_stacked = stack_padded_feature_rows(all_rows, "actor_feats")
    ef_stacked = stack_padded_feature_rows(all_rows, "enemy_feats")
    em_stacked = np.asarray([r["enemy_mask"] for r in all_rows], dtype=np.float32)
    race_arr = np.asarray([r["race_idx"] for r in all_rows], dtype=np.int64)

    tensors = {
        "race_idx": torch.from_numpy(race_arr),
        "actor_kind_idx": torch.tensor([r["actor_idx"] for r in all_rows], dtype=torch.int64),
        "prev_orders": torch.tensor([r["prev_orders"] for r in all_rows], dtype=torch.int64),
        "actor_feats": torch.from_numpy(af_stacked),
        "enemy_kind_idx": torch.tensor([r["enemy_idx"] for r in all_rows], dtype=torch.int64),
        "enemy_mask": torch.from_numpy(em_stacked),
        "enemy_feats": torch.from_numpy(ef_stacked),
        "ally_kind_idx": torch.tensor([r["ally_idx"] for r in all_rows], dtype=torch.int64),
        "ally_mask": torch.tensor([r["ally_mask"] for r in all_rows], dtype=torch.float32),
        "ally_feats": torch.from_numpy(
            np.stack([r["ally_feats"] for r in all_rows], axis=0).astype(np.float32)
        ),
        "action_label": torch.tensor([r["chosen_action"] for r in all_rows], dtype=torch.int64),
        "move_target": torch.tensor([r["move_target"] for r in all_rows], dtype=torch.float32),
        "move_mask": torch.tensor([r["move_mask"] for r in all_rows], dtype=torch.float32),
        "target_slot": torch.tensor([r["target_slot"] for r in all_rows], dtype=torch.int64),
        "ability_label": torch.tensor([r["ability_idx"] for r in all_rows], dtype=torch.int64),
        "awr_eligible": torch.from_numpy(emitted_arr),
        "duel_id": torch.tensor(duel_ids, dtype=torch.int64),
        "reward": torch.from_numpy(rew_arr),
        "next_idx": torch.tensor(next_indices, dtype=torch.int64),
        "done": torch.from_numpy(done_arr),
        "gamma_step": torch.tensor(gamma_steps, dtype=torch.float32),
        "n_step_return": torch.tensor(n_step_returns, dtype=torch.float32),
        "n_step_next_idx": torch.tensor(n_step_next_indices, dtype=torch.int64),
        "n_step_done": torch.tensor(n_step_dones, dtype=torch.float32),
        "n_step_gamma": torch.tensor(n_step_gammas, dtype=torch.float32),
        "mc_return": torch.from_numpy(mc_arr),
    }

    synth_origins = sorted(o for o in unique_origins if o.startswith("synthetic:"))
    train_origins = sorted(o for o in unique_origins if not o.startswith("synthetic:"))
    hazard_any_frac = (
        round(float(((af_stacked[:, 42] > 0.5) | (af_stacked[:, 46] > 1e-4)).mean()), 5)
        if af_stacked.shape[-1] >= ACTOR_FEAT_DIM_V4
        else 0.0
    )
    in_hazard_frac = (
        round(float((af_stacked[:, 42] > 0.5).mean()), 5)
        if af_stacked.shape[-1] >= ACTOR_FEAT_DIM_V4
        else 0.0
    )
    slot16_frac = (
        round(float(((ef_stacked[:, :, 16] > 1e-4) & (em_stacked > 0.5)).any(axis=1).mean()), 5)
        if ef_stacked.shape[-1] >= 18
        else 0.0
    )
    slot17_frac = (
        round(float(((ef_stacked[:, :, 17] > 0.5) & (em_stacked > 0.5)).any(axis=1).mean()), 5)
        if ef_stacked.shape[-1] >= 18
        else 0.0
    )

    summary = {
        "leakage_audit": {
            **split_meta,
            "duels_loaded": len(duels),
            "unique_train_origins": len(train_origins),
            "unique_synthetic_origins": len(synth_origins),
            "unique_scenarios": len(unique_scenarios),
            "arms": sorted(unique_arms),
            "validation_origins_used": 0,
            "test_origins_used": 0,
            "reserved_origins_used": 0,
            "hsc28_origins_used": 0,
        },
        "feature_dims": {
            "actor_feat_dim": int(af_stacked.shape[-1]),
            "enemy_feat_dim": int(ef_stacked.shape[-1]),
            "hazard_any_frac": hazard_any_frac,
            "in_hazard_frac": in_hazard_frac,
            "slot16_focus_active_frac": slot16_frac,
            "slot17_aoe_marked_frac": slot17_frac,
        },
        "rows_by_race": {
            "T": int((race_arr == 0).sum()),
            "P": int((race_arr == 1).sum()),
            "Z": int((race_arr == 2).sum()),
        },
        "parse_stats": dict(parse_totals),
        "rows_total": n,
        "rows_awr_eligible": int((emitted_arr > 0.5).sum()),
        "terminal_frac": round(float(done_arr.mean()), 5),
        "reward_stats": {
            "mean": round(float(rew_arr.mean()), 5),
            "std": round(float(rew_arr.std()), 5),
            "nonzero_frac": round(float((np.abs(rew_arr) > 1e-6).mean()), 5),
            "p05": round(float(np.percentile(rew_arr, 5)), 5),
            "p95": round(float(np.percentile(rew_arr, 95)), 5),
        },
        "mc_return_stats": {
            "mean": round(float(mc_arr.mean()), 5),
            "std": round(float(mc_arr.std()), 5),
            "p10": round(float(np.percentile(mc_arr, 10)), 5),
            "p50": round(float(np.percentile(mc_arr, 50)), 5),
            "p90": round(float(np.percentile(mc_arr, 90)), 5),
        },
    }
    return tensors, summary


def save_transitions_cache(
    cache_path: Path,
    tensors: dict[str, torch.Tensor],
    summary: dict[str, Any],
) -> None:
    cache_path.parent.mkdir(parents=True, exist_ok=True)
    np.savez_compressed(cache_path, **{k: v.cpu().numpy() for k, v in tensors.items()})
    cache_path.with_suffix(".summary.json").write_text(
        json.dumps(summary, indent=2, allow_nan=False) + "\n"
    )


def load_transitions_cache(cache_path: Path) -> tuple[dict[str, torch.Tensor], dict[str, Any]]:
    summary = json.loads(cache_path.with_suffix(".summary.json").read_bytes())
    audit = summary.get("leakage_audit") or {}
    if (
        audit.get("validation_origins_used") != 0
        or audit.get("test_origins_used") != 0
        or audit.get("reserved_origins_used") != 0
        or int(audit.get("hsc28_origins_used") or 0) != 0
    ):
        raise ValueError(f"Refusing transitions cache with invalid leakage_audit: {audit}")
    raw = np.load(cache_path, allow_pickle=False)
    tensors = {k: torch.from_numpy(raw[k]) for k in raw.files}
    return tensors, summary


def _subsample_whole_duels(
    tensors: dict[str, torch.Tensor],
    max_rows: int,
    *,
    seed: int = 2026,
) -> dict[str, torch.Tensor]:
    """Deterministically subsample whole duels while remapping Bellman next_idx pointers cleanly."""
    n = len(tensors["action_label"])
    if max_rows <= 0 or n <= max_rows:
        return tensors
    duel_np = tensors["duel_id"].numpy()
    uniq_duels = np.unique(duel_np)
    rng = np.random.default_rng(seed)
    perm_duels = rng.permutation(uniq_duels)
    duel_to_idx: dict[int, np.ndarray] = {}
    for d_id in uniq_duels:
        duel_to_idx[int(d_id)] = np.flatnonzero(duel_np == d_id)

    chosen_chunks: list[np.ndarray] = []
    total = 0
    for d_id in perm_duels:
        idx = duel_to_idx[int(d_id)]
        if total > 0 and total + len(idx) > max_rows:
            continue
        chosen_chunks.append(idx)
        total += len(idx)
        if total >= max_rows:
            break
    if not chosen_chunks:
        chosen_chunks.append(duel_to_idx[int(perm_duels[0])])
    keep_idx = np.sort(np.concatenate(chosen_chunks))
    old_to_new = np.full(n, -1, dtype=np.int64)
    old_to_new[keep_idx] = np.arange(len(keep_idx), dtype=np.int64)
    keep_t = torch.from_numpy(keep_idx)

    out: dict[str, torch.Tensor] = {}
    for k, v in tensors.items():
        if k in ("next_idx", "n_step_next_idx"):
            old_ptrs = v[keep_t].numpy()
            mapped = old_to_new[old_ptrs]
            # Fallback to self only if a malformed pointer crossed a duel (should never happen).
            fallback = np.arange(len(keep_idx), dtype=np.int64)
            mapped = np.where(mapped >= 0, mapped, fallback)
            out[k] = torch.from_numpy(mapped)
        else:
            out[k] = v[keep_t]
    return out


def _slice_transitions_by_duels(
    tensors: dict[str, torch.Tensor], keep_duel_ids: np.ndarray | list[int]
) -> dict[str, torch.Tensor]:
    """Slice transition dict to an exact set of whole duels while remapping Bellman pointers."""
    n = len(tensors["action_label"])
    duel_np = tensors["duel_id"].numpy()
    keep_idx = np.flatnonzero(np.isin(duel_np, keep_duel_ids))
    old_to_new = np.full(n, -1, dtype=np.int64)
    old_to_new[keep_idx] = np.arange(len(keep_idx), dtype=np.int64)
    keep_t = torch.from_numpy(keep_idx)
    out: dict[str, torch.Tensor] = {}
    for k, v in tensors.items():
        if k in ("next_idx", "n_step_next_idx"):
            old_ptrs = v[keep_t].numpy()
            mapped = old_to_new[old_ptrs]
            fallback = np.arange(len(keep_idx), dtype=np.int64)
            mapped = np.where(mapped >= 0, mapped, fallback)
            out[k] = torch.from_numpy(mapped)
        else:
            out[k] = v[keep_t]
    return out


def _sanitize_paths_for_json(obj: Any) -> Any:
    """Replace any absolute /home/... filesystem paths in exported report dicts with <runtime>/..."""
    if isinstance(obj, dict):
        return {k: _sanitize_paths_for_json(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [_sanitize_paths_for_json(v) for v in obj]
    if isinstance(obj, str) and "/home/" in obj:
        return f"<runtime>/{Path(obj).name}"
    return obj


def _pad_last_dim(t: torch.Tensor, target_dim: int) -> torch.Tensor:
    cur = int(t.shape[-1])
    if cur == target_dim:
        return t
    if cur > target_dim:
        raise ValueError(f"Cannot shrink feature dim from {cur} to {target_dim}")
    pad_shape = (*t.shape[:-1], target_dim - cur)
    return torch.cat([t, torch.zeros(pad_shape, dtype=t.dtype)], dim=-1)


def merge_transitions_caches(
    primary_path: Path,
    extra_paths: list[Path],
    *,
    extra_max_rows: int | list[int] = 0,
    holdout_primary_frac: float = 0.0,
    seed: int = 2026,
) -> tuple[dict[str, torch.Tensor], dict[str, Any]]:
    """Merge verified train-only transition caches with feature zero-padding and disjoint IDs."""
    prim_t, prim_sum = load_transitions_cache(primary_path)
    heldout_duels_count = 0
    if holdout_primary_frac > 0.0:
        duel_np_p = prim_t["duel_id"].numpy()
        uniq_p = np.unique(duel_np_p)
        if len(uniq_p) >= 4:
            rng_p = np.random.default_rng(seed)
            perm_p = rng_p.permutation(uniq_p)
            n_hold = max(1, round(float(holdout_primary_frac) * len(uniq_p)))
            train_duels = perm_p[n_hold:]
            heldout_duels_count = n_hold
            prim_t = _slice_transitions_by_duels(prim_t, train_duels)
            prim_sum = copy.deepcopy(prim_sum)
            prim_sum.setdefault("leakage_audit", {})["heldout_primary_duels"] = heldout_duels_count
            prim_sum["rows_total"] = len(prim_t["action_label"])
    if not extra_paths:
        return prim_t, prim_sum

    if isinstance(extra_max_rows, int):
        caps = [extra_max_rows] * len(extra_paths)
    else:
        if len(extra_max_rows) != len(extra_paths):
            raise ValueError(
                f"extra_max_rows length ({len(extra_max_rows)}) must match extra_paths ({len(extra_paths)})"
            )
        caps = [int(c) for c in extra_max_rows]

    parts_t: list[dict[str, torch.Tensor]] = [prim_t]
    parts_meta: list[dict[str, Any]] = [
        {"name": primary_path.name, "rows": len(prim_t["action_label"]), "role": "primary"}
    ]
    all_arms = set((prim_sum.get("leakage_audit") or {}).get("arms") or [])
    total_duels = int((prim_sum.get("leakage_audit") or {}).get("duels_loaded") or 0)

    for i, (ep, cap_i) in enumerate(zip(extra_paths, caps, strict=True)):
        ext_t, ext_sum = load_transitions_cache(ep)
        ext_t = _subsample_whole_duels(ext_t, cap_i, seed=seed + 31 * (i + 1))
        parts_t.append(ext_t)
        parts_meta.append(
            {"name": ep.name, "rows": len(ext_t["action_label"]), "role": "extra"}
        )
        all_arms.update((ext_sum.get("leakage_audit") or {}).get("arms") or [])
        total_duels += len(np.unique(ext_t["duel_id"].numpy()))

    max_af_dim = max(int(p["actor_feats"].shape[-1]) for p in parts_t)
    max_ef_dim = max(int(p["enemy_feats"].shape[-1]) for p in parts_t)
    common_keys = [k for k in prim_t if all(k in p for p in parts_t)]

    cat_lists: dict[str, list[torch.Tensor]] = {k: [] for k in common_keys}
    row_offset = 0
    duel_offset = 0
    for p in parts_t:
        n_p = len(p["action_label"])
        for k in common_keys:
            v = p[k]
            if k == "actor_feats":
                v = _pad_last_dim(v, max_af_dim)
            elif k == "enemy_feats":
                v = _pad_last_dim(v, max_ef_dim)
            elif k in ("next_idx", "n_step_next_idx"):
                v = v + row_offset
            elif k == "duel_id":
                v = v + duel_offset
            cat_lists[k].append(v)
        row_offset += n_p
        duel_offset += int(p["duel_id"].max().item()) + 1 if n_p > 0 else 1

    merged = {k: torch.cat(vs, dim=0) for k, vs in cat_lists.items()}
    af_np = merged["actor_feats"].numpy()
    ef_np = merged["enemy_feats"].numpy()
    em_np = merged["enemy_mask"].numpy()
    race_np = merged["race_idx"].numpy()
    rew_np = merged["reward"].numpy()
    mc_np = merged["mc_return"].numpy()
    elig_np = merged["awr_eligible"].numpy()
    done_np = merged["done"].numpy()

    haz_any = (
        round(float(((af_np[:, 42] > 0.5) | (af_np[:, 46] > 1e-4)).mean()), 5)
        if af_np.shape[-1] >= ACTOR_FEAT_DIM_V4
        else 0.0
    )
    in_haz = (
        round(float((af_np[:, 42] > 0.5).mean()), 5)
        if af_np.shape[-1] >= ACTOR_FEAT_DIM_V4
        else 0.0
    )
    s16 = (
        round(float(((ef_np[:, :, 16] > 1e-4) & (em_np > 0.5)).any(axis=1).mean()), 5)
        if ef_np.shape[-1] >= 18
        else 0.0
    )
    s17 = (
        round(float(((ef_np[:, :, 17] > 0.5) & (em_np > 0.5)).any(axis=1).mean()), 5)
        if ef_np.shape[-1] >= 18
        else 0.0
    )

    merged_audit = dict(prim_sum.get("leakage_audit") or {})
    merged_audit.update(
        {
            "duels_loaded": total_duels,
            "arms": sorted(all_arms),
            "validation_origins_used": 0,
            "test_origins_used": 0,
            "reserved_origins_used": 0,
            "hsc28_origins_used": 0,
        }
    )
    merged_sum = {
        "leakage_audit": merged_audit,
        "merged_caches": parts_meta,
        "feature_dims": {
            "actor_feat_dim": int(af_np.shape[-1]),
            "enemy_feat_dim": int(ef_np.shape[-1]),
            "hazard_any_frac": haz_any,
            "in_hazard_frac": in_haz,
            "slot16_focus_active_frac": s16,
            "slot17_aoe_marked_frac": s17,
        },
        "rows_by_race": {
            "T": int((race_np == 0).sum()),
            "P": int((race_np == 1).sum()),
            "Z": int((race_np == 2).sum()),
        },
        "rows_total": len(race_np),
        "rows_awr_eligible": int((elig_np > 0.5).sum()),
        "terminal_frac": round(float(done_np.mean()), 5),
        "reward_stats": {
            "mean": round(float(rew_np.mean()), 5),
            "std": round(float(rew_np.std()), 5),
            "nonzero_frac": round(float((np.abs(rew_np) > 1e-6).mean()), 5),
            "p05": round(float(np.percentile(rew_np, 5)), 5),
            "p95": round(float(np.percentile(rew_np, 95)), 5),
        },
        "mc_return_stats": {
            "mean": round(float(mc_np.mean()), 5),
            "std": round(float(mc_np.std()), 5),
            "p10": round(float(np.percentile(mc_np, 10)), 5),
            "p50": round(float(np.percentile(mc_np, 50)), 5),
            "p90": round(float(np.percentile(mc_np, 90)), 5),
        },
    }
    return merged, merged_sum


def train_iql_hl_gauss_critic(
    live_h2: torch.Tensor,
    live_act_logits: torch.Tensor,
    live_trans: dict[str, torch.Tensor],
    *,
    off_h2: torch.Tensor | None = None,
    off_race: torch.Tensor | None = None,
    off_act: torch.Tensor | None = None,
    off_ret: torch.Tensor | None = None,
    off_valid: torch.Tensor | None = None,
    cfg: IQLConfig,
    device: torch.device,
) -> tuple[DistributionalRaceQNet, DistributionalRaceQNet, ScalarRaceVNet, dict[str, Any]]:
    """Train twin 51-bin HL-Gauss Q-critics and expectile V(s) on frozen h2 embeddings."""
    torch.manual_seed(cfg.seed)
    np.random.seed(cfg.seed)

    t_hid = cfg.teacher_hidden_dim if cfg.teacher_hidden_dim > 0 else cfg.hidden_dim
    t_mid = cfg.teacher_loop_mid_dim if cfg.teacher_loop_mid_dim > 0 else cfg.loop_mid_dim
    in_dim = int(live_h2.shape[-1])
    q1 = DistributionalRaceQNet(
        t_hid,
        cfg.n_bins,
        in_dim=in_dim,
        loop_steps=cfg.loop_steps,
        loop_mid_dim=t_mid,
        use_step_emb=cfg.use_step_emb,
    ).to(device)
    q2 = DistributionalRaceQNet(
        t_hid,
        cfg.n_bins,
        in_dim=in_dim,
        loop_steps=cfg.loop_steps,
        loop_mid_dim=t_mid,
        use_step_emb=cfg.use_step_emb,
    ).to(device)
    q1_tgt = copy.deepcopy(q1).to(device).eval()
    q2_tgt = copy.deepcopy(q2).to(device).eval()
    for p in q1_tgt.parameters():
        p.requires_grad_(False)
    for p in q2_tgt.parameters():
        p.requires_grad_(False)
    v_net = ScalarRaceVNet(
        t_hid,
        in_dim=in_dim,
        loop_steps=cfg.loop_steps,
        loop_mid_dim=t_mid,
        use_step_emb=cfg.use_step_emb,
    ).to(device)

    centers = hl_gauss_centers(
        v_min=cfg.v_min, v_max=cfg.v_max, n_bins=cfg.n_bins, device=device
    )

    # Split live duels 85/15 (strictly within canonical train) for held-out critic diagnostics.
    duel_np = live_trans["duel_id"].numpy()
    uniq_duels = np.unique(duel_np)
    rng = np.random.default_rng(cfg.seed)
    perm_duels = rng.permutation(uniq_duels)
    n_val_d = max(1, round(0.15 * len(uniq_duels))) if len(uniq_duels) >= 4 else 0
    val_duel_set = set(perm_duels[:n_val_d].tolist())
    val_mask = np.isin(duel_np, list(val_duel_set)) if n_val_d > 0 else np.zeros(len(duel_np), dtype=bool)
    tr_idx_np = np.flatnonzero(~val_mask)
    va_idx_np = np.flatnonzero(val_mask) if val_mask.any() else tr_idx_np[: min(4096, len(tr_idx_np))]

    h2_dev = live_h2.to(device)
    race_dev = live_trans["race_idx"].to(device)
    act_dev = live_trans["action_label"].to(device)
    rew_dev = live_trans.get("n_step_return", live_trans["reward"]).to(device)
    nxt_dev = live_trans.get("n_step_next_idx", live_trans["next_idx"]).to(device)
    done_dev = live_trans.get("n_step_done", live_trans["done"]).to(device)
    gam_dev = live_trans.get("n_step_gamma", live_trans["gamma_step"]).to(device)
    mc_dev = live_trans["mc_return"].to(device)
    pi_dev = F.softmax(live_act_logits.to(device), dim=-1)
    tr_idx = torch.from_numpy(tr_idx_np).to(device)
    va_idx = torch.from_numpy(va_idx_np).to(device)

    has_off = (
        off_h2 is not None
        and off_race is not None
        and off_act is not None
        and off_ret is not None
        and off_valid is not None
        and bool((off_valid > 0.0).any().item())
    )
    if has_off:
        assert off_h2 is not None and off_race is not None and off_act is not None
        assert off_ret is not None and off_valid is not None
        valid_sel = torch.nonzero(off_valid > 0.0, as_tuple=False).squeeze(-1)
        off_h2_d = off_h2[valid_sel].to(device)
        off_race_d = off_race[valid_sel].to(device)
        off_act_d = off_act[valid_sel].to(device)
        off_ret_d = off_ret[valid_sel].to(device)
        off_w_d = off_valid[valid_sel].to(device)
        n_off = len(off_act_d)
    else:
        off_h2_d = off_race_d = off_act_d = off_ret_d = off_w_d = None
        n_off = 0

    q_opt = torch.optim.AdamW(
        list(q1.parameters()) + list(q2.parameters()),
        lr=cfg.critic_lr,
        weight_decay=cfg.critic_weight_decay,
    )
    v_opt = torch.optim.AdamW(
        v_net.parameters(), lr=cfg.critic_lr, weight_decay=cfg.critic_weight_decay
    )
    q_sched = torch.optim.lr_scheduler.CosineAnnealingLR(
        q_opt, T_max=max(1, cfg.critic_epochs), eta_min=cfg.critic_lr * 0.1
    )
    v_sched = torch.optim.lr_scheduler.CosineAnnealingLR(
        v_opt, T_max=max(1, cfg.critic_epochs), eta_min=cfg.critic_lr * 0.1
    )

    n_tr = len(tr_idx)
    bs = min(cfg.critic_batch_size, max(32, n_tr))
    off_bs = min(cfg.critic_batch_size, max(32, n_off)) if has_off else 0
    off_perm = torch.randperm(n_off, device=device) if has_off else None
    off_cur = 0
    curve: list[dict[str, float]] = []

    def _expected_q(q_logits: torch.Tensor) -> torch.Tensor:
        return (F.softmax(q_logits, dim=-1) * centers.view(1, 1, -1)).sum(dim=-1)

    n_ds = cfg.loop_steps if t_mid > 0 else 1
    step_weights = [float(k + 1) / float(n_ds * (n_ds + 1) / 2) for k in range(n_ds)]

    for ep in range(1, cfg.critic_epochs + 1):
        q1.train()
        q2.train()
        v_net.train()
        perm = tr_idx[torch.randperm(n_tr, device=device)]
        acc = defaultdict(float)
        steps = 0

        for b_idx in perm.split(bs):
            b_h2 = h2_dev[b_idx]
            b_r = race_dev[b_idx]
            b_a = act_dev[b_idx]
            b_rew = rew_dev[b_idx]
            b_nxt = nxt_dev[b_idx]
            b_done = done_dev[b_idx]
            b_gam = gam_dev[b_idx]
            b_pi = pi_dev[b_idx]
            ar = torch.arange(len(b_idx), device=device)

            # 1. V expectile update against twin target Q_min(s, a) (deep-supervised across loop steps)
            with torch.no_grad():
                qt1 = _expected_q(q1_tgt(b_h2, b_r))[ar, b_a]
                qt2 = _expected_q(q2_tgt(b_h2, b_r))[ar, b_a]
                q_targ_live = torch.minimum(qt1, qt2)
            v_outs = v_net.forward_steps(b_h2, b_r)
            v_pred_live = v_outs[-1]
            loss_v = sum(
                wk * expectile_loss(q_targ_live - vp, tau=cfg.expectile_tau)
                for wk, vp in zip(step_weights, v_outs)
            )

            # 2. Twin HL-Gauss Q update targeting r_t + gamma * (1 - done) * V(s_{t+1})
            with torch.no_grad():
                v_next = v_net(h2_dev[b_nxt], b_r).clamp(cfg.v_min, cfg.v_max)
                y_live = (b_rew + b_gam * (1.0 - b_done) * v_next).clamp(cfg.v_min, cfg.v_max)
                p_live = hl_gauss_probs(
                    y_live,
                    v_min=cfg.v_min,
                    v_max=cfg.v_max,
                    n_bins=cfg.n_bins,
                    sigma_ratio=cfg.hl_sigma_ratio,
                )

            q1_outs = q1.forward_steps(b_h2, b_r)
            q2_outs = q2.forward_steps(b_h2, b_r)
            loss_q = b_h2.new_zeros(())
            ood_m = (b_pi < cfg.cql_ood_prob_thresh) if cfg.cql_ood_alpha > 0.0 else None
            if ood_m is not None and cfg.cql_ood_exclude_cast:
                ood_m = ood_m.clone()
                ood_m[:, 11:14] = False
            v_floor = (
                (v_pred_live.detach() - cfg.cql_ood_margin).clamp(cfg.v_min, cfg.v_max).unsqueeze(-1)
                if ood_m is not None
                else None
            )
            for wk, q1_all, q2_all in zip(step_weights, q1_outs, q2_outs):
                lq_step = (
                    -(p_live * F.log_softmax(q1_all[ar, b_a], dim=-1)).sum(dim=-1).mean()
                    - (p_live * F.log_softmax(q2_all[ar, b_a], dim=-1)).sum(dim=-1).mean()
                )
                if ood_m is not None and ood_m.any():
                    assert v_floor is not None
                    lq_step = lq_step + cfg.cql_ood_alpha * (
                        F.relu(_expected_q(q1_all) - v_floor).square()[ood_m].mean()
                        + F.relu(_expected_q(q2_all) - v_floor).square()[ood_m].mean()
                    )
                loss_q = loss_q + wk * lq_step

            # 3. 50/50 Offline Pro MC regularizer (strictly train split)
            if has_off and cfg.offline_critic_weight > 0.0:
                assert off_perm is not None and off_h2_d is not None and off_race_d is not None
                assert off_act_d is not None and off_ret_d is not None and off_w_d is not None
                if off_cur + off_bs > n_off:
                    off_perm = torch.randperm(n_off, device=device)
                    off_cur = 0
                ob = off_perm[off_cur : off_cur + off_bs]
                off_cur += off_bs

                oh2 = off_h2_d[ob]
                orace = off_race_d[ob]
                oact = off_act_d[ob]
                oret = off_ret_d[ob]
                ow = off_w_d[ob]
                ow_s = ow.sum().clamp_min(1e-6)
                oar = torch.arange(len(ob), device=device)

                with torch.no_grad():
                    oqt = torch.minimum(
                        _expected_q(q1_tgt(oh2, orace))[oar, oact],
                        _expected_q(q2_tgt(oh2, orace))[oar, oact],
                    )
                    p_off = hl_gauss_probs(
                        oret,
                        v_min=cfg.v_min,
                        v_max=cfg.v_max,
                        n_bins=cfg.n_bins,
                        sigma_ratio=cfg.hl_sigma_ratio,
                    )
                ov_outs = v_net.forward_steps(oh2, orace)
                loss_v_off = sum(
                    wk
                    * (
                        (
                            torch.where(oqt - ovp < 0.0, 1.0 - cfg.expectile_tau, cfg.expectile_tau)
                            * (oqt - ovp).square()
                            * ow
                        ).sum()
                        / ow_s
                    )
                    for wk, ovp in zip(step_weights, ov_outs)
                )

                oq1_outs = q1.forward_steps(oh2, orace)
                oq2_outs = q2.forward_steps(oh2, orace)
                loss_q_off = sum(
                    wk
                    * (
                        (-(p_off * F.log_softmax(oq1[oar, oact], dim=-1)).sum(dim=-1) * ow).sum()
                        / ow_s
                        - ((p_off * F.log_softmax(oq2[oar, oact], dim=-1)).sum(dim=-1) * ow).sum()
                        / ow_s
                    )
                    for wk, oq1, oq2 in zip(step_weights, oq1_outs, oq2_outs)
                )
                loss_v = loss_v + cfg.offline_critic_weight * loss_v_off
                loss_q = loss_q + cfg.offline_critic_weight * loss_q_off

            if torch.isfinite(loss_v):
                v_opt.zero_grad(set_to_none=True)
                loss_v.backward()
                v_gn = torch.nn.utils.clip_grad_norm_(v_net.parameters(), 2.0)
                if torch.isfinite(v_gn):
                    v_opt.step()

            if torch.isfinite(loss_q):
                q_opt.zero_grad(set_to_none=True)
                loss_q.backward()
                q_gn = torch.nn.utils.clip_grad_norm_(
                    list(q1.parameters()) + list(q2.parameters()), 2.0
                )
                if torch.isfinite(q_gn):
                    q_opt.step()
                    # Polyak update target critics
                    with torch.no_grad():
                        for p, pt in zip(q1.parameters(), q1_tgt.parameters()):
                            pt.data.lerp_(p.data, cfg.polyak)
                        for p, pt in zip(q2.parameters(), q2_tgt.parameters()):
                            pt.data.lerp_(p.data, cfg.polyak)

            acc["loss_q"] += float(loss_q.detach())
            acc["loss_v"] += float(loss_v.detach())
            steps += 1

        q_sched.step()
        v_sched.step()
        if ep in (1, 5, 10, 15, 20, cfg.critic_epochs):
            curve.append(
                {
                    "epoch": ep,
                    "loss_q": round(acc["loss_q"] / max(1, steps), 5),
                    "loss_v": round(acc["loss_v"] / max(1, steps), 5),
                }
            )

    # Evaluate held-out live duel Bellman error & realized MC return correlation.
    q1.eval()
    q2.eval()
    v_net.eval()
    with torch.no_grad():
        vh2 = h2_dev[va_idx]
        vr = race_dev[va_idx]
        va = act_dev[va_idx]
        vrew = rew_dev[va_idx]
        vnxt = nxt_dev[va_idx]
        vdone = done_dev[va_idx]
        vgam = gam_dev[va_idx]
        vmc = mc_dev[va_idx]
        var = torch.arange(len(va_idx), device=device)

        q_min_all = torch.minimum(_expected_q(q1(vh2, vr)), _expected_q(q2(vh2, vr)))
        q_taken = q_min_all[var, va]
        v_pred = v_net(vh2, vr)
        v_nxt = v_net(h2_dev[vnxt], vr).clamp(cfg.v_min, cfg.v_max)
        td_target = (vrew + vgam * (1.0 - vdone) * v_nxt).clamp(cfg.v_min, cfg.v_max)
        td_rmse = float(torch.sqrt((q_taken - td_target).square().mean()).item())
        mc_rmse_q = float(torch.sqrt((q_taken - vmc).square().mean()).item())
        mc_rmse_v = float(torch.sqrt((v_pred - vmc).square().mean()).item())

        def _corr(a: torch.Tensor, b: torch.Tensor) -> float:
            an = a.cpu().numpy().astype(np.float64)
            bn = b.cpu().numpy().astype(np.float64)
            if an.std() < 1e-8 or bn.std() < 1e-8:
                return 0.0
            return round(float(np.corrcoef(an, bn)[0, 1]), 5)

        adv_val = (q_taken - v_pred).cpu().numpy()
        v_pi = pi_dev[va_idx]
        sup_m = v_pi >= cfg.rerank_min_pro_prob
        sup_m[:, 0] = False
        adv_all = (q_min_all - v_pred.unsqueeze(-1)).cpu()
        sup_m_cpu = sup_m.cpu()
        multi_idx = torch.nonzero(sup_m_cpu.sum(dim=-1) >= 2, as_tuple=False).squeeze(-1)
        if len(multi_idx) > 0:
            sample_idx = multi_idx[:8192].tolist()
            spreads = [
                float(adv_all[i][sup_m_cpu[i]].max() - adv_all[i][sup_m_cpu[i]].min())
                for i in sample_idx
            ]
            val_sup_spread_med = float(np.median(spreads))
            val_sup_spread_p90 = float(np.percentile(spreads, 90))
        else:
            val_sup_spread_med = 0.0
            val_sup_spread_p90 = 0.0
        metrics = {
            "val_live_rows": len(va_idx),
            "n_step": int(cfg.n_step),
            "td_rmse": round(td_rmse, 5),
            "mc_rmse_q": round(mc_rmse_q, 5),
            "mc_rmse_v": round(mc_rmse_v, 5),
            "corr_q_mc_return": _corr(q_taken, vmc),
            "corr_v_mc_return": _corr(v_pred, vmc),
            "val_adv_mean": round(float(adv_val.mean()), 5),
            "val_adv_std": round(float(adv_val.std()), 5),
            "val_sup_adv_spread_med": round(val_sup_spread_med, 5),
            "val_sup_adv_spread_p90": round(val_sup_spread_p90, 5),
            "curve": curve,
        }
    return q1, q2, v_net, metrics


def distill_q_critic(
    q1: DistributionalRaceQNet,
    q2: DistributionalRaceQNet,
    v_net: ScalarRaceVNet,
    h2_sources: list[tuple[Any, ...]],
    cfg: IQLConfig,
    device: torch.device,
) -> tuple[ExportQCriticNet, dict[str, float]]:
    """Distill twin 51-bin HL-Gauss min(E[Q1], E[Q2]) + V into compact n_bins=1 ExportQCriticNet.

    Prioritizes supported actions (pi >= 0.01) and explicitly preserves Q(s, a) - V(s) advantage
    differences used by Rust test-time Q-reranking.
    """
    q1.eval()
    q2.eval()
    v_net.eval()
    centers = hl_gauss_centers(
        v_min=cfg.v_min, v_max=cfg.v_max, n_bins=cfg.n_bins, device=device
    )

    h2_list: list[torch.Tensor] = []
    r_list: list[torch.Tensor] = []
    qt_list: list[torch.Tensor] = []
    vt_list: list[torch.Tensor] = []
    w_list: list[torch.Tensor] = []
    sup_list: list[torch.Tensor] = []
    with torch.no_grad():
        for src in h2_sources:
            h2_src = src[0]
            r_src = src[1]
            logits_src = src[2] if len(src) >= 3 else None
            for start in range(0, len(r_src), 4096):
                sl = slice(start, min(len(r_src), start + 4096))
                bh = h2_src[sl].to(device)
                br = r_src[sl].to(device)
                eq1 = (F.softmax(q1(bh, br), dim=-1) * centers.view(1, 1, -1)).sum(dim=-1)
                eq2 = (F.softmax(q2(bh, br), dim=-1) * centers.view(1, 1, -1)).sum(dim=-1)
                q_min = torch.minimum(eq1, eq2)
                vp = v_net(bh, br)
                if logits_src is not None:
                    probs = F.softmax(logits_src[sl].to(device), dim=-1)
                    bw = torch.where(
                        probs >= cfg.cql_ood_prob_thresh,
                        torch.ones_like(probs),
                        torch.full_like(probs, cfg.distill_unsupported_weight),
                    )
                    bsup = probs >= cfg.rerank_min_pro_prob
                else:
                    bw = torch.ones_like(q_min)
                    bsup = torch.ones_like(q_min, dtype=torch.bool)
                h2_list.append(bh.cpu())
                r_list.append(br.cpu())
                qt_list.append(q_min.cpu())
                vt_list.append(vp.cpu())
                w_list.append(bw.cpu())
                sup_list.append(bsup.cpu())

    all_h2 = torch.cat(h2_list, dim=0).to(device)
    all_r = torch.cat(r_list, dim=0).to(device)
    all_qt = torch.cat(qt_list, dim=0).to(device)
    all_vt = torch.cat(vt_list, dim=0).to(device)
    all_w = torch.cat(w_list, dim=0).to(device)
    all_sup = torch.cat(sup_list, dim=0).to(device)

    torch.manual_seed(cfg.seed + 17)
    exp_net = ExportQCriticNet(
        hidden_dim=cfg.hidden_dim,
        n_bins=1,
        v_min=cfg.v_min,
        v_max=cfg.v_max,
        loop_steps=cfg.loop_steps,
        loop_mid_dim=cfg.loop_mid_dim,
        use_step_emb=cfg.use_step_emb,
    ).to(device)
    opt = torch.optim.AdamW(exp_net.parameters(), lr=cfg.distill_lr, weight_decay=1e-5)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(
        opt, T_max=max(1, cfg.distill_epochs), eta_min=cfg.distill_lr * 0.05
    )

    n = len(all_r)
    bs = min(cfg.distill_batch_size, max(32, n))
    for _ in range(cfg.distill_epochs):
        exp_net.train()
        perm = torch.randperm(n, device=device)
        for bi in perm.split(bs):
            qp, vp = exp_net(all_h2[bi], all_r[bi])
            qt = all_qt[bi]
            vt = all_vt[bi]
            bw = all_w[bi]
            bw_s = bw.sum().clamp_min(1.0)
            q_loss = ((qp - qt).square() * bw).sum() / bw_s
            v_loss = F.mse_loss(vp, vt)
            adv_p = qp - vp.unsqueeze(-1)
            adv_t = qt - vt.unsqueeze(-1)
            adv_loss = ((adv_p - adv_t).square() * bw).sum() / bw_s
            loss = q_loss + 2.0 * v_loss + cfg.distill_adv_weight * adv_loss
            opt.zero_grad(set_to_none=True)
            loss.backward()
            opt.step()
        sched.step()

    exp_net.eval()
    with torch.no_grad():
        qp_all, vp_all = exp_net(all_h2, all_r)
        q_mse = float(F.mse_loss(qp_all, all_qt).item())
        v_mse = float(F.mse_loss(vp_all, all_vt).item())
        q_max_err = float((qp_all - all_qt).abs().max().item())
        v_max_err = float((vp_all - all_vt).abs().max().item())
        if all_sup.any():
            sup_q_mse = float((qp_all - all_qt).square()[all_sup].mean().item())
            sup_adv_err = ((qp_all - vp_all.unsqueeze(-1)) - (all_qt - all_vt.unsqueeze(-1)))
            sup_adv_mse = float(sup_adv_err.square()[all_sup].mean().item())
        else:
            sup_q_mse = q_mse
            sup_adv_mse = q_mse
    return exp_net, {
        "rows_distilled": n,
        "q_mse": round(q_mse, 7),
        "q_rmse": round(math.sqrt(q_mse), 5),
        "supported_q_mse": round(sup_q_mse, 7),
        "supported_q_rmse": round(math.sqrt(sup_q_mse), 5),
        "supported_adv_rmse": round(math.sqrt(sup_adv_mse), 5),
        "v_mse": round(v_mse, 7),
        "v_rmse": round(math.sqrt(v_mse), 5),
        "q_max_abs_err": round(q_max_err, 5),
        "v_max_abs_err": round(v_max_err, 5),
    }


@torch.no_grad()
def probe_q_critic_behavior(
    actor_net: ProCombatV2Net | ProCombatV3Net,
    q_net: ExportQCriticNet,
    live_data: dict[str, torch.Tensor],
    device: torch.device,
    max_rows: int = 8192,
    *,
    adaptive: bool = True,
    fixedpt_eps: float = DEFAULT_FIXEDPT_EPS,
    kl_thresh: float = DEFAULT_KL_THRESH,
    min_loops: int = DEFAULT_MIN_LOOPS,
) -> dict[str, Any]:
    """Stratified T/P/Z counterfactual checks on learned Q(s, a) for wounded, weapon-CD, and crushed states."""
    actor_net.eval()
    q_net.eval()
    n_total = len(live_data["race_idx"])
    if n_total == 0:
        return {}
    sl = _stratified_race_indices(live_data["race_idx"], max_rows)
    sub = {k: v[sl] for k, v in live_data.items() if isinstance(v, torch.Tensor) and len(v) == n_total}

    def _eval_q(af_mod: torch.Tensor) -> tuple[torch.Tensor, torch.Tensor]:
        d = dict(sub)
        d["actor_feats"] = af_mod
        h2, _ = extract_h2_backbone(
            actor_net,
            d,
            device,
            batch_size=2048,
            adaptive=adaptive,
            fixedpt_eps=fixedpt_eps,
            kl_thresh=kl_thresh,
            min_loops=min_loops,
        )
        qv, vv = q_net(h2.to(device), d["race_idx"].to(device))
        return qv.cpu(), vv.cpu()

    # 1. Wounded (hp=0.20) vs Healthy (hp=0.95) & weapon on CD (wready=0) vs ready (wready=1)
    af_hi = sub["actor_feats"].clone()
    af_hi[:, 37] = 1.0
    af_hi[:, 38] = 0.95
    af_hi[:, 40] = 1.0
    af_lo = af_hi.clone()
    af_lo[:, 38] = 0.20
    af_cd = af_hi.clone()
    af_cd[:, 40] = 0.0
    q_hi, v_hi = _eval_q(af_hi)
    q_lo, v_lo = _eval_q(af_lo)
    q_cd, _ = _eval_q(af_cd)

    atk_hi = q_hi[:, 1:4].mean(dim=-1)
    ret_hi = q_hi[:, 5:7].mean(dim=-1)
    kite_hi = q_hi[:, 5:9].mean(dim=-1)
    atk_lo = q_lo[:, 1:4].mean(dim=-1)
    ret_lo = q_lo[:, 5:7].mean(dim=-1)
    atk_cd = q_cd[:, 1:4].mean(dim=-1)
    kite_cd = q_cd[:, 5:9].mean(dim=-1)

    # 2. Crushed away-from-home (val_adv=-0.65, home_dist=0.70) vs Winning (val_adv=+0.50)
    af_cr = af_hi.clone()
    af_cr[:, 17] = -0.60
    af_cr[:, 18] = -0.65
    af_cr[:, 25] = 0.70
    af_win = af_hi.clone()
    af_win[:, 17] = 0.50
    af_win[:, 18] = 0.50
    q_cr, v_cr = _eval_q(af_cr)
    q_win, v_win = _eval_q(af_win)

    cr_diff = q_cr[:, 5:7].mean(dim=-1) - q_cr[:, 1:4].mean(dim=-1)
    win_diff = q_win[:, 5:7].mean(dim=-1) - q_win[:, 1:4].mean(dim=-1)
    r_np = sub["race_idx"].numpy()
    by_race: dict[str, dict[str, float]] = {}
    for ri, rn in enumerate(("T", "P", "Z")):
        rm = torch.from_numpy(r_np == ri)
        if int(rm.sum()) < 8:
            continue
        by_race[rn] = {
            "rows": int(rm.sum()),
            "v_healthy_mean": round(float(v_hi[rm].mean()), 5),
            "v_wounded_mean": round(float(v_lo[rm].mean()), 5),
            "q_ret_minus_atk_wounded_delta": round(
                float(((ret_lo[rm] - atk_lo[rm]) - (ret_hi[rm] - atk_hi[rm])).mean()), 5
            ),
            "q_kite_minus_atk_cd_delta": round(
                float(((kite_cd[rm] - atk_cd[rm]) - (kite_hi[rm] - atk_hi[rm])).mean()), 5
            ),
            "q_ret_minus_atk_crushed_delta": round(
                float((cr_diff[rm] - win_diff[rm]).mean()), 5
            ),
        }

    return {
        "v_healthy_mean": round(float(v_hi.mean()), 5),
        "v_wounded_mean": round(float(v_lo.mean()), 5),
        "v_winning_mean": round(float(v_win.mean()), 5),
        "v_crushed_mean": round(float(v_cr.mean()), 5),
        "q_ret_minus_atk_healthy": round(float((ret_hi - atk_hi).mean()), 5),
        "q_ret_minus_atk_wounded": round(float((ret_lo - atk_lo).mean()), 5),
        "q_ret_minus_atk_wounded_delta": round(
            float(((ret_lo - atk_lo) - (ret_hi - atk_hi)).mean()), 5
        ),
        "q_kite_minus_atk_cd_delta": round(
            float(((kite_cd - atk_cd) - (kite_hi - atk_hi)).mean()), 5
        ),
        "q_ret_minus_atk_winning": round(float(win_diff.mean()), 5),
        "q_ret_minus_atk_crushed": round(float(cr_diff.mean()), 5),
        "q_ret_minus_atk_crushed_delta": round(float((cr_diff - win_diff).mean()), 5),
        "by_race": by_race,
    }


def attach_q_golden_vectors(
    bundle: dict[str, Any],
    net: ProCombatV2Net,
    val_off: dict[str, torch.Tensor],
    live_data: dict[str, torch.Tensor] | None,
    val_worker: Path | None,
) -> dict[str, Any]:
    """Build golden_vectors.json attaching #309/#313 q_values & v_value with <1e-4 parity."""
    golden = build_stage2_golden_vectors(
        bundle, net, val_off, live_data=live_data, val_worker=val_worker
    )
    if bundle.get("q_critic") is None:
        return golden

    b_net, _, _ = load_bundle_into_net(bundle, dropout=0.0)
    b_net.cpu().eval()
    q_net = load_q_critic_into_net(bundle).cpu().eval()
    q_max_diff = 0.0

    for case in golden["combat_cases"]:
        single = {
            "race_idx": torch.tensor([case["race_idx"]], dtype=torch.int64),
            "actor_kind_idx": torch.tensor([case["actor_kind_idx"]], dtype=torch.int64),
            "prev_orders": torch.tensor([case["prev_orders"]], dtype=torch.int64),
            "actor_feats": torch.tensor([case["actor_feats"]], dtype=torch.float32),
            "enemy_kind_idx": torch.tensor([case["enemy_kind_idx"]], dtype=torch.int64),
            "enemy_mask": torch.tensor([case["enemy_mask"]], dtype=torch.float32),
            "enemy_feats": torch.tensor([case["enemy_feats"]], dtype=torch.float32),
            "ally_kind_idx": torch.tensor([case["ally_kind_idx"]], dtype=torch.int64),
            "ally_mask": torch.tensor([case["ally_mask"]], dtype=torch.float32),
            "ally_feats": torch.tensor([case["ally_feats"]], dtype=torch.float32),
        }
        with torch.no_grad():
            h2, _ = extract_h2_backbone(b_net, single, torch.device("cpu"), batch_size=1)
            q_pt, v_pt = q_net(h2, single["race_idx"])
        has_se = bundle["q_critic"]["heads"][0].get("step_emb") is not None
        if has_se:
            res = reference_v3_q_critic_from_h2(bundle, case["race_idx"], h2[0].numpy())
        else:
            res = reference_q_forward(
                bundle,
                case["race_idx"],
                case["actor_kind_idx"],
                case["prev_orders"],
                case["actor_feats"],
                case["enemy_kind_idx"],
                case["enemy_mask"],
                case["enemy_feats"],
                case["ally_kind_idx"],
                case["ally_mask"],
                case["ally_feats"],
            )
        assert res is not None
        q_ref, v_ref = res
        q_max_diff = max(q_max_diff, float(np.max(np.abs(np.asarray(q_ref) - q_pt[0].numpy()))))
        if v_ref is not None:
            q_max_diff = max(q_max_diff, abs(float(v_ref) - float(v_pt[0].item())))

        for key in ("expected_raw", "expected_calibrated"):
            case[key]["q_values"] = [round(float(v), 6) for v in q_ref]
            if v_ref is not None:
                case[key]["v_value"] = round(float(v_ref), 6)

    if q_max_diff > 1e-4:
        raise RuntimeError(f"q_critic PyTorch vs NumPy parity exceeded 1e-4: {q_max_diff}")
    golden["q_critic_pytorch_numpy_max_abs_diff"] = q_max_diff
    golden["pytorch_numpy_max_abs_diff"] = max(
        float(golden["pytorch_numpy_max_abs_diff"]), q_max_diff
    )
    return golden


def _write_bundle_artifacts(
    out_dir: Path,
    bundle: dict[str, Any],
    net: ProCombatV2Net | ProCombatV3Net,
    val_off: dict[str, torch.Tensor],
    live_data: dict[str, torch.Tensor],
    offline_data_dir: Path,
    report_extra: dict[str, Any],
    *,
    worker_data_dir: Path | None = None,
    worker_v2_data_dir: Path | None = None,
) -> dict[str, Any]:
    sch = int(bundle.get("schema", 2))
    is_v3_or_v4 = sch in (3, 4, 5)
    if is_v3_or_v4:
        validate_v3_bundle(bundle)
    else:
        validate_bundle(bundle)
    out_dir.mkdir(parents=True, exist_ok=True)
    if sch == 5:
        model_fname = "pro_combat_v5.json"
    elif sch == 4:
        model_fname = "pro_combat_v4.json"
    elif sch == 3:
        model_fname = "pro_combat_v3.json"
    else:
        model_fname = "pro_combat_v2.json"
    model_path = out_dir / model_fname
    model_bytes = (
        json.dumps(bundle, separators=(",", ":"), allow_nan=False) + "\n"
    ).encode("utf-8")
    model_path.write_bytes(model_bytes)

    w_dir = worker_data_dir if worker_data_dir is not None else offline_data_dir
    w2_dir = worker_v2_data_dir if worker_v2_data_dir is not None else offline_data_dir
    if is_v3_or_v4:
        golden = build_v3_golden_vectors(
            bundle,
            val_off,
            val_worker=w_dir / "validation_worker.npz",
            val_worker_v2=w2_dir / "validation_worker_v2.npz",
        )
    else:
        assert isinstance(net, ProCombatV2Net)
        golden = attach_q_golden_vectors(
            bundle,
            net,
            val_off,
            live_data=live_data,
            val_worker=w_dir / "validation_worker.npz",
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
        "model_size_bytes": len(model_bytes),
        "model_sha256": hashlib.sha256(model_bytes).hexdigest(),
        "unit_vocab_size": len(bundle["unit_ids"]),
        "golden_parity_max_abs_diff": golden["pytorch_numpy_max_abs_diff"],
        "q_critic_golden_max_abs_diff": golden.get("q_critic_pytorch_numpy_max_abs_diff", golden["pytorch_numpy_max_abs_diff"]),
        **report_extra,
    }
    (out_dir / "evaluation.json").write_text(
        json.dumps(_sanitize_paths_for_json(report), indent=2, allow_nan=False) + "\n"
    )
    return report


def run_iql_pipeline(
    rollout_dirs: list[Path],
    qrerank_out_dir: Path | None,
    *,
    awr_out_dir: Path | None = None,
    init_weights_path: Path,
    kl_anchor_path: Path = DEFAULT_BASE_MODEL,
    ref_bundle_path: Path | None = None,
    g4_eval_live_path: Path | None = None,
    offline_data_dir: Path = DEFAULT_OFFLINE_DATA,
    worker_data_dir: Path | None = None,
    worker_v2_data_dir: Path | None = None,
    splits_path: Path = DEFAULT_SPLITS,
    reserved_path: Path = RESERVED_PATH,
    packs_dir: Path = DEFAULT_PACKS,
    manifest_path: Path = DEFAULT_MANIFEST,
    transitions_cache_path: Path | None = None,
    extra_transitions_caches: list[Path] | None = None,
    extra_cache_max_rows: int | list[int] = 0,
    pro_returns_cache_path: Path | None = None,
    allow_synthetic: bool = False,
    config: IQLConfig | None = None,
    device_str: str = "auto",
) -> dict[str, Any]:
    """End-to-end Experiment 8A pipeline: HL-Gauss IQL critic -> v2.8a-qrerank + v2.8a-awr."""
    t0 = time.monotonic()
    cfg = config or IQLConfig()
    device = (
        torch.device("cuda" if torch.cuda.is_available() else "cpu")
        if device_str == "auto"
        else torch.device(device_str)
    )
    print(f"Experiment 8A IQL + HL-Gauss using device: {device}", flush=True)

    # 1. Load or build verified train-only live transitions (zero heuristic shaping).
    extra_list = [p for p in (extra_transitions_caches or []) if p is not None]
    if transitions_cache_path is not None and transitions_cache_path.is_file():
        if extra_list or cfg.holdout_primary_live_frac > 0.0:
            live_trans, live_summary = merge_transitions_caches(
                transitions_cache_path,
                extra_list,
                extra_max_rows=extra_cache_max_rows,
                holdout_primary_frac=cfg.holdout_primary_live_frac,
                seed=cfg.seed,
            )
            print(
                f"Merged verified live transitions caches: primary={transitions_cache_path.name} "
                f"(holdout_frac={cfg.holdout_primary_live_frac:.2f}) "
                f"+ {[p.name for p in extra_list]} (rows={live_summary['rows_total']:,})",
                flush=True,
            )
        else:
            live_trans, live_summary = load_transitions_cache(transitions_cache_path)
            print(f"Loaded verified live transitions cache: {transitions_cache_path}", flush=True)
    else:
        live_trans, live_summary = build_live_transitions(
            rollout_dirs,
            splits_path=splits_path,
            reserved_path=reserved_path,
            config=cfg,
            allow_synthetic=allow_synthetic,
        )
        if transitions_cache_path is not None:
            save_transitions_cache(transitions_cache_path, live_trans, live_summary)
            print(f"Saved verified live transitions cache: {transitions_cache_path}", flush=True)
            if extra_list:
                live_trans, live_summary = merge_transitions_caches(
                    transitions_cache_path,
                    extra_list,
                    extra_max_rows=extra_cache_max_rows,
                    seed=cfg.seed,
                )
    print(
        f"Live transitions: {live_summary['rows_total']:,} rows, "
        f"duels={live_summary['leakage_audit']['duels_loaded']}, "
        f"reward_std={live_summary['reward_stats']['std']:.4f}, "
        f"mc_std={live_summary['mc_return_stats']['std']:.4f}",
        flush=True,
    )

    # 2. Detect v2 vs v3/v4/v5 base bundle & load verified offline Stage-1 train + validation sets.
    raw_init_header = json.loads(init_weights_path.read_bytes())
    is_v3_init = int(raw_init_header.get("schema", 2)) in (3, 4, 5)
    init_sha256 = _sha256_file(init_weights_path)
    if is_v3_init:
        init_bundle = load_v3_bundle(init_weights_path)
        tr_off_path = offline_data_dir / "train_combat_v5.npz"
        if not tr_off_path.is_file():
            tr_off_path = offline_data_dir / "train_combat_v4.npz"
        if not tr_off_path.is_file():
            tr_off_path = offline_data_dir / "train_combat_v3.npz"
        if not tr_off_path.is_file():
            tr_off_path = offline_data_dir / "train_combat.npz"
        va_off_path = offline_data_dir / "validation_combat_v5.npz"
        if not va_off_path.is_file():
            va_off_path = offline_data_dir / "validation_combat_v4.npz"
        if not va_off_path.is_file():
            va_off_path = offline_data_dir / "validation_combat_v3.npz"
        if not va_off_path.is_file():
            va_off_path = offline_data_dir / "validation_combat.npz"
        train_off, train_shas = load_combat_v3_tensors(tr_off_path)
        val_off, val_shas = load_combat_v3_tensors(va_off_path)
    else:
        init_bundle = load_bundle(init_weights_path)
        train_off, train_shas = load_combat_tensors(offline_data_dir / "train_combat.npz")
        val_off, val_shas = load_combat_tensors(offline_data_dir / "validation_combat.npz")
    offline_audit = verify_zero_leakage(
        set(train_shas), set(val_shas), splits_path, reserved_path
    )
    if cfg.align_offline_static_defenses and not is_v3_init:
        train_off, _ = align_offline_static_defense_features(train_off)
        val_off, _ = align_offline_static_defense_features(val_off)

    # 3. Load or extract causal 7s offline pro returns (strictly train replays only).
    pro_ret_t: torch.Tensor | None = None
    pro_val_t: torch.Tensor | None = None
    pro_ret_summary: dict[str, Any] = {}
    if pro_returns_cache_path is not None and pro_returns_cache_path.is_file():
        pr_npz = np.load(pro_returns_cache_path, allow_pickle=False)
        pro_ret_t = torch.from_numpy(pr_npz["pro_return"].astype(np.float32))
        pro_val_t = torch.from_numpy(pr_npz["pro_valid"].astype(np.float32))
        pro_ret_summary = json.loads(
            pro_returns_cache_path.with_suffix(".summary.json").read_bytes()
        )
        print(f"Loaded verified pro returns cache: {pro_returns_cache_path}", flush=True)
    elif pro_returns_cache_path is not None:
        pr_np, pv_np, pro_ret_summary = extract_offline_pro_returns(
            offline_data_dir,
            pro_returns_cache_path,
            splits_path=splits_path,
            reserved_path=reserved_path,
            packs_dir=packs_dir,
            manifest_path=manifest_path,
            horizon_loops=cfg.pro_return_horizon,
            quiet_weight=cfg.pro_quiet_weight,
            workers=cfg.pro_return_workers,
        )
        pro_ret_t = torch.from_numpy(pr_np)
        pro_val_t = torch.from_numpy(pv_np)
        print(
            f"Extracted pro returns: valid={pro_ret_summary['rows_valid']:,}, "
            f"active={pro_ret_summary['rows_active_trade']:,}",
            flush=True,
        )

    # 4. Load base init net (v2 or v3) and optional Stage-1 KL anchor (for v2 AWR).
    n_u = len(init_bundle["unit_ids"])
    ae_cfg = init_bundle.get("adaptive_exit") or {}
    v3_eps = float(ae_cfg.get("fixedpt_eps", DEFAULT_FIXEDPT_EPS))
    if cfg.max_fixedpt_eps > 0.0:
        v3_eps = min(v3_eps, float(cfg.max_fixedpt_eps))
    v3_kl = float(ae_cfg.get("kl_thresh", DEFAULT_KL_THRESH))
    v3_minl = int(ae_cfg.get("min_loops", DEFAULT_MIN_LOOPS))

    anchor_sha256 = init_sha256
    anchor_net: ProCombatV2Net | None = None
    base_cal: dict[str, dict[str, float]] = init_bundle.get("calibration", {})
    if is_v3_init:
        base_net: ProCombatV2Net | ProCombatV3Net = load_v3_net_from_bundle(
            init_bundle, dropout=0.0
        ).to(device).eval()
    else:
        anchor_bundle = load_bundle(kl_anchor_path)
        anchor_sha256 = _sha256_file(kl_anchor_path)
        anchor_net, _, base_cal = load_bundle_into_net(
            anchor_bundle, dropout=0.0, target_unit_vocab_size=n_u
        )
        anchor_net = anchor_net.to(device).eval()
        for p in anchor_net.parameters():
            p.requires_grad_(False)

        base_net, _worker_net, _init_cal = load_bundle_into_net(
            init_bundle, dropout=0.0, target_unit_vocab_size=n_u
        )
        base_net = base_net.to(device).eval()

    # 5. Precompute frozen h2 (128d) embeddings on live transitions + sampled offline pro rows.
    live_h2, live_act_logits = extract_h2_backbone(
        base_net,
        live_trans,
        device,
        return_action_logits=True,
        adaptive=True,
        fixedpt_eps=v3_eps,
        kl_thresh=v3_kl,
        min_loops=v3_minl,
    )
    assert live_act_logits is not None

    off_h2_sub: torch.Tensor | None = None
    off_af_sub: torch.Tensor | None = None
    off_logits_sub: torch.Tensor | None = None
    off_race_sub: torch.Tensor | None = None
    off_act_sub: torch.Tensor | None = None
    off_ret_sub: torch.Tensor | None = None
    off_val_sub: torch.Tensor | None = None
    if (
        pro_ret_t is not None
        and pro_val_t is not None
        and len(pro_ret_t) == len(train_off["action_label"])
        and bool((pro_val_t > 0.0).any().item())
    ):
        valid_off_idx = torch.nonzero(pro_val_t > 0.0, as_tuple=False).squeeze(-1)
        max_off_critic = min(len(valid_off_idx), max(len(live_h2), 650_000))
        gen = torch.Generator().manual_seed(cfg.seed)
        sel = valid_off_idx[torch.randperm(len(valid_off_idx), generator=gen)[:max_off_critic]]
        off_sub = {k: v[sel] for k, v in train_off.items() if isinstance(v, torch.Tensor) and len(v) == len(pro_ret_t)}
        off_h2_sub, off_logits_sub = extract_h2_backbone(
            base_net,
            off_sub,
            device,
            return_action_logits=True,
            adaptive=True,
            fixedpt_eps=v3_eps,
            kl_thresh=v3_kl,
            min_loops=v3_minl,
        )
        off_af_sub = off_sub["actor_feats"]
        off_race_sub = off_sub["race_idx"]
        off_act_sub = off_sub["action_label"]
        off_ret_sub = pro_ret_t[sel]
        off_val_sub = pro_val_t[sel]
        print(f"Precomputed frozen h2: live={len(live_h2):,}, off_pro={len(off_h2_sub):,}", flush=True)

    q_rerank_cfg: dict[str, Any] = {
        "beta": float(cfg.rerank_beta),
        "min_pro_prob": float(cfg.rerank_min_pro_prob),
        "q_clip": float(cfg.rerank_q_clip),
        "active_only": bool(cfg.rerank_active_only),
    }
    if cfg.rerank_beta_by_race is not None:
        q_rerank_cfg["beta_by_race"] = [float(v) for v in cfg.rerank_beta_by_race]

    q1: DistributionalRaceQNet | None = None
    q2: DistributionalRaceQNet | None = None
    v_net: ScalarRaceVNet | None = None
    qrerank_report: dict[str, Any] | None = None
    need_stage1_critic = (qrerank_out_dir is not None) or (not is_v3_init)
    if need_stage1_critic:
        # 6. Train twin 51-bin HL-Gauss Q-critics + expectile V(s).
        q1, q2, v_net, critic_metrics = train_iql_hl_gauss_critic(
            live_h2,
            live_act_logits,
            live_trans,
            off_h2=off_h2_sub,
            off_race=off_race_sub,
            off_act=off_act_sub,
            off_ret=off_ret_sub,
            off_valid=off_val_sub,
            cfg=cfg,
            device=device,
        )
        print(
            f"IQL+HL-Gauss critic trained: n_step={cfg.n_step} td_rmse={critic_metrics['td_rmse']:.4f} "
            f"corr(Q,MC)={critic_metrics['corr_q_mc_return']:.4f} "
            f"corr(V,MC)={critic_metrics['corr_v_mc_return']:.4f} "
            f"adv_spread_med={critic_metrics['val_sup_adv_spread_med']:.4f}",
            flush=True,
        )

    if qrerank_out_dir is not None:
        assert q1 is not None and q2 is not None and v_net is not None
        # 7. Distill into compact scalar n_bins=1 ExportQCriticNet matching #309/#313.
        distill_sources: list[tuple[Any, ...]] = [
            (live_h2, live_trans["race_idx"], live_act_logits)
        ]
        if off_h2_sub is not None and off_race_sub is not None:
            distill_sources.append((off_h2_sub, off_race_sub, off_logits_sub))
        q_export, distill_metrics = distill_q_critic(q1, q2, v_net, distill_sources, cfg, device)
        q_probes = probe_q_critic_behavior(
            base_net,
            q_export,
            live_trans,
            device,
            adaptive=True,
            fixedpt_eps=v3_eps,
            kl_thresh=v3_kl,
            min_loops=v3_minl,
        )
        print(
            f"Distilled q_critic: sup_q_rmse={distill_metrics['supported_q_rmse']:.5f} "
            f"sup_adv_rmse={distill_metrics['supported_adv_rmse']:.5f} "
            f"v_rmse={distill_metrics['v_rmse']:.5f} "
            f"wounded_dQ={q_probes.get('q_ret_minus_atk_wounded_delta', 0.0):+.4f} "
            f"crushed_dQ={q_probes.get('q_ret_minus_atk_crushed_delta', 0.0):+.4f}",
            flush=True,
        )

        # Also measure distilled student held-out corr(Q, MC) and corr(V, MC) on exact 85/15 duel split.
        duel_np = live_trans["duel_id"].numpy()
        uniq_duels = np.unique(duel_np)
        rng_d = np.random.default_rng(cfg.seed)
        perm_d = rng_d.permutation(uniq_duels)
        n_vd = max(1, round(0.15 * len(uniq_duels))) if len(uniq_duels) >= 4 else 0
        vmask = np.isin(duel_np, perm_d[:n_vd].tolist()) if n_vd > 0 else np.ones(len(duel_np), dtype=bool)
        vi_np = np.flatnonzero(vmask)
        q_export.eval()
        with torch.no_grad():
            dq, dv = q_export(live_h2[vi_np].to(device), live_trans["race_idx"][vi_np].to(device))
            dq_tk = dq[torch.arange(len(vi_np), device=device), live_trans["action_label"][vi_np].to(device)].cpu().numpy()
            dv_np = dv.cpu().numpy()
            vmc_np = live_trans["mc_return"][vi_np].numpy()
        if dq_tk.std() > 1e-8 and vmc_np.std() > 1e-8:
            distill_metrics["distilled_val_corr_q_mc"] = round(float(np.corrcoef(dq_tk, vmc_np)[0, 1]), 5)
        if dv_np.std() > 1e-8 and vmc_np.std() > 1e-8:
            distill_metrics["distilled_val_corr_v_mc"] = round(float(np.corrcoef(dv_np, vmc_np)[0, 1]), 5)

        # 8. Export Candidate 1: v2.8a-qrerank (bit-for-bit actor + q_critic + q_rerank).
        qrerank_bundle = copy.deepcopy(init_bundle)
        qrerank_bundle["q_critic"] = q_export.export_dict()
        qrerank_bundle["q_rerank"] = dict(q_rerank_cfg)
        qrerank_report = _write_bundle_artifacts(
            qrerank_out_dir,
            qrerank_bundle,
            base_net,
            val_off,
            live_trans,
            offline_data_dir,
            {
                "variant": "v2.8a-qrerank",
                "elapsed_sec": round(time.monotonic() - t0, 2),
                "init_weights_path": str(init_weights_path),
                "init_weights_sha256": init_sha256,
                "kl_anchor_path": str(kl_anchor_path),
                "kl_anchor_sha256": anchor_sha256,
                "actor_weights_identical_to_init": True,
                "config": asdict(cfg),
                "offline_split_audit": offline_audit,
                "live_transitions_summary": live_summary,
                "pro_returns_summary": pro_ret_summary,
                "critic_metrics": critic_metrics,
                "distill_metrics": distill_metrics,
                "q_behavior_probes": q_probes,
            },
            worker_data_dir=worker_data_dir,
            worker_v2_data_dir=worker_v2_data_dir,
        )
        print(
            f"Saved v2.8a-qrerank ({qrerank_report['model_size_bytes'] / 1024:.1f} KB, "
            f"sha={qrerank_report['model_sha256'][:12]}, "
            f"golden_diff={qrerank_report['golden_parity_max_abs_diff']:.2e})",
            flush=True,
        )

    awr_report: dict[str, Any] | None = None
    if awr_out_dir is not None and is_v3_init:
        assert isinstance(base_net, ProCombatV3Net)
        awr_report = _train_iql_awr_actor_v3(
            init_bundle=init_bundle,
            init_weights_path=init_weights_path,
            init_sha256=init_sha256,
            anchor_net=base_net,
            base_cal=base_cal,
            live_h2=live_h2,
            live_act_logits=live_act_logits,
            live_trans=live_trans,
            live_summary=live_summary,
            off_h2_sub=off_h2_sub,
            off_af_sub=off_af_sub,
            off_race_sub=off_race_sub,
            off_act_sub=off_act_sub,
            off_ret_sub=off_ret_sub,
            off_val_sub=off_val_sub,
            train_off=train_off,
            val_off=val_off,
            offline_audit=offline_audit,
            offline_data_dir=offline_data_dir,
            worker_data_dir=worker_data_dir,
            worker_v2_data_dir=worker_v2_data_dir,
            ref_bundle_path=ref_bundle_path,
            g4_eval_live_path=g4_eval_live_path or transitions_cache_path,
            pro_ret_t=pro_ret_t,
            pro_val_t=pro_val_t,
            pro_ret_summary=pro_ret_summary,
            q_rerank_cfg=q_rerank_cfg,
            out_dir=awr_out_dir,
            cfg=cfg,
            device=device,
        )
    elif awr_out_dir is not None and not is_v3_init:
        assert anchor_net is not None and q1 is not None and q2 is not None and v_net is not None
        awr_report = _train_iql_awr_actor(
            init_bundle=init_bundle,
            init_weights_path=init_weights_path,
            init_sha256=init_sha256,
            anchor_net=anchor_net,
            anchor_sha256=anchor_sha256,
            kl_anchor_path=kl_anchor_path,
            base_cal=base_cal,
            q1=q1,
            q2=q2,
            v_net=v_net,
            live_h2=live_h2,
            live_trans=live_trans,
            live_summary=live_summary,
            train_off=train_off,
            val_off=val_off,
            offline_audit=offline_audit,
            offline_data_dir=offline_data_dir,
            worker_data_dir=worker_data_dir,
            worker_v2_data_dir=worker_v2_data_dir,
            ref_bundle_path=ref_bundle_path,
            g4_eval_live_path=g4_eval_live_path or transitions_cache_path,
            pro_ret_t=pro_ret_t,
            pro_val_t=pro_val_t,
            pro_ret_summary=pro_ret_summary,
            q_rerank_cfg=q_rerank_cfg,
            out_dir=awr_out_dir,
            cfg=cfg,
            device=device,
        )

    return {"qrerank": qrerank_report, "awr": awr_report}


def extract_live_summary_features(data: dict[str, torch.Tensor]) -> torch.Tensor:
    """Build compact live-obs (+8d hazard when 50d) summary for Stage-2a teacher critic."""
    af = data["actor_feats"].float()
    ef = data["enemy_feats"].float()
    em = data["enemy_mask"].float()
    ff = data["ally_feats"].float()
    fm = data["ally_mask"].float()

    a_live = af[:, 37:42]
    e_live_m = (em > 0.5) & (ef[:, :, 13] > 0.5)
    e_cnt = e_live_m.float().sum(dim=1)
    e_has = (e_cnt > 0.5).float()
    e_hp_min = ef[:, :, 14].masked_fill(~e_live_m, 1e9).min(dim=1).values * e_has
    e_hp_mean = ((ef[:, :, 14] * e_live_m.float()).sum(dim=1) / e_cnt.clamp_min(1.0)) * e_has
    e_sh_mean = ((ef[:, :, 15] * e_live_m.float()).sum(dim=1) / e_cnt.clamp_min(1.0)) * e_has

    f_live_m = (fm > 0.5) & (af[:, 37:38] > 0.5)
    f_cnt = f_live_m.float().sum(dim=1)
    f_has = (f_cnt > 0.5).float()
    f_hp_min = ff[:, :, 8].masked_fill(~f_live_m, 1e9).min(dim=1).values * f_has
    f_hp_mean = ((ff[:, :, 8] * f_live_m.float()).sum(dim=1) / f_cnt.clamp_min(1.0)) * f_has

    parts = [
        a_live,
        torch.stack([e_hp_min, e_hp_mean, e_sh_mean, f_hp_min, f_hp_mean], dim=-1),
    ]
    if af.shape[-1] >= ACTOR_FEAT_DIM_V4:
        parts.append(af[:, 42:ACTOR_FEAT_DIM_V4])
    if af.shape[-1] >= ACTOR_FEAT_DIM_V5:
        parts.append(af[:, ACTOR_FEAT_DIM_V4:ACTOR_FEAT_DIM_V5])
    return torch.cat(parts, dim=-1)


def live_column_norms_v3(net: ProCombatV3Net) -> dict[str, float]:
    """L2 weight norms of the live-only input columns on ProCombatV3Net (schema=3|4|5)."""
    actor_off = UNIT_EMB_DIM + PREV_HISTORY_LEN * PREV_EMB_DIM
    a_live = ACTOR_LIVE_COLS_V5 if net.actor_feat_dim >= ACTOR_FEAT_DIM_V5 else ACTOR_LIVE_COLS
    a_cols = [actor_off + c for c in a_live]
    e_cols = [UNIT_EMB_DIM + c for c in ENEMY_LIVE_COLS_V3 if c < net.enemy_feat_dim]
    f_cols = [UNIT_EMB_DIM + c for c in ALLY_LIVE_COLS]
    with torch.no_grad():
        a_n = float(torch.linalg.norm(net.fc0.weight[:, a_cols]).item())
        e_n = float(torch.linalg.norm(net.enemy_fc1.weight[:, e_cols]).item())
        f_n = float(torch.linalg.norm(net.ally_fc1.weight[:, f_cols]).item())
    return {
        "fc0_actor_live_l2": round(a_n, 5),
        "enemy_fc1_live_l2": round(e_n, 5),
        "ally_fc1_live_l2": round(f_n, 5),
    }


def clamp_live_columns_v3(
    net: ProCombatV3Net, ref_norms: dict[str, float], max_ratio: float
) -> None:
    """Per-step L2 trust-region cap on live-only input columns vs reference bundle norms."""
    if max_ratio <= 0.0:
        return
    actor_off = UNIT_EMB_DIM + PREV_HISTORY_LEN * PREV_EMB_DIM
    a_live = ACTOR_LIVE_COLS_V5 if net.actor_feat_dim >= ACTOR_FEAT_DIM_V5 else ACTOR_LIVE_COLS
    specs = (
        ("fc0_actor_live_l2", net.fc0.weight, [actor_off + c for c in a_live]),
        (
            "enemy_fc1_live_l2",
            net.enemy_fc1.weight,
            [UNIT_EMB_DIM + c for c in ENEMY_LIVE_COLS_V3 if c < net.enemy_feat_dim],
        ),
        ("ally_fc1_live_l2", net.ally_fc1.weight, [UNIT_EMB_DIM + c for c in ALLY_LIVE_COLS]),
    )
    with torch.no_grad():
        for key, weight, cols in specs:
            cap = float(ref_norms.get(key, 0.0)) * float(max_ratio)
            if cap <= 0.0:
                continue
            cur = float(torch.linalg.norm(weight[:, cols]).item())
            if cur > cap and cur > 1e-8:
                weight[:, cols] = weight[:, cols] * (cap / cur)


@torch.no_grad()
def tune_fixedpt_eps_v3(
    net: ProCombatV3Net,
    val_off: dict[str, torch.Tensor],
    device: torch.device,
    *,
    target_mean_loops: float = 3.42,
    min_loops: int = DEFAULT_MIN_LOOPS,
    candidates: tuple[float, ...] = (0.10, 0.12, 0.14, 0.16, 0.17, 0.18, 0.19, 0.20, 0.21, 0.22, 0.25, 0.28),
    max_rows: int = 32768,
) -> tuple[float, float]:
    """Select fixedpt_eps matching target_mean_loops on a stratified validation subset."""
    net.eval()
    sl = _stratified_race_indices(val_off["race_idx"], max_rows)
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
    best_eps = float(candidates[0])
    best_loops = 0.0
    best_err = float("inf")
    for eps in candidates:
        tot_loops = 0.0
        for s in range(0, len(sl), 8192):
            sub = sl[s : s + 8192]
            inp = [val_off[k][sub].to(device, non_blocking=True) for k in keys]
            out = net.forward_adaptive(*inp, adaptive=True, fixedpt_eps=float(eps), min_loops=min_loops)
            tot_loops += float(out["loops_used"].sum().item())
        mean_l = tot_loops / max(1, len(sl))
        err = abs(mean_l - float(target_mean_loops))
        if err < best_err:
            best_err = err
            best_eps = float(eps)
            best_loops = mean_l
    return best_eps, round(best_loops, 4)


def register_live_grad_hooks_v3(
    net: ProCombatV3Net, live_lr_mult: float
) -> list[torch.utils.hooks.RemovableHandle]:
    """Scale gradients on ONLY live-obs input columns during Stage-2 fine-tuning."""
    if abs(live_lr_mult - 1.0) < 1e-6:
        return []
    actor_off = UNIT_EMB_DIM + PREV_HISTORY_LEN * PREV_EMB_DIM
    a_live = ACTOR_LIVE_COLS_V5 if net.actor_feat_dim >= ACTOR_FEAT_DIM_V5 else ACTOR_LIVE_COLS
    a_cols = [actor_off + c for c in a_live]
    e_cols = [UNIT_EMB_DIM + c for c in ENEMY_LIVE_COLS_V3 if c < net.enemy_feat_dim]
    f_cols = [UNIT_EMB_DIM + c for c in ALLY_LIVE_COLS]

    def _make_hook(cols: list[int], width: int, dev: torch.device) -> Any:
        scale = torch.ones((1, width), dtype=torch.float32, device=dev)
        scale[:, cols] = float(live_lr_mult)
        return lambda grad: grad * scale

    return [
        net.fc0.weight.register_hook(_make_hook(a_cols, net.fc0.weight.size(1), net.fc0.weight.device)),
        net.enemy_fc1.weight.register_hook(
            _make_hook(e_cols, net.enemy_fc1.weight.size(1), net.enemy_fc1.weight.device)
        ),
        net.ally_fc1.weight.register_hook(
            _make_hook(f_cols, net.ally_fc1.weight.size(1), net.ally_fc1.weight.device)
        ),
    ]


def stage2_v3_live_awr_loss(
    net: ProCombatV3Net,
    anchor_net: ProCombatV3Net,
    live_data: dict[str, torch.Tensor],
    idx: torch.Tensor,
    device: torch.device,
    angle_centers: torch.Tensor,
    stride_centers: torch.Tensor,
    s2_cfg: Stage2Config,
    live_act_anchor_net: ProCombatV3Net | None = None,
    retreat_kl_mult: float = 0.0,
) -> tuple[torch.Tensor, torch.Tensor, dict[str, float]]:
    """Deep-supervised pure-IQL AWR + KL anchor loss on live SC2 transitions for schema=3|4."""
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
    aw = live_data["awr_weight"][idx].to(device, non_blocking=True)

    outs = net.forward_steps(
        race, ak, prev, af, ek, em, ef, fk, fm, ff, cond_action=y_act, n_loops=net.max_loops
    )
    with torch.no_grad():
        anc = anchor_net.forward_adaptive(
            race, ak, prev, af, ek, em, ef, fk, fm, ff, cond_action=y_act, adaptive=False
        )
        if live_act_anchor_net is not None:
            anc_act_logits = live_act_anchor_net.forward_adaptive(
                race, ak, prev, af, ek, em, ef, fk, fm, ff, cond_action=y_act, adaptive=False
            )["action_logits"]
        else:
            anc_act_logits = anc["action_logits"]

    n_l = len(outs)
    step_w = [float(k + 1) / float(n_l * (n_l + 1) / 2) for k in range(n_l)]
    aw_sum = aw.sum().clamp_min(1e-6)
    mv_sel = (m_mv > 0.5) & (aw > 0.0)
    if mv_sel.any():
        mw = aw[mv_sel]
        mw_sum = mw.sum().clamp_min(1e-6)
        b_idx, d_th, d_st = encode_vqbet_targets(y_mv[mv_sel], angle_centers, stride_centers)
        ar_mv = torch.arange(b_idx.size(0), device=device)
    else:
        mw = mw_sum = b_idx = d_th = d_st = ar_mv = None
    tgt_sel = (y_tgt >= 0) & (aw > 0.0)
    tw = aw[tgt_sel] if tgt_sel.any() else None
    tw_sum = tw.sum().clamp_min(1e-6) if tw is not None else None
    ab_sel = (y_ab >= 0) & (aw > 0.0)
    abw = aw[ab_sel] if ab_sel.any() else None
    abw_sum = abw.sum().clamp_min(1e-6) if abw is not None else None

    loss_awr = af.new_zeros(())
    for wk, (al, mb, mo, tl, abl, _) in zip(step_w, outs):
        l_act = (F.cross_entropy(al, y_act, reduction="none") * aw).sum() / aw_sum
        if mv_sel.any():
            assert mw is not None and mw_sum is not None and b_idx is not None
            assert d_th is not None and d_st is not None and ar_mv is not None
            l_bin = (F.cross_entropy(mb[mv_sel], b_idx, reduction="none") * mw).sum() / mw_sum
            off = mo[mv_sel].view(-1, NUM_VQ_BINS, 2)[ar_mv, b_idx]
            l_th = (
                F.smooth_l1_loss(DTHETA_MAX * torch.tanh(off[:, 0]), d_th, beta=0.10, reduction="none")
                * mw
            ).sum() / mw_sum
            l_st = (
                F.smooth_l1_loss(DSTRIDE_MAX * torch.tanh(off[:, 1]), d_st, beta=0.15, reduction="none")
                * mw
            ).sum() / mw_sum
            l_mv = 0.35 * l_bin + 1.20 * l_th + 1.00 * l_st
        else:
            l_mv = af.new_zeros(())
        if tgt_sel.any():
            assert tw is not None and tw_sum is not None
            l_tgt = (F.cross_entropy(tl[tgt_sel], y_tgt[tgt_sel], reduction="none") * tw).sum() / tw_sum
        else:
            l_tgt = af.new_zeros(())
        if ab_sel.any():
            assert abw is not None and abw_sum is not None
            l_ab = (F.cross_entropy(abl[ab_sel], y_ab[ab_sel], reduction="none") * abw).sum() / abw_sum
        else:
            l_ab = af.new_zeros(())
        loss_awr = loss_awr + wk * (l_act + 0.50 * l_mv + 0.40 * l_tgt + 0.50 * l_ab)

    al_f, _, _, tl_f, abl_f, _ = outs[-1]
    kl_act = kl_categorical(al_f, anc_act_logits)
    kl_cast, kl_dt = kl_spell_and_target_guard(al_f, anc_act_logits, s2_cfg)
    kl_ret = al_f.new_zeros(())
    if retreat_kl_mult > 0.0:
        kl_ret = kl_categorical(
            al_f[:, 1:11], anc_act_logits[:, 1:11]
        ) + 0.5 * kl_categorical(
            al_f[:, 5:7], anc_act_logits[:, 5:7]
        )
    kl_ab = kl_categorical(abl_f, anc["ability_logits"])
    kl_tgt = kl_categorical(tl_f, anc["target_logits"], mask=em)
    kl_live = (
        kl_act
        + s2_cfg.cast_kl_mult * kl_cast
        + s2_cfg.dt_kl_mult * kl_dt
        + float(retreat_kl_mult) * kl_ret
        + s2_cfg.kl_target_weight * kl_tgt
        + s2_cfg.kl_ability_weight * kl_ab
    )
    return loss_awr, kl_live, {
        "awr": float(loss_awr.detach()),
        "kl_live_act_nats": float(kl_act.detach()),
    }


def _stratified_race_indices(race_t: torch.Tensor, max_rows: int) -> torch.Tensor:
    """Deterministically sample up to max_rows balanced evenly across T/P/Z races."""
    n = len(race_t)
    if n <= max_rows:
        return torch.arange(n, dtype=torch.long)
    r_np = race_t.cpu().numpy()
    per_r = max(1, max_rows // 3)
    picks: list[np.ndarray] = []
    for r_i in range(3):
        idx_r = np.flatnonzero(r_np == r_i)
        if len(idx_r) == 0:
            continue
        if len(idx_r) <= per_r:
            picks.append(idx_r)
        else:
            sel = np.linspace(0, len(idx_r) - 1, per_r, dtype=np.int64)
            picks.append(idx_r[sel])
    if not picks:
        return torch.arange(min(n, max_rows), dtype=torch.long)
    merged = np.sort(np.concatenate(picks))
    return torch.from_numpy(merged)


@torch.no_grad()
def evaluate_v3_live_spell_preservation(
    net: ProCombatV3Net,
    anchor_net: ProCombatV3Net,
    live_data: dict[str, torch.Tensor],
    device: torch.device,
    *,
    adaptive: bool = True,
    fixedpt_eps: float = DEFAULT_FIXEDPT_EPS,
    min_loops: int = DEFAULT_MIN_LOOPS,
    max_live_rows: int = 8192,
) -> dict[str, Any]:
    """Verify Stage-2 fine-tuning preserves live P(Cast | Act-13) overall and per spell archetype."""
    net.eval()
    anchor_net.eval()
    if len(live_data["race_idx"]) == 0:
        return {"live_cast_active13_ratio": 1.0, "live_min_archetype_cast_ratio": 1.0}
    sl = _stratified_race_indices(live_data["race_idx"], max_live_rows)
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

    out_p = net.forward_adaptive(
        race, ak, prev, af, ek, em, ef, fk, fm, ff,
        adaptive=adaptive, fixedpt_eps=fixedpt_eps, min_loops=min_loops,
    )
    out_q = anchor_net.forward_adaptive(
        race, ak, prev, af, ek, em, ef, fk, fm, ff,
        adaptive=adaptive, fixedpt_eps=fixedpt_eps, min_loops=min_loops,
    )
    p13 = F.softmax(out_p["action_logits"][:, 1:], dim=-1).cpu().numpy()
    q13 = F.softmax(out_q["action_logits"][:, 1:], dim=-1).cpu().numpy()
    p_cast = p13[:, 10:13].sum(axis=1)
    q_cast = q13[:, 10:13].sum(axis=1)
    ratio = float(p_cast.mean() / max(float(q_cast.mean()), 1e-6))

    ak_np = ak.cpu().numpy()
    af_np = af.cpu().numpy()
    uid_lookup = {uid: i for i, uid in enumerate(UNIT_IDS)}
    arch_ratios: dict[str, float] = {}
    min_arch = 1.0
    for name, uids, cls_idx, req_u0 in CORE_LIVE_SPELL_ARCHETYPES:
        idx_set = {uid_lookup[u] for u in uids if u in uid_lookup}
        m = np.isin(ak_np, list(idx_set))
        if req_u0:
            m = m & (af_np[:, 34] > 0.5)
        if int(m.sum()) >= 30:
            c_col = cls_idx - 1
            qm = float(q13[m, c_col].mean())
            if qm >= 0.01:
                r_a = float(p13[m, c_col].mean() / qm)
                arch_ratios[name] = round(r_a, 4)
                min_arch = min(min_arch, r_a)
    return {
        "live_cast_active13_ratio": round(ratio, 4),
        "live_min_archetype_cast_ratio": round(min_arch, 4),
        "archetype_ratios": arch_ratios,
    }


@torch.no_grad()
def probe_v3_live_sensitivity(
    net: ProCombatV3Net,
    live_data: dict[str, torch.Tensor],
    device: torch.device,
    *,
    adaptive: bool = True,
    fixedpt_eps: float = DEFAULT_FIXEDPT_EPS,
    min_loops: int = DEFAULT_MIN_LOOPS,
    max_rows: int = 6000,
) -> dict[str, Any]:
    """Causal counterfactual probes verifying Stage-2 unlocked live HP/cooldown/energy/elevation/enemy-HP."""
    net.eval()
    if len(live_data["race_idx"]) == 0:
        return {}
    sl = _stratified_race_indices(live_data["race_idx"], max_rows)
    race = live_data["race_idx"][sl].to(device)
    ak = live_data["actor_kind_idx"][sl].to(device)
    prev = live_data["prev_orders"][sl].to(device)
    af0 = live_data["actor_feats"][sl].to(device)
    ek = live_data["enemy_kind_idx"][sl].to(device)
    em = live_data["enemy_mask"][sl].to(device)
    ef0 = live_data["enemy_feats"][sl].to(device)
    fk = live_data["ally_kind_idx"][sl].to(device)
    fm = live_data["ally_mask"][sl].to(device)
    ff = live_data["ally_feats"][sl].to(device)

    def _run(af_in: torch.Tensor, ef_in: torch.Tensor | None = None) -> tuple[torch.Tensor, torch.Tensor]:
        out = net.forward_adaptive(
            race, ak, prev, af_in, ek, em, ef0 if ef_in is None else ef_in, fk, fm, ff,
            adaptive=adaptive, fixedpt_eps=fixedpt_eps, min_loops=min_loops,
        )
        return F.softmax(out["action_logits"], dim=-1), out["target_logits"]

    # 1. Wounded (hp=0.20) vs Healthy (hp=0.95)
    af_hi = af0.clone()
    af_hi[:, 37] = 1.0
    af_hi[:, 38] = 0.95
    af_hi[:, 40] = 1.0
    af_lo = af_hi.clone()
    af_lo[:, 38] = 0.20
    p_hi, _ = _run(af_hi)
    p_lo, _ = _run(af_lo)

    # 2. Weapon on cooldown (weapon_ready=0) vs ready (weapon_ready=1)
    af_cd = af_hi.clone()
    af_cd[:, 40] = 0.0
    p_cd, _ = _run(af_cd)

    # 3. High ground (+0.5) vs low ground (-0.5)
    af_hg = af_hi.clone()
    af_hg[:, 41] = 0.5
    af_lg = af_hi.clone()
    af_lg[:, 41] = -0.5
    p_hg, _ = _run(af_hg)
    p_lg, _ = _run(af_lg)

    # 4. Enemy slot 1 low HP (0.15) vs full HP (0.95) when >=2 enemies present
    two_e = (em[:, 0] > 0.5) & (em[:, 1] > 0.5)
    low_hp_tgt_lift = 0.0
    if two_e.any():
        ef_full = ef0.clone()
        ef_full[:, :2, 13] = 1.0
        ef_full[:, :2, 14] = 0.95
        ef_full[:, :2, 15] = 0.0
        ef_low = ef_full.clone()
        ef_low[:, 1, 14] = 0.15
        _, t_full = _run(af_hi, ef_full)
        _, t_low = _run(af_hi, ef_low)
        low_hp_tgt_lift = float(
            ((t_low[two_e, 1] - t_low[two_e, 0]) - (t_full[two_e, 1] - t_full[two_e, 0])).mean()
        )

    # 5. Caster energy high (0.90) vs empty (0.05)
    uid_lookup = {uid: i for i, uid in enumerate(UNIT_IDS)}
    caster_idxs = [uid_lookup[u] for u in ENERGY_CASTER_UNIT_IDS if u in uid_lookup]
    ak_np = ak.cpu().numpy()
    caster_m = torch.from_numpy(np.isin(ak_np, caster_idxs)).to(device)
    energy_cast_delta = 0.0
    if caster_m.any():
        af_ehi = af_hi.clone()
        af_ehi[:, 39] = 0.90
        af_elo = af_hi.clone()
        af_elo[:, 39] = 0.05
        p_ehi, _ = _run(af_ehi)
        p_elo, _ = _run(af_elo)
        energy_cast_delta = float(
            (p_ehi[caster_m, 11:14].sum(dim=-1) - p_elo[caster_m, 11:14].sum(dim=-1)).mean()
        )

    per_race: dict[str, dict[str, float]] = {}
    r_np = race.cpu().numpy()
    for r_i, r_name in enumerate(("T", "P", "Z")):
        rm = torch.from_numpy(r_np == r_i).to(device)
        if int(rm.sum()) < 8:
            continue
        rm_two = rm & two_e
        r_low_hp = (
            float(
                ((t_low[rm_two, 1] - t_low[rm_two, 0]) - (t_full[rm_two, 1] - t_full[rm_two, 0])).mean()
            )
            if rm_two.any()
            else 0.0
        )
        per_race[r_name] = {
            "rows": int(rm.sum()),
            "wounded_delta_p_retreat": round(
                float((p_lo[rm, 5:7].sum(dim=-1) - p_hi[rm, 5:7].sum(dim=-1)).mean()), 5
            ),
            "wounded_delta_p_attack": round(
                float((p_lo[rm, 1:4].sum(dim=-1) - p_hi[rm, 1:4].sum(dim=-1)).mean()), 5
            ),
            "weapon_cd_delta_p_kite": round(
                float((p_cd[rm, 5:9].sum(dim=-1) - p_hi[rm, 5:9].sum(dim=-1)).mean()), 5
            ),
            "low_enemy_hp_slot1_target_logit_lift": round(r_low_hp, 5),
        }

    return {
        "wounded_delta_p_retreat": round(
            float((p_lo[:, 5:7].sum(dim=-1) - p_hi[:, 5:7].sum(dim=-1)).mean()), 5
        ),
        "wounded_delta_p_attack": round(
            float((p_lo[:, 1:4].sum(dim=-1) - p_hi[:, 1:4].sum(dim=-1)).mean()), 5
        ),
        "weapon_cd_delta_p_kite": round(
            float((p_cd[:, 5:9].sum(dim=-1) - p_hi[:, 5:9].sum(dim=-1)).mean()), 5
        ),
        "weapon_cd_delta_p_attack": round(
            float((p_cd[:, 1:4].sum(dim=-1) - p_hi[:, 1:4].sum(dim=-1)).mean()), 5
        ),
        "high_ground_delta_p_fight": round(
            float((p_hg[:, 1:5].sum(dim=-1) - p_lg[:, 1:5].sum(dim=-1)).mean()), 5
        ),
        "low_enemy_hp_slot1_target_logit_lift": round(low_hp_tgt_lift, 5),
        "caster_high_energy_delta_p_cast": round(energy_cast_delta, 5),
        "by_race": per_race,
    }


@torch.no_grad()
def audit_q_rerank_beta_sweep(
    act_logits: torch.Tensor,
    q_net: ExportQCriticNet,
    h2: torch.Tensor,
    race_idx: torch.Tensor,
    device: torch.device,
    *,
    weapon_ready: torch.Tensor | None = None,
    min_pro_prob: float = 0.03,
    q_clip: float = 1.0,
    betas: tuple[float, ...] = (1.5, 2.0, 2.5, 3.0, 3.5, 4.0, 5.0),
    max_rows: int = 32768,
) -> dict[str, Any]:
    """Audit per-race active-13 flip rate & full action-family shifts across Q-rerank betas."""
    if len(race_idx) == 0:
        return {}
    sl = _stratified_race_indices(race_idx, max_rows)
    al = act_logits[sl].to(device)
    r = race_idx[sl].to(device)
    wr = weapon_ready[sl].to(device) if weapon_ready is not None else None
    q_net.eval()
    qv, vv = q_net(h2[sl].to(device), r)
    adv = (qv - vv.unsqueeze(-1)).clamp(-q_clip, q_clip)
    probs13 = F.softmax(al[:, 1:], dim=-1)
    sup = probs13 >= min_pro_prob
    base_pick = al[:, 1:].argmax(dim=-1) + 1
    out: dict[str, Any] = {}
    for r_i, r_name in enumerate(("T", "P", "Z")):
        rm = r == r_i
        if int(rm.sum()) < 8:
            continue
        r_res: dict[str, Any] = {}
        bp = base_pick[rm]
        base_ret = float(((bp == 5) | (bp == 6)).float().mean())
        base_atk = float(((bp >= 1) & (bp <= 3)).float().mean())
        base_dt = float((bp == 3).float().mean())
        base_fwd = float((bp == 4).float().mean())
        base_cast = float(((bp >= 11) & (bp <= 13)).float().mean())
        wr_r = (wr[rm] >= 0.5) if wr is not None else None
        base_rdy_mv = (
            float(((bp[wr_r] >= 4) & (bp[wr_r] <= 8)).float().mean())
            if wr_r is not None and int(wr_r.sum()) >= 8
            else None
        )
        for b in betas:
            scored = al[rm, 1:] + torch.where(
                sup[rm], float(b) * adv[rm, 1:], torch.zeros_like(adv[rm, 1:])
            )
            npick = scored.argmax(dim=-1) + 1
            flip_pct = 100.0 * float((npick != bp).float().mean())
            ret_sh = 100.0 * (float(((npick == 5) | (npick == 6)).float().mean()) - base_ret)
            atk_sh = 100.0 * (float(((npick >= 1) & (npick <= 3)).float().mean()) - base_atk)
            dt_sh = 100.0 * (float((npick == 3).float().mean()) - base_dt)
            fwd_sh = 100.0 * (float((npick == 4).float().mean()) - base_fwd)
            cast_sh = 100.0 * (float(((npick >= 11) & (npick <= 13)).float().mean()) - base_cast)
            entry: dict[str, float] = {
                "flip_pct": round(flip_pct, 2),
                "retreat_delta_pp": round(ret_sh, 2),
                "attack_delta_pp": round(atk_sh, 2),
                "dt_delta_pp": round(dt_sh, 2),
                "fwd_delta_pp": round(fwd_sh, 2),
                "cast_delta_pp": round(cast_sh, 2),
            }
            if base_rdy_mv is not None and wr_r is not None:
                new_rdy_mv = float(((npick[wr_r] >= 4) & (npick[wr_r] <= 8)).float().mean())
                entry["rdy_to_mv_delta_pp"] = round(100.0 * (new_rdy_mv - base_rdy_mv), 2)
            r_res[f"beta_{b:.1f}"] = entry
        out[r_name] = r_res
    return out


def _train_iql_awr_actor_v3(
    *,
    init_bundle: dict[str, Any],
    init_weights_path: Path,
    init_sha256: str,
    anchor_net: ProCombatV3Net,
    base_cal: dict[str, dict[str, float]],
    live_h2: torch.Tensor,
    live_act_logits: torch.Tensor,
    live_trans: dict[str, torch.Tensor],
    live_summary: dict[str, Any],
    off_h2_sub: torch.Tensor | None,
    off_af_sub: torch.Tensor | None = None,
    off_race_sub: torch.Tensor | None,
    off_act_sub: torch.Tensor | None,
    off_ret_sub: torch.Tensor | None,
    off_val_sub: torch.Tensor | None,
    train_off: dict[str, torch.Tensor],
    val_off: dict[str, torch.Tensor],
    offline_audit: dict[str, Any],
    offline_data_dir: Path,
    worker_data_dir: Path | None = None,
    worker_v2_data_dir: Path | None = None,
    ref_bundle_path: Path | None = None,
    g4_eval_live_path: Path | None = None,
    pro_ret_t: torch.Tensor | None,
    pro_val_t: torch.Tensor | None,
    pro_ret_summary: dict[str, Any],
    q_rerank_cfg: dict[str, Any],
    out_dir: Path,
    cfg: IQLConfig,
    device: torch.device,
) -> dict[str, Any]:
    """Stage-2 KL-anchored live-obs policy fine-tuning + re-fit L=4 looped Q-critic for schema=3|4."""
    t0 = time.monotonic()
    ae_cfg = init_bundle.get("adaptive_exit") or {}
    v3_eps = float(ae_cfg.get("fixedpt_eps", DEFAULT_FIXEDPT_EPS))
    if cfg.max_fixedpt_eps > 0.0:
        v3_eps = min(v3_eps, float(cfg.max_fixedpt_eps))
    v3_kl = float(ae_cfg.get("kl_thresh", DEFAULT_KL_THRESH))
    v3_minl = int(ae_cfg.get("min_loops", DEFAULT_MIN_LOOPS))
    centers = hl_gauss_centers(
        v_min=cfg.v_min, v_max=cfg.v_max, n_bins=cfg.n_bins, device=device
    )

    # 1. Stage-2a: Live+Hazard-Aware IQL Teacher Critic on [h2_stage1 (128d), live_summary (10|18d)]
    #    so pure-physics advantages A_live(s,a) cleanly separate hazard escape vs normal skirmish!
    live_sum = extract_live_summary_features(live_trans)
    live_h2_aug = torch.cat([live_h2, live_sum], dim=-1)
    if off_h2_sub is not None:
        off_live_zeros = torch.zeros((len(off_h2_sub), 10), dtype=off_h2_sub.dtype)
        extra_tail = int(live_sum.size(1)) - 10
        if extra_tail > 0:
            if off_af_sub is not None and off_af_sub.shape[-1] >= 42 + extra_tail:
                off_ext = off_af_sub[:, 42 : 42 + extra_tail].to(off_h2_sub.dtype)
            elif off_af_sub is not None and off_af_sub.shape[-1] > 42:
                avail = off_af_sub[:, 42:].to(off_h2_sub.dtype)
                pad_z = torch.zeros((len(off_h2_sub), extra_tail - avail.size(1)), dtype=off_h2_sub.dtype)
                off_ext = torch.cat([avail, pad_z], dim=-1)
            else:
                off_ext = torch.zeros((len(off_h2_sub), extra_tail), dtype=off_h2_sub.dtype)
            off_sum = torch.cat([off_live_zeros, off_ext], dim=-1)
        else:
            off_sum = off_live_zeros
        off_h2_aug: torch.Tensor | None = torch.cat([off_h2_sub, off_sum], dim=-1)
    else:
        off_h2_aug = None
    q1_t, q2_t, v_t, live_teacher_metrics = train_iql_hl_gauss_critic(
        live_h2_aug,
        live_act_logits,
        live_trans,
        off_h2=off_h2_aug,
        off_race=off_race_sub,
        off_act=off_act_sub,
        off_ret=off_ret_sub,
        off_valid=off_val_sub,
        cfg=cfg,
        device=device,
    )
    print(
        f"Stage-2a Live-Aware Teacher IQL ({live_h2_aug.size(1)}d): "
        f"td_rmse={live_teacher_metrics['td_rmse']:.4f} "
        f"corr(Q,MC)={live_teacher_metrics['corr_q_mc_return']:.4f} "
        f"corr(V,MC)={live_teacher_metrics['corr_v_mc_return']:.4f}",
        flush=True,
    )

    adv_chunks: list[np.ndarray] = []
    q1_t.eval()
    q2_t.eval()
    v_t.eval()
    with torch.no_grad():
        for start in range(0, len(live_h2_aug), 4096):
            sl = slice(start, min(len(live_h2_aug), start + 4096))
            bh = live_h2_aug[sl].to(device)
            br = live_trans["race_idx"][sl].to(device)
            ba = live_trans["action_label"][sl].to(device)
            ar = torch.arange(len(ba), device=device)
            eq1 = (F.softmax(q1_t(bh, br), dim=-1) * centers.view(1, 1, -1)).sum(dim=-1)[ar, ba]
            eq2 = (F.softmax(q2_t(bh, br), dim=-1) * centers.view(1, 1, -1)).sum(dim=-1)[ar, ba]
            vp = v_t(bh, br)
            adv_chunks.append((torch.minimum(eq1, eq2) - vp).cpu().numpy())
    adv_arr = np.concatenate(adv_chunks, axis=0).astype(np.float32)

    elig_mask = live_trans["awr_eligible"].numpy() > 0.5
    act_arr = live_trans["action_label"].numpy()
    race_arr = live_trans["race_idx"].numpy()
    adv_mu = float(adv_arr[elig_mask].mean())
    adv_sd = max(float(adv_arr[elig_mask].std()), 1e-4)
    adv_std = np.clip((adv_arr - adv_mu) / adv_sd, -cfg.awr_adv_clip, cfg.awr_adv_clip)
    if cfg.awr_per_race_norm:
        for r_i in range(3):
            m_r = elig_mask & (race_arr == r_i)
            if int(m_r.sum()) >= 16:
                mu_r = float(adv_arr[m_r].mean())
                sd_r = max(float(adv_arr[m_r].std()), 1e-4)
                adv_std[m_r] = np.clip((adv_arr[m_r] - mu_r) / sd_r, -cfg.awr_adv_clip, cfg.awr_adv_clip)
    raw_w = np.clip(
        np.exp(adv_std / max(cfg.awr_beta, 1e-3)),
        cfg.awr_min_weight,
        cfg.awr_max_weight,
    ).astype(np.float32)

    ipw_vec = np.ones(len(act_arr), dtype=np.float32)
    for c in range(1, NUM_ACTIONS):
        n_all_c = int((act_arr == c).sum())
        n_elig_c = int(((act_arr == c) & elig_mask).sum())
        if n_all_c > 0 and n_elig_c > 0:
            ipw_vec[act_arr == c] = min(2.5, max(1.0, float(n_all_c) / float(n_elig_c)))
    raw_w *= ipw_vec
    if 0.0 < cfg.awr_noop_weight_share < 1.0:
        nm = (act_arr == 0) & elig_mask
        am = (act_arr > 0) & elig_mask
        if nm.any() and am.any():
            ns = float(raw_w[nm].sum())
            as_ = float(raw_w[am].sum())
            tot = ns + as_
            if ns > 1e-6 and as_ > 1e-6:
                raw_w[nm] *= (cfg.awr_noop_weight_share * tot) / ns
                raw_w[am] *= ((1.0 - cfg.awr_noop_weight_share) * tot) / as_
    if cfg.awr_per_race_norm:
        for r_i in range(3):
            m_r = elig_mask & (race_arr == r_i)
            if int(m_r.sum()) >= 16:
                mr = float(raw_w[m_r].mean())
                if mr > 1e-6:
                    raw_w[m_r] /= mr
    awr_w = np.where(elig_mask, raw_w / max(float(raw_w[elig_mask].mean()), 1e-6), 0.0).astype(
        np.float32
    )
    live_for_awr = dict(live_trans)
    live_for_awr["awr_weight"] = torch.from_numpy(awr_w)

    # 2. Stage-2b: KL-Anchored Pure-IQL AWR Policy Fine-Tuning unlocking LIVE_COLS
    net = load_v3_net_from_bundle(init_bundle, dropout=0.05).to(device)
    net.unit_emb.weight.requires_grad_(False)
    hooks = register_live_grad_hooks_v3(net, cfg.awr_live_lr_mult)

    anchor_net.eval()
    for p in anchor_net.parameters():
        p.requires_grad_(False)

    base_val_preds = predict_v3_dataset(
        anchor_net, val_off, device, adaptive=True, fixedpt_eps=v3_eps, min_loops=v3_minl
    )
    base_val_eval = evaluate_v3_predictions(val_off, base_val_preds, base_cal)
    base_val_ll = float(base_val_eval["overall_14"]["log_loss"])
    base_val_jsd = float(base_val_eval["overall_14"]["jsd_14_bits"])

    # Optional G1-G4 v2 reference evaluation + per-step live-norm trust-region cap
    ref_eval_g4: dict[str, Any] | None = None
    ref_live_norms: dict[str, float] | None = None
    ref_cal_logits_g4: np.ndarray | None = None
    ref_spell_thresholds: dict[str, float] = dict(init_bundle.get("spell_thresholds") or {})
    g4_train_mask: np.ndarray | None = None
    g4_live_tensors: dict[str, torch.Tensor] | None = None
    g4_uids_np: np.ndarray | None = None
    g4_eval_mod: Any = None
    live_act_anchor_net: ProCombatV3Net | None = None
    if ref_bundle_path is not None and ref_bundle_path.is_file():
        import pro_combat_g4_audit as _g4_mod

        g4_eval_mod = _g4_mod
        g4_live_src = g4_eval_live_path
        if g4_live_src is not None and g4_live_src.is_file():
            raw_g4 = np.load(g4_live_src, allow_pickle=False)
            g4_live_npz = {k: raw_g4[k] for k in raw_g4.files}
        else:
            g4_live_npz = {
                k: v.cpu().numpy()
                for k, v in live_trans.items()
                if isinstance(v, torch.Tensor)
            }
        ref_eval_g4 = g4_eval_mod.evaluate_bundle_on_live(
            ref_bundle_path,
            g4_live_npz,
            device,
            worker_v2_data_dir=worker_v2_data_dir,
        )
        ref_live_norms = dict(ref_eval_g4["live_weight_norms"])
        g4_keys = (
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
        g4_live_tensors = {k: torch.from_numpy(g4_live_npz[k]) for k in g4_keys}
        g4_uids_np = np.asarray(UNIT_IDS, dtype=np.int32)[g4_live_npz["actor_kind_idx"]]
        if cfg.live_kl_anchor_ref or cfg.calibrate_spell_thresholds_vs_ref:
            ref_b_doc = load_v3_bundle(ref_bundle_path)
            if cfg.live_kl_anchor_ref:
                live_act_anchor_net = load_v3_net_from_bundle(ref_b_doc, dropout=0.0).to(device).eval()
                for p_la in live_act_anchor_net.parameters():
                    p_la.requires_grad_(False)
                print(
                    f"Anchored live action KL to ref model ({ref_bundle_path.parent.name}, "
                    f"sha={ref_eval_g4['model_sha256']}) while preserving init ability/target/offline anchor.",
                    flush=True,
                )
        if cfg.calibrate_spell_thresholds_vs_ref:
            ref_spell_thresholds = dict(ref_b_doc.get("spell_thresholds") or ref_spell_thresholds)
            ref_net_tmp = (
                live_act_anchor_net
                if live_act_anchor_net is not None
                else load_v3_net_from_bundle(ref_b_doc, dropout=0.0).to(device).eval()
            )
            ref_ae = ref_b_doc.get("adaptive_exit") or {}
            ref_eps = float(ref_ae.get("fixedpt_eps", DEFAULT_FIXEDPT_EPS))
            ref_minl = int(ref_ae.get("min_loops", DEFAULT_MIN_LOOPS))
            n_g4 = len(g4_uids_np)
            ref_al_raw = np.zeros((n_g4, NUM_ACTIONS), dtype=np.float32)
            with torch.no_grad():
                for s_i in range(0, n_g4, 8192):
                    sl_i = slice(s_i, min(n_g4, s_i + 8192))
                    inp_r = [g4_live_tensors[k][sl_i].to(device, non_blocking=True) for k in g4_keys]
                    ref_al_raw[sl_i] = ref_net_tmp.forward_adaptive(
                        *inp_r, adaptive=True, fixedpt_eps=ref_eps, min_loops=ref_minl
                    )["action_logits"].cpu().numpy()
            if live_act_anchor_net is None:
                del ref_net_tmp
            ref_cal_logits_g4 = g4_eval_mod.apply_calibration_np(
                ref_al_raw, g4_live_npz["race_idx"], ref_b_doc["calibration"]
            )
            if "duel_id" in g4_live_npz:
                ho_frac = cfg.holdout_primary_live_frac if cfg.holdout_primary_live_frac > 0.0 else 0.15
                g4_train_mask = ~g4_eval_mod.compute_heldout_duel_mask(
                    g4_live_npz["duel_id"], holdout_frac=ho_frac, seed=cfg.seed
                )
        print(
            f"Loaded G1-G4 v2 reference ({ref_bundle_path.parent.name}, "
            f"sha={ref_eval_g4['model_sha256']}): norms={ref_live_norms} "
            f"kite_wnd={ref_eval_g4['kiting_live_all']['post_q_rust']['kite_wnd_pct']:.2f}% "
            f"kite_cd={ref_eval_g4['kiting_live_all']['post_q_rust']['kite_cd_pct']:.2f}%",
            flush=True,
        )

    s2_cfg = Stage2Config(
        kl_weight=cfg.awr_kl_weight,
        kl_target_weight=cfg.awr_kl_target_weight,
        cast_kl_mult=cfg.awr_cast_kl_mult,
        dt_kl_mult=cfg.awr_dt_kl_mult,
        aux_in_range_target_weight=0.0,
        max_val_jsd=cfg.awr_max_val_jsd,
        max_val_ll_drift_pct=cfg.awr_max_val_ll_drift_pct,
        min_live_cast_ratio=cfg.awr_min_live_cast_ratio,
        min_live_archetype_cast_ratio=cfg.awr_min_live_archetype_cast_ratio,
    )

    live_gpu = (
        {
            k: v.to(device)
            for k, v in live_for_awr.items()
            if k
            not in (
                "duel_id",
                "reward",
                "next_idx",
                "done",
                "gamma_step",
                "n_step_return",
                "n_step_next_idx",
                "n_step_done",
                "n_step_gamma",
                "mc_return",
            )
        }
        if device.type == "cuda"
        else live_for_awr
    )
    off_gpu = (
        {k: v.to(device) for k, v in train_off.items() if k not in ("game_idx", "tracker_lag")}
        if device.type == "cuda"
        else train_off
    )

    angle_centers = torch.tensor(ANGLE_CENTERS_RAD, dtype=torch.float32, device=device)
    stride_centers = torch.tensor(STRIDE_CENTERS_LOG, dtype=torch.float32, device=device)
    trainable = [p for p in net.parameters() if p.requires_grad]
    opt = torch.optim.AdamW(trainable, lr=cfg.awr_lr, weight_decay=1e-2)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(
        opt, T_max=max(1, cfg.awr_epochs), eta_min=cfg.awr_lr * 0.1
    )

    n_live = len(act_arr)
    n_off = len(train_off["action_label"])
    eff_off_bs = min(cfg.awr_offline_batch_size, n_off)
    idx_dev = device if device.type == "cuda" else torch.device("cpu")

    best_obj = float("inf")
    best_state: dict[str, torch.Tensor] | None = None
    best_epoch = 0
    fallback_viol = float("inf")
    fallback_state = copy.deepcopy(net.state_dict())
    fallback_epoch = 0
    history: list[dict[str, Any]] = []

    try:
        off_perm = torch.randperm(n_off, device=idx_dev)
        off_cur = 0
        for epoch in range(1, cfg.awr_epochs + 1):
            ep_t0 = time.monotonic()
            net.train()
            live_perm = torch.randperm(n_live, device=idx_dev)
            acc = defaultdict(float)
            steps = 0
            for l_batch in live_perm.split(cfg.awr_batch_size):
                if off_cur + eff_off_bs > n_off:
                    off_perm = torch.randperm(n_off, device=idx_dev)
                    off_cur = 0
                o_batch = off_perm[off_cur : off_cur + eff_off_bs]
                off_cur += eff_off_bs

                loss_awr, kl_live, parts = stage2_v3_live_awr_loss(
                    net,
                    anchor_net,
                    live_gpu,
                    l_batch,
                    device,
                    angle_centers,
                    stride_centers,
                    s2_cfg,
                    live_act_anchor_net=live_act_anchor_net,
                    retreat_kl_mult=cfg.awr_retreat_kl_mult,
                )
                loss_bc, _ = _v3_batch_loss(
                    net,
                    off_gpu,
                    o_batch,
                    device,
                    angle_centers,
                    stride_centers,
                    history_drop=0.50,
                    use_sample_weight=True,
                )

                o_in = [
                    off_gpu[k][o_batch].to(device, non_blocking=True)
                    for k in (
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
                ]
                o_act_p = net.forward_adaptive(*o_in, adaptive=False)["action_logits"]
                with torch.no_grad():
                    o_act_q = anchor_net.forward_adaptive(*o_in, adaptive=False)["action_logits"]
                kl_off_act = kl_categorical(o_act_p, o_act_q)
                kl_off_cast, kl_off_dt = kl_spell_and_target_guard(o_act_p, o_act_q, s2_cfg)
                kl_off = (
                    kl_off_act
                    + cfg.awr_cast_kl_mult * kl_off_cast
                    + cfg.awr_dt_kl_mult * kl_off_dt
                )
                kl_live_share = 0.80 if live_act_anchor_net is not None else 0.70
                loss = (
                    loss_awr
                    + cfg.awr_bc_weight * loss_bc
                    + cfg.awr_kl_weight * (kl_live_share * kl_live + (1.0 - kl_live_share) * kl_off)
                )

                opt.zero_grad(set_to_none=True)
                loss.backward()
                torch.nn.utils.clip_grad_norm_(trainable, 2.0)
                opt.step()
                if ref_live_norms is not None and cfg.live_norm_cap_ratio > 0.0:
                    clamp_live_columns_v3(net, ref_live_norms, cfg.live_norm_cap_ratio)

                acc["awr"] += parts["awr"]
                acc["kl_live"] += parts["kl_live_act_nats"]
                steps += 1

            sched.step()
            v_preds = predict_v3_dataset(
                net, val_off, device, adaptive=True, fixedpt_eps=v3_eps, min_loops=v3_minl
            )
            ep_cal = calibrate_v3_on_validation(
                v_preds["action_logits"],
                val_off["race_idx"].numpy(),
                val_off["action_label"].numpy(),
                val_off["prev_orders"].numpy(),
                val_off["weight"].numpy(),
            )
            v_eval = evaluate_v3_predictions(val_off, v_preds, ep_cal)
            v_ll = float(v_eval["overall_14"]["log_loss"])
            v_jsd = float(v_eval["overall_14"]["jsd_14_bits"])
            ll_drift_pct = 100.0 * (v_ll - base_val_ll) / max(base_val_ll, 1e-6)
            ep_sp = evaluate_v3_live_spell_preservation(
                net,
                live_act_anchor_net if live_act_anchor_net is not None else anchor_net,
                live_for_awr,
                device,
                adaptive=True,
                fixedpt_eps=v3_eps,
                min_loops=v3_minl,
            )
            cast_r = float(ep_sp["live_cast_active13_ratio"])
            min_arch_r = float(ep_sp["live_min_archetype_cast_ratio"])

            ep_g4: dict[str, Any] | None = None
            g4_ok = True
            g4_viol = 0.0
            if (
                g4_eval_mod is not None
                and ref_eval_g4 is not None
                and g4_live_tensors is not None
                and g4_uids_np is not None
            ):
                ep_g4 = g4_eval_mod.evaluate_net_epoch_g4_v2(
                    net,
                    ep_cal,
                    ref_spell_thresholds,
                    g4_live_tensors,
                    g4_uids_np,
                    ref_eval_g4,
                    device,
                    ref_cal_logits=ref_cal_logits_g4,
                    train_mask_for_thr=g4_train_mask,
                    calibrate_thresholds=cfg.calibrate_spell_thresholds_vs_ref,
                    fixedpt_eps=v3_eps,
                    min_loops=v3_minl,
                )
                g4_ok = bool(ep_g4["all_passed"])
                g4_viol = 10.0 * float(len(ep_g4["failures"]))

            feasible = (
                v_jsd <= cfg.awr_max_val_jsd
                and ll_drift_pct <= cfg.awr_max_val_ll_drift_pct
                and cast_r >= cfg.awr_min_live_cast_ratio
                and min_arch_r >= cfg.awr_min_live_archetype_cast_ratio
                and g4_ok
            )
            mean_awr = acc["awr"] / max(1, steps)
            mean_kl = acc["kl_live"] / max(1, steps)
            sel_obj = mean_awr + cfg.awr_kl_weight * mean_kl
            viol = (
                max(0.0, v_jsd - cfg.awr_max_val_jsd) * 100.0
                + max(0.0, ll_drift_pct - cfg.awr_max_val_ll_drift_pct)
                + max(0.0, cfg.awr_min_live_cast_ratio - cast_r) * 10.0
                + max(0.0, cfg.awr_min_live_archetype_cast_ratio - min_arch_r) * 10.0
                + g4_viol
            )
            if feasible and sel_obj < best_obj:
                best_obj = sel_obj
                best_epoch = epoch
                best_state = copy.deepcopy(net.state_dict())
            if viol < fallback_viol:
                fallback_viol = viol
                fallback_epoch = epoch
                fallback_state = copy.deepcopy(net.state_dict())

            rec: dict[str, Any] = {
                "epoch": epoch,
                "loss_awr": round(mean_awr, 5),
                "kl_live_nats": round(mean_kl, 5),
                "val_ll_14": round(v_ll, 5),
                "val_ll_drift_pct": round(ll_drift_pct, 3),
                "val_jsd_14_bits": round(v_jsd, 5),
                "cast_r": round(cast_r, 4),
                "min_arch_r": round(min_arch_r, 4),
                "live_norms": live_column_norms_v3(net),
                "ok": feasible,
                "sec": round(time.monotonic() - ep_t0, 2),
            }
            if ep_g4 is not None:
                rec["g4_v2_epoch"] = {
                    "all_passed": ep_g4["all_passed"],
                    "g4_v2_passed": ep_g4["g4_v2_passed"],
                    "kite_wnd_pct": ep_g4["summary"]["kite_wnd_pct"],
                    "kite_cd_pct": ep_g4["summary"]["kite_cd_pct"],
                    "apa_delta_pp": ep_g4["summary"]["apa_delta_pp"],
                    "live_jsd14_bits": ep_g4["summary"]["live_jsd14_bits"],
                    "live_norm_ratios": ep_g4["summary"]["live_norm_ratios"],
                    "lurker502_ratios": ep_g4["summary"]["lurker502_ratios"],
                    "lurker503_ratios": ep_g4["summary"]["lurker503_ratios"],
                    "ht_fb_win_ratio_pct": ep_g4["ht_fb_win_ratio_pct"],
                    "viper_bc_steal_ratio_pct": ep_g4["viper_bc_steal_ratio_pct"],
                    "failures": ep_g4["failures"],
                }
            history.append(rec)
            g4_str = ""
            if ep_g4 is not None:
                s4 = ep_g4["summary"]
                g4_str = (
                    f" | G4v2={ep_g4['all_passed']} wnd={s4['kite_wnd_pct']:.1f}% "
                    f"cd={s4['kite_cd_pct']:.1f}% dAPA={s4['apa_delta_pp']:+.1f} "
                    f"htFB={ep_g4['ht_fb_win_ratio_pct']:.2f}% "
                    f"L502={s4['lurker502_ratios'].get('mean_p_self_ratio', 0.0):.2f}x "
                    f"L503={s4['lurker503_ratios'].get('fire_rate_ratio', 0.0):.2f}x "
                    f"fails={len(ep_g4['failures'])}"
                )
            print(
                f"Stage-2b v4-AWR Ep {epoch}/{cfg.awr_epochs} | awr={rec['loss_awr']:.4f} "
                f"kl={rec['kl_live_nats']:.4f} val_ll={rec['val_ll_14']:.5f} "
                f"({rec['val_ll_drift_pct']:+.2f}%) jsd={rec['val_jsd_14_bits']:.5f} "
                f"cast_r={rec['cast_r']:.2f} liveL2={rec['live_norms']['fc0_actor_live_l2']:.3f} "
                f"ok={feasible}{g4_str}",
                flush=True,
            )
            if ep_g4 is not None and ep_g4["failures"]:
                for fl in ep_g4["failures"]:
                    print(f"    [G4v2 Ep {epoch} FAIL] {fl}", flush=True)
    finally:
        for h in hooks:
            h.remove()

    if best_state is not None:
        net.load_state_dict(best_state)
        chosen_epoch = best_epoch
        val_guard_passed = True
    else:
        net.load_state_dict(fallback_state)
        chosen_epoch = fallback_epoch
        val_guard_passed = False

    if cfg.target_mean_loops > 0.0:
        tuned_eps, tuned_loops = tune_fixedpt_eps_v3(
            net, val_off, device, target_mean_loops=cfg.target_mean_loops, min_loops=v3_minl
        )
        if cfg.max_fixedpt_eps > 0.0:
            tuned_eps = min(tuned_eps, float(cfg.max_fixedpt_eps))
        print(
            f"Tuned fixedpt_eps: {v3_eps:.3f} -> {tuned_eps:.3f} "
            f"(target_loops={cfg.target_mean_loops:.2f}, val_sub_loops={tuned_loops:.3f})",
            flush=True,
        )
        v3_eps = tuned_eps

    val_preds = predict_v3_dataset(
        net, val_off, device, adaptive=True, fixedpt_eps=v3_eps, min_loops=v3_minl
    )
    final_cal = calibrate_v3_on_validation(
        val_preds["action_logits"],
        val_off["race_idx"].numpy(),
        val_off["action_label"].numpy(),
        val_off["prev_orders"].numpy(),
        val_off["weight"].numpy(),
    )
    final_val_eval = evaluate_v3_predictions(val_off, val_preds, final_cal)
    final_val_ll = float(final_val_eval["overall_14"]["log_loss"])
    final_val_jsd = float(final_val_eval["overall_14"]["jsd_14_bits"])
    final_ll_drift_pct = 100.0 * (final_val_ll - base_val_ll) / max(base_val_ll, 1e-6)
    live_probes = probe_v3_live_sensitivity(
        net, live_for_awr, device, adaptive=True, fixedpt_eps=v3_eps, min_loops=v3_minl
    )
    v4_probes = probe_v4_hazards_and_backline(
        net, val_off, device, adaptive=True, fixedpt_eps=v3_eps, min_loops=v3_minl
    )
    v5_probes = probe_v5_fight_conditions(
        net, val_off, device, adaptive=True, fixedpt_eps=v3_eps, min_loops=v3_minl
    )
    spell_pres = evaluate_v3_live_spell_preservation(
        net, anchor_net, live_for_awr, device,
        adaptive=True, fixedpt_eps=v3_eps, min_loops=v3_minl,
    )

    # 3. Stage-2c: Re-fit & distill L=4 + step_emb q_critic onto the live-aware Stage-2 h2!
    pol_live_h2, pol_live_logits = extract_h2_backbone(
        net, live_trans, device, return_action_logits=True,
        adaptive=True, fixedpt_eps=v3_eps, kl_thresh=v3_kl, min_loops=v3_minl,
    )
    assert pol_live_logits is not None
    pol_off_h2 = pol_off_logits = pol_off_r = pol_off_a = pol_off_ret = pol_off_val = None
    if pro_ret_t is not None and pro_val_t is not None and bool((pro_val_t > 0.0).any().item()):
        valid_off_idx = torch.nonzero(pro_val_t > 0.0, as_tuple=False).squeeze(-1)
        max_off_critic = min(len(valid_off_idx), max(len(pol_live_h2), 650_000))
        gen = torch.Generator().manual_seed(cfg.seed)
        sel = valid_off_idx[torch.randperm(len(valid_off_idx), generator=gen)[:max_off_critic]]
        off_sub = {
            k: v[sel]
            for k, v in train_off.items()
            if isinstance(v, torch.Tensor) and len(v) == len(pro_ret_t)
        }
        pol_off_h2, pol_off_logits = extract_h2_backbone(
            net, off_sub, device, return_action_logits=True,
            adaptive=True, fixedpt_eps=v3_eps, kl_thresh=v3_kl, min_loops=v3_minl,
        )
        pol_off_r = off_sub["race_idx"]
        pol_off_a = off_sub["action_label"]
        pol_off_ret = pro_ret_t[sel]
        pol_off_val = pro_val_t[sel]

    pq1, pq2, pv_net, p_critic_metrics = train_iql_hl_gauss_critic(
        pol_live_h2,
        pol_live_logits,
        live_trans,
        off_h2=pol_off_h2,
        off_race=pol_off_r,
        off_act=pol_off_a,
        off_ret=pol_off_ret,
        off_valid=pol_off_val,
        cfg=cfg,
        device=device,
    )
    distill_sources: list[tuple[Any, ...]] = [
        (pol_live_h2, live_trans["race_idx"], pol_live_logits)
    ]
    if pol_off_h2 is not None and pol_off_r is not None:
        distill_sources.append((pol_off_h2, pol_off_r, pol_off_logits))
    pq_export, p_distill_metrics = distill_q_critic(pq1, pq2, pv_net, distill_sources, cfg, device)

    duel_np = live_trans["duel_id"].numpy()
    uniq_duels = np.unique(duel_np)
    rng_d = np.random.default_rng(cfg.seed)
    perm_d = rng_d.permutation(uniq_duels)
    n_vd = max(1, round(0.15 * len(uniq_duels))) if len(uniq_duels) >= 4 else 0
    vmask = np.isin(duel_np, perm_d[:n_vd].tolist()) if n_vd > 0 else np.ones(len(duel_np), dtype=bool)
    vi_np = np.flatnonzero(vmask)
    pq_export.eval()
    with torch.no_grad():
        dq, dv = pq_export(pol_live_h2[vi_np].to(device), live_trans["race_idx"][vi_np].to(device))
        dq_tk = dq[
            torch.arange(len(vi_np), device=device), live_trans["action_label"][vi_np].to(device)
        ].cpu().numpy()
        dv_np = dv.cpu().numpy()
        vmc_np = live_trans["mc_return"][vi_np].numpy()
    if dq_tk.std() > 1e-8 and vmc_np.std() > 1e-8:
        p_distill_metrics["distilled_val_corr_q_mc"] = round(float(np.corrcoef(dq_tk, vmc_np)[0, 1]), 5)
    if dv_np.std() > 1e-8 and vmc_np.std() > 1e-8:
        p_distill_metrics["distilled_val_corr_v_mc"] = round(float(np.corrcoef(dv_np, vmc_np)[0, 1]), 5)

    pq_probes = probe_q_critic_behavior(
        net, pq_export, live_trans, device,
        adaptive=True, fixedpt_eps=v3_eps, kl_thresh=v3_kl, min_loops=v3_minl,
    )
    beta_sweep = audit_q_rerank_beta_sweep(
        pol_live_logits,
        pq_export,
        pol_live_h2,
        live_trans["race_idx"],
        device,
        weapon_ready=live_trans["actor_feats"][:, 40],
        min_pro_prob=cfg.rerank_min_pro_prob,
        q_clip=cfg.rerank_q_clip,
    )

    final_spell_thresholds = dict(init_bundle.get("spell_thresholds") or {})
    spell_threshold_cal_changes: dict[str, Any] = {}
    if (
        cfg.calibrate_spell_thresholds_vs_ref
        and g4_eval_mod is not None
        and ref_cal_logits_g4 is not None
        and g4_live_tensors is not None
        and g4_uids_np is not None
    ):
        final_g4_cal = g4_eval_mod.evaluate_net_epoch_g4_v2(
            net,
            final_cal,
            ref_spell_thresholds,
            g4_live_tensors,
            g4_uids_np,
            ref_eval_g4,
            device,
            ref_cal_logits=ref_cal_logits_g4,
            train_mask_for_thr=g4_train_mask,
            calibrate_thresholds=True,
            fixedpt_eps=v3_eps,
            min_loops=v3_minl,
        )
        final_spell_thresholds = dict(final_g4_cal["spell_thresholds"])
        spell_threshold_cal_changes = dict(final_g4_cal["spell_threshold_changes"])
        print(
            f"Calibrated {len(spell_threshold_cal_changes)} shifted spell_thresholds on train live split: "
            f"{list(spell_threshold_cal_changes.keys())}",
            flush=True,
        )

    retrained_w2_net = None
    if cfg.retrain_worker_v2 and worker_v2_data_dir is not None:
        retrained_w2_net, _ = train_worker_policy_v2(
            worker_v2_data_dir,
            net.unit_emb.weight,
            device,
            stack_boost=cfg.worker_v2_stack_boost,
            wvw_flee_boost=cfg.worker_v2_wvw_flee_boost,
            wvw_escape_boost=cfg.worker_v2_wvw_escape_boost,
            seed=cfg.seed,
        )
        print(
            f"Retrained worker_policy_v2 on frozen unit_emb "
            f"(stack={cfg.worker_v2_stack_boost}, wvw_flee={cfg.worker_v2_wvw_flee_boost}, "
            f"wvw_esc={cfg.worker_v2_wvw_escape_boost})",
            flush=True,
        )

    awr_bundle = export_v3_bundle(
        net,
        final_cal,
        spell_thresholds=final_spell_thresholds,
        fixedpt_eps=v3_eps,
        kl_thresh=v3_kl,
        min_loops=v3_minl,
        worker_v2_net=retrained_w2_net,
        zero_stage1_live=False,
    )
    if "worker_policy" in init_bundle:
        awr_bundle["worker_policy"] = copy.deepcopy(init_bundle["worker_policy"])
    if retrained_w2_net is None and "worker_policy_v2" in init_bundle:
        awr_bundle["worker_policy_v2"] = copy.deepcopy(init_bundle["worker_policy_v2"])
    awr_bundle["q_critic"] = pq_export.export_dict()
    awr_bundle["q_rerank"] = dict(q_rerank_cfg)

    awr_report = _write_bundle_artifacts(
        out_dir,
        awr_bundle,
        net,
        val_off,
        live_for_awr,
        offline_data_dir,
        {
            "variant": f"v{awr_bundle['schema']}-stage2-awr-qrerank",
            "elapsed_sec": round(time.monotonic() - t0, 2),
            "init_weights_sha256": init_sha256,
            "best_epoch": chosen_epoch,
            "val_guard_passed": val_guard_passed,
            "live_weight_norms": live_column_norms_v3(net),
            "anchor_vs_stage2_validation": {
                "anchor_val_ll_14": round(base_val_ll, 5),
                "stage2_val_ll_14": round(final_val_ll, 5),
                "val_ll_drift_pct": round(final_ll_drift_pct, 3),
                "anchor_val_jsd_14_bits": round(base_val_jsd, 5),
                "stage2_val_jsd_14_bits": round(final_val_jsd, 5),
            },
            "validation_adaptive": final_val_eval,
            "config": asdict(cfg),
            "offline_split_audit": offline_audit,
            "live_transitions_summary": live_summary,
            "pro_returns_summary": pro_ret_summary,
            "stage2a_live_teacher_critic_metrics": live_teacher_metrics,
            "critic_metrics": p_critic_metrics,
            "distill_metrics": p_distill_metrics,
            "q_behavior_probes": pq_probes,
            "q_rerank_beta_sweep": beta_sweep,
            "live_sensitivity_probes": live_probes,
            "v4_counterfactual_probes": v4_probes,
            "v5_fight_condition_probes": v5_probes,
            "spell_preservation": spell_pres,
            "spell_threshold_calibration_changes": spell_threshold_cal_changes,
            "training_curve": history,
        },
        worker_data_dir=worker_data_dir,
        worker_v2_data_dir=worker_v2_data_dir,
    )
    print(
        f"Saved Stage-2 {awr_bundle['name']} ({awr_report['model_size_bytes'] / 1024:.1f} KB, "
        f"sha={awr_report['model_sha256'][:12]}, val_jsd={final_val_jsd:.5f}, "
        f"ll_drift={final_ll_drift_pct:+.2f}%, "
        f"dist_corrQ={p_distill_metrics.get('distilled_val_corr_q_mc', 0.0):.4f}, "
        f"wounded_dQ={pq_probes.get('q_ret_minus_atk_wounded_delta', 0.0):+.4f}, "
        f"golden_diff={awr_report['golden_parity_max_abs_diff']:.2e})",
        flush=True,
    )
    return awr_report


def _train_iql_awr_actor(
    *,
    init_bundle: dict[str, Any],
    init_weights_path: Path,
    init_sha256: str,
    anchor_net: ProCombatV2Net,
    anchor_sha256: str,
    kl_anchor_path: Path,
    base_cal: dict[str, dict[str, float]],
    q1: DistributionalRaceQNet,
    q2: DistributionalRaceQNet,
    v_net: ScalarRaceVNet,
    live_h2: torch.Tensor,
    live_trans: dict[str, torch.Tensor],
    live_summary: dict[str, Any],
    train_off: dict[str, torch.Tensor],
    val_off: dict[str, torch.Tensor],
    offline_audit: dict[str, Any],
    offline_data_dir: Path,
    worker_data_dir: Path | None = None,
    worker_v2_data_dir: Path | None = None,
    ref_bundle_path: Path | None = None,
    g4_eval_live_path: Path | None = None,
    pro_ret_t: torch.Tensor | None,
    pro_val_t: torch.Tensor | None,
    pro_ret_summary: dict[str, Any],
    q_rerank_cfg: dict[str, Any],
    out_dir: Path,
    cfg: IQLConfig,
    device: torch.device,
) -> dict[str, Any]:
    """Candidate 2: gentle pure-IQL AWR actor polish (A = Q - V, zero manual shaping) + q_critic."""
    t0 = time.monotonic()
    n_u = len(init_bundle["unit_ids"])
    centers = hl_gauss_centers(
        v_min=cfg.v_min, v_max=cfg.v_max, n_bins=cfg.n_bins, device=device
    )

    # 1. Compute pure learned IQL advantages A(s, a) = min(E[Q1], E[Q2]) - V(s).
    adv_chunks: list[np.ndarray] = []
    q1.eval()
    q2.eval()
    v_net.eval()
    with torch.no_grad():
        for start in range(0, len(live_h2), 4096):
            sl = slice(start, min(len(live_h2), start + 4096))
            bh = live_h2[sl].to(device)
            br = live_trans["race_idx"][sl].to(device)
            ba = live_trans["action_label"][sl].to(device)
            ar = torch.arange(len(ba), device=device)
            eq1 = (F.softmax(q1(bh, br), dim=-1) * centers.view(1, 1, -1)).sum(dim=-1)[ar, ba]
            eq2 = (F.softmax(q2(bh, br), dim=-1) * centers.view(1, 1, -1)).sum(dim=-1)[ar, ba]
            vp = v_net(bh, br)
            adv_chunks.append((torch.minimum(eq1, eq2) - vp).cpu().numpy())
    adv_arr = np.concatenate(adv_chunks, axis=0).astype(np.float32)

    elig_arr = live_trans["awr_eligible"].numpy()
    elig_mask = elig_arr > 0.5
    act_arr = live_trans["action_label"].numpy()
    adv_mu = float(adv_arr[elig_mask].mean())
    adv_sd = max(float(adv_arr[elig_mask].std()), 1e-4)
    adv_std = np.clip((adv_arr - adv_mu) / adv_sd, -cfg.awr_adv_clip, cfg.awr_adv_clip)
    raw_w = np.clip(
        np.exp(adv_std / max(cfg.awr_beta, 1e-3)),
        cfg.awr_min_weight,
        cfg.awr_max_weight,
    ).astype(np.float32)

    # Emission IPW + NoOp balance (no heuristic shaping!)
    ipw_vec = np.ones(len(act_arr), dtype=np.float32)
    for c in range(1, NUM_ACTIONS):
        n_all_c = int((act_arr == c).sum())
        n_elig_c = int(((act_arr == c) & elig_mask).sum())
        if n_all_c > 0 and n_elig_c > 0:
            ipw_vec[act_arr == c] = min(2.5, max(1.0, float(n_all_c) / float(n_elig_c)))
    raw_w *= ipw_vec
    if 0.0 < cfg.awr_noop_weight_share < 1.0:
        nm = (act_arr == 0) & elig_mask
        am = (act_arr > 0) & elig_mask
        if nm.any() and am.any():
            ns = float(raw_w[nm].sum())
            as_ = float(raw_w[am].sum())
            tot = ns + as_
            if ns > 1e-6 and as_ > 1e-6:
                raw_w[nm] *= (cfg.awr_noop_weight_share * tot) / ns
                raw_w[am] *= ((1.0 - cfg.awr_noop_weight_share) * tot) / as_
    awr_w = np.where(elig_mask, raw_w / max(float(raw_w[elig_mask].mean()), 1e-6), 0.0).astype(
        np.float32
    )

    live_for_awr = dict(live_trans)
    live_for_awr["awr_weight"] = torch.from_numpy(awr_w)

    # 2. Gentle Stage-2 actor polish preserving unit_emb[0..86] bit-for-bit!
    net, worker_net, _ = load_bundle_into_net(
        init_bundle, dropout=0.05, target_unit_vocab_size=n_u
    )
    net = net.to(device)
    net.unit_emb.weight.requires_grad_(False)
    hooks = register_live_grad_hooks(net, cfg.awr_live_lr_mult)

    base_val_act, base_val_mv, base_val_tgt, base_val_ab = predict_dataset(
        anchor_net, val_off, device
    )
    base_val_eval = evaluate_predictions(
        val_off, base_val_act, base_val_mv, base_val_tgt, base_val_ab, base_cal
    )
    base_val_ll = float(base_val_eval["overall_14"]["log_loss"])
    base_val_jsd = float(base_val_eval["overall_14"]["jsd_14_bits"])

    s2_cfg = Stage2Config(
        kl_weight=cfg.awr_kl_weight,
        cast_kl_mult=cfg.awr_cast_kl_mult,
        dt_kl_mult=cfg.awr_dt_kl_mult,
        aux_in_range_target_weight=0.0,  # purely IQL-driven, zero manual aux!
        max_val_jsd=cfg.awr_max_val_jsd,
        max_val_ll_drift_pct=cfg.awr_max_val_ll_drift_pct,
        min_live_cast_ratio=cfg.awr_min_live_cast_ratio,
        min_live_archetype_cast_ratio=cfg.awr_min_live_archetype_cast_ratio,
    )

    live_gpu = (
        {
            k: v.to(device)
            for k, v in live_for_awr.items()
            if k
            not in (
                "duel_id",
                "reward",
                "next_idx",
                "done",
                "gamma_step",
                "n_step_return",
                "n_step_next_idx",
                "n_step_done",
                "n_step_gamma",
                "mc_return",
            )
        }
        if device.type == "cuda"
        else live_for_awr
    )
    off_gpu = (
        {k: v.to(device) for k, v in train_off.items() if k not in ("game_idx", "tracker_lag")}
        if device.type == "cuda"
        else train_off
    )

    trainable = [p for p in net.parameters() if p.requires_grad]
    opt = torch.optim.AdamW(trainable, lr=cfg.awr_lr, weight_decay=1e-2)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(
        opt, T_max=max(1, cfg.awr_epochs), eta_min=cfg.awr_lr * 0.1
    )
    n_live = len(act_arr)
    n_off = len(train_off["action_label"])
    eff_off_bs = min(cfg.awr_offline_batch_size, n_off)
    idx_dev = device if device.type == "cuda" else torch.device("cpu")

    best_obj = float("inf")
    best_state: dict[str, torch.Tensor] | None = None
    best_epoch = 0
    fallback_viol = float("inf")
    fallback_state = copy.deepcopy(net.state_dict())
    fallback_epoch = 0
    history: list[dict[str, Any]] = []

    try:
        off_perm = torch.randperm(n_off, device=idx_dev)
        off_cur = 0
        for epoch in range(1, cfg.awr_epochs + 1):
            ep_t0 = time.monotonic()
            net.train()
            live_perm = torch.randperm(n_live, device=idx_dev)
            acc = defaultdict(float)
            steps = 0
            for l_batch in live_perm.split(cfg.awr_batch_size):
                if off_cur + eff_off_bs > n_off:
                    off_perm = torch.randperm(n_off, device=idx_dev)
                    off_cur = 0
                o_batch = off_perm[off_cur : off_cur + eff_off_bs]
                off_cur += eff_off_bs

                loss_awr, kl_live, parts = stage2_live_awr_loss(
                    net, anchor_net, live_gpu, l_batch, device, s2_cfg
                )
                loss_bc, _ = _batch_loss(net, off_gpu, o_batch, device, history_drop=0.50)

                o_in = [
                    off_gpu[k][o_batch].to(device, non_blocking=True)
                    for k in (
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
                ]
                o_act_p = net(*o_in)[0]
                with torch.no_grad():
                    o_act_q = anchor_net(*o_in)[0]
                kl_off_act = kl_categorical(o_act_p, o_act_q)
                kl_off_cast, kl_off_dt = kl_spell_and_target_guard(o_act_p, o_act_q, s2_cfg)
                kl_off = (
                    kl_off_act
                    + cfg.awr_cast_kl_mult * kl_off_cast
                    + cfg.awr_dt_kl_mult * kl_off_dt
                )
                loss = (
                    loss_awr
                    + cfg.awr_bc_weight * loss_bc
                    + cfg.awr_kl_weight * (0.70 * kl_live + 0.30 * kl_off)
                )

                opt.zero_grad(set_to_none=True)
                loss.backward()
                torch.nn.utils.clip_grad_norm_(trainable, 2.0)
                opt.step()

                acc["awr"] += parts["awr"]
                acc["kl_live"] += parts["kl_live_act_nats"]
                steps += 1

            sched.step()
            v_act, v_mv, v_tgt, v_ab = predict_dataset(net, val_off, device)
            v_eval = evaluate_predictions(val_off, v_act, v_mv, v_tgt, v_ab, base_cal)
            v_ll = float(v_eval["overall_14"]["log_loss"])
            v_jsd = float(v_eval["overall_14"]["jsd_14_bits"])
            ll_drift_pct = 100.0 * (v_ll - base_val_ll) / max(base_val_ll, 1e-6)
            ep_sp = evaluate_spell_preservation(
                net, anchor_net, live_for_awr, device, max_live_rows=8192
            )["live"]
            cast_r = float(ep_sp.get("live_cast_active13_ratio", 1.0))
            min_arch_r = float(ep_sp.get("live_min_archetype_cast_ratio", 1.0))
            feasible = (
                v_jsd <= cfg.awr_max_val_jsd
                and ll_drift_pct <= cfg.awr_max_val_ll_drift_pct
                and cast_r >= cfg.awr_min_live_cast_ratio
                and min_arch_r >= cfg.awr_min_live_archetype_cast_ratio
            )
            mean_awr = acc["awr"] / max(1, steps)
            mean_kl = acc["kl_live"] / max(1, steps)
            sel_obj = mean_awr + cfg.awr_kl_weight * mean_kl
            viol = (
                max(0.0, v_jsd - cfg.awr_max_val_jsd) * 100.0
                + max(0.0, ll_drift_pct - cfg.awr_max_val_ll_drift_pct)
                + max(0.0, cfg.awr_min_live_cast_ratio - cast_r) * 10.0
                + max(0.0, cfg.awr_min_live_archetype_cast_ratio - min_arch_r) * 10.0
            )
            if feasible and sel_obj < best_obj:
                best_obj = sel_obj
                best_epoch = epoch
                best_state = copy.deepcopy(net.state_dict())
            if viol < fallback_viol:
                fallback_viol = viol
                fallback_epoch = epoch
                fallback_state = copy.deepcopy(net.state_dict())

            rec = {
                "epoch": epoch,
                "loss_awr": round(mean_awr, 5),
                "kl_live_nats": round(mean_kl, 5),
                "val_ll_14": round(v_ll, 5),
                "val_ll_drift_pct": round(ll_drift_pct, 3),
                "val_jsd_14_bits": round(v_jsd, 5),
                "cast_r": round(cast_r, 4),
                "min_arch_r": round(min_arch_r, 4),
                "ok": feasible,
                "sec": round(time.monotonic() - ep_t0, 2),
            }
            history.append(rec)
            print(
                f"IQL-AWR Epoch {epoch}/{cfg.awr_epochs} | awr={rec['loss_awr']:.4f} "
                f"kl={rec['kl_live_nats']:.4f} val_ll={rec['val_ll_14']:.5f} "
                f"({rec['val_ll_drift_pct']:+.2f}%) jsd={rec['val_jsd_14_bits']:.5f} "
                f"cast_r={rec['cast_r']:.2f} ok={feasible}",
                flush=True,
            )
    finally:
        for h in hooks:
            h.remove()

    if best_state is not None:
        net.load_state_dict(best_state)
        chosen_epoch = best_epoch
        val_guard_passed = True
    else:
        net.load_state_dict(fallback_state)
        chosen_epoch = fallback_epoch
        val_guard_passed = False

    val_act, val_mv, val_tgt, val_ab = predict_dataset(net, val_off, device)
    final_cal = calibrate_on_validation(
        val_act,
        val_off["race_idx"].numpy(),
        val_off["action_label"].numpy(),
        val_off["prev_orders"].numpy(),
        val_off["weight"].numpy(),
    )
    final_val_eval = evaluate_predictions(val_off, val_act, val_mv, val_tgt, val_ab, final_cal)
    final_val_ll = float(final_val_eval["overall_14"]["log_loss"])
    final_val_jsd = float(final_val_eval["overall_14"]["jsd_14_bits"])
    final_ll_drift_pct = 100.0 * (final_val_ll - base_val_ll) / max(base_val_ll, 1e-6)
    live_probes = probe_live_sensitivity(net, live_for_awr, device, anchor_net=anchor_net)
    spell_pres = evaluate_spell_preservation(
        net,
        anchor_net,
        live_for_awr,
        device,
        val_off=val_off,
        val_act_logits=val_act,
        anchor_val_act_logits=base_val_act,
        val_cal=final_cal,
        anchor_cal=base_cal,
    )

    # 3. Re-fit & distill q_critic cleanly onto the polished actor's h2 embeddings!
    pol_live_h2, pol_live_logits = extract_h2_backbone(
        net, live_trans, device, return_action_logits=True
    )
    assert pol_live_logits is not None
    pol_off_h2 = pol_off_logits = pol_off_r = pol_off_a = pol_off_ret = pol_off_val = None
    if pro_ret_t is not None and pro_val_t is not None and bool((pro_val_t > 0.0).any().item()):
        valid_off_idx = torch.nonzero(pro_val_t > 0.0, as_tuple=False).squeeze(-1)
        max_off_critic = min(len(valid_off_idx), max(len(pol_live_h2), 650_000))
        gen = torch.Generator().manual_seed(cfg.seed)
        sel = valid_off_idx[torch.randperm(len(valid_off_idx), generator=gen)[:max_off_critic]]
        off_sub = {k: v[sel] for k, v in train_off.items() if isinstance(v, torch.Tensor) and len(v) == len(pro_ret_t)}
        pol_off_h2, pol_off_logits = extract_h2_backbone(
            net, off_sub, device, return_action_logits=True
        )
        pol_off_r = off_sub["race_idx"]
        pol_off_a = off_sub["action_label"]
        pol_off_ret = pro_ret_t[sel]
        pol_off_val = pro_val_t[sel]

    pq1, pq2, pv_net, p_critic_metrics = train_iql_hl_gauss_critic(
        pol_live_h2,
        pol_live_logits,
        live_trans,
        off_h2=pol_off_h2,
        off_race=pol_off_r,
        off_act=pol_off_a,
        off_ret=pol_off_ret,
        off_valid=pol_off_val,
        cfg=cfg,
        device=device,
    )
    distill_sources: list[tuple[Any, ...]] = [
        (pol_live_h2, live_trans["race_idx"], pol_live_logits)
    ]
    if pol_off_h2 is not None and pol_off_r is not None:
        distill_sources.append((pol_off_h2, pol_off_r, pol_off_logits))
    pq_export, p_distill_metrics = distill_q_critic(pq1, pq2, pv_net, distill_sources, cfg, device)
    pq_probes = probe_q_critic_behavior(net, pq_export, live_trans, device)

    awr_bundle = export_stage2_bundle(
        net,
        final_cal,
        worker_net,
        spell_thresholds=init_bundle.get("spell_thresholds"),
        worker_v2_raw=init_bundle.get("worker_policy_v2"),
    )
    awr_bundle["q_critic"] = pq_export.export_dict()
    awr_bundle["q_rerank"] = dict(q_rerank_cfg)

    awr_report = _write_bundle_artifacts(
        out_dir,
        awr_bundle,
        net,
        val_off,
        live_for_awr,
        offline_data_dir,
        {
            "variant": "v2.8a-awr",
            "elapsed_sec": round(time.monotonic() - t0, 2),
            "init_weights_path": str(init_weights_path),
            "init_weights_sha256": init_sha256,
            "kl_anchor_path": str(kl_anchor_path),
            "kl_anchor_sha256": anchor_sha256,
            "best_epoch": chosen_epoch,
            "val_guard_passed": val_guard_passed,
            "live_weight_norms": live_column_norms(net),
            "anchor_vs_stage2_validation": {
                "anchor_val_ll_14": round(base_val_ll, 5),
                "stage2_val_ll_14": round(final_val_ll, 5),
                "val_ll_drift_pct": round(final_ll_drift_pct, 3),
                "anchor_val_jsd_14_bits": round(base_val_jsd, 5),
                "stage2_val_jsd_14_bits": round(final_val_jsd, 5),
            },
            "config": asdict(cfg),
            "offline_split_audit": offline_audit,
            "live_transitions_summary": live_summary,
            "pro_returns_summary": pro_ret_summary,
            "critic_metrics": p_critic_metrics,
            "distill_metrics": p_distill_metrics,
            "q_behavior_probes": pq_probes,
            "live_sensitivity_probes": live_probes,
            "spell_preservation": spell_pres,
            "training_curve": history,
        },
        worker_data_dir=worker_data_dir,
        worker_v2_data_dir=worker_v2_data_dir,
    )
    print(
        f"Saved v2.8a-awr ({awr_report['model_size_bytes'] / 1024:.1f} KB, "
        f"sha={awr_report['model_sha256'][:12]}, val_jsd={final_val_jsd:.5f}, "
        f"ll_drift={final_ll_drift_pct:+.2f}%, "
        f"golden_diff={awr_report['golden_parity_max_abs_diff']:.2e})",
        flush=True,
    )
    return awr_report


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rollout-dirs", type=Path, nargs="+", required=True)
    parser.add_argument("--qrerank-out-dir", type=Path, default=None)
    parser.add_argument("--awr-out-dir", type=Path, default=None)
    parser.add_argument("--init-weights", type=Path, default=None)
    parser.add_argument("--kl-anchor", type=Path, default=DEFAULT_BASE_MODEL)
    parser.add_argument("--ref-model", type=Path, default=None)
    parser.add_argument("--g4-eval-live-npz", type=Path, default=None)
    parser.add_argument("--offline-data", type=Path, default=DEFAULT_OFFLINE_DATA)
    parser.add_argument("--worker-data-dir", type=Path, default=None)
    parser.add_argument("--worker-v2-data-dir", type=Path, default=None)
    parser.add_argument("--splits", type=Path, default=DEFAULT_SPLITS)
    parser.add_argument("--reserved", type=Path, default=RESERVED_PATH)
    parser.add_argument("--packs-dir", type=Path, default=DEFAULT_PACKS)
    parser.add_argument("--manifest", type=Path, default=DEFAULT_MANIFEST)
    parser.add_argument("--transitions-cache", type=Path, default=None)
    parser.add_argument("--extra-transitions-caches", type=Path, nargs="*", default=[])
    parser.add_argument("--extra-cache-max-rows", type=str, default="0")
    parser.add_argument("--pro-returns-cache", type=Path, default=None)
    parser.add_argument("--allow-synthetic", action="store_true")
    parser.add_argument("--build-transitions-only", action="store_true")
    parser.add_argument("--n-step", type=int, default=8)
    parser.add_argument("--death-loss-share", type=float, default=0.50)
    parser.add_argument("--reward-scale", type=float, default=1.50)
    parser.add_argument("--hidden-dim", type=int, default=Q_CRITIC_HIDDEN_DIM)
    parser.add_argument("--loop-steps", type=int, default=1)
    parser.add_argument("--loop-mid-dim", type=int, default=0)
    parser.add_argument("--use-step-emb", action="store_true")
    parser.add_argument("--teacher-hidden-dim", type=int, default=0)
    parser.add_argument("--teacher-loop-mid-dim", type=int, default=0)
    parser.add_argument("--critic-epochs", type=int, default=25)
    parser.add_argument("--critic-batch-size", type=int, default=1024)
    parser.add_argument("--critic-lr", type=float, default=1e-3)
    parser.add_argument("--distill-epochs", type=int, default=24)
    parser.add_argument("--distill-batch-size", type=int, default=2048)
    parser.add_argument("--distill-lr", type=float, default=2e-3)
    parser.add_argument("--awr-epochs", type=int, default=5)
    parser.add_argument("--awr-lr", type=float, default=1.5e-4)
    parser.add_argument("--awr-live-lr-mult", type=float, default=4.0)
    parser.add_argument("--awr-noop-weight-share", type=float, default=0.32)
    parser.add_argument("--awr-bc-weight", type=float, default=1.0)
    parser.add_argument("--awr-kl-weight", type=float, default=0.35)
    parser.add_argument("--awr-kl-target-weight", type=float, default=0.0)
    parser.add_argument("--awr-cast-kl-mult", type=float, default=4.0)
    parser.add_argument("--awr-retreat-kl-mult", type=float, default=0.0)
    parser.add_argument("--live-norm-cap-ratio", type=float, default=0.0)
    parser.add_argument("--holdout-primary-live-frac", type=float, default=0.0)
    parser.add_argument("--target-mean-loops", type=float, default=0.0)
    parser.add_argument("--max-fixedpt-eps", type=float, default=0.0)
    parser.add_argument("--live-kl-anchor-ref", action="store_true")
    parser.add_argument("--calibrate-spell-thresholds-vs-ref", action="store_true")
    parser.add_argument("--retrain-worker-v2", action="store_true")
    parser.add_argument("--worker-v2-stack-boost", type=float, default=5.0)
    parser.add_argument("--worker-v2-wvw-flee-boost", type=float, default=1.0)
    parser.add_argument("--worker-v2-wvw-escape-boost", type=float, default=1.0)
    parser.add_argument("--cpu-threads", type=int, default=4)
    parser.add_argument("--no-awr-per-race-norm", action="store_true")
    parser.add_argument("--cql-ood-alpha", type=float, default=0.02)
    parser.add_argument("--cql-include-cast-ood", action="store_true")
    parser.add_argument("--awr-max-val-jsd", type=float, default=0.015)
    parser.add_argument("--awr-max-val-ll-drift-pct", type=float, default=1.5)
    parser.add_argument("--pro-return-workers", type=int, default=4)
    parser.add_argument("--rerank-beta", type=float, default=0.50)
    parser.add_argument("--rerank-beta-by-race", type=str, default=None)
    parser.add_argument("--expectile-tau", type=float, default=0.70)
    parser.add_argument("--offline-critic-weight", type=float, default=0.50)
    parser.add_argument("--seed", type=int, default=2026)
    parser.add_argument("--device", default="auto")
    args = parser.parse_args()

    bbr: tuple[float, float, float] | None = None
    if args.rerank_beta_by_race:
        parts = [float(p.strip()) for p in args.rerank_beta_by_race.split(",")]
        if len(parts) != 3:
            raise ValueError(f"--rerank-beta-by-race must have 3 floats, got {args.rerank_beta_by_race!r}")
        bbr = (parts[0], parts[1], parts[2])

    if args.cpu_threads > 0:
        torch.set_num_threads(int(args.cpu_threads))
    cfg = IQLConfig(
        n_step=args.n_step,
        death_loss_share=args.death_loss_share,
        reward_scale=args.reward_scale,
        hidden_dim=args.hidden_dim,
        loop_steps=args.loop_steps,
        loop_mid_dim=args.loop_mid_dim,
        use_step_emb=args.use_step_emb,
        teacher_hidden_dim=args.teacher_hidden_dim,
        teacher_loop_mid_dim=args.teacher_loop_mid_dim,
        critic_epochs=args.critic_epochs,
        critic_batch_size=args.critic_batch_size,
        critic_lr=args.critic_lr,
        distill_epochs=args.distill_epochs,
        distill_batch_size=args.distill_batch_size,
        distill_lr=args.distill_lr,
        awr_epochs=args.awr_epochs,
        awr_lr=args.awr_lr,
        awr_live_lr_mult=args.awr_live_lr_mult,
        awr_noop_weight_share=args.awr_noop_weight_share,
        awr_bc_weight=args.awr_bc_weight,
        awr_kl_weight=args.awr_kl_weight,
        awr_kl_target_weight=args.awr_kl_target_weight,
        awr_cast_kl_mult=args.awr_cast_kl_mult,
        awr_retreat_kl_mult=args.awr_retreat_kl_mult,
        awr_per_race_norm=not args.no_awr_per_race_norm,
        cql_ood_alpha=args.cql_ood_alpha,
        cql_ood_exclude_cast=not args.cql_include_cast_ood,
        awr_max_val_jsd=args.awr_max_val_jsd,
        awr_max_val_ll_drift_pct=args.awr_max_val_ll_drift_pct,
        live_norm_cap_ratio=args.live_norm_cap_ratio,
        holdout_primary_live_frac=args.holdout_primary_live_frac,
        target_mean_loops=args.target_mean_loops,
        max_fixedpt_eps=args.max_fixedpt_eps,
        live_kl_anchor_ref=args.live_kl_anchor_ref,
        calibrate_spell_thresholds_vs_ref=args.calibrate_spell_thresholds_vs_ref,
        retrain_worker_v2=args.retrain_worker_v2,
        worker_v2_stack_boost=args.worker_v2_stack_boost,
        worker_v2_wvw_flee_boost=args.worker_v2_wvw_flee_boost,
        worker_v2_wvw_escape_boost=args.worker_v2_wvw_escape_boost,
        pro_return_workers=args.pro_return_workers,
        rerank_beta=args.rerank_beta,
        rerank_beta_by_race=bbr,
        expectile_tau=args.expectile_tau,
        offline_critic_weight=args.offline_critic_weight,
        seed=args.seed,
    )
    if args.build_transitions_only:
        if args.transitions_cache is None:
            raise ValueError("--build-transitions-only requires --transitions-cache")
        live_t, live_sum = build_live_transitions(
            args.rollout_dirs,
            splits_path=args.splits,
            reserved_path=args.reserved,
            config=cfg,
            allow_synthetic=args.allow_synthetic,
        )
        save_transitions_cache(args.transitions_cache, live_t, live_sum)
        print(
            f"Saved transitions cache {args.transitions_cache}: "
            f"rows={live_sum['rows_total']:,}, dims={live_sum['feature_dims']}, "
            f"by_race={live_sum['rows_by_race']}",
            flush=True,
        )
        return
    if (args.qrerank_out_dir is None and args.awr_out_dir is None) or args.init_weights is None:
        raise ValueError(
            "--init-weights and at least one of --qrerank-out-dir / --awr-out-dir are required"
        )
    raw_caps = [int(p.strip()) for p in str(args.extra_cache_max_rows).split(",") if p.strip()]
    extra_caps: int | list[int] = raw_caps[0] if len(raw_caps) <= 1 else raw_caps

    run_iql_pipeline(
        args.rollout_dirs,
        args.qrerank_out_dir,
        awr_out_dir=args.awr_out_dir,
        init_weights_path=args.init_weights,
        kl_anchor_path=args.kl_anchor,
        ref_bundle_path=args.ref_model,
        g4_eval_live_path=args.g4_eval_live_npz,
        offline_data_dir=args.offline_data,
        worker_data_dir=args.worker_data_dir,
        worker_v2_data_dir=args.worker_v2_data_dir,
        splits_path=args.splits,
        reserved_path=args.reserved,
        packs_dir=args.packs_dir,
        manifest_path=args.manifest,
        transitions_cache_path=args.transitions_cache,
        extra_transitions_caches=args.extra_transitions_caches,
        extra_cache_max_rows=extra_caps,
        pro_returns_cache_path=args.pro_returns_cache,
        allow_synthetic=args.allow_synthetic,
        config=cfg,
        device_str=args.device,
    )


if __name__ == "__main__":
    main()
