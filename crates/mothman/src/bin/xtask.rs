//! Offline evaluation. A policy sees the current observation and the original
//! selection. The counterfactual trace is used only for scoring.
#[path = "xtask/proposals.rs"]
mod proposals;
#[path = "xtask/results.rs"]
mod results;

use mothman::{
    arbitration::{Decision, Frame, Intent},
    tactics::{already_attacking, recovering},
    world::{MapInfo, UnitData, World},
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap, env, error::Error, fs, path::PathBuf, process::Command, time::Instant,
};

type Result<T> = std::result::Result<T, Box<dyn Error>>;

#[derive(Deserialize)]
struct Plan {
    attention_since: Option<u32>,
    games: Vec<Game>,
}
#[derive(Deserialize)]
struct Game {
    name: String,
    path: PathBuf,
    data: PathBuf,
    side: u32,
    start: u32,
    ticks: Vec<u32>,
}
#[derive(Deserialize)]
struct Trace {
    name: String,
    frames: Vec<Step>,
}
#[derive(Deserialize)]
struct Step {
    tick: u32,
    commands: Vec<Order>,
    #[serde(default)]
    proposals: Vec<Proposal>,
}
#[derive(Deserialize)]
struct Proposal {
    group: String,
    ability: u32,
    target: u64,
    units: Vec<u64>,
}
#[derive(Clone, Debug, Deserialize)]
struct Order {
    ability: u32,
    target: u64,
    units: Vec<u64>,
    queued: bool,
    x: f32,
    y: f32,
}

fn signatures(orders: &[Order]) -> Vec<(u32, u64, Vec<u64>, bool, u32, u32)> {
    orders
        .iter()
        .map(|o| {
            let mut units = o.units.clone();
            units.sort_unstable();
            let (x, y) = if o.target == 0 {
                (o.x.to_bits(), o.y.to_bits())
            } else {
                (0, 0)
            };
            (o.ability, o.target, units, o.queued, x, y)
        })
        .collect()
}

fn selection(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    frame: &Step,
) -> (Vec<Order>, Vec<u64>) {
    let mut admitted = Frame::default();
    let mut commands = frame.commands.clone();
    let mut held = Vec::new();
    for cmd in &mut commands {
        if cmd.queued || !matches!(cmd.ability, 23 | 3674) || cmd.target == 0 {
            continue;
        }
        let before = cmd.units.len();
        cmd.units.retain(|tag| {
            let defense = frame.proposals.iter().any(|p| {
                p.group == "home-defense"
                    && matches!(p.ability, 23 | 3674)
                    && p.target == cmd.target
                    && p.units.contains(tag)
            });
            if !defense {
                return true;
            }
            let protected = world
                .allies
                .get(tag)
                .is_some_and(|unit| recovering(world, data, map, unit));
            // The original scheduler already funded this group.
            let verdict = admitted.admit(*tag, Intent::Routine, true, protected);
            if verdict == Decision::ContinueRecovery {
                held.push(*tag);
            }
            verdict.emits()
        });
        if cmd.units.len() < before && already_attacking(world, &cmd.units, cmd.target) {
            cmd.units.clear();
        }
    }
    commands.retain(|c| !c.units.is_empty());
    (commands, held)
}

fn read<T: serde::de::DeserializeOwned>(path: impl AsRef<std::path::Path>) -> Result<T> {
    Ok(serde_json::from_slice(&fs::read(path)?)?)
}

