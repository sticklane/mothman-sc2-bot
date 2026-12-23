//! Goal Cortex inference from the f64 parameters in lib/neural/goal-cortex-weights.rkt.
//!
//! Export the parameters with crates/mothman/tools/export-neural.rkt. The model
//! can be loaded once and shared across evaluations without mutable state.

use std::array;
use std::fmt;

mod flow;
mod potential;
pub use flow::{goal_flow, goal_flow_with_drain};
pub use potential::Potential;

pub const GOAL_FEATURES: usize = 28;
pub const GOAL_HEADS: usize = 10;
const HIDDEN_1: usize = 32;
const HIDDEN_2: usize = 32;
const FORMAT: &[u8] = b"MOTHGC01";
const PARAMETER_COUNT: usize = GOAL_HEADS * (GOAL_FEATURES + 1)
    + HIDDEN_1 * (GOAL_FEATURES + 1)
    + HIDDEN_2 * (HIDDEN_1 + 1)
    + GOAL_HEADS * (HIDDEN_2 + 1);

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct GoalActivations {
    pub workers: f64,
    pub expand: f64,
    pub tech: f64,
    pub upgrades: f64,
    pub infra: f64,
    pub army: f64,
    pub push: f64,
    pub hold: f64,
    pub retreat: f64,
    pub sweep: f64,
}

impl GoalActivations {
    pub fn as_array(self) -> [f64; GOAL_HEADS] {
        [
            self.workers,
            self.expand,
            self.tech,
            self.upgrades,
            self.infra,
            self.army,
            self.push,
            self.hold,
            self.retreat,
            self.sweep,
        ]
    }
}

pub struct GoalCortex {
    prior: Dense<GOAL_FEATURES, GOAL_HEADS>,
    hidden_1: Dense<GOAL_FEATURES, HIDDEN_1>,
    hidden_2: Dense<HIDDEN_1, HIDDEN_2>,
    residual: Dense<HIDDEN_2, GOAL_HEADS>,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum WeightError {
    InvalidHeader,
    InvalidLength,
    NonFiniteParameter,
}

impl fmt::Display for WeightError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let message = match self {
            Self::InvalidHeader => "invalid Goal Cortex weight format",
            Self::InvalidLength => "incorrect Goal Cortex parameter count",
            Self::NonFiniteParameter => "Goal Cortex parameters must be finite",
        };
        f.write_str(message)
    }
}

impl std::error::Error for WeightError {}

impl GoalCortex {
    /// Read the versioned export of the Racket weights. Each dense layer stores
    /// row-major f64 weights followed by its f64 biases, all little-endian.
    pub fn from_bytes(bytes: &[u8]) -> Result<Self, WeightError> {
        let payload = bytes
            .strip_prefix(FORMAT)
            .ok_or(WeightError::InvalidHeader)?;
        if payload.len() != PARAMETER_COUNT * size_of::<f64>() {
            return Err(WeightError::InvalidLength);
        }
        let mut parameters = payload
            .as_chunks::<8>()
            .0
            .iter()
            .copied()
            .map(f64::from_le_bytes);
        if parameters.clone().any(|value| !value.is_finite()) {
            return Err(WeightError::NonFiniteParameter);
        }

        Ok(Self {
            prior: Dense::read(&mut parameters),
            hidden_1: Dense::read(&mut parameters),
            hidden_2: Dense::read(&mut parameters),
            residual: Dense::read(&mut parameters),
        })
    }

    /// Evaluate features in the order of the Racket `goal-features` struct.
    /// This applies the same clipping and non-finite fallback as
    /// `goal-features->flvector`. Deriving features from game state is a separate
    /// step. Inputs already normalized by the Racket path can go directly to
    /// `evaluate_normalized`.
    pub fn evaluate(&self, features: &[f64; GOAL_FEATURES]) -> GoalActivations {
        let normalized = array::from_fn(|index| {
            let value = features[index];
            if !value.is_finite() {
                return 0.0;
            }
            match index {
                0 => value.clamp(0.0, 1.5),
                1 => value.clamp(0.0, 1.2),
                7 | 12 | 13 | 15 | 16 | 19 => value.clamp(-1.0, 1.0),
                _ => value.clamp(0.0, 1.0),
            }
        });
        self.evaluate_normalized(&normalized)
    }

    /// Forward pass equivalent to Racket's `evaluate-goal-cortex-flvec`.
    /// Expects pre-normalized inputs.
    pub fn evaluate_normalized(&self, features: &[f64; GOAL_FEATURES]) -> GoalActivations {
        let hidden_1 = self.hidden_1.apply(features).map(gelu);
        let hidden_2 = self.hidden_2.apply(&hidden_1).map(gelu);
        let prior = self.prior.apply(features);
        let residual = self.residual.apply(&hidden_2);
        let [
            workers,
            expand,
            tech,
            upgrades,
            infra,
            army,
            push,
            hold,
            retreat,
            sweep,
        ] = array::from_fn(|head| sigmoid(prior[head] + residual[head]));
        GoalActivations {
            workers,
            expand,
            tech,
            upgrades,
            infra,
            army,
            push,
            hold,
            retreat,
            sweep,
        }
    }
}

struct Dense<const INPUTS: usize, const OUTPUTS: usize> {
    weights: [[f64; INPUTS]; OUTPUTS],
    biases: [f64; OUTPUTS],
}

impl<const INPUTS: usize, const OUTPUTS: usize> Dense<INPUTS, OUTPUTS> {
    fn read(parameters: &mut impl Iterator<Item = f64>) -> Self {
        let mut read = |_| parameters.next().expect("validated parameter count");
        Self {
            weights: array::from_fn(|_| array::from_fn(&mut read)),
            biases: array::from_fn(read),
        }
    }

    fn apply(&self, inputs: &[f64; INPUTS]) -> [f64; OUTPUTS] {
        array::from_fn(|row| {
            self.weights[row]
                .iter()
                .zip(inputs)
                .fold(self.biases[row], |acc, (&weight, &input)| {
                    acc + weight * input
                })
        })
    }
}

fn gelu(x: f64) -> f64 {
    if x >= 10.0 {
        return x;
    }
    if x <= -10.0 {
        return 0.0;
    }

    let x_cubed = x * (x * x);
    let inner = 0.7978845608028654 * (x + 0.044715 * x_cubed);
    // Preserve the exponential approximation and operation order used in Racket.
    let e2 = (-2.0 * inner.clamp(-15.0, 15.0)).exp();
    let tanh = (1.0 - e2) / (1.0 + e2);
    0.5 * (x * (1.0 + tanh))
}

fn sigmoid(x: f64) -> f64 {
    if x >= 20.0 {
        return 1.0;
    }
    if x <= -20.0 {
        return 0.0;
    }

    1.0 / (1.0 + (0.0 - x).exp())
}
