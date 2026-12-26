//! Diagnostic evidence for build orders refused after dispatch. A nearby unit
//! at the time of the error need not have caused it.
use mothman::{
    actions::{Action, ActionError, Target},
    runtime::Primary,
    world::{UnitData, World},
};
use serde_json::json;
use std::collections::VecDeque;

// Matchplay telemetry only. The decision path keeps its existing refusal history.
#[derive(Default)]
pub(super) struct PendingSites(VecDeque<PendingSite>);

struct PendingSite {
    tick: u32,
    ability: u32,
    actor: u64,
    point: (f32, f32),
}

impl PendingSites {
    pub(super) fn record(&mut self, tick: u32, data: &UnitData, action: &Action) {
        let Action::UnitCommand {
            ability,
            tags,
            target: Target::Point { x, y },
            ..
        } = action
        else {
            return;
        };
        if !data
            .units
            .values()
            .any(|u| u.structure && u.ability == *ability)
        {
            return;
        }
        for &actor in tags {
            if self.0.len() == 64 {
                self.0.pop_front();
            }
            self.0.push_back(PendingSite {
                tick,
                ability: *ability,
                actor,
                point: (*x, *y),
            });
        }
    }

    pub(super) fn advance(&mut self, world: &World, data: &UnitData) {
        self.0.retain(|site| {
            world.tick.saturating_sub(site.tick) < 224
                && !world.allies.values().any(|u| {
                    u.health > 0.
                        && (u.x, u.y) == site.point
                        && data
                            .units
                            .get(&u.kind)
                            .is_some_and(|kind| kind.structure && kind.ability == site.ability)
                })
        });
    }

    pub(super) fn refusal(
        &mut self,
        world: &World,
        data: &UnitData,
        err: &ActionError,
        confirmed: Option<Primary>,
    ) -> Option<serde_json::Value> {
        let result = err.result?;
        if !result.placement_error()
            || !data
                .units
                .values()
                .any(|u| u.structure && Some(u64::from(u.ability)) == err.ability)
        {
            return None;
        }
        let mut matches = self.0.iter().enumerate().filter(|(_, site)| {
            Some(site.actor) == err.unit_tag && Some(u64::from(site.ability)) == err.ability
        });
        // A long walk can outlast the sample window. The runtime keeps
        // the primary order and checks all attempts for a common point.
        let (status, site) = match (matches.next(), matches.next(), confirmed) {
            (
                index,
                _,
                Some(Primary {
                    tick,
                    ability,
                    target: Target::Point { x, y },
                    ..
                }),
            ) => {
                if let Some((i, _)) = index {
                    self.0.remove(i);
                }
                (
                    "common_point",
                    Some(PendingSite {
                        tick,
                        ability,
                        actor: err.unit_tag?,
                        point: (x, y),
                    }),
                )
            }
            (Some((index, _)), None, _) => ("one_pending", self.0.remove(index)),
            (Some(_), Some(_), _) => ("ambiguous", None),
            _ => ("missing", None),
        };
        let overlap = site.as_ref().map(|site| {
            let (x, y) = site.point;
            // Raw ground-unit radii intersecting the one-tile area at the
            // requested point. The engine's full build footprint is unavailable.
            let near_center = |u: &&mothman::world::Unit| {
                let dx = ((u.x - x).abs() - 0.5).max(0.);
                let dy = ((u.y - y).abs() - 0.5).max(0.);
                u.tag != site.actor
                    && u.health > 0.
                    && !u.flying
                    && !world.dead_units.contains(&u.tag)
                    && u.radius > 0.
                    && dx.hypot(dy) < u.radius
            };
            let mut tags: Vec<_> = world
                .allies
                .values()
                .chain(
                    world
                        .enemies
                        .values()
                        .filter(|u| mothman::perception::enemy_visible(world, u)),
                )
                .chain(
                    world
                        .neutral
                        .values()
                        .filter(|u| world.visibility(u.x, u.y) == Some(2)),
                )
                .filter(near_center)
                .map(|u| u.tag)
                .collect();
            tags.sort_unstable();
            tags.truncate(8);
            tags
        });
        Some(json!({
            "tick": world.tick,
            "ability": err.ability,
            "actor": err.unit_tag,
            "code": result.0,
            "match": status,
            "dispatch_tick": site.as_ref().map(|s| s.tick),
            "point": site.map(|s| s.point),
            "visible_center_tile_overlap": overlap,
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Unit, UnitType};
    #[test]
    fn deferred_placement_samples_retire_foundations_and_keep_ambiguous_points_unset() {
        let mut pending = PendingSites::default();
        let mut data = UnitData::default();
        data.units.insert(
            60,
            UnitType {
                ability: 881,
                structure: true,
                ..Default::default()
            },
        );
        let command = |x| Action::UnitCommand {
            ability: 881,
            tags: vec![1],
            target: Target::Point { x, y: 3. },
            queue: false,
        };
        let error = ActionError {
            unit_tag: Some(1),
            ability: Some(881),
            result: Some(mothman::actions::ActionResult(44)),
        };
        let mut world = World {
            tick: 12,
            ..Default::default()
        };
        pending.record(8, &data, &command(5.));
        world.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 60,
                x: 5.,
                y: 3.,
                health: 10.,
                ..Default::default()
            },
        );
        pending.advance(&world, &data);
        pending.record(12, &data, &command(8.));
        world.tick = 24;
        world.enemies.insert(
            3,
            Unit {
                tag: 3,
                x: 8.75,
                y: 3.,
                radius: 0.5,
                health: 10.,
                ..Default::default()
            },
        );
        pending.advance(&world, &data);
        let sample = pending.refusal(&world, &data, &error, None).unwrap();
        assert_eq!(sample["match"], "one_pending");
        assert_eq!(sample["dispatch_tick"], 12);
        assert_eq!(sample["point"], json!([8., 3.]));
        assert_eq!(sample["visible_center_tile_overlap"], json!([3]));
        assert_eq!(
            pending.refusal(&world, &data, &error, None).unwrap()["match"],
            "missing"
        );

        pending.record(24, &data, &command(8.));
        pending.record(28, &data, &command(9.));
        world.tick = 32;
        let sample = pending.refusal(&world, &data, &error, None).unwrap();
        assert_eq!(sample["match"], "ambiguous");
        assert!(sample["point"].is_null());
        assert!(sample["visible_center_tile_overlap"].is_null());

        world.tick = 356;
        pending.advance(&world, &data);
        assert!(pending.0.is_empty());
        let order = Primary {
            tick: 28,
            source: 1,
            ability: 881,
            target: Target::Point { x: 9., y: 3. },
        };
        let sample = pending.refusal(&world, &data, &error, Some(order)).unwrap();
        assert_eq!(sample["match"], "common_point");
        assert_eq!(sample["point"], json!([9., 3.]));
        assert_eq!(sample["dispatch_tick"], 28);
    }
}
