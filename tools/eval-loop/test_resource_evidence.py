"""Gas construction, sampling and ownership in multiplayer SC2 tracker data."""

import unittest
from contextlib import nullcontext
from pathlib import Path
from unittest.mock import Mock, patch

from resource_evidence import measure


def stats(loop, player, rate, bank=0):
    return {
        "_event": "NNet.Replay.Tracker.SPlayerStatsEvent",
        "_gameloop": loop,
        "m_playerId": player,
        "m_stats": {
            "m_scoreValueVespeneCollectionRate": rate,
            "m_scoreValueVespeneCurrent": bank,
        },
    }


def unit(loop, kind, name, owner=None, index=50, generation=1):
    event = {
        "_event": f"NNet.Replay.Tracker.SUnit{kind}Event",
        "_gameloop": loop,
        "m_unitTagIndex": index,
        "m_unitTagRecycle": generation,
    }
    if name is not None:
        event["m_unitTypeName"] = name
    if owner is not None:
        event["m_controlPlayerId"] = owner
    return event


class ResourceEvidenceTests(unittest.TestCase):
    def evidence(self, events, player=1, raw=b"events"):
        archive = Mock()
        archive.read_file.return_value = raw
        protocol = Mock()
        protocol.decode_replay_tracker_events.return_value = iter(events)
        header = {"m_version": {"m_baseBuild": 91999}}
        streams = nullcontext((archive, header, protocol))
        with patch("resource_evidence._streams", return_value=streams):
            result = measure(Path("fixture.SC2Replay"), player)
        archive.read_file.assert_called_once_with("replay.tracker.events")
        protocol.decode_replay_tracker_events.assert_called_once_with(raw)
        self.assertEqual(result["base_build"], 91999)
        return result

    def test_spent_gas_stays_visible_and_players_are_separate(self):
        events = [
            unit(1, "Born", b"VespeneGeyser", 0),
            unit(30, "Init", b"Assimilator", 2),
            stats(40, 1, 0),
            stats(40, 2, 44),
            stats(100, 2, 321),
            stats(200, 2, 0),
        ]
        first = self.evidence(events)
        self.assertEqual(first["structures"], 0)
        self.assertIsNone(first["first_loop"])
        self.assertIsNone(first["first_income_loop"])
        self.assertFalse(first["income"])
        second = self.evidence(events, 2)
        self.assertEqual(second["first_loop"], 30)
        self.assertEqual(second["first_income_loop"], 40)
        self.assertEqual(second["last_sample_loop"], 200)
        self.assertTrue(second["income"])
        self.assertEqual(
            (second["peak_rate"], second["positive_samples"], second["samples"]),
            (321, 2, 3),
        )

    def test_morph_reuses_drone_tag_and_recycled_index_is_separate(self):
        result = self.evidence(
            [
                unit(0, "Born", b"Drone", 1),
                unit(45, "TypeChange", b"Extractor"),
                unit(78, "Born", b"Extractor", 1),
                unit(200, "Init", b"RefineryRich", 2, generation=2),
                unit(303, "Init", b"ExtractorRich", 1, generation=3),
                stats(350, 1, 0),
            ]
        )
        self.assertEqual((result["structures"], result["first_loop"]), (2, 45))
        self.assertFalse(result["income"])

    def test_ownership_at_start_and_a_canceled_attempt(self):
        result = self.evidence(
            [
                unit(1, "Born", b"Drone", 2),
                unit(2, "OwnerChange", None, 1),
                unit(3, "TypeChange", b"Extractor"),
                unit(4, "TypeChange", b"Drone"),
                unit(5, "TypeChange", b"Extractor"),
                stats(40, 1, 0),
            ]
        )
        self.assertEqual((result["structures"], result["first_loop"]), (2, 3))
        self.assertFalse(result["income"])

    def test_ordinary_and_rich_variants_and_zero_loop(self):
        for name in (b"Assimilator", b"Refinery", b"Extractor"):
            with self.subTest(name=name):
                result = self.evidence(
                    [
                        unit(0, "Init", name, 1),
                        unit(2, "Born", name, 1),
                        unit(4, "Init", name + b"Rich", 1, index=51),
                        stats(20, 1, 0),
                    ]
                )
                self.assertEqual((result["structures"], result["first_loop"]), (2, 0))

    def test_stats_alone_prove_income_independently_of_observed_starts(self):
        result = self.evidence([stats(40123, 1, 204)])
        self.assertEqual(result["structures"], 0)
        self.assertTrue(result["income"])

    def test_missing_and_unattributable_evidence_raise(self):
        for events in (
            [],
            [stats(41, 2, 77)],
            [stats(0, 1, -1)],
            [unit(1, "TypeChange", b"Extractor"), stats(50, 1, 0)],
        ):
            with self.subTest(events=events), self.assertRaises(ValueError):
                self.evidence(events)
        with self.assertRaises(ValueError):
            self.evidence([], raw=None)
        for player in (0, -1, True, "1"):
            with self.assertRaises(ValueError):
                measure(Path("irrelevant"), player)


