//! Assign the native army to local combat and a persistent strategic objective.
use mothman::{
    actions::{Action, Target},
    arbitration::{Intent, can_recall},
    perception::enemy_visible,
    runtime::Group,
    scheduler::Candidate,
    world::{MapInfo, Unit, UnitData, World},
};
use std::{
    collections::{BTreeMap, BTreeSet},
    num::NonZeroU32,
};

#[path = "operations/artillery.rs"]
mod artillery;
#[path = "operations/barrage.rs"]
mod barrage;
#[path = "operations/bypass.rs"]
mod bypass;
#[path = "operations/cohesion.rs"]
mod cohesion;
#[path = "operations/contact.rs"]
mod contact;
#[path = "operations/divert.rs"]
pub(super) mod divert;
#[path = "operations/flank.rs"]
mod flank;
#[path = "operations/guard.rs"]
mod guard;
#[path = "operations/hunt.rs"]
mod hunt;
#[path = "operations/intercept.rs"]
mod intercept;
pub(super) use intercept::guard_air;
#[path = "operations/objective.rs"]
pub(super) mod objective;
#[path = "operations/raid.rs"]
mod raid;
#[path = "operations/regroup.rs"]
mod regroup;
#[path = "operations/retreat.rs"]
mod retreat;
#[path = "operations/routes.rs"]
pub(super) mod routes;
#[path = "operations/squads.rs"]
pub(super) mod squads;
#[path = "operations/watch.rs"]
mod watch;
#[path = "operations/zones.rs"]
mod zones;

use cohesion::Cohesion;

pub(super) const ARMY: u32 = 2;
pub(super) const QUEENS: u32 = 3;
pub(super) const GUARDS: u32 = 5;
pub(super) const ESCORT: u32 = 6;
const ATTACK: u32 = 23;
const DEPARTURE_SUPPLY: f32 = 4.0;
const HOME_RADIUS: f32 = 14.5;
const HOME_PRESSURE_HOLD_LOOPS: u32 = 336;
const EARLY_PRESSURE_COUNTER_SUPPLY: f32 = 18.0;
const ARRIVAL_RADIUS: f32 = 4.0;
const MELEE_RANGE: f32 = 2.0;
const ASSEMBLY_RADIUS: f32 = 2.0 * ARRIVAL_RADIUS;
type Point = (f32, f32);

#[derive(Clone, Copy)]
struct Structure {
    position: Point,
    flying: bool,
}

#[derive(Default)]
pub struct Operations {
    pub(super) stage_only: bool,
    pub(super) recall: bool,
    pub(super) reserve: bool,
    pub(super) guard_expansion: bool,
    pub(super) guard_step: bool,
    pub(super) escort_battery: bool,
    pub wait_for_support: bool,
    pub(super) protect_growth: bool,
    pub(super) build_hall: Option<u32>,
    pub(super) line_blocker: Option<u64>,
    reserve_formed: bool,
    escort_goals: BTreeMap<u64, (Point, u32)>,
    crossing: BTreeMap<u64, (Point, u32)>,
    guards: BTreeSet<u64>,
    transports: BTreeMap<u64, (Point, u32)>,
    reserves: BTreeSet<u64>,
    outbound: BTreeMap<u64, Point>,
    proposed: Option<Point>,
    home: Option<Point>,
    departed: bool,
    first_departed: bool,
    wave: Option<(u32, u32, u32)>,
    wave_aborted: bool,
    wave_routes: Vec<Candidate>,
    batch_waves: bool,
    wave_members: BTreeSet<u64>,
    assembled: Vec<u64>,
    structures: BTreeMap<u64, Structure>,
    hunt: hunt::Hunt,
    objective: Option<Point>,
    visited: Vec<Point>,
    resource_lines: Vec<Point>,
    retreat: retreat::Retreat,
    diversion: divert::Diversion,
    zones: zones::Zones,
    spines: flank::Spines,
    staging: BTreeMap<u64, regroup::Pause>,
    muster: contact::Muster,
    cover_until: BTreeMap<u64, u32>,
    barrage: barrage::Barrage,
    cohesion: Option<Cohesion>,
    ops_directives: squads::OpsDirectives,
    observed_enemy_supply: f32,
    disengage_until: BTreeMap<u64, u32>,
    early_pressure_release: Option<u32>,
    recent_home_pressure_until: u32,
    pub post_opening: bool,
    pub timing_attack: bool,
    pub timing_upgrade_ready: bool,
    pub terran_rush_batch: bool,
}

/// Surviving units can continue their operation below the launch
/// threshold. A replacement force must assemble again after a wipe.
pub fn continue_assault(active: bool, alive: bool, assembled: bool) -> bool {
    (active || assembled) && alive
}

pub fn initial_assault_ready(has_melee: bool, nearby_ranged: bool) -> bool {
    !has_melee || nearby_ranged
}

/// Start a wave only when its available supply and game loop reach the thresholds.
/// A launched wave can continue as long as its unit kind has survivors.
pub fn continue_wave(
    active: bool,
    supply_halves: u32,
    required_halves: u32,
    tick: u32,
    earliest_tick: u32,
) -> bool {
    supply_halves > 0 && (active || (supply_halves >= required_halves && tick >= earliest_tick))
}

pub fn admit_reinforcement(member: bool, enough_fresh: bool) -> bool {
    member || enough_fresh
}

/// Count waiting units only if the launch can replace their current order.
pub fn ready_for_wave(idle: bool, assembling: bool, engaged: bool) -> bool {
    (idle || assembling) && !engaged
}

/// Ignore unarmed scouts, Overlords, Observers, Changelings, Hallucinations, and lone
/// scouting workers in the `2.0 * HOME_RADIUS` staging-interrupt check so a single
/// Overlord hovering outside base never breaks wave staging (#648).
fn is_staging_interrupt_threat(e: &Unit, data: &UnitData) -> bool {
    if e.hallucination || matches!(e.kind, 12..=17 | 45 | 82 | 84 | 104 | 106 | 129 | 1942) {
        return false;
    }
    if e.kind == mothman::perception::ORACLE || mothman::perception::beam_active(e) {
        return true;
    }
    data.units
        .get(&e.kind)
        .is_some_and(|k| !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0))
}

impl Operations {
    /// Check whether an accepted army action starts the current wave.
    pub fn is_wave_launch(&self, action: &Action) -> bool {
        !self.departed && self.matches_wave_route(action)
    }

    fn matches_wave_route(&self, action: &Action) -> bool {
        let Action::UnitCommand {
            ability,
            target,
            tags,
            queue: false,
        } = action
        else {
            return false;
        };
        !tags.is_empty()
            && self.wave_routes.iter().any(|route| {
                route.ability == *ability
                    && route.target == *target
                    && tags.iter().all(|tag| route.tags.contains(tag))
            })
    }

    // Remember only accepted strategic attack moves. Micro, queued orders,
    // and a return to base all relinquish ownership of the outbound route.
    pub fn record(&mut self, action: &Action, army: bool) {
        let wave_route = army && self.matches_wave_route(action);
        self.departed |= wave_route;
        if let Action::UnitCommand {
            tags,
            ability,
            target,
            queue,
        } = action
        {
            // The scheduler may split one cohort across several commands.
            // A receipt for a new member releases its peers to follow. Only
            // the actual recipients acquire a route that we may recall.
            if self.batch_waves && wave_route && tags.iter().any(|t| self.assembled.contains(t)) {
                self.wave_members.extend(self.assembled.drain(..));
            }
            for tag in tags {
                self.outbound.remove(tag);
                self.retreat
                    .record(*tag, army && !queue && *ability == ATTACK);
                if self.escort_battery {
                    self.crossing.remove(tag);
                    if army
                        && !queue
                        && *ability == 16
                        && let Target::Point { x, y } = target
                        && let Some(&route) = self.escort_goals.get(tag)
                        && route.0 == (*x, *y)
                    {
                        self.crossing.insert(*tag, route);
                    }
                }
                if army
                    && !queue
                    && *ability == ATTACK
                    && let Target::Point { x, y } = target
                    && (wave_route || self.proposed == Some((*x, *y)))
                {
                    self.outbound.insert(*tag, (*x, *y));
                    self.guards.remove(tag);
                }
            }
        }
    }

