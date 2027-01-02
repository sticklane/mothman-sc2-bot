//! Native exercise for the first production structure in each macro opening.
mod escape;

use crate::{
    actions::{Action, Target},
    economy::*,
    transport::game::LocalGame,
    world::{Unit, UnitData, World},
};
use serde::Serialize;
use std::{
    collections::{BTreeMap, HashSet},
    error::Error,
};

// The placement error does not identify the blocked tile. Avoid overlapping
// five-tile town hall footprints while the failure is recent.
const HALL_WIDTH: f32 = 5.;
const SEPARATE_BASE_DISTANCE: f32 = 12.0;

#[derive(Debug, Serialize, Default)]
pub struct ExpansionSearch {
    pub tick: u32,
    pub workers: usize,
    pub sites: usize,
    pub legal: usize,
    pub reachable: usize,
    pub alternate: Option<u64>,
    pub blocked_home: Option<(f32, f32)>,
    pub refused_pad: Option<(f32, f32)>,
}

#[derive(Debug, Serialize, Default)]
pub struct FirstBuilding {
    #[serde(skip)]
    pub search: Option<ExpansionSearch>,
    #[serde(skip)]
    lost: Vec<(f32, f32)>,
    #[serde(skip)]
    route: Option<ExpansionRoute>,
    #[serde(skip)]
    preferred_expansion: Option<(f32, f32)>,
    #[serde(skip)]
    expansion_fail_cooldown_until: u32,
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

#[derive(Debug)]
struct ExpansionRoute {
    ability: u32,
    placement: BuildingPlacement,
    origin: (f32, f32),
    halted_at: Option<u32>,
}

fn clear_site(point: (f32, f32), visibility: Option<u8>, world: &World, data: &UnitData) -> bool {
    visibility == Some(2)
        && !world.enemies.values().any(|u| {
            !u.hallucination
                && u.health > 0.
                && !world.dead_units.contains(&u.tag)
                && distance(point, u) <= SEPARATE_BASE_DISTANCE
                && data
                    .units
                    .get(&u.kind)
                    .is_some_and(|k| crate::perception::ground_range(u, k) > 0.)
        })
}

impl FirstBuilding {
    /// Hint the preferred 4th+ expansion site from `OpsPointer v2` (`next_expand_or_anchor_target`).
    /// Never affects 2nd/3rd opening expansions so all 24/24 opening pairs stay verbatim.
    pub fn set_preferred_expansion(&mut self, pt: Option<(f32, f32)>) {
        self.preferred_expansion = pt;
    }

    /// Track only a safe, accepted build route so later changes can trigger
    /// withdrawal without overriding a deliberately contested dispatch.
    pub fn record_expansion_route(
        &mut self,
        world: &World,
        data: &UnitData,
        building: &ProductionBuilding,
        action: &Action,
    ) {
        let Action::UnitCommand {
            ability,
            tags,
            target: Target::Point { x, y },
            queue: false,
        } = action
        else {
            return;
        };
        let [tag] = tags.as_slice() else { return };
        if !building.is_expansion() || *ability != building.ability() {
            return;
        }
        self.route = world.allies.get(tag).and_then(|worker| {
            safe_approach(worker, (*x, *y), &expansion_threats(world, data)).then_some(
                ExpansionRoute {
                    ability: *ability,
                    placement: BuildingPlacement {
                        builder: ProducerTag(*tag),
                        x: *x,
                        y: *y,
                    },
                    origin: (worker.x, worker.y),
                    halted_at: None,
                },
            )
        });
    }

    /// Move only while SC2 still shows our exact build order at the head of
    /// the queue and no foundation. The next observation owns reconciliation.
    pub fn expansion_retreat(
        &self,
        world: &World,
        data: &UnitData,
        building: &ProductionBuilding,
    ) -> Option<(u64, (f32, f32))> {
        let route = self.route.as_ref()?;
        let BuildingPlacement { builder, x, y } = route.placement;
        let worker = world.allies.get(&builder.0)?;
        let [order] = worker.orders.as_slice() else {
            return None;
        };
        if building.ability() != route.ability
            || order.ability != route.ability
            || order.point_xy() != Some((x, y))
            || building.progress(world, route.placement) != BuildingProgress::Ordered
            || (worker.x, worker.y) == route.origin
        {
            return None;
        }
        let threats = expansion_threats(world, data);
        (!safe_approach(worker, (x, y), &threats) && safe_approach(worker, route.origin, &threats))
            .then_some((builder.0, route.origin))
    }

    /// A placement query can succeed while the army that just destroyed
    /// the base is in fog. Check current vision at placement, even after a scout passed.
    pub fn observe_losses(&mut self, before: &World, world: &World) {
        // A cancelled foundation can disappear without a death event.
        for hall in before.allies.values() {
            if (world.dead_units.contains(&hall.tag)
                || (hall.progress < 1. && !world.allies.contains_key(&hall.tag)))
                && town_hall(hall, before)
                && !self.lost.contains(&(hall.x, hall.y))
            {
                self.lost.push((hall.x, hall.y));
            }
        }
    }

    fn awaiting_clearance(&self, p: (f32, f32), world: &World, data: &UnitData) -> bool {
        self.lost
            .iter()
            .any(|&(x, y)| (p.0 - x).hypot(p.1 - y) <= SEPARATE_BASE_DISTANCE)
            && (!clear_site(p, world.visibility(p.0, p.1), world, data)
                // Seeing only the near edge can hide attackers beyond the foundation.
                || [-2., 2.].into_iter().any(|dx| [-2., 2.].into_iter().any(|dy|
                    world.visibility(p.0 + dx, p.1 + dy) != Some(2))))
    }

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

    pub fn settled(&self, allow_foundation: bool) -> bool {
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
        let Some(place) = self.find_placement(game, world, data, building, false)? else {
            return Ok(None);
        };
        let cost = building.price();
        let BuildingPlacement { builder, x, y } = place;
        let reservation = building.reserve(ledger, place);
        if reservation.is_some() {
            self.builder = Some(builder.0);
            self.placement = Some((x, y));
            self.kind = building.kind();
            self.trigger_supply = trigger_supply;
            self.cost = (cost.minerals, cost.gas);
        }
        Ok(reservation)
    }

    /// Ask SC2 for a legal site before borrowing the ledger. A failed
    /// placement leaves the budget available for other purchases.
    pub fn find_placement(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        building: &ProductionBuilding,
        compare_routes: bool,
    ) -> Result<Option<BuildingPlacement>, Box<dyn Error>> {
        if !self.can_place(world, building) {
            return Ok(None);
        }
        // Post-5:00 expansion placement failure cooldown: when all remaining expansion pads
        // are covered by enemy creep/bases, back off 96L (~4.3s) instead of firing 4-8 SC2
        // placement/pathing RPCs every tick (fixes e02 10.26ms/step latency, zero <5:00 impact).
        if building.is_expansion()
            && compare_routes
            && world.tick >= 6720
            && world.tick < self.expansion_fail_cooldown_until
        {
            return Ok(None);
        }
        let Some(hall) = home_hall(world) else {
            return Ok(None);
        };
        // Keep the first Pool at home. Fragile Zerg tech (Spire, LurkerDen,
        // InfestationPit, HydraDen, UltraCavern) stays tucked safely in the main
        // base and only falls back to outer creep layout when the main is full
        // or exposed; sturdy flank tech (Evo, BaneNest, RoachWarren) checks the
        // staffed outer natural first when home is safe.
        if super::creep_layout::supports(building.kind()) {
            let home_exposed = exposed_home(world, data);
            let outer = completed_halls(world)
                .filter(|u| u.tag != hall.tag && u.assigned_harvesters > 0)
                .min_by_key(|u| u.tag);
            if super::creep_layout::try_outer_first(building.kind(), home_exposed) {
                if let Some(outer_hall) = outer
                    && let Some(site) =
                        self.find_from(game, world, data, building, outer_hall, compare_routes)?
                {
                    return Ok(Some(site));
                }
            } else if super::creep_layout::prefer_main(building.kind()) {
                if let Some(site) =
                    self.find_from(game, world, data, building, hall, compare_routes)?
                {
                    return Ok(Some(site));
                }
                if let Some(outer_hall) = outer
                    && let Some(site) =
                        self.find_from(game, world, data, building, outer_hall, compare_routes)?
                {
                    return Ok(Some(site));
                }
                return Ok(None);
            }
        }
        let found = self.find_from(game, world, data, building, hall, compare_routes)?;
        if found.is_none() && building.is_expansion() && compare_routes && world.tick >= 6720 {
            self.expansion_fail_cooldown_until = world.tick.saturating_add(96);
        }
        Ok(found)
    }

    fn find_from(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        building: &ProductionBuilding,
        hall: &Unit,
        compare_routes: bool,
    ) -> Result<Option<BuildingPlacement>, Box<dyn Error>> {
        let expansion = building.is_expansion();
        if expansion && compare_routes {
            let repeat = building.completed_count() >= 2 || home_under_fire(world, data, false);
            if let Some(threats) = self.expansion_route_threats(world, data, repeat) {
                let groups = if repeat {
                    grouped_expansion_sites(hall, world, data, Some(&threats))
                } else {
                    expansion_sites(hall, world, data)
                };
                return self.find_screened_expansion(game, world, data, building, groups, &threats);
            }
        }
        let route_expansion = expansion && compare_routes;
        if route_expansion {
            self.search = Some(ExpansionSearch {
                tick: world.tick,
                ..Default::default()
            });
        }
        let mut site_groups = if expansion {
            let mut groups = expansion_sites(hall, world, data);
            if compare_routes {
                for group in &mut groups {
                    group.retain(|p| !self.awaiting_clearance(*p, world, data));
                }
            }
            if !compare_routes {
                // Scripted opening drills test the first mineral line.
                groups.truncate(1);
            }
            groups
        } else {
            let mut sites = home_sites(hall, world, data);
            if let Some(wall) = &world.wall {
                wall.prefer(world, building.kind(), &mut sites);
            }
            vec![sites]
        };
        if !expansion {
            let addon_space = AddonSpace::for_building(building);
            filter_addon_pad_sites(world, addon_space, &mut site_groups[0]);
            world
                .placement_failures
                .exclude(building.ability(), &mut site_groups[0]);
            // Exclude candidate sites overlapping an in-flight worker's pending build target so
            // concurrent construction never collides with a walking builder before foundation spawn.
            let pending_targets: Vec<(f32, f32)> = world
                .allies
                .values()
                .filter(|u| {
                    matches!(u.kind, 45 | 84 | 104)
                        && u.health > 0.0
                        && !world.dead_units.contains(&u.tag)
                })
                .flat_map(|u| u.orders.iter())
                .filter(|o| {
                    o.point_xy().is_some()
                        && data
                            .units
                            .values()
                            .any(|ty| ty.structure && ty.ability == o.ability)
                })
                .filter_map(|o| o.point_xy())
                .collect();
            if !pending_targets.is_empty() {
                let checks_addon_pad =
                    building.needs_addon_space() || building.prefers_addon_space();
                site_groups[0].retain(|&(sx, sy)| {
                    let (ax, ay) = addon_pad((sx, sy));
                    !pending_targets.iter().any(|&(px, py)| {
                        (sx - px).hypot(sy - py) < 3.5
                            || (checks_addon_pad && (ax - px).hypot(ay - py) < 3.0)
                    })
                });
            }
        }
        let points: Vec<_> = site_groups.iter().flatten().copied().collect();
        if let Some(search) = &mut self.search {
            search.sites = points.len();
        }
        let Some(&first) = points.first() else {
            return Ok(None);
        };
        let candidates = building
            .producer_tags()
            .filter(|p| !route_expansion || can_leave_line(world, &world.allies[&p.0]));
        let builder = nearby_builder(
            world,
            first,
            candidates.inspect(|_| {
                if let Some(search) = &mut self.search {
                    search.workers += 1;
                }
            }),
        );
        let Some(mut builder) = builder else {
            return Ok(None);
        };
        let mut answers = check_placements(
            game,
            building.ability(),
            builder,
            &points,
            AddonSpace::for_building(building),
            &mut self.placements_checked,
        )?;
        if let Some(search) = &mut self.search
            && search.tick == world.tick
            && expansion
            && let Some(group) = site_groups.first()
            && !answers[..group.len()].iter().any(|&ok| ok)
        {
            search.refused_pad = group.first().copied();
        }
        if expansion {
            world.placement_failures.filter_placements(
                building.ability(),
                &points,
                &mut answers,
                HALL_WIDTH,
            );
        }
        // A legal site can become occupied while the builder walks. Compare
        // actual routes to all legal home sites, but preserve resource-line
        // centering for town halls and the opening drill's scripted expansion.
        let site = if expansion && !compare_routes {
            points
                .into_iter()
                .zip(answers)
                .find_map(|(p, ok)| ok.then_some(p))
        } else {
            let legal = if expansion {
                top_legal_per_group(&site_groups, &answers)
            } else {
                points
                    .into_iter()
                    .zip(answers)
                    .filter_map(|(p, ok)| ok.then_some(p))
                    .collect()
            };
            if legal.is_empty() {
                if let Some(search) = &mut self.search {
                    search.legal = 0;
                    search.reachable = 0;
                }
                return Ok(None);
            }
            let mut paths = game.path_distances(builder.0, &legal)?;
            if let Some(search) = &mut self.search {
                search.legal = legal.len();
                // A trapped worker does not prove the base is sealed.
                // Check a second eligible miner before asking for an exit.
                if !legal.is_empty() && shortest_reachable(&legal, &paths).is_none() {
                    let others = building
                        .producer_tags()
                        .filter(|p| p.0 != builder.0 && can_leave_line(world, &world.allies[&p.0]));
                    if let Some(other) = nearby_builder(world, first, others) {
                        search.alternate = Some(other.0);
                        paths = game.path_distances(other.0, &legal)?;
                        builder = other;
                    }
                    if shortest_reachable(&legal, &paths).is_none() {
                        search.blocked_home = Some((hall.x, hall.y));
                    }
                }
                search.reachable = paths.iter().filter(|&&p| p.is_finite() && p > 0.).count();
            }
            if expansion {
                let hinted = if building.completed_count() >= 3
                    && let Some((px, py)) = self.preferred_expansion
                {
                    legal
                        .iter()
                        .zip(&paths)
                        .filter(|&(&(lx, ly), &d)| {
                            d.is_finite() && d > 0. && (lx - px).hypot(ly - py) <= 16.0
                        })
                        .min_by(|&(&(ax, ay), _), &(&(bx, by), _)| {
                            (ax - px)
                                .hypot(ay - py)
                                .total_cmp(&(bx - px).hypot(by - py))
                        })
                        .map(|(&p, _)| p)
                } else {
                    None
                };
                hinted.or_else(|| shortest_reachable(&legal, &paths))
            } else if super::creep_layout::supports(building.kind())
                && home_hall(world).is_some_and(|main| main.tag != hall.tag)
            {
                super::creep_layout::rank(world, building.kind(), hall, &legal, &paths)
            } else {
                let fresh = legal.partition_point(|&site| {
                    !world
                        .placement_failures
                        .approach_deferred(building.ability(), site)
                });
                let preferred = legal[..fresh].iter().zip(&paths).find(|(site, length)| {
                    **length > 0.
                        && length.is_finite()
                        && world
                            .wall
                            .as_ref()
                            .is_some_and(|w| w.production.contains(site))
                });
                preferred
                    .map(|(&p, _)| p)
                    .or_else(|| home_route(hall, &legal[..fresh], &paths[..fresh]))
                    .or_else(|| home_route(hall, &legal[fresh..], &paths[fresh..]))
            }
        };
        let Some((x, y)) = site else {
            return Ok(None);
        };
        Ok(Some(BuildingPlacement { builder, x, y }))
    }

