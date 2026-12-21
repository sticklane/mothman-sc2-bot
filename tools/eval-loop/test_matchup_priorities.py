import json
import unittest
from datetime import UTC, datetime
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import matchup_priorities as priority


def game(mid=1, mu="PvT", opp="A", elo=1700, result="loss"):
    return {
        "bot": "Mothman-X2",
        "mu": mu,
        "after_upload": True,
        "id": mid,
        "delta": -4,
        "opp": opp,
        "elo": elo,
        "result": result,
    }


class MatchupTests(unittest.TestCase):
    def test_score_gap_accounts_for_frequency_and_opponent_strength(self):
        cases = [
            game(1, "PvP", elo=1200),
            game(2, opp="B"),
            game(3, opp="C"),
            game(4, opp="D"),
            game(5, "PvZ", result="tie"),
            game(6, "TvP", result="win"),
            game(7) | {"after_upload": False},
        ]
        out = priority.priorities(cases)
        self.assertEqual(set(out), {"Mothman-X2", "Mothman-X2/P", "Mothman-X2/T"})
        p = out["Mothman-X2/P"]
        self.assertEqual(p["order"], ["T", "P", "Z"])
        self.assertLess(p["cells"]["P"]["elo"], p["cells"]["T"]["elo"])
        self.assertEqual(p["cells"]["T"]["gap"], 1.5)
        self.assertEqual(p["cells"]["Z"], {"elo": 1700, "games": 1, "gap": 0.0})
        self.assertEqual(p["alternatives"], [])
        self.assertIn("vs T", priority.panel(out))

    def test_fragile_lead_and_passing_drill_are_skipped(self):
        cases = [
            game(1, "PvP"),
            game(2, opp="B"),
            game(3, opp="B"),
            game(4, "PvZ", result="win"),
        ]
        out = priority.priorities(cases)
        self.assertEqual(out["Mothman-X2/P"]["alternatives"], ["P"])
        items = {
            "a": {
                "match": "PvT",
                "games": 3,
                "practice_history": {"retest": True, "last": "02"},
            }
        }
        self.assertIsNone(priority.supplement(out, items, {"a"}))
        out = priority.priorities(cases + [game(5, opp="D"), game(6, opp="E")])
        self.assertIsNone(priority.supplement(out, items, set()))
        self.assertEqual(priority.supplement(out, items, {"a"}), ("a", 2.0))
        items["a"]["practice_history"]["retest"] = False
        self.assertIsNone(priority.supplement(out, items, {"a"}))

    def test_reverse_result_order_and_reject_page_drift(self):
        def page(mid, d, more, rating=1450):
            match = {
                "databaseId": mid,
                "result": {"created": f"2026-12-01T00:0{mid}:00Z"},
            }
            return {
                "competitionParticipations": {
                    "edges": [
                        {"node": {"elo": rating, "competition": {"databaseId": 38}}}
                    ]
                },
                "matchParticipations": {
                    "edges": [
                        {"node": {"match": match, "eloChange": d, "result": "WIN"}}
                    ],
                    "pageInfo": {"hasNextPage": more},
                },
            }

        a, b = page(1, 4, True), page(2, 7, False)
        self.assertEqual(priority.pregame([a, b])[1], (1439, 4, "WIN"))
        for pages in ([a], [a, a, b], [a, page(2, 7, False, 1451)]):
            with self.assertRaises(ValueError):
                priority.pregame(pages)

    def test_cache_requires_exact_evidence(self):
        g = game()
        raw = g.copy()
        del raw["elo"]
        self.assertEqual(priority.join(None, [raw], {"1": g}), {"1": g})
        with patch.object(
            priority, "lookup", return_value={"A": {1: (1700, 4, "WIN")}}
        ):
            for change in ({"result": "win"}, {"delta": -3}):
                with self.assertRaises(ValueError):
                    priority.join(None, [raw | change], {"1": g})

    def test_stale_refresh_and_replaced_upload_disable_supplement(self):
        with TemporaryDirectory() as folder:
            p = Path(folder) / "coverage.json"
            stamp = datetime.now(UTC)
            doc = {
                "at": stamp.isoformat(),
                "uploads": {"P": "a"},
                "entries": {"P": {}},
                "target": 1700,
            }
            p.with_name("matchup-priorities.json").write_text(json.dumps(doc))

            def read(at, version):
                return priority.current(
                    (at, p, [{"name": "P", "updated": version}], {})
                )

            self.assertEqual(read(stamp, "a"), doc["entries"])
            self.assertEqual(read(stamp, "b"), {})
            self.assertEqual(read(datetime(2025, 1, 1, tzinfo=UTC), "a"), {})

    def test_rotate_stable_matchups_with_largest_gap_first(self):
        labels = {}
        items = {}
        for i, race in enumerate("PTZ"):
            labels["Mothman-" + race] = {
                "order": list("ZTP"),
                "alternatives": [],
                "cells": {"Z": {"gap": 3 - i}},
            }
            items[race] = {
                "match": race + "vZ",
                "games": 4,
                "practice_history": {"retest": True, "last": "a"},
            }
        selected = [
            priority.supplement(labels, items, set(items), n)[0] for n in range(4)
        ]
        self.assertEqual(selected, list("PTPZ"))
