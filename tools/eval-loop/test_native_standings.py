import tempfile
import unittest
from pathlib import Path

from native_round_robin import write_json
from native_standings import verified_snapshot
from scorecard import standings

AT = "2026-12-23T18:10:00Z"
RUN_ID = 51403101944


class NativeStandingsTests(unittest.TestCase):
    def setUp(self):
        self.expected = {}
        bots = []
        for suffix, ids in (
            ("", range(1458, 1462)),
            ("2", range(1505, 1509)),
            ("C", range(1518, 1522)),
            ("R", range(1602, 1606)),
        ):
            for slot, race_id, bot_id in zip("ZTPX", (2, 1, 3, 4), ids, strict=True):
                name = f"Mothman-{slot}{suffix}"
                md5 = f"{bot_id:032x}"
                self.expected[name] = md5
                wins = int(suffix != "R")
                bots.append(
                    {
                        "name": name,
                        "id": bot_id,
                        "plays_race": {
                            "id": race_id,
                            "label": "R" if slot == "X" else slot,
                        },
                        "bot_zip_updated": "2026-12-23T18:09:00Z",
                        "bot_zip_md5hash": md5,
                        "competition_participation": {
                            "competition": 38,
                            "bot": bot_id,
                            "active": True,
                            "elo": 1425 if wins else 1600,
                            "match_count": wins,
                            "win_count": wins,
                            "loss_count": 0,
                            "tie_count": 0,
                            "crash_count": 0,
                        },
                    }
                )
        self.summary = {"bots": bots, "competition_id": 38}

    def snapshot(self):
        return verified_snapshot(self.summary, self.expected, RUN_ID, AT)

    def test_complete_snapshot_reads_as_expanded_scorecard(self):
        self.summary["bots"].append({"id": 1457, "name": "Mothman-R"})
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "ratings").mkdir()
            write_json(root / "ratings" / f"{RUN_ID}.json", self.snapshot())
            report = standings(root, snapshot=False)
        self.assertEqual(report["roster_size"], 16)
        self.assertEqual(report["run_id"], RUN_ID)
        by_name = {row["name"]: row for row in report["bots"]}
        self.assertEqual(by_name["Mothman-X2"]["elo"], 1425)
        self.assertEqual(by_name["Mothman-X2"]["engine"], "rust")
        self.assertEqual(by_name["Mothman-X2"]["cohort"], "macro_greed")
        self.assertEqual(by_name["Mothman-ZC"]["engine"], "rust")
        self.assertEqual(by_name["Mothman-ZC"]["cohort"], "cheese")
        self.assertEqual(by_name["Mothman-XR"]["engine"], "rust")
        self.assertEqual(by_name["Mothman-XR"]["cohort"], "timing_attack")
        self.assertEqual(by_name["Mothman-Z"]["cohort"], "standard")
        self.assertIsNone(by_name["Mothman-XR"]["elo"])
        self.assertEqual(by_name["Mothman-XR"]["seed_elo"], 1600)

    def test_rejects_wrong_identity_duplicate_and_missing(self):
        bots = self.summary["bots"]
        original = bots[0]
        bots[0] = original | {"name": "Mothman-R"}
        with self.assertRaisesRegex(ValueError, "identity"):
            self.snapshot()
        bots[0] = original
        bots.append(original)
        with self.assertRaisesRegex(ValueError, "duplicate"):
            self.snapshot()
        del bots[-2:]
        with self.assertRaisesRegex(ValueError, "Missing bot records"):
            self.snapshot()

    def test_rejects_invalid_readback(self):
        original = self.summary["bots"][0]
        entry = original["competition_participation"]
        changes = (
            {"plays_race": {"id": 4, "label": "R"}},
            {"bot_zip_md5hash": "f" * 32},
            {"bot_zip_updated": None},
            {"bot_zip_updated": "2026-12-23T18:11:00Z"},
            *(
                {"competition_participation": entry | change}
                for change in (
                    {"active": False},
                    {"competition": 37},
                    {"bot": 1459},
                    {"match_count": 2},
                    {"match_count": True},
                    {"crash_count": 2},
                    {"elo": None},
                )
            ),
        )
        for change in changes:
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.summary["bots"][0] = original | change
                self.snapshot()


if __name__ == "__main__":
    unittest.main()
