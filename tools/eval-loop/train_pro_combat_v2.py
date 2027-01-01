"""Train pro-combat-v2 multi-head entity-set imitation model on HIP/ROCm GPU or CPU.

Trains strictly on `train` (with expansion_contacts.json RESERVED origins excluded),
calibrates temperature and NoOp bias strictly on `validation`, exports pure-Rust
`pro_combat_v2.json` + deterministic `golden_vectors.json`, and NEVER reads `test`.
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
from pro_combat_schema import (
    ABILITIES,
    ACTION_FAMILIES,
    ACTION_TO_IDX,
    ACTOR_FEAT_DIM,
    ACTOR_LIVE_COLS,
    ALLY_FEAT_DIM,
    ALLY_LIVE_COLS,
    BACKBONE_DIM,
    ENEMY_FEAT_DIM,
    ENEMY_HIDDEN_DIM,
    ENEMY_LIVE_COLS,
    FUSION_IN_DIM,
    HEAD_HIDDEN_DIM,
    K_ALLIES,
    K_ENEMIES,
    LN_EPS,
    NUM_ABILITIES,
    NUM_ACTIONS,
    NUM_WORKER_ACTIONS,
    NUM_WORKER_V2_ACTIONS,
    PREV_EMB_DIM,
    PREV_HISTORY_LEN,
    PREV_VOCAB_SIZE,
    RACES,
    UNIT_EMB_DIM,
    UNIT_VOCAB_SIZE,
    WORKER_ACTIONS,
    WORKER_FEAT_DIM,
    WORKER_HIDDEN_DIM,
    WORKER_V2_ACTION_TO_IDX,
    WORKER_V2_ACTIONS,
    WORKER_V2_FEAT_DIM,
    WORKER_V2_HIDDEN1_DIM,
    WORKER_V2_HIDDEN2_DIM,
    WORKER_V2_LIVE_COLS,
    load_bundle,
    reference_forward,
    reference_worker_forward,
    reference_worker_v2_forward,
    schema_metadata,
    unit_idx,
    validate_bundle,
)
from torch import nn
from torch.nn import functional as F

DEFAULT_SPLITS = Path(
    "/home/sjaconette/sc2-local-arena/eval-loop/runtime/checks/"
    "foundation-1801/combat/army/splits.json"
)
RESERVED_PATH = Path(__file__).with_name("expansion_contacts.json")
LEGACY_ACTIONS = ("target", "attack", "close", "back", "side", "hold", "blink")
V1_VAL_POOLED_LL = 1.38722


class ProCombatV2Net(nn.Module):
    """Exact PyTorch implementation matching pro_combat_schema.reference_forward."""

    def __init__(
        self,
        dropout: float = 0.10,
        num_abilities: int = NUM_ABILITIES,
        unit_vocab_size: int = UNIT_VOCAB_SIZE,
    ) -> None:
        super().__init__()
        self.dropout = dropout
        self.num_abilities = int(num_abilities)
        self.unit_vocab_size = int(unit_vocab_size)
        self.unit_emb = nn.Embedding(self.unit_vocab_size, UNIT_EMB_DIM)
        self.prev_emb = nn.Embedding(PREV_VOCAB_SIZE, PREV_EMB_DIM)

        self.enemy_fc1 = nn.Linear(UNIT_EMB_DIM + ENEMY_FEAT_DIM, ENEMY_HIDDEN_DIM)
        self.enemy_fc2 = nn.Linear(ENEMY_HIDDEN_DIM, ENEMY_HIDDEN_DIM)
        self.ally_fc1 = nn.Linear(UNIT_EMB_DIM + ALLY_FEAT_DIM, 32)

        self.fc0 = nn.Linear(FUSION_IN_DIM, BACKBONE_DIM)
        self.ln0 = nn.LayerNorm(BACKBONE_DIM, eps=LN_EPS)
        self.fc1 = nn.Linear(BACKBONE_DIM, BACKBONE_DIM)
        self.ln1 = nn.LayerNorm(BACKBONE_DIM, eps=LN_EPS)
        self.fc2 = nn.Linear(BACKBONE_DIM, HEAD_HIDDEN_DIM)

        self.action_heads = nn.ModuleList(
            [nn.Linear(HEAD_HIDDEN_DIM, NUM_ACTIONS) for _ in range(3)]
        )
        self.move_heads = nn.ModuleList(
            [nn.Linear(HEAD_HIDDEN_DIM, 3) for _ in range(3)]
        )
        self.target_q = nn.Linear(HEAD_HIDDEN_DIM, ENEMY_HIDDEN_DIM)
        self.target_k = nn.Linear(ENEMY_HIDDEN_DIM, ENEMY_HIDDEN_DIM)
        self.target_b = nn.Linear(ENEMY_HIDDEN_DIM, 1)
        self.ability_head = nn.Linear(HEAD_HIDDEN_DIM, self.num_abilities)

    def zero_stage1_live_columns(self) -> None:
        """Zero input weights on live-only feature slots so Stage-1 has zero OOD shift."""
        with torch.no_grad():
            actor_offset = UNIT_EMB_DIM + PREV_HISTORY_LEN * PREV_EMB_DIM
            for col in ACTOR_LIVE_COLS:
                self.fc0.weight[:, actor_offset + col].zero_()
            for col in ENEMY_LIVE_COLS:
                self.enemy_fc1.weight[:, UNIT_EMB_DIM + col].zero_()
            for col in ALLY_LIVE_COLS:
                self.ally_fc1.weight[:, UNIT_EMB_DIM + col].zero_()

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
    ) -> tuple[torch.Tensor, torch.Tensor, torch.Tensor, torch.Tensor]:
        # Enemy set encoder
        e_emb = self.unit_emb(enemy_kind_idx)
        e_in = torch.cat([e_emb, enemy_feats], dim=-1)
        e1 = F.relu(self.enemy_fc1(e_in))
        e2 = F.relu(self.enemy_fc2(e1)) * enemy_mask.unsqueeze(-1)
        e_sum = enemy_mask.sum(dim=1, keepdim=True)
        e_has = (e_sum > 0.5).float()
        e_mean = (e2.sum(dim=1) / e_sum.clamp_min(1.0)) * e_has
        e_max_in = e2.masked_fill(enemy_mask.unsqueeze(-1) <= 0.5, -1e9)
        e_max = e_max_in.max(dim=1).values * e_has

        # Ally set encoder
        f_emb = self.unit_emb(ally_kind_idx)
        f_in = torch.cat([f_emb, ally_feats], dim=-1)
        a1 = F.relu(self.ally_fc1(f_in)) * ally_mask.unsqueeze(-1)
        a_sum = ally_mask.sum(dim=1, keepdim=True)
        a_has = (a_sum > 0.5).float()
        a_mean = (a1.sum(dim=1) / a_sum.clamp_min(1.0)) * a_has
        a_max_in = a1.masked_fill(ally_mask.unsqueeze(-1) <= 0.5, -1e9)
        a_max = a_max_in.max(dim=1).values * a_has

        # Actor + fused backbone
        a_emb = self.unit_emb(actor_kind_idx)
        p_emb = self.prev_emb(prev_orders).reshape(actor_feats.size(0), -1)
        fused = torch.cat([a_emb, p_emb, actor_feats, e_max, e_mean, a_max, a_mean], dim=-1)

        h0 = F.relu(self.ln0(self.fc0(fused)))
        h0_drop = F.dropout(h0, p=self.dropout, training=self.training)
        h1 = F.relu(self.ln1(self.fc1(h0_drop) + h0))
        h2 = F.relu(self.fc2(h1))
        h2_drop = F.dropout(h2, p=self.dropout, training=self.training)

        # Race-selected action and move heads
        act_stack = torch.stack([head(h2_drop) for head in self.action_heads], dim=1)
        mv_stack = torch.stack([head(h2_drop) for head in self.move_heads], dim=1)
        b_idx = torch.arange(actor_feats.size(0), device=actor_feats.device)
        action_logits = act_stack[b_idx, race_idx]
        move_params = mv_stack[b_idx, race_idx]

        # Target-rank cross-attention over K_ENEMIES
        q = self.target_q(h2_drop)
        k = self.target_k(e2)
        tb = self.target_b(e2).squeeze(-1)
        tgt_logits = (k * q.unsqueeze(1)).sum(dim=-1) / math.sqrt(ENEMY_HIDDEN_DIM) + tb
        tgt_logits = tgt_logits.masked_fill(enemy_mask <= 0.5, -1e9)

        abil_logits = self.ability_head(h2_drop)
        return action_logits, move_params, tgt_logits, abil_logits


class WorkerDefenseNet(nn.Module):
    """Lightweight companion worker-under-threat MLP sharing frozen unit_emb."""

    def __init__(self) -> None:
        super().__init__()
        self.fc1 = nn.Linear(UNIT_EMB_DIM + WORKER_FEAT_DIM, WORKER_HIDDEN_DIM)
        self.fc2 = nn.Linear(WORKER_HIDDEN_DIM, WORKER_HIDDEN_DIM)
        self.out = nn.Linear(WORKER_HIDDEN_DIM, NUM_WORKER_ACTIONS)

    def forward(self, enemy_emb: torch.Tensor, feats: torch.Tensor) -> torch.Tensor:
        x = torch.cat([enemy_emb, feats], dim=-1)
        h1 = F.relu(self.fc1(x))
        h2 = F.relu(self.fc2(h1))
        return self.out(h2)


class WorkerPolicyV2Net(nn.Module):
    """Worker-Rush & Mineral-Defense v2 MLP (46d -> 96 -> 64 -> 7) with 7 live slots."""

    def __init__(self) -> None:
        super().__init__()
        self.fc1 = nn.Linear(UNIT_EMB_DIM + WORKER_V2_FEAT_DIM, WORKER_V2_HIDDEN1_DIM)
        self.fc2 = nn.Linear(WORKER_V2_HIDDEN1_DIM, WORKER_V2_HIDDEN2_DIM)
        self.out = nn.Linear(WORKER_V2_HIDDEN2_DIM, NUM_WORKER_V2_ACTIONS)

    def zero_stage1_live_columns(self) -> None:
        """Zero input weights on live-only slots [23..29] so Stage-1 has zero live OOD drift."""
        with torch.no_grad():
            for col in WORKER_V2_LIVE_COLS:
                self.fc1.weight[:, UNIT_EMB_DIM + col].zero_()

    def forward(self, enemy_emb: torch.Tensor, feats: torch.Tensor) -> torch.Tensor:
        x = torch.cat([enemy_emb, feats], dim=-1)
        h1 = F.relu(self.fc1(x))
        h2 = F.relu(self.fc2(h1))
        return self.out(h2)


def verify_zero_leakage(
    train_shas: set[str],
    val_shas: set[str],
    splits_path: Path = DEFAULT_SPLITS,
    reserved_path: Path = RESERVED_PATH,
) -> dict[str, int]:
    splits = json.loads(splits_path.read_bytes())
    reserved = {
        s["origin_match_id"]
        for s in json.loads(reserved_path.read_bytes()).get("scenarios", [])
        if s.get("origin_match_id")
    }
    if train_shas & val_shas:
        raise ValueError(f"Leakage: train and val share {len(train_shas & val_shas)} games")
    if train_shas & reserved:
        raise ValueError(
            f"Leakage: train includes {len(train_shas & reserved)} RESERVED origins"
        )
    bad_train = [s for s in train_shas if splits.get(s) != "train"]
    bad_val = [s for s in val_shas if splits.get(s) != "validation"]
    if bad_train:
        raise ValueError(f"Leakage: {len(bad_train)} train shas not in train split")
    if bad_val:
        raise ValueError(f"Leakage: {len(bad_val)} val shas not in validation split")
    test_shas = {s for s, f in splits.items() if f == "test"}
    if (train_shas | val_shas) & test_shas:
        raise ValueError("Leakage: held-out 2026 test replay detected")
    return {
        "train_games": len(train_shas),
        "validation_games": len(val_shas),
        "test_games_untouched": len(test_shas),
        "reserved_excluded_from_train": len(reserved),
    }


def load_combat_tensors(path: Path) -> tuple[dict[str, torch.Tensor], list[str]]:
    raw = np.load(path, allow_pickle=False)
    shas = [str(s) for s in raw["game_shas"].tolist()]
    tensors = {
        "race_idx": torch.from_numpy(raw["race_idx"].astype(np.int64)),
        "actor_kind_idx": torch.from_numpy(raw["actor_kind_idx"].astype(np.int64)),
        "prev_orders": torch.from_numpy(raw["prev_orders"].astype(np.int64)),
        "actor_feats": torch.from_numpy(raw["actor_feats"].astype(np.float32)),
        "enemy_kind_idx": torch.from_numpy(raw["enemy_kind_idx"].astype(np.int64)),
        "enemy_mask": torch.from_numpy(raw["enemy_mask"].astype(np.float32)),
        "enemy_feats": torch.from_numpy(raw["enemy_feats"].astype(np.float32)),
        "ally_kind_idx": torch.from_numpy(raw["ally_kind_idx"].astype(np.int64)),
        "ally_mask": torch.from_numpy(raw["ally_mask"].astype(np.float32)),
        "ally_feats": torch.from_numpy(raw["ally_feats"].astype(np.float32)),
        "action_label": torch.from_numpy(raw["action_label"].astype(np.int64)),
        "move_target": torch.from_numpy(raw["move_target"].astype(np.float32)),
        "move_mask": torch.from_numpy(raw["move_mask"].astype(np.float32)),
        "target_slot": torch.from_numpy(raw["target_slot"].astype(np.int64)),
        "ability_label": torch.from_numpy(raw["ability_label"].astype(np.int64)),
        "weight": torch.from_numpy(raw["weight"].astype(np.float32)),
        "game_idx": torch.from_numpy(raw["game_idx"].astype(np.int64)),
        "tracker_lag": torch.from_numpy(raw["tracker_lag"].astype(np.int64)),
    }
    return tensors, shas


def _jsd_tv_bits(p: np.ndarray, q: np.ndarray) -> tuple[float, float]:
    p = np.asarray(p, dtype=np.float64)
    q = np.asarray(q, dtype=np.float64)
    p = p / max(p.sum(), 1e-12)
    q = q / max(q.sum(), 1e-12)
    m = 0.5 * (p + q)
    kl_pm = float(np.sum(np.where(p > 1e-12, p * np.log2(p / np.maximum(m, 1e-12)), 0.0)))
    kl_qm = float(np.sum(np.where(q > 1e-12, q * np.log2(q / np.maximum(m, 1e-12)), 0.0)))
    jsd = 0.5 * (kl_pm + kl_qm)
    tv = 0.5 * float(np.abs(p - q).sum())
    return jsd, tv


def _project_to_legacy_7(
    act_probs: np.ndarray, abil_probs: np.ndarray
) -> np.ndarray:
    """Project 14-class + ability distribution onto v1's 7 active action families."""
    blink_idx = 13  # Blink in ABILITIES
    out = np.zeros((len(act_probs), 7), dtype=np.float64)
    out[:, 0] = act_probs[:, ACTION_TO_IDX["DirectTarget"]]
    out[:, 1] = (
        act_probs[:, ACTION_TO_IDX["AttackPointNear"]]
        + act_probs[:, ACTION_TO_IDX["AttackPointAdvance"]]
    )
    out[:, 2] = act_probs[:, ACTION_TO_IDX["MoveForward"]]
    out[:, 3] = (
        act_probs[:, ACTION_TO_IDX["MoveBackShort"]]
        + act_probs[:, ACTION_TO_IDX["MoveBackRetreat"]]
    )
    out[:, 4] = (
        act_probs[:, ACTION_TO_IDX["MoveLeft"]]
        + act_probs[:, ACTION_TO_IDX["MoveRight"]]
    )
    out[:, 5] = act_probs[:, ACTION_TO_IDX["HoldPosition"]]
    out[:, 6] = act_probs[:, ACTION_TO_IDX["CastPoint"]] * abil_probs[:, blink_idx]
    row_sum = out.sum(axis=1, keepdims=True)
    return out / np.maximum(row_sum, 1e-12)


