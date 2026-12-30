//! Use a range advantage while a ground unit reloads.
use super::*;

pub fn can_kite(
    longer_reach: bool,
    keeps_pace: bool,
    covered: bool,
    losing_alone: bool,
    busy: bool,
    reloading: bool,
) -> bool {
    reloading && !busy && longer_reach && (keeps_pace || covered || losing_alone)
}

/// A local auto-attack can leave its point order behind it. Only allow the
/// return to the same footprint or resuming an attack-move. Without dispatch
/// history, treat any second order as intentional.
pub(super) fn available(unit: &Unit, protected: bool) -> bool {
    let [_, tail] = unit.orders.as_slice() else {
        return unit.orders.len() < 2;
    };
    let Some((x, y)) = tail.point_xy() else {
        return false;
    };
    let nearby = distance_sq(xy(unit), (x.into(), y.into())) <= f64::from(2. * unit.radius).powi(2);
    may_resume(
        protected,
        matches!(tail.ability, ATTACK | 3674),
        tail.ability == MOVE && nearby,
    )
}

pub fn may_resume(protected: bool, attack_move: bool, at_origin: bool) -> bool {
    !protected && (attack_move || at_origin)
}

pub(super) fn kite(
    frame: &FramePerception<'_>,
    data: &UnitData,
    map: &MapInfo,
    unit: &Unit,
    enemies: &[&Unit],
    hazards: &[Hazard],
) -> Option<Proposal> {
    let kind = &data.units[&unit.kind];
    if unit.flying || kind.movement_speed <= 0. || kind.ground_range.max(kind.air_range) <= 0. {
        return None;
    }
    let wounded = unit.health + unit.shield < unit.health_max + unit.shield_max;
    let start = xy(unit);
    let busy = |target: &Unit| {
        unit.orders
            .first()
            .is_some_and(|o| !matches!(o.ability, ATTACK | 3674) || !o.targets_unit(target.tag))
    };
    let target = enemies
        .iter()
        .copied()
        .filter(|e| {
            targetable(e)
                && e.health > 0.
                && !crate::perception::worker(e)
                && in_reach(unit, kind, e)
                && data.units.get(&e.kind).is_some_and(|foe| {
                    !foe.structure
                        && (ground_range(e, foe) > 0.
                            || (kind.ground_range > splash::BLAST
                                && !busy(e)
                                && contact_threat(frame.world, e)))
                })
        })
        .min_by(|a, b| by_distance(start, a, b))?;
    let foe = &data.units[&target.kind];
    let range = weapon_range(kind, target);
    // A contact explosive has no ordinary weapon range in the catalog.
    // Open space during reload without changing a ready unit's shot.
    if contact_threat(frame.world, target) && !busy(target) && range > splash::BLAST {
        return contact::reload_step(unit, kind, target, map, hazards);
    }
    let incoming = ground_range(target, foe);
    let keeps_pace = !target.flying && kind.movement_speed >= foe.movement_speed;
    let exposed = in_reach(target, foe, unit);
    if !keeps_pace && (!exposed || range <= incoming) {
        return None;
    }
    let mut support = frame.query_radius(
        Units::Allies,
        target.x,
        target.y,
        range + target.radius + frame.max_ally_radius,
    );
    support.retain(|a| covers(a, target, data));
    let covered = wounded
        && exposed
        && support.iter().any(|a| {
            a.tag != unit.tag
                && a.progress >= 1.
                && !data.units[&a.kind].structure
                && a.health + a.shield > unit.health + unit.shield
        });
    let finish = finish_first(&support, data, unit, target, enemies);
    let losing_alone = exposed && support.len() == 1 && finish == Some(false);
    if !can_kite(
        range > incoming,
        keeps_pace,
        covered,
        losing_alone,
        busy(target),
        unit.cooldown > READY_COOLDOWN,
    ) {
        return None;
    }

    // SC2 reports speed per normal game second, which contains 16 loops.
    // Keep the current target in range even if it stops advancing.
    let reach = f64::from(range + unit.radius + target.radius);
    let separation = distance_sq(start, xy(target)).sqrt();
    if finish == Some(true) {
        return None;
    }
    let angle = direction(xy(target), start);
    let valid = |dest| {
        map.walkable(start, dest)
            && clear_footprint(frame.world, data, dest)
            && opens_hazards(start, dest, unit, hazards)
            && !enemies.iter().any(|e| {
                data.units.get(&e.kind).is_some_and(|k| {
                    let reach = ground_range(e, k);
                    reach > 0.
                        && distance_sq(dest, xy(e))
                            < distance_sq(start, xy(e))
                                .min(f64::from(reach + e.radius + unit.radius).powi(2))
                })
            })
    };
    let travel = f64::from(kind.movement_speed * unit.cooldown / 16.).min(2. * STRIDE);
    let dest = if keeps_pace {
        let stride = (reach - separation).min(travel);
        if stride <= 0. || stride < f64::from(unit.radius) {
            return None;
        }
        let dest = step(start, angle, stride);
        valid(dest).then_some(dest)?
    } else {
        let danger = f64::from(incoming + unit.radius + target.radius);
        // With cover, a short move can transfer fire to the healthier ally.
        // Alone, use as much of the range advantage as the reload allows.
        let (edge, limit) = if losing_alone {
            (reach, travel)
        } else {
            ((danger + f64::from(unit.radius) / 2.).min(reach), STRIDE)
        };
        relief_steps(frame, unit, target, danger, edge, limit).find(|&p| valid(p))?
    };
    let mut order = move_proposal(vec![unit.tag], dest);
    order.intent = Intent::Routine;
    Some(order)
}

