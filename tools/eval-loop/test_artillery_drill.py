import unittest

from artillery_drill import review, volleys
from reload_drill import host_race, scenario


class ArtilleryDrillTests(unittest.TestCase):
    def test_screen_and_support_mirror(self):
        def positions(key):
            spec = scenario(key)
            self.assertEqual(host_race(key, spec), "Terran")
            x, y = spec["home"]
            return [
                (w["kind"], w["count"], x + w["dx"], y + w["dy"]) for w in spec["front"]
            ]

        se = positions("gunwave-se")
        self.assertEqual(
            se, [(32, 1, 41, 108), (48, 1, 40, 104), (48, 2, 45, 101), (48, 12, 59, 93)]
        )
        self.assertEqual(
            positions("gunwave-nw"), [(k, n, 176 - x, 172 - y) for k, n, x, y in se]
        )
        self.assertEqual(positions("gunopen-se"), positions("gunpair-se")[1:])

    def test_relocate_the_entire_formation_or_raid_during_approach(self):
        wave = scenario("gunwave-nw", 80)["front"]
        for case, shift in [
            ("gunroad", (-54, 24)),
            ("gunridge", (-42, 66)),
            ("gunpass", (-95, 3)),
            ("gunlow", (-35, -21)),
            ("gunhigh", (-33, 19)),
        ]:
            alternate = scenario(case + "-nw", 80)["front"]
            for a, b in zip(wave, alternate, strict=True):
                self.assertEqual(
                    dict(a, dx=a["dx"] + shift[0], dy=a["dy"] + shift[1]), b
                )
        raid = scenario("gunraid-nw", 80)["front"]
        self.assertEqual(raid[:-1], wave)
        self.assertEqual(raid[-1], scenario("lings-nw", 80)["front"][-1])

        ridge = scenario("gunridgefight-nw", 80)["front"]
        self.assertEqual(ridge[:-1], scenario("gunridge-nw", 80)["front"])
        self.assertEqual(ridge[-1], raid[-1])

    def test_host_uses_approaching_army_race(self):
        for case, race, kind, count in [
            ("gunstalkers-nw", "Protoss", 74, 5),
            ("gunroaches-se", "Zerg", 110, 7),
        ]:
            spec = scenario(case)
            self.assertEqual(host_race(case, spec), race)
            self.assertEqual(
                sum(
                    w["count"] for w in spec["front"] if w["ally"] and w["kind"] == kind
                ),
                count,
            )

    def test_group_kills_by_tank_and_loop(self):
        kills = [
            (t, 1, "Marine", 1, 1, owner, tag)
            for t, owner, tag in [
                (60, 2, "A"),
                (60, 2, "B"),
                (60, 2, "A"),
                (60, 1, "A"),
                (61, 2, "A"),
            ]
        ]
        self.assertEqual(
            volleys(kills, 1),
            [
                {"tick": 60, "tank": "A", "losses": 2},
                {"tick": 60, "tank": "B", "losses": 1},
                {"tick": 61, "tank": "A", "losses": 1},
            ],
        )

    def setUp(self):
        self.spec = scenario("gunrelief-se")
        self.samples = [{"tick": t, "units": []} for t in range(0, 180, 4)]
        self.samples[11]["units"] = [[tag, False, 48] for tag in range(4)]
        self.samples[43]["units"] = [[tag, False, 48] for tag in (4, 5)]
        self.game = {
            "born": [[42, 2, "SiegeTankSieged", 41, 108], [42, 2, "Marine", 40, 104]],
            "kills": [],
            "siege_fire": [],
        }

    def test_staggered_spawn_and_contact_in_fog(self):
        self.assertEqual(self.spec["front"][-1]["tick"], 168)
        troops, result = review(self.samples, self.spec, self.game, 1)
        self.assertEqual(troops, set(range(6)))
        self.assertIsNone(result["first_contact"])
        self.assertIsNone(result["tank_lost_at"])
        self.assertEqual(result["largest_volley"], 0)
        for t, cell in [(60, 0), (96, 2)]:
            self.samples[t // 4].update(
                units=[[11, True, 32]], enemy_cells=[[11, cell]]
            )
        self.game["kills"].append([101, 2, "SiegeTankSieged"])
        _, result = review(self.samples, self.spec, self.game, 1)
        self.assertEqual(
            (
                result["first_contact"],
                result["first_visible_cell"],
                result["tank_lost_at"],
            ),
            (60, 96, 101),
        )

    def test_wrong_wave_rejected_even_when_total_matches(self):
        self.samples[11]["units"].append(self.samples[43]["units"].pop())
        with self.assertRaisesRegex(ValueError, "count at 40"):
            review(self.samples, self.spec, self.game, 1)

    def test_displaced_or_duplicate_defender_rejected(self):
        for i in [0, 1]:
            born = self.game["born"]
            for replacement in [[], [born[i], born[i]], [[42, 2, born[i][2], 90, 90]]]:
                with self.assertRaisesRegex(ValueError, "missing or displaced"):
                    review(
                        self.samples,
                        self.spec,
                        dict(self.game, born=[born[1 - i], *replacement]),
                        1,
                    )
