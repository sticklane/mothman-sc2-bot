import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from guard_focus import attacks, compare, replay_orders, starting_roster


class GuardFocusTest(unittest.TestCase):
    def test_casualty_before_snapshot(self):
        row = {
            "fight_snapshots": {"start": {"p1": [{"tag": 1}], "loop": 108}},
            "start_loop": 104,
            "p1_start_cnt": 2,
            "p1_start_types": {"stalker": 2},
        }
        names = {74: "Stalker", 59: "Nexus"}
        actors = [
            SimpleNamespace(tag=i, unit_type=kind, alliance=side)
            for i, kind, side in [(1, 74, 1), (2, 74, 1), (3, 74, 4), (4, 59, 1)]
        ]
        self.assertEqual(starting_roster(row, actors, names), {1, 2})
        actors.append(SimpleNamespace(tag=5, unit_type=74, alliance=1))
        with self.assertRaisesRegex(ValueError, "missing starting"):
            starting_roster(row, actors, names)
        row["p1_start_tags"] = [1, 2]
        self.assertEqual(starting_roster(row, actors, names), {1, 2})

    def test_actor_target_tick(self):
        commands = [
            (10, 23, 1, [1, 2, 3], 9),
            (10, 3674, 1, [1], 9),
            (11, 23, 1, [1], [2, 3]),
            (11, 23, 1, [2], 9),
            (12, 23, 2, [2], 9),
            (12, 16, 1, [1], 9),
        ]
        self.assertEqual(
            attacks(commands, {1, 2}), {(10, 1, 9), (10, 2, 9), (11, 2, 9)}
        )

    def test_first_changed_assignment(self):
        actor = SimpleNamespace(
            unit_type=105,
            weapon_cooldown=4,
            orders=[SimpleNamespace(target_unit_tag=9)],
        )
        frames = {10: {1: actor}, 11: {1: actor}}
        actual = {(10, 1, 9)}
        result = compare(frames, actual, actual | {(11, 1, 9)}, {(10, 1, 8)})
        self.assertEqual(
            [result[k] for k in ("reproduced", "unrecorded", "removed", "added")],
            [1, 1, 2, 1],
        )
        self.assertEqual(
            [(r["target"], r["added"], r["recorded"]) for r in result["first_change"]],
            [(8, True, False), (9, False, True)],
        )
        self.assertFalse(compare(frames, actual, actual, actual)["first_change"])

    @patch("guard_focus.subprocess.run")
    def test_frame_and_tag_alignment(self, run):
        def play(stdout):
            run.return_value.stdout = stdout
            return replay_orders(Path("guards"), Path("wire"), {8: {1: None}})

        self.assertEqual(play('[{"units":[1],"ability":23,"target":2}]'), {(8, 1, 2)})
        for text in ("", "[]\n[]", '[{"units":[2],"ability":23,"target":1}]'):
            with self.assertRaises(ValueError):
                play(text)


class TransitionTest(unittest.TestCase):
    def actor(self, cooldown=0, target=7, kind=48):
        order = SimpleNamespace(
            ability_id=23,
            target_unit_tag=target,
            HasField=lambda field: field == "target_world_space_pos",
        )
        return SimpleNamespace(unit_type=kind, weapon_cooldown=cooldown, orders=[order])

    def test_recorded_changes_separate_reissues_and_interruptions(self):
        from guard_focus import transitions

        frames = {
            t: {1: self.actor(3 if t == 4 else 9), 2: self.actor(0, 0)}
            for t in (4, 8, 12, 16)
        }
        frames[4][1].orders.append(self.actor(target=0).orders[0])
        before = {(4, 1, 7), (4, 2, 9)}
        rows = transitions(
            frames, before | {(4, 3, 10)}, before | {(4, 4, 11)}, {(4, 1, 7)}, 4
        )
        self.assertEqual(len(rows), 2)
        same, removed = rows
        self.assertEqual(
            (same["prior"], same["reloading"], same["queued"], same["evidence"]),
            ("same target", True, True, "cooldown rose"),
        )
        self.assertEqual(
            (removed["prior"], removed["removed"], removed["evidence"]),
            ("attack move", True, "no reset"),
        )

    def test_incomplete_observation_cannot_imply_missed_shot(self):
        from guard_focus import follow

        frames = {0: {1: self.actor()}, 8: {1: self.actor(9)}}
        self.assertEqual(follow(frames, (0, 1, 8), 4)["evidence"], "incomplete")
        frames[4] = {1: self.actor(12, kind=105)}
        self.assertEqual(follow(frames, (0, 1, 8), 4)["evidence"], "incomplete")
        frames[4] = {1: self.actor()}
        result = follow(frames, (0, 1, 8), 4)
        self.assertEqual((result["prior"], result["after_loops"]), ("switch target", 8))

    def test_queued_move_can_advance_change_or_disappear(self):
        from guard_focus import queued_move

        actor = self.actor()
        move = SimpleNamespace(
            ability_id=16, HasField=lambda field: True, target_world_space_pos=(1, 2)
        )
        actor.orders.append(move)
        self.assertEqual(queued_move(actor, None), "incomplete")
        self.assertEqual(queued_move(actor, actor), "queued")
        following = self.actor()
        self.assertEqual(queued_move(actor, following), "absent")
        following.orders = [move]
        self.assertEqual(queued_move(actor, following), "active")
        following.orders = [
            SimpleNamespace(
                ability_id=16,
                HasField=lambda field: True,
                target_world_space_pos=(9, 2),
            )
        ]
        self.assertEqual(queued_move(actor, following), "absent")


