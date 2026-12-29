//! Dynamic 0..N task-driven operational squad manager (ZERO hardcoded squad cap) plus
//! out-of-combat pro utility triggers (Gateway->WarpGate morph, spent-HT Archon morph,
//! Viper Consume, Nexus Battery Overcharge, and Bunker loading).
//!
//! Enforces Invariant #1 (Single Unit Owner Per Tick): every unit assigned to a dynamic squad
//! is explicitly returned in `owned_tags` so legacy `Operations` never double-commands it,
//! and any unit in `active_front_tags` or `transport_owned` stays strictly under its owner.

use mothman::{
    actions::Target,
    arbitration::Intent,
    defense::pro_policy::is_immobile_unit,
    perception::{enemy_visible, town_hall, worker},
    scheduler::Candidate,
    world::{MapInfo, Unit, UnitData, World},
};
use std::{
    collections::{BTreeMap, BTreeSet},
    num::NonZeroU32,
};

pub const SQUAD_SOURCE: u32 = 9;

const SMART: u32 = 1;
const MOVE: u32 = 16;
const ATTACK: u32 = 23;
const MORPH_WARP_GATE: u32 = 1518;
const MORPH_ARCHON: u32 = 1766;
const VIPER_CONSUME: u32 = 2073;
const BATTERY_OVERCHARGE: u32 = 4107;
const MIN_DYNAMIC_SQUAD_TICK: u32 = 6720; // 5:00 - strict opening neutrality (< 5:00 untouched)

type Point = (f32, f32);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SquadRole {
    FlankBackstab,
    PreStagedRunby,
    LocalDefend,
    Spot,
    Cleanup,
}

#[derive(Clone, Debug)]
pub struct Squad {
    pub id: u32,
    pub role: SquadRole,
    pub goal: Point,
    pub waypoint: Option<Point>,
    pub members: Vec<u64>,
    pub created_tick: u32,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct OpsDirectives {
    pub main_push: Option<Point>,
    pub flank_backstab: Option<Point>,
    pub runby_target: Option<Point>,
    pub rally_hub: Option<Point>,
    pub defend_anchor: Option<Point>,
    pub spot_target: Option<Point>,
    /// 0 = stream, 1 = batch_hold, 2 = divert_home
    pub reinforce_mode: u8,
}

#[derive(Default)]
pub struct SquadManager {
    next_id: u32,
    pub squads: Vec<Squad>,
    last_overcharge_tick: u32,
    last_consume_tick: BTreeMap<u64, u32>,
    last_archon_tick: u32,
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

fn is_support_caster(kind: u32) -> bool {
    matches!(
        kind,
        54 | 56 | 75 | 81 | 82 | 111 | 129 | 136 | 498 | 499 | 502 | 694
    )
}

fn is_fast_raider(kind: u32) -> bool {
    matches!(kind, 9 | 53 | 73 | 76 | 105 | 311)
}

fn is_fragile_or_slow_reinf(kind: u32) -> bool {
    matches!(kind, 4 | 33 | 75 | 83 | 107 | 499 | 502 | 688)
}

fn is_spotter_unit(kind: u32) -> bool {
    matches!(kind, 48 | 73 | 105)
}

fn unit_val(kind: u32, data: &UnitData) -> f32 {
    data.units.get(&kind).map_or(75.0, |k| {
        let mut m = k.mineral_cost as f32;
        if kind == 105 {
            m *= 0.5;
        }
        (m + k.vespene_cost as f32).max(25.0)
    })
}

fn clamp_map(map: &MapInfo, (x, y): Point) -> Point {
    let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
    let x_min = (lo_x as f32 + 2.0).min(hi_x as f32 - 2.0);
    let x_max = (hi_x as f32 - 2.0).max(x_min);
    let y_min = (lo_y as f32 + 2.0).min(hi_y as f32 - 2.0);
    let y_max = (hi_y as f32 - 2.0).max(y_min);
    (x.clamp(x_min, x_max), y.clamp(y_min, y_max))
}

fn off_axis_waypoint(map: &MapInfo, start: Point, goal: Point, side: f32) -> Point {
    let mid = ((start.0 + goal.0) * 0.5, (start.1 + goal.1) * 0.5);
    let dx = goal.0 - start.0;
    let dy = goal.1 - start.1;
    let len = dx.hypot(dy).max(1.0);
    let perp = (-dy / len, dx / len);
    let offset = (len * 0.30).clamp(12.0, 26.0) * side;
    clamp_map(map, (mid.0 + perp.0 * offset, mid.1 + perp.1 * offset))
}

impl SquadManager {
    fn alloc_id(&mut self) -> u32 {
        self.next_id = self.next_id.saturating_add(1);
        self.next_id
    }

