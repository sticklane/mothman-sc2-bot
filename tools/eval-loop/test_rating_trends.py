import unittest

from rating_trends import series, utc_time
from target_choices import summary

BOT = {
    "name": "Mothman-P",
    "engine": "rust",
    "updated": "2026-12-23T18:04:00Z",
    "elo": 1402,
}
CAPTURE = utc_time("2026-12-23T18:10:00Z")


def event(mid, start, end, delta):
    def time(m):
        return f"2026-12-23T18:{m:02d}:00Z"

    return {
        "node": {
            "result": "WIN" if delta == 4 else "TIE",
            "resultCause": "GAME_RULES",
            "eloChange": delta,
            "match": {
                "databaseId": mid,
                "started": time(start),
                "result": {"created": time(end)},
                "participant1": {"name": "Mothman-P"},
                "participant2": {"name": "Mothman-Z" if mid == 2 else "External"},
            },
        }
    }


def page(*rows, more=False):
    return {
        "name": "Mothman-P",
        "botZipUpdated": "2026-12-23T18:30:00Z",
        "competitionParticipations": {
            "edges": [
                {
                    "node": {
                        "competition": {"databaseId": 38},
                        "active": True,
                        "elo": 1406,
                    }
                }
            ]
        },
        "matchParticipations": {"edges": list(rows), "pageInfo": {"hasNextPage": more}},
    }


class RatingTests(unittest.TestCase):
    def test_inherited_games_and_simultaneous_starts(self):
        rows = [
            page(event(1, 2, 3, 4), event(2, 12, 43, 0), more=True),
            page(event(3, 31, 40, 4), event(4, 41, 44, None)),
        ]
        a = series(BOT, rows, CAPTURE)
        self.assertEqual([r["id"] for r in a["games"]], [3, 2])
        self.assertEqual([r["elo"] for r in a["games"]], [1406, 1406])
        self.assertEqual([r["after_upload"] for r in a["games"]], [True, False])
        self.assertEqual([r["internal"] for r in a["games"]], [False, True])

    def test_unranked_starts_at_seed(self):
        entry = BOT | {"elo": None, "seed_elo": 1402}
        self.assertEqual(
            series(entry, [page(event(2, 13, 14, 4))], CAPTURE)["start"], 1402
        )

    def test_reject_partial_and_duplicate_and_legacy_results(self):
        win = event(1, 20, 24, 4)
        for pages in (
            [page(win, more=True)],
            [page(win, win)],
            [page()],
            [page(win, event(2, 1, 14, 0))],
        ):
            with self.assertRaises(ValueError):
                series(BOT, pages, CAPTURE)


class ChoiceTests(unittest.TestCase):
    def test_repeated_clicks_and_point_attacks(self):
        base = {
            "sample": "order",
            "role": "ranged",
            "count": 3,
            "nearby": {"tank": 1, "marine": 4},
            "target_class": "local_ground",
            "kind": "target",
            "target": "tank",
            "at": 45,
            "side": 1,
            "id": "a",
        }
        output = summary(
            [
                base,
                base | {"at": 47},
                base | {"at": 12, "target": "marine"},
                base | {"id": "b"},
                base | {"id": "c", "count": 1},
                base | {"id": "d", "nearby": {"tank": 2}},
                base | {"kind": "attack", "near_point": True, "target_class": None},
            ]
        )
        tank = next(row for row in output if row["unit"] == "tank")
        self.assertEqual(
            (tank["chosen"], tank["direct"], tank["point_attacks"]), (3, 4, 1)
        )
        self.assertEqual((tank["first_choice"], tank["games"]), (1, 2))
        self.assertEqual(tank["others"], {"marine": 1})
