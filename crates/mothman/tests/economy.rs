use mothman::economy::{
    Claim, Escrow, InvalidPairReceipt, InvalidReceipt, PairPurchase, ProducerTag, ProductionSlot,
    Purchase, ResourceLedger, Resources, UpgradeId,
};

fn resources(minerals: u32, gas: u32, supply_halves: u32) -> Resources {
    Resources {
        minerals,
        gas,
        supply_halves,
    }
}

fn slot(tag: u64, index: u8) -> ProductionSlot {
    ProductionSlot {
        producer: ProducerTag(tag),
        index,
    }
}

fn purchase(price: Resources, count: u32, candidates: &[ProductionSlot]) -> Purchase<'_> {
    Purchase {
        price,
        count,
        candidates,
        claim: Claim::Slot,
        upgrade: None,
    }
}

#[test]
fn escrow_respects_each_deadline_and_never_spends_estimated_income() {
    // Exhaustively compare the computed hold to paying the bills in order.
    // This is the optional_purchase condition in tools/verification/Escrow.lean.
    for first in 0..5 {
        for second in 0..5 {
            for early in 0..5 {
                for late in early..5 {
                    let plan = Escrow::default()
                        .then(resources(first, 0, 0), early, 0)
                        .then(resources(second, 0, 0), late, 0);
                    for cash in 0..9 {
                        for cost in 0..6 {
                            let ok = cost == 0
                                || (cash >= cost
                                    && cash - cost + early >= first
                                    && cash - cost + late >= first + second);
                            assert_eq!(
                                plan.permits(resources(cash, 0, 0), resources(cost, 0, 0)),
                                ok
                            );
                        }
                    }
                }
            }
        }
    }
    let plan = Escrow::now(resources(100, 0, 2)).then(resources(150, 125, 6), 200, 25);
    assert_eq!(plan.surplus(resources(125, 120, 10)), resources(25, 20, 2));
    // A gas shortfall needn't freeze a mineral-only order.
    assert!(plan.permits(resources(150, 0, 10), resources(50, 0, 2)));
    assert!(!plan.permits(resources(150, 90, 10), resources(50, 1, 2)));
    // Accumulate full costs before subtraction even near the integer limit.
    let high = Escrow::minerals(u32::MAX).then(resources(100, 0, 0), u32::MAX, 0);
    assert_eq!(high.required().minerals, u32::MAX);
}

#[test]
fn escrow_applies_to_previews_pairs_and_partial_receipts() {
    let slots = [slot(1, 0), slot(2, 0), slot(3, 0), slot(4, 0)];
    let bank = resources(200, 125, 10);
    let mut ledger = ResourceLedger::new(bank, slots, [], []);
    ledger.protect(resources(100, 0, 2));
    ledger.protect(resources(0, 75, 4));
    let unit = purchase(resources(50, 25, 2), 4, &slots);
    let pairs = [[slots[0], slots[1]], [slots[2], slots[3]]];
    let pair = PairPurchase {
        price: resources(75, 25, 2),
        count: 2,
        candidates: &pairs,
    };
    assert_eq!(ledger.preview(unit), slots[..2]);
    assert_eq!(ledger.preview_pairs(pair), pairs[..1]);
    assert!(!ledger.ready_except_minerals(purchase(resources(20, 51, 0), 1, &slots)));
    ledger.reserve(unit).unwrap().commit(&[]).unwrap();
    assert_eq!(ledger.mineral_audit(), (200, 100));
    assert_eq!(ledger.available(), resources(100, 50, 4));
    ledger.reserve(unit).unwrap().commit(&[slots[1]]).unwrap();
    assert_eq!(ledger.mineral_audit(), (150, 100));
    assert_eq!(ledger.available(), resources(50, 25, 2));
    assert!(ledger.reserve_pairs(pair).is_none());
    assert_eq!(ledger.preview(unit), slots[..1]);
    // Re-observing the bank after the goals disappear releases both holds.
    let fresh = ResourceLedger::new(resources(150, 100, 8), slots, [], []);
    assert_eq!(fresh.mineral_audit(), (150, 0));
    assert_eq!(fresh.preview(unit), slots[..3]);
}

