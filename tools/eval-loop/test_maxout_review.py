import unittest

from maxout_review import (
    _funding,
    analyze,
    cycle_balance,
    first_supply,
    forecast_margin,
    harvest_windows,
    last_larva,
    later_supply,
    production_readiness,
)


def host(*overrides):
    frame = {
        "used": 12,
        "cap": 15,
        "minerals": 50,
        "gas": 0,
        "pending_supply": False,
        "idle_producers": 0,
        "larva": 0,
        "army_orders": 0,
        "army_ready": True,
        "worker_slots": 0,
        "worker_orders": 0,
        "workers_committed": 12,
        "workers_wanted": 16,
        "capacity": None,
        "rush_active": False,
    }
    frames = [
        frame | update | {"tick": 4 * index} for index, update in enumerate(overrides)
    ]
    return {"checkpoints": frames, "end_tick": frames[-1]["tick"], "stats": {}}


class LaterSupplyTest(unittest.TestCase):
    def setUp(self):
        full = {"used": 23, "cap": 23}
        self.game = host(
            {"used": 15}, {"cap": 23, "minerals": 30}, {"cap": 23}, full, full, {"cap": 31}
        )
        self.game.update(race="Terran", player_id=2, purchases=[
            {"tick": 8, "ability": 319, "result": 2, "target": [2, 3]},
            {"tick": 8, "ability": 319, "result": 1, "target": [3, 7]},
            {"tick": 12, "ability": 319, "result": 1, "target": [2, 3]},
        ])
        self.start = {
            "_event": "SUnitInitEvent", "_gameloop": 15, "m_unitTagIndex": 9, "m_unitTagRecycle": 7,
            "m_controlPlayerId": 2, "m_unitTypeName": b"SupplyDepot", "m_x": 2, "m_y": 3,
        }
        self.done = {"_event": "SUnitDoneEvent", "_gameloop": 19, "m_unitTagIndex": 9, "m_unitTagRecycle": 7}

    def test_forecast_at_dispatch_uses_starting_rate_and_actual_collections(self):
        self.game["harvest"] = {
            "worker_loops": 8,
            "samples": [
                [tick, 16, 1, 28.0 if tick == 4 else 1.0, 3.0, 90 + tick, 12]
                for tick in range(0, 21, 4)
            ],
        }
        row, = later_supply(self.game, [self.start, self.done])
        harvest = row["harvest"]
        self.assertEqual(harvest["tick"], row["deadline"])
        self.assertEqual(harvest["mineral_workers"], 16)
        self.assertEqual(harvest["mules"], 1)
        first, second = harvest["windows"]
        self.assertEqual(first["minerals"], {"forecast": 10, "collected": 8})
        self.assertEqual(second["minerals"], {"forecast": 20, "collected": 16})
        self.assertEqual(second["gas"], {"forecast": 2, "collected": 0})
        self.assertEqual(len(harvest_windows(self.game, 8)["windows"]), 1)
        self.assertEqual(harvest_windows(self.game, 20)["windows"], [])

    def test_missing_and_reset_scores_do_not_establish_income(self):
        self.assertIsNone(harvest_windows(self.game, 4))
        rows = [[t, 1, 0, 1.0, 0.0, 20 + t, 0] for t in range(0, 21, 4)]
        self.game["harvest"] = {"worker_loops": 8, "samples": rows}
        for missing in (None, 0, float("nan")):
            rows[2][5] = missing
            first, second = harvest_windows(self.game, 4)["windows"]
            self.assertIsNone(first["minerals"]["collected"])
            self.assertIsNone(second["minerals"]["collected"])
            self.assertEqual(first["gas"]["collected"], 0)
        rows[2][0] += 4
        with self.assertRaisesRegex(ValueError, "missing harvest"):
            harvest_windows(self.game, 4)

    def test_projected_margin_checks_each_bill_and_releases_temporary_holds(self):
        game = host(*[{"minerals": 150}] * 4)
        game["harvest"] = {"samples": [[0, 20, 1, 28.0]]}
        span = {"deadline": 0, "order": 12, "bank": 150, "funding": {"cost": 100}}
        # Income brings five minerals per step. A hold at loop zero
        # expires before the first debit. Later income cannot rescue it.
        ledger = {0: (0, 100), 4: (55, 95), 8: (5, 145)}
        self.assertEqual(forecast_margin(game, ledger, span), 0)
        ledger[4] = (55, 90)
        self.assertEqual(forecast_margin(game, ledger, span), -5)

    def test_cycle_prices_following_orders_and_skips_the_displaced_debit(self):
        game = host({"minerals": 180}, {"minerals": 185}, {"minerals": 80}, {"minerals": 10})
        game["harvest"] = {"worker_loops": 12, "samples": [[0, 20, 1, 28.0]]}
        span = {"deadline": 0, "order": 4, "bank": 180, "funding": {"cost": 100}}
        ledger = {0: (0, 170), 4: (100, 85), 8: (75, 5)}
        self.assertEqual(forecast_margin(game, ledger, span), 70)
        self.assertEqual(cycle_balance(game, ledger, span), {
            "stop": 12, "projected_min": 15, "projected_tick": 8,
            "recorded_min": 5, "recorded_tick": 8, "max_overestimate": 10,
        })
        game["harvest"]["worker_loops"] = 13
        self.assertIsNone(cycle_balance(game, ledger, span))

    def test_reconstructs_only_later_receipts_by_site_and_unit_lifetime(self):
        other = self.done | {"m_unitTagRecycle": 6}
        self.assertEqual(later_supply(self.game, [self.start, other, self.done]), [{
            "start": 12, "end": 20, "cap": 23, "loops": 8, "source": "SupplyDepot",
            "order": 12, "foundation": 15, "completed": 19, "deadline": 4, "bank": 30,
        }])
        self.game["purchases"][0]["result"] = 1
        row, = later_supply(self.game, [self.start, self.done])
        self.assertIsNone(row["order"])
        self.assertNotIn("deadline", row)
        self.assertNotIn("placement_timing", row)

    def test_price_and_remaining_money_come_from_the_settled_ledger(self):
        game = self.game
        for f in game["checkpoints"]:
            f["minerals"] = 225
        for o in game["purchases"]:
            o["actors"] = [7]
        # A later Barracks leaves 75. Moving a 100-mineral Depot to
        # loop 4 requires delaying it, even without the 25-mineral hold.
        game["purchases"][1]["ability"] = 321
        game["checkpoints"][2]["capacity"] = "site_found"
        game["mineral_ledger"] = [
            [0, 225, 0], [4, 225, 0], [8, 75, 25], [12, 125, 0], [16, 225, 0]
        ]

        def funding():
            row, = later_supply(game, [self.start, self.done])
            return row.get("funding")

        self.assertEqual(funding(), {
            "cost": 100, "tightest_tick": 8, "margin": -50, "defer_site": 8,
        })
        # A later saving cannot cover a shortage before the site order.
        game["mineral_ledger"][1][2] = 130
        self.assertNotIn("defer_site", funding())
        # Releasing only the later hold leaves enough at loop 8, not 4.
        game["mineral_ledger"][2] = [8, 125, 25]
        self.assertEqual(funding()["partial_order"], 8)
        game["mineral_ledger"][2][2] += 1
        self.assertNotIn("partial_order", funding())
        game["mineral_ledger"][2] = [8, 75, 25]
        game["mineral_ledger"][1][2] = 0
        game["checkpoints"][2]["capacity"] = None
        self.assertNotIn("defer_site", funding())
        # Zero margin is enough. An ambiguous debit has no inferred price.
        game["mineral_ledger"][3][1] = 175
        self.assertEqual(funding(), {"cost": 50, "tightest_tick": 8, "margin": 0})
        game["purchases"].append(dict(game["purchases"][1], tick=12))
        self.assertIsNone(funding())
        row, = later_supply(game, [self.start, self.done])
        self.assertNotIn("placement_timing", row)

    def test_placement_timing_prices_the_last_shortfall_and_observed_foundation_lead(self):
        full = {"used": 23, "cap": 23}
        game = host(
            {}, *[{"cap": 23}] * 5, *[full] * 4, {"cap": 31}
        )
        for frame in game["checkpoints"]:
            frame["minerals"] = 125
        game.update(race="Terran", player_id=2, purchases=[
            {"tick": 20, "ability": 319, "result": 1, "actors": [7], "target": [2, 3]}
        ])
        foundation = self.start | {"_gameloop": 31}
        done = self.done | {"_gameloop": 39}
        game["mineral_ledger"] = [[t, 125, 0] for t in range(0, 40, 4)]
        game["mineral_ledger"][5][1] = 25

        cases = (
            (None, 4, 11, 0, 0),
            (8, 12, 3, 8, 0),
            (12, 16, None, None, 1),
            (16, 20, None, None, 5),
        )
        for shortage, affordable_order, budget, reduction, late in cases:
            with self.subTest(shortage=shortage):
                for tick in (8, 12, 16):
                    game["mineral_ledger"][tick // 4][2] = 50 if tick == shortage else 0
                row, = later_supply(game, [foundation, done])
                self.assertEqual(row["placement_timing"], {
                    "affordable_order": affordable_order,
                    "latest_foundation": 15,
                    "observed_walk": 11,
                    "walk_budget": budget,
                    "walk_reduction": reduction,
                    "zero_walk_shortfall": late,
                })

        # A zero-loop travel budget is distinct from the impossible case.
        game["mineral_ledger"][3][2] = 50
        game["mineral_ledger"][4][2] = 0
        row, = later_supply(game, [foundation | {"_gameloop": 32}, done])
        self.assertEqual(row["placement_timing"]["walk_budget"], 0)
        self.assertEqual(row["placement_timing"]["walk_reduction"], 12)
        self.assertEqual(row["placement_timing"]["zero_walk_shortfall"], 0)

        del game["mineral_ledger"]
        row, = later_supply(game, [foundation, done])
        self.assertNotIn("placement_timing", row)

    def test_partial_advance_must_clear_the_last_shortfall(self):
        span = {"deadline": 0, "order": 20, "end": 28}
        ledger = {i * 4: (0, cash) for i, cash in enumerate([30, 120, 99, 100, 115])}
        ledger[20] = (100, 15)
        row = _funding(span, [{}] * 6, ledger, {20: [{"actors": [7]}]})
        self.assertEqual(row["tightest_tick"], 0)
        self.assertEqual(row["partial_order"], 12)

    def test_invalid_ledger_is_not_treated_as_unspent_cash(self):
        for first in ([4, 50, 0], [0, 51, 0], [0, 50, -1], [0, True, 0]):
            self.game["mineral_ledger"] = [first] + [[t, 0, 0] for t in range(4, 20, 4)]
            with self.subTest(first=first), self.assertRaises(ValueError):
                later_supply(self.game, [self.start, self.done])
        self.game["mineral_ledger"] = []
        with self.assertRaises(ValueError):
            later_supply(self.game, [self.start, self.done])

    def test_keeps_blocks_without_unique_supply_increase(self):
        hall = self.start | {"m_unitTagIndex": 8, "m_unitTypeName": b"CommandCenter"}
        completed = self.done | {"m_unitTagIndex": 8}
        for events in ([], [self.start, hall, self.done, completed], [self.start, self.done | {"_gameloop": 16}]):
            row, = later_supply(self.game, events)
            self.assertEqual(row["loops"], 8)
            self.assertNotIn("source", row)
        self.game["checkpoints"][-1].update(used=22, cap=23)
        row, = later_supply(self.game, [self.start, self.done])
        self.assertEqual(row["supply_freed"], 1)
        self.assertNotIn("deadline", row)

    def test_overlord_matches_larva_including_recycle_number(self):
        self.game.update(race="Zerg", purchases=[
            {"tick": t, "ability": 1344, "result": 1, "actors": [(1 << 32) + (8 << 18) + r]}
            for t, r in [(4, 3), (8, 4)]
        ])
        born = self.start | {
            "_event": "SUnitBornEvent", "_gameloop": 18, "m_unitTypeName": b"Overlord",
            "m_creatorUnitTagIndex": 8, "m_creatorUnitTagRecycle": 4,
        }
        self.game["mineral_ledger"] = [
            [0, 50, 0], [4, 30, 0], [8, 0, 0], [12, 50, 0], [16, 50, 0]
        ]
        row, = later_supply(self.game, [born])
        self.assertEqual((row["order"], row["foundation"], row["deadline"]), (8, None, 0))
        self.assertEqual(row["funding"]["cost"], 50)
        self.assertNotIn("placement_timing", row)


class FirstSupplyTest(unittest.TestCase):
    def test_worker_opportunity_has_its_own_deadline_and_requires_a_slot(self):
        g = host(
            {"minerals": 30}, {"minerals": 70}, {"minerals": 100},
            {"used": 15}, {"used": 15, "worker_slots": 1}, {"cap": 23},
        )
        g.update(race="Terran", purchases=[{"tick": 8, "ability": 319, "result": 1}],
                 opening_supply={"due": 4, "funded_slot": 8, "forecast": 20})
        result = first_supply(g)
        self.assertEqual(result["deadline"], 0)
        self.assertEqual(result["minerals_at_deadline"], 30)
        self.assertEqual(result["first_ready"], {
            "tick": 16, "worker": True, "army": False,
            "deadline": 4, "minerals_at_deadline": 70,
        })
        g["checkpoints"][4]["worker_slots"] = 0
        self.assertIsNone(first_supply(g)["first_ready"])
        del g["checkpoints"][3]["worker_slots"]
        self.assertNotIn("first_ready", first_supply(g))

    def test_first_ready_requires_larva_and_preserves_a_negative_deadline(self):
        g = host({"used": 14, "cap": 14, "worker_slots": 1},
                 {"used": 14, "cap": 14, "larva": 1, "idle_producers": 1},
                 {"cap": 22})
        g.update(race="Zerg", purchases=[{"tick": 0, "ability": 1344, "result": 1}],
                 opening_supply={"due": 0, "funded_slot": 0, "forecast": 8})
        self.assertEqual(first_supply(g)["first_ready"], {
            "tick": 4, "worker": False, "army": True,
            "deadline": -4, "minerals_at_deadline": None,
        })

    def test_book_distinguishes_money_or_slot_wait_from_dispatch(self):
        g = host({"used": 13}, {"used": 14}, {"used": 14}, {"used": 15}, {"cap": 23})
        g.update(race="Terran", purchases=[{"tick": 12, "result": 1, "ability": 319}])
        self.assertNotIn("book", first_supply(g))
        plan = {"due": 4, "funded_slot": 8, "forecast": 16}
        g["opening_supply"] = plan
        self.assertEqual(first_supply(g)["book"], {
            **plan, "used_when_due": 14, "wait_for_funding_or_slot": 4,
            "order_delay": 4, "intervening_orders": [], "forecast_on_delivery": True,
        })
        g["purchases"].insert(0, {"tick": 8, "ability": 524, "result": 1})
        self.assertEqual(first_supply(g)["book"]["intervening_orders"], [{"tick": 8, "ability": 524}])
        g["opening_supply"] = dict(plan, forecast=12, funded_slot=None)
        book = first_supply(g)["book"]
        self.assertFalse(book["forecast_on_delivery"])
        self.assertIsNone(book["order_delay"])
        for invalid in ({"due": 9}, {"funded_slot": 0}, {"forecast": 20}):
            g["opening_supply"] = plan | invalid
            with self.assertRaises(ValueError):
                first_supply(g)

    def test_deadline_uses_the_opening_demand_and_the_accepted_provider(self):
        for race, worker, provider, hall in (
            ("Terran", 524, 319, 318),
            ("Protoss", 1006, 881, 880),
            ("Zerg", 1342, 1344, 1152),
        ):
            with self.subTest(race=race):
                g = host({}, {"minerals": 0}, {"used": 14}, {"used": 15}, {"cap": 23})
                g.update(race=race, purchases=[
                    {"tick": 0, "ability": worker, "result": 1},
                    {"tick": 4, "ability": provider, "result": 2},
                    {"tick": 8, "ability": provider, "result": 1},
                    {"tick": 12, "ability": worker, "result": 1},
                ])
                self.assertEqual(first_supply(g), {
                    "worker_ticks": [0, 12], "order_tick": 8, "used_at_order": 14,
                    "delivery_tick": 16, "lead": 8, "first_block_tick": 12,
                    "deadline": 4, "minerals_at_deadline": 0,
                })
                g["purchases"].append({"tick": 12, "ability": hall, "result": 1})
                self.assertIsNone(first_supply(g))

    def test_late_cap_is_not_an_opening_block_and_negative_time_has_no_bank(self):
        g = host({}, {}, {}, {"cap": 23}, {"used": 23, "cap": 23})
        g.update(race="Zerg", purchases=[{"tick": 4, "ability": 1344, "result": 1}])
        self.assertIsNone(first_supply(g)["deadline"])
        g["checkpoints"][1]["used"] = 15
        self.assertEqual(first_supply(g)["deadline"], -4)
        self.assertIsNone(first_supply(g)["minerals_at_deadline"])


class LastLarvaTest(unittest.TestCase):
    def setUp(self):
        # Lead 8 loops. Delivery at 20 if we use the last Larva at 12,
        # or 28 if we have to wait for the next one at 20.
        room = {"cap": 23}
        self.game = host(
            {},
            {},
            room,
            room | {"larva": 1, "minerals": 100, "pending_supply": True},
            room,
            room | {"larva": 1, "used": 23},
            room,
            room,
            room,
        )
        self.game.update(
            race="Zerg",
            purchases=[
                {"tick": 0, "ability": 1344, "result": 1},
                {"tick": 12, "ability": 1351, "result": 1},
            ],
        )
        self.frames = self.game["checkpoints"]

    def test_delivery_on_first_capped_tick_counts_even_with_pending_supply(self):
        result = last_larva(self.game)
        self.assertEqual((result["lead"], result["checked"]), (8, 1))
        (window,) = result["windows"]
        self.assertEqual((window["tick"], window["unit"]), (12, "Roach"))
        self.assertEqual((window["next_larva"], window["cap_tick"]), (20, 20))
        self.assertTrue(window["pending_supply"])
        self.assertFalse(window["staffed"])

    def test_late_order_and_equal_alternative_do_not_count(self):
        self.frames[5]["used"] = 12
        for index in (4, 7, 8):
            with self.subTest(index=index):
                self.frames[index]["used"] = 23
                self.assertEqual(last_larva(self.game)["windows"], [])
                self.frames[index]["used"] = 12

    def test_checks_affordability_single_larva_and_receipts(self):
        for change in ({"minerals": 99}, {"larva": 2}, {"larva": 0}):
            self.frames[3].update(larva=1, minerals=100)
            self.frames[3].update(change)
            self.assertEqual(last_larva(self.game)["checked"], 0)
        self.frames[3]["larva"] = 1
        self.game["purchases"][1]["result"] = 44
        self.assertEqual(last_larva(self.game)["checked"], 0)

    def test_incomplete_followup_and_ambiguous_first_delivery(self):
        self.frames[5]["larva"] = 0
        self.frames[7]["larva"] = 1
        self.assertEqual(last_larva(self.game)["checked"], 0)
        self.game["purchases"].append({"tick": 4, "ability": 1152, "result": 1})
        self.assertIsNone(last_larva(self.game))
        self.game["purchases"] = []
        self.assertIsNone(last_larva(self.game))


class MaxoutReviewTest(unittest.TestCase):
    def test_one_slot_wait_excludes_full_cap_orders_and_final_packing(self):
        ready = {"used": 107, "cap": 108, "minerals": 150, "idle_producers": 1}
        pending = ready | {"pending_supply": True}
        result = analyze(
            host(
                ready | {"minerals": 149},
                ready | {"idle_producers": 0},
                ready | {"army_ready": False},
                ready | {"used": 108},
                ready | {"used": 106},
                ready,
                pending,
                pending | {"idle_producers": 0, "larva": 1},
                pending,
                ready | {"used": 199, "cap": 200, "army_orders": 1},
                ready | {"used": 200, "cap": 200, "army_orders": 1},
            )
        )
        self.assertEqual(result["one_slot_army_wait"]["total_loops"], 12)
        self.assertEqual(result["one_slot_army_wait"]["pending_provider_loops"], 8)
        self.assertEqual(result["army_order_wait"]["total_loops"], 4)
        self.assertEqual(result["last_slot_wait"]["total_loops"], 4)
        self.assertEqual(
            result["last_slot_supply"], {"half_free_loops": None, "unknown_loops": 4}
        )

    def test_half_supply_wait_counts_only_measured_199_intervals(self):
        last = {"used": 199, "cap": 200}
        half = {"free_supply_halves": 1}
        result = analyze(
            host(
                {"used": 191, "cap": 192} | half,
                last | half,
                last | {"free_supply_halves": 2},
                last,
                last | half,
                {"used": 200, "cap": 200},
            )
        )
        self.assertEqual(result["last_slot_wait"]["total_loops"], 16)
        self.assertEqual(
            result["last_slot_supply"], {"half_free_loops": 8, "unknown_loops": 4}
        )
        self.assertTrue(result["clean"])
        result = analyze(host(last | {"free_supply_halves": 2}, last | half))
        self.assertEqual(
            result["last_slot_supply"], {"half_free_loops": 0, "unknown_loops": 0}
        )

    def test_opening_wait_tracks_actual_staffing_and_prerequisites(self):
        waiting = {
            "minerals": 400,
            "worker_slots": 1,
            "army_ready": False,
            "workers_wanted": 13,
            "workers_committed": 13,
        }
        result = analyze(
            host(
                waiting | {"workers_committed": 12},
                waiting,
                waiting | {"minerals": 650},
                waiting | {"army_ready": True},
                waiting | {"army_orders": 1},
                {},
            )
        )
        self.assertEqual(
            result["opening_idle_at_goal"],
            {
                "start": 4,
                "end": 12,
                "loops": 8,
                "worker_goal": 13,
                "peak_minerals": 650,
            },
        )

    def test_milestones_include_final_observation_and_skipped_values(self):
        result = analyze(
            host(
                {},
                {"used": 59, "cap": 80},
                {"used": 199, "cap": 200},
                {"used": 200, "cap": 200},
            )
        )
        self.assertEqual(result["first_cap_200"], 8)
        self.assertEqual(result["first_used_200"], 12)
        self.assertTrue(result["clean"])
        self.assertIsNone(result["supply_at_cap"]["first"])
        self.assertEqual(
            [(m["supply"], m["tick"]) for m in result["supply_milestones"]],
            [(20, 4), (40, 4), *((s, 8) for s in range(60, 181, 20)), (200, 12)],
        )

    def test_cap_exposure_survives_pending_provider_change(self):
        result = analyze(
            host(
                {"used": 15},
                {"used": 16, "pending_supply": True},
                {"used": 20, "cap": 23},
                {"used": 23, "cap": 23},
                {"used": 200, "cap": 200},
            )
        )
        self.assertEqual(
            result["supply_at_cap"],
            {
                "total_loops": 12,
                "first": {"used": 15, "cap": 15, "start": 0, "end": 8, "loops": 8},
                "longest": {"start": 0, "end": 8, "loops": 8},
                "pending_provider_loops": 4,
                "no_pending_provider_loops": 8,
            },
        )
        self.assertFalse(result["clean"])

    def test_first_cap_interval_and_clean_require_actual_maxout(self):
        result = analyze(
            host(
                {},
                {"used": 15, "cap": 15},
                {},
                {"used": 15, "cap": 15},
                {"used": 15, "cap": 15},
                {"used": 200, "cap": 200},
            )
        )
        self.assertEqual(
            result["supply_at_cap"]["first"],
            {"used": 15, "cap": 15, "start": 4, "end": 8, "loops": 4},
        )
        self.assertEqual(
            result["supply_at_cap"]["longest"], {"start": 12, "end": 20, "loops": 8}
        )
        self.assertFalse(result["clean"])
        incomplete = analyze(host({}, {"used": 199, "cap": 200}))
        self.assertEqual(incomplete["supply_at_cap"]["total_loops"], 0)
        self.assertFalse(incomplete["clean"])

    def test_army_wait_requires_eligibility_proxies_and_no_new_receipt(self):
        ready = {"minerals": 150, "idle_producers": 1}
        result = analyze(
            host(
                ready,
                ready | {"army_orders": 1},
                {"minerals": 150, "larva": 1, "army_orders": 1},
                {"minerals": 150, "larva": 1, "used": 14, "army_orders": 1},
                {"minerals": 149, "idle_producers": 1, "army_orders": 1},
                {
                    "minerals": 150,
                    "idle_producers": 1,
                    "army_ready": False,
                    "army_orders": 1,
                },
                ready | {"army_orders": 1},
            )
        )
        self.assertEqual(
            result["army_order_wait"],
            {"total_loops": 8, "longest": {"start": 4, "end": 12, "loops": 8}},
        )

    def test_flat_supply_split_and_first_meaningful_wait(self):
        plateau = {
            "minerals": 600,
            "capacity": "other_priority",
            "rush_active": True,
            "gas": 81,
        }
        result = analyze(
            host(
                {},
                *([plateau] * 30),
                {"used": 13, "minerals": 700},
                {"used": 13, "minerals": 800},
            )
        )
        self.assertEqual(
            result["longest_banked_flat_supply"],
            {"start": 4, "end": 124, "loops": 120, "used": 12, "peak_minerals": 600},
        )
        self.assertEqual(result["largest_bank"]["tick"], 128)
        self.assertIsNone(result["first_used_200"])
        wait = result["first_meaningful_wait"]
        self.assertEqual(wait["kind"], "banked_flat_supply")
        self.assertEqual(wait["context"]["gas"], 81)
        self.assertEqual(wait["capacity_loops"], {"other_priority": 120})
        self.assertEqual(wait["rush_active_loops"], 120)

    def test_worker_goal_split_excludes_receipts_and_lack_of_room(self):
        ready = {"worker_slots": 1, "minerals": 50, "worker_orders": 3}
        met = ready | {"workers_committed": 16}
        result = analyze(
            host(
                ready,
                ready,
                met,
                met,
                met | {"worker_orders": 4},
                ready | {"worker_orders": 4, "used": 15},
                ready | {"worker_orders": 4, "minerals": 49},
                ready | {"worker_orders": 4, "worker_slots": 0},
                ready | {"worker_orders": 4},
            )
        )
        self.assertEqual(
            result["worker_below_goal_wait"],
            {"total_loops": 8, "longest": {"start": 0, "end": 8, "loops": 8}},
        )
        self.assertEqual(
            result["worker_goal_met_wait"],
            {"total_loops": 8, "longest": {"start": 8, "end": 12, "loops": 4}},
        )

    def test_last_slot_wait_includes_interval_with_final_worker_receipt(self):
        stalled = {
            "used": 199,
            "cap": 200,
            "minerals": 640,
            "workers_committed": 16,
            "worker_slots": 4,
        }
        final_order = stalled | {"workers_wanted": 17}
        result = analyze(
            host(
                *([stalled] * 28),
                final_order,
                final_order | {"used": 200, "worker_orders": 1},
            )
        )
        self.assertEqual(
            result["last_slot_wait"],
            {"total_loops": 116, "longest": {"start": 0, "end": 116, "loops": 116}},
        )
        self.assertEqual(result["worker_goal_met_wait"]["total_loops"], 112)
        self.assertEqual(result["worker_below_goal_wait"]["total_loops"], 0)
        self.assertEqual(result["army_order_wait"]["total_loops"], 0)
        self.assertEqual(result["first_meaningful_wait"]["kind"], "last_slot_wait")
        self.assertEqual(
            result["first_meaningful_wait"]["context"]["workers_committed"], 16
        )
        self.assertEqual(
            result["first_meaningful_wait"]["context"]["workers_wanted"], 16
        )

    def test_capped_readiness_uses_basic_command_prices_and_counts_overlap_once(self):
        ready = {"used": 15, "idle_producers": 1, "worker_slots": 1}
        report = host(
            ready,
            ready | {"minerals": 100},
            ready | {"minerals": 100, "workers_committed": 16},
            ready | {"minerals": 49},
            ready | {"minerals": 100, "idle_producers": 0, "worker_slots": 0},
            ready | {"minerals": 100, "used": 200, "cap": 200},
            ready | {"minerals": 100},
        )
        for race, worker_only, both in (("Protoss", 4, 4), ("Terran", 0, 8)):
            with self.subTest(race=race):
                self.assertEqual(
                    production_readiness(report | {"race": race}),
                    {
                        "cap_army_only_loops": 4,
                        "cap_worker_only_loops": worker_only,
                        "cap_both_loops": both,
                        "cap_no_larva_loops": 0,
                        "room_no_larva_loops": 0,
                        "cap_ready_loops": 12,
                        "opening_cap_loops": 20,
                        "opening_cap_ready_loops": 12,
                        "later_cap_loops": 0,
                        "later_cap_ready_loops": 0,
                    },
                )

    def test_zerg_larva_wait_tracks_room_separately_from_cap(self):
        report = host(
            {"used": 15},
            {},
            {"army_ready": False},
            {"army_ready": False, "workers_committed": 16},
            {"minerals": 49},
            {"larva": 1, "idle_producers": 1},
            {"used": 15, "larva": 1, "idle_producers": 1, "worker_slots": 1},
            {"used": 199, "cap": 200},
            {"used": 200, "cap": 200},
        )
        self.assertEqual(
            production_readiness(report | {"race": "Zerg"}),
            {
                "cap_army_only_loops": 0,
                "cap_worker_only_loops": 0,
                "cap_both_loops": 4,
                "cap_no_larva_loops": 4,
                "room_no_larva_loops": 12,
                "cap_ready_loops": 4,
                "opening_cap_loops": 8,
                "opening_cap_ready_loops": 4,
                "later_cap_loops": 0,
                "later_cap_ready_loops": 0,
            },
        )

    def test_first_capacity_gain_splits_blocks_even_if_supply_drops_again(self):
        start = {"cap": 14, "used": 14, "worker_slots": 1}
        report = host(
            start | {"pending_supply": True},
            start | {"larva": 1},
            {"used": 22, "cap": 22, "larva": 1, "idle_producers": 1},
            start,
            start | {"larva": 1},
            {"used": 200, "cap": 200},
        )
        counts = production_readiness(report | {"race": "Zerg"})
        self.assertEqual(counts["opening_cap_loops"], 8)
        self.assertEqual(counts["opening_cap_ready_loops"], 4)
        self.assertEqual(counts["later_cap_loops"], 12)
        self.assertEqual(counts["later_cap_ready_loops"], 8)
        self.assertEqual(counts["cap_ready_loops"], 12)
        self.assertEqual(analyze(report)["supply_at_cap"]["total_loops"], 20)

    def test_invalid_cadence_or_truncated_end(self):
        report = host({}, {})
        for end in (0, 8):
            with (
                self.subTest(end=end),
                self.assertRaisesRegex(ValueError, "four loops"),
            ):
                analyze(report | {"end_tick": end})
        report["checkpoints"][1]["tick"] = 8
        with self.assertRaisesRegex(ValueError, "four loops"):
            analyze(report | {"end_tick": 8})


if __name__ == "__main__":
    unittest.main()
