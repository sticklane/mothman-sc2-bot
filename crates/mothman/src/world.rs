//! Per-frame state and static map and unit data from SC2 raw API responses.

mod route;
mod wire;

pub(crate) mod recall {
    pub const NEXUS_RECALL: u32 = 3757;
    pub const RADIUS: f32 = 2.5;
    pub const WINDUP: u32 = 68;
    pub const RELEASE: u32 = 108;
    pub const COOLDOWN: u32 = 2912;
}

use crate::actions::{ActionError, ActionResult, Target};
pub use crate::ids::ValidatedTarget as OrderTarget;
use prost::Message;
use std::collections::{HashMap, VecDeque};
use std::fmt;

const VISIBLE: i32 = 1;
const HIDDEN: i32 = 3;
const SELF: i32 = 1;
const NEUTRAL: i32 = 3;
const ENEMY: i32 = 4;
const STRUCTURE: i32 = 8;

#[derive(Debug)]
pub enum DecodeError {
    Protobuf(prost::DecodeError),
    Missing(&'static str),
    InvalidPathing,
}

impl fmt::Display for DecodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Protobuf(err) => write!(f, "SC2 protobuf decode failed: {err}"),
            Self::Missing(field) => write!(f, "SC2 response is missing {field}"),
            Self::InvalidPathing => write!(f, "SC2 map has an invalid pathing image"),
        }
    }
}

impl std::error::Error for DecodeError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Protobuf(err) => Some(err),
            _ => None,
        }
    }
}

