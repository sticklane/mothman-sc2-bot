import importlib.util
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest


path = Path(__file__).with_name("sc2-tactics-arena.py")
spec = importlib.util.spec_from_file_location("arena_under_test", path)
arena = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = arena
spec.loader.exec_module(arena)


def xy(x, y):
    return SimpleNamespace(x=x, y=y)


class Command:
    def __init__(self, ability, tags, point=None, target=None):
        self.ability_id = ability
        self.unit_tags = tags
        self.target_world_space_pos = point
        self.target_unit_tag = target

    def WhichOneof(self, name):
        if self.target_unit_tag is not None:
            return "target_unit_tag"
        if self.target_world_space_pos is not None:
            return "target_world_space_pos"


class LiveDualAttacks(unittest.TestCase):
    def setUp(self):
        self.dual = arena.TwoBaseDefense((100, 50), (120, 100), {})
        self.dual.setup = {"main": {}, "natural": {"shelter": True}}
        self.dual.assignment = {10: "main", 20: "natural", 21: "natural"}
        self.dual.limit = 200

    def test_counts_live_unit_target_on_the_assigned_front(self):
        # Defensive cohorts can include new workers, so use the rival's
        # current visible target rather than assuming a frozen worker list.
        worker = SimpleNamespace(pos=xy(101, 48), unit_type=arena.UNIT_IDS["scv"])
        self.dual.accepted_rival_command(Command(23, [10, 20, 30], target=100), 4, {100: worker})
        self.assertEqual(self.dual.orders, {"main": 1})
        self.assertEqual(self.dual.setup["main"]["first_attack_loop"], 4)
        self.assertEqual(self.dual.setup["natural"], {"shelter": True})

    def test_counts_one_local_attack_move_for_the_group(self):
        self.dual.accepted_rival_command(Command(3674, [20, 21], point=xy(116, 100)), 8, {})
        self.assertEqual(self.dual.orders, {"natural": 1})

    def test_move_cross_front_unknown_target_and_unassigned_unit_are_ignored(self):
        self.dual.accepted_rival_command(Command(3794, [20], point=xy(120, 98)), 8, {})
        self.dual.accepted_rival_command(Command(3674, [10], point=xy(120, 98)), 8, {})
        self.dual.accepted_rival_command(Command(23, [10], target=123), 8, {})
        self.dual.accepted_rival_command(Command(23, [30], point=xy(100, 49)), 8, {})
        self.assertFalse(self.dual.orders)
        self.assertFalse(self.dual.accepted)

    def test_withdrawal_requires_a_live_move_toward_the_destination(self):
        self.dual.withdraw = (8, 24)
        self.dual.destination = (122, 121)
        self.dual.accepted_rival_command(Command(3794, [20], point=xy(119, 102)), 8, {})
        self.dual.accepted_rival_command(Command(3674, [20], point=xy(120, 100)), 12, {})
        self.assertFalse(self.dual.accepted)
        self.assertEqual(self.dual.orders, {"natural": 1})
        self.dual.accepted_rival_command(Command(16, [20], point=xy(121, 120)), 16, {})
        self.dual.accepted_rival_command(Command(3674, [21], point=xy(120, 102)), 24, {})
        self.assertEqual(self.dual.accepted, {"withdraw": 1, "return": 1})
        self.assertEqual(self.dual.orders, {"natural": 2})

    def test_hall_focus_credits_the_actual_target_kind(self):
        self.dual.hall_focus = 20
        hall = SimpleNamespace(pos=xy(100, 50), unit_type=arena.UNIT_IDS["command-center"])
        worker = SimpleNamespace(pos=xy(100, 47), unit_type=arena.UNIT_IDS["scv"])
        visible = {100: hall, 101: worker}
        self.dual.accepted_rival_command(Command(23, [10], target=101), 4, visible)
        self.dual.accepted_rival_command(Command(23, [10], target=100), 24, visible)
        self.assertEqual(self.dual.target_counts["main"], {"hall": 1, "worker": 1})


if __name__ == "__main__":
    unittest.main()