    /// Plan dynamic 0..N operational squads and out-of-combat pro utility abilities.
    /// Strict no-op before `MIN_DYNAMIC_SQUAD_TICK` (5:00) to guarantee 24/24 opening pairs.
    /// Returns the set of unit tags exclusively commanded by `SquadManager` this tick.
    #[allow(clippy::too_many_arguments)]
    pub fn plan(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        home: Option<Point>,
        all_combat_tags: &[u64],
        active_front_tags: &BTreeSet<u64>,
        transport_owned: &BTreeSet<u64>,
        directives: OpsDirectives,
        external: &mut Vec<Candidate>,
    ) -> BTreeSet<u64> {
        let mut owned = BTreeSet::new();
        let now = world.tick;
        if now < MIN_DYNAMIC_SQUAD_TICK {
            return owned;
        }

        // 0. Pro macro/tactical building & unit utilities (always safe past 5:00).
        self.propose_utilities(
            world,
            data,
            active_front_tags,
            transport_owned,
            &mut owned,
            external,
        );

        // Prune dead, immobile/sieged/burrowed, or 0-weapon units and empty/expired squads.
        for sq in &mut self.squads {
            sq.members.retain(|t| {
                world.allies.get(t).is_some_and(|u| {
                    alive(world, u)
                        && !is_immobile_unit(u, data)
                        && !is_support_caster(u.kind)
                        && (sq.role == SquadRole::Spot
                            || data
                                .units
                                .get(&u.kind)
                                .is_some_and(|k| k.ground_range > 0.0 || k.air_range > 0.0))
                })
            });
        }
        self.squads.retain(|sq| {
            !sq.members.is_empty()
                && match sq.role {
                    SquadRole::LocalDefend => now.saturating_sub(sq.created_tick) <= 336,
                    SquadRole::PreStagedRunby | SquadRole::FlankBackstab => {
                        now.saturating_sub(sq.created_tick) <= 1008
                    }
                    _ => true,
                }
        });

        let visible_enemies: Vec<&Unit> = world
            .enemies
            .values()
            .filter(|e| {
                e.health > 0.0
                    && !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && enemy_visible(world, e)
            })
            .collect();

        // Available pool: combat units not in active_front_tags, not owned by transport, not already in a squad.
        let mut in_squad: BTreeSet<u64> = self
            .squads
            .iter()
            .flat_map(|s| s.members.iter().copied())
            .collect();
        let total_army_supply: f32 = all_combat_tags
            .iter()
            .filter_map(|t| world.allies.get(t))
            .filter(|u| alive(world, u) && !worker(u))
            .map(|u| data.units.get(&u.kind).map_or(1.0, |k| k.food_required))
            .sum();

        // 1. Proportionate Counter-Runby LocalDefend (0..N squads, one per raided friendly base!):
        //    Includes emerging/active Nydus Worms (142/491) as top-priority base defense triggers.
        //    Allocates ONLY nearby defenders up to 1.35x local enemy value (NEVER pulls main push!).
        let mut bases: Vec<&Unit> = world
            .allies
            .values()
            .filter(|u| town_hall(u, world) && alive(world, u))
            .collect();
        bases.sort_unstable_by_key(|u| u.tag);

        let mut defend_anchors: Vec<Point> = bases.iter().map(|b| (b.x, b.y)).collect();
        if let Some(da) = directives.defend_anchor
            && defend_anchors.iter().all(|&p| dist(p, da) > 10.0)
        {
            defend_anchors.push(da);
        }

        for bpos in defend_anchors {
            let local_threats: Vec<&Unit> = visible_enemies
                .iter()
                .copied()
                .filter(|e| {
                    dist(bpos, (e.x, e.y)) <= 16.0
                        && (matches!(e.kind, 142 | 491)
                            || data.units.get(&e.kind).is_some_and(|k| {
                                !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0)
                            }))
                })
                .collect();
            if local_threats.is_empty() {
                continue;
            }
            let threat_val: f32 = local_threats
                .iter()
                .map(|e| {
                    if matches!(e.kind, 142 | 491) {
                        600.0
                    } else {
                        unit_val(e.kind, data)
                    }
                })
                .sum();
            let goal = (local_threats[0].x, local_threats[0].y);
            let need_air = local_threats.iter().any(|e| e.flying);
            let need_ground = local_threats.iter().any(|e| !e.flying);

            // Count already-assigned LocalDefend value at this base.
            let mut assigned_val: f32 = self
                .squads
                .iter()
                .filter(|s| s.role == SquadRole::LocalDefend && dist(s.goal, bpos) <= 18.0)
                .flat_map(|s| s.members.iter())
                .filter_map(|t| world.allies.get(t))
                .map(|u| unit_val(u.kind, data))
                .sum();
            let target_val = (threat_val * 1.35).max(300.0);
            if assigned_val >= target_val {
                continue;
            }

            // Pick closest available home-side defenders within 34t (never yank distant main army!).
            let mut candidates: Vec<&Unit> = all_combat_tags
                .iter()
                .filter_map(|t| world.allies.get(t))
                .filter(|u| {
                    alive(world, u)
                        && !is_immobile_unit(u, data)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && !owned.contains(&u.tag)
                        && !in_squad.contains(&u.tag)
                        && !is_support_caster(u.kind)
                        && dist((u.x, u.y), bpos) <= 34.0
                        && data.units.get(&u.kind).is_some_and(|k| {
                            (!need_air || k.air_range > 0.0)
                                && (!need_ground || k.ground_range > 0.0)
                        })
                })
                .collect();
            candidates.sort_by(|a, b| {
                dist((a.x, a.y), bpos)
                    .total_cmp(&dist((b.x, b.y), bpos))
                    .then(a.tag.cmp(&b.tag))
            });
            let mut picked = Vec::new();
            for u in candidates {
                if assigned_val >= target_val {
                    break;
                }
                picked.push(u.tag);
                in_squad.insert(u.tag);
                assigned_val += unit_val(u.kind, data);
            }
            if !picked.is_empty() {
                let id = self.alloc_id();
                self.squads.push(Squad {
                    id,
                    role: SquadRole::LocalDefend,
                    goal,
                    waypoint: None,
                    members: picked,
                    created_tick: now,
                });
            }
        }

