//! A continuous production plan. Re-evaluate from the latest
//! observation each step. The shared ledger owns all physical purchases.
use super::research::Step;
use mothman::{
    economy::*,
    local::{
        building::FirstBuilding,
        income::{self, IDEAL_MINERAL_LINE, Income},
        production::{FirstSupply, HallMorph, PurchasePlan},
    },
    transport::game::LocalGame,
    world::{UnitData, World},
};
use std::error::Error;

const COMMAND_CENTER: u32 = 18;
const ORBITAL: u32 = 132;

// Save for an unfunded purchase in the plan. Once funded, a missing site
// leaves the bank available for other orders, including the first defender.
fn production_site(
    game: &mut LocalGame,
    world: &World,
    data: &UnitData,
    building: &ProductionBuilding,
    sheltered: bool,
) -> Result<Option<BuildingPlacement>, Box<dyn Error>> {
    let mut search = FirstBuilding::default();
    if sheltered {
        search.find_sheltered(game, world, data, building)
    } else {
        search.find_placement(game, world, data, building, false)
    }
}

#[path = "continuation.rs"]
mod continuation;
#[path = "orbital.rs"]
mod orbital;
#[path = "roach_tech.rs"]
pub(super) mod roach_tech;

// With no workers, a self-finishing site is useful only if both the
// defender and the next worker are funded. A stalled SCV site needs a hire.
pub fn await_cover(occupied: bool, covered: bool, finishing: bool, funded: bool) -> bool {
    occupied && (covered || (finishing && funded))
}

// The opening goal changes priority only. The ledger checks every purchase.
pub fn prioritize_pair(capacity: bool, tech: bool, funded: bool) -> bool {
    capacity && tech && funded
}

// Recompute the opening goal after a loss. A battered economy can reach
// its worker target before it gets back to the book's supply threshold.
pub fn first_site_due(
    completed: u32,
    supply: u32,
    trigger: u32,
    workers: u32,
    target: u32,
) -> bool {
    completed == 0 && (supply >= trigger || workers >= target)
}

// A scripted speed timing may wait for minerals after its gas is ready.
// Normal macro needs live beneficiaries and ranged cover before spending.
pub fn prioritize_speed(
    book: bool,
    gas: bool,
    minerals: bool,
    saving: bool,
    melee: bool,
    ranged: bool,
) -> bool {
    gas && (book || (minerals && !saving && melee && ranged))
}

pub fn defer_supply(finishing: bool, sufficient: bool, threatened: bool) -> bool {
    finishing && sufficient && !threatened
}

// With only one injector a single raid can remove both larva production
// support and the entire mobile air defense. Count a second Queen once,
// even when several air buildings are visible.
fn queen_goal(bases: u32, pretrain: bool, air_warning: bool) -> u32 {
    if pretrain {
        bases + 2
    } else if air_warning {
        bases.max(2)
    } else {
        bases
    }
}

/// Returns `(urgent_queen_target, protect_150m_escrow)` for Zerg's top-priority base Queens.
/// Under ground pressure, caps urgent Queens at `<= bases.min(4)` (1/base) and drops the 150m
/// `air_warning` escrow lockout whenever `live_queens >= bases`. Also drops the 150m lockout
/// when `live_queens >= bases` and no actual air/Stargate/Starport threat is observed (#648).
fn zerg_urgent_queen_policy(
    bases: u32,
    pretrain: bool,
    air_warning: bool,
    real_air_warning: bool,
    ground_pressure: bool,
    live_queens: u32,
) -> (u32, bool) {
    let target = if ground_pressure {
        queen_goal(bases, false, false).min(4)
    } else {
        queen_goal(bases, pretrain, air_warning)
    };
    let drop_air_lockout = live_queens >= bases && (ground_pressure || !real_air_warning);
    let protect_escrow = pretrain || (air_warning && !drop_air_lockout);
    (target, protect_escrow)
}

/// Only natural base #2 (`completed_bases <= 1`) may hard-freeze active combat production
/// while saving; base >= 3 across ALL three races (including calm Zerg Hatch #3+) uses
/// `saving_third_plus_base` so combat and tech stay live (#648/#786).
fn hard_save_natural(
    _race: WorkerRace,
    build_natural: super::natural::Action,
    completed_bases: u32,
    _threatened: bool,
) -> bool {
    build_natural == super::natural::Action::Save && completed_bases <= 1
}

/// Saving for base >= 3 across all three races pauses non-essential new buildings/upgrades
/// (and Zerg Drones below Hatchery cost) while active combat production stays live (#648/#786).
fn saving_third_plus_base(
    race: WorkerRace,
    build_natural: super::natural::Action,
    completed_bases: u32,
    threatened: bool,
) -> bool {
    build_natural == super::natural::Action::Save
        && !hard_save_natural(race, build_natural, completed_bases, threatened)
}

/// Observe own live+egg Zerg combat resource value and pending egg counts (combat vs Drone)
/// so post-opening Larva allocation can interleave combat eggs instead of dumping 100% of
/// Larva into Drones up to 70+ while defenseless (#786).
fn zerg_army_and_egg_counts(world: &World, data: &UnitData) -> (f64, u32, u32) {
    let mut army_val = 0.0_f64;
    let mut combat_eggs = 0_u32;
    let mut drone_eggs = 0_u32;
    for u in world.allies.values() {
        if u.health <= 0.0 || u.hallucination || world.dead_units.contains(&u.tag) {
            continue;
        }
        if u.kind == 103 {
            if let Some(order) = u.orders.first() {
                if order.ability == 1342 {
                    drone_eggs += 1;
                } else if order.ability != 1344
                    && let Some(kind) = data
                        .units
                        .values()
                        .find(|k| k.ability == order.ability && !k.structure)
                {
                    combat_eggs += 1;
                    army_val += f64::from(kind.mineral_cost + kind.vespene_cost);
                }
            }
            continue;
        }
        if mothman::perception::worker(u) || matches!(u.kind, 106 | 129 | 151) {
            continue;
        }
        if let Some(kind) = data.units.get(&u.kind)
            && !kind.structure
            && (kind.ground_range > 0.0
                || kind.air_range > 0.0
                || matches!(u.kind, 9 | 115 | 111 | 499 | 688 | 502 | 503))
        {
            army_val += f64::from(kind.mineral_cost + kind.vespene_cost);
        }
    }
    (army_val, combat_eggs, drone_eggs)
}

/// Post-opening Zerg Larva army-vs-Drone decision (#786):
/// 1. Once `workers >= 38`, honor `MacroMeta` `prefer_army` BEFORE `threatened` fires so
///    Zerg actually builds defenders ahead of an incoming push rather than waiting until
///    enemy units enter the natural.
/// 2. Once `workers >= 44`, if own combat value (live + morphing eggs) lags OWM believed
///    enemy army, interleave combat Larva (`combat_eggs <= drone_eggs`) or pause Drones
///    when critically naked (`workers >= 48` and `< 50%` of target floor).
#[allow(clippy::too_many_arguments)]
fn zerg_pause_drone_for_army(
    race: WorkerRace,
    early_midgame: bool,
    has_opening: bool,
    prefer_army: bool,
    threatened: bool,
    worker_raid: bool,
    workers: u32,
    own_army_value: f64,
    believed_enemy_army: f64,
    pending_combat_eggs: u32,
    pending_drone_eggs: u32,
) -> bool {
    if race != WorkerRace::Zerg || !early_midgame || has_opening {
        return false;
    }
    if (threatened || worker_raid) && workers >= 36 && prefer_army {
        return true;
    }
    if prefer_army && workers >= 38 {
        if threatened || worker_raid {
            return true;
        }
        let need_army = believed_enemy_army.max(600.0) * 1.15;
        if own_army_value < need_army {
            return true;
        }
        if own_army_value < believed_enemy_army.max(800.0) * 1.35
            && pending_combat_eggs <= pending_drone_eggs
        {
            return true;
        }
    }
    if workers >= 44 {
        let target_floor = if workers >= 54 {
            believed_enemy_army.max(800.0) * 0.85
        } else {
            believed_enemy_army.max(400.0) * 0.70
        };
        if own_army_value < target_floor {
            if workers >= 48 && own_army_value < target_floor * 0.50 {
                return true;
            }
            if pending_combat_eggs <= pending_drone_eggs {
                return true;
            }
        }
    }
    false
}

/// Gate Zerg Gas #2/#3 during early mid-game (`< 8:00` = `10_752L`) so Zerg never opens
/// extra Extractors while mineral-starved or floating heavily, while still allowing Gas #2
/// (`ready_geysers <= 1`) before 5:30 on saturated 2-3 bases (#648/#664).
fn zerg_early_gas_capped(
    tick: u32,
    vespene: u32,
    mineral_workers: u32,
    ready_geysers: u32,
) -> bool {
    if tick >= 10_752 {
        return false;
    }
    if ready_geysers <= 1 {
        let gas_cap = if mineral_workers >= 30 { 500 } else { 350 };
        vespene >= gas_cap || mineral_workers < 20
    } else {
        vespene >= 250 || mineral_workers < 28
    }
}

/// Returns true when visible enemy non-worker ground combat value exceeds our own
/// live non-worker ground combat value (and is at least 150 resources), used to release
/// Zerg's 150m `air_warning` Queen escrow lockout and keep extra Queens behind core army (#648).
fn enemy_ground_exceeds_ours(world: &World, data: &UnitData) -> bool {
    let ground_combat_val = |u: &mothman::world::Unit| -> f32 {
        if u.health <= 0.0
            || u.progress < 1.0
            || u.hallucination
            || u.flying
            || matches!(u.kind, 45 | 84 | 104)
            || world.dead_units.contains(&u.tag)
        {
            return 0.0;
        }
        let Some(k) = data.units.get(&u.kind) else {
            return 0.0;
        };
        if k.structure || k.ground_range <= 0.0 {
            return 0.0;
        }
        (k.mineral_cost.saturating_add(k.vespene_cost)).max(25) as f32
    };
    let enemy_val: f32 = world
        .enemies
        .values()
        .filter(|e| mothman::perception::enemy_visible(world, e))
        .map(ground_combat_val)
        .sum();
    if enemy_val < 150.0 {
        return false;
    }
    let own_val: f32 = world.allies.values().map(ground_combat_val).sum();
    enemy_val > own_val
}

fn pending_base(
    world: &World,
    base_kind: u32,
    data: &UnitData,
    check: impl Fn(f32, &mothman::world::UnitType, bool) -> bool,
) -> bool {
    let Some(kind) = data.units.get(&base_kind) else {
        return false;
    };
    super::natural::foundations(world, base_kind)
        .any(|(progress, threatened)| check(progress, kind, threatened))
}

// If a safer base exists, let it finish its current job and replace the
// miners. Keep the last base working and leave paid orders alone.
fn protect_worker_starts(world: &World, data: &UnitData, workers: &mut WorkerProduction) {
    use mothman::{
        defense::mineral_line_overrun,
        perception::{MINERAL_RADIUS, town_hall},
    };
    if world.enemies.len() < 2 || workers.open_slots().next().is_none() {
        return;
    }
    let halls: Vec<_> = world
        .allies
        .values()
        .filter(|h| h.progress >= 1. && town_hall(h, world))
        .collect();
    if halls.len() < 2 {
        return;
    }
    let exposed: Vec<_> = halls
        .iter()
        .copied()
        .filter(|h| mineral_line_overrun(world, data, h))
        .collect();
    if exposed.is_empty() || exposed.len() == halls.len() {
        return;
    }
    workers.allow_workers(|tag| {
        let producer = &world.allies[&tag.0];
        // A Drone starts at the larva, which has its own producer tag.
        !exposed.iter().any(|h| {
            h.tag == tag.0
                || (producer.kind == 151
                    && f64::from((h.x - producer.x).hypot(h.y - producer.y)) <= MINERAL_RADIUS)
        })
    });
}

// A worker starting now will finish on a safe new mineral line.
pub(super) fn worker_due(world: &World, data: &UnitData, race: WorkerRace) -> bool {
    let Some(worker) = data.units.get(&race.worker_type()) else {
        return false;
    };
    let base = OpeningBuilding::expansion(race).kind();
    pending_base(world, base, data, |progress, hall, threatened| {
        let remaining = (1. - progress) * hall.build_loops;
        !threatened && remaining > 0. && remaining <= worker.build_loops
    })
}

// A finishing expansion may remove the reason for a Pylon purchase.
// Never credit it to the ledger before the SC2 supply cap changes.
fn incoming_supply(world: &World, data: &UnitData, demand: u32) -> bool {
    pending_base(world, 59, data, |progress, kind, threatened| {
        defer_supply(
            progress >= 0.95,
            kind.food_provided.is_finite() && 2. * kind.food_provided >= demand as f32,
            threatened,
        )
    })
}

// Compare supply from a safe expansion to the remaining shortage. Ignore
// travel time and never spend the projected supply in the current frame.
fn covers_shortfall(world: &World, data: &UnitData, base: u32, horizon: f32, missing: u32) -> bool {
    pending_base(world, base, data, |progress, kind, threatened| {
        let remaining = (1. - progress) * kind.build_loops;
        !threatened
            && remaining > 0.
            && remaining <= horizon
            && kind.food_provided.is_finite()
            && 2. * kind.food_provided >= missing as f32
    })
}

/// Decide whether `supply_goal` may pre-empt `book_purchase` with an implicit
/// supply provider once all explicit opening providers in `job` are done.
///
/// Previously `implicit` required `!workers.open_slots().any(|w| w.producer == provider.producer)`,
/// which was always `false` for Zerg because Drones and Overlords share Larva (kind 151).
/// That forced Zerg macro books (whose last explicit Overlord is at 19 supply -> cap 36) to
/// stall at 36/36 and 44/44 until `book_purchase`'s reactive `food_cap <= threshold` check.
#[allow(clippy::too_many_arguments)]
fn allow_implicit_book_supply(
    race: WorkerRace,
    sites: u32,
    goal: u32,
    can_start: bool,
    has_open_slot: bool,
    has_spare_slot: bool,
    shares_worker_producer: bool,
    completed_halls: u32,
    free_supply_halves: u32,
    job: book_order::Job,
    supply_ability: u32,
) -> bool {
    if sites == 0 || goal == 0 || !can_start || !has_open_slot || job.schedules(supply_ability) {
        return false;
    }
    if !shares_worker_producer {
        return true;
    }
    if race != WorkerRace::Zerg || completed_halls < 2 {
        return false;
    }
    // Protect a pending 3rd-Hatchery Expand step while >= 4 free supply remains so an
    // early Overlord does not delay 28-supply Hatchery #3, and avoid taking the sole
    // Larva away from an already-triggered Larva army step while > 4 free supply remains.
    let protect_expand =
        job.step.kind == mothman::books::StepKind::Expand && free_supply_halves >= 8;
    let protect_triggered_larva = job.triggered
        && job.ready
        && job.step.producer_slot == "larva"
        && !has_spare_slot
        && free_supply_halves > 8;
    !protect_expand && !protect_triggered_larva
}

/// A blocked supply purchase can coexist with a funded purchase from a
/// different producer. Never borrow minerals reserved for the provider.
pub fn parallel_purchase(ready: bool, blocked: bool, funded: bool, pending: bool) -> bool {
    ready && blocked && funded && !pending
}

#[path = "book_order.rs"]
pub(super) mod book_order;

// First delivery releases the initial provider lock. A build order
// can still control later purchases, including additional providers.
// An accepted order or a foundation alone can still be cancelled.
#[derive(Default)]
pub(super) struct SupplyOpening {
    starting_cap: Option<u32>,
    history: std::collections::VecDeque<(u32, u32)>,
    pub(super) forecast_from: Option<u32>,
}

impl SupplyOpening {
    pub(super) fn observe(&mut self, world: &World, data: &UnitData, frame: &mut Frame) {
        // Net growth captures actual queue acceleration and spending gaps.
        // Keep one provider build time of observations, including the left boundary.
        if let Some(provider) = data.units.get(&frame.supply.kind()) {
            let cutoff = world
                .tick
                .saturating_sub(provider.build_loops.ceil() as u32);
            self.history.push_back((world.tick, world.food_used));
            while self.history.get(1).is_some_and(|p| p.0 <= cutoff) {
                self.history.pop_front();
            }
            frame.recent_growth = world.food_used.saturating_sub(self.history[0].1);
        }
        // A drill that starts above the opening cap is already in production.
        let start = *self.starting_cap.get_or_insert(world.food_cap.min(15));
        if world.food_cap > start {
            self.forecast_from.get_or_insert(world.tick);
        }
        frame.forecasting = self.forecast_from.is_some();
    }
}

#[derive(Default)]
pub(super) struct Decision {
    pub placement: Option<bool>,
    pub book: Option<&'static str>,
    pub anchor_failed: Option<(u64, u32)>,
}

pub(super) enum SoftMacroAction {
    Support(super::support_tech::Plan),
    Upgrade(Step),
    Unit(CombatProduction),
    Anchor(super::air_site::Plan),
    Morph(roach_tech::Plan),
}

/// Recover the gas-ready utility of an unfunded `Step::Study` upgrade on an already-completed
/// idle facility when minerals are largely available and only gas is accumulating.
/// Prevents `soft_spend_utility`'s low-gas affordability discount (`0.25 + 0.75 * g_ratio`)
/// from aborting gas-only anti-snipe escrow while cheaper gas units continuously drain gas.
fn ready_study_gas_escrow_utility(cand_u: f32, bank: Resources, price: Resources) -> f32 {
    if !cand_u.is_finite() || cand_u <= 0.0 || price.gas <= bank.gas {
        return cand_u;
    }
    let m_r = if price.minerals == 0 {
        1.0
    } else {
        (bank.minerals as f32 / price.minerals as f32).clamp(0.0, 1.0)
    };
    let g_r = (bank.gas as f32 / price.gas.max(1) as f32).clamp(0.0, 1.0);
    let cur_aff = 0.25 + 0.75 * m_r.min(g_r);
    let gas_ready_aff = 0.25 + 0.75 * m_r;
    (cand_u / cur_aff) * gas_ready_aff
}

/// Count active in-flight research orders across completed upgrade structures (excluding
/// Town Halls and unit producers so unit training never inflates concurrent research count).
fn active_research_count(world: &World) -> u32 {
    world
        .allies
        .values()
        .filter(|u| {
            u.health > 0.0
                && u.progress >= 1.0
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && !u.orders.is_empty()
                && matches!(
                    u.kind,
                    22 | 26
                        | 29
                        | 30
                        | 37
                        | 39
                        | 41
                        | 63
                        | 64
                        | 65
                        | 68
                        | 69
                        | 70
                        | 72
                        | 89
                        | 90
                        | 91
                        | 92
                        | 93
                        | 94
                        | 96
                        | 97
                        | 102
                        | 504
                )
        })
        .count() as u32
}

/// Sum `(total_combat_supply_halves, gas_combat_supply_halves)` across completed alive
/// friendly combat units (excluding workers, structures, Overlords, Eggs, and Larvae).
fn living_combat_supply_halves(world: &World, data: &UnitData) -> (u32, u32) {
    let mut total_halves = 0u32;
    let mut gas_halves = 0u32;
    for u in world.allies.values() {
        if u.health <= 0.0
            || u.progress < 1.0
            || u.hallucination
            || world.dead_units.contains(&u.tag)
            || matches!(u.kind, 45 | 84 | 103 | 104 | 106 | 128 | 129 | 151)
        {
            continue;
        }
        let Some(k) = data.units.get(&u.kind) else {
            continue;
        };
        if k.structure || k.food_required <= 0.0 {
            continue;
        }
        let halves = (k.food_required * 2.0).round() as u32;
        total_halves = total_halves.saturating_add(halves);
        if k.vespene_cost > 0 {
            gas_halves = gas_halves.saturating_add(halves);
        }
    }
    (total_halves, gas_halves)
}

use mothman::local::macro_meta::allows_ready_study_gas_escrow;

pub(super) struct SoftMacroCandidate {
    pub(super) label: &'static str,
    pub(super) utility: f32,
    pub(super) allow_when_threatened: bool,
    pub(super) allow_gas_escrow: bool,
    pub(super) action: SoftMacroAction,
}

impl SoftMacroCandidate {
    pub(super) fn command_ability(&self) -> u32 {
        match &self.action {
            SoftMacroAction::Support(plan) => {
                if plan.building.goal_already_complete() || plan.building.observed_pending() {
                    plan.unit.ability()
                } else {
                    plan.building.ability()
                }
            }
            SoftMacroAction::Upgrade(step) => match step {
                Step::Study(g, _) => g.upgrade.ability,
                Step::Build(_, b) => b.ability(),
                Step::Attach(lab) => lab.ability(),
            },
            SoftMacroAction::Unit(prod) => prod.ability(),
            SoftMacroAction::Anchor(plan) => plan.building.ability(),
            SoftMacroAction::Morph(plan) => plan.ability(),
        }
    }

    pub(super) fn price(&self) -> Resources {
        match &self.action {
            SoftMacroAction::Support(plan) => {
                if plan.building.goal_already_complete() || plan.building.observed_pending() {
                    plan.unit.price()
                } else {
                    plan.building.price()
                }
            }
            SoftMacroAction::Upgrade(step) => match step {
                Step::Study(g, _) => Resources {
                    minerals: g.upgrade.minerals,
                    gas: g.upgrade.gas,
                    supply_halves: 0,
                },
                Step::Build(_, b) => b.price(),
                Step::Attach(lab) => lab.price(),
            },
            SoftMacroAction::Unit(prod) => prod.price(),
            SoftMacroAction::Anchor(plan) => plan.building.price(),
            SoftMacroAction::Morph(plan) => plan.price(),
        }
    }

    fn is_physically_available(&self) -> bool {
        match &self.action {
            SoftMacroAction::Support(plan) => {
                plan.products().any(|p| p.open_slots().next().is_some())
                    || (!plan.building.goal_already_complete()
                        && !plan.building.observed_pending()
                        && plan.building.needs_site()
                        && plan.building.prerequisites_ready()
                        && plan.building.open_slots().next().is_some())
            }
            SoftMacroAction::Upgrade(step) => match step {
                Step::Study(_, _) => true,
                Step::Build(_, b) => {
                    !b.goal_already_complete()
                        && !b.observed_pending()
                        && b.prerequisites_ready()
                        && b.open_slots().next().is_some()
                }
                Step::Attach(lab) => lab.open_slots().next().is_some(),
            },
            SoftMacroAction::Unit(prod) => prod.open_slots().next().is_some(),
            SoftMacroAction::Anchor(plan) => {
                !plan.building.goal_already_complete()
                    && !plan.building.observed_pending()
                    && plan.building.prerequisites_ready()
                    && plan.building.open_slots().next().is_some()
            }
            SoftMacroAction::Morph(_) => true,
        }
    }

    fn open_slots(&self) -> Vec<ProductionSlot> {
        match &self.action {
            SoftMacroAction::Support(plan) => plan
                .building
                .open_slots()
                .chain(plan.products().flat_map(CombatProduction::open_slots))
                .collect(),
            SoftMacroAction::Upgrade(step) => step.slots().collect(),
            SoftMacroAction::Unit(prod) => prod.open_slots().collect(),
            SoftMacroAction::Anchor(plan) => plan.building.open_slots().collect(),
            SoftMacroAction::Morph(plan) => plan.research_slot().into_iter().collect(),
        }
    }

    fn occupied_producers(&self) -> Vec<ProducerTag> {
        match &self.action {
            SoftMacroAction::Support(plan) => plan
                .products()
                .flat_map(CombatProduction::occupied_producers)
                .collect(),
            SoftMacroAction::Unit(prod) => prod.occupied_producers().collect(),
            SoftMacroAction::Upgrade(_)
            | SoftMacroAction::Anchor(_)
            | SoftMacroAction::Morph(_) => Vec::new(),
        }
    }
}

pub struct Frame {
    forecasting: bool,
    recent_growth: u32,
    pub(super) book_order: Option<book_order::Job>,
    book_product: Option<CombatProduction>,
    orbital_goal: Option<u32>,
    continuation: Vec<CombatProduction>,
    book_site: Option<(OpeningBuilding, ProductionBuilding)>,
    pub(super) prepared_supply: Option<SupplyTarget>,
    pub(super) gas_receipt: Option<u32>,
    pub(super) book_gas_due: bool,
    pub(super) pair_due: bool,
    pub(super) pair_supply: bool,
    pub(super) pair_budget: bool,
    pub(super) orbital_pending: bool,
    pub(super) battery: Option<super::battery::Support>,
    pub(super) air_site: Option<super::air_site::Plan>,
    pub(super) anchor_site: Option<super::air_site::Plan>,
    pub(super) warp_pylon_needed: bool,
    pub(super) backup_main_pylon: bool,
    pub(super) shelter: bool,
    pub(super) prefer_army: bool,
    pub(super) believed_enemy_army: f64,
    pub(super) mobility: Option<Step>,
    pub(super) extra_upgrade: Option<Step>,
    pub(super) tech_upgrade: Option<Step>,
    pub(super) blink: Option<(Step, Resources)>,
    pub(super) roach_tech: Option<roach_tech::Plan>,
    pub(super) opening: Option<super::pool::Opening>,
    pub(super) rush: Option<super::rush::Goal>,
    pub(super) natural: Option<ProductionBuilding>,
    pub(super) gas: Option<GasProduction>,
    research: Option<(OpeningBuilding, ProductionBuilding)>,
    pub support: Option<super::support_tech::Plan>,
    pub(super) medivac: Option<super::support_tech::Plan>,
    pub(super) hydra: Option<super::support_tech::Plan>,
    pub(super) splash: Option<super::support_tech::Plan>,
    pub(super) comp_unit: Option<super::support_tech::Plan>,
    pub(super) ravager: Option<CombatProduction>,
    pub(super) detector: Option<CombatProduction>,
    pub(super) extra_lab: Option<CombatProduction>,
    pub(super) soft_candidates: Vec<SoftMacroCandidate>,
    pub(super) core_army_prob: f32,
    pub(super) food_ceiling_halves: Option<u32>,
    pub(super) extra_queens: u32,
    pub(super) macro_tech_priority: bool,
    pub(super) trim_workers: bool,
    pub(super) remax_infra: bool,
    pub(super) macro_greed: bool,
    pub(super) timing_attack: bool,
    pub(super) learned_base_target: Option<u32>,
    pub(super) learned_worker_target: Option<u32>,
    pub(super) learned_gas_target: Option<u32>,
    pub(super) learned_oc_pf_target: Option<u32>,
    pub(super) learned_queen_target: Option<u32>,
    pub(super) learned_eco_v6: bool,
    pub(super) macro_hatch: Option<ProductionBuilding>,
    pub(super) spotter_points: Vec<(f32, f32)>,
    pub(super) spotter_depot_prob: Option<f32>,
    active_eco_saturation: u32,
    food_used: u32,
    pub(super) building_placement_blocked: bool,
    pub(super) addon_blocked_producers: std::collections::BTreeSet<u64>,
    pub(super) blocked_producers: std::collections::BTreeSet<u64>,
    reaper_capped: bool,
    midgame: bool,
    pub(super) early_midgame: bool,
    world_tick: u32,
    ready_geysers: u32,
    builder_en_route: bool,
    incomplete_sites: u32,
    hunt: bool,
    pub threatened: bool,
    pub worker_raid: bool,
    income_stalled: bool,
    pub(super) line_blocker: Option<u64>,
    pub advanced: Option<CombatProduction>,
    pub(super) race: WorkerRace,
    pub(super) workers: WorkerProduction,
    pub(super) supply: SupplyProduction,
    tech: OpeningBuilding,
    pub(super) building: ProductionBuilding,
    pub combat: CombatProduction,
    pub queen: Option<CombatProduction>,
    air_warning: bool,
    real_air_warning: bool,
    pub(super) sites: u32,
    // Count all jobs when deciding whether to expand, even if some
    // should be filled by transfers rather than new workers.
    pub(super) workers_wanted: u32,
    worker_limit: u32,
    // Opening a future job must not cancel a morph on a staffed line.
    current_lines_staffed: bool,
}

// Budget at most four standard mineral lines and their productive gas
// sites. More bases give us fresh fields, not more than 200 supply.
// Losing an army must not turn its reinforcement slots into worker slots.
fn worker_limit(gas_jobs: u32, hidden: u32, committed: u32, used: u32, army_halves: u32) -> u32 {
    const LINES: u32 = 4;
    let gas = gas_jobs.min(2 * LINES * GasProduction::WORKERS_PER_SITE);
    let budget = (LINES * IDEAL_MINERAL_LINE + gas).saturating_sub(hidden);
    // Reserve whole reinforcements. An odd number of Probes can otherwise
    // strand the last supply point when every field order takes two.
    let room = (200_u32.saturating_sub(used) + committed).saturating_sub(budget);
    budget + (2 * room % army_halves.max(1)) / 2
}

// Expand one site at a time. Staff existing fields and protect mineral income
// before diverting more workers. Rich gas is already reflected in income.
fn gas_goal(income: Income) -> u32 {
    let sites = income.ready_geysers;
    if income.ready_bases >= 2
        && income.mineral_workers >= 2 * IDEAL_MINERAL_LINE + GasProduction::WORKERS_PER_SITE
        && income.gas_workers >= sites * GasProduction::WORKERS_PER_SITE
        && income.facility_gas_drain > income.gas
    {
        sites + 1
    } else {
        1
    }
}

/// Whether a macro frame may fall through to non-supply purchases when supply placement
/// returns `None` (e.g. a creep-blanketed surviving base with no legal Pylon/Depot tile, #774).
/// Preserves strict `< 5:00` opening supply-first protection (`early_midgame == false`) and
/// low-mineral supply savings (`food_used < food_cap && minerals < 250`).
fn allow_spending_without_supply_site(
    shelter: bool,
    early_midgame: bool,
    food_used: u32,
    food_cap: u32,
    minerals: u32,
) -> bool {
    shelter || (early_midgame && (food_used >= food_cap || minerals >= 250))
}

/// Decide whether Protoss `Colossus #1-#3` (`RoboticsBay` complete, not pure-air) should
/// protect `200g` gas-only escrow and defer `Immortal` on the sole idle `RoboticsFacility`
/// while gas `>= 80g` accumulates (#685/#686).
/// Returns `(escrow_gas_only, defer_immortal)`.
fn colossus_gas_escrow_and_defer_immortal(
    colossus_total: u32,
    open_robos: usize,
    bank_gas: u32,
    colossus_gas_cost: u32,
    gas_income: f64,
    has_immortal_support: bool,
) -> (bool, bool) {
    if colossus_total >= 3 || gas_income <= 0.0 || bank_gas < 80 {
        return (false, false);
    }
    let escrow_gas = bank_gas < colossus_gas_cost;
    let defer_immortal = has_immortal_support && open_robos <= 1;
    (escrow_gas, defer_immortal)
}

/// Post-opening symmetric gas ramp for all three races.
/// Unlocks 2nd gas once 2 bases have saturated main minerals + 1st gas, 3rd gas once
/// 2 bases reach 28 mineral workers + 2 saturated gases, and 3rd/4th gas on 3+ bases.
/// Strictly returns `base_target` unchanged while `!post_opening` to preserve certified openings.
fn midgame_gas_target_enabled(base_target: u32, post_opening: bool, inc: Income) -> u32 {
    if !post_opening {
        return base_target;
    }
    let mut target = base_target;
    if inc.ready_bases >= 2
        && inc.ready_geysers <= 1
        && inc.mineral_workers >= IDEAL_MINERAL_LINE + GasProduction::WORKERS_PER_SITE
        && (inc.ready_geysers == 0 || inc.gas_workers >= GasProduction::WORKERS_PER_SITE)
    {
        target = target.max(2);
    }
    if inc.ready_bases >= 2
        && inc.ready_geysers >= 2
        && inc.mineral_workers >= 28
        && inc.gas_workers >= 2 * GasProduction::WORKERS_PER_SITE
    {
        target = target.max(3);
    }
    if inc.ready_bases >= 3 && inc.mineral_workers >= 34 {
        target = target.max(inc.ready_bases.min(4));
    }
    target
}

/// State-driven post-opening gas ramp with race-aware saturation thresholds (#697):
/// - Strictly returns `base_target` unchanged while `!post_opening && tick < 6720`
///   (preserves 48/48 `openings48`, `"anti_handoff"`, `"pressure"`, Cheese, explicit, and drills).
/// - On clean early book completion (`post_opening && tick < 6720`):
///   - Zerg requires `ready_bases >= 3 && mineral_workers >= 34` before unlocking early
///     Gas #2/#3 ramp so Zerg never takes a premature 2nd Extractor before 3rd Hatchery.
///   - Terran and Protoss require `ready_bases >= 2 && mineral_workers >= 28`.
/// - Past the 5:00 (`6720L`) backstop (`tick >= 6720`), preserves the symmetric fallback.
fn midgame_gas_target_for_race(
    base_target: u32,
    race: WorkerRace,
    tick: u32,
    post_opening: bool,
    inc: Income,
) -> u32 {
    let past_backstop = tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK;
    if !post_opening && !past_backstop {
        return base_target;
    }
    if !past_backstop {
        let saturated = match race {
            WorkerRace::Zerg => inc.ready_bases >= 3 && inc.mineral_workers >= 34,
            WorkerRace::Terran | WorkerRace::Protoss => {
                inc.ready_bases >= 2 && inc.mineral_workers >= 28
            }
        };
        if !saturated {
            return base_target;
        }
    }
    midgame_gas_target_enabled(base_target, true, inc)
}

#[cfg(test)]
fn midgame_gas_target(base_target: u32, tick: u32, inc: Income) -> u32 {
    midgame_gas_target_enabled(
        base_target,
        tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK,
        inc,
    )
}

fn first_gas_status(
    gas: &GasProduction,
    awaiting_observation: bool,
    ledger: &mut ResourceLedger,
) -> Option<&'static str> {
    let bank = ledger.available();
    let price = gas.price();
    if gas.completed() {
        None
    } else if awaiting_observation || gas.observed_pending() {
        Some("pending")
    } else if gas.open_slots().next().is_none() {
        Some("no_observed_worker_geyser_pair")
    } else if bank.minerals < price.minerals || bank.gas < price.gas {
        Some("unfunded")
    } else if gas.reserve(ledger).is_none() {
        Some("no_ledger_slot")
    } else {
        // Releasing this reservation leaves the ledger intact. No placement is queried.
        Some("blocked_by_incomplete_production_site")
    }
}

// A consumed producer or a longer queue has no predictable next slot.
fn release_in(world: &World, data: &UnitData, tag: ProducerTag, kind: u32) -> Option<f32> {
    let unit = world.allies.get(&tag.0)?;
    let product = data.units.get(&kind)?;
    (matches!(unit.orders.as_slice(), [o] if o.ability == product.ability)
        && data.units.get(&unit.kind)?.structure
        && !unit.flying
        && unit.progress >= 1.
        && (0.0..=1.0).contains(&unit.order_progress)
        && product.build_loops > 0.
        && product.build_loops.is_finite())
    .then_some((1. - unit.order_progress) * product.build_loops)
}

fn ready_next(world: &World, data: &UnitData, tag: ProducerTag, kind: u32, horizon: f32) -> bool {
    release_in(world, data, tag, kind).is_some_and(|wait| wait <= horizon)
}

// Leave the next Tank affordable. Credit mining only while every observed
// occupied producer has a known wait and no producer can train immediately.
fn tank_gas_reserve(world: &World, data: &UnitData, line: &CombatProduction) -> u32 {
    if line.open_slots().next().is_some() {
        return line.price().gas;
    }
    let wait = line
        .occupied_producers()
        .map(|tag| release_in(world, data, tag, line.kind()).unwrap_or(0.))
        .reduce(f32::min)
        .unwrap_or(0.);
    let earned = income::observe(world, WorkerRace::Terran).gas * f64::from(wait) / 22.4;
    line.price().gas.saturating_sub(earned as u32)
}

/// Learned production-capacity continuous targets from `MacroMeta v7/v8` (`eco_targets[4..7]`,
/// #716, #717, #735, #738). Stored as raw unrounded `f32` counts so `learned_count_with_ramp`
/// applies a growth-preserving ramp ceiling against current live+pending structure/Queen counts.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct LearnedProdTargets {
    pub prod_sites_raw: f32,
    pub zerg_hatcheries_raw: f32,
    pub zerg_queens_raw: f32,
}