    fn expansion_route_threats(
        &self,
        world: &World,
        data: &UnitData,
        repeat: bool,
    ) -> Option<Vec<GroundThreat>> {
        if !repeat && self.lost.is_empty() {
            return None;
        }
        let threats = expansion_threats(world, data);
        (repeat || !threats.is_empty()).then_some(threats)
    }

    fn find_screened_expansion(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        building: &ProductionBuilding,
        groups: Vec<Vec<(f32, f32)>>,
        threats: &[GroundThreat],
    ) -> Result<Option<BuildingPlacement>, Box<dyn Error>> {
        let builders: Vec<_> = building
            .producer_tags()
            .filter(|p| can_leave_line(world, &world.allies[&p.0]))
            .collect();
        let mut batches = BTreeMap::<u64, Vec<_>>::new();
        for mut group in groups {
            group.retain(|p| !self.awaiting_clearance(*p, world, data));
            if let Some((builder, sites)) = repeat_group(world, group, &builders, threats) {
                batches.entry(builder.0).or_default().push(sites);
            }
        }
        let mut best = None;
        for (tag, groups) in batches {
            let builder = ProducerTag(tag);
            let points: Vec<_> = groups.iter().flatten().copied().collect();
            let mut answers = check_placements(
                game,
                building.ability(),
                builder,
                &points,
                AddonSpace::None,
                &mut self.placements_checked,
            )?;
            world.placement_failures.filter_placements(
                building.ability(),
                &points,
                &mut answers,
                HALL_WIDTH,
            );
            let mut legal = Vec::new();
            let mut answers = answers.into_iter();
            let legal_per_group = groups
                .into_iter()
                .map(|group| {
                    let start = legal.len();
                    legal.extend(group.into_iter().filter(|_| answers.next() == Some(true)));
                    start..legal.len()
                })
                .collect::<Vec<_>>();
            if legal.is_empty() {
                continue;
            }
            let paths = game.path_distances(tag, &legal)?;
            if let Some((x, y, path)) = first_reachable_per_line(&legal, &paths, legal_per_group)
                && best.is_none_or(|(_, distance)| path < distance)
            {
                best = Some((BuildingPlacement { builder, x, y }, path));
            }
        }
        Ok(best.map(|(placement, _)| placement))
    }

    /// Find a home production site beyond the reach of visible ground weapons.
    /// Path queries confirm reachability. The straight approach screens for
    /// exposure because SC2 returns route lengths without waypoints.
    pub fn find_sheltered(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        building: &ProductionBuilding,
    ) -> Result<Option<BuildingPlacement>, Box<dyn Error>> {
        if building.is_expansion() || !self.can_place(world, building) {
            return Ok(None);
        }
        // A full starting base does not preclude a safe site on another
        // completed line. Keep the usual order and recheck every route.
        for hall in production_halls(world) {
            let request = SiteRequest {
                sites: home_sites(hall, world, data),
                footprint: Footprint::Production,
                builders: building.producer_tags().collect(),
                ability: building.ability(),
            };
            let placement = match request.choose_with_addon_space(
                game,
                world,
                data,
                AddonSpace::for_building(building),
                &mut self.placements_checked,
            )? {
                SiteChoice::Unthreatened => {
                    self.find_from(game, world, data, building, hall, false)?
                }
                SiteChoice::Exposed(site) => site,
            };
            if placement.is_some() {
                return Ok(placement);
            }
        }
        Ok(None)
    }

    /// Place an in-base Zerg macro Hatchery on open home ground clear of mineral lines,
    /// unoccupied 5x5 expansion pads, and recent placement failures (#701).
    pub fn find_macro_hatchery(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        building: &ProductionBuilding,
    ) -> Result<Option<BuildingPlacement>, Box<dyn Error>> {
        if !self.can_place(world, building) {
            return Ok(None);
        }
        let builders: Vec<_> = building
            .producer_tags()
            .filter(|p| can_leave_line(world, &world.allies[&p.0]))
            .collect();
        if builders.is_empty() {
            return Ok(None);
        }
        let pending_targets: Vec<(f32, f32)> = world
            .allies
            .values()
            .filter(|u| u.kind == 104 && u.health > 0.0 && !world.dead_units.contains(&u.tag))
            .flat_map(|u| u.orders.iter())
            .filter(|o| o.ability == building.ability())
            .filter_map(|o| o.point_xy())
            .collect();
        for hall in production_halls(world) {
            let exp_pads: Vec<(f32, f32)> = expansion_sites(hall, world, data)
                .into_iter()
                .filter_map(|group| group.first().copied())
                .collect();
            let mut sites = home_sites(hall, world, data);
            world
                .placement_failures
                .exclude(building.ability(), &mut sites);
            sites.retain(|&(sx, sy)| {
                exp_pads
                    .iter()
                    .all(|&(ex, ey)| (sx - ex).abs() >= HALL_WIDTH || (sy - ey).abs() >= HALL_WIDTH)
                    && pending_targets
                        .iter()
                        .all(|&(px, py)| (sx - px).hypot(sy - py) >= HALL_WIDTH)
            });
            let Some(&first) = sites.first() else {
                continue;
            };
            let Some(builder) = nearby_builder(world, first, builders.iter().copied()) else {
                continue;
            };
            let answers = check_placements(
                game,
                building.ability(),
                builder,
                &sites,
                AddonSpace::None,
                &mut self.placements_checked,
            )?;
            if let Some(place) = ranked_placement(game, &world.allies[&builder.0], &sites, answers)?
            {
                return Ok(Some(place));
            }
        }
        Ok(None)
    }

    fn can_place(&self, world: &World, building: &ProductionBuilding) -> bool {
        let cost = building.price();
        self.accepted.is_none()
            && building.needs_site()
            && building.prerequisites_ready()
            && world.minerals >= cost.minerals
            && world.vespene >= cost.gas
    }
}

pub(super) struct SiteRequest {
    pub sites: Vec<(f32, f32)>,
    pub footprint: Footprint,
    pub builders: Vec<ProducerTag>,
    pub ability: u32,
}

pub(super) enum SiteChoice {
    Unthreatened,
    Exposed(Option<BuildingPlacement>),
}

impl SiteRequest {
    pub fn choose(
        self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        checked: &mut usize,
    ) -> Result<SiteChoice, Box<dyn Error>> {
        self.choose_with_addon_space(game, world, data, AddonSpace::None, checked)
    }

    fn choose_with_addon_space(
        self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        addon_space: AddonSpace,
        checked: &mut usize,
    ) -> Result<SiteChoice, Box<dyn Error>> {
        let mut sites = self.sites;
        filter_addon_pad_sites(world, addon_space, &mut sites);
        world.placement_failures.exclude(self.ability, &mut sites);
        let Some(&first) = sites.first() else {
            return Ok(SiteChoice::Exposed(None));
        };
        let threats = ground_threats(world, data);
        let foundation_radius = self.footprint.radius();
        let affected = threats.iter().any(|threat| {
            sites.iter().any(|&site| {
                threat.covers(site, site, foundation_radius)
                    || self.builders.iter().any(|p| {
                        let worker = &world.allies[&p.0];
                        threat.covers((worker.x, worker.y), site, worker.radius)
                    })
            })
        });
        if !affected {
            return Ok(SiteChoice::Unthreatened);
        }
        let sites = rank_sheltered_sites(&sites, &threats, self.footprint);
        let mut builders: Vec<_> = self
            .builders
            .into_iter()
            .filter(|p| can_leave_line(world, &world.allies[&p.0]))
            .collect();
        builders.sort_by(|a, b| {
            distance(first, &world.allies[&a.0])
                .total_cmp(&distance(first, &world.allies[&b.0]))
                .then(a.0.cmp(&b.0))
        });
        // Pick a worker who can approach the highest ranked safe site.
        // SC2 placement checks are specific to the worker, so query one batch
        // for that worker and try their remaining centers in shelter order.
        let Some(builder) = sites.iter().find_map(|&site| {
            builders
                .iter()
                .copied()
                .find(|p| safe_approach(&world.allies[&p.0], site, &threats))
        }) else {
            return Ok(SiteChoice::Exposed(None));
        };
        let worker = &world.allies[&builder.0];
        let candidates: Vec<_> = sites
            .into_iter()
            .filter(|&site| safe_approach(worker, site, &threats))
            .collect();
        let answers = check_placements(
            game,
            self.ability,
            builder,
            &candidates,
            addon_space,
            checked,
        )?;
        Ok(SiteChoice::Exposed(ranked_placement(
            game,
            worker,
            &candidates,
            answers,
        )?))
    }
}

/// Preserve the plan's ranking among sites this specific worker can reach.
/// A successful placement query alone only establishes footprint legality.
pub fn ranked_placement(
    game: &mut LocalGame,
    worker: &Unit,
    sites: &[(f32, f32)],
    answers: Vec<bool>,
) -> Result<Option<BuildingPlacement>, Box<dyn Error>> {
    let legal: Vec<_> = sites
        .iter()
        .copied()
        .zip(answers)
        .filter_map(|(site, ok)| ok.then_some(site))
        .collect();
    let paths = game.path_distances(worker.tag, &legal)?;
    Ok(
        first_reachable(worker, &legal, &paths).map(|(x, y)| BuildingPlacement {
            builder: ProducerTag(worker.tag),
            x,
            y,
        }),
    )
}

// SC2 also returns zero when the worker is already at the goal.
fn first_reachable(worker: &Unit, sites: &[(f32, f32)], paths: &[f32]) -> Option<(f32, f32)> {
    sites.iter().copied().zip(paths).find_map(|(site, &path)| {
        (path.is_finite() && (path > 0. || (path == 0. && site == (worker.x, worker.y))))
            .then_some(site)
    })
}

const BUILD_SUPPLY_DEPOT: u32 = 319;

/// Existing Barracks can be surrounded by other structures. Query all open
/// pads together so a blocked first Barracks cannot starve another producer.
pub fn available_lab(
    game: &mut LocalGame,
    world: &World,
    mut lab: CombatProduction,
) -> Result<Option<CombatProduction>, Box<dyn Error>> {
    let Some(worker) = world
        .allies
        .values()
        .filter(|u| u.kind == 45 && u.health > 0. && !world.dead_units.contains(&u.tag))
        .map(|u| u.tag)
        .min()
    else {
        return Ok(None);
    };
    let pads: Vec<_> = lab
        .open_slots()
        .map(|slot| {
            let building = &world.allies[&slot.producer.0];
            addon_pad((building.x, building.y))
        })
        .collect();
    let legal = game.placements(BUILD_SUPPLY_DEPOT, worker, &pads)?;
    let allowed: Vec<_> = lab
        .open_slots()
        .zip(&pads)
        .zip(legal)
        .filter_map(|((slot, &pad), ok)| {
            (ok && !footprint_on_creep(world, pad, 1.0)
                && world.within_playable_build_bounds(pad, 1.0))
            .then_some(slot)
        })
        .collect();
    lab.retain_producers(|slot| allowed.contains(slot));
    Ok((!allowed.is_empty()).then_some(lab))
}

pub(crate) fn addon_pad((x, y): (f32, f32)) -> (f32, f32) {
    (x + 2.5, y - 0.5)
}

// SC2 allows a depot or structure on an empty Tech Lab / Reactor pad. Preserve
// the southeast pad for Terran Barracks, Factories, and Starports without an
// attached add-on from the worker's build order through construction so a Depot
// or Factory never blocks Barracks #1's Tech Lab (#619/#620).
pub(super) fn factory_pads(world: &World) -> impl Iterator<Item = (f32, f32)> + '_ {
    world
        .allies
        .values()
        .filter(|u| {
            u.health > 0. && !u.flying && !u.hallucination && !world.dead_units.contains(&u.tag)
        })
        .flat_map(|u| {
            let producer =
                (matches!(u.kind, 21 | 27 | 28) && u.add_on_tag == 0).then_some((u.x, u.y));
            let planned = u
                .orders
                .iter()
                .filter(|o| u.kind == 45 && matches!(o.ability, 321 | 328 | 329))
                .filter_map(|o| o.point_xy());
            producer.into_iter().chain(planned).map(addon_pad)
        })
}

