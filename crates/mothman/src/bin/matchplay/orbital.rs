//! Prices and eligibility for a single Orbital upgrade. The opening ledger
//! owns the minerals and the selected town hall through acknowledgement.
use super::*;

const BARRACKS: u32 = 21;
const ORBITAL_FLYING: u32 = 134;

impl Frame {
    pub(super) fn orbital_purchase(
        &self,
        world: &World,
        data: &UnitData,
        bank: Resources,
        natural: super::super::natural::Action,
    ) -> Option<(u32, Resources, Vec<ProductionSlot>)> {
        let support = self.support.as_ref()?;
        if self.race != WorkerRace::Terran
            || self.threatened
            || self.orbital_pending
            || matches!(
                natural,
                super::super::natural::Action::Build | super::super::natural::Action::Save
            )
        {
            return None;
        }
        let live = |u: &mothman::world::Unit| {
            u.tag != 0 && u.health > 0. && !u.hallucination && !world.dead_units.contains(&u.tag)
        };
        let ready =
            |u: &mothman::world::Unit| live(u) && u.progress >= 1. && !u.flying && !u.lifted();
        let base = data.units.get(&COMMAND_CENTER)?;
        let orbital = data.units.get(&ORBITAL)?;
        // Paid gas and defense can finish in parallel with the upgrade.
        // Keep the next defender funded and finish before the new line opens.
        let idle_window = self.natural.is_some()
            && self.current_lines_staffed
            && self
                .gas
                .as_ref()
                .is_some_and(|g| g.completed() || g.observed_pending())
            && !self.worker_raid
            && !self.shelter
            && (self.combat.completed_units() > 0 || self.combat.observed_pending())
            && orbital.build_loops > 0.
            && pending_base(world, COMMAND_CENTER, data, |progress, hall, danger| {
                !danger && (1. - progress) * hall.build_loops >= orbital.build_loops
            });
        let booked = self.book_order.filter(|job| {
            job.triggered
                && job.ready
                && mothman::books::symbols::command(&job.step.target_sym) == Some(orbital.ability)
        });
        let reserve = if booked.is_some() {
            0
        } else if self.orbital_goal.is_some() && !self.worker_raid && !self.shelter {
            self.workers.price().minerals + self.combat.price().minerals
        } else if idle_window {
            self.combat.price().minerals
        } else if (support.unit.observed_pending() || support.unit.completed_units() > 0)
            && world
                .enemies
                .values()
                .any(|u| matches!(u.kind, 32 | 33) && live(u))
        {
            support.unit.price().minerals
        } else {
            return None;
        };
        let minerals = orbital.mineral_cost.checked_sub(base.mineral_cost)?;
        let gas = orbital.vespene_cost.checked_sub(base.vespene_cost)?;
        if orbital.ability == 0
            || orbital.ability > i32::MAX as u32
            || base.mineral_cost == 0
            || minerals == 0
            || bank.minerals.checked_sub(minerals)? < reserve
            || bank.gas < gas
            || !world
                .allies
                .values()
                .any(|u| u.kind == BARRACKS && ready(u))
            || world
                .allies
                .values()
                .filter(|u| {
                    live(u)
                        && (matches!(u.kind, ORBITAL | ORBITAL_FLYING)
                            || (u.kind == COMMAND_CENTER
                                && u.orders
                                    .iter()
                                    .any(|order| order.ability == orbital.ability)))
                })
                .count()
                >= booked.map_or_else(
                    || self.orbital_goal.unwrap_or(1) as usize,
                    |job| job.step.target_count as usize,
                )
        {
            return None;
        }
        let candidates: Vec<_> = self
            .workers
            .physical_slots()
            .filter(|slot| {
                world
                    .allies
                    .get(&slot.producer.0)
                    .is_some_and(|u| u.kind == COMMAND_CENTER && ready(u))
            })
            .collect();
        (!candidates.is_empty()).then_some((
            orbital.ability,
            Resources {
                minerals,
                gas,
                supply_halves: 0,
            },
            candidates,
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::{
        local::production::Admission,
        world::{Order, Unit, UnitType},
    };

    use super::super::super::natural::Action;

    fn setup() -> (World, UnitData) {
        let mut data = UnitData::default();
        for (kind, ability, mineral_cost, structure, food_required, food_provided) in [
            (18, 318, 400, true, 0., 15.),
            (19, 319, 100, true, 0., 8.),
            (20, 320, 75, true, 0., 0.),
            (49, 561, 50, false, 1., 0.),
            (21, 321, 150, true, 0., 0.),
            (27, 328, 150, true, 0., 0.),
            (33, 591, 150, false, 3., 0.),
            (39, 454, 50, true, 0., 0.),
            (45, 524, 50, false, 1., 0.),
            (48, 560, 50, false, 1., 0.),
            (132, 1516, 550, true, 0., 15.),
        ] {
            data.units.insert(
                kind,
                UnitType {
                    ability,
                    mineral_cost,
                    structure,
                    food_required,
                    food_provided,
                    ..Default::default()
                },
            );
        }
        let mut world = World {
            minerals: 300,
            ..Default::default()
        };
        for (tag, kind, progress) in [(1, 18, 1.), (2, 21, 1.), (3, 27, 1.), (4, 18, 1.)] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    progress,
                    health: 100.,
                    ..Default::default()
                },
            );
        }
        (world, data)
    }

