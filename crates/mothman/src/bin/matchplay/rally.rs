//! Route newly trained ground units out of crowded production areas.
use mothman::{
    actions::{Action, Target},
    arbitration::Intent,
    scheduler::Candidate,
    world::{MapInfo, Unit, UnitData, Wall, World},
};
use std::{collections::BTreeMap, num::NonZeroU32};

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
const FACES: [(f32, f32); 4] = [(1., 0.), (0., 1.), (-1., 0.), (0., -1.)];
// Leave room for a large ground unit next to a three-tile building.
const CLEARANCE: f32 = 0.75;
const EXIT: f32 = 1.5 + CLEARANCE;

#[derive(Default)]
pub struct Rallies(BTreeMap<u64, Target>);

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
    pub fn propose(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        routes: Option<&super::operations::routes::Routes>,
        external: &mut Vec<Candidate>,
    ) {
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
                let crowded_factory =
                    u.kind == FACTORY && routes.is_some_and(|r| r.near_exit(world, u));
                (matches!(u.kind, GATEWAY | ROBOTICS_FACILITY)
                    || crowded_factory
                    || wall_at(u).is_some())
                    && u.health > 0.
                    && !u.hallucination
                    && !u.flying
                    && !world.dead_units.contains(&u.tag)
                    && !u.orders.is_empty()
                    && u.progress >= 1.
                    && !external.iter().any(|c| c.tags.contains(&u.tag))
            })
            .collect();
        if units.is_empty() {
            return;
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
            if let Some(target) = exit(u, &blockers, map, wall_at(u))
                && self.0.get(&u.tag) != Some(&target)
            {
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
    }
    /// Past 5:00 (`tick >= 6720`), dynamically rally completed production buildings and
    /// Zerg combat eggs (103, excluding Drone/Overlord eggs) to the safe `rally_hub`
    /// chosen by `OpsPointer` / `MapGraph`, keeping `0..5m` openings 100% untouched.
    pub fn propose_dynamic_hub(
        &self,
        world: &World,
        hub: (f32, f32),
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
                    && !external.iter().any(|c| c.tags.contains(&u.tag))
                    && self.0.get(&u.tag).is_none_or(|prev| match *prev {
                        Target::Point { x, y } => (x - hub.0).hypot(y - hub.1) > 4.0,
                        _ => true,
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
    pub fn record(&mut self, action: &Action) {
        if let Action::UnitCommand {
            ability: RALLY,
            tags,
            target,
            ..
        } = action
        {
            for &tag in tags {
                self.0.insert(tag, *target);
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
        rallies.propose(&w, &data, &map, None, &mut proposals);
        assert!(proposals.is_empty());
        w.wall = Some(Wall {
            supply: vec![(3., 7.), (3., 9.)],
            production: vec![(5.5, 7.5)],
            passage: vec![(3.5, 4.5), (3.5, 12.5)],
            gap: None,
        });
        rallies.propose(&w, &data, &map, None, &mut proposals);
        assert!(proposals.is_empty());

        // The first unit can emerge before the second Depot is started.
        w.wall.as_mut().unwrap().supply[1] = (6., 5.);
        rallies.propose(&w, &data, &map, None, &mut proposals);
        assert_eq!(proposals.len(), 1);
        assert_eq!(proposals[0].target, Target::Point { x: 5.5, y: 9.75 });
        assert_eq!(proposals[0].ability, RALLY);
        proposals.clear();
        foundation(&mut w, 2, 6., 5.);
        w.allies.get_mut(&2).unwrap().kind = LOWERED_DEPOT;
        rallies.propose(&w, &data, &map, None, &mut proposals);
        assert_eq!(proposals[0].target, Target::Point { x: 5.5, y: 9.75 });
        proposals.clear();
        foundation(&mut w, 3, 5., 10.);
        rallies.propose(&w, &data, &map, None, &mut proposals);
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
        Rallies::default().propose(&world, &data, &map, None, &mut proposals);
        assert!(proposals.is_empty());
    }

    #[test]
    fn reroute_only_after_new_blockage_and_retry_unacknowledged_orders() {
        let (mut world, data, map) = fixture();
        let mut rallies = Rallies::default();
        let mut proposals = vec![];
        rallies.propose(&world, &data, &map, None, &mut proposals);
        assert!(proposals.is_empty());
        foundation(&mut world, 2, 3., 7.);
        rallies.propose(&world, &data, &map, None, &mut proposals);
        let target = Target::Point { x: 7.75, y: 7.5 };
        assert_eq!(proposals[0].target, target);
        proposals.clear();
        rallies.propose(&world, &data, &map, None, &mut proposals);
        assert_eq!(proposals[0].target, target);
        rallies.record(&Action::UnitCommand {
            ability: RALLY,
            tags: vec![1],
            target,
            queue: false,
        });
        proposals.clear();
        rallies.propose(&world, &data, &map, None, &mut proposals);
        assert!(proposals.is_empty());
        // The tile next to the producer stays open, but its corridor closes.
        foundation(&mut world, 3, 10., 7.);
        rallies.propose(&world, &data, &map, None, &mut proposals);
        assert_eq!(proposals[0].target, Target::Point { x: 5.5, y: 9.75 });
        foundation(&mut world, 4, 5., 10.);
        foundation(&mut world, 5, 5., 5.);
        proposals.clear();
        rallies.propose(&world, &data, &map, None, &mut proposals);
        assert!(proposals.is_empty());
    }

    #[test]
    fn respect_production_claims_and_skip_idle_or_non_producers() {
        let (mut world, data, map) = fixture();
        foundation(&mut world, 2, 3., 7.);
        let rallies = Rallies::default();
        let mut proposals = vec![];
        world.allies.get_mut(&1).unwrap().kind = ROBOTICS_FACILITY;
        rallies.propose(&world, &data, &map, None, &mut proposals);
        proposals[0].ability = 979;
        rallies.propose(&world, &data, &map, None, &mut proposals);
        assert_eq!(proposals.len(), 1);
        proposals.clear();
        world.allies.get_mut(&1).unwrap().kind = 59;
        rallies.propose(&world, &data, &map, None, &mut proposals);
        world.allies.get_mut(&1).unwrap().kind = GATEWAY;
        world.allies.get_mut(&1).unwrap().orders.clear();
        rallies.propose(&world, &data, &map, None, &mut proposals);
        assert!(proposals.is_empty());
    }
}