pub(crate) fn clear_of_pads((x, y): (f32, f32), half_width: f32, pads: &[(f32, f32)]) -> bool {
    let edge = half_width + 1.;
    pads.iter()
        .all(|&(px, py)| (x - px).abs() >= edge || (y - py).abs() >= edge)
}

#[derive(Clone, Copy, Eq, PartialEq)]
enum AddonSpace {
    None,
    Prefer,
    Required,
}

impl AddonSpace {
    fn for_building(building: &ProductionBuilding) -> Self {
        if building.needs_addon_space() {
            Self::Required
        } else if building.prefers_addon_space() {
            Self::Prefer
        } else {
            Self::None
        }
    }
}

fn check_placements(
    game: &mut LocalGame,
    ability: u32,
    builder: ProducerTag,
    points: &[(f32, f32)],
    addon_space: AddonSpace,
    checked: &mut usize,
) -> Result<Vec<bool>, Box<dyn Error>> {
    let mut legal = game.placements(ability, builder.0, points)?;
    *checked += points.len();
    if addon_space != AddonSpace::None {
        // A depot has the same 2x2 footprint as the add-on. Query its
        // placement at the producer's fixed southeast pad without building it.
        // Factories/Starports require add-on space strictly; Barracks prefer it
        // whenever any legal site has room and fall back only on cramped bases.
        let pads: Vec<_> = points
            .iter()
            .zip(&legal)
            .filter_map(|(&(x, y), &ok)| ok.then_some(addon_pad((x, y))))
            .collect();
        if !pads.is_empty() {
            let pad_legal = game.placements(BUILD_SUPPLY_DEPOT, builder.0, &pads)?;
            *checked += pads.len();
            if addon_space == AddonSpace::Required || pad_legal.iter().any(|&ok| ok) {
                for (site_legal, pad_ok) in legal.iter_mut().filter(|ok| **ok).zip(pad_legal) {
                    *site_legal = pad_ok;
                }
            }
        }
    }
    Ok(legal)
}

struct GroundThreat {
    x: f32,
    y: f32,
    reach: f32,
}

impl GroundThreat {
    fn covers(&self, start: (f32, f32), end: (f32, f32), radius: f32) -> bool {
        let (dx, dy) = (end.0 - start.0, end.1 - start.1);
        let length_sq = dx * dx + dy * dy;
        let fraction = if length_sq > 0. {
            (((self.x - start.0) * dx + (self.y - start.1) * dy) / length_sq).clamp(0., 1.)
        } else {
            0.
        };
        let (x, y) = (start.0 + dx * fraction, start.1 + dy * fraction);
        (x - self.x).hypot(y - self.y) <= self.reach + radius
    }
}

fn safe_approach(worker: &Unit, site: (f32, f32), threats: &[GroundThreat]) -> bool {
    threats
        .iter()
        .all(|t| !t.covers((worker.x, worker.y), site, worker.radius))
}

fn rank_sheltered_sites(
    points: &[(f32, f32)],
    threats: &[GroundThreat],
    footprint: Footprint,
) -> Vec<(f32, f32)> {
    let mut ranked: Vec<_> = points
        .iter()
        .copied()
        .filter_map(|(x, y)| {
            let clearance = threats
                .iter()
                .map(|t| (x - t.x).hypot(y - t.y) - (t.reach + footprint.radius()))
                .fold(f32::INFINITY, f32::min);
            (clearance > 0.).then_some(((x, y), clearance))
        })
        .collect();
    // Keep supply close to the hall once it is safe. A Pylon at the far
    // edge of the grid may leave no room for a powered production site.
    if matches!(footprint, Footprint::Production) {
        ranked.sort_by(|a, b| b.1.total_cmp(&a.1));
    }
    ranked.into_iter().map(|(point, _)| point).collect()
}

/// An unfinished emplacement can open fire before our foundation completes.
/// Use the full home search radius here. SiteRequest checks individual footprints
/// and builder routes only when we can afford the purchase.
pub fn exposed_home(world: &World, data: &UnitData) -> bool {
    home_under_fire(world, data, true)
}

// Mobile attackers affect the worker route and the new footprint. Only
// emplacements can force a change to the opening expansion destination.
fn home_under_fire(world: &World, data: &UnitData, mobile: bool) -> bool {
    let home = std::cell::OnceCell::new();
    world.enemies.values().any(|gun| {
        let Some(k) = data.units.get(&gun.kind) else {
            return false;
        };
        let reach = crate::perception::ground_range(gun, k);
        let active = if k.structure {
            !gun.flying
        } else {
            mobile && gun.progress >= 1. && !crate::perception::worker(gun)
        };
        active
            && reach > 0.
            && !gun.hallucination
            && !world.dead_units.contains(&gun.tag)
            && crate::perception::enemy_visible(world, gun)
            && home.get_or_init(|| home_hall(world)).is_some_and(|hall| {
                (hall.x - gun.x).hypot(hall.y - gun.y)
                    <= HOME_RADIUS as f32 + Footprint::Production.radius() + gun.radius + reach
            })
    })
}

fn ground_threats(world: &World, data: &UnitData) -> Vec<GroundThreat> {
    world
        .enemies
        .values()
        .filter(|u| !u.hallucination && !world.dead_units.contains(&u.tag))
        .filter_map(|u| {
            let kind = data.units.get(&u.kind)?;
            (kind.ground_range.is_finite() && kind.ground_range > 0.).then_some(GroundThreat {
                x: u.x,
                y: u.y,
                reach: kind.ground_range + u.radius,
            })
        })
        .collect()
}

fn expansion_threats(world: &World, data: &UnitData) -> Vec<GroundThreat> {
    let mut threats = ground_threats(world, data);
    threats.retain(|t| !matches!(world.visibility(t.x, t.y), Some(0 | 1)));
    for effect in &world.effects {
        if let Some(radius) = effect.ground_hazard_radius() {
            threats.extend(effect.positions.iter().map(|&(x, y)| GroundThreat {
                x,
                y,
                reach: radius as f32,
            }));
        }
    }
    threats
}

fn repeat_group(
    world: &World,
    sites: Vec<(f32, f32)>,
    builders: &[ProducerTag],
    threats: &[GroundThreat],
) -> Option<(ProducerTag, Vec<(f32, f32)>)> {
    // A town hall covers 5 by 5 tiles. The corner is the farthest point.
    let radius = 2.5_f32.hypot(2.5);
    let sites: Vec<_> = sites
        .into_iter()
        .filter(|&site| !threats.iter().any(|t| t.covers(site, site, radius)))
        .collect();
    let builder = sites.iter().find_map(|&site| {
        nearby_builder(
            world,
            site,
            builders
                .iter()
                .copied()
                .filter(|p| safe_approach(&world.allies[&p.0], site, threats)),
        )
    })?;
    let worker = &world.allies[&builder.0];
    let reachable = sites
        .into_iter()
        .filter(|&site| safe_approach(worker, site, threats));
    Some((builder, reachable.collect()))
}

fn first_reachable_per_line(
    points: &[(f32, f32)],
    paths: &[f32],
    groups: impl IntoIterator<Item = std::ops::Range<usize>>,
) -> Option<(f32, f32, f32)> {
    groups
        .into_iter()
        .filter_map(|group| {
            let ((x, y), path) = group
                .map(|i| (points[i], paths[i]))
                .find(|(_, path)| path.is_finite() && *path > 0.)?;
            Some((x, y, path))
        })
        .min_by(|a, b| a.2.total_cmp(&b.2))
}

// Long trips should not take a gas worker, discard cargo, or replace a queue.
// Leave active gas trips intact when a local alternative can build.
// Preserve the nearest eligible fallback instead of pulling a remote miner.
pub(super) fn nearby_builder(
    world: &World,
    point: (f32, f32),
    builders: impl Iterator<Item = ProducerTag>,
) -> Option<ProducerTag> {
    let rank = |tag: ProducerTag| {
        let u = &world.allies[&tag.0];
        let d = distance(point, u);
        let gas = u.buffs.iter().any(|b| matches!(b, 273..=275))
            || u.orders.iter().any(|o| {
                o.target_tag()
                    .and_then(|tag| world.allies.get(&tag))
                    .is_some_and(|target| target.vespene_contents > 0)
            });
        let preferred = f64::from(d) <= crate::perception::LOCAL_WORKER_RADIUS && !gas;
        (tag, preferred, d)
    };
    builders
        .map(rank)
        .min_by(|(a, local_a, da), (b, local_b, db)| {
            local_b
                .cmp(local_a)
                .then_with(|| da.total_cmp(db))
                .then(a.0.cmp(&b.0))
        })
        .map(|entry| entry.0)
}

fn can_leave_line(world: &World, worker: &Unit) -> bool {
    if worker.buffs.iter().any(|b| matches!(b, 271..=275)) {
        return false;
    }
    match worker.orders.as_slice() {
        [] => true,
        [order] => order
            .target_tag()
            .and_then(|tag| world.neutral.get(&tag))
            .is_some_and(|u| u.mineral_contents > 0),
        _ => false,
    }
}

/// Placement queries preserve point order. Keep the first legal center
/// from each resource line so path length cannot favor an off-center pad.
fn top_legal_per_group(groups: &[Vec<(f32, f32)>], placements: &[bool]) -> Vec<(f32, f32)> {
    let mut remaining = placements;
    groups
        .iter()
        .filter_map(|group| {
            let (answers, rest) = remaining.split_at(group.len());
            remaining = rest;
            group
                .iter()
                .copied()
                .zip(answers)
                .find_map(|(site, &legal)| legal.then_some(site))
        })
        .collect()
}

fn shortest_reachable(points: &[(f32, f32)], paths: &[f32]) -> Option<(f32, f32)> {
    points
        .iter()
        .copied()
        .zip(paths.iter().copied())
        .filter(|&(_, path)| path.is_finite() && path > 0.)
        .min_by(|a, b| a.1.total_cmp(&b.1))
        .map(|(site, _)| site)
}

// Search the same home area for power, supply and production. Keep
// resource lanes, add-on pads and one tile around the town hall clear.
const HOME_RADIUS: i32 = 14;
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Footprint {
    Supply,
    Production,
}

impl Footprint {
    fn half_width(self) -> f32 {
        match self {
            Self::Supply => 1.,
            Self::Production => 1.5,
        }
    }
    fn radius(self) -> f32 {
        let r = self.half_width();
        r.hypot(r)
    }
}

// A training order can reach 100% and stay in the producer if the exit
// fills. Look for a two-tile square along each face of a three-tile
// producer. A square can wrap a corner if it shares at least one edge
// tile. Ignore mobile units so a passing army cannot close a lane.
// Count raised non-wall Supply Depots as solid blockers while still allowing
// lowered Depots (47) and ramp wall Depots (`world.wall.supply`) to open.
fn exit_blocking_buildings<'a>(world: &'a World, data: &UnitData) -> Vec<&'a Unit> {
    world
        .allies
        .values()
        .filter(|u| {
            u.health > 0.
                && !u.flying
                && !u.hallucination
                && u.kind != 47
                && !(u.kind == 19
                    && world
                        .wall
                        .as_ref()
                        .is_some_and(|w| w.supply.contains(&(u.x, u.y))))
                && !world.dead_units.contains(&u.tag)
                && data.units.get(&u.kind).is_some_and(|k| k.structure)
        })
        .collect()
}

#[cfg(test)]
fn production_exits(world: &World, data: &UnitData) -> Vec<Vec<(f32, f32)>> {
    let buildings = exit_blocking_buildings(world, data);
    production_exits_from(&buildings)
}

fn production_exits_from(buildings: &[&Unit]) -> Vec<Vec<(f32, f32)>> {
    let mut exits = Vec::new();
    for &producer in buildings {
        // Reserve wide exits for Tanks and Immortals. Smaller units
        // trained by Barracks and Gateways can use narrower spaces.
        if !matches!(producer.kind, 27 | 71) {
            continue;
        }
        let mut clear = Vec::new();
        for (dx, dy) in [(1., 0.), (-1., 0.), (0., 1.), (0., -1.)] {
            for slide in [-1.5, -0.5, 0.5, 1.5] {
                let pad = (
                    producer.x + 2.5 * dx + slide * dy,
                    producer.y + 2.5 * dy + slide * dx,
                );
                if buildings.iter().all(|u| {
                    // Grounded home buildings have a collision radius just
                    // above the tile-aligned half-width of their footprint.
                    let half = (u.radius * 2.).floor() / 2.;
                    clear_of_pads((u.x, u.y), half, &[pad])
                }) {
                    clear.push(pad);
                }
            }
        }
        if !clear.is_empty() {
            exits.push(clear);
        }
    }
    exits
}

const POCKET_WIN: i32 = 7;
const POCKET_SIDE: usize = (2 * POCKET_WIN + 1) as usize;

struct ProducerPocket {
    px: f32,
    py: f32,
    ox: i32,
    oy: i32,
    base_blocked: [[bool; POCKET_SIDE]; POCKET_SIDE],
    any_before: bool,
    south_before: bool,
}

/// Precomputed local 15x15 2x2-wide corridor check around each `Factory (27)` or
/// `RoboticsFacility (71)` so `home_grid` rejects any candidate structure that cuts off
/// either ALL 2x2-passable producer exits or the producer's south default-spawn corridor
/// from the local rim (preventing courtyard pockets like `end#04`).
struct ProducerPocketCheck {
    producers: Vec<ProducerPocket>,
}

