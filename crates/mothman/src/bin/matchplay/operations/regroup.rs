//! Keep a withdrawing squad available for local combat while it waits for support.
use super::*;

pub(super) struct Pause {
    site: Point,
    supply: f32,
}

impl Pause {
    fn local(&self, unit: &Unit) -> bool {
        !unit.flying
            && !unit.lifted()
            && distance(self.site, xy(unit)) <= HOME_RADIUS + ASSEMBLY_RADIUS
    }

    fn nearby(&self, force: &[&Unit], data: &UnitData) -> f32 {
        force
            .iter()
            .filter(|u| self.local(u))
            .map(|u| data.units[&u.kind].food_required)
            .sum()
    }

    fn waiting(&self, force: &[&Unit], data: &UnitData) -> bool {
        let available = self.nearby(force, data);
        available > 0. && available <= self.supply
    }
}

impl Operations {
    #[cfg(test)]
    pub(super) fn regroup(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        visible: &[&Unit],
        force: &mut Vec<&Unit>,
        external: &mut Vec<Candidate>,
    ) {
        let all_force = force.clone();
        self.regroup_with_fronts(world, data, map, visible, &all_force, force, external);
    }

    /// Keep fortification staging aware of `all_force` (including active ProHybrid front units)
    /// while only issuing `operations` retreat commands to units remaining in `force`.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn regroup_with_fronts(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        visible: &[&Unit],
        all_force: &[&Unit],
        force: &mut Vec<&Unit>,
        external: &mut Vec<Candidate>,
    ) {
        // Near-maxed armies (>= 188 supply, strictly past 5:00) have zero supply room to wait
        // for reinforcements to beat `Pause.supply`; clear staging and commit instead of stalling
        // permanently at 200/200 (fixes e02/m15/m13 QueenBot Spine-Crawler staging deadlock).
        if world.tick >= 6720 && world.food_used >= 188 {
            self.staging.clear();
            return;
        }
        let (Some(home), Some(goal)) = (self.home, self.objective) else {
            return;
        };
        self.staging.retain(|tag, p| {
            self.structures.contains_key(tag)
                && p.waiting(all_force, data)
                && visible
                    .iter()
                    .find(|g| g.tag == *tag)
                    .is_none_or(|g| mothman::defense::fort::defended(g, visible, data))
        });
        let owned_tags: BTreeSet<u64> = force.iter().map(|u| u.tag).collect();
        // Adjacent structures may cover the same shooter. Offer one exit per unit.
        let mut pulling = BTreeSet::new();
        for &gun in visible {
            let site = xy(gun);
            if distance(site, home) <= 2. * HOME_RADIUS {
                continue;
            }
            let Some(mut exit) =
                mothman::defense::fort::regroup(world, data, map, all_force, visible, gun)
            else {
                continue;
            };
            // Measure reserves in the same area across `all_force` so incoming reinforcements
            // stage cleanly even when the engaged vanguard is owned by ProHybrid.
            self.staging.entry(gun.tag).or_insert_with(|| {
                let mut p = Pause {
                    site,
                    supply: exit.supply,
                };
                p.supply = p.supply.max(p.nearby(all_force, data));
                p
            });
            exit.tags.retain(|tag| {
                owned_tags.contains(tag)
                    && self.retreat.may_redirect(&world.allies[tag])
                    && pulling.insert(*tag)
            });
            if exit.tags.is_empty() {
                continue;
            }
            let (x, y) = exit.point;
            external.push(Candidate {
                source: ARMY,
                intent: Intent::Routine,
                ability: 16,
                tags: exit.tags,
                target: Target::Point { x, y },
                value: 1,
                events: NonZeroU32::MIN,
            });
        }
        // Do not reissue an attack into the position as soon as the Move
        // completes. The tactical group still owns every ready shot.
        force.retain(|u| {
            !u.orders.is_empty()
                || !self
                    .staging
                    .values()
                    .any(|p| distance(p.site, goal) <= HOME_RADIUS && p.local(u))
        });
    }
}
