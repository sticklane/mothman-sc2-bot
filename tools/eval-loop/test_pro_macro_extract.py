"""Unit tests for tools/eval-loop/pro_macro_extract.py."""

from __future__ import annotations

import gzip
import json
import sys
import tempfile
import unittest
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import pro_macro_extract as PME


def _synthetic_game(sha: str, split_name: str, with_cloak: bool = True) -> dict:
    units = {
        "1": [1, 0, "Nexus", 30.0, 30.0, None, []],
        "2": [2, 0, "CommandCenter", 150.0, 150.0, None, []],
        # Own workers & tech
        "10": [1, 0, "Probe", 32.0, 30.0, None, []],
        "11": [1, 500, "Gateway", 36.0, 30.0, None, []],
        "12": [1, 1800, "Nexus", 42.0, 38.0, None, []],  # expands around 1800
        "13": [1, 2500, "RoboticsFacility", 38.0, 34.0, None, []],
        "14": [1, 3100, "Observer", 40.0, 34.0, None, []],
        "15": [1, 1500, "Stalker", 40.0, 35.0, None, []],
        "16": [1, 1600, "Stalker", 41.0, 35.0, None, []],
        # Enemy units (far away unscouted at first, then scouted at tick 3200)
        "20": [2, 0, "SCV", 148.0, 150.0, None, []],
        "21": [2, 1900, "CommandCenter", 140.0, 145.0, None, []],
        "22": [2, 2200, "Starport", 152.0, 148.0, None, []],
        "23": [2, 2900, "Banshee", 152.0, 148.0, None, []],
    }
    if not with_cloak:
        del units["22"]
        del units["23"]
    # Observer (tag 14) scouts near enemy Starport/Banshee at tick 3600 (NOT before!)
    positions = [
        [2000, 15, 42.0, 36.0],
        [3600, 14, 150.0, 148.0],
        [3600, 23, 152.0, 148.0],
    ]
    return {
        "sha": sha,
        "sides": [[1, "PvT", split_name, 4480], [2, "TvP", split_name, 4480]],
        "units": units,
        "positions": positions,
    }


