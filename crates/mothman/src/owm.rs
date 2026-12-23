//! Inference and physical decoding for lib/neural/owm-state-net.rkt.
//!
//! Load the trained Racket export from crates/mothman/tools/export-owm.rkt.
//! The caller supplies causal, normalized observations and optional direct
//! evidence. Belief blending and observation tracking live outside this model.

use std::{array, fmt};

pub const OWM_FEATURES: usize = 32;
pub const OWM_HEADS: usize = 12;
pub const OWM_CLADES: [&str; 5] = [
    "bio-light",
    "armored-mech-robo",
    "splash-siege",
    "flyer-harass",
    "capital-air",
];

const HIDDEN_1: usize = 48;
const HIDDEN_2: usize = 32;
const FORMAT: &[u8] = b"MOTHOW01";
const PARAMETER_COUNT: usize = OWM_HEADS * (OWM_FEATURES + 1)
    + HIDDEN_1 * (OWM_FEATURES + 1)
    + HIDDEN_2 * (HIDDEN_1 + 1)
    + OWM_HEADS * HIDDEN_2;

#[derive(Clone, Copy, Debug, Default)]
pub struct OpponentEvidence {
    pub visible_army_weighted: Option<f64>,
    pub visible_army_unweighted: Option<f64>,
    pub confirmed_bases: Option<f64>,
    pub confirmed_gases: Option<f64>,
    pub seen_production: Option<f64>,
    pub scouted_enemy_main: bool,
    pub seen_upgrades: Option<f64>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct OwmPrediction {
    pub workers: f64,
    pub bases: f64,
    pub gases: f64,
    pub army_weighted_p50: f64,
    pub army_weighted_p80: f64,
    pub army_unweighted_p50: f64,
    pub upgrades: f64,
    /// Shares in OWM_CLADES order.
    pub clade_shares: [f64; OWM_CLADES.len()],
}

pub struct OwmStateNet {
    skip: Dense<OWM_FEATURES, OWM_HEADS>,
    hidden_1: Dense<OWM_FEATURES, HIDDEN_1>,
    hidden_2: Dense<HIDDEN_1, HIDDEN_2>,
    residual: [[f64; HIDDEN_2]; OWM_HEADS],
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum OwmWeightError {
    InvalidHeader,
    InvalidLength,
    NonFiniteParameter,
}

impl fmt::Display for OwmWeightError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::InvalidHeader => "invalid OWM state model weight format",
            Self::InvalidLength => "incorrect OWM state model parameter count",
            Self::NonFiniteParameter => "OWM state model parameters must be finite",
        })
    }
}

impl std::error::Error for OwmWeightError {}

impl OwmStateNet {
    /// Read row-major f64 tensors from the versioned little-endian export.
    pub fn from_bytes(bytes: &[u8]) -> Result<Self, OwmWeightError> {
        let payload = bytes
            .strip_prefix(FORMAT)
            .ok_or(OwmWeightError::InvalidHeader)?;
        if payload.len() != PARAMETER_COUNT * size_of::<f64>() {
            return Err(OwmWeightError::InvalidLength);
        }
        let mut parameters = payload
            .as_chunks::<8>()
            .0
            .iter()
            .copied()
            .map(f64::from_le_bytes);
        if parameters.clone().any(|value| !value.is_finite()) {
            return Err(OwmWeightError::NonFiniteParameter);
        }
        let mut read = |_| parameters.next().expect("validated OWM parameter count");
        Ok(Self {
            skip: Dense::read(&mut read),
            hidden_1: Dense::read(&mut read),
            hidden_2: Dense::read(&mut read),
            residual: array::from_fn(|_| array::from_fn(&mut read)),
        })
    }

    /// Features use the ordering of the Racket owm-obs-features record and
    /// the normalization of its flvector entry point. Missing values are zero.
    pub fn raw_logits(&self, normalized: &[f64]) -> [f64; OWM_HEADS] {
        self.forward(&sanitize(normalized))
    }

    pub fn predict(&self, normalized: &[f64], evidence: OpponentEvidence) -> OwmPrediction {
        let x = sanitize(normalized);
        let z = self.forward(&x).map(finite);
        decode(&z, &x, evidence)
    }

    pub fn predict_observation(&self, observation: &OwmObservation) -> OwmPrediction {
        self.predict(&observation.features(), observation.direct_evidence())
    }

    fn forward(&self, x: &[f64; OWM_FEATURES]) -> [f64; OWM_HEADS] {
        let h1 = self.hidden_1.apply(x).map(gelu);
        let h2 = self.hidden_2.apply(&h1).map(gelu);
        let skip = self.skip.apply(x);
        array::from_fn(|head| dot(&self.residual[head], &h2, skip[head]))
    }
}

struct Dense<const INPUTS: usize, const OUTPUTS: usize> {
    weights: [[f64; INPUTS]; OUTPUTS],
    biases: [f64; OUTPUTS],
}

impl<const INPUTS: usize, const OUTPUTS: usize> Dense<INPUTS, OUTPUTS> {
    fn read(read: &mut impl FnMut(usize) -> f64) -> Self {
        Self {
            weights: array::from_fn(|_| array::from_fn(&mut *read)),
            biases: array::from_fn(read),
        }
    }

    fn apply(&self, inputs: &[f64; INPUTS]) -> [f64; OUTPUTS] {
        array::from_fn(|row| dot(&self.weights[row], inputs, self.biases[row]))
    }
}

