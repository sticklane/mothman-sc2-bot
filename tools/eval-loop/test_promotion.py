import json
import tempfile
import unittest
from pathlib import Path

from loop import compare
from promotion import RACES, evaluate


def write(path, doc):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(doc))


class PromotionTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.c = "candidate-exact"
        self.b = "baseline-exact"

    def run_batch(self, name="run", lane="external", n=24, edit=None, status=0):
        path = self.root / "runs" / name
        job = {"path": str(path), "lane": lane, "candidate": self.c, "baseline": self.b}
        write(path / "job.json", job)
        with (self.root / "events.jsonl").open("a") as stream:
            print(
                json.dumps(dict(job, event="completed", exit_code=status)), file=stream
            )
        plan = {
            "matches": [
                {
                    "bot": "Mothman-" + RACES[i % 3][0] + "2",
                    "opponent": "guest",
                    "map": "field",
                    "random_seed": i + 1,
                    "p1_mode": "source",
                }
                for i in range(n)
            ]
        }
        write(path / "fixtures.json", plan)
        docs = []
        for arm, rev in (("baseline", self.b), ("candidate", self.c)):
            worker = {
                "snapshot": rev,
                "snapshot_metadata": {"rev_id": rev},
                "baseline_snapshot": self.b,
                "baseline_zip_pins": {},
                "manifest_sha256": "x",
                "effective_manifest_sha256": "y",
                "asset_pins": {
                    "opponents": {"guest": "hash"},
                    "maps": {"field": "maphash"},
                },
            }
            rows = []
            doc = {
                "ladder_worker": worker,
                "run_id": "ladder",
                "repo_commit": rev,
                "mothman_mode": "source",
                "matches": rows,
                "image": "image",
                "max_game_time": 900,
                "max_frame_time": 30,
                "timeout_sec": 60,
                "concurrency": 3,
            }
            for i in range(n):
                p = path / arm / f"{i}.SC2Replay"
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(str(p))
                race = RACES[i % 3]
                rows.append(
                    {
                        "bot1": "Mothman-" + race[0] + "2",
                        "bot2": "guest",
                        "map": "field",
                        "random_seed": i + 1,
                        "bot1_race": race[0],
                        "bot2_race": "T",
                        "p1_start_xy": [1, 2],
                        "p2_start_xy": [3, 4],
                        "raw_result": "Player1Win"
                        if arm == "candidate"
                        else "Player2Win",
                        "timed_out": False,
                        "game_steps": 600,
                        "exit_code": 0,
                        "replay_path": str(p),
                        "our_telemetry": {
                            "status": "MATCH_COMPLETED",
                            "bot_name": "Mothman-" + race[0] + "2",
                            "cheese_mode": False,
                            "commands_sent": 20,
                            "actual_race_played": race,
                        },
                    }
                )
            docs.append(doc)
        write(path / "comparison.json", compare(*docs, plan))
        if edit:
            edit(*docs)
        for arm, doc in zip(("baseline", "candidate"), docs):
            write(path / arm / "summary.json", doc)

    def score(self, **kwargs):
        return evaluate(self.root, self.c, self.b, **kwargs)

    def test_cheese_orders_and_wrong_entry_do_not_count(self):
        def edit(a, b):
            for doc in (a, b):
                doc["matches"][0]["our_telemetry"]["cheese_mode"] = True
                doc["matches"][1]["bot1_cheese_profile"] = "rush"
                doc["matches"][2]["our_telemetry"]["bot_name"] = "Mothman-XC"

        self.run_batch(edit=edit)
        self.assertEqual(self.score()["pairs"], 21)

    def test_random_entry_requires_its_own_matches(self):
        self.run_batch()
        result = self.score(min_per_entry=4)
        self.assertFalse(result["eligible"])
        self.assertIn("Need 4 matched pairs for Mothman-X2", result["reasons"])

    def test_fixed_sample_stops_at_limit(self):
        self.run_batch(n=30)
        self.assertEqual(evaluate(self.root, self.c, self.b, limit=24)["pairs"], 24)

    def test_trial_reuses_only_accepted_pairs_from_the_same_two_builds(self):
        from trial_games import challenger_fixtures

        def invalidate_first(a, b):
            b["matches"][0]["timed_out"] = True

        self.run_batch("older", n=4, status=1)
        self.run_batch("latest", n=3, edit=invalidate_first)
        schedule = json.loads((self.root / "runs/older/fixtures.json").read_text())
        schedule["game_minutes"] = 30
        schedule["matches"][1]["bot"] = "Mothman-TC"
        previous = self.score(include_fixtures=True)
        remaining = challenger_fixtures(schedule, previous["fixtures"])
        self.assertEqual([r["random_seed"] for r in remaining["matches"]], [1, 4])
        self.assertNotIn("fixtures", self.score())
        other = evaluate(self.root, "different", self.b, include_fixtures=True)
        self.assertEqual(other["fixtures"], [])

    def test_must_be_completed_and_exact(self):
        self.run_batch("bad", "external", status=1)
        self.run_batch("sim", "macro")
        self.run_batch("other", edit=lambda a, b: b.update(repo_commit="other"))
        self.assertEqual(self.score()["pairs"], 0)
        self.run_batch()
        self.assertFalse(evaluate(self.root, "candidate-ex", self.b)["eligible"])
        self.assertTrue(self.score()["eligible"])

    def test_fixture_and_replay_duplicates(self):
        self.run_batch("one", "attack", 6)
        self.run_batch("two", "screen", 6)
        self.assertEqual(self.score()["pairs"], 6)
        self.assertFalse(self.score()["eligible"])
        s = self.score(min_per_race=2, min_pairs=6)
        self.assertTrue(s["eligible"])
        self.assertEqual(s["p_value"], 1 / 64)

    def test_recheck_original_scores(self):
        def edit(a, b):
            rows = b["matches"]
            rows[0]["p1_start_xy"] = [2, 2]
            rows[1]["p2_start_xy"] = [2, 2]
            rows[2]["random_seed"] = 0
            rows[3]["our_telemetry"]["actual_race_played"] = "Zerg"
            rows[4]["bot2_race"] = "P"
            rows[5]["timed_out"] = True
            rows[6]["command_issue"] = "No opponent commands"
            rows[7]["our_telemetry"]["commands_sent"] = 0
            rows[8]["game_steps"] = 900
            rows[9]["raw_result"] = "Crash"
            rows[10]["replay_path"] = a["matches"][10]["replay_path"]
            rows[11]["cohort"] = "selfplay"
            rows[12]["exit_code"] = 1
            rows[13]["bot1_cheese_profile"] = "different"

        self.run_batch(edit=edit)
        self.assertEqual(self.score()["pairs"], 10)

    def test_no_internal_opponents(self):
        def edit(a, b):
            for doc in (a, b):
                doc["ladder_worker"]["baseline_zip_pins"]["guest"] = {}

        self.run_batch(lane="defense", edit=edit)
        self.assertEqual(self.score()["pairs"], 0)

    def test_race_regression_blocks_strong_aggregate(self):
        def edit(a, b):
            for i in range(0, 24, 3):
                b["matches"][i]["raw_result"] = "Player2Win"
            a["matches"][0]["raw_result"] = "Player1Win"

        self.run_batch(edit=edit)
        s = self.score()
        self.assertLess(s["p_value"], 0.05)
        self.assertFalse(s["eligible"])
        self.assertEqual(s["by_race"]["Protoss"]["delta"], -0.125)
        self.assertTrue(self.score(max_race_loss=0.13)["eligible"])

    def test_unchanged_pairs_do_not_inflate_significance(self):
        def edit(a, b):
            for r in b["matches"][4:]:
                r["raw_result"] = "Player2Win"

        self.run_batch(edit=edit)
        self.assertEqual(self.score()["p_value"], 1 / 16)
        self.assertFalse(self.score()["eligible"])


if __name__ == "__main__":
    unittest.main()
