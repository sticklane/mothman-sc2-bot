//! Embedded build-order catalog (`crates/mothman/src/books.json`), the single
//! authoritative source of truth for all opening, macro, anti-cheese, and cheese
//! playbooks in Rust (retiring legacy `.rkt` book drift).

use crate::economy::WorkerRace;
use serde::Deserialize;
use std::collections::{BTreeMap, HashSet};
use std::sync::OnceLock;
pub mod observation;
pub mod receipts;
pub mod symbols;
pub mod transitions;

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq)]
pub enum Matchup {
    ZvZ,
    ZvT,
    ZvP,
    TvZ,
    TvT,
    TvP,
    PvZ,
    PvT,
    PvP,
}

impl Matchup {
    pub fn races(self) -> (WorkerRace, WorkerRace) {
        use WorkerRace::{Protoss, Terran, Zerg};
        match self {
            Self::ZvZ => (Zerg, Zerg),
            Self::ZvT => (Zerg, Terran),
            Self::ZvP => (Zerg, Protoss),
            Self::TvZ => (Terran, Zerg),
            Self::TvT => (Terran, Terran),
            Self::TvP => (Terran, Protoss),
            Self::PvZ => (Protoss, Zerg),
            Self::PvT => (Protoss, Terran),
            Self::PvP => (Protoss, Protoss),
        }
    }
}

#[derive(Deserialize)]
#[serde(remote = "WorkerRace")]
enum Race {
    Zerg,
    Terran,
    Protoss,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq)]
#[serde(rename_all = "kebab-case")]
pub enum StepKind {
    Build,
    Expand,
    Morph,
    Addon,
    Train,
    Research,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq)]
#[serde(rename_all = "kebab-case")]
pub enum CountBasis {
    LiveOrInProgress,
    ProducedOrRetire,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq)]
#[serde(rename_all = "kebab-case")]
pub enum TriggerKind {
    Supply,
    MilestoneReady,
    MilestoneStarted,
    GasAtLeast,
    MinAtLeast,
    TimeAtLeast,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq)]
#[serde(rename_all = "kebab-case")]
pub enum Placement {
    Auto,
    Main,
    Natural,
    NaturalWall,
    Third,
    InMainSafe,
    Proxy,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq)]
#[serde(rename_all = "kebab-case")]
pub enum SwapAddon {
    Reactor,
    Techlab,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq)]
#[serde(rename_all = "kebab-case")]
pub enum BranchAction {
    SwitchPlaybook,
    AbortToHandoff,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq)]
#[serde(rename_all = "kebab-case")]
pub enum MulePolicy {
    Immediate,
    HoldOneScanOnCloakRisk,
    SaveForPush,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq)]
#[serde(rename_all = "kebab-case")]
pub enum QueenPolicy {
    InjectFirstThenCreep,
    CreepFirstAfterFirstInject,
}

#[derive(Clone, Debug, Deserialize, PartialEq)]
#[serde(untagged)]
pub enum Expr {
    Bool(bool),
    Number(f64),
    Symbol(String),
    List(Vec<Expr>),
}

impl Expr {
    fn valid_time(&self) -> bool {
        match self {
            Self::Number(seconds) => *seconds >= 0.0,
            Self::Symbol(time) => time.split_once(':').is_some_and(|(minutes, seconds)| {
                minutes.parse::<u32>().is_ok()
                    && seconds.len() == 2
                    && seconds.parse::<u32>().is_ok_and(|value| value < 60)
            }),
            _ => false,
        }
    }

