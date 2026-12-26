//! Local game lifecycle. SC2 protobuf tags follow s2clientprotocol/sc2api.proto.
use super::{Client, Result};
use crate::actions::{Action, ActionResult, encode_request};
use crate::world::{DecodeError, MapInfo, UnitData, World};
use prost::Message;
use std::collections::{HashMap, HashSet};
use std::str::FromStr;

#[derive(Message)]
struct Request {
    #[prost(uint32, required, tag = "97")]
    id: u32,
    #[prost(oneof = "Call", tags = "1,2,3,9,10,12,13,14,15,20")]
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
    #[prost(message, tag = "14")]
    Query(Query),
    #[prost(message, tag = "15")]
    SaveReplay(()),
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
    #[prost(message, optional, tag = "4")]
    server_ports: Option<PortSet>,
    #[prost(message, repeated, tag = "5")]
    client_ports: Vec<PortSet>,
    #[prost(int32, optional, tag = "6")]
    shared_port: Option<i32>,
}
#[derive(Message)]
struct PortSet {
    #[prost(int32, required, tag = "1")]
    game_port: i32,
    #[prost(int32, required, tag = "2")]
    base_port: i32,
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
    #[prost(bool, tag = "3")]
    upgrades: bool,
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
struct Query {
    #[prost(message, repeated, tag = "2")]
    abilities: Vec<AbilityRequest>,
    #[prost(message, repeated, tag = "1")]
    pathing: Vec<Pathing>,
    #[prost(message, repeated, tag = "3")]
    placements: Vec<Placement>,
    #[prost(bool, required, tag = "4")]
    ignore_resource_requirements: bool,
}
#[derive(Message)]
struct Pathing {
    // UnitTag is the selected RequestQueryPathing start arm.
    #[prost(uint64, required, tag = "2")]
    unit_tag: u64,
    #[prost(message, required, tag = "3")]
    end_pos: Point2D,
}
#[derive(Message)]
struct Placement {
    #[prost(int32, required, tag = "1")]
    ability: i32,
    #[prost(message, required, tag = "2")]
    position: Point2D,
    #[prost(uint64, required, tag = "3")]
    builder: u64,
}
#[derive(Message)]
struct Debug {
    #[prost(message, repeated, tag = "1")]
    commands: Vec<DebugCommand>,
}
#[derive(Message)]
struct DebugCommand {
    #[prost(oneof = "DebugAction", tags = "3,4,8")]
    action: Option<DebugAction>,
}
#[derive(prost::Oneof)]
enum DebugAction {
    #[prost(message, tag = "3")]
    Create(DebugCreateUnit),
    #[prost(message, tag = "4")]
    Kill(DebugKillUnit),
    #[prost(message, tag = "8")]
    UnitValue(DebugSetUnitValue),
}
#[derive(Message)]
struct DebugKillUnit {
    #[prost(uint64, repeated, packed = "false", tag = "1")]
    tags: Vec<u64>,
}
#[derive(Message)]
struct DebugSetUnitValue {
    #[prost(enumeration = "UnitValue", required, tag = "1")]
    kind: i32,
    #[prost(float, required, tag = "2")]
    value: f32,
    #[prost(uint64, required, tag = "3")]
    tag: u64,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, prost::Enumeration)]
enum UnitValue {
    Life = 2,
    Shields = 3,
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
    #[prost(enumeration = "GameStatus", optional, tag = "99")]
    status: Option<i32>,
    #[prost(message, optional, tag = "1")]
    create: Option<Created>,
    #[prost(message, optional, tag = "2")]
    join: Option<Joined>,
    #[prost(message, optional, tag = "3")]
    restart: Option<Restarted>,
    #[prost(message, optional, tag = "9")]
    roster: Option<Roster>,
    #[prost(message, optional, tag = "10")]
    observation: Option<ObservationResponse>,
    #[prost(message, optional, tag = "12")]
    step: Option<()>,
    #[prost(message, optional, tag = "14")]
    query: Option<QueryResponse>,
    #[prost(message, optional, tag = "15")]
    replay: Option<SavedReplay>,
    #[prost(message, optional, tag = "20")]
    debug: Option<()>,
}
// Omit PlayerInfo.race_actual. A Random opponent stays unknown at launch.
#[derive(Message)]
struct Roster {
    #[prost(message, repeated, tag = "3")]
    players: Vec<Participant>,
}

#[derive(Message)]
struct Participant {
    #[prost(uint32, tag = "1")]
    id: u32,
    #[prost(uint32, tag = "2")]
    kind: u32,
    #[prost(uint32, tag = "3")]
    requested: u32,
}

impl Roster {
    fn opponent(&self, owner: u32) -> Option<Sc2Race> {
        let mut playing = self.players.iter().filter(|p| matches!(p.kind, 1 | 2));
        let (a, b) = (playing.next()?, playing.next()?);
        if playing.next().is_some() || a.id == b.id || a.id == 0 || b.id == 0 {
            return None;
        }
        let other = if a.id == owner {
            b
        } else if b.id == owner {
            a
        } else {
            return None;
        };
        [
            Sc2Race::Terran,
            Sc2Race::Zerg,
            Sc2Race::Protoss,
            Sc2Race::Random,
        ]
        .into_iter()
        .find(|&race| race as u32 == other.requested)
    }
}

#[derive(Message)]
struct SavedReplay {
    #[prost(bytes = "vec", optional, tag = "1")]
    data: Option<Vec<u8>>,
}

fn replay_data(response: Response) -> Result<Vec<u8>> {
    response
        .replay
        .and_then(|replay| replay.data)
        .filter(|data| !data.is_empty())
        .ok_or_else(|| "missing or empty SC2 replay data".into())
}

