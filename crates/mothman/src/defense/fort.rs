//! Find a walkable exit from a losing fight at a defended position.
use super::*;
use crate::engagement::exposure;

pub struct Withdrawal {
    pub tags: Vec<u64>,
    pub point: (f32, f32),
    pub supply: f32,
}

pub fn active(gun: &Unit, data: &UnitData) -> bool {
    const PHOTON_CANNON: u32 = 66;
    !gun.flying
        && gun.progress >= 1.
        && (gun.kind != PHOTON_CANNON || gun.powered)
        && data
            .units
            .get(&gun.kind)
            .is_some_and(|k| k.structure && k.ground_range > 0.)
}

// Only count a Battery through a visible defender it can recharge.
// Keep the weapon centered on that unit and its firing radius separate
// from the structure's recharge range.
fn supported<'a>(
    battery: &Unit,
    enemies: &[&'a Unit],
    data: &UnitData,
) -> impl Iterator<Item = &'a Unit> {
    enemies.iter().copied().filter(move |e| {
        e.health > 0.
            && e.shield_max > 0.
            && !e.flying
            && !e.lifted()
            && !e.hallucination
            && e.progress >= 1.
            && data
                .units
                .get(&e.kind)
                .is_some_and(|k| !k.structure && k.ground_range > 0.)
            && distance_sq(xy(battery), xy(e)) <= BEAM.powi(2)
    })
}

fn charged(site: &Unit) -> bool {
    site.kind == SHIELD_BATTERY && site.powered && site.energy > 0. && site.progress >= 1.
}

pub fn defended(site: &Unit, enemies: &[&Unit], data: &UnitData) -> bool {
    active(site, data) || (charged(site) && supported(site, enemies, data).next().is_some())
}

// A mobile guard can close another stride. A fixed weapon cannot.
fn coverage<'a>(
    site: &'a Unit,
    enemies: &[&'a Unit],
    force: &[&Unit],
    data: &UnitData,
) -> Option<(&'a Unit, f64)> {
    if active(site, data) {
        return Some((
            site,
            f64::from(data.units[&site.kind].ground_range + site.radius),
        ));
    }
    if !charged(site) {
        return None;
    }
    supported(site, enemies, data)
        .filter_map(|guard| {
            let radius = f64::from(data.units[&guard.kind].ground_range + guard.radius) + STRIDE;
            force
                .iter()
                .any(|u| {
                    !u.flying
                        && !u.lifted()
                        && distance_sq(xy(guard), xy(u)) <= (radius + f64::from(u.radius)).powi(2)
                })
                .then_some((guard, radius))
        })
        .max_by(|(a, _), (b, _)| {
            data.units[&a.kind]
                .ground_range
                .total_cmp(&data.units[&b.kind].ground_range)
                .then_with(|| b.tag.cmp(&a.tag))
        })
}

fn supply(units: &[&Unit], data: &UnitData) -> f32 {
    units
        .iter()
        .map(|u| data.units[&u.kind].food_required)
        .sum()
}

