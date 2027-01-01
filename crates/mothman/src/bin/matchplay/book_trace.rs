//! Replay the live production controller against a declarative opening.
//! The caller can opt into ready build steps. This module cannot spend or issue orders.
use mothman::{
    actions::{Action, ActionResult},
    books::{
        Playbook, StepKind, catalog,
        observation::Observation,
        receipts::Receipts,
        symbols,
        transitions::{ScoutSignals, evaluate_with_options, prereqs_ready, trigger_ready},
    },
    world::{UnitData, World},
};
use serde::Serialize;
use serde_json::{Value, json};

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct BookSwitch {
    pub tick: u32,
    pub from: String,
    pub to: String,
    pub reason: &'static str,
}

pub struct Trace {
    active: &'static Playbook,
    initial_id: String,
    observation: Observation,
    receipts: Receipts,
    finished: bool,
    record_trace: bool,
    skip_third_expand: bool,
    switches: Vec<BookSwitch>,
    ready_orders: Vec<u32>,
    pub active_gas_pull: u32,
    pub next: Option<super::macro_plan::book_order::Job>,
    rows: Vec<Value>,
}

impl Trace {
    pub fn new(book: &'static Playbook) -> Self {
        Self {
            active: book,
            initial_id: book.id.clone(),
            observation: Observation::default(),
            receipts: Receipts::default(),
            finished: false,
            record_trace: true,
            skip_third_expand: false,
            switches: Vec::new(),
            ready_orders: Vec::new(),
            active_gas_pull: 0,
            next: None,
            rows: Vec::new(),
        }
    }

    /// Lightweight live-match playbook driver without per-frame JSON trace buffering.
    pub fn new_live(book: &'static Playbook, skip_third_expand: bool) -> Self {
        Self {
            record_trace: false,
            skip_third_expand,
            ..Self::new(book)
        }
    }

    pub fn has_trace(&self) -> bool {
        self.record_trace
    }

    pub fn initial_id(&self) -> &str {
        &self.initial_id
    }

    pub fn switches(&self) -> &[BookSwitch] {
        &self.switches
    }

    /// Switch the active opening book (e.g. once a Random opponent's race is revealed),
    /// preserving live `Observation` and in-flight `Receipts`.
    pub fn switch_book(&mut self, book: &'static Playbook, tick: u32, reason: &'static str) {
        if self.active.id == book.id {
            return;
        }
        self.switches.push(BookSwitch {
            tick,
            from: self.active.id.clone(),
            to: book.id.clone(),
            reason,
        });
        self.active = book;
        self.finished = false;
        self.active_gas_pull = 0;
        self.next = None;
        self.ready_orders.clear();
    }

    pub fn ready(&self, ability: u32) -> bool {
        !self.finished && self.ready_orders.contains(&ability)
    }

    pub fn active_id(&self) -> &str {
        &self.active.id
    }

    pub fn observe(
        &mut self,
        world: &World,
        data: &UnitData,
        hidden: u32,
        safe: bool,
        scouts: ScoutSignals,
    ) {
        if self.finished {
            self.active_gas_pull = 0;
            return;
        }
        self.receipts.reconcile(world);
        let base = self.observation.observe(world, data, hidden, safe);
        let view = self.receipts.projected(&base);
        let book = self.active;
        let skip_third = self.skip_third_expand;
        let front = evaluate_with_options(book, &view, Some(&scouts), skip_third, |id| {
            catalog().lookup(id)
        });
        if front.active_playbook.id != self.active.id {
            self.switches.push(BookSwitch {
                tick: world.tick,
                from: self.active.id.clone(),
                to: front.active_playbook.id.clone(),
                reason: "scout_branch",
            });
        }
        let keep_step = |step: &&&mothman::books::Step| {
            !(skip_third && step.kind == StepKind::Expand && step.target_count >= 3)
        };
        let mut jobs = front.frontier.iter().filter(keep_step).map(|step| {
            super::macro_plan::book_order::Job {
                step,
                following: &front.active_playbook.steps[step.index as usize + 1..],
                triggered: trigger_ready(step, &view),
                ready: prereqs_ready(step, &view),
            }
        });
        self.next = jobs.next().map(|first| {
            jobs.next().map_or(first, |next| {
                first.prefer_parallel(next, mothman::economy::Resources::opening_bank(world, None))
            })
        });
        self.active = front.active_playbook;
        self.finished = front.handoff_active;
        self.active_gas_pull = if self.finished {
            0
        } else {
            front.active_gas_pull_count
        };
        self.ready_orders.clear();
        self.ready_orders.extend(
            front
                .frontier
                .iter()
                .filter(keep_step)
                .filter(|s| trigger_ready(s, &view) && prereqs_ready(s, &view))
                .flat_map(|s| {
                    symbols::command(&s.target_sym)
                        .into_iter()
                        .chain(symbols::warp_in_command(&s.target_sym))
                }),
        );
        if self.record_trace {
            let ready: Vec<_> = self
                .active
                .steps
                .iter()
                .map(|s| (trigger_ready(s, &view), prereqs_ready(s, &view)))
                .collect();
            let steps: Vec<_> = front.frontier.iter().map(|s| s.index).collect();
            self.rows.push(json!({
                "id": book.id, "world": view, "scouts": scouts,
                "receipts": self.receipts.len(),
                "front": {
                    "active_id": self.active.id, "branch_reason": front.branch_reason,
                    "forced_posture": front.forced_posture, "handoff": self.finished,
                    "steps": steps, "gas_pull": front.active_gas_pull_count
                },
                "readiness": ready, "orders": []
            }));
        }
    }

