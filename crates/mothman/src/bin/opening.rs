//! Native local SC2 opening and combat drills.
#[path = "opening/building.rs"]
mod building;
#[path = "opening/mining.rs"]
mod mining;
#[path = "opening/production.rs"]
mod production;
use production::{FirstSupply, PurchasePlan};
#[path = "opening/formation.rs"]
mod formation;
#[path = "opening/fronts.rs"]
mod fronts;
use formation::{Formation, Scenario};
#[path = "opening/withdraw.rs"]
mod withdraw;
use fronts::Front;
use mothman::{
    actions::Action,
    arbitration::Intent,
    camera::CameraTour,
    defense::Directive,
    economy::*,
    runtime::{FrameInput, Runtime},
    scheduler::{Candidate, Caps},
    transport::game::LocalGame,
};
use serde_json::json;
use std::{env, error::Error, num::NonZeroU32};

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
        return Err("usage: opening PORT MAP RACE SEED APM EPM BURST_APM [--first-supply [--first-production] [--recover-workers] | --fronts N] [--site I | --active-site I] [--policy MODE] [--gap TILES] [--forces OURS THEIRS] [--formation JSON | --study JSON [--alternative MODE]] [--observe-until LOOP]".into());
    };
    let (mut n, mut site, mut active, mut policy, mut gap, mut forces, mut horizon) =
        (0usize, None, None, "defend", 4u32, [2u32, 3], 0u32);
    let mut first_supply = false;
    let mut first_production = false;
    let mut recover_workers = false;
    let mut formation = None;
    let mut study = None;
    let mut alternative = None;
    let mut options = options.iter().map(String::as_str);
    while let Some(flag) = options.next() {
        if flag == "--recover-workers" {
            recover_workers = true;
            continue;
        }
        if flag == "--first-production" {
            first_production = true;
            first_supply = true;
            continue;
        }
        if flag == "--first-supply" {
            first_supply = true;
            continue;
        }
        let arg = options.next().ok_or("missing option argument")?;
        match flag {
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
            | "withdraw"
            | "volley-exit"
            | "passive"
            | "assess"
            | "skirmish"
            | "reinforce"
            | "split-fire"
            | "focus-fire"
    ) || !(3..=7).contains(&gap)
        || !forces.iter().all(|n| (1..=5).contains(n))
        || alternative.is_some_and(|mode| {
            study.is_none()
                || !matches!(
                    mode,
                    "assess" | "skirmish" | "reinforce" | "passive" | "split-fire" | "focus-fire"
                )
        })
        || (recover_workers && !first_supply)
        || horizon
            > if first_production {
                4000
            } else if first_supply {
                1800
            } else {
                560
            }
        || !horizon.is_multiple_of(4)
        || n > 5
        || (first_supply && n != 0)
        || (n == 0 && (policy != "defend" || gap != 4 || forces != [2, 3]))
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
        first_supply,
        first_production,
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
    first_supply: bool,
    first_production: bool,
    recover_workers: bool,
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
        first_supply,
        first_production,
        recover_workers,
    } = *spec;
    let (gap, forces) = (scenario.gap, scenario.forces);
    let mut runtime = Runtime::new(Caps {
        apm: apm.parse()?,
        epm: epm.parse()?,
        burst_apm: burst.parse()?,
    })?;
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
    let sites = scenario.layout(&map, &world, race, n + skip)?;
    let sites = &sites[skip..];
    let spawns: Vec<_> = sites
        .iter()
        .flat_map(|site| site.spawns.iter().copied())
        .collect();
    let mut fronts = Vec::<Front>::new();
    let mut groups = vec![];
    let mut deployed = false;
    let start = count(&world);
    let mut supply = if first_supply {
        let provider =
            SupplyProduction::observe(&world, &data, race).ok_or("missing supply data")?;
        Some(FirstSupply::new(race, world.food_cap, &provider))
    } else {
        None
    };
    let target = supply.as_ref().map_or(start + 1, |s| {
        s.start_cap + if first_production { s.capacity } else { 1 }
    });
    let mut construction = building::FirstBuilding::default();
    let mut structures = mothman::owm::EnemyStructureHistory::default();
    let limit = if first_production {
        4000
    } else if first_supply {
        1800
    } else {
        560
    };
    let mut workers_accepted = 0u32;
    let mut issued = None;
    let mut completed = None;
    let mut moves = 0;
    let mut charged = 0;
    let start_tick = world.tick;
    let initial_score = world.score.clone();
    let mut charged_effective = 0;
    let mut mining = mining::Mining::default();
    let mut history = mothman::owm::EnemyWorkerHistory::default();
    let mut pressure = mothman::engagement::Pressure::default();
    let mut exited = std::collections::HashSet::<u64>::new();
    while world.tick - start_tick <= limit {
        if !world.action_errors.is_empty() {
            return Err(format!("deferred SC2 error {:?}", world.action_errors).into());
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
        let building = if first_production {
            let frame = ProductionBuilding::observe(&world, &data, OpeningBuilding::first(race))
                .ok_or("missing production data")?;
            construction.observe(&world, &frame)?;
            Some(frame)
        } else {
            None
        };
        let consumed = u32::from(construction.started.is_some() && race == WorkerRace::Zerg);
        let ordered_workers = start + workers_accepted - consumed;
        let provider = if let Some(state) = supply.as_mut() {
            let current =
                SupplyProduction::observe(&world, &data, race).ok_or("missing supply data")?;
            state.observe(&world, current.ability());
            mining.holds_builder = state.builder_busy(race);
            if construction.accepted.is_some() {
                mining.holds_builder = match race {
                    WorkerRace::Terran => construction.completed.is_none(),
                    WorkerRace::Protoss | WorkerRace::Zerg => construction.started.is_none(),
                };
            }
            mining.observe(&world, worker);
            Some(current)
        } else {
            None
        };
        if count(&world) == target
            && (!first_production || construction.completed.is_some())
            && issued.is_some()
            && supply.as_ref().is_none_or(FirstSupply::finished)
        {
            completed.get_or_insert(world.tick);
        }
        if completed.is_some() && world.tick >= horizon && moves > 0 {
            if fronts.len() != n
                || fronts.iter().any(|f| f.camera_visits == 0)
                || ordered_workers != target
                || charged
                    != workers_accepted
                        + u32::from(first_supply)
                        + u32::from(first_production)
                        + mining.accepted.len() as u32
                        + fronts.iter().map(|f| f.commands).sum::<u32>()
            {
                return Err(format!(
                    "incomplete front or inconsistent budget {}",
                    serde_json::to_string(&fronts)?
                )
                .into());
            }
            return Ok(
                json!({"status":"verified","race":format!("{race:?}"),"requested":requested,
                "fixture":scenario.formation,"policy":policy,"gap":gap,"forces":forces,"end_tick":world.tick,"initial_score":initial_score,"score":world.score,
                "enemy_workers":enemy_workers,"enemy_structures":enemy_structures,
                "first_production": first_production.then_some(&construction), "consumed_workers":consumed,"mining":first_supply.then_some(&mining),"recover_workers":recover_workers,"first_supply":supply,"food_cap":world.food_cap,"worker_orders":workers_accepted, "charged_effective":charged_effective,"fronts":fronts,"active_site":active,"seed":seed,"caps":[apm,epm,burst],"started":start,"workers":count(&world),"minerals":world.minerals,
                "issued":issued,"completed":completed,"camera_moves":moves,"charged_events":charged}),
            );
        }
        let production =
            WorkerProduction::observe(&world, &data, race, WorkerObservation::default(), |_| 0)
                .ok_or("missing worker creation data")?;
        let mut ledger = ResourceLedger::new(
            Resources {
                minerals: world.minerals,
                gas: world.vespene,
                supply_halves: world.food_cap.saturating_sub(world.food_used) * 2,
            },
            production
                .open_slots()
                .chain(provider.iter().flat_map(SupplyProduction::open_slots))
                .chain(building.iter().flat_map(ProductionBuilding::open_slots)),
            production.occupied_producers(),
            [],
        );
        // While the first provider is due, save for it. Only an accepted
        // order releases that hold. Pending capacity never funds a worker.
        let due = supply.as_ref().is_some_and(|state| state.due(&world));
        let building_due = building
            .as_ref()
            .filter(|b| construction.accepted.is_none() && world.food_used >= b.trigger_supply());
        let reservation = if due {
            let provider = provider.as_ref().ok_or("missing provider")?;
            let cost = provider.price();
            if world.minerals < cost.minerals
                || world.vespene < cost.gas
                || provider.observed_pending()
            {
                None
            } else {
                supply
                    .as_mut()
                    .ok_or("missing opening state")?
                    .target(game, &world, race, provider)?
                    .and_then(|target| provider.reserve(&mut ledger, target))
                    .map(PurchasePlan::Supply)
            }
        } else if let Some(next) = building_due {
            construction
                .reserve(game, &world, &data, next, &mut ledger)?
                .map(PurchasePlan::Building)
        } else {
            production
                .reserve_workers(
                    &mut ledger,
                    WorkerPlan {
                        target,
                        priority: if production.workers_including_orders() < ordered_workers
                            || ordered_workers >= target
                        {
                            WorkerPriority::Paused
                        } else {
                            WorkerPriority::Normal
                        },
                        home_under_attack: false,
                        below_army_safety_floor: false,
                        keep_available: Resources::default(),
                        preserve_bare_command_centers: false,
                    },
                )
                .map(PurchasePlan::Workers)
        };
        let mut slots = vec![];
        let mut external = vec![];
        if let Some(order) = &reservation {
            for (slot, action) in order.commands() {
                let Action::UnitCommand {
                    ability,
                    tags,
                    target,
                    ..
                } = action
                else {
                    return Err("invalid reservation".into());
                };
                slots.push(slot);
                external.push(Candidate {
                    source: 1,
                    intent: Intent::Routine,
                    ability,
                    tags,
                    target,
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            }
        }
        if recover_workers {
            mining.propose(&world, race, &slots, &mut external);
        }
        let mut planned = groups.clone();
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
                || (policy == "assess" && front.exchange.is_some_and(|e| e.prefer_exit(true)))
                || (policy == "volley-exit" && front.fired()))
                && let Some(order) = withdraw::exit_order(group, &world, &data, &map)
            {
                group.tags.retain(|tag| !order.tags.contains(tag));
                exit_tags.extend(order.tags.iter().copied());
                external.push(order);
            }
        }
        let directives: Vec<_> = planned
            .iter()
            .filter(|g| matches!(policy, "split-fire" | "focus-fire") || pressure.affects(&g.tags))
            .filter_map(|group| match policy {
                "focus-fire" => Some((group.id, Directive::FocusFire)),
                "split-fire" => Some((group.id, Directive::SplitFire)),
                "skirmish" => Some((group.id, Directive::Yield)),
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
                    ability: 16,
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
                return Err(format!("{policy} rejected at loop {} {result:?} {action:?} visibility {:?} target {target:?} deaths {:?}",world.tick,target.and_then(|u|world.visibility(u.x,u.y)),world.dead_units).into());
            }
            mining.record(world.tick, &batch);
            if !admitted.is_empty() {
                if due {
                    if race != WorkerRace::Zerg {
                        mining.builder = Some(admitted[0].producer.0);
                    }
                    supply
                        .as_mut()
                        .ok_or("missing supply admission")?
                        .record(SupplyEvent::AcceptedOrder, world.tick);
                } else if building_due.is_some() {
                    construction.accepted = Some(world.tick);
                    mining.builder = construction.builder;
                    mining.builder_resumed = None;
                    mining.holds_builder = true;
                } else {
                    workers_accepted += admitted.len() as u32;
                    issued.get_or_insert(world.tick);
                }
            }
            moves += batch
                .origins()
                .iter()
                .filter(|origin| origin.is_none())
                .count();
            charged_effective += batch.spent.effective_events;
            charged += batch.spent.events;
        }
        if let Some(reservation) = reservation {
            reservation.settle(&admitted)?;
        }
        for (front, group) in fronts.iter_mut().zip(&groups) {
            front.record(world.tick, group, &batch, &traces);
        }
        // Debug spawns consume supply, so start worker production first.
        if n > 0 && !deployed && issued.is_some() {
            game.spawn(&spawns)?;
            deployed = true;
        }
        game.advance(4)?;
        let next = game.observe()?;
        if next.tick != world.tick + 4 {
            return Err("SC2 clock changed unexpectedly".into());
        }
        if matches!(policy, "skirmish" | "reinforce") {
            pressure = mothman::engagement::Pressure::between(&world, &next);
        }
        world = next;
    }
    Err(format!(
        "opening incomplete from {issued:?}, {moves} camera moves, {charged} charged events, {workers_accepted} workers admitted, {} complete, {supply:?}, {construction:?}",count(&world)
    )
    .into())
}
