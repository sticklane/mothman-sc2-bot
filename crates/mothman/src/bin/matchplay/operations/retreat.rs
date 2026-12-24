//! Reassess an assault after a visible defender dies. A short move
//! can let the survivors meet support before acquiring another target.
use super::*;
use mothman::{defense::survives_volley, engagement::estimate, perception::worker};

#[derive(Default)]
pub(super) struct Retreat {
    defenders: BTreeMap<u64, Point>,
    attacking: BTreeSet<u64>,
}

pub fn break_off(losing: bool, shot: bool, covered: bool, survives: bool) -> bool {
    losing && !shot && !covered && survives
}

impl Retreat {
    /// Called only on acceptance. An explicit queue or an order from a different
    /// owner revokes permission even when SC2 still displays an attack first.
    pub(super) fn record(&mut self, tag: u64, attack: bool) {
        if attack {
            self.attacking.insert(tag);
        } else {
            self.attacking.remove(&tag);
        }
    }

    pub(super) fn may_redirect(&self, unit: &Unit) -> bool {
        unit.orders.is_empty() || self.attacking.contains(&unit.tag)
    }

    pub(super) fn owns_route(&self, unit: &Unit) -> bool {
        self.attacking.contains(&unit.tag)
            && matches!(unit.orders.as_slice(),
            [order] if matches!(order.ability, ATTACK | 3674) && order.point.is_some())
    }

    pub(super) fn observe_deaths(&mut self, world: &World) -> Vec<Point> {
        self.attacking.retain(|t| world.allies.contains_key(t));
        let sites = world
            .dead_units
            .iter()
            .filter_map(|tag| self.defenders.remove(tag))
            .collect();
        self.defenders.clear();
        sites
    }

    pub(super) fn observe_defenders(&mut self, visible: &[&Unit], data: &UnitData) {
        self.defenders.extend(
            visible
                .iter()
                .filter(|e| {
                    !worker(e)
                        && data
                            .units
                            .get(&e.kind)
                            .is_some_and(|k| !k.structure && k.ground_range > 0.)
                })
                .map(|u| (u.tag, xy(u))),
        );
    }

