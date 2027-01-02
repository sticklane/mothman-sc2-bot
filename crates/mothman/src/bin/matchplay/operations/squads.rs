//! Dynamic 0..N task-driven operational squad manager (ZERO hardcoded squad cap) plus
//! out-of-combat pro utility triggers (Gateway->WarpGate morph, spent-HT Archon morph,
//! Viper Consume, Nexus Battery Overcharge, and Bunker loading).
//!
//! Enforces Invariant #1 (Single Unit Owner Per Tick): every unit assigned to a dynamic squad
//! is explicitly returned in `owned_tags` so legacy `Operations` never double-commands it,
//! and any unit in `active_front_tags` or `transport_owned` stays strictly under its owner.

use mothman::{
    actions::Target,
    arbitration::Intent,
    defense::pro_policy::is_immobile_unit,
    perception::{enemy_visible, town_hall, worker},
    scheduler::Candidate,
    world::{MapInfo, Unit, UnitData, World},
};
use std::{
    collections::{BTreeMap, BTreeSet},
    num::NonZeroU32,
};

pub const SQUAD_SOURCE: u32 = 9;

const SMART: u32 = 1;
const MOVE: u32 = 16;
const ATTACK: u32 = 23;
const HALLUCINATE_PHOENIX: u32 = 154;
const SPAWN_CHANGELING: u32 = 181;
const MORPH_WARP_GATE: u32 = 1518;
const MORPH_ARCHON: u32 = 1766;
const VIPER_CONSUME: u32 = 2073;
const ORACLE_REVELATION: u32 = 2146;
const STASIS_WARD: u32 = 2505; // Live SC2 BUILD_STASISTRAP (`2503` returns ActionResult(2) NotSupported, #711)
const ADEPT_PHASE_SHIFT: u32 = 2544;
const ADEPT_SHADE_COOLDOWN_LOOPS: u32 = 264; // 11.79s > SC2 11.0s (247L) Psionic Transfer cooldown (#675)
const ORACLE_REVELATION_COOLDOWN_LOOPS: u32 = 232; // 10.36s > SC2 10.0s (224L) Revelation cooldown
const BURROW_DOWN: u32 = 3661;
const BATTERY_OVERCHARGE: u32 = 4107;
const MIN_DYNAMIC_SQUAD_TICK: u32 = 6720; // 5:00 fallback for Cheese/explicit/drills
pub const MIN_OFFENSIVE_SQUAD_ARMY_VAL: f32 = 1400.0;

type Point = (f32, f32);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SquadRole {
    FlankBackstab,
    PreStagedRunby,
    LocalDefend,
    Spot,
    Cleanup,
    BurrowBlock,
    LiberatorHarass,
}

#[derive(Clone, Debug)]
pub struct Squad {
    pub id: u32,
    pub role: SquadRole,
    pub goal: Point,
    pub waypoint: Option<Point>,
    pub members: Vec<u64>,
    pub created_tick: u32,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct OpsDirectives {
    pub main_push: Option<Point>,
    pub p_main_push: f32,
    pub flank_backstab: Option<Point>,
    pub p_flank: f32,
    pub runby_target: Option<Point>,
    pub p_runby: f32,
    pub rally_hub: Option<Point>,
    pub defend_anchor: Option<Point>,
    pub p_defend: f32,
    pub spot_target: Option<Point>,
    pub p_spot: f32,
    pub active_recon_target: Option<Point>,
    pub p_active_recon: f32,
    pub cleanup_target: Option<Point>,
    /// Ranked distinct cleanup targets (remembered structures + unscouted expansions)
    /// for multi-squad late-game victory sweeps (>= 10:00 with >= 4x army lead).
    pub cleanup_targets: [Option<Point>; 4],
    /// MacroMeta v4 learned periodic intel probabilities (`intel_probs[0..8]`).
    pub intel_changeling: f32,
    pub intel_halluc: f32,
    pub intel_shade_oracle: f32,
    pub intel_spotter: f32,
    pub intel_perimeter: f32,
    /// MacroMeta v4 continuous learned worker target (replaces hardcoded trim caps).
    pub learned_worker_target: Option<u32>,
    /// Persistently blocked expansion pad requiring clearing combat unit escort (#459).
    pub blocked_expansion_pad: Option<Point>,
    /// 0 = stream, 1 = batch_hold, 2 = divert_home
    pub reinforce_mode: u8,
}

/// Continuous force-balance opportunity cost `[0.10, 0.95]` of diverting `squad_val`
/// from the main army given current spare mobile force value (zero magic supply cutoffs!).
pub fn squad_opportunity_cost(squad_val: f32, spare_val: f32) -> f32 {
    (squad_val / (spare_val.max(0.0) + 180.0)).clamp(0.10, 0.95)
}

#[derive(Default)]
pub struct SquadManager {
    next_id: u32,
    pub squads: Vec<Squad>,
    last_overcharge_tick: u32,
    last_consume_tick: BTreeMap<u64, u32>,
    last_archon_tick: u32,
    last_halluc_tick: u32,
    last_changeling_tick: u32,
    last_oracle_recon_tick: u32,
    last_shade_recon_tick: u32,
    adept_shade_ready_at: BTreeMap<u64, u32>,
}

impl SquadManager {
    /// Record that the given Adept(s) just cast (or hit NotReady on) `ADEPT_PHASE_SHIFT (2544)`
    /// from any source (`SQUAD_SOURCE`, `shade::SOURCE`, or `pro_policy`) so recon shading
    /// never re-fires during SC2's 11.0s (247L) Psionic Transfer cooldown (#675).
    pub fn note_adept_shade_cast(&mut self, tick: u32, tags: &[u64]) {
        self.last_shade_recon_tick = self.last_shade_recon_tick.max(tick);
        let ready_at = tick.saturating_add(ADEPT_SHADE_COOLDOWN_LOOPS);
        for &tag in tags {
            let entry = self.adept_shade_ready_at.entry(tag).or_insert(0);
            *entry = (*entry).max(ready_at);
        }
    }
}

fn dist(a: Point, b: Point) -> f32 {
    (a.0 - b.0).hypot(a.1 - b.1)
}

fn alive(world: &World, u: &Unit) -> bool {
    u.tag != 0
        && u.health > 0.0
        && u.progress >= 1.0
        && !u.hallucination
        && !mothman::perception::in_stasis(u)
        && !world.dead_units.contains(&u.tag)
}

fn is_support_caster(kind: u32) -> bool {
    matches!(
        kind,
        54 | 56 | 75 | 81 | 82 | 111 | 129 | 136 | 498 | 499 | 502 | 694
    )
}

fn is_fast_raider(kind: u32) -> bool {
    matches!(kind, 9 | 53 | 73 | 76 | 105 | 311)
}

fn is_fragile_or_slow_reinf(kind: u32) -> bool {
    matches!(kind, 4 | 33 | 75 | 83 | 107 | 499 | 502 | 688)
}

fn is_spotter_unit(kind: u32) -> bool {
    matches!(kind, 48 | 73 | 105)
}

fn unit_val(kind: u32, data: &UnitData) -> f32 {
    data.units.get(&kind).map_or(75.0, |k| {
        let mut m = k.mineral_cost as f32;
        if kind == 105 {
            m *= 0.5;
        }
        (m + k.vespene_cost as f32).max(25.0)
    })
}

fn clamp_map(map: &MapInfo, (x, y): Point) -> Point {
    let ((lo_x, lo_y), (hi_x, hi_y)) = map.playable;
    let x_min = (lo_x as f32 + 2.0).min(hi_x as f32 - 2.0);
    let x_max = (hi_x as f32 - 2.0).max(x_min);
    let y_min = (lo_y as f32 + 2.0).min(hi_y as f32 - 2.0);
    let y_max = (hi_y as f32 - 2.0).max(y_min);
    (x.clamp(x_min, x_max), y.clamp(y_min, y_max))
}

fn off_axis_waypoint(map: &MapInfo, start: Point, goal: Point, side: f32) -> Point {
    let mid = ((start.0 + goal.0) * 0.5, (start.1 + goal.1) * 0.5);
    let dx = goal.0 - start.0;
    let dy = goal.1 - start.1;
    let len = dx.hypot(dy).max(1.0);
    let perp = (-dy / len, dx / len);
    let offset = (len * 0.30).clamp(12.0, 26.0) * side;
    clamp_map(map, (mid.0 + perp.0 * offset, mid.1 + perp.1 * offset))
}

impl SquadManager {
    fn alloc_id(&mut self) -> u32 {
        self.next_id = self.next_id.saturating_add(1);
        self.next_id
    }

