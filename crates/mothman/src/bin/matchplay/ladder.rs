//! Loopback-only ladder-style arguments for the native match runner.

use std::{collections::HashSet, path::PathBuf, slice::Iter, str::FromStr};

use mothman::{defense::pro_policy::CombatPolicy, scheduler::Caps, transport::game::Sc2Race};

#[derive(Debug)]
pub struct Options {
    pub port: u16,
    pub start_port: u16,
    pub race: String,
    pub caps: Caps,
    pub limit: u32,
    pub study_start: Option<u32>,
    pub host: Option<(String, u32)>,
    pub gas: bool,
    pub support_tech: bool,
    pub research_stim: bool,
    pub wait_for_support: bool,
    pub expand: bool,
    pub cohesion: bool,
    pub twelve_pool: bool,
    pub auto_opening: bool,
    #[allow(dead_code)]
    pub macro_greed: bool,
    #[allow(dead_code)]
    pub timing_attack: bool,
    pub guard_expansion: bool,
    pub early_pair: bool,
    pub boost_pair: bool,
    pub guard_step: bool,
    pub natural_battery: bool,
    pub escort_battery: bool,
    pub pair_supply: bool,
    pub pair_budget: bool,
    pub split_fire: bool,
    pub blink_assault: bool,
    pub intercept_banelings: bool,
    pub pylon_only: bool,
    pub batch_waves: bool,
    pub intercept: bool,
    #[allow(dead_code)]
    pub combat_policy: Option<CombatPolicy>,
    #[allow(dead_code)]
    pub pro_weights: Option<PathBuf>,
    #[allow(dead_code)]
    pub pro_log_path: Option<PathBuf>,
    #[allow(dead_code)]
    pub pro_temperature: Option<f32>,
    #[allow(dead_code)]
    pub pro_seed: Option<u64>,
}

