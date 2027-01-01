//! Offline projection of the declarative Racket book frontier.

use std::collections::{BTreeMap, BTreeSet};

use super::{BranchAction, CountBasis, Expr, Playbook, Step, StepKind, SwapAddon, TriggerKind};

pub type Counts = BTreeMap<String, u32>;

#[derive(Clone, Debug, Default, serde::Serialize)]
pub struct BookWorld {
    pub frame: u32,
    pub minerals: u32,
    pub gas: u32,
    pub supply_used: u32,
    pub supply_cap: u32,
    pub workers: u32,
    pub ready_bases: u32,
    pub total_bases: u32,
    pub ready_buildings: Counts,
    pub total_buildings: Counts,
    pub live_units: Counts,
    pub produced_units: Counts,
    pub researched_upgrades: BTreeSet<String>,
    pub pending_upgrades: BTreeSet<String>,
    pub natural_safe: bool,
}

#[derive(Clone, Debug, Default, serde::Serialize)]
pub struct ScoutSignals {
    pub enemy_worker_rush: bool,
    pub enemy_early_pool: bool,
    pub enemy_proxy_or_missing_prod: bool,
    pub enemy_cannon_rush: bool,
    pub enemy_one_base_allin: bool,
    pub enemy_one_base_double_gas: bool,
    pub enemy_air_or_cloak_tech: bool,
    pub natural_blocked: bool,
}

#[derive(Debug)]
pub struct BookFront<'a> {
    pub active_playbook: &'a Playbook,
    pub branch_reason: Option<&'a str>,
    pub forced_posture: Option<&'a str>,
    pub handoff_active: bool,
    pub frontier: Vec<&'a Step>,
    pub active_gas_pull_count: u32,
    /// A switch whose destination is absent from the supplied catalog.
    pub unresolved_switch: Option<&'a str>,
    /// A changed cheese book or an abort requiring unplaced proxy cleanup.
    pub cancel_unplaced_proxies: bool,
}

const LOOPS_PER_SECOND: f64 = 22.4;
const MAX_FRONTIER_STEPS: usize = 3;
const RETIRE_SECONDS: f64 = 300.0;
const RETIRE_SUPPLY_MARGIN: f64 = 18.0;
const DEFAULT_GAS_RELEASE_SECONDS: f64 = 210.0;

fn count(counts: &Counts, symbol: &str) -> u32 {
    counts.get(symbol).copied().unwrap_or_default()
}

fn sum(counts: &Counts, symbols: &[&str]) -> u32 {
    symbols.iter().map(|symbol| count(counts, symbol)).sum()
}

const REACTORS: &[&str] = &[
    "barracks-reactor",
    "factory-reactor",
    "starport-reactor",
    "reactor",
];
const TECH_LABS: &[&str] = &[
    "barracks-techlab",
    "factory-techlab",
    "starport-techlab",
    "tech-lab",
    "techlab",
];

fn building_count(counts: &Counts, symbol: &str) -> u32 {
    let equivalent: &[&str] = match symbol {
        "hatchery" => &["hatchery", "lair", "hive"],
        "lair" => return count(counts, "lair").max(count(counts, "hive")),
        "spire" => &["spire", "greater-spire"],
        "command-center" => &[
            "command-center",
            "command-center-flying",
            "orbital-command",
            "orbital-command-flying",
            "planetary-fortress",
        ],
        "orbital-command" => &["orbital-command", "orbital-command-flying"],
        "barracks" => &["barracks", "barracks-flying"],
        "factory" => &["factory", "factory-flying"],
        "starport" => &["starport", "starport-flying"],
        "gateway" => &["gateway", "warp-gate"],
        "barracks-reactor" | "factory-reactor" | "starport-reactor" => &[symbol, "reactor"],
        "barracks-techlab" | "factory-techlab" | "starport-techlab" => {
            &[symbol, "tech-lab", "techlab"]
        }
        "nydus-worm" => &["nydus-worm", "nydus-canal"],
        _ => return count(counts, symbol),
    };
    sum(counts, equivalent)
}

