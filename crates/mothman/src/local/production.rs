//! One build step shared by the three native opening drills. The scenario
//! owns the build timing and the stop condition. Prices and slots come from
//! the same frame ledger as workers.
use crate::{
    actions::Action,
    arbitration::Intent,
    economy::*,
    scheduler::Candidate,
    transport::game::LocalGame,
    world::{Unit, UnitData, World},
};
use serde::Serialize;
use std::error::Error;

#[derive(Debug, Serialize)]
pub struct FirstSupply {
    pub start_cap: u32,
    due_at: u32,
    provider: u32,
    pub capacity: u32,
    pub accepted: Option<u32>,
    observed: Option<u32>,
    completed: Option<u32>,
    pub placements_checked: usize,
    pub placement: Option<(f32, f32)>,
}

fn needs_supply(bank: Resources, demand_halves: u32) -> bool {
    bank.supply_halves < demand_halves
}

impl FirstSupply {
    pub fn new(race: WorkerRace, cap: u32, provider: &SupplyProduction) -> Self {
        // First supply entry in each of builds/{zerg,terran,protoss}.
        let due_at = match race {
            WorkerRace::Zerg => 13,
            WorkerRace::Protoss | WorkerRace::Terran => 14,
        };
        Self {
            start_cap: cap,
            due_at,
            provider: provider.kind(),
            capacity: provider.capacity(),
            accepted: None,
            observed: None,
            completed: None,
            placements_checked: 0,
            placement: None,
        }
    }

    // A later provider is due as soon as the committed purchases no
    // longer fit. Initial build timings apply only to the first provider.
    pub fn for_demand(
        race: WorkerRace,
        world: &World,
        provider: &SupplyProduction,
        bank: Resources,
        demand_halves: u32,
    ) -> Option<Self> {
        if !needs_supply(bank, demand_halves) {
            return None;
        }
        let mut next = Self::new(race, world.food_cap, provider);
        next.due_at = world.food_used;
        Some(next)
    }

    fn phase(&self) -> SupplyPhase {
        if self.completed.is_some() {
            SupplyPhase::Finished
        } else if self.observed.is_some() {
            SupplyPhase::Started
        } else if self.accepted.is_some() {
            SupplyPhase::Accepted
        } else {
            SupplyPhase::Planned
        }
    }

    pub fn record(&mut self, event: SupplyEvent, tick: u32) {
        let phase = self.phase();
        let next = phase.advance(event);
        if next == phase {
            return;
        }
        match next {
            SupplyPhase::Planned => {}
            SupplyPhase::Accepted => self.accepted = Some(tick),
            SupplyPhase::Started => self.observed = Some(tick),
            SupplyPhase::Finished => self.completed = Some(tick),
        }
    }

    pub fn observe(&mut self, world: &World, ability: u32) {
        if self.accepted.is_none() {
            return;
        }
        // A walking builder is not a foundation. An Overlord in an egg
        // has no Overlord tag yet, so look at the egg's training order.
        if world.allies.values().any(|u| {
            u.health > 0.
                && !u.hallucination
                && ((u.kind == self.provider && u.progress < 1.)
                    || (u.kind == 103 && u.orders.iter().any(|order| order.ability == ability)))
        }) {
            self.record(SupplyEvent::ObservedStart, world.tick);
        }
        if world.food_cap >= self.start_cap + self.capacity {
            self.record(SupplyEvent::CapacityGrew, world.tick);
        }
    }

    pub fn builder_busy(&self, race: WorkerRace) -> bool {
        match race {
            WorkerRace::Terran => self.accepted.is_some() && !self.finished(),
            WorkerRace::Protoss => self.accepted.is_some() && self.observed.is_none(),
            WorkerRace::Zerg => false,
        }
    }

    pub fn finished(&self) -> bool {
        self.completed.is_some()
    }

    pub fn due(&self, world: &World) -> bool {
        self.accepted.is_none() && world.food_used >= self.due_at
    }

    pub fn due_after_worker(&self, world: &World) -> bool {
        self.accepted.is_none() && world.food_used.checked_add(1) == Some(self.due_at)
    }

