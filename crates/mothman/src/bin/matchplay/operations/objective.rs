//! Keep an established attack together while workers try to interrupt it.
//! Rebuild membership from the observed orders on every frame.
use super::{
    ARMY, ATTACK, BTreeMap, BTreeSet, Candidate, Group, Unit, UnitData, World, enemy_visible,
};
use mothman::{defense::in_reach, engagement::can_finish_site};

pub const FINISHERS: u32 = 4;

pub fn maintain_attack(supported: bool, workers: bool, unsupported: bool, viable: bool) -> bool {
    supported && workers && !unsupported && viable
}

#[derive(Default)]
pub struct Progress {
    previous: BTreeMap<u64, (u32, f32)>,
}

impl Progress {
    // Use only consecutive visible samples. A disappearing site or
    // replacement tag invalidates the old construction rate.
    pub fn assign(
        &mut self,
        world: &World,
        data: &UnitData,
        groups: &mut Vec<Group>,
        external: &[Candidate],
    ) -> bool {
        let prior = std::mem::take(&mut self.previous);
        for site in world.enemies.values().filter(|s| {
            matches!(s.kind, 18 | 132 | 59 | 86 | 100 | 101)
                && s.progress < 1.
                && enemy_visible(world, s)
        }) {
            self.previous.insert(site.tag, (world.tick, site.progress));
        }
        let Some(army) = groups.iter_mut().find(|g| g.id == ARMY) else {
            return false;
        };
        let busy: BTreeSet<_> = external
            .iter()
            .flat_map(|p| p.tags.iter().copied())
            .collect();
        let mut sites = BTreeMap::<u64, Vec<&Unit>>::new();
        let visible = |u: &Unit| {
            u.health > 0.
                && !u.hallucination
                && u.cloak != 1
                && !world.dead_units.contains(&u.tag)
                && enemy_visible(world, u)
        };
        for tag in &army.tags {
            let Some(unit) = world.allies.get(tag) else {
                continue;
            };
            let [order] = unit.orders.as_slice() else {
                continue;
            };
            if busy.contains(tag)
                || unit.health <= 0.
                || unit.lifted()
                || unit.hallucination
                || world.dead_units.contains(tag)
                || !matches!(order.ability, ATTACK | 3674)
            {
                continue;
            }
            let Some(site) = order.target_tag().and_then(|t| world.enemies.get(&t)) else {
                continue;
            };
            if matches!(site.kind, 18 | 132 | 59 | 86 | 100 | 101)
                && visible(site)
                && !site.flying
                && data
                    .units
                    .get(&site.kind)
                    .is_some_and(|k| k.structure && k.weapons.is_empty())
                && data
                    .units
                    .get(&unit.kind)
                    .is_some_and(|k| in_reach(unit, k, site))
            {
                sites.entry(site.tag).or_default().push(unit);
            }
        }
        let mut assigned = BTreeSet::new();
        for (tag, actors) in sites {
            if actors.len() < 2 {
                continue;
            }
            let mut defenders = Vec::new();
            let mut workers = false;
            let mut unsupported = false;
            for enemy in world.enemies.values().filter(|e| visible(e)) {
                let Some(kind) = data.units.get(&enemy.kind) else {
                    continue;
                };
                if actors.iter().any(|a| in_reach(enemy, kind, a)) {
                    workers |= matches!(enemy.kind, 45 | 84 | 104);
                    unsupported |= kind.weapons.is_empty();
                    defenders.push(enemy);
                }
            }
            defenders.sort_unstable_by_key(|e| e.tag);
            let site = &world.enemies[&tag];
            let rate = prior.get(&tag).and_then(|&(tick, progress)| {
                let dt = world.tick.checked_sub(tick)?;
                (dt > 0).then(|| (site.progress - progress) * 16. / dt as f32)
            });
            let viable =
                workers && can_finish_site(&actors, &defenders, site, data, rate) == Some(true);
            if maintain_attack(actors.len() >= 2, workers, unsupported, viable) {
                assigned.extend(actors.iter().map(|a| a.tag));
            }
        }
        if assigned.is_empty() {
            return false;
        }
        let value = army.value;
        army.tags.retain(|tag| !assigned.contains(tag));
        groups.push(Group {
            id: FINISHERS,
            value,
            tags: assigned.into_iter().collect(),
        });
        true
    }
}
