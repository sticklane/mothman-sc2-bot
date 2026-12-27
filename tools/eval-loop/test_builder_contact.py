import json
import unittest
from unittest.mock import patch

from builder_contact import builder_outcome

BUILDER = (231 << 18) + 1 + 2**32
HALL = (266 << 18) + 1 + 2**32
HELPER = (232 << 18) + 1 + 2**32
DRONE = (265 << 18) + 1 + 2**32


def cmd(ability, actor, *, code=1, point=None, target=None):
    return {
        "ability": ability,
        "code": code,
        "tags": [actor],
        "point": point,
        "target": target,
    }


def unit(tag, kind, xy, hp, target=None, enemy=False):
    return [tag, enemy, kind, *xy, hp, 0.0, target]


def frame(tick, *units, commands=()):
    return {"tick": tick, "units": units, "commands": commands}


def fixture(*, protoss=False, done=None, dead=None, lost=None):
    kind, worker, name, ability = (
        (59, 84, "Nexus", 880) if protoss else (18, 45, "CommandCenter", 318)
    )
    host = {"end_tick": 136, "player_id": 1, "replay_path": "unused"}
    game = {"end": 136, "buildings": [[104, 1, name, 20, 30, done, lost, 266]]}
    samples = [
        frame(
            100,
            unit(BUILDER, worker, (22.5, 30.5), 40),
            commands=[cmd(ability, BUILDER, point=[20.5, 30.5])],
        ),
    ]
    for tick in range(104, 137, 4):
        units, commands = [], []
        if lost is None or tick < lost:
            hp = 150 + min(tick, dead or tick) - 104
            if protoss:
                hp = 200 + tick - 104
            units.append(unit(HALL, kind, (20.5, 30.5), hp))
        if dead is None or tick < dead:
            units.append(unit(BUILDER, worker, (22.5, 30.5), 35))
        samples.append(frame(tick, *units, commands=commands))
    contact = {
        "actor_tag": DRONE,
        "first_hit": {
            "worker_tag": BUILDER,
            "tick": 108,
            "site": {"hall_tag": HALL, "victim_build_order": 100},
        },
    }
    tracker = {HALL: {"SUnitInitEvent": 104}, BUILDER: {}, DRONE: {}}
    for tag, event, time in (
        (BUILDER, "SUnitDiedEvent", dead),
        (HALL, "SUnitDiedEvent", lost),
        (HALL, "SUnitDoneEvent", done),
    ):
        if time is not None:
            tracker[tag][event] = time
    return host, game, samples, contact, tracker


class BuilderContact(unittest.TestCase):
    def run_fixture(self, fixture_data):
        host, game, samples, contact, tracker = fixture_data
        with patch("builder_contact._tracker", return_value=tracker):
            result = builder_outcome(host, game, samples, contact)
        json.dumps(result, allow_nan=False)
        return result

    def test_replacement_order_can_be_seen_without_arrival_or_work(self):
        data = fixture(dead=116)
        for sample in data[2][5:]:
            sample["units"] += (unit(HELPER, 45, (28, 30.5), 45, HALL),)
        data[2][5]["commands"].append(cmd(1, HELPER, target=HALL))
        result = self.run_fixture(data)
        self.assertEqual(result["builder"]["death_tick"], 116)
        self.assertEqual(result["foundation"]["status"], "interrupted_hp_proxy")
        self.assertEqual(
            result["resume_orders"],
            [
                {
                    "tick": 120,
                    "worker_tag": HELPER,
                    "queued": False,
                    "first_target_observed": 124,
                    "first_near_site": None,
                    "first_work_hp_proxy": None,
                }
            ],
        )

    def test_retreat_then_replacement_work_and_exact_completion(self):
        data = fixture(done=132)
        for sample in data[2][3:]:
            tick = sample["tick"]
            builder_x = 24 if tick >= 116 else 22.5
            sample["units"] = (
                sample["units"][0],
                unit(BUILDER, 45, (builder_x, 30.5), 35),
                unit(HELPER, 45, (22.5, 30.5), 45, HALL if tick >= 124 else None),
                unit(DRONE, 104, (22.75, 30.5), 40, enemy=True),
            )
        data[2][3]["commands"].append(cmd(16, BUILDER, point=[24, 30.5]))
        data[2][5]["commands"].append(cmd(1, HELPER, target=HALL))
        result = self.run_fixture(data)
        self.assertEqual(result["builder"]["first_departure"]["tick"], 116)
        self.assertEqual(
            result["builder"]["first_outside_visible_drone_melee"]["tick"], 116
        )
        self.assertEqual(
            result["builder"]["first_move_or_gather_before_departure"]["tick"], 112
        )
        self.assertEqual(result["foundation"]["status"], "completed")
        self.assertEqual(result["foundation"]["done_tick"], 132)
        self.assertEqual(result["resume_orders"][0]["first_near_site"], 124)
        self.assertEqual(result["resume_orders"][0]["first_work_hp_proxy"], 128)

    def test_probe_death_does_not_interrupt_nexus(self):
        result = self.run_fixture(fixture(protoss=True, dead=116))
        self.assertEqual(result["builder"]["status"], "dead")
        self.assertEqual(result["foundation"]["status"], "unfinished_at_horizon")
        self.assertGreater(
            result["foundation"]["hp_at_end"], result["foundation"]["hp_at_hit"]
        )
        self.assertEqual(result["resume_orders"], [])

    def test_lost_foundation_and_surviving_builder_are_separate(self):
        result = self.run_fixture(fixture(lost=128))
        self.assertEqual(result["builder"]["status"], "observed_alive")
        self.assertEqual(result["foundation"]["lost_tick"], 128)
        self.assertEqual(result["foundation"]["status"], "lost")

    def test_rejects_forged_victim_or_foundation(self):
        data = fixture()
        data[2][0]["commands"] = [cmd(318, HELPER, point=[20.5, 30.5])]
        with self.assertRaisesRegex(ValueError, "accepted build"):
            self.run_fixture(data)
        data = fixture()
        data[1]["buildings"][0][-1] = 267
        with self.assertRaisesRegex(ValueError, "match the checked replay"):
            self.run_fixture(data)

    def test_no_builder_contact_or_already_finished(self):
        self.assertIsNone(builder_outcome({}, {}, [], {"first_hit": None}))
        self.assertIsNone(self.run_fixture(fixture(done=108)))
