import unittest

from archive_casts import Support, comparisons, products


def product(tag, loop, side=2, spell="KD8Charge"):
    return {
        "loop": loop,
        "tags": [tag, 99],
        "side": side,
        "target": spell,
        "xy": [5, 8],
    }


class ArchiveCastTests(unittest.TestCase):
    def setUp(self):
        self.peer = {
            "key": "pro1",
            "side": 2,
            "tags": [7, 8],
            "loop": 480,
            "overlap": 1,
        }
        self.row = {
            "loop": 240,
            "xy": [2, 3],
            "bases": [2],
            "armies": [{}, {}],
            "patch": "4",
            "interaction": {
                "side": 1,
                "source": "Probe",
                "target": "Reaper",
                "loop": 270,
                "tags": [2, 262145],
                "kind": "kill",
            },
            "peers": {"recent": {"direct": self.peer}},
        }
        self.game = {
            "sha": "abc",
            "players": ["A", "Mothman-T"],
            "result": [2, 1],
            "sites": [self.row],
            "products": [product(262145, 480)],
            "end": 480,
        }

    def rows(self, end=720):
        casts = products({"products": [product(8, 600, 1)]})
        return list(comparisons(self.game, {"pro1": ("recent", 2025, end, casts)}))

    def test_target_caster_opposite_slots_and_inclusive_end(self):
        recent, old = self.rows()
        self.assertEqual((recent["status"], old["status"]), ("both", "unmatched"))
        self.assertEqual((recent["group"], recent["role"]), ("win", "defend"))
        self.assertEqual(recent["pro_product"]["loop"], 600)
        self.assertEqual(recent["local_product"]["loop"], 480)

    def test_wrong_owner_recycled_tag_and_adjacent_intervals(self):
        self.game["products"] = [
            product(262145, 240),
            product(262145, 481),
            product(262146, 260),
            product(262145, 290, 1),
        ]
        self.assertEqual(self.rows()[0]["status"], "pro_only")

    def test_partial_window_on_either_side(self):
        self.assertEqual(self.rows(end=719)[0]["status"], "short")
        self.game["end"] = 479
        self.assertEqual(self.rows()[0]["status"], "short")

    def test_many_targets_one_caster_keep_best_without_consulting_products(self):
        self.game["sites"].insert(
            0,
            dict(
                self.row,
                peers={"recent": {"direct": dict(self.peer, tags=[7, 9], overlap=0.8)}},
            ),
        )
        self.game["products"].extend([product(262145, 270), product(262145, 275)])
        recent, old = self.rows()
        self.assertEqual(recent["local_product"]["loop"], 270)
        self.assertEqual(recent["peer"]["tags"], [7, 8])
        self.assertIsNone(old["peer"])

    def test_movement_stays_separate_and_source_spells_do_not_substitute(self):
        event = dict(
            self.row["interaction"], source="Sentry", target="Drone", kind="near"
        )
        self.game["sites"].append(dict(self.row, interaction=event))
        self.game["products"].append(product(2, 350, 1, "ForceField"))
        rows = [
            r
            for r in self.rows()
            if r["evidence"] == "movement" and r["cohort"] == "recent"
        ]
        self.assertEqual(len(rows), 2)
        self.assertTrue(all(r["status"] == "unmatched" for r in rows))
        self.assertEqual(
            [r["spell"] for r in rows if r["local_product"]], ["ForceField"]
        )

    def test_same_reference_reused_across_games_is_one_pro_window(self):
        support = Support()
        example, _ = self.rows()
        support.add(example)
        support.add(dict(example, sha="game2"))
        support.add(dict(example, sha="game3", status="short"))
        result = support.summary()
        self.assertEqual(result["matched_games"], 2)
        self.assertEqual(result["pro_games"], 1)
        self.assertEqual(result["pro_windows"], 1)
        self.assertEqual(result["pro_windows_with_product"], 1)
        self.assertEqual(result["counts"], {"both": 2, "short": 1})
