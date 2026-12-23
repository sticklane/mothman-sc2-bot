//! Local game lifecycle. SC2 protobuf tags follow s2clientprotocol/sc2api.proto.
use super::{Client, Result};
use crate::actions::{Action, encode_request};
use crate::world::{MapInfo, UnitData, World};
use prost::Message;

#[derive(Message)]
struct Request {
    #[prost(uint32, required, tag = "97")]
    id: u32,
    #[prost(oneof = "Call", tags = "1,2,3,9,10,12,13,20")]
    call: Option<Call>,
}

#[derive(prost::Oneof)]
enum Call {
    #[prost(message, tag = "1")]
    Create(Create),
    #[prost(message, tag = "2")]
    Join(Join),
    #[prost(message, tag = "3")]
    Restart(()),
    #[prost(message, tag = "9")]
    Info(()),
    #[prost(message, tag = "10")]
    Observe(()),
    #[prost(message, tag = "12")]
    Step(Step),
    #[prost(message, tag = "13")]
    Data(Data),
    #[prost(message, tag = "20")]
    Debug(Debug),
}

#[derive(Message)]
struct Create {
    #[prost(message, required, tag = "1")]
    map: LocalMap,
    #[prost(message, repeated, tag = "3")]
    players: Vec<Player>,
    #[prost(uint32, required, tag = "5")]
    seed: u32,
}
#[derive(Message)]
struct LocalMap {
    #[prost(string, tag = "1")]
    path: String,
}
#[derive(Message)]
struct Player {
    #[prost(uint32, tag = "1")]
    kind: u32,
    #[prost(uint32, tag = "2")]
    race: u32,
    #[prost(uint32, optional, tag = "3")]
    difficulty: Option<u32>,
}
#[derive(Message)]
struct Join {
    #[prost(uint32, tag = "1")]
    race: u32,
    #[prost(message, required, tag = "3")]
    options: Options,
}
#[derive(Message)]
struct Options {
    #[prost(bool, tag = "1")]
    raw: bool,
    #[prost(bool, tag = "2")]
    score: bool,
}
#[derive(Message)]
struct Data {
    #[prost(bool, tag = "1")]
    abilities: bool,
    #[prost(bool, tag = "2")]
    units: bool,
}
#[derive(Message)]
struct Step {
    #[prost(uint32, tag = "1")]
    count: u32,
}
#[derive(Message)]
struct Debug {
    #[prost(message, repeated, tag = "1")]
    commands: Vec<DebugCommand>,
}
#[derive(Message)]
struct DebugCommand {
    #[prost(message, required, tag = "3")]
    create: DebugCreateUnit,
}
#[derive(Message)]
struct DebugCreateUnit {
    #[prost(uint32, tag = "1")]
    kind: u32,
    #[prost(int32, tag = "2")]
    owner: i32,
    #[prost(message, required, tag = "3")]
    position: Point2D,
    #[prost(uint32, tag = "4")]
    count: u32,
}
#[derive(Message)]
struct Point2D {
    #[prost(float, required, tag = "1")]
    x: f32,
    #[prost(float, required, tag = "2")]
    y: f32,
}
#[derive(Message)]
struct Response {
    #[prost(uint32, optional, tag = "97")]
    id: Option<u32>,
    #[prost(string, repeated, tag = "98")]
    errors: Vec<String>,
    #[prost(message, optional, tag = "1")]
    create: Option<Created>,
    #[prost(message, optional, tag = "2")]
    join: Option<Joined>,
    #[prost(message, optional, tag = "3")]
    restart: Option<Restarted>,
    #[prost(message, optional, tag = "12")]
    step: Option<()>,
    #[prost(message, optional, tag = "20")]
    debug: Option<()>,
}
#[derive(Message)]
struct Restarted {
    #[prost(int32, optional, tag = "1")]
    error: Option<i32>,
    #[prost(string, tag = "2")]
    details: String,
    #[prost(bool, tag = "3")]
    need_hard_reset: bool,
}
#[derive(Message)]
struct Created {
    #[prost(int32, optional, tag = "1")]
    error: Option<i32>,
    #[prost(string, tag = "2")]
    details: String,
}
#[derive(Message)]
struct Joined {
    #[prost(uint32, tag = "1")]
    player: u32,
    #[prost(int32, optional, tag = "2")]
    error: Option<i32>,
    #[prost(string, tag = "3")]
    details: String,
}

pub struct LocalGame {
    client: Client,
    id: u32,
    owner: u32,
}

#[derive(Clone, Copy, Debug)]
pub struct Spawn {
    pub kind: u32,
    pub owner: u32,
    pub x: f32,
    pub y: f32,
    pub count: u32,
}

fn spawn_call(units: &[Spawn]) -> Result<Call> {
    if units.is_empty() {
        return Err("SC2 spawn batch is empty".into());
    }
    let commands = units
        .iter()
        .map(|unit| {
            if unit.kind == 0 || unit.count == 0 || !unit.x.is_finite() || !unit.y.is_finite() {
                return Err("invalid SC2 spawn unit, quantity or position");
            }
            let owner = i32::try_from(unit.owner)
                .ok()
                .filter(|&id| id > 0)
                .ok_or("invalid SC2 spawn owner")?;
            Ok(DebugCommand {
                create: DebugCreateUnit {
                    kind: unit.kind,
                    owner,
                    position: Point2D {
                        x: unit.x,
                        y: unit.y,
                    },
                    count: unit.count,
                },
            })
        })
        .collect::<std::result::Result<Vec<_>, _>>()?;
    Ok(Call::Debug(Debug { commands }))
}