        // 2. Proactive PreStagedRunby Squad when enemy outer base is exposed and army >= 85 supply
        //    (strictly fast raiders only, never stripping core Bio/Tank/Stalker/Hydra army!).
        let has_runby = self
            .squads
            .iter()
            .any(|s| s.role == SquadRole::PreStagedRunby);
        if !has_runby
            && total_army_supply >= 85.0
            && let Some(rgoal) = directives.runby_target
        {
            let mut raiders: Vec<&Unit> = all_combat_tags
                .iter()
                .filter_map(|t| world.allies.get(t))
                .filter(|u| {
                    alive(world, u)
                        && !is_immobile_unit(u, data)
                        && is_fast_raider(u.kind)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && !owned.contains(&u.tag)
                        && !in_squad.contains(&u.tag)
                })
                .collect();
            raiders.sort_by(|a, b| {
                dist((a.x, a.y), rgoal)
                    .total_cmp(&dist((b.x, b.y), rgoal))
                    .then(a.tag.cmp(&b.tag))
            });
            let mut picked = Vec::new();
            let mut sup = 0.0_f32;
            for u in raiders {
                let f = data.units.get(&u.kind).map_or(1.0, |k| k.food_required);
                if sup + f > 12.0 {
                    break;
                }
                picked.push(u.tag);
                sup += f;
            }
            if sup >= 5.0 {
                let start = world
                    .allies
                    .get(&picked[0])
                    .map_or(home.unwrap_or(rgoal), |u| (u.x, u.y));
                let wp = off_axis_waypoint(map, start, rgoal, 1.0);
                for &t in &picked {
                    in_squad.insert(t);
                }
                let id = self.alloc_id();
                self.squads.push(Squad {
                    id,
                    role: SquadRole::PreStagedRunby,
                    goal: rgoal,
                    waypoint: Some(wp),
                    members: picked,
                    created_tick: now,
                });
            }
        }

        // 3. FlankBackstab 180-deg pincer squad when flank_backstab is distinct from main_push
        //    and army >= 115 supply (keep mid-game Bio+Tank/core army 100% cohesive!).
        let has_flank = self
            .squads
            .iter()
            .any(|s| s.role == SquadRole::FlankBackstab);
        if !has_flank
            && total_army_supply >= 115.0
            && let Some(fgoal) = directives.flank_backstab
            && directives
                .main_push
                .is_none_or(|mp| dist(mp, fgoal) >= 24.0)
        {
            let mut flankers: Vec<&Unit> = all_combat_tags
                .iter()
                .filter_map(|t| world.allies.get(t))
                .filter(|u| {
                    alive(world, u)
                        && !is_immobile_unit(u, data)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && !owned.contains(&u.tag)
                        && !in_squad.contains(&u.tag)
                        && !is_support_caster(u.kind)
                        && data.units.get(&u.kind).is_some_and(|k| {
                            !k.structure && k.movement_speed >= 3.1 && k.ground_range > 0.0
                        })
                })
                .collect();
            flankers.sort_by(|a, b| {
                dist((a.x, a.y), fgoal)
                    .total_cmp(&dist((b.x, b.y), fgoal))
                    .then(a.tag.cmp(&b.tag))
            });
            let budget = (total_army_supply * 0.16).clamp(12.0, 18.0);
            let mut picked = Vec::new();
            let mut sup = 0.0_f32;
            for u in flankers {
                let f = data.units.get(&u.kind).map_or(1.0, |k| k.food_required);
                if sup + f > budget {
                    break;
                }
                picked.push(u.tag);
                sup += f;
            }
            if sup >= 10.0 {
                let start = world
                    .allies
                    .get(&picked[0])
                    .map_or(home.unwrap_or(fgoal), |u| (u.x, u.y));
                let wp = off_axis_waypoint(map, start, fgoal, -1.0);
                for &t in &picked {
                    in_squad.insert(t);
                }
                let id = self.alloc_id();
                self.squads.push(Squad {
                    id,
                    role: SquadRole::FlankBackstab,
                    goal: fgoal,
                    waypoint: Some(wp),
                    members: picked,
                    created_tick: now,
                });
            }
        }