    fn building_threat<'a>(
        &self,
        world: &World,
        data: &UnitData,
        visible: &[&'a Unit],
        covered: &BTreeSet<u64>,
        recall: bool,
    ) -> Option<&'a Unit> {
        let base = self.home?;
        // A forming army can defend a nearby town hall before it finishes.
        // Keep the narrower home perimeter for recalling a committed wave.
        let protected = |building: &Unit| {
            if recall {
                !building.flying
                    && building.health > 0.
                    && data.units.get(&building.kind).is_some_and(|b| b.structure)
                    && distance(base, xy(building)) <= HOME_RADIUS
            } else {
                mothman::local::building::town_hall(building, world)
                    && distance(base, xy(building)) <= 2. * HOME_RADIUS
            }
        };
        visible
            .iter()
            .copied()
            .filter(|enemy| !covered.contains(&enemy.tag))
            .filter(|enemy| {
                let Some(kind) = data.units.get(&enemy.kind) else {
                    return false;
                };
                !kind.structure
                    && kind.ground_range > 0.0
                    && world.allies.values().any(|building| {
                        protected(building)
                            && distance(xy(building), xy(enemy))
                                <= kind.ground_range + enemy.radius + building.radius
                    })
            })
            .min_by(|a, b| {
                distance(base, xy(a))
                    .total_cmp(&distance(base, xy(b)))
                    .then_with(|| a.tag.cmp(&b.tag))
            })
    }

    fn defend(
        &self,
        threat: Option<&Unit>,
        data: &UnitData,
        map: &MapInfo,
        force: &[&Unit],
        visible: &[&Unit],
        external: &mut Vec<Candidate>,
    ) -> bool {
        let Some(base) = self.home else { return false };
        let Some(goal) = threat
            .map(xy)
            .or_else(|| self.wave_aborted.then_some(base))
            .and_then(|point| approach(map, point, force.iter().any(|u| !u.flying)))
        else {
            return false;
        };
        let tags = force
            .iter()
            .filter(|u| {
                let kind = &data.units[&u.kind];
                let capable = threat.is_none_or(|threat| {
                    if threat.flying {
                        kind.air_range > 0.0
                    } else {
                        kind.ground_range > 0.0
                    }
                });
                can_recall(
                    u.orders.is_empty(),
                    self.outbound.contains_key(&u.tag),
                    in_local_combat(u, data, visible),
                    capable,
                ) && distance(xy(u), goal) > 0.25
                    && (threat.is_some() || distance(xy(u), base) > HOME_RADIUS)
            })
            .map(|u| u.tag)
            .collect();
        attack_route(external, goal, tags);
        true
    }

    /// Keep a local group on duty before assigning outbound routes. Existing
    /// orders and local combat still belong to the regular tactical controller.
    fn hold_reserve(&mut self, force: &mut Vec<&Unit>, data: &UnitData) {
        let Some(home) = self.home else { return };
        self.guards
            .retain(|tag| force.binary_search_by_key(tag, |u| u.tag).is_ok());
        let mut held = force
            .iter()
            .filter(|u| self.guards.contains(&u.tag))
            .map(|u| data.units[&u.kind].food_required)
            .sum::<f32>();
        for unit in force.iter() {
            if held >= DEPARTURE_SUPPLY {
                break;
            }
            let supply = data.units[&unit.kind].food_required;
            if supply > 0.0
                && unit.orders.is_empty()
                && distance(home, xy(unit)) <= HOME_RADIUS
                && self.guards.insert(unit.tag)
            {
                held += supply;
            }
        }
        force.retain(|u| !self.guards.contains(&u.tag));
    }

    pub fn with_cohesion(enabled: bool) -> Self {
        Self {
            cohesion: enabled.then(Cohesion::default),
            ..Self::default()
        }
    }

    pub fn batch_waves(&mut self, enabled: bool) {
        self.batch_waves = enabled;
        if !enabled {
            self.wave_members.clear();
        }
    }

    /// Set the required unit kind, minimum supply in halves, and first game loop.
    pub fn set_wave(&mut self, wave: Option<(u32, u32, u32)>) {
        self.wave_aborted = false;
        if self.wave != wave {
            self.wave = wave;
            self.departed = false;
            self.wave_routes.clear();
            self.wave_members.clear();
        }
    }

    /// Keep the army on home defense until the next wave policy is set.
    pub fn abort_wave(&mut self) {
        self.wave_aborted = true;
        self.departed = false;
        self.wave_routes.clear();
        self.wave_members.clear();
    }

    /// Supply post-5:00 `OpsPointer` strategic directives (`main_push`, `rally_hub`,
    /// `defend_anchor`, `reinforce_mode`) and observed enemy army supply to `Operations`.
    #[cfg(test)]
    pub fn set_ops_context(
        &mut self,
        directives: squads::OpsDirectives,
        observed_enemy_supply: f32,
    ) {
        self.ops_directives = directives;
        self.observed_enemy_supply = observed_enemy_supply;
    }

    pub fn set_early_pressure_release(&mut self, release_tick: Option<u32>) {
        self.early_pressure_release = release_tick;
    }

    fn early_pressure_hold_active(
        &self,
        tick: u32,
        _post_opening_ops: bool,
        force_supply: f32,
    ) -> bool {
        tick < 6720
            && self.wave.is_none()
            && !self.stage_only
            && self.cohesion.is_none()
            && self.early_pressure_release.is_some()
            && tick < self.recent_home_pressure_until
            && force_supply < EARLY_PRESSURE_COUNTER_SUPPLY
    }

    pub fn set_ops_context_with_handoff(
        &mut self,
        post_opening: bool,
        directives: squads::OpsDirectives,
        observed_enemy_supply: f32,
    ) {
        self.post_opening = post_opening;
        self.ops_directives = directives;
        self.observed_enemy_supply = observed_enemy_supply;
    }

    /// Record accepted `ProCombat` disengage `MOVE` orders so exiting `ENGAGEMENT_RADIUS`
    /// guides the retreating units back to `rally_hub` instead of immediately clobbering
    /// them with `ATTACK opp_home` 0.2s later (#605 Target #1).
    pub fn note_pro_retreat(&mut self, tick: u32, tags: &[u64]) {
        const RETREAT_HOLD_LOOPS: u32 = 168; // ~7.5s bounded disengage hysteresis
        let until = tick.saturating_add(RETREAT_HOLD_LOOPS);
        for &tag in tags {
            self.disengage_until.insert(tag, until);
            self.outbound.remove(&tag);
        }
    }

    pub fn plan(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        army: &[u64],
        external: &mut Vec<Candidate>,
    ) -> Vec<Group> {
        self.plan_excluding_fronts(world, data, map, army, &BTreeSet::new(), external)
    }

    pub fn plan_excluding_fronts(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        army: &[u64],
        active_fronts: &BTreeSet<u64>,
        external: &mut Vec<Candidate>,
    ) -> Vec<Group> {
        self.spines.observe(world);
        let lost = self.retreat.observe_deaths(world);
        self.disengage_until.retain(|tag, until| {
            world.tick < *until && world.allies.contains_key(tag) && !world.dead_units.contains(tag)
        });
        self.outbound.retain(|tag, point| {
            let Some(unit) = world.allies.get(tag) else {
                return false;
            };
            let [order] = unit.orders.as_slice() else {
                return false;
            };
            matches!(order.ability, ATTACK | 3674)
                && order
                    .point_xy()
                    .is_some_and(|p| distance(p, *point) <= 0.01)
        });
        self.proposed = None;
        self.escort_goals.clear();
        self.assembled.clear();
        self.wave_routes.clear();
        if self.home.is_none() {
            self.home = home(world);
            self.resource_lines = mothman::local::building::starting_resource_lines(world, data);
        }
        self.observe_structures(world, data);
        let mut force: Vec<_> = army
            .iter()
            .filter_map(|tag| world.allies.get(tag))
            .filter(|u| {
                u.tag != 0
                    && u.health > 0.0
                    && u.progress >= 1.0
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
                    && data.units.get(&u.kind).is_some_and(|kind| {
                        !kind.structure && (kind.ground_range > 0.0 || kind.air_range > 0.0)
                    })
            })
            .collect();
        force.sort_unstable_by_key(|u| u.tag);
        force.dedup_by_key(|u| u.tag);
        if self.batch_waves
            && let Some((kind, _, _)) = self.wave
        {
            self.wave_members.retain(|tag| {
                force
                    .binary_search_by_key(tag, |unit| unit.tag)
                    .is_ok_and(|index| force[index].kind == kind)
            });
        }
        let wave_lost = self
            .wave
            .is_some_and(|(kind, _, _)| !force.iter().any(|u| u.kind == kind));
        let mut waiting_for_support = false;
        if self.wave.is_none() && !self.wave_aborted {
            let supply = force
                .iter()
                .map(|u| data.units[&u.kind].food_required)
                .sum::<f32>();
            let mut assembled = supply >= DEPARTURE_SUPPLY;
            // Unified 2-base timing push window (`--timing-attack`): hold initial departure
            // until >= 32 army supply or core timing upgrade (Stim/Blink/Roach Speed) is ready (#648).
            if assembled
                && self.timing_attack
                && !self.first_departed
                && world.tick < 10_752
                && !self.timing_upgrade_ready
                && supply < 32.0
            {
                assembled = false;
            }
            let supply_halves = (supply * 2.0).round() as u32;
            if assembled
                && mothman::economy::should_wait_for_support(
                    self.wait_for_support,
                    self.first_departed,
                    self.reserve,
                    self.guard_expansion,
                    world.food_used,
                    supply_halves,
                )
            {
                assembled = supported_departure(&force, data);
                waiting_for_support = !assembled;
            }
            self.departed = continue_assault(self.departed, !force.is_empty(), assembled);
            self.first_departed |= self.departed;
        }
        if force.is_empty() || wave_lost {
            self.reserves.clear();
            self.departed = false;
            if let Some(cohesion) = &mut self.cohesion {
                *cohesion = Cohesion::default();
            }
        }
        if force.is_empty() {
            return Vec::new();
        }
        let all_force = force.clone();
        if !active_fronts.is_empty() {
            force.retain(|u| !active_fronts.contains(&u.tag));
            if force.is_empty() {
                return Vec::new();
            }
        }
        let mut groups = vec![Group {
            id: ARMY,
            value: 2,
            tags: force.iter().map(|u| u.tag).collect(),
        }];
        let recall = self.recall || self.wave.is_some() || self.wave_aborted;

        let visible: Vec<_> = world
            .enemies
            .values()
            .filter(|u| u.health > 0.0 && !u.hallucination && enemy_visible(world, u))
            .collect();

        // A unit that can only hit air should not follow a ground attack
        // across the map while a raid is at home.
        let air_only: Vec<_> = force
            .iter()
            .filter(|u| data.units[&u.kind].ground_range == 0. && u.flying)
            .map(|u| u.tag)
            .collect();
        if !air_only.is_empty() {
            guard_air(world, data, map, ARMY, &air_only, external);
            self.hunt.pursue(world, map, &air_only, external);
            force.retain(|u| air_only.binary_search(&u.tag).is_err());
        }
        let mut covered = self.intercept(world, data, map, &visible, &mut force, external);
        contact::hold_line(world, data, &visible, &mut force, &mut self.cover_until);
        if force.is_empty() {
            return groups;
        }
        let post_opening_ops = (self.post_opening || world.tick >= 6720)
            && self.wave.is_none()
            && !self.stage_only
            && self.cohesion.is_none();
        let home_halls: Vec<Point> = world
            .allies
            .values()
            .filter(|u| mothman::perception::town_hall(u, world))
            .map(xy)
            .collect();
        let base_under_attack = visible.iter().any(|e| {
            data.units
                .get(&e.kind)
                .is_some_and(|k| !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0))
                && home_halls.iter().any(|&h| distance(h, xy(e)) <= 22.0)
        });
        if world.tick < 6720
            && self.wave.is_none()
            && !self.stage_only
            && self.cohesion.is_none()
            && let Some(rel_tick) = self.early_pressure_release
        {
            self.recent_home_pressure_until = self
                .recent_home_pressure_until
                .max(rel_tick.saturating_add(HOME_PRESSURE_HOLD_LOOPS));
            let near_home_attacker = visible.iter().any(|e| {
                is_staging_interrupt_threat(e, data)
                    && (home_halls
                        .iter()
                        .any(|&h| distance(h, xy(e)) <= 2.0 * HOME_RADIUS)
                        || self
                            .home
                            .is_some_and(|h| distance(h, xy(e)) <= 2.0 * HOME_RADIUS))
            });
            if near_home_attacker {
                self.recent_home_pressure_until = self
                    .recent_home_pressure_until
                    .max(world.tick.saturating_add(HOME_PRESSURE_HOLD_LOOPS));
            }
        }
        // Honor `OpsPointer` `REINFORCE_DIVERT_HOME` + `defend_anchor` when an owned base
        // is actively under attack post-5:00 so the army recalls to save outer bases instead
        // of leaving them undefended while marching across the map (#605 Targets #1/#4).
        if post_opening_ops
            && self.ops_directives.reinforce_mode
                == mothman::local::ops_pointer::REINFORCE_DIVERT_HOME
            && base_under_attack
        {
            let defend_pt = self
                .ops_directives
                .defend_anchor
                .filter(|&a| home_halls.iter().any(|&h| distance(h, a) <= 22.0))
                .or_else(|| {
                    visible
                        .iter()
                        .filter(|e| {
                            data.units.get(&e.kind).is_some_and(|k| {
                                !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0)
                            }) && home_halls.iter().any(|&h| distance(h, xy(e)) <= 22.0)
                        })
                        .min_by(|a, b| a.tag.cmp(&b.tag))
                        .map(|e| xy(e))
                });
            if let Some(goal) =
                defend_pt.and_then(|pt| approach(map, pt, force.iter().any(|u| !u.flying)))
            {
                let recall_tags: Vec<u64> = force
                    .iter()
                    .filter(|u| {
                        can_recall(
                            u.orders.is_empty(),
                            self.outbound.contains_key(&u.tag),
                            in_local_combat(u, data, &visible),
                            true,
                        ) && distance(xy(u), goal) > ARRIVAL_RADIUS
                    })
                    .map(|u| u.tag)
                    .collect();
                if !recall_tags.is_empty() {
                    group_route(external, ARMY, Intent::Reinforce, goal, recall_tags);
                    return groups;
                }
            }
        }
        // Bounded `ProCombat` retreat hysteresis: units that just disengaged an outnumbered
        // fight route back to `rally_hub`/home instead of being immediately clobbered with
        // `ATTACK opp_home` the tick they leave `ENGAGEMENT_RADIUS` (#605 Target #1).
        if post_opening_ops && !self.disengage_until.is_empty() {
            let hub = self
                .ops_directives
                .rally_hub
                .or(self.home)
                .and_then(|pt| approach(map, pt, force.iter().any(|u| !u.flying)));
            let mut regroup_move = Vec::new();
            let mut expired = Vec::new();
            force.retain(|u| {
                let Some(&hold_until) = self.disengage_until.get(&u.tag) else {
                    return true;
                };
                let at_hub = hub.is_some_and(|h| distance(xy(u), h) <= ASSEMBLY_RADIUS);
                let chased_by_faster =
                    mothman::perception::caught_by_faster_pursuer(world, data, u, 4.5);
                if !chased_by_faster
                    && mothman::arbitration::retreat_hysteresis_active(
                        world.tick,
                        hold_until,
                        base_under_attack,
                        at_hub,
                    )
                {
                    if u.orders.is_empty() && hub.is_some() {
                        regroup_move.push(u.tag);
                    }
                    false
                } else {
                    expired.push(u.tag);
                    true
                }
            });
            for tag in expired {
                self.disengage_until.remove(&tag);
            }
            if let Some((hx, hy)) = hub
                && !regroup_move.is_empty()
            {
                external.push(Candidate {
                    source: ARMY,
                    intent: Intent::Routine,
                    ability: 16,
                    target: Target::Point { x: hx, y: hy },
                    tags: regroup_move,
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            }
            if force.is_empty() {
                return groups;
            }
        }
        // An opening can stop spending on its attack without recalling the
        // whole march. Keep existing orders while local units cover the raid.
        if self.wave_aborted
            && !covered.is_empty()
            && visible.iter().all(|u| covered.contains(&u.tag))
        {
            return groups;
        }
        if self.line_blocker.is_some() || recall || (!self.departed && !self.first_departed) {
            let threat = self
                .line_blocker
                .and_then(|tag| visible.iter().copied().find(|e| e.tag == tag))
                .or_else(|| self.building_threat(world, data, &visible, &covered, recall));
            if self.defend(threat, data, map, &force, &visible, external) || self.wave_aborted {
                return groups;
            }
        }
        if waiting_for_support {
            contact::reinforce(&force, data, map, &visible, external);
        }
        if !self.departed && self.wave.is_none() {
            if !self.first_departed && !waiting_for_support && visible.is_empty() {
                self.escort_builder(world, data, map, &mut force, &visible, external);
            }
            return groups;
        }
        let mut post = None;
        if self.reserve {
            self.hold_reserve(&mut force, data);
        } else if self.guard_expansion || self.protect_growth {
            let start = external.len();
            post = self.stage_guards(world, data, map, &mut force, &visible, external);
            if self.guard_step && !self.guards.is_empty() {
                // Rally and local combat need the same owner. The rest of
                // the army keeps its original objective and directive.
                for order in &mut external[start..] {
                    order.source = GUARDS;
                }
                let army = &mut groups[0];
                army.tags.retain(|tag| !self.guards.contains(tag));
                let value = army.value;
                if army.tags.is_empty() {
                    groups.clear();
                }
                groups.push(Group {
                    id: GUARDS,
                    value,
                    tags: self.guards.iter().copied().collect(),
                });
            }
        }
        // Ranged units produced at separate buildings wait together on
        // the protected side of the mining base. Leave local combat alone.
        let assembly = self.wave.and_then(|(kind, _, _)| {
            if self.departed
                || self.batch_waves
                || !visible.is_empty()
                || data.units.get(&kind)?.ground_range <= MELEE_RANGE
            {
                return None;
            }
            let base = watch::working_bases(world).min_by_key(|u| u.tag)?;
            Some((xy(base), watch::post(world, map, base)?))
        });
        // Only release our own accepted attack-move. The outbound check
        // above drops changed orders, queued work and direct attacks.
        let staging = |ops: &Self, unit: &Unit| {
            assembly.is_some_and(|(_, goal)| ops.outbound.get(&unit.tag) == Some(&goal))
        };
        if let Some((kind, required_halves, earliest_tick)) = self.wave {
            force.retain(|u| u.kind == kind);
            let supply = force
                .iter()
                .filter(|u| !self.wave_members.contains(&u.tag))
                // A pursuit can include a queued return home. Count only units
                // free to take a route before the first departure.
                .filter(|u| {
                    self.departed
                        || ready_for_wave(
                            u.orders.is_empty(),
                            staging(self, u),
                            in_local_combat(u, data, &visible),
                        )
                })
                .map(|u| data.units[&u.kind].food_required)
                .sum::<f32>();
            let supply_halves = (supply * 2.0).round() as u32;
            let enough = continue_wave(
                !self.batch_waves && self.departed,
                supply_halves,
                required_halves,
                world.tick,
                earliest_tick,
            );
            if self.batch_waves {
                force.retain(|u| {
                    let member = self.wave_members.contains(&u.tag);
                    if enough && !member {
                        self.assembled.push(u.tag);
                    }
                    admit_reinforcement(member, enough)
                });
            } else if !enough {
                if let Some((base, goal)) = assembly {
                    let tags = force
                        .iter()
                        .filter(|u| {
                            !u.flying
                                && u.orders.is_empty()
                                && distance(xy(u), base) < 2. * HOME_RADIUS
                                && distance(xy(u), goal) > ARRIVAL_RADIUS
                        })
                        .map(|u| u.tag)
                        .collect();
                    self.proposed = Some(goal);
                    attack_route(external, goal, tags);
                }
                return groups;
            }
        }
        if force.is_empty() {
            return groups;
        }
        // A home raid can otherwise become the nearest strategic objective
        // for every idle reinforcement, even those across the map.
        if !recall && self.cohesion.is_none() {
            covered.extend(self.cover_raids(world, data, &visible, &mut force, external));
            if !self.reserve && !self.guard_expansion && !self.protect_growth {
                self.watch_lines_with_fronts(
                    world, data, map, &visible, &all_force, &mut force, external,
                );
            } else {
                self.reserves.clear();
            }
        } else {
            self.reserves.clear();
        }
        if force.is_empty() {
            return groups;
        }
        let can_attack_ground = force.iter().any(|u| data.units[&u.kind].ground_range > 0.0);
        let can_attack_air = force.iter().any(|u| data.units[&u.kind].air_range > 0.0);
        let ground_force = force.iter().any(|u| !u.flying);
        // A lifted building can cross a cliff while we follow it. Keep
        // the sighting, but skip objectives without an approach before
        // ranking them so the army can keep clearing other sites.
        let can_engage = |flying, point| {
            let armed = if flying {
                can_attack_air
            } else {
                can_attack_ground
            };
            armed && approach(map, point, ground_force).is_some()
        };
        let origin = self.home.unwrap_or_else(|| xy(force[0]));
        let melee_only = !recall
            && ground_force
            && force
                .iter()
                .all(|u| !u.flying && data.units[&u.kind].ground_range <= MELEE_RANGE);
        let main_push_hint = (post_opening_ops && self.ops_directives.p_main_push >= 0.35)
            .then_some(self.ops_directives.main_push)
            .flatten();
        let target = self
            .structures
            .iter()
            .filter(|(_, site)| can_engage(site.flying, site.position))
            .min_by(|(atag, a), (btag, b)| {
                let a_push = main_push_hint.is_some_and(|mp| distance(mp, a.position) <= 18.0);
                let b_push = main_push_hint.is_some_and(|mp| distance(mp, b.position) <= 18.0);
                let before = self.objective;
                b_push
                    .cmp(&a_push)
                    .then_with(|| (before == Some(b.position)).cmp(&(before == Some(a.position))))
                    .then_with(|| {
                        distance(origin, a.position).total_cmp(&distance(origin, b.position))
                    })
                    .then_with(|| atag.cmp(btag))
            })
            .map(|(_, site)| site.position)
            .or_else(|| {
                // SC2 can reveal a building without lighting its center tile.
                // World excludes snapshots and blips. Approach this sighting
                // by position only, after clearing known building objectives.
                world
                    .enemies
                    .values()
                    .filter(|u| {
                        u.health > 0.
                            && !u.hallucination
                            && u.cloak != 1
                            && !is_creep_tumor(u.kind)
                            && !world.dead_units.contains(&u.tag)
                            && data.units.get(&u.kind).is_some_and(|k| k.structure)
                            && can_engage(u.flying, xy(u))
                    })
                    .min_by_key(|u| (self.objective != Some(xy(u)), u.tag))
                    .map(xy)
            })
            .or_else(|| {
                visible
                    .iter()
                    .filter(|u| u.cloak != 1 && !is_creep_tumor(u.kind))
                    .filter(|u| {
                        !u.flying
                            || data.units.get(&u.kind).is_none_or(|k| {
                                k.structure || k.ground_range > 0.0 || k.air_range > 0.0
                            })
                    })
                    .filter(|u| !covered.contains(&u.tag))
                    .filter(|u| !melee_only || !self.spines.covered(origin, xy(u)))
                    .filter(|u| can_engage(u.flying, xy(u)))
                    .min_by(|a, b| {
                        distance(origin, xy(a))
                            .total_cmp(&distance(origin, xy(b)))
                            .then_with(|| a.tag.cmp(&b.tag))
                    })
                    .map(|u| xy(u))
            })
            .or_else(|| self.scout_target(world, data, map, &force, origin, ground_force));
        // Max-out drills still launch real waves so rush goals release normally.
        // Stage them on our side instead of killing the passive opponent.
        let target = if self.stage_only {
            map.start_locations
                .iter()
                .copied()
                .find(|&point| distance(origin, point) > 2. * HOME_RADIUS)
                .map(|(x, y)| ((2. * origin.0 + x) / 3., (2. * origin.1 + y) / 3.))
        } else {
            target
        };
        let force_supply: f32 = force
            .iter()
            .map(|u| data.units[&u.kind].food_required)
            .sum();
        if self.early_pressure_hold_active(world.tick, post_opening_ops, force_supply)
            && target.is_none_or(|pt| distance(origin, pt) > 2.0 * HOME_RADIUS)
        {
            return groups;
        }
        self.objective = target;
        let Some((x, y)) = target.and_then(|point| approach(map, point, ground_force)) else {
            return groups;
        };

        let goal = (x, y);
        self.zones
            .screen(world, data, &self.retreat, &mut force, goal, external);
        self.bypass(world, data, map, &visible, &mut force, external);
        if force.is_empty() {
            return groups;
        }
        if self.wave.is_none() && self.cohesion.is_none() {
            self.assemble_outside_fire(world, data, &visible, &mut force, external);
            self.spread_approach(world, data, map, &visible, &mut force, external);
            self.regroup_with_fronts(world, data, map, &visible, &all_force, &mut force, external);
            if force.is_empty() {
                return groups;
            }
        }
        let prior_candidates = external.len();
        let mut local = Vec::new();
        if let Some(cohesion) = &mut self.cohesion {
            cohesion.plan(&force, data, map, &visible, goal, external);
        } else {
            if self.wave.is_none() && !self.wave_aborted {
                external.extend(self.flank(map, data, goal, &visible, &mut force));
                // Near-maxed armies (>= 188 supply, strictly past 5:00) have zero supply room
                // to muster or pull back for reinforcements; commit and remax from bank.
                let maxed_commit = world.tick >= 6720 && world.food_used >= 188;
                if !maxed_commit {
                    self.muster
                        .plan(world.tick, data, origin, &visible, &mut force);
                }
                self.retreat.observe_defenders(&visible, data);
                if !maxed_commit {
                    for site in lost {
                        if let Some(order) =
                            self.retreat.plan(world, data, map, &force, &visible, site)
                        {
                            external.push(order);
                        }
                    }
                    external.extend(contact::screen(
                        map,
                        data,
                        &self.retreat,
                        (origin, goal),
                        &visible,
                        &mut force,
                        |enemy| {
                            super::siege_mode::covers(world, data, enemy)
                                || guard::reinforcing(world, data, army, &visible, enemy)
                        },
                    ));
                }
            }
            self.diversion
                .redirect(world, data, &mut force, goal, external);
            let mut tags = force
                .into_iter()
                .filter(|unit| {
                    (!self.stage_only || distance(xy(unit), goal) > HOME_RADIUS)
                        && (staging(self, unit) || ready_for_route(unit, goal))
                        && !in_local_combat(unit, data, &visible)
                })
                .map(|unit| unit.tag)
                .collect();
            if !self.stage_only && post.is_none() {
                contact::support(world, data, map, &visible, goal, &mut tags, &mut local);
            }
            if !local.is_empty()
                && let Some((kind, minimum, earliest)) = self.wave
            {
                // A local escort cannot count toward the outbound minimum or
                // inherit wave membership from a receipt for its peers.
                self.assembled.retain(|tag| tags.contains(tag));
                let fresh = if self.batch_waves {
                    self.assembled.len()
                } else {
                    tags.len()
                };
                let halves = (2. * data.units[&kind].food_required * fresh as f32).round() as u32;
                if !continue_wave(
                    !self.batch_waves && self.departed,
                    halves,
                    minimum,
                    world.tick,
                    earliest,
                ) {
                    tags.retain(|tag| self.wave_members.contains(tag));
                    self.assembled.clear();
                }
            }
            if let Some(post) = post {
                self.escort_column(world, data, post, goal, &mut tags);
            }
            // Post-5:00 force-ratio-aware wave staging & `OpsPointer` `reinforce_mode`
            // (replaces permanent 4-supply trickle-attacking while keeping `< 5:00` openings
            // and rush waves 100% untouched; #605 Target #1).
            let live_workers = world
                .allies
                .values()
                .filter(|u| {
                    matches!(u.kind, 45 | 84 | 104)
                        && u.health > 0.0
                        && !world.dead_units.contains(&u.tag)
                })
                .count();
            let terran_cheese_batch = self.terran_rush_batch
                && self.wave.is_none()
                && world.tick < super::rush::TRANSITION_TICK;
            let staging_enabled = (post_opening_ops && live_workers >= 12) || terran_cheese_batch;
            if staging_enabled
                && self.first_departed
                && world.food_used < 184
                && distance(origin, goal) > 2.5 * HOME_RADIUS
                && !base_under_attack
                && !visible.iter().any(|e| {
                    distance(origin, xy(e)) <= 2.0 * HOME_RADIUS
                        && is_staging_interrupt_threat(e, data)
                })
            {
                let base_centers: Vec<Point> = watch::working_bases(world).map(xy).collect();
                let staging_hub = self
                    .ops_directives
                    .rally_hub
                    .filter(|&h| distance(origin, h) <= 3.5 * HOME_RADIUS)
                    .and_then(|pt| approach(map, pt, ground_force))
                    .or_else(|| approach(map, origin, ground_force));
                let near_home_or_hub = |u: &Unit| -> bool {
                    distance(xy(u), origin) <= 2.0 * HOME_RADIUS
                        || staging_hub.is_some_and(|h| distance(xy(u), h) <= 1.5 * HOME_RADIUS)
                        || base_centers
                            .iter()
                            .any(|&b| distance(xy(u), b) <= 1.5 * HOME_RADIUS)
                };
                let forward_supply: f32 = all_force
                    .iter()
                    .filter(|u| !near_home_or_hub(u))
                    .map(|u| data.units[&u.kind].food_required)
                    .sum();
                let home_total_supply: f32 = all_force
                    .iter()
                    .filter(|u| near_home_or_hub(u))
                    .map(|u| data.units[&u.kind].food_required)
                    .sum();
                let home_idle_supply: f32 = world
                    .allies
                    .values()
                    .filter(|u| tags.contains(&u.tag) && u.orders.is_empty() && near_home_or_hub(u))
                    .map(|u| data.units.get(&u.kind).map_or(0.0, |k| k.food_required))
                    .sum();
                let total_army_supply = forward_supply + home_total_supply;
                let mut min_wave = if terran_cheese_batch && !post_opening_ops {
                    // 4-Rax Cheese Terran reinforcement waves batch >= 10 Marines before pushing
                    // into Protoss Shield Batteries / Stalkers (#648).
                    10.0
                } else {
                    let base_wave = mothman::arbitration::wave_muster_supply(
                        self.observed_enemy_supply,
                        forward_supply,
                        world.food_used,
                        self.ops_directives.reinforce_mode,
                    );
                    if terran_cheese_batch {
                        base_wave.max(10.0)
                    } else {
                        base_wave
                    }
                };
                // Unified 2-base timing push window (`--timing-attack`): hold main-army push
                // until >= 32 supply or Stim/Blink/Roach Speed completes (#648).
                if self.timing_attack
                    && world.tick < 10_752
                    && !self.timing_upgrade_ready
                    && total_army_supply < 32.0
                {
                    min_wave = min_wave.max(32.0);
                }
                let batch_floor = if terran_cheese_batch { 10.0 } else { 12.0 };
                let hold_for_wave = if forward_supply <= 0.5 || terran_cheese_batch {
                    home_idle_supply < min_wave
                } else {
                    total_army_supply < min_wave || home_idle_supply < batch_floor
                };
                if min_wave > 0.0 && home_idle_supply > 0.0 && hold_for_wave {
                    let mut stage_move = Vec::new();
                    tags.retain(|tag| {
                        let Some(u) = world.allies.get(tag) else {
                            return true;
                        };
                        if u.orders.is_empty() && near_home_or_hub(u) {
                            if let Some(hub) = staging_hub
                                && distance(xy(u), hub) > ASSEMBLY_RADIUS
                            {
                                stage_move.push(*tag);
                            }
                            false
                        } else {
                            true
                        }
                    });
                    if let Some((hx, hy)) = staging_hub
                        && self.ops_directives.rally_hub.is_some()
                        && !stage_move.is_empty()
                    {
                        external.push(Candidate {
                            source: ARMY,
                            intent: Intent::Routine,
                            ability: 16,
                            target: Target::Point { x: hx, y: hy },
                            tags: stage_move,
                            value: 1,
                            events: NonZeroU32::MIN,
                        });
                    }
                }
            }
            self.proposed = Some(goal);
            attack_route(external, goal, tags);
        }
        if self.wave.is_some() {
            self.wave_routes
                .extend_from_slice(&external[prior_candidates..]);
        }
        // Covering a nearby ally does not release a strategic wave.
        external.extend(local);
        groups
    }

    fn observe_structures(&mut self, world: &World, data: &UnitData) {
        self.structures.retain(|tag, site| {
            !world.dead_units.contains(tag)
                && (world.visibility(site.position.0, site.position.1) != Some(2)
                    || world
                        .enemies
                        .get(tag)
                        .is_some_and(|e| e.cloak != 1 && !matches!(e.kind, 87 | 137 | 138)))
        });
        for enemy in world.enemies.values() {
            if enemy.health > 0.0
                && !enemy.hallucination
                && enemy.cloak != 1
                && !matches!(enemy.kind, 87 | 137 | 138)
                && enemy_visible(world, enemy)
                && data
                    .units
                    .get(&enemy.kind)
                    .is_some_and(|kind| kind.structure)
            {
                self.structures.insert(
                    enemy.tag,
                    Structure {
                        position: xy(enemy),
                        flying: enemy.flying,
                    },
                );
            }
        }
    }

    fn scout_target(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        force: &[&Unit],
        home: Point,
        ground: bool,
    ) -> Option<Point> {
        let mut starts = map.start_locations.iter().copied();
        // A ground sweep should not keep aiming at an inaccessible tile
        // when the nearest walkable approach cannot see over the cliff.
        let mut sweep = (8..map.height)
            .step_by(16)
            .flat_map(|y| {
                (8..map.width)
                    .step_by(16)
                    .map(move |x| (x as f32, y as f32))
            })
            .filter(|&(x, y)| !ground || map.pathable(x, y));
        if let Some(point) = self.objective
            && let Some(entry) = approach(map, point, ground)
            && force
                .iter()
                .any(|unit| distance(xy(unit), entry) <= ARRIVAL_RADIUS)
            && !matches!(world.visibility(point.0, point.1), Some(0 | 1))
        {
            self.visited.push(point);
        }
        // A cleared objective is a better search origin than our own main.
        // Check plausible expansions before sweeping empty terrain. A line
        // is only a destination for scouting, never evidence of occupation.
        let origin = self.objective.unwrap_or(home);
        // A scout can see a site before reaching its center. Keep it
        // cleared when it returns to fog during this sweep.
        self.resource_lines
            .retain(|&(x, y)| world.visibility(x, y) != Some(2));
        let pick_from = |visited: &[Point], points: &mut dyn Iterator<Item = Point>| {
            points
                .filter(|&point| {
                    distance(home, point) > ARRIVAL_RADIUS * 2.0
                        && !visited.contains(&point)
                        && approach(map, point, ground).is_some()
                })
                .min_by(|&a, &b| {
                    (self.objective == Some(b))
                        .cmp(&(self.objective == Some(a)))
                        .then_with(|| distance(origin, a).total_cmp(&distance(origin, b)))
                        .then_with(|| a.0.total_cmp(&b.0))
                        .then_with(|| a.1.total_cmp(&b.1))
                })
        };
        let mut lines = self.resource_lines.iter().copied();
        if let Some(pt) = pick_from(&self.visited, &mut starts)
            .or_else(|| pick_from(&self.visited, &mut lines))
            .or_else(|| pick_from(&self.visited, &mut sweep))
        {
            return Some(pt);
        }
        // All expansion & sweep sites were cleared in an earlier pass: refresh resource
        // lines and reset visited so late-game hidden enemy expansions are re-swept (#445).
        self.visited.clear();
        self.resource_lines = mothman::local::building::starting_resource_lines(world, data);
        self.resource_lines
            .retain(|&(x, y)| world.visibility(x, y) != Some(2));
        let mut starts2 = map.start_locations.iter().copied();
        let mut lines2 = self.resource_lines.iter().copied();
        pick_from(&self.visited, &mut starts2).or_else(|| pick_from(&self.visited, &mut lines2))
    }
}

