//! The guest has no map, seed or create-game path. All modes run the
//! same observation, arbitration and acknowledgement loop.
use super::ladder;
use mothman::defense::{
    Directive,
    pro_policy::{CombatPolicy, ProPolicyConfig},
};
use std::path::PathBuf;

fn combat_flag(flag: &str) -> Option<Directive> {
    match flag {
        "--intercept" => Some(Directive::Intercept),
        "--counterattack" => Some(Directive::Assault),
        "--detachment" => Some(Directive::Detachment),
        "--pursue-worker" => Some(Directive::PursueWorker),
        "--yield-ground" => Some(Directive::Yield),
        "--break-chase" => Some(Directive::BreakChase),
        "--intercept-banelings" => Some(Directive::InterceptBanelings),
        "--blink-assault" => Some(Directive::BlinkAssault),
        "--ranged-volley" => Some(Directive::RangedVolley),
        _ => None,
    }
}
use mothman::{
    scheduler::Caps,
    transport::game::{Difficulty, LocalGame, Sc2Race},
};
use serde_json::{Value, json};
use std::error::Error;

pub(super) struct Launch {
    pub port: u16,
    pub mode: Mode,
    pub requested: String,
    pub caps: Caps,
    pub limit: u32,
    pub use_gas: bool,
    pub expand: bool,
    pub neural: bool,
    pub shadow_models: bool,
    pub reinforce_models: bool,
    pub cohesion: bool,
    pub twelve_pool: bool,
    pub auto_opening: bool,
    pub rush_goal: bool,
    pub macro_greed: bool,
    pub timing_attack: bool,
    pub guard_expansion: bool,
    pub early_pair: bool,
    pub boost_pair: bool,
    pub guard_step: bool,
    pub natural_battery: bool,
    pub escort_battery: bool,
    pub pair_supply: bool,
    pub pair_budget: bool,
    pub pylon_only: bool,
    pub finish_site: bool,
    pub book_gas: bool,
    pub play_book: bool,
    pub shadow_book: Option<&'static mothman::books::Playbook>,
    pub mineral_support: bool,
    pub support_tech: bool,
    pub research_stim: bool,
    pub research_glial: bool,
    pub wait_for_support: bool,
    pub route_recovery: bool,
    pub batch_waves: bool,
    pub study_start: Option<u32>,
    pub directive: Option<Directive>,
    pub pro_policy: ProPolicyConfig,
}

impl Launch {
    /// Keep the serialized experiment settings alongside their parser.
    /// Absent optional fields and explicit false values differ in saved studies.
    pub fn annotate(&self, report: &mut Value) {
        self.mode.annotate(report);
        for (name, enabled) in [
            ("research_stim", self.research_stim),
            ("research_glial", self.research_glial),
            ("mineral_support", self.mineral_support),
            ("rush_goal", self.rush_goal),
            ("macro_greed", self.macro_greed),
            ("timing_attack", self.timing_attack),
            ("route_recovery", self.route_recovery),
            ("wait_for_support", self.wait_for_support),
            ("shadow_models", self.shadow_models),
            ("reinforce_models", self.reinforce_models),
            (
                "blink_assault",
                self.directive == Some(Directive::BlinkAssault),
            ),
            (
                "intercept_banelings",
                self.directive == Some(Directive::InterceptBanelings),
            ),
            ("break_chase", self.directive == Some(Directive::BreakChase)),
            (
                "ranged_volley",
                self.directive == Some(Directive::RangedVolley),
            ),
            ("yield_ground", self.directive == Some(Directive::Yield)),
            (
                "pursue_worker",
                self.directive == Some(Directive::PursueWorker),
            ),
            ("split_fire", self.directive == Some(Directive::SplitFire)),
            ("intercept", self.directive == Some(Directive::Intercept)),
        ] {
            if enabled {
                report[name] = json!(true);
            }
        }
        if self.pro_policy.policy.is_active() {
            report["combat_policy"] = json!(self.pro_policy.policy.as_str());
            if let Some(path) = &self.pro_policy.log_path {
                report["pro_log_path"] = json!(path.display().to_string());
            }
            if self.pro_policy.temperature > 0.0 {
                report["pro_temperature"] = json!(self.pro_policy.temperature);
            }
            if self.pro_policy.seed != 0 {
                report["pro_seed"] = json!(self.pro_policy.seed);
            }
        }
        if self.guard_expansion {
            report["guard_expansion"] = json!(true);
            report["early_pair"] = json!(self.early_pair);
            report["boost_pair"] = json!(self.boost_pair);
            for (name, enabled) in [
                ("pylon_only", self.pylon_only),
                ("pair_budget", self.pair_budget),
                ("pair_supply", self.pair_supply),
                ("escort_battery", self.escort_battery),
                ("natural_battery", self.natural_battery),
                ("guard_step", self.guard_step),
            ] {
                if enabled {
                    report[name] = json!(true);
                }
            }
        }
    }
}

pub(super) enum Mode {
    Computer {
        map: String,
        seed: u32,
        opponent: Sc2Race,
        difficulty: Difficulty,
    },
    Host {
        start: u16,
        map: String,
        seed: u32,
    },
    Join {
        start: u16,
    },
}