    #[test]
    fn a_pulled_line_can_still_train_the_first_marine_when_the_barracks_finishes() {
        let (mut world, data) = setup();
        world.allies.get_mut(&2).unwrap().progress = 0.75;
        let mut frame = Frame::observe(
            &world,
            &data,
            WorkerRace::Terran,
            true,
            true,
            0,
            &Default::default(),
        )
        .unwrap();
        let allowed = |f: &Frame, minerals| {
            f.worker_leaves_reinforcement(
                &f.combat,
                Resources {
                    minerals,
                    supply_halves: 4,
                    ..Default::default()
                },
            )
        };
        assert!(allowed(&frame, 85));
        frame.worker_raid = true;
        assert!(!allowed(&frame, 85));
        assert!(allowed(&frame, 100));
    }

    #[test]
    fn follow_up_needs_an_explicit_shortfall_and_funding_for_a_worker_and_defender() {
        let (mut world, data) = setup();
        world.allies.get_mut(&1).unwrap().kind = ORBITAL;
        let mut frame = Frame::observe(
            &world,
            &data,
            WorkerRace::Terran,
            true,
            true,
            0,
            &Default::default(),
        )
        .unwrap();
        frame.support = super::super::super::support_tech::Plan::observe(&world, &data, frame.race);
        let allowed = |f: &Frame, minerals| {
            f.orbital_purchase(
                &world,
                &data,
                Resources {
                    minerals,
                    ..Default::default()
                },
                Action::Wait,
            )
            .is_some()
        };
        assert!(!allowed(&frame, 300));
        frame.orbital_goal = Some(1);
        assert!(!allowed(&frame, 300));
        frame.orbital_goal = Some(2);
        assert!(!allowed(&frame, 249));
        assert!(allowed(&frame, 250));
        frame.worker_raid = true;
        assert!(!allowed(&frame, 300));
    }