    pub fn sheltered_target(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        race: WorkerRace,
        supply: &SupplyProduction,
    ) -> Result<Option<SupplyTarget>, Box<dyn Error>> {
        use super::building::{SiteChoice, SiteRequest};
        if race == WorkerRace::Zerg {
            return Ok(Some(SupplyTarget::Larva));
        }
        let Some(hall) = super::building::home_hall(world) else {
            return Ok(None);
        };
        let request = SiteRequest {
            sites: home_sites(hall, world, data),
            footprint: super::building::Footprint::Supply,
            builders: supply.producer_tags().collect(),
            ability: supply.ability(),
        };
        match request.choose(game, world, data, &mut self.placements_checked)? {
            SiteChoice::Unthreatened => self.target(game, world, data, race, supply),
            SiteChoice::Exposed(site) => Ok(site.map(|BuildingPlacement { builder, x, y }| {
                self.placement = Some((x, y));
                SupplyTarget::Placement { builder, x, y }
            })),
        }
    }

    pub fn target(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        race: WorkerRace,
        supply: &SupplyProduction,
    ) -> Result<Option<SupplyTarget>, Box<dyn Error>> {
        if race == WorkerRace::Zerg {
            return Ok(Some(SupplyTarget::Larva));
        }
        // Share the completed base selection with sheltered placement.
        // Hash iteration can otherwise send identical builds to different bases.
        let Some(hall) = super::building::home_hall(world) else {
            return Ok(None);
        };
        let Some(builder) =
            super::building::nearby_builder(world, (hall.x, hall.y), supply.producer_tags())
        else {
            return Ok(None);
        };
        let mut points = home_sites(hall, world, data);
        if let Some(wall) = &world.wall {
            wall.prefer(world, self.provider, &mut points);
        }
        world
            .placement_failures
            .exclude(supply.ability(), &mut points);
        // Query the original inner ring first, then look farther out when
        // repeated production has filled the starting area. A temporarily
        // blocked base must not terminate a live game.
        for candidates in points.chunks(96) {
            let answers = game.placements(supply.ability(), builder.0, candidates)?;
            self.placements_checked += candidates.len();
            if let Some(BuildingPlacement { builder, x, y }) = super::building::ranked_placement(
                game,
                &world.allies[&builder.0],
                candidates,
                answers,
            )? {
                self.placement = Some((x, y));
                return Ok(Some(SupplyTarget::Placement { builder, x, y }));
            }
        }
        // Post-opening creep-blanketed base recovery (#774): when every tile inside HOME_RADIUS
        // is covered by enemy creep or obstructed, fall back to safe off-creep tiles in 15..=24t.
        if world.tick >= 6720 {
            let mut outer = super::building::outer_supply_ring(hall, world, data);
            world
                .placement_failures
                .exclude(supply.ability(), &mut outer);
            if !outer.is_empty() {
                let candidates = &outer[..outer.len().min(96)];
                let answers = game.placements(supply.ability(), builder.0, candidates)?;
                self.placements_checked += candidates.len();
                if let Some(BuildingPlacement { builder, x, y }) =
                    super::building::ranked_placement(
                        game,
                        &world.allies[&builder.0],
                        candidates,
                        answers,
                    )?
                {
                    self.placement = Some((x, y));
                    return Ok(Some(SupplyTarget::Placement { builder, x, y }));
                }
            }
        }
        Ok(None)
    }

    /// Place a safe main-base backup Pylon without natural-wall preference so an exposed
    /// natural wall collapse (e.g. `PvZ-ANTI-EARLY-POOL`, #670) never unpowers Gateway #1
    /// or supply-blocks Protoss on 23/23.
    pub fn main_backup_target(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        supply: &SupplyProduction,
    ) -> Result<Option<SupplyTarget>, Box<dyn Error>> {
        let Some(hall) = super::building::home_hall(world) else {
            return Ok(None);
        };
        let Some(builder) =
            super::building::nearby_builder(world, (hall.x, hall.y), supply.producer_tags())
        else {
            return Ok(None);
        };
        let mut points = home_sites(hall, world, data);
        world
            .placement_failures
            .exclude(supply.ability(), &mut points);
        for candidates in points.chunks(96) {
            let answers = game.placements(supply.ability(), builder.0, candidates)?;
            self.placements_checked += candidates.len();
            if let Some(BuildingPlacement { builder, x, y }) = super::building::ranked_placement(
                game,
                &world.allies[&builder.0],
                candidates,
                answers,
            )? {
                self.placement = Some((x, y));
                return Ok(Some(SupplyTarget::Placement { builder, x, y }));
            }
        }
        Ok(None)
    }