pub fn parse(args: &[String]) -> Result<Options, String> {
    let mut args = args.iter();
    let mut seen = HashSet::new();
    let (mut port, mut start_port, mut race, mut caps, mut map, mut seed) =
        (None, None, None, None, None, None);
    let (mut combat_policy, mut pro_weights, mut pro_log_path, mut pro_temperature, mut pro_seed) =
        (None, None, None, None, None);
    let mut limit = u32::MAX - 3;
    let mut study_start = None;

    while let Some(flag) = args.next() {
        let flag = flag.as_str();
        if !seen.insert(flag) {
            return Err(format!("duplicate argument {flag}"));
        }
        match flag {
            "--GamePort" => port = Some(number::<u16>(&mut args, flag)?),
            "--StartPort" => start_port = Some(number::<u16>(&mut args, flag)?),
            "--race" => {
                let name = value(&mut args, flag)?;
                name.parse::<Sc2Race>().map_err(str::to_owned)?;
                race = Some(name.to_owned());
            }
            "--caps" => {
                let apm = number::<f64>(&mut args, flag)?;
                let epm = number::<f64>(&mut args, flag)?;
                let burst_apm = number::<f64>(&mut args, flag)?;
                if [apm, epm, burst_apm]
                    .iter()
                    .any(|c| !c.is_finite() || *c < 0.0)
                {
                    return Err("caps must be finite and nonnegative".into());
                }
                caps = Some(Caps {
                    apm,
                    epm,
                    burst_apm,
                });
            }
            "--loop-limit" => limit = number::<u32>(&mut args, flag)?,
            "--study-from" => study_start = Some(number::<u32>(&mut args, flag)?),
            "--host" => map = Some(value(&mut args, flag)?.to_owned()),
            "--seed" => seed = Some(number::<u32>(&mut args, flag)?),
            "--LadderServer" => {
                if !matches!(value(&mut args, flag)?, "127.0.0.1" | "localhost") {
                    return Err("LadderServer must be loopback (127.0.0.1 or localhost)".into());
                }
            }
            // Ladder managers may pass metadata that does not affect play.
            "--OpponentId" | "--BotName" => {
                value(&mut args, flag)?;
            }
            "--combat-policy" => {
                combat_policy = Some(CombatPolicy::parse(value(&mut args, flag)?)?);
            }
            "--pro-weights" => {
                pro_weights = Some(PathBuf::from(value(&mut args, flag)?));
            }
            "--pro-log-path" => {
                pro_log_path = Some(PathBuf::from(value(&mut args, flag)?));
            }
            "--pro-temperature" => {
                let t = number::<f32>(&mut args, flag)?;
                if !t.is_finite() || t < 0.0 {
                    return Err("pro temperature must be finite and nonnegative".into());
                }
                pro_temperature = Some(t);
            }
            "--pro-seed" => {
                pro_seed = Some(number::<u64>(&mut args, flag)?);
            }
            "--gas"
            | "--wait-for-support"
            | "--support-tech"
            | "--research-stim"
            | "--expand"
            | "--cohesion"
            | "--twelve-pool"
            | "--batch-waves"
            | "--guard-expansion"
            | "--early-pair"
            | "--boost-pair"
            | "--guard-step"
            | "--split-fire"
            | "--pair-budget"
            | "--pair-supply"
            | "--escort-battery"
            | "--pylon-only"
            | "--natural-battery"
            | "--auto-opening"
            | "--macro-greed"
            | "--timing-attack"
            | "--intercept"
            | "--blink-assault"
            | "--intercept-banelings" => {}
            _ => return Err(format!("unknown ladder argument {flag}")),
        }
    }

    let port = port.ok_or("missing --GamePort")?;
    let start_port = start_port.ok_or("missing --StartPort")?;
    let last_peer_port = start_port
        .checked_add(5)
        .ok_or("invalid --StartPort range")?;
    if port == 0 || start_port == 0 {
        return Err("GamePort and StartPort must be nonzero".into());
    }
    // AI Arena can use StartPort itself for GamePort. Peer ports start one higher.
    if (start_port + 1..=last_peer_port).contains(&port) {
        return Err("GamePort overlaps the ladder peer port range".into());
    }
    if limit == 0 || !limit.is_multiple_of(4) {
        return Err("loop limit must be a positive multiple of four".into());
    }
    if study_start.is_some_and(|tick| tick == 0 || tick >= limit || !tick.is_multiple_of(4)) {
        return Err("study start must be a positive multiple of four below the loop limit".into());
    }
    let host = match (map, seed) {
        (Some(map), Some(seed)) if seed != 0 => Some((map, seed)),
        (Some(_), _) => return Err("--host requires nonzero --seed".into()),
        (None, Some(_)) => return Err("--seed requires --host".into()),
        (None, None) => None,
    };

    let twelve_pool = seen.contains("--twelve-pool");
    let auto_opening = seen.contains("--auto-opening");
    let macro_greed = seen.contains("--macro-greed");
    let timing_attack = seen.contains("--timing-attack");
    if macro_greed && timing_attack {
        return Err("choose at most one of --macro-greed or --timing-attack".into());
    }
    if (macro_greed || timing_attack) && (twelve_pool || auto_opening) {
        return Err("--macro-greed and --timing-attack require a standard macro opening".into());
    }
    if auto_opening
        && (race.as_deref() != Some("Random")
            || !seen.contains("--gas")
            || !seen.contains("--expand")
            || seen.contains("--cohesion")
            || twelve_pool)
    {
        return Err(
            "automatic XC opening requires Random, gas and expansion without a fixed policy".into(),
        );
    }
    let wait_for_support = seen.contains("--wait-for-support");
    if wait_for_support && (!seen.contains("--gas") || twelve_pool || auto_opening) {
        return Err("coordinated departure requires a standard gas opening".into());
    }
    let support_tech = seen.contains("--support-tech");
    if support_tech && !seen.contains("--gas") {
        return Err("support tech requires gas".into());
    }
    let research_stim = seen.contains("--research-stim");
    if research_stim
        && (host.is_none()
            || !support_tech
            || !matches!(race.as_deref(), Some("Terran" | "Random")))
    {
        return Err("Stim requires a Terran or Random host with --support-tech".into());
    }
    let guard_expansion = seen.contains("--guard-expansion");
    let early_pair = seen.contains("--early-pair");
    let boost_pair = seen.contains("--boost-pair");
    let guard_step = seen.contains("--guard-step");
    let natural_battery = seen.contains("--natural-battery");
    let split_fire = seen.contains("--split-fire");
    let blink_assault = seen.contains("--blink-assault");
    let intercept_banelings = seen.contains("--intercept-banelings");
    if (blink_assault && (split_fire || seen.contains("--intercept")))
        || (intercept_banelings && (blink_assault || split_fire || seen.contains("--intercept")))
    {
        return Err("choose one combat directive".into());
    }
    let pair_budget = seen.contains("--pair-budget");
    let pair_supply = seen.contains("--pair-supply");
    let escort_battery = seen.contains("--escort-battery");
    let pylon_only = seen.contains("--pylon-only");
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
            || !seen.contains("--gas")
            || race.as_deref() != Some("Protoss")
            || early_pair
            || boost_pair
            || guard_step
            || seen.contains("--intercept"))
    {
        return Err(
            "choose one support mode with a standard Protoss gas opening and guards".into(),
        );
    }
    if guard_step && (!guard_expansion || early_pair || boost_pair || seen.contains("--intercept"))
    {
        return Err("guard step requires expansion guards without other experiments".into());
    }
    if boost_pair
        && (early_pair
            || !guard_expansion
            || !seen.contains("--gas")
            || race.as_deref() != Some("Protoss"))
    {
        return Err(
            "pair boost requires Protoss, gas and expansion guards without early pair".into(),
        );
    }
    if early_pair && (!guard_expansion || !seen.contains("--gas")) {
        return Err("early pair requires expansion guards and gas".into());
    }
    if guard_expansion
        && (host.is_none()
            || !seen.contains("--expand")
            || twelve_pool
            || auto_opening
            || macro_greed
            || timing_attack
            || seen.contains("--cohesion"))
    {
        return Err("expansion guards require a standard expanding local host".into());
    }
    let batch_waves = seen.contains("--batch-waves");
    if batch_waves && !twelve_pool {
        return Err("--batch-waves requires --twelve-pool".into());
    }
    if twelve_pool
        && (race.as_deref() != Some("Zerg")
            || !seen.contains("--expand")
            || !seen.contains("--gas")
            || seen.contains("--cohesion"))
    {
        return Err("12 Pool requires Zerg, gas and expansion without cohesion".into());
    }
    Ok(Options {
        auto_opening,
        macro_greed,
        timing_attack,
        guard_expansion,
        early_pair,
        boost_pair,
        guard_step,
        natural_battery,
        escort_battery,
        pair_supply,
        pair_budget,
        split_fire,
        blink_assault,
        intercept_banelings,
        pylon_only,
        twelve_pool,
        batch_waves,
        port,
        start_port,
        race: race.ok_or("missing --race")?,
        caps: caps.ok_or("missing --caps")?,
        limit,
        study_start,
        host,
        gas: seen.contains("--gas"),
        support_tech,
        research_stim,
        wait_for_support,
        expand: seen.contains("--expand"),
        cohesion: seen.contains("--cohesion"),
        intercept: seen.contains("--intercept"),
        combat_policy,
        pro_weights,
        pro_log_path,
        pro_temperature,
        pro_seed,
    })
}

