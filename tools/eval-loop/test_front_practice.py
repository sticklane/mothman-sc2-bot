import copy
import unittest
from importlib.util import find_spec

import front_orders as orders
import front_practice as study


def unit(tag, name, x, enemy=0):
    return [
        (1 << 32) + tag,
        enemy,
        name,
        x,
        10.5,
        name == "Hatchery",
        False,
        True,
        40,
        40,
    ]


def scene():
    return [
        unit(1, "Hatchery", 10.5),
        unit(2, "Hatchery", 40.5),
        unit(3, "Marine", 10, 1),
        unit(4, "Marine", 39, 1),
        unit(5, "Drone", 24),
        unit(6, "Roach", 11),
        unit(7, "Marine", 24, 1),
    ]


def fronts(mid=1, split="train", events=()):
    row = {
        "side": 1,
        "tick": 100,
        "x": 10,
        "y": 10,
        "split": split,
        "matchup": "ZvT",
        "name": "Bot",
        "result": 1,
    }
    return orders.snapshot(mid, str(mid), row, scene(), scene(), events)


class FrontTests(unittest.TestCase):
    def test_overlap_cannot_establish_a_second_front(self):
        units = [u for u in scene() if u[0] & 0xFFFFFFFF != 4]
        self.assertEqual(list(orders.visible(units, orders.halls(units))), [(10, 10)])
        left, right = fronts()
        self.assertEqual(left["persisted"], 1)
        self.assertEqual(left["current"]["theirs"]["types"], {"Marine": 2})
        self.assertEqual(right["current"]["theirs"]["types"], {"Marine": 1})
        self.assertTrue(left["current"]["hall"])
        self.assertEqual([r["current"]["workers"] for r in (left, right)], [1, 0])

    def test_unique_losses_and_horizon(self):
        a, b = fronts(
            events=[
                (100, 1, "Drone", 24, 10),
                (101, 1, "Drone", 24, 10),
                (102, 2, "Drone", 40, 10),
                (103, 1, "Drone", 65, 10),
                (100 + orders.WINDOW, 1, "Hatchery", 40, 10),
                (101 + orders.WINDOW, 1, "Hatchery", 10, 10),
            ]
        )
        self.assertEqual((a["lost"], b["lost"]), ([101], []))
        self.assertEqual(
            (a["hall_deaths"], b["hall_deaths"]), ([], [100 + orders.WINDOW])
        )

    def test_retarget_and_tag_mapping(self):
        pair = fronts()
        orders.response(
            pair,
            scene(),
            [
                (100, {6}, "Attack", None, 4),
                (101, {5, 6, 20}, "Attack", None, 3),
                (103, {6}, "Move", [39, 10], None),
                (104, {6}, "Move", [39, 10], None),
            ],
        )
        self.assertEqual([r["first_target"] for r in pair], [1, 3])
        self.assertEqual([len(r["orders"]) for r in pair], [1, 0])
        self.assertEqual(pair[1]["targeted_units"], 1)
        with self.assertRaises(ValueError):
            orders.response(pair, scene() + [unit(6, "Drone", 10)], [])

    def test_deadline_and_unknown_target(self):
        pair = fronts()
        orders.response(
            pair,
            scene(),
            [
                (101, {6}, "Attack", None, 99),
                (100 + orders.RESPONSE, {6}, "Move", [39, 10], None),
                (101 + orders.RESPONSE, {6}, "Move", [10, 10], None),
            ],
        )
        self.assertEqual(pair[0]["departures"], 1)
        self.assertIsNone(pair[0]["first_target"])
        self.assertEqual(pair[1]["first_target"], orders.RESPONSE)

    def test_draw_swaps_sites_and_ignores_future(self):
        a, b, c = fronts(), fronts(2), fronts(3)
        b[0]["current"]["workers"] = 20
        self.assertEqual(study.paired_distance(a, list(reversed(c))), 0)
        arms, _ = study.draw(a, b + c, 1700, 1)
        self.assertEqual(arms["matched"], c)
        self.assertEqual({len(v) for v in arms.values()}, {2})
        changed = copy.deepcopy(c)
        for row in changed:
            row.update(lost=[130], hall_deaths=[150], result=2, orders=[[1]])
        self.assertEqual(
            list(study.encode(c).values()), list(study.encode(changed).values())
        )
        self.assertEqual(study.draw(a, b + changed, 1700, 1)[0]["matched"], changed)
        with self.assertRaises(ValueError):
            study.draw(a, a + b, 1700, 1)
        with self.assertRaises(ValueError):
            study.draw(a, b + fronts(4, "validation"), 1700, 1)

    def test_cover_rewards_other_games_only(self):
        base, rare, b, c = (fronts(i) for i in range(4))
        rare[0]["current"]["theirs"]["types"] = {"Marine": 80}
        repeat = copy.deepcopy(rare)
        for row in repeat:
            row["tick"] += 500
        for pair in (b, c):
            pair[0]["current"]["workers"] = 5
        c.reverse()
        chosen, support = next(study.cover([base], [rare, repeat, b, c]))
        self.assertEqual(chosen, b)
        self.assertEqual(support["closest_improved"]["mid"], 3)
        self.assertEqual(support["other_games"], 1)
        self.assertGreater(support["gain"], 0)
        pool = b + c + rare + repeat
        _, picks = study.draw(base, pool, 1, 1)
        for row in pool:
            row.update(lost=[120], hall_deaths=[200], result=2, orders=[[1]])
        self.assertEqual(study.draw(base, pool, 1, 1)[1], picks)
        self.assertIn(picks[0]["coverage"]["mid"], (2, 3))

    def test_exposure_counts_whole_pairs_and_separates_missing_matchups(self):
        base, new = fronts(1), fronts(2)
        held = fronts(3, "validation")
        other = fronts(4, "validation")
        for row in other:
            row["match"] = "ZvZ"
        base[0]["current"]["workers"] = 5
        arms = {"uniform": new[:1], "matched": base, "coverage": new, "paired": new}
        rows = study.exposure(base, arms, held + other)
        summary = study.exposure_summary(rows)
        self.assertEqual(summary["pairs"], 2)
        self.assertEqual(summary["missing_matchup"], 1)
        self.assertEqual(summary["arms"]["coverage"], {"closer": 1, "first_exact": 1})
        self.assertEqual(summary["arms"]["matched"]["closer"], 0)
        self.assertNotIn("uniform", rows[0]["after"])

    def test_rank_only_different_outcomes_same_tick(self):
        a = fronts(events=[(102, 1, "Drone", 10, 10)])
        b = fronts(2)
        scores = study.score(a + b, [0.8, 0.1, 0.3, 0.8], "lost")
        self.assertEqual(scores["ranking"], {"1": 1})
        self.assertEqual(study.score(a, [0.3, 0.3], "lost")["ranking"], {"1": 0.5})

    @unittest.skipUnless(find_spec("torch"), "requires PyTorch")
    def test_experiment_keeps_replays_disjoint(self):
        data = {
            "parallel": [
                r
                for i in range(5)
                for r in fronts(
                    i, "validation" if i == 4 else "train", [(103, 1, "Drone", 10, 10)]
                )
            ],
            "single": fronts(5, "validation")[:1],
        }
        run = study.experiment(data, budget=1, seeds=[1])
        self.assertEqual(run["extra_sites"], 2)
        self.assertEqual(run["summary"]["lost"]["parallel"]["ranking"]["games"], 1)
        data["single"][0]["sha"] = "0"
        with self.assertRaises(ValueError):
            study.experiment(data, budget=1, seeds=[1])


