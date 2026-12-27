//! Keep an exposed Terran hall above a ground attack and restore its mining site.
use super::{
    SUPPORT, clear_pad,
    natural::{BASE_RADIUS, CONFIRM_LOOPS, losing_site},
};
use mothman::{
    actions::{Action, Target},
    arbitration::Intent,
    perception::{enemy_visible, ground_range, lifted_hall, town_hall},
    scheduler::Candidate,
    transport::game::LocalGame,
    world::{Unit, UnitData, World},
};
use std::{
    collections::{BTreeMap, HashMap},
    error::Error,
    num::NonZeroU32,
};

const LIFT: u32 = 3679;
const LAND: u32 = 3678;
type Point = (f32, f32);

struct Pad {
    position: Point,
    retry_after: u32,
}

#[derive(Default)]
pub(super) struct Rescue {
    damage: BTreeMap<u64, u32>,
    // Own only accepted lifts. Each hall keeps its original mineral line.
    pads: BTreeMap<u64, Pad>,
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
            self.pads.insert(
                *tag,
                Pad {
                    position: (hall.x, hall.y),
                    retry_after: 0,
                },
            );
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

    fn landing_halls<'a>(&self, world: &'a World, data: &UnitData) -> Vec<&'a Unit> {
        self.pads
            .iter()
            .filter_map(|(tag, pad)| {
                let hall = world.allies.get(tag)?;
                (world.tick >= pad.retry_after
                    && lifted_hall(hall, world)
                    && hall.orders.is_empty()
                    && !threatened(world, data, pad.position, false))
                .then_some(hall)
            })
            .collect()
    }

    fn landing<E>(
        &mut self,
        halls: Vec<&Unit>,
        tick: u32,
        ready: &HashMap<u64, Vec<u32>>,
        mut placement: impl FnMut(u32, u64, Point) -> Result<bool, E>,
        blocked: &mut Vec<(u64, Point)>,
    ) -> Result<Option<Candidate>, E> {
        for hall in halls {
            let pad = self.pads.get_mut(&hall.tag).expect("tracked landing hall");
            let specific = if hall.kind == 36 { 419 } else { 1524 };
            if let Some(ability) = available(ready, hall.tag, specific, LAND) {
                if placement(specific, hall.tag, pad.position)? {
                    let (x, y) = pad.position;
                    return Ok(Some(rescue_candidate(
                        hall.tag,
                        ability,
                        Target::Point { x, y },
                    )));
                }
                blocked.push((hall.tag, pad.position));
            }
            pad.retry_after = tick.saturating_add(CONFIRM_LOOPS);
        }
        Ok(None)
    }

    pub(super) fn propose(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        before: &World,
        data: &UnitData,
        out: &mut Vec<Candidate>,
    ) -> Result<Option<u64>, Box<dyn Error>> {
        self.observe(world, before);
        if let Some(hall) = self.endangered(world, data) {
            let specific = if hall.kind == 18 { 417 } else { 1522 };
            let ready = game.available_abilities(&[hall.tag], false)?;
            if let Some(ability) = available(&ready, hall.tag, specific, LIFT) {
                out.push(rescue_candidate(hall.tag, ability, Target::None));
                return Ok(Some(hall.tag));
            }
            return Ok(None);
        }

        let halls = self.landing_halls(world, data);
        if halls.is_empty() {
            return Ok(None);
        }
        let tags: Vec<_> = halls.iter().map(|hall| hall.tag).collect();
        let ready = game.available_abilities(&tags, false)?;
        let mut blocked = Vec::new();
        if let Some(candidate) = self.landing(
            halls,
            world.tick,
            &ready,
            |ability, tag, pad| {
                Ok::<_, Box<dyn Error>>(
                    !clear_pad::occupied(world, data, pad)
                        && game.placements(ability, tag, &[pad])?[0],
                )
            },
            &mut blocked,
        )? {
            out.push(candidate);
            return Ok(None);
        }

        let before_clear = out.len();
        for (tag, pad) in blocked {
            clear_pad::propose(
                world,
                data,
                pad,
                false,
                |tag, sites| game.path_distances(tag, sites),
                out,
            )?;
            if out.len() > before_clear {
                self.pads
                    .get_mut(&tag)
                    .expect("tracked landing hall")
                    .retry_after = 0;
                break;
            }
        }
        Ok(None)
    }
}

