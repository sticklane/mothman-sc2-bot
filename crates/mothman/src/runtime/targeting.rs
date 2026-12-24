//! SC2 can report the new movement type while a unit still accepts
//! attacks as its prior type. Do not change what the bot sees or discard
//! the threat. Share the restriction only for direct attacks.
use super::{ActionResult, Candidate, HashMap, Primary, Target, UnitData, World};
use crate::perception::{enemy_visible, ground_range};
use crate::world::Unit;

// A stationary landing rejected ground fire through loop 24 and
// allowed it at loop 28. A server error on its own gets one second.
const LANDING_LOOPS: u32 = 24;
const RETRY_LOOPS: u32 = 22;

// SC2 can report the ground type before horizontal deceleration ends.
// Always measure from the same landing point, never from the last step.
fn within_footprint(u: &Unit, x: f32, y: f32) -> bool {
    (u.x - x).hypot(u.y - y) <= u.radius
}

struct Window {
    tick: u32,
    requires_air: bool,
    anchor: Option<(u32, f32, f32)>,
}

#[derive(Default)]
pub(super) struct Restrictions(HashMap<u64, Window>);

impl Restrictions {
    pub fn transitions(&mut self, previous: &World, now: &World) {
        if now.tick.checked_sub(previous.tick) != Some(4) {
            return;
        }
        for (&tag, u) in &now.enemies {
            if let Some(old) = previous.enemies.get(&tag)
                && old.flying
                && !u.flying
                // Buildings can land before changing type.
                && (old.kind == u.kind || within_footprint(u, old.x, old.y))
                && old.health > 0.
                && enemy_visible(previous, old)
                && enemy_visible(now, u)
            {
                self.0.insert(
                    tag,
                    Window {
                        tick: now.tick,
                        requires_air: true,
                        anchor: Some((u.kind, u.x, u.y)),
                    },
                );
            }
        }
    }
    pub fn observe(&mut self, world: &World) {
        self.0.retain(|tag, window| {
            let Some(u) = world.enemies.get(tag) else {
                return false;
            };
            if u.health <= 0. || !enemy_visible(world, u) || world.dead_units.contains(tag) {
                return false;
            }
            let Some(age) = world.tick.checked_sub(window.tick) else {
                return false;
            };
            if let Some((kind, x, y)) = window.anchor {
                age <= LANDING_LOOPS && kind == u.kind && within_footprint(u, x, y)
            } else {
                age <= RETRY_LOOPS
            }
        });
    }
    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
    pub fn record(&mut self, order: Primary, result: ActionResult) {
        if let (23 | 3674, Target::Unit(tag)) = (order.ability, order.target) {
            let requires_air = match result.0 {
                112 | 113 => true,  // Cannot target air or requires ground.
                111 | 114 => false, // Requires air or cannot target ground.
                _ => return,
            };
            self.0.insert(
                tag,
                Window {
                    tick: order.tick,
                    requires_air,
                    anchor: None,
                },
            );
        }
    }
    pub fn requires(&self, c: &Candidate) -> Option<bool> {
        let (23 | 3674, Target::Unit(tag)) = (c.ability, c.target) else {
            return None;
        };
        self.0.get(&tag).map(|v| v.requires_air)
    }
}

pub(super) fn can_hit(world: &World, data: &UnitData, tag: u64, air: bool) -> bool {
    let Some(unit) = world.allies.get(&tag) else {
        return false;
    };
    data.units.get(&unit.kind).is_none_or(|k| {
        if air {
            k.air_range > 0.
        } else {
            ground_range(unit, k) > 0.
        }
    })
}
