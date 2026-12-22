import tempfile
import unittest
from pathlib import Path

from spell_review import attach, perspectives
from spell_gaps import compare


class SpellReviewTests(unittest.TestCase):
    def test_perspective_keeps_target_and_one_order_for_a_selection(self):
        data = perspectives(dict(commands=True, events=[
            dict(side=2, loop=1351, code=None, evidence="confirmed"),
            dict(side=2, loop=1350, casters={"Oracle": 2}, ability="Revelation",
                 point=[30, 44], target_kind="point", evidence="attempt", code=[1, 0]),
            dict(side=1, loop=1560, casters={"Queen": 3}, ability="Transfusion",
                 target_side=1, target_type="SpineCrawler", target_kind="unit", evidence="attempt", code=[1, 0]),
            dict(side=2, loop=1600, casters={"Phoenix": 1}, ability="Graviton Beam",
                 target_side=1, target_type="Drone", target_kind="unit", evidence="attempt", code=[1, 0]),
        ]))
        self.assertEqual(data[1]["events"][0][4:6], ["SpineCrawler", "ally"])
        self.assertEqual(data[2]["events"], [
            [1350, "Revelation", "Oracle", "point", None, None, 30, 44, "attempt"],
            [1600, "Graviton Beam", "Phoenix", "unit", "Drone", "enemy", None, None, "attempt"],
        ])

    def test_only_full_windows_for_same_matchup_opening_and_producer(self):
        ability = [140, "Revelation", "Oracle", "point", None, None, 10, 10, "attempt"]
        g = dict(matchup="PvZ", opening="Hatchery first", end=2116,
                 spells={"commands": True, "events": [ability, ability, [2116]+ability[1:]]},
                 key="1-1", attacks={"seen": {"Oracle": [100]}})
        empty = dict(g, spells={"commands": True, "events": []})
        pro = dict(g, key="p", side=1, year=2026, seen={"Queen": [100]})
        other = dict(pro, side=2, matchup="ZvP", opening="Gateway first", seen={"Oracle": [100]})
        index = dict(games=[g, empty, dict(g, end=2115), dict(empty, matchup="PvP"),
                            dict(empty, opening="Pool first"), dict(g, attacks={"seen": {}}),
                            dict(empty, spells={"commands": False, "events": []})],
                     pro={"games": [pro, other]})
        result = compare(index)["rows"]
        self.assertEqual(len(result), 2)
        for row in result:
            self.assertEqual(row["pro_minus_bot"], .5)
            self.assertEqual(row["bot"]["used"], 1)
            self.assertEqual(row["bot"]["games"], 2)
            self.assertEqual(row["pro"]["games"], 1)
            self.assertEqual(row["pro"]["example"]["point"], [10, 10])

    def test_missing_source_cannot_reuse_old_casts_or_count_as_no_cast(self):
        row = dict(key="123-1", id="123", spells={"commands": True}, enemy_spells={})
        index = {"games": [row], "pro": {"games": []}}
        with tempfile.TemporaryDirectory() as folder:
            attach(index, {}, Path(folder), Path(folder))
        self.assertNotIn("spells", row)
        self.assertNotIn("enemy_spells", row)
        self.assertEqual(index["spell_coverage"]["bot"], {"total": 1, "decoded": 0})

    def test_offline_report_keeps_exposure_and_unit_targets_separate(self):
        from matchup_report import summary
        pair = dict(common_minutes=30, common_games=10, matched_rate=.5)
        sample = dict(games=10, used=3, rate=.3)
        rate = dict(matchup="PvT", view="offense_workers", category="unit", name="Oracle",
                    bot=pair, pro=pair)
        spell = dict(caster="Phoenix", ability="Graviton Beam", matchup="PvT", opening="Gas first",
                     support=10, bot=sample, pro=sample)
        rows = summary(
            dict(rates=[rate], fielding=[], files={}, errors=[]),
            dict(seconds=90, pro_from=2025,
                 rows=[dict(spell, target=None), dict(spell, target=["unit", "SCV", "enemy"])]),
        )["rows"]
        self.assertEqual([r[1] for r in rows], ["offense_workers", "spells", "targets"])
        self.assertIn("enemy SCV", rows[2][2])
        self.assertEqual(rows[0][-2:], [30, 30])

    def test_only_unique_build_specific_casters_can_be_inferred(self):
        def command(name, link):
            return dict(loop=1, side=1, ability=name, casters={}, target_kind="point",
                        point=[0, 5], code=[link, 0], evidence="attempt")
        data = perspectives(dict(build=75689, commands=True,
                                 events=[command("Revelation", 419), command("Unknown", 9999)]))
        events = data[1]["events"]
        self.assertEqual(events[0][2], "Oracle")
        self.assertEqual(events[0][9], "ability")
        self.assertEqual(events[1][2], "Unknown")

    def test_first_worker_outcome_includes_zero_and_excludes_window_end(self):
        g = dict(matchup="PvZ", opening="Hatchery first", end=2116,
                 spells={"commands": True, "events": []}, key="1-1",
                 attacks={"seen": {"Oracle": [100]}, "events": {"Oracle": [
                     [99, 50, 1, 1], [100, 100, 2, 2], [2116, 50, 1, 1]]}})
        empty = dict(g, attacks={"seen": {"Oracle": [100]}})
        pro = dict(g, key="p", side=1, year=2025, seen={"Queen": [2]})
        other = dict(pro, side=2, matchup="ZvP", **g["attacks"])
        index = dict(games=[g, empty, dict(g, end=2115)], pro={"games": [pro, other]})
        r = next(row for row in compare(index)["outcomes"] if row["caster"] == "Oracle")
        self.assertEqual(r["bot"], dict(games=2, kills=2, successful=1))
        self.assertEqual(r["pro"], dict(games=1, kills=2, successful=1))
