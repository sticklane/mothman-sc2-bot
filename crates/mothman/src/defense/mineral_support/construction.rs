//! Pull a local mining group only if it can destroy an unfinished gun
//! before the first shot. The caller owns release and return to mining.
use super::*;

fn protects(world: &World, data: &UnitData, gun: &Unit, site: &Unit) -> bool {
    let Some(kind) = data.units.get(&gun.kind) else {
        return false;
    };
    gun.progress >= 1.
        && !crate::perception::worker(gun)
        && mineral_escape::ground_reach(world, data, gun).is_some()
        && (!kind.structure || fort::active(gun, data))
        && in_reach(gun, kind, site)
}

pub(super) fn threats<'a>(world: &'a World, data: &UnitData) -> Vec<&'a Unit> {
    let mut sites: Vec<_> = world
        .enemies
        .values()
        .filter(|s| {
            s.progress > 0.
                && s.progress < 1.
                && !s.flying
                && !s.hallucination
                && s.health > 0.
                && !world.dead_units.contains(&s.tag)
                && targetable(s)
                && crate::perception::enemy_visible(world, s)
                && data
                    .units
                    .get(&s.kind)
                    .is_some_and(|k| k.structure && k.ground_range > 0. && k.build_loops > 0.)
                && !world
                    .enemies
                    .values()
                    .any(|gun| protects(world, data, gun, s))
        })
        .collect();
    sites.sort_by(|a, b| b.progress.total_cmp(&a.progress).then(a.tag.cmp(&b.tag)));
    sites
}