#[derive(Message)]
struct ObservationResponse {
    #[prost(message, optional, tag = "3")]
    observation: Option<ObservationHeader>,
    #[prost(message, repeated, tag = "4")]
    results: Vec<WirePlayerResult>,
}

#[derive(Message)]
struct ObservationHeader {
    #[prost(uint32, optional, tag = "9")]
    tick: Option<u32>,
}

#[derive(Message)]
struct WirePlayerResult {
    #[prost(uint32, optional, tag = "1")]
    player_id: Option<u32>,
    #[prost(enumeration = "Outcome", optional, tag = "2")]
    outcome: Option<i32>,
}

#[derive(Message)]
struct AbilityRequest {
    #[prost(uint64, tag = "1")]
    unit_tag: u64,
}
#[derive(Message)]
struct Available {
    #[prost(int32, tag = "1")]
    id: i32,
}
#[derive(Message)]
struct Abilities {
    #[prost(message, repeated, tag = "1")]
    entries: Vec<Available>,
    #[prost(uint64, tag = "2")]
    tag: u64,
    #[prost(uint32, tag = "3")]
    kind: u32,
}
#[derive(Message)]
struct QueryResponse {
    #[prost(message, repeated, tag = "2")]
    abilities: Vec<Abilities>,
    #[prost(message, repeated, tag = "1")]
    pathing: Vec<PathingResult>,
    #[prost(message, repeated, tag = "3")]
    placements: Vec<PlacementResult>,
}
#[derive(Message)]
struct PathingResult {
    #[prost(float, optional, tag = "1")]
    distance: Option<f32>,
}
#[derive(Message)]
struct PlacementResult {
    #[prost(int32, optional, tag = "1")]
    result: Option<i32>,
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

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum Sc2Race {
    Terran = 1,
    Zerg = 2,
    Protoss = 3,
    Random = 4,
}

impl FromStr for Sc2Race {
    type Err = &'static str;

    fn from_str(value: &str) -> std::result::Result<Self, Self::Err> {
        match value {
            "Terran" => Ok(Self::Terran),
            "Zerg" => Ok(Self::Zerg),
            "Protoss" => Ok(Self::Protoss),
            "Random" => Ok(Self::Random),
            _ => Err("unknown SC2 race"),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, prost::Enumeration)]
#[repr(i32)]
pub enum Difficulty {
    VeryEasy = 1,
    Easy = 2,
    Medium = 3,
    MediumHard = 4,
    Hard = 5,
    Harder = 6,
    VeryHard = 7,
    CheatVision = 8,
    CheatMoney = 9,
    CheatInsane = 10,
}

impl FromStr for Difficulty {
    type Err = &'static str;

    fn from_str(value: &str) -> std::result::Result<Self, Self::Err> {
        let code = value
            .parse::<i32>()
            .map_err(|_| "SC2 difficulty must be 1 through 10")?;
        Self::try_from(code).map_err(|_| "SC2 difficulty must be 1 through 10")
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, prost::Enumeration)]
#[repr(i32)]
pub enum GameStatus {
    Launched = 1,
    InitGame = 2,
    InGame = 3,
    InReplay = 4,
    Ended = 5,
    Quit = 6,
    Unknown = 99,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, prost::Enumeration)]
#[repr(i32)]
pub enum Outcome {
    Victory = 1,
    Defeat = 2,
    Tie = 3,
    Undecided = 4,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize)]
pub struct PlayerResult {
    pub player_id: u32,
    pub outcome: Outcome,
}

#[derive(Debug)]
pub struct MatchEnd {
    pub player_id: u32,
    pub status: Option<GameStatus>,
    pub results: Vec<PlayerResult>,
    /// The terminal observation's game loop, if SC2 reports one.
    pub final_tick: Option<u32>,
    /// SC2 can send a terminal response without raw observation data.
    pub final_world: Option<Box<World>>,
}

impl MatchEnd {
    pub fn own_result(&self) -> Option<Outcome> {
        self.results
            .iter()
            .find(|result| result.player_id == self.player_id)
            .map(|result| result.outcome)
    }
}

#[derive(Debug)]
pub enum MatchObservation {
    Playing(Box<World>),
    Ended(MatchEnd),
}

pub struct LocalGame {
    client: Client,
    id: u32,
    owner: u32,
    opponent_requested: Option<Sc2Race>,
    computer_game: bool,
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
                action: Some(DebugAction::Create(DebugCreateUnit {
                    kind: unit.kind,
                    owner,
                    position: Point2D {
                        x: unit.x,
                        y: unit.y,
                    },
                    count: unit.count,
                })),
            })
        })
        .collect::<std::result::Result<Vec<_>, _>>()?;
    Ok(Call::Debug(Debug { commands }))
}

fn kill_call(tags: &[u64]) -> Result<Call> {
    if tags.is_empty() || tags.contains(&0) {
        return Err("SC2 debug kill requires nonzero unit tags".into());
    }
    Ok(Call::Debug(Debug {
        commands: vec![DebugCommand {
            action: Some(DebugAction::Kill(DebugKillUnit {
                tags: tags.to_vec(),
            })),
        }],
    }))
}

fn vitals_call(values: &[(u64, f32, f32)]) -> Result<Call> {
    if values.is_empty() {
        return Err("SC2 unit vital batch is empty".into());
    }
    let mut tags = HashSet::with_capacity(values.len());
    let mut commands = Vec::new();
    for &(tag, life, shield) in values {
        if tag == 0 || !life.is_finite() || life <= 0.0 || !shield.is_finite() || shield < 0.0 {
            return Err("invalid SC2 unit tag, life or shield".into());
        }
        if !tags.insert(tag) {
            return Err("duplicate SC2 unit tag in vital batch".into());
        }
        for (kind, value) in [(UnitValue::Life, life), (UnitValue::Shields, shield)] {
            commands.push(DebugCommand {
                action: Some(DebugAction::UnitValue(DebugSetUnitValue {
                    kind: kind as i32,
                    value,
                    tag,
                })),
            });
        }
    }
    Ok(Call::Debug(Debug { commands }))
}

