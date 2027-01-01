//! Cover working mineral lines with a Spore or Missile Turret. SC2 checks creep, terrain and builder access.
use mothman::{
    economy::{BuildingPlacement, OpeningBuilding, ProductionBuilding},
    local::building::ranked_placement,
    perception::{town_hall, worker},
    transport::game::LocalGame,
    world::{Unit, UnitData, World},
};

type Point = (f32, f32);

const HALF_WIDTH: f32 = 1.;
const LINE_RADIUS: f32 = 10.;
const LANE_CLEARANCE: f32 = 1.75;
const ZERG_CLOSE_DEFENSE_RADIUS: f32 = 6.0;
const ZERG_IDEAL_DEFENSE_DIST: f32 = 5.0;

pub struct Plan {
    pub building: ProductionBuilding,
    pub kind: OpeningBuilding,
    base: Option<u64>,
}

impl Plan {
    pub fn observe(world: &World, data: &UnitData, kind: OpeningBuilding) -> Option<Self> {
        let halls = world
            .allies
            .values()
            .filter(|u| town_hall(u, world) && u.progress >= 1.);
        let count = halls.clone().count() as u32;
        let building = ProductionBuilding::observe_goal(world, data, kind, count)?;
        if !building.prerequisites_ready() && kind == OpeningBuilding::MissileTurret {
            // A new Bay and a Turret cannot answer an attack already
            // in progress. Invest when there is another line to cover.
            if count < 2 || !halls.clone().any(|h| h.assigned_harvesters > 0) {
                return None;
            }
            let kind = OpeningBuilding::EngineeringBay;
            let building = ProductionBuilding::observe(world, data, kind)?;
            return (building.needs_site()
                && building.prerequisites_ready()
                && building.open_slots().next().is_some())
            .then_some(Self {
                building,
                kind,
                base: None,
            });
        }
        if !building.needs_site()
            || !building.prerequisites_ready()
            || building.open_slots().next().is_none()
        {
            return None;
        }
        let nearest = |base: &Unit| {
            super::threats::attacking_air(world, data)
                .map(|u| distance(point(base), point(u)) - u.radius)
                .fold(f32::INFINITY, f32::min)
        };
        let local = |u: &Unit| nearest(u) <= LINE_RADIUS + data.units[&kind.kind()].air_range;
        let raid = halls.clone().any(local) || halls.clone().count() == 1;
        let base = halls
            .filter(|b| {
                b.assigned_harvesters > 0
                    && (!raid || local(b))
                    && !world.allies.values().any(|s| {
                        s.kind == kind.kind()
                            && s.health > 0.
                            && !world.dead_units.contains(&s.tag)
                            && !s.hallucination
                            && distance(point(b), point(s)) <= LINE_RADIUS
                    })
            })
            .min_by(|a, b| {
                nearest(a)
                    .total_cmp(&nearest(b))
                    .then(b.assigned_harvesters.cmp(&a.assigned_harvesters))
                    .then(a.tag.cmp(&b.tag))
            })?;
        Some(Self {
            building,
            kind,
            base: Some(base.tag),
        })
    }

