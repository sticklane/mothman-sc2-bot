//! Pure, CBMC-verifiable macro economy invariants shared between the matchplay
//! runtime (`macro_plan`, `natural`) and `kani_proofs`.

use super::WorkerRace;

/// Leave up to one mineral worker per patch on a standard line to train
/// while the next base is being built. The natural keeps its original gate.
pub const MINERAL_LINE_HEADROOM: u32 = 8;

/// Standard ideal mineral saturation per completed town hall (2 workers x 8 patches).
pub const IDEAL_MINERAL_LINE_WORKERS: u32 = 16;

/// Minimum worker count before a 2+ base economy may start its next expansion.
pub fn expansion_staff(demand: u32) -> u32 {
    demand.saturating_sub(MINERAL_LINE_HEADROOM)
}

/// Gate for extending onto a 3rd+ base.
pub fn may_extend(
    defended: bool,
    threatened: bool,
    opening: bool,
    workers: u32,
    needed: u32,
) -> bool {
    defended && !threatened && !opening && workers >= needed
}

/// Gate for approving an expansion build once staffing, safety, slots, and funds align.
pub fn allow_natural(
    staffed: bool,
    safe: bool,
    available: bool,
    approved: bool,
    bank: u32,
    cost: u32,
) -> bool {
    available && approved && safe && staffed && bank >= cost
}

/// Pure anti-deadlock guard for `Operations::wait_for_support`: preserves opening and
/// early-midgame ranged support staging while guaranteeing a near-maxed army
/// (`food_used >= 185` or `force_supply_halves >= 220`, i.e. 110 combat supply) can never
/// stall waiting on delayed or lost support tech.
pub const fn should_wait_for_support(
    wait_for_support: bool,
    first_departed: bool,
    reserve: bool,
    guard_expansion: bool,
    food_used: u32,
    force_supply_halves: u32,
) -> bool {
    wait_for_support
        && !first_departed
        && !reserve
        && !guard_expansion
        && food_used < 185
        && force_supply_halves < 220
}

/// Race-agnostic calm 3rd+ base mineral reservation guard shared between `macro_plan` and
/// formal proofs. Never reserves minerals while threatened, raided, sheltered, army-first,
/// or outmatched on the ground; for Terran/Protoss (400m Command Center / Nexus), reserves
/// minerals once a healthy standing army exists (>= 16 combat supply) or a mining base is
/// depleting so continuous WarpGate/Barracks cycling cannot permanently cap at 2 bases.
#[allow(clippy::too_many_arguments)]
pub const fn should_protect_third_plus_expansion_minerals(
    saving_third_plus: bool,
    threatened: bool,
    shelter: bool,
    worker_raid: bool,
    prefer_army: bool,
    enemy_ground_exceeds_ours: bool,
    is_zerg: bool,
    zerg_army_priority: bool,
    living_combat_supply_halves: u32,
    depleted_bases: u32,
) -> bool {
    if !saving_third_plus
        || threatened
        || shelter
        || worker_raid
        || prefer_army
        || enemy_ground_exceeds_ours
    {
        return false;
    }
    if is_zerg {
        !zerg_army_priority
    } else {
        living_combat_supply_halves >= 32 || depleted_bases > 0
    }
}

/// Compute the effective worker hire target, honoring both physical line limits and
/// post-opening `MacroMeta` learned worker targets without breaking `<5:00` openings.
#[allow(clippy::too_many_arguments)]
pub fn compute_hire_target(
    race: WorkerRace,
    workers_wanted: u32,
    worker_limit: u32,
    early_midgame: bool,
    trim_workers: bool,
    prefer_army: bool,
    threatened: bool,
    learned_eco_v6: bool,
    food_used: u32,
    active_eco_saturation: u32,
    learned_worker_target: Option<u32>,
) -> u32 {
    let mut cap = workers_wanted.min(worker_limit);
    if early_midgame {
        let race_pro_max = match race {
            WorkerRace::Terran => 66,
            WorkerRace::Protoss | WorkerRace::Zerg => 76,
        };
        if let Some(learned) = learned_worker_target {
            // Honor MacroMeta's learned worker target directly during defensive/army-first
            // posture (`prefer_army` / `threatened`) and whenever calibrated MacroMeta v6+ is
            // active. Retain the `active_eco_saturation` floor only for legacy v5 calm
            // midgame (< 180 supply).
            let effective_cap = if trim_workers {
                let trim_max = match race {
                    WorkerRace::Terran => 48,
                    WorkerRace::Protoss | WorkerRace::Zerg => 64,
                };
                learned.clamp(38, trim_max)
            } else if prefer_army || threatened {
                learned.clamp(24, race_pro_max)
            } else if learned_eco_v6 {
                learned.clamp(38, race_pro_max)
            } else if food_used < 180 {
                learned.max(active_eco_saturation).min(race_pro_max)
            } else {
                learned.clamp(38, race_pro_max)
            };
            cap = cap.min(effective_cap);
        } else {
            let pro_cap = match race {
                WorkerRace::Terran => 64,
                WorkerRace::Protoss | WorkerRace::Zerg => 72,
            };
            cap = cap.min(pro_cap);
            if trim_workers {
                let endgame_cap = match race {
                    WorkerRace::Terran => 42,
                    WorkerRace::Protoss | WorkerRace::Zerg => 56,
                };
                cap = cap.min(endgame_cap);
            }
        }
    }
    cap
}

