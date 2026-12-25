from unittest import TestCase

from sequence_comparison import aligned, anchors


def order(tick, victim=50, tags=(3, 7)):
    return tick, 1, tags, "target", victim, None


def extract(*commands, history=None, label="switch", digest="same"):
    keys = anchors(commands)
    rows = [[int(t), "marine", "roach", history or [], label] for t in keys["1"]]
    games = [
        {
            "side": 1,
            "digest": digest,
            "matchup": "TvZ",
            "split": "validation",
            "rows": rows,
        }
    ]
    return games, {digest: keys}


class Aligned(TestCase):
    def test_only_unique_orders_with_unchanged_actors_victim_and_label(self):
        before = extract(order(1), order(2), order(3), order(4), order(5), order(6))
        after = extract(
            order(1, tags=(7, 3)),
            order(2, 51),
            order(3, tags=(1,)),
            order(4),
            order(4),
            order(5, tags=()),
            order(6),
        )
        after[0][0]["rows"][-1][-1] = "quiet"
        sets = aligned(before, after)
        self.assertEqual([r[0] for r in sets["corrected"][0]["rows"]], [1])
        self.assertEqual([r[0] for r in sets["additional"][0]["rows"]], [2, 3, 4, 5, 6])
        self.assertEqual(sets["identical_inputs"], sets["corrected"])

    def test_history_can_change_but_never_leaks_across_decoders(self):
        before = extract(order(1), history=[[0]])
        after = extract(order(1), history=[[1]])
        sets = aligned(before, after)
        self.assertEqual(sets["original"][0]["rows"][0][3], [[0]])
        self.assertEqual(sets["corrected"][0]["rows"][0][3], [[1]])
        self.assertEqual(sets["identical_inputs"][0]["rows"], [])

    def test_changed_replay_is_rejected(self):
        with self.assertRaises(ValueError):
            aligned(extract(order(1)), extract(order(1), digest="other"))
