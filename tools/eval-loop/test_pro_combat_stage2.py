"""Unit tests for pro_combat_stage2.py (Stage-2 live-state KL-AWR trainer)."""

from __future__ import annotations

import copy
import json
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np
import torch

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from pro_combat_schema import (
    ACTOR_FEAT_DIM,
    ACTOR_LIVE_COLS,
    ALLY_FEAT_DIM,
    ALLY_LIVE_COLS,
    DEFAULT_SPELL_THRESHOLDS,
    ENEMY_FEAT_DIM,
    ENEMY_LIVE_COLS,
    K_ALLIES,
    K_ENEMIES,
    NUM_ABILITIES,
    NUM_ACTIONS,
    PREV_EMB_DIM,
    PREV_HISTORY_LEN,
    RACES,
    UNIT_EMB_DIM,
    UNIT_VOCAB_SIZE,
    WORKER_FEAT_DIM,
    WORKER_V2_FEAT_DIM,
    WORKER_V2_LIVE_COLS,
    load_bundle,
    reference_forward,
    reference_worker_forward,
    reference_worker_v2_forward,
    unit_idx,
    validate_bundle,
)
from pro_combat_stage2 import (
    Stage2Config,
    _dense_micro_shaping,
    align_offline_static_defense_features,
    build_live_dataset,
    discover_duels,
    evaluate_spell_preservation,
    kl_bernoulli_classes,
    kl_categorical,
    live_column_norms,
    load_bundle_into_net,
    load_split_guard,
    parse_traj_jsonl,
    register_live_grad_hooks,
    stage2_live_awr_loss,
    train_stage2,
    train_worker_v2_stage2,
    unlock_live_columns,
    validate_duel_origin,
)
from train_pro_combat_v2 import ProCombatV2Net, WorkerDefenseNet, export_bundle


def _make_splits_and_reserved(tmp: Path) -> tuple[Path, Path, dict[str, str]]:
    shas = {
        "train_a": "a" * 64,
        "train_b": "b" * 64,
        "train_reserved": "c" * 64,
        "val_a": "d" * 64,
        "test_2026": "e" * 64,
    }
    splits = {
        shas["train_a"]: "train",
        shas["train_b"]: "train",
        shas["train_reserved"]: "train",
        shas["val_a"]: "validation",
        shas["test_2026"]: "test",
    }
    reserved = {
        "scenarios": [
            {"id": "res_1", "origin_match_id": shas["train_reserved"]},
            {"id": "res_2", "origin_match_id": shas["test_2026"]},
        ]
    }
    sp = tmp / "splits.json"
    rp = tmp / "reserved.json"
    sp.write_text(json.dumps(splits))
    rp.write_text(json.dumps(reserved))
    return sp, rp, shas


def _combat_row(
    *,
    tick: int = 240,
    front_id: int = 1,
    unit_tag: int = (1 << 32) | 101,
    unit_kind: int = 74,
    race: str = "P",
    chosen_action: int = 1,
    prev_orders: list[int] | None = None,
    hp_frac: float = 0.90,
    energy_frac: float = 0.0,
    weapon_ready: float = 1.0,
    high_ground: float = 0.25,
    enemy_specs: list[tuple[int, int, float, float, float, float]] | None = None,
    target_slot: int = -1,
    target_unit_tag: int = 0,
    ability_idx: int = -1,
    emitted: bool = True,
    x: float = 20.0,
    y: float = 20.0,
    nearest_enemy_dist: float = 4.5,
    move_pred: list[float] | None = None,
) -> dict:
    """Build one Rust-exact CombatLogRecord dictionary."""
    af = [0.0] * ACTOR_FEAT_DIM
    r_i = {"T": 0, "P": 1, "Z": 2}[race]
    af[r_i * 3] = 1.0
    af[9] = min(nearest_enemy_dist / 16.0, 1.0)
    af[28] = 0.25
    af[37] = 1.0
    af[38] = hp_frac
    af[39] = energy_frac
    af[40] = weapon_ready
    af[41] = high_ground

    e_specs = enemy_specs or [
        (48, (1 << 32) | 201, 4.5, 1.0, 0.90, 0.0),
        (48, (1 << 32) | 202, 5.0, 1.0, 0.20, 0.0),
    ]
    e_idx = [0] * K_ENEMIES
    e_mask = [0.0] * K_ENEMIES
    e_feats = [[0.0] * ENEMY_FEAT_DIM for _ in range(K_ENEMIES)]
    e_tags = [0] * K_ENEMIES
    for k, (ekind, etag, edist, in_reach, ehp, esh) in enumerate(e_specs[:K_ENEMIES]):
        e_idx[k] = unit_idx(ekind)
        e_mask[k] = 1.0
        e_tags[k] = etag
        e_feats[k][0] = min(edist / 16.0, 1.0)
        e_feats[k][2] = min(edist / 16.0, 1.0)
        e_feats[k][4] = in_reach
        e_feats[k][13] = 1.0
        e_feats[k][14] = ehp
        e_feats[k][15] = esh

    a_idx = [0] * K_ALLIES
    a_mask = [0.0] * K_ALLIES
    a_feats = [[0.0] * ALLY_FEAT_DIM for _ in range(K_ALLIES)]
    a_idx[0] = unit_idx(unit_kind)
    a_mask[0] = 1.0
    a_feats[0][0] = -0.1
    a_feats[0][2] = 0.15
    a_feats[0][8] = 0.75

    return {
        "kind": "combat",
        "tick": tick,
        "front_id": front_id,
        "unit_tag": unit_tag,
        "unit_kind": unit_kind,
        "race": race,
        "actor_idx": unit_idx(unit_kind),
        "prev_orders": prev_orders or [0, 0, 0],
        "actor_feats": af,
        "enemy_idx": e_idx,
        "enemy_mask": e_mask,
        "enemy_feats": e_feats,
        "enemy_tags": e_tags,
        "ally_idx": a_idx,
        "ally_mask": a_mask,
        "ally_feats": a_feats,
        "chosen_action": chosen_action,
        "action_logits": [0.0] * NUM_ACTIONS,
        "move_pred": move_pred or [1.0, 0.0, 1.2],
        "target_slot": target_slot,
        "target_unit_tag": target_unit_tag,
        "ability_idx": ability_idx,
        "emitted": emitted,
        "hp": hp_frac * 80.0,
        "shield": hp_frac * 80.0,
        "energy": energy_frac * 200.0,
        "cooldown": 0.0 if weapon_ready >= 0.5 else 15.0,
        "x": x,
        "y": y,
        "nearest_enemy_dist": nearest_enemy_dist,
    }


def _write_duel(
    duel_dir: Path,
    *,
    scenario_id: str,
    origin_match_id: str,
    p1_rows: list[dict],
    p2_rows: list[dict],
    deaths: list[dict] | None = None,
    scoring_mode: str = "combat",
    category: str = "kiting-concave",
    arena_extra: dict | None = None,
    fights: list[dict] | None = None,
) -> None:
    duel_dir.mkdir(parents=True, exist_ok=True)
    case_item: dict = {
        "id": scenario_id,
        "origin_match_id": origin_match_id,
        "scoring_mode": scoring_mode,
        "category": category,
    }
    if fights is not None:
        case_item["fights"] = fights
    (duel_dir / "case.json").write_text(
        json.dumps({"schema_version": 3, "scenarios": [case_item]})
    )
    arena_item: dict = {
        "id": scenario_id,
        "origin_match_id": origin_match_id,
        "start_loop": 200,
        "scoring_mode": scoring_mode,
        "category": category,
    }
    if arena_extra:
        arena_item.update(arena_extra)
    (duel_dir / "arena.json").write_text(json.dumps({"scenarios": [arena_item]}))
    (duel_dir / "p1_pro_traj.jsonl").write_text(
        "".join(json.dumps(r) + "\n" for r in p1_rows)
    )
    (duel_dir / "p2_pro_traj.jsonl").write_text(
        "".join(json.dumps(r) + "\n" for r in p2_rows)
    )
    if deaths is not None:
        (duel_dir / "deaths.json").write_text(json.dumps({"deaths": deaths}))


