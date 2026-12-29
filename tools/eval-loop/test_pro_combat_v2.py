"""Unit tests for pro-combat-v2 schema, causal extractor, leakage guards, and export parity."""

from __future__ import annotations

import json
import math
import tempfile
import unittest
from pathlib import Path

import numpy as np
import pro_combat_extract as ex
import pro_combat_schema as schema
import torch
import train_pro_combat_v2 as trainer


def _synthetic_stream(*, include_future: bool) -> tuple[list[dict], list[dict]]:
    """Build a minimal valid build-94137 tracker + command stream to test strict causality."""
    tracker = [
        {"_event": "NNet.Replay.Tracker.SPlayerSetupEvent", "_gameloop": 0, "m_userId": 0, "m_playerId": 1},
        {"_event": "NNet.Replay.Tracker.SPlayerSetupEvent", "_gameloop": 0, "m_userId": 1, "m_playerId": 2},
        # Starting town halls
        {
            "_event": "NNet.Replay.Tracker.SUnitBornEvent",
            "_gameloop": 0,
            "m_controlPlayerId": 1,
            "m_unitTagIndex": 1,
            "m_unitTagRecycle": 1,
            "m_unitTypeName": b"CommandCenter",
            "m_x": 10,
            "m_y": 10,
        },
        {
            "_event": "NNet.Replay.Tracker.SUnitBornEvent",
            "_gameloop": 0,
            "m_controlPlayerId": 2,
            "m_unitTagIndex": 2,
            "m_unitTagRecycle": 1,
            "m_unitTypeName": b"Hatchery",
            "m_x": 80,
            "m_y": 80,
        },
        # Player 1 Marine (tag = (10<<18)|1) & Ghost (tag = (11<<18)|1)
        {
            "_event": "NNet.Replay.Tracker.SUnitBornEvent",
            "_gameloop": 10,
            "m_controlPlayerId": 1,
            "m_unitTagIndex": 10,
            "m_unitTagRecycle": 1,
            "m_unitTypeName": b"Marine",
            "m_x": 20,
            "m_y": 20,
        },
        {
            "_event": "NNet.Replay.Tracker.SUnitBornEvent",
            "_gameloop": 10,
            "m_controlPlayerId": 1,
            "m_unitTagIndex": 11,
            "m_unitTagRecycle": 1,
            "m_unitTypeName": b"Ghost",
            "m_x": 21,
            "m_y": 20,
        },
        # Player 2 Roach (tag = (20<<18)|1) & Ravager (tag = (21<<18)|1)
        {
            "_event": "NNet.Replay.Tracker.SUnitBornEvent",
            "_gameloop": 10,
            "m_controlPlayerId": 2,
            "m_unitTagIndex": 20,
            "m_unitTagRecycle": 1,
            "m_unitTypeName": b"Roach",
            "m_x": 25,
            "m_y": 20,
        },
        {
            "_event": "NNet.Replay.Tracker.SUnitBornEvent",
            "_gameloop": 10,
            "m_controlPlayerId": 2,
            "m_unitTagIndex": 21,
            "m_unitTagRecycle": 1,
            "m_unitTypeName": b"Ravager",
            "m_x": 27,
            "m_y": 22,
        },
    ]
    if include_future:
        # Future events strictly after tick 100 that MUST NOT leak into loop 100 features.
        tracker.extend(
            [
                {
                    "_event": "NNet.Replay.Tracker.SUpgradeEvent",
                    "_gameloop": 105,
                    "m_playerId": 1,
                    "m_upgradeTypeName": b"Stimpack",
                },
                {
                    "_event": "NNet.Replay.Tracker.SUnitBornEvent",
                    "_gameloop": 101,
                    "m_controlPlayerId": 2,
                    "m_unitTagIndex": 22,
                    "m_unitTagRecycle": 1,
                    "m_unitTypeName": b"Zergling",
                    "m_x": 21,
                    "m_y": 20,
                },
                {
                    "_event": "NNet.Replay.Tracker.SUnitPositionsEvent",
                    "_gameloop": 240,
                    "m_firstUnitIndex": 10,
                    "m_items": [0, 90, 90, 10, 95, 95],
                },
            ]
        )

    marine_tag = (10 << 18) | 1
    ghost_tag = (11 << 18) | 1
    roach_tag = (20 << 18) | 1
    ravager_tag = (21 << 18) | 1

    # On build 94137 (profile 6 = 93333): Stimpack=(133,0), Snipe=(710,0), Attack=(46,0),
    # Move=(43,0), Hold=(43,2), Stop=(41,0).
    game_events = [
        # Select Marine at loop 90
        {
            "_event": "NNet.Game.SSelectionDeltaEvent",
            "_gameloop": 90,
            "_userid": {"m_userId": 0},
            "m_controlGroupId": 10,
            "m_delta": {"m_removeMask": {"ZeroIndices": []}, "m_addUnitTags": [marine_tag]},
        },
        # DirectTarget Roach at loop 100, with snapshotPoint deliberately offset to (26,20)
        # to prove loop 100 does NOT leak its own target snapshot into its own features!
        {
            "_event": "NNet.Game.SCmdEvent",
            "_gameloop": 100,
            "_userid": {"m_userId": 0},
            "m_cmdFlags": 0,
            "m_abil": {"m_abilLink": 46, "m_abilCmdIndex": 0},
            "m_data": {
                "TargetUnit": {
                    "m_tag": roach_tag,
                    "m_snapshotControlPlayerId": 2,
                    "m_snapshotPoint": {"x": 26 * 4096, "y": 20 * 4096},
                }
            },
        },
        # Stimpack on Marine at loop 110
        {
            "_event": "NNet.Game.SCmdEvent",
            "_gameloop": 110,
            "_userid": {"m_userId": 0},
            "m_cmdFlags": 0,
            "m_abil": {"m_abilLink": 133, "m_abilCmdIndex": 0},
            "m_data": {"None": None},
        },
        # Select Ghost at loop 115, cast Snipe (710, 0) on Ravager at loop 120
        {
            "_event": "NNet.Game.SSelectionDeltaEvent",
            "_gameloop": 115,
            "_userid": {"m_userId": 0},
            "m_controlGroupId": 10,
            "m_delta": {"m_removeMask": {"ZeroIndices": []}, "m_addUnitTags": [ghost_tag]},
        },
        {
            "_event": "NNet.Game.SCmdEvent",
            "_gameloop": 120,
            "_userid": {"m_userId": 0},
            "m_cmdFlags": 0,
            "m_abil": {"m_abilLink": 710, "m_abilCmdIndex": 0},
            "m_data": {
                "TargetUnit": {
                    "m_tag": ravager_tag,
                    "m_snapshotControlPlayerId": 2,
                    "m_snapshotPoint": {"x": 27 * 4096, "y": 22 * 4096},
                }
            },
        },
        # HoldPosition at loop 130, Stop at loop 135
        {
            "_event": "NNet.Game.SCmdEvent",
            "_gameloop": 130,
            "_userid": {"m_userId": 0},
            "m_cmdFlags": 0,
            "m_abil": {"m_abilLink": 43, "m_abilCmdIndex": 2},
            "m_data": {"None": None},
        },
        {
            "_event": "NNet.Game.SCmdEvent",
            "_gameloop": 135,
            "_userid": {"m_userId": 0},
            "m_cmdFlags": 0,
            "m_abil": {"m_abilLink": 41, "m_abilCmdIndex": 0},
            "m_data": {"None": None},
        },
    ]
    return tracker, game_events


