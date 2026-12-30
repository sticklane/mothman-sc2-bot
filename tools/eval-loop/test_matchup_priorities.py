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

    def test_rolling_windows_keep_history_and_exclude_older_games(self):
        rows = [
            game(i, result="win" if i > 75 else "loss")
            | {"at": f"{i:04}", "after_upload": i == 100}
            for i in range(101)
        ]
        rows.reverse()
        rated = {str(g["id"]): g for g in rows}
        scores = priority.rolling(rows, rated)["Mothman-X2"]["scores"]
        for n in (25, 50, 100):
            self.assertEqual(scores[str(n)], priority.estimate(rows[:n])["elo"])
        self.assertEqual(
            priority.priorities(rows)["Mothman-X2"]["cells"]["T"]["games"], 1
        )
        del rated["70"]
        self.assertEqual(
            priority.rolling(rows, rated)["Mothman-X2"]["scores"], {"25": scores["25"]}
        )

    def test_reuse_opponent_rating_across_deployments(self):
        old = game()
        before = old | {"after_upload": False}
        del before["elo"]
        result = priority.join(None, [before], {"1": old})
        self.assertEqual(result["1"]["elo"], 1700)
        self.assertFalse(result["1"]["after_upload"])
        self.assertEqual(priority.priorities(result.values()), {})
        self.assertFalse(
            priority.join(None, [before | {"opp": "B"}], {"1": old}, cached_only=True)
        )

    def test_rolling_panel_short_sample_survives_changed_upload(self):
        stamp = "2026-12-24T00:00:00Z"
        row = game() | {"at": stamp, "bot": "Mothman-XR"}
        rated = {"1": row}
        report = {
            "at": stamp,
            "games": rated,
            "rolling": priority.rolling([row], rated),
            "uploads": {row["bot"]: stamp},
        }
        bot = {"name": row["bot"], "elo": 1535, "updated": stamp}
        score = str(priority.estimate([row])["elo"]) + " (1)"
        self.assertEqual(priority.rolling_panel(report, [bot]).count(score), 2)
        page = priority.rolling_panel(
            report, [bot | {"updated": "2026-12-25T00:00:00Z"}]
        )
        self.assertEqual(page.count(score), 1)
        self.assertIn("Last 100", page)

    def test_expanded_dashboard_rolls_forward_without_changing_training_priority(self):
        import scorecard

        with TemporaryDirectory() as folder:
            root = Path(folder)
            review = root / "replay-review-test"
            runtime = root / "eval-loop/runtime"
            ratings = runtime / "ratings"
            review.mkdir()
            ratings.mkdir(parents=True)
            stamp = "2026-12-24T01:00:00+00:00"
            roster = {
                name: {
                    "version": version,
                    "active": True,
                    "elo": 1500,
                    "uploaded_at": stamp,
                }
                for name, version in scorecard.REPLAY_ENTRIES.items()
            }
            coverage = {
                "bots": roster,
                "updated_at": stamp,
                "since": "2026-12-23T00:00:00Z",
                "expected": [[1, "Mothman-XR"]],
            }
            (review / "coverage.json").write_text(json.dumps(coverage))
            event = {
                "id": 1,
                "name": "Mothman-XR",
                "version": "vr",
                "enemy": "A",
                "race": "P",
                "matchup": "PvT",
                "time": "2026-12-24T00:00:00Z",
                "outcome": "LOSS",
                "reason": "PLAYER2WIN",
                "delta": -4,
            }
            (review / "all-events.json").write_text(json.dumps([event]))
            bots = [
                {
                    "name": name,
                    "active": True,
                    "engine": engine,
                    "elo": 1500,
                    "updated": stamp,
                }
                for name, engine in scorecard.ENGINES.items()
            ]
            current = ratings / "current.json"
            current.write_text(
                json.dumps({"at": "2026-12-24T02:00:00+00:00", "bots": bots})
            )
            with patch.object(
                priority, "lookup", return_value={"A": {1: (1700, 4, "WIN")}}
            ):
                priority.refresh(review, None, lambda p, d: p.write_text(json.dumps(d)))
            report = priority.current_report(scorecard.replay_snapshot(root))
            self.assertEqual(report["entries"], {})
            self.assertEqual(report["rolling"]["Mothman-XR"]["count"], 1)
            self.assertEqual(
                report["rolling_matchups"]["cohorts"]["rust"]["PvT"]["count"], 1
            )
            self.assertEqual(
                report["rolling_matchups"]["by_bot"]["Mothman-XR"]["T"]["count"], 1
            )
            ladder_html = scorecard.ladder(runtime)
            self.assertIn("Synthetic Elo across releases", ladder_html)
            self.assertIn("Synthetic Elo by matchup across releases", ladder_html)
            self.assertIn("Per-bot rolling synthetic Elo by opponent race", ladder_html)
            current.unlink()
            page = scorecard.ladder(runtime)
            self.assertIn("0 of 16 entries", page)
            self.assertIn("<th>Timing</th>", page)
            self.assertIn("<th>Greedy Macro</th>", page)
            self.assertIn("<th>Cheese</th>", page)

    def test_rolling_matchups_cohorts_windows_and_missing_pregame_ratings(self):
        rows = []
        # 30 Mothman-P PvT games (newest 15 wins, older 15 losses) + 10 Mothman-PR PvT wins
        # + 5 Mothman-X games rolled as PvZ + 12 Mothman-P2 PvT (Rust Greedy Macro)
        # + 8 Mothman-PC PvT (Rust Cheese/Timing) + 20 historical Racket Mothman-P2 PvT losses.
        for i in range(30):
            rows.append(
                game(
                    100 + i,
                    mu="PvT",
                    elo=1600,
                    result="win" if i >= 15 else "loss",
                )
                | {
                    "bot": "Mothman-P",
                    "at": f"2026-12-20T00:{i:02d}:00Z",
                    "after_upload": False,
                }
            )
        for i in range(10):
            rows.append(
                game(200 + i, mu="PvT", elo=1600, result="win")
                | {
                    "bot": "Mothman-PR",
                    "at": f"2026-12-20T01:{i:02d}:00Z",
                    "after_upload": i == 9,
                }
            )
        for i in range(5):
            rows.append(
                game(300 + i, mu="PvZ", elo=1550, result="win")
                | {
                    "bot": "Mothman-X",
                    "at": f"2026-12-20T02:{i:02d}:00Z",
                    "after_upload": False,
                }
            )
        for i in range(12):
            rows.append(
                game(350 + i, mu="PvT", elo=1600, result="win")
                | {
                    "bot": "Mothman-P2",
                    "engine": "rust",
                    "at": f"2026-12-20T03:{i:02d}:00Z",
                    "after_upload": False,
                }
            )
        for i in range(8):
            rows.append(
                game(380 + i, mu="PvT", elo=1600, result="win")
                | {
                    "bot": "Mothman-PC",
                    "engine": "rust",
                    "at": f"2026-12-20T04:{i:02d}:00Z",
                    "after_upload": False,
                }
            )
        for i in range(20):
            rows.append(
                game(400 + i, mu="PvT", elo=1600, result="loss")
                | {
                    "bot": "Mothman-P2",
                    "engine": "racket",
                    "at": f"2026-12-20T00:{i:02d}:00Z",
                    "after_upload": False,
                }
            )
        rated = {str(g["id"]): g for g in rows}
        rm = priority.rolling_matchups(rows, rated)

        # Cohort counts (all 4 Rust playstyle pools + preserved historical Racket control)
        self.assertEqual(rm["cohorts"]["rust"]["PvT"]["count"], 60)
        self.assertEqual(rm["cohorts"]["rust_standard"]["PvT"]["count"], 30)
        self.assertEqual(rm["cohorts"]["rust_timing"]["PvT"]["count"], 10)
        self.assertEqual(rm["cohorts"]["rust_macro_greed"]["PvT"]["count"], 12)
        self.assertEqual(rm["cohorts"]["rust_cheese"]["PvT"]["count"], 8)
        self.assertEqual(rm["cohorts"]["racket_control"]["PvT"]["count"], 20)
        self.assertEqual(rm["cohorts"]["rust"]["PvZ"]["count"], 5)
        self.assertEqual(rm["cohorts"]["rust"]["P"]["count"], 65)
        self.assertEqual(rm["cohorts"]["rust_standard"]["P"]["count"], 35)

        # Exact MLE parity with estimate() on ordered slices
        rust_pvt = sorted(
            [
                g
                for g in rows
                if g.get("engine") != "racket"
                and g["bot"] in ("Mothman-P", "Mothman-PR", "Mothman-P2", "Mothman-PC")
                and g["mu"] == "PvT"
            ],
            key=lambda g: (g["at"], g["id"]),
            reverse=True,
        )
        for n in (15, 25, 50):
            self.assertEqual(
                rm["cohorts"]["rust"]["PvT"]["scores"][str(n)],
                priority.estimate(rust_pvt[:n])["elo"],
            )
        self.assertEqual(
            rm["cohorts"]["rust"]["PvT"]["scores"]["all"],
            priority.estimate(rust_pvt)["elo"],
        )
        # Rust PvT outperforms historical Racket control PvT
        self.assertGreater(
            rm["cohorts"]["rust"]["PvT"]["scores"]["all"],
            rm["cohorts"]["racket_control"]["PvT"]["scores"]["all"],
        )

        # Per-bot rolling survives after_upload=False
        p_vs_t = rm["by_bot"]["Mothman-P"]["T"]
        self.assertEqual(p_vs_t["count"], 30)
        self.assertGreater(p_vs_t["scores"]["15"], p_vs_t["scores"]["25"])
        self.assertEqual(rm["by_bot"]["Mothman-X"]["Z"]["count"], 5)

        # Never skip missing pregame ratings: remove 20th newest rust PvT game (index 19)
        missing_id = str(rust_pvt[19]["id"])
        rated_gap = {k: v for k, v in rated.items() if k != missing_id}
        rm_gap = priority.rolling_matchups(rows, rated_gap)
        pvt_scores = rm_gap["cohorts"]["rust"]["PvT"]["scores"]
        self.assertIn("15", pvt_scores)
        self.assertNotIn("25", pvt_scores)
        self.assertNotIn("50", pvt_scores)
        self.assertNotIn("all", pvt_scores)

        # Panel rendering and backward compatibility
        self.assertEqual(priority.matchup_rolling_panel({"at": "2026-12-20T03:00:00Z"}), "")
        html_ok = priority.matchup_rolling_panel(
            {"at": "2026-12-20T03:00:00Z", "rolling_matchups": rm}
        )
        self.assertIn("Synthetic Elo by matchup across releases", html_ok)
        self.assertIn("Protoss (P)", html_ok)
        self.assertIn("Greedy Macro", html_ok)
        self.assertIn("<th>Cheese</th>", html_ok)
        self.assertIn("<th>Timing</th>", html_ok)
        self.assertIn("Rust-Ctrl", html_ok)
        self.assertIn("Per-bot rolling synthetic Elo by opponent race", html_ok)
        delta = (
            rm["cohorts"]["rust"]["PvT"]["scores"]["all"]
            - rm["cohorts"]["racket_control"]["PvT"]["scores"]["all"]
        )
        self.assertIn(f"<td>{delta:+d}</td>", html_ok)

        # Pure 16-Rust snapshot (no historical Racket games) hides Racket Control column cleanly.
        rust_only_rows = [g for g in rows if g.get("engine") != "racket"]
        rm_rust_only = priority.rolling_matchups(rust_only_rows, rated)
        self.assertNotIn("racket_control", rm_rust_only["cohorts"])
        html_rust_only = priority.matchup_rolling_panel(
            {"at": "2026-12-20T05:00:00Z", "rolling_matchups": rm_rust_only}
        )
        self.assertNotIn("Rust-Ctrl", html_rust_only)
        self.assertIn("Greedy Macro", html_rust_only)
        self.assertIn("<th>Cheese</th>", html_rust_only)
        self.assertIn("<th>Timing</th>", html_rust_only)

        html_gap = priority.matchup_rolling_panel(
            {"at": "2026-12-20T03:00:00Z", "rolling_matchups": rm_gap}
        )
        self.assertIn("Incomplete", html_gap)
