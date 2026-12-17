import unittest

from production_commands import (
    FOLLOW_UP,
    WINDOW,
    ReplayCueError,
    Tracker,
    attach_directions,
    collect,
    read_tracker,
    selected_orders,
    verify_worker_deaths,
)


def event(kind, tick, uid=1, **data):
    return {
        "_event": f"NNet.Game.{kind}",
        "_gameloop": tick,
        "_userid": {"m_userId": uid},
        **data,
    }


def select(tick, tags, mask=None):
    return event(
        "SSelectionDeltaEvent",
        tick,
        m_controlGroupId=10,
        m_delta={"m_removeMask": mask or {"ZeroIndices": []}, "m_addUnitTags": tags},
    )


def move(tick, uid=1):
    return event(
        "SCmdEvent",
        tick,
        uid,
        m_abil={"m_abilLink": 42, "m_abilCmdIndex": 0},
        m_data={"TargetPoint": {"x": 245760, "y": 233472}},
    )


class RepairTests(unittest.TestCase):
    def setUp(self):
        self.facts = Tracker(1)
        for tag in range(1, 25):
            self.facts.history[tag].append((0, 1, "SCV"))
        for target in (100, 101):
            self.facts.history[target].append((0, 1, "SupplyDepotLowered"))

    def repair(self, tick, tags, target=100, ability=128):
        return [select(tick, list(tags)), event(
            "SCmdEvent", tick, m_abil={"m_abilLink": ability, "m_abilCmdIndex": 0},
            m_data={"TargetUnit": {"m_tag": target}},
        )]

    def test_small_batches_can_select_an_entire_mineral_line(self):
        # In 5210618 the first eight requests selected 20 different SCVs.
        # A second selection of one worker must not inflate the count.
        events = []
        first = 1
        for tick, size in zip((0, 12, 20, 28, 36, 44, 52, 56), (3, 2, 3, 2, 2, 2, 3, 3)):
            events += self.repair(tick, range(first, first + size))
            first += size
        events += self.repair(64, [1])
        self.facts.enemy_kills.update({1: 70, 2: WINDOW, 3: WINDOW + 1, 20: 56})
        (row,) = collect(events, 1, self.facts).repairs
        self.assertEqual(row["target"], 100)
        self.assertEqual(row["peak"], 20)
        self.assertEqual(len(row["orders"]), 9)
        self.assertEqual(row["orders"][7], (56, "SupplyDepotLowered", [18, 19, 20]))
        self.assertEqual(row["lost"], {1: 70, 2: WINDOW})

    def test_overlapping_windows_preserve_peak_and_full_target_tags(self):
        self.facts.history[100].append((WINDOW, 1, "SupplyDepot"))
        events = (
            self.repair(1, [1, 2, 3, 4]) + self.repair(2, [5], 101)
            + self.repair(3, [1, 2, 3, 4]) + self.repair(4, [5])
            + self.repair(WINDOW + 2, [6]) + self.repair(WINDOW + 4, [7, 8, 9])
            + self.repair(3 * WINDOW, [1, 2, 3, 4, 5])
        )
        first, second = collect(events, 1, self.facts).repairs
        self.assertEqual((first["peak"], second["peak"]), (6, 5))
        self.assertEqual(first["orders"][-1], (WINDOW + 4, "SupplyDepot", [7, 8, 9]))
        self.assertFalse(first["lost"])

    def test_repair_requires_own_real_scvs_full_selections_and_friendly_targets(self):
        self.facts.illusions.add(5)
        self.facts.history[6].append((10, 2, "SCV"))
        self.facts.history[7].append((10, 1, "Marine"))
        self.facts.history[101].append((10, 2, "SupplyDepot"))
        events = (
            self.repair(10, range(1, 8)) + self.repair(11, [8], 101)
            + self.repair(12, [9], ability=119)
            + self.repair(13, [10])[:1] + self.repair(14, [10])[1:]
            + self.repair(WINDOW + 11, [11])
        )
        self.assertEqual(collect(events, 1, self.facts).repairs, [])