fn attack_route(external: &mut Vec<Candidate>, goal: Point, tags: Vec<u64>) {
    group_route(external, ARMY, Intent::Routine, goal, tags);
}

fn group_route(
    external: &mut Vec<Candidate>,
    source: u32,
    intent: Intent,
    (x, y): Point,
    tags: Vec<u64>,
) {
    if !tags.is_empty() {
        external.push(Candidate {
            source,
            intent,
            ability: ATTACK,
            target: Target::Point { x, y },
            tags,
            value: 1,
            events: NonZeroU32::MIN,
        });
    }
}

fn xy(unit: &Unit) -> Point {
    (unit.x, unit.y)
}

fn distance(a: Point, b: Point) -> f32 {
    (a.0 - b.0).hypot(a.1 - b.1)
}

fn home(world: &World) -> Option<Point> {
    world
        .allies
        .values()
        .filter(|u| matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132))
        .min_by_key(|u| u.tag)
        .or_else(|| world.allies.values().min_by_key(|u| u.tag))
        .map(xy)
}

fn approach(map: &MapInfo, point: Point, ground: bool) -> Option<Point> {
    if !point.0.is_finite()
        || !point.1.is_finite()
        || point.0 < 0.0
        || point.1 < 0.0
        || point.0 >= map.width as f32
        || point.1 >= map.height as f32
    {
        return None;
    }
    if !ground || map.pathable(point.0, point.1) {
        return Some(point);
    }
    (-4..=4)
        .flat_map(|dy| (-4..=4).map(move |dx| (point.0 + dx as f32, point.1 + dy as f32)))
        .filter(|&(x, y)| map.pathable(x, y))
        .min_by(|&a, &b| distance(point, a).total_cmp(&distance(point, b)))
}

fn ready_for_route(unit: &Unit, goal: Point) -> bool {
    // Strategic movement waits for the current order to finish. An issued
    // point attack is also left alone while the runtime handles local micro.
    unit.orders.is_empty() && distance(xy(unit), goal) > 0.25
}

fn supported_departure(force: &[&Unit], data: &UnitData) -> bool {
    let (melee, ranged): (Vec<_>, Vec<_>) = force
        .iter()
        .copied()
        .filter(|unit| !unit.lifted() && data.units[&unit.kind].ground_range > 0.)
        .partition(|unit| data.units[&unit.kind].ground_range <= MELEE_RANGE);
    let nearby = |a: &Unit, b: &Unit| distance(xy(a), xy(b)) <= ASSEMBLY_RADIUS;
    let nearby_ranged = melee
        .iter()
        .any(|unit| ranged.iter().any(|support| nearby(unit, support)));
    initial_assault_ready(!melee.is_empty(), nearby_ranged)
}

fn is_creep_tumor(kind: u32) -> bool {
    matches!(kind, 87 | 137 | 138)
}

