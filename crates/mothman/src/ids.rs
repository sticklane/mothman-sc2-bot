//! Validated zero-cost domain types that enforce SC2 wire and control-plane
//! invariants at construction time rather than relying on sentinel primitives.

use crate::actions::{Action, Target};
use std::{
    fmt,
    num::{NonZeroU32, NonZeroU64},
};

/// A guaranteed non-zero StarCraft II unit tag.
#[derive(Clone, Copy, Debug, Eq, Hash, Ord, PartialEq, PartialOrd)]
pub struct UnitTag(NonZeroU64);

impl UnitTag {
    pub const fn new(raw: u64) -> Option<Self> {
        match NonZeroU64::new(raw) {
            Some(nz) => Some(Self(nz)),
            None => None,
        }
    }

    pub const fn from_non_zero(nz: NonZeroU64) -> Self {
        Self(nz)
    }

    pub const fn raw(self) -> u64 {
        self.0.get()
    }
}

impl fmt::Display for UnitTag {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(f)
    }
}

impl TryFrom<u64> for UnitTag {
    type Error = &'static str;

    fn try_from(raw: u64) -> Result<Self, Self::Error> {
        Self::new(raw).ok_or("unit tag must be nonzero")
    }
}

impl From<UnitTag> for u64 {
    fn from(tag: UnitTag) -> Self {
        tag.raw()
    }
}

/// A guaranteed positive `i32`-compatible StarCraft II ability ID.
#[derive(Clone, Copy, Debug, Eq, Hash, Ord, PartialEq, PartialOrd)]
pub struct AbilityId(NonZeroU32);

impl AbilityId {
    pub const MOVE: Self = Self(NonZeroU32::MIN.saturating_add(15));
    pub const ATTACK: Self = Self(NonZeroU32::MIN.saturating_add(22));
    pub const MERGE_ARCHON: Self = Self(NonZeroU32::MIN.saturating_add(1765));
    pub const RALLY: Self = Self(NonZeroU32::MIN.saturating_add(3672));

    pub const fn new(raw: u32) -> Option<Self> {
        if raw == 0 || raw > i32::MAX as u32 {
            return None;
        }
        match NonZeroU32::new(raw) {
            Some(nz) => Some(Self(nz)),
            None => None,
        }
    }

    pub const fn raw(self) -> u32 {
        self.0.get()
    }

    pub const fn as_i32(self) -> i32 {
        self.0.get() as i32
    }

    /// Only ATTACK (23) and MOVE (16) point orders may ever be centroid-averaged
    /// into squad buckets (Architecture Invariant #4 / B1).
    pub const fn is_batchable_point_order(self) -> bool {
        matches!(self.0.get(), 16 | 23)
    }
}

impl fmt::Display for AbilityId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(f)
    }
}

impl TryFrom<u32> for AbilityId {
    type Error = &'static str;

    fn try_from(raw: u32) -> Result<Self, Self::Error> {
        Self::new(raw).ok_or("ability ID must be a positive int32")
    }
}

impl From<AbilityId> for u32 {
    fn from(id: AbilityId) -> Self {
        id.raw()
    }
}

/// Distinct newtype for StarCraft II unit type IDs.
#[derive(Clone, Copy, Debug, Eq, Hash, Ord, PartialEq, PartialOrd)]
pub struct UnitTypeId(pub u32);

impl UnitTypeId {
    pub const fn raw(self) -> u32 {
        self.0
    }
}

impl fmt::Display for UnitTypeId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(f)
    }
}

/// Distinct newtype for scheduler controller source IDs.
#[derive(Clone, Copy, Debug, Eq, Hash, Ord, PartialEq, PartialOrd)]
pub struct SourceId(pub u32);

impl SourceId {
    pub const fn raw(self) -> u32 {
        self.0
    }
}

impl fmt::Display for SourceId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(f)
    }
}

/// Distinct newtype for SC2 simulation loop ticks.
#[derive(Clone, Copy, Debug, Default, Eq, Hash, Ord, PartialEq, PartialOrd)]
pub struct GameTick(pub u32);

impl GameTick {
    pub const fn raw(self) -> u32 {
        self.0
    }

    pub const fn saturating_sub(self, earlier: Self) -> u32 {
        self.0.saturating_sub(earlier.0)
    }
}

impl fmt::Display for GameTick {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(f)
    }
}

/// A 2D map coordinate guaranteed to be finite (`!is_nan() && !is_infinite()`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct FinitePoint {
    x: f32,
    y: f32,
}

impl FinitePoint {
    pub fn new(x: f32, y: f32) -> Option<Self> {
        (x.is_finite() && y.is_finite()).then_some(Self { x, y })
    }

    pub const fn x(self) -> f32 {
        self.x
    }

    pub const fn y(self) -> f32 {
        self.y
    }

    pub const fn as_tuple(self) -> (f32, f32) {
        (self.x, self.y)
    }

    pub fn distance_to(self, other: Self) -> f32 {
        (self.x - other.x).hypot(self.y - other.y)
    }
}

/// A 3D camera coordinate guaranteed to have finite components.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct FiniteCamera {
    x: f32,
    y: f32,
    z: f32,
}

impl FiniteCamera {
    pub fn new(x: f32, y: f32, z: f32) -> Option<Self> {
        (x.is_finite() && y.is_finite() && z.is_finite()).then_some(Self { x, y, z })
    }

    pub const fn x(self) -> f32 {
        self.x
    }

    pub const fn y(self) -> f32 {
        self.y
    }

