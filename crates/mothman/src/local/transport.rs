//! Tactical transport controller for Terran Medivacs (54), Zerg Overlord Transports (893),
//! and Protoss Warp Prisms (81/136).
//! Enforces Invariant #1 (Single Unit Owner Per Tick) by reporting every unit tag currently
//! controlled by an active transport mission so Operations/Squads/ProCombat do not conflict.
//! Uses force-balance opportunity cost against OpsPointer drop probability (zero hardcoded
//! army-supply cutoffs or Medivac-count walls).

use crate::{
    actions::Target,
    arbitration::Intent,
    scheduler::Candidate,
    world::{MapInfo, Unit, UnitData, World},
};
use std::{
    collections::{BTreeMap, BTreeSet},
    num::NonZeroU32,
};

pub const TRANSPORT_SOURCE: u32 = 8;

pub const MEDIVAC: u32 = 54;
pub const WARP_PRISM: u32 = 81;
pub const WARP_PRISM_PHASING: u32 = 136;
pub const OVERLORD_TRANSPORT: u32 = 893;
const WIDOW_MINE: u32 = 498;
const BANELING: u32 = 9;

const SMART: u32 = 1;
const MOVE: u32 = 16;
const MEDIVAC_UNLOAD_ALL_AT: u32 = 396;
const WARP_PRISM_UNLOAD_ALL_AT: u32 = 913;
const OVERLORD_UNLOAD_ALL_AT: u32 = 1408;
const WARP_PRISM_PHASING_MODE: u32 = 1528;
const WARP_PRISM_TRANSPORT_MODE: u32 = 1530;
const MEDIVAC_BOOST: u32 = 2116;
const LOAD_TRANSPORT: u32 = 3668;

pub const MIN_DROP_OWN_ARMY_VAL: f32 = 1400.0;
pub const MIN_DROP_SPARE_ARMY_VAL: f32 = 600.0;

type Point = (f32, f32);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum DropPhase {
    Boarding,
    Transit,
    Unloading,
}

#[derive(Clone, Debug)]
struct DropMission {
    ship_kind: u32,
    cargo: Vec<u64>,
    waypoint: Point,
    target: Point,
    phase: DropPhase,
    started_tick: u32,
    boosted_tick: Option<u32>,
}

fn unload_ability_for_ship(ship_kind: u32) -> u32 {
    match ship_kind {
        OVERLORD_TRANSPORT => OVERLORD_UNLOAD_ALL_AT,
        WARP_PRISM => WARP_PRISM_UNLOAD_ALL_AT,
        _ => MEDIVAC_UNLOAD_ALL_AT,
    }
}

fn combat_unit_value(kind: u32, data: &UnitData) -> f32 {
    data.units.get(&kind).map_or(75.0, |k| {
        let mut m = k.mineral_cost as f32;
        if kind == 105 {
            m *= 0.5;
        }
        (m + k.vespene_cost as f32).max(25.0)
    })
}

/// Continuous force-balance opportunity cost `[0.12, 0.95]` of diverting `cargo_val`
/// into an off-axis drop given current spare mobile army value.
pub fn drop_opportunity_cost(cargo_val: f32, spare_army_val: f32) -> f32 {
    (cargo_val / (spare_army_val.max(0.0) + 250.0)).clamp(0.12, 0.95)
}

#[derive(Default)]
pub struct TransportController {
    drops: BTreeMap<u64, DropMission>,
    prism_last_cmd: BTreeMap<u64, u32>,
}

fn dist(a: Point, b: Point) -> f32 {
    (a.0 - b.0).hypot(a.1 - b.1)
}

fn alive(world: &World, u: &Unit) -> bool {
    u.tag != 0
        && u.health > 0.0
        && u.progress >= 1.0
        && !u.hallucination
        && !world.dead_units.contains(&u.tag)
}

fn clamp_map(map: &MapInfo, (x, y): Point) -> Point {
    let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
    let x_min = (lo_x as f32 + 2.0).min(hi_x as f32 - 2.0);
    let x_max = (hi_x as f32 - 2.0).max(x_min);
    let y_min = (lo_y as f32 + 2.0).min(hi_y as f32 - 2.0);
    let y_max = (hi_y as f32 - 2.0).max(y_min);
    (x.clamp(x_min, x_max), y.clamp(y_min, y_max))
}

fn static_aa_danger(
    world: &World,
    data: &UnitData,
    pt: Point,
    margin: f32,
) -> Option<(Point, f32)> {
    world
        .enemies
        .values()
        .filter(|e| {
            e.health > 0.0
                && !e.hallucination
                && !world.dead_units.contains(&e.tag)
                && !e.lifted()
                && e.progress >= 1.0
                && matches!(e.kind, 23 | 66 | 99)
        })
        .filter_map(|e| {
            let r = data.units.get(&e.kind).map_or(7.0, |k| k.air_range) + e.radius + margin;
            let d = dist(pt, (e.x, e.y));
            (d < r).then_some(((e.x, e.y), r))
        })
        .min_by(|a, b| dist(pt, a.0).total_cmp(&dist(pt, b.0)))
}

