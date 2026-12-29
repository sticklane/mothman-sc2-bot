//! Observation-driven initiatives for a group already assigned to home defense.

pub mod fort;
mod intercept;
pub use intercept::defended_structure;
pub(crate) mod exposure;
mod mineral_escape;
mod mineral_support;
mod recall;
use mineral_escape::escape_patch;
pub use mineral_escape::mineral_line_overrun;
pub use mineral_support::MineralSupport;
pub use recall::recall_miners;
#[cfg(feature = "formation")]
mod formation;
#[cfg(feature = "pro-micro")]
mod pro_micro;
pub mod pro_policy;
mod skirmish;
mod spacing;
mod splash;
#[cfg(feature = "target-rank")]
mod target_rank;
pub use splash::{quarters as splash_quarters, safer_shot};
#[cfg(feature = "screened-assault")]
mod approach;
pub(crate) mod blink;
mod bonus_fire;
mod contact;
pub use contact::{shares_blast, visible as contact_threat};
mod split_fire;
mod stim;
use crate::arbitration::Intent;
use crate::perception::{FramePerception, Units};
use crate::tactics::{already_attacking, recovering};
use crate::world::{MapInfo, Order, Unit, UnitData, UnitType, World};
use std::collections::BTreeSet;
use std::f64::consts::FRAC_PI_8;

use crate::perception::{ORACLE, PULSAR_RANGE, beam_active, ground_range};
const BEAM_ON: u32 = 2375;
const BEAM_OFF: u32 = 2376;
pub(crate) const MOVE: u32 = 16;
const ATTACK: u32 = 23;
const MARINE: u32 = 48;
const LIBERATOR_AG: u32 = 734;
const SHIELD_BATTERY: u32 = 1910;
const NEXUS: u32 = 59;
const STRIDE: f64 = 2.2;
const BEAM: f64 = 6.0;
const THREAT_SCAN: f64 = 6.0 + STRIDE;
const DEFENSE_PERIMETER: f64 = 18.0;
const READY_COOLDOWN: f32 = 5.5;

type Point = (f64, f64);

#[derive(Clone, Debug, PartialEq)]
pub struct Proposal {
    pub tags: Vec<u64>,
    pub order: Order,
    pub intent: Intent,
}

/// A local assignment, renewed by the operation controller each frame.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum Directive {
    #[default]
    Hold,
    Assault,
    Detachment,
    Yield,
    BreakChase,
    Reinforce,
    SplitFire,
    RangedVolley,
    BlinkAssault,
    InterceptBanelings,
    BonusFire,
    IdleAttackMove,
    CoveredWithdrawal,
    ExposedVolley {
        withdraw: bool,
    },
    SkipDuplicates,
    FocusFire,
    SteadyFire,
    CoordinatedFire,
    Intercept,
    PursueWorker,
    MaintainAttack,
    ReachBattery,
    ProImitation,
    ProHybrid,
}

pub fn activate_beam(active: bool, funded: bool, reachable: bool, committed: bool) -> bool {
    !active && funded && reachable && !committed
}

// Check potential range before activating. Only an observed beam can fire.
fn oracle_needs_toggle(unit: &Unit, enemies: &[&Unit], proposals: &mut Vec<Proposal>) -> bool {
    let active = beam_active(unit);
    let committed = !matches!(
        unit.orders.as_slice(),
        [] | [Order {
            ability: 19 | ATTACK | 3674,
            ..
        }]
    );
    let ground = |e: &&Unit| !e.flying && e.health > 0. && targetable(e);
    let reach = |e: &Unit| f64::from(PULSAR_RANGE + unit.radius + e.radius);
    let reachable = enemies
        .iter()
        .filter(|e| ground(e))
        .any(|e| distance_sq(xy(unit), xy(e)) <= reach(e).powi(2));
    let ability = if activate_beam(active, unit.energy >= 25., reachable, committed) {
        BEAM_ON
    } else if active
        && !committed
        && !enemies
            .iter()
            .filter(|e| ground(e))
            .any(|e| distance_sq(xy(unit), xy(e)) <= (reach(e) + STRIDE).powi(2))
    {
        BEAM_OFF
    } else {
        return !active || committed;
    };
    proposals.push(Proposal {
        tags: vec![unit.tag],
        order: Order {
            ability,
            target: 0,
            point: None,
        },
        intent: Intent::Routine,
    });
    true
}

pub fn plan(world: &World, data: &UnitData, map: &MapInfo, tags: &[u64]) -> Vec<Proposal> {
    plan_frame(
        &FramePerception::new(world),
        data,
        map,
        tags,
        Directive::Hold,
    )
}

pub fn plan_frame(
    frame: &FramePerception<'_>,
    data: &UnitData,
    map: &MapInfo,
    tags: &[u64],
    directive: Directive,
) -> Vec<Proposal> {
    plan_orders(frame, None, None, data, map, tags, directive)
}

/// Per-game tactical history shared by the scheduler and drill adapter.
#[derive(Default)]
pub struct Memory {
    #[cfg(feature = "pro-micro")]
    pub(crate) micro: pro_micro::History,
    pub(crate) pro_policy: pro_policy::ProPolicyState,
    pub(crate) blink: blink::Casts,
    contacts: contact::Motion,
    #[cfg(feature = "formation")]
    movement: formation::Motion,
}

impl Memory {
    pub fn configure_pro_policy(
        &mut self,
        config: pro_policy::ProPolicyConfig,
    ) -> Result<(), String> {
        self.pro_policy.configure(config)
    }

    pub fn has_pro_worker_policy(&self) -> bool {
        self.pro_policy.has_worker_policy()
    }

    pub fn pro_weights_sha256(&self) -> Option<&str> {
        self.pro_policy.weights_sha256()
    }

    pub fn plan_pro_workers(&self, world: &World, data: &UnitData, map: &MapInfo) -> Vec<Proposal> {
        let hazards = hazards(world);
        self.pro_policy.plan_workers(world, data, map, &hazards)
    }

    pub fn plan_pro_worker_rush_and_repair(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        claimed: &std::collections::BTreeSet<u64>,
    ) -> Vec<Proposal> {
        let hazards = hazards(world);
        self.pro_policy
            .plan_worker_rush_and_repair(world, data, map, &hazards, claimed)
    }

    pub fn observe(&mut self, world: &World, track_contacts: bool) {
        self.blink.expire(world.tick);
        #[cfg(feature = "pro-micro")]
        self.micro.expire(world.tick);
        self.pro_policy.observe(world);
        #[cfg(feature = "formation")]
        self.movement.observe(world);
        if track_contacts {
            self.contacts.observe(world);
        } else {
            self.contacts = Default::default();
        }
    }

    pub fn plan(
        &self,
        frame: &FramePerception<'_>,
        data: &UnitData,
        map: &MapInfo,
        tags: &[u64],
        directive: Directive,
    ) -> Vec<Proposal> {
        plan_orders(frame, None, Some(self), data, map, tags, directive)
    }
}

