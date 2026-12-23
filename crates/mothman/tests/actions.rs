use mothman::actions::{
    Action, ActionAck, ActionCodecError, ActionError, ActionResult, Target, decode_action_errors,
    encode_request,
};
use serde_json::Value;
use std::process::Command;

#[test]
fn rejects_invalid_actions_without_emitting_a_partial_batch() {
    let cancel = Action::UnitCommand {
        ability: 3659,
        target: Target::None,
        tags: vec![42],
        queue: false,
    };
    assert!(matches!(
        encode_request(&[], None),
        Err(ActionCodecError::EmptyBatch)
    ));
    for invalid in [
        Action::UnitCommand {
            ability: u32::MAX,
            target: Target::None,
            tags: vec![1],
            queue: false,
        },
        Action::UnitCommand {
            ability: 23,
            target: Target::Unit(0),
            tags: vec![1],
            queue: false,
        },
        Action::UnitCommand {
            ability: 23,
            target: Target::Unit(1),
            tags: vec![],
            queue: false,
        },
        Action::UnitCommand {
            ability: 23,
            target: Target::Unit(1),
            tags: vec![0],
            queue: false,
        },
        Action::UnitCommand {
            ability: 16,
            target: Target::Point {
                x: f32::NEG_INFINITY,
                y: 0.0,
            },
            tags: vec![1],
            queue: false,
        },
        Action::CameraMove {
            x: f32::NAN,
            y: 0.0,
            z: 0.0,
        },
    ] {
        assert!(matches!(
            encode_request(&[cancel.clone(), invalid], Some(42)),
            Err(ActionCodecError::InvalidAction { index: 1, .. })
        ));
    }
}

#[test]
fn missing_mismatched_and_failed_results_never_acknowledge_success() {
    assert!(matches!(
        ActionAck::decode(&[], None, 1),
        Err(ActionCodecError::MissingResponse(_))
    ));
    // ResponseAction with Success followed by SC2 request ID 12.
    let response = [0x5a, 2, 8, 1, 0x88, 6, 12];
    assert!(matches!(
        ActionAck::decode(&response, Some(13), 1),
        Err(ActionCodecError::RequestId {
            expected: Some(13),
            actual: Some(12)
        })
    ));
    assert!(matches!(
        ActionAck::decode(&response[..4], Some(12), 1),
        Err(ActionCodecError::RequestId {
            expected: Some(12),
            actual: None
        })
    ));
    assert!(matches!(
        ActionAck::decode(&response, Some(12), 2),
        Err(ActionCodecError::ResultCount {
            expected: 2,
            actual: 1
        })
    ));
    assert!(matches!(
        ActionAck::decode(&[0x5a, 0], None, 1),
        Err(ActionCodecError::ResultCount {
            expected: 1,
            actual: 0
        })
    ));
    assert!(matches!(
        ActionAck::decode(&[0x5a, 2, 8], None, 1),
        Err(ActionCodecError::Protobuf(_))
    ));
    assert!(ActionAck::decode(&response, Some(12), 1).unwrap().results[0].accepted());
    assert!(
        !ActionAck::decode(&[0x5a, 2, 8, 3], None, 1)
            .unwrap()
            .results[0]
            .accepted()
    );
    assert!(
        !ActionAck::decode(&[0x5a, 2, 8, 0], None, 1)
            .unwrap()
            .results[0]
            .accepted()
    );
}

fn bytes(value: &Value) -> Vec<u8> {
    value
        .as_array()
        .unwrap()
        .iter()
        .map(|byte| byte.as_u64().unwrap() as u8)
        .collect()
}

#[test]
#[ignore = "requires PYTHONPATH with s2clientprotocol"]
fn actions_match_python() {
    let oracle = Command::new("python3")
        .args(["-c", include_str!("actions_oracle.py")])
        .env("PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION", "python")
        .output()
        .unwrap();
    assert!(
        oracle.status.success(),
        "{}",
        String::from_utf8_lossy(&oracle.stderr)
    );
    let expected: Value = serde_json::from_slice(&oracle.stdout).unwrap();
    let actions = [
        Action::UnitCommand {
            ability: 16,
            target: Target::Point { x: 0.0, y: 42.75 },
            tags: vec![1, u64::MAX, 5],
            queue: false,
        },
        Action::UnitCommand {
            ability: 23,
            target: Target::Unit(u64::MAX - 1),
            tags: vec![u64::MAX, 1],
            queue: true,
        },
        Action::UnitCommand {
            ability: 3659,
            target: Target::None,
            tags: vec![9],
            queue: false,
        },
        Action::UnitCommand {
            ability: 3671,
            target: Target::None,
            tags: vec![9, 12],
            queue: false,
        },
        Action::CameraMove {
            x: 111.25,
            y: 39.25,
            z: 0.0,
        },
    ];
    for (key, id, batch) in [
        ("group_no_id", None, &actions[..1]),
        ("unit_zero_id", Some(0), &actions[1..2]),
        ("cancel", Some(44), &actions[2..4]),
        ("camera", None, &actions[4..5]),
        ("mixed", Some(u32::MAX), &actions[..]),
    ] {
        assert_eq!(
            encode_request(batch, id).unwrap(),
            bytes(&expected[key]),
            "{key}"
        );
    }
    let ack = ActionAck::decode(&bytes(&expected["ack"]), Some(u32::MAX), 5).unwrap();
    assert_eq!(ack.status, Some(3));
    assert_eq!(ack.results, [1, 4, 3, 6, 1].map(ActionResult));
    let ack = ActionAck::decode(&bytes(&expected["camera_ack"]), None, 1).unwrap();
    assert!(ack.results[0].accepted());
    assert!(matches!(
        ActionAck::decode(&bytes(&expected["request_error"]), None, 1),
        Err(ActionCodecError::ResponseErrors(errors))
            if errors == ["not in a game", "request rejected"]
    ));
    assert_eq!(
        decode_action_errors(&bytes(&expected["deferred_errors"])).unwrap(),
        vec![
            ActionError {
                unit_tag: Some(u64::MAX),
                ability: Some(23),
                result: Some(ActionResult(6))
            },
            ActionError {
                unit_tag: None,
                ability: Some(u64::MAX - 1),
                result: Some(ActionResult(9))
            },
            ActionError {
                unit_tag: Some(9),
                ability: None,
                result: None
            },
        ]
    );
    assert!(
        decode_action_errors(&bytes(&expected["no_errors"]))
            .unwrap()
            .is_empty()
    );
}
