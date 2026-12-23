import unittest

from reload_drill import by_location, cycles, scenario


def command(ability, *tags, code=1, source=2):
    return {"ability": ability, "tags": tags, "code": code, "source": source}


def sample(tick, cooldown, *commands):
    return {
        "tick": tick,
        "units": [
            [1, False, 48, 3, 4, 45, cooldown],
            [2, True, 48, 5, 6, 45, cooldown],
            [3, False, 45, 7, 8, 45, cooldown],
            [4, False, 48, 9, 10, 45, cooldown],
        ],
        "commands": commands,
    }


class ReloadDrillTest(unittest.TestCase):
    def test_mirror_includes_the_raid_at_the_mining_base(self):
        left = scenario("roadraid-nw")
        right = scenario("roadraid-se")
        self.assertEqual(left["front"][:-1], scenario("road-nw")["front"])
        self.assertEqual(len(left["front"]), 10)
        self.assertEqual(left["front"][-1]["tick"], 96)
        for a, b in zip(left["front"], right["front"], strict=True):
            self.assertEqual(a, b | {"dx": -b["dx"], "dy": -b["dy"]})

    def test_delaying_the_fight_preserves_the_raid_offset(self):
        a = scenario("roadraid-nw", start=896)
        self.assertEqual(a["front"][0]["tick"], 896)
        self.assertEqual(a["front"][-1]["tick"], 952)

    def test_deaths_stay_with_their_fight_on_either_side(self):
        for side in ("nw", "se"):
            spec = scenario("roadraid-" + side)
            rows = [
                (116, 2, "SCV", *spec["home"], "Zealot", False),
                (120, 1, "Zealot", 82, 87, "Marine", False),
            ]
            parts = by_location(rows, spec, 2)
            self.assertEqual(parts["home"]["own"]["worker_losses"], 1)
            self.assertFalse(parts["home"]["enemy"]["losses"])
            self.assertEqual(parts["front"]["enemy"]["losses"], {"Zealot": 1})
            self.assertFalse(parts["front"]["own"]["losses"])

    def test_group_orders_count_only_successful_moves_by_friendly_reloaders(self):
        result = cycles(
            [
                sample(44, 0, command(23, 1), command(16, 1)),
                sample(48, 12, command(16, 1, 2, 3, 4)),
                sample(52, 8, command(16, 1, code=3), command(16, 1, source=1)),
                sample(56, 4),
                sample(60, 11),
            ],
            48,
            {1},
        )
        self.assertEqual(
            result,
            {
                "cooldown_rises": 2,
                "reload_moves": 1,
                "first_reload_move": (48, 1, 12),
                "shooters": 1,
            },
        )

    def test_passive_fire_is_not_a_controlled_fight(self):
        with self.assertRaisesRegex(ValueError, "attack order"):
            cycles([sample(44, 0, command(23, 2, 3)), sample(48, 12)], 48, {1})

    def test_gaps_and_initial_cooldowns_are_not_shots(self):
        gap = sample(52, 0)
        gap["units"] = []
        with self.assertRaisesRegex(ValueError, "firing cycle"):
            cycles(
                [sample(44, 8, command(23, 1)), sample(48, 4), gap, sample(56, 13)],
                48,
                {1},
            )
