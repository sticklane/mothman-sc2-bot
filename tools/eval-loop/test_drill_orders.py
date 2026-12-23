import contextlib
import hashlib
import io
import json
import os
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from drill_orders import (
    arrivals,
    attack_history,
    attack_summary,
    blocked_cell,
    compare,
    compare_recorded,
    gather_waits,
    main,
    observation,
    plan,
    pursuit_windows,
    recorded_window,
    reload_turns,
    response_history,
    selection_summary,
    shared_moves,
    site_activity,
    site_attention,
    site_order_changes,
    site_weapons,
    stage,
)


class DrillOrders(unittest.TestCase):
    def test_pursuit_requires_continuous_visible_alternatives_and_a_ready_attack(self):
        with patch.dict(os.environ, PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION="python"):
            try:
                from s2clientprotocol import sc2api_pb2 as sc
            except ImportError:
                self.skipTest("requires the arena replay libraries")

        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "data.pb"
            data = sc.Response()
            data.data.units.add(unit_id=74).weapons.add(type=1, range=6)
            data.data.units.add(unit_id=49).weapons.add(type=1, range=5)
            path.write_bytes(data.SerializeToString())
            game = dict(path=folder, data=str(path), side=1)
            frames = []
            for tick in range(0, 60, 4):
                frames.append(dict(tick=tick))
                packet = sc.Response()
                obs = packet.observation.observation
                obs.game_loop = tick
                obs.player_common.player_id = 1
                own = obs.raw_data.units.add(tag=11, owner=1, alliance=1, unit_type=74,
                                             radius=0.5, weapon_cooldown=1 if tick == 8 else 0)
                own.orders.add(ability_id=16 if tick == 16 else 23, target_unit_tag=41)
                for tag, x in [(41, 6.8 if tick == 36 else 9), (42, 6.75)]:
                    e = obs.raw_data.units.add(tag=tag, alliance=4, display_type=1,
                                               unit_type=49, radius=0.375)
                    e.pos.x = x
                    if tag == 42:
                        e.is_flying = tick == 20
                        e.is_hallucination = tick == 24
                        e.cloak = 1 if tick == 28 else 3
                        e.display_type = 2 if tick == 32 else 1
                    if tag == 41 and tick == 44:
                        e.display_type = 2
                (Path(folder) / f"{tick}.pb").write_bytes(packet.SerializeToString())
            rows = list(pursuit_windows(game, frames))
            self.assertEqual([(r["start"], r["last"], r["samples"]) for r in rows],
                             [(0, 4, 2), (48, 56, 3)])
            self.assertEqual(rows[0]["first_alternative"], 42)
            self.assertAlmostEqual(rows[0]["initial_gap"], 2.125)
            self.assertAlmostEqual(rows[0]["initial_margin"], 0.125)

    def test_reload_turns_require_three_accepted_orders_and_one_observed_reload(self):
        def cmd(ability, target=0):
            return dict(ability=ability, units=[7], target=target, x=3.1, y=1,
                        result=1, queued=False)
        requests = [cmd(16), cmd(23, 99), cmd(16)]
        frames = [dict(tick=i * 4, proposals=[dict(c, group="guards", source="tactics")])
                  for i, c in enumerate(requests)]
        frames[0]["proposals"][0]["x"] = 3.0999999046325684
        recorded = dict(source="proxy_requests", different_ticks=[], frames=[
            dict(tick=i * 4, commands=[c]) for i, c in enumerate(requests)])
        cooldown = [16, 12, 8]
        orders = [None, SimpleNamespace(ability_id=16, target_unit_tag=0),
                  SimpleNamespace(ability_id=23, target_unit_tag=99)]

        def sample(game, tick):
            i = tick // 4
            unit = SimpleNamespace(owner=1, tag=7, unit_type=311, pos=SimpleNamespace(x=1, y=2),
                                   health=70, shield=30, weapon_cooldown=cooldown[i],
                                   orders=[orders[i]] if orders[i] else [])
            return SimpleNamespace(observation=SimpleNamespace(raw_data=SimpleNamespace(units=[unit])))

        def turns():
            with patch("drill_orders.observation", sample):
                return list(reload_turns({"side": 1}, frames, recorded))

        event, = turns()
        self.assertEqual(event["tag"], 7)
        self.assertEqual([o["tick"] for o in event["orders"]], [0, 4, 8])
        self.assertEqual(event["orders"][0]["matching_proposals"], [["tactics", "guards"]])
        recorded["different_ticks"] = [4]
        self.assertIsNone(turns()[0]["orders"][2]["matching_proposals"])
        for extra in ({"result": 2}, {"queued": True}, {"units": [3]}, {"target": 12}):
            recorded["frames"][1]["commands"] = [dict(requests[1], **extra)]
            self.assertEqual(turns(), [])
        recorded["frames"][1]["commands"] = [requests[1]]
        for cooldown in ([8, 4, 2], [16, 0, 12], [16, 12, 28]):
            self.assertEqual(turns(), [])
        cooldown = [16, 12, 8]
        orders[1] = None
        self.assertEqual(turns(), [])

    def test_order_comparison_is_local_and_skips_missing_or_finished_ticks(self):
        move = {
            "ability": 16,
            "x": 1.1,
            "y": 2,
            "target": 0,
            "queued": False,
            "units": [2, 1],
        }
        actual = {8: [move], 16: [], 20: [move]}
        frames = [
            {"tick": 4, "commands": []},
            {"tick": 8, "commands": [dict(move, units=[1], x=1.10000001)]},
            {"tick": 12, "commands": [move]},
            {"tick": 16, "commands": [move]},
            {"tick": 20, "commands": []},
        ]

        def compare(tag):
            return site_order_changes(
                frames, actual, 8, {"starting_tags": [[tag], []], "end_loop": 12}
            )

        a, b = compare(1), compare(2)
        self.assertEqual((a["compared"], a["missing"], a["changed"]), (2, 1, 1))
        self.assertEqual(a["first"]["loop"], 8)
        self.assertEqual(a["first"]["reconstructed"][0]["units"], [1])
        self.assertEqual((b["first"]["loop"], b["changed"]), (0, 2))
        self.assertEqual(b["first"]["recorded"][0]["units"], [2])

    def test_blocked_orders_use_map_bits_and_ignore_flying_units(self):
        from types import SimpleNamespace as NS

        grid = NS(size=NS(x=5, y=2), data=bytes([1, 128]), bits_per_pixel=1)
        self.assertFalse(blocked_cell(grid, 2.9, 1))
        self.assertFalse(blocked_cell(grid, 3, 1))
        self.assertTrue(blocked_cell(grid, 4, 1))
        self.assertIsNone(blocked_cell(grid, -0.1, 0))
        self.assertIsNone(blocked_cell(grid, 5, 0))
        self.assertIsNone(blocked_cell(None, 4, 1))
        grid.bits_per_pixel = 8
        grid.data = bytes([255] * 9 + [0])
        self.assertFalse(blocked_cell(grid, 3, 1))
        self.assertTrue(blocked_cell(grid, 4, 1))
        units = [
            NS(
                tag=i,
                unit_type=kind,
                is_flying=air,
                alliance=1,
                pos=NS(x=1, y=1),
                weapon_cooldown=0,
                orders=[],
            )
            for i, kind, air in [(1, 48, False), (2, 55, True)]
        ]
        obs = NS(observation=NS(raw_data=NS(units=units)))
        move = {
            "ability": 16,
            "target": 0,
            "x": 4,
            "y": 1,
            "queued": False,
            "units": [1, 2],
        }
        frames = [{"tick": 8, "commands": [move, dict(move, x=3)]}]
        fights = [{"site": [1, 1], "starting_tags": [[1, 2]]}]
        with (
            patch("drill_orders.observation", return_value=obs),
            patch("drill_orders.start_pathing", return_value=grid),
        ):
            _, (rows,) = site_activity(
                frames, {"start": 8}, {"concurrent": {"fights": fights}}
            )
        self.assertEqual(rows, [{"loop": 0, "to": [4, 1], "blocked_ground": [1]}])

    def test_move_changes_follow_orders_at_each_site(self):
        from types import SimpleNamespace as NS

        def unit(tag, x, ability, dx=0):
            order = NS(
                ability_id=ability,
                target_world_space_pos=NS(x=x + dx, y=20),
                HasField=lambda _: dx != 0,
            )
            return NS(
                tag=tag,
                unit_type=48,
                alliance=1,
                health=45,
                shield=0,
                pos=NS(x=x, y=20),
                weapon_cooldown=0,
                orders=[order],
            )

        units = [
            unit(1, 20, 23),
            unit(2, 20, 16, -5),
            unit(3, 20, 16, 4),
            unit(4, 90, 16, 4),
            unit(5, 40, 23),
            unit(6, 20, 16),
        ]
        obs = NS(observation=NS(raw_data=NS(units=units)))
        move = {
            "ability": 16,
            "target": 0,
            "x": 50,
            "y": 20,
            "units": [1, 2, 3, 4, 5, 6],
            "queued": False,
        }
        frames = [
            {
                "tick": 100,
                "commands": [
                    dict(move, queued=True),
                    dict(move, target=1),
                    dict(move, x=None),
                    move,
                ],
            },
            {"tick": 104, "commands": [move]},
        ]
        fights = [
            {"site": [20, 20], "starting_tags": [[1, 2, 3, 5, 6]], "end_loop": 4},
            {"site": [90, 20], "starting_tags": [[4]]},
        ]
        with patch("drill_orders.observation", return_value=obs):
            _, (a, b) = site_activity(
                frames, {"start": 100}, {"concurrent": {"fights": fights}}
            )
        self.assertEqual(
            a, [{"loop": 0, "to": [50, 20], "attack": [1], "reverse": [2]}]
        )
        self.assertEqual(
            b, [{"loop": t, "to": [50, 20], "reverse": [4]} for t in (0, 4)]
        )

    def test_site_weapons_follow_modes_and_count_only_present_escorts(self):
        from types import SimpleNamespace as NS

        def unit(tag, kind, cd, x=20, hp=45, shield=0, order=16):
            return NS(
                alliance=1,
                tag=tag,
                unit_type=kind,
                health=hp,
                shield=shield,
                orders=[NS(ability_id=order)] if order else [],
                weapon_cooldown=cd,
                pos=NS(x=x, y=20),
            )

        def sample(*units):
            return NS(observation=NS(raw_data=NS(units=units)))

        frames = [{"tick": t} for t in range(100, 121, 4)]
        fights = [
            {"site": [20, 20], "starting_tags": [[1, 2, 3]], "end_loop": 20},
            {"site": [20, 20], "starting_tags": [[4]]},
        ]
        samples = [
            sample(
                unit(1, 33, 8, hp=100),
                unit(2, 48, 0),
                unit(3, 48, 0, shield=3, order=0),
            ),
            sample(unit(1, 32, 12), unit(2, 48, 10, hp=39), unit(3, 48, 10, order=23)),
            sample(unit(1, 32, 0), unit(3, 48, 6), unit(4, 48, 0)),
            sample(
                unit(1, 32, 42),
                unit(2, 48, 14, hp=20),
                unit(3, 48, 13, 33),
                unit(4, 48, 8),
            ),
            sample(unit(1, 32, 38), unit(2, 48, 10)),
            sample(unit(1, 32, 44)),
        ]
        with patch("drill_orders.observation", side_effect=samples):
            a, b = site_weapons(
                frames, {"start": 100}, {"concurrent": {"fights": fights}}
            )
        self.assertEqual(a["33"]["rises"], 0)
        self.assertEqual(a["32"]["rises"], 1)
        self.assertEqual(a["32"]["first"], {"loop": 12, "present": {"32": 1, "48": 1}})
        self.assertEqual(a["48"]["rises"], 2)
        self.assertEqual(a["48"]["last"], 4)
        self.assertIsNone(a["32"]["first_damage"])
        self.assertEqual(
            a["48"]["first_damage"],
            {
                "loop": 4,
                "actors": [
                    {
                        "tag": 2,
                        "drop": 6,
                        "prior_order": 16,
                        "order": 16,
                        "prior_cooldown": 0,
                    },
                    {
                        "tag": 3,
                        "drop": 3,
                        "prior_order": None,
                        "order": 23,
                        "prior_cooldown": 0,
                    },
                ],
            },
        )
        self.assertEqual(b["48"]["rises"], 1)

    def test_gather_tracks_partial_orders_retargets_and_unfinished_work(self):
        def frame(tick, tags, patch, sent=(), fixated=True):
            return {
                "tick": tick,
                "fixated": fixated,
                "command_view": [10, 20],
                "viewport": [24, 18],
                "event_budget_before": 2 if sent else 0,
                "proposals": [
                    {
                        "source": "macro-sat",
                        "ability": 3666,
                        "units": tags,
                        "target": patch,
                        "x": 11,
                        "y": 21,
                    }
                ],
                "commands": [{"ability": 295, "units": sent, "target": patch}],
            }

        rows = list(
            gather_waits(
                [
                    frame(4, [1, 2], 50, fixated=False),
                    frame(8, [1, 2], 50),
                    frame(12, [1, 2], 51, [2]),
                    frame(16, [], 51),
                    frame(20, [1], 51),
                ]
            )
        )
        self.assertEqual(
            [(r["worker"], r["status"], r["wait_loops"]) for r in rows],
            [(2, "sent", 8), (1, "withdrawn", 8), (1, "pending", 0)],
        )
        self.assertEqual(rows[0]["empty_view_ticks"], [8])
        self.assertEqual(rows[0]["retargets"], 1)
        overlap = frame(4, [1], 50, [1])
        overlap["proposals"].extend(frame(4, [1], 51)["proposals"])
        self.assertEqual(next(gather_waits([overlap]))["status"], "sent")

    def test_remote_commands_distinguish_a_type_from_a_subset(self):
        frame = {
            "command_view": [0, 0],
            "viewport": [24, 18],
            "fixated": True,
            "actors": [
                {"tag": i, "xy": [90, 32], "groups": [1 if i < 4 else 2]}
                for i in range(1, 5)
            ],
            "roster": [
                {"slot": 1, "members": [[1, 48], [2, 48], [3, 51]]},
                {"slot": 2, "members": [[4, 48]]},
            ],
            "estimated_events": 12,
            "commands": [
                {"ability": 16, "units": tags}
                for tags in ([1, 2], [1], [1, 2, 3], [1, 4], [1, 2, 3, 4])
            ],
        }
        summary = selection_summary([frame])
        self.assertEqual(summary["estimated_events"], 12)
        self.assertEqual(
            summary["remote_by_ability"],
            {"16": summary["commands_with_remote_members"]},
        )
        self.assertEqual(
            summary["commands_with_remote_members"],
            {
                "whole_type": 1,
                "partial_group": 1,
                "whole_group": 1,
                "combined_groups": 1,
                "no_single_group": 1,
            },
        )

    def test_selection_checks_each_actor_in_the_command_view(self):
        frame = {
            "tick": 100,
            "command_view": [32, 32],
            "camera_after": [90, 32],
            "viewport": [24, 18],
            "fixated": True,
            "actors": [
                {"tag": 1, "xy": [32, 32], "groups": []},
                {"tag": 2, "xy": [90, 32], "groups": [0]},
                {"tag": 3, "xy": [90, 32], "groups": []},
                {"tag": 4, "xy": False, "groups": []},
            ],
            "commands": [{"ability": 16, "units": [1, 2, 3, 4]}],
        }
        summary = selection_summary([frame])
        self.assertEqual(
            summary["counts"],
            {"in_view": 1, "remote_bound": 1, "remote_unbound": 1, "missing": 1},
        )
        self.assertEqual([a["tag"] for a in summary["review"]], [3])
        self.assertEqual(summary["remote_by_ability"], {})
        frame["fixated"] = False
        self.assertEqual(selection_summary([frame])["counts"]["remote_unbound"], 2)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.replay = root / "game.SC2Replay"
        self.replay.write_bytes(b"fixture")
        self.folder = root / "capture"
        stage(self.folder, self.replay, "Terran", 2, 8, 4, 16)
        self.inputs = plan(self.folder, None, "Terran", 4, 12)

    def test_regroup_move_with_two_live_sites_and_two_finished_sites(self):
        fights = [
            {"starting_tags": [[i], []], "end_loop": end}
            for i, end in enumerate([4, 8, 12, None], 1)
        ]
        result = {"start_loop": 80, "concurrent": {"fights": fights}}
        move = {"ability": 16, "units": [1, 2, 3, 4], "target": 0}
        frames = [
            {"tick": 88, "commands": [move, dict(move, units=[1, 2])]},
            {"tick": 92, "commands": [dict(move, queued=True)]},
        ]
        (shared,) = shared_moves(frames, result)
        (rally,) = shared_moves(frames, result, regroup=True)
        self.assertEqual(shared["sites"], [3, 4])
        self.assertEqual(rally, dict(shared, finished_sites=[1, 2]))

    def test_site_access_and_shared_commands_end_at_concession(self):
        game = {"start": 8, "side": 1}
        fights = [
            {"site": [0, 0], "starting_tags": [[1, 2], [10]], "end_loop": 8},
            {"site": [60, 0], "starting_tags": [[3], [11]]},
        ]
        result = {"start_loop": 8, "concurrent": {"valid": True, "fights": fights}}
        frame = {
            "command_view": [0, 0],
            "camera_after": [60, 0],
            "viewport": [24, 18],
            "fixated": False,
            "commands": [],
        }
        shared = {"ability": 16, "units": [1, 3], "target": 0}
        shot = {"ability": 23, "units": [3], "target": 11}
        frames = [
            dict(frame, tick=4),
            dict(frame, tick=8, commands=[shared]),
            dict(frame, tick=12, fixated=True, command_view=[60, 0], commands=[shot]),
            dict(frame, tick=16, fixated=True, commands=[shared]),
        ]
        a, b = site_attention(frames, game, result)
        self.assertEqual((a["samples"], b["samples"]), (2, 3))
        self.assertNotIn("first_binding", b)
        self.assertIsNone(a["first_proposal"])
        self.assertEqual(a["first_command"], {"loop": 0, "ability": 16, "units": [1]})
        self.assertEqual(b["first_command"], {"loop": 0, "ability": 16, "units": [3]})
        self.assertEqual((a["shared_commands"], b["shared_commands"]), (1, 2))
        frames[0]["commands"] = [shared]
        frames[2]["commands"].extend(
            [dict(shared, queued=True), dict(shared, units=[1, 2])]
        )
        self.assertEqual(
            list(shared_moves(frames, result)),
            [{"tick": 8, "sites": [1, 2], "command": shared}],
        )
        self.assertEqual(
            list(shared_moves(frames, result, regroup=True)),
            [{"tick": 16, "sites": [2], "finished_sites": [1], "command": shared}],
        )
        self.assertIsNone(a["first_fixation"])
        self.assertEqual(b["first_fixation"], 4)
        self.assertEqual(b["first_direct_attack"], 4)
        self.assertEqual((a["longest_gap_samples"], b["longest_gap_samples"]), (2, 1))
        self.assertIsNone(a["field_relabels"])
        with self.assertRaises(ValueError):
            site_attention(frames, dict(game, side=2), result)
        fights[1]["starting_tags"][0].append(1)
        with self.assertRaises(ValueError):
            site_attention(frames, game, result)

    def test_site_selection_and_first_order_can_precede_camera_visit(self):
        game = {"start": 80, "side": 1}
        fight = {"site": [60, 0], "starting_tags": [[1, 2], [10]], "end_loop": 12}
        result = {"start_loop": 80, "concurrent": {"valid": True, "fights": [fight]}}
        move = {"ability": 16, "units": [1, 2], "source": "urgent-retreat"}
        stim = {"ability": 380, "units": [2]}
        frame = {
            "command_view": [0, 0],
            "viewport": [24, 18],
            "fixated": True,
            "commands": [],
            "roster": [{"slot": 4, "members": [[9, 21]]}],
        }
        mixed = [{"slot": 8, "members": [[2, 48], [3, 51]]}]
        actors = [{"tag": 2, "xy": [60, 0], "groups": [8]}]
        frames = [
            dict(frame, tick=76, proposals=[move], commands=[stim]),
            dict(frame, tick=80, proposals=[dict(move, units=[9]), move], roster=mixed),
            dict(frame, tick=84, commands=[stim], roster=mixed, actors=actors),
            dict(frame, tick=88, command_view=[60, 0]),
            dict(frame, tick=92, commands=[stim], roster=mixed),
        ]
        (site,) = site_attention(frames, game, result, all_groups=True)
        self.assertEqual(site["first_proposal"], dict(move, loop=0))
        self.assertEqual(
            site["first_binding"], {"loop": 0, "slots": [{"slot": 8, "units": [2]}]}
        )
        self.assertEqual(site["first_command"], dict(stim, loop=4))
        self.assertEqual(
            site["first_remote_bound_command"], dict(stim, loop=4, shape="whole_type")
        )
        self.assertEqual(site["commands_with_remote_members"], {"whole_type": 1})
        frames[1]["commands"] = [{"ability": 16, "units": [2, 3]}]
        frames[1]["actors"] = actors
        (shared,) = site_attention(frames, game, result)
        self.assertEqual(
            shared["commands_with_remote_members"], {"whole_group": 1, "whole_type": 1}
        )
        self.assertEqual(site["first_fixation"], 8)
        (late,) = site_attention(frames[3:], game, result, all_groups=True)
        self.assertIsNone(late["first_binding"])
        self.assertIsNone(late["first_command"])

    def test_sight_and_fire_use_the_previous_roster_even_after_rebinding(self):
        game = {"start": 80, "side": 1}
        fight = {
            "site": [0, 0],
            "starting_tags": [[1, 2], [10]],
            "ours_first_reset": 12,
            "enemy_first_reset": 8,
        }
        result = {"start_loop": 80, "concurrent": {"valid": True, "fights": [fight]}}
        frame = {
            "command_view": [0, 0],
            "viewport": [24, 18],
            "fixated": True,
            "commands": [],
            "roster": [],
        }
        mixed = [{"slot": 8, "members": [[1, 48], [3, 51]]}]
        frames = [
            dict(frame, tick=80, visible_enemies=[11]),
            dict(frame, tick=84, visible_enemies=[10], roster=mixed),
            dict(frame, tick=88, visible_enemies=[10]),
            dict(frame, tick=92),
        ]
        (site,) = site_attention(frames, game, result, all_groups=True)
        self.assertEqual(
            site["first_enemy_sight"],
            {"loop": 4, "prior_binding": {"loop": 0, "slots": []}},
        )
        self.assertEqual(
            site["first_weapon_reset"],
            {
                "loop": 8,
                "prior_binding": {"loop": 4, "slots": [{"slot": 8, "units": [1]}]},
            },
        )
        (late,) = site_attention(frames[2:], game, result, all_groups=True)
        self.assertIsNone(late["first_enemy_sight"]["prior_binding"])
        self.assertIsNone(late["first_weapon_reset"]["prior_binding"])
        (partial,) = site_attention(frames, game, result)
        self.assertIsNone(partial["first_weapon_reset"]["prior_binding"])

    def test_moving_view_tracks_relabels_only_for_continuing_units(self):
        game = {"start": 8, "side": 1}
        fight = {"site": [0, 0], "starting_tags": [[1, 2, 3], [10]], "end_loop": 24}
        result = {"start_loop": 8, "concurrent": {"valid": True, "fights": [fight]}}

        def sample(tick, name, tags, camera=0):
            return {
                "tick": tick,
                "command_view": [camera, 0],
                "viewport": [24, 18],
                "fixated": True,
                "commands": [],
                "tracks_field_bids": True,
                "bids": {
                    "explicit": [{"region": name, "units": tags, "x": 60, "y": 0}]
                },
            }

        frames = [
            sample(8, "main-army", [1, 2]),
            sample(12, "field-2", [2]),
            sample(16, "main-army", [3]),
            sample(20, "main-army", [3], 60),
            sample(24, "field-2", [2, 3]),
            sample(28, "main-army", [99]),
            sample(32, "main-army", [2, 3]),
        ]
        (row,) = site_attention(frames, game, result)
        self.assertEqual(row["field_request_samples"], 5)
        self.assertEqual(row["field_relabels"], 2)
        self.assertEqual(row["longest_unseen_field_samples"], 2)
        self.assertEqual(row["longest_gap_samples"], 1)

    def test_jump_counts_only_unmatched_direct_attack_proposals(self):
        attack = {
            "source": "tactical-viewport",
            "ability": 23,
            "target": 81,
            "units": [1, 2],
        }
        frame = {
            "focus": "base-build",
            "moved": True,
            "fixated": False,
            "proposals": [attack, dict(attack, target=0), dict(attack, source="macro")],
            "commands": [dict(attack, units=[3]), dict(attack, target=82)],
        }
        matched = dict(frame, commands=[dict(attack, units=[i]) for i in (1, 2)])
        self.assertEqual(
            attack_summary(
                [frame, matched, dict(frame, moved=False), dict(frame, fixated=True)]
            ),
            {
                "direct_attacks": 4,
                "sent_for_any_unit": 1,
                "unsent_during_jump_by_focus": {"base-build": 1},
            },
        )

    def test_responses_follow_each_tag_across_camera_switches(self):
        def raw(t):
            units = [
                SimpleNamespace(
                    tag=tag,
                    owner=1,
                    unit_type=9,
                    pos=SimpleNamespace(x=tag * 30, y=80),
                    health=35,
                    shield=0 if t == 16 else 5,
                    orders=[SimpleNamespace(ability_id=23)] if tag == 2 else [],
                )
                for tag in (1, 2, 3, 4)
                if not (tag == 2 and t == 12 or tag == 3 and t >= 12)
            ]
            event = SimpleNamespace(dead_units=[3] if t == 12 else [])
            return SimpleNamespace(
                observation=SimpleNamespace(
                    raw_data=SimpleNamespace(units=units, event=event)
                )
            )

        def frame(t, x, requested, issued):
            return {
                "tick": t,
                "command_view": [x, 80],
                "viewport": [24, 18],
                "fixated": t != 12,
                "proposals": [
                    {
                        "source": "urgent-retreat",
                        "group": "main-army",
                        "units": requested,
                        "ability": 16,
                    },
                    {
                        "source": "other",
                        "group": "main-army",
                        "units": [1],
                        "ability": 23,
                    },
                ],
                "commands": issued,
            }

        frames = [
            frame(4, 30, [1], []),
            frame(8, 30, [1, 2, 3, 4, 5], [{"units": [1], "ability": 16}]),
            frame(12, 120, [4], []),
            frame(16, 60, [], [{"units": [2], "ability": 23, "queued": False}]),
        ]
        with patch("drill_orders.observation", side_effect=lambda game, t: raw(t)):
            result = response_history({"start": 8, "side": 1}, frames, "urgent-retreat")
        self.assertEqual(
            result["counts"], {"command": 2, "died": 1, "pending": 1, "missing": 1}
        )
        a, b, c, d, _ = result["episodes"]
        self.assertEqual((a["wait_loops"], a["first_in_view"]), (0, 8))
        self.assertEqual(
            (b["first_in_view"], b["wait_loops"], b["first_hp_drop"]), (16, 8, 16)
        )
        self.assertEqual(
            (b["prior_ability"], b["requested_ability"], b["ability"]), (23, 16, 23)
        )
        self.assertEqual((c["status"], c["wait_loops"]), ("died", 4))
        self.assertEqual((d["first"], d["last_request"], d["wait_loops"]), (8, 12, 8))
        self.assertIsNone(d["first_in_view"])

    def test_feedback_uses_a_fresh_directory_and_labels_the_last_recorded_step(self):
        directory = self.folder.parent / "branch"
        args = ["drill_orders", "attention", "snapshot", str(self.folder),
                "--race", "Terran", "--since", "8", "--until", "12",
                "--feedback-dir", str(directory)]
        frames = [dict(tick=t, proposals=[], commands=[], actors=[]) for t in (8, 12)]
        out = io.StringIO()
        with (patch("sys.argv", args), patch("drill_orders.run", return_value=[{"frames": frames}]) as run,
              contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO())):
            main()
            self.assertTrue(directory.is_dir())
            self.assertEqual(json.loads(out.getvalue())[0]["feedback_after"], 8)
            game = run.call_args.args[1]["games"][0]
            self.assertEqual(game["feedback_dir"], str(directory.resolve()))
            self.assertEqual(game["feedback_after"], 8)
            with self.assertRaises(SystemExit):
                main()
            run.assert_called_once()

    def test_feedback_rejects_recorded_outcomes_setup_and_empty_intervals(self):
        for flags in (["--recorded"], ["--sites", "absent"], ["--since", "4"], ["--since", "12"]):
            directory = self.folder.parent / "branch"
            args = ["drill_orders", "attention", "snapshot", str(self.folder),
                    "--race", "Terran", "--since", "8", "--until", "12",
                    "--feedback-dir", str(directory), *flags]
            with (patch("sys.argv", args), patch("drill_orders.run") as run,
                  contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit)):
                main()
            self.assertFalse(directory.exists())
            run.assert_not_called()

    def test_feedback_history_never_reads_a_future_recorded_observation(self):
        with patch.dict(os.environ, PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION="python"):
            try:
                from s2clientprotocol import sc2api_pb2 as sc
            except ImportError:
                self.skipTest("requires the arena replay libraries")

        def packet(tick, side):
            result = sc.Response()
            obs = result.observation.observation
            obs.game_loop = tick
            obs.player_common.player_id = side
            return result.SerializeToString()

        game = self.inputs["games"][0]
        capture = Path(game["path"])
        capture.mkdir()
        branch = self.folder.parent / "branch"
        branch.mkdir()
        game.update(feedback_dir=str(branch), feedback_after=8)
        (capture / "8.pb").write_bytes(packet(8, 2))
        (capture / "12.pb").write_bytes(packet(12, 1))
        self.assertEqual(observation(game, 8).observation.game_loop, 8)
        with self.assertRaises(FileNotFoundError):
            observation(game, 12)
        (branch / "12.pb").write_bytes(packet(12, 2))
        self.assertEqual(observation(game, 12).observation.player_common.player_id, 2)
        for tick, side in ((8, 2), (12, 1)):
            (branch / "12.pb").write_bytes(packet(tick, side))
            with self.assertRaisesRegex(ValueError, "wrong clock or player"):
                observation(game, 12)

    def test_attention_keeps_history_and_requires_continuous_output(self):
        args = [
            "drill_orders",
            "attention",
            "snapshot",
            str(self.folder),
            "--response-source",
            "urgent-retreat",
            "--race",
            "Terran",
            "--since",
            "8",
            "--until",
            "12",
            "--macro",
        ]
        frame = {
            "proposals": [],
            "commands": [],
            "actors": [],
            "command_view": [0, 0],
            "viewport": [24, 18],
        }
        rows = [{"frames": [dict(frame, tick=t) for t in (8, 12)]}]
        out = io.StringIO()
        with (
            patch("sys.argv", args),
            patch("drill_orders.run", return_value=rows) as replay,
            contextlib.redirect_stdout(out),
        ):
            main()
            self.assertEqual(
                json.loads(out.getvalue())[0]["summary"]["direct_attacks"], 0
            )
            self.assertEqual(json.loads(out.getvalue())[0]["responses"]["episodes"], [])
            snapshot, inputs = replay.call_args.args
            self.assertEqual(snapshot, Path("snapshot"))
            self.assertEqual(inputs["games"][0]["ticks"], [4, 8, 12])
            self.assertEqual(inputs["attention_since"], 8)
            self.assertNotIn("field_scheduling", inputs)
            self.assertTrue(inputs["allow_macro"])
            self.assertFalse(inputs["include_setup_deaths"])
            rows[0]["frames"].pop()
            with self.assertRaisesRegex(ValueError, "incomplete attention trace"):
                main()
            args[args.index("8")] = "7"
            with (
                contextlib.redirect_stderr(io.StringIO()),
                self.assertRaises(SystemExit),
            ):
                main()
            self.assertEqual(replay.call_count, 2)

    def test_staging(self):
        (game,) = self.inputs["games"]
        self.assertEqual(game["ticks"], [4, 8, 12])
        self.assertEqual(game["side"], 2)
        name = hashlib.sha256(b"fixture").hexdigest() + "-2"
        self.assertEqual(Path(game["data"]), self.folder / name / "data.pb")
        self.assertEqual((self.folder / (name + ".SC2Replay")).read_bytes(), b"fixture")
        self.assertTrue((self.folder / "observe_workers.py").is_file())
        with self.assertRaises(FileExistsError):
            stage(self.folder, self.replay, "Terran", 2, 8, 4, 16)

    def test_arrivals_stop_at_activity_or_missing_observation(self):
        def unit(tag, x=1, **changes):
            fields = {"tag": tag, "unit_type": 80, "pos": SimpleNamespace(x=x, y=1),
                          "alliance": 1, "build_progress": 1, "orders": [], "weapon_cooldown": 0}
            return SimpleNamespace(**dict(fields, **changes))

        def frame(units, actions=()):
            return SimpleNamespace(actions=actions, observation=SimpleNamespace(
                raw_data=SimpleNamespace(units=units)))

        cast = SimpleNamespace(game_loop=9, action_raw=SimpleNamespace(
            unit_command=SimpleNamespace(unit_tags=[1, 6])))
        frames = [
            frame([unit(1), unit(2), unit(3), unit(4, alliance=4), unit(5, build_progress=.5)]),
            frame([unit(1, x=3), unit(3, weapon_cooldown=1), unit(5), unit(6)]),
            frame([unit(1), unit(2), unit(5), unit(6), unit(7, orders=[23])], [cast]),
        ]
        with patch("drill_orders.observation", side_effect=frames):
            rows = {r["tag"]: r for r in arrivals({"ticks": [4, 8, 12]}, 80)}
        self.assertNotIn(4, rows)
        self.assertEqual(rows[1]["command_loop"], 9)
        self.assertEqual(rows[6]["command_loop"], 9)
        self.assertEqual(rows[1]["wait_loops"], 4)
        self.assertEqual(rows[1]["max_displacement"], 2)
        self.assertEqual(rows[2]["event"], "left_view")
        self.assertEqual(rows[3]["event"], "cooldown")
        self.assertEqual(rows[5]["first_seen"], 8)
        self.assertEqual(rows[5]["event"], "cutoff")
        self.assertEqual(rows[7]["event"], "order")

    def test_ladder_stage_preserves_opening_and_uses_observed_orders(self):
        folder = self.folder.parent / "ladder"
        stage(folder, self.replay, "Protoss", 1, 0, 4, 16,
              ladder_bot="Mothman-PC", opponent="Opponent", cheese_profile="auto")
        game = plan(folder, None, "Protoss", 4, 12)["games"][0]
        self.assertEqual(game["ticks"], [0, 4, 8, 12])
        self.assertEqual(game["ladder"], {
            "bot": "Mothman-PC", "opponent": "Opponent", "profile": "auto",
        })
        self.assertNotIn("proxy_macro", game)
        self.assertNotIn("ladder", self.inputs["games"][0])
        with patch("drill_orders.observation") as observe:
            observe.return_value.actions = []
            self.assertEqual(recorded_window(game, 0)["through"], 4)
            observe.assert_called_once_with(game, 4)

    def test_ladder_requires_matching_race_clock_and_cheese_slot(self):
        folder = self.folder.parent / "ladder"
        for start, bot, profile in [(0, None, None), (4, "Mothman-P", None),
                                    (0, "Mothman-T", None), (0, "Mothman-P", "auto")]:
            with self.assertRaises(ValueError):
                stage(folder, self.replay, "Protoss", 1, start, 4, 16,
                      ladder_bot=bot, cheese_profile=profile)
        stage(folder, self.replay, "Protoss", 1, 0, 4, 16, ladder_bot="Mothman-XC")
        with patch("sys.argv", ["drill_orders", "attention", "snapshot", str(folder),
                                "--race", "Protoss", "--since", "4", "--until", "12"]), \
             contextlib.redirect_stderr(io.StringIO()) as err, self.assertRaises(SystemExit):
            main()
        self.assertIn("ladder replays require --macro", err.getvalue())

    def test_live_capture_includes_loop_zero_and_counts_requests_once(self):
        manifest = self.folder / "contacts.json"
        data = json.loads(manifest.read_text())
        row = data["games"][0]
        row.update(source="duel-proxy", allow_macro=True)
        manifest.write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError, "continuous"):
            plan(self.folder, None, "Terran", 4, 12)
        row["wire_ticks"].insert(0, 0)
        manifest.write_text(json.dumps(data))
        game = plan(self.folder, None, "Terran", 4, 12)["games"][0]
        self.assertEqual(game["ticks"], [0, 4, 8, 12])
        self.assertTrue(game["proxy_macro"])
        d = Path(game["path"])
        d.mkdir()
        cmd = {
            "ability": 23,
            "units": [4, 3],
            "target": 7,
            "x": 0,
            "y": 0,
            "queued": False,
        }
        point = dict(cmd, target=0, x=1.3, y=0.5)
        (d / "sent.json").write_text(
            json.dumps({"8": [dict(cmd, result=2)], "12": [point]})
        )
        frames = [
            {"tick": 4, "commands": [cmd]},
            {"tick": 8, "commands": [dict(cmd, units=[3, 4], x=10, y=12), cmd]},
            {"tick": 12, "commands": [dict(point, x=1.2999999523162842)]},
        ]
        result = compare_recorded(game, frames)
        self.assertEqual(result["different_ticks"], [8])
        self.assertEqual(result["matched"], 2)
        self.assertEqual(result["reconstructed"], 3)
        self.assertEqual(result["recorded"], 2)
        self.assertEqual(result["frames"][0]["commands"][0]["result"], 2)
        (diff,) = compare(
            {"games": [game]}, [[[], [], [cmd], []]], [[[], [], [], []]], recorded=True
        )
        self.assertEqual(
            diff["first"]["recorded"],
            {
                "source": "proxy_requests",
                "through": 8,
                "commands": [dict(cmd, result=2)],
            },
        )

        self.assertEqual(
            diff["request_changes"],
            [{"ability": 23, "change": "removed", "recorded_result": 2, "orders": 1},
             {"ability": 23, "change": "unreproduced", "recorded_result": None, "orders": 1}],
        )

    def test_recorded_changes_keep_only_unambiguous_responses(self):
        game = dict(self.inputs["games"][0], proxy_macro=False)
        d = Path(game["path"])
        d.mkdir(exist_ok=True)
        spell = {"ability": 1036, "units": [3], "target": 0, "x": 4.0, "y": 5.0, "queued": False}
        outside = dict(spell, units=[4])
        masked = dict(spell, result=88)
        ok = dict(outside, result=1)
        (d / "sent.json").write_text(json.dumps({
            "4": [masked], "8": [masked, ok], "12": [masked, dict(spell, result=1)],
        }))
        a = [[[spell], [spell, outside], [spell, spell]]]
        b = [[[], [outside, dict(spell, queued=True)], [spell]]]
        (row,) = compare({"games": [game]}, a, b, recorded=True)
        summary = {(r["change"], r["recorded_result"]): r["orders"]
                   for r in row["request_changes"]}
        self.assertEqual(summary, {("kept", 1): 1, ("removed", 88): 1, ("added", None): 1,
                                   ("kept", None): 1, ("removed", None): 1})

    def test_replay_agreement_does_not_treat_missing_next_observation_as_empty(self):
        game = self.inputs["games"][0]
        result = compare_recorded(game, [{"tick": 12, "commands": []}])
        self.assertEqual(result["missing_ticks"], [12])
        self.assertEqual(result["frames"], [])

    def test_reject_missing_history_and_incorrect_race(self):
        with self.assertRaises(ValueError):
            plan(self.folder, None, "Zerg", 4, 12)
        with self.assertRaises(ValueError):
            plan(self.folder, None, "Terran", 4, 4)
        path = self.folder / "contacts.json"
        data = json.loads(path.read_text())
        data["games"][0]["wire_ticks"].remove(4)
        path.write_text(json.dumps(data))
        with self.assertRaises(ValueError):
            plan(self.folder, None, "Terran", 4, 12)

    def test_first_changed_order_includes_release_but_excludes_setup(self):
        a = [[[1], [2], []]]
        b = [[[], [], [3]]]
        (row,) = compare(self.inputs, a, b)
        self.assertEqual(row["changed"], 2)
        self.assertEqual(row["first"], {"tick": 8, "baseline": [2], "candidate": []})
        self.assertEqual(row["baseline_commands"], 1)
        self.assertEqual(row["candidate_commands"], 1)
        (row,) = compare(self.inputs, a, a)
        self.assertEqual(row["changed"], 0)
        self.assertIsNone(row["first"])

    def test_recorded_orders_use_next_step_and_distinguish_missing_window(self):
        a = [[[], [], []]]
        b = [[[], [1], []]]
        empty = {"through": 12, "commands": []}
        with patch("drill_orders.recorded_window", return_value=empty) as read:
            (row,) = compare(self.inputs, a, b, recorded=True)
            read.assert_called_once_with(self.inputs["games"][0], 8)
            self.assertEqual(row["first"]["recorded"], empty)
        (row,) = compare(self.inputs, a, [[[], [], [1]]], recorded=True)
        self.assertIsNone(row["first"]["recorded"])

    def test_attack_history_distinguishes_replay_orders_from_new_commands(self):
        from types import SimpleNamespace as NS

        squad = [2, 1, 3]
        attack = {"ability": 23, "units": squad, "target": 10, "queued": False}
        shot = dict(attack, source="tactical-viewport")
        move = {"ability": 16, "units": [1], "target": 0, "queued": False}
        frames = [
            {"tick": 8, "proposals": [], "commands": [attack]},
            {
                "tick": 12,
                "proposals": [],
                "commands": [move, dict(move, units=[2], queued=True)],
            },
            {
                "tick": 16,
                "proposals": [shot],
                "commands": [
                    dict(attack, units=[2]),
                    dict(attack, units=[1], queued=True),
                    dict(attack, units=[1], target=11),
                ],
                "moved": False,
                "fixated": True,
            },
        ]
        own = NS(
            owner=2,
            tag=1,
            unit_type=48,
            orders=[NS(ability_id=16)],
            weapon_cooldown=0,
            engaged_target_tag=0,
        )
        firing = NS(
            owner=2,
            tag=2,
            unit_type=32,
            engaged_target_tag=10,
            orders=[NS(ability_id=23, target_unit_tag=10)],
            weapon_cooldown=4,
        )
        enemy = NS(owner=1, tag=3)
        obs = NS(observation=NS(raw_data=NS(units=[own, firing, enemy])))
        with patch("drill_orders.observation", return_value=obs):
            (r,) = attack_history({"side": 2}, frames)
        self.assertEqual(
            (r["prior_attack"], r["moved_since_attack"], r["sent"]), (8, 1, 2)
        )
        self.assertEqual(
            r["shooters"],
            [
                {
                    "tag": 1,
                    "type": 48,
                    "order": 16,
                    "engaged_target": None,
                    "cooldown": 0,
                    "command_sizes": [],
                },
                {
                    "tag": 2,
                    "type": 32,
                    "order": 23,
                    "engaged_target": 10,
                    "cooldown": 4,
                    "command_sizes": [1],
                },
            ],
        )
        self.assertEqual(
            (
                r["observed"],
                r["observed_moving"],
                r["observed_same_attack"],
                r["observed_reloading"],
            ),
            (2, 1, 1, 1),
        )

    def test_recorded_commands_exclude_old_actions_and_camera_moves(self):
        with patch.dict(os.environ, PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION="python"):
            try:
                from s2clientprotocol import sc2api_pb2 as sc
            except ImportError:
                self.skipTest("requires the arena replay libraries")
        game = self.inputs["games"][0]
        response = sc.Response()
        obs = response.observation
        obs.observation.game_loop = 12
        obs.observation.player_common.player_id = 2
        obs.actions.add(game_loop=10).action_raw.camera_move.center_world_space.x = 20
        for tick in (8, 9, 12):
            cmd = obs.actions.add(game_loop=tick).action_raw.unit_command
            cmd.unit_tags.extend([23, 11])
            cmd.ability_id = 16
            cmd.target_world_space_pos.x = 39
        folder = Path(game["path"])
        folder.mkdir(exist_ok=True)
        (folder / "12.pb").write_bytes(response.SerializeToString())
        commands = recorded_window(game, 8)["commands"]
        self.assertEqual([c["loop"] for c in commands], [9, 12])
        self.assertEqual(commands[0]["units"], [11, 23])
        self.assertEqual(commands[0]["x"], 39)
        with self.assertRaises(ValueError):
            recorded_window(dict(game, side=1), 8)

    def test_setup_deaths_are_opt_in_and_scoped_to_requested_builds(self):
        def orders(repo, inputs):
            self.assertEqual(inputs["allow_macro"], mode == "baseline")
            include = inputs["include_setup_deaths"]
            return [[[int(include)]] * 3]

        argv = [
            "drill_orders",
            "compare",
            "old",
            "new",
            str(self.folder),
            "--race",
            "Terran",
            "--until",
            "12",
        ]
        for mode in ("neither", "baseline", "both"):
            args = [] if mode == "neither" else ["--include-setup-deaths", mode]
            if mode == "baseline":
                args.append("--macro")
            out = io.StringIO()
            with (
                patch("sys.argv", argv + args),
                patch("drill_orders.run", orders),
                contextlib.redirect_stdout(out),
            ):
                main()
            (row,) = json.loads(out.getvalue())
            self.assertEqual(row["include_setup_deaths"], mode)
            self.assertEqual(row["allow_macro"], mode == "baseline")
            if mode == "baseline":
                self.assertEqual(
                    row["first"], {"tick": 8, "baseline": [1], "candidate": [0]}
                )
            else:
                self.assertIsNone(row["first"])

    def test_missing_output_is_an_error(self):
        with self.assertRaises(ValueError):
            compare(self.inputs, [[[], [], []]], [[[]]])
        with self.assertRaises(ValueError):
            compare(self.inputs, [], [])


if __name__ == "__main__":
    unittest.main()
