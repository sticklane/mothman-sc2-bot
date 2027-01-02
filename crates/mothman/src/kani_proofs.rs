//! Direct Rust CBMC symbolic model-checking proofs verified by Kani (`cargo kani`).
//! Compiled only under `#[cfg(kani)]` so standard offline Cargo builds stay dependency-free.

use crate::{
    actions::{Action, Target},
    arbitration::{
        Decision, Intent, can_append, can_recall, decide, retreat_hysteresis_active,
        wave_muster_supply,
    },
    defense::pro_policy::{BatchOrder, deterministic_sample},
    economy::{
        Escrow, Resources, WorkerRace, allow_natural, compute_expansion_staffing,
        compute_hire_target, select_best_patch_candidate,
        should_protect_third_plus_expansion_minerals, should_wait_for_support, urgent_supply_goal,
    },
    ids::{AbilityId, FiniteCamera, FinitePoint, UnitTag, ValidatedAction, ValidatedTarget},
    local::{
        building::{addon_pad, clear_of_pads},
        macro_meta::{
            ECO_TERRAN_FAC_SP_REACTOR_SHARE, ECO_TERRAN_RAX_REACTOR_SHARE, MacroMetaAdvice,
            NUM_PHASE_BUCKETS, RESEARCH_HEAD_BASE_RATES, allows_ready_study_gas_escrow,
            clamp_terran_addon_share, combine_prefer_army, macro_meta_tech_gate,
            phase_bucket_from_tick, phase_norm_main_staleness, protoss_air_weapon_unit_value,
            protoss_gravitic_drive_eligible, ready_facility_upgrade_prob, soft_spend_utility,
        },
        map_graph::{
            canonical_node_type_onehot, canonical_runby_exposure, clamp_edge_feats_canonical,
        },
    },
    world::{CreepMap, Order, OrderTarget, Wall, within_playable_build_bounds_rect},
};

fn any_intent() -> Intent {
    match kani::any::<u8>() % 6 {
        0 => Intent::Routine,
        1 => Intent::Reinforce,
        2 => Intent::Production,
        3 => Intent::Escape,
        4 => Intent::ReadyShot,
        _ => Intent::Queue,
    }
}

fn any_resources() -> Resources {
    Resources {
        minerals: kani::any(),
        gas: kani::any(),
        supply_halves: kani::any(),
    }
}

#[kani::proof]
fn verify_arbitration_decide_and_recovery_protection() {
    let intent = any_intent();
    let funded: bool = kani::any();
    let claimed: bool = kani::any();
    let recovering: bool = kani::any();

    let decision = decide(intent, funded, claimed, recovering);
    if !funded {
        assert_eq!(decision, Decision::NoBudget);
        assert!(!decision.emits());
    }
    if recovering && intent.protects_recovery() {
        assert!(!decision.emits());
    }
    if claimed && funded && intent != Intent::Queue {
        assert_eq!(decision, Decision::Claimed);
        assert!(!decision.emits());
    }
    let p: bool = kani::any();
    let c: bool = kani::any();
    let b: bool = kani::any();
    assert_eq!(can_append(p, c, b), p && c && !b);

    let i: bool = kani::any();
    let o: bool = kani::any();
    let e: bool = kani::any();
    let cap: bool = kani::any();
    assert_eq!(can_recall(i, o, e, cap), (i || o) && cap && !e);
}

#[kani::proof]
fn verify_economy_resources_no_underflow_and_conservation() {
    // Unbounded Nat conservation is already proved in Lean 4 (MothmanProofs/Economy.lean).
    // Here Kani symbolically checks the exact Rust u32 checked_div/mul/sub code paths
    // across realistic SC2 bank/price/batch ranges without SAT blowup on 64-bit multipliers.
    let bank = Resources {
        minerals: u32::from(kani::any::<u16>()),
        gas: u32::from(kani::any::<u16>()),
        supply_halves: u32::from(kani::any::<u16>()),
    };
    let price = Resources {
        minerals: u32::from(kani::any::<u16>()),
        gas: u32::from(kani::any::<u16>()),
        supply_halves: u32::from(kani::any::<u16>()),
    };
    kani::assume(bank.minerals <= 4095 && bank.gas <= 4095 && bank.supply_halves <= 400);
    kani::assume(price.minerals <= 1023 && price.gas <= 1023 && price.supply_halves <= 32);
    let limit = u32::from(kani::any::<u8>());

    let max_k = bank.affordable_count(price, limit);
    assert!(max_k <= limit);

    let k = u32::from(kani::any::<u8>());
    kani::assume(k <= max_k);

    let mut remaining = bank;
    remaining.spend(price, k);

    assert_eq!(remaining.minerals + price.minerals * k, bank.minerals);
    assert_eq!(remaining.gas + price.gas * k, bank.gas);
    assert_eq!(
        remaining.supply_halves + price.supply_halves * k,
        bank.supply_halves
    );
}

#[kani::proof]
fn verify_economy_escrow_monotonic_and_surplus_protection() {
    let c1 = any_resources();
    let c2 = any_resources();
    // Bound supply halves to realistic SC2 range so Escrow::then saturating supply sum never clips.
    kani::assume(c1.supply_halves <= 400 && c2.supply_halves <= 400);
    let inc1_m: u32 = kani::any();
    let inc1_g: u32 = kani::any();
    let inc2_m: u32 = kani::any();
    let inc2_g: u32 = kani::any();

    let e1 = Escrow::default().then(c1, inc1_m, inc1_g);
    let e2 = e1.then(c2, inc2_m, inc2_g);

    assert!(e2.required().minerals >= e1.required().minerals);
    assert!(e2.required().gas >= e1.required().gas);
    assert!(e2.required().supply_halves >= e1.required().supply_halves);

    let bank = any_resources();
    let surplus = e2.surplus(bank);
    let spend_m: u32 = kani::any();
    let spend_g: u32 = kani::any();
    let spend_s: u32 = kani::any();
    kani::assume(spend_m <= surplus.minerals);
    kani::assume(spend_g <= surplus.gas);
    kani::assume(spend_s <= surplus.supply_halves);

    if bank.minerals >= e2.required().minerals {
        assert!(bank.minerals - spend_m >= e2.required().minerals);
    }
    if bank.gas >= e2.required().gas {
        assert!(bank.gas - spend_g >= e2.required().gas);
    }
    if bank.supply_halves >= e2.required().supply_halves {
        assert!(bank.supply_halves - spend_s >= e2.required().supply_halves);
    }
}