    #[test]
    fn use_a_staffed_idle_hall_only_if_it_will_be_ready_for_the_expansion() {
        let (mut world, mut data) = setup();
        data.units.get_mut(&COMMAND_CENTER).unwrap().build_loops = 1600.;
        data.units.get_mut(&ORBITAL).unwrap().build_loops = 560.;
        world.allies.get_mut(&4).unwrap().progress = 0.5;
        for (tag, kind) in [(5, 20), (6, 48), (7, 45), (8, 45), (9, 45)] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    health: 100.,
                    progress: 1.,
                    vespene_contents: if kind == 20 { 1000 } else { 0 },
                    ..Default::default()
                },
            );
        }
        let allowed = |w: &World, minerals| {
            let mut frame = Frame::observe(
                w,
                &data,
                WorkerRace::Terran,
                true,
                true,
                0,
                &Default::default(),
            )
            .unwrap();
            // A future mineral job must not delay today's upgrade.
            frame.workers_wanted += 1;
            frame.support =
                super::super::super::support_tech::Plan::observe(w, &data, WorkerRace::Terran);
            frame
                .orbital_purchase(
                    w,
                    &data,
                    Resources {
                        minerals,
                        ..Default::default()
                    },
                    Action::Wait,
                )
                .is_some()
        };
        assert!(allowed(&world, 200));
        assert!(!allowed(&world, 199));
        let mut pending = world.clone();
        pending.allies.get_mut(&5).unwrap().progress = 0.5;
        pending.allies.remove(&6);
        assert!(!allowed(&pending, 200));
        pending.allies.get_mut(&2).unwrap().orders.push(Order {
            ability: 560,
            ..Default::default()
        });
        assert!(allowed(&pending, 200));
        assert!(!allowed(&pending, 199));
        pending.allies.remove(&5);
        assert!(!allowed(&pending, 300));
        world.allies.get_mut(&4).unwrap().progress = 0.9;
        assert!(!allowed(&world, 300));
        world.allies.get_mut(&4).unwrap().progress = 0.5;
        world.allies.get_mut(&1).unwrap().orders.push(Order {
            ability: 524,
            ..Default::default()
        });
        assert!(!allowed(&world, 300));
        world.allies.get_mut(&1).unwrap().orders.clear();
        world.dead_units.push(9);
        assert!(!allowed(&world, 300));
        world.dead_units.clear();
        world.enemies.insert(
            10,
            Unit {
                tag: 10,
                kind: 48,
                health: 45.,
                ..Default::default()
            },
        );
        assert!(!allowed(&world, 300));
    }

    #[test]
    fn orbital_claims_one_idle_hall_and_preserves_the_next_tank() {
        let (mut world, data) = setup();
        let observed = |world: &World| {
            let mut frame = Frame::observe(
                world,
                &data,
                WorkerRace::Terran,
                false,
                false,
                0,
                &Default::default(),
            )
            .unwrap();
            frame.support =
                super::super::super::support_tech::Plan::observe(world, &data, WorkerRace::Terran);
            frame
        };
        assert!(
            observed(&world)
                .orbital_purchase(
                    &world,
                    &data,
                    Resources {
                        minerals: 300,
                        ..Default::default()
                    },
                    Action::Wait
                )
                .is_none()
        );
        world.allies.get_mut(&3).unwrap().orders.push(Order {
            ability: 591,
            ..Default::default()
        });
        assert!(
            observed(&world)
                .orbital_purchase(
                    &world,
                    &data,
                    Resources {
                        minerals: 300,
                        ..Default::default()
                    },
                    Action::Wait
                )
                .is_none()
        );
        world.enemies.insert(
            6,
            Unit {
                tag: 6,
                kind: 32,
                health: 175.,
                ..Default::default()
            },
        );
        let mut frame = observed(&world);
        let mut ledger = frame.ledger(&world);
        let bank = ledger.available();
        assert!(
            frame
                .orbital_purchase(
                    &world,
                    &data,
                    Resources {
                        minerals: 299,
                        ..bank
                    },
                    Action::Wait
                )
                .is_none()
        );
        assert!(
            frame
                .orbital_purchase(&world, &data, bank, Action::Save)
                .is_none()
        );
        frame.threatened = true;
        assert!(
            frame
                .orbital_purchase(&world, &data, bank, Action::Wait)
                .is_none()
        );
        frame.threatened = false;
        frame.orbital_pending = true;
        assert!(
            frame
                .orbital_purchase(&world, &data, bank, Action::Wait)
                .is_none()
        );
        frame.orbital_pending = false;
        let (ability, price, candidates) = frame
            .orbital_purchase(&world, &data, bank, Action::Wait)
            .unwrap();
        let purchase = Purchase {
            price,
            count: 1,
            candidates: &candidates,
            claim: Claim::Producer,
            upgrade: None,
        };
        let plan = PurchasePlan::Morph(
            ledger.reserve(purchase).unwrap(),
            ability,
            HallMorph::Orbital,
        );
        let (slot, action) = plan.commands().pop().unwrap();
        assert_eq!(slot.producer, ProducerTag(1));
        assert_eq!(
            action,
            mothman::actions::Action::UnitCommand {
                ability: 1516,
                tags: vec![1],
                target: mothman::actions::Target::None,
                queue: false,
            }
        );
        assert_eq!(plan.settle(&[]), Ok(None));
        assert_eq!(ledger.available().minerals, 300);
        let plan = PurchasePlan::Morph(
            ledger.reserve(purchase).unwrap(),
            ability,
            HallMorph::Orbital,
        );
        assert_eq!(
            plan.settle(&[slot]),
            Ok(Some(Admission::Morph(slot.producer, HallMorph::Orbital)))
        );
        assert_eq!(ledger.available().minerals, 150);
        assert!(
            ledger
                .preview(Purchase {
                    candidates: &[slot],
                    ..purchase
                })
                .is_empty()
        );
        world.allies.get_mut(&1).unwrap().orders.push(Order {
            ability,
            ..Default::default()
        });
        assert!(
            observed(&world)
                .orbital_purchase(&world, &data, bank, Action::Wait)
                .is_none()
        );
        let hall = world.allies.get_mut(&1).unwrap();
        hall.orders.clear();
        hall.kind = ORBITAL_FLYING;
        hall.flying = true;
        assert!(
            observed(&world)
                .orbital_purchase(&world, &data, bank, Action::Wait)
                .is_none()
        );
        world.allies.remove(&1);
        world.allies.remove(&3);
        assert!(
            observed(&world)
                .orbital_purchase(&world, &data, bank, Action::Wait)
                .is_none()
        );
    }
}
