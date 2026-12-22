import json
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace

from drill_gallery import arena
from drill_league import fixtures
from league_report import comparable, economy_pair, shared_orders, verdict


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
            meta["entrypoint"] = "../roster.json"
            (bots / "roster.json").write_text(json.dumps([meta]))
            with self.assertRaises(ValueError):
                self.arena.challenger_mount(directory, "demo", "Zerg")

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
