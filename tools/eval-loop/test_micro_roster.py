import unittest

from micro_roster import audit, collect, comparison, markdown


def row(sha, order, actor=74, foe=105, distance=3, action=0, vote=1, matchup="PvZ"):
    return [
        sha,
        "test",
        matchup,
        0,
        1,
        order,
        actor,
        foe,
        0,
        [distance / 12],
        action,
        vote,
    ]


class RosterAuditTests(unittest.TestCase):
    def test_matching_uses_rust_cell_mix_without_rescaling_group_votes(self):
        pro = [
            row("a", 1, action=1),
            row("a", 2, action=1),
            row("b", 1, action=1),
            row("a", 3, distance=6, action=3),
            row("a", 4, distance=6, action=3),
            row("b", 2, distance=6, action=3),
        ]
        rust = [
            row("c", 1, vote=0.25),
            row("c", 1, actor=73, vote=0.75),
            row("d", 1, distance=6, vote=0.75),
            row("d", 1, actor=73, distance=6, vote=0.25),
            row("e", 1, distance=10),
        ]
        left, right = collect(pro), collect(rust)
        keys = sorted(k for k in left.keys() | right.keys() if k[1] == 74)
        result = comparison(keys, left, right)
        self.assertEqual(result["matched_contexts"], 2)
        self.assertEqual(result["matched_rust"]["votes"], 1)
        self.assertEqual(result["matched_rust"]["shares"]["target"], 1)
        self.assertEqual(result["pro_reweighted_shares"]["attack"], 0.25)
        self.assertEqual(result["pro_reweighted_shares"]["back"], 0.75)
        self.assertEqual(result["matched_pro_support"]["games"], 2)
        self.assertEqual(result["matched_pro_support"]["commands"], 6)
        self.assertEqual(result["rust_vote_coverage"], 0.5)
        self.assertEqual(result["flags"]["no_pro"], 1)
        self.assertEqual(result["flags"]["matched_low_rust_support"], 2)

    def test_sparse_and_absent_contexts_remain_visible(self):
        pro = [
            row("a", 1, action=1),
            row("a", 2, action=1),
            row("b", 1, action=1),
            row("b", 2, foe=9, action=1),
            row("b", 3, actor=83),
        ]
        rust = [row("c", 1, foe=9), row("c", 2), row("c", 3, actor=73, matchup="PvP")]
        result = audit(
            pro, rust, {74: "Stalker", 83: "Immortal"}, {73, 74, 83, 77}, {82}
        )
        pvz = result["races"]["P"]["matchups"]["PvZ"]["actors"]
        self.assertEqual(pvz["74"]["flags"]["pro_below_match_threshold"], 1)
        self.assertEqual(
            pvz["74"]["contexts"][0]["status"], "pro_below_match_threshold"
        )
        self.assertEqual(pvz["74"]["rust_vote_coverage"], 0.5)
        self.assertIsNone(pvz["83"]["rust_vote_coverage"])
        self.assertEqual(pvz["83"]["flags"]["no_rust_rows"], 1)
        self.assertEqual(pvz["73"]["flags"]["no_pro_rows"], 1)
        self.assertEqual(pvz["73"]["flags"]["no_rust_rows"], 1)
        self.assertEqual(result["unobserved_eligible"], {"77": "Unit 77"})
        result["pro_split"] = "test"
        self.assertIn("Stalker", markdown(result))

    def test_rejects_reused_replays_or_extra_command_weight(self):
        with self.assertRaisesRegex(ValueError, "share a replay"):
            audit([row("a", 1)], [row("a", 2)], {}, set(), set())
        with self.assertRaisesRegex(ValueError, "one vote per command"):
            collect([row("a", 1, vote=0.75), row("a", 1, vote=0.5)])


if __name__ == "__main__":
    unittest.main()
