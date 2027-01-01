//! Route newly trained ground units out of crowded production areas.
use mothman::{
    actions::{Action, Target},
    arbitration::Intent,
    scheduler::Candidate,
    world::{MapInfo, Unit, UnitData, Wall, World},
};
use std::{
    collections::{BTreeMap, BTreeSet},
    num::NonZeroU32,
};

const RALLY: u32 = 3673;
const RALLY_UNITS_HATCH: u32 = 3673;
const BARRACKS: u32 = 21;
const FACTORY: u32 = 27;
const STARPORT: u32 = 28;
const LOWERED_DEPOT: u32 = 47;
const GATEWAY: u32 = 62;
const STARGATE: u32 = 67;
const ROBOTICS_FACILITY: u32 = 71;
const EGG: u32 = 103;
const DRONE_TRAIN_ABILITY: u32 = 1342;
const OVERLORD_TRAIN_ABILITY: u32 = 1344;
const MIN_DYNAMIC_RALLY_TICK: u32 = 6720;
const DYNAMIC_RALLY_COOLDOWN_LOOPS: u32 = 48;
const EXIT_DEDUP_DIST: f32 = 2.5;
const FACES: [(f32, f32); 4] = [(1., 0.), (0., 1.), (-1., 0.), (0., -1.)];
// Leave room for a large ground unit next to a three-tile building.
const CLEARANCE: f32 = 0.75;
const EXIT: f32 = 1.5 + CLEARANCE;

#[derive(Default)]
pub struct Rallies(BTreeMap<u64, (Target, u32)>);

fn exit(u: &Unit, blockers: &[&Unit], map: &MapInfo, wall: Option<&Wall>) -> Option<Target> {
    let center = match wall {
        Some(wall) => *wall.passage.last()?,
        None => (map.width as f32 / 2., map.height as f32 / 2.),
    };
    let open = |x: f32, y: f32| {
        map.pathable(x, y)
            && wall.is_none_or(|wall| {
                wall.supply.iter().all(|&(a, b)| {
                    (x - a).abs() >= 1. + CLEARANCE || (y - b).abs() >= 1. + CLEARANCE
                })
            })
            && !blockers
                .iter()
                .any(|v| v.tag != u.tag && (v.x - x).hypot(v.y - y) < v.radius + CLEARANCE)
    };
    // Barracks default to the south face. Leave a clear exit alone.
    // Count both future doors even while the Depots are down or unbuilt.
    let clear = if wall.is_some() {
        open(u.x, u.y - EXIT)
    } else {
        FACES
            .into_iter()
            .all(|(dx, dy)| open(u.x + dx * EXIT, u.y + dy * EXIT))
    };
    if clear {
        return None;
    }
    FACES
        .into_iter()
        .filter(|&(dx, dy)| wall.is_none() || dx * (center.0 - u.x) + dy * (center.1 - u.y) > 0.)
        .filter(|&(dx, dy)| {
            [EXIT, 3., 4., 5.]
                .into_iter()
                .all(|r| open(u.x + dx * r, u.y + dy * r))
        })
        .map(|(dx, dy)| (u.x + dx * EXIT, u.y + dy * EXIT))
        .min_by(|&(x, y), &(a, b)| {
            (x - center.0)
                .hypot(y - center.1)
                .total_cmp(&(a - center.0).hypot(b - center.1))
        })
        .map(|(x, y)| Target::Point { x, y })
}