impl Mode {
    pub fn connect(&self, port: u16, race: &str) -> Result<LocalGame, Box<dyn Error>> {
        match self {
            Self::Computer {
                map,
                seed,
                opponent,
                difficulty,
            } => LocalGame::start_with_opponent(port, map, race, *seed, *opponent, *difficulty),
            Self::Host { start, map, seed } => LocalGame::host_duel(port, *start, map, *seed, race),
            Self::Join { start } => LocalGame::join_ladder(port, *start, race),
        }
    }

    pub fn annotate(&self, report: &mut Value) {
        match self {
            Self::Computer {
                seed,
                opponent,
                difficulty,
                ..
            } => {
                report["seed"] = json!(seed);
                report["opponent"] = json!(format!("{opponent:?}"));
                report["difficulty"] = json!(*difficulty as u32);
            }
            Self::Host { seed, .. } => {
                report["mode"] = json!("host");
                report["seed"] = json!(seed);
            }
            Self::Join { .. } => report["mode"] = json!("join"),
        }
    }
}

pub(super) fn parse(mut args: Vec<String>) -> Result<Launch, Box<dyn Error>> {
    let rush_flags = args.iter().filter(|arg| *arg == "--rush-goal").count();
    if rush_flags > 1 {
        return Err("duplicate --rush-goal".into());
    }
    let rush_goal = rush_flags == 1;
    if rush_goal {
        args.retain(|arg| arg != "--rush-goal");
    }
    if args.first().is_some_and(|a| a.starts_with("--")) {
        let opts = ladder::parse(&args)?;
        if rush_goal
            && (opts.twelve_pool
                || opts.auto_opening
                || opts.guard_expansion
                || opts.macro_greed
                || opts.timing_attack)
        {
            return Err("--rush-goal requires sole opening control".into());
        }
        let start = opts.start_port;
        let mode = match opts.host {
            Some((map, seed)) => Mode::Host { start, map, seed },
            None => Mode::Join { start },
        };
        let pro_policy = ProPolicyConfig::resolve(
            opts.combat_policy,
            opts.pro_weights,
            opts.pro_log_path,
            opts.pro_temperature,
            opts.pro_seed,
        )?;
        return Ok(Launch {
            mode,
            port: opts.port,
            requested: opts.race,
            caps: opts.caps,
            limit: opts.limit,
            use_gas: opts.gas,
            expand: opts.expand,
            neural: false,
            shadow_models: false,
            reinforce_models: false,
            cohesion: opts.cohesion,
            twelve_pool: opts.twelve_pool,
            auto_opening: opts.auto_opening,
            rush_goal,
            macro_greed: opts.macro_greed,
            timing_attack: opts.timing_attack,
            guard_expansion: opts.guard_expansion,
            early_pair: opts.early_pair,
            boost_pair: opts.boost_pair,
            guard_step: opts.guard_step,
            natural_battery: opts.natural_battery,
            escort_battery: opts.escort_battery,
            pair_supply: opts.pair_supply,
            pair_budget: opts.pair_budget,
            pylon_only: opts.pylon_only,
            finish_site: false,
            book_gas: false,
            play_book: false,
            shadow_book: None,
            mineral_support: false,
            support_tech: opts.support_tech,
            research_stim: opts.research_stim,
            research_glial: false,
            wait_for_support: opts.wait_for_support,
            route_recovery: false,
            batch_waves: opts.batch_waves,
            study_start: opts.study_start,
            directive: if opts.intercept_banelings {
                Some(Directive::InterceptBanelings)
            } else if opts.blink_assault {
                Some(Directive::BlinkAssault)
            } else if opts.split_fire {
                Some(Directive::SplitFire)
            } else {
                opts.intercept.then_some(Directive::Intercept)
            },
            pro_policy,
        });
    }
    let auto_opening_flags = args.iter().filter(|arg| *arg == "--auto-opening").count();
    if auto_opening_flags > 1 {
        return Err("duplicate --auto-opening".into());
    }
    let auto_opening = auto_opening_flags == 1;
    if auto_opening {
        args.retain(|arg| arg != "--auto-opening");
    }
    let macro_greed_flags = args.iter().filter(|arg| *arg == "--macro-greed").count();
    if macro_greed_flags > 1 {
        return Err("duplicate --macro-greed".into());
    }
    let macro_greed = macro_greed_flags == 1;
    if macro_greed {
        args.retain(|arg| arg != "--macro-greed");
    }
    let timing_attack_flags = args.iter().filter(|arg| *arg == "--timing-attack").count();
    if timing_attack_flags > 1 {
        return Err("duplicate --timing-attack".into());
    }
    let timing_attack = timing_attack_flags == 1;
    if timing_attack {
        args.retain(|arg| arg != "--timing-attack");
    }
    if macro_greed && timing_attack {
        return Err("choose at most one of --macro-greed or --timing-attack".into());
    }
    let flags = extract_pro_flags(&mut args)?;
    let pro_policy = ProPolicyConfig::resolve(
        flags.policy,
        flags.weights,
        flags.log_path,
        flags.temperature,
        flags.seed,
    )?;
    let directive = args.last().and_then(|s| combat_flag(s));
    if directive.is_some() {
        args.pop();
        if args.last().and_then(|s| combat_flag(s)).is_some() {
            return Err("choose one combat directive".into());
        }
    }
    let study_start = if args.len() >= 2 && args[args.len() - 2] == "--study-from" {
        let tick = args.pop().expect("study tick present").parse::<u32>()?;
        args.pop();
        Some(tick)
    } else {
        None
    };
    let book_gas = args.len() >= 2 && args[args.len() - 2] == "--book-gas";
    let play_book = args.len() >= 2 && args[args.len() - 2] == "--play-book";
    let shadow_book =
        if play_book || book_gas || (args.len() >= 2 && args[args.len() - 2] == "--shadow-book") {
            let id = args.pop().expect("book id present");
            args.pop();
            if study_start.is_none() {
                return Err("book diagnostics require --study-from".into());
            }
            Some(
                mothman::books::catalog()
                    .lookup(&id)
                    .ok_or("unknown shadow book")?,
            )
        } else {
            None
        };
    let mut flag = |name: &str| {
        if args.last().is_some_and(|s| s == name) {
            args.pop();
            true
        } else {
            false
        }
    };
    let route_recovery = flag("--route-recovery");
    let wait_for_support = flag("--wait-for-support");
    let research_glial = flag("--research-glial");
    let research_stim = flag("--research-stim");
    let support_tech = flag("--support-tech");
    let mineral_support = flag("--mineral-support");
    let split_fire = flag("--split-fire");
    let pair_budget = flag("--pair-budget");
    let pair_supply = flag("--pair-supply");
    let escort_battery = flag("--escort-battery");
    let pylon_only = flag("--pylon-only");
    let natural_battery = flag("--natural-battery");
    let guard_step = flag("--guard-step");
    let boost_pair = flag("--boost-pair");
    let early_pair = flag("--early-pair");
    let guard_expansion = flag("--guard-expansion");
    let finish_site = flag("--finish-site");
    let batch_waves = flag("--batch-waves");
    let twelve_pool = flag("--twelve-pool");
    if batch_waves && !twelve_pool {
        return Err("--batch-waves requires --twelve-pool".into());
    }
    let cohesion = flag("--cohesion");
    let is_model_flag = |flag: &String| {
        matches!(
            flag.as_str(),
            "--models" | "--shadow-models" | "--reinforce-models"
        )
    };
    let mut model_flag = None;
    if args.last().is_some_and(is_model_flag) {
        model_flag = args.pop();
        if args.last().is_some_and(is_model_flag) {
            return Err("choose one of --models, --shadow-models or --reinforce-models".into());
        }
    }
    let neural = model_flag.as_deref() == Some("--models");
    let shadow_models = model_flag.as_deref() == Some("--shadow-models");
    let reinforce_models = model_flag.as_deref() == Some("--reinforce-models");
    if reinforce_models && !twelve_pool {
        return Err("--reinforce-models requires --twelve-pool".into());
    }
    let expand = args.last().is_some_and(|s| s == "--expand");
    if expand {
        args.pop();
    }
    if neural && !expand {
        return Err("models require expansion policy".into());
    }
    let use_gas = args.last().is_some_and(|s| s == "--gas");
    if use_gas {
        args.pop();
    }
    let [
        port,
        map_path,
        requested,
        seed,
        apm,
        epm,
        burst,
        opponent,
        difficulty,
        limit,
    ] = args.as_slice()
    else {
        return Err(
            "usage: matchplay PORT MAP RACE SEED APM EPM BURST_APM OPPONENT DIFFICULTY LOOP_LIMIT [--gas] [--expand] [--models | --shadow-models | --reinforce-models] [--cohesion | --twelve-pool [--batch-waves]] [--rush-goal] [--finish-site] [--guard-expansion [--early-pair | --boost-pair | --guard-step | --natural-battery [--escort-battery] [--pair-supply [--pair-budget]] [--split-fire] | --pylon-only]] [--mineral-support] [--support-tech [--research-stim]] [--research-glial] [--wait-for-support] [--route-recovery] [--shadow-book ID | --book-gas ID | --play-book ID] [--study-from TICK] [--counterattack | --detachment | --intercept | --pursue-worker | --yield-ground | --break-chase | --ranged-volley | --blink-assault]"
                .into(),
        );
    };
    if rush_goal && (twelve_pool || auto_opening || guard_expansion || macro_greed || timing_attack)
    {
        return Err("--rush-goal requires sole opening control".into());
    }
    if auto_opening
        && (requested != "Random" || !use_gas || !expand || cohesion || twelve_pool || neural)
    {
        return Err(
            "automatic XC opening requires Random, gas and expansion without a fixed policy".into(),
        );
    }
    if (macro_greed || timing_attack) && (twelve_pool || auto_opening || guard_expansion) {
        return Err("--macro-greed and --timing-attack require a standard macro opening".into());
    }
    if wait_for_support && (!use_gas || twelve_pool || auto_opening) {
        return Err("coordinated departure requires a standard gas opening".into());
    }
    if research_glial
        && (!use_gas
            || twelve_pool
            || rush_goal
            || !matches!(requested.as_str(), "Zerg" | "Random"))
    {
        return Err("Glial requires standard Zerg or Random with --gas".into());
    }
    if research_stim && (!support_tech || !matches!(requested.as_str(), "Terran" | "Random")) {
        return Err("Stim requires Terran or Random with --support-tech".into());
    }
    if support_tech && !use_gas {
        return Err("support tech requires gas".into());
    }
    if let Some(book) = shadow_book {
        if play_book
            && (!use_gas
                || !expand
                || rush_goal
                || twelve_pool
                || guard_expansion
                || !mothman::books::catalog()
                    .macro_books()
                    .any(|b| b.id == book.id))
        {
            return Err("play-book requires a standard macro book, gas and expansion".into());
        }
        if book_gas && (!use_gas || (twelve_pool && book.id != "zvp-12pool-ling-flood")) {
            return Err("book gas requires gas mining and a matching opening".into());
        }
        let (own, enemy) = book.matchup.races();
        if *requested != format!("{own:?}") || *opponent != format!("{enemy:?}") {
            return Err("shadow book requires matching declared races".into());
        }
    }
    if twelve_pool && (requested != "Zerg" || !use_gas || !expand || cohesion || neural) {
        return Err("12 Pool requires Zerg, gas and expansion without cohesion or models".into());
    }
    if split_fire && !natural_battery {
        return Err("split fire requires natural Battery support".into());
    }
    if pair_budget && !pair_supply {
        return Err("pair budget requires pair supply".into());
    }
    if pair_supply && !natural_battery {
        return Err("pair supply requires natural Battery support".into());
    }
    if escort_battery && !natural_battery {
        return Err("Battery escort requires natural Battery support".into());
    }
    if (natural_battery || pylon_only)
        && ((natural_battery && pylon_only)
            || !guard_expansion
            || !use_gas
            || requested != "Protoss"
            || early_pair
            || boost_pair
            || guard_step
            || directive.is_some()
            || finish_site)
    {
        return Err(
            "choose one support mode with a standard Protoss gas opening and guards".into(),
        );
    }
    if guard_step
        && (!guard_expansion || early_pair || boost_pair || directive.is_some() || finish_site)
    {
        return Err("guard step requires expansion guards without other experiments".into());
    }
    if boost_pair && (early_pair || !guard_expansion || !use_gas || requested != "Protoss") {
        return Err(
            "pair boost requires Protoss, gas and expansion guards without early pair".into(),
        );
    }
    if early_pair && (!guard_expansion || !use_gas) {
        return Err("early pair requires expansion guards and gas".into());
    }
    if guard_expansion && (!expand || twelve_pool) {
        return Err("expansion guards require a standard expanding opening".into());
    }
    let seed = seed.parse::<u32>()?;
    let limit = limit.parse::<u32>()?;
    if limit == 0 || !limit.is_multiple_of(4) || seed == 0 {
        return Err("invalid seed or loop limit".into());
    }
    let caps = Caps {
        apm: apm.parse()?,
        epm: epm.parse()?,
        burst_apm: burst.parse()?,
    };

    Ok(Launch {
        mode: Mode::Computer {
            map: map_path.clone(),
            seed,
            opponent: opponent.parse()?,
            difficulty: difficulty.parse()?,
        },
        port: port.parse()?,
        requested: requested.clone(),
        caps,
        limit,
        use_gas,
        expand,
        neural,
        shadow_models,
        reinforce_models,
        cohesion,
        twelve_pool,
        auto_opening,
        rush_goal,
        macro_greed,
        timing_attack,
        finish_site,
        book_gas,
        play_book,
        shadow_book,
        mineral_support,
        support_tech,
        research_stim,
        research_glial,
        wait_for_support,
        guard_expansion,
        early_pair,
        boost_pair,
        guard_step,
        natural_battery,
        escort_battery,
        pair_supply,
        pair_budget,
        pylon_only,
        batch_waves,
        route_recovery,
        study_start,
        directive: if split_fire {
            Some(Directive::SplitFire)
        } else {
            directive
        },
        pro_policy,
    })
}