fn compare(plan: &str, baseline: &str, reference: &str, first_only: bool) -> Result<()> {
    let plan: Plan = read(plan)?;
    let base: Vec<Trace> = read(baseline)?;
    let revised: Vec<Trace> = read(reference)?;
    if plan.games.is_empty() || plan.games.len() != base.len() || base.len() != revised.len() {
        return Err("require exactly one trace and reference per game".into());
    }
    let mut frames = 0;
    let mut requests = 0;
    let mut times = vec![];
    let mut mismatches = 0;
    let mut summaries = vec![];
    for ((game, b), r) in plan.games.iter().zip(&base).zip(&revised) {
        if b.name != game.name
            || r.name != game.name
            || b.frames.is_empty()
            || b.frames.len() != r.frames.len()
        {
            return Err(format!("unaligned trace for {}", game.name).into());
        }
        let data = UnitData::decode(&fs::read(&game.data)?)?;
        let map = MapInfo::decode(&fs::read(game.path.join("info.pb"))?)?;
        let sent: BTreeMap<u32, Vec<Order>> = read(game.path.join("sent.json"))?;
        let mut changes = vec![];
        let mut differences = vec![];
        let first_tick = plan.attention_since.unwrap_or(game.start);
        let ticks = game.ticks.iter().copied().filter(|t| *t >= first_tick);
        if !ticks.eq(b.frames.iter().map(|frame| frame.tick)) {
            return Err(format!("incomplete frame sequence for {}", game.name).into());
        }
        let covered: std::collections::HashSet<_> = b.frames.iter().map(|f| f.tick).collect();
        if sent.iter().any(|(tick, orders)| {
            *tick >= first_tick && !orders.is_empty() && !covered.contains(tick)
        }) {
            return Err(format!("unaccounted proxy request in {}", game.name).into());
        }
        let mut last = None;
        for (step, expected) in b.frames.iter().zip(&r.frames) {
            let tick = step.tick;
            if tick != expected.tick || last.is_some_and(|t| tick <= t) {
                return Err(format!("unaligned tick in {} at {tick}", game.name).into());
            }
            last = Some(tick);
            let recorded = sent.get(&tick).map(Vec::as_slice).unwrap_or_default();
            if signatures(&step.commands) != signatures(recorded) {
                return Err(
                    format!("baseline differs from proxy in {} at {tick}", game.name).into(),
                );
            }
            requests += recorded.len();
            let bytes = fs::read(game.path.join(format!("{tick}.pb")))?;
            let start = Instant::now();
            let world = World::decode(&bytes, game.side)?;
            if world.tick != tick {
                return Err(format!("wrong observation for {tick}").into());
            }
            let (output, held) = selection(&world, &data, &map, step);
            times.push(start.elapsed().as_nanos());
            frames += 1;
            let actual = signatures(&output);
            if actual != signatures(recorded) {
                changes.push(
                    json!({"tick":tick,"since_release":i64::from(tick)-i64::from(game.start),
                    "continued_recovery":held}),
                );
            }
            let wanted = signatures(&expected.commands);
            if actual != wanted {
                mismatches += 1;
                differences.push(json!({"tick":tick,"actual":actual,"expected":wanted}));
            }
        }
        if first_only {
            changes.truncate(1);
            differences.truncate(1);
        }
        summaries.push(json!({"game":game.name,"changes":changes,"differences":differences}));
    }
    times.sort_unstable();
    let percentile = |n: usize| times[(times.len() * n).div_ceil(100) - 1] as f64 / 1000.0;
    let report: Value = json!({"frames":frames,"recorded_requests":requests,"different_frames":mismatches,
        "decode_and_selection_us":{"p50":percentile(50),"p99":percentile(99)},"games":summaries});
    println!("{}", serde_json::to_string_pretty(&report)?);
    if mismatches != 0 {
        return Err(format!("{mismatches} frames differ from reference").into());
    }
    Ok(())
}

/// Include the pre-fight observations so each match starts with its own
/// scouting history. No later observation is used to reconstruct a gap.
fn contacts(path: &str) -> Result<()> {
    let plan: Plan = read(path)?;
    let mut games = Vec::new();
    for game in plan.games {
        let data = UnitData::decode(&fs::read(game.data)?)?;
        let mut history = mothman::owm::OwmContactHistory::default();
        let mut first = None;
        let mut remembered = 0;
        let mut unseen_only = 0;
        let mut peak = 0;
        if game.ticks.is_empty() || game.ticks.windows(2).any(|pair| pair[0] >= pair[1]) {
            return Err(format!("missing or unordered observations in {}", game.name).into());
        }
        for &tick in &game.ticks {
            let input = fs::read(game.path.join(format!("{tick}.pb")))?;
            let world = World::decode(&input, game.side)?;
            if world.tick != tick {
                return Err(format!("wrong observation for {tick}").into());
            }
            history.observe(&world, &data);
            let unseen = history.unseen_count();
            if unseen > 0 {
                remembered += 1;
                peak = peak.max(unseen);
                let visible = history.current();
                if visible.valued_contacts + visible.unvalued_contacts == 0 {
                    unseen_only += 1;
                }
                first.get_or_insert_with(|| {
                    json!({"tick":tick,"visible":visible,
                    "unseen":unseen,"retained_weighted":history.retained_weighted()})
                });
            }
        }
        games.push(
            json!({"game":game.name,"frames":game.ticks.len(),"first":first,
            "with_unseen":remembered,"unseen_only":unseen_only,"peak_unseen":peak}),
        );
    }
    println!("{}", json!({"games":games}));
    Ok(())
}