fn value<'a>(args: &mut Iter<'a, String>, flag: &str) -> Result<&'a str, String> {
    args.next()
        .map(String::as_str)
        .filter(|value| !value.trim().is_empty() && !value.starts_with("--"))
        .ok_or_else(|| format!("missing value for {flag}"))
}

fn number<T: FromStr>(args: &mut Iter<'_, String>, flag: &str) -> Result<T, String> {
    let value = value(args, flag)?;
    value
        .parse()
        .map_err(|_| format!("invalid value for {flag}: {value}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    const BASE: &[&str] = &[
        "--GamePort",
        "5001",
        "--StartPort",
        "5100",
        "--race",
        "Terran",
        "--caps",
        "540",
        "260",
        "900",
    ];

    fn opts(args: &[&str]) -> Result<Options, String> {
        parse(&args.iter().map(|arg| (*arg).to_owned()).collect::<Vec<_>>())
    }

    #[test]
    fn split_fire_is_local_to_battery_drills() {
        let mut args = BASE.to_vec();
        args[5] = "Protoss";
        args.extend([
            "--expand",
            "--gas",
            "--guard-expansion",
            "--host",
            "Map.SC2Map",
            "--seed",
            "817",
            "--split-fire",
        ]);
        assert!(opts(&args).is_err());
        args.extend(["--natural-battery", "--escort-battery"]);
        assert!(opts(&args).unwrap().split_fire);
        args.push("--intercept");
        assert!(opts(&args).is_err());
    }

    #[test]
    fn budget_experiment_requires_supply_and_battery() {
        let mut args = BASE.to_vec();
        args[5] = "Protoss";
        args.extend([
            "--expand",
            "--gas",
            "--guard-expansion",
            "--host",
            "Map.SC2Map",
            "--seed",
            "817",
            "--pair-supply",
        ]);
        assert!(opts(&args).is_err());
        args.pop();
        args.extend(["--natural-battery", "--pair-budget"]);
        assert!(opts(&args).is_err());
        args.push("--pair-supply");
        assert!(opts(&args).unwrap().pair_budget);
    }

    #[test]
    fn battery_escort_cannot_bypass_the_guarded_opening() {
        let mut args = BASE.to_vec();
        args[5] = "Protoss";
        args.extend([
            "--expand",
            "--gas",
            "--guard-expansion",
            "--host",
            "Map.SC2Map",
            "--seed",
            "817",
            "--escort-battery",
        ]);
        assert!(opts(&args).is_err());
        args.push("--pylon-only");
        assert!(opts(&args).is_err());
        args.pop();
        args.push("--natural-battery");
        assert!(opts(&args).unwrap().escort_battery);
        args.push("--boost-pair");
        assert!(opts(&args).is_err());
    }

    #[test]
    fn support_modes_are_exclusive_and_require_the_local_protoss_host() {
        for mode in ["--natural-battery", "--pylon-only"] {
            let mut args = BASE.to_vec();
            args[5] = "Protoss";
            args.extend(["--expand", "--gas", "--guard-expansion", mode]);
            assert!(opts(&args).is_err());
            args.extend(["--host", "Map.SC2Map", "--seed", "817"]);
            let options = opts(&args).unwrap();
            assert_eq!(options.natural_battery, mode == "--natural-battery");
            assert_eq!(options.pylon_only, mode == "--pylon-only");
            for incompatible in [
                "--guard-step",
                "--boost-pair",
                "--early-pair",
                "--pylon-only",
                "--natural-battery",
            ] {
                args.push(incompatible);
                assert!(opts(&args).is_err());
                args.pop();
            }
            args[5] = "Zerg";
            assert!(opts(&args).is_err());
        }
    }

    #[test]
    fn boost_pair_is_only_a_guarded_protoss_experiment() {
        let mut args = BASE.to_vec();
        args.extend([
            "--guard-expansion",
            "--expand",
            "--host",
            "Map.SC2Map",
            "--seed",
            "817",
            "--gas",
            "--boost-pair",
        ]);
        assert!(opts(&args).is_err());
        args[5] = "Protoss";
        assert!(opts(&args).unwrap().boost_pair);
        args.push("--early-pair");
        assert!(opts(&args).is_err());
    }

    #[test]
    fn guard_step_requires_a_dedicated_local_reserve() {
        let mut args = BASE.to_vec();
        args.extend([
            "--expand",
            "--host",
            "Map.SC2Map",
            "--seed",
            "817",
            "--guard-step",
        ]);
        assert!(opts(&args).is_err());
        args.push("--guard-expansion");
        assert!(opts(&args).unwrap().guard_step);
        args.extend(["--gas", "--early-pair"]);
        assert!(opts(&args).is_err());
    }

    #[test]
    fn expansion_reserve_is_restricted_to_the_local_host() {
        let mut args = BASE.to_vec();
        args.extend(["--guard-expansion", "--expand"]);
        assert!(opts(&args).is_err());
        args.extend(["--host", "Map.SC2Map", "--seed", "817"]);
        assert!(opts(&args).unwrap().guard_expansion);
        args.push("--early-pair");
        assert!(opts(&args).is_err());
        args.push("--gas");
        assert!(opts(&args).unwrap().early_pair);
        args.push("--cohesion");
        assert!(opts(&args).is_err());
    }
    #[test]
    fn only_enable_the_pool_with_its_required_producers() {
        let mut args = BASE.to_vec();
        args.push("--twelve-pool");
        assert!(opts(&args).is_err());
        args[5] = "Zerg";
        assert!(opts(&args).is_err());
        args.push("--gas");
        assert!(opts(&args).is_err());
        args.push("--expand");
        assert!(opts(&args).unwrap().twelve_pool);
        args.push("--cohesion");
        assert!(opts(&args).is_err());
    }

    #[test]
    fn automatic_opening_is_an_explicit_random_profile() {
        let mut args = BASE.to_vec();
        args[5] = "Random";
        args.extend(["--auto-opening", "--gas"]);
        assert!(opts(&args).is_err());
        args.push("--expand");
        assert!(opts(&args).unwrap().auto_opening);
        for flag in ["--twelve-pool", "--cohesion", "--batch-waves"] {
            args.push(flag);
            assert!(opts(&args).is_err());
            args.pop();
        }
        args[5] = "Zerg";
        assert!(opts(&args).is_err());
    }

    #[test]
    fn batch_waves_are_opt_in_for_twelve_pool() {
        let mut args = BASE.to_vec();
        args[5] = "Zerg";
        args.extend(["--gas", "--expand", "--batch-waves"]);
        assert_eq!(
            opts(&args).unwrap_err(),
            "--batch-waves requires --twelve-pool"
        );
        args.push("--twelve-pool");
        assert!(opts(&args).unwrap().batch_waves);
        args.remove(BASE.len() + 2);
        assert!(!opts(&args).unwrap().batch_waves);
    }

    #[test]
    fn reads_host_game_and_explicit_local_strategy_flags() {
        let mut args = vec!["--host", "Local Map.SC2Map", "--seed", "42"];
        args.extend_from_slice(BASE);
        args.extend(["--loop-limit", "1024", "--gas", "--expand", "--cohesion"]);
        let options = opts(&args).unwrap();
        assert_eq!(options.host, Some(("Local Map.SC2Map".into(), 42)));
        assert_eq!(
            (options.port, options.start_port, options.limit),
            (5001, 5100, 1024)
        );
        assert_eq!(options.race, "Terran");
        assert!(options.gas && options.expand && options.cohesion);
        assert_eq!(
            (options.caps.apm, options.caps.epm, options.caps.burst_apm),
            (540., 260., 900.)
        );
    }

    #[test]
    fn accepts_ai_arena_game_port_equal_to_start_port() {
        let options = opts(&[
            "--race",
            "Terran",
            "--caps",
            "540",
            "260",
            "900",
            "--GamePort",
            "10002",
            "--LadderServer",
            "127.0.0.1",
            "--StartPort",
            "10002",
            "--OpponentId",
            "opaque-id",
        ])
        .unwrap();
        assert_eq!((options.port, options.start_port), (10002, 10002));
        assert_eq!(options.host, None);
    }

    #[test]
    fn reads_ladder_guest_metadata_and_uses_aligned_default_limit() {
        let mut args = BASE.to_vec();
        args[1] = "5002";
        args[5] = "Protoss";
        args.extend([
            "--LadderServer",
            "127.0.0.1",
            "--OpponentId",
            "opaque-id",
            "--BotName",
            "Mothman",
        ]);
        let options = opts(&args).unwrap();
        assert_eq!(options.host, None);
        assert_eq!(options.race, "Protoss");
        assert_eq!(
            (options.port, options.start_port, options.limit),
            (5002, 5100, u32::MAX - 3)
        );
        assert!(!options.gas && !options.expand && !options.cohesion);
    }

    #[test]
    fn accepts_only_aligned_study_ticks_strictly_inside_the_match() {
        assert_eq!(opts(BASE).unwrap().study_start, None);
        let valid = [BASE, &["--study-from", "1020", "--loop-limit", "1024"]].concat();
        assert_eq!(opts(&valid).unwrap().study_start, Some(1020));
        for tick in ["0", "3", "1024", "1028", "-4"] {
            let invalid = [BASE, &["--study-from", tick, "--loop-limit", "1024"]].concat();
            assert!(opts(&invalid).is_err(), "{invalid:?}");
        }
        let duplicate = [BASE, &["--study-from", "4", "--study-from", "8"]].concat();
        assert!(opts(&duplicate).is_err());
    }

    #[test]
    fn baneling_interception_is_opt_in_and_exclusive() {
        assert!(!opts(BASE).unwrap().intercept_banelings);
        assert!(
            opts(&[BASE, &["--intercept-banelings"]].concat())
                .unwrap()
                .intercept_banelings
        );
        for other in ["--intercept", "--blink-assault", "--split-fire"] {
            assert!(opts(&[BASE, &["--intercept-banelings", other]].concat()).is_err());
        }
    }

    #[test]
    fn intercept_is_optional_for_host_and_guest() {
        assert!(!opts(BASE).unwrap().intercept);
        assert!(opts(&[BASE, &["--intercept"]].concat()).unwrap().intercept);
        let host = [
            BASE,
            &["--host", "Local Map.SC2Map", "--seed", "42", "--intercept"],
        ]
        .concat();
        assert!(opts(&host).unwrap().intercept);
        for other in ["--counterattack", "--detachment", "--steady", "--intercept"] {
            assert!(opts(&[BASE, &["--intercept", other]].concat()).is_err());
        }
    }

    #[test]
    fn rejects_invalid_ports_races_caps_and_limits() {
        for (index, bad) in [
            (1, "0"),
            (1, "65536"),
            (1, "5101"),
            (3, "0"),
            (3, "65531"),
            (5, "ProtossOverride"),
            (7, "-1"),
            (8, "NaN"),
            (9, "inf"),
        ] {
            let mut args = BASE.to_vec();
            args[index] = bad;
            assert!(opts(&args).is_err(), "{args:?}");
        }
        for suffix in [
            &["--loop-limit", "0"][..],
            &["--loop-limit", "1023"],
            &["--LadderServer", "192.168.0.5"],
            &["--OpponentId", "--gas"],
            &["--host", "map.SC2Map"],
            &["--seed", "42"],
            &["--host", "map.SC2Map", "--seed", "0"],
            &["--gas", "--gas"],
            &["--race", "Zerg"],
            &["--unsupported"],
        ] {
            assert!(opts(&[BASE, suffix].concat()).is_err(), "{suffix:?}");
        }
        assert!(opts(&BASE[..6]).is_err());
        assert!(opts(&[&BASE[..4], &BASE[6..]].concat()).is_err());
    }

    #[test]
    fn playstyle_profiles_are_opt_in_and_validate_combinations() {
        let base_parsed = opts(BASE).unwrap();
        assert!(!base_parsed.macro_greed && !base_parsed.timing_attack);

        // Greedy Macro (Z2/T2/P2/X2): standard expanding openings with --macro-greed.
        let greedy = opts(
            &[
                BASE,
                &[
                    "--gas",
                    "--expand",
                    "--support-tech",
                    "--wait-for-support",
                    "--macro-greed",
                ],
            ]
            .concat(),
        )
        .unwrap();
        assert!(greedy.macro_greed && !greedy.timing_attack);

        // Pro 2-Base Timing (ZR/TR/PR/XR): standard expanding openings with --timing-attack.
        let tr = opts(
            &[
                BASE,
                &[
                    "--gas",
                    "--expand",
                    "--support-tech",
                    "--wait-for-support",
                    "--timing-attack",
                ],
            ]
            .concat(),
        )
        .unwrap();
        assert!(tr.timing_attack && !tr.macro_greed);

        let zr = opts(&[
            "--GamePort",
            "5002",
            "--StartPort",
            "5100",
            "--race",
            "Zerg",
            "--caps",
            "540",
            "260",
            "900",
            "--gas",
            "--expand",
            "--wait-for-support",
            "--timing-attack",
        ])
        .unwrap();
        assert!(zr.timing_attack && !zr.twelve_pool && !zr.macro_greed);

        let xr = opts(&[
            "--GamePort",
            "5002",
            "--StartPort",
            "5100",
            "--race",
            "Random",
            "--caps",
            "540",
            "260",
            "900",
            "--gas",
            "--expand",
            "--support-tech",
            "--wait-for-support",
            "--timing-attack",
        ])
        .unwrap();
        assert!(xr.timing_attack && !xr.auto_opening && !xr.macro_greed);

        // Mutual exclusions and duplicates fail cleanly.
        assert!(opts(&[BASE, &["--macro-greed", "--timing-attack"]].concat()).is_err());
        assert!(opts(&[BASE, &["--macro-greed", "--macro-greed"]].concat()).is_err());
        assert!(opts(&[BASE, &["--timing-attack", "--timing-attack"]].concat()).is_err());
        for flag in ["--macro-greed", "--timing-attack"] {
            assert!(
                opts(&[
                    "--GamePort",
                    "5002",
                    "--StartPort",
                    "5100",
                    "--race",
                    "Zerg",
                    "--caps",
                    "540",
                    "260",
                    "900",
                    "--gas",
                    "--expand",
                    "--twelve-pool",
                    flag,
                ])
                .is_err()
            );
            assert!(
                opts(&[
                    "--GamePort",
                    "5002",
                    "--StartPort",
                    "5100",
                    "--race",
                    "Random",
                    "--caps",
                    "540",
                    "260",
                    "900",
                    "--gas",
                    "--expand",
                    "--auto-opening",
                    flag,
                ])
                .is_err()
            );
        }
    }
}
