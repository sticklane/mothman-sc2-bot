"""Offline regression tests for the incremental production replay review."""

import importlib.util
import json
import tempfile
import unittest
from collections import defaultdict
from pathlib import Path
from unittest.mock import Mock, call, patch

import requests

SCRIPT = Path(__file__).resolve().parents[1] / "tools" / "refresh-production-replays.py"
SPEC = importlib.util.spec_from_file_location("production_replays", SCRIPT)
review = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(review)


def record(mid, name, outcome="WIN"):
    return {
        "id": mid,
        "name": name,
        "version": review.VERSIONS[name],
        "outcome": outcome,
        "time": "2026-12-17T05:00:00Z",
        "delta": 2,
        "reason": "PLAYER1WIN",
    }


class RefreshTests(unittest.TestCase):
    def test_all_rush_accounts_are_required_and_keep_their_own_results(self):
        session = Mock()
        page = PaginationTests.page((15, "WIN", None))
        edges = page["data"]["bots"]["edges"]
        bot = edges.pop()["node"]
        for suffix in ("", "2", "C", "R"):
            for race in "ZTPX":
                edges.append({"node": dict(bot, name=f"Mothman-{race}{suffix}")})
        session.get.return_value.json.return_value = page
        bots, entries = review.listing(session, review.DEFAULT_SINCE)
        self.assertEqual(len(bots), 16)
        for race in "ZTPX":
            row, _ = entries[15, f"Mothman-{race}R"]
            self.assertEqual((row["version"], row["outcome"]), ("vr", "WIN"))
        edges.pop()
        with self.assertRaisesRegex(RuntimeError, "missing expected"):
            review.listing(session, review.DEFAULT_SINCE)

    def test_queued_entries_join_coverage_only_after_finishing(self):
        row = dict(record(22, "Mothman-Z2"), outcome=None, reason=None, time=None)
        key = row["id"], row["name"]
        entries = {key: (row, None)}
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.object(review, "listing", return_value=({}, entries)),
            patch.object(review, "decode", return_value={"sec": 120}) as decode,
        ):
            root = Path(directory)
            for status, start in [
                ("queued", None),
                ("in_progress", "2026-12-17T07:31:00Z"),
            ]:
                row["time"] = start
                result = review.refresh(Mock(), root, review.DEFAULT_SINCE)
                self.assertEqual(result["pending"][0]["status"], status)
                self.assertEqual(result["expected"], [])
            decode.assert_not_called()
            row.update(outcome="WIN", reason="PLAYER1WIN")
            (root / "22.SC2Replay").touch()
            result = review.refresh(Mock(), root, review.DEFAULT_SINCE)
            self.assertEqual(result["expected"], [key])
            self.assertEqual(result["pending"], [])
            decode.assert_called_once()

    def test_exact_timing_hallucinations_and_posthumous_credit(self):
        def unit(kind, tick, index, generation=1, **fields):
            return {
                "_event": kind,
                "_gameloop": tick,
                "m_unitTagIndex": index,
                "m_unitTagRecycle": generation,
                "m_x": 10,
                "m_y": 12,
                **fields,
            }

        stats = [
            {
                "_event": "SPlayerStatsEvent",
                "_gameloop": 673,
                "m_playerId": p,
                "m_stats": defaultdict(int),
            }
            for p in (1, 2)
        ]
        events = [
            unit(
                "SUnitBornEvent",
                1,
                1,
                m_controlPlayerId=1,
                m_unitTypeName=b"Oracle",
                m_creatorAbilityName=b"HallucinationOracle",
            ),
            unit("SUnitDiedEvent", 50, 1, m_killerPlayerId=2),
            unit(
                "SUnitBornEvent", 51, 1, 2, m_controlPlayerId=1, m_unitTypeName=b"SCV"
            ),
            unit(
                "SUnitBornEvent", 52, 2, m_controlPlayerId=2, m_unitTypeName=b"Baneling"
            ),
            unit("SUnitDiedEvent", 670, 2, m_killerPlayerId=2),
            unit(
                "SUnitDiedEvent",
                671,
                1,
                2,
                m_killerPlayerId=2,
                m_killerUnitTagIndex=2,
                m_killerUnitTagRecycle=1,
            ),
        ]
        stats[0]["m_stats"].update(
            m_scoreValueMineralsUsedCurrentArmy=550,
            m_scoreValueVespeneUsedCurrentArmy=100,
            m_scoreValueMineralsLostArmy=75,
            m_scoreValueVespeneUsedInProgressArmy=50,
            m_scoreValueMineralsCollectionRate=800,
            m_scoreValueMineralsUsedCurrentEconomy=1300,
            m_scoreValueMineralsUsedInProgressEconomy=50,
            m_scoreValueVespeneLostEconomy=75,
            m_scoreValueMineralsUsedInProgressTechnology=150,
            m_scoreValueVespeneUsedCurrentTechnology=100,
            m_scoreValueMineralsLostTechnology=125,
        )
        result = review.tracker(events + stats, 1)
        self.assertEqual(
            result["us"][0][8],
            {
                "current": 650,
                "lost": 75,
                "training": 50,
                "rate": 800,
                "economy": 1425,
                "technology": 375,
            },
        )
        (death,) = result["deaths"]
        self.assertEqual(death[1:4], [True, "SCV", "Baneling"])
        self.assertLess(death[0], 30)
        self.assertGreater(result["us"][0][0], 30)
        self.assertEqual(result["sec"], 31)

    def test_ownership_change_affects_casualties_without_an_extra_birth(self):
        tag = {"m_unitTagIndex": 5, "m_unitTagRecycle": 1}
        events = [
            dict(
                tag,
                _event="SUnitBornEvent",
                _gameloop=2,
                m_controlPlayerId=2,
                m_unitTypeName=b"ChangelingMarine",
            ),
            dict(tag, _event="SUnitOwnerChangeEvent", _gameloop=2, m_controlPlayerId=1),
            dict(
                tag,
                _event="SUnitDiedEvent",
                _gameloop=3,
                m_killerPlayerId=2,
                m_x=4,
                m_y=8,
            ),
            *(
                {
                    "_event": "SPlayerStatsEvent",
                    "_gameloop": 4,
                    "m_playerId": p,
                    "m_stats": defaultdict(int),
                }
                for p in (1, 2)
            ),
        ]
        data = review.tracker(events, 1)
        self.assertEqual(len(data["births"]), 1)
        self.assertEqual(data["deaths"][0][1:3], [True, "ChangelingMarine"])

    def test_finished_unrated_replay_is_analyzed_without_inflating_wins(self):
        row = record(12, "Mothman-PC", "NONE")
        row["reason"] = "CANCELLED"
        stale = record(13, "Mothman-PC")
        key = (12, "Mothman-PC")
        entries = {key: (row, "https://example.amazonaws.com/replay")}
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.object(review, "listing", return_value=({}, entries)),
            patch.object(review, "decode", return_value={"sec": 101}),
        ):
            root = Path(directory)
            (root / "12.SC2Replay").touch()
            (root / "events.json").write_text(json.dumps([stale]))
            result = review.refresh(Mock(), root, review.DEFAULT_SINCE)
            self.assertEqual(result["expected"], [key])
            self.assertEqual(result["pending"], [])
            self.assertEqual(result["versions"]["vc"]["unrated"], 1)
            self.assertEqual(result["versions"]["vc"]["win"], 0)
            self.assertEqual(result["perspectives"], 1)

    def test_merge_batches_and_retry_missing(self):
        a = record(9, "Mothman-T2")
        b = record(9, "Mothman-PC", "LOSS")
        missing = record(4, "Mothman-Z")
        failed = record(10, "Mothman-T", "NONE")
        failed["reason"] = "INITIALIZATIONERROR"
        entries = {(r["id"], r["name"]): (r, None) for r in (a, b, missing, failed)}
        url = "https://example.amazonaws.com/test.SC2Replay?secret=private"
        session = Mock()
        session.get.return_value.content = b"MPQ-replay"
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.object(review, "listing", return_value=({}, entries)),
            patch.object(review, "decode", return_value={"sec": 123}) as decode,
        ):
            root = Path(directory) / "review"
            batch = Path(directory) / "review-second"
            root.mkdir()
            batch.mkdir()
            (batch / "9.SC2Replay").touch()
            (root / "events.json").write_text(json.dumps([a]))
            (batch / "events.json").write_text(json.dumps([a, b]))
            decode.return_value = {"sec": 123}
            first = review.refresh(session, root, review.DEFAULT_SINCE)
            self.assertEqual((first["matches"], first["perspectives"]), (1, 2))
            self.assertEqual(
                {r["status"] for r in first["pending"]}, {"unavailable", "unrated"}
            )
            entries[4, "Mothman-Z"] = missing, url
            decode.side_effect = ValueError(url)
            second = review.refresh(session, root, review.DEFAULT_SINCE)
            self.assertEqual(second["pending"][0]["status"], "error")
            self.assertNotIn("private", (root / "coverage.json").read_text())
            self.assertFalse((root / "4.SC2Replay").exists())
            decode.side_effect = None
            for _ in range(2):
                result = review.refresh(session, root, review.DEFAULT_SINCE)
                self.assertEqual((result["matches"], result["perspectives"]), (2, 3))
                self.assertEqual(result["versions"]["vc"]["loss"], 1)
                self.assertEqual(result["versions"]["v1"]["win"], 1)
                self.assertEqual(len(result["pending"]), 1)
            self.assertEqual(session.get.call_count, 2)
            self.assertEqual(decode.call_count, 4)
            (batch / "9.SC2Replay").write_bytes(b"replacement")
            review.refresh(session, root, review.DEFAULT_SINCE)
            self.assertEqual(decode.call_count, 6)
            self.assertEqual(json.loads((root / "events.json").read_text()), [a])

    def test_feed_regression_retains_finished_perspectives_and_imports_new_games(self):
        a, b = (3, "Mothman-Z"), (3, "Mothman-T2")
        late, new = (4, "Mothman-PC"), (5, "Mothman-Z")
        original = {
            a: (record(*a), None),
            b: (record(*b, "LOSS"), None),
            late: (record(*late), None),
        }
        entries = original.copy()
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.object(review, "listing", return_value=({}, entries)),
            patch.object(review, "decode", return_value={"sec": 101}) as decode,
        ):
            root = Path(directory)
            (root / "3.SC2Replay").touch()
            review.refresh(Mock(), root, review.DEFAULT_SINCE)
            entries.clear()
            entries[b] = dict(record(*b), outcome=None, reason=None), None
            entries[new] = record(*new), None
            (root / "5.SC2Replay").touch()
            for _ in range(2):
                result = review.refresh(Mock(), root, review.DEFAULT_SINCE)
                self.assertEqual(result["expected"], sorted([a, b, late, new]))
                self.assertEqual(
                    {
                        (r["id"], r["name"]): r["status"]
                        for r in result["listing_regressions"]
                    },
                    {a: "missing", b: "unfinished", late: "missing"},
                )
                self.assertEqual(result["perspectives"], 3)
                self.assertEqual(result["versions"]["v2"]["loss"], 1)
                self.assertEqual(
                    result["pending"], [dict(record(*late), status="unavailable")]
                )
            self.assertEqual(decode.call_count, 3)
            # The raw file can arrive before the listing recovers.
            (root / "4.SC2Replay").touch()
            (root / "3.SC2Replay").write_bytes(b"replacement")
            result = review.refresh(Mock(), root, review.DEFAULT_SINCE)
            self.assertEqual(decode.call_count, 6)
            self.assertEqual(result["perspectives"], 4)
            self.assertEqual(result["pending"], [])
            entries.update(original)
            entries[b] = record(*b, "WIN"), None
            result = review.refresh(Mock(), root, review.DEFAULT_SINCE)
            self.assertEqual(result["listing_regressions"], [])
            self.assertEqual(result["versions"]["v2"]["win"], 1)
            entries.clear()
            result = review.refresh(Mock(), root, "2026-12-17T06:00:00Z")
            self.assertEqual(result["listing_regressions"], [])
            self.assertEqual(result["expected"], [])
            self.assertEqual(result["perspectives"], 0)

    def test_missing_cached_metadata_remains_a_coverage_gap(self):
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.object(review, "listing", return_value=({}, {})),
        ):
            root = Path(directory)
            key = (4, "Mothman-Z")
            review.write_json(
                root / "coverage.json",
                {"since": review.DEFAULT_SINCE, "expected": [key]},
            )
            for _ in range(2):
                result = review.refresh(Mock(), root, review.DEFAULT_SINCE)
                self.assertEqual(result["expected"], [key])
                self.assertEqual(result["perspectives"], 0)
                self.assertEqual(result["pending"][0]["status"], "error")
                self.assertEqual(result["listing_regressions"][0]["status"], "missing")

    def test_bad_listing_leaves_files_untouched(self):
        session = Mock()
        session.get.return_value.json.return_value = {
            "errors": [{"message": "partial"}]
        }
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / "all-events.json"
            path.write_text("[]")
            with self.assertRaises(RuntimeError):
                review.refresh(session, root, review.DEFAULT_SINCE)
            session.get.assert_called_once()
            self.assertEqual(path.read_text(), "[]")
            self.assertFalse((root / "coverage.json").exists())

    def test_missing_mirror_reviewed_while_waiting_for_actual_result(self):
        a, b = (3, "Mothman-Z"), (3, "Mothman-T2")
        bots = {a[1]: {}, b[1]: {}}
        entries = {a: (record(*a), None)}
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.object(review, "listing", return_value=(bots, entries)),
            patch.object(
                review, "decode", side_effect=[{"enemy": b[1]}, {"enemy": a[1]}]
            ) as decode,
        ):
            root = Path(directory)
            (root / "3.SC2Replay").touch()
            for status in ("missing", "unfinished"):
                result = review.refresh(Mock(), root, review.DEFAULT_SINCE)
                self.assertEqual(result["expected"], sorted([a, b]))
                self.assertEqual(result["perspectives"], 2)
                self.assertEqual(result["pending"], [])
                self.assertEqual(
                    result["listing_regressions"],
                    [{"id": 3, "name": b[1], "status": status}],
                )
                group = result["versions"]["v2"]
                self.assertEqual((group["unrated"], group["delta"]), (1, 0))
                entries[b] = dict(record(*b), outcome=None, reason=None), None
            entries[b] = dict(record(*b, "LOSS"), delta=-3), None
            result = review.refresh(Mock(), root, review.DEFAULT_SINCE)
            self.assertEqual(result["listing_regressions"], [])
            group = result["versions"]["v2"]
            self.assertEqual((group["loss"], group["delta"]), (1, -3))
            self.assertEqual(decode.call_count, 2)

    def test_either_side_can_supply_the_mirror_replay(self):
        a, b = (3, "Mothman-Z"), (3, "Mothman-T2")
        session = Mock()
        session.get.return_value.content = b"MPQ-good"
        entries = {
            a: (record(*a), "https://example.amazonaws.com/3"),
            b: (record(*b, "LOSS"), None),
        }
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.object(review, "listing", return_value=({}, entries)),
            patch.object(review, "decode", return_value={"sec": 100}),
        ):
            result = review.refresh(session, Path(directory), review.DEFAULT_SINCE)
            self.assertEqual(result["perspectives"], 2)
            self.assertEqual(result["pending"], [])
            session.get.assert_called_once()

    def test_corrupt_local_replay_replaced_only_after_decoding(self):
        def decode(path, name):
            if path.read_bytes() != b"MPQ-good":
                raise ValueError("Corrupt replay")
            return {"sec": 100, "enemy": "Mothman-Z-other"}

        key = (1, "Mothman-Z")
        entries = {key: (record(*key), "https://example.amazonaws.com/1")}
        for source in ("batch", "remote"):
            with (
                self.subTest(source=source),
                tempfile.TemporaryDirectory() as directory,
                patch.object(review, "listing", return_value=({key[1]: {}}, entries)),
                patch.object(review, "decode", side_effect=decode) as decoder,
            ):
                root = Path(directory) / "review"
                batch = Path(directory) / "review-batch"
                root.mkdir()
                batch.mkdir()
                primary = root / "1.SC2Replay"
                primary.write_bytes(b"MPQ-bad")
                session = Mock()
                session.get.return_value.content = b"MPQ-bad-download"
                result = review.refresh(session, root, review.DEFAULT_SINCE)
                self.assertEqual(result["pending"][0]["status"], "error")
                self.assertEqual(primary.read_bytes(), b"MPQ-bad")
                session.reset_mock()
                if source == "batch":
                    (batch / primary.name).write_bytes(b"MPQ-good")
                else:
                    session.get.return_value.content = b"MPQ-good"
                result = review.refresh(session, root, review.DEFAULT_SINCE)
                self.assertEqual(result["expected"], [key])
                self.assertEqual(result["pending"], [])
                self.assertEqual(result["perspectives"], 1)
                self.assertEqual(primary.read_bytes(), b"MPQ-good")
                decoder.reset_mock()
                review.refresh(session, root, review.DEFAULT_SINCE)
                decoder.assert_not_called()
                self.assertEqual(session.get.call_count, int(source == "remote"))