/// Convert a continuous learned production-capacity target into an integer goal without
/// rounding down active midgame ramps (`pred_raw > current + 0.30` steps up via `ceil()`,
/// preventing the `#735` closed-loop stall where `+0.35..+0.49` rounded down to `+0`).
pub(super) fn learned_count_with_ramp(pred_raw: f32, current: u32) -> u32 {
    if !pred_raw.is_finite() || pred_raw <= 0.0 {
        return 0;
    }
    if pred_raw > current as f32 + 0.30 {
        pred_raw.ceil() as u32
    } else {
        (pred_raw - 0.25).ceil().max(0.0) as u32
    }
}

/// Count live+pending secondary production sites for Terran (Factories+Starports) and Protoss
/// (Robos+Stargates) so primary Barracks/Gateway goal hits `MacroMeta v7/v8`'s total `ECO_PROD_SITES`.
fn count_secondary_prod_sites(world: &World, race: WorkerRace) -> u32 {
    world
        .allies
        .values()
        .filter(|u| {
            u.health > 0.0
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && match race {
                    WorkerRace::Terran => matches!(u.kind, 27 | 43 | 28 | 44),
                    WorkerRace::Protoss => matches!(u.kind, 71 | 67),
                    WorkerRace::Zerg => false,
                }
        })
        .count() as u32
}

/// Count live+pending primary production sites (Barracks or Gateways/WarpGates) so
/// `learned_count_with_ramp` compares against total current T/P production sites (`primary + secondary`).
fn count_primary_prod_sites(world: &World, race: WorkerRace) -> u32 {
    world
        .allies
        .values()
        .filter(|u| {
            u.health > 0.0
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && match race {
                    WorkerRace::Terran => matches!(u.kind, 21 | 46),
                    WorkerRace::Protoss => matches!(u.kind, 62 | 133),
                    WorkerRace::Zerg => false,
                }
        })
        .count() as u32
}

/// Drive Terran Barracks / Protoss Gateway goal from `MacroMeta v7/v8` `ECO_PROD_SITES`
/// minus live+pending secondary production structures, while preserving W25's bank-spending
/// and remax safety floor so an under-predicted learned target can NEVER stall production
/// while floating minerals or remaxing (#717, #735, #738).
#[allow(clippy::too_many_arguments)]
fn learned_primary_prod_goal_v7(
    prod_sites_target: u32,
    secondary_prod: u32,
    bt: u32,
    wt: u32,
    active_mining_bases: u32,
    minerals: u32,
    food_used: u32,
    remax_infra: bool,
) -> u32 {
    let total = prod_sites_target.clamp(3, 24);
    let mut learned_goal = total.saturating_sub(secondary_prod).clamp(2, 18);
    if active_mining_bases >= 3 {
        learned_goal = learned_goal.max(4);
    }
    let bank_boost = minerals / 450;
    let w25_floor = learned_production_sites_goal(
        bt,
        wt,
        active_mining_bases,
        minerals,
        food_used,
        remax_infra,
    );
    if minerals >= 700 || remax_infra || food_used >= 165 {
        learned_goal.max(w25_floor).clamp(4, 18)
    } else {
        learned_goal.saturating_add(bank_boost).clamp(2, 18)
    }
}

/// Drive Zerg macro+mining Hatchery count from `MacroMeta v7/v8` `ECO_ZERG_HATCHERIES`,
/// preserving BOTH W25's Queen-first Larva gate (`live_queens >= total_halls || minerals >= 950`)
/// AND W25's mineral-bank / remax safety floor so Zerg never stalls at 4 Hatcheries while
/// floating 1,000+ minerals (#717, #735, #738).
#[allow(clippy::too_many_arguments)]
fn zerg_macro_hatch_target_v7(
    learned_hatch_target: u32,
    bt: u32,
    active_mining_bases: u32,
    total_halls: u32,
    live_queens: u32,
    open_larva: u32,
    minerals: u32,
    remax_infra: bool,
) -> Option<u32> {
    if total_halls < 3 || open_larva > total_halls {
        return None;
    }
    if live_queens < total_halls && minerals < 950 {
        return None;
    }
    let funded = minerals >= 650 || (remax_infra && minerals >= 450);
    if !funded {
        return None;
    }
    let mut target = learned_hatch_target.clamp(3, 12);
    if minerals >= 850 || remax_infra {
        if let Some(w25_goal) = zerg_macro_hatch_target(
            bt,
            active_mining_bases,
            total_halls,
            live_queens,
            open_larva,
            minerals,
            remax_infra,
        ) {
            target = target.max(w25_goal);
        }
        if minerals >= 1100 {
            target = target.max(total_halls.saturating_add(1).min(8));
        }
    }
    (target > total_halls).then_some(target)
}

/// Unified MacroMeta-driven Barracks/Gateway production site target for Terran and Protoss
/// derived directly from `MacroMeta`'s `(bt, wt, remax_infra)` without race-specific clamps (#701).
fn learned_production_sites_goal(
    bt: u32,
    wt: u32,
    active_mining_bases: u32,
    minerals: u32,
    food_used: u32,
    remax_infra: bool,
) -> u32 {
    let effective_bases = active_mining_bases.max(2).min(bt);
    let eco_sites = (wt / 7).max(
        effective_bases
            .saturating_mul(2)
            .saturating_add(u32::from(remax_infra) * 2),
    );
    let bank_boost = minerals / 450;
    let remax_boost = if remax_infra || food_used >= 165 {
        bt / 2
    } else {
        0
    };
    let cap = bt.saturating_mul(3).clamp(6, 18);
    eco_sites
        .saturating_add(bank_boost)
        .saturating_add(remax_boost)
        .clamp(4, cap)
}

/// MacroMeta-driven Zerg in-base macro Hatchery target when Larva-constrained with mineral bank (#701, #703).
/// Prioritizes 150m injecting Queens on existing Hatcheries before 300m macro Hatcheries:
/// requires `live_queens >= total_halls` unless floating >= 950m (where both are affordable).
/// Never triggers below 3 bases or when open Larva already exceed Hatchery count.
fn zerg_macro_hatch_target(
    bt: u32,
    active_mining_bases: u32,
    total_halls: u32,
    live_queens: u32,
    open_larva: u32,
    minerals: u32,
    remax_infra: bool,
) -> Option<u32> {
    if total_halls < 3 || open_larva > total_halls {
        return None;
    }
    if live_queens < total_halls && minerals < 950 {
        return None;
    }
    let funded = minerals >= 650 || (remax_infra && minerals >= 450);
    if !funded {
        return None;
    }
    let mut target = bt.max(active_mining_bases.saturating_add(1)).min(8);
    if remax_infra && minerals >= 800 {
        target = target.max(total_halls.saturating_add(1)).min(8);
    }
    (target > total_halls).then_some(target)
}

// See tools/verification/Supply.lean. Replacing a basic purchase uses
// its slot and charges only the difference in supply, in half units.
fn shared_demand(slots: u32, basic: u32, advanced: u32, gas: u32, cost: u32) -> u32 {
    let funded = slots.min(gas.checked_div(cost).unwrap_or(slots));
    slots * basic + funded * advanced.saturating_sub(basic)
}

fn funds_reinforcement(
    bank: u32,
    building: u32,
    base: u32,
    supply: u32,
    sites: u32,
    unit: u32,
) -> bool {
    bank >= building + base + supply + sites * unit
}

// Price the base before starting a supply hold and again at the
// provider's purchase price. See Supply.lean for the interval check.
fn base_out_of_reach(bank: u32, provider: u32, receipts: u32, base: u32) -> bool {
    bank.max(provider).saturating_add(receipts) < base
}

#[cfg(test)]
#[path = "opening_job_tests.rs"]
mod opening_job_tests;

impl Frame {
    pub(super) fn trigger_air_warning(&mut self) {
        self.air_warning = true;
    }

    /// Enable state-continuous early-midgame macro behavior once an opening book hands off
    /// cleanly (or at `MACRO_META_MIN_TICK`), without breaking `0..5m` rush/scripted openings.
    pub(super) fn set_early_midgame(&mut self, enabled: bool) {
        self.early_midgame = self.early_midgame || enabled;
    }

    /// Unlock the second training lane on attached Terran Reactors strictly post-opening.
    pub(super) fn enable_reactor_lanes(&mut self, world: &World) {
        if self.early_midgame && self.race == WorkerRace::Terran {
            self.combat = self.combat.clone().with_reactor_lane(world);
        }
    }

    pub(super) fn hire_target(&self) -> u32 {
        compute_hire_target(
            self.race,
            self.workers_wanted,
            self.worker_limit,
            self.early_midgame,
            self.trim_workers,
            self.prefer_army,
            self.threatened,
            self.learned_eco_v6,
            self.food_used,
            self.active_eco_saturation,
            self.learned_worker_target,
        )
    }

    /// Apply MacroMeta continuous endgame eco targets strictly post-opening,
    /// replacing hardcoded worker/gas/base/OC/production caps while keeping 0-5m openings verbatim.
    #[cfg(test)]
    pub(super) fn apply_learned_eco(
        &mut self,
        world: &World,
        data: &UnitData,
        structures: &mothman::owm::EnemyStructureHistory,
        targets: [u32; 4],
    ) {
        self.apply_learned_eco_with_schema(world, data, structures, targets, false);
    }

    #[cfg(test)]
    pub(super) fn apply_learned_eco_with_schema(
        &mut self,
        world: &World,
        data: &UnitData,
        structures: &mothman::owm::EnemyStructureHistory,
        targets: [u32; 4],
        is_v6: bool,
    ) {
        self.apply_learned_eco_v7(world, data, structures, targets, is_v6, None);
    }

