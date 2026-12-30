//! Early-game pro worker scouting (Random + known matchups) and Zerg early Overlord
//! perimeter spread (`0:03..5:00`). Strictly uses visible `World` observations only
//! (zero fog-of-war cheating) and respects single-unit ownership per tick.

use mothman::{
    actions::Target,
    arbitration::Intent,
    economy::{ProductionSlot, WorkerRace},
    perception::worker,
    scheduler::Candidate,
    transport::game::Sc2Race,
    world::{MapInfo, Unit, UnitData, World},
};
use std::{collections::BTreeMap, num::NonZeroU32};

pub(super) const SOURCE: u32 = 35;

const MOVE: u32 = 16;
const SMART_GATHER: u32 = 3666;
const OVERLORD: u32 = 106;
const MAX_SCOUT_TICK: u32 = 3808; // ~2:50 Faster
const MAX_RESCOUT_TICK: u32 = 2688; // ~2:00 Faster
const MAX_OVERLORD_EARLY_TICK: u32 = 6720; // 5:00 Faster

#[derive(Default)]
pub(super) struct WorkerScout {
    scout_tag: Option<u64>,
    dispatched_tick: Option<u32>,
    rescouts: u8,
    done: bool,
    returning: bool,
    visited_spawns: Vec<(f32, f32)>,
    checked_natural: bool,
    overlord_targets: BTreeMap<u64, (f32, f32)>,
    overlord_peel_until: BTreeMap<u64, u32>,
}

fn dist(a: (f32, f32), b: (f32, f32)) -> f32 {
    (a.0 - b.0).hypot(a.1 - b.1)
}

fn clamp_map(map: &MapInfo, pt: (f32, f32)) -> (f32, f32) {
    let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
    let x = pt.0.clamp(
        lo_x as f32 + 2.0,
        (hi_x as f32 - 2.0).max(lo_x as f32 + 2.0),
    );
    let y = pt.1.clamp(
        lo_y as f32 + 2.0,
        (hi_y as f32 - 2.0).max(lo_y as f32 + 2.0),
    );
    (x, y)
}

fn home_position(world: &World) -> Option<(f32, f32)> {
    mothman::local::building::home_hall(world).map(|h| (h.x, h.y))
}

fn candidate_spawns(map: &MapInfo, home: (f32, f32)) -> Vec<(f32, f32)> {
    let mut spawns: Vec<(f32, f32)> = map
        .start_locations
        .iter()
        .copied()
        .filter(|&p| dist(p, home) > 25.0)
        .collect();
    spawns.sort_by(|a, b| {
        dist(*a, home)
            .total_cmp(&dist(*b, home))
            .then(a.0.total_cmp(&b.0))
            .then(a.1.total_cmp(&b.1))
    });
    spawns
}

fn natural_perch(map: &MapInfo, spawn: (f32, f32), offset_toward_center: f32) -> (f32, f32) {
    let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
    let cx = 0.5 * (lo_x + hi_x) as f32;
    let cy = 0.5 * (lo_y + hi_y) as f32;
    let dx = cx - spawn.0;
    let dy = cy - spawn.1;
    let len = dx.hypot(dy).max(1.0);
    clamp_map(
        map,
        (
            spawn.0 + dx / len * offset_toward_center,
            spawn.1 + dy / len * offset_toward_center,
        ),
    )
}

fn home_mineral_patch(world: &World, home: (f32, f32)) -> Option<u64> {
    world
        .neutral
        .values()
        .filter(|p| {
            p.mineral_contents > 0
                && !world.dead_units.contains(&p.tag)
                && dist((p.x, p.y), home) <= 12.0
        })
        .min_by(|a, b| {
            dist((a.x, a.y), home)
                .total_cmp(&dist((b.x, b.y), home))
                .then(a.tag.cmp(&b.tag))
        })
        .map(|p| p.tag)
}

fn alive(world: &World, u: &Unit) -> bool {
    u.health > 0.0 && u.progress >= 1.0 && !u.hallucination && !world.dead_units.contains(&u.tag)
}

fn carrying_or_busy_non_mineral(u: &Unit) -> bool {
    u.orders.first().is_some_and(|o| {
        // Allow idle or ordinary mineral harvest; skip builders, gas workers, and return-cargo.
        !matches!(o.ability, 1 | 295 | 298 | 1183 | 3666)
    })
}

