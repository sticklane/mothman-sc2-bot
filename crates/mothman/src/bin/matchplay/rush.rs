//! Early mineral-only build goals and the handoff to ordinary macro.
use mothman::economy::{CombatProduction, WorkerRace};
use serde::Serialize;

// Three minutes and thirty seconds on the SC2 game clock.
const DEADLINE: u32 = 4704;
// Six minutes on the SC2 game clock: rush profiles transition seamlessly into full mid-game tech
// past 6:00 without touching any certified 0-5m opening pair.
pub(super) const TRANSITION_TICK: u32 = 8064;

#[derive(Clone, Copy, Serialize)]
pub(super) struct Goal {
    pub worker_cap: u32,
    pub first_supply_at: u32,
    pub first_production_at: u32,
    pub production_sites: u32,
    pub wave_units: u32,
}

impl Goal {
    fn for_race(race: WorkerRace) -> Self {
        let (worker_cap, first_production_at, production_sites, wave_units) = match race {
            WorkerRace::Terran => (14, 13, 4, 10),
            WorkerRace::Protoss => (14, 13, 3, 6),
            WorkerRace::Zerg => (12, 12, 1, 12),
        };
        Self {
            worker_cap,
            // Waiting for supply above the worker cap spends the first
            // combat production cycle on supply instead of the opening wave.
            first_supply_at: 13.min(worker_cap),
            first_production_at,
            production_sites,
            wave_units,
        }
    }

    pub fn wave(self, combat: &CombatProduction) -> (u32, u32, u32) {
        let halves = self.wave_units * combat.price().supply_halves / combat.units_per_command();
        (combat.kind(), halves, 0)
    }
}

#[derive(Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Exit {
    Launched {
        tick: u32,
        live_units: u32,
        ordered_units: usize,
    },
    TimedOut {
        tick: u32,
    },
}

#[derive(Serialize)]
pub(super) struct State {
    goal: Goal,
    exit: Option<Exit>,
}

impl State {
    pub fn new(race: WorkerRace) -> Self {
        Self {
            goal: Goal::for_race(race),
            exit: None,
        }
    }

    pub fn observe(&mut self, tick: u32) -> Option<Goal> {
        if tick >= DEADLINE && self.exit.is_none() {
            self.exit = Some(Exit::TimedOut { tick });
        }
        self.exit.is_none().then_some(self.goal)
    }

    // After the mineral opening, hand the factory and its gas budget back
    // to the normal Terran production planner, including a Random start.
    pub fn plan_factory(&self, race: WorkerRace, gas: bool) -> bool {
        self.exit.is_some() && gas && race == WorkerRace::Terran
    }

    // Past 6:00 (after the rush wave has already exited), unlock full mid-game support tech and
    // upgrades for all rush profiles (PR/TR/ZR/XR) so rush games never stall on Tier-1 past 6m.
    pub fn plan_transition(&self, race: WorkerRace, gas: bool, tick: u32) -> bool {
        self.plan_factory(race, gas) || (self.exit.is_some() && gas && tick >= TRANSITION_TICK)
    }

    pub fn launch_accepted(&mut self, tick: u32, live_units: u32, ordered_units: usize) {
        if self.exit.is_none() {
            self.exit = Some(Exit::Launched {
                tick,
                live_units,
                ordered_units,
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn first_supply_is_reachable_before_training_army() {
        for (race, supply, wave) in [
            (WorkerRace::Zerg, 12, 12),
            (WorkerRace::Protoss, 13, 6),
            (WorkerRace::Terran, 13, 10),
        ] {
            let goal = Goal::for_race(race);
            assert!(goal.first_supply_at <= goal.worker_cap);
            assert_eq!(goal.first_supply_at, supply);
            assert_eq!(goal.wave_units, wave);
        }
    }

    #[test]
    fn each_start_releases_only_on_an_accepted_launch_or_deadline() {
        for (race, wave_units) in [
            (WorkerRace::Terran, 10),
            (WorkerRace::Protoss, 6),
            (WorkerRace::Zerg, 12),
        ] {
            let mut rush = State::new(race);
            assert_eq!(rush.observe(0).unwrap().wave_units, wave_units);
            assert!(rush.observe(DEADLINE - 4).is_some());
            assert!(!rush.plan_factory(race, true));
            rush.launch_accepted(DEADLINE - 4, wave_units, 1);
            assert!(!rush.plan_factory(race, false));
            assert_eq!(rush.plan_factory(race, true), race == WorkerRace::Terran);
            assert_eq!(
                rush.plan_transition(race, true, TRANSITION_TICK - 4),
                race == WorkerRace::Terran
            );
            assert!(rush.plan_transition(race, true, TRANSITION_TICK));
            assert!(!rush.plan_transition(race, false, TRANSITION_TICK));
            assert!(rush.observe(DEADLINE).is_none());
            assert_eq!(
                rush.exit,
                Some(Exit::Launched {
                    tick: DEADLINE - 4,
                    live_units: wave_units,
                    ordered_units: 1,
                })
            );

            let mut interrupted = State::new(race);
            assert!(interrupted.observe(DEADLINE).is_none());
            assert_eq!(
                interrupted.plan_factory(race, true),
                race == WorkerRace::Terran
            );
            interrupted.launch_accepted(DEADLINE + 4, wave_units, 1);
            assert_eq!(interrupted.exit, Some(Exit::TimedOut { tick: DEADLINE }));
        }
    }
}
