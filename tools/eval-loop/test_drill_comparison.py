import unittest
from collections import Counter
from types import SimpleNamespace as Obj

from drill_comparison import (
    compare,
    contacts,
    perspective,
    prior_match,
    prior_pairs,
    roster,
)
from mix_drills import arena_module
from siege_drills import first_change, lines, transitions
from spell_drills import check_spawn, probes


class DrillComparisonTests(unittest.TestCase):
    def setUp(self):
        self.game = {
            "year": 2025,
            "patch": "5.0.14",
            "build": 93333,
            "names": ["one", "two"],
            "map": "test",
            "bases": {"1": ["T", 1, 1], "2": ["Z", 90, 90]},
            "positions": [
                [240, 1, "Reaper", 42, 40, 10],
                [240, 2, "Zergling", 45, 42, 11],
                [240, 1, "Reaper", 80, 32, 12],
                [240, 2, "Zergling", 81, 32, 13],
            ],
            "kills": [
                [262, 2, "Zergling", 44, 40, "Reaper", False],
                [265, 2, "Zergling", 46, 40, "Reaper", False],
                [260, 1, "Reaper", 80, 30, "Zergling", False],
            ],
            "upgrades": [[242, 2, "zerglingmovementspeed"], [200, 1, "Stimpack"]],
            "buildings": [],
        }
        self.index = {
            "build": 93333,
            "events": [[250, 1, "KD8Charge", "KD8Charge", 45, 41]],
        }
        self.row = {
            "p1_units": [["reaper", 1, 0, 0]],
            "p2_units": [["zergling", 1, 0, 0]],
            "expected_abilities": [2588],
            "p2_upgrades": ["MetabolicBoost"],
        }

    def scenes(self, side=1):
        return [perspective(s, side) for s in contacts("pro1", self.game, self.index)]

    def test_recover_setup_before_a_loss_rounding_to_the_next_sample(self):
        event = {
            "kind": "target",
            "side": 1,
            "source": "Reaper",
            "target": "Zergling",
            "loop": 462,
            "tags": [(10 << 18) | 1, (11 << 18) | 2],
            "before": [[[240, 42, 40]], [[240, 45, 42]]],
        }
        counts = Counter()
        pairs = [event, dict(event, loop=464), dict(event, loop=470, kind="kill")]
        (setup,) = prior_pairs("g", self.game, pairs, counts)
        self.assertEqual(counts["confirmed"], 3)
        change = dict(event, kind="near", loop=480, range=[240, 3.61, 2])
        unchanged = dict(change, range=[240, 3.61, 3.61])
        self.assertEqual(
            len(
                list(prior_pairs("g", self.game, [event, change, unchanged], Counter()))
            ),
            2,
        )
        self.assertEqual(setup["loop"], 240)
        self.assertEqual(setup["armies"], [{"reaper": 1}, {"zergling": 1}])
        self.assertEqual(setup["upgrades"], [["Stimpack"], []])
        self.assertNotIn("worker_losses", setup)
        candidate = {("reaper", "zergling"): [perspective(setup, 1)]}
        result = prior_match(self.row, candidate)
        self.assertEqual(result["missing_upgrades"], ["p2 MetabolicBoost"])
        self.assertEqual(result["frames"], 1)
        self.assertIsNone(prior_match(dict(self.row, use_main_base=True), candidate))
        for invalid in (
            dict(event, loop=240),
            dict(event, loop=481),
            dict(event, source="Marine"),
            dict(event, kind="product"),
            dict(event, before=[[[239, 42, 40]], [[240, 45, 42]]]),
            dict(event, before=[[[240, 41, 40]], [[240, 45, 42]]]),
        ):
            with self.subTest(invalid=invalid):
                self.assertFalse(
                    list(prior_pairs("g", self.game, [invalid], Counter()))
                )

    def test_parallel_and_research(self):
        scenes = self.scenes()
        self.assertEqual([s["parallel"] for s in scenes], [2, 2])
        self.assertEqual(scenes[1]["effects"], [])
        covered = set()
        match = compare(self.row, scenes, covered)
        self.assertEqual(
            (match["close_sites"], match["close_games"], len(covered)), (2, 1, 2)
        )
        self.assertEqual(match["effects"]["KD8Charge"]["observed"], 1)
        self.assertEqual(match["upgrades_supported"], 0)
        self.assertEqual(match["missing_upgrades"], ["p2 MetabolicBoost"])
        self.assertEqual(self.scenes(2)[0]["enemy"], {"reaper": 1})

    def test_effect_attribution_and_build(self):
        self.index["events"] = [
            [250, 2, "KD8Charge", "KD8Charge", 45, 41],
            [250, 0, "ForceField", "ForceField", 45, 41],
        ]
        self.row["expected_abilities"].append(1526)
        fx = compare(self.row, self.scenes(), set())["effects"]
        self.assertEqual(fx["KD8Charge"]["observed"], 0)
        self.assertEqual(fx["ForceField"]["neutral"], 1)
        self.assertEqual(fx["ForceField"]["observed"], 0)
        self.index["build"] = 10
        with self.assertRaises(ValueError):
            self.scenes()

    def test_missing_caster_rejects_high_overlap(self):
        self.row["p1_units"].append(["raven", 1, 0, 0])
        match = compare(self.row, self.scenes(), set())
        self.assertEqual(match["overlap_sites"], 2)
        self.assertEqual(match["close_sites"], 0)
        self.assertEqual(match["missing_our"], ["raven"])

    def test_raid_needs_worker_evidence(self):
        self.row.update(scoring_mode="worker-runby")
        self.row["p2_units"].append(["drone", 16, 0, 0])
        self.game["buildings"] = [[0, 2, "Hatchery", 45, 40, 0, None, 200]]
        self.assertEqual(compare(self.row, self.scenes(), set())["close_sites"], 0)
        self.game["kills"].append([255, 2, "Drone", 43, 41, "Reaper", False])
        result = compare(self.row, self.scenes(), set())
        self.assertEqual(result["close_sites"], 1)
        self.assertEqual(result["worker_loss_sites"], 1)

    def test_loaded_transport(self):
        row = {
            "p1_units": [],
            "p1_loaded_transports": [
                {"transport": "medivac", "cargo": [["widow-mine", 2]]}
            ],
        }
        self.assertEqual(roster(row, "p1"), {"medivac": 1, "widowmine": 2})

    def drills(self):
        return list(
            probes(
                self.game,
                "pro1",
                self.index,
                {"reaper": "reaper", "zergling": "zergling"},
                {"Stim": ("Terran",)},
            )
        )

    def test_spell_drill_is_before_effect_with_both_armies(self):
        (row,) = self.drills()
        self.assertEqual(row["p1_units"], [["reaper", 1, -2, 0]])
        self.assertEqual(row["p2_units"], [["zergling", 1, 1, 2]])
        self.assertEqual(row["p1_upgrades"], ["Stim"])
        self.assertEqual(row["expected_abilities"], [2588])
        self.index["events"][0][0] = 239
        self.assertFalse(self.drills())
        self.index["events"][0][0] = 250
        self.game["positions"].append([240, 2, "Queen", 47, 41, 31])
        self.assertFalse(self.drills())

    def test_trades_catch_missing_support_and_exclude_past_and_distant_kills(self):
        self.game["kills"].extend(
            [
                [232, 1, "Reaper", 43, 40, "Queen", False],
                [350, 2, "Roach", 43, 40, "SiegeTank", False],
                [360, 2, "Mutalisk", 43, 40, "Marine", False],
            ]
        )
        scene = self.scenes()[0]
        self.assertEqual(scene["after"]["absent"], [["SiegeTank"], ["Roach"]])
        self.assertEqual(scene["after"]["losses"], [{}, {"Zergling": 2, "Roach": 1}])
        self.assertEqual(
            compare(self.row, self.scenes(), set())["without_missing_actors"], 1
        )

    def test_mixed_siege_line_preserves_holds_and_only_local_changes(self):
        self.game["positions"][0][2] = "SiegeTankSieged"
        self.game["positions"].append([240, 1, "SiegeTank", 45, 41, 91])
        self.game["born"] = [[243, 1, "SiegeTank", None, None, 12]]
        names = {
            "siegetank": "siege-tank",
            "siegetanksieged": "siege-tank-sieged",
            "zergling": "zergling",
        }

        def example():
            (row,) = lines(self.game, "pro01234", names, {})
            return row

        hold = example()
        self.assertEqual(hold["reference"]["changes"], [])
        self.assertNotIn("expected_abilities", hold)
        self.game["born"].append([254, 1, "SiegeTankSieged", None, None, 91])
        self.assertEqual(example()["reference"]["changes"], [[14, 91, "deploy"]])
        self.assertEqual(example()["p1_units"], hold["p1_units"])
        self.game["positions"].append([240, 1, "Raven", 44, 40, 92])
        self.assertFalse(list(lines(self.game, "pro01234", names, {})))

    def test_siege_events_exclude_recycled_indices_and_late_changes(self):
        events = [
            [241, 1, "LurkerMPBurrowed", None, None, 1],
            [245, 1, "LurkerMP", 42, 40, 1],
            [246, 1, "LurkerMPBurrowed", None, None, 1],
            [247, 2, "LurkerMP", None, None, 2],
            [248, 1, "LurkerMP", None, None, 2],
            [250, 1, "LurkerMP", None, None, 3],
        ]
        initial = {1: "LurkerMP", 2: "LurkerMPBurrowed", 3: "LurkerMPBurrowed"}
        self.assertEqual(
            transitions({"born": events}, 240, 1, initial, "LurkerMP", 10),
            [[1, 1, "deploy"]],
        )

    def test_player_contact_ignores_setup_fog_and_unrelated_targets(self):
        observe = arena_module().observe_drill_contact
        state = {
            "phase": "setup",
            "p1_start_cnt": 2,
            "fight_start_loop": 100,
            "contact_types": {73: "zealot"},
        }

        def step(tick, *units):
            observe(state, Obj(game_loop=tick, raw_data=Obj(units=units)))

        def enemy(**kw):
            return Obj(
                **(
                    {
                        "unit_type": 73,
                        "display_type": 1,
                        "alliance": 4,
                        "is_blip": False,
                        "cloak": 3,
                    }
                    | kw
                )
            )

        step(96, enemy())
        self.assertNotIn("player_contact", state)
        state["phase"] = "fighting"
        step(
            100,
            enemy(display_type=2),
            enemy(is_blip=True),
            enemy(cloak=1),
            enemy(alliance=1),
            enemy(unit_type=59),
        )
        seen = state["player_contact"]
        self.assertEqual(first_change([], [], seen, {"zealot": 1}), "no contact")
        step(104, enemy(), enemy())
        step(108, enemy())
        self.assertEqual(seen, {"opening": {}, "first": 4, "peak": 2})
        self.assertEqual(first_change([], [], seen, {"zealot": 1}), "delayed contact")
        del state["player_contact"]
        step(100, enemy())
        a, b = [[3, 42, "deploy"]], [[8, 61, "deploy"]]
        self.assertEqual(first_change(a, b, None, {"zealot": 1}), "unknown vision")
        self.assertEqual(
            first_change(a, b, state["player_contact"], {"zealot": 1}), "same"
        )
        self.assertEqual(
            first_change(a, b, state["player_contact"], {"zealot": 2}),
            "partial contact",
        )
        self.assertEqual(
            first_change(
                a, b + [[8, 62, "mobilize"]], state["player_contact"], {"zealot": 1}
            ),
            "different",
        )

    def test_spawn_validation(self):
        groups = [Counter(reaper=1), Counter(zergling=1)]
        self.assertEqual(check_spawn({"id": "x", **self.row}, {80: groups}), 80)
        for sample in ({80: groups, 90: groups}, {80: groups[::-1]}):
            with self.assertRaises(ValueError):
                check_spawn({"id": "x", **self.row}, sample)
