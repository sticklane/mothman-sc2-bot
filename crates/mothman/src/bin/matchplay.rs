//! Native player-vision match against a built-in SC2 opponent.
//! No scenario setup, unit creation or restart commands.
#[path = "matchplay/inject.rs"]
mod inject;
#[path = "matchplay/macro_plan.rs"]
mod macro_plan;
#[path = "matchplay/natural.rs"]
mod natural;
#[path = "matchplay/operations.rs"]
mod operations;
#[path = "matchplay/study.rs"]
mod study;

use mothman::{
    actions::Action,
    camera::CameraTour,
    economy::WorkerRace,
    local::{
        mining::Mining,
        production::{self, Admission},
    },
    runtime::{FrameInput, Runtime},
    scheduler::Caps,
    transport::game::{LocalGame, MatchObservation},
    world::World,
};
use serde::Serialize;
use serde_json::json;
use std::{collections::BTreeMap, env, error::Error, fs::File, io::Write};

#[derive(Default, Serialize)]
struct Stats {
    first_contact: Option<u32>,
    first_army: Option<u32>,
    peak_army: usize,
    workers_ordered: u32,
    providers_ordered: u32,
    buildings_ordered: u32,
    expansion_order: Option<u32>,
    expansion_orders: u32,
    expansion_complete: Option<u32>,
    gas_orders: u32,
    last_gas_order: Option<u32>,
    first_gas_income: Option<u32>,
    peak_gas_workers: u32,
    first_advanced: Option<u32>,
    peak_advanced: usize,
    army_by_kind: BTreeMap<u32, u32>,
    army_orders: u32,
    queens_ordered: u32,
    inject_orders: u32,
    inject_buffs: u32,
    first_army_order: Option<u32>,
    last_army_order: Option<u32>,
    last_worker_order: Option<u32>,
    last_supply_order: Option<u32>,
    combat_actions: u32,
    camera_moves: u32,
    charged_events: u32,
    rejected: BTreeMap<String, u32>,
    delayed_errors: BTreeMap<String, u32>,
}

impl Stats {
    fn record(&mut self, tick: u32, receipt: Admission) {
        match receipt {
            Admission::Army { kind: 126, .. } => self.queens_ordered += 1,
            Admission::Gas { .. } => {
                self.gas_orders += 1;
                self.last_gas_order = Some(tick);
            }
            Admission::Army { kind, .. } => {
                *self.army_by_kind.entry(kind).or_default() += 1;
                self.army_orders += 1;
                self.first_army_order.get_or_insert(tick);
                self.last_army_order = Some(tick);
            }
            Admission::Workers(n) => {
                self.workers_ordered += n;
                self.last_worker_order = Some(tick);
            }
            Admission::Supply(_) => {
                self.providers_ordered += 1;
                self.last_supply_order = Some(tick);
            }
            Admission::Building(b) => {
                self.buildings_ordered += 1;
                if b.is_expansion() {
                    self.expansion_orders += 1;
                    self.expansion_order = Some(tick);
                }
            }
        }
    }
}

fn starting_race(world: &World) -> Result<WorkerRace, &'static str> {
    world
        .allies
        .values()
        .find_map(|u| match u.kind {
            18 => Some(WorkerRace::Terran),
            59 => Some(WorkerRace::Protoss),
            86 => Some(WorkerRace::Zerg),
            _ => None,
        })
        .ok_or("no starting hall")
}

