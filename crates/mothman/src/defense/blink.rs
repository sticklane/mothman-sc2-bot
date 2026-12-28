//! Spend Blink on an exposed, wounded Stalker that can keep firing from
//! cover. The separate assault experiment also supports offensive casts.
use super::*;
use std::collections::HashMap;

const BLINK: u32 = 3687;
pub(super) const BLINK_TECH: u32 = 87;
const STALKER: u32 = 74;
const SIEGED: u32 = 32;
const RANGE: f32 = 8.;
// Orders take effect after the decision loop. A new order exactly 160
// loops after the previous decision can still reach SC2 during cooldown.
const RESERVE: u32 = 160;

#[derive(Default)]
pub(crate) struct Casts(HashMap<u64, Cast>);

#[derive(Clone, Copy)]
struct Cast {
    tick: u32,
    offensive: bool,
}

impl Casts {
    pub(crate) fn accepted(&mut self, ability: u32, tick: u32, intent: Intent, tags: &[u64]) {
        if matches!(ability, BLINK | 1442) {
            let cast = Cast {
                tick,
                offensive: intent == Intent::Routine,
            };
            self.0.extend(tags.iter().map(|&tag| (tag, cast)));
        }
    }

    pub(crate) fn expire(&mut self, tick: u32) {
        self.0
            .retain(|_, cast| tick.saturating_sub(cast.tick) <= RESERVE);
    }

    // Only the committed Stalkers prefer guns. Unreachable guns must
    // never suppress an available shot against the screen.
    pub(super) fn targets(
        &self,
        shooters: &[(&Unit, &UnitType)],
        enemies: &[&Unit],
    ) -> bonus_fire::Assignments {
        let mut result = bonus_fire::Assignments::new();
        for &(actor, kind) in shooters {
            if actor.kind != STALKER || !self.0.get(&actor.tag).is_some_and(|cast| cast.offensive) {
                continue;
            }
            for &gun in enemies {
                if gun.kind == SIEGED && targetable(gun) && in_reach(actor, kind, gun) {
                    result.entry(actor.tag).or_default().insert(gun.tag);
                }
            }
        }
        result
    }