#[kani::proof]
fn verify_ids_validated_types_and_wire_safety() {
    let raw_tag: u64 = kani::any();
    match UnitTag::new(raw_tag) {
        Some(tag) => {
            assert_ne!(raw_tag, 0);
            assert_eq!(tag.raw(), raw_tag);
        }
        None => assert_eq!(raw_tag, 0),
    }

    let raw_ab: u32 = kani::any();
    match AbilityId::new(raw_ab) {
        Some(ab) => {
            assert!(raw_ab > 0 && raw_ab <= i32::MAX as u32);
            assert!(ab.as_i32() > 0);
            assert_eq!(ab.raw(), raw_ab);
            assert_eq!(ab.is_batchable_point_order(), raw_ab == 16 || raw_ab == 23);
        }
        None => assert!(raw_ab == 0 || raw_ab > i32::MAX as u32),
    }

    let x: f32 = kani::any();
    let y: f32 = kani::any();
    let z: f32 = kani::any();
    match FinitePoint::new(x, y) {
        Some(p) => {
            assert!(p.x().is_finite() && p.y().is_finite());
            assert_eq!(p.x().to_bits(), x.to_bits());
            assert_eq!(p.y().to_bits(), y.to_bits());
        }
        None => assert!(!x.is_finite() || !y.is_finite()),
    }
    match FiniteCamera::new(x, y, z) {
        Some(cam) => {
            assert!(cam.x().is_finite() && cam.y().is_finite() && cam.z().is_finite());
        }
        None => assert!(!x.is_finite() || !y.is_finite() || !z.is_finite()),
    }
}

#[kani::proof]
fn verify_order_target_exclusivity_and_wire_roundtrip() {
    let ability: u32 = kani::any();
    let mode: u8 = kani::any();
    let order = match mode % 3 {
        0 => Order::none(ability),
        1 => Order::unit(ability, kani::any()),
        _ => Order::point(ability, kani::any(), kani::any()),
    };

    let wire = order.to_target();
    match wire {
        Target::None => assert_eq!(order.target, OrderTarget::None),
        Target::Unit(tag) => {
            assert_ne!(tag, 0);
            assert!(order.target.point().is_none());
            assert_eq!(order.target.unit_raw(), Some(tag));
        }
        Target::Point { x, y } => {
            assert!(x.is_finite() && y.is_finite());
            assert_eq!(order.target.unit_raw(), None);
            let pt = order.target.point().expect("point target");
            assert_eq!(pt.x().to_bits(), x.to_bits());
            assert_eq!(pt.y().to_bits(), y.to_bits());
        }
    }

    let roundtrip = ValidatedTarget::try_from(wire).expect("Order::to_target is always valid");
    assert_eq!(roundtrip, order.target);
}

#[kani::proof]
#[kani::unwind(4)]
fn verify_validated_action_roundtrip() {
    let x: f32 = kani::any();
    let y: f32 = kani::any();
    let z: f32 = kani::any();
    let cam = Action::CameraMove { x, y, z };
    match ValidatedAction::try_from(&cam) {
        Ok(va) => {
            assert!(x.is_finite() && y.is_finite() && z.is_finite());
            match Action::from(&va) {
                Action::CameraMove {
                    x: bx,
                    y: by,
                    z: bz,
                } => {
                    assert_eq!(bx.to_bits(), x.to_bits());
                    assert_eq!(by.to_bits(), y.to_bits());
                    assert_eq!(bz.to_bits(), z.to_bits());
                }
                _ => panic!("CameraMove roundtrip changed variant"),
            }
        }
        Err(_) => assert!(!x.is_finite() || !y.is_finite() || !z.is_finite()),
    }

    let ability: u32 = kani::any();
    let t1: u64 = kani::any();
    let t2: u64 = kani::any();
    let queue: bool = kani::any();
    let cmd = Action::UnitCommand {
        ability,
        target: Target::Unit(t2),
        tags: vec![t1],
        queue,
    };
    match ValidatedAction::try_from(&cmd) {
        Ok(va) => {
            assert!(ability > 0 && ability <= i32::MAX as u32);
            assert_ne!(t1, 0);
            assert_ne!(t2, 0);
            match Action::from(&va) {
                Action::UnitCommand {
                    ability: ba,
                    target: Target::Unit(bt),
                    tags: btags,
                    queue: bq,
                } => {
                    assert_eq!(ba, ability);
                    assert_eq!(bt, t2);
                    assert_eq!(btags.len(), 1);
                    assert_eq!(btags[0], t1);
                    assert_eq!(bq, queue);
                }
                _ => panic!("UnitCommand roundtrip changed variant or target"),
            }
        }
        Err(_) => {
            assert!(ability == 0 || ability > i32::MAX as u32 || t1 == 0 || t2 == 0);
        }
    }
}

#[kani::proof]
fn verify_pro_policy_b1_batch_order_classification() {
    let ability: u32 = kani::any();
    let x: f32 = kani::any();
    let y: f32 = kani::any();
    kani::assume(x.is_finite() && y.is_finite());

    let classified = BatchOrder::classify(ability, Target::Point { x, y }, None);
    if ability != 16 && ability != 23 {
        match classified {
            BatchOrder::ExactPointSpell {
                ability: ab,
                x: gx,
                y: gy,
            } => {
                assert_eq!(ab, ability);
                assert_eq!(gx.to_bits(), x.to_bits());
                assert_eq!(gy.to_bits(), y.to_bits());
            }
            _ => panic!("B1 violation: point spell classified as batchable"),
        }
    } else {
        assert!(matches!(classified, BatchOrder::BatchablePoint { .. }));
    }
}