    /// Observe an outer/expansion static-defense anchor (Shield Battery, Photon Cannon,
    /// Bunker, Missile Turret, Sensor Tower, Spine Crawler, or Spore Crawler) placed
    /// strictly past 5:00 at a working base that has fewer than `per_base` copies of `kind`.
    pub fn observe_anchor(
        world: &World,
        data: &UnitData,
        kind: OpeningBuilding,
        per_base: u32,
        total_cap: u32,
        outer_only: bool,
    ) -> Option<Self> {
        let home = mothman::local::building::home_hall(world).map(point);
        let mut halls: Vec<&Unit> = world
            .allies
            .values()
            .filter(|u| town_hall(u, world) && u.progress >= 1.)
            .collect();
        if halls.len() < 2 {
            return None;
        }
        let goal_total = ((halls.len() as u32).saturating_mul(per_base)).min(total_cap);
        let building = ProductionBuilding::observe_goal(world, data, kind, goal_total)?;
        if !building.needs_site()
            || !building.prerequisites_ready()
            || building.open_slots().next().is_none()
        {
            return None;
        }
        // Sort outermost bases first so forward expansions (nat/3rd/4th) get fortified first.
        halls.sort_by(|a, b| {
            let da = home.map_or(0.0_f32, |h| distance(h, point(a)));
            let db = home.map_or(0.0_f32, |h| distance(h, point(b)));
            db.total_cmp(&da).then(a.tag.cmp(&b.tag))
        });
        let base = halls.into_iter().find(|b| {
            if outer_only && home.is_some_and(|h| distance(h, point(b)) < 12.0) {
                return false;
            }
            if sites(world, data, b, kind).is_empty() {
                return false;
            }
            let existing = world
                .allies
                .values()
                .filter(|s| {
                    s.kind == kind.kind()
                        && s.health > 0.
                        && !world.dead_units.contains(&s.tag)
                        && !s.hallucination
                        && distance(point(b), point(s)) <= LINE_RADIUS + 2.0
                })
                .count() as u32;
            existing < per_base
        })?;
        Some(Self {
            building,
            kind,
            base: Some(base.tag),
        })
    }

    pub fn base_tag(&self) -> Option<u64> {
        self.base
    }

    pub fn target(
        &self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
    ) -> Result<Option<BuildingPlacement>, Box<dyn std::error::Error>> {
        let Some(tag) = self.base else {
            return mothman::local::building::FirstBuilding::default().find_sheltered(
                game,
                world,
                data,
                &self.building,
            );
        };
        let base = &world.allies[&tag];
        let mut points = sites(world, data, base, self.kind);
        let ability = self.building.ability();
        world.placement_failures.exclude(ability, &mut points);
        let Some(&site) = points.first() else {
            return Ok(None);
        };
        // A Drone morphs on the pad. Minimize its trip through traffic.
        // An SCV stays exposed through construction, so keep the existing
        // local assignment for sustained builds.
        let origin = if self.kind == OpeningBuilding::SporeCrawler {
            site
        } else {
            point(base)
        };
        let Some(worker) = self
            .building
            .producer_tags()
            .map(|t| &world.allies[&t.0])
            .filter(|u| distance(point(u), point(base)) <= LINE_RADIUS && u.orders.len() <= 1)
            .min_by(|a, b| {
                distance(point(a), origin)
                    .total_cmp(&distance(point(b), origin))
                    .then(a.tag.cmp(&b.tag))
            })
        else {
            return Ok(None);
        };
        let answers = game.placements(ability, worker.tag, &points)?;
        ranked_placement(game, worker, &points, answers)
    }
}

fn point(unit: &Unit) -> Point {
    (unit.x, unit.y)
}

fn distance(a: Point, b: Point) -> f32 {
    (a.0 - b.0).hypot(a.1 - b.1)
}

fn lane_distance(site: Point, start: Point, end: Point) -> f32 {
    let dx = end.0 - start.0;
    let dy = end.1 - start.1;
    let length_squared = dx * dx + dy * dy;
    if length_squared == 0. {
        return distance(site, start);
    }
    let t = (((site.0 - start.0) * dx + (site.1 - start.1) * dy) / length_squared).clamp(0., 1.);
    distance(site, (start.0 + t * dx, start.1 + t * dy))
}