    pub(super) fn rescue(
        &self,
        frame: &FramePerception<'_>,
        data: &UnitData,
        map: &MapInfo,
        allies: &[&Unit],
        enemies: &[&Unit],
        hazards: &[Hazard],
    ) -> Option<Proposal> {
        let world = frame.world;
        let stalker = data.units.get(&STALKER)?;
        let mut wounded: Vec<_> = allies
            .iter()
            .copied()
            .filter(|actor| {
                actor.kind == STALKER
                    && !actor.hallucination
                    && !actor.flying
                    && !actor.lifted()
                    && actor.health > 0.
                    && actor.health + actor.shield <= actor.health_max
                    && !self.0.contains_key(&actor.tag)
                    && actor.ready.as_ref().is_none_or(|abilities| {
                        abilities.iter().any(|&a| matches!(a, 1442 | BLINK))
                    })
                    && spacing::available(actor, false)
                    && actor
                        .orders
                        .first()
                        .is_none_or(|o| matches!(o.ability, MOVE | ATTACK | 3674))
            })
            .collect();
        wounded.sort_unstable_by(|a, b| {
            (a.health + a.shield)
                .total_cmp(&(b.health + b.shield))
                .then(a.tag.cmp(&b.tag))
        });
        if wounded.is_empty() {
            return None;
        }
        let threats: Vec<_> = enemies
            .iter()
            .copied()
            .filter_map(|enemy| {
                if enemy.health <= 0. || enemy.lifted() || world.dead_units.contains(&enemy.tag) {
                    return None;
                }
                let kind = data.units.get(&enemy.kind)?;
                (ground_range(enemy, kind) > 0.).then_some((enemy, kind))
            })
            .collect();
        let exposed = |unit: &Unit| {
            threats
                .iter()
                .any(|&(enemy, kind)| in_reach(enemy, kind, unit))
        };
        for actor in wounded {
            if !(exposed(actor) || overlapping(actor, hazards))
                || (actor.cooldown <= READY_COOLDOWN
                    && !overlapping(actor, hazards)
                    && survives_volley(world, data, actor))
            {
                continue;
            }
            // Stay on the same front. A living, healthier group member must
            // already be able to shoot the target from its observed position.
            let targets: Vec<_> = threats
                .iter()
                .map(|&(enemy, _)| enemy)
                .filter(|enemy| {
                    targetable(enemy)
                        && in_reach(actor, stalker, enemy)
                        && allies.iter().any(|ally| {
                            ally.tag != actor.tag
                                && ally.progress >= 1.
                                && ally.health > 0.
                                && ally.health + ally.shield > actor.health + actor.shield
                                && !ally.hallucination
                                && !ally.lifted()
                                && !overlapping(ally, hazards)
                                && data.units.get(&ally.kind).is_some_and(|kind| {
                                    !kind.structure && in_reach(ally, kind, enemy)
                                })
                        })
                })
                .collect();
            if targets.is_empty() {
                continue;
            }
            let safe = |landing: &Unit| {
                !exposed(landing)
                    && !overlapping(landing, hazards)
                    && targets
                        .iter()
                        .any(|&enemy| in_reach(landing, stalker, enemy))
            };
            let start = xy(actor);
            if let Some(order) = actor.orders.first().filter(|o| o.ability == MOVE)
                && let Some((x, y)) = order.point
                && distance_sq(start, (x.into(), y.into())) <= STRIDE.powi(2)
                && map.walkable(start, (x.into(), y.into()))
                && !overlapping(actor, hazards)
                && safe(&Unit {
                    x,
                    y,
                    ..actor.clone()
                })
            {
                continue;
            }
            let Some(point) = rescue_point(frame, data, map, actor, safe) else {
                continue;
            };
            return Some(Proposal {
                tags: vec![actor.tag],
                order: Order {
                    ability: BLINK,
                    point: Some(point),
                    target: 0,
                },
                intent: Intent::Escape,
            });
        }
        None
    }

    pub(super) fn approach(
        &self,
        frame: &FramePerception<'_>,
        data: &UnitData,
        map: &MapInfo,
        tags: &[u64],
        enemies: &[&Unit],
        hazards: &[Hazard],
    ) -> Option<Proposal> {
        let world = frame.world;
        if !world.upgrades.contains(&BLINK_TECH) {
            return None;
        }
        let stalker = data.units.get(&STALKER)?;
        let artillery = data.units.get(&SIEGED)?;
        let mut best = None;
        let mut count = 0;
        for &gun in enemies {
            if gun.kind != SIEGED
                || !targetable(gun)
                || !map.pathable(gun.x, gun.y)
                || world.visibility(gun.x, gun.y) != Some(2)
            {
                continue;
            }
            let mut projected = Vec::new();
            for actor in tags.iter().filter_map(|t| world.allies.get(t)) {
                if actor.kind != STALKER
                    || actor.hallucination
                    || actor.orders.len() > 1
                    || actor.cooldown > READY_COOLDOWN
                    || self.0.contains_key(&actor.tag)
                    || overlapping(actor, hazards)
                    || !in_reach(gun, artillery, actor)
                    || in_reach(actor, stalker, gun)
                {
                    continue;
                }
                let landing = project(actor, gun);
                if map.pathable(landing.x, landing.y)
                    && world.visibility(landing.x, landing.y) == Some(2)
                    && !overlapping(&landing, hazards)
                    && in_reach(&landing, stalker, gun)
                {
                    projected.push(landing);
                }
            }
            // Exclude lone pursuit. SC2 can displace a landing around blockers.
            if projected.len() < 2 || projected.len() <= count {
                continue;
            }
            let ready: Vec<_> = projected.iter().collect();
            if split_fire::lethal_prefix(data, gun, &ready).is_some() {
                count = projected.len();
                best = Some(Proposal {
                    tags: ready.iter().map(|u| u.tag).collect(),
                    order: Order {
                        ability: BLINK,
                        point: Some((gun.x, gun.y)),
                        target: 0,
                    },
                    intent: Intent::Routine,
                });
            }
        }
        best
    }
}

