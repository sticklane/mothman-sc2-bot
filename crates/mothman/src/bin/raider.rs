//! Scripted local duel guest for repeatable Reaper defense drills.
#[path = "matchplay/ladder.rs"]
mod ladder;

use mothman::{
    actions::{Action, ActionAck, Target},
    transport::game::{LocalGame, MatchObservation, Spawn},
    world::{MapInfo, Unit, World},
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{
    collections::{BTreeMap, BTreeSet},
    error::Error,
    fs::File,
};

const REAPER: u32 = 49;
const ATTACK: u32 = 23;
const STUDY_START: u32 = 4;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Raid {
    home: [f32; 2],
    natural: [f32; 2],
    waves: Vec<Wave>,
    focus: bool,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Wave {
    tick: u32,
    dx: f32,
    dy: f32,
    count: u32,
    kind: u32,
    ally: bool,
}

impl Raid {
    fn validate(&self, limit: u32) -> Result<(), &'static str> {
        if self.home == self.natural
            || !self
                .home
                .into_iter()
                .chain(self.natural)
                .all(f32::is_finite)
            || self.waves.is_empty()
            || self.waves.len() > 64
            || self.waves.iter().any(|wave| {
                wave.ally
                    || wave.kind != REAPER
                    || !(1..=64).contains(&wave.count)
                    || !(STUDY_START..limit).contains(&wave.tick)
                    || !wave.tick.is_multiple_of(4)
                    || !wave.dx.is_finite()
                    || !wave.dy.is_finite()
            })
            || self.waves.iter().map(|wave| wave.count).sum::<u32>() > 256
        {
            return Err("invalid Reaper raid specification");
        }
        Ok(())
    }

    fn validate_map(&self, map: &MapInfo, world: &World) -> Result<(), &'static str> {
        let mut halls = world.allies.values().filter(|unit| unit.kind == 18);
        let home = halls
            .next()
            .ok_or("guest lacks an initial Command Center")?;
        if halls.next().is_some() {
            return Err("guest must start with one Command Center");
        }
        let mut starts = map
            .start_locations
            .iter()
            .filter(|&&(x, y)| (x - home.x).hypot(y - home.y) > 20.);
        if !starts
            .next()
            .is_some_and(|&(x, y)| (x - self.home[0]).hypot(y - self.home[1]) <= 1.)
            || starts.next().is_some()
        {
            eprintln!(
                "guest home {:?}, starts {:?}, expected {:?}",
                (home.x, home.y),
                map.start_locations,
                self.home
            );
            return Err("raid home differs from the unique opponent map start");
        }
        let inside =
            |[x, y]: [f32; 2]| x >= 0. && y >= 0. && x < map.width as f32 && y < map.height as f32;
        if !inside(self.natural)
            || self
                .waves
                .iter()
                .any(|wave| !inside([self.home[0] + wave.dx, self.home[1] + wave.dy]))
        {
            return Err("raid destination or spawn outside map");
        }
        Ok(())
    }

    fn target(&self, actor: &Unit, world: &World, range: f32) -> Option<Target> {
        if self.focus {
            let target = world
                .enemies
                .values()
                .filter(|unit| !unit.flying && unit.health > 0.)
                .filter_map(|unit| {
                    let priority = match unit.kind {
                        60 => 0,
                        59 => 1,
                        84 => 2,
                        _ => return None,
                    };
                    let distance = (actor.x - unit.x).hypot(actor.y - unit.y);
                    (distance <= range + actor.radius + unit.radius)
                        .then_some((priority, distance, unit.tag))
                })
                .min_by(|a, b| a.0.cmp(&b.0).then(a.1.total_cmp(&b.1)).then(a.2.cmp(&b.2)));
            if let Some((_, _, tag)) = target {
                return Some(Target::Unit(tag));
            }
        }
        let [x, y] = self.natural;
        actor.orders.is_empty().then_some(Target::Point { x, y })
    }
}

