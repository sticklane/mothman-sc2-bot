import unittest
from collections import Counter
from pathlib import Path
from tempfile import TemporaryDirectory

from maxout_advice import priorities
from maxout_model import (
    STEP,
    capacity_features,
    evaluate,
    expansion_coverage,
    expansion_evidence,
    mechanics_feature,
    quiet_diffs,
    quiet_scores,
    reference_rates,
    sample_rows,
    split_rows,
    tracker_windows,
    write_quiet,
)


def record(events=(), through=3 * STEP):
    return {
        "sha": "replay",
        "side": 1,
        "matchup": "ZvT",
        "through": through,
        "end": through,
        "events": events,
    }


class MacroModelTest(unittest.TestCase):
    def test_worker_review_keeps_gaps_and_exposes_losses_after_the_decision(self):
        side = dict(
            record(through=4 * STEP), id="rush", path="rush.SC2Replay", cohort="release"
        )
        snapshots = [
            (0, Counter(Hatchery=1, Drone=6)),
            (2 * STEP, Counter(Hatchery=1, Drone=4)),
            (3 * STEP, Counter(Hatchery=1)),
        ]
        deliveries = {"workers": [2 * STEP + 3]}
        facts = deliveries | {"lost:workers": [STEP + 1, 2 * STEP, 3 * STEP]}
        first, second, third = rows = list(sample_rows(side, snapshots, facts))
        quiet = next(sample_rows(side, snapshots, deliveries))
        self.assertEqual(first["features"], quiet["features"])
        self.assertEqual(first["labels"], quiet["labels"])
        self.assertNotIn("worker_delivery_review", quiet)
        first_review = first["worker_delivery_review"]
        self.assertEqual(first_review["losses"]["workers"], {"prior": 0, "during": 2})
        self.assertEqual(first_review["first_loss"], STEP + 1)
        self.assertTrue(first["labels"]["worker_gap"])
        self.assertFalse(second["labels"]["worker_gap"])
        self.assertEqual(
            second["worker_delivery_review"]["losses"]["workers"]["during"], 1
        )
        self.assertEqual(third["worker_delivery_review"]["workers_at_start"], 0)

        with TemporaryDirectory() as directory:
            out = Path(directory)
            write_quiet(
                out,
                rows,
                [{"worker_gap": 0.01}] * len(rows),
                {None: {"worker_gap": 0.1}},
                {
                    "worker_gap": {
                        "positives": 1,
                        "windows": 2,
                        "brier": 0.1,
                        "baseline_brier": 0.2,
                    }
                },
            )
            text = (out / "review.md").read_text()
        self.assertIn("Worker deliveries below hall count", text)
        self.assertIn("0/1 (gap)", text)
        self.assertIn("Economic losses began", text)
        self.assertIn("Economic losses continued", text)
        self.assertIn("Workforce already gone", text)

    def test_pressure_uses_only_credited_losses_through_the_decision(self):
        def unit(tick, verb, index, side, name, killer=None):
            return {
                "_gameloop": tick,
                "_event": f"SUnit{verb}Event",
                "m_unitTagIndex": index,
                "m_unitTagRecycle": 1,
                "m_controlPlayerId": side,
                "m_unitTypeName": name,
                "m_killerPlayerId": killer,
            }

        events = [
            unit(0, "Born", 1, 2, "Probe"),
            unit(0, "Born", 2, 2, "Probe"),
            unit(0, "Born", 3, 1, "Drone"),
            unit(3, "Init", 4, 2, "Nexus"),
            unit(5, "Init", 5, 1, "SpawningPool"),
            unit(STEP - 1, "Died", 2, 2, "Probe", 2),
            unit(STEP, "Died", 1, 2, "Probe", 1),
            unit(STEP, "Died", 4, 2, "Nexus", 1),
            unit(STEP + 1, "Died", 3, 1, "Drone", 2),
        ]
        facts = tracker_windows(events, 3 * STEP)
        snapshots = [(0, Counter(Hatchery=1, Drone=12))]
        first, second = sample_rows(record(), snapshots, facts[1], opponent=facts[2])
        self.assertEqual(first["features"]["recent:dealt:workers"], 1)
        self.assertEqual(first["features"]["recent:dealt:bases"], 1)
        self.assertEqual(first["features"]["production_started"], 1)
        self.assertEqual(
            first["expansion_context"]["economic_damage"], {"lost": 0, "dealt": 2}
        )
        self.assertEqual(
            second["expansion_context"]["economic_damage"], {"lost": 1, "dealt": 0}
        )
        self.assertEqual(second["features"]["total:dealt:workers"], 1)

    def test_expansion_evidence_backs_off_in_time_without_pooling_quiet_and_pressure(
        self,
    ):
        row = {
            "sha": "new",
            "matchup": "ZvP",
            "tick": 2 * STEP,
            "labels": {"expansion": False},
            "expansion_context": {
                "expansions_started": 0,
                "production_started": 1,
                "economic_damage": {"lost": 0, "dealt": 0},
                "recent_damage": {"lost:units": 0, "dealt:units": 0},
            },
        }
        train = [
            dict(
                row,
                sha=str(index),
                opening_matched=True,
                tick=STEP,
                labels={"expansion": True},
            )
            for index in range(5)
        ]
        coverage = expansion_coverage(train)
        self.assertEqual(expansion_evidence(row, coverage)["scope"], "adjacent_clock")
        self.assertEqual(expansion_evidence(row, coverage)["status"], "supported")
        rushed = dict(
            row,
            expansion_context=row["expansion_context"]
            | {"economic_damage": {"lost": 0, "dealt": 3}},
        )
        unsupported = [
            dict(rushed, sha=str(index), opening_matched=False) for index in range(10)
        ]
        coverage = expansion_coverage(train + unsupported)
        score = next(
            quiet_scores(
                [rushed], [{"expansion": 0.99}], reference_rates(train), coverage
            )
        )
        forecast = score["forecast"]["expansion"]
        self.assertEqual(forecast["model"], 0.99)
        self.assertEqual(
            forecast["context_evidence"]["status"], "limited_prefix_support"
        )
        self.assertEqual(forecast["context_evidence"]["games"], 10)
        rushed.update(cohort="rush", id="case", side=1, path="case.SC2Replay")
        evidence = {
            "expansion": {
                "positives": 1,
                "windows": 2,
                "brier": 0.1,
                "baseline_brier": 0.2,
            }
        }
        with TemporaryDirectory() as directory:
            out = Path(directory)
            write_quiet(
                out,
                [rushed],
                [{"expansion": 0.99}],
                reference_rates(train),
                evidence,
                coverage,
            )
            review = (out / "review.md").read_text()
        prompts, audit = review.split("## Expansion extrapolations")
        self.assertNotIn("No new town hall foundation", prompts)
        self.assertIn("99.0% | 0 / 3", audit)
        self.assertIn("0 expansion / 0 prefix / 10 games", audit)

    def test_review_filters_unvalidated_heads_and_picks_worst_window_per_replay(self):
        evidence = {
            "worker_gap": {
                "positives": 1,
                "windows": 10,
                "brier": 0.05,
                "baseline_brier": 0.08,
            },
            "scan_attempt": {
                "positives": 1,
                "windows": 10,
                "brier": 0.09,
                "baseline_brier": 0.08,
            },
        }

        def row(tick, p):
            return {
                "sha": "a",
                "side": 1,
                "cohort": "book",
                "id": "T-v-Z",
                "tick": tick,
                "forecast": {
                    "worker_gap": {"observed": True, "model": p},
                    "scan_attempt": {"observed": False, "model": 0.97},
                    "mule": {"observed": False, "model": 0.99},
                },
            }

        items = priorities([row(0, 0.3), row(STEP, 0.1), row(2 * STEP, 0.6)], evidence)
        self.assertEqual(
            [(score, name, r["tick"]) for score, name, r in items],
            [(0.9, "worker_gap", STEP)],
        )

    def test_capacity_features_do_not_see_future_worker_link_failures_or_landings(self):
        def unit(tick, verb, index, name):
            return {
                "_gameloop": tick,
                "_event": f"SUnit{verb}Event",
                "m_unitTagIndex": index,
                "m_unitTagRecycle": 1,
                "m_controlPlayerId": 1,
                "m_unitTypeName": name,
            }

        prefix = [
            unit(0, "Born", 1, "CommandCenter"),
            unit(0, "Born", 2, "Barracks"),
            unit(STEP // 2, "TypeChange", 2, "BarracksFlying"),
        ]
        future = [
            unit(STEP + 1, "Born", 3, "SCV"),
            unit(STEP + 2, "TypeChange", 2, "Barracks"),
            unit(STEP + 3, "Born", 4, "Marine"),
        ]
        early = capacity_features(prefix + future, STEP, {1: "Terran"})[1]
        self.assertEqual(early, capacity_features(prefix, STEP, {1: "Terran"})[1])
        self.assertEqual(early["capacity:Barracks:slot_seconds"], 15)
        self.assertEqual(early["capacity:Barracks:completions"], 0)
        self.assertEqual(early["capacity:worker_gap_seconds"], 18)
        self.assertEqual(early["capacity:worker_links_complete"], 1)

        later = capacity_features(prefix + future, 2 * STEP, {1: "Terran"})[1]
        self.assertEqual(later["capacity:Barracks:completions"], 1)
        self.assertEqual(later["capacity:worker_links_complete"], 0)
        self.assertNotIn("capacity:worker_gap_seconds", later)

        # A later forecast must include a facility opened after 5:00
        # and leave out the delivery just beyond the decision boundary.
        at = STEP * 11
        late = [
            unit(at - STEP // 2, "Born", 5, "Barracks"),
            unit(at + 1, "Born", 6, "Marine"),
        ]
        capacity = capacity_features(late, at, {1: "Terran"})[1]
        self.assertEqual(capacity["capacity:Barracks:slot_seconds"], 15)
        self.assertEqual(capacity["capacity:Barracks:completions"], 0)

    def test_extended_cutoff_requires_complete_label_and_preserves_early_windows(self):
        events = [{"tick": 11 * STEP, "mechanic": "inject", "status": "confirmed"}]
        side = record(events, through=20 * STEP)
        side["end"] = 11 * STEP + STEP // 2
        snapshots = [(0, Counter(Hatchery=1, Drone=12))]
        early = list(sample_rows(side, snapshots, {}))
        extended = list(sample_rows(side, snapshots, {}, through=20 * STEP))
        self.assertEqual(len(early), 9)
        self.assertEqual(extended[:-1], early)
        self.assertEqual(extended[-1]["tick"], 10 * STEP)
        self.assertTrue(extended[-1]["labels"]["inject"])
        self.assertEqual(extended[-1]["features"]["recent:inject"], 0)

    def test_features_stop_at_sample_but_labels_include_horizon_end(self):
        snapshots = [
            (0, Counter(Hatchery=1, Drone=12)),
            (STEP + 1, Counter(Hatchery=2, Drone=13)),
        ]
        facts = {
            "workers": [STEP, STEP + 1, 2 * STEP],
            "army": [2 * STEP + 1],
            "expansion": [2 * STEP],
            "bank": [(STEP, {"minerals": 60}), (STEP + 1, {"minerals": 900})],
        }
        events = [
            {"tick": STEP, "mechanic": "inject", "status": "attempt"},
            {"tick": STEP + 1, "mechanic": "inject", "status": "confirmed"},
        ]
        first = next(sample_rows(record(events), snapshots, facts))
        self.assertEqual(first["features"]["bank:minerals"], 60)
        self.assertEqual(first["features"]["roster:Drone"], 12)
        self.assertEqual(first["features"]["recent:workers"], 1)
        self.assertEqual(first["features"]["recent:inject"], 0)
        self.assertEqual(first["observed"], {"workers": 2, "field": 0, "expansions": 1})
        self.assertEqual(first["labels"]["worker_gap"], False)
        self.assertEqual(first["labels"]["production_gap"], True)
        self.assertEqual(first["labels"]["inject"], True)

    def test_unknown_mechanics_and_inapplicable_producer_labels_are_masked(self):
        row = record(None, through=2 * STEP)
        output = list(sample_rows(row, [(0, Counter())], {}))
        self.assertEqual(len(output), 1)
        self.assertEqual(output[0]["labels"], {"expansion": False})
        row["end"] -= 1
        self.assertEqual(list(sample_rows(row, [(0, Counter())], {})), [])

    def test_scan_attempt_and_prospective_target_type(self):
        row = record(
            [
                {"tick": STEP, "mechanic": "scan", "status": "attempt"},
                {"tick": STEP + 4, "mechanic": "scan", "status": "attempt"},
            ],
            through=2 * STEP,
        )
        row["matchup"] = "TvZ"
        sample = next(sample_rows(row, [(0, Counter())], {}))
        self.assertTrue(sample["labels"]["scan_attempt"])
        self.assertNotIn("scan", sample["labels"])
        self.assertEqual(sample["features"]["recent:scan_attempt"], 1)

        row["matchup"] = "PvZ"
        row["events"] = [
            {
                "tick": STEP,
                "mechanic": "chrono",
                "status": "attempt",
                "target_type": "Nexus",
            },
            {
                "tick": STEP + 4,
                "mechanic": "chrono",
                "status": "attempt",
                "target_type": "Gateway",
            },
        ]
        sample = next(sample_rows(row, [(0, Counter())], {}))
        self.assertEqual(sample["features"]["targets:chrono:bases"], 1)
        self.assertNotIn("targets:chrono:production", sample["features"])

    def test_pro_replay_cannot_cross_even_if_side_differs(self):
        left = {"sha": "same", "side": 1, "split": "train"}
        right = {"sha": "same", "side": 2, "split": "validation"}
        with self.assertRaisesRegex(ValueError, "overlap"):
            split_rows([left, right], [])
        groups = split_rows([left, dict(right, sha="other")], [])
        self.assertEqual(len(groups["train"]), 1)

    def test_scoring_averages_within_each_replay_first(self):
        def row(sha, actual):
            return {
                "sha": sha,
                "matchup": "ZvT",
                "tick": STEP,
                "labels": {"expansion": actual},
            }

        training = [row("train1", False), row("train2", True)]
        valid = [row("a", True), row("a", True), row("b", False)]
        scores = evaluate(valid, [{"expansion": 1}] * 3, reference_rates(training))
        self.assertEqual(scores["expansion"]["brier"], 0.5)
        self.assertEqual(scores["expansion"]["baseline_brier"], 0.25)

    def test_pairs_by_case_seed_and_clock_and_identifies_mechanics_features(self):
        base = {
            "id": "p",
            "map": "map",
            "spawn": (10, 20),
            "seed": 7,
            "matchup": "PvZ",
            "tick": STEP,
            "cohort": "release",
            "observed": {"workers": 1},
            "forecast": {"chrono": {"model": 0.5}},
        }
        trial = dict(
            base,
            cohort="guarded",
            observed={"workers": 3},
            forecast={"chrono": {"model": 0.8}},
        )
        pairs = list(quiet_diffs([base, trial, dict(trial, tick=2 * STEP)]))
        self.assertEqual(len(pairs), 1)
        self.assertTrue(pairs[0]["same_spawn"])
        self.assertFalse(
            next(iter(quiet_diffs([base, dict(trial, spawn=[30, 40])])))["same_spawn"]
        )
        self.assertFalse(list(quiet_diffs([base, dict(trial, map="other")])))
        with self.assertRaisesRegex(ValueError, "duplicate quiet"):
            list(quiet_diffs([base, trial, trial]))
        self.assertEqual(pairs[0]["observations_delta"], {"workers": 2})
        self.assertEqual(pairs[0]["forecast_delta"], {"chrono": 0.3})
        self.assertTrue(mechanics_feature("recent:chrono_attempt"))
        self.assertTrue(mechanics_feature("casters:nexus"))
        self.assertFalse(mechanics_feature("recent:army"))

    def test_tracker_foundation_is_not_a_delivery_and_modes_are_not_births(self):
        def unit(tick, verb, index, name=""):
            return {
                "_gameloop": tick,
                "_event": f"SUnit{verb}Event",
                "m_unitTagIndex": index,
                "m_unitTagRecycle": 1,
                "m_controlPlayerId": 1,
                "m_unitTypeName": name,
            }

        result = tracker_windows(
            [
                unit(0, "Born", 1, "Nexus"),
                unit(5, "Init", 2, "Nexus"),
                unit(6, "Init", 3, "Adept"),
                unit(7, "Done", 3),
                unit(8, "Born", 4, "Observer"),
                unit(9, "TypeChange", 4, "ObserverSiegeMode"),
                unit(10, "Born", 5, "Probe"),
                unit(12, "Born", 6, "Probe"),
            ],
            11,
        )[1]
        self.assertEqual(result["expansion"], [5])
        self.assertEqual(result["army"], [7, 8])
        self.assertEqual(result["workers"], [10])


if __name__ == "__main__":
    unittest.main()
