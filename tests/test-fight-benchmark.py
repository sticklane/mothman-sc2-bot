"""Keep offline forecasting separate from observed game results."""
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from fight_benchmark import evaluate, observed, score, summary


def marine(tag, hp):
    return dict(tag=tag, type="marine", hp=hp, hp_max=45, shield=0, shield_max=0,
                x=12.5+tag, y=32, energy=0, flying=False)


def fixture():
    start = dict(loop=20, p2_loop=20, p2_source="owner",
                 p1=[marine(1, 45), marine(2, 45)], p2=[marine(3, 45)])
    end = dict(loop=200, p2_loop=200, p2_source="owner", p1=[marine(2, 36)], p2=[])
    return dict(id="combat", scoring_mode="combat", race="Terran", enemy_race="Terran",
                category="test", terrain="open", winner="Mothman", win_type="points",
                p1_start_cnt=2, p2_start_cnt=1, p1_upgrades=[], p2_upgrades=[],
                applied_p1_upgrade_ids=[], applied_p2_upgrade_ids=[],
                fight_snapshots=dict(version=1, horizon_loops=180, flags=[], start=start, end=end))


class Benchmark(unittest.TestCase):
    def test_pool_damage_relative_to_start_and_keep_losing_trade_in_win(self):
        obs = observed(fixture())
        row = score(obs, dict(p1_values=[50, 50], p2_values=[50], action="commit",
                              commit=28, retreat=-9))
        self.assertEqual(row["winner"], "win")
        self.assertAlmostEqual(row["actual"], -10)
        self.assertEqual(summary([row])["paired_sim"], 0)
        self.assertEqual(summary([row])["paired_negative"], 1)
        self.assertEqual(summary([row])["false_gain"], 1)
        self.assertEqual(summary([row])["paired_value"], 0)

    def test_end_must_cover_window_or_ko(self):
        data = fixture()
        data["fight_snapshots"]["end"]["loop"] -= 20
        with self.assertRaisesRegex(ValueError, "short window"):
            observed(data)
        data["win_type"] = "ko"
        self.assertEqual(observed(data)["loops"], 160)

    def test_reject_confounds_keep_observed_energy(self):
        for flag in ("p2_missing", "p2_stale", "cargo", "pre_override", "incomplete_start"):
            data = fixture()
            data["fight_snapshots"]["flags"] = ["energy_override", flag]
            self.assertIn(flag, evaluate([data])["excluded"][0]["reason"])
        data["fight_snapshots"]["flags"] = ["energy_override"]
        self.assertEqual(observed(data)["p1"][0]["energy"], 0)
        data["fight_snapshots"]["end"]["p2"] = [marine(4, 45)]
        with self.assertRaisesRegex(ValueError, "reinforcement"):
            observed(data)

    def test_batch_joins_and_subset_for_direction(self):
        bad = fixture()
        bad["fight_snapshots"]["start"]["p2"][0]["type"] = "bad-type"
        r = evaluate([bad, fixture()])
        self.assertEqual(len(r["excluded"]), 1)
        self.assertEqual(r["summary"]["n"], 1)
        example = r["fights"][0]
        self.assertAlmostEqual(example["actual"], -10)
        self.assertEqual(summary([dict(example, actual=0)])["nonzero"], 0)
        self.assertEqual(summary([dict(example, starting_advantage=0)])["paired"], 0)
        self.assertEqual(summary([dict(example, commit=0)])["abstained"], 1)
        json.dumps(r, allow_nan=False)

    def test_deaths_are_separate_from_partial_damage(self):
        start = observed(fixture())
        start.update(p1_dead=[1], p2_dead=[3])
        r = evaluate([start], tracker=True)
        self.assertEqual(r["summary"]["nonzero"], 0)
        self.assertEqual(r["fights"][0]["actual"], 0)


if __name__ == "__main__":
    unittest.main()