fn sites(world: &World, data: &UnitData, base: &Unit, defense: OpeningBuilding) -> Vec<(f32, f32)> {
    let range = match defense {
        OpeningBuilding::ShieldBattery | OpeningBuilding::Bunker | OpeningBuilding::SensorTower => {
            6.5
        }
        _ => {
            let Some(kind) = data.units.get(&defense.kind()) else {
                return Vec::new();
            };
            let r = kind.air_range.max(kind.ground_range);
            if r <= 0.0 {
                return Vec::new();
            }
            r
        }
    };
    let home = point(base);
    if !range.is_finite() || !home.0.is_finite() || !home.1.is_finite() {
        return Vec::new();
    }
    let near = |unit: &Unit| distance(home, point(unit)) <= LINE_RADIUS;
    let minerals: Vec<_> = world
        .neutral
        .values()
        .filter(|u| u.mineral_contents > 0 && near(u))
        .collect();
    let active = |u: &Unit| {
        u.health > 0. && !u.flying && !u.hallucination && !world.dead_units.contains(&u.tag)
    };
    let miners: Vec<_> = world
        .allies
        .values()
        .filter(|u| worker(u) && active(u) && near(u))
        .filter(|u| {
            u.orders.first().is_some_and(|o| {
                o.targets_unit(base.tag) || minerals.iter().any(|m| o.targets_unit(m.tag))
            })
        })
        .map(point)
        .collect();
    // Estimate where a visible attacker could start firing at the hall.
    // A turret behind the mineral line can leave that entire arc exposed.
    let posts: Vec<_> = super::threats::attacking_air(world, data)
        .filter_map(|e| {
            let reach = data.units.get(&e.kind)?.ground_range;
            let d = distance(home, point(e));
            if d - e.radius > LINE_RADIUS + range || reach > range || d <= 0. {
                return None;
            }
            // Some beam attacks have no weapon record. Assume equal
            // reach for positioning rather than treating them as melee.
            let reach = if reach > 0. { reach } else { range };
            let scale = ((base.radius + reach + e.radius) / d).min(1.);
            let post = (
                home.0 + (e.x - home.0) * scale,
                home.1 + (e.y - home.1) * scale,
            );
            Some((post, range + e.radius))
        })
        .collect();
    let lanes = world
        .neutral
        .values()
        .filter(|u| (u.mineral_contents > 0 || u.vespene_contents > 0) && near(u))
        .chain(world.allies.values().filter(|u| {
            matches!(u.kind, 88 | 1995) && u.vespene_contents > 0 && active(u) && near(u)
        }));
    let approaches: Vec<_> = minerals
        .iter()
        .filter_map(|m| {
            let length = distance(home, point(m));
            (length > 0.).then(|| {
                let scale = 2. / length;
                (m.x + (m.x - home.0) * scale, m.y + (m.y - home.1) * scale)
            })
        })
        .collect();
    let egress = world
        .allies
        .values()
        .filter(|u| u.tag != base.tag && town_hall(u, world))
        .min_by(|a, b| {
            distance(home, point(a))
                .total_cmp(&distance(home, point(b)))
                .then(a.tag.cmp(&b.tag))
        });
    let inside = |site: Point, u: &Unit, half: f32| {
        (site.0 - u.x).abs().max((site.1 - u.y).abs()) < HALF_WIDTH + half
    };
    let needs_power = matches!(
        defense,
        OpeningBuilding::ShieldBattery | OpeningBuilding::PhotonCannon
    );
    let pylons: Vec<Point> = if needs_power {
        world
            .allies
            .values()
            .filter(|p| matches!(p.kind, 60 | 894) && p.progress >= 1. && active(p))
            .map(point)
            .collect()
    } else {
        Vec::new()
    };
    if needs_power && pylons.is_empty() {
        return Vec::new();
    }
    let tight_zerg_defense = matches!(
        defense,
        OpeningBuilding::SporeCrawler | OpeningBuilding::SpineCrawler
    );
    let reaches = |site, target| distance(site, target) <= range;
    let mut ranked = Vec::new();
    for dx in -10..=10 {
        for dy in -10..=10 {
            // A 2x2 footprint has an integer center.
            let site = (home.0.round() + dx as f32, home.1.round() + dy as f32);
            let home_dist = distance(home, site);
            if home_dist > LINE_RADIUS
                || (needs_power && !pylons.iter().any(|&p| distance(site, p) <= 6.0))
                || inside(site, base, 2.5)
                || world
                    .wall
                    .as_ref()
                    .and_then(|wall| wall.gap)
                    .is_some_and(|gap| distance(site, gap) < LANE_CLEARANCE)
                || egress
                    .is_some_and(|hall| lane_distance(site, home, point(hall)) < LANE_CLEARANCE)
                || lanes
                    .clone()
                    .any(|u| lane_distance(site, home, point(u)) < LANE_CLEARANCE)
            {
                continue;
            }
            let miners_covered = miners.iter().filter(|&&p| reaches(site, p)).count();
            let patches_covered = minerals.iter().filter(|m| reaches(site, point(m))).count();
            let approaches_covered = approaches.iter().filter(|&&p| reaches(site, p)).count();
            if !minerals.is_empty() && patches_covered == 0 && miners_covered == 0 {
                continue;
            }
            let covered = posts
                .iter()
                .filter(|&&(p, r)| distance(site, p) <= r)
                .count();
            // Pull Zerg static defense (Spore/Spine Crawlers) into the ~4.5-5.5t mineral-line
            // / Townhall ring instead of pushing 7.5-9.5t behind the mineral arc, while keeping
            // active attacking-air firing posts strictly first and falling back if obstructed.
            let in_close_ring = tight_zerg_defense && home_dist <= ZERG_CLOSE_DEFENSE_RADIUS;
            ranked.push((
                site,
                (
                    covered,
                    in_close_ring,
                    miners_covered,
                    patches_covered,
                    approaches_covered,
                ),
            ));
        }
    }
    ranked.sort_by(|(a, coverage_a), (b, coverage_b)| {
        coverage_b.cmp(coverage_a).then_with(|| {
            if tight_zerg_defense {
                (distance(home, *a) - ZERG_IDEAL_DEFENSE_DIST)
                    .abs()
                    .total_cmp(&(distance(home, *b) - ZERG_IDEAL_DEFENSE_DIST).abs())
                    .then_with(|| distance(home, *a).total_cmp(&distance(home, *b)))
            } else {
                distance(home, *a).total_cmp(&distance(home, *b))
            }
        })
    });
    ranked.into_iter().map(|(site, _)| site).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, UnitType};

    #[test]
    fn cover_a_second_mining_line_in_prerequisite_order() {
        let mut world = World::default();
        let mut data = UnitData::default();
        for (kind, ability, mineral_cost) in [(22, 322, 125), (23, 323, 100)] {
            data.units.insert(
                kind,
                UnitType {
                    ability,
                    mineral_cost,
                    structure: true,
                    air_range: if kind == 23 { 7. } else { 0. },
                    ..Default::default()
                },
            );
        }
        let unit = |tag, kind, progress| Unit {
            tag,
            kind,
            health: 45.,
            progress,
            assigned_harvesters: if kind == 18 { 8 } else { 0 },
            ..Default::default()
        };
        let observe =
            |w: &World| Plan::observe(w, &data, OpeningBuilding::MissileTurret).map(|p| p.kind);
        world.allies.insert(1, unit(1, 18, 1.));
        world.allies.insert(2, unit(2, 45, 1.));
        assert_eq!(observe(&world), None);
        world.allies.insert(3, unit(3, 18, 1.));
        assert_eq!(observe(&world), Some(OpeningBuilding::EngineeringBay));
        world.allies.insert(4, unit(4, 22, 0.5));
        assert_eq!(observe(&world), None);
        world.allies.get_mut(&4).unwrap().progress = 1.;
        assert_eq!(observe(&world), Some(OpeningBuilding::MissileTurret));
    }

    #[test]
    fn sites_preserve_mining_lanes_and_favor_the_working_drones() {
        let base = Unit {
            tag: 1,
            x: 30.5,
            y: 30.5,
            ..Unit::default()
        };
        let mut world = World::default();
        for (tag, x, y) in [(2, 24., 30.), (3, 37., 30.)] {
            world.neutral.insert(
                tag,
                Unit {
                    tag,
                    x,
                    y,
                    mineral_contents: 500,
                    ..Unit::default()
                },
            );
        }
        world.allies.insert(
            4,
            Unit {
                tag: 4,
                kind: 104,
                x: 36.,
                y: 30.,
                health: 40.,
                orders: vec![Order::unit(0, 3)],
                ..Unit::default()
            },
        );
        let mut data = UnitData::default();
        data.units.insert(
            OpeningBuilding::SporeCrawler.kind(),
            UnitType {
                air_range: 4.,
                ..UnitType::default()
            },
        );

        let ranked = sites(&world, &data, &base, OpeningBuilding::SporeCrawler);
        assert!(distance(ranked[0], point(&world.allies[&4])) <= 4.);
        assert!(ranked.iter().all(|&site| {
            world
                .neutral
                .values()
                .all(|m| lane_distance(site, point(&base), point(m)) >= LANE_CLEARANCE)
                && (site.0 - base.x).abs().max((site.1 - base.y).abs()) >= 3.5
                && site.0.fract() == 0.
                && site.1.fract() == 0.
        }));
        assert_eq!(
            ranked,
            sites(&world, &data, &base, OpeningBuilding::SporeCrawler)
        );
    }

    #[test]
    fn cover_a_visible_firing_approach_without_abandoning_the_line() {
        let mut world = World::default();
        let mut data = UnitData::default();
        let site = OpeningBuilding::SporeCrawler;
        let base = Unit {
            x: 20.5,
            y: 20.5,
            radius: 2.75,
            ..Default::default()
        };
        data.units.insert(
            site.kind(),
            UnitType {
                air_range: 7.,
                ..Default::default()
            },
        );
        // A beam attacker can be present even when its weapon is missing.
        data.units.insert(80, UnitType::default());
        let mut ray = Unit {
            tag: 7,
            kind: 80,
            health: 150.,
            flying: true,
            x: 20.5,
            y: 6.,
            radius: 1.,
            ..Default::default()
        };
        for (tag, x, y) in [
            (2, 21., 26.5),
            (3, 25., 26.5),
            (4, 27., 20.5),
            (5, 28., 21.5),
        ] {
            world.neutral.insert(
                tag,
                Unit {
                    tag,
                    x,
                    y,
                    mineral_contents: 500,
                    ..Default::default()
                },
            );
        }
        let quiet = sites(&world, &data, &base, site);
        let post = (20.5, 9.75);
        assert!(distance(quiet[0], post) > 8.);
        world.enemies.insert(ray.tag, ray.clone());
        let defended = sites(&world, &data, &base, site);
        assert!(distance(defended[0], post) <= 8.);
        assert!(
            world
                .neutral
                .values()
                .any(|m| distance(defended[0], point(m)) <= 7.)
        );
        assert_eq!(quiet.len(), defended.len());
        ray.hallucination = true;
        world.enemies.insert(ray.tag, ray.clone());
        assert_eq!(sites(&world, &data, &base, site), quiet);
        ray.hallucination = false;
        // A shot need only reach the edge of the aircraft.
        ray.y = base.y - (LINE_RADIUS + 7. + ray.radius / 2.);
        world.enemies.insert(ray.tag, ray.clone());
        assert_eq!(sites(&world, &data, &base, site), defended);
        ray.y = 0.5;
        world.enemies.insert(ray.tag, ray.clone());
        assert_eq!(sites(&world, &data, &base, site), quiet);
        ray.y = 6.;
        world.enemies.insert(ray.tag, ray);
        data.units.get_mut(&80).unwrap().ground_range = 10.;
        assert_eq!(sites(&world, &data, &base, site), quiet);
    }

    #[test]
    fn no_sites_without_the_catalog_weapon() {
        assert!(
            sites(
                &World::default(),
                &UnitData::default(),
                &Unit::default(),
                OpeningBuilding::SporeCrawler
            )
            .is_empty()
        );
    }

    #[test]
    fn protoss_anchor_requires_pylon_within_power_radius_of_candidate_sites() {
        let mut world = World::default();
        let data = UnitData::default();
        let base = Unit {
            tag: 1,
            kind: 59,
            x: 30.,
            y: 30.,
            health: 1000.,
            progress: 1.,
            ..Default::default()
        };
        world.allies.insert(1, base.clone());
        // Mineral line on the west side of the Nexus (x=23, y=30).
        world.neutral.insert(
            2,
            Unit {
                tag: 2,
                kind: 341,
                x: 23.,
                y: 30.,
                mineral_contents: 900,
                ..Default::default()
            },
        );
        // Pylon 10t away on the EAST side (x=40, y=30): cannot power the mineral line -> 0 sites!
        world.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 60,
                x: 40.,
                y: 30.,
                health: 200.,
                progress: 1.,
                ..Default::default()
            },
        );
        assert!(
            sites(&world, &data, &base, OpeningBuilding::ShieldBattery).is_empty(),
            "distant Pylon 10t away must not produce unpowered ShieldBattery sites"
        );
        // Pylon right next to the mineral line (x=26, y=32) -> produces powered sites within <= 6t!
        world.allies.insert(
            4,
            Unit {
                tag: 4,
                kind: 60,
                x: 26.,
                y: 32.,
                health: 200.,
                progress: 1.,
                ..Default::default()
            },
        );
        let powered = sites(&world, &data, &base, OpeningBuilding::ShieldBattery);
        assert!(!powered.is_empty());
        assert!(
            powered.iter().all(|&p| distance(p, (26., 32.)) <= 6.0),
            "every ShieldBattery candidate must lie strictly inside 6.0t Pylon power radius"
        );
    }

    #[test]
    fn spore_crawler_pulls_into_close_mineral_line_ring_around_townhall() {
        let mut world = World::default();
        let mut data = UnitData::default();
        let base = Unit {
            tag: 1,
            kind: 86,
            x: 30.5,
            y: 30.5,
            health: 1500.,
            progress: 1.,
            ..Default::default()
        };
        world.allies.insert(1, base.clone());
        data.units.insert(
            OpeningBuilding::SporeCrawler.kind(),
            UnitType {
                air_range: 7.,
                ..Default::default()
            },
        );
        // Realistic 8-patch crescent mineral arc ~6.0-6.8t west of Hatchery + 2 geysers.
        for (i, &(x, y)) in [
            (25.0, 26.0),
            (24.5, 27.5),
            (24.0, 29.0),
            (24.0, 30.5),
            (24.0, 32.0),
            (24.5, 33.5),
            (25.0, 35.0),
            (26.0, 36.0),
        ]
        .iter()
        .enumerate()
        {
            let tag = 10 + i as u64;
            world.neutral.insert(
                tag,
                Unit {
                    tag,
                    kind: 341,
                    x,
                    y,
                    mineral_contents: 1500,
                    ..Default::default()
                },
            );
            // Active Drone mining each patch.
            let dtag = 100 + i as u64;
            world.allies.insert(
                dtag,
                Unit {
                    tag: dtag,
                    kind: 104,
                    x: x + 2.0,
                    y,
                    health: 40.,
                    progress: 1.,
                    orders: vec![Order::unit(0, tag)],
                    ..Default::default()
                },
            );
        }
        for (tag, x, y) in [(30, 27.5, 23.5), (31, 27.5, 37.5)] {
            world.neutral.insert(
                tag,
                Unit {
                    tag,
                    kind: 342,
                    x,
                    y,
                    vespene_contents: 2000,
                    ..Default::default()
                },
            );
        }
        let ranked = sites(&world, &data, &base, OpeningBuilding::SporeCrawler);
        assert!(!ranked.is_empty());
        let best_dist = distance(point(&base), ranked[0]);
        assert!(
            (4.0..=5.8).contains(&best_dist),
            "Spore Crawler should sit close (~4.5-5.5t) to Hatchery/mineral line, got {best_dist:.2}t at {:?}",
            ranked[0]
        );
        assert!(
            world
                .neutral
                .values()
                .all(|m| lane_distance(ranked[0], point(&base), point(m)) >= LANE_CLEARANCE),
            "Spore Crawler must still keep mining lanes clear"
        );
    }
}
