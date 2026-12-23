//! Native local SC2 smoke drill. Train one worker while cycling the camera.
#[path = "opening/fronts.rs"]
mod fronts;
use fronts::Front;
use mothman::{
    actions::Action,
    arbitration::Intent,
    camera::CameraTour,
    economy::*,
    runtime::{FrameInput, Runtime},
    scheduler::{Candidate, Caps},
    transport::game::LocalGame,
};
use serde_json::json;
use std::{env, error::Error, num::NonZeroU32};

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<_> = env::args().skip(1).collect();
    let (args, active) = match args.as_slice() {
        [head @ .., flag, site] if flag == "--active-site" => (head, Some(site.parse::<usize>()?)),
        rest => (rest, None),
    };
    let (args, skip) = match args {
        [head @ .., flag, site] if flag == "--site" => (
            head,
            site.parse::<usize>()?
                .checked_sub(1)
                .ok_or("site starts at one")?,
        ),
        rest => (rest, 0),
    };
    let (args, n) = match args {
        [head @ .., flag, count] if flag == "--fronts" => (head, count.parse::<usize>()?),
        rest => (rest, 0),
    };
    if active.is_some_and(|s| s == 0 || s > n) || n > 5 || skip > 4 || (skip > 0 && n != 1) {
        return Err("at most five fronts in this drill".into());
    }
    let [port, map_path, requested, seed, apm, epm, burst] = args else {
        return Err(
            "usage: opening PORT MAP RACE SEED APM EPM BURST_APM [--fronts N] [--site I | --active-site I]".into(),
        );
    };
    let mut runtime = Runtime::new(Caps {
        apm: apm.parse()?,
        epm: epm.parse()?,
        burst_apm: burst.parse()?,
    })?;
    let seed = seed.parse()?;
    let mut game = LocalGame::start(port.parse()?, map_path, requested, seed)?;
    let (map, data) = game.load()?;
    let mut camera = CameraTour::default();
    let mut world = game.observe()?;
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
    if requested != "Random" && requested != &format!("{race:?}") {
        return Err("starting hall does not match requested race".into());
    }
    let count = |world: &mothman::world::World| {
        world
            .allies
            .values()
            .filter(|u| u.kind == worker && u.progress >= 1.0 && u.health > 0.0)
            .count() as u32
    };
    let spawns = fronts::layout(&map, &world, race, n + skip)?;
    let spawns = &spawns[skip * 2..];
    let mut fronts = Vec::<Front>::new();
    let mut groups = vec![];
    let mut deployed = false;
    let start = count(&world);
    let mut issued = None;
    let mut moves = 0;
    let mut charged = 0;
    let start_tick = world.tick;
    while world.tick - start_tick <= 560 {
        if !world.action_errors.is_empty() {
            return Err(format!("deferred SC2 error {:?}", world.action_errors).into());
        }
        if deployed && fronts.is_empty() {
            fronts = spawns
                .as_chunks::<2>()
                .0
                .iter()
                .map(|pair| Front::identify(&world, pair))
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
            f.observe(&world, &data, &map);
        }
        if count(&world) == start + 1 && issued.is_some() && moves > 0 {
            if fronts.len() != n
                || fronts
                    .iter()
                    .any(|f| f.first_damage.is_none() || f.camera_visits == 0)
                || charged != 1 + fronts.iter().map(|f| f.commands).sum::<u32>()
            {
                return Err(format!(
                    "incomplete front or inconsistent budget {}",
                    serde_json::to_string(&fronts)?
                )
                .into());
            }
            game.close()?;
            println!(
                "{}",
                json!({"status":"verified","race":format!("{race:?}"),"requested":requested,
                "fronts":fronts,"active_site":active,"seed":seed,"caps":[apm,epm,burst],"started":start,"workers":count(&world),"minerals":world.minerals,
                "issued":issued,"completed":world.tick,"camera_moves":moves,"charged_events":charged})
            );
            return Ok(());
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
            production.open_slots(),
            production.occupied_producers(),
            [],
        );
        let reservation = production.reserve_workers(
            &mut ledger,
            WorkerPlan {
                target: start + 1,
                priority: if issued.is_some() {
                    WorkerPriority::Paused
                } else {
                    WorkerPriority::Normal
                },
                home_under_attack: false,
                below_army_safety_floor: false,
                keep_available: Resources::default(),
                preserve_bare_command_centers: false,
            },
        );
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
        let batch = runtime.step(FrameInput {
            world: &world,
            data: &data,
            map: &map,
            groups: &groups,
            external: &external,
            camera: camera.step(&world),
            request_id: game.next_id()?,
        })?;
        let admitted: Vec<_> = batch
            .origins()
            .iter()
            .flatten()
            .filter(|origin| origin.source == 1)
            .map(|origin| slots[origin.candidate])
            .collect();
        if let Some(reservation) = reservation {
            reservation
                .commit(&admitted)
                .map_err(|_| "invalid production receipt")?;
        }
        if !batch.actions().is_empty() {
            let ack = runtime.acknowledge(&game.send(batch.actions())?)?;
            if ack.results.iter().any(|r| !r.accepted()) {
                return Err(format!("rejected at loop {} {:?}", world.tick, ack.results).into());
            }
            if !admitted.is_empty() {
                issued = Some(world.tick);
            }
            moves += batch
                .origins()
                .iter()
                .filter(|origin| origin.is_none())
                .count();
            for (front, group) in fronts.iter_mut().zip(&groups) {
                front.record(world.tick, group, &batch);
            }
            charged += batch.spent.events;
        }
        // Debug spawns consume supply, so start worker production first.
        if n > 0 && !deployed && issued.is_some() {
            game.spawn(spawns)?;
            deployed = true;
        }
        game.advance(4)?;
        let next = game.observe()?;
        if next.tick != world.tick + 4 {
            return Err("SC2 clock changed unexpectedly".into());
        }
        world = next;
    }
    Err(format!(
        "worker not completed from {issued:?}, {moves} camera moves and {charged} charged events"
    )
    .into())
}