    /// Spread post-opening Protoss Pylons across underpowered outer Nexuses and open warp-field
    /// tiles (`>= 4.5t` from existing Pylons) instead of packing all Pylons into one tight
    /// main-base box that silently starves WarpGates (#605 Target #3 / #5257870).
    pub fn spread_pylon_target(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        supply: &SupplyProduction,
    ) -> Result<Option<SupplyTarget>, Box<dyn Error>> {
        let mut halls: Vec<&Unit> = world
            .allies
            .values()
            .filter(|u| {
                u.kind == 59
                    && u.health > 0.
                    && u.progress >= 1.
                    && !u.flying
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
            })
            .collect();
        if halls.is_empty() {
            return Ok(None);
        }
        let pylons: Vec<(f32, f32)> = world
            .allies
            .values()
            .filter(|u| {
                u.kind == 60
                    && u.health > 0.
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
            })
            .map(|u| (u.x, u.y))
            .collect();
        let nearby_pylons = |hall: &Unit| -> usize {
            pylons
                .iter()
                .filter(|&&(px, py)| (px - hall.x).hypot(py - hall.y) <= 14.0)
                .count()
        };
        // Order Nexuses by fewest nearby Pylons first (outer bases with 0 Pylons get powered
        // before stacking more Pylons into an already-crowded main base).
        halls.sort_by_key(|h| (nearby_pylons(h), h.tag));

        for hall in halls {
            let Some(builder) =
                super::building::nearby_builder(world, (hall.x, hall.y), supply.producer_tags())
            else {
                continue;
            };
            let mut points = spread_pylon_sites_for_hall(hall, world, data, &pylons);
            world
                .placement_failures
                .exclude(supply.ability(), &mut points);
            for candidates in points.chunks(96) {
                let answers = game.placements(supply.ability(), builder.0, candidates)?;
                self.placements_checked += candidates.len();
                if let Some(BuildingPlacement { builder, x, y }) =
                    super::building::ranked_placement(
                        game,
                        &world.allies[&builder.0],
                        candidates,
                        answers,
                    )?
                {
                    self.placement = Some((x, y));
                    return Ok(Some(SupplyTarget::Placement { builder, x, y }));
                }
            }
        }
        Ok(None)
    }

