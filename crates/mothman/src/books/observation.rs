//! Live inputs for the book evaluator. Mirrors the count construction in
//! `lib/bot-runtime.rkt` and `lib/macro/bo-executor.rkt`.
//!
//! A snapshot includes observed orders and foundations. The caller applies
//! receipts separately for accepted commands still absent from the observation.

use crate::world::{Order, Unit, UnitData, World};

use super::StepKind;
use super::symbols;
use super::transitions::{BookWorld, Counts};

// A foundation one loop short of completion still blocks production.
// Match the actual producer checks before releasing the opening's holds.
const COMPLETE: f32 = 1.;
const EGG: u32 = 103;
const LARVA: u32 = 151;

#[derive(Debug, Default)]
pub struct Observation {
    previous_units: Counts,
    counted_tags: std::collections::BTreeMap<u64, &'static str>,
    produced_units: Counts,
    last_frame: Option<u32>,
}

fn add(counts: &mut Counts, symbol: &str, count: u32) {
    if count != 0 {
        *counts.entry(symbol.into()).or_default() += count;
    }
}

pub(super) fn structure_symbol(symbol: &str) -> &str {
    match symbol {
        "supply-depot-lowered" => "supply-depot",
        "pylon-overcharged" => "pylon",
        "refinery-rich" => "refinery",
        "extractor-rich" => "extractor",
        "assimilator-rich" => "assimilator",
        "nydus-canal" => "nydus-worm",
        "spine-crawler-uprooted" => "spine-crawler",
        "spore-crawler-uprooted" => "spore-crawler",
        "robotics-support-bay" => "robotics-bay",
        "templar-archives" => "templar-archive",
        "lurker-den-mp" => "lurker-den",
        "barracks-tech-lab" => "barracks-techlab",
        "factory-tech-lab" => "factory-techlab",
        "starport-tech-lab" => "starport-techlab",
        "techlab" => "tech-lab",
        _ => symbol,
    }
}

/// Normalize a unit's current combat mode for production counts.
pub fn unit_symbol(symbol: &str) -> &str {
    match symbol {
        "siege-tank-sieged" => "siege-tank",
        "thor-ap" => "thor",
        "viking" | "viking-assault" => "viking-fighter",
        "liberator-ag" => "liberator",
        "warp-prism-phasing" => "warp-prism",
        "observer-siege-mode" => "observer",
        "overseer-siege-mode" => "overseer",
        "lurker-mp" | "lurker-burrowed" | "lurker-mp-burrowed" => "lurker",
        _ => symbol.strip_suffix("-burrowed").unwrap_or(symbol),
    }
}

fn is_worker(symbol: &str) -> bool {
    matches!(symbol, "scv" | "probe" | "drone")
}

fn is_town_hall(symbol: &str) -> bool {
    matches!(
        symbol,
        "hatchery"
            | "lair"
            | "hive"
            | "nexus"
            | "command-center"
            | "command-center-flying"
            | "orbital-command"
            | "orbital-command-flying"
            | "planetary-fortress"
    )
}

fn ready(unit: &Unit, symbol: &str) -> bool {
    unit.progress >= COMPLETE && !unit.flying && !symbol.ends_with("-flying")
}

pub(super) fn cocoon_target(unit: &Unit) -> Option<&'static str> {
    match unit.kind {
        8 => Some("baneling"),
        687 => Some("ravager"),
        501 => Some("lurker"),
        113 => Some("brood-lord"),
        128 if unit.orders.iter().any(|order| order.ability == 2708) => Some("overlord-transport"),
        128 => Some("overseer"),
        892 => Some("overlord-transport"),
        _ => None,
    }
}

fn morphs_into(parent: &str, target: &str) -> bool {
    matches!(
        (parent, target),
        ("hatchery", "lair")
            | ("lair", "hive")
            | ("spire", "greater-spire")
            | ("command-center", "orbital-command" | "planetary-fortress")
            | ("gateway", "warp-gate")
            | ("warp-gate", "gateway")
            | ("zergling", "baneling")
            | ("roach", "ravager")
            | ("hydralisk", "lurker")
            | ("corruptor", "brood-lord")
            | ("overlord", "overseer" | "overlord-transport")
            | ("high-templar" | "dark-templar", "archon")
    )
}

