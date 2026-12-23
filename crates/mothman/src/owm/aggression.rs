//! Early opening evidence from player-visible units and remembered structures.
//! Thresholds mirror the early aggression inputs in lib/opponent-world-model.rkt.

use super::{EnemyStructureHistory, OwmScouting, army::excluded};
use crate::world::{UnitData, World};
use std::collections::{HashMap, HashSet};

type Point = (f32, f32);

pub fn retain_rush(peaceful: bool, previous: bool, observed: bool) -> bool {
    !peaceful && (previous || observed)
}

#[derive(Clone, Copy, Debug)]
struct Contact {
    tick: u32,
    kind: u32,
    point: Point,
}

#[derive(Debug, Default)]
pub struct OwmAggressionHistory {
    tick: Option<u32>,
    workers: HashMap<u64, Contact>,
    combat: HashMap<u64, Contact>,
    killed_lings: usize,
    dead: HashSet<u64>,
    early_pool: bool,
    worker_rush_tick: Option<u32>,
    recent_reapers: Option<(f64, u32)>,
}

impl OwmAggressionHistory {
    pub(super) fn observe(
        &mut self,
        world: &World,
        data: &UnitData,
        structures: &EnemyStructureHistory,
        [our_main, our_natural, enemy_main]: [Option<Point>; 3],
        scouting: OwmScouting,
    ) -> f64 {
        let tick = world.tick;
        if self.tick.is_some_and(|previous| tick < previous) {
            *self = Self::default();
        }
        self.tick = Some(tick);
        self.observe_contacts(world, data);
        let own_distance = |point| {
            [our_main, our_natural]
                .into_iter()
                .flatten()
                .filter(|&(x, y)| x.is_finite() && y.is_finite())
                .map(|anchor| squared_distance(point, anchor))
                .fold(f32::INFINITY, f32::min)
        };
        let enemy_main = enemy_main.filter(|&(x, y)| x.is_finite() && y.is_finite());
        let mut score = self.reaper_score(tick, data);

        if let Some(enemy) = enemy_main {
            let broad_perimeter =
                our_main.is_some_and(|home| squared_distance(home, enemy) > 1600.);
            let near_home = |point| {
                let own = own_distance(point);
                let enemy = squared_distance(point, enemy);
                if broad_perimeter {
                    own <= 1024. && enemy > 400.
                } else {
                    own <= 400. && own <= enemy
                }
            };
            if self.worker_rush(world, data, near_home) {
                score = score.max(0.91);
            }
            if structures.records().any(|s| {
                // Barracks, Factory, Starport, Gateway/Warp Gate, Robo, Stargate,
                // Cannon, Bunker, and Spine Crawler, including their mode aliases.
                let production_or_defense = matches!(
                    s.kind,
                    21 | 24 | 27 | 28 | 43 | 44 | 46 | 62 | 66 | 67 | 71 | 98 | 133 | 139
                );
                let point = (s.x, s.y);
                let enemy_distance = squared_distance(point, enemy);
                production_or_defense
                    && enemy_distance > 1764.
                    && (own_distance(point) < enemy_distance || enemy_distance > 2304.)
            }) {
                score = score.max(0.85);
            }
        }

        let recent_lings = self
            .combat
            .values()
            .filter(|s| s.kind == 105 && tick - s.tick <= 224)
            .count();
        let pool_start = structures
            .records()
            .filter(|s| s.kind == 89)
            .filter_map(|s| s.estimated_start_tick)
            .min();
        let early_pool_now = pool_start.is_some_and(|start| start <= 950)
            || structures.records().any(|s| {
                s.kind == 89
                    && ((s.progress >= 0.99 && s.last_seen_tick <= 1950)
                        || (s.progress >= 0.50 && s.last_seen_tick <= 1450))
            })
            || (tick <= 2700 && recent_lings >= 6);
        let two_bases = scouting
            .confirmed_enemy_bases
            .is_some_and(|bases| bases >= 2);
        let peaceful_pool_first = enemy_main.is_some_and(|enemy| {
            let mut known_lings = self.combat.values().filter(|s| s.kind == 105).peekable();
            let ling_near_our_side = known_lings
                .clone()
                .any(|s| own_distance(s.point) < squared_distance(s.point, enemy));
            let can_place_lings = known_lings.peek().is_none() || our_main.is_some();
            let fast_natural = structures.records().any(|s| {
                matches!(s.kind, 86 | 100 | 101)
                    && squared_distance((s.x, s.y), enemy) > 196.
                    && s.estimated_start_tick.is_some_and(|start| start <= 1904)
            });
            can_place_lings
                && known_lings.count() + self.killed_lings < 4
                && !ling_near_our_side
                && (fast_natural || pool_start.is_some_and(|start| start > 605))
        });
        let peaceful = two_bases && (peaceful_pool_first || (tick > 4368 && recent_lings < 6));
        self.early_pool = retain_rush(peaceful, self.early_pool, early_pool_now);
        if self.early_pool {
            score = score.max(0.72);
        }

        // Only the time window independent of negative scouting is supported.
        // Earlier Protoss and later one-base cases require the state of the
        // enemy natural or a main-interior survey that Rust does not track.
        if scouting.confirmed_enemy_bases == Some(1) && scouting.confirmed_enemy_gases >= 2 {
            let main_hall = enemy_main.and_then(|main| {
                structures.records().find(|s| {
                    !s.flying
                        && matches!(s.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
                        && squared_distance((s.x, s.y), main) <= 49.
                })
            });
            let earliest = match main_hall.map(|s| s.kind) {
                Some(18 | 130 | 132) => 3248,
                Some(59) => 3584,
                Some(86 | 100 | 101) => 2688,
                _ => u32::MAX,
            };
            if (earliest..=5376).contains(&tick) {
                score = score.max(0.75);
            }
        }
        score
    }

    fn observe_contacts(&mut self, world: &World, data: &UnitData) {
        let tick = world.tick;
        for &tag in &world.dead_units {
            self.dead.insert(tag);
            self.workers.remove(&tag);
            self.killed_lings +=
                usize::from(self.combat.remove(&tag).is_some_and(|s| s.kind == 105));
        }
        self.workers
            .retain(|tag, s| tick - s.tick <= 112 && !world.allies.contains_key(tag));
        self.combat
            .retain(|tag, s| tick - s.tick <= 2464 && !world.allies.contains_key(tag));
        for (&tag, unit) in &world.enemies {
            if tag == 0
                || tag != unit.tag
                || self.dead.contains(&tag)
                || world.allies.contains_key(&tag)
                || unit.hallucination
                || unit.cloak == 1
                || !unit.health.is_finite()
                || unit.health <= 0.
                || !unit.x.is_finite()
                || !unit.y.is_finite()
                || !crate::perception::enemy_visible(world, unit)
            {
                continue;
            }
            let sighting = Contact {
                tick,
                kind: unit.kind,
                point: (unit.x, unit.y),
            };
            if matches!(unit.kind, 45 | 84 | 104 | 116) {
                self.workers.insert(tag, sighting);
            } else {
                self.workers.remove(&tag);
            }
            if !excluded(unit.kind)
                && data
                    .units
                    .get(&unit.kind)
                    .is_some_and(|kind| !kind.structure)
            {
                self.combat.insert(tag, sighting);
            } else {
                self.combat.remove(&tag);
            }
        }
    }

    fn worker_rush(
        &mut self,
        world: &World,
        data: &UnitData,
        near_home: impl Fn(Point) -> bool,
    ) -> bool {
        let tick = world.tick;
        if !self.combat.is_empty()
            || !(tick < 3360
                || (tick < 5376 && self.worker_rush_tick.is_some_and(|last| tick - last <= 672)))
        {
            return false;
        }
        let mut workers: Vec<_> = self
            .workers
            .values()
            .filter(|worker| near_home(worker.point))
            .collect();
        workers.sort_unstable_by_key(|s| std::cmp::Reverse(s.tick));
        let mut distinct: Vec<&Contact> = Vec::new();
        for worker in workers {
            if !distinct.iter().any(|s| {
                let delta = s.tick - worker.tick;
                let reach = (4. * delta as f32 / 22.4).max(3.5);
                delta > 0 && squared_distance(s.point, worker.point) <= reach * reach
            }) {
                distinct.push(worker);
                if distinct.len() == 4 {
                    break;
                }
            }
        }
        if distinct.len() < 4 {
            return false;
        }
        let friendly_supply = world
            .allies
            .values()
            .filter(|u| !excluded(u.kind) && u.health > 0.)
            .filter_map(|u| data.units.get(&u.kind))
            .filter(|kind| !kind.structure)
            .map(|kind| kind.food_required)
            .sum::<f32>();
        if friendly_supply >= 6. {
            return false;
        }
        self.worker_rush_tick = Some(tick);
        true
    }

    fn reaper_score(&mut self, tick: u32, data: &UnitData) -> f64 {
        let (reapers, other_value) =
            self.combat
                .values()
                .fold((0.0_f64, 0.0_f64), |(count, value), contact| {
                    if contact.kind == 49 {
                        (count + 1., value)
                    } else {
                        let worth = data.units.get(&contact.kind).map_or(50., |kind| {
                            (f64::from(kind.mineral_cost) + 1.5 * f64::from(kind.vespene_cost))
                                .max(50.)
                        });
                        (count, value + worth)
                    }
                });
        let previous = self.recent_reapers.map_or(0., |(count, last)| {
            let age = f64::from(tick - last) / 22.4;
            if age <= 180. {
                count * 0.5_f64.powf(age / 150.)
            } else {
                0.
            }
        });
        let effective = reapers.max(previous);
        if reapers > 0. {
            let retained = self.recent_reapers.map_or(0., |(count, last)| {
                let age = f64::from(tick - last) / 22.4;
                count * 0.5_f64.powf(age / 180.)
            });
            self.recent_reapers = Some((reapers.max(retained), tick));
        }
        if effective < 2. {
            return 0.;
        }
        let seconds = f64::from(tick) / 22.4;
        let share = 125. * effective / (125. * effective + other_value);
        if !(share >= 0.35 || (seconds < 360. && (share >= 0.25 || other_value < 500.))) {
            return 0.;
        }
        let per_minute = if seconds > 40. {
            60. * effective / (seconds - 35.).max(50.)
        } else {
            1.5 * effective
        };
        let rate = ((per_minute - 1.2).max(0.) / 4.5).tanh();
        let share_excess = ((share - 0.30) / 0.70).clamp(0., 1.);
        0.78 + 0.18 * (0.19 * (effective - 2.) + 0.30 * rate + 0.16 * share_excess).tanh()
    }
}

fn squared_distance(a: Point, b: Point) -> f32 {
    (a.0 - b.0).powi(2) + (a.1 - b.1).powi(2)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::{Unit, UnitType};

    const HOME: Point = (10., 10.);
    const ENEMY: Point = (90., 90.);
    const NATURAL: Point = (80., 78.);
    const ANCHORS: [Option<Point>; 3] = [Some(HOME), None, Some(ENEMY)];

    #[derive(Default)]
    struct Match {
        world: World,
        data: UnitData,
        history: OwmAggressionHistory,
        structures: EnemyStructureHistory,
    }

    impl Match {
        fn enemy(&mut self, tag: u64, kind: u32, (x, y): Point, progress: f32, structure: bool) {
            self.data.units.insert(
                kind,
                UnitType {
                    structure,
                    ..UnitType::default()
                },
            );
            self.world.enemies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x,
                    y,
                    progress,
                    health: 30.,
                    ..Unit::default()
                },
            );
        }