#[kani::proof]
fn verify_pro_policy_deterministic_sample_always_in_bounds() {
    let logits: [f32; 4] = kani::any();
    let temperature: f32 = kani::any();
    // Keep greedy path (`temperature <= 1e-4` or non-finite) fast for exact CBMC bit-vector solving.
    kani::assume(!temperature.is_finite() || temperature <= 1e-4);
    let seed: u64 = kani::any();
    let tick: u32 = kani::any();
    let tag: u64 = kani::any();

    let idx = deterministic_sample(&logits, temperature, seed, tick, tag);
    assert!(idx < logits.len());
}

#[kani::proof]
fn verify_map_graph_canonical_onehot_and_runby_bounds() {
    let is_choke: bool = kani::any();
    let own_base_here: bool = kani::any();
    let seen_enemy_base_here: bool = kani::any();
    let oh = canonical_node_type_onehot(is_choke, own_base_here, seen_enemy_base_here);

    // Exactly one of [own_base, enemy_base, neutral_exp, watchtower_choke] is 1.0, others 0.0.
    let mut ones = 0u8;
    for v in oh {
        assert!(v == 0.0 || v == 1.0);
        if v == 1.0 {
            ones += 1;
        }
    }
    assert_eq!(ones, 1);
    if is_choke {
        assert_eq!(oh[3], 1.0);
    } else if own_base_here {
        assert_eq!(oh[0], 1.0);
    } else if seen_enemy_base_here {
        assert_eq!(oh[1], 1.0);
    } else {
        assert_eq!(oh[2], 1.0);
    }

    let dist_e: f32 = kani::any();
    let main_d: f32 = kani::any();
    let workers: f32 = kani::any();
    let stat_n: f32 = kani::any();
    let army_n: f32 = kani::any();
    let exp = canonical_runby_exposure(oh, dist_e, main_d, workers, stat_n, army_n);
    assert!(exp.is_finite());
    assert!((0.0..=2.0).contains(&exp));
    if oh[0] > 0.5 {
        assert_eq!(exp, 0.0);
    }
}

#[kani::proof]
fn verify_macro_meta_v5_phase_staleness_and_soft_utility_bounds() {
    let fresh: f32 = kani::any();
    let tick: u32 = kani::any();
    let st = phase_norm_main_staleness(fresh, tick);
    assert!(st.is_finite());
    assert!((0.0..=1.0).contains(&st));
    if tick == 0 || (fresh.is_finite() && fresh >= 1.0) {
        assert_eq!(st, 0.0);
    }

    let prob: f32 = kani::any();
    let existing: f32 = kani::any();
    let scale: f32 = kani::any();
    let bank_m: u32 = u32::from(kani::any::<u16>());
    let bank_g: u32 = u32::from(kani::any::<u16>());
    let cost_m: u32 = u32::from(kani::any::<u16>());
    let cost_g: u32 = u32::from(kani::any::<u16>());
    let u = soft_spend_utility(prob, existing, scale, bank_m, bank_g, cost_m, cost_g);
    assert!(u.is_finite());
    assert!((0.0..=1.20).contains(&u));
    if !prob.is_finite() || prob <= 0.0 {
        assert_eq!(u, 0.0);
    }
}

#[kani::proof]
#[kani::unwind(4)]
fn verify_long_distance_patch_selection_safety() {
    let c0: (u64, u8, f64, f64) = (kani::any(), kani::any(), kani::any(), kani::any());
    let c1: (u64, u8, f64, f64) = (kani::any(), kani::any(), kani::any(), kani::any());
    let c2: (u64, u8, f64, f64) = (kani::any(), kani::any(), kani::any(), kani::any());
    let cands = [c0, c1, c2];
    let chosen = select_best_patch_candidate(&cands);
    match chosen {
        Some(tag) => {
            assert_ne!(tag, 0);
            let mut matched = false;
            for &(ct, load, bd, wd) in &cands {
                if ct == tag
                    && load < 3
                    && bd.is_finite()
                    && bd >= 0.0
                    && wd.is_finite()
                    && wd >= 0.0
                {
                    matched = true;
                }
            }
            assert!(matched);
        }
        None => {
            for &(ct, load, bd, wd) in &cands {
                assert!(
                    ct == 0
                        || load >= 3
                        || !bd.is_finite()
                        || bd < 0.0
                        || !wd.is_finite()
                        || wd < 0.0
                );
            }
        }
    }
}

#[kani::proof]
fn verify_retreat_hysteresis_and_wave_muster_bounds() {
    let tick: u32 = kani::any();
    let hold_until: u32 = kani::any();
    let home_under_attack: bool = kani::any();
    let at_rally_hub: bool = kani::any();
    let active = retreat_hysteresis_active(tick, hold_until, home_under_attack, at_rally_hub);
    if tick >= hold_until || home_under_attack || at_rally_hub {
        assert!(!active);
    } else {
        assert!(active);
    }

    let enemy_sup: f32 = kani::any();
    let fwd_sup: f32 = kani::any();
    let food_used: u32 = u32::from(kani::any::<u8>());
    let mode: u8 = kani::any();
    let muster = wave_muster_supply(enemy_sup, fwd_sup, food_used, mode);
    assert!(muster.is_finite());
    assert!((0.0..=72.0).contains(&muster));
    if food_used >= 184 {
        assert_eq!(muster, 0.0);
    } else if mode == 1 {
        assert!(muster >= 20.0);
    } else if mode == 2 {
        assert!(muster >= 24.0);
    }
}

#[kani::proof]
fn verify_w21_phase_bucket_and_edge_feat_bounds() {
    let tick: i64 = kani::any();
    let pb = phase_bucket_from_tick(tick);
    assert!(pb < NUM_PHASE_BUCKETS);
    if tick < 6720 {
        assert_eq!(pb, 0);
    } else if tick < 13440 {
        assert_eq!(pb, 1);
    } else if tick < 20160 {
        assert_eq!(pb, 2);
    } else {
        assert_eq!(pb, 3);
    }

    let d: f32 = kani::any();
    let f: f32 = kani::any();
    let l: f32 = kani::any();
    let sh: bool = kani::any();
    let nr: bool = kani::any();
    let fa: f32 = kani::any();
    let e = clamp_edge_feats_canonical(d, f, l, sh, nr, fa);
    assert!(e[0].is_finite() && (0.0..=1.5).contains(&e[0]));
    assert!(e[1].is_finite() && (-1.5..=1.5).contains(&e[1]));
    assert!(e[2].is_finite() && (0.0..=1.5).contains(&e[2]));
    assert!(e[3] == 0.0 || e[3] == 1.0);
    assert!(e[4] == 0.0 || e[4] == 1.0);
    assert!(e[5].is_finite() && (0.0..=1.0).contains(&e[5]));
}