fn rescue_point(
    frame: &FramePerception<'_>,
    data: &UnitData,
    map: &MapInfo,
    actor: &Unit,
    safe: impl Fn(&Unit) -> bool,
) -> Option<(f32, f32)> {
    let start = xy(actor);
    let world = frame.world;
    let mut landing = actor.clone();
    let mut found = None;
    let mut room = 0.;
    // Nearby points win ties. A clear firing angle takes precedence.
    for stride in [STRIDE, 1.5 * STRIDE, 2. * STRIDE, 2.5 * STRIDE, 3. * STRIDE] {
        for index in 0..16 {
            let point = step(start, f64::from(index) * FRAC_PI_8, stride);
            landing.x = point.0 as f32;
            landing.y = point.1 as f32;
            if map.pathable(landing.x, landing.y)
                && world.visibility(landing.x, landing.y) == Some(2)
                && safe(&landing)
                && clear_footprint(world, data, point)
                && !world
                    .allies
                    .values()
                    .chain(
                        world
                            .enemies
                            .values()
                            .filter(|u| crate::perception::enemy_visible(world, u)),
                    )
                    .chain(world.neutral.values())
                    .any(|other| {
                        other.tag != actor.tag
                            && !other.flying
                            && other.health > 0.
                            && distance_sq(point, xy(other))
                                < f64::from(other.radius + actor.radius).powi(2)
                    })
            {
                // Prefer space to the side of the firing line over a crowded
                // landing at its back. Keep the shorter jump on equal clearance.
                let free = world
                    .allies
                    .values()
                    .filter(|u| u.tag != actor.tag && !u.flying && u.health > 0.)
                    .map(|u| distance_sq(point, xy(u)))
                    .fold((2. * STRIDE).powi(2), f64::min);
                if free > room {
                    found = Some((landing.x, landing.y));
                    room = free;
                }
            }
        }
    }
    found
}

