"""Promotion exposure counts use real listing and replay parsing on local fixtures."""

import json
import unittest
from datetime import UTC, datetime, timedelta
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import ladder_exposure
from scorecard import ENTRIES, REPLAY_ENTRIES

NOW = datetime(2026, 12, 17, 12, 0, tzinfo=UTC)


class ExposureTest(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        arena = Path(tmp.name)
        self.runtime = arena / "eval-loop/runtime"
        self.runtime.mkdir(parents=True)
        self.folder = arena / "replay-review-complete"
        self.folder.mkdir()
        self.coverage = self.folder / "coverage.json"
        self.events = self.folder / "all-events.json"
        self.listing = {
            "updated_at": NOW.isoformat(),
            "since": "2026-12-16T00:00:00Z",
            "bots": {
                name: {
                    "active": True,
                    "version": version,
                    "elo": 1500,
                    "uploaded_at": "2026-12-17T10:00:00Z",
                }
                for name, version in ENTRIES.items()
            },
            "listing_regressions": [],
            "pending": [{"id": 222, "name": "Mothman-XC", "status": "in_progress"}],
        }
        self.games = []
        for name, version in ENTRIES.items():
            race = name[8].replace("X", "Z")
            self.games.append(
                {
                    "id": len(self.games) + 1,
                    "name": name,
                    "version": version,
                    "enemy": "visitor",
                    "race": race,
                    "matchup": race + "vT",
                    "time": "2026-12-17T11:30:00+01:00",
                    "delta": -6,
                    "outcome": "LOSS",
                    "reason": "PLAYER2WIN",
                }
            )
        self.save()

    def save(self):
        self.listing.update(
            expected=[[g["id"], g["name"]] for g in self.games],
            matches=len({g["id"] for g in self.games}),
            perspectives=len(self.games),
        )
        self.coverage.write_text(json.dumps(self.listing))
        self.events.write_text(json.dumps(self.games))

    def check(self, minimum=1, now=NOW, **options):
        return ladder_exposure.evaluate(
            self.runtime, minimum=minimum, now=now, **options
        )

    def test_ten_verified_results_per_entry_allow_promotion_even_when_all_lost(self):
        self.games = [
            g | {"id": g["id"] + 100 * i} for g in self.games for i in range(10)
        ]
        self.save()
        result = ladder_exposure.evaluate(self.runtime, now=NOW)
        self.assertEqual(result["counts"], dict.fromkeys(ENTRIES, 10))
        self.assertEqual(result["reasons"], [])
        self.assertTrue(result["eligible"])

    def test_all_entries_are_required_even_if_other_entries_have_more_games(self):
        self.assertTrue(self.check()["eligible"])
        result = ladder_exposure.evaluate(self.runtime, now=NOW)
        self.assertFalse(result["eligible"])
        self.assertEqual(result["counts"], dict.fromkeys(ENTRIES, 1))
        self.games.extend(g | {"id": i + 100} for i, g in enumerate(self.games[:-1]))
        self.games.append(self.games[0] | {"id": 500})
        self.save()
        result = self.check(minimum=2)
        self.assertFalse(result["eligible"])
        self.assertEqual(result["counts"]["Mothman-XC"], 1)
        self.assertIn("Mothman-XC", result["reasons"][0])

    def test_complete_refresh_can_also_include_rush_entries(self):
        for name in REPLAY_ENTRIES.keys() - ENTRIES.keys():
            self.listing["bots"][name] = self.listing["bots"]["Mothman-Z"] | {
                "version": "vr",
            }
        self.games.append(
            next(g for g in self.games if g["name"] == "Mothman-Z")
            | {"id": 222, "name": "Mothman-ZR", "version": "vr"}
        )
        self.save()
        result = self.check()
        self.assertTrue(result["eligible"])
        self.assertEqual(result["counts"], dict.fromkeys(ENTRIES, 1))
        self.assertEqual(result["uploads"].keys(), ENTRIES.keys())

    def test_before_and_simultaneous_starts_and_self_play_do_not_count(self):
        self.listing["bots"]["Mothman-P"]["uploaded_at"] = "2026-12-17T10:30:00Z"
        self.games.append(self.games[0] | {"id": 222, "time": "2026-12-17T09:30:00Z"})
        self.games.append(self.games[0] | {"id": 223, "enemy": "Mothman-X"})
        self.save()
        result = self.check()
        self.assertFalse(result["eligible"])
        self.assertEqual(result["counts"]["Mothman-P"], 0)
        self.assertEqual(result["counts"]["Mothman-X"], 1)
        self.assertEqual(result["uploads"]["Mothman-P"], "2026-12-17T10:30:00+00:00")

    def test_stale_future_or_unverifiable_timestamps(self):
        self.assertFalse(self.check(now=NOW + timedelta(minutes=31))["eligible"])
        self.assertTrue(
            self.check(now=NOW + timedelta(minutes=31), max_age_seconds=3600)[
                "eligible"
            ]
        )
        self.assertFalse(self.check(now=NOW - timedelta(seconds=1))["eligible"])
        self.assertFalse(self.check(now=NOW.replace(tzinfo=None))["eligible"])
        for value in (False, 0, -1, "10"):
            self.assertFalse(self.check(minimum=value)["eligible"])
        self.listing["bots"]["Mothman-PC"]["uploaded_at"] = None
        self.save()
        self.assertFalse(self.check()["eligible"])

    def test_newer_incomplete_refresh_blocks_old_complete_snapshot(self):
        path = self.folder.parent / "replay-review-newer"
        path.mkdir()
        data = self.listing | {
            "bots": {},
            "updated_at": (NOW + timedelta(seconds=1)).isoformat(),
        }
        (path / "coverage.json").write_text(json.dumps(data))
        self.assertFalse(self.check(now=NOW + timedelta(seconds=2))["eligible"])

    def test_missing_or_corrupt_data_and_incomplete_listings(self):
        self.events.unlink()
        self.assertFalse(self.check()["eligible"])
        self.events.write_text("{")
        self.assertFalse(self.check()["eligible"])
        self.save()
        self.listing["expected"].append([888, "Mothman-P"])
        self.coverage.write_text(json.dumps(self.listing))
        self.assertFalse(self.check()["eligible"])
        self.listing["listing_regressions"] = [{"name": "Mothman-P", "id": 1}]
        self.save()
        self.assertFalse(self.check()["eligible"])
        self.coverage.unlink()
        self.assertFalse(self.check()["eligible"])

    def test_invalid_and_conflicting_results_are_not_ignored(self):
        self.games.append(self.games[0] | {"id": 888, "reason": "CRASH"})
        self.save()
        self.assertFalse(self.check()["eligible"])
        self.games[-1] = self.games[0] | {"outcome": "WIN"}
        self.save()
        self.assertFalse(self.check()["eligible"])

    def test_timeout_requires_replay_and_never_counts_as_exposure(self):
        game = self.games[0]
        ours = (game["name"], game["race"])
        visitor = ("visitor", "T")
        record = game | {"id": 888, "reason": "PLAYER1TIMEOUT", "outcome": "WIN"}
        self.games.append(record)
        self.save()
        self.assertFalse(self.check()["eligible"])
        replay = self.folder / "888.SC2Replay"
        replay.write_bytes(b"invalid")
        self.assertFalse(self.check()["eligible"])
        with patch("performance._replay_players") as players:
            players.return_value = [(*visitor, 2), (*ours, 1)]
            self.assertTrue(self.check()["eligible"])
            self.assertEqual(self.check()["counts"][game["name"]], 1)
            for alternative in (
                {"reason": "PLAYER2TIMEOUT"},
                {"outcome": "LOSS"},
                {"outcome": "TIE"},
                {"enemy": "different"},
                {"time": "bad"},
                {"version": "unknown"},
                {"reason": "CRASH"},
            ):
                with self.subTest(alternative=alternative):
                    self.games[-1] = record | alternative
                    self.save()
                    self.assertFalse(self.check()["eligible"])
            players.return_value = [(*visitor, 1), (*ours, 2)]
            self.games[-1] = record | {"reason": "PLAYER2TIMEOUT", "outcome": "LOSS"}
            self.save()
            self.assertTrue(self.check()["eligible"])
            self.games.remove(game)
            self.save()
            self.assertFalse(self.check()["eligible"])

    def test_opponent_crash_requires_matching_replay_and_never_counts(self):
        game = self.games[0]
        winner = (game["name"], game["race"], 1)
        loser = ("visitor", "T", 2)
        record = game | {
            "id": 889,
            "outcome": "WIN",
            "reason": "PLAYER1CRASH",
            "delta": 4,
        }
        self.games.append(record)
        self.save()
        self.assertFalse(self.check()["eligible"])
        replay = self.folder / "889.SC2Replay"
        replay.write_bytes(b"invalid")
        self.assertFalse(self.check()["eligible"])
        with patch("performance._replay_players") as players:
            for reason, order in (
                ("PLAYER1CRASH", [loser, winner]),
                ("PLAYER2CRASH", [winner, loser]),
            ):
                self.games[-1] = record | {"reason": reason}
                self.save()
                players.return_value = order
                result = self.check()
                self.assertTrue(result["eligible"], result["reasons"])
                self.assertEqual(result["counts"][game["name"]], 1)
                for wrong in (order[::-1], [], [winner, winner]):
                    players.return_value = wrong
                    self.assertFalse(self.check()["eligible"])
            players.return_value = [loser, winner]
            for change in (
                {"outcome": "TIE"},
                {"reason": "CRASH"},
                {"enemy": "other"},
                {"matchup": game["race"] + "vZ"},
            ):
                self.games[-1] = record | change
                self.save()
                self.assertFalse(self.check()["eligible"])
            self.games[-1] = record
            self.games.remove(game)
            self.save()
            self.assertFalse(self.check()["eligible"])

    def test_interruption_cannot_share_id_with_self_play(self):
        game = self.games[0]
        self.games.extend(
            [
                game | {"id": 889, "outcome": "WIN", "reason": "PLAYER1CRASH"},
                self.games[1] | {"id": 889, "enemy": game["name"]},
            ]
        )
        self.save()
        (self.folder / "889.SC2Replay").write_bytes(b"test")
        with patch(
            "performance._replay_players",
            return_value=[("visitor", "T", 2), (game["name"], game["race"], 1)],
        ):
            self.assertFalse(self.check()["eligible"])

    def test_our_crash_still_blocks_with_matching_replay(self):
        game = self.games[0]
        self.games.append(game | {"id": 890, "reason": "PLAYER1CRASH"})
        self.save()
        (self.folder / "890.SC2Replay").write_bytes(b"test")
        with patch(
            "performance._replay_players",
            return_value=[(game["name"], game["race"], 2), ("visitor", "T", 1)],
        ):
            self.assertFalse(self.check()["eligible"])

    def test_refresh_during_check(self):
        recent = ladder_exposure.performance.recent

        def refresh(snapshot):
            result = recent(snapshot)
            self.coverage.write_text("{}")
            return result

        with patch.object(ladder_exposure.performance, "recent", side_effect=refresh):
            self.assertFalse(self.check()["eligible"])

    def test_corrected_results_during_evaluation_require_a_fresh_check(self):
        recent = ladder_exposure.performance.recent

        def update(snapshot):
            result = recent(snapshot)
            self.events.write_text(json.dumps(self.games, indent=2))
            return result

        with patch.object(ladder_exposure.performance, "recent", side_effect=update):
            self.assertFalse(self.check()["eligible"])