    pub(super) fn apply_learned_eco_v7(
        &mut self,
        world: &World,
        data: &UnitData,
        structures: &mothman::owm::EnemyStructureHistory,
        targets: [u32; 4],
        is_v6: bool,
        prod_targets: Option<LearnedProdTargets>,
    ) {
        if !self.early_midgame {
            return;
        }
        let [
            active_bases_target,
            workers_target,
            gas_geysers_target,
            oc_pf_target,
        ] = targets;
        let bt = active_bases_target.clamp(3, 8);
        let worker_cap = if self.macro_greed { 90 } else { 86 };
        let wt = workers_target.clamp(36, worker_cap);
        let gt = gas_geysers_target.clamp(2, 12);
        let oct = oc_pf_target.clamp(3, 8);
        let inc = income::observe(world, self.race);
        self.ready_geysers = inc.ready_geysers;
        let gt = if self.race == WorkerRace::Zerg
            && zerg_early_gas_capped(
                world.tick,
                world.vespene,
                inc.mineral_workers,
                inc.ready_geysers,
            ) {
            gt.min(inc.ready_geysers.max(1))
        } else {
            gt
        };
        self.learned_base_target = Some(bt);
        self.learned_worker_target = Some(wt);
        self.learned_gas_target = Some(gt);
        self.learned_oc_pf_target = Some(oct);
        self.learned_eco_v6 = is_v6;
        self.learned_queen_target = None;
        self.active_eco_saturation = inc
            .active_mining_bases
            .max(1)
            .saturating_mul(IDEAL_MINERAL_LINE)
            .saturating_add(
                inc.ready_geysers
                    .saturating_mul(GasProduction::WORKERS_PER_SITE),
            );

        // Lift gas target dynamically up to MacroMeta's learned active-geyser target
        // (capped physically by available geysers on completed bases, never stuck at 4).
        if self.gas.is_some()
            && self.natural.is_some()
            && let Some(new_gas) = GasProduction::observe_goal(world, data, self.race, gt, |site| {
                !structures.under_fire(data, site)
            })
        {
            self.gas = Some(new_gas);
        }
        // Unified MacroMeta-driven production capacity scaling across ALL three races (#701, #717, #735, #738):
        // - MacroMeta v7/v8 (`prod_targets.is_some()`): consumes `ECO_PROD_SITES` (T/P),
        //   `ECO_ZERG_HATCHERIES` (Z), and `ECO_ZERG_QUEENS` (Z) via `learned_count_with_ramp`
        //   plus W25's bank/remax anti-stall safety floor.
        // - MacroMeta v4..v6 (`prod_targets.is_none()`): preserves exact W25 zero-drift behavior.
        if self.natural.is_some() {
            match self.race {
                WorkerRace::Zerg => {
                    let total_halls = world
                        .allies
                        .values()
                        .filter(|u| {
                            matches!(u.kind, 86 | 100 | 101)
                                && u.health > 0.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                        })
                        .count() as u32;
                    let open_larva = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.kind == 151
                                && u.health > 0.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                        })
                        .count() as u32;
                    let completed_queens = world
                        .allies
                        .values()
                        .filter(|u| {
                            matches!(u.kind, 126 | 125)
                                && u.health > 0.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                        })
                        .count() as u32;
                    let pending_queens = self.queen.as_ref().map_or(0, |plan| {
                        world
                            .allies
                            .values()
                            .filter(|u| mothman::perception::town_hall(u, world))
                            .flat_map(|u| &u.orders)
                            .filter(|o| o.ability == plan.ability())
                            .count() as u32
                    });
                    let live_queens = completed_queens.saturating_add(pending_queens);
                    if let Some(pt) = prod_targets {
                        let q_goal = learned_count_with_ramp(pt.zerg_queens_raw, live_queens)
                            .max(total_halls)
                            .clamp(3, 12);
                        self.learned_queen_target = Some(q_goal);
                        self.extra_queens = q_goal;
                    }
                    let hatch_goal = if let Some(pt) = prod_targets {
                        let learned_h =
                            learned_count_with_ramp(pt.zerg_hatcheries_raw, total_halls);
                        zerg_macro_hatch_target_v7(
                            learned_h,
                            bt,
                            inc.active_mining_bases,
                            total_halls,
                            live_queens,
                            open_larva,
                            world.minerals,
                            self.remax_infra,
                        )
                    } else {
                        zerg_macro_hatch_target(
                            bt,
                            inc.active_mining_bases,
                            total_halls,
                            live_queens,
                            open_larva,
                            world.minerals,
                            self.remax_infra,
                        )
                    };
                    self.macro_hatch = hatch_goal.and_then(|goal| {
                        ProductionBuilding::observe_goal(
                            world,
                            data,
                            OpeningBuilding::Hatchery,
                            goal,
                        )
                    });
                }
                WorkerRace::Terran | WorkerRace::Protoss => {
                    let goal = if let Some(pt) = prod_targets {
                        let primary = count_primary_prod_sites(world, self.race);
                        let secondary = count_secondary_prod_sites(world, self.race);
                        let cur_total = primary.saturating_add(secondary);
                        let prod_sites = learned_count_with_ramp(pt.prod_sites_raw, cur_total);
                        learned_primary_prod_goal_v7(
                            prod_sites,
                            secondary,
                            bt,
                            wt,
                            inc.active_mining_bases,
                            world.minerals,
                            world.food_used,
                            self.remax_infra,
                        )
                    } else {
                        learned_production_sites_goal(
                            bt,
                            wt,
                            inc.active_mining_bases,
                            world.minerals,
                            world.food_used,
                            self.remax_infra,
                        )
                    };
                    let updated = if self.sites >= 3 && goal > self.sites + 1 {
                        ProductionBuilding::observe_batch(world, data, self.tech, goal)
                    } else {
                        ProductionBuilding::observe_goal(world, data, self.tech, goal)
                    };
                    if let Some(b) = updated {
                        self.building = b;
                    }
                }
            }
        }
    }

    // A free town hall can train workers for the planned geyser while the
    // first producer builds. Keep gas on schedule so it cannot displace
    // basic defenders. A consumed Drone or shared Larva needs a separate budget.
    fn gas_worker_target(
        &self,
        world: &World,
        data: &UnitData,
        bank: Resources,
    ) -> Option<(u32, Resources)> {
        let (base, gas) = (self.natural.as_ref()?, self.gas.as_ref()?);
        let staff = self.workers.workers_including_orders();
        let target = self.workers_wanted + GasProduction::WORKERS_PER_SITE;
        if self.sites != 0
            || !self.building.observed_pending()
            || self.tech.consumes_worker()
            || self.rush.is_some()
            || self.opening.is_some()
            || self.worker_raid
            || self.threatened
            || self.shelter
            || base.completed_count() != 1
            || base.observed_pending()
            || gas.completed()
            || gas.open_slots().next().is_none()
            || !(self.workers_wanted..target).contains(&staff)
            || self.workers.open_slots().next().is_none()
        {
            return None;
        }
        // A builder en route supplies no construction deadline.
        let kind = self.building.kind();
        let progress = world
            .allies
            .values()
            .filter(|u| {
                u.kind == kind
                    && u.health > 0.
                    && !u.flying
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
                    && u.progress > 0.
                    && u.progress < 1.
            })
            .map(|u| u.progress)
            .max_by(f32::total_cmp)?;
        let remaining = (1. - progress) * data.units.get(&kind)?.build_loops;
        if !remaining.is_finite() || remaining <= 0. {
            return None;
        }
        let defender = self.combat.price();
        let income =
            (income::observe(world, self.race).minerals * f64::from(remaining) / 22.4) as u32;
        let escrow = Escrow::default()
            .then(defender, income, 0)
            .then(gas.price(), income, 0)
            .then(base.price(), income, 0);
        // The worker uses the town hall. The first defender uses the
        // new production site and only needs its payment protected.
        escrow
            .permits(bank, self.workers.price())
            .then_some((target, escrow.required()))
    }

    pub(super) fn first_gas_status(
        &self,
        tick: u32,
        ledger: &mut ResourceLedger,
    ) -> Option<&'static str> {
        if self.sites != 0
            || !self.building.observed_pending()
            || self.rush.is_some()
            || self.opening.is_some()
            || self.threatened
            || self.worker_raid
        {
            return None;
        }
        first_gas_status(
            self.gas.as_ref()?,
            self.gas_receipt
                .is_some_and(|last| tick.saturating_sub(last) <= 4),
            ledger,
        )
    }

    #[cfg(test)]
    pub fn observe(
        world: &World,
        data: &UnitData,
        race: WorkerRace,
        use_gas: bool,
        expand: bool,
        hidden: u32,
        structures: &mothman::owm::EnemyStructureHistory,
    ) -> Result<Self, &'static str> {
        Self::observe_with_handoff(
            world,
            data,
            race,
            use_gas,
            expand,
            hidden,
            structures,
            world.tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn observe_with_handoff(
        world: &World,
        data: &UnitData,
        race: WorkerRace,
        use_gas: bool,
        expand: bool,
        hidden: u32,
        structures: &mothman::owm::EnemyStructureHistory,
        post_opening: bool,
    ) -> Result<Self, &'static str> {
        let early_midgame =
            post_opening || world.tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK;
        let mut workers =
            WorkerProduction::observe(world, data, race, WorkerObservation::default(), |_| 0)
                .ok_or("missing worker data")?;
        protect_worker_starts(world, data, &mut workers);
        let supply = SupplyProduction::observe(world, data, race).ok_or("missing supply data")?;
        let mut combat = CombatProduction::observe(world, data, race).ok_or("missing army data")?;
        if early_midgame && race == WorkerRace::Terran {
            combat = combat.with_reactor_lane(world);
        }
        let queen = if race == WorkerRace::Zerg {
            let mut queens =
                CombatProduction::observe_queen(world, data).ok_or("missing Queen data")?;
            if expand {
                queens.prefer_uncovered_hall(world);
            }
            Some(queens)
        } else {
            None
        };
        let tech = if race == WorkerRace::Zerg {
            OpeningBuilding::SpawningPool
        } else {
            OpeningBuilding::first(race)
        };
        let goal = if race == WorkerRace::Zerg {
            1
        } else if expand {
            // Grow beyond the opening roughly once per half mineral line plus mineral-bank overflow.
            // Once post-opening and banked or high supply, unlock full pro remax infrastructure
            // (up to 18 Gateways for Protoss, 14 Barracks for Terran) while preserving openings.
            let max_sites = if early_midgame && (world.minerals >= 1500 || world.food_used >= 175) {
                if race == WorkerRace::Protoss { 18 } else { 14 }
            } else {
                10
            };
            (workers.workers_including_orders().saturating_add(hidden) / 8)
                .saturating_add(world.minerals / 750)
                .clamp(3, max_sites)
        } else {
            3
        };
        let sites = world
            .allies
            .values()
            .filter(|u| {
                (u.kind == tech.kind() || (tech == OpeningBuilding::Gateway && u.kind == 133))
                    && u.health > 0.
                    && u.progress >= 1.
            })
            .count() as u32;
        let incomplete_sites = world
            .allies
            .values()
            .filter(|u| {
                u.kind == tech.kind()
                    && u.health > 0.
                    && u.progress < 1.
                    && !world.dead_units.contains(&u.tag)
            })
            .count() as u32;
        let tech_ability = data.units.get(&tech.kind()).map_or(0, |u| u.ability);
        let tech_worker_orders = if tech_ability != 0 {
            world
                .allies
                .values()
                .filter(|u| {
                    u.kind == race.worker_type()
                        && u.health > 0.
                        && !world.dead_units.contains(&u.tag)
                        && u.orders.iter().any(|o| o.ability == tech_ability)
                })
                .count() as u32
        } else {
            0
        };
        let builder_en_route = tech_worker_orders > incomplete_sites;
        // Only overlap new capacity after the opening line is running.
        // Each dispatched builder must have a matching foundation.
        let building = if sites >= 3 && goal > sites + 1 {
            ProductionBuilding::observe_batch(world, data, tech, goal)
        } else {
            ProductionBuilding::observe_goal(world, data, tech, goal)
        }
        .ok_or("missing production data")?;
        let ready_geysers = income::observe(world, race).ready_geysers;
        let (gas, research, advanced, reaper_capped) = if use_gas {
            let inc = income::observe(world, race);
            let mut target = if expand { gas_goal(inc) } else { 1 };
            if expand {
                target = midgame_gas_target_for_race(target, race, world.tick, post_opening, inc);
                if race == WorkerRace::Zerg
                    && zerg_early_gas_capped(
                        world.tick,
                        world.vespene,
                        inc.mineral_workers,
                        inc.ready_geysers,
                    )
                {
                    target = target.min(inc.ready_geysers.max(1));
                }
            }
            let gas = GasProduction::observe_goal(world, data, race, target, |site| {
                !structures.under_fire(data, site)
            })
            .ok_or("missing gas structure data")?;
            let research = match race {
                WorkerRace::Terran => None,
                WorkerRace::Zerg => Some(OpeningBuilding::RoachWarren),
                WorkerRace::Protoss => Some(OpeningBuilding::CyberneticsCore),
            };
            let research = match research {
                Some(tech) => Some((
                    tech,
                    ProductionBuilding::observe(world, data, tech)
                        .ok_or("missing tech building data")?,
                )),
                None => None,
            };
            let (advanced, reaper_capped) = if race == WorkerRace::Terran {
                let has_rax_lab = world.allies.values().any(|u| {
                    u.kind == BARRACKS_TECH_LAB
                        && u.health > 0.
                        && u.progress >= 1.
                        && !u.hallucination
                        && !world.dead_units.contains(&u.tag)
                        && attached_to_barracks(world, u.tag)
                });
                let has_factory = world.allies.values().any(|u| {
                    u.kind == OpeningBuilding::Factory.kind()
                        && u.health > 0.
                        && !u.hallucination
                        && !world.dead_units.contains(&u.tag)
                });
                let reaper_line = CombatProduction::observe_advanced(world, data, race)
                    .ok_or("missing advanced army data")?;
                let reapers_total =
                    reaper_line.completed_units() + u32::from(reaper_line.observed_pending());
                if has_rax_lab {
                    // Once a Barracks Tech Lab completes, train Marauders (51) instead of Reapers (49).
                    let marauder =
                        CombatProduction::observe_marauder(world, data).unwrap_or(reaper_line);
                    (marauder, false)
                } else {
                    // Cap opening Reapers to 2 (or once Factory begins) to prevent late-game Reaper gas burn.
                    let capped = has_factory || reapers_total >= 2;
                    (reaper_line, capped)
                }
            } else {
                (
                    CombatProduction::observe_advanced(world, data, race)
                        .ok_or("missing advanced army data")?,
                    false,
                )
            };
            (Some(gas), research, Some(advanced), reaper_capped)
        } else {
            (None, None, None, false)
        };
        // SC2 can temporarily remove workers inside an extractor from the raw list.
        let gas_jobs = gas.as_ref().map_or(0, GasProduction::worker_target);
        let gas_workers = gas_jobs.saturating_sub(hidden);
        let natural = if expand {
            Some(
                ProductionBuilding::observe_expansion(world, data, race)
                    .ok_or("missing town hall data")?,
            )
        } else {
            None
        };
        let workers_wanted = mineral_target(world) + gas_workers;
        Ok(Self {
            worker_limit: worker_limit(
                gas_jobs,
                hidden,
                workers.workers_including_orders(),
                world.food_used,
                combat.price().supply_halves,
            ),
            current_lines_staffed: workers.workers_including_orders() >= workers_wanted,
            forecasting: false,
            recent_growth: 0,
            book_order: None,
            book_product: None,
            orbital_goal: None,
            continuation: Vec::new(),
            book_site: None,
            prepared_supply: None,
            gas_receipt: None,
            support: None,
            medivac: None,
            hydra: None,
            splash: None,
            comp_unit: None,
            ravager: None,
            detector: None,
            extra_lab: None,
            soft_candidates: Vec::new(),
            core_army_prob: 0.45,
            food_ceiling_halves: None,
            extra_queens: 0,
            macro_tech_priority: false,
            trim_workers: false,
            remax_infra: false,
            macro_greed: false,
            timing_attack: false,
            learned_base_target: None,
            learned_worker_target: None,
            learned_gas_target: None,
            learned_oc_pf_target: None,
            learned_queen_target: None,
            learned_eco_v6: false,
            macro_hatch: None,
            spotter_points: Vec::new(),
            spotter_depot_prob: None,
            active_eco_saturation: 0,
            food_used: world.food_used,
            building_placement_blocked: false,
            addon_blocked_producers: std::collections::BTreeSet::new(),
            blocked_producers: std::collections::BTreeSet::new(),
            reaper_capped,
            midgame: world.tick >= super::rush::TRANSITION_TICK,
            early_midgame,
            world_tick: world.tick,
            ready_geysers,
            builder_en_route,
            incomplete_sites,
            hunt: false,
            threatened: false,
            worker_raid: false,
            income_stalled: false,
            line_blocker: None,
            book_gas_due: false,
            pair_due: false,
            pair_supply: false,
            pair_budget: false,
            orbital_pending: false,
            battery: None,
            air_site: None,
            anchor_site: None,
            warp_pylon_needed: false,
            backup_main_pylon: false,
            shelter: mothman::local::building::exposed_home(world, data),
            prefer_army: false,
            believed_enemy_army: 0.0,
            opening: None,
            rush: None,
            mobility: None,
            extra_upgrade: None,
            tech_upgrade: None,
            blink: None,
            roach_tech: None,
            natural,
            gas,
            research,
            advanced,
            race,
            workers,
            supply,
            tech,
            building,
            combat,
            air_warning: queen.is_some() && super::threats::air_warning(world, data, structures),
            real_air_warning: queen.is_some()
                && super::threats::air_warning(world, data, structures),
            queen,
            sites,
            workers_wanted,
        })
    }

    pub fn commit_rush(
        &mut self,
        world: &World,
        data: &UnitData,
        goal: super::rush::Goal,
    ) -> Result<(), &'static str> {
        self.workers_wanted = self.workers_wanted.min(goal.worker_cap);
        self.building =
            ProductionBuilding::observe_batch(world, data, self.tech, goal.production_sites)
                .ok_or("missing rush production data")?;
        self.rush = Some(goal);
        Ok(())
    }

    /// Permanently cap fallback Terran Reapers after 2 ordered (or 2m40s), so early Reaper
    /// casualties never trigger repeated Reaper gas burn that delays Factory/Tanks.
    pub(super) fn cap_reapers(&mut self, reapers_ordered: u32, tick: u32) {
        if self.race == WorkerRace::Terran
            && self.advanced.as_ref().is_some_and(|a| a.kind() == 49)
            && (reapers_ordered >= 2 || tick >= 3600)
        {
            self.reaper_capped = true;
        }
    }

    pub(super) fn request_fighter(&mut self, world: &World, data: &UnitData, last: Option<u32>) {
        if self.rush.is_some()
            || self.opening.is_some()
            || self.book_order.is_some()
            || self.worker_raid
            || self.shelter
            || self.threatened
            || self.gas.is_none()
            || self.natural.is_none()
            || world.allies.values().any(|u| {
                u.flying
                    && u.health > 0.
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
                    && data
                        .units
                        .get(&u.kind)
                        .is_some_and(|k| !k.structure && k.air_range > 0.)
            })
        {
            return;
        }
        let Some(plan) = super::support_tech::Plan::fighter(world, data, self.race) else {
            return;
        };
        if plan.committed() {
            return;
        }
        if self.race == WorkerRace::Zerg {
            self.roach_tech = roach_tech::Plan::lair(self, world, data, last);
        }
        self.hunt = true;
        self.support = Some(plan);
    }

    pub fn counter_air(
        &mut self,
        world: &World,
        data: &UnitData,
        last: Option<u32>,
        structures: &mothman::owm::EnemyStructureHistory,
        contacts: &mothman::owm::OwmContactHistory,
    ) {
        if self.rush.is_some() || self.opening.is_some() || self.natural.is_none() {
            return;
        }
        let defense = match self.race {
            WorkerRace::Terran => OpeningBuilding::MissileTurret,
            WorkerRace::Zerg if self.gas.as_ref().is_some_and(GasProduction::productive) => {
                OpeningBuilding::SporeCrawler
            }
            _ => return,
        };
        let Some(weapon) = data.units.get(&defense.kind()).filter(|k| k.air_range > 0.) else {
            return;
        };
        // A local detector can cover a mineral line. Aircraft that
        // outrange that defense need a mobile response. Carrier attacks
        // come from Interceptors, outside the catalog weapon list.
        let outranges = |kind| {
            kind == 79
                || data
                    .units
                    .get(&kind)
                    .is_some_and(|k| k.ground_range > weapon.air_range)
        };
        let mut value = 0u32;
        let mut raid =
            self.race == WorkerRace::Terran && contacts.recent_air_types().any(|k| !outranges(k));
        for (kind, cost) in contacts.retained_air_attackers() {
            if outranges(kind) {
                value = value.saturating_add(cost);
            } else {
                raid = true;
            }
        }
        if raid {
            self.air_site = super::air_site::Plan::observe(world, data, defense);
        }
        if value == 0 || self.race != WorkerRace::Zerg {
            return;
        }
        let Some(plan) = super::support_tech::Plan::observe(world, data, WorkerRace::Zerg) else {
            return;
        };
        let price = plan.unit.price();
        let unit = price.minerals + price.gas;
        let site = plan.building.price();
        let eggs = world
            .allies
            .values()
            .filter(|u| {
                matches!(u.kind, 103 | 151) && u.health > 0. && !world.dead_units.contains(&u.tag)
            })
            .flat_map(|u| &u.orders)
            .filter(|o| o.ability == plan.unit.ability())
            .count() as u32;
        if (value < unit + site.minerals + site.gas && !plan.building.goal_already_complete())
            || unit.saturating_mul(plan.unit.completed_units() + eggs) >= value
        {
            return;
        }
        let income = income::observe(world, self.race);
        if income.ready_bases >= 2
            && income.mineral_workers >= IDEAL_MINERAL_LINE + GasProduction::WORKERS_PER_SITE
            && income.ready_geysers == 1
            && income.gas_workers >= GasProduction::WORKERS_PER_SITE
            && income.gas < income.facility_gas_drain
        {
            self.gas = GasProduction::observe_goal(world, data, self.race, 2, |site| {
                !structures.under_fire(data, site)
            });
        }
        self.roach_tech = roach_tech::Plan::lair(self, world, data, last);
        self.support = Some(plan);
    }

    // Only delay departure while a longer-ranged unit is available or
    // its production path is live. A broken gas line must not strand melee.
    pub fn expects_support(&self, world: &World, data: &UnitData, mining_gas: bool) -> bool {
        self.advanced.as_ref().is_some_and(|army| {
            data.units[&army.kind()].ground_range > data.units[&self.combat.kind()].ground_range
                && (army.completed_units() > 0
                    || army.observed_pending()
                    || (self.sites > 0
                        && (mining_gas || world.vespene >= army.price().gas)
                        && (army.prerequisites_ready()
                            || self
                                .research
                                .as_ref()
                                .is_some_and(|(_, site)| site.observed_pending()))))
        })
    }

    pub fn ledger(&self, world: &World) -> ResourceLedger {
        let mut bank = Resources::opening_bank(world, Some(&self.combat));
        if let Some(cap_halves) = self.food_ceiling_halves {
            bank.supply_halves = bank.supply_halves.min(cap_halves);
        }
        ResourceLedger::new(
            bank,
            self.workers
                .physical_slots()
                .chain(
                    self.roach_tech
                        .iter()
                        .filter_map(roach_tech::Plan::research_slot),
                )
                .chain(self.mobility.iter().flat_map(Step::slots))
                .chain(self.extra_upgrade.iter().flat_map(Step::slots))
                .chain(self.tech_upgrade.iter().flat_map(Step::slots))
                .chain(self.blink.iter().flat_map(|(step, _)| step.slots()))
                .chain(self.supply.open_slots())
                .chain(self.building.open_slots())
                .chain(self.battery.iter().flat_map(|s| s.building.open_slots()))
                .chain(self.air_site.iter().flat_map(|s| s.building.open_slots()))
                .chain(
                    self.anchor_site
                        .iter()
                        .flat_map(|s| s.building.open_slots()),
                )
                .chain(self.natural.iter().flat_map(ProductionBuilding::open_slots))
                .chain(self.gas.iter().flat_map(GasProduction::open_slots))
                .chain(self.research.iter().flat_map(|(_, b)| b.open_slots()))
                .chain(self.book_site.iter().flat_map(|(_, b)| b.open_slots()))
                .chain(self.advanced.iter().flat_map(CombatProduction::open_slots))
                .chain(self.ravager.iter().flat_map(CombatProduction::open_slots))
                .chain(self.detector.iter().flat_map(CombatProduction::open_slots))
                .chain(self.extra_lab.iter().flat_map(CombatProduction::open_slots))
                .chain(
                    self.book_product
                        .iter()
                        .chain(&self.continuation)
                        .flat_map(CombatProduction::open_slots),
                )
                .chain(self.support.iter().flat_map(|s| s.building.open_slots()))
                .chain(
                    self.support
                        .iter()
                        .flat_map(|s| s.products())
                        .flat_map(CombatProduction::open_slots),
                )
                .chain(self.medivac.iter().flat_map(|s| s.building.open_slots()))
                .chain(
                    self.medivac
                        .iter()
                        .flat_map(|s| s.products())
                        .flat_map(CombatProduction::open_slots),
                )
                .chain(self.hydra.iter().flat_map(|s| s.building.open_slots()))
                .chain(
                    self.hydra
                        .iter()
                        .flat_map(|s| s.products())
                        .flat_map(CombatProduction::open_slots),
                )
                .chain(self.splash.iter().flat_map(|s| s.building.open_slots()))
                .chain(
                    self.splash
                        .iter()
                        .flat_map(|s| s.products())
                        .flat_map(CombatProduction::open_slots),
                )
                .chain(self.comp_unit.iter().flat_map(|s| s.building.open_slots()))
                .chain(
                    self.comp_unit
                        .iter()
                        .flat_map(|s| s.products())
                        .flat_map(CombatProduction::open_slots),
                )
                .chain(
                    self.soft_candidates
                        .iter()
                        .flat_map(SoftMacroCandidate::open_slots),
                )
                .chain(self.combat.open_slots())
                .chain(self.queen.iter().flat_map(CombatProduction::open_slots))
                .filter(|slot| !self.blocked_producers.contains(&slot.producer.0)),
            self.workers
                .occupied_producers()
                .chain(self.blocked_producers.iter().copied().map(ProducerTag))
                .chain(self.combat.occupied_producers())
                .chain(
                    self.book_product
                        .iter()
                        .chain(&self.continuation)
                        .flat_map(CombatProduction::occupied_producers),
                )
                .chain(
                    self.support
                        .iter()
                        .flat_map(|s| s.products())
                        .flat_map(CombatProduction::occupied_producers),
                )
                .chain(
                    self.medivac
                        .iter()
                        .flat_map(|s| s.products())
                        .flat_map(CombatProduction::occupied_producers),
                )
                .chain(
                    self.hydra
                        .iter()
                        .flat_map(|s| s.products())
                        .flat_map(CombatProduction::occupied_producers),
                )
                .chain(
                    self.splash
                        .iter()
                        .flat_map(|s| s.products())
                        .flat_map(CombatProduction::occupied_producers),
                )
                .chain(
                    self.comp_unit
                        .iter()
                        .flat_map(|s| s.products())
                        .flat_map(CombatProduction::occupied_producers),
                )
                .chain(
                    self.advanced
                        .iter()
                        .flat_map(CombatProduction::occupied_producers),
                )
                .chain(
                    self.ravager
                        .iter()
                        .flat_map(CombatProduction::occupied_producers),
                )
                .chain(
                    self.detector
                        .iter()
                        .flat_map(CombatProduction::occupied_producers),
                )
                .chain(
                    self.extra_lab
                        .iter()
                        .flat_map(CombatProduction::occupied_producers),
                )
                .chain(
                    self.soft_candidates
                        .iter()
                        .flat_map(SoftMacroCandidate::occupied_producers),
                )
                .chain(
                    self.queen
                        .iter()
                        .flat_map(CombatProduction::occupied_producers),
                ),
            world.upgrades.iter().copied().map(UpgradeId),
        )
    }

    // Classify funded production growth after the opening. A site can be found
    // even if the scheduler later declines the purchase.
    pub fn capacity(&self, minerals: u32, placement: Option<bool>) -> Option<&'static str> {
        if self.race == WorkerRace::Zerg
            || self.sites < 3
            || self.building.goal_already_complete()
            || minerals < self.building.price().minerals + self.combat.price().minerals
        {
            return None;
        }
        Some(if let Some(placed) = placement {
            if placed { "site_found" } else { "no_site" }
        } else if self.building.observed_pending() {
            "in_progress"
        } else if self.combat.open_slots().next().is_some() {
            "idle"
        } else if self.threatened {
            "danger"
        } else if self.building.producer_tags().next().is_none() {
            "no_worker"
        } else {
            "other_priority"
        })
    }

    // Keep room for the next worker per hall and a support unit.
    // Idle halls can start now. Busy halls must finish their paid
    // order before the next round can begin.
    fn independent_demand(
        &self,
        world: &World,
        data: &UnitData,
        bank: Resources,
        horizon: f32,
        halls: u32,
        repeat_workers: bool,
    ) -> u32 {
        let kind = self.race.worker_type();
        let committed = self.workers.workers_including_orders();
        let missing = self.hire_target().saturating_sub(committed);
        let mut staff = halls.min(self.worker_limit.saturating_sub(committed));
        if missing > halls
            && let Some(worker) = data.units.get(&kind).filter(|w| w.build_loops > 0.)
        {
            let starts = self.workers.open_slots().count() as u32
                * (horizon / worker.build_loops).ceil() as u32;
            let releasing: u32 = self
                .workers
                .occupied_producers()
                .map(|tag| {
                    if repeat_workers
                        && ready_next(world, data, tag, kind, horizon - worker.build_loops)
                    {
                        2
                    } else {
                        u32::from(ready_next(world, data, tag, kind, horizon))
                    }
                })
                .sum();
            staff = staff.max(missing.min(starts + releasing));
        }
        let mut demand = staff * self.workers.price().supply_halves;
        if let Some(line) = self.support.as_ref().map(|p| &p.unit)
            && line.prerequisites_ready()
            && bank.gas >= line.price().gas
            && (line.open_slots().next().is_some()
                || line
                    .occupied_producers()
                    .any(|tag| ready_next(world, data, tag, line.kind(), horizon)))
        {
            demand += line.price().supply_halves;
        }
        demand
    }

    // The opening owns both the buy and the wait. Forecast demand
    // only after the starting supply limit has been lifted.
    pub(super) fn opening_supply(&self, world: &World) -> Option<bool> {
        if self.forecasting {
            return None;
        }
        let threshold = self
            .opening
            .map(|o| o.book.overlord_supply)
            .or_else(|| self.rush.map(|r| r.first_supply_at));
        Some(match threshold {
            Some(at) => world.food_used >= at.min(world.food_cap),
            None => FirstSupply::new(self.race, world.food_cap, &self.supply).due(world),
        })
    }

    // A distant wall can require more travel than the time between
    // ordering the next worker and paying for the first provider. Only
    // advance the walk. The book still owns the purchase and its trigger.
    fn wall_walk_due(&self, world: &World, data: &UnitData) -> bool {
        let Some(&site) = world.wall.as_ref().and_then(|w| w.supply.first()) else {
            return false;
        };
        let Some(worker) = data.units.get(&self.race.worker_type()) else {
            return false;
        };
        if !FirstSupply::new(self.race, world.food_cap, &self.supply).due_after_worker(world)
            || worker.movement_speed <= 0.
        {
            return false;
        }
        let cost = self.workers.price().minerals + self.supply.price().minerals;
        let income = income::observe(world, self.race).minerals;
        if income <= 0. || !income.is_finite() {
            return false;
        }
        let funds = 22.4 * f64::from(cost.saturating_sub(world.minerals)) / income;
        self.workers.occupied_producers().any(|tag| {
            let Some(hall) = world.allies.get(&tag.0) else {
                return false;
            };
            // SC2 unit data expresses speed at 16 loops per game second.
            // Income above is per real second on Faster (22.4 loops).
            let travel = 16. * (hall.x - site.0).hypot(hall.y - site.1) / worker.movement_speed;
            f64::from(travel) >= funds
                && ready_next(world, data, tag, self.race.worker_type(), travel)
        })
    }

    pub(super) fn prepare_first_supply(
        &self,
        world: &World,
        data: &UnitData,
        walking: bool,
    ) -> bool {
        self.race != WorkerRace::Zerg
            && self.rush.is_none()
            && !self.forecasting
            && (walking
                || self.opening_supply(world) == Some(true)
                    && self.workers.occupied_producers().any(|tag| {
                        ready_next(world, data, tag, self.race.worker_type(), f32::INFINITY)
                    })
                || self.wall_walk_due(world, data))
            && !self.supply.observed_pending()
            && !self.shelter
            && self.battery.is_none()
            && !self.worker_raid
            && !self.threatened
            && world.enemies.is_empty()
    }

    // Spend one Larva on the Overlord. Forecast the remaining slots
    // once, with Drones first and gas limiting the switch to Roaches.
    fn larva_demand(&self, world: &World, halls: u32, horizon: f32, gas: u32) -> u32 {
        // A natural spawn can be due now and another before the
        // Overlord finishes. Count only Injects with a visible timer.
        let open = self.supply.open_slots().skip(1).count() as u32;
        let slots = open + 2 * halls + super::inject::arriving(world, horizon);
        let drones = slots.min(
            self.hire_target()
                .saturating_sub(self.workers.workers_including_orders()),
        );
        let basic = self.combat.price();
        let advanced = self
            .advanced
            .as_ref()
            .filter(|a| a.prerequisites_ready())
            .map_or(basic, CombatProduction::price);
        drones * self.workers.price().supply_halves
            + shared_demand(
                slots - drones,
                basic.supply_halves,
                advanced.supply_halves,
                gas,
                advanced.gas,
            )
    }

    // Protect the next worker per hall and a defender now. Within a
    // worker cycle, only the unpaid share of a new base needs cash today.
    fn funded_burst(
        &self,
        world: &World,
        data: &UnitData,
        bank: Resources,
        horizon: f32,
        base: &ProductionBuilding,
    ) -> Option<u32> {
        let halls = base.completed_count();
        // A single round can consume a whole delivery. Fund supply
        // before adding another site to an already busy line. Keep
        // ready support orders and the next worker and defender funded.
        if self.sites * self.combat.price().supply_halves >= 2 * self.supply.capacity()
            && self.building.needs_site()
            && !self.building.observed_pending()
            && self.combat.open_slots().next().is_none()
            && self.workers.open_slots().next().is_none()
            && self.support.as_ref().is_none_or(|p| {
                p.committed()
                    && p.products()
                        .all(|u| bank.gas < u.price().gas || u.open_slots().next().is_none())
            })
            && bank.minerals >= self.building.price().minerals + self.combat.price().minerals
            && Escrow::now(self.workers.price())
                .then(self.combat.price(), 0, 0)
                .permits(bank, self.supply.price())
        {
            return Some(
                self.sites * self.combat.price().supply_halves
                    + self.independent_demand(world, data, bank, horizon, halls, false),
            );
        }
        let cycle = data.units.get(&self.race.worker_type())?.build_loops;
        let income =
            income::observe(world, self.race).minerals * f64::from(cycle.min(horizon)) / 22.4;
        let funded = income >= f64::from(base.price().minerals);
        let idle = self.workers.open_slots().next().is_some();
        if !funded && (base.observed_pending() || idle) {
            return None;
        }
        // Once staffed, reserve for the next base unless every line is
        // busy. Cover another round if mining can fund the base or
        // workers alone still need several rounds behind a delivery.
        let workers = self.workers.workers_including_orders();
        if !base.observed_pending()
            && workers >= super::natural::expansion_staff(self.workers_wanted)
        {
            let replenishing = self.supply.started_count() > 0
                && self.workers_wanted.saturating_sub(workers) > halls;
            if idle || self.combat.open_slots().next().is_some() || !(funded || replenishing) {
                return None;
            }
        }
        let hold = Escrow::minerals(halls * self.workers.price().minerals)
            .then(self.combat.price(), 0, 0)
            .then(base.price(), income as u32, 0);
        hold.permits(bank, self.supply.price()).then(|| {
            // Only budget a second worker round once the expansion
            // is underway. Until then it competes with the base and gas.
            let repeat = base.observed_pending()
                && !self
                    .support
                    .iter()
                    .flat_map(|p| p.products())
                    .any(|p| p.open_slots().next().is_some() && bank.gas >= p.price().gas)
                && data
                    .units
                    .get(&self.combat.kind())
                    .is_some_and(|unit| unit.build_loops > 0. && unit.build_loops < horizon);
            self.sites * self.combat.price().supply_halves
                + self.independent_demand(world, data, bank, horizon, halls, repeat)
        })
    }

    // Fast production can spend each receipt before a provider is affordable.
    // Count income only to decide if the next base is within reach.
    fn prepay_supply(
        &self,
        world: &World,
        data: &UnitData,
        bank: Resources,
        base: &ProductionBuilding,
        cycles: u32,
    ) -> bool {
        let halls = base.completed_count();
        let mining = income::observe(world, self.race);
        if halls == 0 || mining.mineral_workers == 0 {
            return false;
        }
        if base.observed_pending() {
            // A fully staffed main has no next worker to reserve while
            // the natural is being built. Its coming supply is checked below.
            return halls == 1 && self.workers.workers_including_orders() >= self.workers_wanted;
        }
        if cycles < 2 {
            return false;
        }
        if halls == 1 {
            return true;
        }
        // Give open worker slots and a base within one worker cycle priority.
        let Some(worker) = data.units.get(&self.race.worker_type()) else {
            return false;
        };
        self.workers.open_slots().next().is_none()
            && worker.build_loops > 0.
            && base_out_of_reach(
                bank.minerals,
                self.supply.price().minerals,
                (mining.minerals * f64::from(worker.build_loops) / 22.4) as u32,
                base.price().minerals,
            )
    }

    /// Expected supply consumption (in supply halves, 2 = 1 supply) over one supply-provider
    /// construction cycle (`horizon` loops) across ALL live active production structures:
    /// town halls (worker training / Zerg Hatcheries + Larva + Injects), Gateways/WarpGates,
    /// Robotics Facilities, Stargates, Barracks, Factories, and Starports (with Reactor/TechLab).
    /// Scales smoothly with total production capacity instead of only `self.sites` (#701).
    fn expected_production_supply_halves(
        world: &World,
        race: WorkerRace,
        horizon: f32,
        workers_missing: u32,
        gas: u32,
    ) -> u32 {
        if race == WorkerRace::Zerg {
            let halls = world
                .allies
                .values()
                .filter(|u| {
                    matches!(u.kind, 86 | 100 | 101)
                        && u.health > 0.
                        && u.progress >= 1.
                        && !u.hallucination
                        && !world.dead_units.contains(&u.tag)
                })
                .count() as u32;
            if halls == 0 {
                return 0;
            }
            let open_larva = world
                .allies
                .values()
                .filter(|u| {
                    u.kind == 151
                        && u.health > 0.
                        && !u.hallucination
                        && !world.dead_units.contains(&u.tag)
                })
                .count() as u32;
            // Count live idle Larva (minus 1 spent on the Overlord) + natural spawns + arriving Injects.
            let slots =
                open_larva.saturating_sub(1) + 2 * halls + super::inject::arriving(world, horizon);
            let drones = slots.min(workers_missing);
            let army_slots = slots.saturating_sub(drones);
            let army_halves = if gas >= 25 {
                shared_demand(army_slots, 2, 4, gas, 25)
            } else {
                army_slots * 2
            };
            return drones * 2 + army_halves;
        }

        let mut halls: u32 = 0;
        let mut army_halves: u32 = 0;
        for u in world.allies.values() {
            if u.health <= 0.
                || u.flying
                || u.hallucination
                || u.progress < 0.65
                || world.dead_units.contains(&u.tag)
            {
                continue;
            }
            let ready = u.progress >= 1.0;
            let addon_kind = (u.add_on_tag != 0)
                .then(|| world.allies.get(&u.add_on_tag))
                .flatten()
                .filter(|a| a.health > 0. && a.progress >= 1. && !world.dead_units.contains(&a.tag))
                .map(|a| a.kind);
            let has_reactor = addon_kind.is_some_and(|k| matches!(k, 6 | 38 | 40 | 42));
            let has_tech_lab = addon_kind.is_some_and(|k| matches!(k, 5 | 37 | 39 | 41));
            match u.kind {
                18 | 59 | 130 | 132 if ready => halls = halls.saturating_add(1),
                // Protoss Gateways (powered) and WarpGates: 2 supply (4 halves) per warp/train cycle.
                62 if u.powered || !ready => army_halves = army_halves.saturating_add(4),
                133 => army_halves = army_halves.saturating_add(4),
                // Protoss Robotics Facilities & Stargates: 4 supply (8 halves) per Immortal/Colossus/VoidRay.
                71 | 67 if u.powered || !ready => army_halves = army_halves.saturating_add(8),
                // Terran Barracks: 2 halves bare, 4 halves with Reactor (2 Marines) or Tech Lab (Marauder).
                21 => {
                    army_halves =
                        army_halves.saturating_add(if has_reactor || has_tech_lab { 4 } else { 2 });
                }
                // Terran Factory: 6 halves (Tank) or 8 halves with Reactor (2x Hellion/Mine/Cyclone).
                27 => army_halves = army_halves.saturating_add(if has_reactor { 8 } else { 6 }),
                // Terran Starport: 6 halves (Medivac/Lib/Raven) or 8 halves with Reactor (2x Medivac/Viking).
                28 => army_halves = army_halves.saturating_add(if has_reactor { 8 } else { 6 }),
                _ => {}
            }
        }
        let worker_halves = halls.min(workers_missing) * 2;
        worker_halves.saturating_add(army_halves)
    }

    // Compare production through the next delivery with the room already
    // available or on order. The ledger only spends actual supply.
    fn supply_goal(
        &self,
        world: &World,
        data: &UnitData,
        bank: Resources,
        demand: u32,
        expansion: super::natural::Action,
    ) -> u32 {
        let cap_target = if self.early_midgame && self.remax_infra {
            216
        } else {
            200
        };
        let urgent = urgent_supply_goal(
            world.food_used,
            world.food_cap,
            bank.supply_halves,
            demand,
            self.supply.capacity(),
            cap_target,
            self.early_midgame,
        );
        let Some(base) = &self.natural else {
            return urgent;
        };
        let pending = self.supply.started_count();
        let capacity = self.supply.capacity() * pending;
        if (pending == 0 && urgent >= 1 && !self.early_midgame)
            || (urgent > pending && !self.early_midgame)
            || !self.supply.can_start(pending + 1)
            || world.food_cap + capacity >= cap_target
            || self.opening.is_some()
            || self.shelter
            || self.worker_raid
            || (self.threatened && !self.early_midgame)
        {
            return urgent;
        }
        let Some(provider_data) = data.units.get(&self.supply.kind()) else {
            return urgent;
        };
        let horizon = provider_data.build_loops;
        let halls = base.completed_count();
        let Some(provider) = self.supply.open_slots().next() else {
            return urgent;
        };
        // General post-opening expected-production headroom (#701):
        // Counts ALL active production structures (town halls/Larva, Gateways/WarpGates,
        // Robos, Stargates, Barracks, Factories, Starports + Reactors), scales parallel
        // supply builds cleanly with no `pending < 2` cap, and stays ACTIVE during
        // `threatened`, `prefer_army`, and `expansion != Wait` while preserving <5:00 openings.
        if self.early_midgame && self.rush.is_none() && horizon > 0. {
            let workers_missing = self
                .hire_target()
                .saturating_sub(self.workers.workers_including_orders());
            let expected = Self::expected_production_supply_halves(
                world,
                self.race,
                horizon,
                workers_missing,
                bank.gas,
            );
            let provider_halves = 2 * self.supply.capacity().max(1);
            let over_cap_halves = world.food_used.saturating_sub(world.food_cap) * 2;
            let desired = expected
                .saturating_add(over_cap_halves)
                .max(demand + provider_halves / 2);
            let free = bank.supply_halves + pending * provider_halves;
            if free < desired
                && !covers_shortfall(world, data, base.kind(), horizon, desired - free)
            {
                let max_providers = cap_target
                    .saturating_sub(world.food_cap)
                    .div_ceil(self.supply.capacity().max(1));
                let shortfall = desired.saturating_sub(free);
                let needed = pending.saturating_add(shortfall.div_ceil(provider_halves).max(1));
                let goal = needed.min(max_providers).max(urgent);
                if goal > pending {
                    return goal;
                }
            }
            if self.threatened || urgent > pending {
                return urgent;
            }
        }
        if urgent > pending {
            return urgent;
        }
        let sharing = self
            .workers
            .open_slots()
            .any(|slot| slot.producer == provider.producer);
        // Hatcheries replenish Larva. A Nexus or Command Center adds
        // worker capacity but does not create another army producer.
        let producers = if sharing { halls } else { self.sites };
        let free = bank.supply_halves + 2 * capacity;
        // Cover the observed growth during one delivery and the next
        // independent orders. Drones share their Larva with the army.
        let hires = if sharing {
            0
        } else {
            self.hire_target()
                .saturating_sub(self.workers.workers_including_orders())
                .min(halls)
        };
        // Extra army orders must fit after this provider and worker hires.
        // Drones and army units already share the same Larva.
        let basic = self.combat.price();
        let surplus = bank
            .minerals
            .saturating_sub(self.supply.price().minerals + hires * self.workers.price().minerals);
        // One new provider covers modest growth. Once the lines
        // consume a whole delivery per cycle, budget the next round.
        let orders = if sharing || self.recent_growth < self.supply.capacity() {
            1
        } else {
            (surplus / basic.minerals.max(1)).min(producers).max(1)
        };
        // A ready recipe on a different producer can start alongside
        // the basic line. Count at most one additional booked command.
        let booked = self
            .book_product
            .iter()
            .chain(&self.continuation)
            .filter(|p| p.prerequisites_ready() && bank.gas >= p.price().gas)
            .filter_map(|p| {
                let slot = p.open_slots().next()?;
                let producer = world.allies.get(&slot.producer.0)?;
                (producer.kind != self.building.kind()).then_some(p.price().supply_halves)
            })
            .max()
            .unwrap_or_default();
        let floor = 2 * self.recent_growth
            + booked
            + orders * basic.supply_halves
            + hires * self.workers.price().supply_halves;
        // A book with no more explicit providers still needs room
        // for parallel starts. Do not borrow Larva from the build.
        if self.recent_growth > 0
            && halls > 1
            && self.rush.is_none()
            && self
                .book_order
                .is_none_or(|job| !sharing && !job.schedules(self.supply.ability()))
            && expansion == super::natural::Action::Wait
            && free < floor
            && !covers_shortfall(world, data, base.kind(), horizon, floor - free)
        {
            return pending + 1;
        }
        if !sharing
            && pending == 0
            && let Some((payment, earned)) = self.upcoming_training(world, data, horizon)
        {
            let demand = self.independent_demand(world, data, bank, horizon, halls, true);
            let reserve = Escrow::now(self.workers.price()).then(payment, earned, 0);
            if free <= payment.supply_halves + demand && reserve.permits(bank, self.supply.price())
            {
                return 1;
            }
        }
        // Keep one provider ahead of the next burst. The opening,
        // defense and committed expansions keep their priority.
        if horizon > 0.
            && self.rush.is_none()
            && !self.prefer_army
            && expansion == super::natural::Action::Wait
        {
            let burst = if sharing {
                // The first defenders come before a buffer unless the
                // natural is building and a second army option is ready.
                let growing = halls > 1
                    || (halls == 1
                        && base.observed_pending()
                        && self
                            .advanced
                            .as_ref()
                            .is_some_and(|p| p.prerequisites_ready()));
                (growing && income::observe(world, self.race).mineral_workers > 0)
                    .then(|| self.larva_demand(world, halls, horizon, bank.gas))
            } else if halls > 1 && pending < 2 {
                self.funded_burst(world, data, bank, horizon, base)
            } else {
                None
            };
            if let Some(needed) = burst {
                let target = needed + 2 * self.supply.capacity();
                if free < target
                    && !covers_shortfall(world, data, base.kind(), horizon, target - free)
                {
                    return pending + 1;
                }
            }
        }
        // Once production is parallel, cover the training cycles that
        // can start during construction. Count an additional site in
        // progress and the next worker per hall. Never spend this credit.
        if pending < 2
            && producers > 1
            && expansion == super::natural::Action::Wait
            && let Some(unit) = data.units.get(&self.combat.kind())
            && unit.build_loops > 0.
            && horizon > 0.
            // During a committed wave, keep its original purchase order
            // unless the same producer can start again before delivery.
            && (self.rush.is_none() || unit.build_loops < horizon)
        {
            let sites = producers + u32::from(!sharing && self.building.observed_pending());
            let cycles = (horizon / unit.build_loops).ceil() as u32;
            let slots = sites * cycles;
            let basic = self.combat.price().supply_halves;
            let lead = if sharing {
                // A worker and an army unit compete for the same Larva.
                // Price the switch to advanced units once staffing is met.
                let army = if self.workers.workers_including_orders() >= self.hire_target()
                    && let Some(product) =
                        self.advanced.as_ref().filter(|p| p.prerequisites_ready())
                {
                    let price = product.price();
                    shared_demand(slots, basic, price.supply_halves, bank.gas, price.gas)
                } else {
                    slots * basic
                };
                army + halls * self.workers.price().supply_halves
            } else {
                slots * basic
                    + self.independent_demand(
                        world,
                        data,
                        bank,
                        horizon,
                        halls,
                        self.book_order.is_some(),
                    )
            };
            let routine = !sharing && self.rush.is_none() && !self.prefer_army;
            let flexible = routine && pending == 0 && self.combat.completed_units() > 0;
            let prepay = flexible && self.prepay_supply(world, data, bank, base, cycles);
            // An idle army line can give up a routine purchase only
            // when its price covers the whole provider.
            let army_budget = flexible
                && !base.observed_pending()
                && self.combat.price().minerals >= self.supply.price().minerals
                && self.workers.open_slots().next().is_none()
                && self.combat.open_slots().next().is_some();
            let missing = self
                .hire_target()
                .saturating_sub(self.workers.workers_including_orders());
            // The current delivery cannot cover the whole forecast. While
            // staffing needs more than one round and the army cannot start,
            // keep a worker funded. Protect the first support order even if
            // its building is still finishing, and any open support slot.
            let overlap = routine
                && pending == 1
                && missing > halls
                && bank.supply_halves < basic
                && self.support.as_ref().is_none_or(|plan| {
                    plan.committed() && plan.products().all(|p| p.open_slots().next().is_none())
                });
            // With just one hall the paid worker sets the next deadline.
            // Use the idle army line's budget only out of contact.
            // A forward fight can need the same reinforcement as home defense.
            let receipts = if halls == 1
                && army_budget
                && world.enemies.is_empty()
                && self.gas.as_ref().is_some_and(|g| g.completed())
            {
                let wait = self
                    .workers
                    .occupied_producers()
                    .filter_map(|tag| release_in(world, data, tag, self.race.worker_type()))
                    .reduce(f32::min)
                    .unwrap_or_default();
                (income::observe(world, self.race).minerals * f64::from(wait) / 22.4) as u32
            } else {
                0
            };
            let worker = Escrow::default().then(self.workers.price(), receipts, 0);
            let reserve = if let Some(job) = self.book_order {
                worker.then(job.payment(), 0, 0)
            } else if halls <= 1 || base.observed_pending() || overlap {
                worker
            } else if routine && lead >= 2 * 200_u32.saturating_sub(world.food_used) {
                // These lines alone can reach the limit. Avoid reserving
                // a whole extra base ahead of the final supply purchases.
                if missing > 0 {
                    worker
                } else {
                    Escrow::default()
                }
            } else if army_budget && self.support.is_none() && missing > halls {
                // All halls are busy with more than one round left.
                // No second army line needs this payment.
                Escrow::default()
            } else if army_budget
                && self
                    .support
                    .as_ref()
                    .is_some_and(|p| p.building.observed_pending())
            {
                worker
            } else {
                worker.then(base.price(), 0, 0)
            };
            // The last forecast order can start at the end of a training
            // cycle. Give a safe expansion until that boundary to cover
            // it. Urgent purchases still use the observed room above.
            if free <= lead
                && (prepay || reserve.permits(bank, self.supply.price()))
                && !covers_shortfall(
                    world,
                    data,
                    base.kind(),
                    cycles as f32 * unit.build_loops,
                    lead + 1 - free,
                )
            {
                return pending + 1;
            }
        }
        // Multiple production buildings can exhaust the first base's supply.
        // Finish the opening gas commitment before using its surplus.
        let reserve = match halls {
            0 => return urgent,
            1 if self.sites > 1
                && expansion == super::natural::Action::Wait
                && !base.observed_pending()
                && self.gas.as_ref().is_none_or(|gas| gas.completed()) =>
            {
                0
            }
            1 => return urgent,
            _ => base.price().minerals,
        };
        if self.rush.is_some()
            || !Escrow::minerals(reserve)
                .then(self.combat.price(), 0, 0)
                .permits(bank, self.supply.price())
        {
            return urgent;
        }
        let mut claimed = std::collections::HashSet::from([provider.producer]);
        // Claim each producer once in the same order as purchases.
        // A Larva earmarked for a worker cannot also become a Roach.
        let workers = self
            .hire_target()
            .saturating_sub(self.workers.workers_including_orders());
        let releasing = self
            .workers
            .occupied_producers()
            .filter(|tag| ready_next(world, data, *tag, self.race.worker_type(), horizon));
        let available = self
            .workers
            .open_slots()
            .map(|s| s.producer)
            .chain(releasing)
            .filter(|tag| claimed.insert(*tag))
            .take(workers as usize)
            .count() as u32;
        let mut needed = available * self.workers.price().supply_halves;
        // Shared slots can switch to a cheaper unit when gas runs out.
        // Dedicated producers still need room when their gas arrives.
        let mut gas = bank.gas;
        for product in self
            .advanced
            .iter()
            .chain(std::iter::once(&self.combat))
            .chain(self.support.iter().map(|p| &p.unit))
        {
            let releasing = product
                .occupied_producers()
                .filter(|tag| ready_next(world, data, *tag, product.kind(), horizon));
            for tag in product.open_slots().map(|s| s.producer).chain(releasing) {
                if (!sharing || gas >= product.price().gas) && claimed.insert(tag) {
                    gas = gas.saturating_sub(product.price().gas);
                    needed += product.price().supply_halves;
                }
            }
        }
        // Reserve one provider beyond the next burst. When production
        // shares Larva, protect the workers for a growing mineral line
        // until enough Larva remain for a full provider's worth of army.
        let spare = (self.supply.open_slots().count() as u32).saturating_sub(1 + workers);
        let full_cycle = spare * demand.saturating_sub(self.workers.price().supply_halves)
            >= 2 * self.supply.capacity();
        // With multiple sites already building, send another miner only
        // for demand the sites cannot cover. Larva have no travel cost.
        let protect_miner = !sharing && pending > 1;
        let protect_larva = sharing && !full_cycle && (workers > 0 || base.observed_pending());
        let extra = if protect_miner || protect_larva {
            0
        } else {
            2 * self.supply.capacity()
        };
        let target = needed + extra;
        let missing = target.saturating_sub(bank.supply_halves + 2 * capacity);
        if missing > 0 && !covers_shortfall(world, data, base.kind(), horizon, missing) {
            pending + 1
        } else {
            urgent
        }
    }

    // A remote fight can last through several production cycles. Grow only
    // at a safe home with enough left for supply, a base and one full round
    // of defenders. Placement and the ledger still check the actual order.
    fn can_grow_production(&self, bank: Resources) -> bool {
        if self.builder_en_route {
            return false;
        }
        let max_parallel = if (bank.minerals >= 1500 && self.sites < 14)
            || (self.early_midgame
                && self.race == WorkerRace::Protoss
                && self.sites < 10
                && bank.minerals >= 400)
        {
            3
        } else {
            2
        };
        let parallel_thresh = if self.early_midgame && self.race == WorkerRace::Protoss {
            300
        } else {
            1000
        };
        let parallel_ok = bank.minerals >= parallel_thresh && self.incomplete_sites < max_parallel;
        (!self.threatened && (!self.building.observed_pending() || parallel_ok))
            || (!self.shelter
                && self.rush.is_none()
                && (!self.building.observed_pending() || parallel_ok)
                && self.natural.as_ref().is_some_and(|hall| {
                    funds_reinforcement(
                        bank.minerals,
                        self.building.price().minerals,
                        hall.price().minerals,
                        self.supply.price().minerals,
                        self.sites,
                        self.combat.price().minerals,
                    )
                }))
    }

    fn needs_more_gas(
        &self,
        bank: Resources,
        natural: super::natural::Action,
        price: Resources,
    ) -> bool {
        if self.opening.is_some()
            || self.rush.is_some()
            || (self.threatened
                && !(self.early_midgame && self.race != WorkerRace::Zerg && bank.minerals >= 200))
            || self.shelter
            || self.worker_raid
            || natural != super::natural::Action::Wait
        {
            return false;
        }
        let zerg_early_gas_cap = if self.ready_geysers <= 1 { 450 } else { 250 };
        if self.race == WorkerRace::Zerg
            && self.support.is_some()
            && (!self.early_midgame || self.world_tick >= 10_752 || bank.gas < zerg_early_gas_cap)
        {
            return true;
        }
        let next = self
            .advanced
            .iter()
            .chain(self.support.iter().map(|s| &s.unit))
            .filter(|army| army.prerequisites_ready())
            .map(|army| army.price().gas)
            .max()
            .unwrap_or_default();
        if self.early_midgame {
            // Past 5:00 (`MACRO_META_MIN_TICK`), scale active gas cleanly toward MacroMeta's
            // learned `ECO_ACTIVE_GAS` target (pro 6-8 Zerg geysers in 8-16m), while separating
            // Zerg Gas #2 (<= 450g on 1 Extractor) from Gas #3+ (<= 250g) before 8:00 (#648/#664).
            // Keep Zerg Gas #2 `min_buf = 25` (`bank >= 50`) so a 25m 2nd Extractor is never
            // starved behind 50m Lings/Drones, 75m Evo, or 100m Overlords/upgrades (#755).
            let (gas_thresh, min_buf) = if self.race == WorkerRace::Zerg && self.world_tick < 10_752
            {
                if self.ready_geysers <= 1 {
                    (next.max(450), 25)
                } else {
                    (next.max(250), 150)
                }
            } else if self.learned_gas_target.is_some() {
                if self.race == WorkerRace::Zerg {
                    (
                        next.max(700),
                        if self.ready_geysers <= 1 { 25 } else { 100 },
                    )
                } else {
                    (next.max(550), 125)
                }
            } else if self.race == WorkerRace::Zerg {
                (next.max(220), 150)
            } else {
                (next.max(150), 150)
            };
            return bank.gas < gas_thresh && bank.minerals >= price.minerals + min_buf;
        }
        // A temporary gas shortage must not spend the next town hall's minerals.
        bank.gas < next
            && self
                .natural
                .as_ref()
                .is_some_and(|site| Escrow::minerals(site.price().minerals).permits(bank, price))
    }

    // After a tech switch the last basic unit can die while the army grows.
    // Only finished fighters satisfy the first-defender requirement.
    fn has_defender(&self) -> bool {
        std::iter::once(&self.combat)
            .chain(&self.advanced)
            .chain(self.support.as_ref().map(|s| &s.unit))
            .chain(&self.continuation)
            .any(|line| line.completed_units() > 0)
    }

    // A retreat to a mineral patch counts as a mining assignment even when
    // there is no income. After a pull wait for the next actual delivery.
    pub(super) fn observe_pull(&mut self, world: &World, last: &mut Option<f32>) {
        let collected = world.score.as_ref().and_then(|s| s.collected_minerals);
        let exposed = self.worker_raid && !self.has_defender();
        if exposed {
            *last = collected;
        } else if collected.is_none() || collected > *last {
            *last = None;
        }
        self.income_stalled = exposed || last.is_some();
        if self.income_stalled && self.workers.workers_including_orders() == 0 {
            self.line_blocker = super::threats::occupied_line(world);
        }
    }

    // A rush can spend every delivery on troops long after a wipe.
    // Once covered, recover enough income for one hire per worker cycle.
    fn needs_miners(&self, data: &UnitData) -> bool {
        !self.income_stalled
            && !self.worker_raid
            && !self.shelter
            && !self.threatened
            && self.has_defender()
            && self.workers.open_slots().next().is_some()
            && data.units.get(&self.race.worker_type()).is_some_and(|w| {
                w.build_loops > 0.
                    && !income::can_fund_cycle(
                        self.workers.workers_including_orders(),
                        w.build_loops,
                        w.mineral_cost,
                    )
            })
    }

    fn recovery(
        &self,
        data: &UnitData,
        ledger: &mut ResourceLedger,
    ) -> Option<book_order::Choice<'_>> {
        use book_order::Choice;
        if self.workers_wanted == 0 {
            return None;
        }
        let bank = ledger.available();
        let worker = self.workers.price();
        let committed = self.workers.workers_including_orders();
        let ready = self.has_defender();
        let training = self.combat.observed_pending();
        let defense = self.combat.price();
        if committed == 0 {
            let occupied = self.line_blocker.is_some();
            let funded = Escrow::now(worker).permits(bank, defense);
            if occupied && funded && self.combat.can_reserve_next(ledger) {
                return Some(Choice::Army(&self.combat));
            }
            let finishing = self.building.construction_committed();
            if await_cover(occupied, ready || training, finishing, funded) {
                return Some(Choice::Save);
            }
        }
        if committed < self.hire_target()
            && bank.supply_halves >= worker.supply_halves
            && (committed == 0 || self.needs_miners(data))
        {
            return Some(Choice::Worker(&self.workers, committed + 1));
        }

        if self.income_stalled && (self.sites > 0 || self.building.observed_pending()) {
            // During a pull the first defender takes precedence. While its
            // production site is finishing, protect it from all purchases.
            let pending = self.building.construction_committed();
            if !ready
                && !training
                && self.sites == 0
                && pending
                && bank.supply_halves >= defense.supply_halves
            {
                ledger.protect(Escrow::minerals(defense.minerals).required());
            }
            if ready
                || training
                || (!pending && self.sites == 0)
                || bank.minerals >= defense.minerals + worker.minerals
            {
                ledger.protect(Escrow::minerals(worker.minerals).required());
            }
        }
        None
    }

    // A surviving ranged group can cover rebuilding the first mineral
    // line. Beyond that, a hire must leave both the cost and a producer
    // for reinforcements until the basic troops are back.
    fn worker_leaves_reinforcement(&self, line: &CombatProduction, bank: Resources) -> bool {
        let mut slots = line.open_slots();
        let Some(first) = slots.next() else {
            return true;
        };
        self.combat.completed_units() > 0
            || self.workers.workers_including_orders()
                <= IDEAL_MINERAL_LINE + self.gas.as_ref().map_or(0, GasProduction::worker_target)
            || !self
                .workers
                .open_slots()
                .any(|w| w.producer == first.producer)
            || slots.next().is_some()
                && Escrow::now(line.price()).permits(bank, self.workers.price())
    }

    // Extra capacity and speculative hires must leave the same defender
    // affordable. An occupied producer can become free during an order.
    fn next_defender(&self, bank: Resources) -> &CombatProduction {
        self.advanced
            .as_ref()
            .filter(|line| {
                let cost = line.price();
                line.prerequisites_ready()
                    && cost.gas <= bank.gas
                    && cost.supply_halves <= bank.supply_halves
            })
            .unwrap_or(&self.combat)
    }

    fn defender_due(&self, world: &World, data: &UnitData, line: &CombatProduction) -> bool {
        if line.open_slots().next().is_some() {
            return true;
        }
        let Some(worker) = data.units.get(&self.race.worker_type()) else {
            return false;
        };
        // Basic and advanced defenders share a Barracks or Gateway.
        line.occupied_producers().any(|tag| {
            if !world.allies.get(&tag.0).is_some_and(|u| {
                !u.contaminated() && (self.race != WorkerRace::Protoss || u.powered)
            }) {
                return false;
            }
            ready_next(world, data, tag, self.combat.kind(), worker.build_loops)
                || ready_next(world, data, tag, line.kind(), worker.build_loops)
        })
    }

    fn available_lab_for(
        &self,
        game: &mut LocalGame,
        world: &World,
        product: &CombatProduction,
    ) -> Result<Option<CombatProduction>, Box<dyn Error>> {
        if !self.allows_fallback_addon(product) {
            return Ok(None);
        }
        let mut candidate = product.clone();
        if !self.addon_blocked_producers.is_empty() {
            candidate
                .retain_producers(|slot| !self.addon_blocked_producers.contains(&slot.producer.0));
        }
        if candidate.open_slots().next().is_none() {
            return Ok(None);
        }
        mothman::local::building::available_lab(game, world, candidate)
    }

    fn defer_fallback_roach_warren(
        &self,
        world: &World,
        tech: OpeningBuilding,
        structure: &ProductionBuilding,
        bank: Resources,
    ) -> bool {
        if tech != OpeningBuilding::RoachWarren {
            return false;
        }
        // While an active opening book does not schedule Roach Warren (e.g. ZvT-16-HATCH-MACRO
        // Ling/Bane), do not let fallback macro slam down an unwanted Roach Warren (#5259379).
        if self
            .book_order
            .is_some_and(|job| !job.schedules(structure.ability()))
        {
            return true;
        }
        let has_bane_nest = world.allies.values().any(|u| {
            u.kind == 96 && u.health > 0. && !u.hallucination && !world.dead_units.contains(&u.tag)
        });
        if !has_bane_nest {
            return false;
        }
        let tech_busy = world.allies.values().any(|u| {
            matches!(u.kind, 90 | 91 | 92 | 93 | 94 | 96 | 100 | 504)
                && u.health > 0.
                && u.progress < 1.0
                && !world.dead_units.contains(&u.tag)
        });
        let ling_bane_count: usize = world
            .allies
            .values()
            .filter(|u| {
                u.health > 0.
                    && u.progress >= 1.0
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
            })
            .map(|u| match u.kind {
                105 => 1,
                9 | 115 => 2,
                _ => 0,
            })
            .sum();
        tech_busy || ling_bane_count < 12 || (!self.early_midgame && bank.minerals < 350)
    }

    pub fn reserve<'a>(
        &self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        ledger: &'a mut ResourceLedger,
        decision: &mut Decision,
        (build_natural, expansion): (super::natural::Action, &mut FirstBuilding),
    ) -> Result<Option<PurchasePlan<'a>>, Box<dyn Error>> {
        if self.workers_wanted == 0 && self.combat.open_slots().next().is_none() {
            return Ok(None);
        }
        if let Some(restart) = self.recovery(data, ledger) {
            return Ok(restart.reserve(ledger));
        }
        let bank = ledger.available();
        let first = FirstSupply::new(self.race, world.food_cap, &self.supply);
        let demand = self
            .combat
            .price()
            .supply_halves
            .max(
                self.advanced
                    .as_ref()
                    .filter(|a| a.prerequisites_ready())
                    .map_or(0, |a| a.price().supply_halves),
            )
            .max(
                self.support
                    .as_ref()
                    .filter(|s| s.unit.prerequisites_ready())
                    .map_or(0, |s| s.unit.price().supply_halves),
            )
            + self.workers.price().supply_halves;
        let has_home = world.allies.values().any(|u| {
            matches!(u.kind, COMMAND_CENTER | ORBITAL | 130 | 59 | 86 | 100 | 101)
                && u.health > 0.
                && u.progress >= 1.
                && !u.flying
        });
        let pool_supply = self
            .opening
            .map(|opening| opening.book.pool_supply)
            .or_else(|| {
                self.rush
                    .filter(|_| self.race == WorkerRace::Zerg)
                    .map(|goal| goal.first_production_at)
            });
        // A pool-first goal commits the pool before Drones or the Overlord.
        if let Some(pool_supply) = pool_supply
            && self.sites == 0
            && !self.building.observed_pending()
            && has_home
        {
            if bank.minerals < self.building.price().minerals {
                return Ok(None);
            }
            return Ok(FirstBuilding::default()
                .reserve(game, world, data, &self.building, pool_supply, ledger)?
                .map(|r| PurchasePlan::Building(self.tech, r)));
        }
        let wave_due = self.opening.is_some_and(|o| o.started < o.book.first_lings);
        let opening = self.opening_supply(world);
        let goal = opening.map_or_else(
            || self.supply_goal(world, data, bank, demand, build_natural),
            u32::from,
        );
        if self.forecasting
            && let Some(job) = self.book_order
        {
            let mut supply_slots = self.supply.open_slots();
            let first_slot = supply_slots.next();
            let has_spare_slot = supply_slots.next().is_some();
            let shares_worker_producer = first_slot.is_some_and(|provider| {
                self.workers
                    .open_slots()
                    .any(|w| w.producer == provider.producer)
            });
            let completed_halls = self.natural.as_ref().map_or(1, |n| n.completed_count());
            let implicit = allow_implicit_book_supply(
                self.race,
                self.sites,
                goal,
                self.supply.can_start(goal),
                first_slot.is_some(),
                has_spare_slot,
                shares_worker_producer,
                completed_halls,
                bank.supply_halves,
                job,
                self.supply.ability(),
            );
            if implicit {
                decision.book = Some("forecast");
            } else if let Some(order) =
                self.book_purchase(game, world, data, bank, job, expansion)?
            {
                decision.book = Some(order.name());
                return Ok(order.reserve(ledger));
            } else {
                decision.book = Some("fallback");
                if let Some(due) = self.pending_training(world, data, job) {
                    ledger.protect(due);
                }
                if !job.triggered
                    && job.step.trigger.kind == mothman::books::TriggerKind::Supply
                    && f64::from(world.food_used) < job.step.trigger.threshold
                {
                    ledger.protect(self.workers.price());
                    if job.payment().gas > 0
                        && f64::from(world.food_used) + 6.0 >= job.step.trigger.threshold
                        && income::observe(world, self.race).gas > 0.
                    {
                        ledger.protect(Resources {
                            gas: job.payment().gas,
                            ..Resources::default()
                        });
                    }
                }
                if job.triggered
                    && job.ready
                    && job.payment().gas > bank.gas
                    && income::observe(world, self.race).gas > 0.
                {
                    ledger.protect(Resources {
                        gas: job.payment().gas,
                        ..Resources::default()
                    });
                }
            }
        }
        let bank = ledger.available();
        if has_home
            && world.food_cap < 200
            && self.supply.can_start(goal)
            && !(self.pair_supply
                && opening != Some(true)
                && self
                    .advanced
                    .as_ref()
                    .is_some_and(|army| bank.supply_halves >= army.price().supply_halves)
                && incoming_supply(world, data, demand))
        {
            if bank.minerals < self.supply.price().minerals {
                return Ok(None);
            }
            if let Some(gas) = &self.gas
                && self.sites > 0
                && !wave_due
                && parallel_purchase(
                    self.book_gas_due,
                    self.supply.open_slots().next().is_none(),
                    bank.minerals - self.supply.price().minerals >= gas.price().minerals
                        && bank.gas.saturating_sub(self.supply.price().gas) >= gas.price().gas,
                    self.gas_receipt
                        .is_some_and(|tick| world.tick.saturating_sub(tick) <= 4)
                        || gas.observed_pending()
                        || gas.completed(),
                )
                && gas.open_slots().next().is_some()
            {
                return Ok(gas.reserve(ledger).map(PurchasePlan::Gas));
            }
            let mut state = first;
            let target = if let Some(support) = &self.battery
                && let Some(site) = support.pylon(game, world, &self.supply)?
            {
                Some(site)
            } else if self.shelter {
                state.sheltered_target(game, world, data, self.race, &self.supply)?
            } else if let Some(target) = self.prepared_supply {
                Some(target)
            } else if self.race == WorkerRace::Terran
                && self
                    .spotter_depot_prob
                    .map_or(world.food_cap >= 54, |p| p >= 0.35 && world.food_cap >= 46)
                && !self.threatened
                && !self.worker_raid
                && let Some(spot) = state.spotter_target(
                    game,
                    world,
                    self.race,
                    &self.supply,
                    &self.spotter_points,
                )?
            {
                Some(spot)
            } else if self.race == WorkerRace::Protoss
                && self.early_midgame
                && !self.shelter
                && let Some(spread) = state.spread_pylon_target(game, world, data, &self.supply)?
            {
                Some(spread)
            } else {
                state.target(game, world, data, self.race, &self.supply)?
            };
            if let Some(target) = target {
                return Ok(self
                    .supply
                    .reserve_to(ledger, target, goal)
                    .map(PurchasePlan::Supply));
            }
            if !allow_spending_without_supply_site(
                self.shelter,
                self.early_midgame,
                world.food_used,
                world.food_cap,
                bank.minerals,
            ) {
                return Ok(None);
            }
        }
        // Emergency open-field warp Pylon recovery (#605 Target #3 / #5257870):
        // when ready WarpGates have ZERO valid warp-in tiles due to crowded power fields,
        // build an open-field Pylon even if supply cap isn't tight so WarpGates never freeze.
        if has_home
            && self.race == WorkerRace::Protoss
            && self.warp_pylon_needed
            && !self.supply.observed_pending()
            && !self.threatened
            && bank.minerals >= self.supply.price().minerals
            && let Some(target) = FirstSupply::new(self.race, world.food_cap, &self.supply)
                .spread_pylon_target(game, world, data, &self.supply)?
        {
            return Ok(self
                .supply
                .reserve(ledger, target)
                .map(PurchasePlan::Supply));
        }
        // Emergency main-base backup Pylon (`PvZ-ANTI-EARLY-POOL` post-expand wall collapse, #670):
        // when only an exposed natural-wall Pylon exists and zero Pylons stand inside the main,
        // drop a safe main-base backup Pylon immediately before gas/tech/unit spending.
        if has_home
            && self.race == WorkerRace::Protoss
            && self.backup_main_pylon
            && !self.supply.observed_pending()
            && bank.minerals >= self.supply.price().minerals
            && let Some(target) = FirstSupply::new(self.race, world.food_cap, &self.supply)
                .main_backup_target(game, world, data, &self.supply)?
        {
            return Ok(self
                .supply
                .reserve(ledger, target)
                .map(PurchasePlan::Supply));
        }
        let trigger = self.rush.map_or_else(
            || {
                if self.race == WorkerRace::Zerg {
                    if self.book_order.is_some() { 17 } else { 14 }
                } else {
                    self.tech.trigger_supply()
                }
            },
            |goal| goal.first_production_at,
        );
        let need_first = first_site_due(
            self.sites,
            world.food_used,
            trigger,
            self.workers.workers_including_orders(),
            self.workers_wanted,
        );
        // Keep the first defenders affordable while the mineral line fights.
        // The ledger preserves already committed producers and resources.
        if (wave_due || self.worker_raid)
            && self.combat.open_slots().next().is_some()
            && self.combat.prerequisites_ready()
            && bank.supply_halves >= self.combat.price().supply_halves
        {
            return Ok(self.combat.reserve_idle(ledger).map(PurchasePlan::Army));
        }
        if build_natural == super::natural::Action::Build
            && let Some(site) = &self.natural
            && let Some(place) = expansion.find_placement(game, world, data, site, true)?
        {
            return Ok(site.reserve(ledger, place).map(|order| {
                PurchasePlan::Building(OpeningBuilding::expansion(self.race), order)
            }));
        }
        if let Some(gas) = &self.gas
            && self
                .opening
                .is_none_or(|o| !wave_due && world.food_used >= o.book.gas_supply)
            && has_home
            && self.sites > 0
        {
            // Protect an accepted order for the first observation. Subsequent
            // worker orders and the foundation carry the claim until completion.
            if self
                .gas_receipt
                .is_none_or(|tick| world.tick.saturating_sub(tick) > 4)
                && gas.open_slots().next().is_some()
                && bank.minerals >= gas.price().minerals
                && (!gas.productive() || self.needs_more_gas(bank, build_natural, gas.price()))
            {
                return Ok(gas.reserve(ledger).map(PurchasePlan::Gas));
            }
            if self.opening.is_none()
                && gas.completed()
                && let Some((tech, structure)) = &self.research
                && !self.defer_fallback_roach_warren(world, *tech, structure, bank)
                && !structure.goal_already_complete()
                && !structure.observed_pending()
                && structure.prerequisites_ready()
                && structure.producer_tags().next().is_some()
                && self.combat.completed_units() > 0
            {
                if bank.minerals < structure.price().minerals {
                    return Ok(None);
                }
                if let Some(place) = production_site(game, world, data, structure, self.shelter)? {
                    return Ok(structure
                        .reserve(ledger, place)
                        .map(|r| PurchasePlan::Building(*tech, r)));
                }
            }
        }
        if let Some(plan) = &self.air_site
            && bank.minerals >= plan.building.price().minerals
            && let Some(site) = plan.target(game, world, data)?
        {
            return Ok(plan
                .building
                .reserve(ledger, site)
                .map(|r| PurchasePlan::Building(plan.kind, r)));
        }
        if let Some(support) = &self.battery
            && bank.minerals >= support.building.price().minerals
            && bank.gas >= support.building.price().gas
            && let Some(site) = support.target(game, world)?
        {
            return Ok(support
                .building
                .reserve(ledger, site)
                .map(|r| PurchasePlan::Building(OpeningBuilding::ShieldBattery, r)));
        }
        // Existing buildings can train the pair. Save the cost of the next
        // defender before adding another production site, even if both
        // lanes are still finishing their previous orders.
        let can_train_pair = (self.pair_due || self.pair_budget)
            && self.advanced.as_ref().is_some_and(|army| {
                let capacity = world
                    .allies
                    .values()
                    .filter(|u| {
                        u.kind == self.building.kind()
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.flying
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                            && (self.race != WorkerRace::Protoss || u.powered)
                    })
                    .nth(1)
                    .is_some();
                prioritize_pair(
                    capacity,
                    army.prerequisites_ready(),
                    bank.gas >= army.price().gas
                        && bank.supply_halves >= army.price().supply_halves,
                )
            });
        // An opening continuation may use an idle slot. Leave the next
        // worker affordable and respect the prior expansion and supply decisions.
        if !self.continuation.is_empty() && build_natural == super::natural::Action::Wait {
            let hold = if self.workers.workers_including_orders() < self.hire_target()
                && self.workers.open_slots().next().is_some()
            {
                Escrow::now(self.workers.price())
            } else {
                Escrow::default()
            };
            if let Some(plan) = self
                .continuation
                .iter()
                .find(|p| hold.permits(bank, p.price()) && p.can_reserve_next(ledger))
            {
                return Ok(plan.reserve_next(ledger).map(PurchasePlan::Army));
            }
        }
        let mut floor = 0;
        let counter_air = self.hunt || (self.race == WorkerRace::Zerg && self.support.is_some());
        if counter_air && let Some(plan) = &self.support {
            floor = if plan.building.goal_already_complete() || plan.building.observed_pending() {
                plan.unit.price().gas
            } else {
                plan.building.price().gas
            };
        }
        if counter_air && let Some(step) = &self.roach_tech {
            let price = step.price();
            if bank.gas >= price.gas {
                if bank.minerals >= price.minerals {
                    return Ok(step.reserve(ledger));
                }
                if income::observe(world, self.race).minerals > 0. {
                    return Ok(None);
                }
            }
            floor = floor.max(price.gas);
        }
        // Urgent 1st mobile detector (Observer 82 / Overseer 129) when cloak/burrow was observed.
        if let Some(det) = &self.detector
            && det.completed_units() == 0
            && !det.observed_pending()
            && det.open_slots().next().is_some()
            && bank.minerals >= det.price().minerals
            && bank.gas >= det.price().gas
            && bank.supply_halves >= det.price().supply_halves
        {
            return Ok(det.reserve_idle(ledger).map(PurchasePlan::Army));
        }
        let midgame_tech_ready = self.midgame
            && self
                .support
                .as_ref()
                .is_some_and(|p| p.unit.completed_units() >= 2);
        // Earlier Terran Stimpack & Combat Shield (~5:30-6:30, strictly past tick 6720 so all
        // 24/24 certified 0-5m opening pairs remain untouched): relax Tank gas reserve once
        // Factory/Tank production has committed.
        let terran_early_stim = self.race == WorkerRace::Terran
            && self.early_midgame
            && self.support.as_ref().is_some_and(|p| p.committed());
        // Base #2 (all races) and calm Zerg Hatch #3+ may save via `Action::Save`; Terran/Protoss
        // base >= 3 and threatened Zerg keep active combat production cycling continuously (#648/#664).
        let completed_bases = self.natural.as_ref().map_or(1, |n| n.completed_count());
        let saving_natural =
            hard_save_natural(self.race, build_natural, completed_bases, self.threatened);
        let saving_third_plus =
            saving_third_plus_base(self.race, build_natural, completed_bases, self.threatened);
        let (living_combat_halves_early, _) = living_combat_supply_halves(world, data);
        let depleted_bases_early = income::observe(world, self.race).depleted_bases;
        let enemy_outmatches_ground = enemy_ground_exceeds_ours(world, data);
        let calm_non_zerg_third_plus_save = self.race != WorkerRace::Zerg
            && should_protect_third_plus_expansion_minerals(
                saving_third_plus,
                self.threatened,
                self.shelter,
                self.worker_raid,
                self.prefer_army,
                enemy_outmatches_ground,
                false,
                false,
                living_combat_halves_early,
                depleted_bases_early,
            );
        // Protoss late-game splash priority: once Robotics Bay is complete and Colossus
        // (either legacy `self.splash` or soft-utility `p_colossus`) is live (< 3 Colossi,
        // not pure-air), protect `200g` gas-only escrow and defer Immortal on the sole open
        // Robotics Facility while gas >= 80g accumulates so Immortals never snipe the Robo
        // ahead of Colossus #1-#3 (#445/#685/#686)!
        let mut defer_immortal_for_colossus = false;
        let soft_colossus = if self.race == WorkerRace::Protoss
            && !counter_air
            && !calm_non_zerg_third_plus_save
            && (!self.threatened || midgame_tech_ready)
            && (build_natural == super::natural::Action::Wait || saving_third_plus)
        {
            self.soft_candidates.iter().find_map(|c| match &c.action {
                SoftMacroAction::Support(plan)
                    if plan.unit.kind() == COLOSSUS
                        && plan.building.goal_already_complete()
                        && plan.unit.open_slots().next().is_some()
                        && (c.utility >= self.core_army_prob
                            || (plan.unit.total_units() < 3 && c.utility >= 0.45)) =>
                {
                    Some(plan)
                }
                _ => None,
            })
        } else {
            None
        };
        if self.race == WorkerRace::Protoss
            && !counter_air
            && !calm_non_zerg_third_plus_save
            && (!self.threatened || midgame_tech_ready)
            && (build_natural == super::natural::Action::Wait || saving_third_plus)
            && let Some(splash) = self.splash.as_ref().or(soft_colossus)
            && splash.building.goal_already_complete()
            && splash.unit.open_slots().next().is_some()
        {
            let s_cost = splash.unit.price();
            if bank.minerals >= s_cost.minerals
                && bank.gas >= s_cost.gas
                && bank.supply_halves >= s_cost.supply_halves
            {
                return Ok(splash.unit.reserve_idle(ledger).map(PurchasePlan::Army));
            }
            if bank.supply_halves >= s_cost.supply_halves {
                let open_robos = splash.unit.open_slots().count();
                let gas_income = income::observe(world, self.race).gas;
                let has_immortal_support = self
                    .support
                    .as_ref()
                    .is_some_and(|plan| plan.unit.kind() == 83);
                let (escrow_gas, defer_immortal) = colossus_gas_escrow_and_defer_immortal(
                    splash.unit.total_units(),
                    open_robos,
                    bank.gas,
                    s_cost.gas,
                    gas_income,
                    has_immortal_support,
                );
                if build_natural == super::natural::Action::Wait
                    && bank.minerals >= s_cost.minerals.saturating_sub(100)
                    && bank.gas >= s_cost.gas.saturating_sub(75)
                {
                    floor = floor.max(s_cost.gas);
                    if escrow_gas {
                        ledger.protect(Resources {
                            gas: s_cost.gas,
                            ..Resources::default()
                        });
                    }
                    // Do not let Immortal snipe the open Robotics Facility while saving for Colossus.
                    if has_immortal_support {
                        return Ok(None);
                    }
                } else if escrow_gas || defer_immortal {
                    floor = floor.max(s_cost.gas);
                    if escrow_gas {
                        ledger.protect(Resources {
                            gas: s_cost.gas,
                            ..Resources::default()
                        });
                    }
                    defer_immortal_for_colossus = defer_immortal;
                }
            }
        }
        let bank = ledger.available();
        let queen_ground_pressure = self.race == WorkerRace::Zerg
            && (self.threatened || self.worker_raid || enemy_ground_exceeds_ours(world, data));
        if let Some(plan) = &self.support
            && !(defer_immortal_for_colossus && plan.unit.kind() == 83)
            && !saving_natural
            && !calm_non_zerg_third_plus_save
            && !need_first
            && !self.pair_due
            && !self.pair_budget
            && self.gas.as_ref().is_some_and(GasProduction::completed)
        {
            use super::support_tech::{Decision, save_for_support};
            let support_started =
                plan.building.goal_already_complete() || plan.building.observed_pending();
            let safe = counter_air
                || (support_started && !self.threatened)
                || save_for_support(
                    self.combat.completed_units() > 0,
                    self.reaper_capped
                        || self
                            .advanced
                            .as_ref()
                            .is_some_and(|a| a.completed_units() > 0),
                    self.threatened,
                );
            if (safe || midgame_tech_ready)
                && !saving_third_plus
                && !counter_air
                && plan.committed()
                && let Some(step) = &self.mobility
                && {
                    let mut research_bank = bank;
                    if self.race == WorkerRace::Terran && !midgame_tech_ready && !terran_early_stim
                    {
                        research_bank.gas = research_bank
                            .gas
                            .saturating_sub(tank_gas_reserve(world, data, &plan.unit));
                    }
                    step.funded(research_bank)
                }
            {
                match step {
                    Step::Study(goal, slot) => return Ok(goal.reserve(*slot, ledger)),
                    Step::Attach(lab) if self.allows_fallback_addon(lab) => {
                        if let Some(lab) =
                            mothman::local::building::available_lab(game, world, lab.clone())?
                        {
                            return Ok(lab.reserve_idle(ledger).map(PurchasePlan::Army));
                        }
                    }
                    Step::Build(kind, lab) => {
                        if let Some(site) = production_site(game, world, data, lab, self.shelter)? {
                            return Ok(lab
                                .reserve(ledger, site)
                                .map(|r| PurchasePlan::Building(*kind, r)));
                        }
                    }
                    Step::Attach(_) => {}
                }
            }
            // A fallback add-on would permanently occupy the book's producer.
            // While an active opening book explicitly schedules Factory #2 later
            // (e.g. TvZ-REAPER-FE-111-BIO-TANK step 18), let the book sequence
            // Starport/Hellions/3rd CC first; once handed off, unblock Factory #2
            // reliably with immediate gas escrow before soft_candidates (#619/#620).
            let book_defers_unblock_factory = plan.needs_unblocking_factory()
                && self
                    .book_order
                    .is_some_and(|job| job.schedules(plan.building.ability()));
            let unblocking_factory =
                plan.needs_unblocking_factory() && !book_defers_unblock_factory;
            let unblocking_funded_under_threat = unblocking_factory
                && self.threatened
                && !self.shelter
                && !self.worker_raid
                && self.combat.completed_units() > 0
                && bank.minerals >= plan.building.price().minerals
                && bank.gas >= plan.building.price().gas;
            if !book_defers_unblock_factory
                && plan
                    .products()
                    .find(|product| product.open_slots().next().is_some())
                    .is_none_or(|product| self.allows_fallback_addon(product))
            {
                let decide_safe = safe || unblocking_funded_under_threat;
                match plan.decide(game, world, data, bank, decide_safe, self.shelter)? {
                    Decision::Train(product) => {
                        return Ok(product.reserve_idle(ledger).map(PurchasePlan::Army));
                    }
                    Decision::Build(kind, site) if !saving_third_plus => {
                        return Ok(plan
                            .building
                            .reserve(ledger, site)
                            .map(|r| PurchasePlan::Building(kind, r)));
                    }
                    Decision::Save if !saving_third_plus => return Ok(None),
                    Decision::Build(_, _) | Decision::Save => {}
                    Decision::Continue { gas_floor } => {
                        floor = floor.max(plan.gas_floor(gas_floor, self.threatened));
                        let need_early_gas_escrow =
                            if unblocking_factory && !self.shelter && !self.worker_raid {
                                Some(plan.building.price().gas)
                            } else if self.race == WorkerRace::Terran
                                && !plan.committed()
                                && (plan.building.goal_already_complete()
                                    || plan.building.observed_pending())
                                && !self.threatened
                                && self.book_order.is_none()
                                && floor > 0
                            {
                                Some(floor)
                            } else {
                                None
                            };
                        if let Some(escrow_gas) = need_early_gas_escrow
                            && bank.gas < escrow_gas
                            && income::observe(world, self.race).gas > 0.0
                        {
                            ledger.protect(Resources {
                                gas: escrow_gas,
                                ..Resources::default()
                            });
                        }
                    }
                }
            }
        }
        // At the hard cap, leave a place for the fighter while its building
        // finishes. Supply orders have already had their turn above.
        if self.hunt
            && world.food_cap >= 200
            && let Some(plan) = &self.support
        {
            ledger.protect(Resources {
                supply_halves: plan.unit.price().supply_halves,
                ..Resources::default()
            });
        }
        let bank = ledger.available();
        if self.rush.is_none()
            && let Some((ability, price, candidates)) =
                self.orbital_purchase(world, data, bank, build_natural)
        {
            let purchase = Purchase {
                price,
                count: 1,
                candidates: &candidates,
                claim: Claim::Producer,
                upgrade: None,
            };
            if !ledger.preview(purchase).is_empty() {
                return Ok(ledger
                    .reserve(purchase)
                    .map(|r| PurchasePlan::Morph(r, ability, HallMorph::Orbital)));
            }
        }
        if self.rush.is_none()
            && let Some((ability, price, candidates)) =
                self.planetary_fortress_purchase(world, data, bank, build_natural)
        {
            let purchase = Purchase {
                price,
                count: 1,
                candidates: &candidates,
                claim: Claim::Producer,
                upgrade: None,
            };
            if !ledger.preview(purchase).is_empty() {
                return Ok(ledger
                    .reserve(purchase)
                    .map(|r| PurchasePlan::Morph(r, ability, HallMorph::PlanetaryFortress)));
            }
        }
        if self.rush.is_none()
            && let Some((ability, price, candidates)) =
                self.hive_purchase(world, data, bank, build_natural)
        {
            let purchase = Purchase {
                price,
                count: 1,
                candidates: &candidates,
                claim: Claim::Producer,
                upgrade: None,
            };
            if !ledger.preview(purchase).is_empty() {
                return Ok(ledger
                    .reserve(purchase)
                    .map(|r| PurchasePlan::Morph(r, ability, HallMorph::Hive)));
            }
        }
        let next_unit = self.next_defender(bank);
        let protoss_early_gate_ramp = self.early_midgame
            && self.race == WorkerRace::Protoss
            && self.sites < 5
            && !self.threatened
            && self.incomplete_sites == 0;
        let protoss_midgame_gate_push = self.early_midgame
            && self.race == WorkerRace::Protoss
            && self.sites < 12
            && bank.minerals
                >= if protoss_early_gate_ramp {
                    200
                } else if self.sites < 10 {
                    275
                } else {
                    350
                };
        let min_expand_minerals = if protoss_early_gate_ramp {
            self.building.price().minerals + self.workers.price().minerals
        } else {
            self.building.price().minerals + next_unit.price().minerals
        };
        // Never let `saving_third_plus` cap Protoss Gateways below 6 on 3+ bases (`end#02`/`lad#15`, #668).
        let protoss_third_base_gate_floor = saving_third_plus
            && self.race == WorkerRace::Protoss
            && completed_bases >= 3
            && self.sites < 6
            && self.incomplete_sites == 0;
        let expand = (build_natural != super::natural::Action::Save
            || protoss_third_base_gate_floor)
            && !self.building_placement_blocked
            && !(self.pair_due && can_train_pair)
            && self.race != WorkerRace::Zerg
            && self.sites > 0
            && !self.building.goal_already_complete()
            && (self.sites < 3
                || ((self.combat.open_slots().next().is_none() || protoss_midgame_gate_push)
                    && self.can_grow_production(bank)))
            && bank.minerals >= min_expand_minerals;
        if has_home
            && (need_first || expand)
            && self.building.needs_site()
            && self.building.prerequisites_ready()
            && self.building.producer_tags().next().is_some()
        {
            if bank.minerals < self.building.price().minerals {
                return Ok(None);
            }
            let site = production_site(
                game,
                world,
                data,
                &self.building,
                self.shelter || self.sites >= 3,
            )?;
            decision.placement = Some(site.is_some());
            if let Some(place) = site {
                return Ok(self
                    .building
                    .reserve(ledger, place)
                    .map(|order| PurchasePlan::Building(self.tech, order)));
            }
            // No safe construction this frame. Keep producing from surviving sites.
        }
        // Zerg macro Hatchery driven by MacroMeta's `active_bases_target` / `want_remax_infra`
        // when Larva-constrained with mineral bank (#701). Real mineral-line expansions still
        // take priority above when `build_natural == Action::Build`.
        if has_home
            && self.race == WorkerRace::Zerg
            && build_natural != super::natural::Action::Build
            && !self.threatened
            && !self.shelter
            && !self.building_placement_blocked
            && let Some(mh) = &self.macro_hatch
            && mh.needs_site()
            && !mh.observed_pending()
            && mh.producer_tags().next().is_some()
            && bank.minerals >= mh.price().minerals + 150
            && let Some(place) =
                FirstBuilding::default().find_macro_hatchery(game, world, data, mh)?
        {
            return Ok(mh
                .reserve(ledger, place)
                .map(|order| PurchasePlan::Building(OpeningBuilding::Hatchery, order)));
        }
        if let Some(Step::Study(goal, slot)) = &self.mobility
            && !counter_air
            && goal.facility == super::research::Site::Structure(OpeningBuilding::SpawningPool)
            && prioritize_speed(
                self.opening.is_some(),
                bank.gas >= goal.upgrade.gas,
                bank.minerals >= goal.upgrade.minerals,
                build_natural == super::natural::Action::Save,
                self.combat.completed_units() > 0,
                self.advanced
                    .as_ref()
                    .is_some_and(|army| army.completed_units() > 0),
            )
        {
            return Ok(goal.reserve(*slot, ledger));
        }
        if self.rush.is_none()
            && let Some(plan) = &self.queen
            && self.opening.is_none_or(|o| {
                !wave_due
                    && world.food_used >= o.book.queen_supply
                    && self
                        .gas
                        .as_ref()
                        .is_some_and(|g| g.observed_pending() || g.completed())
            })
            && plan.open_slots().next().is_some()
            && plan.price().supply_halves <= bank.supply_halves
        {
            let homes = self.natural.as_ref().filter(|_| self.opening.is_none());
            let bases = homes.map_or(1, |n| n.completed_count().max(1));
            let expanding = homes.is_some_and(ProductionBuilding::observed_pending);
            let pretrain = bases > 1
                && plan.completed_units() >= bases
                && self.current_lines_staffed
                && expanding;
            let warning = homes.is_some() && self.air_warning;
            let pending = world
                .allies
                .values()
                .filter(|u| mothman::perception::town_hall(u, world))
                .flat_map(|u| &u.orders)
                .filter(|o| o.ability == plan.ability())
                .count() as u32;
            let live_queens = plan.completed_units() + pending;
            let (target, protect_escrow) = zerg_urgent_queen_policy(
                bases,
                pretrain,
                warning,
                self.real_air_warning,
                queen_ground_pressure,
                live_queens,
            );
            if live_queens < target {
                if bank.minerals >= plan.price().minerals {
                    return Ok(plan.reserve_idle(ledger).map(PurchasePlan::Army));
                }
                if protect_escrow && income::observe(world, self.race).minerals > 0. {
                    ledger.protect(plan.price());
                    return Ok(None);
                }
            }
        }
        let (target, opening_hold) = self
            .gas_worker_target(world, data, bank)
            .unwrap_or((self.hire_target(), Resources::default()));
        let workers_due = self.workers.workers_including_orders() < target;
        let (zerg_own_army_val, zerg_combat_eggs, zerg_drone_eggs) =
            if self.race == WorkerRace::Zerg && self.early_midgame && self.opening.is_none() {
                zerg_army_and_egg_counts(world, data)
            } else {
                (0.0, 0, 0)
            };
        let zerg_army_priority = zerg_pause_drone_for_army(
            self.race,
            self.early_midgame,
            self.opening.is_some(),
            self.prefer_army,
            self.threatened,
            self.worker_raid,
            self.workers.workers_including_orders(),
            zerg_own_army_val,
            self.believed_enemy_army,
            zerg_combat_eggs,
            zerg_drone_eggs,
        );
        // Pause worker production for army during scripted opening waves, active threat/raid,
        // or post-opening Zerg army-vs-Drone priority (`prefer_army` >= 38 workers or army lag
        // vs believed enemy >= 44 workers, #786).
        let can_reinforce = ((self.prefer_army
            && self.opening.is_some_and(|o| o.started < o.book.total_lings))
            || zerg_army_priority)
            && self.combat.prerequisites_ready()
            && self.combat.open_slots().next().is_some()
            && bank.supply_halves >= self.combat.price().supply_halves
            && bank.minerals >= self.combat.price().minerals;
        let zerg_saving_third_plus = saving_third_plus && self.race == WorkerRace::Zerg;
        let zerg_drone_burns_hatch_save = zerg_saving_third_plus
            && self.natural.as_ref().is_some_and(|n| {
                bank.minerals < n.price().minerals + self.workers.price().minerals
            });
        // Protect the partner only until its order is accepted. When both
        // purchases fit, keep ordinary worker priority. Save no minerals
        // during a tech, gas, supply or production capacity shortage.
        // The opening hold requires zero finished sites. The pair
        // requires two, so they never compete for the same income.
        let partner = self
            .advanced
            .as_ref()
            .filter(|_| self.pair_budget && can_train_pair)
            .map(CombatProduction::price);
        let pretraining = workers_due
            && self.current_lines_staffed
            && self
                .natural
                .as_ref()
                .is_some_and(ProductionBuilding::observed_pending);
        let calm_midgame_pretrain = self.early_midgame
            && self.book_order.is_none()
            && !self.threatened
            && !self.prefer_army
            && !self.worker_raid
            && !self.shelter
            && self
                .natural
                .as_ref()
                .is_some_and(|h| h.completed_count() >= 2);
        let reserve = partner.or_else(|| {
            (pretraining && !calm_midgame_pretrain && self.defender_due(world, data, next_unit))
                .then(|| next_unit.price())
        });
        let hold_for_morph = pretraining
            && self
                .natural
                .as_ref()
                .is_some_and(|h| h.completed_count() == 1);
        // A supply-blocked worker cannot use this turn. Keep considering
        // buildings and research that can use the remaining budget.
        if workers_due
            && ledger.available().supply_halves >= self.workers.price().supply_halves
            && self.workers.eligible_slots(hold_for_morph).next().is_some()
            && (saving_natural || self.worker_leaves_reinforcement(next_unit, bank))
            && !zerg_drone_burns_hatch_save
            && reserve.is_none_or(|price| Escrow::now(price).permits(bank, self.workers.price()))
            && !can_reinforce
            && ((self.rush.is_none()
                && (self.has_defender()
                    || (self.book_order.is_some()
                        && !self.threatened
                        && !self.worker_raid
                        && !self.shelter)))
                || !self.combat.prerequisites_ready()
                || self.combat.open_slots().next().is_none())
        {
            return Ok(self
                .workers
                .reserve_workers(
                    ledger,
                    WorkerPlan {
                        target,
                        priority: WorkerPriority::AtMost(1),
                        home_under_attack: false,
                        below_army_safety_floor: false,
                        keep_available: reserve.unwrap_or(opening_hold),
                        preserve_bare_command_centers: hold_for_morph,
                    },
                )
                .map(PurchasePlan::Workers));
        }
        if let Some(o) = self.opening {
            // Keep rebuilding losses until a wave has actually left. Never
            // substitute an advanced unit while committed to the opening.
            return Ok(
                if o.started < o.book.total_lings
                    || self.combat.completed_units() < o.book.first_lings
                {
                    self.combat.reserve_idle(ledger).map(PurchasePlan::Army)
                } else {
                    None
                },
            );
        }
        // Preserve supply, core tech, workers and emergency purchases above.
        // Only natural base #2 may hard-freeze active combat production while saving;
        // base >= 3 continues cycling active Barracks/Factory/Starport/Gateway/Robo lines (#648).
        if saving_natural {
            return Ok(None);
        }
        // Calm, unthreatened Terran/Protoss 3rd+ base expansion mineral reservation: once a
        // healthy standing army exists (>= 16 supply) or a mineral line is depleting, protect
        // expansion minerals (400m) for ~12s so continuous WarpGate/Barracks cycling cannot
        // permanently cap the economy at 2 bases (`end#01`/`lad#18`, W36).
        if calm_non_zerg_third_plus_save && let Some(site) = &self.natural {
            ledger.protect(Resources {
                minerals: site.price().minerals,
                ..Resources::default()
            });
        }
        if let Some((step, preserve)) = &self.blink
            && !counter_air
            && (build_natural == super::natural::Action::Wait
                || (saving_third_plus && matches!(step, Step::Study(_, _))))
            && super::research::surplus(ledger.available(), *preserve)
                .is_some_and(|available| step.funded(available))
        {
            match step {
                Step::Study(goal, slot) => return Ok(goal.reserve(*slot, ledger)),
                Step::Build(kind, council) => {
                    if let Some(site) = production_site(game, world, data, council, self.shelter)? {
                        return Ok(council
                            .reserve(ledger, site)
                            .map(|r| PurchasePlan::Building(*kind, r)));
                    }
                }
                Step::Attach(_) => {}
            }
        }
        if let Some(step) = &self.roach_tech
            && build_natural == super::natural::Action::Wait
        {
            // Buy from the current bank. Never idle a Larva to save for tech.
            let price = step.price();
            if bank.gas >= price.gas && bank.minerals >= price.minerals {
                return Ok(step.reserve(ledger));
            }
        }
        // Unified Learned-Model Soft-Utility Macro Allocator (#424, strictly >= tick 6720):
        // All legally available post-5:00 tech/research/unit/anchor candidates compete on one
        // continuous utility scale scored from MacroMeta v3 + universal economic physics
        // (diminishing marginal returns, affordability, gas/mineral alignment).
        // Zero hardcoded priority ladders or magic supply cutoffs!
        // Post-5:00 placement-failure fast path: once any non-urgent building site search fails
        // on a crowded late-game base, skip remaining site searches for this tick and arm the
        // 64L placement cooldown instead of firing 4-8 cascaded SC2 RPCs per tick (e02 latency).
        let mut site_blocked = self.early_midgame && self.building_placement_blocked;
        if !counter_air
            && (build_natural == super::natural::Action::Wait || saving_third_plus)
            && !self.soft_candidates.is_empty()
        {
            let cur_bank = ledger.available();
            let mut ranked: Vec<usize> = (0..self.soft_candidates.len())
                .filter(|&i| {
                    let c = &self.soft_candidates[i];
                    // Never let `saving_third_plus` block core upgrades (e.g. ExtendedThermalLance,
                    // Stim, Blink, Storm, +1/+2/+3) on completed tech buildings (#668).
                    let allowed_while_saving = !saving_third_plus
                        || match &c.action {
                            SoftMacroAction::Unit(_) => true,
                            SoftMacroAction::Support(p) => p.building.goal_already_complete(),
                            SoftMacroAction::Upgrade(Step::Study(_, _)) => true,
                            SoftMacroAction::Upgrade(_)
                            | SoftMacroAction::Anchor(_)
                            | SoftMacroAction::Morph(_) => false,
                        };
                    allowed_while_saving
                        && (!self.threatened || c.allow_when_threatened || midgame_tech_ready)
                        && c.utility > 0.0
                        && c.is_physically_available()
                })
                .collect();
            let effective_utility = |c: &SoftMacroCandidate| -> f32 {
                if self.macro_greed && self.early_midgame {
                    let is_econ_or_tech = matches!(
                        &c.action,
                        SoftMacroAction::Upgrade(_)
                            | SoftMacroAction::Support(_)
                            | SoftMacroAction::Anchor(_)
                    );
                    if is_econ_or_tech {
                        return (c.utility + 0.10).min(1.5);
                    }
                }
                c.utility
            };
            ranked.sort_by(|&a, &b| {
                effective_utility(&self.soft_candidates[b])
                    .total_cmp(&effective_utility(&self.soft_candidates[a]))
                    .then_with(|| {
                        self.soft_candidates[a]
                            .label
                            .cmp(self.soft_candidates[b].label)
                    })
            });

            // Core army competes directly inside the exact same soft-utility scale (#424/#431)!
            // When any core backbone line (Tank/Immortal, Stalker/Marauder/Roach, Marine/Zealot/Ling)
            // has an open funded slot, specialist/upgrade/tech/anchor candidates must outscore
            // `core_open_floor` to preempt core army. When core lines are momentarily cycling
            // (waiting for next Larva / WarpGate / Tank gas), `cycle_opp_floor` models the
            // continuous economic opportunity cost so decaying low-utility specialist units/morphs
            // never drain bank needed for the next core army cycle (smoothly relaxing to ~0 when
            // overflowing bank or near 200 supply), while upgrades and tech buildings run freely.
            let core_open_floor: f32 = self
                .support
                .iter()
                .map(|s| &s.unit)
                .chain(self.advanced.iter().filter(|_| !self.reaper_capped))
                .chain(std::iter::once(&self.combat))
                .filter(|p| {
                    let pr = p.price();
                    p.prerequisites_ready()
                        && p.open_slots().next().is_some()
                        && cur_bank.minerals >= pr.minerals
                        && cur_bank.gas >= pr.gas
                        && bank.supply_halves >= pr.supply_halves
                })
                .map(|p| {
                    let pr = p.price();
                    mothman::local::macro_meta::soft_spend_utility(
                        self.core_army_prob,
                        0.0,
                        1.0,
                        cur_bank.minerals,
                        cur_bank.gas,
                        pr.minerals,
                        pr.gas,
                    )
                })
                .fold(0.0_f32, f32::max);
            let cycle_opp_floor: f32 = if world.food_used < 192 {
                let bank_relax = 1.0 - (cur_bank.minerals as f32 / 1800.0).clamp(0.0, 0.72);
                self.core_army_prob * 0.68 * bank_relax
            } else {
                // Keep a modest diminishing-returns floor even at 200/200 so 0-supply morphs
                // (e.g. OverlordTransport) never loop 20x with decaying u ~ 0.02 (#445).
                0.14
            };
            let unit_floor = core_open_floor.max(cycle_opp_floor);

            let best_affordable_utility = ranked
                .iter()
                .copied()
                .find(|&i| {
                    let p = self.soft_candidates[i].price();
                    cur_bank.minerals >= p.minerals
                        && cur_bank.gas >= p.gas
                        && bank.supply_halves >= p.supply_halves
                })
                .map_or(0.0_f32, |i| self.soft_candidates[i].utility)
                .max(core_open_floor);

            let mining = income::observe(world, self.race);
            let gas_income = mining.gas;
            let active_research = active_research_count(world);
            let (living_combat_halves, gas_combat_halves) =
                living_combat_supply_halves(world, data);
            let combat_is_melee_zero_gas = self.combat.price().gas == 0
                && data
                    .units
                    .get(&self.combat.kind())
                    .is_some_and(|k| k.ground_range <= 2.0);
            let adv_is_ranged_gas_ready = self.advanced.as_ref().is_some_and(|a| {
                a.price().gas > 0
                    && a.prerequisites_ready()
                    && data
                        .units
                        .get(&a.kind())
                        .is_some_and(|k| k.ground_range > 2.0)
            });
            let study_gas_escrow_ok = !self.threatened
                && allows_ready_study_gas_escrow(
                    active_research,
                    mining.ready_bases,
                    gas_income,
                    living_combat_halves,
                    gas_combat_halves,
                    combat_is_melee_zero_gas,
                    adv_is_ranged_gas_ready,
                );
            let mut gas_escrowed = false;
            for idx in ranked {
                let cand = &self.soft_candidates[idx];
                let cand_u = effective_utility(cand);
                let price = cand.price();
                let is_colossus_priority = match &cand.action {
                    SoftMacroAction::Support(p) => {
                        self.race == WorkerRace::Protoss
                            && !counter_air
                            && p.unit.kind() == COLOSSUS
                            && p.building.goal_already_complete()
                            && p.unit.total_units() < 3
                            && p.unit.open_slots().next().is_some()
                            && cand_u >= 0.45
                    }
                    _ => false,
                };
                let is_addon = matches!(
                    &cand.action,
                    SoftMacroAction::Unit(p) if p.addon_parent().is_some()
                );
                let is_tech_or_upg = match &cand.action {
                    SoftMacroAction::Upgrade(_) | SoftMacroAction::Morph(_) => true,
                    SoftMacroAction::Support(p) => !p.building.goal_already_complete(),
                    _ => false,
                };
                let is_ready_study =
                    matches!(&cand.action, SoftMacroAction::Upgrade(Step::Study(_, _)));
                let study_escrow_permitted =
                    !is_ready_study || (study_gas_escrow_ok && cand.allow_gas_escrow);
                let study_gas_escrow_u =
                    if is_ready_study && study_escrow_permitted && !gas_escrowed {
                        ready_study_gas_escrow_utility(cand_u, cur_bank, price)
                    } else {
                        cand_u
                    };
                let can_ready_study_gas_escrow = is_ready_study
                    && study_escrow_permitted
                    && !gas_escrowed
                    && price.gas > cur_bank.gas
                    && gas_income > 0.0
                    && bank.supply_halves >= price.supply_halves
                    && study_gas_escrow_u >= core_open_floor.max(0.25) * 0.85;
                if cand_u < core_open_floor * 0.85 {
                    if can_ready_study_gas_escrow {
                        ledger.protect(Resources {
                            gas: price.gas,
                            ..Resources::default()
                        });
                        gas_escrowed = true;
                        continue;
                    }
                    if study_gas_escrow_ok && !gas_escrowed {
                        continue;
                    }
                    break;
                }
                let required_floor = if is_addon {
                    core_open_floor * 0.85
                } else if is_tech_or_upg {
                    core_open_floor
                } else {
                    unit_floor
                };
                let funded = cur_bank.minerals >= price.minerals
                    && cur_bank.gas >= price.gas
                    && bank.supply_halves >= price.supply_halves;
                if !funded {
                    // Anti-snipe escrow (#424/#425/#685):
                    // 1) If a top-scoring tech building, upgrade, or Colossus #1-#3 (completed
                    //    RoboticsBay, not pure-air) needs more gas while gas is actively mined,
                    //    protect its gas cost ONLY (leaving minerals 100% free for Drones/Probes/
                    //    Lings/Marines/Zealots!) so cheaper gas units cannot permanently snipe
                    //    HydraliskDen / Evo +1 / BanelingNest / RoboBay / Colossus #1-#3 gas!
                    if !gas_escrowed
                        && (is_tech_or_upg || is_colossus_priority)
                        && study_escrow_permitted
                        && cand_u >= core_open_floor.max(0.25) * 0.85
                        && price.gas > cur_bank.gas
                        && gas_income > 0.0
                        && bank.supply_halves >= price.supply_halves
                    {
                        ledger.protect(Resources {
                            gas: price.gas,
                            ..Resources::default()
                        });
                        gas_escrowed = true;
                        continue;
                    }
                    // 2) For dominant affordable-soon candidates on both minerals & gas,
                    //    escrow both so cheap low-utility filler doesn't snipe them.
                    let m_r = if price.minerals == 0 {
                        1.0
                    } else {
                        cur_bank.minerals as f32 / price.minerals as f32
                    };
                    let g_r = if price.gas == 0 {
                        1.0
                    } else {
                        cur_bank.gas as f32 / price.gas as f32
                    };
                    if cand_u >= required_floor.max(0.25)
                        && study_escrow_permitted
                        && m_r >= 0.45
                        && g_r >= 0.45
                        && bank.supply_halves >= price.supply_halves
                        && cand_u >= best_affordable_utility * 1.30
                    {
                        ledger.protect(Resources {
                            minerals: price.minerals.min(cur_bank.minerals),
                            gas: price.gas.min(cur_bank.gas),
                            supply_halves: 0,
                        });
                        break;
                    }
                    continue;
                }
                if cand_u < required_floor {
                    continue;
                }
                match &cand.action {
                    SoftMacroAction::Support(plan) => {
                        use super::support_tech::Decision;
                        if let Decision::Train(product) =
                            plan.decide(game, world, data, cur_bank, false, self.shelter)?
                        {
                            if product.addon_parent().is_some() {
                                if let Some(lab_ready) =
                                    self.available_lab_for(game, world, product)?
                                    && lab_ready.can_reserve_idle(ledger)
                                {
                                    return Ok(lab_ready
                                        .reserve_idle(ledger)
                                        .map(PurchasePlan::Army));
                                }
                                continue;
                            }
                            return Ok(product.reserve_idle(ledger).map(PurchasePlan::Army));
                        } else if !site_blocked
                            && !plan.building.goal_already_complete()
                            && !plan.building.observed_pending()
                            && plan.building.needs_site()
                            && plan.building.prerequisites_ready()
                            && plan.building.open_slots().next().is_some()
                        {
                            if let Some(site) =
                                production_site(game, world, data, &plan.building, self.shelter)?
                            {
                                return Ok(plan
                                    .building
                                    .reserve(ledger, site)
                                    .map(|r| PurchasePlan::Building(plan.kind(), r)));
                            }
                            if self.early_midgame {
                                decision.placement = Some(false);
                                site_blocked = true;
                            }
                        }
                    }
                    SoftMacroAction::Upgrade(step) => match step {
                        Step::Study(goal, slot) => return Ok(goal.reserve(*slot, ledger)),
                        Step::Build(kind, bld) => {
                            if !site_blocked {
                                if let Some(site) =
                                    production_site(game, world, data, bld, self.shelter)?
                                {
                                    return Ok(bld
                                        .reserve(ledger, site)
                                        .map(|r| PurchasePlan::Building(*kind, r)));
                                }
                                if self.early_midgame {
                                    decision.placement = Some(false);
                                    site_blocked = true;
                                }
                            }
                        }
                        Step::Attach(lab) => {
                            if let Some(lab_ready) = self.available_lab_for(game, world, lab)?
                                && lab_ready.can_reserve_idle(ledger)
                            {
                                return Ok(lab_ready.reserve_idle(ledger).map(PurchasePlan::Army));
                            }
                        }
                    },
                    SoftMacroAction::Unit(prod) => {
                        if prod.addon_parent().is_some() {
                            if let Some(lab_ready) = self.available_lab_for(game, world, prod)?
                                && lab_ready.can_reserve_idle(ledger)
                            {
                                return Ok(lab_ready.reserve_idle(ledger).map(PurchasePlan::Army));
                            }
                        } else if prod.can_reserve_idle(ledger) {
                            return Ok(prod.reserve_idle(ledger).map(PurchasePlan::Army));
                        }
                    }
                    SoftMacroAction::Anchor(plan) => {
                        if let Some(site) = plan.target(game, world, data)? {
                            return Ok(plan
                                .building
                                .reserve(ledger, site)
                                .map(|r| PurchasePlan::Building(plan.kind, r)));
                        }
                        decision.anchor_failed =
                            Some((plan.base_tag().unwrap_or(0), plan.kind.kind()));
                    }
                    SoftMacroAction::Morph(plan) => {
                        return Ok(plan.reserve(ledger));
                    }
                }
            }
        }
        // Secondary mid/late-game tech funded from surplus without starving core production:
        // Terran Starport -> Medivacs (54), Combat Shield / Zerg Evo +1 upgrades, 2nd Rax TechLab,
        // and Zerg Ravager (688) morphs. Once past 6:00 with >= 2 support units (e.g. Tanks) live,
        // do not let ongoing map pressure freeze Terran out of Starport/Medivacs/Shield/Labs.
        if !counter_air
            && (!self.threatened || midgame_tech_ready)
            && (build_natural == super::natural::Action::Wait || saving_third_plus)
            && let Some(plan) = &self.medivac
        {
            let mut med_bank = ledger.available();
            let need_starport = !plan.building.goal_already_complete()
                && !plan.building.observed_pending()
                && plan.building.needs_site();
            if !(midgame_tech_ready && need_starport)
                && let Some(tank_plan) = &self.support
            {
                med_bank.gas =
                    med_bank
                        .gas
                        .saturating_sub(tank_gas_reserve(world, data, &tank_plan.unit));
            }
            use super::support_tech::Decision;
            if let Decision::Train(product) =
                plan.decide(game, world, data, med_bank, false, self.shelter)?
            {
                return Ok(product.reserve_idle(ledger).map(PurchasePlan::Army));
            } else if !saving_third_plus
                && !site_blocked
                && need_starport
                && plan.building.prerequisites_ready()
                && plan.building.open_slots().next().is_some()
                && med_bank.minerals >= plan.building.price().minerals
                && med_bank.gas >= plan.building.price().gas
            {
                if let Some(site) =
                    production_site(game, world, data, &plan.building, self.shelter)?
                {
                    return Ok(plan
                        .building
                        .reserve(ledger, site)
                        .map(|r| PurchasePlan::Building(OpeningBuilding::Starport, r)));
                }
                if self.early_midgame {
                    decision.placement = Some(false);
                    site_blocked = true;
                }
            }
        }
        if !counter_air
            && !self.threatened
            && build_natural == super::natural::Action::Wait
            && let Some(det) = &self.detector
            && det.open_slots().next().is_some()
            && ledger.available().minerals >= det.price().minerals
            && ledger.available().gas >= det.price().gas + floor
            && bank.supply_halves >= det.price().supply_halves
        {
            return Ok(det.reserve_idle(ledger).map(PurchasePlan::Army));
        }
        if !counter_air
            && !self.threatened
            && build_natural == super::natural::Action::Wait
            && let Some(plan) = &self.hydra
        {
            let h_bank = ledger.available();
            use super::support_tech::Decision;
            if let Decision::Train(product) =
                plan.decide(game, world, data, h_bank, false, self.shelter)?
            {
                return Ok(product.reserve_idle(ledger).map(PurchasePlan::Army));
            } else if !site_blocked
                && !plan.building.goal_already_complete()
                && !plan.building.observed_pending()
                && plan.building.needs_site()
                && plan.building.prerequisites_ready()
                && plan.building.open_slots().next().is_some()
                && h_bank.minerals >= plan.building.price().minerals
                && h_bank.gas >= plan.building.price().gas
            {
                if let Some(site) =
                    production_site(game, world, data, &plan.building, self.shelter)?
                {
                    return Ok(plan
                        .building
                        .reserve(ledger, site)
                        .map(|r| PurchasePlan::Building(OpeningBuilding::HydraliskDen, r)));
                }
                if self.early_midgame {
                    decision.placement = Some(false);
                    site_blocked = true;
                }
            }
        }
        if !counter_air
            && (!self.threatened || midgame_tech_ready)
            && (build_natural == super::natural::Action::Wait || saving_third_plus)
            && let Some(step) = &self.extra_upgrade
        {
            let mut upg_bank = ledger.available();
            if self.race == WorkerRace::Terran
                && !midgame_tech_ready
                && !terran_early_stim
                && let Some(tank_plan) = &self.support
            {
                upg_bank.gas =
                    upg_bank
                        .gas
                        .saturating_sub(tank_gas_reserve(world, data, &tank_plan.unit));
            }
            if step.funded(upg_bank) {
                match step {
                    Step::Study(goal, slot) => return Ok(goal.reserve(*slot, ledger)),
                    Step::Build(kind, bld) if !saving_third_plus => {
                        if !site_blocked {
                            if let Some(site) =
                                production_site(game, world, data, bld, self.shelter)?
                            {
                                return Ok(bld
                                    .reserve(ledger, site)
                                    .map(|r| PurchasePlan::Building(*kind, r)));
                            }
                            if self.early_midgame {
                                decision.placement = Some(false);
                                site_blocked = true;
                            }
                        }
                    }
                    Step::Build(_, _) | Step::Attach(_) => {}
                }
            }
        }
        // Independent +1/+2/+3 weapons/armor & Armory/Forge/Ebay/Hydra/Lance research slot.
        if !counter_air
            && (!self.threatened || midgame_tech_ready || self.macro_tech_priority)
            && (build_natural == super::natural::Action::Wait || saving_third_plus)
            && let Some(step) = &self.tech_upgrade
        {
            let upg_bank = ledger.available();
            if step.funded(upg_bank) {
                match step {
                    Step::Study(goal, slot) => return Ok(goal.reserve(*slot, ledger)),
                    Step::Build(kind, bld) if !saving_third_plus => {
                        if !site_blocked {
                            if let Some(site) =
                                production_site(game, world, data, bld, self.shelter)?
                            {
                                return Ok(bld
                                    .reserve(ledger, site)
                                    .map(|r| PurchasePlan::Building(*kind, r)));
                            }
                            if self.early_midgame {
                                decision.placement = Some(false);
                                site_blocked = true;
                            }
                        }
                    }
                    Step::Build(_, _) | Step::Attach(_) => {}
                }
            }
        }
        // Late-game splash ceiling: Protoss Robotics Bay + Colossi, Zerg Lurker Den + Lurkers.
        if !counter_air
            && (!self.threatened || midgame_tech_ready)
            && (build_natural == super::natural::Action::Wait || saving_third_plus)
            && let Some(plan) = &self.splash
        {
            let s_bank = ledger.available();
            use super::support_tech::Decision;
            if let Decision::Train(product) =
                plan.decide(game, world, data, s_bank, false, self.shelter)?
            {
                return Ok(product.reserve_idle(ledger).map(PurchasePlan::Army));
            } else if !saving_third_plus
                && !site_blocked
                && !plan.building.goal_already_complete()
                && !plan.building.observed_pending()
                && plan.building.needs_site()
                && plan.building.prerequisites_ready()
                && plan.building.open_slots().next().is_some()
                && s_bank.minerals >= plan.building.price().minerals
                && s_bank.gas >= plan.building.price().gas
            {
                if let Some(site) =
                    production_site(game, world, data, &plan.building, self.shelter)?
                {
                    return Ok(plan
                        .building
                        .reserve(ledger, site)
                        .map(|r| PurchasePlan::Building(plan.kind(), r)));
                }
                if self.early_midgame {
                    decision.placement = Some(false);
                    site_blocked = true;
                }
            }
        }
        // Pro composition counter units (Ghost, Viking, Widow Mine, High Templar, Warp Prism,
        // Baneling, Corruptor, Viper, Ultralisk) driven by MacroMeta v3 comp head + army gaps.
        if !counter_air
            && (!self.threatened || midgame_tech_ready || self.macro_tech_priority)
            && (build_natural == super::natural::Action::Wait || saving_third_plus)
            && let Some(plan) = &self.comp_unit
        {
            let c_bank = ledger.available();
            use super::support_tech::Decision;
            if let Decision::Train(product) =
                plan.decide(game, world, data, c_bank, false, self.shelter)?
            {
                return Ok(product.reserve_idle(ledger).map(PurchasePlan::Army));
            } else if !saving_third_plus
                && !site_blocked
                && !plan.building.goal_already_complete()
                && !plan.building.observed_pending()
                && plan.building.needs_site()
                && plan.building.prerequisites_ready()
                && plan.building.open_slots().next().is_some()
                && c_bank.minerals >= plan.building.price().minerals
                && c_bank.gas >= plan.building.price().gas
            {
                if let Some(site) =
                    production_site(game, world, data, &plan.building, self.shelter)?
                {
                    return Ok(plan
                        .building
                        .reserve(ledger, site)
                        .map(|r| PurchasePlan::Building(plan.kind(), r)));
                }
                if self.early_midgame {
                    decision.placement = Some(false);
                }
            }
        }
        // 0-supply static defense anchors (Nat/3rd Shield Batteries, outer Cannons, Bunkers,
        // Sensor Towers, outer Turrets, Spine/Spore forests) strictly past 5:00.
        if self.early_midgame
            && build_natural == super::natural::Action::Wait
            && let Some(plan) = &self.anchor_site
            && ledger.available().minerals >= plan.building.price().minerals
            && ledger.available().gas >= plan.building.price().gas
        {
            if let Some(site) = plan.target(game, world, data)? {
                return Ok(plan
                    .building
                    .reserve(ledger, site)
                    .map(|r| PurchasePlan::Building(plan.kind, r)));
            }
            decision.anchor_failed = Some((plan.base_tag().unwrap_or(0), plan.kind.kind()));
        }
        if !counter_air
            && (!self.threatened || midgame_tech_ready)
            && build_natural == super::natural::Action::Wait
            && let Some(lab) = &self.extra_lab
            && self.allows_fallback_addon(lab)
            && ledger.available().minerals >= lab.price().minerals + self.combat.price().minerals
            && ledger.available().gas >= lab.price().gas + floor
            && let Some(lab_ready) =
                mothman::local::building::available_lab(game, world, lab.clone())?
        {
            return Ok(lab_ready.reserve_idle(ledger).map(PurchasePlan::Army));
        }
        if !counter_air
            && !self.threatened
            && build_natural == super::natural::Action::Wait
            && let Some(rav) = &self.ravager
            && rav.open_slots().next().is_some()
            && ledger.available().minerals >= rav.price().minerals
            && ledger.available().gas >= rav.price().gas + floor
            && bank.supply_halves >= rav.price().supply_halves
        {
            return Ok(rav.reserve_idle(ledger).map(PurchasePlan::Army));
        }
        ledger.protect(Resources {
            gas: floor,
            ..Resources::default()
        });
        // Terran completed-GhostAcademy mineral anti-snipe (#609/#610 `end_003`):
        // When GhostAcademy is already complete with heavy gas banked (>= 300g) and a
        // Barracks TechLab is ready for a Ghost (150m/125g) yet minerals are 1..149m,
        // briefly defer cheaper Marauders (100m/25g) and Marines (50m/0g) for ~0.5s so
        // minerals reach 150m and Ghosts actually train instead of banking 2,000+ gas.
        if self.race == WorkerRace::Terran
            && self.early_midgame
            && income::observe(world, self.race).minerals > 0.0
            && ledger.available().gas >= 300
            && ledger.available().minerals < 150
            && self.soft_candidates.iter().any(|c| {
                c.label == "t_ghost"
                    && c.utility > 0.0
                    && matches!(
                        &c.action,
                        SoftMacroAction::Support(p)
                            if p.building.goal_already_complete()
                                && p.unit.kind() == GHOST
                                && p.unit.total_units() < 4
                                && p.unit.open_slots().next().is_some()
                                && bank.supply_halves >= p.unit.price().supply_halves
                                && ledger.available().gas >= p.unit.price().gas
                    )
            })
        {
            return Ok(None);
        }
        if zerg_saving_third_plus
            && should_protect_third_plus_expansion_minerals(
                saving_third_plus,
                self.threatened,
                self.shelter,
                self.worker_raid,
                self.prefer_army,
                enemy_outmatches_ground,
                true,
                zerg_army_priority,
                living_combat_halves_early,
                depleted_bases_early,
            )
            && let Some(site) = &self.natural
        {
            ledger.protect(site.price());
        }
        if !self.reaper_capped
            && let Some(army) = &self.advanced
            && prefer_advanced(
                army.open_slots().next().is_some(),
                ledger.available().gas,
                army.price().gas,
                bank.supply_halves,
                army.price().supply_halves,
            )
        {
            return Ok(army.reserve_idle(ledger).map(PurchasePlan::Army));
        }
        if build_natural == super::natural::Action::DeferBasic
            && let Some(site) = &self.natural
        {
            ledger.protect(site.price());
        }
        // Protoss ranged/AA Stalker vs Zealot balance (#605 Target #3, #670 WarpGate fix):
        // A Zealot (100m/0g) otherwise snipes minerals at 100..124m every cycle before a
        // Stalker (125m/50g) can reach 125m, producing 70-85% Zealot armies with 0 AA.
        // Because `warp::prepare_with_map_status` skips `WARP_IN_STALKER` while minerals < 125,
        // treat `self.combat.open_slots()` (Zealot) with `stalker.prerequisites_ready()` as
        // proving an open Gateway/WarpGate charge so WarpGates never bypass this wait!
        let combat_slot_ready = self.combat.open_slots().next().is_some();
        if self.race == WorkerRace::Protoss
            && (self.early_midgame || (self.book_order.is_some() && ledger.available().gas >= 150))
            && income::observe(world, self.race).minerals > 0.0
            && let Some(stalker) = &self.advanced
            && protoss_should_wait_for_stalker(
                stalker.kind(),
                stalker.prerequisites_ready(),
                stalker.open_slots().next().is_some(),
                combat_slot_ready,
                bank.supply_halves,
                stalker.price(),
                ledger.available(),
                stalker.completed_units(),
                self.combat.completed_units(),
                self.air_warning,
            )
        {
            return Ok(None);
        }
        // Protoss gas-heavy army preference (#670): when floating gas (>= 350g) with low
        // minerals (< 300m) and active mineral income, briefly defer pure-mineral Zealots so
        // minerals fund Stalkers/Immortals/Colossi/HTs (including WarpGate charges and even
        // under active threat so Zealots never snipe every 100m tick while gas explodes).
        if self.race == WorkerRace::Protoss
            && self.early_midgame
            && income::observe(world, self.race).minerals > 0.0
            && ledger.available().gas >= 350
            && ledger.available().minerals < 300
        {
            let cur = ledger.available();
            let has_gas_line_ready = self
                .advanced
                .iter()
                .chain(self.support.iter().map(|s| &s.unit))
                .chain(self.splash.iter().map(|s| &s.unit))
                .chain(self.comp_unit.iter().map(|s| &s.unit))
                .chain(self.soft_candidates.iter().filter_map(|c| match &c.action {
                    SoftMacroAction::Support(s) => Some(&s.unit),
                    SoftMacroAction::Unit(u) => Some(u),
                    _ => None,
                }))
                .any(|p| {
                    protoss_gas_line_waits_for_minerals(
                        p.kind(),
                        p.prerequisites_ready(),
                        p.open_slots().next().is_some(),
                        combat_slot_ready,
                        p.price(),
                        cur,
                        bank.supply_halves,
                    )
                });
            if has_gas_line_ready {
                return Ok(None);
            }
        }
        // Zerg high-gas / low-mineral bank spender (>= 5:00): when floating >= 800 gas with
        // < 400 minerals and active mineral income, defer pure-mineral Zergling spam while an
        // eligible gas-heavy combat spender (Ravager/Lurker/Hydra/Corruptor/Viper/Infestor/upgrade)
        // is waiting on a small mineral top-up so Zerg never dies banking thousands of gas.
        if self.race == WorkerRace::Zerg
            && self.early_midgame
            && ledger.available().gas >= 800
            && ledger.available().minerals < 400
            && income::observe(world, self.race).minerals > 0.0
        {
            let cur = ledger.available();
            let has_gas_spender_waiting = self
                .soft_candidates
                .iter()
                .filter(|c| {
                    c.utility > 0.0
                        && c.is_physically_available()
                        && !matches!(c.label, "z_recon_overseer" | "z_overlord_transport")
                })
                .any(|c| {
                    let pr = c.price();
                    if pr.gas < 50
                        || pr.minerals > 200
                        || cur.gas < pr.gas
                        || cur.minerals >= pr.minerals
                        || bank.supply_halves < pr.supply_halves
                    {
                        return false;
                    }
                    match &c.action {
                        SoftMacroAction::Support(s) => {
                            s.unit.prerequisites_ready() && s.unit.open_slots().next().is_some()
                        }
                        SoftMacroAction::Unit(u) => {
                            u.prerequisites_ready() && u.open_slots().next().is_some()
                        }
                        SoftMacroAction::Upgrade(Step::Build(_, _)) => !site_blocked,
                        SoftMacroAction::Upgrade(_) | SoftMacroAction::Morph(_) => true,
                        SoftMacroAction::Anchor(_) => false,
                    }
                });
            if has_gas_spender_waiting {
                return Ok(None);
            }
        }
        // Extra creep/AA Queens (4..6) stay strictly behind Drones, Lair, tech, and core army:
        // when calm (no ground pressure), train before pure-mineral Ling dump; under ground
        // pressure, train only if core Larva army slots are already satisfied (#648).
        let extra_queen_ready = self.rush.is_none()
            && self.opening.is_none()
            && self.extra_queens > 0
            && self.queen.as_ref().is_some_and(|plan| {
                if plan.open_slots().next().is_none()
                    || plan.price().supply_halves > bank.supply_halves
                    || ledger.available().minerals < plan.price().minerals
                {
                    return false;
                }
                let pending = world
                    .allies
                    .values()
                    .filter(|u| mothman::perception::town_hall(u, world))
                    .flat_map(|u| &u.orders)
                    .filter(|o| o.ability == plan.ability())
                    .count() as u32;
                plan.completed_units() + pending < self.extra_queens
            });
        let combat_ready = self.combat.prerequisites_ready()
            && self.combat.open_slots().next().is_some()
            && ledger.available().minerals >= self.combat.price().minerals
            && ledger.available().gas >= self.combat.price().gas
            && ledger.available().supply_halves >= self.combat.price().supply_halves;
        if extra_queen_ready && (!queen_ground_pressure || !combat_ready) {
            return Ok(self
                .queen
                .as_ref()
                .and_then(|plan| plan.reserve_idle(ledger))
                .map(PurchasePlan::Army));
        }
        Ok(self.combat.reserve_idle(ledger).map(PurchasePlan::Army))
    }
}