impl ProducerPocketCheck {
    fn new(buildings: &[&Unit]) -> Self {
        let mut producers = Vec::new();
        for &producer in buildings {
            if !matches!(producer.kind, 27 | 71) {
                continue;
            }
            let ox = producer.x.floor() as i32 - POCKET_WIN;
            let oy = producer.y.floor() as i32 - POCKET_WIN;
            let mut base_blocked = [[false; POCKET_SIDE]; POCKET_SIDE];
            for (gy, row) in base_blocked.iter_mut().enumerate() {
                let ty = (oy + gy as i32) as f32 + 0.5;
                for (gx, cell) in row.iter_mut().enumerate() {
                    let tx = (ox + gx as i32) as f32 + 0.5;
                    *cell = buildings.iter().any(|u| {
                        let half = (u.radius * 2.).floor() / 2.;
                        (tx - u.x).abs() < half && (ty - u.y).abs() < half
                    });
                }
            }
            let (any_before, south_before) =
                Self::reach_flags(&base_blocked, producer.x, producer.y, ox, oy);
            if any_before || south_before {
                producers.push(ProducerPocket {
                    px: producer.x,
                    py: producer.y,
                    ox,
                    oy,
                    base_blocked,
                    any_before,
                    south_before,
                });
            }
        }
        Self { producers }
    }

    fn reach_flags(
        blocked: &[[bool; POCKET_SIDE]; POCKET_SIDE],
        px: f32,
        py: f32,
        ox: i32,
        oy: i32,
    ) -> (bool, bool) {
        let open2 = |gx: usize, gy: usize| -> bool {
            gx + 1 < POCKET_SIDE
                && gy + 1 < POCKET_SIDE
                && !blocked[gy][gx]
                && !blocked[gy][gx + 1]
                && !blocked[gy + 1][gx]
                && !blocked[gy + 1][gx + 1]
        };
        let mut vis = [[false; POCKET_SIDE]; POCKET_SIDE];
        let mut queue = [(0u8, 0u8); POCKET_SIDE * POCKET_SIDE];
        let mut head = 0usize;
        let mut tail = 0usize;
        let last = POCKET_SIDE - 2;
        for (gy, row) in vis.iter_mut().enumerate().take(last + 1) {
            for (gx, cell) in row.iter_mut().enumerate().take(last + 1) {
                if (gx == 0 || gy == 0 || gx == last || gy == last) && open2(gx, gy) {
                    *cell = true;
                    queue[tail] = (gx as u8, gy as u8);
                    tail += 1;
                }
            }
        }
        while head < tail {
            let (x, y) = queue[head];
            head += 1;
            for (dx, dy) in [(-1i32, 0), (1, 0), (0, -1), (0, 1)] {
                let nx = x as i32 + dx;
                let ny = y as i32 + dy;
                if nx >= 0 && ny >= 0 {
                    let (nx, ny) = (nx as usize, ny as usize);
                    if nx <= last && ny <= last && !vis[ny][nx] && open2(nx, ny) {
                        vis[ny][nx] = true;
                        queue[tail] = (nx as u8, ny as u8);
                        tail += 1;
                    }
                }
            }
        }
        let mut any_reach = false;
        let mut south_reach = false;
        for (dx, dy) in [(1., 0.), (-1., 0.), (0., 1.), (0., -1.)] {
            for slide in [-1.5, -0.5, 0.5, 1.5] {
                let ex = px + 2.5 * dx + slide * dy;
                let ey = py + 2.5 * dy + slide * dx;
                let gx = (ex - 1.0).round() as i32 - ox;
                let gy = (ey - 1.0).round() as i32 - oy;
                if gx >= 0
                    && gy >= 0
                    && (gx as usize) <= last
                    && (gy as usize) <= last
                    && vis[gy as usize][gx as usize]
                {
                    any_reach = true;
                    if dy < 0.0 {
                        south_reach = true;
                    }
                }
            }
        }
        (any_reach, south_reach)
    }

    fn seals(&self, cand: (f32, f32), cand_half: f32) -> bool {
        for p in &self.producers {
            if (cand.0 - p.px).abs() > (POCKET_WIN as f32) + cand_half
                || (cand.1 - p.py).abs() > (POCKET_WIN as f32) + cand_half
            {
                continue;
            }
            let mut blocked = p.base_blocked;
            let gx_min = ((cand.0 - cand_half).floor() as i32 - p.ox).max(0) as usize;
            let gx_max = (((cand.0 + cand_half).ceil() as i32 - p.ox).min(POCKET_SIDE as i32))
                .max(0) as usize;
            let gy_min = ((cand.1 - cand_half).floor() as i32 - p.oy).max(0) as usize;
            let gy_max = (((cand.1 + cand_half).ceil() as i32 - p.oy).min(POCKET_SIDE as i32))
                .max(0) as usize;
            for (gy, row) in blocked.iter_mut().enumerate().take(gy_max).skip(gy_min) {
                let ty = (p.oy + gy as i32) as f32 + 0.5;
                if (ty - cand.1).abs() >= cand_half {
                    continue;
                }
                for (gx, cell) in row.iter_mut().enumerate().take(gx_max).skip(gx_min) {
                    let tx = (p.ox + gx as i32) as f32 + 0.5;
                    if (tx - cand.0).abs() < cand_half {
                        *cell = true;
                    }
                }
            }
            let (any_after, south_after) = Self::reach_flags(&blocked, p.px, p.py, p.ox, p.oy);
            if (p.any_before && !any_after) || (p.south_before && !south_after) {
                return true;
            }
        }
        false
    }
}

const MAIN_CORRIDOR_WIN: i32 = 18;
const MAIN_CORRIDOR_SIDE: usize = (2 * MAIN_CORRIDOR_WIN + 1) as usize;

/// Precomputed 2x2-wide main-base exit corridor check anchored at `world.wall.passage`
/// (with real SC2 terrain pathing from `world.map_info` when present) so `home_grid`
/// rejects any candidate structure that would cut off `hall` or any grounded combat
/// producer (`Barracks`/`Factory`/`Gateway`/`RoboticsFacility`) from the main ramp exit.
struct MainExitCorridorCheck {
    ox: i32,
    oy: i32,
    base_blocked: [[bool; MAIN_CORRIDOR_SIDE]; MAIN_CORRIDOR_SIDE],
    base_vis: [[bool; MAIN_CORRIDOR_SIDE]; MAIN_CORRIDOR_SIDE],
    seeds: Vec<(u8, u8)>,
    anchors: Vec<(f32, f32, f32)>,
    hall_reachable: bool,
}

impl MainExitCorridorCheck {
    fn new(hall: &Unit, world: &World, buildings: &[&Unit], resources: &[&Unit]) -> Option<Self> {
        let wall = world.wall.as_ref()?;
        if wall.passage.is_empty() {
            return None;
        }
        let inner = wall
            .passage
            .iter()
            .copied()
            .min_by(|a, b| distance(*a, hall).total_cmp(&distance(*b, hall)))?;
        if distance(inner, hall) > 24.0 {
            return None;
        }
        let ox = hall.x.floor() as i32 - MAIN_CORRIDOR_WIN;
        let oy = hall.y.floor() as i32 - MAIN_CORRIDOR_WIN;
        let mut base_blocked = [[false; MAIN_CORRIDOR_SIDE]; MAIN_CORRIDOR_SIDE];
        for (gy, row) in base_blocked.iter_mut().enumerate() {
            let ty = (oy + gy as i32) as f32 + 0.5;
            for (gx, cell) in row.iter_mut().enumerate() {
                let tx = (ox + gx as i32) as f32 + 0.5;
                let cliff = world.map_info.as_ref().is_some_and(|m| !m.pathable(tx, ty));
                let bld = !cliff
                    && buildings.iter().any(|u| {
                        let half = (u.radius * 2.).floor() / 2.;
                        (tx - u.x).abs() < half && (ty - u.y).abs() < half
                    });
                let res = !cliff
                    && !bld
                    && resources.iter().any(|r| {
                        let (rx, ry) = if r.vespene_contents > 0 {
                            (1.5, 1.5)
                        } else {
                            (1.0, 0.5)
                        };
                        (tx - r.x).abs() < rx && (ty - r.y).abs() < ry
                    });
                *cell = cliff || bld || res;
            }
        }
        let last = MAIN_CORRIDOR_SIDE - 2;
        let open2 = |blocked: &[[bool; MAIN_CORRIDOR_SIDE]; MAIN_CORRIDOR_SIDE],
                     gx: usize,
                     gy: usize|
         -> bool {
            gx <= last
                && gy <= last
                && !blocked[gy][gx]
                && !blocked[gy][gx + 1]
                && !blocked[gy + 1][gx]
                && !blocked[gy + 1][gx + 1]
        };
        let mut seeds = Vec::new();
        for gy in 0..=last {
            let ay = (oy + gy as i32) as f32 + 1.0;
            for gx in 0..=last {
                if !open2(&base_blocked, gx, gy) {
                    continue;
                }
                let ax = (ox + gx as i32) as f32 + 1.0;
                if wall.passage.iter().any(|&(px, py)| {
                    (px - inner.0).hypot(py - inner.1) <= 5.0 && (ax - px).hypot(ay - py) <= 2.6
                }) {
                    seeds.push((gx as u8, gy as u8));
                }
            }
        }
        if seeds.is_empty() {
            return None;
        }
        let base_vis = Self::flood(&base_blocked, &seeds);
        let mut anchors = Vec::new();
        let hall_reachable = Self::anchor_reached(&base_vis, ox, oy, hall.x, hall.y, 3.6);
        if hall_reachable {
            anchors.push((hall.x, hall.y, 3.6));
        }
        for &u in buildings {
            if matches!(u.kind, 21 | 27 | 62 | 71)
                && Self::anchor_reached(&base_vis, ox, oy, u.x, u.y, 2.6)
            {
                anchors.push((u.x, u.y, 2.6));
            }
        }
        if anchors.is_empty() {
            return None;
        }
        Some(Self {
            ox,
            oy,
            base_blocked,
            base_vis,
            seeds,
            anchors,
            hall_reachable,
        })
    }

    fn flood(
        blocked: &[[bool; MAIN_CORRIDOR_SIDE]; MAIN_CORRIDOR_SIDE],
        seeds: &[(u8, u8)],
    ) -> [[bool; MAIN_CORRIDOR_SIDE]; MAIN_CORRIDOR_SIDE] {
        let last = MAIN_CORRIDOR_SIDE - 2;
        let open2 = |gx: usize, gy: usize| -> bool {
            gx <= last
                && gy <= last
                && !blocked[gy][gx]
                && !blocked[gy][gx + 1]
                && !blocked[gy + 1][gx]
                && !blocked[gy + 1][gx + 1]
        };
        let mut vis = [[false; MAIN_CORRIDOR_SIDE]; MAIN_CORRIDOR_SIDE];
        let mut queue = [(0u8, 0u8); MAIN_CORRIDOR_SIDE * MAIN_CORRIDOR_SIDE];
        let mut head = 0usize;
        let mut tail = 0usize;
        for &(sx, sy) in seeds {
            let (gx, gy) = (sx as usize, sy as usize);
            if open2(gx, gy) && !vis[gy][gx] {
                vis[gy][gx] = true;
                queue[tail] = (sx, sy);
                tail += 1;
            }
        }
        while head < tail {
            let (x, y) = queue[head];
            head += 1;
            for (dx, dy) in [(-1i32, 0), (1, 0), (0, -1), (0, 1)] {
                let nx = x as i32 + dx;
                let ny = y as i32 + dy;
                if nx >= 0 && ny >= 0 {
                    let (nx, ny) = (nx as usize, ny as usize);
                    if nx <= last && ny <= last && !vis[ny][nx] && open2(nx, ny) {
                        vis[ny][nx] = true;
                        queue[tail] = (nx as u8, ny as u8);
                        tail += 1;
                    }
                }
            }
        }
        vis
    }

    fn anchor_reached(
        vis: &[[bool; MAIN_CORRIDOR_SIDE]; MAIN_CORRIDOR_SIDE],
        ox: i32,
        oy: i32,
        ax: f32,
        ay: f32,
        reach: f32,
    ) -> bool {
        let last = MAIN_CORRIDOR_SIDE - 2;
        let gx_min = ((ax - reach - 1.0).floor() as i32 - ox).max(0) as usize;
        let gx_max = (((ax + reach - 1.0).ceil() as i32 - ox).min(last as i32)).max(0) as usize;
        let gy_min = ((ay - reach - 1.0).floor() as i32 - oy).max(0) as usize;
        let gy_max = (((ay + reach - 1.0).ceil() as i32 - oy).min(last as i32)).max(0) as usize;
        for (gy, row) in vis.iter().enumerate().take(gy_max + 1).skip(gy_min) {
            let cy = (oy + gy as i32) as f32 + 1.0;
            if (cy - ay).abs() > reach {
                continue;
            }
            for (gx, &reached) in row.iter().enumerate().take(gx_max + 1).skip(gx_min) {
                if !reached {
                    continue;
                }
                let cx = (ox + gx as i32) as f32 + 1.0;
                if (cx - ax).abs() <= reach {
                    return true;
                }
            }
        }
        false
    }

