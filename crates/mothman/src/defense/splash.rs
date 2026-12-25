//! Estimate shared ground exposure to contact explosives and friendly tank shots.
use super::*;
use std::collections::BTreeMap;

/// Banelings lack an ordinary weapon in ResponseData. Project contact
/// with the nearest ground unit over one normal second, assuming a direct
/// path and stationary defenders. Use the blast radius from
/// lib/plan/multitask-harass-and-proxy.rkt.
pub(super) fn shared_contact(
    frame: &FramePerception<'_>,
    data: &UnitData,
    enemy: &Unit,
) -> Option<Hazard> {
    const BANELING: u32 = 9;
    const BLAST: f32 = 2.2;
    if enemy.kind != BANELING || enemy.flying || enemy.health <= 0. || enemy.hallucination {
        return None;
    }
    let kind = data.units.get(&enemy.kind)?;
    let exposed = |u: &Unit| {
        !u.flying
            && !u.hallucination
            && u.health > 0.
            && !u.lifted()
            && data.units.get(&u.kind).is_some_and(|k| !k.structure)
    };
    let reach = kind.movement_speed + enemy.radius + frame.max_ally_radius;
    let near = frame.nearest_with(Units::Allies, enemy.x, enemy.y, reach, exposed)?;
    let gap = ((near.x - enemy.x).hypot(near.y - enemy.y) - near.radius - enemy.radius).max(0.);
    if gap > kind.movement_speed {
        return None;
    }
    let impact = step(xy(enemy), direction(xy(enemy), xy(near)), gap.into());
    frame
        .query_radius(
            Units::Allies,
            impact.0 as f32,
            impact.1 as f32,
            BLAST + frame.max_ally_radius,
        )
        .into_iter()
        .filter(|u| exposed(u) && distance_sq(impact, xy(u)) <= f64::from(BLAST + u.radius).powi(2))
        .nth(1)
        .map(|_| Hazard {
            point: impact,
            radius: BLAST.into(),
        })
}

/// Only consider shooters left after the shared threats have been assigned.
/// A common destination must clear every member's footprint. Let isolated
/// shooters keep firing instead of spending a move command on each one.
pub(super) fn withdraw(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    danger: &[Hazard],
    shooters: &mut Vec<(&Unit, &UnitType)>,
    proposals: &mut Vec<Proposal>,
) -> bool {
    let mut away = Vec::new();
    for &(unit, kind) in shooters.iter() {
        if unit.flying
            || kind.movement_speed <= 0.
            || !overlapping(unit, danger)
            || unit.orders.len() > 1
        {
            continue;
        }
        if let Some(point) = escape(world, data, map, unit, danger) {
            away.push((unit, point));
        }
    }
    let mut withdrawn = BTreeSet::new();
    for &(_, dest) in &away {
        let moving: Vec<_> = away
            .iter()
            .filter_map(|&(unit, _)| {
                let start = xy(unit);
                (!withdrawn.contains(&unit.tag)
                    && distance_sq(start, dest) <= (STRIDE * 2.).powi(2)
                    && opens_hazards(start, dest, unit, danger)
                    && danger.iter().all(|h| {
                        distance_sq(h.point, dest) >= (h.radius + f64::from(unit.radius)).powi(2)
                    })
                    && map.walkable(start, dest))
                .then_some(unit.tag)
            })
            .collect();
        if moving.len() >= 2 {
            withdrawn.extend(moving.iter().copied());
            proposals.push(move_proposal(moving, dest));
        }
    }
    shooters.retain(|(unit, _)| !withdrawn.contains(&unit.tag));
    !withdrawn.is_empty()
}

// Tank rings from lib/sc2-unit-tester-lotv.rkt.
const OUTER: f32 = 1.25;

// Count exposure in quarter hits. The impact is at the target's center.
pub fn quarters(target: &Unit, ally: &Unit) -> u32 {
    if ally.flying || ally.health <= 0. || ally.hallucination {
        return 0;
    }
    let edge = (target.x - ally.x).hypot(target.y - ally.y) - ally.radius;
    if edge <= 0.47 {
        4
    } else if edge <= 0.78 {
        2
    } else if edge <= OUTER {
        1
    } else {
        0
    }
}

/// Return true only for a reachable threat with strictly less friendly exposure.
pub fn safer_shot(current: u32, alternative: u32, armed: bool, reachable: bool) -> bool {
    armed && reachable && alternative < current
}

pub(super) struct Exposure(BTreeMap<u64, u32>);

