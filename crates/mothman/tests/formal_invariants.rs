//! Executable formal invariant & stateful model-checking tests bridging the
//! machine-checked Lean 4 theorems in `formal/MothmanProofs/` directly to the
//! compiled Rust runtime in `crates/mothman`.

use mothman::{
    actions::{Action, ActionCodecError, Target, encode_request, encode_validated_request},
    arbitration::{Decision, Frame, Intent, OwnedDecision, can_append, can_recall, decide},
    defense::{
        Proposal,
        pro_policy::{UnitDecision, batch_proposals, throttle_front_proposals},
    },
    economy::{
        Claim, Escrow, InvalidReceipt, PairPurchase, ProducerTag, ProductionSlot, Purchase,
        ResourceLedger, Resources, UpgradeId,
    },
    ids::{
        AbilityId, FiniteCamera, FinitePoint, GameTick, NonEmptyTags, SourceId, UnitTag,
        UnitTypeId, ValidatedAction, ValidatedTarget,
    },
    scheduler::{Candidate, Caps, Scheduler},
    world::{MapInfo, Unit, World},
};
use std::{
    collections::{HashMap, HashSet},
    num::NonZeroU32,
};

struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed | 1)
    }

    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn next_usize(&mut self, bound: usize) -> usize {
        (self.next_u64() as usize) % bound
    }

    fn next_u32(&mut self, bound: u32) -> u32 {
        (self.next_u64() as u32) % bound
    }

    fn next_bool(&mut self) -> bool {
        (self.next_u64() & 1) == 1
    }
}

fn flat_open_map() -> MapInfo {
    let mut raw = vec![
        0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
    ];
    raw.extend([0xff; 32]);
    MapInfo::decode(&raw).expect("valid synthetic 16x16 open map")
}

