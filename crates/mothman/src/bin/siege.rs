//! Add a recorded attack to a normal economic opening against a computer.
//! Disabled for multiplayer. No drill inputs are passed to the control policy.
#[cfg(not(test))]
#[path = "matchplay/player.rs"]
mod player;

use mothman::world::{Unit, UnitData, World};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;

#[derive(Deserialize, Serialize, Debug)]
#[serde(deny_unknown_fields)]
struct Wave {
    tick: u32,
    kind: u32,
    count: u32,
    dx: f64,
    dy: f64,
    #[serde(default)]
    ally: bool,
    // In an attack drill a simultaneous raid may use the other start.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    home: bool,
}

#[derive(Clone, Copy, Deserialize, Serialize, Debug)]
#[serde(deny_unknown_fields)]
struct Loss {
    tick: u32,
    kind: u32,
    count: u32,
    #[serde(default)]
    builder: bool,
}

#[derive(Serialize)]
struct Target {
    tag: u64,
    kind: u32,
    progress: f32,
}

impl From<&Unit> for Target {
    fn from(unit: &Unit) -> Self {
        Self {
            tag: unit.tag,
            kind: unit.kind,
            progress: unit.progress,
        }
    }
}

#[derive(Serialize)]
struct LossReceipt {
    #[serde(flatten)]
    request: Loss,
    observed_tick: u32,
    targets: Vec<Target>,
    #[serde(skip_serializing_if = "Option::is_none")]
    foundation: Option<Target>,
    verified_tick: Option<u32>,
}

impl LossReceipt {
    fn verify(&mut self, world: &World) -> Result<(), String> {
        if world.tick != self.observed_tick + 4
            || !self
                .targets
                .iter()
                .all(|target| world.dead_units.contains(&target.tag))
        {
            return Err(format!(
                "SC2 did not confirm loss at loop {}",
                self.request.tick
            ));
        }
        self.verified_tick = Some(world.tick);
        Ok(())
    }
}

fn select_loss(
    loss: Loss,
    world: &World,
    data: &UnitData,
    taken: &HashSet<u64>,
) -> Result<LossReceipt, String> {
    let eligible = |u: &&Unit| {
        u.tag != 0
            && u.health > 0.
            && u.progress.is_finite()
            && !u.hallucination
            && !world.dead_units.contains(&u.tag)
            && !taken.contains(&u.tag)
    };
    let mut sites: Vec<_> = world
        .allies
        .values()
        .filter(|u| u.kind == loss.kind)
        .filter(eligible)
        .collect();
    sites.sort_unstable_by_key(|u| (u.progress >= 1., u.tag));
    let missing = || format!("missing allied loss target for {loss:?}");
    let (units, foundation) = if loss.builder {
        let ability = data
            .units
            .get(&loss.kind)
            .filter(|kind| kind.structure && matches!(kind.ability, 318..=333))
            .ok_or_else(missing)?
            .ability;
        let site = sites
            .into_iter()
            .find(|u| u.progress > 0. && u.progress < 1. && !u.flying)
            .ok_or_else(missing)?;
        let builder = world
            .allies
            .values()
            .filter(|u| u.kind == 45 && u.progress >= 1.)
            .filter(eligible)
            .filter(|u| {
                u.orders.first().is_some_and(|order| {
                    (order.targets_unit(site.tag) && matches!(order.ability, 1 | 316 | 3685))
                        || (order.ability == ability
                            && (order.targets_unit(site.tag)
                                || order.point_xy().is_some_and(|(x, y)| {
                                    (x - site.x).abs() <= 0.5 && (y - site.y).abs() <= 0.5
                                })))
                })
            })
            .min_by_key(|worker| worker.tag)
            .ok_or_else(missing)?;
        (vec![builder], Some(Target::from(site)))
    } else {
        sites.truncate(loss.count as usize);
        (sites, None)
    };
    if units.len() != loss.count as usize {
        return Err(missing());
    }
    Ok(LossReceipt {
        request: loss,
        observed_tick: world.tick,
        targets: units.into_iter().map(Target::from).collect(),
        foundation,
        verified_tick: None,
    })
}

struct Setup {
    waves: Vec<Wave>,
    losses: Vec<Loss>,
    shelter: bool,
    recall: bool,
    reserve: bool,
    steady: bool,
    at_opponent: bool,
    avoid_blocked_sites: bool,
}

fn pop_fixture<T: serde::de::DeserializeOwned>(
    args: &mut Vec<String>,
    flag: &str,
) -> Result<Option<Vec<T>>, Box<dyn std::error::Error>> {
    let Some([name, _]) = args.get(args.len().saturating_sub(2)..) else {
        return Ok(None);
    };
    if name != flag {
        return Ok(None);
    }
    let encoded = args.pop().unwrap();
    args.pop();
    if encoded.len() > 16384 {
        return Err("siege fixture exceeds the input limit".into());
    }
    let rows: Vec<T> = serde_json::from_str(&encoded)?;
    if rows.is_empty() {
        return Err(format!("{flag} requires a nonempty array").into());
    }
    Ok(Some(rows))
}

