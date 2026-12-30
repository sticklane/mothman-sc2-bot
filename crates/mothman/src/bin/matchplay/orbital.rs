//! Prices and eligibility for a single Orbital upgrade. The opening ledger
//! owns the minerals and the selected town hall through acknowledgement.
use super::*;

const BARRACKS: u32 = 21;
const ENGINEERING_BAY: u32 = 22;
const PLANETARY_FORTRESS: u32 = 130;
const ORBITAL_FLYING: u32 = 134;
const INFESTATION_PIT: u32 = 94;
const LAIR: u32 = 100;
const HIVE: u32 = 101;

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
        let pfs_count = world
            .allies
            .values()
            .filter(|u| {
                live(u)
                    && (u.kind == PLANETARY_FORTRESS
                        || (u.kind == COMMAND_CENTER
                            && data.units.get(&PLANETARY_FORTRESS).is_some_and(|pf| {
                                u.orders.iter().any(|o| o.ability == pf.ability)
                            })))
            })
            .count();
        let orbitals_count = world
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
            .count();
        // Past 5:00 (`early_midgame`), lift the opening 1..2 Orbital ceiling using MacroMeta v4's
        // continuous `eco_targets[ECO_OC_PF]` so Terran scales to pro 3-6+ Orbitals alongside
        // outer Planetary Fortresses instead of leaving 3rd/4th/5th CCs bare (#458).
        let midgame_orbital_goal = if self.early_midgame {
            let total_goal = self.learned_oc_pf_target.unwrap_or(5).clamp(3, 8) as usize;
            Some(total_goal.saturating_sub(pfs_count).max(3))
        } else {
            None
        };
        let reserve = if booked.is_some() {
            0
        } else if (self.orbital_goal.is_some() || midgame_orbital_goal.is_some())
            && !self.worker_raid
            && !self.shelter
        {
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
        let goal_count = booked.map_or_else(
            || midgame_orbital_goal.unwrap_or_else(|| self.orbital_goal.unwrap_or(1) as usize),
            |job| job.step.target_count as usize,
        );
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
            || orbitals_count >= goal_count
        {
            return None;
        }
        let home = mothman::local::building::home_hall(world).map(|h| (h.x, h.y));
        let has_ebay = world
            .allies
            .values()
            .any(|u| u.kind == ENGINEERING_BAY && ready(u));
        // Once >= 3 Orbitals are online and Engineering Bay is ready, let outermost 4th+ bare CCs
        // fortify into Planetary Fortresses first while inner/macro CCs upgrade to Orbitals.
        let mut candidates: Vec<_> = self
            .workers
            .physical_slots()
            .filter(|slot| {
                world.allies.get(&slot.producer.0).is_some_and(|u| {
                    u.kind == COMMAND_CENTER
                        && ready(u)
                        && !(orbitals_count >= 3
                            && has_ebay
                            && pfs_count < 2
                            && home.is_some_and(|(hx, hy)| (u.x - hx).hypot(u.y - hy) > 36.0))
                })
            })
            .collect();
        if let Some((hx, hy)) = home {
            candidates.sort_by(|a, b| {
                let ua = &world.allies[&a.producer.0];
                let ub = &world.allies[&b.producer.0];
                (ua.x - hx)
                    .hypot(ua.y - hy)
                    .total_cmp(&(ub.x - hx).hypot(ub.y - hy))
                    .then(a.producer.0.cmp(&b.producer.0))
            });
        }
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

    /// Upgrade an outer 4th+ bare Command Center (18) to a 0-supply Planetary Fortress (130)
    /// once Engineering Bay (22) is complete and >= 2 Orbitals are already online (strictly
    /// past 5:00 so certified openings stay untouched).
    pub(super) fn planetary_fortress_purchase(
        &self,
        world: &World,
        data: &UnitData,
        bank: Resources,
        natural: super::super::natural::Action,
    ) -> Option<(u32, Resources, Vec<ProductionSlot>)> {
        if self.race != WorkerRace::Terran
            || !self.early_midgame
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
        if !world
            .allies
            .values()
            .any(|u| u.kind == ENGINEERING_BAY && ready(u))
        {
            return None;
        }
        let orbitals = world
            .allies
            .values()
            .filter(|u| live(u) && matches!(u.kind, ORBITAL | ORBITAL_FLYING))
            .count();
        let total_halls = world
            .allies
            .values()
            .filter(|u| {
                live(u)
                    && matches!(
                        u.kind,
                        COMMAND_CENTER | ORBITAL | ORBITAL_FLYING | PLANETARY_FORTRESS
                    )
            })
            .count();
        if orbitals < 2 || total_halls < 4 {
            return None;
        }
        let base = data.units.get(&COMMAND_CENTER)?;
        let pf = data.units.get(&PLANETARY_FORTRESS)?;
        let minerals = pf.mineral_cost.checked_sub(base.mineral_cost)?;
        let gas = pf.vespene_cost.checked_sub(base.vespene_cost)?;
        if pf.ability == 0
            || pf.ability > i32::MAX as u32
            || bank.minerals < minerals
            || bank.gas < gas
        {
            return None;
        }
        let home = mothman::local::building::home_hall(world).map(|h| (h.x, h.y));
        // Pick the outermost idle bare Command Center (farthest from home main).
        let mut candidates: Vec<_> = self
            .workers
            .physical_slots()
            .filter(|slot| {
                world.allies.get(&slot.producer.0).is_some_and(|u| {
                    u.kind == COMMAND_CENTER
                        && ready(u)
                        && u.orders.is_empty()
                        && home.is_none_or(|(hx, hy)| (u.x - hx).hypot(u.y - hy) > 36.0)
                })
            })
            .collect();
        if let Some((hx, hy)) = home {
            candidates.sort_by(|a, b| {
                let ua = &world.allies[&a.producer.0];
                let ub = &world.allies[&b.producer.0];
                (ub.x - hx)
                    .hypot(ub.y - hy)
                    .total_cmp(&(ua.x - hx).hypot(ua.y - hy))
                    .then(a.producer.0.cmp(&b.producer.0))
            });
        }
        (!candidates.is_empty()).then_some((
            pf.ability,
            Resources {
                minerals,
                gas,
                supply_halves: 0,
            },
            candidates,
        ))
    }

    /// Morph a completed Lair (100) into a Hive (101) once Infestation Pit (94) completes
    /// (unlocks Zerg +3 upgrades, Vipers, and Ultralisks; strictly past 5:00).
    pub(super) fn hive_purchase(
        &self,
        world: &World,
        data: &UnitData,
        bank: Resources,
        natural: super::super::natural::Action,
    ) -> Option<(u32, Resources, Vec<ProductionSlot>)> {
        if self.race != WorkerRace::Zerg
            || !self.early_midgame
            || self.threatened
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
        let ready = |u: &mothman::world::Unit| live(u) && u.progress >= 1.;
        if !world
            .allies
            .values()
            .any(|u| u.kind == INFESTATION_PIT && ready(u))
        {
            return None;
        }
        let lair_ty = data.units.get(&LAIR)?;
        let hive_ty = data.units.get(&HIVE)?;
        if hive_ty.ability == 0 || hive_ty.ability > i32::MAX as u32 {
            return None;
        }
        // Only morph 1 Hive; stop if Hive already exists or Lair is morphing.
        let already_hive = world.allies.values().any(|u| {
            live(u)
                && (u.kind == HIVE
                    || (u.kind == LAIR && u.orders.iter().any(|o| o.ability == hive_ty.ability)))
        });
        if already_hive {
            return None;
        }
        let minerals = hive_ty.mineral_cost.saturating_sub(lair_ty.mineral_cost);
        let gas = hive_ty.vespene_cost.saturating_sub(lair_ty.vespene_cost);
        if bank.minerals < minerals || bank.gas < gas {
            return None;
        }
        let candidates: Vec<_> = self
            .queen
            .as_ref()?
            .open_slots()
            .filter(|slot| {
                world
                    .allies
                    .get(&slot.producer.0)
                    .is_some_and(|u| u.kind == LAIR && ready(u) && u.orders.is_empty())
            })
            .collect();
        (!candidates.is_empty()).then_some((
            hive_ty.ability,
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