    /// Route a routine needed Terran Supply Depot to a safe outer perimeter spotter point
    /// (> 18t from own town halls, <= 42t from home) when fewer than 3 perimeter Depots exist.
    /// Returns `Ok(None)` immediately when satisfied or unavailable so callers fall back cleanly.
    pub fn spotter_target(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        race: WorkerRace,
        supply: &SupplyProduction,
        spotter_points: &[(f32, f32)],
    ) -> Result<Option<SupplyTarget>, Box<dyn Error>> {
        if race != WorkerRace::Terran || spotter_points.is_empty() {
            return Ok(None);
        }
        let Some(hall) = super::building::home_hall(world) else {
            return Ok(None);
        };
        let halls: Vec<(f32, f32)> = world
            .allies
            .values()
            .filter(|u| {
                matches!(u.kind, 18 | 130 | 132)
                    && u.health > 0.
                    && !u.flying
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
            })
            .map(|u| (u.x, u.y))
            .collect();
        if halls.is_empty() {
            return Ok(None);
        }
        let min_hall_dist = |px: f32, py: f32| {
            halls
                .iter()
                .map(|&(hx, hy)| (px - hx).hypot(py - hy))
                .fold(f32::INFINITY, f32::min)
        };
        let existing_spotters: Vec<(f32, f32)> = world
            .allies
            .values()
            .filter(|u| {
                matches!(u.kind, 19 | 47)
                    && u.health > 0.
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
                    && min_hall_dist(u.x, u.y) > 18.0
            })
            .map(|u| (u.x, u.y))
            .collect();
        if existing_spotters.len() >= 3 {
            return Ok(None);
        }
        let Some(builder) =
            super::building::nearby_builder(world, (hall.x, hall.y), supply.producer_tags())
        else {
            return Ok(None);
        };
        let mut candidates = Vec::new();
        let near_expansion_center = |px: f32, py: f32| {
            spotter_points
                .iter()
                .any(|&(ex, ey)| (px - ex).hypot(py - ey) < 6.5)
        };
        let enemy_near = |px: f32, py: f32| {
            world.enemies.values().any(|e| {
                e.health > 0.
                    && !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && (e.x - px).hypot(e.y - py) <= 16.0
            })
        };
        let spotter_taken = |px: f32, py: f32| {
            existing_spotters
                .iter()
                .any(|&(sx, sy)| (sx - px).hypot(sy - py) < 12.0)
        };
        let safe_spotter_tile = |px: f32, py: f32| {
            let off_minerals = !world
                .neutral
                .values()
                .any(|u| u.mineral_contents > 0 && (u.x - px).hypot(u.y - py) < 7.5);
            let explored = world.visibility(px, py).is_none_or(|v| v > 0);
            min_hall_dist(px, py) > 19.0
                && !near_expansion_center(px, py)
                && off_minerals
                && explored
        };
        for &(px, py) in spotter_points {
            let home_d = (px - hall.x).hypot(py - hall.y);
            if !(19.0..=64.0).contains(&home_d)
                || min_hall_dist(px, py) <= 19.0
                || spotter_taken(px, py)
                || enemy_near(px, py)
            {
                continue;
            }
            let cx = px.round();
            let cy = py.round();
            // Offset >= 7t from expansion centers so spotter Depots never block future CCs.
            for (dx, dy) in [
                (7., 0.),
                (-7., 0.),
                (0., 7.),
                (0., -7.),
                (5., 5.),
                (-5., -5.),
                (5., -5.),
                (-5., 5.),
            ] {
                let pt = (cx + dx, cy + dy);
                if safe_spotter_tile(pt.0, pt.1) {
                    candidates.push(pt);
                }
            }
            if candidates.len() >= 24 {
                break;
            }
        }
        // On maps where expansion/watchtower nodes skip the 19..42t band (e.g. Incorporeal,
        // LeyLines), synthesize an explored outer-perimeter ring around the main base so
        // Terran always places perimeter spotter Depots without blocking expansions.
        if candidates.len() < 8 {
            const RING_DIRS: [(f32, f32); 8] = [
                (1.0, 0.0),
                (-1.0, 0.0),
                (0.0, 1.0),
                (0.0, -1.0),
                (0.707, 0.707),
                (-0.707, 0.707),
                (0.707, -0.707),
                (-0.707, -0.707),
            ];
            for radius in [22.0_f32, 28.0_f32] {
                for (dx, dy) in RING_DIRS {
                    let pt = (
                        (hall.x + dx * radius).round(),
                        (hall.y + dy * radius).round(),
                    );
                    if safe_spotter_tile(pt.0, pt.1)
                        && !spotter_taken(pt.0, pt.1)
                        && !enemy_near(pt.0, pt.1)
                    {
                        candidates.push(pt);
                    }
                }
            }
        }
        // Fallback perimeter ring around outer town halls (24..30t out) when map watch points
        // are already occupied by expansions or further than 64t from home.
        if candidates.is_empty() {
            for &(hx, hy) in &halls {
                for (dx, dy) in [
                    (24., 0.),
                    (-24., 0.),
                    (0., 24.),
                    (0., -24.),
                    (18., 18.),
                    (-18., 18.),
                    (18., -18.),
                    (-18., -18.),
                ] {
                    let pt = ((hx + dx).round(), (hy + dy).round());
                    if pt.0 <= 4.0 || pt.1 <= 4.0 {
                        continue;
                    }
                    let home_d = (pt.0 - hall.x).hypot(pt.1 - hall.y);
                    if (19.0..=64.0).contains(&home_d)
                        && safe_spotter_tile(pt.0, pt.1)
                        && !spotter_taken(pt.0, pt.1)
                        && !enemy_near(pt.0, pt.1)
                    {
                        candidates.push(pt);
                    }
                }
                if candidates.len() >= 24 {
                    break;
                }
            }
        }
        world
            .placement_failures
            .exclude(supply.ability(), &mut candidates);
        if candidates.is_empty() {
            return Ok(None);
        }
        let answers = game.placements(supply.ability(), builder.0, &candidates)?;
        self.placements_checked += candidates.len();
        if let Some(BuildingPlacement { builder, x, y }) = super::building::ranked_placement(
            game,
            &world.allies[&builder.0],
            &candidates,
            answers,
        )? {
            self.placement = Some((x, y));
            return Ok(Some(SupplyTarget::Placement { builder, x, y }));
        }
        Ok(None)
    }
}