pub(crate) fn plan_orders(
    frame: &FramePerception<'_>,
    queued: Option<&std::collections::HashSet<u64>>,
    memory: Option<&Memory>,
    data: &UnitData,
    map: &MapInfo,
    tags: &[u64],
    directive: Directive,
) -> Vec<Proposal> {
    if matches!(directive, Directive::ProImitation | Directive::ProHybrid) {
        let hazards = hazards(frame.world);
        return memory.map_or_else(Vec::new, |m| {
            m.pro_policy.plan_front(
                frame,
                data,
                map,
                tags,
                &hazards,
                directive == Directive::ProHybrid,
            )
        });
    }
    // A stateless observation cannot establish Blink availability.
    #[cfg(feature = "formation")]
    let formation = memory.filter(|_| directive == Directive::Hold);
    // Opt in before specialized directives are lowered to Hold. Their
    // target and spacing decisions must remain authoritative.
    #[cfg(feature = "pro-micro")]
    let routine = memory.filter(|_| matches!(directive, Directive::Hold | Directive::Assault));
    // A failed search for an offensive volley still leaves defensive Blink.
    let rescue = memory
        .filter(|_| matches!(directive, Directive::Hold | Directive::BlinkAssault))
        .map(|m| &m.blink);
    let dive = memory
        .filter(|_| directive == Directive::BlinkAssault)
        .map(|m| &m.blink);
    let contact = memory
        .filter(|_| directive == Directive::InterceptBanelings)
        .map(|m| &m.contacts);
    let mut intercepts = std::collections::BTreeMap::<u64, Vec<u64>>::new();
    // This drill varies recipients only. Retain the normal Hold targeting,
    // movement and threat decisions before filtering individual orders.
    let skip_duplicates = directive == Directive::SkipDuplicates;
    let cap_ranged = directive == Directive::RangedVolley;
    let bonus_fire = directive == Directive::BonusFire;
    let idle_attack_move = directive == Directive::IdleAttackMove;
    let exposed_volley = matches!(directive, Directive::ExposedVolley { .. });
    let withdraw = matches!(
        directive,
        Directive::CoveredWithdrawal | Directive::ExposedVolley { withdraw: true }
    );
    let directive = if matches!(
        directive,
        Directive::BlinkAssault | Directive::InterceptBanelings
    ) || skip_duplicates
        || cap_ranged
        || bonus_fire
        || idle_attack_move
        || withdraw
        || exposed_volley
    {
        Directive::Hold
    } else {
        directive
    };
    let world = frame.world;
    let mut proposals = Vec::new();
    let mut stimulants = Vec::new();
    let mut shooters = Vec::new();
    let mut reloaders = Vec::new();
    let mut support = std::collections::BTreeMap::<u64, u32>::new();
    let hazards = hazards(world);
    // Gather local contacts for every member, including separated wings.
    // Keep at least the existing 28-tile tactical scan or full weapon reach.
    let mut contacts = std::collections::BTreeMap::new();
    for guard in tags.iter().filter_map(|tag| world.allies.get(tag)) {
        let Some(kind) = data.units.get(&guard.kind) else {
            continue;
        };
        let reach = kind.ground_range.max(kind.air_range) + guard.radius + frame.max_enemy_radius;
        for enemy in frame.query_radius(Units::Enemies, guard.x, guard.y, reach.max(28.0)) {
            if enemy.tag != 0
                && !enemy.hallucination
                && enemy.cloak != 1
                && crate::perception::enemy_visible(world, enemy)
            {
                contacts.insert(enemy.tag, enemy);
            }
        }
    }
    let enemies: Vec<_> = contacts.into_values().collect();

    let mut remaining: BTreeSet<_> = tags.iter().copied().collect();
    if let Some(cast) = dive.and_then(|b| b.approach(frame, data, map, tags, &enemies, &hazards)) {
        for tag in &cast.tags {
            remaining.remove(tag);
        }
        proposals.push(cast);
    } else if let Some(blink) = rescue
        && world.upgrades.contains(&blink::BLINK_TECH)
    {
        let available: Vec<_> = tags
            .iter()
            .filter_map(|t| world.allies.get(t))
            .filter(|u| queued.map_or(u.orders.len() <= 1, |q| !q.contains(&u.tag)))
            .collect();
        if let Some(cast) = blink.rescue(frame, data, map, &available, &enemies, &hazards) {
            remaining.remove(&cast.tags[0]);
            proposals.push(cast);
        }
    }
    #[cfg(feature = "screened-assault")]
    if directive == Directive::Hold {
        intercept::Contact {
            world,
            data,
            map,
            enemies: &enemies,
            hazards: &hazards,
            group: tags,
        }
        .close_on_guns(queued, &mut remaining, &mut intercepts);
    }
    #[cfg(feature = "formation")]
    let mut line = Vec::new();
    for tag in remaining {
        let Some(unit) = world.allies.get(&tag) else {
            continue;
        };
        let Some(kind) = data.units.get(&unit.kind) else {
            continue;
        };
        if unit.health <= 0.0 || unit.hallucination || kind.structure || unit.lifted() {
            continue;
        }
        // A deployed Liberator fires inside its assigned Defender Zone.
        // Its catalog range cannot authorize a target relative to the aircraft.
        if unit.kind == LIBERATOR_AG {
            continue;
        }
        if unit.kind == ORACLE && oracle_needs_toggle(unit, &enemies, &mut proposals) {
            continue;
        }
        // Count the observed group once, including members between shots.
        // Unrelated squads and units walking into range cannot back this attack.
        if directive == Directive::CoordinatedFire
            && (unit.flying || !overlapping(unit, &hazards))
            && let Some(order) = unit.orders.first()
            && matches!(order.ability, ATTACK | 3674)
            && let Some(target) = world.enemies.get(&order.target)
            && in_reach(unit, kind, target)
        {
            *support.entry(order.target).or_default() += 1;
        }
        // A hazard interrupts a reload. Do not issue a shot while a ground
        // defender is in an observed impact zone, even if its route is sealed.
        if !unit.flying && overlapping(unit, &hazards) {
            if kind.movement_speed > 0.0
                && let Some(point) = escape(world, data, map, unit, &hazards)
            {
                proposals.push(move_proposal(vec![tag], point));
            }
        } else if directive == Directive::ReachBattery && crossing_to_cover(world, data, unit) {
            continue;
        } else if directive == Directive::MaintainAttack {
            // The operation verified the active attack. Hazard movement
            // above still takes precedence, including during a reload.
            continue;
        } else if directive == Directive::Hold
            && unit.orders.len() > 1
            && queued.is_some_and(|q| q.contains(&tag))
        {
            // Keep a confirmed follow-up through both reload and re-aim.
            continue;
        } else if directive == Directive::Hold
            && !unit.flying
            && unit.cooldown > 0.
            && unit.cooldown <= READY_COOLDOWN
            && matches!(unit.orders.as_slice(), [o] if o.ability == MOVE
                && o.point.is_some_and(|(x,y)| distance_sq(xy(unit), (x.into(), y.into())) <= (2. * STRIDE).powi(2)))
        {
            // Do not cut a retreat short to pre-aim a weapon that cannot fire yet.
            continue;
        } else if let Some(target) =
            contact.and_then(|m| m.target(unit, kind, &enemies, data, map, &hazards))
        {
            if let Some(order) = contact::reload_step(unit, kind, target, map, &hazards) {
                proposals.push(order);
            } else if !already_attacking(world, &[tag], target.tag) {
                intercepts.entry(target.tag).or_default().push(tag);
            }
        } else if unit.cooldown <= READY_COOLDOWN {
            shooters.push((unit, kind));
        } else if world.upgrades.contains(&crate::world::Upgrade::STIM)
            && !queued.is_some_and(|q| q.contains(&tag))
            && stim::worthwhile(unit, kind, &enemies, data)
        {
            stimulants.push(tag);
        } else if matches!(unit.kind, 74 | 83 | 311)
            && !recovering(world, data, map, unit)
            && enemies.iter().any(|enemy| {
                distance_sq(xy(unit), xy(enemy)) <= 28.0_f64.powi(2)
                    && data.units.get(&enemy.kind).is_some_and(|enemy_kind| {
                        !enemy_kind.structure
                            && enemy_kind.ground_range > kind.ground_range.max(kind.air_range)
                    })
            })
        {
            reloaders.push(unit);
        } else if directive == Directive::Hold
            && spacing::available(unit, queued.is_none_or(|tags| tags.contains(&unit.tag)))
        {
            let order = spacing::kite(frame, data, map, unit, &enemies, &hazards);
            #[cfg(feature = "formation")]
            if formation.is_some() {
                line.push((unit, order));
                continue;
            }
            #[cfg(feature = "pro-micro")]
            let order = order.or_else(|| {
                routine
                    .filter(|_| !queued.is_some_and(|q| q.contains(&tag)))?
                    .micro
                    .step_between_shots(frame, data, map, unit, &hazards)
            });
            proposals.extend(order);
        }
    }

    #[cfg(feature = "formation")]
    if let Some(m) = formation {
        proposals.extend(
            formation::Line {
                frame,
                data,
                map,
                enemies: &enemies,
                hazards: &hazards,
                motion: &m.movement,
            }
            .plan(line),
        );
    }

    for (target, tags) in intercepts {
        proposals.push(Proposal {
            tags,
            order: Order {
                ability: ATTACK,
                target,
                point: None,
            },
            intent: Intent::Routine,
        });
    }
    if !stimulants.is_empty() {
        proposals.push(Proposal {
            tags: stimulants,
            order: Order {
                ability: stim::ACTIVATE,
                ..Default::default()
            },
            intent: Intent::Routine,
        });
    }
    if matches!(directive, Directive::Assault | Directive::Hold) {
        // Do not keep hitting an unarmed structure while a nearby defender
        // has a free volley. Leave ready shots to the usual focus assignment.
        let home = (directive == Directive::Hold).then_some(frame);
        let mut close = std::collections::BTreeMap::<u64, Vec<u64>>::new();
        shooters.retain(|&(unit, kind)| {
            let Some(target) = counterattack(data, map, unit, kind, &enemies, &hazards, home)
            else {
                return true;
            };
            if !already_attacking(world, &[unit.tag], target) {
                close.entry(target).or_default().push(unit.tag);
            }
            false
        });
        for (target, tags) in close {
            proposals.push(Proposal {
                tags,
                order: Order {
                    ability: ATTACK,
                    target,
                    point: None,
                },
                intent: Intent::Routine,
            });
        }
    }
    if directive == Directive::Detachment {
        proposals.extend(detach(world, data, map, &enemies, &hazards, &mut shooters));
    }
    // Splash safety takes precedence over the direct-hit estimate.
    let siege = shooters.iter().any(|(unit, _)| unit.kind == 32);
    let split_fire = directive == Directive::SplitFire && !siege;
    let collateral = (directive != Directive::FocusFire && siege)
        .then(|| splash::Exposure::new(frame, &enemies));
    let mut impacts = Vec::new();
    let marine_range = shooters
        .iter()
        .find(|(unit, _)| unit.kind == MARINE)
        .map_or(0., |(_, kind)| kind.ground_range);
    let mut blasts = BlastPriority::default();
    for enemy in &enemies {
        let Some(contact) = splash::projected_contact(frame, data, enemy, marine_range) else {
            continue;
        };
        if !contact.imminent {
            blasts.marine_only.insert(enemy.tag);
            continue;
        }
        blasts.imminent.insert(enemy.tag);
        if (withdraw || exposed_volley) && !siege {
            impacts.push(contact.impact);
        }
    }
    let preferred = if let Some(casts) = dive {
        casts.targets(&shooters, &enemies)
    } else if bonus_fire && !siege {
        bonus_fire::assignments(data, &shooters, &enemies)
    } else {
        Default::default()
    };
    let group_tags = tags;
    let mut assigned_targets = BTreeSet::new();
    while let Some(VolleyTarget {
        enemy,
        mut ready,
        shared,
        ..
    }) = focus(
        data,
        enemies
            .iter()
            .copied()
            .filter(|enemy| !assigned_targets.contains(&enemy.tag)),
        &shooters,
        &blasts,
        &preferred,
        |target| directive == Directive::Hold && defer_hall_focus(world, data, target, &enemies),
    ) {
        // Assign shots against shared threats first. Recompute the next
        // volley if some of the remaining shooters can withdraw together.
        if withdraw && !impacts.is_empty() && !shared {
            impacts.extend_from_slice(&hazards);
            let moved = splash::withdraw(world, data, map, &impacts, &mut shooters, &mut proposals);
            impacts.clear();
            if moved {
                continue;
            }
        }
        let available = ready.len();
        // The ranged trial keeps Hold movement and existing melee assignments.
        let ranged = cap_ranged
            && ready
                .iter()
                .all(|u| weapon_range(&data.units[&u.kind], enemy) > 1.);
        if split_fire || (!siege && (ranged || shared)) {
            let exposure: &[Hazard] = if exposed_volley { &impacts } else { &[] };
            split_fire::limit_volley(data, enemy, &mut ready, exposure, |unit| {
                enemies.iter().any(|other| {
                    other.tag != enemy.tag
                        && !assigned_targets.contains(&other.tag)
                        && targetable(other)
                        && in_reach(unit, &data.units[&unit.kind], other)
                })
            });
            if ready.len() < available {
                assigned_targets.insert(enemy.tag);
            } else {
                // No surplus. Restore the normal stable group selection.
                ready.sort_unstable_by_key(|u| u.tag);
            }
        }
        let mut tags: Vec<_> = ready.iter().map(|unit| unit.tag).collect();
        if matches!(directive, Directive::Intercept | Directive::PursueWorker)
            && data
                .units
                .get(&enemy.kind)
                .is_some_and(|k| k.structure && k.ground_range == 0. && k.air_range == 0.)
        {
            intercept::Contact {
                world,
                data,
                map,
                enemies: &enemies,
                hazards: &hazards,
                group: group_tags,
            }
            .redirect(
                enemy,
                &mut tags,
                &mut proposals,
                directive == Directive::PursueWorker,
            );
        }
        if let Some(exposure) = &collateral {
            exposure.redirect(frame, data, &enemies, enemy, &mut tags, &mut proposals);
        }
        if matches!(
            directive,
            Directive::SteadyFire | Directive::CoordinatedFire
        ) {
            tags.retain(|tag| {
                let unit = &world.allies[tag];
                if !keep_aim(world, data, unit, enemy) {
                    return true;
                }
                if directive == Directive::SteadyFire {
                    return false;
                }
                // The current shooter is counted in its old target's support.
                let prior = unit.orders[0].target;
                let others = support.get(&prior).copied().unwrap_or(0).saturating_sub(1);
                let peers = support.get(&enemy.tag).copied().unwrap_or(0);
                !better_supported(others, peers)
            });
        }
        // Preserve queued work on actors already attacking the intended
        // target even when another member needs a new order.
        if skip_duplicates {
            tags.retain(|&tag| !already_attacking(world, &[tag], enemy.tag));
        }
        #[cfg(feature = "pro-micro")]
        if let Some(history) = routine
            && !siege
            && !contact_threat(world, enemy)
            && !enemy.flying
            && !shared
            && data.units.get(&enemy.kind).is_some_and(|k| !k.structure)
            && map.pathable(enemy.x.floor(), enemy.y.floor())
            && split_fire::lethal_prefix(data, enemy, &ready).is_none()
        {
            let mut automatic = Vec::new();
            tags.retain(|tag| {
                let actor = &world.allies[tag];
                if actor.orders.len() > 1
                    || queued.is_some_and(|q| q.contains(tag))
                    || actor
                        .orders
                        .first()
                        .is_some_and(|o| !matches!(o.ability, ATTACK | 3674) || o.target != 0)
                    // Automatic acquisition can only help when the shooter
                    // actually has a choice among reachable targets.
                    || !enemies.iter().any(|other| {
                        other.tag != enemy.tag && targetable(other)
                            && in_reach(actor, &data.units[&actor.kind], other)
                    })
                    || !pro_micro::point_attack_clear(actor, xy(enemy), &hazards)
                    || !history.micro.attack_move(frame, actor)
                {
                    return true;
                }
                if actor.orders.is_empty() {
                    automatic.push(*tag);
                }
                false
            });
            if !automatic.is_empty() {
                proposals.push(Proposal {
                    tags: automatic,
                    order: Order {
                        ability: ATTACK,
                        target: 0,
                        point: Some((enemy.x, enemy.y)),
                    },
                    intent: Intent::ReadyShot,
                });
            }
        }
        // Local drill only. Let idle guards acquire their own targets on
        // the way to contact. Leave ongoing orders and shared hazards alone.
        if idle_attack_move
            && !siege
            && !shared
            && !enemy.flying
            && hazards.is_empty()
            && map.pathable(enemy.x.floor(), enemy.y.floor())
        {
            tags.retain(|tag| world.allies[tag].orders.is_empty());
            if !tags.is_empty() {
                proposals.push(Proposal {
                    tags,
                    order: Order {
                        ability: ATTACK,
                        target: 0,
                        point: Some((enemy.x, enemy.y)),
                    },
                    intent: Intent::ReadyShot,
                });
            }
        } else if !tags.is_empty() && !already_attacking(world, &tags, enemy.tag) {
            proposals.push(Proposal {
                tags,
                order: Order {
                    ability: ATTACK,
                    target: enemy.tag,
                    point: None,
                },
                intent: Intent::ReadyShot,
            });
        }
        shooters.retain(|(unit, _)| !ready.iter().any(|ready| ready.tag == unit.tag));
    }

    if let Some(point) = battery_step(world, data, map, &enemies, &reloaders, &hazards) {
        let mut proposal = move_proposal(reloaders.iter().map(|unit| unit.tag).collect(), point);
        proposal
            .tags
            .retain(|tag| world.allies[tag].orders.first() != Some(&proposal.order));
        if !proposal.tags.is_empty() {
            proposals.push(proposal);
        }
    }
    let divided = !assigned_targets.is_empty();
    let followup_enemies = if divided {
        // Keep in-range shooters on their current orders if every available
        // target in reach has already been assigned a volley.
        shooters.retain(|(unit, kind)| {
            !enemies
                .iter()
                .any(|enemy| targetable(enemy) && in_reach(unit, kind, enemy))
        });
        enemies
            .iter()
            .copied()
            .filter(|enemy| !assigned_targets.contains(&enemy.tag))
            .collect()
    } else {
        Vec::new()
    };
    let attack_enemies = if divided { &followup_enemies } else { &enemies };
    if let Some(volley) = opening_volley(data, map, attack_enemies, &shooters, &hazards) {
        shooters.retain(|(unit, _)| !volley.tags.contains(&unit.tag));
        proposals.push(volley);
    }
    if !shooters.is_empty() {
        let threats = worker_threats(frame, data, attack_enemies);
        for (unit, kind) in shooters {
            if let Some(order) =
                pursue_worker_threat(world, data, map, unit, kind, &threats, &hazards)
            {
                proposals.push(Proposal {
                    tags: vec![unit.tag],
                    order,
                    intent: Intent::Routine,
                });
            }
        }
    }
    if matches!(directive, Directive::Yield | Directive::BreakChase) {
        proposals.extend(
            skirmish::Retreat {
                world,
                data,
                map,
                prior: &proposals,
                break_chase: directive == Directive::BreakChase,
            }
            .fallback(tags, &enemies, &hazards),
        );
    }
    if directive == Directive::Reinforce {
        proposals.extend(skirmish::support(
            frame, data, map, tags, &enemies, &hazards, &proposals,
        ));
    }
    proposals
}

