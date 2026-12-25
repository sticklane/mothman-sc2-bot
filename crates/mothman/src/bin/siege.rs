//! Add a recorded attack to a normal economic opening against a computer.
//! Disabled for multiplayer. No drill inputs are passed to the control policy.
#[cfg(not(test))]
#[path = "matchplay/player.rs"]
mod player;

use serde::{Deserialize, Serialize};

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

struct Setup {
    waves: Vec<Wave>,
    shelter: bool,
    recall: bool,
    reserve: bool,
    steady: bool,
    at_opponent: bool,
    avoid_blocked_sites: bool,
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
    let encoded = args.pop().ok_or("missing waves")?;
    if args.pop().as_deref() != Some("--waves") || encoded.len() > 16384 {
        return Err(
            "expected --waves JSON [--shelter] [--recall] [--reserve] [--steady] [--at-opponent] [--avoid-blocked-sites]"
                .into(),
        );
    }
    let waves: Vec<Wave> = serde_json::from_str(&encoded)?;
    let start = args
        .windows(2)
        .find(|w| w[0] == "--study-from")
        .ok_or("missing --study-from")?[1]
        .parse::<u32>()?;
    let limit = args.get(9).ok_or("missing loop limit")?.parse::<u32>()?;
    if waves.is_empty()
        || (!at_opponent && waves.iter().all(|w| w.ally))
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
    Ok(Setup {
        waves,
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
    let mut report = player::play(
        args,
        player::Experiment {
            shelter,
            recall,
            reserve,
            steady,
            avoid_blocked_sites,
        },
        |game, world, data, map| {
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
                if !blocker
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
    report["siege"] = serde_json::json!({"waves":waves,"shelter":shelter,"recall":recall,"reserve":reserve,"steady":steady,"home":home});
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