        fn score(&mut self, tick: u32, anchors: [Option<Point>; 3]) -> f64 {
            self.world.tick = tick;
            self.structures.observe(&self.world, &self.data);
            let mut scouting = OwmScouting::from_histories(
                Default::default(),
                &self.structures,
                &[ENEMY, NATURAL],
            );
            scouting.observe_aggression(
                &mut self.history,
                &self.world,
                &self.data,
                &self.structures,
                anchors,
            );
            scouting.early_aggression
        }
    }

    #[test]
    fn pool_progress_distinguishes_a_rush_and_clears_on_a_peaceful_natural() {
        let mut game = Match::default();
        game.enemy(1, 86, ENEMY, 1., true);
        game.enemy(2, 89, (93., 91.), 0.5, true);
        assert_eq!(game.score(1400, ANCHORS), 0.72);
        game.world.enemies.clear();
        assert_eq!(game.score(1500, ANCHORS), 0.72);
        game.enemy(3, 86, NATURAL, 0.1, true);
        assert_eq!(game.score(1550, ANCHORS), 0.);

        let mut game = Match::default();
        game.enemy(2, 89, (93., 91.), 0.5, true);
        assert_eq!(game.score(1650, ANCHORS), 0.);
    }

    #[test]
    fn early_lings_require_six_genuine_contacts_and_latch_until_reset() {
        let mut game = Match::default();
        for tag in 1..=6 {
            game.enemy(tag, 105, ENEMY, 1., false);
        }
        game.world.enemies.get_mut(&6).unwrap().hallucination = true;
        assert_eq!(game.score(2600, [None; 3]), 0.);
        game.world.enemies.get_mut(&6).unwrap().hallucination = false;
        assert_eq!(game.score(2650, [None; 3]), 0.72);
        game.world.enemies.clear();
        assert_eq!(game.score(3000, [None; 3]), 0.72);
        assert_eq!(game.score(100, [None; 3]), 0.);
    }

    #[test]
    fn proxy_needs_enemy_main_geometry_and_remains_evidence_in_fog() {
        let mut game = Match::default();
        game.enemy(1, 60, HOME, 1., true);
        assert_eq!(game.score(1800, ANCHORS), 0.);
        game.enemy(2, 66, HOME, 0.5, true);
        assert_eq!(game.score(1850, [None; 3]), 0.);
        assert_eq!(game.score(1900, ANCHORS), 0.85);
        game.world.enemies.clear();
        assert_eq!(game.score(1950, ANCHORS), 0.85);
        game.world.dead_units.push(2);
        assert_eq!(game.score(2000, ANCHORS), 0.);
    }

    #[test]
    fn worker_rush_requires_distinct_workers_and_recent_contact() {
        let mut game = Match::default();
        for tag in 1..=4 {
            game.world.enemies.clear();
            game.enemy(tag, 84, HOME, 1., false);
            assert_eq!(game.score(3000 + tag as u32, ANCHORS), 0.);
        }
        for tag in 1..=4 {
            game.enemy(tag, 84, HOME, 1., false);
        }
        assert_eq!(game.score(3300, ANCHORS), 0.91);
        game.world.enemies.clear();
        assert_eq!(game.score(3410, ANCHORS), 0.91);
        assert_eq!(game.score(3413, ANCHORS), 0.);
    }

    #[test]
    fn one_scouting_reaper_is_below_the_multi_reaper_floor() {
        let mut game = Match::default();
        game.enemy(1, 49, HOME, 1., false);
        assert_eq!(game.score(1800, ANCHORS), 0.);
        game.enemy(2, 49, HOME, 1., false);
        assert!((0.78..=0.96).contains(&game.score(1850, ANCHORS)));
    }

    #[test]
    fn double_gas_requires_positive_main_and_distinct_geysers() {
        let mut game = Match::default();
        game.enemy(1, 18, ENEMY, 1., true);
        game.enemy(2, 20, (93., 91.), 1., true);
        game.enemy(3, 20, (93.5, 91.), 1., true);
        assert_eq!(game.score(3248, ANCHORS), 0.);
        game.enemy(3, 20, (86., 91.), 1., true);
        assert_eq!(game.score(3250, ANCHORS), 0.75);
        assert_eq!(game.score(5377, ANCHORS), 0.);
    }
}