class LadderTests(unittest.TestCase):
    def test_verified_side_required_even_if_opponent_collected_gas(self):
        import json
        import tempfile

        from resource_evidence import ladder_income, panel

        archive, protocol = Mock(), Mock()
        protocol.decode_replay_details.return_value = {
            "m_playerList": [{"m_name": b"Opponent"}, {"m_name": b"Mothman-P"}]
        }
        protocol.decode_replay_tracker_events.return_value = [
            stats(50, 1, 150),
            stats(50, 2, 0),
        ]
        hdr = {"m_version": {"m_baseBuild": 75689}}
        game = {
            "id": 1,
            "bot": "Mothman-P",
            "opp": "<guest>",
            "result": "win",
            "mu": "PvT",
            "after_upload": True,
            "review": "situations/1-2.html",
        }
        games = [
            dict(game, after_upload=False),
            dict(game, id=2, review="2-1.html"),
            dict(game, id=3),
            game,
        ]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with patch(
                "resource_evidence._streams",
                return_value=nullcontext((archive, hdr, protocol)),
            ):
                ladder_income(root, games)
            self.assertEqual(["gas" in g for g in games], [False, False, False, True])
            self.assertFalse(game["gas"]["income"])
            (root / "performance.json").write_text(
                json.dumps({"recent": {"at": "now", "games": games}})
            )
            text = panel(root)
            self.assertIn("No start or income observed", text)
            self.assertIn("&lt;guest&gt;", text)
            self.assertEqual(text.count("Unverified"), 2)
            self.assertEqual(text.count("Mothman-P"), 3)


class ReportTests(unittest.TestCase):
    def test_publication_distinguishes_wins_missing_data_and_unobserved_plans(self):
        import json
        import tempfile

        from resource_evidence import panel, publish

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            run = root / "runs/12-external"
            arm = run / "candidate"
            arm.mkdir(parents=True)
            (run / "job.json").write_text(
                json.dumps({"lane": "external", "number": 71, "revision": "<rev>"})
            )
            (run / "comparison.json").write_text("{}")
            (arm / "bot.log").write_text(
                "[SCBOT_STATE] f=1300 other sched=(drone extractor)\n" * 2
                + "[SCBOT_STATE] f=1390 other sched=(drone,extractor,overlord)\n"
            )
            row = {
                "bot1": "Mothman-Z2",
                "bot2": "<opponent>",
                "replay_path": "r.SC2Replay",
                "our_log_path": "bot.log",
                "raw_result": "Player1Win",
            }
            report = arm / "summary.json"
            report.write_text(
                json.dumps(
                    {"matches": [row, dict(row, our_log_path="missing"), row, row, row]}
                )
            )
            zero = {"income": False, "structures": 0}
            with patch(
                "resource_evidence.measure",
                side_effect=[
                    zero,
                    zero,
                    dict(zero, structures=1),
                    dict(zero, income=True, first_loop=1344, first_income_loop=2016),
                    ValueError("bad"),
                ],
            ):
                data = publish(report)
            self.assertEqual(data["games"][0]["scheduled_frames"], 2)
            self.assertEqual(data["games"][1]["status"], "no_observed_plan_or_start")
            self.assertEqual(len(data["counts"]), 5)
            html = panel(root)
            self.assertIn("1/4", html)
            self.assertIn("1 (1 win)", html)
            self.assertIn("&lt;rev&gt;", html)
            self.assertEqual(json.loads((arm / "gas-evidence.json").read_text()), data)

            self.assertNotIn(".json", html)
            self.assertIn('href="runs/12-external/candidate/gas-evidence.html"', html)
            page = (arm / "gas-evidence.html").read_text()
            self.assertIn("Mothman-Z2 vs &lt;opponent&gt;", page)
            self.assertIn("Planned without a start", page)
            self.assertIn("Unverified · bad", page)
            self.assertIn("1:00", page)
            self.assertIn("1:30", page)
            self.assertIn('download href="gas-evidence.json"', page)
