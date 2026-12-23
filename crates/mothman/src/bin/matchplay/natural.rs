//! A model can nominate the next base. Eligibility and spending remain
//! with the opening controller and the ordinary producer ledger.
use mothman::{
    economy::{Resources, WorkerRace},
    features::PrimarySlots,
    local::goals::{Census, Context, Models},
    owm::{EnemyStructureHistory, EnemyWorkerHistory, OwmContactHistory, OwmScouting},
    world::{UnitData, World},
};
use serde::Serialize;
use std::error::Error;

pub fn allow_natural(
    staffed: bool,
    safe: bool,
    available: bool,
    approved: bool,
    bank: u32,
    cost: u32,
) -> bool {
    available && approved && safe && staffed && bank >= cost
}

pub fn release_claim(
    matching_error: bool,
    builder_dead: bool,
    pending: bool,
    complete: bool,
) -> bool {
    !pending && !complete && (matching_error || builder_dead)
}

fn primary_capacity(race: WorkerRace, bases: u32, open: usize, busy: usize) -> PrimarySlots {
    // Larva spend shares the same three-slot baseline as the live governor.
    let total = if race == WorkerRace::Zerg {
        3. * f64::from(bases.max(1))
    } else {
        (open + busy) as f64
    };
    PrimarySlots::Counts {
        open: open as f64,
        total,
    }
}

#[derive(Default)]
pub struct Planner {
    builder: Option<u64>,
    retry_after: u32,
    models: Option<Models>,
    contacts: OwmContactHistory,
    workers: EnemyWorkerHistory,
    structures: EnemyStructureHistory,
    previous_income: f64,
    credit: f64,
    pub last: Option<Advice>,
}

#[derive(Serialize)]
pub struct Advice {
    pub tick: u32,
    pub estimated_bases: f64,
    pub estimated_army: f64,
    pub visible_weighted: f64,
    pub retained_weighted: f64,
    pub flow: [f64; 6],
    pub credit: f64,
}

impl Planner {
    pub fn new(neural: bool) -> Result<Self, Box<dyn Error>> {
        Ok(Self {
            models: neural.then(Models::load).transpose()?,
            ..Self::default()
        })
    }

    pub fn accepted(&mut self, builder: u64) {
        self.builder = Some(builder);
    }

    fn waiting(&mut self, world: &World, ability: u32, pending: bool, complete: bool) -> bool {
        if let Some(tag) = self.builder {
            let failed = world.action_errors.iter().any(|e| {
                e.unit_tag == Some(tag)
                    && e.ability == Some(u64::from(ability))
                    && e.result.is_some_and(|r| !r.accepted())
            });
            if release_claim(failed, world.dead_units.contains(&tag), pending, complete) {
                self.builder = None;
                // Let the path and worker pool change before trying again.
                self.retry_after = world.tick.saturating_add(24);
            }
        }
        self.builder.is_some() || world.tick < self.retry_after || complete || pending
    }

