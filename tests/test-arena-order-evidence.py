"""Protocol accounting and spell comparisons in the local SC2 arena."""
import base64
import hashlib
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace as NS
import unittest

spec = importlib.util.spec_from_file_location(
    "arena_evidence", Path(__file__).resolve().parents[1] / "tools/sc2-tactics-arena.py"
)
arena = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = arena
spec.loader.exec_module(arena)


def order(ability, *tags):
    cmd = NS(unit_tags=tags, ability_id=ability, queue_command=False,
             WhichOneof=lambda _: "target_unit_tag", target_unit_tag=92)
    raw = NS(HasField=lambda _: True, unit_command=cmd)
    return NS(HasField=lambda _: True, action_raw=raw)


class TestRecast(unittest.TestCase):
    def test_recharge_outlasts_quiet_timeout(self):
        catalog = Path(arena.__file__).with_name("arena-scenarios.json")
        cases = {s.id: s for s in arena.load_scenarios(str(catalog))}
        original = cases["sc2-spl-sp03-pvz-disruptor-nova-vs-lurker-hydra"]
        repeat = cases["sc2-spl-sp03b-pvz-nova-recharge"]
        vertical = cases["sc2-spl-sp03c-pvz-nova-vertical"]
        self.assertEqual(vertical.min_expected_casts, repeat.min_expected_casts)
        self.assertEqual(vertical.max_loops, repeat.max_loops)
        for side in ("p1_units", "p2_units"):
            self.assertEqual([tuple(u) for u in getattr(vertical, side)],
                             [(name, n, -y, x) for name, n, x, y in getattr(repeat, side)])
        self.assertEqual(repeat.min_expected_casts, 2)
        self.assertGreater(repeat.max_loops, 480 + 49)
        self.assertEqual(arena.validate_scenarios([repeat]), [])
        self.assertFalse(arena.quiet_stalemate(repeat, 400, 300, False))
        self.assertTrue(arena.quiet_stalemate(original, 400, 300, False))
        self.assertFalse(arena.quiet_stalemate(original, 400, 300, True))
        self.assertFalse(arena.quiet_stalemate(original, 400, 12, False))
        self.assertEqual(arena.combat_stop([object()], [], True, 100, True),
                         ("ko_eliminated", 1))


class TestDuelInputs(unittest.TestCase):
    def test_partial_requests_do_not_replace_the_unit_catalog(self):
        with tempfile.TemporaryDirectory() as folder:
            capture = arena.DuelInputs(Path(folder) / "practice.SC2Replay")
            self.addCleanup(capture.temp.cleanup)
            for units, payload in (([], b"effects"), ([1], b"weapons"), ([], b"upgrades")):
                capture.record(NS(HasField=lambda key: key == "data", data=NS(units=units)), payload)
            self.assertEqual((capture.frames / "data.pb").read_bytes(), b"weapons")
            self.assertEqual((capture.frames / "data-1.pb").read_bytes(), b"effects")
            self.assertEqual((capture.frames / "data-3.pb").read_bytes(), b"upgrades")

    def test_capture_records_proxy_payload_and_preserves_action_indices(self):
        with tempfile.TemporaryDirectory() as folder:
            capture = arena.DuelInputs(Path(folder) / "practice.SC2Replay")
            for kind in ("game_info", "data", "observation"):
                capture.record(NS(HasField=lambda key: key == kind, data=NS(units=[1]),
                                  observation=NS(observation=NS(game_loop=0))), b"setup")
            frame = NS(HasField=lambda key: key == "observation",
                       observation=NS(observation=NS(game_loop=4)))
            capture.exchange(b"observe", b"filtered", capture.record(frame, b"filtered"))
            capture.exchange(b"step", b"receipt")
            with self.assertRaisesRegex(ValueError, "duplicate"):
                capture.record(frame, b"second copy")
            camera = NS(action_raw=NS(HasField=lambda _: False))
            move = order(16, 42)
            move.action_raw.unit_command.target_world_space_pos = NS(x=0, y=0)
            capture.receipt([camera, move, move], [1, 2])
            capture.receipt([move], [1])
            name = capture.finish(b"replay", "Terran", dict(id="exercise", start_loop=4), True)
            root = Path(folder) / name
            game, = json.loads((root / "contacts.json").read_text())["games"]
            self.assertEqual(game["wire_ticks"], [0, 4])
            self.assertTrue(game["allow_macro"])
            transcript = json.loads((root / game["mid"] / "exchanges.json").read_text())
            observation, step = transcript
            self.assertEqual(observation["file"], "4.pb")
            self.assertIsNone(observation["response"])
            self.assertEqual(observation["sha256"], hashlib.sha256(b"filtered").hexdigest())
            self.assertEqual(base64.b64decode(observation["request"]), b"observe")
            self.assertEqual([r["tick"] for r in transcript], [4, 4])
            self.assertIsNone(step["file"])
            self.assertEqual(base64.b64decode(step["response"]), b"receipt")
            self.assertEqual((root / game["mid"] / "4.pb").read_bytes(), b"filtered")
            sent = json.loads((root / game["mid"] / "sent.json").read_text())
            self.assertEqual([c["result"] for c in sent["4"]], [2, None, 1])