fn unit_count(counts: &Counts, symbol: &str) -> u32 {
    let equivalent: &[&str] = match symbol {
        "siege-tank" => &["siege-tank", "siege-tank-sieged"],
        "viking-fighter" => &["viking-fighter", "viking-assault", "viking"],
        "liberator" => &["liberator", "liberator-ag"],
        "widow-mine" => &["widow-mine", "widow-mine-burrowed"],
        "thor" => &["thor", "thor-ap"],
        "hellion" => &["hellion", "hellbat", "hellion-tank"],
        "lurker" => &[
            "lurker",
            "lurker-mp",
            "lurker-burrowed",
            "lurker-mp-burrowed",
        ],
        "overseer" => &["overseer", "overseer-siege-mode", "overlord-cocoon"],
        "overlord-transport" => &["overlord-transport", "transport-overlord-cocoon"],
        "overlord" => &[
            "overlord",
            "overseer",
            "overseer-siege-mode",
            "overlord-transport",
        ],
        "warp-prism" => &["warp-prism", "warp-prism-phasing"],
        "observer" => &["observer", "observer-siege-mode"],
        _ => return count(counts, symbol),
    };
    sum(counts, equivalent)
}

fn morph_parent(target: &str) -> Option<&'static str> {
    match target {
        "warp-gate" => Some("gateway"),
        "orbital-command" | "planetary-fortress" => Some("command-center"),
        "lair" => Some("hatchery"),
        "hive" => Some("lair"),
        "greater-spire" => Some("spire"),
        _ => None,
    }
}

fn is_unit_morph(target: &str) -> bool {
    matches!(
        target,
        "baneling"
            | "ravager"
            | "lurker"
            | "archon"
            | "brood-lord"
            | "overseer"
            | "overlord-transport"
    )
}

impl BookWorld {
    pub fn elapsed_sec(&self) -> f64 {
        f64::from(self.frame) / LOOPS_PER_SECOND
    }

    fn ready(&self, target: &str) -> bool {
        building_count(&self.ready_buildings, target) > 0
            || unit_count(&self.live_units, target) > 0
            || self.researched_upgrades.contains(target)
    }

    fn started(&self, target: &str) -> bool {
        building_count(&self.total_buildings, target) > 0
            || unit_count(&self.produced_units, target) > 0
            || unit_count(&self.live_units, target) > 0
            || self.researched_upgrades.contains(target)
            || self.pending_upgrades.contains(target)
    }

    fn number(&self, variable: &str) -> f64 {
        f64::from(match variable {
            "workers" => self.workers,
            "minerals" => self.minerals,
            "gas" => self.gas,
            "supply-used" => self.supply_used,
            "supply-cap" => self.supply_cap,
            "ready-bases" => self.ready_bases,
            "total-bases" => self.total_bases,
            "elapsed-sec" => return self.elapsed_sec(),
            _ => 0,
        })
    }

    /// Project each accepted order absent from the current observation exactly once.
    /// Drop acknowledged, rejected, or cancelled orders before passing this list.
    pub fn with_commits(&self, commits: &[CommittedOrder<'_>]) -> Self {
        let mut projected = self.clone();
        for order in commits {
            let step = order.step;
            let target = step.target_sym.as_str();
            let batches = order.batches.max(1);
            match step.kind {
                StepKind::Build | StepKind::Expand | StepKind::Addon => {
                    *projected.total_buildings.entry(target.into()).or_default() += batches;
                    if step.kind == StepKind::Expand {
                        projected.total_bases += batches;
                    }
                }
                StepKind::Morph if !is_unit_morph(target) => {
                    *projected.total_buildings.entry(target.into()).or_default() += batches;
                    if let Some(count) = morph_parent(target)
                        .and_then(|parent| projected.total_buildings.get_mut(parent))
                    {
                        *count = count.saturating_sub(batches);
                    }
                }
                StepKind::Train | StepKind::Morph => {
                    let units = batches * step.tech.spawn_count;
                    *projected.live_units.entry(target.into()).or_default() += units;
                    *projected.produced_units.entry(target.into()).or_default() += units;
                }
                StepKind::Research => {
                    projected.pending_upgrades.insert(target.into());
                }
            }
        }
        projected
    }
}

#[derive(Clone, Copy, Debug)]
pub struct CommittedOrder<'a> {
    pub step: &'a Step,
    pub batches: u32,
}