impl Rallies {
    /// Propose constrained-exit rallies for crowded/wall production buildings and return
    /// the set of all completed buildings whose exit is constrained (even if momentarily idle)
    /// so `propose_dynamic_hub` never ping-pongs their rally point back and forth.
    pub fn propose(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        external: &mut Vec<Candidate>,
    ) -> BTreeSet<u64> {
        let mut constrained = BTreeSet::new();
        let wall_at = |u: &Unit| {
            world
                .wall
                .as_ref()
                .filter(|wall| u.kind == BARRACKS && wall.production.contains(&(u.x, u.y)))
        };
        let mut units: Vec<_> = world
            .allies
            .values()
            .filter(|u| {
                (matches!(u.kind, GATEWAY | ROBOTICS_FACILITY | FACTORY) || wall_at(u).is_some())
                    && u.health > 0.
                    && !u.hallucination
                    && !u.flying
                    && !world.dead_units.contains(&u.tag)
                    && u.progress >= 1.
            })
            .collect();
        if units.is_empty() {
            return constrained;
        }
        // Foundations count. Moving units do not force rally changes.
        let blockers: Vec<_> = world
            .allies
            .values()
            .chain(world.neutral.values())
            .filter(|v| {
                !v.flying
                    && v.kind != LOWERED_DEPOT
                    && (data.units.get(&v.kind).is_some_and(|k| k.structure)
                        || v.mineral_contents > 0
                        || v.vespene_contents > 0)
            })
            .collect();
        units.sort_unstable_by_key(|u| u.tag);
        for u in units {
            let Some(target) = exit(u, &blockers, map, wall_at(u)) else {
                continue;
            };
            constrained.insert(u.tag);
            if u.orders.is_empty() || external.iter().any(|c| c.tags.contains(&u.tag)) {
                continue;
            }
            let already_close = self
                .0
                .get(&u.tag)
                .is_some_and(|&(prev, _)| match (prev, target) {
                    (Target::Point { x, y }, Target::Point { x: tx, y: ty }) => {
                        (x - tx).hypot(y - ty) < EXIT_DEDUP_DIST
                    }
                    _ => prev == target,
                });
            if !already_close {
                external.push(Candidate {
                    source: 3,
                    intent: Intent::Routine,
                    ability: RALLY,
                    tags: vec![u.tag],
                    target,
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            }
        }
        constrained
    }
    /// Past 5:00 (`tick >= 6720`), dynamically rally completed unconstrained production buildings
    /// and Zerg combat eggs (103, excluding Drone/Overlord eggs) to the safe `rally_hub`
    /// chosen by `OpsPointer` / `MapGraph`, keeping `0..5m` openings 100% untouched and skipping
    /// any building in `constrained` (plus a 48L per-building re-rally cooldown) to prevent
    /// `RALLY_BUILDING (3673)` burst APM ping-pong.
    pub fn propose_dynamic_hub(
        &self,
        world: &World,
        hub: (f32, f32),
        constrained: &BTreeSet<u64>,
        external: &mut Vec<Candidate>,
    ) {
        if world.tick < MIN_DYNAMIC_RALLY_TICK {
            return;
        }
        let target = Target::Point { x: hub.0, y: hub.1 };
        let mut sites: Vec<u64> = world
            .allies
            .values()
            .filter(|u| {
                matches!(
                    u.kind,
                    BARRACKS | FACTORY | STARPORT | GATEWAY | ROBOTICS_FACILITY | STARGATE
                ) && u.health > 0.
                    && !u.hallucination
                    && !u.flying
                    && u.progress >= 1.
                    && !world.dead_units.contains(&u.tag)
                    && !constrained.contains(&u.tag)
                    && !external.iter().any(|c| c.tags.contains(&u.tag))
                    && self.0.get(&u.tag).is_none_or(|&(prev, last_tick)| {
                        world.tick.saturating_sub(last_tick) >= DYNAMIC_RALLY_COOLDOWN_LOOPS
                            && match prev {
                                Target::Point { x, y } => (x - hub.0).hypot(y - hub.1) > 4.0,
                                _ => true,
                            }
                    })
            })
            .map(|u| u.tag)
            .collect();
        sites.sort_unstable();
        if !sites.is_empty() {
            external.push(Candidate {
                source: 3,
                intent: Intent::Routine,
                ability: RALLY,
                tags: sites,
                target,
                value: 1,
                events: NonZeroU32::MIN,
            });
        }
        // Zerg combat Egg (103) rally split: route offensive eggs to `hub`, keeping Drone &
        // Overlord eggs untouched on Hatchery worker rally.
        let mut eggs: Vec<u64> = world
            .allies
            .values()
            .filter(|u| {
                u.kind == EGG
                    && u.health > 0.
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
                    && u.orders.first().is_some_and(|o| {
                        !matches!(o.ability, DRONE_TRAIN_ABILITY | OVERLORD_TRAIN_ABILITY)
                    })
                    && !self.0.contains_key(&u.tag)
            })
            .map(|u| u.tag)
            .collect();
        eggs.sort_unstable();
        if !eggs.is_empty() {
            external.push(Candidate {
                source: 3,
                intent: Intent::Routine,
                ability: RALLY_UNITS_HATCH,
                tags: eggs,
                target,
                value: 1,
                events: NonZeroU32::MIN,
            });
        }
    }

    // Budget omissions and rejections must not consume a proposal.
    pub fn record(&mut self, tick: u32, action: &Action) {
        if let Action::UnitCommand {
            ability: RALLY,
            tags,
            target,
            ..
        } = action
        {
            for &tag in tags {
                self.0.insert(tag, (*target, tick));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, UnitType};

    fn fixture() -> (World, UnitData, MapInfo) {
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff; 32]);
        let mut world = World::default();
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: GATEWAY,
                health: 500.,
                progress: 1.,
                x: 5.5,
                y: 7.5,
                radius: 1.5,
                orders: vec![Order {
                    ability: 917,
                    ..Order::default()
                }],
                ..Unit::default()
            },
        );
        let mut data = UnitData::default();
        data.units.insert(
            60,
            UnitType {
                structure: true,
                ..UnitType::default()
            },
        );
        (world, data, MapInfo::decode(&raw).unwrap())
    }