#[test]
fn validated_domain_types_bijection_and_total_encoding() {
    assert_eq!(UnitTag::new(0), None);
    assert_eq!(UnitTag::new(42).map(UnitTag::raw), Some(42));
    assert_eq!(AbilityId::new(0), None);
    assert_eq!(AbilityId::new(i32::MAX as u32 + 1), None);
    assert_eq!(AbilityId::new(u32::MAX), None);
    assert_eq!(AbilityId::MOVE.raw(), 16);
    assert_eq!(AbilityId::ATTACK.raw(), 23);
    assert_eq!(AbilityId::MERGE_ARCHON.raw(), 1766);
    assert_eq!(AbilityId::RALLY.raw(), 3673);
    assert!(AbilityId::MOVE.is_batchable_point_order());
    assert!(AbilityId::ATTACK.is_batchable_point_order());
    assert!(!AbilityId::RALLY.is_batchable_point_order());
    assert!(!AbilityId::MERGE_ARCHON.is_batchable_point_order());
    assert_eq!(UnitTypeId(48).raw(), 48);
    assert_eq!(SourceId(7).raw(), 7);
    assert_eq!(GameTick(6768).saturating_sub(GameTick(6720)), 48);

    assert_eq!(FinitePoint::new(f32::NAN, 1.0), None);
    assert_eq!(FinitePoint::new(1.0, f32::INFINITY), None);
    assert_eq!(FinitePoint::new(f32::NEG_INFINITY, 0.0), None);
    assert!(FinitePoint::new(12.5, 34.25).is_some());
    assert_eq!(FiniteCamera::new(1.0, f32::NAN, 0.0), None);
    assert_eq!(NonEmptyTags::from_raw(&[]), None);
    assert_eq!(NonEmptyTags::from_raw(&[1, 0, 2]), None);
    assert!(NonEmptyTags::from_raw(&[1, 2]).is_some());

    let cases = [
        Action::UnitCommand {
            ability: 0,
            target: Target::None,
            tags: vec![1],
            queue: false,
        },
        Action::UnitCommand {
            ability: i32::MAX as u32 + 1,
            target: Target::None,
            tags: vec![1],
            queue: false,
        },
        Action::UnitCommand {
            ability: 23,
            target: Target::None,
            tags: vec![],
            queue: false,
        },
        Action::UnitCommand {
            ability: 23,
            target: Target::None,
            tags: vec![1, 0],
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
            target: Target::Point {
                x: f32::NAN,
                y: 2.0,
            },
            tags: vec![1],
            queue: false,
        },
        Action::UnitCommand {
            ability: 23,
            target: Target::Point { x: 10.0, y: 20.0 },
            tags: vec![1, 2],
            queue: true,
        },
        Action::UnitCommand {
            ability: 1036,
            target: Target::Unit(99),
            tags: vec![7],
            queue: false,
        },
        Action::CameraMove {
            x: 1.0,
            y: 2.0,
            z: f32::INFINITY,
        },
        Action::CameraMove {
            x: 10.0,
            y: 20.0,
            z: 5.0,
        },
    ];

    for action in &cases {
        let raw_encoded = encode_request(std::slice::from_ref(action), Some(7));
        let validated = ValidatedAction::try_from(action);
        assert_eq!(raw_encoded.is_ok(), validated.is_ok());
        if let Ok(va) = validated {
            let roundtrip: Action = (&va).into();
            assert_eq!(&roundtrip, action);
            let val_encoded = encode_validated_request(&[va], Some(7)).expect("total encoding");
            assert_eq!(val_encoded, raw_encoded.expect("raw ok"));
        }
    }
    assert!(matches!(
        encode_validated_request(&[], Some(1)),
        Err(ActionCodecError::EmptyBatch)
    ));
    let vt = ValidatedTarget::try_from(Target::Point { x: 3.0, y: 4.0 }).expect("finite");
    assert_eq!(Target::from(vt), Target::Point { x: 3.0, y: 4.0 });

    // Order / OrderTarget mutual exclusion, sentinel-0 collapse, and NaN/Inf rejection.
    use mothman::world::{Order, OrderTarget};
    let o_none = Order::none(23);
    assert!(o_none.target.is_none());
    assert_eq!(o_none.target_tag(), None);
    assert_eq!(o_none.point_xy(), None);
    assert!(!o_none.targets_unit(0));
    assert_eq!(o_none.to_target(), Target::None);

    let o_zero = Order::unit(23, 0);
    assert_eq!(o_zero.target, OrderTarget::None);
    assert_eq!(o_zero.target_tag(), None);
    assert!(!o_zero.targets_unit(0));

    let o_unit = Order::unit(23, 42);
    assert_eq!(o_unit.target_tag(), Some(42));
    assert_eq!(o_unit.point_xy(), None);
    assert!(o_unit.targets_unit(42));
    assert!(!o_unit.targets_unit(0));
    assert_eq!(o_unit.to_target(), Target::Unit(42));
    assert_eq!(Order::from_target(23, Target::Unit(42)), o_unit);

    let o_pt = Order::point(16, 12.5, 34.25);
    assert_eq!(o_pt.target_tag(), None);
    assert_eq!(o_pt.point_xy(), Some((12.5, 34.25)));
    assert_eq!(o_pt.to_target(), Target::Point { x: 12.5, y: 34.25 });
    assert_eq!(
        Order::from_target(16, Target::Point { x: 12.5, y: 34.25 }),
        o_pt
    );

    // Non-finite point collapses safely to OrderTarget::None (never NaN/Inf in Order).
    let o_nan = Order::point(16, f32::NAN, 1.0);
    assert_eq!(o_nan.target, OrderTarget::None);
    let o_inf = Order::point(16, 1.0, f32::INFINITY);
    assert_eq!(o_inf.target, OrderTarget::None);
    assert_eq!(
        Order::from_target(16, Target::Unit(0)).target,
        OrderTarget::None
    );
    assert_eq!(
        Order::from_target(16, Target::None).to_target(),
        Target::None
    );
}

