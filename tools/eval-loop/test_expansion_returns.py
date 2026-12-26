import unittest

from expansion_returns import (
    Hall,
    comparison,
    raw_key,
    receipt_window,
    staffing,
    tracker,
)


def worker(tag, x, ability=0, target=0, buffs=()):
    return [tag, x, 0, ability, target, buffs]


def frame(tick, *workers):
    halls = [[20, 20, 0, 0, 0]]
    if tick >= 112:
        halls.append([10, 0, 0, 0, 0])
    return {
        "tick": tick,
        "halls": halls,
        "minerals": [[101, 7, 0], [102, 13, 0]],
        "workers": workers,
    }


class ExpansionReturnsTest(unittest.TestCase):
    def setUp(self):
        self.hall = Hall(10, (0, 0), 100, 112)
        self.ticks = list(range(96, 125, 4))
        self.births = {1: (0, None), 2: (0, None), 3: (104, 20)}
        self.frames = [
            frame(96, worker(1, 13, 298, 102), worker(2, 7, 299, 10, [271])),
            frame(100, worker(1, 11), worker(2, 4, 299, 10, [271])),
            frame(104, worker(1, 9), worker(2, 3, 299, 10, [271])),
            frame(108, worker(1, 7, 298, 101), worker(2, 3, 299, 10, [271])),
            frame(
                112,
                worker(1, 4, 299, 10, [271]),
                worker(2, 3, 299, 10, [271]),
                worker(3, 7, 298, 101),
                worker(4, 7, 298, 101),
                worker(5, 7, 298, 101),
            ),
            frame(
                116,
                worker(1, 2),
                worker(2, 2),
                worker(3, 4, 299, 10, [272]),
                worker(4, 4, 299, 10, [271]),
                worker(5, 4, 299, 10, [273]),
            ),
            frame(120, worker(3, 2), worker(5, 2)),
            frame(124, worker(4, 2)),
        ]

    def test_local_pickups_and_dropoffs_require_continuous_observations(self):
        report = staffing(self.frames, self.ticks, self.hall, self.births)
        self.assertEqual(report["status"], "observed")
        self.assertEqual(report["first_local_return"], (112, 116))
        self.assertEqual(report["first_return_after_completion"], [0, 4])
        self.assertEqual(report["local_returns"], 2)
        self.assertEqual(
            report["returning_workers_by_origin"],
            {"transferred": 1, "newly_trained": 1},
        )
        workers = {w["tag"]: w for w in report["workers"]}
        self.assertEqual(workers[1]["first_near"], 100)
        self.assertEqual(workers[1]["previous_other_line"], 96)
        self.assertTrue(workers[2]["present_at_window_start"])
        self.assertEqual(workers[2]["local_returns"], [])
        self.assertEqual(workers[3]["producer_tag"], 20)
        self.assertEqual(workers[3]["local_returns"], [(116, 120)])
        self.assertEqual(workers[4]["local_returns"], [])
        self.assertEqual(workers[5]["local_returns"], [])

    def test_no_credit_for_another_hall_or_a_missing_hall(self):
        self.frames[4]["workers"][0][4] = 20
        self.frames[6]["halls"].pop()
        report = staffing(self.frames, self.ticks, self.hall, self.births)
        self.assertEqual(report["local_returns"], 0)
        self.assertIsNone(report["first_local_return"])
        self.assertEqual(report["first_site_absence"], 120)

    def test_censoring_discards_partial_measures(self):
        report = staffing(self.frames[:-1], self.ticks, self.hall, self.births)
        self.assertEqual(
            report,
            {"status": "replay_ended_during_observation", "observed_through": 120},
        )
        self.assertEqual(
            comparison(report, {"status": "observed"}), {"status": "incomplete_pair"}
        )
        with self.assertRaisesRegex(ValueError, "expected observation at 100"):
            staffing(
                self.frames[:1] + self.frames[2:], self.ticks, self.hall, self.births
            )

    def test_birth_and_completed_foundation_use_full_tracker_identity(self):
        born = {
            "m_unitTagIndex": 10,
            "m_unitTagRecycle": 1,
            "m_controlPlayerId": 1,
            "m_unitTypeName": b"Nexus",
            "m_x": 30,
            "m_y": 40,
        }
        foundation = dict(born, m_unitTagRecycle=2)
        enemy = dict(born, m_unitTagIndex=55, m_controlPlayerId=2)
        probe = dict(
            born,
            m_unitTagIndex=13,
            m_unitTypeName=b"Probe",
            m_creatorUnitTagIndex=10,
            m_creatorUnitTagRecycle=1,
        )
        done = {"m_unitTagIndex": 10, "m_unitTagRecycle": 2}
        events = [
            dict(fields, _event="Tracker." + kind, _gameloop=tick)
            for kind, tick, fields in [
                ("SUnitBornEvent", 0, born),
                ("SUnitBornEvent", 0, enemy),
                ("SUnitInitEvent", 40, foundation),
                ("SUnitBornEvent", 55, probe),
                ("SUnitDoneEvent", 80, done),
            ]
        ]
        halls, births = tracker(events, 1)
        self.assertEqual([h.completion for h in halls], [0, 80])
        self.assertEqual(halls[1].site, (30.5, 40.5))
        self.assertEqual(births[(13 << 18) | 1], (55, halls[0].tag))
        self.assertEqual(raw_key(halls[0].tag | (1 << 32)), halls[0].tag)

    def test_precompletion_payment_uses_only_accepted_worker_orders(self):
        rows = [
            {
                "tick": tick,
                "ability": ability,
                "result": result,
                "actors": [(1 << 32) | 20],
            }
            for tick, ability, result in [
                (99, 1006, 1),
                (100, 1006, 1),
                (104, 1006, 2),
                (108, 916, 1),
                (111, 1006, 1),
                (112, 1006, 1),
            ]
        ]
        self.assertEqual(
            receipt_window(rows, self.hall),
            [
                {"tick": 100, "producer_tags": [20]},
                {"tick": 111, "producer_tags": [20]},
            ],
        )
        self.assertIsNone(receipt_window(None, self.hall))

    def test_deltas_require_a_matched_site_and_preserve_sampling_bounds(self):
        baseline = {
            "status": "observed",
            "map_sha256": "a",
            "seed": 3,
            "race": "Protoss",
            "opponent": "Protoss",
            "start": (1, 2),
            "site": (3, 4),
            "local_returns": 2,
            "first_return_after_completion": [20, 24],
        }
        candidate = dict(
            baseline, local_returns=3, first_return_after_completion=[12, 16]
        )
        self.assertEqual(
            comparison(baseline, candidate),
            {
                "status": "observed",
                "candidate_minus_baseline_returns": 1,
                "candidate_minus_baseline_first_return_loops": [-12, -4],
            },
        )
        self.assertEqual(
            comparison(baseline, dict(candidate, site=(9, 9))),
            {
                "status": "different_inputs",
                "differences": ["site"],
            },
        )


if __name__ == "__main__":
    unittest.main()
