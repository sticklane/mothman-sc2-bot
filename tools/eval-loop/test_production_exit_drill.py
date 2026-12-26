import unittest

from production_exit_drill import DUE, END, HOLE, TRAIN, compare, summarize


def frame(loop, *, queue=(), immortals=(), errors=()):
    return {
        "loop": loop,
        "queue": list(queue),
        "immortals": list(immortals),
        "errors": list(errors),
    }


class ProductionExitTests(unittest.TestCase):
    def test_acceptance_is_distinct_from_delayed_spawn_error(self):
        rows = [
            frame(4, queue=([TRAIN, 0.01],)),
            frame(DUE, queue=([TRAIN, 1.0],), errors=((12, TRAIN, 41), (9, 16, 2))),
            frame(END, queue=([TRAIN, 1.0],)),
        ]
        result = summarize(rows, None)
        self.assertEqual(result["train_errors"], [[DUE, 41]])
        self.assertIsNone(result["birth"])
        self.assertIsNone(result["west_exit"])
        self.assertTrue(result["stuck_queue"])
        self.assertFalse(summarize(rows[:2], None)["stuck_queue"])

    def test_birth_requires_separate_exit_observation(self):
        rows = [
            frame(DUE, immortals=((132, 35.5),)),
            frame(DUE + 4, immortals=((130, 35.5),)),
        ]
        self.assertEqual(summarize(rows, None)["birth"], [DUE, 132, 35.5])
        self.assertIsNone(summarize(rows, None)["west_exit"])
        self.assertFalse(summarize(rows, None)["stuck_queue"])
        rows.append(frame(DUE + 8, immortals=((127, 35.5),)))
        self.assertIsNone(summarize(rows, [DUE, [2]])["west_exit"])
        self.assertEqual(summarize(rows, [DUE, [1]])["west_exit"], DUE + 8)

    def test_pair_checks_prefix_and_foundation(self):
        close = {
            "prefix": (33.5, 138.5),
            "train_response": [1],
            "build_response": [1],
            "foundation": {"loop": 780},
            "zealot_at_due": HOLE,
            "result": {"stuck_queue": True, "train_errors": [[DUE, 41]]},
        }
        moved = close | {
            "foundation": {"loop": 784},
            "result": {"birth": [DUE, 132, 35.5], "west_exit": DUE + 32, "train_errors": []},
        }
        self.assertTrue(all(compare(close, moved).values()))
        moved["result"]["west_exit"] = None
        self.assertFalse(compare(close, moved)["released_on_time"])
        close["result"]["stuck_queue"] = False
        self.assertFalse(compare(close, moved)["reproduced_stall"])
        moved.update(prefix=(134.5, 33.5), foundation=None)
        self.assertFalse(compare(close, moved)["same_prefix"])
        self.assertFalse(compare(close, moved)["both_founded"])


if __name__ == "__main__":
    unittest.main()
