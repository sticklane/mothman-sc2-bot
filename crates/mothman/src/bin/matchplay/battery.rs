//! Place support by a real expansion, using the ordinary supply and building plans.
use mothman::{
    economy::{
        BuildingPlacement, OpeningBuilding, ProducerTag, ProductionBuilding, SupplyProduction,
        SupplyTarget,
    },
    transport::game::LocalGame,
    world::{Unit, UnitData, World},
};
use std::error::Error;

type Point = (f32, f32);

pub struct Support {
    pub building: ProductionBuilding,
    base: Point,
    forward: Point,
    power: Vec<Point>,
    pending_power: bool,
    supply_spent: bool,
    pylon_only: bool,
}

fn distance(a: Point, b: Point) -> f32 {
    (a.0 - b.0).hypot(a.1 - b.1)
}
fn xy(u: &Unit) -> Point {
    (u.x, u.y)
}

pub fn redirect_pylon(spent: bool, pending: bool, covered: bool) -> bool {
    !spent && !pending && !covered
}

pub fn build_battery(tech: bool, power: bool, ordered: bool, built: bool) -> bool {
    tech && power && !ordered && !built
}

impl Support {
    pub fn observe(
        world: &World,
        data: &UnitData,
        starts: &[Point],
        start: Option<u64>,
        pylon_only: bool,
        supply_spent: bool,
    ) -> Result<Option<Self>, &'static str> {
        let Some(home) = start.and_then(|t| world.allies.get(&t)) else {
            return Ok(None);
        };
        let alive = |u: &&Unit| {
            u.health > 0. && !u.hallucination && !u.flying && !world.dead_units.contains(&u.tag)
        };
        let Some(base) = world
            .allies
            .values()
            .filter(alive)
            .filter(|u| u.kind == 59 && u.tag != home.tag)
            .min_by_key(|u| u.tag)
            .map(xy)
        else {
            return Ok(None);
        };
        let Some(aim) = starts
            .iter()
            .copied()
            .filter(|&p| distance(xy(home), p) > 4.)
            .min_by(|&a, &b| distance(a, base).total_cmp(&distance(b, base)))
        else {
            return Ok(None);
        };
        let length = distance(aim, base);
        if !length.is_finite() || length <= 4. {
            return Ok(None);
        }
        let forward = ((aim.0 - base.0) / length, (aim.1 - base.1) / length);
        let mut power = vec![];
        let mut pending_power = false;
        for u in world
            .allies
            .values()
            .filter(alive)
            .filter(|u| matches!(u.kind, 60 | 894) && distance(xy(u), base) < 10.)
        {
            if u.progress >= 1. {
                power.push(xy(u));
            } else {
                pending_power = true;
            }
        }
        let building = ProductionBuilding::observe(world, data, OpeningBuilding::ShieldBattery)
            .ok_or("missing Shield Battery data")?;
        Ok(Some(Self {
            building,
            base,
            forward,
            power,
            pending_power,
            pylon_only,
            supply_spent,
        }))
    }

    // Both buildings have a two-tile footprint. Leave the mineral line and
    // the direct forward path open. Prefer power behind the front Battery.
    fn sites(&self, world: &World, pylon: bool) -> Vec<Point> {
        let resources: Vec<_> = world
            .neutral
            .values()
            .filter(|u| u.mineral_contents > 0 || u.vespene_contents > 0)
            .map(xy)
            .collect();
        let (fx, fy) = self.forward;
        let mut ranked = vec![];
        for dx in -7..=7 {
            for dy in -7..=7 {
                let p = (
                    self.base.0.round() + dx as f32,
                    self.base.1.round() + dy as f32,
                );
                let (x, y) = (p.0 - self.base.0, p.1 - self.base.1);
                let depth = x * fx + y * fy;
                let lateral = (y * fx - x * fy).abs();
                if !(4.0..=6.5).contains(&x.hypot(y))
                    || lateral < 1.5
                    || resources.iter().any(|&r| distance(p, r) < 4.0)
                {
                    continue;
                }
                let score = if pylon {
                    depth.abs() + (lateral - 4.5).abs()
                } else {
                    if !self.power.iter().any(|&source| distance(source, p) <= 6.5)
                        || (depth - 6.5).hypot(lateral) > 6.
                    {
                        continue;
                    }
                    (depth - 4.).abs() + (lateral - 2.).abs()
                };
                ranked.push((score, p));
            }
        }
        ranked.sort_by(|a, b| a.0.total_cmp(&b.0));
        ranked.into_iter().map(|(_, p)| p).collect()
    }

    fn place(
        &self,
        game: &mut LocalGame,
        world: &World,
        ability: u32,
        builders: impl Iterator<Item = ProducerTag>,
        pylon: bool,
    ) -> Result<Option<BuildingPlacement>, Box<dyn Error>> {
        let Some(builder) = builders
            .filter(|t| {
                let u = &world.allies[&t.0];
                u.orders.len() <= 1 && !u.buffs.iter().any(|b| matches!(b, 271..=275))
            })
            .min_by(|a, b| {
                let d = |t: &ProducerTag| distance(xy(&world.allies[&t.0]), self.base);
                d(a).total_cmp(&d(b)).then(a.0.cmp(&b.0))
            })
        else {
            return Ok(None);
        };
        let points = self.sites(world, pylon);
        if points.is_empty() {
            return Ok(None);
        }
        let answers = game.placements(ability, builder.0, &points)?;
        let legal: Vec<_> = points
            .into_iter()
            .zip(answers)
            .filter_map(|(p, ok)| ok.then_some(p))
            .collect();
        if legal.is_empty() {
            return Ok(None);
        }
        let paths = game.path_distances(builder.0, &legal)?;
        Ok(legal
            .into_iter()
            .zip(paths)
            .find(|&(p, d)| d.is_finite() && (d > 0. || xy(&world.allies[&builder.0]) == p))
            .map(|((x, y), _)| BuildingPlacement { builder, x, y }))
    }

    pub fn pylon(
        &self,
        game: &mut LocalGame,
        world: &World,
        supply: &SupplyProduction,
    ) -> Result<Option<SupplyTarget>, Box<dyn Error>> {
        if !redirect_pylon(
            self.supply_spent,
            self.pending_power,
            !self.power.is_empty() && !self.sites(world, false).is_empty(),
        ) {
            return Ok(None);
        }
        Ok(self
            .place(game, world, supply.ability(), supply.producer_tags(), true)?
            .map(|BuildingPlacement { builder, x, y }| SupplyTarget::Placement { builder, x, y }))
    }

    pub fn target(
        &self,
        game: &mut LocalGame,
        world: &World,
    ) -> Result<Option<BuildingPlacement>, Box<dyn Error>> {
        let b = &self.building;
        if self.pylon_only
            || !build_battery(
                b.prerequisites_ready(),
                !self.power.is_empty(),
                b.observed_pending(),
                b.goal_already_complete(),
            )
        {
            return Ok(None);
        }
        self.place(game, world, b.ability(), b.producer_tags(), false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::UnitType;

    fn fixture() -> (World, UnitData) {
        let mut w = World::default();
        let mut d = UnitData::default();
        d.units.insert(
            1910,
            UnitType {
                ability: 895,
                structure: true,
                mineral_cost: 100,
                ..Default::default()
            },
        );
        for (tag, kind, x, y) in [
            (1, 59, 2., 2.),
            (2, 59, 40.5, 50.5),
            (3, 72, 7., 7.),
            (4, 60, 40., 55.),
            (5, 84, 36., 50.),
        ] {
            w.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x,
                    y,
                    health: 10.,
                    progress: if tag == 2 { 0.4 } else { 1. },
                    powered: true,
                    ..Default::default()
                },
            );
        }
        (w, d)
    }

    fn support(w: &World, d: &UnitData) -> Option<Support> {
        Support::observe(w, d, &[(2., 2.), (80., 50.5)], Some(1), false, false).unwrap()
    }

    #[test]
    fn support_requires_an_observed_expansion_and_an_approach() {
        let (mut w, d) = fixture();
        assert!(
            Support::observe(&w, &d, &[], Some(1), false, false)
                .unwrap()
                .is_none()
        );
        assert!(
            Support::observe(&w, &d, &[(80., 50.5)], None, false, false)
                .unwrap()
                .is_none()
        );
        let s = support(&w, &d).unwrap();
        assert_eq!(s.base, (40.5, 50.5));
        assert_eq!(s.forward, (1., 0.));
        assert_eq!(s.building.price().minerals, 100);
        assert_eq!(s.building.ability(), 895);
        assert!(s.building.prerequisites_ready());
        assert_eq!(s.building.producer_tags().count(), 1);
        w.allies.get_mut(&3).unwrap().powered = false;
        assert!(!support(&w, &d).unwrap().building.prerequisites_ready());
        w.dead_units.push(2);
        assert!(support(&w, &d).is_none());
    }

    #[test]
    fn sites_respect_power_the_mineral_line_and_the_guard_position() {
        let (mut w, d) = fixture();
        w.neutral.insert(
            80,
            Unit {
                tag: 80,
                x: 40.,
                y: 46.,
                mineral_contents: 900,
                ..Default::default()
            },
        );
        let s = support(&w, &d).unwrap();
        let sites = s.sites(&w, false);
        assert!(!sites.is_empty());
        assert!(
            sites
                .iter()
                .all(|&p| distance(p, (40., 55.)) <= 6.5 && distance(p, (47., 50.5)) <= 6.)
        );
        let pylons = s.sites(&w, true);
        assert!(!pylons.is_empty());
        assert!(
            pylons
                .iter()
                .chain(&sites)
                .all(|&p| distance(p, (40., 46.)) >= 4. && (p.1 - 50.5).abs() >= 1.5)
        );
        w.allies.get_mut(&4).unwrap().progress = 0.5;
        let s = support(&w, &d).unwrap();
        assert!(s.pending_power && s.sites(&w, false).is_empty());
        w.dead_units.push(4);
        let s = support(&w, &d).unwrap();
        assert!(!s.pending_power && s.power.is_empty());
    }

    #[test]
    fn losing_power_does_not_reopen_the_supply_experiment() {
        assert!(redirect_pylon(false, false, false));
        assert!(!redirect_pylon(false, true, false));
        assert!(!redirect_pylon(false, false, true));
        assert!(!redirect_pylon(true, false, false));
    }

    #[test]
    fn no_duplicate_battery_during_construction_or_after_completion() {
        let (mut w, d) = fixture();
        for progress in [0.25, 1.] {
            w.allies.insert(
                6,
                Unit {
                    tag: 6,
                    kind: 1910,
                    progress,
                    health: 50.,
                    ..Default::default()
                },
            );
            let s = support(&w, &d).unwrap();
            let b = s.building;
            assert_eq!(b.observed_pending(), progress < 1.);
            assert_eq!(b.goal_already_complete(), progress >= 1.);
            assert!(!build_battery(
                b.prerequisites_ready(),
                !s.power.is_empty(),
                b.observed_pending(),
                b.goal_already_complete()
            ));
        }
    }
}
