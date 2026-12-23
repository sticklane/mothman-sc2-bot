//! Diagnostic trace for comparing matched native game prefixes.

use mothman::{
    actions::{Action, ActionAck, Target},
    scheduler::Batch,
    world::{Unit, World},
};
use serde::Serialize;
use std::{
    fmt::{self, Write},
    hash::{DefaultHasher, Hasher},
};

#[derive(Serialize)]
pub(super) struct Study {
    pub start: u32,
    frames: Vec<Frame>,
}

#[derive(Serialize)]
struct Frame {
    tick: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    production: Option<ProductionSample>,
    digest: String,
    neutral_tags: String,
    commands: Vec<Command>,
    #[serde(skip_serializing_if = "Option::is_none")]
    units: Option<Vec<UnitSample>>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    queued: Vec<(u64, Vec<u32>)>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    town_halls: Vec<(u64, f32, f32, f32, f32, f32)>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    maintained: Vec<u64>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    batteries: Vec<(u64, bool, f32)>,
}

#[derive(Serialize)]
struct ProductionSample {
    minerals: u32,
    gas: u32,
    used: u32,
    cap: u32,
    pending_supply: bool,
    tech_ready: bool,
    open_gateways: usize,
    price: [u32; 3],
    gateways: Vec<(u64, f32, bool, u32)>,
    pylons: Vec<(u64, f32)>,
    nexuses: Vec<(u64, f32)>,
    gas_cargo: Vec<(u64, u32, u64)>,
}

#[derive(Serialize)]
struct Command {
    source: Option<u32>,
    action: String,
    code: i32,
    tags: Vec<u64>,
    ability: Option<u32>,
    target: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    point: Option<(f32, f32)>,
    queue: bool,
}

type UnitSample = (u64, bool, u32, f32, f32, f32, f32, Option<u64>);