#[test]
fn archon_pairs_skip_stale_busy_and_duplicate_parents() {
    let [a, b, c, d, e, f] = [
        slot(1, 0),
        slot(2, 0),
        slot(3, 0),
        slot(4, 0),
        slot(5, 0),
        slot(6, 0),
    ];
    let alternate_a = slot(1, 1);
    let stale = slot(20, 0);
    let candidates = [
        [a, stale],
        [a, f],
        [a, a],
        [a, alternate_a],
        [a, b],
        [a, b],
        [b, a],
        [alternate_a, e],
        [c, d],
    ];
    let mut ledger = ResourceLedger::new(
        Resources::default(),
        [a, b, c, d, e, f, alternate_a, alternate_a],
        [f.producer],
        [],
    );
    let archons = PairPurchase {
        price: Resources::default(),
        count: 8,
        candidates: &candidates,
    };
    assert_eq!(ledger.preview_pairs(archons), [[a, b], [c, d]]);
    assert_eq!(ledger.available(), Resources::default());

    // A command already settled through the single-slot path blocks that parent.
    let single_candidate = [b];
    let other = purchase(Resources::default(), 1, &single_candidate);
    ledger.reserve(other).unwrap().commit(&[b]).unwrap();
    assert_eq!(ledger.preview_pairs(archons), [[alternate_a, e], [c, d]]);
}

#[test]
fn pair_settlement_charges_once_and_releases_both_rejected_parents() {
    let [a, b, c, d] = [slot(1, 0), slot(2, 0), slot(3, 0), slot(4, 0)];
    let a_secondary = slot(1, 1);
    let b_secondary = slot(2, 1);
    let candidates = [[a, b], [c, d]];
    // Use a nonzero synthetic price to verify spend per command, not per parent.
    let price = resources(50, 25, 2);
    let requests = PairPurchase {
        price,
        count: 2,
        candidates: &candidates,
    };
    let bank = resources(100, 50, 4);
    let mut ledger = ResourceLedger::new(bank, [a, b, c, d, a_secondary, b_secondary], [], []);
    let single_candidates = [a, b, c, d, a_secondary, b_secondary];
    let singles = purchase(Resources::default(), 6, &single_candidates);

    drop(ledger.reserve_pairs(requests).unwrap());
    ledger.reserve_pairs(requests).unwrap().commit(&[]).unwrap();
    assert_eq!(ledger.available(), bank);
    assert_eq!(ledger.preview(singles), single_candidates);

    let reservation = ledger.reserve_pairs(requests).unwrap();
    assert_eq!(reservation.pairs(), &candidates);
    reservation.commit(&[[a, b]]).unwrap();
    assert_eq!(ledger.available(), price);
    assert_eq!(ledger.preview(singles), [c, d]);
    assert_eq!(ledger.preview_pairs(requests), [[c, d]]);
    ledger
        .reserve_pairs(requests)
        .unwrap()
        .commit(&[[c, d]])
        .unwrap();
    assert_eq!(ledger.available(), Resources::default());
    assert!(ledger.preview_pairs(requests).is_empty());
    assert!(ledger.preview(singles).is_empty());
}

#[test]
fn pair_budget_and_malformed_receipts_preserve_the_bank_and_slots() {
    let [a, b, c, d] = [slot(1, 0), slot(2, 0), slot(3, 0), slot(4, 0)];
    let candidates = [[a, b], [c, d]];
    let requests = PairPurchase {
        price: resources(50, 25, 2),
        count: 2,
        candidates: &candidates,
    };
    for bank in [
        resources(99, 50, 4),
        resources(100, 49, 4),
        resources(100, 50, 3),
    ] {
        let mut ledger = ResourceLedger::new(bank, [a, b, c, d], [], []);
        assert_eq!(ledger.preview_pairs(requests), [[a, b]]);
        assert_eq!(
            ledger
                .reserve_pairs(requests)
                .unwrap()
                .commit(&[[a, b], [c, d]]),
            Err(InvalidPairReceipt::UnreservedPair([c, d]))
        );
        assert_eq!(
            ledger
                .reserve_pairs(requests)
                .unwrap()
                .commit(&[[a, b], [a, b]]),
            Err(InvalidPairReceipt::RepeatedPair([a, b]))
        );
        assert_eq!(
            ledger.reserve_pairs(requests).unwrap().commit(&[[a, c]]),
            Err(InvalidPairReceipt::UnreservedPair([a, c]))
        );
        assert_eq!(ledger.available(), bank);
        assert_eq!(ledger.preview_pairs(requests), [[a, b]]);
    }
}

