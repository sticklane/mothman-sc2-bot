//! Share one Lair morph between air defense and the Roach speed upgrade.
use super::super::{research::Goal, threats::Threats};
use super::*;

pub(crate) enum Plan {
    Lair {
        ability: u32,
        price: Resources,
        slot: ProductionSlot,
    },
    Speed(Goal, ProductionSlot),
}

impl Plan {
    pub(crate) fn observe(
        frame: &Frame,
        world: &World,
        data: &UnitData,
        goal: Goal,
        danger: Threats,
        last: Option<u32>,
    ) -> Option<Self> {
        if frame.rush.is_some()
            || frame.opening.is_some()
            || frame.shelter
            || danger.rush
            || danger.cannons
            || danger.workers
            || danger.unsafe_natural
            || !frame.gas.as_ref()?.productive()
        {
            return None;
        }
        let army = frame.advanced.as_ref()?;
        if army.kind() != 110 || !army.prerequisites_ready() {
            return None;
        }
        let warren = goal.slot(world)?;
        let live = |u: &&mothman::world::Unit| {
            u.tag != 0 && u.health > 0. && !u.hallucination && !world.dead_units.contains(&u.tag)
        };
        let tier = world
            .allies
            .values()
            .filter(live)
            .find(|u| matches!(u.kind, 100 | 101));
        let upgrade = goal.upgrade;
        let covers = |m, g| {
            army.completed_units().saturating_mul(army.price().minerals) >= m
                && army.completed_units().saturating_mul(army.price().gas) >= g
        };
        if let Some(base) = tier {
            return (base.progress >= 1. && covers(upgrade.minerals, upgrade.gas))
                .then_some(Self::Speed(goal, warren));
        }
        let plan = Self::lair(frame, world, data, last)?;
        let price = plan.price();
        covers(
            price.minerals.checked_add(upgrade.minerals)?,
            price.gas.checked_add(upgrade.gas)?,
        )
        .then_some(plan)
    }

    pub(in super::super) fn lair(
        frame: &Frame,
        world: &World,
        data: &UnitData,
        last: Option<u32>,
    ) -> Option<Self> {
        let hatchery = data.units.get(&86)?;
        let lair = data.units.get(&100)?;
        let price = Resources {
            minerals: lair.mineral_cost.checked_sub(hatchery.mineral_cost)?,
            gas: lair.vespene_cost.checked_sub(hatchery.vespene_cost)?,
            supply_halves: 0,
        };
        if lair.ability == 0
            || lair.ability > i32::MAX as u32
            || price.minerals == 0
            || price.gas == 0
            || last.is_some_and(|tick| world.tick.saturating_sub(tick) <= 4)
            || world
                .allies
                .values()
                .filter(|u| u.health > 0. && !u.hallucination && !world.dead_units.contains(&u.tag))
                .any(|u| {
                    matches!(u.kind, 100 | 101)
                        || u.kind == 86 && u.orders.iter().any(|o| o.ability == lair.ability)
                })
        {
            return None;
        }
        let queen = frame.queen.as_ref()?;
        if !queen.prerequisites_ready() {
            return None;
        }
        let slot = queen
            .open_slots()
            .filter(|s| world.allies[&s.producer.0].kind == 86)
            .min_by_key(|s| s.producer.0)?;
        Some(Self::Lair {
            ability: lair.ability,
            price,
            slot,
        })
    }

    pub(super) fn research_slot(&self) -> Option<ProductionSlot> {
        match self {
            Self::Lair { .. } => None, // The Queen production line already offers this Hatchery.
            Self::Speed(_, slot) => Some(*slot),
        }
    }

    pub(in super::super) fn price(&self) -> Resources {
        match self {
            Self::Lair { price, .. } => *price,
            Self::Speed(goal, _) => Resources {
                minerals: goal.upgrade.minerals,
                gas: goal.upgrade.gas,
                supply_halves: 0,
            },
        }
    }

    pub(super) fn ability(&self) -> u32 {
        match self {
            Self::Lair { ability, .. } => *ability,
            Self::Speed(goal, _) => goal.upgrade.ability,
        }
    }