    fn valid_predicate(&self, branch: bool) -> bool {
        let Self::List(items) = self else {
            return matches!(self, Self::Bool(_));
        };
        let Some((Self::Symbol(operator), args)) = items.split_first() else {
            return false;
        };
        match (operator.as_str(), args) {
            ("natural-safe?" | "all-steps-started?" | "all-steps-done?", []) => true,
            ("done?" | "ready?" | "started?", [Self::Symbol(target)]) => !target.is_empty(),
            ("time>=", [time]) => time.valid_time(),
            (">=" | "<=" | ">" | "<" | "=", [Self::Symbol(variable), Self::Number(_)]) => {
                matches!(
                    variable.as_str(),
                    "workers"
                        | "minerals"
                        | "gas"
                        | "supply-used"
                        | "supply-cap"
                        | "ready-bases"
                        | "total-bases"
                        | "elapsed-sec"
                )
            }
            ("and" | "or", args) => {
                !args.is_empty() && args.iter().all(|arg| arg.valid_predicate(branch))
            }
            ("not", [predicate]) => predicate.valid_predicate(branch),
            (
                "enemy-worker-rush?"
                | "enemy-early-pool?"
                | "enemy-early-pool-or-proxy?"
                | "enemy-proxy-or-missing-prod?"
                | "enemy-cannon-rush?"
                | "enemy-rush-detected?"
                | "enemy-1base-allin?"
                | "enemy-1base-double-gas?"
                | "natural-blocked?",
                [],
            ) => branch,
            ("enemy-1base-allin?", [Self::Symbol(by), time]) => {
                branch && by == "#:by" && time.valid_time()
            }
            ("enemy-1base-allin-at?", [time]) => branch && time.valid_time(),
            _ => false,
        }
    }
}

#[derive(Clone, Debug, Deserialize)]
pub struct Trigger {
    pub kind: TriggerKind,
    pub threshold: f64,
    pub milestone_sym: Option<String>,
    pub guard_sexp: Option<Expr>,
}

#[derive(Clone, Debug, Deserialize)]
pub struct Directives {
    pub chrono: bool,
    pub pull_off_gas: u32,
    pub resaturate_gas: bool,
    pub placement: Placement,
    pub swap_addon: Option<SwapAddon>,
    pub parallel: bool,
}

#[derive(Clone, Debug, Deserialize)]
pub struct StepTech {
    pub mineral_cost: u32,
    pub gas_cost: u32,
    pub supply_cost: f64,
    pub supply_provided: f64,
    pub build_frames: u32,
    pub spawn_count: u32,
    pub unique: bool,
}

#[derive(Clone, Debug, Deserialize)]
pub struct Step {
    pub index: u32,
    pub kind: StepKind,
    pub target_sym: String,
    pub target_count: u32,
    pub count_basis: CountBasis,
    pub trigger: Trigger,
    pub prereqs: Vec<String>,
    pub producer_slot: String,
    pub directives: Directives,
    pub tech: StepTech,
}

#[derive(Clone, Debug, Deserialize)]
pub struct EnergyHints {
    pub chrono_targets: Vec<String>,
    pub recall_reserve_under_attack: bool,
    pub mule_policy: MulePolicy,
    pub scan_reserve_sec: f64,
    pub queen_policy: QueenPolicy,
}

#[derive(Clone, Debug, Deserialize)]
pub struct BranchRule {
    pub predicate_sexp: Expr,
    pub action_kind: BranchAction,
    pub target_build_id: Option<String>,
    pub posture: Option<String>,
}