fn time(expr: &Expr) -> f64 {
    match expr {
        Expr::Number(seconds) => *seconds,
        Expr::Symbol(clock) => clock
            .split_once(':')
            .and_then(|(minutes, seconds)| {
                let sec = seconds.parse::<u32>().ok()?;
                (seconds.len() == 2 && sec < 60)
                    .then_some(f64::from(minutes.parse::<u32>().ok()?) * 60.0 + f64::from(sec))
            })
            .unwrap_or_default(),
        _ => 0.0,
    }
}

fn predicate(
    expr: &Expr,
    world: &BookWorld,
    scouts: Option<&ScoutSignals>,
    all_started: bool,
    all_done: bool,
) -> bool {
    let (op, args) = match expr {
        Expr::Bool(_) => return true,
        Expr::List(form) => match form.split_first() {
            Some((Expr::Symbol(op), args)) => (op.as_str(), args),
            _ => return false,
        },
        _ => return false,
    };
    let recurse = |arg| predicate(arg, world, scouts, all_started, all_done);
    if let Some(scouts) = scouts {
        match (op, args) {
            ("enemy-worker-rush?", []) => return scouts.enemy_worker_rush,
            ("enemy-early-pool?", []) => return scouts.enemy_early_pool,
            ("enemy-early-pool-or-proxy?", []) => {
                return scouts.enemy_early_pool || scouts.enemy_proxy_or_missing_prod;
            }
            ("enemy-proxy-or-missing-prod?", []) => return scouts.enemy_proxy_or_missing_prod,
            ("enemy-cannon-rush?", []) => return scouts.enemy_cannon_rush,
            ("enemy-rush-detected?", []) => {
                return scouts.enemy_early_pool
                    || scouts.enemy_proxy_or_missing_prod
                    || scouts.enemy_cannon_rush
                    || scouts.enemy_one_base_allin
                    || (!world.natural_safe && !scouts.natural_blocked);
            }
            ("enemy-1base-allin?", []) => return scouts.enemy_one_base_allin,
            ("enemy-1base-allin?", [Expr::Symbol(by), at]) if by == "#:by" => {
                return scouts.enemy_one_base_allin && world.elapsed_sec() <= time(at);
            }
            ("enemy-1base-allin-at?", [at]) => {
                return scouts.enemy_one_base_allin && world.elapsed_sec() >= time(at);
            }
            ("enemy-1base-double-gas?", []) => return scouts.enemy_one_base_double_gas,
            ("enemy-air-or-cloak-tech?", []) => return scouts.enemy_air_or_cloak_tech,
            ("natural-blocked?", []) => return scouts.natural_blocked,
            _ => {}
        }
    }
    match (op, args) {
        ("and", args) => args.iter().all(recurse),
        ("or", args) => args.iter().any(recurse),
        ("not", [arg]) => !recurse(arg),
        ("natural-safe?", []) => world.natural_safe,
        ("all-steps-started?", []) => all_started,
        ("all-steps-done?", []) => all_done,
        ("done?" | "ready?", [Expr::Symbol(target)]) => world.ready(target),
        ("started?", [Expr::Symbol(target)]) => world.started(target),
        ("time>=", [at]) => world.elapsed_sec() >= time(at),
        (comparison, [Expr::Symbol(var), Expr::Number(rhs)]) => {
            let lhs = world.number(var);
            match comparison {
                ">=" => lhs >= *rhs,
                "<=" => lhs <= *rhs,
                ">" => lhs > *rhs,
                "<" => lhs < *rhs,
                "=" => lhs == *rhs,
                _ => false,
            }
        }
        _ => false,
    }
}

