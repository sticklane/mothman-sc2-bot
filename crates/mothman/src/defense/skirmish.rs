//! A short step during weapon recovery, when the operation can yield ground.
//! Every observation can restore normal targeting.
use super::*;

/// An attack that lost its target needs a fresh decision. Shared fire and
/// a queued follow-up both have a reason to stay on the current order.
pub fn may_break_chase(unit_attack: bool, mobile: bool, shared: bool, queued: bool) -> bool {
    unit_attack && mobile && !shared && !queued
}

/// Raw movement speed is in distance per normal game second. Reserve
/// half the remaining reload for the return leg. This is a path length
/// estimate, since turning, blockers and moving targets change the timing.
fn return_stride(speed: f32, cooldown: f32) -> f64 {
    const LOOPS_PER_GAME_SECOND: f64 = 16.;
    if !speed.is_finite() || !cooldown.is_finite() || speed <= 0. || cooldown <= 0. {
        return 0.;
    }
    STRIDE.min(f64::from(speed) * f64::from(cooldown) / (2. * LOOPS_PER_GAME_SECOND))
}

pub(super) struct Retreat<'a> {
    pub world: &'a World,
    pub data: &'a UnitData,
    pub map: &'a MapInfo,
    pub prior: &'a [Proposal],
    pub break_chase: bool,
}

impl Retreat<'_> {
    fn solo_attack(&self, actor: &Unit, allies: &[&Unit], threats: &[&Unit]) -> bool {
        let Some(order) = actor.orders.first() else {
            return false;
        };
        let Some(target) = threats.iter().find(|e| order.targets_unit(e.tag)) else {
            return false;
        };
        let kind = &self.data.units[&target.kind];
        let shared = allies.iter().any(|u| {
            u.tag != actor.tag
                && u.orders
                    .first()
                    .is_some_and(|o| matches!(o.ability, ATTACK | 3674) && o.target == order.target)
        });
        may_break_chase(
            matches!(order.ability, ATTACK | 3674) && order.unit_target().is_some(),
            !kind.structure && kind.movement_speed > 0.,
            shared,
            actor.orders.len() > 1,
        )
    }
    pub(super) fn fallback(
        &self,
        tags: &[u64],
        enemies: &[&Unit],
        hazards: &[Hazard],
    ) -> Vec<Proposal> {
        let world = self.world;
        let data = self.data;
        let mut remaining: Vec<_> = tags.iter().filter_map(|t| world.allies.get(t)).collect();
        let mut obstacles = hazards.to_vec();
        let mut opponents = Vec::new();
        for &enemy in enemies {
            if !targetable(enemy) || enemy.health <= 0. {
                continue;
            }
            let Some(foe) = data.units.get(&enemy.kind) else {
                return Vec::new();
            };
            // A bare bunker profile cannot tell us whether it has a garrison.
            // Leave it and armed emplacements in the conservative estimator.
            if foe.structure
                && enemy.kind != 24
                && foe.weapons.is_empty()
                && foe.ground_range == 0.
                && foe.air_range == 0.
            {
                if !enemy.flying {
                    obstacles.push(Hazard {
                        point: xy(enemy),
                        radius: f64::from(enemy.radius),
                    });
                }
            } else {
                opponents.push(enemy);
            }
        }
        let near = |a: &Unit, enemy: &Unit| {
            let reach = weapon_range(&data.units[&enemy.kind], a).max(
                data.units
                    .get(&a.kind)
                    .map_or(0., |k| weapon_range(k, enemy)),
            );
            distance_sq(xy(a), xy(enemy))
                <= (f64::from(a.radius + enemy.radius + reach) + STRIDE).powi(2)
        };
        // Connect both sides through local weapon contacts. Each unit can
        // contribute to one exchange, even when it can reach several targets.
        let mut proposals = Vec::new();
        while let Some(first) = remaining.pop() {
            let mut allies = vec![first];
            let mut threats = Vec::new();
            let mut i = 0;
            while i < allies.len() {
                let actor = allies[i];
                for enemy in opponents.extract_if(.., |e| near(actor, e)) {
                    threats.push(enemy);
                    allies.extend(remaining.extract_if(.., |a| near(a, enemy)));
                }
                i += 1;
            }
            if let Some(proposal) = self.withdraw(&allies, &threats, &obstacles) {
                proposals.push(proposal);
            }
        }
        proposals
    }

    fn withdraw(
        &self,
        allies: &[&Unit],
        threats: &[&Unit],
        hazards: &[Hazard],
    ) -> Option<Proposal> {
        let Self {
            world,
            data,
            map,
            prior,
            ..
        } = *self;
        let exchange = crate::engagement::estimate(allies, threats, data)?;
        if !exchange.prefer_exit(true) {
            return None;
        }
        let mut actors = vec![];
        for &a in allies {
            let committed = prior.iter().any(|p| p.tags.contains(&a.tag))
                || a.orders.len() > 1
                || a.orders
                    .first()
                    .is_some_and(|o| !matches!(o.ability, ATTACK | 3674));
            if a.flying
                || (self.break_chase && !self.solo_attack(a, allies, threats))
                || !crate::engagement::reload_step(
                    a.cooldown > READY_COOLDOWN,
                    threats.iter().any(|e| in_reach(e, &data.units[&e.kind], a)),
                    committed,
                    overlapping(a, hazards),
                )
            {
                continue;
            }
            actors.push(a);
        }
        if actors.is_empty() {
            return None;
        }
        let clearance = |p: Point| {
            threats
                .iter()
                .filter_map(|e| {
                    let reach = data.units[&e.kind].ground_range;
                    (reach > 0.).then(|| distance_sq(p, xy(e)).sqrt() - f64::from(reach + e.radius))
                })
                .fold(f64::INFINITY, f64::min)
        };
        // A common destination must improve clearance for every selected tag.
        // Avoid issuing a sequence of redundant moves as the formation travels.
        let n = actors.len() as f64;
        let center = actors.iter().fold((0., 0.), |(x, y), a| {
            (x + f64::from(a.x) / n, y + f64::from(a.y) / n)
        });
        let budget = |a: &Unit| return_stride(data.units[&a.kind].movement_speed, a.cooldown);
        let stride = if self.break_chase {
            actors.iter().map(|a| budget(a)).fold(STRIDE, f64::min)
        } else {
            STRIDE
        };
        let point = (0..16)
            .map(|i| step(center, f64::from(i) * FRAC_PI_8, stride))
            .filter(|&p| {
                clear_footprint(world, data, p)
                    && actors.iter().all(|a| {
                        let start = xy(a);
                        clearance(p) > clearance(start)
                            && distance_sq(start, p)
                                <= (if self.break_chase {
                                    budget(a)
                                } else {
                                    2. * STRIDE
                                })
                                .powi(2)
                                    + 1e-9
                            && map.walkable(start, p)
                            && opens_hazards(start, p, a, hazards)
                    })
            })
            .max_by(|&a, &b| clearance(a).total_cmp(&clearance(b)))?;
        Some(move_proposal(actors.iter().map(|u| u.tag).collect(), point))
    }
}