def _write_synthetic_offline_npz(
    out_dir: Path,
    shas: dict[str, str],
) -> None:
    rng = np.random.default_rng(77)
    out_dir.mkdir(parents=True, exist_ok=True)
    for split_name, game_sha, n_rows in (
        ("train", shas["train_a"], 96),
        ("validation", shas["val_a"], 48),
    ):
        race = np.array([i % 3 for i in range(n_rows)], dtype=np.int64)
        ak = np.array(
            [[unit_idx(48), unit_idx(74), unit_idx(110)][r] for r in race],
            dtype=np.int64,
        )
        prev = rng.integers(0, 6, size=(n_rows, PREV_HISTORY_LEN), dtype=np.int64)
        af = np.zeros((n_rows, ACTOR_FEAT_DIM), dtype=np.float32)
        for i, r in enumerate(race):
            af[i, r * 3] = 1.0
            af[i, 9] = float(rng.uniform(0.15, 0.75))
            af[i, 28] = 0.25
        # Strictly offline: live columns [37..42] remain exact 0.0.
        ek = np.zeros((n_rows, K_ENEMIES), dtype=np.int64)
        em = np.zeros((n_rows, K_ENEMIES), dtype=np.float32)
        ef = np.zeros((n_rows, K_ENEMIES, ENEMY_FEAT_DIM), dtype=np.float32)
        ek[:, 0] = unit_idx(48)
        ek[:, 1] = unit_idx(74)
        em[:, :2] = 1.0
        ef[:, 0, :5] = [0.25, 0.0, 0.25, 0.4, 1.0]
        ef[:, 1, :5] = [0.35, 0.1, 0.36, 0.6, 1.0]
        fk = np.zeros((n_rows, K_ALLIES), dtype=np.int64)
        fm = np.zeros((n_rows, K_ALLIES), dtype=np.float32)
        ff = np.zeros((n_rows, K_ALLIES, ALLY_FEAT_DIM), dtype=np.float32)
        fk[:, 0] = ak
        fm[:, 0] = 1.0
        ff[:, 0, :3] = [-0.1, 0.05, 0.12]

        y_act = np.array([i % NUM_ACTIONS for i in range(n_rows)], dtype=np.int64)
        y_mv = np.zeros((n_rows, 3), dtype=np.float32)
        y_mv[:, 0] = 1.0
        y_mv[:, 2] = 1.2
        m_mv = np.isin(y_act, [1, 2, 4, 5, 6, 7, 8, 12]).astype(np.float32)
        y_tgt = np.where(y_act == 3, 0, -1).astype(np.int64)
        y_ab = np.where(y_act == 11, 0, np.where(y_act == 12, 13, np.where(y_act == 13, 9, -1))).astype(
            np.int64
        )
        np.savez_compressed(
            out_dir / f"{split_name}_combat.npz",
            race_idx=race,
            actor_kind_idx=ak,
            prev_orders=prev,
            actor_feats=af,
            enemy_kind_idx=ek,
            enemy_mask=em,
            enemy_feats=ef,
            ally_kind_idx=fk,
            ally_mask=fm,
            ally_feats=ff,
            action_label=y_act,
            move_target=y_mv,
            move_mask=m_mv,
            target_slot=y_tgt,
            ability_label=y_ab,
            weight=np.ones(n_rows, dtype=np.float32),
            game_idx=np.zeros(n_rows, dtype=np.int64),
            tracker_lag=np.full(n_rows, 12, dtype=np.int64),
            game_shas=np.array([game_sha]),
        )
        np.savez_compressed(
            out_dir / f"{split_name}_worker.npz",
            race_idx=np.array([0, 1, 2], dtype=np.int64),
            enemy_kind_idx=np.array([unit_idx(48), unit_idx(74), unit_idx(105)], dtype=np.int64),
            worker_feats=np.zeros((3, WORKER_FEAT_DIM), dtype=np.float32),
            worker_label=np.array([0, 1, 2], dtype=np.int64),
            weight=np.ones(3, dtype=np.float32),
        )


def _make_stage1_bundle(path: Path) -> dict:
    torch.manual_seed(123)
    net = ProCombatV2Net(dropout=0.0)
    wnet = WorkerDefenseNet()
    cal = {r: {"temperature": 1.0, "noop_bias": 0.0, "cast_bias": 0.0} for r in RACES}
    bundle = export_bundle(net, cal, wnet)
    path.write_text(json.dumps(bundle))
    return bundle


