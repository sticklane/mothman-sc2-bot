import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

from route_stalls import agreement, compare, routes


def frame(tick, *commands, offset=0):
    return {
        "tick": tick,
        "units": [[1, False, 48, offset, 0, 45], [2, False, 33, 0, 0, 175]],
        "commands": commands,
    }


def attack(*tags):
    return {"tags": tags, "ability": 23, "point": [20, 0], "queue": False, "code": 1}


class RouteTests(unittest.TestCase):
    def test_separate_unit_and_group_repeats(self):
        result = routes(
            [
                frame(4, attack(1)),
                frame(8, attack(1, 2)),
                frame(12, attack(1, 2), offset=0.25),
                frame(676),
            ]
        )
        self.assertEqual(result["repeated_unit_orders"], 3)
        self.assertEqual(result["entirely_repeated_commands"], 1)
        self.assertEqual(
            result["departure_delays"],
            [{"tick": 676, "tag": 1, "kind": 48, "order": 4}],
        )

    def test_siege_during_delay_is_visible_even_after_unsieging(self):
        siege = frame(240)
        siege["units"][1][2] = 32
        result = routes([frame(4, attack(2)), siege, frame(676)])
        self.assertEqual(result["changed_form_during_delay"], [2])

    def test_other_order_or_progress_breaks_streak(self):
        for change in [{"ability": 16}, {"point": [21, 0]}]:
            cases = [
                frame(4, attack(1)),
                frame(8, dict(attack(1), **change)),
                frame(12, attack(1)),
            ]
            self.assertEqual(routes(cases)["repeated_unit_orders"], 0)
        self.assertEqual(
            routes([frame(4, attack(1)), frame(8, attack(1), offset=1)])[
                "repeated_unit_orders"
            ],
            0,
        )

    def test_ignore_rejected_or_queued_and_report_budget_reason(self):
        seen = frame(4, dict(attack(1), queue=True), dict(attack(2), code=41))
        seen["omissions"] = [
            {"tag": 1, "reason": "Budget { epm: true }"},
            {"tag": 2, "reason": "ContinueRecovery"},
        ]
        other = frame(8, attack(1, 2))
        result = routes([seen, other])
        self.assertEqual(result["repeated_unit_orders"], 0)
        self.assertEqual(result["epm_omissions"], 1)

    def test_delay_coverage_joins_tag_and_respects_both_horizons(self):
        samples = [
            {
                "tick": 240,
                "tag": 1,
                "order_tick": 244,
                "order": "attack",
                "predicted_order": "attack",
                "arrival": "home center",
                "zone": "own base 1",
                "predicted_arrival": "own base 1",
            }
        ]
        delays = [
            {"order": 240, "tick": 912, "tag": 2**32 + 1},
            {"order": 248, "tick": 920, "tag": 2},
        ]
        self.assertEqual(agreement(samples, delays, 328)["orders"], 0)
        got = agreement(samples, delays, 332)
        self.assertEqual(got["orders"], 1)
        self.assertEqual(got["other_matches"], 1)
        retry = agreement(samples, delays, 332, {(1, 244)})
        self.assertEqual(retry["other_orders"], 0)
        self.assertEqual(retry["repeat_matches"], 1)
        self.assertEqual(got["delays_with_sampled_order"], [2**32 + 1])
        self.assertEqual(got["arrivals"], 0)
        self.assertEqual(agreement(samples, delays, 480)["crossings"], 1)

    def test_comparison_rejects_short_or_mismatched_evidence(self):
        run = {
            "seed": 7,
            "loop_limit": 16,
            "end_tick": 16,
            "result": "Limit",
            "study": {"start": 4, "frames": []},
        }
        with TemporaryDirectory() as d:
            a, b = Path(d) / "a", Path(d) / "b"
            a.write_text(json.dumps(run))
            b.write_text(json.dumps(dict(run, seed=8)))
            with self.assertRaisesRegex(ValueError, "seed"):
                compare(a, b)
            with self.assertRaisesRegex(ValueError, "common endpoint"):
                compare(a, a, 20)
            with self.assertRaisesRegex(ValueError, "fixed-clock"):
                compare(a, a)