/// Bring idle support into the current exchange. Aim at the ally already
/// in contact so a fleeing target cannot pull the squad across the map.
pub(super) fn support(
    frame: &FramePerception<'_>,
    data: &UnitData,
    map: &MapInfo,
    tags: &[u64],
    enemies: &[&Unit],
    hazards: &[Hazard],
    prior: &[Proposal],
) -> Vec<Proposal> {
    let world = frame.world;
    let allies: Vec<_> = tags
        .iter()
        .filter_map(|tag| world.allies.get(tag))
        .collect();
    let mut actions = vec![];
    for actor in &allies {
        let Some(kind) = data.units.get(&actor.kind) else {
            continue;
        };
        if actor.flying
            || actor.hallucination
            || actor.health <= 0.
            || kind.movement_speed <= 0.
            || !actor.orders.is_empty()
            || actor.cooldown > READY_COOLDOWN
            || overlapping(actor, hazards)
            || prior.iter().any(|p| p.tags.contains(&actor.tag))
            || enemies.iter().any(|e| in_reach(actor, kind, e))
        {
            continue;
        }
        let start = xy(actor);
        let anchors = allies.iter().copied().filter(|ally| {
            ally.tag != actor.tag
                && !ally.flying
                && !ally.hallucination
                && ally.health > 0.
                && distance_sq(start, xy(ally)) <= DEFENSE_PERIMETER.powi(2)
                && enemies.iter().any(|e| {
                    targetable(e)
                        && e.health > 0.
                        && weapon_range(kind, e) > 0.
                        && data
                            .units
                            .get(&e.kind)
                            .is_some_and(|foe| in_reach(e, foe, ally))
                        && distance_sq(xy(ally), xy(e)) < distance_sq(start, xy(e))
                })
        });
        let Some(anchor) = anchors.min_by(|a, b| by_distance(start, a, b)) else {
            continue;
        };
        let dest = xy(anchor);
        let length = distance_sq(start, dest).sqrt() - f64::from(actor.radius + anchor.radius);
        if length <= 0. {
            continue;
        }
        let point = step(start, direction(start, dest), length.min(STRIDE));
        if map.walkable(start, point)
            && opens_hazards(start, point, actor, hazards)
            && clear_footprint(world, data, point)
        {
            let mut order = move_proposal(vec![actor.tag], point);
            order.intent = Intent::Routine;
            actions.push(order);
        }
    }
    actions
}
