// Subset of the SC2 API protobuf messages used by the observation layer.
use prost::Message;

#[derive(Message)]
pub(super) struct Response {
    #[prost(message, optional, tag = "9")]
    pub info: Option<GameInfo>,
    #[prost(message, optional, tag = "10")]
    pub observation: Option<ResponseObservation>,
    #[prost(message, optional, tag = "13")]
    pub data: Option<ResponseData>,
}

#[derive(Message)]
pub(super) struct ResponseObservation {
    #[prost(message, repeated, tag = "2")]
    pub action_errors: Vec<ActionError>,
    #[prost(message, optional, tag = "3")]
    pub observation: Option<Observation>,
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

#[derive(Message)]
pub(super) struct Observation {
    #[prost(message, optional, tag = "1")]
    pub player: Option<PlayerCommon>,
    #[prost(message, optional, tag = "4")]
    pub score: Option<Score>,
    #[prost(message, optional, tag = "5")]
    pub raw: Option<ObservationRaw>,
    #[prost(uint32, tag = "9")]
    pub tick: u32,
}

#[derive(Message)]
pub(super) struct Score {
    #[prost(int32, optional, tag = "6")]
    pub score_type: Option<i32>,
    #[prost(int32, optional, tag = "7")]
    pub total: Option<i32>,
    #[prost(message, optional, tag = "8")]
    pub details: Option<ScoreDetails>,
}

#[derive(Message)]
pub(super) struct ScoreDetails {
    #[prost(float, optional, tag = "5")]
    pub killed_value_units: Option<f32>,
    #[prost(float, optional, tag = "6")]
    pub killed_value_structures: Option<f32>,
    #[prost(float, optional, tag = "7")]
    pub collected_minerals: Option<f32>,
    #[prost(float, optional, tag = "8")]
    pub collected_vespene: Option<f32>,
    #[prost(message, optional, tag = "14")]
    pub killed_minerals: Option<CategoryScore>,
    #[prost(message, optional, tag = "15")]
    pub killed_vespene: Option<CategoryScore>,
    #[prost(message, optional, tag = "16")]
    pub lost_minerals: Option<CategoryScore>,
    #[prost(message, optional, tag = "17")]
    pub lost_vespene: Option<CategoryScore>,
    #[prost(message, optional, tag = "18")]
    pub friendly_fire_minerals: Option<CategoryScore>,
    #[prost(message, optional, tag = "19")]
    pub friendly_fire_vespene: Option<CategoryScore>,
    #[prost(message, optional, tag = "24")]
    pub total_damage_dealt: Option<VitalScore>,
    #[prost(message, optional, tag = "25")]
    pub total_damage_taken: Option<VitalScore>,
    #[prost(message, optional, tag = "26")]
    pub total_healed: Option<VitalScore>,
}

#[derive(Message)]
pub(super) struct CategoryScore {
    #[prost(float, optional, tag = "1")]
    pub none: Option<f32>,
    #[prost(float, optional, tag = "2")]
    pub army: Option<f32>,
    #[prost(float, optional, tag = "3")]
    pub economy: Option<f32>,
    #[prost(float, optional, tag = "4")]
    pub technology: Option<f32>,
    #[prost(float, optional, tag = "5")]
    pub upgrade: Option<f32>,
}

#[derive(Message)]
pub(super) struct VitalScore {
    #[prost(float, optional, tag = "1")]
    pub life: Option<f32>,
    #[prost(float, optional, tag = "2")]
    pub shields: Option<f32>,
    #[prost(float, optional, tag = "3")]
    pub energy: Option<f32>,
}

#[derive(Message)]
pub(super) struct PlayerCommon {
    #[prost(uint32, tag = "1")]
    pub player_id: u32,
    #[prost(uint32, tag = "2")]
    pub minerals: u32,
    #[prost(uint32, tag = "3")]
    pub vespene: u32,
    #[prost(uint32, tag = "4")]
    pub food_cap: u32,
    #[prost(uint32, tag = "5")]
    pub food_used: u32,
}

#[derive(Message)]
pub(super) struct PlayerRaw {
    #[prost(uint32, repeated, packed = "false", tag = "3")]
    pub upgrades: Vec<u32>,
}

#[derive(Message)]
pub(super) struct ObservationRaw {
    #[prost(message, optional, tag = "1")]
    pub player: Option<PlayerRaw>,
    #[prost(message, repeated, tag = "2")]
    pub units: Vec<Unit>,
    #[prost(message, optional, tag = "3")]
    pub map_state: Option<MapState>,
    #[prost(message, optional, tag = "4")]
    pub event: Option<Event>,
    #[prost(message, repeated, tag = "5")]
    pub effects: Vec<Effect>,
}

#[derive(Message)]
pub(super) struct MapState {
    #[prost(message, optional, tag = "1")]
    pub visibility: Option<Image>,
    #[prost(message, optional, tag = "2")]
    pub creep: Option<Image>,
}

#[derive(Message)]
pub(super) struct Event {
    #[prost(uint64, repeated, packed = "false", tag = "1")]
    pub dead_units: Vec<u64>,
}

#[derive(Message)]
pub(super) struct Effect {
    #[prost(uint32, tag = "1")]
    pub id: u32,
    #[prost(message, repeated, tag = "2")]
    pub positions: Vec<Point>,
    #[prost(uint32, tag = "3")]
    pub alliance: u32,
    #[prost(int32, tag = "4")]
    pub owner: i32,
    #[prost(float, tag = "5")]
    pub radius: f32,
}

#[derive(Message)]
pub(super) struct Passenger {
    #[prost(uint64, tag = "1")]
    pub tag: u64,
}

#[derive(Message)]
pub(super) struct Unit {
    #[prost(int32, tag = "1")]
    pub display_type: i32,
    #[prost(int32, tag = "2")]
    pub alliance: i32,
    #[prost(uint64, tag = "3")]
    pub tag: u64,
    #[prost(uint32, tag = "4")]
    pub kind: u32,
    #[prost(int32, tag = "5")]
    pub owner: i32,
    #[prost(message, optional, tag = "6")]
    pub pos: Option<Point>,
    #[prost(float, tag = "7")]
    pub facing: f32,
    #[prost(float, tag = "8")]
    pub radius: f32,
    #[prost(float, tag = "9")]
    pub progress: f32,
    #[prost(uint32, tag = "10")]
    pub cloak: u32,
    #[prost(bool, tag = "13")]
    pub blip: bool,
    #[prost(float, tag = "14")]
    pub health: f32,
    #[prost(float, tag = "15")]
    pub health_max: f32,
    #[prost(float, tag = "16")]
    pub shield: f32,
    #[prost(float, tag = "17")]
    pub energy: f32,
    #[prost(int32, tag = "18")]
    pub mineral_contents: i32,
    #[prost(int32, tag = "19")]
    pub vespene_contents: i32,
    #[prost(bool, tag = "20")]
    pub flying: bool,
    #[prost(bool, tag = "21")]
    pub is_burrowed: bool,
    #[prost(message, repeated, tag = "22")]
    pub orders: Vec<Order>,
    #[prost(uint64, tag = "23")]
    pub add_on_tag: u64,
    #[prost(message, repeated, tag = "24")]
    pub passengers: Vec<Passenger>,
    #[prost(int32, tag = "25")]
    pub cargo_space_taken: i32,
    #[prost(int32, tag = "26")]
    pub cargo_space_max: i32,
    #[prost(uint32, repeated, packed = "false", tag = "27")]
    pub buffs: Vec<u32>,
    #[prost(int32, optional, tag = "43")]
    pub buff_remaining: Option<i32>,
    #[prost(int32, tag = "28")]
    pub assigned_harvesters: i32,
    #[prost(int32, tag = "29")]
    pub ideal_harvesters: i32,
    #[prost(float, tag = "30")]
    pub cooldown: f32,
    #[prost(uint64, tag = "34")]
    pub engaged_target_tag: u64,
    #[prost(bool, tag = "35")]
    pub powered: bool,
    #[prost(float, tag = "36")]
    pub shield_max: f32,
    #[prost(float, tag = "37")]
    pub energy_max: f32,
    #[prost(bool, tag = "38")]
    pub hallucination: bool,
    #[prost(bool, tag = "39")]
    pub is_active: bool,
    #[prost(int32, tag = "40")]
    pub attack_upgrade_level: i32,
    #[prost(int32, tag = "41")]
    pub armor_upgrade_level: i32,
    #[prost(int32, tag = "42")]
    pub shield_upgrade_level: i32,
}

#[derive(Message)]
pub(super) struct Point {
    #[prost(float, tag = "1")]
    pub x: f32,
    #[prost(float, tag = "2")]
    pub y: f32,
    #[prost(float, tag = "3")]
    pub z: f32,
}

impl Point {
    pub(super) fn xy(self) -> (f32, f32) {
        (self.x, self.y)
    }