// Intersect each ray with the desired range circle, nearest to straight
// back first. SC2 steers around teammates. Keep their centers clear and
// leave room for both footprints at the destination.
fn relief_steps(
    frame: &FramePerception<'_>,
    unit: &Unit,
    target: &Unit,
    danger: f64,
    edge: f64,
    limit: f64,
) -> impl Iterator<Item = Point> {
    let start = xy(unit);
    let center = xy(target);
    let angle = direction(center, start);
    let separation = distance_sq(start, center).sqrt();
    let radius = f64::from(unit.radius);
    let nearby = frame.query_radius(
        Units::Allies,
        unit.x,
        unit.y,
        limit as f32 + unit.radius + frame.max_ally_radius,
    );
    [0, 1, -1, 2, -2, 3, -3, 4, -4]
        .into_iter()
        .map(move |offset| {
            let turn = f64::from(offset) * FRAC_PI_8;
            let stride =
                (edge * edge - (separation * turn.sin()).powi(2)).sqrt() - separation * turn.cos();
            step(start, angle + turn, limit.min(stride))
        })
        .filter(move |&point| {
            distance_sq(point, center) > danger.powi(2)
                && distance_sq(point, start) > radius.powi(2)
                && nearby.iter().all(|a| {
                    a.tag == unit.tag
                        || a.flying
                        || (distance_sq(point, xy(a)) > f64::from(a.radius + unit.radius).powi(2)
                            && crate::perception::clears(start, point, xy(a), f64::from(a.radius)))
                })
        })
}

fn covers(a: &Unit, b: &Unit, data: &UnitData) -> bool {
    a.health > 0.
        && !a.hallucination
        && !a.lifted()
        && data.units.get(&a.kind).is_some_and(|k| in_reach(a, k, b))
}

// Compare sustained fire in this local fight. Unknown weapons leave the
// decision to the range and movement checks. An order is no guarantee of a hit.
fn finish_first(
    support: &[&Unit],
    data: &UnitData,
    unit: &Unit,
    target: &Unit,
    enemies: &[&Unit],
) -> Option<bool> {
    let attackers: Vec<_> = enemies
        .iter()
        .copied()
        .filter(|e| covers(e, unit, data))
        .collect();
    let (kill, _) = crate::engagement::exposure(support, &[target], data)?;
    let (loss, _) = if target.flying {
        crate::engagement::focused_fire(&attackers, &[unit], data, true)?
    } else {
        crate::engagement::exposure(&attackers, &[unit], data)?
    };
    if let [attacker] = attackers.as_slice()
        && let Some(window) = crate::perception::fire_window(attacker, &data.units[&attacker.kind])
        && window < loss
    {
        return Some(true);
    }
    Some(kill < loss)
}
