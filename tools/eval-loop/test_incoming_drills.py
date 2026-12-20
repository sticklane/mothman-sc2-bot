import unittest
from collections import Counter, defaultdict
from pathlib import Path
from unittest.mock import patch

from archive_drills import pro_fields
from incoming_drills import additional, compare, defense_index
from incoming_pairs import contacts
from incoming_practice import practice
from test_pair_audit import actor


class IncomingTests(unittest.TestCase):
    def setUp(self):
        self.event = {"kind": "target", "loop": 50, "side": 2, "tags": [9, 5]}
        self.frames = {
            0: {5: actor(5, 10), 9: actor(9, 14, enemy=True, blip=True)},
            16: {5: actor(5, 10), 9: actor(9, 14, enemy=True)},
            32: {5: actor(5, 10, target=9), 9: actor(9, 14, enemy=True)},
            48: {5: actor(5, 11), 9: actor(9, 15, enemy=True)},
        }
        self.game = {
            "sha": "abc",
            "year": 2025,
            "bases": {"1": ["P"], "2": ["T"]},
            "sites": [
                {
                    "loop": 240,
                    "armies": [{"stalker": 1}, {"marine": 1}],
                    "bases": [],
                    "interaction": {
                        "side": 1,
                        "kind": "target",
                        "source": "Stalker",
                        "target": "Marine",
                        "tags": [80, 90],
                        "loop": 256,
                    },
                    "players": ["A", "B"],
                    "map": "Map",
                    "patch": "5.0.14",
                    "xy": [20, 20],
                    "upgrades": [["Blink"], ["Stimpack"]],
                }
            ],
        }

    def test_prior_frame_and_later_order_separated(self):
        counts = Counter()
        events = [self.event, dict(self.event, loop=51), dict(self.event, kind="kill")]
        target, casualty = contacts(self.frames, 1, 64, events, counts)
        self.assertEqual((target["loop"], target["return_order"]), (16, 32))
        self.assertEqual(target["tags"], [5, 9])
        self.assertEqual(target["pair"], ["marine", "stalker"])
        self.assertEqual(target["loss"], "short")
        self.assertEqual(casualty["kind"], "kill")
        self.assertEqual(counts["target_visible"], 2)

    def test_never_use_hidden_wrong_side_distant_or_future_units(self):
        self.frames[16][9][1] = 0
        self.frames[32][9][3] = 200
        for event in (
            dict(self.event, loop=48),
            dict(self.event, loop=65),
            dict(self.event, side=1),
        ):
            self.assertEqual(list(contacts(self.frames, 1, 64, [event], Counter())), [])

    def test_side_two_without_counterattack(self):
        (row,) = contacts(
            self.frames, 2, 64, [dict(self.event, side=1, loop=32)], Counter()
        )
        self.assertEqual(row["our"], {"marine": 1})
        self.assertIsNone(row["return_order"])

    def test_defending_side_rejoins_reversed_pro_tags_and_original_rosters(self):
        refs = [("abc", "recent")]
        view = {
            "mid": "local-1",
            "matchup": "TvP",
            "player": "Mothman",
            "opponent": "Other",
            "result": 2,
            "truncated": False,
            "counts": {},
            "rows": list(contacts(self.frames, 1, 64, [self.event], Counter())),
        }
        best = {}
        with (
            patch("incoming_drills.read", return_value=self.game),
            patch("archive_drills.read", return_value=self.game),
        ):
            index = defense_index(Path("."), refs)
            (row,) = compare(view, index, best, defaultdict(Counter))
            self.assertEqual(row["peers"]["recent"]["direct"]["side"], 2)
            peer, local = next(pro_fields(Path("."), refs, best, defender=True))
            self.assertEqual((peer["side"], peer["tags"]), (2, [90, 80]))
            self.assertEqual(peer["upgrades"][peer["side"] - 1], ["Stimpack"])
            self.assertEqual(local["tags"], [5, 9])
            view["rows"][0]["kind"] = "kill"
            self.assertFalse(list(compare(view, index, {}, defaultdict(Counter))))

    def test_exclude_nearby_location_only_on_the_same_side_and_tick(self):
        peer = {"key": "proabc", "side": 1, "loop": 400, "xy": [10, 10]}
        candidates = [
            dict(peer, xy=[41, 10]),
            dict(peer, xy=[42, 10]),
            dict(peer, side=2),
            dict(peer, loop=640),
        ]
        kept = additional([(x, {}) for x in candidates], [{"reference": {"pro": peer}}])
        self.assertEqual([p for p, _ in kept], candidates[1:])

    def test_practice_counts_games_and_keeps_pro_sources_distinct(self):
        def drill(key, t):
            peer = {
                "key": key,
                "side": 1,
                "loop": t,
                "tags": [1, 2],
                "cohort": "recent",
            }
            return {
                "id": str(t),
                "reference": {"pro": peer},
                "our_race": "Terran",
                "enemy_race": "Zerg",
            }

        def hit(d, mid, result):
            return {
                "mid": mid,
                "role": "field",
                "group": result,
                "peers": {"recent": {"direct": d["reference"]["pro"]}},
            }

        a, b, c = drill("one", 240), drill("one", 480), drill("two", 720)
        rows = [hit(a, "aa-1", "win")] * 10 + [
            hit(a, "aa-2", "win"),
            hit(a, "bb-1", "dummy"),
            hit(b, "cc-1", "loss"),
            hit(b, "dd-1", "loss"),
            hit(c, "ee-1", "win"),
        ]
        picks = list(practice([a, b, c], rows, "recent", 3))
        self.assertEqual(
            [(d["id"], s["games"]) for d, s in picks], [("480", 2), ("720", 1)]
        )
        self.assertEqual(list(practice([a, b, c], rows, "2024", 3)), [])