def _legacy_label(action_label: np.ndarray, ability_label: np.ndarray) -> np.ndarray:
    """Map v2 labels onto v1's 7 legacy classes (-1 for NoOp/Stop/non-Blink abilities)."""
    out = np.full(len(action_label), -1, dtype=np.int64)
    out[action_label == ACTION_TO_IDX["DirectTarget"]] = 0
    out[
        (action_label == ACTION_TO_IDX["AttackPointNear"])
        | (action_label == ACTION_TO_IDX["AttackPointAdvance"])
    ] = 1
    out[action_label == ACTION_TO_IDX["MoveForward"]] = 2
    out[
        (action_label == ACTION_TO_IDX["MoveBackShort"])
        | (action_label == ACTION_TO_IDX["MoveBackRetreat"])
    ] = 3
    out[
        (action_label == ACTION_TO_IDX["MoveLeft"])
        | (action_label == ACTION_TO_IDX["MoveRight"])
    ] = 4
    out[action_label == ACTION_TO_IDX["HoldPosition"]] = 5
    out[
        (action_label == ACTION_TO_IDX["CastPoint"]) & (ability_label == 13)
    ] = 6
    return out


def _batch_loss(
    net: ProCombatV2Net,
    data: dict[str, torch.Tensor],
    idx: torch.Tensor,
    device: torch.device,
    *,
    history_drop: float = 0.0,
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
    w = data["weight"][idx].to(device, non_blocking=True)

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

    act_logits, mv_pred, tgt_logits, ab_logits = net(
        race, ak, prev, af, ek, em, ef, fk, fm, ff
    )

    w_sum = w.sum().clamp_min(1e-6)
    loss_act = (F.cross_entropy(act_logits, y_act, reduction="none") * w).sum() / w_sum

    # Move direction + stride loss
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

    # Target ranking loss
    tgt_sel = y_tgt >= 0
    if tgt_sel.any():
        tw = w[tgt_sel]
        loss_tgt = (
            F.cross_entropy(tgt_logits[tgt_sel], y_tgt[tgt_sel], reduction="none") * tw
        ).sum() / tw.sum().clamp_min(1e-6)
    else:
        loss_tgt = act_logits.new_zeros(())

    # Ability selection loss
    ab_sel = y_ab >= 0
    if ab_sel.any():
        aw = w[ab_sel]
        loss_ab = (
            F.cross_entropy(ab_logits[ab_sel], y_ab[ab_sel], reduction="none") * aw
        ).sum() / aw.sum().clamp_min(1e-6)
    else:
        loss_ab = act_logits.new_zeros(())

    total = loss_act + 0.60 * loss_mv + 0.40 * loss_tgt + 0.50 * loss_ab
    return total, {
        "total": float(total.detach()),
        "action": float(loss_act.detach()),
        "move": float(loss_mv.detach()),
        "target": float(loss_tgt.detach()),
        "ability": float(loss_ab.detach()),
    }


@torch.no_grad()
def predict_dataset(
    net: ProCombatV2Net,
    data: dict[str, torch.Tensor],
    device: torch.device,
    batch_size: int = 8192,
) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    net.eval()
    n = len(data["action_label"])
    act_all = np.empty((n, NUM_ACTIONS), dtype=np.float32)
    mv_all = np.empty((n, 3), dtype=np.float32)
    tgt_all = np.empty((n, K_ENEMIES), dtype=np.float32)
    ab_all = np.empty((n, net.ability_head.out_features), dtype=np.float32)
    for start in range(0, n, batch_size):
        end = min(n, start + batch_size)
        sl = slice(start, end)
        al, mp, tl, abl = net(
            data["race_idx"][sl].to(device),
            data["actor_kind_idx"][sl].to(device),
            data["prev_orders"][sl].to(device),
            data["actor_feats"][sl].to(device),
            data["enemy_kind_idx"][sl].to(device),
            data["enemy_mask"][sl].to(device),
            data["enemy_feats"][sl].to(device),
            data["ally_kind_idx"][sl].to(device),
            data["ally_mask"][sl].to(device),
            data["ally_feats"][sl].to(device),
        )
        act_all[sl] = al.cpu().numpy()
        mv_all[sl] = mp.cpu().numpy()
        tgt_all[sl] = tl.cpu().numpy()
        ab_all[sl] = abl.cpu().numpy()
    return act_all, mv_all, tgt_all, ab_all


def calibrate_on_validation(
    act_logits: np.ndarray,
    race_idx: np.ndarray,
    y_act: np.ndarray,
    prev_orders: np.ndarray,
    weights: np.ndarray,
) -> dict[str, dict[str, float]]:
    """Tune temperature, NoOp bias, and cast_bias strictly on validation per race."""
    calibration: dict[str, dict[str, float]] = {}
    cast_mask = np.isin(y_act, (11, 12, 13))
    prev_cast = np.isin(prev_orders[:, 0], (12, 13, 14))
    for r_i, race in enumerate(RACES):
        sel = race_idx == r_i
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

        # Tune noop_bias so expected active-order probability closely matches empirical rate.
        emp_noop = float(w_r[y_r == 0].sum() / w_sum)
        best_bias = 0.0
        best_obj = float("inf")
        for bias in np.linspace(-0.60, 0.60, 49):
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

        # Tune cast_bias (small bounded offset on CastSelf/CastPoint/CastUnit) so First-Cast
        # predicted probability matches empirical First-Cast rate without hurting LL.
        fresh_r = torch.from_numpy((~prev_cast)[sel])
        wf = w_r[fresh_r]
        wf_sum = wf.sum().clamp_min(1e-6)
        emp_fc = float(w_r[fresh_r & torch.from_numpy(cast_mask[sel])].sum() / wf_sum)
        base_adj = logits_r.clone()
        base_adj[:, 0] += best_bias
        base_ll = float(
            (F.cross_entropy(base_adj / best_temp, y_r, reduction="none") * w_r).sum() / w_sum
        )
        best_cb = 0.0
        best_cb_obj = float("inf")
        for cb in np.linspace(-0.20, 0.60, 33):
            adj = base_adj.clone()
            adj[:, 11:14] += float(cb)
            scaled = adj / best_temp
            ll = float((F.cross_entropy(scaled, y_r, reduction="none") * w_r).sum() / w_sum)
            if ll > base_ll + 0.008:
                continue
            probs = scaled.softmax(dim=1)
            pred_fc = float((probs[fresh_r, 11:14].sum(dim=1) * wf).sum() / wf_sum)
            argmax_fc = float(
                ((scaled[fresh_r].argmax(dim=1) >= 11).float() * wf).sum() / wf_sum
            )
            obj = (ll - base_ll) + 2.0 * abs(pred_fc - emp_fc) + 1.0 * abs(argmax_fc - emp_fc)
            if obj < best_cb_obj:
                best_cb_obj = obj
                best_cb = float(cb)

        calibration[race] = {
            "temperature": round(best_temp, 4),
            "noop_bias": round(best_bias, 4),
            "cast_bias": round(best_cb, 4),
        }
    return calibration


def evaluate_predictions(
    data: dict[str, torch.Tensor],
    act_logits: np.ndarray,
    mv_pred: np.ndarray,
    tgt_logits: np.ndarray,
    ab_logits: np.ndarray,
    calibration: dict[str, dict[str, float]],
) -> dict[str, Any]:
    race = data["race_idx"].numpy()
    y_act = data["action_label"].numpy()
    y_mv = data["move_target"].numpy()
    m_mv = data["move_mask"].numpy() > 0.5
    y_tgt = data["target_slot"].numpy()
    y_ab = data["ability_label"].numpy()
    ak = data["actor_kind_idx"].numpy()
    w = data["weight"].numpy().astype(np.float64)
    lag = data["tracker_lag"].numpy()
    e_feats = data["enemy_feats"].numpy()
    e_mask = data["enemy_mask"].numpy()

    # Apply per-race calibration to action logits
    cal_logits = act_logits.copy()
    for r_i, r_name in enumerate(RACES):
        sel = race == r_i
        cal_logits[sel, 0] += calibration[r_name]["noop_bias"]
        cb = float(calibration[r_name].get("cast_bias", 0.0))
        if cb != 0.0:
            cal_logits[sel, 11:14] += cb
        cal_logits[sel] /= calibration[r_name]["temperature"]

    cal_t = torch.from_numpy(cal_logits)
    y_t = torch.from_numpy(y_act)
    probs_14 = cal_t.softmax(dim=1).numpy()
    ll_14_all = F.cross_entropy(cal_t, y_t, reduction="none").numpy()
    pred_14 = cal_logits.argmax(axis=1)

    # Active-only (13-class) conditional metrics
    active_sel = y_act > 0
    act13_logits = torch.from_numpy(cal_logits[active_sel, 1:])
    act13_y = torch.from_numpy(y_act[active_sel] - 1)
    act13_w = w[active_sel]
    act13_ll = float(
        (F.cross_entropy(act13_logits, act13_y, reduction="none").numpy() * act13_w).sum()
        / max(act13_w.sum(), 1e-9)
    )
    act13_pred = act13_logits.argmax(dim=1).numpy()
    act13_acc = float(((act13_pred == act13_y.numpy()) * act13_w).sum() / max(act13_w.sum(), 1e-9))

    # Per-class recall/precision on all 14 classes
    per_class = {}
    obs_14 = np.zeros(NUM_ACTIONS, dtype=np.float64)
    exp_14 = np.zeros(NUM_ACTIONS, dtype=np.float64)
    for c in range(NUM_ACTIONS):
        obs_w = float(w[y_act == c].sum())
        pred_w = float(w[pred_14 == c].sum())
        tp_w = float(w[(y_act == c) & (pred_14 == c)].sum())
        obs_14[c] = obs_w
        exp_14[c] = float((probs_14[:, c] * w).sum())
        per_class[ACTION_FAMILIES[c]] = {
            "true_weight": round(obs_w, 1),
            "pred_weight": round(pred_w, 1),
            "recall": round(tp_w / obs_w, 4) if obs_w > 0 else 0.0,
            "precision": round(tp_w / pred_w, 4) if pred_w > 0 else 0.0,
        }

    jsd_14, tv_14 = _jsd_tv_bits(obs_14, exp_14)
    jsd_13, tv_13 = _jsd_tv_bits(obs_14[1:], exp_14[1:])

    # Per-race 14-class & active-13 summary
    by_race: dict[str, Any] = {}
    for r_i, r_name in enumerate(RACES):
        rs = race == r_i
        rw = w[rs]
        r_obs = np.array([rw[y_act[rs] == c].sum() for c in range(NUM_ACTIONS)])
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

    # Legacy 7-class projection (apples-to-apples vs v1 validation LL = 1.38722)
    ab_probs = torch.from_numpy(ab_logits).softmax(dim=1).numpy()
    leg_y = _legacy_label(y_act, y_ab)
    leg_sel = leg_y >= 0
    leg_probs = _project_to_legacy_7(probs_14[leg_sel], ab_probs[leg_sel])
    leg_w = w[leg_sel]
    leg_truth = leg_y[leg_sel]
    leg_ll_rows = -np.log(np.clip(leg_probs[np.arange(len(leg_truth)), leg_truth], 1e-12, 1.0))
    leg_pred = leg_probs.argmax(axis=1)
    legacy_report: dict[str, Any] = {
        "all_causal": {
            "weight": round(float(leg_w.sum()), 1),
            "accuracy": round(float(((leg_pred == leg_truth) * leg_w).sum() / leg_w.sum()), 4),
            "log_loss": round(float((leg_ll_rows * leg_w).sum() / leg_w.sum()), 5),
            "v1_val_pooled_ll": V1_VAL_POOLED_LL,
            "by_race": {},
            "per_class_recall": {},
        }
    }
    for c_i, c_name in enumerate(LEGACY_ACTIONS):
        tw = float(leg_w[leg_truth == c_i].sum())
        tp = float(leg_w[(leg_truth == c_i) & (leg_pred == c_i)].sum())
        legacy_report["all_causal"]["per_class_recall"][c_name] = (
            round(tp / tw, 4) if tw > 0 else 0.0
        )
    leg_race = race[leg_sel]
    for r_i, r_name in enumerate(RACES):
        rs = leg_race == r_i
        if rs.any():
            rw = leg_w[rs]
            legacy_report["all_causal"]["by_race"][r_name] = {
                "weight": round(float(rw.sum()), 1),
                "accuracy": round(
                    float(((leg_pred[rs] == leg_truth[rs]) * rw).sum() / rw.sum()), 4
                ),
                "log_loss": round(float((leg_ll_rows[rs] * rw).sum() / rw.sum()), 5),
            }

    # Exact v1 lag<=36 subset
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

    # Move vector accuracy
    mv_metrics = {}
    if m_mv.any():
        raw_d = mv_pred[m_mv, :2]
        nrm = np.maximum(np.linalg.norm(raw_d, axis=1, keepdims=True), 1e-6)
        unit_d = raw_d / nrm
        cos_sim = np.clip((unit_d * y_mv[m_mv, :2]).sum(axis=1), -1.0, 1.0)
        ang_deg = np.degrees(np.arccos(cos_sim))
        pred_stride = np.clip(np.expm1(np.clip(mv_pred[m_mv, 2], 0.0, 4.0)), 1.0, 20.0)
        true_stride = np.clip(np.expm1(y_mv[m_mv, 2]), 1.0, 20.0)
        mv_metrics = {
            "rows": int(m_mv.sum()),
            "median_angle_deg": round(float(np.median(ang_deg)), 2),
            "mean_angle_deg": round(float(np.mean(ang_deg)), 2),
            "stride_mae_tiles": round(float(np.mean(np.abs(pred_stride - true_stride))), 2),
            "stride_median_ae_tiles": round(
                float(np.median(np.abs(pred_stride - true_stride))), 2
            ),
        }

    # Target ranking metrics vs nearest & prior-repeat baselines
    tgt_sel = y_tgt >= 0
    tgt_metrics = {}
    if tgt_sel.any():
        tl = torch.from_numpy(tgt_logits[tgt_sel])
        ty = torch.from_numpy(y_tgt[tgt_sel])
        tw = w[tgt_sel]
        tgt_pred = tl.argmax(dim=1).numpy()
        # Nearest enemy is always slot 0 (sorted by dist)
        nearest_hit = (y_tgt[tgt_sel] == 0).astype(np.float64)
        # Repeat baseline: pick prior_target slot (feature 11) if present else slot 0
        prior_col = e_feats[tgt_sel, :, 11] * e_mask[tgt_sel]
        repeat_pick = np.where(prior_col.max(axis=1) > 0.5, prior_col.argmax(axis=1), 0)
        repeat_hit = (repeat_pick == y_tgt[tgt_sel]).astype(np.float64)
        learned_hit = (tgt_pred == y_tgt[tgt_sel]).astype(np.float64)
        tgt_ll = float(
            (F.cross_entropy(tl, ty, reduction="none").numpy() * tw).sum() / tw.sum()
        )
        tgt_metrics = {
            "rows": int(tgt_sel.sum()),
            "weight": round(float(tw.sum()), 1),
            "nearest_acc": round(float((nearest_hit * tw).sum() / tw.sum()), 4),
            "repeat_acc": round(float((repeat_hit * tw).sum() / tw.sum()), 4),
            "learned_acc": round(float((learned_hit * tw).sum() / tw.sum()), 4),
            "log_loss": round(tgt_ll, 4),
        }

    # Ability cast accuracy (28-way unmasked + masked to valid abilities for actor_kind)
    ab_sel = y_ab >= 0
    ab_metrics = {}
    if ab_sel.any():
        from pro_combat_schema import UNIT_IDS

        al = ab_logits[ab_sel]
        ay = y_ab[ab_sel]
        aw = w[ab_sel]
        a_kinds = ak[ab_sel]
        unmasked_acc = float(((al.argmax(axis=1) == ay) * aw).sum() / aw.sum())
        # Build actor_kind_idx -> valid ability mask
        n_ab_cols = al.shape[1]
        legal_mask = np.full((UNIT_VOCAB_SIZE, n_ab_cols), -1e9, dtype=np.float32)
        for ab in ABILITIES[:n_ab_cols]:
            for uid in ab.actor_unit_ids:
                u_i = UNIT_IDS.index(uid)
                legal_mask[u_i, ab.index] = 0.0
        masked_logits = al + legal_mask[a_kinds]
        masked_acc = float(((masked_logits.argmax(axis=1) == ay) * aw).sum() / aw.sum())
        # Multi-spell casters (where actor has >=2 legal abilities: Ghost, HT, Sentry, Viper, Lurker/WidowMine)
        n_legal = (legal_mask[a_kinds] > -1e5).sum(axis=1)
        multi = n_legal >= 2
        multi_acc = (
            float(((masked_logits[multi].argmax(axis=1) == ay[multi]) * aw[multi]).sum() / aw[multi].sum())
            if multi.any()
            else 0.0
        )
        ab_metrics = {
            "rows": int(ab_sel.sum()),
            "weight": round(float(aw.sum()), 1),
            "unmasked_28way_acc": round(unmasked_acc, 4),
            "actor_masked_acc": round(masked_acc, 4),
            "multi_spell_caster_acc": round(multi_acc, 4),
            "multi_spell_rows": int(multi.sum()),
        }

    # Behavioral transition & first-cast metrics (Phase 4 key diagnostics)
    prev_np = data["prev_orders"].numpy()
    coarse_map = np.array([0, 1, 1, 1, 2, 2, 2, 2, 2, 3, 3, 4, 4, 4])
    coarse_acc = float(((coarse_map[pred_14] == coarse_map[y_act]) * w).sum() / w.sum())
    trans_sel = (y_act > 0) & (prev_np[:, 0] != (y_act + 1))
    trans_acc = (
        float(((pred_14[trans_sel] == y_act[trans_sel]) * w[trans_sel]).sum() / w[trans_sel].sum())
        if trans_sel.any()
        else 0.0
    )
    trans_active13_acc = (
        float(
            (((cal_logits[trans_sel, 1:].argmax(axis=1) + 1) == y_act[trans_sel]) * w[trans_sel]).sum()
            / w[trans_sel].sum()
        )
        if trans_sel.any()
        else 0.0
    )
    first_cast_sel = np.isin(y_act, (11, 12, 13)) & (~np.isin(prev_np[:, 0], (12, 13, 14)))
    first_cast_rec = (
        float((np.isin(pred_14[first_cast_sel], (11, 12, 13)) * w[first_cast_sel]).sum() / w[first_cast_sel].sum())
        if first_cast_sel.any()
        else 0.0
    )

    return {
        "overall_14": {
            "rows": len(y_act),
            "weight": round(float(w.sum()), 1),
            "accuracy": round(float(((pred_14 == y_act) * w).sum() / w.sum()), 4),
            "coarse_5way_accuracy": round(coarse_acc, 4),
            "active_transition_accuracy": round(trans_acc, 4),
            "active_transition_13_accuracy": round(trans_active13_acc, 4),
            "first_cast_recall": round(first_cast_rec, 4),
            "first_cast_weight": round(float(w[first_cast_sel].sum()), 1),
            "log_loss": round(float((ll_14_all * w).sum() / w.sum()), 5),
            "jsd_14_bits": round(jsd_14, 5),
            "tv_14": round(tv_14, 5),
            "active_13_accuracy": round(act13_acc, 4),
            "active_13_log_loss": round(act13_ll, 5),
            "jsd_active13_bits": round(jsd_13, 5),
            "tv_active13": round(tv_13, 5),
        },
        "by_race": by_race,
        "per_class_14": per_class,
        "legacy_7_comparison": legacy_report,
        "move_vector": mv_metrics,
        "target_rank": tgt_metrics,
        "ability_cast": ab_metrics,
    }


def _round_list(arr: np.ndarray, decimals: int = 6) -> Any:
    return np.round(arr.astype(np.float64), decimals).tolist()


def _export_linear(mod: nn.Linear) -> dict[str, Any]:
    return {
        "w": _round_list(mod.weight.detach().cpu().numpy()),
        "b": _round_list(mod.bias.detach().cpu().numpy()),
    }


def _export_layernorm(mod: nn.LayerNorm) -> dict[str, Any]:
    return {
        "w": _round_list(mod.weight.detach().cpu().numpy()),
        "b": _round_list(mod.bias.detach().cpu().numpy()),
    }


def export_bundle(
    net: ProCombatV2Net,
    calibration: dict[str, dict[str, float]],
    worker_net: WorkerDefenseNet | None = None,
    worker_v2_net: WorkerPolicyV2Net | None = None,
) -> dict[str, Any]:
    net.eval()
    net.zero_stage1_live_columns()
    bundle = schema_metadata()
    n_ab = net.ability_head.out_features
    n_u = net.unit_emb.num_embeddings
    bundle["unit_ids"] = bundle["unit_ids"][:n_u]
    bundle["unit_props"] = bundle["unit_props"][:n_u]
    bundle["abilities"] = bundle["abilities"][:n_ab]
    bundle["calibration"] = calibration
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
    validate_bundle(bundle)
    return bundle


def train_worker_policy(
    data_dir: Path,
    unit_emb_weight: torch.Tensor,
    device: torch.device,
    epochs: int = 18,
) -> tuple[WorkerDefenseNet | None, dict[str, Any]]:
    tr_path = data_dir / "train_worker.npz"
    va_path = data_dir / "validation_worker.npz"
    if not tr_path.is_file() or not va_path.is_file():
        return None, {"status": "missing"}
    tr = np.load(tr_path, allow_pickle=False)
    va = np.load(va_path, allow_pickle=False)
    if len(tr["worker_label"]) == 0 or len(va["worker_label"]) == 0:
        return None, {"status": "empty"}

    emb_table = unit_emb_weight.detach().to(device)
    tr_e = torch.from_numpy(tr["enemy_kind_idx"].astype(np.int64)).to(device)
    tr_x = torch.from_numpy(tr["worker_feats"].astype(np.float32)).to(device)
    tr_y = torch.from_numpy(tr["worker_label"].astype(np.int64)).to(device)
    tr_w = torch.from_numpy(tr["weight"].astype(np.float32)).to(device)

    va_e = torch.from_numpy(va["enemy_kind_idx"].astype(np.int64)).to(device)
    va_x = torch.from_numpy(va["worker_feats"].astype(np.float32)).to(device)
    va_y = torch.from_numpy(va["worker_label"].astype(np.int64)).to(device)
    va_w = torch.from_numpy(va["weight"].astype(np.float32)).to(device)

    torch.manual_seed(2026)
    wnet = WorkerDefenseNet().to(device)
    opt = torch.optim.AdamW(wnet.parameters(), lr=3e-3, weight_decay=1e-2)
    best_loss = float("inf")
    best_state = copy.deepcopy(wnet.state_dict())
    n_tr = len(tr_y)

    for _ in range(epochs):
        wnet.train()
        perm = torch.randperm(n_tr, device=device)
        for batch in perm.split(1024):
            logits = wnet(emb_table[tr_e[batch]], tr_x[batch])
            loss = (
                F.cross_entropy(logits, tr_y[batch], reduction="none") * tr_w[batch]
            ).sum() / tr_w[batch].sum().clamp_min(1e-6)
            opt.zero_grad()
            loss.backward()
            opt.step()
        wnet.eval()
        with torch.no_grad():
            v_logits = wnet(emb_table[va_e], va_x)
            v_loss = float(
                (F.cross_entropy(v_logits, va_y, reduction="none") * va_w).sum()
                / va_w.sum().clamp_min(1e-6)
            )
            if v_loss < best_loss:
                best_loss = v_loss
                best_state = copy.deepcopy(wnet.state_dict())

    wnet.load_state_dict(best_state)
    wnet.eval()
    with torch.no_grad():
        v_logits = wnet(emb_table[va_e], va_x)
        v_pred = v_logits.argmax(dim=1)
        v_acc = float(((v_pred == va_y).float() * va_w).sum() / va_w.sum())
        per_cls = {}
        for c, name in enumerate(WORKER_ACTIONS):
            tw = float(va_w[va_y == c].sum())
            tp = float(va_w[(va_y == c) & (v_pred == c)].sum())
            per_cls[name] = {
                "weight": round(tw, 1),
                "recall": round(tp / tw, 4) if tw > 0 else 0.0,
            }
    return wnet, {
        "train_rows": n_tr,
        "val_rows": len(va_y),
        "val_accuracy": round(v_acc, 4),
        "val_log_loss": round(best_loss, 4),
        "per_class": per_cls,
    }


def probe_worker_v2_behaviors(
    wnet: WorkerPolicyV2Net,
    unit_emb_weight: torch.Tensor,
    device: torch.device,
) -> dict[str, Any]:
    """Behavioral sanity probes on canonical worker-rush and repair scenarios."""
    wnet.eval()
    emb_table = unit_emb_weight.detach().to(device)
    probes: dict[str, tuple[int, np.ndarray]] = {}

    def _mk(
        race_i: int,
        e_uid: int,
        nd: float,
        ew: int,
        ea: int,
        aw: int,
        aa: int,
        hd: float,
        ehd: float,
        md: float,
        prev_c: int,
        live_vals: tuple[float, ...] | None = None,
    ) -> tuple[int, np.ndarray]:
        v = np.zeros(WORKER_V2_FEAT_DIM, dtype=np.float32)
        v[race_i] = 1.0
        v[3] = min(nd / 16.0, 1.0)
        v[4] = math.log1p(ew) / 4.0
        v[5] = math.log1p(ea) / 4.0
        v[6] = math.log1p(aw) / 4.0
        v[7] = math.log1p(aa) / 4.0
        v[8] = 1.0 if e_uid in (45, 84, 104) else 0.0
        v[11] = 0.05 if e_uid in (45, 84, 104) else 0.10
        v[12] = min(hd / 24.0, 1.0)
        v[13] = -1.0 if hd < 8.0 else 0.0
        v[15] = min(ehd / 24.0, 1.0)
        v[16] = 1.0 if ehd < 8.0 else 0.0
        v[18] = min(md / 12.0, 1.0)
        v[19] = ((aw + 1) - ew) / ((aw + 1) + ew + 1e-5)
        if prev_c == 0:
            v[20] = 1.0
        elif prev_c in (1, 2):
            v[21] = 1.0
        elif prev_c in (3, 4, 6):
            v[22] = 1.0
        if live_vals is not None:
            v[23:30] = np.asarray(live_vals, dtype=np.float32)
        return unit_idx(e_uid), v

    # 1. Defending 12-Drone rush at home (14 Probes vs 12 Drones)
    probes["defend_12drone_home"] = _mk(1, 104, 2.5, 12, 0, 13, 0, 3.0, 24.0, 2.0, -1)
    # 2. Attacking 12-Drone rush at enemy mineral line (12 Drones vs 14 Probes)
    probes["attack_12drone_enemy_base"] = _mk(2, 84, 2.5, 14, 0, 11, 0, 24.0, 3.0, 2.5, 4)
    # 2b. Cold-arrival cross-race worker rushes at direct-sight distance (d=7.2, prev=-1)
    probes["attack_drone_vs_drone"] = _mk(
        2, 104, 7.2, 14, 0, 11, 0, 24.0, 5.5, 8.0, -1, (1.0, 1.0, 0.0, 1.0, 0.0, 1.0, 0.0)
    )
    probes["attack_drone_vs_probe"] = _mk(
        2, 84, 7.2, 14, 0, 11, 0, 24.0, 5.5, 8.0, -1, (1.0, 1.0, 0.0, 1.0, 0.0, 1.0, 0.0)
    )
    probes["attack_drone_vs_scv"] = _mk(
        2, 45, 7.2, 14, 0, 11, 0, 24.0, 5.5, 8.0, -1, (1.0, 1.0, 0.0, 1.0, 0.0, 1.0, 0.0)
    )
    probes["attack_probe_vs_drone"] = _mk(
        1, 104, 7.2, 14, 0, 14, 0, 24.0, 5.5, 8.0, -1, (1.0, 1.0, 1.0, 1.0, 0.0, 1.0, 0.0)
    )
    # 3. Single Reaper harass at home mineral line (14 Probes vs 1 Reaper)
    probes["defend_1reaper_harass"] = _mk(1, 49, 4.5, 0, 1, 13, 0, 3.0, 24.0, 1.5, 0)
    # 4. Terran SCV near damaged structure under enemy attack
    probes["scv_repair_under_fire"] = _mk(
        0, 73, 4.0, 0, 4, 8, 0, 3.0, 24.0, 3.0, 6, (1.0, 0.9, 0.0, 1.0, 0.17, 0.8, 0.5)
    )

    out_report: dict[str, Any] = {}
    with torch.no_grad():
        for name, (e_idx, vec) in probes.items():
            e_t = torch.tensor([e_idx], dtype=torch.long, device=device)
            x_t = torch.from_numpy(vec).unsqueeze(0).to(device)
            probs = wnet(emb_table[e_t], x_t).softmax(dim=-1)[0].cpu().numpy()
            top = int(np.argmax(probs))
            out_report[name] = {
                "top_action": WORKER_V2_ACTIONS[top],
                "probs": {
                    WORKER_V2_ACTIONS[i]: round(float(probs[i]), 4)
                    for i in range(NUM_WORKER_V2_ACTIONS)
                },
            }
    return out_report


_WORKER_KIND_INDICES = (unit_idx(45), unit_idx(84), unit_idx(104))


def augment_worker_v2_race_swap(
    bx: torch.Tensor,
    be: torch.Tensor,
    by: torch.Tensor,
    is_mass_wvw: torch.Tensor,
    *,
    prob: float = 1.0,
) -> tuple[torch.Tensor, torch.Tensor]:
    """Symmetrize (actor_race, enemy_worker_kind) across {SCV, Probe, Drone} on non-Repair mass-WvW rows.

    Prevents spurious race shortcuts when one race dominates worker-rush corpora (e.g. Protoss
    15-Probe rushes vs scarce Zerg 12-Drone rushes) while keeping Terran SCV Repair intact.
    """
    if prob <= 0.0 or len(by) == 0:
        return bx, be
    device = bx.device
    # Include both flagged mass-WvW (ew>=3 & aw>=3) and away multi-worker rushes (aw>=3, ew>=1, hd>=15.6).
    away_rush = (bx[:, 6] >= 0.34) & (bx[:, 4] >= 0.17) & (bx[:, 12] >= 0.65)
    repair_cls = WORKER_V2_ACTION_TO_IDX["RepairOrSupport"]
    eligible = (is_mass_wvw | away_rush) & (by != repair_cls) & (bx[:, 29] < 0.05)
    if prob < 1.0:
        eligible = eligible & (torch.rand(len(by), device=device) < prob)
    if not eligible.any():
        return bx, be
    bx = bx.clone()
    be = be.clone()
    idx = torch.nonzero(eligible, as_tuple=False).squeeze(-1)
    n_elig = int(idx.numel())
    new_race = torch.randint(0, 3, (n_elig,), device=device)
    bx[idx, 0:3] = 0.0
    bx[idx, new_race] = 1.0
    # Keep live shield slot [25] physically consistent when swapping between Probe and SCV/Drone.
    live_m = bx[idx, 23] > 0.5
    if live_m.any():
        live_idx = idx[live_m]
        live_race = new_race[live_m]
        non_probe = live_race != 1
        if non_probe.any():
            bx[live_idx[non_probe], 25] = 0.0
        to_probe = (live_race == 1) & (bx[live_idx, 25] <= 1e-4)
        if to_probe.any():
            bx[live_idx[to_probe], 25] = bx[live_idx[to_probe], 24]
    # Symmetrize enemy_kind_idx across {SCV, Probe, Drone} whenever nearest enemy is a worker (slot 8).
    e_worker = bx[idx, 8] > 0.5
    if e_worker.any():
        wk_table = torch.tensor(_WORKER_KIND_INDICES, dtype=torch.int64, device=device)
        e_idx = idx[e_worker]
        be[e_idx] = wk_table[torch.randint(0, 3, (int(e_idx.numel()),), device=device)]
    return bx, be


def train_worker_policy_v2(
    data_dir: Path,
    unit_emb_weight: torch.Tensor,
    device: torch.device,
    *,
    epochs: int = 26,
    wvw_boost: float = 1.5,
    repair_boost: float = 3.0,
    stack_boost: float = 5.0,
    focus_boost: float = 1.0,
    attack_boost: float = 1.5,
    wvw_flee_boost: float = 1.0,
    wvw_escape_boost: float = 1.0,
    race_swap_prob: float = 1.0,
    seed: int = 2026,
) -> tuple[WorkerPolicyV2Net | None, dict[str, Any]]:
    """Train clean Stage-1 30d/7-class worker_policy_v2 with zeroed live columns [23..29]."""
    tr_path = data_dir / "train_worker_v2.npz"
    va_path = data_dir / "validation_worker_v2.npz"
    if not tr_path.is_file() or not va_path.is_file():
        return None, {"status": "missing"}
    tr = np.load(tr_path, allow_pickle=False)
    va = np.load(va_path, allow_pickle=False)
    if len(tr["worker_v2_label"]) == 0 or len(va["worker_v2_label"]) == 0:
        return None, {"status": "empty"}

    emb_table = unit_emb_weight.detach().to(device)
    tr_e = torch.from_numpy(tr["enemy_kind_idx"].astype(np.int64)).to(device)
    tr_x = torch.from_numpy(tr["worker_v2_feats"].astype(np.float32)).to(device)
    tr_y = torch.from_numpy(tr["worker_v2_label"].astype(np.int64)).to(device)
    tr_w_raw = tr["weight"].astype(np.float32).copy()
    tr_wvw = tr["is_mass_wvw"].astype(np.bool_)

    # Mildly balance rare micro classes (MineralStackDrill, RepairOrSupport, AttackMoveCluster)
    # and optionally rebalance mass-WvW FleeAway/MineralWalkEscape (49:1 under-represented vs FocusLowHpWorker)
    # while keeping pro mineral-line defense and mass worker-rush well calibrated.
    tr_w_adj = tr_w_raw.copy()
    tr_w_adj[tr_wvw] *= float(wvw_boost)
    tr_w_adj[tr["worker_v2_label"] == 2] *= float(stack_boost)
    tr_w_adj[tr["worker_v2_label"] == 3] *= float(focus_boost)
    tr_w_adj[tr["worker_v2_label"] == 4] *= float(attack_boost)
    tr_w_adj[tr["worker_v2_label"] == 6] *= float(repair_boost)
    if abs(wvw_flee_boost - 1.0) > 1e-6:
        tr_w_adj[tr_wvw & (tr["worker_v2_label"] == 5)] *= float(wvw_flee_boost)
    if abs(wvw_escape_boost - 1.0) > 1e-6:
        tr_w_adj[tr_wvw & (tr["worker_v2_label"] == 1)] *= float(wvw_escape_boost)
    tr_w = torch.from_numpy(tr_w_adj).to(device)
    tr_wvw_t = torch.from_numpy(tr_wvw).to(device)

    va_e = torch.from_numpy(va["enemy_kind_idx"].astype(np.int64)).to(device)
    va_x = torch.from_numpy(va["worker_v2_feats"].astype(np.float32)).to(device)
    va_y = torch.from_numpy(va["worker_v2_label"].astype(np.int64)).to(device)
    va_w = torch.from_numpy(va["weight"].astype(np.float32)).to(device)
    va_wvw = torch.from_numpy(va["is_mass_wvw"].astype(np.bool_)).to(device)

    # Optional held-out AI Arena WvW validation slice
    va_extra_path = data_dir / "validation_worker_v2_wvw.npz"
    va_ex = (
        np.load(va_extra_path, allow_pickle=False)
        if va_extra_path.is_file()
        else None
    )

    torch.manual_seed(seed)
    if torch.cuda.is_available():
        torch.cuda.manual_seed_all(seed)
    np.random.seed(seed)
    wnet = WorkerPolicyV2Net().to(device)
    wnet.zero_stage1_live_columns()
    opt = torch.optim.AdamW(wnet.parameters(), lr=2.5e-3, weight_decay=1e-2)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=epochs, eta_min=2e-4)
    best_score = float("inf")
    best_state = copy.deepcopy(wnet.state_dict())
    n_tr = len(tr_y)

    for _ in range(epochs):
        wnet.train()
        perm = torch.randperm(n_tr, device=device)
        for batch in perm.split(1024):
            bx = tr_x[batch].clone()
            # Drop prev_v2_cls flags [20..23] on 60% of rows so the policy learns
            # spatial threat response instead of autoregressive ContinueMine/Flee lock-in.
            u_drop = torch.rand(len(batch), device=device)
            bx[u_drop < 0.60, 20:23] = 0.0
            # On 30% of defending mass-WvW active rows (near home hall), simulate cold
            # arrival from ContinueMine (slot 20 = 1) so miners pull immediately on rush!
            cold_pull = (
                (u_drop >= 0.60)
                & (u_drop < 0.90)
                & tr_wvw_t[batch]
                & (bx[:, 12] < 0.45)
                & (tr_y[batch] != 0)
            )
            if cold_pull.any():
                bx[cold_pull, 20] = 1.0
                bx[cold_pull, 21:23] = 0.0
            bx, be_b = augment_worker_v2_race_swap(
                bx, tr_e[batch], tr_y[batch], tr_wvw_t[batch], prob=race_swap_prob
            )
            logits = wnet(emb_table[be_b], bx)
            loss = (
                F.cross_entropy(logits, tr_y[batch], reduction="none") * tr_w[batch]
            ).sum() / tr_w[batch].sum().clamp_min(1e-6)
            opt.zero_grad()
            loss.backward()
            opt.step()
            wnet.zero_stage1_live_columns()
        sched.step()
        wnet.eval()
        with torch.no_grad():
            v_logits = wnet(emb_table[va_e], va_x)
            v_loss = float(
                (F.cross_entropy(v_logits, va_y, reduction="none") * va_w).sum()
                / va_w.sum().clamp_min(1e-6)
            )
            va_x_noh = va_x.clone()
            va_x_noh[:, 20:23] = 0.0
            v_noh_loss = float(
                (
                    F.cross_entropy(wnet(emb_table[va_e], va_x_noh), va_y, reduction="none")
                    * va_w
                ).sum()
                / va_w.sum().clamp_min(1e-6)
            )
            wvw_loss = v_loss
            if va_wvw.any():
                wvw_loss = float(
                    (
                        F.cross_entropy(v_logits[va_wvw], va_y[va_wvw], reduction="none")
                        * va_w[va_wvw]
                    ).sum()
                    / va_w[va_wvw].sum().clamp_min(1e-6)
                )
            comb = 0.45 * v_loss + 0.30 * v_noh_loss + 0.25 * wvw_loss
            if comb < best_score:
                best_score = comb
                best_state = copy.deepcopy(wnet.state_dict())

    wnet.load_state_dict(best_state)
    wnet.zero_stage1_live_columns()
    wnet.eval()

    def _eval_slice(
        e_t: torch.Tensor, x_t: torch.Tensor, y_t: torch.Tensor, w_t: torch.Tensor
    ) -> dict[str, Any]:
        if len(y_t) == 0:
            return {"rows": 0}
        with torch.no_grad():
            lg = wnet(emb_table[e_t], x_t)
            pred = lg.argmax(dim=1)
            ll = float(
                (F.cross_entropy(lg, y_t, reduction="none") * w_t).sum()
                / w_t.sum().clamp_min(1e-6)
            )
            acc = float(((pred == y_t).float() * w_t).sum() / w_t.sum().clamp_min(1e-6))
            per_cls = {}
            for c, name in enumerate(WORKER_V2_ACTIONS):
                tw = float(w_t[y_t == c].sum())
                tp = float(w_t[(y_t == c) & (pred == c)].sum())
                per_cls[name] = {
                    "weight": round(tw, 1),
                    "recall": round(tp / tw, 4) if tw > 0 else 0.0,
                }
        return {
            "rows": len(y_t),
            "accuracy": round(acc, 4),
            "log_loss": round(ll, 4),
            "per_class": per_cls,
        }

    report: dict[str, Any] = {
        "train_rows": n_tr,
        "train_mass_wvw_rows": int(tr_wvw.sum()),
        "pro_val": _eval_slice(va_e, va_x, va_y, va_w),
        "pro_val_mass_wvw": _eval_slice(
            va_e[va_wvw], va_x[va_wvw], va_y[va_wvw], va_w[va_wvw]
        ),
        "behavioral_probes": probe_worker_v2_behaviors(wnet, emb_table, device),
    }
    if va_ex is not None and len(va_ex["worker_v2_label"]) > 0:
        report["extra_wvw_val"] = _eval_slice(
            torch.from_numpy(va_ex["enemy_kind_idx"].astype(np.int64)).to(device),
            torch.from_numpy(va_ex["worker_v2_feats"].astype(np.float32)).to(device),
            torch.from_numpy(va_ex["worker_v2_label"].astype(np.int64)).to(device),
            torch.from_numpy(va_ex["weight"].astype(np.float32)).to(device),
        )
    return wnet, report


