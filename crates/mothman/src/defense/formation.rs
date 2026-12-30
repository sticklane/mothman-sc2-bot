//! Compare local reload moves with preserving the current firing line.
//! All paths are estimates. Rebuild them from visible observations each frame.
use super::*;
use std::collections::HashMap;

#[derive(Default)]
pub(super) struct Motion {
    tick: Option<u32>,
    elapsed: f32,
    positions: HashMap<u64, Point>,
    velocity: HashMap<u64, Point>,
    stim_until: HashMap<u64, u32>,
    stimulated: BTreeSet<u64>,
}

fn stimulated(u: &Unit) -> bool {
    u.buffs.iter().any(|b| matches!(b, 24 | 27))
}

impl Motion {
    pub(super) fn observe(&mut self, w: &World) {
        if self.tick == Some(w.tick) {
            return;
        }
        let dt = self
            .tick
            .and_then(|t| w.tick.checked_sub(t).filter(|&d| d <= 8));
        self.elapsed = dt.unwrap_or_default() as f32;
        let prev = std::mem::take(&mut self.positions);
        self.velocity.clear();
        let active = std::mem::take(&mut self.stimulated);
        for u in w.allies.values().chain(
            w.enemies
                .values()
                .filter(|u| crate::perception::enemy_visible(w, u)),
        ) {
            if u.health <= 0. || u.hallucination || w.dead_units.contains(&u.tag) {
                continue;
            }
            let p = xy(u);
            self.positions.insert(u.tag, p);
            if stimulated(u) {
                self.stimulated.insert(u.tag);
            }
            if let (Some(d), Some(q)) = (dt, prev.get(&u.tag)) {
                let n = f64::from(d);
                self.velocity
                    .insert(u.tag, ((p.0 - q.0) / n, (p.1 - q.1) / n));
                if stimulated(u) && !active.contains(&u.tag) {
                    // Build 75689. Allow only the part of Stim guaranteed by
                    // a visible off-to-on transition. Never restart on sight.
                    self.stim_until
                        .insert(u.tag, (w.tick - d).saturating_add(240));
                }
            }
        }
        self.stim_until.retain(|k, v| {
            self.stimulated.contains(k) && self.velocity.contains_key(k) && *v > w.tick
        });
        self.tick = Some(w.tick);
    }

    fn travel(&self, u: &Unit, kind: &UnitType, loops: f32) -> f64 {
        let active = if stimulated(u) {
            u.buff_remaining
                .or_else(|| {
                    self.stim_until
                        .get(&u.tag)
                        .map(|end| end.saturating_sub(self.tick.unwrap_or_default()))
                })
                .unwrap_or(0)
        } else {
            0
        };
        f64::from((loops + 0.5 * loops.min(active as f32)) * kind.movement_speed / 16.)
    }

    fn forecast(&self, u: &Unit, kind: &UnitType, loops: f32) -> Point {
        let loops = loops.min(self.elapsed);
        let p = xy(u);
        let Some(&(dx, dy)) = self.velocity.get(&u.tag) else {
            return p;
        };
        let speed = dx.hypot(dy);
        // A teleport is not evidence of sustained motion.
        if speed == 0. || speed > f64::from(kind.movement_speed) * 2. / 16. {
            return p;
        }
        step(
            p,
            dy.atan2(dx),
            (speed * f64::from(loops)).min(self.travel(u, kind, loops)),
        )
    }
}

// Protect an immediately usable cast. Ground spells use the sampled
// point, not weapon radii. Blink's actual displacement is capped at 8
// even though the game advertises a cast range of 500.
fn preserves_cast(u: &Unit, from: Point, to: Point, enemy: Point) -> bool {
    let Some(ids) = u.ready.as_ref() else {
        return false;
    };
    if !ids.contains(&MOVE) {
        return false;
    }
    ids.iter().all(|id| {
        let reach: f64 = match id {
            1442 | 3687 if u.kind == 74 => 8.,
            1526 | 1036 => 9., // Force Field and Psi Storm
            74 => 10.,         // Fungal Growth
            _ => return true,
        };
        distance_sq(from, enemy) > reach.powi(2) || distance_sq(to, enemy) <= reach.powi(2)
    })
}

pub(super) struct Line<'a> {
    pub frame: &'a FramePerception<'a>,
    pub data: &'a UnitData,
    pub map: &'a MapInfo,
    pub motion: &'a Motion,
    pub enemies: &'a [&'a Unit],
    pub hazards: &'a [Hazard],
}

fn relative_clear(a: Point, b: Point, c: Point, d: Point, r: f64) -> bool {
    crate::perception::clears((a.0 - c.0, a.1 - c.1), (b.0 - d.0, b.1 - d.1), (0., 0.), r)
}

