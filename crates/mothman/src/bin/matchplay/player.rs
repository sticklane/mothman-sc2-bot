//! Native player-vision match against a computer or a second participant.
//! Only the separate siege executable supplies a scenario setup callback.
#[path = "air_site.rs"]
mod air_site;
#[path = "approach.rs"]
mod approach;
#[path = "battery.rs"]
mod battery;
#[path = "book_trace.rs"]
mod book_trace;
#[path = "chrono.rs"]
mod chrono;
mod clear_pad;
mod creep;
mod egress;
mod flight;
#[path = "inject.rs"]
mod inject;
#[path = "ladder.rs"]
mod ladder;
#[path = "launch.rs"]
mod launch;
#[path = "macro_plan.rs"]
mod macro_plan;
#[path = "natural.rs"]
mod natural;
#[path = "operations.rs"]
mod operations;
#[path = "pool.rs"]
mod pool;
#[path = "rally.rs"]
mod rally;
#[path = "research.rs"]
mod research;
#[path = "rush.rs"]
mod rush;
#[path = "scanner.rs"]
mod scanner;
mod shade;
#[path = "siege_mode.rs"]
mod siege_mode;
#[path = "site_trace.rs"]
mod site_trace;
use site_trace::PendingSites;
#[path = "strategy.rs"]
mod strategy;
#[path = "study.rs"]
mod study;
#[path = "support_tech.rs"]
mod support_tech;
#[path = "threats.rs"]
mod threats;
#[path = "worker_scout.rs"]
mod worker_scout;

use mothman::{
    actions::{Action, Target},
    camera::CameraTour,
    defense::{MineralSupport, recall_miners},
    economy::{OpeningBuilding, WorkerRace},
    engagement::Pressure,
    local::{
        mining::Mining,
        production::{self, Admission, HallMorph},
    },
    runtime::{FrameInput, Runtime},
    scheduler::Candidate,
    transport::game::{LocalGame, MatchObservation},
    world::{MapInfo, UnitData, World},
};
use serde::Serialize;
use serde_json::json;
use std::{collections::BTreeMap, env, error::Error, fs::File, io::Write};

const SUPPORT: u32 = 7;

// An army group owns its members exclusively. Release only the units
// temporarily assigned a route task, including a guard already on Hold.
fn attach_front_clusters(
    groups: &mut Vec<mothman::runtime::Group>,
    directives: &mut Vec<(u32, mothman::defense::Directive)>,
    front_clusters: Vec<mothman::defense::pro_policy::FrontCluster>,
    active_front_tags: &std::collections::BTreeSet<u64>,
    front_directive: mothman::defense::Directive,
) {
    if front_clusters.is_empty() {
        return;
    }
    // Strip active-front tags from legacy groups ONCE before pushing front groups,
    // so multi-front clusters (id=100, 101, 102, ...) never erase earlier fronts.
    for g in groups.iter_mut() {
        g.tags.retain(|t| !active_front_tags.contains(t));
    }
    groups.retain(|g| !g.tags.is_empty());
    for (idx, cluster) in front_clusters.into_iter().enumerate() {
        let id = mothman::defense::pro_policy::FRONT_GROUP_BASE + idx as u32;
        groups.push(mothman::runtime::Group {
            id,
            value: 2,
            tags: cluster.tags,
        });
        directives.push((id, front_directive));
    }
}

fn release_route_claims(
    groups: &mut [mothman::runtime::Group],
    external: &[Candidate],
    guard: Option<u64>,
) {
    let mut release = |tag| {
        for group in groups.iter_mut() {
            group.tags.retain(|&other| other != tag);
        }
    };
    if let Some(tag) = guard {
        release(tag);
    }
    for order in external {
        if matches!(
            order.source,
            clear_pad::SOURCE | egress::SOURCE | operations::routes::WALL_GUARD | shade::SOURCE
        ) {
            for &tag in &order.tags {
                release(tag);
            }
        }
    }
}

fn supply_placement_ability(data: &UnitData, ability: Option<u64>) -> bool {
    data.units.values().any(|unit| {
        unit.structure && unit.food_provided > 0. && Some(u64::from(unit.ability)) == ability
    })
}

#[derive(Default, Serialize)]
struct Stats {
    peak_trapped: usize,
    wall: Option<mothman::world::Wall>,
    capacity_frames: BTreeMap<&'static str, u32>,
    cheese_launch: Option<serde_json::Value>,
    pool_order: Option<serde_json::Value>,
    speed_order: Option<u32>,
    speed_complete: Option<u32>,
    lair_order: Option<u32>,
    glial_order: Option<u32>,
    glial_complete: Option<u32>,
    charge_order: Option<u32>,
    charge_complete: Option<u32>,
    blink_order: Option<u32>,
    blink_complete: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    stim_order: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    stim_complete: Option<u32>,
    first_contact: Option<u32>,
    first_army: Option<u32>,
    peak_army: usize,
    workers_ordered: u32,
    providers_ordered: u32,
    buildings_ordered: u32,
    expansion_order: Option<u32>,
    expansion_orders: u32,
    expansion_ticks: Vec<u32>,
    expansion_complete: Option<u32>,
    gas_orders: u32,
    last_gas_order: Option<u32>,
    first_gas_income: Option<u32>,
    peak_gas_workers: u32,
    first_advanced: Option<u32>,
    peak_advanced: usize,
    army_by_kind: BTreeMap<u32, u32>,
    army_orders: u32,
    queens_ordered: u32,
    inject_orders: u32,
    inject_buffs: u32,
    first_army_order: Option<u32>,
    last_army_order: Option<u32>,
    last_worker_order: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    orbital_order: Option<u32>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    scans: Vec<u32>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    mules: Vec<u32>,
    last_supply_order: Option<u32>,
    combat_actions: u32,
    camera_moves: u32,
    charged_events: u32,
    production_orders: u32,
    rejected: BTreeMap<String, u32>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    rejected_samples: Vec<serde_json::Value>,
    delayed_errors: BTreeMap<String, u32>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    failed_sites: Vec<serde_json::Value>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    deferred_placement_samples: Vec<serde_json::Value>,
}

impl Stats {
    // A rejected command may be absent from the replay. Keep a small
    // sample from the actual dispatch frame alongside the complete counts.
    fn rejection(&mut self, world: &World, action: &Action, source: Option<u32>, code: i32) {
        let Action::UnitCommand {
            ability,
            tags,
            target,
            queue,
        } = action
        else {
            return;
        };
        *self
            .rejected
            .entry(format!("{ability}/{code}"))
            .or_default() += 1;
        if self.rejected_samples.len() >= 8 {
            return;
        }
        let unit = |tag: &u64| {
            let Some(u) = world
                .allies
                .get(tag)
                .or_else(|| world.enemies.get(tag))
                .or_else(|| world.neutral.get(tag))
            else {
                return json!({"tag":tag});
            };
            json!({"tag":tag,"kind":u.kind,"flying":u.flying,"lifted":u.lifted(),"position":[u.x,u.y],
                "visibility":world.visibility(u.x,u.y),"progress":u.progress,"order":u.orders.first().map(|o|o.ability),
                "buffs":u.buffs.iter().take(4).collect::<Vec<_>>()})
        };
        let destination = match target {
            Target::Unit(tag) => unit(tag),
            Target::Point { x, y } => {
                json!({"position":[x,y],"visibility":world.visibility(*x,*y)})
            }
            Target::None => serde_json::Value::Null,
        };
        self.rejected_samples.push(json!({"tick":world.tick,"source":source,"code":code,"ability":ability,
            "queue":queue,"count":tags.len(),"actors":tags.iter().take(3).map(unit).collect::<Vec<_>>(),"target":destination}));
    }

    fn record(&mut self, tick: u32, receipt: Admission) {
        match receipt {
            Admission::Morph(_, HallMorph::Lair | HallMorph::Hive) => {
                self.lair_order = Some(tick);
            }
            Admission::Morph(_, HallMorph::Orbital | HallMorph::PlanetaryFortress) => {
                self.orbital_order = Some(tick);
            }
            Admission::Research(id) if id.0 == research::STIM => {
                self.stim_order.get_or_insert(tick);
            }
            Admission::Research(id) if id.0 == research::CHARGE => {
                self.charge_order.get_or_insert(tick);
            }
            Admission::Research(id) if id.0 == research::BLINK => {
                self.blink_order.get_or_insert(tick);
            }
            Admission::Research(id) if id.0 == research::GLIAL => {
                self.glial_order.get_or_insert(tick);
            }
            Admission::Research(id) if id.0 == research::METABOLIC_BOOST => {
                self.speed_order.get_or_insert(tick);
            }
            Admission::Research(_) => {}
            Admission::Army {
                kind: 37 | 39 | 41, ..
            } => self.buildings_ordered += 1,
            Admission::Army { kind: 126, .. } => self.queens_ordered += 1,
            Admission::Gas { .. } => {
                self.gas_orders += 1;
                self.last_gas_order = Some(tick);
            }
            Admission::Army { kind, .. } => {
                *self.army_by_kind.entry(kind).or_default() += 1;
                self.army_orders += 1;
                self.first_army_order.get_or_insert(tick);
                self.last_army_order = Some(tick);
            }
            Admission::Workers(n) => {
                self.workers_ordered += n;
                self.last_worker_order = Some(tick);
            }
            Admission::Supply(_) => {
                self.providers_ordered += 1;
                self.last_supply_order = Some(tick);
            }
            Admission::Building(b) => {
                self.buildings_ordered += 1;
                if b.is_expansion() {
                    self.expansion_orders += 1;
                    self.expansion_order.get_or_insert(tick);
                    self.expansion_ticks.push(tick);
                }
            }
        }
    }
}

fn starting_race(world: &World) -> Result<WorkerRace, &'static str> {
    world
        .allies
        .values()
        .find_map(|u| match u.kind {
            18 => Some(WorkerRace::Terran),
            59 => Some(WorkerRace::Protoss),
            86 => Some(WorkerRace::Zerg),
            _ => None,
        })
        .ok_or("no starting hall")
}

#[derive(Default)]
pub struct Experiment {
    pub maxout: bool,
    pub maxout_book: Option<&'static mothman::books::Playbook>,
    pub through_contact: bool,
    pub through_limit: bool,
    pub shelter: bool,
    pub recall: bool,
    pub reserve: bool,
    pub steady: bool,
    pub avoid_blocked_sites: bool,
}

pub fn play(
    args: Vec<String>,
    Experiment {
        maxout,
        maxout_book,
        through_contact,
        through_limit,
        shelter,
        recall,
        reserve,
        steady,
        avoid_blocked_sites,
    }: Experiment,
    mut setup: impl FnMut(&mut LocalGame, &World, &UnitData, &MapInfo) -> Result<(), Box<dyn Error>>,
) -> Result<serde_json::Value, Box<dyn Error>> {
    let launch = launch::parse(args)?;
    let launch::Launch {
        port,
        ref mode,
        ref requested,
        caps,
        limit,
        use_gas,
        twelve_pool: fixed_pool,
        auto_opening,
        rush_goal,
        macro_greed,
        timing_attack,
        finish_site,
        guard_expansion,
        early_pair,
        boost_pair,
        guard_step,
        natural_battery,
        escort_battery,
        pair_supply,
        pair_budget,
        pylon_only,
        batch_waves,
        route_recovery,
        expand,
        neural,
        wait_for_support,
        mineral_support,
        support_tech,
        research_stim,
        research_glial,
        book_gas,
        play_book,
        shadow_book,
        shadow_models,
        reinforce_models,
        cohesion,
        study_start,
        mut directive,
        ref pro_policy,
    } = launch;
    if let Some(book) = maxout_book {
        if !maxout || !matches!(mode, launch::Mode::Host { .. }) {
            return Err("--maxout-book requires a local idle-guest host".into());
        }
        if !use_gas
            || !expand
            || rush_goal
            || macro_greed
            || timing_attack
            || fixed_pool
            || auto_opening
            || guard_expansion
            || shadow_book.is_some()
        {
            return Err("--maxout-book requires gas, expansion and sole opening control".into());
        }
        if *requested != format!("{:?}", book.matchup.races().0) {
            return Err("--maxout-book requires a matching declared own race".into());
        }
    }
    let shadow_book = maxout_book.or(shadow_book);
    let mut play_book = play_book || maxout_book.is_some();
    use mothman::defense::Directive;
    if steady && directive.replace(Directive::SteadyFire).is_some() {
        return Err("choose one combat directive".into());
    }
    let mut study = study_start
        .map(|start| study::Study::new(start, limit))
        .transpose()?;
    // Activate the book after the initial frame without collecting a second
    // per-frame study alongside the maxout checkpoints and book trace.
    let mut study_start = study_start.or(maxout_book.map(|_| 4));
    let prefix = maxout && matches!(mode, launch::Mode::Computer { .. });
    if (through_contact || through_limit) && !prefix {
        return Err("continued play requires a seeded computer drill".into());
    }
    let mut runtime = Runtime::new(caps)?;
    if pro_policy.policy.is_active() {
        runtime.configure_pro_policy(pro_policy.clone())?;
    }
    let mut macro_meta = mothman::local::macro_meta::MacroMetaController::load_default()?;
    let mut ops_pointer = mothman::local::ops_pointer::OpsPointerController::load_default()?;
    eprintln!(
        "[SCBOT_POLICY] {}",
        json!({
            "resolved_combat_policy": pro_policy.policy.as_str(),
            "pro_weights_sha256": runtime.pro_weights_sha256(),
            "macro_meta_weights_sha256": macro_meta.weights_sha256(),
            "ops_pointer_weights_sha256": ops_pointer.weights_sha256(),
        })
    );
    let mut game = mode.connect(port, requested)?;
    if maxout && matches!(mode, launch::Mode::Join { .. }) {
        // The two clients share one isolated container. A last lockstep advance
        // after saving the replay releases the guest from its blocking step.
        let mut tick = 0;
        while tick < limit && !env::temp_dir().join(format!("maxout-{tick}")).exists() {
            game.advance(4)?;
            tick += 4;
        }
        game.close()?;
        return Ok(json!({"mode":"idle", "requested":requested, "actions":0, "end_tick":tick}));
    }
    let (map, data) = game.load()?;
    let map_arc = std::sync::Arc::new(map.clone());
    let opponent = game.opponent_requested();
    let mut resolved_opponent =
        opponent.filter(|&r| r != mothman::transport::game::Sc2Race::Random);
    runtime.set_pro_known_enemy_race(resolved_opponent.and_then(sc2_race_to_pro_idx));
    let mut enemy_race_reveal_tick: Option<u32> = None;
    let mut auto_pro_book = false;
    let mut is_tactical_drill = false;
    let mut worker_scout = worker_scout::WorkerScout::default();
    if let Some(book) = maxout_book {
        // A concrete roster race fixes the guest's race without exposing a
        // Random choice through transport metadata.
        let expected = format!("{:?}", book.matchup.races().1);
        if opponent.is_none_or(|race| format!("{race:?}") != expected) {
            game.close()?;
            return Err(format!("--maxout-book requires a guest playing {expected}").into());
        }
    }
    let mut pool = None;
    let mut rush = None;
    let mut mobility = None;
    let mut combat_shield = None;
    let mut weapons_chain: Vec<research::Project> = Vec::new();
    let mut melee_chain: Vec<research::Project> = Vec::new();
    let mut armor_chain: Vec<research::Project> = Vec::new();
    let mut mech_weapons_chain: Vec<research::Project> = Vec::new();
    let mut ship_weapons_chain: Vec<research::Project> = Vec::new();
    let mut mech_armor_chain: Vec<research::Project> = Vec::new();
    let mut air_weapons_chain: Vec<research::Project> = Vec::new();
    let mut air_armor_chain: Vec<research::Project> = Vec::new();
    let mut special_upgrades: Vec<research::Project> = Vec::new();
    let mut warp_gate_research: Option<research::Project> = None;
    let mut glial = None;
    let mut blink = None;
    let mut macro_tracker: Option<mothman::local::macro_meta::MacroMetaTracker> = None;
    let mut map_graph: Option<mothman::local::map_graph::MapGraph> = None;
    let mut transport_ctrl = mothman::local::transport::TransportController::default();
    let mut squad_mgr = operations::squads::SquadManager::default();
    let mut books = shadow_book.map(book_trace::Trace::new);
    let mut script = macro_plan::book_order::Opening::new(shadow_book);
    let mut egress = egress::Egress::default();
    let mut shades = shade::Shades::default();
    let mut routes = operations::routes::Routes::new(route_recovery);
    let mut operations = operations::Operations::with_cohesion(cohesion);
    operations.batch_waves(batch_waves);
    operations.timing_attack = timing_attack;
    operations.recall = recall;
    operations.stage_only = maxout;
    if reserve && guard_expansion {
        return Err("choose one reserve assignment".into());
    }
    operations.reserve = reserve;
    operations.guard_expansion = guard_expansion;
    operations.guard_step = guard_step;
    operations.escort_battery = escort_battery;
    let trace_strategy = shadow_models || reinforce_models || (neural && study_start.is_some());
    let mut contacts = mothman::owm::OwmContactHistory::default();
    let mut structures = mothman::owm::EnemyStructureHistory::default();
    let mut observer = (trace_strategy || neural)
        .then(|| strategy::Predictor::load(&map.start_locations, trace_strategy, reinforce_models))
        .transpose()?;
    let mut strategy_rows = Vec::new();
    let mut expansion_log = Vec::new();
    let mut last_expansion_state = None;
    let mut planner = natural::Planner::default();
    let mut flight = flight::Rescue::default();
    let mut expansion = mothman::local::building::FirstBuilding::default();
    let mut creep = creep::Creep::default();
    let mut last_active_front_tick: Option<u32> = None;
    let mut starting_base = None;
    let mut expansion_base = None;
    let mut camera = CameraTour::default();
    let mut mining = Mining::default();
    let mut approach = approach::Approach::default();
    let mut support = if mineral_support {
        MineralSupport::with_contact_assist(true).with_movement_buffer()
    } else {
        MineralSupport::line_defense()
    };
    let mut previous: Option<Box<World>> = None;
    let mut pull_income = None;
    let mut stats = Stats::default();
    let mut pending_sites = PendingSites::default();
    let mut first_pair = Vec::new();
    let mut tech_stats = support_tech::Stats::default();
    let mut siege = siege_mode::SiegeMode::default();
    let mut advanced_orders = 0_u32;
    let mut battery_order = None;
    let mut battery_order_ticks: Vec<u32> = Vec::new();
    let mut seen_own_hellions: std::collections::HashSet<u64> = std::collections::HashSet::new();
    let mut accepted_hellion_orders: u32 = 0;
    let mut first_supply_at_expansion = None;
    let mut chrono = chrono::Chrono::default();
    let mut rallies = rally::Rallies::default();
    let mut construction = operations::objective::Progress::default();
    let mut first_retention = None;
    let mut retained_frames = 0u32;
    let mut expected = 0u32;
    let mut race = None;
    let mut checkpoints = vec![];
    let mut purchases = vec![];
    let mut mineral_ledger = Vec::new();
    let mut harvest = Vec::new();
    let mut supply_opening = macro_plan::SupplyOpening::default();
    let (mut book_due, mut book_ready) = (None, None);
    let mut unit_commands = vec![];
    let mut deferred = vec![];
    let mut final_score = None;
    let mut last_buffs = std::collections::HashSet::new();
    let mut seen_cloak_burrow = false;
    let mut prev_live_overseers: usize = 0;
    let mut recon_overseer_cooldown_until: u32 = 0;
    let mut anchor_probe_cooldown: std::collections::BTreeMap<(u64, u32), u32> =
        std::collections::BTreeMap::new();
    let mut rejected_ability_cooldown: std::collections::BTreeMap<u32, u32> =
        std::collections::BTreeMap::new();
    let mut nuke_armed_academies: std::collections::BTreeSet<u64> =
        std::collections::BTreeSet::new();
    let mut last_nuke_probe_tick: u32 = 0;
    let mut warp_query_cooldown_until: u32 = 0;
    let mut recent_warps: Vec<(u32, (f32, f32))> = Vec::new();
    let mut addon_attempt_cooldown: std::collections::BTreeMap<u64, u32> =
        std::collections::BTreeMap::new();
    let mut recent_enemy_air_peak: usize = 0;
    let mut last_enemy_air_tick: u32 = 0;
    let mut seen_enemy_capital_air: std::collections::BTreeSet<u64> =
        std::collections::BTreeSet::new();
    let mut recent_enemy_roach_peak: usize = 0;
    let mut last_enemy_roach_tick: u32 = 0;
    let mut recent_enemy_armored_peak: usize = 0;
    let mut last_enemy_armored_tick: u32 = 0;
    let mut proxy_memory = threats::ProxyScoutMemory::default();
    let mut larva_reject_cooldown: std::collections::BTreeMap<u64, u32> =
        std::collections::BTreeMap::new();
    let mut food_ceiling: Option<(u32, u32, u32)> = None;
    let mut building_placement_cooldown_until: u32 = 0;
    let mut blocked_expansion_pads: Vec<((f32, f32), u32)> = Vec::new();
    let mut last_ops_directives = operations::squads::OpsDirectives::default();
    let (result, end_tick, results) = loop {
        let mut world = match game.observe_match()? {
            MatchObservation::Playing(w) => w,
            MatchObservation::Ended(end) => {
                let result = end
                    .own_result()
                    .ok_or("terminal observation lacks own SC2 result")?;
                let tick = end
                    .final_tick
                    .ok_or("terminal observation lacks game loop")?;
                if !terminal_clock_valid(tick, expected) {
                    return Err("unexpected terminal clock".into());
                }
                if let Some(last) = end.final_world {
                    if let Some(study) = &mut study {
                        study.observe(&last);
                    }
                    final_score = last.score;
                }
                break (format!("{result:?}"), tick, end.results);
            }
        };
        #[cfg(feature = "formation")]
        game.ready_abilities(&mut world, &data)?;
        if expected != world.tick {
            return Err("unexpected SC2 clock".into());
        }
        if let Some(study) = &mut study {
            study.observe(&world);
        }
        if race.is_none() {
            let own = starting_race(&world)?;
            if requested != "Random" && format!("{own:?}") != *requested {
                return Err("unexpected starting race".into());
            }
            if fixed_pool
                || pool::select_pool(
                    auto_opening,
                    own == WorkerRace::Zerg,
                    opponent == Some(mothman::transport::game::Sc2Race::Protoss),
                )
            {
                pool = Some(pool::State::new());
            }
            if own == WorkerRace::Zerg && (use_gas || pool.is_some()) {
                mobility = Some(research::Project::new(
                    research::Site::Structure(OpeningBuilding::SpawningPool),
                    game.upgrade(research::METABOLIC_BOOST)?,
                ));
                if research_glial || (use_gas && expand && !fixed_pool) {
                    glial = Some(research::Project::new(
                        research::Site::Structure(OpeningBuilding::RoachWarren),
                        game.upgrade(research::GLIAL)?,
                    ));
                    for id in [
                        research::ZERG_MISSILE_1,
                        research::ZERG_MISSILE_2,
                        research::ZERG_MISSILE_3,
                    ] {
                        if let Ok(u) = game.upgrade(id) {
                            weapons_chain.push(research::Project::new(
                                research::Site::Structure(OpeningBuilding::EvolutionChamber),
                                u,
                            ));
                        }
                    }
                    for id in [
                        research::ZERG_MELEE_1,
                        research::ZERG_MELEE_2,
                        research::ZERG_MELEE_3,
                    ] {
                        if let Ok(u) = game.upgrade(id) {
                            melee_chain.push(research::Project::new(
                                research::Site::Structure(OpeningBuilding::EvolutionChamber),
                                u,
                            ));
                        }
                    }
                    for id in [
                        research::ZERG_CARAPACE_1,
                        research::ZERG_CARAPACE_2,
                        research::ZERG_CARAPACE_3,
                    ] {
                        if let Ok(u) = game.upgrade(id) {
                            armor_chain.push(research::Project::new(
                                research::Site::Structure(OpeningBuilding::EvolutionChamber),
                                u,
                            ));
                        }
                    }
                    for id in [
                        research::ZERG_FLYER_WEAPONS_1,
                        research::ZERG_FLYER_WEAPONS_2,
                        research::ZERG_FLYER_WEAPONS_3,
                    ] {
                        if let Ok(u) = game.upgrade(id) {
                            air_weapons_chain
                                .push(research::Project::new(research::Site::ZergSpire, u));
                        }
                    }
                    for id in [
                        research::ZERG_FLYER_ARMORS_1,
                        research::ZERG_FLYER_ARMORS_2,
                        research::ZERG_FLYER_ARMORS_3,
                    ] {
                        if let Ok(u) = game.upgrade(id) {
                            air_armor_chain
                                .push(research::Project::new(research::Site::ZergSpire, u));
                        }
                    }
                    for id in [research::GROOVED_SPINES, research::MUSCULAR_AUGMENTS] {
                        if let Ok(u) = game.upgrade(id) {
                            special_upgrades.push(research::Project::new(
                                research::Site::Structure(OpeningBuilding::HydraliskDen),
                                u,
                            ));
                        }
                    }
                    if let Ok(u) = game.upgrade(research::CENTRIFUGAL_HOOKS) {
                        special_upgrades.push(research::Project::new(
                            research::Site::Structure(OpeningBuilding::BanelingNest),
                            u,
                        ));
                    }
                    if let Ok(u) = game.upgrade(research::ADRENAL_GLANDS) {
                        special_upgrades.push(research::Project::new(
                            research::Site::Structure(OpeningBuilding::SpawningPool),
                            u,
                        ));
                    }
                    if let Ok(u) = game.upgrade(research::BURROW) {
                        special_upgrades.push(research::Project::new(research::Site::ZergHall, u));
                    }
                    if let Ok(u) = game.upgrade(research::PNEUMATIZED_CARAPACE) {
                        special_upgrades.push(research::Project::new(research::Site::ZergHall, u));
                    }
                    for id in [research::ADAPTIVE_TALONS, research::LURKER_RANGE] {
                        if let Ok(u) = game.upgrade(id) {
                            special_upgrades.push(research::Project::new(
                                research::Site::Structure(OpeningBuilding::LurkerDen),
                                u,
                            ));
                        }
                    }
                    if let Ok(u) = game.upgrade(research::NEURAL_PARASITE) {
                        special_upgrades.push(research::Project::new(
                            research::Site::Structure(OpeningBuilding::InfestationPit),
                            u,
                        ));
                    }
                    for id in [research::CHITINOUS_PLATING, research::ANABOLIC_SYNTHESIS] {
                        if let Ok(u) = game.upgrade(id) {
                            special_upgrades.push(research::Project::new(
                                research::Site::Structure(OpeningBuilding::UltraliskCavern),
                                u,
                            ));
                        }
                    }
                }
            } else if own == WorkerRace::Terran
                && (research_stim || support_tech || (rush_goal && use_gas && expand))
            {
                mobility = Some(research::Project::new(
                    research::Site::BarracksLab,
                    game.upgrade(research::STIM)?,
                ));
                if let Ok(u) = game.upgrade(research::COMBAT_SHIELD) {
                    combat_shield = Some(research::Project::new(research::Site::BarracksLab, u));
                }
                if let Ok(u) = game.upgrade(research::CONCUSSIVE_SHELLS) {
                    special_upgrades.push(research::Project::new(research::Site::BarracksLab, u));
                }
                if let Ok(u) = game.upgrade(research::PERSONAL_CLOAKING) {
                    special_upgrades.push(research::Project::new(
                        research::Site::Structure(OpeningBuilding::GhostAcademy),
                        u,
                    ));
                }
                if let Ok(u) = game.upgrade(research::DRILLING_CLAWS) {
                    special_upgrades.push(research::Project::new(research::Site::FactoryLab, u));
                }
                if let Ok(u) = game.upgrade(research::HIGH_CAPACITY_BARRELS) {
                    special_upgrades.push(research::Project::new(research::Site::FactoryLab, u));
                }
                if let Ok(u) = game.upgrade(research::BANSHEE_CLOAK) {
                    special_upgrades.push(research::Project::new(research::Site::StarportLab, u));
                }
                if let Ok(u) = game.upgrade(research::LIBERATOR_AG_RANGE) {
                    special_upgrades.push(research::Project::new(
                        research::liberator_ag_range_site(u.ability),
                        u,
                    ));
                }
                for id in [
                    research::HI_SEC_AUTO_TRACKING,
                    research::TERRAN_BUILDING_ARMOR,
                ] {
                    if let Ok(u) = game.upgrade(id) {
                        special_upgrades.push(research::Project::new(
                            research::Site::Structure(OpeningBuilding::EngineeringBay),
                            u,
                        ));
                    }
                }
                for id in [
                    research::TERRAN_INFANTRY_WEAPONS_1,
                    research::TERRAN_INFANTRY_WEAPONS_2,
                    research::TERRAN_INFANTRY_WEAPONS_3,
                ] {
                    if let Ok(u) = game.upgrade(id) {
                        weapons_chain.push(research::Project::new(
                            research::Site::Structure(OpeningBuilding::EngineeringBay),
                            u,
                        ));
                    }
                }
                for id in [
                    research::TERRAN_INFANTRY_ARMOR_1,
                    research::TERRAN_INFANTRY_ARMOR_2,
                    research::TERRAN_INFANTRY_ARMOR_3,
                ] {
                    if let Ok(u) = game.upgrade(id) {
                        armor_chain.push(research::Project::new(
                            research::Site::Structure(OpeningBuilding::EngineeringBay),
                            u,
                        ));
                    }
                }
                for id in [
                    research::TERRAN_VEHICLE_WEAPONS_1,
                    research::TERRAN_VEHICLE_WEAPONS_2,
                    research::TERRAN_VEHICLE_WEAPONS_3,
                ] {
                    if let Ok(u) = game.upgrade(id) {
                        mech_weapons_chain.push(research::Project::new(
                            research::Site::Structure(OpeningBuilding::Armory),
                            u,
                        ));
                    }
                }
                for id in [
                    research::TERRAN_SHIP_WEAPONS_1,
                    research::TERRAN_SHIP_WEAPONS_2,
                    research::TERRAN_SHIP_WEAPONS_3,
                ] {
                    if let Ok(u) = game.upgrade(id) {
                        ship_weapons_chain.push(research::Project::new(
                            research::Site::Structure(OpeningBuilding::Armory),
                            u,
                        ));
                    }
                }
                for id in [
                    research::TERRAN_VEHICLE_AND_SHIP_ARMORS_1,
                    research::TERRAN_VEHICLE_AND_SHIP_ARMORS_2,
                    research::TERRAN_VEHICLE_AND_SHIP_ARMORS_3,
                ] {
                    if let Ok(u) = game.upgrade(id) {
                        mech_armor_chain.push(research::Project::new(
                            research::Site::Structure(OpeningBuilding::Armory),
                            u,
                        ));
                    }
                }
            } else if own == WorkerRace::Protoss
                && (support_tech || (rush_goal && use_gas && expand))
            {
                mobility = Some(research::Project::new(
                    research::Site::Structure(OpeningBuilding::TwilightCouncil),
                    game.upgrade(research::CHARGE)?,
                ));
                if let Ok(u) = game.upgrade(research::WARP_GATE_RESEARCH) {
                    warp_gate_research = Some(research::Project::new(
                        research::Site::Structure(OpeningBuilding::CyberneticsCore),
                        u,
                    ));
                }
                for id in [
                    research::PROTOSS_GROUND_WEAPONS_1,
                    research::PROTOSS_GROUND_WEAPONS_2,
                    research::PROTOSS_GROUND_WEAPONS_3,
                ] {
                    if let Ok(u) = game.upgrade(id) {
                        weapons_chain.push(research::Project::new(
                            research::Site::Structure(OpeningBuilding::Forge),
                            u,
                        ));
                    }
                }
                for id in [
                    research::PROTOSS_GROUND_ARMOR_1,
                    research::PROTOSS_GROUND_ARMOR_2,
                    research::PROTOSS_GROUND_ARMOR_3,
                    research::PROTOSS_SHIELDS_1,
                    research::PROTOSS_SHIELDS_2,
                    research::PROTOSS_SHIELDS_3,
                ] {
                    if let Ok(u) = game.upgrade(id) {
                        armor_chain.push(research::Project::new(
                            research::Site::Structure(OpeningBuilding::Forge),
                            u,
                        ));
                    }
                }
                for id in [
                    research::PROTOSS_AIR_WEAPONS_1,
                    research::PROTOSS_AIR_WEAPONS_2,
                    research::PROTOSS_AIR_WEAPONS_3,
                ] {
                    if let Ok(u) = game.upgrade(id) {
                        air_weapons_chain.push(research::Project::new(
                            research::Site::Structure(OpeningBuilding::CyberneticsCore),
                            u,
                        ));
                    }
                }
                for id in [
                    research::PROTOSS_AIR_ARMORS_1,
                    research::PROTOSS_AIR_ARMORS_2,
                    research::PROTOSS_AIR_ARMORS_3,
                ] {
                    if let Ok(u) = game.upgrade(id) {
                        air_armor_chain.push(research::Project::new(
                            research::Site::Structure(OpeningBuilding::CyberneticsCore),
                            u,
                        ));
                    }
                }
                if let Ok(u) = game.upgrade(research::EXTENDED_THERMAL_LANCE) {
                    special_upgrades.push(research::Project::new(
                        research::Site::Structure(OpeningBuilding::RoboticsBay),
                        u,
                    ));
                }
                if let Ok(u) = game.upgrade(research::PSI_STORM) {
                    special_upgrades.push(research::Project::new(
                        research::Site::Structure(OpeningBuilding::TemplarArchive),
                        u,
                    ));
                }
                if let Ok(u) = game.upgrade(research::GRAVITIC_DRIVE) {
                    special_upgrades.push(research::Project::new(
                        research::Site::Structure(OpeningBuilding::RoboticsBay),
                        u,
                    ));
                }
                if let Ok(u) = game.upgrade(research::DARK_TEMPLAR_BLINK) {
                    special_upgrades.push(research::Project::new(
                        research::Site::Structure(OpeningBuilding::DarkShrine),
                        u,
                    ));
                }
                for id in [research::PHOENIX_RANGE, research::TEMPEST_GROUND_ATTACK] {
                    if let Ok(u) = game.upgrade(id) {
                        special_upgrades.push(research::Project::new(
                            research::Site::Structure(OpeningBuilding::FleetBeacon),
                            u,
                        ));
                    }
                }
            }
            if own == WorkerRace::Protoss && (support_tech || rush_goal) {
                blink = Some(research::Project::new(
                    research::Site::Structure(OpeningBuilding::TwilightCouncil),
                    game.upgrade(research::BLINK)?,
                ));
            }
            let home_pos = mothman::local::building::home_hall(&world).map(|h| (h.x, h.y));
            let mg = mothman::local::map_graph::MapGraph::from_initial_world(
                own,
                resolved_opponent,
                &world,
                &map,
            );
            let mut tracker = mothman::local::macro_meta::MacroMetaTracker::new(
                own,
                resolved_opponent,
                rush_goal,
                home_pos,
                &map,
            );
            let (opp_nat_pad, opp_exp_pads) = mg.enemy_expansion_pads();
            tracker.set_enemy_expansion_pads(opp_nat_pad, opp_exp_pads);
            macro_tracker = Some(tracker);
            map_graph = Some(mg);
            rush = rush_goal.then(|| rush::State::new(own));
            operations.terran_rush_batch = rush_goal && own == WorkerRace::Terran;
            is_tactical_drill =
                shadow_book.is_none() && detect_tactical_drill(&world, &data, home_pos);
            if shadow_book.is_none()
                && !is_tactical_drill
                && !maxout
                && use_gas
                && expand
                && !rush_goal
                && !fixed_pool
                && !guard_expansion
                && !pylon_only
                && !natural_battery
                && pool.is_none()
            {
                let opp_wr = resolved_opponent.and_then(|r| match r {
                    mothman::transport::game::Sc2Race::Terran => Some(WorkerRace::Terran),
                    mothman::transport::game::Sc2Race::Protoss => Some(WorkerRace::Protoss),
                    mothman::transport::game::Sc2Race::Zerg => Some(WorkerRace::Zerg),
                    mothman::transport::game::Sc2Race::Random => None,
                });
                if let Some(book) = mothman::books::catalog().matchup_macro_book(own, opp_wr) {
                    books = Some(book_trace::Trace::new_live(book, timing_attack));
                    script = macro_plan::book_order::Opening::new(Some(book));
                    play_book = true;
                    study_start.get_or_insert(4);
                    auto_pro_book = true;
                }
            }
            let defend_natural = own == WorkerRace::Protoss
                && expand
                && !rush_goal
                && resolved_opponent == Some(mothman::transport::game::Sc2Race::Zerg);
            let forward = if defend_natural {
                mothman::local::building::opening_expansion(&mut game, &world, &data, own)?
                    .and_then(|site| mothman::local::wall::plan_natural(&map, &world, &data, site))
            } else {
                None
            };
            stats.wall = forward
                .or_else(|| {
                    mothman::local::building::home_hall(&world)
                        .and_then(|home| mothman::local::wall::plan(&map, home, own))
                })
                // An opening that sends its entire army cannot staff a
                // permanent door. A mechanical gate can still operate.
                .filter(|wall| !rush_goal || wall.gap.is_none());
            race = Some(own);
        }
        world.wall.clone_from(&stats.wall);
        world.playable = Some(map.playable);
        world.map_info = Some(std::sync::Arc::clone(&map_arc));
        let race = race.ok_or("missing initial race")?;
        if !is_tactical_drill && shadow_book.is_none() {
            let cur_home = mothman::local::building::home_hall(&world).map(|h| (h.x, h.y));
            if detect_tactical_drill(&world, &data, cur_home) {
                is_tactical_drill = true;
                if auto_pro_book {
                    auto_pro_book = false;
                    play_book = false;
                    script.force_release(world.tick, "drill_spawn");
                }
            }
        }
        if resolved_opponent.is_none()
            && let Some(revealed) = world
                .enemies
                .values()
                .filter(|e| !e.hallucination && !world.dead_units.contains(&e.tag))
                .find_map(|e| mothman::local::macro_meta::race_from_unit_kind(e.kind))
        {
            resolved_opponent = Some(revealed);
            enemy_race_reveal_tick = Some(world.tick);
            runtime.set_pro_known_enemy_race(sc2_race_to_pro_idx(revealed));
            if let Some(tracker) = macro_tracker.as_mut() {
                tracker.set_opponent(revealed);
            }
            if let Some(mg) = map_graph.as_mut() {
                mg.set_opponent(revealed);
            }
            if auto_pro_book && script.release.is_none() {
                let opp_wr = match revealed {
                    mothman::transport::game::Sc2Race::Terran => Some(WorkerRace::Terran),
                    mothman::transport::game::Sc2Race::Protoss => Some(WorkerRace::Protoss),
                    mothman::transport::game::Sc2Race::Zerg => Some(WorkerRace::Zerg),
                    mothman::transport::game::Sc2Race::Random => None,
                };
                if let Some(book) = mothman::books::catalog().matchup_macro_book(race, opp_wr) {
                    if let Some(trace) = books.as_mut() {
                        trace.switch_book(book, world.tick, "enemy_race_revealed");
                    }
                    script.switch_book(book);
                }
            }
            if race == WorkerRace::Protoss
                && revealed == mothman::transport::game::Sc2Race::Zerg
                && expand
                && !rush_goal
                && !is_tactical_drill
                && world
                    .allies
                    .values()
                    .filter(|u| matches!(u.kind, 62 | 133))
                    .count()
                    == 0
                && let Some(site) =
                    mothman::local::building::opening_expansion(&mut game, &world, &data, race)?
                && let Some(nat_wall) =
                    mothman::local::wall::plan_natural(&map, &world, &data, site)
            {
                stats.wall = Some(nat_wall);
                world.wall.clone_from(&stats.wall);
                world.playable = Some(map.playable);
            }
        }
        let twelve_pool = pool.is_some();
        let rush_commit = rush.as_mut().and_then(|state| state.observe(world.tick));
        let macro_gas = use_gas && rush_commit.is_none();
        let rush_transition = rush
            .as_ref()
            .is_some_and(|s| s.plan_transition(race, use_gas, world.tick));
        let support_tech = support_tech || rush_transition;
        let enemy_lurker_spines = world
            .effects
            .iter()
            .any(|ef| ef.id == 12 && ef.alliance != 1 && !ef.positions.is_empty());
        let unseen_raid = previous
            .as_deref()
            .and_then(|before| threats::unseen_mineral_line_attack(before, &world, &data));
        if !seen_cloak_burrow
            && (enemy_lurker_spines
                || unseen_raid.is_some()
                || !world.hidden_enemies.is_empty()
                || world.enemies.values().any(|e| {
                    !e.hallucination
                        && !world.dead_units.contains(&e.tag)
                        && (matches!(e.cloak, 1 | 2)
                            || e.is_burrowed
                            || matches!(
                                e.kind,
                                50 | 55
                                    | 69
                                    | 76
                                    | 117
                                    | 118
                                    | 498
                                    | 499
                                    | 500
                                    | 502
                                    | 503
                                    | 504
                                    | 911
                            ))
                }))
        {
            seen_cloak_burrow = true;
        }
        if !world.enemies.is_empty() {
            stats.first_contact.get_or_insert(world.tick);
            // Default comparisons end before the first contested decision.
            if prefix && !through_contact {
                break ("Contact".to_owned(), world.tick, vec![]);
            }
        }
        let mut sites = previous
            .as_deref_mut()
            .map(|w| std::mem::take(&mut w.placement_failures))
            .unwrap_or_default();
        sites.advance(&world);
        pending_sites.advance(&world, &data);
        let mut refused_pad = None;
        for err in &world.action_errors {
            // Only the runtime's unambiguous dispatch may change placement.
            let failed = runtime
                .failed_site(&world, err)
                .filter(|order| order.source == 1);
            if stats.deferred_placement_samples.len() < 8
                && let Some(sample) = pending_sites.refusal(&world, &data, err, failed)
            {
                stats.deferred_placement_samples.push(sample);
            }
            if maxout {
                deferred.push(json!({
                    "tick":world.tick, "actor":err.unit_tag, "ability":err.ability,
                    "result":err.result.map(|r|r.0)
                }));
            }
            *stats
                .delayed_errors
                .entry(format!("{:?}/{:?}", err.ability, err.result))
                .or_default() += 1;
            if let Some(res) = err.result {
                if let Some(tag) = err.unit_tag {
                    record_larva_morph_reject(&mut larva_reject_cooldown, &world, &[tag], res.0);
                }
                if matches!(res.0, 13 | 14)
                    && let Some(ab) = err.ability
                {
                    food_ceiling = Some(supply_ceiling_for_reject(
                        &data,
                        ab as u32,
                        food_ceiling,
                        world.food_used,
                        world.food_cap,
                    ));
                }
            }
            let expansion_error = data
                .units
                .get(&OpeningBuilding::expansion(race).kind())
                .is_some_and(|hall| Some(u64::from(hall.ability)) == err.ability);
            let supply_error = supply_placement_ability(&data, err.ability);
            let warp_error = failed.is_some_and(|o| mothman::books::symbols::is_warp_in(o.ability));
            let gas_error = failed.is_some_and(|order| {
                data.units.iter().any(|(&kind, ty)| {
                    mothman::perception::gas_structure(kind) && ty.ability == order.ability
                })
            });
            if !(expansion_error || supply_error || warp_error || gas_error || avoid_blocked_sites)
            {
                continue;
            }
            let point = failed.and_then(|order| match order.target {
                Target::Point { x, y } => Some((x, y)),
                _ => None,
            });
            let recorded = match (failed, point, err.result) {
                (Some(order), Some(p), Some(result)) => {
                    // CouldntReachTarget is evidence about the approach.
                    // Keep the pad legal even after a failed retry.
                    if result.0 == 208
                        && let Some(worker) = err.unit_tag
                    {
                        sites.failed_approach(world.tick, order.tick, worker, order.ability, p);
                    }
                    sites.record_deferred(world.tick, order.ability, p, result)
                }
                _ => false,
            };
            if recorded && expansion_error {
                refused_pad = point;
                if let Some(pad) = point
                    && is_post_opening(
                        world.tick,
                        auto_pro_book,
                        resolved_opponent.is_some(),
                        script.release,
                        has_early_production_facility(&world, race),
                    )
                {
                    record_blocked_expansion_pad(&mut blocked_expansion_pads, pad, world.tick);
                }
            }
            if (recorded || expansion_error) && stats.failed_sites.len() < 8 {
                stats.failed_sites.push(json!({
                    "tick": world.tick, "last_sent":failed.map(|o|o.tick), "tag":err.unit_tag,
                    "ability":err.ability, "point":point, "code":err.result.map(|r|r.0),
                    "worker":err.unit_tag.and_then(|tag|world.allies.get(&tag)).map(|u|[u.x,u.y]),
                    "recorded":recorded,
                }));
            }
        }
        world.placement_failures = sites;
        final_score = world.score.clone();
        if macro_gas {
            mining.observe_gas(&world, race);
        }
        structures.observe(&world, &data);
        if let Some(tracker) = macro_tracker.as_mut() {
            tracker.observe(&world, &data, &structures);
        }
        if let Some(mg) = map_graph.as_mut() {
            mg.observe(&world, &data, &structures);
        }
        if race == WorkerRace::Terran {
            for u in world.allies.values() {
                if matches!(u.kind, 53 | 484)
                    && u.health > 0.
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
                {
                    seen_own_hellions.insert(u.tag);
                }
            }
        }
        if observer.is_some() || race != WorkerRace::Protoss {
            contacts.observe(&world, &data);
        }
        let occupancy = mining.gas_occupancy(&world);
        if let Some((used_at_cap, cap_at_cap, _)) = food_ceiling
            && (world.food_used != used_at_cap || world.food_cap != cap_at_cap)
        {
            food_ceiling = None;
        }
        larva_reject_cooldown.retain(|_, &mut until| world.tick < until);
        seen_enemy_capital_air.retain(|t| !world.dead_units.contains(t));
        for e in world.enemies.values() {
            if e.health > 0.0
                && !e.hallucination
                && !world.dead_units.contains(&e.tag)
                && matches!(e.kind, 57 | 79 | 496 | 114)
            {
                seen_enemy_capital_air.insert(e.tag);
            }
        }
        let early_post_opening = is_post_opening(
            world.tick,
            auto_pro_book,
            resolved_opponent.is_some(),
            script.release,
            has_early_production_facility(&world, race),
        );
        let mut frame = macro_plan::Frame::observe_with_handoff(
            &world,
            &data,
            race,
            macro_gas,
            expand,
            occupancy.hidden,
            &structures,
            early_post_opening,
        )?;
        if let Some((used_at_cap, cap_at_cap, max_halves)) = food_ceiling
            && world.food_used == used_at_cap
            && world.food_cap == cap_at_cap
        {
            frame.food_ceiling_halves = Some(max_halves);
        }
        frame.blocked_producers = larva_reject_cooldown.keys().copied().collect();
        frame.cap_reapers(
            stats.army_by_kind.get(&49).copied().unwrap_or(0),
            world.tick,
        );
        supply_opening.observe(&world, &data, &mut frame);
        if let Some(goal) = rush_commit {
            frame.commit_rush(&world, &data, goal)?;
        }
        operations.timing_upgrade_ready = world.upgrades.contains(&research::STIM)
            || world.upgrades.contains(&research::BLINK)
            || world.upgrades.contains(&research::GLIAL);
        if rush.is_some() {
            operations.set_wave(rush_commit.map(|goal| goal.wave(&frame.combat)));
        }
        frame.shelter |= shelter;
        frame.pair_supply = pair_supply && battery_order.is_some() && first_pair.len() < 2;
        if natural_battery && let Some(trace) = study.as_mut() {
            trace.production(&world, &frame);
        }
        frame.pair_budget = pair_budget && matches!(advanced_orders, 1 | 3);
        frame.pair_due = early_pair && first_pair.len() < 2;
        let danger = if let Some(trace) = &mut books {
            let (danger, scouts) =
                threats::signals_with_map(&world, &data, &map, &structures, &mut proxy_memory);
            if world.tick < limit && script.release.is_none() {
                trace.observe(
                    &world,
                    &data,
                    occupancy.hidden,
                    !danger.unsafe_natural,
                    scouts,
                );
                frame.book_gas_due = book_gas
                    && study_start.is_some_and(|start| world.tick >= start)
                    && frame
                        .gas
                        .as_ref()
                        .is_some_and(|gas| trace.ready(gas.ability()));
            }
            danger
        } else {
            threats::signals_with_map(&world, &data, &map, &structures, &mut proxy_memory).0
        };
        frame.worker_raid = danger.workers;
        frame.observe_pull(&world, &mut pull_income);
        let threatened = danger.workers || danger.cannons || danger.rush || danger.unsafe_natural;
        // Expire stale (> 1120L / 50s) or verified-clear blocked expansion pads (#459, #701).
        retain_blocked_expansion_pads(&mut blocked_expansion_pads, &world, race);
        let active_blocked_pad =
            refused_pad.or_else(|| blocked_expansion_pads.first().map(|&(p, _)| p));
        let blocked_pad_home = mothman::local::building::home_hall(&world).map(|h| (h.x, h.y));
        let active_blocked_clear_target = active_blocked_pad
            .map(|pad| blocked_pad_clear_target(&world, race, pad, blocked_pad_home));
        let pad_needs_detector = active_blocked_pad
            .is_some_and(|pad| suspected_hidden_pad_blocker(&world, &data, race, pad))
            && own_mobile_detector_count(&world) == 0;
        let mut meta_adv = macro_meta.current();
        let rem_res_ratio = map_graph
            .as_ref()
            .map_or(1.0, |mg| mg.remaining_mineral_ratio());
        let early_meta_eligible = auto_pro_book && resolved_opponent.is_some();
        let meta_min_tick = if early_meta_eligible {
            mothman::local::macro_meta::MACRO_META_EARLY_MIN_TICK
        } else {
            mothman::local::macro_meta::MACRO_META_MIN_TICK
        };
        if let Some(tracker) = macro_tracker.as_mut() {
            let eval_due = world.tick % mothman::local::macro_meta::MACRO_META_STEP_LOOPS == 0;
            let past_min = world.tick >= meta_min_tick;
            if eval_due
                || (past_min
                    && macro_meta.has_model()
                    && (threatened || !world.hidden_enemies.is_empty()))
            {
                if macro_meta.schema() == Some(mothman::local::macro_meta::MACRO_META_SCHEMA_V10) {
                    let lagged = macro_meta.lagged_posture_state(world.tick);
                    let feats = tracker.extract_features_v10(
                        &world,
                        &map,
                        &data,
                        &structures,
                        rem_res_ratio,
                        lagged,
                    );
                    if past_min {
                        meta_adv = if early_meta_eligible {
                            macro_meta.observe_v10_early(
                                world.tick,
                                threatened || feats[47] > 0.5,
                                &feats,
                            )
                        } else {
                            macro_meta.observe_v10(
                                world.tick,
                                threatened || feats[47] > 0.5,
                                &feats,
                            )
                        };
                    }
                } else if macro_meta.schema()
                    == Some(mothman::local::macro_meta::MACRO_META_SCHEMA_V9)
                {
                    let lagged = macro_meta.lagged_posture_state(world.tick);
                    let feats = tracker.extract_features_v9(
                        &world,
                        &map,
                        &data,
                        &structures,
                        rem_res_ratio,
                        lagged,
                    );
                    if past_min {
                        meta_adv = if early_meta_eligible {
                            macro_meta.observe_v9_early(
                                world.tick,
                                threatened || feats[47] > 0.5,
                                &feats,
                            )
                        } else {
                            macro_meta.observe_v9(world.tick, threatened || feats[47] > 0.5, &feats)
                        };
                    }
                } else if macro_meta.schema()
                    == Some(mothman::local::macro_meta::MACRO_META_SCHEMA_V8)
                {
                    let lagged = macro_meta.lagged_posture_state(world.tick);
                    let feats = tracker.extract_features_v8(
                        &world,
                        &map,
                        &data,
                        &structures,
                        rem_res_ratio,
                        lagged,
                    );
                    if past_min {
                        meta_adv = if early_meta_eligible {
                            macro_meta.observe_v8_early(
                                world.tick,
                                threatened || feats[47] > 0.5,
                                &feats,
                            )
                        } else {
                            macro_meta.observe_v8(world.tick, threatened || feats[47] > 0.5, &feats)
                        };
                    }
                } else if macro_meta.schema()
                    == Some(mothman::local::macro_meta::MACRO_META_SCHEMA_V7)
                {
                    let lagged = macro_meta.lagged_posture_state(world.tick);
                    let feats = tracker.extract_features_v7(
                        &world,
                        &data,
                        &structures,
                        rem_res_ratio,
                        lagged,
                    );
                    if past_min {
                        meta_adv = if early_meta_eligible {
                            macro_meta.observe_v7_early(
                                world.tick,
                                threatened || feats[47] > 0.5,
                                &feats,
                            )
                        } else {
                            macro_meta.observe_v7(world.tick, threatened || feats[47] > 0.5, &feats)
                        };
                    }
                } else if macro_meta.schema()
                    == Some(mothman::local::macro_meta::MACRO_META_SCHEMA_V6)
                {
                    let feats =
                        tracker.extract_features_v6(&world, &data, &structures, rem_res_ratio);
                    if past_min {
                        meta_adv = if early_meta_eligible {
                            macro_meta.observe_v6_early(
                                world.tick,
                                threatened || feats[47] > 0.5,
                                &feats,
                            )
                        } else {
                            macro_meta.observe_v6(world.tick, threatened || feats[47] > 0.5, &feats)
                        };
                    }
                } else {
                    let feats =
                        tracker.extract_features_v5(&world, &data, &structures, rem_res_ratio);
                    if past_min {
                        meta_adv = if early_meta_eligible {
                            macro_meta.observe_v5_early(
                                world.tick,
                                threatened || feats[47] > 0.5,
                                &feats,
                            )
                        } else {
                            macro_meta.observe_v5(world.tick, threatened || feats[47] > 0.5, &feats)
                        };
                    }
                }
            }
        }
        let ops_min_tick = if early_meta_eligible {
            ops_pointer.early_min_tick()
        } else {
            mothman::local::ops_pointer::OPS_POINTER_MIN_TICK
        };
        let mut ops_directives = if world.tick >= ops_min_tick {
            last_ops_directives
        } else {
            operations::squads::OpsDirectives::default()
        };
        if world.tick >= ops_min_tick
            && let Some(mg) = map_graph.as_ref()
        {
            let ops_due = world.tick % mothman::local::ops_pointer::OPS_POINTER_STEP_LOOPS == 0;
            if ops_due || threatened {
                let (nf, ops_adv) = if ops_pointer.schema()
                    == Some(mothman::local::ops_pointer::OPS_POINTER_SCHEMA_V7)
                {
                    let (nf7, gf7, mask, ef) =
                        mg.extract_ops_features_v7(&world, &map, &data, &structures);
                    let adv = if early_meta_eligible {
                        ops_pointer.observe_v7_early(world.tick, threatened, &nf7, &gf7, &mask, &ef)
                    } else {
                        ops_pointer.observe_v7(world.tick, threatened, &nf7, &gf7, &mask, &ef)
                    };
                    let mut nf3 = [[0.0_f32; mothman::local::map_graph::OPS_NODE_FEAT_DIM_V3];
                        mothman::local::map_graph::MAX_MAP_NODES];
                    for i in 0..mothman::local::map_graph::MAX_MAP_NODES {
                        nf3[i].copy_from_slice(
                            &nf7[i][..mothman::local::map_graph::OPS_NODE_FEAT_DIM_V3],
                        );
                    }
                    (nf3, adv)
                } else if ops_pointer.schema()
                    == Some(mothman::local::ops_pointer::OPS_POINTER_SCHEMA_V6)
                {
                    let (nf5, gf6, mask, ef) =
                        mg.extract_ops_features_v6(&world, &map, &data, &structures);
                    let adv = if early_meta_eligible {
                        ops_pointer.observe_v6_early(world.tick, threatened, &nf5, &gf6, &mask, &ef)
                    } else {
                        ops_pointer.observe_v6(world.tick, threatened, &nf5, &gf6, &mask, &ef)
                    };
                    let mut nf3 = [[0.0_f32; mothman::local::map_graph::OPS_NODE_FEAT_DIM_V3];
                        mothman::local::map_graph::MAX_MAP_NODES];
                    for i in 0..mothman::local::map_graph::MAX_MAP_NODES {
                        nf3[i].copy_from_slice(
                            &nf5[i][..mothman::local::map_graph::OPS_NODE_FEAT_DIM_V3],
                        );
                    }
                    (nf3, adv)
                } else if ops_pointer.schema()
                    == Some(mothman::local::ops_pointer::OPS_POINTER_SCHEMA_V5)
                {
                    let (nf5, gf, mask, ef) =
                        mg.extract_ops_features_v5(&world, &map, &data, &structures);
                    let adv = if early_meta_eligible {
                        ops_pointer.observe_v5_early(world.tick, threatened, &nf5, &gf, &mask, &ef)
                    } else {
                        ops_pointer.observe_v5(world.tick, threatened, &nf5, &gf, &mask, &ef)
                    };
                    let mut nf3 = [[0.0_f32; mothman::local::map_graph::OPS_NODE_FEAT_DIM_V3];
                        mothman::local::map_graph::MAX_MAP_NODES];
                    for i in 0..mothman::local::map_graph::MAX_MAP_NODES {
                        nf3[i].copy_from_slice(
                            &nf5[i][..mothman::local::map_graph::OPS_NODE_FEAT_DIM_V3],
                        );
                    }
                    (nf3, adv)
                } else if ops_pointer.schema()
                    == Some(mothman::local::ops_pointer::OPS_POINTER_SCHEMA_V4)
                {
                    let (nf4, gf, mask, ef) =
                        mg.extract_ops_features_v4(&world, &data, &structures);
                    let adv = if early_meta_eligible {
                        ops_pointer.observe_v4_early(world.tick, threatened, &nf4, &gf, &mask, &ef)
                    } else {
                        ops_pointer.observe_v4(world.tick, threatened, &nf4, &gf, &mask, &ef)
                    };
                    let mut nf3 = [[0.0_f32; mothman::local::map_graph::OPS_NODE_FEAT_DIM_V3];
                        mothman::local::map_graph::MAX_MAP_NODES];
                    for i in 0..mothman::local::map_graph::MAX_MAP_NODES {
                        nf3[i].copy_from_slice(
                            &nf4[i][..mothman::local::map_graph::OPS_NODE_FEAT_DIM_V3],
                        );
                    }
                    (nf3, adv)
                } else {
                    let (nf3, gf, mask) = mg.extract_ops_features_v3(&world, &data, &structures);
                    let adv = if early_meta_eligible {
                        ops_pointer.observe_v3_early(world.tick, threatened, &nf3, &gf, &mask)
                    } else {
                        ops_pointer.observe_v3(world.tick, threatened, &nf3, &gf, &mask)
                    };
                    (nf3, adv)
                };
                let node_pos =
                    |opt: Option<usize>| opt.and_then(|i| mg.nodes().get(i)).map(|n| n.pos);
                let next_expand_min = if ops_pointer
                    .schema()
                    .is_some_and(|s| s >= mothman::local::ops_pointer::OPS_POINTER_SCHEMA_V6)
                {
                    ops_pointer.pointer_threshold_or(
                        mothman::local::ops_pointer::TASK_NEXT_EXPAND_OR_ANCHOR,
                        0.15,
                    ) * 0.50
                } else {
                    0.0
                };
                let next_expand_pt = (ops_adv.next_expand_prob >= next_expand_min)
                    .then(|| node_pos(ops_adv.next_expand_node))
                    .flatten();
                expansion.set_preferred_expansion(next_expand_pt);
                let active_recon_min = if ops_pointer
                    .schema()
                    .is_some_and(|s| s >= mothman::local::ops_pointer::OPS_POINTER_SCHEMA_V6)
                {
                    ops_pointer.pointer_threshold_or(
                        mothman::local::ops_pointer::TASK_ACTIVE_RECON_TARGET,
                        0.12,
                    ) * 0.50
                } else {
                    0.0
                };
                let active_recon_pt = (ops_adv.active_recon_prob >= active_recon_min)
                    .then(|| node_pos(ops_adv.active_recon_node))
                    .flatten();
                let sweep_pts = mg.cleanup_sweep_targets(&nf, world.tick, &structures, 4);
                let mut cleanup_targets = [None; 4];
                for (slot, pt) in cleanup_targets.iter_mut().zip(sweep_pts.iter().copied()) {
                    *slot = Some(pt);
                }
                ops_directives = operations::squads::OpsDirectives {
                    main_push: node_pos(ops_adv.main_push_node),
                    p_main_push: ops_adv.main_push_prob,
                    flank_backstab: node_pos(ops_adv.flank_backstab_node),
                    p_flank: ops_adv.flank_backstab_prob,
                    runby_target: node_pos(ops_adv.runby_target_node)
                        .or_else(|| mg.best_exposed_runby_node(&nf).map(|(_, p)| p)),
                    p_runby: if ops_adv.runby_target_prob > 0.0 {
                        ops_adv.runby_target_prob
                    } else if mg.best_exposed_runby_node(&nf).is_some() {
                        0.28
                    } else {
                        0.0
                    },
                    rally_hub: node_pos(ops_adv.rally_hub_node)
                        .or_else(|| Some(mg.safe_rally_hub(&nf, threatened))),
                    defend_anchor: node_pos(ops_adv.defend_anchor_node),
                    p_defend: ops_adv.defend_anchor_prob,
                    spot_target: node_pos(ops_adv.spot_target_node)
                        .or_else(|| mg.unheld_spot_nodes(&nf).first().map(|&(_, p)| p)),
                    p_spot: if ops_adv.spot_target_prob > 0.0 {
                        ops_adv.spot_target_prob
                    } else if !mg.unheld_spot_nodes(&nf).is_empty() {
                        0.26
                    } else {
                        0.0
                    },
                    active_recon_target: active_recon_pt
                        .or_else(|| mg.stalest_recon_node(&nf, world.tick).map(|(_, p)| p)),
                    p_active_recon: ops_adv.active_recon_prob,
                    cleanup_target: cleanup_targets[0],
                    cleanup_targets,
                    intel_changeling: meta_adv.intel_probs
                        [mothman::local::macro_meta::INTEL_CHANGELING_DROP],
                    intel_halluc: meta_adv.intel_probs
                        [mothman::local::macro_meta::INTEL_HALLUCINATE_SCOUT],
                    intel_shade_oracle: meta_adv.intel_probs
                        [mothman::local::macro_meta::INTEL_ADEPT_SHADE_OR_ORACLE_RECON],
                    intel_spotter: meta_adv.intel_probs
                        [mothman::local::macro_meta::INTEL_SPOTTER_UNIT_PATROL],
                    intel_perimeter: meta_adv.intel_probs
                        [mothman::local::macro_meta::INTEL_VISION_PERIMETER_SPREAD],
                    learned_worker_target: meta_adv.has_eco_targets.then(|| {
                        (meta_adv.eco_targets[mothman::local::macro_meta::ECO_WORKERS] * 100.0)
                            .round() as u32
                    }),
                    blocked_expansion_pad: active_blocked_clear_target,
                    reinforce_mode: if threatened {
                        mothman::local::ops_pointer::REINFORCE_DIVERT_HOME
                    } else {
                        ops_adv.reinforce_mode
                    },
                };
                last_ops_directives = ops_directives;
            } else {
                ops_directives.blocked_expansion_pad = active_blocked_clear_target;
                ops_directives.intel_changeling =
                    meta_adv.intel_probs[mothman::local::macro_meta::INTEL_CHANGELING_DROP];
                ops_directives.intel_halluc =
                    meta_adv.intel_probs[mothman::local::macro_meta::INTEL_HALLUCINATE_SCOUT];
                ops_directives.intel_shade_oracle = meta_adv.intel_probs
                    [mothman::local::macro_meta::INTEL_ADEPT_SHADE_OR_ORACLE_RECON];
                ops_directives.intel_spotter =
                    meta_adv.intel_probs[mothman::local::macro_meta::INTEL_SPOTTER_UNIT_PATROL];
                ops_directives.intel_perimeter =
                    meta_adv.intel_probs[mothman::local::macro_meta::INTEL_VISION_PERIMETER_SPREAD];
                ops_directives.learned_worker_target = meta_adv.has_eco_targets.then(|| {
                    (meta_adv.eco_targets[mothman::local::macro_meta::ECO_WORKERS] * 100.0).round()
                        as u32
                });
            }
        }
        let past_opening = is_post_opening(
            world.tick,
            auto_pro_book,
            resolved_opponent.is_some(),
            script.release,
            has_early_production_facility(&world, race),
        );
        let detect_alert = seen_cloak_burrow || meta_adv.need_mobile_detector || pad_needs_detector;
        apply_playstyle_tilt(
            world.tick,
            past_opening,
            race,
            threatened,
            macro_greed,
            timing_attack,
            &mut meta_adv,
            &mut ops_directives,
        );
        frame.macro_greed = macro_greed;
        frame.timing_attack = timing_attack;
        if meta_adv.need_aa {
            frame.trigger_air_warning();
        }
        frame.prefer_army = mothman::local::macro_meta::combine_prefer_army(
            frame.prefer_army,
            meta_adv.prefer_army,
            false,
        );
        frame.core_army_prob = if meta_adv.active {
            let base_p = meta_adv.intent_probs[mothman::local::macro_meta::INTENT_ARMY_DEF]
                .max(meta_adv.intent_probs[mothman::local::macro_meta::INTENT_TIMING_PUSH])
                .max(0.45);
            if race == WorkerRace::Protoss {
                base_p.max(
                    (meta_adv.comp_probs[mothman::local::macro_meta::COMP_STALKER] * 0.72)
                        .min(0.62),
                )
            } else {
                base_p
            }
        } else {
            0.45
        };
        if meta_adv.tech_priority {
            frame.macro_tech_priority = true;
        }
        frame.set_early_midgame(past_opening);
        frame.enable_reactor_lanes(&world);
        if race == WorkerRace::Terran
            && let Some(mg) = map_graph.as_ref()
        {
            frame.spotter_points = mg.perimeter_watch_points();
            if meta_adv.active {
                let p_spot =
                    meta_adv.intel_probs[mothman::local::macro_meta::INTEL_TERRAN_SPOTTER_DEPOT];
                if p_spot > 0.0 {
                    frame.spotter_depot_prob = Some(p_spot);
                }
            }
        }
        if past_opening {
            let terran_orbital_mules_cover = race == WorkerRace::Terran
                && world
                    .allies
                    .values()
                    .filter(|u| {
                        u.kind == 132
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    })
                    .count()
                    >= 4;
            frame.trim_workers = (world.food_used >= 192
                && (world.minerals >= 1500 || meta_adv.want_trim_workers))
                || (terran_orbital_mules_cover
                    && (meta_adv.want_trim_workers
                        || (world.tick >= 24_192 && world.food_used >= 176)));
            frame.remax_infra =
                world.minerals >= 1500 || world.food_used >= 180 || meta_adv.want_remax_infra;
            if meta_adv.has_eco_targets {
                use mothman::local::macro_meta as mm;
                let bt = (meta_adv.eco_targets[mm::ECO_ACTIVE_BASES] * 8.0).round() as u32;
                let wt = (meta_adv.eco_targets[mm::ECO_WORKERS] * 100.0).round() as u32;
                let gt = (meta_adv.eco_targets[mm::ECO_ACTIVE_GAS] * 12.0).round() as u32;
                let oct = (meta_adv.eco_targets[mm::ECO_OC_PF] * 8.0).round() as u32;
                let prod_targets =
                    meta_adv
                        .has_prod_targets
                        .then(|| macro_plan::LearnedProdTargets {
                            prod_sites_raw: meta_adv.eco_targets[mm::ECO_PROD_SITES] * 16.0,
                            zerg_hatcheries_raw: meta_adv.eco_targets[mm::ECO_ZERG_HATCHERIES]
                                * 8.0,
                            zerg_queens_raw: meta_adv.eco_targets[mm::ECO_ZERG_QUEENS] * 12.0,
                        });
                frame.apply_learned_eco_v7(
                    &world,
                    &data,
                    &structures,
                    [bt, wt, gt, oct],
                    macro_meta
                        .schema()
                        .is_some_and(|s| s >= mm::MACRO_META_SCHEMA_V6),
                    prod_targets,
                );
            }
        }
        let support_tech = support_tech
            || (meta_adv.allow_rush_transition && rush_commit.is_none() && past_opening);
        let research = mobility.as_mut().map(|s| s.observe(&world, &mut stats));
        if let Some(state) = pool.as_mut() {
            frame.opening = state.update(
                &world,
                danger,
                &mut stats,
                frame.combat.units_per_command(),
                research.ok_or("missing pool research data")?,
            );
            if let Some(cap) = state.worker_cap(&world, &data, stats.first_army.is_some()) {
                frame.workers_wanted = frame
                    .workers_wanted
                    .min(cap.saturating_sub(occupancy.hidden));
            }
            state.configure(
                &mut operations,
                world.tick,
                danger,
                stats.cheese_launch.is_some(),
            );
        }
        if rush_commit.is_none()
            && research == Some(research::Status::Available)
            && (race == WorkerRace::Zerg || !rush_goal || world.tick >= rush::TRANSITION_TICK)
            && (frame
                .opening
                .is_some_and(|o| world.food_used >= o.book.speed_supply)
                || !twelve_pool)
        {
            frame.mobility = mobility
                .as_ref()
                .and_then(|p| research::Step::observe(p.goal, &world, &data, &frame.combat));
        }
        if let Some(project) = blink.as_mut()
            && project.observe(&world, &mut stats) == research::Status::Available
            && rush_commit.is_none()
            && !threatened
            && let Some(stalkers) = &frame.advanced
        {
            frame.blink = research::blink_step(project.goal, &world, &data, stalkers);
        }
        if (!rush_goal || world.tick >= rush::TRANSITION_TICK)
            && let Some(project) = glial.as_mut()
            && project.observe(&world, &mut stats) == research::Status::Available
        {
            frame.roach_tech = macro_plan::roach_tech::Plan::observe(
                &frame,
                &world,
                &data,
                project.goal,
                threats::observe_with_history(&world, &data, &map, &structures),
                stats.lair_order,
            );
        }
        // Reactive early cloaked/burrow static + mobile detection (#605 Target #5 / #5257861):
        // strictly gated on `seen_cloak_burrow` (actual observed cloak, burrow, or unseen
        // mineral-line damage) so non-cloak < 5:00 openings stay 100% untouched.
        if seen_cloak_burrow && rush_commit.is_none() {
            match race {
                WorkerRace::Protoss => {
                    if frame.support.is_none()
                        && let Some(robo) =
                            support_tech::Plan::observe(&world, &data, WorkerRace::Protoss)
                    {
                        frame.support = Some(robo);
                    }
                    if frame.detector.is_none()
                        && let Some(obs) =
                            mothman::economy::CombatProduction::observe_observer(&world, &data)
                        && obs.total_units() < 2
                        && !obs.observed_pending()
                    {
                        frame.detector = Some(obs);
                    }
                    let has_observer = world.allies.values().any(|u| {
                        u.kind == mothman::economy::OBSERVER
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    });
                    if !has_observer
                        && frame.air_site.is_none()
                        && let Some(can) = air_site::Plan::observe_anchor(
                            &world,
                            &data,
                            OpeningBuilding::PhotonCannon,
                            1,
                            2,
                            false,
                        )
                    {
                        frame.air_site = Some(can);
                    }
                }
                WorkerRace::Terran => {
                    let has_turret = world.allies.values().any(|u| {
                        u.kind == 23
                            && u.health > 0.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    });
                    if !has_turret
                        && frame.air_site.is_none()
                        && let Some(tur) = air_site::Plan::observe_anchor(
                            &world,
                            &data,
                            OpeningBuilding::MissileTurret,
                            1,
                            2,
                            false,
                        )
                    {
                        frame.air_site = Some(tur);
                    }
                }
                WorkerRace::Zerg => {
                    let has_lair_or_hive = world.allies.values().any(|u| {
                        matches!(u.kind, 100 | 101)
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    });
                    let has_spore = world.allies.values().any(|u| {
                        u.kind == 99
                            && u.health > 0.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    });
                    if !has_lair_or_hive
                        && !has_spore
                        && frame.air_site.is_none()
                        && let Some(sp) = air_site::Plan::observe_anchor(
                            &world,
                            &data,
                            OpeningBuilding::SporeCrawler,
                            1,
                            2,
                            false,
                        )
                    {
                        frame.air_site = Some(sp);
                    }
                }
            }
        }
        frame.counter_air(&world, &data, stats.lair_order, &structures, &contacts);
        let active = study_start.is_none_or(|start| world.tick >= start);
        let mut army = mothman::perception::field_army(&world, &data);
        let (mut front_clusters, mut active_front_tags, all_combat_tags) =
            if active && world.tick < limit && pro_policy.policy.is_active() {
                let combat = mothman::perception::combat_units(&world, &data);
                let clusters = mothman::defense::pro_policy::active_front_clusters_for_policy(
                    &world,
                    &data,
                    &combat,
                    pro_policy.policy,
                );
                let active_tags: std::collections::BTreeSet<u64> = clusters
                    .iter()
                    .flat_map(|c| c.tags.iter().copied())
                    .collect();
                if !active_tags.is_empty() {
                    let tag_vec: Vec<u64> = active_tags.iter().copied().collect();
                    let casters = mothman::defense::pro_policy::caster_query_tags(&world, &tag_vec);
                    if !casters.is_empty() {
                        let ready = game.available_abilities(&casters, false)?;
                        for (tag, ids) in ready {
                            if let Some(u) = world.allies.get_mut(&tag) {
                                u.ready = Some(ids);
                            }
                        }
                    }
                }
                (clusters, active_tags, combat)
            } else {
                (Vec::new(), std::collections::BTreeSet::new(), Vec::new())
            };
        // Throttled Ghost Academy silo check (every 112L, only when unarmed & Ghost alive & funded)
        // so SC2 explicitly confirms 710 (ArmSiloWithNuke) is ready before entering soft_candidates (#430).
        if past_opening
            && world.tick < limit
            && race == WorkerRace::Terran
            && world.minerals >= 100
            && world.vespene >= 100
            && world.tick.saturating_sub(last_nuke_probe_tick) >= 112
            && !rejected_ability_cooldown
                .get(&710)
                .is_some_and(|&until| world.tick < until)
        {
            let has_ghost = world.allies.values().any(|u| {
                u.kind == 50
                    && u.health > 0.0
                    && u.progress >= 1.0
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
            });
            if has_ghost {
                let acad_tags: Vec<u64> = world
                    .allies
                    .values()
                    .filter(|u| {
                        u.kind == 26
                            && u.health > 0.0
                            && u.progress >= 1.0
                            && u.orders.is_empty()
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                            && !nuke_armed_academies.contains(&u.tag)
                    })
                    .map(|u| u.tag)
                    .collect();
                if !acad_tags.is_empty() {
                    last_nuke_probe_tick = world.tick;
                    let ready = game.available_abilities(&acad_tags, false)?;
                    let mut saw_unarmed = std::collections::BTreeSet::new();
                    for (tag, ids) in ready {
                        if ids.contains(&710) {
                            saw_unarmed.insert(tag);
                        }
                        if let Some(u) = world.allies.get_mut(&tag) {
                            u.ready = Some(ids);
                        }
                    }
                    for tag in acad_tags {
                        if !saw_unarmed.contains(&tag) {
                            nuke_armed_academies.insert(tag);
                        }
                    }
                }
            }
        }
        if rush_commit.is_none() && support_tech && race != WorkerRace::Zerg {
            use mothman::local::macro_meta::{self as mm, soft_spend_utility};
            let tech = support_tech::Plan::observe(&world, &data, race)
                .ok_or("missing support tech data")?;
            tech_stats.observe(world.tick, &tech);
            frame.threatened = threatened;
            // Pace concurrent new tech structures (prevents Protoss/Terran sinking 1500m into
            // 4 simultaneous tech buildings while starving Nexus/Gateway scaling, #425).
            let tech_building_in_progress = world.allies.values().any(|u| {
                matches!(
                    u.kind,
                    26 | 29 | 30 | 64 | 68 | 69 | 70 | 91 | 92 | 93 | 94 | 96 | 504
                ) && u.health > 0.
                    && u.progress < 1.0
                    && !world.dead_units.contains(&u.tag)
            });
            let surplus_anchor_scale = (world.minerals as f32 / 1000.0).clamp(0.0, 1.0);
            let push_soft = |frame: &mut macro_plan::Frame,
                             label: &'static str,
                             prob: f32,
                             existing: f32,
                             scale: f32,
                             allow_when_threatened: bool,
                             action: macro_plan::SoftMacroAction| {
                let is_new_tech_bld = matches!(
                    &action,
                    macro_plan::SoftMacroAction::Support(p)
                        if !p.building.goal_already_complete()
                            && matches!(
                                p.kind(),
                                OpeningBuilding::GhostAcademy
                                    | OpeningBuilding::FusionCore
                                    | OpeningBuilding::FleetBeacon
                                    | OpeningBuilding::RoboticsBay
                                    | OpeningBuilding::TemplarArchive
                                    | OpeningBuilding::DarkShrine
                                    | OpeningBuilding::HydraliskDen
                                    | OpeningBuilding::LurkerDen
                                    | OpeningBuilding::BanelingNest
                                    | OpeningBuilding::Spire
                                    | OpeningBuilding::InfestationPit
                                    | OpeningBuilding::UltraliskCavern
                            )
                );
                let paced_prob = if is_new_tech_bld && tech_building_in_progress {
                    prob * 0.30
                } else {
                    prob
                };
                let cand = macro_plan::SoftMacroCandidate {
                    label,
                    utility: 0.0,
                    allow_when_threatened,
                    allow_gas_escrow: true,
                    action,
                };
                let cost = cand.price();
                let u = soft_spend_utility(
                    paced_prob,
                    existing,
                    scale,
                    world.minerals,
                    world.vespene,
                    cost.minerals,
                    cost.gas,
                );
                if u > 0.01 {
                    frame
                        .soft_candidates
                        .push(macro_plan::SoftMacroCandidate { utility: u, ..cand });
                }
            };

            if race == WorkerRace::Terran {
                // Pre-5:00 opening-compatible Terran Starport/Medivac + Combat Shield.
                if !past_opening {
                    if tech.unit.completed_units() >= 1
                        && let Some(med) = support_tech::Plan::observe_medivac(&world, &data)
                    {
                        let bio_count = world
                            .allies
                            .values()
                            .filter(|u| {
                                matches!(u.kind, 48 | 51)
                                    && u.health > 0.
                                    && !u.hallucination
                                    && !world.dead_units.contains(&u.tag)
                            })
                            .count() as u32;
                        let med_target = (bio_count / 6).clamp(2, 6);
                        if med.unit.total_units() < med_target {
                            frame.medivac = Some(med);
                        }
                    }
                    if (world.upgrades.contains(&research::STIM) || stats.stim_order.is_some())
                        && let Some(project) = combat_shield.as_mut()
                        && project.observe(&world, &mut stats) == research::Status::Available
                    {
                        frame.extra_upgrade =
                            research::Step::observe(project.goal, &world, &data, &frame.combat);
                    }
                } else {
                    // Unified Soft-Utility Terran Allocator (>= 5:00, ZERO hardcoded priority ladders!).
                    let enemy_air_cnt = world
                        .enemies
                        .values()
                        .filter(|e| {
                            !e.hallucination
                                && !world.dead_units.contains(&e.tag)
                                && matches!(
                                    e.kind,
                                    4 | 35 | 55 | 57 | 79 | 80 | 108 | 114 | 495 | 496 | 689 | 734
                                )
                        })
                        .count();
                    if enemy_air_cnt > 0 {
                        recent_enemy_air_peak = recent_enemy_air_peak.max(enemy_air_cnt);
                        last_enemy_air_tick = world.tick;
                    } else if world.tick.saturating_sub(last_enemy_air_tick) > 2688 {
                        recent_enemy_air_peak = 0;
                    }
                    let eff_enemy_air = if world.tick.saturating_sub(last_enemy_air_tick) <= 2688 {
                        enemy_air_cnt.max(recent_enemy_air_peak)
                    } else {
                        enemy_air_cnt
                    };
                    let enemy_roach_cnt = world
                        .enemies
                        .values()
                        .filter(|e| {
                            !e.hallucination
                                && !world.dead_units.contains(&e.tag)
                                && matches!(e.kind, 110 | 118)
                        })
                        .count();
                    if enemy_roach_cnt > 0 {
                        recent_enemy_roach_peak = recent_enemy_roach_peak.max(enemy_roach_cnt);
                        last_enemy_roach_tick = world.tick;
                    } else if world.tick.saturating_sub(last_enemy_roach_tick) > 2688 {
                        recent_enemy_roach_peak = 0;
                    }
                    let eff_enemy_roaches =
                        if world.tick.saturating_sub(last_enemy_roach_tick) <= 2688 {
                            enemy_roach_cnt.max(recent_enemy_roach_peak)
                        } else {
                            enemy_roach_cnt
                        };
                    let enemy_armored_ground = world
                        .enemies
                        .values()
                        .filter(|e| {
                            !e.hallucination
                                && !world.dead_units.contains(&e.tag)
                                && matches!(
                                    e.kind,
                                    4 | 32
                                        | 33
                                        | 51
                                        | 52
                                        | 74
                                        | 83
                                        | 109
                                        | 110
                                        | 118
                                        | 141
                                        | 502
                                        | 503
                                        | 688
                                )
                        })
                        .count();
                    if enemy_armored_ground > 0 {
                        recent_enemy_armored_peak =
                            recent_enemy_armored_peak.max(enemy_armored_ground);
                        last_enemy_armored_tick = world.tick;
                    } else if world.tick.saturating_sub(last_enemy_armored_tick) > 2688 {
                        recent_enemy_armored_peak = 0;
                    }
                    let eff_enemy_armored =
                        if world.tick.saturating_sub(last_enemy_armored_tick) <= 2688 {
                            enemy_armored_ground.max(recent_enemy_armored_peak)
                        } else {
                            enemy_armored_ground
                        };
                    let enemy_colossus_or_heavy_air = eff_enemy_air > 0;
                    let bio_count = world
                        .allies
                        .values()
                        .filter(|u| {
                            matches!(u.kind, 48 | 51)
                                && u.health > 0.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                        })
                        .count() as f32;
                    let marauder_count = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.kind == 51
                                && u.health > 0.
                                && u.progress >= 1.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                        })
                        .count();
                    let mine_count = world
                        .allies
                        .values()
                        .filter(|u| {
                            matches!(u.kind, 498 | 500)
                                && u.health > 0.
                                && u.progress >= 1.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                        })
                        .count();
                    let has_ghost_acad = world.allies.values().any(|u| {
                        u.kind == 26
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    });
                    let has_armory = world.allies.values().any(|u| {
                        u.kind == 29
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    });
                    let bio_invest: u32 = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.health > 0.
                                && u.progress >= 1.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                        })
                        .map(|u| match u.kind {
                            48 | 49 => 50,
                            51 => 100,
                            _ => 0,
                        })
                        .sum();

                    if let Some(mut med) = support_tech::Plan::observe_medivac(&world, &data) {
                        med.unit = med.unit.with_reactor_lane(&world);
                        let existing = med.unit.total_units() as f32;
                        let bio_scale = (bio_count / 6.0).clamp(1.5, 4.5);
                        let p = if meta_adv.active {
                            meta_adv.intent_probs[mm::INTENT_ARMY_DEF]
                                .max(meta_adv.intent_probs[mm::INTENT_TIMING_PUSH])
                        } else {
                            0.75
                        };
                        push_soft(
                            &mut frame,
                            "t_medivac",
                            p,
                            existing,
                            bio_scale,
                            true,
                            macro_plan::SoftMacroAction::Support(med),
                        );
                    }
                    let mut ghost_total = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.kind == 50
                                && u.health > 0.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                        })
                        .count() as u32;
                    let mut mine_total = mine_count as u32;
                    if let Some(mut vik) = support_tech::Plan::observe_viking(&world, &data) {
                        vik.unit = vik.unit.with_reactor_lane(&world);
                        let existing = vik.unit.total_units() as f32;
                        let meta_aa = if meta_adv.active {
                            meta_adv.comp_probs[mm::COMP_VIKING_AA]
                                .max(meta_adv.air_tech_prob)
                                .max(meta_adv.research_probs[mm::RES_AIR_AA_TECH])
                        } else {
                            0.0
                        };
                        let (p, scale) = terran_viking_comp_params(
                            world.tick,
                            resolved_opponent,
                            eff_enemy_air,
                            meta_aa,
                        );
                        push_soft(
                            &mut frame,
                            "t_viking",
                            p,
                            existing,
                            scale,
                            true,
                            macro_plan::SoftMacroAction::Support(vik),
                        );
                    }
                    if (if meta_adv.active {
                        meta_adv.comp_probs[mm::COMP_CYCLONE] >= 0.35
                    } else {
                        resolved_opponent == Some(mothman::transport::game::Sc2Race::Terran)
                    }) && let Some(cyc) = support_tech::Plan::observe_cyclone(&world, &data)
                        && cyc.unit.total_units() < 3
                    {
                        let existing = cyc.unit.total_units() as f32;
                        let p = if meta_adv.active {
                            meta_adv.comp_probs[mm::COMP_CYCLONE]
                        } else {
                            0.50
                        };
                        push_soft(
                            &mut frame,
                            "t_cyclone",
                            p,
                            existing,
                            1.4,
                            true,
                            macro_plan::SoftMacroAction::Support(cyc),
                        );
                    }
                    if let Some(mut hel) = support_tech::Plan::observe_hellion(&world, &data) {
                        hel.unit = hel.unit.with_reactor_lane(&world);
                        for u in world.allies.values() {
                            if matches!(u.kind, 53 | 484)
                                && u.health > 0.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                            {
                                seen_own_hellions.insert(u.tag);
                            }
                        }
                        let hellbat_cnt = world
                            .allies
                            .values()
                            .filter(|u| {
                                u.kind == 484
                                    && u.health > 0.
                                    && !u.hallucination
                                    && !world.dead_units.contains(&u.tag)
                            })
                            .count() as u32;
                        let existing_hellions = hel.unit.total_units().saturating_add(hellbat_cnt);
                        let cumulative_hellions = (seen_own_hellions.len() as u32)
                            .saturating_add(hel.unit.pending_count())
                            .max(accepted_hellion_orders)
                            .max(existing_hellions)
                            .max(
                                stats.army_by_kind.get(&53).copied().unwrap_or(0)
                                    + stats.army_by_kind.get(&484).copied().unwrap_or(0),
                            );
                        let has_siege_tank = world.allies.values().any(|u| {
                            u.health > 0.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                                && (matches!(u.kind, 32 | 33)
                                    || (u.kind == 27 && u.orders.iter().any(|o| o.ability == 591)))
                        });
                        if let Some((p, hel_scale, allow_threat)) = terran_hellion_comp_params(
                            world.tick,
                            resolved_opponent,
                            existing_hellions,
                            cumulative_hellions,
                            has_siege_tank,
                            bio_count,
                            eff_enemy_roaches,
                            eff_enemy_armored,
                            meta_adv.active,
                            meta_adv.comp_probs[mm::COMP_HELLION],
                        ) {
                            push_soft(
                                &mut frame,
                                "t_hellion",
                                p,
                                existing_hellions as f32,
                                hel_scale,
                                allow_threat,
                                macro_plan::SoftMacroAction::Support(hel),
                            );
                        }
                    }
                    if meta_adv.active
                        && meta_adv.comp_probs[mm::COMP_MARAUDER] >= 0.40
                        && let Some(mar) =
                            mothman::economy::CombatProduction::observe_marauder(&world, &data)
                        && mar.prerequisites_ready()
                    {
                        let existing = mar.total_units() as f32;
                        let mar_scale = (bio_count / 4.0).clamp(2.5, 8.0);
                        push_soft(
                            &mut frame,
                            "t_marauder",
                            meta_adv.comp_probs[mm::COMP_MARAUDER],
                            existing,
                            mar_scale,
                            true,
                            macro_plan::SoftMacroAction::Unit(mar),
                        );
                    }
                    if (has_ghost_acad
                        || terran_tech_building_bio_ready(bio_count, world.tick, world.vespene))
                        && let Some(gh) = support_tech::Plan::observe_ghost(&world, &data)
                    {
                        ghost_total = ghost_total.max(gh.unit.total_units());
                        let existing = gh.unit.total_units() as f32;
                        let ghost_p = if meta_adv.active {
                            meta_adv.comp_probs[mm::COMP_GHOST_EMP]
                        } else {
                            0.0
                        };
                        let eg_tech = if meta_adv.active {
                            meta_adv.endgame_probs[mm::EG_TECH_SWITCH]
                        } else {
                            0.0
                        };
                        let (p, scale, allow_threat) = terran_ghost_comp_params(
                            has_ghost_acad,
                            existing,
                            world.vespene,
                            resolved_opponent,
                            meta_adv.active,
                            ghost_p,
                            eg_tech,
                            frame.core_army_prob,
                        );
                        push_soft(
                            &mut frame,
                            "t_ghost",
                            p,
                            existing,
                            scale,
                            allow_threat,
                            macro_plan::SoftMacroAction::Support(gh),
                        );
                    }
                    if let Some(mut wm) = support_tech::Plan::observe_widow_mine(&world, &data) {
                        wm.unit = wm.unit.with_reactor_lane(&world);
                        mine_total = mine_total.max(wm.unit.total_units());
                        let existing = wm.unit.total_units() as f32;
                        let wm_scale = (bio_count / 14.0).clamp(1.0, 2.2);
                        let p = if meta_adv.active {
                            meta_adv.comp_probs[mm::COMP_WIDOW_MINE]
                        } else {
                            0.22
                        };
                        push_soft(
                            &mut frame,
                            "t_widow_mine",
                            p,
                            existing,
                            wm_scale,
                            true,
                            macro_plan::SoftMacroAction::Support(wm),
                        );
                    }
                    if let Some(mut lib) = support_tech::Plan::observe_liberator(&world, &data) {
                        lib.unit = lib.unit.with_reactor_lane(&world);
                        let existing = lib.unit.total_units() as f32;
                        let lib_p = macro_meta.calibrated_comp_prob(
                            mm::COMP_LIBERATOR,
                            meta_adv.comp_probs[mm::COMP_LIBERATOR],
                        );
                        let (p, scale) = terran_liberator_comp_params(
                            world.tick,
                            resolved_opponent,
                            meta_adv.active,
                            lib_p,
                            meta_adv.endgame_probs[mm::EG_STARVE_MAP_SPLIT],
                            meta_adv.endgame_probs[mm::EG_TECH_SWITCH],
                        );
                        push_soft(
                            &mut frame,
                            "t_liberator",
                            p,
                            existing,
                            scale,
                            false,
                            macro_plan::SoftMacroAction::Support(lib),
                        );
                    }
                    if let Some(rav) = support_tech::Plan::observe_raven(&world, &data)
                        && rav.unit.total_units() < 2
                    {
                        let existing = rav.unit.total_units() as f32;
                        let enemy_zerg_lurker_tech = structures
                            .records()
                            .any(|r| matches!(r.kind, 91 | 101 | 504))
                            || world.enemies.values().any(|e| {
                                !e.hallucination
                                    && !world.dead_units.contains(&e.tag)
                                    && matches!(
                                        e.kind,
                                        91 | 101 | 107 | 117 | 501 | 502 | 503 | 504
                                    )
                            });
                        let (p, scale, allow_threat) = terran_raven_comp_params(
                            world.tick,
                            resolved_opponent,
                            detect_alert,
                            enemy_zerg_lurker_tech,
                            rav.unit.total_units(),
                            meta_adv.active,
                            meta_adv.comp_probs[mm::COMP_RAVEN],
                            meta_adv.intel_probs[mm::INTEL_SENSOR_TOWER_OR_RAVEN_VISION],
                        );
                        push_soft(
                            &mut frame,
                            "t_raven",
                            p,
                            existing,
                            scale,
                            allow_threat,
                            macro_plan::SoftMacroAction::Support(rav),
                        );
                    }
                    if (world.tick >= 10080 || meta_adv.comp_probs[mm::COMP_BATTLECRUISER] >= 0.45)
                        && let Some(bc) = support_tech::Plan::observe_battlecruiser(&world, &data)
                    {
                        let existing = bc.unit.total_units() as f32;
                        let p = if meta_adv.active {
                            meta_adv.comp_probs[mm::COMP_BATTLECRUISER]
                        } else {
                            0.0
                        };
                        push_soft(
                            &mut frame,
                            "t_battlecruiser",
                            p,
                            existing,
                            1.5,
                            false,
                            macro_plan::SoftMacroAction::Support(bc),
                        );
                    }
                    if has_ghost_acad
                        && let Some(nuke) =
                            mothman::economy::CombatProduction::observe_nuke_arm(&world, &data)
                        && !nuke.observed_pending()
                        && nuke.open_slots().next().is_some()
                    {
                        let p = if meta_adv.active {
                            meta_adv.endgame_probs[mm::EG_STARVE_MAP_SPLIT]
                                .max(meta_adv.comp_probs[mm::COMP_GHOST_EMP] * 0.75)
                        } else {
                            0.22
                        };
                        push_soft(
                            &mut frame,
                            "t_nuke_arm",
                            p,
                            0.0,
                            1.0,
                            false,
                            macro_plan::SoftMacroAction::Unit(nuke),
                        );
                    }
                    let combat_shield_status = combat_shield
                        .as_mut()
                        .map(|p| p.observe(&world, &mut stats));
                    let combat_shield_done_or_started =
                        world.upgrades.contains(&research::COMBAT_SHIELD)
                            || matches!(
                                combat_shield_status,
                                Some(
                                    research::Status::Pending
                                        | research::Status::Started
                                        | research::Status::Complete
                                )
                            );
                    if (world.upgrades.contains(&research::STIM) || stats.stim_order.is_some())
                        && combat_shield_status == Some(research::Status::Available)
                        && let Some(project) = combat_shield.as_ref()
                        && let Some(step) =
                            research::Step::observe(project.goal, &world, &data, &frame.combat)
                    {
                        let p = study_adjusted_prob(
                            &step,
                            meta_adv.active,
                            meta_adv.research_probs[mm::RES_CORE_UNIT],
                            mm::RESEARCH_HEAD_BASE_RATES[mm::RES_CORE_UNIT],
                            frame.core_army_prob,
                            0.70,
                        );
                        push_soft(
                            &mut frame,
                            "t_combat_shield",
                            p,
                            0.0,
                            1.0,
                            true,
                            macro_plan::SoftMacroAction::Upgrade(step),
                        );
                    }
                    let has_fusion_core = world.allies.values().any(|u| {
                        u.kind == 30
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    });
                    let banshee_total =
                        count_units_or_training(&world, &data, &[55], &[28], &[55], None);
                    let liberator_total =
                        count_units_or_training(&world, &data, &[689, 734], &[28], &[689], None);
                    let hellion_total =
                        count_units_or_training(&world, &data, &[53, 484], &[27], &[53, 484], None);
                    let terran_inf_3_3_done = world
                        .upgrades
                        .contains(&research::TERRAN_INFANTRY_WEAPONS_3)
                        && world.upgrades.contains(&research::TERRAN_INFANTRY_ARMOR_3);
                    for project in &mut special_upgrades {
                        if project.observe(&world, &mut stats) != research::Status::Available {
                            continue;
                        }
                        let id = project.goal.upgrade.id;
                        let ready_only = matches!(
                            id,
                            research::BANSHEE_CLOAK
                                | research::LIBERATOR_AG_RANGE
                                | research::HIGH_CAPACITY_BARRELS
                                | research::HI_SEC_AUTO_TRACKING
                                | research::TERRAN_BUILDING_ARMOR
                        );
                        let is_engbay_luxury = matches!(
                            id,
                            research::HI_SEC_AUTO_TRACKING | research::TERRAN_BUILDING_ARMOR
                        );
                        let eligible = if ready_only {
                            terran_ready_facility_upgrade_eligible(
                                id,
                                world.tick,
                                banshee_total,
                                liberator_total,
                                has_fusion_core,
                                hellion_total,
                                terran_inf_3_3_done,
                                bio_count,
                            )
                        } else {
                            terran_special_upgrade_eligible(
                                id,
                                marauder_count,
                                combat_shield_done_or_started,
                                ghost_total,
                                has_ghost_acad,
                                has_armory,
                                mine_total,
                            )
                        };
                        let (label, raw_p, base_rate, fallback) = match id {
                            research::CONCUSSIVE_SHELLS => (
                                "t_concussive",
                                meta_adv.research_probs[mm::RES_CORE_UNIT],
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_CORE_UNIT],
                                0.40,
                            ),
                            research::PERSONAL_CLOAKING => (
                                "t_cloak",
                                meta_adv.research_probs[mm::RES_DETECT_TECH]
                                    .max(meta_adv.comp_probs[mm::COMP_GHOST_EMP]),
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_DETECT_TECH],
                                0.40,
                            ),
                            research::DRILLING_CLAWS => (
                                "t_drill_claws",
                                meta_adv.research_probs[mm::RES_CORE_UNIT]
                                    .max(meta_adv.comp_probs[mm::COMP_WIDOW_MINE]),
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_CORE_UNIT],
                                0.35,
                            ),
                            research::BANSHEE_CLOAK => (
                                "t_banshee_cloak",
                                meta_adv.research_probs[mm::RES_DETECT_TECH],
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_DETECT_TECH],
                                0.55,
                            ),
                            research::LIBERATOR_AG_RANGE => (
                                "t_lib_range",
                                meta_adv.research_probs[mm::RES_AIR_AA_TECH]
                                    .max(meta_adv.comp_probs[mm::COMP_LIBERATOR] * 0.50),
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_AIR_AA_TECH],
                                0.55,
                            ),
                            research::HIGH_CAPACITY_BARRELS => (
                                "t_blue_flame",
                                meta_adv.research_probs[mm::RES_CORE_UNIT]
                                    .max(meta_adv.comp_probs[mm::COMP_HELLION] * 0.50),
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_CORE_UNIT],
                                0.50,
                            ),
                            research::HI_SEC_AUTO_TRACKING => (
                                "t_hisec",
                                meta_adv.research_probs[mm::RES_AIR_AA_TECH]
                                    .max(meta_adv.endgame_probs[mm::EG_STATIC_ANCHOR] * 0.40),
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_AIR_AA_TECH],
                                0.45,
                            ),
                            research::TERRAN_BUILDING_ARMOR => (
                                "t_bldg_armor",
                                meta_adv.research_probs[mm::RES_HIVE_T3_TECH]
                                    .max(meta_adv.endgame_probs[mm::EG_STATIC_ANCHOR] * 0.40),
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_HIVE_T3_TECH],
                                0.45,
                            ),
                            _ => ("", 0.0, 0.10, 0.0),
                        };
                        let step = if !eligible {
                            None
                        } else if ready_only {
                            research::Step::observe_ready_facility(project.goal, &world, 300)
                        } else {
                            research::Step::observe_investment(project.goal, &world, &data, 300)
                        };
                        if let Some(step) = step {
                            let p = if is_engbay_luxury {
                                if meta_adv.active { raw_p } else { fallback }
                            } else {
                                study_adjusted_prob(
                                    &step,
                                    meta_adv.active,
                                    raw_p,
                                    base_rate,
                                    frame.core_army_prob,
                                    fallback,
                                )
                            };
                            let prev_len = frame.soft_candidates.len();
                            push_soft(
                                &mut frame,
                                label,
                                p,
                                0.0,
                                1.0,
                                false,
                                macro_plan::SoftMacroAction::Upgrade(step),
                            );
                            if is_engbay_luxury
                                && frame.soft_candidates.len() > prev_len
                                && let Some(last) = frame.soft_candidates.last_mut()
                            {
                                last.allow_gas_escrow = false;
                            }
                        }
                    }
                    if let Some(step) = pick_upgrade_chain_step(
                        &mut weapons_chain,
                        &mut armor_chain,
                        &world,
                        &data,
                        &mut stats,
                        has_armory,
                        has_armory,
                        bio_invest.max(300),
                        UpgradeChainOrder::Balanced,
                    ) {
                        let raw_p = meta_adv.research_probs[mm::RES_ATK_ARM_1]
                            .max(meta_adv.research_probs[mm::RES_ATK_ARM_2_3])
                            .max(meta_adv.intent_probs[mm::INTENT_TECH_UPG]);
                        let p = study_adjusted_prob(
                            &step,
                            meta_adv.active,
                            raw_p,
                            mm::RESEARCH_HEAD_BASE_RATES[mm::RES_ATK_ARM_1],
                            frame.core_army_prob,
                            0.62,
                        );
                        push_soft(
                            &mut frame,
                            "t_inf_upg",
                            p,
                            0.0,
                            1.0,
                            false,
                            macro_plan::SoftMacroAction::Upgrade(step),
                        );
                    }
                    let any_t1_started_or_done = world
                        .upgrades
                        .contains(&research::TERRAN_INFANTRY_WEAPONS_1)
                        || world.upgrades.contains(&research::TERRAN_INFANTRY_ARMOR_1)
                        || world.allies.values().any(|u| {
                            u.kind == 22
                                && !u.orders.is_empty()
                                && !world.dead_units.contains(&u.tag)
                        });
                    if !has_armory
                        && any_t1_started_or_done
                        && terran_tech_building_bio_ready(bio_count, world.tick, world.vespene)
                        && let Some(step) =
                            research::Step::build_only(OpeningBuilding::Armory, &world, &data, 1)
                    {
                        let p = if meta_adv.active {
                            meta_adv.research_probs[mm::RES_ATK_ARM_2_3]
                        } else {
                            0.58
                        };
                        push_soft(
                            &mut frame,
                            "t_armory",
                            p,
                            0.0,
                            1.0,
                            false,
                            macro_plan::SoftMacroAction::Upgrade(step),
                        );
                    }
                    if has_armory {
                        let (
                            mut mech_air_cnt,
                            mut veh_invest,
                            mut ship_invest,
                            mut support_ship_invest,
                        ) = (0u32, 0u32, 0u32, 0u32);
                        let ability_is = |ab: u32, kind: u32| {
                            data.units.get(&kind).is_some_and(|t| t.ability == ab)
                        };
                        for u in world.allies.values().filter(|u| {
                            u.health > 0. && !u.hallucination && !world.dead_units.contains(&u.tag)
                        }) {
                            match u.kind {
                                32 | 33 => {
                                    mech_air_cnt += 1;
                                    veh_invest += 275;
                                }
                                692 => {
                                    mech_air_cnt += 1;
                                    veh_invest += 250;
                                }
                                53 | 484 | 498 | 500 => {
                                    mech_air_cnt += 1;
                                    veh_invest += 100;
                                }
                                52 | 691 => {
                                    mech_air_cnt += 1;
                                    veh_invest += 500;
                                }
                                34 | 35 => {
                                    mech_air_cnt += 1;
                                    ship_invest += 225;
                                }
                                689 | 734 => {
                                    mech_air_cnt += 1;
                                    ship_invest += 300;
                                }
                                55 => {
                                    mech_air_cnt += 1;
                                    ship_invest += 250;
                                }
                                57 => {
                                    mech_air_cnt += 1;
                                    ship_invest += 700;
                                }
                                54 => {
                                    mech_air_cnt += 1;
                                    support_ship_invest += 200;
                                }
                                56 => {
                                    mech_air_cnt += 1;
                                    support_ship_invest += 300;
                                }
                                27 => {
                                    for o in &u.orders {
                                        if ability_is(o.ability, 33) {
                                            mech_air_cnt += 1;
                                            veh_invest += 275;
                                        } else if ability_is(o.ability, 692) {
                                            mech_air_cnt += 1;
                                            veh_invest += 250;
                                        } else if ability_is(o.ability, 53)
                                            || ability_is(o.ability, 484)
                                            || ability_is(o.ability, 498)
                                        {
                                            mech_air_cnt += 1;
                                            veh_invest += 100;
                                        } else if ability_is(o.ability, 52) {
                                            mech_air_cnt += 1;
                                            veh_invest += 500;
                                        }
                                    }
                                }
                                28 => {
                                    for o in &u.orders {
                                        if ability_is(o.ability, 34) {
                                            mech_air_cnt += 1;
                                            ship_invest += 225;
                                        } else if ability_is(o.ability, 689) {
                                            mech_air_cnt += 1;
                                            ship_invest += 300;
                                        } else if ability_is(o.ability, 55) {
                                            mech_air_cnt += 1;
                                            ship_invest += 250;
                                        } else if ability_is(o.ability, 57) {
                                            mech_air_cnt += 1;
                                            ship_invest += 700;
                                        } else if ability_is(o.ability, 54) {
                                            mech_air_cnt += 1;
                                            support_ship_invest += 200;
                                        } else if ability_is(o.ability, 56) {
                                            mech_air_cnt += 1;
                                            support_ship_invest += 300;
                                        }
                                    }
                                }
                                _ => {}
                            }
                        }
                        let total_mech_air = veh_invest + ship_invest + support_ship_invest;
                        if mech_air_cnt >= 2 && total_mech_air >= 300 {
                            let step = if veh_invest >= ship_invest && veh_invest >= 250 {
                                pick_ready_upgrade_chain_step(
                                    &mut mech_weapons_chain,
                                    &mut mech_armor_chain,
                                    &world,
                                    &mut stats,
                                    true,
                                    true,
                                    total_mech_air,
                                    UpgradeChainOrder::Balanced,
                                )
                            } else if ship_invest >= 250 {
                                pick_ready_upgrade_chain_step(
                                    &mut ship_weapons_chain,
                                    &mut mech_armor_chain,
                                    &world,
                                    &mut stats,
                                    true,
                                    true,
                                    total_mech_air,
                                    UpgradeChainOrder::Balanced,
                                )
                            } else {
                                pick_ready_upgrade_chain_step(
                                    &mut mech_armor_chain,
                                    &mut mech_weapons_chain,
                                    &world,
                                    &mut stats,
                                    true,
                                    true,
                                    total_mech_air,
                                    UpgradeChainOrder::Balanced,
                                )
                            };
                            if let Some(step) = step {
                                let raw_p = meta_adv.research_probs[mm::RES_ATK_ARM_1]
                                    .max(meta_adv.research_probs[mm::RES_ATK_ARM_2_3])
                                    .max(meta_adv.research_probs[mm::RES_AIR_AA_TECH])
                                    .max(meta_adv.intent_probs[mm::INTENT_TECH_UPG]);
                                let p = study_adjusted_prob(
                                    &step,
                                    meta_adv.active,
                                    raw_p,
                                    mm::RESEARCH_HEAD_BASE_RATES[mm::RES_AIR_AA_TECH],
                                    frame.core_army_prob,
                                    0.55,
                                );
                                push_soft(
                                    &mut frame,
                                    "t_armory_upg",
                                    p,
                                    0.0,
                                    1.0,
                                    false,
                                    macro_plan::SoftMacroAction::Upgrade(step),
                                );
                            }
                        }
                    }
                    if has_armory
                        && let Some(step) = research::Step::build_only(
                            OpeningBuilding::EngineeringBay,
                            &world,
                            &data,
                            2,
                        )
                    {
                        let p = if meta_adv.active {
                            meta_adv.research_probs[mm::RES_ATK_ARM_2_3]
                                .max(meta_adv.endgame_probs[mm::EG_REMAX_INFRA])
                        } else {
                            0.30
                        };
                        push_soft(
                            &mut frame,
                            "t_ebay2",
                            p,
                            1.0,
                            1.5,
                            false,
                            macro_plan::SoftMacroAction::Upgrade(step),
                        );
                    }
                    // Static anchors (Sensor Tower, Missile Turret, Bunker) via learned probability +
                    // strict observed-threat / high-confidence (>= 0.65) & surplus-income budgeting (#425).
                    let turret_cnt = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.kind == 23 && u.health > 0. && !world.dead_units.contains(&u.tag)
                        })
                        .count() as f32;
                    if let Some(tur) = air_site::Plan::observe_anchor(
                        &world,
                        &data,
                        OpeningBuilding::MissileTurret,
                        1,
                        6,
                        false,
                    ) {
                        let urgent = enemy_colossus_or_heavy_air || detect_alert;
                        let meta_p = if meta_adv.active {
                            meta_adv.air_tech_prob.max(meta_adv.cloak_or_burrow_prob)
                        } else {
                            0.0
                        };
                        let p = if urgent {
                            meta_p.max(0.75)
                        } else if meta_p >= 0.65 {
                            meta_p * surplus_anchor_scale
                        } else if meta_adv.active
                            && meta_adv.endgame_probs[mm::EG_STATIC_ANCHOR] >= 0.65
                        {
                            meta_adv.endgame_probs[mm::EG_STATIC_ANCHOR]
                                * surplus_anchor_scale
                                * 0.65
                        } else {
                            0.0
                        };
                        push_soft(
                            &mut frame,
                            "t_turret",
                            p,
                            turret_cnt,
                            0.9,
                            urgent,
                            macro_plan::SoftMacroAction::Anchor(tur),
                        );
                    }
                    let sensor_cnt = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.kind == 25 && u.health > 0. && !world.dead_units.contains(&u.tag)
                        })
                        .count() as f32;
                    if let Some(st) = air_site::Plan::observe_anchor(
                        &world,
                        &data,
                        OpeningBuilding::SensorTower,
                        1,
                        2,
                        true,
                    ) {
                        let meta_s = if meta_adv.active {
                            meta_adv.intel_probs[mm::INTEL_SENSOR_TOWER_OR_RAVEN_VISION].max(
                                meta_adv.endgame_probs[mm::EG_STATIC_ANCHOR]
                                    .max(meta_adv.endgame_probs[mm::EG_STARVE_MAP_SPLIT]),
                            )
                        } else {
                            0.0
                        };
                        let p = if meta_s >= 0.45 {
                            meta_s * surplus_anchor_scale.max(0.45) * 0.72
                        } else {
                            0.0
                        };
                        push_soft(
                            &mut frame,
                            "t_sensor",
                            p,
                            sensor_cnt,
                            0.5,
                            false,
                            macro_plan::SoftMacroAction::Anchor(st),
                        );
                    }
                    let bunker_cnt = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.kind == 24 && u.health > 0. && !world.dead_units.contains(&u.tag)
                        })
                        .count() as f32;
                    if let Some(bk) = air_site::Plan::observe_anchor(
                        &world,
                        &data,
                        OpeningBuilding::Bunker,
                        1,
                        1,
                        true,
                    ) {
                        let p = if threatened {
                            0.45
                        } else if meta_adv.active
                            && meta_adv.endgame_probs[mm::EG_STATIC_ANCHOR] >= 0.65
                        {
                            meta_adv.endgame_probs[mm::EG_STATIC_ANCHOR]
                                * surplus_anchor_scale
                                * 0.55
                        } else {
                            0.0
                        };
                        push_soft(
                            &mut frame,
                            "t_bunker",
                            p,
                            bunker_cnt,
                            0.5,
                            threatened,
                            macro_plan::SoftMacroAction::Anchor(bk),
                        );
                    }
                    let rax_total = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.kind == 21
                                && u.health > 0.
                                && u.progress >= 1.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                        })
                        .count();
                    let rax_labs = world
                        .allies
                        .values()
                        .filter(|u| {
                            !u.hallucination
                                && u.health > 0.
                                && !world.dead_units.contains(&u.tag)
                                && (u.kind == mothman::economy::BARRACKS_TECH_LAB
                                    || (u.kind == 21 && u.orders.iter().any(|o| o.ability == 421)))
                        })
                        .count();
                    let rax_reactors = world
                        .allies
                        .values()
                        .filter(|u| {
                            !u.hallucination
                                && u.health > 0.
                                && !world.dead_units.contains(&u.tag)
                                && (u.kind == mothman::economy::BARRACKS_REACTOR
                                    || (u.kind == 21 && u.orders.iter().any(|o| o.ability == 422)))
                        })
                        .count();
                    let meta_marauder_p = if meta_adv.active {
                        macro_meta.calibrated_comp_prob(
                            mm::COMP_MARAUDER,
                            meta_adv.comp_probs[mm::COMP_MARAUDER],
                        )
                    } else {
                        0.32
                    };
                    let meta_prod_p = if meta_adv.active {
                        meta_adv.endgame_probs[mm::EG_REMAX_INFRA]
                            .max(meta_adv.intent_probs[mm::INTENT_ARMY_DEF])
                            .max(meta_adv.intent_probs[mm::INTENT_TIMING_PUSH])
                    } else {
                        0.50
                    };
                    let meta_lab_p = meta_marauder_p.max(meta_prod_p * 0.75);
                    let learned_rax_r_share = meta_adv.terran_rax_reactor_share();
                    if let Some((p, scale)) = terran_rax_lab_plan(
                        rax_total,
                        rax_labs,
                        resolved_opponent,
                        eff_enemy_armored,
                        meta_lab_p,
                        learned_rax_r_share,
                    ) && let Some(lab) =
                        mothman::economy::CombatProduction::observe_barracks_lab(&world, &data)
                    {
                        push_soft(
                            &mut frame,
                            "t_rax_lab2",
                            p,
                            rax_labs as f32,
                            scale,
                            false,
                            macro_plan::SoftMacroAction::Unit(lab),
                        );
                    }
                    if let Some((p, scale)) = terran_rax_reactor_plan(
                        rax_total,
                        rax_labs,
                        rax_reactors,
                        meta_marauder_p,
                        meta_prod_p,
                        frame.core_army_prob,
                        learned_rax_r_share,
                    ) && let Some(reactor) =
                        mothman::economy::CombatProduction::observe_barracks_reactor(&world, &data)
                    {
                        push_soft(
                            &mut frame,
                            "t_rax_reactor",
                            p,
                            0.0,
                            scale,
                            false,
                            macro_plan::SoftMacroAction::Unit(reactor),
                        );
                    }
                    if let Some(learned_fsp_r_share) = meta_adv.terran_fac_sp_reactor_share() {
                        let mut fsp_total = 0usize;
                        let mut fsp_labs = 0usize;
                        let mut fsp_reactors = 0usize;
                        for u in world.allies.values() {
                            if u.hallucination
                                || u.health <= 0.
                                || world.dead_units.contains(&u.tag)
                            {
                                continue;
                            }
                            if matches!(u.kind, 27 | 28) && u.progress >= 1. {
                                fsp_total += 1;
                                if u.orders.iter().any(|o| matches!(o.ability, 454 | 487)) {
                                    fsp_labs += 1;
                                } else if u.orders.iter().any(|o| matches!(o.ability, 455 | 488)) {
                                    fsp_reactors += 1;
                                }
                            } else if matches!(
                                u.kind,
                                mothman::economy::FACTORY_TECH_LAB
                                    | mothman::economy::STARPORT_TECH_LAB
                            ) {
                                fsp_labs += 1;
                            } else if matches!(
                                u.kind,
                                mothman::economy::FACTORY_REACTOR
                                    | mothman::economy::STARPORT_REACTOR
                            ) {
                                fsp_reactors += 1;
                            }
                        }
                        if let Some((p, scale)) = terran_fac_sp_reactor_plan(
                            fsp_total,
                            fsp_labs,
                            fsp_reactors,
                            learned_fsp_r_share,
                            meta_prod_p,
                            frame.core_army_prob,
                        ) {
                            if let Some(sp_r) =
                                mothman::economy::CombatProduction::observe_starport_reactor(
                                    &world, &data,
                                )
                            {
                                push_soft(
                                    &mut frame,
                                    "t_sp_reactor",
                                    p,
                                    0.0,
                                    scale,
                                    false,
                                    macro_plan::SoftMacroAction::Unit(sp_r),
                                );
                            } else if let Some(fac_r) =
                                mothman::economy::CombatProduction::observe_factory_reactor(
                                    &world, &data,
                                )
                            {
                                push_soft(
                                    &mut frame,
                                    "t_fac_reactor",
                                    p,
                                    0.0,
                                    scale,
                                    false,
                                    macro_plan::SoftMacroAction::Unit(fac_r),
                                );
                            }
                        }
                    }
                }
            } else if race == WorkerRace::Protoss {
                let active_cloak_or_lurker =
                    !world.hidden_enemies.is_empty() || enemy_lurker_spines;
                let obs_cap = if active_cloak_or_lurker { 2 } else { 1 };
                if detect_alert
                    && let Some(obs) =
                        mothman::economy::CombatProduction::observe_observer(&world, &data)
                    && obs.total_units() < obs_cap
                    && !obs.observed_pending()
                {
                    frame.detector = Some(obs);
                }
                if past_opening {
                    // Unified Soft-Utility Protoss Allocator (>= 5:00, ZERO hardcoded supply walls/ladders!).
                    let protoss_air_threat = world.enemies.values().any(|e| {
                        !e.hallucination
                            && !world.dead_units.contains(&e.tag)
                            && matches!(
                                e.kind,
                                55 | 57 | 79 | 80 | 108 | 114 | 495 | 496 | 689 | 734
                            )
                    });
                    let has_twilight = world.allies.values().any(|u| {
                        u.kind == 65
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    });
                    let has_stargate = world.allies.values().any(|u| {
                        u.kind == 67
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    });
                    let has_dark_shrine = world.allies.values().any(|u| {
                        u.kind == 69
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    });
                    let has_robo = world.allies.values().any(|u| {
                        u.kind == 71
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    });
                    let has_robo_bay = world.allies.values().any(|u| {
                        u.kind == 70
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    });
                    let has_templar_arch = world.allies.values().any(|u| {
                        u.kind == 68
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    });
                    let base_count = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.kind == 59
                                && u.health > 0.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                        })
                        .count();
                    let gate_count = world
                        .allies
                        .values()
                        .filter(|u| {
                            matches!(u.kind, 62 | 133)
                                && u.health > 0.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                        })
                        .count();
                    let enemy_air_combat = world
                        .enemies
                        .values()
                        .filter(|e| {
                            e.flying
                                && e.health > 0.
                                && !e.hallucination
                                && !world.dead_units.contains(&e.tag)
                                && !matches!(e.kind, 54 | 82 | 106 | 129 | 136)
                                && data.units.get(&e.kind).is_none_or(|k| !k.structure)
                        })
                        .count();
                    let enemy_ground_combat = world
                        .enemies
                        .values()
                        .filter(|e| {
                            !e.flying
                                && e.health > 0.
                                && !e.hallucination
                                && !world.dead_units.contains(&e.tag)
                                && !matches!(e.kind, 45 | 84 | 104)
                                && data.units.get(&e.kind).is_none_or(|k| !k.structure)
                        })
                        .count();
                    let enemy_pure_air = enemy_air_combat >= 4 && enemy_ground_combat == 0;
                    let ground_invest: u32 = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.health > 0.
                                && u.progress >= 1.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                        })
                        .map(|u| match u.kind {
                            73 | 311 => 100,
                            74 => 125,
                            75 | 76 => 150,
                            77 => 50,
                            83 => 275,
                            4 => 300,
                            141 => 300,
                            _ => 0,
                        })
                        .sum();

                    if let Some(wg) = warp_gate_research.as_mut()
                        && wg.observe(&world, &mut stats) == research::Status::Available
                        && let Some(step) =
                            research::Step::observe_investment(wg.goal, &world, &data, 200)
                    {
                        let p = if meta_adv.active {
                            meta_adv.research_probs[mm::RES_CORE_UNIT].max(0.75)
                        } else {
                            0.80
                        };
                        push_soft(
                            &mut frame,
                            "p_warpgate",
                            p,
                            0.0,
                            1.0,
                            true,
                            macro_plan::SoftMacroAction::Upgrade(step),
                        );
                    }
                    if let Some(step) = pick_upgrade_chain_step(
                        &mut weapons_chain,
                        &mut armor_chain,
                        &world,
                        &data,
                        &mut stats,
                        has_twilight,
                        has_twilight,
                        ground_invest.max(300),
                        UpgradeChainOrder::WeaponsFirst,
                    ) {
                        let raw_p = meta_adv.research_probs[mm::RES_ATK_ARM_1]
                            .max(meta_adv.research_probs[mm::RES_ATK_ARM_2_3])
                            .max(meta_adv.intent_probs[mm::INTENT_TECH_UPG]);
                        let p = study_adjusted_prob(
                            &step,
                            meta_adv.active,
                            raw_p,
                            mm::RESEARCH_HEAD_BASE_RATES[mm::RES_ATK_ARM_1],
                            frame.core_army_prob,
                            0.60,
                        );
                        push_soft(
                            &mut frame,
                            "p_ground_upg",
                            p,
                            0.0,
                            1.0,
                            false,
                            macro_plan::SoftMacroAction::Upgrade(step),
                        );
                    }
                    let has_fleet_beacon = world.allies.values().any(|u| {
                        u.kind == 64
                            && u.health > 0.
                            && u.progress >= 1.
                            && u.powered
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    });
                    if world.upgrades.contains(&research::WARP_GATE_RESEARCH) {
                        let (air_cnt, air_invest) = protoss_air_weapon_investment(&world, &data);
                        if air_cnt >= 3
                            && air_invest >= 600
                            && let Some(step) = pick_ready_upgrade_chain_step(
                                &mut air_weapons_chain,
                                &mut air_armor_chain,
                                &world,
                                &mut stats,
                                has_fleet_beacon,
                                has_fleet_beacon,
                                air_invest,
                                UpgradeChainOrder::WeaponsFirst,
                            )
                        {
                            let raw_p = protoss_air_upgrade_raw_prob(
                                meta_adv.research_probs[mm::RES_AIR_AA_TECH],
                                meta_adv.comp_probs[mm::COMP_PHOENIX],
                                meta_adv.comp_probs[mm::COMP_TEMPEST_CARRIER],
                            );
                            let p = study_adjusted_prob(
                                &step,
                                meta_adv.active,
                                raw_p,
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_AIR_AA_TECH],
                                frame.core_army_prob,
                                0.55,
                            );
                            push_soft(
                                &mut frame,
                                "p_air_upg",
                                p,
                                0.0,
                                1.0,
                                false,
                                macro_plan::SoftMacroAction::Upgrade(step),
                            );
                        }
                    }
                    if has_twilight
                        && let Some(step) =
                            research::Step::build_only(OpeningBuilding::Forge, &world, &data, 2)
                    {
                        let p = if meta_adv.active {
                            meta_adv.research_probs[mm::RES_ATK_ARM_2_3]
                                .max(meta_adv.endgame_probs[mm::EG_REMAX_INFRA] * 0.85)
                        } else {
                            0.28
                        };
                        push_soft(
                            &mut frame,
                            "p_forge2",
                            p,
                            1.0,
                            1.5,
                            false,
                            macro_plan::SoftMacroAction::Upgrade(step),
                        );
                    }
                    let mut colossus_plan_active = false;
                    if has_robo
                        && let Some(col) = support_tech::Plan::observe_colossus(&world, &data)
                    {
                        let existing = col.unit.total_units() as f32;
                        let col_p = macro_meta.calibrated_comp_prob(
                            mm::COMP_COLOSSUS,
                            meta_adv.comp_probs[mm::COMP_COLOSSUS],
                        );
                        let (p, col_scale) = protoss_colossus_comp_params(
                            has_robo_bay,
                            existing,
                            enemy_pure_air,
                            frame.core_army_prob,
                            meta_adv.active,
                            col_p,
                            meta_adv.research_probs[mm::RES_SPLASH_TECH],
                            meta_adv.intent_probs[mm::INTENT_TECH_UPG],
                        );
                        colossus_plan_active = p > 0.0;
                        push_soft(
                            &mut frame,
                            "p_colossus",
                            p,
                            existing,
                            col_scale,
                            true,
                            macro_plan::SoftMacroAction::Support(col),
                        );
                    }
                    if has_robo
                        && world.upgrades.contains(&research::WARP_GATE_RESEARCH)
                        && let Some(wp) = support_tech::Plan::observe_warp_prism(&world, &data)
                        && wp.unit.total_units() < 2
                    {
                        let existing = wp.unit.total_units() as f32;
                        let p = if meta_adv.active {
                            meta_adv.comp_probs[mm::COMP_WARP_PRISM]
                                .max(meta_adv.intent_probs[mm::INTENT_TIMING_PUSH] * 0.80)
                        } else {
                            0.58
                        };
                        push_soft(
                            &mut frame,
                            "p_warp_prism",
                            p,
                            existing,
                            0.5,
                            false,
                            macro_plan::SoftMacroAction::Support(wp),
                        );
                    }
                    let has_storm = world.upgrades.contains(&research::PSI_STORM);
                    let storm_in_progress = special_upgrades
                        .iter()
                        .find(|p| p.goal.upgrade.id == research::PSI_STORM)
                        .is_some_and(|p| {
                            let ab = p.goal.upgrade.ability;
                            world.allies.values().any(|u| {
                                u.kind == 68
                                    && u.health > 0.
                                    && !world.dead_units.contains(&u.tag)
                                    && u.orders.iter().any(|o| o.ability == ab)
                            })
                        });
                    if has_twilight
                        && let Some(ht) = support_tech::Plan::observe_high_templar(&world, &data)
                        && protoss_high_templar_allowed(
                            ht.unit.total_units(),
                            has_storm,
                            storm_in_progress,
                        )
                    {
                        let existing = ht.unit.total_units() as f32;
                        // Remove hardcoded pvz_archon_floor / *1.25 override so MacroMeta's
                        // calibrated COMP_HT_STORM_ARCHON probability steers HT/Archon tech (#787).
                        let p = if meta_adv.active {
                            let ht_cal = macro_meta.calibrated_comp_prob(
                                mm::COMP_HT_STORM_ARCHON,
                                meta_adv.comp_probs[mm::COMP_HT_STORM_ARCHON],
                            );
                            meta_adv.comp_probs[mm::COMP_HT_STORM_ARCHON]
                                .max(ht_cal)
                                .min(0.95)
                        } else {
                            0.55
                        };
                        push_soft(
                            &mut frame,
                            "p_high_templar",
                            p,
                            existing,
                            2.2,
                            true,
                            macro_plan::SoftMacroAction::Support(ht),
                        );
                    }
                    let p_army_supply: f32 = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.health > 0.
                                && u.progress >= 1.
                                && !u.hallucination
                                && !mothman::perception::worker(u)
                                && !world.dead_units.contains(&u.tag)
                        })
                        .filter_map(|u| data.units.get(&u.kind))
                        .filter(|k| !k.structure)
                        .map(|k| k.food_required)
                        .sum();
                    let sentry_cap: u32 = if p_army_supply < 16.0 {
                        0
                    } else if p_army_supply < 40.0 {
                        1
                    } else if p_army_supply < 60.0 {
                        2
                    } else {
                        3
                    };
                    if sentry_cap > 0
                        && let Some(sen) = support_tech::Plan::observe_sentry(&world, &data)
                        && sen.unit.total_units() < sentry_cap
                        && !sen.unit.observed_pending()
                    {
                        let existing = sen.unit.total_units() as f32;
                        let cap_p = if existing < 0.5 { 0.54 } else { 0.42 };
                        let p = if meta_adv.active {
                            meta_adv.intel_probs[mm::INTEL_HALLUCINATE_SCOUT]
                                .max(meta_adv.intent_probs[mm::INTENT_ARMY_DEF] * 0.60)
                                .max(if existing < 0.5 { 0.44 } else { 0.34 })
                                .min(cap_p)
                        } else {
                            0.44_f32.min(cap_p)
                        };
                        push_soft(
                            &mut frame,
                            "p_sentry",
                            p,
                            existing,
                            0.50,
                            true,
                            macro_plan::SoftMacroAction::Support(sen),
                        );
                    }
                    if meta_adv.active
                        && meta_adv.comp_probs[mm::COMP_ADEPT] >= 0.35
                        && let Some(ad) =
                            mothman::economy::CombatProduction::observe_adept(&world, &data)
                        && ad.prerequisites_ready()
                    {
                        let existing = ad.total_units() as f32;
                        let ad_scale = (p_army_supply / 12.0).clamp(2.0, 6.0);
                        push_soft(
                            &mut frame,
                            "p_adept",
                            meta_adv.comp_probs[mm::COMP_ADEPT],
                            existing,
                            ad_scale,
                            true,
                            macro_plan::SoftMacroAction::Unit(ad),
                        );
                    }
                    if has_robo
                        && let Some(dis) = support_tech::Plan::observe_disruptor(&world, &data)
                    {
                        let existing = dis.unit.total_units() as f32;
                        let p = if meta_adv.active {
                            macro_meta.calibrated_comp_prob(
                                mm::COMP_DISRUPTOR,
                                meta_adv.comp_probs[mm::COMP_DISRUPTOR],
                            )
                        } else {
                            0.0
                        };
                        push_soft(
                            &mut frame,
                            "p_disruptor",
                            p,
                            existing,
                            1.5,
                            true,
                            macro_plan::SoftMacroAction::Support(dis),
                        );
                    }
                    if has_robo
                        && let Some(obs) =
                            mothman::economy::CombatProduction::observe_observer(&world, &data)
                        && obs.total_units() < 2
                    {
                        let obs_p = meta_adv.intel_probs[mm::INTEL_OBSERVER_OR_OVERSEER_RECON];
                        let cur_obs = obs.total_units();
                        let want_obs =
                            (cur_obs == 0 && obs_p >= 0.18) || (cur_obs == 1 && obs_p >= 0.32);
                        if want_obs {
                            let scaled_p = if cur_obs == 0 {
                                (obs_p * 2.5).clamp(0.65, 0.92)
                            } else {
                                (obs_p * 1.8).clamp(0.48, 0.85)
                            };
                            push_soft(
                                &mut frame,
                                "p_recon_observer",
                                scaled_p,
                                cur_obs as f32,
                                1.2,
                                true,
                                macro_plan::SoftMacroAction::Unit(obs),
                            );
                        }
                    }
                    if has_stargate || meta_adv.comp_probs[mm::COMP_ORACLE] >= 0.45 {
                        let stargate_count = world
                            .allies
                            .values()
                            .filter(|u| {
                                u.kind == 67
                                    && u.health > 0.
                                    && u.progress >= 1.
                                    && !u.hallucination
                                    && !world.dead_units.contains(&u.tag)
                            })
                            .count();
                        let live_observers = world
                            .allies
                            .values()
                            .filter(|u| {
                                matches!(u.kind, 82 | 1911)
                                    && u.health > 0.
                                    && !u.hallucination
                                    && !world.dead_units.contains(&u.tag)
                            })
                            .count()
                            + world
                                .allies
                                .values()
                                .filter(|u| {
                                    u.kind == 71
                                        && u.health > 0.
                                        && !u.hallucination
                                        && !world.dead_units.contains(&u.tag)
                                })
                                .flat_map(|u| &u.orders)
                                .filter(|o| o.ability == 977)
                                .count();
                        let oracles_ordered = stats.army_by_kind.get(&495).copied().unwrap_or(0);
                        let p = protoss_oracle_comp_prob(
                            world.tick,
                            has_stargate,
                            stargate_count,
                            has_robo,
                            live_observers,
                            oracles_ordered,
                            meta_adv.active,
                            meta_adv.comp_probs[mm::COMP_ORACLE],
                            meta_adv.intel_probs[mm::INTEL_ADEPT_SHADE_OR_ORACLE_RECON],
                            meta_adv.cloak_or_burrow_prob,
                        );
                        if p >= 0.12
                            && let Some(ora) = support_tech::Plan::observe_oracle(&world, &data)
                        {
                            let existing = ora.unit.total_units() as f32;
                            push_soft(
                                &mut frame,
                                "p_oracle",
                                p,
                                existing,
                                0.9,
                                true,
                                macro_plan::SoftMacroAction::Support(ora),
                            );
                        }
                    }
                    if (has_stargate || meta_adv.comp_probs[mm::COMP_PHOENIX] >= 0.45)
                        && meta_adv.comp_probs[mm::COMP_PHOENIX] >= 0.30
                        && let Some(phx) = support_tech::Plan::observe_phoenix(&world, &data)
                    {
                        let existing = phx.unit.total_units() as f32;
                        push_soft(
                            &mut frame,
                            "p_phoenix",
                            meta_adv.comp_probs[mm::COMP_PHOENIX],
                            existing,
                            2.5,
                            true,
                            macro_plan::SoftMacroAction::Support(phx),
                        );
                    }
                    if (has_stargate || meta_adv.comp_probs[mm::COMP_TEMPEST_CARRIER] >= 0.48)
                        && meta_adv.comp_probs[mm::COMP_TEMPEST_CARRIER] >= 0.30
                    {
                        let enemy_massive_air = world.enemies.values().any(|e| {
                            !e.hallucination
                                && !world.dead_units.contains(&e.tag)
                                && matches!(e.kind, 4 | 57 | 79 | 114 | 496 | 734)
                        });
                        if enemy_massive_air {
                            if let Some(tmp) = support_tech::Plan::observe_tempest(&world, &data) {
                                let existing = tmp.unit.total_units() as f32;
                                push_soft(
                                    &mut frame,
                                    "p_tempest",
                                    meta_adv.comp_probs[mm::COMP_TEMPEST_CARRIER],
                                    existing,
                                    2.0,
                                    true,
                                    macro_plan::SoftMacroAction::Support(tmp),
                                );
                            }
                        } else if let Some(car) = support_tech::Plan::observe_carrier(&world, &data)
                        {
                            let existing = car.unit.total_units() as f32;
                            push_soft(
                                &mut frame,
                                "p_carrier",
                                meta_adv.comp_probs[mm::COMP_TEMPEST_CARRIER],
                                existing,
                                2.0,
                                false,
                                macro_plan::SoftMacroAction::Support(car),
                            );
                        }
                    }
                    if has_twilight
                        && let Some(dt) = support_tech::Plan::observe_dark_templar(&world, &data)
                    {
                        let existing = dt.unit.total_units() as f32;
                        let p = if has_dark_shrine {
                            0.58
                        } else if meta_adv.active {
                            meta_adv.endgame_probs[mm::EG_TECH_SWITCH]
                                .max(meta_adv.endgame_probs[mm::EG_STARVE_MAP_SPLIT])
                        } else {
                            0.18
                        };
                        push_soft(
                            &mut frame,
                            "p_dark_templar",
                            p,
                            existing,
                            0.85,
                            false,
                            macro_plan::SoftMacroAction::Support(dt),
                        );
                    }
                    if !has_twilight
                        && let Some(step) = research::Step::build_only(
                            OpeningBuilding::TwilightCouncil,
                            &world,
                            &data,
                            1,
                        )
                    {
                        let tw_sig = if meta_adv.active {
                            meta_adv.research_probs[mm::RES_CORE_UNIT]
                                .max(meta_adv.comp_probs[mm::COMP_HT_STORM_ARCHON])
                                .max(meta_adv.intent_probs[mm::INTENT_TECH_UPG])
                        } else {
                            0.60
                        };
                        if tw_sig >= 0.42 {
                            push_soft(
                                &mut frame,
                                "p_twilight",
                                if meta_adv.active {
                                    tw_sig
                                } else {
                                    tw_sig.max(0.74)
                                },
                                0.0,
                                1.0,
                                true,
                                macro_plan::SoftMacroAction::Upgrade(step),
                            );
                        }
                    }
                    if has_twilight {
                        let is_blink_book = books.as_ref().is_some_and(|trace| {
                            matches!(
                                trace.initial_id(),
                                "PvT-19-NEXUS-BLINK-COLOSSUS" | "PvP-2GATE-EXPAND-BLINK-IMMORTAL"
                            )
                        });
                        let min_blink_stalkers = if is_blink_book { 2 } else { 3 };
                        if stalker_or_pending(&world, &data) >= min_blink_stalkers
                            && let Some(project) = blink.as_mut()
                            && project.observe(&world, &mut stats) == research::Status::Available
                            && let Some(step) = research::Step::observe_investment(
                                project.goal,
                                &world,
                                &data,
                                ground_invest.max(300),
                            )
                        {
                            let blink_floor = if gate_count < 4 { 0.66 } else { 0.76 };
                            let raw_p = meta_adv.research_probs[mm::RES_CORE_UNIT]
                                .max(meta_adv.comp_probs[mm::COMP_STALKER] * 0.90);
                            let p = study_adjusted_prob(
                                &step,
                                meta_adv.active,
                                raw_p,
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_CORE_UNIT],
                                frame.core_army_prob,
                                blink_floor,
                            );
                            push_soft(
                                &mut frame,
                                "p_blink",
                                p,
                                0.0,
                                1.0,
                                true,
                                macro_plan::SoftMacroAction::Upgrade(step),
                            );
                        }
                        if let Some(project) = mobility.as_mut()
                            && project.observe(&world, &mut stats) == research::Status::Available
                            && let Some(step) = research::Step::observe_investment(
                                project.goal,
                                &world,
                                &data,
                                ground_invest.max(300),
                            )
                        {
                            let p = study_adjusted_prob(
                                &step,
                                meta_adv.active,
                                meta_adv.research_probs[mm::RES_CORE_UNIT],
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_CORE_UNIT],
                                frame.core_army_prob,
                                0.68,
                            );
                            push_soft(
                                &mut frame,
                                "p_charge",
                                p,
                                0.0,
                                1.0,
                                true,
                                macro_plan::SoftMacroAction::Upgrade(step),
                            );
                        }
                    }
                    let warp_prism_total =
                        count_units_or_training(&world, &data, &[81, 136], &[71], &[81], None);
                    let dt_total = count_units_or_training(
                        &world,
                        &data,
                        &[76],
                        &[62, 133],
                        &[76],
                        Some(
                            mothman::books::symbols::warp_in_command("dark-templar")
                                .unwrap_or(1417),
                        ),
                    );
                    let phoenix_total =
                        count_units_or_training(&world, &data, &[78], &[67], &[78], None);
                    let tempest_total =
                        count_units_or_training(&world, &data, &[496], &[67], &[496], None);
                    let has_colossus_or_pending = colossus_or_pending(&world, &data);
                    let has_etl_complete =
                        world.upgrades.contains(&research::EXTENDED_THERMAL_LANCE);
                    let completed_nexuses = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.kind == 59
                                && u.health > 0.
                                && u.progress >= 1.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                        })
                        .count() as u32;
                    let archon_or_immortal_total =
                        count_units_or_training(&world, &data, &[83, 141], &[71], &[83], None);
                    for project in &mut special_upgrades {
                        if project.observe(&world, &mut stats) != research::Status::Available {
                            continue;
                        }
                        let id = project.goal.upgrade.id;
                        let ready_only = matches!(
                            id,
                            research::GRAVITIC_DRIVE
                                | research::DARK_TEMPLAR_BLINK
                                | research::PHOENIX_RANGE
                                | research::TEMPEST_GROUND_ATTACK
                        );
                        let (
                            eligible,
                            label,
                            raw_p,
                            base_rate,
                            fallback,
                            allow_threat,
                            lift_study,
                            allow_gas_escrow,
                        ) = match id {
                            research::EXTENDED_THERMAL_LANCE => (
                                has_robo_bay && has_colossus_or_pending,
                                "p_lance",
                                meta_adv.research_probs[mm::RES_SPLASH_TECH]
                                    .max(meta_adv.comp_probs[mm::COMP_COLOSSUS] * 0.35),
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_SPLASH_TECH],
                                0.60,
                                false,
                                true,
                                true,
                            ),
                            research::PSI_STORM => (
                                has_templar_arch,
                                "p_storm",
                                meta_adv.research_probs[mm::RES_SPLASH_TECH]
                                    .max(meta_adv.comp_probs[mm::COMP_HT_STORM_ARCHON] * 0.35),
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_SPLASH_TECH],
                                0.85,
                                true,
                                true,
                                true,
                            ),
                            research::GRAVITIC_DRIVE => (
                                protoss_gravitic_drive_eligible(
                                    has_robo_bay,
                                    warp_prism_total,
                                    has_etl_complete,
                                    has_colossus_or_pending,
                                    colossus_plan_active,
                                    completed_nexuses,
                                    archon_or_immortal_total,
                                ),
                                "p_gravitic_drive",
                                meta_adv.research_probs[mm::RES_CORE_UNIT]
                                    .max(meta_adv.comp_probs[mm::COMP_WARP_PRISM] * 0.50),
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_CORE_UNIT],
                                0.55,
                                false,
                                has_etl_complete,
                                has_etl_complete,
                            ),
                            research::DARK_TEMPLAR_BLINK => (
                                protoss_ready_facility_upgrade_eligible(
                                    id,
                                    has_robo_bay,
                                    has_dark_shrine,
                                    has_fleet_beacon,
                                    warp_prism_total,
                                    dt_total,
                                    phoenix_total,
                                    tempest_total,
                                ),
                                "p_dt_blink",
                                meta_adv.research_probs[mm::RES_DETECT_TECH]
                                    .max(meta_adv.endgame_probs[mm::EG_STARVE_MAP_SPLIT] * 0.60),
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_DETECT_TECH],
                                0.50,
                                false,
                                true,
                                true,
                            ),
                            research::PHOENIX_RANGE => (
                                protoss_ready_facility_upgrade_eligible(
                                    id,
                                    has_robo_bay,
                                    has_dark_shrine,
                                    has_fleet_beacon,
                                    warp_prism_total,
                                    dt_total,
                                    phoenix_total,
                                    tempest_total,
                                ),
                                "p_phoenix_range",
                                meta_adv.research_probs[mm::RES_AIR_AA_TECH]
                                    .max(meta_adv.comp_probs[mm::COMP_PHOENIX] * 0.50),
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_AIR_AA_TECH],
                                0.55,
                                false,
                                true,
                                true,
                            ),
                            research::TEMPEST_GROUND_ATTACK => (
                                protoss_ready_facility_upgrade_eligible(
                                    id,
                                    has_robo_bay,
                                    has_dark_shrine,
                                    has_fleet_beacon,
                                    warp_prism_total,
                                    dt_total,
                                    phoenix_total,
                                    tempest_total,
                                ),
                                "p_tempest_ground",
                                meta_adv.research_probs[mm::RES_AIR_AA_TECH]
                                    .max(meta_adv.comp_probs[mm::COMP_TEMPEST_CARRIER] * 0.50),
                                mm::RESEARCH_HEAD_BASE_RATES[mm::RES_AIR_AA_TECH],
                                0.55,
                                false,
                                true,
                                true,
                            ),
                            _ => (false, "", 0.0, 0.10, 0.0, false, false, false),
                        };
                        let step = if !eligible {
                            None
                        } else if ready_only {
                            research::Step::observe_ready_facility(project.goal, &world, 300)
                        } else {
                            research::Step::observe_investment(
                                project.goal,
                                &world,
                                &data,
                                ground_invest.max(300),
                            )
                        };
                        if let Some(step) = step {
                            let p = if lift_study {
                                study_adjusted_prob(
                                    &step,
                                    meta_adv.active,
                                    raw_p,
                                    base_rate,
                                    frame.core_army_prob,
                                    fallback,
                                )
                            } else if meta_adv.active {
                                raw_p
                            } else {
                                fallback
                            };
                            let before_len = frame.soft_candidates.len();
                            push_soft(
                                &mut frame,
                                label,
                                p,
                                0.0,
                                1.0,
                                allow_threat,
                                macro_plan::SoftMacroAction::Upgrade(step),
                            );
                            if !allow_gas_escrow && frame.soft_candidates.len() > before_len {
                                frame.soft_candidates.last_mut().unwrap().allow_gas_escrow = false;
                            }
                        }
                    }
                    let bat_cnt = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.kind == 1910 && u.health > 0. && !world.dead_units.contains(&u.tag)
                        })
                        .count() as f32;
                    if let Some((bat_per_base, bat_cap, bat_scale)) = protoss_shield_battery_plan(
                        world.tick,
                        threatened,
                        base_count,
                        gate_count,
                        bat_cnt,
                        &battery_order_ticks,
                    ) && let Some(bat) = air_site::Plan::observe_anchor(
                        &world,
                        &data,
                        OpeningBuilding::ShieldBattery,
                        bat_per_base,
                        bat_cap,
                        !threatened,
                    ) {
                        let p = protoss_shield_battery_prob(
                            threatened,
                            meta_adv.active,
                            meta_adv.endgame_probs[mm::EG_STATIC_ANCHOR],
                            meta_adv.intent_probs[mm::INTENT_ARMY_DEF],
                        );
                        push_soft(
                            &mut frame,
                            "p_battery",
                            p,
                            bat_cnt,
                            bat_scale,
                            true,
                            macro_plan::SoftMacroAction::Anchor(bat),
                        );
                    }
                    let can_cnt = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.kind == 66 && u.health > 0. && !world.dead_units.contains(&u.tag)
                        })
                        .count() as f32;
                    if let Some(can) = air_site::Plan::observe_anchor(
                        &world,
                        &data,
                        OpeningBuilding::PhotonCannon,
                        1,
                        6,
                        !(protoss_air_threat || detect_alert),
                    ) {
                        let urgent = protoss_air_threat || detect_alert;
                        let meta_p = if meta_adv.active {
                            meta_adv.air_tech_prob.max(meta_adv.cloak_or_burrow_prob)
                        } else {
                            0.0
                        };
                        let p = if urgent {
                            meta_p.max(0.72)
                        } else if meta_p >= 0.65 {
                            meta_p * surplus_anchor_scale
                        } else if meta_adv.active
                            && meta_adv.endgame_probs[mm::EG_STATIC_ANCHOR] >= 0.65
                        {
                            meta_adv.endgame_probs[mm::EG_STATIC_ANCHOR]
                                * surplus_anchor_scale
                                * 0.60
                        } else {
                            0.0
                        };
                        push_soft(
                            &mut frame,
                            "p_cannon",
                            p,
                            can_cnt,
                            0.9,
                            urgent,
                            macro_plan::SoftMacroAction::Anchor(can),
                        );
                    }
                }
            }
            frame.support = Some(tech);
        } else if rush_commit.is_none()
            && race == WorkerRace::Zerg
            && use_gas
            && expand
            && frame.opening.is_none()
            && (!rush_goal || world.tick >= rush::TRANSITION_TICK)
        {
            use mothman::local::macro_meta::{self as mm, soft_spend_utility};
            frame.threatened = threatened;
            let zerg_halls = world
                .allies
                .values()
                .filter(|u| {
                    matches!(u.kind, 86 | 100 | 101)
                        && u.health > 0.
                        && u.progress >= 1.
                        && !u.hallucination
                        && !world.dead_units.contains(&u.tag)
                })
                .count();
            if zerg_halls >= 2
                && (past_opening
                    || (!world.enemies.is_empty()
                        && resolved_opponent == Some(mothman::transport::game::Sc2Race::Protoss)))
            {
                let q_target = if let Some(learned_q) = frame.learned_queen_target {
                    learned_q
                } else if resolved_opponent == Some(mothman::transport::game::Sc2Race::Protoss)
                    || meta_adv.need_aa
                {
                    (zerg_halls as u32 + 3).clamp(5, 6)
                } else {
                    (zerg_halls as u32 + 2).clamp(4, 6)
                };
                frame.extra_queens = frame.extra_queens.max(q_target);
            }
            let has_lair = world.allies.values().any(|u| {
                matches!(u.kind, 100 | 101)
                    && u.health > 0.
                    && u.progress >= 1.
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
            });
            let has_hive = world.allies.values().any(|u| {
                u.kind == 101
                    && u.health > 0.
                    && u.progress >= 1.
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
            });
            if detect_alert {
                if has_lair
                    && let Some(ovs) =
                        mothman::economy::CombatProduction::observe_overseer_morph(&world, &data)
                {
                    if ovs.total_units() < 2 {
                        frame.detector = Some(ovs);
                    }
                } else if !has_lair && frame.roach_tech.is_none() {
                    frame.roach_tech =
                        macro_plan::roach_tech::Plan::lair(&frame, &world, &data, stats.lair_order);
                }
            }
            // Midgame Zerg Lair escrow promotion (#605 Target #2):
            // Promote Lair into `soft_candidates` once past opening (or >= 4:30 once the
            // opening book completes, or immediately on cloak/air threat) so `soft_candidates`'s
            // anti-snipe gas escrow protects 100g from 25g Roaches without idling mineral Larva,
            // eliminating 7:38-15:12 Lair starvation while keeping < 4:30/book openings untouched.
            let lair_window_open = past_opening
                || detect_alert
                || (world.tick >= 6048 && frame.book_order.is_none() && rush_commit.is_none());
            if !has_lair
                && lair_window_open
                && !danger.workers
                && !danger.cannons
                && !frame.shelter
                && let Some(lair_plan) =
                    macro_plan::roach_tech::Plan::lair(&frame, &world, &data, stats.lair_order)
            {
                let lair_p = if detect_alert {
                    0.95
                } else if meta_adv.active {
                    meta_adv.research_probs[mm::RES_DETECT_TECH]
                        .max(meta_adv.intent_probs[mm::INTENT_TECH_UPG])
                        .max(0.86)
                } else {
                    0.86
                };
                let cost = lair_plan.price();
                let u = soft_spend_utility(
                    lair_p,
                    0.0,
                    1.0,
                    world.minerals,
                    world.vespene,
                    cost.minerals,
                    cost.gas,
                )
                .max(0.82);
                frame.soft_candidates.push(macro_plan::SoftMacroCandidate {
                    label: "z_lair",
                    utility: u,
                    allow_when_threatened: true,
                    allow_gas_escrow: true,
                    action: macro_plan::SoftMacroAction::Morph(lair_plan),
                });
            }
            let has_hydra_den = world.allies.values().any(|u| {
                u.kind == 91
                    && u.health > 0.
                    && u.progress >= 1.
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
            });
            if !past_opening {
                // Pre-5:00 opening-compatible Zerg Lair->Hydra/Ravager progression.
                let mut hydra_total = 0u32;
                if has_lair
                    && frame.support.is_none()
                    && let Some(hydra) = support_tech::Plan::observe_hydralisk(&world, &data)
                {
                    hydra_total = hydra.unit.total_units();
                    let roach_rav_total = world
                        .allies
                        .values()
                        .filter(|u| {
                            matches!(u.kind, 110 | 688 | 687)
                                && u.health > 0.
                                && !u.hallucination
                                && !world.dead_units.contains(&u.tag)
                        })
                        .count() as u32;
                    if !hydra.building.goal_already_complete()
                        || hydra_total < roach_rav_total.max(4)
                    {
                        frame.hydra = Some(hydra);
                    }
                }
                let glial_ready =
                    world.upgrades.contains(&research::GLIAL) || stats.glial_order.is_some();
                if has_lair
                    && has_hydra_den
                    && glial_ready
                    && (hydra_total >= 4 || world.vespene >= 200)
                    && let Some(rav) =
                        mothman::economy::CombatProduction::observe_ravager_morph(&world, &data)
                {
                    let roaches = frame
                        .advanced
                        .as_ref()
                        .filter(|a| a.kind() == 110)
                        .map_or(0, |a| a.completed_units());
                    let rav_total = rav.total_units();
                    if roaches >= 4
                        && rav_total < 4
                        && rav_total.saturating_mul(4) < roaches.saturating_add(rav_total)
                    {
                        frame.ravager = Some(rav);
                    }
                }
                // Pre-handoff Ling/Bane defense (#5259379): once a Baneling Nest is already
                // complete (e.g. ZvT-16-HATCH-MACRO) and we have >= 6 Zerglings + >= 50 gas,
                // allow morphing up to 4 safety Banelings without blocking Metabolic Boost or Lair.
                let live_lings_early = world
                    .allies
                    .values()
                    .filter(|u| {
                        u.kind == 105
                            && u.health > 0.
                            && u.progress >= 1.
                            && !world.dead_units.contains(&u.tag)
                    })
                    .count();
                if live_lings_early >= 6
                    && world.vespene >= 50
                    && frame.comp_unit.is_none()
                    && frame.book_order.as_ref().is_none_or(|j| {
                        !matches!(j.step.target_sym.as_str(), "metabolic-boost" | "lair")
                    })
                    && let Some(bane) = support_tech::Plan::observe_baneling(&world, &data)
                    && bane.building.goal_already_complete()
                    && bane.unit.total_units() < 4
                {
                    frame.comp_unit = Some(bane);
                }
            } else {
                // Unified Soft-Utility Zerg Allocator (>= 5:00, ZERO hardcoded tech ladders!):
                // Banelings naturally win vs Ling/Marine while Hydras/Corruptors win vs Air/Roach!
                let tech_building_in_progress = world.allies.values().any(|u| {
                    matches!(u.kind, 91 | 92 | 93 | 94 | 96 | 504)
                        && u.health > 0.
                        && u.progress < 1.0
                        && !world.dead_units.contains(&u.tag)
                });
                let surplus_anchor_scale = (world.minerals as f32 / 1000.0).clamp(0.0, 1.0);
                let push_soft =
                    |frame: &mut macro_plan::Frame,
                     label: &'static str,
                     prob: f32,
                     existing: f32,
                     scale: f32,
                     allow_when_threatened: bool,
                     action: macro_plan::SoftMacroAction| {
                        let is_new_tech_bld = matches!(
                            &action,
                            macro_plan::SoftMacroAction::Support(p)
                                if !p.building.goal_already_complete()
                                    && matches!(
                                        p.kind(),
                                        OpeningBuilding::HydraliskDen
                                            | OpeningBuilding::LurkerDen
                                            | OpeningBuilding::BanelingNest
                                            | OpeningBuilding::Spire
                                            | OpeningBuilding::InfestationPit
                                            | OpeningBuilding::UltraliskCavern
                                    )
                        );
                        let paced_prob = if is_new_tech_bld && tech_building_in_progress {
                            prob * 0.30
                        } else {
                            prob
                        };
                        let cand = macro_plan::SoftMacroCandidate {
                            label,
                            utility: 0.0,
                            allow_when_threatened,
                            allow_gas_escrow: true,
                            action,
                        };
                        let cost = cand.price();
                        let (adj_prob, adj_scale) = zerg_gas_glut_adjust(
                            label,
                            paced_prob,
                            scale,
                            world.minerals,
                            world.vespene,
                            cost.minerals,
                            cost.gas,
                        );
                        let u = soft_spend_utility(
                            adj_prob,
                            existing,
                            adj_scale,
                            world.minerals,
                            world.vespene,
                            cost.minerals,
                            cost.gas,
                        );
                        if u > 0.01 {
                            frame
                                .soft_candidates
                                .push(macro_plan::SoftMacroCandidate { utility: u, ..cand });
                        }
                    };

                let enemy_air_cnt = world
                    .enemies
                    .values()
                    .filter(|e| {
                        !e.hallucination
                            && !world.dead_units.contains(&e.tag)
                            && matches!(
                                e.kind,
                                4 | 55 | 57 | 79 | 80 | 108 | 114 | 495 | 496 | 689 | 734
                            )
                    })
                    .count();
                let mut enemy_air_combat_val = 0.0_f32;
                let mut enemy_ground_combat_val = 0.0_f32;
                for e in world.enemies.values() {
                    if e.health <= 0.0 || e.hallucination || world.dead_units.contains(&e.tag) {
                        continue;
                    }
                    if let Some(k) = data.units.get(&e.kind)
                        && !k.structure
                        && !mothman::perception::worker(e)
                        && (k.ground_range > 0.0 || k.air_range > 0.0)
                    {
                        let val = (k.mineral_cost + k.vespene_cost) as f32;
                        if e.flying {
                            enemy_air_combat_val += val;
                        } else {
                            enemy_ground_combat_val += val;
                        }
                    }
                }
                let heavy_air_threat = zerg_heavy_air_threat(
                    seen_enemy_capital_air.len(),
                    enemy_air_combat_val,
                    enemy_ground_combat_val,
                );
                let enemy_colossus_or_air = enemy_air_cnt > 0 || heavy_air_threat;
                let roach_cnt = world
                    .allies
                    .values()
                    .filter(|u| {
                        matches!(u.kind, 110 | 688 | 687)
                            && u.health > 0.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    })
                    .count();
                let live_lings = world
                    .allies
                    .values()
                    .filter(|u| {
                        u.kind == 105
                            && u.health > 0.
                            && u.progress >= 1.
                            && !world.dead_units.contains(&u.tag)
                    })
                    .count();
                let live_banelings = world
                    .allies
                    .values()
                    .filter(|u| {
                        matches!(u.kind, 9 | 115)
                            && u.health > 0.
                            && u.progress >= 1.
                            && !world.dead_units.contains(&u.tag)
                    })
                    .count();
                let zerg_invest: u32 = world
                    .allies
                    .values()
                    .filter(|u| {
                        u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    })
                    .map(|u| match u.kind {
                        105 => 25,
                        110 => 75,
                        107 | 688 => 100,
                        502 | 503 => 150,
                        109 | 131 => 300,
                        _ => 0,
                    })
                    .sum();

                let mut hydra_total = 0u32;
                if has_lair
                    && let Some(hydra) = support_tech::Plan::observe_hydralisk(&world, &data)
                {
                    hydra_total = hydra.unit.total_units();
                    let mut hydra_scale = (roach_cnt as f32 * 0.85).clamp(4.0, 10.0);
                    let mut p = zerg_hydralisk_comp_prob(
                        meta_adv.active,
                        meta_adv.comp_probs[mm::COMP_HYDRALISK],
                        meta_adv.research_probs[mm::RES_CORE_UNIT],
                        meta_adv.intent_probs[mm::INTENT_ARMY_DEF],
                        meta_adv.air_tech_prob,
                    );
                    if heavy_air_threat {
                        p = p.max(0.86);
                        hydra_scale = hydra_scale.max(8.0);
                    }
                    push_soft(
                        &mut frame,
                        "z_hydralisk",
                        p,
                        hydra_total as f32,
                        hydra_scale,
                        true,
                        macro_plan::SoftMacroAction::Support(hydra),
                    );
                }
                let backbone_supply = 2.0 * (roach_cnt as f32 + hydra_total as f32);
                if live_lings >= 2
                    && let Some(bane) = support_tech::Plan::observe_baneling(&world, &data)
                {
                    // Anchor large Baneling counts to live Roach/Hydra backbone supply so Zerg
                    // never morphs 190 Banelings when its ranged core is depleted (#430), while
                    // letting Ling/Bane openings with a completed Baneling Nest morph 4-6
                    // defensive Banelings even before Roaches/Hydras exist (#5259379).
                    let existing = bane.unit.total_units() as f32;
                    let (p, existing_eff, bane_scale) = zerg_baneling_comp_params(
                        bane.building.goal_already_complete(),
                        existing,
                        live_lings,
                        backbone_supply,
                        resolved_opponent,
                        meta_adv.active,
                        if meta_adv.active {
                            meta_adv.comp_probs[mm::COMP_BANELING]
                        } else {
                            0.0
                        },
                    );
                    push_soft(
                        &mut frame,
                        "z_baneling",
                        p,
                        existing_eff,
                        bane_scale,
                        true,
                        macro_plan::SoftMacroAction::Support(bane),
                    );
                }
                if has_lair && let Some(cor) = support_tech::Plan::observe_corruptor(&world, &data)
                {
                    let existing = cor.unit.total_units() as f32;
                    let cor_cal = macro_meta.calibrated_comp_prob(
                        mm::COMP_CORRUPTOR_AA,
                        meta_adv.comp_probs[mm::COMP_CORRUPTOR_AA],
                    );
                    let cor_thr = macro_meta.comp_threshold_or(mm::COMP_CORRUPTOR_AA, 0.72);
                    let meta_aa = if meta_adv.active {
                        cor_cal
                            .max(meta_adv.air_tech_prob)
                            .max(meta_adv.research_probs[mm::RES_AIR_AA_TECH])
                    } else {
                        0.0
                    };
                    let v6_cor_signal = macro_meta
                        .schema()
                        .is_some_and(|s| s >= mm::MACRO_META_SCHEMA_V6)
                        && meta_adv.active
                        && meta_adv.comp_probs[mm::COMP_CORRUPTOR_AA] >= cor_thr;
                    let (p, scale) = zerg_corruptor_comp_params(
                        heavy_air_threat,
                        enemy_air_cnt.max(seen_enemy_capital_air.len()),
                        meta_aa,
                        v6_cor_signal,
                        cor_cal,
                    );
                    push_soft(
                        &mut frame,
                        "z_corruptor",
                        p,
                        existing,
                        scale,
                        true,
                        macro_plan::SoftMacroAction::Support(cor),
                    );
                }
                if has_lair
                    && has_hydra_den
                    && let Some(lurk) = support_tech::Plan::observe_lurker(&world, &data)
                {
                    let existing = lurk.unit.total_units() as f32;
                    let zvp_lurker_floor = if resolved_opponent
                        == Some(mothman::transport::game::Sc2Race::Protoss)
                        && world.tick >= 10_752
                    {
                        0.72
                    } else {
                        0.0
                    };
                    let p = zerg_lurker_comp_prob(
                        heavy_air_threat,
                        meta_adv.active,
                        meta_adv.comp_probs[mm::COMP_LURKER],
                        meta_adv.research_probs[mm::RES_SPLASH_TECH],
                        meta_adv.intent_probs[mm::INTENT_TECH_UPG],
                        zvp_lurker_floor,
                    );
                    push_soft(
                        &mut frame,
                        "z_lurker",
                        p,
                        existing,
                        2.5,
                        true,
                        macro_plan::SoftMacroAction::Support(lurk),
                    );
                }
                if has_lair
                    && (meta_adv.comp_probs[mm::COMP_INFESTOR] >= 0.25
                        || (world.vespene >= 800 && world.minerals < 400))
                    && let Some(inf) = support_tech::Plan::observe_infestor(&world, &data)
                {
                    let existing = inf.unit.total_units() as f32;
                    push_soft(
                        &mut frame,
                        "z_infestor",
                        meta_adv.comp_probs[mm::COMP_INFESTOR].max(0.25),
                        existing,
                        1.5,
                        false,
                        macro_plan::SoftMacroAction::Support(inf),
                    );
                }
                let bl_p = macro_meta.gated_comp_prob(
                    mm::COMP_BROODLORD,
                    meta_adv.active,
                    meta_adv.comp_probs[mm::COMP_BROODLORD],
                    0.28,
                    false,
                    0.0,
                    0.0,
                );
                if has_hive
                    && bl_p > 0.0
                    && let Some(bl) = support_tech::Plan::observe_brood_lord(&world, &data)
                {
                    let existing = bl.unit.total_units() as f32;
                    push_soft(
                        &mut frame,
                        "z_broodlord",
                        bl_p,
                        existing,
                        2.0,
                        false,
                        macro_plan::SoftMacroAction::Support(bl),
                    );
                }
                let live_overseers = world
                    .allies
                    .values()
                    .filter(|u| {
                        u.kind == mothman::economy::OVERSEER
                            && u.health > 0.0
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    })
                    .count();
                update_recon_overseer_cooldown(
                    world.tick,
                    live_overseers,
                    &mut prev_live_overseers,
                    &mut recon_overseer_cooldown_until,
                    seen_cloak_burrow,
                );
                if has_lair
                    && world.tick >= recon_overseer_cooldown_until
                    && let recon_p = meta_adv.intel_probs[mm::INTEL_CHANGELING_DROP]
                        .max(meta_adv.intel_probs[mm::INTEL_OBSERVER_OR_OVERSEER_RECON])
                    && let Some(ovs) =
                        mothman::economy::CombatProduction::observe_overseer_morph(&world, &data)
                    && ovs.total_units() < 2
                {
                    let cur_ovs = ovs.total_units();
                    let urgent_pad_ovs = cur_ovs == 0 && pad_needs_detector;
                    let want_ovs = urgent_pad_ovs
                        || (cur_ovs == 0 && recon_p >= 0.22)
                        || (cur_ovs == 1 && recon_p >= 0.34);
                    if want_ovs {
                        let scaled_p = if urgent_pad_ovs {
                            0.94
                        } else if cur_ovs == 0 {
                            (recon_p * 2.2).clamp(0.65, 0.92)
                        } else {
                            (recon_p * 1.6).clamp(0.48, 0.85)
                        };
                        push_soft(
                            &mut frame,
                            "z_recon_overseer",
                            scaled_p,
                            cur_ovs as f32,
                            1.2,
                            urgent_pad_ovs,
                            macro_plan::SoftMacroAction::Unit(ovs),
                        );
                    }
                }
                if has_lair && let Some(vip) = support_tech::Plan::observe_viper(&world, &data) {
                    let existing = vip.unit.total_units() as f32;
                    let p = if meta_adv.active {
                        meta_adv.comp_probs[mm::COMP_VIPER_ULTRA]
                            .max(meta_adv.research_probs[mm::RES_HIVE_T3_TECH] * 0.85)
                    } else {
                        0.22
                    };
                    push_soft(
                        &mut frame,
                        "z_viper",
                        p,
                        existing,
                        1.5,
                        false,
                        macro_plan::SoftMacroAction::Support(vip),
                    );
                }
                if has_hive && let Some(ult) = support_tech::Plan::observe_ultralisk(&world, &data)
                {
                    let existing = ult.unit.total_units() as f32;
                    let p = if meta_adv.active {
                        meta_adv.comp_probs[mm::COMP_VIPER_ULTRA]
                            .max(meta_adv.research_probs[mm::RES_HIVE_T3_TECH])
                    } else {
                        0.30
                    };
                    push_soft(
                        &mut frame,
                        "z_ultralisk",
                        p,
                        existing,
                        2.0,
                        true,
                        macro_plan::SoftMacroAction::Support(ult),
                    );
                }
                if let Some(rav) =
                    mothman::economy::CombatProduction::observe_ravager_morph(&world, &data)
                {
                    let existing = rav.total_units() as f32;
                    let p = if meta_adv.active {
                        meta_adv.intent_probs[mm::INTENT_TIMING_PUSH]
                            .max(meta_adv.research_probs[mm::RES_CORE_UNIT] * 0.70)
                    } else {
                        0.32
                    };
                    push_soft(
                        &mut frame,
                        "z_ravager",
                        p,
                        existing,
                        1.8,
                        true,
                        macro_plan::SoftMacroAction::Unit(rav),
                    );
                }
                if has_lair
                    && live_banelings >= 2
                    && let Some(ovt) = support_tech::Plan::observe_overlord_transport(&world, &data)
                    && ovt.unit.total_units() < 2
                {
                    let existing = ovt.unit.total_units() as f32;
                    let p = if meta_adv.active {
                        meta_adv.comp_probs[mm::COMP_BANELING]
                            .max(meta_adv.endgame_probs[mm::EG_STARVE_MAP_SPLIT])
                    } else {
                        0.56
                    };
                    push_soft(
                        &mut frame,
                        "z_overlord_transport",
                        p,
                        existing,
                        0.5,
                        false,
                        macro_plan::SoftMacroAction::Support(ovt),
                    );
                }
                let has_infestation_pit = world.allies.values().any(|u| {
                    u.kind == 94
                        && u.progress >= 1.
                        && u.health > 0.
                        && !u.hallucination
                        && !world.dead_units.contains(&u.tag)
                });
                let infestor_total =
                    count_units_or_training(&world, &data, &[111, 127], &[103], &[111], None);
                for project in &mut special_upgrades {
                    if project.observe(&world, &mut stats) != research::Status::Available {
                        continue;
                    }
                    let id = project.goal.upgrade.id;
                    let ready_only = id == research::NEURAL_PARASITE;
                    let (eligible, label, raw_p, base_rate, fallback, lift_study) = match id {
                        research::GROOVED_SPINES | research::MUSCULAR_AUGMENTS => (
                            has_hydra_den && hydra_total >= 1,
                            "z_hydra_upg",
                            meta_adv.research_probs[mm::RES_CORE_UNIT],
                            mm::RESEARCH_HEAD_BASE_RATES[mm::RES_CORE_UNIT],
                            0.62,
                            true,
                        ),
                        research::CENTRIFUGAL_HOOKS => (
                            has_lair
                                && world.allies.values().any(|u| {
                                    u.kind == 96
                                        && u.progress >= 1.
                                        && u.health > 0.
                                        && !world.dead_units.contains(&u.tag)
                                }),
                            "z_bane_speed",
                            meta_adv.research_probs[mm::RES_CORE_UNIT]
                                .max(meta_adv.comp_probs[mm::COMP_BANELING]),
                            mm::RESEARCH_HEAD_BASE_RATES[mm::RES_CORE_UNIT],
                            0.55,
                            true,
                        ),
                        research::BURROW => (
                            has_lair,
                            "z_burrow",
                            meta_adv.endgame_probs[mm::EG_STARVE_MAP_SPLIT]
                                .max(meta_adv.research_probs[mm::RES_CORE_UNIT] * 0.55),
                            mm::RESEARCH_HEAD_BASE_RATES[mm::RES_CORE_UNIT],
                            0.52,
                            false,
                        ),
                        research::PNEUMATIZED_CARAPACE => (
                            has_lair || (world.tick >= 4032 && world.vespene >= 100),
                            "z_ol_speed",
                            meta_adv.research_probs[mm::RES_OVERLORD_SPEED].max(
                                meta_adv.intel_probs[mm::INTEL_VISION_PERIMETER_SPREAD] * 0.85,
                            ),
                            mm::RESEARCH_HEAD_BASE_RATES[mm::RES_OVERLORD_SPEED],
                            0.55,
                            false,
                        ),
                        research::ADRENAL_GLANDS => (
                            has_hive,
                            "z_adrenal",
                            meta_adv.research_probs[mm::RES_HIVE_T3_TECH],
                            mm::RESEARCH_HEAD_BASE_RATES[mm::RES_HIVE_T3_TECH],
                            0.62,
                            true,
                        ),
                        research::LURKER_RANGE | research::ADAPTIVE_TALONS => (
                            !heavy_air_threat
                                && has_hive
                                && world.allies.values().any(|u| {
                                    u.kind == 504
                                        && u.progress >= 1.
                                        && u.health > 0.
                                        && !world.dead_units.contains(&u.tag)
                                }),
                            "z_lurker_upg",
                            meta_adv.research_probs[mm::RES_SPLASH_TECH]
                                .max(meta_adv.comp_probs[mm::COMP_LURKER] * 0.35),
                            mm::RESEARCH_HEAD_BASE_RATES[mm::RES_SPLASH_TECH],
                            0.62,
                            true,
                        ),
                        research::CHITINOUS_PLATING | research::ANABOLIC_SYNTHESIS => (
                            has_hive
                                && world.allies.values().any(|u| {
                                    u.kind == 93
                                        && u.progress >= 1.
                                        && u.health > 0.
                                        && !world.dead_units.contains(&u.tag)
                                }),
                            "z_ultra_upg",
                            meta_adv.research_probs[mm::RES_HIVE_T3_TECH]
                                .max(meta_adv.comp_probs[mm::COMP_VIPER_ULTRA]),
                            mm::RESEARCH_HEAD_BASE_RATES[mm::RES_HIVE_T3_TECH],
                            0.62,
                            true,
                        ),
                        research::NEURAL_PARASITE => (
                            zerg_ready_facility_upgrade_eligible(
                                id,
                                has_infestation_pit,
                                infestor_total,
                            ),
                            "z_neural",
                            meta_adv.research_probs[mm::RES_SPLASH_TECH]
                                .max(meta_adv.comp_probs[mm::COMP_INFESTOR] * 0.35),
                            mm::RESEARCH_HEAD_BASE_RATES[mm::RES_SPLASH_TECH],
                            0.55,
                            true,
                        ),
                        _ => (false, "", 0.0, 0.10, 0.0, false),
                    };
                    let step = if !eligible {
                        None
                    } else if ready_only {
                        research::Step::observe_ready_facility(project.goal, &world, 300)
                    } else {
                        research::Step::observe_investment(
                            project.goal,
                            &world,
                            &data,
                            zerg_invest.max(300),
                        )
                    };
                    if let Some(step) = step {
                        let p = if lift_study {
                            study_adjusted_prob(
                                &step,
                                meta_adv.active,
                                raw_p,
                                base_rate,
                                frame.core_army_prob,
                                fallback,
                            )
                        } else if meta_adv.active {
                            raw_p
                        } else {
                            fallback
                        };
                        push_soft(
                            &mut frame,
                            label,
                            p,
                            0.0,
                            1.0,
                            false,
                            macro_plan::SoftMacroAction::Upgrade(step),
                        );
                    }
                }
                let live_ultras = world
                    .allies
                    .values()
                    .filter(|u| {
                        matches!(u.kind, 109 | 131)
                            && u.health > 0.
                            && u.progress >= 1.
                            && !world.dead_units.contains(&u.tag)
                    })
                    .count();
                let prefer_zerg_melee = {
                    let melee_supply = (live_lings as f32) * 0.5
                        + (live_banelings as f32)
                        + (live_ultras as f32) * 6.0;
                    let ranged_supply = (roach_cnt as f32) * 2.0 + (hydra_total as f32) * 2.0;
                    melee_supply > ranged_supply
                        || (meta_adv.active
                            && meta_adv.comp_probs[mm::COMP_BANELING] >= 0.45
                            && live_lings + live_banelings >= 10)
                };
                let zerg_evo_order =
                    if resolved_opponent == Some(mothman::transport::game::Sc2Race::Terran) {
                        UpgradeChainOrder::ArmorFirst
                    } else {
                        UpgradeChainOrder::Balanced
                    };
                let zerg_evo_step = if prefer_zerg_melee {
                    pick_upgrade_chain_step(
                        &mut melee_chain,
                        &mut armor_chain,
                        &world,
                        &data,
                        &mut stats,
                        has_lair,
                        has_hive,
                        zerg_invest.max(300),
                        zerg_evo_order,
                    )
                    .or_else(|| {
                        pick_upgrade_chain_step(
                            &mut weapons_chain,
                            &mut armor_chain,
                            &world,
                            &data,
                            &mut stats,
                            has_lair,
                            has_hive,
                            zerg_invest.max(300),
                            zerg_evo_order,
                        )
                    })
                } else {
                    pick_upgrade_chain_step(
                        &mut weapons_chain,
                        &mut armor_chain,
                        &world,
                        &data,
                        &mut stats,
                        has_lair,
                        has_hive,
                        zerg_invest.max(300),
                        zerg_evo_order,
                    )
                };
                if let Some(step) = zerg_evo_step {
                    let raw_p = meta_adv.research_probs[mm::RES_ATK_ARM_1]
                        .max(meta_adv.research_probs[mm::RES_ATK_ARM_2_3])
                        .max(meta_adv.intent_probs[mm::INTENT_TECH_UPG]);
                    let p = study_adjusted_prob(
                        &step,
                        meta_adv.active,
                        raw_p,
                        mm::RESEARCH_HEAD_BASE_RATES[mm::RES_ATK_ARM_1],
                        frame.core_army_prob,
                        0.62,
                    );
                    push_soft(
                        &mut frame,
                        "z_evo_upg",
                        p,
                        0.0,
                        1.0,
                        false,
                        macro_plan::SoftMacroAction::Upgrade(step),
                    );
                }
                let has_spire = world.allies.values().any(|u| {
                    matches!(u.kind, 92 | 102)
                        && u.health > 0.
                        && u.progress >= 1.
                        && !u.hallucination
                        && !world.dead_units.contains(&u.tag)
                });
                if has_spire {
                    let (mut flyer_cnt, mut flyer_invest) = (0u32, 0u32);
                    let ability_is =
                        |ab: u32, kind: u32| data.units.get(&kind).is_some_and(|t| t.ability == ab);
                    for u in world.allies.values().filter(|u| {
                        u.health > 0. && !u.hallucination && !world.dead_units.contains(&u.tag)
                    }) {
                        match u.kind {
                            108 => {
                                flyer_cnt += 1;
                                flyer_invest += 200;
                            }
                            112 => {
                                flyer_cnt += 1;
                                flyer_invest += 250;
                            }
                            113 | 114 => {
                                flyer_cnt += 1;
                                flyer_invest += 400;
                            }
                            103 => {
                                if let Some(o) = u.orders.first() {
                                    if ability_is(o.ability, 108) {
                                        flyer_cnt += 1;
                                        flyer_invest += 200;
                                    } else if ability_is(o.ability, 112) {
                                        flyer_cnt += 1;
                                        flyer_invest += 250;
                                    }
                                }
                            }
                            _ => {}
                        }
                    }
                    if flyer_cnt >= 2
                        && flyer_invest >= 300
                        && let Some(step) = pick_ready_upgrade_chain_step(
                            &mut air_weapons_chain,
                            &mut air_armor_chain,
                            &world,
                            &mut stats,
                            has_lair,
                            has_hive,
                            flyer_invest,
                            UpgradeChainOrder::Balanced,
                        )
                    {
                        let raw_p = meta_adv.research_probs[mm::RES_ATK_ARM_1]
                            .max(meta_adv.research_probs[mm::RES_ATK_ARM_2_3])
                            .max(meta_adv.research_probs[mm::RES_AIR_AA_TECH])
                            .max(meta_adv.intent_probs[mm::INTENT_TECH_UPG]);
                        let p = study_adjusted_prob(
                            &step,
                            meta_adv.active,
                            raw_p,
                            mm::RESEARCH_HEAD_BASE_RATES[mm::RES_AIR_AA_TECH],
                            frame.core_army_prob,
                            0.55,
                        );
                        push_soft(
                            &mut frame,
                            "z_spire_upg",
                            p,
                            0.0,
                            1.0,
                            false,
                            macro_plan::SoftMacroAction::Upgrade(step),
                        );
                    }
                }
                if has_lair
                    && let Some(step) = research::Step::build_only(
                        OpeningBuilding::EvolutionChamber,
                        &world,
                        &data,
                        2,
                    )
                {
                    let p = if meta_adv.active {
                        meta_adv.research_probs[mm::RES_ATK_ARM_2_3]
                            .max(meta_adv.endgame_probs[mm::EG_REMAX_INFRA] * 0.85)
                    } else {
                        0.28
                    };
                    push_soft(
                        &mut frame,
                        "z_evo2",
                        p,
                        1.0,
                        1.5,
                        false,
                        macro_plan::SoftMacroAction::Upgrade(step),
                    );
                }
                let spore_cnt = world
                    .allies
                    .values()
                    .filter(|u| u.kind == 99 && u.health > 0. && !world.dead_units.contains(&u.tag))
                    .count() as f32;
                if let Some(sp) = air_site::Plan::observe_anchor(
                    &world,
                    &data,
                    OpeningBuilding::SporeCrawler,
                    1,
                    6,
                    false,
                ) {
                    let urgent = enemy_colossus_or_air || detect_alert;
                    let meta_p = if meta_adv.active {
                        meta_adv.air_tech_prob.max(meta_adv.cloak_or_burrow_prob)
                    } else {
                        0.0
                    };
                    let p = if urgent {
                        meta_p.max(0.75)
                    } else if meta_p >= 0.65 {
                        meta_p * surplus_anchor_scale
                    } else {
                        0.0
                    };
                    push_soft(
                        &mut frame,
                        "z_spore",
                        p,
                        spore_cnt,
                        0.9,
                        urgent,
                        macro_plan::SoftMacroAction::Anchor(sp),
                    );
                }
                let spine_cnt = world
                    .allies
                    .values()
                    .filter(|u| u.kind == 98 && u.health > 0. && !world.dead_units.contains(&u.tag))
                    .count() as f32;
                if let Some(spn) = air_site::Plan::observe_anchor(
                    &world,
                    &data,
                    OpeningBuilding::SpineCrawler,
                    1,
                    6,
                    true,
                ) {
                    let p = if frame.trim_workers {
                        0.50 * surplus_anchor_scale
                    } else if meta_adv.active
                        && meta_adv.endgame_probs[mm::EG_STATIC_ANCHOR] >= 0.65
                    {
                        meta_adv.endgame_probs[mm::EG_STATIC_ANCHOR] * surplus_anchor_scale * 0.60
                    } else {
                        0.0
                    };
                    push_soft(
                        &mut frame,
                        "z_spine",
                        p,
                        spine_cnt,
                        1.0,
                        false,
                        macro_plan::SoftMacroAction::Anchor(spn),
                    );
                }
            }
        }
        if let Some(advanced) = &frame.advanced {
            let tags = advanced.completed_tags();
            if !tags.is_empty() {
                stats.first_advanced.get_or_insert(world.tick);
            }
            stats.peak_advanced = stats.peak_advanced.max(tags.len());
            stats.peak_gas_workers = stats.peak_gas_workers.max(occupancy.assigned);
            if world.vespene > 0 {
                stats.first_gas_income.get_or_insert(world.tick);
            }
        }
        if play_book && world.tick < limit && study_start.is_some_and(|start| world.tick >= start) {
            let job = books.as_ref().and_then(|trace| trace.next);
            if let Some(trace) = &books {
                script.check_branch(trace.active_id());
            }
            frame.book_order = script.observe(&world, job, threatened);
            frame.prepare_book_sites(&mut script, &mut game, &world, &data, &structures)?;
        }
        let post_opening = is_post_opening(
            world.tick,
            auto_pro_book,
            resolved_opponent.is_some(),
            script.release,
            has_early_production_facility(&world, race),
        );
        frame.set_early_midgame(post_opening);
        frame.enable_reactor_lanes(&world);
        // Post-expand `PvZ-ANTI-EARLY-POOL` emergency survival (#670 / #5260172):
        // when switching after expanding with only an exposed natural-wall Pylon, drop a safe
        // main-base backup Pylon immediately and hold Gas #2 while < 3 combat units exist.
        let pvz_anti_early_pool = race == WorkerRace::Protoss
            && books
                .as_ref()
                .is_some_and(|trace| trace.active_id() == "PvZ-ANTI-EARLY-POOL")
            && world.tick < 4480;
        if pvz_anti_early_pool {
            if let Some(home) = mothman::local::building::home_hall(&world) {
                let has_main_pylon = world.allies.values().any(|u| {
                    u.kind == 60
                        && u.health > 0.
                        && !u.hallucination
                        && !world.dead_units.contains(&u.tag)
                        && (u.x - home.x).hypot(u.y - home.y) <= 14.0
                });
                if !has_main_pylon {
                    frame.backup_main_pylon = true;
                }
            }
            if army.len() < 3
                && world.allies.values().any(|u| {
                    u.kind == 61
                        && u.health > 0.
                        && !u.hallucination
                        && !world.dead_units.contains(&u.tag)
                })
            {
                frame.gas = None;
            }
        }
        if rush_commit.is_none() && (rush.is_some() || !threatened) {
            natural::prepare_workers(&world, &data, &mut frame, rush.is_some());
        }
        if race == WorkerRace::Protoss && world.tick < limit {
            recent_warps.retain(|&(t, _)| world.tick.saturating_sub(t) < 20);
            frame.prepare_warps(
                &mut game,
                &world,
                &data,
                &structures,
                &map,
                ops_directives.rally_hub,
                &recent_warps,
                &mut warp_query_cooldown_until,
            )?;
        }
        if operations.seek_flight(&structures) && !threatened {
            frame.request_fighter(&world, &data, stats.lair_order);
        }
        let queens = frame.queen.as_ref().map_or(&[][..], |q| q.completed_tags());
        let buffs = world
            .allies
            .values()
            .filter(|u| matches!(u.kind, 86 | 100 | 101) && u.buffs.contains(&11))
            .map(|u| u.tag)
            .collect::<std::collections::HashSet<_>>();
        stats.inject_buffs += buffs.difference(&last_buffs).count() as u32;
        last_buffs = buffs;
        if !army.is_empty() {
            stats.first_army.get_or_insert(world.tick);
        }
        stats.peak_army = stats.peak_army.max(army.len());
        if expand {
            let mut halls = world.allies.values().filter(|u| {
                matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132)
                    && u.health > 0.
                    && u.progress >= 1.
                    && !u.flying
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
            });
            if world.tick == 0 {
                starting_base = halls.next().map(|u| u.tag);
            }
            if let Some(hall) = halls.find(|u| Some(u.tag) != starting_base) {
                expansion_base.get_or_insert(hall.tag);
                stats.expansion_complete.get_or_insert(world.tick);
            }
        }
        if maxout {
            // Keep estimates separate from checkpoints so diagnostics alone
            // cannot change where two runs first diverge.
            if frame.opening_supply(&world) == Some(true) {
                book_due.get_or_insert(world.tick);
                let price = frame.supply.price();
                if world.minerals >= price.minerals
                    && world.vespene >= price.gas
                    && frame.supply.can_start(1)
                    && frame.supply.open_slots().next().is_some()
                {
                    book_ready.get_or_insert(world.tick);
                }
            }
            let rate = mothman::local::income::observe(&world, race);
            let score = world
                .score
                .as_ref()
                .filter(|s| s.player_id == Some(game.player_id()));
            harvest.push((
                world.tick,
                rate.mineral_workers,
                rate.active_mules,
                rate.minerals,
                rate.gas,
                score.and_then(|s| s.collected_minerals),
                score.and_then(|s| s.collected_vespene),
            ));
            let mut halls = 0;
            let mut idle_halls = 0;
            let mut larva = 0;
            for u in world
                .allies
                .values()
                .filter(|u| u.progress >= 1. && u.health > 0. && !u.flying && !u.hallucination)
            {
                match u.kind {
                    18 | 59 | 86 | 100 | 101 | 130 | 132 => {
                        halls += 1;
                        idle_halls += u32::from(u.orders.is_empty());
                    }
                    151 => larva += 1,
                    _ => {}
                }
            }
            checkpoints.push(json!({
                "tick":world.tick, "used":world.food_used, "cap":world.food_cap,
                "free_supply_halves":mothman::economy::Resources::opening_bank(&world, Some(&frame.combat)).supply_halves,
                "minerals":world.minerals, "gas":world.vespene, "gas_workers":occupancy.assigned,
                "hidden_workers":occupancy.hidden,"advanced":frame.advanced.as_ref().map_or(0,|a|a.completed_units()),
                "army":army.len(),"enemy":world.enemies.len(),
                "workers":world.allies.values().filter(|u|matches!(u.kind,45|84|104) && u.progress>=1.0 && u.health>0.).count(),
                "halls":world.allies.values().filter(|u|matches!(u.kind,18|59|86|100|101|130|132) && u.health>0.).count(),
                "completed_halls":halls,"idle_halls":idle_halls,"worker_orders":stats.workers_ordered,
                "worker_slots":frame.workers.open_slots().count(),
                "workers_wanted":frame.hire_target(), "worker_jobs":frame.workers_wanted,
                "workers_committed":frame.workers.workers_including_orders(),
                "idle_producers":frame.combat.open_slots().count(),
                "army_ready":frame.combat.prerequisites_ready(),
                "larva":larva,"army_orders":stats.army_orders,
                "pending_supply":frame.supply.observed_pending(),"rush_active":rush_commit.is_some(),
                "capacity":null
            }));
            if !through_limit && world.food_cap == 200 && world.food_used == 200 {
                break ("Maxed".to_owned(), world.tick, vec![]);
            }
        } else if world.tick % 448 == 0 || world.tick == limit {
            checkpoints.push(json!({
                "bases":expand.then(||mining.base_occupancy(&world,race)),
                "advice":planner.last,
                "tick":world.tick, "used":world.food_used, "cap":world.food_cap,
                "minerals":world.minerals,"gas":world.vespene,"gas_workers":occupancy.assigned,
                "hidden_workers":occupancy.hidden,"advanced":frame.advanced.as_ref().map_or(0,|a|a.completed_units()), "army":army.len(), "enemy":world.enemies.len(),
                "orders":stats.army_orders,"queens":queens.len(),
                "workers":world.allies.values().filter(|u|matches!(u.kind,45|84|104) && u.progress>=1.0 && u.health>0.).count(),
                "halls":world.allies.values().filter(|u|matches!(u.kind,18|59|86|100|101|130|132) && u.health>0.).count()
            }));
        }
        if world.tick == limit {
            break ("Limit".to_owned(), world.tick, vec![]);
        }
        if (natural_battery || (pylon_only && first_supply_at_expansion.is_none()))
            && battery_order.is_none()
        {
            frame.battery = battery::Support::observe(
                &world,
                &data,
                &map.start_locations,
                starting_base,
                pylon_only,
                first_supply_at_expansion.is_some(),
            )?;
        }
        let preparing = stats.providers_ordered == 0
            && frame.prepare_first_supply(&world, &data, approach.walking(&world));
        if preparing {
            approach.reclaim(&world, &mut frame.supply);
        }
        let mut ledger = frame.ledger(&world);
        if expand && let Some(w) = previous.as_deref() {
            expansion.observe_losses(w, &world);
        }
        let build_natural = if expand || trace_strategy {
            // Forecasts may infer more workers from assignment counts.
            // Physical eligibility always uses the original census.
            let census = strategy::census(&world, &data, &frame, occupancy.hidden);
            let bank = ledger.available();
            let inference = if let Some(observer) = &mut observer {
                let decision = observer.snapshot(
                    &world,
                    &data,
                    &frame,
                    bank,
                    census,
                    (&structures, &contacts),
                );
                frame.prefer_army = mothman::local::macro_meta::combine_prefer_army(
                    frame.prefer_army,
                    false,
                    decision.prefer_army,
                );
                frame.believed_enemy_army = decision.inference.believed_army;
                strategy_rows.extend(decision.row);
                Some((decision.inference, decision.mineral_rate))
            } else {
                frame.believed_enemy_army = contacts.retained_unweighted();
                None
            };
            let recommendation = if neural {
                Some(inference.as_ref().ok_or("missing expansion forecast")?)
            } else {
                None
            };
            if expand
                && frame.shelter
                && census.bases == 1
                && previous
                    .as_deref()
                    .is_some_and(|w| natural::under_siege(&world, w, &data))
            {
                planner.replace(&world, &frame, bank)
            } else if expand
                && rush_commit.is_none()
                && !timing_attack_holds_third_base(
                    race,
                    timing_attack,
                    census.bases,
                    world.tick,
                    bank.minerals,
                )
            {
                planner.observe(
                    &world,
                    census,
                    &frame,
                    bank,
                    occupancy.hidden,
                    recommendation,
                )?
            } else {
                natural::Action::Wait
            }
        } else {
            natural::Action::Wait
        };
        if trace_strategy && neural {
            // Sparse transitions use the decision tick, not the later checkpoint.
            let exposed = planner.last.as_ref().is_some_and(|a| a.awaiting_defense);
            let state = (build_natural, exposed);
            if last_expansion_state != Some(state) {
                expansion_log.push(json!({"tick":world.tick,"action":build_natural,
                    "awaiting_defense":exposed}));
                last_expansion_state = Some(state);
            }
        }
        frame.orbital_pending = stats
            .orbital_order
            .is_some_and(|t| world.tick.saturating_sub(t) <= 4);
        frame.gas_receipt = stats.last_gas_order;
        let (position, prepared) =
            approach.prepare(&mut game, &world, &data, &frame, &mut mining, preparing)?;
        frame.prepared_supply = prepared;
        if let Some(ref anchor) = frame.anchor_site {
            let key = (anchor.base_tag().unwrap_or(0), anchor.kind.kind());
            if anchor_probe_cooldown
                .get(&key)
                .is_some_and(|&until| world.tick < until)
            {
                frame.anchor_site = None;
            }
        }
        frame.soft_candidates.retain(|c| {
            let cooled = rejected_ability_cooldown
                .get(&c.command_ability())
                .is_some_and(|&until| world.tick < until);
            if cooled {
                return false;
            }
            match &c.action {
                macro_plan::SoftMacroAction::Anchor(anchor) => {
                    let key = (anchor.base_tag().unwrap_or(0), anchor.kind.kind());
                    !anchor_probe_cooldown
                        .get(&key)
                        .is_some_and(|&until| world.tick < until)
                }
                _ => true,
            }
        });
        frame.building_placement_blocked = world.tick < building_placement_cooldown_until;
        if post_opening {
            frame.addon_blocked_producers = addon_attempt_cooldown
                .iter()
                .filter_map(|(&tag, &until)| (world.tick < until).then_some(tag))
                .collect();
        }
        let mut decision = macro_plan::Decision::default();
        let plan = frame.reserve(
            &mut game,
            &world,
            &data,
            &mut ledger,
            &mut decision,
            (build_natural, &mut expansion),
        )?;
        if decision.placement == Some(false) {
            building_placement_cooldown_until = world.tick.saturating_add(64);
        }
        if let Some(key) = decision.anchor_failed {
            anchor_probe_cooldown.insert(key, world.tick.saturating_add(96));
        }
        if let (Some(trace), Some(kind)) = (&mut books, decision.book) {
            trace.note_choice(world.tick, kind);
        }
        if maxout && let Some(sample) = checkpoints.last_mut() {
            sample["expansion_action"] = json!(build_natural);
            if let Some(search) = &expansion.search
                && search.tick == world.tick
            {
                sample["expansion_search"] = json!(search);
            }
        }
        if let Some(reason) = frame.capacity(world.minerals, decision.placement) {
            if maxout && let Some(frame) = checkpoints.last_mut() {
                frame["capacity"] = json!(reason);
            }
            *stats.capacity_frames.entry(reason).or_default() += 1;
        }
        let (slots, mut external) = production::proposals(plan.as_ref())?;
        // Release any army unit reserved by production (e.g. Roach morphing to Ravager)
        // from tactical groups so runtime ownership admits the Intent::Production morph.
        if !slots.is_empty() {
            army.retain(|tag| !slots.iter().any(|s| s.producer.0 == *tag));
            active_front_tags.retain(|tag| !slots.iter().any(|s| s.producer.0 == *tag));
            for c in &mut front_clusters {
                c.tags
                    .retain(|tag| !slots.iter().any(|s| s.producer.0 == *tag));
            }
            front_clusters.retain(|c| !c.tags.is_empty());
        }
        external.extend(position);
        let pressure = previous.as_ref().map_or_else(Pressure::default, |before| {
            Pressure::between(before, &world)
        });
        if let Some(site) = &frame.natural {
            let mut escape = expansion.builder_escape(&world, &data, site, &pressure);
            if escape.is_none()
                && let Some((tag, (x, y))) = expansion.expansion_retreat(&world, &data, site)
                && game
                    .path_distances(tag, &[(x, y)])?
                    .into_iter()
                    .any(|length| length.is_finite() && length > 0.)
            {
                escape = Some((tag, 16, Target::Point { x, y }));
            }
            if let Some((tag, ability, target)) = escape {
                external.push(Candidate {
                    source: SUPPORT,
                    intent: mothman::arbitration::Intent::Escape,
                    ability,
                    target,
                    tags: vec![tag],
                    value: 1,
                    events: std::num::NonZeroU32::MIN,
                });
            }
        }
        let mut lifting = None;
        if expand && let Some(before) = previous.as_deref() {
            planner.salvage(&world, before, &data, &mut external);
            if race == WorkerRace::Terran {
                lifting = flight.propose(&mut game, &world, before, &data, &mut external)?;
            }
        }
        if active {
            let mut guards = army.clone();
            guards.extend_from_slice(queens);
            let mut defense = if pro_policy.policy
                == mothman::defense::pro_policy::CombatPolicy::ProImitation
                && runtime.has_pro_worker_policy()
            {
                runtime.plan_pro_workers(&world, &data, &map)
            } else {
                support.plan_with_exit(&world, &data, &guards, &pressure, Some(&map), lifting)
            };
            if pro_policy.policy == mothman::defense::pro_policy::CombatPolicy::ProHybrid
                && runtime.has_pro_worker_policy()
            {
                let claimed: std::collections::BTreeSet<u64> = defense
                    .iter()
                    .flat_map(|p| p.tags.iter().copied())
                    .collect();
                defense
                    .extend(runtime.plan_pro_worker_rush_and_repair(&world, &data, &map, &claimed));
            }
            let recall = (race == WorkerRace::Protoss && runtime.recall_ready(world.tick))
                .then(|| recall_miners(&world, &data, || mining.vacancies(&world, race)))
                .flatten();
            let orders =
                MineralSupport::available_orders(defense.into_iter().chain(recall), |tag| {
                    slots.iter().any(|slot| slot.producer.0 == tag)
                });
            let support_value =
                if pro_policy.policy == mothman::defense::pro_policy::CombatPolicy::ProHybrid {
                    3
                } else {
                    1
                };
            for proposal in orders {
                external.push(Candidate {
                    source: SUPPORT,
                    intent: proposal.intent,
                    ability: proposal.order.ability,
                    tags: proposal.tags,
                    target: proposal.order.to_target(),
                    value: support_value,
                    events: std::num::NonZeroU32::MIN,
                });
            }
            // Ground-hazard worker evacuation (Nuke 7, Storm 1, Liberator AG 8/9, Bile 11, Stasis 732):
            // immediately evacuate workers standing inside any active ground hazard circle,
            // preferring a safe mineral patch at the same base (mineral-walk + resume mining)
            // and never re-issuing MOVE to workers already exiting the hazard (fixes cliff29-06).
            // Strictly tag-sorted so D7 determinism holds 100% across HashMap seeds (#610).
            propose_ground_hazard_worker_evacuation(&world, &map, &slots, &mut external);
        }
        let scout_enabled = active
            && !is_tactical_drill
            && !maxout
            && shadow_book.is_none()
            && !fixed_pool
            && !guard_expansion
            && !pylon_only
            && !natural_battery;
        if scout_enabled {
            let watch_pts = map_graph
                .as_ref()
                .map(|mg| mg.perimeter_watch_points())
                .unwrap_or_default();
            worker_scout.propose(
                &world,
                &data,
                &map,
                race,
                resolved_opponent,
                rush_goal,
                true,
                &watch_pts,
                &slots,
                &mut external,
            );
        }
        if race == WorkerRace::Terran
            && let Some(before) = previous.as_deref()
        {
            mining.recover(&world, before, &data, &slots, &mut external);
        }
        if expand {
            mining.propose_expansion(
                &world,
                &data,
                race,
                &slots,
                &mut external,
                |tag, point| Ok(game.path_distances(tag, &[point])?[0]),
            )?;
        }
        if macro_gas {
            let mut gas_pull = books.as_ref().map_or(0, |b| b.active_gas_pull);
            if pvz_anti_early_pool && army.len() < 3 {
                let assimilators = world
                    .allies
                    .values()
                    .filter(|u| {
                        u.kind == 61
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    })
                    .count();
                if assimilators >= 2 || world.vespene >= 150 {
                    gas_pull = gas_pull.max(3);
                }
            }
            mining.propose_with_gas_pull(&world, &data, race, &slots, &mut external, gas_pull);
        } else {
            mining.propose(&world, race, &slots, &mut external);
        }
        // Speeding up the starting queue spends the first boost waiting
        // for supply. Use the same observed delivery as the opening ledger.
        let macro_boost = expand
            && race == WorkerRace::Protoss
            && !guard_expansion
            && supply_opening.forecast_from.is_some();
        if pvz_anti_early_pool && army.len() < 2 {
            for gate in world.allies.values() {
                if gate.kind == 62
                    && gate.health > 0.
                    && gate.progress >= 1.
                    && gate.powered
                    && !world.dead_units.contains(&gate.tag)
                    && let Some(order) = gate
                        .orders
                        .first()
                        .filter(|o| matches!(o.ability, 916 | 917 | 922))
                {
                    chrono.request(gate.tag, order.ability);
                }
            }
        }
        if macro_boost && !frame.threatened && !frame.worker_raid && !frame.shelter {
            // Keep actively training Probes and WarpGateResearch registered in Chrono so Nexus
            // energy never sits idle between production ticks (#791).
            for u in world.allies.values() {
                if u.health > 0.
                    && u.progress >= 1.
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
                {
                    if u.kind == 59
                        && u.orders.first().is_some_and(|o| o.ability == 1006)
                        && u.order_progress <= 0.70
                    {
                        chrono.request(u.tag, 1006);
                    } else if u.kind == 72
                        && u.powered
                        && u.orders.first().is_some_and(|o| o.ability == 1568)
                    {
                        chrono.request(u.tag, 1568);
                    }
                }
            }
        }
        if boost_pair || macro_boost || (pvz_anti_early_pool && army.len() < 2) {
            let reserve_recall = macro_boost
                && !army.is_empty()
                && !(pvz_anti_early_pool && army.len() < 2)
                && (frame.threatened || frame.worker_raid || frame.shelter);
            let live_probes = world
                .allies
                .values()
                .filter(|u| {
                    u.kind == 84
                        && u.health > 0.
                        && !u.hallucination
                        && !world.dead_units.contains(&u.tag)
                })
                .count();
            let early_probe_priority = macro_boost
                && !boost_pair
                && !frame.threatened
                && !frame.worker_raid
                && !frame.shelter
                && !(pvz_anti_early_pool && army.len() < 2)
                && live_probes < 36
                && world.tick < 6_048;
            chrono.propose_with_priority(
                &world,
                reserve_recall,
                early_probe_priority,
                &mut external,
            );
        }
        let constrained_rallies = rallies.propose(&world, &data, &map, &mut external);
        if let Some(hub) = ops_directives.rally_hub {
            rallies.propose_dynamic_hub(&world, hub, &constrained_rallies, &mut external);
        }
        let recent_scan = stats
            .scans
            .last()
            .is_some_and(|t| world.tick.saturating_sub(*t) <= 24);
        if support_tech && race == WorkerRace::Terran {
            if stats
                .scans
                .last()
                .max(stats.mules.last())
                .is_none_or(|t| world.tick.saturating_sub(*t) > 4)
            {
                let orbital_count = world
                    .allies
                    .values()
                    .filter(|u| {
                        u.kind == 132
                            && u.progress >= 1.
                            && u.health > 0.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    })
                    .count();
                let info_scan_cooldown = if orbital_count >= 3 { 224 } else { 336 };
                let recent_info_scan = stats
                    .scans
                    .last()
                    .is_some_and(|t| world.tick.saturating_sub(*t) < info_scan_cooldown);
                let scheduled_info_scan = orbital_count >= 2
                    && world.tick >= 7392
                    && !detect_alert
                    && stats
                        .scans
                        .last()
                        .is_none_or(|t| world.tick.saturating_sub(*t) >= 1792);
                let info_scan = ops_directives.active_recon_target.map(|pt| {
                    (
                        pt,
                        meta_adv.intel_probs[mothman::local::macro_meta::INTEL_ORBITAL_INFO_SCAN],
                    )
                });
                scanner::propose_with_recon_schedule(
                    &world,
                    previous.as_deref(),
                    &data,
                    detect_alert,
                    recent_scan,
                    recent_info_scan,
                    scheduled_info_scan,
                    active_blocked_clear_target,
                    info_scan,
                    &mut external,
                );
            }
            let start_ext = external.len();
            let excluded = siege.propose_with_map(&world, &data, Some(&map), &mut external);
            if pro_policy.policy.is_active() && !active_front_tags.is_empty() {
                for order in &mut external[start_ext..] {
                    if order.source == siege_mode::SOURCE && order.ability == 390 {
                        order.tags.retain(|t| !active_front_tags.contains(t));
                    }
                }
                external.retain(|c| !c.tags.is_empty());
            }
            army.retain(|tag| {
                excluded.binary_search(tag).is_err() || active_front_tags.contains(tag)
            });
        } else if race == WorkerRace::Terran
            && (enemy_lurker_spines
                || !world.hidden_enemies.is_empty()
                || world
                    .enemies
                    .values()
                    .any(|e| e.is_burrowed && e.cloak != 2))
        {
            scanner::propose_cloak_scan_only(&world, &data, recent_scan, &mut external);
        }
        operations.protect_growth = !twelve_pool
            && !guard_expansion
            && frame.natural.as_ref().is_some_and(|site| {
                site.completed_count() >= 3
                    || (site.completed_count() == 2 && site.observed_pending())
            });
        operations.line_blocker = frame.line_blocker;
        operations.build_hall = frame.natural.as_ref().map(|site| site.ability());
        operations.wait_for_support = wait_for_support
            && frame.expects_support(
                &world,
                &data,
                occupancy.assigned > 0 || occupancy.hidden > 0,
            );
        army.retain(|tag| {
            world
                .allies
                .get(tag)
                .is_some_and(|u| !mothman::defense::pro_policy::is_immobile_unit(u, &data))
        });
        let home_pt = mothman::local::building::home_hall(&world).map(|h| (h.x, h.y));
        let push_anchor = front_clusters
            .first()
            .map(|c| c.center)
            .or(ops_directives.main_push);
        // Option B (#697): unlock defensive operational control (`rally_hub`, `defend_anchor`,
        // `DIVERT_HOME`, `wave_muster_supply`, `LocalDefend`, `Spot`, recon/macro utilities)
        // immediately on clean `is_post_opening()` completion (`"handoff" | "past_opening"`),
        // while keeping `"anti_handoff"`, `"pressure"`, Cheese, explicit books, and drills
        // untouched until 5:00 (`6720L`). Offensive squads and drops remain state-gated inside
        // `SquadManager` and `TransportController` (`own_mobile_val >= 1400`, parity/spare gates).
        let midgame_ops_ready = post_opening;
        let transport_owned = if active && midgame_ops_ready {
            let p_drop = ops_directives.p_runby.max(ops_directives.p_flank);
            transport_ctrl.plan_with_handoff(
                &world,
                &data,
                &map,
                home_pt,
                push_anchor,
                ops_directives.runby_target,
                p_drop,
                &active_front_tags,
                midgame_ops_ready,
                &mut external,
            )
        } else {
            std::collections::BTreeSet::new()
        };
        let mut squad_owned = if active && midgame_ops_ready {
            let squad_combat = if !all_combat_tags.is_empty() {
                all_combat_tags.clone()
            } else {
                mothman::perception::combat_units(&world, &data)
            };
            squad_mgr.plan_with_handoff(
                &world,
                &data,
                &map,
                home_pt,
                &squad_combat,
                &active_front_tags,
                &transport_owned,
                ops_directives,
                midgame_ops_ready,
                &mut external,
            )
        } else if active && auto_pro_book && resolved_opponent.is_some() {
            squad_mgr.propose_early_recon(
                &world,
                &data,
                &map,
                &active_front_tags,
                &transport_owned,
                ops_directives,
                &mut external,
            )
        } else {
            std::collections::BTreeSet::new()
        };
        if active
            && !is_tactical_drill
            && race == WorkerRace::Terran
            && world.tick < mothman::local::ops_pointer::OPS_POINTER_MIN_TICK
        {
            let loaded = propose_early_bunker_garrison(
                &world,
                &data,
                &slots,
                &transport_owned,
                &squad_owned,
                &mut external,
            );
            if !loaded.is_empty() {
                for tag in &loaded {
                    active_front_tags.remove(tag);
                    squad_owned.insert(*tag);
                }
                for c in &mut front_clusters {
                    c.tags.retain(|t| !loaded.contains(t));
                }
                front_clusters.retain(|c| !c.tags.is_empty());
            }
        }
        let mut excluded_from_legacy = active_front_tags.clone();
        excluded_from_legacy.extend(&transport_owned);
        excluded_from_legacy.extend(&squad_owned);
        let early_pressure_release = match script.release {
            Some((t, "pressure" | "anti_handoff")) => Some(t),
            _ => None,
        };
        operations.set_early_pressure_release(early_pressure_release);
        if midgame_ops_ready {
            let observed_enemy_supply: f32 = world
                .enemies
                .values()
                .filter(|e| {
                    e.health > 0.0
                        && !e.hallucination
                        && e.cloak != 1
                        && !world.dead_units.contains(&e.tag)
                        && !mothman::perception::worker(e)
                        && data.units.get(&e.kind).is_some_and(|k| {
                            !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0)
                        })
                })
                .map(|e| data.units.get(&e.kind).map_or(0.0, |k| k.food_required))
                .sum();
            operations.set_ops_context_with_handoff(
                midgame_ops_ready,
                ops_directives,
                observed_enemy_supply,
            );
        } else {
            operations.set_ops_context_with_handoff(
                false,
                operations::squads::OpsDirectives::default(),
                0.0,
            );
        }
        let mut groups = if excluded_from_legacy.is_empty() {
            operations.plan(&world, &data, &map, &army, &mut external)
        } else {
            operations.plan_excluding_fronts(
                &world,
                &data,
                &map,
                &army,
                &excluded_from_legacy,
                &mut external,
            )
        };
        if pro_policy.policy.is_active() && !active_front_tags.is_empty() {
            last_active_front_tick = Some(world.tick);
        }
        let recent_pro_combat = pro_policy.policy.is_active()
            && last_active_front_tick.is_some_and(|t| world.tick.saturating_sub(t) < 224);
        let free_queens: Vec<u64> = if active_front_tags.is_empty() {
            queens.to_vec()
        } else {
            queens
                .iter()
                .copied()
                .filter(|t| !active_front_tags.contains(t))
                .collect()
        };
        if !free_queens.is_empty() {
            operations::guard_air(
                &world,
                &data,
                &map,
                operations::QUEENS,
                &free_queens,
                &mut external,
            );
            let inject_queens: Vec<u64> = free_queens
                .iter()
                .copied()
                .filter(|t| {
                    world.allies.get(t).is_some_and(|q| {
                        // Only hold 75 energy for Transfuse on Queens actually near combat
                        // (<= 18t of an active front or visible enemy combatant); safe home
                        // Hatchery Queens keep injecting at >= 25 energy continuously (#791).
                        q.energy >= 75.0 || !queen_near_combat(&world, &data, q, &active_front_tags)
                    })
                })
                .collect();
            if !inject_queens.is_empty() {
                inject::propose_with_drill(
                    &world,
                    &inject_queens,
                    is_tactical_drill,
                    &mut external,
                );
            }
            groups.push(mothman::runtime::Group {
                id: operations::QUEENS,
                value: 1,
                tags: free_queens,
            });
        }
        if race == WorkerRace::Zerg {
            let threatened = danger.workers
                || danger.cannons
                || danger.rush
                || danger.unsafe_natural
                || recent_pro_combat;
            creep.propose(&mut game, &world, &data, &map, threatened, &mut external)?;
        }
        let mut directives = Vec::new();
        if operations.divert(
            (&world, previous.as_deref()),
            &data,
            &map,
            |tag, sites| game.path_distances(tag, sites),
            &mut groups,
            &mut external,
        )? {
            directives.push((operations::divert::RAIDERS, Directive::MaintainAttack));
        }
        if escort_battery && operations.crossing_group(&world, &mut groups) {
            directives.push((operations::ESCORT, Directive::ReachBattery));
        }
        if guard_step && groups.iter().any(|g| g.id == operations::GUARDS) {
            directives.push((operations::GUARDS, Directive::Yield));
        }
        // Mobile detector escort (Observer 82 / Overseer 129): keep friendly detectors safely
        // ~5.5t behind the active front (or main army centroid toward home) so cloaked/burrowed
        // units are illuminated continuously without diving into anti-air fire.
        if active {
            let detectors: Vec<&mothman::world::Unit> = world
                .allies
                .values()
                .filter(|u| {
                    matches!(
                        u.kind,
                        56 | mothman::economy::OBSERVER | mothman::economy::OVERSEER
                    ) && u.health > 0.0
                        && u.progress >= 1.0
                        && !u.hallucination
                        && !world.dead_units.contains(&u.tag)
                        && !active_front_tags.contains(&u.tag)
                        && !slots.iter().any(|s| s.producer.0 == u.tag)
                })
                .collect();
            if !detectors.is_empty() {
                let home_pt = mothman::local::building::home_hall(&world).map(|h| (h.x, h.y));
                let army_center = (!army.is_empty()).then(|| {
                    let (sx, sy, n) = army
                        .iter()
                        .filter_map(|t| world.allies.get(t))
                        .fold((0.0_f32, 0.0_f32, 0usize), |(ax, ay, c), u| {
                            (ax + u.x, ay + u.y, c + 1)
                        });
                    (sx / n.max(1) as f32, sy / n.max(1) as f32)
                });
                let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
                let mut hidden_threats: Vec<(f32, f32)> = world
                    .hidden_enemies
                    .values()
                    .filter(|e| {
                        !e.hallucination
                            && !world.dead_units.contains(&e.tag)
                            && world.allies.values().any(|a| {
                                a.health > 0.0
                                    && !a.hallucination
                                    && !world.dead_units.contains(&a.tag)
                                    && (a.x - e.x).hypot(a.y - e.y) <= 24.0
                                    && (mothman::perception::town_hall(a, &world)
                                        || data.units.get(&a.kind).is_some_and(|k| {
                                            !k.structure
                                                && (k.ground_range > 0.0 || k.air_range > 0.0)
                                        }))
                            })
                    })
                    .map(|e| (e.x, e.y))
                    .collect();
                // Undetected Burrowed Lurkers (503) appear ONLY as EffectId == 12 (LurkerSpines)
                // where positions[0] is the burrowed Lurker's origin: fly mobile detectors there (#445).
                for ef in &world.effects {
                    if ef.id == 12
                        && ef.alliance != 1
                        && let Some(&(lx, ly)) = ef.positions.first()
                    {
                        hidden_threats.push((lx, ly));
                    }
                }
                // If an expansion pad is persistently blocked (e.g. burrowed Ling / hidden Creep
                // Tumor), dispatch the nearest detector directly to illuminate the blocked pad
                // (or creep edge for Terran/Protoss on enemy creep) (#459, #701)!
                if let Some(pad) = active_blocked_clear_target
                    && post_opening
                {
                    hidden_threats.push(pad);
                }
                let mut detectors = detectors;
                detectors.sort_unstable_by_key(|u| u.tag);
                let want_det_recon = post_opening
                    && meta_adv.intel_probs
                        [mothman::local::macro_meta::INTEL_OBSERVER_OR_OVERSEER_RECON]
                        >= 0.22
                    && hidden_threats.is_empty();
                for (det_idx, det) in detectors.into_iter().enumerate() {
                    let hidden_anchor = hidden_threats.iter().copied().min_by(|a, b| {
                        let da = (a.0 - det.x).hypot(a.1 - det.y);
                        let db = (b.0 - det.x).hypot(b.1 - det.y);
                        da.total_cmp(&db)
                    });
                    // Active AA-threat protection + safe detection-edge standoff (#728):
                    // never fly a detector to 3t inside enemy AA kill range! Hold the safest
                    // 8.0-9.8t point inside 11.0t detection radius anchored toward friendly AA
                    // defenders (or home), and peel out via `detector_aa_retreat_point` whenever
                    // no AA-safe point exists inside detection range or the detector isn't needed.
                    let needed_over_hidden = hidden_anchor.is_some_and(|(hx, hy)| {
                        (hx - det.x).hypot(hy - det.y) <= 13.0
                            && army
                                .iter()
                                .filter_map(|t| world.allies.get(t))
                                .any(|a| a.health > 0.0 && (a.x - hx).hypot(a.y - hy) <= 12.0)
                    });
                    let aa_peel = detector_aa_retreat_point(&world, &data, &map, det, home_pt);
                    if let Some(hpt) = hidden_anchor {
                        let friendly_anchor = {
                            let (ax, ay, an) = army
                                .iter()
                                .filter_map(|t| world.allies.get(t))
                                .filter(|a| {
                                    a.health > 0.0
                                        && !a.hallucination
                                        && !world.dead_units.contains(&a.tag)
                                        && (a.x - hpt.0).hypot(a.y - hpt.1) <= 20.0
                                        && data
                                            .units
                                            .get(&a.kind)
                                            .is_some_and(|k| k.air_range > 0.0)
                                })
                                .fold((0.0_f32, 0.0_f32, 0usize), |(sx, sy, c), a| {
                                    (sx + a.x, sy + a.y, c + 1)
                                });
                            if an > 0 {
                                Some((ax / an as f32, ay / an as f32))
                            } else {
                                army_center.or(home_pt)
                            }
                        };
                        let safe_standoff = detector_hidden_standoff_point(
                            &world,
                            &data,
                            &map,
                            det,
                            hpt,
                            friendly_anchor,
                            home_pt,
                        );
                        let det_dest = if !needed_over_hidden && let Some(rp) = aa_peel {
                            Some((rp, 1.5_f32, mothman::arbitration::Intent::Escape))
                        } else if let Some(sp) = safe_standoff {
                            Some((
                                sp,
                                if aa_peel.is_some() { 1.5_f32 } else { 3.5_f32 },
                                if aa_peel.is_some() {
                                    mothman::arbitration::Intent::Escape
                                } else {
                                    mothman::arbitration::Intent::Routine
                                },
                            ))
                        } else {
                            aa_peel.map(|rp| (rp, 1.5_f32, mothman::arbitration::Intent::Escape))
                        };
                        if let Some(((gx, gy), far_thresh, intent)) = det_dest {
                            let far = (det.x - gx).hypot(det.y - gy) > far_thresh;
                            let already_heading = det.orders.first().is_some_and(|o| {
                                o.ability == 16
                                    && o.point_xy()
                                        .is_some_and(|(px, py)| (px - gx).hypot(py - gy) <= 3.5)
                            });
                            if far && !already_heading {
                                external.push(Candidate {
                                    source: operations::ESCORT,
                                    intent,
                                    ability: 16,
                                    target: Target::Point { x: gx, y: gy },
                                    tags: vec![det.tag],
                                    value: 2,
                                    events: std::num::NonZeroU32::MIN,
                                });
                            }
                        }
                        continue;
                    }
                    if let Some((rx, ry)) = aa_peel {
                        let already_peeling = det.orders.first().is_some_and(|o| {
                            o.ability == 16
                                && o.point_xy()
                                    .is_some_and(|(px, py)| (px - rx).hypot(py - ry) <= 3.5)
                        });
                        if !already_peeling {
                            external.push(Candidate {
                                source: operations::ESCORT,
                                intent: mothman::arbitration::Intent::Escape,
                                ability: 16,
                                target: Target::Point { x: rx, y: ry },
                                tags: vec![det.tag],
                                value: 2,
                                events: std::num::NonZeroU32::MIN,
                            });
                        }
                        continue;
                    }
                    // Dedicate the 2nd+ mobile detector to active fog-of-war recon onto
                    // `ops_directives.active_recon_target` when MacroMeta v4 requests recon (#457),
                    // keeping the 1st detector safely escorting the main army and holding 6.0t
                    // standoff (well inside 11.0t sight range, outside Queen/Spore/Turret AA).
                    let recon_anchor = if det_idx >= 1
                        && want_det_recon
                        && let Some(rgoal) = ops_directives.active_recon_target
                    {
                        Some(rgoal)
                    } else {
                        None
                    };
                    let (anchor, standoff) = if let Some(rgoal) = recon_anchor {
                        (Some(rgoal), 6.0_f32)
                    } else {
                        (
                            front_clusters
                                .iter()
                                .map(|c| c.center)
                                .min_by(|a, b| {
                                    let da = (a.0 - det.x).hypot(a.1 - det.y);
                                    let db = (b.0 - det.x).hypot(b.1 - det.y);
                                    da.total_cmp(&db)
                                })
                                .or(army_center),
                            5.5_f32,
                        )
                    };
                    if let Some((ax, ay)) = anchor {
                        let (tx, ty) = if let Some((hx, hy)) = home_pt {
                            let dx = hx - ax;
                            let dy = hy - ay;
                            let d = dx.hypot(dy);
                            if d > 1.0 {
                                (ax + dx / d * standoff, ay + dy / d * standoff)
                            } else {
                                (ax, ay)
                            }
                        } else {
                            (ax, ay)
                        };
                        let gx = tx.clamp(lo_x as f32 + 1.0, hi_x as f32 - 1.0);
                        let gy = ty.clamp(lo_y as f32 + 1.0, hi_y as f32 - 1.0);
                        let far = (det.x - gx).hypot(det.y - gy) > 5.0;
                        let already_heading = det.orders.first().is_some_and(|o| {
                            o.ability == 16
                                && o.point_xy()
                                    .is_some_and(|(px, py)| (px - gx).hypot(py - gy) <= 3.5)
                        });
                        if far && !already_heading {
                            external.push(Candidate {
                                source: operations::ESCORT,
                                intent: mothman::arbitration::Intent::Routine,
                                ability: 16,
                                target: Target::Point { x: gx, y: gy },
                                tags: vec![det.tag],
                                value: 1,
                                events: std::num::NonZeroU32::MIN,
                            });
                        }
                    }
                }
            }
        }
        if let Some(policy) = directive.filter(|_| active) {
            directives.push((operations::ARMY, policy));
        }
        if finish_site && active && construction.assign(&world, &data, &mut groups, &external) {
            directives.push((operations::objective::FINISHERS, Directive::MaintainAttack));
            if let Some(trace) = study.as_mut()
                && let Some(group) = groups.last()
            {
                trace.maintain(&group.tags);
            }
            retained_frames += 1;
            first_retention.get_or_insert(world.tick);
        }
        if let Some(last) = previous.as_deref() {
            runtime.observe_transitions(last, &world);
        }
        let blocked = expansion
            .search
            .as_ref()
            .filter(|s| {
                s.tick == world.tick && !frame.threatened && !frame.shelter && !frame.worker_raid
            })
            .and_then(|s| s.blocked_home);
        let pad_to_clear = active_blocked_pad.or_else(|| {
            expansion
                .search
                .as_ref()
                .filter(|s| s.tick == world.tick && s.reachable == 0)
                .and_then(|s| s.refused_pad)
        });
        if let Some(pad) = expansion
            .search
            .as_ref()
            .filter(|s| s.tick == world.tick)
            .and_then(|s| s.refused_pad)
            && post_opening
        {
            record_blocked_expansion_pad(&mut blocked_expansion_pads, pad, world.tick);
        }
        if let Some(pad) = pad_to_clear
            && !frame.worker_raid
            && !frame.shelter
        {
            clear_pad::propose(
                &world,
                &data,
                pad,
                !frame.threatened,
                |tag, points| game.path_distances(tag, points),
                &mut external,
            )?;
        }
        egress.propose(
            &world,
            &data,
            |tag, sites| game.path_distances(tag, sites),
            &mut external,
        )?;
        stats.peak_trapped = stats.peak_trapped.max(egress.trapped().count());
        routes.filter(&world, &mut external);
        routes.exits(&world, &data, blocked, &mut external, egress.trapped());
        if race == WorkerRace::Protoss {
            routes.guard_gap(
                &world,
                &data,
                &map,
                world.wall.as_ref().and_then(|w| w.framed_gap(&world)),
                &mut external,
            );
        }
        if active && race == WorkerRace::Protoss {
            let start_shades = external.len();
            shades.propose(
                &world,
                &data,
                &map,
                |tags| game.available_abilities(tags, false),
                &mut external,
            )?;
            if pro_policy.policy.is_active() {
                for order in &mut external[start_shades..] {
                    if order.source == shade::SOURCE {
                        order.tags.retain(|t| {
                            !active_front_tags.contains(t)
                                && !world.allies.get(t).is_some_and(|u| u.kind == 801)
                        });
                    }
                }
                external.retain(|c| !c.tags.is_empty());
            }
            shades.keep_retreats(&mut groups, &mut external);
        }
        release_route_claims(&mut groups, &external, routes.guard_tag());
        if active && pro_policy.policy.is_active() {
            let is_hybrid =
                pro_policy.policy == mothman::defense::pro_policy::CombatPolicy::ProHybrid;
            let front_directive = if is_hybrid {
                Directive::ProHybrid
            } else {
                Directive::ProImitation
            };
            // Under ProHybrid, never pull a wall-gap guard or active egress/pad-clear/shade unit
            // out of its route task into a combat front cluster.
            if is_hybrid && !front_clusters.is_empty() {
                let mut protected: std::collections::BTreeSet<u64> =
                    routes.guard_tag().into_iter().collect();
                for order in &external {
                    if matches!(
                        order.source,
                        clear_pad::SOURCE
                            | egress::SOURCE
                            | operations::routes::WALL_GUARD
                            | shade::SOURCE
                    ) {
                        protected.extend(order.tags.iter().copied());
                    }
                }
                if !protected.is_empty() {
                    for c in &mut front_clusters {
                        c.tags.retain(|t| !protected.contains(t));
                    }
                    front_clusters.retain(|c| !c.tags.is_empty());
                    active_front_tags.retain(|t| !protected.contains(t));
                }
            }
            // Route idle mobile 0-weapon casters / Banelings outside active fronts toward
            // their nearest front or visible enemy. Never issue MOVE to immobile/burrowed/sieged
            // units, and under ProHybrid never send utility detectors/Queens/transports solo across
            // the map when no active combat front exists.
            let mut owned_tags: std::collections::BTreeSet<u64> = active_front_tags.clone();
            for g in &groups {
                owned_tags.extend(g.tags.iter().copied());
            }
            if let Some(guard) = routes.guard_tag() {
                owned_tags.insert(guard);
            }
            let stranded: Vec<u64> = all_combat_tags
                .iter()
                .copied()
                .filter(|t| {
                    !owned_tags.contains(t)
                        && !slots.iter().any(|s| s.producer.0 == *t)
                        && world.allies.get(t).is_some_and(|u| {
                            u.orders.is_empty()
                                && !u.lifted()
                                && !mothman::defense::pro_policy::is_immobile_unit(u, &data)
                                && (!is_hybrid
                                    || !(matches!(u.kind, 82 | 126 | 129)
                                        || (u.kind == 893 && u.cargo_space_taken == 0)))
                        })
                })
                .collect();
            if !stranded.is_empty() {
                type GoalBucket = ((f32, f32), Vec<u64>);
                let mut by_goal: std::collections::BTreeMap<(i32, i32), GoalBucket> =
                    std::collections::BTreeMap::new();
                let fallback_enemy = if is_hybrid {
                    None
                } else {
                    world
                        .enemies
                        .values()
                        .filter(|e| {
                            e.health > 0.0
                                && !e.hallucination
                                && mothman::perception::enemy_visible(&world, e)
                        })
                        .min_by_key(|e| e.tag)
                        .map(|e| (e.x, e.y))
                };
                for tag in stranded {
                    let Some(u) = world.allies.get(&tag) else {
                        continue;
                    };
                    let goal = front_clusters
                        .iter()
                        .map(|c| c.center)
                        .min_by(|a, b| {
                            let da = (a.0 - u.x).hypot(a.1 - u.y);
                            let db = (b.0 - u.x).hypot(b.1 - u.y);
                            da.total_cmp(&db)
                        })
                        .or(fallback_enemy);
                    if let Some((gx, gy)) = goal {
                        let key = (gx.round() as i32, gy.round() as i32);
                        by_goal
                            .entry(key)
                            .or_insert(((gx, gy), Vec::new()))
                            .1
                            .push(tag);
                    }
                }
                for (_, ((gx, gy), tags)) in by_goal {
                    external.push(Candidate {
                        source: mothman::defense::pro_policy::FRONT_GROUP_BASE + 900,
                        intent: mothman::arbitration::Intent::Routine,
                        ability: 16,
                        target: Target::Point { x: gx, y: gy },
                        tags,
                        value: 1,
                        events: std::num::NonZeroU32::MIN,
                    });
                }
            }
            attach_front_clusters(
                &mut groups,
                &mut directives,
                front_clusters,
                &active_front_tags,
                front_directive,
            );
        }
        // Universal physics guard: never command Stasis-frozen units (buff 129 -> 23/2 rejects
        // in cliff29-10), never target Stasis-frozen enemies or Sieged Tank min-range (< 2.25t)
        // with ATTACK (23), never let external MOVE touch immobile/morphing/cocoon/burrowed units
        // (eliminates Zerg `16/2` NotSupported, #430), never let ATTACK (23) touch unarmed
        // Changelings (12..=17) or deployed LiberatorAG (734), and never let Ghost Snipe (2714)
        // target non-biological/CreepTumor/Egg/Larva/Locust units (#648).
        for order in &mut external {
            order.tags.retain(|t| {
                world
                    .allies
                    .get(t)
                    .is_some_and(|u| !mothman::perception::in_stasis(u))
            });
            if matches!(order.ability, 16 | 3794) {
                order.tags.retain(|t| {
                    world
                        .allies
                        .get(t)
                        .is_some_and(|u| !mothman::defense::pro_policy::is_immobile_unit(u, &data))
                });
            } else if order.ability == 23 {
                if let Target::Unit(target_tag) = order.target
                    && let Some(enemy) = world.enemies.get(&target_tag)
                {
                    if mothman::perception::in_stasis(enemy) {
                        order.tags.clear();
                    } else {
                        order.tags.retain(|t| {
                            world.allies.get(t).is_some_and(|u| {
                                !matches!(u.kind, 12..=17 | 734)
                                    && (u.kind != 32
                                        || (!enemy.flying
                                            && (enemy.x - u.x).hypot(enemy.y - u.y)
                                                - u.radius
                                                - enemy.radius
                                                >= 2.25))
                            })
                        });
                    }
                } else {
                    order.tags.retain(|t| {
                        world
                            .allies
                            .get(t)
                            .is_some_and(|u| !matches!(u.kind, 12..=17 | 734))
                    });
                }
            } else if order.ability == 2714
                && let Target::Unit(target_tag) = order.target
                && let Some(enemy) = world.enemies.get(&target_tag)
            {
                let valid_bio = !mothman::perception::in_stasis(enemy)
                    && !enemy.hallucination
                    && !matches!(enemy.kind, 87 | 103 | 137 | 138 | 151 | 489)
                    && data
                        .units
                        .get(&enemy.kind)
                        .is_some_and(|k| !k.structure && k.attributes.contains(&3));
                if !valid_bio {
                    order.tags.clear();
                }
            }
        }
        external.retain(|c| !c.tags.is_empty());
        let input = FrameInput {
            world: &world,
            data: &data,
            map: &map,
            groups: &groups,
            external: &external,
            camera: camera.step(&world),
            request_id: game.next_id()?,
        };
        let batch = if let Some(trace) = study.as_mut().filter(|_| active) {
            let (batch, proposals) = runtime.step_traced_with_directives(input, &directives)?;
            trace.omissions(&proposals);
            batch
        } else {
            runtime.step_with_directives(input, &directives)?
        };
        let mut admitted = production::receipts(&batch, &slots)?;
        if !batch.actions().is_empty() {
            let ack = runtime.acknowledge(&game.send(batch.actions())?)?;
            if let Some(study) = &mut study {
                study.record(&batch, &ack);
            }
            if use_gas || expand {
                mining.record_accepted(world.tick, &batch, &ack);
            }
            for ((action, origin), result) in batch
                .actions()
                .iter()
                .zip(batch.origins())
                .zip(&ack.results)
            {
                if result.accepted() && origin.is_some_and(|o| o.source == approach::SOURCE) {
                    approach.accepted(action);
                }
                if result.accepted() && origin.is_some_and(|o| o.source == SUPPORT) {
                    flight.accepted(&world, action);
                }
                let purchase = origin.is_some_and(|o| o.source == 1);
                if purchase && result.accepted() {
                    pending_sites.record(world.tick, &data, action);
                    if let Action::UnitCommand {
                        ability,
                        tags,
                        target,
                        ..
                    } = action
                    {
                        if let Target::Point { x, y } = target
                            && mothman::books::symbols::is_warp_in(*ability)
                        {
                            recent_warps.push((world.tick, (*x, *y)));
                        }
                        if matches!(
                            *ability,
                            421 | 422 | 454 | 455 | 487 | 488 | 518 | 519 | 3682 | 3683
                        ) {
                            for &tag in tags {
                                addon_attempt_cooldown.insert(tag, world.tick.saturating_add(112));
                            }
                        }
                    }
                }
                if maxout
                    && (purchase || prefix)
                    && let Action::UnitCommand {
                        ability,
                        tags,
                        target,
                        queue,
                    } = action
                {
                    let destination = match target {
                        Target::Point { x, y } => json!([x, y]),
                        Target::Unit(tag) => json!(tag),
                        Target::None => serde_json::Value::Null,
                    };
                    let mut row = json!({
                        "tick":world.tick, "ability":ability, "actors":tags,
                        "target":destination, "result":result.0
                    });
                    if prefix {
                        row["queue"] = json!(queue);
                        unit_commands.push(row.clone());
                    }
                    if purchase {
                        purchases.push(row);
                    }
                }
                if let Some(trace) = &mut books {
                    trace.record(
                        &world,
                        action,
                        origin.is_some_and(|o| o.source == 1),
                        result.0,
                    );
                }
                if (twelve_pool || rush_commit.is_some())
                    && result.accepted()
                    && origin.is_some_and(|o| o.source == operations::ARMY)
                    && operations.is_wave_launch(action)
                    && let Action::UnitCommand { tags, .. } = action
                {
                    if let Some(state) = rush.as_mut() {
                        state.launch_accepted(
                            world.tick,
                            frame.combat.completed_units(),
                            tags.len(),
                        );
                    } else {
                        stats.cheese_launch.get_or_insert_with(||json!({"tick":world.tick,"live_lings":frame.combat.completed_units(),"ordered_lings":tags.len()}));
                    }
                }
                if result.accepted()
                    && origin.is_some_and(|o| o.source == SUPPORT)
                    && let Action::UnitCommand {
                        ability,
                        tags,
                        target: Target::Unit(target),
                        ..
                    } = action
                {
                    for &tag in tags {
                        support.accepted(&world, *ability, tag, *target);
                    }
                }
                if result.accepted() && origin.is_some_and(|o| o.source == siege_mode::SOURCE) {
                    siege.accepted(world.tick, action);
                    tech_stats.transitions += 1;
                }
                if result.accepted() && (boost_pair || macro_boost) {
                    if macro_boost && origin.is_some_and(|o| o.source == 1) {
                        chrono.production(&world, &data, action);
                    }
                    chrono.accepted(world.tick, action);
                }
                if result.accepted() {
                    expansion.builder_order_accepted(
                        world.tick,
                        action,
                        origin.is_some_and(|o| o.source == SUPPORT),
                    );
                    if origin.is_some_and(|o| o.source == 1)
                        && let Some(site) = &frame.natural
                    {
                        expansion.record_expansion_route(&world, &data, site, action);
                    }
                    if origin.is_some_and(|o| o.source == shade::SOURCE) {
                        shades.record(world.tick, action);
                    }
                    egress.accepted(&world, action);
                    rallies.record(world.tick, action);
                    let army = origin.is_some_and(|o| o.source == operations::ARMY);
                    routes.accepted(&world, action, army);
                    operations.record(action, army);
                    if post_opening
                        && origin.is_some_and(|o| {
                            o.source >= mothman::defense::pro_policy::FRONT_GROUP_BASE
                        })
                        && let Action::UnitCommand {
                            ability: 16,
                            tags,
                            target: Target::Point { x, y },
                            queue: false,
                        } = action
                    {
                        // Record accepted `ProCombat` retreat MOVEs (moving away from nearby
                        // visible enemies) so `Operations` smoothly regroups them to `rally_hub`
                        // instead of clobbering the retreat with `ATTACK opp_home` (#605 Target #1).
                        let retreating: Vec<u64> = tags
                            .iter()
                            .copied()
                            .filter(|tag| {
                                let Some(u) = world.allies.get(tag) else {
                                    return false;
                                };
                                if mothman::perception::caught_by_faster_pursuer(
                                    &world, &data, u, 4.5,
                                ) {
                                    return false;
                                }
                                let nearest_enemy = world
                                    .enemies
                                    .values()
                                    .filter(|e| {
                                        e.health > 0.0
                                            && !e.hallucination
                                            && !world.dead_units.contains(&e.tag)
                                            && mothman::perception::enemy_visible(&world, e)
                                            && data.units.get(&e.kind).is_some_and(|k| {
                                                k.ground_range > 0.0 || k.air_range > 0.0
                                            })
                                    })
                                    .min_by(|a, b| {
                                        (a.x - u.x)
                                            .hypot(a.y - u.y)
                                            .total_cmp(&(b.x - u.x).hypot(b.y - u.y))
                                    });
                                nearest_enemy.is_some_and(|e| {
                                    let d_now = (u.x - e.x).hypot(u.y - e.y);
                                    let d_dst = (*x - e.x).hypot(*y - e.y);
                                    d_now <= 18.0 && d_dst > d_now + 1.5
                                })
                            })
                            .collect();
                        if !retreating.is_empty() {
                            operations.note_pro_retreat(world.tick, &retreating);
                        }
                    }
                    if let Action::UnitCommand { tags, ability, .. } = action {
                        if *ability == 710 {
                            nuke_armed_academies.extend(tags.iter().copied());
                        } else if *ability == 1622 {
                            nuke_armed_academies.clear();
                        } else if *ability == 2544 {
                            squad_mgr.note_adept_shade_cast(world.tick, tags);
                        } else if *ability == 595 {
                            let n = tags.len() as u32;
                            accepted_hellion_orders = accepted_hellion_orders.saturating_add(n);
                            script.note_hellion_order(n);
                        }
                    }
                }
                if !result.accepted() {
                    stats.rejection(&world, action, origin.map(|o| o.source), result.0);
                    if let Action::UnitCommand {
                        tags,
                        ability,
                        target,
                        ..
                    } = action
                    {
                        record_larva_morph_reject(
                            &mut larva_reject_cooldown,
                            &world,
                            tags,
                            result.0,
                        );
                        if *ability == 388 {
                            siege.rejected(world.tick, action);
                        } else if *ability == 2544 && result.0 == 6 {
                            squad_mgr.note_adept_shade_cast(world.tick, tags);
                        } else if matches!(*ability, 1694 | 1733) && result.0 == 208 {
                            creep.rejected(world.tick, action);
                        }
                        if result.0 == 2 {
                            rejected_ability_cooldown
                                .insert(*ability, world.tick.saturating_add(160));
                            if *ability == 710 {
                                nuke_armed_academies.extend(tags.iter().copied());
                            }
                        } else if matches!(result.0, 13 | 14) {
                            // On NotEnoughFood (13) or FoodUsageImpossible (14), clamp remaining
                            // free supply halves strictly below the rejected command's food cost
                            // until food_used or food_cap changes so fractional/egg supply never
                            // loops 13/14 rejects while still allowing 0-supply Overlords (#445, #638).
                            food_ceiling = Some(supply_ceiling_for_reject(
                                &data,
                                *ability,
                                food_ceiling,
                                world.food_used,
                                world.food_cap,
                            ));
                        }
                        if origin.is_some_and(|o| o.source == 1) {
                            if let Some(point) = world.placement_point(*target) {
                                world
                                    .placement_failures
                                    .record(world.tick, *ability, point, *result);
                                let is_exp_ability = data
                                    .units
                                    .get(&OpeningBuilding::expansion(race).kind())
                                    .is_some_and(|hall| hall.ability == *ability);
                                if is_exp_ability && result.0 == 44 {
                                    record_blocked_expansion_pad(
                                        &mut blocked_expansion_pads,
                                        point,
                                        world.tick,
                                    );
                                }
                            }
                            admitted.retain(|s| !tags.contains(&s.producer.0));
                        }
                    }
                } else if origin.is_none() {
                    stats.camera_moves += 1
                } else if origin.is_some_and(|o| {
                    o.source >= mothman::defense::pro_policy::FRONT_GROUP_BASE
                        || matches!(
                            o.source,
                            operations::ARMY
                                | operations::GUARDS
                                | operations::divert::RAIDERS
                                | operations::ESCORT
                                | siege_mode::SOURCE
                                | siege_mode::FIRE
                        )
                }) {
                    stats.combat_actions += 1
                } else if origin.is_some_and(|o| o.source == 3) {
                    if matches!(
                        action,
                        Action::UnitCommand {
                            ability: scanner::SCAN,
                            ..
                        }
                    ) {
                        stats.scans.push(world.tick);
                        stats.combat_actions += 1;
                    } else if matches!(
                        action,
                        Action::UnitCommand {
                            ability: scanner::CALL_MULE,
                            ..
                        }
                    ) {
                        stats.mules.push(world.tick);
                    } else if matches!(action, Action::UnitCommand { ability: 251, .. }) {
                        stats.inject_orders += 1;
                    } else if !matches!(
                        action,
                        Action::UnitCommand {
                            ability: chrono::BOOST,
                            ..
                        }
                    ) {
                        stats.combat_actions += 1;
                    }
                }
            }
            stats.charged_events += batch.spent.events;
        }
        let trace_idle = study.is_some() && active && plan.is_none();
        if let Some(order) = plan
            && let Some(receipt) = order.settle(&admitted)?
        {
            stats.production_orders += admitted.len() as u32;
            if let Admission::Gas { builder, geyser } = &receipt
                && race != WorkerRace::Zerg
            {
                mining.expect_gas_builder(builder.0, &world.neutral[geyser]);
            }
            if let Admission::Building(b) = &receipt
                && b.is_expansion()
            {
                planner.accepted(admitted[0].producer.0, world.tick);
            }
            if twelve_pool && matches!(&receipt, Admission::Building(OpeningBuilding::SpawningPool))
            {
                stats.pool_order.get_or_insert_with(||json!({"tick":world.tick,"food_used":world.food_used,"live_drones":world.allies.values().filter(|u|u.kind==104 && u.health>0. && u.progress>=1.).count()}));
            }
            if let Admission::Research(id) = &receipt
                && let Some(state) = mobility
                    .iter_mut()
                    .chain(combat_shield.iter_mut())
                    .chain(warp_gate_research.iter_mut())
                    .chain(glial.iter_mut())
                    .chain(weapons_chain.iter_mut())
                    .chain(melee_chain.iter_mut())
                    .chain(armor_chain.iter_mut())
                    .chain(mech_weapons_chain.iter_mut())
                    .chain(ship_weapons_chain.iter_mut())
                    .chain(mech_armor_chain.iter_mut())
                    .chain(air_weapons_chain.iter_mut())
                    .chain(air_armor_chain.iter_mut())
                    .chain(special_upgrades.iter_mut())
                    .chain(blink.iter_mut())
                    .find(|p| p.goal.upgrade.id == id.0)
            {
                state.research_accepted(admitted[0].producer.0, world.tick);
            }
            if guard_expansion
                && advanced_orders < 4
                && let Admission::Army { kind, producer } = &receipt
                && let Some(plan) = frame.advanced.as_ref().filter(|plan| plan.kind() == *kind)
            {
                advanced_orders += 1;
                if advanced_orders <= 2 {
                    first_pair.push(world.tick);
                }
                if boost_pair && advanced_orders <= 2 {
                    chrono.request(producer.0, plan.ability());
                }
            }
            if matches!(
                &receipt,
                Admission::Building(OpeningBuilding::ShieldBattery)
            ) {
                battery_order = Some(world.tick);
                battery_order_ticks.push(world.tick);
            }
            // The treatment moves at most one scheduled supply order. Subsequent
            // replacements must never be sent back to a contested site.
            if frame.battery.is_some() && matches!(&receipt, Admission::Supply(_)) {
                first_supply_at_expansion.get_or_insert(world.tick);
            }
            stats.record(world.tick, receipt);
        }
        // Keep post-decision balances separate from the observations used
        // to compare two builds before their first different command.
        if maxout {
            let (remaining, held) = ledger.mineral_audit();
            mineral_ledger.push((world.tick, remaining, held));
        }
        if trace_idle && let Some(trace) = &mut study {
            trace.first_gas(frame.first_gas_status(world.tick, &mut ledger));
        }
        setup(&mut game, &world, &data, &map)?;
        previous = Some(world);
        game.advance(4)?;
        expected += 4;
    };
    let race = race.ok_or("no playable frame")?;
    let player_id = game.player_id();
    if let Some(path) = env::var_os("MOTHMAN_REPLAY") {
        let replay = game.save_replay()?;
        File::create_new(path)?.write_all(&replay)?;
    }
    if maxout && matches!(mode, launch::Mode::Host { .. }) && end_tick < limit {
        File::create_new(env::temp_dir().join(format!("maxout-{}", end_tick + 4)))?;
        game.advance(4)?;
    }
    game.close()?;
    let mut report = json!({
        "twelve_pool":pool.is_some(), "batch_waves":batch_waves,
        "auto_opening":auto_opening, "macro_greed":macro_greed, "timing_attack":timing_attack,
        "opponent_requested":opponent.map(|r| format!("{r:?}")),
        "enemy_race_resolved":resolved_opponent.map(|r| format!("{r:?}")),
        "enemy_race_reveal_tick":enemy_race_reveal_tick,
        "worker_scout_tick":worker_scout.dispatched_tick(),
        "worker_cap_release":pool.as_ref().and_then(|s|s.release), "opening_exit":pool.and_then(|s|s.exit),
        "requested":requested,"race":format!("{race:?}"),
        "expand":expand,"expansion_base":expansion_base,"neural":neural,"cohesion":cohesion,
        "gas":use_gas,"counterattack":directive==Some(Directive::Assault),"detachment":directive==Some(Directive::Detachment),
        "caps":[caps.apm,caps.epm,caps.burst_apm],
        "resolved_combat_policy": pro_policy.policy.as_str(),
        "pro_weights_sha256": runtime.pro_weights_sha256(),
        "macro_meta_weights_sha256": macro_meta.weights_sha256(),
        "ops_pointer_weights_sha256": ops_pointer.weights_sha256(),
        "loop_limit":limit,"end_tick":end_tick,"result":result,
        "player_id":player_id,"player_results":results,"stats":stats,
        "checkpoints":checkpoints,"score":final_score,
    });
    launch.annotate(&mut report);
    if maxout {
        if prefix {
            report["through_contact"] = json!(through_contact);
            report["through_limit"] = json!(through_limit);
            report["unit_commands"] = unit_commands.into();
        }
        report["maxout"] = json!(true);
        report["opening_supply"] = json!({
            "due": book_due,
            "funded_slot": book_ready,
            "forecast": supply_opening.forecast_from,
        });
        report["purchases"] = purchases.into();
        report["mineral_ledger"] = json!(mineral_ledger);
        report["harvest"] = json!({
            "worker_loops": data.units.get(&race.worker_type()).map(|unit| unit.build_loops),
            "samples": harvest,
        });
        report["deferred"] = deferred.into();
    }
    if let Some(state) = rush {
        report["rush"] = json!(state);
        if state.plan_factory(race, use_gas) && !support_tech {
            report["rush"]["support_tech"] = json!(tech_stats);
        }
    }
    if let Some(trace) = books {
        let active_id = trace.active_id().to_owned();
        let initial_id = trace.initial_id().to_owned();
        let switches = trace.switches().to_vec();
        let has_trace = trace.has_trace();
        report["opening_id"] = json!(active_id);
        report["initial_opening_id"] = json!(initial_id);
        report["opening_switches"] = json!(switches);
        if has_trace {
            report["book_trace"] = trace.finish();
        }
        if play_book {
            report["play_book"] = json!(shadow_book.map_or(active_id.as_str(), |b| b.id.as_str()));
            report["book_release"] = json!(script.release);
        }
        if book_gas {
            report["book_gas"] = json!(true);
        }
    }
    if support_tech {
        report["support_tech"] = json!(tech_stats);
    }
    if observer
        .as_ref()
        .is_some_and(strategy::Predictor::has_potential)
    {
        report["potential_model"] = json!(true);
    }
    if trace_strategy && neural {
        report["expansion_plan"] = serde_json::Value::Array(expansion_log);
    }
    if trace_strategy {
        report["strategy"] = serde_json::Value::Array(strategy_rows);
    }
    if !guard_expansion && !chrono.casts.is_empty() {
        report["chrono_casts"] = json!(chrono.casts);
    }
    if guard_expansion {
        if pylon_only || natural_battery {
            report["support_supply_turn"] = json!(first_supply_at_expansion);
        }
        if natural_battery {
            report["battery_order"] = json!(battery_order);
        }
        if boost_pair {
            report["pair_casts"] = json!(chrono.casts);
        }
        report["first_pair_orders"] = json!(first_pair);
    }
    if finish_site {
        report["finish_site"] = json!(true);
        report["retained_frames"] = json!(retained_frames);
        report["first_retention"] = json!(first_retention);
    }
    if let Some(study) = study {
        report["study"] = json!(study);
    }
    Ok(report)
}

fn next_upgrade_project(
    chain: &mut [research::Project],
    world: &World,
    stats: &mut Stats,
    tier2_ready: bool,
    tier3_ready: bool,
) -> Option<(usize, research::Goal)> {
    for (idx, project) in chain.iter_mut().enumerate() {
        match project.observe(world, stats) {
            research::Status::Complete => continue,
            research::Status::Pending | research::Status::Started => return None,
            research::Status::Available => {
                let prereq_ok = match idx {
                    0 => true,
                    1 => tier2_ready,
                    _ => tier3_ready,
                };
                return prereq_ok.then_some((idx, project.goal));
            }
        }
    }
    None
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum UpgradeChainOrder {
    /// Alternate evenly (`+1 Wep, +1 Arm, +2 Wep, +2 Arm, ...`).
    Balanced,
    /// Prioritize armor at equal or lower tier (`+1 Arm, +1 Wep, +2 Arm, ...`).
    ArmorFirst,
    /// Finish weapons ahead of armor whenever prereqs are ready (`+1 -> +2 -> +3 Weapons`
    /// on 1 Forge; falls back to `+1 Armor` if Twilight is not ready; runs Weapons & Armor
    /// in parallel on 2 Forges).
    WeaponsFirst,
}

fn order_upgrade_chain_pair(
    wep: Option<(usize, research::Goal)>,
    arm: Option<(usize, research::Goal)>,
    order: UpgradeChainOrder,
) -> [Option<research::Goal>; 2] {
    match (wep, arm) {
        (Some((wi, wg)), Some((ai, ag))) => match order {
            UpgradeChainOrder::WeaponsFirst => [Some(wg), Some(ag)],
            UpgradeChainOrder::ArmorFirst => {
                if ai <= wi {
                    [Some(ag), Some(wg)]
                } else {
                    [Some(wg), Some(ag)]
                }
            }
            UpgradeChainOrder::Balanced => {
                if wi <= ai {
                    [Some(wg), Some(ag)]
                } else {
                    [Some(ag), Some(wg)]
                }
            }
        },
        (Some((_, wg)), None) => [Some(wg), None],
        (None, Some((_, ag))) => [Some(ag), None],
        (None, None) => [None, None],
    }
}

/// Apply `ready_facility_upgrade_prob` strictly to `Step::Study` (already-completed idle
/// upgrade facility), leaving `Step::Build` / `Step::Attach` at the raw model signal.
fn study_adjusted_prob(
    step: &research::Step,
    meta_active: bool,
    raw_p: f32,
    base_rate: f32,
    core_army_prob: f32,
    inactive_fallback: f32,
) -> f32 {
    if matches!(step, research::Step::Study(_, _)) {
        mothman::local::macro_meta::ready_facility_upgrade_prob(
            meta_active,
            raw_p,
            base_rate,
            core_army_prob,
            inactive_fallback,
        )
    } else if meta_active {
        raw_p
    } else {
        inactive_fallback
    }
}

#[allow(clippy::too_many_arguments)]
fn pick_upgrade_chain_step(
    weapons: &mut [research::Project],
    armor: &mut [research::Project],
    world: &World,
    data: &UnitData,
    stats: &mut Stats,
    tier2_ready: bool,
    tier3_ready: bool,
    investment: u32,
    order: UpgradeChainOrder,
) -> Option<research::Step> {
    let wep = next_upgrade_project(weapons, world, stats, tier2_ready, tier3_ready);
    let arm = next_upgrade_project(armor, world, stats, tier2_ready, tier3_ready);
    let ordered = order_upgrade_chain_pair(wep, arm, order);
    for goal in ordered.into_iter().flatten() {
        if let Some(step) = research::Step::observe_investment(goal, world, data, investment) {
            return Some(step);
        }
    }
    None
}

/// Pick the next available upgrade on an ALREADY-COMPLETED idle upgrade facility
/// (Terran Armory, Zerg Spire/GreaterSpire, Protoss CyberCore Air) without ever forcing
/// construction of a new facility solely for upgrades (#791).
#[allow(clippy::too_many_arguments)]
fn pick_ready_upgrade_chain_step(
    weapons: &mut [research::Project],
    armor: &mut [research::Project],
    world: &World,
    stats: &mut Stats,
    tier2_ready: bool,
    tier3_ready: bool,
    investment: u32,
    order: UpgradeChainOrder,
) -> Option<research::Step> {
    let wep = next_upgrade_project(weapons, world, stats, tier2_ready, tier3_ready);
    let arm = next_upgrade_project(armor, world, stats, tier2_ready, tier3_ready);
    let ordered = order_upgrade_chain_pair(wep, arm, order);
    for goal in ordered.into_iter().flatten() {
        if let Some(step) = research::Step::observe_ready_facility(goal, world, investment) {
            return Some(step);
        }
    }
    None
}

/// Whether a Queen is within 18 tiles of an active combat front or visible enemy combatant
/// (warranting a 75-energy Transfuse reserve rather than blocking distant home Hatchery injects).
fn queen_near_combat(
    world: &World,
    data: &UnitData,
    queen: &mothman::world::Unit,
    active_front_tags: &std::collections::BTreeSet<u64>,
) -> bool {
    const QUEEN_COMBAT_RADIUS: f32 = 18.0;
    if active_front_tags.iter().any(|t| {
        world
            .allies
            .get(t)
            .is_some_and(|a| (a.x - queen.x).hypot(a.y - queen.y) <= QUEEN_COMBAT_RADIUS)
    }) {
        return true;
    }
    world.enemies.values().any(|e| {
        e.health > 0.0
            && !e.hallucination
            && !world.dead_units.contains(&e.tag)
            && !mothman::perception::worker(e)
            && data
                .units
                .get(&e.kind)
                .is_some_and(|k| !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0))
            && (e.x - queen.x).hypot(e.y - queen.y) <= QUEEN_COMBAT_RADIUS
    })
}

fn terminal_clock_valid(tick: u32, expected: u32) -> bool {
    tick <= expected.saturating_add(4) && tick >= expected.saturating_sub(4)
}

/// Detect whether the current match is an arena tactical drill (unit-spawned skirmish) rather
/// than a normal ladder game starting from 12 workers and 50 minerals.
///
/// Must NEVER false-trigger when an early worker scout reaches the opponent's main at 0:20-0:31
/// (`#5259372` Random reveal at 22.9s / tick 512) or when an enemy worker scout arrives early.
fn detect_tactical_drill(world: &World, data: &UnitData, home: Option<(f32, f32)>) -> bool {
    if world.tick > 700 {
        return false;
    }
    if (world.tick > 0 && world.food_used == 0)
        || world.food_used > 22
        || world.minerals > 500
        || (world.tick <= 250 && world.minerals > 300)
        || world.vespene > 100
    {
        return true;
    }
    let is_combat_unit = |u: &mothman::world::Unit| -> bool {
        u.health > 0.0
            && !u.hallucination
            && !world.dead_units.contains(&u.tag)
            && !matches!(u.kind, 45 | 84 | 104 | 103 | 106 | 151)
            && data.units.get(&u.kind).is_some_and(|k| {
                !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0 || k.food_required > 0.0)
            })
    };
    if world.allies.values().any(is_combat_unit) || world.enemies.values().any(is_combat_unit) {
        return true;
    }
    // Worker-rush drills spawn 15+ enemy workers right beside our home hall before tick 500
    // (physically impossible on any ladder map before ~0:28).
    if world.tick <= 500
        && let Some((hx, hy)) = home
    {
        let close_enemies = world
            .enemies
            .values()
            .filter(|e| {
                e.health > 0.0
                    && !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && (e.x - hx).hypot(e.y - hy) <= 24.0
            })
            .count();
        if close_enemies >= 5 {
            return true;
        }
    }
    false
}

/// Compute `(prob, existing_eff, scale)` for Zerg Baneling morphing in the post-opening
/// soft-utility allocator. Preserves the anti-190-Baneling cap above 6 when ranged Roach/Hydra
/// backbone is depleted (`#430`), while allowing Ling/Bane openings with a completed Baneling
/// Nest (`#5259379`) to morph 4-6 Banelings even when `backbone_supply == 0`.
fn zerg_baneling_comp_params(
    nest_complete: bool,
    existing: f32,
    live_lings: usize,
    backbone_supply: f32,
    resolved_opponent: Option<mothman::transport::game::Sc2Race>,
    meta_active: bool,
    meta_bane_p: f32,
) -> (f32, f32, f32) {
    let base_p = if meta_active {
        meta_bane_p
    } else if resolved_opponent == Some(mothman::transport::game::Sc2Race::Terran) {
        0.45
    } else {
        0.20
    };
    if nest_complete && live_lings >= 4 && existing < 6.0 {
        let ling_scale = (live_lings as f32 / 4.0).clamp(2.0, 4.5);
        let scale = (backbone_supply / 6.0).max(ling_scale).clamp(2.0, 4.5);
        let floor_p = if resolved_opponent == Some(mothman::transport::game::Sc2Race::Terran) {
            0.68
        } else {
            0.52
        };
        return (base_p.max(floor_p), existing, scale);
    }
    let existing_eff = existing + 5.0 * (1.0 - (backbone_supply / 24.0).clamp(0.0, 1.0));
    let bane_scale = (backbone_supply / 6.0).clamp(1.2, 4.0);
    (base_p, existing_eff, bane_scale)
}

/// Pre-5:00 Terran Bunker auto-garrison for live ladder matches (`!is_tactical_drill`):
/// load nearby defending Marines into a completed Bunker with open cargo slots whenever
/// enemy combat units approach within 18 tiles (`TvX-ANTI-PROXY-BUNKER-TANK` / `TvP`).
fn propose_early_bunker_garrison(
    world: &World,
    data: &UnitData,
    slots: &[mothman::economy::ProductionSlot],
    transport_owned: &std::collections::BTreeSet<u64>,
    squad_owned: &std::collections::BTreeSet<u64>,
    external: &mut Vec<Candidate>,
) -> std::collections::BTreeSet<u64> {
    let mut loaded = std::collections::BTreeSet::new();
    let mut bunkers: Vec<&mothman::world::Unit> = world
        .allies
        .values()
        .filter(|b| {
            b.kind == 24
                && b.health > 0.0
                && b.progress >= 1.0
                && !b.hallucination
                && !world.dead_units.contains(&b.tag)
                && b.cargo_space_taken < b.cargo_space_max.max(4)
        })
        .collect();
    if bunkers.is_empty() {
        return loaded;
    }
    bunkers.sort_unstable_by_key(|b| b.tag);
    for bunker in bunkers {
        let enemy_near = world.enemies.values().any(|e| {
            e.health > 0.0
                && !e.hallucination
                && !world.dead_units.contains(&e.tag)
                && (e.x - bunker.x).hypot(e.y - bunker.y) <= 18.0
                && data.units.get(&e.kind).is_some_and(|k| !k.structure)
        });
        if !enemy_near {
            continue;
        }
        let free_slots = (bunker.cargo_space_max.max(4) - bunker.cargo_space_taken) as usize;
        let mut candidates: Vec<(f32, u64)> = world
            .allies
            .values()
            .filter(|m| {
                m.kind == 48
                    && m.health > 0.0
                    && m.progress >= 1.0
                    && !m.hallucination
                    && !world.dead_units.contains(&m.tag)
                    && !slots.iter().any(|s| s.producer.0 == m.tag)
                    && !transport_owned.contains(&m.tag)
                    && !squad_owned.contains(&m.tag)
                    && !loaded.contains(&m.tag)
                    && (m.x - bunker.x).hypot(m.y - bunker.y) <= 9.0
                    && m.orders.first().is_none_or(|o| !o.targets_unit(bunker.tag))
            })
            .map(|m| ((m.x - bunker.x).hypot(m.y - bunker.y), m.tag))
            .collect();
        candidates.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.1.cmp(&b.1)));
        let loaders: Vec<u64> = candidates
            .into_iter()
            .take(free_slots)
            .map(|(_, tag)| tag)
            .collect();
        if !loaders.is_empty() {
            loaded.extend(loaders.iter().copied());
            external.push(Candidate {
                source: SUPPORT,
                intent: mothman::arbitration::Intent::Routine,
                ability: 1, // Smart -> board Bunker
                tags: loaders,
                target: Target::Unit(bunker.tag),
                value: 2,
                events: std::num::NonZeroU32::MIN,
            });
        }
    }
    loaded
}

/// Map known `Sc2Race` to `ProCombat`'s race index (`0 = Terran, 1 = Protoss, 2 = Zerg`)
/// so `actor_feats[0..9]` 9-way matchup 1-hot never defaults to Terran when enemy race is known (#787).
fn sc2_race_to_pro_idx(race: mothman::transport::game::Sc2Race) -> Option<usize> {
    match race {
        mothman::transport::game::Sc2Race::Terran => Some(0),
        mothman::transport::game::Sc2Race::Protoss => Some(1),
        mothman::transport::game::Sc2Race::Zerg => Some(2),
        mothman::transport::game::Sc2Race::Random => None,
    }
}

/// Minimum tick (`3:30 = 4704L`) at which a `"pressure"` opening-book release may unlock
/// post-opening midgame macro once early production/tech is down (#786).
const PRESSURE_POST_OPENING_MIN_TICK: u32 = 4_704;

/// Whether the player has at least one non-hall early production or tech structure
/// (started or completed) so a `"pressure"` book release at >= 3:30 can cleanly unlock
/// post-opening macro (#786).
fn has_early_production_facility(world: &World, race: WorkerRace) -> bool {
    world.allies.values().any(|u| {
        u.health > 0.0
            && !u.hallucination
            && !world.dead_units.contains(&u.tag)
            && match race {
                WorkerRace::Terran => matches!(u.kind, 21 | 46 | 27 | 43 | 28 | 44),
                WorkerRace::Protoss => matches!(u.kind, 62 | 133 | 71 | 67 | 72),
                WorkerRace::Zerg => matches!(u.kind, 89 | 96 | 97 | 100 | 101),
            }
    })
}

/// Gate Protoss High Templar warping so un-morphed HT spam never drains 900-1500g and
/// starves Stalkers/Immortals/Colossi/Storm (#786):
/// - Without Psi Storm researched or in progress: cap un-morphed HTs at 2 (one Archon pair;
///   once those 2 merge into an Archon, count drops back to 0 and the next pair can warp).
/// - With Psi Storm researched or in progress: allow up to 6 active HTs.
fn protoss_high_templar_allowed(
    unmorphed_hts: u32,
    has_storm: bool,
    storm_in_progress: bool,
) -> bool {
    if has_storm || storm_in_progress {
        unmorphed_hts < 6
    } else {
        unmorphed_hts < 2
    }
}

/// Single source of truth for opening-to-midgame handoff across macro, ops, squads, and
/// transports (replaces duplicated `tick >= 6720` clock walls while keeping `openings48`
/// 48/48 zero-drift on Cheese, explicit books, drills, unresolved Random, `"anti_handoff"`,
/// and `< 3:30` `"pressure"` skirmishes; unlocks `"pressure"` macro cleanly once
/// `tick >= 4704` (3:30) and early production is down, #660/#786).
fn is_post_opening(
    tick: u32,
    auto_pro_book: bool,
    resolved_opponent: bool,
    book_release: Option<(u32, &'static str)>,
    has_early_prod: bool,
) -> bool {
    let clean_handoff = auto_pro_book
        && resolved_opponent
        && matches!(book_release, Some((_, "past_opening" | "handoff")));
    let pressure_handoff = auto_pro_book
        && resolved_opponent
        && has_early_prod
        && tick >= PRESSURE_POST_OPENING_MIN_TICK
        && matches!(book_release, Some((_, "pressure")));
    clean_handoff || pressure_handoff || tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK
}

/// Compute Protoss Oracle production probability for the unified soft-utility allocator (#764).
/// Preserves early 1-3 Oracle scout/harass/Stasis Ward value (`tick < 10_752` and `< 3` Oracles
/// ordered), while stopping endless late-game Oracle rebuilds off `cloak_or_burrow_prob`,
/// `intel_recon`, or low baseline `comp_oracle_prob` once friendly Observers exist or past the
/// early harass window when Stargate is not a multi-Stargate air commitment.
#[allow(clippy::too_many_arguments)]
fn protoss_oracle_comp_prob(
    tick: u32,
    has_stargate: bool,
    stargate_count: usize,
    has_robo: bool,
    live_observers: usize,
    oracles_ordered: u32,
    meta_active: bool,
    comp_oracle_prob: f32,
    intel_recon_prob: f32,
    cloak_or_burrow_prob: f32,
) -> f32 {
    let multi_stargate = stargate_count >= 2;
    if !has_stargate && comp_oracle_prob < 0.45 {
        return 0.0;
    }
    if !meta_active {
        return if has_stargate && oracles_ordered < 2 {
            0.45
        } else {
            0.0
        };
    }
    let early_harass = tick < 10_752 && oracles_ordered < 3;
    let strong_oracle_comp = comp_oracle_prob >= 0.45 && oracles_ordered < 4;
    let comp_p = if early_harass || multi_stargate || strong_oracle_comp {
        comp_oracle_prob
    } else {
        0.0
    };
    let recon_p = if early_harass || multi_stargate {
        intel_recon_prob * 0.80
    } else {
        0.0
    };
    let cloak_p = if has_stargate
        && live_observers == 0
        && (!has_robo || oracles_ordered < 2)
        && oracles_ordered < 3
    {
        cloak_or_burrow_prob * 0.70
    } else {
        0.0
    };
    comp_p.max(recon_p).max(cloak_p)
}

/// Opt-in post-opening playstyle tilts for the 16-bot Rust AI Arena fleet (`--macro-greed` and
/// `--timing-attack`). Strictly a zero-drift NO-OP when both flags are false or before
/// `post_opening` (book handoff or 5:00 backstop), preserving bit-exact `Standard` and
/// `Cheese (--rush-goal)` play and certified openings (#660).
#[allow(clippy::too_many_arguments)]
fn apply_playstyle_tilt(
    tick: u32,
    post_opening: bool,
    race: WorkerRace,
    threatened: bool,
    macro_greed: bool,
    timing_attack: bool,
    meta_adv: &mut mothman::local::macro_meta::MacroMetaAdvice,
    ops_directives: &mut operations::squads::OpsDirectives,
) {
    use mothman::local::macro_meta as mm;
    if (!macro_greed && !timing_attack) || !post_opening {
        return;
    }
    if macro_greed {
        meta_adv.intent_probs[mm::INTENT_EXPAND] =
            (meta_adv.intent_probs[mm::INTENT_EXPAND] + 0.10).min(1.0);
        meta_adv.intent_probs[mm::INTENT_TECH_UPG] =
            (meta_adv.intent_probs[mm::INTENT_TECH_UPG] + 0.10).min(1.0);
        meta_adv.endgame_probs[mm::EG_REMAX_INFRA] =
            (meta_adv.endgame_probs[mm::EG_REMAX_INFRA] + 0.10).min(1.0);
        meta_adv.want_remax_infra |= meta_adv.endgame_probs[mm::EG_REMAX_INFRA] >= 0.40;
        if !threatened {
            meta_adv.tech_priority = true;
            for idx in [
                mm::RES_CORE_UNIT,
                mm::RES_ATK_ARM_1,
                mm::RES_ATK_ARM_2_3,
                mm::RES_SPLASH_TECH,
                mm::RES_HIVE_T3_TECH,
            ] {
                meta_adv.research_probs[idx] = (meta_adv.research_probs[idx] + 0.08).min(1.0);
            }
        }
        if meta_adv.has_eco_targets {
            meta_adv.eco_targets[mm::ECO_ACTIVE_BASES] =
                (meta_adv.eco_targets[mm::ECO_ACTIVE_BASES] * 1.12).min(1.0);
            meta_adv.eco_targets[mm::ECO_WORKERS] =
                (meta_adv.eco_targets[mm::ECO_WORKERS] * 1.12).min(0.90);
            meta_adv.eco_targets[mm::ECO_ACTIVE_GAS] =
                (meta_adv.eco_targets[mm::ECO_ACTIVE_GAS] * 1.12).min(1.0);
            ops_directives.learned_worker_target =
                Some((meta_adv.eco_targets[mm::ECO_WORKERS] * 100.0).round() as u32);
        }
    } else if timing_attack {
        // Pure pro 2-base timing attack across all 3 races (5:30-7:30 push window):
        // Zerg 2-base Roach/Ravager/Ling-Bane, Terran 2-base Stim/Tank/Medivac/Lib,
        // Protoss 2-base Blink/Immortal/Prism/Oracle. Focus on one unified main-army push
        // rather than splintering into runbys/flanks (#648).
        meta_adv.intent_probs[mm::INTENT_TIMING_PUSH] =
            (meta_adv.intent_probs[mm::INTENT_TIMING_PUSH] + 0.15).min(1.0);
        // Force army-first posture through the sharp 2-base push window (<= 7:30 = 10080L),
        // then let MacroMeta's calibrated posture govern the 3rd/4th-base transition (#786).
        if tick < TIMING_ATTACK_HOLD_THIRD_UNTIL + 1_344 {
            meta_adv.prefer_army = true;
        }
        ops_directives.p_main_push = (ops_directives.p_main_push + 0.15).min(1.0);
        meta_adv.research_probs[mm::RES_CORE_UNIT] =
            (meta_adv.research_probs[mm::RES_CORE_UNIT] + 0.12).min(1.0);
        match race {
            WorkerRace::Zerg => {
                meta_adv.comp_probs[mm::COMP_BANELING] =
                    (meta_adv.comp_probs[mm::COMP_BANELING] + 0.10).min(1.0);
            }
            WorkerRace::Terran => {
                meta_adv.comp_probs[mm::COMP_LIBERATOR] =
                    (meta_adv.comp_probs[mm::COMP_LIBERATOR] + 0.10).min(1.0);
                meta_adv.comp_probs[mm::COMP_WIDOW_MINE] =
                    (meta_adv.comp_probs[mm::COMP_WIDOW_MINE] + 0.08).min(1.0);
            }
            WorkerRace::Protoss => {
                meta_adv.comp_probs[mm::COMP_WARP_PRISM] =
                    (meta_adv.comp_probs[mm::COMP_WARP_PRISM] + 0.12).min(1.0);
                meta_adv.comp_probs[mm::COMP_ORACLE] =
                    (meta_adv.comp_probs[mm::COMP_ORACLE] + 0.08).min(1.0);
            }
        }
        // Align Timing eco throttle with `TIMING_ATTACK_HOLD_THIRD_UNTIL` (6:30 = 8736L)
        // so 2-base Timing transitions cleanly into a 3rd base and worker growth right after
        // the push launches instead of deadlocking at 2 bases / 38 workers until 8:33 (#786).
        let timing_eco_end = TIMING_ATTACK_HOLD_THIRD_UNTIL;
        if tick < timing_eco_end && meta_adv.has_eco_targets {
            meta_adv.eco_targets[mm::ECO_ACTIVE_BASES] =
                (meta_adv.eco_targets[mm::ECO_ACTIVE_BASES] * 0.88).max(0.25);
            meta_adv.eco_targets[mm::ECO_WORKERS] =
                (meta_adv.eco_targets[mm::ECO_WORKERS] * 0.90).max(0.40);
            ops_directives.learned_worker_target =
                Some((meta_adv.eco_targets[mm::ECO_WORKERS] * 100.0).round() as u32);
        }
    }
}

const RECON_OVERSEER_REPLACE_COOLDOWN_LOOPS: u32 = 2016; // ~90s at Faster

/// Track live Zerg Overseer count and impose a ~90s non-emergency replace cooldown whenever a
/// recon Overseer dies without live enemy cloak/burrow observed (fixes e05 16-Overseer feed).
fn update_recon_overseer_cooldown(
    tick: u32,
    live_overseers: usize,
    prev_live_overseers: &mut usize,
    cooldown_until: &mut u32,
    seen_cloak_burrow: bool,
) {
    if live_overseers < *prev_live_overseers && !seen_cloak_burrow {
        *cooldown_until =
            (*cooldown_until).max(tick.saturating_add(RECON_OVERSEER_REPLACE_COOLDOWN_LOOPS));
    }
    *prev_live_overseers = live_overseers;
}

/// Compute a safe homeward AA-peel destination for a mobile detector (Raven/Observer/Overseer)
/// whenever visible enemy anti-air enters danger margin (`air_range + 3.5t`, min `10.5t`) or
/// hits the detector while within `14.0t`. Returns `None` when clear of AA danger.
fn detector_aa_retreat_point(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    det: &mothman::world::Unit,
    home_pt: Option<(f32, f32)>,
) -> Option<(f32, f32)> {
    let max_v = (det.health_max + det.shield_max).max(1.0);
    let wounded = (det.health + det.shield) < max_v * 0.90;
    let mut sx = 0.0_f32;
    let mut sy = 0.0_f32;
    let mut count = 0usize;
    for e in world.enemies.values() {
        if e.health <= 0.0
            || e.hallucination
            || world.dead_units.contains(&e.tag)
            || !mothman::perception::enemy_visible(world, e)
        {
            continue;
        }
        let Some(k) = data.units.get(&e.kind) else {
            continue;
        };
        if k.air_range <= 0.0 {
            continue;
        }
        let d = (e.x - det.x).hypot(e.y - det.y);
        let danger_r = (k.air_range + det.radius + e.radius + 3.5).max(10.5);
        if d <= danger_r || (wounded && d <= 14.0) {
            sx += e.x;
            sy += e.y;
            count += 1;
        }
    }
    if count == 0 {
        return None;
    }
    let cx = sx / count as f32;
    let cy = sy / count as f32;
    let mut dx = det.x - cx;
    let mut dy = det.y - cy;
    let dlen = dx.hypot(dy);
    if dlen > 0.05 {
        dx /= dlen;
        dy /= dlen;
    } else {
        dx = 1.0;
        dy = 0.0;
    }
    if let Some((hx, hy)) = home_pt {
        let hdx = hx - det.x;
        let hdy = hy - det.y;
        let hlen = hdx.hypot(hdy);
        if hlen > 1.0 {
            dx = dx * 0.65 + (hdx / hlen) * 0.35;
            dy = dy * 0.65 + (hdy / hlen) * 0.35;
            let nlen = dx.hypot(dy).max(0.05);
            dx /= nlen;
            dy /= nlen;
        }
    }
    let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
    let x_min = (lo_x as f32 + 1.5).min(hi_x as f32 - 1.5);
    let x_max = (hi_x as f32 - 1.5).max(x_min);
    let y_min = (lo_y as f32 + 1.5).min(hi_y as f32 - 1.5);
    let y_max = (hi_y as f32 - 1.5).max(y_min);
    Some((
        (det.x + dx * 7.0).clamp(x_min, x_max),
        (det.y + dy * 7.0).clamp(y_min, y_max),
    ))
}

/// Compute an AA-safe detection-edge standoff point (`8.0..9.8t`, strictly inside `11.0t`
/// detector sight radius) around `hidden_pt`, biased toward `friendly_anchor` / `home_pt`.
/// Returns `None` if visible enemy AA covers the entire `10.0t` disk around `hidden_pt`
/// so callers peel away alive instead of diving inside AA kill range (#728).
fn detector_hidden_standoff_point(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    det: &mothman::world::Unit,
    hidden_pt: (f32, f32),
    friendly_anchor: Option<(f32, f32)>,
    home_pt: Option<(f32, f32)>,
) -> Option<(f32, f32)> {
    let enemy_aa: Vec<((f32, f32), f32)> = world
        .enemies
        .values()
        .filter(|e| {
            e.health > 0.0
                && !e.hallucination
                && !world.dead_units.contains(&e.tag)
                && mothman::perception::enemy_visible(world, e)
        })
        .filter_map(|e| {
            let k = data.units.get(&e.kind)?;
            (k.air_range > 0.0).then(|| {
                (
                    (e.x, e.y),
                    (k.air_range + det.radius + e.radius + 1.5).max(7.5),
                )
            })
        })
        .collect();
    let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
    let x_min = (lo_x as f32 + 1.5).min(hi_x as f32 - 1.5);
    let x_max = (hi_x as f32 - 1.5).max(x_min);
    let y_min = (lo_y as f32 + 1.5).min(hi_y as f32 - 1.5);
    let y_max = (hi_y as f32 - 1.5).max(y_min);
    let clamp_pt =
        |(x, y): (f32, f32)| -> (f32, f32) { (x.clamp(x_min, x_max), y.clamp(y_min, y_max)) };

    let anchor = friendly_anchor.or(home_pt).unwrap_or((det.x, det.y));
    let adx = anchor.0 - hidden_pt.0;
    let ady = anchor.1 - hidden_pt.1;
    let base_angle = if adx.hypot(ady) > 0.5 {
        ady.atan2(adx)
    } else {
        (det.y - hidden_pt.1).atan2(det.x - hidden_pt.0)
    };

    if enemy_aa.is_empty() {
        return Some(clamp_pt((
            hidden_pt.0 + base_angle.cos() * 8.0,
            hidden_pt.1 + base_angle.sin() * 8.0,
        )));
    }

    let min_margin = |pt: (f32, f32)| -> f32 {
        enemy_aa
            .iter()
            .map(|&(aa, req_r)| (pt.0 - aa.0).hypot(pt.1 - aa.1) - req_r)
            .fold(f32::INFINITY, f32::min)
    };
    const ANGLES: [f32; 12] = [
        0.0,
        std::f32::consts::FRAC_PI_6,
        -std::f32::consts::FRAC_PI_6,
        std::f32::consts::FRAC_PI_3,
        -std::f32::consts::FRAC_PI_3,
        std::f32::consts::FRAC_PI_2,
        -std::f32::consts::FRAC_PI_2,
        2.0 * std::f32::consts::FRAC_PI_3,
        -2.0 * std::f32::consts::FRAC_PI_3,
        5.0 * std::f32::consts::FRAC_PI_6,
        -5.0 * std::f32::consts::FRAC_PI_6,
        std::f32::consts::PI,
    ];
    let mut best: Option<((f32, f32), f32)> = None;
    for r in [8.0_f32, 9.0, 9.8] {
        for off in ANGLES {
            let ang = base_angle + off;
            let cand = clamp_pt((hidden_pt.0 + ang.cos() * r, hidden_pt.1 + ang.sin() * r));
            if (cand.0 - hidden_pt.0).hypot(cand.1 - hidden_pt.1) > 10.2 {
                continue;
            }
            if min_margin(cand) >= 0.25 {
                let cost = (cand.0 - det.x).hypot(cand.1 - det.y) + (r - 8.0) * 0.5 + off.abs();
                if best.is_none_or(|(_, bc)| cost < bc) {
                    best = Some((cand, cost));
                }
            }
        }
    }
    best.map(|(pt, _)| pt)
}

/// Gate specialist Terran upgrades on real unit commitments and TechLab ordering so
/// Concussive Shells never jumps ahead of Combat Shield or fires on 1-2 Marauders, Ghost
/// Cloaking never researches for 0-1 Ghosts, and Drilling Claws requires >= 3 Mines.
fn terran_special_upgrade_eligible(
    upgrade_id: u32,
    marauder_count: usize,
    combat_shield_done_or_started: bool,
    ghost_total: u32,
    has_ghost_acad: bool,
    has_armory: bool,
    mine_total: u32,
) -> bool {
    match upgrade_id {
        research::CONCUSSIVE_SHELLS => combat_shield_done_or_started && marauder_count >= 3,
        research::PERSONAL_CLOAKING => has_ghost_acad && ghost_total >= 2,
        research::DRILLING_CLAWS => has_armory && mine_total >= 3,
        _ => false,
    }
}

/// Gate Terran ready-facility-only Base75689 upgrades strictly on existing beneficiary
/// commitments and timing prerequisites (never constructs a facility solely for upgrades,
/// and never lets Engineering Bay luxury turret/armor upgrades starve Bio +3/+3).
#[allow(clippy::too_many_arguments)]
fn terran_ready_facility_upgrade_eligible(
    upgrade_id: u32,
    tick: u32,
    banshee_total: u32,
    liberator_total: u32,
    has_fusion_core: bool,
    hellion_total: u32,
    infantry_3_3_done: bool,
    bio_count: f32,
) -> bool {
    match upgrade_id {
        research::BANSHEE_CLOAK => banshee_total >= 1,
        research::LIBERATOR_AG_RANGE => has_fusion_core && liberator_total >= 2,
        research::HIGH_CAPACITY_BARRELS => hellion_total >= 4,
        research::HI_SEC_AUTO_TRACKING | research::TERRAN_BUILDING_ARMOR => {
            tick >= 13_440 && (infantry_3_3_done || bio_count < 8.0)
        }
        _ => false,
    }
}

/// Count weapon-scaling Protoss combat air units (Phoenix 78, VoidRay 80, Carrier 79,
/// Tempest 496, Mothership 10 plus Stargate training orders), strictly EXCLUDING Oracles (495)
/// whose Pulsar Beam is a spell that gains 0 damage from Air Weapons.
fn protoss_air_weapon_investment(world: &World, data: &UnitData) -> (u32, u32) {
    let mut air_cnt = 0u32;
    let mut air_invest = 0u32;
    let ability_is = |ab: u32, kind: u32| data.units.get(&kind).is_some_and(|t| t.ability == ab);
    for u in world
        .allies
        .values()
        .filter(|u| u.health > 0. && !u.hallucination && !world.dead_units.contains(&u.tag))
    {
        if let Some(val) = mothman::local::macro_meta::protoss_air_weapon_unit_value(u.kind) {
            air_cnt += 1;
            air_invest += val;
        } else if u.kind == 67 {
            for o in &u.orders {
                for kind in [78u32, 80, 79, 496] {
                    if ability_is(o.ability, kind)
                        && let Some(val) =
                            mothman::local::macro_meta::protoss_air_weapon_unit_value(kind)
                    {
                        air_cnt += 1;
                        air_invest += val;
                        break;
                    }
                }
            }
        }
    }
    (air_cnt, air_invest)
}

use mothman::local::macro_meta::{protoss_air_upgrade_raw_prob, protoss_gravitic_drive_eligible};

/// Gate Protoss ready-facility-only Base75689 upgrades strictly on completed facilities
/// and live/in-flight beneficiary unit commitments.
#[allow(clippy::too_many_arguments)]
fn protoss_ready_facility_upgrade_eligible(
    upgrade_id: u32,
    has_robo_bay: bool,
    has_dark_shrine: bool,
    has_fleet_beacon: bool,
    warp_prism_total: u32,
    dt_total: u32,
    phoenix_total: u32,
    tempest_total: u32,
) -> bool {
    match upgrade_id {
        research::GRAVITIC_DRIVE => has_robo_bay && warp_prism_total >= 1,
        research::DARK_TEMPLAR_BLINK => has_dark_shrine && dt_total >= 2,
        research::PHOENIX_RANGE => has_fleet_beacon && phoenix_total >= 2,
        research::TEMPEST_GROUND_ATTACK => has_fleet_beacon && tempest_total >= 2,
        _ => false,
    }
}

/// Gate Zerg ready-facility-only Base75689 upgrades strictly on completed facility and
/// live/in-egg beneficiary unit commitments.
fn zerg_ready_facility_upgrade_eligible(
    upgrade_id: u32,
    has_infestation_pit: bool,
    infestor_total: u32,
) -> bool {
    match upgrade_id {
        research::NEURAL_PARASITE => has_infestation_pit && infestor_total >= 1,
        _ => false,
    }
}

/// Count live friendly units of `unit_kinds` plus in-flight production/egg/warp orders on
/// `producer_kinds` matching any `train_kinds` ability or optional `warp_ability`.
fn count_units_or_training(
    world: &World,
    data: &UnitData,
    unit_kinds: &[u32],
    producer_kinds: &[u32],
    train_kinds: &[u32],
    warp_ability: Option<u32>,
) -> u32 {
    world
        .allies
        .values()
        .filter(|u| u.health > 0. && !u.hallucination && !world.dead_units.contains(&u.tag))
        .map(|u| {
            if unit_kinds.contains(&u.kind) {
                1u32
            } else if producer_kinds.contains(&u.kind) {
                u.orders
                    .iter()
                    .filter(|o| {
                        warp_ability.is_some_and(|w| o.ability == w)
                            || train_kinds.iter().any(|tk| {
                                data.units
                                    .get(tk)
                                    .is_some_and(|ut| ut.ability != 0 && o.ability == ut.ability)
                            })
                    })
                    .count() as u32
            } else {
                0u32
            }
        })
        .sum()
}

/// Scale Terran Barracks Tech Lab counts to support Marauder ratios vs armored/Protoss
/// armies instead of capping at 2 Tech Labs across 8+ Barracks. When `MacroMeta v10` provides
/// `learned_reactor_share` (`eco[7]`), caps Tech Labs directly from the learned Reactor/TechLab split.
fn terran_rax_lab_plan(
    rax_total: usize,
    rax_labs: usize,
    opponent: Option<mothman::transport::game::Sc2Race>,
    enemy_armored_ground: usize,
    meta_p: f32,
    learned_reactor_share: Option<f32>,
) -> Option<(f32, f32)> {
    let armored_bias =
        opponent == Some(mothman::transport::game::Sc2Race::Protoss) || enemy_armored_ground >= 2;
    let cap = if let Some(r_share) = learned_reactor_share {
        let lab_share = (1.0 - r_share.clamp(0.0, 1.0)).clamp(0.15, 0.75);
        ((rax_total as f32 * lab_share).round() as usize)
            .clamp(1, rax_total.saturating_sub(1).max(1))
    } else if armored_bias {
        (rax_total / 2).clamp(2, 4)
    } else {
        (rax_total / 3).clamp(2, 3)
    };
    if rax_total < 2 || rax_labs >= cap {
        return None;
    }
    let p = if armored_bias {
        meta_p.max(0.76)
    } else {
        meta_p.max(0.56)
    };
    let scale = if armored_bias { 2.5 } else { 1.5 };
    Some((p, scale))
}

/// Model-driven Barracks Reactor attachment plan (zero hardcoded matchup branches):
/// splits total Barracks cleanly between Tech Labs and Reactors. Uses `MacroMeta v10`'s
/// learned `target_terran_rax_reactor_share` (`eco[7]`) directly when present, falling back
/// bit-identically to the v9 `COMP_MARAUDER` split on `schema <= 9`.
fn terran_rax_reactor_plan(
    rax_total: usize,
    rax_labs: usize,
    rax_reactors: usize,
    comp_marauder_p: f32,
    meta_prod_p: f32,
    core_army_prob: f32,
    learned_reactor_share: Option<f32>,
) -> Option<(f32, f32)> {
    let rax_bare = rax_total.saturating_sub(rax_labs.saturating_add(rax_reactors));
    if rax_total < 2 || rax_bare == 0 {
        return None;
    }
    let lab_share = if let Some(r_share) = learned_reactor_share {
        (1.0 - r_share.clamp(0.0, 1.0)).clamp(0.15, 0.75)
    } else {
        (0.25 + 0.35 * comp_marauder_p.clamp(0.0, 1.0)).clamp(0.25, 0.60)
    };
    let desired_labs =
        ((rax_total as f32 * lab_share).round() as usize).clamp(1, rax_total.saturating_sub(1));
    let missing_labs = desired_labs.saturating_sub(rax_labs);
    let target_reactors = rax_total.saturating_sub(desired_labs);
    if rax_reactors >= target_reactors {
        return None;
    }
    // Always protect Tech Lab #1 when only one bare Barracks is open, and let missing
    // Tech Labs attach before consuming the final bare slot with a Reactor.
    if (rax_labs == 0 && rax_bare <= 1) || rax_bare <= missing_labs {
        return None;
    }
    let missing_frac = (rax_bare as f32 / rax_total as f32).clamp(0.0, 1.0);
    let base_p = meta_prod_p.max(core_army_prob).clamp(0.0, 1.0);
    let p = (base_p + 0.22 + 0.10 * missing_frac).clamp(0.55, 0.98);
    Some((p, 1.0))
}

/// Model-driven Factory/Starport Reactor plan gated strictly on `MacroMeta v10`'s learned
/// `target_terran_fac_sp_reactor_share` (`eco[8]`), always preserving at least one Tech Lab
/// across Factory/Starport so Siege Tank / Raven production is never locked out.
fn terran_fac_sp_reactor_plan(
    fsp_total: usize,
    fsp_labs: usize,
    fsp_reactors: usize,
    learned_reactor_share: f32,
    meta_prod_p: f32,
    core_army_prob: f32,
) -> Option<(f32, f32)> {
    let fsp_bare = fsp_total.saturating_sub(fsp_labs.saturating_add(fsp_reactors));
    if fsp_total < 2 || fsp_bare == 0 {
        return None;
    }
    let r_share = learned_reactor_share.clamp(0.0, 1.0);
    let target_reactors =
        ((fsp_total as f32 * r_share).round() as usize).min(fsp_total.saturating_sub(1));
    if target_reactors == 0 || fsp_reactors >= target_reactors {
        return None;
    }
    let desired_labs = fsp_total.saturating_sub(target_reactors).max(1);
    let missing_labs = desired_labs.saturating_sub(fsp_labs);
    if (fsp_labs == 0 && fsp_bare <= 1) || fsp_bare <= missing_labs {
        return None;
    }
    let missing_frac = (fsp_bare as f32 / fsp_total as f32).clamp(0.0, 1.0);
    let base_p = meta_prod_p.max(core_army_prob).clamp(0.0, 1.0);
    let p = (base_p + 0.16 + 0.08 * missing_frac).clamp(0.50, 0.94);
    Some((p, 1.0))
}

/// Viking air-control probability & diminishing-returns scale driven by observed enemy air
/// (including recent memory so fogged Liberators/Vikings stay countered) and MacroMeta AA.
fn terran_viking_comp_params(
    tick: u32,
    opponent: Option<mothman::transport::game::Sc2Race>,
    eff_enemy_air: usize,
    meta_aa: f32,
) -> (f32, f32) {
    if eff_enemy_air > 0 {
        (
            meta_aa.max(0.90),
            (eff_enemy_air as f32 * 1.1).clamp(2.0, 8.0),
        )
    } else if meta_aa >= 0.38 {
        (meta_aa.max(0.62), 2.0)
    } else if opponent == Some(mothman::transport::game::Sc2Race::Terran) && tick >= 8064 {
        (0.62, 2.0)
    } else {
        (0.0, 1.0)
    }
}

/// Liberator composition probability & scale from MacroMeta weights and mid/late TvT siege control.
fn terran_liberator_comp_params(
    tick: u32,
    opponent: Option<mothman::transport::game::Sc2Race>,
    meta_active: bool,
    comp_lib: f32,
    eg_starve: f32,
    eg_switch: f32,
) -> (f32, f32) {
    let base = if meta_active {
        comp_lib.max(eg_starve.max(eg_switch * 0.85) * 0.65)
    } else {
        0.35
    };
    if opponent == Some(mothman::transport::game::Sc2Race::Terran) && tick >= 8064 {
        (base.max(0.64), 2.5)
    } else if comp_lib >= 0.35 {
        (base.max(0.62), 2.5)
    } else {
        (base, 1.8)
    }
}

/// Raven utility/detection probability & scale (1-2 Ravens for Interference Matrix & vision,
/// plus 1 proactive TvZ Raven by 8:00 or upon scouting Hydra Den/Lurker Den/Hive, #670).
#[allow(clippy::too_many_arguments)]
fn terran_raven_comp_params(
    tick: u32,
    opponent: Option<mothman::transport::game::Sc2Race>,
    detect_alert: bool,
    enemy_zerg_lurker_tech: bool,
    existing_ravens: u32,
    meta_active: bool,
    comp_raven: f32,
    intel_raven: f32,
) -> (f32, f32, bool) {
    let base = if meta_active {
        comp_raven.max(intel_raven * 0.80)
    } else {
        0.0
    };
    if detect_alert {
        (base.max(0.95), 1.0, true)
    } else if opponent == Some(mothman::transport::game::Sc2Race::Terran) && tick >= 7392 {
        (base.max(0.72), 1.0, true)
    } else if opponent == Some(mothman::transport::game::Sc2Race::Zerg)
        && existing_ravens == 0
        && (tick >= 10752 || enemy_zerg_lurker_tech)
    {
        (base.max(0.78), 1.0, true)
    } else if base >= 0.25 {
        (base.max(0.60), 1.0, false)
    } else {
        (0.0, 1.0, false)
    }
}

/// Protoss post-5:00 defensive Shield Battery probability at natural/3rd (never starved to 0
/// by high mineral-surplus scaling, while avoiding calm multi-battery overspend).
fn protoss_shield_battery_prob(
    threatened: bool,
    meta_active: bool,
    eg_static_anchor: f32,
    intent_army_def: f32,
) -> f32 {
    if threatened {
        0.85
    } else if meta_active {
        eg_static_anchor.max(intent_army_def * 0.85).max(0.62)
    } else {
        0.62
    }
}

/// Cap Protoss Shield Batteries to 1/base (total cap 3; 2/base only under active threat on <= 2
/// bases), skip extra calm Batteries before 4 Gateways (#628), and cap under-threat rebuilds
/// in a 90s rolling window so Protoss never burns 600m rebuilding 6 Batteries on 3 Gates (#670).
fn protoss_shield_battery_plan(
    tick: u32,
    threatened: bool,
    base_count: usize,
    gate_count: usize,
    bat_cnt: f32,
    battery_order_ticks: &[u32],
) -> Option<(u32, u32, f32)> {
    if !threatened && bat_cnt >= 1.0 && gate_count < 4 {
        return None;
    }
    let recent_90s = battery_order_ticks
        .iter()
        .filter(|&&t| tick.saturating_sub(t) <= 2016)
        .count();
    let since_last = battery_order_ticks
        .last()
        .map_or(u32::MAX, |&t| tick.saturating_sub(t));
    if gate_count < 4 {
        if recent_90s >= 2 || (bat_cnt >= 1.0 && since_last < 672) {
            return None;
        }
    } else if recent_90s >= 3 || (bat_cnt >= 1.0 && since_last < 336) {
        return None;
    }
    let per_base = if threatened && base_count <= 2 && !(gate_count < 4 && recent_90s >= 1) {
        2
    } else {
        1
    };
    Some((per_base, 3, 1.5))
}

/// Protoss Colossus utility parameters: eliminates dead `> 0.0` sigmoid fallback and guarantees
/// Colossi #1-#3 outscore `core_army_prob` once Robotics Bay is complete (except vs pure air).
#[allow(clippy::too_many_arguments)]
fn protoss_colossus_comp_params(
    has_robo_bay: bool,
    existing: f32,
    enemy_pure_air: bool,
    core_army_prob: f32,
    meta_active: bool,
    comp_colossus: f32,
    res_splash: f32,
    intent_tech: f32,
) -> (f32, f32) {
    if enemy_pure_air {
        return (comp_colossus.min(0.35), 2.0);
    }
    let base_p = if meta_active {
        comp_colossus
            .max(res_splash)
            .max(intent_tech * 0.85)
            .max(0.72)
    } else {
        0.72
    };
    if has_robo_bay && existing < 3.0 {
        let commit_p = base_p.max(0.82).max((core_army_prob + 0.22).min(0.95));
        (commit_p, 5.0)
    } else {
        (base_p, 2.5)
    }
}

/// 50s TTL for blocked expansion pads so cross-map detectors have time to arrive (#701).
const BLOCKED_EXPANSION_PAD_TTL: u32 = 1120;

fn record_blocked_expansion_pad(pads: &mut Vec<((f32, f32), u32)>, pad: (f32, f32), tick: u32) {
    if let Some(existing) = pads
        .iter_mut()
        .find(|&&mut ((bx, by), _)| (bx - pad.0).hypot(by - pad.1) <= 6.0)
    {
        existing.1 = tick;
    } else {
        pads.push((pad, tick));
        if pads.len() > 4 {
            pads.remove(0);
        }
    }
}

fn retain_blocked_expansion_pads(
    pads: &mut Vec<((f32, f32), u32)>,
    world: &World,
    race: WorkerRace,
) {
    pads.retain(|&((px, py), ts)| {
        if world.tick.saturating_sub(ts) > BLOCKED_EXPANSION_PAD_TTL {
            return false;
        }
        let visible_now = world.visibility(px, py) == Some(2);
        let detected_now = world.effects.iter().any(|ef| {
            ef.id == 6
                && ef.alliance == 1
                && ef
                    .positions
                    .iter()
                    .any(|&(sx, sy)| (sx - px).hypot(sy - py) <= 10.5)
        }) || world.allies.values().any(|a| {
            matches!(a.kind, 23 | 56 | 66 | 82 | 99 | 129 | 1911 | 1912)
                && a.health > 0.0
                && a.progress >= 1.0
                && !a.hallucination
                && !world.dead_units.contains(&a.tag)
                && (a.x - px).hypot(a.y - py) <= 10.5
        });
        let enemy_still_here = world
            .enemies
            .values()
            .chain(world.hidden_enemies.values())
            .any(|e| {
                !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && (e.x - px).hypot(e.y - py) <= 6.5
            });
        let enemy_creep_here = race != WorkerRace::Zerg && world.on_creep(px, py);
        !(visible_now && detected_now && !enemy_still_here && !enemy_creep_here)
    });
}

/// For Terran/Protoss blocked by enemy creep, direct detector and clearers toward the visible
/// Creep Tumor or the creep edge/source side instead of hovering only over an empty 5x5 center (#701).
fn blocked_pad_clear_target(
    world: &World,
    race: WorkerRace,
    pad: (f32, f32),
    home: Option<(f32, f32)>,
) -> (f32, f32) {
    if race == WorkerRace::Zerg || !world.on_creep(pad.0, pad.1) {
        return pad;
    }
    if let Some(tumor) = world
        .enemies
        .values()
        .chain(world.hidden_enemies.values())
        .filter(|e| {
            matches!(e.kind, 87 | 137 | 138)
                && !e.hallucination
                && !world.dead_units.contains(&e.tag)
                && (e.x - pad.0).hypot(e.y - pad.1) <= 14.0
        })
        .min_by(|a, b| {
            (a.x - pad.0)
                .hypot(a.y - pad.1)
                .total_cmp(&(b.x - pad.0).hypot(b.y - pad.1))
                .then(a.tag.cmp(&b.tag))
        })
    {
        return (tumor.x, tumor.y);
    }
    // Sample a 6-tile ring around the pad and aim toward the creep-covered side farthest
    // from our home base (where the hidden Creep Tumor most likely sits).
    let mut best: Option<((f32, f32), f32)> = None;
    for step in 0..8 {
        let ang = step as f32 * std::f32::consts::FRAC_PI_4;
        let cand = (pad.0 + ang.cos() * 6.0, pad.1 + ang.sin() * 6.0);
        if world.on_creep(cand.0, cand.1) {
            let score = home.map_or(0.0, |(hx, hy)| (cand.0 - hx).hypot(cand.1 - hy));
            if best.is_none_or(|(_, bscore)| score > bscore) {
                best = Some((cand, score));
            }
        }
    }
    best.map_or(pad, |(pt, _)| pt)
}

fn own_mobile_detector_count(world: &World) -> usize {
    world
        .allies
        .values()
        .filter(|u| {
            matches!(u.kind, 56 | 82 | 128 | 129 | 1911 | 1912)
                && u.health > 0.0
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
        })
        .count()
}

fn suspected_hidden_pad_blocker(
    world: &World,
    data: &UnitData,
    race: WorkerRace,
    pad: (f32, f32),
) -> bool {
    if race != WorkerRace::Zerg && world.on_creep(pad.0, pad.1) {
        return true;
    }
    let visible_enemy_overlap = world.enemies.values().any(|e| {
        e.health > 0.0
            && !e.flying
            && !e.hallucination
            && !world.dead_units.contains(&e.tag)
            && (e.x - pad.0).hypot(e.y - pad.1) <= 6.0
    });
    !visible_enemy_overlap && !clear_pad::occupied(world, data, pad)
}

/// Zerg Hydralisk utility probability: eliminates dead `> 0.0` sigmoid fallback so Hydralisks
/// remain viable alongside Roaches even when `COMP_HYDRALISK` sigmoid outputs are low (#628).
fn zerg_hydralisk_comp_prob(
    meta_active: bool,
    comp_hydra: f32,
    res_core: f32,
    intent_army_def: f32,
    air_tech_prob: f32,
) -> f32 {
    if meta_active {
        comp_hydra
            .max(res_core.max(intent_army_def) * 0.85)
            .max(air_tech_prob * 0.85)
            .max(0.66)
    } else {
        0.72
    }
}

/// True when the opponent has committed to heavy capital air (>= 2 live seen Battlecruisers,
/// Carriers, Tempests, or Brood Lords) or a predominantly air army (>= 55% of >= 400 visible
/// combat value), where morphing ground-only Lurkers throws anti-air Hydralisks away (#694).
fn zerg_heavy_air_threat(
    seen_capital_air: usize,
    visible_air_combat_val: f32,
    visible_ground_combat_val: f32,
) -> bool {
    if seen_capital_air >= 2 {
        return true;
    }
    let total = visible_air_combat_val + visible_ground_combat_val;
    total >= 400.0 && visible_air_combat_val / total >= 0.55
}

/// Zerg Lurker utility probability: completely suppressed (`0.0`) against heavy capital/pure
/// air so Zerg never sacrifices Hydralisks into ground-only Lurkers vs Battlecruisers/Carriers.
/// When `meta_active == true`, honors MacroMeta probabilities directly without hardcoded
/// matchup floor overrides (`zvp_lurker_floor` applies strictly to the `!meta_active` fallback, #787).
fn zerg_lurker_comp_prob(
    heavy_air_threat: bool,
    meta_active: bool,
    comp_lurker: f32,
    res_splash: f32,
    intent_tech: f32,
    zvp_lurker_floor: f32,
) -> f32 {
    if heavy_air_threat {
        return 0.0;
    }
    if meta_active {
        comp_lurker.max(res_splash * 0.85).max(intent_tech * 0.65)
    } else {
        0.62_f32.max(zvp_lurker_floor)
    }
}

/// Zerg Spire + Corruptor priority parameters: scales up to a full anti-air fleet (scale up
/// to 12.0, prob >= 0.95) against heavy capital/pure air threats (#694).
fn zerg_corruptor_comp_params(
    heavy_air_threat: bool,
    eff_air_cnt: usize,
    meta_aa: f32,
    v6_cor_signal: bool,
    cor_cal: f32,
) -> (f32, f32) {
    if heavy_air_threat {
        (
            meta_aa.max(0.95),
            (eff_air_cnt as f32 * 2.0).clamp(4.0, 12.0),
        )
    } else if eff_air_cnt > 0 {
        (
            meta_aa.max(0.88),
            (eff_air_cnt as f32 * 1.0).clamp(1.0, 4.0),
        )
    } else if v6_cor_signal {
        (cor_cal.max(0.60), 1.5)
    } else if meta_aa >= 0.72 {
        (meta_aa * 0.65, 1.0)
    } else {
        (0.0, 1.0)
    }
}

/// Cap post-opening Terran Hellion production at 6 cumulative units, stop Hellions in TvZ
/// once Siege Tank #1 starts (#670), disallow threatened overrides past 5:00, and suppress
/// Hellions past 6:00 or against enemy Roach/armored ground commitments (#628).
#[allow(clippy::too_many_arguments)]
fn terran_hellion_comp_params(
    tick: u32,
    opponent: Option<mothman::transport::game::Sc2Race>,
    existing_hellions: u32,
    cumulative_hellions: u32,
    has_siege_tank: bool,
    bio_count: f32,
    eff_enemy_roaches: usize,
    eff_enemy_armored: usize,
    meta_active: bool,
    comp_hellion: f32,
) -> Option<(f32, f32, bool)> {
    if !meta_active
        || comp_hellion < 0.35
        || existing_hellions >= 6
        || cumulative_hellions >= 6
        || (opponent == Some(mothman::transport::game::Sc2Race::Zerg) && has_siege_tank)
        || tick >= 8064
        || eff_enemy_roaches >= 4
        || eff_enemy_armored >= 6
    {
        return None;
    }
    let scale = (bio_count / 12.0).clamp(1.2, 2.5);
    let allow_when_threatened = tick < 6720;
    Some((comp_hellion, scale, allow_when_threatened))
}

/// Zerg high-gas (>= 800) / low-mineral (< 400) spender boost so gas-heavy combat units,
/// morphs (Ravager/Lurker/Baneling), and upgrades outscore mineral-starved stalls without
/// inflating Overseer/Dropperlord utility morphs.
fn zerg_gas_glut_adjust(
    label: &str,
    prob: f32,
    scale: f32,
    bank_minerals: u32,
    bank_gas: u32,
    cost_minerals: u32,
    cost_gas: u32,
) -> (f32, f32) {
    if bank_gas < 800
        || bank_minerals >= 400
        || cost_gas < 25
        || cost_gas.saturating_mul(2) < cost_minerals
        || matches!(label, "z_recon_overseer" | "z_overlord_transport")
    {
        return (prob, scale);
    }
    if cost_gas >= cost_minerals {
        (prob.max(0.90), scale * 2.0)
    } else {
        (prob.max(0.84), scale * 1.8)
    }
}

/// Deterministic ground-hazard worker evacuation (Nuke, Storm, Liberator AG, Bile, Stasis).
/// Sorts hazard circles and worker tags deterministically so D7 replay determinism holds 100%
/// across HashMap seeds (`#609`/`#610` `cliff29-06` tick 628).
fn propose_ground_hazard_worker_evacuation(
    world: &World,
    map: &mothman::world::MapInfo,
    slots: &[mothman::economy::ProductionSlot],
    external: &mut Vec<Candidate>,
) {
    if world.effects.is_empty() && !world.enemies.values().any(|e| matches!(e.kind, 732 | 733)) {
        return;
    }
    let mut hz_circles: Vec<((f32, f32), f32)> = Vec::new();
    for ef in &world.effects {
        if let Some(r) = ef.ground_hazard_radius() {
            for &(ex, ey) in &ef.positions {
                hz_circles.push(((ex, ey), r as f32));
            }
        }
    }
    for e in world.enemies.values() {
        if matches!(e.kind, 732 | 733) && e.health > 0.0 && !world.dead_units.contains(&e.tag) {
            hz_circles.push(((e.x, e.y), 4.5));
        }
    }
    if hz_circles.is_empty() {
        return;
    }
    hz_circles.sort_unstable_by(|a, b| {
        a.0.0
            .total_cmp(&b.0.0)
            .then_with(|| a.0.1.total_cmp(&b.0.1))
            .then_with(|| a.1.total_cmp(&b.1))
    });
    let pt_in_hz = |px: f32, py: f32, ur: f32| -> bool {
        hz_circles
            .iter()
            .any(|&((hx, hy), hr)| (px - hx).hypot(py - hy) < hr + ur)
    };
    let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
    let mut hz_workers: Vec<&mothman::world::Unit> = world
        .allies
        .values()
        .filter(|u| {
            mothman::perception::worker(u)
                && !u.flying
                && !mothman::perception::in_stasis(u)
                && !world.dead_units.contains(&u.tag)
                && !slots.iter().any(|s| s.producer.0 == u.tag)
                && pt_in_hz(u.x, u.y, u.radius)
        })
        .collect();
    hz_workers.sort_unstable_by_key(|u| u.tag);
    for u in hz_workers {
        // Skip workers already moving to a destination clear of all ground hazards.
        let already_exiting = u.orders.first().is_some_and(|o| {
            (matches!(o.ability, 16 | 3794)
                && o.point_xy()
                    .is_some_and(|(px, py)| !pt_in_hz(px, py, u.radius + 0.5)))
                || (matches!(o.ability, 1 | 295 | 298 | 1183 | 3666)
                    && o.target_tag()
                        .and_then(|t| world.neutral.get(&t))
                        .is_some_and(|p| !pt_in_hz(p.x, p.y, u.radius + 0.5)))
        });
        if already_exiting {
            continue;
        }
        // Prefer mineral-walking to a safe patch at the local base so mining continues.
        let safe_patch = world
            .allies
            .values()
            .filter(|h| {
                mothman::perception::town_hall(h, world)
                    && h.progress >= 1.0
                    && (h.x - u.x).hypot(h.y - u.y) <= 14.5
            })
            .min_by(|a, b| {
                (a.x - u.x)
                    .hypot(a.y - u.y)
                    .total_cmp(&(b.x - u.x).hypot(b.y - u.y))
                    .then(a.tag.cmp(&b.tag))
            })
            .and_then(|hall| {
                world
                    .neutral
                    .values()
                    .filter(|p| {
                        p.mineral_contents > 0
                            && !world.dead_units.contains(&p.tag)
                            && (p.x - hall.x).hypot(p.y - hall.y) <= 11.5
                            && !pt_in_hz(p.x, p.y, u.radius + 0.75)
                            && hz_circles.iter().all(|&((hx, hy), hr)| {
                                mothman::perception::clears(
                                    (f64::from(p.x), f64::from(p.y)),
                                    (f64::from(hall.x), f64::from(hall.y)),
                                    (f64::from(hx), f64::from(hy)),
                                    f64::from(hr + u.radius),
                                )
                            })
                    })
                    .min_by(|a, b| {
                        (a.x - u.x)
                            .hypot(a.y - u.y)
                            .total_cmp(&(b.x - u.x).hypot(b.y - u.y))
                            .then(a.tag.cmp(&b.tag))
                    })
            });
        if let Some(patch) = safe_patch {
            external.push(Candidate {
                source: SUPPORT,
                intent: mothman::arbitration::Intent::Escape,
                ability: 3666,
                tags: vec![u.tag],
                target: Target::Unit(patch.tag),
                value: 3,
                events: std::num::NonZeroU32::MIN,
            });
            continue;
        }
        if let Some(&((hx, hy), hr)) = hz_circles
            .iter()
            .filter(|&&((hx, hy), hr)| (u.x - hx).hypot(u.y - hy) < hr + u.radius)
            .min_by(|a, b| {
                (u.x - a.0.0)
                    .hypot(u.y - a.0.1)
                    .total_cmp(&(u.x - b.0.0).hypot(u.y - b.0.1))
                    .then_with(|| a.0.0.total_cmp(&b.0.0))
                    .then_with(|| a.0.1.total_cmp(&b.0.1))
            })
        {
            let dx = u.x - hx;
            let dy = u.y - hy;
            let len = dx.hypot(dy);
            let (ux, uy) = if len > 0.05 {
                (dx / len, dy / len)
            } else {
                (1.0, 0.0)
            };
            let step_r = hr + u.radius + 2.0;
            let tx = (hx + ux * step_r).clamp(lo_x as f32 + 1.0, hi_x as f32 - 1.0);
            let ty = (hy + uy * step_r).clamp(lo_y as f32 + 1.0, hi_y as f32 - 1.0);
            external.push(Candidate {
                source: SUPPORT,
                intent: mothman::arbitration::Intent::Escape,
                ability: 16,
                tags: vec![u.tag],
                target: Target::Point { x: tx, y: ty },
                value: 3,
                events: std::num::NonZeroU32::MIN,
            });
        }
    }
}

/// Enforce `--timing-attack`'s 2-base commitment past book handoff through the ~6:30
/// (`8_736L`) sharp 2-base timing window for Terran/Protoss (`TR`/`PR`/`XR` T,P) so they
/// never drop a premature 400m 3rd base at 4:34-5:00 while staging their timing army
/// (Zerg exempt since Hatch #3 is Larva production + Drone morph cushion; allows surplus
/// expand at >= 850m) (#648/#664).
const TIMING_ATTACK_HOLD_THIRD_UNTIL: u32 = 8_736;

fn timing_attack_holds_third_base(
    race: WorkerRace,
    timing_attack: bool,
    bases: u32,
    tick: u32,
    minerals: u32,
) -> bool {
    race != WorkerRace::Zerg
        && timing_attack
        && bases >= 2
        && tick < TIMING_ATTACK_HOLD_THIRD_UNTIL
        && minerals < 850
}

/// Gate Terran premature `Armory` and `GhostAcademy` construction on having a real bio core
/// (`>= 16` bio) or `>= 6:00` (`8_064L`) or high gas bank (`>= 450g`) so early gas is spent
/// on Stim/Shield/Tanks/Medivacs rather than idle late-game buildings (#648).
fn terran_tech_building_bio_ready(bio_count: f32, tick: u32, vespene: u32) -> bool {
    bio_count >= 16.0 || tick >= 8_064 || vespene >= 450
}

/// Ghost training probability, scale, and under-threat allowance (`t_ghost`).
/// Before `GhostAcademy` exists, strictly follows `MacroMeta` `COMP_GHOST_EMP` /
/// `EG_TECH_SWITCH`. Once `GhostAcademy` is already complete, boosts initial Ghost
/// training above `core_army_prob` so Barracks TechLabs actually produce Ghosts instead
/// of letting Marauders monopolize every TechLab slot while gas banks up (`#609`/`#610`).
#[allow(clippy::too_many_arguments)]
fn terran_ghost_comp_params(
    has_ghost_acad: bool,
    existing: f32,
    vespene: u32,
    opponent: Option<mothman::transport::game::Sc2Race>,
    meta_active: bool,
    ghost_p: f32,
    eg_tech_switch: f32,
    core_army_prob: f32,
) -> (f32, f32, bool) {
    let base_p = if meta_active && ghost_p >= 0.30 {
        (ghost_p * 1.25).min(0.95).max(eg_tech_switch * 0.75)
    } else if meta_active {
        ghost_p.max(eg_tech_switch * 0.70)
    } else if opponent != Some(mothman::transport::game::Sc2Race::Terran) {
        0.22
    } else {
        0.0
    };
    let (p, scale) = if has_ghost_acad && vespene >= 125 {
        let boost_p = if existing < 2.0 {
            base_p.max(core_army_prob + 0.14).min(0.96)
        } else if vespene >= 800 {
            base_p.max(core_army_prob + 0.08).min(0.95)
        } else {
            base_p
        };
        let scale = if vespene >= 800 { 4.5 } else { 3.0 };
        (boost_p, scale)
    } else {
        (base_p, 2.5)
    };
    let allow_threat = has_ghost_acad || existing > 0.0 || ghost_p >= 0.50;
    (p, scale, allow_threat)
}

/// Returns true iff Protoss has >= 1 live Colossus or a Robotics Facility currently
/// training a Colossus (gates ExtendedThermalLance research; #605 Target #3 / #5259102).
fn colossus_or_pending(world: &World, data: &UnitData) -> bool {
    world.allies.values().any(|u| {
        u.health > 0.
            && !u.hallucination
            && !world.dead_units.contains(&u.tag)
            && (u.kind == 4
                || (u.kind == 71
                    && data.units.get(&4).is_some_and(|c| {
                        c.ability != 0 && u.orders.iter().any(|o| o.ability == c.ability)
                    })))
    })
}

/// Count live Stalkers plus Gateways/WarpGates currently training or warping Stalkers
/// (gates Blink research so Protoss never spends 150/150 on Blink with 0-1 Stalkers; #628).
fn stalker_or_pending(world: &World, data: &UnitData) -> usize {
    let train_ab = data
        .units
        .get(&74)
        .map_or(917, |u| if u.ability != 0 { u.ability } else { 917 });
    let warp_ab = mothman::books::symbols::warp_in_command("stalker").unwrap_or(1414);
    world
        .allies
        .values()
        .filter(|u| u.health > 0. && !u.hallucination && !world.dead_units.contains(&u.tag))
        .map(|u| {
            if u.kind == 74 {
                1
            } else if matches!(u.kind, 62 | 133) {
                u.orders
                    .iter()
                    .filter(|o| o.ability == train_ab || o.ability == warp_ab)
                    .count()
            } else {
                0
            }
        })
        .sum()
}

/// Returns true iff Protoss has >= 1 live High Templar or a Gateway/WarpGate currently
/// training or warping a High Templar (gates Psi Storm research; #628).
#[cfg(test)]
fn high_templar_or_pending(world: &World, data: &UnitData) -> bool {
    let train_ab = data
        .units
        .get(&75)
        .map_or(919, |u| if u.ability != 0 { u.ability } else { 919 });
    let warp_ab = mothman::books::symbols::warp_in_command("high-templar").unwrap_or(1416);
    world.allies.values().any(|u| {
        u.health > 0.
            && !u.hallucination
            && !world.dead_units.contains(&u.tag)
            && (u.kind == 75
                || (matches!(u.kind, 62 | 133)
                    && u.orders
                        .iter()
                        .any(|o| o.ability == train_ab || o.ability == warp_ab)))
    })
}

/// Per-tag Larva (kind 151) morph-reject backoff duration in loops (~2.1s Faster) so
/// unmorphable orphan Larvae never spam consecutive 4-tick frames (#638).
const LARVA_MORPH_REJECT_COOLDOWN_LOOPS: u32 = 48;

/// Record a short per-tag backoff on any rejected Larva (`kind == 151`) for morph failures
/// (`NotSupported`, `NotEnoughFood`, `FoodUsageImpossible`, placement/reachability errors).
fn record_larva_morph_reject(
    cooldowns: &mut std::collections::BTreeMap<u64, u32>,
    world: &World,
    tags: &[u64],
    result_code: i32,
) {
    if !matches!(result_code, 2 | 13 | 14 | 41 | 44 | 150 | 208) {
        return;
    }
    let until = world.tick.saturating_add(LARVA_MORPH_REJECT_COOLDOWN_LOOPS);
    for &tag in tags {
        if world.allies.get(&tag).is_some_and(|u| u.kind == 151) {
            cooldowns.insert(tag, until);
        }
    }
}

/// Compute a tightened supply-halves ceiling keyed on `(food_used, food_cap)` when SC2
/// rejects a unit morph/train with `NotEnoughFood (13)` or `FoodUsageImpossible (14)`.
fn supply_ceiling_for_reject(
    data: &UnitData,
    ability: u32,
    prev: Option<(u32, u32, u32)>,
    food_used: u32,
    food_cap: u32,
) -> (u32, u32, u32) {
    let req_halves = data
        .units
        .values()
        .find(|u| u.ability == ability)
        .map_or(2, |u| {
            let h = (u.food_required * 2.0).round() as u32;
            if ability == 1343 { 2 } else { h.max(2) }
        });
    let cap_h = req_halves.saturating_sub(1);
    let tightened = prev.map_or(cap_h, |(prev_u, prev_cap, prev_h)| {
        if prev_u == food_used && prev_cap == food_cap {
            prev_h.min(cap_h)
        } else {
            cap_h
        }
    });
    (food_used, food_cap, tightened)
}

#[cfg(test)]
mod rejection_tests {
    use super::*;
    use mothman::world::{Unit, UnitType};

    #[test]
    fn deferred_supply_placement_requires_a_supply_providing_structure() {
        let mut data = UnitData::default();
        for (kind, ability, structure, food_provided) in [
            (19, 319, true, 8.),
            (60, 881, true, 8.),
            (97, 1165, true, 0.),
            (33, 591, false, 0.),
            (106, 1344, false, 8.),
        ] {
            data.units.insert(
                kind,
                UnitType {
                    ability,
                    structure,
                    food_provided,
                    ..Default::default()
                },
            );
        }

        assert!(supply_placement_ability(&data, Some(319)));
        assert!(supply_placement_ability(&data, Some(881)));
        assert!(!supply_placement_ability(&data, Some(1165)));
        assert!(!supply_placement_ability(&data, Some(591)));
        assert!(!supply_placement_ability(&data, Some(1344)));
        assert!(!supply_placement_ability(&data, Some(9999)));
        assert!(!supply_placement_ability(&data, None));
    }

    #[test]
    fn bounded_rejection_samples_keep_dispatch_state_and_total_count() {
        let mut stats = Stats::default();
        let mut world = World {
            tick: 16,
            ..Default::default()
        };
        world.enemies.insert(
            5,
            Unit {
                tag: 5,
                kind: 35,
                flying: true,
                ..Default::default()
            },
        );
        let order = Action::UnitCommand {
            ability: 23,
            tags: vec![1, 2, 3, 4],
            target: Target::Unit(5),
            queue: false,
        };
        for _ in 0..10 {
            stats.rejection(&world, &order, Some(2), 113);
            world.tick += 4;
            world.enemies.clear();
        }
        assert_eq!(stats.rejected["23/113"], 10);
        assert_eq!(stats.rejected_samples.len(), 8);
        let sample = &stats.rejected_samples[0];
        assert_eq!(sample["tick"], 16);
        assert_eq!(sample["source"], 2);
        assert_eq!(sample["count"], 4);
        assert_eq!(sample["actors"].as_array().unwrap().len(), 3);
        assert_eq!(sample["target"]["flying"], true);
        assert_eq!(stats.rejected_samples[1]["target"], json!({"tag":5}));
    }

    #[test]
    fn attach_front_clusters_preserves_two_and_three_simultaneous_fronts() {
        use mothman::defense::Directive;
        use mothman::defense::pro_policy::{FRONT_GROUP_BASE, FrontCluster};
        use std::collections::BTreeSet;

        // 2-front scenario: legacy group retains non-front unit 99, both id=100 and id=101 preserved.
        let mut groups = vec![mothman::runtime::Group {
            id: 2,
            value: 2,
            tags: vec![1, 2, 10, 11, 99],
        }];
        let mut directives = Vec::new();
        let active: BTreeSet<u64> = [1, 2, 10, 11].into_iter().collect();
        attach_front_clusters(
            &mut groups,
            &mut directives,
            vec![
                FrontCluster {
                    tags: vec![1, 2],
                    center: (30.0, 30.0),
                },
                FrontCluster {
                    tags: vec![10, 11],
                    center: (120.0, 90.0),
                },
            ],
            &active,
            Directive::ProImitation,
        );
        assert_eq!(groups.len(), 3);
        assert_eq!(groups[0].id, 2);
        assert_eq!(groups[0].tags, vec![99]);
        assert_eq!(groups[1].id, FRONT_GROUP_BASE);
        assert_eq!(groups[1].tags, vec![1, 2]);
        assert_eq!(groups[2].id, FRONT_GROUP_BASE + 1);
        assert_eq!(groups[2].tags, vec![10, 11]);
        assert_eq!(
            directives,
            vec![
                (FRONT_GROUP_BASE, Directive::ProImitation),
                (FRONT_GROUP_BASE + 1, Directive::ProImitation),
            ]
        );

        // 3-front scenario: legacy group emptied cleanly, all 3 fronts (100, 101, 102) preserved.
        let mut groups3 = vec![mothman::runtime::Group {
            id: 2,
            value: 2,
            tags: vec![1, 2, 3],
        }];
        let mut directives3 = Vec::new();
        let active3: BTreeSet<u64> = [1, 2, 3].into_iter().collect();
        attach_front_clusters(
            &mut groups3,
            &mut directives3,
            vec![
                FrontCluster {
                    tags: vec![1],
                    center: (10.0, 10.0),
                },
                FrontCluster {
                    tags: vec![2],
                    center: (50.0, 50.0),
                },
                FrontCluster {
                    tags: vec![3],
                    center: (90.0, 90.0),
                },
            ],
            &active3,
            Directive::ProHybrid,
        );
        assert_eq!(groups3.len(), 3);
        assert_eq!(
            groups3.iter().map(|g| g.id).collect::<Vec<_>>(),
            vec![FRONT_GROUP_BASE, FRONT_GROUP_BASE + 1, FRONT_GROUP_BASE + 2]
        );
    }

    #[test]
    fn terminal_clock_allows_one_step_sc2_end_skew() {
        assert!(terminal_clock_valid(7717, 7716));
        assert!(terminal_clock_valid(7720, 7716));
        assert!(terminal_clock_valid(7712, 7716));
        assert!(!terminal_clock_valid(7721, 7716));
        assert!(!terminal_clock_valid(7711, 7716));
    }

    #[test]
    fn recon_overseer_aa_retreat_and_non_emergency_cooldown() {
        let mut prev = 0usize;
        let mut cd_until = 0u32;
        update_recon_overseer_cooldown(7000, 2, &mut prev, &mut cd_until, false);
        assert_eq!(cd_until, 0);
        // Losing a recon Overseer without enemy cloak/burrow sets ~90s cooldown.
        update_recon_overseer_cooldown(7500, 1, &mut prev, &mut cd_until, false);
        assert_eq!(cd_until, 7500 + RECON_OVERSEER_REPLACE_COOLDOWN_LOOPS);
        // Emergency cloak/burrow loss does NOT extend non-emergency cooldown.
        let mut prev_emg = 2usize;
        let mut cd_emg = 0u32;
        update_recon_overseer_cooldown(7500, 1, &mut prev_emg, &mut cd_emg, true);
        assert_eq!(cd_emg, 0);

        let mut world = World::default();
        let mut data = UnitData::default();
        data.units.insert(
            126,
            mothman::world::UnitType {
                air_range: 8.0,
                ..Default::default()
            },
        );
        let det = mothman::world::Unit {
            tag: 10,
            kind: 129,
            x: 50.0,
            y: 50.0,
            radius: 1.0,
            health: 200.0,
            health_max: 200.0,
            flying: true,
            progress: 1.0,
            ..Default::default()
        };
        world.enemies.insert(
            20,
            mothman::world::Unit {
                tag: 20,
                kind: 126,
                x: 58.0,
                y: 50.0,
                radius: 0.875,
                health: 175.0,
                health_max: 175.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff; 32]);
        let mut map = MapInfo::decode(&raw).unwrap();
        map.playable = ((0, 0), (100, 100));
        let peel = detector_aa_retreat_point(&world, &data, &map, &det, Some((20.0, 50.0)))
            .expect("Queen 8t away must trigger Overseer AA peel");
        assert!(
            peel.0 < det.x - 5.0,
            "Overseer must peel away from Queen toward home"
        );

        // Move Queen far outside danger margin (25t away) -> no retreat.
        world.enemies.get_mut(&20).unwrap().x = 75.0;
        assert!(detector_aa_retreat_point(&world, &data, &map, &det, Some((20.0, 50.0))).is_none());

        // W28 (#728): detector_hidden_standoff_point holds ~8.0-9.8t detection edge outside AA
        // (never diving to 3t!) and returns None when enemy AA blankets the full 10t disk.
        let standoff_aa_far = detector_hidden_standoff_point(
            &world,
            &data,
            &map,
            &det,
            (60.0, 50.0),
            Some((45.0, 50.0)),
            Some((20.0, 50.0)),
        )
        .expect("distant Queen must allow 8.0-9.8t standoff toward friendly anchor");
        let d_far = (standoff_aa_far.0 - 60.0).hypot(standoff_aa_far.1 - 50.0);
        assert!(
            (7.8..=10.2).contains(&d_far),
            "standoff must hold 8-10t detection edge, not 3t: {standoff_aa_far:?} (d={d_far:.2})"
        );

        // Place enemy Queen (air_range 8.0 -> req_r ~11.4t) directly on the hidden threat:
        // entire 10t disk is inside AA kill range -> must return None so detector peels out alive!
        world.enemies.get_mut(&20).unwrap().x = 60.0;
        assert!(
            detector_hidden_standoff_point(
                &world,
                &data,
                &map,
                &det,
                (60.0, 50.0),
                Some((45.0, 50.0)),
                Some((20.0, 50.0)),
            )
            .is_none(),
            "AA blanketing the entire 10t detection disk must return None so detector peels safely"
        );

        // With zero visible enemy AA, holds exact 8.0t detection-edge standoff toward friendly anchor.
        world.enemies.clear();
        let standoff_clear = detector_hidden_standoff_point(
            &world,
            &data,
            &map,
            &det,
            (60.0, 50.0),
            Some((45.0, 50.0)),
            Some((20.0, 50.0)),
        )
        .expect("clear hidden threat must yield exact 8.0t standoff");
        assert!(
            ((standoff_clear.0 - 60.0).hypot(standoff_clear.1 - 50.0) - 8.0).abs() < 0.2,
            "zero-AA hidden standoff must hold 8.0t, not 3.0t: {standoff_clear:?}"
        );
    }

    #[test]
    fn playstyle_tilt_is_noop_when_disabled_and_tilts_macro_greed_and_timing_attack() {
        use mothman::local::macro_meta as mm;
        let mut base = mm::MacroMetaAdvice {
            active: true,
            need_aa: true,
            need_mobile_detector: true,
            has_eco_targets: true,
            ..Default::default()
        };
        base.intent_probs[mm::INTENT_EXPAND] = 0.30;
        base.intent_probs[mm::INTENT_TECH_UPG] = 0.25;
        base.intent_probs[mm::INTENT_TIMING_PUSH] = 0.40;
        base.endgame_probs[mm::EG_REMAX_INFRA] = 0.35;
        base.eco_targets = [0.50, 0.70, 0.50, 0.50, 0.0, 0.0, 0.0, 0.0, 0.0];
        let base_ops = operations::squads::OpsDirectives {
            p_main_push: 0.45,
            p_runby: 0.30,
            p_flank: 0.25,
            ..Default::default()
        };

        // 1. Default (both false) AND pre-handoff (`post_opening == false`) are bit-exact no-ops.
        let mut m0 = base;
        let mut o0 = base_ops;
        apply_playstyle_tilt(
            8000,
            true,
            WorkerRace::Protoss,
            false,
            false,
            false,
            &mut m0,
            &mut o0,
        );
        assert_eq!(m0.intent_probs, base.intent_probs);
        assert_eq!(m0.eco_targets, base.eco_targets);
        assert_eq!(o0.p_main_push, base_ops.p_main_push);

        let mut m_early = base;
        let mut o_early = base_ops;
        apply_playstyle_tilt(
            6716,
            false,
            WorkerRace::Terran,
            false,
            true,
            false,
            &mut m_early,
            &mut o_early,
        );
        assert_eq!(m_early.eco_targets, base.eco_targets);

        // 2. --macro-greed tilts +12% eco headroom & +0.10 EXPAND/TECH/REMAX while keeping defense.
        let mut mg = base;
        let mut og = base_ops;
        apply_playstyle_tilt(
            8000,
            true,
            WorkerRace::Zerg,
            false,
            true,
            false,
            &mut mg,
            &mut og,
        );
        assert!((mg.intent_probs[mm::INTENT_EXPAND] - 0.40).abs() < 1e-5);
        assert!((mg.intent_probs[mm::INTENT_TECH_UPG] - 0.35).abs() < 1e-5);
        assert!((mg.endgame_probs[mm::EG_REMAX_INFRA] - 0.45).abs() < 1e-5);
        assert!(mg.want_remax_infra && mg.tech_priority);
        assert!(mg.need_aa && mg.need_mobile_detector);
        assert!((mg.eco_targets[mm::ECO_ACTIVE_BASES] - 0.56).abs() < 1e-5);
        assert!((mg.eco_targets[mm::ECO_WORKERS] - 0.784).abs() < 1e-5);
        assert!((mg.eco_targets[mm::ECO_ACTIVE_GAS] - 0.56).abs() < 1e-5);

        // 3. --timing-attack boosts +0.15 TIMING_PUSH & SquadManager push pressure across all 3 races,
        //    including immediately on clean book handoff (< 5:00) once `post_opening == true`.
        let mut mt = base;
        let mut ot = base_ops;
        apply_playstyle_tilt(
            6000,
            true,
            WorkerRace::Terran,
            false,
            false,
            true,
            &mut mt,
            &mut ot,
        );
        assert!((mt.intent_probs[mm::INTENT_TIMING_PUSH] - 0.55).abs() < 1e-5);
        assert!(mt.prefer_army);
        assert!((ot.p_main_push - 0.60).abs() < 1e-5);
        assert!((ot.p_runby - base_ops.p_runby).abs() < 1e-5);
        assert!((ot.p_flank - base_ops.p_flank).abs() < 1e-5);
        assert!(mt.research_probs[mm::RES_CORE_UNIT] > 0.10);
        assert!(mt.comp_probs[mm::COMP_LIBERATOR] > 0.08);
        assert!(mt.eco_targets[mm::ECO_WORKERS] < base.eco_targets[mm::ECO_WORKERS]);

        // Zerg 2-base timing: boosts RES_CORE_UNIT + COMP_BANELING and tightens < 8:00 eco.
        let mut mz = base;
        let mut oz = base_ops;
        apply_playstyle_tilt(
            8000,
            true,
            WorkerRace::Zerg,
            false,
            false,
            true,
            &mut mz,
            &mut oz,
        );
        assert!((mz.intent_probs[mm::INTENT_TIMING_PUSH] - 0.55).abs() < 1e-5);
        assert!(mz.research_probs[mm::RES_CORE_UNIT] > 0.10);
        assert!(mz.comp_probs[mm::COMP_BANELING] > 0.08);
        assert!(mz.eco_targets[mm::ECO_ACTIVE_BASES] < base.eco_targets[mm::ECO_ACTIVE_BASES]);
    }

    #[test]
    fn w14_terran_upgrade_gates_and_comp_diversity_helpers() {
        use mothman::transport::game::Sc2Race;
        // Deliverable #2: ConcussiveShells requires CombatShield done/started & >= 3 Marauders,
        // PersonalCloaking requires >= 2 Ghosts, DrillingClaws >= 3 Mines.
        assert!(!terran_special_upgrade_eligible(
            research::CONCUSSIVE_SHELLS,
            3,
            false,
            0,
            false,
            false,
            0
        ));
        assert!(!terran_special_upgrade_eligible(
            research::CONCUSSIVE_SHELLS,
            2,
            true,
            0,
            false,
            false,
            0
        ));
        assert!(terran_special_upgrade_eligible(
            research::CONCUSSIVE_SHELLS,
            3,
            true,
            0,
            false,
            false,
            0
        ));
        assert!(!terran_special_upgrade_eligible(
            research::PERSONAL_CLOAKING,
            0,
            true,
            0,
            true,
            true,
            0
        ));
        assert!(!terran_special_upgrade_eligible(
            research::PERSONAL_CLOAKING,
            0,
            true,
            1,
            true,
            true,
            0
        ));
        assert!(terran_special_upgrade_eligible(
            research::PERSONAL_CLOAKING,
            0,
            true,
            2,
            true,
            true,
            0
        ));
        assert!(!terran_special_upgrade_eligible(
            research::DRILLING_CLAWS,
            0,
            true,
            0,
            false,
            true,
            2
        ));
        assert!(terran_special_upgrade_eligible(
            research::DRILLING_CLAWS,
            0,
            true,
            0,
            false,
            true,
            3
        ));

        // Deliverable #3A: Barracks Tech Labs scale to 4 vs Protoss/armored instead of capping at 2.
        let tvp_lab3 = terran_rax_lab_plan(8, 2, Some(Sc2Race::Protoss), 4, 0.30, None);
        assert!(tvp_lab3.is_some());
        assert!(tvp_lab3.unwrap().0 >= 0.75);
        assert!(terran_rax_lab_plan(8, 4, Some(Sc2Race::Protoss), 4, 0.30, None).is_none());

        // W34: Model-driven Barracks Reactors cover remaining bare Barracks without stealing Tech Lab #1.
        assert!(terran_rax_reactor_plan(1, 0, 0, 0.30, 0.60, 0.55, None).is_none());
        assert!(terran_rax_reactor_plan(2, 0, 1, 0.30, 0.60, 0.55, None).is_none());
        // 2 Rax with 1 Tech Lab -> 1 bare Rax wants a Reactor with strong utility.
        let r2 = terran_rax_reactor_plan(2, 1, 0, 0.30, 0.60, 0.55, None);
        assert!(r2.is_some() && r2.unwrap().0 >= 0.80);
        // 5 Rax with low Marauder prob (0.25 -> 2 TL, 3 Reactors): 2 TL + 0 R -> attaches Reactor.
        assert!(terran_rax_reactor_plan(5, 2, 0, 0.25, 0.65, 0.60, None).is_some());
        assert!(terran_rax_reactor_plan(5, 2, 2, 0.25, 0.65, 0.60, None).is_some());
        assert!(terran_rax_reactor_plan(5, 2, 3, 0.25, 0.65, 0.60, None).is_none());
        // High Marauder prob (0.85 -> 3 TL, 2 Reactors on 5 Rax): reserves 3rd TL before 3rd Reactor.
        assert!(terran_rax_reactor_plan(5, 2, 2, 0.85, 0.65, 0.60, None).is_none());
        assert!(terran_rax_reactor_plan(5, 3, 1, 0.85, 0.65, 0.60, None).is_some());

        // W35: MacroMeta v10 learned Terran Reactor share overrides v9 COMP_MARAUDER heuristic directly.
        // 5 Rax, learned_rax_reactor_share = 0.80 -> lab_share=0.20 -> 1 TL + 4 Reactors!
        assert!(terran_rax_lab_plan(5, 1, Some(Sc2Race::Zerg), 0, 0.50, Some(0.80)).is_none());
        assert!(terran_rax_reactor_plan(5, 1, 3, 0.85, 0.65, 0.60, Some(0.80)).is_some());
        assert!(terran_rax_reactor_plan(5, 1, 4, 0.85, 0.65, 0.60, Some(0.80)).is_none());
        // 5 Rax, learned_rax_reactor_share = 0.30 -> lab_share=0.70 -> 4 TL + 1 Reactor!
        assert!(terran_rax_lab_plan(5, 3, Some(Sc2Race::Protoss), 4, 0.50, Some(0.30)).is_some());
        assert!(terran_rax_reactor_plan(5, 2, 1, 0.10, 0.65, 0.60, Some(0.30)).is_none());
        // Factory/Starport learned Reactor share preserves Tech Lab #1 and scales up to target share.
        assert!(terran_fac_sp_reactor_plan(1, 0, 0, 0.60, 0.60, 0.55).is_none());
        assert!(terran_fac_sp_reactor_plan(2, 0, 0, 0.60, 0.60, 0.55).is_some());
        assert!(terran_fac_sp_reactor_plan(2, 1, 0, 0.60, 0.60, 0.55).is_some());
        assert!(terran_fac_sp_reactor_plan(2, 1, 1, 0.60, 0.60, 0.55).is_none());
        assert!(terran_fac_sp_reactor_plan(2, 1, 0, 0.10, 0.60, 0.55).is_none());

        // Deliverable #3B: Vikings scale cleanly past 3 against Liberator swarms & Ravens unlock in TvT.
        let (vp, vs) = terran_viking_comp_params(9000, Some(Sc2Race::Terran), 10, 0.50);
        assert!(vp >= 0.90 && vs >= 7.5);
        let (rp, _, allow_threat) = terran_raven_comp_params(
            8000,
            Some(Sc2Race::Terran),
            false,
            false,
            0,
            true,
            0.15,
            0.10,
        );
        assert!(rp >= 0.70 && allow_threat);
        // W21 (#670): proactive TvZ Raven unlocks at 8:00 (10752L) OR on scouted Hydra/Lurker/Hive,
        // and stops forcing a 2nd proactive Raven once 1 Raven already exists without detect_alert.
        let (tvz_early, _, _) =
            terran_raven_comp_params(8000, Some(Sc2Race::Zerg), false, false, 0, true, 0.10, 0.10);
        assert_eq!(tvz_early, 0.0);
        let (tvz_lurker, _, allow_lurker) =
            terran_raven_comp_params(8000, Some(Sc2Race::Zerg), false, true, 0, true, 0.10, 0.10);
        assert!(tvz_lurker >= 0.75 && allow_lurker);
        let (tvz_8m, _, allow_8m) = terran_raven_comp_params(
            10752,
            Some(Sc2Race::Zerg),
            false,
            false,
            0,
            true,
            0.10,
            0.10,
        );
        assert!(tvz_8m >= 0.75 && allow_8m);
        let (tvz_second, _, _) =
            terran_raven_comp_params(10752, Some(Sc2Race::Zerg), false, true, 1, true, 0.10, 0.10);
        assert_eq!(tvz_second, 0.0);
        let (lp, ls) =
            terran_liberator_comp_params(9000, Some(Sc2Race::Terran), true, 0.25, 0.20, 0.10);
        assert!(lp >= 0.60 && ls >= 2.0);
    }

    #[test]
    fn w14_protoss_shield_battery_and_zerg_gas_glut_helpers() {
        // Deliverable #4A: Protoss midgame Shield Battery never crushes to 0 on normal bank.
        let p_calm = protoss_shield_battery_prob(false, true, 0.20, 0.30);
        let p_threat = protoss_shield_battery_prob(true, true, 0.20, 0.30);
        assert!(p_calm >= 0.60 && p_threat > p_calm);

        // Deliverable #5: Zerg gas glut (>= 800g, < 400m) boosts gas-heavy combat/morph spenders
        // while keeping Overseer/Dropperlord utility morphs untouched.
        let (rp, rs) = zerg_gas_glut_adjust("z_ravager", 0.32, 1.8, 120, 1400, 25, 75);
        assert!(rp >= 0.90 && rs >= 3.5);
        let (hp, hs) = zerg_gas_glut_adjust("z_hydralisk", 0.72, 4.0, 120, 1400, 100, 50);
        assert!(hp >= 0.84 && hs >= 7.0);
        let (op, os) = zerg_gas_glut_adjust("z_recon_overseer", 0.40, 1.2, 120, 1400, 50, 50);
        assert_eq!((op, os), (0.40, 1.2));
        // Below 800 gas or >= 400 minerals: zero change.
        assert_eq!(
            zerg_gas_glut_adjust("z_ravager", 0.32, 1.8, 500, 1400, 25, 75),
            (0.32, 1.8)
        );
    }

    #[test]
    fn extended_thermal_lance_requires_live_or_in_progress_colossus() {
        let mut data = UnitData::default();
        data.units.insert(
            4,
            UnitType {
                ability: 978,
                mineral_cost: 300,
                vespene_cost: 200,
                ..Default::default()
            },
        );
        let mut w = World::default();
        // RoboticsBay + idle RoboticsFacility with 0 Colossi -> MUST NOT research ETL.
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 70,
                health: 500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 71,
                health: 450.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        assert!(!colossus_or_pending(&w, &data));

        // RoboticsFacility actively training Colossus -> unlocks ETL.
        w.allies
            .get_mut(&2)
            .unwrap()
            .orders
            .push(mothman::world::Order {
                ability: 978,
                ..Default::default()
            });
        assert!(colossus_or_pending(&w, &data));

        // Live Colossus without pending order -> unlocks ETL.
        w.allies.get_mut(&2).unwrap().orders.clear();
        w.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 4,
                health: 200.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        assert!(colossus_or_pending(&w, &data));
    }

    #[test]
    fn ground_hazard_worker_evacuation_emits_strictly_tag_sorted_order() {
        let mut bytes = vec![
            0x4a, 0xb1, 2, 0x22, 0xae, 2, 0x12, 0xab, 2, 8, 1, 0x12, 4, 8, 48, 16, 48, 0x1a, 0xa0,
            2,
        ];
        bytes.extend(std::iter::repeat_n(0xffu8, 48 * 6));
        let map = mothman::world::MapInfo::decode(&bytes).unwrap();

        let make_world = |order: &[u64]| {
            let mut w = World {
                tick: 628,
                ..Default::default()
            };
            for &tag in order {
                w.allies.insert(
                    tag,
                    Unit {
                        tag,
                        kind: 84,
                        x: 20.0 + (tag % 3) as f32 * 0.4,
                        y: 20.0,
                        radius: 0.375,
                        health: 20.0,
                        progress: 1.0,
                        ..Default::default()
                    },
                );
            }
            w.effects.push(mothman::world::Effect {
                id: 8,
                owner: 2,
                alliance: 4,
                positions: vec![(20.0, 20.0)],
                radius: 5.0,
            });
            w
        };
        let w1 = make_world(&[90, 12, 55, 3, 77]);
        let w2 = make_world(&[3, 77, 90, 55, 12]);
        let mut out1 = Vec::new();
        let mut out2 = Vec::new();
        propose_ground_hazard_worker_evacuation(&w1, &map, &[], &mut out1);
        propose_ground_hazard_worker_evacuation(&w2, &map, &[], &mut out2);
        let tags1: Vec<u64> = out1.iter().flat_map(|c| c.tags.iter().copied()).collect();
        let tags2: Vec<u64> = out2.iter().flat_map(|c| c.tags.iter().copied()).collect();
        assert_eq!(tags1, vec![3, 12, 55, 77, 90]);
        assert_eq!(tags1, tags2);
    }

    #[test]
    fn completed_ghost_academy_boosts_ghost_training_above_core_army_floor() {
        use mothman::transport::game::Sc2Race;
        // Before GhostAcademy exists: low ghost_p stays strictly below core_army_prob.
        let (p_before, _, allow_before) = terran_ghost_comp_params(
            false,
            0.0,
            2000,
            Some(Sc2Race::Protoss),
            true,
            0.20,
            0.50,
            0.75,
        );
        assert!(p_before < 0.75 && !allow_before);

        // After GhostAcademy completes with gas banked (end_003): Ghost outscores core floor.
        let (p_after, scale_after, allow_after) = terran_ghost_comp_params(
            true,
            0.0,
            2099,
            Some(Sc2Race::Protoss),
            true,
            0.20,
            0.50,
            0.75,
        );
        assert!(
            p_after > 0.75 && scale_after >= 4.0 && allow_after,
            "completed GhostAcademy with 2099g must boost Ghost above 0.75 core floor, got ({p_after}, {scale_after}, {allow_after})"
        );
    }

    #[test]
    fn detect_tactical_drill_ignores_random_worker_scout_at_23s_and_catches_real_drills() {
        let mut data = UnitData::default();
        for (kind, structure, food, range) in [
            (18, true, 0.0, 0.0),   // CC
            (19, true, 0.0, 0.0),   // Depot
            (20, true, 0.0, 0.0),   // Refinery
            (45, false, 1.0, 0.1),  // SCV
            (48, false, 1.0, 5.0),  // Marine
            (84, false, 1.0, 0.1),  // Probe
            (86, true, 0.0, 0.0),   // Hatchery
            (104, false, 1.0, 0.1), // Drone
            (106, false, 0.0, 0.0), // Overlord
            (126, false, 2.0, 5.0), // Queen
        ] {
            data.units.insert(
                kind,
                mothman::world::UnitType {
                    structure,
                    food_required: food,
                    ground_range: range,
                    ..Default::default()
                },
            );
        }

        // 1) Reproduces #5259372: Mothman-X ZvT vs Random Siriusly, Drone scout arrives at
        // enemy main at 22.9s (tick 512) and spots enemy CC + Depot + Refinery + 12 SCVs.
        let mut w_ladder = World {
            tick: 512,
            minerals: 140,
            vespene: 0,
            food_used: 15,
            food_cap: 22,
            ..Default::default()
        };
        w_ladder.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 86,
                x: 20.0,
                y: 20.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w_ladder.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: 104,
                x: 130.0,
                y: 130.0,
                health: 40.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w_ladder.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 106,
                x: 30.0,
                y: 30.0,
                health: 200.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w_ladder.enemies.insert(
            10,
            Unit {
                tag: 10,
                kind: 18,
                x: 135.0,
                y: 135.0,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        for tag in 11..=22 {
            w_ladder.enemies.insert(
                tag,
                Unit {
                    tag,
                    kind: 45,
                    x: 136.0,
                    y: 135.0,
                    health: 45.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        assert!(
            !detect_tactical_drill(&w_ladder, &data, Some((20.0, 20.0))),
            "22.9s Random worker scout spotting enemy main must NEVER trigger is_tactical_drill"
        );

        // 2) Clearing phase (tick > 0, food_used == 0) -> MUST trigger drill.
        let w_clear = World {
            tick: 12,
            food_used: 0,
            ..Default::default()
        };
        assert!(detect_tactical_drill(&w_clear, &data, Some((20.0, 20.0))));

        // 3) Mineral-defense drill spawning a Queen at tick 64 -> MUST trigger drill.
        let mut w_queen = w_ladder.clone();
        w_queen.tick = 64;
        w_queen.enemies.clear();
        w_queen.allies.insert(
            4,
            Unit {
                tag: 4,
                kind: 126,
                x: 24.0,
                y: 20.0,
                health: 175.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        assert!(detect_tactical_drill(&w_queen, &data, Some((20.0, 20.0))));

        // 4) 15-Probe worker-rush drill at our home base at tick 64 -> MUST trigger drill.
        let mut w_wrush = w_ladder.clone();
        w_wrush.tick = 64;
        w_wrush.enemies.clear();
        for tag in 30..45 {
            w_wrush.enemies.insert(
                tag,
                Unit {
                    tag,
                    kind: 84,
                    x: 25.0,
                    y: 20.0,
                    health: 20.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        assert!(detect_tactical_drill(&w_wrush, &data, Some((20.0, 20.0))));
    }

    #[test]
    fn zerg_baneling_comp_params_morphs_early_banelings_and_caps_runaway() {
        use mothman::transport::game::Sc2Race;
        // Completed Baneling Nest + 12 Lings + 0 Roaches in ZvT (#5259379):
        // must outscore core_army_prob (~0.45) to morph defensive Banelings!
        let (p0, eff0, scale0) =
            zerg_baneling_comp_params(true, 0.0, 12, 0.0, Some(Sc2Race::Terran), true, 0.35);
        let u0 = mothman::local::macro_meta::soft_spend_utility(p0, eff0, scale0, 200, 100, 25, 25);
        assert!(
            u0 > 0.50,
            "completed BanelingNest with 12 Lings in ZvT must morph Banelings (u={u0:.3})"
        );
        // Above 6 Banelings with 0 Roach/Hydra backbone (#430): damper suppresses runaway morphs.
        let (p8, eff8, scale8) =
            zerg_baneling_comp_params(true, 8.0, 12, 0.0, Some(Sc2Race::Terran), true, 0.35);
        let u8 = mothman::local::macro_meta::soft_spend_utility(p8, eff8, scale8, 200, 100, 25, 25);
        assert!(
            u8 < 0.15,
            "zero-backbone Baneling morphing above 6 must stay damped (u={u8:.3})"
        );
    }

    #[test]
    fn protoss_colossus_outscores_core_army_with_low_sigmoid_when_robo_bay_ready() {
        let core_army_prob = 0.62;
        for existing in [0.0f32, 1.0, 2.0] {
            let (p, scale) = protoss_colossus_comp_params(
                true,
                existing,
                false,
                core_army_prob,
                true,
                0.085,
                0.20,
                0.30,
            );
            let u = mothman::local::macro_meta::soft_spend_utility(
                p, existing, scale, 400, 250, 300, 200,
            );
            assert!(
                u >= core_army_prob,
                "Colossus #{existing} with RoboticsBay must beat core_army_prob={core_army_prob} even at COMP_COLOSSUS=0.085 (u={u:.3})"
            );
        }
        // Pure air enemy suppresses Colossus commitment.
        let (p_air, _) =
            protoss_colossus_comp_params(true, 0.0, true, core_army_prob, true, 0.085, 0.20, 0.30);
        assert!(p_air <= 0.35);
    }

    #[test]
    fn zerg_hydra_restores_non_air_floor_at_low_sigmoid() {
        let p = zerg_hydralisk_comp_prob(true, 0.20, 0.30, 0.40, 0.10);
        assert!(
            p >= 0.66,
            "Hydralisk floor must stay >= 0.66 when COMP_HYDRALISK sigmoid is 0.20 (got {p:.3})"
        );
        let p_high = zerg_hydralisk_comp_prob(true, 0.88, 0.30, 0.40, 0.10);
        assert!((p_high - 0.88).abs() < 1e-6);
    }

    #[test]
    fn protoss_battery_caps_and_blink_storm_require_units() {
        // Calm 1st battery allowed with 1/base cap 3; 2nd battery suppressed before 4 Gateways.
        assert_eq!(
            protoss_shield_battery_plan(8000, false, 2, 2, 0.0, &[]),
            Some((1, 3, 1.5))
        );
        assert_eq!(
            protoss_shield_battery_plan(8000, false, 2, 2, 1.0, &[]),
            None
        );
        assert_eq!(
            protoss_shield_battery_plan(8000, false, 2, 4, 1.0, &[]),
            Some((1, 3, 1.5))
        );
        // Threatened on <= 2 bases allows 2/base (still capped at 3 total); 3+ bases returns to 1/base.
        assert_eq!(
            protoss_shield_battery_plan(8000, true, 2, 2, 1.0, &[]),
            Some((2, 3, 1.5))
        );
        assert_eq!(
            protoss_shield_battery_plan(8000, true, 3, 4, 1.0, &[]),
            Some((1, 3, 1.5))
        );
        // W21 (#670): under-threat Battery rebuilds on < 4 Gateways cap at 2 in 90s and enforce
        // 30s (672L) cooldown while a Battery is alive so Protoss never burns 600m on 6 rebuilds.
        assert_eq!(
            protoss_shield_battery_plan(8500, true, 2, 3, 1.0, &[8200]),
            None
        );
        assert_eq!(
            protoss_shield_battery_plan(8900, true, 2, 3, 1.0, &[8200]),
            Some((1, 3, 1.5))
        );
        assert_eq!(
            protoss_shield_battery_plan(9000, true, 2, 3, 0.0, &[8200, 8800]),
            None
        );
        assert_eq!(
            protoss_shield_battery_plan(9000, true, 2, 5, 0.0, &[8000, 8400, 8800]),
            None
        );

        let mut data = UnitData::default();
        data.units.insert(
            74,
            UnitType {
                ability: 917,
                ..Default::default()
            },
        );
        data.units.insert(
            75,
            UnitType {
                ability: 919,
                ..Default::default()
            },
        );
        let mut w = World::default();
        assert_eq!(stalker_or_pending(&w, &data), 0);
        assert!(!high_templar_or_pending(&w, &data));

        // 2 live Stalkers + 2 warping/training Stalkers -> 4 total; 1 pending HT unlocks Storm.
        for tag in 1..=2 {
            w.allies.insert(
                tag,
                Unit {
                    tag,
                    kind: 74,
                    health: 80.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        w.allies.insert(
            10,
            Unit {
                tag: 10,
                kind: 62,
                health: 500.0,
                progress: 1.0,
                orders: vec![mothman::world::Order {
                    ability: 917,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        w.allies.insert(
            11,
            Unit {
                tag: 11,
                kind: 133,
                health: 500.0,
                progress: 1.0,
                orders: vec![
                    mothman::world::Order {
                        ability: 1414,
                        ..Default::default()
                    },
                    mothman::world::Order {
                        ability: 1416,
                        ..Default::default()
                    },
                ],
                ..Default::default()
            },
        );
        assert_eq!(stalker_or_pending(&w, &data), 4);
        assert!(high_templar_or_pending(&w, &data));
    }

    #[test]
    fn terran_hellion_caps_at_six_and_stops_vs_roaches_or_post_6m() {
        use mothman::transport::game::Sc2Race;
        // Under 5:00 with < 6 Hellions and no Roaches -> allowed, threatened ok.
        let early = terran_hellion_comp_params(
            6000,
            Some(Sc2Race::Zerg),
            2,
            2,
            false,
            18.0,
            0,
            0,
            true,
            0.55,
        );
        assert!(early.is_some());
        assert!(early.unwrap().2);

        // Past 5:00 (6720L) -> still allowed below 6:00, but allow_when_threatened == false.
        let mid = terran_hellion_comp_params(
            7000,
            Some(Sc2Race::Zerg),
            4,
            4,
            false,
            18.0,
            0,
            0,
            true,
            0.55,
        );
        assert!(mid.is_some());
        assert!(!mid.unwrap().2);

        // Hard cap at 6 live OR 6 cumulative Hellions/Hellbats, TvZ Tank #1 started,
        // past 6:00 (8064L), >= 4 Roaches, or >= 6 armored (#628, #670).
        assert!(
            terran_hellion_comp_params(
                7000,
                Some(Sc2Race::Zerg),
                6,
                6,
                false,
                18.0,
                0,
                0,
                true,
                0.80
            )
            .is_none()
        );
        assert!(
            terran_hellion_comp_params(
                7000,
                Some(Sc2Race::Zerg),
                2,
                6,
                false,
                18.0,
                0,
                0,
                true,
                0.80
            )
            .is_none()
        );
        assert!(
            terran_hellion_comp_params(
                7000,
                Some(Sc2Race::Zerg),
                2,
                2,
                true,
                18.0,
                0,
                0,
                true,
                0.80
            )
            .is_none()
        );
        assert!(
            terran_hellion_comp_params(
                8064,
                Some(Sc2Race::Zerg),
                2,
                2,
                false,
                18.0,
                0,
                0,
                true,
                0.80
            )
            .is_none()
        );
        assert!(
            terran_hellion_comp_params(
                7000,
                Some(Sc2Race::Zerg),
                2,
                2,
                false,
                18.0,
                4,
                4,
                true,
                0.80
            )
            .is_none()
        );
        assert!(
            terran_hellion_comp_params(
                7000,
                Some(Sc2Race::Zerg),
                2,
                2,
                false,
                18.0,
                0,
                6,
                true,
                0.80
            )
            .is_none()
        );
    }

    #[test]
    fn orphan_larva_morph_reject_cooldown_and_code13_supply_ceiling() {
        let mut data = UnitData::default();
        data.units.insert(
            105,
            UnitType {
                ability: 1343,
                food_required: 0.5,
                ..Default::default()
            },
        );
        data.units.insert(
            110,
            UnitType {
                ability: 1351,
                food_required: 2.0,
                ..Default::default()
            },
        );
        let mut w = World {
            tick: 15_272,
            food_used: 155,
            food_cap: 156,
            ..Default::default()
        };
        w.allies.insert(
            100,
            Unit {
                tag: 100,
                kind: 151,
                health: 25.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            101,
            Unit {
                tag: 101,
                kind: 86, // Hatchery (non-Larva must NOT enter larva_reject_cooldown)
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let mut cd = std::collections::BTreeMap::new();
        record_larva_morph_reject(&mut cd, &w, &[100, 101], 13);
        assert_eq!(
            cd.get(&100),
            Some(&(15_272 + LARVA_MORPH_REJECT_COOLDOWN_LOOPS))
        );
        assert!(!cd.contains_key(&101));

        // Code 13 on Roach (1351, 4 halves) clamps ceiling to 3 halves; follow-up 13 on
        // Zergling (1343, 2 halves) tightens to 1 half (allowing 0-supply Overlords).
        let c1 = supply_ceiling_for_reject(&data, 1351, None, 155, 156);
        assert_eq!(c1, (155, 156, 3));
        let c2 = supply_ceiling_for_reject(&data, 1343, Some(c1), 155, 156);
        assert_eq!(c2, (155, 156, 1));
        // Once an Overlord finishes (food_cap increases 156 -> 164), new reject resets cleanly.
        let c3 = supply_ceiling_for_reject(&data, 1351, Some(c2), 155, 164);
        assert_eq!(c3, (155, 164, 3));
    }

    #[test]
    fn w20_timing_attack_third_base_hold_and_terran_armory_ghost_bio_gate() {
        // 1. --timing-attack enforces 2-base hold through 6:30 (8736L) for Terran/Protoss,
        //    while allowing Zerg Hatch #3 (Larva production + Drone morph cushion, #664).
        assert!(timing_attack_holds_third_base(
            WorkerRace::Terran,
            true,
            2,
            6_150,
            450
        ));
        assert!(timing_attack_holds_third_base(
            WorkerRace::Protoss,
            true,
            2,
            8_735,
            600
        ));
        assert!(!timing_attack_holds_third_base(
            WorkerRace::Zerg,
            true,
            2,
            6_150,
            450
        ));
        assert!(!timing_attack_holds_third_base(
            WorkerRace::Terran,
            true,
            1,
            6_150,
            450
        )); // natural base #2 allowed
        assert!(!timing_attack_holds_third_base(
            WorkerRace::Terran,
            true,
            2,
            8_736,
            450
        )); // >= 6:30 allowed
        assert!(!timing_attack_holds_third_base(
            WorkerRace::Terran,
            true,
            2,
            6_500,
            850
        )); // mineral surplus allowed
        assert!(!timing_attack_holds_third_base(
            WorkerRace::Terran,
            false,
            2,
            6_500,
            450
        )); // non-timing unaffected

        // 2. Terran Armory & GhostAcademy wait for >= 16 bio or 6:00 (8064L) or >= 450 gas.
        assert!(!terran_tech_building_bio_ready(10.0, 6_000, 120));
        assert!(terran_tech_building_bio_ready(16.0, 6_000, 100));
        assert!(terran_tech_building_bio_ready(8.0, 8_064, 100));
        assert!(terran_tech_building_bio_ready(8.0, 6_000, 450));
    }

    #[test]
    fn w21_is_post_opening_hands_off_cleanly_without_breaking_pressure_or_cheese() {
        // Active book (release = None) stays false before 5:00.
        assert!(!is_post_opening(5_500, true, true, None, true));
        // Clean book handoffs unlock immediately at 3:45-4:45.
        assert!(is_post_opening(
            5_500,
            true,
            true,
            Some((5_400, "handoff")),
            true
        ));
        assert!(is_post_opening(
            5_500,
            true,
            true,
            Some((5_400, "past_opening")),
            true
        ));
        // Anti-cheese "anti_handoff" (3:20) and early < 3:30 "pressure" skirmishes stay gated.
        assert!(!is_post_opening(
            4_500,
            true,
            true,
            Some((4_480, "anti_handoff")),
            true
        ));
        assert!(!is_post_opening(
            3_000,
            true,
            true,
            Some((2_900, "pressure")),
            true
        ));
        // Pressure release >= 3:30 (4704L) unlocks macro cleanly once production is down (#786).
        assert!(is_post_opening(
            4_704,
            true,
            true,
            Some((2_900, "pressure")),
            true
        ));
        assert!(!is_post_opening(
            4_704,
            true,
            true,
            Some((2_900, "pressure")),
            false
        ));
        // Unresolved Random opponent or non-auto-book (Cheese/explicit study/drills) stay at 6720.
        assert!(!is_post_opening(
            5_500,
            true,
            false,
            Some((5_400, "handoff")),
            true
        ));
        assert!(!is_post_opening(
            5_500,
            false,
            true,
            Some((5_400, "handoff")),
            true
        ));
        // 5:00 backstop (6720L) always activates cleanly.
        assert!(is_post_opening(6_720, false, false, None, false));
        assert!(is_post_opening(
            6_720,
            true,
            true,
            Some((2_900, "pressure")),
            false
        ));
    }

    #[test]
    fn w31_protoss_ht_cap_and_timing_eco_end_alignment() {
        // Without Storm researched or in progress, cap un-morphed HTs at 2 (one Archon pair).
        assert!(protoss_high_templar_allowed(0, false, false));
        assert!(protoss_high_templar_allowed(1, false, false));
        assert!(!protoss_high_templar_allowed(2, false, false));
        assert!(!protoss_high_templar_allowed(5, false, false));

        // With Storm in progress or researched, allow up to 6 active HTs.
        assert!(protoss_high_templar_allowed(2, false, true));
        assert!(protoss_high_templar_allowed(5, true, false));
        assert!(!protoss_high_templar_allowed(6, true, false));

        // Timing eco throttle lifts at TIMING_ATTACK_HOLD_THIRD_UNTIL (8736L = 6:30).
        let mut meta_before = mothman::local::macro_meta::MacroMetaAdvice {
            active: true,
            has_eco_targets: true,
            eco_targets: [0.50; mothman::local::macro_meta::NUM_ECO_TARGETS_V10],
            ..Default::default()
        };
        let mut ops_before = operations::squads::OpsDirectives::default();
        apply_playstyle_tilt(
            TIMING_ATTACK_HOLD_THIRD_UNTIL - 1,
            true,
            WorkerRace::Protoss,
            false,
            false,
            true,
            &mut meta_before,
            &mut ops_before,
        );
        assert!(
            meta_before.eco_targets[mothman::local::macro_meta::ECO_ACTIVE_BASES] < 0.50,
            "before 6:30 Timing must still tighten 2-base eco targets"
        );

        let mut meta_after = mothman::local::macro_meta::MacroMetaAdvice {
            active: true,
            has_eco_targets: true,
            eco_targets: [0.50; mothman::local::macro_meta::NUM_ECO_TARGETS_V10],
            ..Default::default()
        };
        let mut ops_after = operations::squads::OpsDirectives::default();
        apply_playstyle_tilt(
            TIMING_ATTACK_HOLD_THIRD_UNTIL,
            true,
            WorkerRace::Protoss,
            false,
            false,
            true,
            &mut meta_after,
            &mut ops_after,
        );
        assert!(
            (meta_after.eco_targets[mothman::local::macro_meta::ECO_ACTIVE_BASES] - 0.50).abs()
                < 1e-6,
            "at 6:30 (8736L) Timing eco throttle must lift for 3rd-base transition"
        );
    }

    #[test]
    fn w24_zerg_suppresses_lurkers_and_boosts_aa_against_heavy_capital_or_pure_air() {
        // 1. >= 2 seen capital air units (Battlecruisers/Carriers/Tempests/BroodLords) trigger
        // heavy_air_threat even while out of vision (e.g. Tactical Jump into fog).
        assert!(zerg_heavy_air_threat(2, 0.0, 600.0));
        assert_eq!(
            zerg_lurker_comp_prob(true, true, 0.90, 0.85, 0.80, 0.72),
            0.0,
            "z_lurker must drop to 0.0 against heavy capital air (#5264889)"
        );
        let (cor_p, cor_scale) = zerg_corruptor_comp_params(true, 10, 0.40, false, 0.30);
        assert!(cor_p >= 0.95 && cor_scale >= 12.0 - 1e-6);

        // 2. Predominantly air army (>= 55% of >= 400 visible combat value) also triggers.
        assert!(zerg_heavy_air_threat(0, 600.0, 400.0));
        assert!(!zerg_heavy_air_threat(0, 200.0, 100.0)); // below 400 value floor
        assert!(!zerg_heavy_air_threat(1, 200.0, 1200.0)); // 1 capital air + heavy ground

        // 3. Normal ground-heavy ZvP honors MacroMeta directly when active (no hardcoded 0.72 floor),
        //    retaining the floor only for the !meta_active fallback (#787).
        let p_ground = zerg_lurker_comp_prob(false, true, 0.40, 0.50, 0.30, 0.72);
        assert!((p_ground - 0.425).abs() < 1e-6);
        let p_fallback = zerg_lurker_comp_prob(false, false, 0.0, 0.0, 0.0, 0.72);
        assert!((p_fallback - 0.72).abs() < 1e-6);
    }

    #[test]
    fn w25_blocked_expansion_pad_ttl_creep_target_and_hidden_detector_trigger() {
        let mut pads = Vec::new();
        record_blocked_expansion_pad(&mut pads, (30.5, 30.5), 5_000);
        assert_eq!(pads.len(), 1);
        // Deduplicates nearby repeat rejects within 6t and refreshes timestamp.
        record_blocked_expansion_pad(&mut pads, (31.0, 30.5), 5_100);
        assert_eq!(pads.len(), 1);
        assert_eq!(pads[0].1, 5_100);

        // 1. 1120L (50s) TTL retains pad past old 400L cutoff (e.g. at dt = 800L) and expires > 1120L.
        let mut w = World {
            tick: 5_900,
            ..Default::default()
        };
        retain_blocked_expansion_pads(&mut pads, &w, WorkerRace::Zerg);
        assert_eq!(pads.len(), 1, "blocked pad must persist for 50s (1120L)");
        w.tick = 6_300;
        retain_blocked_expansion_pads(&mut pads, &w, WorkerRace::Zerg);
        assert!(pads.is_empty(), "blocked pad must expire past 1120L TTL");

        // 2. Unexplained blocked pad (no visible enemy/ally overlap) triggers hidden detector need.
        let data = UnitData::default();
        assert!(suspected_hidden_pad_blocker(
            &w,
            &data,
            WorkerRace::Zerg,
            (30.5, 30.5)
        ));
        assert_eq!(own_mobile_detector_count(&w), 0);

        // 3. Terran/Protoss blocked by enemy creep targets creep edge away from home (or visible tumor),
        //    and does not early-expire while creep remains on the pad.
        let mut creep_pixels = vec![0u8; 64 * 64];
        for y in 26..42 {
            for x in 28..42 {
                creep_pixels[y * 64 + x] = 1;
            }
        }
        w.creep_map = mothman::world::CreepMap::from_pixels(64, 64, creep_pixels);
        let clear_pt =
            blocked_pad_clear_target(&w, WorkerRace::Terran, (30.5, 30.5), Some((10.0, 10.0)));
        assert!(
            (clear_pt.0 - 30.5).hypot(clear_pt.1 - 30.5) >= 5.0 && clear_pt.0 > 30.5,
            "Terran on enemy creep must aim detector/clearers toward creep source edge: {clear_pt:?}"
        );
        // Zerg is unaffected by creep.
        assert_eq!(
            blocked_pad_clear_target(&w, WorkerRace::Zerg, (30.5, 30.5), Some((10.0, 10.0))),
            (30.5, 30.5)
        );
    }

    #[test]
    fn w30_protoss_oracle_comp_prob_stops_late_rebuild_leak_and_preserves_early_harass() {
        // 1. Early harass/recon window (< 8:00, < 3 Oracles ordered) preserves 1-3 Oracle value.
        let p_early = protoss_oracle_comp_prob(7_000, true, 1, false, 0, 1, true, 0.25, 0.70, 0.10);
        assert!(
            (p_early - 0.56).abs() < 1e-6,
            "early single-Stargate Oracle harass/recon must stay active: {p_early}"
        );

        // 2. Late-game (>= 8:00) with 1 Stargate + Robo + live Observer: must stop rebuilding
        //    Oracles off cloak/burrow (e.g. Creep Tumors), intel_recon, or baseline comp_oracle.
        let p_late_with_obs =
            protoss_oracle_comp_prob(16_000, true, 1, true, 1, 3, true, 0.30, 0.80, 0.95);
        assert_eq!(
            p_late_with_obs, 0.0,
            "late-game single-Stargate with Observer must not bleed Oracles"
        );

        // 3. Even if the Observer just died (live_observers == 0) with Robo already built and
        //    3+ Oracles already ordered, let Robo make a cheap Observer instead of a 4th+ Oracle.
        let p_late_no_obs_robo =
            protoss_oracle_comp_prob(16_000, true, 1, true, 0, 3, true, 0.25, 0.60, 0.95);
        assert_eq!(
            p_late_no_obs_robo, 0.0,
            "late-game with Robo and 3+ Oracles ordered must not rebuild Oracles"
        );

        // 4. Emergency cloak detection: 1 Stargate, NO Robo, 0 Observers, < 3 Oracles ordered
        //    still allows Revelation Oracle production.
        let p_emergency =
            protoss_oracle_comp_prob(12_000, true, 1, false, 0, 1, true, 0.10, 0.20, 0.90);
        assert!(
            (p_emergency - 0.63).abs() < 1e-6,
            "emergency cloak detection without Robo/Observer must allow Oracle: {p_emergency}"
        );

        // 5. True multi-Stargate air commitment (2+ Stargates) keeps Oracle production unlocked.
        let p_multi_sg =
            protoss_oracle_comp_prob(16_000, true, 2, true, 2, 4, true, 0.35, 0.60, 0.90);
        assert!(
            (p_multi_sg - 0.48).abs() < 1e-6,
            "multi-Stargate air commitment must preserve Oracle comp/recon: {p_multi_sg}"
        );

        // 6. Fallback (!meta_active) caps single-Stargate Oracles cleanly at 2.
        assert_eq!(
            protoss_oracle_comp_prob(8_000, true, 1, false, 0, 1, false, 0.0, 0.0, 0.0),
            0.45
        );
        assert_eq!(
            protoss_oracle_comp_prob(8_000, true, 1, false, 0, 2, false, 0.0, 0.0, 0.0),
            0.0
        );
    }

    #[test]
    fn w32_queen_near_combat_scopes_transfuse_reserve_locally_and_ready_upgrades_select_cleanly() {
        let mut data = UnitData::default();
        data.units.insert(
            48,
            mothman::world::UnitType {
                ground_range: 5.0,
                ..Default::default()
            },
        );
        let mut w = World::default();
        let home_queen = mothman::world::Unit {
            tag: 1,
            kind: 126,
            x: 15.0,
            y: 15.0,
            health: 175.0,
            progress: 1.0,
            energy: 30.0,
            ..Default::default()
        };
        let distant_ally = mothman::world::Unit {
            tag: 2,
            kind: 105,
            x: 120.0,
            y: 120.0,
            health: 35.0,
            progress: 1.0,
            ..Default::default()
        };
        w.allies.insert(1, home_queen.clone());
        w.allies.insert(2, distant_ally);
        let front = std::collections::BTreeSet::from([2u64]);

        // Distant skirmish 148t away does NOT block home Queen inject at 30 energy.
        assert!(!queen_near_combat(&w, &data, &home_queen, &front));

        // Enemy Marine 12t away triggers local combat Transfuse reserve.
        w.enemies.insert(
            99,
            mothman::world::Unit {
                tag: 99,
                kind: 48,
                x: 27.0,
                y: 15.0,
                health: 45.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        assert!(queen_near_combat(&w, &data, &home_queen, &front));

        // Terran Armory ready-upgrade chain picks level 1 only when Armory is already built & idle.
        let mut veh_wep = vec![research::Project::new(
            research::Site::Structure(OpeningBuilding::Armory),
            mothman::world::Upgrade {
                id: research::TERRAN_VEHICLE_WEAPONS_1,
                ability: 855,
                minerals: 100,
                gas: 100,
            },
        )];
        let mut veh_arm = vec![research::Project::new(
            research::Site::Structure(OpeningBuilding::Armory),
            mothman::world::Upgrade {
                id: research::TERRAN_VEHICLE_AND_SHIP_ARMORS_1,
                ability: 864,
                minerals: 100,
                gas: 100,
            },
        )];
        let mut stats = Stats::default();
        assert!(
            pick_ready_upgrade_chain_step(
                &mut veh_wep,
                &mut veh_arm,
                &w,
                &mut stats,
                true,
                true,
                550,
                UpgradeChainOrder::Balanced
            )
            .is_none(),
            "must never force building an Armory when none exists"
        );
        w.allies.insert(
            50,
            mothman::world::Unit {
                tag: 50,
                kind: 29, // Armory
                health: 750.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        let Some(research::Step::Study(goal, slot)) = pick_ready_upgrade_chain_step(
            &mut veh_wep,
            &mut veh_arm,
            &w,
            &mut stats,
            true,
            true,
            550,
            UpgradeChainOrder::Balanced,
        ) else {
            panic!("expected Armory vehicle weapons 1 study step");
        };
        assert_eq!(goal.upgrade.id, research::TERRAN_VEHICLE_WEAPONS_1);
        assert_eq!(slot.producer.0, 50);
    }

    #[test]
    fn w35_protoss_forge_weapons_first_ordering_and_ready_facility_upgrade_gates() {
        use mothman::world::{Order, Unit, UnitType, Upgrade};
        let make_proj = |id, ability, minerals, gas| {
            research::Project::new(
                research::Site::Structure(OpeningBuilding::Forge),
                Upgrade {
                    id,
                    ability,
                    minerals,
                    gas,
                },
            )
        };
        let mut wep = vec![
            make_proj(research::PROTOSS_GROUND_WEAPONS_1, 1062, 100, 100),
            make_proj(research::PROTOSS_GROUND_WEAPONS_2, 1063, 150, 150),
            make_proj(research::PROTOSS_GROUND_WEAPONS_3, 1064, 200, 200),
        ];
        let mut arm = vec![
            make_proj(research::PROTOSS_GROUND_ARMOR_1, 1065, 100, 100),
            make_proj(research::PROTOSS_GROUND_ARMOR_2, 1066, 150, 150),
            make_proj(research::PROTOSS_GROUND_ARMOR_3, 1067, 200, 200),
        ];
        let data = UnitData::default();
        let mut stats = Stats::default();
        let mut w = World::default();
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: OpeningBuilding::Forge.kind(),
                health: 400.0,
                progress: 1.0,
                powered: true,
                ..Default::default()
            },
        );
        // 1 Forge, +1 Weapons done, Twilight NOT ready -> starts +1 Armor instead of idling.
        w.upgrades.push(research::PROTOSS_GROUND_WEAPONS_1);
        let Some(research::Step::Study(g_no_tw, _)) = pick_upgrade_chain_step(
            &mut wep,
            &mut arm,
            &w,
            &data,
            &mut stats,
            false,
            false,
            500,
            UpgradeChainOrder::WeaponsFirst,
        ) else {
            panic!("expected +1 Armor when Twilight is absent");
        };
        assert_eq!(g_no_tw.upgrade.id, research::PROTOSS_GROUND_ARMOR_1);

        // 1 Forge, +1 Weapons done, Twilight READY -> picks +2 Weapons ahead of +1 Armor!
        let Some(research::Step::Study(g_wep2, _)) = pick_upgrade_chain_step(
            &mut wep,
            &mut arm,
            &w,
            &data,
            &mut stats,
            true,
            true,
            500,
            UpgradeChainOrder::WeaponsFirst,
        ) else {
            panic!("expected +2 Weapons ahead of +1 Armor");
        };
        assert_eq!(g_wep2.upgrade.id, research::PROTOSS_GROUND_WEAPONS_2);

        // 2 Forges, Forge #1 researching +2 Weapons -> Forge #2 immediately picks +1 Armor in parallel!
        w.allies.get_mut(&1).unwrap().orders.push(Order {
            ability: 1063,
            ..Default::default()
        });
        w.allies.insert(
            2,
            Unit {
                tag: 2,
                kind: OpeningBuilding::Forge.kind(),
                health: 400.0,
                progress: 1.0,
                powered: true,
                ..Default::default()
            },
        );
        let Some(research::Step::Study(g_arm1, slot2)) = pick_upgrade_chain_step(
            &mut wep,
            &mut arm,
            &w,
            &data,
            &mut stats,
            true,
            true,
            500,
            UpgradeChainOrder::WeaponsFirst,
        ) else {
            panic!("expected +1 Armor in parallel on Forge #2");
        };
        assert_eq!(g_arm1.upgrade.id, research::PROTOSS_GROUND_ARMOR_1);
        assert_eq!(slot2.producer.0, 2);

        // 1 Forge, +2 Weapons done, Twilight READY -> picks +3 Weapons ahead of +1 Armor!
        w.allies.get_mut(&1).unwrap().orders.clear();
        w.upgrades.push(research::PROTOSS_GROUND_WEAPONS_2);
        let Some(research::Step::Study(g_wep3, _)) = pick_upgrade_chain_step(
            &mut wep,
            &mut arm,
            &w,
            &data,
            &mut stats,
            true,
            true,
            500,
            UpgradeChainOrder::WeaponsFirst,
        ) else {
            panic!("expected +3 Weapons ahead of +1 Armor");
        };
        assert_eq!(g_wep3.upgrade.id, research::PROTOSS_GROUND_WEAPONS_3);

        // study_adjusted_prob lifts Step::Study on positive signal, returns 0.0 on quiet model,
        // and leaves Step::Build unboosted.
        let study_step = research::Step::Study(g_wep3, slot2);
        let lifted = study_adjusted_prob(&study_step, true, 0.08, 0.06, 0.55, 0.60);
        assert!(lifted > 0.70);
        assert_eq!(
            study_adjusted_prob(&study_step, true, 0.005, 0.06, 0.55, 0.60),
            0.0
        );

        // Verify all 10 new Base75689 ready-facility upgrade eligibility gates.
        assert!(!terran_ready_facility_upgrade_eligible(
            research::BANSHEE_CLOAK,
            10_000,
            0,
            0,
            false,
            0,
            false,
            12.0
        ));
        assert!(terran_ready_facility_upgrade_eligible(
            research::BANSHEE_CLOAK,
            10_000,
            1,
            0,
            false,
            0,
            false,
            12.0
        ));
        assert!(!terran_ready_facility_upgrade_eligible(
            research::LIBERATOR_AG_RANGE,
            12_000,
            0,
            2,
            false,
            0,
            false,
            12.0
        ));
        assert!(!terran_ready_facility_upgrade_eligible(
            research::LIBERATOR_AG_RANGE,
            12_000,
            0,
            1,
            true,
            0,
            false,
            12.0
        ));
        assert!(terran_ready_facility_upgrade_eligible(
            research::LIBERATOR_AG_RANGE,
            12_000,
            0,
            2,
            true,
            0,
            false,
            12.0
        ));
        assert!(!terran_ready_facility_upgrade_eligible(
            research::HIGH_CAPACITY_BARRELS,
            9_000,
            0,
            0,
            false,
            3,
            false,
            12.0
        ));
        assert!(terran_ready_facility_upgrade_eligible(
            research::HIGH_CAPACITY_BARRELS,
            9_000,
            0,
            0,
            false,
            4,
            false,
            12.0
        ));
        assert!(!terran_ready_facility_upgrade_eligible(
            research::HI_SEC_AUTO_TRACKING,
            13_439,
            0,
            0,
            false,
            0,
            true,
            20.0
        ));
        // Bio armies (>= 8 bio) must finish +3/+3 before EngBay luxury upgrades.
        assert!(!terran_ready_facility_upgrade_eligible(
            research::HI_SEC_AUTO_TRACKING,
            14_000,
            0,
            0,
            false,
            0,
            false,
            12.0
        ));
        assert!(terran_ready_facility_upgrade_eligible(
            research::HI_SEC_AUTO_TRACKING,
            13_440,
            0,
            0,
            false,
            0,
            true,
            20.0
        ));
        assert!(terran_ready_facility_upgrade_eligible(
            research::TERRAN_BUILDING_ARMOR,
            13_440,
            0,
            0,
            false,
            0,
            true,
            20.0
        ));
        // Pure mech (< 8 bio) may still research EngBay upgrades after 10:00 without +3/+3 bio.
        assert!(terran_ready_facility_upgrade_eligible(
            research::TERRAN_BUILDING_ARMOR,
            13_440,
            0,
            0,
            false,
            0,
            false,
            4.0
        ));

        assert!(!protoss_ready_facility_upgrade_eligible(
            research::GRAVITIC_DRIVE,
            true,
            false,
            false,
            0,
            0,
            0,
            0
        ));
        assert!(protoss_ready_facility_upgrade_eligible(
            research::GRAVITIC_DRIVE,
            true,
            false,
            false,
            1,
            0,
            0,
            0
        ));
        assert!(!protoss_ready_facility_upgrade_eligible(
            research::DARK_TEMPLAR_BLINK,
            false,
            true,
            false,
            0,
            1,
            0,
            0
        ));
        assert!(protoss_ready_facility_upgrade_eligible(
            research::DARK_TEMPLAR_BLINK,
            false,
            true,
            false,
            0,
            2,
            0,
            0
        ));
        assert!(!protoss_ready_facility_upgrade_eligible(
            research::PHOENIX_RANGE,
            false,
            false,
            true,
            0,
            0,
            1,
            0
        ));
        assert!(protoss_ready_facility_upgrade_eligible(
            research::PHOENIX_RANGE,
            false,
            false,
            true,
            0,
            0,
            2,
            0
        ));
        assert!(!protoss_ready_facility_upgrade_eligible(
            research::TEMPEST_GROUND_ATTACK,
            false,
            false,
            true,
            0,
            0,
            0,
            1
        ));
        assert!(protoss_ready_facility_upgrade_eligible(
            research::TEMPEST_GROUND_ATTACK,
            false,
            false,
            true,
            0,
            0,
            0,
            2
        ));

        assert!(!zerg_ready_facility_upgrade_eligible(
            research::NEURAL_PARASITE,
            false,
            1
        ));
        assert!(!zerg_ready_facility_upgrade_eligible(
            research::NEURAL_PARASITE,
            true,
            0
        ));
        assert!(zerg_ready_facility_upgrade_eligible(
            research::NEURAL_PARASITE,
            true,
            1
        ));

        // Verify count_units_or_training counts live + in-flight training/egg/warp orders.
        let mut count_data = UnitData::default();
        count_data.units.insert(
            111,
            UnitType {
                ability: 1352,
                ..Default::default()
            },
        );
        count_data.units.insert(
            76,
            UnitType {
                ability: 920,
                ..Default::default()
            },
        );
        let mut cw = World::default();
        cw.allies.insert(
            10,
            Unit {
                tag: 10,
                kind: 103,
                health: 200.0,
                progress: 1.0,
                orders: vec![Order {
                    ability: 1352,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        cw.allies.insert(
            11,
            Unit {
                tag: 11,
                kind: 76,
                health: 40.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        cw.allies.insert(
            12,
            Unit {
                tag: 12,
                kind: 133,
                health: 500.0,
                progress: 1.0,
                orders: vec![Order {
                    ability: 1417,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        assert_eq!(
            count_units_or_training(&cw, &count_data, &[111, 127], &[103], &[111], None),
            1
        );
        assert_eq!(
            count_units_or_training(&cw, &count_data, &[76], &[62, 133], &[76], Some(1417)),
            2
        );
    }

    #[test]
    fn w36_protoss_air_excludes_oracles_and_gravitic_drive_defers_behind_etl() {
        use mothman::world::{Order, Unit, UnitType};
        // 1. Oracles (495) must NEVER count toward Protoss Air Weapons eligibility.
        let mut data = UnitData::default();
        data.units.insert(
            78,
            UnitType {
                ability: 946,
                ..Default::default()
            },
        );
        data.units.insert(
            495,
            UnitType {
                ability: 954,
                ..Default::default()
            },
        );
        data.units.insert(
            80,
            UnitType {
                ability: 950,
                ..Default::default()
            },
        );
        let mut w = World::default();
        for tag in 1..=2 {
            w.allies.insert(
                tag,
                Unit {
                    tag,
                    kind: 495, // Oracle (spell Pulsar Beam, 0 air-weapon scaling)
                    health: 100.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        w.allies.insert(
            3,
            Unit {
                tag: 3,
                kind: 78, // 1 Phoenix
                health: 120.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.insert(
            4,
            Unit {
                tag: 4,
                kind: 67, // Stargate training another Oracle (must still be excluded!)
                health: 600.0,
                progress: 1.0,
                orders: vec![Order {
                    ability: 954,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        let (cnt_oracle_heavy, invest_oracle_heavy) = protoss_air_weapon_investment(&w, &data);
        assert_eq!(cnt_oracle_heavy, 1);
        assert_eq!(invest_oracle_heavy, 250);
        assert!(cnt_oracle_heavy < 3);

        // Adding 2 Void Rays (or 1 live + 1 training on Stargate) reaches >= 3 combat air units.
        w.allies.insert(
            5,
            Unit {
                tag: 5,
                kind: 80,
                health: 150.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        w.allies.get_mut(&4).unwrap().orders.push(Order {
            ability: 950,
            ..Default::default()
        });
        let (cnt_fleet, invest_fleet) = protoss_air_weapon_investment(&w, &data);
        assert_eq!(cnt_fleet, 3);
        assert!(invest_fleet >= 600);

        // 2. Air upgrade raw prob ignores ground heads; quiet air heads suppress via model dominance.
        let quiet_air = protoss_air_upgrade_raw_prob(0.01, 0.01, 0.01);
        assert_eq!(
            mothman::local::macro_meta::ready_facility_upgrade_prob(
                true,
                quiet_air,
                mothman::local::macro_meta::RESEARCH_HEAD_BASE_RATES
                    [mothman::local::macro_meta::RES_AIR_AA_TECH],
                0.55,
                0.55,
            ),
            0.0
        );
        let active_air = protoss_air_upgrade_raw_prob(0.01, 0.02, 0.30);
        assert!(
            mothman::local::macro_meta::ready_facility_upgrade_prob(
                true,
                active_air,
                mothman::local::macro_meta::RESEARCH_HEAD_BASE_RATES
                    [mothman::local::macro_meta::RES_AIR_AA_TECH],
                0.55,
                0.55,
            ) > 0.70
        );

        // 3. GraviticDrive NEVER jumps RoboBay queue ahead of ExtendedThermalLance while
        //    Colossus exists/is pending or RoboBay has an active Colossus plan.
        assert!(!protoss_gravitic_drive_eligible(
            true, 1, false, true, false, 3, 4
        ));
        assert!(!protoss_gravitic_drive_eligible(
            true, 1, false, false, true, 3, 4
        ));
        // On 2 bases with no ETL and < 2 Archons/Immortals (even without Colossus plan) -> blocked.
        assert!(!protoss_gravitic_drive_eligible(
            true, 1, false, false, false, 2, 1
        ));
        // Once ExtendedThermalLance is complete -> allowed cleanly!
        assert!(protoss_gravitic_drive_eligible(
            true, 1, true, true, true, 2, 1
        ));
        // Non-Colossus RoboBay (e.g. Disruptor/Prism-drop) on 3+ bases or >= 2 Archons/Immortals -> allowed.
        assert!(protoss_gravitic_drive_eligible(
            true, 1, false, false, false, 3, 0
        ));
        assert!(protoss_gravitic_drive_eligible(
            true, 1, false, false, false, 2, 2
        ));
    }
}
