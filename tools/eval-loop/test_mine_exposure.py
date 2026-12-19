import unittest

from mine_exposure import MINE, STEP, encounters, samples


def unit(tag, x, enemy=False, *, kind=None, order=None):
    return [
        (1 << 32) + tag,
        int(enemy),
        kind or (MINE if enemy else "Probe"),
        x,
        0,
        False,
        False,
        True,
        40,
        40,
        3,
        False,
        0,
        None,
        [order] if order else [],
    ]


def frame(t, *units):
    return {"tick": t, "units": list(units)}


def review(frames, events=()):
    return list(
        encounters(
            frames,
            {"events": events, "units": {"2": [2, 0, MINE, 0, 0, None, []]}},
            1,
            STEP,
        )
    )


class ExposureTests(unittest.TestCase):
    def test_sample_deployments_regardless_of_deaths(self):
        units = {
            1: [1, 2, MINE, 0, 0, None, []],
            2: [
                2,
                80,
                "WidowMine",
                0,
                0,
                None,
                [[96, MINE], [104, "WidowMine"], [120, MINE]],
            ],
        }
        self.assertEqual(samples({"units": units}, 1, 136), list(range(72, 136, STEP)))
        self.assertEqual(samples({"units": units}, 2, 20), [0, 8, 16])
        self.assertFalse(samples({"units": {}}, 1, 200))

    def test_surviving_crossing_and_mining(self):
        mine = unit(2, 0, True)
        frames = [
            frame(0, unit(1, 6), mine),
            frame(8, unit(1, 5, order=[23, (1 << 32) + 2]), mine),
        ]
        frames.extend(
            frame(t, unit(1, 7, order=[298, 42])) for t in range(16, 57, STEP)
        )
        (row,) = review(frames)
        self.assertEqual(row["entry"], "crossing")
        self.assertEqual(row["previous_range"], 6)
        self.assertEqual(row["order"], "attack threat")
        self.assertEqual(row["outcome"], "alive")
        self.assertTrue(row["outside"] and row["mining"])

    def test_quiet_reentry_and_overlap_do_not_double_count_workers(self):
        mines = (unit(2, 3, True), unit(3, 4, True))
        frames = [
            frame(t, unit(1, 0), unit(4, 1.7), *mines) for t in (0, 8, 24, 40, 48)
        ]
        frames.insert(2, frame(16, unit(1, 20), unit(4, 20), *mines))
        rows = review(frames)
        self.assertEqual(len(rows), 6)
        self.assertEqual(sum(r["first"] for r in rows), 2)
        self.assertEqual(set(rows[0]["threats"]), {2, 3})
        self.assertEqual(rows[0]["neighbors"], 1)
        self.assertTrue(all(r["outcome"] == "partial" for r in rows))

    def test_do_not_infer_kills_or_safety_from_missing_workers(self):
        frames = [frame(0, unit(1, 0), unit(2, 4, True))] + [
            frame(t) for t in range(8, 49, 8)
        ]
        self.assertEqual(review(frames)[0]["outcome"], "unknown")
        for killer in (2, 3):
            death = [(24, "kill", 2, killer, 1)]
            row = review(frames, death)[0]
            self.assertEqual(row["outcome"], "killed")
            self.assertEqual(row["same_mine"], killer == 2)
            self.assertEqual(review(frames[:-1], death)[0]["outcome"], "partial")
        self.assertEqual(
            review(frames, [(49, "kill", 2, 2, 1)])[0]["outcome"], "unknown"
        )

    def test_hidden_and_unburrowed_units_do_not_trigger_contact(self):
        hidden = unit(2, 3, True)
        hidden[10] = 1
        blip = unit(3, 4, True)
        blip[11] = True
        self.assertFalse(
            review(
                [frame(0, unit(1, 0), hidden, blip, unit(4, 1, True, kind="WidowMine"))]
            )
        )
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            review([frame(0, unit(1, 0), unit(1, 3, True))])