fn detach(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    enemies: &[&Unit],
    hazards: &[Hazard],
    shooters: &mut Vec<(&Unit, &UnitType)>,
) -> Vec<Proposal> {
    use std::collections::BTreeMap;

    let mut candidates = BTreeMap::<u64, Vec<&Unit>>::new();
    let mut committed = BTreeSet::new();
    for &(unit, kind) in shooters.iter() {
        if let Some(target) = counterattack(data, map, unit, kind, enemies, hazards, None) {
            candidates.entry(target).or_default().push(unit);
            if already_attacking(world, &[unit.tag], target) {
                committed.insert(unit.tag);
            }
        }
    }
    if candidates.is_empty() {
        return Vec::new();
    }

    let mut covered = BTreeSet::new();
    for ally in world.allies.values() {
        if ally.health <= 0.0 || ally.hallucination || world.dead_units.contains(&ally.tag) {
            continue;
        }
        let Some(order) = ally.orders.first() else {
            continue;
        };
        if !matches!(order.ability, ATTACK | 3674) || !candidates.contains_key(&order.target) {
            continue;
        }
        let (Some(kind), Some(target)) =
            (data.units.get(&ally.kind), world.enemies.get(&order.target))
        else {
            continue;
        };
        let reach = weapon_range(kind, target);
        let gap = distance_sq(xy(ally), xy(target)).sqrt()
            - f64::from(ally.radius + target.radius + reach);
        if (!ally.flying && overlapping(ally, hazards)) || kind.structure || reach <= 0.0 {
            continue;
        }
        let start = xy(ally);
        let end = step(start, direction(start, xy(target)), gap);
        if in_reach(ally, kind, target)
            || (kind.movement_speed > 0.0
                && gap > 0.0
                && gap <= 2.0 * STRIDE
                && (ally.flying
                    || (map.walkable(start, end) && opens_hazards(start, end, ally, hazards))))
        {
            covered.insert(target.tag);
        }
    }

    let mut proposals = Vec::new();
    for (tag, available) in candidates {
        let target = &world.enemies[&tag];
        if covered.contains(&tag)
            || shooters
                .iter()
                .any(|(unit, kind)| in_reach(unit, kind, target))
        {
            continue;
        }
        let responder = available
            .into_iter()
            .min_by(|a, b| by_distance(xy(target), a, b))
            .expect("a detachment candidate has an attacker");
        committed.insert(responder.tag);
        proposals.push(Proposal {
            tags: vec![responder.tag],
            order: Order {
                ability: ATTACK,
                target: tag,
                point: None,
            },
            intent: Intent::Routine,
        });
    }
    shooters.retain(|(unit, _)| !committed.contains(&unit.tag));
    proposals
}

// A ranged unit can cover a neighbor in a single step. For melee,
// avoid chasing a kiting defender with every healthy front-line unit.
fn ranged_ally_exposed(
    frame: &FramePerception<'_>,
    data: &UnitData,
    enemy: &Unit,
    foe: &UnitType,
) -> bool {
    frame
        .nearest_with(
            Units::Allies,
            enemy.x,
            enemy.y,
            foe.ground_range + enemy.radius + frame.max_ally_radius,
            |ally| {
                !ally.flying
                    && !ally.hallucination
                    && !ally.lifted()
                    && ally.health > 0.
                    && data
                        .units
                        .get(&ally.kind)
                        .is_some_and(|k| !k.structure && k.ground_range > 1.)
                    && in_reach(enemy, foe, ally)
            },
        )
        .is_some()
}

fn counterattack(
    data: &UnitData,
    map: &MapInfo,
    unit: &Unit,
    kind: &UnitType,
    enemies: &[&Unit],
    hazards: &[Hazard],
    home: Option<&FramePerception<'_>>,
) -> Option<u64> {
    if unit.flying
        || kind.movement_speed <= 0.
        || unit.orders.len() > 1
        || unit
            .orders
            .first()
            .is_some_and(|o| !matches!(o.ability, ATTACK | 3674))
    {
        return None;
    }
    let mut building = false;
    for &enemy in enemies {
        if !targetable(enemy) || !in_reach(unit, kind, enemy) {
            continue;
        }
        let foe = data.units.get(&enemy.kind)?;
        if foe.ground_range > 0. || foe.air_range > 0. {
            return None;
        }
        building |= foe.structure;
    }
    if !building {
        return None;
    }
    let radius = crate::perception::LOCAL_WORKER_RADIUS;
    let defense = home.and_then(|frame| {
        frame
            .nearest_with(Units::Allies, unit.x, unit.y, radius as f32, |u| {
                crate::perception::town_hall(u, frame.world)
            })
            .map(|hall| (hall, frame))
    });
    let start = xy(unit);
    enemies
        .iter()
        .copied()
        .filter(|enemy| {
            let Some(foe) = data.units.get(&enemy.kind) else {
                return false;
            };
            let reach = weapon_range(kind, enemy);
            if !targetable(enemy) || foe.structure || reach <= 0. {
                return false;
            }
            // At home both units must be in the same base area. A raider
            // threatening a miner matters even if it cannot hit this defender.
            if let Some((hall, frame)) = defense {
                if crate::perception::worker(enemy)
                    || foe.ground_range <= 0.
                    || distance_sq(xy(hall), xy(enemy)) > radius.powi(2)
                    || !in_reach(enemy, foe, unit)
                        && frame
                            .nearest_with(
                                Units::Workers,
                                enemy.x,
                                enemy.y,
                                foe.ground_range + enemy.radius + frame.max_worker_radius,
                                |w| in_reach(enemy, foe, w),
                            )
                            .is_none()
                {
                    return false;
                }
                return opens_hazards(start, xy(enemy), unit, hazards);
            }
            // Tiny differences in melee reach can flip the choice every
            // step. Require a range advantage beyond a ready unit's closing
            // distance during the normal attack window.
            if foe.ground_range <= reach + kind.movement_speed * READY_COOLDOWN / 22.4 {
                return false;
            }
            let gap = distance_sq(start, xy(enemy)).sqrt()
                - f64::from(unit.radius + enemy.radius + reach);
            let threatened = in_reach(enemy, foe, unit);
            let contest = match home {
                None => threatened,
                Some(frame) if reach > 1. => {
                    threatened || gap <= STRIDE && ranged_ally_exposed(frame, data, enemy, foe)
                }
                // A wounded melee raider already on a building can finish
                // its swing before reconsidering a chase. Keep local
                // worker defense and explicit assault orders independent.
                Some(_) => {
                    threatened
                        && unit.cooldown <= 0.
                        && unit.health + unit.shield < unit.health_max + unit.shield_max
                }
            };
            if !contest {
                return false;
            }
            let end = step(start, direction(start, xy(enemy)), gap);
            gap > 0.
                && gap <= 2. * STRIDE
                && map.walkable(start, end)
                && opens_hazards(start, end, unit, hazards)
        })
        .min_by(|a, b| by_distance(start, a, b))
        .map(|e| e.tag)
}

/// Two idle defenders can agree on a target before either fires. Require
/// direct approaches of at most one stride. A current order stays in force.
fn opening_volley(
    data: &UnitData,
    map: &MapInfo,
    enemies: &[&Unit],
    shooters: &[(&Unit, &UnitType)],
    hazards: &[Hazard],
) -> Option<Proposal> {
    if shooters.len() < 2 {
        return None;
    }
    enemies
        .iter()
        .filter(|enemy| {
            targetable(enemy)
                && data
                    .units
                    .get(&enemy.kind)
                    .is_some_and(|k| !k.structure && k.ground_range > 0.0)
        })
        .filter_map(|enemy| {
            let mut tags = Vec::new();
            let mut travel = 0.0;
            for &(unit, kind) in shooters {
                if unit.flying || !unit.orders.is_empty() || kind.movement_speed <= 0.0 {
                    continue;
                }
                let range = weapon_range(kind, enemy);
                if range <= 0.0 {
                    continue;
                }
                let start = xy(unit);
                let dist = distance_sq(start, xy(enemy)).sqrt();
                let gap = dist - f64::from(range + unit.radius + enemy.radius);
                if !(0.0..=STRIDE).contains(&gap) {
                    continue;
                }
                let end = step(start, direction(start, xy(enemy)), gap);
                if map.walkable(start, end) && opens_hazards(start, end, unit, hazards) {
                    tags.push(unit.tag);
                    travel += gap;
                }
            }
            (tags.len() > 1).then_some((enemy.tag, tags, travel))
        })
        .min_by(|(at, a, ad), (bt, b, bd)| {
            b.len()
                .cmp(&a.len())
                .then_with(|| ad.total_cmp(bd))
                .then_with(|| at.cmp(bt))
        })
        .map(|(target, tags, _)| Proposal {
            tags,
            order: Order {
                ability: ATTACK,
                target,
                point: None,
            },
            intent: Intent::Routine,
        })
}

fn worker_threats<'a>(
    frame: &FramePerception<'_>,
    data: &UnitData,
    enemies: &[&'a Unit],
) -> Vec<(&'a Unit, bool)> {
    enemies
        .iter()
        .filter_map(|&enemy| {
            let kind = data.units.get(&enemy.kind)?;
            if kind.structure || kind.ground_range <= 0.0 || !targetable(enemy) {
                return None;
            }
            let mut exposed = false;
            let mut targeted = false;
            let reach = kind.ground_range + enemy.radius + frame.max_worker_radius;
            for worker in frame.query_radius(Units::Workers, enemy.x, enemy.y, reach) {
                if in_reach(enemy, kind, worker) {
                    exposed = true;
                    targeted |= enemy.orders.first().is_some_and(|order| {
                        matches!(order.ability, 23 | 3674) && order.target == worker.tag
                    });
                }
            }
            exposed.then_some((enemy, targeted))
        })
        .collect()
}

fn pursue_worker_threat(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    unit: &Unit,
    kind: &UnitType,
    threats: &[(&Unit, bool)],
    hazards: &[Hazard],
) -> Option<Order> {
    // A short ground intercept lets combat regain the decision next frame.
    // Never issue a persistent attack on an out-of-range raider.
    if unit.flying || kind.movement_speed <= 0.0 || crate::perception::worker(unit) {
        return None;
    }
    // Preserve queued work, active casts, and point attacks. An in-range
    // shot or emergency escape is decided earlier and can still intervene.
    if unit.orders.len() > 1
        || unit.orders.first().is_some_and(|o| {
            o.ability != MOVE && (!matches!(o.ability, ATTACK | 3674) || o.target == 0)
        })
    {
        return None;
    }
    let start = xy(unit);
    // An active shot just beyond range can close during the ready window.
    // A pursuit Move would cancel it even when the current target is visible.
    if let Some(order) = unit.orders.first()
        && matches!(order.ability, ATTACK | 3674)
        && let Some(current) = world.enemies.get(&order.target)
        && targetable(current)
        && current.cloak != 1
        && !current.hallucination
    {
        let range = weapon_range(kind, current);
        let close = kind.movement_speed * READY_COOLDOWN / 22.4;
        let reach = f64::from(range + unit.radius + current.radius + close);
        if range > 0.0 && distance_sq(start, xy(current)) <= reach.powi(2) {
            return None;
        }
    }
    let (enemy, _) = threats
        .iter()
        .copied()
        .filter(|(enemy, _)| {
            weapon_range(kind, enemy) > 0.0
                && distance_sq(start, xy(enemy)) <= DEFENSE_PERIMETER.powi(2)
        })
        .min_by(|(a, a_targeted), (b, b_targeted)| {
            b_targeted
                .cmp(a_targeted)
                .then_with(|| by_distance(start, a, b))
        })?;
    if already_attacking(world, &[unit.tag], enemy.tag) {
        return None;
    }
    let target = xy(enemy);
    let safe = |point| {
        clear_footprint(world, data, point)
            && map.walkable(start, point)
            && opens_hazards(start, point, unit, hazards)
    };
    // Keep advancing on a safe local move already headed into this fight.
    if let Some(order) = unit.orders.first().filter(|order| order.ability == MOVE)
        && let Some((x, y)) = order.point
    {
        let point = (f64::from(x), f64::from(y));
        if distance_sq(start, point) <= STRIDE.powi(2)
            && distance_sq(point, target) < distance_sq(start, target)
            && safe(point)
        {
            return None;
        }
    }
    // Aim one guard radius inside the reach boundary so a rounded endpoint
    // leaves an actual shot window.
    let standoff = f64::from(weapon_range(kind, enemy) + enemy.radius);
    let stride = STRIDE.min(distance_sq(start, target).sqrt() - standoff);
    let point = step(start, direction(start, target), stride);
    if stride <= 0.0 {
        return None;
    }
    if safe(point) {
        return Some(Order {
            ability: MOVE,
            target: 0,
            point: Some((point.0 as f32, point.1 as f32)),
        });
    }
    // A home structure can obstruct a straight step from the production
    // site. Let SC2 route an idle guard to the observed fight location.
    // A point order cannot follow a retreating raider across the map.
    (unit.orders.is_empty()
        && hazards.is_empty()
        && !enemy.flying
        && map.pathable(enemy.x.floor(), enemy.y.floor()))
    .then_some(Order {
        ability: ATTACK,
        target: 0,
        point: Some((enemy.x, enemy.y)),
    })
}

/// Break ties in favor of the new shared target. Counts exclude the deciding unit.
pub fn better_supported(current: u32, proposed: u32) -> bool {
    current > proposed
}

/// Keep aim on a lower-health threat during the final part of a reload. A ready
/// attacker and a unit whose target has left reach may immediately retarget.
pub fn hold_aim(reloading: bool, active: bool, reachable: bool, armed: bool, weaker: bool) -> bool {
    reloading && active && reachable && armed && weaker
}

fn keep_aim(world: &World, data: &UnitData, unit: &Unit, next: &Unit) -> bool {
    let Some(order) = unit.orders.first() else {
        return false;
    };
    if order.target == next.tag || !matches!(order.ability, ATTACK | 3674) {
        return false;
    }
    let Some(target) = world.enemies.get(&order.target) else {
        return false;
    };
    let active = target.tag != 0
        && target.health > 0.0
        && !target.hallucination
        && target.cloak != 1
        && targetable(target)
        && crate::perception::enemy_visible(world, target);
    let armed = data
        .units
        .get(&target.kind)
        .is_some_and(|kind| weapon_range(kind, unit) > 0.0);
    hold_aim(
        unit.cooldown > 0.0,
        active,
        in_reach(unit, &data.units[&unit.kind], target),
        armed,
        target.health + target.shield < next.health + next.shield,
    )
}

/// A target that only takes minimum damage is still worth a finishing
/// volley. Keep the normal threat order for every armed opponent.
pub fn defer_shot(armed: bool, minimum_only: bool, lethal: bool) -> bool {
    !armed && minimum_only && !lethal
}