fn any_aa_danger(world: &World, data: &UnitData, pt: Point, margin: f32) -> Option<(Point, f32)> {
    world
        .enemies
        .values()
        .filter(|e| {
            e.health > 0.0
                && !e.hallucination
                && !world.dead_units.contains(&e.tag)
                && !e.lifted()
                && e.progress >= 1.0
        })
        .filter_map(|e| {
            let air_r = data.units.get(&e.kind).map_or(0.0, |k| k.air_range);
            if air_r <= 0.0 {
                return None;
            }
            let r = air_r + e.radius + margin;
            let d = dist(pt, (e.x, e.y));
            (d < r).then_some(((e.x, e.y), r))
        })
        .min_by(|a, b| dist(pt, a.0).total_cmp(&dist(pt, b.0)))
}

fn perimeter_waypoint(map: &MapInfo, start: Point, target: Point) -> Point {
    let mid = ((start.0 + target.0) * 0.5, (start.1 + target.1) * 0.5);
    let dx = target.0 - start.0;
    let dy = target.1 - start.1;
    let len = dx.hypot(dy).max(1.0);
    let perp = (-dy / len, dx / len);
    let offset = (len * 0.35).clamp(14.0, 32.0);
    let c1 = clamp_map(map, (mid.0 + perp.0 * offset, mid.1 + perp.1 * offset));
    let c2 = clamp_map(map, (mid.0 - perp.0 * offset, mid.1 - perp.1 * offset));
    let center = (map.width as f32 * 0.5, map.height as f32 * 0.5);
    // Prefer the outer map-edge route away from map center.
    if dist(c1, center) >= dist(c2, center) {
        c1
    } else {
        c2
    }
}

fn peel_point(map: &MapInfo, pos: Point, threat: Point, safe_dist: f32) -> Point {
    let dx = pos.0 - threat.0;
    let dy = pos.1 - threat.1;
    let len = dx.hypot(dy).max(0.01);
    clamp_map(
        map,
        (
            threat.0 + dx / len * safe_dist,
            threat.1 + dy / len * safe_dist,
        ),
    )
}

/// Aim transport drops behind the enemy mineral line (mineral-patch centroid offset away from
/// any front townhall / defenders) instead of unloading straight into front defenders (`harass30-05`).
fn mineral_line_drop_point(world: &World, map: &MapInfo, base_target: Point) -> Point {
    let mut mx = 0.0_f32;
    let mut my = 0.0_f32;
    let mut cnt = 0usize;
    for p in world.neutral.values() {
        if p.mineral_contents > 0
            && !world.dead_units.contains(&p.tag)
            && dist((p.x, p.y), base_target) <= 13.0
        {
            mx += p.x;
            my += p.y;
            cnt += 1;
        }
    }
    if cnt == 0 {
        return clamp_map(map, base_target);
    }
    let min_c = (mx / cnt as f32, my / cnt as f32);
    // Push drop pocket ~2.0t toward/behind the mineral arc relative to the townhall center.
    let dx = min_c.0 - base_target.0;
    let dy = min_c.1 - base_target.1;
    let len = dx.hypot(dy);
    let pocket = if len > 0.5 {
        (min_c.0 + dx / len * 1.5, min_c.1 + dy / len * 1.5)
    } else {
        min_c
    };
    let clamped = clamp_map(map, pocket);
    if map.pathable(clamped.0, clamped.1) {
        clamped
    } else {
        clamp_map(map, min_c)
    }
}

