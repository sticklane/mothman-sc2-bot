use super::{Dense, GOAL_FEATURES, WeightError};

const FORMAT: &[u8] = b"MOTHPH01";
const HIDDEN: usize = 24;
const PARAMETER_COUNT: usize = (GOAL_FEATURES + 1) * (HIDDEN + 1) + HIDDEN + 1;

/// Goal Cortex state potential and its five directional shadow prices.
pub struct Potential {
    prior: Dense<GOAL_FEATURES, 1>,
    hidden: Dense<GOAL_FEATURES, HIDDEN>,
    readout: Dense<HIDDEN, 1>,
}

impl Potential {
    /// Read the versioned Racket export in prior, hidden, and readout order.
    /// Each layer stores row-major f64 weights followed by its f64 biases.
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
            hidden: Dense::read(&mut parameters),
            readout: Dense::read(&mut parameters),
        })
    }

    /// Evaluate workers, mineral bank, gas bank, tech, and army parity prices
    /// from the normalized features used by the goal activation model.
    pub fn shadow_prices(&self, features: &[f64; GOAL_FEATURES]) -> [f64; 5] {
        let [prior] = self.prior.apply(features);
        let mut residual = self.readout.biases[0];
        let mut hidden_gradients = [0.0; HIDDEN];
        for ((input, output_weight), gradient) in self
            .hidden
            .apply(features)
            .into_iter()
            .zip(self.readout.weights[0])
            .zip(&mut hidden_gradients)
        {
            let (activation, derivative) = gelu_with_gradient(input);
            residual += output_weight * activation;
            *gradient = output_weight * derivative;
        }
        let derivative = |column| {
            self.hidden.weights.iter().zip(hidden_gradients).fold(
                self.prior.weights[0][column],
                |value, (weights, gradient)| value + gradient * weights[column],
            )
        };

        let saturation_excess = (features[0] - 0.96).max(0.0);
        let worker_cap_excess = (features[1] - 0.92).max(0.0);
        let oversaturation = 0.85 * (saturation_excess * saturation_excess)
            + 0.75 * (worker_cap_excess * worker_cap_excess);
        let mineral_excess = (features[2] - 0.55).max(0.0);
        let gas_bank = features[3];
        let tier_two = features[10];
        let upgrade_parity = features[12];
        let aa_deficit = features[13];
        let gas_need = 0.28 * (1.0 - tier_two).max(0.0)
            + (0.34 * aa_deficit.max(0.0) + 0.24 * (-upgrade_parity).max(0.0));
        let gas_liquidity = gas_bank * (1.0 - 0.35 * gas_bank);
        let hoarding = 0.16 * ((mineral_excess * mineral_excess) * (1.0 - gas_bank));
        let potential = bounded_tanh(
            (prior + residual + gas_need * gas_liquidity) - (oversaturation + hoarding),
        );
        let potential_slope = 1.0 - potential * potential;

        let saturation_slope = derivative(0) - 1.70 * saturation_excess;
        let worker_cap_slope = derivative(1) - 1.50 * worker_cap_excess;
        let worker_slope = saturation_slope + 0.65 * worker_cap_slope;
        let mineral_slope = derivative(2) - 0.32 * (mineral_excess * (1.0 - gas_bank));
        let gas_slope = derivative(3)
            + (gas_need * (1.0 - 0.70 * gas_bank) + 0.16 * (mineral_excess * mineral_excess));
        let tech_slope = derivative(10)
            - if tier_two < 1.0 {
                0.28 * gas_liquidity
            } else {
                0.0
            };
        let upgrade_slope = derivative(12)
            - if upgrade_parity < 0.0 {
                0.24 * gas_liquidity
            } else {
                0.0
            };
        let tech_mean = (tech_slope + (derivative(11) + upgrade_slope)) / 3.0;
        let army_slope =
            0.60 * derivative(14) + (derivative(15) + (derivative(16) + derivative(19)));
        [
            worker_slope,
            mineral_slope,
            gas_slope,
            tech_mean,
            army_slope,
        ]
        .map(|slope| potential_slope * slope)
    }
}

fn gelu_with_gradient(x: f64) -> (f64, f64) {
    if x >= 10.0 {
        return (x, 1.0);
    }
    if x <= -10.0 {
        return (0.0, 0.0);
    }

    let squared = x * x;
    let scale = 0.7978845608028654;
    let inner = scale * (x + 0.044715 * (x * squared));
    let tanh = tanh_from_exp(inner.clamp(-15.0, 15.0));
    let inner_slope = scale * (1.0 + 0.134145 * squared);
    let activation = 0.5 * (x * (1.0 + tanh));
    let gradient = 0.5 * (1.0 + tanh) + 0.5 * (x * ((1.0 - tanh * tanh) * inner_slope));
    (activation, gradient)
}

fn bounded_tanh(x: f64) -> f64 {
    if x >= 15.0 {
        return 1.0;
    }
    if x <= -15.0 {
        return -1.0;
    }
    tanh_from_exp(x)
}

fn tanh_from_exp(x: f64) -> f64 {
    let exponential = (-2.0 * x).exp();
    (1.0 - exponential) / (1.0 + exponential)
}
