//! Native exercise for the first production structure in each macro opening.
use mothman::{
    economy::*,
    transport::game::LocalGame,
    world::{Unit, UnitData, World},
};
use serde::Serialize;
use std::error::Error;

#[derive(Debug, Serialize, Default)]
pub struct FirstBuilding {
    kind: u32,
    trigger_supply: u32,
    cost: (u32, u32),
    pub accepted: Option<u32>,
    ordered: Option<u32>,
    pub started: Option<u32>,
    pub completed: Option<u32>,
    tag: Option<u64>,
    placement: Option<(f32, f32)>,
    placements_checked: usize,
    pub builder: Option<u64>,
}

impl FirstBuilding {
    pub fn observe(
        &mut self,
        world: &World,
        building: &ProductionBuilding,
    ) -> Result<(), &'static str> {
        if self.accepted.is_none() {
            return Ok(());
        }
        let (x, y) = self.placement.ok_or("missing accepted placement")?;
        let builder = ProducerTag(self.builder.ok_or("missing accepted builder")?);
        let progress = building.progress(world, BuildingPlacement { builder, x, y });
        match progress {
            BuildingProgress::Complete { tag } | BuildingProgress::Started { tag } => {
                if self.tag.is_some_and(|prior| prior != tag) {
                    return Err("production foundation changed identity");
                }
                self.tag = Some(tag);
                self.started.get_or_insert(world.tick);
                if matches!(progress, BuildingProgress::Complete { .. }) {
                    self.completed.get_or_insert(world.tick);
                }
            }
            BuildingProgress::Ordered => {
                self.ordered.get_or_insert(world.tick);
            }
            BuildingProgress::Pending if self.started.is_some() => {
                return Err("production foundation disappeared");
            }
            BuildingProgress::Pending => {}
        }
        Ok(())
    }

    pub(super) fn settled(&self, allow_foundation: bool) -> bool {
        self.completed.is_some()
            || (allow_foundation && self.accepted.is_some() && self.started.is_some())
    }

    pub fn reserve<'a>(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        building: &ProductionBuilding,
        trigger_supply: u32,
        ledger: &'a mut ResourceLedger,
    ) -> Result<Option<BuildingReservation<'a>>, Box<dyn Error>> {
        let cost = building.price();
        if self.accepted.is_some()
            || building.observed_pending()
            || !building.prerequisites_ready()
            || world.minerals < cost.minerals
            || world.vespene < cost.gas
        {
            return Ok(None);
        }
        let hall = world
            .allies
            .values()
            .filter(|u| matches!(u.kind, 18 | 59 | 86) && u.progress >= 1. && !u.flying)
            .min_by_key(|u| u.tag)
            .ok_or("no starting hall")?;
        let points = if building.kind() == 86 {
            expansion_sites(hall, world, data)
        } else {
            home_sites(hall, world)
        };
        let &(x, y) = points
            .first()
            .ok_or("no starting production site candidates")?;
        let distance = |p: &ProducerTag| {
            let u = &world.allies[&p.0];
            (u.x - x).hypot(u.y - y)
        };
        let Some(builder) = building
            .producer_tags()
            .min_by(|a, b| distance(a).total_cmp(&distance(b)).then(a.0.cmp(&b.0)))
        else {
            return Ok(None);
        };
        let answers = game.placements(building.ability(), builder.0, &points)?;
        self.placements_checked += points.len();
        let ((x, y), _) = points
            .into_iter()
            .zip(answers)
            .find(|(_, ok)| *ok)
            .ok_or("no legal production site at a resource base")?;
        let reservation = building.reserve(ledger, BuildingPlacement { builder, x, y });
        if reservation.is_some() {
            self.builder = Some(builder.0);
            self.placement = Some((x, y));
            self.kind = building.kind();
            self.trigger_supply = trigger_supply;
            self.cost = (cost.minerals, cost.gas);
        }
        Ok(reservation)
    }
}

fn home_sites(hall: &Unit, world: &World) -> Vec<(f32, f32)> {
    let mut sites = Vec::new();
    for dx in -9..=9 {
        for dy in -9..=9 {
            let d = (dx as f32).hypot(dy as f32);
            let point = (hall.x + dx as f32, hall.y + dy as f32);
            if (5.0..=9.0).contains(&d)
                && world.neutral.values().all(|r| {
                    (r.mineral_contents == 0 && r.vespene_contents == 0)
                        || (point.0 - r.x).hypot(point.1 - r.y) > 5.
                })
            {
                sites.push((point, d));
            }
        }
    }
    sites.sort_by(|a, b| a.1.total_cmp(&b.1));
    sites.into_iter().map(|(p, _)| p).collect()
}