impl TransportController {
    /// Plan Medivac (Widow Mine / Bio) drops, Overlord Transport Baneling drops, and Warp Prism
    /// forward-warp/rescue actions using continuous force-balance opportunity cost vs `p_drop`.
    /// Returns the set of unit tags exclusively owned by active transport missions this tick.
    #[allow(clippy::too_many_arguments)]
    pub fn plan(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        home: Option<Point>,
        push_anchor: Option<Point>,
        drop_target: Option<Point>,
        p_drop: f32,
        active_front_tags: &BTreeSet<u64>,
        external: &mut Vec<Candidate>,
    ) -> BTreeSet<u64> {
        self.plan_with_handoff(
            world,
            data,
            map,
            home,
            push_anchor,
            drop_target,
            p_drop,
            active_front_tags,
            world.tick >= 6720,
            external,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn plan_with_handoff(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        home: Option<Point>,
        push_anchor: Option<Point>,
        drop_target: Option<Point>,
        p_drop: f32,
        active_front_tags: &BTreeSet<u64>,
        post_opening: bool,
        external: &mut Vec<Candidate>,
    ) -> BTreeSet<u64> {
        let mut owned = BTreeSet::new();
        let now = world.tick;

        // Clean dead or expired (> 45s) drop missions.
        self.drops.retain(|&ship_tag, m| {
            world.allies.get(&ship_tag).is_some_and(|u| alive(world, u))
                && now.saturating_sub(m.started_tick) <= 1008
        });

        // 1. Advance existing Medivac drop missions.
        let mut finished_ships = Vec::new();
        for (&ship_tag, mission) in &mut self.drops {
            let Some(ship) = world.allies.get(&ship_tag) else {
                finished_ships.push(ship_tag);
                continue;
            };
            let ship_pos = (ship.x, ship.y);
            owned.insert(ship_tag);
            mission.cargo.retain(|&c| {
                !world.dead_units.contains(&c)
                    && (world.allies.contains_key(&c)
                        || world
                            .passengers
                            .get(&ship_tag)
                            .is_some_and(|p| p.contains(&c)))
            });

            // Abort drop if ship drops below 40% HP or flies straight into static AA.
            if ship.health < ship.health_max * 0.40 {
                if let Some(h) = home {
                    external.push(Candidate {
                        source: TRANSPORT_SOURCE,
                        intent: Intent::Escape,
                        ability: MOVE,
                        tags: vec![ship_tag],
                        target: Target::Point { x: h.0, y: h.1 },
                        value: 3,
                        events: NonZeroU32::MIN,
                    });
                }
                finished_ships.push(ship_tag);
                continue;
            }

            match mission.phase {
                DropPhase::Boarding => {
                    let loaded_count = world.passengers.get(&ship_tag).map_or(0usize, Vec::len);
                    let space_full = ship.cargo_space_max > 0
                        && ship.cargo_space_taken >= ship.cargo_space_max.saturating_sub(1);
                    let boarded = (loaded_count >= 4 || space_full)
                        || (loaded_count > 0 && now.saturating_sub(mission.started_tick) >= 112);
                    if boarded {
                        mission.phase = DropPhase::Transit;
                    } else if now.saturating_sub(mission.started_tick) >= 168 && loaded_count == 0 {
                        finished_ships.push(ship_tag);
                        continue;
                    } else {
                        for &ctag in &mission.cargo {
                            if let Some(cu) = world.allies.get(&ctag)
                                && alive(world, cu)
                                && !crate::defense::pro_policy::is_immobile_unit(cu, data)
                            {
                                owned.insert(ctag);
                                if cu.orders.first().is_none_or(|o| !o.targets_unit(ship_tag)) {
                                    external.push(Candidate {
                                        source: TRANSPORT_SOURCE,
                                        intent: Intent::Routine,
                                        ability: SMART,
                                        tags: vec![ctag],
                                        target: Target::Unit(ship_tag),
                                        value: 2,
                                        events: NonZeroU32::MIN,
                                    });
                                }
                            }
                        }
                        if ship.orders.is_empty()
                            && let Some(&ctag) =
                                mission.cargo.iter().find(|t| world.allies.contains_key(t))
                        {
                            external.push(Candidate {
                                source: TRANSPORT_SOURCE,
                                intent: Intent::Routine,
                                ability: LOAD_TRANSPORT,
                                tags: vec![ship_tag],
                                target: Target::Unit(ctag),
                                value: 2,
                                events: NonZeroU32::MIN,
                            });
                        }
                    }
                }
                DropPhase::Transit => {
                    if ship.cargo_space_taken <= 0 {
                        finished_ships.push(ship_tag);
                        continue;
                    }
                    // Dodge static AA en route.
                    if let Some((aa_pt, aa_r)) = static_aa_danger(world, data, ship_pos, 1.5) {
                        let safe = peel_point(map, ship_pos, aa_pt, aa_r + 2.0);
                        external.push(Candidate {
                            source: TRANSPORT_SOURCE,
                            intent: Intent::Escape,
                            ability: MOVE,
                            tags: vec![ship_tag],
                            target: Target::Point {
                                x: safe.0,
                                y: safe.1,
                            },
                            value: 3,
                            events: NonZeroU32::MIN,
                        });
                        continue;
                    }
                    let goal = if dist(ship_pos, mission.waypoint) > 8.0
                        && dist(ship_pos, mission.target) > 14.0
                    {
                        mission.waypoint
                    } else {
                        mission.target
                    };
                    if dist(ship_pos, mission.target) <= 6.5 {
                        mission.phase = DropPhase::Unloading;
                        external.push(Candidate {
                            source: TRANSPORT_SOURCE,
                            intent: Intent::Routine,
                            ability: unload_ability_for_ship(mission.ship_kind),
                            tags: vec![ship_tag],
                            target: Target::Point {
                                x: mission.target.0,
                                y: mission.target.1,
                            },
                            value: 3,
                            events: NonZeroU32::MIN,
                        });
                    } else {
                        if mission.ship_kind == MEDIVAC
                            && mission
                                .boosted_tick
                                .is_none_or(|t| now.saturating_sub(t) >= 314)
                            && dist(ship_pos, mission.target) <= 34.0
                        {
                            mission.boosted_tick = Some(now);
                            external.push(Candidate {
                                source: TRANSPORT_SOURCE,
                                intent: Intent::Routine,
                                ability: MEDIVAC_BOOST,
                                tags: vec![ship_tag],
                                target: Target::None,
                                value: 2,
                                events: NonZeroU32::MIN,
                            });
                        }
                        if ship.orders.first().is_none_or(|o| {
                            o.ability != MOVE || o.point_xy().is_none_or(|p| dist(p, goal) > 2.5)
                        }) {
                            external.push(Candidate {
                                source: TRANSPORT_SOURCE,
                                intent: Intent::Routine,
                                ability: MOVE,
                                tags: vec![ship_tag],
                                target: Target::Point {
                                    x: goal.0,
                                    y: goal.1,
                                },
                                value: 2,
                                events: NonZeroU32::MIN,
                            });
                        }
                    }
                }
                DropPhase::Unloading => {
                    let unload_ab = unload_ability_for_ship(mission.ship_kind);
                    if ship.cargo_space_taken <= 0 {
                        finished_ships.push(ship_tag);
                    } else if ship.orders.first().is_none_or(|o| o.ability != unload_ab) {
                        external.push(Candidate {
                            source: TRANSPORT_SOURCE,
                            intent: Intent::Routine,
                            ability: unload_ab,
                            tags: vec![ship_tag],
                            target: Target::Point {
                                x: mission.target.0,
                                y: mission.target.1,
                            },
                            value: 3,
                            events: NonZeroU32::MIN,
                        });
                    }
                }
            }
        }
        for s in finished_ships {
            self.drops.remove(&s);
        }

        // 2. Launch at most 1 new drop mission past 5:00 when OpsPointer's calibrated drop signal
        //    `p_drop` exceeds continuous force-balance opportunity cost (zero magic supply cutoffs!):
        //    - Terran Medivac (54): Widow Mine drop (2-4 Widow Mines 498) OR Bio drop (48/51),
        //      retaining healing Medivacs proportional to bio army need via opportunity cost.
        //    - Zerg Overlord Transport (893): Baneling drop (3-4 Banelings 9).
        let own_mobile_val: f32 = world
            .allies
            .values()
            .filter(|u| {
                alive(world, u)
                    && !matches!(u.kind, 45 | 84 | 104)
                    && data.units.get(&u.kind).is_some_and(|k| {
                        !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0)
                    })
            })
            .map(|u| combat_unit_value(u.kind, data))
            .sum();
        let seen_enemy_val: f32 = world
            .enemies
            .values()
            .filter(|e| {
                e.health > 0.0
                    && !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && !matches!(e.kind, 45 | 84 | 104)
                    && data.units.get(&e.kind).is_some_and(|k| {
                        !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0)
                    })
            })
            .map(|e| combat_unit_value(e.kind, data))
            .sum();
        let baseline_enemy = seen_enemy_val.max(own_mobile_val * 0.45);
        let spare_army_val = (own_mobile_val - baseline_enemy * 0.85).max(0.0);
        let effective_p_drop = p_drop.clamp(0.0, 1.0);

        if (post_opening || now >= 6720)
            && own_mobile_val >= MIN_DROP_OWN_ARMY_VAL
            && spare_army_val >= MIN_DROP_SPARE_ARMY_VAL
            && self.drops.is_empty()
            && effective_p_drop > 0.0
            && let Some(raw_target) = drop_target
        {
            let target = mineral_line_drop_point(world, map, raw_target);
            if static_aa_danger(world, data, target, 2.0).is_some() {
                // Skip drop if the mineral-line drop pocket itself is covered by static AA.
            } else {
                // (2a) Terran Medivac drop: Widow Mine drop (preferred when mines idle) or Bio drop.
                let mut free_meds: Vec<&Unit> = world
                    .allies
                    .values()
                    .filter(|u| {
                        u.kind == MEDIVAC
                            && alive(world, u)
                            && !owned.contains(&u.tag)
                            && !active_front_tags.contains(&u.tag)
                            && u.health >= u.health_max * 0.80
                            && u.cargo_space_taken == 0
                    })
                    .collect();
                free_meds.sort_unstable_by_key(|u| u.tag);
                if !free_meds.is_empty() {
                    let ship = free_meds[0];
                    let mut mines: Vec<&Unit> = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.kind == WIDOW_MINE
                                && alive(world, u)
                                && !u.is_burrowed
                                && !owned.contains(&u.tag)
                                && !active_front_tags.contains(&u.tag)
                                && u.health >= u.health_max * 0.75
                                && dist((u.x, u.y), (ship.x, ship.y)) <= 18.0
                        })
                        .collect();
                    mines.sort_by(|a, b| {
                        dist((a.x, a.y), (ship.x, ship.y))
                            .total_cmp(&dist((b.x, b.y), (ship.x, ship.y)))
                            .then(a.tag.cmp(&b.tag))
                    });
                    let mut bio: Vec<&Unit> = world
                        .allies
                        .values()
                        .filter(|u| {
                            matches!(u.kind, 48 | 51)
                                && alive(world, u)
                                && !owned.contains(&u.tag)
                                && !active_front_tags.contains(&u.tag)
                                && u.health >= u.health_max * 0.75
                                && dist((u.x, u.y), (ship.x, ship.y)) <= 16.0
                        })
                        .collect();
                    bio.sort_by(|a, b| {
                        dist((a.x, a.y), (ship.x, ship.y))
                            .total_cmp(&dist((b.x, b.y), (ship.x, ship.y)))
                            .then(a.tag.cmp(&b.tag))
                    });

                    let max_space = ship.cargo_space_max.max(8);
                    let mut cargo = Vec::new();
                    let mut space = 0i32;
                    let mut cargo_val = 0.0_f32;
                    let is_mine_drop = mines.len() >= 2;
                    if is_mine_drop {
                        for u in mines {
                            if space + 2 <= max_space {
                                cargo.push(u.tag);
                                space += 2;
                                cargo_val += combat_unit_value(u.kind, data);
                            }
                        }
                    } else if free_meds.len() >= 2 {
                        for u in bio {
                            let size = if u.kind == 51 { 2 } else { 1 };
                            if space + size <= max_space {
                                cargo.push(u.tag);
                                space += size;
                                cargo_val += combat_unit_value(u.kind, data);
                            }
                        }
                    }
                    // Include opportunity cost of taking the Medivac itself off frontline healing.
                    let ship_heal_penalty = if free_meds.len() == 1 { 250.0 } else { 100.0 };
                    let opp_cost =
                        drop_opportunity_cost(cargo_val + ship_heal_penalty, spare_army_val);
                    let min_space = if is_mine_drop { 4 } else { 6 };
                    if space >= min_space && effective_p_drop >= opp_cost {
                        let waypoint = perimeter_waypoint(map, (ship.x, ship.y), target);
                        owned.insert(ship.tag);
                        for &ctag in &cargo {
                            owned.insert(ctag);
                            external.push(Candidate {
                                source: TRANSPORT_SOURCE,
                                intent: Intent::Routine,
                                ability: SMART,
                                tags: vec![ctag],
                                target: Target::Unit(ship.tag),
                                value: 2,
                                events: NonZeroU32::MIN,
                            });
                        }
                        self.drops.insert(
                            ship.tag,
                            DropMission {
                                ship_kind: MEDIVAC,
                                cargo,
                                waypoint,
                                target,
                                phase: DropPhase::Boarding,
                                started_tick: now,
                                boosted_tick: None,
                            },
                        );
                    }
                }

                // (2b) Zerg Overlord Transport (893) Baneling drop when drop slot still free.
                if self.drops.is_empty() {
                    let mut free_ovs: Vec<&Unit> = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.kind == OVERLORD_TRANSPORT
                                && alive(world, u)
                                && !owned.contains(&u.tag)
                                && !active_front_tags.contains(&u.tag)
                                && u.health >= u.health_max * 0.80
                                && u.cargo_space_taken == 0
                        })
                        .collect();
                    free_ovs.sort_unstable_by_key(|u| u.tag);
                    if let Some(&ship) = free_ovs.first() {
                        let mut banes: Vec<&Unit> = world
                            .allies
                            .values()
                            .filter(|u| {
                                u.kind == BANELING
                                    && alive(world, u)
                                    && !u.is_burrowed
                                    && !owned.contains(&u.tag)
                                    && !active_front_tags.contains(&u.tag)
                                    && dist((u.x, u.y), (ship.x, ship.y)) <= 20.0
                            })
                            .collect();
                        banes.sort_by(|a, b| {
                            dist((a.x, a.y), (ship.x, ship.y))
                                .total_cmp(&dist((b.x, b.y), (ship.x, ship.y)))
                                .then(a.tag.cmp(&b.tag))
                        });
                        let max_space = ship.cargo_space_max.max(8);
                        let mut cargo = Vec::new();
                        let mut space = 0i32;
                        let mut cargo_val = 0.0_f32;
                        for u in banes {
                            if space + 2 <= max_space {
                                cargo.push(u.tag);
                                space += 2;
                                cargo_val += combat_unit_value(u.kind, data);
                            }
                        }
                        let opp_cost = drop_opportunity_cost(cargo_val + 75.0, spare_army_val);
                        if space >= 6 && effective_p_drop >= opp_cost {
                            let waypoint = perimeter_waypoint(map, (ship.x, ship.y), target);
                            owned.insert(ship.tag);
                            for &ctag in &cargo {
                                owned.insert(ctag);
                                external.push(Candidate {
                                    source: TRANSPORT_SOURCE,
                                    intent: Intent::Routine,
                                    ability: SMART,
                                    tags: vec![ctag],
                                    target: Target::Unit(ship.tag),
                                    value: 2,
                                    events: NonZeroU32::MIN,
                                });
                            }
                            self.drops.insert(
                                ship.tag,
                                DropMission {
                                    ship_kind: OVERLORD_TRANSPORT,
                                    cargo,
                                    waypoint,
                                    target,
                                    phase: DropPhase::Boarding,
                                    started_tick: now,
                                    boosted_tick: None,
                                },
                            );
                        }
                    }
                }
            }
        }

        // 3. Protoss Warp Prism (81 transport / 136 phasing):
        //    Position safely behind push_anchor (or exposed drop_target), phase to unlock
        //    4-second forward Warp-Ins via local/warp.rs, unphase & peel immediately on AA
        //    danger, and rescue critical-HP Immortals/High Templars when unphased.
        let mut prisms: Vec<&Unit> = world
            .allies
            .values()
            .filter(|u| matches!(u.kind, WARP_PRISM | WARP_PRISM_PHASING) && alive(world, u))
            .collect();
        prisms.sort_unstable_by_key(|u| u.tag);
        for prism in prisms {
            owned.insert(prism.tag);
            let ppos = (prism.x, prism.y);
            let hp_frac =
                (prism.health + prism.shield) / (prism.health_max + prism.shield_max).max(1.0);
            let aa_hit = any_aa_danger(world, data, ppos, 2.5);
            let recently_cmd = self
                .prism_last_cmd
                .get(&prism.tag)
                .is_some_and(|&t| now.saturating_sub(t) < 16);

            if prism.kind == WARP_PRISM_PHASING {
                // Unphase immediately if AA approaches, HP drops, or push moved > 22t away.
                let anchor = push_anchor.or(drop_target);
                let too_far = anchor.is_some_and(|a| dist(ppos, a) > 22.0);
                if (aa_hit.is_some() || hp_frac < 0.55 || too_far) && !recently_cmd {
                    self.prism_last_cmd.insert(prism.tag, now);
                    external.push(Candidate {
                        source: TRANSPORT_SOURCE,
                        intent: if aa_hit.is_some() || hp_frac < 0.55 {
                            Intent::Escape
                        } else {
                            Intent::Routine
                        },
                        ability: WARP_PRISM_TRANSPORT_MODE,
                        tags: vec![prism.tag],
                        target: Target::None,
                        value: 3,
                        events: NonZeroU32::MIN,
                    });
                }
                continue;
            }

            // Transport mode (81):
            // (a) Peel immediately if threatened by AA or damaged.
            if let Some((aa_pt, aa_r)) = aa_hit {
                let safe = peel_point(map, ppos, aa_pt, aa_r + 3.0);
                external.push(Candidate {
                    source: TRANSPORT_SOURCE,
                    intent: Intent::Escape,
                    ability: MOVE,
                    tags: vec![prism.tag],
                    target: Target::Point {
                        x: safe.0,
                        y: safe.1,
                    },
                    value: 3,
                    events: NonZeroU32::MIN,
                });
                continue;
            }
            // (b) If carrying rescued passengers and now safe, drop them cleanly.
            if prism.cargo_space_taken > 0 {
                let safe_drop = home
                    .map(|h| {
                        let dx = h.0 - ppos.0;
                        let dy = h.1 - ppos.1;
                        let len = dx.hypot(dy).max(1.0);
                        clamp_map(map, (ppos.0 + dx / len * 4.0, ppos.1 + dy / len * 4.0))
                    })
                    .unwrap_or(ppos);
                external.push(Candidate {
                    source: TRANSPORT_SOURCE,
                    intent: Intent::Routine,
                    ability: WARP_PRISM_UNLOAD_ALL_AT,
                    tags: vec![prism.tag],
                    target: Target::Point {
                        x: safe_drop.0,
                        y: safe_drop.1,
                    },
                    value: 2,
                    events: NonZeroU32::MIN,
                });
                continue;
            }
            // (c) Rescue critical-HP Immortal (83) or High Templar (75) within 7t.
            let rescue = world
                .allies
                .values()
                .filter(|a| {
                    matches!(a.kind, 75 | 83)
                        && alive(world, a)
                        && a.shield <= 10.0
                        && a.health < a.health_max * 0.40
                        && dist(ppos, (a.x, a.y)) <= 7.0
                })
                .min_by(|a, b| {
                    dist(ppos, (a.x, a.y))
                        .total_cmp(&dist(ppos, (b.x, b.y)))
                        .then(a.tag.cmp(&b.tag))
                });
            if let Some(vip) = rescue {
                external.push(Candidate {
                    source: TRANSPORT_SOURCE,
                    intent: Intent::Escape,
                    ability: LOAD_TRANSPORT,
                    tags: vec![prism.tag],
                    target: Target::Unit(vip.tag),
                    value: 3,
                    events: NonZeroU32::MIN,
                });
                continue;
            }
            // (d) Fly to safe forward staging point ~8.5t behind push_anchor (toward home) and phase.
            if let Some(anchor) = push_anchor.or(drop_target) {
                let goal = if let Some(h) = home {
                    let dx = h.0 - anchor.0;
                    let dy = h.1 - anchor.1;
                    let len = dx.hypot(dy).max(1.0);
                    clamp_map(map, (anchor.0 + dx / len * 8.5, anchor.1 + dy / len * 8.5))
                } else {
                    clamp_map(map, anchor)
                };
                if dist(ppos, goal) <= 4.0 && !recently_cmd {
                    self.prism_last_cmd.insert(prism.tag, now);
                    external.push(Candidate {
                        source: TRANSPORT_SOURCE,
                        intent: Intent::Routine,
                        ability: WARP_PRISM_PHASING_MODE,
                        tags: vec![prism.tag],
                        target: Target::None,
                        value: 2,
                        events: NonZeroU32::MIN,
                    });
                } else if prism.orders.first().is_none_or(|o| {
                    o.ability != MOVE || o.point_xy().is_none_or(|p| dist(p, goal) > 2.5)
                }) {
                    external.push(Candidate {
                        source: TRANSPORT_SOURCE,
                        intent: Intent::Routine,
                        ability: MOVE,
                        tags: vec![prism.tag],
                        target: Target::Point {
                            x: goal.0,
                            y: goal.1,
                        },
                        value: 2,
                        events: NonZeroU32::MIN,
                    });
                }
            }
        }

        owned
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::UnitType;

    fn open_map() -> MapInfo {
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff; 32]);
        MapInfo::decode(&raw).unwrap()
    }

    fn unit(tag: u64, kind: u32, x: f32, y: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            y,
            health: 150.0,
            health_max: 150.0,
            shield: 100.0,
            shield_max: 100.0,
            progress: 1.0,
            cargo_space_max: 8,
            ..Default::default()
        }
    }

    #[test]
    fn warp_prism_phases_at_forward_anchor_and_unphases_under_aa_threat() {
        let map = open_map();
        let mut data = UnitData::default();
        data.units.insert(
            23,
            UnitType {
                structure: true,
                air_range: 7.0,
                ..Default::default()
            },
        );
        let mut ctrl = TransportController::default();
        let mut w = World {
            tick: 7000,
            ..Default::default()
        };
        let mut prism = unit(10, WARP_PRISM, 8.0, 8.0);
        prism.flying = true;
        w.allies.insert(10, prism);
        let mut ext = Vec::new();
        let owned = ctrl.plan(
            &w,
            &data,
            &map,
            Some((2.0, 8.0)),
            Some((14.0, 8.0)),
            None,
            0.35,
            &BTreeSet::new(),
            &mut ext,
        );
        assert!(owned.contains(&10));
        assert!(
            ext.iter().any(|c| c.ability == WARP_PRISM_PHASING_MODE),
            "Warp Prism at safe staging point must phase into 136, got {ext:?}"
        );

        // Now phased near enemy Missile Turret -> must unphase immediately.
        w.tick = 7024;
        w.allies.get_mut(&10).unwrap().kind = WARP_PRISM_PHASING;
        w.enemies.insert(99, unit(99, 23, 12.0, 8.0));
        ext.clear();
        ctrl.plan(
            &w,
            &data,
            &map,
            Some((2.0, 8.0)),
            Some((14.0, 8.0)),
            None,
            0.35,
            &BTreeSet::new(),
            &mut ext,
        );
        assert!(
            ext.iter().any(|c| c.ability == WARP_PRISM_TRANSPORT_MODE),
            "Phased Warp Prism inside AA range must unphase immediately, got {ext:?}"
        );
    }

    #[test]
    fn medivac_drop_boards_and_tracks_exclusive_ownership() {
        let map = open_map();
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                food_required: 1.0,
                mineral_cost: 50,
                ground_range: 5.0,
                ..Default::default()
            },
        );
        data.units.insert(
            MEDIVAC,
            UnitType {
                food_required: 2.0,
                mineral_cost: 100,
                vespene_cost: 100,
                ..Default::default()
            },
        );
        let mut ctrl = TransportController::default();
        let mut w = World {
            tick: 7000,
            ..Default::default()
        };
        for (tag, x) in [(1u64, 4.0f32), (2, 6.0)] {
            let mut m = unit(tag, MEDIVAC, x, 4.0);
            m.flying = true;
            w.allies.insert(tag, m);
        }
        // 30 Marines (= 1500 army value) with high OpsPointer drop probability -> launches dynamically without 90-supply wall!
        for t in 10..40 {
            w.allies.insert(t, unit(t, 48, 5.0, 5.0));
        }
        let mut ext = Vec::new();
        let owned = ctrl.plan(
            &w,
            &data,
            &map,
            Some((3.0, 3.0)),
            None,
            Some((13.0, 13.0)),
            0.55,
            &BTreeSet::new(),
            &mut ext,
        );
        assert!(owned.contains(&1));
        assert!(
            !owned.contains(&2),
            "only spare drop Medivac should be owned"
        );
        assert!(
            owned.len() >= 7,
            "boarding Marines must be exclusively owned"
        );
        assert!(
            ext.iter()
                .any(|c| c.ability == SMART && c.target == Target::Unit(1))
        );
    }

    #[test]
    fn widow_mine_and_overlord_baneling_drops_use_force_balance_opportunity_cost() {
        let map = open_map();
        let mut data = UnitData::default();
        data.units.insert(
            WIDOW_MINE,
            UnitType {
                food_required: 2.0,
                mineral_cost: 75,
                vespene_cost: 25,
                ground_range: 5.0,
                ..Default::default()
            },
        );
        data.units.insert(
            48,
            UnitType {
                food_required: 1.0,
                mineral_cost: 50,
                ground_range: 5.0,
                ..Default::default()
            },
        );
        data.units.insert(
            BANELING,
            UnitType {
                food_required: 0.5,
                mineral_cost: 50,
                vespene_cost: 25,
                ground_range: 0.25,
                ..Default::default()
            },
        );
        data.units.insert(
            107,
            UnitType {
                food_required: 2.0,
                mineral_cost: 100,
                vespene_cost: 50,
                ground_range: 6.0,
                ..Default::default()
            },
        );

        // 1. Terran Widow Mine drop with 1 Medivac + 2 Mines + >= 1400 mobile army support.
        let mut ctrl_t = TransportController::default();
        let mut wt = World {
            tick: 7000,
            ..Default::default()
        };
        let mut med = unit(1, MEDIVAC, 4.0, 4.0);
        med.flying = true;
        wt.allies.insert(1, med);
        wt.allies.insert(2, unit(2, WIDOW_MINE, 5.0, 4.0));
        wt.allies.insert(3, unit(3, WIDOW_MINE, 5.5, 4.0));
        for t in 10..34 {
            wt.allies.insert(t, unit(t, 48, 5.0, 5.0));
        }
        let mut ext = Vec::new();
        let owned_t = ctrl_t.plan(
            &wt,
            &data,
            &map,
            Some((3.0, 3.0)),
            None,
            Some((13.0, 13.0)),
            0.60,
            &BTreeSet::new(),
            &mut ext,
        );
        assert!(owned_t.contains(&1) && owned_t.contains(&2) && owned_t.contains(&3));

        // 2. Zerg Overlord Transport (893) Baneling drop boards 4 Banelings and unloads via 1408.
        let mut ctrl_z = TransportController::default();
        let mut wz = World {
            tick: 7000,
            ..Default::default()
        };
        let mut ov = unit(50, OVERLORD_TRANSPORT, 4.0, 4.0);
        ov.flying = true;
        wz.allies.insert(50, ov);
        for t in 51..55 {
            wz.allies.insert(t, unit(t, BANELING, 5.0, 4.0));
        }
        for t in 60..75 {
            wz.allies.insert(t, unit(t, 107, 6.0, 6.0));
        }
        ext.clear();
        let owned_z = ctrl_z.plan(
            &wz,
            &data,
            &map,
            Some((3.0, 3.0)),
            None,
            Some((13.0, 13.0)),
            0.55,
            &BTreeSet::new(),
            &mut ext,
        );
        assert!(owned_z.contains(&50));
        assert!(owned_z.contains(&51) && owned_z.contains(&54));
        assert_eq!(
            unload_ability_for_ship(OVERLORD_TRANSPORT),
            OVERLORD_UNLOAD_ALL_AT
        );
    }

    #[test]
    fn w24_option_b_transport_drops_require_post_opening_1400_army_and_600_spare_without_clock_wall()
     {
        let map = open_map();
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                food_required: 1.0,
                mineral_cost: 50,
                ground_range: 5.0,
                ..Default::default()
            },
        );
        data.units.insert(
            MEDIVAC,
            UnitType {
                food_required: 2.0,
                mineral_cost: 100,
                vespene_cost: 100,
                ..Default::default()
            },
        );

        let mut w = World {
            tick: 5_600,
            ..Default::default()
        };
        for (tag, x) in [(1u64, 4.0f32), (2, 6.0)] {
            let mut med = unit(tag, MEDIVAC, x, 4.0);
            med.flying = true;
            w.allies.insert(tag, med);
        }
        // 22 Marines = 1100 mobile value (< 1400).
        for t in 10..32 {
            w.allies.insert(t, unit(t, 48, 5.0, 5.0));
        }

        // 1. Even with post_opening = true at L5600, army < 1400 blocks drops.
        let mut ctrl = TransportController::default();
        let mut ext = Vec::new();
        let owned_small = ctrl.plan_with_handoff(
            &w,
            &data,
            &map,
            Some((3.0, 3.0)),
            None,
            Some((13.0, 13.0)),
            0.70,
            &BTreeSet::new(),
            true,
            &mut ext,
        );
        assert!(owned_small.is_empty(), "army < 1400 must not launch drops");

        // 2. Increase to 30 Marines = 1500 (>= 1400), but post_opening = false stays blocked at L5600.
        for t in 32..40 {
            w.allies.insert(t, unit(t, 48, 5.0, 5.0));
        }
        let owned_pre = ctrl.plan_with_handoff(
            &w,
            &data,
            &map,
            Some((3.0, 3.0)),
            None,
            Some((13.0, 13.0)),
            0.70,
            &BTreeSet::new(),
            false,
            &mut ext,
        );
        assert!(
            owned_pre.is_empty(),
            "post_opening = false at L5600 must stay blocked"
        );

        // 3. With matching enemy army (28 enemy Marines = 1400 -> spare_army_val = 310 < 600),
        //    drop stays blocked even when own_mobile_val >= 1400.
        for t in 200..228 {
            w.enemies.insert(t, unit(t, 48, 13.0, 13.0));
        }
        let owned_even = ctrl.plan_with_handoff(
            &w,
            &data,
            &map,
            Some((3.0, 3.0)),
            None,
            Some((13.0, 13.0)),
            0.70,
            &BTreeSet::new(),
            true,
            &mut ext,
        );
        assert!(
            owned_even.is_empty(),
            "spare_army_val < 600 must block drops even at >= 1400 own army"
        );

        // 4. Clear enemy parity pressure -> spare_army_val >= 600 & own_mobile_val >= 1400
        //    at L5600 (4:10) unlocks the drop immediately without waiting for 6720L!
        w.enemies.clear();
        let owned_go = ctrl.plan_with_handoff(
            &w,
            &data,
            &map,
            Some((3.0, 3.0)),
            None,
            Some((13.0, 13.0)),
            0.70,
            &BTreeSet::new(),
            true,
            &mut ext,
        );
        assert!(
            owned_go.contains(&1),
            "post-opening army >= 1400 with spare >= 600 must launch drop at L5600 without waiting for 6720L"
        );
    }
}