impl From<prost::DecodeError> for DecodeError {
    fn from(err: prost::DecodeError) -> Self {
        Self::Protobuf(err)
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Order {
    pub ability: u32,
    pub target: OrderTarget,
}

impl Order {
    pub const fn none(ability: u32) -> Self {
        Self {
            ability,
            target: OrderTarget::None,
        }
    }

    pub const fn unit(ability: u32, tag: u64) -> Self {
        Self {
            ability,
            target: OrderTarget::from_unit_raw(tag),
        }
    }

    pub const fn unit_tag(ability: u32, tag: crate::ids::UnitTag) -> Self {
        Self {
            ability,
            target: OrderTarget::Unit(tag),
        }
    }

    pub fn point(ability: u32, x: f32, y: f32) -> Self {
        Self {
            ability,
            target: OrderTarget::from_point_raw(x, y),
        }
    }

    pub fn at_point(ability: u32, pt: (f32, f32)) -> Self {
        Self::point(ability, pt.0, pt.1)
    }

    pub fn from_target(ability: u32, target: Target) -> Self {
        Self {
            ability,
            target: OrderTarget::try_from(target).unwrap_or(OrderTarget::None),
        }
    }

    pub const fn ability_id(self) -> Option<crate::ids::AbilityId> {
        crate::ids::AbilityId::new(self.ability)
    }

    pub const fn to_target(self) -> Target {
        match self.target {
            OrderTarget::None => Target::None,
            OrderTarget::Point(p) => Target::Point { x: p.x(), y: p.y() },
            OrderTarget::Unit(tag) => Target::Unit(tag.raw()),
        }
    }

    pub const fn unit_target(self) -> Option<crate::ids::UnitTag> {
        self.target.unit_tag()
    }

    pub const fn target_tag(self) -> Option<u64> {
        self.target.unit_raw()
    }

    pub const fn point_target(self) -> Option<crate::ids::FinitePoint> {
        self.target.point()
    }

    pub const fn point_xy(self) -> Option<(f32, f32)> {
        self.target.point_xy()
    }

    pub const fn targets_unit(self, tag: u64) -> bool {
        self.target.targets_unit(tag)
    }
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Unit {
    pub tag: u64,
    pub kind: u32,
    pub x: f32,
    pub y: f32,
    pub z: f32,
    pub facing: f32,
    pub radius: f32,
    pub health: f32,
    pub health_max: f32,
    pub shield: f32,
    pub shield_max: f32,
    pub energy: f32,
    pub energy_max: f32,
    pub progress: f32,
    pub cooldown: f32,
    pub powered: bool,
    pub flying: bool,
    pub is_burrowed: bool,
    pub add_on_tag: u64,
    pub engaged_target_tag: u64,
    pub hallucination: bool,
    pub is_active: bool,
    pub cloak: u32,
    pub attack_upgrade_level: i32,
    pub armor_upgrade_level: i32,
    pub shield_upgrade_level: i32,
    pub cargo_space_taken: i32,
    pub cargo_space_max: i32,
    pub buffs: Vec<u32>,
    /// SC2 reports at most one timer for the whole unit. Zero can mean unavailable.
    pub buff_remaining: Option<u32>,
    /// Per-observation query. A missing response is distinct from no ready abilities.
    pub ready: Option<Vec<u32>>,
    pub mineral_contents: i32,
    pub vespene_contents: i32,
    pub assigned_harvesters: i32,
    pub ideal_harvesters: i32,
    /// Fraction complete for the first queued order, when reported by SC2.
    pub order_progress: f32,
    pub orders: Vec<Order>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Effect {
    pub id: u32,
    pub positions: Vec<(f32, f32)>,
    pub owner: u32,
    pub alliance: u32,
    pub radius: f32,
}

#[derive(Debug, Clone, Default)]
pub struct PlacementFailures {
    blocked: Vec<FailedSite>,
    approaches: VecDeque<FailedApproach>,
}

#[derive(Debug, Clone)]
struct FailedApproach {
    tick: u32,
    builder: u64,
    ability: u32,
    point: (f32, f32),
    repeated: bool,
}

const SITE_RETRY_LOOPS: u32 = 224;
const REPEAT_SITE_BLACKLIST_LOOPS: u32 = 672;
const REPEAT_SITE_RADIUS: f32 = 2.0;
const APPROACH_HISTORY_LIMIT: usize = 64;
// Adjacent centers can feed the same short construction approach.
const APPROACH_RADIUS: f32 = 2.5;

fn nearby_approach(a: (f32, f32), b: (f32, f32)) -> bool {
    (a.0 - b.0).hypot(a.1 - b.1) <= APPROACH_RADIUS
}

#[derive(Debug, Clone)]
struct FailedSite {
    tick: u32,
    ability: u32,
    point: (f32, f32),
    delayed: bool,
    repeated: bool,
}

/// Apply a recent refusal from this ability to a candidate build center.
pub fn reject_placement(
    delayed: bool,
    center_allowed: bool,
    same_center: bool,
    overlaps: bool,
) -> bool {
    same_center || (delayed && center_allowed && overlaps)
}

impl PlacementFailures {
    pub fn advance(&mut self, world: &World) {
        // A passing blocker can clear during the retry interval. If a grounded
        // ally still covers the rejected center, wait until it actually moves.
        for path in &mut self.approaches {
            path.repeated &= world.tick.saturating_sub(path.tick) < SITE_RETRY_LOOPS;
        }
        self.blocked.retain(|site| {
            let ttl = if site.repeated {
                REPEAT_SITE_BLACKLIST_LOOPS
            } else {
                SITE_RETRY_LOOPS
            };
            world.tick.saturating_sub(site.tick) < ttl
                || (site.delayed
                    && world.allies.values().any(|unit| {
                        !unit.flying
                            && unit.health > 0.
                            && !world.dead_units.contains(&unit.tag)
                            && (unit.x - site.point.0).hypot(unit.y - site.point.1) < unit.radius
                    }))
        });
    }

    pub fn record(&mut self, tick: u32, ability: u32, point: (f32, f32), result: ActionResult) {
        self.remember(
            FailedSite {
                tick,
                ability,
                point,
                delayed: false,
                repeated: false,
            },
            result,
        );
    }

    pub fn record_deferred(
        &mut self,
        tick: u32,
        ability: u32,
        point: (f32, f32),
        result: ActionResult,
    ) -> bool {
        self.remember(
            FailedSite {
                tick,
                ability,
                point,
                delayed: true,
                repeated: false,
            },
            result,
        )
    }

    fn remember(&mut self, mut site: FailedSite, result: ActionResult) -> bool {
        // A busy worker or a resource error says nothing about this site.
        if result.placement_error() {
            // Repeated placement failures within 2.0t escalate to a 30s (672-loop) radius blacklist
            // so permanently blocked tiles (e.g. rocks/debris/burrowed units) never stall placement.
            let repeat = self.blocked.iter().any(|prev| {
                prev.ability == site.ability
                    && (prev.point.0 - site.point.0).hypot(prev.point.1 - site.point.1)
                        <= REPEAT_SITE_RADIUS
                    && site.tick.saturating_sub(prev.tick) < REPEAT_SITE_BLACKLIST_LOOPS
            });
            site.repeated = repeat;
            self.blocked.push(site);
            return true;
        }
        false
    }

    /// A single route refusal can be specific to its builder. An independent
    /// retry dispatched soon after that refusal can implicate the local approach.
    pub fn failed_approach(
        &mut self,
        tick: u32,
        sent: u32,
        builder: u64,
        ability: u32,
        point: (f32, f32),
    ) {
        let repeated = self.approaches.iter().any(|last| {
            last.ability == ability
                && nearby_approach(last.point, point)
                && last.builder != builder
                && sent
                    .checked_sub(last.tick)
                    .is_some_and(|age| age < SITE_RETRY_LOOPS)
        });
        if self.approaches.len() == APPROACH_HISTORY_LIMIT {
            self.approaches.pop_front();
        }
        self.approaches.push_back(FailedApproach {
            tick,
            builder,
            ability,
            point,
            repeated,
        });
    }

    pub(crate) fn rejected(&self, ability: u32, point: (f32, f32)) -> bool {
        self.blocked.iter().any(|s| {
            s.ability == ability
                && (s.point == point
                    || (s.repeated
                        && (s.point.0 - point.0).hypot(s.point.1 - point.1) <= REPEAT_SITE_RADIUS))
        })
    }

    pub fn exclude(&self, ability: u32, sites: &mut Vec<(f32, f32)>) {
        sites.retain(|p| !self.rejected(ability, *p));
        // Keep the original pad available if no alternative is legal.
        if self
            .approaches
            .iter()
            .any(|path| path.repeated && path.ability == ability)
        {
            sites.sort_by_cached_key(|&p| self.approach_deferred(ability, p));
        }
    }

    /// Exclude any warp-in tile within `1.8t` of a recent placement failure from ANY
    /// Protoss Warp Gate ability (`1413..=1419`) so a failed Stalker/Zealot/Sentry warp
    /// tile is immediately avoided by all other Warp Gate unit types too.
    pub fn exclude_warp_in(&self, sites: &mut Vec<(f32, f32)>) {
        const WARP_FAIL_RADIUS: f32 = 1.8;
        sites.retain(|&(x, y)| {
            !self.blocked.iter().any(|s| {
                matches!(s.ability, 1413..=1419)
                    && (s.point.0 - x).hypot(s.point.1 - y) <= WARP_FAIL_RADIUS
            })
        });
    }

    /// Rank a recently failed approach after alternatives. Keep placement
    /// legality separate so callers can still use it if alternatives fail.
    pub fn approach_deferred(&self, ability: u32, point: (f32, f32)) -> bool {
        self.approaches.iter().any(|path| {
            path.repeated && path.ability == ability && nearby_approach(path.point, point)
        })
    }

    /// A refusal at arrival can contradict a fresh placement query. Only in
    /// that case is an overlapping "legal" footprint also unreliable. If
    /// the query sees the obstacle, keep its legal alternatives on this line.
    pub fn filter_placements(
        &self,
        ability: u32,
        points: &[(f32, f32)],
        legal: &mut [bool],
        width: f32,
    ) {
        // Snapshot query answers before applying any refusal. A second
        // conflicting footprint may overlap the first.
        let failed: Vec<_> = self
            .blocked
            .iter()
            .filter(|s| s.ability == ability)
            .map(|site| {
                let allowed = points
                    .iter()
                    .zip(legal.iter())
                    .any(|(p, &ok)| ok && *p == site.point);
                (site, allowed)
            })
            .collect();
        for (site, allowed) in failed {
            let (x, y) = site.point;
            for (&(u, v), ok) in points.iter().zip(legal.iter_mut()) {
                let overlaps = (x - u).abs() < width && (y - v).abs() < width;
                *ok &= !reject_placement(site.delayed, allowed, (x, y) == (u, v), overlaps);
            }
        }
    }
}

impl World {
    /// Resolve the build site at dispatch. A neutral geyser has a fixed
    /// center even when a later observation no longer includes its tag.
    pub fn placement_point(&self, target: Target) -> Option<(f32, f32)> {
        match target {
            Target::Point { x, y } => Some((x, y)),
            Target::Unit(tag) => self
                .neutral
                .get(&tag)
                .filter(|u| {
                    u.tag == tag && u.vespene_contents > 0 && u.x.is_finite() && u.y.is_finite()
                })
                .map(|u| (u.x, u.y)),
            Target::None => None,
        }
    }

    pub fn in_defender_zone(&self, unit: &Unit) -> bool {
        !unit.flying
            && self.effects.iter().any(|effect| {
                effect.enemy_liberator_radius().is_some_and(|radius| {
                    effect
                        .positions
                        .iter()
                        .any(|&(x, y)| (unit.x - x).hypot(unit.y - y) < radius + unit.radius)
                })
            })
    }
}

impl Effect {
    /// Match the in-game effect radius, using the real tactical danger radius as a floor
    /// because SC2 Base75689 reports marker/dot radii (e.g. 0.5t for NukePersistent,
    /// CorrosiveBile, and LurkerSpines) rather than the full blast/danger zone.
    pub fn ground_hazard_radius(&self) -> Option<f64> {
        let friendly = matches!(self.alliance, 1 | 2);
        let floor = match self.id {
            1 => 2.0,                    // Psionic Storm (1.5t + margin)
            7 => 8.0,                    // Tactical Nuke (8.0t SC2 blast; data.pb dot is 0.5t!)
            8 | 9 if !friendly => 5.0,   // Liberator Defender Zone Setup & Active
            10 | 12 if !friendly => 2.0, // Blinding Cloud or Lurker Spines
            11 => 1.5,                   // Corrosive Bile (0.5t dot -> 1.5t blast)
            _ => return None,
        };
        Some(f64::from(self.radius).max(floor))
    }

    pub fn enemy_liberator_radius(&self) -> Option<f32> {
        match self.id {
            8 | 9 => self.ground_hazard_radius().map(|r| r as f32),
            _ => None,
        }
    }
}

/// Score counters supplied by SC2 for the observation's player perspective.
/// The API reports killed unit value, without a kill count.
#[derive(Debug, Clone, Default, PartialEq, serde::Serialize)]
pub struct PlayerScore {
    pub player_id: Option<u32>,
    pub score_type: Option<i32>,
    pub total: Option<i32>,
    pub killed_value_units: Option<f32>,
    pub killed_value_structures: Option<f32>,
    pub collected_minerals: Option<f32>,
    pub collected_vespene: Option<f32>,
    pub killed_minerals: Option<CategoryScore>,
    pub killed_vespene: Option<CategoryScore>,
    pub lost_minerals: Option<CategoryScore>,
    pub lost_vespene: Option<CategoryScore>,
    pub friendly_fire_minerals: Option<CategoryScore>,
    pub friendly_fire_vespene: Option<CategoryScore>,
    pub total_damage_dealt: Option<VitalScore>,
    pub total_damage_taken: Option<VitalScore>,
    pub total_healed: Option<VitalScore>,
}

#[derive(Debug, Clone, Default, PartialEq, serde::Serialize)]
pub struct CategoryScore {
    pub none: Option<f32>,
    pub army: Option<f32>,
    pub economy: Option<f32>,
    pub technology: Option<f32>,
    pub upgrade: Option<f32>,
}

impl From<wire::CategoryScore> for CategoryScore {
    fn from(score: wire::CategoryScore) -> Self {
        Self {
            none: score.none,
            army: score.army,
            economy: score.economy,
            technology: score.technology,
            upgrade: score.upgrade,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, serde::Serialize)]
pub struct VitalScore {
    pub life: Option<f32>,
    pub shields: Option<f32>,
    pub energy: Option<f32>,
}

impl From<wire::VitalScore> for VitalScore {
    fn from(score: wire::VitalScore) -> Self {
        Self {
            life: score.life,
            shields: score.shields,
            energy: score.energy,
        }
    }
}

impl PlayerScore {
    fn from_wire(score: wire::Score, player_id: u32) -> Self {
        let details = score.details.unwrap_or_default();
        Self {
            player_id: (player_id != 0).then_some(player_id),
            score_type: score.score_type,
            total: score.total,
            killed_value_units: details.killed_value_units,
            killed_value_structures: details.killed_value_structures,
            collected_minerals: details.collected_minerals,
            collected_vespene: details.collected_vespene,
            killed_minerals: details.killed_minerals.map(Into::into),
            killed_vespene: details.killed_vespene.map(Into::into),
            lost_minerals: details.lost_minerals.map(Into::into),
            lost_vespene: details.lost_vespene.map(Into::into),
            friendly_fire_minerals: details.friendly_fire_minerals.map(Into::into),
            friendly_fire_vespene: details.friendly_fire_vespene.map(Into::into),
            total_damage_dealt: details.total_damage_dealt.map(Into::into),
            total_damage_taken: details.total_damage_taken.map(Into::into),
            total_healed: details.total_healed.map(Into::into),
        }
    }
}

#[derive(Clone, Debug, PartialEq, serde::Serialize)]
pub struct Wall {
    pub supply: Vec<(f32, f32)>,
    pub production: Vec<(f32, f32)>,
    pub gap: Option<(f32, f32)>,
    /// Walkable tile centers through the open door, from outside to inside.
    pub passage: Vec<(f32, f32)>,
}

#[derive(Debug, Clone, Default)]
pub struct World {
    pub wall: Option<Wall>,
    pub tick: u32,
    pub minerals: u32,
    pub vespene: u32,
    pub food_cap: u32,
    pub food_used: u32,
    pub allies: HashMap<u64, Unit>,
    /// Only our own transports report their passengers.
    pub passengers: HashMap<u64, Vec<u64>>,
    pub enemies: HashMap<u64, Unit>,
    /// Undetected cloaked/burrowed enemy shimmers (`display_type == 3`, `health == 0`).
    /// Kept separate from `enemies` so combat targeting never attacks untargetable units.
    pub hidden_enemies: HashMap<u64, Unit>,
    pub neutral: HashMap<u64, Unit>,
    pub effects: Vec<Effect>,
    pub upgrades: Vec<u32>,
    pub dead_units: Vec<u64>,
    pub action_errors: Vec<ActionError>,
    /// Dispatch can reject a location even after a successful placement query.
    pub placement_failures: PlacementFailures,
    pub score: Option<PlayerScore>,
    pub visibility_map: Option<VisibilityMap>,
    pub creep_map: Option<CreepMap>,
    /// Static playable map rectangle `((x0, y0), (x1, y1))` from `MapInfo::playable`,
    /// when attached by the runtime loop. Used to keep structure footprints strictly inside
    /// SC2's 1-tile buildable playable border where placement queries can disagree with
    /// immediate `RequestAction` validation (`CantBuildLocationInvalid = 41`).
    pub playable: Option<((u32, u32), (u32, u32))>,
    /// Shared static map geometry (pathing grid / cliffs) attached once by the runtime loop
    /// so main-base building placement can preserve a 2x2-wide passable exit corridor to the
    /// main ramp without ever walling in ground armies.
    pub map_info: Option<std::sync::Arc<MapInfo>>,
}

impl World {
    /// SC2 player visibility at the cell containing this world point.
    /// Values are 0 (unseen), 1 (fog), and 2 (currently visible).
    pub fn visibility(&self, x: f32, y: f32) -> Option<u8> {
        self.visibility_map.as_ref()?.at(x, y)
    }

    /// True if SC2 reports Zerg creep at the cell containing this world point.
    pub fn on_creep(&self, x: f32, y: f32) -> bool {
        self.creep_map.as_ref().is_some_and(|map| map.at(x, y))
    }

    /// True if ANY integer tile covered by the square footprint `[x - half, x + half) x
    /// [y - half, y + half)` reports Zerg creep (all 9 cells for 3x3 including cardinal edges,
    /// all 4 cells for 2x2). Clamps iteration strictly to the map grid so negative, huge,
    /// or out-of-bounds coordinates never wrap or panic.
    pub fn footprint_on_creep(&self, center: (f32, f32), half: f32) -> bool {
        self.creep_map
            .as_ref()
            .is_some_and(|map| map.footprint_on_creep(center, half))
    }

    /// True if the square footprint `[x - half, x + half] x [y - half, y + half]` stays
    /// strictly inside SC2's 1-tile buildable playable-area margin when `self.playable` is set.
    /// Returns `true` when `self.playable` is `None` (offline fixtures/unit tests).
    pub fn within_playable_build_bounds(&self, center: (f32, f32), half: f32) -> bool {
        within_playable_build_bounds_rect(self.playable, center, half)
    }

    /// Decode an outer SC2 Response. Only units controlled by `owner` enter
    /// allies. Enemies must have current visual contact and a world position.
    pub fn decode(bytes: &[u8], owner: u32) -> Result<Self, DecodeError> {
        let response = wire::Response::decode(bytes)?
            .observation
            .ok_or(DecodeError::Missing("observation"))?;
        let observation = response
            .observation
            .ok_or(DecodeError::Missing("observation"))?;
        let raw = observation
            .raw
            .ok_or(DecodeError::Missing("raw observation"))?;
        let player = observation.player.unwrap_or_default();
        let owner = if owner == 0 { player.player_id } else { owner };
        let (visibility_map, creep_map) = match raw.map_state {
            Some(state) => (
                state.visibility.and_then(VisibilityMap::from_wire),
                state.creep.and_then(CreepMap::from_wire),
            ),
            None => (None, None),
        };
        let mut world = Self {
            tick: observation.tick,
            minerals: player.minerals,
            vespene: player.vespene,
            food_cap: player.food_cap,
            food_used: player.food_used,
            score: observation
                .score
                .map(|score| PlayerScore::from_wire(score, player.player_id)),
            visibility_map,
            creep_map,
            effects: raw
                .effects
                .into_iter()
                .map(|effect| Effect {
                    id: effect.id,
                    positions: effect.positions.into_iter().map(wire::Point::xy).collect(),
                    owner: effect.owner.max(0) as u32,
                    alliance: effect.alliance,
                    radius: effect.radius,
                })
                .collect(),
            upgrades: raw.player.map_or_else(Vec::new, |p| p.upgrades),
            dead_units: raw.event.map_or_else(Vec::new, |event| event.dead_units),
            action_errors: response
                .action_errors
                .into_iter()
                .map(|error| ActionError {
                    unit_tag: error.unit_tag,
                    ability: error.ability,
                    result: error.result.map(ActionResult),
                })
                .collect(),
            ..Self::default()
        };
        for raw_unit in raw.units {
            let units = if raw_unit.alliance == NEUTRAL {
                &mut world.neutral
            } else if owner == 0 && raw_unit.alliance == SELF
                || owner != 0 && raw_unit.owner as u32 == owner
            {
                if !raw_unit.passengers.is_empty() {
                    world.passengers.insert(
                        raw_unit.tag,
                        raw_unit.passengers.iter().map(|p| p.tag).collect(),
                    );
                }
                &mut world.allies
            } else if raw_unit.alliance == ENEMY
                && raw_unit.display_type == VISIBLE
                && !raw_unit.blip
            {
                &mut world.enemies
            } else if raw_unit.alliance == ENEMY
                && raw_unit.display_type == HIDDEN
                && !raw_unit.blip
                && (raw_unit.cloak == 1 || raw_unit.is_burrowed)
            {
                &mut world.hidden_enemies
            } else {
                continue;
            };
            if let Some(unit) = Unit::from_wire(raw_unit) {
                units.insert(unit.tag, unit);
            }
        }
        Ok(world)
    }
}

/// The byte-per-cell visibility image supplied with this player observation.
#[derive(Debug, Clone)]
pub struct VisibilityMap {
    width: usize,
    height: usize,
    pixels: Vec<u8>,
}

impl VisibilityMap {
    /// Construct a validated byte-per-cell visibility map (`0` = hidden, `1` = fogged, `2` = visible).
    pub fn from_pixels(width: usize, height: usize, pixels: Vec<u8>) -> Option<Self> {
        if width == 0
            || height == 0
            || width.checked_mul(height)? != pixels.len()
            || pixels.iter().any(|&value| value > 2)
        {
            return None;
        }
        Some(Self {
            width,
            height,
            pixels,
        })
    }

    fn from_wire(image: wire::Image) -> Option<Self> {
        let size = image.size?;
        let width = usize::try_from(size.width).ok()?;
        let height = usize::try_from(size.height).ok()?;
        if image.bits_per_pixel != 8 {
            return None;
        }
        Self::from_pixels(width, height, image.pixels)
    }

    fn at(&self, x: f32, y: f32) -> Option<u8> {
        if !x.is_finite() || !y.is_finite() || x < 0.0 || y < 0.0 {
            return None;
        }
        let (x, y) = (x.floor() as usize, y.floor() as usize);
        if x >= self.width || y >= self.height {
            return None;
        }
        // The raw image rows follow increasing SC2 world y.
        Some(self.pixels[y * self.width + x])
    }
}

/// The 1-bit or 8-bit creep image supplied with this player observation.
#[derive(Debug, Clone)]
pub struct CreepMap {
    width: usize,
    height: usize,
    packed: bool,
    pixels: Vec<u8>,
}

impl CreepMap {
    /// Construct a validated 8-bit creep map (`0` = no creep, non-zero = creep).
    pub fn from_pixels(width: usize, height: usize, pixels: Vec<u8>) -> Option<Self> {
        if width == 0 || height == 0 || width.checked_mul(height)? != pixels.len() {
            return None;
        }
        Some(Self {
            width,
            height,
            packed: false,
            pixels,
        })
    }

    fn from_wire(image: wire::Image) -> Option<Self> {
        let size = image.size?;
        let width = usize::try_from(size.width).ok()?;
        let height = usize::try_from(size.height).ok()?;
        if width == 0 || height == 0 {
            return None;
        }
        let count = width.checked_mul(height)?;
        let (packed, expected) = match image.bits_per_pixel {
            1 => (true, count.div_ceil(8)),
            8 => (false, count),
            _ => return None,
        };
        if image.pixels.len() != expected {
            return None;
        }
        Some(Self {
            width,
            height,
            packed,
            pixels: image.pixels,
        })
    }

    fn at_cell(&self, x: usize, y: usize) -> bool {
        if x >= self.width || y >= self.height {
            return false;
        }
        // Raw map_state rows follow increasing SC2 world y; 1-bit images are MSB-first.
        let index = y * self.width + x;
        if self.packed {
            let bit = 7 - (index % 8);
            self.pixels[index / 8] & (1 << bit) != 0
        } else {
            self.pixels[index] != 0
        }
    }

    fn at(&self, x: f32, y: f32) -> bool {
        if !x.is_finite() || !y.is_finite() || x < 0.0 || y < 0.0 {
            return false;
        }
        self.at_cell(x.floor() as usize, y.floor() as usize)
    }

    /// True if ANY integer tile covered by the square footprint `[x - half, x + half) x
    /// [y - half, y + half)` reports Zerg creep. Clamps iteration strictly to `[0, width-1] x
    /// [0, height-1]` so negative, huge, or out-of-bounds coordinates never wrap or panic.
    pub fn footprint_on_creep(&self, (x, y): (f32, f32), half: f32) -> bool {
        if !x.is_finite()
            || !y.is_finite()
            || !half.is_finite()
            || half <= 0.0
            || self.width == 0
            || self.height == 0
        {
            return false;
        }
        let max_tx = (self.width - 1).min(i32::MAX as usize) as i32;
        let max_ty = (self.height - 1).min(i32::MAX as usize) as i32;
        let lo_x = (x - half).floor();
        let hi_x = (x + half - 1e-4).floor();
        let lo_y = (y - half).floor();
        let hi_y = (y + half - 1e-4).floor();
        if hi_x < 0.0 || hi_y < 0.0 || lo_x > max_tx as f32 || lo_y > max_ty as f32 {
            return false;
        }
        let x_min = (lo_x.max(0.0) as i32).min(max_tx);
        let x_max = (hi_x.min(max_tx as f32) as i32).max(0);
        let y_min = (lo_y.max(0.0) as i32).min(max_ty);
        let y_max = (hi_y.min(max_ty as f32) as i32).max(0);
        for ty in y_min..=y_max {
            for tx in x_min..=x_max {
                if self.at_cell(tx as usize, ty as usize) {
                    return true;
                }
            }
        }
        false
    }
}

/// True if the square footprint `[x - half, x + half] x [y - half, y + half]` stays
/// strictly inside SC2's 1-tile buildable playable-area margin when `playable` is `Some`.
/// Returns `true` when `playable` is `None` (offline fixtures/unit tests).
pub fn within_playable_build_bounds_rect(
    playable: Option<((u32, u32), (u32, u32))>,
    (x, y): (f32, f32),
    half: f32,
) -> bool {
    if !x.is_finite() || !y.is_finite() || !half.is_finite() || half < 0.0 {
        return false;
    }
    let Some(((x0, y0), (x1, y1))) = playable else {
        return true;
    };
    let min_x = x0 as f32 + 1.0;
    let min_y = y0 as f32 + 1.0;
    let max_x = x1 as f32 - 1.0;
    let max_y = y1 as f32 - 1.0;
    x - half >= min_x && x + half <= max_x && y - half >= min_y && y + half <= max_y
}

impl Unit {
    /// Test the mobile unit's collision disk against a square footprint.
    pub fn overlaps_square(&self, center: (f32, f32), half: f32) -> bool {
        let dx = ((self.x - center.0).abs() - half).max(0.);
        let dy = ((self.y - center.1).abs() - half).max(0.);
        dx.hypot(dy) < self.radius.max(0.01)
    }

    /// Contaminate pauses production and research until the buff disappears.
    /// Existing orders and completed prerequisites still count.
    pub fn contaminated(&self) -> bool {
        const CONTAMINATED: u32 = 36;
        self.buffs.contains(&CONTAMINATED)
    }

    /// Phoenix lifts can leave stale attack orders and a ground movement flag.
    /// The observed buff, including its removal, determines command availability.
    pub fn lifted(&self) -> bool {
        const GRAVITON_BEAM: u32 = 5;
        self.buffs.contains(&GRAVITON_BEAM)
    }

    fn from_wire(unit: wire::Unit) -> Option<Self> {
        let (x, y, z) = unit.pos?.xyz();
        Some(Self {
            tag: unit.tag,
            kind: unit.kind,
            x,
            y,
            z,
            facing: unit.facing,
            radius: unit.radius,
            health: unit.health,
            health_max: unit.health_max,
            shield: unit.shield,
            shield_max: unit.shield_max,
            energy: unit.energy,
            energy_max: unit.energy_max,
            progress: unit.progress,
            cooldown: unit.cooldown,
            powered: unit.powered,
            flying: unit.flying,
            is_burrowed: unit.is_burrowed,
            add_on_tag: unit.add_on_tag,
            engaged_target_tag: unit.engaged_target_tag,
            hallucination: unit.hallucination,
            is_active: unit.is_active,
            cloak: unit.cloak,
            attack_upgrade_level: unit.attack_upgrade_level,
            armor_upgrade_level: unit.armor_upgrade_level,
            shield_upgrade_level: unit.shield_upgrade_level,
            cargo_space_taken: unit.cargo_space_taken,
            cargo_space_max: unit.cargo_space_max,
            buff_remaining: unit
                .buff_remaining
                .and_then(|n| (n > 0 && unit.buffs.len() == 1).then_some(n as u32)),
            ready: None,
            buffs: unit.buffs,
            mineral_contents: unit.mineral_contents,
            vespene_contents: unit.vespene_contents,
            assigned_harvesters: unit.assigned_harvesters,
            ideal_harvesters: unit.ideal_harvesters,
            order_progress: unit.orders.first().map_or(0., |o| o.progress),
            orders: unit
                .orders
                .into_iter()
                .map(|order| {
                    let target = match order.target {
                        Some(wire::Target::Point(pos)) => OrderTarget::from_point_raw(pos.x, pos.y),
                        Some(wire::Target::Unit(tag)) => OrderTarget::from_unit_raw(tag),
                        None => OrderTarget::None,
                    };
                    Order {
                        ability: order.ability,
                        target,
                    }
                })
                .collect(),
        })
    }
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct UnitType {
    pub build_loops: f32,
    pub race: i32,
    pub mineral_cost: u32,
    pub vespene_cost: u32,
    pub ground_range: f32,
    pub air_range: f32,
    pub food_required: f32,
    pub food_provided: f32,
    pub has_minerals: bool,
    pub has_vespene: bool,
    pub ability: u32,
    pub movement_speed: f32,
    pub structure: bool,
    pub armor: f32,
    pub attributes: Vec<i32>,
    pub weapons: Vec<Weapon>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Weapon {
    /// SC2 Weapon.TargetType. Ground is 1, air is 2, and any is 3.
    pub target_type: i32,
    pub damage: f32,
    /// SC2 Attribute IDs and their bonus damage per hit.
    pub bonuses: Vec<(i32, f32)>,
    pub attacks: u32,
    pub range: f32,
    /// Time between attacks as supplied by ResponseData.
    pub speed: f32,
}

impl Weapon {
    pub fn targets(&self, unit: &Unit) -> bool {
        self.target_type == 3 || self.target_type == if unit.flying { 2 } else { 1 }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AbilityInfo {
    pub link_name: String,
    pub link_index: u32,
    pub available: bool,
}

#[derive(Debug, Clone, Default)]
pub struct UnitData {
    pub units: HashMap<u32, UnitType>,
    pub abilities: HashMap<u32, AbilityInfo>,
}

#[derive(Clone, Copy, Debug)]
pub struct Upgrade {
    pub id: u32,
    pub ability: u32,
    pub minerals: u32,
    pub gas: u32,
}

impl Upgrade {
    pub const STIM: u32 = 15;

    pub fn decode(bytes: &[u8], id: u32) -> Result<Self, DecodeError> {
        let u = wire::Response::decode(bytes)?
            .data
            .ok_or(DecodeError::Missing("upgrade data"))?
            .upgrades
            .into_iter()
            .find(|u| u.id == id && u.ability != 0 && (u.minerals > 0 || u.gas > 0))
            .ok_or(DecodeError::Missing("paid upgrade"))?;
        Ok(Self {
            id,
            ability: u.ability,
            minerals: u.minerals,
            gas: u.gas,
        })
    }
}

impl UnitData {
    pub fn decode(bytes: &[u8]) -> Result<Self, DecodeError> {
        let data = wire::Response::decode(bytes)?
            .data
            .ok_or(DecodeError::Missing("unit data"))?;
        let units = data
            .units
            .into_iter()
            .map(|unit| {
                let mut entry = UnitType {
                    build_loops: unit.build_time,
                    race: unit.race,
                    mineral_cost: unit.mineral_cost,
                    vespene_cost: unit.vespene_cost,
                    food_required: unit.food_required,
                    food_provided: unit.food_provided,
                    has_minerals: unit.has_minerals,
                    has_vespene: unit.has_vespene,
                    ability: unit.ability,
                    movement_speed: unit.movement_speed,
                    structure: unit.attributes.contains(&STRUCTURE),
                    armor: unit.armor,
                    attributes: unit.attributes,
                    ..UnitType::default()
                };
                entry.weapons.reserve(unit.weapons.len());
                for weapon in unit.weapons {
                    match weapon.target_type {
                        1 => entry.ground_range = entry.ground_range.max(weapon.range),
                        2 => entry.air_range = entry.air_range.max(weapon.range),
                        3 => {
                            entry.ground_range = entry.ground_range.max(weapon.range);
                            entry.air_range = entry.air_range.max(weapon.range);
                        }
                        _ => {}
                    }
                    entry.weapons.push(Weapon {
                        target_type: weapon.target_type,
                        damage: weapon.damage,
                        bonuses: weapon
                            .damage_bonus
                            .into_iter()
                            .map(|bonus| (bonus.attribute, bonus.bonus))
                            .collect(),
                        attacks: weapon.attacks,
                        range: weapon.range,
                        speed: weapon.speed,
                    });
                }
                (unit.id, entry)
            })
            .collect();
        let abilities = data
            .abilities
            .into_iter()
            .filter(|a| a.ability_id != 0)
            .map(|a| {
                (
                    a.ability_id,
                    AbilityInfo {
                        link_name: a.link_name,
                        link_index: a.link_index,
                        available: a.available,
                    },
                )
            })
            .collect();
        Ok(Self { units, abilities })
    }

    /// Dynamic Zergling -> Baneling morph ability ID from `ResponseData.abilities`.
    /// SC2 map mods shift this ID (e.g. `4119` on AcropolisAIE vs `4121` on LeyLinesAIE_v3);
    /// falls back to `4121` when unit-test fixtures omit `abilities`.
    pub fn morph_baneling_ability(&self) -> u32 {
        self.abilities
            .iter()
            .filter(|(_, a)| a.available && a.link_name == "MorphToBaneling" && a.link_index == 0)
            .map(|(&id, _)| id)
            .min()
            .or_else(|| {
                self.abilities
                    .iter()
                    .filter(|(_, a)| a.available && a.link_name == "MorphToBaneling")
                    .map(|(&id, _)| id)
                    .min()
            })
            .unwrap_or(4121)
    }

    /// True when `ability_id` is marked `available` in `ResponseData.abilities`
    /// (defaults to `true` when synthetic unit-test catalogs omit `abilities`).
    pub fn ability_available(&self, ability_id: u32) -> bool {
        self.abilities.is_empty() || self.abilities.get(&ability_id).is_some_and(|a| a.available)
    }
}

/// Canonical 21-point circular stencil of radius 5.0 tiles (1:1 with `map_terrain_cache.py`).
pub const OPENNESS_STENCIL_R5: [(i32, i32); 21] = [
    (0, 0),
    (2, 0),
    (-2, 0),
    (0, 2),
    (0, -2),
    (2, 2),
    (2, -2),
    (-2, 2),
    (-2, -2),
    (5, 0),
    (-5, 0),
    (0, 5),
    (0, -5),
    (4, 3),
    (4, -3),
    (-4, 3),
    (-4, -3),
    (3, 4),
    (3, -4),
    (-3, 4),
    (-3, -4),
];

/// Canonical 21-point circular stencil of radius 12.0 tiles for OpsPointer v5 node creep coverage
/// (1:1 with `map_terrain_cache.py::CREEP_NODE_STENCIL_R12`).
pub const CREEP_NODE_STENCIL_R12: [(f32, f32); 21] = [
    (0.0, 0.0),
    (5.0, 0.0),
    (-5.0, 0.0),
    (0.0, 5.0),
    (0.0, -5.0),
    (4.0, 4.0),
    (4.0, -4.0),
    (-4.0, 4.0),
    (-4.0, -4.0),
    (11.0, 0.0),
    (-11.0, 0.0),
    (0.0, 11.0),
    (0.0, -11.0),
    (9.0, 6.0),
    (9.0, -6.0),
    (-9.0, 6.0),
    (-9.0, -6.0),
    (6.0, 9.0),
    (6.0, -9.0),
    (-6.0, 9.0),
    (-6.0, -9.0),
];

#[derive(Debug, Clone)]
pub struct MapInfo {
    pub width: u32,
    pub height: u32,
    /// The camera and flying units can reach this rectangle, including cliffs.
    pub playable: ((u32, u32), (u32, u32)),
    pub start_locations: Vec<(f32, f32)>,
    pathing: Grid,
    placement: Option<Grid>,
    terrain: Option<Vec<u8>>,
}

impl MapInfo {
    pub fn decode(bytes: &[u8]) -> Result<Self, DecodeError> {
        let raw = wire::Response::decode(bytes)?
            .info
            .and_then(|info| info.start_raw)
            .ok_or(DecodeError::Missing("raw game info"))?;
        let mut pathing =
            Grid::from_wire(raw.pathing.ok_or(DecodeError::Missing("pathing grid"))?)?;
        let start_locations: Vec<_> = raw
            .start_locations
            .into_iter()
            .map(wire::Point::xy)
            .collect();
        // Start pads are buildable, but the town hall footprint can block pathing.
        let mut placement = raw.placement.and_then(|image| Grid::from_wire(image).ok());
        if let Some(placement) = &mut placement {
            placement.calibrate(&start_locations);
            pathing.flip_y = placement.flip_y;
            pathing.lsb_first = placement.lsb_first;
        }
        let terrain = raw
            .terrain
            .and_then(|img| Grid::from_wire(img).ok())
            .filter(|g| !g.packed && (g.width, g.height) == (pathing.width, pathing.height))
            .map(|g| g.pixels);
        let extent = (pathing.width as u32, pathing.height as u32);
        let playable = raw
            .playable_area
            .and_then(|area| {
                let (a, b) = (area.low?, area.high?);
                (0 <= a.width
                    && a.width < b.width
                    && b.width as u32 <= extent.0
                    && 0 <= a.height
                    && a.height < b.height
                    && b.height as u32 <= extent.1)
                    .then_some((
                        (a.width as u32, a.height as u32),
                        (b.width as u32, b.height as u32),
                    ))
            })
            .unwrap_or(((0, 0), extent));
        Ok(Self {
            terrain,
            placement,
            playable,
            width: pathing.width as u32,
            height: pathing.height as u32,
            start_locations,
            pathing,
        })
    }

    /// SC2 terrain sample, for comparing elevations within this map.
    pub fn elevation(&self, x: f32, y: f32) -> Option<u8> {
        if !(0.0..self.width as f32).contains(&x) || !(0.0..self.height as f32).contains(&y) {
            return None;
        }
        let row = if self.pathing.flip_y {
            self.height - 1 - y as u32
        } else {
            y as u32
        };
        self.terrain
            .as_ref()?
            .get(row as usize * self.width as usize + x as usize)
            .copied()
    }

    /// Static terrain only. Orders still require ordinary SC2 placement queries.
    pub fn buildable(&self, x: f32, y: f32) -> bool {
        x.is_finite()
            && y.is_finite()
            && self
                .placement
                .as_ref()
                .is_some_and(|g| g.read(x.floor() as i32, y.floor() as i32))
    }

    /// True if the static placement grid is present and buildable, or falls back to
    /// `pathable` when a fixture omits the optional placement grid.
    pub fn buildable_or_pathable(&self, x: f32, y: f32) -> bool {
        if self.placement.is_some() {
            self.buildable(x, y)
        } else {
            self.pathable(x, y)
        }
    }

    /// Sample the straight segment every half tile on its longer axis,
    /// including the destination. Dynamic blockers are not on this grid.
    pub fn walkable(&self, from: (f64, f64), to: (f64, f64)) -> bool {
        let (dx, dy) = (to.0 - from.0, to.1 - from.1);
        let samples = (2.0 * dx.abs().max(dy.abs())).ceil().max(1.0) as u32;
        (1..=samples).all(|i| {
            let t = f64::from(i) / f64::from(samples);
            let x = (from.0 + t * dx).floor() as f32;
            let y = (from.1 + t * dy).floor() as f32;
            self.pathable(x, y)
        })
    }

    pub fn pathable(&self, x: f32, y: f32) -> bool {
        x.is_finite() && y.is_finite() && self.pathing.read(x.floor() as i32, y.floor() as i32)
    }

    /// Fraction `[0.0, 1.0]` of the canonical 21-point radius-5.0 stencil around `(x, y)` that is
    /// statically pathable (1:1 with `map_terrain_cache.py::MapTerrainGrid::openness_exact`).
    pub fn local_openness_r5(&self, x: f32, y: f32) -> f32 {
        if !x.is_finite() || !y.is_finite() {
            return 0.0;
        }
        let cx = x.floor() as i32;
        let cy = y.floor() as i32;
        if cx < 0 || cy < 0 || cx >= self.width as i32 || cy >= self.height as i32 {
            return 0.0;
        }
        let mut ok = 0u32;
        for &(dx, dy) in &OPENNESS_STENCIL_R5 {
            if self.pathing.read(cx + dx, cy + dy) {
                ok += 1;
            }
        }
        ok as f32 / OPENNESS_STENCIL_R5.len() as f32
    }

    /// True if `(x, y)` lies on a pathable ramp slope (5x5 pathable neighborhood elevation span
    /// in `4..=24`, matching `map_terrain_cache.py::compute_ramp_from_elev_pathable` 1:1).
    pub fn is_ramp(&self, x: f32, y: f32) -> bool {
        if self.terrain.is_none() || !self.pathable(x, y) {
            return false;
        }
        let cx = x.floor() as i32;
        let cy = y.floor() as i32;
        let mut min_e = i16::MAX;
        let mut max_e = i16::MIN;
        for dy in -2..=2 {
            for dx in -2..=2 {
                let nx = cx + dx;
                let ny = cy + dy;
                if nx >= 0
                    && ny >= 0
                    && nx < self.width as i32
                    && ny < self.height as i32
                    && self.pathing.read(nx, ny)
                    && let Some(e) = self.elevation(nx as f32, ny as f32)
                {
                    let ei = i16::from(e);
                    if ei < min_e {
                        min_e = ei;
                    }
                    if ei > max_e {
                        max_e = ei;
                    }
                }
            }
        }
        if min_e == i16::MAX {
            return false;
        }
        let span = max_e - min_e;
        (4..=24).contains(&span)
    }

    /// True if any ramp cell exists within `radius` tiles of `(x, y)` (1:1 with `has_ramp_within`).
    pub fn has_ramp_within(&self, x: f32, y: f32, radius: f32) -> bool {
        if self.terrain.is_none() || !x.is_finite() || !y.is_finite() || radius < 0.0 {
            return false;
        }
        let cx = x.floor() as i32;
        let cy = y.floor() as i32;
        let r = radius.ceil() as i32;
        let r2 = radius * radius;
        for dy in -r..=r {
            for dx in -r..=r {
                if ((dx * dx + dy * dy) as f32) <= r2 {
                    let nx = cx + dx;
                    let ny = cy + dy;
                    if nx >= 0
                        && ny >= 0
                        && nx < self.width as i32
                        && ny < self.height as i32
                        && self.is_ramp(nx as f32, ny as f32)
                    {
                        return true;
                    }
                }
            }
        }
        false
    }

    /// Median pathable elevation across the playable map (fallback `159.0` if no terrain grid).
    pub fn median_elevation(&self) -> f32 {
        if self.terrain.is_none() {
            return 159.0;
        }
        let ((x0, y0), (x1, y1)) = self.playable;
        let mut hist = [0u32; 256];
        let mut total = 0u32;
        for y in y0..y1.min(self.height) {
            for x in x0..x1.min(self.width) {
                if self.pathing.read(x as i32, y as i32)
                    && let Some(e) = self.elevation(x as f32, y as f32)
                {
                    hist[usize::from(e)] += 1;
                    total += 1;
                }
            }
        }
        if total == 0 {
            return 159.0;
        }
        let lo_rank = (total - 1) / 2;
        let hi_rank = total / 2;
        let mut acc = 0u32;
        let mut lo_val = 159.0_f32;
        let mut hi_val = 159.0_f32;
        let mut found_lo = false;
        for (val, &cnt) in hist.iter().enumerate() {
            if cnt == 0 {
                continue;
            }
            acc += cnt;
            if !found_lo && acc > lo_rank {
                lo_val = val as f32;
                found_lo = true;
            }
            if acc > hi_rank {
                hi_val = val as f32;
                break;
            }
        }
        0.5 * (lo_val + hi_val)
    }

    /// Elevation relative to `median_elev` normalized by `/ 32.0` into `[-1.0, 1.0]`
    /// (1:1 with `map_terrain_cache.py::MapTerrainGrid::rel_elevation_norm`).
    pub fn rel_elevation_norm(&self, x: f32, y: f32, median_elev: f32) -> f32 {
        match self.elevation(x, y) {
            Some(e) => ((f32::from(e) - median_elev) / 32.0).clamp(-1.0, 1.0),
            None => 0.0,
        }
    }

    /// Construct a test `MapInfo` directly from 8-bit `pathable` (`0`/`1`) and `terrain` grids
    /// in world `(y * width + x)` row-major order.
    #[cfg(test)]
    pub fn from_test_grids(
        width: u32,
        height: u32,
        pathable: Vec<u8>,
        terrain: Option<Vec<u8>>,
        start_locations: Vec<(f32, f32)>,
    ) -> Self {
        assert_eq!(pathable.len(), (width * height) as usize);
        if let Some(ref t) = terrain {
            assert_eq!(t.len(), (width * height) as usize);
        }
        Self {
            width,
            height,
            playable: ((0, 0), (width, height)),
            start_locations,
            pathing: Grid {
                width: width as i32,
                height: height as i32,
                packed: false,
                flip_y: false,
                lsb_first: false,
                pixels: pathable,
            },
            placement: None,
            terrain,
        }
    }
}

#[derive(Debug, Clone)]
struct Grid {
    width: i32,
    height: i32,
    packed: bool,
    flip_y: bool,
    lsb_first: bool,
    pixels: Vec<u8>,
}

impl Grid {
    fn from_wire(image: wire::Image) -> Result<Self, DecodeError> {
        let size = image.size.ok_or(DecodeError::InvalidPathing)?;
        if size.width <= 0 || size.height <= 0 {
            return Err(DecodeError::InvalidPathing);
        }
        let count = (size.width as usize)
            .checked_mul(size.height as usize)
            .ok_or(DecodeError::InvalidPathing)?;
        let expected = match image.bits_per_pixel {
            1 => count.div_ceil(8),
            8 => count,
            _ => return Err(DecodeError::InvalidPathing),
        };
        if image.pixels.len() != expected {
            return Err(DecodeError::InvalidPathing);
        }
        Ok(Self {
            width: size.width,
            height: size.height,
            packed: image.bits_per_pixel == 1,
            flip_y: false,
            lsb_first: false,
            pixels: image.pixels,
        })
    }

    fn read(&self, x: i32, y: i32) -> bool {
        if !(0..self.width).contains(&x) || !(0..self.height).contains(&y) {
            return false;
        }
        let row = if self.flip_y { self.height - 1 - y } else { y };
        let index = row as usize * self.width as usize + x as usize;
        if self.packed {
            let bit = if self.lsb_first {
                index % 8
            } else {
                7 - index % 8
            };
            self.pixels[index / 8] & (1 << bit) != 0
        } else {
            self.pixels[index] != 0
        }
    }

    fn calibrate(&mut self, starts: &[(f32, f32)]) {
        let mut best = None;
        for flip_y in [false, true] {
            self.flip_y = flip_y;
            for lsb_first in [false, true] {
                self.lsb_first = lsb_first;
                let score = starts
                    .iter()
                    .map(|&(x, y)| {
                        let (x, y) = (x.floor() as i32, y.floor() as i32);
                        (-2..=2)
                            .flat_map(|dy| (-2..=2).map(move |dx| (dx, dy)))
                            .filter(|&(dx, dy)| {
                                self.read(x.saturating_add(dx), y.saturating_add(dy))
                            })
                            .count()
                    })
                    .sum::<usize>();
                if best.is_none_or(|(best_score, _, _)| score > best_score) {
                    best = Some((score, flip_y, lsb_first));
                }
            }
        }
        if let Some((_, flip_y, lsb_first)) = best {
            self.flip_y = flip_y;
            self.lsb_first = lsb_first;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn placement_feedback_is_specific_to_the_site_and_ability_and_expires() {
        let mut failures = PlacementFailures::default();
        let point = World::default()
            .placement_point(Target::Point { x: 8.5, y: 9.5 })
            .unwrap();
        let original = vec![(8.5, 9.5), (9.5, 9.5)];
        let mut sites = original.clone();
        for result in [1, 2, 9, 45] {
            failures.record(100, 321, point, ActionResult(result));
        }
        failures.exclude(321, &mut sites);
        assert_eq!(sites, original);
        failures.record(100, 321, point, ActionResult(41));
        failures.advance(&World {
            tick: 104,
            ..Default::default()
        });
        failures.exclude(319, &mut sites);
        assert_eq!(sites, original);
        let mut legal = [true, true];
        failures.filter_placements(321, &sites, &mut legal, 5.);
        assert_eq!(legal, [false, true]);
        failures.advance(&World {
            tick: 324,
            ..Default::default()
        });
        let mut sites = original.clone();
        failures.exclude(321, &mut sites);
        assert_eq!(sites, original);
    }

    #[test]
    fn rejected_center_waits_for_the_live_ground_blocker_to_leave() {
        let mut world = World {
            tick: 500,
            ..Default::default()
        };
        let site = (12., 8.);
        world.allies.insert(
            1,
            Unit {
                tag: 1,
                x: 12.1,
                y: 8.2,
                radius: 0.6,
                health: 30.,
                ..Default::default()
            },
        );
        let mut failures = PlacementFailures::default();
        assert!(failures.record_deferred(4, 319, site, ActionResult(44)));
        failures.advance(&world);
        let mut points = vec![site, (14., 8.)];
        failures.exclude(319, &mut points);
        assert_eq!(points, [(14., 8.)]);
        for release in ["move", "lift", "death"] {
            let mut failures = failures.clone();
            let mut state = World {
                tick: 504,
                allies: world.allies.clone(),
                ..Default::default()
            };
            match release {
                "move" => state.allies.get_mut(&1).unwrap().x += 2.,
                "lift" => state.allies.get_mut(&1).unwrap().flying = true,
                _ => state.dead_units.push(1),
            }
            failures.advance(&state);
            assert!(failures.blocked.is_empty());
        }
    }

    #[test]
    fn deferred_placement_uses_original_answers_and_never_blacklists_a_path_error() {
        let sites = [(0., 0.), (4., 0.), (8., 0.), (9., 0.)];
        for order in [[0, 1], [1, 0]] {
            let mut failures = PlacementFailures::default();
            assert!(!failures.record_deferred(4, 321, sites[3], ActionResult(208)));
            for i in order {
                assert!(failures.record_deferred(4, 321, sites[i], ActionResult(44)));
            }
            let mut legal = [true; 4];
            failures.filter_placements(319, &sites, &mut legal, 5.);
            assert_eq!(legal, [true; 4]);
            failures.filter_placements(321, &sites, &mut legal, 5.);
            assert_eq!(legal, [false, false, false, true]);
            failures.advance(&World {
                tick: 228,
                ..Default::default()
            });
            let mut refreshed = [true; 4];
            failures.filter_placements(321, &sites, &mut refreshed, 5.);
            assert_eq!(refreshed, [true; 4]);
        }
    }

    #[test]
    fn only_an_independent_failed_retry_changes_site_order() {
        let pad = (38., 129.);
        let other = (40., 131.);
        let ordered = |f: &PlacementFailures, ability| {
            let mut sites = vec![pad, other];
            f.exclude(ability, &mut sites);
            sites
        };
        let mut f = PlacementFailures::default();
        f.failed_approach(11264, 10888, 7, 319, pad);
        assert_eq!(ordered(&f, 319), [pad, other]);
        for (sent, worker, ability, point) in [
            (11264, 7, 319, pad),
            (11264, 8, 321, pad),
            (11264, 8, 319, other),
            (11260, 8, 319, pad),
            (11264 + SITE_RETRY_LOOPS, 8, 319, pad),
        ] {
            let mut retry = f.clone();
            retry.failed_approach(11556, sent, worker, ability, point);
            assert_eq!(ordered(&retry, 319), [pad, other]);
        }
        // The second trip can take longer than the retry interval.
        f.advance(&World {
            tick: 11556,
            ..Default::default()
        });
        f.failed_approach(11556, 11264, 8, 319, pad);
        assert_eq!(ordered(&f, 319), [other, pad]);
        assert_eq!(ordered(&f, 321), [pad, other]);
        let mut only = vec![pad];
        f.exclude(319, &mut only);
        assert_eq!(only, [pad]);
        let mut legal = [true, true];
        f.filter_placements(319, &[pad, other], &mut legal, 5.);
        assert_eq!(legal, [true, true]);
        f.advance(&World {
            tick: 11556 + SITE_RETRY_LOOPS,
            ..Default::default()
        });
        assert_eq!(ordered(&f, 319), [pad, other]);
    }

    #[test]
    fn nearby_failed_approaches_survive_interleaved_errors() {
        let first = (10., 10.);
        let neighbor = (12., 11.);
        let alternate = (16., 10.);
        let other_ability = 881;
        let ability = 319;
        let mut failures = PlacementFailures::default();
        failures.failed_approach(156, 0, 1, ability, first);
        failures.failed_approach(180, 160, 3, other_ability, neighbor);
        failures.advance(&World {
            tick: 400,
            ..Default::default()
        });
        failures.failed_approach(400, 156, 2, ability, neighbor);
        assert!(failures.approach_deferred(ability, first));
        assert!(failures.approach_deferred(ability, neighbor));
        assert!(!failures.approach_deferred(other_ability, neighbor));
        assert!(!failures.approach_deferred(ability, alternate));
        let mut candidates = vec![first, neighbor, alternate];
        failures.exclude(ability, &mut candidates);
        assert_eq!(candidates, [alternate, first, neighbor]);
        failures.advance(&World {
            tick: 400 + SITE_RETRY_LOOPS,
            ..Default::default()
        });
        assert!(!failures.approach_deferred(ability, first));
    }

    #[test]
    fn repeated_placement_failure_blacklists_radius_for_30s() {
        let mut f = PlacementFailures::default();
        let blocked = (20.0, 20.0);
        let nearby = (21.5, 20.0); // 1.5t <= 2.0t
        let far = (25.0, 20.0);
        // Single failure only blocks exact point for 224 loops.
        f.record(100, 881, blocked, ActionResult(41));
        let mut s1 = vec![blocked, nearby, far];
        f.exclude(881, &mut s1);
        assert_eq!(s1, [nearby, far]);
        // Second failure within 2.0t escalates to 2.0t radius blacklist for 672 loops (30s).
        f.record(120, 881, blocked, ActionResult(41));
        let mut s2 = vec![blocked, nearby, far];
        f.exclude(881, &mut s2);
        assert_eq!(s2, [far]);
        f.advance(&World {
            tick: 120 + SITE_RETRY_LOOPS + 100,
            ..Default::default()
        });
        let mut s3 = vec![blocked, nearby, far];
        f.exclude(881, &mut s3);
        assert_eq!(s3, [far]);
        f.advance(&World {
            tick: 120 + REPEAT_SITE_BLACKLIST_LOOPS,
            ..Default::default()
        });
        let mut s4 = vec![blocked, nearby, far];
        f.exclude(881, &mut s4);
        assert_eq!(s4, [blocked, nearby, far]);
    }

    #[test]
    fn first_order_progress_is_separate_from_building_progress() {
        // SC2 UnitOrder.progress is field four, fixed32.
        let order = wire::Order::decode(&[0x25, 0, 0, 0, 0x3f][..]).unwrap();
        let decoded = Unit::from_wire(wire::Unit {
            progress: 1.,
            pos: Some(wire::Point::default()),
            orders: vec![order, wire::Order::default()],
            ..Default::default()
        })
        .unwrap();
        assert_eq!(decoded.progress, 1.);
        assert_eq!(decoded.order_progress, 0.5);
    }

    #[test]
    fn only_currently_visible_enemy_contacts_enter_the_world() {
        let enemy = |tag, display_type, blip, has_pos: bool| wire::Unit {
            tag,
            display_type,
            blip,
            alliance: ENEMY,
            owner: 2,
            passengers: vec![wire::Passenger { tag: 100 + tag }],
            pos: has_pos.then_some(wire::Point {
                x: 3.5,
                y: 4.5,
                z: 0.0,
            }),
            ..wire::Unit::default()
        };
        let observation = wire::Response {
            observation: Some(wire::ResponseObservation {
                observation: Some(wire::Observation {
                    raw: Some(wire::ObservationRaw {
                        units: vec![
                            enemy(1, VISIBLE, false, true),
                            enemy(2, 2, false, true),      // Fog snapshot
                            enemy(3, 3, false, true),      // Hidden shimmer
                            enemy(4, 4, false, true),      // Placeholder
                            enemy(5, VISIBLE, true, true), // Radar blip
                            enemy(6, VISIBLE, false, false),
                            wire::Unit {
                                owner: 1,
                                alliance: SELF,
                                ..enemy(7, VISIBLE, false, true)
                            },
                        ],
                        ..wire::ObservationRaw::default()
                    }),
                    ..wire::Observation::default()
                }),
                ..wire::ResponseObservation::default()
            }),
            ..wire::Response::default()
        };
        let world = World::decode(&observation.encode_to_vec(), 1).unwrap();
        assert_eq!(world.enemies.len(), 1);
        assert_eq!(world.enemies[&1].x, 3.5);
        assert!(world.hidden_enemies.is_empty());
        assert_eq!(world.passengers, HashMap::from([(7, vec![107])]));
    }

    #[test]
    fn hidden_cloaked_and_burrowed_enemies_decode_separately_from_visible() {
        let mk = |tag, kind, display_type, cloak, is_burrowed, health, x, y| wire::Unit {
            tag,
            kind,
            display_type,
            alliance: ENEMY,
            owner: 2,
            cloak,
            is_burrowed,
            health,
            pos: Some(wire::Point { x, y, z: 0.0 }),
            ..wire::Unit::default()
        };
        let observation = wire::Response {
            observation: Some(wire::ResponseObservation {
                observation: Some(wire::Observation {
                    raw: Some(wire::ObservationRaw {
                        units: vec![
                            mk(10, 76, HIDDEN, 1, false, 0.0, 20.0, 10.0), // DarkTemplar
                            mk(11, 55, HIDDEN, 1, false, 0.0, 22.0, 11.0), // Cloaked Banshee
                            mk(12, 500, HIDDEN, 0, true, 0.0, 24.0, 12.0), // WidowMineBurrowed
                            mk(13, 48, VISIBLE, 3, false, 45.0, 30.0, 15.0), // Visible Marine
                            wire::Unit {
                                blip: true,
                                ..mk(14, 76, HIDDEN, 1, false, 0.0, 26.0, 12.0)
                            },
                        ],
                        ..wire::ObservationRaw::default()
                    }),
                    ..wire::Observation::default()
                }),
                ..wire::ResponseObservation::default()
            }),
            ..wire::Response::default()
        };
        let world = World::decode(&observation.encode_to_vec(), 1).unwrap();
        assert_eq!(world.enemies.len(), 1);
        assert!(world.enemies.contains_key(&13));
        assert_eq!(world.hidden_enemies.len(), 3);
        assert_eq!(world.hidden_enemies[&10].kind, 76);
        assert_eq!(world.hidden_enemies[&10].cloak, 1);
        assert_eq!(world.hidden_enemies[&11].kind, 55);
        assert_eq!(world.hidden_enemies[&12].kind, 500);
        assert!(world.hidden_enemies[&12].is_burrowed);
        assert!(!world.hidden_enemies.contains_key(&14));
    }

    #[test]
    fn pathing_uses_world_cells_and_rejects_out_of_bounds_points() {
        let info = wire::Response {
            info: Some(wire::GameInfo {
                start_raw: Some(wire::StartRaw {
                    pathing: Some(wire::Image {
                        bits_per_pixel: 1,
                        size: Some(wire::Size {
                            width: 4,
                            height: 2,
                        }),
                        pixels: vec![0b1000_0100],
                    }),
                    terrain: Some(wire::Image {
                        bits_per_pixel: 8,
                        size: Some(wire::Size {
                            width: 4,
                            height: 2,
                        }),
                        pixels: vec![0, 1, 1, 1, 2, 2, 2, 3],
                    }),
                    ..wire::StartRaw::default()
                }),
            }),
            ..wire::Response::default()
        };
        let map = MapInfo::decode(&info.encode_to_vec()).unwrap();
        assert_eq!(map.elevation(0.5, 0.5), Some(0));
        assert_eq!(map.elevation(3.9, 1.5), Some(3));
        assert_eq!(map.elevation(-0.1, 0.5), None);
        assert_eq!(map.elevation(0., f32::NAN), None);
        assert!(map.pathable(0.5, 0.5));
        assert!(map.pathable(1.9, 1.5));
        assert!(map.walkable((0.5, 0.5), (1.5, 1.5)));
        assert!(!map.walkable((0.5, 0.5), (1.5, 0.5)));
        assert!(!map.walkable((0.5, 0.5), (1.9, 1.1)));
        assert!(!map.pathable(1.0, 0.5));
        assert!(!map.pathable(-0.1, 0.5));
        assert!(!map.pathable(4.0, 1.5));
        assert!(!map.pathable(0.0, f32::NAN));
    }

    #[test]
    fn decodes_extended_combat_unit_fields_and_creep_map() {
        let observation = wire::Response {
            observation: Some(wire::ResponseObservation {
                observation: Some(wire::Observation {
                    tick: 44,
                    raw: Some(wire::ObservationRaw {
                        map_state: Some(wire::MapState {
                            visibility: None,
                            creep: Some(wire::Image {
                                bits_per_pixel: 1,
                                size: Some(wire::Size {
                                    width: 4,
                                    height: 2,
                                }),
                                // Row 0: 1000, Row 1: 0100 (MSB-first)
                                pixels: vec![0b1000_0100],
                            }),
                        }),
                        units: vec![wire::Unit {
                            display_type: VISIBLE,
                            alliance: SELF,
                            owner: 1,
                            tag: 99,
                            kind: 110,
                            pos: Some(wire::Point {
                                x: 1.5,
                                y: 1.5,
                                z: 11.98,
                            }),
                            facing: 1.25,
                            radius: 0.5,
                            progress: 1.0,
                            health: 120.0,
                            health_max: 145.0,
                            energy: 50.0,
                            energy_max: 200.0,
                            is_burrowed: true,
                            cargo_space_taken: 2,
                            cargo_space_max: 8,
                            engaged_target_tag: 777,
                            is_active: true,
                            attack_upgrade_level: 2,
                            armor_upgrade_level: 1,
                            shield_upgrade_level: 3,
                            ..wire::Unit::default()
                        }],
                        ..wire::ObservationRaw::default()
                    }),
                    ..wire::Observation::default()
                }),
                ..wire::ResponseObservation::default()
            }),
            ..wire::Response::default()
        };
        let world = World::decode(&observation.encode_to_vec(), 1).unwrap();
        assert!(world.on_creep(0.2, 0.2));
        assert!(!world.on_creep(1.2, 0.2));
        assert!(world.on_creep(1.5, 1.5));
        assert!(!world.on_creep(0.2, 1.5));
        assert!(!world.on_creep(-1.0, 0.0));
        let u = &world.allies[&99];
        assert!((u.z - 11.98).abs() < 1e-4);
        assert!((u.facing - 1.25).abs() < 1e-6);
        assert_eq!(u.energy_max, 200.0);
        assert!(u.is_burrowed);
        assert!(u.is_active);
        assert_eq!(u.engaged_target_tag, 777);
        assert_eq!(
            (
                u.attack_upgrade_level,
                u.armor_upgrade_level,
                u.shield_upgrade_level
            ),
            (2, 1, 3)
        );
        assert_eq!((u.cargo_space_taken, u.cargo_space_max), (2, 8));
    }

    #[test]
    fn exclude_warp_in_filters_cross_ability_warp_failures() {
        let mut pf = PlacementFailures::default();
        pf.record(7000, 1414, (20.0, 20.0), ActionResult(41));
        let mut pts = vec![(20.0, 20.0), (21.0, 20.0), (24.0, 20.0)];
        pf.exclude_warp_in(&mut pts);
        assert_eq!(pts, vec![(24.0, 20.0)]);
    }

    #[test]
    fn unit_data_decodes_dynamic_baneling_morph_and_ability_availability() {
        use prost::Message as _;
        let acropolis_resp = wire::Response {
            data: Some(wire::ResponseData {
                abilities: vec![
                    wire::AbilityData {
                        ability_id: 4119,
                        link_name: "MorphToBaneling".to_owned(),
                        link_index: 0,
                        available: true,
                    },
                    wire::AbilityData {
                        ability_id: 4107,
                        link_name: "BatteryOvercharge".to_owned(),
                        link_index: 0,
                        available: false,
                    },
                ],
                units: vec![],
                upgrades: vec![],
            }),
            ..wire::Response::default()
        };
        let acropolis = UnitData::decode(&acropolis_resp.encode_to_vec()).unwrap();
        assert_eq!(acropolis.morph_baneling_ability(), 4119);
        assert!(!acropolis.ability_available(4107));
        assert!(acropolis.ability_available(4119));

        let leylines_resp = wire::Response {
            data: Some(wire::ResponseData {
                abilities: vec![
                    wire::AbilityData {
                        ability_id: 4121,
                        link_name: "MorphToBaneling".to_owned(),
                        link_index: 0,
                        available: true,
                    },
                    wire::AbilityData {
                        ability_id: 4107,
                        link_name: "BatteryOvercharge".to_owned(),
                        link_index: 0,
                        available: true,
                    },
                ],
                units: vec![],
                upgrades: vec![],
            }),
            ..wire::Response::default()
        };
        let leylines = UnitData::decode(&leylines_resp.encode_to_vec()).unwrap();
        assert_eq!(leylines.morph_baneling_ability(), 4121);
        assert!(leylines.ability_available(4107));

        let synthetic = UnitData::default();
        assert_eq!(synthetic.morph_baneling_ability(), 4121);
        assert!(synthetic.ability_available(4107));
    }
}