#[test]
fn arbitration_exhaustive_truth_tables_and_owner_equivalence() {
    let intents = [
        Intent::Routine,
        Intent::Reinforce,
        Intent::Production,
        Intent::Escape,
        Intent::ReadyShot,
        Intent::Queue,
    ];
    for intent in intents {
        for funded in [false, true] {
            for claimed in [false, true] {
                for recovering in [false, true] {
                    let expected = decide(intent, funded, claimed, recovering);
                    if !funded {
                        assert_eq!(expected, Decision::NoBudget);
                        assert!(!expected.emits());
                    }
                    if recovering && intent.protects_recovery() {
                        assert!(!expected.emits());
                    }
                    let mut frame = Frame::default();
                    if claimed {
                        assert_eq!(
                            frame.admit_with_owner(99, 777, Intent::Escape, true, false),
                            OwnedDecision::Issue
                        );
                        assert_eq!(frame.owner_of(99), Some(777));
                    }
                    let owned = frame.admit_with_owner(99, 888, intent, funded, recovering);
                    assert_eq!(owned.into_decision(), expected);
                    assert_eq!(owned.emits(), expected.emits());
                    if claimed {
                        // Primary owner never changes once claimed.
                        assert_eq!(frame.owner_of(99), Some(777));
                        if funded && intent != Intent::Queue {
                            assert_eq!(owned, OwnedDecision::Claimed { owner: 777 });
                        }
                    } else if intent == Intent::Queue {
                        assert_eq!(frame.owner_of(99), None);
                    }
                }
            }
        }
    }

    for p in [false, true] {
        for c in [false, true] {
            for b in [false, true] {
                assert_eq!(can_append(p, c, b), p && c && !b);
            }
        }
    }
    for i in [false, true] {
        for o in [false, true] {
            for e in [false, true] {
                for c in [false, true] {
                    assert_eq!(can_recall(i, o, e, c), (i || o) && c && !e);
                }
            }
        }
    }
}

#[test]
fn scheduler_stateful_model_checker_single_owner_and_budget_soundness() {
    let mut rng = Rng::new(0x5EED_0001_CAFE_BABE);
    let intents = [
        Intent::Routine,
        Intent::Reinforce,
        Intent::Production,
        Intent::Escape,
        Intent::ReadyShot,
        Intent::Queue,
    ];

    for _trial in 0..300 {
        let minute_events = 2 + rng.next_u32(18);
        let minute_effective = 2 + rng.next_u32(minute_events.min(12));
        let burst_events = 1 + rng.next_u32(minute_events.min(8));
        let caps = Caps {
            apm: f64::from(minute_events),
            epm: f64::from(minute_effective),
            burst_apm: f64::from(burst_events) * 12.0,
        };
        let mut scheduler = Scheduler::new(caps).expect("valid caps");
        let mut minute_log: Vec<(u32, u32, u32)> = Vec::new();
        let mut burst_log: Vec<(u32, u32)> = Vec::new();
        let mut tick = 4u32;

        for _step in 0..10 {
            tick += 1 + rng.next_u32(40);
            let controlled: HashSet<u64> = (1..=8).filter(|_| rng.next_bool()).collect();
            let recovering: HashSet<u64> = (1..=8).filter(|_| rng.next_bool()).collect();

            let n_cands = 1 + rng.next_usize(12);
            let mut candidates = Vec::with_capacity(n_cands);
            for _ in 0..n_cands {
                let tag_count = 1 + rng.next_usize(4);
                let mut tags = Vec::with_capacity(tag_count);
                for _ in 0..tag_count {
                    tags.push(1 + u64::from(rng.next_u32(10)));
                }
                let intent = intents[rng.next_usize(intents.len())];
                let source = 1 + rng.next_u32(4);
                candidates.push(Candidate {
                    source,
                    intent,
                    ability: 16 + rng.next_u32(10),
                    target: Target::Point { x: 10.0, y: 12.0 },
                    tags,
                    value: u64::from(1 + rng.next_u32(100)),
                    events: NonZeroU32::new(1 + rng.next_u32(3)).expect("nonzero"),
                });
            }

            let (batch, traces) = scheduler
                .schedule_traced(tick, &candidates, &controlled, &recovering, None)
                .expect("monotone tick");
            assert_eq!(traces.len(), candidates.len());

            // Invariant 1: Single Primary Owner Per Tick + Recovery Protection + Queue Exclusivity.
            let mut primary_owners: HashMap<u64, u32> = HashMap::new();
            let mut queue_owners: HashMap<u64, u32> = HashMap::new();
            let mut metered_events = 0u32;
            let mut metered_effective = 0u32;

            for (action, origin) in batch.actions().iter().zip(batch.origins()) {
                let origin = origin.expect("no camera was passed");
                let cand = &candidates[origin.candidate];
                assert_eq!(origin.source, cand.source);
                if cand.intent.metered() {
                    metered_events += cand.events.get();
                    metered_effective += 1;
                }
                if let Action::UnitCommand { tags, queue, .. } = action {
                    assert!(!tags.is_empty());
                    for &tag in tags {
                        assert!(controlled.contains(&tag));
                        if *queue {
                            assert_eq!(cand.intent, Intent::Queue);
                            if let Some(&p_owner) = primary_owners.get(&tag) {
                                assert_eq!(p_owner, cand.source, "queue crossed primary owner");
                            }
                            if let Some(&q_owner) = queue_owners.get(&tag) {
                                assert_eq!(q_owner, cand.source, "queue crossed queue owner");
                            }
                            queue_owners.insert(tag, cand.source);
                        } else {
                            assert_ne!(cand.intent, Intent::Queue);
                            assert!(
                                primary_owners.insert(tag, cand.source).is_none(),
                                "tag {tag} received two primary commands on tick {tick}"
                            );
                            if recovering.contains(&tag) {
                                assert!(
                                    !cand.intent.protects_recovery(),
                                    "recovering tag {tag} interrupted by {:?}",
                                    cand.intent
                                );
                            }
                        }
                    }
                }
            }

            // Invariant 2: Exact sliding-window APM / EPM / burst budget soundness.
            assert_eq!(batch.spent.events, metered_events);
            assert_eq!(batch.spent.effective_events, metered_effective);
            minute_log.retain(|&(t, _, _)| tick - t < 1344);
            burst_log.retain(|&(t, _)| tick - t < 112);
            if metered_events > 0 || metered_effective > 0 {
                minute_log.push((tick, metered_events, metered_effective));
                burst_log.push((tick, metered_events));
            }
            let min_ev_sum: u32 = minute_log.iter().map(|x| x.1).sum();
            let min_eff_sum: u32 = minute_log.iter().map(|x| x.2).sum();
            let burst_ev_sum: u32 = burst_log.iter().map(|x| x.1).sum();
            assert!(min_ev_sum <= minute_events);
            assert!(min_eff_sum <= minute_effective);
            assert!(burst_ev_sum <= burst_events);
        }
    }
}

