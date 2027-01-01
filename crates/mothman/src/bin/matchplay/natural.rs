//! A model can nominate the next base. Eligibility and spending remain
//! with the opening controller and the ordinary producer ledger.
use mothman::local::goals::{Census, Inference};
#[cfg(test)]
use mothman::local::horizon::expansion_seconds;
use mothman::{
    economy::Resources,
    world::{Unit, UnitData, World},
};
use serde::Serialize;

#[derive(Clone, Copy, PartialEq, Debug, Serialize)]
pub enum Action {
    Wait,
    Save,
    DeferBasic,
    Build,
}

// A saturated first base can spend every mineral on routine production.
// Keep training the opening army and its support before making room for growth.
fn can_defer_basic(c: Census, sites: u32, cost: u32, support_ready: bool) -> bool {
    c.bases == 1 && sites > c.bases && c.friendly_value >= f64::from(cost) && support_ready
}

// Only defer routine production. Keep replacements and the first defenders.
pub fn may_save(
    eligible: bool,
    funded: bool,
    within_window: bool,
    defended: bool,
    committed: bool,
) -> bool {
    eligible && !funded && within_window && defended && !committed
}

fn within_window(missing: u32, rate: f64, seconds: f64) -> bool {
    rate.is_finite()
        && rate > 0.
        && seconds.is_finite()
        && f64::from(missing) / rate.max(4.) <= seconds
}

#[cfg(test)]
pub use mothman::economy::may_extend;
pub use mothman::economy::{allow_natural, expansion_staff};

// A gap in visibility does not restore an undefended mineral line.
// Current threats also veto building independently of this memory.
pub fn awaiting_defense(previous: bool, combatant: bool, defended: bool) -> bool {
    !defended && (previous || combatant)
}

pub fn release_claim(
    matching_error: bool,
    builder_dead: bool,
    pending: bool,
    complete: bool,
) -> bool {
    !pending && !complete && (matching_error || builder_dead)
}

// Forecast the jobs available when a new worker would finish. A launched
// wave still needs reinforcements, so keep its original one-round limit.
pub(super) fn prepare_workers(
    world: &World,
    data: &mothman::world::UnitData,
    frame: &mut super::macro_plan::Frame,
    post_wave: bool,
) {
    use mothman::economy::WorkerRace;
    let Some(hall) = &frame.natural else { return };
    let halls = hall.completed_count();
    let post_opening_midgame = frame.early_midgame && frame.book_order.is_none();
    let zerg_midgame_expand = frame.race == WorkerRace::Zerg
        && post_opening_midgame
        && halls >= 2
        && !post_wave
        && hall.observed_pending();
    if halls == 0
        || (post_wave && halls < 2)
        || (frame.race == WorkerRace::Zerg && !zerg_midgame_expand)
    {
        return;
    }
    let has_defender = frame.combat.completed_units() > 0
        || frame
            .advanced
            .as_ref()
            .is_some_and(|a| a.completed_units() > 0)
        || frame
            .support
            .as_ref()
            .is_some_and(|s| s.unit.completed_units() > 0)
        || world.allies.values().any(|u| {
            u.health > 0.
                && u.progress >= 1.
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && !mothman::perception::worker(u)
                && data
                    .units
                    .get(&u.kind)
                    .is_some_and(|k| !k.structure && (k.ground_range > 0. || k.air_range > 0.))
        });
    if !hall.observed_pending() {
        // On a calm saturated 2-base Protoss economy (38 Probes across 2 Nexuses + 2 gases)
        // approaching 3rd Nexus, allow up to +6 overflow pre-train Probes (cap 44) so both
        // Nexuses stay active during 4:00-4:45 instead of sitting 100% idle for 30+s (#791).
        // Post-opening calm 2-base Terran similarly gets +4 overflow SCVs (cap 42) before 3rd CC.
        let calm_two_base = halls == 2
            && !post_wave
            && has_defender
            && frame.workers.workers_including_orders() + 4 >= frame.workers_wanted
            && !frame.worker_raid
            && !frame.threatened
            && !frame.shelter
            && !frame.prefer_army;
        if calm_two_base && frame.race == WorkerRace::Protoss && frame.workers_wanted < 44 {
            frame.workers_wanted = (frame.workers_wanted + 6).min(44);
        } else if calm_two_base
            && post_opening_midgame
            && frame.race == WorkerRace::Terran
            && frame.workers_wanted < 42
        {
            frame.workers_wanted = (frame.workers_wanted + 4).min(42);
        }
        return;
    }
    frame.workers_wanted += if post_wave {
        // Only pretrain workers that fit in smaller gaps than a
        // reinforcement. An equal-sized worker displaces a whole unit.
        if frame.workers.price().supply_halves >= frame.combat.price().supply_halves {
            return;
        }
        incoming_jobs(world, hall.kind(), 0., halls, false, false).min(halls)
    } else {
        // Calm macro opening books with Gateway/Barracks already completed pre-train natural
        // workers instead of stalling Nexus #1 / CC #1 idle for 40s until a Zealot/Marine finishes (#791).
        let safe_macro_book = frame.book_order.is_some() && frame.sites > 0;
        if (!has_defender && !safe_macro_book)
            || frame.worker_raid
            || frame.threatened
            || frame.shelter
            || ((zerg_midgame_expand || (post_opening_midgame && halls >= 2)) && frame.prefer_army)
        {
            return;
        }
        let advance = if frame.race == WorkerRace::Zerg {
            0.0
        } else {
            let Some(worker) = data.units.get(&frame.race.worker_type()) else {
                return;
            };
            let Some(base) = data.units.get(&hall.kind()) else {
                return;
            };
            if [base.build_loops, worker.build_loops]
                .iter()
                .any(|t| !t.is_finite() || *t <= 0.)
            {
                return;
            }
            worker.build_loops / base.build_loops
        };
        incoming_jobs(
            world,
            hall.kind(),
            advance,
            halls,
            post_opening_midgame,
            frame.race == WorkerRace::Zerg,
        )
    };
}

pub(super) const BASE_RADIUS: f32 = 14.5;