pub fn trigger_ready(step: &Step, world: &BookWorld) -> bool {
    let trigger = &step.trigger;
    let primary = match trigger.kind {
        TriggerKind::Supply => f64::from(world.supply_used) >= trigger.threshold,
        TriggerKind::MilestoneReady => trigger
            .milestone_sym
            .as_deref()
            .is_none_or(|s| world.ready(s)),
        TriggerKind::MilestoneStarted => trigger
            .milestone_sym
            .as_deref()
            .is_none_or(|s| world.started(s)),
        TriggerKind::GasAtLeast => f64::from(world.gas) >= trigger.threshold,
        TriggerKind::MinAtLeast => f64::from(world.minerals) >= trigger.threshold,
        TriggerKind::TimeAtLeast => world.elapsed_sec() >= trigger.threshold,
    };
    primary
        && trigger
            .guard_sexp
            .as_ref()
            .is_none_or(|expr| predicate(expr, world, None, false, false))
}

pub fn prereqs_ready(step: &Step, world: &BookWorld) -> bool {
    let ready = &world.ready_buildings;
    let live = &world.live_units;
    let prereqs = step.prereqs.iter().all(|p| {
        building_count(ready, p) > 0
            || world.researched_upgrades.contains(p)
            || (step.directives.swap_addon == Some(SwapAddon::Techlab)
                && TECH_LABS[..3].contains(&p.as_str())
                && sum(ready, TECH_LABS) > 0)
    });
    let parent = match (step.kind, step.target_sym.as_str()) {
        (StepKind::Morph, "orbital-command" | "planetary-fortress") => {
            sum(ready, &["command-center", "command-center-flying"]) > 0
        }
        (StepKind::Morph, "lair" | "hive" | "greater-spire" | "warp-gate") => {
            morph_parent(&step.target_sym).is_some_and(|parent| count(ready, parent) > 0)
        }
        (StepKind::Morph, "archon") => sum(live, &["high-templar", "dark-templar"]) >= 2,
        (StepKind::Morph, _) => unit_count(live, &step.producer_slot) > 0,
        _ => true,
    };
    prereqs && parent
}

fn satisfied(step: &Step, world: &BookWorld, swap_reactor: bool, swap_tech_lab: bool) -> bool {
    let target = step.target_sym.as_str();
    let wanted = step.target_count;
    let structures = &world.total_buildings;
    let live = unit_count(&world.live_units, target);
    let produced = unit_count(&world.produced_units, target);
    let supply_trigger = step.trigger.kind == TriggerKind::Supply;
    let retire = (supply_trigger
        && f64::from(world.supply_used) >= step.trigger.threshold + RETIRE_SUPPLY_MARGIN)
        || world.elapsed_sec() >= RETIRE_SECONDS;

    match step.kind {
        StepKind::Expand => world.total_bases >= wanted,
        StepKind::Build if target == "nydus-worm" => {
            building_count(structures, target).max(produced).max(live) >= wanted
        }
        StepKind::Build => building_count(structures, target) >= wanted,
        StepKind::Addon => {
            let direct = building_count(structures, target);
            let swapped = if swap_reactor && REACTORS[..3].contains(&target) {
                sum(structures, REACTORS)
            } else if swap_tech_lab && TECH_LABS[..3].contains(&target) {
                sum(structures, TECH_LABS)
            } else {
                0
            };
            direct.max(swapped) >= wanted
        }
        StepKind::Morph if !is_unit_morph(target) => building_count(structures, target) >= wanted,
        StepKind::Research => {
            world.researched_upgrades.contains(target) || world.pending_upgrades.contains(target)
        }
        StepKind::Train if target == "overlord" => {
            live.max(produced) >= wanted
                || (supply_trigger && f64::from(world.supply_cap) >= step.trigger.threshold + 10.0)
        }
        StepKind::Train | StepKind::Morph if step.count_basis == CountBasis::ProducedOrRetire => {
            live.max(produced) >= wanted || retire
        }
        StepKind::Train | StepKind::Morph => live >= wanted,
    }
}

