import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

from wall_engine import CATALOG, HARNESS, command, inventory, result

spec = importlib.util.spec_from_file_location("wall_arena", HARNESS)
arena = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = arena
spec.loader.exec_module(arena)


def unit(
    tag, kind, x=0.0, *, y=0.0, orders=(), flying=False, alliance=1, hallucination=False
):
    return SimpleNamespace(
        tag=tag,
        alliance=alliance,
        unit_type=kind,
        pos=SimpleNamespace(x=x, y=y),
        orders=[SimpleNamespace(ability_id=ability) for ability in orders],
        is_flying=flying,
        is_hallucination=hallucination,
        health=50.0,
    )


def issue(wall, ability, actor):
    command = SimpleNamespace(
        ability_id=ability,
        unit_tags=[actor.tag],
        queue_command=False,
        WhichOneof=lambda _: "target_world_space_pos",
    )
    wall.accepted(command, {actor.tag: actor})


class WallEngineTest(unittest.TestCase):
    def test_inventory_preserves_scope_and_fixture_ids(self):
        cases = inventory(CATALOG)
        self.assertEqual(cases["depot-cycle"]["race"], "Terran")
        self.assertEqual(cases["depot-passage"]["id"], "terran-raised-ramp-egress")
        self.assertEqual(cases["expansion-block"]["map"], "PersephoneAIE_v4.SC2Map")
        self.assertEqual(cases["simcity-egress"]["runner"], "production_exit_drill.py")
        self.assertNotIn("id", cases["wall-placement"])

    def test_old_snapshot_can_still_run_its_original_drills(self):
        with tempfile.TemporaryDirectory() as tmp:
            catalog = Path(tmp) / "arena-scenarios.json"
            data = json.loads(CATALOG.read_bytes())
            data["scenarios"] = [
                s for s in data["scenarios"] if s["id"] != "terran-raised-ramp-egress"
            ]
            catalog.write_text(json.dumps(data))
            cases = inventory(catalog)
            self.assertIn("depot-cycle", cases)
            self.assertNotIn("depot-passage", cases)

    def test_command_uses_one_exact_case_and_capture(self):
        case = inventory(CATALOG)["depot-cycle"]
        args = command(
            HARNESS, case, Path("arena"), Path("maps"), Path("out"), "TR", 42
        )
        self.assertEqual(args[args.index("--scenario-ids") + 1], case["id"])
        self.assertEqual(args[args.index("--duel-seed") + 1], "42")
        self.assertIn("--capture-inputs", args)

    def test_startup_failure_does_not_count_as_a_policy_result(self):
        case = inventory(CATALOG)["depot-cycle"]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "arena.json"
            path.write_text('{"scenarios":[]}')
            with self.assertRaisesRegex(ValueError, "missing matched bot result"):
                result(path, case, "TR")
            row = {
                "id": case["id"],
                "challenger": "TR",
                "start_loop": 48,
                "end_loop": 80,
                "win_type": "non_combat_fail",
                "non_combat_metrics": {"enemies_breached": 7},
                "p1_ability_accepted": {},
            }
            path.write_text(json.dumps({"scenarios": [row]}))
            self.assertEqual(result(path, case, "TR"), row)
            row["end_loop"] = row["start_loop"]
            path.write_text(json.dumps({"scenarios": [row]}))
            with self.assertRaisesRegex(ValueError, "no live exercise"):
                result(path, case, "TR")


