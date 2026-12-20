import math
import unittest

from parallel_drills import center, controls, field
from parallel_setups import candidates, check_setup, separated
from test_pair_audit import actor


def row(i, kind="kill"):
    return {
        "loop": 0,
        "xy": [40 * i, 10],
        "interaction": {
            "kind": kind,
            "loop": 32,
            "side": 1,
            "tags": [2 * i + 1, 2 * i + 2],
            "source": "Marine",
            "target": "Stalker",
        },
        "peers": {"recent": {"direct": {"side": 1}}},
    }


def setup():
    (s,) = candidates([row(i) for i in range(3)], 3, ["recent"])
    for opt in s["options"]:
        opt["pro"] = {"armies": [{"marine": 1}, {"stalker": 1}], "bases": []}
    return s


def frame():
    f = {}
    for i in range(3):
        a = 2 * i + 1
        f[a] = actor(a, 40 * i, target=a + 1)
        f[a + 1] = actor(a + 1, 40 * i + 2, True)
    return f


class ParallelTests(unittest.TestCase):
    def test_early_center_does_not_hide_two_separated_groups(self):
        rows = [{"xy": [x, 0]} for x in (16, 0, 32, 32, 64)]
        self.assertEqual(len(separated(rows, 3)), 3)
        self.assertEqual(len(separated(rows, 2)), 2)

    def test_require_direct_interactions_and_matching_cohort(self):
        rows = [row(0), row(1), row(2, "near"), row(3)]
        rows[3]["peers"]["2024"] = rows[3]["peers"].pop("recent")
        self.assertFalse(list(candidates(rows, 3, ["recent"])))
        self.assertEqual(len(list(candidates(rows, 3, ["recent", "2024"]))), 1)

    def test_no_union_across_frames_or_credit_at_event(self):
        frames = {t: frame() for t in (0, 16, 32)}
        frames[0][2][11] = True
        frames[16][6][10] = 1
        r = check_setup(setup(), frames, 1, 48, {}, 3)
        self.assertIsNone(r["visible"])
        self.assertEqual(r["sites"][0]["attack"], 16)
        self.assertEqual(r["sites"][0]["loss"], "short")
        self.assertEqual(check_setup(setup(), {}, 1, 0, {}, 3)["status"], "truncated")
        self.assertEqual(
            check_setup(setup(), {0: frame()}, 1, 16, {}, 3)["status"], "partial"
        )

    def test_recheck_both_local_armies_and_keep_original_loss_side(self):
        f = frame()
        f[7] = actor(7, 1, True)
        f[8] = actor(8, 1, True)
        r = check_setup(setup(), {0: f, 16: frame()}, 1, 240, {2: 32}, 3)
        self.assertEqual(r["visible"]["tick"], 0)
        self.assertEqual(r["matched"]["tick"], 16)
        self.assertEqual(r["sites"][0]["loss"], "enemy")
        flip = frame()
        for u in flip.values():
            u[1] = 1 - u[1]
            u[14] = []
        r = check_setup(setup(), {0: flip, 16: flip}, 2, 240, {2: 32}, 3)
        self.assertEqual(r["matched"]["sites"][0]["tags"], [2, 1])
        self.assertEqual(r["sites"][0]["loss"], "own")
        self.assertNotIn("attack", r["sites"][0])

    def test_no_scaling_or_dropping_unspawnable_units(self):
        pts = [[0, 0], [16, 0], [8, 12]]
        xy = center(pts)
        self.assertTrue(all(math.dist(xy, p) <= 9 for p in pts))
        with self.assertRaises(ValueError):
            center([[0, 0], [19, 0]])
        site = {"role": "field", "xy": [0, 10]}
        with self.assertRaises(ValueError):
            field(site, frame().values(), {"marine": "marine"})

    def test_isolate_each_site_without_changing_roster(self):
        fights = [{"source": {"drill_id": str(i)}} for i in range(3)]
        rows = list(controls({"id": "t", "fights": fights}))
        self.assertEqual(len(rows), 6)
        for i in range(3):
            self.assertEqual(rows[2 * i]["fights"][0], fights[i])
            self.assertEqual(rows[2 * i + 1]["fights"], [fights[i]])