#[derive(Default, Serialize)]
struct Stats {
    sentries: u32,
    focus: bool,
    spawned: u32,
    issued: usize,
    observed: usize,
    observed_deaths: usize,
}

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<_> = std::env::args().skip(1).collect();
    let opts = ladder::parse(&args)?;
    if opts.race != "Terran"
        || opts.host.is_some()
        || !opts.gas
        || opts.support_tech
        || opts.wait_for_support
        || !opts.expand
        || opts.cohesion
        || opts.guard_expansion
        || opts.early_pair
        || opts.boost_pair
        || opts.guard_step
        || opts.natural_battery
        || opts.escort_battery
        || opts.pair_supply
        || opts.pair_budget
        || opts.split_fire
        || opts.pylon_only
        || opts.auto_opening
        || opts.twelve_pool
        || opts.batch_waves
        || opts.intercept
        || opts.study_start != Some(STUDY_START)
        || !args.iter().any(|arg| arg == "--loop-limit")
    {
        return Err(
            "expected a local Terran raid guest with gas, expansion and study from loop 4".into(),
        );
    }
    let raid: Raid = serde_json::from_reader(File::open("/raid.json")?)?;
    raid.validate(opts.limit)?;
    let mut game = LocalGame::join_ladder(opts.port, opts.start_port, &opts.race)?;
    let player = game.player_id();
    if !matches!(player, 1 | 2) {
        return Err("invalid guest player ID".into());
    }
    let (map, data) = game.load()?;
    let reaper = data.units.get(&REAPER).ok_or("missing Reaper game data")?;
    if reaper.structure || !reaper.ground_range.is_finite() || reaper.ground_range <= 0. {
        return Err("invalid Reaper ground weapon".into());
    }
    let mut expected = 0u32;
    let mut stats = Stats {
        focus: raid.focus,
        ..Stats::default()
    };
    let mut seen = BTreeSet::new();
    let mut dead = BTreeSet::new();
    let mut ordered = BTreeMap::new();
    let (result, end_tick) = loop {
        let world = match game.observe_match()? {
            MatchObservation::Playing(world) => world,
            MatchObservation::Ended(end) => {
                let tick = end.final_tick.ok_or("terminal observation lacks loop")?;
                if !(expected.saturating_sub(4)..=expected).contains(&tick) {
                    return Err("unexpected terminal clock".into());
                }
                if let Some(world) = end.final_world.as_ref() {
                    dead.extend(
                        world
                            .dead_units
                            .iter()
                            .copied()
                            .filter(|tag| seen.contains(tag)),
                    );
                }
                break (
                    format!("{:?}", end.own_result().ok_or("missing guest outcome")?),
                    tick,
                );
            }
        };
        if world.tick != expected || !world.action_errors.is_empty() {
            return Err("unexpected guest clock or delayed action error".into());
        }
        if world.tick == 0 {
            raid.validate_map(&map, &world)?;
            // Keep the otherwise passive guest alive through the last wave.
            // Siege mode prevents these defenders from joining the raid.
            let cc = world.allies.values().find(|u| u.kind == 18).unwrap();
            stats.sentries = 3;
            game.spawn(&[Spawn {
                kind: 32,
                owner: player,
                x: cc.x,
                y: cc.y,
                count: stats.sentries,
            }])?;
        } else if world.tick == 4
            && world.allies.values().filter(|u| u.kind == 32).count() != stats.sentries as usize
        {
            return Err("missing guest base defenders".into());
        }
        let mut actors: Vec<_> = world
            .allies
            .values()
            .filter(|unit| unit.kind == REAPER)
            .collect();
        actors.sort_unstable_by_key(|unit| unit.tag);
        seen.extend(actors.iter().map(|unit| unit.tag));
        dead.extend(
            world
                .dead_units
                .iter()
                .copied()
                .filter(|tag| seen.contains(tag)),
        );
        if seen.len() != stats.spawned as usize {
            return Err(format!(
                "observed {} of {} spawned guest Reapers at loop {}",
                seen.len(),
                stats.spawned,
                world.tick
            )
            .into());
        }
        if world.tick == opts.limit {
            break ("Limit".to_owned(), world.tick);
        }
        let spawns: Vec<_> = raid
            .waves
            .iter()
            .filter(|wave| wave.tick == world.tick)
            .map(|wave| Spawn {
                kind: wave.kind,
                owner: player,
                x: raid.home[0] + wave.dx,
                y: raid.home[1] + wave.dy,
                count: wave.count,
            })
            .collect();
        if !spawns.is_empty() {
            game.spawn(&spawns)?;
            stats.spawned += spawns.iter().map(|spawn| spawn.count).sum::<u32>();
        }
        let mut actions = Vec::new();
        let mut commands = Vec::new();
        for actor in actors {
            if actor.health <= 0. {
                continue;
            }
            let Some(target) = raid.target(actor, &world, reaper.ground_range) else {
                continue;
            };
            if ordered.get(&actor.tag) == Some(&target)
                || matches!(target, Target::Unit(tag) if actor.orders.first().is_some_and(|order| order.target == tag))
            {
                continue;
            }
            actions.push(Action::UnitCommand {
                ability: ATTACK,
                target,
                tags: vec![actor.tag],
                queue: false,
            });
            commands.push((actor.tag, target));
        }
        if !actions.is_empty() {
            let id = game.next_id()?;
            let ack = ActionAck::decode(&game.send(&actions)?, Some(id), actions.len())?;
            if ack.results.iter().any(|result| !result.accepted()) {
                return Err(format!(
                    "Reaper command rejected at loop {}: {:?}",
                    world.tick, ack.results
                )
                .into());
            }
            stats.issued += commands.len();
            ordered.extend(commands);
        }
        game.advance(4)?;
        expected += 4;
    };
    stats.observed = seen.len();
    stats.observed_deaths = dead.len();
    if stats.spawned != raid.waves.iter().map(|wave| wave.count).sum::<u32>()
        || stats.observed != stats.spawned as usize
        || stats.issued == 0
    {
        return Err(format!(
            "incomplete raid at loop {end_tick}: {} spawned, {} seen, {} commands",
            stats.spawned, stats.observed, stats.issued
        )
        .into());
    }
    game.close()?;
    println!(
        "{}",
        json!({
            "mode": "join", "requested": opts.race, "race": opts.race, "player_id": player,
            "guard_expansion": false, "gas": opts.gas, "expand": opts.expand, "cohesion": opts.cohesion,
            "caps": [opts.caps.apm, opts.caps.epm, opts.caps.burst_apm],
            "loop_limit": opts.limit, "end_tick": end_tick, "result": result,
            "stats": {}, "checkpoints": [], "study": {"start": STUDY_START}, "raid": stats,
        })
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn admits_only_own_reapers_on_live_step_boundaries() {
        let mut raid = Raid {
            home: [20., 20.],
            natural: [35., 35.],
            waves: vec![Wave {
                tick: 8,
                dx: 1.,
                dy: 2.,
                count: 3,
                kind: REAPER,
                ally: false,
            }],
            focus: false,
        };
        assert!(raid.validate(12).is_ok());
        assert!(raid.validate(8).is_err());
        raid.waves[0].ally = true;
        assert!(raid.validate(12).is_err());
        raid.waves[0].ally = false;
        raid.waves[0].kind = 48;
        assert!(raid.validate(12).is_err());
    }
    #[test]
    fn chooses_visible_reachable_structures_before_workers() {
        let mut raid = Raid {
            home: [20., 20.],
            natural: [35., 35.],
            waves: vec![],
            focus: true,
        };
        let actor = Unit::default();
        let mut world = World::default();
        for (tag, kind, x) in [(1, 84, 1.), (2, 59, 2.), (3, 60, 6.), (4, 60, 4.)] {
            world.enemies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x,
                    health: 100.,
                    ..Unit::default()
                },
            );
        }
        assert_eq!(raid.target(&actor, &world, 5.), Some(Target::Unit(4)));
        world.enemies.remove(&4);
        assert_eq!(raid.target(&actor, &world, 5.), Some(Target::Unit(2)));
        raid.focus = false;
        assert_eq!(
            raid.target(&actor, &world, 5.),
            Some(Target::Point { x: 35., y: 35. })
        );
    }
}