fn ground_only(book: &Playbook) -> bool {
    const ANTIAIR: &[&str] = &[
        "marine",
        "ghost",
        "cyclone",
        "widow-mine",
        "thor",
        "thor-ap",
        "viking-fighter",
        "viking",
        "liberator",
        "battlecruiser",
        "stalker",
        "sentry",
        "archon",
        "phoenix",
        "void-ray",
        "tempest",
        "carrier",
        "mothership",
        "queen",
        "hydralisk",
        "mutalisk",
        "corruptor",
        "infestor",
        "viper",
    ];
    !book
        .handoff
        .base_comp
        .iter()
        .any(|(unit, weight)| ANTIAIR.contains(&unit.as_str()) && *weight > 0.0)
}

/// Evaluate a snapshot against the catalog. The caller supplies accepted orders,
/// scouted signals and book identity from its current match state.
pub fn evaluate<'a>(
    book: &'a Playbook,
    world: &BookWorld,
    scouts: Option<&ScoutSignals>,
    lookup: impl Fn(&str) -> Option<&'a Playbook>,
) -> BookFront<'a> {
    evaluate_with_options(book, world, scouts, false, lookup)
}

/// Evaluate a snapshot with optional `skip_third_expand` (for 2-base timing playbooks):
/// any `Expand` step with `target_count >= 3` is treated as skipped/satisfied so the
/// frontier cleanly advances through all remaining non-expand steps instead of stalling
/// or triggering a premature handoff.
pub fn evaluate_with_options<'a>(
    book: &'a Playbook,
    world: &BookWorld,
    scouts: Option<&ScoutSignals>,
    skip_third_expand: bool,
    lookup: impl Fn(&str) -> Option<&'a Playbook>,
) -> BookFront<'a> {
    let cheese_switch = book.cheese_meta.as_ref().and_then(|meta| {
        let followup = meta.followup_build_id.as_deref()?;
        if meta.fallback_macro_sec > 0.0 && world.elapsed_sec() >= meta.fallback_macro_sec {
            Some((followup, "cheese-fallback-followup"))
        } else if scouts.is_some_and(|s| s.enemy_air_or_cloak_tech) && ground_only(book) {
            Some((followup, "enemy-air-or-cloak-tech?"))
        } else {
            None
        }
    });
    let mut active = book;
    let mut branch_reason = None;
    let mut forced_posture = None;
    let mut aborted = false;
    let mut unresolved_switch = None;
    let mut switch = cheese_switch.map(|(target, reason)| (target, reason, None));
    if cheese_switch.is_none()
        && let Some(scouts) = scouts
        && let Some(branch) = book
            .branches
            .iter()
            .find(|branch| predicate(&branch.predicate_sexp, world, Some(scouts), false, false))
    {
        let reason = match &branch.predicate_sexp {
            Expr::List(parts) => match parts.first() {
                Some(Expr::Symbol(head)) => head,
                _ => "reactive-branch",
            },
            Expr::Symbol(symbol) => symbol,
            _ => "reactive-branch",
        };
        match branch.action_kind {
            BranchAction::AbortToHandoff => {
                aborted = true;
                branch_reason = Some(reason);
                forced_posture = branch.posture.as_deref();
            }
            BranchAction::SwitchPlaybook => {
                switch = branch
                    .target_build_id
                    .as_deref()
                    .map(|target| (target, reason, branch.posture.as_deref()));
            }
        }
    }
    if let Some((target, reason, posture)) = switch {
        match lookup(target) {
            Some(next) if !next.id.eq_ignore_ascii_case(&book.id) => {
                active = next;
                branch_reason = Some(reason);
                forced_posture = posture;
            }
            Some(_) => {}
            None => unresolved_switch = Some(target),
        }
    }

    let steps = &active.steps;
    let has_swap = |addon| {
        steps
            .iter()
            .any(|step| step.directives.swap_addon == Some(addon))
    };
    let swap_reactor = has_swap(SwapAddon::Reactor);
    let swap_tech_lab = has_swap(SwapAddon::Techlab);
    let is_skipped =
        |step: &Step| skip_third_expand && step.kind == StepKind::Expand && step.target_count >= 3;
    let is_satisfied =
        |step| is_skipped(step) || satisfied(step, world, swap_reactor, swap_tech_lab);
    let mut pending = steps.iter().filter(|step| !is_satisfied(*step));
    let first = pending.next();
    let all_started = first.is_none();
    let all_done = all_started
        && steps
            .iter()
            .all(|step| is_skipped(step) || world.ready(&step.target_sym));
    let handoff = aborted
        || all_started
        || predicate(&active.handoff.at_sexp, world, None, all_started, all_done);

    let mut result = BookFront {
        active_playbook: active,
        branch_reason,
        forced_posture,
        handoff_active: handoff,
        frontier: Vec::new(),
        active_gas_pull_count: 0,
        unresolved_switch,
        cancel_unplaced_proxies: book.cheese_meta.is_some()
            && (aborted || !active.id.eq_ignore_ascii_case(&book.id)),
    };
    if handoff {
        return result;
    }
    if let Some(first) = first {
        result.frontier.push(first);
        let mut used_slots = BTreeSet::from([first.producer_slot.as_str()]);
        let mut previous = first;
        for step in pending.take(MAX_FRONTIER_STEPS - 1) {
            let slot = step.producer_slot.as_str();
            if !previous.directives.parallel
                && (used_slots.contains(slot)
                    || !trigger_ready(step, world)
                    || !prereqs_ready(step, world))
            {
                break;
            }
            result.frontier.push(step);
            used_slots.insert(slot);
            previous = step;
        }
    }

    let cap_release = active.handoff.worker_cap_release_sec;
    let gas_release = if active.cheese_meta.is_some() && cap_release > 0.0 {
        cap_release
    } else {
        DEFAULT_GAS_RELEASE_SECONDS
    };
    if world.elapsed_sec() < gas_release {
        for step in steps {
            let directives = &step.directives;
            let satisfied = is_satisfied(step);
            if directives.resaturate_gas && (satisfied || trigger_ready(step, world)) {
                result.active_gas_pull_count = 0;
            } else if directives.pull_off_gas > 0 && satisfied {
                result.active_gas_pull_count = directives.pull_off_gas;
            }
        }
    }
    result
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BuildOrderStatus {
    WalkingToReveal,
    IssuedBuild,
    FoundationPlaced,
}