fn morph_target(unit: &Unit, parent: &str) -> Option<&'static str> {
    unit.orders
        .first()
        .filter(|order| symbols::order_kind(order.ability) == Some(StepKind::Morph))
        .and_then(|order| symbols::ability(order.ability))
        .filter(|target| morphs_into(parent, target))
}

fn within(unit: &Unit, point: (f32, f32), radius: f32) -> bool {
    (unit.x - point.0).powi(2) + (unit.y - point.1).powi(2) <= radius.powi(2)
}

fn build_site(order: &Order, world: &World) -> Option<(f32, f32)> {
    order.point_xy().or_else(|| {
        order
            .target_tag()
            .and_then(|tag| world.neutral.get(&tag))
            .map(|geyser| (geyser.x, geyser.y))
    })
}

pub(super) fn add_on_family(symbol: &str) -> &str {
    if symbol.ends_with("-reactor") {
        "reactor"
    } else if symbol.ends_with("-techlab") {
        "tech-lab"
    } else {
        symbol
    }
}

impl Observation {
    /// Observe in game-loop order. A lower loop starts a fresh count history.
    /// `hidden_workers` is the number of workers the caller has confirmed are
    /// alive but absent from raw units, such as drones inside an extractor.
    pub fn observe(
        &mut self,
        world: &World,
        data: &UnitData,
        hidden_workers: u32,
        natural_safe: bool,
    ) -> BookWorld {
        if self.last_frame.is_some_and(|last| world.tick < last) {
            *self = Self::default();
        }
        // A loss and a new batch in one observation otherwise cancel in
        // the net count. Only discount units we actually counted. An absent
        // tag alone may indicate a transport, a gas worker or a morph.
        for tag in &world.dead_units {
            if let Some(symbol) = self.counted_tags.remove(tag)
                && let Some(previous) = self.previous_units.get_mut(symbol)
            {
                *previous = previous.saturating_sub(1);
            }
        }
        self.counted_tags.clear();
        self.last_frame = Some(world.tick);
        let mut book = BookWorld {
            frame: world.tick,
            minerals: world.minerals,
            gas: world.vespene,
            supply_used: world.food_used,
            supply_cap: world.food_cap,
            natural_safe,
            researched_upgrades: world
                .upgrades
                .iter()
                .filter_map(|id| symbols::upgrade(*id).map(str::to_string))
                .collect(),
            ..BookWorld::default()
        };

        let allied: Vec<_> = world
            .allies
            .values()
            .filter(|unit| !unit.hallucination && !world.dead_units.contains(&unit.tag))
            .filter_map(|unit| {
                symbols::unit(unit.kind).map(|symbol| {
                    let structure = data
                        .units
                        .get(&unit.kind)
                        .is_some_and(|kind| kind.structure)
                        || is_town_hall(symbol);
                    let symbol = if structure {
                        structure_symbol(symbol)
                    } else {
                        unit_symbol(symbol)
                    };
                    (unit, symbol, structure)
                })
            })
            .collect();
        let mut mineral_workers = 0_u32;
        let mut gas_workers = 0_u32;
        let mut frozen_workers = 0_u32;
        let mut worker_symbol = None;
        let mut unpaired_archons = 0_u32;
        let mut archon_pairs = std::collections::BTreeSet::new();
        let mut walking_sites = Vec::new();
        let mut placed_trainees = std::collections::BTreeSet::new();

        for &(unit, symbol, structure) in &allied {
            if structure {
                let total_symbol = morph_target(unit, symbol).unwrap_or(symbol);
                add(&mut book.total_buildings, total_symbol, 1);
                let hall = is_town_hall(symbol);
                book.total_bases += u32::from(hall);
                if ready(unit, symbol) {
                    add(&mut book.ready_buildings, symbol, 1);
                    if hall {
                        book.ready_bases += 1;
                        mineral_workers += unit.assigned_harvesters.max(0) as u32;
                    } else if matches!(symbol, "extractor" | "refinery" | "assimilator") {
                        gas_workers += unit.assigned_harvesters.max(0) as u32;
                    }
                }
            } else if let Some(target) = cocoon_target(unit) {
                add(&mut book.live_units, target, 1);
                continue;
            } else if !matches!(unit.kind, EGG | LARVA) {
                if is_worker(symbol) {
                    worker_symbol = Some(symbol);
                    frozen_workers +=
                        u32::from(unit.buffs.iter().any(|buf| matches!(buf, 72 | 129)));
                }
                match morph_target(unit, symbol) {
                    Some("archon") => {
                        if let Some(partner) = unit.orders[0].target_tag() {
                            archon_pairs.insert((unit.tag.min(partner), unit.tag.max(partner)));
                        } else {
                            unpaired_archons += 1;
                        }
                    }
                    Some(target) => add(&mut book.live_units, target, 1),
                    None => {
                        self.counted_tags.insert(unit.tag, symbol);
                        add(&mut book.live_units, symbol, 1);
                    }
                }
            }

            for order in &unit.orders {
                let Some(target) = symbols::ability(order.ability) else {
                    continue;
                };
                match symbols::order_kind(order.ability) {
                    Some(StepKind::Research) if structure => {
                        if !book.researched_upgrades.contains(target) {
                            book.pending_upgrades.insert(target.into());
                        }
                    }
                    Some(StepKind::Train)
                        if matches!(unit.kind, EGG | LARVA) || structure && ready(unit, symbol) =>
                    {
                        // Warp-in may already have an incomplete unit at the
                        // target. Ordinary producer queues have no placement.
                        let placed = order.point_xy().is_some_and(|point| {
                            allied.iter().any(|(u, sym, building)| {
                                !*building
                                    && *sym == target
                                    && u.progress < COMPLETE
                                    && within(u, point, 0.75)
                                    && placed_trainees.insert(u.tag)
                            })
                        });
                        if !placed {
                            add(
                                &mut book.live_units,
                                target,
                                if target == "zergling" { 2 } else { 1 },
                            );
                        }
                    }
                    Some(StepKind::Build | StepKind::Expand)
                        if is_worker(symbol) || target == "nydus-worm" =>
                    {
                        let target = structure_symbol(target);
                        let site = build_site(order, world);
                        let radius = if is_town_hall(target) { 2.5 } else { 1.0 };
                        let order_tag = order.target_tag().unwrap_or(0);
                        let placed = allied.iter().any(|(b, sym, building)| {
                            *building
                                && *sym == target
                                && (order.targets_unit(b.tag)
                                    || site.is_some_and(|point| within(b, point, radius)))
                        });
                        if !placed
                            && (site.is_some() || order_tag != 0)
                            && !walking_sites.iter().any(|&(sym, tag, xy)| {
                                sym == target
                                    && (site.is_some() && site == xy
                                        || tag != 0 && tag == order_tag)
                            })
                        {
                            walking_sites.push((target, order_tag, site));
                            add(&mut book.total_buildings, target, 1);
                            book.total_bases += u32::from(is_town_hall(target));
                        }
                    }
                    Some(StepKind::Addon) if structure && ready(unit, symbol) => {
                        let family = add_on_family(target);
                        // Check the fixed add-on pad for a foundation from this
                        // order, including before the attachment is visible.
                        let pad = (unit.x + 2.5, unit.y - 0.5);
                        if !allied.iter().any(|(b, sym, building)| {
                            *building && add_on_family(sym) == family && within(b, pad, 0.75)
                        }) {
                            add(&mut book.total_buildings, target, 1);
                        }
                    }
                    _ => {}
                }
            }
        }

        add(
            &mut book.live_units,
            "archon",
            archon_pairs.len() as u32 + unpaired_archons.div_ceil(2),
        );
        book.workers = mineral_workers.saturating_sub(frozen_workers) + gas_workers;
        if let Some(worker) = worker_symbol.or_else(|| {
            allied.iter().find_map(|(_, symbol, _)| match *symbol {
                "hatchery" | "lair" | "hive" => Some("drone"),
                "nexus" => Some("probe"),
                symbol if is_town_hall(symbol) => Some("scv"),
                _ => None,
            })
        }) {
            add(&mut book.live_units, worker, hidden_workers);
        }

        // Use the positive delta after confirmed losses.
        // A queue entry transferring into a unit keeps the same count.
        for (symbol, &current) in &book.live_units {
            let previous = self.previous_units.get(symbol).copied().unwrap_or_default();
            add(
                &mut self.produced_units,
                symbol,
                current.saturating_sub(previous),
            );
        }
        self.previous_units.clone_from(&book.live_units);
        book.produced_units.clone_from(&self.produced_units);
        book
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::UnitType;

    fn put(world: &mut World, tag: u64, kind: u32, progress: f32, orders: &[u32]) {
        world.allies.insert(
            tag,
            Unit {
                tag,
                kind,
                progress,
                orders: orders
                    .iter()
                    .map(|&ability| Order {
                        ability,
                        ..Order::default()
                    })
                    .collect(),
                ..Unit::default()
            },
        );
    }

    fn structures(kinds: &[u32]) -> UnitData {
        UnitData {
            units: kinds
                .iter()
                .map(|&kind| {
                    (
                        kind,
                        UnitType {
                            structure: true,
                            ..UnitType::default()
                        },
                    )
                })
                .collect(),
            ..UnitData::default()
        }
    }

    #[test]
    fn count_a_nearly_finished_barracks_without_unlocking_its_jobs() {
        let mut world = World::default();
        let mut state = Observation::default();
        let data = structures(&[21]);
        put(&mut world, 1, 21, 0.9991, &[]);
        let view = state.observe(&world, &data, 0, true);
        assert_eq!(view.total_buildings["barracks"], 1);
        assert!(!view.ready_buildings.contains_key("barracks"));
        world.tick += 4;
        put(&mut world, 1, 21, 1., &[]);
        let view = state.observe(&world, &data, 0, true);
        assert_eq!(view.ready_buildings["barracks"], 1);
        assert_eq!(view.total_buildings["barracks"], 1);
    }

    #[test]
    fn confirmed_casualty_does_not_hide_a_concurrent_production_batch() {
        let mut world = World::default();
        let mut state = Observation::default();
        for tag in 1..=2 {
            put(&mut world, tag, 105, 1.0, &[]);
        }
        let data = UnitData::default();
        state.observe(&world, &data, 0, true);
        world.tick = 4;
        world.dead_units = vec![1, 1, 999];
        put(&mut world, 3, EGG, 0.5, &[1343]);
        let row = state.observe(&world, &data, 0, true);
        assert_eq!(row.live_units["zergling"], 3);
        assert_eq!(row.produced_units["zergling"], 4);
        let duplicate = state.observe(&world, &data, 0, true);
        assert_eq!(duplicate.produced_units, row.produced_units);
        world.tick = 8;
        world.dead_units = vec![2];
        world.allies.remove(&1);
        let loss = state.observe(&world, &data, 0, true);
        assert_eq!(loss.live_units["zergling"], 2);
        assert_eq!(loss.produced_units["zergling"], 4);
    }

    #[test]
    fn zerg_egg_transfers_units_without_inflating_lifetime_production() {
        let mut world = World::default();
        let mut state = Observation::default();
        put(&mut world, 1, EGG, 0.5, &[1343]);
        put(&mut world, 2, EGG, 0.5, &[]);
        put(&mut world, 3, 687, 0.5, &[2330]);
        let book = state.observe(&world, &UnitData::default(), 0, true);
        assert_eq!(
            book.live_units,
            Counts::from([("ravager".into(), 1), ("zergling".into(), 2)])
        );
        world.tick += 1;
        world.allies.clear();
        put(&mut world, 4, 105, 1.0, &[]);
        put(&mut world, 5, 105, 1.0, &[]);
        let book = state.observe(&world, &UnitData::default(), 0, true);
        assert_eq!(book.live_units, Counts::from([("zergling".into(), 2)]));
        assert_eq!(book.produced_units["zergling"], 2);
        assert_eq!(book.produced_units["ravager"], 1);
    }

    #[test]
    fn base_morph_and_worker_foundation_count_once() {
        let mut world = World::default();
        let mut state = Observation::default();
        let data = structures(&[18, 21, 38, 1943]);
        put(&mut world, 1, 18, 1.0, &[1516]);
        world.allies.get_mut(&1).unwrap().assigned_harvesters = 11;
        put(&mut world, 2, 1943, 1.0, &[]);
        world.allies.get_mut(&2).unwrap().assigned_harvesters = 3;
        put(&mut world, 3, 45, 1.0, &[321, 321]);
        let worker = world.allies.get_mut(&3).unwrap();
        worker.orders[0].target = crate::world::OrderTarget::from_point_raw(20.0, 30.0);
        worker.orders[1].target = crate::world::OrderTarget::from_point_raw(24.0, 30.0);
        put(&mut world, 4, 21, 0.4, &[]);
        let foundation = world.allies.get_mut(&4).unwrap();
        foundation.x = 20.0;
        foundation.y = 30.0;
        put(&mut world, 5, 21, 1.0, &[560, 560, 3683]);
        put(&mut world, 6, 38, 0.5, &[]);
        let addon = world.allies.get_mut(&6).unwrap();
        addon.x = 2.5;
        addon.y = -0.5;

        let book = state.observe(&world, &data, 1, true);
        assert_eq!(book.workers, 14);
        assert_eq!(book.live_units["scv"], 2);
        assert_eq!(book.total_bases, 1);
        assert_eq!(book.ready_bases, 1);
        assert_eq!(book.total_buildings["orbital-command"], 1);
        assert!(!book.total_buildings.contains_key("command-center"));
        assert_eq!(book.total_buildings["barracks"], 3);
        assert_eq!(book.total_buildings["barracks-reactor"], 1);
        assert!(!book.total_buildings.contains_key("reactor"));
        assert_eq!(book.live_units["marine"], 2);
    }

    #[test]
    fn nearby_warp_orders_cannot_share_a_single_foundation() {
        let mut state = Observation::default();
        let data = structures(&[133]);
        let mut world = World::default();
        for (tag, x) in [(1, 2.0), (2, 2.5)] {
            put(&mut world, tag, 133, 1.0, &[1414]);
            world.allies.get_mut(&tag).unwrap().orders[0].target =
                crate::world::OrderTarget::from_point_raw(x, 4.0);
        }
        put(&mut world, 3, 74, 0.4, &[]);
        let first = world.allies.get_mut(&3).unwrap();
        first.x = 2.0;
        first.y = 4.0;
        let book = state.observe(&world, &data, 0, true);
        assert_eq!(book.live_units["stalker"], 2);
        assert_eq!(book.produced_units["stalker"], 2);

        world.tick += 1;
        for tag in [1, 2] {
            world.allies.get_mut(&tag).unwrap().orders.clear();
        }
        world.allies.get_mut(&3).unwrap().progress = 1.0;
        put(&mut world, 4, 74, 1.0, &[]);
        let book = state.observe(&world, &data, 0, true);
        assert_eq!(book.live_units["stalker"], 2);
        assert_eq!(book.produced_units["stalker"], 2);
    }

    #[test]
    fn reversing_warp_gate_mode_preserves_one_gateway_family_structure() {
        let mut state = Observation::default();
        let data = structures(&[62, 133]);
        let mut world = World::default();
        put(&mut world, 1, 133, 1.0, &[1520]);
        let book = state.observe(&world, &data, 0, true);
        assert_eq!(book.total_buildings["gateway"], 1);
        assert_eq!(book.ready_buildings["warp-gate"], 1);
        assert!(!book.ready_buildings.contains_key("gateway"));

        world.tick += 1;
        put(&mut world, 1, 62, 1.0, &[]);
        let book = state.observe(&world, &data, 0, true);
        assert_eq!(book.total_buildings["gateway"], 1);
        assert!(!book.total_buildings.contains_key("warp-gate"));
        assert_eq!(book.ready_buildings["gateway"], 1);
    }

    #[test]
    fn warp_in_and_upgrade_orders_use_observed_progress() {
        let mut world = World::default();
        let mut state = Observation::default();
        let data = structures(&[72, 133]);
        put(&mut world, 1, 133, 1.0, &[1414]);
        world.allies.get_mut(&1).unwrap().orders[0].target =
            crate::world::OrderTarget::from_point_raw(2.0, 4.0);
        put(&mut world, 2, 74, 0.4, &[]);
        let stalker = world.allies.get_mut(&2).unwrap();
        stalker.x = 2.0;
        stalker.y = 4.0;
        put(&mut world, 3, 72, 1.0, &[1568, 999_999]);
        put(&mut world, 4, 74, 1.0, &[]);
        world.allies.get_mut(&4).unwrap().hallucination = true;
        let book = state.observe(&world, &data, 0, true);
        assert_eq!(book.live_units["stalker"], 1);
        assert_eq!(book.pending_upgrades.len(), 1);
        assert!(book.pending_upgrades.contains("warp-gate-research"));
        assert!(book.researched_upgrades.is_empty());
        world.tick += 1;
        world.upgrades.push(84);
        let book = state.observe(&world, &data, 0, true);
        assert!(book.pending_upgrades.is_empty());
        assert!(book.researched_upgrades.contains("warp-gate-research"));
    }
}
