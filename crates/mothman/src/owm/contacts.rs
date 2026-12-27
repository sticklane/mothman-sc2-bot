//! Visible military contacts and retained combat investment.

use super::{OwmObservation, OwmVisibleArmy};
use crate::world::{UnitData, World};
use std::collections::{HashMap, HashSet};

const LOOPS_PER_SECOND: f64 = 22.4;
const MAX_RETAINED_AGE_LOOPS: u32 = 2464;

/// Age is measured from the most recent direct sighting in this match.
pub fn keep_contact(age: u32, limit: u32, dead: bool) -> bool {
    !dead && age <= limit
}

#[derive(Clone, Copy, Debug)]
struct RetainedCombat {
    last_seen_tick: u32,
    air_attacker: Option<u32>,
    minerals: u32,
    gas: u32,
}

#[derive(Clone, Debug, Default, serde::Serialize)]
pub struct OwmContactHistory {
    last_observed_tick: Option<u32>,
    last_contact_tick: Option<u32>,
    current: OwmVisibleArmy,
    #[serde(skip)]
    retained: HashMap<u64, RetainedCombat>,
    #[serde(skip)]
    air_tech: HashMap<u32, u32>,
    #[serde(skip)]
    dead: HashSet<u64>,
}

impl OwmContactHistory {
    pub fn observe(&mut self, world: &World, data: &UnitData) {
        if self
            .last_observed_tick
            .is_some_and(|tick| world.tick < tick)
        {
            *self = Self::default();
        }
        self.last_observed_tick = Some(world.tick);
        self.dead.extend(world.dead_units.iter().copied());
        self.air_tech
            .retain(|_, tick| world.tick - *tick <= MAX_RETAINED_AGE_LOOPS);
        self.retained.retain(|tag, unit| {
            keep_contact(
                world.tick - unit.last_seen_tick,
                MAX_RETAINED_AGE_LOOPS,
                self.dead.contains(tag),
            )
        });
        let (army, military) = OwmVisibleArmy::scan(world, data, &self.dead, |tag, cost| {
            if let Some((minerals, gas)) = cost {
                let unit = &world.enemies[&tag];
                let air_attacker = crate::perception::air_attacker(unit, data).then_some(unit.kind);
                if let Some(kind) = air_attacker {
                    self.air_tech.insert(kind, world.tick);
                }
                self.retained.insert(
                    tag,
                    RetainedCombat {
                        last_seen_tick: world.tick,
                        air_attacker,
                        minerals,
                        gas,
                    },
                );
            } else {
                self.retained.remove(&tag);
            }
        });
        self.current = army;
        if military {
            self.last_contact_tick = Some(world.tick);
        }
    }

    /// Type and listed cost per known ground-attacking aircraft. Use
    /// the same death and fog expiry rules as total army investment.
    pub fn retained_air_attackers(&self) -> impl Iterator<Item = (u32, u32)> + '_ {
        self.retained
            .values()
            .filter_map(|u| Some((u.air_attacker?, u.minerals.saturating_add(u.gas))))
    }

    /// A destroyed aircraft still tells us what the opponent can produce.
    /// Keep that evidence separate from the cost of surviving attackers.
    pub fn recent_air_types(&self) -> impl Iterator<Item = u32> + '_ {
        self.air_tech.keys().copied()
    }

    pub fn current(&self) -> OwmVisibleArmy {
        self.current
    }

    /// Sum the visible and fogged combat investment once per retained tag.
    pub fn retained_weighted(&self) -> f64 {
        let (minerals, gas) = self.retained.values().fold((0_u64, 0_u64), |(m, g), unit| {
            (m + u64::from(unit.minerals), g + u64::from(unit.gas))
        });
        minerals as f64 + (1.5 * gas as f64).round_ties_even()
    }

    /// Goal features use minerals plus gas. Preserve one entry per contact,
    /// including visible units, until a death or memory expiry removes it.
    pub fn retained_unweighted(&self) -> f64 {
        self.retained
            .values()
            .map(|u| u64::from(u.minerals) + u64::from(u.gas))
            .sum::<u64>() as f64
    }

    /// Count remembered combat tags absent from this observation. Price
    /// differences alone cannot identify missing enemies.
    pub fn unseen_count(&self) -> usize {
        self.retained
            .values()
            .filter(|u| Some(u.last_seen_tick) != self.last_observed_tick)
            .count()
    }

    pub fn last_contact_tick(&self) -> Option<u32> {
        self.last_contact_tick
    }

    pub fn staleness_seconds(&self) -> Option<f64> {
        let loops = self.last_observed_tick? - self.last_contact_tick?;
        Some(f64::from(loops) / LOOPS_PER_SECOND)
    }

    /// Fill the contact feature only for the corresponding observed frame.
    /// Racket uses match elapsed time before the first contact.
    pub fn apply_to(&self, observation: &mut OwmObservation) {
        if self.last_observed_tick == Some(observation.game_loop) {
            self.current.apply_visible_to(observation);
            observation.retained_weighted_army = observation
                .retained_weighted_army
                .max(self.retained_weighted());
            let loops = observation.game_loop - self.last_contact_tick.unwrap_or(0);
            observation.contact_staleness_seconds = f64::from(loops) / LOOPS_PER_SECOND;
        }
    }
}