#[test]
fn batch_limit_is_the_minimum_of_price_supply_and_unique_open_slots() {
    let slots = [slot(1, 0), slot(2, 0), slot(3, 0), slot(4, 0)];
    let requested = [slot(9, 0), slots[3], slots[3], slots[0], slots[1], slots[2]];
    let unit = purchase(resources(50, 25, 3), 4, &requested);
    for (bank, count) in [
        (resources(49, 100, 20), 0),
        (resources(100, 100, 20), 2),
        (resources(200, 75, 20), 3),
        (resources(200, 100, 3), 1),
        (resources(200, 100, 20), 4),
    ] {
        let mut ledger = ResourceLedger::new(bank, slots, [], []);
        let expected = [slots[3], slots[0], slots[1], slots[2]];
        assert_eq!(ledger.preview(unit), expected[..count]);
        assert_eq!(ledger.preview(unit), expected[..count]);
        assert_eq!(ledger.available(), bank);

        if count == 0 {
            assert!(ledger.reserve(unit).is_none());
        } else {
            let order = ledger.reserve(unit).unwrap();
            assert_eq!(order.slots(), &expected[..count]);
            order.commit(&expected[..count]).unwrap();
        }
        let count = count as u32;
        assert_eq!(
            ledger.available(),
            resources(
                bank.minerals - 50 * count,
                bank.gas - 25 * count,
                bank.supply_halves - 3 * count,
            )
        );
    }
}

#[test]
fn rejected_and_partial_batches_release_unemitted_slots_and_funds() {
    let slots = [slot(1, 0), slot(1, 1), slot(2, 0)];
    let train = purchase(resources(50, 0, 2), 3, &slots);
    let bank = resources(150, 100, 6);
    let mut ledger = ResourceLedger::new(bank, slots, [], []);

    drop(ledger.reserve(train).unwrap());
    ledger.reserve(train).unwrap().commit(&[]).unwrap();
    assert_eq!(ledger.available(), bank);
    assert_eq!(ledger.preview(train), slots);

    // The same producer has two independent slots. Only emitted commands spend.
    ledger
        .reserve(train)
        .unwrap()
        .commit(&[slots[0], slots[2]])
        .unwrap();
    assert_eq!(ledger.available(), resources(50, 100, 2));
    assert_eq!(ledger.preview(train), [slots[1]]);
    ledger.reserve(train).unwrap().commit(&[slots[1]]).unwrap();
    assert_eq!(ledger.available(), resources(0, 100, 0));
    assert!(ledger.preview(train).is_empty());
}

#[test]
fn malformed_receipts_leave_all_resources_and_slots_available() {
    let slots = [slot(1, 0), slot(2, 0)];
    let train = purchase(resources(50, 0, 2), 2, &slots);
    let bank = resources(100, 0, 4);
    let mut ledger = ResourceLedger::new(bank, slots, [], []);

    assert_eq!(
        ledger.reserve(train).unwrap().commit(&[slots[0], slots[0]]),
        Err(InvalidReceipt::RepeatedSlot(slots[0]))
    );
    let unrelated = slot(3, 0);
    assert_eq!(
        ledger
            .reserve(train)
            .unwrap()
            .commit(&[slots[0], unrelated]),
        Err(InvalidReceipt::UnreservedSlot(unrelated))
    );
    assert_eq!(ledger.available(), bank);
    assert_eq!(ledger.preview(train), slots);
}