#[derive(Clone, Debug, Deserialize)]
pub struct HandoffSpec {
    pub at_sexp: Expr,
    pub base_comp: BTreeMap<String, f64>,
    pub tech_chain: Vec<String>,
    pub upgrade_chain: Vec<String>,
    pub worker_cap: Option<u32>,
    pub worker_cap_release_sec: f64,
    pub max_bases: Option<u32>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub struct HitTrigger {
    pub min_combat_supply: f64,
    pub min_sec: f64,
    pub key_unit_req: Option<String>,
    pub key_upgrade_req: Option<String>,
}

#[derive(Clone, Debug, Deserialize)]
pub struct CheeseMeta {
    pub worker_cap: u32,
    pub max_bases: u32,
    pub proxy_kind: String,
    pub proxy_dispatch_sec: f64,
    pub proxy_worker_count: u32,
    pub proxy_buildings: Vec<String>,
    pub hit_trigger: HitTrigger,
    pub pull_workers_at_hit: u32,
    pub fallback_macro_sec: f64,
    pub followup_build_id: Option<String>,
}

#[derive(Clone, Debug, Deserialize)]
pub struct Playbook {
    pub id: String,
    pub matchup: Matchup,
    #[serde(with = "Race")]
    pub race: WorkerRace,
    pub name: String,
    pub archetype: String,
    pub summary: String,
    pub steps: Vec<Step>,
    pub energy_hints: EnergyHints,
    pub branches: Vec<BranchRule>,
    pub handoff: HandoffSpec,
    pub cheese_meta: Option<CheeseMeta>,
    pub source: String,
}

pub type Book = Playbook;

impl Playbook {
    fn destinations(&self) -> impl Iterator<Item = &str> {
        self.branches
            .iter()
            .filter_map(|branch| branch.target_build_id.as_deref())
            .chain(
                self.cheese_meta
                    .as_ref()
                    .and_then(|meta| meta.followup_build_id.as_deref()),
            )
    }
}

#[derive(Debug, Deserialize)]
pub struct Catalog {
    version: u32,
    books: Vec<Playbook>,
    followups: Vec<Playbook>,
}

impl Catalog {
    pub fn from_json(json: &str) -> Result<Self, String> {
        let catalog: Self = serde_json::from_str(json).map_err(|error| error.to_string())?;
        catalog.validate()?;
        Ok(catalog)
    }

    pub fn books(&self) -> &[Playbook] {
        &self.books
    }

    pub fn followups(&self) -> &[Playbook] {
        &self.followups
    }

    /// The catalog exports standard openings as followups alongside reactive branches.
    pub fn macro_books(&self) -> impl Iterator<Item = &Playbook> {
        self.followups.iter().filter(|book| {
            book.cheese_meta.is_none()
                && matches!(
                    book.source.split('/').nth(1),
                    Some("terran" | "zerg" | "protoss")
                )
        })
    }

    pub fn lookup(&self, id: &str) -> Option<&Playbook> {
        self.books
            .iter()
            .chain(&self.followups)
            .find(|book| book.id.eq_ignore_ascii_case(id))
    }

    /// Select the pro macro opening for `(own, enemy)`. When `enemy` is `None`
    /// (unresolved `Random` opponent), returns the race's safe universal opener
    /// whose initial steps align across all three matchups until scouting reveals race.
    pub fn matchup_macro_book(
        &self,
        own: WorkerRace,
        enemy: Option<WorkerRace>,
    ) -> Option<&Playbook> {
        use WorkerRace::{Protoss, Terran, Zerg};
        let id = match (own, enemy) {
            (Zerg, Some(Terran)) => "ZvT-16-HATCH-MACRO",
            (Zerg, Some(Protoss) | None) => "ZvP-16-HATCH-ROACH-HYDRA",
            (Zerg, Some(Zerg)) => "ZvZ-16-HATCH-BANE-ROACH",
            (Terran, Some(Zerg)) => "TvZ-REAPER-FE-111-BIO-TANK",
            (Terran, Some(Terran)) => "TvT-DOUBLE-GAS-111-RAVEN-TANK",
            (Terran, Some(Protoss) | None) => "TvP-REAPER-FE-3RAX-STIM",
            (Protoss, Some(Zerg)) => "PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON",
            (Protoss, Some(Terran) | None) => "PvT-19-NEXUS-BLINK-COLOSSUS",
            (Protoss, Some(Protoss)) => "PvP-2GATE-EXPAND-BLINK-IMMORTAL",
        };
        self.lookup(id)
    }

