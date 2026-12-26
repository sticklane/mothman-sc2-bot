import unittest

from maxout_expansion import _schedule, provider_pair, realized, review


class ExpansionBudgetTest(unittest.TestCase):
    def test_prices_the_observed_cap_when_an_earlier_provider_is_on_the_way(self):
        def trace(caps):
            return {
                "race": "Terran",
                "purchases": [{"tick": 4, "ability": 319, "result": 1}],
                "checkpoints": [{"cap": k, "used": 23} for k in caps],
            }

        left = trace([15, 15, 23, 23, 31])
        right = trace([15, 15, 23, 31, 31])
        a = [(7, "SupplyDepot", 2, 0), (16, "SupplyDepot", 5, 4)]
        b = [(7, "SupplyDepot", 2, 0), (11, "SupplyDepot", 5, 4)]
        measured = provider_pair(left, right, a, b, 4)
        self.assertEqual(measured["blocked_delta_loops"], -4)
        self.assertEqual(measured["delivery_delta_loops"], -5)
        self.assertIsNone(
            provider_pair(left, right, a, [(18, "SupplyDepot", 5, 4)], 4)["candidate"]
        )
        b.append((12, "CommandCenter", 3, 0))
        self.assertNotIn("blocked_delta_loops", provider_pair(left, right, a, b, 4))

    def test_checks_real_orders_at_the_same_site_with_a_common_cutoff(self):
        row = {
            "original_provider_order": 28,
            "provider_order_by": 4,
            "original_expansion_order": 8,
            "expansion_order": 12,
        }
        hall = {
            "ability": 318,
            "target": [10, 9],
            "result": 1,
            "tick": 8,
            "actors": [7],
        }
        depot = dict(hall, ability=319, target=[5, 4], tick=28)
        left = {"race": "Terran", "purchases": [hall, depot], "end_tick": 100}
        right = dict(
            left,
            purchases=[
                dict(depot, tick=4),
                dict(hall, tick=8, result=2),
                dict(hall, tick=16),
                dict(depot, tick=20),
            ],
        )
        completed = [(85, "CommandCenter", 24, 16)]
        check = realized(row, left, right, completed, 4)
        self.assertEqual(check["order_error_loops"], 4)
        self.assertEqual(check["expansion_foundation"], 24)
        self.assertEqual(check["candidate_provider_orders"], [4])
        self.assertEqual(check["stop_exclusive"], 20)
        self.assertEqual(check["baseline"]["TERRANBUILD_COMMANDCENTER"], {"7": [8]})
        self.assertEqual(check["candidate"]["TERRANBUILD_COMMANDCENTER"], {"7": [16]})
        self.assertEqual(
            realized(row, left, right, [], 4)["status"], "no_unique_completed_expansion"
        )
        self.assertEqual(
            realized(row, left, right, completed, 28)["status"], "change_too_late"
        )
        right["purchases"][2]["target"] = [20, 21]
        right["purchases"].append(dict(hall, tick=48))
        moved = realized(row, left, right, completed, 4)
        self.assertEqual(moved["status"], "changed_site")
        self.assertEqual(moved["expansion_order"], 16)
        self.assertEqual(moved["candidate_orders_at_original_site"], [48])
        self.assertIsNone(moved["order_error_loops"])

    def test_joint_schedule_checks_supply_guard_and_all_settled_bills(self):
        ledger = {
            4: (50, 120),
            8: (400, 0),
            12: (50, 15),
            16: (50, 110),
            20: (50, 90),
            24: (0, 130),
            28: (100, 55),
        }
        # At 16 the CC can clear the current bill and hold but cannot keep
        # the next 50-mineral receipt on its original tick.
        result = _schedule(ledger, (28, 100), (8, 400), 4, 28)
        self.assertEqual(
            result,
            {
                "expansion_order": 24,
                "minimum_available": 20,
                "minimum_available_tick": 4,
                "available_after_expansion_and_holds": 30,
                "debits_converge": 28,
            },
        )
        self.assertIsNone(_schedule(ledger, (28, 100), (8, 400), 4, 24))

    def test_does_not_use_expansion_credit_before_original_order(self):
        ledger = {4: (0, 95), 8: (400, 0), 12: (0, 300), 16: (100, 250)}
        self.assertIsNone(_schedule(ledger, (16, 100), (8, 400), 4, 16))

    def test_tracks_hall_orders_that_would_move_when_foundation_slips(self):
        bank = [15, 100, 400, 110, 100, 50, 50, 60, 55, 50, 50, 50]
        spent = {8: 400, 16: 100, 36: 50}
        frames = [
            {
                "tick": index * 4,
                "cap": 15 if not index else 23 if index < 8 else 31,
                "used": 23 if index >= 5 else 15,
                "minerals": cash,
            }
            for index, cash in enumerate(bank)
        ]
        host = {
            "race": "Terran",
            "player_id": 1,
            "checkpoints": frames,
            "end_tick": 44,
            "mineral_ledger": [
                (f["tick"], f["minerals"] - spent.get(f["tick"], 0), 0)
                for f in frames[:-1]
            ],
            "purchases": [
                {
                    "ability": 318,
                    "tick": 8,
                    "target": [5, 6],
                    "actors": [51],
                    "result": 1,
                },
                {
                    "ability": 319,
                    "tick": 16,
                    "target": [3, 4],
                    "actors": [52],
                    "result": 1,
                },
                {
                    "ability": 524,
                    "tick": 36,
                    "target": None,
                    "actors": [(1 << 32) | (9 << 18) | 1],
                    "result": 1,
                },
            ],
        }

        def init(name, x, y, tick, tag):
            return {
                "_event": "SUnitInitEvent",
                "_gameloop": tick,
                "m_unitTagIndex": tag,
                "m_unitTagRecycle": 1,
                "m_unitTypeName": name,
                "m_controlPlayerId": 1,
                "m_x": x,
                "m_y": y,
            }

        def done(tick, tag):
            return {
                "_event": "SUnitDoneEvent",
                "_gameloop": tick,
                "m_unitTagIndex": tag,
                "m_unitTagRecycle": 1,
            }

        # The deadline is 4, but the guarded dispatch at 0 lacks cash.
        events = [
            init(b"CommandCenter", 5, 6, 12, 9),
            done(31, 9),
            init(b"SupplyDepot", 3, 4, 17, 8),
            done(31, 8),
        ]
        # The expansion completes on the same observation as the provider.
        self.assertEqual(review(host, events), [])
        events[1] = done(33, 9)
        (blocked,) = review(host, events)
        self.assertEqual(blocked["status"], "unfunded_before_supply_opens")
        frames[0]["minerals"] = 100
        host["mineral_ledger"][0] = (0, 100, 0)
        # At 12 the expansion can be bought while retaining all other bills.
        self.assertEqual(review(host, events)[0]["expansion_order"], 12)
        (row,) = review(host, events)
        self.assertEqual(
            row["hall_orders_before_delayed_completion"], [{"tick": 36, "ability": 524}]
        )
        host["purchases"][-1]["actors"][0] += 1  # Same index, recycled tag.
        self.assertEqual(
            review(host, events)[0]["hall_orders_before_delayed_completion"], []
        )


if __name__ == "__main__":
    unittest.main()