        // 4. Xel'Naga / Expansion Spotter (1 cheap unit when army >= 30 supply).
        if total_army_supply >= 30.0
            && let Some(sgoal) = directives.spot_target
            && !self
                .squads
                .iter()
                .any(|s| s.role == SquadRole::Spot && dist(s.goal, sgoal) <= 12.0)
            && self
                .squads
                .iter()
                .filter(|s| s.role == SquadRole::Spot)
                .count()
                < 2
            && let Some(spotter) = all_combat_tags
                .iter()
                .filter_map(|t| world.allies.get(t))
                .filter(|u| {
                    alive(world, u)
                        && is_spotter_unit(u.kind)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && !owned.contains(&u.tag)
                        && !in_squad.contains(&u.tag)
                })
                .min_by(|a, b| {
                    dist((a.x, a.y), sgoal)
                        .total_cmp(&dist((b.x, b.y), sgoal))
                        .then(a.tag.cmp(&b.tag))
                })
        {
            in_squad.insert(spotter.tag);
            let id = self.alloc_id();
            self.squads.push(Squad {
                id,
                role: SquadRole::Spot,
                goal: sgoal,
                waypoint: None,
                members: vec![spotter.tag],
                created_tick: now,
            });
        }

        // 5. Lifted-Building Cleanup squad when enemy lifted structures are visible.
        if let Some(lifted) = visible_enemies
            .iter()
            .copied()
            .find(|e| e.flying && data.units.get(&e.kind).is_some_and(|k| k.structure))
            && !self.squads.iter().any(|s| s.role == SquadRole::Cleanup)
        {
            let lpos = (lifted.x, lifted.y);
            let aa_units: Vec<u64> = all_combat_tags
                .iter()
                .filter_map(|t| world.allies.get(t))
                .filter(|u| {
                    alive(world, u)
                        && !is_immobile_unit(u, data)
                        && !is_support_caster(u.kind)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && !owned.contains(&u.tag)
                        && !in_squad.contains(&u.tag)
                        && data.units.get(&u.kind).is_some_and(|k| k.air_range > 0.0)
                })
                .take(4)
                .map(|u| u.tag)
                .collect();
            if !aa_units.is_empty() {
                for &t in &aa_units {
                    in_squad.insert(t);
                }
                let id = self.alloc_id();
                self.squads.push(Squad {
                    id,
                    role: SquadRole::Cleanup,
                    goal: lpos,
                    waypoint: None,
                    members: aa_units,
                    created_tick: now,
                });
            }
        }

        // 6. Reinforce batch_hold for slow/fragile units near home when OpsPointer signals
        //    batch_hold (mode == 1) and a safe rally_hub exists.
        if directives.reinforce_mode == 1
            && let Some(hub) = directives.rally_hub
        {
            for &tag in all_combat_tags {
                let Some(u) = world.allies.get(&tag) else {
                    continue;
                };
                if !alive(world, u)
                    || !is_fragile_or_slow_reinf(u.kind)
                    || active_front_tags.contains(&tag)
                    || transport_owned.contains(&tag)
                    || owned.contains(&tag)
                    || in_squad.contains(&tag)
                {
                    continue;
                }
                if home.is_some_and(|h| dist((u.x, u.y), h) <= 32.0) {
                    owned.insert(tag);
                    if dist((u.x, u.y), hub) > 6.0
                        && u.orders.first().is_none_or(|o| {
                            o.ability != MOVE || o.point.is_none_or(|p| dist(p, hub) > 3.0)
                        })
                    {
                        external.push(Candidate {
                            source: SQUAD_SOURCE,
                            intent: Intent::Routine,
                            ability: MOVE,
                            tags: vec![tag],
                            target: Target::Point { x: hub.0, y: hub.1 },
                            value: 1,
                            events: NonZeroU32::MIN,
                        });
                    }
                }
            }
        }

