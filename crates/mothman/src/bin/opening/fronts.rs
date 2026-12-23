//! Place independent encounters in open lanes, away from both starting bases.
//! Contacts stay bound to their initial tags so disappearance is never a kill.
use mothman::{
    actions::Action,
    economy::WorkerRace,
    runtime::Group,
    scheduler::Batch,
    transport::game::Spawn,
    world::{MapInfo, World},
};
use serde::Serialize;
use std::collections::BTreeSet;

#[derive(Serialize)]
pub struct Front {
    center: (f32, f32),
    guards: Vec<u64>,
    attackers: Vec<u64>,
    guards_lost: BTreeSet<u64>,
    confirmed_kills: BTreeSet<u64>,
    pub first_order: Option<u32>,
    first_proposal: Option<u32>,
    first_observed_order: Option<u32>,
    first_cooldown: Option<u32>,
    proposed_frames: u32,
    unfunded_or_filtered_frames: u32,
    initial: Vec<(u32, f32, f32, f32, f32)>,
    #[serde(skip)]
    proposed: bool,
    pub first_damage: Option<u32>,
    pub camera_visits: u32,
    pub commands: u32,
    orders: Vec<serde_json::Value>,
    #[serde(skip)]
    health: f32,
}

fn kind(race: WorkerRace) -> u32 {
    match race {
        WorkerRace::Terran => 48,
        WorkerRace::Protoss => 311,
        WorkerRace::Zerg => 107,
    }
}

pub fn layout(
    map: &MapInfo,
    world: &World,
    race: WorkerRace,
    n: usize,
) -> Result<Vec<Spawn>, &'static str> {
    if n == 0 {
        return Ok(vec![]);
    }
    let mut avoid = map.start_locations.clone();
    avoid.extend(world.allies.values().map(|u| (u.x, u.y)));
    let mut spawns = vec![];
    for y in 8..map.height.saturating_sub(8) {
        for x in 8..map.width.saturating_sub(8) {
            let (x, y) = (x as f32 + 0.5, y as f32 + 0.5);
            if avoid
                .iter()
                .any(|&(a, b)| (x - a).powi(2) + (y - b).powi(2) < 40.0 * 40.0)
                || !(-6..=6).all(|dx| (-3..=3).all(|dy| map.pathable(x + dx as f32, y + dy as f32)))
            {
                continue;
            }
            avoid.push((x, y));
            spawns.push(Spawn {
                kind: kind(race),
                owner: 1,
                x: x - 2.0,
                y,
                count: 2,
            });
            spawns.push(Spawn {
                kind: 49,
                owner: 2,
                x: x + 2.0,
                y,
                count: 3,
            });
            if spawns.len() == 2 * n {
                return Ok(spawns);
            }
        }
    }
    Err("insufficient separated lanes")
}

impl Front {
    pub fn identify(world: &World, pair: &[Spawn; 2]) -> Result<Self, String> {
        let center = (pair[0].x + 2.0, pair[0].y);
        let mut health = 0.0;
        let mut members = |spawn: &Spawn| {
            let units = if spawn.owner == 1 {
                &world.allies
            } else {
                &world.enemies
            };
            let mut tags = vec![];
            for unit in units.values() {
                if unit.kind == spawn.kind && (unit.x - spawn.x).hypot(unit.y - spawn.y) < 5.0 {
                    health += unit.health_max + unit.shield_max;
                    tags.push(unit.tag);
                }
            }
            tags.sort_unstable();
            tags
        };
        let guards = members(&pair[0]);
        let attackers = members(&pair[1]);
        if guards.len() != 2 || attackers.len() != 3 {
            return Err(format!(
                "incomplete encounter at {center:?} with {} guards and {} visible Reapers",
                guards.len(),
                attackers.len()
            ));
        }
        let initial = guards
            .iter()
            .map(|tag| &world.allies[tag])
            .chain(attackers.iter().map(|tag| &world.enemies[tag]))
            .map(|u| (u.kind, u.x, u.y, u.health + u.shield, u.cooldown))
            .collect();
        Ok(Self {
            initial,
            first_proposal: None,
            first_observed_order: None,
            first_cooldown: None,
            proposed_frames: 0,
            unfunded_or_filtered_frames: 0,
            proposed: false,
            center,
            guards,
            attackers,
            guards_lost: BTreeSet::new(),
            confirmed_kills: BTreeSet::new(),
            first_order: None,
            first_damage: None,
            camera_visits: 0,
            commands: 0,
            orders: vec![],
            health,
        })
    }

    pub fn group(&self, index: usize) -> Group {
        Group {
            id: index as u32 + 2,
            value: 1,
            tags: self.guards.clone(),
        }
    }

    pub fn observe(&mut self, world: &World, data: &mothman::world::UnitData, map: &MapInfo) {
        for unit in self.guards.iter().filter_map(|tag| world.allies.get(tag)) {
            if !unit.orders.is_empty() {
                self.first_observed_order.get_or_insert(world.tick);
            }
            if unit.cooldown > 0.0 {
                self.first_cooldown.get_or_insert(world.tick);
            }
        }
        // A terminal observation has no scheduling pass. Count only in record().
        self.proposed = !mothman::defense::plan(world, data, map, &self.guards).is_empty();
        for tag in &world.dead_units {
            if self.guards.contains(tag) {
                self.guards_lost.insert(*tag);
            }
            if self.attackers.contains(tag) {
                self.confirmed_kills.insert(*tag);
            }
        }
        let observed: Option<f32> = self
            .guards
            .iter()
            .map(|tag| world.allies.get(tag))
            .chain(self.attackers.iter().map(|tag| world.enemies.get(tag)))
            .map(|unit| unit.map(|u| u.health + u.shield))
            .sum();
        if !self.guards_lost.is_empty()
            || !self.confirmed_kills.is_empty()
            || observed.is_some_and(|hp| hp < self.health)
        {
            self.first_damage.get_or_insert(world.tick);
        }
    }

    pub fn record(&mut self, tick: u32, group: &Group, batch: &Batch) {
        if self.proposed && !group.tags.is_empty() {
            self.first_proposal.get_or_insert(tick);
            self.proposed_frames += 1;
            if !batch
                .origins()
                .iter()
                .flatten()
                .any(|o| o.source == group.id)
            {
                self.unfunded_or_filtered_frames += 1;
            }
        }
        for (action, origin) in batch.actions().iter().zip(batch.origins()) {
            if let Action::CameraMove { x, y, .. } = action
                && (x - self.center.0).abs() <= 12.0
                && (y - self.center.1).abs() <= 9.0
            {
                self.camera_visits += 1;
            }
            if origin.is_some_and(|o| o.source == group.id) {
                self.first_order.get_or_insert(tick);
                self.commands += 1;
                if let Action::UnitCommand {
                    ability,
                    target,
                    tags,
                    queue,
                } = action
                {
                    use mothman::actions::Target;
                    use serde_json::json;
                    let goal = match target {
                        Target::None => json!(null),
                        Target::Unit(t) => json!(t),
                        Target::Point { x, y } => json!([x, y]),
                    };
                    self.orders.push(json!([tick, ability, tags, goal, queue]));
                }
            }
        }
    }
}