    pub(super) fn xyz(self) -> (f32, f32, f32) {
        (self.x, self.y, self.z)
    }
}

#[derive(Message)]
pub(super) struct Order {
    #[prost(uint32, tag = "1")]
    pub ability: u32,
    #[prost(oneof = "Target", tags = "2, 3")]
    pub target: Option<Target>,
    #[prost(float, tag = "4")]
    pub progress: f32,
}

#[derive(prost::Oneof)]
pub(super) enum Target {
    #[prost(message, tag = "2")]
    Point(Point),
    #[prost(uint64, tag = "3")]
    Unit(u64),
}

#[derive(Message)]
pub(super) struct Upgrade {
    #[prost(uint32, tag = "1")]
    pub id: u32,
    #[prost(uint32, tag = "3")]
    pub minerals: u32,
    #[prost(uint32, tag = "4")]
    pub gas: u32,
    #[prost(uint32, tag = "6")]
    pub ability: u32,
}

#[derive(Message)]
pub(super) struct AbilityData {
    #[prost(uint32, tag = "1")]
    pub ability_id: u32,
    #[prost(string, tag = "2")]
    pub link_name: String,
    #[prost(uint32, tag = "3")]
    pub link_index: u32,
    #[prost(bool, tag = "8")]
    pub available: bool,
}

#[derive(Message)]
pub(super) struct ResponseData {
    #[prost(message, repeated, tag = "1")]
    pub abilities: Vec<AbilityData>,
    #[prost(message, repeated, tag = "3")]
    pub upgrades: Vec<Upgrade>,
    #[prost(message, repeated, tag = "2")]
    pub units: Vec<UnitType>,
}

#[derive(Message)]
pub(super) struct UnitType {
    #[prost(uint32, tag = "1")]
    pub id: u32,
    #[prost(int32, repeated, packed = "false", tag = "8")]
    pub attributes: Vec<i32>,
    #[prost(float, tag = "9")]
    pub movement_speed: f32,
    #[prost(float, tag = "10")]
    pub armor: f32,
    #[prost(message, repeated, tag = "11")]
    pub weapons: Vec<Weapon>,
    #[prost(uint32, tag = "12")]
    pub mineral_cost: u32,
    #[prost(uint32, tag = "13")]
    pub vespene_cost: u32,
    #[prost(float, tag = "14")]
    pub food_required: f32,
    #[prost(uint32, tag = "15")]
    pub ability: u32,
    #[prost(int32, tag = "16")]
    pub race: i32,
    #[prost(float, tag = "17")]
    pub build_time: f32,
    #[prost(float, tag = "18")]
    pub food_provided: f32,
    #[prost(bool, tag = "19")]
    pub has_vespene: bool,
    #[prost(bool, tag = "20")]
    pub has_minerals: bool,
}

#[derive(Message)]
pub(super) struct Weapon {
    #[prost(int32, tag = "1")]
    pub target_type: i32,
    #[prost(float, tag = "2")]
    pub damage: f32,
    #[prost(message, repeated, tag = "3")]
    pub damage_bonus: Vec<DamageBonus>,
    #[prost(uint32, tag = "4")]
    pub attacks: u32,
    #[prost(float, tag = "5")]
    pub range: f32,
    #[prost(float, tag = "6")]
    pub speed: f32,
}

#[derive(Message)]
pub(super) struct DamageBonus {
    #[prost(int32, tag = "1")]
    pub attribute: i32,
    #[prost(float, tag = "2")]
    pub bonus: f32,
}

#[derive(Message)]
pub(super) struct GameInfo {
    #[prost(message, optional, tag = "4")]
    pub start_raw: Option<StartRaw>,
}

#[derive(Message)]
pub(super) struct StartRaw {
    #[prost(message, optional, tag = "2")]
    pub pathing: Option<Image>,
    #[prost(message, optional, tag = "3")]
    pub terrain: Option<Image>,
    #[prost(message, optional, tag = "4")]
    pub placement: Option<Image>,
    #[prost(message, optional, tag = "5")]
    pub playable_area: Option<Rectangle>,
    #[prost(message, repeated, tag = "6")]
    pub start_locations: Vec<Point>,
}

#[derive(Message)]
pub(super) struct Rectangle {
    // PointI and Size use the same two int32 fields.
    #[prost(message, optional, tag = "1")]
    pub low: Option<Size>,
    #[prost(message, optional, tag = "2")]
    pub high: Option<Size>,
}

#[derive(Message)]
pub(super) struct Image {
    #[prost(int32, tag = "1")]
    pub bits_per_pixel: i32,
    #[prost(message, optional, tag = "2")]
    pub size: Option<Size>,
    #[prost(bytes = "vec", tag = "3")]
    pub pixels: Vec<u8>,
}

#[derive(Message)]
pub(super) struct Size {
    #[prost(int32, tag = "1")]
    pub width: i32,
    #[prost(int32, tag = "2")]
    pub height: i32,
}