    // A spending decision may still fail reservation or dispatch.
    pub fn note_choice(&mut self, tick: u32, choice: &'static str) {
        if !self.record_trace {
            return;
        }
        if let Some(row) = self.rows.last_mut()
            && row["world"]["frame"] == tick
        {
            row["choice"] = json!(choice);
        }
    }

    pub fn record(&mut self, world: &World, action: &Action, production: bool, code: i32) {
        let Action::UnitCommand {
            tags,
            ability,
            target,
            queue,
        } = action
        else {
            return;
        };
        let symbol = symbols::ability(*ability);
        if self.record_trace {
            let Some(row) = self.rows.last_mut() else {
                return;
            };
            if row["world"]["frame"] != world.tick {
                return;
            }
            if production {
                row["orders"].as_array_mut().unwrap().push(json!({
                    "ability":ability, "tags":tags, "queue":queue, "code":code, "symbol":symbol
                }));
            }
        }
        if *queue || !ActionResult(code).accepted() || self.finished {
            return;
        }
        // A successful command to an actor supersedes its old primary even
        // if the new order was issued outside the production controller.
        let step = self.active.steps.iter().find(|s| {
            Some(s.target_sym.as_str()) == symbol
                && (symbols::command(&s.target_sym) == Some(*ability)
                    || symbols::warp_in_command(&s.target_sym) == Some(*ability))
        });
        for &tag in tags {
            if production && let Some(step) = step {
                self.receipts.accepted(world, tag, *ability, *target, step);
            } else {
                self.receipts.replaced(tag);
            }
        }
    }

    pub fn finish(self) -> Value {
        Value::Array(self.rows)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Unit, UnitType};

    #[test]
    fn live_trace_switches_books_preserving_receipts_and_skips_third_expand() {
        let zvp = catalog().lookup("ZvP-16-HATCH-ROACH-HYDRA").unwrap();
        let zvt = catalog().lookup("ZvT-16-HATCH-MACRO").unwrap();
        let mut trace = Trace::new_live(zvp, true);
        assert!(!trace.has_trace());
        assert_eq!(trace.initial_id(), "ZvP-16-HATCH-ROACH-HYDRA");
        let mut world = World {
            tick: 240,
            food_used: 13,
            food_cap: 14,
            minerals: 100,
            ..Default::default()
        };
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 86,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        world.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 151,
                health: 25.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        world.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 106,
                health: 200.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let mut data = UnitData::default();
        data.units.insert(
            106,
            UnitType {
                ability: 1344,
                mineral_cost: 100,
                food_provided: 8.0,
                ..Default::default()
            },
        );
        trace.observe(&world, &data, 0, true, ScoutSignals::default());
        assert_eq!(trace.next.unwrap().step.target_sym, "overlord");
        trace.record(
            &world,
            &Action::UnitCommand {
                ability: 1344,
                tags: vec![2],
                target: mothman::actions::Target::None,
                queue: false,
            },
            true,
            1,
        );
        trace.switch_book(zvt, 300, "enemy_race_revealed");
        assert_eq!(trace.active_id(), "ZvT-16-HATCH-MACRO");
        assert_eq!(trace.switches().len(), 1);
        assert_eq!(trace.switches()[0].reason, "enemy_race_revealed");
        world.tick = 300;
        trace.observe(&world, &data, 0, true, ScoutSignals::default());
        // Overlord receipt survived the book switch (1 live + 1 receipt == 2), so frontier advances past step 0!
        assert_eq!(trace.next.unwrap().step.target_sym, "hatchery");
        assert_eq!(trace.finish(), Value::Array(Vec::new()));
    }

    #[test]
    fn w31_skip_third_expand_continues_non_expand_steps_instead_of_finishing_at_217() {
        let zvt = catalog().lookup("ZvT-16-HATCH-MACRO").unwrap();
        let mut trace = Trace::new_live(zvt, true);
        let mut world = World {
            tick: 3_068,
            food_used: 24,
            food_cap: 36,
            minerals: 150,
            ..Default::default()
        };
        for (tag, kind) in [
            (1, 86),
            (2, 86),
            (3, 88),
            (4, 89),
            (5, 106),
            (6, 106),
            (7, 106),
            (8, 126),
            (9, 126),
            (10, 105),
            (11, 105),
            (12, 105),
            (13, 105),
        ] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    health: 100.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        world.upgrades.push(66);
        let mut data = UnitData::default();
        for kind in [86, 88, 89] {
            data.units.insert(
                kind,
                UnitType {
                    structure: true,
                    ..Default::default()
                },
            );
        }
        trace.observe(&world, &data, 0, true, ScoutSignals::default());
        assert!(
            !trace.finished,
            "skip_third_expand must NOT finish Zerg opening book at 2:17 when steps 9..17 remain"
        );
        let next = trace.next.expect("step 9 queen x3 must be queued next");
        assert_eq!(next.step.target_sym, "queen");
        assert_eq!(next.step.target_count, 3);
    }
}