@patch.object(review, "VERSIONS", {"Mothman-PC": "vc"})
class PaginationTests(unittest.TestCase):
    @staticmethod
    def page(*matches, more=False):
        participation = {
            "node": {"competition": {"databaseId": 38}, "active": True, "elo": 1400}
        }
        edges = [
            {
                "node": {
                    "result": outcome,
                    "resultCause": None,
                    "eloChange": 3,
                    "match": {
                        "databaseId": mid,
                        "started": "2026-12-17T05:00:00Z",
                        "result": {"type": "PLAYER1WIN", "replayFile": url}
                        if outcome
                        else None,
                    },
                }
            }
            for mid, outcome, url in matches
        ]
        bot = {
            "name": "Mothman-PC",
            "botZipUpdated": None,
            "competitionParticipations": {"edges": [participation]},
            "matchParticipations": {"edges": edges, "pageInfo": {"hasNextPage": more}},
        }
        return {"data": {"bots": {"edges": [{"node": bot}]}}}

    def test_pagination(self):
        session = Mock()
        session.get.return_value.json.side_effect = [
            self.page((15, "WIN", None), more=True),
            self.page((11, "WIN", None)),
        ]
        bots, entries = review.listing(session, review.DEFAULT_SINCE)
        self.assertEqual(bots["Mothman-PC"]["elo"], 1400)
        self.assertEqual(set(entries), {(11, "Mothman-PC"), (15, "Mothman-PC")})
        self.assertIn(
            f"offset:{review.PAGE}", session.get.call_args.kwargs["params"]["query"]
        )

    def test_transient_failures_retry_the_same_offset(self):
        session = Mock()
        first = Mock()
        first.json.return_value = self.page((15, "WIN", None), more=True)
        bad_gateway = requests.Response()
        bad_gateway.status_code = 502
        last = Mock()
        last.json.return_value = self.page((11, "WIN", None))
        session.get.side_effect = [
            first,
            requests.exceptions.ConnectionError("Temporary failure in name resolution"),
            bad_gateway,
            last,
        ]

        with patch.object(review.time, "sleep") as sleep:
            _, entries = review.listing(session, review.DEFAULT_SINCE)

        self.assertEqual(set(entries), {(11, "Mothman-PC"), (15, "Mothman-PC")})
        self.assertEqual(sleep.call_args_list, [call(1), call(2)])
        initial, *retries = session.get.call_args_list
        self.assertIn("offset:0", initial.kwargs["params"]["query"])
        self.assertIn(f"offset:{review.PAGE}", retries[0].kwargs["params"]["query"])
        self.assertEqual(retries, [retries[0]] * 3)

    def test_retry_exhaustion_preserves_published_files(self):
        session = Mock()
        first = Mock()
        first.json.return_value = self.page((15, "WIN", None), more=True)
        failure = requests.exceptions.ReadTimeout("Timed out")
        session.get.side_effect = [first, failure, failure, failure]

        with (
            tempfile.TemporaryDirectory() as directory,
            patch.object(review.time, "sleep") as sleep,
        ):
            root = Path(directory)
            events = root / "all-events.json"
            coverage = root / "coverage.json"
            events.write_text("[]\n")
            coverage.write_text("{}\n")
            with self.assertRaises(requests.exceptions.ReadTimeout):
                review.refresh(session, root, review.DEFAULT_SINCE)
            self.assertEqual(events.read_text(), "[]\n")
            self.assertEqual(coverage.read_text(), "{}\n")
        self.assertEqual(session.get.call_count, 4)
        self.assertEqual(sleep.call_args_list, [call(1), call(2)])

    def test_permanent_http_failure_is_not_retried(self):
        session = Mock()
        unauthorized = requests.Response()
        unauthorized.status_code = 401
        session.get.return_value = unauthorized
        with (
            patch.object(review.time, "sleep") as sleep,
            self.assertRaises(requests.exceptions.HTTPError),
        ):
            review.listing(session, review.DEFAULT_SINCE)
        sleep.assert_not_called()
        session.get.assert_called_once()

    def test_incomplete_or_stalled_page_cannot_publish_partial_coverage(self):
        first = self.page((15, "WIN", None), more=True)
        for page in ({"data": {"bots": {"edges": []}}}, self.page(), first):
            session = Mock()
            session.get.return_value.json.side_effect = [first, page]
            with self.assertRaises(RuntimeError):
                review.listing(session, review.DEFAULT_SINCE)

    def test_overlap_preserves_result_and_link_while_accepting_late_finishes(self):
        url = "https://example.amazonaws.com/15"
        session = Mock()
        session.get.return_value.json.side_effect = [
            self.page((15, "WIN", url), (14, None, None), more=True),
            self.page((15, None, None), (14, "LOSS", None), (13, "WIN", None)),
        ]
        _, entries = review.listing(session, review.DEFAULT_SINCE)
        row, link = entries[15, "Mothman-PC"]
        self.assertEqual((row["outcome"], link), ("WIN", url))
        self.assertEqual(entries[14, "Mothman-PC"][0]["outcome"], "LOSS")
        self.assertEqual(len(entries), 3)


if __name__ == "__main__":
    unittest.main()