#[test]
fn economy_ledger_and_escrow_stateful_model_checker() {
    let mut rng = Rng::new(0xEC01_ED6E_2026);

    for _trial in 0..800 {
        let initial = Resources {
            minerals: rng.next_u32(1200),
            gas: rng.next_u32(600),
            supply_halves: rng.next_u32(40),
        };
        let mut all_slots = Vec::new();
        for p in 1..=5u64 {
            for idx in 0..2u8 {
                all_slots.push(ProductionSlot {
                    producer: ProducerTag(p),
                    index: idx,
                });
            }
        }
        let mut open_slots: HashSet<ProductionSlot> = all_slots.iter().copied().collect();
        let mut occupied: HashSet<ProducerTag> = HashSet::new();
        let mut exclusive: HashSet<ProducerTag> = HashSet::new();
        let mut taken_upgrades: HashSet<UpgradeId> = HashSet::new();

        let mut ledger = ResourceLedger::new(initial, all_slots.clone(), [], []);
        let mut escrow_oracle = Escrow::default();
        let mut spent = Resources::default();

        for _op in 0..14 {
            let kind = rng.next_u32(5);
            if kind == 0 {
                let hold = Resources {
                    minerals: rng.next_u32(200),
                    gas: rng.next_u32(100),
                    supply_halves: rng.next_u32(6),
                };
                ledger.protect(hold);
                escrow_oracle = escrow_oracle.then(hold, 0, 0);
                let (bank_m, req_m) = ledger.mineral_audit();
                assert_eq!(bank_m + spent.minerals, initial.minerals);
                assert_eq!(req_m, escrow_oracle.required().minerals);
                continue;
            }

            let price = Resources {
                minerals: rng.next_u32(250),
                gas: rng.next_u32(125),
                supply_halves: rng.next_u32(6),
            };
            let claim = if rng.next_bool() {
                Claim::Slot
            } else {
                Claim::Producer
            };
            let upgrade = if rng.next_u32(4) == 0 {
                Some(UpgradeId(1 + rng.next_u32(3)))
            } else {
                None
            };
            let count = if upgrade.is_some() {
                1
            } else {
                1 + rng.next_u32(4)
            };

            let before_avail = ledger.available();
            let before_bank = ledger.mineral_audit().0;

            if kind == 1 {
                // Pair reservation path.
                let pairs = [
                    [all_slots[0], all_slots[2]],
                    [all_slots[4], all_slots[6]],
                    [all_slots[2], all_slots[8]],
                ];
                if let Some(res) = ledger.reserve_pairs(PairPurchase {
                    candidates: &pairs,
                    price,
                    count: 1 + rng.next_u32(2),
                }) {
                    let chosen: Vec<_> = res.pairs().to_vec();
                    for pair in &chosen {
                        assert_ne!(pair[0].producer, pair[1].producer);
                        for s in pair {
                            assert!(open_slots.contains(s));
                            assert!(!occupied.contains(&s.producer));
                            assert!(!exclusive.contains(&s.producer));
                        }
                    }
                    if rng.next_bool() {
                        res.commit_all();
                        let k = chosen.len() as u32;
                        spent.minerals += price.minerals * k;
                        spent.gas += price.gas * k;
                        spent.supply_halves += price.supply_halves * k;
                        for pair in chosen {
                            for s in pair {
                                assert!(open_slots.remove(&s));
                                exclusive.insert(s.producer);
                            }
                        }
                    } else {
                        drop(res);
                        assert_eq!(ledger.available(), before_avail);
                        assert_eq!(ledger.mineral_audit().0, before_bank);
                    }
                }
                continue;
            }

            let purchase = Purchase {
                candidates: &all_slots,
                price,
                count,
                claim,
                upgrade,
            };
            let Some(res) = ledger.reserve(purchase) else {
                continue;
            };
            let reserved: Vec<ProductionSlot> = res.slots().to_vec();
            assert!(!reserved.is_empty());
            assert!(reserved.len() <= count as usize);
            if let Some(u) = upgrade {
                assert!(!taken_upgrades.contains(&u));
                assert_eq!(reserved.len(), 1);
            }
            for s in &reserved {
                assert!(open_slots.contains(s));
                assert!(!exclusive.contains(&s.producer));
                if claim == Claim::Producer {
                    assert!(!occupied.contains(&s.producer));
                }
            }

            match rng.next_u32(4) {
                0 => {
                    // Drop reservation: strict identity.
                    drop(res);
                    assert_eq!(ledger.available(), before_avail);
                    assert_eq!(ledger.mineral_audit().0, before_bank);
                }
                1 => {
                    // Invalid receipt (unreserved bogus slot): must fail and leave state unchanged.
                    let bogus = ProductionSlot {
                        producer: ProducerTag(999),
                        index: 0,
                    };
                    assert_eq!(
                        res.commit(&[bogus]),
                        Err(InvalidReceipt::UnreservedSlot(bogus))
                    );
                    assert_eq!(ledger.available(), before_avail);
                    assert_eq!(ledger.mineral_audit().0, before_bank);
                }
                2 => {
                    // Infallible commit_all().
                    res.commit_all();
                    let k = reserved.len() as u32;
                    spent.minerals += price.minerals * k;
                    spent.gas += price.gas * k;
                    spent.supply_halves += price.supply_halves * k;
                    for s in reserved {
                        assert!(open_slots.remove(&s));
                        match claim {
                            Claim::Slot => {
                                occupied.insert(s.producer);
                            }
                            Claim::Producer => {
                                exclusive.insert(s.producer);
                            }
                        }
                    }
                    if let Some(u) = upgrade {
                        assert!(taken_upgrades.insert(u));
                    }
                }
                _ => {
                    // Partial prefix commit.
                    let take = 1 + rng.next_usize(reserved.len());
                    let subset = &reserved[..take];
                    res.commit(subset).expect("valid prefix receipt");
                    let k = subset.len() as u32;
                    spent.minerals += price.minerals * k;
                    spent.gas += price.gas * k;
                    spent.supply_halves += price.supply_halves * k;
                    for &s in subset {
                        assert!(open_slots.remove(&s));
                        match claim {
                            Claim::Slot => {
                                occupied.insert(s.producer);
                            }
                            Claim::Producer => {
                                exclusive.insert(s.producer);
                            }
                        }
                    }
                    if let Some(u) = upgrade {
                        assert!(taken_upgrades.insert(u));
                    }
                }
            }

            // Conservation check after every operation.
            let (bank_m, req_m) = ledger.mineral_audit();
            assert_eq!(bank_m + spent.minerals, initial.minerals);
            assert!(spent.minerals <= initial.minerals);
            assert!(spent.gas <= initial.gas);
            assert!(spent.supply_halves <= initial.supply_halves);
            if initial.minerals >= req_m {
                // Any spend came strictly from surplus above the floor at spend time.
                assert_eq!(ledger.available().minerals, bank_m.saturating_sub(req_m));
            }
        }
    }

    // Exhaustive check of #430/#445 half-supply conservation in `Resources::opening_bank`.
    for food_cap in [14u32, 198, 200, 208] {
        for food_used in [0u32, 14, 196, 199, 200] {
            for odd_lings in 0..=5u32 {
                for loaded_drop in [false, true] {
                    let mut world = World {
                        food_cap,
                        food_used,
                        minerals: 500,
                        vespene: 250,
                        ..World::default()
                    };
                    for i in 0..odd_lings {
                        world.allies.insert(
                            u64::from(i + 1),
                            Unit {
                                tag: u64::from(i + 1),
                                kind: 105, // Zergling (0.5 supply)
                                health: 35.0,
                                ..Unit::default()
                            },
                        );
                    }
                    if loaded_drop {
                        world.allies.insert(
                            999,
                            Unit {
                                tag: 999,
                                kind: 893, // OverlordTransport
                                health: 200.0,
                                cargo_space_taken: 4,
                                ..Unit::default()
                            },
                        );
                    }
                    let bank = Resources::opening_bank(&world, None);
                    let raw_halves = food_cap.min(200).saturating_sub(food_used) * 2;
                    if odd_lings % 2 == 1 {
                        assert!(
                            bank.supply_halves <= raw_halves.saturating_sub(1),
                            "odd zerglings over-reported free supply"
                        );
                    }
                    if loaded_drop && food_used >= 196 {
                        assert!(
                            bank.supply_halves <= raw_halves.saturating_sub(1),
                            "loaded zerg drop near 200 over-reported free supply"
                        );
                    }
                }
            }
        }
    }
}

