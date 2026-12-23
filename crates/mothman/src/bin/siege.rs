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
}

struct Setup {
    waves: Vec<Wave>,
    shelter: bool,
    recall: bool,
    reserve: bool,
    steady: bool,
}
fn parse(args: &mut Vec<String>) -> Result<Setup, Box<dyn std::error::Error>> {
    if args.first().is_none_or(|s| s.starts_with('-')) || args.len() < 14 {
        return Err("siege requires a computer match and a study window".into());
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
        return Err("expected --waves JSON [--shelter] [--recall] [--reserve] [--steady]".into());
    }
    let waves: Vec<Wave> = serde_json::from_str(&encoded)?;
    let start = args
        .windows(2)
        .find(|w| w[0] == "--study-from")
        .ok_or("missing --study-from")?[1]
        .parse::<u32>()?;
    let limit = args[9].parse::<u32>()?;
    if waves.is_empty()
        || waves.iter().all(|w| w.ally)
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
    })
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
    } = parse(&mut args)?;
    let mut home = None;
    let pool_pressure = args.iter().any(|s| s == "--twelve-pool");
    let mut count = 0;
    let mut report = player::play(
        args,
        player::Experiment {
            shelter,
            recall,
            reserve,
            steady,
        },
        |game, world, data| {
            if world.tick == 0 {
                home = world
                    .allies
                    .values()
                    .find(|u| matches!(u.kind, 18 | 59 | 86))
                    .map(|u| (u.x, u.y));
            }
            let (x, y) = home.ok_or("missing initial base")?;
            let mut spawns = vec![];
            for wave in waves.iter().filter(|w| w.tick == world.tick) {
                // Only the local 12 Pool drill can place an opposing proxy.
                let proxy = !wave.ally && matches!(wave.kind, 60 | 66) && pool_pressure;
                if !proxy
                    && !data
                        .units
                        .get(&wave.kind)
                        .is_some_and(|k| !k.structure && k.ground_range > 0.)
                {
                    return Err("expected a mobile ground attacker".into());
                }
                let owner = if wave.ally {
                    game.player_id()
                } else {
                    3 - game.player_id()
                };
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
                && setup.shelter
                && setup.recall
                && setup.waves.len() == 1
        );
        for bad in [
            row.replace("800", "796"),
            row.replace("800", "802"),
            row.replace("800", "1200"),
            row.replace("74", "0"),
            row.replace(":2,", ":257,"),
        ] {
            assert!(parse(&mut args(&bad)).is_err());
        }
        let mut guest = args(row);
        guest[0] = "--GamePort".to_owned();
        assert!(parse(&mut guest).is_err());
    }
}
