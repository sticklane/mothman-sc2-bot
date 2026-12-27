"""Verify the optional isolated two-base drill without launching SC2."""

import importlib.util
import json
import runpy
import sys
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from types import SimpleNamespace as NS

TOOLS = Path(__file__).resolve().parents[1] / "tools"
spec = importlib.util.spec_from_file_location(
    "two_lines", TOOLS / "sc2-tactics-arena.py"
)
arena = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = arena
spec.loader.exec_module(arena)


def unit(tag, kind, x, y=0):
    return NS(
        tag=tag,
        unit_type=arena.UNIT_IDS[kind],
        pos=NS(x=x, y=y),
        alliance=1,
        weapon_cooldown=0.0,
        facing=0.0,
        buff_ids=[],
        is_powered=True,
        display_type=1,
        orders=[NS(ability_id=3666)],
    )


class TwoBaseTest(unittest.TestCase):
    def setUp(self):
        (self.spec,) = arena.load_scenarios(str(TOOLS / "parallel-defense.json"))
        self.drill = arena.TwoBaseDefense(
            (0, 0), (25, 0), {"main": [(-7, 0)], "natural": [(32, 0)]}
        )
        self.workers = [unit(i, "probe", -4 if i < 16 else 29) for i in range(32)]
        self.ours = self.workers + [
            unit(32, "stalker", 27),
            unit(33, "pylon", 28),
            unit(34, "shield-battery", 30),
        ]
        self.theirs = [unit(40, "reaper", 5), unit(41, "cyclone", 16)] + [
            unit(t, "marine", 17) for t in range(42, 48)
        ]
        self.halls = [unit(50, "nexus", 0), unit(51, "nexus", 25)]

    def start(self):
        self.drill.start(self.spec, self.ours, self.theirs, self.halls, True)
        self.drill.orders.update(["main", "natural"])

    def test_miner_pairs_stay_on_their_patch_across_west_and_after_overflow(self):
        patches = [(-7, -2), (-6, 4), (-7, 2), (-8, 0)]
        hall = (0, 0)
        slots = arena.compute_per_patch_worker_positions(patches, hall, 10)
        self.assertEqual(len(set(slots)), 10)
        self.assertEqual([arena.mineral_slot(i, 4) for i in range(10)],
                         [0, 0, 1, 1, 2, 2, 3, 3, 0, 1])
        workers = [unit(100 + i, "drone", x + 0.03, y - 0.01)
                   for i, (x, y) in enumerate(slots)]
        self.assertLess(min(w.pos.y for w in workers[6:8]), 0)
        self.assertGreater(max(w.pos.y for w in workers[6:8]), 0)
        self.assertEqual(arena.workers_in_spawn_order(workers[::-1], patches, hall), workers)
        self.assertEqual(arena.workers_in_spawn_order([], patches, hall), [])

    def test_matching_setups_begin_on_the_approach_to_the_assigned_patch(self):
        single = replace(self.spec, p1_natural_units=[], p2_natural_units=[])
        shift = arena.mining_spawn_offset(self.spec)
        self.assertEqual(shift, arena.mining_spawn_offset(replace(single, paired_mining=True)))
        self.assertEqual(arena.mining_spawn_offset(single), 1.35)
        self.assertGreater(shift, arena.mining_spawn_offset(single))
        patches = [(-7, 0), (-7, 2), (-6, -3)]
        slots = arena.compute_per_patch_worker_positions(patches, (0, 0), 6, shift)
        workers = [unit(i, "scv", x, y) for i, (x, y) in enumerate(slots)]
        self.assertEqual(arena.workers_in_spawn_order(workers[::-1], patches, (0, 0), shift), workers)
        self.assertEqual(arena.mining_warmup_loops(self.spec), 8)

    def test_release_angles_are_independent_of_tag_and_roster_order(self):
        self.theirs[0].facing = 1.75
        self.workers[0].facing = 3.0
        self.start()
        before = self.drill.report(set(range(32)))["two_base"]["main"]["release_facing"]
        self.assertEqual(before[-1], 1.75)
        self.assertIn(3.0, before)
        self.ours.reverse()
        self.theirs.reverse()
        self.start()
        self.assertEqual(self.drill.release_facing["main"], before)

    def test_each_line_requires_its_own_miners_at_release(self):
        raw = self.halls + self.ours
        for i, x in enumerate((0, 25)):
            for j in range(10):
                resource = unit(100 + 10 * i + j, "probe", x + 4, j - 5)
                resource.unit_type = next(iter(arena.MINERAL_IDS if j < 8 else arena.GEYSER_IDS))
                resource.mineral_contents = 1500 if j < 8 else 0
                raw.append(resource)
        for worker in self.workers:
            worker.buff_ids = []
            worker.orders[0].target_unit_tag = 100 if worker.tag < 16 else 110
        for site, group in (("main", self.workers[:16]), ("natural", self.workers[16:])):
            self.drill.dispatch[site] = (24, {
                w.tag: (w.unit_type, w.pos.x, w.pos.y, w.orders[0].target_unit_tag) for w in group
            })
        # SC2 can redirect a worker to a different local mineral field.
        self.workers[0].orders[0].target_unit_tag = 101
        self.drill.start(self.spec, self.ours, self.theirs, raw, True, 36)
        self.assertTrue(self.drill.valid, self.drill.errors)
        for site in ("main", "natural"):
            line = self.drill.setup[site]["mining_line"]
            self.assertEqual((line["loop"], line["mining"]), (36, 16))
            self.assertTrue(line["standard"])
        before = self.drill.setup["main"]["dispatch"]
        self.assertEqual((before["loop"], before["retargeted"]), (24, 1))
        self.assertEqual(before["orders"][0][-1], (4, -5))
        self.assertEqual(self.drill.setup["natural"]["dispatch"]["retargeted"], 0)
        self.assertIn((4, -4), [w[-1] for w in self.drill.setup["main"]["miners"]])
        del self.drill.dispatch["main"][1][1]
        self.workers[16].orders[0].target_unit_tag = 100
        self.workers[17].orders.clear()
        self.drill.start(self.spec, self.ours, self.theirs, raw, True, 36)
        self.assertFalse(self.drill.valid)
        self.assertIn("natural only 14 of 16 workers mining locally", self.drill.errors)
        self.assertIn("main incomplete worker dispatch", self.drill.errors)

    def test_tempest_pair_isolates_the_second_attack(self):
        scenarios = arena.load_scenarios(str(TOOLS / "parallel-guards.json"))
        dual, shelter = [s for s in scenarios if s.id.endswith("-zvp-tempest")]
        self.assertEqual(arena.validate_scenarios([dual, shelter]), [])
        self.assertEqual(dual.p2_natural_units, [("zealot", 1, 7, 0)])
        self.assertEqual(replace(dual, id=shelter.id, description=shelter.description,
                                 p2_natural_units=[]), shelter)

    def test_two_lines_start_after_the_opening_split_and_respect_later_schedules(self):
        ready = arena.duel_setup_ready
        for spec in (self.spec, replace(self.spec, p2_natural_units=[])):
            state = {"phase_start_loop": 4, "p2_clear_ok": True}
            self.assertFalse(ready(spec, state, 336, []))
            self.assertTrue(ready(spec, state, 340, []))
            late = replace(spec, two_base_setup_loop=2700)
            self.assertFalse(ready(late, state, 2696, []))
            self.assertTrue(ready(late, state, 2700, []))
            state["p2_clear_ok"] = False
            self.assertFalse(ready(spec, state, 2704, []))

    def test_only_shelter_can_leave_the_natural_unopposed(self):
        empty = replace(self.spec, p2_natural_units=[])
        self.assertTrue(arena.validate_scenarios([empty]))
        spec = replace(empty, id="sc2-def-shelter-p-guard")
        self.assertEqual(arena.validate_scenarios([spec]), [])
        for change in ({"p1_natural_units": []}, {"p2_units": []},
                       {"p2_natural_units": self.spec.p2_natural_units},
                       {"p2_natural_withdraw": [40, 80]}):
            self.assertTrue(arena.validate_scenarios([replace(spec, **change)]))
        for hall in self.halls:
            hall.is_flying, hall.health = False, 1000
        self.drill.start(spec, self.ours, self.theirs[:1], self.halls, True)
        self.drill.observe(self.workers, 4, self.ours)
        self.assertFalse(self.drill.report(set(range(32)))["two_base_valid"])
        self.drill.orders["main"] = 1
        result = self.drill.report(set(range(32)))
        self.assertTrue(result["two_base_valid"], result["two_base_errors"])
        self.assertTrue(result["two_base_setup"]["natural"]["shelter"])
        stream = arena.format_stream_jsonl_record(dict(result, id=spec.id, start_loop=36,
                                                      workers_lost=0, minerals_gathered=50))
        self.assertEqual(stream["start_loop"], 36)
        self.assertEqual(stream["workers_lost"], 0)
        self.assertEqual(stream["minerals_gathered"], 50)
        self.drill.orders["natural"] = 1
        self.assertFalse(self.drill.report(set(range(32)))["two_base_valid"])

    def test_scout_requires_a_terran_macro_defense(self):
        spec, anti_air = arena.load_scenarios(str(TOOLS / "parallel-relocation.json"))
        self.assertEqual(arena.validate_scenarios([spec, anti_air]), [])
        for change in (
            {"allow_macro": False},
            {"our_race": "Protoss"},
            {"p2_natural_withdraw": [40, 80]},
            {"scout_depot": "yes"},
            {"p1_natural_units": []},
        ):
            self.assertTrue(arena.validate_scenarios([replace(spec, **change)]))

    def test_pickup_requires_new_mineral_cargo_at_the_other_line(self):
        self.start()
        a, b, c, d = self.workers[:4]
        a.buff_ids = [271]  # Carrying cargo before leaving home.
        self.drill.observe(self.workers, 0)
        for w in (a, b, c):
            w.pos.x = 32
        self.drill.observe(self.workers, 4)
        for w in (b, c, d):
            w.buff_ids = [272]
        self.drill.observe(self.workers, 8)
        self.drill.observe(self.workers, 12)
        b.buff_ids = []
        self.drill.observe(self.workers, 16)
        b.buff_ids = [271]
        self.drill.observe(self.workers, 20)
        stats = self.drill.report(set(range(32)) - {c.tag})["two_base"]
        self.assertEqual(stats["main"]["transfer_pickups"],
                         {"workers": 2, "surviving": 1, "first_loop": 8})
        self.assertEqual(stats["natural"]["transfer_pickups"]["workers"], 0)
        self.assertEqual(stats["main"]["local_pickups"], {"workers": 1, "loads": 1})

    def test_gather_orders_and_cargo_already_in_hand_do_not_count_as_new_loads(self):
        self.start()
        miner, distant, carrier = self.workers[:3]
        distant.pos.x = 0
        carrier.buff_ids = [271]
        self.drill.observe(self.workers, 0)
        miner.buff_ids = distant.buff_ids = [271]
        self.drill.observe(self.workers, 4)
        self.drill.observe(self.workers, 8)
        miner.buff_ids = []
        self.drill.observe(self.workers, 220)
        miner.buff_ids = [272]
        self.drill.observe(self.workers, 224)
        lines = self.drill.report(set(range(32)))["two_base"]
        self.assertEqual(lines["main"]["local_pickups"], {"workers": 1, "loads": 2})
        self.assertEqual([w["local_pickups"] for w in lines["main"]["worker_samples"]], [1, 1])
        self.assertEqual(lines["natural"]["local_pickups"], {"workers": 0, "loads": 0})

    def sample_income(self, elapsed, minerals=0, workers=None):
        for hall in self.halls:
            hall.is_flying, hall.health, hall.build_progress = False, 1000, 1
        self.drill.observe(self.workers if workers is None else workers, elapsed,
                           raw=self.halls, minerals=minerals, step=4)

    def test_only_fresh_loads_delivered_to_the_mining_hall_count(self):
        self.start()
        local, transfer, stale = self.workers[:3]
        stale.buff_ids = [271]
        stale.orders = [NS(ability_id=296, target_unit_tag=50)]
        self.sample_income(0)
        for tick in (4, 12):
            local.pos.x, transfer.pos.x = -6, 31
            local.buff_ids, transfer.buff_ids = [271], [272]
            local.orders = [NS(ability_id=299, target_unit_tag=50)]
            transfer.orders = [NS(ability_id=1184, target_unit_tag=51)]
            self.sample_income(tick, tick - 4)
            local.pos.x, transfer.pos.x, stale.pos.x = -3, 28, -3
            local.buff_ids = transfer.buff_ids = stale.buff_ids = []
            self.sample_income(tick + 4, tick + 4)
        result = self.drill.report(set(range(32)))["two_base"]
        for kind in ("local_deposits", "transfer_deposits"):
            self.assertEqual(result["main"][kind], dict(workers=1, loads=2, first_loop=8))
            self.assertEqual(result["natural"][kind], dict(workers=0, loads=0, first_loop=None))

    def test_cargo_disappearing_without_a_verified_return_is_not_income(self):
        self.start()
        absent, wrong, far, stopped, unconfirmed, enemy, missed, lost = self.workers[:8]
        self.sample_income(0)
        for w in self.workers[:8]:
            w.buff_ids = [271]
            w.orders = [NS(ability_id=3667, target_unit_tag=50)]
        wrong.orders = [NS(ability_id=3667, target_unit_tag=51)]
        stopped.orders = []
        enemy.pos.x = 32
        enemy.orders = [NS(ability_id=3667, target_unit_tag=51)]
        self.sample_income(4)
        for w in (absent, wrong, far, stopped, enemy):
            w.buff_ids = []
        far.pos.x, enemy.pos.x = -7, 28
        self.halls[1].alliance = 4
        self.sample_income(8, 5, self.workers[1:])
        unconfirmed.buff_ids = []
        self.sample_income(12, 5)
        lost.buff_ids = []
        self.halls.clear()
        self.sample_income(16, 10)
        self.halls.append(unit(50, "nexus", 0))
        missed.buff_ids = []
        self.sample_income(24, 15)
        stats = self.drill.report(set(range(32)))["two_base"]["main"]
        self.assertEqual(stats["local_deposits"]["loads"], 0)
        self.assertEqual(stats["transfer_deposits"]["loads"], 0)

    def test_a_second_line_or_replacements_cannot_mask_a_wipe(self):
        self.start()
        self.drill.observe(self.workers, 4, self.ours)
        result = self.drill.report(set(range(16, 48)))
        self.assertTrue(result["two_base_valid"])
        self.assertEqual(result["wiped_lines"], ["main"])
        self.assertEqual(self.drill.report({0, 16})["wiped_lines"], [])

    def test_replacement_workers_are_counted_separately(self):
        self.start()
        self.assertEqual(self.drill.other_worker_losses({0, 16, 80, 81}, {81}), 1)

    def test_scout_depot_stays_outside_the_landing_area(self):
        minerals = [unit(i, "scv", 60 + i) for i in range(6)]
        for patch in minerals:
            patch.unit_type = next(iter(arena.MINERAL_IDS))

        def snap(x, y, size, avoid, max_rad, accepts):
            self.assertEqual(size, 2)
            self.assertFalse(accepts(x + 4, y))
            self.assertTrue(accepts(x - 4, y))
            self.assertEqual(len(avoid), 6)
            return x - 4, y

        terrain = NS(snap_buildable_footprint=snap)
        self.assertIsNone(self.drill.place_scout(terrain, minerals[:1]))
        self.assertEqual(self.drill.place_scout(terrain, minerals), (56, 0))

    def test_hall_history_follows_the_original_tag(self):
        hall = unit(71, "command-center", 25)
        hall.health = 950
        self.drill.hall_tags[hall.tag] = "natural"
        self.drill.hall_history["natural"] = []
        for t, air in enumerate([False, True, True, False]):
            hall.is_flying = air
            hall.pos.x = 25 + t * 10
            self.drill.observe_halls([hall], (), t * 4)
        self.drill.observe_halls([unit(72, "command-center", 25)], (), 16)
        self.drill.observe_halls([], [71], 20)
        self.drill.observe_halls([], (), 24)
        history = self.drill.hall_history["natural"]
        self.assertEqual(
            [e["state"] for e in history],
            ["grounded", "flying", "grounded", "missing", "destroyed"],
        )
        self.assertEqual(history[2]["x"], 55)
        self.assertEqual(history[1]["loop"], 4)

    def test_scout_needs_live_minerals_and_the_expected_spawn(self):
        spec = replace(self.spec, scout_depot=True)
        self.drill.scout_xy = (60, 0)
        depot = unit(74, "supply-depot", 60)
        patch = unit(75, "scv", 64)
        patch.unit_type = next(iter(arena.MINERAL_IDS))
        for hall in self.halls:
            hall.is_flying = False
            hall.health = 1500
        for x, minerals, valid in ((60, 0, False), (55, 900, False), (60, 900, True)):
            depot.pos.x = x
            patch.mineral_contents = minerals
            self.drill.start(
                spec, self.ours + [depot], self.theirs, self.halls + [patch], True
            )
            self.assertEqual(self.drill.valid, valid, self.drill.errors)

    def test_align_before_spawning_without_shortening_late_warmups(self):
        for ready in (8, 12, 16):
            self.assertEqual(arena.mining_spawn_loop(self.spec, ready), 20)
        self.assertEqual(arena.mining_spawn_loop(self.spec, 24), 28)
        single = replace(self.spec, p1_natural_units=[])
        self.assertEqual(arena.mining_spawn_loop(single, 8), 12)
        self.assertEqual(arena.mining_warmup_loops(self.spec), 8)
        self.assertEqual(arena.mining_warmup_loops(replace(single, p1_minerals=0)), 48)
        self.assertEqual(arena.mining_warmup_loops(replace(single, p1_minerals=50)), 40)

    def test_upgrade_cleanup_waits_for_delayed_broodlings(self):
        state = {"phase_start_loop": 114, "p2_clear_ok": True, "upgrade_cleanup_until": 130}
        self.assertFalse(arena.duel_setup_ready(None, state, 118, []))
        self.assertFalse(arena.duel_setup_ready(None, state, 123, [1]))
        self.assertFalse(arena.duel_setup_ready(None, state, 128, []))
        self.assertTrue(arena.duel_setup_ready(None, state, 130, []))
        self.assertFalse(arena.duel_setup_ready(None, state, 131, [2]))

    def test_worker_rush_variants_keep_the_mining_line_and_change_only_the_wave(self):
        generator = runpy.run_path(str(TOOLS / "eval-loop/worker_rush.py"))
        for race in ("Zerg", "Protoss", "Terran"):
            with tempfile.TemporaryDirectory() as tmp:
                folder = Path(tmp)
                generator["prepare"](folder, race)
                specs = arena.load_scenarios(str(folder / "cases.json"))
                starts = json.loads((folder / "starts.json").read_text())
            self.assertEqual(len(specs), 6)
            self.assertEqual(set(starts), {s.id for s in specs})
            self.assertFalse(arena.validate_scenarios(specs))
            for s in specs:
                self.assertEqual(s.our_race, race)
                self.assertTrue(s.paired_mining and arena.is_p2_worker_rush_spec(s))
                self.assertEqual(s.p1_units, specs[0].p1_units)
                self.assertEqual(s.mining_setup_loop, 128)
            for xy in generator["STARTS"].values():
                waves = {(s.p2_units[0][1], s.p2_worker_micro) for s in specs if starts[s.id] == xy}
                self.assertEqual(waves, {(14, "brawl"), (15, "brawl"), (15, "cooldown-weave-kite")})

    def test_reaper_defense_uses_a_working_line_after_opening_assignments(self):
        cases = list(runpy.run_path(str(TOOLS / "eval-loop/reaper_defense.py"))["scenarios"]())
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "cases.json"
            path.write_text(json.dumps({"schema_version": 3, "scenarios": cases}))
            specs = arena.load_scenarios(str(path))
        self.assertEqual(len({s.id for s in specs}), 16)
        self.assertEqual(arena.validate_scenarios(specs), [])
        for s in specs:
            self.assertEqual(s.p1_units[0][0:2], ("probe", 18))
            self.assertIn(s.p2_units[0][1], (6, 8))
            self.assertTrue(s.paired_mining)
            state = {"phase_start_loop": 4, "p2_clear_ok": True}
            self.assertFalse(arena.duel_setup_ready(s, state, 348, []))
            self.assertTrue(arena.duel_setup_ready(s, state, 352, []))
        for change in (dict(paired_mining=False), dict(mining_setup_loop=True),
                       dict(mining_setup_loop=-1)):
            self.assertTrue(arena.validate_scenarios([replace(specs[0], **change)]))

    def test_reload_cases_change_the_attack_without_moving_the_mining_line(self):
        generate = runpy.run_path(str(TOOLS / "eval-loop/reaper_defense.py"))
        cases = list(generate["reload_scenarios"]())
        by_id = {case["id"]: case for case in cases}
        self.assertEqual(len(by_id), len(cases))
        self.assertEqual(len(cases), 30)
        for row in generate["scenarios"]():
            self.assertEqual(row, by_id[row["id"]])
        for name, case in by_id.items():
            attacker, n, x, y = case["p2_units"][0]
            if y:
                base = by_id[name.rsplit("-", 1)[0]]
                self.assertEqual(case["p1_units"], base["p1_units"])
                self.assertEqual((attacker, n), tuple(base["p2_units"][0][:2]))
                self.assertEqual((x, y), (9, 6 if name.endswith("-ccw") else -6))
            if attacker == "marine":
                self.assertNotIn("reaper-defense", case["patterns"])
                self.assertEqual(case["p1_units"], by_id[name.replace(f"{n}m-", f"{n}r-")]["p1_units"])

    def test_paired_worker_losses_need_a_verified_start_and_survival_floor(self):
        line = dict(standard=True, all_mining=True, workers=18, loop=372)
        setup = dict(errors=[], loop=372)
        result = arena.paired_line_result
        self.assertEqual(result(line, setup, 9), "at_least_half_survived")
        for lost in (10, 11, 18):
            self.assertEqual(result(line, setup, lost), "majority_lost")
        for bad in (None, dict(line, standard=False), dict(line, all_mining=False)):
            self.assertEqual(result(bad, setup, 0), "invalid_setup")
        for bad in (None, dict(setup, loop=368), dict(setup, errors=["wrong attackers"])):
            self.assertEqual(result(line, bad, 0), "invalid_setup")
        row = arena.format_stream_jsonl_record(dict(worker_defense="majority_lost"))
        self.assertEqual(row["worker_defense"], "majority_lost")

    def test_paired_mining_records_dispatch_and_observed_orders_separately(self):
        scen = arena.SkirmishSpec(
            "paired", "Protoss", "Terran", "mining", [("probe", 1, -4, 0)],
            [("marine", 1, 4, 0)], use_main_base=True,
            scoring_mode="mineral-defense", paired_mining=True,
            terrain="mineral-line-harass", category="runby-defense",
        )
        self.assertEqual(arena.validate_scenarios([scen]), [])
        for change in ({"allow_macro": True}, {"paired_mining": "true"}, {"use_main_base": False}):
            self.assertTrue(arena.validate_scenarios([replace(scen, **change)]))
        self.assertEqual(arena.mining_spawn_loop(scen, 8), 24)
        self.assertEqual(arena.mining_spawn_loop(scen, 24), 28)
        self.assertEqual(arena.mining_warmup_loops(scen), 8)
        for upgrades in ({"p1_upgrades": ["Blink"]}, {"p2_upgrades": ["Stimpack"]}):
            upgraded = replace(scen, **upgrades)
            for ready in (116, 120, 124):
                self.assertEqual(arena.mining_spawn_loop(upgraded, ready), 128)
            self.assertEqual(arena.mining_spawn_loop(upgraded, 132), 136)
            self.assertEqual(arena.mining_warmup_loops(upgraded), 8)
            self.assertEqual(arena.mining_spawn_loop(replace(upgraded, paired_mining=False), 116), 120)

        def setup(offset=0, target=66, fresh=True):
            w = unit(1 + offset, "probe", -4)
            m = unit(2 + offset, "marine", 4)
            w.health, w.shield, m.health, m.shield = 20, 20, 45, 0
            m.alliance = 4
            patches = [NS(tag=k+offset, alliance=3, unit_type=min(arena.MINERAL_IDS), pos=NS(x=-6,y=k-66))
                       for k in (66, 67)]
            obs = NS(game_loop=40, player_common=NS(minerals=0), raw_data=NS(units=[w, m, *patches]))
            command = NS(action_raw=NS(unit_command=NS(target_unit_tag=66+offset)))
            dispatch = arena.mining_dispatch(28, [w], [command])
            w.pos.x -= 0.5
            w.orders[0].target_unit_tag = target+offset
            return arena.mining_setup(scen, [w], [m], obs, fresh, 42, 4, dispatch)

        first = setup()
        self.assertFalse(first["errors"])
        self.assertEqual(first, setup(100))
        self.assertEqual(first["dispatch"]["orders"][0][1], -4)
        self.assertEqual(first["miners"][0][1], -4.5)
        self.assertEqual(first["dispatch"], setup(target=67)["dispatch"])
        self.assertEqual(setup(target=67)["retargeted"], 1)
        self.assertTrue(setup(target=68)["errors"])
        self.assertTrue(setup(fresh=False)["errors"])

    def test_guard_setup_records_miner_motion_and_patch_coordinates(self):
        patch = NS(tag=66, unit_type=min(arena.MINERAL_IDS), pos=NS(x=-6, y=0))
        self.halls.append(patch)
        self.workers[0].orders[0].target_unit_tag = patch.tag
        self.start()
        workers = self.drill.setup["main"]["miners"]
        self.assertEqual(len(workers), 16)
        self.assertIn((self.workers[0].unit_type, -4, 0, 3666, (-6, 0)), workers)
        self.workers[0].pos.x += 0.1
        self.start()
        self.assertNotEqual(workers, self.drill.setup["main"]["miners"])

    def test_count_cooldown_rises_by_original_line(self):
        self.start()
        guard = self.ours[32]
        guard.pos.x = 0
        for frame, cd in enumerate((0, 14, 10, 6, 2, 15)):
            guard.weapon_cooldown = cd
            self.drill.observe(self.workers, frame * 4, self.ours)
        self.drill.observe(self.workers, 24, self.workers)
        guard.weapon_cooldown = 16
        self.drill.observe(self.workers, 28, self.ours)
        lines = self.drill.report(set(range(32)))["two_base"]
        self.assertEqual(lines["natural"]["guard_cooldown_resets"], 2)
        self.assertEqual(lines["natural"]["first_guard_reset_loop"], 4)
        self.assertEqual(lines["main"]["guard_cooldown_resets"], 0)
        self.assertIsNone(lines["main"]["first_guard_reset_loop"])

    def test_pause_after_move_follows_workers_across_sites_and_windows(self):
        self.start()
        w = self.workers[0]
        w.orders = [NS(ability_id=16)]
        self.drill.observe(self.workers, 216)
        w.pos.x = 25
        w.orders = []
        w.health, w.shield = 20, 12
        self.drill.observe(self.workers, 220)
        w.shield = 5
        self.drill.observe(self.workers, 224)
        w.shield = 6
        self.drill.observe(self.workers, 228)
        earlier = self.drill.report(set(range(32)))["two_base"]
        self.assertEqual(earlier["natural"]["pauses_after_move"], [])
        w.health, w.shield = 16, 0
        self.drill.observe(self.workers, 232)
        w.health = 9
        w.orders = [NS(ability_id=3666)]
        self.drill.observe(self.workers, 236)
        self.assertEqual(earlier["main"]["pauses_after_move"][0]["outcome"], "open")
        events = self.drill.report(set(range(32)))["two_base"]["main"][
            "pauses_after_move"
        ]
        self.assertEqual(
            events,
            [
                {
                    "tag": 0,
                    "from_loop": 220,
                    "last_idle_loop": 232,
                    "hp_drops": 17,
                    "first_drop_loop": 224,
                    "next_loop": 236,
                    "next_ability": 3666,
                    "outcome": "ordered",
                    "exit_hp_drop": 7,
                }
            ],
        )

    def test_absence_breaks_pause_and_never_implies_damage(self):
        self.start()
        w = self.workers[0]
        w.health, w.shield = 20, 20
        for tick, order in enumerate((None, 16, 16, None, "missing", None, 16, None)):
            w.orders = [NS(ability_id=order)] if order else []
            self.drill.observe(
                self.workers[1:] if order == "missing" else self.workers, tick * 4
            )
        events = self.drill.report(set(range(32)))["two_base"]["main"][
            "pauses_after_move"
        ]
        self.assertEqual(
            [(p["from_loop"], p["outcome"]) for p in events],
            [(12, "absent"), (28, "open")],
        )
        self.assertTrue(
            all(
                p["exit_hp_drop"] is None
                and p["first_drop_loop"] is None
                and not p["hp_drops"]
                for p in events
            )
        )

    def test_zvp_swaps_only_the_two_attack_waves(self):
        cases = {
            s.id: s for s in arena.load_scenarios(str(TOOLS / "parallel-guards.json"))
        }
        a, b = (cases["sc2-def-dual-zvp-" + site] for site in ("main", "natural"))
        self.assertEqual(a.p1_units, a.p1_natural_units)
        self.assertNotEqual(a.p2_units, a.p2_natural_units)
        self.assertEqual(
            replace(
                a,
                id=b.id,
                description=b.description,
                p2_units=a.p2_natural_units,
                p2_natural_units=a.p2_units,
            ),
            b,
        )

    def test_independent_attackers_when_only_one_line_is_visible(self):
        self.start()
        self.assertTrue(self.drill.valid)
        main, natural = self.drill.attacks(self.theirs, [self.workers[23]])
        self.assertEqual(main, ("main", [40], None, (-7, 0)))
        self.assertEqual(natural[:3], ("natural", list(range(41, 48)), 23))
        self.theirs[0].pos.x = 20
        self.assertEqual(next(self.drill.attacks(self.theirs, self.workers))[1], [40])

    def test_air_drills_vary_only_the_attack_schedule_per_race(self):
        cases = [s for s in arena.load_scenarios(str(TOOLS / "parallel-guards.json"))
                 if s.id.startswith("sc2-def-dual-air-")]
        self.assertEqual(len(cases), 9)
        self.assertEqual(arena.validate_scenarios(cases), [])
        for race in ("Protoss", "Terran", "Zerg"):
            group = [s for s in cases if s.our_race == race]
            self.assertEqual(sorted(s.p2_hall_focus_loops for s in group), [0, 560, 1120])
            for case in group:
                self.assertEqual(case.two_base_setup_loop, 2700)
                self.assertEqual(replace(case, id=group[0].id, description=group[0].description,
                                         p2_hall_focus_loops=group[0].p2_hall_focus_loops), group[0])
        for change in ({"p2_hall_focus_loops": -1}, {"p2_hall_focus_loops": 1121},
                       {"p2_hall_focus_loops": True}, {"two_base_setup_loop": 4.5},
                       {"two_base_setup_loop": -1}, {"p2_natural_withdraw": [40, 80]}):
            self.assertTrue(arena.validate_scenarios([replace(cases[0], **change)]))

    def test_hall_attack_switches_to_visible_workers_and_validates_both_lines(self):
        for hall in self.halls:
            hall.health = 1000
            hall.is_flying = False
        self.spec = replace(self.spec, p2_hall_focus_loops=56)
        self.drill.start(self.spec, self.ours, self.theirs, self.halls, True)
        self.drill.observe(self.workers, 0)
        # Only the main hall is visible to the attackers. The second group
        # receives a point order without using the defender's hall tag.
        early = list(self.drill.attacks(self.theirs, self.workers + self.halls[:1], 52))
        self.assertEqual(early[0][2], 50)
        self.assertEqual(early[1][2:], (None, (25, 0)))
        late = list(self.drill.attacks(self.theirs, self.workers[1:] + self.halls, 56))
        for key, _, tag, _ in early:
            self.drill.accepted_attack(key, tag, 52)
        for key, _, tag, _ in late:
            self.assertIn(tag, self.drill.cohorts[key])
            self.drill.accepted_attack(key, tag, 56)
        result = self.drill.report(set(range(32)))
        self.assertEqual(result["two_base_errors"], ["natural no accepted hall targets"])
        self.assertEqual(result["two_base"]["natural"]["accepted_targets"], {"approach": 1, "worker": 1})
        self.drill.accepted_attack("natural", 51, 48)
        self.assertTrue(self.drill.report(set(range(32)))["two_base_valid"])
        self.assertFalse(self.drill.focus_hall(56))
        self.assertTrue(self.drill.focus_hall(55))
        self.drill.target_counts["main"].pop("worker")
        self.assertIn("main no accepted worker pursuit", self.drill.report(set(range(32)))["two_base_errors"])
        self.drill.accepted_attack("main", None, 60)
        hidden = self.drill.report(set(range(32)))
        self.assertTrue(hidden["two_base_valid"])
        self.assertEqual(hidden["two_base"]["main"]["accepted_targets"], {"hall": 1, "search": 1})
        self.drill.hall_focus = self.drill.limit
        self.assertTrue(self.drill.focus_hall(self.drill.limit + 4))

    def test_evacuated_workers_stay_with_original_line(self):
        self.start()
        self.drill.observe(self.workers, 0)
        self.workers[2].pos.x = 28
        self.workers[2].orders = []
        self.workers[3].orders = [NS(ability_id=23)]
        self.drill.observe(self.workers[1:], 224)
        result = self.drill.report(set(range(1, 32)))
        self.assertTrue(result["two_base_valid"])
        main = result["two_base"]["main"]
        self.assertEqual(main["workers_lost"], 1)
        self.assertEqual(main["mining_uptime_pct"], 90.6)
        self.assertEqual(
            main["worker_samples"],
            [
                {
                    "from_loop": 0,
                    "local_pickups": 0,
                    "mining": 16,
                    "idle": 0,
                    "other_order": 0,
                    "absent": 0,
                },
                {
                    "from_loop": 224,
                    "local_pickups": 0,
                    "mining": 13,
                    "idle": 1,
                    "other_order": 1,
                    "absent": 1,
                },
            ],
        )
        self.assertEqual(result["two_base"]["natural"]["mining_uptime_pct"], 100)
        self.drill.orders["natural"] = 0
        self.assertFalse(self.drill.report(set(range(1, 32)))["two_base_valid"])

    def test_wrong_line_and_unpowered_battery(self):
        self.ours[-1].is_powered = False
        self.start()
        self.assertFalse(self.drill.valid)
        self.assertIn("natural Battery unpowered", self.drill.errors)
        self.ours[-1].is_powered = True
        self.theirs[0].pos.x = 21
        self.start()
        self.assertFalse(self.drill.valid)

    def test_each_failed_line_reports_its_evidence(self):
        self.halls.pop()
        for worker in self.workers[:16]:
            worker.orders = []
        self.start()
        self.drill.observe(self.workers, 0)
        self.drill.orders["natural"] = 0
        report = self.drill.report(set(range(32)))
        self.assertFalse(report["two_base_valid"])
        self.assertCountEqual(
            report["two_base_errors"],
            [
                "main no mining orders",
                "natural town hall missing",
                "natural no accepted attacks",
            ],
        )

    def test_natural_requires_real_separate_patches(self):
        site = arena.ArenaSite(terrain="natural-expand", cx=25, cy=0)
        terrain = NS(
            sites={"natural-expand": site},
            snap_buildable_footprint=lambda *a, **kw: (25, 0),
        )
        obs = NS(
            raw_data=NS(
                units=[NS(pos=NS(x=32, y=i), tag=i, unit_type=341) for i in range(8)]
            )
        )
        self.assertIsNotNone(
            arena.TwoBaseDefense.locate(terrain, obs, (0, 0), [(-7, 0)])
        )
        site.terrain = "mineral-line-harass"
        self.assertIsNone(arena.TwoBaseDefense.locate(terrain, obs, (0, 0), [(-7, 0)]))

    def test_withdrawal_catalog_and_phase_boundaries(self):
        drills = arena.load_scenarios(str(TOOLS / "withdrawal.json"))
        self.assertEqual(len(drills), 6)
        self.assertFalse(arena.validate_scenarios(drills))
        for schedule in ([0, 80], [56, 56], [56, 561], [True, 56], "16"):
            self.assertTrue(
                arena.validate_scenarios(
                    [replace(drills[0], p2_natural_withdraw=schedule)]
                )
            )
        self.spec = replace(self.spec, p2_natural_withdraw=[56, 280])
        self.start()
        self.assertEqual(self.drill.phase("main", 140), "attack")
        self.assertEqual(
            [self.drill.phase("natural", n) for n in [55, 56, 279, 280]],
            ["attack", "withdraw", "withdraw", "return"],
        )
        self.drill.withdraw[1] = self.spec.max_loops
        self.assertEqual(self.drill.phase("natural", self.spec.max_loops), "withdraw")

    def test_gather_target_can_be_at_the_other_line(self):
        self.spec = replace(self.spec, p2_natural_withdraw=[56, 280])
        for tag, x in ((60, -7), (61, 32), (62, 52)):
            patch = unit(tag, "probe", x)
            patch.unit_type = next(iter(arena.MINERAL_IDS))
            patch.alliance = 3
            self.halls.append(patch)
        self.start()
        for worker, target in zip(self.workers[16:], (60, 61, 62)):
            worker.orders[0].target_unit_tag = target
        self.drill.evidence([], self.workers, 200, 50)
        sample = self.drill.intervals[0]
        self.assertEqual(sample["local_mining"], 16)
        self.assertEqual(sample["target_main"], 1)
        self.assertEqual(sample["target_natural"], 1)
        self.assertEqual(sample["target_unknown"], 14)

    def test_withdrawal_evidence_and_confirmation(self):
        self.spec = replace(self.spec, p2_natural_withdraw=[56, 280])
        self.start()
        self.workers[16].orders[0].target_unit_tag = 50
        self.workers[17].orders[0].target_unit_tag = 51
        self.workers[-1].orders.insert(0, NS(ability_id=16))
        self.workers[-2].pos.x = 0
        self.workers[0].pos.x = 25
        self.drill.observe(self.workers, 56)
        enemy = self.theirs[-1]
        enemy.alliance = 4
        enemy.display_type = 2
        self.drill.evidence([enemy], self.workers, 56, 20)
        sample = self.drill.intervals[0]
        self.assertIsNone(sample["nearest"])
        self.assertEqual(sample["local_mining"], 14)
        self.assertEqual(sample["local_workers"], 15)
        self.assertEqual(sample["target_main"], 1)
        self.assertEqual(sample["target_natural"], 1)
        self.assertEqual(sample["target_unknown"], 12)
        self.assertEqual(sample["cohort_mining"], 15)
        self.assertEqual(sample["mining_at_main"], 1)
        self.assertEqual(sample["incoming_mining"], 1)
        enemy.display_type = 1
        self.drill.evidence([enemy], self.workers, 60, 25)
        self.assertEqual(self.drill.intervals[1]["nearest"], 8)
        for phase in ("return", "withdraw", "attack"):
            self.assertFalse(self.drill.report(set(range(32)))["two_base_valid"])
            self.drill.accepted[phase] += 1
        self.assertTrue(self.drill.report(set(range(32)))["two_base_valid"])

    def test_isolation_and_missing_arm(self):
        self.assertFalse(arena.validate_scenarios([self.spec]))
        self.assertTrue(arena._needs_isolated_batch(self.spec))
        self.assertTrue(
            arena.validate_scenarios([replace(self.spec, p2_natural_units=[])])
        )
        self.assertTrue(
            arena.validate_scenarios([replace(self.spec, allow_macro=True)])
        )


if __name__ == "__main__":
    unittest.main()