#[test]
fn pro_policy_batch_and_throttle_formal_invariants() {
    let mut rng = Rng::new(0xB1B5_4242_1766);
    let map = flat_open_map();
    let point_spells = [2338u32, 1036, 74, 1628, 1442, 2544, 1526, 2063, 2122];
    let intents = [
        Intent::Escape,
        Intent::ReadyShot,
        Intent::Routine,
        Intent::Reinforce,
    ];

    for _trial in 0..400 {
        let mut world = World::default();
        let n_units = 2 + rng.next_usize(18);
        let mut decisions = Vec::with_capacity(n_units);
        let mut expected_point_spells: HashMap<u64, (u32, f32, f32, Intent)> = HashMap::new();

        for i in 1..=(n_units as u64) {
            let ux = 2.0 + (rng.next_u32(120) as f32) * 0.1;
            let uy = 2.0 + (rng.next_u32(120) as f32) * 0.1;
            world.allies.insert(
                i,
                Unit {
                    tag: i,
                    kind: 48,
                    x: ux,
                    y: uy,
                    health: 45.0,
                    ..Unit::default()
                },
            );
            let intent = intents[rng.next_usize(intents.len())];
            let mode = rng.next_u32(5);
            let (ability, target, move_dir) = match mode {
                0 => {
                    let ab = point_spells[rng.next_usize(point_spells.len())];
                    let px = 3.0 + (rng.next_u32(100) as f32) * 0.1;
                    let py = 3.0 + (rng.next_u32(100) as f32) * 0.1;
                    expected_point_spells.insert(i, (ab, px, py, intent));
                    (ab, Target::Point { x: px, y: py }, None)
                }
                1 => {
                    let px = 3.0 + (rng.next_u32(100) as f32) * 0.1;
                    let py = 3.0 + (rng.next_u32(100) as f32) * 0.1;
                    (16, Target::Point { x: px, y: py }, Some((1.0, 0.0)))
                }
                2 => {
                    let px = 3.0 + (rng.next_u32(100) as f32) * 0.1;
                    let py = 3.0 + (rng.next_u32(100) as f32) * 0.1;
                    (23, Target::Point { x: px, y: py }, None)
                }
                3 => (1766, Target::None, None), // MERGE_ARCHON
                _ => (23, Target::Unit(100 + u64::from(rng.next_u32(3))), None),
            };
            decisions.push(UnitDecision {
                tag: i,
                kind: 48,
                ability,
                target,
                intent,
                move_dir,
            });
        }

        let proposals = batch_proposals(&world, &map, decisions);

        // Invariant: Disjoint tag partitioning, Archon >= 2, and B1 exact point-spell preservation.
        let mut seen_tags = HashSet::new();
        let mut found_spells = HashMap::new();
        for p in &proposals {
            assert!(!p.tags.is_empty());
            if p.order.ability == 1766 {
                assert!(p.tags.len() >= 2, "Archon merge emitted with <2 units");
            }
            for &tag in &p.tags {
                assert!(
                    seen_tags.insert(tag),
                    "duplicate tag {tag} across proposals"
                );
            }
            if p.tags.len() == 1
                && let Some((x, y)) = p.order.point_xy()
                && !matches!(p.order.ability, 16 | 23)
            {
                found_spells.insert(p.tags[0], (p.order.ability, x, y, p.intent));
            }
        }
        assert_eq!(
            found_spells.len(),
            expected_point_spells.len(),
            "B1 point spell count mismatch"
        );
        for (tag, (ab, x, y, intent)) in &expected_point_spells {
            let &(got_ab, gx, gy, got_intent) = found_spells
                .get(tag)
                .expect("B1 spell preserved as singleton");
            assert_eq!(got_ab, *ab);
            assert_eq!(gx.to_bits(), x.to_bits(), "B1 spell X coordinate mutated");
            assert_eq!(gy.to_bits(), y.to_bits(), "B1 spell Y coordinate mutated");
            assert_eq!(got_intent, *intent);
        }

        // Invariant B5: throttle_front_proposals preserves ALL spells & Escape and bounds non-high.
        let max_routine = rng.next_usize(5);
        let is_high = |p: &Proposal| -> bool {
            let is_spell = !matches!(p.order.ability, 23 | 3674 | 16 | 3794 | 18 | 3793 | 4);
            is_spell || p.intent == Intent::Escape
        };
        let high_before: Vec<Proposal> = proposals.iter().filter(|p| is_high(p)).cloned().collect();
        let has_large_non_ready = proposals
            .iter()
            .any(|p| !is_high(p) && p.intent != Intent::ReadyShot && p.tags.len() >= 3);
        let throttled = throttle_front_proposals(proposals, max_routine);
        let high_after: Vec<Proposal> = throttled.iter().filter(|p| is_high(p)).cloned().collect();
        let non_high_after: Vec<&Proposal> = throttled.iter().filter(|p| !is_high(p)).collect();

        assert_eq!(
            high_after, high_before,
            "B5 dropped or reordered high-priority proposal"
        );
        assert!(
            non_high_after.len() <= max_routine,
            "B5 exceeded max_routine cap"
        );
        if max_routine >= 2 && has_large_non_ready {
            assert!(
                non_high_after.iter().any(|p| p.intent != Intent::ReadyShot),
                "B5 starved large non-ReadyShot squad"
            );
        }
    }
}
