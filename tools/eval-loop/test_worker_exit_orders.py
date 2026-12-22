import unittest
from types import SimpleNamespace

from worker_exit_orders import first_change, follow


def gather(*tags, target=4):
    return {
        "units": list(tags),
        "target": target,
        "ability": 3666,
        "queued": False,
        "result": 1,
    }


def worker(x):
    return SimpleNamespace(
        pos=SimpleNamespace(x=x, y=0), health=10, shield=0, orders=[]
    )


class OrderTest(unittest.TestCase):
    def test_only_new_worker_in_a_batch(self):
        sent = {"4": [gather(2, 1)]}
        change = first_change(4, [4], [[gather(1)]], [[gather(1, 2)]], sent)
        self.assertEqual(change["status"], "changed")
        self.assertEqual([c["tag"] for c in change["additions"]], [2])

    def test_change_of_patch_and_real_displacement(self):
        change = first_change(
            4, [4], [[gather(1, target=5)]], [[gather(1)]], {"4": [gather(1)]}
        )
        frames = {4: {1: worker(1)}, 24: {1: worker(3)}, 40: {}}
        out = follow(change, list(frames), frames.get)["workers"][0]
        self.assertEqual(out["displacement"], 2)
        self.assertTrue(out["alive_after_20"])
        self.assertFalse(out["alive_at_end"])

    def test_member_keeps_moving_without_a_new_request(self):
        move = dict(gather(1, 2), ability=16, target=0, x=12, y=15)
        single = dict(move, units=[2])
        change = first_change(4, [4], [[move]], [[single]], {"4": [single]})
        wounded = worker(4)
        wounded.health = 3
        fleeing = worker(1)
        fleeing.orders = [SimpleNamespace(ability_id=16)]
        frames = {4: {1: fleeing}, 24: {1: wounded}}
        report = follow(change, list(frames), frames.get)
        self.assertEqual(report["workers"], [])
        (omitted,) = report["omitted"]
        self.assertEqual(omitted["command"]["tag"], 1)
        self.assertEqual(omitted["order_before"], 16)
        self.assertEqual(omitted["observed_order"], 0)
        self.assertEqual(omitted["health_after_20"], 3)
        self.assertEqual(omitted["displacement"], 3)

    def test_duplicate_omitted_once_without_counting_selection_changes(self):
        old = [gather(2, 1), gather(1)]
        new = [gather(1), gather(2)]
        diff = first_change(4, [4], [old], [new], {"4": new})
        self.assertEqual([c["tag"] for c in diff["removals"]], [1])
        self.assertEqual(diff["additions"], [])

    def test_wrong_trial_snapshot(self):
        a = [[gather(1)], [gather(2)]]
        b = [[gather(1)], [gather(3)]]
        self.assertEqual(
            first_change(4, [4, 8], a, b, {"8": b[1]}),
            {"tick": 4, "status": "trial_mismatch"},
        )

    def test_no_divergence_and_no_later_sample(self):
        self.assertEqual(first_change(0, [0], [[]], [[]], {}), {"status": "unchanged"})
        rejected = dict(gather(1), result=9)
        change = first_change(0, [0], [[]], [[gather(1)]], {"0": [rejected]})
        out = follow(change, [0], lambda t: {1: worker(0)})["workers"][0]
        self.assertNotIn("alive_after_20", out)
        self.assertEqual(out["command"]["result"], 9)