impl Study {
    pub fn new(start: u32, limit: u32) -> Result<Self, &'static str> {
        if start == 0 || !start.is_multiple_of(4) || start >= limit {
            return Err("study start must be a positive multiple of four below the loop limit");
        }
        Ok(Self {
            start,
            frames: Vec::new(),
        })
    }

    pub fn observe(&mut self, world: &World) {
        let units = (world.tick >= self.start).then(|| {
            let sample = |unit: &Unit, enemy| {
                (
                    unit.tag,
                    enemy,
                    unit.kind,
                    unit.x,
                    unit.y,
                    unit.health + unit.shield,
                    unit.cooldown,
                    unit.orders
                        .first()
                        .map(|o| o.target)
                        .filter(|&tag| tag != 0),
                )
            };
            let mut units: Vec<_> = world
                .allies
                .values()
                .map(|unit| sample(unit, false))
                .chain(world.enemies.values().map(|unit| sample(unit, true)))
                .collect();
            units.sort_unstable_by_key(|unit| (unit.0, unit.1));
            units
        });
        let mut tags: Vec<_> = world.neutral.keys().copied().collect();
        tags.sort_unstable();
        let mut raw = DefaultHasher::new();
        for tag in tags {
            raw.write_u64(tag);
        }
        // A first target alone hides attack-move and return orders behind it.
        let mut queued = Vec::new();
        if units.is_some() {
            for unit in world.allies.values().filter(|u| u.orders.len() > 1) {
                queued.push((unit.tag, unit.orders.iter().map(|o| o.ability).collect()));
            }
            queued.sort_unstable_by_key(|entry| entry.0);
        }
        let mut town_halls = Vec::new();
        if units.is_some() {
            for u in world.enemies.values().filter(|u| {
                matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
                    && mothman::perception::enemy_visible(world, u)
            }) {
                town_halls.push((
                    u.tag,
                    u.progress,
                    u.health,
                    u.health_max,
                    u.shield,
                    u.shield_max,
                ));
            }
            town_halls.sort_unstable_by_key(|entry| entry.0);
        }
        let mut batteries = Vec::new();
        if units.is_some() {
            batteries.extend(
                world
                    .allies
                    .values()
                    .filter(|u| u.kind == 1910)
                    .map(|u| (u.tag, u.powered, u.energy)),
            );
            batteries.sort_unstable_by_key(|u| u.0);
        }
        self.frames.push(Frame {
            production: None,
            batteries,
            town_halls,
            maintained: Vec::new(),
            queued,
            neutral_tags: format!("{:016x}", raw.finish()),
            tick: world.tick,
            digest: digest(world),
            commands: Vec::new(),
            units,
        });
    }

    pub fn production(&mut self, world: &World, plan: &super::macro_plan::Frame) {
        let Some(f) = self
            .frames
            .last_mut()
            .filter(|f| f.tick == world.tick && f.units.is_some())
        else {
            return;
        };
        let Some(army) = plan.advanced.as_ref() else {
            return;
        };
        let price = army.price();
        let mut row = ProductionSample {
            minerals: world.minerals,
            gas: world.vespene,
            used: world.food_used,
            cap: world.food_cap,
            pending_supply: plan.supply.observed_pending(),
            tech_ready: army.prerequisites_ready(),
            open_gateways: army.open_slots().count(),
            price: [price.minerals, price.gas, price.supply_halves],
            gateways: vec![],
            pylons: vec![],
            nexuses: vec![],
            gas_cargo: vec![],
        };
        for u in world
            .allies
            .values()
            .filter(|u| u.health > 0. && !u.hallucination && !world.dead_units.contains(&u.tag))
        {
            match u.kind {
                62 => row.gateways.push((
                    u.tag,
                    u.progress,
                    u.powered,
                    u.orders.first().map_or(0, |o| o.ability),
                )),
                60 | 894 => row.pylons.push((u.tag, u.progress)),
                59 => row.nexuses.push((u.tag, u.progress)),
                84 if u.buffs.iter().any(|b| matches!(b, 273..=275)) => {
                    let order = u.orders.first();
                    row.gas_cargo.push((
                        u.tag,
                        order.map_or(0, |o| o.ability),
                        order.map_or(0, |o| o.target),
                    ));
                }
                _ => {}
            }
        }
        row.gateways.sort_unstable_by_key(|x| x.0);
        row.pylons.sort_unstable_by_key(|x| x.0);
        row.nexuses.sort_unstable_by_key(|x| x.0);
        row.gas_cargo.sort_unstable();
        f.production = Some(row);
    }

    pub fn maintain(&mut self, tags: &[u64]) {
        if let Some(last) = self.frames.last_mut() {
            last.maintained.extend_from_slice(tags);
        }
    }

    pub fn record(&mut self, batch: &Batch, ack: &ActionAck) {
        self.frames
            .last_mut()
            .expect("study observation precedes the action acknowledgement")
            .commands
            .extend(
                batch
                    .actions()
                    .iter()
                    .zip(batch.origins())
                    .zip(&ack.results)
                    .map(|((action, origin), result)| {
                        let (tags, ability, target, point, queued) = match action {
                            Action::UnitCommand {
                                ability,
                                target,
                                tags,
                                queue,
                            } => (
                                tags.clone(),
                                Some(*ability),
                                match target {
                                    Target::Unit(tag) => Some(*tag),
                                    _ => None,
                                },
                                match target {
                                    Target::Point { x, y } => Some((*x, *y)),
                                    _ => None,
                                },
                                *queue,
                            ),
                            Action::CameraMove { .. } => (Vec::new(), None, None, None, false),
                        };
                        Command {
                            source: origin.map(|origin| origin.source),
                            action: format!("{action:?}"),
                            code: result.0,
                            tags,
                            ability,
                            target,
                            point,
                            queue: queued,
                        }
                    }),
            );
    }
}

