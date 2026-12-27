"""Check what each live drill client actually receives during setup."""

import runpy
import sys
import unittest
from pathlib import Path

PYLIBS = Path.home() / "sc2-local-arena" / "pylibs"
sys.path.insert(0, str(PYLIBS))
from s2clientprotocol import raw_pb2, sc2api_pb2

HERE = Path(__file__).resolve().parent
ARENA = runpy.run_path(str(HERE / "sc2-tactics-arena.py"))
FILTER = ARENA["hide_setup_contacts"]


def unit(tag, unit_type, alliance, target=0, display=1):
    return raw_pb2.Unit(
        tag=tag,
        unit_type=unit_type,
        alliance=alliance,
        display_type=display,
        orders=[raw_pb2.UnitOrder(ability_id=23, target_unit_tag=target)]
        if target
        else [],
    )


def observation(loop, units, dead=()):
    return sc2api_pb2.Observation(
        game_loop=loop,
        raw_data=raw_pb2.ObservationRaw(
            units=units,
            event=raw_pb2.Event(dead_units=dead),
        ),
    )


class TestBroodlingVisibility(unittest.TestCase):
    def setUp(self):
        self.state = {"phase": "clearing", "p1_start_cnt": 0}

    def test_owner_and_rival_views_hide_same_debug_unit(self):
        for own in (1, 4):
            with self.subTest(alliance=own):
                obs = observation(124, [unit(11, 289, own), unit(12, 86, 1)])
                FILTER(self.state, obs)
                self.assertEqual([u.tag for u in obs.raw_data.units], [12])
                self.assertEqual(obs.game_loop, 124)

    def test_delayed_references_are_hidden_but_real_summons_are_visible(self):
        obs = observation(124, [unit(11, 289, 1), unit(12, 104, 1, target=11)])
        FILTER(self.state, obs)
        [drone] = obs.raw_data.units
        self.assertFalse(drone.orders)

        self.state.update(phase="fighting", p1_start_cnt=18)
        obs = observation(
            128,
            [
                unit(11, 289, 4, display=2),
                unit(21, 289, 4),
                unit(22, 143, 4),
                unit(23, 48, 1, target=21),
            ],
            dead=[11, 31],
        )
        FILTER(self.state, obs)
        self.assertEqual([u.tag for u in obs.raw_data.units], [21, 22, 23])
        self.assertEqual(list(obs.raw_data.event.dead_units), [31])
        self.assertEqual(obs.raw_data.units[-1].orders[0].target_unit_tag, 21)

    def test_spawned_combat_broodlings_aren_t_setup_deaths(self):
        self.state.update(phase="fighting")
        obs = observation(124, [unit(11, 289, 1), unit(12, 143, 1)])
        FILTER(self.state, obs)
        self.assertEqual([u.tag for u in obs.raw_data.units], [11, 12])
        self.assertFalse(self.state.get("setup_broodling_tags"))