fn parse(args: &mut Vec<String>) -> Result<Setup, Box<dyn std::error::Error>> {
    if args.first().is_none_or(|s| s.starts_with('-')) || args.len() < 14 {
        return Err("siege requires a computer match and a study window".into());
    }
    let avoid_blocked_sites = args.last().is_some_and(|v| v == "--avoid-blocked-sites");
    if avoid_blocked_sites {
        args.pop();
        if !args.iter().any(|s| s == "--expand") {
            return Err("site avoidance requires --expand".into());
        }
    }
    let at_opponent = args.last().is_some_and(|v| v == "--at-opponent");
    if at_opponent {
        args.pop();
    }
    let steady = args.last().is_some_and(|v| v == "--steady");
    if steady {
        args.pop();
    }
    let reserve = args.last().is_some_and(|v| v == "--reserve");
    if reserve {
        args.pop();
    }
    let recall = args.last().is_some_and(|v| v == "--recall");
    if recall {
        args.pop();
    }
    let shelter = args.last().is_some_and(|v| v == "--shelter");
    if shelter {
        args.pop();
    }
    let losses: Vec<Loss> = pop_fixture(args, "--losses")?.unwrap_or_default();
    let waves: Vec<Wave> = pop_fixture(args, "--waves")?.unwrap_or_default();
    if waves.is_empty()
        && (losses.is_empty()
            || shelter
            || recall
            || reserve
            || steady
            || at_opponent
            || avoid_blocked_sites)
    {
        return Err("siege requires --waves or --losses; wave options require --waves".into());
    }
    let start = args
        .windows(2)
        .find(|w| w[0] == "--study-from")
        .ok_or("missing --study-from")?[1]
        .parse::<u32>()?;
    let limit = args.get(9).ok_or("missing loop limit")?.parse::<u32>()?;
    if (!waves.is_empty() && !at_opponent && waves.iter().all(|w| w.ally))
        || waves.len() > 64
        || waves.iter().any(|w| {
            w.tick < start
                || w.tick >= limit
                || !w.tick.is_multiple_of(4)
                || w.kind == 0
                || !(1..=64).contains(&w.count)
                || !w.dx.is_finite()
                || !w.dy.is_finite()
        })
        || waves.iter().map(|w| w.count).sum::<u32>() > 256
    {
        return Err("invalid siege wave".into());
    }
    if losses.len() > 64
        || losses.iter().any(|loss| {
            loss.tick < start
                || loss.tick.saturating_add(4) >= limit
                || !loss.tick.is_multiple_of(4)
                || loss.kind == 0
                || !(1..=64).contains(&loss.count)
                || (loss.builder && loss.count != 1)
        })
        || losses.iter().map(|loss| loss.count).sum::<u32>() > 256
    {
        return Err("invalid siege loss".into());
    }
    Ok(Setup {
        waves,
        losses,
        shelter,
        recall,
        reserve,
        steady,
        at_opponent,
        avoid_blocked_sites,
    })
}

fn opponent_start(home: (f32, f32), starts: &[(f32, f32)]) -> Result<(f32, f32), &'static str> {
    // GameInfo can include the own start. Use the same exclusion distance as threats.
    let mut other = starts
        .iter()
        .copied()
        .filter(|&(x, y)| (home.0 - x).hypot(home.1 - y) > 20.0);
    match (other.next(), other.next()) {
        (Some(start), None) if start.0.is_finite() && start.1.is_finite() => Ok(start),
        _ => Err("--at-opponent requires one unique opponent map start"),
    }
}

