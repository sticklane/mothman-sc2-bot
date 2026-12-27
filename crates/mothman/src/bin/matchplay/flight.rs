//! Keep an exposed Terran hall above a ground attack and restore its mining site.
use super::{
    SUPPORT, clear_pad,
    natural::{BASE_RADIUS, CONFIRM_LOOPS, losing_site},
};
use mothman::{
    actions::{Action, Target},
    arbitration::Intent,
    perception::{enemy_visible, ground_range, town_hall},
    scheduler::Candidate,
    transport::game::LocalGame,
    world::{Unit, UnitData, World},
};
use std::{collections::BTreeMap, error::Error, num::NonZeroU32};

const LIFT: u32 = 3679;
const LAND: u32 = 3678;
type Point = (f32, f32);

#[derive(Default)]
pub(super) struct Rescue {
    damage: BTreeMap<u64, u32>,
    // Own only accepted lifts. Each hall keeps its original mineral line.
    pads: BTreeMap<u64, Point>,
}

pub fn may_lift(idle: bool, hit: bool, backup: bool, losing: bool, anti_air: bool) -> bool {
    idle && hit && backup && losing && !anti_air
}

fn threatened(world: &World, data: &UnitData, pad: Point, airborne: bool) -> bool {
    world.enemies.values().any(|e| {
        if e.health <= 0.
            || e.hallucination
            || world.dead_units.contains(&e.tag)
            || !enemy_visible(world, e)
        {
            return false;
        }
        let distance = (pad.0 - e.x).hypot(pad.1 - e.y);
        let Some(k) = data.units.get(&e.kind) else {
            return distance <= BASE_RADIUS;
        };
        // A garrison can shoot without exposing a weapon profile.
        if e.kind == 24 && distance <= BASE_RADIUS {
            return true;
        }
        let reach = if airborne {
            k.air_range
        } else {
            ground_range(e, k)
        };
        reach > 0. && distance <= BASE_RADIUS.max(reach + e.radius + clear_pad::HALL_HALF)
    })
}

impl Rescue {
    pub(super) fn accepted(&mut self, world: &World, action: &Action) {
        if let Action::UnitCommand {
            ability: 417 | 1522 | LIFT,
            tags,
            ..
        } = action
            && let [tag] = tags.as_slice()
            && let Some(hall) = world.allies.get(tag)
        {
            self.pads.insert(*tag, (hall.x, hall.y));
            self.damage.remove(tag);
        }
    }

    fn observe(&mut self, world: &World, before: &World) {
        self.pads.retain(|tag, _| {
            world.allies.get(tag).is_some_and(|u| {
                u.health > 0.
                    && !world.dead_units.contains(tag)
                    && (matches!(u.kind, 36 | 134)
                        || u.orders
                            .first()
                            .is_some_and(|o| matches!(o.ability, 417 | 1522 | LIFT)))
            })
        });
        self.damage
            .retain(|_, t| world.tick.saturating_sub(*t) <= CONFIRM_LOOPS);
        for h in world.allies.values().filter(|h| matches!(h.kind, 18 | 132)) {
            if before
                .allies
                .get(&h.tag)
                .is_some_and(|old| old.health > h.health)
            {
                self.damage.insert(h.tag, world.tick);
            }
        }
    }