    fn seals(&self, cand: (f32, f32), cand_half: f32, require_self_exit: bool) -> bool {
        let gx_min = ((cand.0 - cand_half).floor() as i32 - self.ox).max(0) as usize;
        let gx_max = (((cand.0 + cand_half).ceil() as i32 - self.ox).min(MAIN_CORRIDOR_SIDE as i32))
            .max(0) as usize;
        let gy_min = ((cand.1 - cand_half).floor() as i32 - self.oy).max(0) as usize;
        let gy_max = (((cand.1 + cand_half).ceil() as i32 - self.oy).min(MAIN_CORRIDOR_SIDE as i32))
            .max(0) as usize;
        let mut touches_corridor = false;
        let mut blocked = self.base_blocked;
        let last = MAIN_CORRIDOR_SIDE - 2;
        for (gy, row) in blocked.iter_mut().enumerate().take(gy_max).skip(gy_min) {
            let ty = (self.oy + gy as i32) as f32 + 0.5;
            if (ty - cand.1).abs() >= cand_half {
                continue;
            }
            for (gx, cell) in row.iter_mut().enumerate().take(gx_max).skip(gx_min) {
                let tx = (self.ox + gx as i32) as f32 + 0.5;
                if (tx - cand.0).abs() < cand_half {
                    *cell = true;
                    for dy in 0..=1usize {
                        for dx in 0..=1usize {
                            if gy >= dy && gx >= dx {
                                let (vx, vy) = (gx - dx, gy - dy);
                                if vx <= last && vy <= last && self.base_vis[vy][vx] {
                                    touches_corridor = true;
                                }
                            }
                        }
                    }
                }
            }
        }
        if !touches_corridor {
            return require_self_exit
                && self.hall_reachable
                && !Self::anchor_reached(
                    &self.base_vis,
                    self.ox,
                    self.oy,
                    cand.0,
                    cand.1,
                    cand_half + 1.1,
                );
        }
        let vis = Self::flood(&blocked, &self.seeds);
        if self
            .anchors
            .iter()
            .any(|&(ax, ay, reach)| !Self::anchor_reached(&vis, self.ox, self.oy, ax, ay, reach))
        {
            return true;
        }
        require_self_exit
            && self.hall_reachable
            && !Self::anchor_reached(&vis, self.ox, self.oy, cand.0, cand.1, cand_half + 1.1)
    }
}

fn footprint_on_creep(world: &World, center: (f32, f32), half: f32) -> bool {
    world.footprint_on_creep(center, half)
}

/// Filter candidate Terran producer sites so the southeast 2x2 `addon_pad` stays off creep
/// and inside playable build bounds (`Required` filters strictly; `Prefer` filters whenever
/// at least one clean site exists, preserving cramped-base fallback).
fn filter_addon_pad_sites(world: &World, addon_space: AddonSpace, sites: &mut Vec<(f32, f32)>) {
    if addon_space == AddonSpace::None {
        return;
    }
    let clean = |site: (f32, f32)| -> bool {
        let pad = addon_pad(site);
        !footprint_on_creep(world, pad, 1.0) && world.within_playable_build_bounds(pad, 1.0)
    };
    if addon_space == AddonSpace::Required || sites.iter().copied().any(clean) {
        sites.retain(|&site| clean(site));
    }
}

pub(super) fn home_grid(
    hall: &Unit,
    world: &World,
    data: &UnitData,
    footprint: Footprint,
) -> Vec<(f32, f32)> {
    let half = footprint.half_width();
    let zerg_hall = matches!(hall.kind, 86 | 100 | 101);
    let (cx, cy) = match footprint {
        Footprint::Supply => (hall.x.round(), hall.y.round()),
        Footprint::Production => (hall.x, hall.y),
    };
    let pads: Vec<_> = factory_pads(world).collect();
    let buildings = exit_blocking_buildings(world, data);
    let exits = production_exits_from(&buildings);
    let pocket_check = ProducerPocketCheck::new(&buildings);
    let resources: Vec<_> = world
        .neutral
        .values()
        .filter(|r| r.mineral_contents > 0 || r.vespene_contents > 0)
        .collect();
    let main_corridor = MainExitCorridorCheck::new(hall, world, &buildings, &resources);
    // Keep non-hall structures (Pylons, Depots, production, tech) strictly outside
    // unoccupied 5x5 expansion town-hall footprints so we never self-block future bases (#701).
    let exp_pads: Vec<(f32, f32)> = expansion_sites(hall, world, data)
        .into_iter()
        .filter_map(|group| group.first().copied())
        .collect();
    let mut sites = Vec::new();
    for dx in -HOME_RADIUS..=HOME_RADIUS {
        for dy in -HOME_RADIUS..=HOME_RADIUS {
            let x = cx + dx as f32;
            let y = cy + dy as f32;
            let d = (x - hall.x).hypot(y - hall.y);
            let is_planned_wall = world
                .wall
                .as_ref()
                .is_some_and(|w| w.production.contains(&(x, y)) || w.supply.contains(&(x, y)));
            if ((3.5 + half)..=HOME_RADIUS as f32).contains(&d)
                && world.within_playable_build_bounds((x, y), half)
                && (zerg_hall || !footprint_on_creep(world, (x, y), half))
                && world.wall.as_ref().is_none_or(|w| w.clear((x, y), half))
                && clear_of_pads((x, y), half, &pads)
                && exp_pads.iter().all(|&(ex, ey)| {
                    (x - ex).abs() >= HALL_WIDTH * 0.5 + half
                        || (y - ey).abs() >= HALL_WIDTH * 0.5 + half
                })
                && exits.iter().all(|options| {
                    options
                        .iter()
                        .any(|&pad| clear_of_pads((x, y), half, &[pad]))
                })
                && !pocket_check.seals((x, y), half)
                && (is_planned_wall
                    || main_corridor
                        .as_ref()
                        .is_none_or(|c| !c.seals((x, y), half, footprint == Footprint::Production)))
                && resources.iter().all(|r| (x - r.x).hypot(y - r.y) > 5.)
            {
                sites.push(((x, y), d));
            }
        }
    }
    sites.sort_by(|a, b| a.1.total_cmp(&b.1));
    sites.into_iter().map(|(p, _)| p).collect()
}

/// Emergency post-opening outer ring (`15..=24` tiles around `hall`, step 2) for non-Zerg
/// supply placement when enemy creep blankets 100% of `HOME_RADIUS = 14` around the last
/// surviving base (`end#02` 4th Nexus creep wipe, #774).
pub(super) fn outer_supply_ring(hall: &Unit, world: &World, data: &UnitData) -> Vec<(f32, f32)> {
    const OUTER_RADIUS: i32 = 24;
    let half = Footprint::Supply.half_width();
    let (cx, cy) = (hall.x.round(), hall.y.round());
    let pads: Vec<_> = factory_pads(world).collect();
    let threats = ground_threats(world, data);
    let resources: Vec<_> = world
        .neutral
        .values()
        .filter(|r| r.mineral_contents > 0 || r.vespene_contents > 0)
        .collect();
    let exp_pads: Vec<(f32, f32)> = expansion_sites(hall, world, data)
        .into_iter()
        .filter_map(|group| group.first().copied())
        .collect();
    let mut sites = Vec::new();
    for dx in (-OUTER_RADIUS..=OUTER_RADIUS).step_by(2) {
        for dy in (-OUTER_RADIUS..=OUTER_RADIUS).step_by(2) {
            let x = cx + dx as f32;
            let y = cy + dy as f32;
            let d = (x - hall.x).hypot(y - hall.y);
            if d > HOME_RADIUS as f32
                && d <= OUTER_RADIUS as f32
                && world.within_playable_build_bounds((x, y), half)
                && !footprint_on_creep(world, (x, y), half)
                && clear_of_pads((x, y), half, &pads)
                && exp_pads.iter().all(|&(ex, ey)| {
                    (x - ex).abs() >= HALL_WIDTH * 0.5 + half
                        || (y - ey).abs() >= HALL_WIDTH * 0.5 + half
                })
                && resources.iter().all(|r| (x - r.x).hypot(y - r.y) > 5.)
                && threats
                    .iter()
                    .all(|t| (x - t.x).hypot(y - t.y) > t.reach + half + 2.0)
            {
                sites.push(((x, y), d));
            }
        }
    }
    sites.sort_by(|a, b| a.1.total_cmp(&b.1));
    sites.into_iter().map(|(p, _)| p).collect()
}

fn home_sites(hall: &Unit, world: &World, data: &UnitData) -> Vec<(f32, f32)> {
    home_grid(hall, world, data, Footprint::Production)
}

// Home sites are ordered by radius, and the legal subset preserves that order.
// Keep the compact opening when possible, then use any reachable outer site.
fn home_route(hall: &Unit, legal: &[(f32, f32)], paths: &[f32]) -> Option<(f32, f32)> {
    // A wall slot may precede the ordinary rings. Its route was already tried.
    let inner = legal
        .iter()
        .rposition(|&(x, y)| (x - hall.x).hypot(y - hall.y) <= 9.)
        .map_or(0, |i| i + 1);
    shortest_reachable(&legal[..inner], &paths[..inner])
        .or_else(|| shortest_reachable(&legal[inner..], &paths[inner..]))
}

// Tags can be reused. A rebuilt Nexus can have a lower tag than the main.
// Prefer existing Pylon coverage. SC2 still checks power at the actual site.
fn local_power(world: &World, hall: &Unit) -> usize {
    if hall.kind != 59 {
        return 0;
    }
    world
        .allies
        .values()
        .filter(|p| {
            p.kind == 60
                && p.health > 0.
                && p.progress >= 1.
                && !p.hallucination
                && !world.dead_units.contains(&p.tag)
                && (p.x - hall.x).hypot(p.y - hall.y) <= HOME_RADIUS as f32
        })
        .count()
}

fn completed_halls(world: &World) -> impl Iterator<Item = &Unit> {
    world
        .allies
        .values()
        .filter(|u| town_hall(u, world) && u.progress.is_finite() && u.progress >= 1.)
}

fn production_halls(world: &World) -> Vec<&Unit> {
    let mut halls: Vec<_> = completed_halls(world).collect();
    halls.sort_by_cached_key(|u| (std::cmp::Reverse(local_power(world, u)), u.tag));
    halls
}

pub fn home_hall(world: &World) -> Option<&Unit> {
    completed_halls(world).min_by_key(|u| (std::cmp::Reverse(local_power(world, u)), u.tag))
}

/// Reserve space in the layout using the same legal footprint and ground
/// route as the first expansion. Planning does not commit a builder or funds.
pub fn opening_expansion(
    game: &mut LocalGame,
    world: &World,
    data: &UnitData,
    race: WorkerRace,
) -> Result<Option<(f32, f32)>, Box<dyn Error>> {
    let (Some(home), Some(building)) = (
        home_hall(world),
        ProductionBuilding::observe_expansion(world, data, race),
    ) else {
        return Ok(None);
    };
    Ok(FirstBuilding::default()
        .find_from(game, world, data, &building, home, true)?
        .map(|site| (site.x, site.y)))
}

pub use crate::perception::town_hall;

fn distance(point: (f32, f32), unit: &Unit) -> f32 {
    (point.0 - unit.x).hypot(point.1 - unit.y)
}

/// Cache once at game start, before a newly occupied line would be filtered
/// from construction candidates. A resource line alone says nothing about
/// occupation. The sighting history supplies that evidence.
pub fn starting_resource_lines(world: &World, data: &UnitData) -> Vec<(f32, f32)> {
    let Some(hall) = home_hall(world) else {
        return Vec::new();
    };
    expansion_sites(hall, world, data)
        .into_iter()
        .filter_map(|sites| sites.first().copied())
        .collect()
}

// Fogged neutral fields still identify resource locations. Choose the
// separate lines with plausible footprints. SC2 checks buildability
// before the ledger reserves an order.
fn expansion_sites(hall: &Unit, world: &World, data: &UnitData) -> Vec<Vec<(f32, f32)>> {
    grouped_expansion_sites(hall, world, data, None)
}

