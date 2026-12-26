import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import MagicMock, patch

from maxout_compare import (
    compare,
    first_difference,
    markdown,
    orbital_tempo,
    production_tempo,
    purchase_command_before_state,
    replay_lobby_seed,
    start_position,
)
from maxout_duel import macro_book
from native_opening import sha256
from test_maxout_review import host


class ComparisonTests(unittest.TestCase):
    def setUp(self):
        self.spawn = self.enterContext(
            patch("maxout_compare.start_position", return_value=(33, 138))
        )
        self.lobby_seed = self.enterContext(
            patch("maxout_compare.replay_lobby_seed", return_value=None)
        )
        root = Path(self.enterContext(TemporaryDirectory()))
        self.baseline = root / "baseline" / "matrix.json"
        self.candidate = root / "candidate" / "matrix.json"
        for path in (self.baseline, self.candidate):
            path.parent.mkdir()

    def fixture(self, path, selected, *, faster=False, clean=False, named=False):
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
            if named:
                case["play_book"] = macro_book(race, case["opponent"])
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
            if named:
                player["play_book"] = case["play_book"]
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

    def test_first_difference_keeps_unmatched_orders_only_through_shared_finish(self):
        base = host({}, {}, {})
        later = host({}, {"minerals": 55}, {}, {})
        self.assertIsNone(first_difference(base, later))
        base["purchases"] = []
        later["purchases"] = [{"tick": 12, "result": 1}]
        self.assertEqual(first_difference(base, later), (4, None))
        later["purchases"].insert(0, {"tick": 8, "result": 3})
        self.assertEqual(first_difference(base, later), (4, 8))
        base["purchases"] = [{"tick": 8, "result": 1}]
        self.assertEqual(first_difference(base, later), (4, 8))
        self.assertEqual(first_difference(base, base), (None, None))

    def test_purchase_evidence_checks_command_and_timing_before_state(self):
        command = {
            "tick": 4,
            "ability": 319,
            "actors": [1],
            "target": [2, 3],
            "queue": False,
            "result": 1,
        }
        base = host({}, {}, {}, {})
        base["purchases"] = [command]
        for field, value, expected in (
            ("ability", 321, True),
            ("actors", [2], True),
            ("target", [3, 2], True),
            ("queue", True, True),
            ("tick", 8, True),
            ("result", 2, False),
        ):
            with self.subTest(field=field):
                trial = host({}, {}, {"minerals": 55}, {})
                trial["purchases"] = [command | {field: value}]
                difference = first_difference(base, trial)
                self.assertEqual(
                    purchase_command_before_state(base, trial, difference), expected
                )
        for state_tick in (0, 4):
            trial = host({}, {}, {}, {})
            trial["checkpoints"][state_tick // 4]["minerals"] = 55
            trial["purchases"] = [command | {"ability": 321}]
            self.assertFalse(
                purchase_command_before_state(
                    base, trial, first_difference(base, trial)
                )
            )
        base["purchases"] = []
        trial = host({}, {}, {}, {})
        trial["purchases"] = [command | {"tick": 12}]
        self.assertFalse(
            purchase_command_before_state(base, trial, first_difference(base, trial))
        )

    def test_purchase_first_subgroup_includes_only_matching_spawns(self):
        selected = [("T-v-T", "T", "Terran"), ("T-v-Z", "T", "Terran")]
        self.spawn.side_effect = [(33, 138), (142, 33), (33, 138), (33, 138)]
        for path, ability in ((self.baseline, 319), (self.candidate, 321)):
            self.fixture(path, selected, faster=(path == self.candidate))
            for name, _, _ in selected:
                trace = path.parent / f"{name}.json"
                report = json.loads(trace.read_bytes())
                report["host"]["purchases"] = [
                    {"tick": 0, "ability": ability, "actors": [1], "result": 1}
                ]
                trace.write_text(json.dumps(report))
        pairs = compare(self.baseline, self.candidate)
        self.assertEqual([pair["purchase_evidence"] for pair in pairs], [False, True])
        self.assertIn("| Same start, purchase command first | 1 |", markdown(pairs))

    def test_reports_lobby_seed_mismatches_and_missing_metadata(self):
        selected = [("T-v-T", "T", "Terran"), ("T-v-Z", "T", "Terran")]
        for path in (self.baseline, self.candidate):
            self.fixture(path, selected)
        self.lobby_seed.side_effect = [111, 222, 333, None]
        pairs = compare(self.baseline, self.candidate)
        self.assertEqual(pairs[0]["baseline"]["requested_seed"], 23)
        self.assertEqual(pairs[0]["baseline"]["replay_lobby_seed"], 111)
        self.assertEqual(pairs[0]["candidate"]["replay_lobby_seed"], 222)
        rendered = markdown(pairs)
        self.assertIn("differed in 1 of 1 pairs", rendered)
        self.assertIn("including 1 with the same start", rendered)
        self.assertIn("Pairs with missing seed data total 1", rendered)
        self.assertIn("| 23 | 111 → 222 |", rendered)
        self.assertIn("| 23 | 333 → n/a |", rendered)

    def test_reads_the_multiplayer_lobby_seed(self):
        with patch("maxout_compare._streams") as streams:
            archive, protocol = MagicMock(), MagicMock()
            streams.return_value.__enter__.return_value = (archive, {}, protocol)
            decode = protocol.decode_replay_initdata
            lobby = {"m_isSinglePlayer": False, "m_randomSeed": 0}
            decode.return_value = {
                "m_syncLobbyState": {
                    "m_gameDescription": {"m_randomValue": 789},
                    "m_lobbyState": lobby,
                    "m_userInitialData": [{"m_randomSeed": 23}],
                }
            }
            self.assertEqual(replay_lobby_seed(self.baseline), 0)
            archive.read_file.assert_called_once_with("replay.initData")
            lobby["m_isSinglePlayer"] = True
            self.assertIsNone(replay_lobby_seed(self.baseline))
            decode.return_value = {"m_syncLobbyState": {"m_lobbyState": None}}
            self.assertIsNone(replay_lobby_seed(self.baseline))
            decode.return_value = {}
            self.assertIsNone(replay_lobby_seed(self.baseline))
            archive.read_file.return_value = None
            decode.reset_mock()
            self.assertIsNone(replay_lobby_seed(self.baseline))
            decode.assert_not_called()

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
        self.assertIn("| Opening | Opening ready | Later | Later ready |", rendered)
        self.assertIn("| Terran standard | 0.36 → 0.18 (-0.18s) |", rendered)
        self.assertIn("| Same start | 1 |", rendered)
        self.assertIn("| Same start, purchase command first | 0 |", rendered)
        self.assertIn("(33, 138) → (142, 33)", rendered)
        self.assertIn("| 60 supply | 100 supply | 160 supply | 200 supply |", rendered)
        self.assertIn("| Terran standard | 1 |", rendered)
        self.assertIn("| Protoss rush | 1 |", rendered)
        self.assertIn("| All | 2 |", rendered)
        self.assertIn("| Ready at cap |", rendered)
        self.assertIn("| n/a | n/a |", rendered)
        self.assertIn("n/a (n=0, recorded 0 → 0)", rendered)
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

    def test_production_tempo_means_use_only_pairs_with_both_orders(self):
        first_start = (33, 138)
        other_start = (142, 33)
        self.spawn.side_effect = [first_start, other_start] + [first_start] * 4
        selected = [
            ("Z-v-Z", "Z", "Zerg"),
            ("X-Z-v-Z", "X", "Zerg"),
            ("Z-v-T", "Z", "Zerg"),
        ]
        for path, support_ticks in (
            (self.baseline, (4, 0, None)),
            (self.candidate, (8, None, 0)),
        ):
            self.fixture(path, selected)
            for (name, _, _), tick in zip(selected, support_ticks, strict=True):
                trace = path.parent / f"{name}.json"
                report = json.loads(trace.read_bytes())
                player = report["host"]
                player["checkpoints"][0]["workers_committed"] = 40
                player["checkpoints"][2]["workers"] = 40
                player["purchases"] = [
                    {"tick": 0, "ability": 1152, "result": 44},
                    {"tick": 4, "ability": 1152, "result": 1},
                    {"tick": 4, "ability": 1343, "result": 1},
                    {"tick": 8, "ability": 1152, "result": 1},
                    {"tick": 8, "ability": 1351, "result": 1},
                ]
                if tick is not None:
                    player["purchases"].append(
                        {"tick": tick, "ability": 1632, "result": 1}
                    )
                trace.write_text(json.dumps(report))
        pairs = compare(self.baseline, self.candidate)
        self.assertEqual(pairs[0]["baseline"]["workers_40"], 8)
        self.assertEqual(pairs[0]["baseline"]["second_expansion_order"], 8)
        self.assertEqual(pairs[0]["baseline"]["basic_order"], 4)
        self.assertEqual(pairs[0]["baseline"]["advanced_order"], 8)
        self.assertEqual(pairs[1]["baseline"]["support_order"], 0)
        self.assertIsNone(pairs[1]["candidate"]["support_order"])
        tempo = (
            markdown(pairs)
            .split("## Economy and production tempo\n", 1)[1]
            .split("\n## ", 1)[0]
        )
        self.assertIn("| Second expansion order |", tempo)
        rows = {
            row.split(" | ", 2)[0].removeprefix("| "): row
            for row in tempo.splitlines()
            if row.startswith("| ")
        }
        for label in ("Zerg standard", "All"):
            self.assertTrue(rows[label].startswith(f"| {label} | 3 |"))
            self.assertIn("0:00 → 0:00 (+0.2s) (n=1, recorded 2 → 2)", rows[label])
        self.assertTrue(rows["Same start"].startswith("| Same start | 2 |"))
        self.assertIn("n/a (n=0, recorded 1 → 1)", rows["Same start"])

    def test_production_tempo_uses_race_specific_orders_and_legacy_expansions(self):
        for race, abilities in (
            ("Terran", (318, 560, 561, 591)),
            ("Protoss", (880, 916, 917, 979)),
        ):
            with self.subTest(race=race):
                hall, basic, advanced, support = abilities
                player = {
                    **host({}, {}, {}, {}, {}),
                    "race": race,
                    "stats": {"expansion_ticks": [8, 12], "first_army": 4},
                    "purchases": [
                        {"tick": 0, "ability": support, "result": 44},
                        {"tick": 4, "ability": basic, "result": 1},
                        {"tick": 8, "ability": advanced, "result": 1},
                        {"tick": 12, "ability": hall, "result": 1},
                    ],
                }
                self.assertEqual(
                    production_tempo(player),
                    {
                        "workers_40": None,
                        "second_expansion_order": None,
                        "basic_order": 4,
                        "advanced_order": 8,
                        "support_order": None,
                    },
                )
                del player["purchases"]
                legacy = production_tempo(player)
                self.assertEqual(legacy["second_expansion_order"], 12)
                self.assertIsNone(legacy["basic_order"])

    def test_income_milestones_use_distinct_halls_and_accepted_commands(self):
        morph = {"ability": 1516, "actors": [9], "result": 1}
        player = {
            "stats": {"mules": [640, 2100]},
            "purchases": [
                dict(morph, tick=4, result=44),
                dict(morph, tick=80),
                dict(morph, tick=104),
                dict(morph, tick=120, actors=[12], result=44),
            ],
        }
        self.assertEqual(
            orbital_tempo(player),
            {"first_orbital": 80, "second_orbital": None, "first_mule": 640},
        )
        player["purchases"].append(dict(morph, tick=700, actors=[12]))
        self.assertEqual(orbital_tempo(player)["second_orbital"], 700)
        self.assertIsNone(orbital_tempo({"stats": {}})["first_mule"])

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

    def test_explicit_named_candidate_pairs_only_with_matching_release_controls(self):
        selected = [("X-T-v-Z", "X", "Terran"), ("XR-Z-v-Z", "XR", "Zerg")]
        self.fixture(self.baseline, selected)
        self.fixture(self.candidate, selected[:1], faster=True, named=True)
        with self.assertRaisesRegex(ValueError, "modes differ"):
            compare(self.baseline, self.candidate)
        pairs = compare(self.baseline, self.candidate, macro_books=True)
        self.assertEqual([pair["id"] for pair in pairs], ["X-T-v-Z"])
        self.assertIsNone(pairs[0]["baseline"]["play_book"])
        self.assertEqual(
            pairs[0]["candidate"]["play_book"], "TvZ-REAPER-FE-111-BIO-TANK"
        )
        rendered = markdown(pairs)
        self.assertIn(
            "ordinary release policy (executable SHA-256 `baseline`)", rendered
        )
        self.assertIn("named macro books (executable SHA-256 `candidate`)", rendered)
        self.assertIn("| First Orbital | Second Orbital | First MULE |", rendered)
        self.assertIn("executables differ", rendered)
        self.assertIn("| X-T-v-Z | TvZ-REAPER-FE-111-BIO-TANK |", rendered)
        with self.assertRaisesRegex(ValueError, "unbooked baseline"):
            compare(self.candidate, self.baseline, macro_books=True)

        self.fixture(self.candidate, [("T-v-Z", "T", "Terran")], named=True)
        with self.assertRaisesRegex(ValueError, "candidate only"):
            compare(self.baseline, self.candidate, macro_books=True)

    def test_named_mode_keeps_input_and_trace_checks_in_both_directions(self):
        selected = [("T-v-Z", "T", "Terran")]
        self.fixture(self.baseline, selected, named=True)
        [row] = self.fixture(self.candidate, selected, named=True)
        self.assertEqual(len(compare(self.baseline, self.candidate)), 1)
        with self.assertRaisesRegex(ValueError, "unbooked baseline"):
            compare(self.baseline, self.candidate, macro_books=True)

        trace = self.candidate.parent / "T-v-Z.json"
        report = json.loads(trace.read_bytes())
        report["host"]["play_book"] = "TvT-DOUBLE-GAS-111-RAVEN-TANK"
        trace.write_text(json.dumps(report))
        with self.assertRaisesRegex(ValueError, "macro book or declared matchup"):
            compare(self.baseline, self.candidate)

        self.fixture(self.baseline, selected)
        self.candidate.write_text(json.dumps([row | {"seed": 25}]))
        with self.assertRaisesRegex(ValueError, "inputs differ in seed"):
            compare(self.baseline, self.candidate, macro_books=True)

        del report["case"]["play_book"]
        trace.write_text(json.dumps(report))
        self.candidate.write_text(json.dumps([row]))
        with self.assertRaisesRegex(ValueError, "matrix and saved trace"):
            compare(self.baseline, self.candidate, macro_books=True)

        self.fixture(self.candidate, selected)
        report = json.loads(trace.read_bytes())
        report["host"]["play_book"] = "TvZ-REAPER-FE-111-BIO-TANK"
        trace.write_text(json.dumps(report))
        with self.assertRaisesRegex(ValueError, "unexpected maxout macro book"):
            compare(self.baseline, self.candidate)

    def test_rejects_mixed_book_modes_even_if_unpaired(self):
        selected = [("T-v-Z", "T", "Terran"), ("Z-v-Z", "Z", "Zerg")]
        rows = self.fixture(self.baseline, selected)
        rows[1]["play_book"] = "ZvZ-16-HATCH-BANE-ROACH"
        self.baseline.write_text(json.dumps(rows))
        self.fixture(self.candidate, selected[:1], named=True)
        with self.assertRaisesRegex(ValueError, "mixed macro book modes"):
            compare(self.baseline, self.candidate, macro_books=True)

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
