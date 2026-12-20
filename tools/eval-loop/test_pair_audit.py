import base64
import gzip
import unittest

from pair_audit import (
    attack_pairs,
    compare_kills,
    indexed_frames,
    opening_stop,
    outcome,
    peers,
    report_html,
)
from pair_drills import assessment, candidates


class ReportTests(unittest.TestCase):
    def test_compressed_report_round_trip(self):
        payload = '{"name":"</script>星"}'
        html = report_html(payload)
        self.assertNotIn(payload, html)
        encoded = html.split("atob('", 1)[1].split("')", 1)[0]
        self.assertEqual(gzip.decompress(base64.b64decode(encoded)), payload.encode())


def actor(tag, x, enemy=False, target=0, blip=False):
    return [
        tag,
        int(enemy),
        "Stalker" if enemy else "Marine",
        x,
        10,
        False,
        False,
        True,
        45,
        45,
        3,
        blip,
        0,
        None,
        [[23, target]],
    ]


class PairAuditTests(unittest.TestCase):
    def test_terminal_observation_is_never_imputed(self):
        self.assertEqual(opening_stop({0: {}, 16: {}}, 33), 32)
        self.assertEqual(opening_stop({0: {}, 16: {}}, 29), 29)
        for end in (48, 50000):
            with self.assertRaisesRegex(ValueError, "missing opening"):
                opening_stop({0: {}, 16: {}}, end)
        with self.assertRaisesRegex(ValueError, "missing opening"):
            opening_stop({}, 1)

    def test_unseen_targets_are_kept_separate_from_fights(self):
        bases = {"1": ["T", 33, 138], "2": ["P", 142, 33]}
        a = {
            "seed": 5,
            "map": "A",
            "opening": {},
            "spawn": [1],
            "first_contact": 36,
            "bases": bases,
        }
        b = dict(a, first_contact=None)
        self.assertEqual(assessment(a, b), ("missing contact", []))
        self.assertEqual(assessment(a, a), ("combat", []))
        self.assertEqual(
            assessment(a, dict(a, spawn=[2])), ("different starts", ["spawn"])
        )
        swapped = {"1": ["T", 142, 33], "2": ["P", 33, 138]}
        self.assertEqual(
            assessment(a, dict(a, bases=swapped)), ("different starts", ["bases"])
        )
        self.assertEqual(
            assessment(a, dict(a, bases={"1": bases["1"]})),
            ("missing starts", ["bases"]),
        )

    def test_joint_vision_is_strictly_prior_and_owner_checked(self):
        e = {
            "loop": 48,
            "kind": "kill",
            "side": 1,
            "tags": [10, 11],
            "source": "Marine",
            "target": "Stalker",
            "separation": [],
        }
        a = actor(10 + 2**32, 10)
        b = actor(11, 12, True)
        f = indexed_frames(
            [
                {"tick": i * 16, "units": v}
                for i, v in enumerate(
                    [
                        [a, actor(11, 12, True, blip=True)],
                        [a, b],
                        [a, actor(11, 12)],
                        [a, b],
                    ]
                )
            ]
        )
        (one,) = compare_kills([e], f, 1, 48)
        self.assertFalse(one["tracker"])
        self.assertFalse(one["same_tick"])
        self.assertEqual(one["last_seen"], 16)
        self.assertFalse(one["lost"])
        self.assertFalse(compare_kills([e], f, 1, 47))
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            indexed_frames([{"tick": 0, "units": [a, actor(10, 10)]}])
        with self.assertRaisesRegex(ValueError, "incomplete"):
            indexed_frames([{"tick": 16, "units": [a, b]}])

    def test_simultaneous_orders_include_ongoing_pairs_but_count_each_once(self):
        f = {0: {1: actor(1, 10, target=2), 2: actor(2, 13, True)}}
        f[16] = {
            **f[0],
            3: actor(3, 50, target=4),
            4: actor(4, 52, True),
            5: actor(5, 90, target=6),
            6: actor(6, 94, True),
            7: actor(7, 99, target=8),
            8: actor(8, 98, True, blip=True),
        }
        rows = list(attack_pairs(f, 2))
        self.assertEqual([len(r["centers"]) for r in rows], [1, 3, 3])
        self.assertEqual(rows[1]["our"], {"marine": 1})
        self.assertEqual(rows[1]["enemy"], {"stalker": 1})
        self.assertEqual(outcome(rows[1], {3: 128, 4: 260}, 240), "own")
        self.assertEqual(outcome(rows[1], {3: 128}, 239), "short")
        self.assertEqual(outcome(rows[1], {}, 240), "neither")

    def test_movement_is_separate_and_cannot_generate_a_direct_drill(self):
        (row,) = attack_pairs(
            {0: {1: actor(1, 10, target=2), 2: actor(2, 13, True)}}, 1
        )
        scene = dict(
            row,
            key="pro",
            players=["P", "T"],
            map="Map",
            patch="5",
            upgrades=[[], []],
            interaction={"tags": [11, 10], "kind": "near", "loop": 240, "side": 2},
        )
        groups = {("TvP", "field", ("marine", "stalker")): [scene]}
        self.assertFalse(peers(row, "TvZ", groups))
        self.assertFalse(peers(dict(row, role="raid"), "TvP", groups))
        row["peers"] = peers(row, "TvP", groups)
        self.assertEqual(row["peers"]["movement"]["tags"], [10, 11])
        games = [{"mid": 1, "attacks": [row]}]
        self.assertFalse(list(candidates(games)))
        scene["interaction"].update(kind="kill", side=1)
        row["peers"] = peers(row, "TvP", groups)
        first = list(candidates(games))
        self.assertEqual(len(first), 1)
        row["loss"] = "both"
        self.assertEqual(first, list(candidates(games)))