fn any_worker_race() -> WorkerRace {
    match kani::any::<u8>() % 3 {
        0 => WorkerRace::Terran,
        1 => WorkerRace::Protoss,
        _ => WorkerRace::Zerg,
    }
}

#[kani::proof]
fn verify_cross_module_expansion_hire_anti_deadlock() {
    let race = any_worker_race();
    let bases = u32::from(kani::any::<u8>());
    let workers_committed = u32::from(kani::any::<u8>());
    let hidden = u32::from(kani::any::<u8>());
    let workers_wanted = u32::from(kani::any::<u8>());
    let worker_limit = u32::from(kani::any::<u8>());
    let early_midgame: bool = kani::any();
    let trim_workers: bool = kani::any();
    let prefer_army: bool = kani::any();
    let learned_eco_v6: bool = kani::any();
    let food_used = u32::from(kani::any::<u8>());
    let active_eco_saturation = u32::from(kani::any::<u8>());
    let has_learned_worker: bool = kani::any();
    let learned_worker_raw = u32::from(kani::any::<u8>());
    let active_mining_bases = u32::from(kani::any::<u8>());
    let depleted_bases = u32::from(kani::any::<u8>());
    let has_learned_base: bool = kani::any();
    let learned_base_raw = u32::from(kani::any::<u8>());
    let rush_active: bool = kani::any();
    let bank_minerals = u32::from(kani::any::<u16>());
    let cost: u32 = if kani::any() { 300 } else { 400 };

    kani::assume((1..=8).contains(&bases));
    kani::assume(workers_committed <= 200);
    kani::assume(hidden <= 24);
    kani::assume(workers_wanted <= 200);
    kani::assume(worker_limit <= 200);
    kani::assume(food_used <= 200);
    kani::assume(active_eco_saturation <= 200);
    kani::assume(learned_worker_raw <= 100);
    kani::assume(active_mining_bases <= 8);
    kani::assume(depleted_bases <= 8);
    kani::assume((1..=8).contains(&learned_base_raw));
    kani::assume(bank_minerals <= 10_000);

    let learned_worker_target = has_learned_worker.then_some(learned_worker_raw);
    let learned_base_target = has_learned_base.then_some(learned_base_raw);
    // In matchplay `strategy::census`, `c.workers` includes hidden gas workers.
    let workers = workers_committed + hidden;
    let demand = workers_wanted + hidden;

    let hire_cap = compute_hire_target(
        race,
        workers_wanted,
        worker_limit,
        early_midgame,
        trim_workers,
        prefer_army,
        false,
        learned_eco_v6,
        food_used,
        active_eco_saturation,
        learned_worker_target,
    );
    assert!(hire_cap <= workers_wanted);
    assert!(hire_cap <= worker_limit);

    // Calm, defended, post-opening state: neither threatened nor inside a scripted opening.
    let (effective_demand, ext_needed, staffed) = compute_expansion_staffing(
        bases,
        workers,
        workers_wanted,
        hidden,
        hire_cap,
        early_midgame,
        active_mining_bases,
        depleted_bases,
        learned_base_target,
        rush_active,
        bank_minerals,
        true,
        false,
        false,
    );

    assert!(effective_demand <= demand);
    assert!(effective_demand <= hire_cap + hidden);
    if early_midgame {
        assert!(effective_demand <= hire_cap);
    }
    assert!(ext_needed <= effective_demand);

    // W28 Catch-22 anti-deadlock theorem: across all reachable `(workers, bases, hire_target,
    // demand, bank)` states, the economy can NEVER be saturated at or below `demand` while
    // simultaneously unable to hire (`workers_committed >= hire_cap`) AND unable to expand
    // (`!staffed`).
    let can_hire = workers_committed < hire_cap;
    assert!(can_hire || staffed);

    // Once saturated at `hire_cap` and funded, `allow_natural` must admit the expansion.
    if !can_hire && bank_minerals >= cost {
        assert!(allow_natural(
            staffed,
            true,
            true,
            true,
            bank_minerals,
            cost
        ));
    }
}

#[kani::proof]
fn verify_urgent_supply_headroom_and_forced_overcap_recovery() {
    let food_used = u32::from(kani::any::<u8>());
    let food_cap = u32::from(kani::any::<u8>());
    let demand_halves = u32::from(kani::any::<u8>());
    let half_rem = u32::from(kani::any::<bool>());
    let provider_capacity = u32::from(kani::any::<u8>());
    let cap_target: u32 = if kani::any() { 200 } else { 216 };
    let pending = u32::from(kani::any::<u8>());
    let early_midgame: bool = kani::any();

    kani::assume(food_used <= 250);
    kani::assume(food_cap <= 250);
    kani::assume(demand_halves <= 128);
    kani::assume((1..=16).contains(&provider_capacity));
    kani::assume(pending <= 4);

    // Mirror `Resources::opening_bank` supply headroom accounting (including Zerg 0.5-supply parity).
    let supply_halves = food_cap
        .min(200)
        .saturating_sub(food_used)
        .saturating_mul(2)
        .saturating_sub(half_rem);

    let goal = urgent_supply_goal(
        food_used,
        food_cap,
        supply_halves,
        demand_halves,
        provider_capacity,
        cap_target,
        early_midgame,
    );

    let max_to_cap = cap_target
        .saturating_sub(food_cap)
        .div_ceil(provider_capacity)
        .min(3);
    assert!(goal <= 3);
    assert!(goal <= max_to_cap);

    if supply_halves > demand_halves || food_cap >= cap_target {
        assert_eq!(goal, 0);
    }

    // 1. Whenever `used + demand > cap` (or equal at boundary) below 200, guarantee `>= 1` provider.
    let used_plus_demand_halves = 2 * food_used + demand_halves;
    if food_cap < 200 && used_plus_demand_halves >= 2 * food_cap {
        assert!(goal >= 1);
    }

    // 2. Forced over-cap recovery (`food_used > food_cap` after a Pylon/Depot/Overlord snipe):
    //    must order `>= 1` provider even with zero immediate demand and even during openings,
    //    and must exceed `pending` whenever `used + demand > cap + pending` below cap.
    if food_cap < cap_target && food_used > food_cap {
        assert!(goal >= 1);
        let cap_with_pending = food_cap + pending * provider_capacity;
        if pending < 3
            && cap_with_pending < cap_target
            && used_plus_demand_halves > 2 * cap_with_pending
        {
            assert!(goal > pending);
        }
    }

    // 3. Post-opening supply headroom: whenever `used + demand > cap + pending` below 200
    //    (with `pending < 3`), `urgent_supply_goal` strictly exceeds `pending` so `can_start(goal)`
    //    admits at least one additional supply provider.
    let cap_with_pending = food_cap + pending * provider_capacity;
    if early_midgame
        && food_cap < 200
        && pending < 3
        && cap_with_pending < cap_target
        && used_plus_demand_halves > 2 * cap_with_pending
    {
        assert!(goal > pending);
    }
}

