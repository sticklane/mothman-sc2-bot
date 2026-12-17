"""Attribution of squad observations across a multi-round tactical duel."""

import importlib.util
import json
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

spec = importlib.util.spec_from_file_location(
    "arena_squads", Path(__file__).resolve().parents[1] / "tools/sc2-tactics-arena.py"
)
arena = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = arena
spec.loader.exec_module(arena)


def event(kind, ident, frame, **data):
    return {"event": kind, "id": ident, "frame": frame, **data}


class TestSquadEvents(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.log = Path(temp.name) / "bot.log"
        self.rows = [
            {"id": "a", "start_loop": 20, "end_loop": 100},
            {"id": "b", "start_loop": 120, "end_loop": 260},
        ]

    def attach(self, side, *records):
        with self.log.open("wb") as out:
            for record in records:
                if isinstance(record, bytes):
                    out.write(record)
                else:
                    out.write(
                        b"bot: [SCBOT_SQUAD] " + json.dumps(record).encode() + b"\n"
                    )
        arena.attach_squad_events(self.rows, side, self.log)
        return [row[f"{side}_squad_events"] for row in self.rows]

    def test_preserves_interleaved_squads_and_original_frames(self):
        first = event("open", 0, 20, wire=[{"tags": [2**60 + 3], "result": 1}])
        second = event("open", 1, 20, ally=[{"tag": 8, "hp": 16.25}])
        close = event("close", 0, 100, dead=[8])
        third = event("open", 2, 120)
        last = event("close", 2, 260)
        self.assertEqual(
            self.attach("p1", first, second, close, third, last),
            [[first, second, close], [third, last]],
        )
        self.assertNotIn("p2_squad_events", self.rows[0])

    def test_open_before_round_or_close_after_round_cannot_label_another_drill(self):
        start = event("open", 3, 99)
        partial = event("open", 4, 260)
        result = self.attach(
            "p1",
            event("open", 1, 19),
            event("close", 1, 30),
            start,
            event("open", 2, 101),
            event("close", 3, 121),
            event("close", 2, 150),
            partial,
            event("close", 4, 261),
        )
        self.assertEqual(result, [[start], [partial]])

    def test_decisions_include_loss_of_all_workers_at_close_and_unclosed_starts(self):
        start = event("open", 2, 20)
        decision = event("decision", 2, 35, workers=[4])
        end = event("close", 2, 70)
        empty = event("decision", 2, 70, workers=[])
        other = event("open", 3, 80)
        partial = event("decision", 3, 100, workers=[])
        result = self.attach(
            "p1",
            start,
            decision,
            end,
            empty,
            event("decision", 2, 71),
            other,
            partial,
            event("decision", 3, 121),
            event("decision", 4, 153),
        )
        self.assertEqual(result, [[start, decision, end, empty, other, partial], []])

    def test_side_ids_are_local_to_one_bot_process(self):
        one = event("open", 5, 33)
        two = event("open", 5, 155)
        end = event("close", 5, 245)
        self.attach("p1", one)
        self.assertEqual(
            self.attach("p2", event("close", 5, 46), two, end), [[], [two, end]]
        )
        self.assertEqual(self.rows[0]["p1_squad_events"], [one])
        self.assertEqual(self.rows[1]["p1_squad_events"], [])

    def test_repeated_events_stay_visible_to_validator_within_one_round(self):
        start = event("open", 7, 75)
        end = event("close", 7, 99)
        self.assertEqual(
            self.attach("p1", start, end, end, event("open", 7, 160)),
            [[start, end, end], []],
        )

    def test_noise_invalid_fields_and_truncated_tail_do_not_erase_start(self):
        start = event("open", 1, 35)
        self.assertEqual(
            self.attach(
                "p1",
                b"\xff[SCBOT_STATE] {}\n[SCBOT_SQUAD] null\n[SCBOT_SQUAD] \xff\n",
                event("open", 3, 22, hp=float("nan")),
                event("open", True, 34),
                event("open", 2, 35.0),
                event("other", 2, 35),
                start,
                b'[SCBOT_SQUAD] {"event":"close"',
            ),
            [[start], []],
        )

    def test_ambiguous_open_is_not_duplicated_at_shared_boundary(self):
        self.rows[1]["start_loop"] = 100
        self.assertEqual(self.attach("p1", event("open", 1, 100)), [[], []])


if __name__ == "__main__":
    unittest.main()
