import io
import json
import sqlite3
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

import trial_production as audit


def trial():
    row = {
        "mid": 1,
        "entry": "Mothman-X2",
        "match": "ZvT",
        "role": "defend",
        "site": "main",
        "level": "context",
        "tick": 800,
    }
    return {
        "opponents": {"1": "other"},
        "snapshots": {"baseline": "A", "candidate": "B"},
        "baseline": [{**row, "outcome": "win", "link": ["x", 1, 0]}],
        "candidate": [{**row, "outcome": "loss", "link": ["y", 1, 1]}],
    }


def events():
    return {
        "end": 2000,
        "unit_tag": lambda i, r: i,
        "tracker": [
            {
                "_event": "SUnitBornEvent",
                "_gameloop": t,
                "m_unitTagIndex": tag,
                "m_unitTagRecycle": 1,
                "m_controlPlayerId": 1,
                "m_unitTypeName": unit,
                "m_x": 1,
                "m_y": 1,
            }
            for tag, (t, unit) in enumerate(
                [(0, b"Hatchery"), (0, b"Larva"), (799, b"Larva"), (800, b"Larva")]
            )
        ],
        "births": [(0, "Drone"), (799, "Drone"), (800, "Drone"), (801, "Zergling")],
        "deaths": [800, 1600],
        "eggs": [(799, 2), (800, 1), (801, 1)],
        "orders": [(799, 0), (800, 1), (825, 9)],
    }


class TrialProductionTests(unittest.TestCase):
    def test_direction_boundaries_and_command_units(self):
        defenses = trial()["baseline"]
        data = audit.review(events(), defenses, 0, 800)
        self.assertEqual(data["first_worker_killed_by_enemy"], 800)
        (d,) = data["defenses"]
        (before,) = d["before"]["larva_capacity"]["halls"]
        (after,) = d["after"]["larva_capacity"]["halls"]
        self.assertEqual((before["capped_loops"], before["born"]), (1, 2))
        self.assertEqual((after["capped_loops"], after["born"]), (audit.WINDOW, 0))
        self.assertEqual(d["before"]["workers_born"], 2)
        self.assertEqual(d["before"]["workers_killed_by_enemy"], 1)
        self.assertEqual(d["before"]["drone_command_loops"], [799])
        self.assertEqual(d["before"]["eggs_started"], 3)
        self.assertEqual(d["before"]["larva_commands"], {"0": 1, "1": 1})
        self.assertEqual(d["after"]["workers_born"], 0)
        self.assertEqual(d["after"]["workers_killed_by_enemy"], 0)
        self.assertEqual(d["after"]["command_loops_without_egg"], [825])
        self.assertEqual(d["after"]["egg_loops_without_command"], [801])

    def test_short_replays_and_other_races(self):
        data = {"end": 1000, "births": [(600, "Probe")], "deaths": []}
        defense = trial()["baseline"][0]
        r = audit.review(data, [{**defense, "tick": 500}, defense], 0, 1100)
        self.assertIsNone(r["interval"])
        self.assertIsNone(r["first_worker_killed_by_enemy"])
        self.assertIsNone(r["defenses"][0]["before"])
        self.assertIsNone(r["defenses"][1]["after"])
        self.assertNotIn("eggs_started", r["defenses"][1]["before"])
        self.assertEqual(r["defenses"][1]["before"]["workers_born"], 1)

    def test_keep_controls_with_no_defenses(self):
        t = trial()
        t["baseline"][0]["role"] = "field"
        t["candidate"][0]["site"] = "fallen base"
        ((_, _, arms),) = audit.fixtures(t)
        self.assertEqual(arms["baseline"], (("x", "Mothman-X2", "ZvT", "win"), []))
        self.assertEqual(arms["candidate"][1], [])

    def test_reject_incomplete_or_inconsistent_pairs(self):
        for rows in (
            [],
            [{**trial()["candidate"][0], "match": "TvT"}],
            [{**trial()["candidate"][0], "link": ["y", 2, 0]}],
            trial()["candidate"] + [{**trial()["candidate"][0], "link": ["z", 1, 2]}],
        ):
            t = trial()
            t["candidate"] = rows
            with self.assertRaises(ValueError):
                list(audit.fixtures(t))

    def test_study_and_replay_hashes_and_random_race(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            play = root / "eval-loop/runtime/play"
            play.mkdir(parents=True)
            t = trial()
            db = sqlite3.connect(play / "archive.sqlite")
            db.execute("create table files(path text,sha text)")
            for arm in audit.ARMS:
                path = play / arm
                path.write_text(arm)
                key = audit.digest(path)
                db.execute("insert into files values (?,?)", (str(path), key))
                t[arm][0]["link"][0] = key
            db.commit()
            db.close()
            source = root / "exposure.js"
            source.write_text("const EXPOSURE=" + json.dumps({"trial": t}))
            (root / "curriculum.json").write_text(
                json.dumps({"source_sha256": {"exposure.js": audit.digest(source)}})
            )
            with patch.object(audit, "trace", return_value=events()) as read:
                data = audit.report(root, root, 0, 800, "ZvT")
                read.assert_any_call(play / "candidate", True)
                with redirect_stdout(io.StringIO()) as printed:
                    audit.summary(data)
                self.assertIn("win 2/1 1/3 0/1", printed.getvalue())
                with self.assertRaisesRegex(ValueError, "no matching"):
                    audit.report(root, root, 0, 800, "TvT")
                (play / "candidate").write_text("changed")
                with self.assertRaisesRegex(ValueError, "cannot verify"):
                    audit.report(root, root, 0, 800)
                source.write_text("other")
                with self.assertRaisesRegex(ValueError, "hash mismatch"):
                    audit.report(root, root, 0, 800)