    fn foundation(world: &mut World, tag: u64, x: f32, y: f32) {
        world.allies.insert(
            tag,
            Unit {
                kind: 60,
                tag,
                x,
                y,
                radius: 1.,
                health: 10.,
                progress: 0.1,
                ..Unit::default()
            },
        );
    }

    #[test]
    fn wall_rally_keeps_default_exit_unless_it_would_block_a_door() {
        let (mut w, data, map) = fixture();
        let rallies = Rallies::default();
        let mut proposals = vec![];
        w.allies.get_mut(&1).unwrap().kind = BARRACKS;
        rallies.propose(&w, &data, &map, &mut proposals);
        assert!(proposals.is_empty());
        w.wall = Some(Wall {
            supply: vec![(3., 7.), (3., 9.)],
            production: vec![(5.5, 7.5)],
            passage: vec![(3.5, 4.5), (3.5, 12.5)],
            gap: None,
        });
        rallies.propose(&w, &data, &map, &mut proposals);
        assert!(proposals.is_empty());

        // The first unit can emerge before the second Depot is started.
        w.wall.as_mut().unwrap().supply[1] = (6., 5.);
        rallies.propose(&w, &data, &map, &mut proposals);
        assert_eq!(proposals.len(), 1);
        assert_eq!(proposals[0].target, Target::Point { x: 5.5, y: 9.75 });
        assert_eq!(proposals[0].ability, RALLY);
        proposals.clear();
        foundation(&mut w, 2, 6., 5.);
        w.allies.get_mut(&2).unwrap().kind = LOWERED_DEPOT;
        rallies.propose(&w, &data, &map, &mut proposals);
        assert_eq!(proposals[0].target, Target::Point { x: 5.5, y: 9.75 });
        proposals.clear();
        foundation(&mut w, 3, 5., 10.);
        rallies.propose(&w, &data, &map, &mut proposals);
        assert!(proposals.is_empty());
    }