    pub(super) fn plan(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        force: &[&Unit],
        visible: &[&Unit],
        site: Point,
    ) -> Option<Candidate> {
        let base = world
            .allies
            .values()
            .filter(|u| {
                matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
                    && !u.flying
                    && u.health > 0.
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
            })
            .min_by(|a, b| {
                distance(site, xy(a))
                    .total_cmp(&distance(site, xy(b)))
                    .then(a.tag.cmp(&b.tag))
            })
            .map(xy)?;
        let back = distance(site, base);
        if back <= 2. * HOME_RADIUS {
            return None;
        }
        let local: Vec<_> = force
            .iter()
            .copied()
            .filter(|u| !u.flying && distance(site, xy(u)) <= ASSEMBLY_RADIUS)
            .collect();
        let mut threats: Vec<_> = visible
            .iter()
            .copied()
            .filter(|e| {
                !worker(e)
                    && !e.flying
                    && e.progress >= 1.
                    && distance(site, xy(e)) <= HOME_RADIUS
                    && data.units.get(&e.kind).is_some_and(|k| k.ground_range > 0.)
            })
            .collect();
        threats.sort_unstable_by_key(|e| e.tag);
        let exchange = estimate(&local, &threats, data)?;
        // Preserve shots on the objective as well as shots on its defenders.
        let shot = local.iter().any(|u| in_local_combat(u, data, visible));
        let eligible = |u: &&Unit| {
            self.attacking.contains(&u.tag)
                && u.orders
                    .first()
                    .is_none_or(|o| matches!(o.ability, ATTACK | 3674))
        };
        let movers: Vec<_> = local.into_iter().filter(eligible).collect();
        // Avoid splitting the same local fight at the edge of the sample.
        let cover = force.iter().any(|u| {
            !u.flying
                && distance(xy(u), site) <= HOME_RADIUS
                && !movers.iter().any(|m| m.tag == u.tag)
                && survives_volley(world, data, u)
        });
        // A fast escort cannot make a slow front line outrun its pursuers.
        // Base movement speeds omit creep and temporary buffs.
        let escape = movers.iter().any(|u| survives_volley(world, data, u))
            && movers.iter().all(|u| {
                threats.iter().all(|e| {
                    data.units[&e.kind].movement_speed <= data.units[&u.kind].movement_speed
                })
            });
        if !break_off(exchange.prefer_exit(true), shot, cover, escape) {
            return None;
        }
        let fraction = HOME_RADIUS / back;
        let (x, y) = approach(
            map,
            (
                site.0 + (base.0 - site.0) * fraction,
                site.1 + (base.1 - site.1) * fraction,
            ),
            true,
        )?;
        let radius = movers.iter().map(|u| u.radius).fold(0., f32::max);
        if visible.iter().any(|e| {
            data.units.get(&e.kind).is_some_and(|k| {
                k.ground_range > 0. && distance((x, y), xy(e)) <= k.ground_range + e.radius + radius
            })
        }) {
            return None;
        }
        // Ordinary priority leaves immediate shots and hazard moves in control.
        Some(Candidate {
            source: ARMY,
            intent: Intent::Routine,
            ability: 16,
            tags: movers.iter().map(|u| u.tag).collect(),
            target: Target::Point { x, y },
            value: 1,
            events: NonZeroU32::MIN,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, UnitType, Weapon};

    fn unit(tag: u64, x: f32) -> Unit {
        Unit {
            tag,
            x,
            y: 4.,
            kind: 48,
            health: 50.,
            progress: 1.,
            ..Default::default()
        }
    }
    fn fighter() -> UnitData {
        let kind = UnitType {
            ground_range: 5.,
            movement_speed: 3.,
            weapons: vec![Weapon {
                target_type: 1,
                damage: 6.,
                speed: 1.,
                attacks: 1,
                range: 5.,
                ..Default::default()
            }],
            ..Default::default()
        };
        UnitData {
            units: [(48, kind)].into(),
        }
    }
    #[test]
    fn losing_vision_is_not_confirmation() {
        let mut r = Retreat::default();
        let mut w = World::default();
        let contact = unit(11, 40.);
        r.observe_defenders(&[&contact], &fighter());
        assert!(r.observe_deaths(&w).is_empty());
        w.dead_units = vec![11, 11];
        assert!(r.observe_deaths(&w).is_empty());
        r.observe_defenders(&[&contact], &fighter());
        assert_eq!(r.observe_deaths(&w), [(40., 4.)]);
    }

    #[test]
    fn after_a_kill_preserve_cover_and_only_interrupt_accepted_attacks() {
        let mut raw = vec![
            0x4a, 78, 0x22, 76, 0x12, 74, 0x08, 1, 0x12, 4, 0x08, 64, 0x10, 8, 0x1a, 64,
        ];
        raw.extend([0xff; 64]);
        let map = MapInfo::decode(&raw).unwrap();
        let mut data = fighter();
        data.units.insert(
            49,
            UnitType {
                movement_speed: 4.,
                ..data.units[&48].clone()
            },
        );
        let mut world = World::default();
        world.allies.insert(
            1,
            Unit {
                kind: 18,
                ..unit(1, 2.)
            },
        );
        let actor = Unit {
            orders: vec![Order {
                ability: 23,
                target: 11,
                point: None,
            }],
            ..unit(2, 40.)
        };
        let cover = unit(3, 50.);
        let distant = unit(4, 5.);
        let mut ops = Operations::default();
        let a = unit(12, 47.);
        let b = unit(13, 48.);
        let plan = |ops: &Operations, extra: &Unit, threat: &Unit, site: f32| {
            ops.retreat.plan(
                &world,
                &data,
                &map,
                &[&actor, extra],
                &[threat, &b],
                (site, 4.),
            )
        };
        let attack = |queue| Action::UnitCommand {
            tags: vec![2],
            ability: 23,
            target: Target::Unit(11),
            queue,
        };
        assert!(plan(&ops, &distant, &a, 40.).is_none());
        ops.record(&attack(false), true);
        let order = plan(&ops, &distant, &a, 40.).unwrap();
        assert_eq!(order.tags, [2]);
        assert_eq!(order.target, Target::Point { x: 25.5, y: 4. });
        assert!(plan(&ops, &cover, &a, 40.).is_none());
        let faster = Unit {
            kind: 49,
            ..unit(12, 47.)
        };
        assert!(plan(&ops, &distant, &faster, 40.).is_none());
        ops.retreat.record(3, true);
        let escort = Unit {
            kind: 49,
            ..unit(3, 39.)
        };
        let second = Unit {
            kind: 49,
            ..unit(13, 49.)
        };
        let third = Unit {
            kind: 49,
            ..unit(14, 50.)
        };
        assert!(
            ops.retreat
                .plan(
                    &world,
                    &data,
                    &map,
                    &[&actor, &escort],
                    &[&faster, &second, &third],
                    (40., 4.)
                )
                .is_none()
        );
        let mut automatic = actor.clone();
        automatic.orders.push(Order {
            ability: 16,
            point: Some((41., 4.)),
            target: 0,
        });
        assert!(
            ops.retreat
                .plan(&world, &data, &map, &[&automatic], &[&a, &b], (40., 4.))
                .is_some()
        );
        let ambush = unit(15, 25.);
        assert!(
            ops.retreat
                .plan(
                    &world,
                    &data,
                    &map,
                    &[&automatic],
                    &[&a, &b, &ambush],
                    (40., 4.)
                )
                .is_none()
        );
        assert!(plan(&ops, &distant, &unit(12, 44.), 40.).is_none());
        assert!(plan(&ops, &distant, &a, 5.).is_none());
        ops.record(&attack(true), true);
        assert!(plan(&ops, &distant, &a, 40.).is_none());
        ops.record(&attack(false), true);
        ops.record(&attack(false), false);
        assert!(plan(&ops, &distant, &a, 40.).is_none());
    }
}