    /// Plan dynamic 0..N operational squads and out-of-combat pro utility abilities.
    /// Strict no-op before `MIN_DYNAMIC_SQUAD_TICK` (5:00) to guarantee 24/24 opening pairs.
    /// Returns the set of unit tags exclusively commanded by `SquadManager` this tick.
    #[cfg(test)]
    #[allow(clippy::too_many_arguments)]
    pub fn plan(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        home: Option<Point>,
        all_combat_tags: &[u64],
        active_front_tags: &BTreeSet<u64>,
        transport_owned: &BTreeSet<u64>,
        directives: OpsDirectives,
        external: &mut Vec<Candidate>,
    ) -> BTreeSet<u64> {
        self.plan_with_handoff(
            world,
            data,
            map,
            home,
            all_combat_tags,
            active_front_tags,
            transport_owned,
            directives,
            world.tick >= MIN_DYNAMIC_SQUAD_TICK,
            external,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn plan_with_handoff(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        home: Option<Point>,
        all_combat_tags: &[u64],
        active_front_tags: &BTreeSet<u64>,
        transport_owned: &BTreeSet<u64>,
        directives: OpsDirectives,
        post_opening: bool,
        external: &mut Vec<Candidate>,
    ) -> BTreeSet<u64> {
        let mut owned = BTreeSet::new();
        let now = world.tick;
        let dynamic_active = post_opening || now >= MIN_DYNAMIC_SQUAD_TICK;
        if !dynamic_active {
            return owned;
        }

        // 0. Pro macro/tactical building & unit utilities (always safe past 5:00).
        self.propose_utilities(
            world,
            data,
            map,
            active_front_tags,
            transport_owned,
            directives,
            &mut owned,
            external,
        );

        // Prune dead, immobile/sieged/burrowed, or 0-weapon units and empty/expired squads.
        for sq in &mut self.squads {
            sq.members.retain(|t| {
                world.allies.get(t).is_some_and(|u| {
                    alive(world, u)
                        && !is_immobile_unit(u, data)
                        && !is_support_caster(u.kind)
                        && (matches!(
                            sq.role,
                            SquadRole::Spot | SquadRole::BurrowBlock | SquadRole::LiberatorHarass
                        ) || data
                            .units
                            .get(&u.kind)
                            .is_some_and(|k| k.ground_range > 0.0 || k.air_range > 0.0))
                })
            });
        }
        self.squads.retain(|sq| {
            !sq.members.is_empty()
                && match sq.role {
                    SquadRole::LocalDefend => now.saturating_sub(sq.created_tick) <= 336,
                    SquadRole::PreStagedRunby
                    | SquadRole::FlankBackstab
                    | SquadRole::LiberatorHarass => now.saturating_sub(sq.created_tick) <= 1008,
                    SquadRole::Cleanup => {
                        let squad_can_hit_air = sq.members.iter().any(|t| {
                            world.allies.get(t).is_some_and(|u| {
                                data.units.get(&u.kind).is_some_and(|k| k.air_range > 0.0)
                            })
                        });
                        let cleared = world.visibility(sq.goal.0, sq.goal.1) == Some(2)
                            && !world.enemies.values().any(|e| {
                                e.health > 0.0
                                    && !e.hallucination
                                    && e.cloak != 1
                                    && !matches!(e.kind, 87 | 137 | 138)
                                    && (!e.flying || squad_can_hit_air)
                                    && !world.dead_units.contains(&e.tag)
                                    && dist((e.x, e.y), sq.goal) <= 14.0
                            });
                        !cleared && now.saturating_sub(sq.created_tick) <= 1568
                    }
                    SquadRole::Spot => now.saturating_sub(sq.created_tick) <= 2016,
                    SquadRole::BurrowBlock => now.saturating_sub(sq.created_tick) <= 1344,
                }
        });

        let visible_enemies: Vec<&Unit> = world
            .enemies
            .values()
            .filter(|e| {
                e.health > 0.0
                    && !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && enemy_visible(world, e)
            })
            .collect();

        // Available pool: combat units not in active_front_tags, not owned by transport, not already in a squad.
        let mut in_squad: BTreeSet<u64> = self
            .squads
            .iter()
            .flat_map(|s| s.members.iter().copied())
            .collect();
        // Force-balanced army value calculation (replaces all hardcoded supply thresholds!).
        let own_mobile_val: f32 = all_combat_tags
            .iter()
            .filter_map(|t| world.allies.get(t))
            .filter(|u| alive(world, u) && !worker(u))
            .map(|u| unit_val(u.kind, data))
            .sum();
        let seen_enemy_val: f32 = visible_enemies
            .iter()
            .filter(|e| {
                !worker(e)
                    && data.units.get(&e.kind).is_some_and(|k| {
                        !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0)
                    })
            })
            .map(|e| unit_val(e.kind, data))
            .sum();
        let baseline_enemy_val = seen_enemy_val.max(own_mobile_val * 0.45);
        let main_reserve_factor = 0.85
            + 0.15
                * directives
                    .p_main_push
                    .max(directives.p_defend)
                    .clamp(0.0, 1.0);
        let mut spare_val = (own_mobile_val - baseline_enemy_val * main_reserve_factor).max(0.0);
        let active_side_val: f32 = self
            .squads
            .iter()
            .filter(|s| s.role != SquadRole::LocalDefend)
            .flat_map(|s| s.members.iter())
            .filter_map(|t| world.allies.get(t))
            .map(|u| unit_val(u.kind, data))
            .sum();
        spare_val = (spare_val - active_side_val).max(0.0);

        // 1. Proportionate Counter-Runby LocalDefend (0..N squads, one per raided friendly base!):
        //    Includes emerging/active Nydus Worms (142/491) as top-priority base defense triggers.
        //    Allocates ONLY nearby defenders up to 1.35x local enemy value (NEVER pulls main push!).
        let mut bases: Vec<&Unit> = world
            .allies
            .values()
            .filter(|u| town_hall(u, world) && alive(world, u))
            .collect();
        bases.sort_unstable_by_key(|u| u.tag);

        let mut defend_anchors: Vec<Point> = bases.iter().map(|b| (b.x, b.y)).collect();
        if let Some(da) = directives.defend_anchor
            && defend_anchors.iter().all(|&p| dist(p, da) > 10.0)
        {
            defend_anchors.push(da);
        }

        for bpos in defend_anchors {
            let local_threats: Vec<&Unit> = visible_enemies
                .iter()
                .copied()
                .filter(|e| {
                    dist(bpos, (e.x, e.y)) <= 16.0
                        && (matches!(e.kind, 142 | 491)
                            || data.units.get(&e.kind).is_some_and(|k| {
                                !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0)
                            }))
                })
                .collect();
            if local_threats.is_empty() {
                continue;
            }
            let threat_val: f32 = local_threats
                .iter()
                .map(|e| {
                    if matches!(e.kind, 142 | 491) {
                        600.0
                    } else {
                        unit_val(e.kind, data)
                    }
                })
                .sum();
            let goal = (local_threats[0].x, local_threats[0].y);
            let need_air = local_threats.iter().any(|e| e.flying);
            let need_ground = local_threats.iter().any(|e| !e.flying);

            // Count already-assigned LocalDefend value at this base.
            let mut assigned_val: f32 = self
                .squads
                .iter()
                .filter(|s| s.role == SquadRole::LocalDefend && dist(s.goal, bpos) <= 18.0)
                .flat_map(|s| s.members.iter())
                .filter_map(|t| world.allies.get(t))
                .map(|u| unit_val(u.kind, data))
                .sum();
            let target_val = (threat_val * 1.35).max(300.0);
            if assigned_val >= target_val {
                continue;
            }

            // Pick closest available home-side defenders within 34t (never yank distant main army!).
            let mut candidates: Vec<&Unit> = all_combat_tags
                .iter()
                .filter_map(|t| world.allies.get(t))
                .filter(|u| {
                    alive(world, u)
                        && !is_immobile_unit(u, data)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && !owned.contains(&u.tag)
                        && !in_squad.contains(&u.tag)
                        && !is_support_caster(u.kind)
                        && dist((u.x, u.y), bpos) <= 34.0
                        && data.units.get(&u.kind).is_some_and(|k| {
                            (!need_air || k.air_range > 0.0)
                                && (!need_ground || k.ground_range > 0.0)
                        })
                })
                .collect();
            candidates.sort_by(|a, b| {
                dist((a.x, a.y), bpos)
                    .total_cmp(&dist((b.x, b.y), bpos))
                    .then(a.tag.cmp(&b.tag))
            });
            let mut picked = Vec::new();
            for u in candidates {
                if assigned_val >= target_val {
                    break;
                }
                picked.push(u.tag);
                in_squad.insert(u.tag);
                assigned_val += unit_val(u.kind, data);
            }
            if !picked.is_empty() {
                let id = self.alloc_id();
                self.squads.push(Squad {
                    id,
                    role: SquadRole::LocalDefend,
                    goal,
                    waypoint: None,
                    members: picked,
                    created_tick: now,
                });
            }
        }

        // 2. Force-Balanced PreStagedRunby Squad driven by OpsPointer `p_runby` vs opportunity cost
        //    (prioritizes Dark Templars (76) & fast raiders; zero hardcoded supply cutoffs!).
        let has_runby = self
            .squads
            .iter()
            .any(|s| s.role == SquadRole::PreStagedRunby);
        let p_runby = if directives.p_runby > 0.0 {
            directives.p_runby
        } else if directives.runby_target.is_some() {
            0.35
        } else {
            0.0
        };
        // State-driven offensive squad gate (#697): replace the 5:00 (6720L) clock wall on
        // offensive splinters (`PreStagedRunby`, `FlankBackstab`, `LiberatorHarass`) with an
        // explicit post-opening + army-strength threshold (`own_mobile_val >= 1400.0`) so small
        // 4:00 armies never feed Lings while saturated post-opening armies unlock naturally.
        let offensive_army_ready = dynamic_active && own_mobile_val >= MIN_OFFENSIVE_SQUAD_ARMY_VAL;
        // Strict parity gate: never splinter off runby or flank squads unless our mobile
        // army value leads baseline enemy army value by at least 1.10x (#648).
        let parity_ok_for_splinter =
            offensive_army_ready && own_mobile_val >= baseline_enemy_val * 1.10;
        if !has_runby
            && parity_ok_for_splinter
            && p_runby > 0.0
            && let Some(rgoal) = directives.runby_target
        {
            let mut raiders: Vec<&Unit> = all_combat_tags
                .iter()
                .filter_map(|t| world.allies.get(t))
                .filter(|u| {
                    alive(world, u)
                        && !is_immobile_unit(u, data)
                        && is_fast_raider(u.kind)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && !owned.contains(&u.tag)
                        && !in_squad.contains(&u.tag)
                })
                .collect();
            // Prefer cloaked Dark Templars (76) first for mineral-line runbys, then nearest fast raiders.
            raiders.sort_by(|a, b| {
                u8::from(a.kind != 76)
                    .cmp(&u8::from(b.kind != 76))
                    .then_with(|| {
                        dist((a.x, a.y), rgoal)
                            .total_cmp(&dist((b.x, b.y), rgoal))
                            .then(a.tag.cmp(&b.tag))
                    })
            });
            let max_budget = (spare_val * 0.45).min(600.0);
            let mut picked = Vec::new();
            let mut val = 0.0_f32;
            for u in raiders {
                let uv = unit_val(u.kind, data);
                if val + uv > max_budget && !picked.is_empty() {
                    break;
                }
                picked.push(u.tag);
                val += uv;
            }
            let opp = squad_opportunity_cost(val, spare_val);
            if !picked.is_empty() && val >= 200.0 && p_runby >= opp {
                let start = world
                    .allies
                    .get(&picked[0])
                    .map_or(home.unwrap_or(rgoal), |u| (u.x, u.y));
                let wp = off_axis_waypoint(map, start, rgoal, 1.0);
                for &t in &picked {
                    in_squad.insert(t);
                }
                spare_val = (spare_val - val).max(0.0);
                let id = self.alloc_id();
                self.squads.push(Squad {
                    id,
                    role: SquadRole::PreStagedRunby,
                    goal: rgoal,
                    waypoint: Some(wp),
                    members: picked,
                    created_tick: now,
                });
            }
        }

        // 2b. Terran Liberator (689) mineral-line harass squad when `p_runby` beats opportunity cost.
        let has_lib_harass = self
            .squads
            .iter()
            .any(|s| s.role == SquadRole::LiberatorHarass);
        if !has_lib_harass
            && offensive_army_ready
            && p_runby > 0.0
            && let Some(rgoal) = directives.runby_target
            && let Some(lib) = all_combat_tags
                .iter()
                .filter_map(|t| world.allies.get(t))
                .filter(|u| {
                    u.kind == 689
                        && alive(world, u)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && !owned.contains(&u.tag)
                        && !in_squad.contains(&u.tag)
                })
                .min_by_key(|u| u.tag)
        {
            let lib_val = unit_val(689, data);
            if p_runby >= squad_opportunity_cost(lib_val, spare_val) {
                let wp = off_axis_waypoint(map, (lib.x, lib.y), rgoal, 1.0);
                in_squad.insert(lib.tag);
                spare_val = (spare_val - lib_val).max(0.0);
                let id = self.alloc_id();
                self.squads.push(Squad {
                    id,
                    role: SquadRole::LiberatorHarass,
                    goal: rgoal,
                    waypoint: Some(wp),
                    members: vec![lib.tag],
                    created_tick: now,
                });
            }
        }

        // 2c. Zerg Burrow expansion-blocking Zergling (macro armies only: never steal units
        //     from small fights or short arena drills, #484/#485).
        let has_macro_army =
            dynamic_active && !bases.is_empty() && spare_val >= 1400.0 && own_mobile_val >= 1800.0;
        if has_macro_army
            && world.upgrades.contains(&64)
            && !self.squads.iter().any(|s| s.role == SquadRole::BurrowBlock)
            && let Some(bgoal) = directives.runby_target.or(directives.spot_target)
            && !visible_enemies
                .iter()
                .any(|e| dist((e.x, e.y), bgoal) <= 10.0)
            && let Some(ling) = all_combat_tags
                .iter()
                .filter_map(|t| world.allies.get(t))
                .filter(|u| {
                    u.kind == 105
                        && alive(world, u)
                        && !u.is_burrowed
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && !owned.contains(&u.tag)
                        && !in_squad.contains(&u.tag)
                        && !visible_enemies
                            .iter()
                            .any(|e| dist((u.x, u.y), (e.x, e.y)) <= 20.0)
                })
                .min_by(|a, b| {
                    dist((a.x, a.y), bgoal)
                        .total_cmp(&dist((b.x, b.y), bgoal))
                        .then(a.tag.cmp(&b.tag))
                })
        {
            let p_blk = p_runby.max(directives.p_spot).max(0.25);
            if p_blk >= squad_opportunity_cost(unit_val(105, data), spare_val) {
                in_squad.insert(ling.tag);
                let id = self.alloc_id();
                self.squads.push(Squad {
                    id,
                    role: SquadRole::BurrowBlock,
                    goal: bgoal,
                    waypoint: None,
                    members: vec![ling.tag],
                    created_tick: now,
                });
            }
        }

        // 3. Force-Balanced FlankBackstab pincer squad driven by OpsPointer `p_flank` vs opportunity cost.
        let has_flank = self
            .squads
            .iter()
            .any(|s| s.role == SquadRole::FlankBackstab);
        let p_flank = if directives.p_flank > 0.0 {
            directives.p_flank
        } else if directives.flank_backstab.is_some() {
            0.35
        } else {
            0.0
        };
        if !has_flank
            && parity_ok_for_splinter
            && p_flank > 0.0
            && let Some(fgoal) = directives.flank_backstab
            && directives
                .main_push
                .is_none_or(|mp| dist(mp, fgoal) >= 24.0)
        {
            let mut flankers: Vec<&Unit> = all_combat_tags
                .iter()
                .filter_map(|t| world.allies.get(t))
                .filter(|u| {
                    alive(world, u)
                        && !is_immobile_unit(u, data)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && !owned.contains(&u.tag)
                        && !in_squad.contains(&u.tag)
                        && !is_support_caster(u.kind)
                        && data.units.get(&u.kind).is_some_and(|k| {
                            !k.structure && k.movement_speed >= 3.1 && k.ground_range > 0.0
                        })
                })
                .collect();
            flankers.sort_by(|a, b| {
                dist((a.x, a.y), fgoal)
                    .total_cmp(&dist((b.x, b.y), fgoal))
                    .then(a.tag.cmp(&b.tag))
            });
            let budget = (spare_val * 0.50).min(1100.0);
            let mut picked = Vec::new();
            let mut val = 0.0_f32;
            for u in flankers {
                let uv = unit_val(u.kind, data);
                if val + uv > budget && !picked.is_empty() {
                    break;
                }
                picked.push(u.tag);
                val += uv;
            }
            let opp = squad_opportunity_cost(val, spare_val);
            if !picked.is_empty() && val >= 450.0 && p_flank >= opp {
                let start = world
                    .allies
                    .get(&picked[0])
                    .map_or(home.unwrap_or(fgoal), |u| (u.x, u.y));
                let wp = off_axis_waypoint(map, start, fgoal, -1.0);
                for &t in &picked {
                    in_squad.insert(t);
                }
                spare_val = (spare_val - val).max(0.0);
                let id = self.alloc_id();
                self.squads.push(Squad {
                    id,
                    role: SquadRole::FlankBackstab,
                    goal: fgoal,
                    waypoint: Some(wp),
                    members: picked,
                    created_tick: now,
                });
            }
        }

        // 4. Force-Balanced Xel'Naga / Expansion Spotter driven by OpsPointer `p_spot` and
        //    MacroMeta v4 `intel_spotter` (Serral-style 1-3 cheap Zergling/Marine/Zealot spotters).
        //    Unlocks immediately on clean post-opening full games (live Town Hall + >= 600 army
        //    value + >= 250 spare value) while never stealing units on small tactical drills (#484, #697).
        let spot_army_ready =
            dynamic_active && !bases.is_empty() && own_mobile_val >= 600.0 && spare_val >= 250.0;
        let p_spot = if directives.p_spot > 0.0 || directives.intel_spotter > 0.0 {
            directives.p_spot.max(directives.intel_spotter * 0.85)
        } else if directives.spot_target.is_some() {
            0.30
        } else {
            0.0
        };
        let max_spotters = if directives.intel_spotter >= 0.55 {
            3
        } else {
            2
        };
        if spot_army_ready
            && p_spot > 0.0
            && let Some(sgoal) = directives.spot_target
            && !self
                .squads
                .iter()
                .any(|s| s.role == SquadRole::Spot && dist(s.goal, sgoal) <= 12.0)
            && self
                .squads
                .iter()
                .filter(|s| s.role == SquadRole::Spot)
                .count()
                < max_spotters
            && let Some(spotter) = all_combat_tags
                .iter()
                .filter_map(|t| world.allies.get(t))
                .filter(|u| {
                    alive(world, u)
                        && is_spotter_unit(u.kind)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && !owned.contains(&u.tag)
                        && !in_squad.contains(&u.tag)
                        && !visible_enemies
                            .iter()
                            .any(|e| dist((u.x, u.y), (e.x, e.y)) <= 20.0)
                })
                .min_by(|a, b| {
                    dist((a.x, a.y), sgoal)
                        .total_cmp(&dist((b.x, b.y), sgoal))
                        .then(a.tag.cmp(&b.tag))
                })
            && p_spot >= squad_opportunity_cost(unit_val(spotter.kind, data), spare_val)
        {
            in_squad.insert(spotter.tag);
            let id = self.alloc_id();
            self.squads.push(Squad {
                id,
                role: SquadRole::Spot,
                goal: sgoal,
                waypoint: None,
                members: vec![spotter.tag],
                created_tick: now,
            });
        }

        // 4b. Persistently Blocked Expansion Pad Clearer (#459): dispatch 1-2 nearest armed ground
        //     units to kill burrowed Zerglings / Creep Tumors / hidden units once illuminated.
        if let Some(bpad) = directives.blocked_expansion_pad {
            let mut clearers: Vec<&Unit> = all_combat_tags
                .iter()
                .filter_map(|t| world.allies.get(t))
                .filter(|u| {
                    alive(world, u)
                        && !is_immobile_unit(u, data)
                        && !is_support_caster(u.kind)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && !owned.contains(&u.tag)
                        && !in_squad.contains(&u.tag)
                        && dist((u.x, u.y), bpad) <= 45.0
                        && data
                            .units
                            .get(&u.kind)
                            .is_some_and(|k| !k.structure && k.ground_range > 0.0)
                })
                .collect();
            clearers.sort_by(|a, b| {
                dist((a.x, a.y), bpad)
                    .total_cmp(&dist((b.x, b.y), bpad))
                    .then(a.tag.cmp(&b.tag))
            });
            let picked: Vec<u64> = clearers
                .into_iter()
                .take(2)
                .filter(|u| {
                    dist((u.x, u.y), bpad) > 3.5
                        && u.orders.first().is_none_or(|o| {
                            o.ability != ATTACK || o.point_xy().is_none_or(|p| dist(p, bpad) > 4.0)
                        })
                })
                .map(|u| u.tag)
                .collect();
            if !picked.is_empty() {
                for &t in &picked {
                    owned.insert(t);
                }
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability: ATTACK,
                    tags: picked,
                    target: Target::Point {
                        x: bpad.0,
                        y: bpad.1,
                    },
                    value: 2,
                    events: NonZeroU32::MIN,
                });
            }
        }