#[cfg(not(test))]
fn main() -> Result<(), Box<dyn std::error::Error>> {
    use mothman::transport::game::Spawn;
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let Setup {
        waves,
        losses,
        shelter,
        recall,
        reserve,
        steady,
        at_opponent,
        avoid_blocked_sites,
    } = parse(&mut args)?;
    let mut home = None;
    let mut anchor = None;
    let expansion = args.iter().any(|s| s == "--expand");
    let pool_pressure = args.iter().any(|s| s == "--twelve-pool");
    let mut count = 0;
    let mut receipts: Vec<LossReceipt> = Vec::new();
    let mut report = player::play(
        args,
        player::Experiment {
            shelter,
            recall,
            reserve,
            steady,
            avoid_blocked_sites,
            ..Default::default()
        },
        |game, world, data, map| {
            for receipt in receipts
                .iter_mut()
                .rev()
                .take_while(|r| r.verified_tick.is_none())
            {
                receipt.verify(world)?;
            }
            let mut taken = HashSet::new();
            let mut tags = Vec::new();
            for &loss in losses.iter().filter(|loss| loss.tick == world.tick) {
                let receipt = select_loss(loss, world, data, &taken)?;
                for target in &receipt.targets {
                    taken.insert(target.tag);
                    tags.push(target.tag);
                }
                receipts.push(receipt);
            }
            if !tags.is_empty() {
                game.kill_units(&tags)?;
            }
            if world.tick == 0 {
                home = world
                    .allies
                    .values()
                    .find(|u| matches!(u.kind, 18 | 59 | 86))
                    .map(|u| (u.x, u.y));
                let start = home.ok_or("missing initial base")?;
                anchor = Some(if at_opponent {
                    opponent_start(start, &map.start_locations)?
                } else {
                    start
                });
            }
            let mut spawns = vec![];
            for wave in waves.iter().filter(|w| w.tick == world.tick) {
                // Expansion drills can obstruct a site before a builder arrives.
                // Depot, burrowed Zergling or burrowed Creep Tumor.
                let blocker = expansion
                    && !wave.ally
                    && !at_opponent
                    && wave.count == 1
                    && matches!(wave.kind, 19 | 119 | 137);
                let proxy = !wave.ally && matches!(wave.kind, 60 | 66) && pool_pressure;
                // Paired approaches can place an Overseer over the defenders.
                let detector = at_opponent && wave.ally && !wave.home && wave.kind == 129;
                // Sentinel Missiles are an ability, absent from normal weapon data.
                let mine = !wave.ally && matches!(wave.kind, 498 | 500);
                // Recreate the expansion guard assignment before a second attack.
                let base = expansion
                    && wave.ally
                    && !at_opponent
                    && wave.count == 1
                    && matches!(wave.kind, 18 | 59 | 86);
                if !blocker
                    && !base
                    && !proxy
                    && !mine
                    && !detector
                    && !data
                        .units
                        .get(&wave.kind)
                        .is_some_and(|k| !k.structure && k.ground_range > 0.)
                {
                    return Err("unexpected unit for this local siege scenario".into());
                }
                let owner = if wave.ally {
                    game.player_id()
                } else {
                    3 - game.player_id()
                };
                let (x, y) = if wave.home { home } else { anchor }.ok_or("missing initial base")?;
                spawns.push(Spawn {
                    kind: wave.kind,
                    owner,
                    x: x + wave.dx as f32,
                    y: y + wave.dy as f32,
                    count: wave.count,
                });
            }
            if !spawns.is_empty() {
                game.spawn(&spawns)?;
                count += spawns.len();
            }
            Ok(())
        },
    )?;
    if count != waves.len() {
        return Err("game ended before last wave".into());
    }
    if receipts.len() != losses.len() || receipts.iter().any(|r| r.verified_tick.is_none()) {
        return Err("game ended before all requested losses were observed and verified".into());
    }
    if !losses.is_empty() {
        report["losses"] = serde_json::json!(receipts);
    }
    if !waves.is_empty() {
        report["siege"] = serde_json::json!({"waves":waves,"shelter":shelter,"recall":recall,"reserve":reserve,"steady":steady,"home":home});
    }
    if avoid_blocked_sites {
        report["siege"]["avoid_blocked_sites"] = serde_json::json!(true);
    }
    if at_opponent {
        report["siege"]["at_opponent"] = serde_json::json!(true);
        report["siege"]["anchor"] = serde_json::json!(anchor);
    }
    println!("{report}");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, UnitType};

    #[test]
    fn losses_use_the_computer_drill_and_leave_a_frame_for_verification() {
        let mut args: Vec<_> =
            "5001 Map Terran 1 540 260 900 Protoss 1 1200 --study-from 800 --losses"
                .split_whitespace()
                .map(String::from)
                .collect();
        args.push(r#"[{"tick":1192,"kind":21,"count":1,"builder":true}]"#.into());
        let setup = parse(&mut args.clone()).unwrap();
        assert!(setup.waves.is_empty() && setup.losses[0].builder);
        let mut guest = args.clone();
        guest[0] = "--GamePort".into();
        assert!(parse(&mut guest).is_err());
        let request = args.last_mut().unwrap();
        *request = request.replace("1192", "1196");
        assert!(parse(&mut args).is_err());
    }

    #[test]
    fn losses_prefer_incomplete_units_and_verify_the_exact_dead_tags() {
        let mut world = World {
            tick: 800,
            ..World::default()
        };
        for (tag, kind, progress) in [(1, 21, 1.), (2, 21, 0.8), (3, 21, 0.4), (4, 45, 1.)] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    health: 10.,
                    progress,
                    ..Unit::default()
                },
            );
        }
        let loss = Loss {
            tick: world.tick,
            kind: 21,
            count: 1,
            builder: false,
        };
        let mut data = UnitData::default();
        data.units.insert(
            21,
            UnitType {
                structure: true,
                ability: 321,
                ..UnitType::default()
            },
        );
        let mut receipt = select_loss(loss, &world, &data, &HashSet::new()).unwrap();
        assert_eq!(receipt.targets[0].tag, 2);
        let builder_loss = Loss {
            builder: true,
            ..loss
        };
        assert!(select_loss(builder_loss, &world, &data, &HashSet::new()).is_err());
        world
            .allies
            .get_mut(&4)
            .unwrap()
            .orders
            .push(Order::point(321, 0., 0.));
        let builder = select_loss(builder_loss, &world, &data, &HashSet::new()).unwrap();
        assert_eq!(builder.targets[0].tag, 4);
        assert_eq!(builder.foundation.unwrap().tag, 2);
        world.tick += 4;
        world.dead_units.push(3);
        assert!(receipt.verify(&world).is_err());
        world.dead_units.push(2);
        receipt.verify(&world).unwrap();
        assert_eq!(receipt.verified_tick, Some(804));
    }

    #[test]
    fn limits_setup_to_the_observed_interval_of_computer_games() {
        let args = |w: &str| {
            let mut a: Vec<_> =
                "5001 Map Terran 1 540 260 900 Protoss 1 1200 --study-from 800 --waves"
                    .split_whitespace()
                    .map(String::from)
                    .collect();
            a.push(w.to_owned());
            a
        };
        let row = r#"[{"tick":800,"kind":74,"count":2,"dx":5,"dy":-9}]"#;
        let mut both = args(row);
        both.extend(["--shelter".to_owned(), "--recall".to_owned()]);
        let setup = parse(&mut both).unwrap();
        assert!(
            !setup.steady
                && !setup.reserve
                && !setup.at_opponent
                && !setup.avoid_blocked_sites
                && setup.shelter
                && setup.recall
                && setup.waves.len() == 1
        );
        let mut blocked = args(row);
        blocked.push("--avoid-blocked-sites".into());
        assert!(parse(&mut blocked.clone()).is_err());
        blocked.insert(10, "--expand".into());
        assert!(parse(&mut blocked).unwrap().avoid_blocked_sites);
        let mut opponent = args(row);
        opponent.extend(["--steady".to_owned(), "--at-opponent".to_owned()]);
        let setup = parse(&mut opponent).unwrap();
        assert!(setup.at_opponent && setup.steady);
        for bad in [
            row.replace("800", "796"),
            row.replace("800", "802"),
            row.replace("800", "1200"),
            row.replace("74", "0"),
            row.replace(":2,", ":257,"),
        ] {
            assert!(parse(&mut args(&bad)).is_err());
        }
        let raiders = row.replace(r#""kind":74"#, r#""kind":74,"ally":true"#);
        assert!(parse(&mut args(&raiders)).is_err());
        let mut attack = args(&raiders);
        attack.push("--at-opponent".into());
        assert!(parse(&mut attack).is_ok());
        let mut guest = args(row);
        guest[0] = "--GamePort".to_owned();
        assert!(parse(&mut guest).is_err());
    }

    #[test]
    fn home_and_opposing_waves_can_fire_together() {
        let rows = r#"[{"tick":800,"kind":74,"count":2,"dx":2,"dy":1,"ally":false},{"tick":800,"kind":73,"count":2,"dx":1,"dy":1,"ally":false,"home":true}]"#;
        let mut args: Vec<_> =
            "5001 Map Protoss 1 540 260 900 Protoss 1 1200 --study-from 800 --waves"
                .split_whitespace()
                .map(String::from)
                .collect();
        args.extend([rows.into(), "--at-opponent".into()]);
        let setup = parse(&mut args).unwrap();
        assert!(setup.at_opponent && !setup.waves[0].home && setup.waves[1].home);
        assert!(
            serde_json::to_value(&setup.waves[0])
                .unwrap()
                .get("home")
                .is_none()
        );
        assert_eq!(setup.waves[0].tick, setup.waves[1].tick);
    }

    #[test]
    fn anchors_only_when_one_other_start_is_available() {
        let own = (10.5, 12.5);
        let other = (80.5, 65.5);
        assert_eq!(opponent_start(own, &[other]), Ok(other));
        assert_eq!(opponent_start(own, &[own, other]), Ok(other));
        assert!(opponent_start(own, &[own]).is_err());
        assert!(opponent_start(own, &[own, other, (60.5, 18.5)]).is_err());
    }
}