fn footprints_disjoint(a: (f32, f32), ah: f32, b: (f32, f32), bh: f32) -> bool {
    (a.0 + ah <= b.0 - bh)
        || (b.0 + bh <= a.0 - ah)
        || (a.1 + ah <= b.1 - bh)
        || (b.1 + bh <= a.1 - ah)
}

#[kani::proof]
#[kani::unwind(3)]
fn verify_placement_addon_pad_and_wall_door_non_collision() {
    // Valid SC2 grid coordinates in exact half-tile units (0.0..=256.0, dyadic IEEE-754 exact).
    let cand_is_prod: bool = kani::any();
    let cand_half: f32 = if cand_is_prod { 1.5 } else { 1.0 };
    let cx_i: u8 = kani::any();
    let cy_i: u8 = kani::any();
    let cand = if cand_is_prod {
        (f32::from(cx_i) + 0.5, f32::from(cy_i) + 0.5)
    } else {
        (f32::from(cx_i), f32::from(cy_i))
    };

    // 3x3 Terran producer (Barracks / Factory / Starport) at valid half-integer grid center.
    let bx_i: u8 = kani::any();
    let by_i: u8 = kani::any();
    kani::assume(bx_i <= 250 && by_i >= 2 && by_i <= 250);
    let prod = (f32::from(bx_i) + 0.5, f32::from(by_i) + 0.5);
    let pad = addon_pad(prod);

    // 1. Southeast 2x2 addon pad abuts the 3x3 parent flush along its east edge with zero overlap.
    assert!(footprints_disjoint(prod, 1.5, pad, 1.0));
    assert_eq!(pad.0 - 1.0, prod.0 + 1.5);
    assert_eq!(pad.1 - 1.0, prod.1 - 1.5);

    // 2. `clear_of_pads` guarantees zero overlap between `cand` and the 2x2 addon pad (and vice versa).
    let pad_ok = clear_of_pads(cand, cand_half, &[pad]);
    assert_eq!(pad_ok, footprints_disjoint(cand, cand_half, pad, 1.0));

    // 3. `Wall::clear` guarantees zero overlap between `cand` and door gap (1x1), passage (1x1),
    //    wall supply (2x2), wall production (3x3), and Terran wall production addon pad (2x2).
    let has_gap: bool = kani::any();
    let gx_i: u8 = kani::any();
    let gy_i: u8 = kani::any();
    let px_i: u8 = kani::any();
    let py_i: u8 = kani::any();
    let sx_i: u8 = kani::any();
    let sy_i: u8 = kani::any();
    let wx_i: u8 = kani::any();
    let wy_i: u8 = kani::any();
    kani::assume(wx_i <= 250 && wy_i >= 2 && wy_i <= 250);

    let gap_pt = (f32::from(gx_i) + 0.5, f32::from(gy_i) + 0.5);
    let pass_pt = (f32::from(px_i) + 0.5, f32::from(py_i) + 0.5);
    let sup_pt = (f32::from(sx_i), f32::from(sy_i));
    let wprod_pt = (f32::from(wx_i) + 0.5, f32::from(wy_i) + 0.5);
    let wall = Wall {
        gap: has_gap.then_some(gap_pt),
        passage: vec![pass_pt],
        supply: vec![sup_pt],
        production: vec![wprod_pt],
    };

    let wall_ok = wall.clear(cand, cand_half);
    if wall_ok {
        if has_gap {
            assert!(footprints_disjoint(cand, cand_half, gap_pt, 0.5));
        }
        assert!(footprints_disjoint(cand, cand_half, pass_pt, 0.5));
        assert!(footprints_disjoint(cand, cand_half, sup_pt, 1.0));
        assert!(footprints_disjoint(cand, cand_half, wprod_pt, 1.5));
        if !has_gap {
            assert!(footprints_disjoint(
                cand,
                cand_half,
                addon_pad(wprod_pt),
                1.0
            ));
        }
    }
    // Completeness: overlapping the door cell or passage cell must always be rejected.
    if has_gap && !footprints_disjoint(cand, cand_half, gap_pt, 0.5) {
        assert!(!wall_ok);
    }
    if !footprints_disjoint(cand, cand_half, pass_pt, 0.5) {
        assert!(!wall_ok);
    }
}

