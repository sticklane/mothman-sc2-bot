//! Compare complete, paired, restart-verified Reaper defense runs.
use super::{Result, read};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::HashSet;

#[derive(Deserialize)]
struct Trial {
    status: String,
    seed: u32,
    reapers: u32,
    horizon: u32,
    flank: bool,
    split: bool,
    battery: bool,
    before_build: String,
    after_build: String,
    rust_guards: String,
    rust_guards_sha256: Option<String>,
    keep_guard_spells: bool,
    caps: Option<[f64; 3]>,
    dispatch: Option<Receipts>,
    native_exchanges: Option<usize>,
    from_release: bool,
    start: State,
    before: State,
    after: State,
    trace: Pair,
    rejected: Vec<Value>,
    first_order_change: Option<u32>,
}

#[derive(Deserialize)]
struct Receipts {
    plans: usize,
    requests: usize,
    commands: usize,
    accepted: usize,
    rejected: usize,
}

impl Receipts {
    fn agrees(&self, frames: &[Frame]) -> bool {
        self.plans == frames.len()
            && self.requests == frames.iter().filter(|f| !f.orders.is_empty()).count()
            && self.commands == frames.iter().map(|f| f.orders.len()).sum::<usize>()
            && self.accepted == self.commands
            && self.rejected == 0
    }
}

#[derive(Deserialize)]
struct State {
    workers: i64,
    minerals: i64,
    adepts: i64,
    reaper_deaths: Option<std::collections::BTreeMap<u64, u32>>,
}
#[derive(Deserialize)]
struct Pair {
    before: Vec<Frame>,
    after: Vec<Frame>,
}
#[derive(Deserialize)]
struct Frame {
    elapsed: u32,
    rejected: Vec<Value>,
    raid_fallback: bool,
    orders: Vec<Value>,
}

#[derive(Default, Serialize)]
struct Summary {
    workers_lost: i64,
    mineral_change: i64,
    guards_lost: i64,
    requests: usize,
    raid_fallbacks: usize,
    death_traces: usize,
    observed_reaper_deaths: usize,
}

impl Summary {
    fn add(&mut self, start: &State, end: &State, frames: &[Frame], horizon: u32) -> Result<()> {
        if horizon == 0
            || !horizon.is_multiple_of(4)
            || frames.len() != horizon as usize / 4
            || frames
                .iter()
                .enumerate()
                .any(|(i, f)| f.elapsed as usize != i * 4 || !f.rejected.is_empty())
        {
            return Err("incomplete trace or rejected command".into());
        }
        self.workers_lost += start.workers - end.workers;
        self.mineral_change += end.minerals - start.minerals;
        self.guards_lost += start.adepts - end.adepts;
        if let Some(deaths) = &end.reaper_deaths {
            self.death_traces += 1;
            self.observed_reaper_deaths += deaths.len();
        }
        self.requests += frames.iter().map(|f| f.orders.len()).sum::<usize>();
        self.raid_fallbacks += frames.iter().filter(|f| f.raid_fallback).count();
        Ok(())
    }
}

pub(super) fn summarize(paths: &[String]) -> Result<()> {
    let mut base = Summary::default();
    let mut candidate = Summary::default();
    let mut seen = HashSet::new();
    let mut build = None;
    let mut rows = Vec::new();
    for path in paths {
        let t: Trial = read(path)?;
        if t.status != "verified" || !t.from_release || !t.rejected.is_empty() {
            return Err(format!("unverified or incomplete pair in {path}").into());
        }
        if let Some(calls) = t.native_exchanges
            && t.dispatch
                .as_ref()
                .is_none_or(|d| calls < d.plans + d.requests)
        {
            return Err("incomplete native SC2 exchange count".into());
        }
        if t.dispatch.is_some() != t.caps.is_some()
            || t.dispatch
                .as_ref()
                .is_some_and(|d| !d.agrees(&t.trace.after))
        {
            return Err(format!("missing or inconsistent Rust acknowledgements in {path}").into());
        }
        let identity = (
            t.before_build,
            t.after_build,
            t.rust_guards,
            t.rust_guards_sha256,
            t.keep_guard_spells,
            t.caps,
            t.native_exchanges.is_some(),
            t.horizon,
        );
        if build.get_or_insert(identity.clone()) != &identity {
            return Err(format!("incompatible builds or horizons in {path}").into());
        }
        if !seen.insert((t.seed, t.reapers, t.flank, t.split, t.battery)) {
            return Err(format!("duplicate start in {path}").into());
        }
        base.add(&t.start, &t.before, &t.trace.before, t.horizon)?;
        candidate.add(&t.start, &t.after, &t.trace.after, t.horizon)?;
        let first = |s: &State| {
            s.reaper_deaths
                .as_ref()
                .and_then(|d| d.values().copied().min())
        };
        rows.push(
            json!({"file":path,"first_order_change":t.first_order_change,
            "first_observed_reaper_death":{"before":first(&t.before),"after":first(&t.after)},
            "extra_workers_saved":t.after.workers-t.before.workers,
            "extra_minerals":t.after.minerals-t.before.minerals}),
        );
    }
    if rows.is_empty() {
        return Err("expected at least one paired trial".into());
    }
    println!(
        "{}",
        serde_json::to_string_pretty(&json!({"pairs":rows,"before":base,"after":candidate}))?
    );
    Ok(())
}

#[test]
fn subtracts_the_starting_bank_and_rejects_short_traces() {
    let mut s = Summary::default();
    let a = State {
        workers: 18,
        minerals: 90,
        adepts: 2,
        reaper_deaths: None,
    };
    let b = State {
        workers: 17,
        minerals: 320,
        adepts: 0,
        reaper_deaths: None,
    };
    assert!(s.add(&a, &b, &[], 4).is_err());
    s.add(
        &a,
        &b,
        &[Frame {
            elapsed: 0,
            rejected: vec![],
            orders: vec![],
            raid_fallback: false,
        }],
        4,
    )
    .unwrap();
    assert_eq!(
        (s.workers_lost, s.mineral_change, s.guards_lost),
        (1, 230, 2)
    );
}

#[test]
fn receipt_totals_must_agree_with_every_emitted_batch() {
    let mut d = Receipts {
        plans: 1,
        requests: 1,
        commands: 2,
        accepted: 2,
        rejected: 0,
    };
    let frames = [Frame {
        elapsed: 0,
        rejected: vec![],
        raid_fallback: false,
        orders: vec![json!({}), json!({})],
    }];
    assert!(d.agrees(&frames));
    d.requests = 2;
    assert!(!d.agrees(&frames));
    d.requests = 1;
    d.accepted = 1;
    d.rejected = 1;
    assert!(!d.agrees(&frames));
}