pub(super) fn dispatch<'a>(
    world: &World,
    data: &UnitData,
    site: &Unit,
    workers: impl Iterator<Item = &'a Unit>,
    hazards: &[Hazard],
) -> Option<Proposal> {
    let mut available: Vec<_> = workers
        .filter(|u| {
            harvesting(world, u).is_some()
                && !u.buffs.iter().any(|b| matches!(b, 271..=275))
                && !overlapping(u, hazards)
                && opens_hazards(xy(u), xy(site), u, hazards)
                && mineral_escape::mining_base(world, u, None).is_some_and(|base| {
                    distance_sq(xy(site), xy(base))
                        <= (crate::perception::MINERAL_RADIUS + f64::from(base.radius)).powi(2)
                })
        })
        .collect();
    available.sort_by(|a, b| by_distance(xy(site), a, b));
    let k = &data.units[&site.kind];
    // SC2 reports construction in loops and weapon speed in normal
    // game seconds. Count only complete attack periods after closing.
    let remaining = (1. - site.progress) * k.build_loops / 16.;
    let full = site.health_max + site.shield_max;
    if !remaining.is_finite() || !full.is_finite() || full <= 0. {
        return None;
    }
    let mut team = vec![];
    let mut angle = 0.;
    let mut damage = 0.;
    for u in available {
        let kind = data.units.get(&u.kind)?;
        let edge = (distance_sq(xy(u), xy(site)).sqrt() as f32
            - site.radius
            - u.radius
            - kind.ground_range)
            .max(0.);
        let travel = (edge / kind.movement_speed).max(u.cooldown / 16.);
        let weapon = kind
            .weapons
            .iter()
            .find(|w| matches!(w.target_type, 1 | 3))?;
        let (_, hit) = crate::engagement::damage_per_hit(weapon, k)?;
        let hits = ((remaining - travel) / weapon.speed).floor();
        if !hits.is_finite()
            || hits < 1.
            || kind.movement_speed <= 0.
            || !kind.movement_speed.is_finite()
            || !hit.is_finite()
            || hit <= 0.
            || weapon.attacks == 0
        {
            continue;
        }
        // Keep the team small enough to fight from the near half of the site.
        angle += contact_angle(u, site, data);
        if angle > std::f32::consts::PI {
            break;
        }
        damage += hits * hit * weapon.attacks as f32;
        team.push(u.tag);
        // Include health not yet gained during construction.
        if damage >= full {
            return Some(Proposal {
                tags: team,
                order: Order {
                    ability: ATTACK,
                    target: site.tag,
                    point: None,
                },
                intent: Intent::Routine,
            });
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::Weapon;

    fn position(worker: u32, hall: u32) -> (World, UnitData) {
        let mut w = World::default();
        let mut d = UnitData::default();
        let unit = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            health: 40.,
            progress: 1.,
            radius: 0.375,
            ..Default::default()
        };
        w.allies.insert(1, unit(1, hall, 10.));
        w.neutral.insert(
            2,
            Unit {
                mineral_contents: 900,
                ..unit(2, 341, 14.)
            },
        );
        for t in 10..20 {
            w.allies.insert(
                t,
                Unit {
                    orders: vec![Order {
                        ability: GATHER,
                        target: 2,
                        ..Default::default()
                    }],
                    ..unit(t, worker, 14.)
                },
            );
        }
        w.enemies.insert(
            3,
            Unit {
                progress: 0.1,
                health_max: 150.,
                shield_max: 150.,
                radius: 1.,
                ..unit(3, 66, 5.)
            },
        );
        d.units.insert(
            66,
            UnitType {
                structure: true,
                build_loops: 640.,
                ground_range: 7.,
                ..Default::default()
            },
        );
        d.units.insert(
            worker,
            UnitType {
                ground_range: 0.2,
                movement_speed: 2.8125,
                weapons: vec![Weapon {
                    target_type: 1,
                    damage: 5.,
                    attacks: 1,
                    speed: 1.5,
                    range: 0.2,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        (w, d)
    }

    #[test]
    fn miners_commit_once_and_resume_their_own_patch() {
        for (worker, hall) in [(45, 18), (84, 59), (104, 86)] {
            let (mut w, d) = position(worker, hall);
            let mut defense = MineralSupport::line_defense();
            w.allies.get_mut(&10).unwrap().orders[0].ability = 999;
            w.allies.get_mut(&11).unwrap().buffs.push(271);
            let mut site = w.enemies[&3].clone();
            site.tag = 4;
            site.y = 2.;
            w.enemies.insert(4, site);
            let orders = defense.plan(&w, &d, &[], &Default::default());
            assert_eq!(orders.len(), 2);
            let mut sent = BTreeSet::new();
            for p in orders {
                assert_eq!(p.tags.len(), 3);
                for tag in p.tags {
                    assert!(tag > 11 && sent.insert(tag));
                    defense.accepted(&w, ATTACK, tag, p.order.target);
                    w.allies.get_mut(&tag).unwrap().orders = vec![p.order.clone()];
                }
            }
            assert!(defense.plan(&w, &d, &[], &Default::default()).is_empty());
            w.enemies.clear();
            let back = defense.plan(&w, &d, &[], &Default::default());
            assert!(
                back.iter()
                    .all(|p| p.order.ability == GATHER && p.order.target == 2)
            );
            assert_eq!(
                back.into_iter()
                    .flat_map(|p| p.tags)
                    .collect::<BTreeSet<_>>(),
                sent
            );
        }
    }

    #[test]
    fn skip_late_distant_and_guarded_foundations() {
        let (mut w, mut d) = position(84, 59);
        let skip = |w: &World, d: &UnitData| {
            assert!(
                MineralSupport::line_defense()
                    .plan(w, d, &[], &Default::default())
                    .is_empty()
            )
        };
        w.enemies.get_mut(&3).unwrap().progress = 0.95;
        skip(&w, &d);
        w.enemies.get_mut(&3).unwrap().progress = 0.1;
        w.enemies.get_mut(&3).unwrap().x = 28.;
        skip(&w, &d);
        w.enemies.get_mut(&3).unwrap().x = 5.;
        w.enemies.insert(
            4,
            Unit {
                tag: 4,
                kind: 74,
                x: 4.,
                health: 80.,
                progress: 1.,
                ..Default::default()
            },
        );
        d.units.insert(
            74,
            UnitType {
                ground_range: 6.,
                ..Default::default()
            },
        );
        assert!(threats(&w, &d).is_empty());
    }
}