class TestHomeProduction(unittest.TestCase):
    def setUp(self):
        self.spec, other = arena.load_scenarios(
            str(Path(arena.__file__).parent / "eval-loop" / "production_fights.json"))
        self.assertEqual(arena.validate_scenarios([self.spec, other]), [])
        self.spec.home_production = [[5, "factory", 5, 0]]
        self.trial = arena.ConcurrentFights(self.spec, [])

    def test_new_production_cannot_offset_a_combat_loss(self):
        def unit(tag, name, *cargo):
            return NS(tag=tag, unit_type=arena.UNIT_IDS[name], passengers=list(cargo))
        marine = unit(1, "marine")
        dead = unit(2, "marine")
        medivac = unit(3, "medivac")
        starters = [marine, dead, medivac]
        self.trial.starting_tags = {u.tag for u in starters}
        trained = unit(4, "marine")
        factory = unit(5, "factory")
        for transport in (unit(6, "bunker", marine, trained), unit(3, "medivac", marine, trained)):
            current = [factory, transport]
            if transport.tag != 3:
                current.append(medivac)
            saved = self.trial.starting_survivors(current)
            self.assertEqual(arena.units_type_counts(saved), {"medivac": 1, "marine": 1})
            self.assertEqual(arena.units_total_count(saved), 2)
            self.assertEqual(arena.units_total_value(starters) - arena.units_total_value(saved), 50)
            self.assertEqual(transport.passengers, [marine, trained])
        self.assertEqual(self.trial.starting_survivors([factory, trained]), [])

    def test_first_seen_and_order_use_actual_ticks_and_ignore_old_producers(self):
        def unit(tag):
            return NS(tag=tag, unit_type=27, alliance=1, pos=NS(x=15, y=10), orders=[])
        old, new = unit(12), unit(23)
        old.orders = [NS(ability_id=614)]
        step = self.trial.production_arrivals
        self.assertEqual(step(4, (10, 10), [old]), [])
        self.assertEqual(step(8, (10, 10), [old]), [(27, 15, 10)])
        self.assertEqual(step(12, (10, 10), [old, new]), [])
        row, = self.trial.macro["structures"]
        self.assertNotIn("first_order", row)
        new.orders = [NS(ability_id=614)]
        step(24, (10, 10), [old, new])
        step(28, (10, 10), [old, new])
        self.assertEqual((row["tag"], row["seen"], row["first_order"], row["wait_loops"]),
                         (23, 12, 24, 12))
        self.assertFalse(self.trial.errors)

    def test_production_offsets_rotate_with_the_resource_line(self):
        for direction, expected in [
            ((0, 1), (15, 10)), ((0, -1), (5, 10)),
            ((1, 0), (10, 5)), ((-1, 0), (10, 15)),
        ]:
            trial = arena.ConcurrentFights(self.spec, [])
            site = NS(ux=direction[0], uy=direction[1])
            self.assertEqual(trial.production_arrivals(8, (10, 10), [], site), [(27, *expected)])

    def test_missing_structure_invalidates_run(self):
        self.trial.production_arrivals(8, (10, 10), [])
        self.trial.production_arrivals(12, (10, 10), [])
        self.assertTrue(self.trial.errors)

    def test_invalid_schedules(self):
        for entry in ([0, "factory", 5, 0], [5, "stargate", 5, 0],
                      [5, "factory", 0, 0], [5, "factory", float("nan"), 0],
                      [5, "factory", 0], [480, "barracks", 0, 6]):
            self.spec.home_production = [entry]
            self.assertTrue(arena.validate_scenarios([self.spec]))
        self.spec.home_production = [[60, "barracks", 0, 6]]
        self.spec.allow_macro = False
        self.assertTrue(arena.validate_scenarios([self.spec]))


