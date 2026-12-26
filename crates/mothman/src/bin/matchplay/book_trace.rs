//! Replay the live production controller against a declarative opening.
//! The caller can opt into ready build steps. This module cannot spend or issue orders.
use mothman::{
    actions::{Action, ActionResult},
    books::{
        Playbook, catalog,
        observation::Observation,
        receipts::Receipts,
        symbols,
        transitions::{ScoutSignals, evaluate, prereqs_ready, trigger_ready},
    },
    world::{UnitData, World},
};
use serde_json::{Value, json};

pub struct Trace {
    active: &'static Playbook,
    observation: Observation,
    receipts: Receipts,
    finished: bool,
    ready_orders: Vec<u32>,
    pub next: Option<super::macro_plan::book_order::Job>,
    rows: Vec<Value>,
}

impl Trace {
    pub fn new(book: &'static Playbook) -> Self {
        Self {
            active: book,
            observation: Observation::default(),
            receipts: Receipts::default(),
            finished: false,
            ready_orders: Vec::new(),
            next: None,
            rows: Vec::new(),
        }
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
            return;
        }
        self.receipts.reconcile(world);
        let base = self.observation.observe(world, data, hidden, safe);
        let view = self.receipts.projected(&base);
        let book = self.active;
        let front = evaluate(book, &view, Some(&scouts), |id| catalog().lookup(id));
        let mut jobs = front
            .frontier
            .iter()
            .map(|step| super::macro_plan::book_order::Job {
                step,
                following: &front.active_playbook.steps[step.index as usize + 1..],
                triggered: trigger_ready(step, &view),
                ready: prereqs_ready(step, &view),
            });
        self.next = jobs.next().map(|first| {
            jobs.next().map_or(first, |next| {
                first.prefer_parallel(next, mothman::economy::Resources::opening_bank(world, None))
            })
        });
        self.active = front.active_playbook;
        self.finished = front.handoff_active;
        let ready: Vec<_> = self
            .active
            .steps
            .iter()
            .map(|s| (trigger_ready(s, &view), prereqs_ready(s, &view)))
            .collect();
        let steps: Vec<_> = front.frontier.iter().map(|s| s.index).collect();
        self.ready_orders.clear();
        self.ready_orders.extend(
            front
                .frontier
                .iter()
                .filter(|s| trigger_ready(s, &view) && prereqs_ready(s, &view))
                .flat_map(|s| {
                    symbols::command(&s.target_sym)
                        .into_iter()
                        .chain(symbols::warp_in_command(&s.target_sym))
                }),
        );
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

    // A spending decision may still fail reservation or dispatch.
    pub fn note_choice(&mut self, tick: u32, choice: &'static str) {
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
        let Some(row) = self.rows.last_mut() else {
            return;
        };
        if row["world"]["frame"] != world.tick {
            return;
        }
        let symbol = symbols::ability(*ability);
        if production {
            row["orders"].as_array_mut().unwrap().push(json!({
                "ability":ability, "tags":tags, "queue":queue, "code":code, "symbol":symbol
            }));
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