class MoveHistoryTest(unittest.TestCase):
    def test_latest_accepted_chain_before_observation(self):
        from guard_focus import move_history, move_source

        point = SimpleNamespace(x=1.123, y=2.681)
        commands = [
            (4, 16, 1, [1, 2], [1.12, 2.68], False),
            (8, 23, 1, [2, 3], 9, False),
            (8, 16, 1, [3], [1.12, 2.68], True),
            (8, 16, 1, [3], [5, 8], True),
            (8, 16, 1, [4], [1.12, 2.68]),
            (12, 23, 2, [1], 9, False),
            (16, 23, 1, [1], 9, False),
        ]
        history = move_history(commands)
        self.assertEqual(move_source(history[1], 16, point), "primary")
        self.assertEqual(move_source(history[1], 20, point), "no match")
        self.assertEqual(move_source(history[2], 16, point), "no match")
        self.assertEqual(move_source(history[3], 16, point), "append")
        self.assertEqual(move_source(history[4], 16, point), "unknown")

    def test_report_actual_motion_when_trial_withholds_attack(self):
        from guard_focus import move_events

        point = SimpleNamespace(x=2, y=0)
        move = SimpleNamespace(
            ability_id=16, target_world_space_pos=point, HasField=lambda f: True
        )
        attack = SimpleNamespace(ability_id=23, target_unit_tag=9)
        frames = {
            t: {
                1: SimpleNamespace(
                    unit_type=48,
                    weapon_cooldown=10 if t else 0,
                    orders=[attack, move] if t == 0 else [move],
                    pos=SimpleNamespace(x=t / 12, y=0),
                    radius=0.5,
                    health=45 - t,
                    shield=0,
                )
            }
            for t in (0, 4, 8, 12)
        }
        base = {(0, 1, 9)}
        (event,) = move_events(frames, [], base, set(), 4)
        self.assertEqual(
            (event["dispatch"], event["move_source"], event["next_move"]),
            ("none", "no match", "active"),
        )
        self.assertFalse(event["within_diameter"])
        self.assertEqual(
            (event["displacement"], event["progress"], event["health_change"]),
            (1, 1, -12),
        )
        self.assertEqual(move_events(frames, [], base, base, 4), [])
        self.assertEqual(move_events(frames, [], {(0, 1, 8)}, set(), 4), [])
        del frames[8]
        (event,) = move_events(frames, [(0, 23, 1, [1], 9, False)], base, set(), 4)
        self.assertEqual(event["dispatch"], "reissued")
        self.assertNotIn("displacement", event)
        (event,) = move_events(frames, [(0, 23, 1, [1], 9, True)], base, set(), 4)
        self.assertEqual(event["dispatch"], "other")


class ReloadTest(unittest.TestCase):
    def test_observe_actual_reset_after_first_changed_move(self):
        from guard_focus import reload_events

        def frame(t):
            return {
                1: SimpleNamespace(
                    unit_type=48,
                    weapon_cooldown=max(7 - t, 0) if t < 12 else 9,
                    pos=SimpleNamespace(x=t / 4, y=0),
                    health=45 - t,
                    shield=0,
                )
            }

        frames = {t: frame(t) for t in range(0, 24, 4)}
        moves = {(0, 1, (4, 0)), (4, 1, (3, 0))}
        (event,) = reload_events(
            frames, [(0, 16, 1, [1], [4, 0], False)], set(), moves, 4
        )
        self.assertTrue(event["accepted"])
        self.assertEqual((event["ready_after"], event["reset_after"]), (8, 12))
        self.assertEqual((event["displacement"], event["health_change"]), (2, -8))
        self.assertEqual(reload_events(frames, [], moves, moves, 4), [])
        frames[12][1].weapon_cooldown = 0
        frames[16][1].weapon_cooldown = 0
        frames[20][1].weapon_cooldown = 0
        (event,) = reload_events(frames, [], set(), moves, 4)
        self.assertEqual(event["evidence"], "no reset")
        self.assertFalse(event["accepted"])
        del frames[4]
        (event,) = reload_events(frames, [], set(), {(0, 1, (4, 0))}, 4)
        self.assertEqual(event["evidence"], "incomplete")
        self.assertNotIn("displacement", event)

    @patch("guard_focus.subprocess.run")
    def test_changed_movement_and_queue_without_changed_attacks(self, run):
        from guard_focus import proposal_changes, replay_actions

        run.return_value.stdout = (
            '[{"units":[1],"ability":16,"x":1,"y":3,"queued":false}]'
        )
        proposals = {}
        attacks, moves = replay_actions(
            Path("guards"), Path("wire"), {0: {1: None}}, proposals=proposals
        )
        self.assertFalse(attacks)
        self.assertEqual(moves, {(0, 1, (1, 3))})
        self.assertEqual(proposal_changes(proposals, proposals)["changed_frames"], 0)
        queued = {0: [{**proposals[0][0], "queued": True}]}
        self.assertEqual(
            proposal_changes(proposals, queued), {"changed_frames": 1, "first_loop": 0}
        )
        with self.assertRaises(ValueError):
            proposal_changes(proposals, {})