        // 5. Lifted-Building Cleanup squad when enemy lifted structures are visible.
        if let Some(lifted) = visible_enemies
            .iter()
            .copied()
            .find(|e| e.flying && data.units.get(&e.kind).is_some_and(|k| k.structure))
            && !self.squads.iter().any(|s| s.role == SquadRole::Cleanup)
        {
            let lpos = (lifted.x, lifted.y);
            let aa_units: Vec<u64> = all_combat_tags
                .iter()
                .filter_map(|t| world.allies.get(t))
                .filter(|u| {
                    alive(world, u)
                        && !is_immobile_unit(u, data)
                        && !is_support_caster(u.kind)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && !owned.contains(&u.tag)
                        && !in_squad.contains(&u.tag)
                        && data.units.get(&u.kind).is_some_and(|k| k.air_range > 0.0)
                })
                .take(4)
                .map(|u| u.tag)
                .collect();
            if !aa_units.is_empty() {
                for &t in &aa_units {
                    in_squad.insert(t);
                }
                let id = self.alloc_id();
                self.squads.push(Squad {
                    id,
                    role: SquadRole::Cleanup,
                    goal: lpos,
                    waypoint: None,
                    members: aa_units,
                    created_tick: now,
                });
            }
        }

        // 5b. Victory-Cleanup Sweep (#445 / W13-v3.3 / W20): when maxed (>= 188 supply) or
        //     holding a crushing army lead and most of our army is not locked in a major front,
        //     sweep remaining remembered enemy structures & unscouted MapGraph expansion nodes.
        //     Once tick >= 10:00 (13440L) with a >= 4x crushing army lead, split excess mobile
        //     combat units across up to 3 concurrent Cleanup squads targeting distinct locations
        //     so winning games finish scattered Gateways/Pylons/Hatcheries instead of timing out.
        let maxed_sweep = world.food_used >= 188 && own_mobile_val >= 1400.0;
        let crushing_lead = own_mobile_val >= 2200.0 && seen_enemy_val * 2.5 <= own_mobile_val;
        let late_crushing_split =
            now >= 13_440 && own_mobile_val >= 1400.0 && seen_enemy_val * 4.0 <= own_mobile_val;
        let front_is_small = active_front_tags.len().saturating_mul(3) <= all_combat_tags.len();
        if (maxed_sweep || crushing_lead || late_crushing_split) && front_is_small {
            let max_cleanup_squads: usize = if late_crushing_split { 3 } else { 1 };
            let mut active_cleanup = self
                .squads
                .iter()
                .filter(|s| s.role == SquadRole::Cleanup)
                .count();
            let mut goals: Vec<Point> = directives.cleanup_targets.into_iter().flatten().collect();
            if goals.is_empty()
                && let Some(cgoal) = directives.cleanup_target
            {
                goals.push(cgoal);
            }
            let distinct_new_goals = goals
                .iter()
                .filter(|&&cgoal| {
                    !self
                        .squads
                        .iter()
                        .any(|s| s.role == SquadRole::Cleanup && dist(s.goal, cgoal) <= 14.0)
                })
                .count();
            let target_squads = active_cleanup
                .saturating_add(distinct_new_goals)
                .min(max_cleanup_squads);
            let split_multi = late_crushing_split && target_squads >= 2;
            for cgoal in goals {
                if active_cleanup >= target_squads {
                    break;
                }
                if self
                    .squads
                    .iter()
                    .any(|s| s.role == SquadRole::Cleanup && dist(s.goal, cgoal) <= 14.0)
                {
                    continue;
                }
                let mut sweepers: Vec<&Unit> = all_combat_tags
                    .iter()
                    .filter_map(|t| world.allies.get(t))
                    .filter(|u| {
                        alive(world, u)
                            && !is_immobile_unit(u, data)
                            && !is_support_caster(u.kind)
                            && !active_front_tags.contains(&u.tag)
                            && !transport_owned.contains(&u.tag)
                            && !owned.contains(&u.tag)
                            && !in_squad.contains(&u.tag)
                            && data.units.get(&u.kind).is_some_and(|k| {
                                !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0)
                            })
                    })
                    .collect();
                sweepers.sort_by(|a, b| {
                    dist((a.x, a.y), cgoal)
                        .total_cmp(&dist((b.x, b.y), cgoal))
                        .then(a.tag.cmp(&b.tag))
                });
                let take_n = if split_multi {
                    let reserve = if seen_enemy_val > 0.0 { 4 } else { 0 };
                    let avail = sweepers.len().saturating_sub(reserve);
                    let remaining_slots = target_squads.saturating_sub(active_cleanup).max(1);
                    if avail < 4 {
                        0
                    } else {
                        (avail / remaining_slots).clamp(4, 14).min(avail)
                    }
                } else if maxed_sweep {
                    (sweepers.len() / 2).clamp(8, 36).min(sweepers.len())
                } else {
                    (sweepers.len() * 2 / 5).clamp(6, 24).min(sweepers.len())
                };
                if take_n >= 4 {
                    let picked: Vec<u64> =
                        sweepers.into_iter().take(take_n).map(|u| u.tag).collect();
                    for &t in &picked {
                        in_squad.insert(t);
                    }
                    let id = self.alloc_id();
                    self.squads.push(Squad {
                        id,
                        role: SquadRole::Cleanup,
                        goal: cgoal,
                        waypoint: None,
                        members: picked,
                        created_tick: now,
                    });
                    active_cleanup += 1;
                }
            }
        }

        // 6. Reinforce batch_hold for slow/fragile units near home when OpsPointer signals
        //    batch_hold (mode == 1) and a safe rally_hub exists (macro armies only; never hold
        //    units out of short tactical fights or within 22t of visible enemies, #484/#485).
        if dynamic_active
            && !bases.is_empty()
            && own_mobile_val >= 1400.0
            && directives.reinforce_mode == 1
            && let Some(hub) = directives.rally_hub
        {
            for &tag in all_combat_tags {
                let Some(u) = world.allies.get(&tag) else {
                    continue;
                };
                if !alive(world, u)
                    || is_immobile_unit(u, data)
                    || !is_fragile_or_slow_reinf(u.kind)
                    || active_front_tags.contains(&tag)
                    || transport_owned.contains(&tag)
                    || owned.contains(&tag)
                    || in_squad.contains(&tag)
                    || visible_enemies
                        .iter()
                        .any(|e| dist((u.x, u.y), (e.x, e.y)) <= 22.0)
                {
                    continue;
                }
                if home.is_some_and(|h| dist((u.x, u.y), h) <= 32.0) {
                    owned.insert(tag);
                    if dist((u.x, u.y), hub) > 6.0
                        && u.orders.first().is_none_or(|o| {
                            o.ability != MOVE || o.point_xy().is_none_or(|p| dist(p, hub) > 3.0)
                        })
                    {
                        external.push(Candidate {
                            source: SQUAD_SOURCE,
                            intent: Intent::Routine,
                            ability: MOVE,
                            tags: vec![tag],
                            target: Target::Point { x: hub.0, y: hub.1 },
                            value: 1,
                            events: NonZeroU32::MIN,
                        });
                    }
                }
            }
        }

        // 7. Attach unarmed casters & mobile supports (HT 75, Viper 499, Infestor 111, Medivac 54,
        //    WidowMine 498, Lurker 502, Disruptor 694, Raven 56) safely behind the armed army
        //    centroid via MOVE (never ATTACK-suiciding; perception::field_army skips them!).
        let army_centroid: Option<Point> = {
            let mut sx = 0.0_f32;
            let mut sy = 0.0_f32;
            let mut n = 0usize;
            for &t in all_combat_tags {
                if let Some(u) = world.allies.get(&t)
                    && alive(world, u)
                    && !is_support_caster(u.kind)
                    && !in_squad.contains(&t)
                    && data.units.get(&u.kind).is_some_and(|k| {
                        !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0)
                    })
                {
                    sx += u.x;
                    sy += u.y;
                    n += 1;
                }
            }
            (n >= 3).then(|| (sx / n as f32, sy / n as f32))
        };
        if let Some(ac) = army_centroid {
            let escort_pt = if let Some(h) = home {
                let dx = h.0 - ac.0;
                let dy = h.1 - ac.1;
                let len = dx.hypot(dy).max(1.0);
                clamp_map(map, (ac.0 + dx / len * 4.5, ac.1 + dy / len * 4.5))
            } else {
                ac
            };
            let mut escort_tags = Vec::new();
            for &t in all_combat_tags {
                if active_front_tags.contains(&t)
                    || transport_owned.contains(&t)
                    || owned.contains(&t)
                    || in_squad.contains(&t)
                {
                    continue;
                }
                let Some(u) = world.allies.get(&t) else {
                    continue;
                };
                if alive(world, u)
                    && !is_immobile_unit(u, data)
                    && matches!(u.kind, 54 | 56 | 75 | 111 | 498 | 499 | 502 | 694)
                {
                    owned.insert(t);
                    if dist((u.x, u.y), escort_pt) > 5.0
                        && u.orders.first().is_none_or(|o| {
                            o.ability != MOVE
                                || o.point_xy().is_none_or(|p| dist(p, escort_pt) > 3.5)
                        })
                    {
                        escort_tags.push(t);
                    }
                }
            }
            if !escort_tags.is_empty() {
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability: MOVE,
                    tags: escort_tags,
                    target: Target::Point {
                        x: escort_pt.0,
                        y: escort_pt.1,
                    },
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            }
        }

        // 8. Emit movement/attack commands for every active dynamic Squad (skipping units
        //    currently handed over to ProCombatV2 active_front_tags, and NEVER issuing
        //    point-targeted ATTACK (23) to immobile/sieged/burrowed/0-weapon units!).
        self.squads.sort_unstable_by_key(|sq| sq.id);
        for sq in &mut self.squads {
            let free_members: Vec<u64> = sq
                .members
                .iter()
                .copied()
                .filter(|t| {
                    !active_front_tags.contains(t)
                        && !transport_owned.contains(t)
                        && world.allies.get(t).is_some_and(|u| {
                            alive(world, u)
                                && !is_immobile_unit(u, data)
                                && !is_support_caster(u.kind)
                        })
                })
                .collect();
            if free_members.is_empty() {
                continue;
            }
            for &t in &free_members {
                owned.insert(t);
            }
            if let Some(wp) = sq.waypoint {
                let arrived = free_members.iter().any(|t| {
                    world
                        .allies
                        .get(t)
                        .is_some_and(|u| dist((u.x, u.y), wp) <= 8.0)
                });
                if arrived {
                    sq.waypoint = None;
                }
            }
            if sq.role == SquadRole::BurrowBlock {
                if let Some(&ltag) = free_members.first()
                    && let Some(ling) = world.allies.get(&ltag)
                    && ling.kind == 105
                    && !is_immobile_unit(ling, data)
                {
                    if dist((ling.x, ling.y), sq.goal) <= 2.5 {
                        if !ling
                            .orders
                            .iter()
                            .any(|o| matches!(o.ability, BURROW_DOWN | 1390))
                        {
                            external.push(Candidate {
                                source: SQUAD_SOURCE,
                                intent: Intent::Routine,
                                // Emit Zergling-specific BurrowDown (1390) rather than generic
                                // 3661 so SC2 replay recording does not expand 1 order into 10.
                                ability: 1390,
                                tags: vec![ltag],
                                target: Target::None,
                                value: 2,
                                events: NonZeroU32::MIN,
                            });
                        }
                    } else if ling.orders.first().is_none_or(|o| {
                        o.ability != MOVE || o.point_xy().is_none_or(|p| dist(p, sq.goal) > 2.5)
                    }) {
                        external.push(Candidate {
                            source: SQUAD_SOURCE,
                            intent: Intent::Routine,
                            ability: MOVE,
                            tags: vec![ltag],
                            target: Target::Point {
                                x: sq.goal.0,
                                y: sq.goal.1,
                            },
                            value: 2,
                            events: NonZeroU32::MIN,
                        });
                    }
                }
                continue;
            }
            let (ability, target_pt) = if let Some(wp) = sq.waypoint {
                (MOVE, wp)
            } else if matches!(sq.role, SquadRole::Spot | SquadRole::LiberatorHarass) {
                (MOVE, sq.goal)
            } else {
                (ATTACK, sq.goal)
            };
            let arrive_dist = if sq.role == SquadRole::Spot { 4.5 } else { 3.5 };
            let need_cmd: Vec<u64> = free_members
                .into_iter()
                .filter(|t| {
                    world.allies.get(t).is_some_and(|u| {
                        let has_weapon = data
                            .units
                            .get(&u.kind)
                            .is_some_and(|k| k.ground_range > 0.0 || k.air_range > 0.0);
                        (ability != ATTACK || has_weapon)
                            && dist((u.x, u.y), target_pt) > arrive_dist
                            && u.orders.first().is_none_or(|o| {
                                o.ability != ability
                                    || o.point_xy()
                                        .is_none_or(|p| dist(p, target_pt) > arrive_dist)
                            })
                    })
                })
                .collect();
            if !need_cmd.is_empty() {
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability,
                    tags: need_cmd,
                    target: Target::Point {
                        x: target_pt.0,
                        y: target_pt.1,
                    },
                    value: if sq.role == SquadRole::LocalDefend {
                        3
                    } else {
                        2
                    },
                    events: NonZeroU32::MIN,
                });
            }
        }

        // 9. Active late-game worker trimming when near max & banked (>= 188 supply, >= 900m):
        //    follows MacroMeta v4's continuous learned worker target (and Terran multi-Orbital
        //    <= 54 pro trim when orbitals >= 3 && food_used >= 192 && minerals >= 1500, #485)
        //    so army supply climbs to 145-160 smoothly instead of floating 11k minerals.
        if world.food_used >= 188 && world.minerals >= 900 && now.is_multiple_of(32) {
            let orbitals = world
                .allies
                .values()
                .filter(|u| matches!(u.kind, 132 | 134) && alive(world, u))
                .count();
            let mut target_workers = if let Some(wt) = directives.learned_worker_target {
                wt.clamp(38, 74) as usize
            } else if orbitals >= 2 {
                46usize
            } else {
                58usize
            };
            if orbitals >= 3 && world.food_used >= 192 && world.minerals >= 1500 {
                let oc_cap = if world.minerals >= 3000 { 44 } else { 54 };
                target_workers = target_workers.min(oc_cap);
            } else if orbitals >= 3 && world.minerals >= 2000 {
                target_workers = target_workers.min(54);
            }
            let mut live_workers: Vec<&Unit> = world
                .allies
                .values()
                .filter(|u| {
                    worker(u)
                        && alive(world, u)
                        && !owned.contains(&u.tag)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                })
                .collect();
            let trim_goal = directives
                .main_push
                .or(directives.runby_target)
                .or(directives.cleanup_target)
                .or_else(|| {
                    visible_enemies
                        .iter()
                        .copied()
                        .min_by_key(|e| e.tag)
                        .map(|e| (e.x, e.y))
                })
                .or_else(|| {
                    let h = home?;
                    map.start_locations
                        .iter()
                        .copied()
                        .max_by(|&a, &b| dist(a, h).total_cmp(&dist(b, h)))
                });
            let min_excess = if orbitals >= 3 && world.food_used >= 192 && world.minerals >= 1500 {
                1
            } else {
                3
            };
            if live_workers.len() >= target_workers.saturating_add(min_excess)
                && let Some(raw_goal) = trim_goal
            {
                let goal = clamp_map(map, raw_goal);
                let batch = if world.minerals >= 3000 { 6 } else { 4 };
                let excess = (live_workers.len() - target_workers).min(batch);
                live_workers.sort_unstable_by_key(|u| u.tag);
                let trim_tags: Vec<u64> = live_workers
                    .into_iter()
                    .filter(|u| u.orders.first().is_none_or(|o| o.ability != ATTACK))
                    .take(excess)
                    .map(|u| u.tag)
                    .collect();
                if !trim_tags.is_empty() {
                    external.push(Candidate {
                        source: SQUAD_SOURCE,
                        intent: Intent::Routine,
                        ability: ATTACK,
                        tags: trim_tags,
                        target: Target::Point {
                            x: goal.0,
                            y: goal.1,
                        },
                        value: 1,
                        events: NonZeroU32::MIN,
                    });
                }
            }
        }

        owned
    }

    /// Pre-5:00 early utility & recon hook (called only once enemy race is resolved and
    /// pro openings are active): immediately morphs Gateways -> WarpGates once upgrade 84
    /// finishes (~3:45), triggers Battery Overcharge under early pressure, and runs Sentry
    /// Hallucinate Phoenix, Adept Shade recon, Oracle Revelation/Stasis Ward, and Overseer
    /// Changeling without touching any `0..5m` combat squad allocations.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn propose_early_recon(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        active_front_tags: &BTreeSet<u64>,
        transport_owned: &BTreeSet<u64>,
        directives: OpsDirectives,
        external: &mut Vec<Candidate>,
    ) -> BTreeSet<u64> {
        let mut owned = BTreeSet::new();
        self.propose_utilities(
            world,
            data,
            map,
            active_front_tags,
            transport_owned,
            directives,
            &mut owned,
            external,
        );
        owned
    }

    #[allow(clippy::too_many_arguments)]
    fn propose_utilities(
        &mut self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        active_front_tags: &BTreeSet<u64>,
        transport_owned: &BTreeSet<u64>,
        directives: OpsDirectives,
        owned: &mut BTreeSet<u64>,
        external: &mut Vec<Candidate>,
    ) {
        let now = world.tick;

        // (a) Protoss Gateway (62) -> WarpGate (133) auto-morph once WarpGateResearch (84) done.
        if world.upgrades.contains(&84) {
            let idle_gates: Vec<u64> = world
                .allies
                .values()
                .filter(|u| {
                    u.kind == 62
                        && alive(world, u)
                        && u.powered
                        && !u.contaminated()
                        && u.orders.is_empty()
                })
                .map(|u| u.tag)
                .collect();
            if !idle_gates.is_empty() {
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability: MORPH_WARP_GATE,
                    tags: idle_gates,
                    target: Target::None,
                    value: 2,
                    events: NonZeroU32::MIN,
                });
            }
        }

        // (b) Protoss spent-HT (< 35 energy, damaged, or pre-Storm Archon comp) -> Archon Morph (1766).
        let has_storm = world.upgrades.contains(&52);
        if now.saturating_sub(self.last_archon_tick) >= 24 {
            let mut spent_hts: Vec<&Unit> = world
                .allies
                .values()
                .filter(|u| {
                    u.kind == 75
                        && alive(world, u)
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && (!has_storm
                            || u.energy < 35.0
                            || u.health + u.shield < (u.health_max + u.shield_max) * 0.45)
                        && u.orders.first().is_none_or(|o| o.ability != MORPH_ARCHON)
                })
                .collect();
            spent_hts.sort_unstable_by_key(|u| u.tag);
            // Pick the closest eligible pair rather than only checking `(spent_hts[0], spent_hts[1])`,
            // so one stranded HT never blocks merging two adjacent HTs (and allow 28t merge radius
            // pre-Storm so two HTs warped at main/natural Pylons merge reliably, #786).
            let max_merge_dist = if has_storm { 14.0 } else { 28.0 };
            let mut best_pair: Option<(f32, u64, u64)> = None;
            for i in 0..spent_hts.len() {
                for j in (i + 1)..spent_hts.len() {
                    let a = spent_hts[i];
                    let b = spent_hts[j];
                    let d = dist((a.x, a.y), (b.x, b.y));
                    if d <= max_merge_dist
                        && best_pair.is_none_or(|(bd, ba, bb)| {
                            d.total_cmp(&bd)
                                .then_with(|| a.tag.cmp(&ba))
                                .then_with(|| b.tag.cmp(&bb))
                                .is_lt()
                        })
                    {
                        best_pair = Some((d, a.tag, b.tag));
                    }
                }
            }
            if let Some((_, a, b)) = best_pair {
                let pair = vec![a, b];
                owned.insert(a);
                owned.insert(b);
                self.last_archon_tick = now;
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability: MORPH_ARCHON,
                    tags: pair,
                    target: Target::None,
                    value: 2,
                    events: NonZeroU32::MIN,
                });
            }
        }

        // (c) Protoss Nexus Battery Overcharge (4107) on friendly Shield Battery under combat!
        // Global Nexus cooldown is 60s (1344L); skip batteries already buffed (301) and require
        // ResponseData.abilities availability so Base75689 never rejects 4107/2 NotSupported (#629).
        if data.ability_available(BATTERY_OVERCHARGE)
            && (self.last_overcharge_tick == 0
                || now.saturating_sub(self.last_overcharge_tick) >= 1344)
        {
            let ready_nexus = world
                .allies
                .values()
                .filter(|u| u.kind == 59 && alive(world, u) && u.energy >= 50.0)
                .min_by_key(|u| u.tag);
            if let Some(nexus) = ready_nexus {
                let hot_battery = world
                    .allies
                    .values()
                    .filter(|b| {
                        b.kind == 1910
                            && alive(world, b)
                            && b.powered
                            && !b.buffs.contains(&301)
                            && dist((b.x, b.y), (nexus.x, nexus.y)) <= 12.0
                            && world.enemies.values().any(|e| {
                                e.health > 0.0
                                    && !e.hallucination
                                    && !world.dead_units.contains(&e.tag)
                                    && dist((e.x, e.y), (b.x, b.y)) <= 11.0
                                    && data.units.get(&e.kind).is_some_and(|k| !k.structure)
                            })
                            && world.allies.values().any(|a| {
                                alive(world, a)
                                    && a.tag != b.tag
                                    && a.shield < a.shield_max
                                    && dist((a.x, a.y), (b.x, b.y)) <= 7.0
                            })
                    })
                    .min_by_key(|b| b.tag);
                if let Some(bat) = hot_battery {
                    self.last_overcharge_tick = now;
                    external.push(Candidate {
                        source: SQUAD_SOURCE,
                        intent: Intent::ReadyShot,
                        ability: BATTERY_OVERCHARGE,
                        tags: vec![nexus.tag],
                        target: Target::Unit(bat.tag),
                        value: 3,
                        events: NonZeroU32::MIN,
                    });
                }
            }
        }

        // (d) Zerg Viper Consume (2073) out of combat when energy < 100.
        for u in world.allies.values() {
            if u.kind == 499
                && alive(world, u)
                && u.energy < 100.0
                && !active_front_tags.contains(&u.tag)
                && self
                    .last_consume_tick
                    .get(&u.tag)
                    .is_none_or(|&t| now.saturating_sub(t) >= 160)
                && u.orders.first().is_none_or(|o| o.ability != VIPER_CONSUME)
                && let Some(host) = world
                    .allies
                    .values()
                    .filter(|b| {
                        matches!(b.kind, 86 | 90 | 100 | 101)
                            && alive(world, b)
                            && b.health >= 450.0
                    })
                    .min_by(|a, b| {
                        dist((a.x, a.y), (u.x, u.y))
                            .total_cmp(&dist((b.x, b.y), (u.x, u.y)))
                            .then(a.tag.cmp(&b.tag))
                    })
            {
                owned.insert(u.tag);
                self.last_consume_tick.insert(u.tag, now);
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability: VIPER_CONSUME,
                    tags: vec![u.tag],
                    target: Target::Unit(host.tag),
                    value: 2,
                    events: NonZeroU32::MIN,
                });
            }
        }

        // (e) Terran Bunker (24) auto-load nearby idle Marines when enemies approach within 15t.
        for bunker in world.allies.values().filter(|b| {
            b.kind == 24 && alive(world, b) && b.cargo_space_taken < b.cargo_space_max.max(4)
        }) {
            let threatened = world.enemies.values().any(|e| {
                e.health > 0.0
                    && !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && dist((e.x, e.y), (bunker.x, bunker.y)) <= 15.0
                    && data.units.get(&e.kind).is_some_and(|k| !k.structure)
            });
            if !threatened {
                continue;
            }
            let free_slots = (bunker.cargo_space_max.max(4) - bunker.cargo_space_taken) as usize;
            let loaders: Vec<u64> = world
                .allies
                .values()
                .filter(|m| {
                    m.kind == 48
                        && alive(world, m)
                        && !active_front_tags.contains(&m.tag)
                        && !transport_owned.contains(&m.tag)
                        && !owned.contains(&m.tag)
                        && dist((m.x, m.y), (bunker.x, bunker.y)) <= 8.0
                        && m.orders.first().is_none_or(|o| !o.targets_unit(bunker.tag))
                })
                .take(free_slots)
                .map(|m| m.tag)
                .collect();
            if !loaders.is_empty() {
                for &t in &loaders {
                    owned.insert(t);
                }
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability: SMART,
                    tags: loaders,
                    target: Target::Unit(bunker.tag),
                    value: 2,
                    events: NonZeroU32::MIN,
                });
            }
        }

        // (f) Protoss Sentry (77) Hallucinate Phoenix (154) periodic active recon driven by
        //     MacroMeta v4 `intel_halluc` + OpsPointer v2 `active_recon_target` (zero hardcoded timer!).
        let recon_goal = directives
            .active_recon_target
            .or(directives.spot_target)
            .or(directives.runby_target)
            .or(directives.main_push);
        let recon_dark = recon_goal.is_some_and(|g| world.visibility(g.0, g.1) != Some(2));
        let mut scout_phx: Vec<&Unit> = world
            .allies
            .values()
            .filter(|u| {
                u.kind == 78
                    && u.hallucination
                    && u.health > 0.0
                    && !world.dead_units.contains(&u.tag)
            })
            .collect();
        scout_phx.sort_unstable_by_key(|u| u.tag);
        let recon_boost = if directives.p_active_recon >= 0.45 {
            0.05
        } else {
            0.0
        };
        let want_halluc = if directives.intel_halluc > 0.0 {
            directives.intel_halluc + recon_boost >= 0.22
                && recon_dark
                && now.saturating_sub(self.last_halluc_tick) >= 48
        } else {
            now.saturating_sub(self.last_halluc_tick) >= 672
        };
        if scout_phx.is_empty()
            && want_halluc
            && let Some(sentry) = world
                .allies
                .values()
                .filter(|u| {
                    u.kind == 77
                        && alive(world, u)
                        && u.energy
                            >= if directives.intel_halluc >= 0.50 {
                                75.0
                            } else {
                                100.0
                            }
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && !owned.contains(&u.tag)
                })
                .min_by_key(|u| u.tag)
        {
            self.last_halluc_tick = now;
            external.push(Candidate {
                source: SQUAD_SOURCE,
                intent: Intent::Routine,
                ability: HALLUCINATE_PHOENIX,
                tags: vec![sentry.tag],
                target: Target::None,
                value: 2,
                events: NonZeroU32::MIN,
            });
        } else if !scout_phx.is_empty()
            && let Some(goal) = recon_goal
        {
            let tags: Vec<u64> = scout_phx
                .into_iter()
                .filter(|p| {
                    dist((p.x, p.y), goal) > 5.0
                        && p.orders.first().is_none_or(|o| {
                            o.ability != MOVE || o.point_xy().is_none_or(|pt| dist(pt, goal) > 5.0)
                        })
                })
                .map(|p| p.tag)
                .collect();
            if !tags.is_empty() {
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability: MOVE,
                    tags,
                    target: Target::Point {
                        x: goal.0,
                        y: goal.1,
                    },
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            }
        }

        // (g) Zerg Overseer (129) Spawn Changeling (181) + Changeling (12..=17) steering onto
        //     `active_recon_target`, driven by MacroMeta v4 `intel_changeling` (#457).
        let mut changelings: Vec<&Unit> = world
            .allies
            .values()
            .filter(|u| {
                matches!(u.kind, 12..=17) && u.health > 0.0 && !world.dead_units.contains(&u.tag)
            })
            .collect();
        changelings.sort_unstable_by_key(|u| u.tag);
        if changelings.is_empty()
            && directives.intel_changeling + recon_boost >= 0.22
            && recon_dark
            && now.saturating_sub(self.last_changeling_tick) >= 48
            && let Some(overseer) = world
                .allies
                .values()
                .filter(|u| {
                    u.kind == 129
                        && alive(world, u)
                        && u.energy >= 50.0
                        && !active_front_tags.contains(&u.tag)
                        && !transport_owned.contains(&u.tag)
                        && !owned.contains(&u.tag)
                        && changeling_spawn_clear(world, data, map, u.x, u.y)
                })
                .max_by(|a, b| a.energy.total_cmp(&b.energy).then(b.tag.cmp(&a.tag)))
        {
            self.last_changeling_tick = now;
            external.push(Candidate {
                source: SQUAD_SOURCE,
                intent: Intent::Routine,
                ability: SPAWN_CHANGELING,
                tags: vec![overseer.tag],
                target: Target::None,
                value: 2,
                events: NonZeroU32::MIN,
            });
        } else if !changelings.is_empty()
            && let Some(goal) = recon_goal
        {
            let tags: Vec<u64> = changelings
                .into_iter()
                .filter(|c| {
                    owned.insert(c.tag);
                    dist((c.x, c.y), goal) > 5.0
                        && c.orders.first().is_none_or(|o| {
                            o.ability != MOVE || o.point_xy().is_none_or(|pt| dist(pt, goal) > 5.0)
                        })
                })
                .map(|c| c.tag)
                .collect();
            if !tags.is_empty() {
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability: MOVE,
                    tags,
                    target: Target::Point {
                        x: goal.0,
                        y: goal.1,
                    },
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            }
        }

        // (h) Zerg Overlord (106) vision perimeter spread onto safe unheld `spot_target`,
        //     driven by MacroMeta v4 `intel_perimeter` (peels away from any observed AA).
        if directives.intel_perimeter >= 0.38
            && let Some(sgoal) = directives.spot_target.or(directives.active_recon_target)
        {
            let already_covered = world
                .allies
                .values()
                .any(|u| alive(world, u) && dist((u.x, u.y), sgoal) <= 12.0);
            let aa_near_goal = world.enemies.values().any(|e| {
                e.health > 0.0
                    && !e.hallucination
                    && !world.dead_units.contains(&e.tag)
                    && dist((e.x, e.y), sgoal) <= 14.0
                    && data.units.get(&e.kind).is_some_and(|k| k.air_range > 0.0)
            });
            if !already_covered && !aa_near_goal {
                let ov = world
                    .allies
                    .values()
                    .filter(|u| {
                        u.kind == 106
                            && alive(world, u)
                            && u.health >= u.health_max * 0.90
                            && u.orders.is_empty()
                            && !owned.contains(&u.tag)
                            && !world.enemies.values().any(|e| {
                                e.health > 0.0
                                    && !e.hallucination
                                    && dist((e.x, e.y), (u.x, u.y)) <= 12.0
                                    && data.units.get(&e.kind).is_some_and(|k| k.air_range > 0.0)
                            })
                    })
                    .min_by(|a, b| {
                        dist((a.x, a.y), sgoal)
                            .total_cmp(&dist((b.x, b.y), sgoal))
                            .then(a.tag.cmp(&b.tag))
                    });
                if let Some(ov) = ov {
                    owned.insert(ov.tag);
                    external.push(Candidate {
                        source: SQUAD_SOURCE,
                        intent: Intent::Routine,
                        ability: MOVE,
                        tags: vec![ov.tag],
                        target: Target::Point {
                            x: sgoal.0,
                            y: sgoal.1,
                        },
                        value: 1,
                        events: NonZeroU32::MIN,
                    });
                }
            }
        }

        // (i) Protoss Adept Shade (`2544` / `801`) & Oracle (`495`) Revelation (`2146`) /
        //     Stasis Ward (`2505`) periodic recon driven by MacroMeta v4 `intel_shade_oracle`.
        self.adept_shade_ready_at
            .retain(|tag, _| world.allies.contains_key(tag) && !world.dead_units.contains(tag));
        if directives.intel_shade_oracle >= 0.35
            && let Some(rgoal) = recon_goal
        {
            let any_live_shade = world
                .allies
                .values()
                .any(|u| u.kind == 801 && u.health > 0.0 && !world.dead_units.contains(&u.tag));
            // Steer any active non-front AdeptPhaseShift (801) toward `active_recon_target`.
            let shade_tags: Vec<u64> = world
                .allies
                .values()
                .filter(|u| {
                    u.kind == 801
                        && u.health > 0.0
                        && !world.dead_units.contains(&u.tag)
                        && !active_front_tags.contains(&u.tag)
                        && dist((u.x, u.y), rgoal) > 4.0
                        && u.orders.first().is_none_or(|o| {
                            o.ability != MOVE || o.point_xy().is_none_or(|pt| dist(pt, rgoal) > 4.0)
                        })
                })
                .map(|u| u.tag)
                .collect();
            if !shade_tags.is_empty() {
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability: MOVE,
                    tags: shade_tags,
                    target: Target::Point {
                        x: rgoal.0,
                        y: rgoal.1,
                    },
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            } else if !any_live_shade
                && recon_dark
                && (self.last_shade_recon_tick == 0
                    || now.saturating_sub(self.last_shade_recon_tick) >= ADEPT_SHADE_COOLDOWN_LOOPS)
                && let Some(adept) = world
                    .allies
                    .values()
                    .filter(|u| {
                        u.kind == 311
                            && alive(world, u)
                            && !active_front_tags.contains(&u.tag)
                            && !transport_owned.contains(&u.tag)
                            && !owned.contains(&u.tag)
                            && self
                                .adept_shade_ready_at
                                .get(&u.tag)
                                .is_none_or(|&ready_at| now >= ready_at)
                            && !u.orders.iter().any(|o| o.ability == ADEPT_PHASE_SHIFT)
                            && dist((u.x, u.y), rgoal) <= 26.0
                    })
                    .min_by(|a, b| {
                        dist((a.x, a.y), rgoal)
                            .total_cmp(&dist((b.x, b.y), rgoal))
                            .then(a.tag.cmp(&b.tag))
                    })
            {
                self.note_adept_shade_cast(now, &[adept.tag]);
                external.push(Candidate {
                    source: SQUAD_SOURCE,
                    intent: Intent::Routine,
                    ability: ADEPT_PHASE_SHIFT,
                    tags: vec![adept.tag],
                    target: Target::Point {
                        x: rgoal.0,
                        y: rgoal.1,
                    },
                    value: 1,
                    events: NonZeroU32::MIN,
                });
            }

            // Idle non-front Oracle (495): cast Revelation (2146) on visible enemy army cluster
            // or place Stasis Ward (2505) at a clear unguarded `spot_target` chokepoint/expansion.
            if (self.last_oracle_recon_tick == 0
                || now.saturating_sub(self.last_oracle_recon_tick)
                    >= ORACLE_REVELATION_COOLDOWN_LOOPS)
                && let Some(oracle) = world
                    .allies
                    .values()
                    .filter(|u| {
                        u.kind == 495
                            && alive(world, u)
                            && u.energy >= 50.0
                            && !active_front_tags.contains(&u.tag)
                            && !transport_owned.contains(&u.tag)
                            && !owned.contains(&u.tag)
                            && !u
                                .orders
                                .iter()
                                .any(|o| o.ability == ORACLE_REVELATION || o.ability == STASIS_WARD)
                    })
                    .min_by_key(|u| u.tag)
            {
                let rev_target = world
                    .enemies
                    .values()
                    .filter(|e| {
                        e.health > 0.0
                            && !e.hallucination
                            && !world.dead_units.contains(&e.tag)
                            && !worker(e)
                            && dist((e.x, e.y), (oracle.x, oracle.y)) <= 9.0
                    })
                    .min_by_key(|e| e.tag);
                if let Some(et) = rev_target
                    && oracle
                        .ready
                        .as_ref()
                        .is_none_or(|r| r.contains(&ORACLE_REVELATION))
                {
                    self.last_oracle_recon_tick = now;
                    external.push(Candidate {
                        source: SQUAD_SOURCE,
                        intent: Intent::Routine,
                        ability: ORACLE_REVELATION,
                        tags: vec![oracle.tag],
                        target: Target::Point { x: et.x, y: et.y },
                        value: 2,
                        events: NonZeroU32::MIN,
                    });
                } else if let Some(sgoal) = directives.spot_target
                    && dist((oracle.x, oracle.y), sgoal) <= 6.0
                    && !oracle.buffs.contains(&110)
                    && oracle
                        .ready
                        .as_ref()
                        .is_none_or(|r| r.contains(&STASIS_WARD))
                    && !world
                        .allies
                        .values()
                        .any(|t| t.kind == 732 && alive(world, t) && dist((t.x, t.y), sgoal) <= 6.0)
                    && let Some(place_pt) =
                        find_stasis_ward_site(world, data, map, (oracle.x, oracle.y), sgoal)
                {
                    self.last_oracle_recon_tick = now;
                    external.push(Candidate {
                        source: SQUAD_SOURCE,
                        intent: Intent::Routine,
                        ability: STASIS_WARD,
                        tags: vec![oracle.tag],
                        target: Target::Point {
                            x: place_pt.0,
                            y: place_pt.1,
                        },
                        value: 2,
                        events: NonZeroU32::MIN,
                    });
                }
            }
        }
    }
}