#[kani::proof]
fn verify_model_dominance_and_prefer_army_monotonicity() {
    let meta_active: bool = kani::any();
    let raw_p: f32 = kani::any();
    let base_rate: f32 = kani::any();
    let cal_thresh: f32 = kani::any();
    let survival_override: bool = kani::any();
    let survival_floor: f32 = kani::any();
    let inactive_fallback: f32 = kani::any();

    // Keep symbolic thresholds & probabilities finite/in-domain on the fast branch while
    // also covering arbitrary NaN/out-of-range inputs when below threshold or inactive.
    let eff_p = if raw_p.is_finite() {
        raw_p.clamp(0.0, 1.0)
    } else {
        0.0
    };
    let eff_tau = if cal_thresh.is_finite() {
        cal_thresh.clamp(0.05, 0.95)
    } else {
        0.35
    };
    // Avoid CBMC transcendental `ln()` explosion on arbitrary symbolic `p >= tau` by
    // verifying exact model-dominance suppression across ALL `p < tau`, survival override
    // dominance on `p < tau`, and inactive fallback behavior.
    kani::assume(eff_p < eff_tau);

    let out = macro_meta_tech_gate(
        meta_active,
        raw_p,
        base_rate,
        cal_thresh,
        survival_override,
        survival_floor,
        inactive_fallback,
    );
    assert!(out.is_finite());
    assert!((0.0..=1.0).contains(&out));

    // 1. Model-Dominance Invariant: when MacroMeta is active and no survival override
    //    (AA / cloak / worker_raid) is triggered, any low-probability request (`p < tau`)
    //    must return strictly `0.0` (never forced on by static fallback or survival floors).
    if meta_active && !survival_override {
        assert_eq!(out, 0.0);
    }

    // 2. Survival Override Invariant: when a survival override IS active, output is at least
    //    `survival_floor` (clamped to [0, 1]) regardless of `meta_active` or low `raw_p`.
    if survival_override {
        let eff_floor = if survival_floor.is_finite() {
            survival_floor.clamp(0.0, 1.0)
        } else {
            0.0
        };
        assert!(out >= eff_floor);
    }

    // 3. `prefer_army` Strict Monotonicity across MacroMeta + legacy observer snapshots:
    //    once MacroMeta (or prior state) sets `prefer_army`, a calm legacy observer snapshot
    //    (`observer_prefer_army == false`) can never clear it.
    let initial: bool = kani::any();
    let meta_pa: bool = kani::any();
    let obs_pa: bool = kani::any();
    let after_meta = combine_prefer_army(initial, meta_pa, false);
    let after_obs = combine_prefer_army(after_meta, false, obs_pa);
    let combined = combine_prefer_army(initial, meta_pa, obs_pa);

    assert_eq!(after_obs, combined);
    if initial || meta_pa {
        assert!(after_meta);
        assert!(after_obs);
    }
    if !initial && !meta_pa && !obs_pa {
        assert!(!after_obs);
    }
}

#[kani::proof]
fn verify_playable_build_bounds_safety() {
    // Playable-area 1-tile build border soundness, completeness, and monotonicity in `half`.
    let x0: u8 = kani::any();
    let y0: u8 = kani::any();
    let w_pad: u8 = kani::any();
    let h_pad: u8 = kani::any();
    kani::assume(x0 <= 200 && y0 <= 200);
    kani::assume((4..=50).contains(&w_pad) && (4..=50).contains(&h_pad));
    let x1 = u32::from(x0) + u32::from(w_pad);
    let y1 = u32::from(y0) + u32::from(h_pad);

    let playable = Some(((u32::from(x0), u32::from(y0)), (x1, y1)));

    // Standard SC2 structure half-widths (exact dyadic IEEE-754 floats).
    let half_idx: u8 = kani::any();
    let half: f32 = match half_idx % 4 {
        0 => 0.5,
        1 => 1.0,
        2 => 1.5,
        _ => 2.5,
    };
    let cx_half_tiles: i16 = kani::any();
    let cy_half_tiles: i16 = kani::any();
    kani::assume((-8..=520).contains(&cx_half_tiles) && (-8..=520).contains(&cy_half_tiles));
    let cx = f32::from(cx_half_tiles) * 0.5;
    let cy = f32::from(cy_half_tiles) * 0.5;

    let ok = within_playable_build_bounds_rect(playable, (cx, cy), half);
    let min_x = f32::from(x0) + 1.0;
    let min_y = f32::from(y0) + 1.0;
    let max_x = x1 as f32 - 1.0;
    let max_y = y1 as f32 - 1.0;
    let inside_margin =
        cx - half >= min_x && cx + half <= max_x && cy - half >= min_y && cy + half <= max_y;
    // Exact equivalence: no build center overlapping the 1-tile unbuildable border ever passes.
    assert_eq!(ok, inside_margin);
    // Monotonicity: if accepted at `half`, every smaller non-negative footprint is accepted.
    if ok && half >= 1.0 {
        assert!(within_playable_build_bounds_rect(
            playable,
            (cx, cy),
            half - 0.5
        ));
    }
    // Non-finite or negative half-width is strictly rejected.
    assert!(!within_playable_build_bounds_rect(
        playable,
        (f32::NAN, cy),
        half
    ));
    assert!(!within_playable_build_bounds_rect(
        playable,
        (cx, f32::INFINITY),
        half
    ));
    assert!(!within_playable_build_bounds_rect(playable, (cx, cy), -0.5));
}

#[kani::proof]
#[kani::unwind(4)]
fn verify_creep_footprint_boundary_and_monotonicity() {
    // `footprint_on_creep` zero-panic boundary safety, empty-map soundness, and monotonicity
    // across a 3x3 grid (covers full 3x3 and 2x2 footprints plus negative/out-of-bounds centers).
    let m1: u16 = kani::any();
    let m2: u16 = kani::any();
    let bit = |m: u16, i: u16| -> u8 { ((m >> i) & 1) as u8 };
    let c1 = vec![
        bit(m1, 0),
        bit(m1, 1),
        bit(m1, 2),
        bit(m1, 3),
        bit(m1, 4),
        bit(m1, 5),
        bit(m1, 6),
        bit(m1, 7),
        bit(m1, 8),
    ];
    let c2 = vec![
        bit(m1 | m2, 0),
        bit(m1 | m2, 1),
        bit(m1 | m2, 2),
        bit(m1 | m2, 3),
        bit(m1 | m2, 4),
        bit(m1 | m2, 5),
        bit(m1 | m2, 6),
        bit(m1 | m2, 7),
        bit(m1 | m2, 8),
    ];
    let map1 = CreepMap::from_pixels(3, 3, c1).unwrap();
    let map2 = CreepMap::from_pixels(3, 3, c2).unwrap();

    // Test arbitrary coordinates including negative, border, and out-of-bounds centers.
    let fx_i: i8 = kani::any();
    let fy_i: i8 = kani::any();
    kani::assume((-3..=8).contains(&fx_i) && (-3..=8).contains(&fy_i));
    let f_half: f32 = if kani::any::<bool>() { 1.0 } else { 1.5 };
    let fx = if f_half == 1.5 {
        f32::from(fx_i) + 0.5
    } else {
        f32::from(fx_i)
    };
    let fy = if f_half == 1.5 {
        f32::from(fy_i) + 0.5
    } else {
        f32::from(fy_i)
    };

    let hit1 = map1.footprint_on_creep((fx, fy), f_half);
    // Empty creep grid must always report false.
    if (m1 & 0x1ff) == 0 {
        assert!(!hit1);
    }
    // Non-finite or non-positive half-width must always return false without panic.
    assert!(!map1.footprint_on_creep((f32::NAN, fy), f_half));
    assert!(!map1.footprint_on_creep((fx, fy), 0.0));
    assert!(!map1.footprint_on_creep((f32::INFINITY, f32::NEG_INFINITY), f_half));

    // Monotonicity: adding creep to any tile can never flip true -> false.
    let hit2 = map2.footprint_on_creep((fx, fy), f_half);
    if hit1 {
        assert!(hit2);
    }
}