// Fogged neutral fields still identify resource locations. Choose a nearby
// line apart from the main, then minimize distances to its resources among
// half-tile candidate centers. The engine validates each actual footprint.
fn expansion_sites(hall: &Unit, world: &World, data: &UnitData) -> Vec<(f32, f32)> {
    let mut fields: Vec<_> = world
        .neutral
        .values()
        .filter_map(|u| {
            let kind = data.units.get(&u.kind)?;
            let distance = (hall.x - u.x).hypot(hall.y - u.y);
            ((kind.has_minerals || kind.has_vespene) && distance > 12.).then_some((
                u,
                kind.has_minerals,
                distance,
            ))
        })
        .collect();
    fields.sort_by(|a, b| a.2.total_cmp(&b.2).then(a.0.tag.cmp(&b.0.tag)));
    let Some(&(seed, _, _)) = fields.iter().find(|f| f.1) else {
        return vec![];
    };
    fields.retain(|(u, _, _)| (seed.x - u.x).hypot(seed.y - u.y) <= 15.);
    let mut sites = vec![];
    for dx in -10..=10 {
        for dy in -10..=10 {
            let x = seed.x.floor() + 0.5 + dx as f32;
            let y = seed.y.floor() + 0.5 + dy as f32;
            let mut total = 0.;
            let mut minerals = 0;
            let mut gas = 0;
            for &(u, mineral, _) in &fields {
                let d = (x - u.x).hypot(y - u.y);
                if d < 5. {
                    total = f32::INFINITY;
                    break;
                }
                if d <= 10. {
                    if mineral {
                        minerals += 1;
                    } else {
                        gas += 1;
                    }
                }
                total += d;
            }
            if minerals >= 6 && gas >= 1 && total.is_finite() {
                sites.push(((x, y), total));
            }
        }
    }
    sites.sort_by(|a, b| a.1.total_cmp(&b.1));
    sites.into_iter().map(|(point, _)| point).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::UnitType;

    #[test]
    fn natural_uses_a_distinct_resource_line_even_with_fogged_contents() {
        let hall = Unit {
            x: 32.5,
            y: 30.5,
            ..Unit::default()
        };
        let mut data = UnitData::default();
        data.units.insert(
            1,
            UnitType {
                has_minerals: true,
                ..UnitType::default()
            },
        );
        data.units.insert(
            2,
            UnitType {
                has_vespene: true,
                ..UnitType::default()
            },
        );
        let mut w = World::default();
        for base in [0, 1] {
            let x = hall.x + 28. * base as f32;
            for i in 0..8 {
                let tag = base * 10 + i + 1;
                w.neutral.insert(
                    tag,
                    Unit {
                        tag,
                        kind: 1,
                        x: x + i as f32 - 3.5,
                        y: hall.y + 7.,
                        ..Unit::default()
                    },
                );
            }
            for (index, dx) in [(9, -6.), (10, 6.)] {
                let tag = base * 10 + index;
                w.neutral.insert(
                    tag,
                    Unit {
                        tag,
                        kind: 2,
                        x: x + dx,
                        y: hall.y + 1.,
                        ..Unit::default()
                    },
                );
            }
            if base == 0 {
                assert!(expansion_sites(&hall, &w, &data).is_empty());
            }
        }
        let sites = expansion_sites(&hall, &w, &data);
        assert!(!sites.is_empty());
        assert!(
            sites
                .iter()
                .all(|&(x, y)| x.fract() == 0.5 && y.fract() == 0.5 && x > hall.x + 16.)
        );
    }

    #[test]
    fn home_production_uses_three_tile_footprint_centers() {
        let hall = Unit {
            x: 28.5,
            y: 33.5,
            ..Unit::default()
        };
        let mut w = World::default();
        w.neutral.insert(
            1,
            Unit {
                x: 34.5,
                y: 33.5,
                mineral_contents: 1800,
                ..Unit::default()
            },
        );
        let sites = home_sites(&hall, &w);
        assert!(!sites.is_empty());
        assert!(sites.iter().all(|&(x, y)| x.fract() == 0.5
            && y.fract() == 0.5
            && (x - 34.5).hypot(y - 33.5) > 5.));
    }
}
