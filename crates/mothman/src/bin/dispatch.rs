//! NDJSON adapter that dispatches a budgeted match through the Rust runtime.

use mothman::actions::{Target, encode_request};
use mothman::arbitration::Intent;
use mothman::defense::Directive;
use mothman::runtime::{FrameInput, Group, Runtime};
use mothman::scheduler::{Candidate, Caps};
use mothman::world::{MapInfo, UnitData, World};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::error::Error;
use std::io::{self, BufRead, Write};
use std::num::NonZeroU32;
use std::{env, fs};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Step {
    tick: u32,
    tags: Vec<u64>,
    orders: Vec<External>,
    #[serde(default)]
    intercept_banelings: bool,
    #[serde(default)]
    skip_duplicates: bool,
}

#[derive(Deserialize)]
struct External {
    ability: u32,
    units: Vec<u64>,
    target: Option<UnitTarget>,
    x: Option<f64>,
    y: Option<f64>,
    #[serde(default)]
    point: bool,
    #[serde(default)]
    queued: bool,
}

#[derive(Deserialize)]
#[serde(untagged)]
enum UnitTarget {
    Tag(u64),
    Flag(bool),
}

impl External {
    fn candidate(self) -> Result<Candidate, &'static str> {
        let target = match self.target {
            Some(UnitTarget::Tag(tag)) if tag != 0 => Target::Unit(tag),
            Some(UnitTarget::Flag(true)) => return Err("expected a unit tag or false"),
            _ if self.point
                || self.x.unwrap_or_default() != 0.0
                || self.y.unwrap_or_default() != 0.0 =>
            {
                let x = self.x.ok_or("point order is missing x")? as f32;
                let y = self.y.ok_or("point order is missing y")? as f32;
                if !x.is_finite() || !y.is_finite() {
                    return Err("point coordinates exceed SC2 float32 range");
                }
                Target::Point { x, y }
            }
            _ => Target::None,
        };
        Ok(Candidate {
            source: 2,
            intent: if self.queued {
                Intent::Queue
            } else {
                Intent::Routine
            },
            ability: self.ability,
            target,
            tags: self.units,
            value: 1,
            events: NonZeroU32::MIN,
        })
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Ack {
    response: Vec<u8>,
}

fn emit(out: &mut impl Write, value: impl Serialize) -> Result<(), Box<dyn Error>> {
    serde_json::to_writer(&mut *out, &value)?;
    writeln!(out)?;
    out.flush()?;
    Ok(())
}

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<_> = env::args().skip(1).collect();
    if let [mode, port] = args.as_slice()
        && mode == "--socket"
    {
        let mut client = mothman::transport::Client::connect(port.parse()?)?;
        mothman::transport::serve(io::stdin().lock(), io::stdout().lock(), |req| {
            client.exchange(req)
        })?;
        return client.close();
    }
    let [dir, apm, epm, burst_apm] = args.as_slice() else {
        return Err("usage: dispatch DIR APM EPM BURST_APM".into());
    };
    let dir = std::path::Path::new(dir);
    let mut runtime = Runtime::new(Caps {
        apm: apm.parse()?,
        epm: epm.parse()?,
        burst_apm: burst_apm.parse()?,
    })?;
    let data = UnitData::decode(&fs::read(dir.join("data.pb"))?)?;
    let map = MapInfo::decode(&fs::read(dir.join("info.pb"))?)?;
    let mut lines = io::stdin().lock().lines();
    let mut out = io::stdout().lock();
    while let Some(line) = lines.next().transpose()? {
        let Step {
            tick,
            tags,
            orders,
            intercept_banelings,
            skip_duplicates,
        } = serde_json::from_str(&line)?;
        let world = World::decode(&fs::read(dir.join(format!("{tick}.pb")))?, 0)?;
        #[cfg(feature = "formation")]
        let world = {
            let mut w = world;
            let path = dir.join(format!("{tick}.ready"));
            if path.exists() {
                let entries: Vec<(u64, u32, Vec<u32>)> = serde_json::from_slice(&fs::read(path)?)?;
                for (tag, kind, ids) in entries {
                    if let Some(u) = w.allies.get_mut(&tag)
                        && kind == u.kind
                    {
                        u.ready = Some(ids);
                    }
                }
            }
            w
        };
        if world.tick != tick {
            return Err(format!("expected SC2 loop {tick}, got {}", world.tick).into());
        }
        let groups = [Group {
            id: 1,
            value: 1,
            tags,
        }];
        let external = orders
            .into_iter()
            .map(External::candidate)
            .collect::<Result<Vec<_>, _>>()?;
        let input = FrameInput {
            world: &world,
            data: &data,
            map: &map,
            groups: &groups,
            external: &external,
            camera: None,
            request_id: tick,
        };
        let batch = if intercept_banelings && skip_duplicates {
            return Err("only one trial directive is allowed".into());
        } else if skip_duplicates {
            runtime.step_with_directives(input, &[(1, Directive::SkipDuplicates)])?
        } else if intercept_banelings {
            runtime.step_with_directives(input, &[(1, Directive::InterceptBanelings)])?
        } else {
            runtime.step(input)?
        };
        let count = batch.actions().len();
        let request = if count == 0 {
            Vec::new()
        } else {
            encode_request(batch.actions(), Some(tick))?
        };
        let mut reply = json!({ "request": request, "count": count });
        if intercept_banelings {
            reply["intercept_banelings"] = json!(true);
        }
        if skip_duplicates {
            reply["skip_duplicates"] = json!(true);
        }
        emit(&mut out, reply)?;
        if count > 0 {
            let line = lines
                .next()
                .transpose()?
                .ok_or("missing SC2 action acknowledgement")?;
            let ack: Ack = serde_json::from_str(&line)?;
            let accepted: Vec<_> = runtime
                .acknowledge(&ack.response)?
                .results
                .into_iter()
                .map(|result| result.accepted())
                .collect();
            emit(&mut out, json!({ "accepted": accepted }))?;
        }
    }
    Ok(())
}