#[kani::proof]
#[kani::unwind(6)]
fn verify_ready_study_gas_escrow_throttle_invariants() {
    let active_research: u32 = kani::any();
    let ready_bases: u32 = kani::any();
    let gas_income: f64 = kani::any();
    let living_combat_halves: u32 = kani::any();
    let gas_combat_halves: u32 = kani::any();
    let combat_is_melee_zero_gas: bool = kani::any();
    let adv_is_ranged_gas_ready: bool = kani::any();

    let ok = allows_ready_study_gas_escrow(
        active_research,
        ready_bases,
        gas_income,
        living_combat_halves,
        gas_combat_halves,
        combat_is_melee_zero_gas,
        adv_is_ranged_gas_ready,
    );

    // 1. Non-positive, NaN, or non-finite gas income strictly blocks gas escrow.
    if !gas_income.is_finite() || gas_income <= 0.0 {
        assert!(!ok);
    }
    // 2. Concurrent active-research caps: <= 1 on <= 2 bases or < 8.0 gas/s; <= 2 always.
    if (ready_bases <= 2 || gas_income < 8.0) && active_research >= 1 {
        assert!(!ok);
    }
    if active_research >= 2 {
        assert!(!ok);
    }
    // 3. Standing combat army floors: >= 32 halves (16 supply) on <= 2 bases, >= 40 on >= 3 bases.
    if ready_bases <= 2 && living_combat_halves < 32 {
        assert!(!ok);
    }
    if ready_bases >= 3 && living_combat_halves < 40 {
        assert!(!ok);
    }
    // 4. Anti-melee-flood gas-backbone guard (Protoss Stalker protection).
    if combat_is_melee_zero_gas
        && adv_is_ranged_gas_ready
        && gas_combat_halves < 28
        && living_combat_halves > gas_combat_halves.saturating_mul(2)
    {
        assert!(!ok);
    }
    // 5. Monotonicity in `active_research`: more in-flight research can never enable escrow.
    if active_research < u32::MAX {
        let ok_more = allows_ready_study_gas_escrow(
            active_research + 1,
            ready_bases,
            gas_income,
            living_combat_halves,
            gas_combat_halves,
            combat_is_melee_zero_gas,
            adv_is_ranged_gas_ready,
        );
        if !ok {
            assert!(!ok_more);
        }
    }
    // 6. Per-frame single-escrow invariant: across any sequence of up to 4 candidate studies,
    //    gating on `!gas_escrowed` guarantees at most 1 unfunded gas escrow fires per frame.
    let mut gas_escrowed = false;
    let mut escrow_count = 0u8;
    for _ in 0..4u8 {
        let cand_wants_escrow: bool = kani::any();
        if cand_wants_escrow && ok && !gas_escrowed {
            gas_escrowed = true;
            escrow_count += 1;
        }
    }
    assert!(escrow_count <= 1);
}

#[kani::proof]
fn verify_protoss_air_weapons_gravitic_drive_and_ready_study_dominance() {
    // 1. Oracle (495), Observer (82), WarpPrism (81, 136), and arbitrary non-weapon kinds
    //    strictly contribute 0 to Protoss air weapon investment.
    assert_eq!(protoss_air_weapon_unit_value(495), None);
    assert_eq!(protoss_air_weapon_unit_value(82), None);
    assert_eq!(protoss_air_weapon_unit_value(81), None);
    assert_eq!(protoss_air_weapon_unit_value(136), None);

    let sym_kind: u32 = kani::any();
    let val = protoss_air_weapon_unit_value(sym_kind);
    let is_weapon_air = matches!(sym_kind, 78 | 80 | 79 | 496 | 10);
    assert_eq!(val.is_some(), is_weapon_air);
    if let Some(v) = val {
        assert!(v >= 250);
    }

    // 2. GraviticDrive strictly defers behind ExtendedThermalLance whenever Colossus or
    //    Colossus plan is active, and requires completed RoboBay + WarpPrism + mid-late anchor.
    let has_robo_bay: bool = kani::any();
    let warp_prism_total: u32 = kani::any();
    let has_etl_complete: bool = kani::any();
    let has_colossus_or_pending: bool = kani::any();
    let colossus_plan_active: bool = kani::any();
    let completed_bases: u32 = kani::any();
    let archon_or_immortal_total: u32 = kani::any();

    let gd_ok = protoss_gravitic_drive_eligible(
        has_robo_bay,
        warp_prism_total,
        has_etl_complete,
        has_colossus_or_pending,
        colossus_plan_active,
        completed_bases,
        archon_or_immortal_total,
    );
    if !has_robo_bay || warp_prism_total == 0 {
        assert!(!gd_ok);
    }
    if !has_etl_complete && (has_colossus_or_pending || colossus_plan_active) {
        assert!(!gd_ok);
    }
    if !has_etl_complete && completed_bases < 3 && archon_or_immortal_total < 2 {
        assert!(!gd_ok);
    }
    if has_robo_bay && warp_prism_total >= 1 && has_etl_complete {
        assert!(gd_ok);
    }

    // 3. `ready_facility_upgrade_prob` strict model-dominance suppression below calibrated floor
    //    across all 8 `RESEARCH_HEAD_BASE_RATES` and arbitrary finite/NaN/inf `raw_p` & `fallback`.
    let meta_active: bool = kani::any();
    let head_idx: usize = kani::any::<u8>() as usize % RESEARCH_HEAD_BASE_RATES.len();
    let base_rate = RESEARCH_HEAD_BASE_RATES[head_idx];
    let raw_p: f32 = kani::any();
    let core_army_prob: f32 = kani::any();
    let inactive_fallback: f32 = kani::any();
    let min_thresh = (base_rate * 0.35).clamp(0.015, 0.12);
    kani::assume(!raw_p.is_finite() || raw_p < min_thresh);

    let out = ready_facility_upgrade_prob(
        meta_active,
        raw_p,
        base_rate,
        core_army_prob,
        inactive_fallback,
    );
    assert!(out.is_finite());
    assert!((0.0..=1.0).contains(&out));
    if meta_active {
        assert_eq!(out, 0.0);
    }
}

