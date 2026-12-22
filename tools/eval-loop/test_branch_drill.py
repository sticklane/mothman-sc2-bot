import unittest
from types import SimpleNamespace as Record
from unittest.mock import patch

import branch_drill as drill


def unit(tag, x=0, owner=1, kind=84):
    return Record(
        owner=owner,
        tag=tag,
        unit_type=kind,
        display_type=1,
        pos=Record(x=x, y=0),
        facing=0,
        health=20,
        shield=20,
        energy=0,
        weapon_cooldown=0,
        engaged_target_tag=0,
        buff_ids=[],
        orders=[],
    )


def response(worker, clock=drill.RELEASE):
    obs = Record(
        game_loop=clock,
        raw_data=Record(units=[worker]),
        player_common=Record(minerals=5),
    )
    return Record(observation=Record(observation=obs))


class Game:
    def __init__(self, fault=None):
        self.fault = fault
        self.loads = self.position = 0
        self.clock = drill.RELEASE
        self.calls = []

    async def save(self):
        self.saved = self.position

    async def load(self):
        self.loads += 1
        self.position = self.saved
        worker = unit(7, self.position)
        if self.fault == "load" and self.loads == 4:
            worker.weapon_cooldown = 1
        self.clock = 0
        return response(worker, self.clock)

    async def advance(self, orders, count):
        self.calls.append((self.loads, orders, count))
        self.fallback = self.fault == "raid" and self.loads == 5
        self.rejected = []
        if self.loads == 5 and self.fault == "order":
            self.rejected = [{"result": 63}]
        self.position += sum(orders)
        if self.fault == "move" and self.loads == 3:
            self.position += 1
        self.clock += count
        return response(unit(7, self.position), self.clock)


class BranchDrill(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.history = {"before": [], "after": []}
        self.enterContext(patch.object(drill, "HORIZON", 8))

    def controls(self, _, tick, sides):
        result = {}
        for side in sides:
            self.history[side].append(tick)
            result[side] = [1 if tick == drill.RELEASE or side == "before" else 2]
        return result

    async def test_common_prefix_then_independent_controllers_and_repeats(self):
        game = Game()
        result = await drill.compare(game, self.controls, response(unit(7)))
        self.assertEqual(result["status"], "verified")
        self.assertEqual(result["tick"], drill.RELEASE + 4)
        self.assertEqual(result["orders"], {"before": [1], "after": [2]})
        for ticks in self.history.values():
            self.assertEqual(ticks, [drill.RELEASE + t for t in (0, 4, 8)])
        self.assertEqual(game.calls[:2], [(0, [1], 4), (1, [], 8)])
        self.assertEqual([cmd for _, cmd, _ in game.calls[2:]], [[1]] * 4 + [[2]] * 4)

    async def test_refuse_different_start_or_drift_on_either_repeat(self):
        for fault, status, side in (
            ("load", "restore_mismatch", "after"),
            ("move", "repeat_mismatch", "before"),
            ("order", "order_mismatch", "after"),
            ("raid", "order_mismatch", "after"),
        ):
            with self.subTest(fault=fault):
                result = await drill.compare(
                    Game(fault), self.controls, response(unit(7))
                )
                self.assertEqual((result["status"], result["side"]), (status, side))

    async def test_unchanged_is_not_a_win(self):
        game = Game()
        result = await drill.compare(
            game, lambda _, t, sides: {s: [] for s in sides}, response(unit(7))
        )
        self.assertEqual(result["status"], "unchanged")
        self.assertEqual(game.loads, 0)

    def test_attacker_targets_visible_worker_and_ignores_order_of_enumeration(self):
        pack = [unit(20, 1, 2, 105), unit(19, 9, 2, 105)]
        hidden = unit(6, 5)
        hidden.display_type = 2
        workers = [unit(10, 2), unit(8, 4), hidden]
        for units in [pack + workers, list(reversed(pack + workers))]:
            orders = drill.raid_order(Record(raw_data=Record(units=units)))
            self.assertEqual(orders, [{"ability": 23, "target": 8, "units": [19, 20]}])