fn mobile_melee(u: &Unit, kind: &UnitType) -> bool {
    let range = ground_range(u, kind);
    !u.flying
        && !kind.structure
        && !crate::perception::worker(u)
        && kind.movement_speed > 0.
        && range > 0.
        && range <= 1.
}

// Melee defenders must close to hit the raiders. During construction
// an attack-move keeps hitting the hall and can pick them up on contact.
// Ranged defenders can stay out of reach, so keep the objective there.
fn defer_hall_focus(world: &World, data: &UnitData, hall: &Unit, contacts: &[&Unit]) -> bool {
    use crate::perception::{MINERAL_RADIUS, town_hall, worker};
    if !town_hall(hall, world)
        || !data
            .units
            .get(&hall.kind)
            .is_some_and(|k| k.weapons.is_empty())
    {
        return false;
    }
    let mut workers = 0;
    for u in contacts {
        if u.health <= 0.
            || u.hallucination
            || u.flying
            || u.lifted()
            || world.dead_units.contains(&u.tag)
            || distance_sq(xy(u), xy(hall)) > MINERAL_RADIUS.powi(2)
        {
            continue;
        }
        if worker(u) {
            workers += 1;
        } else if hall.progress < 1. && data.units.get(&u.kind).is_some_and(|k| mobile_melee(u, k))
        {
            return true;
        }
    }
    // A single passing worker is insufficient evidence of a working line.
    hall.progress >= 1. && workers >= 2
}

#[derive(Default)]
struct BlastPriority {
    imminent: BTreeSet<u64>,
    marine_only: BTreeSet<u64>,
}

struct VolleyTarget<'a> {
    enemy: &'a Unit,
    ready: Vec<&'a Unit>,
    shared: bool,
    armed: bool,
    defer: bool,
    hp: f32,
    active: usize,
    remaining: Option<f32>,
}

fn focus<'a>(
    data: &UnitData,
    enemies: impl Iterator<Item = &'a Unit>,
    shooters: &[(&'a Unit, &UnitType)],
    blasts: &BlastPriority,
    preferred: &bonus_fire::Assignments,
    defer_melee: impl Fn(&Unit) -> bool,
) -> Option<VolleyTarget<'a>> {
    let candidates: Vec<_> = enemies
        .filter_map(|enemy| {
            if !targetable(enemy) {
                return None;
            }
            // The extra shot is for Marines already in range. Once they have
            // fired, other weapons use their ordinary priorities again.
            let marine_only = blasts.marine_only.contains(&enemy.tag)
                && shooters
                    .iter()
                    .any(|(unit, kind)| unit.kind == MARINE && in_reach(unit, kind, enemy));
            let shared = marine_only || blasts.imminent.contains(&enemy.tag);
            let mut ready: Vec<_> = shooters
                .iter()
                .filter(|(unit, kind)| {
                    (!marine_only || unit.kind == MARINE)
                        && in_reach(unit, kind, enemy)
                        && (shared
                            || preferred
                                .get(&unit.tag)
                                .is_none_or(|targets| targets.contains(&enemy.tag)))
                })
                .map(|&(unit, _)| unit)
                .collect();
            if ready.is_empty() {
                return None;
            }
            // Keep finishing and uncertain shots.
            if defer_melee(enemy)
                && split_fire::volley(data, enemy, &ready).is_some_and(|v| v.lethal.is_none())
            {
                ready.retain(|u| !mobile_melee(u, &data.units[&u.kind]));
                if ready.is_empty() {
                    return None;
                }
            }
            let active = ready
                .iter()
                .filter(|unit| {
                    unit.orders.first().is_some_and(|order| {
                        matches!(order.ability, 23 | 3674) && order.target == enemy.tag
                    })
                })
                .count();
            let armed = data
                .units
                .get(&enemy.kind)
                .is_some_and(|kind| ground_range(enemy, kind) > 0.0 || kind.air_range > 0.0);
            let defer = !armed
                && split_fire::volley(data, enemy, &ready)
                    .is_some_and(|v| defer_shot(armed, v.minimum_only, v.lethal.is_some()));
            let hp = enemy.health + enemy.shield;
            let remaining = if armed
                && !shared
                && ready.iter().all(|u| {
                    data.units
                        .get(&u.kind)
                        .is_some_and(|kind| weapon_range(kind, enemy) > 1.)
                }) {
                split_fire::volley(data, enemy, &ready).map(|v| v.remaining_fraction)
            } else {
                None
            };
            Some(VolleyTarget {
                enemy,
                ready,
                shared,
                armed,
                defer,
                hp,
                active,
                remaining,
            })
        })
        .collect();
    // The set of weapons in reach changes between frames. Prefer the volley
    // that removes a larger fraction of a threat. Keep the original ranking
    // for the whole comparison if even one ordinary threat is ambiguous.
    let compare_damage = candidates
        .iter()
        .all(|c| c.shared || !c.armed || c.remaining.is_some());
    let best = candidates
        .iter()
        .enumerate()
        .max_by(|(_, a), (_, b)| {
            a.shared
                .cmp(&b.shared)
                .then_with(|| {
                    blasts
                        .imminent
                        .contains(&a.enemy.tag)
                        .cmp(&blasts.imminent.contains(&b.enemy.tag))
                })
                .then(a.armed.cmp(&b.armed))
                .then(b.defer.cmp(&a.defer))
                .then_with(|| match (a.remaining, b.remaining) {
                    _ if a.shared => b.hp.total_cmp(&a.hp),
                    (Some(left), Some(right)) if compare_damage => right.total_cmp(&left),
                    _ => std::cmp::Ordering::Equal,
                })
                .then(a.ready.len().cmp(&b.ready.len()))
                .then_with(|| b.hp.total_cmp(&a.hp))
                .then(a.active.cmp(&b.active))
                .then(b.enemy.tag.cmp(&a.enemy.tag))
        })
        .map(|(i, _)| i)?;
    #[cfg(feature = "target-rank")]
    let best = target_rank::choose(data, &candidates, best).unwrap_or(best);
    candidates.into_iter().nth(best)
}

pub fn in_reach(unit: &Unit, kind: &UnitType, enemy: &Unit) -> bool {
    let weapon = if unit.kind == ORACLE && !enemy.flying {
        ground_range(unit, kind)
    } else {
        weapon_range(kind, enemy)
    };
    let reach = f64::from(weapon + unit.radius + enemy.radius);
    let distance = distance_sq(xy(unit), xy(enemy));
    // A deployed tank needs two clear tiles between the collision circles.
    // SC2 rejects closer attack commands with TargetIsTooClose.
    let minimum = if unit.kind == 32 {
        f64::from(2.0 + unit.radius + enemy.radius)
    } else {
        0.0
    };
    weapon > 0.0 && distance <= reach * reach && distance >= minimum * minimum
}

/// Nominal reach for this target's air or ground domain. Use `in_reach`
/// for the current unit's actual firing envelope.
pub fn weapon_range(kind: &UnitType, enemy: &Unit) -> f32 {
    if enemy.flying {
        kind.air_range
    } else if enemy.kind == 4 {
        kind.ground_range.max(kind.air_range) // Colossus takes either weapon.
    } else {
        kind.ground_range
    }
}

fn targetable(enemy: &Unit) -> bool {
    // Explicit attack orders against Interceptors are rejected. Leave them
    // to automatic fire and keep them in incoming damage estimates.
    !matches!(enemy.kind, 85 | 733 | 801 | 824 | 830 | 2588)
}

/// Estimate survival against the current visible ground volley.
pub fn survives_volley(world: &World, data: &UnitData, unit: &Unit) -> bool {
    !unit.flying
        && visible_volley(world, data, unit)
            .is_some_and(|damage| damage < f64::from(unit.health + unit.shield))
}

// Conservatively ignore friendly armor. Enemy upgrades are unknown.
fn visible_volley(world: &World, data: &UnitData, unit: &Unit) -> Option<f64> {
    let victim = data.units.get(&unit.kind)?;
    let mut damage = 0.;
    for attacker in world.enemies.values() {
        if attacker.hallucination
            || attacker.health <= 0.
            || world.dead_units.contains(&attacker.tag)
            || !crate::perception::enemy_visible(world, attacker)
        {
            continue;
        }
        if attacker
            .orders
            .first()
            .is_some_and(|order| order.target == unit.tag)
        {
            return None;
        }
        let kind = data.units.get(&attacker.kind)?;
        if !in_reach(attacker, kind, unit) {
            continue;
        }
        let mut options = kind
            .weapons
            .iter()
            .filter(|w| matches!(w.target_type, 1 | 3));
        let weapon = options.next()?;
        let (hit, _) = crate::engagement::damage_per_hit(weapon, victim)?;
        if options.next().is_some() {
            return None;
        }
        damage += f64::from(hit) * f64::from(weapon.attacks);
    }
    Some(damage)
}

pub fn keep_crossing(active: bool, outside: bool, survives: bool) -> bool {
    active && outside && survives
}

fn crossing_to_cover(world: &World, data: &UnitData, unit: &Unit) -> bool {
    let [order] = unit.orders.as_slice() else {
        return false;
    };
    let Some((x, y)) = order.point else {
        return false;
    };
    if !matches!(order.ability, MOVE | 3794) || unit.flying || order.target != 0 {
        return false;
    }
    let endpoint = (f64::from(x), f64::from(y));
    let Some(battery) = world
        .allies
        .values()
        .filter(|b| {
            b.kind == SHIELD_BATTERY
                && b.progress >= 1.
                && b.health > 0.
                && b.powered
                && !b.hallucination
                && !world.dead_units.contains(&b.tag)
                && distance_sq(endpoint, xy(b)) <= BEAM.powi(2)
        })
        .min_by(|a, b| by_distance(endpoint, a, b))
    else {
        return false;
    };
    let gap = distance_sq(xy(unit), xy(battery));
    let survives = survives_volley(world, data, unit);
    keep_crossing(
        battery.energy > 0.,
        gap > BEAM.powi(2) && gap <= (2. * BEAM).powi(2),
        survives,
    )
}

fn battery_step(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    enemies: &[&Unit],
    units: &[&Unit],
    hazards: &[Hazard],
) -> Option<Point> {
    if !units.iter().any(|unit| unit.shield < unit.shield_max) {
        return None;
    }
    let (x, y) = units.iter().fold((0.0, 0.0), |(x, y), unit| {
        (x + f64::from(unit.x), y + f64::from(unit.y))
    });
    let center = (x / units.len() as f64, y / units.len() as f64);
    if units
        .iter()
        .any(|unit| distance_sq(center, xy(unit)) > STRIDE.powi(2))
        || hazards
            .iter()
            .any(|hazard| distance_sq(center, hazard.point) <= 16.0_f64.powi(2))
    {
        return None;
    }
    let battery = world
        .allies
        .values()
        .filter(|unit| {
            unit.kind == SHIELD_BATTERY
                && unit.health > 0.0
                && !unit.hallucination
                && unit.powered
                && unit.progress >= 0.999
                && unit.energy > 0.0
        })
        .min_by(|a, b| by_distance(center, a, b))?;
    let start_distance = distance_sq(center, xy(battery));
    if start_distance <= BEAM.powi(2) || start_distance >= (BEAM + 2.0 * STRIDE).powi(2) {
        return None;
    }
    let threats: Vec<_> = enemies
        .iter()
        .copied()
        .filter(|unit| {
            data.units
                .get(&unit.kind)
                .is_some_and(|kind| kind.ground_range > 0.0)
        })
        .collect();
    if threats
        .iter()
        .filter(|unit| distance_sq(center, xy(unit)) <= THREAT_SCAN.powi(2))
        .take(3)
        .count()
        < 3
    {
        return None;
    }
    let closest = enemies.iter().min_by(|a, b| by_distance(center, a, b))?;
    let away = direction(xy(closest), center);
    [0, 1, -1, 2, -2, 3, -3]
        .into_iter()
        .map(|index| step(center, away + f64::from(index) * FRAC_PI_8, STRIDE))
        .filter(|&point| {
            distance_sq(point, xy(battery)) < start_distance
                && clear_footprint(world, data, point)
                && units.iter().all(|unit| {
                    let start = xy(unit);
                    let (dx, dy) = (point.0 - start.0, point.1 - start.1);
                    map.walkable(start, point)
                        && threats.iter().all(|enemy| {
                            let (ex, ey) = xy(enemy);
                            distance_sq(start, (ex, ey)) > THREAT_SCAN.powi(2)
                                || (ex - start.0) * dx + (ey - start.1) * dy <= 0.0
                        })
                })
        })
        .min_by(|&a, &b| distance_sq(a, xy(battery)).total_cmp(&distance_sq(b, xy(battery))))
}

#[derive(Clone)]
struct Hazard {
    point: Point,
    radius: f64,
}

/// Ground assault planning leaves enough room for a full escape move.
pub const ESCAPE_STRIDE: f32 = STRIDE as f32;

fn hazards(world: &World) -> Vec<Hazard> {
    let zones = world.effects.iter().flat_map(|effect| {
        let radius = effect.ground_hazard_radius();
        effect.positions.iter().filter_map(move |&(x, y)| {
            Some(Hazard {
                point: (f64::from(x), f64::from(y)),
                radius: radius?,
            })
        })
    });
    let novas = world
        .allies
        .values()
        .chain(world.enemies.values())
        .filter(|unit| unit.kind == 733)
        .map(|unit| Hazard {
            point: xy(unit),
            radius: 2.2,
        });
    let charges = world
        .enemies
        .values()
        .filter(|unit| matches!(unit.kind, 830 | 2588))
        .map(|unit| Hazard {
            point: xy(unit),
            radius: 2.0,
        });
    let stasis = world
        .enemies
        .values()
        .filter(|unit| {
            unit.kind == 732 && unit.health > 0.0 && !world.dead_units.contains(&unit.tag)
        })
        .map(|unit| Hazard {
            point: xy(unit),
            radius: 4.5,
        });
    zones.chain(novas).chain(charges).chain(stasis).collect()
}