fn ability_call(abilities: Vec<AbilityRequest>, ignore_resource_requirements: bool) -> Call {
    Call::Query(Query {
        abilities,
        ignore_resource_requirements,
        ..Default::default()
    })
}

fn ability_results(
    response: Response,
    mut requested: HashSet<u64>,
) -> Result<HashMap<u64, Vec<u32>>> {
    let query = response.query.ok_or("no SC2 query response")?;
    if query.abilities.len() != requested.len() {
        return Err(format!(
            "SC2 returned {} ability results, expected {}",
            query.abilities.len(),
            requested.len()
        )
        .into());
    }
    query
        .abilities
        .into_iter()
        .map(|reply| {
            if !requested.remove(&reply.tag) {
                return Err(
                    format!("unexpected or duplicate SC2 ability tag {}", reply.tag).into(),
                );
            }
            let ids = reply
                .entries
                .into_iter()
                .map(|entry| {
                    u32::try_from(entry.id)
                        .ok()
                        .filter(|&id| id > 0)
                        .ok_or_else(|| format!("invalid SC2 ability ID for tag {}", reply.tag))
                })
                .collect::<std::result::Result<Vec<_>, _>>()?;
            Ok((reply.tag, ids))
        })
        .collect()
}

fn placement_call(ability: u32, builder: u64, points: &[(f32, f32)]) -> Result<Call> {
    let ability = i32::try_from(ability)
        .ok()
        .filter(|&id| id > 0)
        .ok_or("invalid SC2 placement ability")?;
    if builder == 0
        || points
            .iter()
            .any(|&(x, y)| !x.is_finite() || !y.is_finite())
    {
        return Err("invalid SC2 placement builder or position".into());
    }
    Ok(Call::Query(Query {
        abilities: Vec::new(),
        pathing: Vec::new(),
        placements: points
            .iter()
            .map(|&(x, y)| Placement {
                ability,
                position: Point2D { x, y },
                builder,
            })
            .collect(),
        ignore_resource_requirements: true,
    }))
}

fn pathing_call(builder: u64, points: &[(f32, f32)]) -> Result<Call> {
    if builder == 0
        || points
            .iter()
            .any(|&(x, y)| !x.is_finite() || !y.is_finite() || x < 0.0 || y < 0.0)
    {
        return Err("invalid SC2 pathing builder or destination".into());
    }
    Ok(Call::Query(Query {
        abilities: Vec::new(),
        pathing: points
            .iter()
            .map(|&(x, y)| Pathing {
                unit_tag: builder,
                end_pos: Point2D { x, y },
            })
            .collect(),
        placements: Vec::new(),
        ignore_resource_requirements: true,
    }))
}

fn pathing_results(response: Response, count: usize) -> Result<Vec<f32>> {
    let query = response.query.ok_or("no SC2 query response")?;
    if query.pathing.len() != count {
        return Err(format!(
            "SC2 returned {} pathing results, expected {count}",
            query.pathing.len()
        )
        .into());
    }
    query
        .pathing
        .into_iter()
        .enumerate()
        .map(|(index, path)| {
            // A present proto2 reply can omit the optional zero distance.
            // That destination is unusable. A missing reply still fails above.
            let distance = path.distance.unwrap_or_default();
            if distance.is_finite() && distance >= 0. {
                Ok(distance)
            } else {
                Err(format!("invalid SC2 pathing distance {distance} at index {index}").into())
            }
        })
        .collect()
}

fn placement_results(response: Response, count: usize) -> Result<Vec<bool>> {
    let query = response.query.ok_or("no SC2 query response")?;
    if query.placements.len() != count {
        return Err(format!(
            "SC2 returned {} placement results, expected {count}",
            query.placements.len()
        )
        .into());
    }
    query
        .placements
        .into_iter()
        .enumerate()
        .map(|(index, placement)| {
            // The local protocol defines ActionResult values 1 through 214.
            let code = placement
                .result
                .filter(|code| (1..=214).contains(code))
                .ok_or_else(|| format!("invalid SC2 placement result at index {index}"))?;
            Ok(ActionResult(code).accepted())
        })
        .collect()
}

fn create_game(
    map: &str,
    race: Sc2Race,
    seed: u32,
    opponent_race: Sc2Race,
    difficulty: Difficulty,
) -> Create {
    Create {
        map: LocalMap {
            path: map.to_owned(),
        },
        players: vec![
            Player {
                kind: 1,
                race: race as u32,
                difficulty: None,
            },
            Player {
                kind: 2,
                race: opponent_race as u32,
                difficulty: Some(difficulty as u32),
            },
        ],
        seed,
    }
}

fn local_duel(map: &str, seed: u32, race: Sc2Race) -> Create {
    Create {
        map: LocalMap {
            path: map.to_owned(),
        },
        players: [race, Sc2Race::Random]
            .into_iter()
            .map(|race| Player {
                kind: 1,
                race: race as u32,
                difficulty: None,
            })
            .collect(),
        seed,
    }
}

fn local_join(race: Sc2Race) -> Join {
    Join {
        race: race as u32,
        options: Options {
            raw: true,
            score: true,
        },
        server_ports: None,
        client_ports: Vec::new(),
        shared_port: None,
    }
}