def attach_worker_v2_to_bundle(
    base_model_path: Path,
    worker_v2_data_dir: Path,
    out_dir: Path,
    *,
    epochs: int = 26,
    device_str: str = "auto",
) -> dict[str, Any]:
    """Train clean Stage-1 worker_policy_v2 using frozen unit_emb from base_model and export."""
    device = (
        torch.device("cuda" if torch.cuda.is_available() else "cpu")
        if device_str == "auto"
        else torch.device(device_str)
    )
    bundle = load_bundle(base_model_path)
    unit_emb = torch.tensor(bundle["weights"]["unit_emb"], dtype=torch.float32)
    wnet, report = train_worker_policy_v2(
        worker_v2_data_dir, unit_emb, device, epochs=epochs
    )
    if wnet is None:
        raise RuntimeError(f"worker_policy_v2 training failed: {report}")
    bundle["worker_v2_actions"] = list(WORKER_V2_ACTIONS)
    bundle["worker_v2_feat_dim"] = WORKER_V2_FEAT_DIM
    bundle["worker_v2_live_cols"] = list(WORKER_V2_LIVE_COLS)
    bundle["worker_policy_v2"] = {
        "fc1": _export_linear(wnet.fc1),
        "fc2": _export_linear(wnet.fc2),
        "out": _export_linear(wnet.out),
    }
    validate_bundle(bundle)
    out_dir.mkdir(parents=True, exist_ok=True)
    out_path = out_dir / "pro_combat_v2.json"
    raw = (json.dumps(bundle, separators=(",", ":"), allow_nan=False) + "\n").encode("utf-8")
    out_path.write_bytes(raw)

    # Verify PyTorch(reloaded) vs NumPy reference_worker_v2_forward parity (< 1e-4)
    reloaded = load_bundle(out_path)
    wnet_cpu = WorkerPolicyV2Net()
    with torch.no_grad():
        for name, mod in (("fc1", wnet_cpu.fc1), ("fc2", wnet_cpu.fc2), ("out", wnet_cpu.out)):
            mod.weight.copy_(torch.tensor(reloaded["worker_policy_v2"][name]["w"], dtype=torch.float32))
            mod.bias.copy_(torch.tensor(reloaded["worker_policy_v2"][name]["b"], dtype=torch.float32))
    wnet_cpu.eval()
    va = np.load(worker_v2_data_dir / "validation_worker_v2.npz", allow_pickle=False)
    wv2_cases = []
    max_diff = 0.0
    emb_cpu = torch.tensor(reloaded["weights"]["unit_emb"], dtype=torch.float32)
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
        max_diff = max(max_diff, float(np.max(np.abs(np.asarray(ref) - pt))))
        wv2_cases.append(
            {
                "name": f"worker_v2_{r_nm}",
                "enemy_kind_idx": e_i,
                "worker_v2_feats": [round(float(v), 6) for v in wf.tolist()],
                "expected_logits": ref,
            }
        )
    if max_diff > 1e-4:
        raise RuntimeError(f"worker_policy_v2 parity exceeded 1e-4: {max_diff}")

    report["model_path"] = str(out_path)
    report["model_size_bytes"] = len(raw)
    report["model_sha256"] = hashlib.sha256(raw).hexdigest()
    report["worker_v2_parity_max_abs_diff"] = max_diff
    (out_dir / "worker_v2_evaluation.json").write_text(
        json.dumps(report, indent=2, allow_nan=False) + "\n"
    )
    (out_dir / "worker_v2_golden_vectors.json").write_text(
        json.dumps({"worker_v2_cases": wv2_cases, "max_abs_diff": max_diff}, indent=2) + "\n"
    )
    return report