class TestProCombatStage2(unittest.TestCase):
    def test_leakage_guard_rejects_validation_test_reserved_and_secondary_origins(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sp, rp, shas = _make_splits_and_reserved(tmp)
            splits = json.loads(sp.read_text())
            reserved = {
                s["origin_match_id"] for s in json.loads(rp.read_text())["scenarios"]
            }

            # Valid train origin passes
            self.assertEqual(
                validate_duel_origin(shas["train_a"], splits, reserved, "ok"),
                shas["train_a"],
            )
            # Validation, test, RESERVED (even in train), missing, unknown all fail
            for bad in (
                shas["val_a"],
                shas["test_2026"],
                shas["train_reserved"],
                "",
                None,
                "f" * 64,
            ):
                with self.assertRaises(ValueError):
                    validate_duel_origin(bad, splits, reserved, "bad")

            # Multi-front duel with train primary but test secondary fight origin must fail
            bad_mf = tmp / "arm" / "mf_bad"
            _write_duel(
                bad_mf,
                scenario_id="mf_bad",
                origin_match_id=shas["train_a"],
                p1_rows=[_combat_row()],
                p2_rows=[_combat_row()],
                fights=[
                    {"source": {"origin_sha": shas["train_b"]}},
                    {"source": {"origin_sha": shas["test_2026"]}},
                ],
            )
            with self.assertRaises(ValueError):
                discover_duels([tmp / "arm"], splits, reserved)

            # case.json vs arena.json origin_match_id mismatch must fail
            mismatch_dir = tmp / "arm_mm" / "mm_1"
            _write_duel(
                mismatch_dir,
                scenario_id="mm_1",
                origin_match_id=shas["train_a"],
                p1_rows=[_combat_row()],
                p2_rows=[_combat_row()],
            )
            arena = json.loads((mismatch_dir / "arena.json").read_text())
            arena["scenarios"][0]["origin_match_id"] = shas["train_b"]
            (mismatch_dir / "arena.json").write_text(json.dumps(arena))
            with self.assertRaises(ValueError):
                discover_duels([tmp / "arm_mm"], splits, reserved)

    def test_jsonl_ingestion_exact_rust_schema_and_worker_skip(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "p1_pro_traj.jsonl"
            r_target = _combat_row(
                chosen_action=3,
                target_slot=1,
                target_unit_tag=(1 << 32) | 202,
                emitted=True,
            )
            r_blink_override = _combat_row(
                chosen_action=12,
                ability_idx=13,
                hp_frac=0.22,
                move_pred=[0.95, 0.05, 1.8],  # forward pre-override pred on wounded Blink
                target_unit_tag=0,
                emitted=True,
            )
            r_worker = {
                "kind": "worker",
                "tick": 244,
                "unit_tag": (1 << 32) | 501,
                "unit_kind": 84,
                "race": "P",
                "enemy_idx": 12,
                "worker_feats": [0.0] * WORKER_FEAT_DIM,
                "chosen_action": 1,
                "worker_logits": [0.0] * 5,
                "emitted": True,
                "hp": 20.0,
                "shield": 20.0,
                "x": 15.0,
                "y": 15.0,
                "nearest_enemy_dist": 4.0,
            }
            p.write_text(
                json.dumps(r_target)
                + "\n"
                + json.dumps(r_worker)
                + "\n"
                + json.dumps(r_blink_override)
                + "\n"
                + '{"truncated_json": \n'
            )
            rows, stats = parse_traj_jsonl(p, side=1)
            self.assertEqual(stats["combat_rows"], 2)
            self.assertEqual(stats["worker_skipped"], 1)
            self.assertEqual(stats["malformed_skipped"], 1)
            self.assertEqual(rows[0]["target_slot"], 1)
            self.assertEqual(rows[0]["target_tag"], (1 << 32) | 202)
            self.assertEqual(rows[0]["race_idx"], 1)
            self.assertIsNone(rows[1]["target_tag"])
            self.assertEqual(rows[1]["ability_idx"], 13)
            # Forward pre-override move_pred on wounded Blink must be masked out.
            self.assertEqual(rows[1]["move_mask"], 0.0)

    def test_per_front_isolation_paired_credit_and_dense_micro_shaping(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sp, rp, shas = _make_splits_and_reserved(tmp)

            # Paired 2-arm multi-front scenario:
            # Front A at (20, 20): Arm 1 WINS trade; Arm 2 LOSES trade.
            # Front B at (100, 100): Arm 1 LOSES trade; Arm 2 WINS trade.
            # Also deliberately use different front_id numbers between arms (10/20 vs 88/99)
            # to verify spatial-centroid front pairing!
            p1_a1 = [
                # Row 0: Front A wounded Stalker retreats and survives -> high credit
                _combat_row(
                    tick=240,
                    front_id=10,
                    unit_tag=(1 << 32) | 1001,
                    hp_frac=0.25,
                    chosen_action=6,
                    x=20.0,
                    y=20.0,
                    emitted=True,
                ),
                # Row 1: Front A DirectTarget on low-HP enemy that dies within 24 loops
                _combat_row(
                    tick=240,
                    front_id=10,
                    unit_tag=(1 << 32) | 1002,
                    hp_frac=0.90,
                    weapon_ready=1.0,
                    chosen_action=3,
                    target_slot=1,
                    target_unit_tag=(1 << 32) | 2002,
                    enemy_specs=[
                        (48, (1 << 32) | 2001, 4.5, 1.0, 0.95, 0.0),
                        (48, (1 << 32) | 2002, 5.0, 1.0, 0.20, 0.0),
                    ],
                    x=21.0,
                    y=20.0,
                    emitted=True,
                ),
                # Row 2: Front A healthy weapon-ready unit cancels shot with Move (penalized)
                _combat_row(
                    tick=244,
                    front_id=10,
                    unit_tag=(1 << 32) | 1002,
                    hp_frac=0.90,
                    weapon_ready=1.0,
                    chosen_action=7,
                    x=21.0,
                    y=20.0,
                    emitted=True,
                ),
                # Row 3: Front B wounded Stalker stays and dies within 36 loops -> low credit
                _combat_row(
                    tick=240,
                    front_id=20,
                    unit_tag=(1 << 32) | 1003,
                    hp_frac=0.25,
                    chosen_action=1,
                    x=100.0,
                    y=100.0,
                    emitted=True,
                ),
                # Row 4: Front A unemitted suppressed Move -> awr_weight == 0.0
                _combat_row(
                    tick=248,
                    front_id=10,
                    unit_tag=(1 << 32) | 1002,
                    chosen_action=4,
                    emitted=False,
                    x=21.0,
                    y=20.0,
                ),
                # Row 5: Front A NoOp (emitted=False is normal for NoOp -> awr_weight > 0)
                _combat_row(
                    tick=252,
                    front_id=10,
                    unit_tag=(1 << 32) | 1002,
                    chosen_action=0,
                    emitted=False,
                    x=21.0,
                    y=20.0,
                ),
            ]
            deaths_a1 = [
                # Front A enemy kills (P1 wins Front A)
                {"tag": 2002, "loop": 252, "owner": 2, "unit_id": 74, "x": 22.0, "y": 20.0, "value": 175.0},
                {"tag": 2003, "loop": 260, "owner": 2, "unit_id": 74, "x": 22.0, "y": 20.0, "value": 175.0},
                # Front B friendly death (P1 loses Front B; tag 1003 dies at 256 <= 240+36)
                {"tag": 1003, "loop": 256, "owner": 1, "unit_id": 74, "x": 100.0, "y": 100.0, "value": 175.0},
            ]
            _write_duel(
                tmp / "arm1" / "mf_scen",
                scenario_id="mf_scen",
                origin_match_id=shas["train_a"],
                p1_rows=p1_a1,
                p2_rows=[],
                deaths=deaths_a1,
            )

            p1_a2 = [
                # Row 6: Front A (labeled front_id=88) loses trade in Arm 2
                _combat_row(
                    tick=240,
                    front_id=88,
                    unit_tag=(1 << 32) | 3001,
                    hp_frac=0.90,
                    weapon_ready=1.0,
                    chosen_action=1,
                    x=20.5,
                    y=20.5,
                    emitted=True,
                ),
                # Row 7: Front B (labeled front_id=99) wins trade in Arm 2
                _combat_row(
                    tick=240,
                    front_id=99,
                    unit_tag=(1 << 32) | 3002,
                    hp_frac=0.90,
                    weapon_ready=1.0,
                    chosen_action=1,
                    x=99.5,
                    y=100.5,
                    emitted=True,
                ),
            ]
            deaths_a2 = [
                {"tag": 3001, "loop": 260, "owner": 1, "unit_id": 74, "x": 20.5, "y": 20.5, "value": 175.0},
                {"tag": 4001, "loop": 260, "owner": 2, "unit_id": 74, "x": 100.0, "y": 100.0, "value": 175.0},
            ]
            _write_duel(
                tmp / "arm2" / "mf_scen",
                scenario_id="mf_scen",
                origin_match_id=shas["train_a"],
                p1_rows=p1_a2,
                p2_rows=[],
                deaths=deaths_a2,
            )

            # Econ mineral-defense scenario: Arm 1 loses 0 workers, Arm 2 loses 3 workers
            _write_duel(
                tmp / "arm1" / "econ_scen",
                scenario_id="econ_scen",
                origin_match_id=shas["train_b"],
                p1_rows=[_combat_row(tick=240, front_id=1, unit_tag=(1 << 32) | 5001, chosen_action=1)],
                p2_rows=[],
                deaths=[],
                scoring_mode="mineral-defense",
                category="runby-defense",
                arena_extra={"workers_lost": 0, "net_econ_score": 1400.0, "pass_net_econ_min": 900.0},
            )
            _write_duel(
                tmp / "arm2" / "econ_scen",
                scenario_id="econ_scen",
                origin_match_id=shas["train_b"],
                p1_rows=[_combat_row(tick=240, front_id=1, unit_tag=(1 << 32) | 5002, chosen_action=1)],
                p2_rows=[],
                deaths=[
                    {"tag": 6001, "loop": 250, "owner": 1, "unit_id": 84, "x": 20.0, "y": 20.0, "value": 50.0, "is_worker": True},
                    {"tag": 6002, "loop": 254, "owner": 1, "unit_id": 84, "x": 20.0, "y": 20.0, "value": 50.0, "is_worker": True},
                    {"tag": 6003, "loop": 258, "owner": 1, "unit_id": 84, "x": 20.0, "y": 20.0, "value": 50.0, "is_worker": True},
                ],
                scoring_mode="mineral-defense",
                category="runby-defense",
                arena_extra={"workers_lost": 3, "net_econ_score": 400.0, "pass_net_econ_min": 900.0},
            )

            tensors, summary = build_live_dataset(
                [tmp / "arm1", tmp / "arm2"], splits_path=sp, reserved_path=rp
            )
            adv = tensors["advantage"].numpy()
            w = tensors["awr_weight"].numpy()

            # Arm order is arm1/econ_scen (row 0), arm1/mf_scen (rows 1..6),
            # arm2/econ_scen (row 7), arm2/mf_scen (rows 8..9).
            # Check paired groups matched cleanly across arms (econ + Front A + Front B = 3).
            self.assertEqual(summary["paired_front_groups"], 3)
            # Econ: 0 workers lost (row 0) > 3 workers lost (row 7)
            self.assertGreater(adv[0], adv[7] + 1.0)
            # Wounded retreat+survive (row 1) > wounded stay+die on losing Front B (row 4)
            self.assertGreater(adv[1], adv[4] + 2.0)
            # Low-HP lethal focus-fire (row 2) > healthy weapon-ready Move cancel (row 3)
            self.assertGreater(adv[2], adv[3] + 1.0)
            # Cross-front isolation in Arm 2: winning Front B (row 9) > losing Front A (row 8)
            self.assertGreater(adv[9], adv[8] + 1.0)
            # Unemitted non-NoOp (row 5) gets awr_weight == 0.0; NoOp (row 6) keeps awr_weight > 0
            self.assertEqual(float(w[5]), 0.0)
            self.assertGreater(float(w[6]), 0.0)

    def test_live_column_unlock_zero_offline_drift_and_nonzero_gradient_flow(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            bundle = _make_stage1_bundle(tmp / "stage1.json")
            net, _, _ = load_bundle_into_net(bundle, dropout=0.0)
            anchor = copy.deepcopy(net).eval()

            # Stage-1 live column norms start at exact 0.0
            self.assertEqual(live_column_norms(net), {
                "actor_live_l2": 0.0,
                "enemy_live_l2": 0.0,
                "ally_live_l2": 0.0,
            })

            norms = unlock_live_columns(net, init_std=0.02, seed=42)
            self.assertGreater(norms["actor_live_l2"], 0.0)
            self.assertGreater(norms["enemy_live_l2"], 0.0)
            self.assertGreater(norms["ally_live_l2"], 0.0)

            # Offline input (live cols == 0) must have EXACT 0.0 drift after unlock!
            af_off = torch.zeros(4, ACTOR_FEAT_DIM)
            af_off[:, 0] = 1.0
            ef_off = torch.zeros(4, K_ENEMIES, ENEMY_FEAT_DIM)
            ef_off[:, 0, 2] = 0.3
            ff_off = torch.zeros(4, K_ALLIES, ALLY_FEAT_DIM)
            ff_off[:, 0, 2] = 0.2
            args_off = (
                torch.tensor([0, 1, 2, 0]),
                torch.tensor([unit_idx(48), unit_idx(74), unit_idx(110), unit_idx(50)]),
                torch.zeros(4, PREV_HISTORY_LEN, dtype=torch.long),
                af_off,
                torch.full((4, K_ENEMIES), unit_idx(48), dtype=torch.long),
                torch.tensor([[1, 1, 0, 0, 0, 0, 0, 0]] * 4, dtype=torch.float32),
                ef_off,
                torch.full((4, K_ALLIES), unit_idx(48), dtype=torch.long),
                torch.tensor([[1, 0, 0, 0, 0, 0, 0, 0]] * 4, dtype=torch.float32),
                ff_off,
            )
            net.eval()
            with torch.no_grad():
                o1 = net(*args_off)[0]
                o0 = anchor(*args_off)[0]
            self.assertLess(float((o1 - o0).abs().max()), 1e-6)

            # Live input must flow non-zero gradients into ALL unlocked live columns!
            af_live = af_off.clone()
            af_live[:, 37:42] = torch.tensor([1.0, 0.25, 0.60, 1.0, 0.50])
            ef_live = ef_off.clone()
            ef_live[:, :2, 13:16] = torch.tensor([[1.0, 0.9, 0.4], [1.0, 0.2, 0.1]])
            ff_live = ff_off.clone()
            ff_live[:, 0, 8] = 0.55
            live_batch = {
                "race_idx": args_off[0],
                "actor_kind_idx": args_off[1],
                "prev_orders": args_off[2],
                "actor_feats": af_live,
                "enemy_kind_idx": args_off[4],
                "enemy_mask": args_off[5],
                "enemy_feats": ef_live,
                "ally_kind_idx": args_off[7],
                "ally_mask": args_off[8],
                "ally_feats": ff_live,
                "action_label": torch.tensor([3, 6, 1, 13]),
                "move_target": torch.tensor([[1.0, 0.0, 1.0]] * 4),
                "move_mask": torch.tensor([0.0, 1.0, 1.0, 0.0]),
                "target_slot": torch.tensor([1, -1, -1, 0]),
                "ability_label": torch.tensor([-1, -1, -1, 9]),
                "awr_weight": torch.tensor([2.5, 3.0, 0.8, 1.5]),
            }
            cfg = Stage2Config()
            net.train()
            loss_awr, kl_live, _ = stage2_live_awr_loss(
                net, anchor, live_batch, torch.arange(4), torch.device("cpu"), cfg
            )
            (loss_awr + 0.25 * kl_live).backward()

            actor_offset = UNIT_EMB_DIM + PREV_HISTORY_LEN * PREV_EMB_DIM
            a_cols = [actor_offset + c for c in ACTOR_LIVE_COLS]
            e_cols = [UNIT_EMB_DIM + c for c in ENEMY_LIVE_COLS]
            f_cols = [UNIT_EMB_DIM + c for c in ALLY_LIVE_COLS]

            g_actor = float(net.fc0.weight.grad[:, a_cols].norm())
            g_enemy = float(net.enemy_fc1.weight.grad[:, e_cols].norm())
            g_ally = float(net.ally_fc1.weight.grad[:, f_cols].norm())
            g_off_before = float(net.fc0.weight.grad[:, 0].norm())
            self.assertGreater(g_actor, 1e-6)
            self.assertGreater(g_enemy, 1e-6)
            self.assertGreater(g_ally, 1e-6)

            # Verify live_lr_mult hook scales ONLY live columns by 4x!
            net.zero_grad()
            hooks = register_live_grad_hooks(net, live_lr_mult=4.0)
            try:
                loss_awr2, kl_live2, _ = stage2_live_awr_loss(
                    net, anchor, live_batch, torch.arange(4), torch.device("cpu"), cfg
                )
                (loss_awr2 + 0.25 * kl_live2).backward()
                self.assertAlmostEqual(
                    float(net.fc0.weight.grad[:, a_cols].norm()) / g_actor, 4.0, places=4
                )
                self.assertAlmostEqual(
                    float(net.fc0.weight.grad[:, 0].norm()), g_off_before, places=5
                )
            finally:
                for h in hooks:
                    h.remove()

    def test_kl_anchor_constraint_and_safe_masked_kl(self) -> None:
        # Masked KL must be finite and exact 0.0 on identical logits or single-enemy rows.
        logits = torch.tensor([[1.0, 2.0, -1e9, -1e9], [0.5, -1e9, -1e9, -1e9]])
        mask = torch.tensor([[1.0, 1.0, 0.0, 0.0], [1.0, 0.0, 0.0, 0.0]])
        kl_zero = kl_categorical(logits, logits, mask=mask)
        self.assertTrue(torch.isfinite(kl_zero))
        self.assertLess(float(kl_zero.abs()), 1e-6)

        # Higher kl_weight must strictly bound policy drift vs frozen anchor.
        with tempfile.TemporaryDirectory() as td:
            bundle = _make_stage1_bundle(Path(td) / "stage1.json")
            base_net, _, _ = load_bundle_into_net(bundle, dropout=0.0)
            anchor = copy.deepcopy(base_net).eval()

            rows = [
                _combat_row(
                    tick=240 + 4 * i,
                    race=["T", "P", "Z"][i % 3],
                    unit_kind=[48, 74, 110][i % 3],
                    hp_frac=0.20,
                    chosen_action=6,
                )
                for i in range(16)
            ]
            batch = {
                "race_idx": torch.tensor([i % 3 for i in range(16)], dtype=torch.long),
                "actor_kind_idx": torch.tensor([r["actor_idx"] for r in rows], dtype=torch.long),
                "prev_orders": torch.tensor([r["prev_orders"] for r in rows], dtype=torch.long),
                "actor_feats": torch.tensor([r["actor_feats"] for r in rows], dtype=torch.float32),
                "enemy_kind_idx": torch.tensor([r["enemy_idx"] for r in rows], dtype=torch.long),
                "enemy_mask": torch.tensor([r["enemy_mask"] for r in rows], dtype=torch.float32),
                "enemy_feats": torch.tensor([r["enemy_feats"] for r in rows], dtype=torch.float32),
                "ally_kind_idx": torch.tensor([r["ally_idx"] for r in rows], dtype=torch.long),
                "ally_mask": torch.tensor([r["ally_mask"] for r in rows], dtype=torch.float32),
                "ally_feats": torch.tensor([r["ally_feats"] for r in rows], dtype=torch.float32),
                "action_label": torch.full((16,), 6, dtype=torch.long),
                "move_target": torch.tensor([[-1.0, 0.0, 1.8]] * 16, dtype=torch.float32),
                "move_mask": torch.ones(16, dtype=torch.float32),
                "target_slot": torch.full((16,), -1, dtype=torch.long),
                "ability_label": torch.full((16,), -1, dtype=torch.long),
                "awr_weight": torch.full((16,), 3.0, dtype=torch.float32),
            }

            kls = {}
            for kl_w in (0.0, 3.0):
                net = copy.deepcopy(base_net)
                unlock_live_columns(net, init_std=0.01, seed=7)
                opt = torch.optim.AdamW(net.parameters(), lr=5e-3)
                cfg = Stage2Config(kl_weight=kl_w)
                for _ in range(15):
                    l_awr, kl_l, _ = stage2_live_awr_loss(
                        net, anchor, batch, torch.arange(16), torch.device("cpu"), cfg
                    )
                    opt.zero_grad()
                    (l_awr + kl_w * kl_l).backward()
                    opt.step()
                net.eval()
                with torch.no_grad():
                    _, kl_final, _ = stage2_live_awr_loss(
                        net, anchor, batch, torch.arange(16), torch.device("cpu"), cfg
                    )
                    kls[kl_w] = float(kl_final)
            self.assertLess(kls[3.0], kls[0.0] * 0.5)

    def test_end_to_end_stage2_export_and_live_golden_parity(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sp, rp, shas = _make_splits_and_reserved(tmp)
            offline_dir = tmp / "offline"
            _write_synthetic_offline_npz(offline_dir, shas)
            base_model = tmp / "stage1.json"
            base_bundle = _make_stage1_bundle(base_model)

            # Build synthetic train-only rollouts across all 3 races with live signals
            p1_rows = []
            p2_rows = []
            for i in range(24):
                race = ["T", "P", "Z"][i % 3]
                uk = [48, 74, 110][i % 3]
                p1_rows.append(
                    _combat_row(
                        tick=220 + 4 * i,
                        unit_tag=(1 << 32) | (700 + i),
                        unit_kind=uk,
                        race=race,
                        hp_frac=0.22 if i % 2 == 0 else 0.90,
                        energy_frac=0.50,
                        weapon_ready=1.0 if i % 2 == 1 else 0.0,
                        high_ground=0.5 if i % 3 == 0 else -0.5,
                        chosen_action=6 if i % 2 == 0 else 3,
                        target_slot=1 if i % 2 == 1 else -1,
                        target_unit_tag=((1 << 32) | 802) if i % 2 == 1 else 0,
                        enemy_specs=[
                            (48, (1 << 32) | 801, 4.0, 1.0, 0.95, 0.0),
                            (74, (1 << 32) | 802, 4.8, 1.0, 0.18, 0.0),
                        ],
                    )
                )
                p2_rows.append(
                    _combat_row(
                        tick=220 + 4 * i,
                        unit_tag=(1 << 32) | (800 + i),
                        unit_kind=uk,
                        race=race,
                        hp_frac=0.80,
                        weapon_ready=1.0,
                        chosen_action=1,
                    )
                )
            _write_duel(
                tmp / "rollouts" / "arm1" / "train_s1",
                scenario_id="train_s1",
                origin_match_id=shas["train_a"],
                p1_rows=p1_rows,
                p2_rows=p2_rows,
                deaths=[
                    {"tag": 802, "loop": 240, "owner": 2, "unit_id": 74, "x": 22.0, "y": 20.0, "value": 175.0}
                ],
            )

            out_dir = tmp / "out_stage2"
            cfg = Stage2Config(
                epochs=3,
                batch_size=16,
                offline_batch_size=32,
                lr=1e-3,
                live_lr_mult=4.0,
                bc_weight=1.0,
                kl_weight=0.5,
                max_val_jsd=0.25,
                max_val_ll_drift_pct=25.0,
            )
            report = train_stage2(
                [tmp / "rollouts" / "arm1"],
                out_dir,
                base_model_path=base_model,
                offline_data_dir=offline_dir,
                splits_path=sp,
                reserved_path=rp,
                config=cfg,
                device_str="cpu",
            )

            # Verify exported bundle schema & unlocked live weights
            bundle = load_bundle(out_dir / "pro_combat_v2.json")
            validate_bundle(bundle)
            net_loaded, _, _ = load_bundle_into_net(bundle, dropout=0.0)
            norms = live_column_norms(net_loaded)
            self.assertGreater(norms["actor_live_l2"], 0.0)
            self.assertGreater(norms["enemy_live_l2"], 0.0)
            self.assertGreater(norms["ally_live_l2"], 0.0)

            # Frozen unit_emb preserves worker_policy bit-identical to Stage-1!
            w_out_base = reference_worker_forward(base_bundle, 12, [0.1] * WORKER_FEAT_DIM)
            w_out_s2 = reference_worker_forward(bundle, 12, [0.1] * WORKER_FEAT_DIM)
            self.assertLess(
                float(np.max(np.abs(np.asarray(w_out_base) - np.asarray(w_out_s2)))),
                1e-6,
            )

            # Verify golden vectors include BOTH offline (live_known=0) and live (live_known=1)
            golden = json.loads((out_dir / "golden_vectors.json").read_text())
            self.assertLess(golden["pytorch_numpy_max_abs_diff"], 1e-4)
            self.assertGreater(golden["live_vs_offline_max_logit_delta"], 1e-5)
            has_offline = any(
                c["actor_feats"][37] == 0.0 for c in golden["combat_cases"]
            )
            has_live = any(
                c["actor_feats"][37] == 1.0 for c in golden["combat_cases"]
            )
            self.assertTrue(has_offline)
            self.assertTrue(has_live)
            self.assertEqual(len(golden["worker_cases"]), 3)

            # Re-verify every single golden vector via pure-NumPy reference_forward
            for case in golden["combat_cases"]:
                out = reference_forward(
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
                    apply_calibration=False,
                )
                diff = float(
                    np.max(
                        np.abs(
                            np.asarray(out["action_logits"])
                            - np.asarray(case["expected_raw"]["action_logits"])
                        )
                    )
                )
                self.assertLess(diff, 1e-5)

            # Verify audit & probe fields in evaluation.json
            ev = json.loads((out_dir / "evaluation.json").read_text())
            self.assertEqual(ev["stage"], 2)
            self.assertEqual(ev["live_dataset_summary"]["leakage_audit"]["test_origins_used"], 0)
            self.assertEqual(ev["live_dataset_summary"]["leakage_audit"]["reserved_origins_used"], 0)
            self.assertIn("wounded_retreat_delta", ev["live_sensitivity_probes"])
            self.assertIn("spell_preservation", ev)
            self.assertIn("live_cast_active13_ratio", ev["spell_preservation"]["live"])
            self.assertIn("Stimpack", ev["spell_preservation"]["validation_spells"])
            self.assertEqual(report["model_sha256"], ev["model_sha256"])

            # Verify Round-2 warm-start preserves existing live weights while anchoring KL to Stage-1!
            warm_dir = tmp / "out_stage2_warm"
            warm_report = train_stage2(
                [tmp / "rollouts" / "arm1"],
                warm_dir,
                init_weights_path=out_dir / "pro_combat_v2.json",
                kl_anchor_path=base_model,
                offline_data_dir=offline_dir,
                splits_path=sp,
                reserved_path=rp,
                config=cfg,
                device_str="cpu",
            )
            self.assertTrue(warm_report["warm_started_live"])
            self.assertEqual(warm_report["init_weights_sha256"], ev["model_sha256"])
            self.assertNotEqual(warm_report["kl_anchor_sha256"], ev["model_sha256"])
            warm_bundle = load_bundle(warm_dir / "pro_combat_v2.json")
            validate_bundle(warm_bundle)
            self.assertLess(warm_report["golden_parity_max_abs_diff"], 1e-4)

    def test_bernoulli_cast_kl_prevents_live_stim_mode_collapse(self) -> None:
        # Verify Bernoulli subset KL is strictly >= 0 and exact 0 at equality.
        lq = torch.tensor([[1.0, 0.2, 0.1, 0.0, -0.5, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.5, 0.2, 0.1]])
        lp_drop = lq.clone()
        lp_drop[:, 11] -= 3.0
        self.assertLess(float(kl_bernoulli_classes(lq, lq, (11, 12, 13)).abs()), 1e-6)
        self.assertGreater(float(kl_bernoulli_classes(lp_drop, lq, (11, 12, 13))), 0.10)

        # Simulate worst-case live Bio rollouts with ZERO CastSelf labels (pure Attack/Move):
        # cast_kl_mult=8.0 must preserve live Bio CastSelf rate far better than cast_kl_mult=0.0.
        with tempfile.TemporaryDirectory() as td:
            bundle = _make_stage1_bundle(Path(td) / "stage1.json")
            base_net, _, _ = load_bundle_into_net(bundle, dropout=0.0)
            # Bias Terran CastSelf up in anchor so anchor has realistic ~15% active CastSelf.
            with torch.no_grad():
                base_net.action_heads[0].bias[11] += 1.2
            anchor = copy.deepcopy(base_net).eval()

            rows = []
            for i in range(16):
                r = _combat_row(
                    tick=240 + 4 * i,
                    race="T",
                    unit_kind=48,
                    hp_frac=0.95,
                    chosen_action=2,  # 0 CastSelf rows in live rollout!
                )
                r["actor_feats"][34] = 1.0  # Stimpack researched
                rows.append(r)

            batch = {
                "race_idx": torch.zeros(16, dtype=torch.long),
                "actor_kind_idx": torch.tensor([r["actor_idx"] for r in rows], dtype=torch.long),
                "prev_orders": torch.tensor([r["prev_orders"] for r in rows], dtype=torch.long),
                "actor_feats": torch.tensor([r["actor_feats"] for r in rows], dtype=torch.float32),
                "enemy_kind_idx": torch.tensor([r["enemy_idx"] for r in rows], dtype=torch.long),
                "enemy_mask": torch.tensor([r["enemy_mask"] for r in rows], dtype=torch.float32),
                "enemy_feats": torch.tensor([r["enemy_feats"] for r in rows], dtype=torch.float32),
                "ally_kind_idx": torch.tensor([r["ally_idx"] for r in rows], dtype=torch.long),
                "ally_mask": torch.tensor([r["ally_mask"] for r in rows], dtype=torch.float32),
                "ally_feats": torch.tensor([r["ally_feats"] for r in rows], dtype=torch.float32),
                "action_label": torch.full((16,), 2, dtype=torch.long),
                "move_target": torch.tensor([[1.0, 0.0, 1.2]] * 16, dtype=torch.float32),
                "move_mask": torch.ones(16, dtype=torch.float32),
                "target_slot": torch.full((16,), -1, dtype=torch.long),
                "ability_label": torch.full((16,), -1, dtype=torch.long),
                "awr_weight": torch.full((16,), 2.0, dtype=torch.float32),
            }

            ratios = {}
            for cast_mult in (0.0, 8.0):
                net = copy.deepcopy(base_net)
                unlock_live_columns(net, init_std=0.01, seed=11)
                opt = torch.optim.AdamW(net.parameters(), lr=4e-3)
                cfg = Stage2Config(kl_weight=0.5, cast_kl_mult=cast_mult, dt_kl_mult=1.5)
                for _ in range(25):
                    l_awr, kl_l, _ = stage2_live_awr_loss(
                        net, anchor, batch, torch.arange(16), torch.device("cpu"), cfg
                    )
                    opt.zero_grad()
                    (l_awr + cfg.kl_weight * kl_l).backward()
                    opt.step()
                sp_rep = evaluate_spell_preservation(
                    net, anchor, batch, torch.device("cpu")
                )["live"]
                ratios[cast_mult] = sp_rep["live_bio_cast_self_active13_ratio"]

            self.assertGreater(ratios[8.0], ratios[0.0] + 0.15)
            self.assertGreater(ratios[8.0], 0.55)

    def test_v25_spell_credit_unused_energy_penalty_and_worker_v2_stage2(self) -> None:
        cfg = Stage2Config()
        # 1. Emitted Fungal cast with enemy death nearby -> positive spell_credit
        rec_cast = {
            "actor_feats": np.zeros(ACTOR_FEAT_DIM, dtype=np.float32),
            "enemy_feats": np.zeros((K_ENEMIES, ENEMY_FEAT_DIM), dtype=np.float32),
            "enemy_mask": [1.0] + [0.0] * (K_ENEMIES - 1),
            "enemy_idx": [unit_idx(48)] + [0] * (K_ENEMIES - 1),
            "chosen_action": 12,
            "ability_idx": 24,
            "emitted": True,
            "tick": 240,
            "tag32": 9001,
            "unit_kind": 111,
            "energy": 100.0,
            "x": 50.0,
            "y": 50.0,
            "nearest_enemy_dist": 6.0,
            "prev_orders": [0, 0, 0],
            "target_slot": -1,
            "target_tag": None,
            "enemy_tags": None,
        }
        rec_cast["actor_feats"][37] = 1.0
        rec_cast["actor_feats"][38] = 0.90
        opp_deaths = {unit_idx(48): [(260, 54.0, 50.0)]}
        _, _, _, sp_cast = _dense_micro_shaping(rec_cast, {}, opp_deaths, cfg)
        self.assertAlmostEqual(sp_cast, cfg.spell_impact_bonus, places=5)

        # 2. 100-energy Infestor moving and dying within 48 loops without casting -> negative penalty
        rec_die = copy.deepcopy(rec_cast)
        rec_die["chosen_action"] = 4
        rec_die["ability_idx"] = -1
        deaths = {9001: {"loop": 268, "owner": 2, "unit_id": 111, "x": 50.0, "y": 50.0, "value": 250.0}}
        _, _, _, sp_die = _dense_micro_shaping(rec_die, deaths, {}, cfg)
        self.assertAlmostEqual(sp_die, -cfg.caster_unused_energy_death_penalty, places=5)

        # 3. End-to-end Stage-2 worker_policy_v2 unlock + live parity + --expand-abilities
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sp, rp, shas = _make_splits_and_reserved(tmp)
            base_model = tmp / "stage1.json"
            bundle = _make_stage1_bundle(base_model)
            # Attach Stage-1 zeroed-live worker_policy_v2
            from train_pro_combat_v2 import WorkerPolicyV2Net, _export_linear

            torch.manual_seed(7)
            w2 = WorkerPolicyV2Net().eval()
            w2.zero_stage1_live_columns()
            bundle["worker_policy_v2"] = {
                "fc1": _export_linear(w2.fc1),
                "fc2": _export_linear(w2.fc2),
                "out": _export_linear(w2.out),
            }
            bundle["spell_thresholds"] = dict(DEFAULT_SPELL_THRESHOLDS)
            base_model.write_text(json.dumps(bundle, separators=(",", ":")))

            # Write synthetic train/val worker_v2 offline npz
            w2_dir = tmp / "w2_data"
            w2_dir.mkdir()
            for fname, n_r in (("train_worker_v2.npz", 40), ("validation_worker_v2.npz", 16)):
                wf = np.zeros((n_r, WORKER_V2_FEAT_DIM), dtype=np.float32)
                wf[:, 1] = 1.0
                wf[:, 3] = 0.2
                np.savez_compressed(
                    w2_dir / fname,
                    race_idx=np.ones(n_r, dtype=np.uint8),
                    enemy_kind_idx=np.full(n_r, unit_idx(104), dtype=np.uint8),
                    worker_v2_feats=wf,
                    worker_v2_label=np.array([i % 7 for i in range(n_r)], dtype=np.uint8),
                    weight=np.ones(n_r, dtype=np.float32),
                    is_mass_wvw=np.ones(n_r, dtype=np.uint8),
                    game_idx=np.zeros(n_r, dtype=np.int32),
                    tick=np.arange(n_r, dtype=np.int32) * 4,
                    game_shas=np.asarray([shas["train_a"]]),
                )

            # Write synthetic duel with kind == "worker_v2" rows
            duel_dir = tmp / "w2_rollouts" / "wr_scen"
            duel_dir.mkdir(parents=True)
            (duel_dir / "case.json").write_text(
                json.dumps({"scenarios": [{"id": "wr_scen", "origin_match_id": shas["train_a"]}]})
            )
            (duel_dir / "arena.json").write_text(
                json.dumps({"start_loop": 200, "results": [{"winner": "P1", "p1_tag": "P1", "p2_tag": "P2"}]})
            )
            w_lines = []
            for i in range(20):
                fv = [0.0] * WORKER_V2_FEAT_DIM
                fv[1] = 1.0
                fv[3] = 0.15
                fv[23] = 1.0
                fv[24] = 0.25 if i % 2 == 0 else 0.90
                fv[26] = 1.0
                fv[28] = 0.30
                w_lines.append(
                    json.dumps(
                        {
                            "kind": "worker_v2",
                            "tick": 210 + 4 * i,
                            "unit_tag": (1 << 32) | (7000 + i),
                            "unit_kind": 84,
                            "race": "P",
                            "enemy_idx": unit_idx(104),
                            "worker_v2_feats": fv,
                            "chosen_action": 1 if i % 2 == 0 else 3,
                            "worker_v2_logits": [0.0] * 7,
                            "emitted": True,
                            "hp": 10.0 if i % 2 == 0 else 40.0,
                            "shield": 0.0,
                            "x": 30.0,
                            "y": 30.0,
                            "nearest_enemy_dist": 1.5,
                        }
                    )
                )
            (duel_dir / "p1_pro_traj.jsonl").write_text("\n".join(w_lines) + "\n")

            w2_net, w2_rep = train_worker_v2_stage2(
                [tmp / "w2_rollouts"],
                bundle,
                w2_dir,
                torch.device("cpu"),
                splits_path=sp,
                reserved_path=rp,
                epochs=4,
            )
            live_norm = sum(
                float(w2_net.fc1.weight[:, UNIT_EMB_DIM + col].norm().item())
                for col in WORKER_V2_LIVE_COLS
            )
            self.assertGreater(live_norm, 0.0)
            self.assertEqual(w2_rep["live_summary"]["rows_total"], 20)

            # Verify --expand-abilities upgrades 28-ability bundle -> NUM_ABILITIES cleanly
            net31, _, _ = load_bundle_into_net(bundle, dropout=0.0, target_num_abilities=NUM_ABILITIES)
            self.assertEqual(net31.ability_head.out_features, NUM_ABILITIES)
            # Check reference_worker_v2_forward parity on Stage-2 unlocked weights
            bundle["worker_policy_v2"] = {
                "fc1": _export_linear(w2_net.fc1),
                "fc2": _export_linear(w2_net.fc2),
                "out": _export_linear(w2_net.out),
            }
            validate_bundle(bundle)
            sample_f = [0.0] * WORKER_V2_FEAT_DIM
            sample_f[1] = 1.0
            sample_f[23] = 1.0
            sample_f[24] = 0.25
            ref_lg = reference_worker_v2_forward(bundle, unit_idx(104), sample_f)
            self.assertEqual(len(ref_lg), 7)

            # Verify refresh_worker_v2_stage2_bundle preserves combat weights bit-for-bit
            # while upgrading worker_policy_v2 and exporting <1e-4 golden vectors.
            from pro_combat_stage2 import refresh_worker_v2_stage2_bundle

            off_dir = tmp / "off_data"
            _write_synthetic_offline_npz(off_dir, shas)
            out_ref = tmp / "refreshed"
            ref_rep = refresh_worker_v2_stage2_bundle(
                base_model,
                w2_dir,
                [tmp / "w2_rollouts"],
                out_ref,
                offline_data_dir=off_dir,
                splits_path=sp,
                reserved_path=rp,
                stage1_epochs=3,
                stage2_epochs=3,
                device_str="cpu",
            )
            self.assertLess(ref_rep["golden_parity_max_abs_diff"], 1e-4)
            reloaded_ref = json.loads((out_ref / "pro_combat_v2.json").read_text())
            self.assertEqual(reloaded_ref["weights"], bundle["weights"])
            self.assertTrue((out_ref / "golden_vectors.json").is_file())
            self.assertTrue((out_ref / "worker_v2_golden_vectors.json").is_file())

    def test_v26_in_range_focus_hp_gated_blink_near_range_and_noop_share(self) -> None:
        cfg = Stage2Config()
        self.assertAlmostEqual(cfg.target_noop_weight_share, 0.35, places=5)

        def _stalker_rec(
            *,
            hp_frac: float = 0.90,
            weapon_ready: float = 1.0,
            chosen_action: int = 3,
            ability_idx: int = -1,
            target_slot: int = -1,
            e0_in_range: float = 1.0,
            e0_hp: float = 0.90,
            e1_in_range: float = 0.0,
            e1_hp: float = 0.20,
            nearest_dist: float = 5.0,
            unit_kind: int = 74,
        ) -> dict:
            af = np.zeros(ACTOR_FEAT_DIM, dtype=np.float32)
            af[4] = 1.0
            af[37] = 1.0
            af[38] = hp_frac
            af[40] = weapon_ready
            ef = np.zeros((K_ENEMIES, ENEMY_FEAT_DIM), dtype=np.float32)
            ef[0, 2] = nearest_dist / 16.0
            ef[0, 4] = e0_in_range
            ef[0, 13] = 1.0
            ef[0, 14] = e0_hp
            ef[1, 2] = (nearest_dist + 3.0) / 16.0
            ef[1, 4] = e1_in_range
            ef[1, 13] = 1.0
            ef[1, 14] = e1_hp
            return {
                "side": 1,
                "tick": 240,
                "unit_tag": (1 << 32) | 8001,
                "tag32": 8001,
                "unit_kind": unit_kind,
                "actor_feats": af,
                "enemy_feats": ef,
                "enemy_mask": [1.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0],
                "enemy_idx": [unit_idx(74), unit_idx(74), 0, 0, 0, 0, 0, 0],
                "chosen_action": chosen_action,
                "ability_idx": ability_idx,
                "emitted": True,
                "x": 50.0,
                "y": 50.0,
                "nearest_enemy_dist": nearest_dist,
                "prev_orders": [0, 0, 0],
                "target_slot": target_slot,
                "target_tag": None,
                "enemy_tags": None,
            }

        # 1. DirectTarget chasing out-of-range low-HP slot 1 while slot 0 IS in range -> penalized!
        _, _, foc_oor, _ = _dense_micro_shaping(
            _stalker_rec(chosen_action=3, target_slot=1, e0_in_range=1.0, e1_in_range=0.0, e1_hp=0.20),
            {},
            {},
            cfg,
        )
        self.assertAlmostEqual(foc_oor, -cfg.focus_out_of_range_penalty, places=5)

        # In-range low-HP DirectTarget -> rewarded!
        _, _, foc_in, _ = _dense_micro_shaping(
            _stalker_rec(chosen_action=3, target_slot=1, e0_in_range=1.0, e1_in_range=1.0, e1_hp=0.20),
            {},
            {},
            cfg,
        )
        self.assertAlmostEqual(foc_in, cfg.focus_intent_bonus, places=5)

        # 2. HP-gated Blink: full-HP non-kill Blink penalized, wounded survival Blink rewarded,
        # offensive kill Blink rewarded, and full-HP AdeptShade (ability_idx=14) STILL rewarded!
        _, _, _, sp_full_blink = _dense_micro_shaping(
            _stalker_rec(hp_frac=0.90, chosen_action=12, ability_idx=13),
            {},
            {},
            cfg,
        )
        self.assertAlmostEqual(sp_full_blink, -cfg.wasted_healthy_blink_penalty, places=5)

        _, _, _, sp_low_blink = _dense_micro_shaping(
            _stalker_rec(hp_frac=0.35, chosen_action=12, ability_idx=13),
            {},
            {},
            cfg,
        )
        self.assertAlmostEqual(sp_low_blink, cfg.spell_impact_bonus, places=5)

        _, _, _, sp_kill_blink = _dense_micro_shaping(
            _stalker_rec(hp_frac=0.90, chosen_action=12, ability_idx=13),
            {},
            {unit_idx(74): [(256, 54.0, 50.0)]},
            cfg,
        )
        self.assertAlmostEqual(sp_kill_blink, cfg.spell_impact_bonus, places=5)

        _, _, _, sp_adept_shade = _dense_micro_shaping(
            _stalker_rec(hp_frac=0.95, chosen_action=12, ability_idx=14, unit_kind=311),
            {},
            {},
            cfg,
        )
        self.assertAlmostEqual(sp_adept_shade, cfg.spell_impact_bonus, places=5)

        # 3. Healthy near-out-of-range (8.5t for 6.0t Stalker, cd=0): close-in rewarded, MoveBack penalized!
        _, w_close, _, _ = _dense_micro_shaping(
            _stalker_rec(hp_frac=0.85, weapon_ready=1.0, chosen_action=1, e0_in_range=0.0, nearest_dist=8.5),
            {},
            {},
            cfg,
        )
        _, w_back, _, _ = _dense_micro_shaping(
            _stalker_rec(hp_frac=0.85, weapon_ready=1.0, chosen_action=6, e0_in_range=0.0, nearest_dist=8.5),
            {},
            {},
            cfg,
        )
        self.assertAlmostEqual(w_close, cfg.near_range_close_bonus, places=5)
        self.assertAlmostEqual(w_back, -cfg.near_range_retreat_penalty, places=5)

        # 4. Healthy on-cooldown (cd>0, hp=0.85, in-range): MoveBackShort (5) rewarded vs MoveBackRetreat (6) penalized!
        _, w_short_cd, _, _ = _dense_micro_shaping(
            _stalker_rec(hp_frac=0.85, weapon_ready=0.0, chosen_action=5, e0_in_range=1.0, nearest_dist=5.0),
            {},
            {},
            cfg,
        )
        _, w_long_cd, _, _ = _dense_micro_shaping(
            _stalker_rec(hp_frac=0.85, weapon_ready=0.0, chosen_action=6, e0_in_range=1.0, nearest_dist=5.0),
            {},
            {},
            cfg,
        )
        self.assertAlmostEqual(w_short_cd, cfg.weapon_cd_kite_bonus, places=5)
        self.assertAlmostEqual(w_long_cd, -cfg.healthy_long_retreat_penalty, places=5)

    def test_v27_reload_remap_disadv_fortified_shaping_aux_target_and_expand_units(self) -> None:
        cfg = Stage2Config()

        # 1. Compact reload remap in parse_traj_jsonl
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "p1_pro_traj.jsonl"
            r_compact = _combat_row(
                unit_kind=74,
                race="P",
                hp_frac=0.80,
                weapon_ready=0.0,
                chosen_action=6,
                move_pred=[-0.98, 0.05, 2.15],
                emitted=True,
            )
            r_outnumbered = _combat_row(
                unit_kind=74,
                race="P",
                hp_frac=0.80,
                weapon_ready=0.0,
                chosen_action=6,
                move_pred=[-0.98, 0.05, 2.15],
                emitted=True,
            )
            r_outnumbered["actor_feats"][18] = -0.55
            r_wounded = _combat_row(
                unit_kind=74,
                race="P",
                hp_frac=0.25,
                weapon_ready=0.0,
                chosen_action=6,
                move_pred=[-0.98, 0.05, 2.15],
                emitted=True,
            )
            r_melee = _combat_row(
                unit_kind=105,
                race="Z",
                hp_frac=0.85,
                weapon_ready=0.0,
                chosen_action=6,
                move_pred=[-0.98, 0.05, 2.15],
                emitted=True,
            )
            p.write_text(
                "".join(json.dumps(r) + "\n" for r in (r_compact, r_outnumbered, r_wounded, r_melee))
            )
            rows, stats = parse_traj_jsonl(p, side=1)
            self.assertEqual(stats["compact_reload_remapped"], 1)
            self.assertEqual(rows[0]["chosen_action"], 5)
            self.assertLessEqual(float(np.expm1(rows[0]["move_target"][2])), 3.01)
            self.assertEqual(rows[1]["chosen_action"], 6)
            self.assertEqual(rows[2]["chosen_action"], 6)
            self.assertEqual(rows[3]["chosen_action"], 6)

            # 1b. Legacy 86-unit PF fallback (idx=5, splash=1, struct=1, val=0.70) -> idx 86,
            # and legacy 86-unit Bunker (idx=5, splash=0, val=0.10) -> val=0.30 + shifted val_adv!
            r_pf_leg = _combat_row(unit_kind=110, race="Z", chosen_action=6)
            r_pf_leg["enemy_idx"][0] = unit_idx(24)
            r_pf_leg["enemy_feats"][0][8] = 1.0
            r_pf_leg["enemy_feats"][0][9] = 1.0
            r_pf_leg["enemy_feats"][0][10] = 0.70
            r_bunk_leg = _combat_row(unit_kind=48, race="T", chosen_action=1)
            r_bunk_leg["actor_feats"][18] = 0.25
            r_bunk_leg["enemy_idx"] = [unit_idx(24)] + [0] * (K_ENEMIES - 1)
            r_bunk_leg["enemy_mask"] = [1.0] + [0.0] * (K_ENEMIES - 1)
            r_bunk_leg["enemy_feats"][0][8] = 0.0
            r_bunk_leg["enemy_feats"][0][9] = 1.0
            r_bunk_leg["enemy_feats"][0][10] = 0.10
            r_bunk_leg["ally_idx"] = [unit_idx(48), unit_idx(48), unit_idx(48)] + [0] * (K_ALLIES - 3)
            r_bunk_leg["ally_mask"] = [1.0, 1.0, 1.0] + [0.0] * (K_ALLIES - 3)
            p_leg = Path(td) / "p1_legacy.jsonl"
            p_leg.write_text(json.dumps(r_pf_leg) + "\n" + json.dumps(r_bunk_leg) + "\n")
            leg_rows, leg_stats = parse_traj_jsonl(p_leg, side=1)
            self.assertEqual(leg_stats["legacy_pf_idx_upgraded"], 1)
            self.assertEqual(leg_stats["legacy_bunker_val_upgraded"], 1)
            self.assertEqual(leg_rows[0]["enemy_idx"][0], unit_idx(130))
            self.assertAlmostEqual(float(leg_rows[1]["enemy_feats"][0, 10]), 0.30, places=5)
            self.assertAlmostEqual(float(leg_rows[1]["actor_feats"][18]), -0.10 / 0.60, places=4)

        # 2. Disadvantage / fortified shaping gate + Protoss healthy-hull near-range close-in
        def _mk_rec(
            *,
            unit_kind: int,
            race_slot: int,
            val_adv: float,
            hp_frac: float = 0.90,
            weapon_ready: float = 1.0,
            chosen_action: int = 1,
            enemy_uid: int = 48,
            e_in_range: float = 1.0,
            nearest_dist: float = 4.5,
            home_dist_norm: float = 0.60,
            tag32: int = 9101,
        ) -> dict:
            af = np.zeros(ACTOR_FEAT_DIM, dtype=np.float32)
            af[race_slot] = 1.0
            af[18] = val_adv
            af[25] = home_dist_norm
            af[37] = 1.0
            af[38] = hp_frac
            af[40] = weapon_ready
            ef = np.zeros((K_ENEMIES, ENEMY_FEAT_DIM), dtype=np.float32)
            ef[0, 2] = nearest_dist / 16.0
            ef[0, 4] = e_in_range
            ef[0, 13] = 1.0
            ef[0, 14] = 0.95
            return {
                "side": 1,
                "tick": 300,
                "unit_tag": (1 << 32) | tag32,
                "tag32": tag32,
                "unit_kind": unit_kind,
                "actor_feats": af,
                "enemy_feats": ef,
                "enemy_mask": [1.0] + [0.0] * (K_ENEMIES - 1),
                "enemy_idx": [unit_idx(enemy_uid)] + [0] * (K_ENEMIES - 1),
                "chosen_action": chosen_action,
                "ability_idx": -1,
                "emitted": True,
                "x": 50.0,
                "y": 50.0,
                "nearest_enemy_dist": nearest_dist,
                "prev_orders": [0, 0, 0],
                "target_slot": -1,
                "target_tag": None,
                "enemy_tags": None,
            }

        # Crushed disadvantage (val_adv=-0.60): diving & dying penalized, retreat+survive rewarded,
        # and offensive weapon_ready bonus completely suppressed!
        deaths = {9101: {"loop": 316, "owner": 1, "unit_id": 110, "x": 50.0, "y": 50.0, "value": 100.0}}
        w_die, weap_die, _, _ = _dense_micro_shaping(
            _mk_rec(unit_kind=110, race_slot=6, val_adv=-0.60, chosen_action=1), deaths, {}, cfg
        )
        self.assertAlmostEqual(w_die, -cfg.crushed_dive_die_penalty, places=5)
        self.assertEqual(weap_die, 0.0)

        w_esc, weap_esc, _, _ = _dense_micro_shaping(
            _mk_rec(unit_kind=110, race_slot=6, val_adv=-0.60, chosen_action=6), {}, {}, cfg
        )
        self.assertAlmostEqual(w_esc, cfg.crushed_retreat_save_bonus, places=5)
        self.assertEqual(weap_esc, 0.0)

        # Home-base mineral-line defense (home_dist_norm=0.10 <= 0.25, no enemy static defense):
        # MUST keep fighting at home instead of fleeing probes/hatchery!
        w_home, weap_home, _, _ = _dense_micro_shaping(
            _mk_rec(unit_kind=74, race_slot=4, val_adv=-0.60, chosen_action=1, home_dist_norm=0.10),
            {},
            {},
            cfg,
        )
        self.assertEqual(w_home, 0.0)
        self.assertAlmostEqual(weap_home, cfg.weapon_ready_fire_bonus, places=5)

        # Moderate disadvantage (-0.25) vs PlanetaryFortress (130) blocks offensive shaping
        _, weap_pf, _, _ = _dense_micro_shaping(
            _mk_rec(unit_kind=110, race_slot=6, val_adv=-0.25, chosen_action=1, enemy_uid=130),
            {},
            {},
            cfg,
        )
        self.assertEqual(weap_pf, 0.0)

        # Ground Zergling vs AA-only MissileTurret (23) at -0.25 is NOT blocked as ground fortification
        _, weap_turret, _, _ = _dense_micro_shaping(
            _mk_rec(unit_kind=105, race_slot=6, val_adv=-0.25, chosen_action=1, enemy_uid=23, nearest_dist=3.0),
            {},
            {},
            cfg,
        )
        self.assertAlmostEqual(weap_turret, cfg.melee_commit_bonus, places=5)

        # Protoss shieldless healthy-hull (0.45) near-range close-in rewarded, Terran Marine at 0.45 not
        _, weap_p_close, _, _ = _dense_micro_shaping(
            _mk_rec(
                unit_kind=74,
                race_slot=4,
                val_adv=0.0,
                hp_frac=0.45,
                chosen_action=1,
                e_in_range=0.0,
                nearest_dist=8.5,
            ),
            {},
            {},
            cfg,
        )
        _, weap_t_close, _, _ = _dense_micro_shaping(
            _mk_rec(
                unit_kind=48,
                race_slot=0,
                val_adv=0.0,
                hp_frac=0.45,
                chosen_action=1,
                e_in_range=0.0,
                nearest_dist=7.5,
            ),
            {},
            {},
            cfg,
        )
        self.assertAlmostEqual(weap_p_close, cfg.near_range_close_bonus, places=5)
        self.assertEqual(weap_t_close, 0.0)

        # 3. align_offline_static_defense_features upgrades Bunker & static-defense counts cleanly
        off_af = torch.zeros(2, ACTOR_FEAT_DIM, dtype=torch.float32)
        off_af[0, 10] = float(np.log1p(3) / 4.0)
        off_af[0, 11] = 0.0
        off_af[0, 18] = 0.25  # 4 Marines (0.20) vs legacy Bunker (0.10) => +0.10 / 0.40 = 0.25
        off_ek = torch.zeros(2, K_ENEMIES, dtype=torch.long)
        off_ek[0, 0] = unit_idx(24)
        off_ek[1, 0] = unit_idx(48)
        off_em = torch.zeros(2, K_ENEMIES, dtype=torch.float32)
        off_em[:, 0] = 1.0
        off_ef = torch.zeros(2, K_ENEMIES, ENEMY_FEAT_DIM, dtype=torch.float32)
        off_ef[0, 0, 10] = 0.10
        off_ef[1, 0, 10] = 0.05
        off_fk = torch.zeros(2, K_ALLIES, dtype=torch.long)
        off_fk[0, :3] = unit_idx(48)
        off_fm = torch.zeros(2, K_ALLIES, dtype=torch.float32)
        off_fm[0, :3] = 1.0
        aligned, al_stats = align_offline_static_defense_features(
            {
                "actor_kind_idx": torch.full((2,), unit_idx(48), dtype=torch.long),
                "actor_feats": off_af,
                "enemy_kind_idx": off_ek,
                "enemy_mask": off_em,
                "enemy_feats": off_ef,
                "ally_kind_idx": off_fk,
                "ally_mask": off_fm,
            }
        )
        self.assertEqual(al_stats["static_defense_rows_aligned"], 1)
        self.assertEqual(al_stats["enemy_bunker_slots_upgraded"], 1)
        self.assertAlmostEqual(float(aligned["enemy_feats"][0, 0, 10]), 0.30, places=5)
        self.assertAlmostEqual(float(aligned["actor_feats"][0, 11]), float(np.log1p(1) / 4.0), places=5)
        self.assertAlmostEqual(float(aligned["actor_feats"][0, 18]), -0.10 / 0.60, places=4)
        # Row 1 (Marine only, no static defense) untouched
        torch.testing.assert_close(aligned["actor_feats"][1], off_af[1])
        torch.testing.assert_close(aligned["enemy_feats"][1], off_ef[1])

        # 4. Auxiliary in-range lowest-EHP target loss fires on out-of-range vs in-range wounded pairs
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sp, rp, shas = _make_splits_and_reserved(tmp)
            offline_dir = tmp / "offline"
            _write_synthetic_offline_npz(offline_dir, shas)

            # Build a legacy 86-unit bundle to test 86 -> 87 --expand-units preservation!
            torch.manual_seed(99)
            net86 = ProCombatV2Net(dropout=0.0, unit_vocab_size=86)
            wnet = WorkerDefenseNet()
            cal = {r: {"temperature": 1.0, "noop_bias": 0.0, "cast_bias": 0.0} for r in RACES}
            b86 = export_bundle(net86, cal, wnet)
            b86_path = tmp / "stage1_86.json"
            b86_path.write_text(json.dumps(b86))
            self.assertEqual(len(b86["unit_ids"]), 86)

            # Live rows include enemy PlanetaryFortress (130 -> idx 86) AND in-range wounded enemy!
            p1_rows = []
            for i in range(16):
                p1_rows.append(
                    _combat_row(
                        tick=220 + 4 * i,
                        unit_tag=(1 << 32) | (900 + i),
                        unit_kind=110 if i % 2 == 0 else 74,
                        race="Z" if i % 2 == 0 else "P",
                        hp_frac=0.85,
                        weapon_ready=1.0,
                        chosen_action=6 if i % 2 == 0 else 3,
                        target_slot=0 if i % 2 == 1 else -1,
                        enemy_specs=[
                            (130 if i % 2 == 0 else 48, (1 << 32) | 950, 4.5, 1.0, 0.35, 0.0),
                            (48, (1 << 32) | 951, 9.5, 0.0, 0.15, 0.0),
                        ],
                    )
                )
            _write_duel(
                tmp / "rollouts" / "arm1" / "pf_scen",
                scenario_id="pf_scen",
                origin_match_id=shas["train_a"],
                p1_rows=p1_rows,
                p2_rows=[],
                deaths=[],
            )

            # Verify aux target loss is strictly positive on an out-of-range vs in-range batch
            net87_probe, _, _ = load_bundle_into_net(b86, dropout=0.0, target_unit_vocab_size=87)
            anc87_probe = copy.deepcopy(net87_probe).eval()
            live_t, _ = build_live_dataset([tmp / "rollouts" / "arm1"], splits_path=sp, reserved_path=rp)
            _, _, parts = stage2_live_awr_loss(
                net87_probe, anc87_probe, live_t, torch.arange(len(p1_rows)), torch.device("cpu"), cfg
            )
            self.assertGreater(parts["awr_tgt_aux"], 0.0)

            # Run full train_stage2 with expand_units=True from legacy 86-unit bundle
            out_dir = tmp / "out_v27"
            cfg_run = Stage2Config(
                epochs=3,
                batch_size=8,
                offline_batch_size=32,
                lr=1e-3,
                expand_units=True,
                max_val_jsd=0.25,
                max_val_ll_drift_pct=25.0,
            )
            rep = train_stage2(
                [tmp / "rollouts" / "arm1"],
                out_dir,
                base_model_path=b86_path,
                offline_data_dir=offline_dir,
                splits_path=sp,
                reserved_path=rp,
                config=cfg_run,
                device_str="cpu",
            )
            b87_out = load_bundle(out_dir / "pro_combat_v2.json")
            validate_bundle(b87_out)
            self.assertEqual(len(b87_out["unit_ids"]), UNIT_VOCAB_SIZE)
            self.assertEqual(b87_out["unit_ids"][86], 130)
            # Legacy unit_emb[0..85] MUST be bit-for-bit identical (zero AdamW drift!)
            self.assertEqual(b87_out["weights"]["unit_emb"][:86], b86["weights"]["unit_emb"])
            self.assertLess(rep["golden_parity_max_abs_diff"], 1e-4)
            self.assertIn("crushed_live_atk_rate", rep["live_sensitivity_probes"])
            self.assertIn("move_back_short_share_cd", rep["live_sensitivity_probes"])
            golden = json.loads((out_dir / "golden_vectors.json").read_text())
            g_names = {c["name"] for c in golden["combat_cases"]}
            self.assertIn("live_synth_terran_vs_bunker_cannon_fortified", g_names)
            self.assertIn("live_synth_zerg_vs_planetary_fortress_outnumbered", g_names)

    def test_discover_duels_rejects_dummy_microdummy_rollouts(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            sp, rp, shas = _make_splits_and_reserved(tmp)
            splits, reserved, _ = load_split_guard(sp, rp)
            duel_dir = tmp / "arm_dummy" / "d1"
            _write_duel(
                duel_dir,
                scenario_id="d1",
                origin_match_id=shas["train_a"],
                p1_rows=[_combat_row(tick=220, unit_tag=(1 << 32) | 1, unit_kind=48, race="T")],
                p2_rows=[],
                deaths=[],
            )
            arena_p = duel_dir / "arena.json"
            doc = json.loads(arena_p.read_bytes())
            doc["scenarios"][0]["opponent_mode"] = "dummy"
            doc["scenarios"][0]["p2_bot"] = "MicroDummy"
            arena_p.write_text(json.dumps(doc))
            with self.assertRaisesRegex(ValueError, "dummy/MicroDummy"):
                discover_duels([tmp / "arm_dummy"], splits, reserved)

            doc["scenarios"][0]["opponent_mode"] = "self"
            doc["scenarios"][0]["p2_bot"] = "Mothman-T"
            arena_p.write_text(json.dumps(doc))
            ok = discover_duels([tmp / "arm_dummy"], splits, reserved)
            self.assertEqual(len(ok), 1)


if __name__ == "__main__":
    unittest.main()