    pub fn observe(
        &mut self,
        world: &World,
        data: &UnitData,
        frame: &super::macro_plan::Frame,
        bank: Resources,
        hidden: u32,
    ) -> Result<bool, &'static str> {
        let Some(site) = &frame.natural else {
            return Ok(false);
        };
        if self.waiting(
            world,
            site.ability(),
            site.observed_pending(),
            site.goal_already_complete(),
        ) {
            return Ok(false);
        }
        let worker = match frame.race {
            WorkerRace::Zerg => 104,
            WorkerRace::Terran => 45,
            WorkerRace::Protoss => 84,
        };
        let mut kinds = vec![frame.combat.kind()];
        kinds.extend(
            frame
                .advanced
                .iter()
                .chain(frame.queen.iter())
                .map(|a| a.kind()),
        );
        let mut c = Census::observe(world, data, worker, &kinds);
        c.workers += hidden;
        let cost = site.price().minerals;
        if let Some(models) = &self.models {
            self.contacts.observe(world, data);
            let workers = self.workers.observe(world, data);
            self.structures.observe(world, data);
            let scouting = OwmScouting::from_histories(workers, &self.structures, &[]);
            let income = f64::from(
                world
                    .score
                    .as_ref()
                    .and_then(|s| s.collected_minerals)
                    .ok_or("missing mineral income")?,
            );
            if !income.is_finite() || income < self.previous_income {
                return Err("invalid cumulative mineral income");
            }
            let open = if frame.race == WorkerRace::Zerg {
                frame.workers.open_slots().count()
            } else {
                frame.combat.open_slots().count()
            };
            let context = Context {
                world,
                race: frame.race,
                contacts: &self.contacts,
                scouting,
                ready_geysers: u32::from(frame.gas.as_ref().is_some_and(|g| g.completed())),
                ideal_workers: Some(f64::from(frame.workers_wanted + hidden)),
                primary_slots: primary_capacity(
                    frame.race,
                    c.bases,
                    open,
                    frame.combat.occupied_producers().count(),
                ),
                bank,
            };
            let inference = models.evaluate(&context, &c);
            let share = inference.flow[1];
            if !(0.0..=1.0).contains(&share) {
                return Err("invalid expansion allocation");
            }
            // Weight newly collected minerals only once. This is a preference,
            // never an extra balance credited to the physical ledger.
            self.credit += (income - self.previous_income) * share;
            self.previous_income = income;
            self.last = Some(Advice {
                tick: world.tick,
                estimated_bases: inference.prediction.bases,
                estimated_army: inference.prediction.army_unweighted_p50,
                visible_weighted: inference.obs.visible_weighted_army,
                retained_weighted: inference.obs.retained_weighted_army,
                flow: inference.flow,
                credit: self.credit,
            });
        }
        Ok(allow_natural(
            frame.sites > 0 && c.bases == 1 && c.workers >= frame.workers_wanted + hidden,
            c.home_enemy_supply == 0. && c.home_enemy_value == 0.,
            site.open_slots().next().is_some(),
            self.models.is_none() || self.credit >= f64::from(cost),
            bank.minerals,
            cost,
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_a_matching_deferred_failure_reopens_an_unbuilt_site() {
        use mothman::actions::{ActionError, ActionResult};
        let mut p = Planner::default();
        p.accepted(7);
        let mut w = World {
            tick: 40,
            ..Default::default()
        };
        w.action_errors.push(ActionError {
            unit_tag: Some(8),
            ability: Some(318),
            result: Some(ActionResult(208)),
        });
        assert!(p.waiting(&w, 318, false, false));
        w.action_errors[0].unit_tag = Some(7);
        assert!(p.waiting(&w, 319, false, false));
        assert_eq!(p.builder, Some(7));
        assert!(p.waiting(&w, 318, false, false));
        assert_eq!(p.builder, None);
        w.tick = 64;
        w.action_errors.clear();
        assert!(!p.waiting(&w, 318, false, false));
        p.accepted(9);
        w.dead_units.push(9);
        assert!(p.waiting(&w, 318, true, false));
        assert_eq!(p.builder, Some(9));
        assert!(p.waiting(&w, 318, false, true));
    }

    #[test]
    fn one_larva_does_not_mean_all_slots_are_open() {
        for (bases, expected) in [(0, 3.), (1, 3.), (2, 6.)] {
            let PrimarySlots::Counts { open, total } =
                primary_capacity(WorkerRace::Zerg, bases, 1, 0)
            else {
                panic!()
            };
            assert_eq!((open, total), (1., expected));
        }
    }

    #[test]
    fn requires_income_permission_safety_and_a_real_builder() {
        for mask in 0..16 {
            for bank in [399, 400, u32::MAX] {
                assert_eq!(
                    allow_natural(
                        mask & 1 != 0,
                        mask & 2 != 0,
                        mask & 4 != 0,
                        mask & 8 != 0,
                        bank,
                        400
                    ),
                    mask == 15 && bank >= 400
                );
            }
        }
    }
}