fn benchmark(path: &str) -> Result<()> {
    let plan: Plan = read(path)?;
    let mut decode = Vec::new();
    let mut plan_us = Vec::new();
    let mut commands = 0;
    let mut active = 0;
    for game in plan.games {
        let data = UnitData::decode(&fs::read(game.data)?)?;
        let map = MapInfo::decode(&fs::read(game.path.join("info.pb"))?)?;
        for tick in game.ticks.into_iter().filter(|&t| t >= game.start) {
            let input = fs::read(game.path.join(format!("{tick}.pb")))?;
            let clock = Instant::now();
            let world = World::decode(&input, game.side)?;
            decode.push(clock.elapsed().as_nanos());
            if world.tick != tick {
                return Err(format!("wrong observation for {tick}").into());
            }
            let mut guards: Vec<_> = world
                .allies
                .values()
                .filter(|u| matches!(u.kind, 74 | 83 | 311))
                .map(|u| u.tag)
                .collect();
            guards.sort_unstable();
            if guards.is_empty() {
                continue;
            }
            let clock = Instant::now();
            let proposals =
                std::hint::black_box(mothman::defense::plan(&world, &data, &map, &guards));
            plan_us.push(clock.elapsed().as_nanos());
            active += 1;
            commands += proposals.len();
        }
    }
    if active == 0 {
        return Err("no live Protoss guards in benchmark".into());
    }
    fn stats(mut samples: Vec<u128>) -> Value {
        samples.sort_unstable();
        let p = |n: usize| samples[(n * samples.len()).div_ceil(100) - 1] as f64 / 1000.0;
        json!({"frames":samples.len(),"p50_us":p(50),"p99_us":p(99),"max_us":p(100)})
    }
    println!(
        "{}",
        json!({"decode":stats(decode),"guard_planning":stats(plan_us),"proposals":commands})
    );
    Ok(())
}

fn main() -> Result<()> {
    let args: Vec<_> = env::args().skip(1).collect();
    match args.as_slice() {
        [cmd, plan, base, reference] if cmd == "replay" => compare(plan, base, reference, false),
        [cmd, flag, plan, base, reference] if cmd == "replay" && flag == "--first-divergence" => {
            compare(plan, base, reference, true)
        }
        [cmd, plan, reference] if cmd == "proposals" => proposals::compare(plan, reference),
        [cmd, plan] if cmd == "contacts" => contacts(plan),
        [cmd, plan] if cmd == "benchmark" => benchmark(plan),
        [cmd, rest @ ..] if cmd == "compare" => results::summarize(rest),
        [cmd, case, rest @ ..]
            if cmd == "drill" && matches!(case.as_str(), "reaper-defense" | "opening") =>
        {
            if case == "reaper-defense" && !rest.iter().any(|arg| arg == "--reapers") {
                return Err("reaper-defense requires --reapers COUNT".into());
            }
            let script = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
                .join("../../tools/eval-loop")
                .join(if case == "opening" {
                    "native_opening.py"
                } else {
                    "branch_drill.py"
                });
            let status = Command::new("python3")
                .arg("-B")
                .arg(script)
                .args(rest)
                .status()?;
            if !status.success() {
                return Err("drill failed".into());
            }
            Ok(())
        }
        [cmd] if cmd == "verify" => {
            let status = Command::new("bash")
                .arg("proof/check.sh")
                .current_dir(env!("CARGO_MANIFEST_DIR"))
                .status()?;
            if !status.success() {
                return Err("AnTT verification failed".into());
            }
            Ok(())
        }
        _ => Err(concat!(
            "usage: cargo xtask replay [--first-divergence] PLAN BASELINE REFERENCE",
            " | proposals PLAN REFERENCE | contacts PLAN | benchmark PLAN | drill (opening|reaper-defense) ARGS | compare TRIAL... | verify"
        )
        .into()),
    }
}
