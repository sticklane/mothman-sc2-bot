//! Boost a paid production order only while it is observed at the front of its queue.
use mothman::{
    actions::{Action, Target},
    arbitration::Intent,
    scheduler::Candidate,
    world::{Unit, UnitData, World},
};
use serde::Serialize;
use std::{collections::BTreeMap, num::NonZeroU32};

const NEXUS: u32 = 59;
const CYBERNETICS_CORE: u32 = 72;
#[cfg(test)]
const GATEWAY: u32 = 62;
const TRAIN_PROBE: u32 = 1006;
const WARP_GATE_RESEARCH_ABILITY: u32 = 1568;
const DEFAULT_RESEARCH_DURATION_LOOPS: f32 = 1600.0;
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
    durations: BTreeMap<u32, f32>,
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

    // Only the production ledger calls this, after SC2 accepts a command.
    // Worker construction and warp-ins have targets and cannot be accelerated.
    pub fn production(&mut self, world: &World, data: &UnitData, action: &Action) {
        let Action::UnitCommand {
            ability,
            tags,
            target: Target::None,
            queue: false,
        } = action
        else {
            return;
        };
        for tag in tags {
            if let Some(u) = world.allies.get(tag)
                && data.units.get(&u.kind).is_some_and(|t| t.structure)
            {
                self.request(*tag, *ability);
                self.durations.entry(*ability).or_insert_with(|| {
                    let unit_dur = data
                        .units
                        .values()
                        .filter(|u| u.ability == *ability && u.build_loops.is_finite())
                        .map(|u| u.build_loops)
                        .fold(0., f32::max);
                    if unit_dur > 0.0 {
                        unit_dur
                    } else {
                        DEFAULT_RESEARCH_DURATION_LOOPS
                    }
                });
            }
        }
    }

    #[cfg(test)]
    pub fn propose(&mut self, world: &World, reserve_recall: bool, external: &mut Vec<Candidate>) {
        self.propose_with_priority(world, reserve_recall, false, external);
    }

    /// Propose Chrono Boost casts. When `early_probe_priority` is true (calm early Protoss
    /// economy: `< 36` Probes, `< 4:30`, not threatened), prioritize actively training Nexus
    /// Probes (tier 2) first, then WarpGateResearch (tier 1) when Nexuses are already boosted
    /// or idle, ahead of routine Gateway units (tier 0) (#791).
    pub fn propose_with_priority(
        &mut self,
        world: &World,
        reserve_recall: bool,
        early_probe_priority: bool,
        external: &mut Vec<Candidate>,
    ) {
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
                ready(world, producer)
                    && may_boost(
                        producer.orders.first().is_some_and(|o| o.ability == *train),
                        producer.kind == NEXUS || producer.powered,
                        producer.buffs.contains(&BUFF),
                        world.allies.values().any(|n| {
                            n.kind == NEXUS
                                && n.orders
                                    .iter()
                                    .any(|o| o.ability == BOOST && o.targets_unit(*tag))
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
                    && u.energy >= if reserve_recall { 2. * ENERGY } else { ENERGY }
                    && !u.orders.iter().any(|o| o.ability == BOOST)
                    && !external.iter().any(|c| c.tags.contains(&u.tag))
            })
            .collect();
        sources.sort_by(|a, b| b.energy.total_cmp(&a.energy).then(a.tag.cmp(&b.tag)));
        let mut targets: Vec<_> = self
            .requested
            .keys()
            .filter(|&&tag| {
                (0.0..=1.0).contains(&world.allies[&tag].order_progress)
                    && !external
                        .iter()
                        .any(|c| c.ability == BOOST && c.target == Target::Unit(tag))
            })
            .copied()
            .collect();
        // A fresh short order can have less work left than a partially
        // trained defender. Break equal or unknown durations by progress.
        let work = |tag: &u64| {
            let progress = world.allies[tag].order_progress;
            let duration = self
                .durations
                .get(&self.requested[tag])
                .copied()
                .unwrap_or(0.);
            duration * (1. - progress)
        };
        let priority_tier = |tag: &u64| -> u8 {
            if !early_probe_priority {
                return 0;
            }
            let unit = &world.allies[tag];
            let ability = self.requested[tag];
            if unit.kind == NEXUS && ability == TRAIN_PROBE {
                2
            } else if unit.kind == CYBERNETICS_CORE && ability == WARP_GATE_RESEARCH_ABILITY {
                1
            } else {
                0
            }
        };
        targets.sort_by(|a, b| {
            priority_tier(b)
                .cmp(&priority_tier(a))
                .then_with(|| work(b).total_cmp(&work(a)))
                .then_with(|| {
                    world.allies[a]
                        .order_progress
                        .total_cmp(&world.allies[b].order_progress)
                })
                .then(a.cmp(b))
        });
        for (caster, tag) in sources.into_iter().zip(targets) {
            external.push(Candidate {
                source: 3,
                intent: Intent::Routine,
                ability: BOOST,
                tags: vec![caster.tag],
                target: Target::Unit(tag),
                value: 2,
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
    fn choose_more_remaining_work_even_if_training_started_earlier() {
        let (mut w, _) = fixture();
        let mut c = Chrono::default();
        w.allies.get_mut(&2).unwrap().energy = 0.;
        let mut data = UnitData::default();
        for (tag, structure, kind, ability, duration) in
            [(1, NEXUS, 84, 1006, 272.), (3, GATEWAY, 74, 917, 608.)]
        {
            data.units.entry(structure).or_default().structure = true;
            let unit = data.units.entry(kind).or_default();
            unit.ability = ability;
            unit.build_loops = duration;
            c.production(
                &w,
                &data,
                &Action::UnitCommand {
                    ability,
                    tags: vec![tag],
                    target: Target::None,
                    queue: false,
                },
            );
        }
        for (progress, target) in [(0.3, 3), (0.9, 1), (f32::NAN, 1)] {
            w.allies.get_mut(&3).unwrap().order_progress = progress;
            let mut out = vec![];
            c.propose(&w, false, &mut out);
            assert_eq!(out.len(), 1);
            assert_eq!(out[0].target, Target::Unit(target));
        }
    }

    #[test]
    fn boost_current_paid_work_without_spending_defensive_energy() {
        let (mut w, _) = fixture();
        let mut c = Chrono::default();
        let nexus = w.allies.get_mut(&1).unwrap();
        nexus.powered = false;
        let mut data = UnitData::default();
        data.units.entry(NEXUS).or_default().structure = true;
        let train = Action::UnitCommand {
            ability: 1006,
            tags: vec![1],
            target: Target::None,
            queue: false,
        };
        c.production(&w, &data, &train);
        let mut out = vec![];
        c.propose(&w, true, &mut out);
        assert!(out.is_empty());
        w.allies.get_mut(&1).unwrap().energy = 2. * ENERGY;
        c.propose(&w, true, &mut out);
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].tags, [1]);
        assert_eq!(out[0].target, Target::Unit(1));
        assert!(out[0].intent.metered());
        w.allies.get_mut(&1).unwrap().orders.clear();
        out.clear();
        c.propose(&w, false, &mut out);
        assert!(out.is_empty());
    }

    #[test]
    fn distinct_casts_preserve_worker_orders_and_record_the_observed_buff() {
        let (mut w, mut c) = fixture();
        let mut out = vec![];
        c.propose(&w, false, &mut out);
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
        c.propose(&w, false, &mut out);
        assert_eq!(c.casts[0].buff_tick, Some(4));
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].target, Target::Unit(4));
        c.propose(&w, false, &mut out);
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
        c.propose(&w, false, &mut out);
        assert!(out.is_empty());
        w.allies.get_mut(&3).unwrap().orders.remove(0);
        w.allies.get_mut(&4).unwrap().buffs.clear();
        c.propose(&w, false, &mut out);
        assert!(out.is_empty());
        c.request(3, 917);
        c.request(4, 917);
        w.allies
            .get_mut(&1)
            .unwrap()
            .orders
            .push(Order::unit(BOOST, 3));
        w.allies.get_mut(&4).unwrap().powered = false;
        c.propose(&w, false, &mut out);
        assert!(out.is_empty());
    }

    #[test]
    fn respects_caster_energy_and_same_frame_claims() {
        let (mut w, mut c) = fixture();
        w.allies.get_mut(&2).unwrap().energy = 49.;
        let mut out = vec![];
        c.propose(&w, false, &mut out);
        assert_eq!(out.len(), 1);
        out[0].ability = 1006;
        out[0].target = Target::None;
        c.propose(&w, false, &mut out);
        assert_eq!(out.len(), 1);
        w.dead_units.push(1);
        out.clear();
        c.propose(&w, false, &mut out);
        assert!(out.is_empty());
    }

    #[test]
    fn w32_early_probe_priority_boosts_warpgate_and_probes_ahead_of_routine_gateway() {
        let (mut w, _) = fixture();
        let mut c = Chrono::default();
        w.allies.get_mut(&2).unwrap().energy = 0.0;
        let mut data = UnitData::default();
        for (tag, structure, kind, ability, duration) in [
            (1, NEXUS, 84, TRAIN_PROBE, 272.0),
            (3, GATEWAY, 74, 917, 608.0),
        ] {
            data.units.entry(structure).or_default().structure = true;
            let unit = data.units.entry(kind).or_default();
            unit.ability = ability;
            unit.build_loops = duration;
            c.production(
                &w,
                &data,
                &Action::UnitCommand {
                    ability,
                    tags: vec![tag],
                    target: Target::None,
                    queue: false,
                },
            );
        }
        // Under early_probe_priority, Nexus Probe (tier 2) beats both WarpGateResearch (tier 1)
        // and routine Stalker Gateway (tier 0) so Nexus Probes are never starved by WarpGate spam.
        w.allies.insert(
            5,
            Unit {
                tag: 5,
                kind: CYBERNETICS_CORE,
                progress: 1.0,
                health: 550.0,
                powered: true,
                orders: vec![Order {
                    ability: WARP_GATE_RESEARCH_ABILITY,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        c.request(5, WARP_GATE_RESEARCH_ABILITY);
        let mut out = vec![];
        c.propose_with_priority(&w, false, true, &mut out);
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].target, Target::Unit(1));

        // Once the training Nexus is already Chrono Boosted, WarpGateResearch (tier 1) beats
        // routine Gateway Stalker (tier 0).
        w.allies.get_mut(&1).unwrap().buffs.push(BUFF);
        out.clear();
        c.propose_with_priority(&w, false, true, &mut out);
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].target, Target::Unit(5));
    }
}
