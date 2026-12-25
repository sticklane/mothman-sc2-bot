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
            || !(support.unit.observed_pending() || support.unit.completed_units() > 0)
        {
            return None;
        }
        let live = |u: &mothman::world::Unit| {
            u.tag != 0 && u.health > 0. && !u.hallucination && !world.dead_units.contains(&u.tag)
        };
        let ready =
            |u: &mothman::world::Unit| live(u) && u.progress >= 1. && !u.flying && !u.lifted();
        // The current consumer of Orbital energy is counter-battery vision.
        if !world
            .enemies
            .values()
            .any(|u| matches!(u.kind, 32 | 33) && live(u))
        {
            return None;
        }
        let base = data.units.get(&COMMAND_CENTER)?;
        let orbital = data.units.get(&ORBITAL)?;
        let minerals = orbital.mineral_cost.checked_sub(base.mineral_cost)?;
        let gas = orbital.vespene_cost.checked_sub(base.vespene_cost)?;
        if orbital.ability == 0
            || orbital.ability > i32::MAX as u32
            || base.mineral_cost == 0
            || minerals == 0
            || bank.minerals.checked_sub(minerals)? < support.unit.price().minerals
            || bank.gas < gas
            || !world
                .allies
                .values()
                .any(|u| u.kind == BARRACKS && ready(u))
            || world.allies.values().any(|u| {
                live(u)
                    && (matches!(u.kind, ORBITAL | ORBITAL_FLYING)
                        || (u.kind == COMMAND_CENTER
                            && u.orders
                                .iter()
                                .any(|order| order.ability == orbital.ability)))
            })
        {
            return None;
        }
        let candidates: Vec<_> = self
            .workers
            .open_slots()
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

    #[test]
    fn orbital_claims_one_idle_hall_and_preserves_the_next_tank() {
        use super::super::super::natural::Action;

        let mut data = UnitData::default();
        for (kind, ability, mineral_cost, structure, food_required, food_provided) in [
            (18, 318, 400, true, 0., 15.),
            (19, 319, 100, true, 0., 8.),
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
