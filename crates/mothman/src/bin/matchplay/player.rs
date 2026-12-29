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
            Admission::Army { kind: 37 | 39, .. } => self.buildings_ordered += 1,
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
    let play_book = play_book || maxout_book.is_some();
    use mothman::defense::Directive;
    if steady && directive.replace(Directive::SteadyFire).is_some() {
        return Err("choose one combat directive".into());
    }
    let mut study = study_start
        .map(|start| study::Study::new(start, limit))
        .transpose()?;
    // Activate the book after the initial frame without collecting a second
    // per-frame study alongside the maxout checkpoints and book trace.
    let study_start = study_start.or(maxout_book.map(|_| 4));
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
    let opponent = game.opponent_requested();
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
    let mut armor_chain: Vec<research::Project> = Vec::new();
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
    let mut anchor_probe_cooldown: std::collections::BTreeMap<(u64, u32), u32> =
        std::collections::BTreeMap::new();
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
                    for id in [research::LURKER_RANGE, research::ADAPTIVE_TALONS] {
                        if let Ok(u) = game.upgrade(id) {
                            special_upgrades.push(research::Project::new(
                                research::Site::Structure(OpeningBuilding::LurkerDen),
                                u,
                            ));
                        }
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
            }
            if own == WorkerRace::Protoss && (support_tech || rush_goal) {
                blink = Some(research::Project::new(
                    research::Site::Structure(OpeningBuilding::TwilightCouncil),
                    game.upgrade(research::BLINK)?,
                ));
            }
            let home_pos = mothman::local::building::home_hall(&world).map(|h| (h.x, h.y));
            macro_tracker = Some(mothman::local::macro_meta::MacroMetaTracker::new(
                own, opponent, rush_goal, home_pos, &map,
            ));
            map_graph = Some(mothman::local::map_graph::MapGraph::from_initial_world(
                own, opponent, &world, &map,
            ));
            rush = rush_goal.then(|| rush::State::new(own));
            let defend_natural = own == WorkerRace::Protoss
                && expand
                && !rush_goal
                && opponent == Some(mothman::transport::game::Sc2Race::Zerg);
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
        let race = race.ok_or("missing initial race")?;
        let twelve_pool = pool.is_some();
        let rush_commit = rush.as_mut().and_then(|state| state.observe(world.tick));
        let macro_gas = use_gas && rush_commit.is_none();
        let rush_transition = rush
            .as_ref()
            .is_some_and(|s| s.plan_transition(race, use_gas, world.tick));
        let support_tech = support_tech || rush_transition;
        if !seen_cloak_burrow
            && (!world.hidden_enemies.is_empty()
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
        if observer.is_some() || race != WorkerRace::Protoss {
            contacts.observe(&world, &data);
        }
        let occupancy = mining.gas_occupancy(&world);
        let mut frame = macro_plan::Frame::observe(
            &world,
            &data,
            race,
            macro_gas,
            expand,
            occupancy.hidden,
            &structures,
        )?;
        frame.cap_reapers(
            stats.army_by_kind.get(&49).copied().unwrap_or(0),
            world.tick,
        );
        supply_opening.observe(&world, &data, &mut frame);
        if let Some(goal) = rush_commit {
            frame.commit_rush(&world, &data, goal)?;
        }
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
            let (danger, scouts) = threats::signals(&world, &data, &map.start_locations);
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
            threats::observe(&world, &data, &map)
        };
        frame.worker_raid = danger.workers;
        frame.observe_pull(&world, &mut pull_income);
        let threatened = danger.workers || danger.cannons || danger.rush || danger.unsafe_natural;
        let mut meta_adv = macro_meta.current();
        let rem_res_ratio = map_graph
            .as_ref()
            .map_or(1.0, |mg| mg.remaining_mineral_ratio());
        if let Some(tracker) = macro_tracker.as_mut() {
            let eval_due = world.tick % mothman::local::macro_meta::MACRO_META_STEP_LOOPS == 0;
            let past_min = world.tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK;
            if eval_due
                || (past_min
                    && macro_meta.has_model()
                    && (threatened || !world.hidden_enemies.is_empty()))
            {
                let feats = tracker.extract_features_v3(&world, &data, &structures, rem_res_ratio);
                if past_min {
                    meta_adv =
                        macro_meta.observe_v3(world.tick, threatened || feats[47] > 0.5, &feats);
                }
            }
        }
        let mut ops_directives = operations::squads::OpsDirectives::default();
        if world.tick >= mothman::local::ops_pointer::OPS_POINTER_MIN_TICK
            && let Some(mg) = map_graph.as_ref()
        {
            let ops_due = world.tick % mothman::local::ops_pointer::OPS_POINTER_STEP_LOOPS == 0;
            if ops_due || threatened {
                let (nf, gf, mask) = mg.extract_ops_features(&world, &data, &structures);
                let ops_adv = ops_pointer.observe(world.tick, threatened, &nf, &gf, &mask);
                let node_pos =
                    |opt: Option<usize>| opt.and_then(|i| mg.nodes().get(i)).map(|n| n.pos);
                ops_directives = operations::squads::OpsDirectives {
                    main_push: node_pos(ops_adv.main_push_node),
                    flank_backstab: node_pos(ops_adv.flank_backstab_node),
                    runby_target: node_pos(ops_adv.runby_target_node)
                        .or_else(|| mg.best_exposed_runby_node(&nf).map(|(_, p)| p)),
                    rally_hub: node_pos(ops_adv.rally_hub_node)
                        .or_else(|| Some(mg.safe_rally_hub(&nf, threatened))),
                    defend_anchor: node_pos(ops_adv.defend_anchor_node),
                    spot_target: node_pos(ops_adv.spot_target_node)
                        .or_else(|| mg.unheld_spot_nodes(&nf).first().map(|&(_, p)| p)),
                    reinforce_mode: if threatened {
                        mothman::local::ops_pointer::REINFORCE_DIVERT_HOME
                    } else {
                        ops_adv.reinforce_mode
                    },
                };
            }
        }
        let detect_alert = seen_cloak_burrow || meta_adv.need_mobile_detector;
        if meta_adv.need_aa {
            frame.trigger_air_warning();
        }
        if meta_adv.prefer_army {
            frame.prefer_army = true;
        }
        if meta_adv.tech_priority {
            frame.macro_tech_priority = true;
        }
        if world.tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK {
            frame.trim_workers =
                world.food_used >= 192 && (world.minerals >= 1500 || meta_adv.want_trim_workers);
            frame.remax_infra =
                world.minerals >= 1500 || world.food_used >= 180 || meta_adv.want_remax_infra;
        }
        let support_tech = support_tech
            || (meta_adv.allow_rush_transition
                && rush_commit.is_none()
                && world.tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK);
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
                threats::observe(&world, &data, &map),
                stats.lair_order,
            );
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
        if rush_commit.is_none() && support_tech && race != WorkerRace::Zerg {
            let tech = support_tech::Plan::observe(&world, &data, race)
                .ok_or("missing support tech data")?;
            tech_stats.observe(world.tick, &tech);
            frame.threatened = threatened;
            if race == WorkerRace::Terran {
                // Terran mid-game Starport -> Medivacs (54) once >= 1 Tank is completed.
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
                    let med_total = med.unit.total_units();
                    if med_total < med_target {
                        frame.medivac = Some(med);
                    }
                }
                // W09 Terran pro-unit composition counters (strictly >= 5:00):
                // VikingFighter (35), Ghost (50) + PersonalCloaking (25), WidowMine (498).
                let terran_halls = world
                    .allies
                    .values()
                    .filter(|u| {
                        matches!(u.kind, 18 | 130 | 132)
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    })
                    .count();
                if world.tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK
                    && terran_halls >= 2
                {
                    let enemy_colossus_or_heavy_air = world.enemies.values().any(|e| {
                        !e.hallucination
                            && !world.dead_units.contains(&e.tag)
                            && matches!(
                                e.kind,
                                4 | 55 | 57 | 79 | 80 | 108 | 114 | 495 | 496 | 689 | 734
                            )
                    });
                    let aa_tech_signal = meta_adv.need_aa
                        || enemy_colossus_or_heavy_air
                        || meta_adv.research_probs[mothman::local::macro_meta::RES_AIR_AA_TECH]
                            >= 0.45;
                    if (aa_tech_signal
                        || meta_adv.comp_probs[mothman::local::macro_meta::COMP_VIKING_AA] >= 0.40)
                        && let Some(vik) = support_tech::Plan::observe_viking(&world, &data)
                        && vik.unit.total_units() < 8
                    {
                        frame.comp_unit = Some(vik);
                    } else if (meta_adv.comp_probs[mothman::local::macro_meta::COMP_GHOST_EMP]
                        >= 0.35
                        || (opponent != Some(mothman::transport::game::Sc2Race::Terran)
                            && terran_halls >= 3
                            && world.tick >= 10752))
                        && let Some(gh) = support_tech::Plan::observe_ghost(&world, &data)
                        && gh.unit.total_units() < 6
                    {
                        frame.comp_unit = Some(gh);
                    } else if meta_adv.comp_probs[mothman::local::macro_meta::COMP_WIDOW_MINE]
                        >= 0.42
                        && let Some(wm) = support_tech::Plan::observe_widow_mine(&world, &data)
                        && wm.unit.total_units() < 6
                    {
                        frame.comp_unit = Some(wm);
                    }
                    // 0-supply static anchors: Sensor Tower (25), mineral-line Missile Turrets (23), or Bunker (24).
                    if terran_halls >= 3 && world.tick >= 10752 && world.vespene >= 200 {
                        frame.anchor_site = air_site::Plan::observe_anchor(
                            &world,
                            &data,
                            OpeningBuilding::SensorTower,
                            1,
                            2,
                            true,
                        );
                    }
                    if frame.anchor_site.is_none()
                        && (aa_tech_signal
                            || detect_alert
                            || (terran_halls >= 3
                                && (world.minerals >= 1200 || meta_adv.want_static_anchor)))
                    {
                        frame.anchor_site = air_site::Plan::observe_anchor(
                            &world,
                            &data,
                            OpeningBuilding::MissileTurret,
                            1,
                            6,
                            false,
                        );
                    }
                    if frame.anchor_site.is_none() && (threatened || meta_adv.want_static_anchor) {
                        frame.anchor_site = air_site::Plan::observe_anchor(
                            &world,
                            &data,
                            OpeningBuilding::Bunker,
                            1,
                            1,
                            true,
                        );
                    }
                }
                // Combat Shield (16) on Barracks Tech Lab once Stim is started/complete
                // (starts immediately if a 2nd Tech Lab is free, otherwise right after Stim).
                if (world.upgrades.contains(&research::STIM) || stats.stim_order.is_some())
                    && let Some(project) = combat_shield.as_mut()
                    && project.observe(&world, &mut stats) == research::Status::Available
                {
                    frame.extra_upgrade =
                        research::Step::observe(project.goal, &world, &data, &frame.combat);
                }
                if frame.extra_upgrade.is_none()
                    && world.tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK
                {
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
                    let stim_and_shield = world.upgrades.contains(&research::STIM)
                        && (world.upgrades.contains(&research::COMBAT_SHIELD)
                            || stats.stim_order.is_some());
                    for project in &mut special_upgrades {
                        if project.observe(&world, &mut stats) != research::Status::Available {
                            continue;
                        }
                        let eligible = match project.goal.upgrade.id {
                            research::CONCUSSIVE_SHELLS => stim_and_shield && marauder_count >= 2,
                            research::PERSONAL_CLOAKING => has_ghost_acad,
                            research::DRILLING_CLAWS => has_armory && mine_count >= 2,
                            _ => false,
                        };
                        if eligible {
                            frame.extra_upgrade = research::Step::observe_investment(
                                project.goal,
                                &world,
                                &data,
                                300,
                            );
                            if frame.extra_upgrade.is_some() {
                                break;
                            }
                        }
                    }
                }
                // Automatic Terran +1/+2/+3 Infantry Weapons & Armor via Engineering Bay(s) + Armory
                // strictly past tick 6720 (5:00) on >= 2 bases so 24/24 opening pairs stay untouched.
                if world.tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK
                    && terran_halls >= 2
                {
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
                    frame.tech_upgrade = pick_upgrade_chain_step(
                        &mut weapons_chain,
                        &mut armor_chain,
                        &world,
                        &data,
                        &mut stats,
                        has_armory,
                        has_armory,
                        bio_invest,
                    );
                    let any_t1_started_or_done = world
                        .upgrades
                        .contains(&research::TERRAN_INFANTRY_WEAPONS_1)
                        || world.upgrades.contains(&research::TERRAN_INFANTRY_ARMOR_1)
                        || world.allies.values().any(|u| {
                            u.kind == 22
                                && !u.orders.is_empty()
                                && !world.dead_units.contains(&u.tag)
                        });
                    if frame.tech_upgrade.is_none()
                        && !has_armory
                        && any_t1_started_or_done
                        && world.tick >= 8064
                    {
                        frame.tech_upgrade =
                            research::Step::build_only(OpeningBuilding::Armory, &world, &data, 1);
                    } else if frame.tech_upgrade.is_none()
                        && has_armory
                        && terran_halls >= 3
                        && world.minerals >= 400
                        && world.vespene >= 200
                    {
                        frame.tech_upgrade = research::Step::build_only(
                            OpeningBuilding::EngineeringBay,
                            &world,
                            &data,
                            2,
                        );
                    }
                }
                // Add a 2nd Barracks Tech Lab once >= 5 Barracks and Stim is started/complete
                // so Terran trains Marauders in parallel alongside Marines.
                let rax_labs = world
                    .allies
                    .values()
                    .filter(|u| {
                        u.kind == mothman::economy::BARRACKS_TECH_LAB
                            && u.health > 0.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    })
                    .count();
                if frame.sites >= 5
                    && rax_labs == 1
                    && (stats.stim_order.is_some() || world.upgrades.contains(&research::STIM))
                    && world.vespene >= 200
                {
                    frame.extra_lab =
                        mothman::economy::CombatProduction::observe_barracks_lab(&world, &data);
                }
            } else if race == WorkerRace::Protoss {
                if detect_alert
                    && let Some(obs) =
                        mothman::economy::CombatProduction::observe_observer(&world, &data)
                    && obs.total_units() < 2
                {
                    frame.detector = Some(obs);
                }
                let protoss_halls = world
                    .allies
                    .values()
                    .filter(|u| {
                        u.kind == 59
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    })
                    .count();
                if world.tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK {
                    // Unlock WarpGateResearch (84) at Cybernetics Core strictly past 5:00
                    // so 24/24 opening pairs stay untouched while full games get 4s fast warp-ins!
                    if let Some(wg) = warp_gate_research.as_mut()
                        && wg.observe(&world, &mut stats) == research::Status::Available
                    {
                        frame.extra_upgrade =
                            research::Step::observe_investment(wg.goal, &world, &data, 200);
                    }
                }
                if world.tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK
                    && protoss_halls >= 2
                {
                    let protoss_army_supply: f32 = world
                        .allies
                        .values()
                        .filter(|u| {
                            u.health > 0.
                                && u.progress >= 1.
                                && !u.hallucination
                                && !mothman::perception::worker(u)
                                && !world.dead_units.contains(&u.tag)
                        })
                        .map(|u| {
                            data.units
                                .get(&u.kind)
                                .map_or(0.0, |k| if k.structure { 0.0 } else { k.food_required })
                        })
                        .sum();
                    // Nat/3rd Shield Batteries (1910) + mineral-line Photon Cannons (66) on AA/detect/late-game.
                    let protoss_air_threat = world.enemies.values().any(|e| {
                        !e.hallucination
                            && !world.dead_units.contains(&e.tag)
                            && matches!(
                                e.kind,
                                55 | 57 | 79 | 80 | 108 | 114 | 495 | 496 | 689 | 734
                            )
                    });
                    frame.anchor_site = air_site::Plan::observe_anchor(
                        &world,
                        &data,
                        OpeningBuilding::ShieldBattery,
                        1,
                        2,
                        true,
                    );
                    if frame.anchor_site.is_none()
                        && (protoss_air_threat
                            || detect_alert
                            || (protoss_halls >= 3
                                && protoss_army_supply >= 40.0
                                && (world.minerals >= 1200 || meta_adv.want_static_anchor)))
                    {
                        frame.anchor_site = air_site::Plan::observe_anchor(
                            &world,
                            &data,
                            OpeningBuilding::PhotonCannon,
                            1,
                            6,
                            !(protoss_air_threat || detect_alert),
                        );
                    }
                    // Automatic Protoss +1/+2/+3 Ground Weapons & Armor via Forge (+ Twilight for +2/+3).
                    let has_twilight = world.allies.values().any(|u| {
                        u.kind == 65
                            && u.health > 0.
                            && u.progress >= 1.
                            && !u.hallucination
                            && !world.dead_units.contains(&u.tag)
                    });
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
                            75 => 150,
                            77 => 50,
                            83 => 275,
                            4 => 300,
                            141 => 300,
                            _ => 0,
                        })
                        .sum();
                    frame.tech_upgrade = pick_upgrade_chain_step(
                        &mut weapons_chain,
                        &mut armor_chain,
                        &world,
                        &data,
                        &mut stats,
                        has_twilight,
                        has_twilight,
                        ground_invest,
                    );
                    if frame.tech_upgrade.is_none()
                        && has_twilight
                        && protoss_halls >= 3
                        && protoss_army_supply >= 40.0
                        && world.minerals >= 400
                        && world.vespene >= 200
                    {
                        frame.tech_upgrade =
                            research::Step::build_only(OpeningBuilding::Forge, &world, &data, 2);
                    }
                    // Protoss late-game splash: Robotics Bay (70) + 3-4 Colossi (4) + Extended Thermal Lance (50)
                    // once Robotics Facility is live and (>= 3 bases or >= 7:00).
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
                    if has_robo
                        && (protoss_halls >= 3 || world.tick >= 9408)
                        && let Some(col) = support_tech::Plan::observe_colossus(&world, &data)
                    {
                        let col_total = col.unit.total_units();
                        let imm_total = tech.unit.total_units();
                        if col_total < 4
                            && (!col.building.goal_already_complete() || imm_total >= 2)
                        {
                            frame.splash = Some(col);
                        }
                        if frame.extra_upgrade.is_none()
                            && has_robo_bay
                            && (col_total >= 1 || world.vespene >= 200)
                            && let Some(project) = special_upgrades
                                .iter_mut()
                                .find(|p| p.goal.upgrade.id == research::EXTENDED_THERMAL_LANCE)
                            && project.observe(&world, &mut stats) == research::Status::Available
                        {
                            frame.extra_upgrade = research::Step::observe_investment(
                                project.goal,
                                &world,
                                &data,
                                ground_invest.max(300),
                            );
                        }
                    }
                    // W09 Protoss pro units: Warp Prism (81/136) for 4s forward warps +
                    // High Templar (75) + Psi Storm (52) + Archon Morph (gated on >= 40 army supply)!
                    if has_robo
                        && protoss_army_supply >= 40.0
                        && world.upgrades.contains(&research::WARP_GATE_RESEARCH)
                        && (protoss_halls >= 3
                            || meta_adv.comp_probs[mothman::local::macro_meta::COMP_WARP_PRISM]
                                >= 0.35)
                        && let Some(wp) = support_tech::Plan::observe_warp_prism(&world, &data)
                        && wp.unit.total_units() < 1
                    {
                        frame.comp_unit = Some(wp);
                    } else if has_twilight
                        && protoss_army_supply >= 40.0
                        && (protoss_halls >= 3
                            || world.tick >= 10080
                            || meta_adv.comp_probs
                                [mothman::local::macro_meta::COMP_HT_STORM_ARCHON]
                                >= 0.35)
                        && let Some(ht) = support_tech::Plan::observe_high_templar(&world, &data)
                        && ht.unit.total_units() < 6
                    {
                        frame.comp_unit = Some(ht);
                    }
                    if frame.extra_upgrade.is_none()
                        && has_templar_arch
                        && let Some(project) = special_upgrades
                            .iter_mut()
                            .find(|p| p.goal.upgrade.id == research::PSI_STORM)
                        && project.observe(&world, &mut stats) == research::Status::Available
                    {
                        frame.extra_upgrade = research::Step::observe_investment(
                            project.goal,
                            &world,
                            &data,
                            ground_invest.max(300),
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
            // Zerg 5-6 Queens on 2-3 bases (ZvP early-pressure anti-Adept post-contact, and
            // mid-game past 5:00 across all matchups; strictly 0 change before 5:00 w/o contact).
            if zerg_halls >= 2
                && (world.tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK
                    || (!world.enemies.is_empty()
                        && opponent == Some(mothman::transport::game::Sc2Race::Protoss)))
            {
                let q_target = if opponent == Some(mothman::transport::game::Sc2Race::Protoss)
                    || meta_adv.need_aa
                {
                    (zerg_halls as u32 + 3).clamp(5, 6)
                } else {
                    (zerg_halls as u32 + 2).clamp(4, 6)
                };
                frame.extra_queens = frame.extra_queens.max(q_target);
            }
            // Zerg Hydralisk Den (91) -> Hydralisks (107) once Lair/Hive completes (unless
            // counter_air already requested Spire/Corruptors).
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
                    // Exact completed + pending_count cap <= 2 (fixes #380 8-Overseer over-morph!)
                    if ovs.total_units() < 2 {
                        frame.detector = Some(ovs);
                    }
                } else if !has_lair && frame.roach_tech.is_none() {
                    frame.roach_tech =
                        macro_plan::roach_tech::Plan::lair(&frame, &world, &data, stats.lair_order);
                }
            }
            let has_hydra_den = world.allies.values().any(|u| {
                u.kind == 91
                    && u.health > 0.
                    && u.progress >= 1.
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
            });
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
                if !hydra.building.goal_already_complete() || hydra_total < roach_rav_total.max(4) {
                    frame.hydra = Some(hydra);
                }
            }
            // Hydralisk, Baneling, Lurker & Ultralisk special upgrades when their facilities exist.
            if world.tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK {
                for project in &mut special_upgrades {
                    if project.observe(&world, &mut stats) != research::Status::Available {
                        continue;
                    }
                    let id = project.goal.upgrade.id;
                    let eligible = match id {
                        research::GROOVED_SPINES | research::MUSCULAR_AUGMENTS => {
                            has_hydra_den && hydra_total >= 2
                        }
                        research::CENTRIFUGAL_HOOKS => {
                            has_lair
                                && world.allies.values().any(|u| {
                                    u.kind == 96
                                        && u.progress >= 1.
                                        && u.health > 0.
                                        && !world.dead_units.contains(&u.tag)
                                })
                        }
                        research::ADRENAL_GLANDS => has_hive,
                        research::LURKER_RANGE | research::ADAPTIVE_TALONS => {
                            has_hive
                                && world.allies.values().any(|u| {
                                    u.kind == 504
                                        && u.progress >= 1.
                                        && u.health > 0.
                                        && !world.dead_units.contains(&u.tag)
                                })
                        }
                        research::CHITINOUS_PLATING | research::ANABOLIC_SYNTHESIS => {
                            has_hive
                                && world.allies.values().any(|u| {
                                    u.kind == 93
                                        && u.progress >= 1.
                                        && u.health > 0.
                                        && !world.dead_units.contains(&u.tag)
                                })
                        }
                        _ => false,
                    };
                    if eligible {
                        frame.extra_upgrade = research::Step::observe_investment(
                            project.goal,
                            &world,
                            &data,
                            hydra_total.saturating_mul(100).max(300),
                        );
                        if frame.extra_upgrade.is_some() {
                            break;
                        }
                    }
                }
            }
            // Zerg Ravager (688) morphs: gated strictly AFTER Lair + Glial (started/complete) +
            // Hydralisk Den + initial Hydra backbone (>= 4 Hydras or >= 200 gas), capped at <= 4
            // alive and <= 25% of Roach+Ravager so Ravagers never starve Hydralisks or upgrades.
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
            // Zerg Evo Chamber +1/+2/+3 Missile & Carapace strictly >= 5:00 AFTER Lair
            // (keeping Lair -> Glial -> HydraliskDen strictly ahead so Lair never starves!),
            // plus a 2nd Evolution Chamber on >= 3 bases once Hydra Den is live.
            if world.tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK
                && has_lair
                && zerg_halls >= 2
                && (has_hydra_den || world.vespene >= 250)
            {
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
                frame.tech_upgrade = pick_upgrade_chain_step(
                    &mut weapons_chain,
                    &mut armor_chain,
                    &world,
                    &data,
                    &mut stats,
                    has_lair,
                    has_hive,
                    zerg_invest,
                );
                if frame.tech_upgrade.is_none()
                    && has_lair
                    && has_hydra_den
                    && zerg_halls >= 3
                    && world.minerals >= 350
                    && world.vespene >= 200
                {
                    frame.tech_upgrade = research::Step::build_only(
                        OpeningBuilding::EvolutionChamber,
                        &world,
                        &data,
                        2,
                    );
                }
            }
            // Zerg late-game splash: Lurker Den (504) + 4-5 Lurkers (502) once Lair + Hydra Den +
            // Glial + >= 3 bases + >= 7:00 + >= 6 Hydralisks.
            if has_lair
                && has_hydra_den
                && glial_ready
                && zerg_halls >= 3
                && world.tick >= 9408
                && hydra_total >= 6
                && let Some(lurk) = support_tech::Plan::observe_lurker(&world, &data)
                && lurk.unit.total_units() < 5
            {
                frame.splash = Some(lurk);
            }
            // W09 Zerg pro composition counters (strictly >= 5:00):
            // Keep Lair -> Glial -> HydraliskDen -> >= 4 Hydralisks strictly ahead of optional
            // BanelingNest / InfestationPit / Spire (except urgent observed Colossus/Capital Air).
            if world.tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK {
                let enemy_colossus_or_air = world.enemies.values().any(|e| {
                    !e.hallucination
                        && !world.dead_units.contains(&e.tag)
                        && matches!(
                            e.kind,
                            4 | 55 | 57 | 79 | 80 | 108 | 114 | 495 | 496 | 689 | 734
                        )
                });
                let hydra_backbone_ready = has_lair && has_hydra_den && hydra_total >= 4;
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
                if has_lair
                    && (enemy_colossus_or_air
                        || (hydra_backbone_ready
                            && meta_adv.comp_probs[mothman::local::macro_meta::COMP_CORRUPTOR_AA]
                                >= 0.40))
                    && let Some(cor) = support_tech::Plan::observe_corruptor(&world, &data)
                    && cor.unit.total_units() < 10
                {
                    frame.comp_unit = Some(cor);
                } else if hydra_backbone_ready
                    && zerg_halls >= 4
                    && (world.tick >= 12096
                        || meta_adv.comp_probs[mothman::local::macro_meta::COMP_VIPER_ULTRA]
                            >= 0.35
                        || meta_adv.research_probs[mothman::local::macro_meta::RES_HIVE_T3_TECH]
                            >= 0.45)
                {
                    if has_hive
                        && let Some(vip) = support_tech::Plan::observe_viper(&world, &data)
                        && vip.unit.total_units() < 3
                    {
                        frame.comp_unit = Some(vip);
                    } else if has_hive
                        && let Some(ult) = support_tech::Plan::observe_ultralisk(&world, &data)
                        && ult.unit.total_units() < 4
                    {
                        frame.comp_unit = Some(ult);
                    } else if !has_hive
                        && let Some(pit_plan) = support_tech::Plan::observe_viper(&world, &data)
                        && !pit_plan.building.goal_already_complete()
                    {
                        frame.comp_unit = Some(pit_plan);
                    }
                } else if hydra_backbone_ready
                    && live_lings >= 6
                    && (meta_adv.comp_probs[mothman::local::macro_meta::COMP_BANELING] >= 0.38
                        || (opponent == Some(mothman::transport::game::Sc2Race::Terran)
                            && zerg_halls >= 3
                            && world.tick >= 8064))
                    && let Some(bane) = support_tech::Plan::observe_baneling(&world, &data)
                    && bane.unit.total_units() < 10
                {
                    frame.comp_unit = Some(bane);
                }
                // Proactive Zerg mineral-line Spore Crawler (99) ONLY on observed air/cloak
                // threat (never starving pre-Lair economy!), plus outer Spine Crawler (98) anchors
                // when banked/trimming Drones past Lair.
                if zerg_halls >= 2 && (enemy_colossus_or_air || (has_lair && detect_alert)) {
                    frame.anchor_site = air_site::Plan::observe_anchor(
                        &world,
                        &data,
                        OpeningBuilding::SporeCrawler,
                        1,
                        6,
                        false,
                    );
                }
                if frame.anchor_site.is_none()
                    && has_lair
                    && zerg_halls >= 3
                    && (world.minerals >= 1200 || frame.trim_workers)
                {
                    frame.anchor_site = air_site::Plan::observe_anchor(
                        &world,
                        &data,
                        OpeningBuilding::SpineCrawler,
                        1,
                        6,
                        true,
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
        if play_book && study_start.is_some_and(|start| world.tick >= start) {
            let job = books.as_ref().and_then(|trace| trace.next);
            if let Some(trace) = &books {
                script.check_branch(trace.active_id());
            }
            frame.book_order = script.observe(&world, job, threatened);
            frame.prepare_book_sites(&mut script, &mut game, &world, &data, &structures)?;
        }
        if rush_commit.is_none() && (rush.is_some() || !threatened) {
            natural::prepare_workers(&world, &data, &mut frame, rush.is_some());
        }
        if race == WorkerRace::Protoss {
            frame.prepare_warps(
                &mut game,
                &world,
                &data,
                &structures,
                ops_directives.rally_hub,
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
                frame.prefer_army = decision.prefer_army;
                strategy_rows.extend(decision.row);
                Some((decision.inference, decision.mineral_rate))
            } else {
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
            } else if expand && rush_commit.is_none() {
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
        let mut decision = macro_plan::Decision::default();
        let plan = frame.reserve(
            &mut game,
            &world,
            &data,
            &mut ledger,
            &mut decision,
            (build_natural, &mut expansion),
        )?;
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
                    target: proposal
                        .order
                        .point
                        .map_or(Target::Unit(proposal.order.target), |(x, y)| {
                            Target::Point { x, y }
                        }),
                    value: support_value,
                    events: std::num::NonZeroU32::MIN,
                });
            }
            // Ground-hazard worker evacuation (Nuke 7, Storm 1, Liberator AG 8/9, Bile 11, Stasis 732):
            // immediately evacuate workers standing inside any active ground hazard circle.
            if !world.effects.is_empty()
                || world.enemies.values().any(|e| matches!(e.kind, 732 | 733))
            {
                let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
                for u in world.allies.values() {
                    if mothman::perception::worker(u)
                        && !u.flying
                        && !world.dead_units.contains(&u.tag)
                        && !slots.iter().any(|s| s.producer.0 == u.tag)
                        && mothman::defense::in_ground_hazard(&world, u)
                    {
                        let hz_pt = world
                            .effects
                            .iter()
                            .filter_map(|ef| {
                                let r = ef.ground_hazard_radius()? as f32;
                                ef.positions
                                    .iter()
                                    .copied()
                                    .find(|&(ex, ey)| (u.x - ex).hypot(u.y - ey) < r + u.radius)
                                    .map(|p| (p, r))
                            })
                            .next()
                            .or_else(|| {
                                world
                                    .enemies
                                    .values()
                                    .find(|e| {
                                        matches!(e.kind, 732 | 733)
                                            && (u.x - e.x).hypot(u.y - e.y) < 4.5 + u.radius
                                    })
                                    .map(|e| ((e.x, e.y), 4.5))
                            });
                        if let Some(((hx, hy), hr)) = hz_pt {
                            let dx = u.x - hx;
                            let dy = u.y - hy;
                            let len = dx.hypot(dy);
                            let (ux, uy) = if len > 0.05 {
                                (dx / len, dy / len)
                            } else {
                                (1.0, 0.0)
                            };
                            let step_r = hr + 2.5;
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
            }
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
            mining.propose_with_gas(&world, &data, race, &slots, &mut external);
        } else {
            mining.propose(&world, race, &slots, &mut external);
        }
        // Speeding up the starting queue spends the first boost waiting
        // for supply. Use the same observed delivery as the opening ledger.
        let macro_boost = expand
            && race == WorkerRace::Protoss
            && !guard_expansion
            && supply_opening.forecast_from.is_some();
        if boost_pair || macro_boost {
            chrono.propose(
                &world,
                macro_boost && (frame.threatened || frame.worker_raid || frame.shelter),
                &mut external,
            );
        }
        rallies.propose(&world, &data, &map, Some(&routes), &mut external);
        if let Some(hub) = ops_directives.rally_hub {
            rallies.propose_dynamic_hub(&world, hub, &mut external);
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
                scanner::propose_with_cloak(
                    &world,
                    previous.as_deref(),
                    &data,
                    detect_alert,
                    recent_scan,
                    &mut external,
                );
            }
            let start_ext = external.len();
            let excluded = siege.propose(&world, &data, &mut external);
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
            && (!world.hidden_enemies.is_empty()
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
        if pro_policy.policy.is_active() {
            army.retain(|tag| {
                world
                    .allies
                    .get(tag)
                    .is_some_and(|u| !mothman::defense::pro_policy::is_immobile_unit(u, &data))
            });
        }
        let home_pt = mothman::local::building::home_hall(&world).map(|h| (h.x, h.y));
        let push_anchor = front_clusters
            .first()
            .map(|c| c.center)
            .or(ops_directives.main_push);
        let transport_owned =
            if active && world.tick >= mothman::local::ops_pointer::OPS_POINTER_MIN_TICK {
                transport_ctrl.plan(
                    &world,
                    &data,
                    &map,
                    home_pt,
                    push_anchor,
                    ops_directives.runby_target,
                    &active_front_tags,
                    &mut external,
                )
            } else {
                std::collections::BTreeSet::new()
            };
        let squad_owned =
            if active && world.tick >= mothman::local::ops_pointer::OPS_POINTER_MIN_TICK {
                let squad_combat = if !all_combat_tags.is_empty() {
                    all_combat_tags.clone()
                } else {
                    mothman::perception::combat_units(&world, &data)
                };
                squad_mgr.plan(
                    &world,
                    &data,
                    &map,
                    home_pt,
                    &squad_combat,
                    &active_front_tags,
                    &transport_owned,
                    ops_directives,
                    &mut external,
                )
            } else {
                std::collections::BTreeSet::new()
            };
        let mut excluded_from_legacy = active_front_tags.clone();
        excluded_from_legacy.extend(&transport_owned);
        excluded_from_legacy.extend(&squad_owned);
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
            let inject_queens: Vec<u64> = if recent_pro_combat {
                free_queens
                    .iter()
                    .copied()
                    .filter(|t| world.allies.get(t).is_some_and(|q| q.energy >= 75.0))
                    .collect()
            } else {
                free_queens.clone()
            };
            if !inject_queens.is_empty() {
                inject::propose(&world, &inject_queens, &mut external);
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
                // If an expansion pad was just refused (e.g. burrowed Ling / hidden Creep Tumor),
                // dispatch the nearest detector directly to illuminate the blocked pad!
                if let Some(pad) = refused_pad
                    && world.tick >= mothman::local::macro_meta::MACRO_META_MIN_TICK
                {
                    hidden_threats.push(pad);
                }
                for det in detectors {
                    let hidden_anchor = hidden_threats.iter().copied().min_by(|a, b| {
                        let da = (a.0 - det.x).hypot(a.1 - det.y);
                        let db = (b.0 - det.x).hypot(b.1 - det.y);
                        da.total_cmp(&db)
                    });
                    let (anchor, standoff) = if let Some(pt) = hidden_anchor {
                        (Some(pt), 3.0_f32)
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
                                && o.point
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
        if let Some(pad) = refused_pad.or_else(|| {
            expansion
                .search
                .as_ref()
                .filter(|s| s.tick == world.tick && s.reachable == 0)
                .and_then(|s| s.refused_pad)
        }) && !frame.worker_raid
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
                                && (!is_hybrid || !matches!(u.kind, 82 | 126 | 129 | 893))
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
            // Guard: never let any external MOVE order touch an immobile/burrowed/sieged unit.
            for order in &mut external {
                if matches!(order.ability, 16 | 3794) {
                    order.tags.retain(|t| {
                        world.allies.get(t).is_some_and(|u| {
                            !mothman::defense::pro_policy::is_immobile_unit(u, &data)
                        })
                    });
                }
            }
            external.retain(|c| !c.tags.is_empty());
            attach_front_clusters(
                &mut groups,
                &mut directives,
                front_clusters,
                &active_front_tags,
                front_directive,
            );
        }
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
                    rallies.record(action);
                    let army = origin.is_some_and(|o| o.source == operations::ARMY);
                    routes.accepted(&world, action, army);
                    operations.record(action, army);
                }
                if !result.accepted() {
                    stats.rejection(&world, action, origin.map(|o| o.source), result.0);
                    if origin.is_some_and(|o| o.source == 1)
                        && let Action::UnitCommand {
                            tags,
                            ability,
                            target,
                            ..
                        } = action
                    {
                        if let Some(point) = world.placement_point(*target) {
                            world
                                .placement_failures
                                .record(world.tick, *ability, point, *result);
                        }
                        admitted.retain(|s| !tags.contains(&s.producer.0));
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
                    .chain(armor_chain.iter_mut())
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
        "auto_opening":auto_opening, "opponent_requested":opponent.map(|r| format!("{r:?}")),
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
        report["book_trace"] = trace.finish();
        if play_book {
            report["play_book"] = json!(shadow_book.unwrap().id);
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
) -> Option<research::Step> {
    let wep = next_upgrade_project(weapons, world, stats, tier2_ready, tier3_ready);
    let arm = next_upgrade_project(armor, world, stats, tier2_ready, tier3_ready);
    let ordered = match (wep, arm) {
        (Some((wi, wg)), Some((ai, ag))) => {
            if wi <= ai {
                [Some(wg), Some(ag)]
            } else {
                [Some(ag), Some(wg)]
            }
        }
        (Some((_, wg)), None) => [Some(wg), None],
        (None, Some((_, ag))) => [Some(ag), None],
        (None, None) => [None, None],
    };
    for goal in ordered.into_iter().flatten() {
        if let Some(step) = research::Step::observe_investment(goal, world, data, investment) {
            return Some(step);
        }
    }
    None
}

fn terminal_clock_valid(tick: u32, expected: u32) -> bool {
    tick <= expected.saturating_add(4) && tick >= expected.saturating_sub(4)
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
}