#[test]
fn producer_claims_respect_observed_and_committed_occupancy() {
    let slots = [slot(1, 1), slot(2, 0), slot(2, 1), slot(3, 0)];
    let mut ledger = ResourceLedger::new(
        resources(500, 0, 10),
        [slots[0], slots[1], slots[1], slots[2], slots[3]],
        [ProducerTag(1)],
        [],
    );
    let train = purchase(resources(50, 0, 2), 4, &slots);
    let morph = Purchase {
        price: resources(25, 0, 0),
        claim: Claim::Producer,
        ..train
    };

    assert_eq!(ledger.preview(morph), [slots[1], slots[3]]);
    assert_eq!(ledger.preview(train), slots);
    ledger.reserve(morph).unwrap().commit(&[slots[1]]).unwrap();
    assert_eq!(ledger.preview(train), [slots[0], slots[3]]);
    ledger.reserve(train).unwrap().commit(&[slots[3]]).unwrap();
    assert!(ledger.preview(morph).is_empty());
}

#[test]
fn upgrade_claims_are_unique_across_producers_and_rejections_release_the_claim() {
    let slots = [slot(1, 0), slot(2, 0), slot(3, 0)];
    let upgrade = UpgradeId(15);
    let already_started = UpgradeId(16);
    let research = Purchase {
        upgrade: Some(upgrade),
        ..purchase(resources(100, 100, 0), 1, &slots)
    };
    let mut ledger = ResourceLedger::new(resources(300, 300, 0), slots, [], [already_started]);
    assert!(
        ledger
            .preview(Purchase {
                upgrade: Some(already_started),
                ..research
            })
            .is_empty()
    );
    assert!(
        ledger
            .reserve(Purchase {
                count: 2,
                ..research
            })
            .is_none()
    );
    drop(ledger.reserve(research).unwrap());
    ledger
        .reserve(research)
        .unwrap()
        .commit(&[slots[0]])
        .unwrap();

    assert_eq!(ledger.available(), resources(200, 200, 0));
    assert!(ledger.preview(research).is_empty());
    assert!(
        !ledger.ready_except_minerals(research),
        "an open Tech Lab cannot fund an already issued upgrade"
    );
    assert_eq!(
        ledger.preview(Purchase {
            upgrade: Some(UpgradeId(17)),
            ..research
        }),
        [slots[1]]
    );
}

#[test]
fn waiting_for_minerals_requires_gas_supply_and_a_ready_slot() {
    let slots = [slot(1, 0)];
    let train = purchase(resources(150, 100, 4), 2, &slots);
    for gas in [99, 100] {
        for supply in [3, 4] {
            for ready in [false, true] {
                let open = slots.iter().copied().filter(|_| ready);
                let ledger = ResourceLedger::new(resources(0, gas, supply), open, [], []);
                assert_eq!(
                    ledger.ready_except_minerals(train),
                    gas == 100 && supply == 4 && ready
                );
                assert!(ledger.preview(train).is_empty());
            }
        }
    }
}

#[test]
fn queen_trace_spends_the_observed_patch_price_without_fabricating_a_commitment() {
    // shield-2104/queen/report.md and comparisons.txt record the mineral and gas
    // banks at frames 9600 and 9640, and the 175 mineral execution price. Slots
    // and sufficient supply are explicit test inputs, since the trace excerpt
    // does not identify the full set of eligible producers or free supply.
    let queens = [slot(101, 0), slot(102, 0)];
    let workers = [slot(201, 0)];
    let queen = purchase(resources(175, 0, 4), 1, &queens);
    let pit = purchase(resources(100, 100, 0), 1, &workers);
    let slots = queens.into_iter().chain(workers);

    let mut first = ResourceLedger::new(resources(153, 513, 20), slots.clone(), [], []);
    assert!(first.ready_except_minerals(queen));
    assert!(first.reserve(queen).is_none());
    assert_eq!(first.available(), resources(153, 513, 20));
    assert_eq!(first.preview(pit), workers);

    let mut later = ResourceLedger::new(resources(214, 537, 20), slots, [], []);
    let reserve = later.reserve(Purchase { count: 2, ..queen }).unwrap();
    assert_eq!(reserve.slots(), &queens[..1]);
    reserve.commit(&queens[..1]).unwrap();
    assert_eq!(later.available(), resources(39, 537, 16));
    assert!(later.reserve(pit).is_none());
}
