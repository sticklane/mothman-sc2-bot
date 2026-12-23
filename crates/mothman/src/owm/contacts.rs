//! Age of the last player-visible military contact.

use super::{OwmObservation, OwmVisibleArmy};
use crate::world::{UnitData, World};

const LOOPS_PER_SECOND: f64 = 22.4;

#[derive(Clone, Debug, Default, serde::Serialize)]
pub struct OwmContactHistory {
    last_observed_tick: Option<u32>,
    last_contact_tick: Option<u32>,
    current: OwmVisibleArmy,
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
        let (army, military) = OwmVisibleArmy::scan(world, data);
        self.current = army;
        if military {
            self.last_contact_tick = Some(world.tick);
        }
    }

    pub fn current(&self) -> OwmVisibleArmy {
        self.current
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
            self.current.apply_to(observation);
            let loops = observation.game_loop - self.last_contact_tick.unwrap_or(0);
            observation.contact_staleness_seconds = f64::from(loops) / LOOPS_PER_SECOND;
        }
    }
}