/// A unit leaving a dangerous position should not be held to cover a teammate.
pub fn in_ground_hazard(world: &World, unit: &Unit) -> bool {
    overlapping(unit, &hazards(world))
}

fn overlapping(unit: &Unit, hazards: &[Hazard]) -> bool {
    hazards.iter().any(|hazard| {
        distance_sq(xy(unit), hazard.point) < (hazard.radius + f64::from(unit.radius)).powi(2)
    })
}

fn escape(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    unit: &Unit,
    hazards: &[Hazard],
) -> Option<Point> {
    escape_with_strides(world, data, map, unit, hazards, &[STRIDE], true)
}

fn escape_with_strides(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    unit: &Unit,
    hazards: &[Hazard],
    strides: &[f64],
    keep_move: bool,
) -> Option<Point> {
    let start = xy(unit);
    let clearance = |point| {
        hazards
            .iter()
            .map(|hazard| distance_sq(point, hazard.point).sqrt() - hazard.radius)
            .fold(f64::INFINITY, f64::min)
    };
    let initial = clearance(start);
    if keep_move
        && let Some(order) = unit.orders.first().filter(|order| order.ability == MOVE)
        && let Some((x, y)) = order.point
    {
        let point = (f64::from(x), f64::from(y));
        if clearance(point) >= f64::from(unit.radius)
            && map.walkable(start, point)
            && opens_hazards(start, point, unit, hazards)
        {
            return None;
        }
    }
    strides
        .iter()
        .flat_map(|&stride| {
            (0..16).map(move |index| step(start, f64::from(index) * FRAC_PI_8, stride))
        })
        .filter(|&point| {
            clearance(point) > initial
                && clear_footprint(world, data, point)
                && map.walkable(start, point)
                && opens_hazards(start, point, unit, hazards)
        })
        .max_by(|&a, &b| clearance(a).total_cmp(&clearance(b)))
}

fn opens_hazards(start: Point, point: Point, unit: &Unit, hazards: &[Hazard]) -> bool {
    let (dx, dy) = (point.0 - start.0, point.1 - start.1);
    let length = dx * dx + dy * dy;
    length > 0.0
        && hazards.iter().all(|hazard| {
            let (hx, hy) = (hazard.point.0 - start.0, hazard.point.1 - start.1);
            let t = ((hx * dx + hy * dy) / length).clamp(0.0, 1.0);
            let nearest = (start.0 + t * dx, start.1 + t * dy);
            let hit = (hazard.radius + f64::from(unit.radius)).powi(2);
            distance_sq(nearest, hazard.point) + 1e-9 >= hit.min(distance_sq(start, hazard.point))
        })
}

fn clear_footprint(world: &World, data: &UnitData, point: Point) -> bool {
    !world.allies.values().any(|unit| {
        !unit.flying
            && (matches!(unit.kind, NEXUS | SHIELD_BATTERY)
                || data
                    .units
                    .get(&unit.kind)
                    .is_some_and(|kind| kind.structure))
            && distance_sq(xy(unit), point)
                < if unit.kind == NEXUS {
                    3.5_f64.powi(2)
                } else {
                    4.0
                }
    })
}

fn move_proposal(tags: Vec<u64>, point: Point) -> Proposal {
    Proposal {
        tags,
        order: Order {
            ability: MOVE,
            target: 0,
            point: Some((point.0 as f32, point.1 as f32)),
        },
        intent: Intent::Escape,
    }
}

fn by_distance(center: Point, a: &Unit, b: &Unit) -> std::cmp::Ordering {
    distance_sq(center, xy(a))
        .total_cmp(&distance_sq(center, xy(b)))
        .then(a.tag.cmp(&b.tag))
}

fn xy(unit: &Unit) -> Point {
    (f64::from(unit.x), f64::from(unit.y))
}

fn distance_sq((x, y): Point, (tx, ty): Point) -> f64 {
    (tx - x).powi(2) + (ty - y).powi(2)
}

fn direction(from: Point, to: Point) -> f64 {
    (to.1 - from.1).atan2(to.0 - from.0)
}

fn step((x, y): Point, angle: f64, stride: f64) -> Point {
    (x + stride * angle.cos(), y + stride * angle.sin())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn short_crossing_ends_at_range_or_when_the_next_volley_could_kill() {
        let mut world = World::default();
        let mut data = UnitData::default();
        let mut guard = Unit {
            tag: 1,
            kind: 74,
            x: 3.,
            y: 4.,
            health: 20.,
            orders: vec![Order {
                ability: 16,
                point: Some((10., 4.)),
                ..Default::default()
            }],
            ..Default::default()
        };
        data.units.insert(
            74,
            UnitType {
                movement_speed: 3.,
                ground_range: 6.,
                ..Default::default()
            },
        );
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.,
                weapons: vec![crate::world::Weapon {
                    target_type: 1,
                    attacks: 2,
                    damage: 10.,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        world.allies.insert(
            2,
            Unit {
                kind: 1910,
                tag: 2,
                x: 12.,
                y: 4.,
                health: 100.,
                powered: true,
                progress: 1.,
                energy: 15.,
                ..Default::default()
            },
        );
        world.enemies.insert(
            3,
            Unit {
                kind: 48,
                tag: 3,
                x: 6.,
                y: 4.,
                health: 40.,
                ..Default::default()
            },
        );
        assert!(!crossing_to_cover(&world, &data, &guard));
        guard.shield = 1.;
        assert!(crossing_to_cover(&world, &data, &guard));
        guard.x = 6.;
        assert!(!crossing_to_cover(&world, &data, &guard));
        guard.x = 3.;
        world.allies.get_mut(&2).unwrap().energy = 0.;
        assert!(!crossing_to_cover(&world, &data, &guard));
        world.allies.get_mut(&2).unwrap().energy = 20.;
        guard.orders[0].point = Some((3., 14.));
        assert!(!crossing_to_cover(&world, &data, &guard));
        guard.orders[0].point = Some((10., 4.));
        world.allies.insert(1, guard);
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff; 32]);
        let map = MapInfo::decode(&raw).unwrap();
        let plan = |w: &World, d| plan_frame(&FramePerception::new(w), &data, &map, &[1], d);
        assert!(plan(&world, Directive::ReachBattery).is_empty());
        assert_eq!(plan(&world, Directive::Hold)[0].order.ability, ATTACK);
        world.enemies.insert(
            4,
            Unit {
                tag: 4,
                kind: 830,
                x: 4.,
                y: 4.,
                health: 1.,
                ..Default::default()
            },
        );
        assert_eq!(plan(&world, Directive::ReachBattery)[0].order.ability, MOVE);
    }

    #[test]
    fn siege_dead_zone_uses_both_radii_and_only_excludes_the_tank() {
        let tank = Unit {
            tag: 1,
            kind: 32,
            radius: 0.75,
            ..Unit::default()
        };
        let marine = Unit {
            tag: 2,
            kind: 48,
            radius: 0.375,
            ..Unit::default()
        };
        let mut target = Unit {
            tag: 3,
            kind: 73,
            radius: 0.5,
            x: 3.24,
            ..Unit::default()
        };
        let deployed = UnitType {
            ground_range: 13.0,
            ..UnitType::default()
        };
        let rifle = UnitType {
            ground_range: 5.0,
            ..UnitType::default()
        };
        let shooters = [(&tank, &deployed), (&marine, &rifle)];
        let data = UnitData::default();
        let VolleyTarget { ready, .. } = focus(
            &data,
            [&target].into_iter(),
            &shooters,
            &BlastPriority::default(),
            &Default::default(),
            |_| false,
        )
        .unwrap();
        assert_eq!(ready.iter().map(|u| u.tag).collect::<Vec<_>>(), [2]);
        target.x = 3.25;
        assert!(in_reach(&tank, &deployed, &target));
        target.x = 14.26;
        assert!(!in_reach(&tank, &deployed, &target));
    }
}

#[cfg(test)]
mod assault_tests {
    use super::*;

    #[test]
    fn do_not_issue_direct_weapon_orders_against_interceptors() {
        let interceptor = Unit {
            kind: 85,
            flying: true,
            ..Default::default()
        };
        assert!(!targetable(&interceptor));
        assert!(targetable(&Unit {
            kind: 79,
            ..interceptor
        }));
    }

