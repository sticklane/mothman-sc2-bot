import unittest
from types import SimpleNamespace as Record
from unittest.mock import AsyncMock, patch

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
    @staticmethod
    def order_keys(orders):
        return [drill.command_key(cmd) if isinstance(cmd, dict) else cmd for cmd in orders]

    @staticmethod
    def rejection_keys(rejected):
        return rejected

    def __init__(self, fault=None):
        self.fault = fault
        self.restarts = self.position = 0
        self.clock = drill.RELEASE
        self.calls = []

    async def restart(self):
        self.restarts += 1
        self.position = 0
        self.clock = drill.RELEASE
        worker = unit(7)
        if self.fault == "prefix":
            worker.weapon_cooldown = 1
        return response(worker, self.clock)

    async def advance(self, orders, count):
        self.calls.append((self.restarts, orders, count))
        self.fallback = (
            self.fault == "raid" and self.restarts == 3 and self.clock > drill.RELEASE
        )
        self.raid_orders = (
            [self.restarts]
            if self.fault == "raider" and self.clock > drill.RELEASE
            else []
        )
        self.rejected = []
        if self.restarts == 3 and self.clock > drill.RELEASE and self.fault == "order":
            self.rejected = [{"result": 63}]
        if self.fault == "side_effect" and self.restarts >= 2:
            self.position += 1
        self.position += sum(cmd["ability"] if isinstance(cmd, dict) else cmd for cmd in orders)
        if self.fault == "move" and self.restarts == 1 and self.clock > drill.RELEASE:
            self.position += 1
        if self.fault == "load" and self.restarts == 2 and self.clock == drill.RELEASE:
            self.position += 1
        if self.fault == "prefix_order" and self.restarts:
            self.rejected = [1]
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
        self.assertEqual(
            result["first_observed_change"],
            {"elapsed": 4, "minerals_changed": False, "changed_tags": [7]},
        )
        self.assertEqual(result["orders"], {"before": [1], "after": [2]})
        for ticks in self.history.values():
            self.assertEqual(ticks, [drill.RELEASE + t for t in (0, 4, 8)])
        self.assertEqual(result["first_order_change"], 0)
        self.assertEqual(
            game.calls,
            [
                (run, [cmd], 4)
                for run in range(4)
                for cmd in ((1, 1, 1) if run < 2 else (1, 2, 2))
            ],
        )

    async def test_reject_different_common_history_before_branch(self):
        for fault in ("prefix", "prefix_order"):
            with (
                self.subTest(fault=fault),
                self.assertRaisesRegex(RuntimeError, "common prefix"),
            ):
                await drill.compare(Game(fault), self.controls, response(unit(7)))

    async def test_from_release_records_same_build_and_delayed_divergence(self):
        same = await drill.compare(
            Game(),
            lambda _, t, sides: {s: [1] for s in sides},
            response(unit(7)),
            from_release=True,
        )
        self.assertEqual(same["status"], "verified")
        self.assertIsNone(same["first_order_change"])
        self.assertIsNone(same["first_observed_change"])
        changed = await drill.compare(
            Game(), self.controls, response(unit(7)), from_release=True
        )
        self.assertEqual(changed["tick"], drill.RELEASE)
        self.assertEqual(changed["first_order_change"], 4)
        self.assertEqual(changed["first_observed_change"]["elapsed"], 8)

    async def test_equal_wire_orders_do_not_start_the_comparison(self):
        before = {"ability": 16, "units": [7], "x": 8.0, "y": 32.0}
        after = dict(before, x=8.0000001, point=True, queued=False)
        different = dict(after, x=9.0)

        def controls(_, tick, sides):
            candidate = after if tick == drill.RELEASE else different
            return {side: [before if side == "before" else candidate] for side in sides}

        for from_release in (False, True):
            result = await drill.compare(
                Game(), controls, response(unit(7)), from_release=from_release,
            )
            self.assertEqual(result["status"], "verified")
            self.assertEqual(result["first_order_change"], 4 if from_release else 0)

    def test_wire_order_keys_preserve_target_presence_and_order(self):
        move = {"ability": 16, "units": [1], "x": 0, "y": 0}
        self.assertIsNone(drill.command_target(move))  # Legacy Racket no-target sentinel.
        point = dict(move, point=True)
        self.assertEqual(drill.command_target(point), (0, 0))
        self.assertNotEqual(drill.command_key(move), drill.command_key(point))
        attack = dict(point, ability=23, target=2)
        self.assertEqual(drill.command_key(attack), drill.command_key(dict(attack, x=5)))
        self.assertNotEqual(drill.Game.order_keys([point, attack]), drill.Game.order_keys([attack, point]))

    async def test_identical_orders_cannot_explain_different_observations(self):
        result = await drill.compare(
            Game("side_effect"),
            lambda _, t, sides: {s: [] for s in sides},
            response(unit(7)),
            from_release=True,
            horizon=4,
        )
        self.assertEqual(result["status"], "prefix_mismatch")
        self.assertEqual(result["elapsed"], 4)
        self.assertNotIn("first_observed_change", result)

    async def test_refuse_different_start_or_drift_on_either_repeat(self):
        for fault, status, side in (
            ("load", "restore_mismatch", "after"),
            ("move", "repeat_mismatch", "before"),
            ("order", "order_mismatch", "after"),
            ("raid", "order_mismatch", "after"),
            ("raider", "order_mismatch", "before"),
        ):
            with self.subTest(fault=fault):
                result = await drill.compare(
                    Game(fault), self.controls, response(unit(7))
                )
                self.assertEqual((result["status"], result["side"]), (status, side))
                self.assertNotIn("first_observed_change", result)

    async def test_unchanged_is_not_a_win(self):
        game = Game()
        result = await drill.compare(
            game, lambda _, t, sides: {s: [] for s in sides}, response(unit(7))
        )
        self.assertEqual(result["status"], "unchanged")
        self.assertEqual(game.restarts, 0)

    def test_attacker_targets_visible_worker_and_ignores_order_of_enumeration(self):
        pack = [unit(20, 1, 2, 105), unit(19, 9, 2, 105)]
        hidden = unit(6, 5)
        hidden.display_type = 2
        workers = [unit(10, 2), unit(8, 4), hidden]
        for units in [pack + workers, list(reversed(pack + workers))]:
            orders = drill.raid_order(Record(raw_data=Record(units=units)))
            self.assertEqual(orders, [{"ability": 23, "target": 8, "units": [19, 20]}])

    def test_require_local_mining_or_mineral_return_for_every_worker(self):
        hall, worker, other = unit(1), unit(2), unit(3)
        def validate():
            return drill.validate_mining([worker, other], hall, {10, 11})
        other.orders = [Record(ability_id=3666, target_unit_tag=10)]
        with self.assertRaisesRegex(RuntimeError, "idle"):
            validate()
        for gather, deliver in ((295, 296), (298, 299), (1183, 1184), (3666, 3667)):
            worker.orders = [Record(ability_id=gather, target_unit_tag=11)]
            worker.buff_ids = []
            validate()
            worker.orders[0].target_unit_tag = 12
            with self.assertRaisesRegex(RuntimeError, "locally"):
                validate()
            worker.orders = [Record(ability_id=deliver, target_unit_tag=hall.tag)]
            with self.assertRaisesRegex(RuntimeError, "locally"):
                validate()
            worker.buff_ids = [271]
            self.assertEqual(validate(), dict(workers=2, gathering=1, returning=1))
            worker.pos.x = 20
            with self.assertRaisesRegex(RuntimeError, "away"):
                validate()
            worker.pos.x = 0
            worker.orders[0].target_unit_tag = 15
            with self.assertRaisesRegex(RuntimeError, "locally"):
                validate()

    def test_reapers_split_between_guards_and_probes_and_ignore_shades(self):
        case = drill.defense(Record(probes=None, adepts=None, reapers=2))
        self.assertEqual((case.race, case.worker, case.miners), ("Protoss", 84, 18))
        obs = response(unit(1, 2)).observation.observation
        obs.raw_data.units.extend([
            unit(2, 9, kind=311), unit(3, 10, kind=801),
            unit(10, 10, 2, 49), unit(11, 1, 2, 49),
        ])
        self.assertEqual(drill.raid_order(obs, case), [
            {"ability": 23, "units": [10], "target": 2},
            {"ability": 23, "units": [11], "target": 1},
        ])
        result = dict(drill.summary(obs, case), **drill.details(obs, case))
        self.assertEqual((result["adepts"], result["visible_reapers"]), (1, 2))
        self.assertEqual(list(result["guards"]), [2])
        self.assertEqual(result["visible_reaper_hp"], 40)
        self.assertFalse(result["batteries"])
        battery = unit(4, 0, kind=1910)
        battery.is_powered = True
        battery.energy = 15.5
        obs.raw_data.units.append(battery)
        status = drill.details(obs, case)["batteries"][4]
        self.assertEqual((status["energy"], status["powered"]), (15.5, True))
        before = drill.state(obs)
        battery.is_powered = False
        self.assertNotEqual(before, drill.state(obs))
        before = drill.state(obs)
        obs.raw_data.event = Record(dead_units=[11, 10])
        self.assertEqual(drill.details(obs, case)["dead_units"], [10, 11])
        change = drill.first_change([before], [drill.state(obs)])
        self.assertEqual(change["changed_tags"], [10, 11])

    def test_casts_can_retain_guard_ownership(self):
        obs = response(unit(1, kind=311)).observation.observation
        obs.raw_data.units.extend([unit(2, kind=311), unit(3), unit(4, owner=2, kind=311)])
        casting = [{"ability": 2544, "units": [1]}, {"ability": 23, "units": [2]}]
        self.assertEqual(drill.guard_assignment(obs, casting, True), [2])
        self.assertEqual(drill.guard_assignment(obs, casting, False), [1, 2])

    def test_rust_guards_replace_only_assigned_units(self):
        attack = {"ability": 23, "units": [5, 7, 8], "target": 11}
        move = {"ability": 16, "units": [7], "x": 3}
        self.assertEqual(drill.assign_guards([attack], [7, 8], [move]),
                         [dict(attack, units=[5]), move])
        self.assertEqual(attack["units"], [5, 7, 8])
        self.assertEqual(drill.assign_guards([move], [7], []), [])
        for bad in ([move, move], [attack], [dict(move, units=[])]):
            with self.assertRaises(ValueError):
                drill.assign_guards([], [7], bad)

    def test_probes_attack_their_nearest_drone_with_stable_ties(self):
        case = drill.defense(Record(probes=3))
        self.assertEqual((case.race, case.miners, case.worker), ("Zerg", 16, 104))
        obs = response(unit(1, 2, kind=104)).observation.observation
        obs.raw_data.units.extend([
            unit(2, 8, kind=104), unit(4, 5, 2), unit(3, 3, 2), unit(5, 7, 2)
        ])
        for _ in range(2):
            self.assertEqual(drill.raid_order(obs, case), [
                {"ability": 23, "units": [3, 4], "target": 1},
                {"ability": 23, "units": [5], "target": 2},
            ])
            obs.raw_data.units.reverse()
        result = drill.summary(obs, case)
        self.assertEqual((result["visible_probes"], result["visible_probe_hp_shields"]), (3, 120))
        self.assertNotIn("visible_lings", result)
        self.assertEqual(set(drill.details(obs, case)["drones"]), {1, 2})

    def test_wounded_raider_leaves_without_steering_the_other_attackers(self):
        case = drill.defense(
            Record(probes=None, adepts=3, withdraw_hp=40, shade=False, guards_first=False)
        )
        self.assertEqual((case.race, case.miners, case.worker), ("Terran", 16, 45))
        first, second = unit(1, 2, kind=45), unit(2, 8, kind=45)
        wounded = unit(3, 30, 2, 311)
        attackers = [unit(5, 2, 2, 311), unit(4, 4, 2, 311)]
        for u in attackers:
            u.shield += 1
        obs = Record(raw_data=Record(units=[second, first, wounded, *attackers]))
        self.assertEqual(
            drill.raid_order(obs, case, (12, 4)),
            [
                {"ability": 16, "units": [3], "x": 12, "y": 4},
                {"ability": 23, "units": [4, 5], "target": 1},
            ],
        )
        self.assertEqual(
            drill.raid_order(obs, case._replace(withdraw_hp=0)),
            [{"ability": 23, "units": [3, 4, 5], "target": 2}],
        )
        obs.raw_data.units = [wounded]
        self.assertEqual(
            drill.raid_order(obs, case, (12, 4)),
            [{"ability": 16, "units": [3], "x": 12, "y": 4}],
        )

    def test_visible_raiders_and_guard_health_are_separate_from_worker_survival(self):
        case = drill.defense(
            Record(probes=None, adepts=2, withdraw_hp=70, shade=False, guards_first=False)
        )
        obs = response(unit(1, kind=45)).observation.observation
        hidden = unit(5, 4, 2, 311)
        hidden.display_type = 2
        guard = unit(2, 2, kind=48)
        guard.weapon_cooldown = 7
        guard.orders = [Record(ability_id=23, target_unit_tag=4)]
        obs.raw_data.units.extend([guard, unit(4, 3, 2, 311), hidden])
        result = drill.summary(obs, case)
        self.assertEqual(
            (result["workers"], result["marines"], result["marine_hp"]), (1, 1, 20)
        )
        self.assertEqual(
            (result["visible_adepts"], result["visible_adept_hp_shields"]), (1, 40)
        )
        trace = drill.details(obs, case)
        self.assertEqual(set(trace["raiders"]), {4})
        self.assertEqual(trace["guards"][2]["target"], 4)
        self.assertEqual(trace["guards"][2]["cooldown"], 7)
        self.assertEqual(set(trace["scvs"]), {1})

    def test_raiders_focus_guards_only_when_requested_and_visible(self):
        case = drill.defense(
            Record(probes=None, adepts=1, withdraw_hp=0, shade=False, guards_first=True)
        )
        worker = unit(7, 1, kind=45)
        guard = unit(8, 3, kind=48)
        obs = Record(raw_data=Record(units=[unit(1, 0, 2, 311), worker, guard]))
        self.assertEqual(drill.raid_order(obs, case)[0]["target"], 8)
        self.assertEqual(
            drill.raid_order(obs, case._replace(guards_first=False))[0]["target"], 7
        )
        guard.display_type = 2
        self.assertEqual(drill.raid_order(obs, case)[0]["target"], 7)

    async def test_stale_target_requires_observed_death_and_checks_retry(self):
        import tempfile
        from pathlib import Path
        from unittest.mock import Mock

        obs = response(unit(10, 5))
        obs.SerializeToString = Mock(return_value=b"frame")
        game = Record(response=obs, order_keys=drill.Game.order_keys,
                      submit=AsyncMock(side_effect=[[162], [1]]), observe=AsyncMock())
        runtime = Record(plan=Mock(side_effect=lambda tick, tags, orders: orders))
        result = {"after": {"reaper_deaths": {}}}
        with tempfile.TemporaryDirectory() as tmp:
            check = await drill.stale_target_check(Path(tmp), game, runtime, result)
            self.assertEqual(check["status"], "unavailable")
            game.submit.assert_not_called()
            result["after"]["reaper_deaths"] = {88: 16}
            check = await drill.stale_target_check(Path(tmp), game, runtime, result)
        self.assertEqual(check, {"status": "verified", "target": 88, "actor": 10, "results": [162, 1]})
        self.assertEqual(game.submit.await_count, 2)

    async def test_dispatch_isolated_from_scripted_raiders(self):
        game = object.__new__(drill.Game)
        game.separate_raid = True
        game.submit = AsyncMock(side_effect=[[1], [1]])
        player = {"ability": 23, "units": [1], "target": 2}
        raider = {"ability": 23, "units": [2], "target": 1}
        runtime = object()
        await game.send([player, raider], 1, runtime=runtime)
        self.assertEqual([call.args for call in game.submit.await_args_list],
                         [([player], runtime), ([raider],)])
        game.separate_raid = False
        with self.assertRaises(RuntimeError):
            await game.send([player, raider], 1, runtime=runtime)

    async def test_dispatch_forwards_request_and_real_response_including_rejection(self):
        try:
            from s2clientprotocol import sc2api_pb2 as sc
        except ImportError:
            self.skipTest("requires the arena SC2 client")
        response = sc.Response(id=152)
        response.action.result.extend([1, 2])
        ws = Record(send_bytes=AsyncMock(), receive_bytes=AsyncMock(return_value=response.SerializeToString()))
        game = drill.Game(ws, drill.DEFAULT)
        received = []
        payload = sc.Request(id=152, action=sc.RequestAction()).SerializeToString()
        runtime = Record(pending=True, request_bytes=payload, acknowledge=received.append)
        self.assertEqual(await game.submit([{}, {}], runtime), [1, 2])
        self.assertEqual(received, [response])
        ws.send_bytes.assert_awaited_once_with(payload)
        with self.assertRaises(RuntimeError):
            await game.submit([], runtime)

    def test_invalid_drill_combinations_fail_before_launch(self):
        for flags in (
            ["--lings", "4", "--adepts", "3"],
            ["--flank"],
            ["--rust-guards", "binary"],
            ["--keep-guard-spells"],
            ["--check-stale-target"],
            ["--dispatch-caps", "1", "1", "1"],
            ["--rust-guards", "binary", "--reapers", "6", "--dispatch-caps", "1", "1", "1"],
            ["--rust-guards", "binary", "--reapers", "6", "--from-release", "--dispatch-caps", "nan", "2", "3"],
            ["--reapers", "1", "--split"],
            ["--split"],
            ["--reapers", "8", "--adepts", "3"],
            ["--adepts", "0"],
            ["--omit-moves"],
            ["--shade"],
            ["--guard-start", "behind"],
            ["--horizon", "0"],
            ["--horizon", "7"],
            ["--guards-first"],
            ["--adepts", "3", "--no-battery"],
            ["--withdraw-hp", "10"],
            ["--adepts", "3", "--withdraw-hp", "140"],
        ):
            with (
                self.subTest(flags=flags),
                patch(
                    "sys.argv", ["branch", "before", "after", "--seed", "42", *flags]
                ),
                patch("sys.stderr"),
                patch.object(drill, "launch") as launch,
            ):
                with self.assertRaises(SystemExit) as error:
                    drill.main()
                self.assertEqual(error.exception.code, 2)
                launch.assert_not_called()

    def test_a_different_order_can_have_no_observed_effect_or_a_delayed_one(self):
        start = (100, [(1, 30), (2, 45)])
        self.assertIsNone(drill.first_change([start], [start]))
        self.assertEqual(
            drill.first_change([start] * 3, [start, start, (100, [(1, 20), (3, 45)])]),
            {"elapsed": 8, "minerals_changed": False, "changed_tags": [1, 2, 3]},
        )
        self.assertEqual(
            drill.first_change([start, start], [start, (105, start[1])]),
            {"elapsed": 4, "minerals_changed": True, "changed_tags": []},
        )

    async def test_only_one_guard_move_is_removed_and_both_repeats_must_match(self):
        case = drill.defense(
            Record(probes=None, adepts=3, withdraw_hp=0, shade=False, guards_first=False)
        )
        move = {"ability": 16, "units": [1]}
        attack = {"ability": 23, "units": [1]}
        mixed = {"ability": 16, "units": [1, 7]}

        def frame(i, cd=0):
            guard = unit(1, i, kind=48)
            guard.weapon_cooldown = cd
            return response(guard, drill.RELEASE + drill.STEP * i)

        class Replay:
            def __init__(self, fault=None):
                self.calls = []
                self.fault = fault

            async def restart(self):
                self.calls.append([])
                return frame(0)

            async def advance(self, orders, step):
                self.calls[-1].append(orders)
                i = len(self.calls[-1])
                self.rejected = [3] if self.fault == "reject" and i == 3 else []
                self.raid_orders = []
                self.fallback = self.fault == "prefix" and i == 1
                if self.fault == "repeat" and len(self.calls) == 2 and i == 2:
                    return frame(i, 5)
                return frame(i, 6 if i == 2 else 0)

        frames = []
        rows = []
        for i, orders in enumerate(([attack], [mixed, move, attack], [move], [])):
            obs = frame(i).observation.observation
            frames.append(drill.state(obs))
            rows.append(
                dict(
                    drill.summary(obs, case),
                    **drill.details(obs, case),
                    elapsed=i * drill.STEP,
                    orders=orders,
                    rejected=[],
                    raid_orders=[],
                    raid_fallback=False,
                )
            )

        async def run(game):
            with patch.object(drill, "MOVE_WINDOW", 2 * drill.STEP):
                return await drill.omit_moves(game, case, rows[:-1], frames, rows[-1])

        game = Replay()
        verified, short = await run(game)
        self.assertEqual(game.calls, [[[attack], [mixed, attack], [move]]] * 2)
        self.assertEqual(verified["status"], "verified")
        self.assertEqual(verified["original"]["cooldown_rises"], [])
        self.assertEqual(verified["omitted"]["cooldown_rises"], [[4, 1]])
        self.assertEqual(short["status"], "truncated")
        self.assertNotIn("omitted", short)
        self.assertEqual(rows[1]["orders"], [mixed, move, attack])
        for fault in ("prefix", "repeat"):
            with (
                self.subTest(fault=fault),
                self.assertRaisesRegex(RuntimeError, "mismatch|differ"),
            ):
                await run(Replay(fault))
        rejected, _ = await run(Replay("reject"))
        self.assertEqual(rejected["status"], "rejected_omission")
        self.assertEqual(rejected["rejection"], {"offset": 4, "orders": [3]})
        self.assertNotIn("omitted", rejected)
        rows[2]["rejected"] = [3]
        rejected, _ = await run(Replay())
        self.assertEqual(rejected["status"], "rejected_original")
        self.assertEqual(rejected["rejection"], {"offset": 4, "orders": [3]})
        self.assertNotIn("omitted", rejected)

    async def test_shades_cross_the_line_and_cancel_on_the_original_timeline(self):
        case = drill.defense(
            Record(probes=None, adepts=2, withdraw_hp=0, shade=True, guards_first=False)
        )
        obs = response(unit(7, kind=45), 0).observation.observation
        hidden = unit(25, 1, 2, 801)
        hidden.display_type = 2
        obs.raw_data.units.extend(
            [unit(6, 3, 2, 311), unit(5, 3, 2, 311), unit(23, 2, 2, 801), hidden]
        )
        self.assertEqual(set(drill.details(obs, case)["shades"]), {23})
        self.assertNotIn(
            "shades", drill.details(obs, case._replace(shade=False, guards_first=False))
        )

        def step(age):
            return drill.raid_step(obs, case, (12, 4), (1, 2), age)

        attack = {"ability": 23, "units": [5, 6], "target": 7}
        self.assertEqual(
            step(drill.CANCEL_AT - drill.STEP),
            [attack, {"ability": 16, "units": [23], "x": 1, "y": 2}],
        )
        self.assertEqual(step(drill.CANCEL_AT), [{"ability": 2594, "units": [5, 6]}])
        self.assertEqual(step(drill.CANCEL_AT + drill.STEP), [attack])

        game = drill.Game.__new__(drill.Game)
        game.api = Record(RequestRestartGame=object)
        game.spawn = [10, 20]
        game.populate = AsyncMock(return_value=game.spawn)
        game.call = AsyncMock()
        game.response = response(unit(7))
        game.release = AsyncMock()
        for _ in range(2):
            game.raid_age = drill.HORIZON
            await game.restart()
            self.assertEqual(game.raid_age, 0)
        self.assertEqual(game.release.await_count, 2)
        game.populate.return_value = [1, 2]
        with self.assertRaisesRegex(RuntimeError, "spawn"):
            await game.restart()