// Both starting structures occupy two tiles per side. Search from the
// hall outward on integer centers away from gathering lanes. SC2 checks
// placement, including buildability, terrain, obstructions and visibility.
fn home_sites(hall: &Unit, world: &World, data: &UnitData) -> Vec<(f32, f32)> {
    use super::building::{Footprint, home_grid};
    home_grid(hall, world, data, Footprint::Supply)
}

/// Prefer open-field Pylon sites around a Nexus (`>= 4.5t` from existing Pylons and `>= 3.5t`
/// from non-Nexus structures so each Pylon projects a wide warp-in field), falling back to
/// remaining legal grid points if the base is tight.
fn spread_pylon_sites_for_hall(
    hall: &Unit,
    world: &World,
    data: &UnitData,
    pylons: &[(f32, f32)],
) -> Vec<(f32, f32)> {
    let base_sites = home_sites(hall, world, data);
    let structures: Vec<(f32, f32)> = world
        .allies
        .values()
        .filter(|u| {
            u.health > 0.
                && u.kind != 59
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && data.units.get(&u.kind).is_some_and(|k| k.structure)
        })
        .map(|u| (u.x, u.y))
        .collect();
    let (mut open, mut fallback): (Vec<_>, Vec<_>) = base_sites.into_iter().partition(|&(x, y)| {
        pylons.iter().all(|&(px, py)| (x - px).hypot(y - py) >= 4.5)
            && structures
                .iter()
                .all(|&(sx, sy)| (x - sx).hypot(y - sy) >= 3.5)
    });
    open.append(&mut fallback);
    open
}

/// One producer per reservation slot. Production shares the command
/// scheduler with the local tactical groups and mining recovery.
pub fn proposals(
    plan: Option<&PurchasePlan<'_>>,
) -> Result<(Vec<ProductionSlot>, Vec<Candidate>), &'static str> {
    let mut slots = vec![];
    let mut external = vec![];
    for (slot, action) in plan.into_iter().flat_map(PurchasePlan::commands) {
        let Action::UnitCommand {
            ability,
            tags,
            target,
            queue: false,
        } = action
        else {
            return Err("invalid reservation");
        };
        slots.push(slot);
        external.push(Candidate {
            source: 1,
            intent: Intent::Production,
            ability,
            tags,
            target,
            value: 1,
            events: std::num::NonZeroU32::MIN,
        });
    }
    Ok((slots, external))
}

/// Scheduler proposal indices also include tactical orders. Resolve a
/// production receipt from the actual producing tag on the wire instead.
pub fn receipts(
    batch: &crate::scheduler::Batch,
    slots: &[ProductionSlot],
) -> Result<Vec<ProductionSlot>, &'static str> {
    let mut admitted = vec![];
    for (action, origin) in batch.actions().iter().zip(batch.origins()) {
        if !origin.is_some_and(|o| o.source == 1) {
            continue;
        }
        let Action::UnitCommand { tags, .. } = action else {
            return Err("unexpected production action");
        };
        for &tag in tags {
            let mut matches = slots.iter().filter(|s| s.producer.0 == tag);
            let slot = *matches.next().ok_or("unreserved producer")?;
            if matches.next().is_some() || admitted.contains(&slot) {
                return Err("ambiguous production receipt");
            }
            admitted.push(slot);
        }
    }
    Ok(admitted)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HallMorph {
    Orbital,
    PlanetaryFortress,
    Lair,
    Hive,
}

