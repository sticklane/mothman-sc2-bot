//! Assign ranged defenders before a contact explosive reaches the front line.
use super::*;
use std::collections::HashMap;

#[derive(Default)]
pub(super) struct Motion {
    tick: Option<u32>,
    positions: HashMap<u64, Vec<Point>>,
}

impl Motion {
    pub(super) fn observe(&mut self, world: &World) {
        if self.tick == Some(world.tick) {
            return;
        }
        // A gap in vision breaks the evidence for a sustained withdrawal.
        if self
            .tick
            .is_none_or(|t| world.tick < t || world.tick - t > 8)
        {
            self.positions.clear();
        }
        self.tick = Some(world.tick);
        self.positions
            .retain(|tag, _| world.enemies.get(tag).is_some_and(|u| visible(world, u)));
        for u in world.enemies.values().filter(|u| visible(world, u)) {
            let path = self.positions.entry(u.tag).or_default();
            if path.len() == 3 {
                path.remove(0);
            }
            path.push(xy(u));
        }
    }

    fn stopped_closing(&self, from: Point, tag: u64) -> bool {
        self.positions.get(&tag).is_some_and(|path| {
            path.len() == 3
                && path
                    .windows(2)
                    .all(|p| distance_sq(from, p[1]) >= distance_sq(from, p[0]))
        })
    }

    pub(super) fn target<'a>(
        &self,
        unit: &Unit,
        kind: &UnitType,
        enemies: &[&'a Unit],
        data: &UnitData,
        map: &MapInfo,
        hazards: &[Hazard],
    ) -> Option<&'a Unit> {
        if unit.flying
            || kind.ground_range <= splash::BLAST
            || kind.movement_speed <= 0.
            || unit.orders.len() > 1
            || unit
                .orders
                .first()
                .is_some_and(|o| !matches!(o.ability, ATTACK | 3674))
        {
            return None;
        }
        let from = xy(unit);
        let speed = data.units.get(&splash::BANELING)?.movement_speed;
        let current = unit.orders.first().map(|o| o.target);
        enemies
            .iter()
            .copied()
            .filter(|e| e.kind == splash::BANELING && self.positions.contains_key(&e.tag))
            .filter(|e| {
                if in_reach(unit, kind, e) {
                    return true;
                }
                // At most one second of combined movement before weapon range.
                // Return control after two samples without further approach.
                let gap = distance_sq(from, xy(e)).sqrt()
                    - f64::from(kind.ground_range + unit.radius + e.radius);
                if gap > f64::from(speed + kind.movement_speed) || self.stopped_closing(from, e.tag)
                {
                    return false;
                }
                let angle = direction(from, xy(e));
                let end = step(from, angle, gap);
                opens_hazards(from, end, unit, hazards) && map.walkable(from, end)
            })
            .min_by(|a, b| {
                // Finish the assigned shot unless another threat can be hit sooner.
                let key = |e: &Unit| (!in_reach(unit, kind, e), current != Some(e.tag));
                key(a)
                    .cmp(&key(b))
                    .then_with(|| distance_sq(from, xy(a)).total_cmp(&distance_sq(from, xy(b))))
                    .then(a.tag.cmp(&b.tag))
            })
    }
}

// Buy distance only after firing and while the target is already in reach.
// Keep this a routine move so an actual impact warning can still preempt it.
pub(super) fn reload_step(
    unit: &Unit,
    kind: &UnitType,
    target: &Unit,
    map: &MapInfo,
    hazards: &[Hazard],
) -> Option<Proposal> {
    if unit.cooldown <= READY_COOLDOWN || !in_reach(unit, kind, target) {
        return None;
    }
    let from = xy(unit);
    // Catalog speeds are per normal game second (16 loops).
    let travel = f64::from(kind.movement_speed * unit.cooldown / 16.).min(STRIDE);
    let to = step(from, direction(xy(target), from), travel);
    if !map.walkable(from, to) || !opens_hazards(from, to, unit, hazards) {
        return None;
    }
    Some(Proposal {
        intent: Intent::Routine,
        ..move_proposal(vec![unit.tag], to)
    })
}

/// A hit at the guard's position could also catch a nearby miner.
pub fn shares_blast(guard: &Unit, miner: &Unit) -> bool {
    crate::perception::worker(miner)
        && !miner.flying
        && !miner.lifted()
        && distance_sq(xy(guard), xy(miner)) <= f64::from(splash::BLAST + miner.radius).powi(2)
}

