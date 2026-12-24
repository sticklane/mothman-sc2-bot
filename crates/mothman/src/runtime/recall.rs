//! SC2 clears passenger orders without exposing a Recall buff. An idle
//! passenger cannot accept a fresh order during transit or arrival stun.
use super::{Primary, Target, UnitData, World};
use std::collections::HashSet;

use crate::world::recall::{COOLDOWN, NEXUS_RECALL, RADIUS, RELEASE, WINDUP};

#[derive(Default)]
pub(super) struct Transit {
    cast: Option<(u32, f32, f32)>,
    passengers: HashSet<u64>,
    checked: bool,
}

impl Transit {
    pub fn ready(&self, tick: u32) -> bool {
        self.cast
            .is_none_or(|(start, _, _)| tick.saturating_sub(start) >= COOLDOWN)
    }

    pub fn accepted(&mut self, primary: Primary) {
        if let (NEXUS_RECALL, Target::Point { x, y }) = (primary.ability, primary.target) {
            self.cast = Some((primary.tick, x, y));
            self.checked = false;
            self.passengers.clear();
        }
    }

    pub fn observe(&mut self, world: &World, data: &UnitData) {
        let Some((start, x, y)) = self.cast else {
            return;
        };
        let age = world.tick.saturating_sub(start);
        if age >= RELEASE {
            self.passengers.clear();
        }
        // Let the game resolve the cast before checking membership. A
        // moving Probe may enter or leave the disc on the casting step.
        if !self.checked && age > 0 && age < WINDUP {
            self.checked = true;
            self.passengers.extend(
                world
                    .allies
                    .values()
                    .filter(|u| {
                        u.orders.is_empty()
                            && data.units.get(&u.kind).is_some_and(|k| {
                                // A passenger at the rim can drift outside the
                                // disc between the command and the next sample.
                                let drift = k.movement_speed * age as f32 / 16.;
                                !k.structure
                                    && (u.x - x).hypot(u.y - y) <= RADIUS + u.radius + drift
                            })
                    })
                    .map(|u| u.tag),
            );
        }
    }

    pub fn holds(&self, tag: u64) -> bool {
        self.passengers.contains(&tag)
    }
}