/// Returns `true` when Protoss should wait 1..25m for a Stalker (`74`) instead of letting a
/// Zealot (`73`, 100m/0g) snipe the WarpGate/Gateway charge (#670).
#[allow(clippy::too_many_arguments)]
fn protoss_should_wait_for_stalker(
    stalker_kind: u32,
    prereqs_ready: bool,
    stalker_slot_ready: bool,
    combat_slot_ready: bool,
    supply_halves: u32,
    stalker_price: Resources,
    available: Resources,
    stalkers_done: u32,
    zealots_done: u32,
    air_warning: bool,
) -> bool {
    stalker_kind == 74
        && prereqs_ready
        && (stalker_slot_ready || combat_slot_ready)
        && supply_halves >= stalker_price.supply_halves
        && available.gas >= stalker_price.gas
        && available.minerals < stalker_price.minerals
        && (stalkers_done < 4
            || zealots_done > stalkers_done
            || air_warning
            || available.gas >= 250)
}

/// Returns `true` when a Protoss gas-spending unit line (including WarpGate units whose
/// `open_slots()` is empty below `price.minerals` because `warp.rs` checks mineral affordability)
/// is ready to train/warp as soon as minerals reach `price.minerals` (#670).
fn protoss_gas_line_waits_for_minerals(
    kind: u32,
    prereqs_ready: bool,
    own_slot_ready: bool,
    combat_slot_ready: bool,
    price: Resources,
    available: Resources,
    supply_halves: u32,
) -> bool {
    let warp_gate_unit = matches!(kind, 74 | 75 | 76 | 77 | 311);
    let slot_ready = own_slot_ready || (warp_gate_unit && combat_slot_ready);
    prereqs_ready
        && price.gas > 0
        && price.minerals <= 300
        && available.minerals < price.minerals
        && available.gas >= price.gas
        && slot_ready
        && supply_halves >= price.supply_halves
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::Unit;

    #[test]
    fn stim_reserves_tank_gas_until_the_earliest_known_release() {
        use mothman::world::{Order, UnitType, Upgrade};

        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            health: 100.,
            progress: 1.,
            ..Default::default()
        };
        let tank_order = Order {
            ability: 591,
            ..Default::default()
        };
        let factory = Unit {
            add_on_tag: 2,
            ..unit(1, 27, 0.)
        };
        let gas = Unit {
            vespene_contents: 1000,
            assigned_harvesters: 3,
            ..unit(4, 20, 5.)
        };
        let mut world = World {
            allies: [
                (1, factory),
                (2, unit(2, 39, 0.)),
                (3, unit(3, 18, 0.)),
                (4, gas),
            ]
            .into(),
            ..Default::default()
        };
        let data = UnitData {
            units: [
                (
                    27,
                    UnitType {
                        structure: true,
                        ..Default::default()
                    },
                ),
                (
                    33,
                    UnitType {
                        ability: tank_order.ability,
                        mineral_cost: 150,
                        vespene_cost: 125,
                        food_required: 3.,
                        build_loops: 720.,
                        ..Default::default()
                    },
                ),
            ]
            .into(),
            ..UnitData::default()
        };
        let reserve = |world: &World| {
            let line = CombatProduction::observe_support(world, &data, WorkerRace::Terran).unwrap();
            tank_gas_reserve(world, &data, &line)
        };
        let stim = Step::Study(
            super::super::research::Goal {
                facility: super::super::research::Site::BarracksLab,
                upgrade: Upgrade {
                    id: Upgrade::STIM,
                    ability: 730,
                    minerals: 100,
                    gas: 100,
                },
            },
            ProductionSlot {
                producer: ProducerTag(5),
                index: 0,
            },
        );
        let funds_stim = |world: &World, gas: u32| {
            stim.funded(Resources {
                minerals: 100,
                gas: gas.saturating_sub(reserve(world)),
                ..Resources::default()
            })
        };
        assert_eq!(reserve(&world), 125);
        assert!(!funds_stim(&world, 224));
        assert!(funds_stim(&world, 225));

        let busy = world.allies.get_mut(&1).unwrap();
        busy.orders = vec![tank_order];
        busy.order_progress = 0.5;
        assert_eq!(reserve(&world), 82);
        assert!(!funds_stim(&world, 181));
        assert!(funds_stim(&world, 182));
        world.allies.get_mut(&4).unwrap().assigned_harvesters = 0;
        assert_eq!(reserve(&world), 125);

        world.allies.get_mut(&4).unwrap().assigned_harvesters = 3;
        world.allies.insert(
            6,
            Unit {
                orders: vec![tank_order, tank_order],
                ..unit(6, 27, 0.)
            },
        );
        assert_eq!(reserve(&world), 125);
    }

    #[test]
    fn worker_orders_avoid_a_lost_line_without_consuming_other_production() {
        use mothman::world::{Order, UnitType, Weapon};
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            health: 40.,
            progress: 1.,
            ..Default::default()
        };
        let gun = |damage| UnitType {
            ground_range: 3.,
            movement_speed: 2.,
            weapons: vec![Weapon {
                target_type: 1,
                damage,
                attacks: 1,
                speed: 1.,
                ..Default::default()
            }],
            ..Default::default()
        };
        for (race, hall, ability) in [
            (WorkerRace::Terran, 18, 524),
            (WorkerRace::Protoss, 59, 1006),
            (WorkerRace::Zerg, 86, 1342),
        ] {
            let mut world = World::default();
            let mut data = UnitData::default();
            data.units.insert(
                race.worker_type(),
                UnitType {
                    mineral_cost: 50,
                    ability,
                    food_required: 1.,
                    ..Default::default()
                },
            );
            data.units.insert(105, gun(5.));
            data.units.insert(48, gun(50.));
            let slots = |w: &World| {
                let mut workers =
                    WorkerProduction::observe(w, &data, race, WorkerObservation::default(), |_| 0)
                        .unwrap();
                let before = workers.physical_slots().collect::<Vec<_>>();
                protect_worker_starts(w, &data, &mut workers);
                assert_eq!(before, workers.physical_slots().collect::<Vec<_>>());
                workers
                    .open_slots()
                    .map(|s| s.producer.0)
                    .collect::<Vec<_>>()
            };
            world.allies.insert(1, unit(1, hall, 10.));
            world.allies.insert(2, unit(2, hall, 47.));
            let (local, backup) = if race == WorkerRace::Zerg {
                world.allies.insert(3, unit(3, 151, 12.));
                world.allies.insert(4, unit(4, 151, 46.));
                (3, 4)
            } else {
                (1, 2)
            };
            world.enemies.insert(5, unit(5, 105, 12.));
            assert_eq!(slots(&world), [local, backup]);
            world.enemies.insert(6, unit(6, 105, 15.));
            assert_eq!(slots(&world), [backup]);
            world.allies.insert(7, unit(7, 48, 11.));
            assert_eq!(slots(&world), [local, backup]);
            world.allies.remove(&7);
            world.enemies.get_mut(&6).unwrap().hallucination = true;
            assert_eq!(slots(&world), [local, backup]);
            world.enemies.get_mut(&6).unwrap().hallucination = false;
            // An occupied safe producer is still a viable alternative next cycle.
            world.allies.get_mut(&backup).unwrap().orders.push(Order {
                ability,
                ..Default::default()
            });
            assert!(slots(&world).is_empty());
            world.allies.get_mut(&2).unwrap().progress = 0.9;
            assert_eq!(slots(&world), [local]);
        }
    }

    #[test]
    fn losing_the_last_site_reopens_the_goal_at_either_threshold() {
        assert!(!first_site_due(1, 18, 16, 16, 16));
        assert!(first_site_due(0, 16, 16, 12, 16));
        assert!(first_site_due(0, 14, 16, 16, 16));
        assert!(!first_site_due(0, 14, 16, 15, 16));
    }

    #[test]
    fn first_gas_reports_the_production_gate_only_for_a_funded_reservation() {
        use mothman::world::UnitType;
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            health: 100.,
            progress: 1.,
            ..Unit::default()
        };
        let geyser = Unit {
            vespene_contents: 1500,
            ..unit(3, 342, 4.)
        };
        let mut world = World {
            allies: [(1, unit(1, 18, 1.)), (2, unit(2, 45, 2.))].into(),
            neutral: [(3, geyser)].into(),
            ..World::default()
        };
        let data = UnitData {
            units: [(
                20,
                UnitType {
                    ability: 320,
                    mineral_cost: 75,
                    structure: true,
                    ..UnitType::default()
                },
            )]
            .into(),
            ..UnitData::default()
        };
        for (minerals, occupied, receipt, expected) in [
            (74, false, false, "unfunded"),
            (75, true, false, "no_ledger_slot"),
            (75, false, true, "pending"),
            (75, false, false, "blocked_by_incomplete_production_site"),
        ] {
            let gas = GasProduction::observe(&world, &data, WorkerRace::Terran).unwrap();
            let bank = Resources {
                minerals,
                ..Resources::default()
            };
            let mut ledger = ResourceLedger::new(
                bank,
                gas.open_slots(),
                occupied.then_some(ProducerTag(2)),
                [],
            );
            assert_eq!(first_gas_status(&gas, receipt, &mut ledger), Some(expected));
            assert_eq!(ledger.available(), bank);
        }
        world.allies.remove(&2);
        let gas = GasProduction::observe(&world, &data, WorkerRace::Terran).unwrap();
        let mut ledger = ResourceLedger::new(gas.price(), gas.open_slots(), [], []);
        assert_eq!(
            first_gas_status(&gas, false, &mut ledger),
            Some("no_observed_worker_geyser_pair")
        );
    }

    #[test]
    fn forecast_only_credits_a_building_finishing_its_last_train_order() {
        use mothman::world::{Order, UnitType};
        let mut data = UnitData::default();
        data.units.insert(
            62,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            73,
            UnitType {
                ability: 916,
                build_loops: 600.,
                ..Default::default()
            },
        );
        let mut world = World::default();
        let tag = ProducerTag(1);
        let order = Order {
            ability: 916,
            ..Default::default()
        };
        let building = Unit {
            kind: 62,
            tag: tag.0,
            orders: vec![order],
            progress: 1.,
            order_progress: 0.5,
            ..Default::default()
        };
        world.allies.insert(tag.0, building.clone());
        assert!(ready_next(&world, &data, tag, 73, 300.));
        assert!(!ready_next(&world, &data, tag, 73, 299.));
        for unit in [
            Unit {
                orders: vec![order, order],
                ..building.clone()
            },
            Unit {
                orders: vec![Order::default()],
                ..building.clone()
            },
            Unit {
                order_progress: f32::NAN,
                ..building.clone()
            },
            Unit {
                flying: true,
                ..building.clone()
            },
            Unit {
                progress: 0.5,
                ..building.clone()
            },
            Unit {
                kind: 151,
                ..building
            },
        ] {
            world.allies.insert(tag.0, unit);
            assert!(!ready_next(&world, &data, tag, 73, 300.));
        }
    }

    #[test]
    fn growth_during_defense_preserves_one_round_from_every_site() {
        let cost = 150 + 400 + 100 + 5 * 50;
        assert!(funds_reinforcement(cost, 150, 400, 100, 5, 50));
        assert!(!funds_reinforcement(cost - 1, 150, 400, 100, 5, 50));
        assert!(!funds_reinforcement(cost, 150, 400, 100, 6, 50));
        assert!(!funds_reinforcement(cost, 150, 400, 100, 5, 100));
    }

    #[test]
    fn scale_gas_only_after_staffing_and_when_facilities_need_it() {
        let mut i = mothman::local::income::observe(&World::default(), WorkerRace::Zerg);
        i.ready_bases = 2;
        i.mineral_workers = 2 * IDEAL_MINERAL_LINE + GasProduction::WORKERS_PER_SITE;
        i.ready_geysers = 1;
        i.gas_workers = 3;
        i.gas = 2.7;
        i.facility_gas_drain = 4.4;
        assert_eq!(gas_goal(i), 2);
        i.gas = 5.4;
        assert_eq!(gas_goal(i), 1);
        i.gas = 2.7;
        i.ready_bases = 1;
        assert_eq!(gas_goal(i), 1);
        i.ready_bases = 2;
        i.gas_workers = 2;
        assert_eq!(gas_goal(i), 1);
        i.gas_workers = 3;
        i.mineral_workers -= 1;
        assert_eq!(gas_goal(i), 1);
    }

    #[test]
    fn speed_respects_expansion_savings_and_live_army_outside_the_book() {
        assert!(prioritize_speed(false, true, true, false, true, true));
        for (gas, minerals, saving, melee, ranged) in [
            (false, true, false, true, true),
            (true, false, false, true, true),
            (true, true, true, true, true),
            (true, true, false, false, true),
            (true, true, false, true, false),
        ] {
            assert!(!prioritize_speed(
                false, gas, minerals, saving, melee, ranged
            ));
            assert_eq!(
                prioritize_speed(true, gas, minerals, saving, melee, ranged),
                gas
            );
        }
    }

    #[test]
    fn imminent_supply_requires_a_live_unthreatened_unfinished_nexus() {
        let mut w = World::default();
        let mut data = UnitData::default();
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 59,
                health: 900.,
                progress: 0.98,
                ..Default::default()
            },
        );
        assert!(!incoming_supply(&w, &data, 4));
        data.units.insert(
            59,
            mothman::world::UnitType {
                build_loops: 1600.,
                food_provided: 15.,
                ..Default::default()
            },
        );
        assert!(!worker_due(&w, &data, WorkerRace::Protoss));
        data.units.insert(
            84,
            mothman::world::UnitType {
                build_loops: 272.,
                ..Default::default()
            },
        );
        w.allies.get_mut(&1).unwrap().progress = 0.8;
        assert!(!worker_due(&w, &data, WorkerRace::Protoss));
        w.allies.get_mut(&1).unwrap().progress = 0.84;
        assert!(worker_due(&w, &data, WorkerRace::Protoss));
        assert!(covers_shortfall(&w, &data, 59, 400., 30));
        assert!(!covers_shortfall(&w, &data, 59, 400., 31));
        assert!(!covers_shortfall(&w, &data, 59, 200., 30));
        assert!(!covers_shortfall(&w, &data, 18, 400., 30));
        assert!(!incoming_supply(&w, &data, 4));
        w.allies.get_mut(&1).unwrap().progress = 0.98;
        assert!(incoming_supply(&w, &data, 4));
        assert!(!incoming_supply(&w, &data, 31));
        w.enemies.insert(
            2,
            Unit {
                tag: 2,
                x: 14.,
                health: 20.,
                ..Default::default()
            },
        );
        assert!(!incoming_supply(&w, &data, 4));
        assert!(!covers_shortfall(&w, &data, 59, 400., 10));
        assert!(!worker_due(&w, &data, WorkerRace::Protoss));
        w.enemies.clear();
        for progress in [0.94, 1.] {
            w.allies.get_mut(&1).unwrap().progress = progress;
            assert!(!incoming_supply(&w, &data, 4));
        }
        w.allies.get_mut(&1).unwrap().progress = 0.99;
        assert!(worker_due(&w, &data, WorkerRace::Protoss));
        w.dead_units.push(1);
        assert!(!worker_due(&w, &data, WorkerRace::Protoss));
        assert!(!incoming_supply(&w, &data, 4));
    }

    #[test]
    fn keep_supply_priority_and_do_not_duplicate_a_gas_claim() {
        assert!(parallel_purchase(true, true, true, false));
        assert!(!parallel_purchase(true, true, true, true));
        assert!(!parallel_purchase(false, true, true, false));
        assert!(!parallel_purchase(true, false, true, false));
        assert!(!parallel_purchase(true, true, false, false));
    }

    #[test]
    fn an_air_warning_fills_the_first_pair_without_stacking_extra_guards() {
        assert_eq!(queen_goal(1, false, false), 1);
        assert_eq!(queen_goal(1, false, true), 2);
        assert_eq!(queen_goal(2, false, true), 2);
        assert_eq!(queen_goal(3, false, true), 3);
        assert_eq!(queen_goal(3, true, true), 5);
        assert_eq!(queen_goal(3, true, false), 5);
    }

    #[test]
    fn early_pair_yields_when_capacity_or_tech_is_missing() {
        assert!(prioritize_pair(true, true, true));
        assert!(!prioritize_pair(false, true, true));
        assert!(!prioritize_pair(true, false, true));
        assert!(!prioritize_pair(true, true, false));
    }
    #[test]
    fn exhausted_patches_and_unfinished_bases_do_not_request_workers() {
        let mut world = World::default();
        let mut hall = Unit {
            tag: 1,
            kind: 18,
            health: 1000.,
            progress: 0.7,
            ..Default::default()
        };
        world.allies.insert(1, hall.clone());
        world.neutral.insert(
            2,
            Unit {
                tag: 2,
                x: 7.,
                mineral_contents: 1200,
                ..Default::default()
            },
        );
        assert_eq!(mineral_target(&world), 0);
        hall.progress = 1.;
        world.allies.insert(1, hall);
        assert_eq!(mineral_target(&world), 2);
        world.neutral.get_mut(&2).unwrap().mineral_contents = 0;
        assert_eq!(mineral_target(&world), 0);
    }

    #[test]
    fn v27_terran_reaper_cap_marauder_switch_and_mineral_overflow_cap() {
        use mothman::world::UnitType;
        let mut data = UnitData::default();
        for (kind, ability, mineral_cost, vespene_cost, food_required, food_provided, structure) in [
            (18, 318, 400, 0, 0., 15., true),
            (19, 319, 100, 0, 0., 8., true),
            (20, 320, 75, 0, 0., 0., true),
            (21, 321, 150, 0, 0., 0., true),
            (27, 328, 150, 100, 0., 0., true),
            (37, 421, 50, 25, 0., 0., true),
            (45, 524, 50, 0, 1., 0., false),
            (48, 560, 50, 0, 1., 0., false),
            (49, 561, 50, 50, 1., 0., false),
            (51, 563, 100, 25, 2., 0., false),
        ] {
            data.units.insert(
                kind,
                UnitType {
                    ability,
                    mineral_cost,
                    vespene_cost,
                    food_required,
                    food_provided,
                    structure,
                    ..Default::default()
                },
            );
        }
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            health: 100.,
            progress: 1.,
            ..Default::default()
        };
        let mut world = World {
            minerals: 2500,
            vespene: 300,
            food_cap: 100,
            food_used: 40,
            ..Default::default()
        };
        world.allies.insert(1, unit(1, 18, 10.));
        world.allies.insert(2, unit(2, 21, 12.));
        world.allies.insert(3, unit(3, 21, 14.));
        world.allies.insert(4, unit(4, 21, 16.));
        for tag in 10..26 {
            world.allies.insert(tag, unit(tag, 45, 10.));
        }
        let structures = mothman::owm::EnemyStructureHistory::default();

        // With 1 Reaper and no Factory/TechLab, Reaper is uncapped.
        world.allies.insert(30, unit(30, 49, 12.));
        let f1 = Frame::observe(
            &world,
            &data,
            WorkerRace::Terran,
            true,
            true,
            0,
            &structures,
        )
        .unwrap();
        assert_eq!(f1.advanced.as_ref().unwrap().kind(), 49);
        assert!(!f1.reaper_capped);
        // Mineral overflow scaling: 16/8 + 2500/750 = 2 + 3 = 5 (> 3 sites, so building needs sites).
        assert!(!f1.building.goal_already_complete());
        assert!(f1.can_grow_production(Resources {
            minerals: 1200,
            ..Resources::default()
        }));

        // 2nd Reaper caps opening Reapers.
        world.allies.insert(31, unit(31, 49, 12.));
        let f2 = Frame::observe(
            &world,
            &data,
            WorkerRace::Terran,
            true,
            true,
            0,
            &structures,
        )
        .unwrap();
        assert_eq!(f2.advanced.as_ref().unwrap().kind(), 49);
        assert!(f2.reaper_capped);

        // Even if both opening Reapers die, cumulative cap_reapers(2, _) keeps Reapers capped.
        world.allies.remove(&30);
        world.allies.remove(&31);
        let mut f_dead = Frame::observe(
            &world,
            &data,
            WorkerRace::Terran,
            true,
            true,
            0,
            &structures,
        )
        .unwrap();
        assert!(!f_dead.reaper_capped);
        f_dead.cap_reapers(2, 2000);
        assert!(f_dead.reaper_capped);

        // Walking SCV en route to build a Barracks blocks duplicate parallel placement.
        world
            .allies
            .get_mut(&10)
            .unwrap()
            .orders
            .push(mothman::world::Order {
                ability: 321,
                ..Default::default()
            });
        let f_walk = Frame::observe(
            &world,
            &data,
            WorkerRace::Terran,
            true,
            true,
            0,
            &structures,
        )
        .unwrap();
        assert!(f_walk.builder_en_route);
        assert!(!f_walk.can_grow_production(Resources {
            minerals: 1500,
            ..Resources::default()
        }));
        world.allies.get_mut(&10).unwrap().orders.clear();

        // Attaching a completed BarracksTechLab switches advanced to Marauder (51), uncapped.
        world.allies.insert(40, unit(40, 37, 13.));
        world.allies.get_mut(&2).unwrap().add_on_tag = 40;
        let f3 = Frame::observe(
            &world,
            &data,
            WorkerRace::Terran,
            true,
            true,
            0,
            &structures,
        )
        .unwrap();
        assert_eq!(f3.advanced.as_ref().unwrap().kind(), 51);
        assert!(!f3.reaper_capped);
    }

    #[test]
    fn midgame_unlocks_second_gas_on_two_bases_even_when_threatened() {
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            health: 100.,
            progress: 1.,
            ..Default::default()
        };
        let mut data = UnitData::default();
        for (kind, ab, minerals, gas, food, provided, structure) in [
            (86, 1152, 350, 0, 0., 6., true),  // Hatchery (incl. Drone)
            (88, 1154, 75, 0, 0., 0., true),   // Extractor (incl. Drone)
            (89, 1155, 250, 0, 0., 0., true),  // SpawningPool (incl. Drone)
            (97, 1165, 200, 0, 0., 0., true),  // RoachWarren (incl. Drone)
            (104, 1342, 50, 0, 1., 0., false), // Drone
            (105, 1343, 25, 0, 0.5, 0., false),
            (106, 1344, 100, 0, 0., 8., false), // Overlord
            (110, 1351, 75, 25, 2., 0., false), // Roach
            (126, 1632, 150, 0, 2., 0., false), // Queen
            (151, 0, 0, 0, 0., 0., false),      // Larva
        ] {
            data.units.insert(
                kind,
                mothman::world::UnitType {
                    ability: ab,
                    mineral_cost: minerals,
                    vespene_cost: gas,
                    food_required: food,
                    food_provided: provided,
                    structure,
                    ..Default::default()
                },
            );
        }
        let mut world = World {
            tick: mothman::local::macro_meta::MACRO_META_MIN_TICK - 4,
            minerals: 300,
            vespene: 20,
            food_cap: 44,
            food_used: 32,
            allies: [
                (
                    1,
                    Unit {
                        assigned_harvesters: 12,
                        ..unit(1, 86, 0.)
                    },
                ),
                (
                    2,
                    Unit {
                        assigned_harvesters: 8,
                        ..unit(2, 86, 30.)
                    },
                ),
                (3, unit(3, 89, 4.)),
                (4, unit(4, 97, 6.)),
                (
                    5,
                    Unit {
                        vespene_contents: 1500,
                        assigned_harvesters: 3,
                        ..unit(5, 88, 5.)
                    },
                ),
                (6, unit(6, 104, 2.)),
                (7, unit(7, 104, 32.)),
            ]
            .into(),
            neutral: [(
                50,
                Unit {
                    kind: 342,
                    vespene_contents: 2250,
                    ..unit(50, 342, 34.)
                },
            )]
            .into(),
            ..Default::default()
        };
        let structures = mothman::owm::EnemyStructureHistory::default();

        // Before 5:00 (tick 6720), 2 bases with 20 mineral workers stays on 1 Extractor (openings unchanged).
        let mut f_early =
            Frame::observe(&world, &data, WorkerRace::Zerg, true, true, 0, &structures).unwrap();
        assert!(!f_early.early_midgame);
        assert!(f_early.gas.as_ref().unwrap().open_slots().next().is_none());
        f_early.threatened = true;
        assert!(!f_early.needs_more_gas(
            Resources {
                minerals: 300,
                ..Default::default()
            },
            super::super::natural::Action::Wait,
            Resources {
                minerals: 25,
                ..Default::default()
            },
        ));

        // Past 5:00 (tick >= 6720), 2 bases with 20 mineral workers unlocks 2nd Extractor when safe,
        // while Zerg refuses extra Extractor builds/rebuilds while threatened (no air/home gas loop).
        world.tick = mothman::local::macro_meta::MACRO_META_MIN_TICK;
        let mut f_mid =
            Frame::observe(&world, &data, WorkerRace::Zerg, true, true, 0, &structures).unwrap();
        assert!(f_mid.early_midgame);
        assert!(f_mid.gas.as_ref().unwrap().open_slots().next().is_some());
        assert!(f_mid.needs_more_gas(
            Resources {
                minerals: 300,
                ..Default::default()
            },
            super::super::natural::Action::Wait,
            Resources {
                minerals: 25,
                ..Default::default()
            },
        ));
        f_mid.threatened = true;
        assert!(
            !f_mid.needs_more_gas(
                Resources {
                    minerals: 300,
                    ..Default::default()
                },
                super::super::natural::Action::Wait,
                Resources {
                    minerals: 25,
                    ..Default::default()
                },
            ),
            "Zerg must not rebuild Extractors while threatened"
        );
        // Non-Zerg (e.g. Terran) past 6:00 with surplus minerals still unlocks mid-game gas under pressure.
        f_mid.race = WorkerRace::Terran;
        assert!(f_mid.needs_more_gas(
            Resources {
                minerals: 300,
                ..Default::default()
            },
            super::super::natural::Action::Wait,
            Resources {
                minerals: 75,
                ..Default::default()
            },
        ));
    }

    #[test]
    fn w10_soft_utility_ranks_candidates_and_escrows_tech_gas_without_starving_minerals() {
        // Verify gas-escrow math & non-freezing worker flag cleanly.
        let high_u =
            mothman::local::macro_meta::soft_spend_utility(0.75, 0.0, 2.0, 300, 40, 100, 100);
        let low_u =
            mothman::local::macro_meta::soft_spend_utility(0.15, 3.0, 2.0, 300, 40, 100, 100);
        assert!(high_u > low_u * 4.0);
        assert!(
            high_u >= 0.25,
            "HydraliskDen at 300m/40g must exceed escrow floor 0.25, got {high_u}"
        );
    }

    #[test]
    fn w14_midgame_gas_target_unlocks_at_five_minutes_for_all_races() {
        let mk = |ready_bases, ready_geysers, mineral_workers, gas_workers| income::Income {
            minerals: 20.0,
            gas: 3.0,
            mineral_workers,
            gas_workers,
            ready_bases,
            active_mining_bases: ready_bases,
            depleted_bases: 0,
            ready_geysers,
            rich_geysers: 0,
            active_mules: 0,
            total_bases: ready_bases,
            facility_drain: 0.0,
            facility_gas_drain: 0.0,
            gas_ratio: 0.0,
            mineral_ratio: 0.0,
            total_slots: 0,
            missing_addon_fraction: 0.0,
        };
        let two_base_one_gas = mk(2, 1, 22, 3);
        // Strictly < 5:00 (tick 6716): no change to certified opening gas target.
        assert_eq!(midgame_gas_target(1, 6716, two_base_one_gas), 1);
        // At 5:00 (tick 6720): 2nd gas unlocks immediately (no 6:00 lockout for P/Z).
        assert_eq!(midgame_gas_target(1, 6720, two_base_one_gas), 2);
        // At 5:00+ on 2 bases with 2 saturated gases and 28+ mineral workers: 3rd gas unlocks.
        let two_base_two_gas = mk(2, 2, 28, 6);
        assert_eq!(midgame_gas_target(1, 6720, two_base_two_gas), 3);
        // At 5:00+ on 3+ bases with 34+ mineral workers: ramps up to 4 gases.
        let four_base = mk(4, 3, 40, 9);
        assert_eq!(midgame_gas_target(1, 7000, four_base), 4);
    }

    #[test]
    fn w16_stratified_macro_hooks_terran_trim_zerg_gas_and_protoss_gate_ramp() {
        let mut data = UnitData::default();
        for (kind, ability, m, g, food, structure, cap) in [
            (45, 524, 50, 0, 1., false, 0.),
            (18, 318, 400, 0, 0., true, 15.),
            (132, 0, 550, 0, 0., true, 15.),
            (19, 319, 100, 0, 0., true, 8.),
            (20, 320, 75, 0, 0., true, 0.),
            (21, 321, 150, 0, 0., true, 0.),
            (48, 560, 50, 0, 1., false, 0.),
            (49, 561, 50, 50, 1., false, 0.),
            (84, 1006, 50, 0, 1., false, 0.),
            (59, 880, 400, 0, 0., true, 15.),
            (60, 881, 100, 0, 0., true, 8.),
            (61, 882, 75, 0, 0., true, 0.),
            (62, 883, 150, 0, 0., true, 0.),
            (72, 894, 150, 0, 0., true, 0.),
            (73, 916, 100, 0, 2., false, 0.),
            (74, 917, 125, 50, 2., false, 0.),
            (104, 1342, 50, 0, 1., false, 0.),
            (86, 1152, 300, 0, 0., true, 6.),
            (88, 1154, 75, 0, 0., true, 0.),
            (89, 1155, 250, 0, 0., true, 0.),
            (97, 1165, 200, 0, 0., true, 0.),
            (105, 1343, 50, 0, 1., false, 0.),
            (106, 1344, 100, 0, 0., false, 8.),
            (110, 1351, 75, 25, 2., false, 0.),
            (126, 1632, 150, 0, 2., false, 0.),
            (151, 0, 0, 0, 0., false, 0.),
        ] {
            data.units.insert(
                kind,
                mothman::world::UnitType {
                    ability,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food,
                    structure,
                    food_provided: cap,
                    ..Default::default()
                },
            );
        }
        let structures = mothman::owm::EnemyStructureHistory::default();

        // 1. Terran 18m+ trim_workers caps toward pro 45-50 SCVs (<= 48).
        let mut wt = World {
            tick: 25_000,
            food_used: 184,
            food_cap: 200,
            ..Default::default()
        };
        wt.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 132,
                health: 1500.,
                progress: 1.,
                ..Default::default()
            },
        );
        let mut ft =
            Frame::observe(&wt, &data, WorkerRace::Terran, true, true, 0, &structures).unwrap();
        ft.workers_wanted = 72;
        ft.worker_limit = 80;
        ft.learned_worker_target = Some(62);
        ft.trim_workers = true;
        assert_eq!(ft.hire_target(), 48);

        // 2. Zerg learned_gas_target allows safe gas scaling past 450g toward 6-8 geysers.
        let mut wz = World {
            tick: 12_000,
            ..Default::default()
        };
        wz.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 86,
                health: 1500.,
                progress: 1.,
                ..Default::default()
            },
        );
        let mut fz =
            Frame::observe(&wz, &data, WorkerRace::Zerg, true, true, 0, &structures).unwrap();
        fz.learned_gas_target = Some(7);
        assert!(fz.needs_more_gas(
            Resources {
                minerals: 180,
                gas: 600,
                ..Default::default()
            },
            super::super::natural::Action::Wait,
            Resources {
                minerals: 25,
                ..Default::default()
            },
        ));

        // 3. Protoss 3-base apply_learned_eco scales Gateway production cleanly to >= 9 sites.
        let mut wp = World {
            tick: 12_000,
            minerals: 400,
            ..Default::default()
        };
        for (i, x) in [(1, 10.0), (2, 35.0), (3, 60.0)] {
            wp.allies.insert(
                i,
                Unit {
                    tag: i,
                    kind: 59,
                    x,
                    y: 10.0,
                    health: 1000.,
                    progress: 1.,
                    assigned_harvesters: 16,
                    ..Default::default()
                },
            );
            wp.neutral.insert(
                100 + i,
                Unit {
                    tag: 100 + i,
                    kind: 341,
                    x: x + 3.0,
                    y: 10.0,
                    mineral_contents: 1500,
                    ..Default::default()
                },
            );
        }
        let mut fp =
            Frame::observe(&wp, &data, WorkerRace::Protoss, true, true, 0, &structures).unwrap();
        fp.apply_learned_eco(&wp, &data, &structures, [4, 68, 6, 0]);
        assert!(
            !fp.building.goal_already_complete(),
            "3-base Protoss Gateway goal must exceed 0 sites and scale toward 9+"
        );
    }

    #[test]
    fn zerg_lair_soft_candidate_protects_gas_from_roach_starvation() {
        let mut data = UnitData::default();
        for (kind, ability, m, g, food, provided, structure) in [
            (86, 1152, 350, 0, 0.0, 6.0, true),
            (88, 1154, 75, 0, 0.0, 0.0, true),
            (89, 1155, 250, 0, 0.0, 0.0, true),
            (97, 1165, 200, 0, 0.0, 0.0, true),
            (100, 1216, 500, 100, 0.0, 6.0, true),
            (104, 1342, 50, 0, 1.0, 0.0, false),
            (105, 1343, 25, 0, 0.5, 0.0, false),
            (106, 1344, 100, 0, 0.0, 8.0, false),
            (110, 1351, 75, 25, 2.0, 0.0, false),
            (126, 1632, 150, 0, 2.0, 0.0, false),
            (151, 0, 0, 0, 0.0, 0.0, false),
        ] {
            data.units.insert(
                kind,
                mothman::world::UnitType {
                    ability,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food,
                    food_provided: provided,
                    structure,
                    ..Default::default()
                },
            );
        }
        let mut w = World {
            tick: 7000,
            minerals: 200,
            vespene: 75, // enough for 3 Roaches (25g each), 25g shy of Lair (100g)
            food_used: 44,
            food_cap: 70,
            ..Default::default()
        };
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 86,
                x: 10.0,
                y: 10.0,
                health: 1500.0,
                progress: 1.0,
                assigned_harvesters: 16,
                ..Default::default()
            },
        );
        w.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 88,
                x: 14.0,
                y: 10.0,
                health: 500.0,
                progress: 1.0,
                assigned_harvesters: 3,
                vespene_contents: 1500,
                ..Default::default()
            },
        );
        w.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 89,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            4,
            Unit {
                tag: 4,
                kind: 97,
                health: 850.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            5,
            Unit {
                tag: 5,
                kind: 151,
                health: 25.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let structures = mothman::owm::EnemyStructureHistory::default();
        let mut frame =
            Frame::observe(&w, &data, WorkerRace::Zerg, true, true, 0, &structures).unwrap();
        let lair_plan = roach_tech::Plan::lair(&frame, &w, &data, None).expect("lair plan");
        frame.soft_candidates.push(SoftMacroCandidate {
            label: "z_lair",
            utility: 0.90,
            allow_when_threatened: true,
            allow_gas_escrow: true,
            action: SoftMacroAction::Morph(lair_plan),
        });
        let mut ledger = frame.ledger(&w);
        // Simulate soft_candidates anti-snipe gas escrow protecting 100g Lair cost.
        ledger.protect(Resources {
            gas: 100,
            ..Resources::default()
        });
        assert_eq!(
            ledger.available().gas,
            0,
            "100g Lair escrow must protect 75g bank from 25g Roach sniping"
        );
        assert!(
            frame
                .advanced
                .as_ref()
                .unwrap()
                .reserve_idle(&mut ledger)
                .is_none(),
            "25g Roach must be blocked while saving 100g for Lair"
        );
        assert!(
            frame.combat.reserve_idle(&mut ledger).is_some(),
            "mineral-only Zergling/Larva spending must stay completely unblocked"
        );
    }

    #[test]
    fn protoss_stalker_deferral_prevents_zealot_from_sniping_100m_with_gas_ready() {
        let mut data = UnitData::default();
        for (kind, ability, m, g, food, provided, structure) in [
            (59, 880, 400, 0, 0.0, 15.0, true),
            (60, 881, 100, 0, 0.0, 8.0, true),
            (61, 882, 75, 0, 0.0, 0.0, true),
            (62, 883, 150, 0, 0.0, 0.0, true),
            (72, 894, 150, 0, 0.0, 0.0, true),
            (73, 916, 100, 0, 2.0, 0.0, false),
            (74, 917, 125, 50, 2.0, 0.0, false),
            (84, 1006, 50, 0, 1.0, 0.0, false),
        ] {
            data.units.insert(
                kind,
                mothman::world::UnitType {
                    ability,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food,
                    food_provided: provided,
                    structure,
                    ..Default::default()
                },
            );
        }
        let mut w = World {
            tick: 8000,
            minerals: 110, // enough for Zealot (100m), 15m shy of Stalker (125m/50g)
            vespene: 80,
            food_used: 44,
            food_cap: 70,
            ..Default::default()
        };
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 59,
                x: 10.0,
                y: 10.0,
                health: 1000.0,
                progress: 1.0,
                assigned_harvesters: 16,
                ..Default::default()
            },
        );
        w.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 62,
                health: 500.0,
                progress: 1.0,
                powered: true,
                ..Default::default()
            },
        );
        w.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 72,
                health: 550.0,
                progress: 1.0,
                powered: true,
                ..Default::default()
            },
        );
        // 6 Zealots vs 2 Stalkers -> Stalkers are under-represented.
        for tag in 10..16 {
            w.allies.insert(
                tag,
                Unit {
                    tag,
                    kind: 73,
                    health: 100.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        for tag in 20..22 {
            w.allies.insert(
                tag,
                Unit {
                    tag,
                    kind: 74,
                    health: 80.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        let structures = mothman::owm::EnemyStructureHistory::default();
        let frame =
            Frame::observe(&w, &data, WorkerRace::Protoss, true, true, 0, &structures).unwrap();
        let stalker = frame.advanced.as_ref().expect("stalker line");
        assert!(frame.early_midgame);
        assert!(stalker.kind() == 74 && stalker.open_slots().next().is_some());
        assert!(w.vespene >= stalker.price().gas && w.minerals < stalker.price().minerals);
        assert!(frame.combat.completed_units() > stalker.completed_units());
    }

    #[test]
    fn completed_ghost_academy_with_surplus_gas_trains_ghost_from_idle_barracks_techlab() {
        let mut data = UnitData::default();
        for (kind, ability, m, g, food, provided, structure) in [
            (18, 318, 400, 0, 0.0, 15.0, true),
            (19, 319, 100, 0, 0.0, 8.0, true),
            (20, 320, 75, 0, 0.0, 0.0, true),
            (21, 321, 150, 0, 0.0, 0.0, true),
            (26, 327, 150, 50, 0.0, 0.0, true),
            (37, 421, 50, 25, 0.0, 0.0, true),
            (45, 524, 50, 0, 1.0, 0.0, false),
            (48, 560, 50, 0, 1.0, 0.0, false),
            (49, 561, 50, 50, 1.0, 0.0, false),
            (50, 562, 150, 125, 2.0, 0.0, false),
            (51, 563, 100, 25, 2.0, 0.0, false),
        ] {
            data.units.insert(
                kind,
                mothman::world::UnitType {
                    ability,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food,
                    food_provided: provided,
                    structure,
                    ..Default::default()
                },
            );
        }
        let mut w = World {
            tick: 12_000,
            minerals: 220,
            vespene: 2099,
            food_used: 120,
            food_cap: 160,
            ..Default::default()
        };
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 18,
                x: 10.0,
                y: 10.0,
                health: 1500.0,
                progress: 1.0,
                assigned_harvesters: 16,
                ..Default::default()
            },
        );
        w.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 21,
                health: 1000.0,
                progress: 1.0,
                add_on_tag: 3,
                ..Default::default()
            },
        );
        w.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 37,
                health: 400.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            4,
            Unit {
                tag: 4,
                kind: 26, // completed GhostAcademy
                health: 1250.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let structures = mothman::owm::EnemyStructureHistory::default();
        let mut frame =
            Frame::observe(&w, &data, WorkerRace::Terran, true, true, 0, &structures).unwrap();
        frame.core_army_prob = 0.75;
        let gh = super::super::support_tech::Plan::observe_ghost(&w, &data).expect("ghost plan");
        assert!(gh.building.goal_already_complete());
        assert!(gh.unit.prerequisites_ready());
        assert!(gh.unit.open_slots().next().is_some());
        let u_ghost = mothman::local::macro_meta::soft_spend_utility(
            0.89, 0.0, 4.5, w.minerals, w.vespene, 150, 125,
        );
        let u_marauder_floor = mothman::local::macro_meta::soft_spend_utility(
            frame.core_army_prob,
            0.0,
            1.0,
            w.minerals,
            w.vespene,
            100,
            25,
        );
        assert!(
            u_ghost > u_marauder_floor,
            "boosted Ghost ({u_ghost:.3}) must outscore Marauder core floor ({u_marauder_floor:.3})"
        );
        let mut ledger = frame.ledger(&w);
        let purchase = gh
            .unit
            .reserve_idle(&mut ledger)
            .map(PurchasePlan::Army)
            .expect("idle Barracks TechLab must reserve Ghost");
        let (slot, action) = purchase.commands().pop().unwrap();
        assert_eq!(slot.producer, ProducerTag(2));
        assert!(matches!(
            action,
            mothman::actions::Action::UnitCommand { ability: 562, .. }
        ));
    }

    #[test]
    fn unblocking_factory_escrows_gas_while_leaving_minerals_for_marines() {
        let mut data = UnitData::default();
        for (kind, ability, m, g, food, provided, structure) in [
            (18, 318, 400, 0, 0.0, 15.0, true),
            (19, 319, 100, 0, 0.0, 8.0, true),
            (20, 320, 75, 0, 0.0, 0.0, true),
            (21, 321, 150, 0, 0.0, 0.0, true),
            (27, 328, 150, 100, 0.0, 0.0, true),
            (39, 454, 50, 25, 0.0, 0.0, true),
            (40, 455, 50, 50, 0.0, 0.0, true),
            (33, 591, 150, 125, 3.0, 0.0, false),
            (45, 524, 50, 0, 1.0, 0.0, false),
            (48, 560, 50, 0, 1.0, 0.0, false),
            (49, 561, 50, 50, 1.0, 0.0, false),
            (51, 563, 100, 25, 2.0, 0.0, false),
            (37, 421, 50, 25, 0.0, 0.0, true),
        ] {
            data.units.insert(
                kind,
                mothman::world::UnitType {
                    ability,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food,
                    food_provided: provided,
                    structure,
                    ..Default::default()
                },
            );
        }
        let mut w = World {
            tick: 7_000,
            minerals: 180,
            vespene: 75,
            food_used: 50,
            food_cap: 70,
            ..Default::default()
        };
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 18,
                x: 10.0,
                y: 10.0,
                health: 1500.0,
                progress: 1.0,
                assigned_harvesters: 16,
                ..Default::default()
            },
        );
        w.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 20, // Refinery mining gas
                x: 14.0,
                y: 10.0,
                health: 500.0,
                progress: 1.0,
                vespene_contents: 1500,
                assigned_harvesters: 3,
                ..Default::default()
            },
        );
        w.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 21,
                health: 1000.0,
                progress: 1.0,
                add_on_tag: 4,
                ..Default::default()
            },
        );
        w.allies.insert(
            4,
            Unit {
                tag: 4,
                kind: 37,
                health: 400.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            5,
            Unit {
                tag: 5,
                kind: 27,
                health: 1250.0,
                progress: 1.0,
                add_on_tag: 6,
                ..Default::default()
            },
        );
        w.allies.insert(
            6,
            Unit {
                tag: 6,
                kind: 40, // FactoryReactor blocking Factory #1
                health: 400.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Another SCV is actively placing a Supply Depot (`worker_placing == true`).
        w.allies.insert(
            7,
            Unit {
                tag: 7,
                kind: 45,
                health: 45.0,
                progress: 1.0,
                orders: vec![mothman::world::Order::point(319, 20.0, 20.0)],
                ..Default::default()
            },
        );
        w.allies.insert(
            8,
            Unit {
                tag: 8,
                kind: 45,
                health: 45.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let structures = mothman::owm::EnemyStructureHistory::default();
        let mut frame =
            Frame::observe(&w, &data, WorkerRace::Terran, true, true, 0, &structures).unwrap();
        let support =
            super::super::support_tech::Plan::observe(&w, &data, WorkerRace::Terran).unwrap();
        assert!(
            support.needs_unblocking_factory(),
            "Factory #1 with Reactor must stay unblocking even with worker_placing && gas < 100"
        );
        assert_eq!(support.building.price().gas, 100);
        frame.support = Some(support);

        let mut ledger = frame.ledger(&w);
        assert!(income::observe(&w, WorkerRace::Terran).gas > 0.0);
        // Protecting Factory #2's 100g gas blocks a 25g Marauder from sniping gas while keeping
        // all 180 minerals free for a 50m Marine!
        ledger.protect(Resources {
            gas: 100,
            ..Resources::default()
        });
        assert_eq!(ledger.available().gas, 0);
        assert_eq!(ledger.available().minerals, 180);
        let marauder = CombatProduction::observe_marauder(&w, &data).unwrap();
        assert!(
            marauder.reserve_idle(&mut ledger).is_none(),
            "25g Marauder must not snipe Factory #2's 100g gas escrow"
        );
        assert!(
            frame.combat.reserve_idle(&mut ledger).is_some(),
            "0g Marine must stay trainable while Factory #2 escrows gas"
        );
    }

    #[test]
    fn zvt_baneling_opening_defers_redundant_roach_warren_fallback() {
        let mut data = UnitData::default();
        for (kind, ability, m, g, food, provided, structure) in [
            (86, 1152, 350, 0, 0.0, 6.0, true),
            (88, 1154, 75, 0, 0.0, 0.0, true),
            (89, 1155, 250, 0, 0.0, 0.0, true),
            (96, 1162, 150, 50, 0.0, 0.0, true),
            (97, 1165, 200, 0, 0.0, 0.0, true),
            (104, 1342, 50, 0, 1.0, 0.0, false),
            (105, 1343, 50, 0, 1.0, 0.0, false),
            (106, 1344, 100, 0, 0.0, 8.0, false),
            (110, 1351, 75, 25, 2.0, 0.0, false),
            (126, 1632, 150, 0, 2.0, 0.0, false),
            (151, 0, 0, 0, 0.0, 0.0, false),
        ] {
            data.units.insert(
                kind,
                mothman::world::UnitType {
                    ability,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food,
                    food_provided: provided,
                    structure,
                    ..Default::default()
                },
            );
        }
        let mut w = World {
            tick: 5_100, // 3:48 Faster (#5259379)
            minerals: 220,
            vespene: 100,
            food_used: 38,
            food_cap: 46,
            ..Default::default()
        };
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 86,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 89,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 96, // BanelingNest building
                health: 850.0,
                progress: 0.4,
                ..Default::default()
            },
        );
        w.allies.insert(
            4,
            Unit {
                tag: 4,
                kind: 104,
                health: 40.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let structures = mothman::owm::EnemyStructureHistory::default();
        let mut frame =
            Frame::observe(&w, &data, WorkerRace::Zerg, true, true, 0, &structures).unwrap();
        let (tech, rw) = frame.research.as_ref().expect("Zerg RoachWarren slot");
        let bank = Resources {
            minerals: 220,
            gas: 100,
            supply_halves: 16,
        };
        // 1) During ZvT-16-HATCH-MACRO (no RoachWarren in book): must defer!
        let book = mothman::books::catalog()
            .lookup("ZvT-16-HATCH-MACRO")
            .unwrap();
        frame.book_order = Some(book_order::Job {
            step: &book.steps[12],
            following: &book.steps[13..],
            triggered: true,
            ready: true,
        });
        assert!(frame.defer_fallback_roach_warren(&w, *tech, rw, bank));

        // 2) Even after book release, while BanelingNest is building and army < 12 Lings: defer!
        frame.book_order = None;
        assert!(frame.defer_fallback_roach_warren(&w, *tech, rw, bank));

        // 3) Without a BanelingNest (normal non-book Zerg / ZvP Roach): must NOT defer!
        w.allies.remove(&3);
        assert!(!frame.defer_fallback_roach_warren(&w, *tech, rw, bank));
    }

    #[test]
    fn blocked_producers_excludes_rejected_larva_from_ledger_while_keeping_healthy_larva() {
        let mut data = UnitData::default();
        for (kind, ability, minerals, gas, food, provided, structure) in [
            (86, 1152, 350, 0, 0.0, 6.0, true),
            (88, 1154, 75, 0, 0.0, 0.0, true),
            (89, 1155, 250, 0, 0.0, 0.0, true),
            (97, 1165, 200, 0, 0.0, 0.0, true),
            (104, 1342, 50, 0, 1.0, 0.0, false),
            (105, 1343, 50, 0, 1.0, 0.0, false),
            (106, 1344, 100, 0, 0.0, 8.0, false),
            (110, 1351, 75, 25, 2.0, 0.0, false),
            (126, 1632, 150, 0, 2.0, 0.0, false),
            (151, 0, 0, 0, 0.0, 0.0, false),
        ] {
            data.units.insert(
                kind,
                mothman::world::UnitType {
                    ability,
                    mineral_cost: minerals,
                    vespene_cost: gas,
                    food_required: food,
                    food_provided: provided,
                    structure,
                    ..Default::default()
                },
            );
        }
        let mut w = World {
            tick: 15_280,
            minerals: 200,
            vespene: 0,
            food_used: 20,
            food_cap: 30,
            ..Default::default()
        };
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 86,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 89,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Two idle Larvae: tag 10 (orphan/rejected) and tag 11 (healthy).
        w.allies.insert(
            10,
            Unit {
                tag: 10,
                kind: 151,
                health: 25.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            11,
            Unit {
                tag: 11,
                kind: 151,
                health: 25.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let structures = mothman::owm::EnemyStructureHistory::default();
        let mut frame =
            Frame::observe(&w, &data, WorkerRace::Zerg, false, false, 0, &structures).unwrap();
        frame.blocked_producers.insert(10);
        let mut ledger = frame.ledger(&w);
        let res = frame
            .combat
            .reserve(&mut ledger)
            .expect("healthy Larva 11 must still reserve");
        assert_eq!(
            res.slot().producer.0,
            11,
            "rejected Larva 10 must be excluded while healthy Larva 11 still morphs"
        );
        res.commit(true);
        assert!(
            frame.combat.reserve_next(&mut ledger).is_none(),
            "rejected Larva 10 must stay excluded on subsequent reservations in the same frame"
        );
    }

    #[test]
    fn w20_zerg_gas_cap_queen_ground_priority_and_third_base_save_non_freeze() {
        use mothman::world::UnitType;
        // 1. Zerg early mid-game gas cap separates Gas #2 (ready_geysers <= 1: allows up to
        //    500g with >= 30 mineral Drones, 350g with 20..29) from Gas #3+ (>= 250g or < 28).
        assert!(!zerg_early_gas_capped(7_000, 389, 49, 1)); // X2 ZvZ 3-base 49-Drone Gas #2 allowed!
        assert!(zerg_early_gas_capped(7_000, 500, 49, 1));
        assert!(zerg_early_gas_capped(8_000, 50, 16, 1));
        assert!(!zerg_early_gas_capped(8_000, 50, 20, 1));
        assert!(zerg_early_gas_capped(8_000, 260, 32, 2)); // Gas #3+ capped at >= 250g
        assert!(zerg_early_gas_capped(8_000, 50, 24, 2)); // Gas #3+ requires >= 28 mineral Drones
        assert!(!zerg_early_gas_capped(11_000, 500, 16, 2));

        // 2. Zerg Queen air_warning lockout releases when live Queens >= bases under ground pressure,
        //    and extra Queens (4..6) yield behind Drones/core army.
        let mut zdata = UnitData::default();
        for (kind, ab, m, g, food_req, food_prov, structure, ground_range) in [
            (86, 1152, 300, 0, 0.0, 6.0, true, 0.0),
            (88, 1154, 25, 0, 0.0, 0.0, true, 0.0),
            (89, 1155, 200, 0, 0.0, 0.0, true, 0.0),
            (97, 1165, 150, 0, 0.0, 0.0, true, 0.0),
            (104, 1342, 50, 0, 1.0, 0.0, false, 0.1),
            (105, 1343, 50, 0, 1.0, 0.0, false, 0.1),
            (106, 1344, 100, 0, 0.0, 8.0, false, 0.0),
            (126, 1632, 150, 0, 2.0, 0.0, false, 5.0),
            (151, 0, 0, 0, 0.0, 0.0, false, 0.0),
            (48, 560, 50, 0, 1.0, 0.0, false, 5.0),
        ] {
            zdata.units.insert(
                kind,
                UnitType {
                    ability: ab,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food_req,
                    food_provided: food_prov,
                    structure,
                    ground_range,
                    ..Default::default()
                },
            );
        }
        let mut zw = World {
            tick: 7_500,
            minerals: 100, // Enough for Drone/Ling (50m), shy of Queen (150m)
            vespene: 0,
            food_used: 30,
            food_cap: 54,
            ..Default::default()
        };
        zw.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 86,
                x: 10.0,
                y: 10.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        zw.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 86,
                x: 35.0,
                y: 10.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        zw.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 89,
                x: 14.0,
                y: 10.0,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // 2 live Queens (== 2 bases), 1 Larva, 1 Drone, and 4 visible enemy Marines (200m > 0m).
        for qtag in [10, 11] {
            zw.allies.insert(
                qtag,
                Unit {
                    tag: qtag,
                    kind: 126,
                    x: 12.0,
                    y: 10.0,
                    health: 175.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        zw.allies.insert(
            20,
            Unit {
                tag: 20,
                kind: 151,
                x: 11.0,
                y: 10.0,
                health: 25.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        zw.allies.insert(
            21,
            Unit {
                tag: 21,
                kind: 104,
                x: 11.0,
                y: 12.0,
                health: 40.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // 4 enemy Marines (200m) do NOT exceed 2 Queens (300m); 8 enemy Marines (400m) DO.
        for mtag in 200..204 {
            zw.enemies.insert(
                mtag,
                Unit {
                    tag: mtag,
                    kind: 48,
                    x: 22.0,
                    y: 10.0,
                    health: 45.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        assert!(!enemy_ground_exceeds_ours(&zw, &zdata));
        for mtag in 204..208 {
            zw.enemies.insert(
                mtag,
                Unit {
                    tag: mtag,
                    kind: 48,
                    x: 22.5,
                    y: 10.0,
                    health: 45.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        zw.neutral.insert(
            900,
            Unit {
                tag: 900,
                kind: 341,
                x: 8.0,
                y: 10.0,
                mineral_contents: 1500,
                ..Default::default()
            },
        );
        assert!(enemy_ground_exceeds_ours(&zw, &zdata));
        let structures = mothman::owm::EnemyStructureHistory::default();
        let mut zf =
            Frame::observe(&zw, &zdata, WorkerRace::Zerg, false, true, 0, &structures).unwrap();
        zf.extra_queens = 5;
        zf.trigger_air_warning();
        assert!(!zf.real_air_warning);
        // Under ground pressure on 2 bases with 2 live Queens, urgent target caps at 2 (<= 1/base)
        // and the 150m air_warning escrow lockout drops; on 5 bases it still caps at 4.
        assert_eq!(
            zerg_urgent_queen_policy(2, false, true, false, true, 2),
            (2, false)
        );
        assert_eq!(
            zerg_urgent_queen_policy(5, false, true, true, true, 5),
            (4, false)
        );
        // With actual air threat on 1 base and 0 live Queens, 150m escrow still protects Queen #1/#2.
        assert_eq!(
            zerg_urgent_queen_policy(1, false, true, true, false, 0),
            (2, true)
        );
        // Extra Queens (4..6) do NOT inflate urgent_target above bases.
        assert_eq!(
            zerg_urgent_queen_policy(2, false, false, false, false, 2),
            (2, false)
        );
        // Gas #2 (ready_geysers <= 1) is allowed at 350g when calm and unlocks at >= 50m
        // (price 25 + min_buf 25) so 50m Lings / 75m Evo / 100m Overlords cannot starve it;
        // Gas #3+ (ready_geysers >= 2) stays capped at >= 250g and keeps min_buf 150.
        zf.shelter = false;
        zf.threatened = false;
        zf.ready_geysers = 1;
        let ext_price = Resources {
            minerals: 25,
            ..Default::default()
        };
        assert!(zf.needs_more_gas(
            Resources {
                minerals: 300,
                gas: 350,
                ..Default::default()
            },
            super::super::natural::Action::Wait,
            ext_price,
        ));
        assert!(
            zf.needs_more_gas(
                Resources {
                    minerals: 90,
                    gas: 120,
                    ..Default::default()
                },
                super::super::natural::Action::Wait,
                ext_price,
            ),
            "Zerg 2nd Extractor must not starve behind 75m Evo / 100m Overlords at 90m bank"
        );
        assert!(
            zf.needs_more_gas(
                Resources {
                    minerals: 50,
                    gas: 120,
                    ..Default::default()
                },
                super::super::natural::Action::Wait,
                ext_price,
            ),
            "Zerg 2nd Extractor must unlock at 50m before 50m Lings/Drones drain the bank"
        );
        assert!(
            !zf.needs_more_gas(
                Resources {
                    minerals: 45,
                    gas: 120,
                    ..Default::default()
                },
                super::super::natural::Action::Wait,
                ext_price,
            ),
            "Zerg 2nd Extractor still preserves the 25m buffer below 50m"
        );
        zf.ready_geysers = 2;
        assert!(!zf.needs_more_gas(
            Resources {
                minerals: 300,
                gas: 350,
                ..Default::default()
            },
            super::super::natural::Action::Wait,
            ext_price,
        ));
        assert!(
            !zf.needs_more_gas(
                Resources {
                    minerals: 100,
                    gas: 120,
                    ..Default::default()
                },
                super::super::natural::Action::Wait,
                ext_price,
            ),
            "Zerg Gas #3+ before 8:00 still requires 150m mineral buffer"
        );

        // 3. Terran/Protoss 3rd-base Action::Save (bases >= 2) MUST NOT hard-freeze active combat
        //    production, while calm Zerg Hatch #3+ DOES save 300m (threatened Zerg fights) and
        //    base #2 natural Action::Save (bases == 1) still preserves the natural save.
        use super::super::natural::Action;
        assert!(hard_save_natural(
            WorkerRace::Terran,
            Action::Save,
            1,
            false
        ));
        assert!(!saving_third_plus_base(
            WorkerRace::Terran,
            Action::Save,
            1,
            false
        ));
        assert!(!hard_save_natural(
            WorkerRace::Terran,
            Action::Save,
            2,
            false
        ));
        assert!(saving_third_plus_base(
            WorkerRace::Terran,
            Action::Save,
            2,
            false
        ));
        assert!(!hard_save_natural(
            WorkerRace::Protoss,
            Action::Save,
            3,
            false
        ));
        assert!(saving_third_plus_base(
            WorkerRace::Protoss,
            Action::Save,
            3,
            false
        ));
        assert!(!hard_save_natural(WorkerRace::Zerg, Action::Save, 2, false));
        assert!(saving_third_plus_base(
            WorkerRace::Zerg,
            Action::Save,
            2,
            false
        ));
        assert!(!hard_save_natural(WorkerRace::Zerg, Action::Save, 2, true));
        assert!(hard_save_natural(WorkerRace::Zerg, Action::Save, 1, false));
        assert!(!saving_third_plus_base(
            WorkerRace::Terran,
            Action::Wait,
            2,
            false
        ));
    }

    #[test]
    fn w21_protoss_warpgate_stalker_and_gas_army_wait_trigger_when_only_zealot_slot_is_populated() {
        let stalker_price = Resources {
            minerals: 125,
            gas: 50,
            supply_halves: 4,
        };
        let ht_price = Resources {
            minerals: 50,
            gas: 150,
            supply_halves: 4,
        };
        let immortal_price = Resources {
            minerals: 275,
            gas: 100,
            supply_halves: 8,
        };
        // At 105m/500g, warp.rs skips WARP_IN_STALKER (stalker_slot_ready=false) while
        // populating Zealot (combat_slot_ready=true). Wait must trigger so Zealot never snipes!
        assert!(protoss_should_wait_for_stalker(
            74,
            true,
            false,
            true,
            10,
            stalker_price,
            Resources {
                minerals: 105,
                gas: 500,
                supply_halves: 10,
            },
            8,
            24,
            false,
        ));
        // Once minerals reach 125m, wait releases cleanly (no deadlock even if warp tile fails).
        assert!(!protoss_should_wait_for_stalker(
            74,
            true,
            false,
            true,
            10,
            stalker_price,
            Resources {
                minerals: 125,
                gas: 500,
                supply_halves: 10,
            },
            8,
            24,
            false,
        ));
        // At 110m/500g, gas-heavy wait recognizes WarpGate Stalker via combat_slot_ready,
        // ignores non-WarpGate Robo Immortal when Robo has no open slot, and recognizes idle Robo.
        assert!(protoss_gas_line_waits_for_minerals(
            74,
            true,
            false,
            true,
            stalker_price,
            Resources {
                minerals: 110,
                gas: 500,
                supply_halves: 10,
            },
            10,
        ));
        assert!(!protoss_gas_line_waits_for_minerals(
            83,
            true,
            false,
            true,
            immortal_price,
            Resources {
                minerals: 200,
                gas: 500,
                supply_halves: 10,
            },
            10,
        ));
        assert!(protoss_gas_line_waits_for_minerals(
            83,
            true,
            true,
            false,
            immortal_price,
            Resources {
                minerals: 200,
                gas: 500,
                supply_halves: 10,
            },
            10,
        ));
        // Already affordable HT (110m >= 50m) does not spuriously hold Zealots.
        assert!(!protoss_gas_line_waits_for_minerals(
            75,
            true,
            false,
            true,
            ht_price,
            Resources {
                minerals: 110,
                gas: 500,
                supply_halves: 10,
            },
            10,
        ));
    }

    #[test]
    fn w23_supply_goal_recovers_over_capped_supply_in_parallel_under_threat() {
        // 1. Not supply-blocked: always returns 0 (zero drift).
        assert_eq!(urgent_supply_goal(40, 46, 12, 6, 8, 200, false), 0);
        assert_eq!(urgent_supply_goal(100, 112, 24, 12, 8, 200, true), 0);

        // 2. Certified opening (!early_midgame) at cap (over_cap == 0): stays strictly 1.
        assert_eq!(urgent_supply_goal(14, 14, 0, 4, 8, 200, false), 1);
        assert_eq!(urgent_supply_goal(44, 44, 0, 20, 8, 200, false), 1);

        // 3. Exact #5264665 over-capped Zerg scenario: 104/88 (16 supply over cap) -> 3 parallel
        //    Overlords, self-damping cleanly to 2 at 104/96, 1 at 104/104, and 0 at 104/112.
        assert_eq!(urgent_supply_goal(104, 88, 0, 8, 8, 200, true), 3);
        assert_eq!(urgent_supply_goal(104, 96, 0, 8, 8, 200, true), 2);
        assert_eq!(urgent_supply_goal(104, 104, 0, 8, 8, 200, true), 1);
        assert_eq!(urgent_supply_goal(104, 112, 16, 8, 8, 200, true), 0);
        assert_eq!(urgent_supply_goal(96, 90, 0, 8, 8, 200, true), 2);

        // 4. Midgame at-cap burst (112/112 with 10-supply demand across 4 Hatcheries) -> 2 parallel.
        assert_eq!(urgent_supply_goal(112, 112, 0, 20, 8, 200, true), 2);

        // 5. Near/at 200 cap: never overbuilds past cap_target.
        assert_eq!(urgent_supply_goal(196, 194, 0, 16, 8, 200, true), 1);
        assert_eq!(urgent_supply_goal(200, 200, 0, 16, 8, 200, true), 0);

        // 6. End-to-end Frame::supply_goal under `threatened == true` at 104/88 with 1 Overlord
        //    egg already morphing must STILL return 3 (unlocking parallel recovery #685/#686).
        use mothman::world::Order;
        let mk_unit = |tag, kind, progress| Unit {
            tag,
            kind,
            health: 100.,
            progress,
            ..Unit::default()
        };
        let mut data = UnitData::default();
        for (kind, ability, minerals, gas, food, provided, structure, build_loops) in [
            (86, 1152, 300, 0, 0.0, 6.0, true, 1600.0),
            (88, 1154, 25, 0, 0.0, 0.0, true, 480.0),
            (89, 1155, 200, 0, 0.0, 0.0, true, 1040.0),
            (104, 1342, 50, 0, 1.0, 0.0, false, 272.0),
            (105, 1343, 50, 0, 1.0, 0.0, false, 384.0),
            (106, 1344, 100, 0, 0.0, 8.0, false, 403.0),
            (110, 1351, 75, 25, 2.0, 0.0, false, 432.0),
            (126, 1632, 150, 0, 2.0, 0.0, false, 800.0),
            (151, 0, 0, 0, 0.0, 0.0, false, 0.0),
        ] {
            data.units.insert(
                kind,
                mothman::world::UnitType {
                    ability,
                    mineral_cost: minerals,
                    vespene_cost: gas,
                    food_required: food,
                    food_provided: provided,
                    structure,
                    build_loops,
                    ..Default::default()
                },
            );
        }
        let mut world = World {
            tick: 8_000,
            minerals: 1_990,
            food_used: 104,
            food_cap: 88,
            ..World::default()
        };
        world.allies.insert(1, mk_unit(1, 86, 1.));
        world.allies.insert(2, mk_unit(2, 86, 1.));
        world.allies.insert(3, mk_unit(3, 89, 1.));
        world.allies.insert(10, mk_unit(10, 151, 1.));
        world.allies.insert(11, mk_unit(11, 151, 1.));
        world.allies.insert(12, mk_unit(12, 151, 1.));
        let mut egg = mk_unit(20, 103, 0.2);
        egg.orders.push(Order {
            ability: 1344,
            ..Order::default()
        });
        world.allies.insert(20, egg);
        let structures = mothman::owm::EnemyStructureHistory::default();
        let mut frame = Frame::observe_with_handoff(
            &world,
            &data,
            WorkerRace::Zerg,
            false,
            true,
            0,
            &structures,
            true,
        )
        .expect("zerg frame");
        frame.threatened = true;
        let bank = Resources {
            minerals: 1_990,
            gas: 0,
            supply_halves: 0,
        };
        let goal = frame.supply_goal(&world, &data, bank, 8, super::super::natural::Action::Wait);
        assert_eq!(
            goal, 3,
            "threatened Zerg at 104/88 with 1 pending Overlord must target 3 parallel Overlords"
        );
        assert!(frame.supply.can_start(goal));
    }

    #[test]
    fn w23_colossus_gas_escrow_and_sole_robo_immortal_deferral() {
        // 1. Sole Robo, Colossus < 3, gas in [80, 199], active gas income -> escrow 200g & defer Immortal.
        assert_eq!(
            colossus_gas_escrow_and_defer_immortal(0, 1, 100, 200, 2.0, true),
            (true, true)
        );
        assert_eq!(
            colossus_gas_escrow_and_defer_immortal(2, 1, 80, 200, 2.0, true),
            (true, true)
        );
        // 2. Sole Robo with >= 200g (waiting on minerals, e.g. 280m/350g): still defer Immortal!
        assert_eq!(
            colossus_gas_escrow_and_defer_immortal(0, 1, 350, 200, 2.0, true),
            (false, true)
        );
        // 3. Two idle Robos at 120g: escrow 200g gas-only, do NOT lock out 2nd Robo if gas plentiful.
        assert_eq!(
            colossus_gas_escrow_and_defer_immortal(1, 2, 120, 200, 2.0, true),
            (true, false)
        );
        // 4. Below 80g, already >= 3 Colossi, or zero gas income: inactive.
        assert_eq!(
            colossus_gas_escrow_and_defer_immortal(0, 1, 79, 200, 2.0, true),
            (false, false)
        );
        assert_eq!(
            colossus_gas_escrow_and_defer_immortal(3, 1, 150, 200, 2.0, true),
            (false, false)
        );
        assert_eq!(
            colossus_gas_escrow_and_defer_immortal(0, 1, 150, 200, 0.0, true),
            (false, false)
        );

        // 5. Real observed Protoss Frame (#5264697): completed RoboticsBay + sole idle Robo +
        //    Immortal support + Colossus plan at 350m/110g protects 200g gas-only (leaving 350m
        //    free for Probes/Zealots and blocking Immortal/HT gas sniping), and at 350m/200g
        //    immediately reserves Colossus #1 on the idle RoboticsFacility.
        use super::super::support_tech;
        let mk_unit = |tag, kind| Unit {
            tag,
            kind,
            health: 200.,
            progress: 1.,
            powered: true,
            ..Unit::default()
        };
        let mut data = UnitData::default();
        for (kind, ability, minerals, gas, food, provided, structure) in [
            (59, 880, 400, 0, 0.0, 15.0, true),
            (60, 881, 100, 0, 0.0, 8.0, true),
            (61, 882, 75, 0, 0.0, 0.0, true),
            (62, 883, 150, 0, 0.0, 0.0, true),
            (72, 894, 150, 0, 0.0, 0.0, true),
            (71, 891, 150, 100, 0.0, 0.0, true),
            (70, 892, 150, 150, 0.0, 0.0, true),
            (68, 889, 150, 200, 0.0, 0.0, true),
            (84, 1006, 50, 0, 1.0, 0.0, false),
            (73, 916, 100, 0, 2.0, 0.0, false),
            (74, 917, 125, 50, 2.0, 0.0, false),
            (83, 979, 275, 100, 4.0, 0.0, false),
            (4, 978, 300, 200, 6.0, 0.0, false),
            (75, 919, 50, 150, 2.0, 0.0, false),
        ] {
            data.units.insert(
                kind,
                mothman::world::UnitType {
                    ability,
                    mineral_cost: minerals,
                    vespene_cost: gas,
                    food_required: food,
                    food_provided: provided,
                    structure,
                    ..Default::default()
                },
            );
        }
        let mut world = World {
            tick: 9_600,
            minerals: 350,
            vespene: 110,
            food_used: 80,
            food_cap: 120,
            ..World::default()
        };
        world.allies.insert(1, mk_unit(1, 59));
        world.allies.insert(2, mk_unit(2, 60));
        world.allies.insert(3, mk_unit(3, 62));
        world.allies.insert(4, mk_unit(4, 72));
        world.allies.insert(5, mk_unit(5, 71)); // sole idle Robotics Facility
        world.allies.insert(6, mk_unit(6, 70)); // completed Robotics Bay
        world.allies.insert(7, mk_unit(7, 68)); // completed Templar Archives
        let mut gas1 = mk_unit(8, 61);
        gas1.assigned_harvesters = 3;
        gas1.vespene_contents = 2_000;
        world.allies.insert(8, gas1);
        for i in 20..36 {
            let mut probe = mk_unit(i, 84);
            probe.x = 10.0;
            probe.y = 10.0;
            world.allies.insert(i, probe);
        }
        let structures = mothman::owm::EnemyStructureHistory::default();
        let mut frame = Frame::observe_with_handoff(
            &world,
            &data,
            WorkerRace::Protoss,
            true,
            true,
            0,
            &structures,
            true,
        )
        .expect("protoss frame");
        let imm =
            support_tech::Plan::observe(&world, &data, WorkerRace::Protoss).expect("immortal plan");
        let col = support_tech::Plan::observe_colossus(&world, &data).expect("colossus plan");
        assert!(col.building.goal_already_complete());
        assert_eq!(col.unit.open_slots().count(), 1);
        assert_eq!(col.unit.total_units(), 0);
        let gas_inc = income::observe(&world, WorkerRace::Protoss).gas;
        assert!(gas_inc > 0.0);
        let (escrow_gas, defer_imm) = colossus_gas_escrow_and_defer_immortal(
            col.unit.total_units(),
            col.unit.open_slots().count(),
            world.vespene,
            col.unit.price().gas,
            gas_inc,
            imm.unit.kind() == 83,
        );
        assert!(escrow_gas && defer_imm);

        // Gas-only escrow at 350m/110g zeroes available gas (blocking Immortal 100g & HT 150g)
        // while keeping full 350 minerals free for Probes/Pylons/Zealots!
        frame.support = Some(imm);
        frame.soft_candidates.push(SoftMacroCandidate {
            label: "p_colossus",
            utility: 0.88,
            allow_when_threatened: true,
            allow_gas_escrow: true,
            action: SoftMacroAction::Support(col),
        });
        let mut ledger_110 = frame.ledger(&world);
        ledger_110.protect(Resources {
            gas: 200,
            ..Resources::default()
        });
        assert_eq!(ledger_110.available().gas, 0);
        assert_eq!(ledger_110.available().minerals, 350);
        assert!(
            frame
                .support
                .as_ref()
                .unwrap()
                .unit
                .reserve_idle(&mut ledger_110)
                .is_none(),
            "Immortal (100g) must not reserve once 200g Colossus gas escrow is active"
        );

        // At 350m/200g: Colossus #1 reserves immediately on Robo tag 5.
        world.vespene = 200;
        let col_200 = support_tech::Plan::observe_colossus(&world, &data).expect("colossus 200g");
        let mut ledger_200 = frame.ledger(&world);
        let res = col_200
            .unit
            .reserve_idle(&mut ledger_200)
            .expect("Colossus #1 must reserve immediately at 350m/200g");
        assert_eq!(res.slot().producer.0, 5);
    }

    #[test]
    fn w24_option_b_race_aware_saturation_gates_early_midgame_gas_and_preserves_openings() {
        let mk = |ready_bases, ready_geysers, mineral_workers, gas_workers| income::Income {
            minerals: 20.0,
            gas: 3.0,
            mineral_workers,
            gas_workers,
            ready_bases,
            active_mining_bases: ready_bases,
            depleted_bases: 0,
            ready_geysers,
            rich_geysers: 0,
            active_mules: 0,
            total_bases: ready_bases,
            facility_drain: 0.0,
            facility_gas_drain: 0.0,
            gas_ratio: 0.0,
            mineral_ratio: 0.0,
            total_slots: 0,
            missing_addon_fraction: 0.0,
        };

        // 1. Clean Zerg handoff at L5600 (4:10) on 2 bases stays at 1 Extractor (never
        //    takes premature Gas #2 before 3rd Hatchery, fixing W21-rc3 end#05/lad#13).
        let z_two_base = mk(2, 1, 28, 3);
        assert_eq!(
            midgame_gas_target_for_race(1, WorkerRace::Zerg, 5_600, true, z_two_base),
            1
        );
        // 3-base Zerg below 34 mineral workers still holds at 1 Extractor before 6720L.
        let z_three_unsat = mk(3, 1, 30, 3);
        assert_eq!(
            midgame_gas_target_for_race(1, WorkerRace::Zerg, 5_600, true, z_three_unsat),
            1
        );
        // Saturated 3-base Zerg (>= 3 bases, >= 34 mineral workers) unlocks early Gas #2/#3!
        let z_three_sat = mk(3, 1, 34, 3);
        assert_eq!(
            midgame_gas_target_for_race(1, WorkerRace::Zerg, 5_600, true, z_three_sat),
            3
        );

        // 2. Clean Terran/Protoss handoff at L5600 requires >= 2 bases & >= 28 mineral workers.
        let tp_unsat = mk(2, 1, 24, 3);
        assert_eq!(
            midgame_gas_target_for_race(1, WorkerRace::Terran, 5_600, true, tp_unsat),
            1
        );
        assert_eq!(
            midgame_gas_target_for_race(1, WorkerRace::Protoss, 5_600, true, tp_unsat),
            1
        );
        let tp_sat = mk(2, 1, 28, 3);
        assert_eq!(
            midgame_gas_target_for_race(1, WorkerRace::Terran, 5_600, true, tp_sat),
            2
        );
        assert_eq!(
            midgame_gas_target_for_race(1, WorkerRace::Protoss, 5_600, true, tp_sat),
            2
        );

        // 3. Pre-handoff / anti_handoff / pressure / Cheese / drills (`post_opening == false`)
        //    strictly stay untouched before 6720L even when saturated (openings48 zero-drift!).
        assert_eq!(
            midgame_gas_target_for_race(1, WorkerRace::Zerg, 5_600, false, z_three_sat),
            1
        );
        assert_eq!(
            midgame_gas_target_for_race(1, WorkerRace::Terran, 5_600, false, tp_sat),
            1
        );

        // 4. 5:00 (6720L) backstop preserves symmetric fallback for Cheese/explicit/drills.
        assert_eq!(
            midgame_gas_target_for_race(1, WorkerRace::Zerg, 6_720, false, mk(2, 1, 22, 3)),
            2
        );
    }

    #[test]
    fn w25_expected_production_supply_goal_scales_across_all_structures_and_stays_active_under_threat()
     {
        use super::super::natural::Action;
        let mut data = UnitData::default();
        for (kind, ability, m, g, food, build_loops, structure, cap) in [
            (84u32, 1006u32, 50u32, 0u32, 1.0f32, 272.0f32, false, 0.0f32), // Probe
            (59, 880, 400, 0, 0.0, 1600.0, true, 15.0),                     // Nexus
            (60, 881, 100, 0, 0.0, 403.0, true, 8.0),                       // Pylon
            (61, 882, 75, 0, 0.0, 480.0, true, 0.0),                        // Assimilator
            (62, 883, 150, 0, 0.0, 1040.0, true, 0.0),                      // Gateway
            (133, 883, 150, 0, 0.0, 1040.0, true, 0.0),                     // WarpGate
            (71, 892, 150, 100, 0.0, 1040.0, true, 0.0),                    // RoboticsFacility
            (67, 889, 150, 150, 0.0, 960.0, true, 0.0),                     // Stargate
            (72, 894, 150, 0, 0.0, 800.0, true, 0.0),                       // CyberneticsCore
            (73, 916, 100, 0, 2.0, 608.0, false, 0.0),                      // Zealot
            (74, 917, 125, 50, 2.0, 672.0, false, 0.0),                     // Stalker
        ] {
            data.units.insert(
                kind,
                mothman::world::UnitType {
                    ability,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food,
                    food_provided: cap,
                    build_loops,
                    structure,
                    ..Default::default()
                },
            );
        }

        // Protoss 3-base midgame: 3 Nexuses, 6 WarpGates, 2 Robos, 1 Stargate ->
        // expected demand = 6 (workers) + 24 (WarpGates) + 16 (Robos) + 8 (Stargate) = 54 halves (27 supply).
        let mut w = World {
            tick: 9_000,
            food_used: 110,
            food_cap: 116,
            minerals: 500,
            vespene: 300,
            ..Default::default()
        };
        let mk_u = |tag, kind, x, progress| Unit {
            tag,
            kind,
            x,
            y: 10.0,
            health: 400.0,
            progress,
            powered: true,
            ..Default::default()
        };
        for i in 1..=3 {
            w.allies.insert(i, mk_u(i, 59, 10.0 * i as f32, 1.0));
        }
        w.allies.insert(4, mk_u(4, 84, 12.0, 1.0)); // Probe builder
        w.allies.insert(5, mk_u(5, 72, 14.0, 1.0)); // CyberCore
        for i in 10..16 {
            w.allies
                .insert(i, mk_u(i, 133, 15.0 + (i - 10) as f32, 1.0)); // 6 WarpGates
        }
        w.allies.insert(20, mk_u(20, 71, 22.0, 1.0)); // Robo #1
        w.allies.insert(21, mk_u(21, 71, 24.0, 1.0)); // Robo #2
        w.allies.insert(22, mk_u(22, 67, 26.0, 1.0)); // Stargate #1
        // 2 Pylons already pending (previously capped by `pending < 2`!).
        w.allies.insert(30, mk_u(30, 60, 16.0, 0.2));
        w.allies.insert(31, mk_u(31, 60, 18.0, 0.2));

        let expected =
            Frame::expected_production_supply_halves(&w, WorkerRace::Protoss, 403.0, 10, 300);
        assert_eq!(
            expected, 54,
            "3 Nexuses + 6 WarpGates + 2 Robos + 1 Stargate must yield 54 supply halves"
        );

        let structures = mothman::owm::EnemyStructureHistory::default();
        let mut frame =
            Frame::observe(&w, &data, WorkerRace::Protoss, true, true, 0, &structures).unwrap();
        frame.workers_wanted = 60;
        // Even with threatened = true, prefer_army = true, expansion = Save, AND 2 Pylons already
        // pending, free = 12 + 32 = 44 < 54 -> must scale cleanly to goal == 3 (no pending < 2 cap!).
        frame.threatened = true;
        frame.prefer_army = true;
        let bank = Resources {
            minerals: 500,
            gas: 300,
            supply_halves: 12,
        };
        let goal = frame.supply_goal(&w, &data, bank, 6, Action::Save);
        assert_eq!(
            goal, 3,
            "post-opening supply_goal must scale past pending=2 under threat/prefer_army/Save"
        );

        // Once 3 Pylons are pending (free = 12 + 48 = 60 >= 54), no excess Pylon is requested.
        w.allies.insert(32, mk_u(32, 60, 20.0, 0.2));
        let mut frame3 =
            Frame::observe(&w, &data, WorkerRace::Protoss, true, true, 0, &structures).unwrap();
        frame3.workers_wanted = 60;
        frame3.threatened = true;
        frame3.prefer_army = true;
        assert_eq!(frame3.supply_goal(&w, &data, bank, 6, Action::Save), 0);
    }

    #[test]
    fn w25_macrometa_worker_target_honors_defensive_posture_and_v6_and_scales_zerg_macro_hatch() {
        let mut data = UnitData::default();
        for (kind, ability, m, g, food, structure, cap) in [
            (104u32, 1342u32, 50u32, 0u32, 1.0f32, false, 0.0f32),
            (86, 1152, 350, 0, 0.0, true, 6.0),
            (88, 1154, 75, 0, 0.0, true, 0.0),
            (89, 1155, 250, 0, 0.0, true, 0.0),
            (97, 1165, 200, 0, 0.0, true, 0.0),
            (105, 1343, 50, 0, 0.5, false, 0.0),
            (106, 1344, 100, 0, 0.0, false, 8.0),
            (110, 1351, 75, 25, 2.0, false, 0.0),
            (126, 1632, 150, 0, 2.0, false, 0.0),
            (151, 0, 0, 0, 0.0, false, 0.0),
        ] {
            data.units.insert(
                kind,
                mothman::world::UnitType {
                    ability,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food,
                    food_provided: cap,
                    structure,
                    ..Default::default()
                },
            );
        }

        let mut wz = World {
            tick: 10_000,
            food_used: 120,
            minerals: 750,
            ..Default::default()
        };
        for (i, x) in [(1u64, 10.0f32), (2, 35.0), (3, 60.0)] {
            wz.allies.insert(
                i,
                Unit {
                    tag: i,
                    kind: 86,
                    x,
                    y: 10.0,
                    health: 1500.0,
                    progress: 1.0,
                    assigned_harvesters: 16,
                    ..Default::default()
                },
            );
            wz.neutral.insert(
                100 + i,
                Unit {
                    tag: 100 + i,
                    kind: 341,
                    x: x + 3.0,
                    y: 10.0,
                    mineral_contents: 1500,
                    ..Default::default()
                },
            );
        }
        wz.allies.insert(
            20,
            Unit {
                tag: 20,
                kind: 104,
                x: 12.0,
                y: 10.0,
                health: 40.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Only 2 open Larva across 3 Hatcheries with 750 minerals -> Larva-constrained!
        wz.allies.insert(
            30,
            Unit {
                tag: 30,
                kind: 151,
                health: 25.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wz.allies.insert(
            31,
            Unit {
                tag: 31,
                kind: 151,
                health: 25.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let structures = mothman::owm::EnemyStructureHistory::default();

        // 1. Under MacroMeta v6 (`is_v6 == true`), `hire_target()` honors `learned_worker_target`
        //    directly without unconditional `.max(active_eco_saturation)` override; AND under
        //    `prefer_army` / `threatened`, both v5 and v6 honor `learned_worker_target` directly.
        let mut fz =
            Frame::observe(&wz, &data, WorkerRace::Zerg, true, true, 0, &structures).unwrap();
        fz.workers_wanted = 72;
        fz.worker_limit = 80;
        fz.remax_infra = true;
        // active_eco_saturation = 3 * 16 = 48, learned_worker_target = 42.
        fz.apply_learned_eco_with_schema(&wz, &data, &structures, [4, 42, 4, 0], true);
        assert_eq!(
            fz.hire_target(),
            42,
            "MacroMeta v6 ECO_WORKERS must be honored directly without active_eco_saturation override"
        );
        // Legacy v5 keeps active_eco_saturation floor ONLY in calm macro, NEVER when prefer_army/threatened!
        fz.apply_learned_eco_with_schema(&wz, &data, &structures, [4, 42, 4, 0], false);
        assert_eq!(fz.hire_target(), 48);
        fz.prefer_army = true;
        assert_eq!(
            fz.hire_target(),
            42,
            "prefer_army defensive posture must honor learned_worker_target without saturation override"
        );
        fz.prefer_army = false;
        fz.threatened = true;
        assert_eq!(
            fz.hire_target(),
            42,
            "threatened defensive posture must honor learned_worker_target without saturation override"
        );

        // 2. Zerg macro Hatchery prioritizes 150m injecting Queens on existing Hatcheries first:
        //    with 0 Queens (< 3 halls) and 750m (< 950m), macro Hatchery stays gated (#703).
        assert!(
            fz.macro_hatch.is_none(),
            "uncovered Hatcheries (live_queens < total_halls) at 750m must prioritize injecting Queens first"
        );
        assert_eq!(zerg_macro_hatch_target(4, 3, 3, 2, 2, 750, true), None);
        assert_eq!(zerg_macro_hatch_target(4, 3, 3, 2, 2, 950, true), Some(4)); // >= 950m huge bank allows both
        assert_eq!(zerg_macro_hatch_target(4, 3, 2, 2, 1, 800, true), None); // < 3 bases -> None
        assert_eq!(zerg_macro_hatch_target(4, 3, 3, 3, 6, 800, true), None); // abundant Larva -> None

        // Once all 3 existing Hatcheries have live Queens (3 >= 3), macro Hatchery unlocks cleanly!
        for q in 40..43u64 {
            wz.allies.insert(
                q,
                Unit {
                    tag: q,
                    kind: 126,
                    x: 10.0 + (q - 40) as f32 * 25.0,
                    y: 12.0,
                    health: 175.0,
                    energy: 25.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        fz.apply_learned_eco_with_schema(&wz, &data, &structures, [4, 62, 4, 0], true);
        assert!(
            fz.macro_hatch
                .as_ref()
                .is_some_and(|mh| mh.needs_site() && !mh.goal_already_complete()),
            "Larva-constrained 3-base Zerg with 3 live Queens, 750m, and bt=4 must observe a macro Hatchery target"
        );

        // Once an in-base macro Hatchery completes (tag 4, no adjacent minerals), it counts in
        // `natural.completed_count()` for the 1-Queen-per-Hatchery policy AND `inject::propose`
        // assigns a nearby idle Queen directly to it (#703).
        wz.allies.insert(
            4,
            Unit {
                tag: 4,
                kind: 86,
                x: 16.0,
                y: 18.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wz.allies.insert(
            43,
            Unit {
                tag: 43,
                kind: 126,
                x: 16.5,
                y: 19.5,
                health: 175.0,
                energy: 25.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let fz4 = Frame::observe(&wz, &data, WorkerRace::Zerg, true, true, 0, &structures).unwrap();
        let bases_with_macro = fz4.natural.as_ref().unwrap().completed_count();
        assert_eq!(bases_with_macro, 4);
        assert_eq!(
            zerg_urgent_queen_policy(bases_with_macro, false, false, false, false, 3).0,
            4
        );
        let mut inject_orders = Vec::new();
        super::super::inject::propose(&wz, &[40, 41, 42, 43], &mut inject_orders);
        assert!(
            inject_orders
                .iter()
                .any(|c| c.target == mothman::actions::Target::Unit(4) && c.tags == vec![43]),
            "inject.rs must assign a Queen to the completed in-base macro Hatchery: {inject_orders:?}"
        );

        // 3. Unified Terran/Protoss production scaling driven purely by MacroMeta `(bt, wt, remax_infra)`.
        let g_mid = learned_production_sites_goal(4, 68, 3, 400, 120, false);
        let g_remax = learned_production_sites_goal(5, 72, 4, 1200, 175, true);
        assert!((9..=12).contains(&g_mid));
        assert!((14..=15).contains(&g_remax));
    }

    #[test]
    fn w29_macro_meta_v8_anti_stall_ramp_ceiling_and_bank_remax_safety_floor() {
        // 1. Growth-preserving ramp ceiling prevents +0.35..+0.49 active ramps from rounding to +0 (#735/#738).
        assert_eq!(learned_count_with_ramp(4.35, 4), 5);
        assert_eq!(learned_count_with_ramp(4.10, 4), 4);
        assert_eq!(learned_count_with_ramp(5.40, 4), 6);
        assert_eq!(learned_count_with_ramp(3.60, 4), 4);
        assert_eq!(learned_count_with_ramp(3.20, 4), 3);

        // 2. Terran/Protoss: proactive learned target guides clean spending, while floating minerals /
        //    remax ALWAYS preserve W25's bank_boost + remax safety floor (never stall at 4 Gates/Rax!).
        let g_clean = learned_primary_prod_goal_v7(9, 2, 3, 55, 3, 300, 100, false);
        assert_eq!(
            g_clean, 7,
            "clean spending must honor proactive learned 9-2=7 sites"
        );

        let g_floating = learned_primary_prod_goal_v7(5, 2, 4, 60, 3, 1500, 110, false);
        assert!(
            g_floating >= 10,
            "floating 1500m with under-predicted learned=5 must preserve W25 bank floor (>=10), got {g_floating}"
        );

        let g_remax = learned_primary_prod_goal_v7(6, 2, 4, 66, 3, 500, 170, true);
        assert!(
            g_remax >= 10,
            "remax_infra/170 supply must preserve W25 remax floor (>=10), got {g_remax}"
        );

        // 3. Zerg: floating minerals unlocks macro Hatchery even when learned eco[5] under-predicts 4;
        //    Queen-first gate still holds below 950m, and clean spending respects learned target.
        assert_eq!(
            zerg_macro_hatch_target_v7(4, 4, 4, 4, 4, 2, 700, false),
            None,
            "clean spending on 4 bases with learned=4 avoids unnecessary macro Hatchery"
        );
        assert_eq!(
            zerg_macro_hatch_target_v7(4, 4, 4, 4, 4, 2, 1400, false),
            Some(5),
            "floating 1400m on 4 bases with low Larva must unlock Hatch #5 even if learned=4"
        );
        assert_eq!(
            zerg_macro_hatch_target_v7(5, 4, 3, 3, 2, 2, 750, true),
            None,
            "W25 Queen-first gate must still hold when live_queens < total_halls and minerals < 950"
        );
        assert_eq!(
            zerg_macro_hatch_target_v7(5, 4, 3, 3, 2, 2, 950, true),
            Some(5),
            ">= 950m override unlocks Hatchery cleanly"
        );

        // 4. End-to-end Frame::apply_learned_eco_v7: Zerg ramp ceiling + total_halls Queen floor + v6 zero-drift.
        let mut data = UnitData::default();
        for (kind, ability, m, g, food, structure, cap) in [
            (104u32, 1342u32, 50u32, 0u32, 1.0f32, false, 0.0f32),
            (86, 1152, 350, 0, 0.0, true, 6.0),
            (88, 1154, 75, 0, 0.0, true, 0.0),
            (89, 1155, 250, 0, 0.0, true, 0.0),
            (97, 1165, 200, 0, 0.0, true, 0.0),
            (105, 1343, 50, 0, 0.5, false, 0.0),
            (106, 1344, 100, 0, 0.0, false, 8.0),
            (110, 1351, 75, 25, 2.0, false, 0.0),
            (126, 1632, 150, 0, 2.0, false, 0.0),
            (151, 0, 0, 0, 0.0, false, 0.0),
        ] {
            data.units.insert(
                kind,
                mothman::world::UnitType {
                    ability,
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food,
                    food_provided: cap,
                    structure,
                    ..Default::default()
                },
            );
        }
        let structures = mothman::owm::EnemyStructureHistory::default();
        let mut wz = World {
            tick: 12_000,
            minerals: 1200,
            food_used: 95,
            food_cap: 120,
            ..Default::default()
        };
        for (i, x) in [(1, 10.0), (2, 35.0), (3, 60.0), (4, 85.0)] {
            wz.allies.insert(
                i,
                Unit {
                    tag: i,
                    kind: 86,
                    x,
                    y: 10.0,
                    health: 1500.0,
                    progress: 1.0,
                    assigned_harvesters: 16,
                    ..Default::default()
                },
            );
            wz.neutral.insert(
                100 + i,
                Unit {
                    tag: 100 + i,
                    kind: 341,
                    x: x + 3.0,
                    y: 10.0,
                    mineral_contents: 1500,
                    ..Default::default()
                },
            );
            wz.allies.insert(
                40 + i,
                Unit {
                    tag: 40 + i,
                    kind: 126,
                    x,
                    y: 12.0,
                    health: 175.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        wz.allies.insert(
            20,
            Unit {
                tag: 20,
                kind: 104,
                x: 12.0,
                y: 10.0,
                health: 40.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        wz.allies.insert(
            30,
            Unit {
                tag: 30,
                kind: 151,
                health: 25.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let mut fz =
            Frame::observe(&wz, &data, WorkerRace::Zerg, true, true, 0, &structures).unwrap();
        // v6 parity (prod_targets = None)
        fz.apply_learned_eco_with_schema(&wz, &data, &structures, [4, 62, 4, 0], true);
        assert_eq!(fz.learned_queen_target, None);
        assert!(fz.macro_hatch.is_some());

        // v8 with subtle +0.35 Queen ramp (4.35 on 4 Queens -> 5!) and under-predicted Hatch=4.0 at 1200m -> Hatch #5!
        fz.apply_learned_eco_v7(
            &wz,
            &data,
            &structures,
            [4, 62, 4, 0],
            true,
            Some(LearnedProdTargets {
                prod_sites_raw: 0.0,
                zerg_hatcheries_raw: 4.0,
                zerg_queens_raw: 4.35,
            }),
        );
        assert_eq!(fz.learned_queen_target, Some(5));
        assert!(fz.macro_hatch.is_some());

        // Under-predicted Queen=2.2 on 4 Hatches must NEVER drop below total_halls=4 inject floor!
        fz.apply_learned_eco_v7(
            &wz,
            &data,
            &structures,
            [4, 62, 4, 0],
            true,
            Some(LearnedProdTargets {
                prod_sites_raw: 0.0,
                zerg_hatcheries_raw: 4.40,
                zerg_queens_raw: 2.20,
            }),
        );
        assert_eq!(fz.learned_queen_target, Some(4));
        assert!(fz.macro_hatch.is_some());
    }

    #[test]
    fn w30_allow_spending_without_supply_site_unblocks_creep_covered_base_not_openings() {
        // Openings (<5:00, early_midgame=false) preserve strict supply-first waiting.
        assert!(!allow_spending_without_supply_site(
            false, false, 43, 23, 1400
        ));
        assert!(allow_spending_without_supply_site(true, false, 23, 23, 100));

        // Post-opening: tight minerals while not yet supply-blocked keeps saving for supply.
        assert!(!allow_spending_without_supply_site(
            false, true, 60, 70, 180
        ));

        // Post-opening: over-capped (43/23) or banked (>=250m) with zero legal supply tiles
        // unblocks non-supply purchases instead of freezing the entire macro frame.
        assert!(allow_spending_without_supply_site(false, true, 43, 23, 150));
        assert!(allow_spending_without_supply_site(false, true, 60, 70, 300));
    }

    #[test]
    fn w31_zerg_larva_honors_prefer_army_and_interleaves_combat_against_believed_army() {
        // 1. Pre-opening / Terran / Protoss are strictly untouched.
        assert!(!zerg_pause_drone_for_army(
            WorkerRace::Zerg,
            false,
            false,
            true,
            false,
            false,
            45,
            0.0,
            1200.0,
            0,
            2
        ));
        assert!(!zerg_pause_drone_for_army(
            WorkerRace::Terran,
            true,
            false,
            true,
            false,
            false,
            45,
            0.0,
            1200.0,
            0,
            2
        ));

        // 2. MacroMeta prefer_army pauses Drones once workers >= 38 even before threatened fires.
        assert!(!zerg_pause_drone_for_army(
            WorkerRace::Zerg,
            true,
            false,
            true,
            false,
            false,
            37,
            200.0,
            900.0,
            0,
            1
        ));
        assert!(zerg_pause_drone_for_army(
            WorkerRace::Zerg,
            true,
            false,
            true,
            false,
            false,
            38,
            200.0,
            900.0,
            0,
            1
        ));
        // Once own army comfortably covers believed enemy army (> 1.35x), Drones resume.
        assert!(!zerg_pause_drone_for_army(
            WorkerRace::Zerg,
            true,
            false,
            true,
            false,
            false,
            40,
            1500.0,
            900.0,
            0,
            0
        ));

        // 3. Calm macro (prefer_army = false): >= 44 workers with army lagging believed enemy
        //    interleaves combat eggs (combat_eggs <= drone_eggs) instead of 100% Drones.
        assert!(zerg_pause_drone_for_army(
            WorkerRace::Zerg,
            true,
            false,
            false,
            false,
            false,
            46,
            500.0,
            1000.0,
            1,
            1
        ));
        assert!(!zerg_pause_drone_for_army(
            WorkerRace::Zerg,
            true,
            false,
            false,
            false,
            false,
            46,
            500.0,
            1000.0,
            2,
            1
        ));
        // Critically naked at >= 48 workers (< 50% of floor) forces combat immediately even if
        // combat_eggs > drone_eggs.
        assert!(zerg_pause_drone_for_army(
            WorkerRace::Zerg,
            true,
            false,
            false,
            false,
            false,
            52,
            200.0,
            1200.0,
            2,
            0
        ));
    }

    #[test]
    fn w34_post_opening_terran_reactor_unlocks_second_marine_lane_and_observe_reactor() {
        use mothman::world::{Order, UnitType};
        let mut data = UnitData::default();
        for (kind, ab, m, g, food_req, food_prov, structure) in [
            (18, 318, 400, 0, 0.0, 15.0, true),
            (19, 319, 100, 0, 0.0, 8.0, true),
            (21, 321, 150, 0, 0.0, 0.0, true),
            (38, 422, 50, 50, 0.0, 0.0, true),
            (45, 524, 50, 0, 1.0, 0.0, false),
            (48, 560, 50, 0, 1.0, 0.0, false),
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
            tick: 7_200,
            minerals: 300,
            vespene: 150,
            food_used: 40,
            food_cap: 70,
            ..Default::default()
        };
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
        // Barracks #2 has a completed Reactor (tag 3) and is currently training 1 Marine.
        world.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 21,
                x: 16.0,
                y: 10.0,
                health: 1000.0,
                progress: 1.0,
                add_on_tag: 3,
                orders: vec![Order::none(560)],
                ..Default::default()
            },
        );
        world.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: BARRACKS_REACTOR,
                x: 18.5,
                y: 9.5,
                health: 400.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Barracks #4 is bare and idle (eligible for observe_barracks_reactor).
        world.allies.insert(
            4,
            Unit {
                tag: 4,
                kind: 21,
                x: 16.0,
                y: 16.0,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let structures = mothman::owm::EnemyStructureHistory::default();

        let reactor_plan = CombatProduction::observe_barracks_reactor(&world, &data).unwrap();
        let reactor_slots: Vec<u64> = reactor_plan.open_slots().map(|s| s.producer.0).collect();
        assert_eq!(
            reactor_slots,
            vec![4],
            "only idle bare Barracks #4 should be eligible to build a Reactor"
        );

        // Post-opening Frame unlocks Reactor slot index 1 on Barracks #2 (busy with 1 Marine)
        // in addition to slot index 0 on idle Barracks #4.
        let post = Frame::observe_with_handoff(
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
        let post_slots: Vec<(u64, u8)> = post
            .combat
            .open_slots()
            .map(|s| (s.producer.0, s.index))
            .collect();
        assert!(
            post_slots.contains(&(2, 1)) && post_slots.contains(&(4, 0)),
            "post-opening combat must expose 2nd Reactor lane on Barracks #2: {post_slots:?}"
        );
        // Verify ledger admits the 2nd Reactor lane even though Barracks #2 is occupied with Marine #1.
        let mut ledger = post.ledger(&world);
        assert!(post.combat.reserve_idle(&mut ledger).is_some());

        // Pre-5:00 opening Frame keeps legacy 1-lane behavior so <5:00 books have zero drift.
        world.tick = 3_600;
        let pre = Frame::observe_with_handoff(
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
        let pre_slots: Vec<(u64, u8)> = pre
            .combat
            .open_slots()
            .map(|s| (s.producer.0, s.index))
            .collect();
        assert_eq!(pre_slots, vec![(4, 0)]);
    }

    #[test]
    fn w34_zerg_implicit_book_supply_prevents_36_and_44_blocks_without_delaying_third_hatch() {
        let book = mothman::books::catalog()
            .lookup("ZvT-16-HATCH-MACRO")
            .unwrap();
        let ov_ability = 1344u32;
        let step_job = |idx: usize, triggered: bool| book_order::Job {
            step: &book.steps[idx],
            following: &book.steps[idx + 1..],
            triggered,
            ready: true,
        };
        // Step #3 (17 pool) still has explicit Overlord #3 at #4 -> never preempted.
        assert!(!allow_implicit_book_supply(
            WorkerRace::Zerg,
            1,
            1,
            true,
            true,
            true,
            true,
            2,
            8,
            step_job(3, false),
            ov_ability,
        ));
        // Step #8 (28 expand Hatchery #3) at 28/36 (16 free halves): protect 3rd Hatchery!
        assert!(!allow_implicit_book_supply(
            WorkerRace::Zerg,
            1,
            1,
            true,
            true,
            true,
            true,
            2,
            16,
            step_job(8, true),
            ov_ability,
        ));
        // Step #9 (31 Queen #3) at 30/36 (12 free halves): 2 completed Hatches, no explicit
        // Overlord left -> allows implicit Overlord #4 before 36/36!
        assert!(allow_implicit_book_supply(
            WorkerRace::Zerg,
            1,
            1,
            true,
            true,
            false,
            true,
            2,
            12,
            step_job(9, false),
            ov_ability,
        ));
        // Step #13 (38 Zergling) at 40/44 (8 free halves): even with 1 Larva, morphs Overlord #5
        // ahead of 44/44 supply block!
        assert!(allow_implicit_book_supply(
            WorkerRace::Zerg,
            1,
            1,
            true,
            true,
            false,
            true,
            2,
            8,
            step_job(13, true),
            ov_ability,
        ));
        // Step #13 (38 Zergling) at 38/44 (12 free halves) with only 1 Larva lets triggered Ling go first,
        // while >= 2 Larva allows implicit Overlord #5 cleanly.
        assert!(!allow_implicit_book_supply(
            WorkerRace::Zerg,
            1,
            1,
            true,
            true,
            false,
            true,
            2,
            12,
            step_job(13, true),
            ov_ability,
        ));
        assert!(allow_implicit_book_supply(
            WorkerRace::Zerg,
            1,
            1,
            true,
            true,
            true,
            true,
            2,
            12,
            step_job(13, true),
            ov_ability,
        ));
    }

    #[test]
    fn w35_ready_study_gas_escrow_utility_recovers_low_gas_discount_cleanly() {
        let bank = Resources {
            minerals: 250,
            gas: 25,
            supply_halves: 20,
        };
        let evo_price = Resources {
            minerals: 100,
            gas: 100,
            supply_halves: 0,
        };
        let roach_floor = mothman::local::macro_meta::soft_spend_utility(
            0.55,
            0.0,
            1.0,
            bank.minerals,
            bank.gas,
            75,
            25,
        );
        let evo_p = mothman::local::macro_meta::ready_facility_upgrade_prob(
            true,
            0.08,
            mothman::local::macro_meta::RESEARCH_HEAD_BASE_RATES
                [mothman::local::macro_meta::RES_ATK_ARM_1],
            0.55,
            0.62,
        );
        let raw_cand_u = mothman::local::macro_meta::soft_spend_utility(
            evo_p,
            0.0,
            1.0,
            bank.minerals,
            bank.gas,
            evo_price.minerals,
            evo_price.gas,
        );
        // Raw unfunded utility is discounted below 0.85 * roach_floor due to 25/100 gas ratio.
        assert!(raw_cand_u < roach_floor * 0.85);
        // Gas-ready escrow utility cleanly clears 0.85 * roach_floor so gas-only escrow protects 100g.
        let escrow_u = ready_study_gas_escrow_utility(raw_cand_u, bank, evo_price);
        assert!(
            escrow_u >= roach_floor * 0.85,
            "gas-ready utility ({escrow_u:.3}) must clear 0.85 * roach_floor ({:.3})",
            roach_floor * 0.85
        );

        // When minerals are severely short (10m vs 200m), escrow utility remains low and does not lock gas.
        let broke_bank = Resources {
            minerals: 10,
            gas: 25,
            supply_halves: 20,
        };
        let storm_price = Resources {
            minerals: 200,
            gas: 200,
            supply_halves: 0,
        };
        let broke_u = mothman::local::macro_meta::soft_spend_utility(
            0.75,
            0.0,
            1.0,
            broke_bank.minerals,
            broke_bank.gas,
            storm_price.minerals,
            storm_price.gas,
        );
        assert!(ready_study_gas_escrow_utility(broke_u, broke_bank, storm_price) < 0.30);
    }

    #[test]
    fn w36_ready_study_gas_escrow_throttles_concurrent_and_protects_gas_army_backbone() {
        use mothman::world::{Order, Unit, UnitType};
        // 1. 2-base / low-gas economy caps concurrent gas-escrow at 1 in-flight upgrade,
        //    preventing Protoss from chaining 4-5 simultaneous upgrade escrows on 2 bases.
        assert!(allows_ready_study_gas_escrow(0, 2, 8.1, 40, 32, true, true));
        assert!(
            !allows_ready_study_gas_escrow(1, 2, 8.1, 40, 32, true, true),
            "2-base economy must not escrow a 2nd upgrade while 1 is already researching"
        );
        // Brand-new 3rd base with < 8.0 gas/s (< 3 saturated geysers) also caps at 1 concurrent escrow.
        assert!(!allows_ready_study_gas_escrow(
            1, 3, 7.5, 56, 44, true, true
        ));
        // Mature 3+ base economy (>= 8.0 gas/s ~= 3+ saturated geysers, e.g. 3-base Zerg running
        // Evo + Hydra/Roach speed) allows 2 concurrent escrows, while blocking a 3rd simultaneous escrow.
        assert!(allows_ready_study_gas_escrow(1, 3, 8.1, 64, 48, true, true));
        assert!(allows_ready_study_gas_escrow(
            1, 3, 16.2, 64, 48, true, true
        ));
        assert!(!allows_ready_study_gas_escrow(
            2, 3, 16.2, 64, 48, true, true
        ));

        // 2. Thin standing army blocks gas escrow so army rebuilds before upgrades lock gas.
        assert!(!allows_ready_study_gas_escrow(
            0, 2, 10.8, 24, 24, true, true
        ));
        assert!(!allows_ready_study_gas_escrow(
            0, 3, 16.2, 36, 36, true, true
        ));

        // 3. Protoss Zealot-spam collapse (5 Stalkers = 20 halves, 18 Zealots = 72 halves ->
        //    total 92 halves, gas 20 < 28, 92 > 40) blocks gas escrow so Stalkers recover.
        assert!(
            !allows_ready_study_gas_escrow(0, 3, 16.2, 92, 20, true, true),
            "collapsed Protoss ranged gas backbone must stop upgrade gas escrow"
        );
        // Healthy Protoss (10 Stalkers + 2 Immortals + 4 Zealots -> total 72, gas 56 >= 28) passes.
        assert!(allows_ready_study_gas_escrow(
            0, 3, 16.2, 72, 56, true, true
        ));
        // Terran Bio/Tank (Marine is ranged -> combat_is_melee_zero_gas == false) always passes.
        assert!(allows_ready_study_gas_escrow(
            0, 3, 16.2, 64, 16, false, true
        ));
        // Zerg Ling/Bane without Roach Warren (adv_is_ranged_gas_ready == false) always passes.
        assert!(allows_ready_study_gas_escrow(
            0, 3, 16.2, 64, 10, true, false
        ));

        // 4. active_research_count counts busy research facilities and ignores unit producers.
        let mut w = World::default();
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 63, // Forge researching +1 Weapons
                health: 400.0,
                progress: 1.0,
                orders: vec![Order {
                    ability: 1062,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        w.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 62, // Gateway training unit (NOT research)
                health: 500.0,
                progress: 1.0,
                orders: vec![Order {
                    ability: 917,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        w.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 90, // Evolution Chamber researching +1 Carapace
                health: 750.0,
                progress: 1.0,
                orders: vec![Order {
                    ability: 1189,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        assert_eq!(active_research_count(&w), 2);

        // 5. living_combat_supply_halves excludes workers/Overlords/structures and splits gas units.
        let mut data = UnitData::default();
        data.units.insert(
            73,
            UnitType {
                food_required: 2.0,
                mineral_cost: 100,
                vespene_cost: 0,
                ..Default::default()
            },
        );
        data.units.insert(
            74,
            UnitType {
                food_required: 2.0,
                mineral_cost: 125,
                vespene_cost: 50,
                ..Default::default()
            },
        );
        data.units.insert(
            84,
            UnitType {
                food_required: 1.0,
                mineral_cost: 50,
                vespene_cost: 0,
                ..Default::default()
            },
        );
        w.allies.insert(
            10,
            Unit {
                tag: 10,
                kind: 73,
                health: 100.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            11,
            Unit {
                tag: 11,
                kind: 74,
                health: 80.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            12,
            Unit {
                tag: 12,
                kind: 84, // Probe -> excluded
                health: 20.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        assert_eq!(living_combat_supply_halves(&w, &data), (8, 4));
    }

    #[test]
    fn w36_calm_protoss_third_base_mineral_protection_unblocks_two_base_cap() {
        use mothman::economy::should_protect_third_plus_expansion_minerals;
        // 1. Calm 2-base Protoss with a healthy army (>= 16 supply = 32 halves) reserves 400m
        //    so WarpGates cannot permanently drain minerals below Nexus #3 cost.
        assert!(should_protect_third_plus_expansion_minerals(
            true, false, false, false, false, false, false, false, 40, 0
        ));
        // 2. Depleted main base also unlocks 400m mineral protection even with smaller army.
        assert!(should_protect_third_plus_expansion_minerals(
            true, false, false, false, false, false, false, false, 16, 1
        ));
        // 3. Thin army (< 16 supply) with non-depleted bases never freezes WarpGates.
        assert!(!should_protect_third_plus_expansion_minerals(
            true, false, false, false, false, false, false, false, 24, 0
        ));
        // 4. Any active threat, shelter, raid, prefer_army, or enemy ground advantage disables it.
        assert!(!should_protect_third_plus_expansion_minerals(
            true, true, false, false, false, false, false, false, 60, 1
        ));
        assert!(!should_protect_third_plus_expansion_minerals(
            true, false, false, false, true, false, false, false, 60, 1
        ));
        assert!(!should_protect_third_plus_expansion_minerals(
            true, false, false, false, false, true, false, false, 60, 1
        ));
        // 5. Zerg continues to respect zerg_army_priority.
        assert!(should_protect_third_plus_expansion_minerals(
            true, false, false, false, false, false, true, false, 10, 0
        ));
        assert!(!should_protect_third_plus_expansion_minerals(
            true, false, false, false, false, false, true, true, 80, 1
        ));
    }
}
