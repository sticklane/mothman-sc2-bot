//! Interactive tactical drill adapter. The harness owns the scenario and
//! provides the assigned guard tags, frozen map data and full observations.
use mothman::{
    arbitration::{Frame, Intent},
    defense::{self, Directive},
    perception::FramePerception,
    world::{MapInfo, UnitData, World},
};
use serde::Deserialize;
use serde_json::json;
use std::{
    env,
    error::Error,
    fs,
    io::{self, BufRead, Write},
    path::PathBuf,
};

#[derive(Deserialize)]
struct Request {
    tick: u32,
    tags: Vec<u64>,
    #[serde(default)]
    ranged_volley: bool,
    #[serde(default)]
    intercept_banelings: bool,
}

fn main() -> Result<(), Box<dyn Error>> {
    let path = PathBuf::from(
        env::args_os()
            .nth(1)
            .ok_or("missing observation directory")?,
    );
    let data = UnitData::decode(&fs::read(path.join("data.pb"))?)?;
    let map = MapInfo::decode(&fs::read(path.join("info.pb"))?)?;
    let mut memory = defense::Memory::default();
    let mut out = io::stdout().lock();
    for line in io::stdin().lock().lines() {
        let req: Request = serde_json::from_str(&line?)?;
        let world = World::decode(&fs::read(path.join(format!("{}.pb", req.tick)))?, 1)?;
        if world.tick != req.tick || req.tags.iter().any(|tag| !world.allies.contains_key(tag)) {
            return Err("stale observation or guard selection".into());
        }
        let mut frame = Frame::default();
        let mut commands = Vec::new();
        memory.observe(&world, req.intercept_banelings);
        let policy = if req.intercept_banelings {
            Directive::InterceptBanelings
        } else if req.ranged_volley {
            Directive::RangedVolley
        } else {
            Directive::Hold
        };
        for p in memory.plan(
            &FramePerception::new(&world),
            &data,
            &map,
            &req.tags,
            policy,
        ) {
            let mut units = Vec::new();
            for tag in p.tags {
                if !req.tags.contains(&tag) {
                    return Err("controller exceeded assignment".into());
                }
                let protected = p.intent == Intent::Routine
                    && mothman::tactics::recovering(&world, &data, &map, &world.allies[&tag]);
                // This isolated controller measures unconstrained guard micro.
                if frame.admit(tag, p.intent, true, protected).emits() {
                    units.push(tag);
                }
            }
            if !units.is_empty() {
                let (x, y) = p.order.point_xy().unwrap_or_default();
                commands.push(
                    json!({"units":units,"ability":p.order.ability,"target":p.order.target_tag().unwrap_or(0),
                    "x":x,"y":y,"queued":p.intent==Intent::Queue}),
                );
            }
        }
        if req.intercept_banelings {
            serde_json::to_writer(
                &mut out,
                &json!({"intercept_banelings":true,"commands":commands}),
            )?;
        } else if req.ranged_volley {
            serde_json::to_writer(
                &mut out,
                &json!({"ranged_volley": true, "commands": commands}),
            )?;
        } else {
            serde_json::to_writer(&mut out, &commands)?;
        }
        writeln!(out)?;
        out.flush()?;
    }
    Ok(())
}