class ProductionCommandTests(unittest.TestCase):
    def test_incremental_worker_attacks_preserve_each_selection(self):
        # Replay 5209528 grows a single Roach target's attackers from 5 to 12.
        events = []
        for tick, first, last in [(6557, 1, 5), (6569, 6, 7), (6577, 8, 9), (6585, 10, 12)]:
            events.append(select(tick, list(range(first, last + 1)),
                                 None if first == 1 else {"None": None}))
            events.append(event(
                "SCmdEvent", tick, m_abil={"m_abilLink": 45, "m_abilCmdIndex": 0},
                m_data={"TargetUnit": {"m_tag": 76808193}},
            ))
        events.extend([select(6585, [30]), move(6585)])
        orders = list(selected_orders(events, 1, []))
        self.assertEqual([tags for _, tags, _ in orders],
                         [set(range(1, size + 1)) for size in (5, 7, 9, 12)] + [{30}])

    def test_selection_growth_drops_prior_deaths_but_keeps_same_loop_tags(self):
        facts = Tracker(1, deaths=[(100, i) for i in range(1, 6)])
        facts.history[6] = [(1, 1, "Drone"), (54, None, None)]
        facts.history[7] = [(1, 1, "Roach"), (55, None, None)]
        events = [select(53, [1, 6, 7]), move(53),
                  select(55, [2, 3], {"None": None}), move(55),
                  select(56, [4], {"None": None}), move(56)]
        (row,) = collect(events, 1, facts).worker_orders
        self.assertEqual([order["selected"] for order in row["orders"]], [3, 4, 4])

    def test_additions_require_a_known_selection_and_a_same_loop_update(self):
        add = {"None": None}
        events = [
            select(1, [1], add), move(1),
            select(2, []), select(2, [2, 2], add), move(2),
            select(3, [2, 3], {"OneIndices": []}), move(3), move(4),
            select(5, [4], {"ZeroIndices": [0]}), select(5, [5], add), move(5),
            select(6, [6]), event("SControlGroupUpdateEvent", 6),
            select(6, [7], add), move(6),
            select(7, [8]), event("SCommandManagerResetEvent", 7),
            select(7, [9], add), move(7),
            select(8, [10]), event("SControlGroupUpdateEvent", 8, uid=0),
            select(8, [11], add), move(8),
        ]
        self.assertEqual([(t, s) for t, s, _ in selected_orders(events, 1, [])],
                         [(2, {2}), (3, {2, 3}), (8, {10, 11})])

    def test_group_bearings_keep_recycled_and_stale_positions_out(self):
        facts = Tracker(1)
        for tag in range(1, 5):
            facts.indices[tag] = tag + 10
            facts.history[tag].append((100, 1, "Marine"))

        def sample(x, tick=115, size=4):
            row = dict(tags=list(range(1, size+1)), orders=[(115, (20, 40)), (131, (60, 40)), (147, (20, 40))])
            points = [(99, 1, "Marine", 99, 40, tag + 10) for tag in range(1, 5)]
            points += [(tick, 1, "Marine", x, 40, tag + 10) for tag in range(1, 4)]
            points.append((115, 2, "Marine", 90, 40, 14))
            attach_directions([row], facts, points)
            return row.get("sample")

        self.assertEqual(sample(30)["angles"], [180, 180])
        self.assertTrue(sample(30)["opposed"])
        self.assertFalse(sample(10)["opposed"])
        self.assertIsNone(sample(30, tick=149))
        self.assertFalse(sample(30, size=9)["opposed"])
        self.assertEqual(sample(30, size=9)["count"], 3)
        self.assertIsNone(sample(20))
        facts.history[3][0] = (130, 1, "Marine")
        self.assertIsNone(sample(30))

    def test_group_reversals_follow_the_same_units_and_limit_loss_window(self):
        facts = Tracker(1)
        for tag in range(1, 10):
            facts.history[tag].append((0, 2 if tag == 8 else 1,
                                       "Drone" if tag == 7 else "Queen"))
        facts.illusions.add(9)
        facts.enemy_kills.update({1: 254, 2: 255, 3: 30})

        def order(tick, x, tags=range(1, 10)):
            command = move(tick)
            command["m_data"]["TargetPoint"]["x"] = x * 4096
            return [select(tick, list(tags)), command]

        start = order(10, 12) + order(20, 30, [1, 2, 3, 4, 7, 8, 9])
        end = order(30, 13)
        (row,) = collect(start + end, 1, facts).reversals
        self.assertEqual(row["tags"], [1, 2, 3, 4])
        self.assertEqual(row["lost"], [1])
        self.assertEqual(row["units"], {"Queen": 4})
        stop = move(24)
        stop["m_abil"]["m_abilLink"] = 45
        for suffix in (order(30, 18), order(55, 12), order(20, 12),
                       order(25, 16, [2]) + end, [select(24, [2]), stop] + end):
            self.assertFalse(collect(start + suffix, 1, facts).reversals)

    def test_train_selections_use_ownership_before_the_egg_transition(self):
        facts = Tracker(2)
        facts.history.update({
            1: [(1, 2, "Larva"), (10, 2, "Egg")],
            2: [(1, 2, "Larva")],
            3: [(1, 1, "Larva")],
            4: [(1, 2, "Barracks")],
        })

        def order(tick, link, idx=0):
            return event(
                "SCmdEvent", tick, m_abil={"m_abilLink": link, "m_abilCmdIndex": idx},
                m_data={"None": None},
            )

        evidence = collect([
            select(10, [2, 1]), order(10, 193),
            select(11, [1, 2]), order(11, 193),
            select(12, [2, 3]), order(12, 193),
            select(13, [2]), order(13, 193, 9),
            select(14, [4]), order(14, 159), order(15, 159),
            select(16, [2, 4]), order(16, 159),
            select(17, [4]), order(17, 42),
        ], 1, facts)
        self.assertEqual(
            [(t["tick"], t["product"], t["tags"]) for t in evidence.trains],
            [(10, "Drone", [1, 2]), (13, "Roach", [2]), (14, "Marine", [4])],
        )
        self.assertEqual(evidence.larva_starts, [{"tick": 10, "tags": [1]}])

    def test_larva_starts_follow_the_tracker_even_when_selections_repeat_or_are_missing(self):
        facts = Tracker(2)
        facts.history.update({
            1: [(1, 2, "Larva"), (10, 2, "Egg"), (11, 2, "Egg"),
                (20, 2, "Larva"), (30, 2, "Egg")],
            2: [(1, 2, "Larva"), (10, 2, "Egg")],
            3: [(1, 2, "Larva")],
            4: [(1, 1, "Larva"), (10, 1, "Egg")],
            5: [(1, 2, "Larva"), (10, 1, "Egg")],
            6: [(1, 2, "Larva"), (10, None, None), (11, 2, "Egg")],
            7: [(1, 2, "Egg")],
            8: [(1, 2, "Larva"), (10, 2, "Egg")],
            9: [(1, 2, "Larva"), (15, 2, "Egg")],
        })
        facts.illusions.add(8)
        orders = [
            event("SCmdEvent", 10, m_abil={"m_abilLink": 193, "m_abilCmdIndex": i},
                  m_data={"None": None}) for i in (9, 3)
        ]
        # One replay command can accompany two eggs. A second command
        # using the same selection must not count either egg twice.
        for count in (1, 2):
            evidence = collect([select(10, [3, 1, 2]), *orders[:count]], 1, facts)
            self.assertEqual(len(evidence.trains), count)
            self.assertEqual(evidence.larva_starts, [
                {"tick": 10, "tags": [1, 2]},
                {"tick": 15, "tags": [9]},
                {"tick": 30, "tags": [1]},
            ])

    def test_morph_deaths_require_enemy_credit_during_the_actual_morph(self):
        facts = Tracker(2)
        facts.history.update({
            1: [(5, 2, "LurkerMPEgg"), (8, 2, "LurkerMP"), (12, None, None)],
            2: [(3, 2, "LurkerMPEgg"), (6, 2, "Hydralisk"),
                (9, 2, "LurkerMPEgg"), (12, None, None)],
            3: [(3, 2, "BroodLordCocoon"), (4, 2, "BroodLordCocoon"), (8, None, None)],
            4: [(0, 1, "LurkerMPEgg")],
            5: [(7, 2, "BroodLordCocoon")],
            6: [(8, 2, "LurkerMPEgg")],
        })
        facts.illusions.add(6)
        facts.enemy_kills.update({1: 12, 2: 12})
        rows = collect([], 0, facts).combat_morphs
        self.assertEqual(
            [(r["tag"], r["end"], r["outcome"]) for r in rows],
            [(2, 6, "Interrupted"), (3, 8, "Interrupted"), (1, 8, "Completed"),
             (5, None, "Unresolved"), (2, 12, "Killed by enemy")],
        )

    def test_brood_morphs_count_live_units_after_simultaneous_changes(self):
        facts = Tracker(2)
        facts.history.update(
            {
                1: [(0, 2, "Corruptor"), (12, 2, "BroodLordCocoon")],
                2: [(0, 2, "Corruptor"), (12, 2, "BroodLordCocoon")],
                3: [(0, 2, "Corruptor"), (13, 2, "BroodLordCocoon")],
                4: [(0, 2, "Egg"), (14, 2, "Corruptor")],
                5: [(0, 1, "Tempest"), (12, None, None)],
                6: [(1, 1, "Carrier"), (13, 2, "Carrier")],
                7: [(0, 1, "Corruptor"), (12, 1, "BroodLordCocoon")],
                8: [(0, 1, "Battlecruiser"), (13, None, None)],
                9: [(0, 1, "Carrier")],
            }
        )
        facts.illusions.add(9)
        self.assertEqual(
            collect([], 0, facts).brood_morphs,
            [
                {
                    "tick": 12,
                    "tags": [1, 2],
                    "remaining": 1,
                    "enemy": {"Carrier": 1, "Battlecruiser": 1},
                },
                {"tick": 13, "tags": [3], "remaining": 0, "enemy": {}},
            ],
        )

    def test_group_moves_follow_survivors_once_and_require_a_resource(self):
        facts = Tracker(2, last_tick=5000)
        for tag in range(1, 9):
            facts.history[tag] = [(0, 2, "Probe")]
        facts.history[7].append((120, None, None))
        facts.history[8].append((130, 1, "Probe"))
        facts.history[9] = [(0, 0, "MineralField750")]
        facts.history[10] = [(0, 2, "Nexus")]
        facts.history[11] = [(0, 2, "Assimilator")]

        def order(tick, tags, target, link=120):
            return [
                select(tick, tags),
                event(
                    "SCmdEvent",
                    tick,
                    m_abil={"m_abilLink": link, "m_abilCmdIndex": 0} if link else None,
                    m_data={"TargetUnit": {"m_tag": target}},
                ),
            ]

        tags = list(range(1, 9))
        commands = [
            select(80, tags[:4]),
            move(80),
            select(100, tags),
            move(100),
            select(110, tags),
            move(110),
            *order(130, [1, 2], 9),
            *order(131, [2], 9),
            *order(132, [3], 11, None),
            *order(133, [4], 10, None),
            *order(134, [5], 9, 45),
            *order(100 + FOLLOW_UP, [6], 9),
            *order(101 + FOLLOW_UP, [4], 9),
            select(4900, tags[:6]),
            move(4900),
        ]
        (row,) = collect(commands, 1, facts).worker_moves
        self.assertEqual(row["tick"], 100)
        self.assertEqual(row["workers"], 8)
        self.assertEqual(row["waiting"], [4, 5])
        self.assertEqual(row["gather"], {1: 130, 2: 130, 3: 132, 6: 100 + FOLLOW_UP})
        self.assertEqual(row["first_resource"], 130)
        self.assertEqual(row["camera"], {"known_at_start": False, "first": None})

    def test_move_camera_uses_only_recorded_centers_for_the_moving_player(self):
        facts = Tracker(2, last_tick=1000)
        for tag in range(5):
            facts.history[tag] = [(0, 2, "Probe")]

        def center(tick, x, y, uid=1):
            point = {"x": int(x * 256), "y": int(y * 256)}
            return event("SCameraUpdateEvent", tick, uid, m_target=point)

        def view(*updates):
            events = [select(100, list(range(5))), move(100), *updates]
            events.sort(key=lambda e: e["_gameloop"])
            (row,) = collect(events, 1, facts).worker_moves
            return row

        # Move destination is (60, 57). A zoom change leaves the center alone.
        row = view(
            center(90, 71.5, 49.5), event("SCameraUpdateEvent", 95, m_target=None)
        )
        self.assertEqual(row["camera"], {"known_at_start": True, "first": 100})
        self.assertEqual(
            row["camera_after_10s"], {"known_at_start": True, "first": 324}
        )
        self.assertIsNone(row["first_resource"])

        row = view(
            center(98, 60, 57, uid=0),
            center(101, 71.51, 57),
            center(400, 60, 49.49),
            center(101 + FOLLOW_UP, 60, 57),
        )
        self.assertEqual(row["camera"], {"known_at_start": False, "first": None})
        self.assertEqual(
            row["camera_after_10s"], {"known_at_start": True, "first": None}
        )

        row = view(
            center(101, 60, 57), center(324, 40, 57), center(100 + FOLLOW_UP, 60, 57)
        )
        self.assertEqual(row["camera"], {"known_at_start": False, "first": 101})
        self.assertEqual(row["camera_after_10s"]["first"], 100 + FOLLOW_UP)

    def test_worker_reconciliation_preserves_simultaneous_deaths(self):
        facts = Tracker(2, deaths=[(91, 1), (91, 2)])
        verify_worker_deaths(facts, [91, 91])
        for ticks in [[91], [91, 92]]:
            with self.assertRaisesRegex(ReplayCueError, "death loops disagree"):
                verify_worker_deaths(facts, ticks)

    def test_attack_resolves_both_actor_and_neutral_target_on_the_order_loop(self):
        facts = Tracker(2)
        facts.history.update(
            {
                1: [(0, 2, "Zergling"), (40, 2, "Baneling"), (70, None, None)],
                2: [(0, 1, "Baneling")],
                3: [(0, 0, "CollapsibleTower"), (50, 0, "CollapsibleTowerDebris")],
                4: [(0, 1, "DestructibleRock")],
                5: [(0, 0, "MineralField")],
            }
        )
        events = []
        for tick, tag in [(30, 3), (40, 3), (50, 3), (55, 4), (60, 5), (70, 3)]:
            events.append(select(tick, [1, 2]))
            if tick == 30:
                events.append(
                    event(
                        "SCmdEvent",
                        tick,
                        m_abil={"m_abilLink": 45, "m_abilCmdIndex": 0},
                        m_data={"TargetUnit": {"m_tag": tag}},
                    )
                )
            else:
                events.append(
                    event("SCmdUpdateTargetUnitEvent", tick, m_target={"m_tag": tag})
                )
        evidence = collect(events, 1, facts)
        self.assertEqual((evidence.worker_orders, evidence.bunker_retries), ([], []))
        self.assertEqual(
            [
                (a["tick"], a["target"], a["banelings"])
                for a in evidence.obstacle_attacks
            ],
            [(40, "CollapsibleTower", [1]), (50, "CollapsibleTowerDebris", [1])],
        )

    def test_air_focus_requires_current_forms_enemy_ground_and_direct_attack(self):
        facts = Tracker(2)
        facts.history.update(
            {
                1: [(0, 2, "VikingFighter"), (20, 2, "VikingAssault")],
                2: [(0, 1, "Phoenix")],
                3: [(0, 2, "Hydralisk")],
                4: [(0, 2, "Corruptor"), (20, None, None)],
                5: [(0, 1, "Immortal")],
                6: [(0, 1, "Colossus")],
                7: [(0, 1, "VoidRay")],
            }
        )
        events = []
        for tick, tag in [(5, 6), (7, 7), (8, 3), (9, 99), (10, 5), (20, 5)]:
            events.extend(
                [
                    select(tick, [1, 2, 3, 4]),
                    event(
                        "SCmdEvent",
                        tick,
                        m_abil={"m_abilLink": 45, "m_abilCmdIndex": 0},
                        m_data={"TargetUnit": {"m_tag": tag}},
                    ),
                ]
            )
        self.assertEqual(
            collect(events, 1, facts).air_focus,
            [
                {
                    "tick": 10,
                    "target": "Immortal",
                    "tag": 5,
                    "selected": 4,
                    "shooters": {"VikingFighter": [1], "Corruptor": [4]},
                }
            ],
        )

    def test_liberator_in_mixed_squad_leaves_and_rejoins_air_mode(self):
        facts = Tracker(1)
        facts.history.update(
            {
                1: [(0, 1, "Marine")],
                2: [(0, 1, "Liberator"), (20, 1, "LiberatorAG"), (40, 1, "Liberator")],
                3: [(0, 2, "Zergling")],
                4: [(0, 2, "Colossus")],
            }
        )
        events = []
        for tick, tag in [(10, 3), (20, 3), (40, 4), (50, 3)]:
            events.extend(
                [
                    select(tick, [1, 2]),
                    event(
                        "SCmdEvent",
                        tick,
                        m_abil={"m_abilLink": 45, "m_abilCmdIndex": 0},
                        m_data={"TargetUnit": {"m_tag": tag}},
                    ),
                ]
            )
        rows = collect(events, 1, facts).air_focus
        self.assertEqual([r["tick"] for r in rows], [10, 50])
        for row in rows:
            self.assertEqual(row["shooters"], {"Liberator": [2]})
            self.assertEqual(row["selected"], 2)

    def test_distinct_builders_at_same_site_without_a_start_before_death(self):
        facts = Tracker(2, deaths=[(120, 1), (140, 2), (220, 3), (1600, 4)])
        for tag in range(1, 5):
            facts.history[tag] = [(0, 2, "SCV")]
        events = []
        for tick, tag in [(10, 1), (50, 1), (125, 2), (150, 3), (170, 4)]:
            build = move(tick)
            build["m_abil"] = {"m_abilLink": 129, "m_abilCmdIndex": 6}
            events.extend([select(tick, [tag]), build])
        facts.bunkers = [(180, 60, 57)]
        (site,) = collect(events, 1, facts)[2]
        self.assertEqual(
            site["attempts"],
            [
                {"tick": 50, "tag": 1, "death": 120},
                {"tick": 125, "tag": 2, "death": 140},
            ],
        )
        facts.bunkers.append((140, 60, 57))
        self.assertEqual(collect(events, 1, facts)[2], [])

    def test_tracker_uses_setup_and_recycled_worker_tags(self):
        setup = event("SPlayerSetupEvent", 0, m_playerId=1, m_userId=9)

        def unit(kind, generation, **data):
            return event(
                kind, generation, m_unitTagIndex=42, m_unitTagRecycle=generation, **data
            )

        events = [
            setup,
            unit("SUnitBornEvent", 1, m_controlPlayerId=1, m_unitTypeName=b"Drone"),
            unit("SUnitTypeChangeEvent", 1, m_unitTypeName=b"SpawningPool"),
            unit("SUnitDiedEvent", 1, m_killerPlayerId=2),
            unit("SUnitBornEvent", 2, m_controlPlayerId=1, m_unitTypeName=b"Drone"),
            unit("SUnitTypeChangeEvent", 2, m_unitTypeName=b"DroneBurrowed"),
            unit("SUnitDiedEvent", 2, m_killerPlayerId=2, m_x=0, m_y=44),
            unit("SUnitBornEvent", 3, m_controlPlayerId=1, m_unitTypeName=b"Drone"),
            unit("SUnitDiedEvent", 3, m_killerPlayerId=1),
        ]

        def tag(idx, generation):
            return (idx << 18) + generation

        user, facts = read_tracker(events, 1, tag)
        self.assertEqual((user, facts.deaths), (9, [(2, tag(42, 2))]))
        self.assertEqual(facts.death_points, {tag(42, 2): [0, 44]})
        with self.assertRaises(ReplayCueError):
            read_tracker(events[1:], 1, tag)

    def test_move_losses_use_actual_distance_changes_for_each_worker(self):
        tags = list(range(1, 10))
        facts = Tracker(2, deaths=[(300, tag) for tag in tags], last_tick=310)
        for tag in tags:
            facts.history[tag] = [(40, 2, "Probe"), (300, None, None)]
            facts.indices[tag] = tag + 10
            facts.death_points[tag] = [20, 57]
        del facts.death_points[9]
        first = move(76)  # Inclusive ten-second boundary.
        first["m_data"]["TargetPoint"]["x"] = 0
        events = [
            select(76, tags), first,
            select(185, tags[:7]), move(185),  # Destination (60, 57).
            select(220, [7]), move(220),
        ]
        positions = [
            (200, 2, "Probe", 15, 57, 11),
            (200, 2, "Probe", 25, 57, 12),
            (200, 2, "Probe", 22, 57, 13),
            (299, 2, "Probe", 10, 57, 14),
            (185, 2, "Probe", 10, 57, 15),  # Same loop as order.
            (300, 2, "Probe", 10, 57, 15),  # Death loop.
            (210, 1, "Probe", 10, 57, 16),  # Wrong side.
            (220, 2, "Drone", 10, 57, 16),  # Wrong type.
            (200, 2, "Probe", 10, 57, 17),  # Followed by another order.
        ]
        evidence = collect(events, 1, facts, positions)
        self.assertFalse(evidence.worker_moves)  # No surviving workers or 30s follow-up.
        (burst,) = evidence.worker_orders
        rows = burst["move_losses"]
        self.assertEqual([r["tag"] for r in rows], tags)
        self.assertEqual([r["move"] for r in rows], [185] * 7 + [76] * 2)
        self.assertEqual([r.get("change") for r in rows],
                         ["Closer", "Farther", "Little change"] + [None] * 6)
        self.assertEqual(rows[0]["sample"], {"tick": 200, "at": [15, 57], "distance": 45})
        self.assertEqual(rows[0]["distance"], 40)
        self.assertEqual(rows[3]["sample"]["tick"], 299)
        self.assertFalse(any("sample" in r for r in rows[4:]))
        self.assertEqual(rows[6]["next_order"], 220)
        self.assertEqual(rows[7]["distance"], 20)
        self.assertIsNone(rows[8]["at"])

    def test_move_losses_require_five_workers_even_in_a_mixed_selection(self):
        facts = Tracker(1, deaths=[(300, tag) for tag in range(1, 6)])
        for tag in range(1, 6):
            facts.history[tag] = [(1, 1, "SCV")]
        facts.history[6] = [(1, 1, "Marine")]
        events = [select(75, [1, 2, 3, 4, 5]), move(75),  # Too early.
                  select(180, [1, 2, 3, 4, 6]), move(180)]
        (burst,) = collect(events, 1, facts).worker_orders
        self.assertNotIn("move_losses", burst)

    def test_mine_burst_with_an_earlier_death_and_compressed_move(self):
        deaths = [(14358, 8), *((14528, i) for i in range(1, 8))]
        events = [
            select(14469, [*range(1, 7), *range(100, 121)]),
            move(14469),
            move(14470, uid=0),
            select(14489, [7, *range(100, 106)]),
            event(
                "SCmdUpdateTargetPointEvent", 14489, m_target={"x": 245760, "y": 233472}
            ),
            select(14528, [1]),
            move(14528),
        ]
        (row,) = collect(events, 1, Tracker(1, deaths=deaths))[0]
        self.assertEqual((row["tick"], row["end"], row["workers"]), (14358, 14528, 8))
        self.assertEqual(
            row["orders"],
            [
                {
                    "tick": 14469,
                    "ability": "Move",
                    "target": "(60.00, 57.00)",
                    "selected": 27,
                    "victims": 6,
                    "victim_tags": [1, 2, 3, 4, 5, 6],
                },
                {
                    "tick": 14489,
                    "ability": "Move",
                    "target": "(60.00, 57.00)",
                    "selected": 7,
                    "victims": 1,
                    "victim_tags": [7],
                },
            ],
        )

    def test_repeated_bursts_count_each_worker_once_in_its_exact_window(self):
        deaths = [
            (1, 0),
            (300, 1),
            *((524, i) for i in range(2, 6)),
            *((525, i) for i in range(6, 11)),
        ]
        events = [
            select(75, [1]),
            move(75),
            select(76, [1, 2]),
            move(76),
            select(310, [2, 6]),
            event("SCmdEvent", 310, m_abil=None, m_data={"TargetUnit": {"m_tag": 77}}),
        ]
        first, second = collect(events, 1, Tracker(1, deaths=deaths))[0]
        self.assertEqual([r["workers"] for r in (first, second)], [5, 5])
        self.assertEqual(
            [(o["tick"], o["victims"]) for o in first["orders"]], [(76, 1), (310, 1)]
        )
        self.assertEqual(
            second["orders"],
            [
                {
                    "tick": 310,
                    "ability": "Smart",
                    "target": "Unit 77",
                    "selected": 2,
                    "victims": 1,
                    "victim_tags": [6],
                }
            ],
        )

    def test_changed_destinations_follow_individual_workers_across_split_groups(self):
        events = []
        for tick, tags, x in [
            (1, [1, 2, 3], 50),
            (2, [1, 2], 50),
            (3, [1, 2, 4], 70),
            (4, [2, 3, 4], 50),
        ]:
            order = move(tick)
            order["m_data"]["TargetPoint"]["x"] = x * 4096
            events.extend([select(tick, tags), order])
        facts = Tracker(1, deaths=[(100, i) for i in range(1, 6)])
        (row,) = collect(events, 1, facts)[0]
        self.assertEqual(
            [(d["from_tick"], d["tick"], d["tags"]) for d in row["redirects"]],
            [(2, 3, [1, 2]), (3, 4, [2, 4])],
        )

    def test_unreliable_selections_and_opponent_commands_are_excluded(self):
        events = [
            select(90, [1]),
            move(90, uid=0),
            move(91),
            select(92, [1], {"OneIndices": [0]}),
            move(92),
            select(93, [1]),
            event("SControlGroupUpdateEvent", 93),
            move(93),
            select(94, [1]),
            event("SCommandManagerResetEvent", 94),
            event("SCmdUpdateTargetUnitEvent", 94, m_target={"m_tag": 100}),
        ]
        (row,) = collect(events, 1, Tracker(1, deaths=[(100, i) for i in range(5)]))[0]
        self.assertEqual(row["orders"], [])


if __name__ == "__main__":
    unittest.main()
