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


if __name__ == "__main__":
    unittest.main()