#[derive(Clone, Copy, Debug)]
pub struct BuildOrderSite {
    pub status: BuildOrderStatus,
    pub kind: StepKind,
    pub proxy: bool,
    pub builder_tag: u64,
}

pub fn release_proxy(build: bool, proxy: bool, placed: bool) -> bool {
    build && proxy && !placed
}

/// On fallback, release walking and issued proxy builds and return their builder tags.
/// Preserve expansions and any order whose foundation is already placed.
pub fn cancel_unplaced_proxy_orders<T>(
    orders: &mut Vec<T>,
    site_of: impl Fn(&T) -> BuildOrderSite,
) -> BTreeSet<u64> {
    let mut recall = BTreeSet::new();
    orders.retain(|order| {
        let site = site_of(order);
        let placed = match site.status {
            BuildOrderStatus::WalkingToReveal | BuildOrderStatus::IssuedBuild => false,
            BuildOrderStatus::FoundationPlaced => true,
        };
        let cancel = release_proxy(site.kind == StepKind::Build, site.proxy, placed);
        if cancel && site.builder_tag != 0 {
            recall.insert(site.builder_tag);
        }
        !cancel
    });
    recall
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::books::catalog;

    fn run<'a>(
        book: &'a Playbook,
        world: &BookWorld,
        scouts: Option<&ScoutSignals>,
    ) -> BookFront<'a> {
        evaluate(book, world, scouts, |id| catalog().lookup(id))
    }

    #[test]
    fn warp_gate_morph_requires_a_gateway_and_its_research() {
        let mut step = catalog()
            .followups
            .iter()
            .flat_map(|book| &book.steps)
            .find(|step| step.target_sym == "gateway")
            .unwrap()
            .clone();
        step.kind = StepKind::Morph;
        step.target_sym = "warp-gate".into();
        step.producer_slot = "gateway".into();
        step.prereqs = vec!["warp-gate-research".into()];

        let mut world = BookWorld {
            ready_buildings: BTreeMap::from([("gateway".into(), 1)]),
            ..BookWorld::default()
        };
        assert!(!prereqs_ready(&step, &world));
        world
            .researched_upgrades
            .insert("warp-gate-research".into());
        assert!(prereqs_ready(&step, &world));
        world.ready_buildings = BTreeMap::from([("warp-gate".into(), 1)]);
        assert!(!prereqs_ready(&step, &world));
    }

    #[test]
    fn all_cheese_deadlines_take_precedence_over_reactive_abort() {
        for book in catalog().books() {
            let meta = book.cheese_meta.as_ref().unwrap();
            let deadline = (meta.fallback_macro_sec * LOOPS_PER_SECOND).ceil() as u32;
            let target = meta.followup_build_id.as_deref().unwrap();
            let scouts = ScoutSignals {
                enemy_worker_rush: true,
                ..ScoutSignals::default()
            };
            let mut world = BookWorld {
                frame: deadline - 1,
                natural_safe: true,
                ..BookWorld::default()
            };
            let before = run(book, &world, Some(&scouts));
            assert_eq!(before.active_playbook.id, book.id);
            assert_eq!(before.forced_posture, Some("defend-worker-rush"));
            assert!(before.handoff_active && before.cancel_unplaced_proxies);
            world.frame = deadline;
            let after = run(book, &world, Some(&scouts));
            assert_eq!(after.active_playbook.id, target);
            assert_eq!(after.branch_reason, Some("cheese-fallback-followup"));
            assert!(after.cancel_unplaced_proxies);
            assert!(after.unresolved_switch.is_none());
        }
    }

    #[test]
    fn accepted_orders_count_as_started_and_cancelled_orders_can_be_retried() {
        let book = catalog().lookup("zvp-12pool-ling-flood").unwrap();
        let pool = &book.steps[0];
        let overlord = &book.steps[1];
        let world = BookWorld {
            supply_used: 12,
            supply_cap: 14,
            live_units: BTreeMap::from([("overlord".into(), 1)]),
            ..BookWorld::default()
        };
        let mut orders = vec![CommittedOrder {
            step: pool,
            batches: 1,
        }];
        let projected = world.with_commits(&orders);
        assert_eq!(
            run(book, &projected, None).frontier[0].target_sym,
            overlord.target_sym
        );
        assert!(!trigger_ready(&book.steps[2], &projected));
        orders.clear();
        assert_eq!(
            run(book, &world.with_commits(&orders), None).frontier[0].target_sym,
            pool.target_sym
        );

        let zergling = &book.steps[2];
        let projected = world.with_commits(&[CommittedOrder {
            step: zergling,
            batches: 3,
        }]);
        assert_eq!(projected.live_units["zergling"], 6);
        assert_eq!(projected.produced_units["zergling"], 6);
    }

    #[test]
    fn frontier_preserves_blocked_first_step_and_parallel_successor() {
        let book = catalog().lookup("zvp-12pool-ling-flood").unwrap();
        let world = BookWorld {
            supply_used: 12,
            supply_cap: 22,
            total_buildings: BTreeMap::from([("spawning-pool".into(), 1)]),
            live_units: BTreeMap::from([("overlord".into(), 2)]),
            total_bases: 1,
            ..BookWorld::default()
        };
        let front = run(book, &world, None);
        let names: Vec<_> = front
            .frontier
            .iter()
            .map(|s| s.target_sym.as_str())
            .collect();
        assert_eq!(names, ["zergling", "hatchery"]);
        assert!(!trigger_ready(front.frontier[0], &world));
        assert!(!trigger_ready(front.frontier[1], &world));
    }

    #[test]
    fn cleanup_cancels_only_unplaced_proxy_orders_and_deduplicates_recalls() {
        use BuildOrderStatus::{FoundationPlaced, IssuedBuild, WalkingToReveal};
        let mut orders = vec![
            (7, StepKind::Build, true, WalkingToReveal),
            (7, StepKind::Build, true, IssuedBuild),
            (8, StepKind::Build, true, FoundationPlaced),
            (9, StepKind::Build, false, IssuedBuild),
            (10, StepKind::Expand, true, IssuedBuild),
        ];
        let cancelled = cancel_unplaced_proxy_orders(&mut orders, |&(tag, kind, proxy, status)| {
            BuildOrderSite {
                status,
                kind,
                proxy,
                builder_tag: tag,
            }
        });
        assert_eq!(cancelled, BTreeSet::from([7]));
        let remaining: Vec<_> = orders.iter().map(|order| order.0).collect();
        assert_eq!(remaining, [8, 9, 10]);
    }

    #[test]
    fn absent_destination_does_not_discard_current_playbook() {
        let book = catalog().lookup("pvp-cannon-rush").unwrap();
        let world = BookWorld {
            frame: 9000,
            ..BookWorld::default()
        };
        let front = evaluate(book, &world, None, |_| None);
        assert_eq!(front.active_playbook.id, book.id);
        assert_eq!(
            front.unresolved_switch,
            book.cheese_meta
                .as_ref()
                .unwrap()
                .followup_build_id
                .as_deref()
        );
        assert!(!front.cancel_unplaced_proxies);
    }

    #[test]
    fn w31_skip_third_expand_advances_frontier_to_later_non_expand_steps() {
        let book = catalog().lookup("ZvT-16-HATCH-MACRO").unwrap();
        let mut world = BookWorld {
            frame: 3000,
            supply_used: 24,
            supply_cap: 36,
            workers: 22,
            ready_bases: 2,
            total_bases: 2,
            natural_safe: true,
            ..BookWorld::default()
        };
        world.ready_buildings.insert("hatchery".into(), 2);
        world.total_buildings.insert("hatchery".into(), 2);
        world.ready_buildings.insert("extractor".into(), 1);
        world.total_buildings.insert("extractor".into(), 1);
        world.ready_buildings.insert("spawning-pool".into(), 1);
        world.total_buildings.insert("spawning-pool".into(), 1);
        world.live_units.insert("overlord".into(), 3);
        world.produced_units.insert("overlord".into(), 3);
        world.live_units.insert("queen".into(), 2);
        world.produced_units.insert("queen".into(), 2);
        world.live_units.insert("zergling".into(), 4);
        world.produced_units.insert("zergling".into(), 4);
        world.pending_upgrades.insert("metabolic-boost".into());

        // Without skip_third_expand, step 8 (hatchery x3) is the frontier head.
        let normal = evaluate(book, &world, None, |id| catalog().lookup(id));
        assert!(!normal.handoff_active);
        assert_eq!(normal.frontier[0].target_sym, "hatchery");
        assert_eq!(normal.frontier[0].target_count, 3);

        // With skip_third_expand = true, step 8 is skipped and frontier cleanly advances
        // to step 9 (queen x3) without triggering premature handoff.
        let skipped = evaluate_with_options(book, &world, None, true, |id| catalog().lookup(id));
        assert!(
            !skipped.handoff_active,
            "skip_third_expand must NOT prematurely finish book when later non-expand steps exist"
        );
        assert_eq!(skipped.frontier[0].target_sym, "queen");
        assert_eq!(skipped.frontier[0].target_count, 3);
    }
}