// Supply and jobs must both come from a real, surviving foundation.
pub(super) fn foundations(world: &World, kind: u32) -> impl Iterator<Item = (f32, bool)> {
    world
        .allies
        .values()
        .filter(move |u| {
            u.kind == kind
                && (0.0..1.0).contains(&u.progress)
                && u.health > 0.
                && !u.flying
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
        })
        .map(|u| {
            let threatened = world.enemies.values().any(|enemy| {
                enemy.health > 0.
                    && !enemy.hallucination
                    && (u.x - enemy.x).hypot(u.y - enemy.y) <= BASE_RADIUS
            });
            (u.progress, threatened)
        })
}

// Release expansion headroom gradually as construction progresses.
// Post-opening 3rd/4th+ bases unlock full 16-worker mineral line pre-saturation
// (capped downstream by `hire_target()` / `MacroMeta`'s learned worker target).
fn incoming_jobs(
    world: &World,
    kind: u32,
    advance: f32,
    completed_bases: u32,
    post_opening_midgame: bool,
    is_zerg: bool,
) -> u32 {
    use mothman::economy::{IDEAL_MINERAL_LINE_WORKERS, constructing_expansion_worker_headroom};
    if post_opening_midgame && completed_bases >= 2 {
        foundations(world, kind)
            .filter(|(_, threatened)| !threatened)
            .map(|(progress, _)| {
                constructing_expansion_worker_headroom(
                    progress,
                    advance,
                    completed_bases,
                    true,
                    is_zerg,
                )
            })
            .sum::<u32>()
            .min(2 * IDEAL_MINERAL_LINE_WORKERS)
    } else {
        foundations(world, kind)
            .filter(|(_, threatened)| !threatened)
            .map(|(progress, _)| {
                constructing_expansion_worker_headroom(
                    progress,
                    advance,
                    completed_bases,
                    false,
                    is_zerg,
                )
            })
            .max()
            .unwrap_or(0)
    }
}

pub(super) const CONFIRM_LOOPS: u32 = 24;
// If a builder is killed en route, avoid feeding the same unseen threat.
const LOST_BUILDER_LOOPS: u32 = 224;

// Cap `Action::Save` stall duration for base >= 3 so continuous mid-game pressure
// never permanently starves upgrades or extra Gateways while waiting for 400m (#668).
const SAVE_THIRD_PLUS_MAX_LOOPS: u32 = 1008; // 45s at Faster
const SAVE_THIRD_PLUS_COOLDOWN_LOOPS: u32 = 448; // 20s recovery window

#[derive(Default)]
pub struct Planner {
    last_damage: std::collections::BTreeMap<u64, u32>,
    builder: Option<u64>,
    retry_after: u32,
    consecutive_failures: u32,
    exposed: bool,
    save_started: Option<(u32, u32)>,
    save_cooldown_until: u32,
    pub last: Option<Advice>,
}

#[derive(Serialize)]
pub struct Advice {
    pub tick: u32,
    pub observed_race: String,
    pub believed_army: f64,
    pub early_aggression: f64,
    pub estimated_bases: f64,
    pub estimated_army: f64,
    pub visible_weighted: f64,
    pub retained_weighted: f64,
    pub flow: [f64; 6],
    #[serde(skip_serializing_if = "Option::is_none")]
    pub shadow_prices: Option<[f64; 5]>,
    pub reserve_seconds: f64,
    pub mineral_rate: f64,
    pub action: Action,
    pub awaiting_defense: bool,
}

/// A last mining base taking damage inside an active emplacement's reach
/// needs a successor before the workers lose their drop-off point.
pub fn under_siege(world: &World, before: &World, data: &mothman::world::UnitData) -> bool {
    let Some(hall) = mothman::local::building::home_hall(world) else {
        return false;
    };
    before
        .allies
        .get(&hall.tag)
        .is_some_and(|old| old.health + old.shield > hall.health + hall.shield)
        && world.enemies.values().any(|gun| {
            !gun.hallucination
                && !world.dead_units.contains(&gun.tag)
                && mothman::perception::enemy_visible(world, gun)
                && mothman::defense::fort::active(gun, data)
                && mothman::defense::in_reach(gun, &data.units[&gun.kind], hall)
        })
}

pub(super) fn losing_site(world: &World, data: &UnitData, hall: &Unit, advance: f32) -> bool {
    use mothman::{
        defense::{fort, in_reach},
        engagement::can_finish_site,
        perception::enemy_visible,
    };
    let active = |u: &Unit| {
        u.health > 0.
            && !u.hallucination
            && !u.lifted()
            && u.progress >= 1.
            && !world.dead_units.contains(&u.tag)
    };
    let mut attackers: Vec<_> = world
        .enemies
        .values()
        .filter(|e| {
            active(e)
                && enemy_visible(world, e)
                && data.units.get(&e.kind).is_some_and(|k| {
                    (!k.structure || fort::active(e, data)) && in_reach(e, k, hall)
                })
        })
        .collect();
    // Give nearby defenders, including builders, immediate fire in the
    // estimate even if they would have to approach first.
    let mut defenders: Vec<_> = world
        .allies
        .values()
        .filter(|u| {
            active(u)
                && (u.x - hall.x).hypot(u.y - hall.y) <= BASE_RADIUS
                && data
                    .units
                    .get(&u.kind)
                    .is_some_and(|k| !k.weapons.is_empty())
        })
        .collect();
    // A completed hall cannot outlast an attacker no defender can
    // shoot. In particular, nearby miners do not provide air cover.
    if hall.progress >= 1.
        && attackers.iter().any(|a| {
            !defenders
                .iter()
                .any(|d| data.units[&d.kind].weapons.iter().any(|w| w.targets(a)))
        })
    {
        return true;
    }
    attackers.sort_unstable_by_key(|u| u.tag);
    defenders.sort_unstable_by_key(|u| u.tag);
    can_finish_site(&attackers, &defenders, hall, data, Some(advance * 16.)) == Some(true)
}

