//! Independent spectator camera tour over the current player observation.

use crate::world::{Unit, World};
use std::collections::{HashSet, VecDeque};

const HALF_VIEW_WIDTH: f32 = 12.0;
const HALF_VIEW_HEIGHT: f32 = 9.0;

pub struct CameraTour {
    pending: VecDeque<Contact>,
    last_tick: Option<u32>,
    min_interval_loops: u32,
}

impl Default for CameraTour {
    fn default() -> Self {
        Self::with_min_interval(Self::DEFAULT_MIN_INTERVAL_LOOPS)
    }
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Side {
    Owned,
    Enemy,
}

#[derive(Clone, Copy)]
struct Contact {
    tag: u64,
    side: Side,
}

impl CameraTour {
    /// Minimum game loops between camera moves (~112 Cam/m at 4-loop cadence,
    /// ~134 Cam/m at 2-loop cadence, aligned with pro camera pace).
    pub const DEFAULT_MIN_INTERVAL_LOOPS: u32 = 10;

    pub fn with_min_interval(min_interval_loops: u32) -> Self {
        Self {
            pending: VecDeque::new(),
            last_tick: None,
            min_interval_loops: min_interval_loops.max(1),
        }
    }

    /// Visit one owned hall or field anchor per tour cadence interval. Coverage of
    /// nearby field units counts for the current tour; every owned hall gets its own visit.
    pub fn step(&mut self, world: &World) -> Option<(f32, f32, f32)> {
        if let Some(previous) = self.last_tick {
            if previous > world.tick {
                self.pending.clear();
            } else if world.tick.saturating_sub(previous) < self.min_interval_loops {
                return None;
            }
        }
        self.last_tick = Some(world.tick);
        let dead: HashSet<_> = world.dead_units.iter().copied().collect();
        let resolve = |contact: Contact| {
            let unit = match contact.side {
                Side::Owned => world.allies.get(&contact.tag),
                Side::Enemy => world
                    .enemies
                    .get(&contact.tag)
                    .filter(|unit| unit.cloak != 1),
            }?;
            (contact.tag != 0
                && unit.tag == contact.tag
                && unit.x.is_finite()
                && unit.y.is_finite()
                && unit.health > 0.0
                && !dead.contains(&contact.tag))
            .then_some(unit)
        };
        while self
            .pending
            .front()
            .is_some_and(|&contact| resolve(contact).is_none())
        {
            self.pending.pop_front();
        }
        if self.pending.is_empty() {
            let mut live: Vec<_> = [(Side::Owned, &world.allies), (Side::Enemy, &world.enemies)]
                .into_iter()
                .flat_map(|(side, units)| units.keys().map(move |&tag| Contact { tag, side }))
                .filter_map(|contact| {
                    resolve(contact).map(|unit| (contact, is_owned_hall(contact, unit)))
                })
                .collect();
            live.sort_unstable_by_key(|(contact, hall)| (!hall, contact.tag, contact.side));
            self.pending
                .extend(live.into_iter().map(|(contact, _)| contact));
        }
        let focus = resolve(self.pending.pop_front()?)?;
        self.pending.retain(|&contact| {
            resolve(contact).is_some_and(|unit| {
                is_owned_hall(contact, unit)
                    || (focus.x - unit.x).abs() > HALF_VIEW_WIDTH
                    || (focus.y - unit.y).abs() > HALF_VIEW_HEIGHT
            })
        });
        Some((focus.x, focus.y, 0.0))
    }
}

fn is_owned_hall(contact: Contact, unit: &Unit) -> bool {
    // Nexus, Hatchery/Lair/Hive, Command Center/Orbital in both forms, Planetary.
    contact.side == Side::Owned
        && matches!(unit.kind, 59 | 86 | 100 | 101 | 18 | 36 | 132 | 134 | 130)
}