    #[test]
    fn a_lowered_depot_keeps_the_rally_lane_open() {
        let (mut world, mut data, map) = fixture();
        data.units.insert(
            LOWERED_DEPOT,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        foundation(&mut world, 2, 3., 7.);
        world.allies.get_mut(&2).unwrap().kind = LOWERED_DEPOT;
        let mut proposals = vec![];
        Rallies::default().propose(&world, &data, &map, &mut proposals);
        assert!(proposals.is_empty());
    }

    #[test]
    fn reroute_only_after_new_blockage_and_retry_unacknowledged_orders() {
        let (mut world, data, map) = fixture();
        let mut rallies = Rallies::default();
        let mut proposals = vec![];
        rallies.propose(&world, &data, &map, &mut proposals);
        assert!(proposals.is_empty());
        foundation(&mut world, 2, 3., 7.);
        rallies.propose(&world, &data, &map, &mut proposals);
        let target = Target::Point { x: 7.75, y: 7.5 };
        assert_eq!(proposals[0].target, target);
        proposals.clear();
        rallies.propose(&world, &data, &map, &mut proposals);
        assert_eq!(proposals[0].target, target);
        rallies.record(
            100,
            &Action::UnitCommand {
                ability: RALLY,
                tags: vec![1],
                target,
                queue: false,
            },
        );
        proposals.clear();
        rallies.propose(&world, &data, &map, &mut proposals);
        assert!(proposals.is_empty());
        // The tile next to the producer stays open, but its corridor closes.
        foundation(&mut world, 3, 10., 7.);
        rallies.propose(&world, &data, &map, &mut proposals);
        assert_eq!(proposals[0].target, Target::Point { x: 5.5, y: 9.75 });
        foundation(&mut world, 4, 5., 10.);
        foundation(&mut world, 5, 5., 5.);
        proposals.clear();
        rallies.propose(&world, &data, &map, &mut proposals);
        assert!(proposals.is_empty());
    }

    #[test]
    fn dynamic_hub_skips_constrained_exits_and_enforces_cooldown() {
        let (mut world, data, map) = fixture();
        world.tick = MIN_DYNAMIC_RALLY_TICK;
        // Building 1 is a crowded Gateway (blocked west face); Building 20 is an open Barracks.
        foundation(&mut world, 2, 3., 7.);
        world.allies.insert(
            20,
            Unit {
                tag: 20,
                kind: BARRACKS,
                health: 1000.,
                progress: 1.,
                x: 11.5,
                y: 11.5,
                radius: 1.5,
                ..Unit::default()
            },
        );
        let mut rallies = Rallies::default();
        let mut proposals = vec![];
        let constrained = rallies.propose(&world, &data, &map, &mut proposals);
        assert!(constrained.contains(&1));
        assert!(!constrained.contains(&20));
        rallies.propose_dynamic_hub(&world, (40., 40.), &constrained, &mut proposals);
        assert_eq!(proposals.len(), 2);
        assert_eq!(proposals[0].tags, vec![1]);
        assert_eq!(proposals[1].tags, vec![20]);
        for p in &proposals {
            rallies.record(
                world.tick,
                &Action::UnitCommand {
                    ability: p.ability,
                    tags: p.tags.clone(),
                    target: p.target,
                    queue: false,
                },
            );
        }

        // 4 loops later with hub moved 10t: zero ping-pong on constrained Gateway 1 AND
        // 48L cooldown holds unconstrained Barracks 20 until tick >= 6768!
        world.tick += 4;
        proposals.clear();
        let constrained = rallies.propose(&world, &data, &map, &mut proposals);
        rallies.propose_dynamic_hub(&world, (50., 50.), &constrained, &mut proposals);
        assert!(proposals.is_empty());

        // After 48L cooldown expires, unconstrained Barracks 20 cleanly updates to new hub,
        // while constrained Gateway 1 STILL never ping-pongs!
        world.tick += DYNAMIC_RALLY_COOLDOWN_LOOPS;
        let constrained = rallies.propose(&world, &data, &map, &mut proposals);
        rallies.propose_dynamic_hub(&world, (50., 50.), &constrained, &mut proposals);
        assert_eq!(proposals.len(), 1);
        assert_eq!(proposals[0].tags, vec![20]);
    }

    #[test]
    fn respect_production_claims_and_skip_idle_or_non_producers() {
        let (mut world, data, map) = fixture();
        foundation(&mut world, 2, 3., 7.);
        let rallies = Rallies::default();
        let mut proposals = vec![];
        world.allies.get_mut(&1).unwrap().kind = ROBOTICS_FACILITY;
        rallies.propose(&world, &data, &map, &mut proposals);
        proposals[0].ability = 979;
        rallies.propose(&world, &data, &map, &mut proposals);
        assert_eq!(proposals.len(), 1);
        proposals.clear();
        world.allies.get_mut(&1).unwrap().kind = 59;
        rallies.propose(&world, &data, &map, &mut proposals);
        world.allies.get_mut(&1).unwrap().kind = GATEWAY;
        world.allies.get_mut(&1).unwrap().orders.clear();
        rallies.propose(&world, &data, &map, &mut proposals);
        assert!(proposals.is_empty());
    }

    #[test]
    fn w30_crowded_interior_factory_rallies_to_open_face() {
        let (mut world, data, map) = fixture();
        world.allies.get_mut(&1).unwrap().kind = FACTORY;
        let rallies = Rallies::default();
        let mut proposals = vec![];
        // Open Factory emits zero constrained-exit rally orders.
        let constrained = rallies.propose(&world, &data, &map, &mut proposals);
        assert!(constrained.is_empty());
        assert!(proposals.is_empty());

        // Block south face of Factory (5.5, 7.5) with a Tech Lab / neighboring structure ->
        // Factory rallies cleanly to an open face and is marked constrained.
        foundation(&mut world, 2, 5.5, 5.0);
        let constrained = rallies.propose(&world, &data, &map, &mut proposals);
        assert!(constrained.contains(&1));
        assert_eq!(proposals.len(), 1);
        assert_eq!(proposals[0].ability, RALLY);
        assert_eq!(proposals[0].tags, vec![1]);
    }
}