impl Planner {
    /// Recover the investment when recent damage would kill an unfinished
    /// expansion within a few observations. Never cancel a town hall upgrade.
    pub fn salvage(
        &mut self,
        world: &World,
        before: &World,
        data: &UnitData,
        out: &mut Vec<mothman::scheduler::Candidate>,
    ) {
        // A worker can die and take vision of the attackers with it.
        // Require two separate drops in our own health bar within about a second.
        self.last_damage
            .retain(|_, tick| world.tick.saturating_sub(*tick) <= CONFIRM_LOOPS);
        let mut at_risk = Vec::new();
        for hall in world.allies.values().filter(|u| {
            matches!(u.kind, 18 | 59 | 86)
                && u.progress < 1.
                && mothman::perception::town_hall(u, world)
        }) {
            let Some(old) = before.allies.get(&hall.tag) else {
                continue;
            };
            let life = hall.health + hall.shield;
            let loss = old.health + old.shield - life;
            let maximum = hall.health_max + hall.shield_max;
            // A foundation has initial HP even if the builder dies before
            // progress advances. Keep the damage test meaningful at that point.
            let expected = maximum * hall.progress.max(0.1);
            if loss <= 0. {
                continue;
            }
            let Some(tick) = self.last_damage.insert(hall.tag, world.tick) else {
                continue;
            };
            if tick >= world.tick || life * 2. > expected {
                continue;
            }
            // A finished hall cannot be refunded. Reuse the offensive site
            // estimate on the last approach to completion under sustained fire.
            let advance = (hall.progress - old.progress)
                / world.tick.saturating_sub(before.tick).max(1) as f32;
            if life <= 4. * loss
                || (tick == before.tick
                    && advance * CONFIRM_LOOPS as f32 >= 1. - hall.progress
                    && losing_site(world, data, hall, advance))
            {
                at_risk.push(hall.tag);
            }
        }
        if !at_risk.is_empty()
            && world
                .allies
                .values()
                .any(|u| u.progress >= 1. && mothman::perception::town_hall(u, world))
        {
            at_risk.sort_unstable();
            for tag in at_risk {
                out.push(mothman::scheduler::Candidate {
                    source: super::SUPPORT,
                    intent: mothman::arbitration::Intent::Escape,
                    ability: 314,
                    tags: vec![tag],
                    target: mothman::actions::Target::None,
                    value: 1,
                    events: std::num::NonZeroU32::MIN,
                });
            }
        }
    }

    pub fn replace(
        &mut self,
        world: &World,
        frame: &super::macro_plan::Frame,
        bank: Resources,
    ) -> Action {
        let Some(site) = &frame.natural else {
            return Action::Wait;
        };
        if !self.waiting(
            world,
            site.ability(),
            site.observed_pending(),
            site.goal_already_complete(),
        ) && bank.minerals >= site.price().minerals + frame.combat.price().minerals
            && site.open_slots().next().is_some()
        {
            Action::Build
        } else {
            Action::Wait
        }
    }

    pub fn accepted(&mut self, builder: u64, tick: u32) {
        self.builder = Some(builder);
        self.retry_after = tick.saturating_add(CONFIRM_LOOPS);
    }

    fn waiting(&mut self, world: &World, ability: u32, pending: bool, complete: bool) -> bool {
        // A live build order or foundation owns the claim. Once it
        // disappears, a completion or cancellation must not lock future sites.
        if pending {
            self.retry_after = world.tick.saturating_add(CONFIRM_LOOPS);
            self.consecutive_failures = 0;
        } else if complete {
            self.builder = None;
            self.consecutive_failures = 0;
        } else if world.tick >= self.retry_after {
            self.builder = None;
        }
        if let Some(tag) = self.builder {
            let failed = world.action_errors.iter().any(|e| {
                e.unit_tag == Some(tag)
                    && e.ability == Some(u64::from(ability))
                    && e.result.is_some_and(|r| !r.accepted())
            });
            if release_claim(failed, world.dead_units.contains(&tag), pending, complete) {
                self.builder = None;
                let dead = world.dead_units.contains(&tag);
                if failed {
                    self.consecutive_failures = self.consecutive_failures.saturating_add(1);
                }
                let delay = if dead || self.consecutive_failures >= 2 {
                    LOST_BUILDER_LOOPS
                } else {
                    CONFIRM_LOOPS
                };
                self.retry_after = world.tick.saturating_add(delay);
            }
        }
        self.builder.is_some() || world.tick < self.retry_after || complete || pending
    }