fn grouped_expansion_sites(
    hall: &Unit,
    world: &World,
    data: &UnitData,
    repeat_threats: Option<&[GroundThreat]>,
) -> Vec<Vec<(f32, f32)>> {
    const CLUSTER_RADIUS: f32 = 15.0;
    let occupied: Vec<_> = world
        .allies
        .values()
        .chain(world.enemies.values())
        .filter(|u| town_hall(u, world))
        // A lifted hall still needs its pad when the raid clears. Reserve
        // this line without counting the flyer as a working base.
        .chain(
            world
                .allies
                .values()
                .filter(|u| crate::perception::lifted_hall(u, world)),
        )
        .chain(std::iter::once(hall))
        .collect();
    let separate = |point| {
        occupied
            .iter()
            .all(|base| distance(point, base) > SEPARATE_BASE_DISTANCE)
    };

    let mut fields: Vec<_> = world
        .neutral
        .iter()
        .filter_map(|(&tag, u)| {
            let kind = data.units.get(&u.kind)?;
            (tag != 0
                && tag == u.tag
                && (kind.has_minerals || kind.has_vespene)
                && u.x.is_finite()
                && u.y.is_finite()
                && !world.dead_units.contains(&tag))
            .then_some((u, kind.has_minerals, distance((u.x, u.y), hall)))
        })
        .collect();
    fields.sort_unstable_by(|a, b| a.2.total_cmp(&b.2).then(a.0.tag.cmp(&b.0.tag)));
    let available: Vec<_> = fields
        .iter()
        .copied()
        .filter(|(u, mineral, _)| {
            let point = (u.x, u.y);
            separate(point)
                && repeat_threats.is_none_or(|threats| {
                    let contents = if *mineral {
                        u.mineral_contents
                    } else {
                        u.vespene_contents
                    };
                    (contents > 0 || world.visibility(u.x, u.y) != Some(2))
                        && !threats.iter().any(|t| t.covers(point, point, u.radius))
                })
        })
        .collect();
    let mut groups = Vec::new();
    let mut covered = HashSet::new();
    for &(seed, _, _) in available.iter().filter(|(_, mineral, _)| *mineral) {
        if covered.contains(&seed.tag) {
            continue;
        }
        let line: Vec<_> = available
            .iter()
            .copied()
            .filter(|(u, _, _)| distance((seed.x, seed.y), u) <= CLUSTER_RADIUS)
            .collect();
        if line.len() < 7 || line.iter().all(|(_, mineral, _)| *mineral) {
            continue;
        }

        let mut sites = Vec::new();
        for dx in -10..=10 {
            for dy in -10..=10 {
                let point = (
                    seed.x.floor() + 0.5 + dx as f32,
                    seed.y.floor() + 0.5 + dy as f32,
                );
                if !separate(point) || fields.iter().any(|(u, _, _)| distance(point, u) < 5.) {
                    continue;
                }
                let mut total = 0.;
                let mut minerals = 0;
                let mut gas = 0;
                for &(u, mineral, _) in &line {
                    let d = distance(point, u);
                    if d <= 10. {
                        if mineral {
                            minerals += 1;
                        } else {
                            gas += 1;
                        }
                    }
                    total += d;
                }
                if minerals >= 6 && gas >= 1 {
                    sites.push((point, total));
                }
            }
        }
        if !sites.is_empty() {
            sites.sort_by(|a, b| a.1.total_cmp(&b.1));
            let center = sites[0].0;
            // Never dodge 3+ tiles off the optimal mineral-line center just to place
            // around a 1-tile burrowed Zergling; let clearing or the next clean base handle it (#701).
            sites.retain(|&(pt, _)| (pt.0 - center.0).hypot(pt.1 - center.1) < 3.0);
            covered.extend(line.iter().filter_map(|(resource, mineral, _)| {
                (*mineral && distance(center, resource) <= 10.).then_some(resource.tag)
            }));
            covered.insert(seed.tag);
            groups.push(sites.into_iter().map(|(point, _)| point).collect());
        }
    }
    groups
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::UnitType;

    #[test]
    fn a_lost_base_needs_fresh_vision_and_no_ground_threat() {
        let mut before = World::default();
        let mut now = World::default();
        let mut data = UnitData::default();
        let unit = |tag, kind| Unit {
            tag,
            kind,
            health: 100.,
            x: 16.,
            y: 18.,
            ..Unit::default()
        };
        let point = (16., 18.);
        for kind in [18, 59, 86] {
            let mut sites = FirstBuilding::default();
            before.allies.insert(1, unit(1, kind));
            now.dead_units = vec![1];
            sites.observe_losses(&before, &now);
            sites.observe_losses(&World::default(), &now);
            assert!(sites.awaiting_clearance((16., 20.), &now, &data));
            assert!(!sites.awaiting_clearance((40., 18.), &now, &data));
        }
        let mut cancelled = FirstBuilding::default();
        now.dead_units.clear();
        cancelled.observe_losses(&before, &now);
        assert!(cancelled.awaiting_clearance(point, &now, &data));
        assert!(!clear_site(point, Some(1), &now, &data));
        assert!(!clear_site(point, None, &now, &data));
        assert!(clear_site(point, Some(2), &now, &data));
        now.enemies.insert(2, unit(2, 48));
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.,
                ..Default::default()
            },
        );
        assert!(!clear_site(point, Some(2), &now, &data));
        now.dead_units.push(2);
        assert!(clear_site(point, Some(2), &now, &data));
    }

    #[test]
    fn replacement_expansion_screens_the_builder_route_under_fire() {
        let mut world = World::default();
        let mut data = UnitData::default();
        data.units.insert(
            110,
            UnitType {
                ground_range: 4.,
                ..Default::default()
            },
        );
        world.enemies.insert(
            5,
            Unit {
                tag: 5,
                kind: 110,
                x: 10.,
                y: 0.,
                ..Default::default()
            },
        );
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                radius: 0.5,
                ..Default::default()
            },
        );

        let mut expansion = FirstBuilding::default();
        assert!(
            expansion
                .expansion_route_threats(&world, &data, false)
                .is_none()
        );
        expansion.lost.push((16., 0.));
        let threats = expansion
            .expansion_route_threats(&world, &data, false)
            .unwrap();
        let unsafe_site = (24., 0.);
        let alternate = (0., 24.);
        let (_, sites) = repeat_group(
            &world,
            vec![unsafe_site, alternate],
            &[ProducerTag(1)],
            &threats,
        )
        .unwrap();
        assert_eq!(sites, [alternate]);

        world.dead_units.push(5);
        assert!(
            expansion
                .expansion_route_threats(&world, &data, false)
                .is_none()
        );
    }

    #[test]
    fn accepted_expansion_retreats_only_while_the_same_unfounded_route_is_owned() {
        let mut world = World::default();
        let mut data = UnitData::default();
        let building = OpeningBuilding::expansion(WorkerRace::Terran);
        let ability = 318;
        data.units.insert(
            building.kind(),
            UnitType {
                ability,
                mineral_cost: 400,
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            110,
            UnitType {
                ground_range: 4.,
                ..Default::default()
            },
        );
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: WorkerRace::Terran.worker_type(),
                health: 45.,
                progress: 1.,
                radius: 0.5,
                ..Default::default()
            },
        );
        let plan = ProductionBuilding::observe(&world, &data, building).unwrap();
        let command = Action::UnitCommand {
            ability,
            tags: vec![1],
            target: Target::Point { x: 20., y: 0. },
            queue: false,
        };
        let mut expansion = FirstBuilding::default();
        expansion.record_expansion_route(&world, &data, &plan, &command);
        let order = crate::world::Order::point(ability, 20., 0.);
        let worker = world.allies.get_mut(&1).unwrap();
        worker.x = 3.;
        worker.orders.push(order);
        assert_eq!(expansion.expansion_retreat(&world, &data, &plan), None);

        world.enemies.insert(
            5,
            Unit {
                tag: 5,
                kind: 110,
                x: 10.,
                ..Default::default()
            },
        );
        assert_eq!(
            expansion.expansion_retreat(&world, &data, &plan),
            Some((1, (0., 0.)))
        );
        let mut intentional = FirstBuilding::default();
        intentional.record_expansion_route(&world, &data, &plan, &command);
        assert_eq!(intentional.expansion_retreat(&world, &data, &plan), None);

        world.allies.get_mut(&1).unwrap().orders[0].target =
            crate::world::OrderTarget::from_point_raw(21., 0.);
        assert_eq!(expansion.expansion_retreat(&world, &data, &plan), None);
        world.allies.get_mut(&1).unwrap().orders[0] = order;
        world.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: building.kind(),
                x: 20.,
                health: 100.,
                progress: 0.1,
                ..Default::default()
            },
        );
        assert_eq!(expansion.expansion_retreat(&world, &data, &plan), None);
    }

    #[test]
    fn a_reused_nexus_tag_does_not_move_production_away_from_power() {
        let mut w = World::default();
        let structure = |tag, kind, x| Unit {
            tag,
            kind,
            x,
            y: 30.,
            health: 90.,
            progress: 1.,
            ..Default::default()
        };
        w.allies.insert(15, structure(15, 59, 20.5));
        w.allies.insert(2, structure(2, 59, 60.5));
        w.allies.insert(42, structure(42, 60, 25.));
        w.allies.insert(
            43,
            Unit {
                progress: 0.5,
                ..structure(43, 60, 66.)
            },
        );
        w.allies.insert(
            44,
            Unit {
                hallucination: true,
                ..structure(44, 60, 67.)
            },
        );
        w.allies.insert(
            19,
            Unit {
                flying: true,
                ..structure(19, 132, 70.)
            },
        );
        w.allies.insert(
            20,
            Unit {
                progress: 0.7,
                ..structure(20, 59, 75.)
            },
        );
        w.allies.insert(21, structure(21, 59, 80.));
        w.dead_units.push(21);
        assert_eq!(
            production_halls(&w)
                .iter()
                .map(|h| h.tag)
                .collect::<Vec<_>>(),
            [15, 2]
        );
        assert_eq!(home_hall(&w).unwrap().tag, 15);
        w.dead_units.push(42);
        assert_eq!(home_hall(&w).unwrap().tag, 2);
        w.dead_units.push(2);
        assert_eq!(home_hall(&w).unwrap().tag, 15);
    }

    #[test]
    fn keep_the_last_exit_around_a_producer_corner() {
        let hall = Unit {
            kind: 59,
            x: 40.5,
            y: 30.5,
            ..Default::default()
        };
        let mut world = World::default();
        let mut data = UnitData::default();
        // South, east and north buildings leave just the upper west
        // corner open once the last foundation starts. A passing unit
        // in that space should not make it eligible for construction.
        for (tag, kind, x, y, radius) in [
            (1, 71, 34.5, 34.5, 1.8125),
            (2, 62, 35.5, 31.5, 1.8125),
            (3, 62, 37.5, 35.5, 1.8125),
            (4, 65, 34.5, 37.5, 1.8125),
            (5, 60, 38., 33., 1.125),
            (6, 60, 33., 32., 1.125),
            (7, 60, 32., 34., 1.125),
            (8, 83, 32.25, 35.86, 0.75),
        ] {
            data.units.entry(kind).or_default().structure = kind != 83;
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x,
                    y,
                    radius,
                    health: 10.,
                    progress: if tag == 7 { 0.1 } else { 1. },
                    ..Default::default()
                },
            );
        }
        assert_eq!(production_exits(&world, &data), [vec![(32., 36.)]]);
        let sites = home_grid(&hall, &world, &data, Footprint::Supply);
        assert!(!sites.contains(&(32., 36.)));
        assert!(sites.contains(&(32., 38.)));
        assert!(!home_sites(&hall, &world, &data).contains(&(31.5, 36.5)));
        world.dead_units.push(7);
        assert!(home_grid(&hall, &world, &data, Footprint::Supply).contains(&(32., 36.)));
    }

    #[test]
    fn when_home_is_full_use_reachable_outer_tiles() {
        let hall = Unit {
            x: 30.5,
            y: 30.5,
            ..Default::default()
        };
        let grid = home_sites(&hall, &World::default(), &UnitData::default());
        assert!(grid.contains(&(43.5, 30.5)));
        assert!(!grid.contains(&(45.5, 30.5)));
        let legal = [(36.5, 30.5), (40.5, 30.5), (43.5, 30.5)];
        assert_eq!(home_route(&hall, &legal, &[8., 3., 2.]), Some(legal[0]));
        assert_eq!(home_route(&hall, &legal, &[0., 3., 2.]), Some(legal[2]));
        assert_eq!(home_route(&hall, &legal, &[0., 0., 0.]), None);
        assert_eq!(home_route(&hall, &legal[1..], &[4., 8.]), Some(legal[1]));
        assert_eq!(home_route(&hall, &[], &[]), None);
    }

    #[test]
    fn pending_and_unfinished_factories_keep_an_empty_pad_until_lift_or_death() {
        let mut w = World::default();
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 45,
                health: 45.,
                orders: vec![crate::world::Order::point(328, 33.5, 131.5)],
                ..Default::default()
            },
        );
        assert_eq!(factory_pads(&w).collect::<Vec<_>>(), vec![(36., 131.)]);
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 27,
                health: 900.,
                x: 33.5,
                y: 131.5,
                progress: 0.5,
                ..Default::default()
            },
        );
        let pads = factory_pads(&w).collect::<Vec<_>>();
        assert!(!clear_of_pads((36., 132.), 1., &pads));
        assert!(clear_of_pads((36., 133.), 1., &pads));
        assert!(!clear_of_pads((37.5, 132.5), 1.5, &pads));
        assert!(clear_of_pads((38.5, 132.5), 1.5, &pads));
        w.allies.get_mut(&1).unwrap().flying = true;
        assert!(factory_pads(&w).next().is_none());
        w.allies.get_mut(&1).unwrap().flying = false;
        w.dead_units.push(1);
        assert!(factory_pads(&w).next().is_none());
    }

    #[test]
    fn barracks_and_starport_preserve_empty_addon_pads_until_attached() {
        let mut w = World::default();
        // SCV walking to build Command Center (318) does NOT reserve an addon pad.
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 45,
                health: 45.,
                orders: vec![crate::world::Order::point(318, 39.0, 44.0)],
                ..Default::default()
            },
        );
        assert!(factory_pads(&w).next().is_none());
        // SCV walking to build Barracks (321) at (39.0, 44.0) reserves southeast pad (41.5, 43.5).
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 45,
                health: 45.,
                orders: vec![crate::world::Order::point(321, 39.0, 44.0)],
                ..Default::default()
            },
        );
        assert_eq!(factory_pads(&w).collect::<Vec<_>>(), vec![(41.5, 43.5)]);
        // Completed bare Barracks (21) keeps reserving its southeast pad so Factory (42.0, 45.0)
        // cannot land on top of it (reproduces #5259369 Ley Lines AIE BarracksTechLab stall).
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 21,
                health: 1000.,
                x: 39.0,
                y: 44.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let pads = factory_pads(&w).collect::<Vec<_>>();
        assert!(!clear_of_pads((42.0, 45.0), 1.5, &pads));
        // Once an add-on attaches, no extra empty pad reservation is needed.
        w.allies.get_mut(&1).unwrap().add_on_tag = 99;
        assert!(factory_pads(&w).next().is_none());
        // Starport (28) without add-on also protects its southeast pad.
        w.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 28,
                health: 1300.,
                x: 37.0,
                y: 47.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        assert_eq!(factory_pads(&w).collect::<Vec<_>>(), vec![(39.5, 46.5)]);
    }

    #[test]
    fn builders_preserve_gas_jobs_when_another_local_worker_is_available() {
        let mut w = World::default();
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                buffs: vec![273],
                ..Default::default()
            },
        );
        w.allies.insert(
            2,
            Unit {
                tag: 2,
                x: 5.,
                ..Default::default()
            },
        );
        let pick = |world: &World| {
            nearby_builder(
                world,
                (0., 0.),
                [ProducerTag(1), ProducerTag(2)].into_iter(),
            )
            .unwrap()
            .0
        };
        assert_eq!(pick(&w), 2);
        w.allies.get_mut(&1).unwrap().buffs.clear();
        assert_eq!(pick(&w), 1);
        w.allies.insert(
            3,
            Unit {
                tag: 3,
                vespene_contents: 1000,
                ..Default::default()
            },
        );
        w.allies
            .get_mut(&1)
            .unwrap()
            .orders
            .push(crate::world::Order::unit(3666, 3));
        assert_eq!(pick(&w), 2);
        w.allies.get_mut(&2).unwrap().x = 100.;
        assert_eq!(pick(&w), 1);
    }

    #[test]
    fn sites_rank_by_the_nearest_weapon_boundary_and_keep_order_on_ties() {
        let threats = [
            GroundThreat {
                x: 0.,
                y: 0.,
                reach: 4.,
            },
            GroundThreat {
                x: 12.,
                y: 0.,
                reach: 2.,
            },
        ];
        let sites = [(7., 0.), (0., -10.), (5., 0.), (12., 6.), (0., 10.)];
        assert_eq!(
            rank_sheltered_sites(&sites, &threats, Footprint::Production),
            [(0., -10.), (0., 10.), (12., 6.), (7., 0.)]
        );
        assert_eq!(
            rank_sheltered_sites(&sites, &[], Footprint::Production),
            sites
        );
    }

    #[test]
    fn safe_supply_retains_compact_home_order() {
        let threat = GroundThreat {
            x: 0.,
            y: 0.,
            reach: 4.,
        };
        assert_eq!(
            rank_sheltered_sites(
                &[(5., 0.), (6., 0.), (12., 0.)],
                &[threat],
                Footprint::Supply
            ),
            [(6., 0.), (12., 0.)]
        );
    }

    #[test]
    fn shelter_home_construction_against_nearby_static_weapons() {
        let mut world = World::default();
        let mut data = UnitData::default();
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 59,
                health: 100.,
                progress: 1.,
                ..Default::default()
            },
        );
        world.enemies.insert(
            2,
            Unit {
                tag: 2,
                kind: 66,
                x: 10.,
                health: 30.,
                progress: 0.1,
                ..Default::default()
            },
        );
        data.units.insert(
            66,
            UnitType {
                structure: true,
                ground_range: 7.,
                ..Default::default()
            },
        );
        assert!(exposed_home(&world, &data));
        world.enemies.get_mut(&2).unwrap().x = 40.;
        assert!(!exposed_home(&world, &data));
        world.enemies.get_mut(&2).unwrap().x = 10.;
        data.units.get_mut(&66).unwrap().structure = false;
        assert!(!exposed_home(&world, &data));
        data.units.get_mut(&66).unwrap().structure = true;
        world.dead_units.push(2);
        assert!(!exposed_home(&world, &data));
    }

    #[test]
    fn mobile_fire_protects_construction_without_changing_the_opening_expansion() {
        let mut world = World::default();
        let mut data = UnitData::default();
        let unit = Unit {
            tag: 1,
            kind: 18,
            health: 100.,
            progress: 1.,
            ..Default::default()
        };
        world.allies.insert(1, unit.clone());
        for kind in [85, 74, 45] {
            data.units.insert(
                kind,
                UnitType {
                    ground_range: 5.,
                    ..Default::default()
                },
            );
            world.enemies.insert(
                2,
                Unit {
                    tag: 2,
                    kind,
                    x: 10.,
                    flying: kind == 85,
                    ..unit.clone()
                },
            );
            assert_eq!(exposed_home(&world, &data), kind != 45);
            assert!(!home_under_fire(&world, &data, false));
            world.enemies.get_mut(&2).unwrap().x = 40.;
            assert!(!exposed_home(&world, &data));
        }
    }

    #[test]
    fn visible_ground_reach_includes_flying_attackers_and_checks_the_approach() {
        let mut world = World::default();
        let mut data = UnitData::default();
        data.units.insert(
            1,
            UnitType {
                ground_range: 4.,
                ..Default::default()
            },
        );
        data.units.insert(
            2,
            UnitType {
                air_range: 4.,
                ..Default::default()
            },
        );
        for (tag, kind, hallucination) in
            [(1, 1, false), (2, 2, false), (3, 1, true), (4, 1, false)]
        {
            world.enemies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x: 10.,
                    y: 10.,
                    radius: 1.,
                    flying: true,
                    hallucination,
                    ..Default::default()
                },
            );
        }
        world.dead_units.push(4);
        let threats = ground_threats(&world, &data);
        let [threat] = threats.as_slice() else {
            panic!("expected one live ground attacker");
        };
        let site = (17., 10.);
        assert!(threat.covers(site, site, Footprint::Production.radius()));
        assert!(!threat.covers(site, site, 0.5));
        assert!(threat.covers((3., 10.), site, 0.5));
        assert!(!threat.covers((17., 3.), site, 0.5));
        assert!(threat.covers((4.5, 10.), (3., 10.), 0.5));
    }

    #[test]
    fn only_free_or_empty_handed_mineral_workers_can_leave() {
        use crate::world::Order;
        let mut world = World::default();
        world.neutral.insert(
            41,
            Unit {
                mineral_contents: 900,
                ..Default::default()
            },
        );
        let mut worker = Unit::default();
        assert!(can_leave_line(&world, &worker));
        let gather = Order::unit(295, 41);
        worker.orders.push(gather);
        assert!(can_leave_line(&world, &worker));
        worker.orders[0].target = crate::world::OrderTarget::from_unit_raw(42);
        assert!(!can_leave_line(&world, &worker));
        worker.orders[0].target = crate::world::OrderTarget::from_unit_raw(41);
        worker.orders.push(gather);
        assert!(!can_leave_line(&world, &worker));
        worker.orders.clear();
        worker.buffs.push(271);
        assert!(!can_leave_line(&world, &worker));
    }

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
        w.allies.insert(
            90,
            Unit {
                tag: 90,
                kind: 18,
                progress: 1.,
                health: 1500.,
                ..hall.clone()
            },
        );
        let pads = starting_resource_lines(&w, &data);
        assert_eq!(pads, vec![sites[0][0]]);
        assert!(!sites.is_empty());
        assert!(
            sites
                .iter()
                .flatten()
                .all(|&(x, y)| x.fract() == 0.5 && y.fract() == 0.5 && x > hall.x + 16.)
        );
        w.allies.insert(
            60,
            Unit {
                tag: 60,
                kind: 132,
                x: hall.x + 28.,
                y: hall.y,
                health: 1500.,
                progress: 0.5,
                ..Unit::default()
            },
        );
        assert!(expansion_sites(&hall, &w, &data).is_empty());
        let hovering = w.allies.get_mut(&60).unwrap();
        hovering.kind = 134;
        hovering.flying = true;
        hovering.progress = 1.;
        assert!(!town_hall(&w.allies[&60], &w));
        assert!(expansion_sites(&hall, &w, &data).is_empty());
        w.dead_units.push(60);
        assert_eq!(expansion_sites(&hall, &w, &data), sites);

        let second_line: Vec<_> = w
            .neutral
            .values()
            .filter(|u| u.tag > 10)
            .map(|u| Unit {
                tag: u.tag + 10,
                x: u.x + 28.,
                ..u.clone()
            })
            .collect();
        w.neutral
            .extend(second_line.into_iter().map(|u| (u.tag, u)));
        let groups = expansion_sites(&hall, &w, &data);
        assert_eq!(groups.len(), 2);
        assert_eq!(groups[0], sites[0]);
        assert!(groups[1][0].0 > groups[0][0].0 + 20.);

        let [(nx, ny), (tx, ty)] = [groups[0][0], groups[1][0]];
        w.enemies.insert(
            91,
            Unit {
                tag: 91,
                kind: 59,
                x: nx,
                y: ny,
                health: 1000.,
                progress: 0.1,
                ..Default::default()
            },
        );
        assert_eq!(
            grouped_expansion_sites(&hall, &w, &data, Some(&[])),
            [groups[1].clone()]
        );
        let threats = [GroundThreat {
            x: tx,
            y: ty,
            reach: 15.,
        }];
        assert!(grouped_expansion_sites(&hall, &w, &data, Some(&threats)).is_empty());
    }

    #[test]
    fn shortest_path_compares_only_the_best_legal_center_per_line() {
        let a = (10.5, 20.5);
        let b = (11.5, 20.5);
        let c = (12.5, 20.5);
        let d = (30.5, 20.5);
        let e = (40.5, 20.5);
        let groups = vec![vec![a, b, c], vec![d], vec![e]];
        let legal = top_legal_per_group(&groups, &[false, true, true, false, true]);
        assert_eq!(legal, [b, e]);
        assert_eq!(shortest_reachable(&legal, &[34., 27.]), Some(e));
        assert_eq!(shortest_reachable(&legal, &[27., 27.]), Some(b));
        assert_eq!(shortest_reachable(&legal, &[0., 27.]), Some(e));
        assert_eq!(shortest_reachable(&legal, &[f32::NAN, f32::INFINITY]), None);
        assert_eq!(shortest_reachable(&legal, &[-1., 0.]), None);
    }

    #[test]
    fn repeat_expansion_tries_a_safe_worker_and_an_alternate_reachable_center() {
        let mut world = World::default();
        for (tag, x, y) in [(1, 0., 0.), (2, 12., 12.)] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    x,
                    y,
                    radius: 0.5,
                    ..Unit::default()
                },
            );
        }
        let threats = [GroundThreat {
            x: 6.,
            y: 0.,
            reach: 2.,
        }];
        let builders = [ProducerTag(1), ProducerTag(2)];
        let sites = vec![(9., 0.), (12., 0.), (12., 1.)];
        let (builder, screened) = repeat_group(&world, sites, &builders, &threats).unwrap();
        assert_eq!(builder, ProducerTag(2));
        assert_eq!(screened, [(12., 0.), (12., 1.)]);
        assert_eq!(
            first_reachable_per_line(&screened, &[0., 12.], std::iter::once(0..2)),
            Some((12., 1., 12.))
        );
        let points = [(12., 0.), (12., 1.), (15., 1.)];
        assert_eq!(
            first_reachable_per_line(&points, &[15., 3., 10.], [0..2, 2..3]),
            Some((15., 1., 10.))
        );
    }

    #[test]
    fn ranked_sites_skip_sealed_centers_and_reconsider_them_when_open() {
        let worker = Unit {
            x: 10.,
            y: 4.,
            ..Unit::default()
        };
        let sites = [(10., 8.), (14., 5.), (11., 5.)];
        assert_eq!(
            first_reachable(&worker, &sites, &[0., 6., 2.]),
            Some(sites[1])
        );
        assert_eq!(
            first_reachable(&worker, &sites, &[4., 6., 2.]),
            Some(sites[0])
        );
        assert_eq!(
            first_reachable(&worker, &sites, &[0., f32::NAN, f32::INFINITY]),
            None
        );
        assert_eq!(
            first_reachable(&worker, &[(10., 4.)], &[0.]),
            Some((10., 4.))
        );
    }

    #[test]
    fn shortest_walk_beats_the_first_legal_home_site() {
        let hall = Unit {
            x: 21.5,
            y: 21.5,
            ..Default::default()
        };
        let sites = home_sites(&hall, &World::default(), &UnitData::default());
        let mut paths = vec![0.; sites.len()];
        paths[0] = 10.;
        paths[2] = 3.;
        assert_eq!(shortest_reachable(&sites, &paths), Some(sites[2]));
        paths[0] = 3.;
        assert_eq!(shortest_reachable(&sites, &paths), Some(sites[0]));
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
        let sites = home_sites(&hall, &w, &UnitData::default());
        assert!(!sites.is_empty());
        assert!(sites.iter().all(|&(x, y)| x.fract() == 0.5
            && y.fract() == 0.5
            && (x - 34.5).hypot(y - 33.5) > 5.));
    }

    #[test]
    fn w25_expansion_sites_reject_3tile_offcenter_and_home_grid_clears_expansion_pads() {
        let mut data = UnitData::default();
        data.units.insert(
            341,
            UnitType {
                has_minerals: true,
                ..Default::default()
            },
        );
        data.units.insert(
            342,
            UnitType {
                has_vespene: true,
                ..Default::default()
            },
        );
        let mut w = World::default();
        let hall = Unit {
            tag: 1,
            kind: 86,
            x: 20.5,
            y: 20.5,
            health: 1500.0,
            progress: 1.0,
            ..Default::default()
        };
        w.allies.insert(1, hall.clone());
        // Expansion mineral line ~13t east of main hall (within HOME_RADIUS=14 so home_grid sees it).
        let base_x = 33.5;
        let base_y = 20.5;
        for (i, &(dx, dy)) in [
            (6.0, -3.5),
            (6.0, -2.5),
            (6.0, -1.5),
            (6.0, -0.5),
            (6.0, 0.5),
            (6.0, 1.5),
            (6.0, 2.5),
            (6.0, 3.5),
        ]
        .iter()
        .enumerate()
        {
            let tag = 100 + i as u64;
            w.neutral.insert(
                tag,
                Unit {
                    tag,
                    kind: 341,
                    x: base_x + dx,
                    y: base_y + dy,
                    mineral_contents: 1500,
                    ..Default::default()
                },
            );
        }
        w.neutral.insert(
            200,
            Unit {
                tag: 200,
                kind: 342,
                x: base_x + 3.0,
                y: base_y + 6.0,
                vespene_contents: 2250,
                ..Default::default()
            },
        );

        let groups = expansion_sites(&hall, &w, &data);
        assert_eq!(groups.len(), 1);
        let center = groups[0][0];
        // 1. Every candidate center in the expansion group stays strictly < 3.0 tiles from optimal center.
        assert!(
            groups[0]
                .iter()
                .all(|&(x, y)| (x - center.0).hypot(y - center.1) < 3.0),
            "expansion_sites must never offer 3+ tile off-center dodge placements: {:?}",
            groups[0]
        );

        // 2. Non-hall home_grid (Production 3x3 and Supply 2x2) stays strictly outside the 5x5 expansion pad.
        for fp in [Footprint::Production, Footprint::Supply] {
            let half = fp.half_width();
            let sites = home_grid(&hall, &w, &data, fp);
            assert!(
                sites
                    .iter()
                    .all(|&(x, y)| (x - center.0).abs() >= HALL_WIDTH * 0.5 + half
                        || (y - center.1).abs() >= HALL_WIDTH * 0.5 + half),
                "non-hall home_grid site must not overlap unoccupied 5x5 expansion footprint"
            );
        }
    }

    #[test]
    fn w30_factory_courtyard_pocket_rejected_and_raised_depots_block_exits() {
        let mut data = UnitData::default();
        for kind in [18, 19, 21, 27, 28, 37, 39, 47] {
            data.units.insert(
                kind,
                UnitType {
                    structure: true,
                    ..Default::default()
                },
            );
        }
        let hall = Unit {
            tag: 1,
            kind: 18,
            x: 42.5,
            y: 40.5,
            radius: 2.75,
            health: 1500.0,
            progress: 1.0,
            ..Default::default()
        };
        let mut world = World::default();
        // Reproduce end#04 geometry before Barracks #2 / SupplyDepot seals the Factory south corridor.
        for (tag, kind, x, y, radius) in [
            (1, 18, 42.5, 40.5, 2.75),   // CommandCenter
            (2, 21, 39.5, 44.5, 1.8125), // Barracks #1
            (3, 37, 42.0, 44.0, 1.25),   // BarracksTechLab
            (4, 27, 42.5, 46.5, 1.8125), // Factory
            (5, 39, 45.0, 46.0, 1.25),   // FactoryTechLab
            (6, 28, 37.5, 47.5, 1.8125), // Starport
        ] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    x,
                    y,
                    radius,
                    health: 1000.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        // 1. Placing Barracks #2 at (47.5, 42.5) pinches the 2x2 Factory south corridor -> rejected.
        let prod_sites = home_grid(&hall, &world, &data, Footprint::Production);
        assert!(
            !prod_sites.contains(&(47.5, 42.5)),
            "Barracks at (47.5, 42.5) must not pinch Factory south courtyard to <2 tiles"
        );
        assert!(!prod_sites.is_empty());

        // 2. With Barracks #2 shifted 1 tile south at (47.5, 41.5), a 2-tile east corridor stays open,
        //    and a SupplyDepot at (47.0, 45.0) would seal that corridor -> rejected by home_grid(Supply).
        world.allies.insert(
            7,
            Unit {
                tag: 7,
                kind: 21,
                x: 47.5,
                y: 41.5,
                radius: 1.8125,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let supply_sites = home_grid(&hall, &world, &data, Footprint::Supply);
        assert!(
            !supply_sites.contains(&(47.0, 45.0)),
            "SupplyDepot at (47.0, 45.0) must not seal Factory south courtyard pocket"
        );
        assert!(
            supply_sites.contains(&(51.0, 45.0)),
            "open SupplyDepot placements outside the corridor must remain legal"
        );

        // 3. Raised non-wall SupplyDepot counts as exit blocker, while lowered Depot (47) and
        //    ramp wall Depots (`world.wall.supply`) do not.
        let mut w_exit = World::default();
        w_exit.allies.insert(
            10,
            Unit {
                tag: 10,
                kind: 27,
                x: 20.5,
                y: 20.5,
                radius: 1.8125,
                health: 1250.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let base_count = production_exits(&w_exit, &data)[0].len();
        w_exit.allies.insert(
            11,
            Unit {
                tag: 11,
                kind: 19,
                x: 23.0,
                y: 20.0,
                radius: 1.125,
                health: 400.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        assert!(
            production_exits(&w_exit, &data)[0].len() < base_count,
            "raised interior SupplyDepot must be treated as a production-exit blocker"
        );
        w_exit.wall = Some(crate::world::Wall {
            supply: vec![(23.0, 20.0)],
            production: vec![],
            passage: vec![],
            gap: None,
        });
        assert_eq!(
            production_exits(&w_exit, &data)[0].len(),
            base_count,
            "ramp wall SupplyDepot stays exempt from interior exit blocking"
        );
        w_exit.wall = None;
        w_exit.allies.get_mut(&11).unwrap().kind = 47;
        assert_eq!(
            production_exits(&w_exit, &data)[0].len(),
            base_count,
            "lowered SupplyDepot (47) does not block production exits"
        );
    }

    #[test]
    fn w30_non_zerg_home_grid_skips_creep_and_outer_supply_ring_recovers_blanketed_base() {
        let mut pixels = vec![0u8; 80 * 80];
        // Blanket 100% of HOME_RADIUS=14 around Nexus (40.5, 40.5) in Zerg creep.
        for y in 24..=56 {
            for x in 24..=56 {
                pixels[y * 80 + x] = 1;
            }
        }
        let mut w = World {
            creep_map: crate::world::CreepMap::from_pixels(80, 80, pixels),
            ..Default::default()
        };
        let nexus = Unit {
            tag: 1,
            kind: 59,
            x: 40.5,
            y: 40.5,
            radius: 2.75,
            health: 1000.0,
            progress: 1.0,
            ..Default::default()
        };
        w.allies.insert(1, nexus.clone());
        let data = UnitData::default();

        // 1. Protoss home_grid skips all creep-covered tiles inside HOME_RADIUS=14.
        assert!(
            home_grid(&nexus, &w, &data, Footprint::Supply).is_empty(),
            "Protoss home_grid must skip creep-blanketed tiles"
        );
        // 2. Zerg Hatchery is unaffected by creep.
        let hatch = Unit {
            kind: 86,
            ..nexus.clone()
        };
        assert!(!home_grid(&hatch, &w, &data, Footprint::Production).is_empty());

        // 3. Emergency outer_supply_ring finds safe non-creep sites in 15..=24t around the Nexus.
        let outer = outer_supply_ring(&nexus, &w, &data);
        assert!(
            !outer.is_empty(),
            "outer_supply_ring must offer non-creep emergency sites beyond HOME_RADIUS=14"
        );
        assert!(
            outer.iter().all(|&(x, y)| {
                let d = (x - nexus.x).hypot(y - nexus.y);
                d > HOME_RADIUS as f32 && d <= 24.0 && !w.on_creep(x, y)
            }),
            "every outer_supply_ring site must lie in (14, 24] and off creep"
        );
    }

    #[test]
    fn w35_cardinal_creep_playable_bounds_wall_and_addon_pad_exclusion() {
        // 1. Full 9-cell 3x3 creep detection catches cardinal edge cells (0, +-1) & (+-1, 0)
        //    that the legacy 5-point corner+center check missed.
        let mut pixels = vec![0u8; 64 * 64];
        // Creep on a single cardinal north-edge cell (30, 31) of 3x3 centered at (30.5, 30.5).
        pixels[31 * 64 + 30] = 1;
        let w_creep = World {
            creep_map: crate::world::CreepMap::from_pixels(64, 64, pixels),
            ..Default::default()
        };
        assert!(
            footprint_on_creep(&w_creep, (30.5, 30.5), 1.5),
            "3x3 footprint must detect creep on cardinal north edge (30, 31)"
        );
        assert!(
            !footprint_on_creep(&w_creep, (30.5, 29.5), 1.5),
            "3x3 footprint one tile south (y in 28..=30) must stay clear of (30, 31)"
        );

        // 2. Playable build bounds reject 3x3 sites touching the 1-tile unbuildable playable border
        //    (e.g. y=12.5 on playable y0=11 or y=151.5 on playable y1=153 -> SC2 code 41 rejects),
        //    while allowing sites 1 tile further inward (y=13.5 and y=150.5).
        let w_bounds = World {
            playable: Some(((15, 11), (141, 153))),
            ..Default::default()
        };
        assert!(!w_bounds.within_playable_build_bounds((118.5, 12.5), 1.5));
        assert!(!w_bounds.within_playable_build_bounds((121.5, 12.5), 1.5));
        assert!(!w_bounds.within_playable_build_bounds((34.5, 151.5), 1.5));
        assert!(!w_bounds.within_playable_build_bounds((35.5, 151.5), 1.5));
        assert!(w_bounds.within_playable_build_bounds((118.5, 13.5), 1.5));
        assert!(w_bounds.within_playable_build_bounds((34.5, 150.5), 1.5));
        assert!(w_bounds.within_playable_build_bounds((20.5, 135.5), 1.5));
        assert!(w_bounds.within_playable_build_bounds((135.5, 28.5), 1.5));

        let cc = Unit {
            tag: 1,
            kind: 18,
            x: 123.5,
            y: 24.5,
            radius: 2.75,
            health: 1500.0,
            progress: 1.0,
            ..Default::default()
        };
        let sites = home_grid(&cc, &w_bounds, &UnitData::default(), Footprint::Production);
        assert!(
            !sites.contains(&(118.5, 12.5)) && !sites.contains(&(121.5, 12.5)),
            "home_grid must exclude 3x3 sites overhanging playable y0=11 border"
        );
        assert!(
            sites.contains(&(118.5, 13.5)),
            "home_grid must keep legal 3x3 site one tile inside playable border"
        );

        // 3. Wall::prefer skips creep-touched non-Zerg wall slots.
        let mut wall_sites = vec![(20.5, 20.5)];
        let mut w_wall = w_creep.clone();
        w_wall.wall = Some(crate::world::Wall {
            supply: vec![(30.0, 31.0)],
            production: vec![(30.5, 30.5)],
            gap: None,
            passage: vec![],
        });
        w_wall
            .wall
            .as_ref()
            .unwrap()
            .prefer(&w_wall, 21, &mut wall_sites);
        assert_eq!(
            wall_sites,
            vec![(20.5, 20.5)],
            "wall.prefer must not prepend a Barracks wall slot touching creep"
        );

        // 4. filter_addon_pad_sites rejects Terran sites whose southeast 2x2 addon_pad hits creep
        //    or playable borders (strictly for Required, preferred when clean sites exist for Prefer).
        let mut creep_pad_px = vec![0u8; 64 * 64];
        // Site (20.5, 20.5) has addon_pad (23.0, 20.0) covering x in {22,23}, y in {19,20}.
        creep_pad_px[20 * 64 + 23] = 1;
        let w_pad = World {
            creep_map: crate::world::CreepMap::from_pixels(64, 64, creep_pad_px),
            playable: Some(((10, 10), (50, 50))),
            ..Default::default()
        };
        let mut req_sites = vec![(20.5, 20.5), (46.5, 20.5), (30.5, 30.5)];
        filter_addon_pad_sites(&w_pad, AddonSpace::Required, &mut req_sites);
        // (20.5, 20.5) addon_pad touches creep; (46.5, 20.5) addon_pad (49.0, 20.0) hits x1=50 border.
        assert_eq!(req_sites, vec![(30.5, 30.5)]);

        let mut pref_only_dirty = vec![(20.5, 20.5)];
        filter_addon_pad_sites(&w_pad, AddonSpace::Prefer, &mut pref_only_dirty);
        assert_eq!(
            pref_only_dirty,
            vec![(20.5, 20.5)],
            "Prefer preserves fallback when every candidate addon pad is obstructed"
        );
    }

    #[test]
    fn w36_main_exit_corridor_check_prevents_sealing_main_base_from_ramp() {
        // Reproduce end#03 IncorporealAIE main-base self-wall-in geometry:
        // OrbitalCommand at (28.5, 24.5), west ramp passage around (16.5, 24.5),
        // north cliff at y >= 33, south cliff at y <= 15, and a building chain
        // (Ebay + Factory + Barracks + Barracks + Ebay) leaving ONLY the 3-tile north
        // corridor y=30..32 open. Placing a 3x3 Barracks at (17.5, 31.5) seals the last
        // 2x2-wide route from OrbitalCommand/Factory/Barracks to the main ramp and MUST
        // be rejected by home_grid, while an open site behind the CC remains legal.
        let mut pathable = vec![0u8; 64 * 64];
        for y in 16..33usize {
            for x in 10..42usize {
                pathable[y * 64 + x] = 1;
            }
        }
        let map =
            crate::world::MapInfo::from_test_grids(64, 64, pathable, None, vec![(28.5, 24.5)]);
        let mut data = UnitData::default();
        for (kind, structure) in [(132, true), (21, true), (27, true), (22, true), (29, true)] {
            data.units.insert(
                kind,
                UnitType {
                    structure,
                    ..Default::default()
                },
            );
        }
        let bld = |tag: u64, kind: u32, x: f32, y: f32, radius: f32| Unit {
            tag,
            kind,
            x,
            y,
            radius,
            health: 1000.0,
            progress: 1.0,
            ..Default::default()
        };
        let hall = bld(1, 132, 28.5, 24.5, 2.75);
        let mut w = World {
            wall: Some(crate::world::Wall {
                supply: vec![(16.0, 24.0), (16.0, 26.0)],
                production: vec![(13.5, 22.5)],
                gap: None,
                passage: vec![(14.5, 24.5), (15.5, 24.5), (16.5, 24.5), (17.5, 24.5)],
            }),
            map_info: Some(std::sync::Arc::new(map)),
            ..Default::default()
        };
        w.allies.insert(1, hall.clone());
        // Vertical chain from south cliff (Armory at y=16.5) up to y=29.5
        // (3x3 footprint radius 1.8125 -> half 1.5).
        w.allies.insert(7, bld(7, 29, 19.5, 16.5, 1.8125));
        w.allies.insert(2, bld(2, 22, 16.5, 19.5, 1.8125));
        w.allies.insert(3, bld(3, 21, 19.5, 20.5, 1.8125));
        w.allies.insert(4, bld(4, 21, 22.5, 22.5, 1.8125));
        w.allies.insert(5, bld(5, 27, 22.5, 25.5, 1.8125));
        w.allies.insert(6, bld(6, 22, 20.5, 28.5, 1.8125));

        let sites = home_grid(&hall, &w, &data, Footprint::Production);
        assert!(
            !sites.contains(&(17.5, 31.5)),
            "3x3 Barracks at (17.5, 31.5) must be rejected because it seals the last 2x2 ramp exit"
        );
        assert!(
            sites.contains(&(35.5, 28.5)),
            "open 3x3 production site on the spacious side of the main base must remain legal"
        );
    }
}
