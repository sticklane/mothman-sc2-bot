//! Projection of player scouting histories onto the opponent model inputs.
//!
//! The worker decay and structure categories follow `step-opponent-world-model!`
//! in lib/opponent-world-model.rkt. Inferred prerequisites and unscouted pad
//! priors are separate evidence.

use super::{
    EnemyStructureHistory, EnemyWorkerEvidence, OpponentEvidence, OwmAggressionHistory,
    OwmObservation,
};
use crate::world::{UnitData, World};
use std::collections::HashSet;

#[derive(Clone, Copy, Debug, Default, PartialEq, serde::Serialize)]
pub struct OwmScouting {
    pub confirmed_enemy_workers_killed: u32,
    pub decayed_seen_enemy_workers: f64,
    /// Positive sightings at supplied canonical pads. None means pad geometry is unavailable.
    pub confirmed_enemy_bases: Option<usize>,
    pub confirmed_enemy_gases: usize,
    pub seen_primary_production: usize,
    pub seen_tech_production: usize,
    pub seen_tech_tier: f64,
    pub early_aggression: f64,
}

impl OwmScouting {
    /// Observe aggression after updating the structure history. The anchors
    /// are our main, our natural, and the enemy main, in that order.
    pub fn observe_aggression(
        &mut self,
        history: &mut OwmAggressionHistory,
        world: &World,
        data: &UnitData,
        structures: &EnemyStructureHistory,
        anchors: [Option<(f32, f32)>; 3],
    ) {
        self.early_aggression = history.observe(world, data, structures, anchors, *self);
    }

    /// Only player-visible workers and structures establish the opponent's
    /// race. A spell effect or a temporarily controlled soldier cannot do so.
    pub fn observed_race(
        world: &crate::world::World,
        data: &crate::world::UnitData,
    ) -> Option<crate::features::Race> {
        use crate::features::Race;
        let mut seen = None;
        for (&tag, unit) in &world.enemies {
            if tag == 0
                || tag != unit.tag
                || world.dead_units.contains(&tag)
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
            let Some(kind) = data.units.get(&unit.kind) else {
                continue;
            };
            if !(kind.structure || matches!(unit.kind, 45 | 84 | 104 | 116)) {
                continue;
            }
            if !(1..=3).contains(&kind.race) {
                continue;
            }
            if seen.is_some_and(|r| r != kind.race) {
                return None;
            }
            seen = Some(kind.race);
        }
        match seen {
            Some(1) => Some(Race::Terran),
            Some(2) => Some(Race::Zerg),
            Some(3) => Some(Race::Protoss),
            _ => None,
        }
    }

    /// Supply canonical economic pad centers in world coordinates, or an
    /// empty slice in captures without pad geometry. A remembered Town Hall
    /// can confirm occupation only at its nearest pad.
    pub fn from_histories(
        workers: EnemyWorkerEvidence,
        structures: &EnemyStructureHistory,
        base_pads: &[(f32, f32)],
    ) -> Self {
        let mut evidence = Self {
            confirmed_enemy_workers_killed: workers.confirmed_enemy_workers_killed,
            decayed_seen_enemy_workers: workers.decayed_seen_enemy_workers,
            ..Self::default()
        };
        let mut occupied_pads = HashSet::new();
        let mut geysers = Vec::new();
        for structure in structures.records() {
            let kind = structure.kind;
            let point = (structure.x, structure.y);
            if matches!(kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
                && !structure.flying
                && let Some(pad) = nearest_pad(base_pads, point)
            {
                occupied_pads.insert(pad);
            }
            if matches!(kind, 20 | 61 | 88 | 1943 | 1994 | 1995)
                && !geysers
                    .iter()
                    .any(|&other| distance_squared(point, other) <= 6.25)
            {
                geysers.push(point);
            }

            // Observed production matches seen-primary-prod-net and
            // seen-tech-prod-net, including mode aliases and unfinished buildings.
            if matches!(kind, 21 | 46 | 62 | 133 | 89) {
                evidence.seen_primary_production += 1;
            } else if matches!(
                kind,
                27 | 28 | 43 | 44 | 67 | 71 | 91 | 92 | 93 | 96 | 97 | 102 | 504
            ) {
                evidence.seen_tech_production += 1;
            }
            let tier = match kind {
                30 | 64 | 68 | 69 | 70 | 93 | 101 | 102 => 1.0,
                26 | 27 | 28 | 29 | 43 | 44 | 65 | 67 | 71 | 91 | 92 | 94 | 95 | 100 | 504 => 0.5,
                _ => 0.0,
            };
            evidence.seen_tech_tier = evidence.seen_tech_tier.max(tier);
        }
        evidence.confirmed_enemy_bases = base_pads
            .iter()
            .any(|&(x, y)| x.is_finite() && y.is_finite())
            .then_some(occupied_pads.len());
        evidence.confirmed_enemy_gases = geysers.len();
        evidence
    }

    /// Fill these scouting-owned fields in a fresh observation with the other
    /// inputs supplied by the caller. No resource or kill ledger is inferred here.
    pub fn apply_to(&self, observation: &mut OwmObservation) {
        observation.confirmed_enemy_workers_killed = f64::from(self.confirmed_enemy_workers_killed);
        observation.decayed_seen_enemy_workers = self.decayed_seen_enemy_workers;
        if let Some(bases) = self.confirmed_enemy_bases {
            observation.confirmed_enemy_bases = bases as f64;
        }
        observation.confirmed_enemy_gases = self.confirmed_enemy_gases as f64;
        observation.seen_primary_production = self.seen_primary_production as f64;
        observation.seen_tech_production = self.seen_tech_production as f64;
        observation.seen_tech_tier = observation.seen_tech_tier.max(self.seen_tech_tier);
        observation.early_aggression = self.early_aggression;
    }

    /// Return positive raw anchors with no coverage claims. A lack of
    /// sightings never establishes that the enemy main is empty.
    pub fn direct_evidence(&self) -> OpponentEvidence {
        let positive = |count: usize| (count > 0).then_some(count as f64);
        OpponentEvidence {
            confirmed_bases: self.confirmed_enemy_bases.and_then(positive),
            confirmed_gases: positive(self.confirmed_enemy_gases),
            seen_production: positive(self.seen_primary_production + self.seen_tech_production),
            ..OpponentEvidence::default()
        }
    }
}

fn nearest_pad(pads: &[(f32, f32)], point: (f32, f32)) -> Option<usize> {
    pads.iter()
        .enumerate()
        .filter_map(|(index, &pad)| {
            let distance = distance_squared(point, pad);
            // Same seven-tile tolerance as canonical-enemy-th-pt?.
            (distance <= 49.0).then_some((index, distance))
        })
        .min_by(|a, b| a.1.total_cmp(&b.1))
        .map(|(index, _)| index)
}

fn distance_squared(a: (f32, f32), b: (f32, f32)) -> f32 {
    (a.0 - b.0).powi(2) + (a.1 - b.1).powi(2)
}
