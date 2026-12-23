import itertools
import tempfile
import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import patch

import native_round_robin as rr


class NativeRoundRobinTests(unittest.TestCase):
    def test_schedule_covers_all_pairings_with_balanced_first_player(self):
        schedule = rr.matches(6791)
        self.assertEqual(len(schedule), 120)
        pairs = {frozenset((match["bot"], match["opponent"])) for match in schedule}
        expected = {frozenset(pair) for pair in itertools.combinations(rr.SLOTS, 2)}
        self.assertEqual(pairs, expected)
        self.assertEqual({match["map"] for match in schedule}, {"AcropolisAIE"})
        self.assertEqual(
            [match["random_seed"] for match in schedule], list(range(6791, 6911))
        )
        first_counts = Counter(match["bot"] for match in schedule)
        self.assertEqual(Counter(first_counts.values()), {7: 8, 8: 8})
        for offset in range(0, len(schedule), 8):
            with self.subTest(round=offset // 8):
                pairings = schedule[offset : offset + 8]
                roster = [
                    match[key] for match in pairings for key in ("bot", "opponent")
                ]
                self.assertCountEqual(roster, rr.SLOTS.keys())
        with self.assertRaisesRegex(ValueError, "uint32"):
            rr.matches(2**32 - 119)

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="native-round-robin-test-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.ladder = self.root / "ladder"
        self.ladder.mkdir()
        self.map = self.root / "maps" / "AcropolisAIE.SC2Map"
        self.map.parent.mkdir()
        self.map.write_bytes(b"map used for this run")
        self.schedule = rr.matches(6791)
        self.schedule_path = self.root / "matches.json"
        rr.write_json(self.schedule_path, self.schedule)
        slots = {}
        for name, (race, suffix) in rr.SLOTS.items():
            archive = self.ladder / f"{name}.zip"
            archive.write_text(name)
            slots[name] = {
                "sha256": rr.digest(archive),
                "race": rr.RACES[race],
                "variant": rr.VARIANTS[suffix],
            }
        self.archives = {name: spec["sha256"] for name, spec in slots.items()}
        rr.write_json(
            self.root / rr.MANIFEST,
            {
                "format_version": 1,
                "matches_sha256": rr.digest(self.schedule_path),
                "map": rr.MAP,
                "map_sha256": rr.digest(self.map),
                "seed": 6791,
                "loop_limit": 33600,
                "slots": slots,
            },
        )

    def run_summary(self, name, rows, *, partial=False, archives=None):
        run = self.root / "runs" / name
        run.mkdir(parents=True, exist_ok=True)
        rr.write_json(
            run / ("partial.json" if partial else "results.json"),
            {
                "max_game_time": 33600,
                "mothman_mode": "zip",
                "archive_sha256": self.archives if archives is None else archives,
                "matches": rows,
            },
        )
        return run

    def row(self, index, *, raw="Player1Win", timed_out=False, exit_code=0):
        task = self.schedule[index]
        return {
            "bot1": task["bot"],
            "bot2": task["opponent"],
            "map": task["map"],
            "random_seed": task["random_seed"],
            "slug": f"game_{index}",
            "raw_result": raw,
            "outcome": "Tie" if raw == "Tie" else "Win",
            "timed_out": timed_out,
            "exit_code": exit_code,
            "game_steps": 33600 if raw == "Tie" else 5001,
        }

    def create_replay(self, run, row):
        path = run / "replays" / f"{row['slug']}.SC2Replay"
        path.parent.mkdir(exist_ok=True)
        path.write_bytes(b"fake replay checked by the decoder fixture")
        row["replay_path"] = str(path)
        return path

    def replay_data(self, row, *, end, result):
        names = [row["bot1"], row["bot2"]]
        races = [rr.SLOTS[name][0] for name in names]
        return {
            "names": names,
            "map": "Acropolis AIE",
            "end": end,
            "result": result,
            "bases": {
                str(side): [race.replace("X", "P"), side, side + 1]
                for side, race in enumerate(races, 1)
            },
        }

    def test_review_resumes_partial_results_and_retries_faults(self):
        initial_loss = self.row(0, raw="Player1Crash")
        cap = self.row(1, raw="Tie")
        attempt = self.run_summary("initial", [], partial=True)
        cap_path = self.create_replay(attempt, cap)
        self.run_summary(
            "initial", [initial_loss, cap, {"raw_result": "Cancelled"}], partial=True
        )
        win = self.row(0)
        bad = self.row(2, raw="Tie")
        retry = self.run_summary("retry", [])
        win_path = self.create_replay(retry, win)
        bad_path = self.create_replay(retry, bad)
        self.run_summary("retry", [win, bad])
        replays = {
            cap_path: self.replay_data(cap, end=33600, result=[0, 0]),
            win_path: self.replay_data(win, end=5000, result=[1, 2]),
            bad_path: self.replay_data(bad, end=33599, result=[0, 0]),
        }
        with (
            patch("play_review.parse", side_effect=replays.__getitem__),
            patch("clips.check_commands", return_value=[]),
        ):
            partial, pending = rr.review(self.root, [attempt])
            report, remaining = rr.review(self.root, [attempt, retry])
        self.assertEqual(partial["totals"]["fault"], 1)
        self.assertEqual(pending, [self.schedule[0], *self.schedule[2:]])
        self.assertEqual(
            report["totals"],
            {"decisive": 1, "capped": 1, "fault": 0, "unverified": 1, "pending": 117},
        )
        self.assertEqual(remaining, self.schedule[2:])
        self.assertEqual(report["standings"][win["bot1"]]["wins"], 1)
        self.assertEqual(report["standings"][win["bot2"]]["losses"], 1)
        self.assertEqual(report["games"][0]["replay_sha256"], rr.digest(win_path))
        self.assertEqual(
            [r["status"] for r in report["games"][0]["attempts"]], ["fault", "decisive"]
        )
        self.assertIn("before loop cap", report["games"][2]["reason"])

    def test_clock_offset_needs_an_exact_terminal_report_from_the_correct_side(self):
        row = self.row(0)
        row["game_steps"] = 5002
        run = self.run_summary("clock", [])
        path = self.create_replay(run, row)
        game = self.replay_data(row, end=5000, result=[1, 2])
        log = run / "logs" / f"{path.stem}_{row['bot2']}.log"
        log.parent.mkdir()
        row["opp_log_path"] = str(log)
        terminal = {
            "race": rr.RACES[game["bases"]["2"][0]],
            "end_tick": 5000,
            "player_id": 2,
            "result": "Defeat",
        }
        with (
            patch("play_review.parse", return_value=game),
            patch("clips.check_commands", return_value=[]),
        ):

            def check():
                return rr.review_match(run, self.schedule[0], row, 33600)

            for change in ({"result": "Victory"}, {"player_id": 1}, {"end_tick": 5002}):
                rr.write_json(log, terminal | change)
                with self.assertRaisesRegex(ValueError, "clock"):
                    check()
            rr.write_json(log, terminal)
            self.assertEqual(check()["clock_witness"], row["bot2"])
            row["game_steps"] = 5004
            with self.assertRaisesRegex(ValueError, "clock"):
                check()

    def test_review_rejects_incorrect_archive_and_out_of_schedule_results(self):
        row = self.row(0, raw="Player1Crash")
        archives = self.archives | {row["bot1"]: "different archive"}
        run = self.run_summary("wrong_archive", [row], archives=archives)
        with self.assertRaisesRegex(ValueError, "runner archive"):
            rr.review(self.root, [run])
        run = self.run_summary("wrong_map", [row | {"map": "different map"}])
        with self.assertRaisesRegex(ValueError, "staged schedule"):
            rr.review(self.root, [run])
        self.map.write_bytes(b"changed map")
        with self.assertRaisesRegex(ValueError, "staged map"):
            rr.review(self.root, [])
