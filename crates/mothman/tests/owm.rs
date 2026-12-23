use std::{path::Path, process::Command};

use mothman::owm::{
    OWM_FEATURES, OWM_HEADS, OpponentEvidence, OwmPrediction, OwmStateNet, OwmWeightError,
};

const HEADER: &[u8] = b"MOTHOW01";
const PARAMETER_COUNT: usize = 3932;

fn model_bytes() -> Vec<u8> {
    let mut bytes = HEADER.to_vec();
    bytes.resize(HEADER.len() + 8 * PARAMETER_COUNT, 0);
    bytes
}

#[test]
fn validates_the_trained_weight_format() {
    let mut bytes = model_bytes();
    assert_eq!(
        OwmStateNet::from_bytes(&bytes[..HEADER.len() - 1]).err(),
        Some(OwmWeightError::InvalidHeader)
    );
    assert_eq!(
        OwmStateNet::from_bytes(&bytes[..bytes.len() - 1]).err(),
        Some(OwmWeightError::InvalidLength)
    );
    let last = bytes.len() - 8;
    bytes[last..].copy_from_slice(&f64::NAN.to_le_bytes());
    assert_eq!(
        OwmStateNet::from_bytes(&bytes).err(),
        Some(OwmWeightError::NonFiniteParameter)
    );
}

#[test]
fn normalized_vectors_are_clamped_padded_and_sanitized() {
    let mut bytes = model_bytes();
    for i in 0..4 {
        let start = HEADER.len() + 8 * i;
        bytes[start..start + 8].copy_from_slice(&1.0_f64.to_le_bytes());
    }
    let model = OwmStateNet::from_bytes(&bytes).unwrap();
    assert_eq!(model.raw_logits(&[4.0, -2.0, 0.4])[0], 0.4);
    assert_eq!(model.raw_logits(&[f64::NAN, f64::NEG_INFINITY])[0], 0.0);
    assert_eq!(model.raw_logits(&[1.0; OWM_FEATURES + 4])[0], 4.0);
}

#[test]
fn decoder_respects_evidence_caps_and_preserves_composition_simplex() {
    let model = OwmStateNet::from_bytes(&model_bytes()).unwrap();
    let ordinary = model.predict(&[], OpponentEvidence::default());
    let wiped = model.predict(
        &[],
        OpponentEvidence {
            scouted_enemy_main: true,
            ..OpponentEvidence::default()
        },
    );
    let remnant = model.predict(
        &[],
        OpponentEvidence {
            scouted_enemy_main: true,
            seen_production: Some(3.0),
            ..OpponentEvidence::default()
        },
    );
    assert_eq!(wiped.workers, 45.0 * 0.08);
    assert!(wiped.workers < remnant.workers && remnant.workers < ordinary.workers);
    assert!(wiped.army_weighted_p50 < remnant.army_weighted_p50);
    assert_eq!(wiped.upgrades, ordinary.upgrades);
    assert_eq!(ordinary.clade_shares, [0.2; 5]);

    let confirmed = model.predict(
        &[],
        OpponentEvidence {
            visible_army_weighted: Some(900.0),
            visible_army_unweighted: Some(725.5),
            confirmed_bases: Some(12.0),
            confirmed_gases: Some(15.0),
            seen_upgrades: Some(10.0),
            ..OpponentEvidence::default()
        },
    );
    assert_eq!(confirmed.bases, 8.0);
    assert_eq!(confirmed.gases, 12.0);
    assert_eq!(confirmed.upgrades, 9.0);
    assert!(confirmed.army_weighted_p80 >= confirmed.army_weighted_p50);
    assert!(confirmed.army_weighted_p50 >= 900.0);
    assert!(confirmed.army_unweighted_p50 >= 725.5);
}

#[derive(serde::Deserialize)]
struct EvidenceFixture {
    visible: Option<f64>,
    unweighted: Option<f64>,
    bases: Option<f64>,
    gases: Option<f64>,
    production: Option<f64>,
    scouted: bool,
    upgrades: Option<f64>,
}

impl From<EvidenceFixture> for OpponentEvidence {
    fn from(value: EvidenceFixture) -> Self {
        Self {
            visible_army_weighted: value.visible,
            visible_army_unweighted: value.unweighted,
            confirmed_bases: value.bases,
            confirmed_gases: value.gases,
            seen_production: value.production,
            scouted_enemy_main: value.scouted,
            seen_upgrades: value.upgrades,
        }
    }
}

#[derive(serde::Deserialize)]
struct RacketCase {
    name: String,
    features: Vec<f64>,
    evidence: EvidenceFixture,
    logits: [f64; OWM_HEADS],
    prediction: [f64; OWM_HEADS],
}

fn prediction_array(prediction: OwmPrediction) -> [f64; OWM_HEADS] {
    let [bio, mech, siege, harass, capital] = prediction.clade_shares;
    [
        prediction.workers,
        prediction.bases,
        prediction.gases,
        prediction.army_weighted_p50,
        prediction.army_weighted_p80,
        prediction.army_unweighted_p50,
        prediction.upgrades,
        bio,
        mech,
        siege,
        harass,
        capital,
    ]
}

fn racket_export(mode: &str) -> Vec<u8> {
    let exporter = Path::new(env!("CARGO_MANIFEST_DIR")).join("tools/export-owm.rkt");
    let output = Command::new("racket")
        .arg(exporter)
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

fn assert_parity(
    name: &str,
    kind: &str,
    observed: [f64; OWM_HEADS],
    expected: [f64; OWM_HEADS],
) -> f64 {
    let mut max = 0.0_f64;
    for (index, (observed, expected)) in observed.into_iter().zip(expected).enumerate() {
        let error = (observed - expected).abs();
        assert!(
            error <= 1e-12 * expected.abs().max(1.0),
            "{name}, {kind} {index}: Rust {observed}, Racket {expected}",
        );
        max = max.max(error);
    }
    max
}

#[test]
#[ignore = "needs Racket and the repository's trained weights and pro checkpoint corpus"]
fn trained_owm_logits_and_decoded_predictions_match_racket() {
    let model = OwmStateNet::from_bytes(&racket_export("weights")).unwrap();
    let cases: Vec<RacketCase> = serde_json::from_slice(&racket_export("fixtures")).unwrap();
    assert!(
        cases.len() >= 26,
        "expected replay, observation, and boundary coverage"
    );
    let count = cases.len();
    let mut max_logit_error = 0.0_f64;
    let mut max_prediction_error = 0.0_f64;
    for case in cases {
        let logits = model.raw_logits(&case.features);
        let prediction = prediction_array(model.predict(&case.features, case.evidence.into()));
        max_logit_error =
            max_logit_error.max(assert_parity(&case.name, "logit", logits, case.logits));
        max_prediction_error = max_prediction_error.max(assert_parity(
            &case.name,
            "prediction",
            prediction,
            case.prediction,
        ));
    }
    println!(
        "{count} cases, maximum absolute logit error {max_logit_error:e}, prediction error {max_prediction_error:e}"
    );
}
