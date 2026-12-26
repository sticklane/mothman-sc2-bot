import unittest

from expansion_returns import (
    Hall,
    builder_idle,
    comparison,
    first_return_evidence,
    raw_key,
    receipt_window,
    sample_ticks,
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

    def test_single_loop_sampling_is_opt_in(self):
        self.assertEqual(sample_ticks(self.hall, 6)[-3:], [112, 116, 118])
        self.assertEqual(sample_ticks(self.hall, 6, 1)[-3:], [116, 117, 118])

    def test_builder_idle_requires_stationary_orderless_cargo_free_observations(self):
        hall = Hall(10, (0, 0), 100, 108)
        tag = (1 << 32) | 1
        commands = [
            {"ability": 880, "tick": 95, "target": [0, 0], "result": 1, "actors": [2]},
            {
                "ability": 880,
                "tick": 97,
                "target": [0, 0],
                "result": 1,
                "actors": [tag],
            },
            {"ability": 880, "tick": 99, "target": [0, 0], "result": 2, "actors": [2]},
            {"ability": 880, "tick": 100, "target": [1, 0], "result": 1, "actors": [2]},
        ]
        samples = [
            frame(99, worker(tag, 2, 880)),
            frame(100, worker(tag, 2, 880)),
            frame(101, worker(tag, 2)),
            frame(102, worker(tag, 2)),
            frame(103, worker(tag, 3)),
            frame(104, worker(tag, 3, buffs=(273,))),
            frame(105, worker(tag, 3, buffs=(271,))),
            frame(106, worker(tag, 3, 298)),
            frame(107, worker(tag, 3)),
            frame(108, worker(tag, 3)),
        ]
        report = builder_idle(samples, commands, hall)
        self.assertEqual(report["status"], "observed")
        self.assertEqual(report["raw_worker_tag"], tag)
        self.assertEqual(report["build_order_tick"], 97)
        self.assertEqual(report["visible_builder_loops"], 8)
        self.assertEqual(report["measured_builder_loops"], 8)
        self.assertEqual(report["observed_idle_loops"], 3)
        incomplete = builder_idle(samples[:3] + samples[4:], commands, hall)
        self.assertEqual(incomplete["status"], "incomplete_observations")
        self.assertEqual(incomplete["measured_builder_loops"], 6)
        self.assertEqual(incomplete["observed_idle_loops"], 2)
        self.assertEqual(
            builder_idle(samples, [], hall)["status"], "builder_not_identified"
        )
        self.assertEqual(
            builder_idle(samples, None, hall)["status"], "receipts_unavailable"
        )
        self.assertEqual(
            builder_idle([frame(tick) for tick in range(100, 108)], commands, hall)[
                "status"
            ],
            "builder_not_observed",
        )
        self.assertEqual(
            builder_idle([], commands, hall)["status"], "incomplete_observations"
        )

    def test_first_return_evidence_keeps_raw_worker_tags_and_player_score(self):
        tag = (1 << 32) | 1
        samples = [
            frame(112, worker(tag, 7, 298, 101), worker(2, 3, 299, 20, [271])),
            frame(113, worker(tag, 3, 299, 10, [271]), worker(2, 3, 299, 20, [271])),
            frame(114, worker(tag, 2), worker(2, 2)),
        ]
        report = staffing(samples, [112, 113, 114], self.hall, self.births)
        self.assertEqual(report["first_local_return"], (113, 114))
        evidence = first_return_evidence(samples, report, {113: 100, 114: 110})
        self.assertEqual(
            evidence["workers"],
            [
                {
                    "tracker_tag": 1,
                    "before": samples[1]["workers"][0],
                    "after": samples[2]["workers"][0],
                }
            ],
        )
        self.assertEqual(evidence["player_collected_minerals_delta"], 10)
        self.assertEqual(
            evidence["same_loop_visible_worker_cargo_clear_tags"], [tag, 2]
        )
        self.assertIsNone(
            first_return_evidence(samples, report, {113: 100})[
                "player_collected_minerals_delta"
            ]
        )
        self.assertIsNone(first_return_evidence(samples, {}, {}))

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
