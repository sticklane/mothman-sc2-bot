import unittest
from types import SimpleNamespace
from typing import ClassVar

from guard_progress import progress
from s2clientprotocol import data_pb2, sc2api_pb2


def frame(tick, units, dead=()):
    obs = sc2api_pb2.Observation(game_loop=tick)
    obs.player_common.player_id = 1
    grid = obs.raw_data.map_state.visibility
    grid.bits_per_pixel = 8
    grid.size.x = 40
    grid.size.y = 1
    grid.data = bytes([2] * 40)
    obs.raw_data.event.dead_units.extend(dead)
    for tag, kind, owner, x, hp, cd in units:
        u = obs.raw_data.units.add(
            tag=tag, unit_type=kind, alliance=owner, display_type=1, health=hp
        )
        u.pos.x = x
        if cd is not None:
            u.weapon_cooldown = cd
    return tick, obs


def records(kinds, counts):
    return [
        {"unit_type": kind, "name": kinds[kind].name, "count": count}
        for kind, count in counts
    ]


class GuardProgressTests(unittest.TestCase):
    kinds: ClassVar = {
        id_: SimpleNamespace(name=name, attributes=attrs)
        for id_, name, attrs in (
            (18, "CommandCenter", [data_pb2.Structure]),
            (45, "SCV", []),
            (48, "Marine", []),
            (51, "Marauder", []),
            (105, "Zergling", []),
        )
    }

    def test_tracks_initial_front_after_units_cross_and_counts_window_end(self):
        marine = (1, 48, 1, 2, 45, 0)
        marauder = (2, 51, 1, 24, 125, 0)
        scv = (3, 45, 1, 3, 45, 0)
        hall = (4, 18, 1, 1, 1500, None)
        ling = (5, 105, 4, 26, 35, None)
        row = {
            "id": "case",
            "start_loop": 100,
            "end_loop": 216,
            "p1_start_tags": [1, 2, 3, 4],
            "two_base_setup": {"main": {"xy": [1, 0]}, "natural": {"xy": [24, 0]}},
            "two_base": {"main": {"workers_lost": 1, "mining_uptime_pct": 70}},
            "workers_lost": 1,
            "minerals_gathered": 500,
        }
        frames = [
            frame(100, [marine, marauder, scv, hall, ling]),
            frame(104, [(1, 48, 1, 23, 45, 12), marauder, (3, 45, 1, 24, 40, 0), hall]),
            frame(208, [marauder, hall, (5, 105, 4, 1, 35, None)], dead=[1, 3]),
            frame(212, [(2, 51, 1, 2, 125, 14), hall]),
            frame(216, [hall], dead=[2]),
        ]
        report = progress(row, frames, self.kinds, data_pb2.Structure, step=4)
        self.assertEqual(report["minerals_gathered"], 500)
        self.assertEqual(report["early_sample_offset"], 112)
        main, natural = (report["fronts"][side] for side in ("main", "natural"))
        self.assertEqual(main["first_guard_shot_loop"], 4)
        self.assertEqual(main["first_worker_hit_loop"], 4)
        self.assertEqual(
            main["guard_deaths_by_early_sample"], records(self.kinds, [(48, 1)])
        )
        self.assertEqual(main["workers_lost"], 1)
        self.assertEqual(main["mining_uptime_pct"], 70)
        self.assertEqual(main["visible_threat_types"], [])
        self.assertEqual(
            natural["visible_threat_types"], records(self.kinds, [(105, 1)])
        )
        self.assertEqual(
            natural["early_resets_by_shooter_type"], records(self.kinds, [(51, 1)])
        )
        self.assertEqual(natural["first_guard_shot_loop"], 112)
        self.assertEqual(
            natural["surviving_guards_at_early_sample"], records(self.kinds, [(51, 1)])
        )
        self.assertEqual(natural["surviving_guards"], [])

    def test_gap_and_absence_are_not_counted_as_shot_and_death(self):
        row = {"id": "one-front", "start_loop": 0, "end_loop": 12}
        frames = [
            frame(0, [(1, 48, 1, 2, 45, 0)]),
            frame(8, [(1, 48, 1, 2, 45, 12)]),
            frame(12, []),
        ]
        report = progress(row, frames, self.kinds, data_pb2.Structure, step=4)
        front = report["fronts"]["all"]
        self.assertIsNone(front["first_guard_shot_loop"])
        self.assertEqual(front["guard_deaths"], [])
        self.assertEqual(front["unaccounted_guards"], records(self.kinds, [(48, 1)]))


if __name__ == "__main__":
    unittest.main()