    pub fn observe(
        &mut self,
        world: &World,
        c: Census,
        frame: &super::macro_plan::Frame,
        bank: Resources,
        hidden: u32,
        recommendation: Option<&(Inference, f64)>,
    ) -> Result<Action, &'static str> {
        let Some(site) = &frame.natural else {
            return Ok(Action::Wait);
        };
        if self.waiting(
            world,
            site.ability(),
            site.observed_pending(),
            site.goal_already_complete(),
        ) {
            return Ok(Action::Wait);
        }
        let cost = site.price().minerals;
        let hire_cap = frame.hire_target();
        let inc = mothman::local::income::observe(world, frame.race);
        let (effective_demand, _ext_needed, staffed_gate) =
            mothman::economy::compute_expansion_staffing(
                c.bases,
                c.workers,
                frame.workers_wanted,
                hidden,
                hire_cap,
                frame.early_midgame,
                inc.active_mining_bases,
                inc.depleted_bases,
                frame.learned_base_target,
                frame.rush.is_some(),
                bank.minerals,
                c.friendly_supply > 0.,
                frame.threatened,
                frame.opening.is_some(),
            );
        let staffed = staffed_gate && c.bases == site.completed_count();
        if recommendation.is_some() {
            self.exposed = awaiting_defense(self.exposed, c.home_combatant, c.friendly_supply > 0.);
        }
        let safe = c.home_enemy_supply == 0. && c.home_enemy_value == 0. && !self.exposed;
        let available = site.open_slots().next().is_some();
        let ready = frame.sites > 0;
        let eligible = staffed && safe && available && ready;
        let mut action = if allow_natural(staffed, safe, available, ready, bank.minerals, cost) {
            Action::Build
        } else {
            Action::Wait
        };
        if let Some((inference, rate)) = recommendation {
            let seconds = inference.expansion_seconds(frame.race);
            if !seconds.is_finite() || !rate.is_finite() || *rate < 0. {
                return Err("invalid expansion forecast");
            }
            if may_save(
                eligible,
                bank.minerals >= cost,
                within_window(cost.saturating_sub(bank.minerals), *rate, seconds),
                frame.combat.completed_units() > 0,
                frame.opening.is_some(),
            ) {
                action = Action::Save;
            }
            self.last = Some(Advice {
                tick: world.tick,
                observed_race: format!("{:?}", inference.obs.enemy_race),
                believed_army: inference.believed_army,
                early_aggression: inference.obs.early_aggression,
                estimated_bases: inference.prediction.bases,
                estimated_army: inference.prediction.army_unweighted_p50,
                visible_weighted: inference.obs.visible_weighted_army,
                retained_weighted: inference.obs.retained_weighted_army,
                flow: inference.flow,
                shadow_prices: inference.shadow_prices,
                reserve_seconds: seconds,
                mineral_rate: *rate,
                action,
                awaiting_defense: self.exposed,
            });
        } else if eligible
            && bank.minerals < cost
            && !frame.shelter
            && !frame.threatened
            && !frame.worker_raid
            && frame.opening.is_none()
            && mothman::local::income::observe(world, frame.race).mineral_workers > 0
        {
            // Continuous training can drain a fully staffed line
            // before the next base is affordable. Recheck safety and
            // staffing every frame. The ledger still buys urgent supply.
            // Once another production site costs at least the remaining
            // shortfall, save for the eligible base before adding capacity.
            let growing =
                frame.sites > c.bases && cost - bank.minerals <= frame.building.price().minerals;
            if c.bases > 1
                && c.friendly_value >= f64::from(cost)
                && (c.workers >= effective_demand || growing)
            {
                action = Action::Save;
            } else if can_defer_basic(
                c,
                frame.sites,
                cost,
                frame.support.as_ref().is_none_or(|p| p.committed()),
            ) {
                action = Action::DeferBasic;
            }
        }
        // Cap `Action::Save` stall duration on base >= 3 (~45s = 1008L) so continuous
        // mid-game pressure never permanently blocks upgrades/Gateways (`end#02`/`lad#15`, #668).
        if action == Action::Save && c.bases >= 2 {
            if world.tick < self.save_cooldown_until {
                action = Action::Wait;
                self.save_started = None;
            } else {
                let started = match self.save_started {
                    Some((bases, tick)) if bases == c.bases => tick,
                    _ => {
                        self.save_started = Some((c.bases, world.tick));
                        world.tick
                    }
                };
                if world.tick.saturating_sub(started) >= SAVE_THIRD_PLUS_MAX_LOOPS {
                    self.save_started = None;
                    self.save_cooldown_until =
                        world.tick.saturating_add(SAVE_THIRD_PLUS_COOLDOWN_LOOPS);
                    action = Action::Wait;
                }
            }
        } else {
            self.save_started = None;
        }
        Ok(action)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn growth_waits_for_an_army_and_the_first_support_order() {
        let mut c = Census {
            bases: 1,
            friendly_value: 400.,
            ..Default::default()
        };
        assert!(!can_defer_basic(c, 4, 400, false));
        assert!(!can_defer_basic(c, 1, 400, true));
        assert!(can_defer_basic(c, 4, 400, true));
        c.friendly_value = 350.;
        assert!(!can_defer_basic(c, 4, 400, true));
        c.bases = 2;
        assert!(!can_defer_basic(c, 4, 300, true));
    }

    #[test]
    fn salvage_requires_repeated_damage_to_a_foundation_and_a_surviving_base() {
        use mothman::world::Unit;
        let mut before = World::default();
        let base = Unit {
            tag: 1,
            kind: 18,
            health: 1500.,
            health_max: 1500.,
            progress: 1.,
            ..Default::default()
        };
        before.allies.insert(1, base.clone());
        before.allies.insert(
            2,
            Unit {
                tag: 2,
                health: 160.,
                progress: 0.4,
                ..base
            },
        );
        let mut now = before.clone();
        now.tick = 8;
        now.allies.get_mut(&2).unwrap().health = 100.;
        let count = |world: &World| {
            let mut out = vec![];
            let mut planner = Planner::default();
            let mut initial = before.clone();
            initial.allies.get_mut(&2).unwrap().health = 220.;
            planner.salvage(&before, &initial, &Default::default(), &mut out);
            assert!(out.is_empty());
            planner.salvage(world, &before, &Default::default(), &mut out);
            for command in &out {
                assert_eq!(command.tags, [2]);
                assert_eq!(command.ability, 314);
            }
            out.len()
        };
        for kind in [18, 59, 86, 100, 101, 130, 132, 21] {
            now.allies.get_mut(&2).unwrap().kind = kind;
            assert_eq!(count(&now), usize::from(matches!(kind, 18 | 59 | 86)));
        }
        let foundation = now.allies.get_mut(&2).unwrap();
        foundation.kind = 59;
        foundation.shield = 50.;
        assert_eq!(count(&now), 0);
        now.allies.get_mut(&2).unwrap().shield = 0.;
        for progress in [0.1, 1.] {
            now.allies.get_mut(&2).unwrap().progress = progress;
            assert_eq!(count(&now), 0);
        }
        now.allies.get_mut(&2).unwrap().progress = 0.01;
        now.allies.get_mut(&2).unwrap().health = 28.;
        assert_eq!(count(&now), 1);
        now.tick = 32;
        assert_eq!(count(&now), 0);
        now.tick = 8;
        now.allies.remove(&1);
        assert_eq!(count(&now), 0);
    }

