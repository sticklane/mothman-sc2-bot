//! Place independent encounters in open lanes, away from both starting bases.
//! Contacts stay bound to their initial tags so disappearance is never a kill.
use mothman::{
    actions::{Action, Target},
    runtime::Group,
    scheduler::Batch,
    world::World,
};
use serde::Serialize;
use std::collections::BTreeSet;

fn goal(target: Target) -> serde_json::Value {
    match target {
        Target::None => serde_json::Value::Null,
        Target::Unit(tag) => serde_json::json!(tag),
        Target::Point { x, y } => serde_json::json!([x, y]),
    }
}

#[derive(Serialize)]
pub struct Front {
    center: (f32, f32),
    pub exchange: Option<mothman::engagement::Exchange>,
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
    admissions: Vec<serde_json::Value>,
    samples: Vec<serde_json::Value>,
    fired_tags: BTreeSet<u64>,
    death_ticks: std::collections::BTreeMap<u64, u32>,
    pub first_damage: Option<u32>,
    pub camera_visits: u32,
    pub commands: u32,
    orders: Vec<serde_json::Value>,
    #[serde(skip)]
    health: f32,
}

impl Front {
    pub fn identify(
        world: &World,
        data: &mothman::world::UnitData,
        site: &super::formation::Site,
    ) -> Result<Self, String> {
        let center = site.center;
        let mut health = 0.0;
        let mut members = |owner: u32| -> Result<Vec<u64>, String> {
            let units = if owner == 1 {
                &world.allies
            } else {
                &world.enemies
            };
            let mut tags = vec![];
            let mut counts = std::collections::BTreeMap::<u32, u32>::new();
            for s in site.spawns.iter().filter(|s| s.owner == owner) {
                *counts.entry(s.kind).or_default() += s.count;
            }
            for (&kind, &expected) in &counts {
                let before = tags.len();
                for unit in units.values().filter(|u| u.kind == kind) {
                    if site.spawns.iter().any(|s| {
                        s.owner == owner
                            && s.kind == kind
                            && (unit.x - s.x).hypot(unit.y - s.y) < 5.0
                    }) {
                        // A deliberately damaged structure starts at its
                        // observed vitals. Setup damage is not an attack.
                        health +=
                            if owner == 2 && data.units.get(&kind).is_some_and(|k| k.structure) {
                                unit.health + unit.shield
                            } else {
                                unit.health_max + unit.shield_max
                            };
                        tags.push(unit.tag);
                    }
                }
                if tags.len() - before != expected as usize {
                    let requested: Vec<_> = site
                        .spawns
                        .iter()
                        .filter(|s| s.owner == owner && s.kind == kind)
                        .map(|s| (s.x, s.y, world.visibility(s.x, s.y)))
                        .collect();
                    let nearby: Vec<_> = world
                        .neutral
                        .values()
                        .filter(|u| {
                            requested
                                .iter()
                                .any(|(x, y, _)| (u.x - x).hypot(u.y - y) <= 4. + u.radius)
                        })
                        .map(|u| (u.kind, u.x, u.y))
                        .collect();
                    return Err(format!(
                        "incomplete encounter at {center:?}, player {owner} expected {expected} of kind {kind}, saw {} at requested site. Spawn visibility {requested:?}, nearby neutral units {nearby:?}. Visible positions {:?}",
                        tags.len() - before,
                        units
                            .values()
                            .filter(|u| u.kind == kind)
                            .take(8)
                            .map(|u| (u.x, u.y))
                            .collect::<Vec<_>>()
                    ));
                }
            }
            tags.sort_unstable();
            Ok(tags)
        };
        let guards = members(1)?;
        let attackers = members(2)?;
        let initial = guards
            .iter()
            .map(|tag| &world.allies[tag])
            .chain(attackers.iter().map(|tag| &world.enemies[tag]))
            .map(|u| (u.kind, u.x, u.y, u.health + u.shield, u.cooldown))
            .collect();
        let exchange = mothman::engagement::estimate(
            &guards.iter().map(|t| &world.allies[t]).collect::<Vec<_>>(),
            &attackers
                .iter()
                .map(|t| &world.enemies[t])
                .collect::<Vec<_>>(),
            data,
        );
        Ok(Self {
            exchange,
            initial,
            first_proposal: None,
            first_observed_order: None,
            first_cooldown: None,
            proposed_frames: 0,
            unfunded_or_filtered_frames: 0,
            admissions: vec![],
            samples: vec![],
            death_ticks: Default::default(),
            fired_tags: Default::default(),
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

    pub fn structure_tag(
        &self,
        world: &World,
        data: &mothman::world::UnitData,
        [life, shield]: [u32; 2],
    ) -> Result<u64, &'static str> {
        let mut buildings = self
            .attackers
            .iter()
            .filter_map(|t| world.enemies.get(t))
            .filter(|u| data.units.get(&u.kind).is_some_and(|k| k.structure));
        let Some(u) = buildings.next() else {
            return Err("expected a visible enemy building");
        };
        if buildings.next().is_some()
            || life == 0
            || life as f32 > u.health_max
            || shield as f32 > u.shield_max
        {
            return Err("structure vitals require one enemy building and valid life and shields");
        }
        Ok(u.tag)
    }

    pub fn group(&self, index: usize) -> Group {
        Group {
            id: index as u32 + 2,
            value: 1,
            tags: self.guards.clone(),
        }
    }

    pub fn should_leave_raid(
        &self,
        world: &World,
        data: &mothman::world::UnitData,
        sustained: bool,
    ) -> bool {
        if self.guards_lost.is_empty() || !self.confirmed_kills.is_empty() {
            return false;
        }
        let finish = mothman::defense::defended_structure(
            world,
            data,
            &self.guards,
            &self.attackers,
            sustained,
        );
        mothman::engagement::end_raid(
            !self.guards_lost.is_empty(),
            !self.confirmed_kills.is_empty(),
            finish.is_some(),
            finish.unwrap_or(false),
        )
    }

    pub fn fired(&self) -> bool {
        !self.fired_tags.is_empty()
            && self
                .guards
                .iter()
                .all(|t| self.fired_tags.contains(t) || self.guards_lost.contains(t))
    }

    pub fn observe(&mut self, world: &World) {
        let snapshot = |u: &mothman::world::Unit| {
            let order = u
                .orders
                .first()
                .map(|o| (o.ability, o.target_tag().unwrap_or(0), o.point_xy()));
            (u.tag, u.x, u.y, u.health + u.shield, u.cooldown, order)
        };
        let guards: Vec<_> = self
            .guards
            .iter()
            .filter_map(|t| world.allies.get(t))
            .map(snapshot)
            .collect();
        let enemies: Vec<_> = self
            .attackers
            .iter()
            .filter_map(|t| world.enemies.get(t))
            .map(snapshot)
            .collect();
        self.samples
            .push(serde_json::json!([world.tick, guards, enemies]));
        for unit in self.guards.iter().filter_map(|tag| world.allies.get(tag)) {
            if !unit.orders.is_empty() {
                self.first_observed_order.get_or_insert(world.tick);
            }
            if unit.cooldown > 0.0 {
                self.first_cooldown.get_or_insert(world.tick);
                self.fired_tags.insert(unit.tag);
            }
        }
        for tag in &world.dead_units {
            if self.guards.contains(tag) || self.attackers.contains(tag) {
                self.death_ticks.entry(*tag).or_insert(world.tick);
            }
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

    pub fn record(
        &mut self,
        tick: u32,
        group: &Group,
        batch: &Batch,
        traces: &[mothman::scheduler::CommandTrace],
    ) {
        let mut proposed = false;
        for trace in traces.iter().filter(|t| t.source == group.id) {
            proposed = true;
            let omissions: Vec<_> = trace
                .omissions
                .iter()
                .map(|o| (o.tag, format!("{:?}", o.reason)))
                .collect();
            self.admissions.push(serde_json::json!({
                "tick":tick,"ability":trace.ability,"target":goal(trace.target),"proposed":trace.proposed_tags,
                "eligible":trace.eligible_tags,"admitted":trace.admitted_tags,"omissions":omissions
            }));
        }
        if proposed {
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
                    self.orders.push(serde_json::json!([
                        tick,
                        ability,
                        tags,
                        goal(*target),
                        queue
                    ]));
                }
            }
        }
    }
}