fn in_local_combat(unit: &Unit, data: &UnitData, enemies: &[&Unit]) -> bool {
    let kind = &data.units[&unit.kind];
    enemies.iter().any(|enemy| {
        enemy.cloak != 1 && !is_creep_tumor(enemy.kind) && {
            let ours = if enemy.flying {
                kind.air_range
            } else {
                kind.ground_range
            };
            ours > 0.0 && distance(xy(unit), xy(enemy)) <= ours + unit.radius + enemy.radius
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, UnitType};

    fn unit(tag: u64, kind: u32, x: f32, y: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            y,
            progress: 1.0,
            health: 50.0,
            ..Unit::default()
        }
    }

    fn fixture() -> (World, UnitData, MapInfo) {
        let mut world = World::default();
        world.allies.insert(1, unit(1, 18, 1.0, 1.0));
        for tag in 2..=5 {
            world.allies.insert(tag, unit(tag, 48, 2.0, tag as f32));
        }
        let data = UnitData {
            units: [
                (
                    18,
                    UnitType {
                        structure: true,
                        ..UnitType::default()
                    },
                ),
                (
                    48,
                    UnitType {
                        ground_range: 5.0,
                        air_range: 5.0,
                        food_required: 1.0,
                        ..UnitType::default()
                    },
                ),
            ]
            .into(),
            ..UnitData::default()
        };
        (world, data, test_map([0xff; 32]))
    }

    fn test_map(pathing: [u8; 32]) -> MapInfo {
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend(pathing);
        let mut map = MapInfo::decode(&raw).unwrap();
        map.start_locations = vec![(1.0, 1.0), (14.0, 14.0)];
        map
    }

    #[test]
    fn a_fighter_checks_fog_then_retargets_only_its_own_search_order() {
        let (mut world, mut data, mut map) = fixture();
        map.playable = ((2, 2), (15, 15));
        data.units.insert(134, data.units[&18].clone());
        data.units.insert(
            112,
            UnitType {
                air_range: 6.,
                food_required: 2.,
                ..Default::default()
            },
        );
        for tag in [2, 3] {
            let mut fighter = unit(tag, 112, 3., 4.);
            fighter.flying = true;
            world.allies.insert(tag, fighter);
        }
        let mut orbital = unit(10, 134, 9., 14.);
        orbital.flying = true;
        world.enemies.insert(10, orbital.clone());
        let mut history = mothman::owm::EnemyStructureHistory::default();
        let mut ops = Operations::default();
        history.observe(&world, &data);
        assert!(ops.seek_flight(&history));
        world.enemies.clear();
        history.observe(&world, &data);
        assert!(ops.seek_flight(&history));
        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &[2, 3], &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [2]);
        assert_eq!(orders[0].target, Target::Point { x: 9., y: 14. });
        assert!(orders[0].intent.metered());
        world
            .allies
            .get_mut(&2)
            .unwrap()
            .orders
            .push(Order::point(ATTACK, 9., 14.));
        orders.clear();
        ops.plan(&world, &data, &map, &[2, 3], &mut orders);
        assert!(orders.is_empty());
        orbital.x = 12.;
        world.enemies.insert(10, orbital);
        history.observe(&world, &data);
        assert!(ops.seek_flight(&history));
        ops.plan(&world, &data, &map, &[2, 3], &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].target, Target::Unit(10));
        assert_eq!(orders[0].tags, [2]);
        orders.clear();
        world.allies.get_mut(&2).unwrap().orders[0].target =
            mothman::world::OrderTarget::from_point_raw(4., 8.);
        ops.plan(&world, &data, &map, &[2], &mut orders);
        assert!(orders.is_empty());
        world.dead_units.push(10);
        history.observe(&world, &data);
        assert!(!ops.seek_flight(&history));
    }

    #[test]
    fn late_game_hunt_splits_two_idle_air_fighters_to_opposite_corners() {
        let (mut world, mut data, map) = fixture();
        world.tick = 15_000;
        data.units.insert(
            112,
            UnitType {
                air_range: 6.,
                food_required: 2.,
                ..Default::default()
            },
        );
        for tag in [2, 3] {
            let mut fighter = unit(tag, 112, 3., 4.);
            fighter.flying = true;
            world.allies.insert(tag, fighter);
        }
        let mut orbital = unit(10, 134, 9., 14.);
        orbital.flying = true;
        world.enemies.insert(10, orbital);
        let mut history = mothman::owm::EnemyStructureHistory::default();
        let mut ops = Operations::default();
        history.observe(&world, &data);
        assert!(ops.seek_flight(&history));
        world.enemies.clear();
        history.observe(&world, &data);
        assert!(ops.seek_flight(&history));
        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &[2, 3], &mut orders);
        assert_eq!(
            orders.len(),
            2,
            "late-game hidden lifted building search must dispatch 2 idle air fighters"
        );
        assert_ne!(orders[0].tags, orders[1].tags);
        assert_ne!(orders[0].target, orders[1].target);
    }

    #[test]
    fn a_proxy_flyover_or_a_landed_hall_does_not_trigger_a_tech_switch() {
        let (mut world, mut data, _) = fixture();
        data.units.insert(46, data.units[&18].clone());
        let mut proxy = unit(8, 46, 7., 5.);
        proxy.flying = true;
        world.enemies.insert(8, proxy);
        let mut history = mothman::owm::EnemyStructureHistory::default();
        let mut ops = Operations::default();
        history.observe(&world, &data);
        assert!(!ops.seek_flight(&history));
        world.enemies.insert(9, unit(9, 18, 14., 14.));
        history.observe(&world, &data);
        assert!(!ops.seek_flight(&history));
        world.dead_units.push(9);
        history.observe(&world, &data);
        assert!(ops.seek_flight(&history));
        world.enemies.get_mut(&8).unwrap().flying = false;
        history.observe(&world, &data);
        assert!(!ops.seek_flight(&history));
    }

    #[test]
    fn air_only_fighters_hold_for_an_air_target_and_reinforce_as_a_group() {
        let (mut world, mut data, map) = fixture();
        data.units.insert(
            112,
            UnitType {
                mineral_cost: 150,
                vespene_cost: 100,
                air_range: 6.,
                food_required: 2.,
                movement_speed: 4.,
                ..Default::default()
            },
        );
        data.units.get_mut(&48).unwrap().mineral_cost = 400;
        for tag in 2..=3 {
            let mut fighter = unit(tag, 112, 60., 12.);
            fighter.flying = true;
            world.allies.insert(tag, fighter);
        }
        let mut ops = Operations::default();
        let mut orders = Vec::new();
        world.enemies.insert(10, unit(10, 48, 5., 5.));
        ops.plan(&world, &data, &map, &[2, 3], &mut orders);
        assert!(orders.is_empty());
        world.enemies.get_mut(&10).unwrap().flying = true;
        ops.plan(&world, &data, &map, &[2], &mut orders);
        assert!(orders.is_empty());
        ops.plan(&world, &data, &map, &[3, 2], &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [2, 3]);
        assert_eq!(orders[0].target, Target::Point { x: 5., y: 5. });
        assert_eq!(orders[0].source, ARMY);
        assert!(orders[0].intent.metered());
    }

    #[test]
    fn only_idle_queens_reinforce_a_nearby_raid_through_their_own_group() {
        let (mut world, mut data, map) = fixture();
        data.units.insert(126, data.units[&48].clone());
        for tag in 2..=5 {
            world.allies.insert(tag, unit(tag, 126, 14., 12.));
        }
        world
            .allies
            .get_mut(&3)
            .unwrap()
            .orders
            .push(Order::unit(251, 1));
        world.allies.get_mut(&4).unwrap().x = 60.;
        world.allies.insert(5, unit(5, 126, 4., 4.));
        let mut air = unit(10, 48, 5., 5.);
        air.flying = true;
        world.enemies.insert(10, air);
        let mut orders = vec![];
        for _ in 0..2 {
            guard_air(&world, &data, &map, QUEENS, &[2, 3, 4, 5], &mut orders);
        }
        assert_eq!(orders.len(), 1);
        let order = &orders[0];
        assert_eq!(order.source, QUEENS);
        assert_eq!(order.tags, [2]);
        assert_eq!(order.target, Target::Point { x: 5., y: 5. });
        assert_eq!(order.ability, ATTACK);
        assert!(order.intent.metered());
        orders.clear();
        world.allies.remove(&1);
        guard_air(&world, &data, &map, QUEENS, &[2], &mut orders);
        assert!(orders.is_empty());
    }

    #[test]
    fn regroup_keeps_the_local_fight_and_releases_with_support() {
        use mothman::world::Weapon;
        let (mut world, mut data, map) = fixture();
        let weapon = |range, damage| Weapon {
            target_type: 1,
            damage,
            speed: 1.,
            attacks: 1,
            range,
            ..Default::default()
        };
        let marine = data.units.get_mut(&48).unwrap();
        marine.movement_speed = 3.;
        marine.weapons.push(weapon(5., 6.));
        data.units.insert(
            98,
            UnitType {
                structure: true,
                ground_range: 7.,
                weapons: vec![weapon(7., 25.)],
                ..Default::default()
            },
        );
        let mut gun = unit(20, 98, 2., 4.);
        gun.health = 300.;
        let goal = xy(&gun);
        let mut ops = Operations {
            home: Some((80., 80.)),
            objective: Some(goal),
            ..Default::default()
        };
        ops.structures.insert(
            gun.tag,
            Structure {
                position: goal,
                flying: false,
            },
        );
        let mut lead = unit(2, 48, 7., 4.);
        lead.orders.push(Order::at_point(ATTACK, goal));
        let mut queued = lead.clone();
        queued.tag = 3;
        world.allies.insert(2, lead.clone());
        world.allies.insert(3, queued.clone());
        let attack = |tag, queue| Action::UnitCommand {
            ability: ATTACK,
            target: Target::Point { x: 2., y: 4. },
            tags: vec![tag],
            queue,
        };
        ops.record(&attack(2, false), true);
        ops.record(&attack(3, false), true);
        ops.record(&attack(3, true), true);
        let distant = unit(4, 48, 60., 60.);
        let mut orders = Vec::new();
        // One reserve already nearby, but outside the exposed squad.
        let reserve = unit(6, 48, 20., 4.);
        let mut force = vec![&lead, &queued, &reserve, &distant];
        ops.regroup(&world, &data, &map, &[&gun], &mut force, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [2]);
        assert_eq!(orders[0].ability, 16);
        let Target::Point { x, y } = orders[0].target else {
            panic!()
        };
        assert!(distance(goal, (x, y)) > 7.);
        // The site remains in memory across fog. The other front is free.
        world.tick += 2000;
        let safe = unit(2, 48, x, y);
        let mut force = vec![&safe, &distant];
        ops.regroup(&world, &data, &map, &[], &mut force, &mut orders);
        assert_eq!(force, [&distant]);
        let backup = unit(5, 48, x, y);
        let mut force = vec![&safe, &reserve, &queued, &distant];
        ops.regroup(&world, &data, &map, &[], &mut force, &mut orders);
        assert_eq!(force, [&queued, &distant]);
        let mut force = vec![&safe, &backup, &reserve, &queued, &distant];
        ops.regroup(&world, &data, &map, &[], &mut force, &mut orders);
        assert_eq!(force.len(), 5);
        assert!(ops.staging.is_empty());
        // Finishing a weak gun and meeting an unfinished one need no detour.
        for (hp, progress) in [(1., 1.), (300., 0.9)] {
            gun.health = hp;
            gun.progress = progress;
            let mut force = vec![&lead];
            ops.regroup(&world, &data, &map, &[&gun], &mut force, &mut orders);
            assert!(ops.staging.is_empty());
        }
        assert_eq!(orders.len(), 1);
    }

    #[test]
    fn melee_regroups_only_if_it_cannot_close_under_fire() {
        use mothman::{defense::fort::regroup, world::Weapon};
        let (world, mut data, map) = fixture();
        for (kind, range, damage, speed) in [(98, 7., 25., 0.), (105, 0.1, 5., 3.)] {
            data.units.insert(
                kind,
                UnitType {
                    structure: speed == 0.,
                    movement_speed: speed,
                    ground_range: range,
                    weapons: vec![Weapon {
                        target_type: 1,
                        damage,
                        range,
                        speed: 1.,
                        attacks: 1,
                        ..Default::default()
                    }],
                    ..Default::default()
                },
            );
        }
        let mut gun = unit(20, 98, 2., 4.);
        gun.health = 300.;
        let mut lead = unit(2, 105, 8., 4.);
        lead.health = 25.;
        let withdraw = |u: &Unit| regroup(&world, &data, &map, &[u], &[&gun], &gun);
        assert_eq!(withdraw(&lead).unwrap().tags, [lead.tag]);
        lead.shield = 50.;
        assert!(withdraw(&lead).is_none());
        lead.shield = 0.;
        lead.x = 3.;
        assert!(withdraw(&lead).is_none());
    }

    #[test]
    fn ranged_raid_draws_idle_support_from_quiet_lines_only() {
        let (mut world, mut data, map) = fixture();
        data.units.get_mut(&48).unwrap().movement_speed = 3.;
        world.allies.get_mut(&1).unwrap().assigned_harvesters = 8;
        let mut expansion = unit(6, 18, 28., 1.);
        expansion.assigned_harvesters = 8;
        world.allies.insert(6, expansion);
        let idle = unit(7, 48, 1., 2.);
        let mut busy = unit(8, 48, 15., 2.);
        busy.orders = vec![Order::point(ATTACK, 55., 2.); 2];
        let distant = unit(9, 48, 70., 2.);
        let engaged = unit(10, 48, 26., 2.);
        let attack = unit(11, 48, 27., 2.);
        let extra = unit(12, 48, 28., 2.);
        let second = unit(13, 48, 4., 2.);
        let mut ops = Operations::default();
        let mut orders = vec![];
        for enemies in [vec![&attack], vec![&attack, &extra, &second]] {
            let mut force = vec![&idle, &busy, &distant, &engaged];
            ops.watch_lines(&world, &data, &map, &enemies, &mut force, &mut orders);
            assert!(orders.is_empty());
        }
        let mut force = vec![&idle, &busy, &distant, &engaged];
        ops.watch_lines(
            &world,
            &data,
            &map,
            &[&attack, &extra],
            &mut force,
            &mut orders,
        );
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [idle.tag]);
        assert_eq!(orders[0].target, Target::Point { x: 28., y: 1. });
        assert_eq!(
            force.iter().map(|u| u.tag).collect::<Vec<_>>(),
            [busy.tag, distant.tag, engaged.tag]
        );
    }

    #[test]
    fn local_watch_regroups_after_losses_and_releases_a_full_wave() {
        let (mut world, mut data, map) = fixture();
        data.units.get_mut(&48).unwrap().movement_speed = 3.;
        let base = world.allies.get_mut(&1).unwrap();
        base.assigned_harvesters = 12;
        base.radius = 2.5;
        world.neutral.insert(
            10,
            Unit {
                mineral_contents: 1500,
                ..unit(10, 341, 9., 1.)
            },
        );
        let mut queue = unit(20, 48, 2., 3.);
        queue.orders = vec![Order::point(ATTACK, 10., 10.); 2];
        let guard = unit(21, 48, 2., 2.);
        let fresh = unit(22, 48, 2., 2.);
        let far: Vec<_> = (30..34).map(|t| unit(t, 48, 36., 2.)).collect();
        let mut ops = Operations::default();
        let mut orders = Vec::new();
        let mut force = vec![&queue, &guard];
        force.extend(far.iter());
        ops.watch_lines(&world, &data, &map, &[], &mut force, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [21]);
        assert_eq!(orders[0].target, Target::Point { x: 5.5, y: 1. });
        assert_eq!(force[0].tag, 20);
        assert_eq!(ops.reserves, BTreeSet::from([21]));

        let mut force = vec![&guard, &fresh, &far[0]];
        ops.watch_lines(&world, &data, &map, &[], &mut force, &mut orders);
        assert!(ops.reserves.is_empty());
        assert_eq!(force.iter().map(|u| u.tag).collect::<Vec<_>>(), [30]);
        let mut force = vec![&guard, &fresh];
        ops.watch_lines(&world, &data, &map, &[], &mut force, &mut orders);
        assert!(force.is_empty());
        assert_eq!(orders.len(), 1);

        // The last distant survivor must not pin the original guard at home.
        let mut force = vec![
            &guard,
            &fresh,
            &world.allies[&2],
            &world.allies[&3],
            &far[0],
        ];
        ops.watch_lines(&world, &data, &map, &[], &mut force, &mut orders);
        assert_eq!(force.len(), 5);

        let mut force = vec![&guard, &fresh];
        let enemy = unit(55, 105, 6., 1.);
        ops.watch_lines(&world, &data, &map, &[&enemy], &mut force, &mut orders);
        assert!(ops.reserves.is_empty());
        assert_eq!(force.len(), 2);
    }

    #[test]
    fn first_departure_keeps_defense_and_waits_for_nearby_ranged_support() {
        let (mut world, mut data, map) = fixture();
        data.units.insert(
            73,
            UnitType {
                ground_range: 0.1,
                food_required: 2.,
                ..UnitType::default()
            },
        );
        world.allies.insert(2, unit(2, 73, 2., 2.));
        world.allies.insert(3, unit(3, 73, 2., 3.));
        world.allies.insert(4, unit(4, 48, 14., 13.));
        let mut ops = Operations {
            wait_for_support: true,
            ..Operations::default()
        };
        let mut external = Vec::new();

        let defense = ops.plan(&world, &data, &map, &[2, 3, 4], &mut external);
        assert_eq!(defense[0].tags, [2, 3, 4]);
        assert!(external.is_empty());

        world.allies.get_mut(&4).unwrap().x = 5.;
        world.allies.get_mut(&4).unwrap().y = 3.;
        ops.plan(&world, &data, &map, &[2, 3, 4], &mut external);
        assert!(route_for(&external, 2).is_some());
        assert!(route_for(&external, 4).is_some());

        external.clear();
        ops.plan(&world, &data, &map, &[], &mut external);
        assert!(!ops.departed);
        ops.plan(&world, &data, &map, &[2, 3], &mut external);
        assert!(route_for(&external, 2).is_some());
    }

    #[test]
    fn scattered_army_reinforces_contact_without_launching_the_opening() {
        let (mut w, mut d, map) = fixture();
        d.units.get_mut(&48).unwrap().movement_speed = 3.;
        d.units.insert(
            73,
            UnitType {
                ground_range: 0.1,
                movement_speed: 3.,
                food_required: 2.,
                ..UnitType::default()
            },
        );
        w.allies.insert(2, unit(2, 73, 1., 2.));
        w.allies.insert(3, unit(3, 73, 1., 3.));
        w.allies.get_mut(&3).unwrap().orders.push(Order {
            ability: 16,
            ..Order::default()
        });
        w.allies.insert(4, unit(4, 48, 11., 10.));
        let mut ops = Operations {
            wait_for_support: true,
            ..Default::default()
        };
        let mut external = Vec::new();
        w.enemies.insert(99, unit(99, 48, 14., 12.));
        ops.plan(&w, &d, &map, &[2, 3, 4], &mut external);
        assert_eq!(route_for(&external, 2), Some((14., 12.)));
        assert!(route_for(&external, 3).is_none());
        assert!(route_for(&external, 4).is_none());
        assert!(!ops.first_departed && !ops.departed);
        external.clear();
        w.enemies.clear();
        ops.plan(&w, &d, &map, &[2, 3, 4], &mut external);
        assert!(external.is_empty());
    }

    #[test]
    fn grouped_melee_waits_until_support_stops_being_expected() {
        let (mut world, mut data, map) = fixture();
        let melee = data.units.get_mut(&48).unwrap();
        melee.ground_range = 0.1;
        melee.food_required = 2.;
        world.allies.get_mut(&5).unwrap().x = 14.;
        world.allies.get_mut(&5).unwrap().y = 13.;
        let mut ops = Operations {
            wait_for_support: true,
            ..Operations::default()
        };
        let mut external = Vec::new();

        ops.plan(&world, &data, &map, &[2, 3, 4, 5], &mut external);
        assert!(external.is_empty());
        world.allies.get_mut(&5).unwrap().x = 2.;
        world.allies.get_mut(&5).unwrap().y = 5.;
        ops.plan(&world, &data, &map, &[2, 3, 4, 5], &mut external);
        assert!(external.is_empty());
        ops.wait_for_support = false;
        ops.plan(&world, &data, &map, &[2, 3, 4, 5], &mut external);
        assert!(route_for(&external, 2).is_some());
    }

    #[test]
    fn expansion_reserve_stages_free_units_and_leaves_local_and_queued_orders_intact() {
        let (mut w, mut d, map) = fixture();
        d.units.get_mut(&48).unwrap().movement_speed = 3.;
        let mut ops = Operations {
            guard_expansion: true,
            ..Default::default()
        };
        let mut external = Vec::new();
        let mut hall = unit(9, 18, 8., 7.);
        hall.progress = 0.5;
        w.allies.insert(9, hall);
        let queued = Order::unit(ATTACK, 101);
        w.allies.get_mut(&2).unwrap().orders = vec![queued, queued];
        ops.plan(&w, &d, &map, &[2, 3, 4, 5], &mut external);
        assert_eq!(ops.guards, BTreeSet::from([3, 4, 5]));
        assert!(route_for(&external, 2).is_none());
        let point = route_for(&external, 3).unwrap();
        assert!(distance(point, (8., 7.)) <= ARRIVAL_RADIUS + 0.01);
        assert!(distance(point, (14., 14.)) < distance((8., 7.), (14., 14.)));
        external.clear();
        w.enemies.insert(101, unit(101, 48, 3., 4.));
        ops.plan(&w, &d, &map, &[2, 3, 4, 5], &mut external);
        assert!(external.is_empty());
        w.enemies.clear();
        w.allies.remove(&9);
        ops.plan(&w, &d, &map, &[2, 3, 4, 5], &mut external);
        assert!(ops.guards.is_empty());
        assert_eq!(route_for(&external, 3), Some((14., 14.)));
    }

    #[test]
    fn route_reserves_replacements_only_after_the_first_defenders_are_assigned() {
        let (mut w, mut d, map) = fixture();
        let infantry = d.units.get_mut(&48).unwrap();
        infantry.movement_speed = 3.;
        infantry.food_required = 2.;
        d.units.insert(
            1910,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        w.allies.insert(9, unit(9, 18, 8., 7.));
        let mut battery = unit(10, 1910, 10., 10.);
        battery.powered = true;
        w.allies.insert(10, battery);
        w.enemies.insert(101, unit(101, 48, 14., 13.));
        let mut ops = Operations {
            guard_expansion: true,
            escort_battery: true,
            ..Default::default()
        };
        let mut orders = Vec::new();
        ops.plan(&w, &d, &map, &[2, 3], &mut orders);
        assert!(ops.reserve_formed);
        assert!(orders.iter().all(|o| o.ability == ATTACK));
        w.allies.insert(2, unit(2, 48, 10., 11.));
        w.allies.insert(3, unit(3, 48, 11., 10.));
        let plan = |ops: &mut Operations, w: &World| {
            let mut out = Vec::new();
            ops.plan(w, &d, &map, &[2, 3, 4], &mut out);
            out
        };
        let batch = plan(&mut ops, &w);
        let escort: Vec<_> = batch.iter().filter(|o| o.tags.contains(&4)).collect();
        assert_eq!(escort.len(), 1);
        assert_eq!(escort[0].ability, 16);
        // A new arrival in a firefight has no idle frame in which to
        // acquire the old guard's slot. Its position still gives cover.
        let mut arrival = unit(6, 48, 10., 11.);
        arrival.orders.push(Order::unit(ATTACK, 101));
        w.allies.insert(6, arrival);
        let mut relief = Operations {
            escort_battery: true,
            guard_expansion: true,
            reserve_formed: true,
            departed: true,
            ..Default::default()
        };
        let mut follow = Vec::new();
        relief.plan(&w, &d, &map, &[4, 6], &mut follow);
        assert!(follow.iter().any(|o| o.ability == 16 && o.tags == [4]));
        w.allies.remove(&6);
        let Target::Point { x, y } = escort[0].target else {
            panic!()
        };
        assert!(map.pathable(x, y) && distance((x, y), (10., 10.)) <= 6.);
        w.allies
            .get_mut(&4)
            .unwrap()
            .orders
            .push(Order::point(16, x, y));
        assert!(plan(&mut ops, &w).iter().all(|o| !o.tags.contains(&4)));
        w.allies.get_mut(&4).unwrap().orders.clear();
        w.enemies.insert(100, unit(100, 48, 3., 5.));
        assert!(plan(&mut ops, &w).iter().all(|o| !o.tags.contains(&4)));
        w.enemies.remove(&100);
        w.allies.get_mut(&10).unwrap().powered = false;
        assert_eq!(route_for(&plan(&mut ops, &w), 4), Some((14., 13.)));
        w.allies.get_mut(&10).unwrap().powered = true;
        w.enemies.clear();
        assert_eq!(route_for(&plan(&mut ops, &w), 4), Some((14., 14.)));
    }

    #[test]
    fn only_a_confirmed_current_escort_order_changes_group() {
        let (mut w, _, _) = fixture();
        let point = (10., 10.);
        let mut ops = Operations {
            escort_battery: true,
            escort_goals: [(2, (point, 40))].into(),
            ..Default::default()
        };
        let order = Order::at_point(3794, point);
        w.tick = 44;
        w.allies.get_mut(&2).unwrap().orders.push(order);
        let mut groups = vec![Group {
            id: ARMY,
            value: 2,
            tags: vec![2, 3],
        }];
        let command = Action::UnitCommand {
            tags: vec![2],
            ability: 16,
            target: Target::Point { x: 10., y: 10. },
            queue: false,
        };
        assert!(!ops.crossing_group(&w, &mut groups));
        ops.record(
            &Action::UnitCommand {
                tags: vec![3],
                ability: 16,
                target: Target::Point { x: 10., y: 10. },
                queue: false,
            },
            true,
        );
        assert!(ops.crossing.is_empty());
        ops.record(&command, false);
        assert!(!ops.crossing_group(&w, &mut groups));
        ops.record(&command, true);
        assert!(ops.crossing_group(&w, &mut groups));
        assert_eq!(groups[0].tags, [3]);
        assert_eq!(groups[1].id, ESCORT);
        assert_eq!(groups[1].tags, [2]);
        groups.truncate(1);
        groups[0].tags.push(2);
        w.allies.get_mut(&2).unwrap().orders.push(order);
        assert!(!ops.crossing_group(&w, &mut groups));
        w.allies.get_mut(&2).unwrap().orders.pop();
        ops.record(&command, true);
        w.tick = 268;
        assert!(!ops.crossing_group(&w, &mut groups));
    }

    #[test]
    fn a_passing_column_can_take_idle_escorts_only_on_its_own_route() {
        let (mut world, mut data, _) = fixture();
        let post = (2., 3.);
        let goal = (90., 70.);
        data.units.insert(
            33,
            UnitType {
                ground_range: 7.,
                food_required: 3.,
                ..Default::default()
            },
        );
        world.allies.insert(9, unit(9, 33, 2., 3.));
        world.allies.get_mut(&2).unwrap().orders.push(Order {
            ability: 16,
            ..Default::default()
        });
        let mut ops = Operations {
            guards: [2, 3, 4, 5].into(),
            outbound: [(9, goal)].into(),
            proposed: Some(goal),
            ..Default::default()
        };
        let escorts = |w: &World, dest, spare| {
            let mut tags = vec![];
            ops.escort_column(w, &data, (post, spare), dest, &mut tags);
            tags
        };
        assert!(escorts(&world, (70., 80.), 3.).is_empty());
        world.allies.get_mut(&9).unwrap().x = 24.;
        assert!(escorts(&world, goal, 3.).is_empty());
        world.allies.get_mut(&9).unwrap().x = 2.;
        assert_eq!(escorts(&world, goal, 2.), [3, 4]);
        assert_eq!(escorts(&world, goal, 8.), [3, 4, 5]);
        assert_eq!(ops.guards.len(), 4);
        let order = Action::UnitCommand {
            ability: ATTACK,
            tags: vec![3],
            queue: false,
            target: Target::Point {
                x: goal.0,
                y: goal.1,
            },
        };
        ops.record(&order, false);
        assert_eq!(ops.guards.len(), 4);
        ops.record(&order, true);
        assert_eq!(ops.guards, [2, 4, 5].into());
    }

    #[test]
    fn expansion_guard_preserves_the_opening_melee_attack() {
        let (mut w, mut d, map) = fixture();
        w.allies.insert(9, unit(9, 18, 8., 7.));
        d.units.get_mut(&48).unwrap().movement_speed = 3.;
        d.units.insert(
            73,
            UnitType {
                ground_range: 0.1,
                movement_speed: 3.,
                food_required: 2.,
                ..Default::default()
            },
        );
        for tag in 2..=3 {
            w.allies.get_mut(&tag).unwrap().kind = 73;
        }
        let mut ops = Operations {
            guard_expansion: true,
            ..Default::default()
        };
        let mut external = Vec::new();
        ops.plan(&w, &d, &map, &[2, 3, 4, 5], &mut external);
        assert_eq!(ops.guards, BTreeSet::from([4, 5]));
        for tag in 2..=3 {
            assert_eq!(route_for(&external, tag), Some((14., 14.)));
        }
    }

    #[test]
    fn assembling_defenders_cover_an_active_builder_from_the_home_side() {
        let (mut world, mut data, map) = fixture();
        data.units.get_mut(&48).unwrap().movement_speed = 3.;
        let mut site = unit(6, 18, 15., 1.);
        site.progress = 0.5;
        world.allies.insert(6, site);
        let mut builder = unit(7, 45, 13., 1.);
        builder.orders.push(Order::point(318, 15., 1.));
        world.allies.insert(7, builder);
        world
            .allies
            .get_mut(&3)
            .unwrap()
            .orders
            .push(Order::point(16, 8., 8.));
        let mut ops = Operations {
            build_hall: Some(318),
            ..Default::default()
        };
        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &[2, 3], &mut orders);
        assert_eq!(route_for(&orders, 2), Some((8., 1.)));
        assert_eq!(route_for(&orders, 3), None);
        assert!(!ops.departed);
        orders.clear();
        world.allies.get_mut(&7).unwrap().orders.clear();
        ops.plan(&world, &data, &map, &[2, 3], &mut orders);
        assert!(orders.is_empty());
    }

    #[test]
    fn a_small_raid_can_draw_idle_guards_to_an_expansion_under_construction() {
        let (mut world, mut data, map) = fixture();
        world.allies.insert(9, unit(9, 18, 8., 7.));
        let goal = (13., 2.);
        let mut builder = unit(12, 45, 8., 6.);
        builder.orders.push(Order::at_point(318, goal));
        world.allies.insert(12, builder);
        data.units.get_mut(&48).unwrap().movement_speed = 3.;
        data.units.insert(
            45,
            UnitType {
                ground_range: 0.1,
                food_required: 1.,
                ..UnitType::default()
            },
        );
        let mut ops = Operations {
            home: Some((1., 1.)),
            protect_growth: true,
            build_hall: Some(318),
            ..Default::default()
        };
        let mut responses = |w: &World, enemies: &[&Unit]| {
            let mut force: Vec<_> = (2..=5).map(|tag| &w.allies[&tag]).collect();
            let mut external = vec![];
            ops.stage_guards(w, &data, &map, &mut force, enemies, &mut external);
            (2..=5)
                .filter(|&tag| route_for(&external, tag) == Some(goal))
                .collect::<Vec<_>>()
        };
        let scout = unit(50, 45, 13., 2.);
        let attacker = unit(51, 48, 13., 2.);
        assert!(responses(&world, &[]).is_empty());
        assert!(responses(&world, &[&scout]).is_empty());
        let flank = unit(52, 48, 13., 3.);
        let rear = unit(53, 48, 13., 4.);
        assert!(responses(&world, &[&attacker, &flank, &rear]).is_empty());
        assert_eq!(responses(&world, &[&attacker]), [2, 3]);
        // An attack queue and a unit in another fight must be left alone.
        world.allies.get_mut(&2).unwrap().orders = vec![Order::default(); 2];
        let local = unit(52, 48, 2., -1.5);
        assert_eq!(responses(&world, &[&attacker, &local]), [4, 5]);
        world.allies.get_mut(&12).unwrap().orders.clear();
        assert!(responses(&world, &[&attacker]).is_empty());
        let mut hall = unit(20, 18, goal.0, goal.1);
        hall.progress = 0.1;
        world.allies.insert(20, hall);
        assert_eq!(responses(&world, &[&attacker]), [3, 4]);
        world.allies.get_mut(&20).unwrap().progress = 1.;
        assert!(responses(&world, &[&attacker]).is_empty());
    }

    #[test]
    fn growth_guards_accept_melee_but_leave_an_active_order_alone() {
        let (mut w, mut d, map) = fixture();
        w.allies.insert(9, unit(9, 18, 8., 7.));
        d.units.get_mut(&48).unwrap().movement_speed = 3.;
        d.units.insert(
            73,
            UnitType {
                ground_range: 0.1,
                movement_speed: 3.,
                food_required: 2.,
                ..Default::default()
            },
        );
        w.allies.get_mut(&2).unwrap().kind = 73;
        w.allies
            .get_mut(&3)
            .unwrap()
            .orders
            .push(mothman::world::Order {
                ability: 23,
                ..Default::default()
            });
        let mut ops = Operations {
            protect_growth: true,
            ..Default::default()
        };
        ops.plan(&w, &d, &map, &[2, 3, 4, 5], &mut Vec::new());
        assert_eq!(ops.guards, BTreeSet::from([2, 4, 5]));
    }

    #[test]
    fn growth_reserve_leaves_a_ground_specialist_free_only_after_cover_arrives() {
        let (mut w, mut d, map) = fixture();
        w.allies.insert(9, unit(9, 18, 8., 7.));
        d.units.get_mut(&48).unwrap().movement_speed = 3.;
        d.units.insert(
            33,
            UnitType {
                ground_range: 7.,
                movement_speed: 3.,
                food_required: 3.,
                vespene_cost: 125,
                ..Default::default()
            },
        );
        w.allies.get_mut(&3).unwrap().kind = 33;
        for cover in [false, true] {
            let mut ops = Operations {
                home: Some((1., 1.)),
                protect_growth: true,
                ..Default::default()
            };
            if cover {
                ops.guards.insert(2);
            }
            let mut army = vec![&w.allies[&2], &w.allies[&3], &w.allies[&4]];
            ops.stage_guards(&w, &d, &map, &mut army, &[], &mut Vec::new());
            assert_eq!(ops.guards.contains(&3), !cover);
            assert!(ops.guards.contains(&4));
            assert_eq!(army.contains(&&w.allies[&3]), cover);
        }
    }

    #[test]
    fn growth_reserve_leaves_a_paused_assault_at_the_front() {
        let (mut world, mut data, map) = fixture();
        data.units.get_mut(&48).unwrap().movement_speed = 3.;
        world.allies.insert(9, unit(9, 18, 8., 7.));
        world.allies.insert(2, unit(2, 48, 41., 38.));
        let mut ops = Operations {
            protect_growth: true,
            home: Some((1., 1.)),
            ..Default::default()
        };
        let mut force = vec![&world.allies[&2], &world.allies[&3]];
        let mut external = Vec::new();
        ops.stage_guards(&world, &data, &map, &mut force, &[], &mut external);
        assert_eq!(force, [&world.allies[&2]]);
        assert_eq!(ops.guards, BTreeSet::from([3]));
        assert!(external.iter().all(|c| !c.tags.contains(&2)));
    }

    #[test]
    fn support_for_a_working_line_counts_posted_defenders_and_visible_raiders() {
        let (mut world, data, _) = fixture();
        world.allies.insert(10, unit(10, 18, 33., 7.));
        world.allies.insert(11, unit(11, 48, 33., 8.));
        let raids: Vec<_> = (0..6).map(|i| unit(100 + i, 48, 43., 7.)).collect();
        let nearby: Vec<_> = raids.iter().collect();
        let reinforce = |w: &World, count| {
            guard::reinforcing(w, &data, &[2, 3, 4, 5, 11], &nearby[..count], nearby[0])
        };
        assert!(!reinforce(&world, 3));
        world.allies.get_mut(&10).unwrap().assigned_harvesters = 8;
        assert!(reinforce(&world, 3));
        assert!(!reinforce(&world, 6));
        world.dead_units.push(11);
        assert!(!reinforce(&world, 3));
    }

    #[test]
    fn only_free_posted_guards_meet_a_visible_charge_at_a_working_base() {
        let (mut world, mut data, map) = fixture();
        data.units.get_mut(&48).unwrap().movement_speed = 3.;
        let mut base = unit(9, 18, 8., 7.);
        base.radius = 2.;
        base.assigned_harvesters = 12;
        world.allies.insert(9, base);
        world
            .allies
            .get_mut(&3)
            .unwrap()
            .orders
            .push(Order::point(16, 4., 4.));
        // One guard already has a shot. The last unit is a reinforcement
        // that has yet to be posted.
        world.allies.insert(4, unit(4, 48, 12., 7.));
        let screen = |w: &World, enemy: &Unit| {
            let mut ops = Operations {
                home: Some((1., 1.)),
                protect_growth: true,
                guards: [2, 3, 4].into(),
                ..Default::default()
            };
            let mut force = (2..=5).map(|tag| &w.allies[&tag]).collect();
            let mut out = vec![];
            ops.stage_guards(w, &data, &map, &mut force, &[enemy], &mut out);
            assert!(ops.guards.contains(&2));
            out.into_iter()
                .filter(|c| c.target == Target::Point { x: 14., y: 7. })
                .flat_map(|c| c.tags)
                .collect::<Vec<_>>()
        };
        let mut bane = unit(100, 9, 15., 7.);
        assert!(screen(&world, &bane).is_empty());
        world.allies.insert(11, unit(11, 45, 2., 3.));
        assert_eq!(screen(&world, &bane), [2]);
        // Tag 2 is inside both perimeters. Its own mineral line
        // must not lose cover to the earlier hall in tag order.
        let mut adjacent = unit(10, 18, 2., 2.);
        adjacent.assigned_harvesters = 10;
        world.allies.insert(10, adjacent);
        assert!(screen(&world, &bane).is_empty());
        world.allies.remove(&10);
        bane.hallucination = true;
        assert!(screen(&world, &bane).is_empty());
        bane.hallucination = false;
        world.allies.get_mut(&9).unwrap().assigned_harvesters = 0;
        assert!(screen(&world, &bane).is_empty());
    }

    #[test]
    fn idle_local_anti_air_guards_screen_an_inbound_transport() {
        let (mut world, mut data, map) = fixture();
        let marine = data.units.get_mut(&48).unwrap();
        marine.movement_speed = 3.;
        let mut ground_only = marine.clone();
        ground_only.air_range = 0.;
        data.units.insert(51, ground_only);

        let mut base = unit(9, 18, 8., 7.);
        base.radius = 2.;
        base.assigned_harvesters = 8;
        world.allies.insert(9, base);
        let mut far_base = unit(10, 18, 32., 11.);
        far_base.assigned_harvesters = 8;
        world.allies.insert(10, far_base);
        let mut patch = unit(11, 341, 8., 12.);
        patch.mineral_contents = 1200;
        world.neutral.insert(11, patch);

        world.allies.insert(2, unit(2, 48, 13., 11.));
        let mut busy = unit(3, 48, 13., 11.);
        busy.orders.push(Order::point(16, 14., 12.));
        world.allies.insert(3, busy);
        world.allies.insert(4, unit(4, 51, 13., 11.));
        world.allies.insert(5, unit(5, 48, 32., 11.));

        let screen = |kind, sightings: &[Option<Point>]| {
            let mut world = world.clone();
            let mut ops = Operations {
                home: Some((1., 1.)),
                protect_growth: true,
                guards: [2, 3, 4, 5].into(),
                ..Default::default()
            };
            let mut out = vec![];
            for (i, sighting) in sightings.iter().enumerate() {
                world.tick = 100 + i as u32 * 4;
                world.enemies.clear();
                if let Some((x, y)) = sighting {
                    let mut transport = unit(100, kind, *x, *y);
                    transport.flying = true;
                    world.enemies.insert(100, transport);
                }
                let visible: Vec<_> = world.enemies.values().collect();
                let mut force = (2..=5).map(|tag| &world.allies[&tag]).collect();
                out.clear();
                ops.stage_guards(&world, &data, &map, &mut force, &visible, &mut out);
            }
            out
        };

        let first = Some((8., 15.5));
        let inbound = Some((8., 14.5));
        // Visible position and type are sufficient even without cargo or an unload order.
        for kind in [54, 81, 893] {
            let commands = screen(kind, &[first, inbound]);
            let [intercept] = commands.as_slice() else {
                panic!("expected one intercept for transport type {kind}");
            };
            assert_eq!(intercept.tags, [2]);
            assert_eq!(intercept.ability, ATTACK);
            assert!(matches!(intercept.target, Target::Point { y, .. } if y > 7.));
        }
        assert!(screen(106, &[first, inbound]).is_empty());
        assert!(screen(893, &[inbound]).is_empty());
        assert!(screen(893, &[first, None, inbound]).is_empty());
        assert!(screen(893, &[inbound, first]).is_empty());
        assert!(screen(893, &[Some((7., 15.5)), first]).is_empty());
        // Outside range now, but the aircraft will cross this guard's
        // firing arc before it gets to the miners.
        assert!(screen(893, &[Some((15.5, 5.5)), Some((15., 6.))]).is_empty());
    }

    #[test]
    fn an_idle_guard_stays_at_a_working_line_until_outnumbered() {
        let (mut world, mut data, map) = fixture();
        data.units.get_mut(&48).unwrap().movement_speed = 3.;
        world.allies.insert(9, unit(9, 18, 8., 7.));
        world.allies.insert(10, unit(10, 18, 33., 7.));
        world.allies.insert(2, unit(2, 48, 33., 8.));
        let orders = |world: &World, visible: u64| {
            let mut ops = Operations {
                protect_growth: true,
                home: Some((1., 1.)),
                ..Default::default()
            };
            let mut force = vec![&world.allies[&2]];
            let raid: Vec<_> = (0..visible).map(|i| unit(100 + i, 48, 43., 7.)).collect();
            let mut out = Vec::new();
            ops.stage_guards(
                world,
                &data,
                &map,
                &mut force,
                &raid.iter().collect::<Vec<_>>(),
                &mut out,
            );
            out.into_iter()
                .map(|c| (c.ability, c.tags))
                .collect::<Vec<_>>()
        };
        assert_eq!(orders(&world, 0), [(ATTACK, vec![2])]);
        world.allies.get_mut(&10).unwrap().assigned_harvesters = 8;
        assert!(orders(&world, 0).is_empty());
        assert!(orders(&world, 3).is_empty());
        assert_eq!(orders(&world, 6), [(16, vec![2])]);
        world
            .allies
            .get_mut(&2)
            .unwrap()
            .orders
            .push(Order::unit(ATTACK, 100));
        assert!(orders(&world, 6).is_empty());
    }

    #[test]
    fn only_reserve_members_get_the_guard_directive_and_rally() {
        let (mut w, mut d, map) = fixture();
        w.allies.insert(9, unit(9, 18, 8., 7.));
        d.units.get_mut(&48).unwrap().movement_speed = 3.;
        w.allies.insert(6, unit(6, 48, 2., 6.));
        let mut ops = Operations {
            guard_expansion: true,
            guard_step: true,
            ..Default::default()
        };
        let mut orders = Vec::new();
        let groups = ops.plan(&w, &d, &map, &[2, 3, 4, 5, 6], &mut orders);
        assert_eq!(groups.len(), 2);
        assert_eq!(
            (groups[0].id, groups[0].tags.as_slice()),
            (ARMY, &[6_u64][..])
        );
        assert_eq!(
            (groups[1].id, groups[1].tags.as_slice()),
            (GUARDS, &[2, 3, 4, 5][..])
        );
        assert!(
            orders
                .iter()
                .any(|o| o.source == GUARDS && o.tags == [2, 3, 4, 5])
        );
        assert!(orders.iter().any(|o| o.source == ARMY && o.tags == [6]));
        orders.clear();
        w.allies.remove(&6);
        let groups = ops.plan(&w, &d, &map, &[2, 3, 4, 5], &mut orders);
        assert_eq!(groups.len(), 1);
        assert_eq!(groups[0].id, GUARDS);
        w.allies.remove(&9);
        orders.clear();
        let groups = ops.plan(&w, &d, &map, &[2, 3, 4, 5], &mut orders);
        assert_eq!(groups.len(), 1);
        assert_eq!(groups[0].id, ARMY);
    }

    fn finish_fixture() -> (World, UnitData, Vec<Group>) {
        use mothman::world::Weapon;
        let (mut w, mut d, _) = fixture();
        let shooter = d.units.get_mut(&48).unwrap();
        shooter.weapons.push(Weapon {
            attacks: 1,
            target_type: 1,
            damage: 6.,
            speed: 1.,
            range: 5.,
            ..Default::default()
        });
        let mut worker = shooter.clone();
        worker.ground_range = 0.2;
        d.units.insert(84, worker);
        w.enemies.insert(9, unit(9, 18, 5., 2.));
        w.enemies.insert(10, unit(10, 84, 2.1, 2.));
        let order = Order::unit(23, 9);
        for tag in [2, 3, 4, 5] {
            w.allies.get_mut(&tag).unwrap().orders.push(order);
        }
        w.allies.get_mut(&3).unwrap().cooldown = 9.;
        w.allies.get_mut(&4).unwrap().orders.push(order);
        w.allies.get_mut(&5).unwrap().x = 12.;
        let groups = vec![Group {
            id: ARMY,
            value: 2,
            tags: vec![2, 3, 4, 5],
        }];
        (w, d, groups)
    }

    #[test]
    fn finishers_exclude_queues_and_other_fronts_and_release_on_loss_of_contact() {
        let (mut w, d, mut groups) = finish_fixture();
        let army = groups.clone();
        assert!(objective::Progress::default().assign(&w, &d, &mut groups, &[]));
        assert_eq!(groups[0].tags, [4, 5]);
        assert_eq!(groups[1].tags, [2, 3]);
        assert_eq!(groups[1].id, objective::FINISHERS);
        let mut external = Vec::new();
        attack_route(&mut external, (10., 10.), vec![2]);
        assert!(!objective::Progress::default().assign(&w, &d, &mut army.clone(), &external));
        w.enemies.get_mut(&10).unwrap().x = 15.;
        assert!(!objective::Progress::default().assign(&w, &d, &mut army.clone(), &[]));
        w.enemies.get_mut(&10).unwrap().x = 2.1;
        w.enemies.remove(&9);
        assert!(!objective::Progress::default().assign(&w, &d, &mut army.clone(), &[]));
    }

    #[test]
    fn construction_growth_can_reverse_a_finish_and_requires_current_vision() {
        let (mut w, d, groups) = finish_fixture();
        let mut history = objective::Progress::default();
        let site = w.enemies.get_mut(&9).unwrap();
        site.health_max = 1000.;
        site.progress = 0.2;
        assert!(!history.assign(&w, &d, &mut groups.clone(), &[]));
        w.tick += 4;
        w.enemies.get_mut(&9).unwrap().progress = 0.21;
        assert!(!history.assign(&w, &d, &mut groups.clone(), &[]));
        w.tick += 4;
        w.enemies.get_mut(&9).unwrap().progress = 0.2101;
        assert!(history.assign(&w, &d, &mut groups.clone(), &[]));
        let site = w.enemies.remove(&9).unwrap();
        w.tick += 4;
        assert!(!history.assign(&w, &d, &mut groups.clone(), &[]));
        w.enemies.insert(9, site);
        w.tick += 4;
        assert!(!history.assign(&w, &d, &mut groups.clone(), &[]));
    }

    #[test]
    fn finishers_reconsider_when_pressure_outpaces_remaining_damage() {
        let (mut w, mut d, groups) = finish_fixture();
        w.enemies.insert(11, unit(11, 48, 4., 3.));
        assert!(objective::Progress::default().assign(&w, &d, &mut groups.clone(), &[]));
        w.enemies.get_mut(&9).unwrap().health = 150.;
        assert!(!objective::Progress::default().assign(&w, &d, &mut groups.clone(), &[]));
        w.enemies.get_mut(&9).unwrap().health = 20.;
        d.units.get_mut(&84).unwrap().weapons.clear();
        assert!(!objective::Progress::default().assign(&w, &d, &mut groups.clone(), &[]));
    }

    #[test]
    fn only_detour_an_outbound_unit_under_unanswered_air_fire() {
        let (mut w, mut data, map) = fixture();
        w.allies.clear();
        let mut runner = unit(9, 110, 0.5, 8.);
        runner.radius = 0.5;
        data.units.insert(
            110,
            UnitType {
                movement_speed: 2.,
                ground_range: 4.,
                ..Default::default()
            },
        );
        data.units.insert(
            55,
            UnitType {
                movement_speed: 3.,
                ground_range: 2.,
                ..Default::default()
            },
        );
        let mut air = unit(11, 55, 7., 8.);
        air.flying = true;
        w.enemies.insert(11, air);
        let goal = (15.5, 8.);
        let mut ops = Operations {
            proposed: Some(goal),
            ..Default::default()
        };
        let route = |(x, y)| Action::UnitCommand {
            ability: ATTACK,
            target: Target::Point { x, y },
            tags: vec![9],
            queue: false,
        };
        let plan = |ops: &Operations, world: &World, data: &UnitData| {
            let mut force = vec![&runner];
            let mut orders = Vec::new();
            ops.bypass(
                world,
                data,
                &map,
                &world.enemies.values().collect::<Vec<_>>(),
                &mut force,
                &mut orders,
            );
            assert_eq!(orders.len() + force.len(), 1);
            orders.pop().map(|order| {
                assert_eq!(order.tags, [9]);
                assert_eq!(order.ability, ATTACK);
                let Target::Point { x, y } = order.target else {
                    panic!("expected a waypoint")
                };
                (x, y)
            })
        };
        assert!(plan(&ops, &w, &data).is_none());
        ops.record(&route(goal), true);
        let bend = plan(&ops, &w, &data).unwrap();
        for (a, b) in [(xy(&runner), bend), (bend, goal)] {
            assert!(flank::clearance(a, b, (7., 8.)) > 2.5);
        }
        w.allies.insert(7, unit(7, 48, 6., 8.));
        assert!(plan(&ops, &w, &data).is_none());
        w.allies.clear();
        w.enemies.insert(12, unit(12, 18, 2., 8.));
        assert!(plan(&ops, &w, &data).is_none());
        w.enemies.remove(&12);
        data.units.get_mut(&110).unwrap().movement_speed = 4.;
        assert!(plan(&ops, &w, &data).is_none());
        data.units.get_mut(&110).unwrap().movement_speed = 2.;
        w.effects.push(mothman::world::Effect {
            id: 1,
            positions: vec![bend],
            ..Default::default()
        });
        let other = plan(&ops, &w, &data).unwrap();
        assert_ne!(other, bend);
        w.effects[0].positions.push(other);
        assert!(plan(&ops, &w, &data).is_none());
        w.effects.clear();
        ops.record(&route(other), true);
        assert!(plan(&ops, &w, &data).is_none());
    }

    fn air_fixture() -> (World, UnitData, MapInfo) {
        use mothman::{
            perception::{ORACLE, ORACLE_WEAPON},
            world::Weapon,
        };
        let (mut w, mut d, map) = fixture();
        w.allies.get_mut(&1).unwrap().assigned_harvesters = 12;
        for tag in 2..=5 {
            let mut defender = unit(tag, 74, 10., tag as f32);
            defender.health = 80.;
            defender.shield = 80.;
            w.allies.insert(tag, defender);
        }
        d.units.insert(
            74,
            UnitType {
                movement_speed: 3.,
                air_range: 6.,
                ground_range: 6.,
                food_required: 2.,
                weapons: vec![Weapon {
                    target_type: 3,
                    damage: 18.,
                    speed: 1.87,
                    attacks: 1,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        let mut raid = unit(10, ORACLE, 1., 5.);
        raid.flying = true;
        raid.health = 100.;
        raid.shield = 60.;
        raid.buffs.push(ORACLE_WEAPON);
        w.enemies.insert(10, raid);
        d.units.insert(
            ORACLE,
            UnitType {
                food_required: 3.,
                ..Default::default()
            },
        );
        (w, d, map)
    }

    #[test]
    fn only_redirect_accepted_outbound_orders_and_count_the_returning_formation() {
        let (mut w, d, map) = air_fixture();
        let raid = w.enemies.remove(&10).unwrap();
        let mut ops = Operations::default();
        let mut orders = Vec::new();
        let army = [2, 3, 4, 5];
        ops.plan(&w, &d, &map, &army, &mut orders);
        let target = orders[0].target;
        let Target::Point { x, y } = target else {
            panic!("expected an outbound point")
        };
        let route = Order::point(ATTACK, x, y);
        for tag in army {
            w.allies.get_mut(&tag).unwrap().orders.push(route);
        }
        w.enemies.insert(10, raid);
        orders.clear();
        Operations::default().plan(&w, &d, &map, &army, &mut orders);
        assert!(orders.is_empty());
        // Receive an army receipt, then observe one queued path and one
        // changed destination. Neither may be commandeered for the raid.
        ops.record(
            &Action::UnitCommand {
                ability: ATTACK,
                target,
                tags: army.to_vec(),
                queue: false,
            },
            true,
        );
        w.allies.get_mut(&4).unwrap().orders.push(route);
        w.allies.get_mut(&5).unwrap().orders[0].target =
            mothman::world::OrderTarget::from_point_raw(12., 14.);
        let groups = ops.plan(&w, &d, &map, &army, &mut orders);
        assert_eq!(groups[0].tags, army);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags.len(), 2);
        assert!(orders[0].tags.iter().all(|t| *t == 2 || *t == 3));
        let action = Action::UnitCommand {
            ability: ATTACK,
            target: orders[0].target,
            tags: orders[0].tags.clone(),
            queue: false,
        };
        assert!(!ops.is_wave_launch(&action));
        ops.record(&action, true);
        for tag in [2, 3] {
            w.allies.get_mut(&tag).unwrap().orders[0].target =
                mothman::world::OrderTarget::from_point_raw(1.65, 5.);
        }
        // New idle support must not get sent after an already assigned pair.
        for tag in [4, 5] {
            w.allies.get_mut(&tag).unwrap().orders.clear();
        }
        orders.clear();
        ops.plan(&w, &d, &map, &army, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [4, 5]);
        assert_eq!(orders[0].target, Target::Point { x, y });
    }

    #[test]
    fn divert_nearby_guards_only_for_a_contestable_hall_under_fire() {
        let (mut w, d, map) = air_fixture();
        let hall = w.allies.get_mut(&1).unwrap();
        hall.assigned_harvesters = 0;
        hall.health_max = hall.health;
        hall.radius = 2.;
        for tag in 2..=5 {
            w.allies.get_mut(&tag).unwrap().x = 20.;
        }
        // The attacker can reach the edge of the evacuated hall.
        w.enemies.insert(10, unit(10, 74, 1., 9.));
        let response = |w: &World| {
            let mut orders = vec![];
            let mut force: Vec<_> = (2..=5).map(|t| &w.allies[&t]).collect();
            let visible: Vec<_> = w.enemies.values().collect();
            Operations::default().intercept(w, &d, &map, &visible, &mut force, &mut orders);
            orders
        };
        assert!(response(&w).is_empty());
        w.allies.get_mut(&1).unwrap().health -= 1.;
        let orders = response(&w);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, ATTACK);
        assert_eq!(orders[0].target, Target::Point { x: 1., y: 9. });
        assert_eq!(orders[0].tags, [5, 4]);
        w.enemies.get_mut(&10).unwrap().y = 9.5;
        assert!(response(&w).is_empty());
        w.enemies.get_mut(&10).unwrap().y = 9.;
        // Support outside firing range still changes the local odds.
        w.enemies.insert(11, unit(11, 74, 1., 12.));
        assert!(response(&w).is_empty());
    }

    #[test]
    fn revealed_mines_get_a_local_response_even_without_catalog_weapons() {
        let (mut w, mut d, map) = air_fixture();
        d.units.insert(
            500,
            UnitType {
                food_required: 2.,
                ..Default::default()
            },
        );
        w.enemies.insert(10, unit(10, 500, 1., 5.));
        let response = |w: &World, d: &UnitData| {
            let mut orders = vec![];
            let mut force: Vec<_> = (2..=5).map(|t| &w.allies[&t]).collect();
            let visible: Vec<_> = w.enemies.values().collect();
            Operations::default().intercept(w, d, &map, &visible, &mut force, &mut orders);
            orders
        };
        let orders = response(&w, &d);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, ATTACK);
        assert_eq!(orders[0].tags.len(), 2);
        assert_eq!(orders[0].target, Target::Point { x: 1., y: 5. });
        w.enemies.get_mut(&10).unwrap().cloak = 1;
        assert!(response(&w, &d).is_empty());
        w.enemies.get_mut(&10).unwrap().cloak = 2;
        w.allies.get_mut(&1).unwrap().assigned_harvesters = 0;
        assert!(response(&w, &d).is_empty());
        w.allies.get_mut(&1).unwrap().assigned_harvesters = 10;
        d.units.get_mut(&74).unwrap().ground_range = 0.;
        assert!(response(&w, &d).is_empty());
        d.units.get_mut(&74).unwrap().ground_range = 6.;
        for tag in 2..=5 {
            w.allies.get_mut(&tag).unwrap().x = 24.;
        }
        let mut other = unit(6, 18, 24., 1.);
        other.assigned_harvesters = 12;
        w.allies.insert(6, other);
        assert_eq!(response(&w, &d).len(), 1);
        w.enemies.insert(11, unit(11, 48, 24., 12.));
        assert!(response(&w, &d).is_empty());
    }

    #[test]
    fn leave_melee_out_of_a_mine_response_when_ranged_units_can_clear_it() {
        let (mut w, mut d, map) = air_fixture();
        d.units.insert(
            500,
            UnitType {
                food_required: 2.,
                ..Default::default()
            },
        );
        d.units.insert(
            73,
            UnitType {
                ground_range: 0.1,
                movement_speed: 3.,
                food_required: 2.,
                ..Default::default()
            },
        );
        w.enemies.insert(10, unit(10, 500, 1., 5.));
        for tag in 2..=4 {
            w.allies.get_mut(&tag).unwrap().kind = 73;
        }
        let response = |w: &World| {
            let mut orders = vec![];
            let mut force: Vec<_> = (2..=5).map(|t| &w.allies[&t]).collect();
            Operations::default().intercept(
                w,
                &d,
                &map,
                &[&w.enemies[&10]],
                &mut force,
                &mut orders,
            );
            orders
        };
        assert_eq!(response(&w)[0].tags, [5]);
        w.allies.get_mut(&5).unwrap().x = 5.;
        assert!(response(&w).is_empty());
        w.allies.get_mut(&5).unwrap().x = 60.;
        assert_eq!(response(&w)[0].tags.len(), 2);
    }

    #[test]
    fn mixed_raid_keeps_distinct_responders_for_each_target() {
        let (mut w, mut d, map) = air_fixture();
        d.units.insert(
            500,
            UnitType {
                food_required: 2.,
                ..Default::default()
            },
        );
        w.enemies.insert(11, unit(11, 500, 1., 4.));
        let mut orders = vec![];
        let mut force: Vec<_> = (2..=5).map(|t| &w.allies[&t]).collect();
        let covered = Operations::default().intercept(
            &w,
            &d,
            &map,
            &[&w.enemies[&11], &w.enemies[&10]],
            &mut force,
            &mut orders,
        );
        assert_eq!(covered, BTreeSet::from([10, 11]));
        assert_eq!(orders.len(), 2);
        assert!(orders[0].tags.iter().all(|t| !orders[1].tags.contains(t)));
        assert!(force.is_empty());
    }

    #[test]
    fn a_ground_raider_can_reach_miners_without_firing_on_the_hall() {
        let (mut w, mut d, map) = fixture();
        d.units.get_mut(&48).unwrap().movement_speed = 3.;
        w.allies.get_mut(&1).unwrap().assigned_harvesters = 8;
        w.allies.insert(6, unit(6, 45, 7., 1.));
        w.enemies.insert(10, unit(10, 48, 12., 1.));
        let response = |w: &World| {
            let mut orders = vec![];
            let mut force = vec![&w.allies[&2], &w.allies[&3]];
            Operations::default().intercept(
                w,
                &d,
                &map,
                &[&w.enemies[&10]],
                &mut force,
                &mut orders,
            );
            route_for(&orders, 2)
        };
        assert_eq!(response(&w), Some((12., 1.)));
        w.allies.get_mut(&6).unwrap().x = 6.;
        assert_eq!(response(&w), None);
        w.allies.get_mut(&6).unwrap().x = 7.;
        w.allies.get_mut(&1).unwrap().assigned_harvesters = 0;
        assert_eq!(response(&w), None);
    }

    #[test]
    fn raids_require_local_support_an_active_weapon_and_a_working_base() {
        let (mut w, d, map) = air_fixture();
        let check = |w: &World| {
            let mut orders = vec![];
            let mut force: Vec<_> = (2..=5).map(|t| &w.allies[&t]).collect();
            Operations::default().intercept(
                w,
                &d,
                &map,
                &[&w.enemies[&10]],
                &mut force,
                &mut orders,
            );
            orders.len()
        };
        assert_eq!(check(&w), 1);
        w.allies.get_mut(&1).unwrap().assigned_harvesters = 0;
        assert_eq!(check(&w), 0);
        w.allies.get_mut(&1).unwrap().assigned_harvesters = 12;
        let buffs = std::mem::take(&mut w.enemies.get_mut(&10).unwrap().buffs);
        assert_eq!(check(&w), 0);
        w.enemies.get_mut(&10).unwrap().buffs = buffs;
        for tag in 2..=5 {
            w.allies.get_mut(&tag).unwrap().x = 19.;
        }
        assert_eq!(check(&w), 0);
        w.allies.get_mut(&2).unwrap().x = 10.;
        assert_eq!(check(&w), 1);
        for tag in 3..=5 {
            w.allies.get_mut(&tag).unwrap().x = 42.;
        }
        assert_eq!(check(&w), 0);
    }

    #[test]
    fn a_quiet_line_can_rescue_an_evacuated_hall_before_it_falls() {
        let (mut world, data, map) = air_fixture();
        let hall = world.allies.get_mut(&1).unwrap();
        hall.health_max = 1500.;
        hall.health = 1400.;
        hall.assigned_harvesters = 0;
        let mut second = unit(12, 18, 15., 15.);
        second.assigned_harvesters = 8;
        world.allies.insert(12, second);
        for tag in 2..=5 {
            let defender = world.allies.get_mut(&tag).unwrap();
            defender.x = 14.;
            defender.y = 14.;
        }
        let dispatch = |w: &World| {
            let mut orders = vec![];
            let mut force: Vec<_> = (2..=5).map(|t| &w.allies[&t]).collect();
            let visible: Vec<_> = w.enemies.values().collect();
            Operations::default().intercept(w, &data, &map, &visible, &mut force, &mut orders);
            orders
        };
        let orders = dispatch(&world);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [2, 3]);
        // A live second raid keeps these guards at their own site.
        world.enemies.insert(13, unit(13, 74, 14., 15.));
        assert!(dispatch(&world).is_empty());
        world.enemies.remove(&13);
        world.allies.get_mut(&1).unwrap().health = 1.;
        assert!(dispatch(&world).is_empty());
    }

    #[test]
    fn a_new_raid_turns_back_only_owned_pad_routes_before_contact() {
        let (mut w, mut data, map) = air_fixture();
        let mut pad = unit(11, 134, 15., 15.);
        pad.flying = true;
        data.units.insert(
            134,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        w.allies.insert(11, pad);
        w.enemies.insert(12, unit(12, 74, 15., 14.));
        let mut ops = Operations::default();
        for tag in 2..=5 {
            let guard = w.allies.get_mut(&tag).unwrap();
            guard.orders.push(Order::at_point(
                ATTACK,
                if tag == 4 { (0., 15.) } else { (15., 15.) },
            ));
            if tag == 5 {
                guard.x = 3.;
            }
            ops.retreat.record(tag, tag != 3);
        }
        // The Oracle may still be reported after its tile goes dark.
        // Recall to our own hall, never issue a direct attack into fog.
        for contacts in [
            vec![&w.enemies[&10], &w.enemies[&12]],
            vec![&w.enemies[&12]],
        ] {
            let mut orders = vec![];
            let mut force: Vec<_> = (2..=5).map(|t| &w.allies[&t]).collect();
            ops.intercept(&w, &data, &map, &contacts, &mut force, &mut orders);
            assert_eq!(orders.len(), 1);
            assert_eq!(orders[0].tags, [2]);
            assert_eq!(orders[0].target, Target::Point { x: 1., y: 1. });
        }
        w.dead_units.push(10);
        let mut orders = vec![];
        let mut force: Vec<_> = (2..=5).map(|t| &w.allies[&t]).collect();
        ops.intercept(&w, &data, &map, &[&w.enemies[&12]], &mut force, &mut orders);
        assert!(orders.is_empty());
    }

    #[test]
    fn concurrent_raids_assign_disjoint_pairs_at_working_bases() {
        let (mut w, mut d, map) = air_fixture();
        let mut second = unit(11, 18, 15., 15.);
        second.assigned_harvesters = 5;
        w.allies.insert(11, second);
        // Ordinary ground weapon, no toggled beam.
        let mut flyer = unit(12, 55, 15., 13.);
        flyer.flying = true;
        w.enemies.insert(12, flyer);
        d.units.insert(
            55,
            UnitType {
                ground_range: 6.,
                food_required: 3.,
                weapons: vec![mothman::world::Weapon {
                    target_type: 1,
                    damage: 12.,
                    speed: 1.,
                    attacks: 2,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        for tag in 2..=5 {
            let u = w.allies.get_mut(&tag).unwrap();
            (u.x, u.y) = if tag <= 3 { (9., 1.) } else { (6., 15.) };
        }
        let mut orders = Vec::new();
        let groups = Operations::default().plan(&w, &d, &map, &[5, 3, 2, 4], &mut orders);
        assert_eq!(groups[0].tags, [2, 3, 4, 5]);
        assert_eq!(orders.len(), 2);
        assert_eq!(orders[0].tags, [2, 3]);
        assert_eq!(orders[1].tags, [4, 5]);
        assert_ne!(orders[0].target, orders[1].target);
    }

    #[test]
    fn idle_reinforcement_joins_the_fight_unless_already_guarding_another_line() {
        let (mut w, d, map) = air_fixture();
        let guard = w.allies.get_mut(&2).unwrap();
        guard.x = 3.;
        guard.y = 4.;
        guard.shield = 0.;
        guard.health = 5.;
        w.allies.insert(3, unit(3, 74, 14., 14.));
        w.allies.get_mut(&3).unwrap().health = 160.;
        let mut orders = Vec::new();
        let send = |w: &World, orders: &mut Vec<Candidate>| {
            Operations::default().plan(w, &d, &map, &[2, 3], orders);
        };
        send(&w, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [3]);
        assert_eq!(orders[0].target, Target::Point { x: 3., y: 4. });
        orders.clear();
        let mut other = unit(12, 18, 15., 15.);
        other.assigned_harvesters = 12;
        w.allies.insert(12, other);
        send(&w, &mut orders);
        assert!(
            orders
                .iter()
                .all(|o| o.target != Target::Point { x: 3., y: 4. })
        );
    }

    #[test]
    fn compare_the_first_defender_loss_with_clearing_the_whole_raid() {
        use mothman::{engagement::can_intercept, world::Weapon};
        let (mut w, mut d, _) = air_fixture();
        let raid = w.enemies.remove(&10).unwrap();
        let pair = [&w.allies[&2], &w.allies[&3]];
        assert!(can_intercept(&pair, &pair, &[&raid], &d));
        assert!(!can_intercept(&pair[..1], &pair[..1], &[&raid], &d));
        let mut second = raid.clone();
        second.tag = 11;
        assert!(!can_intercept(&pair, &pair, &[&raid, &second], &d));
        let kind = d.units.get_mut(&48).unwrap();
        kind.attributes = vec![1];
        kind.weapons.push(Weapon {
            target_type: 3,
            damage: 6.,
            speed: 0.86,
            attacks: 1,
            ..Default::default()
        });
        let squad: Vec<_> = (12..16).map(|t| unit(t, 48, 2., 2.)).collect();
        let members = squad.iter().collect::<Vec<_>>();
        assert!(!can_intercept(&members, &members, &[&raid], &d));
        // A live weapon profile supersedes the missing-weapon fallback.
        d.units.get_mut(&raid.kind).unwrap().weapons.push(Weapon {
            target_type: 1,
            damage: 80.,
            speed: 1.,
            attacks: 1,
            ..Default::default()
        });
        assert!(!can_intercept(&pair, &pair, &[&raid], &d));
    }

    #[test]
    fn recall_preserves_unowned_queued_targeted_and_local_orders() {
        let (mut world, data, map) = fixture();
        let mut ops = Operations {
            recall: true,
            ..Operations::default()
        };
        for tag in 2..=7 {
            world.allies.insert(tag, unit(tag, 48, 12.0, 10.0));
        }
        let army = [2, 3, 4, 5, 6, 7];
        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert_eq!(orders.len(), 1);
        let route = Action::UnitCommand {
            ability: ATTACK,
            target: Target::Point { x: 14.0, y: 14.0 },
            tags: vec![2, 3, 4, 5, 6],
            queue: false,
        };
        ops.record(&route, true);
        let outbound = Order::point(3674, 14.0, 14.0);
        for tag in army {
            world.allies.get_mut(&tag).unwrap().orders.push(outbound);
        }
        world.allies.get_mut(&3).unwrap().orders.push(outbound);
        world.allies.get_mut(&4).unwrap().orders[0].target =
            mothman::world::OrderTarget::from_unit_raw(10);
        world.allies.get_mut(&5).unwrap().orders[0].target =
            mothman::world::OrderTarget::from_point_raw(7.0, 13.0);
        world.allies.insert(6, unit(6, 48, 4.0, 2.0));
        world.enemies.insert(10, unit(10, 48, 3.0, 2.0));
        orders.clear();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [2]);
        assert_eq!(orders[0].target, Target::Point { x: 3.0, y: 2.0 });
        ops.record(&route, false);
        orders.clear();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(orders.is_empty());
    }

    #[test]
    fn guards_stay_in_local_control_and_only_the_remainder_departs() {
        let (mut world, data, map) = fixture();
        let mut ops = Operations {
            reserve: true,
            recall: true,
            ..Operations::default()
        };
        let mut orders = Vec::new();
        let army = [2, 3, 4, 5, 6];
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(orders.is_empty());
        world.allies.insert(6, unit(6, 48, 2., 6.));
        let groups = ops.plan(&world, &data, &map, &army, &mut orders);
        assert_eq!(groups[0].tags, army);
        assert_eq!(orders[0].tags, [6]);
        orders.clear();
        world.allies.remove(&2);
        world
            .allies
            .get_mut(&6)
            .unwrap()
            .orders
            .push(Order::point(ATTACK, 14., 14.));
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(orders.is_empty());
        assert_eq!(ops.guards.len(), 3);
        assert!(!ops.guards.contains(&6));
        world.allies.insert(7, unit(7, 48, 2., 4.));
        ops.plan(&world, &data, &map, &[3, 4, 5, 6, 7], &mut orders);
        assert!(orders.is_empty());
        assert!(ops.guards.contains(&7));
        world.enemies.insert(10, unit(10, 48, 6., 1.));
        ops.plan(&world, &data, &map, &[3, 4, 5, 6, 7], &mut orders);
        assert_eq!(orders[0].tags, [5]);
    }

    #[test]
    fn forming_army_covers_a_threatened_expansion_without_launching() {
        let (mut world, data, map) = fixture();
        let mut ops = Operations::default();
        let mut site = unit(6, 18, 14., 14.);
        site.progress = 0.55;
        world.allies.insert(6, site);
        let mut orders = Vec::new();
        world.enemies.insert(10, unit(10, 48, 8., 14.));
        ops.plan(&world, &data, &map, &[2, 3], &mut orders);
        assert!(orders.is_empty());
        world.enemies.get_mut(&10).unwrap().x = 10.;
        world
            .allies
            .get_mut(&3)
            .unwrap()
            .orders
            .push(Default::default());
        ops.plan(&world, &data, &map, &[2, 3], &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [2]);
        assert_eq!(orders[0].target, Target::Point { x: 10., y: 14. });
        ops.record(&action_for(&orders[0]), true);
        assert!(!ops.departed && !ops.first_departed && ops.outbound.is_empty());
        orders.clear();
        world.dead_units.push(6);
        ops.plan(&world, &data, &map, &[2, 3], &mut orders);
        assert!(orders.is_empty());
        world.dead_units.clear();
        ops.first_departed = true;
        ops.plan(&world, &data, &map, &[2, 3], &mut orders);
        assert!(orders.is_empty());
    }

    #[test]
    fn forming_defenders_clear_the_last_mineral_line_before_the_wave() {
        let (mut world, mut data, map) = fixture();
        data.units.insert(
            45,
            UnitType {
                ground_range: 0.1,
                ..Default::default()
            },
        );
        world.enemies.insert(20, unit(20, 45, 10., 1.));
        let mut ops = Operations::default();
        ops.set_wave(Some((48, 20, 0)));
        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &[2, 3], &mut orders);
        assert!(orders.is_empty());
        ops.line_blocker = super::super::threats::occupied_line(&world);
        ops.plan(&world, &data, &map, &[2, 3], &mut orders);
        assert_eq!(orders[0].tags, [2, 3]);
        assert!(!ops.departed);
        world.allies.insert(6, unit(6, 18, 2., 14.));
        assert_eq!(super::super::threats::occupied_line(&world), None);
        world.allies.remove(&6);
        world.dead_units.push(20);
        assert_eq!(super::super::threats::occupied_line(&world), None);
    }

    #[test]
    fn small_force_can_defend_before_it_can_depart() {
        let (mut world, data, map) = fixture();
        let mut ops = Operations {
            recall: true,
            ..Operations::default()
        };
        world.allies.insert(2, unit(2, 48, 10.0, 11.0));
        let mut orders = Vec::new();
        world.enemies.insert(10, unit(10, 48, 13.0, 1.0));
        ops.plan(&world, &data, &map, &[2], &mut orders);
        assert!(orders.is_empty());
        world.enemies.insert(10, unit(10, 48, 4.0, 1.0));
        ops.plan(&world, &data, &map, &[2], &mut orders);
        assert_eq!(orders[0].tags, [2]);
        assert!(!ops.departed);
    }

    fn ling_wave() -> (World, UnitData, MapInfo, Vec<u64>) {
        let (mut world, mut data, map) = fixture();
        let mut ling = data.units[&48].clone();
        ling.food_required = 0.5;
        data.units.insert(105, ling);
        let mut queen = data.units[&48].clone();
        queen.food_required = 2.0;
        data.units.insert(126, queen);
        for tag in 2..=11 {
            world.allies.insert(tag, unit(tag, 105, 2.0, tag as f32));
        }
        world.allies.insert(12, unit(12, 126, 3.0, 3.0));
        (world, data, map, (2..=12).collect())
    }

    fn action_for(candidate: &Candidate) -> Action {
        Action::UnitCommand {
            ability: candidate.ability,
            target: candidate.target,
            tags: candidate.tags.clone(),
            queue: false,
        }
    }

    #[test]
    fn staging_releases_only_our_own_accepted_single_order() {
        for (accepted, queued, replaced, launch) in [
            (true, false, false, true),
            (false, false, false, false),
            (true, true, false, false),
            (true, false, true, false),
        ] {
            let (mut world, data, map) = fixture();
            let base = world.allies.get_mut(&1).unwrap();
            base.assigned_harvesters = 8;
            base.radius = 2.5;
            let mut patch = unit(10, 341, 7., 1.);
            patch.mineral_contents = 900;
            world.neutral.insert(patch.tag, patch);
            world.allies.insert(2, unit(2, 48, 3., 10.));
            let mut ops = Operations::default();
            ops.set_wave(Some((48, 4, 0)));
            let mut orders = Vec::new();
            ops.plan(&world, &data, &map, &[2], &mut orders);
            assert_eq!(orders.len(), 1);
            let action = action_for(&orders[0]);
            assert!(!ops.is_wave_launch(&action));
            if accepted {
                ops.record(&action, true);
            }
            assert!(!ops.departed);
            let Target::Point { x, y } = orders[0].target else {
                panic!("expected an assembly point")
            };
            let marine = world.allies.get_mut(&2).unwrap();
            marine.orders.push(Order::at_point(
                ATTACK,
                if replaced { (13., 10.) } else { (x, y) },
            ));
            if queued {
                marine.orders.push(Order::default());
            }
            orders.clear();
            world.allies.insert(3, unit(3, 48, x, y));
            ops.plan(&world, &data, &map, &[2, 3], &mut orders);
            assert_eq!(orders.len(), usize::from(launch));
            if launch {
                assert_eq!(orders[0].tags, [2, 3]);
                assert!(ops.is_wave_launch(&action_for(&orders[0])));
            }
        }
    }

    #[test]
    fn wave_requires_time_and_live_lings_then_reassembles_after_they_die() {
        let (mut world, data, map, army) = ling_wave();
        let mut ops = Operations::default();
        let wave = Some((105, 10, 2128));
        let mut orders = Vec::new();
        ops.set_wave(wave);
        world.tick = 2127;
        let groups = ops.plan(&world, &data, &map, &army, &mut orders);
        assert_eq!(groups[0].tags, army);
        assert!(orders.is_empty());

        world.tick = 2128;
        world.allies.get_mut(&11).unwrap().hallucination = true;
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(orders.is_empty());

        world.allies.get_mut(&11).unwrap().hallucination = false;
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert_eq!(orders[0].tags, (2..=11).collect::<Vec<_>>());
        let launch = action_for(&orders[0]);
        assert!(ops.is_wave_launch(&launch));

        world.dead_units.extend(3..=11);
        ops.set_wave(wave);
        orders.clear();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(orders.is_empty());

        world.dead_units.clear();
        ops.plan(&world, &data, &map, &army, &mut orders);
        ops.record(&action_for(&orders[0]), true);
        assert!(!ops.is_wave_launch(&launch));

        world.dead_units.extend(3..=11);
        ops.set_wave(wave);
        orders.clear();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert_eq!(orders[0].tags, [2]);

        world.dead_units.push(2);
        orders.clear();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(orders.is_empty());
        world.allies.insert(13, unit(13, 105, 2.0, 2.0));
        ops.plan(&world, &data, &map, &[12, 13], &mut orders);
        assert!(orders.is_empty());
    }

    #[test]
    fn a_pursuit_cannot_supply_the_opening_wave() {
        let (mut world, data, map, mut army) = ling_wave();
        let mut ops = Operations::default();
        ops.set_wave(Some((105, 10, 0)));
        let mut orders = Vec::new();
        world.allies.get_mut(&2).unwrap().orders =
            vec![Order::unit(ATTACK, 50), Order::point(16, 2., 2.)];
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(orders.is_empty());

        // A replacement can fill the slot without interrupting either order.
        world.allies.insert(13, unit(13, 105, 3., 3.));
        army.push(13);
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert_eq!(orders[0].tags, (3..=11).chain([13]).collect::<Vec<_>>());
        assert!(ops.is_wave_launch(&action_for(&orders[0])));
    }

    #[test]
    fn batched_wave_keeps_split_receipts_together_and_holds_replacements() {
        let (mut world, data, map, mut army) = ling_wave();
        let mut ops = Operations::default();
        let wave = Some((105, 10, 2128));
        let mut orders = Vec::new();
        ops.batch_waves(true);
        ops.set_wave(wave);
        world.tick = 2128;
        ops.plan(&world, &data, &map, &army, &mut orders);
        let candidate = &orders[0];
        assert_eq!(candidate.tags, (2..=11).collect::<Vec<_>>());
        let partial = |queue| Action::UnitCommand {
            ability: candidate.ability,
            target: candidate.target,
            tags: (2..=10).collect(),
            queue,
        };
        ops.record(&partial(true), true);
        assert!(ops.wave_members.is_empty());
        ops.record(&partial(false), true);
        assert!(!ops.outbound.contains_key(&11));

        orders.clear();
        for tag in 13..=21 {
            world.allies.insert(tag, unit(tag, 105, 12.0, 12.0));
            army.push(tag);
        }
        ops.set_wave(wave);
        let groups = ops.plan(&world, &data, &map, &army, &mut orders);
        assert_eq!(groups[0].tags, army);
        assert_eq!(orders[0].tags, (2..=11).collect::<Vec<_>>());

        orders.clear();
        world.enemies.insert(30, unit(30, 48, 4.0, 1.0));
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(orders[0].tags.contains(&13));
        ops.record(&action_for(&orders[0]), true);
        assert!(!ops.wave_members.contains(&13));

        orders.clear();
        world.enemies.clear();
        world.allies.insert(22, unit(22, 105, 12.0, 12.0));
        army.push(22);
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert_eq!(orders[0].tags, (2..=11).chain(13..=22).collect::<Vec<_>>());
        let mut veteran = orders[0].clone();
        veteran.tags = vec![2];
        ops.record(&action_for(&veteran), true);
        assert!(!ops.wave_members.contains(&13));

        orders.clear();
        world.dead_units.extend(2..=11);
        world.dead_units.push(22);
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(orders.is_empty());
        assert!(ops.wave_members.is_empty());
        ops.set_wave(None);
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert_eq!(orders[0].tags, (12..=21).collect::<Vec<_>>());
    }

    #[test]
    fn covered_expansion_does_not_recall_a_distant_wave() {
        let (mut w, mut d, map, _) = ling_wave();
        let ling = d.units.get_mut(&105).unwrap();
        ling.ground_range = 0.1;
        ling.movement_speed = 4.;
        let mut natural = unit(25, 18, 14., 14.);
        natural.progress = 0.7;
        w.allies.insert(25, natural);
        w.allies.insert(2, unit(2, 105, 14., 13.));
        w.allies.insert(3, unit(3, 105, 13., 13.));
        w.allies.insert(4, unit(4, 105, 40., 12.));
        w.enemies.insert(20, unit(20, 105, 14., 4.));
        let mut ops = Operations::default();
        ops.abort_wave();
        let plan = |ops: &mut Operations, w: &World| {
            let mut orders = vec![];
            ops.plan(w, &d, &map, &[2, 3, 4], &mut orders);
            orders
        };
        let orders = plan(&mut ops, &w);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].tags, [2, 3]);
        assert_eq!(orders[0].target, Target::Point { x: 14., y: 4. });
        ops.record(&action_for(&orders[0]), true);
        for tag in [2, 3] {
            w.allies
                .get_mut(&tag)
                .unwrap()
                .orders
                .push(Order::point(ATTACK, 14., 4.));
        }
        // The scout moved more than the arrival radius. Both orders still
        // cover it. A second contact beyond local capacity must break the hold.
        w.enemies.get_mut(&20).unwrap().y = 9.;
        assert!(plan(&mut ops, &w).is_empty());
        w.enemies.insert(21, unit(21, 105, 13., 10.));
        w.enemies.insert(22, unit(22, 105, 12., 10.));
        assert!(plan(&mut ops, &w).iter().any(|o| o.tags.contains(&4)));
    }

    #[test]
    fn wave_defends_before_launch_and_recalls_to_home_on_abort() {
        let (mut world, data, map, army) = ling_wave();
        let mut ops = Operations::default();
        let mut orders = Vec::new();
        ops.set_wave(Some((105, 10, 2128)));
        world.enemies.insert(20, unit(20, 48, 4.0, 1.0));
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert_eq!(orders[0].target, Target::Point { x: 4.0, y: 1.0 });
        assert!(!ops.is_wave_launch(&action_for(&orders[0])));
        assert!(!ops.departed);

        orders.clear();
        world.tick = 2128;
        world.enemies.clear();
        for tag in 2..=11 {
            world.allies.insert(tag, unit(tag, 105, 12.0, 12.0));
        }
        ops.plan(&world, &data, &map, &army, &mut orders);
        ops.record(&action_for(&orders[0]), true);
        for tag in 2..=11 {
            world
                .allies
                .get_mut(&tag)
                .unwrap()
                .orders
                .push(Order::point(ATTACK, 14.0, 14.0));
        }

        orders.clear();
        ops.set_wave(None);
        ops.abort_wave();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert_eq!(orders[0].tags, (2..=11).collect::<Vec<_>>());
        assert_eq!(orders[0].target, Target::Point { x: 1.0, y: 1.0 });
        assert!(!ops.is_wave_launch(&action_for(&orders[0])));
        ops.record(&action_for(&orders[0]), true);

        orders.clear();
        ops.set_wave(None);
        for tag in 2..=11 {
            world.allies.insert(tag, unit(tag, 105, 2.0, 2.0));
        }
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert_eq!(orders[0].tags, army);
        assert_eq!(orders[0].target, Target::Point { x: 14.0, y: 14.0 });
    }

    #[test]
    fn holds_small_force_then_issues_one_owned_point_order() {
        let (world, data, map) = fixture();
        let mut ops = Operations::default();
        let mut orders = Vec::new();
        let groups = ops.plan(&world, &data, &map, &[3, 2, 2, 100], &mut orders);
        assert_eq!(groups[0].tags, [2, 3]);
        assert!(orders.is_empty());

        let groups = ops.plan(&world, &data, &map, &[5, 4, 3, 2], &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].source, groups[0].id);
        assert_eq!(orders[0].tags, [2, 3, 4, 5]);
        assert_eq!(orders[0].target, Target::Point { x: 14.0, y: 14.0 });
    }

    #[test]
    fn a_lifted_building_over_a_cliff_cannot_block_cleanup_or_scouting() {
        let (mut world, data, _) = fixture();
        let mut grid = [0xff; 32];
        grid[16..].fill(0);
        let mut map = test_map(grid);
        map.start_locations[1] = (15., 5.);
        let mut ops = Operations::default();
        let mut route = |world: &World, expected: Point| {
            let mut orders = vec![];
            ops.plan(world, &data, &map, &[2, 3, 4, 5], &mut orders);
            assert_eq!(ops.objective, Some(expected));
            let (x, y) = expected;
            assert!(
                orders
                    .iter()
                    .any(|c| c.target == Target::Point { x, y } && c.tags.contains(&2))
            );
        };
        let mut hall = unit(10, 18, 10., 6.);
        hall.flying = true;
        world.enemies.insert(10, hall);
        route(&world, (10., 6.));
        world.enemies.get_mut(&10).unwrap().y = 14.;
        world.enemies.insert(11, unit(11, 18, 13., 6.));
        route(&world, (13., 6.));
        world.enemies.remove(&11);
        world.dead_units.push(11);
        // The blocked sighting also occurs in the raw and visible lists.
        route(&world, (15., 5.));
        world.enemies.clear();
        route(&world, (15., 5.));
        assert_eq!(ops.structures[&10].position, (10., 14.));
    }

    #[test]
    fn clear_the_start_then_search_nearby_resource_lines_before_empty_terrain() {
        let (mut world, data, map) = fixture();
        let mut ops = Operations {
            resource_lines: vec![(2., 11.), (14., 9.)],
            ..Default::default()
        };
        let home = (1., 1.);
        let next = |ops: &mut Operations, w: &World| {
            ops.scout_target(w, &data, &map, &[&w.allies[&2]], home, true)
        };
        let start = next(&mut ops, &world);
        assert_eq!(start, Some((14., 14.)));
        ops.objective = start;
        let scout = world.allies.get_mut(&2).unwrap();
        (scout.x, scout.y) = (14., 14.);
        assert_eq!(next(&mut ops, &world), Some((14., 9.)));
        ops.objective = Some((14., 9.));
        assert_eq!(next(&mut ops, &world), ops.objective);
        world.allies.get_mut(&2).unwrap().y = 9.;
        assert_eq!(next(&mut ops, &world), Some((2., 11.)));
    }

    #[test]
    fn approach_a_reported_building_after_known_sites_clear_without_targeting_its_tag() {
        let (mut world, data, map) = fixture();
        // A visibility row with the reported building at x=11 in shroud.
        let mut image = vec![8, 8, 18, 4, 8, 16, 16, 1, 26, 16];
        image.extend([0; 16]);
        for field in [1, 3, 5, 3, 10] {
            image.splice(0..0, [field << 3 | 2, image.len() as u8]);
        }
        world.visibility_map = World::decode(&image, 1).unwrap().visibility_map;
        world.enemies.insert(10, unit(10, 18, 14., 12.));
        world.enemies.insert(11, unit(11, 18, 11., 0.));
        assert_eq!(world.visibility(11., 0.), Some(0));
        let mut ops = Operations::default();
        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &[2, 3, 4, 5], &mut orders);
        assert_eq!(ops.objective, Some((14., 12.)));
        world.enemies.remove(&10);
        world.dead_units.push(10);
        orders.clear();
        ops.plan(&world, &data, &map, &[2, 3, 4, 5], &mut orders);
        assert_eq!(ops.objective, Some((11., 0.)));
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].target, Target::Point { x: 11., y: 0. });
        assert!(!ops.structures.contains_key(&11));
        world.enemies.clear();
        orders.clear();
        ops.plan(&world, &data, &map, &[2, 3, 4, 5], &mut orders);
        assert_ne!(ops.objective, Some((11., 0.)));
    }

    #[test]
    fn remembers_structures_and_leaves_current_and_local_attacks_to_runtime() {
        let (mut world, data, map) = fixture();
        world.enemies.insert(10, unit(10, 18, 14.0, 12.0));
        world.enemies.insert(11, unit(11, 48, 7.0, 2.0));
        world
            .allies
            .get_mut(&3)
            .unwrap()
            .orders
            .push(Order::unit(ATTACK, 11));
        world
            .allies
            .get_mut(&4)
            .unwrap()
            .orders
            .push(Order::point(ATTACK, 11.0, 14.0));
        let mut ops = Operations::default();
        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &[2, 3, 4, 5], &mut orders);
        assert_eq!(orders[0].tags, [5]);
        assert_eq!(orders[0].target, Target::Point { x: 14.0, y: 12.0 });

        world.enemies.clear();
        orders.clear();
        ops.plan(&world, &data, &map, &[2, 3, 4, 5], &mut orders);
        assert_eq!(orders[0].target, Target::Point { x: 14.0, y: 12.0 });

        world.dead_units.push(10);
        orders.clear();
        ops.plan(&world, &data, &map, &[2, 3, 4, 5], &mut orders);
        assert_eq!(orders[0].target, Target::Point { x: 14.0, y: 14.0 });
    }

    fn mixed_force() -> (World, UnitData, MapInfo) {
        let (mut world, mut data, map) = fixture();
        let slow = data.units.get_mut(&48).unwrap();
        slow.movement_speed = 3.0;
        let mut fast = slow.clone();
        fast.movement_speed = 5.0;
        data.units.insert(49, fast);
        let scout = world.allies.get_mut(&2).unwrap();
        scout.kind = 49;
        scout.y = 5.0;
        (world, data, map)
    }

    fn route_for(candidates: &[Candidate], actor: u64) -> Option<Point> {
        candidates.iter().find_map(|c| {
            if let Target::Point { x, y } = c.target
                && c.tags.contains(&actor)
            {
                return Some((x, y));
            }
            None
        })
    }

    #[test]
    fn long_approach_follows_once_and_leaves_queued_orders_alone() {
        let (mut world, data, map) = mixed_force();
        let mut cohesion = cohesion::Cohesion::default();
        let mut orders = Vec::new();
        for first in [true, false, false] {
            let force: Vec<_> = (2..=5).map(|i| &world.allies[&i]).collect();
            cohesion.plan(&force, &data, &map, &[], (60., 60.), &mut orders);
            let ours: Vec<_> = orders.iter().filter(|c| c.tags.contains(&2)).collect();
            assert_eq!(ours.len(), usize::from(first));
            if first {
                assert_eq!(ours[0].ability, 16);
                assert_eq!(ours[0].target, Target::Unit(5));
            }
            world
                .allies
                .get_mut(&2)
                .unwrap()
                .orders
                .push(Order::unit(16, 5));
            orders.clear();
        }
    }

    #[test]
    fn stages_fast_unit_until_core_closes_and_recognizes_replacement_route() {
        let (mut world, data, map) = mixed_force();
        let mut ops = Operations::with_cohesion(true);
        let mut candidates = Vec::new();
        let army = [2, 3, 4, 5];
        let groups = ops.plan(&world, &data, &map, &army, &mut candidates);
        let stage = route_for(&candidates, 2).unwrap();
        assert_eq!(groups[0].tags, army);
        assert_eq!(route_for(&candidates, 5), Some((14.0, 14.0)));
        assert!((distance(stage, (2.0, 5.0)) - 6.0).abs() < 0.01);
        world
            .allies
            .get_mut(&2)
            .unwrap()
            .orders
            .push(Order::at_point(ATTACK, stage));

        world.allies.get_mut(&5).unwrap().x += 1.0;
        candidates.clear();
        ops.plan(&world, &data, &map, &army, &mut candidates);
        assert_eq!(route_for(&candidates, 2), None);

        let core = world.allies.get_mut(&5).unwrap();
        (core.x, core.y) = stage;
        for _ in 0..2 {
            candidates.clear();
            ops.plan(&world, &data, &map, &army, &mut candidates);
            assert!(distance(route_for(&candidates, 2).unwrap(), stage) > 3.0);
        }
        let replacement = route_for(&candidates, 2).unwrap();
        world.allies.get_mut(&2).unwrap().orders[0].target =
            mothman::world::OrderTarget::from_point_raw(replacement.0, replacement.1);
        candidates.clear();
        ops.plan(&world, &data, &map, &army, &mut candidates);
        assert_eq!(route_for(&candidates, 2), None);
    }

    #[test]
    fn leaves_local_fights_and_nonstrategic_orders_to_their_owners() {
        let (mut world, data, map) = mixed_force();
        let mut ops = Operations::with_cohesion(true);
        let mut candidates = Vec::new();
        let army = [2, 3, 4, 5];
        world.enemies.insert(10, unit(10, 48, 3.0, 5.0));
        ops.plan(&world, &data, &map, &army, &mut candidates);
        assert_eq!(route_for(&candidates, 2), None);

        world.enemies.clear();
        candidates.clear();
        world
            .allies
            .get_mut(&2)
            .unwrap()
            .orders
            .push(Order::point(ATTACK, 13.0, 12.0));
        ops.plan(&world, &data, &map, &army, &mut candidates);
        assert_eq!(route_for(&candidates, 2), None);
    }

    #[test]
    fn ignores_distant_trailing_reinforcements() {
        let (mut world, data, mut map) = mixed_force();
        map.start_locations.clear();
        // A remembered structure keeps this objective fixed as units move.
        let mut ops = Operations::with_cohesion(true);
        ops.structures.insert(
            10,
            Structure {
                position: (14.0, 14.0),
                flying: false,
            },
        );
        let scout = world.allies.get_mut(&2).unwrap();
        (scout.x, scout.y) = (13.0, 14.0);
        for tag in 3..=5 {
            let peer = world.allies.get_mut(&tag).unwrap();
            (peer.x, peer.y) = (0.5, 0.5);
        }
        let mut candidates = Vec::new();
        ops.plan(&world, &data, &map, &[2, 3, 4, 5], &mut candidates);
        assert_eq!(route_for(&candidates, 2), Some((14.0, 14.0)));
    }

    #[test]
    fn v27_anti_trickle_wave_assembly_and_high_supply_reserve_release() {
        let mut data = UnitData::default();
        data.units.insert(
            18,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            45,
            UnitType {
                food_required: 1.0,
                ..Default::default()
            },
        );
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.0,
                air_range: 5.0,
                food_required: 2.0,
                movement_speed: 3.15,
                ..Default::default()
            },
        );
        let mut bytes = vec![
            0x4a, 0xb1, 2, 0x22, 0xae, 2, 0x12, 0xab, 2, 8, 1, 0x12, 4, 8, 48, 16, 48, 0x1a, 0xa0,
            2,
        ];
        bytes.extend(std::iter::repeat_n(0xffu8, 48 * 6));
        let mut map = MapInfo::decode(&bytes).unwrap();
        map.start_locations = vec![(6.0, 6.0), (42.0, 42.0)];
        let mut world = World {
            tick: 7000,
            food_used: 90,
            ..Default::default()
        };
        world.allies.insert(1, unit(1, 18, 6.0, 6.0));
        for w in 100..116 {
            world.allies.insert(w, unit(w, 45, 7.0, 6.0));
        }
        // 4 idle Marines (8 supply < 16 min_wave with 0 forward supply) at home -> held!
        let mut army = Vec::new();
        for tag in 2..=5 {
            world.allies.insert(tag, unit(tag, 48, 8.0, 8.0));
            army.push(tag);
        }
        let mut ops = Operations {
            first_departed: true,
            departed: true,
            ..Default::default()
        };
        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(
            orders.is_empty(),
            "small trickle (8 supply < 16) at tick 7000 should hold at home: {orders:?}"
        );

        // Add 4 more Marines (total 16 supply >= 16 min_wave) -> launches together!
        for tag in 6..=9 {
            world.allies.insert(tag, unit(tag, 48, 12.0, 12.0));
            army.push(tag);
        }
        orders.clear();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(
            orders.iter().any(|c| c.tags.len() >= 8),
            "full 16-supply wave should launch together: {orders:?}"
        );

        // At food_used >= 170, quiet-base watch reserves must release completely.
        ops.reserves.insert(2);
        world.food_used = 175;
        orders.clear();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(
            ops.reserves.is_empty(),
            "reserves should release completely at food_used >= 170"
        );
    }

    #[test]
    fn pro_combat_retreat_hysteresis_routes_to_rally_hub_instead_of_clobbering_with_attack() {
        let mut bytes = vec![
            0x4a, 0xb1, 2, 0x22, 0xae, 2, 0x12, 0xab, 2, 8, 1, 0x12, 4, 8, 48, 16, 48, 0x1a, 0xa0,
            2,
        ];
        bytes.extend(std::iter::repeat_n(0xffu8, 48 * 6));
        let mut map = MapInfo::decode(&bytes).unwrap();
        map.start_locations = vec![(6.0, 6.0), (42.0, 42.0)];

        let mut data = UnitData::default();
        data.units.insert(
            59,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            73,
            UnitType {
                ground_range: 0.1,
                movement_speed: 3.15,
                food_required: 2.0,
                ..Default::default()
            },
        );
        let mut world = World {
            tick: 8000,
            food_used: 80,
            ..Default::default()
        };
        world.allies.insert(1, unit(1, 59, 6.0, 6.0));
        // Retreating Zealot at mid-map (30, 30), idle right after exiting ENGAGEMENT_RADIUS.
        world.allies.insert(2, unit(2, 73, 30.0, 30.0));

        let mut ops = Operations {
            first_departed: true,
            departed: true,
            ..Default::default()
        };
        let dirs = squads::OpsDirectives {
            rally_hub: Some((14.0, 14.0)),
            ..Default::default()
        };
        ops.set_ops_context(dirs, 30.0);
        ops.note_pro_retreat(7990, &[2]);

        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &[2], &mut orders);
        assert!(
            orders.iter().any(|c| c.ability == 16
                && c.tags == vec![2]
                && matches!(c.target, Target::Point { x, y } if (x - 14.0).hypot(y - 14.0) <= 1.0)),
            "retreating Zealot inside hysteresis window must MOVE to rally_hub (14, 14), not ATTACK opp_home: {orders:?}"
        );
        assert!(
            !orders.iter().any(|c| c.ability == ATTACK),
            "Operations must not clobber ProCombat retreat with ATTACK: {orders:?}"
        );
    }

    #[test]
    fn ops_pointer_batch_hold_and_divert_home_govern_post_opening_waves() {
        let mut bytes = vec![
            0x4a, 0xb1, 2, 0x22, 0xae, 2, 0x12, 0xab, 2, 8, 1, 0x12, 4, 8, 48, 16, 48, 0x1a, 0xa0,
            2,
        ];
        bytes.extend(std::iter::repeat_n(0xffu8, 48 * 6));
        let mut map = MapInfo::decode(&bytes).unwrap();
        map.start_locations = vec![(6.0, 6.0), (42.0, 42.0)];

        let mut data = UnitData::default();
        data.units.insert(
            18,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            45,
            UnitType {
                food_required: 1.0,
                ..Default::default()
            },
        );
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.0,
                air_range: 5.0,
                movement_speed: 3.15,
                food_required: 2.0,
                ..Default::default()
            },
        );
        let mut world = World {
            tick: 8200,
            food_used: 90,
            ..Default::default()
        };
        world.allies.insert(1, unit(1, 18, 6.0, 6.0));
        for w in 100..114 {
            world.allies.insert(w, unit(w, 45, 7.0, 6.0));
        }
        // 16 supply of Marines at home (< 20+ BATCH_HOLD threshold vs 40 observed enemy supply).
        let mut army = Vec::new();
        for tag in 2..=9 {
            world.allies.insert(tag, unit(tag, 48, 8.0, 8.0));
            army.push(tag);
        }
        let mut ops = Operations {
            first_departed: true,
            departed: true,
            ..Default::default()
        };
        let mut dirs = squads::OpsDirectives {
            rally_hub: Some((20.0, 12.0)),
            reinforce_mode: mothman::local::ops_pointer::REINFORCE_BATCH_HOLD,
            ..Default::default()
        };
        ops.set_ops_context(dirs, 40.0);

        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(
            !orders.iter().any(|c| c.ability == ATTACK),
            "BATCH_HOLD vs 40 enemy supply must hold 16-supply wave instead of attacking: {orders:?}"
        );
        assert!(
            orders.iter().any(|c| c.ability == 16
                && matches!(c.target, Target::Point { x, y } if (x - 20.0).hypot(y - 12.0) <= 1.0)),
            "held reinforcements must stage smoothly at rally_hub: {orders:?}"
        );

        // Now trigger REINFORCE_DIVERT_HOME with enemy attacking outer expansion (22, 6)
        // while our army is away at (36, 36) -> must recall to defend_anchor!
        world.allies.insert(50, unit(50, 18, 22.0, 6.0));
        world.enemies.insert(200, unit(200, 48, 25.0, 6.0));
        for &tag in &army {
            let u = world.allies.get_mut(&tag).unwrap();
            u.x = 36.0;
            u.y = 36.0;
            u.orders.clear();
        }
        dirs.reinforce_mode = mothman::local::ops_pointer::REINFORCE_DIVERT_HOME;
        dirs.defend_anchor = Some((24.0, 6.0));
        ops.set_ops_context(dirs, 40.0);

        orders.clear();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(
            orders.iter().any(|c| c.ability == ATTACK
                && c.intent == Intent::Reinforce
                && matches!(c.target, Target::Point { x, y } if (x - 24.0).hypot(y - 6.0) <= 2.0)),
            "DIVERT_HOME must recall army to defend_anchor (24, 6), got {orders:?}"
        );
    }

    #[test]
    fn intercept_recalls_aa_defenders_for_cloaked_mineral_line_raider() {
        let mut bytes = vec![
            0x4a, 0xb1, 2, 0x22, 0xae, 2, 0x12, 0xab, 2, 8, 1, 0x12, 4, 8, 48, 16, 48, 0x1a, 0xa0,
            2,
        ];
        bytes.extend(std::iter::repeat_n(0xffu8, 48 * 6));
        let mut map = MapInfo::decode(&bytes).unwrap();
        map.start_locations = vec![(6.0, 6.0), (42.0, 42.0)];

        let mut data = UnitData::default();
        data.units.insert(
            59,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            74,
            UnitType {
                ground_range: 6.0,
                air_range: 6.0,
                movement_speed: 4.13,
                food_required: 2.0,
                ..Default::default()
            },
        );
        let mut world = World {
            tick: 6700,
            ..Default::default()
        };
        let mut nexus = unit(1, 59, 8.0, 8.0);
        nexus.assigned_harvesters = 16;
        world.allies.insert(1, nexus);
        // 3 Stalkers 28t away from home (within 45t recall window).
        for tag in 2..=4 {
            world.allies.insert(tag, unit(tag, 74, 36.0, 8.0));
        }
        // Unrevealed cloaked Banshee in `world.hidden_enemies` over the mineral line.
        let mut banshee = unit(300, 55, 12.0, 8.0);
        banshee.flying = true;
        banshee.cloak = 2;
        world.hidden_enemies.insert(300, banshee);

        let mut ops = Operations {
            first_departed: true,
            departed: true,
            ..Default::default()
        };
        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &[2, 3, 4], &mut orders);
        assert!(
            orders.iter().any(|c| c.intent == Intent::Reinforce
                && c.tags.len() == 3
                && matches!(c.target, Target::Point { x, y } if (x - 12.0).hypot(y - 8.0) <= 2.0)),
            "AA Stalkers within 45t must recall to defend mineral line vs cloaked Banshee: {orders:?}"
        );
    }

    #[test]
    fn w20_wave_staging_ignores_overlord_batches_4rax_marines_and_gates_timing_push() {
        let mut data = UnitData::default();
        for (kind, gr, ar, food, structure) in [
            (48, 5.0, 5.0, 1.0, false),  // Marine
            (106, 0.0, 0.0, 0.0, false), // Overlord
            (82, 0.0, 0.0, 1.0, false),  // Observer
            (84, 0.1, 0.0, 1.0, false),  // Probe
            (495, 0.0, 0.0, 4.0, false), // Oracle
            (18, 0.0, 0.0, 0.0, true),   // CommandCenter
            (59, 0.0, 0.0, 0.0, true),   // Nexus
        ] {
            data.units.insert(
                kind,
                UnitType {
                    ground_range: gr,
                    air_range: ar,
                    food_required: food,
                    structure,
                    movement_speed: if structure { 0.0 } else { 3.15 },
                    ..Default::default()
                },
            );
        }
        // 1. Overlord / Observer / Probe / Hallucination must NOT interrupt wave staging;
        //    real combat units (Marine) and Oracle MUST interrupt staging.
        assert!(!is_staging_interrupt_threat(
            &unit(1, 106, 12.0, 12.0),
            &data
        ));
        assert!(!is_staging_interrupt_threat(
            &unit(2, 82, 12.0, 12.0),
            &data
        ));
        assert!(!is_staging_interrupt_threat(
            &unit(3, 84, 12.0, 12.0),
            &data
        ));
        let mut hall = unit(4, 48, 12.0, 12.0);
        hall.hallucination = true;
        assert!(!is_staging_interrupt_threat(&hall, &data));
        assert!(is_staging_interrupt_threat(&unit(5, 48, 12.0, 12.0), &data));
        assert!(is_staging_interrupt_threat(
            &unit(6, 495, 12.0, 12.0),
            &data
        ));

        // 2. 4-Rax Cheese Terran batches >= 10 Marines even during 3:00-5:00 (< 6720L)
        //    and ignores a lone enemy Overlord hovering near home.
        let mut bytes = vec![
            0x4a, 0xb1, 2, 0x22, 0xae, 2, 0x12, 0xab, 2, 8, 1, 0x12, 4, 8, 48, 16, 48, 0x1a, 0xa0,
            2,
        ];
        bytes.extend(std::iter::repeat_n(0xffu8, 48 * 6));
        let mut map = MapInfo::decode(&bytes).unwrap();
        map.start_locations = vec![(8.0, 8.0), (42.0, 42.0)];
        let mut world = World {
            tick: 4_800,
            food_used: 36,
            ..Default::default()
        };
        world.allies.insert(1, unit(1, 18, 8.0, 8.0));
        for tag in 10..16 {
            world.allies.insert(tag, unit(tag, 48, 10.0, 10.0));
        }
        // Lone enemy Overlord hovering 16t from home (inside 2 * HOME_RADIUS = 24t, outside
        // Marine local-combat range) + enemy Nexus across the map.
        let mut ovi = unit(200, 106, 24.0, 10.0);
        ovi.flying = true;
        world.enemies.insert(200, ovi);
        world.enemies.insert(201, unit(201, 59, 42.0, 42.0));
        let mut ops = Operations {
            first_departed: true,
            departed: true,
            terran_rush_batch: true,
            ..Default::default()
        };
        let tags6: Vec<u64> = (10..16).collect();
        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &tags6, &mut orders);
        assert!(
            !orders.iter().any(|c| c.ability == ATTACK),
            "6 Marines under 4-Rax terran_rush_batch must hold instead of trickling across map: {orders:?}"
        );
        for tag in 16..20 {
            world.allies.insert(tag, unit(tag, 48, 10.5, 10.0));
        }
        let tags10: Vec<u64> = (10..20).collect();
        orders.clear();
        ops.plan(&world, &data, &map, &tags10, &mut orders);
        assert!(
            orders
                .iter()
                .any(|c| c.ability == ATTACK && c.tags.len() == 10),
            "10 Marines under 4-Rax terran_rush_batch must launch together as one wave: {orders:?}"
        );

        // 3. --timing-attack holds initial departure below 32 supply until Stim/Blink/RoachSpeed ready.
        let mut timing_ops = Operations {
            timing_attack: true,
            timing_upgrade_ready: false,
            ..Default::default()
        };
        world.tick = 6_900;
        orders.clear();
        timing_ops.plan(&world, &data, &map, &tags10, &mut orders);
        assert!(
            !timing_ops.first_departed,
            "10 supply without Stim/Blink/RoachSpeed must not depart early under --timing-attack"
        );
        timing_ops.timing_upgrade_ready = true;
        orders.clear();
        timing_ops.plan(&world, &data, &map, &tags10, &mut orders);
        assert!(
            timing_ops.first_departed,
            "completing Stim/Blink/RoachSpeed must release the --timing-attack main push"
        );
    }

    #[test]
    fn w24_pro_retreat_hysteresis_aborts_when_slow_roach_chased_by_faster_stalker() {
        let mut bytes = vec![
            0x4a, 0xb1, 2, 0x22, 0xae, 2, 0x12, 0xab, 2, 8, 1, 0x12, 4, 8, 48, 16, 48, 0x1a, 0xa0,
            2,
        ];
        bytes.extend(std::iter::repeat_n(0xffu8, 48 * 6));
        let mut map = MapInfo::decode(&bytes).unwrap();
        map.start_locations = vec![(6.0, 6.0), (42.0, 42.0)];

        let mut data = UnitData::default();
        data.units.insert(
            86,
            UnitType {
                race: 2,
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            110,
            UnitType {
                race: 2,
                ground_range: 4.0,
                movement_speed: 3.15,
                food_required: 2.0,
                ..Default::default()
            },
        );
        data.units.insert(
            74,
            UnitType {
                race: 3,
                ground_range: 6.0,
                air_range: 6.0,
                movement_speed: 4.13,
                food_required: 2.0,
                ..Default::default()
            },
        );

        let mut world = World {
            tick: 8_500,
            food_used: 80,
            ..Default::default()
        };
        world.allies.insert(1, unit(1, 86, 6.0, 6.0));
        let mut roach = unit(2, 110, 30.0, 30.0);
        roach.radius = 0.5;
        world.allies.insert(2, roach);
        let mut stalker = unit(100, 74, 37.0, 30.0);
        stalker.radius = 0.625;
        world.enemies.insert(100, stalker);

        let mut ops = Operations {
            first_departed: true,
            departed: true,
            ..Default::default()
        };
        ops.set_ops_context(
            squads::OpsDirectives {
                rally_hub: Some((14.0, 14.0)),
                ..Default::default()
            },
            30.0,
        );
        ops.note_pro_retreat(8_490, &[2]);

        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &[2], &mut orders);
        assert!(
            !ops.disengage_until.contains_key(&2),
            "slow off-creep Roach chased by faster Stalker must expire disengage_until immediately"
        );
        assert!(
            !orders
                .iter()
                .any(|c| c.ability == 16 && c.tags.contains(&2)),
            "Operations must not issue a full-map MOVE to rally_hub while faster Stalker chases Roach: {orders:?}"
        );
    }

    #[test]
    fn w24_option_b_clean_handoff_at_410_unlocks_divert_home_and_rally_hub_while_anti_handoff_stays_gated()
     {
        let mut bytes = vec![
            0x4a, 0xb1, 2, 0x22, 0xae, 2, 0x12, 0xab, 2, 8, 1, 0x12, 4, 8, 48, 16, 48, 0x1a, 0xa0,
            2,
        ];
        bytes.extend(std::iter::repeat_n(0xffu8, 48 * 6));
        let mut map = MapInfo::decode(&bytes).unwrap();
        map.start_locations = vec![(6.0, 6.0), (42.0, 42.0)];

        let mut data = UnitData::default();
        data.units.insert(
            86,
            UnitType {
                race: 2,
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            110,
            UnitType {
                race: 2,
                ground_range: 4.0,
                movement_speed: 3.15,
                food_required: 2.0,
                ..Default::default()
            },
        );
        data.units.insert(
            48,
            UnitType {
                race: 1,
                ground_range: 5.0,
                air_range: 5.0,
                movement_speed: 3.15,
                food_required: 1.0,
                ..Default::default()
            },
        );

        let mut world = World {
            tick: 5_600, // 4:10 (< 6720L)
            food_used: 60,
            ..Default::default()
        };
        world.allies.insert(1, unit(1, 86, 6.0, 6.0));
        // Outbound Roach at mid-map (30, 30) while enemy Marines raid home Hatchery at (10, 6).
        world.allies.insert(2, unit(2, 110, 30.0, 30.0));
        world.enemies.insert(100, unit(100, 48, 10.0, 6.0));

        let dirs = squads::OpsDirectives {
            defend_anchor: Some((8.0, 6.0)),
            rally_hub: Some((12.0, 12.0)),
            reinforce_mode: mothman::local::ops_pointer::REINFORCE_DIVERT_HOME,
            ..Default::default()
        };

        // 1. Clean handoff (`post_opening == true`) at L5600 immediately unlocks DIVERT_HOME recall.
        let mut ops_on = Operations {
            first_departed: true,
            departed: true,
            ..Default::default()
        };
        ops_on.set_ops_context_with_handoff(true, dirs, 10.0);
        let mut orders_on = Vec::new();
        ops_on.plan(&world, &data, &map, &[2], &mut orders_on);
        assert!(
            orders_on.iter().any(|c| c.intent == Intent::Reinforce
                && c.tags.contains(&2)
                && matches!(c.target, Target::Point { x, y } if (x - 8.0).hypot(y - 6.0) <= 3.0)),
            "clean handoff at L5600 must immediately unlock DIVERT_HOME recall: {orders_on:?}"
        );

        // 2. When no enemy is attacking home, clean handoff at L5600 also routes retreating units
        //    to `rally_hub` (12, 12) instead of clobbering them with ATTACK opp_home.
        world.enemies.clear();
        ops_on.note_pro_retreat(5_590, &[2]);
        orders_on.clear();
        ops_on.plan(&world, &data, &map, &[2], &mut orders_on);
        assert!(
            orders_on.iter().any(|c| c.ability == 16
                && c.tags == vec![2]
                && matches!(c.target, Target::Point { x, y } if (x - 12.0).hypot(y - 12.0) <= 1.5)),
            "clean handoff at L5600 must route retreating unit to rally_hub: {orders_on:?}"
        );

        // 3. Pre-handoff / anti_handoff / pressure / Cheese (`post_opening == false`) at L5600
        //    must NOT trigger DIVERT_HOME recall or rally_hub hysteresis before 6720L.
        world.enemies.insert(100, unit(100, 48, 10.0, 6.0));
        let mut ops_off = Operations {
            first_departed: true,
            departed: true,
            ..Default::default()
        };
        ops_off.set_ops_context_with_handoff(false, dirs, 10.0);
        let mut orders_off = Vec::new();
        ops_off.plan(&world, &data, &map, &[2], &mut orders_off);
        assert!(
            !orders_off.iter().any(|c| c.intent == Intent::Reinforce
                && matches!(c.target, Target::Point { x, y } if (x - 8.0).hypot(y - 6.0) <= 3.0)),
            "anti_handoff/pressure/Cheese (post_opening=false) at L5600 must not fire DIVERT_HOME: {orders_off:?}"
        );
    }

    #[test]
    fn w30_early_pressure_release_holds_defenders_during_brief_fog_dip() {
        let mut bytes = vec![
            0x4a, 0xb1, 2, 0x22, 0xae, 2, 0x12, 0xab, 2, 8, 1, 0x12, 4, 8, 48, 16, 48, 0x1a, 0xa0,
            2,
        ];
        bytes.extend(std::iter::repeat_n(0xffu8, 48 * 6));
        let mut map = MapInfo::decode(&bytes).unwrap();
        map.start_locations = vec![(6.0, 6.0), (42.0, 42.0)];

        let mut data = UnitData::default();
        data.units.insert(
            18,
            UnitType {
                race: 1,
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            48,
            UnitType {
                race: 1,
                ground_range: 5.0,
                air_range: 5.0,
                movement_speed: 3.15,
                food_required: 1.0,
                ..Default::default()
            },
        );
        data.units.insert(
            51,
            UnitType {
                race: 1,
                ground_range: 6.0,
                movement_speed: 3.15,
                food_required: 2.0,
                ..Default::default()
            },
        );

        let mut world = World {
            tick: 3_972,
            ..Default::default()
        };
        world.allies.insert(1, unit(1, 18, 6.0, 6.0));
        // 4 Marines + 1 Marauder (6 supply) at home after book_release = "pressure" at tick 3968.
        let mut army = Vec::new();
        for tag in 2..=5 {
            world.allies.insert(tag, unit(tag, 48, 8.0, 8.0));
            army.push(tag);
        }
        world.allies.insert(6, unit(6, 51, 9.0, 8.0));
        army.push(6);

        // 1. With early_pressure_release = Some(3968) and proxy Marauder momentarily in fog,
        //    Operations must NOT march defenders cross-map to (42, 42).
        let mut ops = Operations {
            first_departed: true,
            departed: true,
            ..Default::default()
        };
        ops.set_early_pressure_release(Some(3_968));
        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(
            !orders.iter().any(|c| matches!(
                c.target,
                Target::Point { x, y } if (x - 42.0).hypot(y - 42.0) < 5.0
            )),
            "early pressure hold must suppress cross-map march during brief fog dip: {orders:?}"
        );

        // 2. When a proxy attacker reappears near home, the hold timer refreshes and local
        //    defense still engages immediately.
        world.tick = 4_200;
        world.enemies.insert(100, unit(100, 51, 14.0, 14.0));
        orders.clear();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(
            ops.recent_home_pressure_until >= 4_200 + HOME_PRESSURE_HOLD_LOOPS,
            "reappearing proxy attacker near home must refresh hold timer"
        );
        assert!(
            orders.iter().any(|c| matches!(
                c.target,
                Target::Point { x, y } if (x - 14.0).hypot(y - 14.0) < 5.0
            )),
            "local defense must still engage visible threat near home: {orders:?}"
        );

        // 3. Once the hold expires (> 336L with zero enemies near home), cross-map attack resumes.
        world.enemies.clear();
        world.tick = 4_200 + HOME_PRESSURE_HOLD_LOOPS + 1;
        orders.clear();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(
            orders.iter().any(|c| matches!(
                c.target,
                Target::Point { x, y } if (x - 42.0).hypot(y - 42.0) < 5.0
            )),
            "after 336L clear window, army must resume normal attack: {orders:?}"
        );

        // 4. Without early_pressure_release (normal non-pressure games), strict no-op.
        world.tick = 3_972;
        let mut ops_none = Operations {
            first_departed: true,
            departed: true,
            ..Default::default()
        };
        orders.clear();
        ops_none.plan(&world, &data, &map, &army, &mut orders);
        assert!(
            orders.iter().any(|c| matches!(
                c.target,
                Target::Point { x, y } if (x - 42.0).hypot(y - 42.0) < 5.0
            )),
            "without early_pressure_release, Operations must be a strict no-op: {orders:?}"
        );
    }

    #[test]
    fn w30_detected_creep_tumors_never_freeze_main_army_or_hijack_objective() {
        let mut bytes = vec![
            0x4a, 0xb1, 2, 0x22, 0xae, 2, 0x12, 0xab, 2, 8, 1, 0x12, 4, 8, 48, 16, 48, 0x1a, 0xa0,
            2,
        ];
        bytes.extend(std::iter::repeat_n(0xffu8, 48 * 6));
        let mut map = MapInfo::decode(&bytes).unwrap();
        map.start_locations = vec![(6.0, 6.0), (42.0, 42.0)];

        let mut data = UnitData::default();
        data.units.insert(
            86,
            UnitType {
                race: 2,
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            137,
            UnitType {
                race: 2,
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            110,
            UnitType {
                race: 2,
                ground_range: 4.0,
                movement_speed: 3.15,
                food_required: 2.0,
                ..Default::default()
            },
        );

        let mut world = World {
            tick: 22_000,
            food_used: 199,
            ..Default::default()
        };
        world.allies.insert(1, unit(1, 86, 6.0, 6.0));
        // Main Roach army standing at (20, 20) surrounded by detected CreepTumorBurrowed (137).
        let mut army = Vec::new();
        for tag in 10..20 {
            world.allies.insert(tag, unit(tag, 110, 20.0, 20.0));
            army.push(tag);
        }
        let mut tumor = unit(200, 137, 21.0, 20.0);
        tumor.cloak = 2; // Detected by Overseer
        world.enemies.insert(200, tumor);

        // 1. Even with zero remembered enemy structures, Operations must NOT lock onto the
        //    CreepTumorBurrowed at (21, 20) or freeze the Roaches via in_local_combat; it must
        //    sweep onward toward the enemy start / scout_target (42, 42).
        let mut ops = Operations {
            first_departed: true,
            departed: true,
            ..Default::default()
        };
        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(
            orders.iter().any(|c| c.ability == ATTACK
                && c.tags.len() == 10
                && matches!(c.target, Target::Point { x, y } if (x - 42.0).hypot(y - 42.0) < 5.0)),
            "detected CreepTumorBurrowed must not freeze main army or hijack objective: {orders:?}"
        );

        // 2. When a real enemy Hatchery exists at (38, 30), main army marches straight to it
        //    despite standing directly on top of detected CreepTumorBurrowed (137).
        world.enemies.insert(201, unit(201, 86, 38.0, 30.0));
        orders.clear();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(
            orders.iter().any(|c| c.ability == ATTACK
                && c.tags.len() == 10
                && matches!(c.target, Target::Point { x, y } if (x - 38.0).hypot(y - 30.0) < 2.0)),
            "main army on CreepTumorBurrowed must march straight to real enemy Hatchery: {orders:?}"
        );
    }

    #[test]
    fn w36_maxed_army_never_deadlocks_on_wait_for_support_and_skips_unarmed_overlord() {
        let mut world = World {
            tick: 18_000,
            food_used: 192,
            ..Default::default()
        };
        let mut data = UnitData::default();
        data.units.insert(
            86,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            105, // Zergling (melee only)
            UnitType {
                ground_range: 0.1,
                food_required: 0.5,
                ..Default::default()
            },
        );
        data.units.insert(
            126, // Queen (air_range > 0, ranged)
            UnitType {
                ground_range: 5.0,
                air_range: 7.0,
                food_required: 2.0,
                ..Default::default()
            },
        );
        data.units.insert(
            106, // Overlord (unarmed flyer)
            UnitType {
                ground_range: 0.0,
                air_range: 0.0,
                food_required: 0.0,
                ..Default::default()
            },
        );
        let mut bytes = vec![
            0x4a, 0xb1, 2, 0x22, 0xae, 2, 0x12, 0xab, 2, 8, 1, 0x12, 4, 8, 48, 16, 48, 0x1a, 0xa0,
            2,
        ];
        bytes.extend(std::iter::repeat_n(0xffu8, 48 * 6));
        let mut map = MapInfo::decode(&bytes).unwrap();
        map.start_locations = vec![(8.0, 8.0), (42.0, 42.0)];
        world.allies.insert(1, unit(1, 86, 8.0, 8.0));
        // Pure-melee army at 192/200 supply with wait_for_support=true and first_departed=false.
        let mut army = Vec::new();
        for tag in 10..26 {
            world.allies.insert(tag, unit(tag, 105, 10.0, 10.0));
            army.push(tag);
        }
        let mut ops = Operations {
            wait_for_support: true,
            first_departed: false,
            departed: false,
            ..Default::default()
        };
        let mut orders = Vec::new();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(
            ops.first_departed && ops.departed,
            "near-maxed army (>= 185 supply) must never stay frozen on wait_for_support"
        );
        assert!(
            orders.iter().any(|c| c.ability == ATTACK),
            "departed near-maxed army must issue an attack route"
        );

        // With 1 Queen in force plus ground army and ONLY an unarmed enemy Overlord at (16, 16)
        // (zero structures left), Operations must skip the Overlord and sweep toward (42, 42).
        world.allies.insert(30, unit(30, 126, 9.0, 9.0));
        army.push(30);
        let mut ovie = unit(200, 106, 16.0, 16.0);
        ovie.flying = true;
        world.enemies.insert(200, ovie);
        orders.clear();
        ops.plan(&world, &data, &map, &army, &mut orders);
        assert!(
            orders.iter().any(|c| c.ability == ATTACK
                && matches!(c.target, Target::Point { x, y } if (x - 42.0).hypot(y - 42.0) < 5.0)),
            "unarmed Overlord must not hijack sweep away from unscouted enemy start: {orders:?}"
        );
    }
}