class MiningTests(unittest.TestCase):
    def test_same_workers_across_bases_and_missing_observations(self):
        import front_mining as mining

        frames = {}
        for dt in mining.OFFSETS:
            frames[100 + dt] = {
                "halls": [[1, 10.5, 10.5, 2, 10], [2, 40.5, 10.5, 0, 0]],
                "enemies": [],
                "workers": [
                    [1, 10, 10, 0],
                    [2, 10, 10, 16],
                    [3, 40 if dt else 10, 10, 3667 if dt else 0],
                    [4, 10 if dt else 40, 10, 0],
                ],
            }
        frames[100]["workers"].append([5, 10, 10, 0])
        left, right = fronts()
        r = mining.follow(left, frames)
        self.assertEqual([r["sampled"], r["no_harvest"], r["idle"]], [4, 2, 1])
        self.assertEqual(r["samples"][-1], [3, 1, 1])
        self.assertEqual(mining.follow(right, frames)["sampled"], 1)
        self.assertEqual(len(mining.requests([left, right])[0]["sample_ticks"]), 6)
        self.assertEqual(r["waiting"], 1)
        late = frames[100 + mining.OFFSETS[-2]]
        late["enemies"].append([48, 20, 11])
        self.assertEqual(mining.follow(left, frames)["waiting"], 0)
        late["enemies"].clear()
        late["halls"][0][-1] = 0
        self.assertEqual(mining.follow(left, frames)["waiting"], 0)
        frames[100]["workers"].append([5, 10, 10, 0])
        with self.assertRaises(ValueError):
            mining.follow(left, frames)

    def test_attach_both_sites_once_and_refuse_stale_worker_report(self):
        import front_mining as mining
        import vision_report as report

        rows = [
            {"mid": 1, "key": ["1", 1, i], "tick": 100, "other": [{}], "split": "train"}
            for i in (1, 2)
        ]
        pair = fronts()
        orders.response(pair, scene(), [])
        sites = {"parallel": pair}
        tracks = [{"mid": 1, "tick": 100, "xy": r["xy"]} for r in pair]
        workers = {
            "input_sha256": report.digest(sites),
            "offsets": list(mining.OFFSETS),
            "tracks": tracks,
        }
        report.responses(rows, sites, workers)
        self.assertEqual(len(rows[0]["fronts"]), 2)
        self.assertNotIn("fronts", rows[1])
        tracks.pop()
        with self.assertRaises(ValueError):
            report.responses(rows, sites, workers)
