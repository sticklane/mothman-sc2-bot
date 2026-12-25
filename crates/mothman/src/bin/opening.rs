//! Native local SC2 opening and combat drills.
#[path = "opening/army.rs"]
mod army;
#[path = "opening/build_order.rs"]
mod build_order;
#[path = "opening/formation.rs"]
mod formation;
#[path = "opening/fronts.rs"]
mod fronts;
#[path = "opening/raid.rs"]
mod raid;
#[path = "opening/shadow.rs"]
mod shadow;
#[path = "opening/withdraw.rs"]
mod withdraw;
use build_order::{BuildOrder, Goal};
use formation::{Formation, Scenario};
use fronts::Front;
use mothman::local::{building, mining, production};
use mothman::{
    actions::Action,
    camera::CameraTour,
    defense::Directive,
    economy::*,
    runtime::{FrameInput, Runtime},
    scheduler::{Candidate, Caps},
    transport::game::LocalGame,
};
use raid::Raid;
use serde_json::json;
use std::{env, error::Error, num::NonZeroU32};

const RAID_LOOPS: u32 = 448;
// Sixty seconds includes the first reinforcement even when a new
// provider must be finished before the next combat order can start.
const PRODUCTION_RAID_LOOPS: u32 = 1344;

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<_> = env::args().skip(1).collect();
    let [
        port,
        map_path,
        requested,
        seed,
        apm,
        epm,
        burst,
        options @ ..,
    ] = args.as_slice()
    else {
        return Err("usage: opening PORT MAP RACE SEED APM EPM BURST_APM [[--first-supply | --first-production | --first-army | --second-army [--forecast-supply] [--shadow-models [--respond-to-deficit]]] [--recover-workers] | --fronts N] [--site I | --active-site I] [--policy MODE] [--gap TILES] [--forces OURS THEIRS] [--formation JSON | --study JSON [--alternative MODE]] [--raid UNIT_TYPE COUNT [--approach] [--raid-at LOOP] [--queen [--pool-first]] [--contact-assist]] [--observe-until LOOP]".into());
    };
    let (mut n, mut site, mut active, mut policy, mut gap, mut forces, mut horizon) =
        (0usize, None, None, "defend", 4u32, [2u32, 3], 0u32);
    let mut goal = Goal::Worker;
    let mut recover_workers = false;
    let mut forecast_supply = false;
    let mut shadow_models = false;
    let mut respond_to_deficit = false;
    let mut queen = false;
    let mut pool_first = false;
    let mut contact_assist = false;
    let mut raid_spec = None;
    let mut raid_at = None;
    let mut approach = false;
    let mut formation = None;
    let mut study = None;
    let mut alternative = None;
    let mut options = options.iter().map(String::as_str);
    while let Some(flag) = options.next() {
        if flag == "--approach" {
            approach = true;
            continue;
        }
        if flag == "--pool-first" {
            pool_first = true;
            continue;
        }
        if flag == "--queen" {
            queen = true;
            continue;
        }
        if flag == "--contact-assist" {
            contact_assist = true;
            continue;
        }
        if flag == "--respond-to-deficit" {
            respond_to_deficit = true;
            continue;
        }
        if flag == "--shadow-models" {
            shadow_models = true;
            continue;
        }
        if flag == "--forecast-supply" {
            forecast_supply = true;
            continue;
        }
        if flag == "--recover-workers" {
            recover_workers = true;
            continue;
        }
        let milestone = match flag {
            "--first-supply" => Some(Goal::Supply),
            "--first-production" => Some(Goal::Production),
            "--first-army" => Some(Goal::Army),
            "--second-army" => {
                recover_workers = true;
                Some(Goal::SecondArmy)
            }
            _ => None,
        };
        if let Some(step) = milestone {
            goal = goal.max(step);
            continue;
        }
        let arg = options.next().ok_or("missing option argument")?;
        match flag {
            "--raid-at" => {
                let tick = arg.parse::<u32>()?;
                if tick == 0
                    || tick > 4096
                    || !tick.is_multiple_of(4)
                    || raid_at.replace(tick).is_some()
                {
                    return Err("expected one raid loop divisible by four in 4..=4096".into());
                }
            }
            "--raid" => {
                let kind = arg.parse::<u32>()?;
                let count = options.next().ok_or("missing raid count")?.parse::<u32>()?;
                if kind == 0
                    || !(1..=5).contains(&count)
                    || raid_spec.replace((kind, count)).is_some()
                {
                    return Err("expected one enemy type and 1 to 5 attackers".into());
                }
                goal = goal.max(Goal::Army);
            }
            "--study" => study = Some(serde_json::from_str::<Vec<Formation>>(arg)?),
            "--formation" => formation = Some(serde_json::from_str::<Formation>(arg)?),
            "--fronts" => n = arg.parse()?,
            "--site" => site = Some(arg.parse::<usize>()?),
            "--active-site" => active = Some(arg.parse::<usize>()?),
            "--alternative" => alternative = Some(arg),
            "--policy" => policy = arg,
            "--gap" => gap = arg.parse()?,
            "--forces" => {
                forces = [
                    arg.parse()?,
                    options.next().ok_or("missing attacker count")?.parse()?,
                ]
            }
            "--observe-until" => horizon = arg.parse()?,
            _ => return Err(format!("unexpected option {flag}").into()),
        }
    }
    if !matches!(
        policy,
        "defend"
            | "assist"
            | "assist-skirmish"
            | "withdraw"
            | "volley-exit"
            | "passive"
            | "assess"
            | "skirmish"
            | "reinforce"
            | "skip-duplicates"
            | "split-fire"
            | "ranged-volley"
            | "focus-fire"
            | "bonus-fire"
            | "idle-attack-move"
            | "covered-withdrawal"
            | "exposed-volley"
            | "exposed-withdrawal"
            | "steady-fire"
            | "coordinated-fire"
            | "intercept"
            | "assess-raid"
            | "break-off"
            | "stop-on-loss"
    ) || !(3..=7).contains(&gap)
        || !forces.iter().all(|n| (1..=5).contains(n))
        || alternative.is_some_and(|mode| {
            study.is_none()
                || !matches!(
                    mode,
                    "assess"
                        | "skirmish"
                        | "reinforce"
                        | "passive"
                        | "skip-duplicates"
                        | "split-fire"
                        | "ranged-volley"
                        | "focus-fire"
                        | "bonus-fire"
                        | "idle-attack-move"
                        | "covered-withdrawal"
                        | "exposed-volley"
                        | "exposed-withdrawal"
                        | "steady-fire"
                        | "coordinated-fire"
                        | "intercept"
                        | "assess-raid"
                        | "break-off"
                        | "stop-on-loss"
                )
        })
        || ((matches!(policy, "assist" | "assist-skirmish") || approach) && raid_spec.is_none())
        || (raid_at.is_some()
            && (requested != "Zerg"
                || goal != Goal::SecondArmy
                || raid_spec.is_none()
                || forecast_supply
                || respond_to_deficit))
        || (pool_first && (!queen || raid_at.is_none()))
        || (queen
            && (requested != "Zerg"
                || goal != Goal::SecondArmy
                || raid_spec.is_none()
                || forecast_supply
                || respond_to_deficit))
        || (contact_assist && (policy != "assist" || raid_spec.is_none()))
        || (respond_to_deficit && (!shadow_models || raid_spec.is_none() || requested != "Zerg"))
        || ((forecast_supply || shadow_models) && goal != Goal::SecondArmy)
        || (goal == Goal::SecondArmy && horizon != 0)
        || (recover_workers && goal == Goal::Worker)
        || horizon > goal.limit()
        || !horizon.is_multiple_of(4)
        || n > 5
        || (goal != Goal::Worker && n != 0)
        || (raid_spec.is_some()
            && (horizon != 0
                || !matches!(policy, "passive" | "defend" | "assist" | "assist-skirmish")))
        || (n == 0 && ((raid_spec.is_none() && policy != "defend") || gap != 4 || forces != [2, 3]))
        || site.is_some_and(|s| n != 1 || !(1..=5).contains(&s) || active.is_some())
        || active.is_some_and(|s| s == 0 || s > n)
    {
        return Err("invalid native opening configuration".into());
    }
    if let Some(spec) = &formation {
        if n == 0 || forces != [2, 3] || gap != 4 {
            return Err("formation sets both unit counts and offsets".into());
        }
        forces = spec.counts()?;
    }
    let scenario = Scenario {
        formation,
        gap,
        forces,
    };
    let skip = site.unwrap_or(1) - 1;
    let seed = seed.parse()?;
    let mut game = LocalGame::start(port.parse()?, map_path, requested, seed)?;
    let spec = Trial {
        requested,
        seed,
        caps: [apm, epm, burst],
        n,
        active,
        skip,
        horizon,
        goal,
        raid_spec,
        raid_at,
        approach,
        forecast_supply,
        shadow_models,
        respond_to_deficit,
        queen,
        pool_first,
        contact_assist,
        recover_workers,
    };
    let report = if let Some(formations) = study {
        if n == 0
            || active.is_some()
            || site.is_some()
            || scenario.formation.is_some()
            || policy != "defend"
            || gap != 4
            || forces != [2, 3]
            || formations.is_empty()
        {
            return Err(
                "study expects a nonempty list of formations with no scenario overrides".into(),
            );
        }
        let alternative = alternative.unwrap_or("assess");
        let mut trials = vec![];
        for fixture in formations {
            if !trials.is_empty() {
                game.restart()?;
            }
            let formation = Scenario {
                gap,
                forces: fixture.counts()?,
                formation: Some(fixture.clone()),
            };
            let pair = (|| -> Result<_, Box<dyn Error>> {
                let defend = run(&mut game, &spec, &formation, "defend")?;
                game.restart()?;
                let experimental = run(&mut game, &spec, &formation, alternative)?;
                Ok(json!({"fixture":fixture,"defend":defend,(alternative):experimental}))
            })();
            trials.push(pair.unwrap_or_else(|e| json!({"fixture":fixture,"error":e.to_string()})));
        }
        json!({"trials":trials})
    } else {
        run(&mut game, &spec, &scenario, policy)?
    };
    game.close()?;
    println!("{report}");
    Ok(())
}

