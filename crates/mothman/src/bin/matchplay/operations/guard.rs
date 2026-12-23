//! Stage a reserve using the observed second base and map start locations.
use super::{
    ARRIVAL_RADIUS, Candidate, DEPARTURE_SUPPLY, MapInfo, Operations, Point, Unit, UnitData, World,
    approach, attack_route, distance, in_local_combat, xy,
};

pub fn stage_guard(idle: bool, fighting: bool, capable: bool, arrived: bool) -> bool {
    idle && !fighting && capable && !arrived
}

fn rally(world: &World, map: &MapInfo, home: Point) -> Option<Point> {
    let site = world
        .allies
        .values()
        .filter(|u| {
            matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
                && !u.flying
                && !u.hallucination
                && u.health > 0.
                && !world.dead_units.contains(&u.tag)
                && distance(home, xy(u)) > ARRIVAL_RADIUS
        })
        .min_by(|a, b| {
            distance(home, xy(a))
                .total_cmp(&distance(home, xy(b)))
                .then_with(|| a.tag.cmp(&b.tag))
        })?;
    let base = xy(site);
    let aim = map
        .start_locations
        .iter()
        .copied()
        .filter(|p| distance(home, *p) > ARRIVAL_RADIUS)
        .min_by(|&a, &b| distance(base, a).total_cmp(&distance(base, b)))?;
    let length = distance(base, aim);
    if length <= ARRIVAL_RADIUS {
        return None;
    }
    let scale = (site.radius + ARRIVAL_RADIUS) / length;
    approach(
        map,
        (
            base.0 + (aim.0 - base.0) * scale,
            base.1 + (aim.1 - base.1) * scale,
        ),
        true,
    )
}

impl Operations {
    pub(super) fn stage_guards(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        force: &mut Vec<&Unit>,
        enemies: &[&Unit],
        external: &mut Vec<Candidate>,
    ) {
        let Some(goal) = self.home.and_then(|home| rally(world, map, home)) else {
            self.guards.clear();
            return;
        };
        self.guards
            .retain(|tag| force.binary_search_by_key(tag, |u| u.tag).is_ok());
        let mut supply = force
            .iter()
            .filter(|a| self.guards.contains(&a.tag))
            .map(|a| data.units[&a.kind].food_required)
            .sum::<f32>();
        let mut route = Vec::new();
        for unit in force.iter() {
            let kind = &data.units[&unit.kind];
            let capable = kind.ground_range >= ARRIVAL_RADIUS
                && kind.movement_speed > 0.
                && kind.food_required > 0.;
            let free = unit.orders.is_empty();
            let engaged = in_local_combat(unit, data, enemies);
            if supply < DEPARTURE_SUPPLY
                && free
                && capable
                && !engaged
                && self.guards.insert(unit.tag)
            {
                supply += kind.food_required;
            }
            if self.guards.contains(&unit.tag)
                && stage_guard(
                    free,
                    engaged,
                    capable,
                    distance(xy(unit), goal) <= ARRIVAL_RADIUS,
                )
            {
                route.push(unit.tag);
            }
        }
        attack_route(external, goal, route);
        force.retain(|u| !self.guards.contains(&u.tag));
    }
}