    fn validate(&self) -> Result<(), String> {
        if self.version != 1 || self.books.is_empty() {
            return Err(format!(
                "unsupported version or empty catalog ({})",
                self.version
            ));
        }
        let mut ids = HashSet::new();
        for (book, cheese) in self
            .books
            .iter()
            .map(|book| (book, true))
            .chain(self.followups.iter().map(|book| (book, false)))
        {
            if book.id.is_empty() || !ids.insert(book.id.to_ascii_lowercase()) {
                return Err(format!("empty or duplicate playbook ID {:?}", book.id));
            }
            if book.matchup.races().0 != book.race
                || book.cheese_meta.is_some() != cheese
                || book.steps.is_empty()
            {
                return Err(format!("invalid race, metadata or steps in {}", book.id));
            }
            for (index, step) in book.steps.iter().enumerate() {
                let trigger = &step.trigger;
                let milestone = matches!(
                    trigger.kind,
                    TriggerKind::MilestoneReady | TriggerKind::MilestoneStarted
                );
                if step.index as usize != index
                    || step.target_count == 0
                    || step.target_sym.is_empty()
                    || step.producer_slot.is_empty()
                    || milestone != trigger.milestone_sym.is_some()
                    || trigger
                        .guard_sexp
                        .as_ref()
                        .is_some_and(|guard| !guard.valid_predicate(false))
                    || trigger.threshold < 0.0
                    || (trigger.kind == TriggerKind::Supply
                        && (!(12.0..=200.0).contains(&trigger.threshold)
                            || trigger.threshold.fract() != 0.0))
                    || (step.tech.unique && step.target_count != 1)
                {
                    return Err(format!("invalid step {} in {}", index, book.id));
                }
            }
            for branch in &book.branches {
                let valid = match branch.action_kind {
                    BranchAction::SwitchPlaybook => {
                        branch.target_build_id.is_some() && branch.posture.is_none()
                    }
                    BranchAction::AbortToHandoff => {
                        branch.target_build_id.is_none() && branch.posture.is_some()
                    }
                };
                if !valid || !branch.predicate_sexp.valid_predicate(true) {
                    return Err(format!("invalid branch in {}", book.id));
                }
            }
            if !book.handoff.at_sexp.valid_predicate(false)
                || book.handoff.worker_cap == Some(0)
                || book.handoff.max_bases == Some(0)
                || book.handoff.worker_cap_release_sec < 0.0
                || book.handoff.base_comp.is_empty()
                || book.cheese_meta.as_ref().is_some_and(|meta| {
                    meta.worker_cap == 0
                        || meta.max_bases == 0
                        || meta.proxy_dispatch_sec < 0.0
                        || meta.hit_trigger.min_combat_supply < 0.0
                        || meta.hit_trigger.min_sec < 0.0
                        || meta.fallback_macro_sec < 0.0
                })
            {
                return Err(format!("invalid handoff or cheese timing in {}", book.id));
            }
        }
        let mut visited = HashSet::new();
        let mut active = HashSet::new();
        for book in self.books.iter().chain(&self.followups) {
            self.validate_destinations(book, &mut active, &mut visited)?;
        }
        Ok(())
    }

    fn validate_destinations<'a>(
        &'a self,
        book: &'a Playbook,
        active: &mut HashSet<&'a str>,
        visited: &mut HashSet<&'a str>,
    ) -> Result<(), String> {
        if visited.contains(book.id.as_str()) {
            return Ok(());
        }
        if !active.insert(&book.id) {
            return Err(format!("cycle in playbook transitions at {}", book.id));
        }
        for id in book.destinations() {
            let target = self
                .lookup(id)
                .filter(|target| target.race == book.race)
                .ok_or_else(|| format!("invalid transition from {} to {id}", book.id))?;
            self.validate_destinations(target, active, visited)?;
        }
        active.remove(book.id.as_str());
        visited.insert(&book.id);
        Ok(())
    }
}