#[derive(Clone, Copy)]
struct Trial<'a> {
    requested: &'a str,
    seed: u32,
    caps: [&'a str; 3],
    n: usize,
    active: Option<usize>,
    skip: usize,
    horizon: u32,
    goal: Goal,
    raid_spec: Option<(u32, u32)>,
    raid_at: Option<u32>,
    approach: bool,
    forecast_supply: bool,
    shadow_models: bool,
    respond_to_deficit: bool,
    queen: bool,
    pool_first: bool,
    contact_assist: bool,
    recover_workers: bool,
}

// A policy can affect every site once its first order changes. Keep one
// ordered history for the whole game, including macro and camera actions.
// All action replies must be Success or the trial fails before publication.
#[derive(serde::Serialize)]
struct Decision {
    tick: u32,
    observation: String,
    actions: Vec<(Option<u32>, String)>,
    setup: Vec<String>,
}

impl Decision {
    fn observe(world: &mothman::world::World) -> Self {
        Self {
            tick: world.tick,
            observation: mothman::local::observation::digest(world),
            actions: Vec::new(),
            setup: Vec::new(),
        }
    }
}

fn run(
    game: &mut LocalGame,
    spec: &Trial<'_>,
    scenario: &Scenario,
    policy: &str,
) -> Result<serde_json::Value, Box<dyn Error>> {
    let Trial {
        requested,
        seed,
        caps: [apm, epm, burst],
        n,
        active,
        skip,
        horizon,
        goal,
        raid_spec,
        raid_at,
        approach,
        forecast_supply,
        shadow_models,
        respond_to_deficit,
        queen,
        pool_first,
        contact_assist,
        recover_workers,
    } = *spec;
    let (gap, forces) = (scenario.gap, scenario.forces);
    let mut decisions = scenario.formation.as_ref().map(|_| Vec::<Decision>::new());
    let mut runtime = Runtime::new(Caps {
        apm: apm.parse()?,
        epm: epm.parse()?,
        burst_apm: burst.parse()?,
    })?;
    let mut shadow = shadow_models.then(shadow::Shadow::load).transpose()?;
    let (map, data) = game.load()?;
    let mut camera = CameraTour::default();
    let mut world = game.observe()?;
    if world.tick != 0 {
        return Err("SC2 failed to start at loop zero".into());
    }
    let (race, worker) = world
        .allies
        .values()
        .find_map(|u| match u.kind {
            18 => Some((WorkerRace::Terran, 45)),
            59 => Some((WorkerRace::Protoss, 84)),
            86 => Some((WorkerRace::Zerg, 104)),
            _ => None,
        })
        .ok_or("no starting town hall")?;
    if requested != "Random" && requested != format!("{race:?}") {
        return Err("starting hall does not match requested race".into());
    }
    let count = |world: &mothman::world::World| {
        world
            .allies
            .values()
            .filter(|u| u.kind == worker && u.progress >= 1.0 && u.health > 0.0)
            .count() as u32
    };
    let sites = scenario.layout(&map, &world, &data, race, n + skip)?;
    let sites = &sites[skip..];
    let spawns: Vec<_> = sites
        .iter()
        .flat_map(|site| site.spawns.iter().copied())
        .collect();
    let mut fronts = Vec::<Front>::new();
    let mut groups = vec![];
    let mut deployed = false;
    let start = count(&world);
    let mut build = BuildOrder::new(&world, &data, race, start, goal, forecast_supply)?;
    if queen {
        build.enable_queen()?;
        if raid_at.is_some() {
            build.allow_pending_queen()?;
            if pool_first {
                build.pool_before_hatch()?;
            }
        }
    }
    let mut structures = mothman::owm::EnemyStructureHistory::default();
    let mut raid: Option<Raid> = None;
    let mut disruption: Option<MiningDisruption> = None;
    let mut contacts = mothman::owm::OwmContactHistory::default();
    let mut raid_initial = None;
    let mut raid_contact = None;
    let raid_loops = match (raid_spec, goal) {
        (None, _) => 0,
        (Some(_), Goal::SecondArmy) => PRODUCTION_RAID_LOOPS,
        _ => RAID_LOOPS,
    };
    let limit = goal.limit() + raid_loops;
    let mut completed = None;
    let mut moves = 0;
    let mut charged = 0;
    let mut production_orders = 0;
    let start_tick = world.tick;
    let initial_score = world.score.clone();
    let mut charged_effective = 0;
    let mut history = mothman::owm::EnemyWorkerHistory::default();
    let mut support = mothman::defense::MineralSupport::with_contact_assist(contact_assist);
    let mut pressure = mothman::engagement::Pressure::default();
    let mut exited = std::collections::HashSet::<u64>::new();
    while world.tick - start_tick <= limit {
        if !world.action_errors.is_empty() {
            return Err(format!("deferred SC2 error {:?}", world.action_errors).into());
        }
        if let Some(trace) = decisions.as_mut() {
            trace.push(Decision::observe(&world));
        }
        if deployed && fronts.is_empty() {
            fronts = sites
                .iter()
                .map(|site| Front::identify(&world, &data, site))
                .collect::<Result<Vec<_>, _>>()?;
            groups = fronts
                .iter()
                .enumerate()
                .map(|(id, f)| {
                    let mut group = f.group(id);
                    if active.is_some_and(|s| s != id + 1) {
                        group.tags.clear();
                    }
                    group
                })
                .collect();
        }
        for f in &mut fronts {
            f.observe(&world);
        }
        let enemy_workers = history.observe(&world, &data);
        let enemy_structures = structures.observe(&world, &data);
        contacts.observe(&world, &data);
        let frame = build.observe(&world, &data, worker)?;
        // Holding the checkpoint keeps the second production cycle and the
        // first frame of enemy exposure on exactly the same clock in both arms.
        let ready = build.finished(count(&world));
        if raid_at == Some(world.tick) && !ready {
            return Err(format!(
                "opening prerequisites missing at scheduled raid loop {}",
                world.tick
            )
            .into());
        }
        if ready && raid_at.is_none_or(|tick| world.tick >= tick) {
            if goal == Goal::SecondArmy && build.checkpoint.is_none() {
                build.begin_next(&frame, &world, worker)?;
                if raid_spec.is_some() {
                    completed = Some(world.tick);
                }
            } else {
                completed.get_or_insert(world.tick);
            }
        }
        if let Some(attack) = &mut raid {
            attack.observe(&world);
            if let Some(checkpoint) = &mut build.checkpoint {
                checkpoint.worker_losses = attack.worker_losses();
            }
            if raid_contact.is_none() {
                if !attack.all_seen() {
                    return Err("incomplete initial raid contact".into());
                }
                if approach
                    && !attack
                        .minimum_worker_clearance
                        .is_some_and(|gap| gap.is_finite() && gap > 0.)
                {
                    return Err("raid approach overlaps a worker".into());
                }
                raid_contact = Some(raid::snapshot(&world));
            }
            disruption
                .as_mut()
                .ok_or("missing mining observations")?
                .observe(&world);
        } else if let Some((kind, number)) = raid_spec
            && completed.is_some()
        {
            if !data
                .units
                .get(&kind)
                .is_some_and(|u| !u.structure && u.ground_range > 0.)
            {
                return Err("raid requires a unit with a ground weapon".into());
            }
            let combat = build.army.as_ref().ok_or("raid requires first army")?.kind;
            let (mut attack, mut spawn) = Raid::start(
                &world,
                worker,
                combat,
                build.queen.as_ref().map(|q| q.kind),
                kind,
                number,
            )?;
            if approach {
                attack.approach(&mut spawn, &world, &map)?;
            }
            raid_initial = Some(raid::snapshot(&world));
            disruption = Some(MiningDisruption::start(&world, worker));
            game.spawn(&[spawn])?;
            raid = Some(attack);
        }
        let done = raid.as_ref().map_or(world.tick >= horizon, |a| {
            world.tick - a.started_tick >= raid_loops
        });
        if completed.is_some() && done && moves > 0 {
            if fronts.len() != n
                || fronts.iter().any(|f| f.camera_visits == 0)
                || (raid.is_none() && !build.finished(count(&world)))
                || production_orders != build.production_orders()
                || charged != charged_effective
                || charged
                    != build.mining.accepted.len() as u32
                        + fronts.iter().map(|f| f.commands).sum::<u32>()
                        + raid.as_ref().map_or(0, |a| a.commands + a.support_commands)
            {
                return Err(format!(
                    "incomplete front or inconsistent budget {}",
                    serde_json::to_string(&fronts)?
                )
                .into());
            }
            let scouting =
                mothman::owm::OwmScouting::from_histories(enemy_workers, &structures, &[]);
            let mut report = json!({
                "status":"verified","race":format!("{race:?}"),"requested":requested,
                "fixture":scenario.formation,"policy":policy,"gap":gap,"forces":forces,
                "end_tick":world.tick,"initial_score":initial_score,"score":world.score,
                "owm_visible_army":contacts.current(),"owm_retained_weighted":contacts.retained_weighted(),"owm_last_contact":contacts.last_contact_tick(),
                "owm_contact_age_seconds":contacts.staleness_seconds(),
                "enemy_workers":enemy_workers,"enemy_structures":enemy_structures,"owm_scouting":scouting,
                "first_production":build.first,"spawning_pool":build.pool,"first_army":build.army,
                "consumed_workers":build.consumed(),"mining":(build.supply.is_some() || build.checkpoint.is_some()).then_some(&build.mining),
                "recover_workers":recover_workers,"first_supply":build.supply,"food_cap":world.food_cap,
                "worker_orders":build.workers_accepted,"production_orders":production_orders,
                "charged_effective":charged_effective,
                "fronts":fronts,"active_site":active,"seed":seed,"caps":[apm,epm,burst],
                "started":start,"workers":count(&world),"minerals":world.minerals,
                "issued":build.issued,"completed":completed,"camera_moves":moves,"charged_events":charged
            });
            if let Some(trace) = decisions.as_ref() {
                report["decisions"] = json!(trace);
            }
            if pool_first {
                if build.first.as_ref().is_none_or(|b| b.completed.is_none()) {
                    return Err("paid Hatchery did not finish by the end of the raid".into());
                }
                report["pool_first"] = json!(true);
            }
            if let Some(tick) = raid_at {
                report["raid_at"] = json!(tick);
            }
            if let Some(ref guard) = build.queen {
                if guard.completed.is_none() {
                    return Err("Queen purchase never completed during raid".into());
                }
                report["queen"] = json!(guard);
            }
            if contact_assist {
                report["contact_assist"] = json!(true);
            }
            if let Some(shadow) = shadow {
                shadow.report(&mut report);
                if respond_to_deficit {
                    report["deficit_reinforcements"] = json!(build.reinforcements);
                }
            }
            if forecast_supply {
                report["forecast_supply"] = json!(true);
            }
            if let Some(checkpoint) = &build.checkpoint {
                if let Some(attack) = raid.as_ref() {
                    let army = build.army.as_ref().ok_or("missing reinforcement order")?;
                    let tags = attack.new_workers();
                    let orders = build.workers_accepted - checkpoint.orders;
                    if tags.len() > orders as usize {
                        return Err("worker completion without an accepted order".into());
                    }
                    report["raid_production"] = json!({
                        "target_workers":checkpoint.workers+1,
                        "target_guards":army.count,
                        "worker_orders":orders,
                        "worker_receipts":checkpoint.worker_receipts,
                        "worker_tags":tags,
                        "worker_deaths":checkpoint.worker_losses,
                        "army":army,"supply":build.supply,
                    });
                } else {
                    let fresh = checkpoint.new_worker(&world, worker)?;
                    report["second_cycle"] = json!({
                        "started":checkpoint.tick,"workers_before":checkpoint.workers,
                        "orders_before":checkpoint.orders,"food_used_before":checkpoint.food_used,
                        "food_cap_before":checkpoint.food_cap,"demand_halves":checkpoint.demand_halves,
                        "worker_tag":fresh, "worker_accepted":checkpoint.worker_accepted,
                        "supply":build.supply,"army":build.army
                    });
                }
                report["first_supply"] = json!(checkpoint.supply);
                report["first_army"] = json!(checkpoint.army);
            }
            if let Some(raid) = raid {
                report["approach"] = json!(approach);
                report["raid_spec"] = json!(raid_spec);
                report["raid_initial"] = json!(raid_initial);
                report["raid_contact"] = json!(raid_contact);
                report["raid"] = json!(raid);
                report["mining_disruption"] = json!(disruption);
            }
            return Ok(report);
        }
        // Snapshot the untouched frame ledger. Shadow reservations never
        // enter the scheduler and cannot claim a production slot.
        let mut probe = if let Some(shadow) = shadow.as_ref()
            && build.checkpoint.is_some()
        {
            let scouting =
                mothman::owm::OwmScouting::from_histories(enemy_workers, &structures, &[]);
            let context = shadow::Context {
                race,
                worker,
                world: &world,
                data: &data,
                frame: &frame,
                build: &build,
                contacts: &contacts,
                scouting,
            };
            Some(shadow.evaluate(&context)?)
        } else {
            None
        };
        if respond_to_deficit
            && let Some(candidate) = &mut probe
            && candidate.guard
        {
            // Preview never spends. A real purchase must pass the usual
            // build order, shared ledger, scheduler and receipt checks.
            candidate.row["requested_guard"] = json!(build.reinforce(&frame)?);
        }
        let mut ledger = frame.ledger(&world);
        let reservation = build.reserve(&frame, game, &world, &data, &mut ledger)?;
        let (slots, mut external) = production::proposals(reservation.as_ref())?;
        let mut planned = groups.clone();
        if let Some(attack) = &raid
            && matches!(policy, "defend" | "assist" | "assist-skirmish")
        {
            let guards = attack.guards(&world);
            if matches!(policy, "assist" | "assist-skirmish") {
                for order in support.plan(&world, &data, &guards, &pressure) {
                    external.push(Candidate {
                        source: 3,
                        intent: order.intent,
                        ability: order.order.ability,
                        tags: order.tags,
                        target: mothman::actions::Target::Unit(order.order.target),
                        value: 1,
                        events: NonZeroU32::MIN,
                    });
                }
            }
            planned.push(mothman::runtime::Group {
                id: 2,
                value: 1,
                tags: guards,
            });
        }
        if recover_workers {
            build.mining.propose(&world, race, &slots, &mut external);
        }
        let mut exit_tags = std::collections::HashSet::new();
        for (group, front) in planned.iter_mut().zip(&fronts) {
            group.tags.retain(|tag| !exited.contains(tag));
            if group.tags.is_empty() {
                continue;
            }
            if policy == "passive" {
                group.tags.clear();
                continue;
            }
            if (policy == "withdraw"
                || (matches!(policy, "assess-raid" | "break-off" | "stop-on-loss")
                    && front.should_leave_raid(&world, &data, policy == "assess-raid"))
                || (policy == "assess" && front.exchange.is_some_and(|e| e.prefer_exit(true)))
                || (policy == "volley-exit" && front.fired()))
                && let Some(mut order) = withdraw::exit_order(group, &world, &data, &map)
            {
                // Match the eligible retreat, including route availability, but
                // release to SC2 auto-acquisition without moving away.
                if policy == "stop-on-loss" {
                    order.ability = 3665;
                    order.target = mothman::actions::Target::None;
                }
                group.tags.retain(|tag| !order.tags.contains(tag));
                exit_tags.extend(order.tags.iter().copied());
                external.push(order);
            }
        }
        let directives: Vec<_> = planned
            .iter()
            .filter(|g| {
                matches!(
                    policy,
                    "skip-duplicates"
                        | "split-fire"
                        | "ranged-volley"
                        | "focus-fire"
                        | "bonus-fire"
                        | "idle-attack-move"
                        | "covered-withdrawal"
                        | "exposed-volley"
                        | "exposed-withdrawal"
                        | "steady-fire"
                        | "coordinated-fire"
                        | "intercept"
                ) || pressure.affects(&g.tags)
            })
            .filter_map(|group| match policy {
                "intercept" => Some((group.id, Directive::Intercept)),
                "coordinated-fire" => Some((group.id, Directive::CoordinatedFire)),
                "bonus-fire" => Some((group.id, Directive::BonusFire)),
                "idle-attack-move" => Some((group.id, Directive::IdleAttackMove)),
                "covered-withdrawal" => Some((group.id, Directive::CoveredWithdrawal)),
                "exposed-volley" | "exposed-withdrawal" => Some((
                    group.id,
                    Directive::ExposedVolley {
                        withdraw: policy == "exposed-withdrawal",
                    },
                )),
                "steady-fire" => Some((group.id, Directive::SteadyFire)),
                "focus-fire" => Some((group.id, Directive::FocusFire)),
                "skip-duplicates" => Some((group.id, Directive::SkipDuplicates)),
                "split-fire" => Some((group.id, Directive::SplitFire)),
                "ranged-volley" => Some((group.id, Directive::RangedVolley)),
                "skirmish" | "assist-skirmish" => Some((group.id, Directive::Yield)),
                "reinforce" => Some((group.id, Directive::Reinforce)),
                _ => None,
            })
            .collect();
        let (batch, traces) = runtime.step_traced_with_directives(
            FrameInput {
                world: &world,
                data: &data,
                map: &map,
                groups: &planned,
                external: &external,
                camera: camera.step(&world),
                request_id: game.next_id()?,
            },
            &directives,
        )?;
        let admitted = production::receipts(&batch, &slots)?;
        if !batch.actions().is_empty() {
            let ack = runtime.acknowledge(&game.send(batch.actions())?)?;
            for (action, receipt) in batch.actions().iter().zip(&ack.results) {
                if let Action::UnitCommand {
                    tags,
                    queue: false,
                    ability: 16 | 3665,
                    ..
                } = action
                {
                    for tag in tags {
                        if mothman::engagement::released(
                            exited.contains(tag),
                            exit_tags.contains(tag),
                            true,
                            receipt.accepted(),
                        ) {
                            exited.insert(*tag);
                        }
                    }
                }
            }
            if let Some((action, result)) = batch
                .actions()
                .iter()
                .zip(&ack.results)
                .find(|(_, r)| !r.accepted())
            {
                let target = match action {
                    Action::UnitCommand {
                        target: mothman::actions::Target::Unit(tag),
                        ..
                    } => world.enemies.get(tag),
                    _ => None,
                };
                let actors: Vec<_> = match action {
                    Action::UnitCommand { tags, .. } => tags
                        .iter()
                        .map(|tag| (*tag, world.allies.get(tag)))
                        .collect(),
                    _ => vec![],
                };
                return Err(format!(
                    "{policy} rejected at loop {} {result:?} {action:?} supply {}/{} army {:?} workers {} visibility {:?} target {target:?} actors {actors:?} deaths {:?}",
                    world.tick, world.food_used, world.food_cap,
                    frame.army.as_ref().map(|a| a.completed_units()),
                    frame.workers.workers_including_orders(),
                    target.and_then(|u| world.visibility(u.x, u.y)),
                    world.dead_units
                ).into());
            }
            if let Some(attack) = &mut raid {
                attack.record(world.tick, &batch);
                for (action, origin) in batch.actions().iter().zip(batch.origins()) {
                    if origin.is_some_and(|o| o.source == 3)
                        && let Action::UnitCommand {
                            ability,
                            tags,
                            target: mothman::actions::Target::Unit(target),
                            ..
                        } = action
                    {
                        for &tag in tags {
                            support.accepted(&world, *ability, tag, *target);
                        }
                    }
                }
            }
            build.mining.record(world.tick, &batch);
            moves += batch
                .origins()
                .iter()
                .filter(|origin| origin.is_none())
                .count();
            production_orders += admitted.len() as u32;
            charged_effective += batch.spent.effective_events;
            charged += batch.spent.events;
        }
        if let (Some(shadow), Some(probe)) = (&mut shadow, probe) {
            shadow.record(probe.row, reservation.as_ref(), &admitted);
        }
        if let Some(reservation) = reservation {
            build.settle(reservation, &admitted, world.tick)?;
        }
        let mut sample = decisions.as_mut().and_then(|trace| trace.last_mut());
        if let Some(step) = sample.as_mut() {
            step.actions = batch
                .actions()
                .iter()
                .zip(batch.origins())
                .map(|(action, origin)| (origin.map(|o| o.source), format!("{action:?}")))
                .collect();
        }
        for (front, group) in fronts.iter_mut().zip(&groups) {
            front.record(world.tick, group, &batch, &traces);
        }
        // Debug spawns consume supply, so start worker production first.
        let mut adjusted = vec![];
        if n > 0 && !deployed && build.issued.is_some() {
            game.spawn(&spawns)?;
            if let Some(step) = sample.as_mut() {
                step.setup.push(format!("spawn {spawns:?}"));
            }
            deployed = true;
            if let Some(vitals) = scenario.formation.as_ref().and_then(|f| f.structure_vitals) {
                // Give SC2 time to expose the spawn and then its edits. Keep the
                // same four-loop interval before the first tactical decision.
                game.advance(2)?;
                let spawned = game.observe()?;
                if spawned.tick != world.tick + 2 || !spawned.action_errors.is_empty() {
                    return Err("unexpected clock or failed action during drill setup".into());
                }
                for site in sites {
                    let front = Front::identify(&spawned, &data, site)?;
                    let tag = front.structure_tag(&spawned, &data, vitals)?;
                    adjusted.push((tag, vitals[0] as f32, vitals[1] as f32));
                }
                game.set_vitals(&adjusted)?;
                if let Some(step) = sample.as_mut() {
                    step.setup.push(format!(
                        "{} vitals {adjusted:?}",
                        mothman::local::observation::digest(&spawned)
                    ));
                }
            }
        }
        game.advance(if adjusted.is_empty() { 4 } else { 2 })?;
        let next = game.observe()?;
        for (tag, hp, shield) in adjusted {
            let observed = next.enemies.get(&tag).map(|u| (u.health, u.shield));
            // A Protoss shield can already have regenerated a fraction of
            // one point between the debug write and observation. Record
            // the actual value and reject a change of a whole hit point.
            if !observed.is_some_and(|(life, sh)| life == hp && sh >= shield && sh - shield < 1.) {
                return Err(format!(
                    "expected structure {tag} vitals ({hp},{shield}), observed {observed:?}"
                )
                .into());
            }
        }
        if next.tick != world.tick + 4 {
            return Err("SC2 clock changed unexpectedly".into());
        }
        if matches!(
            policy,
            "skirmish" | "reinforce" | "assist" | "assist-skirmish"
        ) {
            pressure = mothman::engagement::Pressure::between(&world, &next);
        }
        world = next;
    }
    Err(format!(
        "opening incomplete after {} loops, {moves} camera moves, {charged} charged events, {} workers admitted, {} complete, {:?}, {:?}, {:?}, {:?}",
        world.tick,build.workers_accepted,count(&world),build.supply,build.first,build.pool,build.army)
    .into())
}