    pub(super) fn reserve<'a>(&self, ledger: &'a mut ResourceLedger) -> Option<PurchasePlan<'a>> {
        match self {
            Self::Speed(goal, slot) => goal.reserve(*slot, ledger),
            Self::Lair {
                ability,
                price,
                slot,
            } => ledger
                .reserve(Purchase {
                    price: *price,
                    count: 1,
                    candidates: &[*slot],
                    claim: Claim::Producer,
                    upgrade: None,
                })
                .map(|r| PurchasePlan::Morph(r, *ability, HallMorph::Lair)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::super::super::research::{GLIAL, Site};
    use super::*;
    use mothman::local::production::Admission;
    use mothman::world::{Order, Unit, UnitType, Upgrade};

    fn setup() -> (World, UnitData, Goal) {
        let mut data = UnitData::default();
        for (kind, ability, mineral_cost, vespene_cost, food_required, food_provided) in [
            (86, 1152, 350, 0, 0., 6.),
            (88, 1154, 75, 0, 0., 0.),
            (89, 1155, 250, 0, 0., 0.),
            (97, 1165, 200, 0, 0., 0.),
            (100, 1216, 500, 100, 0., 6.),
            (104, 1342, 50, 0, 1., 0.),
            (105, 1343, 25, 0, 0.5, 0.),
            (106, 1344, 100, 0, 0., 8.),
            (110, 1351, 75, 25, 2., 0.),
            (126, 1632, 150, 0, 2., 0.),
        ] {
            data.units.insert(
                kind,
                UnitType {
                    ability,
                    mineral_cost,
                    vespene_cost,
                    food_required,
                    food_provided,
                    structure: kind <= 100,
                    ..Default::default()
                },
            );
        }
        let mut world = World {
            tick: 5000,
            minerals: 500,
            vespene: 300,
            food_cap: 100,
            ..Default::default()
        };
        for (i, kind) in [86, 88, 89, 97, 110, 110, 110, 110, 110, 110, 110, 110]
            .into_iter()
            .enumerate()
        {
            let tag = (i + 1) as u64;
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    health: 100.,
                    progress: 1.,
                    vespene_contents: 1000,
                    ..Default::default()
                },
            );
        }
        (
            world,
            data,
            Goal {
                facility: Site::Structure(OpeningBuilding::RoachWarren),
                upgrade: Upgrade {
                    id: GLIAL,
                    ability: 216,
                    minerals: 100,
                    gas: 100,
                },
            },
        )
    }

    fn frame(world: &World, data: &UnitData) -> Frame {
        Frame::observe(
            world,
            data,
            WorkerRace::Zerg,
            true,
            true,
            0,
            &Default::default(),
        )
        .unwrap()
    }

    #[test]
    fn mobile_defense_accounts_for_the_spire_and_already_committed_eggs() {
        let (mut world, mut data, _) = setup();
        for (kind, ability, mineral_cost, vespene_cost) in [
            (99, 1167, 125, 0),
            (92, 1158, 250, 150),
            (112, 1353, 150, 100),
            (496, 0, 250, 175),
        ] {
            data.units.insert(
                kind,
                UnitType {
                    ability,
                    mineral_cost,
                    vespene_cost,
                    structure: kind <= 100,
                    food_required: if kind == 112 { 2. } else { 0. },
                    air_range: 7.,
                    ground_range: if kind == 496 { 10. } else { 0. },
                    ..Default::default()
                },
            );
        }
        let observe = |world: &World| {
            let mut contacts = mothman::owm::OwmContactHistory::default();
            contacts.observe(world, &data);
            let mut state = frame(world, &data);
            state.counter_air(world, &data, None, &Default::default(), &contacts);
            state
        };
        for tag in 21..=22 {
            world.enemies.insert(
                tag,
                Unit {
                    tag,
                    kind: 496,
                    health: 100.,
                    flying: true,
                    progress: 1.,
                    ..Default::default()
                },
            );
            let state = observe(&world);
            assert_eq!(state.support.is_some(), tag == 22);
            assert_eq!(
                matches!(state.roach_tech, Some(Plan::Lair { .. })),
                tag == 22
            );
        }
        for tag in 30..34 {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind: 103,
                    health: 10.,
                    orders: vec![Order {
                        ability: 1353,
                        ..Default::default()
                    }],
                    ..Default::default()
                },
            );
            assert_eq!(observe(&world).support.is_some(), tag < 33);
        }
    }

    #[test]
    fn hall_and_warren_share_the_ledger_and_require_confirmation() {
        let (mut world, data, goal) = setup();
        let observe =
            |w: &World| Plan::observe(&frame(w, &data), w, &data, goal, Threats::default(), None);
        let plan = observe(&world).unwrap();
        assert_eq!(
            plan.price(),
            Resources {
                minerals: 150,
                gas: 100,
                supply_halves: 0
            }
        );
        let state = frame(&world, &data);
        let mut ledger = state.ledger(&world);
        let purchase = plan.reserve(&mut ledger).unwrap();
        let (slot, _) = purchase.commands().pop().unwrap();
        assert_eq!(
            purchase.settle(&[slot]),
            Ok(Some(Admission::Morph(ProducerTag(1), HallMorph::Lair)))
        );
        assert_eq!(ledger.available().minerals, 350);
        assert_eq!(ledger.available().gas, 200);
        assert!(state.queen.unwrap().reserve_next(&mut ledger).is_none());
        world.allies.get_mut(&1).unwrap().orders.push(Order {
            ability: 1216,
            ..Default::default()
        });
        assert!(observe(&world).is_none());
        let hall = world.allies.get_mut(&1).unwrap();
        hall.orders.clear();
        hall.kind = 100;
        hall.progress = 0.8;
        assert!(observe(&world).is_none());
        world.allies.get_mut(&1).unwrap().progress = 1.;
        let mut state = frame(&world, &data);
        state.roach_tech = observe(&world);
        let mut ledger = state.ledger(&world);
        let purchase = state.roach_tech.unwrap().reserve(&mut ledger).unwrap();
        let (slot, _) = purchase.commands().pop().unwrap();
        assert_eq!(slot.producer, ProducerTag(4));
        assert_eq!(
            purchase.settle(&[slot]),
            Ok(Some(Admission::Research(UpgradeId(GLIAL))))
        );
        world.allies.get_mut(&4).unwrap().orders.push(Order {
            ability: 216,
            ..Default::default()
        });
        assert!(observe(&world).is_none());
    }

    #[test]
    fn defense_receipts_and_army_investment_gate_the_morph() {
        let (mut world, data, goal) = setup();
        let observe =
            |w: &World, danger, last| Plan::observe(&frame(w, &data), w, &data, goal, danger, last);
        assert!(
            observe(
                &world,
                Threats {
                    unsafe_natural: true,
                    ..Default::default()
                },
                None
            )
            .is_none()
        );
        assert!(observe(&world, Threats::default(), Some(4996)).is_none());
        assert!(observe(&world, Threats::default(), Some(4992)).is_some());
        world.allies.remove(&12);
        assert!(observe(&world, Threats::default(), None).is_none());
    }
}