class WallScoringTest(unittest.TestCase):
    site = SimpleNamespace(cx=0.0, cy=0.0, ux=1.0, uy=0.0)

    def score(self, wall, *, accepted=None, target=1):
        scenario = SimpleNamespace(
            non_combat_objective="deployable-wall-control",
            non_combat_params={
                "variant": wall.variant,
                "target_exit": target,
                "pass_score_min": 75,
            },
        )
        return arena.evaluate_non_combat_objective(
            scenario,
            {"nc": {"wall_control": wall}, "ability_accepted": accepted},
            120,
            0,
            0,
        )

    def observe(self, wall, *actors, enemies=()):
        wall.observe(actors, enemies, self.site)

    def depot_cycle(self, wall):
        issue(wall, 558, unit(1, 47))
        self.observe(wall, unit(1, 19))
        issue(wall, 556, unit(1, 19))
        self.observe(wall, unit(1, 47))

    def test_wire_only_attributes_an_aligned_successful_receipt(self):
        wall = arena.WallControlEvidence("depot-wall")
        depot = unit(1, 47)
        evidence = arena.OrderEvidence(
            observation=SimpleNamespace(raw_data=SimpleNamespace(units=[depot])),
            opening_orders=[None] * 32,
            samples={("558", code): {} for code in (None, 1, 9)},
        )
        command = SimpleNamespace(
            ability_id=558, unit_tags=[1], WhichOneof=lambda _: None
        )
        action = SimpleNamespace(
            HasField=lambda _: True,
            action_raw=SimpleNamespace(HasField=lambda _: True, unit_command=command),
        )
        state = {
            "nc": {"wall_control": wall},
            "ability_accepted": {},
            "ability_rejected": {},
            "ability_reject_codes": {},
        }
        evidence.record(state, [action], [])
        evidence.record(state, [action], [9])
        self.assertFalse(wall.depot_phase)
        evidence.record(state, [action], [1])
        self.assertEqual(wall.depot_phase, {1: "raise-issued"})

    def test_receipt_totals_and_mismatched_depots_cannot_pass(self):
        wall = arena.WallControlEvidence("depot-wall")
        self.observe(wall, unit(7, 48, -1))
        issue(wall, 558, unit(1, 47))
        self.observe(wall, unit(1, 19))
        issue(wall, 556, unit(2, 19))
        self.observe(wall, unit(1, 19), unit(2, 47), unit(7, 48, 5))
        passed, _, metrics, _ = self.score(wall, accepted={"558": 1, "556": 1})
        self.assertFalse(passed)
        self.assertEqual(metrics["allies_exited"], 1)
        self.assertEqual(metrics["depot_cycles_observed"], 0)
        self.assertEqual(metrics["depot_lower_cmds"], 1)

    def test_raised_observation_and_lower_receipt_have_to_precede_lowered_state(self):
        wall = arena.WallControlEvidence("depot-wall")
        issue(wall, 558, unit(1, 47))
        issue(wall, 556, unit(1, 19))
        self.observe(wall, unit(1, 19))
        self.observe(wall, unit(1, 47))
        self.assertFalse(wall.released)
        issue(wall, 556, unit(1, 19))
        self.observe(wall, unit(1, 19))
        self.assertFalse(wall.released)
        self.observe(wall, unit(1, 47))
        self.assertEqual(wall.released, {1})

    def test_no_exit_and_early_exit_fail_despite_valid_depot_cycle(self):
        wall = arena.WallControlEvidence("depot-wall")
        self.observe(wall, unit(7, 48, -1))
        self.observe(wall, unit(7, 48, 5))
        self.depot_cycle(wall)
        self.observe(wall, unit(7, 48, 5))
        passed, _, metrics, _ = self.score(wall)
        self.assertFalse(passed)
        self.assertEqual(metrics["depot_cycles_observed"], 1)
        self.assertEqual(metrics["allies_exited_after_release"], 0)

    def test_combat_crossings_can_exceed_target_but_a_breach_fails(self):
        wall = arena.WallControlEvidence("depot-wall")
        actors = [
            unit(7, 48, -1),
            unit(8, 48, -1),
            unit(9, 45, -1),
            unit(10, 48, -1, flying=True),
            unit(11, 48, -1, hallucination=True),
            unit(12, 48, 5),
        ]
        self.observe(wall, *actors)
        self.depot_cycle(wall)
        for actor in actors:
            actor.pos.x = 5
        self.observe(wall, *actors)
        passed, _, metrics, context = self.score(wall)
        self.assertTrue(passed)
        self.assertEqual(metrics["allies_exited"], 2)
        self.assertEqual(metrics["target_exit"], 1)
        self.assertIn("exited=2, target=1", context)
        self.observe(wall, enemies=[unit(15, 105, -3, alliance=4)])
        self.assertFalse(self.score(wall)[0])

    def test_protoss_requires_observed_hold_and_a_real_same_tag_release(self):
        wall = arena.WallControlEvidence("protoss-door")
        zealot = unit(1, 73)
        self.observe(wall, zealot, unit(7, 74, -1))
        issue(wall, 18, zealot)
        self.observe(wall, zealot)
        self.assertFalse(self.score(wall, accepted={"18": 1})[0])
        self.observe(wall, unit(1, 73, orders=(23, 18)), unit(7, 74, -1))
        issue(wall, 16, unit(2, 73))
        self.observe(wall, unit(1, 73, 2))
        self.assertFalse(wall.released)
        issue(wall, 16, zealot)
        self.observe(wall, unit(1, 73, 2, orders=(18,)))
        self.assertFalse(wall.released)
        self.observe(wall, unit(1, 73, 0.5))
        self.assertFalse(wall.released)
        self.observe(wall, unit(1, 73, 2))
        self.assertFalse(self.score(wall)[0])
        self.observe(wall, unit(7, 74, 0.0))
        self.observe(wall, unit(7, 74, 5))
        passed, _, metrics, _ = self.score(wall, accepted={"18": 1})
        self.assertTrue(passed)
        self.assertEqual(metrics["zealot_holds_observed"], 1)
        self.assertEqual(metrics["zealot_releases_observed"], 1)

    def test_south_door_counts_real_crossings_with_nexus_behind_the_formation(self):
        wall = arena.WallControlEvidence("protoss-door")
        # The acquired guard and recorded natural center from Acropolis south.
        site = SimpleNamespace(cx=143.25, cy=57.88, ux=0.0, uy=1.0)
        zealot = unit(1, 73, 138.5, y=69.5)
        issue(wall, 18, zealot)
        starts = [(139.41, 64.32), (139.56, 66.31), (140.57, 64.56), (138.73, 65.47)]
        passage = [(138.65, 69.48), (138.37, 69.51), (138.48, 69.54), (138.20, 69.63)]
        outside = [(134.82, 73.45), (131.61, 72.74), (134.49, 74.94), (136.70, 74.48)]

        def stalkers(points):
            return [unit(tag, 74, x, y=y) for tag, (x, y) in enumerate(points, 2)]

        wall.observe(
            [unit(1, 73, 138.5, y=69.5, orders=(18,)), *stalkers(starts)], [], site
        )
        issue(wall, 16, zealot)
        wall.observe([unit(1, 73, 140.01, y=67.99), *stalkers(starts)], [], site)
        wall.observe(stalkers(passage), [], site)
        wall.observe(stalkers(outside), [], site)
        passed, _, metrics, _ = self.score(wall, target=4)
        self.assertTrue(passed)
        self.assertEqual(metrics["allies_exited_after_release"], 4)

    def test_north_door_ignores_movement_short_of_gap_and_an_outside_bypass(self):
        wall = arena.WallControlEvidence("protoss-door")
        site = SimpleNamespace(cx=32.75, cy=114.12, ux=0.0, uy=-1.0)
        zealot = unit(1, 73, 35.5, y=101.5)
        issue(wall, 18, zealot)
        wall.observe(
            [
                unit(1, 73, 35.5, y=101.5, orders=(18,)),
                unit(2, 74, 33.87, y=107.64),
                unit(3, 74, 32.18, y=104.8),
            ],
            [],
            site,
        )
        issue(wall, 16, zealot)
        wall.observe(
            [
                unit(1, 73, 35.7424, y=103.622),
                unit(2, 74, 31.75, y=102.87),
                unit(3, 74, 30.0, y=98.0),
            ],
            [],
            site,
        )
        self.assertFalse(self.score(wall, target=1)[0])
        self.assertEqual(wall.exited, set())


if __name__ == "__main__":
    unittest.main()
