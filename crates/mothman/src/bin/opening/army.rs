//! Receipt and completion tracking for a single native train command.
use mothman::economy::{ArmyEvent, ArmyPhase, CombatProduction, ProducerTag, advance_army};
use serde::Serialize;
use std::collections::BTreeSet;

#[derive(Debug, Serialize)]
pub(super) struct FirstArmy {
    pub(super) kind: u32,
    pub(super) count: u32,
    minerals: u32,
    pub(super) supply_halves: u32,
    pub(super) producer: Option<u64>,
    pub(super) accepted: Option<u32>,
    observed: Option<u32>,
    pub(super) completed: Option<u32>,
    #[serde(skip)]
    baseline_tags: BTreeSet<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    completed_tags: Option<BTreeSet<u64>>,
}

impl FirstArmy {
    /// Extra purchases require fresh permission on each observation. A
    /// budget miss must never become a standing order for a later frame.
    pub(super) fn expire_unaccepted(batches: &mut Vec<Self>) {
        batches.pop_if(|order| order.accepted.is_none());
    }

    pub(super) fn new(plan: &CombatProduction) -> Result<Self, &'static str> {
        if plan.observed_pending() || plan.completed_units() != 0 {
            return Err("first army requires an unmodified starting force");
        }
        Ok(Self::from_plan(plan, false))
    }

    pub(super) fn queen(plan: &CombatProduction) -> Result<Self, &'static str> {
        let mut order = Self::new(plan)?;
        order.completed_tags = Some(BTreeSet::new());
        Ok(order)
    }

    pub(super) fn next(plan: &CombatProduction) -> Result<Self, &'static str> {
        if plan.observed_pending() || plan.completed_units() != plan.units_per_command() {
            return Err("second army requires the completed first batch and no pending order");
        }
        Ok(Self::from_plan(plan, true))
    }

    pub(super) fn reinforcement(
        plan: &CombatProduction,
        prior: &Self,
    ) -> Result<Option<Self>, &'static str> {
        if plan.kind() != prior.kind || plan.units_per_command() != prior.count {
            return Err("unexpected reinforcement type");
        }
        if prior.completed.is_none() || plan.observed_pending() || !plan.prerequisites_ready() {
            return Ok(None);
        }
        // Earlier batches may have suffered losses. Only the current roster
        // defines the live baseline for this new order.
        Ok(Some(Self::from_plan(plan, true)))
    }

    fn from_plan(plan: &CombatProduction, repeat: bool) -> Self {
        Self {
            kind: plan.kind(),
            count: plan.units_per_command(),
            minerals: plan.price().minerals,
            supply_halves: plan.price().supply_halves,
            producer: None,
            accepted: None,
            observed: None,
            completed: None,
            baseline_tags: plan.completed_tags().iter().copied().collect(),
            completed_tags: repeat.then(BTreeSet::new),
        }
    }

    pub(super) fn accept(&mut self, producer: ProducerTag, tick: u32) -> Result<(), &'static str> {
        self.record(ArmyEvent::Receipt, tick)?;
        self.producer = Some(producer.0);
        Ok(())
    }

    fn phase(&self) -> ArmyPhase {
        if self.completed.is_some() {
            ArmyPhase::Complete
        } else if self.observed.is_some() {
            ArmyPhase::Observed
        } else if self.accepted.is_some() {
            ArmyPhase::Accepted
        } else {
            ArmyPhase::Planned
        }
    }

    pub(super) fn record(&mut self, event: ArmyEvent, tick: u32) -> Result<(), &'static str> {
        let next = advance_army(self.phase(), event, self.count).map_err(|e| e.as_str())?;
        if next == ArmyPhase::Accepted {
            self.accepted.get_or_insert(tick);
        }
        if matches!(next, ArmyPhase::Observed | ArmyPhase::Complete) {
            self.observed.get_or_insert(tick);
        }
        if next == ArmyPhase::Complete {
            self.completed.get_or_insert(tick);
        }
        Ok(())
    }

    pub(super) fn observe(
        &mut self,
        frame: &CombatProduction,
        tick: u32,
    ) -> Result<(), &'static str> {
        if frame.kind() != self.kind {
            return Err("unexpected combat production");
        }
        let Some(previous) = &self.completed_tags else {
            return self.record(
                ArmyEvent::Observation {
                    pending: frame.observed_pending(),
                    completed: frame.completed_units(),
                },
                tick,
            );
        };

        // A later loss cannot remove a completion. Repeated observations of
        // the same unit do not add members to a partially completed pair.
        let mut tags = previous.clone();
        tags.extend(
            frame
                .completed_tags()
                .iter()
                .copied()
                .filter(|tag| !self.baseline_tags.contains(tag)),
        );
        self.record(
            ArmyEvent::Observation {
                pending: frame.observed_pending(),
                completed: tags.len() as u32,
            },
            tick,
        )?;
        self.completed_tags = Some(tags);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::{
        economy::WorkerRace,
        world::{Order, Unit, UnitData, UnitType, World},
    };

    fn unit(tag: u64, kind: u32) -> Unit {
        Unit {
            tag,
            kind,
            progress: 1.0,
            health: 35.0,
            ..Unit::default()
        }
    }

    fn zerg_data() -> UnitData {
        UnitData {
            units: [(
                105,
                UnitType {
                    ability: 1343,
                    mineral_cost: 25,
                    food_required: 0.5,
                    ..UnitType::default()
                },
            )]
            .into(),
            ..UnitData::default()
        }
    }

    #[test]
    fn first_army_keeps_legacy_report_fields() {
        let plan =
            CombatProduction::observe(&World::default(), &zerg_data(), WorkerRace::Zerg).unwrap();
        let first = FirstArmy::new(&plan).unwrap();
        assert_eq!(
            serde_json::to_value(first).unwrap(),
            serde_json::json!({
                "kind":105, "count":2, "minerals":50, "supply_halves":2,
                "producer":null, "accepted":null, "observed":null, "completed":null
            })
        );
        assert!(FirstArmy::next(&plan).is_err());
    }

    #[test]
    fn second_batch_counts_new_tags_once_and_rejects_excess() {
        let data = zerg_data();
        let mut world = World::default();
        world.allies.insert(1, unit(1, 105));
        world.allies.insert(2, unit(2, 105));
        let observe =
            |world: &World| CombatProduction::observe(world, &data, WorkerRace::Zerg).unwrap();
        let mut army = FirstArmy::next(&observe(&world)).unwrap();
        army.observe(&observe(&world), 4).unwrap();
        assert_eq!(army.completed, None);
        army.record(ArmyEvent::Receipt, 8).unwrap();
        let mut egg = unit(9, 103);
        egg.orders.push(Order {
            ability: 1343,
            ..Order::default()
        });
        world.allies.insert(9, egg);
        army.observe(&observe(&world), 12).unwrap();

        world.allies.remove(&9);
        world.allies.remove(&1);
        world.allies.insert(3, unit(3, 105));
        army.observe(&observe(&world), 16).unwrap();
        army.observe(&observe(&world), 20).unwrap();
        assert_eq!(army.completed, None);

        world.allies.remove(&3);
        world.allies.insert(4, unit(4, 105));
        army.observe(&observe(&world), 24).unwrap();
        assert_eq!(army.completed, Some(24));
        assert_eq!(
            serde_json::to_value(&army).unwrap()["completed_tags"],
            serde_json::json!([3, 4])
        );

        world.allies.insert(5, unit(5, 105));
        assert_eq!(
            army.observe(&observe(&world), 28),
            Err("unexpected combat production")
        );
        assert_eq!(
            serde_json::to_value(army).unwrap()["completed_tags"],
            serde_json::json!([3, 4])
        );
    }

    #[test]
    fn expire_only_an_unaccepted_reinforcement() {
        let data = zerg_data();
        let mut world = World::default();
        world.allies.insert(1, unit(1, 105));
        world.allies.insert(2, unit(2, 105));
        let plan = CombatProduction::observe(&world, &data, WorkerRace::Zerg).unwrap();
        let mut batches = vec![FirstArmy::next(&plan).unwrap()];
        FirstArmy::expire_unaccepted(&mut batches);
        assert!(batches.is_empty());
        let mut accepted = FirstArmy::next(&plan).unwrap();
        accepted.record(ArmyEvent::Receipt, 12).unwrap();
        batches.push(accepted);
        FirstArmy::expire_unaccepted(&mut batches);
        assert_eq!(batches.len(), 1);
    }

    #[test]
    fn reinforcement_preserves_completed_batch_after_losses_and_requires_ready_tech() {
        let data = zerg_data();
        let observe =
            |world: &World| CombatProduction::observe(world, &data, WorkerRace::Zerg).unwrap();
        let mut world = World::default();
        world.allies.insert(1, unit(1, 105));
        world.allies.insert(2, unit(2, 105));
        let mut prior = FirstArmy::next(&observe(&world)).unwrap();
        prior.record(ArmyEvent::Receipt, 4).unwrap();
        world.allies.insert(
            9,
            Unit {
                orders: vec![Order {
                    ability: 1343,
                    ..Order::default()
                }],
                ..unit(9, 103)
            },
        );
        prior.observe(&observe(&world), 8).unwrap();
        assert!(
            FirstArmy::reinforcement(&observe(&world), &prior)
                .unwrap()
                .is_none()
        );
        world.allies.remove(&9);
        world.allies.insert(3, unit(3, 105));
        world.allies.insert(4, unit(4, 105));
        prior.observe(&observe(&world), 12).unwrap();
        let saved = serde_json::to_value(&prior).unwrap();

        world.allies.retain(|&tag, _| tag == 4);
        assert!(
            FirstArmy::reinforcement(&observe(&world), &prior)
                .unwrap()
                .is_none()
        );
        world.allies.insert(10, unit(10, 89));
        world.allies.insert(
            9,
            Unit {
                orders: vec![Order {
                    ability: 1343,
                    ..Order::default()
                }],
                ..unit(9, 103)
            },
        );
        assert!(
            FirstArmy::reinforcement(&observe(&world), &prior)
                .unwrap()
                .is_none()
        );
        world.allies.remove(&9);

        let mut additional = FirstArmy::reinforcement(&observe(&world), &prior)
            .unwrap()
            .unwrap();
        additional.observe(&observe(&world), 16).unwrap();
        assert!(additional.completed.is_none());
        additional.record(ArmyEvent::Receipt, 20).unwrap();
        world.allies.insert(5, unit(5, 105));
        world.allies.insert(
            9,
            Unit {
                orders: vec![Order {
                    ability: 1343,
                    ..Order::default()
                }],
                ..unit(9, 103)
            },
        );
        additional.observe(&observe(&world), 24).unwrap();
        world.allies.remove(&9);
        world.allies.remove(&5);
        world.allies.insert(6, unit(6, 105));
        additional.observe(&observe(&world), 28).unwrap();
        assert_eq!(additional.completed, Some(28));
        assert_eq!(
            serde_json::to_value(&additional).unwrap()["completed_tags"],
            serde_json::json!([5, 6])
        );
        assert_eq!(serde_json::to_value(&prior).unwrap(), saved);
        assert!(
            FirstArmy::reinforcement(&observe(&world), &additional)
                .unwrap()
                .is_some()
        );
    }
}
