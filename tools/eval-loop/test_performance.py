import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import performance


class EstimateTest(unittest.TestCase):
    def test_matrix_keeps_dated_ladder_separate_from_archived_performance(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch("performance.collect") as collect,
        ):
            root = Path(tmp)
            collect.return_value = {"games": [{"sha": "missing"}], "excluded": {}}
            (root / "ratings").mkdir()
            report = {
                "at": "2026-12-14T05:59:04Z",
                "run_id": 33,
                "bots": [
                    {"name": "Mothman-PC", "active": True, "elo": 1368},
                    {"name": "Mothman-R", "active": False, "elo": 1600},
                ],
            }
            (root / "ratings" / "33.json").write_text(json.dumps(report))
            performance.publish(root)
            result = json.loads((root / "performance.json").read_text())
            self.assertEqual(
                result["ladder"], {"at": report["at"], "ratings": {"Mothman-PC": 1368}}
            )
            self.assertEqual(result["games"], [{"sha": ""}])

    def test_only_external_game_results_with_pregame_elo(self):
        meta = {
            "our_bot_name": "Mothman-XC",
            "opp_bot_name": "visitor",
            "opp_elo_before": 1310,
            "opp_elo_change": -3,
            "opp_resultant_elo": 1307,
            "result": "win",
            "result_cause": "game_rules",
        }
        self.assertIsNone(performance.rejection(meta))
        for change in (
            {"result_cause": "crash"},
            {"opp_elo_before": 0},
            {"opp_bot_name": "Mothman-T"},
            {"opp_elo_change": 3},
            {"both_ours": True},
        ):
            self.assertTrue(performance.rejection(meta | change))

    def test_repeated_download_and_rolled_race(self):
        meta = {
            "our_bot_name": "Mothman-XC",
            "opp_bot_name": "visitor",
            "opp_elo_before": 1310,
            "match_id": 1,
            "result": "tie",
            "result_cause": "game_rules",
            "created": "2026-12-01",
            "our_participant_number": 2,
            "match_log_url": "private",
        }
        sides = [
            {
                "participant": "visitor",
                "player_id": 1,
                "matchup": "PvZ",
                "archetype": "two-base-timing",
            },
            {
                "participant": "Mothman-XC",
                "player_id": 2,
                "matchup": "ZvP",
                "archetype": "macro-3base",
            },
        ]
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch("performance.classify", return_value=sides),
        ):
            root = Path(tmp)
            for i in (1, 2):
                folder = root / f"prod_aiarena/run_{i}/aiarena-replays"
                folder.mkdir(parents=True)
                (folder / "1_meta.json").write_text(json.dumps(meta))
                (folder / "1_game.SC2Replay").write_bytes(b"example")
            data = performance.collect(root)
            (row,) = data["games"]
            self.assertEqual(
                (row["mu"], row["theirs"], row["ours"]),
                ("ZvP", "two-base-timing", "macro-3base"),
            )
            self.assertNotIn("private", json.dumps(data))
            (folder / "1_meta.json").write_text(json.dumps(meta | {"result": "win"}))
            self.assertFalse(performance.collect(root)["games"])

    @unittest.skipUnless(shutil.which("node"), "needs Node")
    def test_estimator(self):
        page = Path(__file__).with_name("performance.html").read_text()
        code = page[page.index("const fmt") : page.index("function scope")]
        code = (
            code[code.index("const fmt") : code.index("const names")]
            + code[code.index("function estimate") :]
        )
        subprocess.run(
            [
                "node",
                "-e",
                code
                + """
         const assert=require('assert'), g=(result,elo=1500)=>({result,elo});
         assert.equal(estimate([g('win'),g('loss')]).elo,1500);
         assert.equal(estimate([g('tie')]).elo,1500);
         assert.equal(estimate([g('win')]).elo,1691);
         assert.equal(estimate([g('loss')]).elo,1309);
         assert.equal(estimate([g('loss',1700),g('win',1300)]).elo,1500);
         assert.equal(estimate([]),null);
         """,
            ],
            check=True,
        )