pub fn catalog() -> &'static Catalog {
    static CATALOG: OnceLock<Catalog> = OnceLock::new();
    CATALOG.get_or_init(|| {
        Catalog::from_json(include_str!("books.json"))
            .unwrap_or_else(|error| panic!("invalid embedded build-order catalog: {error}"))
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::profiles::{CheeseConfig, CheeseRouter, EnemyRaceEvidence};

    #[test]
    fn every_embedded_cheese_book_resolves_through_profile_router() {
        let books = catalog().books();
        assert_eq!(books.len(), 18);
        for book in books {
            let (own, enemy) = book.matchup.races();
            let identity = match own {
                WorkerRace::Protoss => "Mothman-PC",
                WorkerRace::Terran => "Mothman-TC",
                WorkerRace::Zerg => "Mothman-ZC",
            };
            let uppercase = book.id.to_ascii_uppercase();
            let config = CheeseConfig {
                profile: Some(&uppercase),
                ..Default::default()
            };
            let mut router = CheeseRouter::new(identity.parse().unwrap(), config);
            let evidence = EnemyRaceEvidence {
                observed: Some(enemy),
                ..Default::default()
            };
            let selected = router
                .observe(0, own, evidence, Default::default())
                .unwrap();
            assert_eq!(selected.book.id(), book.id);
            assert_eq!(selected.book.matchup(), (own, enemy));
            assert_eq!(catalog().lookup(selected.book.id()).unwrap().id, book.id);
        }
    }

    #[test]
    fn automatic_profiles_have_embedded_instructions_for_all_matchups() {
        use WorkerRace::{Protoss, Terran, Zerg};
        for (own, fixed) in [
            (Protoss, "Mothman-PC"),
            (Terran, "Mothman-TC"),
            (Zerg, "Mothman-ZC"),
        ] {
            for identity in [fixed, "Mothman-XC"] {
                for observed in [None, Some(Protoss), Some(Terran), Some(Zerg)] {
                    for seed in [1, 2] {
                        let mut router = CheeseRouter::new(
                            identity.parse().unwrap(),
                            CheeseConfig {
                                seed,
                                ..Default::default()
                            },
                        );
                        let evidence = EnemyRaceEvidence {
                            observed,
                            ..Default::default()
                        };
                        let selection = router
                            .observe(0, own, evidence, Default::default())
                            .unwrap();
                        let book = catalog().lookup(selection.book.id()).unwrap();
                        assert_eq!(book.matchup.races(), selection.book.matchup());
                        assert_eq!(book.race, own);
                    }
                }
            }
        }
    }

    #[test]
    fn rejects_duplicate_books_and_unknown_destinations() {
        let mut data: serde_json::Value = serde_json::from_str(include_str!("books.json")).unwrap();
        let first = data["books"][0].clone();
        data["books"].as_array_mut().unwrap().push(first);
        assert!(
            Catalog::from_json(&data.to_string())
                .unwrap_err()
                .contains("duplicate")
        );
        data["books"].as_array_mut().unwrap().pop();
        data["books"][0]["cheese_meta"]["followup_build_id"] = "unknown".into();
        assert!(
            Catalog::from_json(&data.to_string())
                .unwrap_err()
                .contains("unknown")
        );
    }

    #[test]
    fn rejects_scout_predicates_in_step_guards() {
        let mut data: serde_json::Value = serde_json::from_str(include_str!("books.json")).unwrap();
        data["books"][0]["steps"][0]["trigger"]["guard_sexp"] =
            serde_json::json!(["enemy-cannon-rush?"]);
        assert!(
            Catalog::from_json(&data.to_string())
                .unwrap_err()
                .contains("invalid step 0")
        );
    }

    #[test]
    fn matchup_macro_book_resolves_all_nine_matchups_and_random_fallbacks() {
        use WorkerRace::{Protoss, Terran, Zerg};
        let cat = catalog();
        for own in [Zerg, Terran, Protoss] {
            let unknown = cat.matchup_macro_book(own, None).expect("universal opener");
            assert_eq!(unknown.race, own);
            assert!(unknown.cheese_meta.is_none());
            for enemy in [Zerg, Terran, Protoss] {
                let book = cat
                    .matchup_macro_book(own, Some(enemy))
                    .expect("matchup opener");
                assert_eq!(book.race, own);
                assert_eq!(book.matchup.races(), (own, enemy));
                assert!(book.cheese_meta.is_none());
            }
        }
    }

    #[test]
    fn w21_pvp_2gate_expand_places_natural_before_second_gas() {
        let book = catalog()
            .lookup("PvP-2GATE-EXPAND-BLINK-IMMORTAL")
            .expect("PvP-2GATE-EXPAND-BLINK-IMMORTAL");
        let gate2 = book
            .steps
            .iter()
            .position(|s| s.target_sym == "gateway" && s.target_count == 2)
            .expect("gateway #2");
        let cyber = book
            .steps
            .iter()
            .position(|s| s.target_sym == "cybernetics-core")
            .expect("cybernetics-core");
        let nat = book
            .steps
            .iter()
            .position(|s| s.target_sym == "nexus" && s.target_count == 2)
            .expect("natural nexus");
        let gas2 = book
            .steps
            .iter()
            .position(|s| s.target_sym == "assimilator" && s.target_count == 2)
            .expect("assimilator #2");
        assert!(
            gate2 < cyber && cyber < nat && nat < gas2,
            "PvP-2GATE-EXPAND-BLINK-IMMORTAL must build Gate #2 ({gate2}) -> Cyber ({cyber}) -> Natural Nexus ({nat}) BEFORE Assimilator #2 ({gas2})"
        );
        assert_eq!(book.steps[nat].trigger.threshold, 19.0);
        assert!(
            book.steps.iter().any(|s| s.kind == StepKind::Train
                && s.target_sym == "stalker"
                && s.target_count == 2
                && s.trigger.milestone_sym.as_deref() == Some("cybernetics-core")),
            "PvP-2GATE-EXPAND-BLINK-IMMORTAL must train Stalker x2 @ cybernetics-core (#679)"
        );
        assert!(
            !book.steps.iter().any(|s| s.target_sym == "sentry"),
            "PvP-2GATE-EXPAND-BLINK-IMMORTAL must not swap Stalker x2 for Sentry x2 (#679)"
        );
        assert!(
            book.steps
                .iter()
                .any(|s| s.kind == StepKind::Build && s.target_sym == "shield-battery"),
            "PvP-2GATE-EXPAND-BLINK-IMMORTAL must keep natural Shield Battery (#679)"
        );
        assert!(
            book.steps.iter().any(|s| s.kind == StepKind::Research
                && s.target_sym == "blink"
                && s.trigger.milestone_sym.as_deref() == Some("twilight-council")),
            "PvP-2GATE-EXPAND-BLINK-IMMORTAL must research Blink @ twilight-council (#679)"
        );
    }

    #[test]
    fn w24_books_json_single_source_of_truth_full_catalog_invariants() {
        let cat = catalog();
        assert!(!cat.books().is_empty());
        assert!(!cat.followups().is_empty());
        for book in cat.books().iter().chain(cat.followups().iter()) {
            assert!(!book.steps.is_empty(), "{}: empty steps", book.id);
            let mut seen_upgrades = HashSet::new();
            let mut prev_supply: Option<(usize, f64, &str)> = None;
            for (idx, step) in book.steps.iter().enumerate() {
                assert_eq!(
                    step.index as usize, idx,
                    "{}: non-sequential index at {idx}",
                    book.id
                );
                assert!(
                    step.target_count > 0,
                    "{} step {idx}: zero target_count",
                    book.id
                );
                assert!(
                    symbols::command(&step.target_sym).is_some(),
                    "{} step {idx}: unknown command symbol {:?}",
                    book.id,
                    step.target_sym
                );
                if step.kind != StepKind::Research {
                    assert!(
                        symbols::kind(&step.target_sym).is_some(),
                        "{} step {idx}: non-research target {:?} missing unit/building kind",
                        book.id,
                        step.target_sym
                    );
                } else {
                    assert!(
                        seen_upgrades.insert(step.target_sym.as_str()),
                        "{}: duplicate research upgrade {:?}",
                        book.id,
                        step.target_sym
                    );
                }
                for prereq in &step.prereqs {
                    assert!(
                        symbols::kind(prereq).is_some() || symbols::command(prereq).is_some(),
                        "{} step {idx}: unknown prereq {:?}",
                        book.id,
                        prereq
                    );
                }
                if let Some(ms) = &step.trigger.milestone_sym {
                    assert!(
                        symbols::kind(ms).is_some() || symbols::command(ms).is_some(),
                        "{} step {idx}: unknown milestone {:?}",
                        book.id,
                        ms
                    );
                }
                assert!(
                    matches!(step.producer_slot.as_str(), "worker" | "townhall" | "larva")
                        || symbols::kind(&step.producer_slot).is_some(),
                    "{} step {idx}: unknown producer_slot {:?}",
                    book.id,
                    step.producer_slot
                );
                if step.trigger.kind == TriggerKind::Supply {
                    if let Some((pidx, psup, psym)) = prev_supply {
                        let allowed_dip = (book.race == WorkerRace::Zerg
                            && psup - step.trigger.threshold <= 1.0)
                            || (book.id == "PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON"
                                && psym == "assimilator"
                                && step.target_sym == "gateway"
                                && psup == 38.0
                                && step.trigger.threshold == 33.0);
                        assert!(
                            step.trigger.threshold >= psup || allowed_dip,
                            "{}: non-monotonic supply trigger step {pidx} ({psym}@{psup}) -> step {idx} ({}@{})",
                            book.id,
                            step.target_sym,
                            step.trigger.threshold
                        );
                    }
                    prev_supply = Some((idx, step.trigger.threshold, step.target_sym.as_str()));
                }
            }
            assert!(
                !book.handoff.base_comp.is_empty(),
                "{}: empty handoff.base_comp",
                book.id
            );
            let mut weight_sum = 0.0_f64;
            for (unit_sym, &weight) in &book.handoff.base_comp {
                assert!(
                    symbols::kind(unit_sym).is_some(),
                    "{}: unknown handoff.base_comp unit {:?}",
                    book.id,
                    unit_sym
                );
                assert!(
                    weight > 0.0 && weight <= 1.0,
                    "{}: invalid handoff weight {weight} for {unit_sym}",
                    book.id
                );
                weight_sum += weight;
            }
            assert!(
                (0.95..=1.05).contains(&weight_sum),
                "{}: handoff.base_comp weights sum to {weight_sum:.3}, expected ~1.0",
                book.id
            );
            for sym in book
                .handoff
                .tech_chain
                .iter()
                .chain(book.handoff.upgrade_chain.iter())
            {
                assert!(
                    symbols::command(sym).is_some() || symbols::kind(sym).is_some(),
                    "{}: unknown handoff chain symbol {:?}",
                    book.id,
                    sym
                );
            }
            for dest in book.destinations() {
                let target = cat
                    .lookup(dest)
                    .unwrap_or_else(|| panic!("{}: unresolved branch/followup {dest:?}", book.id));
                assert_eq!(
                    target.race, book.race,
                    "{}: cross-race branch to {}",
                    book.id, target.id
                );
            }
        }
    }

    #[test]
    fn w31_tvt_double_gas_places_second_refinery_after_natural_and_factory() {
        let book = catalog()
            .lookup("TvT-DOUBLE-GAS-111-RAVEN-TANK")
            .expect("TvT-DOUBLE-GAS-111-RAVEN-TANK");
        let nat = book
            .steps
            .iter()
            .position(|s| s.target_sym == "command-center" && s.target_count == 2)
            .expect("natural command-center");
        let fac = book
            .steps
            .iter()
            .position(|s| s.target_sym == "factory" && s.target_count == 1)
            .expect("factory #1");
        let gas2 = book
            .steps
            .iter()
            .position(|s| s.target_sym == "refinery" && s.target_count == 2)
            .expect("refinery #2");
        assert!(
            nat < fac && fac < gas2,
            "TvT-DOUBLE-GAS-111-RAVEN-TANK must build Natural CC ({nat}) and Factory ({fac}) BEFORE Refinery #2 ({gas2})"
        );
        assert_eq!(book.steps[gas2].trigger.threshold, 21.0);
    }
}