fn dot<const N: usize>(weights: &[f64; N], inputs: &[f64; N], bias: f64) -> f64 {
    weights
        .iter()
        .zip(inputs)
        .fold(bias, |acc, (&weight, &input)| acc + weight * input)
}

fn finite(x: f64) -> f64 {
    if x.is_finite() { x } else { 0.0 }
}

fn sanitize(x: &[f64]) -> [f64; OWM_FEATURES] {
    array::from_fn(|i| finite(x.get(i).copied().unwrap_or(0.0)).clamp(-1.5, 1.5))
}

fn decode(
    z: &[f64; OWM_HEADS],
    x: &[f64; OWM_FEATURES],
    evidence: OpponentEvidence,
) -> OwmPrediction {
    let visible = nonnegative(evidence.visible_army_weighted, || {
        let c = x[24].clamp(0.0, 0.9999);
        4000.0 * (0.5 * ((1.0 + c) / (1.0 - c)).ln())
    });
    let unweighted = nonnegative(evidence.visible_army_unweighted, || {
        (0.82 * visible).round_ties_even()
    });
    let bases = nonnegative(evidence.confirmed_bases, || 6.0 * x[14]).clamp(0.0, 8.0);
    let gases = nonnegative(evidence.confirmed_gases, || 8.0 * x[17]).clamp(0.0, 12.0);
    let production = nonnegative(evidence.seen_production, || 8.0 * x[20] + 6.0 * x[21]);
    let upgrades = nonnegative(evidence.seen_upgrades, || 6.0 * x[23]).clamp(0.0, 9.0);
    let alive = if !evidence.scouted_enemy_main || bases > 0.0 {
        1.0
    } else {
        0.08 + 0.22 * tanh(0.5 * production)
    };

    let unseen = alive * (softplus(z[3]).clamp(0.0, 9.8).exp() - 1.0);
    let spread = alive * (softplus(z[4]).clamp(0.0, 9.5).exp() - 1.0);
    let ratio = (2.0 / 3.0) + (1.0 / 3.0) * sigmoid(z[5]);
    let army_weighted_p50 = visible + unseen;

    OwmPrediction {
        workers: (alive * (90.0 * sigmoid(z[0]))).clamp(0.0, 90.0),
        bases: (alive * (8.0 * sigmoid(z[1]))).clamp(bases, 8.0),
        gases: (alive * (12.0 * sigmoid(z[2]))).clamp(gases, 12.0),
        army_weighted_p50,
        army_weighted_p80: army_weighted_p50 + spread,
        army_unweighted_p50: (unweighted + unseen * ratio)
            .round_ties_even()
            .max(unweighted),
        upgrades: (9.0 * sigmoid(z[6])).clamp(upgrades, 9.0),
        clade_shares: clades(z[7..].try_into().expect("five clade logits")),
    }
}

fn nonnegative(value: Option<f64>, fallback: impl FnOnce() -> f64) -> f64 {
    value.map(finite).unwrap_or_else(fallback).max(0.0)
}

fn clades(z: [f64; OWM_CLADES.len()]) -> [f64; OWM_CLADES.len()] {
    let max = z.into_iter().fold(f64::NEG_INFINITY, f64::max);
    let exps = z.map(|value| (value - max).clamp(-40.0, 0.0).exp());
    let [e0, e1, e2, e3, e4] = exps;
    let sum = ((e0 + e1) + (e2 + e3)) + e4;
    exps.map(|value| value / sum)
}

fn sigmoid(x: f64) -> f64 {
    if x >= 20.0 {
        1.0
    } else if x <= -20.0 {
        0.0
    } else {
        1.0 / (1.0 + (0.0 - x).exp())
    }
}

fn softplus(x: f64) -> f64 {
    if x >= 20.0 {
        x
    } else if x <= -20.0 {
        x.exp()
    } else {
        x.max(0.0) + (1.0 + (0.0 - x.abs()).exp()).ln()
    }
}

fn tanh(x: f64) -> f64 {
    if x >= 15.0 {
        1.0
    } else if x <= -15.0 {
        -1.0
    } else {
        let e2 = (-2.0 * x).exp();
        (1.0 - e2) / (1.0 + e2)
    }
}

fn gelu(x: f64) -> f64 {
    if x >= 10.0 {
        x
    } else if x <= -10.0 {
        0.0
    } else {
        let inner = 0.7978845608028654 * (x + 0.044715 * (x * (x * x)));
        0.5 * (x * (1.0 + tanh(inner)))
    }
}

mod aggression;
mod army;
mod belief;
mod contacts;
mod history;
mod observations;
mod scouting;
mod structures;

pub use aggression::{OwmAggressionHistory, retain_rush};
pub use army::OwmVisibleArmy;
pub use contacts::OwmContactHistory;
pub use observations::OwmObservation;

pub use belief::{
    AnalyticArmy, AnalyticEconomy, AttritionEvidence, BaseWorkerScouting, BeliefInput,
    NegativeScouting, OpponentBelief, ScoutingEvidence, reconcile,
};

pub use history::{EnemyWorkerEvidence, EnemyWorkerHistory};
pub use scouting::OwmScouting;
pub use structures::{EnemyStructure, EnemyStructureEvidence, EnemyStructureHistory};
