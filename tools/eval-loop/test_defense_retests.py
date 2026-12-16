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
        archive = root / "play/sources-review/decisions.sqlite"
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

    def plan(self, n=1):
        return external_rotation(
            self.rows,
            {"lib/x": "after"},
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
