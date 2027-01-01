"""Train & export Looped ROA-Star + IQL Macro Meta-Controller (`macro_meta_v1.json` / `macro_meta_v3.json`).

Supports BOTH:
  - Contract B (`schema=1`, `pro-macro-meta-v1`, `D=48`, ~45.9 KB): backward-compatible W08B bundle.
  - Contract C (`schema=3`, `pro-macro-meta-v3`, `D=60`, ~65 KB): W09 full-coverage bundle with:
      * 48 base features (real non-cosmetic SUpgradeEvent `upgrades_cnt`, >=190 supply fixes)
      * 8 endgame features (`48..55`) + 4 tactical structure/transit features (`56..59`)
      * Dedicated post-exit strategic coda (`strat_fc -> strat_ln -> ReLU`) driving 3 multi-label heads:
          - `research_head [7]` (60s lookahead Pro Research Priority)
          - `comp_head [8]` (90s lookahead race-masked Pro Composition Counter)
          - `endgame_head [5]` (60s lookahead endgame-masked Post-200/200 Intent)
      * Mild power-law `pos_weight` during training + validation `(temp, bias)` calibration with bias
        absorbed directly into `head.bias` (high rare-class AUROC AND low ECE with zero schema bloat).
      * Endgame `sample_weight` (`2.5` for `supply >= 185` or `tick >= 20160`) strictly on train;
        unweighted validation across `val_all`, `val_pro`, `val_aiarena`, `val_endgame`, and
        `val_aiarena_domain_masked`.
      * Optional `step_emb` (`[max_loops, d]`) and optional latent fixed-point exit (`fixedpt_eps`).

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
SCHEMA_NAME_V1 = "pro-macro-meta-v1"
FEATURE_DIM_V1 = 48

SCHEMA_VERSION_V3 = 3
SCHEMA_NAME_V3 = "pro-macro-meta-v3"
FEATURE_DIM_V3 = 60

SCHEMA_VERSION_V4 = 4
SCHEMA_NAME_V4 = "pro-macro-meta-v4"
FEATURE_DIM_V4 = 74

SCHEMA_VERSION_V5 = 5
SCHEMA_NAME_V5 = "pro-macro-meta-v5"
FEATURE_DIM_V5 = 90

SCHEMA_VERSION_V6 = 6
SCHEMA_NAME_V6 = "pro-macro-meta-v6"
FEATURE_DIM_V6 = 98

SCHEMA_VERSION_V7 = 7
SCHEMA_NAME_V7 = "pro-macro-meta-v7"
FEATURE_DIM_V7 = 109

SCHEMA_VERSION_V8 = 8
SCHEMA_NAME_V8 = "pro-macro-meta-v8"
FEATURE_DIM_V8 = 114

SCHEMA_VERSION_V9 = 9
SCHEMA_NAME_V9 = "pro-macro-meta-v9"
FEATURE_DIM_V9 = 123

NUM_MATCHUPS = 9
MATCHUP_NAMES_V9: tuple[str, ...] = (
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
MATCHUP_COL_START_V9 = 114
MATCHUP_COL_END_V9 = 123

POSTURE_BRANCH_LAG_LOOPS = 336
POSTURE_DWELL_SCALE_LOOPS = 4032.0
PREV_POSTURE_COL_START = 103
PREV_POSTURE_COL_END = 109
V8_FIGHT_COND_COL_START = 109
V8_FIGHT_COND_COL_END = 114


def _matchup_idx_from_x_row(x: np.ndarray) -> int:
    """Return canonical matchup index 0..8 (TvT..ZvZ) from v9 cols 114..122, or -1 if unrevealed."""
    if len(x) < MATCHUP_COL_END_V9:
        return -1
    sl = x[MATCHUP_COL_START_V9:MATCHUP_COL_END_V9]
    idx = int(np.argmax(sl))
    return idx if float(sl[idx]) > 0.5 else -1


def _matchup_indices_from_x(x_all: np.ndarray) -> np.ndarray:
    """Vectorized canonical matchup index 0..8 (TvT..ZvZ) from v9 cols 114..122, or -1 if unrevealed."""
    n = len(x_all)
    if x_all.ndim != 2 or x_all.shape[1] < MATCHUP_COL_END_V9:
        return np.full((n,), -1, dtype=np.int64)
    sl = x_all[:, MATCHUP_COL_START_V9:MATCHUP_COL_END_V9]
    idx = np.argmax(sl, axis=1).astype(np.int64)
    mx = np.max(sl, axis=1)
    return np.where(mx > 0.5, idx, -1).astype(np.int64)

NUM_PHASE_BUCKETS = 4
PHASE_BUCKET_BOUNDS: tuple[tuple[int, int], ...] = (
    (0, 6720),
    (6720, 13440),
    (13440, 20160),
    (20160, 10**9),
)


def _phase_bucket_from_log_tick(log_tick: float) -> int:
    """Map feature col 7 (`log1p(tick / 1344.0) / 3.0`) to 0..3 (`0-5m/5-10m/10-15m/15m+`)."""
    tick_est = int(round(1344.0 * math.expm1(3.0 * float(log_tick))))
    for b, (lo, hi) in enumerate(PHASE_BUCKET_BOUNDS):
        if lo <= tick_est < hi:
            return b
    return NUM_PHASE_BUCKETS - 1


def _phase_buckets_array(ticks: np.ndarray | None, x_raw: np.ndarray) -> np.ndarray:
    if ticks is not None:
        tk = np.asarray(ticks, dtype=np.int64)
    else:
        tk = np.rint(1344.0 * np.expm1(3.0 * x_raw[:, 7].astype(np.float64))).astype(np.int64)
    out = np.full((len(tk),), NUM_PHASE_BUCKETS - 1, dtype=np.int64)
    for b, (lo, hi) in enumerate(PHASE_BUCKET_BOUNDS):
        out[(tk >= lo) & (tk < hi)] = b
    return out

# Backward-compatible aliases imported by tests
SCHEMA_VERSION = SCHEMA_VERSION_V1
SCHEMA_NAME = SCHEMA_NAME_V1
FEATURE_DIM = FEATURE_DIM_V1

STEP_LOOPS = 112
NUM_POSTURES = 5
NUM_THREATS = 2
NUM_INTENTS = 7
NUM_RESEARCH = 7
NUM_RESEARCH_V5 = 8
NUM_COMP = 8
NUM_COMP_V4 = 17
NUM_COMP_V5 = 25
NUM_ENDGAME = 5
DEFAULT_NUM_INTEL_V4 = 8
DEFAULT_NUM_INTEL_V5 = 9
DEFAULT_NUM_ECO_TARGETS_V4 = 4
DEFAULT_NUM_ECO_TARGETS_V7 = 7
ECO_TARGET_CLAMP_MAX = 2.0
LN_EPS = 1e-5

DEFAULT_RESEARCH_NAMES: tuple[str, ...] = (
    "core_unit_upgrade",
    "atk_arm_1",
    "atk_arm_2_3",
    "splash_tech",
    "air_aa_tech",
    "detect_tech",
    "hive_t3_tech",
)
DEFAULT_RESEARCH_NAMES_V5: tuple[str, ...] = (
    *DEFAULT_RESEARCH_NAMES,
    "overlord_speed",
)
DEFAULT_COMP_NAMES: tuple[str, ...] = (
    "ghost_emp",
    "viking_aa",
    "widow_mine",
    "ht_storm_archon",
    "warp_prism",
    "baneling",
    "corruptor_aa",
    "viper_ultra",
)
DEFAULT_COMP_NAMES_V4: tuple[str, ...] = (
    *DEFAULT_COMP_NAMES,
    "liberator",
    "battlecruiser",
    "raven",
    "disruptor",
    "tempest_carrier",
    "oracle",
    "lurker",
    "broodlord",
    "infestor",
)
DEFAULT_COMP_NAMES_V5: tuple[str, ...] = (
    *DEFAULT_COMP_NAMES_V4,
    "hellion",
    "cyclone",
    "marauder",
    "adept",
    "stalker",
    "colossus",
    "phoenix",
    "hydralisk",
)
DEFAULT_ENDGAME_NAMES: tuple[str, ...] = (
    "TRIM_WORKERS",
    "REMAX_INFRA",
    "STATIC_ANCHOR",
    "TECH_SWITCH",
    "STARVE_MAP_SPLIT",
)
DEFAULT_INTEL_NAMES: tuple[str, ...] = (
    "orbital_info_scan",
    "changeling_drop",
    "hallucinate_scout",
    "observer_or_overseer_recon",
    "sensor_tower_or_raven_vision",
    "adept_shade_or_oracle_recon",
    "spotter_unit_patrol",
    "vision_perimeter_spread",
)
DEFAULT_INTEL_NAMES_V5: tuple[str, ...] = (
    *DEFAULT_INTEL_NAMES,
    "terran_spotter_depot",
)
DEFAULT_ECO_TARGET_NAMES: tuple[str, ...] = (
    "target_active_mining_bases_norm",
    "target_workers_norm",
    "target_active_gas_geysers_norm",
    "target_orbitals_plus_pf_norm",
)
DEFAULT_ECO_TARGET_NAMES_V7: tuple[str, ...] = (
    *DEFAULT_ECO_TARGET_NAMES,
    "target_prod_sites_norm",
    "target_zerg_hatcheries_norm",
    "target_zerg_queens_norm",
)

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

# Domain-specific telemetry columns (minerals_k=11, gas_k=12, upgrades_cnt=22,
# floating_minerals=44, sup_block=45).
DOMAIN_MASK_COLS = (11, 12, 22, 44, 45)
DOMAIN_PRO_DEFAULTS = (0.2, 0.1, 0.0, 0.0, 0.0)
ENEMY_RACE_COLS = (3, 4, 5)
ENEMY_RACE_KNOWN_COL_V5 = 88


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
    if len(y_true) == 0:
        return 0.0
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
    if len(y_true) == 0:
        return 0.0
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


def expectile_loss(
    diff: torch.Tensor, tau: float = 0.70, sample_weight: torch.Tensor | None = None
) -> torch.Tensor:
    w = torch.where(diff < 0.0, 1.0 - tau, tau) * diff.square()
    if sample_weight is not None:
        return (w * sample_weight).sum() / sample_weight.sum().clamp_min(1e-6)
    return w.mean()


def kl_div_probs(p_cur: torch.Tensor, p_prev: torch.Tensor) -> torch.Tensor:
    """Exact Contract B/C KL(p_cur || p_prev) in nats with 1e-7 floor."""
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
    """Exact Contract B (`schema=1, D=48`), C (`schema=3, D=60`), W11 (`schema=4, D=74`), and W16 (`schema=5, D=90`)."""

    def __init__(
        self,
        *,
        feature_dim: int = FEATURE_DIM_V1,
        d: int = 28,
        loop_mid_dim: int = 20,
        max_loops: int = 4,
        pol_h: int = 20,
        strat_h: int = 0,
        num_research: int = NUM_RESEARCH,
        num_comp: int = NUM_COMP,
        num_intel: int = 0,
        num_eco_targets: int = 0,
        crit_h: int = 20,
        use_step_emb: bool = False,
        dropout: float = 0.18,
    ) -> None:
        super().__init__()
        self.feature_dim = int(feature_dim)
        self.d = int(d)
        self.loop_mid_dim = int(loop_mid_dim)
        self.max_loops = max(1, int(max_loops))
        self.pol_h = int(pol_h)
        self.strat_h = int(strat_h)
        self.num_research = int(num_research)
        self.num_comp = int(num_comp)
        self.num_intel = int(num_intel)
        self.num_eco_targets = int(num_eco_targets)
        self.crit_h = int(crit_h)
        self.use_step_emb = bool(use_step_emb)

        self.pre_fc = nn.Linear(self.feature_dim, self.d)
        self.pre_ln = nn.LayerNorm(self.d, eps=LN_EPS)

        self.core_ln = nn.LayerNorm(self.d, eps=LN_EPS)
        self.core_fc1 = nn.Linear(self.d, self.loop_mid_dim)
        self.core_fc2 = nn.Linear(self.loop_mid_dim, self.d)
        nn.init.normal_(self.core_fc2.weight, mean=0.0, std=0.02)
        nn.init.zeros_(self.core_fc2.bias)

        self.step_emb: nn.Parameter | None = (
            nn.Parameter(torch.zeros(self.max_loops, self.d)) if self.use_step_emb else None
        )
        if self.step_emb is not None:
            nn.init.normal_(self.step_emb, mean=0.0, std=0.02)

        self.drop = nn.Dropout(dropout)
        self.posture_head = nn.Linear(self.d, NUM_POSTURES)
        self.threat_head = nn.Linear(self.d, NUM_THREATS)

        z_dim = self.d + NUM_POSTURES + NUM_THREATS
        self.policy_fc = nn.Linear(z_dim, self.pol_h)
        self.policy_ln = nn.LayerNorm(self.pol_h, eps=LN_EPS)
        self.intent_head = nn.Linear(self.pol_h, NUM_INTENTS)

        if self.strat_h > 0:
            self.strat_fc: nn.Linear | None = nn.Linear(z_dim, self.strat_h)
            self.strat_ln: nn.LayerNorm | None = nn.LayerNorm(self.strat_h, eps=LN_EPS)
            self.research_head: nn.Linear | None = nn.Linear(self.strat_h, self.num_research)
            self.comp_head: nn.Linear | None = nn.Linear(self.strat_h, self.num_comp)
            self.endgame_head: nn.Linear | None = nn.Linear(self.strat_h, NUM_ENDGAME)
            self.intel_head: nn.Linear | None = (
                nn.Linear(self.strat_h, self.num_intel) if self.num_intel > 0 else None
            )
            self.eco_head: nn.Linear | None = (
                nn.Linear(self.strat_h, self.num_eco_targets)
                if self.num_eco_targets > 0
                else None
            )
        else:
            self.strat_fc = None
            self.strat_ln = None
            self.research_head = None
            self.comp_head = None
            self.endgame_head = None
            self.intel_head = None
            self.eco_head = None

        self.critic_fc = nn.Linear(z_dim, self.crit_h)
        self.critic_ln = nn.LayerNorm(self.crit_h, eps=LN_EPS)
        self.q_head = nn.Linear(self.crit_h, NUM_INTENTS)
        self.v_head = nn.Linear(self.crit_h, 1)

    def forward_steps(
        self, x_norm: torch.Tensor, *, n_loops: int | None = None
    ) -> list[tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]]:
        steps = self.max_loops if n_loops is None else max(1, int(n_loops))
        x_inj = F.relu(self.pre_ln(self.pre_fc(x_norm)))
        h = x_inj
        outs: list[tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]] = []
        for s in range(steps):
            u_in = h + x_inj
            if self.step_emb is not None:
                idx = min(s, self.step_emb.size(0) - 1)
                u_in = u_in + self.step_emb[idx].unsqueeze(0)
            u = self.core_ln(u_in)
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

    def strat_from_z(
        self, z: torch.Tensor
    ) -> tuple[torch.Tensor, torch.Tensor, torch.Tensor]:
        assert (
            self.strat_fc is not None
            and self.strat_ln is not None
            and self.research_head is not None
            and self.comp_head is not None
            and self.endgame_head is not None
        )
        hs = self.drop(F.relu(self.strat_ln(self.strat_fc(z))))
        return self.research_head(hs), self.comp_head(hs), self.endgame_head(hs)

    def strat_and_intel_from_z(
        self, z: torch.Tensor
    ) -> tuple[
        torch.Tensor,
        torch.Tensor,
        torch.Tensor,
        torch.Tensor | None,
        torch.Tensor | None,
    ]:
        assert (
            self.strat_fc is not None
            and self.strat_ln is not None
            and self.research_head is not None
            and self.comp_head is not None
            and self.endgame_head is not None
        )
        hs = self.drop(F.relu(self.strat_ln(self.strat_fc(z))))
        il = self.intel_head(hs) if self.intel_head is not None else None
        ec = self.eco_head(hs) if self.eco_head is not None else None
        return self.research_head(hs), self.comp_head(hs), self.endgame_head(hs), il, ec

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
    """Validate Contract B/C/W11/W16/W21 (`schema=1,3,4,5,6`) macro_meta JSON bundle."""
    schema = bundle.get("schema")
    name = bundle.get("name")
    is_v6 = False
    if schema == SCHEMA_VERSION_V1 and name == SCHEMA_NAME_V1:
        exp_dim = FEATURE_DIM_V1
        has_strat = False
        has_v4_heads = False
        is_v5 = False
    elif schema == SCHEMA_VERSION_V3 and name == SCHEMA_NAME_V3:
        exp_dim = FEATURE_DIM_V3
        has_strat = True
        has_v4_heads = False
        is_v5 = False
    elif schema == SCHEMA_VERSION_V4 and name == SCHEMA_NAME_V4:
        exp_dim = FEATURE_DIM_V4
        has_strat = True
        has_v4_heads = True
        is_v5 = False
    elif schema == SCHEMA_VERSION_V5 and name == SCHEMA_NAME_V5:
        exp_dim = FEATURE_DIM_V5
        has_strat = True
        has_v4_heads = True
        is_v5 = True
    elif schema == SCHEMA_VERSION_V6 and name == SCHEMA_NAME_V6:
        exp_dim = FEATURE_DIM_V6
        has_strat = True
        has_v4_heads = True
        is_v5 = True
        is_v6 = True
    elif schema == SCHEMA_VERSION_V7 and name == SCHEMA_NAME_V7:
        exp_dim = FEATURE_DIM_V7
        has_strat = True
        has_v4_heads = True
        is_v5 = True
        is_v6 = True
    elif schema == SCHEMA_VERSION_V8 and name == SCHEMA_NAME_V8:
        exp_dim = FEATURE_DIM_V8
        has_strat = True
        has_v4_heads = True
        is_v5 = True
        is_v6 = True
    elif schema == SCHEMA_VERSION_V9 and name == SCHEMA_NAME_V9:
        exp_dim = FEATURE_DIM_V9
        has_strat = True
        has_v4_heads = True
        is_v5 = True
        is_v6 = True
    else:
        raise ValueError(f"unexpected macro_meta schema={schema!r} name={name!r}")
    is_v9 = schema == SCHEMA_VERSION_V9
    if is_v9:
        if list(bundle.get("matchup_names", ())) != list(MATCHUP_NAMES_V9):
            raise ValueError(f"schema=9 requires canonical matchup_names={list(MATCHUP_NAMES_V9)}")

    if int(bundle.get("step_loops", 0)) != STEP_LOOPS:
        raise ValueError(f"step_loops must be {STEP_LOOPS}")
    if int(bundle.get("feature_dim", 0)) != exp_dim:
        raise ValueError(f"feature_dim must be {exp_dim}")
    if len(bundle.get("feature_names", ())) != exp_dim:
        raise ValueError("feature_names length mismatch")
    if len(bundle.get("posture_names", ())) != NUM_POSTURES:
        raise ValueError("posture_names length mismatch")
    if len(bundle.get("threat_names", ())) != NUM_THREATS:
        raise ValueError("threat_names length mismatch")
    if len(bundle.get("intent_names", ())) != NUM_INTENTS:
        raise ValueError("intent_names length mismatch")
    num_research = 0
    num_comp = 0
    num_intel = 0
    num_eco = 0
    if has_strat:
        num_research = len(bundle.get("research_names", ()))
        if (not is_v5 and num_research != NUM_RESEARCH) or (is_v5 and num_research < NUM_RESEARCH):
            raise ValueError(f"research_names length mismatch: {num_research}")
        num_comp = len(bundle.get("comp_names", ()))
        if (not has_v4_heads and num_comp != NUM_COMP) or (has_v4_heads and num_comp < NUM_COMP):
            raise ValueError(f"comp_names length mismatch: {num_comp}")
        if len(bundle.get("endgame_names", ())) != NUM_ENDGAME:
            raise ValueError("endgame_names length mismatch")
    if has_v4_heads:
        num_intel = len(bundle.get("intel_names", ()))
        if num_intel < 1:
            raise ValueError(f"schema={schema} requires non-empty intel_names")
        num_eco = len(bundle.get("eco_target_names", ()))
        if num_eco < 1:
            raise ValueError(f"schema={schema} requires non-empty eco_target_names")

    dims = bundle["dims"]
    d = int(dims["d"])
    mid = int(dims["loop_mid_dim"])
    max_loops = int(dims["max_loops"])
    pol_h = int(dims["pol_h"])
    crit_h = int(dims["crit_h"])
    strat_h = int(dims.get("strat_h", 0))
    if min(d, mid, max_loops, pol_h, crit_h) < 1:
        raise ValueError(f"invalid dims: {dims}")
    if has_strat and strat_h < 1:
        raise ValueError(f"schema={schema} requires positive strat_h: {dims}")
    if has_v4_heads:
        if is_v5 and int(dims.get("num_research", 0)) != num_research:
            raise ValueError(f"dims.num_research mismatch with research_names ({num_research}): {dims}")
        if int(dims.get("num_comp", 0)) != num_comp:
            raise ValueError(f"dims.num_comp mismatch with comp_names ({num_comp}): {dims}")
        if int(dims.get("num_intel", 0)) != num_intel:
            raise ValueError(f"dims.num_intel mismatch with intel_names ({num_intel}): {dims}")
        if int(dims.get("num_eco_targets", 0)) != num_eco:
            raise ValueError(
                f"dims.num_eco_targets mismatch with eco_target_names ({num_eco}): {dims}"
            )
    z_dim = d + NUM_POSTURES + NUM_THREATS

    ae = bundle["adaptive_exit"]
    if float(ae["kl_thresh"]) < 0.0 or not (1 <= int(ae["min_loops"]) <= max_loops):
        raise ValueError(f"invalid adaptive_exit: {ae}")
    if float(ae.get("fixedpt_eps", 0.0)) < 0.0:
        raise ValueError(f"invalid adaptive_exit.fixedpt_eps: {ae}")

    norm = bundle["norm"]
    if np.asarray(norm["mean"]).shape != (exp_dim,) or np.asarray(norm["inv_std"]).shape != (exp_dim,):
        raise ValueError("norm shape mismatch")

    w = bundle["weights"]
    lin_shapes = {
        "pre_fc": (d, exp_dim),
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
    ln_shapes = {"pre_ln": d, "core_ln": d, "policy_ln": pol_h, "critic_ln": crit_h}
    if has_strat:
        lin_shapes.update(
            {
                "strat_fc": (strat_h, z_dim),
                "research_head": (num_research, strat_h),
                "comp_head": (num_comp, strat_h),
                "endgame_head": (NUM_ENDGAME, strat_h),
            }
        )
        ln_shapes["strat_ln"] = strat_h
    if has_v4_heads:
        lin_shapes["intel_head"] = (num_intel, strat_h)
        lin_shapes["eco_head"] = (num_eco, strat_h)

    for key, (r_o, c_i) in lin_shapes.items():
        if np.asarray(w[key]["w"]).shape != (r_o, c_i) or np.asarray(w[key]["b"]).shape != (r_o,):
            raise ValueError(f"weights.{key} shape mismatch")
    for key, dim in ln_shapes.items():
        if np.asarray(w[key]["w"]).shape != (dim,) or np.asarray(w[key]["b"]).shape != (dim,):
            raise ValueError(f"weights.{key} shape mismatch")
    if w.get("step_emb") is not None and np.asarray(w["step_emb"]).shape != (max_loops, d):
        raise ValueError("weights.step_emb shape mismatch")

    cal = bundle["calibration"]
    if float(cal["posture_temp"]) <= 0.0 or float(cal["intent_temp"]) <= 0.0:
        raise ValueError(f"invalid calibration temperatures: {cal}")
    if len(cal["threat_temps"]) != NUM_THREATS or any(float(t) <= 0.0 for t in cal["threat_temps"]):
        raise ValueError(f"invalid calibration.threat_temps: {cal}")
    if has_strat:
        cal_checks = [
            ("research_temps", num_research),
            ("comp_temps", num_comp),
            ("endgame_temps", NUM_ENDGAME),
        ]
        if has_v4_heads:
            cal_checks.append(("intel_temps", num_intel))
        for k, exp_n in cal_checks:
            vals = cal.get(k, ())
            if len(vals) != exp_n or any(float(t) <= 0.0 for t in vals):
                raise ValueError(f"invalid calibration.{k}: {vals}")
    if is_v6:
        for pk in ("phase_posture_temps", "phase_intent_temps"):
            pvals = cal.get(pk, ())
            if len(pvals) != NUM_PHASE_BUCKETS or any(float(t) <= 0.0 for t in pvals):
                raise ValueError(f"invalid calibration.{pk}: {pvals}")
        for pk, ncols in (
            ("phase_threat_temps", NUM_THREATS),
            ("phase_research_temps", num_research),
            ("phase_comp_temps", num_comp),
            ("phase_endgame_temps", NUM_ENDGAME),
            ("phase_intel_temps", num_intel),
        ):
            arr = np.asarray(cal.get(pk, ()), dtype=np.float32)
            if arr.shape != (NUM_PHASE_BUCKETS, ncols) or bool((arr <= 0.0).any()):
                raise ValueError(f"invalid calibration.{pk} shape={arr.shape}")
        for bk, ncols in (
            ("phase_research_biases", num_research),
            ("phase_comp_biases", num_comp),
            ("phase_endgame_biases", NUM_ENDGAME),
            ("phase_intel_biases", num_intel),
        ):
            arr = np.asarray(cal.get(bk, ()), dtype=np.float32)
            if arr.shape != (NUM_PHASE_BUCKETS, ncols) or not bool(np.isfinite(arr).all()):
                raise ValueError(f"invalid calibration.{bk} shape={arr.shape}")
        for ck, exp_n in (
            ("comp_base_rates", num_comp),
            ("comp_calibrated_thresholds", num_comp),
            ("threat_base_rates", NUM_THREATS),
        ):
            vals = cal.get(ck, ())
            if len(vals) != exp_n or any(not (0.0 <= float(v) <= 1.0) for v in vals):
                raise ValueError(f"invalid calibration.{ck}: {vals}")
    if is_v9:
        for mk in ("matchup_posture_temps", "matchup_intent_temps"):
            mvals = cal.get(mk, ())
            if len(mvals) != NUM_MATCHUPS or any(float(t) <= 0.0 for t in mvals):
                raise ValueError(f"invalid calibration.{mk}: {mvals}")
        for mk, ncols in (
            ("matchup_threat_temps", NUM_THREATS),
            ("matchup_research_temps", num_research),
            ("matchup_comp_temps", num_comp),
            ("matchup_endgame_temps", NUM_ENDGAME),
            ("matchup_intel_temps", num_intel),
        ):
            arr = np.asarray(cal.get(mk, ()), dtype=np.float32)
            if arr.shape != (NUM_MATCHUPS, ncols) or bool((arr <= 0.0).any()) or not bool(np.isfinite(arr).all()):
                raise ValueError(f"invalid calibration.{mk} shape={arr.shape}")
        for bk, ncols in (
            ("matchup_research_biases", num_research),
            ("matchup_comp_biases", num_comp),
            ("matchup_endgame_biases", NUM_ENDGAME),
            ("matchup_intel_biases", num_intel),
        ):
            arr = np.asarray(cal.get(bk, ()), dtype=np.float32)
            if arr.shape != (NUM_MATCHUPS, ncols) or not bool(np.isfinite(arr).all()):
                raise ValueError(f"invalid calibration.{bk} shape={arr.shape}")
        for rk, ncols in (
            ("matchup_comp_base_rates", num_comp),
            ("matchup_comp_calibrated_thresholds", num_comp),
            ("matchup_threat_base_rates", NUM_THREATS),
        ):
            arr = np.asarray(cal.get(rk, ()), dtype=np.float32)
            if (
                arr.shape != (NUM_MATCHUPS, ncols)
                or not bool(np.isfinite(arr).all())
                or bool(((arr < 0.0) | (arr > 1.0)).any())
            ):
                raise ValueError(f"invalid calibration.{rk} shape={arr.shape}")

    qr = bundle["q_rerank"]
    if float(qr["beta"]) < 0.0 or not (0.0 <= float(qr["min_pro_prob"]) <= 1.0) or float(qr["q_clip"]) <= 0.0:
        raise ValueError(f"invalid q_rerank: {qr}")


def load_macro_net_from_bundle(bundle: dict[str, Any]) -> LoopedMacroMetaNet:
    """Hydrate LoopedMacroMetaNet from a validated Contract B/C/W11/W16/W21 JSON bundle."""
    validate_macro_bundle(bundle)
    dims = bundle["dims"]
    w = bundle["weights"]
    schema = bundle["schema"]
    has_strat = schema in (
        SCHEMA_VERSION_V3,
        SCHEMA_VERSION_V4,
        SCHEMA_VERSION_V5,
        SCHEMA_VERSION_V6,
        SCHEMA_VERSION_V7,
        SCHEMA_VERSION_V8,
        SCHEMA_VERSION_V9,
    )
    has_v4_heads = schema in (
        SCHEMA_VERSION_V4,
        SCHEMA_VERSION_V5,
        SCHEMA_VERSION_V6,
        SCHEMA_VERSION_V7,
        SCHEMA_VERSION_V8,
        SCHEMA_VERSION_V9,
    )
    has_se = w.get("step_emb") is not None
    net = LoopedMacroMetaNet(
        feature_dim=int(bundle["feature_dim"]),
        d=int(dims["d"]),
        loop_mid_dim=int(dims["loop_mid_dim"]),
        max_loops=int(dims["max_loops"]),
        pol_h=int(dims["pol_h"]),
        strat_h=int(dims.get("strat_h", 0)) if has_strat else 0,
        num_research=len(bundle["research_names"]) if has_strat else NUM_RESEARCH,
        num_comp=len(bundle["comp_names"]) if has_strat else NUM_COMP,
        num_intel=int(dims.get("num_intel", 0)) if has_v4_heads else 0,
        num_eco_targets=int(dims.get("num_eco_targets", 0)) if has_v4_heads else 0,
        crit_h=int(dims["crit_h"]),
        use_step_emb=has_se,
        dropout=0.0,
    )
    lin_names = [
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
    ]
    ln_names = ["pre_ln", "core_ln", "policy_ln", "critic_ln"]
    if has_strat:
        lin_names.extend(["strat_fc", "research_head", "comp_head", "endgame_head"])
        ln_names.append("strat_ln")
    if has_v4_heads:
        lin_names.extend(["intel_head", "eco_head"])
    with torch.no_grad():
        for name in lin_names:
            mod = getattr(net, name)
            mod.weight.copy_(torch.tensor(w[name]["w"], dtype=torch.float32))
            mod.bias.copy_(torch.tensor(w[name]["b"], dtype=torch.float32))
        for name in ln_names:
            mod = getattr(net, name)
            mod.weight.copy_(torch.tensor(w[name]["w"], dtype=torch.float32))
            mod.bias.copy_(torch.tensor(w[name]["b"], dtype=torch.float32))
        if has_se and net.step_emb is not None:
            net.step_emb.copy_(torch.tensor(w["step_emb"], dtype=torch.float32))
    return net


def reference_macro_forward(
    bundle: dict[str, Any],
    x_raw: list[float] | np.ndarray,
    *,
    adaptive: bool = True,
) -> dict[str, Any]:
    """Exact zero-PyTorch NumPy forward pass matching Contract B/C/W11/W16/W21 Rust 1:1."""
    schema = bundle["schema"]
    has_strat = schema in (
        SCHEMA_VERSION_V3,
        SCHEMA_VERSION_V4,
        SCHEMA_VERSION_V5,
        SCHEMA_VERSION_V6,
        SCHEMA_VERSION_V7,
        SCHEMA_VERSION_V8,
        SCHEMA_VERSION_V9,
    )
    has_v4_heads = schema in (
        SCHEMA_VERSION_V4,
        SCHEMA_VERSION_V5,
        SCHEMA_VERSION_V6,
        SCHEMA_VERSION_V7,
        SCHEMA_VERSION_V8,
        SCHEMA_VERSION_V9,
    )
    x = np.asarray(x_raw, dtype=np.float32)
    x = np.where(np.isfinite(x), x, 0.0)
    mean = np.asarray(bundle["norm"]["mean"], dtype=np.float32)
    inv_std = np.asarray(bundle["norm"]["inv_std"], dtype=np.float32)
    x_norm = (x - mean) * inv_std

    w = bundle["weights"]
    max_loops = int(bundle["dims"]["max_loops"])
    kl_thresh = float(bundle["adaptive_exit"]["kl_thresh"])
    fixedpt_eps = float(bundle["adaptive_exit"].get("fixedpt_eps", 0.0))
    min_loops = int(bundle["adaptive_exit"]["min_loops"])
    step_emb = np.asarray(w["step_emb"], dtype=np.float32) if w.get("step_emb") is not None else None

    x_inj = np.maximum(_np_layernorm(_np_linear(x_norm, w["pre_fc"]), w["pre_ln"]), 0.0)
    h = x_inj.copy()

    post_logits = np.zeros(NUM_POSTURES, dtype=np.float32)
    thr_logits = np.zeros(NUM_THREATS, dtype=np.float32)
    int_logits = np.zeros(NUM_INTENTS, dtype=np.float32)
    z = np.zeros(len(h) + NUM_POSTURES + NUM_THREATS, dtype=np.float32)
    prev_int_raw: np.ndarray | None = None
    loops_used = max_loops
    step_kls: list[float] = []
    step_rels: list[float] = []

    for step in range(1, max_loops + 1):
        h_prev = h
        u_in = h + x_inj
        if step_emb is not None:
            u_in = u_in + step_emb[min(step - 1, len(step_emb) - 1)]
        u = _np_layernorm(u_in, w["core_ln"])
        h = h + _np_linear(np.maximum(_np_linear(u, w["core_fc1"]), 0.0), w["core_fc2"])
        rel = float(np.linalg.norm(h - h_prev) / (np.linalg.norm(h) + 1e-6))
        step_rels.append(rel)

        post_logits = _np_linear(h, w["posture_head"])
        thr_logits = _np_linear(h, w["threat_head"])
        post_raw = _np_softmax(post_logits)
        thr_raw = _np_sigmoid(thr_logits)
        z = np.concatenate([h, post_raw, thr_raw], axis=-1)
        hp = np.maximum(_np_layernorm(_np_linear(z, w["policy_fc"]), w["policy_ln"]), 0.0)
        int_logits = _np_linear(hp, w["intent_head"])
        int_raw = _np_softmax(int_logits)

        if adaptive and step >= min_loops and fixedpt_eps > 0.0 and rel < fixedpt_eps:
            loops_used = step
            break
        if prev_int_raw is not None:
            kl_val = _np_kl_1d(int_raw, prev_int_raw)
            step_kls.append(kl_val)
            if adaptive and step >= min_loops and fixedpt_eps <= 0.0 and kl_thresh > 0.0 and kl_val < kl_thresh:
                loops_used = step
                break
        prev_int_raw = int_raw

    hc = np.maximum(_np_layernorm(_np_linear(z, w["critic_fc"]), w["critic_ln"]), 0.0)
    q_vals = _np_linear(hc, w["q_head"])
    v_val = float(_np_linear(hc, w["v_head"])[0])

    cal = bundle["calibration"]
    pb = _phase_bucket_from_log_tick(float(x[7]))
    mu = _matchup_idx_from_x_row(x) if schema >= SCHEMA_VERSION_V9 else -1
    post_t = (
        float(cal["phase_posture_temps"][pb])
        if cal.get("phase_posture_temps") is not None
        else float(cal["posture_temp"])
    )
    if mu >= 0 and cal.get("matchup_posture_temps") is not None:
        post_t *= float(cal["matchup_posture_temps"][mu])
    post_probs_cal = _np_softmax(post_logits / post_t)
    thr_temps = (
        np.asarray(cal["phase_threat_temps"][pb], dtype=np.float32)
        if cal.get("phase_threat_temps") is not None
        else np.asarray(cal["threat_temps"], dtype=np.float32)
    )
    if mu >= 0 and cal.get("matchup_threat_temps") is not None:
        thr_temps = thr_temps * np.asarray(cal["matchup_threat_temps"][mu], dtype=np.float32)
    thr_probs_cal = _np_sigmoid(thr_logits / thr_temps)
    int_t = (
        float(cal["phase_intent_temps"][pb])
        if cal.get("phase_intent_temps") is not None
        else float(cal["intent_temp"])
    )
    if mu >= 0 and cal.get("matchup_intent_temps") is not None:
        int_t *= float(cal["matchup_intent_temps"][mu])
    int_logits_cal = int_logits / int_t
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

    out: dict[str, Any] = {
        "loops_used": loops_used,
        "step_kls": step_kls,
        "step_rels": step_rels,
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
    if has_strat:
        hs = np.maximum(_np_layernorm(_np_linear(z, w["strat_fc"]), w["strat_ln"]), 0.0)
        res_logits = _np_linear(hs, w["research_head"])
        cmp_logits = _np_linear(hs, w["comp_head"])
        end_logits = _np_linear(hs, w["endgame_head"])
        if cal.get("phase_research_temps") is not None:
            res_temps = np.asarray(cal["phase_research_temps"][pb], dtype=np.float32)
            res_biases = np.asarray(cal["phase_research_biases"][pb], dtype=np.float32)
            cmp_temps = np.asarray(cal["phase_comp_temps"][pb], dtype=np.float32)
            cmp_biases = np.asarray(cal["phase_comp_biases"][pb], dtype=np.float32)
            end_temps = np.asarray(cal["phase_endgame_temps"][pb], dtype=np.float32)
            end_biases = np.asarray(cal["phase_endgame_biases"][pb], dtype=np.float32)
        else:
            res_temps = np.asarray(cal["research_temps"], dtype=np.float32)
            res_biases = np.zeros_like(res_temps)
            cmp_temps = np.asarray(cal["comp_temps"], dtype=np.float32)
            cmp_biases = np.zeros_like(cmp_temps)
            end_temps = np.asarray(cal["endgame_temps"], dtype=np.float32)
            end_biases = np.zeros_like(end_temps)
        res_z = res_logits / res_temps + res_biases
        cmp_z = cmp_logits / cmp_temps + cmp_biases
        end_z = end_logits / end_temps + end_biases
        if mu >= 0 and cal.get("matchup_research_temps") is not None:
            res_z = res_z / np.asarray(cal["matchup_research_temps"][mu], dtype=np.float32) + np.asarray(
                cal["matchup_research_biases"][mu], dtype=np.float32
            )
            cmp_z = cmp_z / np.asarray(cal["matchup_comp_temps"][mu], dtype=np.float32) + np.asarray(
                cal["matchup_comp_biases"][mu], dtype=np.float32
            )
            end_z = end_z / np.asarray(cal["matchup_endgame_temps"][mu], dtype=np.float32) + np.asarray(
                cal["matchup_endgame_biases"][mu], dtype=np.float32
            )
        out.update(
            {
                "research_logits": [round(float(v), 6) for v in res_logits],
                "comp_logits": [round(float(v), 6) for v in cmp_logits],
                "endgame_logits": [round(float(v), 6) for v in end_logits],
                "research_probs": [round(float(v), 6) for v in _np_sigmoid(res_z)],
                "comp_probs": [round(float(v), 6) for v in _np_sigmoid(cmp_z)],
                "endgame_probs": [round(float(v), 6) for v in _np_sigmoid(end_z)],
            }
        )
        if has_v4_heads:
            int_h_logits = _np_linear(hs, w["intel_head"])
            if cal.get("phase_intel_temps") is not None:
                int_h_temps = np.asarray(cal["phase_intel_temps"][pb], dtype=np.float32)
                int_h_biases = np.asarray(cal["phase_intel_biases"][pb], dtype=np.float32)
            else:
                int_h_temps = np.asarray(cal["intel_temps"], dtype=np.float32)
                int_h_biases = np.zeros_like(int_h_temps)
            int_h_z = int_h_logits / int_h_temps + int_h_biases
            if mu >= 0 and cal.get("matchup_intel_temps") is not None:
                int_h_z = int_h_z / np.asarray(cal["matchup_intel_temps"][mu], dtype=np.float32) + np.asarray(
                    cal["matchup_intel_biases"][mu], dtype=np.float32
                )
            eco_raw = np.clip(_np_linear(hs, w["eco_head"]), 0.0, ECO_TARGET_CLAMP_MAX)
            out.update(
                {
                    "intel_logits": [round(float(v), 6) for v in int_h_logits],
                    "intel_probs": [
                        round(float(v), 6) for v in _np_sigmoid(int_h_z)
                    ],
                    "eco_targets": [round(float(v), 6) for v in eco_raw],
                }
            )
    return out


def fit_temperature_multiclass(logits: np.ndarray, targets: np.ndarray) -> float:
    if len(targets) < 10:
        return 1.0
    lt = torch.from_numpy(logits.astype(np.float32))
    yt = torch.from_numpy(targets.astype(np.int64))
    log_t = torch.zeros(1, requires_grad=True)
    opt = torch.optim.LBFGS([log_t], lr=0.2, max_iter=50, line_search_fn="strong_wolfe")

    def closure() -> torch.Tensor:
        opt.zero_grad()
        temp = torch.exp(log_t.clamp(-2.0, 2.0)).clamp(0.25, 5.0)
        loss = F.cross_entropy(lt / temp, yt)
        loss.backward()
        return loss

    opt.step(closure)
    val = float(torch.exp(log_t.detach().clamp(-2.0, 2.0)).clamp(0.25, 5.0).item())
    return round(val, 4) if math.isfinite(val) else 1.0


def fit_temperature_binary(logits: np.ndarray, targets: np.ndarray) -> float:
    if len(targets) < 10 or float(targets.mean()) in (0.0, 1.0):
        return 1.0
    lt = torch.from_numpy(logits.astype(np.float32))
    yt = torch.from_numpy(targets.astype(np.float32))
    log_t = torch.zeros(1, requires_grad=True)
    opt = torch.optim.LBFGS([log_t], lr=0.2, max_iter=50, line_search_fn="strong_wolfe")

    def closure() -> torch.Tensor:
        opt.zero_grad()
        temp = torch.exp(log_t.clamp(-2.0, 2.0)).clamp(0.25, 5.0)
        loss = F.binary_cross_entropy_with_logits(lt / temp, yt)
        loss.backward()
        return loss

    opt.step(closure)
    val = float(torch.exp(log_t.detach().clamp(-2.0, 2.0)).clamp(0.25, 5.0).item())
    return round(val, 4) if math.isfinite(val) else 1.0


def fit_temp_and_bias_binary(logits: np.ndarray, targets: np.ndarray) -> tuple[float, float]:
    """Fit binary temperature + bias shift (absorbed into head.bias before export for zero-ECE calibration)."""
    if len(targets) < 20 or float(targets.mean()) <= 1e-5 or float(targets.mean()) >= 1.0 - 1e-5:
        return 1.0, 0.0
    lt = torch.from_numpy(logits.astype(np.float32))
    yt = torch.from_numpy(targets.astype(np.float32))
    log_t = torch.zeros(1, requires_grad=True)
    bias = torch.zeros(1, requires_grad=True)
    opt = torch.optim.LBFGS([log_t, bias], lr=0.2, max_iter=60, line_search_fn="strong_wolfe")

    def closure() -> torch.Tensor:
        opt.zero_grad()
        temp = torch.exp(log_t.clamp(-2.0, 2.0)).clamp(0.25, 5.0)
        b_c = bias.clamp(-3.0, 3.0)
        loss = F.binary_cross_entropy_with_logits((lt + b_c) / temp, yt)
        loss.backward()
        return loss

    opt.step(closure)
    tv = float(torch.exp(log_t.detach().clamp(-2.0, 2.0)).clamp(0.25, 5.0).item())
    bv = float(bias.detach().clamp(-3.0, 3.0).item())
    if not (math.isfinite(tv) and math.isfinite(bv)):
        return 1.0, 0.0
    return round(tv, 4), bv


def fit_phase_temp_and_bias_binary(
    logits: np.ndarray,
    targets: np.ndarray,
    *,
    fallback_t: float = 1.0,
    fallback_b: float = 0.0,
) -> tuple[float, float]:
    """Fit post-temperature additive calibration `sigmoid(logit / temp + bias)`."""
    if len(targets) < 20 or float(targets.mean()) <= 1e-5 or float(targets.mean()) >= 1.0 - 1e-5:
        return round(float(fallback_t), 4), round(float(fallback_b), 4)
    lt = torch.from_numpy(logits.astype(np.float32))
    yt = torch.from_numpy(targets.astype(np.float32))
    log_t = torch.zeros(1, requires_grad=True)
    bias = torch.zeros(1, requires_grad=True)
    opt = torch.optim.LBFGS([log_t, bias], lr=0.2, max_iter=60, line_search_fn="strong_wolfe")

    def closure() -> torch.Tensor:
        opt.zero_grad()
        temp = torch.exp(log_t.clamp(-1.6, 2.2)).clamp(0.35, 8.0)
        b_c = bias.clamp(-3.5, 3.5)
        loss = F.binary_cross_entropy_with_logits(lt / temp + b_c, yt)
        loss.backward()
        return loss

    opt.step(closure)
    tv = float(torch.exp(log_t.detach().clamp(-1.6, 2.2)).clamp(0.35, 8.0).item())
    bv = float(bias.detach().clamp(-3.5, 3.5).item())
    if not (math.isfinite(tv) and math.isfinite(bv)):
        return round(float(fallback_t), 4), round(float(fallback_b), 4)

    # Strictly monotone ECE-aware refinement (preserves 100% of AUROC/AP while tightening binned ECE)
    lg_np = np.asarray(logits, dtype=np.float64)
    yt_np = np.asarray(targets, dtype=np.float64)
    p_bar = float(np.clip(yt_np.mean(), 1e-5, 1.0 - 1e-5))
    p_base = _np_sigmoid(lg_np / tv + bv)
    nll_base = float(
        -np.mean(
            yt_np * np.log(np.clip(p_base, 1e-7, 1.0))
            + (1.0 - yt_np) * np.log(np.clip(1.0 - p_base, 1e-7, 1.0))
        )
    )
    best_obj = nll_base + 3.0 * binary_ece(yt_np, p_base)
    best_t, best_b = tv, bv
    base_logit_prior = math.log(p_bar / (1.0 - p_bar))
    for t_cand in np.geomspace(0.35, 8.0, 55):
        t_f = float(t_cand)
        scaled = lg_np / t_f
        b_center = base_logit_prior - float(scaled.mean())
        for _ in range(8):
            pp = _np_sigmoid(scaled + b_center)
            grad = float(pp.mean() - p_bar)
            hess = float(max(float((pp * (1.0 - pp)).mean()), 1e-5))
            b_center = float(np.clip(b_center - grad / hess, -3.5, 3.5))
        for db in (0.0, -0.06, 0.06, -0.12, 0.12):
            b_f = float(np.clip(b_center + db, -3.5, 3.5))
            pp = _np_sigmoid(scaled + b_f)
            nll_c = float(
                -np.mean(
                    yt_np * np.log(np.clip(pp, 1e-7, 1.0))
                    + (1.0 - yt_np) * np.log(np.clip(1.0 - pp, 1e-7, 1.0))
                )
            )
            if nll_c > nll_base + 0.025:
                continue
            obj_c = nll_c + 3.0 * binary_ece(yt_np, pp)
            if obj_c < best_obj:
                best_obj = obj_c
                best_t, best_b = t_f, b_f
    return round(best_t, 4), round(best_b, 4)


def _fit_calibrated_binary_threshold(probs: np.ndarray, targets: np.ndarray) -> tuple[float, float]:
    """Return `(base_rate, f1_optimal_threshold)` for a binary head on validation."""
    if len(targets) == 0:
        return 0.0, 0.5
    yt = np.asarray(targets, dtype=np.float32) > 0.5
    base_rate = float(yt.mean())
    if int(yt.sum()) < 5 or base_rate <= 1e-5 or base_rate >= 1.0 - 1e-5:
        tau_fb = min(0.55, max(0.08, 2.0 * base_rate))
        return round(base_rate, 5), round(tau_fb, 4)
    p = np.asarray(probs, dtype=np.float32)
    lo = max(0.05, min(0.35, 1.15 * base_rate))
    grid = np.linspace(lo, 0.85, 33)
    best_f1 = -1.0
    best_tau = min(0.55, max(0.10, 1.8 * base_rate))
    for tau in grid:
        pred = p >= tau
        tp = int((pred & yt).sum())
        if tp == 0:
            continue
        fp = int((pred & (~yt)).sum())
        fn = int(((~pred) & yt).sum())
        f1 = (2.0 * tp) / max(1, 2 * tp + fp + fn)
        if f1 > best_f1:
            best_f1 = f1
            best_tau = float(tau)
    return round(base_rate, 5), round(best_tau, 4)


def _focal_cross_entropy(
    logits: torch.Tensor,
    targets: torch.Tensor,
    weight: torch.Tensor,
    *,
    gamma: float = 1.5,
    label_smoothing: float = 0.02,
) -> torch.Tensor:
    """Per-sample focal cross-entropy with class weights."""
    ce = F.cross_entropy(
        logits, targets, weight=weight, label_smoothing=label_smoothing, reduction="none"
    )
    if gamma <= 0.0:
        return ce
    with torch.no_grad():
        probs = F.softmax(logits, dim=-1)
        pt = probs.gather(1, targets.unsqueeze(1)).squeeze(1).clamp(1e-4, 1.0)
        mod = torch.pow(1.0 - pt, gamma)
    return mod * ce


def _asymmetric_eco_huber(
    pred: torch.Tensor,
    target: torch.Tensor,
    mask: torch.Tensor,
    sample_weight: torch.Tensor,
    late_mask: torch.Tensor,
    beta: float = 0.05,
    under_pen_prod: float = 0.0,
) -> torch.Tensor:
    """Smooth-L1 eco loss with 15m+ gas/worker asymmetry and v7/v8 prod-capacity weighting."""
    m = mask.to(pred.dtype)
    err = pred - target
    l1 = F.smooth_l1_loss(pred, target, beta=beta, reduction="none")
    asym = torch.ones_like(l1)
    if late_mask.any() and pred.size(1) >= 3:
        lm = late_mask.to(pred.dtype)
        asym[:, 1] = 1.0 + 0.25 * lm * (err[:, 1] > 0.0).to(pred.dtype)
        asym[:, 2] = 1.0 + 0.28 * lm * (err[:, 2] < 0.0).to(pred.dtype)
    if pred.size(1) >= DEFAULT_NUM_ECO_TARGETS_V7:
        if under_pen_prod > 0.0:
            asym[:, 4:7] = asym[:, 4:7] * (1.35 * (1.0 + under_pen_prod * (err[:, 4:7] < 0.0).to(pred.dtype)))
        else:
            asym[:, 4:7] = asym[:, 4:7] * 1.35
    w = m * asym * sample_weight.unsqueeze(-1)
    return (l1 * w).sum() / w.sum().clamp_min(1.0)


def compute_anti_stall_metrics(
    x_raw: np.ndarray,
    y_eco_true: np.ndarray,
    y_eco_pred: np.ndarray,
    y_eco_mask: np.ndarray,
    ticks: np.ndarray | None,
    *,
    tick_lo: int = 6720,
    tick_hi: int = 13440,
    ramp_margin: float = 0.35,
) -> dict[str, Any]:
    """Closed-loop 5m-10m production ramp anti-stall metric on `eco[4..6]` (#735/#738).

    Measures, on 5m-10m validation states where pros actually add `>= 1` production site,
    Zerg Hatchery, or Zerg Queen in the lookahead window (`target_raw >= current_raw + 1`),
    what fraction of model predictions exceed `current_raw + 0.35` (triggering growth under
    Rust's growth-preserving ramp ceiling instead of rounding down to zero delta).
    """
    if (
        len(x_raw) == 0
        or x_raw.shape[1] < 100
        or y_eco_true.shape[1] < DEFAULT_NUM_ECO_TARGETS_V7
        or y_eco_pred.shape[1] < DEFAULT_NUM_ECO_TARGETS_V7
    ):
        return {
            "anti_stall_ramp_rate": 0.0,
            "anti_stall_prod_ramp_rate": 0.0,
            "anti_stall_hatch_ramp_rate": 0.0,
            "anti_stall_queen_ramp_rate": 0.0,
            "total_ramp_states": 0,
            "per_head": {},
        }
    if ticks is not None:
        tk = np.asarray(ticks, dtype=np.int64)
    else:
        tk = np.rint(1344.0 * np.expm1(3.0 * x_raw[:, 7].astype(np.float64))).astype(np.int64)
    mid_m = (tk >= tick_lo) & (tk <= tick_hi)
    specs = (
        ("prod_sites", "anti_stall_prod_ramp_rate", 4, 17, 12.0, 16.0),
        ("zerg_hatches", "anti_stall_hatch_ramp_rate", 5, 99, 8.0, 8.0),
        ("zerg_queens", "anti_stall_queen_ramp_rate", 6, 98, 12.0, 12.0),
    )
    per_head: dict[str, Any] = {}
    out: dict[str, Any] = {}
    tot_hits = 0
    tot_n = 0
    for hname, out_key, eco_col, feat_col, feat_scale, tgt_scale in specs:
        sel = mid_m & np.asarray(y_eco_mask[:, eco_col], dtype=np.bool_)
        if not sel.any():
            per_head[hname] = {"n_mid": 0, "n_ramp": 0, "ramp_rate": 0.0, "round_ramp_rate": 0.0}
            out[out_key] = 0.0
            continue
        cur = np.asarray(x_raw[sel, feat_col], dtype=np.float32) * feat_scale
        tgt = np.asarray(y_eco_true[sel, eco_col], dtype=np.float32) * tgt_scale
        prd = np.clip(np.asarray(y_eco_pred[sel, eco_col], dtype=np.float32), 0.0, ECO_TARGET_CLAMP_MAX) * tgt_scale
        ramp = tgt >= (cur + 0.99)
        n_ramp = int(ramp.sum())
        if n_ramp == 0:
            per_head[hname] = {"n_mid": int(sel.sum()), "n_ramp": 0, "ramp_rate": 0.0, "round_ramp_rate": 0.0}
            out[out_key] = 0.0
            continue
        hits = prd[ramp] > (cur[ramp] + ramp_margin)
        round_hits = np.rint(prd[ramp]) > np.rint(cur[ramp])
        rate = float(hits.mean())
        tot_hits += int(hits.sum())
        tot_n += n_ramp
        out[out_key] = round(rate, 5)
        per_head[hname] = {
            "n_mid": int(sel.sum()),
            "n_ramp": n_ramp,
            "ramp_rate": round(rate, 5),
            "round_ramp_rate": round(float(round_hits.mean()), 5),
            "mean_true_delta": round(float((tgt[ramp] - cur[ramp]).mean()), 4),
            "mean_pred_delta": round(float((prd[ramp] - cur[ramp]).mean()), 4),
        }
    out["anti_stall_ramp_rate"] = round(float(tot_hits) / float(tot_n), 5) if tot_n > 0 else 0.0
    out["total_ramp_states"] = tot_n
    out["per_head"] = per_head
    return out


@torch.no_grad()
def rollout_prev_posture_features(
    net: LoopedMacroMetaNet,
    x_raw: np.ndarray,
    done: np.ndarray,
    ticks: np.ndarray | None,
    mean: np.ndarray,
    inv_std: np.ndarray,
    *,
    max_loops: int,
    kl_thresh: float,
    min_loops: int,
    fixedpt_eps: float = 0.0,
    device: torch.device | None = None,
) -> np.ndarray:
    """Populate v7 slots 103..108 via exact sequential online causal rollout (1:1 with Rust).

    Never reads ground-truth future posture labels: at every step `t`, looks up the model's OWN
    prior argmax(posture_logits) at the latest step with `eval_tick <= tick[t] - 336` (15s lag),
    and sets `time_in_posture_norm = min(1.0, (tick[t] - branch_start_tick) / 4032.0)`.
    """
    n = len(x_raw)
    x_out = np.asarray(x_raw, dtype=np.float32).copy()
    if n == 0 or x_out.shape[1] < PREV_POSTURE_COL_END:
        return x_out
    x_out[:, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] = 0.0
    dev = device if device is not None else next(net.parameters()).device

    if ticks is not None:
        tk = np.asarray(ticks, dtype=np.int64)
    else:
        tk = np.rint(1344.0 * np.expm1(3.0 * x_out[:, 7].astype(np.float64))).astype(np.int64)

    done_b = np.asarray(done, dtype=np.bool_).copy()
    done_b[-1] = True
    ends = np.flatnonzero(done_b) + 1
    starts = np.empty_like(ends)
    starts[0] = 0
    if len(ends) > 1:
        starts[1:] = ends[:-1]
    lengths = ends - starts
    n_ep = len(starts)
    max_len = int(lengths.max()) if n_ep > 0 else 0

    ep_pred = np.full((n_ep, max_len), -1, dtype=np.int64)
    ep_tick = np.zeros((n_ep, max_len), dtype=np.int64)
    ep_run_start = np.zeros((n_ep, max_len), dtype=np.int64)

    mean_f = np.asarray(mean, dtype=np.float32)
    inv_f = np.asarray(inv_std, dtype=np.float32)
    x_norm_base = ((x_out - mean_f[None, :]) * inv_f[None, :]).astype(np.float32)
    x_norm_base[:, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] = 0.0
    mean_p = mean_f[PREV_POSTURE_COL_START:PREV_POSTURE_COL_END]
    inv_p = inv_f[PREV_POSTURE_COL_START:PREV_POSTURE_COL_END]

    was_training = net.training
    net.eval()
    for step_t in range(max_len):
        act = np.flatnonzero(step_t < lengths)
        if len(act) == 0:
            break
        rows = starts[act] + step_t
        cur_ticks = tk[rows]
        ep_tick[act, step_t] = cur_ticks

        if step_t >= 1:
            # Fast path for standard 112L cadence (lag 336L = 3 steps), with exact fallback
            lag_k = np.full((len(act),), -1, dtype=np.int64)
            if step_t >= 3:
                cand_k = step_t - 3
                ok3 = (cur_ticks - ep_tick[act, cand_k]) >= POSTURE_BRANCH_LAG_LOOPS
                lag_k[ok3] = cand_k
                need_fb = np.flatnonzero(~ok3)
            else:
                need_fb = np.arange(len(act), dtype=np.int64)
            for j in need_fb:
                ei = int(act[j])
                ct = int(cur_ticks[j])
                target_t = ct - POSTURE_BRANCH_LAG_LOOPS
                for k_back in range(step_t - 1, -1, -1):
                    if ep_tick[ei, k_back] <= target_t:
                        lag_k[j] = k_back
                        break
            has_lag = lag_k >= 0
            if has_lag.any():
                act_h = act[has_lag]
                rows_h = rows[has_lag]
                lk_h = lag_k[has_lag]
                p_prev = ep_pred[act_h, lk_h]
                valid_p = (p_prev >= 0) & (p_prev < NUM_POSTURES)
                if valid_p.any():
                    act_v = act_h[valid_p]
                    rows_v = rows_h[valid_p]
                    lk_v = lk_h[valid_p]
                    pp_v = p_prev[valid_p]
                    x_out[rows_v, PREV_POSTURE_COL_START + pp_v] = 1.0
                    dwell_loops = np.maximum(0, tk[rows_v] - ep_run_start[act_v, lk_v])
                    x_out[rows_v, PREV_POSTURE_COL_END - 1] = np.minimum(
                        1.0, dwell_loops.astype(np.float32) / POSTURE_DWELL_SCALE_LOOPS
                    )
                    x_norm_base[rows_v, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] = (
                        x_out[rows_v, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] - mean_p[None, :]
                    ) * inv_p[None, :]

        xb = torch.from_numpy(x_norm_base[rows]).to(dev)
        pl_b, _, _, _, _ = _infer_adaptive_batch(
            net,
            xb,
            max_loops=max_loops,
            kl_thresh=kl_thresh,
            min_loops=min_loops,
            fixedpt_eps=fixedpt_eps,
        )
        preds_t = pl_b.argmax(dim=-1).cpu().numpy()
        ep_pred[act, step_t] = preds_t
        if step_t == 0:
            ep_run_start[act, 0] = cur_ticks
        else:
            same = preds_t == ep_pred[act, step_t - 1]
            ep_run_start[act, step_t] = np.where(
                same, ep_run_start[act, step_t - 1], cur_ticks
            )

    if was_training:
        net.train()
    return x_out


@torch.no_grad()
def _infer_adaptive_batch(
    net: LoopedMacroMetaNet,
    x_norm: torch.Tensor,
    *,
    max_loops: int,
    kl_thresh: float,
    min_loops: int,
    fixedpt_eps: float = 0.0,
) -> tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]:
    """Vectorized Contract B/C adaptive early-exit inference over a batch."""
    outs = net.forward_steps(x_norm, n_loops=max_loops)
    bsz = x_norm.size(0)
    dev = x_norm.device
    chosen = torch.full((bsz,), max_loops - 1, dtype=torch.long, device=dev)
    if fixedpt_eps > 0.0 and max_loops > 1:
        exited = torch.zeros((bsz,), dtype=torch.bool, device=dev)
        x_inj = F.relu(net.pre_ln(net.pre_fc(x_norm)))
        hs = [x_inj] + [o[3] for o in outs]
        for step in range(max(1, min_loops), max_loops + 1):
            k = step - 1
            rel = torch.linalg.vector_norm(hs[step] - hs[step - 1], dim=-1) / (
                torch.linalg.vector_norm(hs[step], dim=-1) + 1e-6
            )
            hit = (~exited) & (rel < fixedpt_eps)
            chosen[hit] = k
            exited |= hit
    elif kl_thresh > 0.0 and max_loops > 1:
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


def _compute_pos_weights(
    y: np.ndarray, mask: np.ndarray, power: float = 0.35, max_w: float = 3.0
) -> np.ndarray:
    """Power-law damped pos_weight strictly from train rows to boost rare high-impact classes."""
    n_cls = y.shape[1]
    out = np.ones((n_cls,), dtype=np.float32)
    for c in range(n_cls):
        mc = mask[:, c] if mask.ndim == 2 else mask
        if mc.sum() < 10:
            continue
        pos = float((y[mc, c] > 0.5).sum())
        neg = float((y[mc, c] <= 0.5).sum())
        if pos > 0.0 and neg > 0.0:
            ratio = neg / pos
            out[c] = float(np.clip(ratio**power, 1.0, max_w))
    return out


def _weighted_multilabel_bce(
    logits: torch.Tensor,
    targets: torch.Tensor,
    mask: torch.Tensor,
    sample_w: torch.Tensor,
    pos_weight: torch.Tensor,
    *,
    label_smoothing: float = 0.0,
) -> torch.Tensor:
    """Masked, sample-weighted, pos_weight-balanced multi-label BCE."""
    m = mask.unsqueeze(-1).expand_as(targets) if mask.ndim == 1 else mask
    eff_w = m.to(logits.dtype) * sample_w.unsqueeze(-1)
    denom = eff_w.sum()
    if float(denom.item()) <= 1e-6:
        return logits.new_zeros(())
    t_eff = (
        targets * (1.0 - label_smoothing) + 0.5 * label_smoothing
        if label_smoothing > 0.0
        else targets
    )
    raw = F.binary_cross_entropy_with_logits(
        logits, t_eff, pos_weight=pos_weight, reduction="none"
    )
    return (raw * eff_w).sum() / denom


def _eval_multilabel_head(
    logits: np.ndarray,
    targets: np.ndarray,
    mask: np.ndarray,
    temps: list[float],
    names: list[str],
) -> dict[str, Any]:
    probs = _np_sigmoid(logits / np.asarray(temps, dtype=np.float32))
    aucs: dict[str, float] = {}
    eces: dict[str, float] = {}
    pos_rates: dict[str, float] = {}
    valid_aucs: list[float] = []
    valid_eces: list[float] = []
    for c, cname in enumerate(names):
        mc = mask[:, c] if mask.ndim == 2 else mask
        if mc.sum() < 10:
            aucs[cname] = -1.0
            eces[cname] = -1.0
            pos_rates[cname] = 0.0
            continue
        yt = targets[mc, c]
        pp = probs[mc, c]
        pr = float(yt.mean())
        pos_rates[cname] = round(pr, 4)
        if 0.0 < pr < 1.0:
            a = roc_auc_score(yt, pp)
            e = binary_ece(yt, pp)
            aucs[cname] = round(a, 5)
            eces[cname] = round(e, 5)
            valid_aucs.append(a)
            valid_eces.append(e)
        else:
            aucs[cname] = -1.0
            eces[cname] = round(binary_ece(yt, pp), 5)
    return {
        "macro_auroc": round(float(np.mean(valid_aucs)) if valid_aucs else 0.5, 5),
        "macro_ece": round(float(np.mean(valid_eces)) if valid_eces else 0.0, 5),
        "per_class_auroc": aucs,
        "per_class_ece": eces,
        "per_class_pos_rate": pos_rates,
    }


def _weighted_smooth_l1(
    preds: torch.Tensor,
    targets: torch.Tensor,
    mask: torch.Tensor,
    sample_w: torch.Tensor,
    *,
    beta: float = 0.05,
) -> torch.Tensor:
    """Masked, sample-weighted Huber/Smooth-L1 loss for continuous pro eco targets."""
    m = mask.unsqueeze(-1).expand_as(targets) if mask.ndim == 1 else mask
    eff_w = m.to(preds.dtype) * sample_w.unsqueeze(-1)
    denom = eff_w.sum()
    if float(denom.item()) <= 1e-6:
        return preds.new_zeros(())
    raw = F.smooth_l1_loss(preds, targets, beta=beta, reduction="none")
    return (raw * eff_w).sum() / denom


def _eval_eco_targets(
    preds_raw: np.ndarray,
    targets: np.ndarray,
    mask: np.ndarray,
    names: list[str],
) -> dict[str, Any]:
    preds = np.clip(preds_raw, 0.0, ECO_TARGET_CLAMP_MAX)
    per_mae: dict[str, float] = {}
    per_rmse: dict[str, float] = {}
    per_r2: dict[str, float] = {}
    maes: list[float] = []
    r2s: list[float] = []
    for c, cname in enumerate(names):
        mc = mask[:, c] if mask.ndim == 2 else mask
        if mc.sum() < 10:
            per_mae[cname] = -1.0
            per_rmse[cname] = -1.0
            per_r2[cname] = -1.0
            continue
        yt = targets[mc, c].astype(np.float64)
        yp = preds[mc, c].astype(np.float64)
        err = yp - yt
        mae = float(np.mean(np.abs(err)))
        rmse = float(np.sqrt(np.mean(err**2)))
        var_y = float(np.var(yt))
        r2 = float(1.0 - np.mean(err**2) / var_y) if var_y > 1e-8 else 0.0
        per_mae[cname] = round(mae, 5)
        per_rmse[cname] = round(rmse, 5)
        per_r2[cname] = round(r2, 5)
        maes.append(mae)
        r2s.append(r2)
    return {
        "mean_mae": round(float(np.mean(maes)) if maes else 0.0, 5),
        "mean_r2": round(float(np.mean(r2s)) if r2s else 0.0, 5),
        "per_target_mae": per_mae,
        "per_target_rmse": per_rmse,
        "per_target_r2": per_r2,
    }


def train_and_export(
    dataset_path: Path,
    out_dir: Path,
    *,
    summary_path: Path | None = None,
    d: int | None = None,
    loop_mid_dim: int | None = None,
    max_loops: int = 4,
    pol_h: int | None = None,
    strat_h: int | None = None,
    crit_h: int | None = None,
    use_step_emb: bool = False,
    kl_thresh: float = 0.01,
    fixedpt_eps: float = 0.0,
    min_loops: int = 2,
    belief_epochs: int = 18,
    critic_epochs: int = 25,
    awr_epochs: int = 4,
    distill_epochs: int = 32,
    batch_size: int = 1024,
    lr: float = 1.2e-3,
    dropout: float = 0.18,
    weight_decay: float = 8e-3,
    domain_mask_prob: float | None = None,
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
    cpu_threads: int = 4,
) -> dict[str, Any]:
    """End-to-end Contract B (v1), C (v3), W11 (v4), or W16 (v5) Looped MacroMeta trainer."""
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

    # Verify dataset leakage audit if sibling summary json is present
    leakage_audit: dict[str, Any] = {"test_origins": 0, "reserved_origins": 0}
    cand_summary = summary_path
    if cand_summary is None:
        for name in (
            dataset_path.with_suffix(".summary.json"),
            dataset_path.with_name(f"{dataset_path.stem}_summary.json"),
            dataset_path.parent / "macro_meta_v9_summary.json",
            dataset_path.parent / "macro_meta_v8_summary.json",
            dataset_path.parent / "macro_meta_v7_summary.json",
            dataset_path.parent / "macro_meta_v6_summary.json",
            dataset_path.parent / "macro_meta_v5_summary.json",
            dataset_path.parent / "macro_meta_v4_summary.json",
            dataset_path.parent / "macro_meta_v3_summary.json",
            dataset_path.parent / "macro_meta_v2_summary.json",
            dataset_path.parent / "macro_meta_summary_v5.json",
            dataset_path.parent / "macro_meta_summary_v4.json",
            dataset_path.parent / "macro_meta_summary_v3.json",
            dataset_path.parent / "macro_meta_summary_v2.json",
            dataset_path.parent / "macro_meta_summary.json",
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
            raise ValueError(f"Refusing leaked macro dataset: {la}")
        leakage_audit = dict(la)

    raw = np.load(dataset_path, allow_pickle=False)
    x_all = raw["X"].astype(np.float32)
    feat_dim = int(x_all.shape[1])
    is_v9 = feat_dim == FEATURE_DIM_V9
    is_v8 = (not is_v9) and (feat_dim == FEATURE_DIM_V8)
    is_v8_plus = is_v8 or is_v9
    is_v7 = (not is_v8_plus) and (feat_dim == FEATURE_DIM_V7)
    is_v7_plus = is_v7 or is_v8_plus
    is_v6 = (not is_v7_plus) and (feat_dim == FEATURE_DIM_V6)
    is_v6_plus = is_v6 or is_v7_plus
    is_v5 = (not is_v6_plus) and ((feat_dim == FEATURE_DIM_V5) or ("y_research_mask" in raw.files))
    is_v5_plus = is_v5 or is_v6_plus
    is_v4 = (not is_v5_plus) and ((feat_dim == FEATURE_DIM_V4) or ("y_intel" in raw.files))
    is_v3 = (not is_v5_plus) and (not is_v4) and ((feat_dim == FEATURE_DIM_V3) or ("y_research" in raw.files))
    has_v4_heads = is_v4 or is_v5_plus
    has_strat = is_v3 or has_v4_heads
    if is_v9 and feat_dim != FEATURE_DIM_V9:
        raise ValueError(f"v9 macro dataset expected X dim {FEATURE_DIM_V9}, got {x_all.shape}")
    if is_v8 and feat_dim != FEATURE_DIM_V8:
        raise ValueError(f"v8 macro dataset expected X dim {FEATURE_DIM_V8}, got {x_all.shape}")
    if is_v7 and feat_dim != FEATURE_DIM_V7:
        raise ValueError(f"v7 macro dataset expected X dim {FEATURE_DIM_V7}, got {x_all.shape}")
    if is_v6 and feat_dim != FEATURE_DIM_V6:
        raise ValueError(f"v6 macro dataset expected X dim {FEATURE_DIM_V6}, got {x_all.shape}")
    if is_v5 and feat_dim != FEATURE_DIM_V5:
        raise ValueError(f"v5 macro dataset expected X dim {FEATURE_DIM_V5}, got {x_all.shape}")
    if is_v4 and feat_dim != FEATURE_DIM_V4:
        raise ValueError(f"v4 macro dataset expected X dim {FEATURE_DIM_V4}, got {x_all.shape}")
    if is_v3 and feat_dim != FEATURE_DIM_V3:
        raise ValueError(f"v3 macro dataset expected X dim {FEATURE_DIM_V3}, got {x_all.shape}")
    if (not has_strat) and feat_dim != FEATURE_DIM_V1:
        raise ValueError(f"v1 macro dataset expected X dim {FEATURE_DIM_V1}, got {x_all.shape}")
    if not np.isfinite(x_all).all():
        raise ValueError("Non-finite values in macro dataset X")

    schema_ver = (
        SCHEMA_VERSION_V9
        if is_v9
        else (
            SCHEMA_VERSION_V8
            if is_v8
            else (
                SCHEMA_VERSION_V7
                if is_v7
                else (
                    SCHEMA_VERSION_V6
                    if is_v6
                    else (
                        SCHEMA_VERSION_V5
                        if is_v5
                        else (SCHEMA_VERSION_V4 if is_v4 else (SCHEMA_VERSION_V3 if is_v3 else SCHEMA_VERSION_V1))
                    )
                )
            )
        )
    )
    schema_name = (
        SCHEMA_NAME_V9
        if is_v9
        else (
            SCHEMA_NAME_V8
            if is_v8
            else (
                SCHEMA_NAME_V7
                if is_v7
                else (
                    SCHEMA_NAME_V6
                    if is_v6
                    else (
                        SCHEMA_NAME_V5
                        if is_v5
                        else (SCHEMA_NAME_V4 if is_v4 else (SCHEMA_NAME_V3 if is_v3 else SCHEMA_NAME_V1))
                    )
                )
            )
        )
    )
    d_eff = (72 if is_v6_plus else (44 if is_v5 else (36 if is_v4 else (32 if is_v3 else 28)))) if d is None else int(d)
    mid_eff = (48 if is_v6_plus else (32 if is_v5 else (24 if is_v4 else 20))) if loop_mid_dim is None else int(loop_mid_dim)
    strat_h_eff = (
        (72 if is_v6_plus else (36 if is_v5 else (28 if is_v4 else (20 if is_v3 else 0))))
        if strat_h is None
        else int(strat_h)
    )
    pol_h_eff = (24 if is_v6_plus else 20) if pol_h is None else int(pol_h)
    crit_h_eff = (24 if is_v6_plus else 20) if crit_h is None else int(crit_h)
    dm_prob = (0.15 if has_strat else 0.50) if domain_mask_prob is None else float(domain_mask_prob)

    print(
        f"Training {schema_name} (D={feat_dim}, d={d_eff}, mid={mid_eff}, L={max_loops}, "
        f"strat_h={strat_h_eff}, step_emb={use_step_emb}) on {device}",
        flush=True,
    )

    split = raw["split"].astype(np.int8)
    src = raw["source"].astype(np.int8)
    done = raw["done"].astype(np.bool_)
    r_step = raw["r_step"].astype(np.float32)
    yp = raw["y_posture"].astype(np.int64)
    yt = raw["y_threats"].astype(np.float32)
    yi = raw["y_intent"].astype(np.int64)
    sw_all = (
        raw["sample_weight"].astype(np.float32)
        if "sample_weight" in raw.files
        else np.ones(len(x_all), dtype=np.float32)
    )
    feature_names = [str(v) for v in raw["feature_names"].tolist()]
    posture_names = [str(v) for v in raw["posture_names"].tolist()]
    threat_names = [str(v) for v in raw["threat_names"].tolist()]
    intent_names = [str(v) for v in raw["intent_names"].tolist()]

    tick_all = raw["tick"].astype(np.int32) if "tick" in raw.files else None
    matchup_id_all = raw["matchup_id"].astype(np.int8) if "matchup_id" in raw.files else None
    own_strat_all = raw["own_strat_id"].astype(np.int8) if "own_strat_id" in raw.files else None
    opp_strat_all = raw["opp_strat_id"].astype(np.int8) if "opp_strat_id" in raw.files else None
    y_harass_all = raw["y_harass_opener"].astype(np.float32) if "y_harass_opener" in raw.files else None
    milestone_all = raw["milestone_flags"].astype(np.uint8) if "milestone_flags" in raw.files else None
    strategy_names = (
        [str(v) for v in raw["strategy_names"].tolist()] if "strategy_names" in raw.files else []
    )
    matchup_names = (
        [str(v) for v in raw["matchup_names"].tolist()] if "matchup_names" in raw.files else []
    )

    if has_strat:
        y_res = raw["y_research"].astype(np.float32)
        y_res_v = (
            raw["y_research_mask"].astype(np.bool_)
            if "y_research_mask" in raw.files
            else raw["y_research_valid"].astype(np.bool_)
        )
        y_cmp = raw["y_comp"].astype(np.float32)
        y_cmp_m = raw["y_comp_mask"].astype(np.bool_)
        y_end = raw["y_endgame"].astype(np.float32)
        y_end_m = raw["y_endgame_mask"].astype(np.bool_)
        num_research = int(y_res.shape[1])
        num_comp = int(y_cmp.shape[1])
        default_res = DEFAULT_RESEARCH_NAMES_V5[:num_research] if is_v5_plus else DEFAULT_RESEARCH_NAMES[:num_research]
        research_names = (
            [str(v) for v in raw["research_names"].tolist()]
            if "research_names" in raw.files
            else list(default_res)
        )
        if len(research_names) != num_research:
            raise ValueError(f"research_names length {len(research_names)} != y_research cols {num_research}")
        default_cmp = (
            DEFAULT_COMP_NAMES_V5[:num_comp]
            if is_v5_plus
            else (DEFAULT_COMP_NAMES_V4[:num_comp] if is_v4 else DEFAULT_COMP_NAMES[:num_comp])
        )
        comp_names = (
            [str(v) for v in raw["comp_names"].tolist()]
            if "comp_names" in raw.files
            else list(default_cmp)
        )
        if len(comp_names) != num_comp:
            raise ValueError(f"comp_names length {len(comp_names)} != y_comp cols {num_comp}")
        endgame_names = (
            [str(v) for v in raw["endgame_names"].tolist()]
            if "endgame_names" in raw.files
            else list(DEFAULT_ENDGAME_NAMES)
        )
    else:
        y_res = y_res_v = y_cmp = y_cmp_m = y_end = y_end_m = None
        num_research = NUM_RESEARCH
        num_comp = NUM_COMP
        research_names = comp_names = endgame_names = []

    if has_v4_heads:
        y_intel = raw["y_intel"].astype(np.float32)
        y_intel_m = raw["y_intel_mask"].astype(np.bool_)
        num_intel = int(y_intel.shape[1])
        default_intel = DEFAULT_INTEL_NAMES_V5[:num_intel] if is_v5_plus else DEFAULT_INTEL_NAMES[:num_intel]
        intel_names = (
            [str(v) for v in raw["intel_names"].tolist()]
            if "intel_names" in raw.files
            else list(default_intel)
        )
        if len(intel_names) != num_intel:
            raise ValueError(
                f"intel_names length {len(intel_names)} != y_intel cols {num_intel}"
            )
        y_eco = raw["y_eco_targets"].astype(np.float32)
        y_eco_m = raw["y_eco_target_mask"].astype(np.bool_)
        num_eco = int(y_eco.shape[1])
        default_eco = DEFAULT_ECO_TARGET_NAMES_V7[:num_eco] if is_v7_plus else DEFAULT_ECO_TARGET_NAMES[:num_eco]
        eco_target_names = (
            [str(v) for v in raw["eco_target_names"].tolist()]
            if "eco_target_names" in raw.files
            else list(default_eco)
        )
        if len(eco_target_names) != num_eco:
            raise ValueError(
                f"eco_target_names length {len(eco_target_names)} != y_eco_targets cols {num_eco}"
            )
    else:
        y_intel = y_intel_m = y_eco = y_eco_m = None
        num_intel = 0
        num_eco = 0
        intel_names = []
        eco_target_names = []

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

    # Train-only z-score normalization (constant columns use inv_std=1.0 to avoid 1000x OOD spikes;
    # actively masked enemy_race_known_flag uses symmetric {-1,+1} scaling: mean=0.5, inv_std=2.0).
    mean = x_all[tr_m].mean(axis=0).astype(np.float32)
    raw_std = x_all[tr_m].std(axis=0).astype(np.float32)
    safe_std = np.where(raw_std < 1e-3, 1.0, raw_std).astype(np.float32)
    inv_std = (1.0 / safe_std).astype(np.float32)
    if is_v5_plus and enemy_race_mask_prob > 0.0:
        mean[ENEMY_RACE_KNOWN_COL_V5] = 0.5
        inv_std[ENEMY_RACE_KNOWN_COL_V5] = 2.0
    if is_v7_plus:
        # Exact identity scaling on stateful one-hot prev_posture[0..5] and [0,1] dwell time
        mean[PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] = 0.0
        inv_std[PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] = 1.0
    if is_v9:
        # Exact identity scaling on canonical 9-way matchup one-hot (all-0 when Random unrevealed)
        mean[MATCHUP_COL_START_V9:MATCHUP_COL_END_V9] = 0.0
        inv_std[MATCHUP_COL_START_V9:MATCHUP_COL_END_V9] = 1.0
    x_norm_all = ((x_all - mean) * inv_std).astype(np.float32)

    phase_all = _phase_buckets_array(tick_all, x_all)
    late_15m_all = phase_all == (NUM_PHASE_BUCKETS - 1)
    early_erm_all = (
        (tick_all < 4032)
        if tick_all is not None
        else (x_all[:, 7] < (math.log1p(4032.0 / 1344.0) / 3.0))
    )

    if is_v6_plus:
        phase_mult_tbl = np.asarray(
            [1.0, 1.05, 1.65 if is_v7_plus else 1.50, 1.25], dtype=np.float32
        )
        sw_v6 = phase_mult_tbl[phase_all].copy()
        tr_mean_sw = float(sw_v6[tr_m].mean()) if tr_m.any() else 1.0
        if tr_mean_sw > 1e-6:
            sw_v6[tr_m] = sw_v6[tr_m] / tr_mean_sw
        sw_v6[va_m] = 1.0
        sw_all = sw_v6

    dom_cols_t = torch.tensor(DOMAIN_MASK_COLS, dtype=torch.long, device=device)
    pro_def_n = torch.tensor(
        [
            (DOMAIN_PRO_DEFAULTS[k] - float(mean[c])) * float(inv_std[c])
            for k, c in enumerate(DOMAIN_MASK_COLS)
        ],
        dtype=torch.float32,
        device=device,
    )
    race_cols_use = (
        (*ENEMY_RACE_COLS, ENEMY_RACE_KNOWN_COL_V5, *range(MATCHUP_COL_START_V9, MATCHUP_COL_END_V9))
        if is_v9
        else ((*ENEMY_RACE_COLS, ENEMY_RACE_KNOWN_COL_V5) if is_v5_plus else ENEMY_RACE_COLS)
    )
    race_cols_t = torch.tensor(race_cols_use, dtype=torch.long, device=device)
    race_zero_n = torch.tensor(
        [(0.0 - float(mean[c])) * float(inv_std[c]) for c in race_cols_use],
        dtype=torch.float32,
        device=device,
    )

    x_d = torch.from_numpy(x_norm_all).to(device)
    # Identify genuinely continuous feature cols (>= 7, non-binary) for gentle Gaussian noise reg
    cont_mask_np = np.zeros((feat_dim,), dtype=np.float32)
    for col_i in range(7, feat_dim):
        col_v = x_all[tr_m, col_i]
        is_bin = bool(np.all((col_v <= 1e-5) | (np.abs(col_v - 1.0) <= 1e-5)))
        if (not is_bin) and float(raw_std[col_i]) >= 1e-3:
            cont_mask_np[col_i] = 1.0
    if is_v7_plus:
        cont_mask_np[PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] = 0.0
    cont_mask_d = torch.from_numpy(cont_mask_np).to(device).unsqueeze(0)
    yp_d = torch.from_numpy(yp).to(device)
    yt_d = torch.from_numpy(yt).to(device)
    yi_d = torch.from_numpy(yi).to(device)
    sw_d = torch.from_numpy(sw_all).to(device)
    late_15m_d = torch.from_numpy(late_15m_all).to(device)
    early_erm_d = torch.from_numpy(early_erm_all).to(device)
    yhar_d = torch.from_numpy(y_harass_all).to(device) if (is_v6_plus and y_harass_all is not None) else None
    nret_d = torch.from_numpy(n_ret).to(device)
    nnxt_d = torch.from_numpy(n_nxt).to(device)
    ndone_d = torch.from_numpy(n_done).to(device)
    ngam_d = torch.from_numpy(n_gam).to(device)
    mc_d = torch.from_numpy(np.clip(mc_ret, v_min, v_max)).to(device)

    if has_strat:
        assert y_res is not None and y_res_v is not None and y_cmp is not None
        assert y_cmp_m is not None and y_end is not None and y_end_m is not None
        yres_d = torch.from_numpy(y_res).to(device)
        yresv_d = torch.from_numpy(y_res_v).to(device)
        ycmp_d = torch.from_numpy(y_cmp).to(device)
        ycmpm_d = torch.from_numpy(y_cmp_m).to(device)
        yend_d = torch.from_numpy(y_end).to(device)
        yendm_d = torch.from_numpy(y_end_m).to(device)
        res_pw = torch.from_numpy(_compute_pos_weights(y_res[tr_m], y_res_v[tr_m])).to(device)
        cmp_ls_d: torch.Tensor | None = None
        if is_v6_plus:
            # Keep common comp heads un-distorted (pos_weight=1.0 for rate >= 0.08) with tiny
            # 0.02 label smoothing ONLY on high-prevalence heads (>= 15%) to tighten 15m+ ECE,
            # while keeping 0.0 smoothing + up to 5.5x pos_weight on ultra-rare heads for AP.
            cmp_pw_np = np.ones((num_comp,), dtype=np.float32)
            cmp_ls_np = np.zeros((num_comp,), dtype=np.float32)
            for c_i in range(num_comp):
                mc_tr = y_cmp_m[tr_m, c_i]
                if mc_tr.sum() >= 10:
                    pos_c = float((y_cmp[tr_m][mc_tr, c_i] > 0.5).sum())
                    tot_c = float(mc_tr.sum())
                    rate_c = pos_c / max(tot_c, 1.0)
                    if 0.0 < rate_c < 0.08:
                        cmp_pw_np[c_i] = float(np.clip(((1.0 - rate_c) / rate_c) ** 0.48, 1.0, 6.0))
                    elif rate_c >= 0.20:
                        cmp_ls_np[c_i] = 0.015
            cmp_pw = torch.from_numpy(cmp_pw_np).to(device)
            cmp_ls_d = torch.from_numpy(cmp_ls_np).to(device).unsqueeze(0)
        else:
            cmp_pw = torch.from_numpy(_compute_pos_weights(y_cmp[tr_m], y_cmp_m[tr_m])).to(device)
        end_pw = torch.from_numpy(_compute_pos_weights(y_end[tr_m], y_end_m[tr_m])).to(device)
    else:
        yres_d = yresv_d = ycmp_d = ycmpm_d = yend_d = yendm_d = None
        res_pw = cmp_pw = end_pw = None

    if has_v4_heads:
        assert y_intel is not None and y_intel_m is not None
        assert y_eco is not None and y_eco_m is not None
        yint_d = torch.from_numpy(y_intel).to(device)
        yintm_d = torch.from_numpy(y_intel_m).to(device)
        int_pw = torch.from_numpy(_compute_pos_weights(y_intel[tr_m], y_intel_m[tr_m])).to(device)
        yeco_d = torch.from_numpy(y_eco).to(device)
        yecom_d = torch.from_numpy(y_eco_m).to(device)
    else:
        yint_d = yintm_d = int_pw = yeco_d = yecom_d = None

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

    if is_v6_plus:
        pw_np = np.clip(1.0 / np.power(np.maximum(p_freq, 1e-3), 0.23), 0.65, 2.2)
        pw_np[4] *= 1.72 if is_v7_plus else 1.65  # preserve defensive-anti-allin recall without hurting PvP/PvT acc
        iw_np = np.clip(1.0 / np.power(np.maximum(i_freq, 1e-3), 0.25), 0.6, 2.0)
        if domain_mask_prob is None and not has_both_domains:
            dm_prob = 0.0
    else:
        pw_np = np.clip(1.0 / np.sqrt(np.maximum(p_freq, 1e-3)), 0.5, 2.5)
        iw_np = np.clip(1.0 / np.power(np.maximum(i_freq, 1e-3), 0.30), 0.6, 2.2)
    pw = torch.tensor(pw_np / pw_np.mean(), dtype=torch.float32, device=device)
    iw = torch.tensor(iw_np / iw_np.mean(), dtype=torch.float32, device=device)

    # W29/v8 matchup-prior-aware posture weights (strictly computed on train split, zero
    # hardcoded matchup names): avoids multiplying an already-high matchup prior (e.g. 14%
    # defensive-anti-allin in mirror openings) by a 5.8x global rare-class weight (#738).
    pw_row_d: torch.Tensor | None = None
    if is_v8_plus and matchup_id_all is not None:
        base_pw_norm = (pw_np / pw_np.mean()).astype(np.float32)
        pw_row_np = base_pw_norm[yp].copy()
        for mu_val in np.unique(matchup_id_all[tr_m]):
            if int(mu_val) < 0:
                continue
            mu_tr_mask = tr_m & (matchup_id_all == mu_val)
            n_mu = int(mu_tr_mask.sum())
            if n_mu < 200:
                continue
            mu_freq = np.bincount(yp[mu_tr_mask], minlength=NUM_POSTURES) / float(n_mu)
            mu_pw = np.clip(1.0 / np.power(np.maximum(mu_freq, 1e-3), 0.23), 0.65, 2.2)
            # Only boost class 4 strongly on matchups where defensive-anti-allin is genuinely rare (< 8%)
            mu_pw[4] *= 1.68 if mu_freq[4] < 0.08 else 1.08
            mu_pw = (mu_pw / mu_pw.mean()).astype(np.float32)
            mu_all_mask = matchup_id_all == mu_val
            pw_row_np[mu_all_mask] = mu_pw[yp[mu_all_mask]]
        pw_row_d = torch.from_numpy(pw_row_np).to(device)
    early_0_5m_d = torch.from_numpy((phase_all == 0)).to(device)

    # =========================================================================
    # Phase 1: Deep-Supervised Looped ROA-Star Belief + Intent + Strategic Heads
    # =========================================================================
    net = LoopedMacroMetaNet(
        feature_dim=feat_dim,
        d=d_eff,
        loop_mid_dim=mid_eff,
        max_loops=max_loops,
        pol_h=pol_h_eff,
        strat_h=strat_h_eff,
        num_research=num_research,
        num_comp=num_comp,
        num_intel=num_intel,
        num_eco_targets=num_eco,
        crit_h=crit_h_eff,
        use_step_emb=use_step_emb,
        dropout=dropout,
    ).to(device)
    v_aux = nn.Linear(d_eff, 1).to(device)
    harass_aux = nn.Linear(d_eff, 1).to(device) if yhar_d is not None else None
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
    if harass_aux is not None:
        enc_pol_params.extend(list(harass_aux.parameters()))
    if net.step_emb is not None:
        enc_pol_params.append(net.step_emb)
    if has_strat:
        assert (
            net.strat_fc is not None
            and net.strat_ln is not None
            and net.research_head is not None
            and net.comp_head is not None
            and net.endgame_head is not None
        )
        enc_pol_params.extend(
            list(net.strat_fc.parameters())
            + list(net.strat_ln.parameters())
            + list(net.research_head.parameters())
            + list(net.comp_head.parameters())
            + list(net.endgame_head.parameters())
        )
    if has_v4_heads and net.intel_head is not None and net.eco_head is not None:
        enc_pol_params.extend(
            list(net.intel_head.parameters()) + list(net.eco_head.parameters())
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
    ema_net = copy.deepcopy(net).eval() if is_v6_plus else None
    if ema_net is not None:
        for p_e in ema_net.parameters():
            p_e.requires_grad_(False)
    half_bs = max(32, batch_size // 2)
    v7_warmup_ep = min(7, max(2, belief_epochs // 3)) if is_v7_plus else 0
    tick_tr = tick_all[tr_m] if tick_all is not None else None
    tick_va = tick_all[va_m] if tick_all is not None else None
    done_tr = done[tr_m]
    done_va = done[va_m]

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
        if is_v7_plus and ep > v7_warmup_ep and (ep == v7_warmup_ep + 1 or (ep - v7_warmup_ep - 1) % 3 == 0):
            roll_src = ema_net if (ema_net is not None and ep >= 4) else net
            x_tr_roll = rollout_prev_posture_features(
                roll_src,
                x_all[tr_m],
                done_tr,
                tick_tr,
                mean,
                inv_std,
                max_loops=max_loops,
                kl_thresh=kl_thresh,
                min_loops=min_loops,
                fixedpt_eps=fixedpt_eps,
                device=device,
            )
            x_d[tr_idx, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] = torch.from_numpy(
                x_tr_roll[:, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END]
            ).to(device)
        net.train()
        v_aux.train()
        for b in _iter_train_batches():
            bx = x_d[b].clone()
            bsw = sw_d[b]
            bsw_sum = bsw.sum().clamp_min(1e-6)
            if dm_prob > 0.0:
                dm = torch.rand((len(b),), device=device) < dm_prob
                if dm.any():
                    bx[:, dom_cols_t] = torch.where(dm.unsqueeze(-1), pro_def_n, bx[:, dom_cols_t])
            if enemy_race_mask_prob > 0.0:
                rm = torch.rand((len(b),), device=device) < enemy_race_mask_prob
                if is_v6_plus:
                    rm = rm & early_erm_d[b]
                if rm.any():
                    bx[:, race_cols_t] = torch.where(rm.unsqueeze(-1), race_zero_n, bx[:, race_cols_t])
            if is_v7_plus and ep > v7_warmup_ep:
                # Scheduled self-forcing dropout: cold-start zero + wrong-prior perturbation so
                # model never collapses to identity copy or locks in noisy 0-5m early-game errors.
                u_pf = torch.rand((len(b),), device=device)
                if is_v8_plus:
                    zero_cut = torch.where(early_0_5m_d[b], 0.50, 0.35)
                    pert_cut = torch.where(early_0_5m_d[b], 0.65, 0.50)
                    m_zero = u_pf < zero_cut
                    m_pert = (u_pf >= zero_cut) & (u_pf < pert_cut)
                else:
                    m_zero = u_pf < 0.30
                    m_pert = (u_pf >= 0.30) & (u_pf < 0.40)
                if m_zero.any():
                    bx[m_zero, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] = 0.0
                if m_pert.any():
                    n_p = int(m_pert.sum().item())
                    bx[m_pert, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] = 0.0
                    rp_idx = torch.randint(0, NUM_POSTURES, (n_p,), device=device)
                    pert_rows = torch.nonzero(m_pert, as_tuple=False).squeeze(-1)
                    bx[pert_rows, PREV_POSTURE_COL_START + rp_idx] = 1.0
                    bx[pert_rows, PREV_POSTURE_COL_END - 1] = 0.5 * torch.rand((n_p,), device=device)
            if is_v6_plus and feat_dim > 7:
                bx = bx + (0.025 * torch.randn_like(bx)) * cont_mask_d
            outs = net.forward_steps(bx, n_loops=max_loops)
            loss = bx.new_zeros(())
            for wk, (pl, tl, il, h_lat, z_k) in zip(step_w, outs):
                if pw_row_d is not None:
                    lp = (
                        F.cross_entropy(
                            pl,
                            yp_d[b],
                            label_smoothing=(0.02 if is_v6_plus else 0.03),
                            reduction="none",
                        )
                        * pw_row_d[b]
                        * bsw
                    ).sum() / bsw_sum
                else:
                    lp = (
                        F.cross_entropy(
                            pl,
                            yp_d[b],
                            weight=pw,
                            label_smoothing=(0.02 if is_v6_plus else 0.03),
                            reduction="none",
                        )
                        * bsw
                    ).sum() / bsw_sum
                li = (
                    F.cross_entropy(il, yi_d[b], weight=iw, label_smoothing=0.02, reduction="none")
                    * bsw
                ).sum() / bsw_sum
                lt = (
                    F.binary_cross_entropy_with_logits(tl, yt_d[b], reduction="none").mean(dim=-1)
                    * bsw
                ).sum() / bsw_sum
                lv = (
                    F.smooth_l1_loss(v_aux(h_lat).squeeze(-1), mc_d[b], reduction="none") * bsw
                ).sum() / bsw_sum
                step_loss = (2.0 if is_v6_plus else 1.2) * lp + 1.8 * lt + 1.0 * li + 0.6 * lv
                if harass_aux is not None and yhar_d is not None:
                    lh = (
                        F.binary_cross_entropy_with_logits(
                            harass_aux(h_lat).squeeze(-1), yhar_d[b], reduction="none"
                        )
                        * bsw
                    ).sum() / bsw_sum
                    step_loss = step_loss + 0.4 * lh
                if has_strat:
                    assert (
                        yres_d is not None
                        and yresv_d is not None
                        and ycmp_d is not None
                        and ycmpm_d is not None
                        and yend_d is not None
                        and yendm_d is not None
                        and res_pw is not None
                        and cmp_pw is not None
                        and end_pw is not None
                    )
                    rl, cl, el, inl, ecl = net.strat_and_intel_from_z(z_k)
                    l_res = _weighted_multilabel_bce(rl, yres_d[b], yresv_d[b], bsw, res_pw)
                    ycmp_t = (
                        ycmp_d[b] * (1.0 - cmp_ls_d) + 0.5 * cmp_ls_d
                        if cmp_ls_d is not None
                        else ycmp_d[b]
                    )
                    l_cmp = _weighted_multilabel_bce(cl, ycmp_t, ycmpm_d[b], bsw, cmp_pw)
                    l_end = _weighted_multilabel_bce(el, yend_d[b], yendm_d[b], bsw, end_pw)
                    step_loss = (
                        step_loss
                        + (3.8 if is_v7_plus else (2.8 if is_v6_plus else 1.0)) * l_res
                        + (2.2 if is_v7_plus else (1.8 if is_v6_plus else 1.1)) * l_cmp
                        + 1.1 * l_end
                    )
                    if has_v4_heads and inl is not None and ecl is not None:
                        assert yint_d is not None and yintm_d is not None and int_pw is not None
                        assert yeco_d is not None and yecom_d is not None
                        l_int = _weighted_multilabel_bce(
                            inl, yint_d[b], yintm_d[b], bsw, int_pw
                        )
                        if is_v6_plus:
                            l_eco = _asymmetric_eco_huber(
                                ecl,
                                yeco_d[b],
                                yecom_d[b],
                                bsw,
                                late_15m_d[b],
                                beta=0.05,
                                under_pen_prod=(0.25 if is_v8_plus else 0.0),
                            )
                        else:
                            l_eco = _weighted_smooth_l1(
                                ecl, yeco_d[b], yecom_d[b], bsw, beta=0.05
                            )
                        step_loss = step_loss + 1.2 * l_int + (3.0 if is_v7_plus else 2.5) * l_eco
                loss = loss + wk * step_loss
            opt.zero_grad(set_to_none=True)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(enc_pol_params, 2.0)
            opt.step()
            if ema_net is not None:
                with torch.no_grad():
                    for p_e, p_s in zip(ema_net.parameters(), net.parameters()):
                        p_e.data.lerp_(p_s.data, 0.01)
        sched.step()

        eval_net = ema_net if (ema_net is not None and ep >= 4) else net
        eval_net.eval()
        with torch.no_grad():
            if is_v7_plus and (ep > v7_warmup_ep or ep == belief_epochs):
                x_va_roll = rollout_prev_posture_features(
                    eval_net,
                    x_all[va_m],
                    done_va,
                    tick_va,
                    mean,
                    inv_std,
                    max_loops=max_loops,
                    kl_thresh=kl_thresh,
                    min_loops=min_loops,
                    fixedpt_eps=fixedpt_eps,
                    device=device,
                )
                x_va_eval_d = torch.from_numpy(((x_va_roll - mean) * inv_std).astype(np.float32)).to(device)
            else:
                x_va_eval_d = x_d[va_idx]
            pl_v, tl_v, il_v, z_v, loops_v = _infer_adaptive_batch(
                eval_net,
                x_va_eval_d,
                max_loops=max_loops,
                kl_thresh=kl_thresh,
                min_loops=min_loops,
                fixedpt_eps=fixedpt_eps,
            )
            pp_v = F.softmax(pl_v, dim=-1).cpu().numpy()
            tp_v = torch.sigmoid(tl_v).cpu().numpy()
            ip_v = F.softmax(il_v, dim=-1).cpu().numpy()
            strat_auc = 0.0
            intel_auc = 0.0
            eco_r2 = 0.0
            if has_strat:
                assert (
                    y_res is not None
                    and y_res_v is not None
                    and y_cmp is not None
                    and y_cmp_m is not None
                    and y_end is not None
                    and y_end_m is not None
                )
                rl_v, cl_v, el_v, inl_v, ecl_v = eval_net.strat_and_intel_from_z(z_v)
                r_au = _eval_multilabel_head(
                    rl_v.cpu().numpy(), y_res[va_m], y_res_v[va_m], [1.0] * num_research, research_names
                )["macro_auroc"]
                c_au = _eval_multilabel_head(
                    cl_v.cpu().numpy(), y_cmp[va_m], y_cmp_m[va_m], [1.0] * num_comp, comp_names
                )["macro_auroc"]
                e_au = _eval_multilabel_head(
                    el_v.cpu().numpy(), y_end[va_m], y_end_m[va_m], [1.0] * NUM_ENDGAME, endgame_names
                )["macro_auroc"]
                if has_v4_heads and inl_v is not None and ecl_v is not None:
                    assert y_intel is not None and y_intel_m is not None
                    assert y_eco is not None and y_eco_m is not None
                    intel_auc = _eval_multilabel_head(
                        inl_v.cpu().numpy(),
                        y_intel[va_m],
                        y_intel_m[va_m],
                        [1.0] * num_intel,
                        intel_names,
                    )["macro_auroc"]
                    eco_r2 = _eval_eco_targets(
                        ecl_v.cpu().numpy(), y_eco[va_m], y_eco_m[va_m], eco_target_names
                    )["mean_r2"]
                    strat_auc = (r_au + c_au + e_au + intel_auc + max(0.0, eco_r2)) / 5.0
                    r10_au = r_au
                    rare_ap_v = 0.0
                    if is_v6_plus:
                        m10_va = phase_all[va_m] == 2
                        m15_va = phase_all[va_m] == 3
                        if m10_va.any():
                            r10_au = _eval_multilabel_head(
                                rl_v.cpu().numpy()[m10_va],
                                y_res[va_m][m10_va],
                                y_res_v[va_m][m10_va],
                                [1.0] * num_research,
                                research_names,
                            )["macro_auroc"]
                            strat_auc = 0.70 * strat_auc + 0.30 * r10_au
                        if m15_va.any():
                            c15_au = _eval_multilabel_head(
                                cl_v.cpu().numpy()[m15_va],
                                y_cmp[va_m][m15_va],
                                y_cmp_m[va_m][m15_va],
                                [1.0] * num_comp,
                                comp_names,
                            )["macro_auroc"]
                            strat_auc = 0.85 * strat_auc + 0.15 * c15_au
                        if is_v7_plus:
                            cl_np_v = cl_v.cpu().numpy()
                            raps: list[float] = []
                            for rnm in ("battlecruiser", "disruptor", "phoenix", "broodlord", "liberator"):
                                if rnm in comp_names:
                                    ri = comp_names.index(rnm)
                                    mc_r = y_cmp_m[va_m, ri]
                                    if mc_r.sum() >= 10:
                                        yt_r = y_cmp[va_m][mc_r, ri] > 0.5
                                        npos_r = int(yt_r.sum())
                                        if npos_r > 0:
                                            ord_r = np.argsort(-cl_np_v[mc_r, ri], kind="mergesort")
                                            ys_r = yt_r[ord_r]
                                            tp_r = np.cumsum(ys_r, dtype=np.float64)
                                            rk_r = np.arange(1, len(ys_r) + 1, dtype=np.float64)
                                            raps.append(float((tp_r / rk_r)[ys_r].sum() / float(npos_r)))
                            rare_ap_v = float(np.mean(raps)) if raps else 0.0
                else:
                    strat_auc = (r_au + c_au + e_au) / 3.0
                    r10_au = r_au
                    rare_ap_v = 0.0

        p_auc, _ = macro_ovr_auc(yp[va_m], pp_v, NUM_POSTURES)
        p_pred_v = pp_v.argmax(axis=1)
        p_acc_v = float((p_pred_v == yp[va_m]).mean())
        cl_u = roc_auc_score(yt[va_m][unseen_cl_va, 0], tp_v[unseen_cl_va, 0]) if unseen_cl_va.any() else 0.5
        air_u = roc_auc_score(yt[va_m][unseen_air_va, 1], tp_v[unseen_air_va, 1]) if unseen_air_va.any() else 0.5
        i_acc = float((ip_v.argmax(axis=1) == yi[va_m]).mean())
        v6_diag = ""
        if is_v6_plus:
            r1_rec = float((p_pred_v[yp[va_m] == 1] == 1).mean()) if (yp[va_m] == 1).any() else 0.5
            r4_rec = float((p_pred_v[yp[va_m] == 4] == 4).mean()) if (yp[va_m] == 4).any() else 0.5
            pvp_acc = p_acc_v
            pvt_acc = p_acc_v
            if matchup_id_all is not None and matchup_names:
                mu_va = matchup_id_all[va_m]
                if "PvP" in matchup_names:
                    m_pvp = mu_va == matchup_names.index("PvP")
                    if m_pvp.any():
                        pvp_acc = float((p_pred_v[m_pvp] == yp[va_m][m_pvp]).mean())
                if "PvT" in matchup_names:
                    m_pvt = mu_va == matchup_names.index("PvT")
                    if m_pvt.any():
                        pvt_acc = float((p_pred_v[m_pvt] == yp[va_m][m_pvt]).mean())
            min_pr = min(r1_rec, r4_rec)
            if is_v7_plus:
                sel_score = (
                    0.06 * p_auc
                    + 0.10 * min(pvp_acc, pvt_acc)
                    + 0.12 * min_pr
                    + 0.05 * cl_u
                    + 0.05 * air_u
                    + 0.05 * i_acc
                    + 0.29 * strat_auc
                    + 0.28 * rare_ap_v
                )
                v6_diag = f" pvp={pvp_acc:.3f} pvt={pvt_acc:.3f} 2b={r1_rec:.3f} def={r4_rec:.3f} r10={r10_au:.3f} rap={rare_ap_v:.3f}"
            else:
                sel_score = (
                    0.10 * p_auc
                    + 0.14 * min(pvp_acc, pvt_acc)
                    + 0.12 * min_pr
                    + 0.08 * cl_u
                    + 0.08 * air_u
                    + 0.08 * i_acc
                    + 0.40 * strat_auc
                )
                v6_diag = f" pvp={pvp_acc:.3f} pvt={pvt_acc:.3f} 2b={r1_rec:.3f} def={r4_rec:.3f}"
        elif has_v4_heads:
            sel_score = 0.20 * p_auc + 0.15 * cl_u + 0.15 * air_u + 0.12 * i_acc + 0.38 * strat_auc
        elif is_v3:
            sel_score = 0.25 * p_auc + 0.18 * cl_u + 0.18 * air_u + 0.14 * i_acc + 0.25 * strat_auc
        else:
            sel_score = 0.35 * p_auc + 0.25 * cl_u + 0.25 * air_u + 0.15 * i_acc
        can_select = (
            (ep >= max(v7_warmup_ep + 5, 12) or belief_epochs < 14)
            if is_v7_plus
            else ((not is_v6) or (belief_epochs < 8) or (ep >= 6))
        )
        if can_select and sel_score > best_score:
            best_score = sel_score
            best_ep = ep
            best_state = copy.deepcopy(eval_net.state_dict())
        if ep in (1, 3, 5, 8, 10, 12, belief_epochs) or (is_v7_plus and ep == v7_warmup_ep + 1):
            extra = (
                f" strat={strat_auc:.4f} intel={intel_auc:.4f} eco_r2={eco_r2:.4f}{v6_diag}"
                if has_v4_heads
                else (f" strat_auc={strat_auc:.4f}" if is_v3 else "")
            )
            print(
                f"Belief Ep {ep:2d}/{belief_epochs} | E[L]={float(loops_v.float().mean()):.2f} "
                f"post_auc={p_auc:.4f} unseen_cloak={cl_u:.4f} unseen_air={air_u:.4f} "
                f"int={100 * i_acc:5.1f}%{extra}",
                flush=True,
            )

    net.load_state_dict(best_state)
    net.eval()
    print(f"Selected belief checkpoint epoch={best_ep} (score={best_score:.4f})", flush=True)
    if is_v7_plus:
        # Finalize exact online-causal self-rollout features on train and val for Phases 2..7
        x_tr_fin = rollout_prev_posture_features(
            net,
            x_all[tr_m],
            done_tr,
            tick_tr,
            mean,
            inv_std,
            max_loops=max_loops,
            kl_thresh=kl_thresh,
            min_loops=min_loops,
            fixedpt_eps=fixedpt_eps,
            device=device,
        )
        x_va_fin = rollout_prev_posture_features(
            net,
            x_all[va_m],
            done_va,
            tick_va,
            mean,
            inv_std,
            max_loops=max_loops,
            kl_thresh=kl_thresh,
            min_loops=min_loops,
            fixedpt_eps=fixedpt_eps,
            device=device,
        )
        x_all[tr_m, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] = x_tr_fin[
            :, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END
        ]
        x_all[va_m, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] = x_va_fin[
            :, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END
        ]
        x_d[tr_idx, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] = torch.from_numpy(
            x_tr_fin[:, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END]
        ).to(device)
        x_d[va_idx, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END] = torch.from_numpy(
            x_va_fin[:, PREV_POSTURE_COL_START:PREV_POSTURE_COL_END]
        ).to(device)

    # =========================================================================
    # Phase 2: Offline n-step (30s) Twin 51-bin HL-Gauss IQL Critic on Adaptive z
    # =========================================================================
    with torch.no_grad():
        z_chunks: list[torch.Tensor] = []
        pi_chunks: list[torch.Tensor] = []
        for s in range(0, len(x_all), 8192):
            _, _, il_b, z_b, _ = _infer_adaptive_batch(
                net,
                x_d[s : s + 8192],
                max_loops=max_loops,
                kl_thresh=kl_thresh,
                min_loops=min_loops,
                fixedpt_eps=fixedpt_eps,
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
            bsw = sw_d[b]
            bsw_sum = bsw.sum().clamp_min(1e-6)
            br = nret_d[b]
            bnxt = nnxt_d[b]
            bdone = ndone_d[b]
            bgam = ngam_d[b]
            bpi = pi_all_d[b]
            ar = torch.arange(len(b), device=device)

            with torch.no_grad():
                qt = torch.minimum(_eq(q1_tgt(bz))[ar, bi], _eq(q2_tgt(bz))[ar, bi])
            vp = v_net(bz)
            loss_v = expectile_loss(qt - vp, tau=expectile_tau, sample_weight=bsw)

            with torch.no_grad():
                vnxt = v_net(z_all_d[bnxt]).clamp(v_min, v_max)
                ytarg = (br + bgam * (1.0 - bdone) * vnxt).clamp(v_min, v_max)
                ptarg = hl_gauss_probs(ytarg, v_min=v_min, v_max=v_max, n_bins=n_bins)
            q1_all = q1(bz)
            q2_all = q2(bz)
            loss_q = (
                (-(ptarg * F.log_softmax(q1_all[ar, bi], dim=-1)).sum(dim=-1) * bsw).sum() / bsw_sum
                - ((ptarg * F.log_softmax(q2_all[ar, bi], dim=-1)).sum(dim=-1) * bsw).sum() / bsw_sum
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
    # Phase 3: Gentle Pure-IQL AWR Intent Polish (policy_fc + intent_head ONLY; strat untouched!)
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
                bw = awr_w_all[b] * sw_d[b]
                loss_awr = (ce * bw).sum() / bw.sum().clamp_min(1e-6)
                p_cur = F.log_softmax(il, dim=-1)
                q_ref = F.softmax(prior_logits_all[b], dim=-1)
                kl = (q_ref * (torch.log(q_ref.clamp_min(1e-7)) - p_cur)).sum(dim=-1).mean()
                loss = loss_awr + 1.0 * kl
                pol_opt.zero_grad(set_to_none=True)
                loss.backward()
                torch.nn.utils.clip_grad_norm_(pol_params, 2.0)
                pol_opt.step()
        net.eval()

    # Recompute adaptive z_all_d after intent polish
    with torch.no_grad():
        z_chunks2: list[torch.Tensor] = []
        pi_chunks2: list[torch.Tensor] = []
        for s in range(0, len(x_all), 8192):
            _, _, il_b, z_b, _ = _infer_adaptive_batch(
                net,
                x_d[s : s + 8192],
                max_loops=max_loops,
                kl_thresh=kl_thresh,
                min_loops=min_loops,
                fixedpt_eps=fixedpt_eps,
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
            bw = torch.where(pi_pol_all[bi] >= 0.02, 1.0, 0.20) * sw_d[bi].unsqueeze(-1)
            bw_s = bw.sum().clamp_min(1.0)
            q_loss = ((qp - qt).square() * bw).sum() / bw_s
            v_loss = ((vp - vt).square() * sw_d[bi]).sum() / sw_d[bi].sum().clamp_min(1.0)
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
    # Phase 5: Post-hoc Validation Calibration (absorbing pos_weight bias into head.bias!)
    # =========================================================================
    with torch.no_grad():
        pl_v, tl_v, il_v, z_v, loops_va = _infer_adaptive_batch(
            net,
            x_d[va_idx],
            max_loops=max_loops,
            kl_thresh=kl_thresh,
            min_loops=min_loops,
            fixedpt_eps=fixedpt_eps,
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

    calibration: dict[str, Any] = {
        "posture_temp": t_post,
        "threat_temps": [t_cl, t_air],
        "intent_temp": t_int,
    }
    rl_vn = cl_vn = el_vn = inl_vn = ecl_vn = None
    if has_strat:
        assert (
            y_res is not None
            and y_res_v is not None
            and y_cmp is not None
            and y_cmp_m is not None
            and y_end is not None
            and y_end_m is not None
            and net.research_head is not None
            and net.comp_head is not None
            and net.endgame_head is not None
        )
        with torch.no_grad():
            rl_v, cl_v, el_v, inl_v, ecl_v = net.strat_and_intel_from_z(z_v)
            rl_raw = rl_v.cpu().numpy()
            cl_raw = cl_v.cpu().numpy()
            el_raw = el_v.cpu().numpy()
            inl_raw = inl_v.cpu().numpy() if inl_v is not None else None
            ecl_vn = ecl_v.cpu().numpy() if ecl_v is not None else None

        res_temps: list[float] = []
        cmp_temps: list[float] = []
        end_temps: list[float] = []
        intel_temps: list[float] = []
        res_global_biases: list[float] = []
        cmp_global_biases: list[float] = []
        end_global_biases: list[float] = []
        intel_global_biases: list[float] = []
        with torch.no_grad():
            for c in range(num_research):
                mc = y_res_v[va_m, c] if y_res_v.ndim == 2 else y_res_v[va_m]
                if is_v6_plus:
                    tc, bc = fit_phase_temp_and_bias_binary(rl_raw[mc, c], y_res[va_m][mc, c])
                    res_global_biases.append(bc)
                else:
                    tc, bc = fit_temp_and_bias_binary(rl_raw[mc, c], y_res[va_m][mc, c])
                    net.research_head.bias[c] += bc
                res_temps.append(tc)
            for c in range(num_comp):
                mc = y_cmp_m[va_m, c]
                if is_v6_plus:
                    tc, bc = fit_phase_temp_and_bias_binary(cl_raw[mc, c], y_cmp[va_m][mc, c])
                    cmp_global_biases.append(bc)
                else:
                    tc, bc = fit_temp_and_bias_binary(cl_raw[mc, c], y_cmp[va_m][mc, c])
                    net.comp_head.bias[c] += bc
                cmp_temps.append(tc)
            for c in range(NUM_ENDGAME):
                mc = y_end_m[va_m]
                if is_v6_plus:
                    tc, bc = fit_phase_temp_and_bias_binary(el_raw[mc, c], y_end[va_m][mc, c])
                    end_global_biases.append(bc)
                else:
                    tc, bc = fit_temp_and_bias_binary(el_raw[mc, c], y_end[va_m][mc, c])
                    net.endgame_head.bias[c] += bc
                end_temps.append(tc)
            if has_v4_heads and net.intel_head is not None and inl_raw is not None:
                assert y_intel is not None and y_intel_m is not None
                for c in range(num_intel):
                    mc = y_intel_m[va_m, c]
                    if is_v6_plus:
                        tc, bc = fit_phase_temp_and_bias_binary(inl_raw[mc, c], y_intel[va_m][mc, c])
                        intel_global_biases.append(bc)
                    else:
                        tc, bc = fit_temp_and_bias_binary(inl_raw[mc, c], y_intel[va_m][mc, c])
                        net.intel_head.bias[c] += bc
                    intel_temps.append(tc)
            rl_v2, cl_v2, el_v2, inl_v2, ecl_v2 = net.strat_and_intel_from_z(z_v)
            rl_vn = rl_v2.cpu().numpy()
            cl_vn = cl_v2.cpu().numpy()
            el_vn = el_v2.cpu().numpy()
            inl_vn = inl_v2.cpu().numpy() if inl_v2 is not None else None
            ecl_vn = ecl_v2.cpu().numpy() if ecl_v2 is not None else None

        calibration["research_temps"] = res_temps
        calibration["comp_temps"] = cmp_temps
        calibration["endgame_temps"] = end_temps
        if has_v4_heads:
            calibration["intel_temps"] = intel_temps

        if is_v6_plus:
            pb_va = phase_all[va_m]
            phase_post_temps: list[float] = []
            phase_int_temps: list[float] = []
            phase_thr_temps: list[list[float]] = []
            phase_res_t: list[list[float]] = []
            phase_res_b: list[list[float]] = []
            phase_cmp_t: list[list[float]] = []
            phase_cmp_b: list[list[float]] = []
            phase_end_t: list[list[float]] = []
            phase_end_b: list[list[float]] = []
            phase_itl_t: list[list[float]] = []
            phase_itl_b: list[list[float]] = []
            for b in range(NUM_PHASE_BUCKETS):
                bm = pb_va == b
                phase_post_temps.append(
                    fit_temperature_multiclass(pl_vn[bm], yp[va_m][bm]) if int(bm.sum()) >= 20 else t_post
                )
                phase_int_temps.append(
                    fit_temperature_multiclass(il_vn[bm], yi[va_m][bm]) if int(bm.sum()) >= 20 else t_int
                )
                phase_thr_temps.append([
                    fit_temperature_binary(tl_vn[bm, 0], yt[va_m][bm, 0]) if int(bm.sum()) >= 20 else t_cl,
                    fit_temperature_binary(tl_vn[bm, 1], yt[va_m][bm, 1]) if int(bm.sum()) >= 20 else t_air,
                ])
                rt_row, rb_row = [], []
                for c in range(num_research):
                    mc = bm & (y_res_v[va_m, c] if y_res_v.ndim == 2 else y_res_v[va_m])
                    tc, bc = fit_phase_temp_and_bias_binary(
                        rl_vn[mc, c], y_res[va_m][mc, c], fallback_t=res_temps[c], fallback_b=res_global_biases[c]
                    )
                    rt_row.append(tc)
                    rb_row.append(bc)
                phase_res_t.append(rt_row)
                phase_res_b.append(rb_row)

                ct_row, cb_row = [], []
                for c in range(num_comp):
                    mc = bm & y_cmp_m[va_m, c]
                    tc, bc = fit_phase_temp_and_bias_binary(
                        cl_vn[mc, c], y_cmp[va_m][mc, c], fallback_t=cmp_temps[c], fallback_b=cmp_global_biases[c]
                    )
                    ct_row.append(tc)
                    cb_row.append(bc)
                phase_cmp_t.append(ct_row)
                phase_cmp_b.append(cb_row)

                et_row, eb_row = [], []
                for c in range(NUM_ENDGAME):
                    mc = bm & y_end_m[va_m]
                    tc, bc = fit_phase_temp_and_bias_binary(
                        el_vn[mc, c], y_end[va_m][mc, c], fallback_t=end_temps[c], fallback_b=end_global_biases[c]
                    )
                    et_row.append(tc)
                    eb_row.append(bc)
                phase_end_t.append(et_row)
                phase_end_b.append(eb_row)

                it_row, ib_row = [], []
                assert y_intel is not None and y_intel_m is not None and inl_vn is not None
                for c in range(num_intel):
                    mc = bm & y_intel_m[va_m, c]
                    tc, bc = fit_phase_temp_and_bias_binary(
                        inl_vn[mc, c], y_intel[va_m][mc, c], fallback_t=intel_temps[c], fallback_b=intel_global_biases[c]
                    )
                    it_row.append(tc)
                    ib_row.append(bc)
                phase_itl_t.append(it_row)
                phase_itl_b.append(ib_row)

            cmp_t_arr = np.asarray(phase_cmp_t, dtype=np.float32)
            cmp_b_arr = np.asarray(phase_cmp_b, dtype=np.float32)
            cmp_probs_va = _np_sigmoid(cl_vn / cmp_t_arr[pb_va] + cmp_b_arr[pb_va])
            comp_base_rates: list[float] = []
            comp_cal_thresholds: list[float] = []
            for c in range(num_comp):
                mc = y_cmp_m[va_m, c]
                br, tau = _fit_calibrated_binary_threshold(cmp_probs_va[mc, c], y_cmp[va_m][mc, c])
                comp_base_rates.append(br)
                comp_cal_thresholds.append(tau)
            threat_base_rates = [
                round(float(yt[va_m, 0].mean()), 5),
                round(float(yt[va_m, 1].mean()), 5),
            ]
            calibration.update(
                {
                    "phase_posture_temps": phase_post_temps,
                    "phase_intent_temps": phase_int_temps,
                    "phase_threat_temps": phase_thr_temps,
                    "phase_research_temps": phase_res_t,
                    "phase_research_biases": phase_res_b,
                    "phase_comp_temps": phase_cmp_t,
                    "phase_comp_biases": phase_cmp_b,
                    "phase_endgame_temps": phase_end_t,
                    "phase_endgame_biases": phase_end_b,
                    "phase_intel_temps": phase_itl_t,
                    "phase_intel_biases": phase_itl_b,
                    "comp_base_rates": comp_base_rates,
                    "comp_calibrated_thresholds": comp_cal_thresholds,
                    "threat_base_rates": threat_base_rates,
                }
            )
            if is_v9:
                mu_va = _matchup_indices_from_x(x_all[va_m])
                p_post_arr = np.asarray(phase_post_temps, dtype=np.float32)
                p_int_arr = np.asarray(phase_int_temps, dtype=np.float32)
                p_thr_arr = np.asarray(phase_thr_temps, dtype=np.float32)
                p_res_t_arr = np.asarray(phase_res_t, dtype=np.float32)
                p_res_b_arr = np.asarray(phase_res_b, dtype=np.float32)
                p_end_t_arr = np.asarray(phase_end_t, dtype=np.float32)
                p_end_b_arr = np.asarray(phase_end_b, dtype=np.float32)
                p_itl_t_arr = np.asarray(phase_itl_t, dtype=np.float32)
                p_itl_b_arr = np.asarray(phase_itl_b, dtype=np.float32)

                pl_pb = pl_vn / np.maximum(p_post_arr[pb_va][:, None], 1e-4)
                il_pb = il_vn / np.maximum(p_int_arr[pb_va][:, None], 1e-4)
                tl_pb = tl_vn / np.maximum(p_thr_arr[pb_va], 1e-4)
                rl_pb = rl_vn / np.maximum(p_res_t_arr[pb_va], 1e-4) + p_res_b_arr[pb_va]
                cl_pb = cl_vn / np.maximum(cmp_t_arr[pb_va], 1e-4) + cmp_b_arr[pb_va]
                el_pb = el_vn / np.maximum(p_end_t_arr[pb_va], 1e-4) + p_end_b_arr[pb_va]
                assert inl_vn is not None and y_intel is not None and y_intel_m is not None
                inl_pb = inl_vn / np.maximum(p_itl_t_arr[pb_va], 1e-4) + p_itl_b_arr[pb_va]

                mu_post_t: list[float] = []
                mu_int_t: list[float] = []
                mu_thr_t: list[list[float]] = []
                mu_thr_br: list[list[float]] = []
                mu_res_t: list[list[float]] = []
                mu_res_b: list[list[float]] = []
                mu_cmp_t: list[list[float]] = []
                mu_cmp_b: list[list[float]] = []
                mu_end_t: list[list[float]] = []
                mu_end_b: list[list[float]] = []
                mu_itl_t: list[list[float]] = []
                mu_itl_b: list[list[float]] = []

                late_va = pb_va == (NUM_PHASE_BUCKETS - 1)

                def _fit_resid_tb(z_col: np.ndarray, y_col: np.ndarray, is_late: np.ndarray) -> tuple[float, float]:
                    if len(y_col) < 100:
                        return 1.0, 0.0
                    pos = int((y_col > 0.5).sum())
                    if pos < 25 or pos > len(y_col) - 25:
                        return 1.0, 0.0
                    tf, _ = fit_phase_temp_and_bias_binary(z_col, y_col, fallback_t=1.0, fallback_b=0.0)
                    tf_c = float(np.clip(tf, 0.75, 1.45))
                    lg_0 = np.asarray(z_col, dtype=np.float64)
                    yt_c = np.asarray(y_col, dtype=np.float64)
                    lg_c = lg_0 / tf_c
                    p_bar = float(np.clip(yt_c.mean(), 1e-5, 1.0 - 1e-5))
                    b_c = float(np.clip(math.log(p_bar / (1.0 - p_bar)) - float(lg_c.mean()), -0.85, 0.85))
                    for _ in range(8):
                        pp = _np_sigmoid(lg_c + b_c)
                        grad = float(pp.mean() - p_bar)
                        hess = float(max(float((pp * (1.0 - pp)).mean()), 1e-5))
                        b_c = float(np.clip(b_c - grad / hess, -0.85, 0.85))
                    p0 = _np_sigmoid(lg_0)
                    ece_all_0 = float(binary_ece(yt_c, p0))
                    has_late = int(is_late.sum()) >= 30 and 0 < int((yt_c[is_late] > 0.5).sum()) < int(is_late.sum())
                    ece_late_0 = float(binary_ece(yt_c[is_late], p0[is_late])) if has_late else 0.0
                    # Damp residual (t, b) toward identity (1.0, 0.0) so it strictly improves matchup ECE
                    # without degrading 15m+ late-game calibration.
                    for alpha in (1.0, 0.65, 0.35, 0.15, 0.0):
                        t_a = 1.0 + alpha * (tf_c - 1.0)
                        b_a = alpha * b_c
                        pa = _np_sigmoid(lg_0 / t_a + b_a)
                        ece_all_a = float(binary_ece(yt_c, pa))
                        ece_late_a = float(binary_ece(yt_c[is_late], pa[is_late])) if has_late else 0.0
                        if alpha == 0.0 or (
                            ece_all_a <= ece_all_0 + 1e-4
                            and (not has_late or ece_late_a <= max(ece_late_0 + 0.002, 0.028))
                        ):
                            return round(t_a, 4), round(b_a, 4)
                    return 1.0, 0.0

                for m in range(NUM_MATCHUPS):
                    mm = mu_va == m
                    if int(mm.sum()) >= 30:
                        mp_t = float(np.clip(fit_temperature_multiclass(pl_pb[mm], yp[va_m][mm]), 0.50, 2.50))
                        mi_t = float(np.clip(fit_temperature_multiclass(il_pb[mm], yi[va_m][mm]), 0.50, 2.50))
                        mt0 = float(np.clip(fit_temperature_binary(tl_pb[mm, 0], yt[va_m][mm, 0]), 0.50, 2.50))
                        mt1 = float(np.clip(fit_temperature_binary(tl_pb[mm, 1], yt[va_m][mm, 1]), 0.50, 2.50))
                        mu_post_t.append(round(mp_t, 4))
                        mu_int_t.append(round(mi_t, 4))
                        mu_thr_t.append([round(mt0, 4), round(mt1, 4)])
                        mu_thr_br.append([round(float(yt[va_m][mm, 0].mean()), 5), round(float(yt[va_m][mm, 1].mean()), 5)])
                    else:
                        mu_post_t.append(1.0)
                        mu_int_t.append(1.0)
                        mu_thr_t.append([1.0, 1.0])
                        mu_thr_br.append(list(threat_base_rates))

                    rt_r, rb_r = [], []
                    for c in range(num_research):
                        mc = mm & (y_res_v[va_m, c] if y_res_v.ndim == 2 else y_res_v[va_m])
                        tf, bf = _fit_resid_tb(rl_pb[mc, c], y_res[va_m][mc, c], late_va[mc])
                        rt_r.append(tf)
                        rb_r.append(bf)
                    mu_res_t.append(rt_r)
                    mu_res_b.append(rb_r)

                    ct_r, cb_r = [], []
                    for c in range(num_comp):
                        mc = mm & y_cmp_m[va_m, c]
                        tf, bf = _fit_resid_tb(cl_pb[mc, c], y_cmp[va_m][mc, c], late_va[mc])
                        ct_r.append(tf)
                        cb_r.append(bf)
                    mu_cmp_t.append(ct_r)
                    mu_cmp_b.append(cb_r)

                    et_r, eb_r = [], []
                    for c in range(NUM_ENDGAME):
                        mc = mm & y_end_m[va_m]
                        tf, bf = _fit_resid_tb(el_pb[mc, c], y_end[va_m][mc, c], late_va[mc])
                        et_r.append(tf)
                        eb_r.append(bf)
                    mu_end_t.append(et_r)
                    mu_end_b.append(eb_r)

                    it_r, ib_r = [], []
                    for c in range(num_intel):
                        mc = mm & y_intel_m[va_m, c]
                        tf, bf = _fit_resid_tb(inl_pb[mc, c], y_intel[va_m][mc, c], late_va[mc])
                        it_r.append(tf)
                        ib_r.append(bf)
                    mu_itl_t.append(it_r)
                    mu_itl_b.append(ib_r)

                mu_cmp_t_arr = np.asarray(mu_cmp_t, dtype=np.float32)
                mu_cmp_b_arr = np.asarray(mu_cmp_b, dtype=np.float32)
                cl_final = cl_pb.copy()
                known_va = (mu_va >= 0) & (mu_va < NUM_MATCHUPS)
                if known_va.any():
                    mk_va = mu_va[known_va]
                    cl_final[known_va] = cl_final[known_va] / np.maximum(mu_cmp_t_arr[mk_va], 1e-4) + mu_cmp_b_arr[mk_va]
                cmp_probs_va_final = _np_sigmoid(cl_final)

                mu_cmp_br: list[list[float]] = []
                mu_cmp_thr: list[list[float]] = []
                for m in range(NUM_MATCHUPS):
                    mm = mu_va == m
                    br_r, thr_r = [], []
                    for c in range(num_comp):
                        mc = mm & y_cmp_m[va_m, c]
                        if int(mc.sum()) >= 20:
                            yc_m = y_cmp[va_m][mc, c]
                            pos_m = int((yc_m > 0.5).sum())
                            br_m, tau_m = _fit_calibrated_binary_threshold(cmp_probs_va_final[mc, c], yc_m)
                            if pos_m < 10 or br_m < 0.005:
                                tau_m = round(max(0.50, float(comp_cal_thresholds[c])), 4)
                            br_r.append(br_m)
                            thr_r.append(tau_m)
                        else:
                            br_r.append(0.0)
                            thr_r.append(round(max(0.50, float(comp_cal_thresholds[c])), 4))
                    mu_cmp_br.append(br_r)
                    mu_cmp_thr.append(thr_r)

                calibration.update(
                    {
                        "matchup_posture_temps": mu_post_t,
                        "matchup_intent_temps": mu_int_t,
                        "matchup_threat_temps": mu_thr_t,
                        "matchup_research_temps": mu_res_t,
                        "matchup_research_biases": mu_res_b,
                        "matchup_comp_temps": mu_cmp_t,
                        "matchup_comp_biases": mu_cmp_b,
                        "matchup_endgame_temps": mu_end_t,
                        "matchup_endgame_biases": mu_end_b,
                        "matchup_intel_temps": mu_itl_t,
                        "matchup_intel_biases": mu_itl_b,
                        "matchup_comp_base_rates": mu_cmp_br,
                        "matchup_comp_calibrated_thresholds": mu_cmp_thr,
                        "matchup_threat_base_rates": mu_thr_br,
                    }
                )

    q_rerank_cfg = {
        "beta": float(rerank_beta),
        "min_pro_prob": 0.03,
        "q_clip": 1.0,
    }

    # =========================================================================
    # Phase 6: Export Exact Contract B/C/W11 JSON + Golden Vectors (< 1e-4)
    # =========================================================================
    dims_doc: dict[str, Any] = {
        "d": net.d,
        "loop_mid_dim": net.loop_mid_dim,
        "max_loops": net.max_loops,
        "pol_h": net.pol_h,
        "crit_h": net.crit_h,
    }
    if has_strat:
        dims_doc["strat_h"] = net.strat_h
    if is_v5_plus:
        dims_doc["num_research"] = num_research
    if has_v4_heads:
        dims_doc["num_comp"] = num_comp
        dims_doc["num_intel"] = num_intel
        dims_doc["num_eco_targets"] = num_eco

    ae_doc: dict[str, Any] = {
        "kl_thresh": float(kl_thresh),
        "min_loops": int(min_loops),
    }
    if fixedpt_eps > 0.0:
        ae_doc["fixedpt_eps"] = float(fixedpt_eps)

    weights_doc: dict[str, Any] = {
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
    }
    if net.step_emb is not None:
        weights_doc["step_emb"] = _round_list(net.step_emb.detach().cpu().numpy(), 6)
    if has_strat:
        assert (
            net.strat_fc is not None
            and net.strat_ln is not None
            and net.research_head is not None
            and net.comp_head is not None
            and net.endgame_head is not None
        )
        weights_doc.update(
            {
                "strat_fc": _export_linear(net.strat_fc, 6),
                "strat_ln": _export_ln(net.strat_ln, 6),
                "research_head": _export_linear(net.research_head, 6),
                "comp_head": _export_linear(net.comp_head, 6),
                "endgame_head": _export_linear(net.endgame_head, 6),
            }
        )
    if has_v4_heads and net.intel_head is not None and net.eco_head is not None:
        weights_doc["intel_head"] = _export_linear(net.intel_head, 6)
        weights_doc["eco_head"] = _export_linear(net.eco_head, 6)

    extra_names: dict[str, Any] = {}
    if has_strat:
        extra_names.update(
            {
                "research_names": research_names,
                "comp_names": comp_names,
                "endgame_names": endgame_names,
            }
        )
    if has_v4_heads:
        extra_names["intel_names"] = intel_names
        extra_names["eco_target_names"] = eco_target_names
    if is_v9:
        extra_names["matchup_names"] = list(MATCHUP_NAMES_V9)

    bundle: dict[str, Any] = {
        "schema": schema_ver,
        "name": schema_name,
        "step_loops": STEP_LOOPS,
        "feature_dim": feat_dim,
        "feature_names": feature_names,
        "posture_names": posture_names,
        "threat_names": threat_names,
        "intent_names": intent_names,
        **extra_names,
        "dims": dims_doc,
        "adaptive_exit": ae_doc,
        "norm": {
            "mean": _round_list(mean, 6),
            "inv_std": _round_list(inv_std, 6),
        },
        "weights": weights_doc,
        "calibration": calibration,
        "q_rerank": q_rerank_cfg,
    }
    validate_macro_bundle(bundle)

    out_dir.mkdir(parents=True, exist_ok=True)
    model_fname = (
        "macro_meta_v9.json"
        if is_v9
        else (
            "macro_meta_v8.json"
            if is_v8
            else (
                "macro_meta_v7.json"
                if is_v7
                else (
                    "macro_meta_v6.json"
                    if is_v6
                    else (
                        "macro_meta_v5.json"
                        if is_v5
                        else ("macro_meta_v4.json" if is_v4 else ("macro_meta_v3.json" if is_v3 else "macro_meta_v1.json"))
                    )
                )
            )
        )
    )
    model_path = out_dir / model_fname
    model_bytes = (
        json.dumps(bundle, separators=(",", ":"), allow_nan=False) + "\n"
    ).encode("utf-8")
    model_path.write_bytes(model_bytes)
    model_sha = hashlib.sha256(model_bytes).hexdigest()

    # Build 30 deterministic golden vectors (Pro + AI Arena + Endgame for v3/v4/v5),
    # strictly filtered away from the exit threshold boundary!
    reloaded = load_macro_net_from_bundle(bundle).eval()
    va_global = np.flatnonzero(va_m)
    rng = np.random.default_rng(seed + 13)
    golden_cases: list[dict[str, Any]] = []
    max_diff = 0.0
    norm_mean_t = torch.tensor(bundle["norm"]["mean"], dtype=torch.float32)
    norm_inv_t = torch.tensor(bundle["norm"]["inv_std"], dtype=torch.float32)

    aia_pool_va = va_global[src[va_global] == 1]
    if has_strat:
        end_va = x_all[va_global, 55] >= 0.5
        if len(aia_pool_va) > 0:
            pools: list[tuple[str, np.ndarray, int]] = [
                ("pro_endgame", va_global[(src[va_global] == 0) & end_va], 8),
                ("pro", va_global[(src[va_global] == 0) & (~end_va)], 10),
                ("aiarena", aia_pool_va, 12),
            ]
        else:
            pools = [
                ("pro_endgame", va_global[(src[va_global] == 0) & end_va], 12),
                ("pro", va_global[(src[va_global] == 0) & (~end_va)], 18),
            ]
    else:
        if len(aia_pool_va) > 0:
            pools = [
                ("pro", va_global[src[va_global] == 0], 15),
                ("aiarena", aia_pool_va, 15),
            ]
        else:
            pools = [("pro", va_global[src[va_global] == 0], 30)]

    used_g: set[int] = set()
    for tag, pool, target_n in pools:
        if len(pool) == 0:
            continue
        order = rng.permutation(pool)
        picked = 0
        for idx_g in order:
            if picked >= target_n:
                break
            if int(idx_g) in used_g:
                continue
            x_raw = x_all[int(idx_g)]
            ref_fix = reference_macro_forward(bundle, x_raw, adaptive=False)
            ref_adp = reference_macro_forward(bundle, x_raw, adaptive=True)
            if fixedpt_eps > 0.0 and any(
                abs(rv - fixedpt_eps) <= 0.05 * fixedpt_eps for rv in ref_fix["step_rels"]
            ):
                continue
            if fixedpt_eps <= 0.0 and kl_thresh > 0.0 and any(
                abs(kv - kl_thresh) <= 0.05 * kl_thresh for kv in ref_fix["step_kls"]
            ):
                continue
            with torch.no_grad():
                xn_t = ((torch.from_numpy(x_raw) - norm_mean_t) * norm_inv_t).unsqueeze(0)
                pl_f, tl_f, il_f, _, z_f = reloaded.forward_steps(xn_t, n_loops=max_loops)[-1]
                qv_f, vv_f = reloaded.critic_from_z(z_f)
                pl_a, tl_a, il_a, z_a, la = _infer_adaptive_batch(
                    reloaded,
                    xn_t,
                    max_loops=max_loops,
                    kl_thresh=kl_thresh,
                    min_loops=min_loops,
                    fixedpt_eps=fixedpt_eps,
                )
                qv_a, vv_a = reloaded.critic_from_z(z_a)
            if int(la[0].item()) != int(ref_adp["loops_used"]):
                continue
            pb_g = _phase_bucket_from_log_tick(float(x_raw[7]))
            mu_g = _matchup_idx_from_x_row(x_raw) if is_v9 else -1
            pt_g = float(calibration["phase_posture_temps"][pb_g]) if is_v6_plus else float(t_post)
            if mu_g >= 0 and calibration.get("matchup_posture_temps") is not None:
                pt_g *= float(calibration["matchup_posture_temps"][mu_g])
            th_t_g = (
                torch.tensor(calibration["phase_threat_temps"][pb_g], dtype=torch.float32)
                if is_v6_plus
                else torch.tensor([t_cl, t_air], dtype=torch.float32)
            )
            if mu_g >= 0 and calibration.get("matchup_threat_temps") is not None:
                th_t_g = th_t_g * torch.tensor(calibration["matchup_threat_temps"][mu_g], dtype=torch.float32)
            it_g = float(calibration["phase_intent_temps"][pb_g]) if is_v6_plus else float(t_int)
            if mu_g >= 0 and calibration.get("matchup_intent_temps") is not None:
                it_g *= float(calibration["matchup_intent_temps"][mu_g])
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
                            - F.softmax(pl_a[0] / pt_g, dim=-1).numpy()
                        )
                    )
                ),
                float(
                    np.max(
                        np.abs(
                            np.asarray(ref_adp["threat_probs"])
                            - torch.sigmoid(tl_a[0] / th_t_g).numpy()
                        )
                    )
                ),
                float(
                    np.max(
                        np.abs(
                            np.asarray(ref_adp["intent_probs"])
                            - F.softmax(il_a[0] / it_g, dim=-1).numpy()
                        )
                    )
                ),
            ]
            if has_strat:
                with torch.no_grad():
                    rl_f, cl_f, el_f, inl_f, ecl_f = reloaded.strat_and_intel_from_z(z_f)
                    rl_a, cl_a, el_a, inl_a, ecl_a = reloaded.strat_and_intel_from_z(z_a)
                if is_v6_plus:
                    rt_t = torch.tensor(calibration["phase_research_temps"][pb_g], dtype=torch.float32)
                    rb_t = torch.tensor(calibration["phase_research_biases"][pb_g], dtype=torch.float32)
                    ct_t = torch.tensor(calibration["phase_comp_temps"][pb_g], dtype=torch.float32)
                    cb_t = torch.tensor(calibration["phase_comp_biases"][pb_g], dtype=torch.float32)
                    et_t = torch.tensor(calibration["phase_endgame_temps"][pb_g], dtype=torch.float32)
                    eb_t = torch.tensor(calibration["phase_endgame_biases"][pb_g], dtype=torch.float32)
                else:
                    rt_t = torch.tensor(calibration["research_temps"], dtype=torch.float32)
                    rb_t = torch.zeros_like(rt_t)
                    ct_t = torch.tensor(calibration["comp_temps"], dtype=torch.float32)
                    cb_t = torch.zeros_like(ct_t)
                    et_t = torch.tensor(calibration["endgame_temps"], dtype=torch.float32)
                    eb_t = torch.zeros_like(et_t)
                res_za = rl_a[0] / rt_t + rb_t
                cmp_za = cl_a[0] / ct_t + cb_t
                end_za = el_a[0] / et_t + eb_t
                if mu_g >= 0 and calibration.get("matchup_research_temps") is not None:
                    res_za = res_za / torch.tensor(calibration["matchup_research_temps"][mu_g], dtype=torch.float32) + torch.tensor(
                        calibration["matchup_research_biases"][mu_g], dtype=torch.float32
                    )
                    cmp_za = cmp_za / torch.tensor(calibration["matchup_comp_temps"][mu_g], dtype=torch.float32) + torch.tensor(
                        calibration["matchup_comp_biases"][mu_g], dtype=torch.float32
                    )
                    end_za = end_za / torch.tensor(calibration["matchup_endgame_temps"][mu_g], dtype=torch.float32) + torch.tensor(
                        calibration["matchup_endgame_biases"][mu_g], dtype=torch.float32
                    )
                diffs.extend(
                    [
                        float(np.max(np.abs(np.asarray(ref_fix["research_logits"]) - rl_f[0].numpy()))),
                        float(np.max(np.abs(np.asarray(ref_fix["comp_logits"]) - cl_f[0].numpy()))),
                        float(np.max(np.abs(np.asarray(ref_fix["endgame_logits"]) - el_f[0].numpy()))),
                        float(
                            np.max(
                                np.abs(
                                    np.asarray(ref_adp["research_probs"])
                                    - torch.sigmoid(res_za).numpy()
                                )
                            )
                        ),
                        float(
                            np.max(
                                np.abs(
                                    np.asarray(ref_adp["comp_probs"])
                                    - torch.sigmoid(cmp_za).numpy()
                                )
                            )
                        ),
                        float(
                            np.max(
                                np.abs(
                                    np.asarray(ref_adp["endgame_probs"])
                                    - torch.sigmoid(end_za).numpy()
                                )
                            )
                        ),
                    ]
                )
                if has_v4_heads and inl_f is not None and inl_a is not None and ecl_f is not None and ecl_a is not None:
                    if is_v6_plus:
                        it_t = torch.tensor(calibration["phase_intel_temps"][pb_g], dtype=torch.float32)
                        ib_t = torch.tensor(calibration["phase_intel_biases"][pb_g], dtype=torch.float32)
                    else:
                        it_t = torch.tensor(calibration["intel_temps"], dtype=torch.float32)
                        ib_t = torch.zeros_like(it_t)
                    int_za = inl_a[0] / it_t + ib_t
                    if mu_g >= 0 and calibration.get("matchup_intel_temps") is not None:
                        int_za = int_za / torch.tensor(calibration["matchup_intel_temps"][mu_g], dtype=torch.float32) + torch.tensor(
                            calibration["matchup_intel_biases"][mu_g], dtype=torch.float32
                        )
                    diffs.extend(
                        [
                            float(np.max(np.abs(np.asarray(ref_fix["intel_logits"]) - inl_f[0].numpy()))),
                            float(
                                np.max(
                                    np.abs(
                                        np.asarray(ref_adp["intel_probs"])
                                        - torch.sigmoid(int_za).numpy()
                                    )
                                )
                            ),
                            float(
                                np.max(
                                    np.abs(
                                        np.asarray(ref_fix["eco_targets"])
                                        - ecl_f[0].clamp(0.0, ECO_TARGET_CLAMP_MAX).numpy()
                                    )
                                )
                            ),
                            float(
                                np.max(
                                    np.abs(
                                        np.asarray(ref_adp["eco_targets"])
                                        - ecl_a[0].clamp(0.0, ECO_TARGET_CLAMP_MAX).numpy()
                                    )
                                )
                            ),
                        ]
                    )
            max_diff = max(max_diff, max(diffs))
            fix_keys = [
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
            ]
            adp_keys = [
                "loops_used",
                "posture_probs",
                "threat_probs",
                "intent_probs",
                "q_values",
                "v_value",
                "reranked_intent_probs",
            ]
            if has_strat:
                fix_keys.extend(
                    [
                        "research_logits",
                        "comp_logits",
                        "endgame_logits",
                        "research_probs",
                        "comp_probs",
                        "endgame_probs",
                    ]
                )
                adp_keys.extend(["research_probs", "comp_probs", "endgame_probs"])
            if has_v4_heads:
                fix_keys.extend(["intel_logits", "intel_probs", "eco_targets"])
                adp_keys.extend(["intel_probs", "eco_targets"])
            golden_cases.append(
                {
                    "source": tag,
                    "x": [round(float(v), 6) for v in x_raw],
                    "expected_fixed_max": {k: ref_fix[k] for k in fix_keys},
                    "expected_adaptive": {k: ref_adp[k] for k in adp_keys},
                }
            )
            used_g.add(int(idx_g))
            picked += 1

    # For schema=9, also include 2 unrevealed-Random fallback golden cases (all-0 matchup cols)
    if is_v9 and len(golden_cases) >= 2:
        for base_case in list(golden_cases[:2]):
            x_unk = np.asarray(base_case["x"], dtype=np.float32).copy()
            x_unk[3:6] = 0.0
            x_unk[ENEMY_RACE_KNOWN_COL_V5] = 0.0
            x_unk[MATCHUP_COL_START_V9:MATCHUP_COL_END_V9] = 0.0
            ref_fix_u = reference_macro_forward(bundle, x_unk, adaptive=False)
            ref_adp_u = reference_macro_forward(bundle, x_unk, adaptive=True)
            if fixedpt_eps > 0.0 and any(
                abs(rv - fixedpt_eps) <= 0.05 * fixedpt_eps for rv in ref_fix_u["step_rels"]
            ):
                continue
            if fixedpt_eps <= 0.0 and kl_thresh > 0.0 and any(
                abs(kv - kl_thresh) <= 0.05 * kl_thresh for kv in ref_fix_u["step_kls"]
            ):
                continue
            with torch.no_grad():
                xn_u = ((torch.from_numpy(x_unk) - norm_mean_t) * norm_inv_t).unsqueeze(0)
                pl_au, tl_au, il_au, z_au, la_u = _infer_adaptive_batch(
                    reloaded,
                    xn_u,
                    max_loops=max_loops,
                    kl_thresh=kl_thresh,
                    min_loops=min_loops,
                    fixedpt_eps=fixedpt_eps,
                )
            if int(la_u[0].item()) != int(ref_adp_u["loops_used"]):
                continue
            pb_u = _phase_bucket_from_log_tick(float(x_unk[7]))
            pt_u = float(calibration["phase_posture_temps"][pb_u])
            max_diff = max(
                max_diff,
                float(
                    np.max(
                        np.abs(
                            np.asarray(ref_adp_u["posture_probs"])
                            - F.softmax(pl_au[0] / pt_u, dim=-1).numpy()
                        )
                    )
                ),
            )
            golden_cases.append(
                {
                    "source": "random_unrevealed",
                    "x": [round(float(v), 6) for v in x_unk],
                    "expected_fixed_max": {k: ref_fix_u[k] for k in fix_keys},
                    "expected_adaptive": {k: ref_adp_u[k] for k in adp_keys},
                }
            )

    if not golden_cases or max_diff > 1e-4:
        raise RuntimeError(f"Macro golden verification failed: cases={len(golden_cases)} max_diff={max_diff}")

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

    # =========================================================================
    # Phase 7: Comprehensive Honest Unweighted Evaluation
    # =========================================================================
    def _eval_slice(
        mask: np.ndarray,
        pl_s: np.ndarray,
        tl_s: np.ndarray,
        il_s: np.ndarray,
        qv_s: np.ndarray,
        vv_s: np.ndarray,
        rl_s: np.ndarray | None = None,
        cl_s: np.ndarray | None = None,
        el_s: np.ndarray | None = None,
        inl_s: np.ndarray | None = None,
        ecl_s: np.ndarray | None = None,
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

        out_s: dict[str, Any] = {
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
        if has_strat and rl_s is not None and cl_s is not None and el_s is not None:
            assert (
                y_res is not None
                and y_res_v is not None
                and y_cmp is not None
                and y_cmp_m is not None
                and y_end is not None
                and y_end_m is not None
            )
            out_s["research_head"] = _eval_multilabel_head(
                rl_s[mask], y_res[va_m][mask], y_res_v[va_m][mask], calibration["research_temps"], research_names
            )
            out_s["comp_head"] = _eval_multilabel_head(
                cl_s[mask], y_cmp[va_m][mask], y_cmp_m[va_m][mask], calibration["comp_temps"], comp_names
            )
            out_s["endgame_head"] = _eval_multilabel_head(
                el_s[mask], y_end[va_m][mask], y_end_m[va_m][mask], calibration["endgame_temps"], endgame_names
            )
            if has_v4_heads and inl_s is not None and ecl_s is not None:
                assert y_intel is not None and y_intel_m is not None
                assert y_eco is not None and y_eco_m is not None
                out_s["intel_head"] = _eval_multilabel_head(
                    inl_s[mask],
                    y_intel[va_m][mask],
                    y_intel_m[va_m][mask],
                    calibration["intel_temps"],
                    intel_names,
                )
                out_s["eco_head"] = _eval_eco_targets(
                    ecl_s[mask],
                    y_eco[va_m][mask],
                    y_eco_m[va_m][mask],
                    eco_target_names,
                )
        return out_s

    all_v_mask = np.ones(int(va_m.sum()), dtype=bool)
    with torch.no_grad():
        x_va_m = x_d[va_idx].clone()
        x_va_m[:, dom_cols_t] = pro_def_n
        pl_m, tl_m, il_m, z_m, _ = _infer_adaptive_batch(
            net,
            x_va_m,
            max_loops=max_loops,
            kl_thresh=kl_thresh,
            min_loops=min_loops,
            fixedpt_eps=fixedpt_eps,
        )
        qv_m, vv_m = net.critic_from_z(z_m)
        if has_strat:
            rl_m, cl_m, el_m, inl_m, ecl_m = net.strat_and_intel_from_z(z_m)
            rl_mn = rl_m.cpu().numpy()
            cl_mn = cl_m.cpu().numpy()
            el_mn = el_m.cpu().numpy()
            inl_mn = inl_m.cpu().numpy() if inl_m is not None else None
            ecl_mn = ecl_m.cpu().numpy() if ecl_m is not None else None
        else:
            rl_mn = cl_mn = el_mn = inl_mn = ecl_mn = None
    aia_masked_eval = _eval_slice(
        aia_va_m,
        pl_m.cpu().numpy(),
        tl_m.cpu().numpy(),
        il_m.cpu().numpy(),
        qv_m.cpu().numpy(),
        vv_m.cpu().numpy(),
        rl_mn,
        cl_mn,
        el_mn,
        inl_mn,
        ecl_mn,
    )

    # Counterfactual probes
    with torch.no_grad():
        sub_x = torch.from_numpy(x_all[va_m][: min(8192, int(va_m.sum()))].copy())
        mean_t = torch.from_numpy(mean)
        inv_t = torch.from_numpy(inv_std)

        def _probe(
            xm: torch.Tensor,
        ) -> tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]:
            xn_p = ((xm - mean_t) * inv_t).to(device)
            pl_p, tl_p, il_p, z_p, _ = _infer_adaptive_batch(
                net,
                xn_p,
                max_loops=max_loops,
                kl_thresh=kl_thresh,
                min_loops=min_loops,
                fixedpt_eps=fixedpt_eps,
            )
            qp_p, vp_p = net.critic_from_z(z_p)
            return pl_p, tl_p, il_p, qp_p, vp_p, z_p

        x0 = sub_x.clone()
        x0[:, 31] = 0.0
        x1 = sub_x.clone()
        x1[:, 31] = 1.0
        _, tl0, il0, q0, _, _ = _probe(x0)
        _, tl1, il1, q1_p, _, _ = _probe(x1)

        xa0 = sub_x.clone()
        xa0[:, 30] = 0.0
        xa1 = sub_x.clone()
        xa1[:, 30] = 0.6
        _, tla0, ila0, _, _, za0 = _probe(xa0)
        _, tla1, ila1, _, _, za1 = _probe(xa1)

        xr0 = sub_x.clone()
        xr0[:, 6] = 0.0
        xr0[:, 43] = 0.0
        xr1 = sub_x.clone()
        xr1[:, 6] = 1.0
        xr1[:, 43] = 1.0
        _, _, ilr0, _, _, _ = _probe(xr0)
        _, _, ilr1, _, _, _ = _probe(xr1)

        xf_win = sub_x.clone()
        xf_win[:, 23] = 0.85
        xf_win[:, 24] = 0.0
        xf_win[:, 47] = 0.0
        xf_def = sub_x.clone()
        xf_def[:, 23] = -0.60
        xf_def[:, 24] = 0.80
        xf_def[:, 47] = 1.0
        _, _, _, q_win, v_win, _ = _probe(xf_win)
        _, _, _, q_def, v_def, _ = _probe(xf_def)

        xnat_abs = sub_x.clone()
        xnat_abs[:, 7] = torch.clamp(xnat_abs[:, 7], min=0.50)
        xnat_abs[:, 35] = -1.0
        xnat_pres = sub_x.clone()
        xnat_pres[:, 7] = torch.clamp(xnat_pres[:, 7], min=0.50)
        xnat_pres[:, 35] = 1.0
        pl_na, _, _, _, _, _ = _probe(xnat_abs)
        pl_np, _, _, _, _, _ = _probe(xnat_pres)

        counterfactual_probes: dict[str, float] = {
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

        if has_strat:
            # v3/v4 Probe A: Maxed & banked (196 supply, 78 workers, high bank) vs midgame -> TRIM_WORKERS & REMAX_INFRA
            x_max = sub_x.clone()
            x_max[:, 10] = 0.98
            x_max[:, 13] = 0.98
            x_max[:, 49] = 0.40
            x_max[:, 51] = 0.85
            x_max[:, 55] = 1.0
            x_mid = sub_x.clone()
            x_mid[:, 10] = 0.55
            x_mid[:, 13] = 0.55
            x_mid[:, 49] = 0.40
            x_mid[:, 51] = 0.15
            x_mid[:, 55] = 0.0
            _, _, _, _, _, z_mx = _probe(x_max)
            _, _, _, _, _, z_md = _probe(x_mid)
            _, _, e_mx = net.strat_from_z(z_mx)
            _, _, e_md = net.strat_from_z(z_md)
            et_t = torch.tensor(calibration["endgame_temps"], device=device, dtype=torch.float32)
            p_mx = torch.sigmoid(e_mx / et_t)
            p_md = torch.sigmoid(e_md / et_t)
            counterfactual_probes["maxed_banked_delta_p_trim_workers"] = round(
                float((p_mx[:, 0] - p_md[:, 0]).mean()), 4
            )
            counterfactual_probes["maxed_banked_delta_p_remax_infra"] = round(
                float((p_mx[:, 1] - p_md[:, 1]).mean()), 4
            )
            # v3/v4 Probe B: Enemy air seen -> Viking/Corruptor comp counter lift
            _, ca0, _ = net.strat_from_z(za0)
            _, ca1, _ = net.strat_from_z(za1)
            ct_t = torch.tensor(calibration["comp_temps"], device=device, dtype=torch.float32)
            pc0 = torch.sigmoid(ca0 / ct_t)
            pc1 = torch.sigmoid(ca1 / ct_t)
            counterfactual_probes["air_seen_delta_p_viking_aa"] = round(
                float((pc1[:, 1] - pc0[:, 1]).mean()), 4
            )
            counterfactual_probes["air_seen_delta_p_corruptor_aa"] = round(
                float((pc1[:, 6] - pc0[:, 6]).mean()), 4
            )

        if has_v4_heads and y_intel_m is not None:
            # v4/v5 Probe 1: Fog staleness (cols 60..62: 1.0 -> 0.0, plus v5 col 89 phase_norm_main_staleness: 0.0 -> 1.0)
            x_stale = sub_x.clone()
            x_stale[:, 60:63] = 0.0
            x_fresh = sub_x.clone()
            x_fresh[:, 60:63] = 1.0
            if is_v5:
                x_stale[:, 89] = 1.0
                x_fresh[:, 89] = 0.0
            _, _, _, _, _, z_st = _probe(x_stale)
            _, _, _, _, _, z_fr = _probe(x_fresh)
            _, _, _, i_st, _ = net.strat_and_intel_from_z(z_st)
            _, _, _, i_fr, _ = net.strat_and_intel_from_z(z_fr)
            assert i_st is not None and i_fr is not None
            it_t = torch.tensor(calibration["intel_temps"], device=device, dtype=torch.float32)
            p_st = torch.sigmoid(i_st / it_t).cpu().numpy()
            p_fr = torch.sigmoid(i_fr / it_t).cpu().numpy()
            sub_im = y_intel_m[va_m][: len(sub_x)]
            for c, cname in enumerate(intel_names):
                mc = sub_im[:, c]
                if mc.any():
                    counterfactual_probes[f"stale_delta_p_{cname}"] = round(
                        float((p_st[mc, c] - p_fr[mc, c]).mean()), 4
                    )

            # v4/v5 Probe 2: Mined-out base depletion (col 65: 0.0 -> 0.5) lifts eco active bases & starve
            x_dep = sub_x.clone()
            x_dep[:, 65] = 0.5
            x_ful = sub_x.clone()
            x_ful[:, 65] = 0.0
            _, _, _, _, _, z_dp = _probe(x_dep)
            _, _, _, _, _, z_fl = _probe(x_ful)
            _, _, _, _, eco_dp = net.strat_and_intel_from_z(z_dp)
            _, _, _, _, eco_fl = net.strat_and_intel_from_z(z_fl)
            assert eco_dp is not None and eco_fl is not None
            e_dp = eco_dp.clamp(0.0, ECO_TARGET_CLAMP_MAX)
            e_fl = eco_fl.clamp(0.0, ECO_TARGET_CLAMP_MAX)
            counterfactual_probes["depleted_bases_delta_target_bases"] = round(
                float((e_dp[:, 0] - e_fl[:, 0]).mean()), 4
            )
            counterfactual_probes["depleted_bases_delta_target_gas"] = round(
                float((e_dp[:, 2] - e_fl[:, 2]).mean()), 4
            )

            # v4/v5 Probe 3: Maxed 195-supply trim (supply 196, 78w, endgame=1 vs 120s, 65w) -> worker target
            _, _, _, _, eco_mx = net.strat_and_intel_from_z(z_mx)
            _, _, _, _, eco_md = net.strat_and_intel_from_z(z_md)
            assert eco_mx is not None and eco_md is not None
            counterfactual_probes["maxed_mean_target_workers_norm"] = round(
                float(eco_mx[:, 1].clamp(0.0, ECO_TARGET_CLAMP_MAX).mean()), 4
            )
            counterfactual_probes["maxed_vs_mid_delta_target_workers_norm"] = round(
                float(
                    (
                        eco_mx[:, 1].clamp(0.0, ECO_TARGET_CLAMP_MAX)
                        - eco_md[:, 1].clamp(0.0, ECO_TARGET_CLAMP_MAX)
                    ).mean()
                ),
                4,
            )

            # v4/v5 Probe 4: Capital air seen (col 73: 0.0 -> 0.6) -> Viking/Corruptor/Tempest comp lift
            x_ca0 = sub_x.clone()
            x_ca0[:, 73] = 0.0
            x_ca1 = sub_x.clone()
            x_ca1[:, 73] = 0.6
            _, _, _, _, _, z_c0 = _probe(x_ca0)
            _, _, _, _, _, z_c1 = _probe(x_ca1)
            _, cc0, _, _, _ = net.strat_and_intel_from_z(z_c0)
            _, cc1, _, _, _ = net.strat_and_intel_from_z(z_c1)
            ct_t = torch.tensor(calibration["comp_temps"], device=device, dtype=torch.float32)
            p_c0 = torch.sigmoid(cc0 / ct_t)
            p_c1 = torch.sigmoid(cc1 / ct_t)
            for idx_c, cname in ((1, "viking_aa"), (6, "corruptor_aa"), (12, "tempest_carrier")):
                if idx_c < num_comp:
                    counterfactual_probes[f"cap_air_delta_p_{cname}"] = round(
                        float((p_c1[:, idx_c] - p_c0[:, idx_c]).mean()), 4
                    )

        if is_v5:
            # v5 Probe 5: Continuous own-strategy commitment conditioning within each race
            ct_t = torch.tensor(calibration["comp_temps"], device=device, dtype=torch.float32)
            t_rows = sub_x[:, 1] > 0.5
            if t_rows.any():
                x_mech = sub_x[t_rows].clone()
                x_mech[:, 74] = 0.1
                x_mech[:, 75] = 0.8
                x_bio = sub_x[t_rows].clone()
                x_bio[:, 74] = 0.8
                x_bio[:, 75] = 0.0
                _, _, _, _, _, z_mc = _probe(x_mech)
                _, _, _, _, _, z_bi = _probe(x_bio)
                _, c_mc, _, _, _ = net.strat_and_intel_from_z(z_mc)
                _, c_bi, _, _, _ = net.strat_and_intel_from_z(z_bi)
                p_mc = torch.sigmoid(c_mc / ct_t)
                p_bi = torch.sigmoid(c_bi / ct_t)
                for cname in ("hellion", "cyclone", "marauder"):
                    if cname in comp_names:
                        ci = comp_names.index(cname)
                        counterfactual_probes[f"terran_mech_minus_bio_delta_p_{cname}"] = round(
                            float((p_mc[:, ci] - p_bi[:, ci]).mean()), 4
                        )
            p_rows = sub_x[:, 0] > 0.5
            if p_rows.any():
                x_sg = sub_x[p_rows].clone()
                x_sg[:, 77] = 0.8
                x_sg[:, 78] = 0.0
                x_rb = sub_x[p_rows].clone()
                x_rb[:, 77] = 0.0
                x_rb[:, 78] = 0.8
                _, _, _, _, _, z_sg = _probe(x_sg)
                _, _, _, _, _, z_rb = _probe(x_rb)
                _, c_sg, _, _, _ = net.strat_and_intel_from_z(z_sg)
                _, c_rb, _, _, _ = net.strat_and_intel_from_z(z_rb)
                p_sg = torch.sigmoid(c_sg / ct_t)
                p_rb = torch.sigmoid(c_rb / ct_t)
                for cname in ("oracle", "phoenix", "colossus"):
                    if cname in comp_names:
                        ci = comp_names.index(cname)
                        counterfactual_probes[f"protoss_sg_minus_robo_delta_p_{cname}"] = round(
                            float((p_sg[:, ci] - p_rb[:, ci]).mean()), 4
                        )
            z_rows = sub_x[:, 2] > 0.5
            if z_rows.any():
                x_hl = sub_x[z_rows].clone()
                x_hl[:, 80] = 0.1
                x_hl[:, 82] = 0.8
                x_rc = sub_x[z_rows].clone()
                x_rc[:, 80] = 0.8
                x_rc[:, 82] = 0.0
                _, _, _, _, _, z_hl = _probe(x_hl)
                _, _, _, _, _, z_rc = _probe(x_rc)
                _, c_hl, _, _, _ = net.strat_and_intel_from_z(z_hl)
                _, c_rc, _, _, _ = net.strat_and_intel_from_z(z_rc)
                p_hl = torch.sigmoid(c_hl / ct_t)
                p_rc = torch.sigmoid(c_rc / ct_t)
                for cname in ("lurker", "hydralisk"):
                    if cname in comp_names:
                        ci = comp_names.index(cname)
                        counterfactual_probes[f"zerg_hl_minus_roach_delta_p_{cname}"] = round(
                            float((p_hl[:, ci] - p_rc[:, ci]).mean()), 4
                        )

        if is_v8_plus:
            # v8 Probe 6: W29 fight-condition sensitivity (creep + high-ground -> timing_push & V)
            x_hg_hi = sub_x.clone()
            x_hg_hi[:, 113] = 0.5
            x_hg_lo = sub_x.clone()
            x_hg_lo[:, 113] = -0.5
            _, _, il_hi, _, v_hi, _ = _probe(x_hg_hi)
            _, _, il_lo, _, v_lo, _ = _probe(x_hg_lo)
            counterfactual_probes["front_hg_plus_minus_delta_v"] = round(
                float((v_hi - v_lo).mean()), 4
            )
            counterfactual_probes["front_hg_plus_minus_delta_p_push"] = round(
                float((F.softmax(il_hi / t_int, dim=-1)[:, 5] - F.softmax(il_lo / t_int, dim=-1)[:, 5]).mean()),
                4,
            )
            x_cr1 = sub_x.clone()
            x_cr1[:, 110] = 1.0
            x_cr1[:, 112] = 0.8
            x_cr0 = sub_x.clone()
            x_cr0[:, 110] = 0.0
            x_cr0[:, 112] = 0.1
            _, _, il_c1, _, v_c1, _ = _probe(x_cr1)
            _, _, il_c0, _, v_c0, _ = _probe(x_cr0)
            counterfactual_probes["enemy_creep_front_delta_v"] = round(
                float((v_c1 - v_c0).mean()), 4
            )
            counterfactual_probes["enemy_creep_front_delta_p_push"] = round(
                float((F.softmax(il_c1 / t_int, dim=-1)[:, 5] - F.softmax(il_c0 / t_int, dim=-1)[:, 5]).mean()),
                4,
            )

    anti_stall_metrics: dict[str, Any] = (
        compute_anti_stall_metrics(
            x_all[va_m],
            y_eco[va_m],
            ecl_vn,
            y_eco_m[va_m],
            tick_va,
        )
        if (is_v7_plus and y_eco is not None and y_eco_m is not None and ecl_vn is not None)
        else {}
    )

    def _eval_strat_brief(mask: np.ndarray) -> dict[str, Any]:
        if int(mask.sum()) < 20:
            return {"rows": int(mask.sum())}
        full = _eval_slice(mask, pl_vn, tl_vn, il_vn, qv_vn, vv_vn, rl_vn, cl_vn, el_vn, inl_vn, ecl_vn)
        out_b: dict[str, Any] = {
            "rows": full["rows"],
            "posture_macro_ovr_auc": full["posture_macro_ovr_auc"],
            "cloak_unseen_auroc": full["cloak_unseen_auroc"],
            "air_unseen_auroc": full["air_unseen_auroc"],
            "intent_top1_acc": full["intent_top1_acc"],
        }
        if "research_head" in full:
            out_b["research_macro_auroc"] = full["research_head"]["macro_auroc"]
            out_b["comp_macro_auroc"] = full["comp_head"]["macro_auroc"]
            out_b["endgame_macro_auroc"] = full["endgame_head"]["macro_auroc"]
        if "intel_head" in full:
            out_b["intel_macro_auroc"] = full["intel_head"]["macro_auroc"]
            out_b["eco_mean_mae"] = full["eco_head"]["mean_mae"]
            out_b["eco_mean_r2"] = full["eco_head"]["mean_r2"]
        return out_b

    val_stratified: dict[str, Any] = {}
    if tick_all is not None:
        tk_va = tick_all[va_m]
        val_stratified["by_window"] = {
            wname: _eval_strat_brief(pro_va_m & (tk_va >= lo) & (tk_va < hi))
            for wname, lo, hi in PROGRESSION_WINDOWS
        }
    if milestone_all is not None:
        ms_va = milestone_all[va_m]
        val_stratified["by_milestone"] = {
            mname: _eval_strat_brief(pro_va_m & ((ms_va & (1 << bi)) != 0))
            for bi, mname in enumerate(STATE_MILESTONE_NAMES)
        }
    if matchup_id_all is not None and matchup_names:
        mu_va = matchup_id_all[va_m]
        val_stratified["by_matchup"] = {
            mname: _eval_strat_brief(pro_va_m & (mu_va == mi))
            for mi, mname in enumerate(matchup_names)
        }
    if own_strat_all is not None and strategy_names:
        st_va = own_strat_all[va_m]
        val_stratified["by_own_strategy"] = {
            sname: _eval_strat_brief(pro_va_m & (st_va == si))
            for si, sname in enumerate(strategy_names)
            if int((pro_va_m & (st_va == si)).sum()) >= 50
        }

    end_va_mask = (x_all[va_m, 55] >= 0.5) if has_strat else (x_all[va_m, 13] >= 0.925)
    report: dict[str, Any] = {
        "schema": schema_ver,
        "name": schema_name,
        "elapsed_sec": round(time.monotonic() - t0, 2),
        "param_count": int(sum(p.numel() for p in net.parameters()) + 2 * feat_dim),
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
        "val_all": _eval_slice(all_v_mask, pl_vn, tl_vn, il_vn, qv_vn, vv_vn, rl_vn, cl_vn, el_vn, inl_vn, ecl_vn),
        "val_pro": _eval_slice(pro_va_m, pl_vn, tl_vn, il_vn, qv_vn, vv_vn, rl_vn, cl_vn, el_vn, inl_vn, ecl_vn),
        "val_aiarena": _eval_slice(aia_va_m, pl_vn, tl_vn, il_vn, qv_vn, vv_vn, rl_vn, cl_vn, el_vn, inl_vn, ecl_vn),
        "val_endgame": _eval_slice(end_va_mask, pl_vn, tl_vn, il_vn, qv_vn, vv_vn, rl_vn, cl_vn, el_vn, inl_vn, ecl_vn),
        "val_aiarena_domain_masked": aia_masked_eval,
        "val_stratified": val_stratified,
        "counterfactual_probes": counterfactual_probes,
        "anti_stall_metrics": anti_stall_metrics,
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
    p.add_argument("--d", type=int, default=None)
    p.add_argument("--loop-mid-dim", type=int, default=None)
    p.add_argument("--max-loops", type=int, default=4)
    p.add_argument("--pol-h", type=int, default=None)
    p.add_argument("--strat-h", type=int, default=None)
    p.add_argument("--crit-h", type=int, default=None)
    p.add_argument("--use-step-emb", action="store_true")
    p.add_argument("--kl-thresh", type=float, default=0.01)
    p.add_argument("--fixedpt-eps", type=float, default=0.0)
    p.add_argument("--min-loops", type=int, default=2)
    p.add_argument("--belief-epochs", type=int, default=18)
    p.add_argument("--critic-epochs", type=int, default=25)
    p.add_argument("--awr-epochs", type=int, default=4)
    p.add_argument("--distill-epochs", type=int, default=32)
    p.add_argument("--batch-size", type=int, default=1024)
    p.add_argument("--lr", type=float, default=1.2e-3)
    p.add_argument("--dropout", type=float, default=0.18)
    p.add_argument("--weight-decay", type=float, default=8e-3)
    p.add_argument("--domain-mask-prob", type=float, default=None)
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
    p.add_argument("--cpu-threads", type=int, default=4)
    args = p.parse_args()

    train_and_export(
        args.dataset,
        args.out_dir,
        summary_path=args.summary_path,
        d=args.d,
        loop_mid_dim=args.loop_mid_dim,
        max_loops=args.max_loops,
        pol_h=args.pol_h,
        strat_h=args.strat_h,
        crit_h=args.crit_h,
        use_step_emb=args.use_step_emb,
        kl_thresh=args.kl_thresh,
        fixedpt_eps=args.fixedpt_eps,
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
        cpu_threads=args.cpu_threads,
    )


if __name__ == "__main__":
    main()