/// Guard `SPAWN_CHANGELING (181)` so an Overseer never casts over unpathable/edge terrain,
/// cliffs, buildings, minerals, or geysers (`ActionResult(41) CantFindPlacementLocation`, #661).
fn changeling_spawn_clear(world: &World, data: &UnitData, map: &MapInfo, x: f32, y: f32) -> bool {
    for (dx, dy) in [
        (0.0_f32, 0.0_f32),
        (1.5, 0.0),
        (-1.5, 0.0),
        (0.0, 1.5),
        (0.0, -1.5),
        (1.06, 1.06),
        (-1.06, 1.06),
        (1.06, -1.06),
        (-1.06, -1.06),
    ] {
        if !map.pathable(x + dx, y + dy) {
            return false;
        }
    }
    let blocks_landing = |u: &Unit| -> bool {
        !u.flying
            && !u.lifted()
            && !world.dead_units.contains(&u.tag)
            && (u.mineral_contents > 0
                || u.vespene_contents > 0
                || data.units.get(&u.kind).is_some_and(|k| k.structure))
            && (u.x - x).hypot(u.y - y) < u.radius.max(0.75) + 1.0
    };
    !world.allies.values().any(blocks_landing)
        && !world.enemies.values().any(blocks_landing)
        && !world.neutral.values().any(blocks_landing)
}

