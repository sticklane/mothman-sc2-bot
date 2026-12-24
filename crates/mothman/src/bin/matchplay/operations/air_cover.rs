//! Intercept visible air raids with nearby anti-air. The tactical group
//! still owns the fight. Distant units can continue their operation.
use super::*;
use mothman::{engagement::can_intercept, perception::ground_range};

impl Operations {
    pub(super) fn air_cover(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        visible: &[&Unit],
        force: &mut Vec<&Unit>,
        external: &mut Vec<Candidate>,
    ) -> BTreeSet<u64> {
        let mut covered = BTreeSet::new();
        let mut raiders: Vec<_> = visible
            .iter()
            .copied()
            .filter(|e| {
                e.flying
                    && !e.lifted()
                    && !world.dead_units.contains(&e.tag)
                    && data
                        .units
                        .get(&e.kind)
                        .is_some_and(|k| !k.structure && ground_range(e, k) > 0.)
            })
            .collect();
        if raiders.is_empty() {
            return covered;
        }
        raiders.sort_by_key(|u| u.tag);
        let mut bases: Vec<_> = watch::working_bases(world).collect();
        bases.sort_by_key(|u| u.tag);
        for base in bases {
            let local = |u: &Unit| distance(xy(base), xy(u)) <= HOME_RADIUS;
            let raid: Vec<_> = raiders
                .iter()
                .copied()
                .filter(|e| local(e) && !covered.contains(&e.tag))
                .collect();
            if raid.is_empty() {
                continue;
            }
            // Use one stable post behind the town hall even while the raider
            // moves over unpathable terrain or switches targets.
            let Some(goal) =
                watch::post(world, map, base).or_else(|| approach(map, xy(raid[0]), true))
            else {
                continue;
            };
            let mut choices = Vec::new();
            for &u in force.iter().filter(|u| local(u)) {
                let k = &data.units[&u.kind];
                let capable = k.air_range > 0.
                    && k.movement_speed > 0.
                    && k.food_required > 0.
                    && !u.lifted();
                if !capable {
                    continue;
                }
                let fighting = in_local_combat(u, data, &raid);
                // SC2 offsets group destinations to preserve formation.
                let returning = self.retreat.owns_route(u)
                    && u.orders[0]
                        .point
                        .is_some_and(|p| distance(p, goal) <= ARRIVAL_RADIUS);
                let busy = fighting || returning;
                if busy
                    || can_recall(
                        u.orders.is_empty(),
                        self.outbound.contains_key(&u.tag),
                        in_local_combat(u, data, visible),
                        capable,
                    )
                {
                    let eta = (distance(xy(u), goal) - k.air_range).max(0.) / k.movement_speed;
                    choices.push((!busy, eta, u));
                }
            }
            choices.sort_by(|a, b| {
                a.0.cmp(&b.0)
                    .then_with(|| a.1.total_cmp(&b.1))
                    .then_with(|| a.2.tag.cmp(&b.2.tag))
            });
            let mut need =
                DEPARTURE_SUPPLY.max(raid.iter().map(|u| data.units[&u.kind].food_required).sum());
            let mut assigned = Vec::new();
            let mut send = vec![];
            for (route, _, u) in choices {
                assigned.push(u);
                need -= data.units[&u.kind].food_required;
                if route && distance(xy(u), goal) > 0.25 {
                    send.push(u.tag);
                }
                if need <= 0. {
                    break;
                }
            }
            if !assigned.is_empty() && (send.is_empty() || can_intercept(&assigned, &raid, data)) {
                force.retain(|u| !assigned.iter().any(|a| a.tag == u.tag));
                covered.extend(raid.iter().map(|e| e.tag));
                attack_route(external, goal, send);
            }
        }
        covered
    }
}
