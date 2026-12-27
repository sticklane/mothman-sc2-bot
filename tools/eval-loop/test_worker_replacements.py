import unittest

from line_pressure import scenario as line_scenario
from worker_replacements import RACES, scenario, threatened_trains


class WorkerReplacementTests(unittest.TestCase):
    def test_frozen_scenarios_only_change_the_friendly_race(self):
        for case in ("side", "turn-58", "turn-55"):
            for race, (hall, worker, *_) in RACES.items():
                with self.subTest(case=case, race=race):
                    original = line_scenario(case)
                    raid = scenario(case, race)
                    self.assertEqual(
                        [u["kind"] for u in raid["front"] if u["ally"]],
                        [hall] * 3 + [worker] * 2,
                    )
                    for row, expected in zip(
                        raid["front"], original["front"], strict=True
                    ):
                        if row["ally"]:
                            row["kind"] = expected["kind"]
                    self.assertEqual(raid, original)

    def test_only_live_local_raiders_and_the_actual_producer_count(self):
        for race, (*_, train, producers) in RACES.items():
            with self.subTest(race=race):
                self.check_train(race, train, producers)

    def check_train(self, race, train, producers):
        def unit(tag, kind, x, y=56.5, *, enemy=True, hp=45):
            return [tag, enemy, kind, x, y, hp, 0, None]

        def command(ability=train, code=1, tags=(1,)):
            return {"ability": ability, "code": code, "tags": tags}

        sample = {
            "tick": 300,
            "commands": [
                command(tags=(1, 2)),
                command(tags=(2,)),
                command(code=2),
                command(ability=16),
                command(tags=(99,)),
            ],
            "units": [
                unit(1, producers[0], 60.5, enemy=False),
                unit(2, producers[0], 37.5, 34.5, enemy=False),
                unit(3, 105, 72.0),
                unit(4, 110, 61.0),
                unit(5, 105, 60.0, hp=0),
                unit(6, 104, 60.0),
                unit(7, 110, 59.0, enemy=False),
                unit(8, 110, 72.01),
            ],
        }
        self.assertEqual(
            threatened_trains([sample], race, {105, 110}),
            [
                {
                    "tick": 300,
                    "producers": [{"tag": 1, "site": "north", "raiders": [3, 4]}],
                }
            ],
        )
        self.assertEqual(threatened_trains([sample], race, {105}), [])