fn ladder_join(port: u16, start_port: u16, race: Sc2Race) -> Result<Join> {
    let last = start_port
        .checked_add(5)
        .ok_or("SC2 ladder port block overflows")?;
    if port == 0 || start_port == 0 || (start_port + 1..=last).contains(&port) {
        return Err("invalid or overlapping SC2 ladder ports".into());
    }
    // Same StartPort layout as compute-ladder-port-config in the Racket bot.
    let start = i32::from(start_port);
    Ok(Join {
        shared_port: Some(start + 1),
        server_ports: Some(PortSet {
            game_port: start + 2,
            base_port: start + 3,
        }),
        client_ports: vec![PortSet {
            game_port: start + 4,
            base_port: start + 5,
        }],
        ..local_join(race)
    })
}

fn match_observation(bytes: &[u8], response: Response, player_id: u32) -> Result<MatchObservation> {
    let status = response.status.map(GameStatus::try_from).transpose()?;
    let observation = response.observation;
    let ended = matches!(status, Some(GameStatus::Ended | GameStatus::Quit))
        || observation
            .as_ref()
            .is_some_and(|observation| !observation.results.is_empty());
    if !ended {
        return Ok(MatchObservation::Playing(Box::new(World::decode(
            bytes, player_id,
        )?)));
    }

    let mut results = Vec::new();
    let mut final_tick = None;
    if let Some(observation) = observation {
        final_tick = observation.observation.and_then(|header| header.tick);
        for result in observation.results {
            let id = result
                .player_id
                .filter(|&id| id != 0)
                .ok_or("invalid SC2 result player ID")?;
            let outcome = Outcome::try_from(result.outcome.ok_or("missing SC2 player outcome")?)?;
            if results
                .iter()
                .any(|prior: &PlayerResult| prior.player_id == id)
            {
                return Err("duplicate SC2 player result".into());
            }
            results.push(PlayerResult {
                player_id: id,
                outcome,
            });
        }
    }
    let final_world = match World::decode(bytes, player_id) {
        Ok(world) => Some(Box::new(world)),
        Err(DecodeError::Missing("observation" | "raw observation")) => None,
        Err(error) => return Err(error.into()),
    };
    Ok(MatchObservation::Ended(MatchEnd {
        player_id,
        status,
        results,
        final_tick,
        final_world,
    }))
}

impl LocalGame {
    pub fn start(port: u16, map: &str, race: &str, seed: u32) -> Result<Self> {
        Self::start_with_opponent(port, map, race, seed, Sc2Race::Random, Difficulty::VeryEasy)
    }

    pub fn start_with_opponent(
        port: u16,
        map: &str,
        race: &str,
        seed: u32,
        opponent_race: Sc2Race,
        difficulty: Difficulty,
    ) -> Result<Self> {
        let race: Sc2Race = race.parse()?;
        let mut game = Self::connect(port)?;
        game.create(create_game(map, race, seed, opponent_race, difficulty))?;
        game.join(local_join(race))?;
        game.computer_game = true;
        Ok(game)
    }

    /// Join a game created by the ladder host on the local SC2 API connection.
    pub fn join_ladder(port: u16, start_port: u16, race: &str) -> Result<Self> {
        let join = ladder_join(port, start_port, race.parse()?)?;
        let mut game = Self::connect(port)?;
        game.join(join)?;
        Ok(game)
    }

    /// Create a two-participant fixture and join as its host.
    pub fn host_duel(port: u16, start_port: u16, map: &str, seed: u32, race: &str) -> Result<Self> {
        let race = race.parse()?;
        let join = ladder_join(port, start_port, race)?;
        if map.trim().is_empty() || map.contains('\0') {
            return Err("invalid SC2 duel map path".into());
        }
        let mut game = Self::connect(port)?;
        game.create(local_duel(map, seed, race))?;
        eprintln!("mothman: duel created");
        game.join(join)?;
        Ok(game)
    }

    fn connect(port: u16) -> Result<Self> {
        Ok(Self {
            client: Client::connect(port).map_err(|e| format!("SC2 connect failed: {e}"))?,
            id: 0,
            owner: 0,
            opponent_requested: None,
            computer_game: false,
        })
    }

    fn create(&mut self, request: Create) -> Result<()> {
        let (_, response) = self.call(Call::Create(request))?;
        let created = response.create.ok_or("no SC2 create response")?;
        if let Some(code) = created.error {
            return Err(format!("SC2 create error {code} {}", created.details).into());
        }
        Ok(())
    }

    fn join(&mut self, request: Join) -> Result<()> {
        // The controller can hold both replies for up to 40 seconds while
        // the second player joins. Leave time for delivery past that boundary.
        // Send once and restore the gameplay limit even on a failed response.
        let stream = self.client.socket.get_ref();
        let previous = stream.read_timeout()?;
        stream.set_read_timeout(Some(std::time::Duration::from_secs(50)))?;
        let result = self.call(Call::Join(request));
        self.client.socket.get_ref().set_read_timeout(previous)?;
        let (_, response) = result?;
        let joined = response.join.ok_or("no SC2 join response")?;
        if joined.error.is_some() || joined.player == 0 {
            return Err(format!("SC2 join error {:?} {}", joined.error, joined.details).into());
        }
        self.owner = joined.player;
        Ok(())
    }

    fn exchange(&mut self, name: &str, request: Vec<u8>) -> Result<Vec<u8>> {
        let started = std::time::Instant::now();
        self.client.exchange(request).map_err(|e| {
            format!(
                "SC2 {name} #{} failed after {:.3}s: {e}",
                self.id,
                started.elapsed().as_secs_f64()
            )
            .into()
        })
    }