    #[test]
    fn salvage_checks_survival_past_completion_only_under_continuous_fire() {
        use mothman::world::{Unit, UnitData, UnitType, Weapon};
        let mut data = UnitData::default();
        data.units.insert(18, UnitType::default());
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.,
                weapons: vec![Weapon {
                    target_type: 1,
                    damage: 10.,
                    speed: 1.,
                    attacks: 1,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        let soldier = |tag| Unit {
            tag,
            kind: 48,
            health: 50.,
            progress: 1.,
            ..Default::default()
        };
        let state = |tick, progress, health| {
            let mut w = World {
                tick,
                ..World::default()
            };
            let base = Unit {
                tag: 1,
                kind: 18,
                health: 1500.,
                health_max: 1500.,
                progress: 1.,
                ..Default::default()
            };
            w.allies.insert(1, base.clone());
            w.allies.insert(
                2,
                Unit {
                    tag: 2,
                    progress,
                    health,
                    ..base
                },
            );
            w.enemies.insert(3, soldier(3));
            w.enemies.insert(4, soldier(4));
            w.allies.insert(5, soldier(5));
            w
        };
        let cancel = |frames: &[World]| {
            let mut planner = Planner::default();
            let mut out = vec![];
            for pair in frames.windows(2) {
                planner.salvage(&pair[1], &pair[0], &data, &mut out);
            }
            out.len()
        };
        // Four more drops would leave the structure alive, but continued
        // losses would destroy it just after the refund becomes unavailable.
        let under_fire = |start: f32, hp: f32| {
            [
                state(4, start, hp),
                state(8, start + 0.002, hp - 20.),
                state(12, start + 0.004, hp - 40.),
            ]
        };
        assert_eq!(cancel(&under_fire(0.99, 200.)), 1);
        assert_eq!(cancel(&under_fire(0.8, 200.)), 0);
        assert_eq!(cancel(&under_fire(0.99, 300.)), 0);
        assert_eq!(cancel(&under_fire(0.996, 200.)), 0);
        let mut safe = under_fire(0.99, 200.);
        safe[2].allies.insert(6, soldier(6));
        assert_eq!(cancel(&safe), 0);
        safe[2].allies.remove(&6);
        safe[2].enemies.get_mut(&3).unwrap().x = 20.;
        assert_eq!(cancel(&safe), 0);
        assert_eq!(
            cancel(&[
                state(4, 0.988, 200.),
                state(8, 0.990, 180.),
                state(12, 0.992, 182.),
                state(16, 0.994, 162.),
            ]),
            0
        );
    }

    #[test]
    fn replacement_needs_damage_and_a_live_weapon_in_reach() {
        use mothman::world::{Unit, UnitData, UnitType};
        let mut data = UnitData::default();
        data.units.insert(
            66,
            UnitType {
                structure: true,
                ground_range: 7.,
                ..Default::default()
            },
        );
        let mut before = World::default();
        let hall = Unit {
            tag: 1,
            kind: 59,
            health: 1000.,
            shield: 900.,
            radius: 2.5,
            progress: 1.,
            ..Default::default()
        };
        before.allies.insert(1, hall.clone());
        let mut now = World::default();
        now.allies.insert(1, hall);
        now.enemies.insert(
            2,
            Unit {
                tag: 2,
                kind: 66,
                x: 10.,
                health: 150.,
                powered: true,
                radius: 1.,
                progress: 1.,
                ..Default::default()
            },
        );
        assert!(!under_siege(&now, &before, &data));
        now.allies.get_mut(&1).unwrap().shield -= 20.;
        assert!(under_siege(&now, &before, &data));
        now.enemies.get_mut(&2).unwrap().progress = 0.8;
        assert!(!under_siege(&now, &before, &data));
        now.enemies.get_mut(&2).unwrap().progress = 1.;
        now.enemies.get_mut(&2).unwrap().powered = false;
        assert!(!under_siege(&now, &before, &data));
        now.enemies.get_mut(&2).unwrap().powered = true;
        now.enemies.get_mut(&2).unwrap().x = 12.;
        assert!(!under_siege(&now, &before, &data));
    }

    #[test]
    fn save_only_inside_a_live_window_and_never_interrupt_defense_or_an_opening() {
        for mask in 0u8..32 {
            assert_eq!(
                may_save(
                    mask & 1 != 0,
                    mask & 2 != 0,
                    mask & 4 != 0,
                    mask & 8 != 0,
                    mask & 16 != 0
                ),
                mask == 13
            );
        }
        assert!(within_window(120, 10., 12.));
        assert!(!within_window(121, 10., 12.));
        assert!(within_window(48, 1., 12.));
        for rate in [0., -1., f64::NAN, f64::INFINITY] {
            assert!(!within_window(1, rate, 12.));
        }
    }

    #[test]
    fn a_lull_cannot_open_an_undefended_expansion() {
        let mut prior = false;
        for (combatant, guarded, expected) in [
            (false, false, false),
            (true, false, true),
            (false, false, true),
            (true, false, true),
            (false, true, false),
            (false, false, false),
        ] {
            prior = awaiting_defense(prior, combatant, guarded);
            assert_eq!(prior, expected);
        }
    }

    #[test]
    fn shortfall_reacts_to_combat_then_releases_on_payment() {
        // Controlled 400-mineral base with one defended production site.
        // At 10 minerals per second a 100-mineral gap is inside the
        // normal window. An army spike should release it this same tick.
        let normal = [0.30, 0.16, 0.20, 0.14, 0.10, 0.10];
        let spike = [0.10, 0.05, 0.60, 0.05, 0.10, 0.10];
        let guard = |bank: u32, safe, flow: &[f64; 6]| {
            let horizon = expansion_seconds(false, 0.2, flow, 0.);
            let saving = may_save(
                safe,
                bank >= 400,
                within_window(400u32.saturating_sub(bank), 10., horizon),
                true,
                false,
            );
            let spending = allow_natural(true, safe, true, true, bank, 400);
            (saving, spending)
        };
        assert_eq!(guard(200, true, &normal), (false, false));
        assert_eq!(guard(300, true, &normal), (true, false));
        assert_eq!(guard(300, true, &spike), (false, false));
        assert_eq!(guard(399, false, &normal), (false, false));
        assert_eq!(guard(400, true, &normal), (false, true));
        assert_eq!(guard(400, false, &normal), (false, false));
    }

    #[test]
    fn only_a_matching_deferred_failure_reopens_an_unbuilt_site() {
        use mothman::actions::{ActionError, ActionResult};
        let mut p = Planner::default();
        p.accepted(7, 40);
        let mut w = World {
            tick: 40,
            ..Default::default()
        };
        w.action_errors.push(ActionError {
            unit_tag: Some(8),
            ability: Some(318),
            result: Some(ActionResult(208)),
        });
        assert!(p.waiting(&w, 318, false, false));
        w.action_errors[0].unit_tag = Some(7);
        assert!(p.waiting(&w, 319, false, false));
        assert_eq!(p.builder, Some(7));
        assert!(p.waiting(&w, 318, false, false));
        assert_eq!(p.builder, None);
        w.tick = 64;
        w.action_errors.clear();
        assert!(!p.waiting(&w, 318, false, false));
        p.accepted(9, 64);
        w.dead_units.push(9);
        assert!(p.waiting(&w, 318, true, false));
        assert_eq!(p.builder, Some(9));
        assert!(p.waiting(&w, 318, false, true));
    }

    #[test]
    fn a_dead_builder_delays_dispatch_beyond_the_normal_confirmation_gap() {
        let mut p = Planner::default();
        p.accepted(7, 40);
        let mut world = World {
            tick: 44,
            ..Default::default()
        };
        assert!(p.waiting(&world, 318, true, false));
        world.tick = 48;
        world.dead_units.push(7);
        assert!(p.waiting(&world, 318, false, false));
        world.dead_units.clear();
        world.tick += CONFIRM_LOOPS;
        assert!(p.waiting(&world, 318, false, false));
        world.tick = 48 + LOST_BUILDER_LOOPS;
        assert!(!p.waiting(&world, 318, false, false));

        // Repeated consecutive deferred failures back off for LOST_BUILDER_LOOPS.
        use mothman::actions::{ActionError, ActionResult};
        let mut p2 = Planner::default();
        let mut w2 = World {
            tick: 100,
            ..Default::default()
        };
        p2.accepted(11, 100);
        w2.action_errors.push(ActionError {
            unit_tag: Some(11),
            ability: Some(318),
            result: Some(ActionResult(208)),
        });
        assert!(p2.waiting(&w2, 318, false, false));
        w2.action_errors.clear();
        w2.tick = 100 + CONFIRM_LOOPS;
        assert!(!p2.waiting(&w2, 318, false, false));
        // Second consecutive failure backs off LOST_BUILDER_LOOPS.
        p2.accepted(12, w2.tick);
        w2.action_errors.push(ActionError {
            unit_tag: Some(12),
            ability: Some(318),
            result: Some(ActionResult(208)),
        });
        assert!(p2.waiting(&w2, 318, false, false));
        w2.action_errors.clear();
        w2.tick += CONFIRM_LOOPS;
        assert!(p2.waiting(&w2, 318, false, false));
        w2.tick += LOST_BUILDER_LOOPS - CONFIRM_LOOPS;
        assert!(!p2.waiting(&w2, 318, false, false));
    }

    #[test]
    fn completion_or_cancellation_reopens_the_next_expansion() {
        let mut w = World {
            tick: 40,
            ..Default::default()
        };
        let mut p = Planner::default();
        p.accepted(9, 40);
        assert!(p.waiting(&w, 318, false, false));
        w.tick = 200;
        assert!(p.waiting(&w, 318, true, false));
        w.tick = 204;
        assert!(p.waiting(&w, 318, false, false));
        w.tick = 224;
        assert!(!p.waiting(&w, 318, false, false));
        assert_eq!(p.builder, None);
        assert!(may_extend(true, false, false, 27, 27));
        assert!(!may_extend(true, false, false, 26, 27));
        assert!(!may_extend(true, true, false, 35, 27));
        assert!(!may_extend(true, false, true, 35, 27));
        assert!(!may_extend(false, false, false, 35, 27));
    }

    #[test]
    fn requires_income_permission_safety_and_a_real_builder() {
        for mask in 0..16 {
            for bank in [399, 400, u32::MAX] {
                assert_eq!(
                    allow_natural(
                        mask & 1 != 0,
                        mask & 2 != 0,
                        mask & 4 != 0,
                        mask & 8 != 0,
                        bank,
                        400
                    ),
                    mask == 15 && bank >= 400
                );
            }
        }
    }

    #[test]
    fn prepare_only_for_the_furthest_live_foundation() {
        let mut world = World::default();
        for (tag, progress) in [(1, 1.), (2, 0.5), (3, 0.25)] {
            world.allies.insert(
                tag,
                mothman::world::Unit {
                    tag,
                    kind: 59,
                    health: 100.,
                    progress,
                    ..Default::default()
                },
            );
        }
        assert_eq!(incoming_jobs(&world, 59, 0., 1, false, false), 4);
        assert_eq!(incoming_jobs(&world, 18, 0., 1, false, false), 0);
        world.dead_units.push(2);
        assert_eq!(incoming_jobs(&world, 59, 0., 1, false, false), 2);
        world.allies.get_mut(&3).unwrap().progress = 1.;
        assert_eq!(incoming_jobs(&world, 59, 0., 1, false, false), 0);
    }

    #[test]
    fn midgame_learned_base_target_never_bypasses_worker_staffing_or_rush_discipline() {
        // Under-staffed 2-base economy at 5:15 (22 workers vs 40 demand) must NOT bypass
        // expansion_staff(demand) even when learned_base_target > active_mining_bases (#484).
        let demand = 40u32;
        let workers = 22u32;
        let hire_target = 64u32;
        let active_mining_bases = 2u32;
        let depleted_bases = 0u32;
        let is_rush = false;
        let minerals = 450u32;
        let rush_ok = !is_rush || minerals >= 600;
        let sat_ok =
            active_mining_bases < 3 || workers >= active_mining_bases * 14 || minerals >= 550;
        let need_fresh_base = rush_ok && sat_ok && (depleted_bases > 0 || active_mining_bases < 4);
        let ext_needed = if need_fresh_base
            && (depleted_bases > 0 || (workers >= hire_target.saturating_sub(4) && workers >= 44))
        {
            expansion_staff(demand).min(hire_target.saturating_sub(4))
        } else {
            expansion_staff(demand)
        };
        assert_eq!(ext_needed, expansion_staff(demand));
        assert!(!may_extend(true, false, false, workers, ext_needed));

        // Saturated / depleted late-game economy (58 workers, 1 mined-out base, hire_target 60)
        // DOES relax ext_needed to hire_target - 4 so mined-out mains expand proactively.
        let late_ext = expansion_staff(68).min(60u32.saturating_sub(4));
        assert!(may_extend(true, false, false, 58, late_ext));
    }

    #[test]
    fn w21_planner_caps_third_plus_save_stall_duration_with_recovery_cooldown() {
        use mothman::economy::WorkerRace;
        use mothman::world::UnitType;
        let mut data = UnitData::default();
        for (kind, ab, m, g, food_req, food_prov, structure) in [
            (59, 880, 400, 0, 0.0, 15.0, true),
            (60, 881, 100, 0, 0.0, 8.0, true),
            (62, 883, 150, 0, 0.0, 0.0, true),
            (84, 1006, 50, 0, 1.0, 0.0, false),
            (73, 916, 100, 0, 2.0, 0.0, false),
        ] {
            data.units.insert(
                kind,
                UnitType {
                    ability: ab,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food_req,
                    food_provided: food_prov,
                    structure,
                    ..Default::default()
                },
            );
        }
        let mut world = World {
            tick: 10_000,
            minerals: 250,
            food_used: 60,
            food_cap: 90,
            ..Default::default()
        };
        for (tag, kind, x) in [
            (1, 59, 10.0),
            (2, 59, 35.0),
            (3, 59, 60.0),
            (4, 62, 14.0),
            (5, 62, 18.0),
            (6, 62, 22.0),
            (7, 62, 26.0),
        ] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x,
                    y: 10.0,
                    health: 1000.0,
                    progress: 1.0,
                    assigned_harvesters: if kind == 59 { 16 } else { 0 },
                    ..Default::default()
                },
            );
        }
        world.allies.insert(
            20,
            Unit {
                tag: 20,
                kind: 84,
                x: 11.0,
                y: 10.0,
                health: 40.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        world.neutral.insert(
            90,
            Unit {
                tag: 90,
                kind: 341,
                x: 8.0,
                y: 10.0,
                mineral_contents: 1500,
                ..Default::default()
            },
        );
        let structures = mothman::owm::EnemyStructureHistory::default();
        let frame = super::super::macro_plan::Frame::observe(
            &world,
            &data,
            WorkerRace::Protoss,
            false,
            true,
            0,
            &structures,
        )
        .unwrap();
        let c = Census {
            bases: 3,
            workers: 48,
            friendly_supply: 20.0,
            friendly_value: 1500.0,
            ..Default::default()
        };
        let bank = Resources {
            minerals: 250,
            ..Default::default()
        };
        let mut planner = Planner::default();
        // Initially requests Action::Save for Nexus #4.
        assert_eq!(
            planner.observe(&world, c, &frame, bank, 0, None).unwrap(),
            Action::Save
        );
        // After SAVE_THIRD_PLUS_MAX_LOOPS (1008L = 45s) without reaching 400m, drops to Wait
        // so upgrades/Gateways spend freely during the 448L recovery cooldown.
        world.tick = 10_000 + SAVE_THIRD_PLUS_MAX_LOOPS;
        assert_eq!(
            planner.observe(&world, c, &frame, bank, 0, None).unwrap(),
            Action::Wait
        );
        world.tick += 200;
        assert_eq!(
            planner.observe(&world, c, &frame, bank, 0, None).unwrap(),
            Action::Wait
        );
        // Once the 448L cooldown expires, saving can resume cleanly.
        world.tick = 10_000 + SAVE_THIRD_PLUS_MAX_LOOPS + SAVE_THIRD_PLUS_COOLDOWN_LOOPS;
        assert_eq!(
            planner.observe(&world, c, &frame, bank, 0, None).unwrap(),
            Action::Save
        );
    }

    #[test]
    fn w31_timing_two_base_38_worker_cap_does_not_deadlock_third_base_or_save() {
        use mothman::economy::WorkerRace;
        use mothman::world::UnitType;
        let mut data = UnitData::default();
        for (kind, ab, m, g, food_req, food_prov, structure) in [
            (59, 880, 400, 0, 0.0, 15.0, true),
            (60, 881, 100, 0, 0.0, 8.0, true),
            (62, 883, 150, 0, 0.0, 0.0, true),
            (84, 1006, 50, 0, 1.0, 0.0, false),
            (73, 916, 100, 0, 2.0, 0.0, false),
        ] {
            data.units.insert(
                kind,
                UnitType {
                    ability: ab,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food_req,
                    food_provided: food_prov,
                    structure,
                    ..Default::default()
                },
            );
        }
        let mut world = World {
            tick: 9_000, // 6:42, past TIMING_ATTACK_HOLD_THIRD_UNTIL
            minerals: 250,
            food_used: 70,
            food_cap: 90,
            ..Default::default()
        };
        for (tag, kind, x) in [(1, 59, 10.0), (2, 59, 35.0), (4, 62, 14.0), (5, 62, 18.0)] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x,
                    y: 10.0,
                    health: 1000.0,
                    progress: 1.0,
                    assigned_harvesters: if kind == 59 { 16 } else { 0 },
                    ..Default::default()
                },
            );
        }
        world.allies.insert(
            20,
            Unit {
                tag: 20,
                kind: 84,
                x: 11.0,
                y: 10.0,
                health: 40.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        world.neutral.insert(
            90,
            Unit {
                tag: 90,
                kind: 341,
                x: 8.0,
                y: 10.0,
                mineral_contents: 1500,
                ..Default::default()
            },
        );
        let structures = mothman::owm::EnemyStructureHistory::default();
        let mut frame = super::super::macro_plan::Frame::observe_with_handoff(
            &world,
            &data,
            WorkerRace::Protoss,
            false,
            true,
            0,
            &structures,
            true,
        )
        .unwrap();
        // 2 bases + 4 gases => demand = 44, while Timing learned worker cap = 38 (< 44 cliff).
        frame.workers_wanted = 44;
        frame.learned_worker_target = Some(38);
        frame.learned_eco_v6 = true;
        frame.learned_base_target = Some(3);
        let c = Census {
            bases: 2,
            workers: 38,
            friendly_supply: 24.0,
            friendly_value: 1600.0,
            ..Default::default()
        };
        let mut planner = Planner::default();
        assert_eq!(
            planner
                .observe(
                    &world,
                    c,
                    &frame,
                    Resources {
                        minerals: 250,
                        ..Default::default()
                    },
                    0,
                    None
                )
                .unwrap(),
            Action::Save,
            "2-base 38-worker Timing cap must enter Action::Save for 3rd Nexus"
        );
        assert_eq!(
            planner
                .observe(
                    &world,
                    c,
                    &frame,
                    Resources {
                        minerals: 400,
                        ..Default::default()
                    },
                    0,
                    None
                )
                .unwrap(),
            Action::Build,
            "2-base 38-worker Timing cap must build 3rd Nexus at 400m"
        );
    }

    #[test]
    fn w32_prepare_workers_recognizes_adept_or_stalker_without_zealot() {
        use mothman::economy::WorkerRace;
        use mothman::world::UnitType;
        let mut data = UnitData::default();
        for (kind, ab, m, g, food_req, food_prov, structure, build_loops, gr) in [
            (59, 880, 400, 0, 0.0, 15.0, true, 1600.0, 0.0),
            (60, 881, 100, 0, 0.0, 8.0, true, 400.0, 0.0),
            (62, 883, 150, 0, 0.0, 0.0, true, 1040.0, 0.0),
            (84, 1006, 50, 0, 1.0, 0.0, false, 272.0, 0.1),
            (73, 916, 100, 0, 2.0, 0.0, false, 608.0, 0.1),
            (311, 922, 100, 25, 2.0, 0.0, false, 608.0, 4.0),
        ] {
            data.units.insert(
                kind,
                UnitType {
                    ability: ab,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food_req,
                    food_provided: food_prov,
                    structure,
                    build_loops,
                    ground_range: gr,
                    ..Default::default()
                },
            );
        }
        let mut world = World {
            tick: 3_500,
            minerals: 100,
            food_used: 22,
            food_cap: 31,
            ..Default::default()
        };
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 59,
                x: 10.0,
                y: 10.0,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Natural Nexus #2 half-built (progress = 0.5)
        world.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 59,
                x: 35.0,
                y: 10.0,
                health: 500.0,
                progress: 0.5,
                ..Default::default()
            },
        );
        // Completed Adept (311), ZERO Zealots (73)!
        world.allies.insert(
            10,
            Unit {
                tag: 10,
                kind: 311,
                x: 20.0,
                y: 10.0,
                health: 70.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let structures = mothman::owm::EnemyStructureHistory::default();
        let mut frame = super::super::macro_plan::Frame::observe(
            &world,
            &data,
            WorkerRace::Protoss,
            false,
            true,
            0,
            &structures,
        )
        .unwrap();
        let before = frame.workers_wanted;
        prepare_workers(&world, &data, &mut frame, false);
        assert!(
            frame.workers_wanted > before,
            "completed Adept (no Zealot) must unlock natural worker pre-training: before={before} after={}",
            frame.workers_wanted
        );
    }

    #[test]
    fn w34_pre_expansion_oversaturation_scales_constructing_third_and_preserves_openings() {
        use mothman::economy::WorkerRace;
        use mothman::world::UnitType;
        let mut data = UnitData::default();
        for (kind, ab, m, g, food_req, food_prov, structure, build_loops, gr) in [
            (18, 318, 400, 0, 0.0, 15.0, true, 1600.0, 0.0),
            (19, 319, 100, 0, 0.0, 8.0, true, 400.0, 0.0),
            (21, 321, 150, 0, 0.0, 0.0, true, 1040.0, 0.0),
            (45, 524, 50, 0, 1.0, 0.0, false, 272.0, 0.1),
            (48, 560, 50, 0, 1.0, 0.0, false, 400.0, 5.0),
        ] {
            data.units.insert(
                kind,
                UnitType {
                    ability: ab,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food_req,
                    food_provided: food_prov,
                    structure,
                    build_loops,
                    ground_range: gr,
                    ..Default::default()
                },
            );
        }
        let mut world = World {
            tick: 7_200,
            minerals: 250,
            food_used: 52,
            food_cap: 78,
            ..Default::default()
        };
        // Two completed CCs with 16 mineral patches (32 mineral slots) + 3rd CC at 60% progress.
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 18,
                x: 10.0,
                y: 10.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        world.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 18,
                x: 40.0,
                y: 10.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        world.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 18,
                x: 70.0,
                y: 10.0,
                health: 900.0,
                progress: 0.60,
                ..Default::default()
            },
        );
        world.allies.insert(
            10,
            Unit {
                tag: 10,
                kind: 48,
                x: 20.0,
                y: 10.0,
                health: 45.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        for i in 0..8u64 {
            world.neutral.insert(
                100 + i,
                Unit {
                    tag: 100 + i,
                    kind: 341,
                    x: 4.0,
                    y: 7.0 + i as f32,
                    mineral_contents: 1500,
                    ..Default::default()
                },
            );
            world.neutral.insert(
                200 + i,
                Unit {
                    tag: 200 + i,
                    kind: 341,
                    x: 46.0,
                    y: 7.0 + i as f32,
                    mineral_contents: 1500,
                    ..Default::default()
                },
            );
        }
        let structures = mothman::owm::EnemyStructureHistory::default();

        // Post-opening (tick >= 6720): 3rd CC at 60% adds ~12 worker headroom (32 -> 44),
        // strictly capped by MacroMeta's learned_worker_target in hire_target().
        let mut mid = super::super::macro_plan::Frame::observe_with_handoff(
            &world,
            &data,
            WorkerRace::Terran,
            false,
            true,
            0,
            &structures,
            true,
        )
        .unwrap();
        assert_eq!(mid.workers_wanted, 32);
        mid.learned_worker_target = Some(58);
        mid.learned_eco_v6 = true;
        prepare_workers(&world, &data, &mut mid, false);
        assert!(
            mid.workers_wanted >= 43,
            "post-opening constructing 3rd CC at 60% should lift workers_wanted past 43, got {}",
            mid.workers_wanted
        );
        assert_eq!(mid.hire_target(), mid.workers_wanted.min(58));
        mid.learned_worker_target = Some(40);
        assert_eq!(
            mid.hire_target(),
            40,
            "hire_target must remain strictly capped by MacroMeta's learned worker target"
        );

        // Pre-5:00 opening (tick=4000, post_opening=false): preserves legacy 8-worker headroom (+6).
        world.tick = 4_000;
        let mut open = super::super::macro_plan::Frame::observe_with_handoff(
            &world,
            &data,
            WorkerRace::Terran,
            false,
            true,
            0,
            &structures,
            false,
        )
        .unwrap();
        prepare_workers(&world, &data, &mut open, false);
        assert_eq!(
            open.workers_wanted, 38,
            "pre-5:00 opening must keep exact legacy 8-worker headroom (+6 at 0.60+0.17)"
        );
    }
}
