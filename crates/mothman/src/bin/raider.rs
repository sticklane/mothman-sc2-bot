//! Scripted local guest for Reaper and Oracle raids, Liberator drills and entrenched fronts.
#[path = "matchplay/ladder.rs"]
mod ladder;

use mothman::{
    actions::{Action, ActionAck, Target},
    perception::{ORACLE, beam_active, enemy_visible, worker},
    transport::game::{LocalGame, MatchObservation, Spawn},
    world::{MapInfo, Unit, UnitData, World},
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{
    collections::{BTreeMap, BTreeSet},
    error::Error,
    fs::File,
};

const PULSAR_BEAM: u32 = 2375;
const REAPER: u32 = 49;
const BURROWED_LURKER: u32 = 503;
const ATTACK: u32 = 23;
const GATHER: u32 = 3666;
const STUDY_START: u32 = 4;
const OVERLORD: u32 = 893;
const BANELING: u32 = 9;

// Passenger type, capacity in that unit, point unload ability.
fn payload(ship: u32) -> Option<(u32, u32, u32)> {
    match ship {
        OVERLORD => Some((BANELING, 4, 1408)),
        54 => Some((48, 8, 396)), // Marines in a Medivac
        81 => Some((73, 4, 913)), // Zealots in a Warp Prism
        _ => None,
    }
}

#[derive(Debug, Deserialize, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Flight {
    Drop,
    Flyby,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
enum WorkerFocus {
    Combat,
    Worker,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Raid {
    home: [f32; 2],
    natural: [f32; 2],
    waves: Vec<Wave>,
    #[serde(default)]
    warp: Vec<(u32, f32, f32)>,
    focus: bool,
    #[serde(default)]
    worker_first: bool,
    worker_focus: Option<WorkerFocus>,
    #[serde(default)]
    worker_walk: Vec<WorkerWalk>,
    zone: Option<Zone>,
    front: Option<Vec<Wave>>,
    // Mobile front drills send each guest once toward the natural.
    #[serde(default)]
    advance: bool,
    // Move the first guest wave away without engaging. Later waves attack as usual.
    withdraw: Option<[f32; 2]>,
    // Commit to the visible town hall at the nominated expansion.
    #[serde(default)]
    attack_base: bool,
    // Redirect the surviving first wave and all later reinforcements to the main.
    breach_at: Option<u32>,
    // Each attacker commits to the closest visible nominated hall.
    #[serde(default)]
    additional_bases: Vec<[f32; 2]>,
    // For simultaneous raids, attack-move once to the nearest point.
    #[serde(default)]
    advance_points: Vec<[f32; 2]>,
    // During a front drill, retreat toward the second anchor between shots.
    #[serde(default)]
    kite: bool,
    flight: Option<Flight>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct WorkerWalk {
    spawn: u32,
    mineral: [f32; 2],
    approach: [f32; 2],
    cycles: Vec<(u32, u32)>,
    after_hit: Option<u32>,
}

impl WorkerWalk {
    fn valid(&self, limit: u32) -> bool {
        if let Some(duration) = self.after_hit {
            return self.cycles.is_empty()
                && duration > 0
                && duration % 4 == 0
                && self.spawn.saturating_add(4).saturating_add(duration) < limit;
        }
        !self.cycles.is_empty()
            && self.cycles.iter().all(|&(gather, attack)| {
                gather % 4 == 0 && attack % 4 == 0 && gather < attack && attack < limit
            })
            && self.cycles[0].0 > self.spawn.saturating_add(4)
            && self.cycles.windows(2).all(|pair| pair[0].1 < pair[1].0)
    }

    fn gather_target(&self, world: &World, data: &UnitData) -> Option<u64> {
        let [x, y] = self.mineral;
        world
            .neutral
            .values()
            .find(|u| {
                (x - u.x).hypot(y - u.y) < 0.25
                    && (u.mineral_contents > 0
                        || data
                            .units
                            .get(&u.kind)
                            .is_some_and(|kind| kind.has_minerals))
            })
            .map(|u| u.tag)
    }

    fn next_attack(
        &self,
        world: &World,
        actor: &Unit,
        previous_cooldown: f32,
        attack_at: Option<u32>,
        limit: u32,
    ) -> Option<u32> {
        if self.after_hit.is_none() {
            return self
                .cycles
                .iter()
                .find_map(|&(gather, attack)| (gather == world.tick).then_some(attack));
        }
        if attack_at.is_some() {
            return None;
        }
        self.resume_after_hit(world, actor, previous_cooldown, limit)
    }

    fn resume_after_hit(
        &self,
        world: &World,
        actor: &Unit,
        previous_cooldown: f32,
        limit: u32,
    ) -> Option<u32> {
        let duration = self.after_hit?;
        let resume = world.tick.checked_add(duration)?;
        (resume < limit
            && actor.cooldown > previous_cooldown
            && actor.orders.first().is_some_and(|order| {
                matches!(order.ability, ATTACK | 3674)
                    && order
                        .target_tag()
                        .and_then(|t| world.enemies.get(&t))
                        .is_some_and(|target| {
                            worker(target)
                                && enemy_visible(world, target)
                                && (actor.x - target.x).hypot(actor.y - target.y) <= 1.
                        })
            }))
        .then_some(resume)
    }

    fn attack_target(&self, world: &World, data: &UnitData) -> Option<u64> {
        let [x, y] = self.approach;
        let distance = |u: &Unit| (x - u.x).hypot(y - u.y);
        world
            .enemies
            .values()
            .filter(|u| {
                u.health > 0.
                    && !u.flying
                    && !u.hallucination
                    && enemy_visible(world, u)
                    && !world.dead_units.contains(&u.tag)
            })
            .filter(|u| {
                worker(u)
                    || (self.after_hit.is_none()
                        && distance(u) < 2.
                        && data.units.get(&u.kind).is_some_and(|kind| kind.structure))
            })
            .min_by(|a, b| distance(a).total_cmp(&distance(b)).then(a.tag.cmp(&b.tag)))
            .map(|u| u.tag)
    }
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Zone {
    tick: u32,
    release: u32,
    sentries: Option<u32>,
    #[serde(default)]
    orbital: bool,
    aircraft: [f32; 2],
    target: [f32; 2],
    tanks: [f32; 2],
}

impl Zone {
    fn order(&self, world: &World) -> Result<Option<Action>, &'static str> {
        let (kind, ability, target) = if world.tick == self.tick + 4 {
            let [x, y] = self.target;
            (689, 2558, Target::Point { x, y })
        } else if world.tick == self.release {
            (734, 2560, Target::None)
        } else {
            return Ok(None);
        };
        let mut aircraft = world.allies.values().filter(|u| u.kind == kind);
        let unit = aircraft
            .next()
            .ok_or("missing Liberator in expected mode")?;
        if aircraft.next().is_some() {
            return Err("ambiguous Liberator");
        }
        Ok(Some(Action::UnitCommand {
            ability,
            target,
            tags: vec![unit.tag],
            queue: false,
        }))
    }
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

impl Wave {
    fn valid(&self, limit: u32) -> bool {
        (1..=64).contains(&self.count)
            && (STUDY_START..limit).contains(&self.tick)
            && self.tick.is_multiple_of(4)
            && self.dx.is_finite()
            && self.dy.is_finite()
    }

    fn front_kind(&self) -> bool {
        if self.ally {
            // Turrets and Cannons reproduce occupied 2x2 footprints without adding supply.
            matches!(
                self.kind,
                18 | 35
                    | 59
                    | 84
                    | 86
                    | 104
                    | 498
                    | 500
                    | 692
                    | 45
                    | REAPER
                    | 107
                    | 105
                    | 110
                    | 129
                    | 48
                    | 74
                    | 73
                    | 83
                    | 33
                    | 23
                    | 66
            )
        } else {
            is_front_defender(self.kind)
        }
    }

    fn spawn(&self, home: [f32; 2], guest: u32) -> Spawn {
        Spawn {
            kind: self.kind,
            owner: if self.ally { 3 - guest } else { guest },
            x: home[0] + self.dx,
            y: home[1] + self.dy,
            count: self.count,
        }
    }
}

// Scouting evidence on a front with separate attack destinations.
// The guest observes these structures but only orders mobile attackers.
fn production_site(kind: u32) -> bool {
    matches!(kind, 62 | 67 | 72)
}

fn can_kite(kind: u32) -> bool {
    matches!(kind, 48 | REAPER | 53 | 74 | 110 | 496)
}

fn is_front_defender(kind: u32) -> bool {
    matches!(
        kind,
        ORACLE
            | 55 // Banshee, without cloak
            | 80 // Void Ray
            | 496 // Tempest
            | 79 // Carrier
            | 60 // Pylon
            | 62 | 67 | 72 // Production and tech buildings
            | 19 | 21 | 24 | 27 | 28 | 38 // Terran building screens
            | 134 // Lifted Orbital over impassable terrain
            | 45 | 104 // Worker harassing miners
            | 63 | 84 // Forge and Probe for construction drills
            | 66 // Photon Cannon
            | 1910 // Shield Battery
            | 86 | 126 // Hatchery and Queen
            | 98 // Spine Crawler
            | 137 // Burrowed Creep Tumor
            | BURROWED_LURKER
            | 32
            | REAPER
            | 688
            | 107
            | 109
            | BANELING
            | OVERLORD | 54 | 81
            | 105
            | 48
            | 51
            | 73
            | 74
            | 110
            | 53
    )
}

impl Raid {
    fn first_guest_tick(&self) -> Option<u32> {
        self.front
            .as_ref()?
            .iter()
            .filter(|w| !w.ally)
            .map(|w| w.tick)
            .min()
    }

    fn validate(&self, limit: u32, race: &str) -> Result<(), &'static str> {
        if self.worker_first && (!self.focus || self.front.is_some() || self.zone.is_some()) {
            return Err("worker priority requires a focused Reaper raid");
        }
        if self.withdraw.is_some()
            && (!self.advance
                || self.attack_base
                || self.focus
                || race != "Zerg"
                || self.first_guest_tick().is_none())
        {
            return Err("withdrawal requires a mobile ground front");
        }
        if self.kite
            && (self.advance
                || self.attack_base
                || self.focus
                || self.front.as_ref().is_none_or(|front| {
                    !front.iter().any(|w| !w.ally && can_kite(w.kind))
                        || front.iter().any(|w| {
                            !w.ally
                                && !can_kite(w.kind)
                                && !matches!(w.kind, 60 | 62 | 67 | 72 | 73 | 1910)
                        })
                }))
        {
            return Err("kiting requires a ranged defender");
        }
        if self.attack_base
            && (!self.advance || self.focus || self.front.is_none() || race != "Zerg")
        {
            return Err("base attack requires a mobile ground front");
        }
        if let Some(tick) = self.breach_at
            && (!self.attack_base
                || !self.additional_bases.is_empty()
                || !tick.is_multiple_of(4)
                || tick >= limit
                || self.first_guest_tick().is_none_or(|first| {
                    tick <= first.saturating_add(4)
                        || self
                            .spawn_waves()
                            .iter()
                            .any(|w| first < w.tick && w.tick <= tick)
                }))
        {
            return Err("breach requires one initial hall-attack wave before the breach loop");
        }
        if !self.additional_bases.is_empty() && !self.attack_base {
            return Err("extra bases require a town hall attack");
        }
        if !self.advance_points.is_empty()
            && (!self.advance
                || self.focus
                || self.front.is_none()
                || self.attack_base
                || self.withdraw.is_some()
                || race != "Zerg")
        {
            return Err("extra destinations require an advancing ground front");
        }
        if self.home == self.natural
            || !self
                .home
                .into_iter()
                .chain(self.natural)
                .chain(self.additional_bases.iter().flatten().copied())
                .chain(self.advance_points.iter().flatten().copied())
                .all(f32::is_finite)
        {
            return Err("invalid raid anchors");
        }
        let guest = |kind| self.spawn_waves().iter().any(|w| !w.ally && w.kind == kind);
        let guests = self.spawn_waves().iter().filter(|w| !w.ally);
        if self.worker_focus.is_some()
            && (race != "Zerg"
                || self.front.is_none()
                || !self.advance
                || self.focus
                || self.attack_base
                || self.withdraw.is_some()
                || self.flight.is_some()
                || !self.advance_points.is_empty()
                || !guests.clone().any(|w| matches!(w.kind, 45 | 84 | 104)))
        {
            return Err("worker focus requires an advancing worker group");
        }
        let mut walk_spawns = BTreeSet::new();
        if !self.worker_walk.is_empty()
            && (self.kite
                || !(self.focus || matches!(self.worker_focus, Some(WorkerFocus::Worker)))
                || !self.worker_walk.iter().all(|walk| {
                    walk_spawns.insert(walk.spawn)
                        && walk.valid(limit)
                        && guests
                            .clone()
                            .filter(|w| w.tick == walk.spawn)
                            .map(|w| (w.kind, w.count))
                            .eq([(104, 1)])
                }))
        {
            return Err(
                "worker walk requires distinct single-Drone arrivals in a worker focus raid",
            );
        }
        let mut ships = guests.clone().filter(|w| payload(w.kind).is_some());
        let ship = ships.next();
        if ship.is_some() != self.flight.is_some() {
            return Err("specify a flight for the transport");
        }
        if let Some(ship) = ship {
            let (passenger, capacity, _) = payload(ship.kind).unwrap();
            let mut cargo = guests.filter(|w| w.kind != 110 && payload(w.kind).is_none());
            let valid_payload = match cargo.next() {
                Some(c) => {
                    c.kind == passenger && ship.tick == c.tick && (1..=capacity).contains(&c.count)
                }
                None => self.flight == Some(Flight::Flyby),
            };
            if !self.advance
                || self.focus
                || self.attack_base
                || self.withdraw.is_some()
                || self.front.is_none()
                || race != "Zerg"
                || ship.count != 1
                || !valid_payload
                || ships.next().is_some()
                || cargo.next().is_some()
            {
                return Err("expected one transport with a compatible payload");
            }
        }
        let worker_raid = self.advance
            && self
                .spawn_waves()
                .iter()
                .filter(|w| !w.ally)
                .all(|w| matches!(w.kind, 45 | 84 | 104));
        if (guest(86) || guest(126))
            && (race != "Zerg" || self.front.is_none() || self.advance || self.kite || self.focus)
        {
            return Err("Hatcheries and Queens require a passive Zerg front");
        }
        // Advancing Probes can accompany combat units. A stationary Probe
        // still requires a complete construction drill.
        if (!self.warp.is_empty() || guest(63) || (guest(84) && !self.advance))
            && (self.front.is_none()
                || race != "Zerg"
                || self.advance
                || self.kite
                || self.focus
                || !guest(63)
                || !guest(84)
                || guest(66)
                || !(1..=64).contains(&self.warp.len())
                || self.warp.iter().any(|&(t, x, y)| {
                    t < STUDY_START
                        || !t.is_multiple_of(4)
                        || t.saturating_add(8) >= limit
                        || !x.is_finite()
                        || !y.is_finite()
                }))
        {
            return Err("invalid Cannon construction drill");
        }
        if let Some(front) = &self.front {
            let air_raid = front.iter().any(|w| !w.ally && w.kind == ORACLE);
            let required_race = if air_raid { "Protoss" } else { "Zerg" };
            if race != required_race
                || (air_raid && !self.advance)
                || front
                    .iter()
                    .any(|w| !w.ally && w.kind == ORACLE && w.tick.saturating_add(8) >= limit)
                || (self.focus
                    && !worker_raid
                    && (!air_raid || front.iter().any(|w| !w.ally && w.kind != ORACLE)))
                || (self.advance
                    && (!front.iter().any(|w| !w.ally && !production_site(w.kind))
                        || front.iter().any(|w| {
                            !w.ally
                                && (matches!(
                                    w.kind,
                                    32 | 60 | 66 | 1910 | 86 | 98 | 134 | 137 | BURROWED_LURKER
                                ) || (production_site(w.kind)
                                    && self.advance_points.is_empty())
                                    || w.tick.saturating_add(4) >= limit)
                        })))
                || self.zone.is_some()
                || !self.waves.is_empty()
                || !(1..=64).contains(&front.len())
                || front
                    .iter()
                    .any(|wave| !wave.front_kind() || !wave.valid(limit))
                || front.iter().map(|wave| wave.count).sum::<u32>() > 256
            {
                return Err("invalid entrenched front specification");
            }
            return Ok(());
        }
        if self.advance
            || race != "Terran"
            || (self.waves.is_empty() && self.zone.is_none())
            || self.zone.as_ref().is_some_and(|z| {
                z.sentries.is_some_and(|n| n > 3)
                    || z.tick < STUDY_START
                    || !z.tick.is_multiple_of(4)
                    || !z.release.is_multiple_of(4)
                    || z.release >= limit
                    || z.release.saturating_sub(z.tick) < 64
                    || z.aircraft
                        .into_iter()
                        .chain(z.target)
                        .chain(z.tanks)
                        .any(|x| !x.is_finite())
            })
            || self.waves.len() > 64
            || self
                .waves
                .iter()
                .any(|wave| wave.ally || wave.kind != REAPER || !wave.valid(limit))
            || self.waves.iter().map(|wave| wave.count).sum::<u32>() > 256
        {
            return Err("invalid Reaper raid specification");
        }
        Ok(())
    }

    fn validate_map(&self, map: &MapInfo, world: &World) -> Result<(), &'static str> {
        let (hall, missing, extra) = if self
            .spawn_waves()
            .iter()
            .any(|w| !w.ally && w.kind == ORACLE)
        {
            (
                59,
                "guest lacks an initial Nexus",
                "guest must start with one Nexus",
            )
        } else if self.front.is_some() {
            (
                86,
                "guest lacks an initial Hatchery",
                "guest must start with one Hatchery",
            )
        } else {
            (
                18,
                "guest lacks an initial Command Center",
                "guest must start with one Command Center",
            )
        };
        let mut halls = world.allies.values().filter(|unit| unit.kind == hall);
        let home = halls.next().ok_or(missing)?;
        if halls.next().is_some() {
            return Err(extra);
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
                .worker_walk
                .iter()
                .any(|walk| !inside(walk.mineral) || !inside(walk.approach))
            || self.warp.iter().any(|&(_, x, y)| !inside([x, y]))
            || self.withdraw.is_some_and(|point| !inside(point))
            || self.additional_bases.iter().any(|&p| !inside(p))
            || self.advance_points.iter().any(|&p| !inside(p))
            || self
                .zone
                .as_ref()
                .is_some_and(|z| !inside(z.aircraft) || !inside(z.target) || !inside(z.tanks))
            || self
                .spawn_waves()
                .iter()
                .any(|wave| !inside([self.home[0] + wave.dx, self.home[1] + wave.dy]))
        {
            return Err("raid destination or spawn outside map");
        }
        Ok(())
    }

    fn spawn_waves(&self) -> &[Wave] {
        self.front.as_deref().unwrap_or(&self.waves)
    }

    // Keep a visible worker selected until it dies or leaves vision.
    // This is the local opponent's choice, independent of the host bot.
    fn worker_target(actor: &Unit, world: &World) -> Option<Target> {
        if !worker(actor) && !beam_active(actor) {
            return None;
        }
        let current = actor.orders.first().and_then(|o| o.target_tag());
        let rank = |u: &Unit| {
            (
                current != Some(u.tag),
                (actor.x - u.x).hypot(actor.y - u.y),
                u.tag,
            )
        };
        world
            .enemies
            .values()
            .filter(|u| {
                worker(u)
                    && !u.flying
                    && !u.lifted()
                    && enemy_visible(world, u)
                    && !world.dead_units.contains(&u.tag)
            })
            .map(rank)
            .min_by(|a, b| a.0.cmp(&b.0).then(a.1.total_cmp(&b.1)).then(a.2.cmp(&b.2)))
            .map(|(_, _, tag)| Target::Unit(tag))
    }

    fn shared_worker_target(
        &self,
        focus: WorkerFocus,
        world: &World,
        data: &UnitData,
        previous: &Target,
    ) -> Option<Target> {
        let distance = |u: &Unit| (self.natural[0] - u.x).hypot(self.natural[1] - u.y);
        world
            .enemies
            .values()
            .filter(|u| {
                u.health > 0.
                    && !u.flying
                    && !u.lifted()
                    && !u.hallucination
                    && enemy_visible(world, u)
                    && !world.dead_units.contains(&u.tag)
                    && match focus {
                        WorkerFocus::Worker => worker(u),
                        WorkerFocus::Combat => {
                            !worker(u)
                                && data.units.get(&u.kind).is_some_and(|kind| {
                                    !kind.structure
                                        && kind.weapons.iter().any(|weapon| weapon.damage > 0.)
                                })
                        }
                    }
            })
            .min_by(|a, b| {
                let changed = |u: &Unit| *previous != Target::Unit(u.tag);
                changed(a)
                    .cmp(&changed(b))
                    .then(distance(a).total_cmp(&distance(b)))
                    .then(a.tag.cmp(&b.tag))
            })
            .map(|u| Target::Unit(u.tag))
    }

    fn target(&self, actor: &Unit, world: &World, range: f32) -> Option<Target> {
        if self.attack_base {
            let distance = |u: &Unit| (u.x - actor.x).hypot(u.y - actor.y);
            return world
                .enemies
                .values()
                .filter(|u| {
                    matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
                        && !u.flying
                        && u.health > 0.
                        && !u.hallucination
                        && std::iter::once(&self.natural)
                            .chain(&self.additional_bases)
                            .any(|&[x, y]| (u.x - x).hypot(u.y - y) <= 1.)
                        && enemy_visible(world, u)
                })
                .min_by(|a, b| distance(a).total_cmp(&distance(b)).then(a.tag.cmp(&b.tag)))
                .map(|u| Target::Unit(u.tag));
        }
        if self.focus && actor.kind != ORACLE && !worker(actor) {
            let target = world
                .enemies
                .values()
                .filter(|unit| !unit.flying && unit.health > 0.)
                .filter_map(|unit| {
                    let priority = match unit.kind {
                        60 if self.worker_first => 2,
                        _ if self.worker_first && worker(unit) => 0,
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
        let distance = |[x, y]: [f32; 2]| (actor.x - x).hypot(actor.y - y);
        let [x, y] = self
            .advance_points
            .iter()
            .copied()
            .fold(self.natural, |best, next| {
                if distance(next) < distance(best) {
                    next
                } else {
                    best
                }
            });
        (self.advance || actor.orders.is_empty()).then_some(Target::Point { x, y })
    }

    fn breach_target(
        &self,
        actor: &Unit,
        world: &World,
        tick: u32,
        previous: Option<&Target>,
    ) -> Option<Target> {
        if world.tick < tick {
            return if previous.is_none() {
                self.target(actor, world, 0.)
            } else {
                None
            };
        }
        let [x, y] = self.home;
        (world.tick == tick || previous.is_none()).then_some(Target::Point { x, y })
    }
}

#[derive(Default, Serialize)]
struct FlightLog {
    #[serde(skip)]
    unload: u32,
    ship: u64,
    board: u32,
    cargo: Vec<u64>,
    depart: u32,
    landed: Vec<(u32, u64, [f32; 2])>,
}

impl FlightLog {
    fn orders(
        &mut self,
        plan: &Flight,
        world: &World,
        actors: &[&Unit],
        [x, y]: [f32; 2],
        actions: &mut Vec<Action>,
    ) {
        let mut issue = |tag, ability, target| {
            actions.push(Action::UnitCommand {
                ability,
                target,
                tags: vec![tag],
                queue: false,
            })
        };
        if self.ship == 0 {
            if let Some(ship) = actors.iter().find(|u| payload(u.kind).is_some()) {
                let (passenger, _, unload) = payload(ship.kind).unwrap();
                self.unload = unload;
                self.ship = ship.tag;
                self.board = world.tick;
                for u in actors.iter().filter(|u| u.kind == passenger) {
                    self.cargo.push(u.tag);
                    issue(u.tag, 1, Target::Unit(self.ship));
                }
            }
        } else if self.depart == 0 {
            // A successful Smart acknowledgement is not proof of boarding.
            if self.cargo.is_empty()
                || world.passengers.get(&self.ship).is_some_and(|tags| {
                    tags.len() == self.cargo.len()
                        && self
                            .cargo
                            .iter()
                            .all(|t| tags.contains(t) && !world.allies.contains_key(t))
                })
            {
                self.depart = world.tick;
                let ability = match plan {
                    Flight::Drop => self.unload,
                    Flight::Flyby => 16,
                };
                issue(self.ship, ability, Target::Point { x, y });
            }
        } else {
            for &tag in &self.cargo {
                if let Some(u) = world.allies.get(&tag)
                    && !self.landed.iter().any(|&(_, actor, _)| actor == tag)
                {
                    self.landed.push((world.tick, tag, [u.x, u.y]));
                    issue(tag, ATTACK, Target::Point { x, y });
                }
            }
        }
    }
}

#[derive(Default, Serialize)]
struct Stats {
    #[serde(skip_serializing_if = "Option::is_none")]
    flight: Option<FlightLog>,
    worker_first: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    worker_focus: Option<WorkerFocus>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    worker_focus_targets: Vec<(u32, u64, u64, u32)>,
    // Request tick, spawn tick, actor, ability, target.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    worker_walk_orders: Vec<(u32, u32, u64, u32, u64)>,
    // Observation tick, actor, active ability, active target, displacement.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    worker_walk_observed: Vec<(u32, u64, u32, u64, f32)>,
    sentries: u32,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    zone_orders: Vec<u32>,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    beam_confirmed: BTreeMap<u64, u32>,
    focus: bool,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    worker_targets: Vec<(u32, u64, u64)>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    base_targets: Vec<(u32, u64, u64)>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    advance_targets: Vec<(u32, u64, [f32; 2])>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    kite_orders: Vec<(u32, u64, u32)>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    withdrawals: Vec<(u32, u64, [f32; 2])>,
    spawned: u32,
    issued: usize,
    observed: usize,
    observed_deaths: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    front_spawned: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    burrowed_frames: Option<u32>,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    batteries: BTreeMap<u64, Battery>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    warp_orders: Vec<(u32, u64, f32, f32)>,
}

#[derive(Default, Serialize)]
struct Battery {
    powered_frames: u32,
    energy_spent: f32,
    #[serde(skip)]
    last_energy: Option<f32>,
}

impl Battery {
    fn observe(&mut self, unit: &Unit) {
        if unit.powered {
            self.powered_frames += 1;
        }
        // Regeneration between observations makes this a lower bound.
        if let Some(previous) = self.last_energy.replace(unit.energy) {
            self.energy_spent += (previous - unit.energy).max(0.);
        }
    }
}

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<_> = std::env::args().skip(1).collect();
    let opts = ladder::parse(&args)?;
    if !matches!(opts.race.as_str(), "Terran" | "Zerg" | "Protoss")
        || opts.host.is_some()
        || !opts.gas
        || opts.support_tech
        || opts.research_stim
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
        || opts.blink_assault
        || opts.intercept_banelings
        || opts.pylon_only
        || opts.auto_opening
        || opts.twelve_pool
        || opts.batch_waves
        || opts.intercept
        || opts.study_start != Some(STUDY_START)
        || !args.iter().any(|arg| arg == "--loop-limit")
    {
        return Err("expected a local raid guest with gas, expansion and study from loop 4".into());
    }
    let raid: Raid = serde_json::from_reader(File::open("/raid.json")?)?;
    raid.validate(opts.limit, &opts.race)?;
    let front = raid.front.is_some();
    let mut game = LocalGame::join_ladder(opts.port, opts.start_port, &opts.race)?;
    let player = game.player_id();
    if !matches!(player, 1 | 2) {
        return Err("invalid guest player ID".into());
    }
    let (map, data) = game.load()?;
    let reaper_range = if front {
        None
    } else {
        let reaper = data.units.get(&REAPER).ok_or("missing Reaper game data")?;
        if reaper.structure || !reaper.ground_range.is_finite() || reaper.ground_range <= 0. {
            return Err("invalid Reaper ground weapon".into());
        }
        Some(reaper.ground_range)
    };
    let mut expected = 0u32;
    let mut stats = Stats {
        flight: raid.flight.as_ref().map(|_| FlightLog::default()),
        focus: raid.focus,
        worker_first: raid.worker_first,
        worker_focus: raid.worker_focus,
        front_spawned: front.then_some(0),
        burrowed_frames: front.then_some(0),
        ..Stats::default()
    };
    let mut seen = BTreeSet::new();
    let mut initial_units = BTreeSet::new();
    let mut dead = BTreeSet::new();
    let mut ordered = BTreeMap::new();
    let mut walkers = BTreeMap::new();
    let mut observe_walk = BTreeMap::<u64, (f32, f32)>::new();
    let mut walking_until = BTreeMap::<u64, u32>::new();
    let mut walk_cooldowns = BTreeMap::<u64, f32>::new();
    let mut toggled = BTreeSet::new();
    let mut breach_survivors = None;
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
            return Err(format!("clock {} error {:?}", world.tick, world.action_errors).into());
        }
        if world.tick == 0 {
            raid.validate_map(&map, &world)?;
            initial_units.extend(world.allies.keys().copied());
        }
        if !front {
            if world.tick == 0 {
                // Keep the otherwise passive guest alive through the last wave.
                // Siege mode prevents these defenders from joining the raid.
                let cc = world.allies.values().find(|u| u.kind == 18).unwrap();
                stats.sentries = raid
                    .zone
                    .as_ref()
                    .and_then(|zone| zone.sentries)
                    .unwrap_or(3);
                if stats.sentries > 0 {
                    game.spawn(&[Spawn {
                        kind: 32,
                        owner: player,
                        x: cc.x,
                        y: cc.y,
                        count: stats.sentries,
                    }])?;
                }
            } else if world.tick == 4
                && world.allies.values().filter(|u| u.kind == 32).count() != stats.sentries as usize
            {
                return Err("missing guest base defenders".into());
            }
        }
        let mut actors: Vec<_> = world
            .allies
            .values()
            .filter(|unit| {
                if front {
                    !initial_units.contains(&unit.tag)
                        && is_front_defender(unit.kind)
                        && (raid.warp.is_empty() || unit.kind != 66)
                } else {
                    unit.kind == REAPER
                }
            })
            .collect();
        for battery in actors.iter().filter(|u| u.kind == 1910) {
            stats
                .batteries
                .entry(battery.tag)
                .or_default()
                .observe(battery);
        }
        if let Some(frames) = stats.burrowed_frames.as_mut()
            && actors.iter().any(|unit| unit.kind == BURROWED_LURKER)
        {
            *frames += 1;
        }
        actors.sort_unstable_by_key(|unit| unit.tag);
        if raid.breach_at == Some(world.tick) {
            breach_survivors = Some(actors.iter().filter(|unit| unit.health > 0.).count());
        }
        for actor in &actors {
            if !seen.contains(&actor.tag)
                && let Some(walk) = raid
                    .worker_walk
                    .iter()
                    .find(|walk| walk.spawn + 4 == world.tick)
            {
                walkers.insert(actor.tag, walk);
            }
            if let Some((x, y)) = observe_walk.remove(&actor.tag) {
                let (ability, tag) = actor.orders.first().map_or((0, 0), |order| {
                    (order.ability, order.target_tag().unwrap_or(0))
                });
                stats.worker_walk_observed.push((
                    world.tick,
                    actor.tag,
                    ability,
                    tag,
                    (actor.x - x).hypot(actor.y - y),
                ));
            }
        }
        observe_walk.clear();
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
                "observed {} of {} spawned guest {} at loop {}",
                seen.len(),
                stats.spawned,
                if front { "defenders" } else { "Reapers" },
                world.tick
            )
            .into());
        }
        if world.tick == opts.limit {
            break ("Limit".to_owned(), world.tick);
        }
        let spawns: Vec<_> = raid
            .spawn_waves()
            .iter()
            .filter(|wave| wave.tick == world.tick)
            .map(|wave| wave.spawn(raid.home, player))
            .collect();
        if !spawns.is_empty() {
            game.spawn(&spawns)?;
            stats.spawned += spawns
                .iter()
                .filter(|spawn| spawn.owner == player)
                .map(|spawn| spawn.count)
                .sum::<u32>();
            if let Some(total) = stats.front_spawned.as_mut() {
                *total += spawns.iter().map(|spawn| spawn.count).sum::<u32>();
            }
        }
        for &(tick, x, y) in &raid.warp {
            if world.tick != tick {
                continue;
            }
            let probe = world
                .allies
                .values()
                .filter(|u| {
                    u.kind == 84
                        && !stats
                            .warp_orders
                            .iter()
                            .any(|&(t, tag, _, _)| t == tick && tag == u.tag)
                })
                .min_by(|a, b| {
                    (a.x - x)
                        .hypot(a.y - y)
                        .total_cmp(&(b.x - x).hypot(b.y - y))
                        .then(a.tag.cmp(&b.tag))
                })
                .ok_or("missing Probe")?;
            let orders = [Action::UnitCommand {
                ability: data
                    .units
                    .get(&66)
                    .ok_or("missing Photon Cannon data")?
                    .ability,
                tags: vec![probe.tag],
                target: Target::Point { x, y },
                queue: false,
            }];
            let id = game.next_id()?;
            let ack = ActionAck::decode(&game.send(&orders)?, Some(id), 1)?;
            if ack.results.iter().any(|r| !r.accepted()) {
                return Err(format!("build failure at {tick}: {:?}", ack.results).into());
            }
            stats.warp_orders.push((tick, probe.tag, x, y));
        }
        if front && !raid.advance && !raid.kite {
            game.advance(4)?;
            expected += 4;
            continue;
        };
        let mut actions = Vec::new();
        let mut commands = Vec::new();
        if let Some(zone) = &raid.zone {
            if world.tick == zone.tick {
                if zone.orbital {
                    let [x, y] = raid.home;
                    let dx = (map.width as f32 / 2. - x).signum() * 10.;
                    game.spawn(&[Spawn {
                        kind: 132,
                        owner: 3 - player,
                        x: x + dx,
                        y,
                        count: 1,
                    }])?;
                }
                game.spawn(&[
                    Spawn {
                        kind: 689,
                        owner: player,
                        x: zone.aircraft[0],
                        y: zone.aircraft[1],
                        count: 1,
                    },
                    Spawn {
                        kind: 33,
                        owner: 3 - player,
                        x: zone.tanks[0],
                        y: zone.tanks[1],
                        count: 3,
                    },
                ])?;
            }
            if let Some(order) = zone.order(&world)? {
                actions.push(order);
                stats.zone_orders.push(world.tick);
            }
        }
        if let (Some(plan), Some(log)) = (&raid.flight, &mut stats.flight) {
            let prior = actions.len();
            log.orders(plan, &world, &actors, raid.natural, &mut actions);
            stats.issued += actions.len() - prior;
        }
        let mut walking_orders = Vec::new();
        for actor in actors {
            if production_site(actor.kind) || (raid.flight.is_some() && actor.kind != 110) {
                continue;
            }
            if actor.health <= 0.
                || (((raid.attack_base && raid.breach_at.is_none())
                    || raid.withdraw.is_some()
                    || !raid.advance_points.is_empty())
                    && ordered.contains_key(&actor.tag))
            {
                continue;
            }
            if let Some(walk) = walkers.get(&actor.tag) {
                let attack_at = walking_until.get(&actor.tag).copied();
                let previous_cooldown = walk_cooldowns
                    .insert(actor.tag, actor.cooldown)
                    .unwrap_or(0.);
                if attack_at.is_some_and(|attack| world.tick < attack) {
                    continue;
                }
                let next_attack =
                    walk.next_attack(&world, actor, previous_cooldown, attack_at, opts.limit);
                let order = if let Some(resume) = next_attack {
                    walk.gather_target(&world, &data)
                        .map(|tag| (GATHER, tag, Some(resume)))
                } else if attack_at == Some(world.tick) {
                    walk.attack_target(&world, &data)
                        .map(|tag| (ATTACK, tag, None))
                } else {
                    None
                };
                if let Some((ability, tag, resume)) = order {
                    actions.push(Action::UnitCommand {
                        ability,
                        target: Target::Unit(tag),
                        tags: vec![actor.tag],
                        queue: false,
                    });
                    if let Some(resume) = resume {
                        walking_until.insert(actor.tag, resume);
                    } else {
                        ordered.insert(actor.tag, Target::Unit(tag));
                    }
                    walking_orders.push((world.tick, walk.spawn, actor.tag, ability, tag));
                    observe_walk.insert(actor.tag, (actor.x, actor.y));
                    continue;
                }
            }
            if let Some([x, y]) = raid.withdraw
                && raid.first_guest_tick() == Some(world.tick - 4)
            {
                let target = Target::Point { x, y };
                actions.push(Action::UnitCommand {
                    ability: 16,
                    target,
                    tags: vec![actor.tag],
                    queue: false,
                });
                commands.push((actor.tag, target));
                stats.withdrawals.push((world.tick, actor.tag, [x, y]));
                continue;
            }
            if raid.kite {
                // Static objectives and melee escorts use SC2's own targeting.
                if !can_kite(actor.kind) {
                    continue;
                }
                // Let auto-acquisition choose the first shot. After moving
                // during reload, stop to fire again if still pursued.
                let moving = ordered
                    .get(&actor.tag)
                    .is_some_and(|t| matches!(t, Target::Point { .. }));
                let retreat = actor.cooldown > 4.;
                if moving != retreat {
                    let [x, y] = raid.natural;
                    let (ability, target) = if retreat {
                        (16, Target::Point { x, y })
                    } else {
                        (4, Target::None)
                    };
                    actions.push(Action::UnitCommand {
                        ability,
                        target,
                        tags: vec![actor.tag],
                        queue: false,
                    });
                    commands.push((actor.tag, target));
                    stats.kite_orders.push((world.tick, actor.tag, ability));
                }
                continue;
            }
            // SC2 accepts a toggle before the weapon is active. Only issue the
            // attack-move once the guest has observed the actual buff.
            if actor.kind == ORACLE && !ordered.contains_key(&actor.tag) {
                if toggled.insert(actor.tag) {
                    actions.push(Action::UnitCommand {
                        ability: PULSAR_BEAM,
                        target: Target::None,
                        tags: vec![actor.tag],
                        queue: false,
                    });
                    continue;
                }
                if !beam_active(actor) {
                    continue;
                }
                stats.beam_confirmed.insert(actor.tag, world.tick);
            }
            let worker_focus = raid.worker_focus.filter(|_| worker(actor));
            let next =
                if let (Some(focus), Some(previous)) = (worker_focus, ordered.get(&actor.tag)) {
                    raid.shared_worker_target(focus, &world, &data, previous)
                } else if let Some(tick) = raid.breach_at {
                    raid.breach_target(actor, &world, tick, ordered.get(&actor.tag))
                } else if raid.focus
                    && (actor.kind == ORACLE || worker(actor))
                    && ordered.contains_key(&actor.tag)
                {
                    Raid::worker_target(actor, &world)
                } else {
                    raid.target(actor, &world, reaper_range.unwrap_or_default())
                };
            let Some(target) = next else {
                continue;
            };
            // A base assault needs one acknowledged order per attacker.
            // A focused worker raid also records an explicit selected target.
            // Auto-acquisition can precede that first order.
            if ordered.get(&actor.tag) == Some(&target)
                || (!raid.attack_base
                    && !(raid.focus && worker(actor))
                    && matches!(target, Target::Unit(tag) if actor.orders.first().is_some_and(|order| order.targets_unit(tag))))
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
                    "raid command rejected at loop {}: {:?}",
                    world.tick, ack.results
                )
                .into());
            }
            if raid.breach_at.is_some() || !raid.advance_points.is_empty() {
                for &(actor, target) in &commands {
                    if let Target::Point { x, y } = target {
                        stats.advance_targets.push((world.tick, actor, [x, y]));
                    }
                }
            }
            if raid.attack_base {
                for &(actor, target) in &commands {
                    if let Target::Unit(tag) = target {
                        stats.base_targets.push((world.tick, actor, tag));
                    }
                }
            }
            if raid.focus && raid.advance {
                for &(actor, target) in &commands {
                    if let Target::Unit(tag) = target {
                        stats.worker_targets.push((world.tick, actor, tag));
                    }
                }
            }
            if raid.worker_focus.is_some() {
                for &(actor, target) in &commands {
                    if let Target::Unit(tag) = target {
                        stats.worker_focus_targets.push((
                            world.tick,
                            actor,
                            tag,
                            world.enemies[&tag].kind,
                        ));
                    }
                }
            }
            stats.issued += commands.len() + walking_orders.len();
            stats.worker_walk_orders.extend(walking_orders);
            ordered.extend(commands);
        }
        game.advance(4)?;
        expected += 4;
    };
    stats.observed = seen.len();
    stats.observed_deaths = dead.len();
    let planned = raid.spawn_waves();
    let (base_orders, breach_orders) = if raid.breach_at.is_some() {
        let first = raid.first_guest_tick().unwrap();
        let initial = planned
            .iter()
            .filter(|w| !w.ally && w.tick == first)
            .map(|w| w.count as usize)
            .sum::<usize>();
        let later = planned
            .iter()
            .filter(|w| !w.ally && w.tick > first)
            .map(|w| w.count as usize)
            .sum::<usize>();
        (initial, breach_survivors.map(|survivors| survivors + later))
    } else {
        (stats.observed, Some(0))
    };
    if stats.spawned
        != planned
            .iter()
            .filter(|wave| !wave.ally)
            .map(|wave| wave.count)
            .sum::<u32>()
        || stats
            .front_spawned
            .is_some_and(|total| total != planned.iter().map(|wave| wave.count).sum::<u32>())
        || stats.observed != stats.spawned as usize
        || stats.warp_orders.len() != raid.warp.len()
        || (raid.attack_base && stats.base_targets.len() != base_orders)
        || (raid.breach_at.is_some() && breach_orders != Some(stats.advance_targets.len()))
        || (raid.kite && (stats.kite_orders.is_empty() || stats.kite_orders.len() != stats.issued))
        || (raid.advance
            && stats.issued
                != if raid.breach_at.is_some() {
                    base_orders + stats.advance_targets.len()
                } else {
                    planned
                        .iter()
                        .filter(|w| !w.ally && !production_site(w.kind))
                        .map(|w| w.count as usize)
                        .sum::<usize>()
                        + stats.worker_targets.len()
                        + stats.worker_focus_targets.len()
                        + stats.worker_walk_orders.len()
                        + stats.flight.as_ref().map_or(0, |f| f.landed.len())
                })
        || stats.flight.as_ref().is_some_and(|f| f.depart == 0)
        || (!raid.waves.is_empty() && stats.issued == 0)
        || (raid.zone.is_some() && stats.zone_orders.len() != 2)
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
    fn transport_flight_requires_matching_waves() {
        let mut raid: Raid = serde_json::from_value(json!({
            "home": [20, 20], "natural": [35, 30], "waves": [],
            "focus": false, "advance": true, "flight": "drop",
            "front": [
                {"kind": OVERLORD, "ally": false, "count": 1, "dx": 5, "dy": 4, "tick": 8},
                {"kind": BANELING, "ally": false, "count": 3, "dx": 6, "dy": 4, "tick": 8},
                {"kind": 110, "ally": false, "count": 3, "dx": 12, "dy": 2, "tick": 40}
            ]
        }))
        .unwrap();
        assert!(raid.validate(100, "Zerg").is_ok());
        for (ship_count, cargo_count, cargo_tick) in [(2, 3, 8), (1, 5, 8), (1, 3, 12)] {
            let front = raid.front.as_mut().unwrap();
            front[0].count = ship_count;
            front[1].count = cargo_count;
            front[1].tick = cargo_tick;
            assert!(raid.validate(100, "Zerg").is_err());
        }
        raid.front.as_mut().unwrap().remove(1);
        assert!(raid.validate(100, "Zerg").is_err());
        raid.flight = Some(Flight::Flyby);
        assert!(raid.validate(100, "Zerg").is_ok());
        raid.flight = None;
        assert!(raid.validate(100, "Zerg").is_err());
    }

    #[test]
    fn loaded_flight_waits_for_its_roster_and_orders_each_landing_once() {
        let mut world = World::default();
        for (tag, kind) in [(1, OVERLORD), (2, BANELING), (3, BANELING), (4, BANELING)] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    flying: kind == OVERLORD,
                    ..Unit::default()
                },
            );
        }
        let mut flight = FlightLog::default();
        let destination = Target::Point { x: 35., y: 30. };
        let observe = |flight: &mut FlightLog, world: &World| {
            let actors: Vec<_> = (1..=4).filter_map(|tag| world.allies.get(&tag)).collect();
            let mut actions = Vec::new();
            flight.orders(&Flight::Drop, world, &actors, [35., 30.], &mut actions);
            actions
        };
        let order = |tag, ability, target| Action::UnitCommand {
            ability,
            target,
            tags: vec![tag],
            queue: false,
        };

        world.tick = 12;
        assert_eq!(
            observe(&mut flight, &world),
            [2, 3, 4].map(|tag| order(tag, 1, Target::Unit(1)))
        );
        assert_eq!((flight.ship, flight.board), (1, 12));
        let mut first = world.allies.remove(&2).unwrap();
        world.tick = 16;
        world.passengers.insert(1, vec![2]);
        assert!(observe(&mut flight, &world).is_empty());

        world.tick = 20;
        let mut second = world.allies.remove(&3).unwrap();
        world.allies.remove(&4);
        world.passengers.insert(1, vec![2, 3, 8]);
        assert!(observe(&mut flight, &world).is_empty());
        assert_eq!(flight.depart, 0);

        world.tick = 24;
        world.passengers.insert(1, vec![4, 2, 3]);
        assert_eq!(observe(&mut flight, &world), [order(1, 1408, destination)]);
        assert_eq!(flight.depart, 24);
        assert!(observe(&mut flight, &world).is_empty());

        world.tick = 40;
        world.passengers.insert(1, vec![4, 3]);
        (first.x, first.y) = (34., 29.);
        world.allies.insert(2, first);
        assert_eq!(
            observe(&mut flight, &world),
            [order(2, ATTACK, destination)]
        );
        assert!(observe(&mut flight, &world).is_empty());

        world.tick = 44;
        world.passengers.insert(1, vec![4]);
        (second.x, second.y) = (35., 29.);
        world.allies.insert(3, second);
        assert_eq!(
            observe(&mut flight, &world),
            [order(3, ATTACK, destination)]
        );
        assert_eq!(flight.landed, [(40, 2, [34., 29.]), (44, 3, [35., 29.])]);
    }

    #[test]
    fn empty_flyby_issues_one_move() {
        let ship = Unit {
            tag: 1,
            kind: OVERLORD,
            flying: true,
            ..Unit::default()
        };
        let mut world = World {
            tick: 12,
            ..World::default()
        };
        let mut flight = FlightLog::default();
        let mut actions = Vec::new();
        flight.orders(&Flight::Flyby, &world, &[&ship], [35., 30.], &mut actions);
        assert!(actions.is_empty());
        world.tick = 16;
        flight.orders(&Flight::Flyby, &world, &[&ship], [35., 30.], &mut actions);
        assert_eq!(
            actions,
            [Action::UnitCommand {
                ability: 16,
                target: Target::Point { x: 35., y: 30. },
                tags: vec![1],
                queue: false,
            }]
        );
        actions.clear();
        world.tick = 20;
        flight.orders(&Flight::Flyby, &world, &[&ship], [35., 30.], &mut actions);
        assert!(actions.is_empty());
        assert!(flight.landed.is_empty());
    }

    #[test]
    fn advancing_probe_is_not_a_cannon_construction_drill() {
        let mut raid: Raid = serde_json::from_value(json!({
            "home": [20, 20], "natural": [30, 30], "waves": [],
            "focus": true, "advance": true,
            "front": [{"kind": 84, "ally": false, "count": 1, "dx": 5, "dy": 4, "tick": 8}]
        }))
        .unwrap();
        assert!(raid.validate(100, "Zerg").is_ok());
        raid.advance = false;
        raid.focus = false;
        assert_eq!(
            raid.validate(100, "Zerg"),
            Err("invalid Cannon construction drill")
        );
    }

    #[test]
    fn second_hall_and_queens_require_a_passive_zerg_front() {
        let mut raid: Raid = serde_json::from_value(json!({
          "home":[20,20],"natural":[30,30],"waves":[],"focus":false,
          "front":[{"kind":86,"ally":false,"count":1,"dx":10,"dy":10,"tick":8},
                   {"kind":126,"ally":false,"count":2,"dx":9,"dy":6,"tick":12}]
        }))
        .unwrap();
        assert!(raid.validate(100, "Zerg").is_ok());
        assert!(raid.validate(100, "Protoss").is_err());
        raid.advance = true;
        assert!(raid.validate(100, "Zerg").is_err());
        raid.front.as_mut().unwrap()[0].kind = 134;
        assert!(raid.validate(100, "Zerg").is_err());
        raid.advance = false;
        assert!(raid.validate(100, "Zerg").is_ok());
        raid.advance = true;
        raid.front.as_mut().unwrap()[0].kind = ORACLE;
        assert!(raid.validate(100, "Protoss").is_err());
    }

    #[test]
    fn construction_requires_a_static_front_with_real_builders() {
        let mut r: Raid = serde_json::from_value(json!({
          "home":[20,20],"natural":[30,30],"waves":[],"focus":false,
          "front":[{"kind":63,"ally":false,"count":1,"dx":4,"dy":3,"tick":8},
                   {"kind":84,"ally":false,"count":1,"dx":1,"dy":2,"tick":12}],
          "warp":[[16,22,23]]}))
        .unwrap();
        assert!(r.validate(100, "Zerg").is_ok());
        assert!(r.validate(24, "Zerg").is_err());
        r.advance = true;
        assert!(r.validate(100, "Zerg").is_err());
        r.advance = false;
        r.warp[0].0 = 17;
        assert!(r.validate(100, "Zerg").is_err());
        r.warp[0].0 = 16;
        r.front.as_mut().unwrap()[1].kind = 66;
        assert!(r.validate(100, "Zerg").is_err());
    }

    #[test]
    fn advancing_probes_need_no_warp_and_can_focus_ground_combat() {
        let mut raid: Raid = serde_json::from_value(json!({
            "home": [20, 20], "natural": [30, 30], "waves": [], "focus": false,
            "advance": true,
            "front": [
                {"kind": 84, "ally": false, "count": 3, "dx": 4, "dy": 3, "tick": 8},
                {"kind": 73, "ally": false, "count": 1, "dx": 1, "dy": 2, "tick": 12}
            ]
        }))
        .unwrap();
        assert!(raid.validate(100, "Zerg").is_ok());
        raid.worker_focus = Some(WorkerFocus::Combat);
        assert!(raid.validate(100, "Zerg").is_ok());
        raid.advance = false;
        assert!(raid.validate(100, "Zerg").is_err());
        raid.advance = true;
        raid.front.as_mut().unwrap().remove(1);
        raid.worker_focus = Some(WorkerFocus::Worker);
        assert!(raid.validate(100, "Zerg").is_ok());
        raid.front.as_mut().unwrap()[0].kind = 73;
        assert!(raid.validate(100, "Zerg").is_err());

        let mut world = World::default();
        for (tag, kind, x, flying) in [
            (1, 48, 35., false),
            (2, 45, 31., false),
            (3, 48, 33., false),
            (4, 48, 30., true),
            (5, 23, 30., false),
        ] {
            world.enemies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x,
                    y: 30.,
                    flying,
                    health: 25.,
                    ..Default::default()
                },
            );
        }
        let mut data = UnitData::default();
        for (kind, structure) in [(48, false), (23, true)] {
            data.units.insert(
                kind,
                mothman::world::UnitType {
                    structure,
                    weapons: vec![mothman::world::Weapon {
                        damage: 6.,
                        ..Default::default()
                    }],
                    ..Default::default()
                },
            );
        }
        assert_eq!(
            raid.shared_worker_target(WorkerFocus::Combat, &world, &data, &Target::None),
            Some(Target::Unit(3))
        );
        assert_eq!(
            raid.shared_worker_target(WorkerFocus::Combat, &world, &data, &Target::Unit(1)),
            Some(Target::Unit(1))
        );
        assert_eq!(
            raid.shared_worker_target(WorkerFocus::Worker, &world, &data, &Target::None),
            Some(Target::Unit(2))
        );
    }

    #[test]
    fn worker_walk_holds_a_real_mineral_target_until_the_next_attack() {
        let mut plan = WorkerWalk {
            spawn: 1620,
            mineral: [131., 159.5],
            approach: [124.5, 154.5],
            cycles: vec![(2016, 2028), (2040, 2052)],
            after_hit: None,
        };
        assert!(plan.valid(4032));
        plan.cycles.push((2048, 2060));
        assert!(!plan.valid(4032));
        plan.cycles.pop();

        let mut world = World {
            tick: 2016,
            ..World::default()
        };
        world.neutral.insert(
            1,
            Unit {
                tag: 1,
                x: 131.,
                y: 159.5,
                mineral_contents: 1,
                ..Unit::default()
            },
        );
        world.enemies.insert(
            2,
            Unit {
                tag: 2,
                kind: 84,
                x: 124.5,
                y: 154.5,
                health: 20.,
                ..Unit::default()
            },
        );
        let data = UnitData::default();
        assert_eq!(plan.gather_target(&world, &data), Some(1));
        world.tick = 2020;
        assert_eq!(
            plan.next_attack(&world, &Unit::default(), 0., Some(2028), 4032),
            None
        );
        world.tick = 2028;
        assert_eq!(plan.attack_target(&world, &data), Some(2));
    }

    #[test]
    fn worker_walk_after_hit_triggers_once_on_a_worker_attack_cooldown_rise() {
        let mut plan: WorkerWalk = serde_json::from_value(json!({
            "spawn": 16, "mineral": [12., 14.], "approach": [8., 14.],
            "cycles": [], "after_hit": 12,
        }))
        .unwrap();
        assert!(plan.valid(100));
        plan.cycles.push((40, 52));
        assert!(!plan.valid(100));
        plan.cycles.clear();
        for duration in [0, 5, 84] {
            plan.after_hit = Some(duration);
            assert!(!plan.valid(100));
        }
        plan.after_hit = Some(12);

        let mut world = World {
            tick: 44,
            ..Default::default()
        };
        let mut actor = Unit {
            x: 8.,
            y: 14.,
            cooldown: 18.,
            ..Default::default()
        };
        world.enemies.insert(
            2,
            Unit {
                tag: 2,
                kind: 84,
                x: 9.,
                y: 14.,
                health: 20.,
                ..Default::default()
            },
        );
        world.enemies.insert(
            3,
            Unit {
                tag: 3,
                kind: 60,
                x: 8.,
                y: 14.,
                health: 20.,
                ..Default::default()
            },
        );
        assert_eq!(plan.next_attack(&world, &actor, 0., None, 100), None);
        actor.orders.push(mothman::world::Order::unit(ATTACK, 3));
        assert_eq!(plan.next_attack(&world, &actor, 0., None, 100), None);
        actor.orders[0].target = mothman::world::OrderTarget::from_unit_raw(2);
        actor.x = 3.;
        assert_eq!(plan.next_attack(&world, &actor, 2., None, 100), None);
        actor.x = 8.;
        assert_eq!(plan.next_attack(&world, &actor, 18., None, 100), None);
        assert_eq!(plan.next_attack(&world, &actor, 20., None, 100), None);
        assert_eq!(plan.next_attack(&world, &actor, 2., None, 100), Some(56));
        assert_eq!(plan.next_attack(&world, &actor, 0., None, 56), None);
        assert_eq!(plan.next_attack(&world, &actor, 0., None, 100), Some(56));
        world.tick = 64;
        assert_eq!(plan.next_attack(&world, &actor, 0., Some(56), 100), None);
        assert_eq!(plan.attack_target(&world, &UnitData::default()), Some(2));
    }

    #[test]
    fn admits_only_own_reapers_on_live_step_boundaries() {
        let mut raid = Raid {
            worker_first: false,
            worker_focus: None,
            worker_walk: vec![],
            warp: vec![],
            attack_base: false,
            breach_at: None,
            additional_bases: vec![],
            advance_points: vec![],
            kite: false,
            flight: None,
            zone: None,
            front: None,
            advance: false,
            withdraw: None,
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
        assert!(raid.validate(12, "Terran").is_ok());
        assert!(raid.validate(8, "Terran").is_err());
        raid.waves[0].ally = true;
        assert!(raid.validate(12, "Terran").is_err());
        raid.waves[0].ally = false;
        raid.waves[0].kind = 48;
        assert!(raid.validate(12, "Terran").is_err());
    }
    #[test]
    fn raid_keeps_the_selected_worker_until_it_is_lost() {
        let mut world = World::default();
        let mut actor = Unit {
            kind: ORACLE,
            tag: 8,
            buffs: vec![mothman::perception::ORACLE_WEAPON],
            ..Default::default()
        };
        for (tag, kind) in [(1, 48), (2, 84), (3, 45), (4, 104)] {
            world.enemies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x: tag as f32,
                    health: 25.,
                    ..Default::default()
                },
            );
        }
        assert_eq!(Raid::worker_target(&actor, &world), Some(Target::Unit(2)));
        actor.orders.push(mothman::world::Order::unit(0, 4));
        assert_eq!(Raid::worker_target(&actor, &world), Some(Target::Unit(4)));
        world.dead_units.push(4);
        assert_eq!(Raid::worker_target(&actor, &world), Some(Target::Unit(2)));
        actor.buffs.clear();
        assert_eq!(Raid::worker_target(&actor, &world), None);
    }

    #[test]
    fn beam_needs_time_to_activate_before_the_attack() {
        let mut raid: Raid = serde_json::from_value(json!({
            "home":[5.,6.],"natural":[8.,10.],"focus":false,"advance":true,"waves":[],
            "front":[{"tick":4,"dx":2.,"dy":3.,"count":1,"kind":ORACLE,"ally":false}]
        }))
        .unwrap();
        assert!(raid.validate(16, "Protoss").is_ok());
        assert!(raid.validate(12, "Protoss").is_err());
        assert!(raid.validate(16, "Zerg").is_err());
        raid.advance = false;
        assert!(raid.validate(16, "Protoss").is_err());
    }

    #[test]
    fn validates_entrenched_front_and_resolves_spawn_owners() {
        let mut raid: Raid = serde_json::from_value(json!({
            "home": [20., 50.],
            "natural": [35., 45.],
            "waves": [],
            "focus": false,
            "front": [
                { "tick": 4, "dx": 3., "dy": -5., "count": 2, "kind": 503, "ally": false },
                { "tick": 8, "dx": 6., "dy": -2., "count": 1, "kind": 129, "ally": true },
                { "tick": 12, "dx": 6., "dy": -2., "count": 4, "kind": 105, "ally": true },
            ],
        }))
        .unwrap();

        assert!(raid.validate(16, "Zerg").is_ok());
        assert!(raid.validate(16, "Terran").is_err());
        assert!(raid.validate(12, "Zerg").is_err());
        raid.kite = true;
        assert!(raid.validate(16, "Zerg").is_err());
        raid.front.as_mut().unwrap()[0].kind = 496;
        assert!(raid.validate(16, "Zerg").is_ok());
        raid.front.as_mut().unwrap()[0].kind = 53;
        assert!(raid.validate(16, "Zerg").is_ok());
        raid.advance = true;
        assert!(raid.validate(16, "Zerg").is_err());
        raid.advance = false;
        raid.kite = false;
        raid.front.as_mut().unwrap()[0].kind = 503;
        for guest in [1, 2] {
            let defender = raid.spawn_waves()[0].spawn(raid.home, guest);
            let detector = raid.spawn_waves()[1].spawn(raid.home, guest);
            assert_eq!((defender.owner, defender.x, defender.y), (guest, 23., 45.));
            assert_eq!(
                (detector.owner, detector.x, detector.y),
                (3 - guest, 26., 48.)
            );
        }

        raid.focus = true;
        assert!(raid.validate(16, "Zerg").is_err());
        raid.focus = false;
        raid.front.as_mut().unwrap()[2].ally = false;
        assert!(raid.validate(16, "Zerg").is_ok());
        for kind in [23, 35, 498, 500, 692] {
            raid.front.as_mut().unwrap()[1].kind = kind;
            assert!(raid.validate(16, "Zerg").is_ok());
            raid.front.as_mut().unwrap()[1].ally = false;
            assert!(raid.validate(16, "Zerg").is_err());
            raid.front.as_mut().unwrap()[1].ally = true;
        }
        raid.front.as_mut().unwrap()[0].kind = 32;
        assert!(raid.validate(16, "Zerg").is_ok());
        raid.front.as_mut().unwrap()[1].kind = 129;
        raid.front.as_mut().unwrap()[1].ally = false;
        assert!(raid.validate(16, "Zerg").is_err());
    }

    #[test]
    fn battery_drain_ignores_regeneration_and_initial_charge() {
        let mut battery = Battery::default();
        for (energy, powered) in [(50., false), (51., true), (41., true), (42., false)] {
            battery.observe(&Unit {
                energy,
                powered,
                ..Unit::default()
            });
        }
        assert_eq!(battery.powered_frames, 2);
        assert_eq!(battery.energy_spent, 10.);
    }

    #[test]
    fn mobile_front_orders_even_an_auto_attacking_raider() {
        let mut raid: Raid = serde_json::from_value(json!({
            "home":[20.,20.], "natural":[23.,26.], "focus":false, "advance":true,
            "waves":[], "front":[
                {"tick":4,"dx":3.,"dy":6.,"kind":18,"count":1,"ally":true},
                {"tick":8,"dx":4.,"dy":5.,"kind":45,"count":7,"ally":true},
                {"tick":12,"dx":8.,"dy":7.,"kind":49,"count":6,"ally":false}
            ]
        }))
        .unwrap();
        assert!(raid.validate(20, "Zerg").is_ok());
        assert!(raid.validate(16, "Zerg").is_err());
        let actor = Unit {
            orders: vec![Default::default()],
            ..Unit::default()
        };
        assert_eq!(
            raid.target(&actor, &World::default(), 0.),
            Some(Target::Point { x: 23., y: 26. })
        );
        raid.advance_points.push([4., 6.]);
        assert!(raid.validate(20, "Zerg").is_ok());
        assert_eq!(
            raid.target(&actor, &World::default(), 0.),
            Some(Target::Point { x: 4., y: 6. })
        );
        let far = Unit {
            x: 23.,
            y: 25.,
            ..Default::default()
        };
        assert_eq!(
            raid.target(&far, &World::default(), 0.),
            Some(Target::Point { x: 23., y: 26. })
        );
        raid.withdraw = Some([2., 7.]);
        assert!(raid.validate(20, "Zerg").is_err());
        raid.advance_points.clear();
        assert_eq!(raid.first_guest_tick(), Some(12));
        assert!(raid.validate(20, "Zerg").is_ok());
        raid.attack_base = true;
        assert!(raid.validate(20, "Zerg").is_err());
        raid.attack_base = false;
        raid.advance = false;
        assert!(raid.validate(20, "Zerg").is_err());
        raid.advance = true;
        raid.withdraw = None;
        raid.front.as_mut().unwrap()[2].kind = 9;
        assert!(raid.validate(20, "Zerg").is_ok());
        for kind in [32, 60, 62, 66, 67, 72, 98, 137, 1910] {
            raid.front.as_mut().unwrap()[2].kind = kind;
            raid.advance = true;
            assert!(raid.validate(20, "Zerg").is_err());
            raid.advance = false;
            assert!(raid.validate(20, "Zerg").is_ok());
        }
    }

    #[test]
    fn mixed_front_only_kites_with_a_ranged_defender() {
        let mut raid: Raid = serde_json::from_value(json!({
            "home":[20.,20.], "natural":[23.,26.], "waves":[], "focus":false, "kite":true,
            "front":[
                {"tick":4,"dx":8.,"dy":7.,"kind":67,"count":1,"ally":false},
                {"tick":4,"dx":6.,"dy":4.,"kind":73,"count":3,"ally":false},
                {"tick":8,"dx":7.,"dy":6.,"kind":496,"count":1,"ally":false}
            ]
        }))
        .unwrap();
        assert!(raid.validate(20, "Zerg").is_ok());
        raid.front.as_mut().unwrap().pop();
        assert!(raid.validate(20, "Zerg").is_err());
    }

    #[test]
    fn stationary_tech_can_accompany_separate_advances_but_cannot_advance() {
        let mut raid: Raid = serde_json::from_value(json!({
            "home":[20.,20.], "natural":[23.,26.], "waves":[], "advance":true,"focus":false,
            "advance_points":[[80.,90.]],
            "front":[
                {"tick":4,"dx":60.,"dy":70.,"kind":67,"count":1,"ally":false},
                {"tick":8,"dx":7.,"dy":6.,"kind":80,"count":1,"ally":false}
            ]
        }))
        .unwrap();
        assert!(raid.validate(20, "Zerg").is_ok());
        raid.front.as_mut().unwrap().pop();
        assert!(raid.validate(20, "Zerg").is_err());
    }

    #[test]
    fn base_attack_needs_the_specified_grounded_hall() {
        let mut raid: Raid = serde_json::from_value(json!({
            "home":[20.,20.], "natural":[23.,26.], "focus":false,
            "advance":true, "attack_base":true, "waves":[],
            "front":[{"tick":12,"dx":8.,"dy":7.,"kind":105,"count":6,"ally":false}]
        }))
        .unwrap();
        assert!(raid.validate(24, "Zerg").is_ok());
        let mut world = World::default();
        let actor = Unit::default();
        for (tag, kind, x) in [(1, 45, 23.), (2, 18, 20.), (3, 18, 23.)] {
            world.enemies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x,
                    y: 26.,
                    health: 200.,
                    progress: 0.6,
                    ..Unit::default()
                },
            );
        }
        assert_eq!(raid.target(&actor, &world, 0.), Some(Target::Unit(3)));
        raid.additional_bases.push([20., 26.]);
        assert_eq!(raid.target(&actor, &world, 0.), Some(Target::Unit(2)));
        let near = Unit {
            x: 24.,
            y: 26.,
            ..Default::default()
        };
        assert_eq!(raid.target(&near, &world, 0.), Some(Target::Unit(3)));
        world.enemies.get_mut(&3).unwrap().flying = true;
        assert_eq!(raid.target(&near, &world, 0.), Some(Target::Unit(2)));
        raid.attack_base = false;
        assert!(raid.validate(24, "Zerg").is_err());
        raid.attack_base = true;
        raid.additional_bases.clear();
        assert_eq!(raid.target(&actor, &world, 0.), None);
        raid.advance = false;
        assert!(raid.validate(24, "Zerg").is_err());
    }

    #[test]
    fn breach_requires_an_initial_wave_and_a_clear_switch_loop() {
        let mut raid: Raid = serde_json::from_value(json!({
            "home":[20.,20.], "natural":[23.,26.], "focus":false,
            "advance":true, "attack_base":true, "breach_at":24, "waves":[],
            "front":[
                {"tick":12,"dx":8.,"dy":7.,"kind":104,"count":12,"ally":false},
                {"tick":28,"dx":4.,"dy":7.,"kind":105,"count":6,"ally":false}
            ]
        }))
        .unwrap();
        assert!(raid.validate(36, "Zerg").is_ok());
        raid.attack_base = false;
        assert!(raid.validate(36, "Zerg").is_err());
        raid.attack_base = true;
        raid.advance = false;
        assert!(raid.validate(36, "Zerg").is_err());
        raid.advance = true;
        for tick in [0, 12, 16, 23, 28, 36] {
            raid.breach_at = Some(tick);
            assert!(raid.validate(36, "Zerg").is_err(), "breach loop {tick}");
        }
        raid.breach_at = Some(24);
        let later = &mut raid.front.as_mut().unwrap()[1].tick;
        *later = 24;
        assert!(raid.validate(36, "Zerg").is_err());
        raid.front.as_mut().unwrap()[1].tick = 20;
        assert!(raid.validate(36, "Zerg").is_err());
        raid.front.as_mut().unwrap()[1].tick = 12;
        assert!(raid.validate(36, "Zerg").is_ok());
        raid.additional_bases.push([12., 26.]);
        assert!(raid.validate(36, "Zerg").is_err());
    }

    #[test]
    fn breach_orders_switch_hall_attackers_and_route_new_arrivals_once() {
        let raid: Raid = serde_json::from_value(json!({
            "home":[20.,20.], "natural":[23.,26.], "focus":false,
            "advance":true, "attack_base":true, "breach_at":24, "waves":[],
            "front":[{"tick":12,"dx":8.,"dy":7.,"kind":104,"count":12,"ally":false}]
        }))
        .unwrap();
        let mut world = World {
            tick: 16,
            ..World::default()
        };
        let actor = Unit::default();
        let hall = Target::Unit(1);
        let main = Target::Point { x: 20., y: 20. };
        assert_eq!(raid.breach_target(&actor, &world, 24, None), None);
        world.enemies.insert(
            1,
            Unit {
                tag: 1,
                kind: 86,
                x: 23.,
                y: 26.,
                health: 200.,
                ..Unit::default()
            },
        );
        assert_eq!(raid.breach_target(&actor, &world, 24, None), Some(hall));
        assert_eq!(raid.breach_target(&actor, &world, 24, Some(&hall)), None);
        world.tick = 24;
        assert_eq!(
            raid.breach_target(&actor, &world, 24, Some(&hall)),
            Some(main)
        );
        world.tick = 28;
        assert_eq!(raid.breach_target(&actor, &world, 24, Some(&main)), None);
        assert_eq!(raid.breach_target(&actor, &world, 24, None), Some(main));
    }

    #[test]
    fn front_stats_include_zero_counts_without_changing_legacy_json() {
        let legacy = serde_json::to_value(Stats::default()).unwrap();
        assert!(legacy.get("front_spawned").is_none());
        assert!(legacy.get("burrowed_frames").is_none());
        let front = serde_json::to_value(Stats {
            front_spawned: Some(0),
            burrowed_frames: Some(0),
            ..Stats::default()
        })
        .unwrap();
        assert_eq!(front["front_spawned"], 0);
        assert_eq!(front["burrowed_frames"], 0);
        assert_eq!(front["issued"], 0);
        assert_eq!(front["focus"], false);
    }

    #[test]
    fn chooses_visible_reachable_structures_before_workers() {
        let mut raid = Raid {
            worker_first: false,
            worker_focus: None,
            worker_walk: vec![],
            warp: vec![],
            attack_base: false,
            breach_at: None,
            additional_bases: vec![],
            advance_points: vec![],
            kite: false,
            flight: None,
            zone: None,
            front: None,
            advance: false,
            withdraw: None,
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
        raid.worker_first = true;
        assert_eq!(raid.target(&actor, &world, 5.), Some(Target::Unit(1)));
        world.enemies.get_mut(&1).unwrap().kind = 45;
        assert_eq!(raid.target(&actor, &world, 5.), Some(Target::Unit(1)));
        raid.worker_first = false;
        world.enemies.remove(&4);
        assert_eq!(raid.target(&actor, &world, 5.), Some(Target::Unit(2)));
        raid.focus = false;
        assert_eq!(
            raid.target(&actor, &world, 5.),
            Some(Target::Point { x: 35., y: 35. })
        );
    }
}
