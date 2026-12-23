use std::{path::Path, process::Command};

use mothman::neural::{GOAL_FEATURES, Potential, WeightError};

const HEADER: &[u8] = b"MOTHPH01";
const WEIGHT_BYTES: usize = 6008;

#[test]
fn potential_rejects_wrong_header_length_and_nonfinite_weights() {
    let mut bytes = HEADER.to_vec();
    bytes.resize(WEIGHT_BYTES, 0);
    assert!(Potential::from_bytes(&bytes).is_ok());
    assert_eq!(
        Potential::from_bytes(&bytes[1..]).err(),
        Some(WeightError::InvalidHeader),
    );
    assert_eq!(
        Potential::from_bytes(&bytes[..WEIGHT_BYTES - 1]).err(),
        Some(WeightError::InvalidLength),
    );
    bytes.push(0);
    assert_eq!(
        Potential::from_bytes(&bytes).err(),
        Some(WeightError::InvalidLength),
    );
    bytes.pop();
    bytes[WEIGHT_BYTES - 8..].copy_from_slice(&f64::INFINITY.to_le_bytes());
    assert_eq!(
        Potential::from_bytes(&bytes).err(),
        Some(WeightError::NonFiniteParameter),
    );
}

#[test]
fn potential_combines_prior_and_hidden_gradients_in_worker_price() {
    let mut bytes = HEADER.to_vec();
    bytes.resize(WEIGHT_BYTES, 0);
    // Cancel the positive hidden activation with the readout bias to isolate
    // the worker derivative around zero potential.
    let hidden_width = 24;
    let hidden_weights = GOAL_FEATURES + 1;
    let hidden_biases = hidden_weights + GOAL_FEATURES * hidden_width;
    let readout_weights = hidden_biases + hidden_width;
    let readout_bias = readout_weights + hidden_width;
    for (index, value) in [
        (0, 0.5_f64),
        (1, -0.25),
        (hidden_weights, 2.0),
        (hidden_biases, 10.0),
        (readout_weights, 0.125),
        (readout_bias, -1.25),
    ] {
        let offset = HEADER.len() + 8 * index;
        bytes[offset..offset + 8].copy_from_slice(&value.to_le_bytes());
    }
    let model = Potential::from_bytes(&bytes).unwrap();
    let mut features = [0.0; GOAL_FEATURES];
    features[10] = 1.0;
    let [workers, minerals, gas, tech, army] = model.shadow_prices(&features);
    assert!((workers - (0.5 + 0.125 * 2.0 - 0.65 * 0.25)).abs() <= 1e-12);
    assert_eq!([minerals, gas, tech, army], [0.0; 4]);
}

#[derive(serde::Deserialize)]
struct RacketCase {
    name: String,
    normalized: [f64; GOAL_FEATURES],
    shadow_prices: [f64; 5],
}

fn racket_export(mode: &str) -> Vec<u8> {
    let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("tools/export-potential.rkt");
    let output = Command::new("racket")
        .arg(script)
        .arg(mode)
        .output()
        .expect("Racket must be installed for the differential test");
    assert!(
        output.status.success(),
        "{mode}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    output.stdout
}

#[test]
#[ignore = "needs Racket and the repository's trained weights"]
fn trained_prices_match_independent_racket_evaluation() {
    let weights = racket_export("weights");
    assert_eq!(weights.len(), WEIGHT_BYTES);
    let model = Potential::from_bytes(&weights).unwrap();
    let cases: Vec<RacketCase> = serde_json::from_slice(&racket_export("fixtures")).unwrap();
    assert_eq!(cases.len(), 14);
    let mut max_error = 0.0_f64;
    for case in &cases {
        let actual = model.shadow_prices(&case.normalized);
        for (index, (observed, expected)) in actual.into_iter().zip(case.shadow_prices).enumerate()
        {
            let error = (observed - expected).abs();
            max_error = max_error.max(error);
            assert!(
                error <= 1e-12,
                "{} price {index}: Rust {observed}, Racket {expected}",
                case.name,
            );
        }
    }
    println!(
        "{} cases, maximum absolute price error {max_error:e}",
        cases.len()
    );
}
