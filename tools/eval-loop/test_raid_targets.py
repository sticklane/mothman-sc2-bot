import unittest

from observe_workers import crossing_queries
from raid_targets import main_pressure, target_samples


def unit(tag, name, *, enemy=False, hp=100, orders=()):
    return [
        tag,
        int(enemy),
        name,
        1,
        2,
        name == "Nexus",
        False,
        True,
        hp,
        100,
        3,
        False,
        0,
        None,
        orders,
    ]


class RaidTargetsTests(unittest.TestCase):
    def test_use_mining_lanes_in_both_directions(self):
        units = [
            unit(1, "Probe"),
            unit(2, "Probe"),
            unit(3, "Stalker"),
            unit(4, "Nexus"),
            unit(5, "Roach", enemy=True),
            unit(6, "Observer"),
        ]
        for u in units[1:]:
            u[3] = 20
        units[-1][6] = True
        sites = {"main": [1, 2], "natural": [21, 2]}
        self.assertEqual(
            crossing_queries(units, sites),
            [("escape", 1, [20, 2]), ("backup", 3, [1, 2])],
        )
        with self.assertRaisesRegex(ValueError, "missing miners"):
            crossing_queries(units[1:], sites)

    def test_only_immediate_current_switches(self):
        worker = unit(1, "Probe", enemy=True)
        hall = unit(2, "Nexus", enemy=True)

        def orders(*queue):
            return [worker, hall, unit(3, "Roach", orders=queue)]

        frames = {
            4: orders([23, 1], [23, 2]),
            8: orders([16, 0]),
            12: orders([23, 2]),
            16: orders([23, 1]),
            20: orders([23, 2 + (1 << 32)]),
        }
        a = target_samples(frames, 4, 12, 2, "roach")
        self.assertEqual(a["samples"], {"worker": 1, "unresolved": 1, "main": 1})
        self.assertEqual(a["worker_to_main"], 0)
        b = target_samples(frames, 4, 20, 2, "roach")
        self.assertEqual(b["first_main"], 8)
        self.assertEqual(b["worker_to_main"], 1)
        self.assertEqual(b["on_main_at_end"], 1)

    def test_ignore_invisible_and_wrong_owner(self):
        hidden = unit(1, "Probe", enemy=True)
        hidden[11] = True
        frames = {
            0: [
                hidden,
                unit(2, "Probe"),
                unit(3, "Roach", orders=[[23, 1]]),
                unit(4, "Roach", orders=[[23, 2]]),
                unit(5, "Roach", enemy=True, orders=[[23, 2]]),
            ]
        }
        self.assertEqual(
            target_samples(frames, 0, 0, 2, "roach")["samples"], {"unresolved": 2}
        )

    def test_late_destruction_is_distinct_from_last_hit(self):
        frames = {36: [unit(2, "Nexus")], 40: [unit(2, "Nexus", hp=5)]}
        a = main_pressure(frames, 36, [1, 2], [])
        self.assertEqual(
            (a["final_hp"], a["last_damage"], a["lost_loop"]), (5, 4, None)
        )
        self.assertNotIn("targets", a)
        b = main_pressure(frames, 36, [1, 2], [{"loop": 8, "state": "destroyed"}])
        self.assertEqual((b["lost_loop"], b["final_hp"]), (8, 0))
        with self.assertRaisesRegex(ValueError, "clocks"):
            main_pressure(frames, 36, [1, 2], [], {36: []}, "roach")
        with self.assertRaisesRegex(ValueError, "missing main"):
            main_pressure({**frames, 44: []}, 36, [1, 2], [])
