//! Diagnostic trace for comparing matched native game prefixes.

use mothman::local::observation::digest;
use mothman::{
    actions::{Action, ActionAck, Target},
    scheduler::{Batch, CommandTrace},
    world::{Unit, World},
};
use serde::Serialize;
use std::hash::{DefaultHasher, Hasher};

#[derive(Serialize)]
pub(super) struct Study {
    pub start: u32,
    frames: Vec<Frame>,
}

#[derive(Serialize)]
struct Frame {
    bank: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    collected_minerals: Option<f32>,
    tick: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    production: Option<ProductionSample>,
    #[serde(skip_serializing_if = "Option::is_none")]
    first_gas: Option<&'static str>,
    digest: String,
    neutral_tags: String,
    commands: Vec<Command>,
    #[serde(skip_serializing_if = "Option::is_none")]
    omissions: Option<Vec<Omission>>,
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
    #[serde(skip_serializing_if = "Vec::is_empty")]
    oracles: Vec<(u64, bool, f32)>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    zones: Vec<(u32, u32, f32, f32, f32)>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    enemy_cells: Vec<(u64, u8)>,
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
struct Omission {
    source: u32,
    ability: u32,
    tag: Option<u64>,
    reason: String,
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
        let mut oracles = Vec::new();
        if units.is_some() {
            for u in world.enemies.values().filter(|u| {
                u.kind == mothman::perception::ORACLE
                    && mothman::perception::enemy_visible(world, u)
            }) {
                oracles.push((u.tag, mothman::perception::beam_active(u), u.energy));
            }
            oracles.sort_unstable_by_key(|u| u.0);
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
        let zones = world
            .effects
            .iter()
            .filter(|effect| units.is_some() && matches!(effect.id, 8 | 9 | 12))
            .flat_map(|effect| {
                effect
                    .positions
                    .iter()
                    .map(|&(x, y)| (effect.id, effect.alliance, x, y, effect.radius))
            })
            .collect();
        let mut enemy_cells = Vec::new();
        if units.is_some() {
            enemy_cells.extend(world.enemies.values().filter_map(|enemy| {
                world
                    .visibility(enemy.x, enemy.y)
                    .map(|cell| (enemy.tag, cell))
            }));
            enemy_cells.sort_unstable();
        }
        self.frames.push(Frame {
            bank: world.minerals,
            collected_minerals: world
                .score
                .as_ref()
                .filter(|score| score.player_id.is_some())
                .and_then(|score| score.collected_minerals),
            enemy_cells,
            zones,
            production: None,
            first_gas: None,
            batteries,
            oracles,
            town_halls,
            maintained: Vec::new(),
            queued,
            neutral_tags: format!("{:016x}", raw.finish()),
            tick: world.tick,
            digest: digest(world),
            commands: Vec::new(),
            omissions: None,
            units,
        });
    }

    pub fn first_gas(&mut self, status: Option<&'static str>) {
        if let Some(frame) = self.frames.last_mut() {
            frame.first_gas = status;
        }
    }

    pub fn omissions(&mut self, proposals: &[CommandTrace]) {
        let Some(frame) = self.frames.last_mut() else {
            return;
        };
        let omissions = frame.omissions.get_or_insert_with(Vec::new);
        for row in proposals {
            omissions.extend(row.omissions.iter().map(|item| Omission {
                source: row.source,
                ability: row.ability,
                tag: item.tag,
                reason: format!("{:?}", item.reason),
            }));
        }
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

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::actions::{ActionError, ActionResult};

    #[test]
    fn distinguish_skipped_work_from_an_untraced_frame() {
        use mothman::arbitration::Intent;
        use mothman::scheduler::{OmissionReason, TagOmission};
        let mut trace = Study::new(4, 12).unwrap();
        let mut world = World::default();
        trace.observe(&world);
        world.tick = 4;
        trace.observe(&world);
        trace.omissions(&[]);
        world.tick = 8;
        trace.observe(&world);
        trace.omissions(&[CommandTrace {
            candidate: Some(0),
            source: 7,
            ability: 23,
            intent: Intent::Routine,
            target: Target::Unit(42),
            proposed_tags: vec![1, 2],
            eligible_tags: vec![1, 2],
            admitted_tags: vec![1],
            omissions: vec![TagOmission {
                tag: Some(2),
                reason: OmissionReason::PrimaryClaimed { owner: 1 },
            }],
        }]);
        let rows = &serde_json::to_value(trace).unwrap()["frames"];
        assert!(rows[0].get("omissions").is_none());
        assert_eq!(rows[1]["omissions"], serde_json::json!([]));
        assert_eq!(rows[2]["omissions"][0]["tag"], 2);
        assert_eq!(rows[2]["omissions"][0]["source"], 7);
        assert!(
            rows[2]["omissions"][0]["reason"]
                .as_str()
                .unwrap()
                .contains("PrimaryClaimed")
        );
    }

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