    fn call(&mut self, call: Call) -> Result<(Vec<u8>, Response)> {
        self.id = self.next_id()?;
        let name = match &call {
            Call::Create(_) => "CreateGame",
            Call::Join(_) => "JoinGame",
            Call::Restart(_) => "RestartGame",
            Call::Info(_) => "GameInfo",
            Call::Observe(_) => "Observation",
            Call::Step(_) => "Step",
            Call::Data(_) => "Data",
            Call::Query(_) => "Query",
            Call::SaveReplay(_) => "SaveReplay",
            Call::Debug(_) => "Debug",
        };
        let bytes = self.exchange(
            name,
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
        let (bytes, response) = self.call(Call::Info(()))?;
        let map = MapInfo::decode(&bytes)?;
        self.opponent_requested = response.roster.and_then(|r| r.opponent(self.owner));
        let data = UnitData::decode(
            &self
                .call(Call::Data(Data {
                    units: true,
                    abilities: true,
                    upgrades: false,
                }))?
                .0,
        )?;
        Ok((map, data))
    }

    pub fn upgrade(&mut self, id: u32) -> Result<crate::world::Upgrade> {
        let bytes = self
            .call(Call::Data(Data {
                units: false,
                abilities: false,
                upgrades: true,
            }))?
            .0;
        Ok(crate::world::Upgrade::decode(&bytes, id)?)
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

    pub fn opponent_requested(&self) -> Option<Sc2Race> {
        self.opponent_requested
    }

    pub fn player_id(&self) -> u32 {
        self.owner
    }

    /// Read a playing or terminal frame without requiring raw data after the game ends.
    pub fn observe_match(&mut self) -> Result<MatchObservation> {
        let (bytes, response) = self.call(Call::Observe(()))?;
        match_observation(&bytes, response, self.owner)
    }

    pub fn observe(&mut self) -> Result<World> {
        Ok(World::decode(&self.call(Call::Observe(()))?.0, self.owner)?)
    }

    /// Query currently usable ability IDs for each observed unit tag in one request.
    /// An empty ability list is a valid reply. Ignoring resource requirements
    /// leaves minerals, gas and supply to the caller's production ledger.
    pub fn available_abilities(
        &mut self,
        unit_tags: &[u64],
        ignore_resource_requirements: bool,
    ) -> Result<HashMap<u64, Vec<u32>>> {
        if unit_tags.is_empty() {
            return Ok(HashMap::new());
        }
        let requested: HashSet<_> = unit_tags.iter().copied().collect();
        if requested.len() != unit_tags.len() || requested.contains(&0) {
            return Err("SC2 ability queries require distinct nonzero unit tags".into());
        }
        let abilities = unit_tags
            .iter()
            .map(|&unit_tag| AbilityRequest { unit_tag })
            .collect();
        let (_, response) = self.call(ability_call(abilities, ignore_resource_requirements))?;
        ability_results(response, requested)
    }

    /// One resource-aware request for reloading combatants in this observation.
    #[cfg(feature = "formation")]
    pub fn ready_abilities(&mut self, world: &mut World, data: &UnitData) -> Result<()> {
        if world.enemies.is_empty() {
            return Ok(());
        }
        let abilities: Vec<_> = world
            .allies
            .values()
            .filter(|u| {
                !u.flying
                    && u.cooldown > 0.
                    && data
                        .units
                        .get(&u.kind)
                        .is_some_and(|k| k.movement_speed > 0. && k.ground_range > 0.)
            })
            .map(|u| AbilityRequest { unit_tag: u.tag })
            .collect();
        if abilities.is_empty() {
            return Ok(());
        }
        let (_, response) = self.call(ability_call(abilities, false))?;
        if let Some(q) = response.query {
            for reply in q.abilities {
                if let Some(unit) = world.allies.get_mut(&reply.tag)
                    && reply.kind == unit.kind
                {
                    unit.ready = Some(
                        reply
                            .entries
                            .iter()
                            .filter_map(|a| u32::try_from(a.id).ok())
                            .collect(),
                    );
                }
            }
        }
        Ok(())
    }

    pub fn advance(&mut self, count: u32) -> Result<()> {
        let response = self.call(Call::Step(Step { count }))?.1;
        if response.step.is_some()
            || matches!(
                response.status.and_then(|s| GameStatus::try_from(s).ok()),
                Some(GameStatus::Ended | GameStatus::Quit)
            )
        {
            return Ok(());
        }
        Err("no SC2 step response".into())
    }

    /// Create units in a local debug game and require the debug acknowledgement.
    pub fn spawn(&mut self, units: &[Spawn]) -> Result<()> {
        self.call(spawn_call(units)?)?
            .1
            .debug
            .ok_or("no SC2 debug response")?;
        Ok(())
    }

    /// Remove observed units in a local match started against the computer.
    pub fn kill_units(&mut self, tags: &[u64]) -> Result<()> {
        if !self.computer_game {
            return Err("SC2 debug kill requires a local computer game".into());
        }
        self.call(kill_call(tags)?)?
            .1
            .debug
            .ok_or("no SC2 debug response")?;
        Ok(())
    }

    /// Set life and shields by unit tag in a local debug game.
    pub fn set_vitals(&mut self, values: &[(u64, f32, f32)]) -> Result<()> {
        self.call(vitals_call(values)?)?
            .1
            .debug
            .ok_or("no SC2 debug response")?;
        Ok(())
    }

    /// Check candidate building locations in one query, in the same order as
    /// `points`. Resource affordability remains with the caller.
    pub fn placements(
        &mut self,
        ability: u32,
        builder: u64,
        points: &[(f32, f32)],
    ) -> Result<Vec<bool>> {
        if points.is_empty() {
            return Ok(Vec::new());
        }
        let (_, response) = self.call(placement_call(ability, builder, points)?)?;
        placement_results(response, points.len())
    }

    /// Query route distances from a unit to candidate points in input order.
    /// SC2 returns zero for a destination with no route.
    pub fn path_distances(&mut self, builder: u64, points: &[(f32, f32)]) -> Result<Vec<f32>> {
        let query = pathing_call(builder, points)?;
        if points.is_empty() {
            return Ok(Vec::new());
        }
        let (_, response) = self.call(query)?;
        pathing_results(response, points.len())
    }

    /// The runtime validates the action response and consumes it exactly once.
    pub fn send(&mut self, actions: &[Action]) -> Result<Vec<u8>> {
        self.id = self.next_id()?;
        self.exchange("Action", encode_request(actions, Some(self.id))?)
    }

    /// Retrieve SC2's replay bytes while the game connection remains open.
    pub fn save_replay(&mut self) -> Result<Vec<u8>> {
        replay_data(self.call(Call::SaveReplay(()))?.1)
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
    fn save_replay_protocol_preserves_payload_and_rejects_missing_data() {
        let request = Request {
            id: 7,
            call: Some(Call::SaveReplay(())),
        };
        assert_eq!(request.encode_to_vec(), [122, 0, 136, 6, 7]);

        let response = [122, 6, 10, 4, 0x4d, 0x50, 0, 0xff, 136, 6, 7];
        let response = Response::decode(response.as_slice()).unwrap();
        assert_eq!(replay_data(response).unwrap(), [0x4d, 0x50, 0, 0xff]);

        for missing in [&[][..], &[122, 0], &[122, 2, 10, 0]] {
            assert!(replay_data(Response::decode(missing).unwrap()).is_err());
        }
    }

    #[test]
    fn requested_race_ignores_hidden_random_draw_and_observers() {
        let bytes: &[u8] = &[
            74, 26, 26, 6, 8, 1, 16, 1, 24, 3, 26, 8, 8, 2, 16, 2, 24, 4, 32, 3, 26, 6, 8, 3, 16,
            3, 24, 2,
        ];
        let mut roster = Response::decode(bytes).unwrap().roster.unwrap();
        assert_eq!(roster.opponent(1), Some(Sc2Race::Random));
        assert_eq!(roster.opponent(2), Some(Sc2Race::Protoss));
        assert_eq!(roster.opponent(3), None);
        roster.players[2].kind = 1;
        assert_eq!(roster.opponent(1), None);
        roster.players.pop();
        roster.players[1].requested = 0;
        assert_eq!(roster.opponent(1), None);
        roster.players[1].id = 1;
        assert_eq!(roster.opponent(1), None);
    }

    #[test]
    fn local_opponent_configuration_matches_create_game_wire_fields() {
        assert_eq!("Protoss".parse(), Ok(Sc2Race::Protoss));
        assert_eq!(
            "Easy".parse::<Difficulty>(),
            Err("SC2 difficulty must be 1 through 10")
        );
        assert!("11".parse::<Difficulty>().is_err());
        for difficulty in 1..=10 {
            assert_eq!(
                difficulty.to_string().parse::<Difficulty>().unwrap() as i32,
                difficulty
            );
        }
        let request = Request {
            id: 7,
            call: Some(Call::Create(create_game(
                "x.SC2Map",
                Sc2Race::Protoss,
                21,
                Sc2Race::Zerg,
                Difficulty::MediumHard,
            ))),
        };
        // RequestCreateGame: participant Protoss, computer Zerg at difficulty 4.
        assert_eq!(
            request.encode_to_vec(),
            [
                10, 28, 10, 10, 10, 8, 120, 46, 83, 67, 50, 77, 97, 112, 26, 4, 8, 1, 16, 3, 26, 6,
                8, 2, 16, 2, 24, 4, 40, 21, 136, 6, 7,
            ]
        );
    }

    fn decode_frame(bytes: &[u8], player_id: u32) -> Result<MatchObservation> {
        match_observation(bytes, Response::decode(bytes)?, player_id)
    }

    #[test]
    fn match_observation_reads_results_when_terminal_raw_data_is_missing() {
        // game_loop=300, Victory for player 1, Defeat for player 2, status ended.
        let bytes = [
            82, 17, 26, 3, 72, 172, 2, 34, 4, 8, 1, 16, 1, 34, 4, 8, 2, 16, 2, 152, 6, 5,
        ];
        let MatchObservation::Ended(end) = decode_frame(&bytes, 2).unwrap() else {
            panic!("expected a terminal frame");
        };
        assert_eq!(end.player_id, 2);
        assert_eq!(end.status, Some(GameStatus::Ended));
        assert_eq!(end.results.len(), 2);
        assert_eq!(end.own_result(), Some(Outcome::Defeat));
        assert_eq!(end.final_tick, Some(300));
        assert!(end.final_world.is_none());
    }

    #[test]
    fn match_observation_preserves_raw_world_for_playing_or_ended_frames() {
        let mut bytes = [82, 6, 26, 4, 72, 12, 42, 0, 152, 6, 3];
        let MatchObservation::Playing(world) = decode_frame(&bytes, 1).unwrap() else {
            panic!("expected a playing frame");
        };
        assert_eq!(world.tick, 12);
        bytes[10] = 5;
        let MatchObservation::Ended(end) = decode_frame(&bytes, 1).unwrap() else {
            panic!("expected a terminal frame");
        };
        assert_eq!(end.final_world.as_ref().unwrap().tick, 12);
        assert_eq!(end.own_result(), None);
    }

    #[test]
    fn match_observation_handles_quit_without_observation_and_rejects_missing_live_data() {
        let MatchObservation::Ended(end) = decode_frame(&[152, 6, 6], 1).unwrap() else {
            panic!("expected a terminal frame");
        };
        assert_eq!(end.status, Some(GameStatus::Quit));
        assert_eq!(end.final_tick, None);
        assert!(end.final_world.is_none());
        assert!(decode_frame(&[152, 6, 3], 1).is_err());

        // A supplied player result is terminal evidence even if status is absent.
        let MatchObservation::Ended(end) = decode_frame(&[82, 6, 34, 4, 8, 1, 16, 3], 1).unwrap()
        else {
            panic!("expected a terminal frame");
        };
        assert_eq!(end.own_result(), Some(Outcome::Tie));
    }

    #[test]
    fn join_options_request_raw_observation_and_scores() {
        let request = Request {
            id: 7,
            call: Some(Call::Join(local_join(Sc2Race::Protoss))),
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
    fn kill_request_uses_the_sc2_debug_tag_list() {
        let request = Request {
            id: 7,
            call: Some(kill_call(&[7, 42]).unwrap()),
        };
        assert_eq!(
            request.encode_to_vec(),
            [162, 1, 8, 10, 6, 34, 4, 8, 7, 8, 42, 136, 6, 7]
        );
        assert!(kill_call(&[]).is_err());
        assert!(kill_call(&[42, 0]).is_err());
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

    #[test]
    fn vital_batch_matches_python_sc2_descriptor() {
        let request = Request {
            id: 7,
            call: Some(vitals_call(&[(0x1_2345_6789, 1169.5, 0.0), (8, 19.25, 37.5)]).unwrap()),
        };
        // Python s2clientprotocol Request(debug=...).SerializeToString().
        assert_eq!(
            request.encode_to_vec(),
            [
                162, 1, 60, 10, 15, 66, 13, 8, 2, 21, 0, 48, 146, 68, 24, 137, 207, 149, 154, 18,
                10, 15, 66, 13, 8, 3, 21, 0, 0, 0, 0, 24, 137, 207, 149, 154, 18, 10, 11, 66, 9, 8,
                2, 21, 0, 0, 154, 65, 24, 8, 10, 11, 66, 9, 8, 3, 21, 0, 0, 22, 66, 24, 8, 136, 6,
                7
            ],
        );
    }

    #[test]
    fn rejects_invalid_vital_batches() {
        let valid = (1, 10.0, 0.0);
        assert!(vitals_call(&[]).is_err());
        for invalid in [
            (0, 10.0, 0.0),
            (1, 20.0, 0.0),
            (2, 0.0, 0.0),
            (2, -1.0, 0.0),
            (2, f32::NAN, 0.0),
            (2, f32::INFINITY, 0.0),
            (2, 10.0, -1.0),
            (2, 10.0, f32::NAN),
            (2, 10.0, f32::INFINITY),
        ] {
            assert!(vitals_call(&[valid, invalid]).is_err(), "{invalid:?}");
        }
    }

    #[test]
    fn ability_batch_matches_python_sc2_descriptor() {
        let tags = [0x1_2345_6789, 17];
        for ignore in [false, true] {
            let request = Request {
                id: 7,
                call: Some(ability_call(
                    tags.into_iter()
                        .map(|unit_tag| AbilityRequest { unit_tag })
                        .collect(),
                    ignore,
                )),
            };
            // Python s2clientprotocol Request(query=...).SerializeToString().
            assert_eq!(
                request.encode_to_vec(),
                [
                    114,
                    14,
                    18,
                    6,
                    8,
                    137,
                    207,
                    149,
                    154,
                    18,
                    18,
                    2,
                    8,
                    17,
                    32,
                    u8::from(ignore),
                    136,
                    6,
                    7
                ],
            );
        }
        // Reverse reply order so the empty response is attributed by tag.
        let response = Response::decode(
            [
                114, 30, 18, 5, 16, 17, 24, 133, 1, 18, 21, 10, 5, 8, 133, 11, 16, 1, 10, 3, 8,
                240, 11, 16, 137, 207, 149, 154, 18, 24, 133, 1, 136, 6, 7,
            ]
            .as_slice(),
        )
        .unwrap();
        let abilities = ability_results(response, tags.into_iter().collect()).unwrap();
        assert_eq!(abilities[&tags[0]], [1413, 1520]);
        assert!(abilities[&tags[1]].is_empty());
    }

    #[test]
    fn rejects_missing_or_mismatched_ability_replies() {
        let reply = |rows: &[(u64, i32)]| Response {
            query: Some(QueryResponse {
                abilities: rows
                    .iter()
                    .map(|&(tag, id)| Abilities {
                        tag,
                        entries: vec![Available { id }],
                        ..Default::default()
                    })
                    .collect(),
                ..Default::default()
            }),
            ..Default::default()
        };
        let tags = HashSet::from([1, 2]);
        assert!(ability_results(Response::default(), tags.clone()).is_err());
        for rows in [
            &[(1, 1413)][..],
            &[(1, 1413), (1, 1413)],
            &[(1, 1413), (3, 1413)],
            &[(1, 1413), (2, -1)],
            &[(1, 1413), (2, 0)],
        ] {
            assert!(ability_results(reply(rows), tags.clone()).is_err());
        }
    }

    #[test]
    fn placement_batch_matches_python_sc2_descriptor() {
        let request = Request {
            id: 7,
            call: Some(placement_call(319, 0x1_2345_6789, &[(0.0, 6.5), (9.5, 0.0)]).unwrap()),
        };
        // Python s2clientprotocol Request(query=...).SerializeToString().
        assert_eq!(
            request.encode_to_vec(),
            [
                114, 48, 26, 21, 8, 191, 2, 18, 10, 13, 0, 0, 0, 0, 21, 0, 0, 208, 64, 24, 137,
                207, 149, 154, 18, 26, 21, 8, 191, 2, 18, 10, 13, 0, 0, 24, 65, 21, 0, 0, 0, 0, 24,
                137, 207, 149, 154, 18, 32, 1, 136, 6, 7,
            ],
        );
        let response =
            Response::decode([114, 8, 26, 2, 8, 1, 26, 2, 8, 44, 136, 6, 7].as_slice()).unwrap();
        assert_eq!(placement_results(response, 2).unwrap(), [true, false]);
    }

    #[test]
    fn rejects_invalid_placement_parameters() {
        for (ability, builder, point) in [
            (0, 1, (0.0, 0.0)),
            (u32::MAX, 1, (0.0, 0.0)),
            (319, 0, (0.0, 0.0)),
            (319, 1, (f32::NAN, 0.0)),
            (319, 1, (0.0, f32::INFINITY)),
        ] {
            assert!(placement_call(ability, builder, &[point]).is_err());
        }
    }

    #[test]
    fn rejects_missing_query_wrong_count_and_invalid_placement_results() {
        assert!(placement_results(Response::default(), 1).is_err());
        let reply = |result| Response {
            query: Some(QueryResponse {
                placements: vec![PlacementResult { result }],
                ..QueryResponse::default()
            }),
            ..Response::default()
        };
        assert!(placement_results(reply(Some(1)), 2).is_err());
        assert!(placement_results(reply(Some(1)), 0).is_err());
        for code in [None, Some(0), Some(215)] {
            assert!(placement_results(reply(code), 1).is_err());
        }
    }
    #[test]
    fn pathing_batch_matches_python_sc2_descriptor() {
        let request = Request {
            id: 7,
            call: Some(pathing_call(0x1_2345_6789, &[(0.0, 6.5), (9.5, 0.0)]).unwrap()),
        };
        // Python s2clientprotocol Request(query.pathing=[...]).SerializeToString().
        assert_eq!(
            request.encode_to_vec(),
            [
                114, 42, 10, 18, 16, 137, 207, 149, 154, 18, 26, 10, 13, 0, 0, 0, 0, 21, 0, 0, 208,
                64, 10, 18, 16, 137, 207, 149, 154, 18, 26, 10, 13, 0, 0, 24, 65, 21, 0, 0, 0, 0,
                32, 1, 136, 6, 7,
            ]
        );
        let response = Response::decode(
            [
                114, 14, 10, 5, 13, 0, 0, 0, 0, 10, 5, 13, 0, 0, 68, 65, 136, 6, 7,
            ]
            .as_slice(),
        )
        .unwrap();
        assert_eq!(pathing_results(response, 2).unwrap(), [0.0, 12.25]);
    }

    #[test]
    fn rejects_invalid_pathing_requests_and_responses() {
        for (builder, point) in [
            (0, (0.0, 1.0)),
            (1, (f32::NAN, 0.0)),
            (1, (0.0, f32::INFINITY)),
            (1, (0.0, -1.0)),
        ] {
            assert!(pathing_call(builder, &[point]).is_err());
        }
        assert!(pathing_results(Response::default(), 1).is_err());
        let reply = |distance| Response {
            query: Some(QueryResponse {
                pathing: vec![PathingResult { distance }],
                ..QueryResponse::default()
            }),
            ..Response::default()
        };
        assert!(pathing_results(reply(Some(0.0)), 0).is_err());
        assert!(pathing_results(reply(Some(0.0)), 2).is_err());
        assert_eq!(pathing_results(reply(None), 1).unwrap(), [0.0]);
        for distance in [Some(-0.1), Some(f32::NAN), Some(f32::INFINITY)] {
            assert!(pathing_results(reply(distance), 1).is_err());
        }
    }
    #[test]
    fn ladder_join_matches_python_and_project_port_convention() {
        let request = Request {
            id: 7,
            call: Some(Call::Join(
                ladder_join(25000, 25010, Sc2Race::Zerg).unwrap(),
            )),
        };
        // Python s2clientprotocol RequestJoinGame and PortSet encoding.
        assert_eq!(
            request.encode_to_vec(),
            [
                18, 32, 8, 2, 26, 4, 8, 1, 16, 1, 34, 8, 8, 180, 195, 1, 16, 181, 195, 1, 42, 8, 8,
                182, 195, 1, 16, 183, 195, 1, 48, 179, 195, 1, 136, 6, 7,
            ]
        );
        for (port, start) in [(0, 25010), (25000, 0), (25000, 65531)] {
            assert!(ladder_join(port, start, Sc2Race::Terran).is_err());
        }
        for port in 25011..=25015 {
            assert!(ladder_join(port, 25010, Sc2Race::Terran).is_err());
        }
        assert!(ladder_join(25001, 25010, Sc2Race::Terran).is_ok());
        assert!(ladder_join(25001, 65530, Sc2Race::Terran).is_ok());
    }

    #[test]
    fn duel_create_matches_python_two_participant_request() {
        let request = Request {
            id: 8,
            call: Some(Call::Create(local_duel("Arena.SC2Map", 123, Sc2Race::Zerg))),
        };
        assert_eq!(
            request.encode_to_vec(),
            [
                10, 30, 10, 14, 10, 12, 65, 114, 101, 110, 97, 46, 83, 67, 50, 77, 97, 112, 26, 4,
                8, 1, 16, 2, 26, 4, 8, 1, 16, 4, 40, 123, 136, 6, 8,
            ]
        );
    }
}