impl Exposure {
    pub(super) fn new(frame: &FramePerception<'_>, enemies: &[&Unit]) -> Self {
        Self(
            enemies
                .iter()
                .filter(|e| !e.flying)
                .map(|enemy| {
                    let risk = frame
                        .query_radius(
                            Units::Allies,
                            enemy.x,
                            enemy.y,
                            OUTER + frame.max_ally_radius,
                        )
                        .iter()
                        .map(|a| quarters(enemy, a))
                        .sum();
                    (enemy.tag, risk)
                })
                .collect(),
        )
    }

    // Keep the original focus assignment for everyone except deployed tanks
    // that have a strictly safer armed target already in range.
    pub(super) fn redirect(
        &self,
        frame: &FramePerception<'_>,
        data: &UnitData,
        enemies: &[&Unit],
        original: &Unit,
        tags: &mut Vec<u64>,
        proposals: &mut Vec<Proposal>,
    ) {
        let Some(&risk) = self.0.get(&original.tag) else {
            return;
        };
        if risk == 0 {
            return;
        }
        let world = frame.world;
        let mut redirects = BTreeMap::<u64, Vec<u64>>::new();
        tags.retain(|&tag| {
            let unit = &world.allies[&tag];
            if unit.kind != 32 {
                return true;
            }
            let best = enemies
                .iter()
                .copied()
                .filter(|enemy| {
                    !enemy.flying
                        && targetable(enemy)
                        && enemy.health > 0.
                        && safer_shot(
                            risk,
                            self.0[&enemy.tag],
                            data.units
                                .get(&enemy.kind)
                                .is_some_and(|k| k.ground_range > 0. || k.air_range > 0.),
                            in_reach(unit, &data.units[&unit.kind], enemy),
                        )
                })
                .min_by_key(|e| {
                    (
                        self.0[&e.tag],
                        !already_attacking(world, &[tag], e.tag),
                        e.tag,
                    )
                });
            let Some(target) = best else {
                return true;
            };
            if !already_attacking(world, &[tag], target.tag) {
                redirects.entry(target.tag).or_default().push(tag);
            }
            false
        });
        for (target, tags) in redirects {
            proposals.push(Proposal {
                tags,
                order: Order {
                    ability: ATTACK,
                    target,
                    point: None,
                },
                intent: Intent::ReadyShot,
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn splash_falloff_counts_ground_hitboxes() {
        let target = Unit::default();
        let mut ally = Unit {
            radius: 0.5,
            health: 45.,
            ..Unit::default()
        };
        for (x, expected) in [(0.9, 4), (1.1, 2), (1.5, 1), (1.75, 1), (1.76, 0)] {
            ally.x = x;
            assert_eq!(quarters(&target, &ally), expected);
        }
        ally.x = 0.8;
        ally.flying = true;
        assert_eq!(quarters(&target, &ally), 0);
    }

    #[test]
    fn protects_unassigned_ally_without_redirecting_infantry_or_repeating_orders() {
        let mut w = World::default();
        for (tag, kind, x) in [(1, 32, 0.), (2, 48, 3.), (3, 45, 8.)] {
            w.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x,
                    health: 45.,
                    radius: 0.375,
                    ..Unit::default()
                },
            );
        }
        for (tag, x) in [(4, 7.), (5, 10.), (6, 1.)] {
            w.enemies.insert(
                tag,
                Unit {
                    tag,
                    kind: 73,
                    x,
                    health: 80.,
                    ..Unit::default()
                },
            );
        }
        let mut data = UnitData::default();
        for (kind, ground_range) in [(32, 13.), (48, 5.), (73, 1.)] {
            data.units.insert(
                kind,
                UnitType {
                    ground_range,
                    ..UnitType::default()
                },
            );
        }
        let shots = |w: &World| {
            let frame = FramePerception::new(w);
            let enemies = w.enemies.values().collect::<Vec<_>>();
            let mut tags = vec![1, 2];
            let mut new = vec![];
            Exposure::new(&frame, &enemies).redirect(
                &frame,
                &data,
                &enemies,
                &w.enemies[&4],
                &mut tags,
                &mut new,
            );
            (tags, new)
        };
        let (remaining, redirected) = shots(&w);
        assert_eq!(remaining, [2]);
        assert_eq!(redirected.len(), 1);
        assert_eq!(redirected[0].order.target, 5);
        assert_eq!(redirected[0].tags, [1]);
        w.allies
            .get_mut(&1)
            .unwrap()
            .orders
            .push(redirected[0].order.clone());
        assert_eq!(shots(&w), (vec![2], vec![]));
        w.enemies.remove(&5);
        assert_eq!(shots(&w), (vec![1, 2], vec![]));
    }
}
