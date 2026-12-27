import unittest

from flight_drill import (
    APPROACHES,
    CASES,
    LANDING,
    START,
    TRANSFER_CASES,
    check_flight,
    scenario,
)
from native_duel import PAYLOADS, validate_front_evidence


def manifest(case):
    spec = scenario(case)
    guests = [w for w in spec["front"] if not w["ally"]]
    cargo = [
        100 + i
        for w in guests
        if w["kind"] not in PAYLOADS and w["kind"] != 110
        for i in range(w["count"])
    ]
    count = sum(w["count"] for w in guests)
    return {
        "flight": {
            "ship": 42,
            "board": 184,
            "depart": 188,
            "cargo": cargo,
            "landed": [],
        },
        "spawned": count,
        "observed": count,
        "front_spawned": sum(w["count"] for w in spec["front"]),
        "issued": count,
        "focus": False,
        "burrowed_frames": 0,
    }


def validate(case, evidence):
    spec = scenario(case)
    validate_front_evidence(
        evidence, spec["front"], advance=True, flight=spec["flight"]
    )


class FlightTests(unittest.TestCase):
    def test_other_approaches_only_move_the_preload(self):
        for key in TRANSFER_CASES:
            control = scenario(key)
            for point in APPROACHES.values():
                moved = scenario(key, start=point)
                for wave in moved["front"]:
                    if not wave["ally"] and wave["kind"] != 110:
                        wave["dx"] -= point[0] - START[0]
                        wave["dy"] -= point[1] - START[1]
                self.assertEqual(moved, control)

    def test_mining_and_attackers_are_matched(self):
        for case in CASES:
            with self.subTest(case=case):
                spec = scenario(case)
                self.assertEqual(
                    [w for w in spec["front"] if w["ally"] and w["kind"] == 45],
                    [w for w in scenario("rear")["front"] if w["kind"] == 45],
                )
                validate(case, manifest(case))
        self.assertEqual(scenario("rear-empty")["natural"], LANDING)
        self.assertEqual(scenario("rear-flyby")["front"], scenario("rear")["front"])
        self.assertNotEqual(scenario("rear-flyby")["natural"], LANDING)

    def test_follow_up_commands_require_passenger_identity(self):
        data = manifest("rear")
        data["flight"]["landed"] = [[472, 101, LANDING]]
        with self.assertRaises(ValueError):
            validate("rear", data)
        data["issued"] += 1
        validate("rear", data)
        for name, value in (
            ("cargo", [100, 100, 102, 103]),
            ("cargo", [101, 102]),
            ("cargo", [42, 101, 102, 103]),
            ("board", 180),
            ("depart", 184),
            ("landed", [[188, 101, LANDING]]),
            ("landed", [[472, 104, LANDING]]),
            ("landed", [[472, 101, [float("nan"), 4]]]),
        ):
            with self.subTest(name=name, value=value), self.assertRaises(ValueError):
                validate("rear", data | {"flight": data["flight"] | {name: value}})
        with self.assertRaises(ValueError):
            validate("rear-flyby", data)
        data["flight"]["landed"].append([488, 101, LANDING])
        data["issued"] += 1
        with self.assertRaises(ValueError):
            validate("rear", data)

    def test_late_kill_only_credits_the_passengers_still_inside(self):
        log = manifest("rear")["flight"]
        log["landed"] = [[472, 100, LANDING]]
        births = {42: (b"OverlordTransport", 182, START)}
        births.update({t: (b"Baneling", 182, START) for t in log["cargo"]})
        deaths = {42: (471, (57, 54), 211), 100: (479, (57, 55), 277)}
        deaths.update({t: (471, (57, 54), None) for t in (101, 102, 103)})
        samples = [
            {},
            {"tick": 344, "units": [[42, True, 893, 50, 53, 200]]},
            {"tick": 896, "units": []},
        ]

        def check():
            return check_flight(samples, scenario("rear"), log, births, deaths)

        self.assertEqual(check()["lost_aboard"], 3)
        self.assertEqual(check()["landed"], 1)
        for bad in ((475, (57, 54), None), (471, (57, 54), 244), (471, (62, 54), None)):
            deaths[101] = bad
            with self.assertRaisesRegex(ValueError, "unconfirmed"):
                check()
        del deaths[42]
        with self.assertRaisesRegex(ValueError, "unresolved"):
            check()
        births[100] = (b"Marine", 182, START)
        with self.assertRaisesRegex(ValueError, "spawn"):
            check()

    def test_no_credit_for_a_flight_outside_vision(self):
        log = manifest("rear-empty")["flight"]
        with self.assertRaisesRegex(ValueError, "failed to approach"):
            check_flight(
                [{}, {"tick": 896, "units": []}],
                scenario("rear-empty"),
                log,
                {42: (b"OverlordTransport", 182, START)},
                {},
            )