/// Cross-module staffing gate shared by `natural::Planner::observe` and Kani anti-deadlock
/// proofs. Returns `(effective_demand, ext_needed, staffed)`.
///
/// Guarantees that whenever a calm, safe, post-opening economy is saturated at or above
/// `hire_cap` (unable to hire more workers), `effective_demand` and `ext_needed` stay at or
/// below `workers` so expansion gating can never deadlock against `compute_hire_target`.
#[allow(clippy::too_many_arguments)]
pub fn compute_expansion_staffing(
    bases: u32,
    workers: u32,
    workers_wanted: u32,
    hidden: u32,
    hire_cap: u32,
    early_midgame: bool,
    active_mining_bases: u32,
    depleted_bases: u32,
    learned_base_target: Option<u32>,
    rush_active: bool,
    bank_minerals: u32,
    defended: bool,
    threatened: bool,
    opening: bool,
) -> (u32, u32, bool) {
    let demand = workers_wanted.saturating_add(hidden);
    let effective_demand = if early_midgame {
        demand.min(hire_cap)
    } else {
        demand.min(hire_cap.saturating_add(hidden))
    };
    // Past 5:00, never let worker trimming/caps (including 2-base Timing caps <= 40 workers)
    // or mined-out mains stall 3rd-7th expansions, while keeping normal worker-staffing
    // discipline so 5:00-10:00 macro & Rush profiles never slam down premature bases.
    let rush_ok = !rush_active || bank_minerals >= 600;
    let sat_ok = active_mining_bases < 3
        || workers >= active_mining_bases.saturating_mul(14)
        || bank_minerals >= 550;
    let need_fresh_base = early_midgame
        && bases >= 2
        && rush_ok
        && sat_ok
        && (depleted_bases > 0 || learned_base_target.is_some_and(|bt| active_mining_bases < bt));
    let ext_needed = if need_fresh_base
        && (depleted_bases > 0 || (workers >= hire_cap.saturating_sub(4) && workers >= 28))
    {
        expansion_staff(effective_demand).min(hire_cap.saturating_sub(4))
    } else {
        expansion_staff(effective_demand)
    };
    let staffed = match bases {
        0 => false,
        1 => workers >= effective_demand,
        _ => may_extend(defended, threatened, opening, workers, ext_needed),
    };
    (effective_demand, ext_needed, staffed)
}

/// Incoming mineral-line worker headroom for a single unthreatened constructing town hall.
///
/// - During `<5:00` openings or natural expansion (`!post_opening_midgame || completed_bases < 2`),
///   preserves the exact opening behavior (`0` for Zerg, up to `MINERAL_LINE_HEADROOM = 8` for
///   Terran/Protoss scaled by `progress + advance`).
/// - Post-opening on 3rd/4th+ expansions (`post_opening_midgame && completed_bases >= 2`),
///   once `progress >= 0.25`, scales smoothly up to a full mineral line (`16 * (progress + advance)`)
///   so the new base begins mining immediately on completion (strictly capped downstream by
///   `compute_hire_target` / `MacroMeta`'s learned worker target).
pub fn constructing_expansion_worker_headroom(
    progress: f32,
    advance: f32,
    completed_bases: u32,
    post_opening_midgame: bool,
    is_zerg: bool,
) -> u32 {
    if !progress.is_finite()
        || !advance.is_finite()
        || progress < 0.0
        || progress >= 1.0
        || advance < 0.0
    {
        return 0;
    }
    if post_opening_midgame && completed_bases >= 2 {
        if progress >= 0.25 {
            let frac = (progress + advance).clamp(0.0, 1.0);
            ((IDEAL_MINERAL_LINE_WORKERS as f32 * frac).round() as u32)
                .min(IDEAL_MINERAL_LINE_WORKERS)
        } else if is_zerg {
            0
        } else {
            (MINERAL_LINE_HEADROOM as f32 * (progress + advance).min(1.0)) as u32
        }
    } else if is_zerg {
        0
    } else {
        (MINERAL_LINE_HEADROOM as f32 * (progress + advance).min(1.0)) as u32
    }
}

