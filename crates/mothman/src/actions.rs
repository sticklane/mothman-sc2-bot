//! Raw SC2 action requests and their immediate and deferred results.

use prost::Message;
use std::fmt;

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Target {
    None,
    Point { x: f32, y: f32 },
    Unit(u64),
}

#[derive(Debug, Clone, PartialEq)]
pub enum Action {
    UnitCommand {
        ability: u32,
        target: Target,
        tags: Vec<u64>,
        queue: bool,
    },
    CameraMove {
        x: f32,
        y: f32,
        z: f32,
    },
}

#[derive(Debug)]
pub enum ActionCodecError {
    InvalidAction {
        index: usize,
        reason: &'static str,
    },
    EmptyBatch,
    Protobuf(prost::DecodeError),
    ResponseErrors(Vec<String>),
    MissingResponse(&'static str),
    RequestId {
        expected: Option<u32>,
        actual: Option<u32>,
    },
    ResultCount {
        expected: usize,
        actual: usize,
    },
}

impl fmt::Display for ActionCodecError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidAction { index, reason } => {
                write!(f, "invalid SC2 action {index}: {reason}")
            }
            Self::EmptyBatch => f.write_str("SC2 action batch is empty"),
            Self::Protobuf(err) => write!(f, "SC2 action protobuf decode failed: {err}"),
            Self::ResponseErrors(errors) => write!(f, "SC2 request failed: {}", errors.join(", ")),
            Self::MissingResponse(kind) => write!(f, "SC2 response is missing {kind}"),
            Self::RequestId { expected, actual } => {
                write!(
                    f,
                    "SC2 action response ID is {actual:?}, expected {expected:?}"
                )
            }
            Self::ResultCount { expected, actual } => {
                write!(
                    f,
                    "SC2 returned {actual} action results, expected {expected}"
                )
            }
        }
    }
}

impl std::error::Error for ActionCodecError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Protobuf(err) => Some(err),
            _ => None,
        }
    }
}

impl From<prost::DecodeError> for ActionCodecError {
    fn from(err: prost::DecodeError) -> Self {
        Self::Protobuf(err)
    }
}

/// Encode one outer SC2 Request. Each group of unit tags consumes one action slot.
pub fn encode_request(actions: &[Action], id: Option<u32>) -> Result<Vec<u8>, ActionCodecError> {
    if actions.is_empty() {
        return Err(ActionCodecError::EmptyBatch);
    }
    let actions = actions
        .iter()
        .enumerate()
        .map(|(index, action)| {
            let raw = to_raw(action)
                .map_err(|reason| ActionCodecError::InvalidAction { index, reason })?;
            Ok(wire::Action {
                raw: Some(wire::RawAction { action: Some(raw) }),
            })
        })
        .collect::<Result<_, ActionCodecError>>()?;
    Ok(wire::Request {
        action: Some(wire::RequestAction { actions }),
        id,
    }
    .encode_to_vec())
}

/// Encode one outer SC2 Request from already-validated actions.
/// Cannot fail with `InvalidAction` because every wire invariant is upheld by `ValidatedAction`.
pub fn encode_validated_request(
    actions: &[crate::ids::ValidatedAction],
    id: Option<u32>,
) -> Result<Vec<u8>, ActionCodecError> {
    if actions.is_empty() {
        return Err(ActionCodecError::EmptyBatch);
    }
    let actions = actions
        .iter()
        .map(|action| wire::Action {
            raw: Some(wire::RawAction {
                action: Some(validated_to_raw(action)),
            }),
        })
        .collect();
    Ok(wire::Request {
        action: Some(wire::RequestAction { actions }),
        id,
    }
    .encode_to_vec())
}

fn validated_to_raw(action: &crate::ids::ValidatedAction) -> wire::Raw {
    use crate::ids::{ValidatedAction, ValidatedTarget};
    match action {
        ValidatedAction::UnitCommand {
            ability,
            target,
            tags,
            queue,
        } => {
            let target = match *target {
                ValidatedTarget::None => None,
                ValidatedTarget::Point(p) => Some(wire::Target::Point(wire::Point2D {
                    x: Some(p.x()),
                    y: Some(p.y()),
                })),
                ValidatedTarget::Unit(tag) => Some(wire::Target::Unit(tag.raw())),
            };
            wire::Raw::UnitCommand(wire::UnitCommand {
                ability: Some(ability.as_i32()),
                target,
                tags: tags.raw_tags(),
                queue: Some(*queue),
            })
        }
        ValidatedAction::CameraMove(cam) => wire::Raw::CameraMove(wire::CameraMove {
            center: Some(wire::Point3D {
                x: Some(cam.x()),
                y: Some(cam.y()),
                z: Some(cam.z()),
            }),
        }),
    }
}

fn to_raw(action: &Action) -> Result<wire::Raw, &'static str> {
    let validated = crate::ids::ValidatedAction::try_from(action)?;
    Ok(validated_to_raw(&validated))
}

/// Raw SC2 ActionResult enum value. Unknown values are preserved for diagnostics.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ActionResult(pub i32);

impl ActionResult {
    pub const SUCCESS: Self = Self(1);

    pub fn accepted(self) -> bool {
        self == Self::SUCCESS
    }

