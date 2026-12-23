import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import performance


class EstimateTest(unittest.TestCase):
    def test_replay_results_keep_rolled_race_upload_and_elo_separate(self):
        from scorecard import ENTRIES, ladder

        with (
            tempfile.TemporaryDirectory() as tmp,
            patch("performance.collect") as collect,
        ):
            root = Path(tmp) / "eval-loop/runtime"
            root.mkdir(parents=True)
            folder = Path(tmp) / "replay-review-current"
            folder.mkdir()
            bot = "Mothman-XC"
            game = {
                "id": 1,
                "name": bot,
                "enemy": "visitor",
                "version": "vc",
                "race": "Z",
                "matchup": "ZvP",
                "time": "2026-12-17T11:00:00-01:00",
                "delta": -5,
                "reason": "PLAYER1WIN",
                "outcome": "LOSS",
                "deaths": ["private"],
                "opp_elo_before": 1000,
            }
            before = game | {
                "id": 2,
                "race": "P",
                "matchup": "PvZ",
                "time": "2026-12-17T11:59:59Z",
                "delta": 4,
                "outcome": "WIN",
            }
            games = [
                game,
                game,
                before,
                game | {"id": 3, "enemy": "Mothman-P"},
                game | {"id": 4, "delta": False},
                game | {"id": 5, "time": "garbage"},
                game | {"id": 6, "race": "T"},
                game | {"id": 7, "reason": "INITIALIZATIONERROR"},
                game | {"id": 8, "name": "Mothman-PC"},
                game | {"id": 9},
                game | {"id": 9, "delta": -2},
                game | {"id": 10, "outcome": "TIE"},
                game | {"id": 11, "time": "2026-12-17T19:00:00Z"},
                game | {"id": 13},
            ]
            report = {
                "updated_at": "2026-12-17T13:00:00Z",
                "since": "2026-12-17T08:00:00Z",
                "listing_regressions": [{"name": bot, "id": 13}],
                "bots": {
                    name: {
                        "elo": 1400,
                        "version": version,
                        "active": True,
                        "uploaded_at": "2026-12-17T12:00:00Z",
                    }
                    for name, version in ENTRIES.items()
                },
                "expected": [[g["id"], g["name"]] for g in games],
            }
            (folder / "coverage.json").write_text(json.dumps(report))
            (folder / "all-events.json").write_text(
                json.dumps(games + [game | {"id": 12}, None])
            )
            collect.return_value = {"games": [], "excluded": {}}
            performance.publish(root)
            result = json.loads((root / "performance.json").read_text())
            self.assertEqual(result["games"], [])
            rows = result["recent"]["games"]
            self.assertEqual(
                [(r["mu"], r["delta"], r["after_upload"]) for r in rows],
                [("PvZ", 4, False), ("ZvP", -5, True)],
            )
            self.assertEqual(
                result["recent"]["excluded"]["Conflicting match copies"], 1
            )
            self.assertEqual(len(result["ladder"]["uploads"]), 12)
            self.assertNotIn("elo", rows[0])
            self.assertNotIn("private", json.dumps(result))
            self.assertTrue((root / "performance.html").is_file())
            self.assertIn("1W / 0D / 1L · -1 net Elo", ladder(root))
            self.assertNotIn("Review all production games", ladder(root))
            reviews = folder / "situations"
            reviews.mkdir()
            (reviews / "index.html").touch()
            (reviews / "1-2.html").touch()
            (reviews / "2-1.html").touch()
            (reviews / "index.json").write_text(json.dumps({"games": [
                {"id": 1, "name": bot, "key": "1-2"},
                {"id": 2, "name": "Mothman-X", "key": "2-1"},
                {"id": 2, "name": bot, "key": "2-2"},
                {"id": 2, "name": bot, "key": "../coverage"},
            ]}))
            performance.publish(root)
            result = json.loads((root / "performance.json").read_text())
            self.assertIn(f'href="{result["review"]}"', ladder(root))
            self.assertTrue((root / result["review"]).samefile(reviews / "index.html"))
            before_row, after_row = result["recent"]["games"]
            self.assertNotIn("review", before_row)
            self.assertTrue((root / after_row["review"]).samefile(reviews / "1-2.html"))
            self.assertNotIn('href="performance.json"', (root / "performance.html").read_text())
            report["updated_at"] = "2026-12-17T14:00:00Z"
            (folder / "coverage.json").write_text(json.dumps(report))
            self.assertNotIn("net Elo", ladder(root))

    def test_matrix_keeps_dated_ladder_separate_from_archived_performance(self):
        with (
            tempfile.TemporaryDirectory() as tmp,
            patch("performance.collect") as collect,
        ):
            # publish looks two levels up for a live replay snapshot.
            # Keep that lookup inside the fixture even under the real arena.
            root = Path(tmp) / "eval-loop" / "runtime"
            collect.return_value = {"games": [{"sha": "missing"}], "excluded": {}}
            (root / "ratings").mkdir(parents=True)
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
    def test_recent_record_uses_reported_changes_and_upload_times(self):
        page = Path(__file__).with_name("performance.html").read_text()
        code = page[page.index("function record(") : page.index("const utc =")]
        subprocess.run(
            [
                "node",
                "-e",
                code
                + """
                const g=(result,delta,after_upload)=>({result,delta,after_upload});
                const sample=[g('win',5,false),g('tie',-1,true),g('loss',-6,true)];
                require('assert').deepStrictEqual(record(sample),{
                  wdl:'1 / 1 / 1',delta:-2,after:2
                });
                """,
            ],
            check=True,
        )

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