fn project(actor: &Unit, gun: &Unit) -> Unit {
    let mut landing = actor.clone();
    let dx = gun.x - actor.x;
    let dy = gun.y - actor.y;
    let distance = dx.hypot(dy);
    let jump = RANGE.min(distance - actor.radius - gun.radius);
    if jump > 0. {
        landing.x += dx * jump / distance;
        landing.y += dy * jump / distance;
    }
    landing
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hold_rescues_only_a_wounded_stalker_with_clear_cover() {
        // A 16-by-4 visibility image from player one.
        let mut image = vec![8, 8, 18, 4, 8, 16, 16, 4, 26, 64];
        image.extend([2; 64]);
        for field in [1, 3, 5, 3, 10] {
            image.splice(0..0, [field << 3 | 2, image.len() as u8]);
        }
        let mut world = World::decode(&image, 1).unwrap();
        let mut memory = Memory::default();
        let actor = Unit {
            tag: 1,
            kind: STALKER,
            x: 10.,
            y: 2.,
            radius: 0.5,
            health: 25.,
            health_max: 80.,
            shield_max: 80.,
            progress: 1.,
            cooldown: 15.,
            ..Default::default()
        };
        let ally = Unit {
            tag: 2,
            x: 11.,
            y: 3.,
            health: 80.,
            shield: 80.,
            ..actor.clone()
        };
        let enemy = Unit {
            tag: 3,
            kind: 110,
            x: 13.,
            health: 145.,
            ..actor.clone()
        };
        world.allies.extend([(1, actor), (2, ally)]);
        world.enemies.insert(3, enemy);
        let mut data = UnitData::default();
        data.units.insert(
            STALKER,
            UnitType {
                ground_range: 6.,
                ..Default::default()
            },
        );
        data.units.insert(
            110,
            UnitType {
                ground_range: 4.,
                ..Default::default()
            },
        );
        let open = crate::defense::assault_tests::terrain(true);
        let blocked = crate::defense::assault_tests::terrain(false);
        let empty = std::collections::HashSet::new();
        let queued = std::collections::HashSet::from([1]);
        let run = |world: &World,
                   memory: &Memory,
                   map: &MapInfo,
                   queued: &std::collections::HashSet<u64>,
                   tags: &[u64],
                   directive: Directive| {
            plan_orders(
                &FramePerception::new(world),
                Some(queued),
                Some(memory),
                &data,
                map,
                tags,
                directive,
            )
            .into_iter()
            .find(|p| p.order.ability == BLINK)
        };

        assert!(run(&world, &memory, &open, &empty, &[1, 2], Directive::Hold).is_none());
        world.upgrades.push(BLINK_TECH);
        let proposal = run(&world, &memory, &open, &empty, &[1, 2], Directive::Hold).unwrap();
        assert_eq!(proposal.intent, Intent::Escape);
        assert_eq!(proposal.tags, [1]);
        let fallback = run(
            &world,
            &memory,
            &open,
            &empty,
            &[1, 2],
            Directive::BlinkAssault,
        )
        .expect("offensive mode must still rescue when it has no viable dive");
        assert_eq!(fallback.intent, proposal.intent);
        assert_eq!(fallback.tags, proposal.tags);
        assert_eq!(fallback.order, proposal.order);
        let (x, y) = proposal.order.point.unwrap();
        let landing = Unit {
            x,
            y,
            ..world.allies[&1].clone()
        };
        assert!(in_reach(
            &landing,
            &data.units[&STALKER],
            &world.enemies[&3]
        ));
        assert!(!in_reach(&world.enemies[&3], &data.units[&110], &landing));
        assert!(run(&world, &memory, &blocked, &empty, &[1, 2], Directive::Hold).is_none());
        assert!(run(&world, &memory, &open, &queued, &[1, 2], Directive::Hold).is_none());
        assert!(run(&world, &memory, &open, &empty, &[1], Directive::Hold).is_none());
        assert!(run(&world, &memory, &open, &empty, &[1, 2], Directive::Assault).is_none());
        let mut changed = world.clone();
        changed.allies.get_mut(&1).unwrap().ready = Some(vec![MOVE, ATTACK]);
        assert!(run(&changed, &memory, &open, &empty, &[1, 2], Directive::Hold).is_none());
        let unit = changed.allies.get_mut(&1).unwrap();
        unit.ready = Some(vec![1442]);
        unit.health = unit.health_max;
        unit.shield = unit.shield_max;
        assert!(run(&changed, &memory, &open, &empty, &[1, 2], Directive::Hold).is_none());
        memory
            .blink
            .accepted(BLINK, world.tick, Intent::Escape, &[1]);
        assert!(run(&world, &memory, &open, &empty, &[1, 2], Directive::Hold).is_none());
    }

    #[test]
    fn only_recent_casters_prefer_guns_within_observed_range() {
        let actor = Unit {
            tag: 7,
            kind: STALKER,
            ..Default::default()
        };
        let other = Unit {
            tag: 8,
            ..actor.clone()
        };
        let gun = Unit {
            tag: 1,
            kind: SIEGED,
            x: 6.,
            health: 100.,
            ..Default::default()
        };
        let distant = Unit {
            tag: 2,
            x: 10.,
            ..gun.clone()
        };
        let kind = UnitType {
            ground_range: 6.,
            ..Default::default()
        };
        let shooters = [(&actor, &kind), (&other, &kind)];
        let mut casts = Casts::default();
        casts.accepted(BLINK, 12, Intent::Routine, &[7]);
        casts.accepted(BLINK, 12, Intent::Escape, &[8]);
        casts.accepted(ATTACK, 16, Intent::ReadyShot, &[7, 8]);
        casts.expire(12 + RESERVE);
        assert!(casts.targets(&shooters, &[&distant]).is_empty());
        let selected = casts.targets(&shooters, &[&gun, &distant]);
        assert_eq!(selected.len(), 1);
        assert_eq!(selected[&7], BTreeSet::from([1]));
        casts.expire(13 + RESERVE);
        assert!(casts.targets(&shooters, &[&gun]).is_empty());
    }
}