/// Debug output is used only between runs of the same frozen binary. Sort
/// map entries by tag and keep ordered observation fields verbatim.
fn digest(world: &World) -> String {
    struct Digest(DefaultHasher);

    impl Write for Digest {
        fn write_str(&mut self, value: &str) -> fmt::Result {
            self.0.write(value.as_bytes());
            Ok(())
        }
    }

    let World {
        tick,
        minerals,
        vespene,
        food_cap,
        food_used,
        allies,
        enemies,
        neutral,
        effects,
        dead_units,
        action_errors,
        score,
        visibility_map,
        upgrades,
    } = world;
    let mut digest = Digest(DefaultHasher::new());
    write!(
        digest,
        "{tick:?}{:?}",
        (minerals, vespene, food_cap, food_used)
    )
    .unwrap();
    for units in [allies, enemies] {
        let mut entries: Vec<_> = units.iter().collect();
        entries.sort_unstable_by_key(|entry| *entry.0);
        write!(digest, "{entries:?}").unwrap();
    }
    // SC2 reassigns tags to remembered neutral objects outside vision.
    // Compare the full multiset of their other fields. Retain all tags in
    // actual commands and orders, and record neutral tag churn separately.
    let mut objects = neutral
        .values()
        .map(|u| {
            let mut sample = u.clone();
            sample.tag = 0;
            format!("{sample:?}")
        })
        .collect::<Vec<_>>();
    objects.sort_unstable();
    for object in objects {
        digest.0.write(object.as_bytes());
    }
    write!(
        digest,
        "{effects:?}{upgrades:?}{dead_units:?}{action_errors:?}{score:?}{visibility_map:?}",
    )
    .unwrap();
    format!("{:016x}", digest.0.finish())
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::actions::{ActionError, ActionResult};

    #[test]
    fn trace_sorts_map_entries_and_detects_deferred_errors() {
        let mut a = World::default();
        let mut b = World::default();
        for tag in [1, 2] {
            a.allies.insert(
                tag,
                Unit {
                    tag,
                    ..Unit::default()
                },
            );
        }
        for tag in [2, 1] {
            b.allies.insert(
                tag,
                Unit {
                    tag,
                    ..Unit::default()
                },
            );
        }
        assert_eq!(digest(&a), digest(&b));
        b.action_errors.push(ActionError {
            unit_tag: Some(1),
            ability: Some(23),
            result: Some(ActionResult(13)),
        });
        assert_ne!(digest(&a), digest(&b));
    }

    #[test]
    fn neutral_identity_churn_preserves_state_but_a_resource_change_does_not() {
        let mut a = World::default();
        let mut b = World::default();
        a.neutral.insert(
            1,
            Unit {
                tag: 1,
                ..Unit::default()
            },
        );
        b.neutral.insert(
            2,
            Unit {
                tag: 2,
                ..Unit::default()
            },
        );
        assert_eq!(digest(&a), digest(&b));
        b.neutral.get_mut(&2).unwrap().mineral_contents = 5;
        assert_ne!(digest(&a), digest(&b));
    }

    #[test]
    fn queued_orders_are_visible_only_during_the_requested_window() {
        let mut study = Study::new(4, 8).unwrap();
        let mut world = World::default();
        let order = |ability| mothman::world::Order {
            ability,
            ..Default::default()
        };
        world.allies.insert(
            17,
            Unit {
                tag: 17,
                orders: vec![order(23), order(16)],
                ..Default::default()
            },
        );
        study.observe(&world);
        world.tick = 4;
        study.observe(&world);
        let doc = serde_json::to_value(study).unwrap();
        assert!(doc["frames"][0].get("queued").is_none());
        assert_eq!(
            doc["frames"][1]["queued"],
            serde_json::json!([[17, [23, 16]]])
        );
    }

    #[test]
    fn battery_observations_start_at_the_study_window_and_preserve_power_state() {
        let mut study = Study::new(8, 12).unwrap();
        let mut w = World::default();
        for (tag, kind, powered) in [(3, 1910, true), (2, 60, true), (1, 1910, false)] {
            w.allies.insert(
                tag,
                mothman::world::Unit {
                    tag,
                    kind,
                    powered,
                    energy: 50.,
                    ..Default::default()
                },
            );
        }
        study.observe(&w);
        w.tick = 8;
        study.observe(&w);
        let v = serde_json::to_value(study).unwrap();
        assert!(v["frames"][0].get("batteries").is_none());
        assert_eq!(
            v["frames"][1]["batteries"],
            serde_json::json!([[1, false, 50.0], [3, true, 50.0]])
        );
    }

    #[test]
    fn unit_samples_start_at_the_requested_tick_and_include_the_limit() {
        for bad_tick in [0, 3, 9, 12] {
            assert!(Study::new(bad_tick, 12).is_err());
        }
        let mut study = Study::new(8, 12).unwrap();
        let mut world = World::default();
        study.observe(&world);
        world.tick = 8;
        study.observe(&world);
        world.tick = 12;
        study.observe(&world);
        let json = serde_json::to_value(study).unwrap();
        assert_eq!(json["start"], 8);
        assert!(json["frames"][0].get("units").is_none());
        assert_eq!(json["frames"][1]["units"], serde_json::json!([]));
        assert_eq!(json["frames"][2]["tick"], 12);
        assert_eq!(json["frames"][2]["units"], serde_json::json!([]));
        assert_eq!(json["frames"][2]["commands"], serde_json::json!([]));
    }
}