    #[test]
    fn home_defenders_break_off_unarmed_structures_to_protect_miners() {
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            y: 5.,
            health: 40.,
            progress: 1.,
            radius: 0.5,
            ..Default::default()
        };
        let mut w = World::default();
        let mut d = UnitData::default();
        for (id, range) in [(73, 0.1), (48, 5.), (60, 0.)] {
            d.units.insert(
                id,
                UnitType {
                    ground_range: range,
                    structure: id == 60,
                    movement_speed: 2.25,
                    ..Default::default()
                },
            );
        }
        w.allies.insert(1, unit(1, 59, 10.));
        w.allies.insert(2, unit(2, 84, 12.));
        w.allies.insert(3, unit(3, 73, 4.));
        w.enemies.insert(4, unit(4, 60, 4.5));
        w.enemies.insert(5, unit(5, 48, 14.));
        let target = |w: &World| {
            plan(w, &d, &terrain(true), &[3])
                .first()
                .map(|p| p.order.target)
        };
        assert_eq!(target(&w), Some(5));
        w.allies.remove(&2);
        assert_eq!(target(&w), Some(4));
        w.enemies.get_mut(&5).unwrap().x = 8.;
        assert_eq!(target(&w), Some(5));
        w.allies.remove(&1);
        assert_eq!(target(&w), Some(4));
        w.allies.get_mut(&3).unwrap().health_max = 50.;
        assert_eq!(target(&w), Some(5));
        w.allies.get_mut(&3).unwrap().cooldown = 1.25;
        assert_eq!(target(&w), Some(4));
        w.allies.insert(1, unit(1, 59, 10.));
        assert_eq!(target(&w), Some(5));
    }

    #[test]
    fn raider_takes_one_clear_step_to_cover_an_exposed_ranged_neighbor() {
        let unit = |tag, kind, x, y| Unit {
            tag,
            kind,
            x,
            y,
            health: 40.,
            health_max: 40.,
            progress: 1.,
            radius: 0.5,
            ..Default::default()
        };
        let mut w = World::default();
        let mut d = UnitData::default();
        for (id, range) in [(48, 5.), (74, 6.), (60, 0.)] {
            d.units.insert(
                id,
                UnitType {
                    ground_range: range,
                    structure: id == 60,
                    movement_speed: 2.25,
                    ..Default::default()
                },
            );
        }
        w.allies.insert(3, unit(3, 48, 2., 5.));
        w.enemies.insert(4, unit(4, 60, 3., 7.));
        w.enemies.insert(5, unit(5, 74, 9.5, 5.));
        let target = |w: &World, open| {
            plan(w, &d, &terrain(open), &[3])
                .first()
                .map(|p| p.order.target)
        };
        assert_eq!(target(&w, true), Some(4));
        w.allies.insert(6, unit(6, 48, 3.5, 5.));
        assert_eq!(target(&w, true), Some(5));
        assert_eq!(target(&w, false), Some(4));
        w.allies.get_mut(&6).unwrap().hallucination = true;
        assert_eq!(target(&w, true), Some(4));
        w.allies.get_mut(&6).unwrap().hallucination = false;
        w.enemies.get_mut(&5).unwrap().x = 10.5;
        assert_eq!(target(&w, true), Some(4));
        w.enemies.get_mut(&5).unwrap().x = 9.;
        w.allies.remove(&6);
        assert_eq!(target(&w, true), Some(5));
    }

    #[test]
    fn only_healthy_reloading_bio_with_an_uncommitted_order_can_stim() {
        use std::collections::HashSet;
        let mut world = World::default();
        let mut data = UnitData::default();
        for (tag, kind, hp) in [(1, 48, 55.), (2, 51, 125.), (3, 49, 60.)] {
            data.units.insert(
                kind,
                UnitType {
                    ground_range: 5.,
                    ..Default::default()
                },
            );
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x: 4.,
                    y: 4.,
                    health: hp,
                    health_max: hp,
                    cooldown: 10.,
                    ..Default::default()
                },
            );
        }
        world.enemies.insert(
            4,
            Unit {
                tag: 4,
                kind: 48,
                x: 7.,
                y: 4.,
                health: 45.,
                ..Default::default()
            },
        );
        let map = terrain(true);
        let cast = |w: &World, queue: &HashSet<u64>| {
            plan_orders(
                &FramePerception::new(w),
                Some(queue),
                None,
                &data,
                &map,
                &[1, 2, 3],
                Directive::Hold,
            )
            .into_iter()
            .filter(|p| p.order.ability == stim::ACTIVATE)
            .flat_map(|p| p.tags)
            .collect::<Vec<_>>()
        };
        let empty = HashSet::new();
        assert!(cast(&world, &empty).is_empty());
        world.upgrades.push(crate::world::Upgrade::STIM);
        assert_eq!(cast(&world, &empty), [1, 2]);
        assert_eq!(cast(&world, &HashSet::from([1])), [2]);
        world.enemies.get_mut(&4).unwrap().x = 20.;
        assert!(cast(&world, &empty).is_empty());
        world.enemies.get_mut(&4).unwrap().x = 7.;
        world.allies.get_mut(&1).unwrap().buffs.push(27);
        world.allies.get_mut(&2).unwrap().buffs.push(24);
        assert!(cast(&world, &empty).is_empty());
        for u in world.allies.values_mut() {
            u.buffs.clear();
            u.health = u.health_max / 2.;
        }
        assert!(cast(&world, &empty).is_empty());
        for u in world.allies.values_mut() {
            u.health = u.health_max;
            u.cooldown = 0.;
        }
        assert!(cast(&world, &empty).is_empty());
    }

    pub(super) fn terrain(passable: bool) -> MapInfo {
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([if passable { 255 } else { 0 }; 32]);
        MapInfo::decode(&raw).unwrap()
    }

    #[test]
    fn only_move_miners_caught_in_a_neighbors_blast() {
        let mut data = UnitData::default();
        data.units.insert(
            9,
            UnitType {
                movement_speed: 3.,
                ..Default::default()
            },
        );
        data.units.insert(
            18,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(45, UnitType::default());
        let unit = |tag, kind, x, y| Unit {
            tag,
            kind,
            x,
            y,
            radius: 0.375,
            health: 40.,
            progress: 1.,
            ..Default::default()
        };
        let mut world = World::default();
        world.enemies.insert(1, unit(1, 9, 3., 8.));
        world.allies.insert(2, unit(2, 18, 9., 12.));
        world.neutral.insert(
            3,
            Unit {
                mineral_contents: 800,
                ..unit(3, 341, 9., 6.)
            },
        );
        for (tag, x, y) in [(4, 6., 8.), (5, 6.5, 7.), (6, 6.5, 9.), (7, 11., 8.)] {
            world.allies.insert(
                tag,
                Unit {
                    orders: vec![Order {
                        ability: 3666,
                        target: 3,
                        ..Default::default()
                    }],
                    ..unit(tag, 45, x, y)
                },
            );
        }
        let moves = |w: &World, open| {
            MineralSupport::line_defense().plan_with_map(
                w,
                &data,
                &[],
                &Default::default(),
                Some(&terrain(open)),
            )
        };
        let proposals = moves(&world, true);
        assert_eq!(
            proposals.iter().map(|p| p.tags[0]).collect::<Vec<_>>(),
            [5, 6]
        );
        assert!(
            proposals
                .iter()
                .all(|p| p.intent == Intent::Escape && p.order.ability == MOVE)
        );
        assert_ne!(proposals[0].order.point, proposals[1].order.point);
        assert!(moves(&world, false).is_empty());
        let kept = MineralSupport::available_orders(proposals, |tag| tag == 5);
        assert_eq!(kept.len(), 1);
        assert_eq!(kept[0].tags, [6]);

        // Preserve another controller's attack and a queued follow-up.
        world.allies.get_mut(&5).unwrap().orders[0].ability = ATTACK;
        world
            .allies
            .get_mut(&6)
            .unwrap()
            .orders
            .push(Order::default());
        assert!(moves(&world, true).is_empty());
        world.allies.get_mut(&6).unwrap().orders.pop();
        world.dead_units.push(1);
        assert!(moves(&world, true).is_empty());
    }

    #[test]
    fn withdraw_only_a_group_with_a_clear_exit() {
        let world = World::default();
        let data = UnitData::default();
        let hazard = Hazard {
            point: (5., 5.),
            radius: 2.2,
        };
        let kind = UnitType {
            movement_speed: 3.,
            ..Default::default()
        };
        let a = Unit {
            tag: 1,
            x: 6.,
            y: 5.,
            radius: 0.35,
            ..Default::default()
        };
        let b = Unit {
            tag: 2,
            y: 5.5,
            ..a.clone()
        };
        let other = Unit {
            tag: 3,
            x: 9.,
            ..a.clone()
        };
        let queued = Unit {
            tag: 4,
            orders: vec![Order::default(); 2],
            ..a.clone()
        };
        let mut shooters = vec![(&a, &kind), (&b, &kind), (&other, &kind), (&queued, &kind)];
        let mut proposals = vec![];
        let mut attempt = |passable: bool, group: &mut Vec<(&Unit, &UnitType)>| {
            splash::withdraw(
                &world,
                &data,
                &terrain(passable),
                std::slice::from_ref(&hazard),
                group,
                &mut proposals,
            )
        };
        assert!(!attempt(false, &mut shooters));
        assert!(!attempt(
            true,
            &mut vec![(&a, &kind), (&other, &kind), (&queued, &kind)]
        ));
        assert!(attempt(true, &mut shooters));
        assert_eq!(proposals.len(), 1);
        assert_eq!(proposals[0].order.ability, MOVE);
        assert_eq!(proposals[0].tags, [1, 2]);
        assert_eq!(
            shooters.iter().map(|(u, _)| u.tag).collect::<Vec<_>>(),
            [3, 4]
        );
    }

    fn reloading_pair() -> (World, UnitData) {
        let mut world = World::default();
        let mut data = UnitData::default();
        for k in [48, 74] {
            data.units.insert(
                k,
                UnitType {
                    ground_range: 5.0,
                    ..Default::default()
                },
            );
        }
        for tag in [3, 4] {
            world.enemies.insert(
                tag,
                Unit {
                    tag,
                    kind: 74,
                    health: if tag == 3 { 40.0 } else { 45.0 },
                    x: if tag == 3 { 6.0 } else { 5.0 },
                    y: 4.0,
                    ..Default::default()
                },
            );
        }
        for tag in [1, 2] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind: 48,
                    x: if tag == 1 { 4. } else { 0.5 },
                    y: 4.,
                    health: 45.,
                    cooldown: if tag == 1 { 3.5 } else { 0. },
                    orders: vec![Order {
                        ability: 3674,
                        target: 3,
                        point: None,
                    }],
                    ..Default::default()
                },
            );
        }
        (world, data)
    }

    #[test]
    fn deployed_liberator_leaves_direct_fire_to_eligible_teammates() {
        let (mut world, mut data) = reloading_pair();
        let plane = world.allies.get_mut(&1).unwrap();
        plane.kind = LIBERATOR_AG;
        plane.flying = true;
        plane.cooldown = 0.;
        plane.orders.clear();
        data.units.insert(
            LIBERATOR_AG,
            UnitType {
                ground_range: 10.,
                ..Default::default()
            },
        );
        let shots = plan(&world, &data, &terrain(true), &[1, 2]);
        assert_eq!(shots.len(), 1);
        assert_eq!(shots[0].tags, [2]);
        assert_eq!(shots[0].order.target, 4);
    }

    #[test]
    fn reloading_ground_weapons_make_room_without_losing_the_next_shot() {
        for kind in [48, 74, 110] {
            let (mut world, mut data) = reloading_pair();
            let gun = UnitType {
                ground_range: 5.,
                movement_speed: 2.,
                ..Default::default()
            };
            data.units.insert(kind, gun);
            data.units.insert(
                73,
                UnitType {
                    ground_range: 0.1,
                    movement_speed: 2.,
                    ..Default::default()
                },
            );
            world.enemies.remove(&4);
            let foe = world.enemies.get_mut(&3).unwrap();
            foe.kind = 73;
            foe.x = 5.5;
            let unit = world.allies.get_mut(&1).unwrap();
            unit.kind = kind;
            unit.cooldown = 12.;
            // Make space on the first reload, before taking any damage.
            unit.health_max = unit.health;
            let moves = super::plan(&world, &data, &terrain(true), &[1]);
            assert_eq!(moves.len(), 1);
            assert_eq!(moves[0].order.ability, MOVE);
            assert_eq!(moves[0].intent, Intent::Routine);
            assert_eq!(moves[0].order.point, Some((2.5, 4.)));
            assert!(super::plan(&world, &data, &terrain(false), &[1]).is_empty());

            let unit = world.allies.get_mut(&1).unwrap();
            unit.cooldown = 3.;
            unit.x = 3.;
            unit.orders = vec![moves[0].order.clone()];
            assert!(super::plan(&world, &data, &terrain(true), &[1]).is_empty());
            let unit = world.allies.get_mut(&1).unwrap();
            unit.cooldown = 0.;
            unit.x = 2.5;
            let fire = super::plan(&world, &data, &terrain(true), &[1]);
            assert_eq!(fire[0].order.target, 3);
            assert_eq!(fire[0].intent, Intent::ReadyShot);
        }
    }

    fn covered_pair() -> (World, UnitData) {
        let (mut world, mut data) = reloading_pair();
        world.enemies.remove(&4);
        let foe = world.enemies.get_mut(&3).unwrap();
        foe.x = 8.;
        foe.flying = true;
        foe.radius = 0.75;
        let actor = world.allies.get_mut(&1).unwrap();
        actor.health_max = 45.;
        actor.health = 23.;
        actor.radius = 0.375;
        actor.cooldown = 10.;
        let ally = world.allies.get_mut(&2).unwrap();
        ally.progress = 1.;
        ally.x = 4.;
        ally.y = 5.;
        ally.radius = 0.375;
        let gun = data.units.get_mut(&48).unwrap();
        gun.air_range = 5.;
        gun.movement_speed = 2.25;
        let foe = data.units.get_mut(&74).unwrap();
        foe.ground_range = 4.;
        foe.movement_speed = 4.;
        (world, data)
    }

    #[test]
    fn wounded_ground_shooter_can_clear_a_faster_air_or_ground_threat() {
        let (mut w, mut d) = covered_pair();
        for flying in [true, false] {
            w.enemies.get_mut(&3).unwrap().flying = flying;
            let orders = plan(&w, &d, &terrain(true), &[1]);
            assert_eq!(orders.len(), 1);
            let step = &orders[0];
            assert_eq!((step.order.ability, step.intent), (MOVE, Intent::Routine));
            let (x, y) = step.order.point.unwrap();
            let gap = (x - 8.).hypot(y - 4.);
            assert!(gap > 5.125 && gap <= 6.125);
            assert!(plan(&w, &d, &terrain(false), &[1]).is_empty());
        }
        // The air weapon, not the ground weapon, bounds this move.
        w.enemies.get_mut(&3).unwrap().flying = true;
        d.units.get_mut(&48).unwrap().air_range = 4.;
        assert!(plan(&w, &d, &terrain(true), &[1]).is_empty());
    }

    #[test]
    fn relief_requires_a_real_range_advantage_and_available_support() {
        let (mut w, d) = covered_pair();
        let moves = |w: &World| plan(w, &d, &terrain(true), &[1]);
        w.allies.get_mut(&1).unwrap().health = 45.;
        assert!(moves(&w).is_empty());
        w.allies.get_mut(&1).unwrap().health = 23.;
        w.allies.get_mut(&2).unwrap().health = 22.;
        assert!(moves(&w).is_empty());
        w.allies.get_mut(&2).unwrap().health = 45.;
        w.allies.get_mut(&2).unwrap().x = 0.;
        assert!(moves(&w).is_empty());
        w.allies.get_mut(&2).unwrap().x = 4.;
        w.enemies.get_mut(&3).unwrap().x = 9.5;
        assert!(moves(&w).is_empty());
        w.enemies.get_mut(&3).unwrap().x = 8.;
        assert_eq!(moves(&w).len(), 1);
        w.allies.get_mut(&1).unwrap().orders[0].target = 8;
        assert!(moves(&w).is_empty());
    }

    #[test]
    fn solo_shooter_uses_its_reload_only_while_losing_a_known_exchange() {
        use crate::world::Weapon;
        let (mut w, mut d) = covered_pair();
        w.allies.remove(&2);
        let gun = d.units.get_mut(&48).unwrap();
        gun.air_range = 6.;
        gun.weapons.push(Weapon {
            target_type: 3,
            damage: 10.,
            speed: 1.,
            attacks: 1,
            ..Default::default()
        });
        let actor = w.allies.get_mut(&1).unwrap();
        actor.health = 45.;
        actor.cooldown = 12.;
        let foe = w.enemies.get_mut(&3).unwrap();
        foe.kind = ORACLE;
        foe.buffs.push(crate::perception::ORACLE_WEAPON);
        foe.energy = 20.;
        foe.health = 100.;
        d.units.insert(
            ORACLE,
            UnitType {
                movement_speed: 4.,
                ..Default::default()
            },
        );
        let run = |world: &World| plan(world, &d, &terrain(true), &[1]);
        let step = run(&w);
        let (x, y) = step[0].order.point.unwrap();
        let travel = (x - 4.).hypot(y - 4.);
        assert!(travel <= 2.25 * 12. / 16.);
        assert!((x - 8.).hypot(y - 4.) > 5.125);
        assert!((x - 8.).hypot(y - 4.) <= 7.125);
        // Even an immediate last shot cannot kill this defender.
        w.enemies.get_mut(&3).unwrap().energy = 1.;
        assert!(run(&w).is_empty());
        w.enemies.get_mut(&3).unwrap().energy = 20.;
        w.enemies.get_mut(&3).unwrap().health = 5.;
        assert!(run(&w).is_empty());
        w.enemies.get_mut(&3).unwrap().health = 100.;
        w.enemies.get_mut(&3).unwrap().buffs.clear();
        assert!(run(&w).is_empty());
    }

    #[test]
    fn a_blocked_straight_step_uses_an_open_side_or_holds() {
        let (mut w, d) = covered_pair();
        let blocker = w.allies.get_mut(&2).unwrap();
        blocker.x = 3.;
        blocker.y = 4.;
        let step = plan(&w, &d, &terrain(true), &[1]);
        let (x, y) = step[0].order.point.unwrap();
        assert_ne!(y, 4.);
        assert!((x - 3.).hypot(y - 4.) > 0.75);
        assert!((x - 8.).hypot(y - 4.) > 5.125);
        // No single step can leave the opponent's range this deep.
        w.enemies.get_mut(&3).unwrap().x = 5.;
        assert!(plan(&w, &d, &terrain(true), &[1]).is_empty());
    }

    #[test]
    fn nearby_support_can_finish_the_target_before_the_wounded_shooter_falls() {
        let (mut w, mut d) = reloading_pair();
        w.enemies.remove(&4);
        let actor = w.allies.get_mut(&1).unwrap();
        actor.health = 30.;
        actor.health_max = 45.;
        actor.cooldown = 12.;
        for kind in d.units.values_mut() {
            kind.movement_speed = 2.;
            kind.weapons.push(crate::world::Weapon {
                target_type: 1,
                speed: 1.,
                damage: 10.,
                attacks: 1,
                ..Default::default()
            });
        }
        d.units.get_mut(&74).unwrap().ground_range = 2.;
        let moves = |world: &World| super::plan(world, &d, &terrain(true), &[1]);
        // The distant ally cannot help. The shooter loses a direct exchange.
        assert_eq!(moves(&w)[0].order.ability, MOVE);
        w.allies.get_mut(&2).unwrap().x = 3.;
        assert!(moves(&w).is_empty());
        w.allies.get_mut(&2).unwrap().hallucination = true;
        assert_eq!(moves(&w)[0].order.ability, MOVE);
    }

    #[test]
    fn only_resume_auto_attacks_with_a_local_return_or_an_attack_move() {
        let (mut w, mut d) = reloading_pair();
        w.enemies.remove(&4);
        d.units.get_mut(&48).unwrap().movement_speed = 2.;
        d.units.get_mut(&74).unwrap().ground_range = 1.;
        d.units.get_mut(&74).unwrap().movement_speed = 2.;
        let u = w.allies.get_mut(&1).unwrap();
        u.cooldown = 12.;
        u.radius = 0.375;
        u.orders.push(Order {
            ability: MOVE,
            point: Some((4.56, 4.)),
            target: 0,
        });
        let steps = |w: &World, queued| {
            let tags = if queued {
                [1].into_iter().collect()
            } else {
                Default::default()
            };
            plan_orders(
                &FramePerception::new(w),
                Some(&tags),
                None,
                &d,
                &terrain(true),
                &[1],
                Directive::Hold,
            )
        };
        assert!(plan(&w, &d, &terrain(true), &[1]).is_empty());
        assert_eq!(steps(&w, false)[0].order.ability, MOVE);
        assert!(steps(&w, true).is_empty());
        w.allies.get_mut(&1).unwrap().orders[1].point = Some((9., 4.));
        assert!(steps(&w, false).is_empty());
        w.allies.get_mut(&1).unwrap().orders[1].ability = ATTACK;
        assert_eq!(steps(&w, false)[0].order.ability, MOVE);
        assert!(steps(&w, true).is_empty());
        w.allies.get_mut(&1).unwrap().orders.push(Order::default());
        assert!(steps(&w, false).is_empty());

        // A real queue is also protected on the frame when a ready
        // weapon would otherwise be redirected to the nearest threat.
        let actor = w.allies.get_mut(&1).unwrap();
        actor.cooldown = 0.;
        actor.orders.pop();
        actor.orders[0].target = 4;
        assert!(steps(&w, true).is_empty());
        assert_eq!(steps(&w, false)[0].order.target, 3);
    }

    #[test]
    fn spacing_respects_orders_speed_and_crossfire() {
        let (mut w, mut d) = reloading_pair();
        d.units.get_mut(&48).unwrap().movement_speed = 2.;
        d.units.get_mut(&74).unwrap().ground_range = 1.;
        d.units.get_mut(&74).unwrap().movement_speed = 2.;
        w.enemies.remove(&4);
        let actor = w.allies.get_mut(&1).unwrap();
        actor.cooldown = 12.;
        actor.shield_max = 10.;
        let orders = |w: &World, d: &UnitData| super::plan(w, d, &terrain(true), &[1]);
        assert_eq!(orders(&w, &d)[0].order.ability, MOVE);
        w.enemies.get_mut(&3).unwrap().x = 7.;
        assert_eq!(orders(&w, &d)[0].order.ability, MOVE);
        // No room for a step while keeping the target in reach.
        w.enemies.get_mut(&3).unwrap().x = 9.;
        assert!(orders(&w, &d).is_empty());
        w.enemies.get_mut(&3).unwrap().x = 6.;
        w.allies.get_mut(&1).unwrap().orders[0].target = 4;
        assert!(orders(&w, &d).is_empty());
        w.allies.get_mut(&1).unwrap().orders[0].target = 3;
        d.units.get_mut(&74).unwrap().movement_speed = 3.;
        assert!(orders(&w, &d).is_empty());
        d.units.get_mut(&74).unwrap().movement_speed = 2.;
        let first = w.allies[&1].orders[0].clone();
        w.allies.get_mut(&1).unwrap().orders.push(first);
        assert!(orders(&w, &d).is_empty());
        w.allies.get_mut(&1).unwrap().orders.clear();
        let mut flank = w.enemies[&3].clone();
        flank.tag = 4;
        flank.x = 2.;
        w.enemies.insert(4, flank);
        assert!(orders(&w, &d).is_empty());
    }

    #[test]
    fn coordinated_fire_counts_other_reachable_group_members_once() {
        let (mut world, data) = reloading_pair();
        let map = terrain(true);
        let retarget = |w: &World, tags: &[u64]| {
            let commands = plan_frame(
                &FramePerception::new(w),
                &data,
                &map,
                tags,
                Directive::CoordinatedFire,
            );
            assert_eq!(commands[0].order.target, 4);
            commands[0].tags.clone()
        };
        // Unit 2 has the same order but is still walking into range.
        assert_eq!(retarget(&world, &[1, 2]), [1, 2]);
        let mut peer = world.allies[&1].clone();
        peer.tag = 5;
        peer.cooldown = 9.;
        world.allies.insert(5, peer.clone());
        assert_eq!(retarget(&world, &[1, 2]), [1, 2]);
        assert_eq!(retarget(&world, &[1, 2, 5]), [2]);
        peer.tag = 6;
        peer.orders[0].target = 4;
        world.allies.insert(6, peer);
        assert_eq!(retarget(&world, &[1, 2, 5, 5, 6]), [1, 2]);
        world.allies.get_mut(&5).unwrap().buffs.push(5);
        assert_eq!(retarget(&world, &[1, 2, 5]), [1, 2]);
        let peer = world.allies.get_mut(&5).unwrap();
        peer.buffs.clear();
        peer.health = 0.;
        assert_eq!(retarget(&world, &[1, 2, 5]), [1, 2]);
    }

    #[test]
    fn escape_interrupts_cargo_but_preserves_builders_and_restores_mining() {
        use crate::economy::{WorkerRace, idle_mining_orders};
        use crate::engagement::Pressure;
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            y: 8.,
            health: 40.,
            progress: 1.,
            ..Default::default()
        };
        let mut world = World::default();
        let mut data = UnitData::default();
        data.units.insert(ORACLE, UnitType::default());
        data.units.insert(
            84,
            UnitType {
                movement_speed: 3.,
                ..Default::default()
            },
        );
        world.allies.insert(1, unit(1, 59, 8.));
        world.neutral.insert(
            2,
            Unit {
                mineral_contents: 1000,
                ..unit(2, 341, 4.)
            },
        );
        let mut miner = unit(3, 84, 6.);
        miner.buffs.push(271);
        miner.orders.push(Order {
            ability: 299,
            target: 1,
            ..Default::default()
        });
        world.allies.insert(3, miner);
        let mut oracle = unit(4, ORACLE, 4.);
        oracle.flying = true;
        world.enemies.insert(4, oracle);
        let plan = |w: &World, passable| {
            MineralSupport::line_defense().plan_with_map(
                w,
                &data,
                &[],
                &Pressure::default(),
                Some(&terrain(passable)),
            )
        };
        assert!(plan(&world, true).is_empty());
        world
            .enemies
            .get_mut(&4)
            .unwrap()
            .buffs
            .push(crate::perception::ORACLE_WEAPON);
        let commands = plan(&world, true);
        assert_eq!(commands.len(), 1);
        assert_eq!(commands[0].order.ability, MOVE);
        assert_eq!(commands[0].tags, [3]);
        assert!(commands[0].order.point.unwrap().0 > 8.);
        assert!(plan(&world, false).is_empty());
        world
            .allies
            .get_mut(&3)
            .unwrap()
            .orders
            .push(Order::default());
        assert!(plan(&world, true).is_empty());
        world.allies.get_mut(&3).unwrap().orders = vec![Order {
            ability: 881,
            ..Default::default()
        }];
        assert!(plan(&world, true).is_empty());
        let miner = world.allies.get_mut(&3).unwrap();
        miner.orders.clear();
        miner.buffs.clear();
        miner.x = 11.;
        let mining = |w: &World| idle_mining_orders(w, WorkerRace::Protoss, &Default::default());
        assert!(mining(&world).is_empty());
        assert!(plan(&world, true).is_empty());
        world.enemies.get_mut(&4).unwrap().buffs.clear();
        assert_eq!(mining(&world).len(), 1);
    }

    #[test]
    fn oracle_waits_for_beam_confirmation_and_preserves_casts() {
        let (mut w, mut data) = reloading_pair();
        // SC2 reports no weapons for this unit even while it is firing.
        data.units.insert(ORACLE, UnitType::default());
        let actor = w.allies.get_mut(&1).unwrap();
        actor.kind = ORACLE;
        actor.flying = true;
        actor.energy = 24.;
        actor.orders.clear();
        actor.cooldown = 0.;
        let map = terrain(true);
        let orders = |w: &World| plan(w, &data, &map, &[1]);
        assert!(orders(&w).is_empty());
        w.allies.get_mut(&1).unwrap().energy = 50.;
        let enable = orders(&w);
        assert_eq!(enable.len(), 1);
        assert_eq!(enable[0].order.ability, BEAM_ON);
        assert_eq!(enable[0].order.target, 0);
        let actor = w.allies.get_mut(&1).unwrap();
        actor.orders.push(Order {
            ability: 2146,
            ..Default::default()
        });
        assert!(orders(&w).is_empty());
        let actor = w.allies.get_mut(&1).unwrap();
        actor.orders.clear();
        actor.buffs.push(crate::perception::ORACLE_WEAPON);
        assert_eq!(orders(&w)[0].order.ability, ATTACK);
        for e in w.enemies.values_mut() {
            e.flying = true;
        }
        assert_eq!(orders(&w)[0].order.ability, BEAM_OFF);
        w.allies.get_mut(&1).unwrap().buffs.clear();
        assert!(orders(&w).is_empty());
    }

    #[test]
    fn steady_fire_only_keeps_a_live_threat_until_the_weapon_is_ready() {
        let (mut world, mut data) = reloading_pair();
        let map = terrain(true);
        let plan = |w: &World, d: &UnitData, mode| {
            plan_frame(&FramePerception::new(w), d, &map, &[1, 2], mode)
        };
        assert_eq!(plan(&world, &data, Directive::Hold)[0].tags, [1, 2]);
        let kept = plan(&world, &data, Directive::SteadyFire);
        assert_eq!(kept[0].order.target, 4);
        assert_eq!(kept[0].tags, [2]);
        world.enemies.get_mut(&3).unwrap().shield = 5.;
        assert_eq!(plan(&world, &data, Directive::SteadyFire)[0].tags, [1, 2]);
        world.enemies.get_mut(&3).unwrap().shield = 0.;
        world.allies.get_mut(&1).unwrap().cooldown = 0.;
        assert_eq!(plan(&world, &data, Directive::SteadyFire)[0].tags, [1, 2]);
        world.allies.get_mut(&1).unwrap().cooldown = 3.5;
        world.enemies.get_mut(&3).unwrap().x = 10.;
        assert_eq!(plan(&world, &data, Directive::SteadyFire)[0].tags, [1, 2]);
        world.enemies.get_mut(&3).unwrap().x = 6.;
        world.enemies.get_mut(&3).unwrap().cloak = 1;
        assert_eq!(plan(&world, &data, Directive::SteadyFire)[0].tags, [1, 2]);
        world.enemies.get_mut(&3).unwrap().cloak = 0;
        world.enemies.get_mut(&3).unwrap().kind = 18;
        data.units.insert(
            18,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        assert_eq!(plan(&world, &data, Directive::SteadyFire)[0].tags, [1, 2]);
        world.enemies.remove(&3);
        assert_eq!(plan(&world, &data, Directive::SteadyFire)[0].tags, [1, 2]);
    }

    fn building_duel() -> (World, UnitData) {
        let mut world = World::default();
        let mut data = UnitData::default();
        data.units.insert(
            1,
            UnitType {
                ground_range: 0.5,
                movement_speed: 3.,
                weapons: vec![crate::world::Weapon {
                    target_type: 1,
                    range: 0.5,
                    damage: 5.,
                    attacks: 1,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        data.units.insert(
            2,
            UnitType {
                structure: true,
                armor: 1.,
                ..Default::default()
            },
        );
        let unit = |tag, kind, x, y| Unit {
            tag,
            kind,
            x,
            y,
            radius: 0.5,
            health: 35.,
            health_max: 35.,
            ..Default::default()
        };
        world.allies.insert(1, unit(1, 1, 4., 4.));
        world.allies.insert(2, unit(2, 1, 5., 4.));
        world.enemies.insert(3, unit(3, 2, 4., 5.5));
        world.enemies.insert(4, unit(4, 1, 6., 4.));
        (world, data)
    }

    #[test]
    fn keep_the_worker_and_its_follow_up_only_for_a_safe_short_approach() {
        let (mut world, mut data) = building_duel();
        data.units.insert(84, data.units[&1].clone());
        world.enemies.get_mut(&4).unwrap().kind = 84;
        world.allies.get_mut(&1).unwrap().orders = vec![
            Order {
                ability: ATTACK,
                target: 4,
                point: None,
            },
            Order {
                ability: MOVE,
                target: 0,
                point: Some((8., 7.)),
            },
        ];
        let retargets = |w: &World, path, directive| {
            plan_frame(
                &FramePerception::new(w),
                &data,
                &terrain(path),
                &[1, 2],
                directive,
            )
            .iter()
            .any(|p| p.tags.contains(&1) && p.order.target == 3)
        };
        let keep = Directive::PursueWorker;
        assert!(retargets(&world, true, Directive::Hold));
        assert!(retargets(&world, true, Directive::Intercept));
        assert!(retargets(&world, true, keep));
        let support = world.allies[&1].orders[0].clone();
        world.allies.get_mut(&2).unwrap().orders.push(support);
        assert!(!retargets(&world, true, keep));
        world.allies.get_mut(&2).unwrap().x = 30.;
        assert!(retargets(&world, true, keep));
        world.allies.get_mut(&2).unwrap().x = 5.;
        assert!(retargets(&world, false, keep));
        world.enemies.get_mut(&4).unwrap().x = 10.;
        assert!(retargets(&world, true, keep));
        world.enemies.get_mut(&4).unwrap().x = 6.;
        world.enemies.get_mut(&3).unwrap().health = 1.;
        assert!(retargets(&world, true, keep));
        world.enemies.get_mut(&3).unwrap().health = 35.;
        world.allies.get_mut(&1).unwrap().orders[0].target = 7;
        assert!(retargets(&world, true, keep));
    }

    #[test]
    fn protect_an_injured_member_without_interfering_with_a_finish_or_queued_work() {
        let (mut world, data) = building_duel();
        let target = |w: &World, directive, path, tags: &[u64]| {
            plan_frame(
                &FramePerception::new(w),
                &data,
                &terrain(path),
                tags,
                directive,
            )
            .into_iter()
            .find(|p| p.tags.contains(&1))
            .map(|p| (p.order.target, p.intent))
        };
        let on = |w: &World| target(w, Directive::Intercept, true, &[1, 2]);
        let finish = Some((3, Intent::ReadyShot));
        assert_eq!(on(&world), finish);
        let defended = |world: &World, contacts: &[u64]| {
            defended_structure(world, &data, &[1, 2], contacts, false)
        };
        assert_eq!(defended(&world, &[3]), None);
        assert_eq!(defended(&world, &[4]), None);
        assert_eq!(defended(&world, &[3, 4]), Some(false));
        world.allies.get_mut(&2).unwrap().health = 19.;
        assert_eq!(target(&world, Directive::Hold, true, &[1, 2]), finish);
        assert_eq!(target(&world, Directive::Intercept, true, &[1]), finish);
        assert_eq!(target(&world, Directive::Intercept, false, &[1, 2]), finish);
        assert_eq!(on(&world), finish);
        world.allies.get_mut(&1).unwrap().orders.push(Order {
            ability: ATTACK,
            target: 3,
            point: None,
        });
        assert_eq!(on(&world), Some((4, Intent::Routine)));
        let order = Order {
            ability: ATTACK,
            target: 4,
            point: None,
        };
        world.allies.get_mut(&1).unwrap().orders.push(order.clone());
        assert_eq!(on(&world), None);
        world.allies.get_mut(&1).unwrap().orders = vec![order];
        assert_eq!(on(&world), None);
        world.enemies.get_mut(&3).unwrap().health = 2.;
        world.enemies.get_mut(&3).unwrap().shield = 1.125;
        assert_eq!(defended(&world, &[3, 4]), Some(true));
        world.allies.get_mut(&1).unwrap().cooldown = 12.;
        assert_eq!(defended(&world, &[3, 4]), Some(false));
        world.allies.get_mut(&1).unwrap().cooldown = 0.;
        assert_eq!(on(&world), finish);
        world.enemies.get_mut(&3).unwrap().health = 35.;
        world.allies.get_mut(&1).unwrap().orders = vec![Order {
            ability: MOVE,
            ..Default::default()
        }];
        assert_eq!(on(&world), target(&world, Directive::Hold, true, &[1, 2]));
    }

    #[test]
    fn close_on_a_ranged_defender_without_abandoning_a_ready_shot() {
        let mut attacker = Unit {
            tag: 1,
            x: 4.,
            y: 4.,
            health: 90.,
            radius: 0.5,
            orders: vec![Order {
                ability: ATTACK,
                target: 2,
                point: None,
            }],
            ..Unit::default()
        };
        let building = Unit {
            tag: 2,
            kind: 2,
            x: 4.,
            y: 5.,
            radius: 1.,
            health: 240.,
            ..Unit::default()
        };
        let mut enemy = Unit {
            tag: 3,
            kind: 3,
            x: 8.8,
            y: 4.,
            radius: 0.375,
            health: 45.,
            ..Unit::default()
        };
        let mut data = UnitData::default();
        data.units.insert(
            2,
            UnitType {
                structure: true,
                ..UnitType::default()
            },
        );
        data.units.insert(
            3,
            UnitType {
                ground_range: 5.,
                ..UnitType::default()
            },
        );
        let kind = UnitType {
            ground_range: 0.1,
            movement_speed: 3.15,
            ..UnitType::default()
        };
        let map = terrain(true);
        let choose = |u: &Unit, e: &Unit, d: &UnitData, m: &MapInfo| {
            counterattack(d, m, u, &kind, &[&building, e], &[], None)
        };
        assert_eq!(choose(&attacker, &enemy, &data, &map), Some(3));
        assert_eq!(choose(&attacker, &enemy, &data, &terrain(false)), None);
        attacker.orders.push(attacker.orders[0].clone());
        assert_eq!(choose(&attacker, &enemy, &data, &map), None);
        attacker.orders.pop();
        enemy.x = 4.9;
        assert_eq!(choose(&attacker, &enemy, &data, &map), None);
        // A small melee range difference must not cause a chase.
        enemy.x = 5.05;
        data.units.get_mut(&3).unwrap().ground_range = 0.2;
        assert_eq!(choose(&attacker, &enemy, &data, &map), None);
    }
    #[test]
    fn detachment_keeps_structure_attackers_and_uses_existing_cover() {
        let attacker = |tag, x, target| Unit {
            tag,
            kind: 1,
            x,
            y: 4.,
            health: 90.,
            radius: 0.5,
            orders: vec![Order {
                ability: ATTACK,
                target,
                point: None,
            }],
            ..Unit::default()
        };
        let building = Unit {
            tag: 10,
            kind: 2,
            x: 4.,
            y: 5.,
            radius: 1.,
            health: 240.,
            ..Unit::default()
        };
        let defender = Unit {
            tag: 11,
            kind: 3,
            x: 8.8,
            y: 4.,
            radius: 0.375,
            health: 45.,
            ..Unit::default()
        };
        let mut world = World {
            allies: [
                (3, attacker(3, 4.1, 10)),
                (2, attacker(2, 4.1, 10)),
                (1, attacker(1, 4., 10)),
            ]
            .into(),
            enemies: [(10, building), (11, defender)].into(),
            ..World::default()
        };
        let data = UnitData {
            units: [
                (
                    1,
                    UnitType {
                        ground_range: 0.1,
                        movement_speed: 3.15,
                        ..UnitType::default()
                    },
                ),
                (
                    2,
                    UnitType {
                        structure: true,
                        ..UnitType::default()
                    },
                ),
                (
                    3,
                    UnitType {
                        ground_range: 5.,
                        ..UnitType::default()
                    },
                ),
            ]
            .into(),
        };
        let map = terrain(true);
        let responders = |world: &World, directive| {
            plan_frame(
                &FramePerception::new(world),
                &data,
                &map,
                &[3, 1, 2],
                directive,
            )
            .into_iter()
            .filter(|p| p.order.target == 11)
            .flat_map(|p| p.tags)
            .collect::<Vec<_>>()
        };
        assert_eq!(responders(&world, Directive::Assault), [1, 2, 3]);
        assert_eq!(responders(&world, Directive::Detachment), [2]);

        world.allies.get_mut(&2).unwrap().orders[0].target = 11;
        assert!(responders(&world, Directive::Detachment).is_empty());
        assert!(
            !plan_frame(
                &FramePerception::new(&world),
                &data,
                &map,
                &[1, 2, 3],
                Directive::Detachment
            )
            .iter()
            .any(|p| p.tags.contains(&2))
        );

        // A confirmed-dead or faraway external attacker cannot cover the local threat.
        world.allies.get_mut(&2).unwrap().orders[0].target = 10;
        world.allies.insert(4, attacker(4, 4.5, 11));
        assert!(responders(&world, Directive::Detachment).is_empty());
        world.dead_units.push(4);
        assert_eq!(responders(&world, Directive::Detachment), [2]);
        world.dead_units.clear();
        world.allies.get_mut(&4).unwrap().x = 1.;
        assert_eq!(responders(&world, Directive::Detachment), [2]);

        // Ordinary in-range focus already provides a response.
        world.allies.get_mut(&1).unwrap().x = 8.1;
        assert_eq!(responders(&world, Directive::Detachment), [1]);
    }
}

#[cfg(test)]
mod raid_tests {
    use super::*;
    use crate::world::Weapon;

    fn unit(tag: u64, kind: u32) -> Unit {
        Unit {
            tag,
            kind,
            health: 40.,
            progress: 1.,
            ..Default::default()
        }
    }

    #[test]
    fn workers_only_draw_melee_off_an_active_unarmed_hall_in_numbers() {
        let mut world = World::default();
        let mut data = UnitData::default();
        let mut hall = unit(10, 59);
        let first = unit(11, 84);
        let mut second = unit(12, 84);
        data.units.insert(
            59,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        assert!(defer_hall_focus(&world, &data, &hall, &[&first, &second]));
        assert!(!defer_hall_focus(&world, &data, &hall, &[&first]));
        second.x = crate::perception::MINERAL_RADIUS as f32 + 1.;
        assert!(!defer_hall_focus(&world, &data, &hall, &[&first, &second]));
        second.x = 0.;
        world.dead_units.push(second.tag);
        assert!(!defer_hall_focus(&world, &data, &hall, &[&first, &second]));
        world.dead_units.clear();
        hall.progress = 0.9;
        assert!(!defer_hall_focus(&world, &data, &hall, &[&first, &second]));
        hall.progress = 1.;
        data.units
            .get_mut(&59)
            .unwrap()
            .weapons
            .push(Weapon::default());
        assert!(!defer_hall_focus(&world, &data, &hall, &[&first, &second]));
    }

    #[test]
    fn approaching_defenders_leave_auto_attack_free_to_choose_during_construction() {
        let mut world = World::default();
        let mut data = UnitData::default();
        data.units.insert(
            86,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            105,
            UnitType {
                movement_speed: 3.,
                ground_range: 0.1,
                weapons: vec![Weapon {
                    damage: 5.,
                    attacks: 1,
                    target_type: 1,
                    range: 0.1,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        let mut hall = unit(10, 86);
        data.units.insert(
            74,
            UnitType {
                ground_range: 6.,
                movement_speed: 3.,
                ..Default::default()
            },
        );
        hall.x = 8.;
        hall.radius = 2.5;
        hall.progress = 0.8;
        world.enemies.insert(10, hall);
        let mut raider = unit(1, 105);
        raider.x = 5.;
        raider.radius = 0.5;
        raider.orders.push(Order {
            ability: ATTACK,
            point: Some((14., 0.)),
            ..Default::default()
        });
        world.allies.insert(1, raider);
        let map = super::assault_tests::terrain(true);
        let aims_at_hall = |world: &World| {
            plan(world, &data, &map, &[1])
                .iter()
                .any(|p| p.order.target == 10)
        };
        assert!(aims_at_hall(&world));
        let mut guard = unit(2, 105);
        guard.x = 12.;
        world.enemies.insert(2, guard);
        assert!(!aims_at_hall(&world));
        world.dead_units.push(2);
        assert!(aims_at_hall(&world));
        world.dead_units.clear();
        world.enemies.get_mut(&2).unwrap().flying = true;
        assert!(aims_at_hall(&world));
        world.enemies.get_mut(&2).unwrap().flying = false;
        world.enemies.get_mut(&2).unwrap().kind = 74;
        assert!(aims_at_hall(&world), "ranged guards can stand off");
        world.enemies.get_mut(&2).unwrap().kind = 105;
        world.enemies.get_mut(&10).unwrap().progress = 1.;
        assert!(
            aims_at_hall(&world),
            "keep pressure on a completed empty base"
        );
        world.enemies.get_mut(&10).unwrap().progress = 0.8;
        world.enemies.get_mut(&10).unwrap().health = 1.;
        assert!(aims_at_hall(&world));
    }

    #[test]
    fn only_mobile_melee_defers_and_a_lethal_volley_still_finishes() {
        let mut data = UnitData::default();
        let mut hall = unit(10, 59);
        data.units.insert(
            59,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        let ling = unit(1, 105);
        let marine = unit(2, 48);
        for (kind, range) in [(105, 0.1), (48, 5.)] {
            data.units.insert(
                kind,
                UnitType {
                    ground_range: range,
                    movement_speed: 3.,
                    weapons: vec![Weapon {
                        damage: 5.,
                        attacks: 1,
                        target_type: 1,
                        range,
                        ..Default::default()
                    }],
                    ..Default::default()
                },
            );
        }
        let squad = [(&ling, &data.units[&105]), (&marine, &data.units[&48])];
        let fire = |hall: &Unit, line: bool| {
            focus(
                &data,
                [hall].into_iter(),
                &squad,
                &BlastPriority::default(),
                &Default::default(),
                |_| line,
            )
            .map(|target| target.ready.into_iter().map(|u| u.tag).collect::<Vec<_>>())
            .unwrap_or_default()
        };
        assert_eq!(fire(&hall, false), [1, 2]);
        assert_eq!(fire(&hall, true), [2]);
        assert!(
            focus(
                &data,
                [&hall].into_iter(),
                &squad[..1],
                &BlastPriority::default(),
                &Default::default(),
                |_| true
            )
            .is_none()
        );
        hall.health = 10.;
        assert_eq!(fire(&hall, true), [1, 2]);
        hall.shield = 5.;
        assert_eq!(fire(&hall, true), [2]);
    }
}