        // 7. Attach unarmed casters & mobile supports (HT 75, Viper 499, Infestor 111, Medivac 54,
        //    WidowMine 498, Lurker 502, Disruptor 694, Raven 56) safely behind the armed army
        //    centroid via MOVE (never ATTACK-suiciding; perception::field_army skips them!).
        let army_centroid: Option<Point> = {
            let mut sx = 0.0_f32;
            let mut sy = 0.0_f32;
            let mut n = 0usize;
            for &t in all_combat_tags {
                if let Some(u) = world.allies.get(&t)
                    && alive(world, u)
                    && !is_support_caster(u.kind)
                    && !in_squad.contains(&t)
                    && data.units.get(&u.kind).is_some_and(|k| {
                        !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0)
                    })
                {
                    sx += u.x;
                    sy += u.y;
                    n += 1;
                }
            }
            (n >= 3).then(|| (sx / n as f32, sy / n as f32))
        };
        if let Some(ac) = army_centroid {
            let escort_pt = if let Some(h) = home {
                let dx = h.0 - ac.0;
                let dy = h.1 - ac.1;
                let len = dx.hypot(dy).max(1.0);
                clamp_map(map, (ac.0 + dx / len * 4.5, ac.1 + dy / len * 4.5))
            } else {
                ac
            };
            let mut escort_tags = Vec::new();
            for &t in all_combat_tags {
                if active_front_tags.contains(&t)
                    || transport_owned.contains(&t)
                    || owned.contains(&t)
                    || in_squad.contains(&t)
                {
                    continue;
                }
                let Some(u) = world.allies.get(&t) else {
                    continue;
                };
                if alive(world, u)
                    && matches!(u.kind, 54 | 56 | 75 | 111 | 498 | 499 | 502 | 694)
                    && !u.is_burrowed
                {
                    owned.insert(t);
                    if dist((u.x, u.y), escort_pt) > 5.0
                        && u.orders.first().is_none_or(|o| {
                            o.ability != MOVE || o.point.is_none_or(|p| dist(p, escort_pt) > 3.5)
                        })
                    {
                        escort_tags.push(t);
                    }
                }
            }
            if !escort_tags.is_empty() {
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability: MOVE,
                    tags: escort_tags,
                    target: Target::Point {
                        x: escort_pt.0,
                        y: escort_pt.1,
                    },
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            }
        }

