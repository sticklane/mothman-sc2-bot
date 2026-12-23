import unittest

from pair_timeline import summarize


def unit(tag, kind, x, enemy=False):
    return [tag, enemy, kind, x, 0, 80, 0, None]


def order(ability, tag=20, code=1):
    return {"ability": ability, "tags": [tag], "code": code, "source": 1}


def report():
    main, natural = unit(20, 59, 0), unit(21, 59, 30)
    first, second = unit(41, 74, 20), unit(42, 74, 30)
    return {
        "race": "Protoss",
        "opponent": "Terran",
        "guard_expansion": True,
        "expansion_base": 21,
        "end_tick": 24,
        "first_pair_orders": [4, 16],
        "study": {
            "start": 4,
            "frames": [
                {"tick": 0, "commands": [order(883)]},
                {"tick": 4, "units": [main], "commands": [order(917), order(883)]},
                {
                    "tick": 8,
                    "units": [main, natural],
                    "commands": [order(1006), order(917, code=8)],
                },
                {
                    "tick": 12,
                    "units": [main, natural, first, unit(10, 49, 28, True)],
                    "commands": [order(883)],
                },
                {
                    "tick": 16,
                    "units": [main, natural, first],
                    "commands": [order(917, 30)],
                },
                {"tick": 20, "units": [main, natural, first, second], "commands": []},
                {"tick": 24, "units": [main, natural, second], "commands": []},
            ],
        },
    }


class PairTimelineTests(unittest.TestCase):
    def test_pair_requires_accepted_casts_and_buff_observations_at_the_right_gateways(
        self,
    ):
        r = report()
        r["pair_casts"] = []
        for i, tag in [(2, 20), (5, 30)]:
            frame = r["study"]["frames"][i]
            tick = frame["tick"]
            frame["commands"].append(order(3755, 21) | {"source": 3, "target": tag})
            r["pair_casts"].append(
                {"tick": tick, "nexus": 21, "producer": tag, "buff_tick": tick + 4}
            )
        self.assertTrue(summarize(r)["chrono"]["both_confirmed"])
        r["pair_casts"][0]["buff_tick"] = None
        self.assertFalse(summarize(r)["chrono"]["both_confirmed"])
        r["pair_casts"][0]["buff_tick"] = 12
        r["study"]["frames"][5]["commands"][-1]["code"] = 8
        self.assertFalse(summarize(r)["chrono"]["receipts_match"])
        self.assertFalse(summarize(r)["chrono"]["both_confirmed"])

    def test_late_second_stalker_does_not_count_at_contact(self):
        row = summarize(report())
        self.assertTrue(row["orders_match"])
        self.assertEqual(row["third_gateway_order"], 12)
        self.assertEqual(
            row["probe_orders_between_stalkers"], [{"tick": 8, "nexus_tag": 20}]
        )
        self.assertEqual(row["first_natural_reaper_contact"]["pair_count_in_radius"], 1)
        self.assertEqual(row["first_seen_stalkers"][1]["first_in_natural_radius"], 20)
        self.assertEqual(row["accepted_stalker_orders"][1]["gateway_tag"], 30)

    def test_reports_divergent_orders_and_missing_contact(self):
        source = report()
        source["first_pair_orders"] = [4, 12]
        source["study"]["frames"][3]["units"].pop()
        row = summarize(source)
        self.assertFalse(row["orders_match"])
        self.assertIsNone(row["first_natural_reaper_contact"])
        source["expansion_base"] = None
        row = summarize(source)
        self.assertIsNone(row["natural"]["center"])
        self.assertIsNone(row["first_seen_stalkers"][0]["first_in_natural_radius"])

    def test_skips_other_reports_or_missing_observations(self):
        source = report()
        self.assertEqual(
            summarize(source | {"guard_expansion": False})["status"], "skipped"
        )
        self.assertEqual(summarize(source | {"study": None})["status"], "skipped")

    def test_preserves_single_order_when_second_never_happens(self):
        source = report()
        source["first_pair_orders"] = [4]
        source["study"]["frames"][4]["commands"] = []
        row = summarize(source)
        self.assertTrue(row["orders_match"])
        self.assertIsNone(row["probe_orders_between_stalkers"])
        self.assertEqual(
            row["accepted_stalker_orders"], [{"tick": 4, "gateway_tag": 20}]
        )