/// Compute urgent parallel supply-provider count (`0..=3`) when supply-blocked or forced
/// over-cap (e.g. losing Overlords/Pylons/Depots so `food_used > food_cap`).
/// Preserves strictly `0`/`1` behavior when not over-capped during openings (`!early_midgame`).
pub fn urgent_supply_goal(
    food_used: u32,
    food_cap: u32,
    supply_halves: u32,
    demand_halves: u32,
    provider_capacity: u32,
    cap_target: u32,
    early_midgame: bool,
) -> u32 {
    if supply_halves > demand_halves || food_cap >= cap_target {
        return 0;
    }
    let cap = provider_capacity.max(1);
    let over_cap = food_used.saturating_sub(food_cap);
    if over_cap == 0 && !early_midgame {
        return 1;
    }
    let deficit_halves = over_cap.saturating_mul(2).saturating_add(demand_halves);
    let provider_halves = cap.saturating_mul(2);
    let max_to_cap = cap_target.saturating_sub(food_cap).div_ceil(cap).min(3);
    deficit_halves
        .div_ceil(provider_halves)
        .clamp(1, 3)
        .min(max_to_cap)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn constructing_headroom_preserves_opening_and_scales_midgame_expansions() {
        // Pre-opening / natural base #2 preserves exact legacy behavior:
        // 8 * (0.5 + 0.17) = 5 for T/P, 0 for Zerg.
        assert_eq!(
            constructing_expansion_worker_headroom(0.5, 0.17, 1, false, false),
            5
        );
        assert_eq!(
            constructing_expansion_worker_headroom(0.5, 0.17, 2, false, false),
            5
        );
        assert_eq!(
            constructing_expansion_worker_headroom(0.5, 0.17, 1, true, false),
            5
        );
        assert_eq!(
            constructing_expansion_worker_headroom(0.5, 0.17, 1, true, true),
            0
        );
        assert_eq!(
            constructing_expansion_worker_headroom(0.5, 0.17, 2, false, true),
            0
        );

        // Post-opening 3rd/4th base (progress >= 0.25) scales up to full 16-worker mineral line.
        assert_eq!(
            constructing_expansion_worker_headroom(0.25, 0.17, 2, true, false),
            7
        );
        assert_eq!(
            constructing_expansion_worker_headroom(0.50, 0.17, 2, true, false),
            11
        );
        assert_eq!(
            constructing_expansion_worker_headroom(0.75, 0.17, 3, true, false),
            15
        );
        assert_eq!(
            constructing_expansion_worker_headroom(0.90, 0.17, 3, true, false),
            16
        );
        // Zerg post-opening 3rd/4th Hatchery waits for progress >= 0.25, then scales 4..16.
        assert_eq!(
            constructing_expansion_worker_headroom(0.20, 0.0, 2, true, true),
            0
        );
        assert_eq!(
            constructing_expansion_worker_headroom(0.25, 0.0, 2, true, true),
            4
        );
        assert_eq!(
            constructing_expansion_worker_headroom(0.50, 0.0, 2, true, true),
            8
        );
        assert_eq!(
            constructing_expansion_worker_headroom(0.80, 0.0, 3, true, true),
            13
        );
    }

    #[test]
    fn urgent_supply_goal_recovers_forced_overcap_and_handles_extremes() {
        // Forced overcap after losing Pylons/Depots/Overlords (104/88, 0 free halves).
        assert_eq!(urgent_supply_goal(104, 88, 0, 4, 8, 200, true), 3);
        assert_eq!(urgent_supply_goal(104, 88, 0, 4, 8, 200, false), 3);
        // Forced overcap even with zero immediate demand still orders recovery providers.
        assert_eq!(urgent_supply_goal(92, 88, 0, 0, 8, 200, false), 1);
        assert_eq!(urgent_supply_goal(100, 88, 0, 0, 8, 200, false), 2);
        // Never overflows on extreme u32 values.
        assert_eq!(
            urgent_supply_goal(u32::MAX, 100, 0, u32::MAX, 8, 200, true),
            3
        );
        assert_eq!(urgent_supply_goal(100, 200, 0, 4, 8, 200, true), 0);
    }
}