    /// CantFindPlacementLocation, CantBuildOnThat, CantBuildLocationInvalid.
    pub fn placement_error(self) -> bool {
        matches!(self.0, 41 | 42 | 44)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActionAck {
    pub id: Option<u32>,
    pub status: Option<i32>,
    /// Results are in request order, including camera actions.
    pub results: Vec<ActionResult>,
}

impl ActionAck {
    /// Require the response ID and result count to match the batch before
    /// callers associate results with submitted commands.
    pub fn decode(
        bytes: &[u8],
        id: Option<u32>,
        expected_count: usize,
    ) -> Result<Self, ActionCodecError> {
        let response = decode_response(bytes)?;
        if response.id != id {
            return Err(ActionCodecError::RequestId {
                expected: id,
                actual: response.id,
            });
        }
        let action = response
            .action
            .ok_or(ActionCodecError::MissingResponse("action acknowledgement"))?;
        if action.results.len() != expected_count {
            return Err(ActionCodecError::ResultCount {
                expected: expected_count,
                actual: action.results.len(),
            });
        }
        Ok(Self {
            id: response.id,
            status: response.status,
            results: action.results.into_iter().map(ActionResult).collect(),
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActionError {
    pub unit_tag: Option<u64>,
    pub ability: Option<u64>,
    pub result: Option<ActionResult>,
}

/// Decode deferred action errors carried by a later SC2 observation.
/// Match these against the recorded unit tag and ability when reconciling history.
pub fn decode_action_errors(bytes: &[u8]) -> Result<Vec<ActionError>, ActionCodecError> {
    let response = decode_response(bytes)?;
    let observation = response
        .observation
        .ok_or(ActionCodecError::MissingResponse("observation"))?;
    Ok(observation
        .action_errors
        .into_iter()
        .map(|error| ActionError {
            unit_tag: error.unit_tag,
            ability: error.ability,
            result: error.result.map(ActionResult),
        })
        .collect())
}

fn decode_response(bytes: &[u8]) -> Result<wire::Response, ActionCodecError> {
    let response = wire::Response::decode(bytes)?;
    if !response.errors.is_empty() {
        return Err(ActionCodecError::ResponseErrors(response.errors));
    }
    Ok(response)
}

mod wire {
    use prost::Message;

    #[derive(Message)]
    pub(super) struct Request {
        #[prost(message, optional, tag = "11")]
        pub action: Option<RequestAction>,
        #[prost(uint32, optional, tag = "97")]
        pub id: Option<u32>,
    }

    #[derive(Message)]
    pub(super) struct RequestAction {
        #[prost(message, repeated, tag = "1")]
        pub actions: Vec<Action>,
    }

    #[derive(Message)]
    pub(super) struct Action {
        #[prost(message, optional, tag = "1")]
        pub raw: Option<RawAction>,
    }

    #[derive(Message)]
    pub(super) struct RawAction {
        #[prost(oneof = "Raw", tags = "1, 2")]
        pub action: Option<Raw>,
    }

    #[derive(prost::Oneof)]
    pub(super) enum Raw {
        #[prost(message, tag = "1")]
        UnitCommand(UnitCommand),
        #[prost(message, tag = "2")]
        CameraMove(CameraMove),
    }

    #[derive(Message)]
    pub(super) struct UnitCommand {
        #[prost(int32, optional, tag = "1")]
        pub ability: Option<i32>,
        #[prost(oneof = "Target", tags = "2, 3")]
        pub target: Option<Target>,
        #[prost(uint64, repeated, packed = "false", tag = "4")]
        pub tags: Vec<u64>,
        #[prost(bool, optional, tag = "5")]
        pub queue: Option<bool>,
    }

    #[derive(prost::Oneof)]
    pub(super) enum Target {
        #[prost(message, tag = "2")]
        Point(Point2D),
        #[prost(uint64, tag = "3")]
        Unit(u64),
    }

    #[derive(Message)]
    pub(super) struct Point2D {
        #[prost(float, optional, tag = "1")]
        pub x: Option<f32>,
        #[prost(float, optional, tag = "2")]
        pub y: Option<f32>,
    }

    #[derive(Message)]
    pub(super) struct Point3D {
        #[prost(float, optional, tag = "1")]
        pub x: Option<f32>,
        #[prost(float, optional, tag = "2")]
        pub y: Option<f32>,
        #[prost(float, optional, tag = "3")]
        pub z: Option<f32>,
    }

    #[derive(Message)]
    pub(super) struct CameraMove {
        #[prost(message, optional, tag = "1")]
        pub center: Option<Point3D>,
    }

    #[derive(Message)]
    pub(super) struct Response {
        #[prost(message, optional, tag = "10")]
        pub observation: Option<ResponseObservation>,
        #[prost(message, optional, tag = "11")]
        pub action: Option<ResponseAction>,
        #[prost(uint32, optional, tag = "97")]
        pub id: Option<u32>,
        #[prost(string, repeated, tag = "98")]
        pub errors: Vec<String>,
        #[prost(int32, optional, tag = "99")]
        pub status: Option<i32>,
    }

    #[derive(Message)]
    pub(super) struct ResponseAction {
        #[prost(int32, repeated, packed = "false", tag = "1")]
        pub results: Vec<i32>,
    }

    #[derive(Message)]
    pub(super) struct ResponseObservation {
        #[prost(message, repeated, tag = "2")]
        pub action_errors: Vec<ActionError>,
    }

    #[derive(Message)]
    pub(super) struct ActionError {
        #[prost(uint64, optional, tag = "1")]
        pub unit_tag: Option<u64>,
        #[prost(uint64, optional, tag = "2")]
        pub ability: Option<u64>,
        #[prost(int32, optional, tag = "3")]
        pub result: Option<i32>,
    }
}
