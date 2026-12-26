import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import MagicMock, patch

from maxout_compare import compare, markdown, start_position
from native_opening import sha256
from test_maxout_review import host


class ComparisonTests(unittest.TestCase):
    def setUp(self):
        self.spawn = self.enterContext(
            patch("maxout_compare.start_position", return_value=(33, 138))
        )
        root = Path(self.enterContext(TemporaryDirectory()))
        self.baseline = root / "baseline" / "matrix.json"
        self.candidate = root / "candidate" / "matrix.json"
        for path in (self.baseline, self.candidate):
            path.parent.mkdir()

    def fixture(self, path, selected, *, faster=False, clean=False):
        rows = []
        for name, profile, race in selected:
            case = {
                "id": name,
                "profile": profile,
                "race": race,
                "opponent": "Zerg",
                "policy": {"gas": True, "expand": True},
            }
            if profile.endswith("R"):
                case["policy"]["rush_goal"] = True
            end = {"used": 200, "cap": 200, "enemy": 0}
            capped = {"used": 15, "cap": 15, "enemy": 0, "idle_producers": 1}
            if clean:
                capped["cap"] += 1
            one_slot = {
                "used": 20,
                "cap": 21,
                "enemy": 0,
                "minerals": 200,
                "idle_producers": 1,
            }
            observations = (
                (capped, one_slot, end)
                if faster
                else (capped, capped, {"enemy": 0, "used": 60, "cap": 70}, end)
            )
            replay_path = path.parent / f"{name}.SC2Replay"
            replay_path.write_bytes(b"saved-replay")
            details = {
                "map": "test.SC2Map",
                "map_sha256": "map",
                "binary_sha256": path.parent.name,
                "replay_sha256": sha256(replay_path),
            }
            player = {
                **host(*observations),
                **case["policy"],
                "mode": "host",
                "seed": 23,
                "race": race,
                "requested": race,
                "opponent_requested": case["opponent"],
                "caps": [540, 260, 900],
                "maxout": True,
                "loop_limit": 20,
                "result": "Maxed",
                "stats": {},
            }
            report = {
                **details,
                "case": case,
                "host": player,
                "guest": {
                    "mode": "idle",
                    "requested": case["opponent"],
                    "actions": 0,
                    "end_tick": player["end_tick"] + 4,
                },
            }
            (path.parent / f"{name}.json").write_text(json.dumps(report))
            rows.append(
                {
                    **case,
                    **details,
                    "seed": 23,
                    "limit": 20,
                    "end_tick": player["end_tick"],
                    "result": "Maxed",
                    "final": player["checkpoints"][-1],
                }
            )
        path.write_text(json.dumps(rows))
        return rows

    def test_recomputes_older_matrices_and_groups_pinned_random_races(self):
        self.spawn.side_effect = [(33, 138), (142, 33), (33, 138), (33, 138)]
        selected = [("X-T-v-Z", "X", "Terran"), ("XR-P-v-Z", "XR", "Protoss")]
        self.fixture(self.baseline, selected)
        self.fixture(self.candidate, selected[::-1], faster=True)
        pairs = compare(self.baseline, self.candidate)
        self.assertEqual([pair["id"] for pair in pairs], [row[0] for row in selected])
        for side, expected in (
            ("baseline", (8, 12, 0, 8)),
            ("candidate", (4, 8, 4, 4)),
        ):
            keys = ("capped", "maxout", "one_slot", "cap_ready_loops")
            self.assertEqual(tuple(pairs[0][side][key] for key in keys), expected)
            self.assertEqual(pairs[1][side]["cap_ready_loops"], 0)
            self.assertEqual(pairs[0][side]["used_60"], 8)
            self.assertEqual(pairs[0][side]["used_200"], expected[1])
        rendered = markdown(pairs)
        self.assertIn("| Same start | 1 |", rendered)
        self.assertIn("(33, 138) → (142, 33)", rendered)
        self.assertIn("| 60 supply | 100 supply | 160 supply | 200 supply |", rendered)
        self.assertIn("| Terran standard | 1 |", rendered)
        self.assertIn("| Protoss rush | 1 |", rendered)
        self.assertIn("| All | 2 |", rendered)
        self.assertIn("| Ready at cap |", rendered)
        self.assertIn("| n/a | n/a |", rendered)
        self.assertIn("| Terran standard | 0:00 → 0:00 (-0.2s) |", rendered)
        self.assertIn("| 2/2 | 0:01 → 0:00 (-0.2s) | 2/2 |", rendered)
        self.assertIn("15/15 at 0 to 8 (8 loops) → 15/15 at 0 to 4 (4 loops)", rendered)

    def test_clean_candidate_can_be_compared_to_blocked_maxout(self):
        selected = [("T-v-Z", "T", "Terran")]
        self.fixture(self.baseline, selected)
        self.fixture(self.candidate, selected, faster=True, clean=True)
        pairs = compare(self.baseline, self.candidate)
        self.assertFalse(pairs[0]["baseline"]["clean"])
        self.assertTrue(pairs[0]["candidate"]["clean"])
        self.assertIn("| 0/1 → 1/1 |", markdown(pairs))

    def test_spawn_requires_the_hosts_original_town_hall(self):
        birth = {
            "_gameloop": 0,
            "_event": "NNet.Replay.Tracker.SUnitBornEvent",
            "m_controlPlayerId": 2,
            "m_unitTypeName": b"Hatchery",
            "m_x": 33,
            "m_y": 138,
        }
        guest = {**birth, "m_controlPlayerId": 1, "m_x": 142}
        host = {"player_id": 2, "race": "Zerg"}
        with patch("maxout_compare._streams") as streams:
            protocol = MagicMock()
            streams.return_value.__enter__.return_value = (MagicMock(), {}, protocol)
            decode = protocol.decode_replay_tracker_events
            decode.return_value = [
                guest,
                {**birth, "m_unitTypeName": b"Drone", "m_x": 4},
                birth,
            ]
            self.assertEqual(start_position(self.baseline, host), (33, 138))
            decode.return_value = [guest, {**birth, "_gameloop": 8}]
            with self.assertRaisesRegex(ValueError, "missing starting town hall"):
                start_position(self.baseline, host)

    def test_rejects_duplicates_missing_cases_and_mixed_builds(self):
        selected = [("P-v-Z", "P", "Protoss"), ("T-v-Z", "T", "Terran")]
        self.fixture(self.baseline, selected)
        rows = self.fixture(self.candidate, selected)
        for invalid, message in (
            ([rows[0], rows[0]], "duplicate"),
            ([rows[0]], "case sets differ"),
            ([rows[0], {**rows[1], "binary_sha256": "other"}], "mixed executable"),
        ):
            with (
                self.subTest(message=message),
                self.assertRaisesRegex(ValueError, message),
            ):
                self.candidate.write_text(json.dumps(invalid))
                compare(self.baseline, self.candidate)

    def test_rejects_incomparable_inputs(self):
        selected = [("T-v-Z", "T", "Terran")]
        self.fixture(self.baseline, selected)
        [trial] = self.fixture(self.candidate, selected)
        for key, value in (
            ("seed", 25),
            ("map_sha256", "other"),
            ("limit", 24),
            ("policy", {**trial["policy"], "support_tech": True}),
        ):
            with (
                self.subTest(key=key),
                self.assertRaisesRegex(ValueError, f"inputs differ in {key}"),
            ):
                self.candidate.write_text(json.dumps([{**trial, key: value}]))
                compare(self.baseline, self.candidate)

    def test_rejects_incomplete_or_modified_trace_and_replay(self):
        selected = [("T-v-Z", "T", "Terran")]
        self.fixture(self.baseline, selected)
        [trial] = self.fixture(self.candidate, selected)
        self.candidate.write_text(json.dumps([{**trial, "result": "Limit"}]))
        with self.assertRaisesRegex(ValueError, "incomplete maxout"):
            compare(self.baseline, self.candidate)

        self.candidate.write_text(json.dumps([trial]))
        trace = self.candidate.parent / "T-v-Z.json"
        data = json.loads(trace.read_bytes())
        data["host"]["checkpoints"][1]["tick"] = 5
        trace.write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError, "checkpoints every four loops"):
            compare(self.baseline, self.candidate)

        (self.candidate.parent / "T-v-Z.SC2Replay").write_bytes(b"modified")
        with self.assertRaisesRegex(ValueError, "trace or replay disagree"):
            compare(self.baseline, self.candidate)