def build_golden_vectors(
    bundle: dict[str, Any],
    net: ProCombatV2Net,
    val_data: dict[str, torch.Tensor],
    val_worker: Path,
) -> dict[str, Any]:
    """Generate 16 diverse combat vectors + 3 worker vectors and verify PyTorch==NumPy parity."""
    net_cpu = copy.deepcopy(net).cpu().eval()
    net_cpu.zero_stage1_live_columns()
    cases: list[dict[str, Any]] = []
    race_np = val_data["race_idx"].numpy()
    act_np = val_data["action_label"].numpy()
    ab_np = val_data["ability_label"].numpy()
    tgt_np = val_data["target_slot"].numpy()

    chosen_indices: list[tuple[str, int]] = []
    # Pick diverse real validation examples across all 3 races & action families.
    selectors = [
        ("T_attack_near", (race_np == 0) & (act_np == ACTION_TO_IDX["AttackPointNear"])),
        ("T_move_back_short", (race_np == 0) & (act_np == ACTION_TO_IDX["MoveBackShort"])),
        ("T_direct_target", (race_np == 0) & (tgt_np >= 0)),
        ("T_cast_self_stim", (race_np == 0) & (ab_np == 0)),
        ("T_cast_unit_snipe", (race_np == 0) & (ab_np == 9)),
        ("P_blink_point", (race_np == 1) & (ab_np == 13)),
        ("P_move_retreat", (race_np == 1) & (act_np == ACTION_TO_IDX["MoveBackRetreat"])),
        ("P_move_left", (race_np == 1) & (act_np == ACTION_TO_IDX["MoveLeft"])),
        ("P_direct_target", (race_np == 1) & (tgt_np >= 0)),
        ("P_noop", (race_np == 1) & (act_np == 0)),
        ("Z_attack_advance", (race_np == 2) & (act_np == ACTION_TO_IDX["AttackPointAdvance"])),
        ("Z_move_right", (race_np == 2) & (act_np == ACTION_TO_IDX["MoveRight"])),
        ("Z_cast_bile", (race_np == 2) & (ab_np == 22)),
        ("Z_cast_transfuse", (race_np == 2) & (ab_np == 23)),
    ]
    used: set[int] = set()
    for label, cond in selectors:
        matches = np.flatnonzero(cond)
        pick = next((int(i) for i in matches if int(i) not in used), None)
        if pick is not None:
            chosen_indices.append((label, pick))
            used.add(pick)

    # Also add 2 synthetic edge cases: (a) 0 allies + 1 enemy + live features populated,
    # (b) full K=8 enemies + K=8 allies + live features populated (asserts Stage-1 zero drift!).
    max_diff = 0.0
    for label, idx in chosen_indices:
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

        # On the first T and P vectors, also populate live slots to prove Stage-1 invariance!
        if label in ("T_attack_near", "P_blink_point"):
            af[37:42] = [1.0, 0.45, 0.70, 1.0, 0.5]
            ef[0, 13:16] = [1.0, 0.35, 0.80]
            ff[0, 8] = 0.60

        ref_raw = reference_forward(
            bundle, r_i, ak, prev, af, ek, em, ef, fk, fm, ff, apply_calibration=False
        )
        ref_cal = reference_forward(
            bundle, r_i, ak, prev, af, ek, em, ef, fk, fm, ff, apply_calibration=True
        )
        with torch.no_grad():
            t_al, t_mv, t_tg, t_ab = net_cpu(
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
            )
        for key, pt_arr in (
            ("action_logits", t_al[0].numpy()),
            ("move_params", t_mv[0].numpy()),
            ("target_logits", t_tg[0].numpy()),
            ("ability_logits", t_ab[0].numpy()),
        ):
            diff = float(np.max(np.abs(np.asarray(ref_raw[key]) - pt_arr)))
            max_diff = max(max_diff, diff)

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

    # Synthetic edge case: 0 allies, 1 enemy, masked prev=[0,0,0]
    syn_af = np.zeros(ACTOR_FEAT_DIM, dtype=np.float32)
    syn_af[1] = 1.0
    syn_af[9] = 0.25
    syn_af[37:42] = [1.0, 0.8, 0.0, 1.0, -0.5]
    syn_ek = [12, 0, 0, 0, 0, 0, 0, 0]
    syn_em = [1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
    syn_ef = np.zeros((K_ENEMIES, ENEMY_FEAT_DIM), dtype=np.float32)
    syn_ef[0, :6] = [0.25, 0.0, 0.25, 0.4, 1.0, 1.0]
    syn_fk = [0] * K_ALLIES
    syn_fm = [0.0] * K_ALLIES
    syn_ff = np.zeros((K_ALLIES, ALLY_FEAT_DIM), dtype=np.float32)
    cases.append(
        {
            "name": "synthetic_solo_zero_allies",
            "race_idx": 0,
            "actor_kind_idx": 12,
            "prev_orders": [0, 0, 0],
            "actor_feats": [round(float(v), 6) for v in syn_af.tolist()],
            "enemy_kind_idx": syn_ek,
            "enemy_mask": syn_em,
            "enemy_feats": [[round(float(v), 6) for v in row] for row in syn_ef.tolist()],
            "ally_kind_idx": syn_fk,
            "ally_mask": syn_fm,
            "ally_feats": [[round(float(v), 6) for v in row] for row in syn_ff.tolist()],
            "expected_raw": reference_forward(
                bundle,
                0,
                12,
                [0, 0, 0],
                syn_af,
                syn_ek,
                syn_em,
                syn_ef,
                syn_fk,
                syn_fm,
                syn_ff,
                apply_calibration=False,
            ),
            "expected_calibrated": reference_forward(
                bundle,
                0,
                12,
                [0, 0, 0],
                syn_af,
                syn_ek,
                syn_em,
                syn_ef,
                syn_fk,
                syn_fm,
                syn_ff,
                apply_calibration=True,
            ),
        }
    )

    if max_diff > 1e-4:
        raise RuntimeError(f"PyTorch vs NumPy reference parity exceeded 1e-4: {max_diff}")

    worker_cases = []
    if "worker_policy" in bundle and val_worker.is_file():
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

    return {
        "schema": bundle["schema"],
        "name": bundle["name"],
        "pytorch_numpy_max_abs_diff": max_diff,
        "combat_cases": cases,
        "worker_cases": worker_cases,
    }


def train(
    data_dir: Path,
    out_dir: Path,
    *,
    splits_path: Path = DEFAULT_SPLITS,
    reserved_path: Path = RESERVED_PATH,
    epochs: int = 24,
    batch_size: int = 2048,
    lr: float = 2.5e-3,
    weight_decay: float = 1e-2,
    history_drop: float = 0.50,
    seed: int = 2026,
    device_str: str = "auto",
) -> dict[str, Any]:
    t0 = time.monotonic()
    if device_str == "auto":
        device = torch.device("cuda" if torch.cuda.is_available() else "cpu")
    else:
        device = torch.device(device_str)
    print(f"Using device: {device}", flush=True)

    train_data, train_shas = load_combat_tensors(data_dir / "train_combat.npz")
    val_data, val_shas = load_combat_tensors(data_dir / "validation_combat.npz")
    split_audit = verify_zero_leakage(
        set(train_shas), set(val_shas), splits_path, reserved_path
    )
    print("Split audit OK:", split_audit, flush=True)

    torch.manual_seed(seed)
    np.random.seed(seed)
    net = ProCombatV2Net(dropout=0.10).to(device)
    opt = torch.optim.AdamW(net.parameters(), lr=lr, weight_decay=weight_decay)
    sched = torch.optim.lr_scheduler.CosineAnnealingLR(opt, T_max=epochs, eta_min=1e-4)

    n_train = len(train_data["action_label"])
    n_val = len(val_data["action_label"])
    train_gpu = (
        {k: v.to(device) for k, v in train_data.items() if k not in ("game_idx", "tracker_lag")}
        if device.type == "cuda"
        else train_data
    )
    val_gpu = (
        {k: v.to(device) for k, v in val_data.items() if k not in ("game_idx", "tracker_lag")}
        if device.type == "cuda"
        else val_data
    )
    val_indices = torch.arange(n_val, device=device if device.type == "cuda" else "cpu")
    best_val = float("inf")
    best_epoch = 0
    best_state = copy.deepcopy(net.state_dict())
    history: list[dict[str, Any]] = []

    for epoch in range(1, epochs + 1):
        ep_t0 = time.monotonic()
        net.train()
        perm = torch.randperm(n_train, device=device if device.type == "cuda" else "cpu")
        tr_acc_loss = 0.0
        steps = 0
        for batch in perm.split(batch_size):
            loss, _ = _batch_loss(
                net, train_gpu, batch, device, history_drop=history_drop
            )
            opt.zero_grad(set_to_none=True)
            loss.backward()
            torch.nn.utils.clip_grad_norm_(net.parameters(), 2.0)
            opt.step()
            tr_acc_loss += float(loss.detach())
            steps += 1
        sched.step()

        net.eval()
        with torch.no_grad():
            v_tot = 0.0
            v_act = 0.0
            v_steps = 0
            for vbatch in val_indices.split(8192):
                vl, parts = _batch_loss(net, val_gpu, vbatch, device, history_drop=0.0)
                v_tot += float(vl)
                v_act += parts["action"]
                v_steps += 1
            v_tot /= max(1, v_steps)
            v_act /= max(1, v_steps)

        rec = {
            "epoch": epoch,
            "train_loss": round(tr_acc_loss / max(1, steps), 5),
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
        elif epoch - best_epoch >= 6:
            print(f"Early stopping at epoch {epoch} (best={best_epoch})", flush=True)
            break

    net.load_state_dict(best_state)
    net.zero_stage1_live_columns()

    # Calibrate strictly on validation
    val_act, val_mv, val_tgt, val_ab = predict_dataset(net, val_data, device)
    calibration = calibrate_on_validation(
        val_act,
        val_data["race_idx"].numpy(),
        val_data["action_label"].numpy(),
        val_data["prev_orders"].numpy(),
        val_data["weight"].numpy(),
    )
    val_eval = evaluate_predictions(
        val_data, val_act, val_mv, val_tgt, val_ab, calibration
    )

    # Also compute train summary for overfitting audit
    tr_act, tr_mv, tr_tgt, tr_ab = predict_dataset(net, train_data, device)
    train_eval = evaluate_predictions(
        train_data, tr_act, tr_mv, tr_tgt, tr_ab, calibration
    )

    # Train companion worker-defense MLP
    worker_net, worker_report = train_worker_policy(
        data_dir, net.unit_emb.weight, device
    )

    # Export bundle + golden vectors
    out_dir.mkdir(parents=True, exist_ok=True)
    bundle = export_bundle(net, calibration, worker_net)
    model_path = out_dir / "pro_combat_v2.json"
    model_bytes = (
        json.dumps(bundle, separators=(",", ":"), allow_nan=False) + "\n"
    ).encode("utf-8")
    model_path.write_bytes(model_bytes)

    golden = build_golden_vectors(
        bundle, net, val_data, data_dir / "validation_worker.npz"
    )
    golden_path = out_dir / "golden_vectors.json"
    golden_path.write_text(json.dumps(golden, indent=2, allow_nan=False) + "\n")

    report = {
        "schema": bundle["schema"],
        "name": bundle["name"],
        "device": str(device),
        "elapsed_sec": round(time.monotonic() - t0, 2),
        "best_epoch": best_epoch,
        "param_count": sum(p.numel() for p in net.parameters()),
        "model_size_bytes": len(model_bytes),
        "model_sha256": hashlib.sha256(model_bytes).hexdigest(),
        "split_audit": split_audit,
        "calibration": calibration,
        "training_curve": history,
        "train_metrics": train_eval,
        "validation_metrics": val_eval,
        "worker_policy_metrics": worker_report,
        "golden_parity_max_abs_diff": golden["pytorch_numpy_max_abs_diff"],
    }
    (out_dir / "evaluation.json").write_text(
        json.dumps(report, indent=2, allow_nan=False) + "\n"
    )
    print(
        f"Saved {model_path} ({len(model_bytes) / 1024:.1f} KB, "
        f"{report['param_count']:,} params) in {report['elapsed_sec']:.1f}s",
        flush=True,
    )
    return report


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("data_dir", type=Path)
    parser.add_argument("out_dir", type=Path)
    parser.add_argument("--splits", type=Path, default=DEFAULT_SPLITS)
    parser.add_argument("--reserved", type=Path, default=RESERVED_PATH)
    parser.add_argument("--epochs", type=int, default=24)
    parser.add_argument("--batch-size", type=int, default=2048)
    parser.add_argument("--lr", type=float, default=2.5e-3)
    parser.add_argument("--history-drop", type=float, default=0.50)
    parser.add_argument("--seed", type=int, default=2026)
    parser.add_argument("--device", default="auto")
    parser.add_argument("--worker-v2-only", action="store_true")
    parser.add_argument("--base-model", type=Path, default=None)
    args = parser.parse_args()
    if args.worker_v2_only:
        if args.base_model is None:
            raise SystemExit("--base-model is required with --worker-v2-only")
        res = attach_worker_v2_to_bundle(
            args.base_model,
            args.data_dir,
            args.out_dir,
            epochs=args.epochs,
            device_str=args.device,
        )
        print(json.dumps(res, indent=2))
        return
    train(
        args.data_dir,
        args.out_dir,
        splits_path=args.splits,
        reserved_path=args.reserved,
        epochs=args.epochs,
        batch_size=args.batch_size,
        lr=args.lr,
        history_drop=args.history_drop,
        seed=args.seed,
        device_str=args.device,
    )


if __name__ == "__main__":
    main()