pub enum PurchasePlan<'a> {
    Research(Reservation<'a>, crate::world::Upgrade),
    Morph(Reservation<'a>, u32, HallMorph),
    Building(OpeningBuilding, BuildingReservation<'a>),
    Gas(GasReservation<'a>),
    Army(CombatReservation<'a>),
    Supply(SupplyReservation<'a>),
    Workers(WorkerReservation<'a>),
}

#[derive(Debug, PartialEq, Eq)]
pub enum Admission {
    Research(UpgradeId),
    Morph(ProducerTag, HallMorph),
    Workers(u32),
    Supply(ProducerTag),
    Building(OpeningBuilding),
    Gas { builder: ProducerTag, geyser: u64 },
    Army { producer: ProducerTag, kind: u32 },
}

impl PurchasePlan<'_> {
    pub fn commands(&self) -> Vec<(ProductionSlot, Action)> {
        match self {
            Self::Research(r, crate::world::Upgrade { ability, .. })
            | Self::Morph(r, ability, _) => {
                let slot = r.slots()[0];
                vec![(
                    slot,
                    Action::UnitCommand {
                        ability: *ability,
                        tags: vec![slot.producer.0],
                        target: crate::actions::Target::None,
                        queue: false,
                    },
                )]
            }
            Self::Army(r) => vec![(r.slot(), r.action())],
            Self::Gas(r) => vec![(r.slot(), r.action())],
            Self::Building(_, r) => vec![(r.slot(), r.action())],
            Self::Supply(r) => vec![(r.slot(), r.action())],
            Self::Workers(r) => r.commands().collect(),
        }
    }

    pub fn settle(self, slots: &[ProductionSlot]) -> Result<Option<Admission>, &'static str> {
        // Validate the scheduler receipt before updating the drill milestones.
        let single = |slot| match slots {
            [] => Ok(false),
            [only] if *only == slot => Ok(true),
            _ => Err("invalid production receipt"),
        };
        match self {
            Self::Research(r, upgrade) => {
                let accepted = single(r.slots()[0])?;
                r.commit(slots).map_err(|_| "invalid research receipt")?;
                Ok(accepted.then_some(Admission::Research(UpgradeId(upgrade.id))))
            }
            Self::Morph(r, _, kind) => {
                let slot = r.slots()[0];
                let accepted = single(slot)?;
                r.commit(slots).map_err(|_| "invalid hall morph receipt")?;
                Ok(accepted.then_some(Admission::Morph(slot.producer, kind)))
            }
            Self::Workers(r) => {
                r.commit(slots).map_err(|_| "invalid worker receipt")?;
                Ok((!slots.is_empty()).then_some(Admission::Workers(slots.len() as u32)))
            }
            Self::Army(r) => {
                let slot = r.slot();
                let accepted = single(slot)?;
                let kind = r.kind();
                r.commit(accepted);
                Ok(accepted.then_some(Admission::Army {
                    producer: slot.producer,
                    kind,
                }))
            }
            Self::Gas(r) => {
                let slot = r.slot();
                let accepted = single(slot)?;
                let geyser = r.geyser();
                r.commit(accepted);
                Ok(accepted.then_some(Admission::Gas {
                    builder: slot.producer,
                    geyser,
                }))
            }
            Self::Building(kind, r) => {
                let accepted = single(r.slot())?;
                r.commit(accepted);
                Ok(accepted.then_some(Admission::Building(kind)))
            }
            Self::Supply(r) => {
                let slot = r.slot();
                let accepted = single(slot)?;
                r.commit(accepted);
                Ok(accepted.then_some(Admission::Supply(slot.producer)))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn supply_placement_uses_a_stable_completed_hall_after_expanding() {
        for order in [[1, 2, 3, 4], [4, 3, 2, 1]] {
            let mut w = World::default();
            for tag in order {
                w.allies.insert(
                    tag,
                    Unit {
                        tag,
                        kind: 59,
                        progress: if tag == 1 { 0.5 } else { 1. },
                        health: 1000.,
                        x: tag as f32,
                        y: 9.,
                        ..Default::default()
                    },
                );
            }
            w.dead_units.push(2);
            assert_eq!(super::super::building::home_hall(&w).unwrap().tag, 3);
            w.dead_units.push(3);
            assert_eq!(super::super::building::home_hall(&w).unwrap().tag, 4);
        }
    }
    #[test]
    fn research_receipts_require_the_selected_producer_and_charge_once() {
        let pool = ProductionSlot {
            producer: ProducerTag(7),
            index: 0,
        };
        let upgrade = crate::world::Upgrade {
            id: 66,
            minerals: 100,
            gas: 100,
            ability: 1253,
        };
        let cost = Resources {
            minerals: 100,
            gas: 100,
            supply_halves: 0,
        };
        let mut ledger = ResourceLedger::new(cost, [pool], [], []);
        let purchase = Purchase {
            price: cost,
            count: 1,
            candidates: &[pool],
            claim: Claim::Producer,
            upgrade: Some(UpgradeId(66)),
        };
        for receipt in [
            vec![],
            vec![ProductionSlot {
                producer: ProducerTag(8),
                index: 0,
            }],
            vec![pool],
        ] {
            let plan = PurchasePlan::Research(ledger.reserve(purchase).unwrap(), upgrade);
            let (slots, orders) = proposals(Some(&plan)).unwrap();
            assert_eq!(slots, [pool]);
            assert_eq!(orders[0].intent, crate::arbitration::Intent::Production);
            assert_eq!(orders[0].ability, 1253);
            assert_eq!(orders[0].tags, [7]);
            let settled = plan.settle(&receipt);
            if receipt.is_empty() {
                assert_eq!(settled, Ok(None));
            } else if receipt[0] != pool {
                assert!(settled.is_err());
            } else {
                assert_eq!(settled, Ok(Some(Admission::Research(UpgradeId(66)))));
            }
        }
        assert_eq!(ledger.available(), Resources::default());
    }

    #[test]
    fn depot_does_not_take_the_factories_future_lab_site() {
        let hall = Unit {
            x: 33.5,
            y: 138.5,
            ..Default::default()
        };
        let mut world = World::default();
        let conflict = (36., 132.);
        assert!(home_sites(&hall, &world, &UnitData::default()).contains(&conflict));
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 27,
                x: 33.5,
                y: 131.5,
                progress: 0.8,
                health: 500.,
                ..Default::default()
            },
        );
        let sites = home_sites(&hall, &world, &UnitData::default());
        assert!(!sites.contains(&conflict));
        assert!(sites.contains(&(36., 133.)));
    }

    #[test]
    fn sites_avoid_the_mineral_line_and_stay_on_grid() {
        let mut w = World::default();
        w.neutral.insert(
            1,
            Unit {
                x: 15.5,
                y: 10.5,
                mineral_contents: 1500,
                ..Default::default()
            },
        );
        let sites = home_sites(
            &Unit {
                x: 10.5,
                y: 10.5,
                ..Default::default()
            },
            &w,
            &UnitData::default(),
        );
        assert!(sites.iter().any(|&(x, y)| (x - 10.5).hypot(y - 10.5) > 7.));
        assert!(sites.windows(2).all(|pair| {
            let distance = |(x, y): (f32, f32)| (x - 10.5).hypot(y - 10.5);
            distance(pair[0]) <= distance(pair[1])
        }));
        assert!(
            sites.iter().all(|&(x, y)| x.fract() == 0.
                && y.fract() == 0.
                && (x - 15.5).hypot(y - 10.5) > 5.)
        );
    }

    #[test]
    fn spread_pylon_sites_prioritize_open_warp_spacing_away_from_existing_pylons() {
        let hall = Unit {
            tag: 1,
            kind: 59,
            x: 30.5,
            y: 30.5,
            health: 1000.0,
            progress: 1.0,
            ..Default::default()
        };
        let mut world = World::default();
        world.allies.insert(1, hall.clone());
        let existing_pylon = (35.0_f32, 30.0_f32);
        let sites =
            spread_pylon_sites_for_hall(&hall, &world, &UnitData::default(), &[existing_pylon]);
        assert!(!sites.is_empty());
        let first = sites[0];
        assert!(
            (first.0 - existing_pylon.0).hypot(first.1 - existing_pylon.1) >= 4.5,
            "first spread Pylon candidate {first:?} must stay >= 4.5t from existing Pylon {existing_pylon:?}"
        );
    }
    #[test]
    fn receipts_match_the_producer_with_tactical_commands_in_front() {
        use crate::{
            actions::Target,
            arbitration::Intent,
            scheduler::{Candidate, Caps, Scheduler},
        };
        let mut engine = Scheduler::new(Caps {
            apm: 100.,
            epm: 100.,
            burst_apm: 100.,
        })
        .unwrap();
        let candidate = |source, tag| Candidate {
            source,
            intent: Intent::Routine,
            tags: vec![tag],
            ability: 16,
            target: Target::Point { x: 1., y: 2. },
            value: 1,
            events: std::num::NonZeroU32::MIN,
        };
        let batch = engine
            .schedule(
                4,
                &[candidate(2, 9), candidate(1, 7)],
                &[7, 9].into(),
                &Default::default(),
                None,
            )
            .unwrap();
        let slot = ProductionSlot {
            producer: ProducerTag(7),
            index: 0,
        };
        assert_eq!(receipts(&batch, &[slot]).unwrap(), vec![slot]);
        assert!(receipts(&batch, &[]).is_err());
        assert!(receipts(&batch, &[slot, slot]).is_err());
    }
}

#[cfg(test)]
mod admission_tests {
    use super::*;
    use crate::world::{UnitData, UnitType};

    #[test]
    fn combat_requires_the_exact_reserved_producer_and_refunds_omissions() {
        let mut world = World::default();
        world.allies.insert(
            7,
            Unit {
                tag: 7,
                kind: 21,
                progress: 1.,
                health: 100.,
                ..Default::default()
            },
        );
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                ability: 560,
                mineral_cost: 50,
                food_required: 1.,
                ..Default::default()
            },
        );
        let plan = CombatProduction::observe(&world, &data, WorkerRace::Terran).unwrap();
        let price = plan.price();
        let mut ledger = ResourceLedger::new(price, plan.open_slots(), [], []);
        let expected = ProductionSlot {
            producer: ProducerTag(7),
            index: 0,
        };
        let wrong = ProductionSlot {
            producer: ProducerTag(8),
            ..expected
        };
        for invalid in [&[wrong][..], &[expected, expected][..]] {
            let r = PurchasePlan::Army(plan.reserve(&mut ledger).unwrap());
            assert!(r.settle(invalid).is_err());
            assert_eq!(ledger.available(), price);
        }
        let r = PurchasePlan::Army(plan.reserve(&mut ledger).unwrap());
        assert_eq!(r.settle(&[]), Ok(None));
        assert_eq!(ledger.available(), price);
        let r = PurchasePlan::Army(plan.reserve(&mut ledger).unwrap());
        assert_eq!(
            r.settle(&[expected]),
            Ok(Some(Admission::Army {
                producer: expected.producer,
                kind: 48
            }))
        );
        assert_eq!(ledger.available(), Resources::default());
    }
}

#[test]
fn supply_uses_the_combined_remaining_cost_in_half_units() {
    let free = |supply_halves| Resources {
        supply_halves,
        ..Default::default()
    };
    assert!(needs_supply(free(0), 4));
    assert!(needs_supply(free(1), 2));
    assert!(!needs_supply(free(2), 2));
    assert!(needs_supply(free(4), 5));
    assert!(!needs_supply(free(4), 4));
    assert!(!needs_supply(free(6), 5));
}