class TestProMacroExtract(unittest.TestCase):
    def test_feature_schema_fog_of_war_and_split_isolation(self) -> None:
        self.assertEqual(len(PME.MACRO_FEATURE_NAMES), 48)
        self.assertEqual(len(PME.POSTURE_NAMES), 5)
        self.assertEqual(len(PME.INTENT_NAMES), 7)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            sha_tr = "a" * 64
            sha_va = "b" * 64
            sha_te = "c" * 64
            sha_re = "d" * 64

            splits_p = root / "splits.json"
            splits_p.write_text(
                json.dumps({sha_tr: "train", sha_va: "validation", sha_te: "test", sha_re: "train"}),
                encoding="utf-8",
            )
            ec_p = root / "ec.json"
            ec_p.write_text(
                json.dumps({"scenarios": [{"id": "res-1", "origin_match_id": sha_re}]}),
                encoding="utf-8",
            )
            battles_p = root / "battles.json"
            battles_p.write_text(
                json.dumps([{"sha": sha_tr, "side": 1, "result": "win"}]),
                encoding="utf-8",
            )
            orders_p = root / "orders.gz"
            with gzip.open(orders_p, "wt", encoding="utf-8") as fh:
                for sha, sp in ((sha_tr, "train"), (sha_va, "validation"), (sha_te, "test"), (sha_re, "train")):
                    fh.write(json.dumps(_synthetic_game(sha, sp, with_cloak=(sha != sha_va))) + "\n")

            out_npz = root / "macro.npz"
            summary_p = root / "macro_summary.json"
            summary = PME.build_macro_dataset(
                orders_p,
                battles_p,
                splits_p,
                ec_p,
                None,
                out_npz,
                summary_out=summary_p,
                max_aiarena_replays=0,
            )
            # Only train (sha_tr) and validation (sha_va) parsed; test & reserved excluded!
            self.assertEqual(summary["pro_games_parsed"], 2)
            self.assertEqual(summary["pro_train_games"], 1)
            self.assertEqual(summary["pro_val_games"], 1)
            self.assertTrue(summary["finite_check"])

            data = np.load(out_npz)
            X = data["X"]
            y_threats = data["y_threats"]
            y_intent = data["y_intent"]
            done = data["done"]
            next_idx = data["next_idx"]
            split = data["split"]

            self.assertEqual(X.shape[1], 48)
            self.assertGreater(int((split == 0).sum()), 0)
            self.assertGreater(int((split == 1).sum()), 0)
            # Check fog-of-war honesty on train P1 perspective (first episode):
            # At tick 2240 (index 19), enemy Starport/Banshee exist in replay (privileged ROA-Star threat=1),
            # while P1 has NOT scouted yet (seen_cloak_burrow_flag col 31 == 0.0)!
            seen_cloak_col = PME.MACRO_FEATURE_NAMES.index("seen_cloak_burrow_flag")
            self.assertEqual(float(X[19, seen_cloak_col]), 0.0)
            self.assertEqual(float(y_threats[19, 0]), 1.0)  # privileged cloak threat active!
            self.assertEqual(float(y_threats[19, 1]), 1.0)  # privileged air threat active!
            # After Observer scouts at tick 3600 (e.g. index 33 -> tick 3808), seen_cloak becomes 1.0!
            self.assertEqual(float(X[33, seen_cloak_col]), 1.0)
            # Verify EXPAND_ECON (0) and DETECTION_PREP (3) labels appear cleanly
            self.assertIn(0, set(y_intent.tolist()))
            self.assertIn(3, set(y_intent.tolist()))
            # Verify next_idx never crosses episode terminal boundary
            for idx in np.where(done)[0]:
                self.assertEqual(int(next_idx[idx]), int(idx))

    def test_aiarena_split_determinism(self) -> None:
        s1 = PME._aiarena_split_id("QueenBot", False)
        s2 = PME._aiarena_split_id("queenbot ", False)
        self.assertEqual(s1, s2)
        self.assertEqual(PME._aiarena_split_id("AnyBot", True), 1)

    def test_tristate_natural_scouting_signal(self) -> None:
        nat_col = PME.MACRO_FEATURE_NAMES.index("seen_nat_by_3m_flag")

        # Case 1: 1-base opponent, scout arrives at enemy natural zone (25t from opp main) at tick 3800 (> 2:45).
        units_1base = [
            (1, 1, 0, None, "Nexus", 30.0, 30.0, []),
            (2, 2, 0, None, "CommandCenter", 150.0, 150.0, []),
            (10, 1, 0, None, "Probe", 32.0, 30.0, []),
        ]
        # Probe stays at home until tick 3800, then visits (130, 130) (~28.3t from enemy main <= 34.0)
        X1, _, _, _, _, _ = PME._extract_perspective_rows(
            units=units_1base,
            pos_ticks_by_tag={10: [0, 3800]},
            pos_xy_by_tag={10: [(32.0, 30.0), (130.0, 130.0)]},
            econ_by_side={},
            upgrades_by_side={},
            our_side=1,
            matchup="PvT",
            outcome=1.0,
            opp_posture_idx=0,
            is_rush_profile=False,
            end_tick=4480,
        )
        # Before scouting (tick 3696 -> idx 32): unscouted == 0.0
        self.assertEqual(float(X1[32, nat_col]), 0.0)
        # After scouting empty natural zone past 2:45 (tick 3808 -> idx 33): confirmed absent == -1.0
        self.assertEqual(float(X1[33, nat_col]), -1.0)

        # Case 2: 2-base opponent, scout sees ONLY enemy natural (126, 136, dist ~27.8t from main) at tick 3500
        # without ever seeing the enemy main TownHall -> must still flip to +1.0!
        units_2base = [
            (1, 1, 0, None, "Nexus", 30.0, 30.0, []),
            (2, 2, 0, None, "CommandCenter", 150.0, 150.0, []),
            (3, 2, 2200, None, "CommandCenter", 126.0, 136.0, []),
            (10, 1, 0, None, "Probe", 32.0, 30.0, []),
        ]
        X2, _, _, _, _, _ = PME._extract_perspective_rows(
            units=units_2base,
            pos_ticks_by_tag={10: [0, 3500]},
            pos_xy_by_tag={10: [(32.0, 30.0), (124.0, 136.0)]},
            econ_by_side={},
            upgrades_by_side={},
            our_side=1,
            matchup="PvT",
            outcome=1.0,
            opp_posture_idx=1,
            is_rush_profile=False,
            end_tick=4480,
        )
        # Before scouting (tick 3360 -> idx 29): unscouted == 0.0
        self.assertEqual(float(X2[29, nat_col]), 0.0)
        # After scouting natural (tick 3584 -> idx 31): confirmed present == +1.0
        self.assertEqual(float(X2[31, nat_col]), 1.0)
        self.assertEqual(float(X2[-1, nat_col]), 1.0)


if __name__ == "__main__":
    unittest.main()
