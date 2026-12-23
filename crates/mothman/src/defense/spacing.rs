//! Use a range advantage while a ground weapon reloads.
use super::*;

pub fn can_kite(longer_reach: bool, keeps_pace: bool, busy: bool, reloading: bool) -> bool {
    reloading && !busy && longer_reach && keeps_pace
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
    if unit.health >= unit.health_max && unit.shield >= unit.shield_max {
        return None;
    }
    if unit.flying || kind.movement_speed <= 0. || kind.ground_range <= 0. {
        return None;
    }
    let start = xy(unit);
    let target = enemies
        .iter()
        .copied()
        .filter(|e| {
            !e.flying
                && targetable(e)
                && e.health > 0.
                && !crate::perception::worker(e)
                && in_reach(unit, kind, e)
                && data
                    .units
                    .get(&e.kind)
                    .is_some_and(|foe| foe.ground_range > 0. && !foe.structure)
        })
        .min_by(|a, b| by_distance(start, a, b))?;
    let foe = &data.units[&target.kind];
    let busy = unit.orders.len() > 1
        || unit
            .orders
            .first()
            .is_some_and(|o| !matches!(o.ability, ATTACK | 3674) || o.target != target.tag);
    if !can_kite(
        kind.ground_range > foe.ground_range,
        kind.movement_speed >= foe.movement_speed,
        busy,
        unit.cooldown > READY_COOLDOWN,
    ) {
        return None;
    }

    // SC2 reports speed per normal game second, which contains 16 loops.
    // Keep the current target in range even if it stops advancing.
    let reach = f64::from(kind.ground_range + unit.radius + target.radius);
    let separation = distance_sq(start, xy(target)).sqrt();
    // Only spend a command on a shooter the pursuer could hit this cycle.
    let danger =
        foe.ground_range + unit.radius + target.radius + foe.movement_speed * unit.cooldown / 16.;
    if separation > f64::from(danger) {
        return None;
    }
    if finish_first(frame, data, unit, target, enemies) == Some(true) {
        return None;
    }
    let margin = reach - separation;
    let travel = f64::from(kind.movement_speed * unit.cooldown / 16.);
    let stride = margin.min(travel).min(2. * STRIDE);
    if stride <= 0. || stride < f64::from(unit.radius) {
        return None;
    }
    let dest = step(start, direction(xy(target), start), stride);
    if !walkable(map, start, dest)
        || !clear_footprint(frame.world, data, dest)
        || !opens_hazards(start, dest, unit, hazards)
        || enemies.iter().any(|e| {
            data.units.get(&e.kind).is_some_and(|k| {
                k.ground_range > 0.
                    && distance_sq(dest, xy(e))
                        < distance_sq(start, xy(e))
                            .min(f64::from(k.ground_range + e.radius + unit.radius).powi(2))
            })
        })
    {
        return None;
    }
    let mut order = move_proposal(vec![unit.tag], dest);
    order.intent = Intent::Routine;
    Some(order)
}

// Compare sustained fire in this local fight. Unknown weapons leave the
// decision to the range and movement checks. An order is no guarantee of a hit.
fn finish_first(
    frame: &FramePerception<'_>,
    data: &UnitData,
    unit: &Unit,
    target: &Unit,
    enemies: &[&Unit],
) -> Option<bool> {
    let radius = data.units[&unit.kind].ground_range + target.radius + frame.max_ally_radius;
    let covers = |a: &Unit, b: &Unit| {
        a.health > 0.
            && !a.hallucination
            && !a.lifted()
            && data.units.get(&a.kind).is_some_and(|k| in_reach(a, k, b))
    };
    let mut support = frame.query_radius(Units::Allies, target.x, target.y, radius);
    support.retain(|a| covers(a, target));
    let attackers: Vec<_> = enemies
        .iter()
        .copied()
        .filter(|e| covers(e, unit))
        .collect();
    let (kill, _) = crate::engagement::exposure(&support, &[target], data)?;
    let (loss, _) = crate::engagement::exposure(&attackers, &[unit], data)?;
    Some(kill < loss)
}
