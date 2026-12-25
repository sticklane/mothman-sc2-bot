//! Local experiment for an assigned group under siege fire. Estimate the
//! first volley from projected landings, then aim from actual observations.
use super::*;
use std::collections::HashMap;

const BLINK: u32 = 3687;
const BLINK_TECH: u32 = 87;
const STALKER: u32 = 74;
const SIEGED: u32 = 32;
const RANGE: f32 = 8.;
// Reserve the caster for ten game seconds after acknowledgement. A later
// move or attack can replace the primary order without restoring Blink.
const RESERVE: u32 = 160;

#[derive(Default)]
pub(crate) struct Casts(HashMap<u64, u32>);

impl Casts {
    pub(crate) fn accepted(&mut self, ability: u32, tick: u32, tags: &[u64]) {
        if matches!(ability, BLINK | 1442) {
            self.0.extend(tags.iter().map(|&tag| (tag, tick)));
        }
    }

    pub(crate) fn expire(&mut self, tick: u32) {
        self.0
            .retain(|_, last| tick.saturating_sub(*last) < RESERVE);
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
            if actor.kind != STALKER || !self.0.contains_key(&actor.tag) {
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
        casts.accepted(BLINK, 12, &[7]);
        casts.accepted(ATTACK, 16, &[7, 8]);
        casts.expire(12 + RESERVE - 1);
        assert!(casts.targets(&shooters, &[&distant]).is_empty());
        let selected = casts.targets(&shooters, &[&gun, &distant]);
        assert_eq!(selected.len(), 1);
        assert_eq!(selected[&7], BTreeSet::from([1]));
        casts.expire(12 + RESERVE);
        assert!(casts.targets(&shooters, &[&gun]).is_empty());
    }
}
