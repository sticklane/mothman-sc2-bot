use super::GoalActivations;

/// Allocate macro resources among workers, expansion, army, primary
/// infrastructure, tech infrastructure, and upgrades, in that order.
///
/// This is the features-only path of the Racket `goal-flow-simplex`, with
/// the default temperature and no optional attrition or drain overrides.
pub fn goal_flow(acts: &GoalActivations, features: &[f64; 28]) -> [f64; 6] {
    let (mineral_bank, gas_bank, total_drain) = (features[2], features[3], features[4]);
    let gas_drain = 1.65 * (total_drain * (1.0 - 0.55 * gas_bank));
    let mineral_drain = 1.45 * total_drain;
    flow(acts, mineral_bank, gas_bank, gas_drain, mineral_drain)
}

/// Allocate macro resources using explicit gas and mineral drain ratios.
/// Negative ratios are treated as zero, as in Racket's `goal-flow-simplex`.
pub fn goal_flow_with_drain(
    acts: &GoalActivations,
    features: &[f64; 28],
    gas_drain: f64,
    mineral_drain: f64,
) -> [f64; 6] {
    flow(
        acts,
        features[2],
        features[3],
        gas_drain.max(0.0),
        mineral_drain.max(0.0),
    )
}

fn flow(
    acts: &GoalActivations,
    mineral_bank: f64,
    gas_bank: f64,
    gas_drain: f64,
    mineral_drain: f64,
) -> [f64; 6] {
    let gas_cap = 0.95 + 0.65 * gas_bank;
    let excess_gas_drain = (gas_drain - gas_cap).max(0.0);
    let gas_liquidity =
        0.22 + 0.78 * saturated_tanh(3.20 * gas_bank + 0.85 * (1.15 - gas_drain).max(0.0));
    let tech_infra_factor = ((-2.35 * excess_gas_drain).exp() * gas_liquidity).clamp(0.002, 1.0);
    let upgrade_factor =
        ((-1.75 * excess_gas_drain).exp() * (0.25 + 0.75 * gas_liquidity)).clamp(0.005, 1.0);
    let gas_tight = 1.0 - tech_infra_factor;
    let excess_mineral_drain = (mineral_drain - (1.25 + 0.55 * mineral_bank)).max(0.0);
    let primary_infra_factor = (-1.10 * excess_mineral_drain).exp()
        * (0.50 + 0.75 * (mineral_bank * (0.40 + 0.60 * gas_tight)));

    let tech = log_odds(acts.tech);
    let primary_infra = log_odds(acts.infra);
    let logits = [
        log_odds(acts.workers),
        log_odds(acts.expand),
        log_odds(acts.army),
        primary_infra,
        0.55 * tech + 0.45 * primary_infra,
        0.30 * tech + 0.70 * log_odds(acts.upgrades),
    ];
    let logit_max = logits.into_iter().fold(f64::NEG_INFINITY, f64::max);
    let [workers, expand, army, primary_infra, tech_infra, upgrades] =
        logits.map(|logit| (logit - logit_max).clamp(-40.0, 0.0).exp());

    let expand = expand * (1.0 + 0.35 * (mineral_bank * gas_tight));
    let army = army * (1.0 + 0.50 * gas_tight);
    let primary_infra = primary_infra * primary_infra_factor;
    let tech_infra = tech_infra_factor * tech_infra;
    let upgrades = upgrade_factor * upgrades;
    let total =
        ((workers + expand) + ((army + primary_infra) + (tech_infra + upgrades))).max(1e-12);

    let mut flow =
        [workers, expand, army, primary_infra, tech_infra, upgrades].map(|mass| mass / total);
    let mut largest = 0;
    for i in 1..flow.len() {
        if flow[i] > flow[largest] {
            largest = i;
        }
    }
    // Apply the residual to the first largest entry, as in Racket.
    let sum = flow.into_iter().sum::<f64>();
    flow[largest] = (flow[largest] - (sum - 1.0)).max(0.0);
    flow
}

fn log_odds(activation: f64) -> f64 {
    let p = activation.clamp(1e-6, 0.999999);
    (p / (1.0 - p)).ln()
}