impl WorkerScout {
    pub(super) fn dispatched_tick(&self) -> Option<u32> {
        self.dispatched_tick
    }

    #[cfg(test)]
    pub(super) fn active_scout_tag(&self) -> Option<u64> {
        self.scout_tag
    }

    /// Propose early worker scout commands (mandatory 13-14 supply vs Random/unknown,
    /// pro 16-17 supply vs known matchups) AND Zerg `0:03..5:00` Overlord perimeter spread.
    /// Must run BEFORE `mining.propose*` so the scout is excluded from mining automatically.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn propose(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        race: WorkerRace,
        resolved_opponent: Option<Sc2Race>,
        rush_goal: bool,
        enabled: bool,
        perimeter_watch_points: &[(f32, f32)],
        slots: &[ProductionSlot],
        external: &mut Vec<Candidate>,
    ) {
        if !enabled {
            return;
        }
        let Some(home) = home_position(world) else {
            return;
        };
        let spawns = candidate_spawns(map, home);
        if spawns.is_empty() {
            return;
        }
        self.propose_worker(
            world,
            data,
            map,
            race,
            resolved_opponent,
            rush_goal,
            home,
            &spawns,
            slots,
            external,
        );
        if race == WorkerRace::Zerg && world.tick >= 64 && world.tick < MAX_OVERLORD_EARLY_TICK {
            self.propose_overlord_spread(
                world,
                data,
                map,
                home,
                &spawns,
                perimeter_watch_points,
                slots,
                external,
            );
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn propose_worker(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        race: WorkerRace,
        resolved_opponent: Option<Sc2Race>,
        rush_goal: bool,
        home: (f32, f32),
        spawns: &[(f32, f32)],
        slots: &[ProductionSlot],
        external: &mut Vec<Candidate>,
    ) {
        if self.done {
            return;
        }
        // Decide whether this matchup/profile wants a worker scout at all.
        let trigger_supply: Option<u32> = if resolved_opponent.is_none() {
            // Mandatory fast Random/unknown opponent scout.
            Some(if race == WorkerRace::Terran { 14 } else { 13 })
        } else if rush_goal {
            // Rush builds only worker-scout on multi-spawn (> 2 player) maps to locate target.
            (spawns.len() > 1).then_some(13)
        } else {
            match race {
                WorkerRace::Protoss => Some(16),
                WorkerRace::Terran => Some(17),
                WorkerRace::Zerg => {
                    if resolved_opponent == Some(Sc2Race::Protoss) || spawns.len() > 1 {
                        Some(17)
                    } else {
                        None
                    }
                }
            }
        };

        // Check existing scout survival / completion first.
        if let Some(tag) = self.scout_tag {
            let Some(scout) = world.allies.get(&tag).filter(|u| alive(world, u)) else {
                self.scout_tag = None;
                if resolved_opponent.is_none()
                    && self.rescouts == 0
                    && world.tick < MAX_RESCOUT_TICK
                {
                    self.rescouts = 1;
                } else {
                    self.done = true;
                    return;
                }
                // Fall through to pick 1 rescout if needed.
                return;
            };
            if slots.iter().any(|s| s.producer.0 == tag)
                || external.iter().any(|c| c.tags.contains(&tag))
            {
                return;
            }
            // Mark spawns visited by proximity or live vision near enemy structures.
            for &sp in spawns {
                if self.visited_spawns.iter().any(|&v| dist(v, sp) < 4.0) {
                    continue;
                }
                let near_scout = dist((scout.x, scout.y), sp) <= 9.5;
                let visible_near =
                    dist((scout.x, scout.y), sp) <= 15.0 && world.visibility(sp.0, sp.1) == Some(2);
                let enemy_base_seen = world.enemies.values().any(|e| {
                    !e.hallucination
                        && !world.dead_units.contains(&e.tag)
                        && dist((e.x, e.y), sp) <= 14.0
                        && data.units.get(&e.kind).is_some_and(|k| k.structure)
                });
                if near_scout || visible_near || enemy_base_seen {
                    self.visited_spawns.push(sp);
                }
            }
            let enemy_spawn = spawns
                .iter()
                .copied()
                .find(|&sp| {
                    world.enemies.values().any(|e| {
                        !e.hallucination
                            && !world.dead_units.contains(&e.tag)
                            && dist((e.x, e.y), sp) <= 18.0
                    })
                })
                .or_else(|| (spawns.len() == 1).then_some(spawns[0]));
            if let Some(esp) = enemy_spawn {
                let nat = natural_perch(map, esp, 16.0);
                if dist((scout.x, scout.y), nat) <= 9.0
                    || (dist((scout.x, scout.y), nat) <= 14.0
                        && world.visibility(nat.0, nat.1) == Some(2))
                {
                    self.checked_natural = true;
                }
            }

            let max_hp = (scout.health_max + scout.shield_max).max(1.0);
            let hp_ratio = (scout.health + scout.shield) / max_hp;
            let nearby_combat_threat = world.enemies.values().any(|e| {
                e.health > 0.0
                    && !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && !worker(e)
                    && data
                        .units
                        .get(&e.kind)
                        .is_some_and(|k| !k.structure && k.ground_range > 0.0)
                    && dist((e.x, e.y), (scout.x, scout.y)) <= 8.5
            });
            let home_in_danger = world.enemies.values().any(|e| {
                e.health > 0.0
                    && !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && dist((e.x, e.y), home) <= 18.0
                    && data
                        .units
                        .get(&e.kind)
                        .is_some_and(|k| !k.structure && k.ground_range > 0.0)
            });
            let all_spawns_visited = spawns
                .iter()
                .all(|&sp| self.visited_spawns.iter().any(|&v| dist(v, sp) < 4.0));
            let tour_complete =
                resolved_opponent.is_some() && all_spawns_visited && self.checked_natural;
            if hp_ratio < 0.60
                || (resolved_opponent.is_some() && nearby_combat_threat)
                || home_in_danger
                || world.tick >= MAX_SCOUT_TICK
                || tour_complete
            {
                self.returning = true;
            }

            if self.returning {
                if dist((scout.x, scout.y), home) <= 12.0 {
                    self.scout_tag = None;
                    self.done = true;
                    return;
                }
                if let Some(patch) = home_mineral_patch(world, home) {
                    let already_returning = scout
                        .orders
                        .first()
                        .is_some_and(|o| o.ability == SMART_GATHER && o.target == patch);
                    if !already_returning {
                        external.push(Candidate {
                            source: SOURCE,
                            intent: Intent::Routine,
                            ability: SMART_GATHER,
                            tags: vec![tag],
                            target: Target::Unit(patch),
                            value: 1,
                            events: NonZeroU32::MIN,
                        });
                    }
                    self.scout_tag = None;
                    self.done = true;
                    return;
                }
                let already_moving_home = scout.orders.first().is_some_and(|o| {
                    o.ability == MOVE && o.point.is_some_and(|p| dist(p, home) <= 4.0)
                });
                if !already_moving_home {
                    external.push(Candidate {
                        source: SOURCE,
                        intent: Intent::Routine,
                        ability: MOVE,
                        tags: vec![tag],
                        target: Target::Point {
                            x: home.0,
                            y: home.1,
                        },
                        value: 1,
                        events: NonZeroU32::MIN,
                    });
                }
                return;
            }

            // Pick next unvisited spawn; if all visited, check enemy natural perch once.
            let next_goal = spawns
                .iter()
                .copied()
                .find(|&sp| !self.visited_spawns.iter().any(|&v| dist(v, sp) < 4.0))
                .or_else(|| {
                    (!self.checked_natural)
                        .then(|| enemy_spawn.map(|esp| natural_perch(map, esp, 16.0)))
                        .flatten()
                });
            if let Some(goal) = next_goal {
                let already_headed = scout.orders.first().is_some_and(|o| {
                    o.ability == MOVE && o.point.is_some_and(|p| dist(p, goal) <= 3.5)
                });
                if !already_headed {
                    external.push(Candidate {
                        source: SOURCE,
                        intent: Intent::Routine,
                        ability: MOVE,
                        tags: vec![tag],
                        target: Target::Point {
                            x: goal.0,
                            y: goal.1,
                        },
                        value: 2,
                        events: NonZeroU32::MIN,
                    });
                }
            }
            return;
        }

        // Dispatch a fresh worker scout when trigger supply is reached.
        let Some(trigger) = trigger_supply else {
            return;
        };
        if world.tick >= MAX_SCOUT_TICK || world.food_used < trigger {
            return;
        }
        let target = spawns[0];
        let mut candidates: Vec<&Unit> = world
            .allies
            .values()
            .filter(|u| {
                u.kind == race.worker_type()
                    && alive(world, u)
                    && !carrying_or_busy_non_mineral(u)
                    && !slots.iter().any(|s| s.producer.0 == u.tag)
                    && !external.iter().any(|c| c.tags.contains(&u.tag))
            })
            .collect();
        candidates.sort_by(|a, b| {
            dist((a.x, a.y), target)
                .total_cmp(&dist((b.x, b.y), target))
                .then(a.tag.cmp(&b.tag))
        });
        let Some(chosen) = candidates.first() else {
            return;
        };
        self.scout_tag = Some(chosen.tag);
        self.dispatched_tick.get_or_insert(world.tick);
        self.returning = false;
        external.push(Candidate {
            source: SOURCE,
            intent: Intent::Routine,
            ability: MOVE,
            tags: vec![chosen.tag],
            target: Target::Point {
                x: target.0,
                y: target.1,
            },
            value: 2,
            events: NonZeroU32::MIN,
        });
    }

    #[allow(clippy::too_many_arguments)]
    fn propose_overlord_spread(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        home: (f32, f32),
        spawns: &[(f32, f32)],
        perimeter_watch_points: &[(f32, f32)],
        slots: &[ProductionSlot],
        external: &mut Vec<Candidate>,
    ) {
        // Prune dead Overlords from assignments.
        self.overlord_targets
            .retain(|tag, _| world.allies.get(tag).is_some_and(|u| alive(world, u)));
        self.overlord_peel_until
            .retain(|tag, &mut until| world.tick < until && world.allies.contains_key(tag));

        // 1. Live AA peel for any Overlord threatened by visible anti-air or taking damage.
        let mut overlords: Vec<&Unit> = world
            .allies
            .values()
            .filter(|u| {
                u.kind == OVERLORD
                    && alive(world, u)
                    && !slots.iter().any(|s| s.producer.0 == u.tag)
                    && !external.iter().any(|c| c.tags.contains(&u.tag))
            })
            .collect();
        overlords.sort_unstable_by_key(|u| u.tag);

        for &ov in &overlords {
            let wounded = ov.health < ov.health_max.max(1.0) * 0.92;
            let mut threat_x = 0.0_f32;
            let mut threat_y = 0.0_f32;
            let mut threat_n = 0usize;
            for e in world.enemies.values() {
                if e.health <= 0.0 || e.hallucination || world.dead_units.contains(&e.tag) {
                    continue;
                }
                let Some(k) = data.units.get(&e.kind) else {
                    continue;
                };
                if k.air_range <= 0.0 {
                    continue;
                }
                let d = dist((e.x, e.y), (ov.x, ov.y));
                let danger_r = (k.air_range + ov.radius + e.radius + 4.5).max(11.0);
                if d <= danger_r || (wounded && d <= 15.0) {
                    threat_x += e.x;
                    threat_y += e.y;
                    threat_n += 1;
                }
            }
            if threat_n > 0 {
                let cx = threat_x / threat_n as f32;
                let cy = threat_y / threat_n as f32;
                let ax = ov.x - cx;
                let ay = ov.y - cy;
                let alen = ax.hypot(ay).max(0.01);
                let hx = home.0 - ov.x;
                let hy = home.1 - ov.y;
                let hlen = hx.hypot(hy).max(0.01);
                let dx = ax / alen * 0.65 + hx / hlen * 0.35;
                let dy = ay / alen * 0.65 + hy / hlen * 0.35;
                let dlen = dx.hypot(dy).max(0.01);
                let peel_pt = clamp_map(map, (ov.x + dx / dlen * 10.0, ov.y + dy / dlen * 10.0));
                self.overlord_targets.remove(&ov.tag);
                self.overlord_peel_until
                    .insert(ov.tag, world.tick.saturating_add(112));
                let already_peeling = ov.orders.first().is_some_and(|o| {
                    o.ability == MOVE && o.point.is_some_and(|p| dist(p, peel_pt) <= 3.0)
                });
                if !already_peeling {
                    external.push(Candidate {
                        source: SOURCE,
                        intent: Intent::Escape,
                        ability: MOVE,
                        tags: vec![ov.tag],
                        target: Target::Point {
                            x: peel_pt.0,
                            y: peel_pt.1,
                        },
                        value: 3,
                        events: NonZeroU32::MIN,
                    });
                }
            }
        }

        // 2. Build ordered target list: 1st Overlord to safe perch outside enemy natural,
        //    2nd-4th Overlords to perimeter watch points (>= 22t from home, >= 14t apart).
        let mut desired_perches: Vec<(f32, f32)> = Vec::new();
        desired_perches.push(natural_perch(map, spawns[0], 24.0));
        if world.tick >= 672 {
            for &pt in perimeter_watch_points {
                if dist(pt, home) < 22.0 {
                    continue;
                }
                if desired_perches.iter().any(|&p| dist(p, pt) < 14.0) {
                    continue;
                }
                desired_perches.push(clamp_map(map, pt));
                if desired_perches.len() >= 4 {
                    break;
                }
            }
        }

        // Assign unassigned healthy non-peeling Overlords to open perches.
        for perch in desired_perches {
            let covered = self
                .overlord_targets
                .values()
                .any(|&t| dist(t, perch) < 10.0);
            if covered {
                continue;
            }
            let aa_at_perch = world.enemies.values().any(|e| {
                e.health > 0.0
                    && !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && dist((e.x, e.y), perch) <= 13.0
                    && data.units.get(&e.kind).is_some_and(|k| k.air_range > 0.0)
            });
            if aa_at_perch {
                continue;
            }
            let candidate = overlords.iter().copied().find(|ov| {
                !self.overlord_targets.contains_key(&ov.tag)
                    && !self.overlord_peel_until.contains_key(&ov.tag)
                    && ov.health >= ov.health_max.max(1.0) * 0.95
            });
            if let Some(ov) = candidate {
                self.overlord_targets.insert(ov.tag, perch);
            }
        }

        // Issue MOVE orders with 3.5t hysteresis for assigned Overlords not yet at perch.
        for (&tag, &perch) in &self.overlord_targets {
            let Some(ov) = world.allies.get(&tag) else {
                continue;
            };
            if self.overlord_peel_until.contains_key(&tag)
                || external.iter().any(|c| c.tags.contains(&tag))
                || dist((ov.x, ov.y), perch) <= 3.5
            {
                continue;
            }
            let already_headed = ov.orders.first().is_some_and(|o| {
                o.ability == MOVE && o.point.is_some_and(|p| dist(p, perch) <= 3.5)
            });
            if !already_headed {
                external.push(Candidate {
                    source: SOURCE,
                    intent: Intent::Routine,
                    ability: MOVE,
                    tags: vec![tag],
                    target: Target::Point {
                        x: perch.0,
                        y: perch.1,
                    },
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, UnitType};

    fn test_map() -> MapInfo {
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff; 32]);
        let mut map = MapInfo::decode(&raw).unwrap();
        map.width = 160;
        map.height = 160;
        map.playable = ((8, 8), (152, 152));
        map.start_locations = vec![(128.0, 128.0)];
        map
    }

    fn test_world(race: WorkerRace, food_used: u32, tick: u32) -> World {
        let mut world = World {
            tick,
            food_used,
            food_cap: 23,
            ..Default::default()
        };
        let hall_kind = match race {
            WorkerRace::Terran => 18,
            WorkerRace::Protoss => 59,
            WorkerRace::Zerg => 86,
        };
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: hall_kind,
                x: 32.0,
                y: 32.0,
                health: 1500.0,
                health_max: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        world.allies.insert(
            10,
            Unit {
                tag: 10,
                kind: race.worker_type(),
                x: 30.0,
                y: 30.0,
                health: 40.0,
                health_max: 40.0,
                shield: 20.0,
                shield_max: 20.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        world.neutral.insert(
            500,
            Unit {
                tag: 500,
                kind: 341,
                x: 26.0,
                y: 30.0,
                mineral_contents: 1500,
                ..Default::default()
            },
        );
        world
    }

    #[test]
    fn random_opponent_dispatches_early_worker_scout_and_retreats_when_wounded() {
        let map = test_map();
        let data = UnitData::default();
        let mut scout = WorkerScout::default();
        let mut world = test_world(WorkerRace::Protoss, 13, 300);
        let mut external = Vec::new();
        scout.propose(
            &world,
            &data,
            &map,
            WorkerRace::Protoss,
            None,
            false,
            true,
            &[],
            &[],
            &mut external,
        );
        assert_eq!(external.len(), 1);
        assert_eq!(external[0].source, SOURCE);
        assert_eq!(external[0].ability, MOVE);
        assert_eq!(external[0].tags, vec![10]);
        assert_eq!(external[0].target, Target::Point { x: 128.0, y: 128.0 });
        assert_eq!(scout.dispatched_tick(), Some(300));
        assert_eq!(scout.active_scout_tag(), Some(10));

        // Once wounded below 60% combined HP+Shield, scout recalls to home mineral patch.
        world.tick = 1200;
        let u = world.allies.get_mut(&10).unwrap();
        u.x = 120.0;
        u.y = 120.0;
        u.shield = 0.0;
        u.health = 20.0;
        external.clear();
        scout.propose(
            &world,
            &data,
            &map,
            WorkerRace::Protoss,
            Some(Sc2Race::Terran),
            false,
            true,
            &[],
            &[],
            &mut external,
        );
        assert_eq!(external.len(), 1);
        assert_eq!(external[0].ability, SMART_GATHER);
        assert_eq!(external[0].target, Target::Unit(500));
        assert_eq!(scout.active_scout_tag(), None);
    }

    #[test]
    fn disabled_mode_emits_zero_commands_for_tactical_drills() {
        let map = test_map();
        let data = UnitData::default();
        let mut scout = WorkerScout::default();
        let world = test_world(WorkerRace::Terran, 18, 400);
        let mut external = Vec::new();
        scout.propose(
            &world,
            &data,
            &map,
            WorkerRace::Terran,
            None,
            false,
            false,
            &[],
            &[],
            &mut external,
        );
        assert!(external.is_empty());
    }

    #[test]
    fn zerg_overlord_spreads_to_perimeter_and_peels_from_anti_air() {
        let map = test_map();
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.0,
                air_range: 5.0,
                ..Default::default()
            },
        );
        let mut scout = WorkerScout::default();
        let mut world = test_world(WorkerRace::Zerg, 14, 700);
        world.allies.insert(
            20,
            Unit {
                tag: 20,
                kind: OVERLORD,
                x: 34.0,
                y: 34.0,
                health: 200.0,
                health_max: 200.0,
                progress: 1.0,
                flying: true,
                radius: 1.0,
                ..Default::default()
            },
        );
        world.allies.insert(
            21,
            Unit {
                tag: 21,
                kind: OVERLORD,
                x: 35.0,
                y: 35.0,
                health: 200.0,
                health_max: 200.0,
                progress: 1.0,
                flying: true,
                radius: 1.0,
                ..Default::default()
            },
        );
        let watch = vec![(80.0, 40.0), (40.0, 80.0)];
        let mut external = Vec::new();
        scout.propose(
            &world,
            &data,
            &map,
            WorkerRace::Zerg,
            Some(Sc2Race::Terran),
            false,
            true,
            &watch,
            &[],
            &mut external,
        );
        assert_eq!(external.len(), 2);
        assert!(
            external
                .iter()
                .all(|c| c.ability == MOVE && c.source == SOURCE)
        );

        // Enemy Marine approaches Overlord 20 -> immediate AA Escape peel away from Marine.
        world.tick = 1400;
        let ov20 = world.allies.get_mut(&20).unwrap();
        ov20.x = 110.0;
        ov20.y = 110.0;
        ov20.orders = vec![Order {
            ability: MOVE,
            point: Some((112.0, 112.0)),
            ..Default::default()
        }];
        world.enemies.insert(
            99,
            Unit {
                tag: 99,
                kind: 48,
                x: 115.0,
                y: 115.0,
                health: 45.0,
                health_max: 45.0,
                progress: 1.0,
                radius: 0.375,
                ..Default::default()
            },
        );
        external.clear();
        scout.propose(
            &world,
            &data,
            &map,
            WorkerRace::Zerg,
            Some(Sc2Race::Terran),
            false,
            true,
            &watch,
            &[],
            &mut external,
        );
        let peel = external
            .iter()
            .find(|c| c.tags == vec![20])
            .expect("overlord 20 must peel from Marine AA");
        assert_eq!(peel.intent, Intent::Escape);
        if let Target::Point { x, y } = peel.target {
            assert!(
                x < 110.0 && y < 110.0,
                "peel should move away from (115,115)"
            );
        } else {
            panic!("expected point target");
        }
    }
}
