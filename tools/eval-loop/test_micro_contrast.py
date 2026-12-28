"""Only matched, accepted first decisions may receive drill credit."""

import unittest

from micro_contrast import families, line_preferences, reciprocal
from micro_sparring import priorities
from micro_transfer import line_rewards


def request(mode, tags=("1", "2"), **kwargs):
    order = {"ability_id": 16 if mode == "move" else 23, "unit_tags": list(tags)}
    if mode == "target":
        order["target_unit_tag"] = "41"
    else:
        order["target_world_space_pos"] = {"x": 5, "y": 3}
    return {"action": {"actions": [{"action_raw": {"unit_command": order | kwargs}}]}}


def report(sha, a, b, tick=380):
    diff = {"tick": tick, "recorded": request(a), "alternate": request(b)}
    return {"sha": sha, "start": 380, "runs": [{}, {"first_difference": diff}]}


def sample(sha, label, tag=1, tick=380):
    return [sha, "drill", "TvZ", tick, tag, "event", 48, 105, 0, [], label, 0.5, "main"]


class SwitchTest(unittest.TestCase):
    def setUp(self):
        self.a = report("a", "target", "attack")
        self.b = report("b", "attack", "target")
        self.rows = [[sample("a", 0)], [sample("b", 1)]]

    def test_only_affected_accepted_recipients_at_the_right_tick(self):
        extra = [
            sample("a", 0, 3),
            sample("a", 0, 1, 384),
            sample("a", 1, 2),
            sample("c", 0, 2),
        ]
        note = {}
        x, y = reciprocal([self.a, self.b], [self.rows[0] + extra, self.rows[1]], note)
        self.assertEqual([x, y], self.rows)
        self.assertEqual(
            note["switches"],
            [
                {
                    "actor": 48,
                    "nearest": 105,
                    "front": "main",
                    "offset": 0,
                    "left": "target",
                    "right": "attack",
                }
            ],
        )

    def test_other_battles_cannot_substitute(self):
        for index, value in ((6, 51), (7, 9), (12, "natural")):
            alt = sample("b", 1)
            alt[index] = value
            self.assertEqual(
                reciprocal([self.a, self.b], [self.rows[0], [alt]], {}), ([], [])
            )
        other = report("b", "attack", "target", 384)
        self.assertEqual(
            reciprocal([self.a, other], [self.rows[0], [sample("b", 1, tick=384)]], {}),
            ([], []),
        )

    def test_both_directions_required(self):
        for alt in (
            report("b", "attack", "move"),
            report("b", "attack", "target", 376),
            report("b", "attack", "attack"),
            report("b", "target", "attack"),
        ):
            self.assertEqual(reciprocal([self.a, alt], self.rows, {}), ([], []))
        self.b["runs"][1]["first_difference"] = None
        self.assertEqual(reciprocal([self.a, self.b], self.rows, {}), ([], []))

    def test_move_uses_observed_direction(self):
        r = [report("a", "move", "attack"), report("b", "attack", "move")]
        rows = [[sample("a", 3), sample("a", 4, 2)], self.rows[1]]
        self.assertEqual(reciprocal(r, rows, {}), tuple(rows))

    def test_queued_missing_or_ambiguous_do_not_count(self):
        self.assertFalse(families(request("attack", queue_command=True)))
        self.assertFalse(families({"step": {"count": 4}}))
        x = request("target")
        x["action"]["actions"] += request("attack", ("2",))["action"]["actions"]
        self.assertEqual(families(x), {1: "target"})