impl Line<'_> {
    pub fn plan(&self, actors: Vec<(&Unit, Option<Proposal>)>) -> Vec<Proposal> {
        let mut orders = Vec::new();
        let mut reserved = HashMap::new();
        for (actor, current) in actors {
            if actor.flying || actor.orders.len() > 1 || actor.ready.is_none() {
                orders.extend(current);
                continue;
            }
            let kind = &self.data.units[&actor.kind];
            if kind.ground_range <= 0.
                || kind.movement_speed <= 0.
                || actor.cooldown <= READY_COOLDOWN
            {
                orders.extend(current);
                continue;
            }
            let Some(order) = actor.orders.first() else {
                orders.extend(current);
                continue;
            };
            if !matches!(order.ability, ATTACK | 3674) {
                continue;
            }
            let Some(target) = self
                .enemies
                .iter()
                .copied()
                .find(|e| order.targets_unit(e.tag) && !e.flying && targetable(e))
            else {
                orders.extend(current);
                continue;
            };
            let Some(foe) = self.data.units.get(&target.kind) else {
                continue;
            };
            let from = xy(actor);
            let horizon = actor.cooldown;
            let aim = self.motion.forecast(target, foe, horizon);
            let reach = f64::from(kind.ground_range + actor.radius + target.radius);
            let gap = distance_sq(from, aim).sqrt() - reach;
            let stride = self
                .motion
                .travel(actor, kind, horizon - READY_COOLDOWN)
                .min(STRIDE);
            if stride <= 0. {
                continue;
            }
            let exposed = in_reach(target, foe, actor);
            let danger = f64::from(ground_range(target, foe) + actor.radius + target.radius);
            // Preserve a proven escape. Change it only if the next movement sample
            // predicts losing contact or conflict with another shooter.
            let known = current
                .as_ref()
                .and_then(|p| p.order.point_xy())
                .map(|(x, y)| (x.into(), y.into()));
            let preferred = if gap > 0.
                && gap <= stride
                && !foe.structure
                && !crate::perception::worker(target)
                && distance_sq(from, aim) > distance_sq(from, xy(target))
                && !self
                    .enemies
                    .iter()
                    .any(|e| e.tag != target.tag && targetable(e) && in_reach(actor, kind, e))
            {
                step(from, direction(from, aim), stride)
            } else if let Some(dest) = known {
                dest
            } else if exposed
                && gap < -f64::from(actor.radius)
                && actor.health + actor.shield < actor.health_max + actor.shield_max
                && kind.ground_range > ground_range(target, foe)
            {
                step(from, direction(aim, from), stride)
            } else {
                continue;
            };
            let angle = direction(from, preferred);
            let max_step = stride.min(distance_sq(from, preferred).sqrt());
            let allies = self.frame.query_radius(
                Units::Allies,
                actor.x,
                actor.y,
                (max_step + 2. * STRIDE) as f32 + actor.radius + self.frame.max_ally_radius,
            );
            // Compare short corrections with allowing a rear unit to pass. Rank changes are allowed
            // only when the other actor can pass independently without giving
            // up a ready weapon. Never assume a second command will be admitted.
            let mut chosen = None;
            let mut best = (false, false, false);
            // Use a longer move only if it avoids an incoming attack, lets a
            // healthier ally take the lead, or preserves a safe existing kite.
            for length in [max_step.min(f64::from(actor.radius)), max_step] {
                for offset in [0., 1., -1., 2., -2.] {
                    let to = step(from, angle + offset * FRAC_PI_8, length);
                    if distance_sq(to, aim) > reach * reach
                        || !self.map.walkable(from, to)
                        || !opens_hazards(from, to, actor, self.hazards)
                        || !clear_footprint(self.frame.world, self.data, to)
                        || !self.safe(actor, to, horizon)
                    {
                        continue;
                    }
                    if allies.iter().any(|a| {
                        if a.tag == actor.tag || a.flying {
                            return false;
                        }
                        let p = xy(a);
                        let r = f64::from(a.radius + actor.radius);
                        let Some(k) = self.data.units.get(&a.kind) else {
                            return !relative_clear(from, to, p, p, r);
                        };
                        let ready = a.cooldown <= READY_COOLDOWN
                            && self.enemies.iter().any(|e| in_reach(a, k, e));
                        let next = if ready {
                            p
                        } else {
                            reserved
                                .get(&a.tag)
                                .copied()
                                .unwrap_or_else(|| self.motion.forecast(a, k, horizon))
                        };
                        !relative_clear(from, to, p, next, r) || !relative_clear(from, to, p, p, r)
                    }) {
                        continue;
                    }
                    let exchange = exposed
                        && allies.iter().any(|a| {
                            if a.tag == actor.tag
                                || a.flying
                                || a.health + a.shield <= actor.health + actor.shield
                            {
                                return false;
                            }
                            let Some(k) = self.data.units.get(&a.kind) else {
                                return false;
                            };
                            let p = xy(a);
                            let next = reserved
                                .get(&a.tag)
                                .copied()
                                .unwrap_or_else(|| self.motion.forecast(a, k, horizon));
                            distance_sq(p, aim) > distance_sq(from, aim)
                                && distance_sq(next, aim) < distance_sq(to, aim)
                                && a.cooldown <= horizon
                                && in_reach(a, k, target)
                        });
                    let avoid = exposed && distance_sq(to, aim) > danger * danger;
                    let original = known.is_some_and(|p| distance_sq(p, to) < 1e-8);
                    let score = (avoid, exchange, original);
                    if chosen.is_none() || score > best {
                        chosen = Some(to);
                        best = score;
                    }
                }
            }
            if let Some(p) = chosen {
                if known.is_none() && gap <= 0. && !best.0 && !best.1 {
                    continue;
                }
                reserved.insert(actor.tag, p);
                orders.push(Proposal {
                    intent: Intent::Routine,
                    ..move_proposal(vec![actor.tag], p)
                });
            }
        }
        orders
    }

    fn safe(&self, actor: &Unit, to: Point, loops: f32) -> bool {
        let from = xy(actor);
        self.enemies.iter().all(|e| {
            let Some(k) = self.data.units.get(&e.kind) else {
                return false;
            };
            let next = self.motion.forecast(e, k, loops);
            if !preserves_cast(actor, from, to, xy(e)) {
                return false;
            }
            let range = ground_range(e, k);
            let danger = f64::from(range + actor.radius + e.radius);
            range <= 0.
                || (distance_sq(to, next) >= distance_sq(from, next).min(danger * danger)
                    && (e.flying
                        || relative_clear(
                            from,
                            to,
                            xy(e),
                            next,
                            f64::from(actor.radius + e.radius),
                        )))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn actor() -> Unit {
        Unit {
            tag: 11,
            kind: 74,
            health: 80.,
            ready: Some(vec![MOVE, 1442]),
            ..Default::default()
        }
    }
    #[test]
    fn ready_spell_must_keep_actual_range() {
        let mut u = actor();
        assert!(!preserves_cast(&u, (0., 0.), (-1., 0.), (8., 0.)));
        u.ready = Some(vec![MOVE]);
        assert!(preserves_cast(&u, (0., 0.), (-1., 0.), (8., 0.)));
        u.ready = Some(vec![MOVE, 1526]);
        assert!(preserves_cast(&u, (0., 0.), (-1., 0.), (8., 0.)));
        assert!(!preserves_cast(&u, (0., 0.), (-2., 0.), (8., 0.)));
        u.ready = None;
        assert!(!preserves_cast(&u, (0., 0.), (-1., 0.), (8., 0.)));
    }
    #[test]
    fn stimulus_ends_mid_step_and_fog_resets_evidence() {
        let mut m = Motion::default();
        let k = UnitType {
            movement_speed: 4.,
            ..Default::default()
        };
        let mut w = World::default();
        w.allies.insert(11, actor());
        m.observe(&w);
        w.tick = 4;
        w.allies.get_mut(&11).unwrap().buffs = vec![27];
        m.observe(&w);
        assert_eq!(m.travel(&w.allies[&11], &k, 16.), 6.);
        for t in (8..=232).step_by(4) {
            w.tick = t;
            m.observe(&w);
        }
        assert_eq!(m.travel(&w.allies[&11], &k, 16.), 5.);
        w.tick = 244;
        m.observe(&w);
        assert_eq!(m.travel(&w.allies[&11], &k, 16.), 4.);
    }
    #[test]
    fn no_extrapolation_from_a_blink_or_lost_sighting() {
        let mut m = Motion::default();
        let k = UnitType {
            movement_speed: 4.,
            ..Default::default()
        };
        let mut w = World::default();
        w.enemies.insert(11, actor());
        m.observe(&w);
        w.tick = 4;
        w.enemies.get_mut(&11).unwrap().x = 1.;
        m.observe(&w);
        assert_eq!(m.forecast(&w.enemies[&11], &k, 30.), (2., 0.));
        w.tick = 8;
        w.enemies.get_mut(&11).unwrap().x = 9.;
        m.observe(&w);
        assert_eq!(m.forecast(&w.enemies[&11], &k, 8.), (9., 0.));
        w.tick = 12;
        w.enemies.clear();
        m.observe(&w);
        w.tick = 16;
        w.enemies.insert(11, actor());
        m.observe(&w);
        assert_eq!(m.forecast(&w.enemies[&11], &k, 8.), (0., 0.));
    }
    #[test]
    fn passing_lanes_can_be_clear_or_cross_midstep() {
        assert!(relative_clear((1., 0.), (-1., 0.), (-1., 2.), (1., 2.), 1.));
        assert!(!relative_clear(
            (1., 0.),
            (-1., 0.),
            (-1., 0.),
            (1., 0.),
            1.
        ));
    }
}