    pub const fn z(self) -> f32 {
        self.z
    }
}

/// A target validated against zero tags and non-finite coordinates.
/// Eliminates the illegal dual-target (`target != 0 && point.is_some()`),
/// sentinel-zero tag (`target == 0`), and NaN/Inf coordinate states by construction.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub enum ValidatedTarget {
    #[default]
    None,
    Point(FinitePoint),
    Unit(UnitTag),
}

impl ValidatedTarget {
    pub const fn from_unit_raw(raw: u64) -> Self {
        match UnitTag::new(raw) {
            Some(tag) => Self::Unit(tag),
            None => Self::None,
        }
    }

    pub fn from_point_raw(x: f32, y: f32) -> Self {
        match FinitePoint::new(x, y) {
            Some(pt) => Self::Point(pt),
            None => Self::None,
        }
    }

    pub const fn is_none(self) -> bool {
        matches!(self, Self::None)
    }

    pub const fn unit_tag(self) -> Option<UnitTag> {
        match self {
            Self::Unit(tag) => Some(tag),
            Self::None | Self::Point(_) => None,
        }
    }

    pub const fn unit_raw(self) -> Option<u64> {
        match self {
            Self::Unit(tag) => Some(tag.raw()),
            Self::None | Self::Point(_) => None,
        }
    }

    pub const fn point(self) -> Option<FinitePoint> {
        match self {
            Self::Point(pt) => Some(pt),
            Self::None | Self::Unit(_) => None,
        }
    }

    pub const fn point_xy(self) -> Option<(f32, f32)> {
        match self {
            Self::Point(pt) => Some(pt.as_tuple()),
            Self::None | Self::Unit(_) => None,
        }
    }

    pub const fn targets_unit(self, raw: u64) -> bool {
        match self {
            Self::Unit(tag) => tag.raw() == raw,
            Self::None | Self::Point(_) => false,
        }
    }
}

impl TryFrom<Target> for ValidatedTarget {
    type Error = &'static str;

    fn try_from(target: Target) -> Result<Self, Self::Error> {
        match target {
            Target::None => Ok(Self::None),
            Target::Point { x, y } => FinitePoint::new(x, y)
                .map(Self::Point)
                .ok_or("target requires finite coordinates or a nonzero unit tag"),
            Target::Unit(tag) => UnitTag::new(tag)
                .map(Self::Unit)
                .ok_or("target requires finite coordinates or a nonzero unit tag"),
        }
    }
}

impl From<ValidatedTarget> for Target {
    fn from(target: ValidatedTarget) -> Self {
        match target {
            ValidatedTarget::None => Self::None,
            ValidatedTarget::Point(p) => Self::Point { x: p.x(), y: p.y() },
            ValidatedTarget::Unit(tag) => Self::Unit(tag.raw()),
        }
    }
}

/// A guaranteed non-empty slice of non-zero unit tags.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct NonEmptyTags(Vec<UnitTag>);

impl NonEmptyTags {
    pub fn new(tags: Vec<UnitTag>) -> Option<Self> {
        (!tags.is_empty()).then_some(Self(tags))
    }

    pub fn from_raw(raw_tags: &[u64]) -> Option<Self> {
        if raw_tags.is_empty() {
            return None;
        }
        let mut out = Vec::with_capacity(raw_tags.len());
        for &raw in raw_tags {
            out.push(UnitTag::new(raw)?);
        }
        Some(Self(out))
    }

    pub fn as_slice(&self) -> &[UnitTag] {
        &self.0
    }

    pub fn len(&self) -> usize {
        self.0.len()
    }

    pub fn is_empty(&self) -> bool {
        false
    }

    pub fn raw_tags(&self) -> Vec<u64> {
        self.0.iter().map(|t| t.raw()).collect()
    }
}

/// An SC2 action guaranteed to satisfy every wire encoding precondition.
#[derive(Clone, Debug, PartialEq)]
pub enum ValidatedAction {
    UnitCommand {
        ability: AbilityId,
        target: ValidatedTarget,
        tags: NonEmptyTags,
        queue: bool,
    },
    CameraMove(FiniteCamera),
}

impl TryFrom<&Action> for ValidatedAction {
    type Error = &'static str;

    fn try_from(action: &Action) -> Result<Self, Self::Error> {
        match action {
            Action::UnitCommand {
                ability,
                target,
                tags,
                queue,
            } => {
                let ability = AbilityId::try_from(*ability)?;
                let tags =
                    NonEmptyTags::from_raw(tags).ok_or("unit groups require nonzero tags")?;
                let target = ValidatedTarget::try_from(*target)?;
                Ok(Self::UnitCommand {
                    ability,
                    target,
                    tags,
                    queue: *queue,
                })
            }
            Action::CameraMove { x, y, z } => FiniteCamera::new(*x, *y, *z)
                .map(Self::CameraMove)
                .ok_or("camera requires finite coordinates"),
        }
    }
}

impl From<&ValidatedAction> for Action {
    fn from(action: &ValidatedAction) -> Self {
        match action {
            ValidatedAction::UnitCommand {
                ability,
                target,
                tags,
                queue,
            } => Self::UnitCommand {
                ability: ability.raw(),
                target: (*target).into(),
                tags: tags.raw_tags(),
                queue: *queue,
            },
            ValidatedAction::CameraMove(cam) => Self::CameraMove {
                x: cam.x(),
                y: cam.y(),
                z: cam.z(),
            },
        }
    }
}
