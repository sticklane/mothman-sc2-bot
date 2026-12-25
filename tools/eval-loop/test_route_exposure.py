import unittest
from types import SimpleNamespace as Obj

from route_exposure import acquired, clearance, update_memory


def point(x, y):
    return Obj(x=x, y=y)


def snapshot(units=(), *, visible=False, dead=()):
    visibility = Obj(
        bits_per_pixel=8, size=point(4, 4), data=bytes([2 if visible else 1]) * 16
    )
    return Obj(
        units=units, map_state=Obj(visibility=visibility), event=Obj(dead_units=dead)
    )


def structure():
    return Obj(
        tag=9,
        alliance=4,
        display_type=1,
        unit_type=24,
        pos=point(1, 1),
        build_progress=1,
    )


def order(target=0, destination=None, ability=23):
    return Obj(
        ability_id=ability,
        target_unit_tag=target,
        target_world_space_pos=destination,
        HasField=lambda key: (
            key == "target_world_space_pos" and destination is not None
        ),
    )


class RouteExposureTests(unittest.TestCase):
    def test_chord_uses_segment_and_handles_zero_length(self):
        self.assertEqual(clearance((0, 0), (10, 0), (5, 3)), 3)
        self.assertEqual(clearance((0, 0), (10, 0), (13, 4)), 5)
        self.assertEqual(clearance((0, 0), (0, 0), (3, 4)), 5)

    def test_fog_retains_last_seen_and_visible_empty_clears(self):
        memory = {}
        names = {24: "Bunker"}
        update_memory(memory, snapshot([structure()], visible=True), names, 4)
        update_memory(memory, snapshot([structure()]), names, 8)
        self.assertEqual(memory[9]["last_seen_loop"], 4)
        self.assertEqual(memory[9]["garrison"], "unknown")
        update_memory(memory, snapshot(visible=True), names, 12)
        self.assertEqual(memory, {})

    def test_incomplete_and_observed_deaths(self):
        memory = {}
        names = {24: "Bunker"}
        bunker = structure()
        bunker.build_progress = 0.9
        update_memory(memory, snapshot([bunker], visible=True), names, 4)
        self.assertEqual(memory, {})
        bunker.build_progress = 1
        update_memory(memory, snapshot([bunker], visible=True), names, 8)
        update_memory(memory, snapshot(dead=[9]), names, 12)
        self.assertEqual(memory, {})

    def test_acquisition_requires_new_active_attack_on_known_defense(self):
        frames = {
            4: {1: Obj(orders=[order(9)])},
            8: {1: Obj(orders=[order(9), order(10)])},
            12: {1: Obj(orders=[order(10), order(destination=point(2, 3))])},
        }
        self.assertEqual(
            acquired(frames, 1, 4, 8, {9, 10}, (2, 3))["status"], "not_observed"
        )
        hit = acquired(frames, 1, 4, 12, {9, 10}, (2, 3))
        self.assertEqual(
            (hit["loop"], hit["defense_tag"], hit["point_attack_retained"]),
            (12, 10, True),
        )
        self.assertEqual(acquired(frames, 1, 4, 12, set(), (2, 3))["status"], "unknown")


if __name__ == "__main__":
    unittest.main()
