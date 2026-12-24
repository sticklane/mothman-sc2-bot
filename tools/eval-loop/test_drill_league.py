import json
import unittest
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Event
from types import SimpleNamespace

import opponent_drills
from drill_gallery import arena
from drill_league import DuelSlots, fixtures, run, worker_limit
from league_report import (
    comparable,
    economy_pair,
    opening_orders,
    shared_orders,
    verdict,
)


def game(**changes):
    row = {
        "id": "one",
        "winner": "Mothman",
        "win_type": "ko",
        "end_reason": "ko_eliminated",
        "p1_ability_accepted": {"23": 2},
        "macro_buildings_built": 0,
        "macro_workers_trained": 0,
        "allow_macro": False,
        "p1_start_xy": [10, 20],
        "arena_cx": 20,
        "arena_cy": 10,
        "duel_seed": 0,
        "p1_start_types": {"zergling": 20},
        "p2_start_types": {"marine": 6},
        "applied_p1_upgrade_ids": [],
        "applied_p2_upgrade_ids": [],
    }
    return {**row, **changes}


def sample(action, keys, **changes):
    window = {
        "phase": "opening",
        "front": 2,
        "complete": True,
        "actions": [action],
        "peers": [
            {"patch": "5.0.13", "examples": [(k, 1, 60, ["attack"]) for k in keys]}
        ],
    }
    return {"windows": [{**window, **changes}]}


class WorkerSharingTest(unittest.TestCase):
    def setUp(self):
        self.now = 1000
        self.state = {
            "heartbeat": datetime.fromtimestamp(self.now, UTC).isoformat(),
            "status": "running",
            "active": {"cpu": {"lane": "macro"}},
            "sc2_blocker": "another SC2 container is active",
            "next_probe": self.now + 120,
        }

    def test_drain_and_reopen(self):
        self.assertEqual(worker_limit(12, self.state, self.now), 12)
        for elapsed in (60, 120, 135):
            self.assertEqual(worker_limit(12, self.state, self.now + elapsed), 0)
        self.assertEqual(worker_limit(12, self.state, self.now + 301), 12)
        for override in (
            {"disk_blocked": True},
            {"status": "paused"},
            {"intake_error": "failed"},
        ):
            self.assertEqual(worker_limit(12, self.state | override, self.now + 60), 12)

    def test_running_lane_overrides_probe_and_stale_heartbeat(self):
        for lane in ("target", "drill", "screen", "confirm", "external", "unknown"):
            self.state["active"]["sc2"] = {"lane": lane}
            for elapsed in (10, 100, 400):
                self.assertEqual(
                    worker_limit(12, self.state, self.now + elapsed),
                    4 if lane in ("target", "drill") else 0,
                )

    def test_lower_limit_waits_for_in_flight_duels_and_then_reuses_slot(self):
        slots = DuelSlots(9, None)
        checked = Event()
        admitted = Event()

        def limit():
            checked.set()
            return worker_limit(slots.workers, self.state, self.now)

        def waiting_duel():
            with slots.claim():
                admitted.set()

        with ThreadPoolExecutor(1) as pool:
            with slots.claim():
                with slots.claim():
                    # Two duels are running when eight slots are reserved.
                    self.state["active"]["sc2"] = {"lane": "target"}
                    slots.limit = limit
                    pending = pool.submit(waiting_duel)
                    self.assertTrue(checked.wait(2))
                    self.assertFalse(admitted.is_set())
                self.assertEqual(slots.busy, 1)
                self.assertFalse(admitted.is_set())
            pending.result(timeout=2)
            self.assertTrue(admitted.is_set())
            self.assertEqual(slots.busy, 0)

    def test_resume_skips_results_even_without_admission(self):
        with TemporaryDirectory() as temp:
            folder = Path(temp)
            slots = DuelSlots(12, folder)
            self.assertEqual(slots.limit(), 0)
            args = SimpleNamespace(out=folder, slots=slots)
            result = folder / "case" / "Mothman"
            result.mkdir(parents=True)
            (result / "status.json").write_text('{"state": "played"}')
            self.assertEqual(
                run(args, {"case": "case"}, "Mothman"), {"state": "played"}
            )
            self.state["active"]["sc2"] = {"lane": "target"}
            (folder / "status.json").write_text(json.dumps(self.state))
            self.assertEqual(slots.limit(), 4)
            with self.assertRaises(ValueError), slots.claim():
                self.assertEqual(slots.busy, 1)
                raise ValueError("worker failed")
            self.assertEqual(slots.busy, 0)
            self.assertEqual(DuelSlots(6, None).limit(), 6)


class LeagueTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.arena = arena()

    def test_same_verdict_can_hide_income_loss(self):
        base = game(
            winner="MicroDummy",
            scoring_mode="mineral-defense",
            end_reason="mineral_defense_complete",
            start_loop=12,
            end_loop=212,
            minerals_gathered=0,
            workers_lost=0,
            net_econ_score=0,
            pass_net_econ_min=250,
            mining_uptime_pct=0.8,
            mining_uptime_basis="active-order",
        )
        other = {
            **base,
            "minerals_gathered": 290,
            "workers_lost": 2,
            "net_econ_score": 190,
            "mining_uptime_pct": 32.1,
        }
        recovery = economy_pair(
            {**base, "recovery_loops": 0, "recovery_minerals": None},
            {**other, "recovery_loops": 128, "recovery_minerals": 0},
        )
        self.assertNotIn("control_recovery_minerals", recovery)
        self.assertEqual(recovery["recovery_minerals"], 0)
        self.assertEqual(recovery["recovery_loops"], 128)
        pair = economy_pair(base, other)
        self.assertEqual(
            (
                pair["minerals_delta"],
                pair["lost_delta"],
                pair["net_delta"],
                pair["uptime_delta_pp"],
            ),
            (290, 2, 190, 31.3),
        )
        self.assertNotIn(
            "uptime_delta_pp",
            economy_pair(base, {**other, "mining_uptime_basis": "legacy"}),
        )
        for changes in (
            {"end_loop": 211},
            {"pass_net_econ_min": 100},
            {"duel_seed": 1},
            {"end_reason": "early_match_end"},
            {"p1_ability_accepted": {}},
            {"workers_lost": None},
        ):
            self.assertIsNone(economy_pair(base, {**other, **changes}))

    def test_schedule(self):
        catalog = {
            "scenarios": [
                {"id": "z", "our_race": "Zerg"},
                {"id": "p", "our_race": "Protoss"},
            ],
            "maps": {"p": "B.SC2Map"},
        }
        roster = [{"name": "random", "race": "R"}, {"name": "zerg", "race": "Z"}]
        a, b = fixtures(catalog, roster)
        self.assertEqual(a["bots"], ["Mothman", "random", "zerg"])
        self.assertEqual(b["bots"], ["Mothman", "random"])
        self.assertEqual(b["map"], "B.SC2Map")
        self.assertEqual(list(fixtures(catalog, roster)), [a, b])
        with self.assertRaises(ValueError):
            list(fixtures(catalog, roster * 2))
        with self.assertRaises(ValueError):
            list(fixtures(catalog, [{"name": "../other", "race": "P"}]))

    def test_package(self):
        with TemporaryDirectory() as name:
            directory = Path(name)
            bots = directory / "bots"
            (bots / "demo").mkdir(parents=True)
            (bots / "demo" / "run.py").touch()
            meta = {
                "name": "demo",
                "entrypoint": "run.py",
                "type": "python",
                "race": "Z",
            }
            (bots / "roster.json").write_text(json.dumps([meta]))
            self.assertTrue(
                self.arena.challenger_mount(directory, "demo", "Zerg")[1].endswith(
                    ":ro"
                )
            )
            with self.assertRaises(ValueError):
                self.arena.challenger_mount(directory, "demo", "Protoss")
            self.assertNotIn(
                "DRILL_CONTINUOUS_CLOCK=1",
                self.arena.challenger_mount(directory, "demo", "Zerg"),
            )
            meta["continuous_clock"] = True
            (bots / "roster.json").write_text(json.dumps([meta]))
            self.assertIn(
                "DRILL_CONTINUOUS_CLOCK=1",
                self.arena.challenger_mount(directory, "demo", "Zerg"),
            )
            meta["entrypoint"] = "../roster.json"
            (bots / "roster.json").write_text(json.dumps([meta]))
            with self.assertRaises(ValueError):
                self.arena.challenger_mount(directory, "demo", "Zerg")

    def test_pair_requires_same_complete_runby_duration(self):
        window = {"complete": True, "limit": 960, "owner_loop": 1136}
        base = game(runby_window=window, start_loop=176, end_loop=1136)
        other = game(
            runby_window={**window, "owner_loop": 1140}, start_loop=180, end_loop=1140
        )
        self.assertEqual(comparable(base, other), "paired")
        for invalid in [
            None,
            {**window, "limit": 672},
            window,
            {**window, "complete": False},
        ]:
            self.assertNotEqual(
                comparable(base, {**other, "runby_window": invalid}), "paired"
            )

    def test_opening_orders_respect_the_starting_roster_and_loss_boundary(self):
        a, b = 2**32 + 4, 2**32 + 5
        row = {
            "start_loop": 20,
            "end_loop": 60,
            "p1_start_cnt": 2,
            "fight_snapshots": {"start": {"p1": [{"tag": a}, {"tag": b}]}},
            "p1_command_log": [
                [16, 23, 1, [b]],
                [20, 23, 1, [a, 7]],
                [24, 23, 1, [a]],
                [28, 23, 3, [b]],
                [32, 23, 1, [b]],
            ],
        }
        self.assertEqual(
            opening_orders(row, {4: 32, 7: 21}),
            {"starting_units": 2, "ordered_units": 1, "first_loss_loop": 12},
        )
        self.assertEqual(
            opening_orders(row, {}),
            {"starting_units": 2, "ordered_units": 2, "first_loss_loop": None},
        )
        self.assertEqual(opening_orders(row | {"p1_start_cnt": 3}, {}), {})
        self.assertEqual(opening_orders(row | {"p1_command_log": None}, {}), {})

    def test_opponent_catalog(self):
        data = opponent_drills.catalog()
        with TemporaryDirectory() as name:
            path = Path(name) / "cases.json"
            path.write_text(json.dumps(data))
            specs = self.arena.load_scenarios(str(path))
        cases = {case.id: case for case in specs}
        self.assertEqual(len(cases), 44)
        runs = {r["id"]: r for r in fixtures(data, [])}
        for key, counts in (("edge", [3, 2]), ("mass", [5, 4]), ("nest", [7, 6])):
            line = cases[f"sc2-real-zvz-waves-{key}line"]
            rear = cases[f"sc2-real-zvz-waves-{key}rear"]
            transfer = cases[f"sc2-real-pvz-waves-pro{key}rear"]
            home = cases[f"sc2-real-zvz-waves-{key}home"]
            bare = cases[f"sc2-real-zvz-waves-{key}bare"]
            self.assertEqual(runs[home.id]["seed"], runs[bare.id]["seed"])
            self.assertNotEqual(runs[home.id]["case"], runs[bare.id]["case"])
            self.assertTrue(home.home_workers)
            self.assertFalse(bare.home_workers)
            self.assertFalse(home.allow_macro)
            self.assertEqual(home.fights, bare.fights)
            self.assertEqual(home.fights[0][1:], (line.p1_units, line.p2_units))
            if key != "edge":
                for suffix, count in (("front", 1), ("stack", 1), ("split", 2)):
                    variant = cases[f"sc2-real-zvz-waves-{key}{suffix}"]
                    self.assertTrue(variant.home_workers)
                    self.assertEqual(runs[variant.id]["seed"], runs[home.id]["seed"])
                    _, allies, foes = variant.fights[0]
                    self.assertEqual(foes, line.p2_units)
                    self.assertEqual(allies[0], line.p1_units[0])
                    self.assertEqual(len(allies[1:]), count)
                    self.assertEqual(
                        sum(n for k, n, *_ in allies if k == "zergling"), 27
                    )
            self.assertEqual(transfer.p2_units, rear.p2_units)
            self.assertEqual(transfer.our_race, "Protoss")
            self.assertEqual(list(transfer.p1_units[1]), ["zealot", 7, -19.0, 2.5])
            self.assertEqual(line.p2_units, rear.p2_units)
            self.assertEqual([u[1] for u in rear.p2_units], counts)
            self.assertEqual(line.p1_units[0], rear.p1_units[0])
            self.assertEqual(list(line.p1_units[1]), ["zergling", 27, -5.0, 2.5])
            self.assertEqual(list(rear.p1_units[1]), ["zergling", 27, -19.0, 2.5])
        fixed = [case for case in cases.values() if case.fixed_runby_window]
        self.assertEqual(len(fixed), 8)
        self.assertTrue(
            all(
                case.scoring_mode == "worker-runby" and case.use_p2_main_base
                for case in fixed
            )
        )
        self.assertEqual(cases["secondp"].max_loops, 960)
        self.assertEqual(cases["marines"].p2_units[1][1], 4)
        self.assertEqual(cases["detour"].p1_units[0][3], 5.0)
        self.assertEqual(len(list(fixtures(data, []))), len(cases))
        self.assertEqual(
            {k for k, v in cases.items() if v.measure_recovery},
            {"holdshort", "smallraid", "holdbudget"},
        )
        self.assertEqual(cases["holdbudget"].p1_minerals, 100)
        self.assertEqual(cases["holdshort"].p1_minerals, 75)
        self.assertEqual(cases["holdbudget"].p2_units, cases["holdshort"].p2_units)
        self.assertFalse(cases["gatefixed"].allow_macro)
        self.assertTrue(cases["rushgate"].allow_macro)
        self.assertEqual(
            cases["gatefixed"].p1_starter_buildings,
            cases["rushgate"].p1_starter_buildings,
        )
        self.assertEqual(cases[opponent_drills.RAID].p2_units[1][1], 1)
        self.assertEqual(cases["raidheavy"].p2_units[1][1], 2)
        errors = self.arena.validate_scenarios(specs)
        self.assertFalse([e for e in errors if any(key in e for key in cases)], errors)

    def test_recovery_metrics(self):
        metrics = self.arena.recovery_metrics
        self.assertIsNone(metrics({}, 100)["recovery_minerals"])
        state = {"rush_clear": (120, 35), "econ_cur_minerals": 155}
        self.assertEqual(
            metrics(state, 420),
            {"rush_clear_loop": 120, "recovery_loops": 300, "recovery_minerals": 120},
        )

    def test_block_only_production(self):
        def command(ability):
            return SimpleNamespace(
                action_raw=SimpleNamespace(
                    unit_command=SimpleNamespace(ability_id=ability)
                )
            )

        actions = [command(i) for i in (524, 23, 1006, 16)]
        self.assertEqual(self.arena.block_production(actions), [0, 2])
        self.assertEqual(
            [a.action_raw.unit_command.ability_id for a in actions], [23, 16]
        )

    def test_command_control(self):
        def command(ability):
            raw = SimpleNamespace(
                unit_command=SimpleNamespace(ability_id=ability),
                HasField=lambda _: True,
            )
            return SimpleNamespace(action_raw=raw, HasField=lambda _: True)

        state = {}
        actions = [command(i) for i in (16, 23, 16, 18)]
        mode = "no-move-after-attack"
        self.assertEqual(self.arena.control_orders(actions, mode, state), [2])
        self.assertEqual(self.arena.control_orders([command(16)], mode, state), [0])
        self.assertEqual(state["suppressed"], 2)
        self.assertEqual(self.arena.control_orders(actions, "passive", {}), [0, 1, 2])
        self.assertFalse(actions)

    def test_reject_incomparable(self):
        self.assertEqual(comparable(game(), game()), "paired")
        for changes in (
            {"p1_start_xy": [1, 2]},
            {"duel_seed": 1},
            {"arena_cx": 9},
            {"p1_start_types": {}},
            {"applied_p1_upgrade_ids": [86]},
            {"macro_workers_trained": 1},
            {"end_reason": "early_match_end"},
            {"p1_ability_accepted": {}},
            {"win_type": "invalid_setup"},
        ):
            self.assertNotEqual(comparable(game(), game(**changes)), "paired")
            self.assertNotEqual(comparable(game(**changes), game()), "paired")
        self.assertEqual(verdict(game()), "win")
        self.assertEqual(verdict(game(end_reason="early_match_end")), "")

    def test_mining_commands_do_not_prove_army_control(self):
        fight = {"orders": 0, "starting_tags": [[31], [17]]}

        def sample(*fronts, valid=True):
            return game(concurrent={"valid": valid, "fights": fronts})

        passive = sample(fight)
        self.assertEqual(verdict(passive), "win")
        self.assertEqual(comparable(game(), passive), "no army orders")
        self.assertEqual(comparable(game(), sample(fight, valid=False)), "incomplete")
        active = sample(fight, fight | {"orders": 1})
        self.assertEqual(comparable(active, active), "paired")
        self.assertEqual(
            comparable(game(), sample(fight | {"starting_tags": [[], [17]]})), "paired"
        )

    def test_later_orders_are_separate(self):
        opts = {"phase": "later", "tick": 480, "complete": False, "observed": True}
        base = sample("move", "abc", **opts)
        other = sample("attack", "abc", **opts)
        self.assertFalse(list(shared_orders(base, other)))
        self.assertEqual(len(list(shared_orders(base, other, later=True))), 2)
        other["windows"][0]["tick"] += 240
        self.assertFalse(list(shared_orders(base, other, later=True)))

    def test_blink_requires_updated_indexes_on_both_sides(self):
        left, right = sample("move", "abc"), sample("single_blink_order", "abc")
        right["windows"][0]["peers"][0]["blink_decoded"] = True
        self.assertEqual([r["action"] for r in shared_orders(left, right)], ["move"])
        left["windows"][0]["peers"][0]["blink_decoded"] = True
        self.assertEqual(
            [r["action"] for r in shared_orders(left, right)],
            ["move", "single_blink_order"],
        )

    def test_shared_attack_votes_use_common_examples_only(self):
        left, right = sample("move", "abcd"), sample("attack_order", "bcde")
        for row in (left, right):
            peer = row["windows"][0]["peers"][0]
            peer["examples"] = [
                (k, 1, 60, ["attack_order"], {}, {"local": int(k == "c"), "shared": 2})
                for k, *_ in peer["examples"]
            ]
        attack, move = shared_orders(left, right)
        self.assertEqual((attack["pro_seen"], attack["pro_shared_attack_only"]), (3, 2))
        self.assertIsNone(move["pro_shared_attack_only"])
        older = sample("move", "abcd")
        self.assertIsNone(next(shared_orders(older, right))["pro_shared_attack_only"])

    def test_common_pro_actions(self):
        base = sample("move", "abcd")
        data = list(shared_orders(base, sample("attack", "bcde")))
        self.assertEqual(
            [(d["action"], d["pro_seen"], d["games"]) for d in data],
            [("attack", 3, 3), ("move", 0, 3)],
        )
        for w in [
            sample("attack", "cdef"),
            sample("attack", "abcd", complete=False),
            sample("attack", "abcd", phase="later"),
            sample("attack", "abcd", front=1),
        ]:
            self.assertFalse(list(shared_orders(base, w)))


if __name__ == "__main__":
    unittest.main()
