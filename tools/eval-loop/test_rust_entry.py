import json
import tempfile
import unittest
from pathlib import Path

import rust_entry


class TerranEntryTests(unittest.TestCase):
    def test_live_selection_is_stable_and_excludes_dummy(self):
        choices = ["a", "b", "c"]
        pool = {"by_race": {"Terran": choices}}
        first = rust_entry.opponent(pool, "Terran", 123)
        choices.reverse()
        self.assertEqual(first, rust_entry.opponent(pool, "Terran", 123))
        for invalid in [[], ["MicroDummy"], ["rotate"], ["a", "a"]]:
            pool["by_race"]["Terran"] = invalid
            with self.assertRaises(ValueError):
                rust_entry.opponent(pool, "Terran", 123)

    def test_both_arms_require_the_same_live_package_and_commands(self):
        report = {"opponent_mode": "self"}
        row = dict(report, p2_bot="bot", rival_sha256="a" * 64, rival_accepted=5)
        pair = {"rival": "bot"}
        rust_entry.verify_rival(pair, report, row)
        self.assertEqual(pair["rival_sha256"], "a" * 64)
        for bad in [
            {"opponent_mode": "dummy"},
            {"p2_bot": "MicroDummy"},
            {"p2_bot": "other"},
            {"rival_sha256": "b" * 64},
            {"rival_sha256": None},
            {"rival_accepted": None},
        ]:
            with self.assertRaises(ValueError):
                rust_entry.verify_rival(pair, report, dict(row, **bad))
        rust_entry.verify_rival(
            pair, report, dict(row, challenger="candidate", rival_accepted=0)
        )
        self.assertTrue(pair["excluded"])

    def test_missing_or_mismatched_wire_inputs_are_rejected(self):
        with tempfile.TemporaryDirectory() as out:
            replay = Path(out) / "test.SC2Replay"
            replay.write_bytes(b"test")
            row = {"id": "entry-tanuki", "start_loop": 4}
            with self.assertRaises(ValueError):
                rust_entry.verify_inputs(replay, row)
            row["duel_inputs"] = "capture"
            sha = rust_entry.sha256(replay)
            root = Path(out) / "capture"
            frames = root / (sha + "-1")
            frames.mkdir(parents=True)
            game = {"sha": sha, "start": 4, "name": "entry-tanuki", "side": 1}
            (root / "contacts.json").write_text(json.dumps({"games": [game]}))
            (frames / "4.pb").write_bytes(b"wire")
            (frames / "sent.json").write_text('{"4":[{"result":1}]}')
            self.assertEqual(rust_entry.verify_inputs(replay, row), sha)
            replay.write_bytes(b"different")
            with self.assertRaises(ValueError):
                rust_entry.verify_inputs(replay, row)

    @classmethod
    def setUpClass(cls):
        cls.terran = {
            case["id"]: case
            for case in json.loads(rust_entry.CATALOG.read_bytes())["scenarios"]
            if case["our_race"] == "Terran"
        }

    def test_terran_entries_use_rush_launcher_and_pin_replay_starts(self):
        self.assertEqual(rust_entry.PROFILES["Terran"], "Mothman-TR")
        expected = {
            "entry-ley-lines-bunkers": ("5237558", [42.5, 40.5], "Terran", 13),
            "entry-incorporeal-natural": ("5237600", [32.5, 139.5], "Protoss", 6),
        }
        self.assertEqual(self.terran.keys(), expected.keys())
        for name, (match, spawn, opponent, marines) in expected.items():
            with self.subTest(name=name):
                case = self.terran[name]
                self.assertEqual(case["source"], "replay-extract")
                self.assertEqual(case["origin_match_id"], match)
                self.assertEqual(rust_entry.CASES[name], (int(match), spawn))
                self.assertEqual(case["enemy_race"], opponent)
                self.assertEqual(rust_entry.forces(case, "p1"), {"marine": marines})

    def test_loaded_bunkers_must_keep_their_cargo_in_the_owner_observation(self):
        name = "entry-ley-lines-bunkers"
        case = self.terran[name]
        self.assertEqual(
            rust_entry.forces(case, "p2"), {"bunker": 2, "marine": 8, "scv": 4}
        )
        seed, spawn = rust_entry.CASES[name]
        bunker_roster = [[24, 0, 0, 400, 0, 0, 0, [48, 48]] for _ in range(2)]
        opening = {"rosters": [[], bunker_roster], "p2_observed_loop": 128}
        row = {
            "id": name,
            "challenger": "candidate",
            "duel_seed": seed,
            "p1_start_xy": spawn,
            "opening_condition": opening,
            "start_loop": 128,
            "formation_check": {"displaced": []},
            "p1_start_types": rust_entry.forces(case, "p1"),
            "p2_start_types": rust_entry.forces(case, "p2"),
            "p1_ability_accepted": {"23": 1},
        }
        self.assertIs(rust_entry.check_start(row, case, "candidate"), opening)
        bunker_roster[0][-1].pop()
        bunker_roster[1][-1].append(48)
        with self.assertRaisesRegex(ValueError, "unmatched cargo"):
            rust_entry.check_start(row, case, "candidate")


if __name__ == "__main__":
    unittest.main()