/// Guard `BUILD_STASISTRAP (2505)` against unbuildable/unpathable tiles, ramps, buildings,
/// ground units, minerals, geysers, and existing Stasis Wards so Oracle recon placement never
/// triggers `2503/2` or `2505/44` rejects (#711, #729).
fn stasis_ward_site_clear(world: &World, data: &UnitData, map: &MapInfo, x: f32, y: f32) -> bool {
    if !map.buildable_or_pathable(x, y) || !map.pathable(x, y) {
        return false;
    }
    for (dx, dy) in [(0.75_f32, 0.0), (-0.75, 0.0), (0.0, 0.75), (0.0, -0.75)] {
        if !map.pathable(x + dx, y + dy) {
            return false;
        }
    }
    let blocks_ward = |u: &Unit| -> bool {
        !u.flying
            && !u.lifted()
            && !world.dead_units.contains(&u.tag)
            && (u.health > 0.0
                || u.mineral_contents > 0
                || u.vespene_contents > 0
                || data.units.get(&u.kind).is_some_and(|k| k.structure))
            && (u.x - x).hypot(u.y - y) < u.radius.max(0.5) + 0.75
    };
    !world.allies.values().any(blocks_ward)
        && !world.enemies.values().any(blocks_ward)
        && !world.neutral.values().any(blocks_ward)
}

