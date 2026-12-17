"""External rematches for defenses hidden by the final game result."""

import json
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from defense_retests import defense_drops
from loop import digest, read
from pair import external_rotation, ladder_manifest, save
from replay_archive import digest as replay_digest


class DefenseRetests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = root = Path(temp.name)
        self.run = run = root / "runs/10-external"
        run.mkdir(parents=True)
        self.rows = [
            {
                "bot": "P",
                "opponent": str(i),
                "map": "m",
                "random_seed": i,
                "cohort": "core",
            }
            for i in range(8)
        ]
        self.key = ["P", "0", "m", 0]
        self.policy = {"confirmation_maps": [], "confirmation_opponents": []}
        save(root / "identity.json", {"lib/x": "before"})
        save(run / "job.json", {"candidate": ".", "number": 0})
        save(run / "fixtures.json", {"matches": self.rows[:4]})
        save(
            run / "comparison.json",
            {"pairs": [{"fixture": self.key, "delta": 0}], "missing_or_invalid": []},
        )
        archive = root / "play/decisions/decisions.sqlite"
        archive.parent.mkdir(parents=True)
        self.db = sqlite3.connect(archive, isolation_level=None)
        self.addCleanup(self.db.close)
        self.db.executescript("""
            CREATE TABLE cases(sha,side,seq,tick,threat,role,complete,context,outcome);
            CREATE TABLE sides(sha,side,matchup);
            CREATE TABLE games(sha,source,split,error);
        """)
        self.opening = {
            "run": run.name,
            "fixture": self.key,
            "delta": 0,
            "differences": [],
        }
        for arm, workers in (("candidate", 6), ("baseline", 1)):
            folder = run / arm
            folder.mkdir()
            replay = folder / "game"
            replay.write_text(arm)
            sha = replay_digest(replay)
            self.opening[arm] = {"sha": sha}
            self.db.execute("INSERT INTO games VALUES (?, 'loop','train','')", (sha,))
            self.db.execute("INSERT INTO sides VALUES (?,1,'PvZ')", (sha,))
            self.db.execute(
                "INSERT INTO cases VALUES (?,1,1,3000,'Zergling','defend',1,?,?)",
                (
                    sha,
                    json.dumps({"site": "main"}),
                    json.dumps({"worker": [workers, 0]}),
                ),
            )
            game = {
                "bot1": "P",
                "bot2": "0",
                "map": "m",
                "random_seed": 0,
                "raw_result": "Player1Win",
                "replay_path": str(replay),
            }
            save(folder / "summary.json", {"matches": [game]})
        save(root / "opening-pairs.json", [self.opening])

    def plan(self, n=1, **identity):
        return external_rotation(
            self.rows,
            {"lib/x": "after", **identity},
            self.root / "runs",
            self.root,
            ["m"],
            self.policy,
            batch=n,
        )

    def test_hidden_win_keeps_regular_games_and_preserves_evidence(self):
        rotation = self.plan()
        save(self.root / "external.json", {"matches": self.rows, "rotation": rotation})
        save(self.root / "policy.json", self.policy)
        save(self.root / "details.json", {"policy": digest(self.policy)})
        with patch("pair.HOME", self.root):
            manifest = ladder_manifest("external", self.root, 1, self.root)
        self.assertEqual(manifest["matches"], self.rows[4:] + self.rows[:1])
        self.assertEqual(manifest["defense_recheck"], self.run.name)
        self.assertEqual(manifest["defense_evidence"]["candidate"]["workers"], 6)
        self.assertEqual(self.plan(2), {})
        self.policy["confirmation_maps"] = ["m"]
        self.assertEqual(self.plan(), {})
        self.policy["confirmation_maps"] = []
        later = self.root / "runs/11-external"
        later.mkdir()
        save(later / "job.json", {"number": 1})
        save(later / "fixtures.json", manifest)
        self.assertEqual(self.plan(3), {})

    def test_comparison_must_still_match_replays(self):
        folder = self.run / "candidate"
        doc = read(folder / "summary.json")
        for change in ({"command_issue": "No commands"}, {"raw_result": "Player2Win"}):
            save(
                folder / "summary.json",
                {"matches": [dict(doc["matches"][0], **change)]},
            )
            self.assertEqual(self.plan(), {})
        save(folder / "summary.json", doc)
        (folder / "game").write_text("replaced")
        self.assertEqual(self.plan(), {})

    def test_only_same_first_defense_and_training_replays(self):
        for change in ("split='validation'", "split='test'"):
            self.db.execute("UPDATE games SET " + change)
            self.assertEqual(defense_drops(self.root), [])
        self.db.execute("UPDATE games SET split='train'")
        for change in (
            "tick=4000",
            "complete=0",
            "threat='Marine'",
            """outcome='{"worker":[5,0]}'""",
            "outcome='{}'",
        ):
            # The planner opens a separate read-only connection.
            self.db.execute(
                "UPDATE cases SET tick=3000,complete=1,threat='Zergling',outcome=? WHERE sha=?",
                (json.dumps({"worker": [6, 0]}), self.opening["candidate"]["sha"]),
            )
            self.db.execute(
                "UPDATE cases SET " + change + " WHERE sha=?",
                (self.opening["candidate"]["sha"],),
            )
            self.assertEqual(defense_drops(self.root), [])
        self.db.execute(
            "UPDATE cases SET outcome=? WHERE sha=?",
            (json.dumps({"worker": [6, 0]}), self.opening["candidate"]["sha"]),
        )
        self.assertEqual(len(defense_drops(self.root)), 1)
        save(
            self.root / "opening-pairs.json",
            [dict(self.opening, differences=["production"])],
        )
        self.assertEqual(self.plan(), {})

    def test_one_post_change_test_requires_two_independent_defense_drops(self):
        from copy import deepcopy

        path = "lib/tactics/worker-intercept.rkt"
        save(self.root / "identity.json", {"lib/x": "before", path: "before"})
        self.opening["candidate"].update(
            opening="Pool", production={"Pool": 1}, forward={}, expanded=False
        )
        drop = self.plan()["defense_recheck"]["defense"]
        run = self.root / "runs/11-external"
        run.mkdir()
        save(run / "job.json", {"number": 1, "candidate": "."})
        save(
            run / "fixtures.json",
            {
                "matches": self.rows[4:] + self.rows[:1],
                "defense_recheck": self.run.name,
                "defense_evidence": drop,
            },
        )
        save(run / "comparison.json", read(self.run / "comparison.json"))
        repeat = deepcopy(self.opening)
        repeat["run"] = run.name
        for arm in ("baseline", "candidate"):
            folder = run / arm
            folder.mkdir()
            replay = folder / "replay"
            replay.write_text("second " + arm)
            doc = read(self.run / arm / "summary.json")
            doc["matches"][0]["replay_path"] = str(replay)
            save(folder / "summary.json", doc)
            sha = replay_digest(replay)
            repeat[arm]["sha"] = sha
            self.db.execute("INSERT INTO games VALUES (?, 'loop','train','')", (sha,))
            self.db.execute("INSERT INTO sides VALUES (?,1,'PvZ')", (sha,))
            workers = 4 if arm == "candidate" else 0
            self.db.execute(
                "INSERT INTO cases VALUES (?,1,1,3000,'Zergling','defend',1,?,?)",
                (
                    sha,
                    json.dumps({"site": "main"}),
                    json.dumps({"worker": [workers, 0]}),
                ),
            )

        def plan():
            save(self.root / "opening-pairs.json", [repeat, self.opening])
            return self.plan(3, **{path: "after"})

        result = plan()["defense_recheck"]
        self.assertEqual(result["run"], run.name)
        self.assertEqual(result["defense"]["original_run"], self.run.name)
        self.assertEqual(result["match"], self.rows[0])
        self.assertEqual(self.plan(3, **{path: "before"}), {})
        self.policy["confirmation_opponents"] = ["0"]
        self.assertEqual(plan(), {})
        self.policy["confirmation_opponents"] = []
        self.db.execute(
            "UPDATE cases SET outcome=? WHERE sha=?",
            (json.dumps({"worker": [0, 0]}), repeat["candidate"]["sha"]),
        )
        self.assertEqual(plan(), {})
        self.db.execute(
            "UPDATE cases SET outcome=? WHERE sha=?",
            (json.dumps({"worker": [4, 0]}), repeat["candidate"]["sha"]),
        )
        self.assertEqual(self.plan(2, **{path: "after"}), {})
        repeat["candidate"]["opening"] = "Hatch first"
        self.assertEqual(plan(), {})
        repeat["candidate"]["opening"] = "Pool"
        for game in (self.opening, repeat):
            self.db.execute(
                "UPDATE games SET split='validation' WHERE sha=?",
                (game["baseline"]["sha"],),
            )
            self.assertEqual(plan(), {})
            self.db.execute("UPDATE games SET split='train'")
        self.db.execute(
            "UPDATE cases SET threat='Marine' WHERE sha IN (?,?)",
            (repeat["candidate"]["sha"], repeat["baseline"]["sha"]),
        )
        self.assertEqual(plan(), {})
        self.db.execute("UPDATE cases SET threat='Zergling'")
        self.assertIn("defense_recheck", plan())
        later = self.root / "runs/12-external"
        later.mkdir()
        save(later / "job.json", {"number": 3})
        save(
            later / "fixtures.json",
            {
                "matches": self.rows[4:] + self.rows[:1],
                "defense_recheck": run.name,
                "defense_evidence": result["defense"],
            },
        )
        self.assertEqual(plan(), {})

    def pressure_setup(self):
        from defense_retests import GATEWAY

        self.rows[0]["p1_mode"] = "source"
        self.scene = {
            "bases": {"1": ["P", 100, 100], "2": ["T", 0, 0]},
            "end": 5000,
            "buildings": [
                [600, 2, "Refinery", 5, 5, 1000, None],
                [970, 2, "Barracks", 60, 20, 2010, None],
                [920, 1, "Gateway", 90, 90, 1960, None],
                [2000, 1, "CyberneticsCore", 90, 91, 2800, None],
                [2700, 1, "Nexus", 72, 85, 4300, None],
            ],
            "born": [
                [2600, 1, "Zealot"],
                [2700, 2, "Marauder"],
                [3200, 1, "Zealot"],
                [3900, 1, "Stalker"],
            ],
            "kills": [[3300, 1, "Probe", 99, 101, "Marauder", False]],
        }
        root = self.root
        self.candidate = root / "candidate-b"
        self.candidate.mkdir()
        (root / "candidate-a").mkdir()
        save(root / "candidate-a/identity.json", {GATEWAY: "old"})
        save(self.candidate / "identity.json", {GATEWAY: "new"})
        save(self.run / "job.json", {"candidate": "candidate-a", "number": 0})
        save(self.run / "fixtures.json", {"matches": self.rows[:4]})
        for arm in ("baseline", "candidate"):
            path = self.run / arm / "summary.json"
            doc = read(path)
            doc["repo_commit"] = "candidate-a" if arm == "candidate" else "base"
            doc["ladder_worker"] = {
                "asset_pins": {
                    "maps": {"m": "map-hash"},
                    "opponents": {"0": "opponent-hash"},
                }
            }
            save(path, doc)
        save(root / "screen.json", {"matches": []})
        self.rotation = {
            "recheck": {"run": "first", "match": self.rows[1]},
            "shared_loss": {"run": "shared", "match": self.rows[2]},
        }
        (root / "runtime").symlink_to(root, target_is_directory=True)
        for name, value in (
            ("pair.HOME", root),
            ("pair.ROOT", root),
            ("defense_retests.parse", lambda _: self.scene),
            ("defense_retests.load", lambda *_: self.scene),
        ):
            mock = patch(name, value)
            mock.start()
            self.addCleanup(mock.stop)

    def dispatch(self, n=3):
        save(self.root / "policy.json", self.policy)
        save(
            self.root / "details.json",
            {"policy": digest(self.policy), "maps": {"m": "map-hash"}},
        )
        save(
            self.root / "external.json",
            {"matches": self.rows, "rotation": {**self.rotation, "next_batch": n}},
        )
        return ladder_manifest("external", self.root, n, self.candidate)

    def test_pressure_repeat_of_win_preserves_budget_and_cannot_recur(self):
        self.pressure_setup()
        self.assertIn("shared_loss", self.dispatch(1))
        actual = self.dispatch()
        self.assertEqual(
            actual["matches"], self.rows[4:] + [self.rows[1], self.rows[0]]
        )
        self.assertEqual(actual["recheck"], "first")
        self.assertNotIn("shared_loss", actual)
        evidence = actual["pressure_evidence"]
        self.assertEqual(evidence["result"], "Player1Win")
        self.assertEqual(evidence["scene"]["ranged_delay"], 1100)
        self.assertEqual(evidence["scene"]["probes_lost"], 1)
        save(self.root / "screen.json", {"matches": self.rows[:1]})
        self.assertIn("shared_loss", self.dispatch())
        save(self.root / "screen.json", {"matches": []})
        other = self.root / "runs/11-external"
        other.mkdir()
        save(other / "fixtures.json", actual)
        self.assertIn("shared_loss", self.dispatch())

    def test_pressure_repeat_requires_both_training_replays_and_changed_module(self):
        from defense_retests import GATEWAY

        self.pressure_setup()
        for arm in ("candidate", "baseline"):
            self.db.execute(
                "UPDATE games SET split='validation' WHERE sha=?",
                (self.opening[arm]["sha"],),
            )
            self.assertIn("shared_loss", self.dispatch())
            self.db.execute("UPDATE games SET split='train'")
        for field, value in (
            ("confirmation_maps", "m"),
            ("confirmation_opponents", "0"),
        ):
            self.policy[field] = [value]
            self.assertIn("shared_loss", self.dispatch())
            self.policy[field] = []
        save(self.candidate / "identity.json", {GATEWAY: "old", "other": "new"})
        self.assertIn("shared_loss", self.dispatch())
        save(self.candidate / "identity.json", {GATEWAY: "new"})
        self.assertIn("pressure_evidence", self.dispatch())
        (self.run / "baseline/game").write_text("changed")
        self.assertIn("shared_loss", self.dispatch())

    def test_defense_review_has_priority_and_missing_archive_is_optional(self):
        self.pressure_setup()
        self.rotation["defense_recheck"] = dict(
            self.rotation.pop("shared_loss"), defense={}
        )
        self.assertIn("defense_recheck", self.dispatch())
        self.assertNotIn("pressure_evidence", self.dispatch())
        self.rotation.clear()
        self.assertIn("pressure_evidence", self.dispatch())
        (self.root / "opening-pairs.json").unlink()
        self.assertEqual(self.dispatch()["matches"], self.rows[4:])

    def test_pressure_comparison_distinguishes_no_contact_and_changed_threat(self):
        from defense_retests import pressure_result

        self.pressure_setup()
        evidence = self.dispatch()["pressure_evidence"]
        docs = {
            arm: read(self.run / arm / "summary.json")
            for arm in ("candidate", "baseline")
        }
        comparison = read(self.run / "comparison.json")

        def status():
            return pressure_result(evidence, self.run, comparison, docs)["status"]

        self.assertEqual(status(), "reused evidence")
        (self.run / "candidate/game").write_text("fresh")
        docs["candidate"]["repo_commit"] = "candidate-b"
        pins = docs["candidate"]["ladder_worker"]["asset_pins"]
        pins["opponents"]["0"] = "changed"
        self.assertEqual(status(), "changed map or opponent")
        pins["opponents"]["0"] = "opponent-hash"
        self.assertEqual(status(), "repeated")
        # compare() creates tuple keys. The archive decodes them as lists.
        comparison["pairs"][0]["fixture"] = tuple(self.key)
        self.assertEqual(status(), "repeated")
        self.scene["buildings"][-1][0] = 2817
        report = pressure_result(evidence, self.run, comparison, docs)
        self.assertEqual(report["status"], "different expansion timing")
        self.assertEqual(report["scene"]["nexus_start"], 2817)
        self.assertEqual(report["scene"]["ranged_delay"], 1100)
        self.assertFalse(report["scene"]["flagged"])
        self.scene["buildings"][-1][0] = 2700
        self.scene["born"].pop(2)
        self.assertEqual(status(), "not repeated")
        self.scene["born"].pop()
        self.assertEqual(status(), "inconclusive")
        self.scene["born"][1][2] = "Reaper"
        self.assertEqual(status(), "different or unobserved situation")
        comparison["pairs"].clear()
        self.assertEqual(status(), "unscored")

    def test_only_local_worker_kills_during_construction(self):
        from defense_retests import opening_pressure

        game = {
            "bases": {"1": ["T", 20, 30], "2": ["P", 140, 140]},
            "end": 5000,
            "positions": [],
            "buildings": [[950, 1, "Barracks", 30, 40, 2200, None]],
            "kills": [[1200, 1, "SCV", 31, 41, "Probe", False]],
        }
        self.assertEqual(opening_pressure(game)["nearby_scv_deaths"], [1200])
        for index, value in ((0, 940), (0, 2200), (3, 36), (5, "Zealot"), (1, 2)):
            row = game["kills"][0]
            original, row[index] = row[index], value
            self.assertIsNone(opening_pressure(game))
            row[index] = original
        game["buildings"][0][6] = 1150
        self.assertIsNone(opening_pressure(game))
        game["positions"] = [[1100, 2, "Probe", 30, 41, 57]]
        self.assertFalse(opening_pressure(game)["flagged"])

    def reaper_setup(self):
        self.pressure_setup()
        self.scene.update(
            end=8100,
            buildings=[
                [0, 2, "CommandCenter", 0, 0, 0, None],
                [900, 2, "Barracks", 11, 12, 1940, None],
                [1550, 2, "Barracks", 10, 3, 2590, None],
                [950, 2, "Refinery", 3, 6, 1430, None],
                [1150, 2, "Refinery", 4, 5, 1630, None],
                [2050, 1, "Nexus", 85, 80, 3650, None],
                [2450, 1, "CyberneticsCore", 100, 90, 3250, None],
                [4120, 1, "ShieldBattery", 91, 91, 4760, None],
            ],
            born=[
                [2760, 2, "Reaper"],
                [3310, 2, "Reaper"],
                [3520, 2, "Reaper"],
                [3900, 1, "Adept"],
                [4610, 1, "Stalker"],
            ],
            kills=[
                [3900, 1, "Probe", 99, 101, "Reaper", False],
                [4200, 1, "Adept", 90, 92, "Reaper", False],
                [4700, 2, "Reaper", 90, 92, "Stalker", False],
                [5000, 1, "Probe", 99, 101, "Marine", False],
                [6800, 1, "Probe", 99, 101, "Reaper", False],
            ],
        )

    def test_reaper_scout_must_precede_spending(self):
        from defense_retests import scout_frame

        logs = self.root / "logs"
        logs.mkdir()
        log = logs / "005_Mothman-P2.log"
        replay = self.root / "replays/005.SC2Replay"
        scene = {"core_start": 2450, "nexus_start": 2050}

        def sighting(tick=1792, gas=2, racks=2):
            log.write_text(
                f"[SCBOT_OWM] f={tick} b=1/1 g={gas}/2 w=17/16 prod=(barracks:{racks})\n"
            )
            return scout_frame(replay, "Mothman-P2", scene)

        self.assertIsNone(scout_frame(replay, "Mothman-P2", scene))
        self.assertEqual(sighting(), 1792)
        self.assertIsNone(sighting(gas=1))
        self.assertIsNone(sighting(racks=1))
        self.assertIsNone(sighting(tick=2050))
        self.assertIsNone(sighting(tick=2110))

    def test_reaper_retest_needs_full_observation_and_home_production(self):
        from defense_retests import opening_pressure

        self.reaper_setup()
        first = opening_pressure(self.scene)
        self.assertTrue(first["flagged"])
        self.assertEqual(first["ranged_ready_by_300s"], 2)
        self.assertEqual(first["ranged_lost_by_300s"], 1)
        self.assertEqual(first["probes_lost_by_300s"], 2)
        self.assertEqual(first["probes_to_reapers_by_300s"], 1)
        self.assertEqual(first["reapers_lost_by_300s"], 1)
        self.assertIsNone(opening_pressure(dict(self.scene, end=6100)))
        self.assertIsNone(
            opening_pressure(dict(self.scene, born=self.scene["born"][1:]))
        )
        buildings = self.scene["buildings"]
        buildings.append([1550, 2, "Factory", 15, 11, 2490, None])
        self.assertIsNone(opening_pressure(self.scene))
        buildings.pop()
        buildings[2][3] = 91
        self.assertIsNone(opening_pressure(self.scene))

    @patch("defense_retests.scout_frame")
    def test_rescore_core_before_nexus_only_for_same_start_and_wave(self, scout):
        from defense_retests import pressure_result

        self.reaper_setup()
        scout.return_value = None
        self.assertNotIn("pressure_recheck", self.dispatch())
        scout.return_value = 1792
        evidence = self.dispatch()["pressure_evidence"]
        self.assertEqual(evidence["scout_frame"], 1792)
        docs = {
            arm: read(self.run / arm / "summary.json")
            for arm in ("candidate", "baseline")
        }
        (self.run / "candidate/game").write_text("new")
        docs["candidate"]["repo_commit"] = "candidate-b"
        comparison = read(self.run / "comparison.json")

        def review():
            return pressure_result(evidence, self.run, comparison, docs)

        self.scene["buildings"][6][0] = 2010
        self.scene["born"][3][0] = 3490
        self.scene["kills"].pop(0)
        new = review()
        self.assertEqual(new["status"], "matched opening")
        self.assertFalse(new["scene"]["flagged"])
        self.assertEqual(new["delta"]["first_ranged"], -410)
        self.assertEqual(new["delta"]["probes_lost_by_300s"], -1)
        scout.return_value = None
        self.assertEqual(review()["status"], "scout unverified")
        scout.return_value = 1792
        self.scene["born"][2][0] += 500
        self.assertEqual(review()["status"], "different wave timing")
        self.scene["bases"]["1"][1] = 93
        self.assertEqual(review()["status"], "different or unobserved situation")

    def natural_setup(self):
        from clips import RENDERER_BUILD
        from defense_retests import CLOCK, INTERCEPT

        self.pressure_setup()
        self.scene = {
            "build": RENDERER_BUILD,
            "end": 6000,
            "bases": {"1": ["Z", 100, 100], "2": ["Z", 20, 20]},
            "buildings": [
                [400, 2, "SpawningPool", 20, 22, 1440, None],
                [1020, 1, "Hatchery", 80, 80, 2620, 3640],
                [1700, 1, "SpawningPool", 101, 105, 2740, None],
            ],
            "positions": [[2640, 2, "Zergling", 80, 82, tag] for tag in range(1, 7)],
            "born": [[1710, 2, "Zergling"] for _ in range(6)],
            "kills": [
                [3000 + i, 1, "Drone", 85, 84, "Zergling", False] for i in range(5)
            ]
            + [[3640, 1, "Hatchery", 80, 80, "Zergling", True]],
        }
        save(self.root / "candidate-a/identity.json", {CLOCK: "old", INTERCEPT: "same"})
        save(self.candidate / "identity.json", {CLOCK: "new", INTERCEPT: "same"})

    @patch(
        "defense_retests.drone_orders",
        return_value={"orders": [{"tick": 2750, "drones": 10}]},
    )
    def test_retest_new_regular_loss_after_an_older_bonus_once(self, orders):
        from defense_retests import CLOCK

        self.natural_setup()
        prior = self.root / "runs/9-external"
        prior.mkdir()
        matches = self.rows[4:] + self.rows[:1]
        save(prior / "fixtures.json", {"matches": matches})
        evidence = self.dispatch()["pressure_evidence"]
        self.assertEqual([CLOCK], evidence["changed"])
        self.assertEqual(evidence["scene"]["drones_lost"], 5)
        self.assertEqual(evidence["defense"], orders.return_value)
        orders.return_value = {"orders": []}
        self.assertIn("shared_loss", self.dispatch())
        orders.return_value = {"orders": [{"tick": 2750, "drones": 10}]}
        prior.rename(self.root / "runs/11-external")
        self.assertIn("shared_loss", self.dispatch())
        orders.assert_called()

    def test_natural_requires_local_wave_before_loss_and_no_proxy_spine(self):
        from defense_retests import opening_pressure

        self.natural_setup()
        self.assertTrue(opening_pressure(self.scene)["flagged"])
        for record in (
            [2300, 2, "SpineCrawler", 83, 82, None, None],
            [700, 1, "SpawningPool", 99, 102, 1740, None],
        ):
            self.scene["buildings"].append(record)
            self.assertIsNone(opening_pressure(self.scene))
            self.scene["buildings"].pop()
        self.scene["kills"][0][3] = 44
        self.assertFalse(opening_pressure(self.scene)["flagged"])
        self.scene["positions"] = [[2640, 2, "Zergling", 80, 82, 3]] * 6
        self.assertIsNone(opening_pressure(self.scene))

    @patch(
        "defense_retests.drone_orders",
        return_value={"orders": [{"tick": 2750, "drones": 10}]},
    )
    def test_only_report_drone_delta_for_same_local_threat(self, orders):
        from defense_retests import pressure_result

        self.natural_setup()
        evidence = self.dispatch()["pressure_evidence"]
        docs = {
            arm: read(self.run / arm / "summary.json")
            for arm in ("candidate", "baseline")
        }
        docs["candidate"]["repo_commit"] = "candidate-b"
        (self.run / "candidate/game").write_text("fresh")

        def result():
            return pressure_result(
                evidence, self.run, read(self.run / "comparison.json"), docs
            )

        self.scene["kills"].pop(0)
        orders.return_value = {"orders": [], "economy": []}
        self.assertEqual(result()["drone_loss_delta"], -1)
        self.scene["positions"].pop()
        self.assertNotIn("drone_loss_delta", result())
        self.scene["positions"].append([2640, 2, "Zergling", 80, 82, 6])
        for row in self.scene["positions"]:
            row[0] += 300
        self.assertNotIn("drone_loss_delta", result())

    def test_full_drone_selection_same_user_and_tick_only(self):
        from contextlib import nullcontext
        from unittest.mock import Mock

        from defense_retests import drone_orders, opening_pressure

        self.natural_setup()
        archive, protocol = Mock(), Mock()
        protocol.unit_tag.side_effect = lambda i, r: i
        protocol.decode_replay_tracker_events.return_value = [
            {"_gameloop": 0, "m_playerId": 1, "m_userId": 7},
            *[
                {
                    "_gameloop": 0,
                    "m_controlPlayerId": 1,
                    "m_unitTypeName": b"Drone",
                    "m_unitTagIndex": i,
                    "m_unitTagRecycle": 1,
                }
                for i in range(5)
            ],
            {
                "_gameloop": 4000,
                "m_playerId": 1,
                "m_stats": {
                    "m_scoreValueWorkersActiveCount": 9,
                    "m_scoreValueMineralsCollectionRate": 0,
                },
            },
        ]
        selection = {
            "_event": "SSelectionDeltaEvent",
            "_gameloop": 2700,
            "m_controlGroupId": 10,
            "_userid": {"m_userId": 7},
            "m_delta": {
                "m_removeMask": {"ZeroIndices": []},
                "m_addUnitTags": list(range(6)),
            },
        }
        command = {
            "_event": "SCmdEvent",
            "_gameloop": 2700,
            "_userid": {"m_userId": 7},
            "m_abil": {"m_abilLink": 45, "m_abilCmdIndex": 0},
            "m_data": {"TargetPoint": {"x": 80 * 4096, "y": 80 * 4096}},
        }
        protocol.decode_replay_game_events.return_value = [
            selection,
            dict(command, _userid={"m_userId": 8}),
            dict(command, m_data={"TargetPoint": {"x": 10, "y": 10}}),
            command,
            dict(command, _gameloop=2701),
            dict(
                selection,
                _gameloop=2800,
                m_delta={
                    "m_removeMask": {"None": None},
                    "m_addUnitTags": list(range(6)),
                },
            ),
            dict(command, _gameloop=2800),
        ]
        with patch(
            "clips._streams", return_value=nullcontext((archive, None, protocol))
        ):
            review = drone_orders(None, opening_pressure(self.scene))
        self.assertEqual(review["orders"], [{"tick": 2700, "drones": 5}])
        self.assertEqual(
            review["economy"], [{"tick": 4000, "workers": 9, "mineral_rate": 0}]
        )

    def test_one_shared_loss_leaves_room_for_a_second_review(self):
        self.pressure_setup()
        del self.rotation["recheck"]
        actual = self.dispatch(1)
        self.assertEqual(
            actual["matches"], self.rows[4:] + [self.rows[2], self.rows[0]]
        )
        self.assertEqual(actual["shared_loss"], "shared")
        self.assertEqual(actual["pressure_recheck"], self.run.name)
