import unittest
from types import SimpleNamespace

from micro_parallel import cohort, comparison, controls, grade, points
from mix_drills import arena_module

HIGH = 1 << 32


def record(end, enemy="marine", rival="same"):
    replay = SimpleNamespace(
        engine="same",
        end=end,
        deaths={2: 51, 1: 52, 9: 44},
        births={1: (5, 1), 2: (5, 2), 9: (42, 2)},
    )
    start = {
        "p1": [{"tag": HIGH + 1, "type": "marine", "x": 1, "y": 1}],
        "p2": [{"tag": HIGH + 2, "type": enemy, "x": 4, "y": 5}],
    }
    row = {
        "fight_snapshots": {"start": start},
        "start_loop": 40,
        "id": "case",
        "winner": "Draw",
        "rival_sha256": rival,
        "duel_seed": 1,
        "p1_start_xy": [1, 2],
        "p1_bot": "a",
        "p2_bot": "b",
        "applied_p1_upgrade_ids": [],
        "applied_p2_upgrade_ids": [],
    }
    return ("map", row, replay)


class Parallel(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.arena = arena_module()

    def setUp(self):
        self.site = {
            "starting_tags": [[HIGH + 1], [HIGH + 2]],
            "result": "loss",
            "reason": "position conceded",
            "end_loop": 4,
            "distant_attack_moves": 1,
        }

    def test_common_elapsed_cutoff_includes_deaths_after_site_concession(self):
        solo = record(52)
        other = record(91)
        other[1]["start_loop"] = 80
        other[2].deaths = {2: 91}
        pairs = {
            "a": (solo, record(61), self.site),
            "b": (record(63), other, self.site),
        }
        rows = list(comparison(self.arena, "group", "case", pairs))
        self.assertEqual(len(rows), 2)
        for row in rows:
            self.assertEqual(row["loops"], 11)
            self.assertEqual(row["parallel_points"], "win")
            self.assertEqual(row["solo_points"], "win")
            self.assertEqual(row["site_result"], "loss")
            self.assertEqual(row["solo_gap"], 5)
            self.assertEqual(row["solo_killed"], 50)
        with self.assertRaises(ValueError):
            list(comparison(self.arena, "group", "case", pairs, 12))

    def test_no_credit_for_reinforcements_or_other_sites(self):
        run = record(80)
        run[1]["fight_snapshots"]["start"]["p2"].append({"tag": 9})
        self.assertEqual(
            grade(self.arena, run, cohort(self.arena, run, self.site), 10),
            {"lost": 0, "killed": 0, "points": "draw"},
        )

    def test_reject_reused_or_wrong_side_tags(self):
        for tags in ([[HIGH + 1, HIGH + 1], [HIGH + 2]], [[HIGH + 2], [HIGH + 1]]):
            with self.assertRaises(ValueError):
                cohort(self.arena, record(60), {"starting_tags": tags})

    def test_reject_incompatible_rival_or_roster(self):
        for other in (record(60, rival="different"), record(60, enemy="reaper")):
            with self.assertRaisesRegex(ValueError, "incompatible"):
                list(
                    comparison(
                        self.arena,
                        "group",
                        "case",
                        {"a": (record(60), other, self.site)},
                    )
                )

    def test_isolation_keeps_earlier_placements_without_spawning_them(self):
        fights = [{"source": {"drill_id": name}} for name in ("one", "two", "three")]
        bundle = {"id": "group", "fights": fights}
        _, _, last = controls([bundle])["scenarios"]
        self.assertEqual(last["id"], "three")
        self.assertEqual(last["start_from_id"], "group")
        self.assertEqual(last["placement_prefix"], fights[:2])
        self.assertEqual(last["fights"], fights[2:])
        with self.assertRaisesRegex(ValueError, "duplicate"):
            controls([bundle, bundle])

    def test_detect_changed_placement(self):
        solo = record(60)
        self.site.update(positions=[[1], [2]], source={"drill_id": "case"})
        solo[1]["concurrent"] = {"fights": [{**self.site, "positions": [[1], [3]]}]}
        with self.assertRaisesRegex(ValueError, "starting positions"):
            list(
                comparison(
                    self.arena, "group", "case", {"a": (solo, record(60), self.site)}
                )
            )

    def test_trade_boundaries(self):
        self.assertEqual(points(self.arena, 0, 0), "draw")
        self.assertEqual(points(self.arena, 100, 125), "win")
        self.assertEqual(points(self.arena, 125, 100), "loss")
        self.assertEqual(points(self.arena, 125, 125), "draw")