struct ProFlags {
    policy: Option<CombatPolicy>,
    weights: Option<PathBuf>,
    log_path: Option<PathBuf>,
    temperature: Option<f32>,
    seed: Option<u64>,
}

fn extract_pro_flags(args: &mut Vec<String>) -> Result<ProFlags, Box<dyn Error>> {
    let mut policy = None;
    let mut weights = None;
    let mut log_path = None;
    let mut temperature = None;
    let mut seed = None;
    let mut kept = Vec::with_capacity(args.len());
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--combat-policy" => {
                if policy.is_some() {
                    return Err("duplicate --combat-policy".into());
                }
                let val = args.get(i + 1).ok_or("missing value for --combat-policy")?;
                policy = Some(CombatPolicy::parse(val)?);
                i += 2;
            }
            "--pro-weights" => {
                if weights.is_some() {
                    return Err("duplicate --pro-weights".into());
                }
                let val = args.get(i + 1).ok_or("missing value for --pro-weights")?;
                weights = Some(PathBuf::from(val));
                i += 2;
            }
            "--pro-log-path" => {
                if log_path.is_some() {
                    return Err("duplicate --pro-log-path".into());
                }
                let val = args.get(i + 1).ok_or("missing value for --pro-log-path")?;
                log_path = Some(PathBuf::from(val));
                i += 2;
            }
            "--pro-temperature" => {
                if temperature.is_some() {
                    return Err("duplicate --pro-temperature".into());
                }
                let val = args
                    .get(i + 1)
                    .ok_or("missing value for --pro-temperature")?;
                let parsed: f32 = val.parse()?;
                if !parsed.is_finite() || parsed < 0.0 {
                    return Err("invalid --pro-temperature".into());
                }
                temperature = Some(parsed);
                i += 2;
            }
            "--pro-seed" => {
                if seed.is_some() {
                    return Err("duplicate --pro-seed".into());
                }
                let val = args.get(i + 1).ok_or("missing value for --pro-seed")?;
                seed = Some(val.parse::<u64>()?);
                i += 2;
            }
            _ => {
                kept.push(std::mem::take(&mut args[i]));
                i += 1;
            }
        }
    }
    *args = kept;
    Ok(ProFlags {
        policy,
        weights,
        log_path,
        temperature,
        seed,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    fn options(args: &str) -> Launch {
        parse(args.split_whitespace().map(String::from).collect()).unwrap()
    }

    #[test]
    fn rush_goal_is_opt_in_for_all_races_and_excludes_other_opening_plans() {
        for race in ["Terran", "Protoss", "Zerg", "Random"] {
            for base in [
                format!("5001 Map {race} 789 540 260 900 Terran 1 6200"),
                format!("--GamePort 5002 --StartPort 5100 --race {race} --caps 540 260 900"),
            ] {
                assert!(!options(&base).rush_goal);
                assert!(options(&format!("{base} --gas --expand --rush-goal")).rush_goal);
                let duplicate = format!("{base} --rush-goal --rush-goal");
                assert!(parse(duplicate.split_whitespace().map(String::from).collect()).is_err());
            }
        }
        for base in [
            "5001 Map Zerg 789 540 260 900 Protoss 1 6200 --gas --expand --twelve-pool",
            "--GamePort 5002 --StartPort 5100 --race Zerg --caps 540 260 900 --gas --expand --twelve-pool",
            "--GamePort 5002 --StartPort 5100 --race Random --caps 540 260 900 --gas --expand --auto-opening",
        ] {
            assert!(!options(base).rush_goal);
            let conflict = format!("{base} --rush-goal");
            assert!(parse(conflict.split_whitespace().map(String::from).collect()).is_err());
        }
    }

    #[test]
    fn book_trial_requires_a_matching_macro_opening_and_local_study() {
        let trial = "5001 Map Zerg 789 540 260 900 Terran 1 6720 --gas --expand --play-book ZvT-16-HATCH-MACRO --study-from 4";
        let flags = options(trial);
        assert!(flags.play_book);
        assert!(!flags.book_gas);
        assert!(!options(&trial.replace("--play-book", "--shadow-book")).play_book);
        for invalid in [
            trial.replace("Terran", "Protoss"),
            trial.replace("--expand ", ""),
            trial.replace("--gas ", ""),
            trial.replace(" --study-from 4", ""),
            trial.replace("--play-book", "--rush-goal --play-book"),
            trial.replace("ZvT-16-HATCH-MACRO", "zvt-26d-roach-ravager-bust"),
            "--GamePort 5002 --StartPort 5100 --race Zerg --caps 540 260 900 --gas --expand --play-book ZvT-16-HATCH-MACRO --study-from 4".into(),
        ] {
            assert!(parse(invalid.split_whitespace().map(String::from).collect()).is_err());
        }
    }

    #[test]
    fn shadow_book_is_scoped_to_the_declared_matchup_and_local_study() {
        let local = "5001 Map Zerg 789 540 260 900 Protoss 1 4200";
        let valid = format!("{local} --shadow-book zvp-12pool-ling-flood --study-from 4");
        assert!(options(&valid).shadow_book.is_some());
        assert!(!options(&valid).book_gas);
        let gas = valid.replace("--shadow-book", "--gas --book-gas");
        assert!(options(&gas).book_gas);
        for invalid in [
            valid.replace("Protoss", "Terran"),
            valid.replace("--shadow-book", "--book-gas"),
            gas.replace("--gas", "--gas --expand --twelve-pool").replace("zvp-12pool-ling-flood", "zvp-19d-speedling-roach-ravager"),
            valid.replace("Zerg", "Random"),
            valid.replace(" --study-from 4", ""),
            valid.replace("zvp-12pool-ling-flood", "unknown"),
            "--GamePort 5002 --StartPort 5100 --race Zerg --caps 540 260 900 --shadow-book zvp-12pool-ling-flood --study-from 4".to_owned(),
        ] {
            assert!(parse(invalid.split_whitespace().map(String::from).collect()).is_err());
        }
    }

    #[test]
    fn participant_cannot_create_or_invent_opponent_metadata() {
        let args = "--GamePort 5002 --StartPort 5100 --LadderServer 127.0.0.1 --race Protoss --caps 540 260 900 --loop-limit 1024";
        let guest = options(args);
        assert!(matches!(guest.mode, Mode::Join { start: 5100 }));
        assert!(!guest.shadow_models && !guest.reinforce_models);
        for model_flag in ["--shadow-models", "--reinforce-models"] {
            let model_args = args.split_whitespace().chain([model_flag]);
            assert!(parse(model_args.map(String::from).collect()).is_err());
        }
        let mut report = json!({});
        guest.mode.annotate(&mut report);
        assert_eq!(report, json!({"mode":"join"}));
    }

    #[test]
    fn roach_speed_is_a_local_experiment() {
        let local = "5001 Map.SC2Map Zerg 789 540 260 900 Terran 1 6200";
        assert!(!options(&format!("{local} --gas --support-tech")).research_glial);
        assert!(options(&format!("{local} --gas --research-glial")).research_glial);
        for args in [
            format!("{local} --research-glial"),
            format!("{local} --gas --twelve-pool --research-glial"),
            "--GamePort 5002 --StartPort 5100 --race Random --caps 540 260 900 --gas --research-glial".to_string(),
        ] {
            assert!(parse(args.split_whitespace().map(str::to_string).collect()).is_err());
        }
    }

    #[test]
    fn stim_is_an_opt_in_local_duel_host_option() {
        let base = "--GamePort 5001 --StartPort 5100 --race Terran --caps 540 260 900";
        let host = format!("{base} --host Map.SC2Map --seed 789 --gas --support-tech");
        let control = options(&host);
        let trial = options(&format!("{host} --research-stim"));
        assert!(!control.research_stim);
        assert!(trial.research_stim);

        let mut report = json!({});
        control.annotate(&mut report);
        assert!(report.get("research_stim").is_none());
        trial.annotate(&mut report);
        assert_eq!(report["research_stim"], true);

        for invalid in [
            format!("{base} --gas --support-tech --research-stim"),
            format!("{} --research-stim", host.replace(" --support-tech", "")),
            format!("{} --research-stim", host.replace("Terran", "Protoss")),
        ] {
            assert!(parse(invalid.split_whitespace().map(String::from).collect()).is_err());
        }
    }

    #[test]
    fn tech_requires_gas_on_both_transports() {
        for base in [
            "5001 Map.SC2Map Terran 789 540 260 900 Terran 1 6200",
            "--GamePort 5002 --StartPort 5100 --race Random --caps 540 260 900",
        ] {
            assert!(!options(base).support_tech);
            assert!(!options(base).wait_for_support);
            assert!(
                options(&format!("{base} --gas --support-tech --wait-for-support"))
                    .wait_for_support
            );
            let no_gas = format!("{base} --wait-for-support");
            assert!(parse(no_gas.split_whitespace().map(str::to_string).collect()).is_err());
            assert!(options(&format!("{base} --gas --support-tech")).support_tech);
            let invalid = format!("{base} --support-tech");
            assert!(parse(invalid.split_whitespace().map(str::to_string).collect()).is_err());
        }
    }

    #[test]
    fn mineral_support_is_exclusive_to_computer_trials() {
        let local = "5001 Map.SC2Map Zerg 789 540 260 900 Terran 1 6200";
        assert!(!options(local).mineral_support);
        let trial = options(&format!("{local} --gas --mineral-support --study-from 4"));
        assert!(trial.mineral_support && trial.use_gas);
        assert_eq!(trial.study_start, Some(4));

        let ladder = "--GamePort 5002 --StartPort 5100 --race Zerg --caps 540 260 900";
        assert!(!options(ladder).mineral_support);
        for flags in [
            "--mineral-support",
            "--host Map.SC2Map --seed 789 --mineral-support",
        ] {
            let args = format!("{ladder} {flags}");
            let args = args.split_whitespace().map(String::from).collect();
            let error = parse(args).err().expect("ladder rejects local option");
            assert_eq!(
                error.to_string(),
                "unknown ladder argument --mineral-support"
            );
        }
    }

    #[test]
    fn split_fire_keeps_the_escort_and_changes_the_army_directive() {
        let cfg = options(
            "5001 Map.SC2Map Protoss 789 540 260 900 Terran 1 6200 --gas --expand --guard-expansion --natural-battery --escort-battery --pair-supply --split-fire --study-from 4",
        );
        assert!(cfg.escort_battery && cfg.pair_supply && !cfg.pair_budget);
        assert_eq!(cfg.directive, Some(Directive::SplitFire));
    }

    #[test]
    fn computer_experiment_keeps_the_same_flags_and_metadata() {
        let cfg = options(
            "5001 Map.SC2Map Random 789 540 260 900 Zerg 2 5600 --gas --expand --models --cohesion --study-from 3700 --detachment",
        );
        assert!(
            cfg.use_gas
                && cfg.expand
                && cfg.neural
                && cfg.cohesion
                && cfg.directive == Some(Directive::Detachment)
        );
        assert_eq!(cfg.study_start, Some(3700));
        let mut report = json!({});
        cfg.mode.annotate(&mut report);
        assert_eq!(report, json!({"seed":789,"opponent":"Zerg","difficulty":2}));
    }

    #[test]
    fn computer_batch_waves_require_twelve_pool() {
        let base = "5001 Map.SC2Map Zerg 789 540 260 900 Protoss 2 5600 --gas --expand";
        assert!(!options(&format!("{base} --twelve-pool")).batch_waves);
        assert!(options(&format!("{base} --twelve-pool --batch-waves")).batch_waves);
        let args = format!("{base} --batch-waves");
        assert_eq!(
            parse(args.split_whitespace().map(String::from).collect())
                .err()
                .unwrap()
                .to_string(),
            "--batch-waves requires --twelve-pool"
        );
    }

    #[test]
    fn computer_shadow_models_are_opt_in_and_do_not_require_expansion() {
        let base = "5001 Map.SC2Map Zerg 789 540 260 900 Protoss 2 5600";
        assert!(!options(base).shadow_models);
        let shadow = options(&format!("{base} --shadow-models"));
        assert!(shadow.shadow_models);
        assert!(!shadow.expand && !shadow.neural && !shadow.use_gas);

        let pool = options(&format!(
            "{base} --gas --expand --shadow-models --twelve-pool"
        ));
        assert!(pool.shadow_models && pool.twelve_pool && !pool.neural);
    }

    #[test]
    fn computer_cannot_use_active_and_shadow_models_together() {
        let base = "5001 Map.SC2Map Zerg 789 540 260 900 Protoss 2 5600 --expand";
        for flags in ["--models --shadow-models", "--shadow-models --models"] {
            let args = format!("{base} {flags}");
            assert!(parse(args.split_whitespace().map(String::from).collect()).is_err());
        }
    }

    #[test]
    fn computer_reinforce_models_requires_twelve_pool_and_is_exclusive() {
        let base = "5001 Map.SC2Map Zerg 789 540 260 900 Protoss 2 5600 --gas --expand";
        assert!(!options(&format!("{base} --twelve-pool")).reinforce_models);
        let cfg = options(&format!("{base} --reinforce-models --twelve-pool"));
        assert!(cfg.reinforce_models && cfg.twelve_pool);
        assert!(!cfg.shadow_models && !cfg.neural);

        let args = format!("{base} --reinforce-models");
        let error = parse(args.split_whitespace().map(String::from).collect())
            .err()
            .unwrap();
        assert_eq!(
            error.to_string(),
            "--reinforce-models requires --twelve-pool"
        );
        for other in ["--models", "--shadow-models"] {
            for flags in [
                format!("{other} --reinforce-models"),
                format!("--reinforce-models {other}"),
            ] {
                let args = format!("{base} {flags} --twelve-pool");
                assert!(parse(args.split_whitespace().map(String::from).collect()).is_err());
            }
        }
    }

    #[test]
    fn report_preserves_the_distinction_between_disabled_and_absent_flags() {
        let base = "5001 Map.SC2Map Protoss 789 540 260 900 Protoss 2 5600";
        let mut report = json!({});
        options(&format!("{base} --intercept")).annotate(&mut report);
        assert_eq!(report["intercept"], true);
        for field in ["pursue_worker", "guard_expansion", "early_pair"] {
            assert!(report.get(field).is_none());
        }
        let mut report = json!({});
        options(&format!("{base} --gas --expand --guard-expansion")).annotate(&mut report);
        assert_eq!(report["guard_expansion"], true);
        assert_eq!(report["early_pair"], false);
        assert_eq!(report["boost_pair"], false);
        assert!(report.get("pair_budget").is_none());
    }

    #[test]
    fn computer_intercept_is_opt_in_and_exclusive() {
        let base = "5001 Map.SC2Map Zerg 789 540 260 900 Protoss 2 5600";
        assert_eq!(options(base).directive, None);
        assert_eq!(
            options(&format!("{base} --study-from 3320 --intercept")).directive,
            Some(Directive::Intercept)
        );
        assert_eq!(
            options(&format!("{base} --pursue-worker")).directive,
            Some(Directive::PursueWorker)
        );
        let mut report = json!({});
        assert!(!options(base).route_recovery);
        let trial = options(&format!(
            "{base} --route-recovery --study-from 3320 --ranged-volley"
        ));
        assert_eq!(trial.directive, Some(Directive::RangedVolley));
        trial.annotate(&mut report);
        assert_eq!(report["ranged_volley"], true);
        let contact = options(&format!("{base} --intercept-banelings"));
        assert_eq!(contact.directive, Some(Directive::InterceptBanelings));
        contact.annotate(&mut report);
        assert_eq!(report["intercept_banelings"], true);
        let blink = options(&format!("{base} --blink-assault"));
        assert_eq!(blink.directive, Some(Directive::BlinkAssault));
        blink.annotate(&mut report);
        assert_eq!(report["blink_assault"], true);
        assert_eq!(report["route_recovery"], true);
        for other in [
            "--counterattack",
            "--detachment",
            "--intercept",
            "--pursue-worker",
            "--yield-ground",
            "--break-chase",
            "--ranged-volley",
            "--blink-assault",
            "--intercept-banelings",
        ] {
            let args = format!("{base} {other} --intercept");
            assert!(parse(args.split_whitespace().map(String::from).collect()).is_err());
        }
    }

    #[test]
    fn pro_policy_flags_parse_for_computer_and_ladder_modes() {
        let comp = options(
            "5001 Map.SC2Map Terran 789 540 260 900 Zerg 2 5600 --combat-policy pro-imitation --pro-weights /tmp/w.json --pro-temperature 0.75 --pro-seed 1337",
        );
        assert_eq!(comp.pro_policy.policy, CombatPolicy::ProImitation);
        assert_eq!(
            comp.pro_policy.weights_path.as_deref(),
            Some(std::path::Path::new("/tmp/w.json"))
        );
        assert!((comp.pro_policy.temperature - 0.75).abs() < 1e-6);
        assert_eq!(comp.pro_policy.seed, 1337);
        let mut report = json!({});
        comp.annotate(&mut report);
        assert_eq!(report["combat_policy"], "pro-imitation");
        assert_eq!(report["pro_seed"], 1337);

        let ladder = options(
            "--GamePort 5002 --StartPort 5100 --race Protoss --caps 540 260 900 --combat-policy pro-hybrid --pro-log-path /tmp/traj.jsonl --pro-temperature 0.0 --pro-seed 9",
        );
        assert_eq!(ladder.pro_policy.policy, CombatPolicy::ProHybrid);
        assert_eq!(
            ladder.pro_policy.log_path.as_deref(),
            Some(std::path::Path::new("/tmp/traj.jsonl"))
        );
        assert_eq!(ladder.pro_policy.seed, 9);

        assert!(
            parse(
                "5001 Map.SC2Map Terran 789 540 260 900 Zerg 2 5600 --combat-policy invalid"
                    .split_whitespace()
                    .map(String::from)
                    .collect()
            )
            .is_err()
        );
        assert!(
            parse(
                "5001 Map.SC2Map Terran 789 540 260 900 Zerg 2 5600 --pro-temperature -0.5"
                    .split_whitespace()
                    .map(String::from)
                    .collect()
            )
            .is_err()
        );
    }

    #[test]
    fn ladder_profiles_resolve_build_feature_default_policy() {
        let expected = if cfg!(feature = "pro-hybrid") {
            CombatPolicy::ProHybrid
        } else if cfg!(feature = "pro-sparring") {
            CombatPolicy::ProImitation
        } else {
            CombatPolicy::Default
        };
        let profiles = [
            "--race Terran --caps 540.0 260.0 900.0 --expand --gas --support-tech --wait-for-support",
            "--race Terran --caps 540.0 260.0 900.0 --expand --gas --rush-goal",
            "--race Protoss --caps 540.0 260.0 900.0 --expand --gas --support-tech --wait-for-support",
            "--race Protoss --caps 540.0 260.0 900.0 --expand --gas --rush-goal",
            "--race Zerg --caps 540.0 260.0 900.0 --expand --gas --wait-for-support",
            "--race Zerg --caps 540.0 260.0 900.0 --expand --gas --rush-goal",
            "--race Random --caps 540.0 260.0 900.0 --expand --gas --support-tech --wait-for-support",
            "--race Random --caps 540.0 260.0 900.0 --expand --gas --rush-goal",
            "--race Terran --caps 540.0 260.0 900.0 --expand --gas --support-tech --wait-for-support --macro-greed",
            "--race Protoss --caps 540.0 260.0 900.0 --expand --gas --support-tech --wait-for-support --macro-greed",
            "--race Zerg --caps 540.0 260.0 900.0 --expand --gas --wait-for-support --macro-greed",
            "--race Random --caps 540.0 260.0 900.0 --expand --gas --support-tech --wait-for-support --macro-greed",
            "--race Terran --caps 540.0 260.0 900.0 --expand --gas --support-tech --wait-for-support --timing-attack",
            "--race Protoss --caps 540.0 260.0 900.0 --expand --gas --support-tech --wait-for-support --timing-attack",
            "--race Zerg --caps 540.0 260.0 900.0 --expand --gas --wait-for-support --timing-attack",
            "--race Random --caps 540.0 260.0 900.0 --expand --gas --support-tech --wait-for-support --timing-attack",
        ];
        for profile in profiles {
            let line = format!(
                "{profile} --GamePort 10002 --StartPort 10002 --LadderServer 127.0.0.1 --OpponentId opaque-id"
            );
            let cfg = options(&line);
            assert!(matches!(cfg.mode, Mode::Join { start: 10002 }));
            assert!(cfg.pro_policy.weights_path.is_none());
            if std::env::var_os("MOTHMAN_COMBAT_POLICY").is_none() {
                assert_eq!(cfg.pro_policy.policy, expected, "profile={profile}");
            }
            let override_default = options(&format!("{line} --combat-policy default"));
            assert_eq!(override_default.pro_policy.policy, CombatPolicy::Default);
        }
        // Positional Computer transport supports --macro-greed and --timing-attack.
        let comp_greed = options(
            "5001 Map.SC2Map Protoss 789 540 260 900 Zerg 2 5600 --gas --expand --support-tech --wait-for-support --macro-greed",
        );
        assert!(comp_greed.macro_greed && !comp_greed.timing_attack && !comp_greed.auto_opening);
        let comp_timing = options(
            "5001 Map.SC2Map Zerg 789 540 260 900 Protoss 2 5600 --gas --expand --wait-for-support --timing-attack",
        );
        assert!(comp_timing.timing_attack && !comp_timing.twelve_pool && !comp_timing.macro_greed);
        let mut rep = json!({});
        comp_timing.annotate(&mut rep);
        assert_eq!(rep["timing_attack"], true);
        assert!(rep.get("macro_greed").is_none());
        // Mutual exclusions on both transports.
        for invalid in [
            "--GamePort 10002 --StartPort 10002 --race Terran --caps 540 260 900 --expand --gas --rush-goal --macro-greed",
            "--GamePort 10002 --StartPort 10002 --race Terran --caps 540 260 900 --expand --gas --rush-goal --timing-attack",
            "5001 Map.SC2Map Terran 789 540 260 900 Zerg 2 5600 --gas --expand --rush-goal --macro-greed",
            "5001 Map.SC2Map Terran 789 540 260 900 Zerg 2 5600 --gas --expand --macro-greed --timing-attack",
            "5001 Map.SC2Map Zerg 789 540 260 900 Protoss 2 5600 --gas --expand --twelve-pool --timing-attack",
            "5001 Map.SC2Map Random 789 540 260 900 Protoss 2 5600 --gas --expand --auto-opening --timing-attack",
        ] {
            assert!(
                parse(invalid.split_whitespace().map(String::from).collect()).is_err(),
                "must reject {invalid}"
            );
        }
    }
}
