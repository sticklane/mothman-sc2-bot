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
                .map(|u| distance(point(base), point(u)))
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
        let Some(worker) = self
            .building
            .producer_tags()
            .map(|t| &world.allies[&t.0])
            .filter(|u| distance(point(u), point(base)) <= LINE_RADIUS && u.orders.len() <= 1)
            .min_by(|a, b| {
                distance(point(a), point(base))
                    .total_cmp(&distance(point(b), point(base)))
                    .then(a.tag.cmp(&b.tag))
            })
        else {
            return Ok(None);
        };
        let mut points = sites(world, data, base, self.kind);
        let ability = self.building.ability();
        world.placement_failures.exclude(ability, &mut points);
        if points.is_empty() {
            return Ok(None);
        }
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
    let Some(range) = data.units.get(&defense.kind()).map(|kind| kind.air_range) else {
        return Vec::new();
    };
    let home = point(base);
    if !range.is_finite() || range <= 0. || !home.0.is_finite() || !home.1.is_finite() {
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
            u.orders
                .first()
                .is_some_and(|o| o.target == base.tag || minerals.iter().any(|m| m.tag == o.target))
        })
        .map(point)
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
    let reaches = |site, target| distance(site, target) <= range;
    let mut ranked = Vec::new();
    for dx in -10..=10 {
        for dy in -10..=10 {
            // A 2x2 footprint has an integer center.
            let site = (home.0.round() + dx as f32, home.1.round() + dy as f32);
            if distance(home, site) > LINE_RADIUS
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
            ranked.push((site, (miners_covered, patches_covered, approaches_covered)));
        }
    }
    ranked.sort_by(|(a, coverage_a), (b, coverage_b)| {
        coverage_b
            .cmp(coverage_a)
            .then_with(|| distance(home, *a).total_cmp(&distance(home, *b)))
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
                orders: vec![Order {
                    ability: 0,
                    target: 3,
                    point: None,
                }],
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
}
