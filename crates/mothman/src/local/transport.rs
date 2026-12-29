//! Tactical transport controller for Terran Medivacs (54) and Protoss Warp Prisms (81/136).
//! Enforces Invariant #1 (Single Unit Owner Per Tick) by reporting every unit tag currently
//! controlled by an active transport mission so Operations/Squads/ProCombatV2 do not conflict.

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

const SMART: u32 = 1;
const MOVE: u32 = 16;
const MEDIVAC_UNLOAD_ALL_AT: u32 = 396;
const WARP_PRISM_UNLOAD_ALL_AT: u32 = 913;
const WARP_PRISM_PHASING_MODE: u32 = 1528;
const WARP_PRISM_TRANSPORT_MODE: u32 = 1530;
const MEDIVAC_BOOST: u32 = 2116;
const LOAD_TRANSPORT: u32 = 3668;

type Point = (f32, f32);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum DropPhase {
    Boarding,
    Transit,
    Unloading,
}

#[derive(Clone, Debug)]
struct DropMission {
    cargo: Vec<u64>,
    waypoint: Point,
    target: Point,
    phase: DropPhase,
    started_tick: u32,
    boosted_tick: Option<u32>,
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

impl TransportController {
    /// Plan Medivac drops/rescues and Warp Prism forward-warp/rescue actions.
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
        active_front_tags: &BTreeSet<u64>,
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
                            {
                                owned.insert(ctag);
                                if cu.orders.first().is_none_or(|o| o.target != ship_tag) {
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
                            ability: MEDIVAC_UNLOAD_ALL_AT,
                            tags: vec![ship_tag],
                            target: Target::Point {
                                x: mission.target.0,
                                y: mission.target.1,
                            },
                            value: 3,
                            events: NonZeroU32::MIN,
                        });
                    } else {
                        if mission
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
                            o.ability != MOVE || o.point.is_none_or(|p| dist(p, goal) > 2.5)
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
                    if ship.cargo_space_taken <= 0 {
                        finished_ships.push(ship_tag);
                    } else if ship
                        .orders
                        .first()
                        .is_none_or(|o| o.ability != MEDIVAC_UNLOAD_ALL_AT)
                    {
                        external.push(Candidate {
                            source: TRANSPORT_SOURCE,
                            intent: Intent::Routine,
                            ability: MEDIVAC_UNLOAD_ALL_AT,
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

        // 2. Launch at most 1 new Medivac drop when >= 3 healthy Medivacs and >= 90 army supply
        //    exist past 5:00 (so drops never strip healing from a mid-game Bio+Tank push) and
        //    an exposed enemy outer base drop_target is clear of heavy static AA.
        let total_army_supply: f32 = world
            .allies
            .values()
            .filter(|u| alive(world, u) && !matches!(u.kind, 45 | 84 | 104))
            .map(|u| {
                data.units
                    .get(&u.kind)
                    .map_or(0.0, |k| if k.structure { 0.0 } else { k.food_required })
            })
            .sum();
        if now >= 6720
            && self.drops.is_empty()
            && total_army_supply >= 90.0
            && let Some(target) = drop_target
            && static_aa_danger(world, data, target, 2.0).is_none()
        {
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
            if free_meds.len() >= 3 {
                let ship = free_meds[0];
                let mut candidates: Vec<&Unit> = world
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
                candidates.sort_by(|a, b| {
                    dist((a.x, a.y), (ship.x, ship.y))
                        .total_cmp(&dist((b.x, b.y), (ship.x, ship.y)))
                        .then(a.tag.cmp(&b.tag))
                });
                let mut cargo = Vec::new();
                let mut space = 0i32;
                let max_space = ship.cargo_space_max.max(8);
                for u in candidates {
                    let size = if u.kind == 51 { 2 } else { 1 };
                    if space + size <= max_space {
                        cargo.push(u.tag);
                        space += size;
                    }
                }
                if space >= 6 {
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
                    o.ability != MOVE || o.point.is_none_or(|p| dist(p, goal) > 2.5)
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
                ..Default::default()
            },
        );
        data.units.insert(
            MEDIVAC,
            UnitType {
                food_required: 2.0,
                ..Default::default()
            },
        );
        let mut ctrl = TransportController::default();
        let mut w = World {
            tick: 7000,
            ..Default::default()
        };
        for (tag, x) in [(1u64, 4.0f32), (2, 6.0), (3, 7.0)] {
            let mut m = unit(tag, MEDIVAC, x, 4.0);
            m.flying = true;
            w.allies.insert(tag, m);
        }
        // 88 Marines + 3 Medivacs = 94 army supply (>= 90 threshold)
        for t in 10..98 {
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
}
