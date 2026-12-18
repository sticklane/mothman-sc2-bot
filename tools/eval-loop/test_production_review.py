import hashlib
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from decision_mining import economy, extract
from decision_recovery import local_losses
from play_review import parse
from production_review import (
    analyze,
    army_change,
    attach_orders,
    attach_splash,
    cached_reports,
    defense_context,
    hall_losses,
    low_income_runs,
    production_window,
    reconcile,
    record_income,
    situation_index,
    timeline,
    transport_losses,
    turning_points,
    verify_combat_contacts,
    verify_losses,
    verify_periods,
    verify_worker_contacts,
    worst_worker_interval,
)
from situations import WINDOW


class ProductionReviewTests(unittest.TestCase):
    def test_warped_passengers_survive_structure_normalization(self):
        events = []
        for idx, name in enumerate((b"WarpPrism", b"HighTemplar", b"Pylon", b"Adept"), 1):
            identity = dict(m_unitTagIndex=idx, m_unitTagRecycle=1, m_x=9, m_y=7)
            start = "SUnitBornEvent" if idx == 1 else "SUnitInitEvent"
            events.append(dict(_event=start, _gameloop=1, m_unitTypeName=name,
                               m_controlPlayerId=1, **identity))
            if idx != 1:
                events.append(dict(_event="SUnitDoneEvent", _gameloop=3, **identity))
            events.append(dict(_event="SUnitDiedEvent", _gameloop=50, m_killerPlayerId=2,
                               m_killerUnitTagIndex=999 if idx in (1, 4) else None, **identity))
        with patch("play_review._replay_tools") as tools:
            tools.return_value.decode_versioned.return_value = ({}, 0)
            protocol = tools.return_value.StdlibS2Protocol
            protocol.decode_replay_header.return_value = {
                "m_version": {"m_baseBuild": 75689}, "m_elapsedGameLoops": WINDOW,
            }
            protocol.decode_replay_details.return_value = {
                "m_title": b"Map", "m_playerList": [
                    {"m_observe": 0, "m_name": name, "m_result": 0} for name in ("A", "B")
                ],
            }
            protocol.decode_replay_tracker_events.return_value = sorted(
                events, key=lambda e: e["_gameloop"])
            game = parse("test")
        losses = transport_losses(game, 1, [{"start": 0}])
        self.assertEqual(losses[0]["possible"], {"HighTemplar": 1})

    def test_following_losses_are_distinct_from_passengers(self):
        game = dict(kills=[
            [671, 1, "Medivac", 9, 7, "Stalker", False],
            [671, 1, "Ghost", 9, 7, "", False],
            [672, 2, "Probe", 9, 7, "Marine", False],
            [673, 1, "SCV", 9, 8, "Stalker", False],
            [674, 1, "Bunker", 9, 7, "Stalker", True],
            [715, 1, "Marine", 9, 7, "Stalker", False],
            [716, 1, "Marine", 9, 7, "Stalker", False],
        ], untagged_losses=[[671, 1, "Ghost", 9, 7]])
        periods = [{"start": 0}, {"start": 30}]
        ship, = transport_losses(game, 1, periods)
        self.assertEqual(ship["possible"], {"Ghost": 1})
        self.assertEqual(ship["subsequent"], [dict(tick=715, unit="Marine", killer="Stalker")])
        game["kills"].append([671, 1, "Medivac", 9, 7, "Stalker", False])
        self.assertFalse(any(s["subsequent"] for s in transport_losses(game, 1, periods)))

    def test_transport_candidates_require_one_ship_same_side_loop_and_tile(self):
        game = dict(
            kills=[
                [671, 1, "WarpPrism", 9, 7, "Stalker", False],
                [671, 2, "Medivac", 9, 7, "VikingFighter", False],
                [672, 1, "OverlordTransport", 9, 7, "", False],
                [672, 1, "OverlordTransport", 9, 7, "", False],
                [1344, 1, "Medivac", 8, 7, "MissileTurret", False],
            ],
            untagged_losses=[
                [671, 1, "HighTemplar", 9, 7],
                [671, 1, "HighTemplar", 9, 7],
                [671, 1, "Probe", 9, 8],
                [671, 2, "Marine", 9, 7],
                [672, 1, "Drone", 9, 7],
                [671, 1, "WarpPrism", 9, 7],
            ],
        )
        periods = [{"start": 0}, {"start": 30}]
        ours = transport_losses(game, 1, periods)
        self.assertEqual([s["period"] for s in ours], [0, 30, 30, 30])
        self.assertEqual([s["possible"] for s in ours], [{"HighTemplar": 2}, {}, {}, {}])
        self.assertEqual(ours[-1]["killer"], "MissileTurret")
        self.assertEqual(transport_losses(game, 2, periods)[0]["possible"], {"Marine": 1})

    def test_worst_worker_interval_uses_only_earlier_halls_and_known_scores(self):
        periods = [
            dict(start=t, end=min(t + 30, 164), before=[[t, 40, 100 + t], [t, 50, 200]],
                 workers=[{}, {"Marine": 18}], bases=[[], ["Nexus"]])
            for t in range(0, 165, 30)
        ]
        periods[0]["before"] = [None, None]
        periods[0]["friendly"] = [{"Probe": 30}, {}]
        self.assertIsNone(worst_worker_interval(periods))
        periods[1]["bases"][0].append("Nexus")
        periods[4]["bases"][0].append("Nexus")
        periods[4]["workers"][0] = {"Thor": 7, "Ghost": 8}
        periods[5]["workers"][0] = {"Marine": 15}
        self.assertEqual(worst_worker_interval(periods), {
            "start": 120, "end": 150, "lost": 15, "prior_bases": 1,
            "gaps": {60: -40, 30: -10, 0: 20},
        })
        periods[5]["workers"][0]["Marine"] += 1
        worst = worst_worker_interval(periods)
        self.assertEqual((worst["end"], worst["prior_bases"], worst["gaps"][120]), (164, 2, -70))

    def test_long_worker_history_preserves_early_army_lead(self):
        periods = [
            dict(start=t, end=t + 30, before=[[t, 40, 600 - t], [t, 50, 500]],
                 workers=[{}, {}], bases=[[], []])
            for t in range(0, 481, 30)
        ]
        periods[-1]["workers"][0] = {"Marine": 4}
        self.assertEqual(worst_worker_interval(periods)["gaps"],
                         {480: 100, 360: -20, 240: -140, 120: -260, 60: -320, 30: -350, 0: -380})

    def test_splash_stays_separate_across_sides_and_interval_boundaries(self):
        # 5208077 had two distinct groups of Probe deaths in one interval.
        report = [[], ["Disruptor"], [
            [WINDOW - 1, 2, "Probe", 3, 4, "Disruptor", "9.2", "1.1", 0],
            [WINDOW, 2, "Probe", 4, 5, "Disruptor", "9.2", "2.1", 2],
            [WINDOW, 2, "Stalker", 5, 6, "Disruptor", "9.2", "3.1", 2],
            [WINDOW, 2, "Probe", 5, 6, "Disruptor", "8.1", "4.2", 0],
        ]]
        data = {"summary": {"losses": 1}, "periods": [{"start": 0}, {"start": 30}]}
        attach_splash(data, 2, report)
        self.assertEqual(data["summary"]["losses"], 1)
        self.assertEqual(data["summary"]["friendly_losses"], 4)
        self.assertEqual(data["summary"]["friendly_workers"], 3)
        self.assertEqual([(s["start"], len(s["casualties"]), s["enemy"])
                          for s in data["splash"]], [(0, 1, 0), (30, 2, 2), (30, 1, 0)])
        self.assertEqual(data["periods"][1]["friendly"], [{"Probe": 2, "Stalker": 1}, {}])
        attach_splash(data, 1, report)
        self.assertEqual(data["summary"]["friendly_workers"], 0)
        self.assertEqual(data["splash"], [])
        self.assertEqual(data["periods"][0]["friendly"], [{}, {"Probe": 1}])
        report[2].append(report[2][0])
        with self.assertRaisesRegex(ValueError, "Duplicate friendly casualty"):
            attach_splash(data, 1, report)

    def test_opposing_multikills_are_not_extra_losses_or_friendly_fire(self):
        groups = [
            dict(tick=WINDOW, killer=1, weapon="Disruptor", source="9.2",
                 casualties=[["Probe", f"{i}.1", 3, 4] for i in range(12)]),
            dict(tick=WINDOW - 1, killer=2, weapon="Baneling", source="11.2",
                 casualties=[["Marine", "12.2", 5, 7], ["SCV", "13.2", 6, 7]]),
        ]
        data = {"summary": {"losses": 12}, "periods": [{"start": 0}, {"start": 30}]}
        for side, lost, killed in [(2, 12, 1), (1, 1, 12)]:
            attach_splash(data, side, [[], [], []], groups)
            self.assertEqual(data["summary"]["losses"], 12)
            self.assertEqual(data["summary"]["friendly_losses"], 0)
            self.assertEqual(data["splash"], [])
            self.assertEqual(data["summary"]["multikill_workers_lost"], lost)
            self.assertEqual(data["summary"]["multikill_workers_killed"], killed)
            self.assertEqual([g["start"] for g in data["combat_splash"]], [30, 0])
            self.assertEqual([g["ours"] for g in data["combat_splash"]], [side == 1, side == 2])
        self.assertNotIn("ours", groups[0])

    def test_relocated_orbital_anchors_defense_only_after_grounded_sighting(self):
        # 5207675. A CC built at (125,57) lifted at 5589. Tracker positions
        # confirm an Orbital at (95,50) before the expansion fell at 19040.
        game = {
            "bases": {},
            "buildings": [[2876, 1, "CommandCenter", 125, 57, 4476, 19040, 250]],
            "hall_moves": [[5589, 1, 250, None, None]],
            "positions": [[5400, 2, "Roach", 125, 57, 11],
                          [12480, 2, "Roach", 95, 50, 11],
                          [12480, 1, "OrbitalCommand", 95, 50, 250],
                          [18960, 2, "Roach", 95, 50, 11]],
            "kills": [[5590, 1, "SCV", 125, 57, "Roach", False],
                      [12200, 1, "SCV", 95, 50, "Roach", False],
                      [19040, 1, "OrbitalCommand", 95, 50, "Roach", True]]
            + [[19041, 1, "SCV", 95, 50, "Roach", False]] * 9
            + [[19664, 1, "SCV", 125, 57, "Roach", False]],
            "upgrades": [],
        }
        row = {"sec": 1008, "us": [], "them": [], "deaths": []}
        records = list(extract(game, full_game=True))
        periods = timeline(row, game, 1, records)
        self.assertEqual(verify_combat_contacts(periods, game, 1), len(game["kills"]))
        self.assertEqual(verify_worker_contacts(periods, game, 1), 12)
        self.assertEqual([(t, x, y, c["role"]) for s, t, x, y, c, _ in records if s == 1], [
            (5400, 125, 57, "defend"), (5590, 125, 57, "field"),
            (12200, 95, 50, "field"), (12480, 95, 50, "defend"),
            (18960, 95, 50, "defend"), (19664, 125, 57, "field"),
        ])
        self.assertEqual([c["role"] for s, t, _, _, c, _ in records if s == 2 and t == 18960],
                         ["raid"])
        defense = defense_context(periods, row)["expansion"]
        self.assertEqual((defense["tick"], defense["total"]), (18960, 9))
        self.assertEqual(len(local_losses(game)[1, 95, 50]), 9)

    def test_simultaneous_fights_preserve_exact_losses_and_separate_future_evidence(self):
        game = {
            "bases": {}, "buildings": [], "positions": [],
            "kills": [[100, 2, "Adept", 12, 12, "Marine", False]] * 2
            + [[100, 1, "Marine", 80, 80, "Adept", False],
               [101, 1, "Marauder", 13, 13, "Adept", False]],
        }
        for player in (1, 2):
            contacts = [
                {"tick": t, "context": ctx, "outcome": outcome}
                for side, t, _, _, ctx, outcome in extract(game, full_game=True)
                if player == side
            ]
            self.assertEqual(len(contacts), 2)
            periods = [{"contacts": contacts}]
            self.assertEqual(verify_combat_contacts(periods, game, player), 4)
            contact = contacts[0]
            later = contact["outcome"]["losses"][player - 1].pop()
            self.assertEqual(later, [101, "Marauder", 13, 13, "Adept"])
            with self.assertRaisesRegex(ValueError, "1 missing"):
                verify_combat_contacts(periods, game, player)
            contact["context"]["losses"][player - 1].append(later)
            with self.assertRaisesRegex(ValueError, "Misplaced"):
                verify_combat_contacts(periods, game, player)

    def test_cache_requires_complete_evidence_and_repairs_rendered_reports(self):
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            players = {"A": {}, "B": {}}
            cached = []
            for side, name in enumerate(players, 1):
                payload = ('["' + name + '"]').encode()
                key = f"7-{side}"
                (folder / (key + ".json")).write_bytes(payload)
                cached.append({"name": name, "key": key, "stamp": "same",
                                   "report_sha": hashlib.sha256(payload).hexdigest()})

            def reusable(rows):
                return cached_reports(folder, "report /*DATA*/", "same", players, rows)

            self.assertFalse(reusable(cached[:1]))
            self.assertFalse(reusable(cached[:1] * 2))
            self.assertFalse(reusable([cached[0], dict(cached[1], command_error="failed")]))
            self.assertTrue(reusable(cached))
            page = folder / "7-2.html"
            page.write_text("truncated")
            self.assertTrue(reusable(cached))
            self.assertEqual(page.read_text(), 'report ["B"]')
            (folder / "7-1.json").write_bytes(b"{}")
            self.assertFalse(reusable(cached))

    def test_combat_evidence_matches_both_sides_including_simultaneous_kills(self):
        drone = [30, True, "Drone", "Baneling", 3, 4]
        row = {"deaths": [drone, drone, [30, False, "Roach", "?", 2, 4],
                          [30, False, "Interceptor", "Hydralisk", 2, 4]]}
        loss = [WINDOW, 2, "Drone", 3, 4, "Baneling", False]
        enemy = [WINDOW, 1, "Roach", 2, 4, "", False]
        self.assertEqual(verify_losses(row, {"kills": [enemy, loss, loss]}, 2), 3)
        for records in ([enemy, loss], [enemy, enemy, loss, loss],
                        [enemy, loss, [*loss[:5], "", False]]):
            with self.assertRaisesRegex(ValueError, f"from loop {WINDOW}"):
                verify_losses(row, {"kills": records}, 2)
        with self.assertRaisesRegex(ValueError, "Combat evidence mismatch"):
            verify_losses(row, {"kills": [enemy, loss, loss]}, 1)

    def test_mineral_slowdown_hidden_by_gas_and_separate_by_player(self):
        streams = {1: [], 2: []}
        record_income({"_event": "SUnitBornEvent"}, streams)
        for t in range(21, 57, 7):
            for side, minerals in ((1, 600), (2, 720)):
                record_income({
                    "_event": "NNet.Replay.Tracker.SPlayerStatsEvent",
                    "_gameloop": round(t * 22.4),
                    "m_playerId": side,
                    "m_stats": {
                        "m_scoreValueWorkersActiveCount": 30,
                        "m_scoreValueMineralsCollectionRate": minerals,
                        "m_scoreValueVespeneCollectionRate": 450,
                    },
                }, streams)
        row = {"us": [[t, w, 0, 0, 0, 0, 0, 0, {"rate": m + g}]
                      for t, w, m, g in streams[1]], "deaths": []}
        game = {"buildings": []}
        self.assertFalse(list(low_income_runs(row, game, 1)))
        self.assertFalse(list(low_income_runs(row, game, 2, mineral_samples=streams[2])))
        samples = streams[1]
        run, = low_income_runs(row, game, 1, mineral_samples=samples + [samples[-1]])
        self.assertEqual((run["samples"], run["rate"], run["minerals"], run["gas"]), (6, 20, 600, 450))
        for middle in ([], [streams[2][2]], [(samples[2][0], 23, 0, 400)]):
            broken = samples[:2] + middle + samples[3:]
            self.assertFalse(list(low_income_runs(row, game, 1, mineral_samples=broken)))

    def test_zero_income_after_evacuation_survives_a_drop_below_24_workers(self):
        def sample(t, workers, rate):
            return [t, workers, 0, 0, 0, 0, 0, 0, {"rate": rate}]

        def runs(samples):
            return list(low_income_runs({"us": samples, "deaths": []}, {"buildings": []}, 1))

        survivors = [sample(t, 20, 0) for t in range(14, 50, 7)]
        self.assertEqual(runs(survivors)[0]["zero_samples"], 6)
        start = [sample(0, 46, 300), sample(7, 26, 100)]
        run, = runs(start + survivors + [sample(56, 20, 700)])
        self.assertEqual((run["start"], run["end"], run["workers"]), (0, 49, [46, 20]))
        self.assertEqual(run["zero_samples"], 6)
        for middle in (sample(28, 0, 0), sample(28, 20, 1), sample(28, 20, -1), [28, 20]):
            self.assertEqual(runs(survivors[:2] + [middle] + survivors[3:]), [])

    def test_low_income_spans_periods_and_counts_only_our_losses_in_the_run(self):
        def sample(t, rate=600, workers=30):
            return [t, workers, 0, 0, 0, 0, 0, 0, {"rate": rate}]

        stats = [sample(t) for t in range(21, 57, 7)]
        row = {
            "us": stats,
            "deaths": [(20, True, "SCV"), (21, True, "SCV"), (30, False, "Drone"),
                       (56, True, "OrbitalCommand")],
        }
        game = {"buildings": [
            [0, 1, "CommandCenter", 0, 0, 0, None],
            [0, 2, "Hatchery", 0, 0, 0, None],
            [0, 1, "CommandCenter", 0, 0, None, 450],
            [450, 1, "CommandCenter", 0, 0, 1120, None],
            [450, 2, "Hatchery", 0, 0, 1120, None],
        ]}
        self.assertEqual(list(low_income_runs(row, game, 1)), [
            {"start": 21, "end": 56, "samples": 6, "zero_samples": 0, "workers": [30, 30], "rate": 20, "lost": 1, "bases": 1,
                 "ready": 1, "pending": 1, "completed": [50]}
        ])
        for middle in ([], [sample(35, 960)], [sample(35, workers=23)], [[35, 30]]):
            row["us"] = stats[:2] + middle + stats[3:]
            self.assertEqual(list(low_income_runs(row, game, 1)), [])
        row["us"] = stats + [sample(63, 960)] + [sample(t+49) for t, *_ in stats]
        self.assertEqual([r["start"] for r in low_income_runs(row, game, 1)], [21, 70])

    def test_army_changes_use_current_army_and_losses_from_the_same_side(self):
        def sample(workers, active, current, lost):
            scores = {"current": current, "lost": lost, "training": 125, "rate": 600}
            return [0, workers, active, 0, 0, 0, 0, 0, scores]

        before = [sample(42, 100, 400, 650), sample(40, 500, 500, 250)]
        after = [sample(48, 75, 300, 950), sample(39, 850, 850, 300)]
        self.assertEqual(
            army_change(before, after),
            [
                {
                    "investment": 200,
                    "lost": 300,
                    "workers": 6,
                    "training": 125,
                    "rate": 600,
                },
                {
                    "investment": 400,
                    "lost": 50,
                    "workers": -1,
                    "training": 125,
                    "rate": 600,
                },
            ],
        )
        self.assertIsNone(army_change([None, before[1]], after))
        self.assertIsNone(army_change([s[:8] for s in before], after))

    def test_production_accounts_for_queues_and_only_samples_inside_window(self):
        def sample(t, current, training, used, cap, bank):
            scores = {
                "current": current,
                "training": training,
                "lost": 100,
                "rate": 2 * bank,
                "economy": 50 + t,
                "technology": 100 - t,
            }
            return [t, 20, current, bank, 75, used, cap, 0, scores]

        stats = [
            sample(10, 100, 300, 40, 40, 5),
            sample(20, 400, 0, 200, 200, 25),
            sample(30, 400, 50, 42, 42, 75),
            sample(31, 800, 150, 42, 42, 1000),
        ]
        row = {"us": stats, "them": [stats[0], stats[1]]}
        ours, theirs = production_window(row, 10, 30)
        self.assertEqual(ours["investment"], 300)
        self.assertEqual((ours["committed"], theirs["committed"]), (50, 0))
        self.assertEqual((ours["economy"], ours["technology"]), (20, -20))
        self.assertEqual((ours["bank_change"], ours["income"]), (70, 100))
        self.assertEqual((ours["minerals"], ours["gas"]), (50, 75))
        self.assertEqual((ours["samples"], ours["empty"], ours["capped"]), (2, 1, 1))
        self.assertEqual((theirs["samples"], theirs["capped"]), (1, 0))
        self.assertIsNone(production_window(row, 20, 30))
        self.assertIsNone(production_window(row, 0, 30))
        stats[0][0] = 5 / 112
        opening, _ = production_window(row, 0, 30)
        self.assertEqual(opening, ours)

    def test_defense_uses_first_costly_contact_and_only_prior_samples(self):
        def contact(role, site, tick, lost):
            return {
                "context": {"role": role, "site": site, "threat": "Marine"},
                "tick": tick,
                "outcome": {"worker": [lost, 7]},
            }

        periods = [
            {"start": n * 30, "before": [[0, 1, n * 100], [0, 1, 300]], "contacts": []}
            for n in range(6)
        ]
        periods[0]["contacts"] = [
            contact("raid", "main", 1, 6),
            contact("defend", "main", 2, 4),
            contact("defend", "expansion", 3, 5),
        ]
        periods[2]["before"][1] = None
        periods[4]["contacts"] = [
            contact("defend", "main", 2700, 5),
            contact("defend", "main", 2720, 18),
        ]
        result = defense_context(periods, {"us": [], "them": []})
        self.assertEqual(result["expansion"]["gaps"], {0: -300})
        self.assertEqual(result["main"]["gaps"], {120: -300, 30: 0, 0: 100})
        self.assertEqual(result["main"]["tick"], 2700)
        self.assertEqual(result["main"]["killers"], {"Unknown": 5})
        self.assertEqual(result["main"]["credited"], 0)

    def test_first_blast_can_qualify_a_defense_without_later_losses(self):
        # 5209141, expansion at loop 14528. Seven Probes died in one blast.
        game = {
            "bases": {},
            "buildings": [[1020, 2, "Nexus", 65, 30, 2400, None, 1]],
            "positions": [],
            "kills": [[14528, 2, "Probe", 65, 30, "WidowMineBurrowed", False]] * 7
            + [[17475, 2, "Probe", 65, 30, "Marine", False]] * 6,
        }
        records = list(extract(game, full_game=True))
        contacts = [
            {"tick": t, "context": c, "outcome": y}
            for side, t, _, _, c, y in records if side == 2
        ]
        periods = [{"start": 630, "before": [None, None], "contacts": contacts}]
        defense = defense_context(periods, {})["expansion"]
        self.assertEqual(defense["tick"], 14528)
        self.assertEqual(defense["threat"], "WidowMine")
        self.assertEqual(defense["total"], 7)
        self.assertEqual(defense["initial_killers"], {"WidowMineBurrowed": 7})
        self.assertEqual((defense["lost"], defense["credited"]), (0, 0))
        self.assertEqual(records[0][4]["initialWorkerKillers"], [{}, {"WidowMineBurrowed": 7}])

    def test_defense_keeps_first_tick_separate_from_follow_up_kills(self):
        game = {
            "bases": {},
            "buildings": [[0, 1, "Nexus", 20, 20, 0, None, 1]],
            "positions": [],
            "kills": [[100, 1, "Probe", 20, 20, "Marine", False],
                      [100, 2, "SCV", 21, 20, "Zealot", False]],
        }

        def review():
            _, tick, _, _, ctx, outcome = next(extract(game, full_game=True))
            contact = {"tick": tick, "context": ctx, "outcome": outcome}
            periods = [{"start": 0, "before": [None, None], "contacts": [contact]}]
            return ctx, defense_context(periods, {})

        before, defenses = review()
        self.assertFalse(defenses)
        self.assertEqual(before["initialWorkerKillers"], [{"Marine": 1}, {"Zealot": 1}])
        game["kills"].extend([[101, 1, "Probe", 21, 20, "Marauder", False]] * 4)
        after, defenses = review()
        self.assertEqual(before, after)
        defense = defenses["main"]
        self.assertEqual((defense["initial"], defense["lost"], defense["total"]), (1, 4, 5))
        self.assertEqual(defense["killers"], {"Marauder": 4})
        self.assertEqual(defense["credited"], 0)

    def test_worker_attribution_checks_both_sides_and_exact_game_loops(self):
        game = {"kills": [[100, 1, "Drone", 0, 0, "", False],
                          [101, 2, "Probe", 0, 1, "Zergling", False]]}
        later = [1, "Zergling"]
        contact = {
            "tick": 100,
            "context": {"role": "defend", "hit": 1,
                        "initialWorkerKillers": [{"Unknown": 1}, {}]},
            "outcome": {"worker": [0, 1], "workerHits": [[], [later]]},
        }
        periods = [{"contacts": [contact]}]
        self.assertEqual(verify_worker_contacts(periods, game, 1), 2)
        for records in ([], [contact, contact]):
            with self.assertRaisesRegex(ValueError, "Worker attribution mismatch"):
                verify_worker_contacts([{"contacts": records}], game, 1)
        with self.assertRaisesRegex(ValueError, "Worker attribution mismatch"):
            verify_worker_contacts(periods, game, 2)
        for offset in (0, -1, WINDOW):
            later[0] = offset
            with self.assertRaisesRegex(ValueError, "Invalid worker loss offset"):
                verify_worker_contacts(periods, game, 1)
        later[0] = 2
        with self.assertRaisesRegex(ValueError, "Worker attribution mismatch from loop 101"):
            verify_worker_contacts(periods, game, 1)

    def test_defense_distinguishes_scout_from_later_local_killers(self):
        # 5209222 at the expansion. The encounter crosses the 480s boundary.
        hits = [[107, "Zergling"], [133, "Zergling"], [177, "Zergling"],
                [219, "Roach"], [387, "Ravager"]]
        contact = {
            "context": {"role": "defend", "site": "expansion", "threat": "Changeling"},
            "tick": 10533,
            "outcome": {"worker": [5, 1], "workerHits": [hits, [[86, "Drone"]]]},
        }
        periods = [{"start": 450, "before": [None, None], "contacts": [contact]}]
        defense = defense_context(periods, {})["expansion"]
        self.assertEqual(defense["threat"], "Changeling")
        self.assertEqual(defense["killers"], {"Zergling": 3, "Roach": 1, "Ravager": 1})
        self.assertEqual(defense["credited"], 0)
        self.assertEqual(sum(defense["killers"].values()), defense["lost"])

    def test_defense_matches_unit_modes_and_preserves_unknown_credit(self):
        hits = [[1, "SiegeTankSieged"], [1, "SiegeTank"], [5, None], [10, "Marine"]]
        contact = {
            "context": {"role": "defend", "site": "main", "threat": "SiegeTank"},
            "tick": 200,
            "outcome": {"worker": [5, 0], "workerHits": [hits, []]},
        }
        periods = [{"start": 0, "before": [None, None], "contacts": [contact]}]
        defense = defense_context(periods, {})["main"]
        self.assertEqual(defense["killers"], {
            "SiegeTank": 1, "SiegeTankSieged": 1, "Marine": 1, "Unknown": 2
        })
        self.assertEqual(defense["credited"], 2)
        contact["context"]["threat"] = "Unknown"
        self.assertEqual(defense_context(periods, {})["main"]["credited"], 0)
        hits.extend([[11, "Marine"], [13, "Marine"]])
        with self.assertRaisesRegex(ValueError, "Excess worker kill records"):
            defense_context(periods, {})

    def test_repeated_contacts_share_one_result_but_keep_every_link(self):
        ctx = {"role": "defend", "site": "main", "threat": "Marine"}
        other = dict(ctx, site="expansion")
        contacts = [
            {"context": ctx, "tick": 10},
            {"context": other, "tick": 10},
        ]
        periods = [
            {"start": 0, "contacts": contacts},
            {"start": 30, "contacts": [{"context": ctx, "tick": 700}]},
        ]
        self.assertEqual(
            situation_index(periods),
            [
                dict(ctx, visits=[[0, 0, 10], [30, 0, 700]]),
                dict(other, visits=[[0, 1, 10]]),
            ],
        )

    def test_missing_or_duplicate_economy_sample_cannot_pass_review(self):
        sample = {"tick": 0, "context": {"role": "economy"}}
        periods = [{"start": 0, "end": 30, "contacts": [sample]}]
        verify_periods(periods, 30)
        with self.assertRaisesRegex(ValueError, "Incomplete timeline"):
            verify_periods(periods, 31)
        for contacts in [[], [sample, sample], [dict(sample, tick=1)]]:
            periods[0]["contacts"] = contacts
            with self.assertRaisesRegex(ValueError, "economy"):
                verify_periods(periods, 30)

    def test_shared_move_requires_an_existing_hall_and_counts_bursts_once(self):
        game = {
            "buildings": [
                [0, 1, "Nexus", 1, 2, 0, 100],
                [12, 1, "Nexus", 5, 6, None, None],
                [0, 2, "Hatchery", 20, 22, 0, None],
            ]
        }
        move = {"ability": "Move", "victims": 5}
        data = {"summary": {}}
        attach_orders(
            data,
            game,
            1,
            [
                {"orders": [dict(move, tick=10), dict(move, tick=15)]},
                {"orders": [dict(move, tick=100)]},
                {"orders": [dict(move, tick=30, victims=4)]},
                {"orders": [dict(move, tick=30, ability="Smart")]},
            ],
        )
        self.assertEqual(data["summary"], {
            "bursts": 4, "shared_moves": 1, "move_losses": 0, "move_losses_minute_left": 0,
        })
        self.assertEqual(data["worker_orders"][1]["orders"][0]["halls"], 0)

    def test_time_remaining_uses_burst_end_even_after_last_hall_falls(self):
        data = {"summary": {}}
        game = {"buildings": [], "end": 1800}
        bursts = [
            {"orders": [], "end": 456, "move_losses": [{"tag": 1}, {"tag": 2}]},
            {"orders": [], "end": 457, "move_losses": [{"tag": 3}]},
        ]
        attach_orders(data, game, 1, bursts)
        self.assertEqual([b["remaining"] for b in bursts], [60, 59])
        self.assertEqual(data["summary"]["move_losses"], 3)
        self.assertEqual(data["summary"]["move_losses_minute_left"], 2)

    def test_header_preserves_final_fractional_second(self):
        game = {"end": 2 * WINDOW + 1, "buildings": [], "upgrades": []}
        row = {"sec": 60, "us": [], "them": [], "deaths": []}
        last = timeline(row, game, 1, [(1, 2 * WINDOW, None, None, {}, {})])[-1]
        self.assertEqual((last["start"], last["end"]), (60, 61))
        self.assertEqual(len(last["contacts"]), 1)
        game["end"] -= 1
        self.assertEqual(len(timeline(row, game, 1, [])), 2)

    def test_rounded_seconds_cannot_create_a_false_burst(self):
        ticks = [19615, 19670, 19720, 19810, 19850, 20026, 20040, 20100, 20140, 20250]
        row = {"deaths": [[t * 5 / 112, True, "Probe", "Reaper"] for t in ticks]}
        (point,) = turning_points(row, [])
        self.assertEqual(point["time"], 20026 * 5 / 112)
        self.assertEqual(point["sources"], {"Reaper": 5})

    def test_duplicate_cannot_mask_missing_mirror_side(self):
        expected = [[11, "Mothman-X"], [11, "Mothman-P"]]
        one = {"id": 11, "name": "Mothman-X"}
        two = {"id": 11, "name": "Mothman-P"}
        self.assertEqual(reconcile(expected, [two, one]), [])
        self.assertEqual(
            reconcile(expected, [two, one], [dict(two, status="unfinished")]),
            [dict(two, status="Previously finished, now unfinished in feed")],
        )
        self.assertEqual(
            reconcile(expected, [one, one]),
            [dict(two, status="missing"), dict(one, status="unexpected")],
        )

    def test_full_game_covers_opening_and_late_recovery(self):
        late = 25 * WINDOW
        game = {
            "end": late + 100,
            "born": [[late + 20, 1, "Probe", 20, 20, 2]],
            "kills": [[late - 7, 1, "Probe", 20, 20, "Reaper", False]],
            "buildings": [[late + 1, 1, "Nexus", 50, 20, None, None, 1]],
        }
        self.assertEqual(list(economy(game, 1))[-1][1], 20 * WINDOW)
        decisions = list(economy(game, 1, full_game=True))
        self.assertEqual([r[1] for r in decisions], list(range(0, game["end"], WINDOW)))
        context, outcome = decisions[-1][-2:]
        self.assertEqual(context["lost"], 1)
        self.assertEqual((outcome["workers"], outcome["expansions"]), (1, 1))

    def test_two_sides_and_boundary_losses(self):
        row = {
            "sec": 60,
            "us": [[0, 12], [31, 20]],
            "them": [[5, 14]],
            "deaths": [
                [29, True, "Probe", "Reaper", 1, 2],
                [30, False, "Drone", "Adept", 3, 4],
                [60, True, "Nexus", "Stalker", 5, 6],
            ],
        }
        game = {
            "buildings": [[0, 2, "Nexus"], [672, 1, "Hatchery"]],
            "upgrades": [[672, 2, "Blink"]],
        }
        first, last = timeline(
            row, game, 2, [(1, 672, 3, 4, {}, {}), (2, 672, 5, 6, {}, {})]
        )
        self.assertEqual(first["workers"], [{"Reaper": 1}, {}])
        self.assertEqual(last["workers"], [{}, {"Adept": 1}])
        self.assertEqual(last["before"], [[0, 12], [5, 14]])
        self.assertEqual(last["bases"][0], [[60, "Nexus", "Stalker", 5, 6]])
        self.assertEqual(last["starts"], [[], ["Hatchery"]])
        self.assertEqual(last["upgrades"], [["Blink"], []])
        self.assertEqual([c["x"] for c in last["contacts"]], [5])

    def test_burst_across_intervals_and_signed_army_change(self):
        row = {
            "sec": 60,
            "us": [[0, 10, 500], [30, 10, 900], [60, 5, 200]],
            "them": [[0, 10, 500], [30, 10, 800], [60, 10, 600]],
            "deaths": [[t, True, "SCV", "Stalker", 1, 2] for t in (26, 29, 30, 35, 36)],
        }
        periods = timeline(row, {"buildings": [], "upgrades": []}, 1, [])
        points = turning_points(row, periods)
        self.assertEqual([p["time"] for p in points], [0, 26, 30])
        self.assertEqual(points[0]["change"], 100)
        self.assertEqual(points[1]["sources"], {"Stalker": 5})
        self.assertEqual(points[2]["change"], -500)

    def test_uncredited_halls_keep_final_form_and_site_outside_combat(self):
        def event(kind, tick, idx, x, y, **fields):
            return dict(_event=kind, _gameloop=tick, m_unitTagIndex=idx,
                        m_unitTagRecycle=1, m_x=x, m_y=y, **fields)

        events = [
            event("SUnitBornEvent", 0, 1, 10, 10, m_controlPlayerId=1, m_unitTypeName=b"CommandCenter"),
            event("SUnitBornEvent", 0, 2, 90, 90, m_controlPlayerId=2, m_unitTypeName=b"Nexus"),
            event("SUnitInitEvent", 5, 3, 30, 20, m_controlPlayerId=1, m_unitTypeName=b"CommandCenter"),
            event("SUnitDoneEvent", 50, 3, 30, 20),
            event("SUnitTypeChangeEvent", 90, 3, 30, 20, m_unitTypeName=b"OrbitalCommandFlying"),
            event("SUnitInitEvent", 95, 4, 64, 70, m_controlPlayerId=2, m_unitTypeName=b"Nexus"),
            event("SUnitDiedEvent", 99, 4, 64, 70, m_killerPlayerId=2),  # canceled
            event("SUnitDiedEvent", WINDOW, 3, 95, 50),
            event("SUnitDiedEvent", WINDOW, 2, 90, 90, m_killerPlayerId=1),
        ]
        with patch("play_review._replay_tools") as tools:
            decoder = tools.return_value
            decoder.decode_versioned.return_value = ({}, 0)
            protocol = decoder.StdlibS2Protocol
            protocol.decode_replay_header.return_value = {
                "m_version": {"m_baseBuild": 75689}, "m_elapsedGameLoops": 2 * WINDOW,
            }
            protocol.decode_replay_details.return_value = {
                "m_title": b"Map", "m_playerList": [
                    {"m_observe": 0, "m_name": name, "m_result": 0} for name in ("A", "B")
                ],
            }
            protocol.decode_replay_tracker_events.return_value = events
            self.assertNotIn("uncredited_halls", parse("test"))
            observed = []
            game = parse("test", include_uncredited_halls=True, on_tracker_event=observed.append)
            self.assertEqual(observed, events)
        self.assertEqual(game["uncredited_halls"], [[WINDOW, 1, "OrbitalCommandFlying", 95, 50, 3]])
        decisions = list(extract(game, full_game=True))
        for name, ours in (("A", True), ("B", False)):
            row = {"id": 1, "version": "v2", "matchup": "TvP", "outcome": "TIE", "enemy": "other",
                       "delta": 0, "sec": 60, "time": "", "us": [], "them": [], "name": name,
                       "deaths": [[30, not ours, "Nexus", "?", 90, 90, 999, 999, 2]]}
            data = analyze(row, game, decisions)
            summary = data["summary"]
            self.assertEqual(summary["verified_losses"], 1)
            self.assertEqual(summary["bases"], 1)
            self.assertEqual(summary["halls_destroyed"], int(ours))
            self.assertEqual(summary["uncredited_halls"], [int(ours), int(not ours)])
            credited, uncredited = data["hall_losses"]
            self.assertEqual(credited["killer"], "?")
            self.assertIsNone(uncredited["killer"])
            self.assertEqual(uncredited["phase"], "expansion")
            self.assertEqual(uncredited["at"], [95, 50])
            period = data["periods"][1]
            self.assertEqual(period["losses"][int(not ours)], {})
            self.assertEqual(period["bases"][int(not ours)], [[30, "OrbitalCommandFlying", None, 95, 50]])
        samples = [[t, 30, 0, 0, 0, 0, 0, 0, {"rate": 600}] for t in range(0, 36, 7)]
        runs = list(low_income_runs({"us": samples, "deaths": []}, game, 1))
        self.assertEqual(runs[0]["bases"], 1)
        game["uncredited_halls"].clear()
        with self.assertRaisesRegex(ValueError, "Completed town hall mismatch"):
            list(hall_losses(row, game, 2))

    def test_every_hall_loss_includes_local_damage_without_a_worker_threshold(self):
        row = {
            "us": [[29, 45, 2100], [31, 40, 900]],
            "them": [[30, 40, 2050]],
            "deaths": [
                [30, True, "Probe", "Marine", 18, 0],
                [59, True, "Probe", "Marine", 19, 0],
                [60, True, "Nexus", "SiegeTank", 0, 0, 999, 999, 7],
                [60, True, "Probe", "Marine", 0, 0],
                [65, False, "SCV", "Stalker", 1, 0],
                [90, True, "Probe", "Marine", 0, 0],
                [120, False, "OrbitalCommand", "Stalker", 44, 50, 999, 999, 7],
                [125, True, "Nexus", "Marine", 70, 70, 999, 999, 9],
            ],
        }
        game = {"buildings": [
            [1, 2, "Nexus", 0, 0, 500, 1344, 7],
            [1400, 1, "CommandCenter", 40, 40, 1800, 2688, 7],
            [2700, 2, "Nexus", 70, 70, None, 2800, 9],
            [1, 2, "Pylon", 3, 4, 672, None, 11],
            [1, 2, "Pylon", 3, 4, 673, None, 12],
            [1, 2, "Pylon", 3, 4, 200, 672, 13],
            [1, 1, "Bunker", 3, 4, 200, None, 14],
        ]}
        ours, theirs, unfinished = hall_losses(row, game, 2)
        self.assertEqual(ours["workers"], [1, 1])
        self.assertEqual(ours["gap"], [5, 50])
        self.assertEqual(ours["nearby"], {"Pylon": 1})
        self.assertEqual(theirs["phase"], "expansion")
        self.assertEqual(theirs["workers"], [0, 0])
        self.assertFalse(theirs["ours"])
        self.assertEqual(unfinished["phase"], "unfinished")

    def test_quiet_late_game_keeps_partial_last_interval(self):
        row = {"sec": 721, "us": [], "them": [], "deaths": []}
        game = {"buildings": [], "upgrades": []}
        periods = timeline(row, game, 1, [])
        self.assertEqual(len(periods), 25)
        self.assertEqual(periods[-1]["end"], 721)
        self.assertEqual(periods[-1]["after"], [None, None])


if __name__ == "__main__":
    unittest.main()