        // 8. Emit movement/attack commands for every active dynamic Squad (skipping units
        //    currently handed over to ProCombatV2 active_front_tags, and NEVER issuing
        //    point-targeted ATTACK (23) to immobile/sieged/burrowed/0-weapon units!).
        self.squads.sort_unstable_by_key(|sq| sq.id);
        for sq in &mut self.squads {
            let free_members: Vec<u64> = sq
                .members
                .iter()
                .copied()
                .filter(|t| {
                    !active_front_tags.contains(t)
                        && !transport_owned.contains(t)
                        && world.allies.get(t).is_some_and(|u| {
                            alive(world, u)
                                && !is_immobile_unit(u, data)
                                && !is_support_caster(u.kind)
                        })
                })
                .collect();
            if free_members.is_empty() {
                continue;
            }
            for &t in &free_members {
                owned.insert(t);
            }
            if let Some(wp) = sq.waypoint {
                let arrived = free_members.iter().any(|t| {
                    world
                        .allies
                        .get(t)
                        .is_some_and(|u| dist((u.x, u.y), wp) <= 8.0)
                });
                if arrived {
                    sq.waypoint = None;
                }
            }
            let (ability, target_pt) = if let Some(wp) = sq.waypoint {
                (MOVE, wp)
            } else if sq.role == SquadRole::Spot {
                (MOVE, sq.goal)
            } else {
                (ATTACK, sq.goal)
            };
            let need_cmd: Vec<u64> = free_members
                .into_iter()
                .filter(|t| {
                    world.allies.get(t).is_some_and(|u| {
                        let has_weapon = data
                            .units
                            .get(&u.kind)
                            .is_some_and(|k| k.ground_range > 0.0 || k.air_range > 0.0);
                        (ability != ATTACK || has_weapon)
                            && dist((u.x, u.y), target_pt) > 3.5
                            && u.orders.first().is_none_or(|o| {
                                o.ability != ability
                                    || o.point.is_none_or(|p| dist(p, target_pt) > 3.5)
                            })
                    })
                })
                .collect();
            if !need_cmd.is_empty() {
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability,
                    tags: need_cmd,
                    target: Target::Point {
                        x: target_pt.0,
                        y: target_pt.1,
                    },
                    value: if sq.role == SquadRole::LocalDefend {
                        3
                    } else {
                        2
                    },
                    events: NonZeroU32::MIN,
                });
            }
        }

        // 9. Active post-200/200 worker trimming when maxed & banked (>= 194 supply, >= 2500m):
        //    send surplus workers above pro endgame cap (44 w/ Orbitals, else 58) forward to
        //    scout/harass so army supply actually climbs to 150-160 instead of stalling at 77 SCVs!
        if world.food_used >= 194 && world.minerals >= 2500 && now.is_multiple_of(32) {
            let orbitals = world
                .allies
                .values()
                .filter(|u| matches!(u.kind, 132 | 134) && alive(world, u))
                .count();
            let target_workers = if orbitals >= 2 { 44usize } else { 58usize };
            let mut live_workers: Vec<&Unit> = world
                .allies
                .values()
                .filter(|u| {
                    worker(u)
                        && alive(world, u)
                        && !owned.contains(&u.tag)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                })
                .collect();
            if live_workers.len() > target_workers
                && let Some(goal) = directives.main_push.or(directives.runby_target)
            {
                let excess = (live_workers.len() - target_workers).min(4);
                live_workers.sort_unstable_by_key(|u| u.tag);
                let trim_tags: Vec<u64> = live_workers
                    .into_iter()
                    .filter(|u| u.orders.first().is_none_or(|o| o.ability != ATTACK))
                    .take(excess)
                    .map(|u| u.tag)
                    .collect();
                if !trim_tags.is_empty() {
                    external.push(Candidate {
                        source: SQUAD_SOURCE,
                        intent: Intent::Routine,
                        ability: ATTACK,
                        tags: trim_tags,
                        target: Target::Point {
                            x: goal.0,
                            y: goal.1,
                        },
                        value: 1,
                        events: NonZeroU32::MIN,
                    });
                }
            }
        }

        owned
    }

    fn propose_utilities(
        &mut self,
        world: &World,
        data: &UnitData,
        active_front_tags: &BTreeSet<u64>,
        transport_owned: &BTreeSet<u64>,
        owned: &mut BTreeSet<u64>,
        external: &mut Vec<Candidate>,
    ) {
        let now = world.tick;

        // (a) Protoss Gateway (62) -> WarpGate (133) auto-morph once WarpGateResearch (84) done.
        if world.upgrades.contains(&84) {
            let idle_gates: Vec<u64> = world
                .allies
                .values()
                .filter(|u| {
                    u.kind == 62
                        && alive(world, u)
                        && u.powered
                        && !u.contaminated()
                        && u.orders.is_empty()
                })
                .map(|u| u.tag)
                .collect();
            if !idle_gates.is_empty() {
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability: MORPH_WARP_GATE,
                    tags: idle_gates,
                    target: Target::None,
                    value: 2,
                    events: NonZeroU32::MIN,
                });
            }
        }

        // (b) Protoss spent-HT (< 35 energy or damaged) -> Archon Morph (1766) in safe pairs.
        if now.saturating_sub(self.last_archon_tick) >= 24 {
            let mut spent_hts: Vec<&Unit> = world
                .allies
                .values()
                .filter(|u| {
                    u.kind == 75
                        && alive(world, u)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && (u.energy < 35.0
                            || u.health + u.shield < (u.health_max + u.shield_max) * 0.45)
                        && u.orders.first().is_none_or(|o| o.ability != MORPH_ARCHON)
                })
                .collect();
            spent_hts.sort_unstable_by_key(|u| u.tag);
            if spent_hts.len() >= 2
                && dist(
                    (spent_hts[0].x, spent_hts[0].y),
                    (spent_hts[1].x, spent_hts[1].y),
                ) <= 14.0
            {
                let pair = vec![spent_hts[0].tag, spent_hts[1].tag];
                owned.insert(pair[0]);
                owned.insert(pair[1]);
                self.last_archon_tick = now;
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability: MORPH_ARCHON,
                    tags: pair,
                    target: Target::None,
                    value: 2,
                    events: NonZeroU32::MIN,
                });
            }
        }

        // (c) Protoss Nexus Battery Overcharge (4107) on friendly Shield Battery under combat!
        if now.saturating_sub(self.last_overcharge_tick) >= 112 {
            let ready_nexus = world
                .allies
                .values()
                .filter(|u| u.kind == 59 && alive(world, u) && u.energy >= 50.0)
                .min_by_key(|u| u.tag);
            if let Some(nexus) = ready_nexus {
                let hot_battery = world
                    .allies
                    .values()
                    .filter(|b| {
                        b.kind == 1910
                            && alive(world, b)
                            && b.powered
                            && dist((b.x, b.y), (nexus.x, nexus.y)) <= 12.0
                            && world.enemies.values().any(|e| {
                                e.health > 0.0
                                    && !e.hallucination
                                    && !world.dead_units.contains(&e.tag)
                                    && dist((e.x, e.y), (b.x, b.y)) <= 11.0
                                    && data.units.get(&e.kind).is_some_and(|k| !k.structure)
                            })
                            && world.allies.values().any(|a| {
                                alive(world, a)
                                    && a.tag != b.tag
                                    && a.shield < a.shield_max
                                    && dist((a.x, a.y), (b.x, b.y)) <= 7.0
                            })
                    })
                    .min_by_key(|b| b.tag);
                if let Some(bat) = hot_battery {
                    self.last_overcharge_tick = now;
                    external.push(Candidate {
                        source: SQUAD_SOURCE,
                        intent: Intent::ReadyShot,
                        ability: BATTERY_OVERCHARGE,
                        tags: vec![nexus.tag],
                        target: Target::Unit(bat.tag),
                        value: 3,
                        events: NonZeroU32::MIN,
                    });
                }
            }
        }

        // (d) Zerg Viper Consume (2073) out of combat when energy < 100.
        for u in world.allies.values() {
            if u.kind == 499
                && alive(world, u)
                && u.energy < 100.0
                && !active_front_tags.contains(&u.tag)
                && self
                    .last_consume_tick
                    .get(&u.tag)
                    .is_none_or(|&t| now.saturating_sub(t) >= 160)
                && u.orders.first().is_none_or(|o| o.ability != VIPER_CONSUME)
                && let Some(host) = world
                    .allies
                    .values()
                    .filter(|b| {
                        matches!(b.kind, 86 | 90 | 100 | 101)
                            && alive(world, b)
                            && b.health >= 450.0
                    })
                    .min_by(|a, b| {
                        dist((a.x, a.y), (u.x, u.y))
                            .total_cmp(&dist((b.x, b.y), (u.x, u.y)))
                            .then(a.tag.cmp(&b.tag))
                    })
            {
                owned.insert(u.tag);
                self.last_consume_tick.insert(u.tag, now);
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability: VIPER_CONSUME,
                    tags: vec![u.tag],
                    target: Target::Unit(host.tag),
                    value: 2,
                    events: NonZeroU32::MIN,
                });
            }
        }

        // (e) Terran Bunker (24) auto-load nearby idle Marines when enemies approach within 15t.
        for bunker in world.allies.values().filter(|b| {
            b.kind == 24 && alive(world, b) && b.cargo_space_taken < b.cargo_space_max.max(4)
        }) {
            let threatened = world.enemies.values().any(|e| {
                e.health > 0.0
                    && !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && dist((e.x, e.y), (bunker.x, bunker.y)) <= 15.0
                    && data.units.get(&e.kind).is_some_and(|k| !k.structure)
            });
            if !threatened {
                continue;
            }
            let free_slots = (bunker.cargo_space_max.max(4) - bunker.cargo_space_taken) as usize;
            let loaders: Vec<u64> = world
                .allies
                .values()
                .filter(|m| {
                    m.kind == 48
                        && alive(world, m)
                        && !active_front_tags.contains(&m.tag)
                        && !transport_owned.contains(&m.tag)
                        && !owned.contains(&m.tag)
                        && dist((m.x, m.y), (bunker.x, bunker.y)) <= 8.0
                        && m.orders.first().is_none_or(|o| o.target != bunker.tag)
                })
                .take(free_slots)
                .map(|m| m.tag)
                .collect();
            if !loaders.is_empty() {
                for &t in &loaders {
                    owned.insert(t);
                }
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability: SMART,
                    tags: loaders,
                    target: Target::Unit(bunker.tag),
                    value: 2,
                    events: NonZeroU32::MIN,
                });
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::UnitType;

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
            health: 100.0,
            health_max: 100.0,
            shield: 50.0,
            shield_max: 50.0,
            powered: true,
            progress: 1.0,
            ..Default::default()
        }
    }

    #[test]
    fn proportionate_local_defend_never_pulls_distant_main_push_and_fires_utilities() {
        let map = open_map();
        let mut data = UnitData::default();
        data.units.insert(
            74,
            UnitType {
                mineral_cost: 125,
                vespene_cost: 50,
                food_required: 2.0,
                ground_range: 6.0,
                air_range: 6.0,
                movement_speed: 4.13,
                ..Default::default()
            },
        );
        data.units.insert(
            105,
            UnitType {
                mineral_cost: 50,
                food_required: 0.5,
                ground_range: 0.1,
                movement_speed: 4.13,
                ..Default::default()
            },
        );
        let mut w = World {
            tick: 7000,
            upgrades: [84].into_iter().collect(),
            ..Default::default()
        };
        // Home base at (10,10) raided by 2 Zerglings
        w.allies.insert(1, unit(1, 59, 10.0, 10.0));
        w.allies.insert(2, unit(2, 62, 12.0, 10.0)); // Idle Gateway -> WarpGate
        // 3 home Stalkers + 2 distant Stalkers across the map at (120,120)
        w.allies.insert(10, unit(10, 74, 14.0, 10.0));
        w.allies.insert(11, unit(11, 74, 15.0, 10.0));
        w.allies.insert(12, unit(12, 74, 16.0, 10.0));
        w.allies.insert(20, unit(20, 74, 120.0, 120.0));
        w.allies.insert(21, unit(21, 74, 121.0, 120.0));
        // 2 spent HTs (< 35 energy) -> Archon morph
        let mut ht1 = unit(30, 75, 20.0, 20.0);
        ht1.energy = 10.0;
        let mut ht2 = unit(31, 75, 22.0, 20.0);
        ht2.energy = 20.0;
        w.allies.insert(30, ht1);
        w.allies.insert(31, ht2);
        // 2 enemy Zerglings raiding home
        w.enemies.insert(100, unit(100, 105, 11.0, 11.0));
        w.enemies.insert(101, unit(101, 105, 11.5, 11.0));

        let mut mgr = SquadManager::default();
        let mut ext = Vec::new();
        let owned = mgr.plan(
            &w,
            &data,
            &map,
            Some((10.0, 10.0)),
            &[10, 11, 12, 20, 21, 30, 31],
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives::default(),
            &mut ext,
        );
        assert!(owned.contains(&10), "home defender should respond to raid");
        assert!(
            !owned.contains(&20),
            "distant main army must NEVER be pulled for 2 lings"
        );
        assert!(
            !owned.contains(&21),
            "distant main army must NEVER be pulled for 2 lings"
        );
        assert!(ext.iter().any(|c| c.ability == MORPH_WARP_GATE));
        assert!(ext.iter().any(|c| c.ability == MORPH_ARCHON));
    }

    #[test]
    fn opening_guard_keeps_squad_manager_noop_before_5m() {
        let map = open_map();
        let data = UnitData::default();
        let mut w = World {
            tick: 6716,
            upgrades: [84].into_iter().collect(),
            ..Default::default()
        };
        w.allies.insert(2, unit(2, 62, 12.0, 10.0));
        let mut mgr = SquadManager::default();
        let mut ext = Vec::new();
        let owned = mgr.plan(
            &w,
            &data,
            &map,
            Some((10.0, 10.0)),
            &[],
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives::default(),
            &mut ext,
        );
        assert!(owned.is_empty());
        assert!(ext.is_empty());
    }

    #[test]
    fn squads_never_issue_point_attack_to_sieged_tanks_or_medivacs() {
        let map = open_map();
        let mut data = UnitData::default();
        data.units.insert(
            32,
            UnitType {
                ground_range: 13.0,
                movement_speed: 0.0,
                food_required: 3.0,
                ..Default::default()
            },
        );
        data.units.insert(
            54,
            UnitType {
                movement_speed: 3.5,
                food_required: 2.0,
                ..Default::default()
            },
        );
        data.units.insert(
            105,
            UnitType {
                ground_range: 0.1,
                movement_speed: 4.13,
                ..Default::default()
            },
        );
        let mut w = World {
            tick: 7000,
            ..Default::default()
        };
        w.allies.insert(1, unit(1, 18, 10.0, 10.0));
        w.allies.insert(10, unit(10, 32, 14.0, 10.0)); // Sieged Tank
        w.allies.insert(11, unit(11, 54, 14.0, 11.0)); // Medivac
        w.enemies.insert(100, unit(100, 105, 11.0, 11.0));
        let mut mgr = SquadManager::default();
        mgr.squads.push(Squad {
            id: 1,
            role: SquadRole::LocalDefend,
            goal: (40.0, 40.0),
            waypoint: None,
            members: vec![10, 11],
            created_tick: 6990,
        });
        let mut ext = Vec::new();
        mgr.plan(
            &w,
            &data,
            &map,
            Some((10.0, 10.0)),
            &[10, 11],
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives::default(),
            &mut ext,
        );
        assert!(
            !ext.iter()
                .any(|c| c.ability == ATTACK && (c.tags.contains(&10) || c.tags.contains(&11))),
            "Sieged Tank (32) and Medivac (54) must NEVER receive point-targeted ATTACK (23), got {ext:?}"
        );
    }
}
