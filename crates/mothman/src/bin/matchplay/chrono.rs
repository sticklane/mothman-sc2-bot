//! Boost only an observed training order that the opening plan requested.
use mothman::{
    actions::{Action, Target},
    arbitration::Intent,
    scheduler::Candidate,
    world::{Unit, World},
};
use serde::Serialize;
use std::{collections::BTreeMap, num::NonZeroU32};

const NEXUS: u32 = 59;
const GATEWAY: u32 = 62;
// SC2 4.10 ChronoBoostEnergyCost and its visible target buff.
pub(super) const BOOST: u32 = 3755;
const BUFF: u32 = 281;
const ENERGY: f32 = 50.;

// Budget arbitration can still decline a proposal. Only a positive
// acknowledgement consumes the request, never the proposal itself.
pub fn may_boost(training: bool, powered: bool, buffed: bool, pending: bool) -> bool {
    training && powered && !buffed && !pending
}

#[derive(Serialize)]
pub struct Cast {
    tick: u32,
    nexus: u64,
    producer: u64,
    buff_tick: Option<u32>,
}

#[derive(Default)]
pub struct Chrono {
    requested: BTreeMap<u64, u32>,
    pub casts: Vec<Cast>,
}

fn ready(world: &World, unit: &Unit) -> bool {
    unit.tag != 0
        && unit.health > 0.
        && unit.progress >= 1.
        && !unit.flying
        && !unit.hallucination
        && !world.dead_units.contains(&unit.tag)
}

impl Chrono {
    pub fn request(&mut self, producer: u64, train: u32) {
        self.requested.insert(producer, train);
    }

    pub fn propose(&mut self, world: &World, external: &mut Vec<Candidate>) {
        for cast in &mut self.casts {
            if cast.buff_tick.is_none()
                && world.tick == cast.tick.saturating_add(4)
                && world
                    .allies
                    .get(&cast.producer)
                    .is_some_and(|u| u.buffs.contains(&BUFF))
            {
                cast.buff_tick = Some(world.tick);
            }
        }
        // A request belongs to the front order only. Do not carry it over
        // to a later production cycle on a reused building.
        self.requested.retain(|tag, train| {
            world.allies.get(tag).is_some_and(|producer| {
                producer.kind == GATEWAY
                    && ready(world, producer)
                    && may_boost(
                        producer.orders.first().is_some_and(|o| o.ability == *train),
                        producer.powered,
                        producer.buffs.contains(&BUFF),
                        world.allies.values().any(|n| {
                            n.kind == NEXUS
                                && n.orders
                                    .iter()
                                    .any(|o| o.ability == BOOST && o.target == *tag)
                        }),
                    )
            })
        });
        if self.requested.is_empty() {
            return;
        }
        let mut sources: Vec<_> = world
            .allies
            .values()
            .filter(|u| {
                u.kind == NEXUS
                    && ready(world, u)
                    && u.energy.is_finite()
                    && u.energy >= ENERGY
                    && !u.orders.iter().any(|o| o.ability == BOOST)
                    && !external.iter().any(|c| c.tags.contains(&u.tag))
            })
            .collect();
        sources.sort_by(|a, b| b.energy.total_cmp(&a.energy).then(a.tag.cmp(&b.tag)));
        let targets: Vec<_> = self
            .requested
            .keys()
            .filter(|&&tag| {
                !external
                    .iter()
                    .any(|c| c.ability == BOOST && c.target == Target::Unit(tag))
            })
            .copied()
            .collect();
        for (caster, tag) in sources.into_iter().zip(targets) {
            external.push(Candidate {
                source: 3,
                intent: Intent::Routine,
                ability: BOOST,
                tags: vec![caster.tag],
                target: Target::Unit(tag),
                value: 1,
                events: NonZeroU32::MIN,
            });
        }
    }

    pub fn accepted(&mut self, tick: u32, action: &Action) {
        if let Action::UnitCommand {
            ability: BOOST,
            target: Target::Unit(producer),
            tags,
            ..
        } = action
            && let [nexus] = tags.as_slice()
            && self.requested.remove(producer).is_some()
        {
            self.casts.push(Cast {
                tick,
                nexus: *nexus,
                producer: *producer,
                buff_tick: None,
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::Order;

    fn fixture() -> (World, Chrono) {
        let mut w = World::default();
        let mut c = Chrono::default();
        for tag in 1..=4 {
            let gateway = tag > 2;
            let u = Unit {
                tag,
                kind: if gateway { GATEWAY } else { NEXUS },
                progress: 1.,
                health: 500.,
                powered: true,
                energy: 50.,
                orders: vec![Order {
                    ability: if gateway { 917 } else { 1006 },
                    ..Default::default()
                }],
                ..Default::default()
            };
            w.allies.insert(tag, u);
            if gateway {
                c.request(tag, 917);
            }
        }
        (w, c)
    }

    #[test]
    fn distinct_casts_preserve_worker_orders_and_record_the_observed_buff() {
        let (mut w, mut c) = fixture();
        let mut out = vec![];
        c.propose(&w, &mut out);
        assert_eq!(out.len(), 2);
        assert_eq!(out[0].tags, [1]);
        assert_eq!(out[0].target, Target::Unit(3));
        assert_eq!(out[1].tags, [2]);
        assert_eq!(out[1].target, Target::Unit(4));
        // An omitted command remains eligible while its train order is live.
        c.accepted(
            0,
            &Action::UnitCommand {
                ability: BOOST,
                tags: vec![1],
                target: Target::Unit(3),
                queue: false,
            },
        );
        out.clear();
        w.tick = 4;
        w.allies.get_mut(&3).unwrap().buffs.push(BUFF);
        c.propose(&w, &mut out);
        assert_eq!(c.casts[0].buff_tick, Some(4));
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].target, Target::Unit(4));
        c.propose(&w, &mut out);
        assert_eq!(out.len(), 1);
    }

    #[test]
    fn never_retargets_an_unrelated_order_or_duplicates_an_existing_cast() {
        let (mut w, mut c) = fixture();
        let gateway = w.allies.get_mut(&3).unwrap();
        gateway.orders.insert(
            0,
            Order {
                ability: 916,
                ..Default::default()
            },
        );
        w.allies.get_mut(&4).unwrap().buffs.push(BUFF);
        let mut out = vec![];
        c.propose(&w, &mut out);
        assert!(out.is_empty());
        w.allies.get_mut(&3).unwrap().orders.remove(0);
        w.allies.get_mut(&4).unwrap().buffs.clear();
        c.propose(&w, &mut out);
        assert!(out.is_empty());
        c.request(3, 917);
        c.request(4, 917);
        w.allies.get_mut(&1).unwrap().orders.push(Order {
            ability: BOOST,
            target: 3,
            ..Default::default()
        });
        w.allies.get_mut(&4).unwrap().powered = false;
        c.propose(&w, &mut out);
        assert!(out.is_empty());
    }

    #[test]
    fn respects_caster_energy_and_same_frame_claims() {
        let (mut w, mut c) = fixture();
        w.allies.get_mut(&2).unwrap().energy = 49.;
        let mut out = vec![];
        c.propose(&w, &mut out);
        assert_eq!(out.len(), 1);
        out[0].ability = 1006;
        out[0].target = Target::None;
        c.propose(&w, &mut out);
        assert_eq!(out.len(), 1);
        w.dead_units.push(1);
        out.clear();
        c.propose(&w, &mut out);
        assert!(out.is_empty());
    }
}
