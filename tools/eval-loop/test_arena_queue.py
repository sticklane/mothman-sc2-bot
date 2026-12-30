import unittest
from datetime import UTC, datetime, timedelta
from unittest.mock import patch

import arena_queue as q

NOW = datetime(2026, 12, 25, 19, tzinfo=UTC)
NAME = "Mothman-Z"


def age(h):
    return (NOW - timedelta(hours=h)).isoformat()


def match(mid, *, started=None, outcome=None, kind=None):
    return {
        "node": {
            "result": outcome,
            "resultCause": None,
            "match": {
                "databaseId": mid,
                "created": age(19),
                "started": started,
                "result": {"type": kind, "created": age(2)} if kind else None,
                "participant1": {"name": "enemy"},
                "participant2": {"name": NAME},
            },
        }
    }


def row(*edges, active=True):
    return {
        "name": NAME,
        "botZipUpdated": age(5),
        "competitionParticipations": {
            "edges": [
                {
                    "node": {
                        "elo": 1508,
                        "active": active,
                        "competition": {"databaseId": 38},
                    }
                }
            ]
        },
        "matchParticipations": {
            "pageInfo": {"hasNextPage": False},
            "edges": list(edges),
        },
    }


def status(*pages, threshold=24):
    return q.statuses(pages, NOW - timedelta(hours=48), NOW, threshold)


class Monitor(unittest.TestCase):
    def test_queue_predates_upload(self):
        v = status(
            row(match(20), match(10, started=age(7), outcome="WIN", kind="PLAYER2WIN"))
        )
        self.assertEqual(
            (
                v["action"],
                v["starts"],
                v["last_start_id"],
                v["oldest_queue_hours"],
                v["hours_without_start"],
            ),
            ("waiting_for_start", 0, 10, 19, 5),
        )
        self.assertFalse(v["alert"])

    def test_stale(self):
        self.assertEqual(
            status(row(match(7)), threshold=5)["action"], "check_arena_queue"
        )
        self.assertEqual(
            status(row(), threshold=5)["action"], "check_competition_schedule"
        )

    def test_inactive(self):
        self.assertEqual(
            status(row(match(1), active=False))["action"], "review_activation"
        )

    def test_unstarted_error(self):
        v = status(row(match(8, kind="INITIALIZATIONERROR")))
        self.assertEqual(v["action"], "inspect_match_result")
        self.assertFalse(v["queued"])

    def test_crash_role(self):
        self.assertFalse(
            status(row(match(3, started=age(4), kind="PLAYER1CRASH", outcome="WIN")))[
                "alert"
            ]
        )
        self.assertTrue(
            status(row(match(3, started=age(4), kind="PLAYER2CRASH", outcome="LOSS")))[
                "alert"
            ]
        )

    def test_finish_overlap(self):
        v = status(
            row(match(5, started=age(4), outcome="LOSS", kind="PLAYER1WIN")),
            row(match(5)),
        )
        self.assertEqual(v["action"], "active")
        self.assertFalse(v["queued"])

    def test_playing(self):
        v = status(row(match(4, started=age(1))), row(match(4)))
        self.assertEqual((v["action"], v["starts"]), ("playing", 1))

    def test_missing_roster(self):
        with (
            patch.object(q, "query", return_value={"bots": {"edges": []}}),
            self.assertRaises(ValueError),
        ):
            q.fetch(None, NOW)

    def test_changed_profile(self):
        with self.assertRaises(ValueError):
            status(row(), row(active=False))

    def test_rust_profiles(self):
        self.assertEqual(
            q.RUST,
            {"Mothman-" + race + s for race in "TPZX" for s in ("", "2", "C", "R")},
        )
