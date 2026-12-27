import unittest
from contextlib import nullcontext
from unittest.mock import Mock, patch

from worker_cohorts import outcome


def tracker_tag(index, generation):
    return (index << 18) | generation


def event(loop, kind, index, generation=1, *, worker="Probe", x=0):
    return {
        "_gameloop": loop,
        "_event": f"NNet.Replay.Tracker.SUnit{kind}Event",
        "m_unitTagIndex": index,
        "m_unitTagRecycle": generation,
        "m_controlPlayerId": 1,
        "m_unitTypeName": worker.encode(),
        "m_x": x,
        "m_y": 0,
    }


def fixture(race="Protoss", worker="Probe"):
    units = [
        {"tag": (1 << 32) | tracker_tag(2, 2), "type": worker.lower(), "x": 0, "y": 0},
        {"tag": (1 << 32) | tracker_tag(3, 1), "type": worker.lower(), "x": 10, "y": 0},
    ]
    run = {
        "race": race,
        "start_loop": 10,
        "end_loop": 30,
        "fight_snapshots": {"start": {"loop": 12, "p1": units}},
        "two_base_valid": True,
        "two_base_setup": {
            site: {"xy": [x, 0], "workers": 1, "mining_line": {"standard": True}}
            for site, x in (("main", 0), ("natural", 10))
        },
        "two_base": {
            "main": {
                "workers_lost": 0,
                "local_deposits": {"loads": 2},
                "transfer_deposits": {"loads": 0},
            },
            "natural": {
                "workers_lost": 1,
                "local_deposits": {"loads": 0},
                "transfer_deposits": {"loads": 1},
            },
        },
        "workers_lost": 1,
        "minerals_gathered": 15.0,
    }
    events = [
        event(0, "Born", 2, worker=worker),
        event(3, "Died", 2),
        event(8, "Born", 2, 2, worker=worker),
        event(8, "Born", 3, worker=worker, x=10),
        event(20, "Died", 3, x=0),
    ]
    return run, events


class WorkerCohortTests(unittest.TestCase):
    def score(self, run, events):
        archive = Mock()
        protocol = Mock(unit_tag=tracker_tag)
        protocol.decode_replay_tracker_events.return_value = iter(events)
        streams = nullcontext((archive, {"m_elapsedGameLoops": 30}, protocol))
        with patch("worker_cohorts._streams", return_value=streams):
            return outcome(run, "fixture.SC2Replay")

    def test_scores_all_races_and_attributes_death_to_starting_cohort(self):
        for race, worker in (
            ("Protoss", "Probe"),
            ("Terran", "SCV"),
            ("Zerg", "Drone"),
        ):
            with self.subTest(race=race):
                run, events = fixture(race, worker)
                self.assertEqual(
                    self.score(run, events),
                    {
                        "main": {
                            "start": 1,
                            "dead": 0,
                            "local_minerals": 10,
                            "transferred_minerals": 0,
                        },
                        "natural": {
                            "start": 1,
                            "dead": 1,
                            "local_minerals": 0,
                            "transferred_minerals": 5,
                        },
                    },
                )

    def test_rejects_wrong_birth_generation_or_missing_tracker_death(self):
        run, events = fixture()
        run["fight_snapshots"]["start"]["p1"][0]["tag"] -= 1
        with self.assertRaisesRegex(ValueError, "cohorts disagree"):
            self.score(run, events)
        run, events = fixture()
        with self.assertRaisesRegex(ValueError, "cohort counts disagree"):
            self.score(run, events[:-1])

    def test_rejects_missing_and_unreconciled_income(self):
        run, events = fixture()
        run["minerals_gathered"] = 20
        with self.assertRaisesRegex(ValueError, "deposits do not match"):
            self.score(run, events)
        del run["two_base"]["natural"]["transfer_deposits"]
        with self.assertRaisesRegex(ValueError, "missing"):
            self.score(run, events)

    def test_rejects_extra_worker_death_reported_outside_cohorts(self):
        run, events = fixture()
        run["workers_lost"] = 2
        with self.assertRaisesRegex(ValueError, "total worker losses"):
            self.score(run, events)


if __name__ == "__main__":
    unittest.main()