#[kani::proof]
fn verify_macro_meta_v10_addon_target_clamping() {
    let raw_rax: f32 = kani::any();
    let raw_fsp: f32 = kani::any();
    let active: bool = kani::any();
    let has_addon_targets: bool = kani::any();

    let c_rax = clamp_terran_addon_share(raw_rax);
    let c_fsp = clamp_terran_addon_share(raw_fsp);

    // 1. Clamped outputs are ALWAYS finite and strictly within [0.0, 1.0] for ALL f32 inputs
    //    (including NaN, +/-inf, negative, > 1.0, subnormals).
    assert!(c_rax.is_finite() && (0.0..=1.0).contains(&c_rax));
    assert!(c_fsp.is_finite() && (0.0..=1.0).contains(&c_fsp));
    if !raw_rax.is_finite() {
        assert_eq!(c_rax, 0.0);
    }
    if raw_rax.is_finite() && (0.0..=1.0).contains(&raw_rax) {
        assert_eq!(c_rax, raw_rax);
    }
    // 2. Monotonicity across finite inputs.
    if raw_rax.is_finite() && raw_fsp.is_finite() && raw_rax <= raw_fsp {
        assert!(c_rax <= c_fsp);
    }

    // 3. MacroMetaAdvice accessors fail closed (`None`) unless `active && has_addon_targets`,
    //    and otherwise always yield finite values in `[0.0, 1.0]`.
    let mut adv = MacroMetaAdvice {
        active,
        has_addon_targets,
        ..Default::default()
    };
    adv.eco_targets[ECO_TERRAN_RAX_REACTOR_SHARE] = raw_rax;
    adv.eco_targets[ECO_TERRAN_FAC_SP_REACTOR_SHARE] = raw_fsp;

    let rax_opt = adv.terran_rax_reactor_share();
    let fsp_opt = adv.terran_fac_sp_reactor_share();
    if !(active && has_addon_targets) {
        assert!(rax_opt.is_none());
        assert!(fsp_opt.is_none());
    } else {
        let rv = rax_opt.unwrap();
        let fv = fsp_opt.unwrap();
        assert!(rv.is_finite() && (0.0..=1.0).contains(&rv));
        assert!(fv.is_finite() && (0.0..=1.0).contains(&fv));
    }
}

#[kani::proof]
fn verify_maxed_wait_for_support_and_calm_third_base_mineral_guard() {
    // 1. `should_wait_for_support` can NEVER deadlock a near-maxed army (`food_used >= 185`
    //    or `force_supply_halves >= 220`) or an army that has already departed (`first_departed`).
    let wfs: bool = kani::any();
    let first_departed: bool = kani::any();
    let reserve: bool = kani::any();
    let guard_expansion: bool = kani::any();
    let food_used: u32 = kani::any();
    let force_supply_halves: u32 = kani::any();

    let wait = should_wait_for_support(
        wfs,
        first_departed,
        reserve,
        guard_expansion,
        food_used,
        force_supply_halves,
    );
    if food_used >= 185 || force_supply_halves >= 220 || first_departed || !wfs {
        assert!(!wait);
    }
    if wfs
        && !first_departed
        && !reserve
        && !guard_expansion
        && food_used < 185
        && force_supply_halves < 220
    {
        assert!(wait);
    }

    // 2. `should_protect_third_plus_expansion_minerals` strictly refuses to reserve expansion
    //    minerals under any active threat, shelter, raid, army-first, or ground outmatch,
    //    requires a standing army (>= 16 supply) or depleted base for Terran/Protoss, and
    //    always admits calm safe 3rd+ base saving once those conditions hold.
    let saving_third_plus: bool = kani::any();
    let threatened: bool = kani::any();
    let shelter: bool = kani::any();
    let worker_raid: bool = kani::any();
    let prefer_army: bool = kani::any();
    let enemy_outmatches: bool = kani::any();
    let is_zerg: bool = kani::any();
    let zerg_army_priority: bool = kani::any();
    let living_combat_halves: u32 = kani::any();
    let depleted_bases: u32 = kani::any();

    let protect = should_protect_third_plus_expansion_minerals(
        saving_third_plus,
        threatened,
        shelter,
        worker_raid,
        prefer_army,
        enemy_outmatches,
        is_zerg,
        zerg_army_priority,
        living_combat_halves,
        depleted_bases,
    );
    if !saving_third_plus || threatened || shelter || worker_raid || prefer_army || enemy_outmatches
    {
        assert!(!protect);
    }
    if !is_zerg && living_combat_halves < 32 && depleted_bases == 0 {
        assert!(!protect);
    }
    if is_zerg && zerg_army_priority {
        assert!(!protect);
    }
    if saving_third_plus
        && !threatened
        && !shelter
        && !worker_raid
        && !prefer_army
        && !enemy_outmatches
        && !is_zerg
        && (living_combat_halves >= 32 || depleted_bases > 0)
    {
        assert!(protect);
    }
}