pub fn visible(world: &World, u: &Unit) -> bool {
    u.kind == splash::BANELING
        && u.health > 0.
        && !u.flying
        && !u.lifted()
        && !u.hallucination
        && u.cloak != 1
        && !world.dead_units.contains(&u.tag)
        && crate::perception::enemy_visible(world, u)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::Effect;

    fn encounter() -> (World, UnitData, MapInfo) {
        let mut world = World::default();
        let mut data = UnitData::default();
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([255; 32]);
        let map = MapInfo::decode(&raw).unwrap();
        let unit = |tag, kind, x, y| Unit {
            tag,
            kind,
            x,
            y,
            radius: 0.375,
            health: 30.,
            ..Default::default()
        };
        for (tag, y) in [(1, 6.), (2, 9.)] {
            world.allies.insert(tag, unit(tag, 48, 3., y));
            world.enemies.insert(tag + 2, unit(tag + 2, 9, 11., y));
        }
        world.enemies.insert(5, unit(5, 105, 7., 7.));
        for (kind, ground_range) in [(48, 5.), (105, 0.1), (9, 0.)] {
            data.units.insert(
                kind,
                UnitType {
                    ground_range,
                    movement_speed: 3.,
                    ..Default::default()
                },
            );
        }
        (world, data, map)
    }

    fn orders(memory: &mut Memory, world: &World, data: &UnitData, map: &MapInfo) -> Vec<Proposal> {
        memory.observe(world, true);
        memory.plan(
            &FramePerception::new(world),
            data,
            map,
            &[1, 2],
            Directive::InterceptBanelings,
        )
    }

    #[test]
    fn a_nearer_explosive_does_not_mask_the_guards_existing_kite() {
        let (mut world, data, map) = encounter();
        let guard = world.allies.get_mut(&1).unwrap();
        guard.cooldown = 10.;
        guard.orders.push(Order {
            ability: ATTACK,
            target: 5,
            ..Default::default()
        });
        let actions = |w: &World| {
            Memory::default().plan(&FramePerception::new(w), &data, &map, &[1], Directive::Hold)
        };
        let original = actions(&world);
        assert_eq!(original.len(), 1);
        assert_eq!(original[0].order.ability, MOVE);
        world.enemies.get_mut(&3).unwrap().x = 6.;
        let mixed = actions(&world);
        assert_eq!(mixed.len(), 1);
        assert_eq!(mixed[0].order, original[0].order);
    }

    #[test]
    fn a_reloading_guard_can_step_away_from_a_weaponless_contact_threat() {
        let (mut world, data, map) = encounter();
        world.enemies.retain(|&tag, _| tag == 3);
        world.enemies.get_mut(&3).unwrap().x = 7.;
        let actions = |w: &World| {
            Memory::default().plan(&FramePerception::new(w), &data, &map, &[1], Directive::Hold)
        };
        let ready = actions(&world);
        assert_eq!(ready.len(), 1);
        assert_eq!((ready[0].order.ability, ready[0].order.target), (ATTACK, 3));
        let guard = world.allies.get_mut(&1).unwrap();
        guard.orders.push(ready[0].order.clone());
        guard.cooldown = 10.;
        let step = actions(&world);
        assert_eq!(step.len(), 1);
        assert_eq!(step[0].order.ability, MOVE);
        assert!(step[0].order.point.unwrap().0 < 3.);
        assert_eq!(step[0].intent, Intent::Routine);
        world.allies.get_mut(&1).unwrap().orders[0].target = 77;
        assert!(actions(&world).is_empty());
        world.allies.get_mut(&1).unwrap().orders.clear();
        world.dead_units.push(3);
        assert!(actions(&world).is_empty());
    }

    #[test]
    fn split_without_duplicate_inputs_and_escape_during_reload() {
        let (mut world, data, map) = encounter();
        let mut memory = Memory::default();
        let initial = orders(&mut memory, &world, &data, &map);
        assert_eq!(initial.len(), 2);
        for p in initial {
            assert_eq!(p.tags, vec![p.order.target - 2]);
            world
                .allies
                .get_mut(&p.tags[0])
                .unwrap()
                .orders
                .push(p.order);
        }
        world.tick += 4;
        assert!(orders(&mut memory, &world, &data, &map).is_empty());
        world.tick += 4;
        world.allies.get_mut(&1).unwrap().cooldown = 12.;
        world.effects.push(Effect {
            id: 1,
            positions: vec![(3., 6.)],
            ..Default::default()
        });
        let response = orders(&mut memory, &world, &data, &map);
        let moves: Vec<_> = response.iter().filter(|p| p.tags.contains(&1)).collect();
        assert_eq!(moves.len(), 1);
        assert_eq!(moves[0].intent, Intent::Escape);
        assert_eq!(moves[0].order.ability, MOVE);
    }

    #[test]
    fn step_away_during_reload_only_with_a_safe_route() {
        let (mut world, data, map) = encounter();
        let mut memory = Memory::default();
        world.enemies.get_mut(&3).unwrap().x = 7.;
        world.allies.get_mut(&1).unwrap().cooldown = 8.;
        let first = |plan: Vec<Proposal>| plan.into_iter().find(|p| p.tags.contains(&1)).unwrap();
        let retreat = first(orders(&mut memory, &world, &data, &map));
        assert_eq!(retreat.intent, Intent::Routine);
        assert_eq!(retreat.order.ability, MOVE);
        assert_eq!(retreat.order.point, Some((1.5, 6.)));

        world.effects.push(Effect {
            id: 11,
            positions: vec![(1., 6.)],
            ..Default::default()
        });
        world.tick += 4;
        assert_eq!(
            first(orders(&mut memory, &world, &data, &map)).order.target,
            3
        );
        world.effects.clear();
        world.tick += 4;
        world.allies.get_mut(&1).unwrap().cooldown = READY_COOLDOWN;
        assert_eq!(
            first(orders(&mut memory, &world, &data, &map)).order.target,
            3
        );
    }

    #[test]
    fn feint_and_withdrawal_have_different_orders() {
        let (mut world, data, map) = encounter();
        world.enemies.remove(&4);
        let mut memory = Memory::default();
        for (i, x) in [11., 11.5, 11., 11.5, 12.].into_iter().enumerate() {
            world.tick += 4;
            world.enemies.get_mut(&3).unwrap().x = x;
            let plan = orders(&mut memory, &world, &data, &map);
            let shot = plan.iter().find(|p| p.tags.contains(&1)).unwrap();
            assert_eq!(shot.order.target, if i == 4 { 5 } else { 3 });
        }
        // Even when retreating, a visible explosive inside reach is a shot.
        world.tick += 4;
        world.enemies.get_mut(&3).unwrap().x = 7.;
        assert!(
            orders(&mut memory, &world, &data, &map)
                .iter()
                .any(|p| p.order.target == 3)
        );
    }

    #[test]
    fn lost_contact_and_discontinuous_ticks_reset_motion() {
        let (mut world, _, _) = encounter();
        let mut track = Motion::default();
        for t in [0, 4, 8] {
            world.tick = t;
            track.observe(&world);
        }
        assert!(track.stopped_closing((3., 6.), 3));
        world.enemies.get_mut(&3).unwrap().cloak = 1;
        world.tick += 4;
        track.observe(&world);
        assert!(!track.positions.contains_key(&3));
        assert!(track.stopped_closing((3., 6.), 4));
        world.tick += 24;
        track.observe(&world);
        assert!(!track.stopped_closing((3., 6.), 4));
    }

    #[test]
    fn approach_respects_route_and_followup() {
        let (mut world, data, map) = encounter();
        let mut memory = Memory::default();
        world.enemies.remove(&4);
        let u = world.allies.get_mut(&2).unwrap();
        u.orders = vec![
            Order {
                ability: ATTACK,
                target: 5,
                ..Default::default()
            },
            Order {
                ability: MOVE,
                point: Some((1., 1.)),
                ..Default::default()
            },
        ];
        world.effects.push(Effect {
            id: 11,
            positions: vec![(5.5, 6.)],
            ..Default::default()
        });
        memory.observe(&world, true);
        let plan = plan_orders(
            &FramePerception::new(&world),
            Some(&[2].into_iter().collect()),
            Some(&memory),
            &data,
            &map,
            &[1, 2],
            Directive::InterceptBanelings,
        );
        assert!(
            !plan
                .iter()
                .any(|p| p.order.target == 3 || p.tags.contains(&2))
        );
    }
}
