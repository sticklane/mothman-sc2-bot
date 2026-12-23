import unittest
from types import SimpleNamespace

from raid_waves import collect, ground_kinds, transform


def unit(tag, kind, x, y, *, alliance=4, display=1, flying=False, blip=False, hp=35):
    return SimpleNamespace(
        tag=tag,
        unit_type=kind,
        pos=SimpleNamespace(x=x, y=y),
        alliance=alliance,
        display_type=display,
        is_flying=flying,
        is_blip=blip,
        health=hp,
    )


def frame(tick, *units, player=2):
    return SimpleNamespace(
        game_loop=tick,
        player_common=SimpleNamespace(player_id=player),
        raw_data=SimpleNamespace(units=units),
    )


class RaidWavesTest(unittest.TestCase):
    def test_first_sightings_ignore_snapshots_radar_air_units_repeats_and_earlier_tags(
        self,
    ):
        home = unit(1, 59, 10, 10, alliance=1)
        natural = unit(2, 59, 10, 20, alliance=1)
        early = unit(3, 49, 4, 10)
        candidate = unit(4, 49, 6, 23)
        frames = [
            frame(0, home, early),
            frame(
                4,
                home,
                natural,
                early,
                unit(4, 49, 7, 23, display=2),
                unit(5, 49, 8, 23, flying=True),
                unit(6, 49, 8, 23, blip=True),
                unit(7, 49, 8, 23, hp=0),
                unit(8, 49, 8, 23, alliance=1),
            ),
            frame(8, natural, home, candidate, early, unit(9, 84, 8, 23)),
            frame(12, home, candidate),
        ]
        player, main, first_expansion, sightings = collect(frames, {49}, 4, 12)
        self.assertEqual(player, 2)
        self.assertEqual(main, {"tag": 1, "xy": (10, 10), "tick": 0})
        self.assertEqual(first_expansion, {"tag": 2, "xy": (10, 20), "tick": 4})
        self.assertEqual(sightings, [{"tag": 4, "kind": 49, "xy": (6, 23), "tick": 8}])

    def test_same_heading_translation_and_opposite_start_rotation(self):
        seen = [{"tick": 500, "kind": 49, "tag": 9, "xy": (6, 23)}]
        waves, meta = transform(seen, (10, 10), (10, 20), (34, 34), (34, 44))
        self.assertEqual(
            waves,
            [
                {
                    "tick": 500,
                    "kind": 49,
                    "count": 1,
                    "dx": -4.0,
                    "dy": 13.0,
                    "ally": False,
                }
            ],
        )
        self.assertEqual(meta[0]["natural_offset"], [-4, 3])
        self.assertEqual(meta[0]["spawn_xy"], [30.0, 47.0])
        waves, meta = transform(seen, (10, 10), (10, 20), (34, 54), (34, 44))
        self.assertEqual((waves[0]["dx"], waves[0]["dy"]), (4, -13))
        self.assertEqual(meta[0]["spawn_xy"], [38, 41])
        with self.assertRaisesRegex(ValueError, "distinct finite points"):
            transform(seen, (10, 10), (10, 20), (34, 54), (34, 54))

    def test_validates_ground_catalog_and_observer_sequence(self):
        def entry(kind, attrs=(), weapon=1, speed=3):
            return SimpleNamespace(
                unit_id=kind,
                name=str(kind),
                attributes=attrs,
                movement_speed=speed,
                weapons=[SimpleNamespace(type=weapon, range=1)],
            )

        catalog = [entry(49), entry(66, (8,)), entry(78, weapon=2), entry(999, speed=0)]
        self.assertEqual(ground_kinds(catalog, [49]), {49: "49"})
        for kind in (66, 78, 999):
            with (
                self.subTest(kind=kind),
                self.assertRaisesRegex(ValueError, "unsupported IDs"),
            ):
                ground_kinds(catalog, [kind])
        home = unit(1, 59, 10, 10, alliance=1)
        with self.assertRaisesRegex(ValueError, "loop 4"):
            collect([frame(0, home), frame(8, home)], {49}, 0, 4)
        with self.assertRaisesRegex(ValueError, "observer changed"):
            collect([frame(0, home), frame(4, home, player=1)], {49}, 0, 4)