fn find_stasis_ward_site(
    world: &World,
    data: &UnitData,
    map: &MapInfo,
    oracle_pos: Point,
    goal: Point,
) -> Option<Point> {
    const OFFSETS: [(f32, f32); 9] = [
        (0.0, 0.0),
        (1.0, 0.0),
        (-1.0, 0.0),
        (0.0, 1.0),
        (0.0, -1.0),
        (1.0, 1.0),
        (-1.0, 1.0),
        (1.0, -1.0),
        (-1.0, -1.0),
    ];
    for (dx, dy) in OFFSETS {
        let cx = (goal.0 + dx).floor() + 0.5;
        let cy = (goal.1 + dy).floor() + 0.5;
        if dist(oracle_pos, (cx, cy)) <= 6.5 && stasis_ward_site_clear(world, data, map, cx, cy) {
            return Some((cx, cy));
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::UnitType;

    fn open_map() -> MapInfo {
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff; 32]);
        MapInfo::decode(&raw).unwrap()
    }

    fn unit(tag: u64, kind: u32, x: f32, y: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            y,
            health: 100.0,
            health_max: 100.0,
            shield: 50.0,
            shield_max: 50.0,
            powered: true,
            progress: 1.0,
            ..Default::default()
        }
    }

    #[test]
    fn proportionate_local_defend_never_pulls_distant_main_push_and_fires_utilities() {
        let map = open_map();
        let mut data = UnitData::default();
        data.units.insert(
            74,
            UnitType {
                mineral_cost: 125,
                vespene_cost: 50,
                food_required: 2.0,
                ground_range: 6.0,
                air_range: 6.0,
                movement_speed: 4.13,
                ..Default::default()
            },
        );
        data.units.insert(
            105,
            UnitType {
                mineral_cost: 50,
                food_required: 0.5,
                ground_range: 0.1,
                movement_speed: 4.13,
                ..Default::default()
            },
        );
        let mut w = World {
            tick: 7000,
            upgrades: [84].into_iter().collect(),
            ..Default::default()
        };
        // Home base at (10,10) raided by 2 Zerglings
        w.allies.insert(1, unit(1, 59, 10.0, 10.0));
        w.allies.insert(2, unit(2, 62, 12.0, 10.0)); // Idle Gateway -> WarpGate
        // 3 home Stalkers + 2 distant Stalkers across the map at (120,120)
        w.allies.insert(10, unit(10, 74, 14.0, 10.0));
        w.allies.insert(11, unit(11, 74, 15.0, 10.0));
        w.allies.insert(12, unit(12, 74, 16.0, 10.0));
        w.allies.insert(20, unit(20, 74, 120.0, 120.0));
        w.allies.insert(21, unit(21, 74, 121.0, 120.0));
        // 2 spent HTs (< 35 energy) -> Archon morph
        let mut ht1 = unit(30, 75, 20.0, 20.0);
        ht1.energy = 10.0;
        let mut ht2 = unit(31, 75, 22.0, 20.0);
        ht2.energy = 20.0;
        w.allies.insert(30, ht1);
        w.allies.insert(31, ht2);
        // 2 enemy Zerglings raiding home
        w.enemies.insert(100, unit(100, 105, 11.0, 11.0));
        w.enemies.insert(101, unit(101, 105, 11.5, 11.0));

        let mut mgr = SquadManager::default();
        let mut ext = Vec::new();
        let owned = mgr.plan(
            &w,
            &data,
            &map,
            Some((10.0, 10.0)),
            &[10, 11, 12, 20, 21, 30, 31],
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives::default(),
            &mut ext,
        );
        assert!(owned.contains(&10), "home defender should respond to raid");
        assert!(
            !owned.contains(&20),
            "distant main army must NEVER be pulled for 2 lings"
        );
        assert!(
            !owned.contains(&21),
            "distant main army must NEVER be pulled for 2 lings"
        );
        assert!(ext.iter().any(|c| c.ability == MORPH_WARP_GATE));
        assert!(ext.iter().any(|c| c.ability == MORPH_ARCHON));
    }

    #[test]
    fn opening_guard_keeps_squad_manager_noop_before_5m() {
        let map = open_map();
        let data = UnitData::default();
        let mut w = World {
            tick: 6716,
            upgrades: [84].into_iter().collect(),
            ..Default::default()
        };
        w.allies.insert(2, unit(2, 62, 12.0, 10.0));
        let mut mgr = SquadManager::default();
        let mut ext = Vec::new();
        let owned = mgr.plan(
            &w,
            &data,
            &map,
            Some((10.0, 10.0)),
            &[],
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives::default(),
            &mut ext,
        );
        assert!(owned.is_empty());
        assert!(ext.is_empty());
    }

    #[test]
    fn squads_never_issue_point_attack_to_sieged_tanks_or_medivacs() {
        let map = open_map();
        let mut data = UnitData::default();
        data.units.insert(
            32,
            UnitType {
                ground_range: 13.0,
                movement_speed: 0.0,
                food_required: 3.0,
                ..Default::default()
            },
        );
        data.units.insert(
            54,
            UnitType {
                movement_speed: 3.5,
                food_required: 2.0,
                ..Default::default()
            },
        );
        data.units.insert(
            105,
            UnitType {
                ground_range: 0.1,
                movement_speed: 4.13,
                ..Default::default()
            },
        );
        let mut w = World {
            tick: 7000,
            ..Default::default()
        };
        w.allies.insert(1, unit(1, 18, 10.0, 10.0));
        w.allies.insert(10, unit(10, 32, 14.0, 10.0)); // Sieged Tank
        w.allies.insert(11, unit(11, 54, 14.0, 11.0)); // Medivac
        w.enemies.insert(100, unit(100, 105, 11.0, 11.0));
        let mut mgr = SquadManager::default();
        mgr.squads.push(Squad {
            id: 1,
            role: SquadRole::LocalDefend,
            goal: (40.0, 40.0),
            waypoint: None,
            members: vec![10, 11],
            created_tick: 6990,
        });
        let mut ext = Vec::new();
        mgr.plan(
            &w,
            &data,
            &map,
            Some((10.0, 10.0)),
            &[10, 11],
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives::default(),
            &mut ext,
        );
        assert!(
            !ext.iter()
                .any(|c| c.ability == ATTACK && (c.tags.contains(&10) || c.tags.contains(&11))),
            "Sieged Tank (32) and Medivac (54) must NEVER receive point-targeted ATTACK (23), got {ext:?}"
        );
    }

    #[test]
    fn w10_force_balanced_ops_pointer_runby_burrow_liberator_and_sentry_scout() {
        let map = open_map();
        let mut data = UnitData::default();
        for &(id, m, g, food, gr, ar, spd) in &[
            (76u32, 125u32, 125u32, 2.0f32, 0.1f32, 0.0f32, 3.94f32), // DarkTemplar
            (74, 125, 50, 2.0, 6.0, 6.0, 4.13),                       // Stalker
            (77, 50, 100, 2.0, 5.0, 5.0, 3.15),                       // Sentry
            (105, 50, 0, 0.5, 0.1, 0.0, 4.13),                        // Zergling
            (689, 150, 125, 3.0, 0.0, 5.0, 4.725),                    // Liberator
        ] {
            data.units.insert(
                id,
                UnitType {
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food,
                    ground_range: gr,
                    air_range: ar,
                    movement_speed: spd,
                    ..Default::default()
                },
            );
        }

        // 1. Dark Templar runby spawns dynamically below 85 supply when OpsPointer p_runby beats opp_cost,
        //    plus Sentry (energy >= 100) fires Hallucinate Phoenix (154).
        let mut wp = World {
            tick: 7000,
            ..Default::default()
        };
        wp.allies.insert(1, unit(1, 76, 10.0, 10.0)); // DT
        wp.allies.insert(2, unit(2, 76, 11.0, 10.0)); // DT
        for t in 10..24 {
            wp.allies.insert(t, unit(t, 74, 12.0, 12.0)); // 14 Stalkers (~28 supply, well below old 85 wall!)
        }
        let mut sen = unit(30, 77, 10.0, 12.0);
        sen.energy = 120.0;
        wp.allies.insert(30, sen);
        let tags_p: Vec<u64> = wp.allies.keys().copied().collect();
        let mut mgr_p = SquadManager::default();
        let mut ext = Vec::new();
        let dirs = OpsDirectives {
            runby_target: Some((14.0, 14.0)),
            p_runby: 0.65,
            ..Default::default()
        };
        let owned_p = mgr_p.plan(
            &wp,
            &data,
            &map,
            Some((4.0, 4.0)),
            &tags_p,
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            &mut ext,
        );
        assert!(
            owned_p.contains(&1)
                && mgr_p
                    .squads
                    .iter()
                    .any(|s| s.role == SquadRole::PreStagedRunby && s.members.contains(&1)),
            "DT runby must spawn dynamically via force-balanced OpsPointer probability"
        );
        assert!(
            ext.iter().any(|c| c.ability == HALLUCINATE_PHOENIX),
            "idle Sentry with >= 100 energy must cast Hallucinate Phoenix scout"
        );

        // 2. Zerg Burrow (64) dispatches 1 Zergling onto clear expansion pad on macro armies
        //    (live town hall + >= 1800 mobile value + >= 1400 spare value) and issues BURROW_DOWN.
        let mut wz = World {
            tick: 7000,
            upgrades: [64].into_iter().collect(),
            ..Default::default()
        };
        wz.allies.insert(49, unit(49, 86, 4.0, 4.0)); // Hatchery
        wz.allies.insert(50, unit(50, 105, 13.5, 13.5)); // right on pad (14, 14)
        for t in 60..76 {
            wz.allies.insert(t, unit(t, 74, 4.0, 4.0));
        }
        let tags_z: Vec<u64> = wz.allies.keys().copied().filter(|&t| t != 49).collect();
        let mut mgr_z = SquadManager::default();
        ext.clear();
        mgr_z.plan(
            &wz,
            &data,
            &map,
            Some((4.0, 4.0)),
            &tags_z,
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives {
                spot_target: Some((14.0, 14.0)),
                p_spot: 0.50,
                ..Default::default()
            },
            &mut ext,
        );
        assert!(
            ext.iter().any(|c| c.ability == 1390 && c.tags == vec![50]),
            "Zergling on clear expansion pad with Burrow must issue Zergling-specific BurrowDown (1390), got {ext:?}"
        );

        // 3. Small skirmish / tactical drill (no Town Hall or low spare_val) NEVER steals
        //    combat units into Spot, BurrowBlock, or batch_hold (#484/#485).
        let mut w_small = World {
            tick: 7000,
            upgrades: [64].into_iter().collect(),
            ..Default::default()
        };
        w_small.allies.insert(80, unit(80, 105, 13.5, 13.5));
        w_small.allies.insert(81, unit(81, 74, 5.0, 5.0));
        w_small.allies.insert(82, unit(82, 74, 6.0, 5.0));
        let mut mgr_small = SquadManager::default();
        ext.clear();
        let owned_small = mgr_small.plan(
            &w_small,
            &data,
            &map,
            Some((4.0, 4.0)),
            &[80, 81, 82],
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives {
                spot_target: Some((14.0, 14.0)),
                p_spot: 0.90,
                rally_hub: Some((8.0, 8.0)),
                reinforce_mode: 1,
                ..Default::default()
            },
            &mut ext,
        );
        assert!(
            owned_small.is_empty() && mgr_small.squads.is_empty(),
            "small skirmish without macro army must NEVER steal units into Spot/BurrowBlock/batch_hold"
        );

        // 3. W11 Pro Periodic Info Gathering + Blocked Pad Clearing:
        //    - Overseer (129) spawns Changeling (181) when intel_changeling >= 0.35 & target dark.
        //    - Live Changeling (12) steers to active_recon_target.
        //    - Blocked expansion pad dispatches nearest armed ground combat clearer.
        let mut wi = World {
            tick: 7200,
            ..Default::default()
        };
        let mut ovs = unit(80, 129, 8.0, 8.0);
        ovs.energy = 75.0;
        wi.allies.insert(80, ovs);
        wi.allies.insert(81, unit(81, 74, 24.0, 20.0));
        let mut mgr_i = SquadManager::default();
        ext.clear();
        let owned_i = mgr_i.plan(
            &wi,
            &data,
            &map,
            Some((10.0, 10.0)),
            &[80, 81],
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives {
                active_recon_target: Some((140.0, 140.0)),
                p_active_recon: 0.60,
                intel_changeling: 0.55,
                blocked_expansion_pad: Some((30.0, 20.0)),
                ..Default::default()
            },
            &mut ext,
        );
        assert!(
            ext.iter()
                .any(|c| c.ability == SPAWN_CHANGELING && c.tags == vec![80]),
            "Overseer with >= 50 energy must cast Spawn Changeling (181), got {ext:?}"
        );
        assert!(
            owned_i.contains(&81)
                && ext
                    .iter()
                    .any(|c| c.ability == ATTACK && c.tags == vec![81]),
            "blocked expansion pad must dispatch nearest armed ground unit to clear pad"
        );
    }

    #[test]
    fn maxed_army_dispatches_cleanup_sweep_even_with_small_front_and_ignores_stasis() {
        let mut world = World {
            tick: 24000,
            food_used: 200,
            food_cap: 200,
            ..Default::default()
        };
        let mut data = UnitData::default();
        data.units.insert(
            74,
            UnitType {
                mineral_cost: 125,
                vespene_cost: 50,
                food_required: 2.0,
                ground_range: 6.0,
                air_range: 6.0,
                movement_speed: 4.13,
                ..Default::default()
            },
        );
        let mut tags = Vec::new();
        for t in 1..=20u64 {
            let mut u = unit(t, 74, 30.0 + (t as f32) * 0.5, 30.0);
            if t == 20 {
                u.buffs.push(mothman::perception::STASIS_WARD_BUFF);
            }
            world.allies.insert(t, u);
            tags.push(t);
        }
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff; 32]);
        let map = MapInfo::decode(&raw).unwrap();
        // Two units touching a minor Creep Tumor front must NOT block 200/200 Cleanup sweep.
        let active_front: BTreeSet<u64> = [1, 2].into_iter().collect();
        let mut mgr = SquadManager::default();
        let mut ext = Vec::new();
        let owned = mgr.plan(
            &world,
            &data,
            &map,
            Some((10.0, 10.0)),
            &tags,
            &active_front,
            &BTreeSet::new(),
            OpsDirectives {
                cleanup_target: Some((120.0, 120.0)),
                ..Default::default()
            },
            &mut ext,
        );
        let cleanup = mgr
            .squads
            .iter()
            .find(|s| s.role == SquadRole::Cleanup)
            .expect("200/200 army must launch Cleanup sweep despite tiny front");
        assert!(
            cleanup.members.len() >= 8,
            "maxed Cleanup sweep must commit >= 8 units, got {}",
            cleanup.members.len()
        );
        assert!(
            !owned.contains(&20) && !cleanup.members.contains(&20),
            "Stasis-trapped unit must never be assigned to Cleanup squad"
        );
    }

    #[test]
    fn early_recon_morphs_warpgate_before_five_min_and_pre_storm_hts_into_archon() {
        let mut world = World {
            tick: 5200,
            ..Default::default()
        };
        world.upgrades.push(84); // WarpGateResearch complete (~3:52), Psi Storm (52) NOT researched
        let mut gate = unit(10, 62, 20.0, 20.0);
        gate.powered = true;
        world.allies.insert(10, gate);
        let mut ht1 = unit(20, 75, 24.0, 20.0);
        ht1.energy = 50.0;
        let mut ht2 = unit(21, 75, 26.0, 20.0);
        ht2.energy = 50.0;
        world.allies.insert(20, ht1);
        world.allies.insert(21, ht2);
        let data = UnitData::default();
        let mut mgr = SquadManager::default();
        let mut ext = Vec::new();
        let map = open_map();
        let owned = mgr.propose_early_recon(
            &world,
            &data,
            &map,
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives::default(),
            &mut ext,
        );
        assert!(
            ext.iter()
                .any(|c| c.ability == MORPH_WARP_GATE && c.tags == vec![10]),
            "Gateway must immediately morph to WarpGate once upgrade 84 finishes before 5:00"
        );
        assert!(
            owned.contains(&20)
                && owned.contains(&21)
                && ext
                    .iter()
                    .any(|c| c.ability == MORPH_ARCHON && c.tags == vec![20, 21]),
            "Fresh 50e HT pairs without Psi Storm must morph into Archon immediately"
        );
    }

    #[test]
    fn battery_overcharge_gated_on_response_data_availability() {
        let mut world = World {
            tick: 7000,
            ..Default::default()
        };
        let mut nexus = unit(1, 59, 20.0, 20.0);
        nexus.energy = 80.0;
        let mut bat = unit(2, 1910, 26.0, 20.0);
        bat.powered = true;
        let mut stalker = unit(3, 74, 28.0, 20.0);
        stalker.shield = 20.0;
        stalker.shield_max = 80.0;
        world.allies.insert(1, nexus);
        world.allies.insert(2, bat);
        world.allies.insert(3, stalker);
        world.enemies.insert(99, unit(99, 48, 31.0, 20.0));

        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                structure: false,
                ..Default::default()
            },
        );
        data.abilities.insert(
            BATTERY_OVERCHARGE,
            mothman::world::AbilityInfo {
                link_name: "BatteryOvercharge".to_owned(),
                link_index: 0,
                available: false,
            },
        );
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff; 32]);
        let map = MapInfo::decode(&raw).unwrap();
        let mut mgr = SquadManager::default();
        let mut ext = Vec::new();
        mgr.plan(
            &world,
            &data,
            &map,
            Some((20.0, 20.0)),
            &[3],
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives::default(),
            &mut ext,
        );
        assert!(
            !ext.iter().any(|c| c.ability == BATTERY_OVERCHARGE),
            "unavailable BatteryOvercharge (4107) must be suppressed"
        );

        data.abilities
            .get_mut(&BATTERY_OVERCHARGE)
            .unwrap()
            .available = true;
        ext.clear();
        mgr.plan(
            &world,
            &data,
            &map,
            Some((20.0, 20.0)),
            &[3],
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives::default(),
            &mut ext,
        );
        assert!(
            ext.iter().any(|c| c.ability == BATTERY_OVERCHARGE),
            "available BatteryOvercharge (4107) must still fire when Nexus+Battery+combat match"
        );
    }

    #[test]
    fn late_crushing_lead_splits_cleanup_squads_across_distinct_targets() {
        let mut data = UnitData::default();
        data.units.insert(
            74,
            UnitType {
                mineral_cost: 125,
                vespene_cost: 50,
                ground_range: 6.0,
                air_range: 6.0,
                movement_speed: 4.13,
                ..Default::default()
            },
        );
        let mut world = World {
            tick: 15_000, // > 10:00 (13440L)
            food_used: 150,
            ..Default::default()
        };
        let mut tags = Vec::new();
        for t in 1..=18u64 {
            world
                .allies
                .insert(t, unit(t, 74, 40.0 + t as f32 * 0.5, 40.0));
            tags.push(t);
        }
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff; 32]);
        let map = MapInfo::decode(&raw).unwrap();
        let directives = OpsDirectives {
            cleanup_target: Some((140.0, 140.0)),
            cleanup_targets: [
                Some((140.0, 140.0)),
                Some((145.0, 80.0)),
                Some((30.0, 140.0)),
                None,
            ],
            ..Default::default()
        };
        let mut mgr = SquadManager::default();
        let mut ext = Vec::new();
        mgr.plan(
            &world,
            &data,
            &map,
            Some((10.0, 10.0)),
            &tags,
            &BTreeSet::new(),
            &BTreeSet::new(),
            directives,
            &mut ext,
        );
        let cleanups: Vec<&Squad> = mgr
            .squads
            .iter()
            .filter(|s| s.role == SquadRole::Cleanup)
            .collect();
        assert_eq!(
            cleanups.len(),
            3,
            "late-game >= 4x crushing lead must split mobile army into 3 concurrent Cleanup squads"
        );
        // Pre-10:00 crushing lead stays single-squad to avoid over-fragmenting midgame army.
        world.tick = 10_000;
        let mut early_mgr = SquadManager::default();
        ext.clear();
        early_mgr.plan(
            &world,
            &data,
            &map,
            Some((10.0, 10.0)),
            &tags,
            &BTreeSet::new(),
            &BTreeSet::new(),
            directives,
            &mut ext,
        );
        let early_cleanups = early_mgr
            .squads
            .iter()
            .filter(|s| s.role == SquadRole::Cleanup)
            .count();
        assert_eq!(
            early_cleanups, 1,
            "pre-10:00 cleanup sweep must remain a single squad"
        );
    }

    #[test]
    fn w20_runby_and_flank_require_110x_mobile_parity_over_baseline_enemy() {
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff; 32]);
        let map = MapInfo::decode(&raw).unwrap();
        let mut data = UnitData::default();
        data.units.insert(
            59,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        data.units.insert(
            74,
            UnitType {
                mineral_cost: 125,
                vespene_cost: 50,
                ground_range: 6.0,
                air_range: 6.0,
                movement_speed: 4.13,
                ..Default::default()
            },
        );
        let mut world = World {
            tick: 10_000,
            ..Default::default()
        };
        world.allies.insert(1, unit(1, 59, 10.0, 10.0));
        // 8 Stalkers (8 * 175 = 1400 mobile value) vs 8 enemy Stalkers (1400 value -> 1.00x < 1.10x).
        let mut tags = Vec::new();
        for i in 10..18 {
            world
                .allies
                .insert(i, unit(i, 74, 15.0 + (i - 10) as f32, 15.0));
            tags.push(i);
        }
        for i in 100..108 {
            world.enemies.insert(i, unit(i, 74, 70.0, 70.0));
        }
        let directives = OpsDirectives {
            main_push: Some((70.0, 70.0)),
            p_main_push: 0.70,
            runby_target: Some((15.0, 80.0)),
            p_runby: 0.90,
            flank_backstab: Some((80.0, 15.0)),
            p_flank: 0.90,
            ..Default::default()
        };
        let mut mgr = SquadManager::default();
        let mut ext = Vec::new();
        mgr.plan(
            &world,
            &data,
            &map,
            Some((10.0, 10.0)),
            &tags,
            &BTreeSet::new(),
            &BTreeSet::new(),
            directives,
            &mut ext,
        );
        assert!(
            !mgr.squads
                .iter()
                .any(|s| matches!(s.role, SquadRole::PreStagedRunby | SquadRole::FlankBackstab)),
            "even 1.00x army must not splinter into runby or flank squads: {:?}",
            mgr.squads
        );

        // Increase own army to 16 Stalkers (2800 >= 1.10 * 1400 = 1540): splintering unlocks.
        for i in 18..26 {
            world
                .allies
                .insert(i, unit(i, 74, 15.0 + (i - 18) as f32, 18.0));
            tags.push(i);
        }
        ext.clear();
        mgr.plan(
            &world,
            &data,
            &map,
            Some((10.0, 10.0)),
            &tags,
            &BTreeSet::new(),
            &BTreeSet::new(),
            directives,
            &mut ext,
        );
        assert!(
            mgr.squads
                .iter()
                .any(|s| matches!(s.role, SquadRole::PreStagedRunby | SquadRole::FlankBackstab)),
            "2.00x army advantage must unlock runby/flank squads cleanly: {:?}",
            mgr.squads
        );
    }

    #[test]
    fn w20_spawn_changeling_requires_clear_pathable_landing_ground() {
        let map = open_map(); // 16x16 pathable interior
        let mut data = UnitData::default();
        data.units.insert(
            86,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        let mut world = World {
            tick: 8_000,
            ..Default::default()
        };
        let dirs = OpsDirectives {
            active_recon_target: Some((140.0, 140.0)),
            p_active_recon: 0.60,
            intel_changeling: 0.55,
            ..Default::default()
        };

        // 1. Overseer over map edge / unpathable cliff (x=0.5 -> x-1.5 = -1.0 unpathable): skipped.
        let mut edge_ovs = unit(1, 129, 0.5, 8.0);
        edge_ovs.flying = true;
        edge_ovs.energy = 75.0;
        world.allies.insert(1, edge_ovs);
        let mut mgr = SquadManager::default();
        let mut ext = Vec::new();
        mgr.plan(
            &world,
            &data,
            &map,
            Some((8.0, 8.0)),
            &[1],
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            &mut ext,
        );
        assert!(
            !ext.iter().any(|c| c.ability == SPAWN_CHANGELING),
            "Overseer over unpathable edge must NOT cast SpawnChangeling (181): {ext:?}"
        );

        // 2. Overseer hovering directly over a Hatchery or mineral patch: skipped.
        let mut hatch = unit(2, 86, 8.0, 8.0);
        hatch.radius = 2.5;
        world.allies.insert(2, hatch);
        world.allies.get_mut(&1).unwrap().x = 8.5;
        ext.clear();
        mgr.plan(
            &world,
            &data,
            &map,
            Some((8.0, 8.0)),
            &[1],
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            &mut ext,
        );
        assert!(
            !ext.iter().any(|c| c.ability == SPAWN_CHANGELING),
            "Overseer over Hatchery footprint must NOT cast SpawnChangeling (181): {ext:?}"
        );

        // 3. Overseer over open pathable ground clear of buildings/minerals: casts 181 cleanly.
        world.allies.remove(&2);
        ext.clear();
        mgr.plan(
            &world,
            &data,
            &map,
            Some((8.0, 8.0)),
            &[1],
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            &mut ext,
        );
        assert!(
            ext.iter()
                .any(|c| c.ability == SPAWN_CHANGELING && c.tags == vec![1]),
            "Overseer over open pathable ground must cast SpawnChangeling (181): {ext:?}"
        );
    }

    #[test]
    fn w21_adept_recon_shade_respects_live_shade_and_264l_cooldown() {
        let map = open_map();
        let data = UnitData::default();
        let mut world = World {
            tick: 7_496,
            ..Default::default()
        };
        world.allies.insert(1, unit(1, 311, 8.0, 8.0));
        let dirs = OpsDirectives {
            active_recon_target: Some((20.0, 8.0)),
            p_active_recon: 0.65,
            intel_shade_oracle: 0.55,
            ..Default::default()
        };
        let mut mgr = SquadManager::default();
        let mut ext = Vec::new();

        // 1. First dark recon cast succeeds immediately.
        mgr.plan(
            &world,
            &data,
            &map,
            Some((4.0, 4.0)),
            &[1],
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            &mut ext,
        );
        assert!(
            ext.iter()
                .any(|c| c.ability == ADEPT_PHASE_SHIFT && c.tags == vec![1]),
            "first recon cast must emit ADEPT_PHASE_SHIFT (2544): {ext:?}"
        );

        // 2. +64L later while live Shade (801) is already near rgoal (so shade_tags is empty):
        //    must NOT re-cast 2544 (previously triggered 2544/6 NotReady at L7560, #675).
        world.tick = 7_560;
        world.allies.insert(2, unit(2, 801, 18.0, 8.0));
        ext.clear();
        mgr.plan(
            &world,
            &data,
            &map,
            Some((4.0, 4.0)),
            &[1],
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            &mut ext,
        );
        assert!(
            !ext.iter().any(|c| c.ability == ADEPT_PHASE_SHIFT),
            "must not cast 2544 while a live Shade (801) exists: {ext:?}"
        );

        // 3. Even after Shade expires at +160L (tick 7700 < 7496 + 264 = 7760), cooldown blocks 2544.
        world.allies.remove(&2);
        world.tick = 7_700;
        ext.clear();
        mgr.plan(
            &world,
            &data,
            &map,
            Some((4.0, 4.0)),
            &[1],
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            &mut ext,
        );
        assert!(
            !ext.iter().any(|c| c.ability == ADEPT_PHASE_SHIFT),
            "must not cast 2544 before 264L cooldown expires: {ext:?}"
        );

        // 4. Cross-source cast on Adept 1 via note_adept_shade_cast resets per-unit cooldown;
        //    once tick reaches 7760 without cross-source refresh, Adept 1 casts cleanly again.
        world.tick = 7_760;
        ext.clear();
        mgr.plan(
            &world,
            &data,
            &map,
            Some((4.0, 4.0)),
            &[1],
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            &mut ext,
        );
        assert!(
            ext.iter()
                .any(|c| c.ability == ADEPT_PHASE_SHIFT && c.tags == vec![1]),
            "after 264L cooldown with no live Shade, recon 2544 must resume: {ext:?}"
        );

        // 5. Cross-source notification (e.g. shade.rs / pro_policy cast at tick 7900) blocks recon
        //    on a second Adept (tag 3) if another Shade (801) exists, and blocks tag 1 until 8164.
        let mut mgr2 = SquadManager::default();
        mgr2.note_adept_shade_cast(7_900, &[1]);
        world.tick = 8_050;
        ext.clear();
        mgr2.plan(
            &world,
            &data,
            &map,
            Some((4.0, 4.0)),
            &[1],
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            &mut ext,
        );
        assert!(
            !ext.iter().any(|c| c.ability == ADEPT_PHASE_SHIFT),
            "cross-source note_adept_shade_cast must block 2544 during 264L cooldown: {ext:?}"
        );
    }

    #[test]
    fn w24_option_b_handoff_at_410_unlocks_defensive_and_spot_but_gates_offensive_squads_on_1400_val()
     {
        let map = open_map();
        let mut data = UnitData::default();
        for &(id, m, g, food, gr, ar, spd, structure) in &[
            (86u32, 300u32, 0u32, 0.0f32, 0.0f32, 0.0f32, 0.0f32, true), // Hatchery
            (105, 50, 0, 0.5, 0.1, 0.0, 4.13, false),                    // Zergling (val=25)
            (110, 75, 25, 2.0, 4.0, 0.0, 3.15, false),                   // Roach (val=100)
            (689, 150, 125, 3.0, 0.0, 5.0, 4.725, false),                // Liberator (val=275)
            (74, 125, 50, 2.0, 6.0, 6.0, 4.13, false),                   // Stalker (val=175)
        ] {
            data.units.insert(
                id,
                UnitType {
                    mineral_cost: m,
                    vespene_cost: g,
                    food_required: food,
                    ground_range: gr,
                    air_range: ar,
                    movement_speed: spd,
                    structure,
                    ..Default::default()
                },
            );
        }

        // Tick 5600 (4:10): modest army (own_mobile_val = 6 * 100 + 275 + 10 * 25 = 1125 < 1400)
        // with a Hatchery at (4, 4) and a raiding Stalker at (8, 4).
        let mut w = World {
            tick: 5_600,
            ..Default::default()
        };
        w.allies.insert(1, unit(1, 86, 4.0, 4.0));
        let mut tags = Vec::new();
        for t in 10..16 {
            w.allies.insert(t, unit(t, 110, 5.0, 6.0)); // 6 Roaches = 600
            tags.push(t);
        }
        for t in 20..30 {
            w.allies.insert(t, unit(t, 105, 4.0, 8.0)); // 10 Lings = 250
            tags.push(t);
        }
        w.allies.insert(40, unit(40, 689, 5.0, 5.0)); // 1 Liberator = 275 (total = 1125 < 1400)
        tags.push(40);
        w.enemies.insert(900, unit(900, 74, 8.0, 4.0)); // 1 raiding Stalker at Hatchery

        let dirs = OpsDirectives {
            defend_anchor: Some((4.0, 4.0)),
            p_defend: 0.80,
            spot_target: Some((14.0, 14.0)),
            p_spot: 0.85,
            runby_target: Some((14.0, 14.0)),
            p_runby: 0.90,
            flank_backstab: Some((14.0, 2.0)),
            p_flank: 0.90,
            ..Default::default()
        };

        // 1. Pre-handoff / anti_handoff / pressure / Cheese (`post_opening == false`) at L5600:
        //    strict no-op.
        let mut mgr_pre = SquadManager::default();
        let mut ext = Vec::new();
        let owned_pre = mgr_pre.plan_with_handoff(
            &w,
            &data,
            &map,
            Some((4.0, 4.0)),
            &tags,
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            false,
            &mut ext,
        );
        assert!(owned_pre.is_empty() && mgr_pre.squads.is_empty());

        // 2. Clean handoff (`post_opening == true`) at L5600 with < 1400 army value:
        //    unlocks LocalDefend (and Spot once enemy leaves) while STRICTLY blocking offensive
        //    PreStagedRunby, FlankBackstab, and LiberatorHarass.
        let mut mgr = SquadManager::default();
        ext.clear();
        mgr.plan_with_handoff(
            &w,
            &data,
            &map,
            Some((4.0, 4.0)),
            &tags,
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            true,
            &mut ext,
        );
        assert!(
            mgr.squads.iter().any(|s| s.role == SquadRole::LocalDefend),
            "clean handoff at L5600 must immediately unlock LocalDefend: {:?}",
            mgr.squads
        );
        assert!(
            !mgr.squads.iter().any(|s| matches!(
                s.role,
                SquadRole::PreStagedRunby | SquadRole::FlankBackstab | SquadRole::LiberatorHarass
            )),
            "army < 1400 at L5600 must NOT launch offensive runby/flank/liberator squads: {:?}",
            mgr.squads
        );

        // Remove local threat so a free Ling qualifies for Spot while army is still 1125 (< 1400).
        w.enemies.clear();
        let mut mgr_spot = SquadManager::default();
        ext.clear();
        mgr_spot.plan_with_handoff(
            &w,
            &data,
            &map,
            Some((4.0, 4.0)),
            &tags,
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            true,
            &mut ext,
        );
        assert!(
            mgr_spot.squads.iter().any(|s| s.role == SquadRole::Spot),
            "clean handoff at L5600 must unlock Spot utility on full-game bases: {:?}",
            mgr_spot.squads
        );
        assert!(
            !mgr_spot.squads.iter().any(|s| matches!(
                s.role,
                SquadRole::PreStagedRunby | SquadRole::FlankBackstab | SquadRole::LiberatorHarass
            )),
            "army < 1400 must still block offensive squads even with zero enemies: {:?}",
            mgr_spot.squads
        );

        // 3. Push army >= 1400 at L5600 (+6 more Roaches -> 1725 >= 1400, > 1.10x baseline):
        //    offensive squads unlock cleanly WITHOUT waiting for 6720L.
        for t in 50..56 {
            w.allies.insert(t, unit(t, 110, 5.0, 6.0));
            tags.push(t);
        }
        let mut mgr_strong = SquadManager::default();
        ext.clear();
        mgr_strong.plan_with_handoff(
            &w,
            &data,
            &map,
            Some((4.0, 4.0)),
            &tags,
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            true,
            &mut ext,
        );
        assert!(
            mgr_strong.squads.iter().any(|s| matches!(
                s.role,
                SquadRole::PreStagedRunby | SquadRole::FlankBackstab | SquadRole::LiberatorHarass
            )),
            "post-opening army >= 1400 at L5600 must unlock offensive squads without waiting for 6720L: {:?}",
            mgr_strong.squads
        );
    }

    #[test]
    fn w28_oracle_stasis_ward_uses_live_2505_and_guards_ready_beam_and_placement() {
        let mut data = UnitData::default();
        data.units.insert(
            495,
            UnitType {
                movement_speed: 5.6,
                ..Default::default()
            },
        );
        data.units.insert(
            59,
            UnitType {
                structure: true,
                ..Default::default()
            },
        );
        let map = open_map();
        let mut w = World {
            tick: 8000,
            ..Default::default()
        };
        let mut oracle = unit(10, 495, 8.0, 8.0);
        oracle.flying = true;
        oracle.energy = 60.0;
        oracle.ready = Some(vec![1, 16, 2146, 2375, 2505]);
        w.allies.insert(10, oracle);
        let dirs = OpsDirectives {
            intel_shade_oracle: 0.60,
            active_recon_target: Some((12.0, 12.0)),
            spot_target: Some((8.5, 8.5)),
            ..Default::default()
        };

        // 1. Clean open site + 2505 in ready -> emits live SC2 BUILD_STASISTRAP (2505, never 2503!).
        let mut mgr = SquadManager::default();
        let mut ext = Vec::new();
        mgr.plan_with_handoff(
            &w,
            &data,
            &map,
            Some((4.0, 4.0)),
            &[10],
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            true,
            &mut ext,
        );
        let ward_cmd = ext
            .iter()
            .find(|c| c.tags.contains(&10))
            .expect("ready Oracle at clear spot_target must emit Stasis Ward");
        assert_eq!(ward_cmd.ability, 2505);

        // 2. When 2505 is absent from `oracle.ready` (cooldown/energy/unsupported) -> zero emit!
        w.allies.get_mut(&10).unwrap().ready = Some(vec![1, 16, 2146, 2375]);
        let mut mgr2 = SquadManager::default();
        ext.clear();
        mgr2.plan_with_handoff(
            &w,
            &data,
            &map,
            Some((4.0, 4.0)),
            &[10],
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            true,
            &mut ext,
        );
        assert!(
            !ext.iter().any(|c| c.ability == 2505 || c.ability == 2503),
            "Oracle without 2505 in ready list must not emit Stasis Ward: {ext:?}"
        );

        // 3. When Pulsar Beam buff (110) is active or Nexus obstructs entire spot -> zero emit!
        w.allies.get_mut(&10).unwrap().ready = Some(vec![1, 16, 2146, 2375, 2505]);
        w.allies.get_mut(&10).unwrap().buffs.push(110);
        let mut mgr3 = SquadManager::default();
        ext.clear();
        mgr3.plan_with_handoff(
            &w,
            &data,
            &map,
            Some((4.0, 4.0)),
            &[10],
            &BTreeSet::new(),
            &BTreeSet::new(),
            dirs,
            true,
            &mut ext,
        );
        assert!(
            !ext.iter().any(|c| c.ability == 2505),
            "Oracle with active Pulsar Beam (buff 110) must not emit Stasis Ward"
        );

        w.allies.get_mut(&10).unwrap().buffs.clear();
        let mut nexus = unit(20, 59, 8.5, 8.5);
        nexus.radius = 2.5;
        w.allies.insert(20, nexus);
        assert!(!stasis_ward_site_clear(&w, &data, &map, 8.5, 8.5));
    }

    #[test]
    fn w30_spot_squad_stops_within_4_5_tiles_and_expires_after_ttl() {
        let mut data = UnitData::default();
        data.units.insert(
            105,
            UnitType {
                race: 2,
                ground_range: 0.1,
                movement_speed: 4.13,
                food_required: 0.5,
                ..Default::default()
            },
        );
        let map = open_map();
        let mut w = World {
            tick: 10_000,
            ..Default::default()
        };
        // Spotter Zergling parked 4.0t from its Spot goal (e.g. edge of destroyed base pad).
        w.allies.insert(1, unit(1, 105, 44.0, 40.0));
        let mut mgr = SquadManager::default();
        mgr.squads.push(Squad {
            id: 1,
            role: SquadRole::Spot,
            goal: (40.0, 40.0),
            waypoint: None,
            members: vec![1],
            created_tick: 10_000,
        });
        let mut ext = Vec::new();
        mgr.plan(
            &w,
            &data,
            &map,
            Some((10.0, 10.0)),
            &[1],
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives::default(),
            &mut ext,
        );
        assert!(
            ext.is_empty(),
            "Spotter within 4.5t must not spam repeated MOVE orders: {ext:?}"
        );
        assert_eq!(mgr.squads.len(), 1);

        // After 2016L (90s) TTL, Spot squad expires cleanly so stuck spotters are released.
        w.tick = 12_017;
        ext.clear();
        mgr.plan(
            &w,
            &data,
            &map,
            Some((10.0, 10.0)),
            &[1],
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives::default(),
            &mut ext,
        );
        assert!(
            mgr.squads.is_empty(),
            "Spot squad must expire past 2016L TTL"
        );
    }

    #[test]
    fn w31_archon_morph_picks_closest_eligible_pair_when_first_ht_is_isolated() {
        let mut mgr = SquadManager::default();
        let mut data = UnitData::default();
        data.units.insert(
            75,
            UnitType {
                mineral_cost: 50,
                vespene_cost: 150,
                food_required: 2.0,
                ..Default::default()
            },
        );
        let map = open_map();
        let mut w = World {
            tick: 10_000,
            ..Default::default()
        };
        // Tag 1 is stranded far away at (120, 120); tags 2 and 3 are near each other at main/nat.
        for (tag, x, y) in [(1, 120.0, 120.0), (2, 20.0, 20.0), (3, 38.0, 20.0)] {
            w.allies.insert(
                tag,
                Unit {
                    tag,
                    kind: 75,
                    x,
                    y,
                    health: 40.0,
                    health_max: 40.0,
                    shield: 40.0,
                    shield_max: 40.0,
                    energy: 50.0,
                    progress: 1.0,
                    ..Default::default()
                },
            );
        }
        let mut ext = Vec::new();
        let owned = mgr.plan(
            &w,
            &data,
            &map,
            Some((20.0, 20.0)),
            &[1, 2, 3],
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives::default(),
            &mut ext,
        );
        let morph = ext
            .iter()
            .find(|c| c.ability == MORPH_ARCHON)
            .expect("closest HT pair (2, 3) must morph into Archon despite isolated HT #1");
        assert_eq!(morph.tags, vec![2, 3]);
        assert!(owned.contains(&2) && owned.contains(&3) && !owned.contains(&1));
    }

    #[test]
    fn w36_ground_cleanup_squad_clears_site_with_untargetable_overlord() {
        let mut mgr = SquadManager::default();
        let mut data = UnitData::default();
        data.units.insert(
            110, // Roach (ground-only)
            UnitType {
                ground_range: 4.0,
                air_range: 0.0,
                mineral_cost: 75,
                vespene_cost: 25,
                food_required: 2.0,
                ..Default::default()
            },
        );
        data.units.insert(
            106, // Overlord (flying)
            UnitType {
                ground_range: 0.0,
                air_range: 0.0,
                mineral_cost: 100,
                ..Default::default()
            },
        );
        let map = open_map();
        let mut w = World {
            tick: 16_000,
            visibility_map: mothman::world::VisibilityMap::from_pixels(
                200,
                200,
                vec![2u8; 200 * 200],
            ),
            ..Default::default()
        };
        let mut tags = Vec::new();
        for tag in 1..=6 {
            w.allies.insert(tag, unit(tag, 110, 60.0, 118.0));
            tags.push(tag);
        }
        let mut ovie = unit(99, 106, 61.0, 119.0);
        ovie.flying = true;
        w.enemies.insert(99, ovie);

        // Seed an active ground-only Cleanup squad at (61, 118) where visibility == 2 and only
        // an untargetable flying Overlord remains.
        mgr.squads.push(Squad {
            id: 1,
            role: SquadRole::Cleanup,
            goal: (61.0, 118.0),
            waypoint: None,
            members: tags.clone(),
            created_tick: 15_900,
        });
        let mut ext = Vec::new();
        mgr.plan(
            &w,
            &data,
            &map,
            Some((120.0, 30.0)),
            &tags,
            &BTreeSet::new(),
            &BTreeSet::new(),
            OpsDirectives::default(),
            &mut ext,
        );
        assert!(
            !mgr.squads
                .iter()
                .any(|s| s.role == SquadRole::Cleanup && dist(s.goal, (61.0, 118.0)) < 2.0),
            "ground-only Cleanup squad must mark site cleared when only untargetable Overlord remains"
        );
    }
}
