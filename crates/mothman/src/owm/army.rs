//! Current player-visible army value for the opponent world model.

use super::{OpponentEvidence, OwmObservation};
use crate::world::{UnitData, World};
use std::collections::HashSet;

#[derive(Clone, Copy, Debug, Default, PartialEq, serde::Serialize)]
pub struct OwmVisibleArmy {
    /// Minerals plus 1.5 times gas for contacts with known costs.
    pub weighted: f64,
    /// Minerals plus gas for contacts with known costs.
    pub unweighted: f64,
    pub valued_contacts: usize,
    pub unvalued_contacts: usize,
}

impl OwmVisibleArmy {
    /// Use paid nonworker, nonstructure contacts, matching the scope of
    /// `vis-enemy-army-w` in `lib/opponent-world-model.rkt`.
    pub fn from_world(world: &World, data: &UnitData) -> Self {
        let dead = world.dead_units.iter().copied().collect();
        Self::scan(world, data, &dead, |_, _| {}).0
    }

    pub(super) fn scan(
        world: &World,
        data: &UnitData,
        dead: &HashSet<u64>,
        mut retain: impl FnMut(u64, Option<(u32, u32)>),
    ) -> (Self, bool) {
        let mut military = false;
        let mut evidence = Self::default();
        for (&tag, unit) in &world.enemies {
            if tag == 0
                || tag != unit.tag
                || dead.contains(&tag)
                || unit.hallucination
                || unit.cloak == 1
                || !unit.x.is_finite()
                || !unit.y.is_finite()
                || !unit.health.is_finite()
                || unit.health <= 0.0
                || !crate::perception::enemy_visible(world, unit)
            {
                continue;
            }
            let kind = data.units.get(&unit.kind);
            if excluded(unit.kind) || kind.is_some_and(|kind| kind.structure) {
                retain(tag, None);
                continue;
            }
            retain(
                tag,
                kind.filter(|kind| kind.mineral_cost > 0 || kind.vespene_cost > 0)
                    .filter(|_| supported_retained_kind(unit.kind))
                    .map(|kind| (kind.mineral_cost, kind.vespene_cost)),
            );
            // Transports count toward visible investment without resetting
            // the military contact clock in the live opponent model.
            military |= !matches!(unit.kind, 54 | 81 | 136)
                && kind.is_some_and(|kind| {
                    kind.mineral_cost > 0 || kind.vespene_cost > 0 || matches!(unit.kind, 501 | 687)
                });
            if let Some((weighted, unweighted)) = contact_value(data, unit.kind) {
                evidence.weighted += weighted;
                evidence.unweighted += unweighted;
                evidence.valued_contacts += 1;
            } else {
                evidence.unvalued_contacts += 1;
            }
        }
        (evidence, military)
    }

    /// The visible force is part of the retained force. Preserve a higher
    /// independently tracked total without adding the same sightings again.
    pub fn apply_to(&self, observation: &mut OwmObservation) {
        self.apply_visible_to(observation);
        observation.retained_weighted_army = observation.retained_weighted_army.max(self.weighted);
    }

    pub(super) fn apply_visible_to(&self, observation: &mut OwmObservation) {
        observation.visible_weighted_army = self.weighted;
        observation.visible_unweighted_army = self.unweighted;
    }

    pub fn apply_to_direct(&self, evidence: &mut OpponentEvidence) {
        evidence.visible_army_weighted = (self.valued_contacts > 0).then_some(self.weighted);
        evidence.visible_army_unweighted = (self.valued_contacts > 0).then_some(self.unweighted);
    }
}

fn supported_retained_kind(kind: u32) -> bool {
    !matches!(
        kind,
        54 | 81 | 136 // Cargo-dependent transports
        | 78          // Phoenix needs separate hallucination handling
        | 8 | 9 | 115 | 113 | 114 | 141 | 501 | 502 | 503 | 687 | 688 | 690 // Paid morphs
    )
}

pub(super) fn excluded(kind: u32) -> bool {
    matches!(
        kind,
        45 | 84 | 104 | 116 | 268 // Workers and MULE
        | 82 | 106 | 128 | 129 | 892 | 893 | 1911 | 1912 // Overlords and mobile scouts
        | 11 | 12
            ..=17
                | 31
                | 85
                | 87
                | 103
                | 135
                | 137
                | 138
                | 143
                | 151
                | 289
                | 489
                | 693
                | 732
                | 733
                | 799
                | 801
                | 824
                | 830
                | 1913 // Free summons
    )
}

fn contact_value(data: &UnitData, kind: u32) -> Option<(f64, f64)> {
    // An Archon can come from any two Templar. Use the least possible
    // investment in each valuation, since inputs are unobserved.
    if kind == 141 {
        let high = listed_value(data, 75)?;
        let dark = listed_value(data, 76)?;
        return Some((2.0 * high.0.min(dark.0), 2.0 * high.1.min(dark.1)));
    }
    // Some SC2 builds report zero prices on these paid morph cocoons.
    listed_value(data, kind).or_else(|| {
        let finished = match kind {
            8 => 9,     // Baneling
            113 => 114, // Brood Lord
            501 => 502, // Lurker
            687 => 688, // Ravager
            _ => return None,
        };
        listed_value(data, finished)
    })
}

fn listed_value(data: &UnitData, kind: u32) -> Option<(f64, f64)> {
    let kind = data.units.get(&kind)?;
    let m = f64::from(kind.mineral_cost);
    let g = f64::from(kind.vespene_cost);
    (m + g > 0.0).then_some((m + 1.5 * g, m + g))
}