impl LocalGame {
    pub fn start(port: u16, map: &str, race: &str, seed: u32) -> Result<Self> {
        let race = match race {
            "Terran" => 1,
            "Zerg" => 2,
            "Protoss" => 3,
            "Random" => 4,
            _ => return Err("unknown SC2 race".into()),
        };
        let mut game = Self {
            client: Client::connect(port)?,
            id: 0,
            owner: 0,
        };
        let create = Create {
            map: LocalMap {
                path: map.to_owned(),
            },
            players: vec![
                Player {
                    kind: 1,
                    race,
                    difficulty: None,
                },
                Player {
                    kind: 2,
                    race: 4,
                    difficulty: Some(1),
                },
            ],
            seed,
        };
        let (_, response) = game.call(Call::Create(create))?;
        let created = response.create.ok_or("no SC2 create response")?;
        if let Some(code) = created.error {
            return Err(format!("SC2 create error {code} {}", created.details).into());
        }
        let (_, response) = game.call(Call::Join(Join {
            race,
            options: Options {
                raw: true,
                score: true,
            },
        }))?;
        let joined = response.join.ok_or("no SC2 join response")?;
        if joined.error.is_some() || joined.player == 0 {
            return Err(format!("SC2 join error {:?} {}", joined.error, joined.details).into());
        }
        game.owner = joined.player;
        Ok(game)
    }

    fn call(&mut self, call: Call) -> Result<(Vec<u8>, Response)> {
        self.id = self.next_id()?;
        let bytes = self.client.exchange(
            Request {
                id: self.id,
                call: Some(call),
            }
            .encode_to_vec(),
        )?;
        let response = Response::decode(&bytes[..])?;
        if response.id != Some(self.id) || !response.errors.is_empty() {
            return Err(format!(
                "request {} received {:?} {:?}",
                self.id, response.id, response.errors
            )
            .into());
        }
        Ok((bytes, response))
    }

    pub fn next_id(&self) -> Result<u32> {
        self.id
            .checked_add(1)
            .ok_or_else(|| "request ID overflow".into())
    }

    pub fn load(&mut self) -> Result<(MapInfo, UnitData)> {
        let map = MapInfo::decode(&self.call(Call::Info(()))?.0)?;
        let data = UnitData::decode(
            &self
                .call(Call::Data(Data {
                    units: true,
                    abilities: true,
                }))?
                .0,
        )?;
        Ok((map, data))
    }

    pub fn restart(&mut self) -> Result<()> {
        let restart = self
            .call(Call::Restart(()))?
            .1
            .restart
            .ok_or("missing restart response")?;
        if restart.error.is_some() || restart.need_hard_reset {
            return Err(
                format!("SC2 restart failed {:?} {}", restart.error, restart.details).into(),
            );
        }
        Ok(())
    }

    pub fn observe(&mut self) -> Result<World> {
        Ok(World::decode(&self.call(Call::Observe(()))?.0, self.owner)?)
    }

    pub fn advance(&mut self, count: u32) -> Result<()> {
        self.call(Call::Step(Step { count }))?
            .1
            .step
            .ok_or("no SC2 step response")?;
        Ok(())
    }

    /// Create units in a local debug game and require the debug acknowledgement.
    pub fn spawn(&mut self, units: &[Spawn]) -> Result<()> {
        self.call(spawn_call(units)?)?
            .1
            .debug
            .ok_or("no SC2 debug response")?;
        Ok(())
    }

    /// The runtime validates the action response and consumes it exactly once.
    pub fn send(&mut self, actions: &[Action]) -> Result<Vec<u8>> {
        self.id = self.next_id()?;
        self.client
            .exchange(encode_request(actions, Some(self.id))?)
    }

    pub fn close(self) -> Result<()> {
        self.client.close()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const REAPERS: Spawn = Spawn {
        kind: 49,
        owner: 2,
        x: 0.0,
        y: 7.5,
        count: 3,
    };

    #[test]
    fn join_options_request_raw_observation_and_scores() {
        let request = Request {
            id: 7,
            call: Some(Call::Join(Join {
                race: 3,
                options: Options {
                    raw: true,
                    score: true,
                },
            })),
        };
        // Python s2clientprotocol Request(join_game=...).SerializeToString().
        assert_eq!(
            request.encode_to_vec(),
            [18, 8, 8, 3, 26, 4, 8, 1, 16, 1, 136, 6, 7]
        );
    }

    #[test]
    fn spawn_request_matches_python_sc2_descriptor() {
        let request = Request {
            id: 7,
            call: Some(spawn_call(&[REAPERS]).unwrap()),
        };
        // Python s2clientprotocol Request(debug=...).SerializeToString().
        assert_eq!(
            request.encode_to_vec(),
            [
                162, 1, 22, 10, 20, 26, 18, 8, 49, 16, 2, 26, 10, 13, 0, 0, 0, 0, 21, 0, 0, 240,
                64, 32, 3, 136, 6, 7
            ],
        );
        assert!(
            Response::decode([162, 1, 0, 136, 6, 7].as_slice())
                .unwrap()
                .debug
                .is_some()
        );
        assert!(
            Response::decode([136, 6, 7].as_slice())
                .unwrap()
                .debug
                .is_none()
        );
    }

    #[test]
    fn rejects_invalid_spawn_batches() {
        assert!(spawn_call(&[]).is_err());
        for invalid in [
            Spawn { kind: 0, ..REAPERS },
            Spawn {
                owner: 0,
                ..REAPERS
            },
            Spawn {
                owner: u32::MAX,
                ..REAPERS
            },
            Spawn {
                x: f32::NAN,
                ..REAPERS
            },
            Spawn {
                count: 0,
                ..REAPERS
            },
        ] {
            assert!(spawn_call(&[REAPERS, invalid]).is_err());
        }
    }
}