fn saturated_tanh(value: f64) -> f64 {
    if value >= 15.0 {
        1.0
    } else if value <= -15.0 {
        -1.0
    } else {
        let exp = (-2.0 * value).exp();
        (1.0 - exp) / (1.0 + exp)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn explicit_drains_replace_the_facility_prior() {
        let acts = GoalActivations {
            workers: 0.5,
            expand: 0.5,
            tech: 0.5,
            upgrades: 0.5,
            infra: 0.5,
            army: 0.5,
            push: 0.0,
            hold: 0.0,
            retreat: 0.0,
            sweep: 0.0,
        };
        let mut features = [0.0; 28];
        features[2] = 0.4;
        features[3] = 0.2;
        let idle = goal_flow_with_drain(&acts, &features, 0.0, 0.0);
        assert_eq!(goal_flow(&acts, &features), idle);
        features[4] = 1.0;
        assert_eq!(goal_flow_with_drain(&acts, &features, -1.0, -0.5), idle);
        assert_eq!(goal_flow_with_drain(&acts, &features, 0.0, 0.0), idle);
        assert_ne!(goal_flow(&acts, &features), idle);

        // Reference values from Racket's goal-flow-simplex with explicit drain ratios.
        let cases = [
            (
                3.0,
                0.0,
                [
                    0.22385390840805197,
                    0.25496620300757034,
                    0.33496924626347474,
                    0.17879094484094438,
                    0.0016232326972066458,
                    0.005796464782752018,
                ],
            ),
            (
                0.0,
                3.0,
                [
                    0.19795682532144898,
                    0.19959407299077228,
                    0.20380413842617512,
                    0.023196908485247084,
                    0.1862621991119967,
                    0.18918585566435978,
                ],
            ),
        ];
        for (gas, mineral, expected) in cases {
            let shares = goal_flow_with_drain(&acts, &features, gas, mineral);
            for (actual, expected) in shares.into_iter().zip(expected) {
                assert!((actual - expected).abs() <= 1e-15, "{actual} != {expected}");
            }
            assert!((shares.into_iter().sum::<f64>() - 1.0).abs() <= f64::EPSILON);
        }
    }

    #[test]
    fn matches_features_only_racket_flow() {
        // The first case uses the trained-goal-and-flow activations from
        // export-larva.rkt. The remaining cases vary drain, bank, and logits.
        let cases = [
            (
                [
                    0.11500212532268905,
                    0.07218931965294864,
                    0.36006795715832296,
                    0.1331184999105226,
                    0.4329512745689654,
                    0.9897043521502608,
                ],
                [0.45, 0.1, 0.3],
                [
                    0.001201118659157645,
                    0.0007442471295878685,
                    0.986863211960437,
                    0.004797713291288402,
                    0.004646035495119773,
                    0.0017476734644093388,
                ],
            ),
            (
                [0.5, 0.5, 0.5, 0.5, 0.5, 0.5],
                [0.0, 0.0, 1.0],
                [
                    0.2472554504972303,
                    0.2472554504972303,
                    0.36563360084767393,
                    0.09921357346135418,
                    0.010499149796343232,
                    0.030142774900168083,
                ],
            ),
            (
                [0.5, 0.5, 0.5, 0.5, 0.5, 0.5],
                [1.0, 1.0, 0.0],
                [
                    0.17241870061068215,
                    0.17244083892109274,
                    0.1724503267684116,
                    0.1379634240305022,
                    0.17235544829522326,
                    0.17237126137408798,
                ],
            ),
            (
                [0.0, 1.0, 1.0, 0.0, 1.0, 0.0],
                [0.9, 0.1, 1.0],
                [
                    3.9589022690051155e-13,
                    0.50457988767653,
                    5.684150998399034e-13,
                    0.4445797326207183,
                    0.050840379339354765,
                    3.624326183309178e-10,
                ],
            ),
            (
                [0.7, 0.5, 0.9, 0.3, 0.8, 0.6],
                [0.2, 0.0, 0.0],
                [
                    0.17604187625625145,
                    0.0764682002582358,
                    0.12411636897937002,
                    0.17425456507131293,
                    0.38021438778949046,
                    0.06890460164533921,
                ],
            ),
        ];
        for ([workers, expand, tech, upgrades, infra, army], banks, expected) in cases {
            let acts = GoalActivations {
                workers,
                expand,
                tech,
                upgrades,
                infra,
                army,
                push: 0.0,
                hold: 0.0,
                retreat: 0.0,
                sweep: 0.0,
            };
            let mut features = [0.0; 28];
            features[2..5].copy_from_slice(&banks);
            let actual = goal_flow(&acts, &features);
            for (actual, expected) in actual.into_iter().zip(expected) {
                assert!((actual - expected).abs() <= 1e-15, "{actual} != {expected}");
            }
            assert!((actual.into_iter().sum::<f64>() - 1.0).abs() <= f64::EPSILON);
        }
    }
}