/// The operation supplies live combatants and visible enemies. Count each
/// weapon once. A Battery influences the approach but deals no damage.
pub fn regroup(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    force: &[&Unit],
    enemies: &[&Unit],
    site: &Unit,
) -> Option<Withdrawal> {
    let (gun, radius) = coverage(site, enemies, force, data)?;
    let k = &data.units[&gun.kind];
    let center = xy(gun);
    let distance = |u: &Unit| distance_sq(center, xy(u)).sqrt() - f64::from(u.radius);
    let squad: Vec<_> = force
        .iter()
        .copied()
        .filter(|u| !u.flying && !u.lifted() && distance(u) <= radius + STRIDE)
        .collect();
    let lead = squad
        .iter()
        .min_by(|a, b| distance(a).total_cmp(&distance(b)))?;
    if distance(lead) > radius
        || squad.iter().any(|u| {
            let kind = &data.units[&u.kind];
            kind.ground_range >= k.ground_range
                || kind.ground_range <= 0.
                || kind.movement_speed <= 0.
        })
    {
        return None;
    }
    let defenders: Vec<_> = enemies
        .iter()
        .copied()
        .filter(|e| {
            !e.flying
                && !e.lifted()
                && e.progress >= 1.
                && distance(e) <= radius
                && (!data.units.get(&e.kind).is_some_and(|k| k.structure) || active(e, data))
                && data.units.get(&e.kind).is_some_and(|k| k.ground_range > 0.)
                && !crate::perception::worker(e)
        })
        .collect();
    // Do not commit to a retreat on missing weapon data.
    let (_, ours) = exposure(&defenders, &squad, data)?;
    let (_, theirs) = exposure(&squad, &defenders, data)?;
    if ours >= theirs {
        return None;
    }
    // Breaking a melee approach gives up the closing distance. Keep the
    // charge if a front unit can reach a defender before focused fire
    // would kill it. Use game seconds for both weapon and movement rates.
    for &unit in &squad {
        let kind = &data.units[&unit.kind];
        if kind.ground_range > 2. {
            continue;
        }
        let (_, lifetime) = exposure(&defenders, &[unit], data)?;
        let reach = unit.radius + kind.ground_range + lifetime * kind.movement_speed;
        if defenders
            .iter()
            .any(|e| distance_sq(xy(unit), xy(e)) <= f64::from(reach + e.radius).powi(2))
        {
            return None;
        }
    }
    let from = xy(lead);
    let angle = (from.1 - center.1).atan2(from.0 - center.0);
    let goal = step(center, angle, radius + 2. * STRIDE);
    let hazards = hazards(world);
    let tags: Vec<_> = squad
        .iter()
        .filter(|u| {
            u.orders
                .first()
                .is_none_or(|o| matches!(o.ability, ATTACK | 3674))
                && spacing::available(u, false)
                && map.walkable(xy(u), goal)
                && enemies.iter().filter(|g| active(g, data)).all(|g| {
                    let reach = data.units[&g.kind].ground_range + g.radius + u.radius;
                    crate::perception::clears(xy(u), goal, xy(g), reach.into())
                })
                && opens_hazards(xy(u), goal, u, &hazards)
                && !overlapping(u, &hazards)
        })
        .map(|u| u.tag)
        .collect();
    (!tags.is_empty()).then(|| Withdrawal {
        tags,
        point: (goal.0 as f32, goal.1 as f32),
        // A single replacement should not restart the same losing attack
        // while the defenders can recharge between volleys.
        supply: if site.kind == SHIELD_BATTERY {
            supply(&squad, data).max(supply(&defenders, data))
        } else {
            supply(&squad, data)
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recharge_needs_power_energy_and_a_reachable_shielded_weapon() {
        let data = UnitData {
            units: [(
                74,
                UnitType {
                    ground_range: 6.,
                    ..Default::default()
                },
            )]
            .into(),
            ..UnitData::default()
        };
        let mut site = Unit {
            kind: SHIELD_BATTERY,
            powered: true,
            energy: 30.,
            progress: 1.,
            ..Default::default()
        };
        let mut guard = Unit {
            kind: 74,
            health: 80.,
            shield_max: 80.,
            progress: 1.,
            x: 5.,
            ..Default::default()
        };
        let front = Unit {
            x: 12.,
            ..Default::default()
        };
        let covers = |b: &Unit, g: &Unit, u: &Unit| coverage(b, &[g], &[u], &data).is_some();
        assert!(covers(&site, &guard, &front));
        assert!(!active(&site, &data));
        assert!(!defended(&site, &[], &data));
        assert!(!covers(
            &site,
            &guard,
            &Unit {
                x: -7.,
                ..Default::default()
            }
        ));
        site.powered = false;
        assert!(!covers(&site, &guard, &front));
        site.powered = true;
        site.energy = 0.;
        assert!(!covers(&site, &guard, &front));
        site.energy = 20.;
        guard.x = 8.;
        assert!(!covers(&site, &guard, &front));
        guard.x = 5.;
        guard.shield_max = 0.;
        assert!(!covers(&site, &guard, &front));
    }
}
