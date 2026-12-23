use std::path::Path;
use std::process::Command;

use mothman::neural::{GOAL_FEATURES, GOAL_HEADS, GoalCortex, WeightError};

const HEADER: &[u8] = b"MOTHGC01";
const PARAMETER_COUNT: usize = 2604;

fn model_bytes() -> Vec<u8> {
    let mut bytes = HEADER.to_vec();
    bytes.resize(HEADER.len() + 8 * PARAMETER_COUNT, 0);
    bytes
}

fn set_parameter(bytes: &mut [u8], index: usize, value: f64) {
    let offset = HEADER.len() + 8 * index;
    bytes[offset..offset + 8].copy_from_slice(&value.to_le_bytes());
}

#[test]
fn loader_rejects_wrong_header_lengths_and_non_finite_parameters() {
    let mut bytes = model_bytes();
    assert_eq!(
        GoalCortex::from_bytes(&bytes[..HEADER.len() - 1]).err(),
        Some(WeightError::InvalidHeader),
    );
    assert_eq!(
        GoalCortex::from_bytes(&bytes[..bytes.len() - 1]).err(),
        Some(WeightError::InvalidLength),
    );
    bytes.push(0);
    assert_eq!(
        GoalCortex::from_bytes(&bytes).err(),
        Some(WeightError::InvalidLength),
    );
    bytes.pop();
    set_parameter(&mut bytes, PARAMETER_COUNT - 1, f64::INFINITY);
    assert_eq!(
        GoalCortex::from_bytes(&bytes).err(),
        Some(WeightError::NonFiniteParameter),
    );
}

#[test]
fn prior_and_residual_both_contribute_in_head_order() {
    let mut bytes = model_bytes();
    let prior_bias = 10 * 28;
    let residual_bias = PARAMETER_COUNT - 10;
    set_parameter(&mut bytes, prior_bias, 12.0);
    set_parameter(&mut bytes, residual_bias, 8.0);
    set_parameter(&mut bytes, prior_bias + 9, -12.0);
    set_parameter(&mut bytes, residual_bias + 9, -8.0);
    let model = GoalCortex::from_bytes(&bytes).unwrap();
    let heads = model.evaluate_normalized(&[0.0; GOAL_FEATURES]);
    assert_eq!(heads.workers, 1.0);
    assert_eq!(heads.sweep, 0.0);
    assert_eq!(heads.as_array()[1..9], [0.5; 8]);
}

#[test]
fn evaluate_sanitizes_nonfinite_features_before_inference() {
    let mut bytes = model_bytes();
    set_parameter(&mut bytes, 0, 8.0);
    set_parameter(&mut bytes, 1, -5.0);
    set_parameter(&mut bytes, 2, 2.0);
    let model = GoalCortex::from_bytes(&bytes).unwrap();
    let mut features = [0.0; GOAL_FEATURES];
    features[..3].copy_from_slice(&[f64::NAN, f64::INFINITY, f64::NEG_INFINITY]);
    assert_eq!(
        model.evaluate(&features),
        model.evaluate_normalized(&[0.0; GOAL_FEATURES])
    );
}

#[derive(serde::Deserialize)]
struct RacketCase {
    name: String,
    features: [f64; GOAL_FEATURES],
    normalized: [f64; GOAL_FEATURES],
    activations: [f64; GOAL_HEADS],
}

fn racket_export(mode: &str) -> Vec<u8> {
    let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("tools/export-neural.rkt");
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
#[ignore = "needs Racket and the repository's trained weights and pro checkpoint corpus"]
fn trained_goal_cortex_matches_racket() {
    let model = GoalCortex::from_bytes(&racket_export("weights")).unwrap();
    let cases: Vec<RacketCase> = serde_json::from_slice(&racket_export("fixtures")).unwrap();
    assert!(cases.len() >= 12, "expected race and phase coverage");
    let mut max_error = 0.0_f64;
    for case in &cases {
        for (mode, actual) in [
            ("feature normalization", model.evaluate(&case.features)),
            (
                "normalized input",
                model.evaluate_normalized(&case.normalized),
            ),
        ] {
            for (head, (observed, expected)) in actual
                .as_array()
                .into_iter()
                .zip(case.activations)
                .enumerate()
            {
                let error = (observed - expected).abs();
                max_error = max_error.max(error);
                assert!(
                    error <= 1e-12,
                    "{} ({mode}), head {head}: Rust {observed}, Racket {expected}",
                    case.name
                );
            }
        }
    }
    println!(
        "{} cases, maximum absolute head error {max_error:e}",
        cases.len()
    );
}
