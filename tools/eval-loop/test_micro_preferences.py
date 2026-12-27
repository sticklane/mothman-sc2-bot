import unittest

from micro_preferences import fit


def switch(actor=8, enemy=17, *, front="main", offset=0, left="target", right="attack"):
    return {
        "actor": actor,
        "nearest": enemy,
        "front": front,
        "offset": offset,
        "left": left,
        "right": right,
    }


def pair(origin, *, switches=None, left=10, right=3, fronts=("main",)):
    return {
        "origin": origin,
        "switches": [switch()] if switches is None else switches,
        "credited_fronts": fronts,
        "line_rewards": [
            {front: {"score": score} for front in ("main", "natural")}
            for score in (left, right)
        ],
    }


class MicroPreferencesTests(unittest.TestCase):
    def test_independent_support_survives_reversed_arms_and_is_sorted(self):
        a = pair("a")
        b = pair(
            "b", switches=[switch(left="attack", right="target")], left=2, right=10
        )
        c = pair("a", switches=[switch(3, 5)])
        d = pair("b", switches=[switch(3, 5)])
        self.assertEqual(
            fit([a, b, c, d], {"a": "train", "b": "train"}), [[3, 5, 2], [8, 17, 2]]
        )

    def test_repeats_do_not_vote_and_conflicting_origin_abstains(self):
        a, b, c = (pair(origin) for origin in ("a", "b", "c"))
        splits = {origin: "train" for origin in ("a", "b", "c")}
        self.assertEqual(fit([a, a, a], splits), [])
        conflict = pair("a", left=0, right=4)
        self.assertEqual(fit([a, a, b, c, conflict], splits), [[8, 17, 2]])

    def test_net_negative_votes_reduce_support_and_line_ties_abstain(self):
        a, b, c = (pair(origin) for origin in ("a", "b", "c"))
        splits = {origin: "train" for origin in ("a", "b", "c", "d")}
        negative = pair("c", left=0, right=4)
        tie = pair("d", left=8, right=8) | {"scores": [200, 0]}
        self.assertEqual(fit([a, b, negative, tie], splits), [])
        self.assertEqual(fit([a, b, c, tie], splits), [[8, 17, 3]])

    def test_requires_credited_unambiguous_initial_attack_switch(self):
        a = pair("a")
        alternatives = [
            pair("b", switches=[switch(offset=4)]),
            pair("b", switches=[switch(right="move")]),
            pair("b", switches=[switch(front="natural")]),
            pair("b", switches=[switch(), switch(19, 17, right="move")]),
            pair("b") | {"skip": "unverified_replay"},
            pair("b") | {"line_rewards": [{}, {}]},
        ]
        for alternative in alternatives:
            with self.subTest(alternative=alternative):
                self.assertEqual(
                    fit([a, alternative], {"a": "train", "b": "train"}), []
                )
        b = pair("b", switches=[switch(), switch(), switch(19, 17, front="natural")])
        self.assertEqual(fit([a, b], {"a": "train", "b": "train"}), [[8, 17, 2]])

    def test_only_explicit_training_origins_vote(self):
        pairs = [pair(origin) for origin in ("a", "b", "c", "d")]
        splits = {"a": "train", "b": "validation", "c": "test"}
        self.assertEqual(fit(pairs, splits), [])