class TestOrderEvidence(unittest.IsolatedAsyncioTestCase):
    def test_shroud_uses_live_point_spell_and_only_credits_its_receipts(self):
        battery = NS(ability_id=4111, friendly_name="Effect ShieldBatteryRecharge", available=True, target=3)
        cloud = NS(ability_id=4109, friendly_name="Effect AmorphousArmorcloud", available=True, target=2)
        live = arena.shroud_ability([battery, cloud])
        expected = arena.wire_abilities([4111], live)
        self.assertEqual(expected, [4109])
        self.assertEqual(arena.evaluate_spell_verification(expected, 1, {"4111": 1}), (False, False))
        self.assertEqual(arena.evaluate_spell_verification(expected, 1, {"4109": 1}), (True, False))
        cloud.available = False
        self.assertIsNone(arena.shroud_ability([battery, cloud]))
        self.assertEqual(arena.wire_abilities([74, 4111], None), [74])
        cloud.available, cloud.target = True, 3
        self.assertIsNone(arena.shroud_ability([cloud]))
        cloud.target, cloud.ability_id, cloud.friendly_name, cloud.link_name = 2, 4111, "", "Microbial_Shroud"
        self.assertEqual(arena.shroud_ability([cloud]), 4111)

    def test_concurrent_shroud_credits_only_the_casting_team(self):
        def fight():
            return dict(result="unresolved", source={"expected_abilities": [4111]},
                        accepted_abilities={}, first_ability_loops={}, shared_orders=0,
                        first_order=None, orders=0, first_local_order=None, local_orders=0,
                        site=(20, 20))

        fights = NS(start_loop=100, teams=[({5}, {6}), ({7}, {8})], rows=[fight(), fight()],
                    spec=NS(allow_macro=False))
        cmd = NS(ability_id=4109, unit_tags=[7], WhichOneof=lambda _: "target_world_space_pos",
                 target_world_space_pos=NS(x=20, y=20))
        arena.ConcurrentFights.command(fights, cmd, 112, shroud_id=4109)
        self.assertEqual(fights.rows[0]["accepted_abilities"], {})
        self.assertEqual(fights.rows[1]["accepted_abilities"], {"4111": 1})
        self.assertEqual(fights.rows[1]["first_ability_loops"], {"4111": 12})

    def test_show_enemies_and_deaths_from_first_playable_observation(self):
        def delivered(phase, count):
            units = [NS(tag=i, alliance=a) for i, a in enumerate((4, 1, 2, 4, 3), 1)]
            event = NS(dead_units=[11, 12])
            obs = NS(raw_data=NS(units=units, event=event))
            arena.hide_setup_contacts(dict(phase=phase, p1_start_cnt=count), obs)
            return [u.alliance for u in units], event.dead_units

        for phase in ("warmup", "carrier_fill", "cleanup"):
            self.assertEqual(delivered(phase, 1), ([1, 2, 3], []))
        self.assertEqual(delivered("fighting", 0), ([1, 2, 3], []))
        self.assertEqual(delivered("fighting", 1), ([4, 1, 2, 4, 3], [11, 12]))

    def test_escape_drill_requires_jump_even_after_two_yamatos(self):
        catalog = Path(arena.__file__).with_name("arena-scenarios.json")
        [escape] = [row for row in json.loads(catalog.read_text())["scenarios"]
                    if row["id"] == "sc2-yam-y07-tvp-bc-lowhp-escape-jump-vs-blink-stalkers"]
        ids = escape["expected_abilities"]
        minimum = escape.get("min_expected_casts", 1)
        verify = arena.evaluate_spell_verification
        self.assertEqual(verify(ids, minimum, {"401": 2}), (False, False))
        self.assertEqual(verify(ids, minimum, {"401": 2}, unconfirmed={"2358": 1}), (None, False))
        self.assertEqual(verify(ids, minimum, {"2358": 1}), (True, False))

    def setUp(self):
        self.state = dict(ability_accepted={}, ability_rejected={}, ability_reject_codes={})
        caster = NS(tag=31, alliance=1, unit_type=56, pos=NS(x=1, y=1), energy=75)
        target = NS(tag=92, alliance=4, unit_type=79, pos=NS(x=4, y=5), display_type=1)
        raw = NS(units=[caster, target], player=NS(upgrade_ids=[12]))
        self.ev = arena.OrderEvidence(NS(game_loop=37, raw_data=raw))

    def test_opening_orders_include_repeated_abilities_and_normalize_mixed_selections(self):
        raw = self.ev.observation.raw_data
        raw.units.append(NS(tag=32, alliance=1, unit_type=48, pos=NS(x=1, y=2), energy=0))
        self.ev.record(self.state, [order(23, 31, 32), order(23, 32, 31)], [1, 1])
        self.ev.record(self.state, [order(23, 31)], [2])
        self.ev.record(self.state, [order(23, 31)], [])
        self.ev.record(self.state, [order(23, 999)], [1])
        rows = self.ev.report()["p1_opening_orders"]
        self.assertEqual(len(rows), 3)
        self.assertEqual(rows[0], rows[1])
        self.assertEqual(rows[0]["members"], [[48, 1, 2], [56, 1, 1]])
        self.assertEqual(rows[0]["destination"], [79, 4, 5])
        self.assertEqual(rows[2]["missing_members"], 1)
        self.ev.record(self.state, [order(23, 31)] * 40, [1] * 40)
        self.assertEqual(len(self.ev.report()["p1_opening_orders"]), 32)

    async def test_sample_owned_abilities_and_log_rejections(self):
        obs = self.ev.observation
        obs.raw_data.units[0].weapon_cooldown = 2
        obs.raw_data.units.append(NS(tag=32, alliance=1, unit_type=56, pos=NS(x=1, y=2),
                                     energy=0, weapon_cooldown=0))
        sent = []
        protocol = NS(Request=lambda: NS(query=NS(abilities=NS(add=lambda unit_tag: sent.append(unit_tag)))))

        async def rpc(ws, request):
            return NS(query=NS(abilities=[NS(unit_tag=31, abilities=[NS(ability_id=3753)])]))

        for tick in (37, 41, 53):
            obs.game_loop = tick
            await self.ev.sample_choices(obs, rpc, None, protocol)
        self.assertEqual(sent, [31, 32, 31, 32])
        pixels = bytearray(6 * 7)
        pixels[5 * 6 + 4] = 1
        obs.raw_data.map_state = NS(visibility=NS(bits_per_pixel=8, size=NS(x=6, y=7), data=bytes(pixels)))
        self.ev.record(self.state, [order(3753, 31)], [88])
        report = self.ev.report()
        groups = report["p1_ability_windows"][0]["groups"]
        self.assertEqual([g["available"] for g in groups], [(3753,), None])
        self.assertEqual(report["p1_command_log"], [[53, 3753, 88, [31], 92, False]])

        view, = report["p1_target_views"]
        self.assertEqual((view["command"], view["display"], view["tile"]), (0, 1, 1))
        self.assertIsNone(self.ev.tile_visibility(obs.raw_data, NS(x=-0.5, y=0)))
        obs.raw_data.map_state.visibility.data = b""
        self.assertIsNone(self.ev.tile_visibility(obs.raw_data, NS(x=4, y=5)))
        for tick in (53, 57, 61):
            obs.game_loop = tick
            await self.ev.sample_choices(obs, rpc, None, protocol, recast=True)
        self.assertEqual([w["loop"] for w in self.ev.ability_windows], [37, 53, 57, 61])

    def test_partial_response_does_not_assign_results_or_award_spell(self):
        self.ev.record(self.state, [order(3747, 31), order(23, 3, 4)], [1])
        self.assertEqual(self.ev.report()["p1_ability_unconfirmed"], {"3747": 1, "23": 2})
        self.assertFalse(self.state["ability_accepted"])
        self.assertFalse(self.state["ability_rejected"])
        verify = arena.evaluate_spell_verification
        self.assertEqual(verify([3747], 1, {}, unconfirmed=self.ev.unconfirmed), (None, False))
        self.assertEqual(verify([3747], 2, {}, unconfirmed=self.ev.unconfirmed), (False, False))
        self.assertEqual(verify([3747], 1, {"3747": 1}, unconfirmed=self.ev.unconfirmed), (True, False))
        self.assertFalse(arena.OrderEvidence().unconfirmed)

    def test_target_counts_include_repeats_and_distinguish_unobserved_units(self):
        cmd = order(3753, 31)
        self.ev.record(self.state, [cmd], [2])
        self.ev.record(self.state, [cmd], [2])
        target = self.ev.observation.raw_data.units[1]
        target.unit_type = 85
        self.ev.record(self.state, [cmd], [2])
        self.ev.record(self.state, [cmd], [1])
        self.ev.record(self.state, [cmd], [])
        self.ev.observation.raw_data.units.pop()
        self.ev.record(self.state, [order(23, 21, 22)], [1])
        report = json.loads(json.dumps(self.ev.report()))
        rows = report["p1_unit_targets"]
        self.assertEqual([(r["ability"], r["target_type"], r["result"], r["count"]) for r in rows],
                         [(3753, 79, 2, 2), (3753, 85, 2, 1), (3753, 85, 1, 1),
                          (3753, 85, None, 1), (23, None, 1, 2)])
        self.assertEqual(len(report["p1_order_samples"]), 4)
        self.assertEqual(arena.OrderEvidence().report()["p1_unit_targets"], [])

    def test_activity_counts_consecutive_observations_without_claiming_hits(self):
        def observe(loop, *units):
            self.ev.observe(NS(game_loop=loop, raw_data=NS(units=units)))

        def unit(tag, cd, order, kind=49, alliance=1):
            return NS(tag=tag, unit_type=kind, alliance=alliance, weapon_cooldown=cd,
                      orders=[NS(ability_id=order)] if order else [])

        observe(40, unit(1, 0, 16), unit(2, 6, 16), unit(3, 0, 23, 53, 4))
        observe(40, unit(1, 8, 23))
        observe(44, unit(1, 9, 23), unit(2, 2, None))
        observe(48, unit(1, 17, 23, 53))
        observe(52, unit(2, 10, 23))
        rows = json.loads(json.dumps(self.ev.report()))["p1_weapon_activity"]
        self.assertEqual(rows["49"], dict(unit_samples=5, move_order_zero_cooldown=1,
                                          moving_transitions=0, moving_cooldown_rises=0,
                                          transitions=2, cooldown_rises=1,
                                          first_rise_loop=44, attack_order_samples=2))
        self.assertEqual(rows["53"], dict(unit_samples=1, attack_order_samples=1,
                                          moving_transitions=0, moving_cooldown_rises=0))
        self.assertNotIn("p1_weapon_activity", arena.OrderEvidence().report())

    def test_precloak_uses_first_later_observation_of_each_original_unit(self):
        roster = [("ghost", 2, 0, 0), ("banshee", 1, 0, 0)]
        def force(loop, states):
            units = [NS(tag=tag, unit_type=kind, alliance=1, cloak=state)
                     for (tag, kind), state in zip([(1, 50), (2, 50), (3, 55)], states)]
            return NS(game_loop=loop, raw_data=NS(units=units))

        start = force(100, [3, 3, 3])
        for states, expected in [([4, 2, 1], 3), ([3, 4, 4], 2), ([4], 1)]:
            ev = arena.OrderEvidence()
            ev.expect_cloak(100, roster, start.raw_data.units)
            ev.observe_cloak(start)
            self.assertIsNone(ev.report()["cloak_setup"]["observed"])
            ev.observe_cloak(force(104, states))
            ev.observe_cloak(force(108, [4, 4, 4]))
            self.assertEqual(ev.report()["cloak_setup"], dict(expected=3, observed=expected, roster_ok=True))
        self.ev.expect_cloak(100, roster, start.raw_data.units[:-1])
        self.assertFalse(self.ev.report()["cloak_setup"]["roster_ok"])

    def test_precloak_does_not_require_the_bot_to_cast_cloak_again(self):
        rows = json.loads(Path(arena.__file__).with_name("arena-scenarios.json").read_text())["scenarios"]
        spells = {r["id"].split("-")[2]: r.get("expected_abilities") for r in rows
                  if r.get("p1_pre_cloaked") and "ghost" in [u[0] for u in r["p1_units"]]}
        self.assertEqual(spells, {"d12": [2714], "d13": [2714], "d14": [1628]})

    def test_count_only_accepted_direct_detector_attacks_by_shooter(self):
        obs = self.ev.observation
        caster, target = obs.raw_data.units
        caster.unit_type, target.unit_type = 35, 129
        self.ev.expect_cloak(30, [("ghost", 1, 0, 0)], [NS(tag=1, unit_type=50, alliance=1)])
        self.ev.record(self.state, [order(23, 31, 92, 99), order(23, 31), order(2714, 31)], [1, 2, 1])
        self.ev.record(self.state, [order(23, 31)], [])
        target.display_type = 2
        self.ev.record(self.state, [order(23, 31)], [1])
        self.assertEqual(self.ev.report()["detector_attack_orders"], {"35": 1})

    def test_moving_fire_needs_displacement_and_move_at_both_samples(self):
        def sample(loop, x, cd, order=16, kind=78):
            u = NS(tag=1, unit_type=kind, alliance=1, weapon_cooldown=cd,
                   orders=[NS(ability_id=order)], pos=NS(x=x, y=10))
            self.ev.observe_weapons(NS(game_loop=loop, raw_data=NS(units=[u])))

        sample(0, 1, 0, 23)
        sample(4, 2, 8)  # shot before a move
        sample(8, 2, 10)  # stationary
        sample(12, 3, 6)
        sample(16, 4, 12)
        sample(16, 5, 13)  # duplicate loop
        sample(20, 6, 14, kind=35)  # mode change
        sample(24, 7, 15)
        row = self.ev.report()["p1_weapon_activity"]["78"]
        self.assertEqual(row["moving_transitions"], 2)
        self.assertEqual(row["moving_cooldown_rises"], 1)
        self.assertEqual(row["cooldown_rises"], 3)

    def test_blink_tracks_each_stalker_against_the_same_visible_enemy_position(self):
        def unit(tag, owner, kind, x, display=1):
            return NS(tag=tag, alliance=owner, unit_type=kind, pos=NS(x=x, y=0),
                      display_type=display, energy=0, weapon_cooldown=0, orders=[])

        def observe(loop, *units):
            self.ev.observe(NS(game_loop=loop, raw_data=NS(
                units=units, player=NS(upgrade_ids=[87]))))

        def blink(*tags, result=1, ability=3687):
            action = order(ability, *tags)
            cmd = action.action_raw.unit_command
            cmd.WhichOneof = lambda _: "target_world_space_pos"
            cmd.target_world_space_pos = NS(x=6, y=0)
            self.ev.record(self.state, [action], [] if result is None else [result])

        a = unit(1, 1, 74, 1)
        b = unit(2, 1, 74, 9)
        tank = unit(3, 4, 32, 12)
        observe(212, a, b, tank, unit(4, 4, 48, 2, display=2))
        blink(1, 2, 99)
        observe(212, a, b, tank)
        observe(216, unit(1, 1, 74, 5), unit(2, 1, 74, 8), unit(3, 4, 32, 30))
        observe(372, a, tank)
        blink(1, result=3, ability=1442)
        observe(376, a)
        blink(1)
        observe(380, b)
        blink(2, result=None)
        report = self.ev.report()
        rows = report["p1_blinks"]
        self.assertEqual([row["tag"] for row in rows], [1, 2, 1, 1, 2])
        self.assertEqual([row["requested_gain"] for row in rows[:2]], [5, -3])
        self.assertEqual([row["observed_gain"] for row in rows[:2]], [4, -1])
        self.assertEqual(rows[0]["enemy_type"], 32)
        self.assertEqual(rows[0]["observed_loop"], 216)
        self.assertEqual(rows[2]["since_accepted"], 160)
        self.assertEqual(rows[3]["since_accepted"], 164)
        self.assertEqual(rows[2]["result"], 3)
        self.assertNotIn("requested_gain", rows[3])
        self.assertIsNone(rows[4]["result"])
        for row in rows[2:]:
            self.assertNotIn("observed_gain", row)
        self.assertEqual(arena.format_stream_jsonl_record(dict(id="blink", **report))["p1_blinks"], rows)
        self.assertNotIn("p1_blinks", arena.OrderEvidence().report())

    def test_matrix_setup_uses_live_upgrade_identity(self):
        expected = [3747, 3753, 1764]
        request = ["Stim", "InterferenceMatrix"]
        verify = arena.evaluate_spell_verification
        for uid, other in ((299, 300), (300, 299)):
            data = NS(upgrades=[NS(name="InterferenceMatrix", upgrade_id=uid, ability_id=807)])
            catalog = arena.research_catalog(data)
            missing = arena.matrix_setup(request, expected, catalog, [15, 16, 17, other, 807])
            self.assertEqual(missing, dict(upgrade_id=uid, research_ability=807, status="missing"))
            self.assertEqual(verify(expected, 1, {"3753": 2, "1764": 1}, matrix=missing), (None, False))
            stream = arena.format_stream_jsonl_record(dict(id="test", matrix_setup=missing,
                                                          spell_verified=None, spell_unconfirmed=True))
            self.assertEqual(stream["matrix_setup"], missing)
            self.assertTrue(stream["spell_unconfirmed"])
            ready = arena.matrix_setup(request, expected, catalog, [uid])
            self.assertEqual(verify(expected, 1, {"3753": 2}, matrix=ready), (False, False))
            self.assertEqual(verify(expected, 1, {"3747": 1}, matrix=ready), (True, False))
            self.assertEqual(verify(expected, 1, {}, matrix=ready, unconfirmed={"3747": 1}), (None, False))
        unknown = arena.matrix_setup(request, expected, {}, [299])
        self.assertEqual(unknown["status"], "unknown")
        self.assertEqual(verify(expected, 1, {}, matrix=unknown), (None, False))
        self.assertIsNone(arena.matrix_setup([], [3753], {}, []))

    def test_unknown_does_not_change_pass_rate(self):
        rows = [dict(id=name, winner="Mothman", category="ability-mastery",
                     expected_abilities=[3747], spell_verified=value, spell_unconfirmed=value is None)
                for name, value in (("good", True), ("unknown", None), ("miss", False))]
        report = arena._build_aggregate_report(NS(map="map"), rows, 5, "dummy")
        summary = report["summary"]
        self.assertEqual(summary["spell_unconfirmed_ids"], ["unknown"])
        self.assertEqual(summary["spell_unverified_ids"], ["miss"])
        self.assertEqual(summary["spell_verified_pct"], 50)

    async def test_mixed_actions_probe_only_first_unsupported_per_ability(self):
        camera = NS(HasField=lambda _: False)
        actions = [camera, order(3747, 31), order(3753, 31), order(23, 10, 11)]
        sent = []
        protocol = NS(Request=lambda: NS(query=NS(abilities=NS(add=lambda unit_tag: sent.append(unit_tag)))))

        async def rpc(ws, request):
            return NS(query=NS(abilities=[NS(unit_tag=31, abilities=[NS(ability_id=3753)])]))

        for _ in range(2):
            await self.ev.observe_results(self.state, actions, [1, 2, 1, 1], rpc, None, protocol)
        self.ev.record(self.state, [order(3747, 31)], [1])
        self.assertEqual(sent, [31])
        self.assertEqual(self.state["ability_reject_codes"], {"3747": 2})
        self.assertEqual(self.state["ability_rejected"], {"3747": 2})
        self.assertEqual(self.state["ability_accepted"], {"3753": 2, "23": 4, "3747": 1})
        samples = json.loads(json.dumps(self.ev.report()))["p1_order_samples"]
        self.assertEqual(len(samples), 4)
        self.assertEqual(samples[0]["available_after"], [3753])
        self.assertEqual(samples[0]["center_distance"], 5)
        self.assertEqual(samples[0]["energy"], 75)
        self.assertEqual(samples[0]["target_type"], 79)
        self.assertNotIn("available_after", samples[-1])


if __name__ == "__main__":
    unittest.main()
