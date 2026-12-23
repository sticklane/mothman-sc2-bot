//! The optional observer adds scouting and economic evidence to the baseline.
//! Each owns its own player-vision history. Only the policy can request spending.
use super::macro_plan::Frame;
use mothman::local::income;
use mothman::{
    economy::{Resources, WorkerRace},
    features::{PrimarySlots, Race},
    local::goals::{Census, Context, Governor, Models},
    owm::{EnemyStructureHistory, EnemyWorkerHistory, OwmContactHistory, OwmScouting},
    world::{UnitData, World},
};
use serde_json::{Value, json};
use std::error::Error;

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

pub fn census(world: &World, data: &UnitData, frame: &Frame, hidden: u32) -> Census {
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

    c
}

#[derive(Clone, Copy, serde::Serialize)]
struct Window {
    fallback_tick: u32,
    worker_cap: u32,
}

// Mirror evaluate-macro-goal-directive after the opening has branched.
// The local runner uses the book deadline until an observed exit.
fn remaining(opening: Option<Window>, tick: u32, workers: u32) -> f64 {
    let Some(w) = opening.filter(|w| tick < w.fallback_tick) else {
        return 0.;
    };
    let fraction = f64::from(w.fallback_tick - tick) / f64::from(w.fallback_tick);
    if workers < w.worker_cap {
        0.20 * fraction
    } else {
        fraction
    }
}

pub struct Decision {
    pub row: Value,
    pub prefer_army: bool,
}

pub fn allow_replacement_delay(
    enabled: bool,
    capped: bool,
    reinforcing: bool,
    one_short: bool,
    threatened: bool,
) -> bool {
    enabled && capped && reinforcing && one_short && !threatened
}

pub struct Predictor {
    reached_cap: bool,
    models: Models,
    contacts: OwmContactHistory,
    workers: EnemyWorkerHistory,
    structures: EnemyStructureHistory,
    lines: Vec<(f32, f32)>,
    observed_race: Option<Race>,
}

impl Predictor {
    pub fn load() -> Result<Self, Box<dyn Error>> {
        Ok(Self {
            reached_cap: false,
            models: Models::load()?,
            contacts: Default::default(),
            workers: Default::default(),
            structures: Default::default(),
            lines: Vec::new(),
            observed_race: None,
        })
    }
    pub fn prepare<'a>(
        &'a mut self,
        world: &'a World,
        data: &UnitData,
        frame: &Frame,
        bank: Resources,
        hidden: u32,
        c: &Census,
    ) -> (&'a Models, Context<'a>, usize) {
        self.contacts.observe(world, data);
        let workers = self.workers.observe(world, data);
        self.structures.observe(world, data);
        let scouting = OwmScouting::from_histories(workers, &self.structures, &self.lines);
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
            governor: None,
            enemy_race: self.observed_race.unwrap_or(Race::Unknown),
        };
        (&self.models, context, open)
    }

    // No mutable planner, ledger or command handle crosses this boundary.
    pub fn snapshot(
        &mut self,
        world: &World,
        data: &UnitData,
        frame: &Frame,
        bank: Resources,
        hidden: u32,
        reinforce: bool,
    ) -> Decision {
        if world.tick == 0 {
            self.lines = mothman::local::building::starting_resource_lines(world, data);
            self.observed_race = None;
            self.reached_cap = false;
        }
        if self.observed_race.is_none() {
            self.observed_race = OwmScouting::observed_race(world, data);
        }
        let mut c = census(world, data, frame, hidden);
        let income = income::observe(world, frame.race);
        c.workers = c.workers.max(income.mineral_workers + income.gas_workers);
        let mut commitment_workers = c.workers;
        let mut eligible = false;
        if let Some(o) = frame.opening {
            self.reached_cap |= c.workers >= o.book.worker_cap;
            eligible = allow_replacement_delay(
                reinforce,
                self.reached_cap,
                o.started >= o.book.first_lings && o.started < o.book.total_lings,
                c.workers.checked_add(1) == Some(o.book.worker_cap),
                c.home_enemy_supply > 0. || c.home_enemy_value > 0.,
            );
            if eligible {
                // Keep actual workers for every feature except commitment.
                commitment_workers = o.book.worker_cap;
            }
        }
        let (models, mut context, open) = self.prepare(world, data, frame, bank, hidden, &c);
        let opening = frame.opening.map(|o| Window {
            worker_cap: o.book.worker_cap,
            fallback_tick: o.book.fallback_tick,
        });
        context.governor = Some(Governor {
            income,
            cheese_remaining: remaining(opening, world.tick, commitment_workers),
        });
        // A purchase cap can be below the mineral line's capacity.
        context.ideal_workers = None;
        context.ready_geysers = income.ready_geysers;
        context.primary_slots = PrimarySlots::Counts {
            open: open as f64,
            total: income.total_slots.into(),
        };
        let i = models.evaluate(&context, &c);
        let e = i.obs.direct_evidence();
        let p = i.prediction;
        let mut prediction = vec![
            p.workers,
            p.bases,
            p.gases,
            p.army_weighted_p50,
            p.army_weighted_p80,
            p.army_unweighted_p50,
            p.upgrades,
        ];
        prediction.extend(p.clade_shares);
        let prefer_army = eligible && i.flow[2] > i.flow[0];
        let row = json!({
            "commitment_workers":commitment_workers,"prefer_army":prefer_army,
            "income":income,"opening":opening,
            "observed_race": format!("{:?}", i.obs.enemy_race),
            "minerals":bank.minerals, "gas":bank.gas,
            "open_slots":open,"believed_army":i.believed_army,
            "retained_unweighted": context.contacts.retained_unweighted(),
            "tick":world.tick, "workers":c.workers,"bases":c.bases,
            "home_value":c.home_enemy_value,"home_supply":c.home_enemy_supply,
            "visible_weighted":i.obs.visible_weighted_army,"retained_weighted":i.obs.retained_weighted_army,
            "lost":i.lost,"killed":i.killed,
            "owm_features":i.obs.features(),
            "evidence":{"visible":e.visible_army_weighted,"unweighted":e.visible_army_unweighted,
                "bases":e.confirmed_bases,"gases":e.confirmed_gases,"production":e.seen_production,
                "scouted":e.scouted_enemy_main,"upgrades":e.seen_upgrades},
            "prediction":prediction,"goal_features":i.features,"activations":i.goals.as_array(),"flow":i.flow
        });
        Decision { row, prefer_army }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_one_unthreatened_replacement_can_be_deferred_while_reinforcing() {
        for flags in 0u8..32 {
            assert_eq!(
                allow_replacement_delay(
                    flags & 1 != 0,
                    flags & 2 != 0,
                    flags & 4 != 0,
                    flags & 8 != 0,
                    flags & 16 != 0
                ),
                flags == 15
            );
        }
    }

    #[test]
    fn commitment_ends_on_handoff_and_ramps_at_worker_cap() {
        let w = Some(Window {
            fallback_tick: 8000,
            worker_cap: 14,
        });
        assert_eq!(remaining(None, 4000, 14), 0.);
        assert_eq!(remaining(w, 4000, 13), 0.1);
        assert_eq!(remaining(w, 4000, 14), 0.5);
        assert_eq!(remaining(w, 0, 15), 1.);
        assert_eq!(remaining(w, 8000, 14), 0.);
        assert_eq!(remaining(w, u32::MAX, 14), 0.);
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
}