fn main() -> Result<(), Box<dyn Error>> {
    let mut args: Vec<_> = env::args().skip(1).collect();
    let counterattack = args.last().is_some_and(|s| s == "--counterattack");
    let detachment = args.last().is_some_and(|s| s == "--detachment");
    if counterattack || detachment {
        args.pop();
    }
    let directive = if counterattack {
        Some(mothman::defense::Directive::Assault)
    } else if detachment {
        Some(mothman::defense::Directive::Detachment)
    } else {
        None
    };
    let study_start = if args.len() >= 2 && args[args.len() - 2] == "--study-from" {
        let tick = args.pop().expect("study tick present").parse::<u32>()?;
        args.pop();
        Some(tick)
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
    let cohesion = flag("--cohesion");
    let neural = flag("--models");
    let expand = flag("--expand");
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
            "usage: matchplay PORT MAP RACE SEED APM EPM BURST_APM OPPONENT DIFFICULTY LOOP_LIMIT [--gas] [--expand [--models]] [--cohesion] [--study-from TICK] [--counterattack | --detachment]"
                .into(),
        );
    };
    let seed = seed.parse::<u32>()?;
    let limit = limit.parse::<u32>()?;
    if limit == 0 || !limit.is_multiple_of(4) || seed == 0 {
        return Err("invalid seed or loop limit".into());
    }
    let mut study = study_start
        .map(|start| study::Study::new(start, limit))
        .transpose()?;
    let caps = Caps {
        apm: apm.parse()?,
        epm: epm.parse()?,
        burst_apm: burst.parse()?,
    };
    let mut runtime = Runtime::new(caps)?;
    let mut game = LocalGame::start_with_opponent(
        port.parse()?,
        map_path,
        requested,
        seed,
        opponent.parse()?,
        difficulty.parse()?,
    )?;
    let (map, data) = game.load()?;
    let mut operations = operations::Operations::with_cohesion(cohesion);
    let mut planner = natural::Planner::new(neural)?;
    let mut starting_base = None;
    let mut expansion_base = None;
    let mut camera = CameraTour::default();
    let mut mining = Mining::default();
    let mut stats = Stats::default();
    let mut expected = 0u32;
    let mut race = None;
    let mut checkpoints = vec![];
    let mut final_score = None;
    let mut last_buffs = std::collections::HashSet::new();
    let (result, end_tick, results) = loop {
        let world = match game.observe_match()? {
            MatchObservation::Playing(w) => w,
            MatchObservation::Ended(end) => {
                let result = end
                    .own_result()
                    .ok_or("terminal observation lacks own SC2 result")?;
                let tick = end
                    .final_tick
                    .ok_or("terminal observation lacks game loop")?;
                if tick > expected || tick < expected.saturating_sub(4) {
                    return Err("unexpected terminal clock".into());
                }
                if let Some(last) = end.final_world {
                    if let Some(study) = &mut study {
                        study.observe(&last);
                    }
                    final_score = last.score;
                }
                break (format!("{result:?}"), tick, end.results);
            }
        };
        if expected != world.tick {
            return Err("unexpected SC2 clock".into());
        }
        if let Some(study) = &mut study {
            study.observe(&world);
        }
        if race.is_none() {
            race = Some(starting_race(&world)?);
        }
        let race = race.ok_or("missing initial race")?;
        if requested != "Random" && format!("{race:?}") != *requested {
            return Err("unexpected starting race".into());
        }
        if !world.enemies.is_empty() {
            stats.first_contact.get_or_insert(world.tick);
        }
        for err in &world.action_errors {
            *stats
                .delayed_errors
                .entry(format!("{:?}/{:?}", err.ability, err.result))
                .or_default() += 1;
        }
        final_score = world.score.clone();
        if use_gas {
            mining.observe_gas(&world, race);
        }
        let occupancy = mining.gas_occupancy(&world);
        let frame =
            macro_plan::Frame::observe(&world, &data, race, use_gas, expand, occupancy.hidden)?;
        let mut army = frame.combat.completed_tags().to_vec();
        if let Some(advanced) = &frame.advanced {
            let tags = advanced.completed_tags();
            if !tags.is_empty() {
                stats.first_advanced.get_or_insert(world.tick);
            }
            stats.peak_advanced = stats.peak_advanced.max(tags.len());
            army.extend_from_slice(tags);
            stats.peak_gas_workers = stats.peak_gas_workers.max(occupancy.assigned);
            if world.vespene > 0 {
                stats.first_gas_income.get_or_insert(world.tick);
            }
        }
        let queens = frame.queen.as_ref().map_or(&[][..], |q| q.completed_tags());
        let buffs = world
            .allies
            .values()
            .filter(|u| matches!(u.kind, 86 | 100 | 101) && u.buffs.contains(&11))
            .map(|u| u.tag)
            .collect::<std::collections::HashSet<_>>();
        stats.inject_buffs += buffs.difference(&last_buffs).count() as u32;
        last_buffs = buffs;
        if !army.is_empty() {
            stats.first_army.get_or_insert(world.tick);
        }
        stats.peak_army = stats.peak_army.max(army.len());
        if expand {
            let mut halls = world.allies.values().filter(|u| {
                matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
                    && u.health > 0.
                    && u.progress >= 1.
                    && !u.flying
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
            });
            if world.tick == 0 {
                starting_base = halls.next().map(|u| u.tag);
            }
            if let Some(hall) = halls.find(|u| Some(u.tag) != starting_base) {
                expansion_base.get_or_insert(hall.tag);
                stats.expansion_complete.get_or_insert(world.tick);
            }
        }
        if world.tick % 448 == 0 || world.tick == limit {
            checkpoints.push(json!({
                "bases":expand.then(||mining.base_occupancy(&world,race)),
                "advice":planner.last,
                "tick":world.tick, "used":world.food_used, "cap":world.food_cap,
                "minerals":world.minerals,"gas":world.vespene,"gas_workers":occupancy.assigned,
                "hidden_workers":occupancy.hidden,"advanced":frame.advanced.as_ref().map_or(0,|a|a.completed_units()), "army":army.len(), "enemy":world.enemies.len(),
                "orders":stats.army_orders,"queens":queens.len(),
                "workers":world.allies.values().filter(|u|matches!(u.kind,45|84|104) && u.progress>=1.0 && u.health>0.).count(),
                "halls":world.allies.values().filter(|u|matches!(u.kind,18|59|86) && u.health>0.).count()
            }));
        }
        if world.tick == limit {
            break ("Limit".to_owned(), world.tick, vec![]);
        }
        let mut ledger = frame.ledger(&world);
        let build_natural = expand
            && stats.expansion_complete.is_none()
            && planner.observe(&world, &data, &frame, ledger.available(), occupancy.hidden)?;
        let plan = frame.reserve(
            &mut game,
            &world,
            &data,
            &mut ledger,
            stats.last_gas_order,
            build_natural,
        )?;
        let (slots, mut external) = production::proposals(plan.as_ref())?;
        if expand {
            mining.propose_expansion(&world, race, &slots, &mut external);
        }
        if use_gas {
            mining.propose_with_gas(&world, race, &slots, &mut external);
        } else {
            mining.propose(&world, race, &slots, &mut external);
        }
        let mut groups = operations.plan(&world, &data, &map, &army, &mut external);
        if !queens.is_empty() {
            inject::propose(&world, queens, &mut external);
            groups.push(mothman::runtime::Group {
                id: 3,
                value: 1,
                tags: queens.to_vec(),
            });
        }
        let directives = directive
            .filter(|_| study_start.is_none_or(|start| world.tick >= start))
            .map(|directive| (operations::ARMY, directive));
        let batch = runtime.step_with_directives(
            FrameInput {
                world: &world,
                data: &data,
                map: &map,
                groups: &groups,
                external: &external,
                camera: camera.step(&world),
                request_id: game.next_id()?,
            },
            directives.as_slice(),
        )?;
        let mut admitted = production::receipts(&batch, &slots)?;
        if !batch.actions().is_empty() {
            let ack = runtime.acknowledge(&game.send(batch.actions())?)?;
            if let Some(study) = &mut study {
                study.record(&batch, &ack);
            }
            if use_gas || expand {
                mining.record_accepted(world.tick, &batch, &ack);
            }
            for ((action, origin), result) in batch
                .actions()
                .iter()
                .zip(batch.origins())
                .zip(&ack.results)
            {
                if !result.accepted() {
                    if let Action::UnitCommand { ability, tags, .. } = action {
                        if origin.is_some_and(|o| o.source == 1) {
                            admitted.retain(|s| !tags.contains(&s.producer.0));
                        }
                        *stats
                            .rejected
                            .entry(format!("{ability}/{}", result.0))
                            .or_default() += 1;
                    }
                } else if origin.is_none() {
                    stats.camera_moves += 1
                } else if origin.is_some_and(|o| o.source == 2) {
                    stats.combat_actions += 1
                } else if origin.is_some_and(|o| o.source == 3) {
                    if matches!(action, Action::UnitCommand { ability: 251, .. }) {
                        stats.inject_orders += 1;
                    } else {
                        stats.combat_actions += 1;
                    }
                }
            }
            stats.charged_events += batch.spent.events;
        }
        if let Some(order) = plan
            && let Some(receipt) = order.settle(&admitted)?
        {
            if let Admission::Gas { builder, geyser } = &receipt
                && race != WorkerRace::Zerg
            {
                mining.expect_gas_builder(builder.0, &world.neutral[geyser]);
            }
            if let Admission::Building(b) = &receipt
                && b.is_expansion()
            {
                planner.accepted(admitted[0].producer.0);
            }
            stats.record(world.tick, receipt);
        }
        game.advance(4)?;
        expected += 4;
    };
    let race = race.ok_or("no playable frame")?;
    let player_id = game.player_id();
    if let Some(path) = env::var_os("MOTHMAN_REPLAY") {
        let replay = game.save_replay()?;
        File::create_new(path)?.write_all(&replay)?;
    }
    game.close()?;
    let mut report = json!({
        "requested":requested,"race":format!("{race:?}"),"seed":seed,
        "opponent":opponent,"difficulty":difficulty.parse::<u32>()?,
        "expand":expand,"expansion_base":expansion_base,"neural":neural,"cohesion":cohesion,
        "gas":use_gas,"counterattack":counterattack,"detachment":detachment,
        "caps":[caps.apm,caps.epm,caps.burst_apm],
        "loop_limit":limit,"end_tick":end_tick,"result":result,
        "player_id":player_id,"player_results":results,"stats":stats,
        "checkpoints":checkpoints,"score":final_score,
    });
    if let Some(study) = study {
        report["study"] = json!(study);
    }
    println!("{report}");
    Ok(())
}
