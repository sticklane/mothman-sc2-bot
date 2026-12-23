//! Both the expansion policy and the read-only observer use the same inputs.
//! Each owns its own player-vision history. Only the policy can request spending.
use super::macro_plan::Frame;
use mothman::{
    economy::{Resources, WorkerRace},
    features::PrimarySlots,
    local::goals::{Census, Context, Inference, Models},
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

pub struct Predictor {
    models: Models,
    contacts: OwmContactHistory,
    workers: EnemyWorkerHistory,
    structures: EnemyStructureHistory,
}

impl Predictor {
    pub fn load() -> Result<Self, Box<dyn Error>> {
        Ok(Self {
            models: Models::load()?,
            contacts: Default::default(),
            workers: Default::default(),
            structures: Default::default(),
        })
    }
    pub fn evaluate(
        &mut self,
        world: &World,
        data: &UnitData,
        frame: &Frame,
        bank: Resources,
        hidden: u32,
        c: &Census,
    ) -> Inference {
        self.contacts.observe(world, data);
        let workers = self.workers.observe(world, data);
        self.structures.observe(world, data);
        let scouting = OwmScouting::from_histories(workers, &self.structures, &[]);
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

        self.models.evaluate(&context, c)
    }

    // No mutable planner, ledger or command handle crosses this boundary.
    pub fn snapshot(
        &mut self,
        world: &World,
        data: &UnitData,
        frame: &Frame,
        bank: Resources,
        hidden: u32,
    ) -> Value {
        let c = census(world, data, frame, hidden);
        let i = self.evaluate(world, data, frame, bank, hidden, &c);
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
        json!({
            "tick":world.tick, "workers":c.workers,"bases":c.bases,
            "home_value":c.home_enemy_value,"home_supply":c.home_enemy_supply,
            "visible_weighted":i.obs.visible_weighted_army,"retained_weighted":i.obs.retained_weighted_army,
            "lost":i.lost,"killed":i.killed,
            "owm_features":i.obs.features(),
            "evidence":{"visible":e.visible_army_weighted,"unweighted":e.visible_army_unweighted,
                "bases":e.confirmed_bases,"gases":e.confirmed_gases,"production":e.seen_production,
                "scouted":e.scouted_enemy_main,"upgrades":e.seen_upgrades},
            "prediction":prediction,"goal_features":i.features,"activations":i.goals.as_array(),"flow":i.flow
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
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