    fn endangered<'a>(&self, world: &'a World, data: &UnitData) -> Option<&'a Unit> {
        if self.damage.is_empty() {
            return None;
        }
        let halls = || {
            world.allies.values().filter(|u| {
                town_hall(u, world) && u.progress >= 1. && !self.pads.contains_key(&u.tag)
            })
        };
        let backup = halls().nth(1).is_some();
        // A new SCV counts as assigned even when every other worker has
        // evacuated. Use the combat estimate instead of an empty-line test.
        halls()
            .filter(|h| matches!(h.kind, 18 | 132))
            .filter(|h| {
                let hit = self.damage.contains_key(&h.tag);
                may_lift(
                    h.orders.is_empty(),
                    hit,
                    backup,
                    hit && losing_site(world, data, h, 0.),
                    threatened(world, data, (h.x, h.y), true),
                )
            })
            .min_by(|a, b| a.health.total_cmp(&b.health).then(a.tag.cmp(&b.tag)))
    }

    pub(super) fn propose(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        before: &World,
        data: &UnitData,
        out: &mut Vec<Candidate>,
    ) -> Result<(), Box<dyn Error>> {
        self.observe(world, before);
        let (hall, specific, generic, target) = if let Some(h) = self.endangered(world, data) {
            (h, if h.kind == 18 { 417 } else { 1522 }, LIFT, Target::None)
        } else if let Some((h, &(x, y))) = self.pads.iter().find_map(|(tag, pad)| {
            let u = world.allies.get(tag)?;
            (u.flying
                && matches!(u.kind, 36 | 134)
                && u.orders.is_empty()
                && !threatened(world, data, *pad, false))
            .then_some((u, pad))
        }) {
            (
                h,
                if h.kind == 36 { 419 } else { 1524 },
                LAND,
                Target::Point { x, y },
            )
        } else {
            return Ok(());
        };
        let ready = game.available_abilities(&[hall.tag], false)?;
        let Some(ability) = [specific, generic]
            .into_iter()
            .find(|id| ready.get(&hall.tag).is_some_and(|s| s.contains(id)))
        else {
            return Ok(());
        };
        if let Target::Point { x, y } = target
            && !game.placements(specific, hall.tag, &[(x, y)])?[0]
        {
            return clear_pad::propose(
                world,
                data,
                (x, y),
                false,
                |tag, sites| game.path_distances(tag, sites),
                out,
            );
        }
        // Rescue outranks a new purchase on the same tag. Only the
        // scheduler's actual production receipts charge the ledger.
        out.push(Candidate {
            source: SUPPORT,
            intent: Intent::Escape,
            ability,
            target,
            tags: vec![hall.tag],
            value: 2,
            events: NonZeroU32::MIN,
        });
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, UnitType};

    fn raid() -> (World, UnitData) {
        let mut world = World {
            tick: 40,
            ..Default::default()
        };
        let mut data = UnitData::default();
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            y: 20.,
            progress: 1.,
            health: 100.,
            health_max: 1500.,
            radius: 0.5,
            ..Unit::default()
        };
        world.allies.insert(1, unit(1, 18, 20.));
        world.allies.insert(2, unit(2, 132, 60.));
        world.enemies.insert(3, unit(3, 49, 24.));
        data.units.insert(
            49,
            UnitType {
                ground_range: 5.,
                ..Default::default()
            },
        );
        (world, data)
    }

    #[test]
    fn lift_only_an_idle_losing_hall_after_recent_damage() {
        let (mut w, mut data) = raid();
        let mut r = Rescue::default();
        let mut before = w.clone();
        before.tick -= 4;
        before.allies.get_mut(&1).unwrap().health += 20.;
        assert!(r.endangered(&w, &data).is_none());
        r.observe(&w, &before);
        w.allies.get_mut(&1).unwrap().assigned_harvesters = 1;
        for kind in [18, 132, 130] {
            w.allies.get_mut(&1).unwrap().kind = kind;
            assert_eq!(r.endangered(&w, &data).is_some(), kind != 130);
        }
        let hall = w.allies.get_mut(&1).unwrap();
        hall.kind = 18;
        hall.orders.push(Order {
            ability: 524,
            ..Default::default()
        });
        assert!(r.endangered(&w, &data).is_none());
        w.allies.get_mut(&1).unwrap().orders.clear();
        w.allies.get_mut(&2).unwrap().progress = 0.5;
        assert!(r.endangered(&w, &data).is_none());
        w.allies.get_mut(&2).unwrap().progress = 1.;
        data.units.get_mut(&49).unwrap().air_range = 5.;
        assert!(r.endangered(&w, &data).is_none());
        data.units.get_mut(&49).unwrap().air_range = 0.;
        w.enemies.get_mut(&3).unwrap().x = 30.;
        assert!(r.endangered(&w, &data).is_none());
        w.enemies.get_mut(&3).unwrap().x = 24.;
        w.tick += CONFIRM_LOOPS + 4;
        r.observe(&w, &w);
        assert!(r.endangered(&w, &data).is_none());
    }

    #[test]
    fn keep_the_landing_pad_only_for_our_own_flight() {
        let (mut w, data) = raid();
        let mut r = Rescue::default();
        let pad = (20., 20.);
        assert!(!threatened(&w, &data, pad, true));
        assert!(threatened(&w, &data, pad, false));
        for (ground, air, ability) in [(18, 36, 417), (132, 134, 1522), (18, 36, LIFT)] {
            w.allies.get_mut(&1).unwrap().kind = ground;
            let cmd = Action::UnitCommand {
                tags: vec![1],
                ability,
                queue: false,
                target: Target::None,
            };
            r.accepted(&w, &cmd);
            let before = w.clone();
            let h = w.allies.get_mut(&1).unwrap();
            h.kind = air;
            h.flying = true;
            r.observe(&w, &before);
            assert_eq!(r.pads.get(&1), Some(&pad));
            r.observe(&before, &w);
            assert!(r.pads.is_empty());
            w = before;
        }
        w.dead_units.push(3);
        assert!(!threatened(&w, &data, pad, false));
    }
}
