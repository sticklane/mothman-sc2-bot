import json
import tempfile
import unittest
from pathlib import Path

import enemy_forecast as forecast
import enemy_review
import numpy as np
from enemy_vision import STEP, observations, select


def unit(tag, name, enemy=1, cloak=3, blip=False):
    return [
        tag,
        enemy,
        name,
        3.0,
        4.0,
        False,
        False,
        True,
        80,
        80,
        cloak,
        blip,
        0,
        None,
        [],
    ]


def view():
    frames = [
        {"tick": t, "units": [unit(1, "SCV", 0)]} for t in range(0, 2 * STEP + 1, 16)
    ]
    frames[1]["units"].extend([unit(2, "Probe"), unit(3, "Probe")])
    frames[2]["units"].append(unit(2, "Probe"))
    frames[21]["units"].extend(
        [
            unit(11, "DarkTemplar", cloak=1),
            unit(12, "Thor", blip=True),
            unit(13, "Ghost", cloak=2),
        ]
    )
    frames[-1]["units"].append(unit(4, "Tempest"))
    return frames


class EnemyForecastTest(unittest.TestCase):
    def test_workers_follow_observed_bases_and_expire(self):
        frames = view()
        base = unit(10, "Nexus", 0)
        hatch = unit(11, "Hatchery")
        hatch[3] = 71
        near = unit(12, "Drone")
        far = unit(13, "Drone")
        far[3] = 74
        other = unit(14, "Drone")
        other[3] = 40
        frames[20]["units"] += [base, hatch, near, other, far]
        frames[21]["units"] += [base, near, far]
        (_, first), (_, later) = list(observations(frames))
        self.assertEqual(first["workers/our_base"], 1)
        self.assertEqual(first["workers15/their_base"], 1)
        self.assertEqual(first["workers/away"], 1)
        self.assertNotIn("workers/their_base", first)
        self.assertNotIn("workers15/our_base", later)
        base[6] = True
        self.assertNotIn("workers/our_base", next(observations(frames))[1])

    def test_only_visible_history_until_sample(self):
        frames = view()
        (tick, a), (_, b) = list(observations(frames))
        self.assertEqual(tick, STEP)
        self.assertEqual(a["new/Probe"], 2)
        self.assertEqual(a["peak/Probe"], 2)
        self.assertIn("visible/Ghost", a)
        self.assertIn("own/SCV", a)
        self.assertFalse(any(k.endswith(("Thor", "DarkTemplar", "Tempest")) for k in a))
        self.assertNotIn("new/Probe", b)
        self.assertEqual(b["new/Tempest"], 1)
        frames[-1]["units"].clear()
        frames[21]["units"][0][14] = [[777, 987654]]
        self.assertEqual(a, next(observations(frames))[1])

    def test_missing_frame_cannot_be_treated_as_no_contact(self):
        with self.assertRaises(ValueError):
            list(observations(view()[1:]))

    def test_freshness_does_not_double_credit_a_boundary(self):
        self.assertFalse(enemy_review.freshness({"age/Drone": 31}, {"Drone"}, 30))
        self.assertTrue(enemy_review.freshness({"age/Probe": 30}, {"Probe"}, 30))

    def test_target_is_not_required_to_see_a_worker(self):
        row = {
            "sha": "digest",
            "features": [
                [STEP * i, {"age/SCV": 1, "age/Barracks": 1}] for i in range(1, 21)
            ],
        }
        contacts = {
            "rust_first_targets": {
                "digest": {"production": 3 * STEP, "army": 123, "economy": None}
            }
        }
        result = enemy_review.paired_sight([row], contacts)
        self.assertEqual(result["economy"]["sight_alone"], 1)
        self.assertEqual(result["production"]["seen_before"], 1)
        self.assertEqual(result["army"]["absent"], 1)

    def test_label_alignment_and_missing_tail(self):
        labels = {
            str(t * STEP): {
                "minerals": t * 10,
                "gas": t,
                "workers": t,
                "extractors": 1,
                "army": {"Roach": t},
                "upgrades": ["Stimpack"],
            }
            for t in (1, 3, 4, 5)
        }
        game = {"features": list(observations(view())), "targets": labels}
        rows = list(forecast.examples(game, {"own/SCV": 0}))
        x, y, valid = rows[0]
        self.assertEqual(valid, [True, False, True, True, True])
        self.assertEqual(rows[1][-1], [False, True, True, True, False])
        self.assertEqual([a[0] for a in y], [10, 0, 30, 40, 50])
        self.assertEqual(y[3][4 + forecast.UNITS.index("Roach")], 4)
        self.assertEqual(y[4][forecast.ARMY_END + forecast.TECH.index("Stimpack")], 1)
        labels[str(STEP)]["workers"] = 99
        np.testing.assert_array_equal(
            x, next(forecast.examples(game, {"own/SCV": 0}))[0]
        )

    def test_exact_holdout_excludes_opposite_view(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "in").mkdir()
            (root / "out").mkdir()
            queue = [
                {
                    "mid": f"ab-{i}",
                    "side": i,
                    "sha": "ab",
                    "end": 1000,
                    "name": "Mothman-X",
                }
                for i in (1, 2)
            ]
            (root / "in/queue.json").write_text(json.dumps(queue))
            manifest = root / "held.jsonl"
            manifest.write_text(json.dumps({"sha": "ab", "side": 2}))
            for row in queue:
                (root / "out" / (row["mid"] + ".json.gz")).touch()
            self.assertEqual(
                select(root, [manifest], 1), [dict(queue[1], split="test")]
            )

    def test_five_heads_export_and_restore(self):
        weights = {
            "columns": ["seconds"],
            "units": forecast.UNITS,
            "upgrades": forecast.TECH,
            "horizons": forecast.HORIZONS,
        }
        for n, size in enumerate([1, 1, 5 * forecast.N]):
            weights[f"w{n}"] = np.zeros((size, 1), dtype=np.float32)
            weights[f"b{n}"] = np.zeros(size, dtype=np.float32)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "model.npz"
            np.savez(path, **weights)
            restored = forecast.restore(path)
            result = forecast.predict(restored, {"seconds": 30, "unused": 1000})
            self.assertEqual(tuple(result), forecast.HORIZONS)
            self.assertEqual(result[45]["army"]["Marine"], 1.0)
            self.assertEqual(result[60]["upgrades"]["Stimpack"], 0.5)

    def test_scores_exclude_missing_labels(self):
        rows = np.ones((2, 5, forecast.N))
        forecasted = rows.copy()
        forecasted[0] = 0
        mask = np.array([[0] * 5, [1] * 5])
        metrics = forecast.scores(rows, forecasted, mask)
        self.assertEqual(metrics[60]["workers"], 0)
        self.assertEqual(metrics[30]["upgrade_f1"], 1.0)

    def test_composed_heads_preserve_separate_hidden_layers(self):
        rng = np.random.default_rng(5)

        def model(keys, hidden):
            weights = {"columns": keys}
            sizes = [len(keys), hidden, hidden + 1, forecast.N * 5]
            for i in range(3):
                weights[f"w{i}"] = rng.normal(0, 0.1, (sizes[i + 1], sizes[i])).astype(
                    np.float32
                )
                weights[f"b{i}"] = rng.normal(0, 0.1, sizes[i + 1]).astype(np.float32)
            return weights

        simple = model(["seconds", "own/SCV"], 3)
        full = model(["own/SCV", "seconds", "workers/our_base"], 5)
        choice = {
            k: k in ("minerals", "army")
            for k in (*forecast.ECON, "army", "upgrade_brier")
        }
        joined = forecast.combine(simple, full, choice)
        x = np.array([[0.8, 2.0, 0.4], [3.0, 1.0, 0]], dtype=np.float32)
        expected = forecast.forward(simple, x[:, [1, 0]])
        other = forecast.forward(full, x)
        expected[:, :, 0] = other[:, :, 0]
        expected[:, :, 4 : forecast.ARMY_END] = other[:, :, 4 : forecast.ARMY_END]
        np.testing.assert_allclose(forecast.forward(joined, x), expected, rtol=1e-5)
