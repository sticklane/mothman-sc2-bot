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

    fn waiting(&self, force: &[&Unit], data: &UnitData) -> bool {
        let available: f32 = force
            .iter()
            .filter(|u| self.local(u))
            .map(|u| data.units[&u.kind].food_required)
            .sum();
        available > 0. && available <= self.supply
    }
}

impl Operations {
    pub(super) fn regroup(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        visible: &[&Unit],
        force: &mut Vec<&Unit>,
        external: &mut Vec<Candidate>,
    ) {
        let (Some(home), Some(goal)) = (self.home, self.objective) else {
            return;
        };
        self.staging.retain(|tag, p| {
            self.structures.contains_key(tag)
                && p.waiting(force, data)
                && visible
                    .iter()
                    .find(|g| g.tag == *tag)
                    .is_none_or(|g| mothman::defense::fort::defended(g, visible, data))
        });
        // Adjacent structures may cover the same shooter. Offer one exit per unit.
        let mut pulling = BTreeSet::new();
        for &gun in visible {
            let site = xy(gun);
            if distance(site, home) <= 2. * HOME_RADIUS {
                continue;
            }
            let Some(mut exit) =
                mothman::defense::fort::regroup(world, data, map, force, visible, gun)
            else {
                continue;
            };
            exit.tags.retain(|tag| {
                self.retreat.may_redirect(&world.allies[tag]) && pulling.insert(*tag)
            });
            if exit.tags.is_empty() {
                continue;
            }
            // A timeout alone cannot turn this trade around. Release on a
            // stronger local force or a change in the defended position.
            self.staging.entry(gun.tag).or_insert(Pause {
                site,
                supply: exit.supply,
            });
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