fn available(ready: &HashMap<u64, Vec<u32>>, tag: u64, specific: u32, generic: u32) -> Option<u32> {
    let abilities = ready.get(&tag)?;
    [specific, generic]
        .into_iter()
        .find(|id| abilities.contains(id))
}

fn rescue_candidate(tag: u64, ability: u32, target: Target) -> Candidate {
    // Rescue outranks a new purchase on the same tag. Only the
    // scheduler's actual production receipts charge the ledger.
    Candidate {
        source: SUPPORT,
        intent: Intent::Escape,
        ability,
        target,
        tags: vec![tag],
        value: 2,
        events: NonZeroU32::MIN,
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
    fn blocked_or_unavailable_pad_does_not_hold_a_second_hall() {
        let (mut world, data) = raid();
        world.enemies.clear();
        for (tag, kind) in [(1, 36), (2, 134)] {
            let hall = world.allies.get_mut(&tag).unwrap();
            hall.kind = kind;
            hall.flying = true;
        }

        for first_ready in [false, true] {
            let mut rescue = Rescue::default();
            for (tag, hall) in &world.allies {
                rescue.pads.insert(
                    *tag,
                    Pad {
                        position: (hall.x, hall.y),
                        retry_after: 0,
                    },
                );
            }

            let mut ready = HashMap::from([(2, vec![LAND])]);
            if first_ready {
                ready.insert(1, vec![419]);
            }
            let mut checked = Vec::new();
            let mut blocked = Vec::new();
            let candidate = rescue
                .landing(
                    rescue.landing_halls(&world, &data),
                    world.tick,
                    &ready,
                    |ability, tag, _| {
                        checked.push((tag, ability));
                        Ok::<_, ()>(tag == 2)
                    },
                    &mut blocked,
                )
                .unwrap()
                .unwrap();
            assert_eq!(candidate.tags, [2]);
            assert_eq!(candidate.ability, LAND);
            assert_eq!(candidate.target, Target::Point { x: 60., y: 20. });
            if first_ready {
                assert_eq!(checked, [(1, 419), (2, 1524)]);
                assert_eq!(blocked, [(1, (20., 20.))]);
            } else {
                assert_eq!(checked, [(2, 1524)]);
                assert!(blocked.is_empty());
            }

            let mut next = world.clone();
            next.tick += 1;
            assert_eq!(rescue.landing_halls(&next, &data)[0].tag, 2);
            next.tick = world.tick + CONFIRM_LOOPS;
            assert_eq!(rescue.landing_halls(&next, &data)[0].tag, 1);
        }
    }

    #[test]
    fn ground_only_workers_cannot_cover_a_hall_against_an_air_raid() {
        let (mut world, mut data) = raid();
        let mut rescue = Rescue::default();
        rescue.damage.insert(1, world.tick);
        let mut miner = world.allies[&1].clone();
        miner.tag = 4;
        miner.kind = 45;
        world.allies.insert(4, miner);
        data.units
            .entry(45)
            .or_default()
            .weapons
            .push(mothman::world::Weapon {
                target_type: 1,
                ..Default::default()
            });
        // Unknown damage estimates stay inconclusive when the target
        // can be hit. Transfer the same threat to the air.
        assert!(rescue.endangered(&world, &data).is_none());
        world.enemies.get_mut(&3).unwrap().flying = true;
        assert_eq!(rescue.endangered(&world, &data).unwrap().tag, 1);
        for target in [2, 3] {
            data.units.get_mut(&45).unwrap().weapons[0].target_type = target;
            assert!(rescue.endangered(&world, &data).is_none());
        }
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
            assert_eq!(r.pads.get(&1).map(|pad| pad.position), Some(pad));
            r.observe(&before, &w);
            assert!(r.pads.is_empty());
            w = before;
        }
        w.dead_units.push(3);
        assert!(!threatened(&w, &data, pad, false));
    }
}