class ProCombatV2Tests(unittest.TestCase):
    def test_strict_causality_no_future_leakage(self) -> None:
        t_clean, ev_clean = _synthetic_stream(include_future=False)
        t_future, ev_future = _synthetic_stream(include_future=True)

        rows_clean, _, _ = ex.extract_game_events(t_clean, ev_clean, 94137, 0)
        rows_future, _, _ = ex.extract_game_events(t_future, ev_future, 94137, 0)

        # Row at tick 100 must be identical regardless of future tracker events (> 100)
        r_clean = next(r for r in rows_clean if r[17] == 100)
        r_future = next(r for r in rows_future if r[17] == 100)
        np.testing.assert_array_equal(r_clean[3], r_future[3])
        np.testing.assert_array_equal(r_clean[6], r_future[6])
        np.testing.assert_array_equal(r_clean[9], r_future[9])
        # Verify loop 100 did NOT leak its own TargetUnit snapshotPoint (40, 40):
        # nearest enemy Roach is still at distance 5.0 (25,20 vs 20,20) => 5.0 / 16.0.
        self.assertAlmostEqual(float(r_clean[3][9]), 5.0 / 16.0, places=5)
        # Upgrade Stimpack at loop 105 must NOT be visible at loop 100.
        self.assertEqual(float(r_future[3][34]), 0.0)
        # Upgrade Stimpack at loop 105 IS causally visible at loop 110.
        r_110_future = next(r for r in rows_future if r[17] == 110)
        self.assertEqual(float(r_110_future[3][34]), 1.0)

    def test_ability_and_order_decoding(self) -> None:
        tracker, events = _synthetic_stream(include_future=False)
        rows, _, _ = ex.extract_game_events(tracker, events, 94137, 0)
        by_tick = {r[17]: r for r in rows if r[10] != 0}
        # Tick 100: DirectTarget on slot 0 (Roach is closer than Ravager)
        self.assertEqual(by_tick[100][10], schema.ACTION_TO_IDX["DirectTarget"])
        self.assertEqual(by_tick[100][13], 0)
        # Tick 110: CastSelf Stimpack (ability index 0)
        self.assertEqual(by_tick[110][10], schema.ACTION_TO_IDX["CastSelf"])
        self.assertEqual(by_tick[110][14], 0)
        # Tick 120: CastUnit Snipe (ability index 9) on Ravager
        self.assertEqual(by_tick[120][10], schema.ACTION_TO_IDX["CastUnit"])
        self.assertEqual(by_tick[120][14], 9)
        self.assertGreaterEqual(by_tick[120][13], 0)
        # Tick 130: HoldPosition, Tick 135: Stop
        self.assertEqual(by_tick[130][10], schema.ACTION_TO_IDX["HoldPosition"])
        self.assertEqual(by_tick[135][10], schema.ACTION_TO_IDX["Stop"])

    def test_split_and_reserved_leakage_guards(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            splits_p = root / "splits.json"
            reserved_p = root / "reserved.json"
            splits_p.write_text(
                json.dumps({"a": "train", "b": "train", "c": "validation", "d": "test"})
            )
            reserved_p.write_text(
                json.dumps({"scenarios": [{"origin_match_id": "b"}]})
            )

            audit = trainer.verify_zero_leakage({"a"}, {"c"}, splits_p, reserved_p)
            self.assertEqual(audit["train_games"], 1)
            self.assertEqual(audit["test_games_untouched"], 1)

            with self.assertRaises(ValueError):
                trainer.verify_zero_leakage({"a", "b"}, {"c"}, splits_p, reserved_p)
            with self.assertRaises(ValueError):
                trainer.verify_zero_leakage({"a"}, {"c", "d"}, splits_p, reserved_p)
            with self.assertRaises(ValueError):
                trainer.verify_zero_leakage({"a", "c"}, {"c"}, splits_p, reserved_p)
            with self.assertRaises(ValueError):
                ex.extract_dataset(
                    root / "out",
                    splits_path=splits_p,
                    reserved_path=reserved_p,
                    folds=("test",),
                    allow_test=False,
                )

    def test_schema_roundtrip_parity_and_live_channel_invariance(self) -> None:
        torch.manual_seed(17)
        net = trainer.ProCombatV2Net(dropout=0.0).eval()
        wnet = trainer.WorkerDefenseNet().eval()
        cal = {
            "T": {"temperature": 1.1, "noop_bias": -0.15, "cast_bias": 0.12},
            "P": {"temperature": 0.95, "noop_bias": 0.05, "cast_bias": 0.08},
            "Z": {"temperature": 1.0, "noop_bias": 0.0, "cast_bias": 0.0},
        }
        bundle = trainer.export_bundle(net, cal, wnet)
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "model.json"
            p.write_text(json.dumps(bundle, separators=(",", ":"), allow_nan=False))
            reloaded = schema.load_bundle(p)

        af = np.random.default_rng(7).normal(0, 0.5, schema.ACTOR_FEAT_DIM).astype(np.float32)
        af[list(schema.ACTOR_LIVE_COLS)] = 0.0
        ef = np.random.default_rng(8).normal(0, 0.5, (schema.K_ENEMIES, schema.ENEMY_FEAT_DIM)).astype(np.float32)
        ef[:, list(schema.ENEMY_LIVE_COLS)] = 0.0
        ff = np.random.default_rng(9).normal(0, 0.5, (schema.K_ALLIES, schema.ALLY_FEAT_DIM)).astype(np.float32)
        ff[:, list(schema.ALLY_LIVE_COLS)] = 0.0

        ek = [12, 24, 0, 0, 0, 0, 0, 0]
        em = [1.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
        fk = [12, 0, 0, 0, 0, 0, 0, 0]
        fm = [1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
        prev = [2, 5, 0]

        ref = schema.reference_forward(reloaded, 1, 24, prev, af, ek, em, ef, fk, fm, ff)
        with torch.no_grad():
            t_al, t_mv, t_tg, t_ab = net(
                torch.tensor([1]),
                torch.tensor([24]),
                torch.tensor([prev]),
                torch.from_numpy(af).unsqueeze(0),
                torch.tensor([ek]),
                torch.tensor([em], dtype=torch.float32),
                torch.from_numpy(ef).unsqueeze(0),
                torch.tensor([fk]),
                torch.tensor([fm], dtype=torch.float32),
                torch.from_numpy(ff).unsqueeze(0),
            )
        for key, pt in (
            ("action_logits", t_al[0].numpy()),
            ("move_params", t_mv[0].numpy()),
            ("target_logits", t_tg[0].numpy()),
            ("ability_logits", t_ab[0].numpy()),
        ):
            self.assertLess(float(np.max(np.abs(np.asarray(ref[key]) - pt))), 1e-5)

        # Stage-1 live-channel invariance: non-zero live HP/energy/cooldown/z must cause ZERO change!
        af_live = af.copy()
        af_live[list(schema.ACTOR_LIVE_COLS)] = [1.0, 0.25, 0.9, 1.0, 0.75]
        ef_live = ef.copy()
        ef_live[:, list(schema.ENEMY_LIVE_COLS)] = [1.0, 0.15, 0.5]
        ff_live = ff.copy()
        ff_live[:, list(schema.ALLY_LIVE_COLS)] = 0.33
        ref_live = schema.reference_forward(
            reloaded, 1, 24, prev, af_live, ek, em, ef_live, fk, fm, ff_live
        )
        for key in ref:
            np.testing.assert_allclose(ref[key], ref_live[key], atol=1e-7)

        # Worker policy parity
        wf = np.random.default_rng(10).normal(0, 0.5, schema.WORKER_FEAT_DIM).astype(np.float32)
        w_ref = schema.reference_worker_forward(reloaded, 12, wf)
        with torch.no_grad():
            w_pt = wnet(net.unit_emb(torch.tensor([12])), torch.from_numpy(wf).unsqueeze(0))[0].numpy()
        self.assertLess(float(np.max(np.abs(np.asarray(w_ref) - w_pt))), 1e-5)

    def test_rotation_invariance_and_move_decode(self) -> None:
        for deg in (0.0, 37.0, 142.0, 265.0):
            rad = math.radians(deg)
            ax, ay = 50.0, 60.0
            nx, ny = ax + 8.0 * math.cos(rad), ay + 8.0 * math.sin(rad)
            ux, uy = schema.local_frame(ax, ay, nx, ny)
            # Point 3 tiles directly behind actor
            bx, by = ax - 3.0 * math.cos(rad), ay - 3.0 * math.sin(rad)
            al, ac = schema.project_local(bx, by, ax, ay, ux, uy)
            self.assertAlmostEqual(al, -3.0, places=5)
            self.assertAlmostEqual(ac, 0.0, places=5)
            self.assertEqual(
                schema.classify_move_action(al, ac, 3.0),
                schema.ACTION_TO_IDX["MoveBackShort"],
            )
            wdx, wdy, stride = schema.decode_move_world(-1.0, 0.0, math.log1p(3.0), ux, uy)
            self.assertAlmostEqual(stride, 3.0, places=5)
            self.assertAlmostEqual(ax + wdx, bx, places=5)
            self.assertAlmostEqual(ay + wdy, by, places=5)

    def test_v21_same_type_local_count_spam_dedup_and_legality(self) -> None:
        tracker, events = _synthetic_stream(include_future=False)
        # Add a Medivac (0-weapon) and Sieged Tank (immobile) + spam clicks within <=10 loops
        medivac_tag = (12 << 18) | 1
        sieged_tag = (13 << 18) | 1
        marine_tag = (10 << 18) | 1
        tracker.extend(
            [
                {
                    "_event": "NNet.Replay.Tracker.SUnitBornEvent",
                    "_gameloop": 10,
                    "m_controlPlayerId": 1,
                    "m_unitTagIndex": 12,
                    "m_unitTagRecycle": 1,
                    "m_unitTypeName": b"Medivac",
                    "m_x": 20,
                    "m_y": 21,
                },
                {
                    "_event": "NNet.Replay.Tracker.SUnitBornEvent",
                    "_gameloop": 10,
                    "m_controlPlayerId": 1,
                    "m_unitTagIndex": 13,
                    "m_unitTagRecycle": 1,
                    "m_unitTypeName": b"SiegeTankSieged",
                    "m_x": 19,
                    "m_y": 20,
                },
            ]
        )
        # At loop 140 select Marine+Medivac+SiegedTank and issue AttackPoint ->
        # Marine gets AttackPointNear, Medivac remaps to MoveForward, SiegedTank dropped!
        # Then repeat identical AttackPoint at loop 144 (dt=4 <= 10) -> deduped to NoOp!
        events.extend(
            [
                {
                    "_event": "NNet.Game.SSelectionDeltaEvent",
                    "_gameloop": 138,
                    "_userid": {"m_userId": 0},
                    "m_controlGroupId": 10,
                    "m_delta": {
                        "m_removeMask": {"ZeroIndices": []},
                        "m_addUnitTags": [marine_tag, medivac_tag, sieged_tag],
                    },
                },
                {
                    "_event": "NNet.Game.SCmdEvent",
                    "_gameloop": 140,
                    "_userid": {"m_userId": 0},
                    "m_cmdFlags": 0,
                    "m_abil": {"m_abilLink": 46, "m_abilCmdIndex": 0},
                    "m_data": {"TargetPoint": {"x": 25 * 4096, "y": 20 * 4096}},
                },
                {
                    "_event": "NNet.Game.SCmdEvent",
                    "_gameloop": 144,
                    "_userid": {"m_userId": 0},
                    "m_cmdFlags": 0,
                    "m_abil": {"m_abilLink": 46, "m_abilCmdIndex": 0},
                    "m_data": {"TargetPoint": {"x": 25 * 4096, "y": 20 * 4096}},
                },
            ]
        )
        rows, _, stats = ex.extract_game_events(tracker, events, 94137, 0)
        at_140 = [r for r in rows if r[17] == 140]
        # Marine (idx of 48) -> AttackPointNear; Medivac (idx of 54) -> MoveForward; SiegedTank dropped
        by_kind = {r[1]: r[10] for r in at_140}
        self.assertEqual(by_kind[schema.unit_idx(48)], schema.ACTION_TO_IDX["AttackPointNear"])
        self.assertEqual(by_kind[schema.unit_idx(54)], schema.ACTION_TO_IDX["MoveForward"])
        self.assertNotIn(schema.unit_idx(32), by_kind)
        # Same-type local count for solo Marine is 1/20 = 0.05 (NOT 3/20!)
        marine_140 = next(r for r in at_140 if r[1] == schema.unit_idx(48))
        self.assertAlmostEqual(float(marine_140[3][28]), 1.0 / 20.0, places=5)
        # Loop 144 repeat click (dt=4 <= 10) must be deduped into NoOp!
        at_144 = [r for r in rows if r[17] == 144]
        self.assertTrue(all(r[10] == 0 for r in at_144))
        self.assertGreater(stats.get("deduped_spam", 0.0), 0.0)

    def test_v25_spell_thresholds_extended_abilities_and_worker_v2_contract(self) -> None:
        # 1. Verify extended 31 abilities & calibrated spell thresholds
        self.assertEqual(schema.LEGACY_NUM_ABILITIES, 28)
        self.assertEqual(schema.V2_NUM_ABILITIES, 31)
        self.assertGreaterEqual(schema.NUM_ABILITIES, 31)
        self.assertEqual(schema.ABILITIES[28].base75689_api_id, 2146)
        self.assertEqual(schema.ABILITIES[29].base75689_api_id, 249)
        self.assertEqual(schema.ABILITIES[30].base75689_api_id, 316)
        for ab in schema.ABILITIES:
            self.assertIn(str(ab.base75689_api_id), schema.DEFAULT_SPELL_THRESHOLDS)

        # 2. Verify legacy 28-ability AND 31-ability bundles both validate cleanly,
        # and worker_policy_v2 Stage-1 live slots [23..29] have exact zero drift + <1e-5 parity.
        torch.manual_seed(29)
        net28 = trainer.ProCombatV2Net(dropout=0.0, num_abilities=28).eval()
        net31 = trainer.ProCombatV2Net(dropout=0.0, num_abilities=31).eval()
        w2net = trainer.WorkerPolicyV2Net().eval()
        w2net.zero_stage1_live_columns()
        cal = {r: {"temperature": 1.0, "noop_bias": 0.0, "cast_bias": 0.0} for r in schema.RACES}
        b28 = trainer.export_bundle(net28, cal, worker_v2_net=w2net)
        b28["spell_thresholds"] = dict(schema.DEFAULT_SPELL_THRESHOLDS)
        b31 = trainer.export_bundle(net31, cal, worker_v2_net=w2net)
        b31["spell_thresholds"] = dict(schema.DEFAULT_SPELL_THRESHOLDS)
        schema.validate_bundle(b28)
        schema.validate_bundle(b31)
        self.assertEqual(len(b28["abilities"]), 28)
        self.assertEqual(len(b31["abilities"]), 31)

        wf_off = np.random.default_rng(11).normal(0, 0.4, schema.WORKER_V2_FEAT_DIM).astype(np.float32)
        wf_off[list(schema.WORKER_V2_LIVE_COLS)] = 0.0
        wf_live = wf_off.copy()
        wf_live[list(schema.WORKER_V2_LIVE_COLS)] = [1.0, 0.25, 0.5, 1.0, 0.67, 0.30, 0.40]
        ref_off = schema.reference_worker_v2_forward(b31, 12, wf_off)
        ref_live = schema.reference_worker_v2_forward(b31, 12, wf_live)
        np.testing.assert_allclose(ref_off, ref_live, atol=1e-6)
        with torch.no_grad():
            pt_out = w2net(
                net31.unit_emb.weight[12:13], torch.from_numpy(wf_off).unsqueeze(0)
            )[0].numpy()
        self.assertLess(float(np.max(np.abs(np.asarray(ref_off) - pt_out))), 1e-5)

        # 3. Verify single-scout-in-enemy-mineral-line filter rejects lone scout far from home,
        # while accepting mass worker-rush defender/attacker rows.
        scout = ex.UnitState(1, 1, 84, 120.0, 120.0, 100, 100, None, False)
        enemy_line = [
            ex.UnitState(10 + i, 2, 104, 121.0 + 0.5 * i, 120.0, 100, 100, None, False)
            for i in range(6)
        ]
        # Lone scout far from home (home at 20,20 -> dist ~141t >= 16t, ally_w=0 <= 1, enemy_w=6 >= 4)
        self.assertIsNone(
            ex.build_worker_v2_features(
                scout, 1, [scout], enemy_line, [(20.0, 20.0)], [(122.0, 120.0)], None, [(124.0, 120.0)], 0
            )
        )
        # Mass worker rush attacker (ally_w=5 >= 3, enemy_w=6 >= 3) MUST be accepted & flagged is_mass_wvw=True!
        rush_allies = [scout] + [
            ex.UnitState(2 + i, 1, 84, 119.0, 119.0 + 0.5 * i, 100, 100, None, False)
            for i in range(5)
        ]
        res = ex.build_worker_v2_features(
            scout, 1, rush_allies, enemy_line, [(20.0, 20.0)], [(122.0, 120.0)], None, [(124.0, 120.0)], 4
        )
        self.assertIsNotNone(res)
        ne_idx, vec30, is_wvw, _ = res
        self.assertEqual(ne_idx, schema.unit_idx(104))
        self.assertEqual(vec30.shape, (schema.WORKER_V2_FEAT_DIM,))
        self.assertTrue(is_wvw)
        self.assertTrue(np.all(vec30[list(schema.WORKER_V2_LIVE_COLS)] == 0.0))

    def test_worker_v2_race_swap_augmentation_symmetry_and_repair_guard(self) -> None:
        torch.manual_seed(123)
        n = 600
        bx = torch.zeros((n, schema.WORKER_V2_FEAT_DIM), dtype=torch.float32)
        bx[:, 1] = 1.0  # all start as Protoss Probe
        bx[:, 8] = 1.0  # nearest enemy is a worker
        bx[:, 23] = 1.0  # live_known
        bx[:, 24] = 0.80  # self_hp_frac
        bx[:, 25] = 0.60  # Probe shield_frac
        be = torch.full((n,), schema.unit_idx(84), dtype=torch.int64)
        by = torch.full((n,), schema.WORKER_V2_ACTION_TO_IDX["FocusLowHpWorker"], dtype=torch.int64)
        is_wvw = torch.ones(n, dtype=torch.bool)

        # Row 0: SCV RepairOrSupport -> must NEVER be swapped
        bx[0, 0:3] = torch.tensor([1.0, 0.0, 0.0])
        bx[0, 25] = 0.0
        by[0] = schema.WORKER_V2_ACTION_TO_IDX["RepairOrSupport"]
        # Row 1: SCV near damaged structure (slot 29 >= 0.05) -> must NEVER be swapped
        bx[1, 0:3] = torch.tensor([1.0, 0.0, 0.0])
        bx[1, 25] = 0.0
        bx[1, 29] = 0.35
        # Row 2: non-wvw home mineral row -> must NEVER be swapped
        is_wvw[2] = False

        ax, ae = trainer.augment_worker_v2_race_swap(bx, be, by, is_wvw, prob=1.0)
        # Protected rows remain untouched
        self.assertEqual(int(ax[0, 0:3].argmax().item()), 0)
        self.assertEqual(int(ax[1, 0:3].argmax().item()), 0)
        self.assertEqual(int(ax[2, 0:3].argmax().item()), 1)
        self.assertEqual(int(ae[0].item()), schema.unit_idx(84))
        # Eligible rows span all 3 actor races and all 3 enemy worker kinds roughly uniformly
        elig_races = ax[3:, 0:3].argmax(dim=1)
        for r_i in (0, 1, 2):
            cnt = int((elig_races == r_i).sum().item())
            self.assertGreater(cnt, 140)
            self.assertLess(cnt, 260)
        for uid in (45, 84, 104):
            cnt = int((ae[3:] == schema.unit_idx(uid)).sum().item())
            self.assertGreater(cnt, 140)
            self.assertLess(cnt, 260)
        # Non-Probe swapped live rows must have shield_frac [25] == 0.0; Probes keep > 0
        non_probe = elig_races != 1
        self.assertTrue(bool((ax[3:][non_probe, 25] == 0.0).all().item()))
        self.assertTrue(bool((ax[3:][~non_probe, 25] > 0.0).all().item()))

    def test_v27_planetary_fortress_bunker_and_static_defense_combat_counts(self) -> None:
        # 1. Verify v2.7 schema additions and backward compatibility
        self.assertEqual(schema.LEGACY_UNIT_VOCAB_SIZE, 86)
        self.assertEqual(schema.V2_UNIT_VOCAB_SIZE, 87)
        self.assertGreaterEqual(schema.UNIT_VOCAB_SIZE, 87)
        self.assertEqual(schema.unit_idx(130), 86)
        self.assertEqual(schema.NAME_TO_UNIT_ID["planetaryfortress"], 130)
        pf = schema.unit_spec(130)
        self.assertEqual(pf.ground_range, 6.0)
        self.assertEqual(pf.air_range, 0.0)
        self.assertAlmostEqual(pf.value_k, 0.70, places=5)
        self.assertTrue(pf.is_caster_or_splash)
        self.assertTrue(pf.is_structure)
        self.assertAlmostEqual(schema.unit_spec(24).value_k, 0.30, places=5)
        self.assertEqual(schema.ARMED_STATIC_DEFENSE_IDS, frozenset({23, 24, 31, 66, 98, 99, 130}))
        self.assertNotIn(1910, schema.ARMED_STATIC_DEFENSE_IDS)

        # 2. Both legacy 86-unit and v2.7 87-unit bundles validate and run reference_forward
        torch.manual_seed(31)
        cal = {r: {"temperature": 1.0, "noop_bias": 0.0, "cast_bias": 0.0} for r in schema.RACES}
        b86 = trainer.export_bundle(trainer.ProCombatV2Net(dropout=0.0, unit_vocab_size=86).eval(), cal)
        b87 = trainer.export_bundle(trainer.ProCombatV2Net(dropout=0.0, unit_vocab_size=87).eval(), cal)
        schema.validate_bundle(b86)
        schema.validate_bundle(b87)
        self.assertEqual(len(b86["unit_ids"]), 86)
        self.assertEqual(len(b87["unit_ids"]), 87)
        self.assertEqual(b87["unit_ids"][86], 130)

        af = np.zeros(schema.ACTOR_FEAT_DIM, dtype=np.float32)
        ef = np.zeros((schema.K_ENEMIES, schema.ENEMY_FEAT_DIM), dtype=np.float32)
        ff = np.zeros((schema.K_ALLIES, schema.ALLY_FEAT_DIM), dtype=np.float32)
        ek = [86, 0, 0, 0, 0, 0, 0, 0]
        em = [1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
        fk = [0] * schema.K_ALLIES
        fm = [0.0] * schema.K_ALLIES
        out87 = schema.reference_forward(b87, 2, schema.unit_idx(110), [0, 0, 0], af, ek, em, ef, fk, fm, ff)
        self.assertEqual(len(out87["action_logits"]), schema.NUM_ACTIONS)

        # 3. Armed static defenses count in ally_combat & enemy_combat, while unarmed ShieldBattery does not
        actor = ex.UnitState(1, 2, 110, 20.0, 20.0, 100, 100, None, False)
        ally_spine = ex.UnitState(2, 2, 98, 18.0, 20.0, 100, 100, None, False)
        enemy_pf = ex.UnitState(10, 1, 130, 25.0, 20.0, 100, 100, None, False)
        enemy_bunk = ex.UnitState(11, 1, 24, 26.0, 20.0, 100, 100, None, False)
        enemy_bat = ex.UnitState(12, 1, 1910, 27.0, 20.0, 100, 100, None, False)
        feat = ex.build_combat_features(
            actor,
            "ZvT",
            "Z",
            [actor, ally_spine],
            [enemy_pf, enemy_bunk, enemy_bat],
            [(10.0, 10.0)],
            (80.0, 80.0),
            1,
            [0, 0, 0],
            4,
            set(),
            None,
        )
        self.assertIsNotNone(feat)
        actor_feats, e_kind, _, e_feats, _, _, _, _, _ = feat
        # ally_combat == 1 (ally SpineCrawler), enemy_combat == 2 (PF + Bunker; ShieldBattery excluded)
        self.assertAlmostEqual(float(actor_feats[10]), math.log1p(1) / 4.0, places=5)
        self.assertAlmostEqual(float(actor_feats[11]), math.log1p(2) / 4.0, places=5)
        # count_adv = (1 + 1 - 2) / (1 + 1 + 2) = 0.0
        self.assertAlmostEqual(float(actor_feats[17]), 0.0, places=4)
        self.assertEqual(int(e_kind[0]), 86)
        self.assertAlmostEqual(float(e_feats[0, 10]), 0.70, places=5)
        self.assertAlmostEqual(float(e_feats[1, 10]), 0.30, places=5)


if __name__ == "__main__":
    unittest.main()