class LocalRewardTests(unittest.TestCase):
    def setUp(self):
        self.run = {
            "two_base_setup": {"main": {"xy": [5, 3]}, "natural": {"xy": [30, 8]}},
            "two_base": {
                site: {
                    "workers_lost": 0,
                    "local_deposits": {"loads": 5},
                    "transfer_deposits": {"loads": 0},
                }
                for site in ("main", "natural")
            },
            "minerals_gathered": 50,
        }
        self.rows = [[sample("a", 0)], [sample("b", 1)]]

    def test_other_front_cannot_reward_an_unchanged_local_result(self):
        clean = line_rewards(self.run, [])
        other = line_rewards(self.run, [[390, 2, "Marine", 31, 9, "Zealot", False]])
        note = {}
        self.assertEqual(other["natural"]["score"], 75)
        self.assertFalse(
            list(
                line_preferences(
                    self.rows, [{"line_rewards": clean}, {"line_rewards": other}], note
                )
            )
        )
        self.assertEqual(note["skip"], "line_tie")

    def combat(self, left, right, end=1340):
        note = {}
        outcomes = [{"line_rewards": arm, "end_loop": end} for arm in (left, right)]
        return list(line_preferences(self.rows, outcomes, note, combat=True)), note

    def test_combat_credits_earlier_kill_on_the_affected_front(self):
        remote = [381, 2, "Roach", 31, 9, "Marine", False]
        late = [492, 2, "Marine", 6, 3, "Zealot", False]
        early = [436, *late[1:]]
        a = line_rewards(self.run, [late, remote])
        b = line_rewards(self.run, [early])
        votes, note = self.combat(a, b)
        self.assertEqual(note["credited_fronts"], ["main"])
        self.assertEqual(votes[0][2], 12.5)
        self.assertEqual(note["line_rewards"][1]["main"]["at_10s"], 50)
        self.assertEqual(
            self.combat(a, b, end=603)[1]["excluded_fronts"]["main"], "short_window"
        )

    def test_combat_does_not_reward_mining_workers_buildings_or_prior_kills(self):
        clean = line_rewards(self.run, [])
        for row in (
            [380, 2, "Marine", 6, 3, "Zealot", False],
            [480, 2, "SCV", 6, 3, "Zealot", False],
            [480, 2, "Pylon", 6, 3, "Zealot", True],
            [605, 2, "Marine", 6, 3, "Zealot", False],
        ):
            better = line_rewards(self.run, [row])
            better["main"]["score"] += 100
            self.assertFalse(self.combat(clean, better)[0])

    def test_combat_vetoes_a_reversal_or_local_economic_collapse(self):
        clean = line_rewards(self.run, [])
        first = [420, 2, "Marine", 6, 3, "Zealot", False]
        for loop in (600, 900):
            swing = [loop, 1, "Zealot", 6, 3, "Marine", False]
            better = line_rewards(self.run, [first, swing])
            better["main"]["score"] += 100
            self.assertEqual(
                self.combat(clean, better)[1]["excluded_fronts"]["main"], "reversal"
            )
        better = line_rewards(self.run, [first])
        better["main"]["score"] -= 100
        self.assertFalse(self.combat(clean, better)[0])

    def test_opposite_front_rewards_survive_a_global_tie(self):
        for group in self.rows:
            group.append(group[0][:-1] + ["natural"])
        a = line_rewards(self.run, [[390, 2, "Marine", 6, 3, "Zealot", False]])
        b = line_rewards(self.run, [[390, 2, "Marine", 31, 9, "Zealot", False]])
        examples = list(
            line_preferences(self.rows, [{"line_rewards": a}, {"line_rewards": b}], {})
        )
        self.assertEqual(
            [(x[0][12], y[0][12], reward) for x, y, reward in examples],
            [("main", "main", -50), ("natural", "natural", 50)],
        )

    def test_ambiguous_income_or_unmatched_worker_death_excluded(self):
        self.assertIsNone(
            line_rewards(self.run, [[390, 1, "Probe", 6, 3, "Zealot", False]])
        )
        self.assertIsNone(line_rewards(self.run | {"minerals_gathered": 55}, []))
        self.run["two_base"]["main"]["transfer_deposits"]["loads"] = 1
        self.assertIsNone(line_rewards(self.run, []))

    def test_sites_must_be_distinct(self):
        self.run["two_base_setup"]["natural"]["xy"] = [5, 3]
        self.assertIsNone(line_rewards(self.run, []))

    def test_practice_priority_uses_the_affected_line(self):
        case = {
            "id": "x",
            "origin_match_id": "abc",
            "our_race": "Terran",
            "enemy_race": "Zerg",
            "p1_units": [["marine", 2]],
            "p2_units": [],
            "p1_natural_units": [],
            "p2_natural_units": [["zergling", 3]],
        }
        pair = {
            "case": "x",
            "origin": "abc",
            "scores": [120, 200],
            "credited_fronts": ["main", "natural"],
            "line_rewards": [
                {"main": {"score": 20}, "natural": {"score": 100}},
                {"main": {"score": 130}, "natural": {"score": 70}},
            ],
        }
        _, goals = priorities(
            [({"scenarios": [case]}, {"pairs": [pair]})], {"abc": "train"}
        )
        self.assertEqual(goals["TvZ"], (30, "x", {(3, "zergling")}, "natural"))
