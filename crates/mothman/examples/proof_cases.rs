//! Generate claims from the executable Rust arbiter for independent AnTT checking.
use mothman::arbitration::{Decision, Intent, can_append, decide};

fn main() {
    ledger_cases();
    for (index, (bank, income, committed, price)) in [
        (49, 500, 400, 50),
        (50, 399, 400, 50),
        (50, 400, 400, 50),
        (450, 0, 400, 50),
        (449, 0, 400, 50),
        (0, 0, 0, 0),
        (u32::MAX, u32::MAX, u32::MAX, u32::MAX),
        (0, u32::MAX, 0, u32::MAX),
    ]
    .into_iter()
    .enumerate()
    {
        let result = mothman::local::horizon::can_spend_ahead(bank, income, committed, price);
        println!("\nahead{index} : canSpendAhead {bank} {income} {committed} {price} ≡ {result}");
        println!("unfolding canSpendAhead\nahead{index} = refl");
    }
    let mut index = 0;
    for (kind, term) in [
        (Intent::Routine, "routine"),
        (Intent::Production, "production"),
        (Intent::Escape, "escape"),
        (Intent::ReadyShot, "readyShot"),
        (Intent::Queue, "queue"),
    ] {
        println!("\ncharge{index} : metered {term} ≡ {}", kind.metered());
        println!("unfolding metered\ncharge{index} = refl");
        for funded in [false, true] {
            for claimed in [false, true] {
                for recovering in [false, true] {
                    let decision = decide(kind, funded, claimed, recovering);
                    let expected = match decision {
                        Decision::NoBudget => "noBudget",
                        Decision::Claimed => "claimed",
                        Decision::ContinueRecovery => "continueRecovery",
                        Decision::Append => "append",
                        Decision::Issue => "issue",
                    };
                    let call = format!("decide {term} {funded} {claimed} {recovering}");
                    println!("\ncase{index} : {call} ≡ {expected}");
                    println!("unfolding decide\ncase{index} = refl");
                    for accepted in [false, true] {
                        let changed = decision.replaces(accepted);
                        println!(
                            "\nack{index}{accepted} : replaces ({call}) {accepted} ≡ {changed}"
                        );
                        println!("unfolding decide replaces\nack{index}{accepted} = refl");
                    }
                    index += 1;
                }
            }
        }
    }
    assert_eq!(index, 40);
    for i in 0..8 {
        let (primary, chain, blocked) = (i & 4 != 0, i & 2 != 0, i & 1 != 0);
        let result = can_append(primary, chain, blocked);
        println!("\nwaypoint{i} : canAppend {primary} {chain} {blocked} ≡ {result}");
        println!("unfolding canAppend\nwaypoint{i} = refl");
    }
    for i in 0..16 {
        let (prior, selected, funded, ok) = (i & 8 != 0, i & 4 != 0, i & 2 != 0, i & 1 != 0);
        let result = mothman::engagement::released(prior, selected, funded, ok);
        println!("\nexit{i} : released {prior} {selected} {funded} {ok} ≡ {result}");
        println!("unfolding released\nexit{i} = refl");
    }
    for i in 0..16 {
        let (lost, killed, defended, finish) = (i & 8 != 0, i & 4 != 0, i & 2 != 0, i & 1 != 0);
        let result = mothman::engagement::end_raid(lost, killed, defended, finish);
        println!("\nraidCase{i} : endRaid {lost} {killed} {defended} {finish} ≡ {result}");
        println!("unfolding endRaid\nraidCase{i} = refl");
    }
    for i in 0..16 {
        let (delayed, center_allowed, same_center, overlaps) =
            (i & 8 != 0, i & 4 != 0, i & 2 != 0, i & 1 != 0);
        let result =
            mothman::world::reject_placement(delayed, center_allowed, same_center, overlaps);
        println!(
            "\nplacementCase{i} : rejectPlacement {delayed} {center_allowed} {same_center} {overlaps} ≡ {result}"
        );
        println!("unfolding rejectPlacement\nplacementCase{i} = refl");
    }
    for i in 0..16 {
        let (idle, owned, engaged, capable) = (i & 8 != 0, i & 4 != 0, i & 2 != 0, i & 1 != 0);
        let result = mothman::arbitration::can_recall(idle, owned, engaged, capable);
        println!("\nrecallCase{i} : canRecall {idle} {owned} {engaged} {capable} ≡ {result}");
        println!("unfolding canRecall\nrecallCase{i} = refl");
    }
    use mothman::economy::{SupplyEvent as Event, SupplyPhase as Phase};
    let label = |phase| match phase {
        Phase::Planned => "planned",
        Phase::Accepted => "acceptedSupply",
        Phase::Started => "startedSupply",
        Phase::Finished => "finishedSupply",
    };
    let mut n = 0;
    for phase in [
        Phase::Planned,
        Phase::Accepted,
        Phase::Started,
        Phase::Finished,
    ] {
        for (event, term) in [
            (Event::AcceptedOrder, "acceptedOrder"),
            (Event::ObservedStart, "observedStart"),
            (Event::CapacityGrew, "capacityGrew"),
        ] {
            let (start, result) = (label(phase), label(phase.advance(event)));
            println!("\nsupply{n} : advanceSupply {start} {term} ≡ {result}");
            println!("unfolding advanceSupply\nsupply{n} = refl");
            n += 1;
        }
    }
    for i in 0..16 {
        let (reloading, exposed, busy, hazard) = (i & 8 != 0, i & 4 != 0, i & 2 != 0, i & 1 != 0);
        let result = mothman::engagement::reload_step(reloading, exposed, busy, hazard);
        println!("\nstep{i} : reloadStep {reloading} {exposed} {busy} {hazard} ≡ {result}");
        println!("unfolding reloadStep\nstep{i} = refl");
    }
    for (i, (current, alt)) in [(0, 0), (0, 1), (1, 0), (u32::MAX, u32::MAX - 1)]
        .into_iter()
        .enumerate()
    {
        for j in 0..4 {
            let (armed, reachable) = (j & 2 != 0, j & 1 != 0);
            let result = mothman::defense::safer_shot(current, alt, armed, reachable);
            let n = i * 4 + j;
            println!("\nshot{n} : saferShot {current} {alt} {armed} {reachable} ≡ {result}");
            println!("unfolding saferShot\nshot{n} = refl");
        }
    }
    army_cases();
}

fn army_cases() {
    use mothman::economy::{ArmyEvent, ArmyPhase, ArmyTransitionError, advance_army};

    let phase_name = |phase| match phase {
        ArmyPhase::Planned => "plannedArmy",
        ArmyPhase::Accepted => "acceptedArmy",
        ArmyPhase::Observed => "observedArmy",
        ArmyPhase::Complete => "completeArmy",
    };
    let mut index = 0;
    for phase in [
        ArmyPhase::Planned,
        ArmyPhase::Accepted,
        ArmyPhase::Observed,
        ArmyPhase::Complete,
    ] {
        for expected in 0..=3 {
            let observations = [false, true].into_iter().flat_map(|pending| {
                [0, 1, 2, 3, u32::MAX]
                    .into_iter()
                    .map(move |completed| ArmyEvent::Observation { pending, completed })
            });
            for event in std::iter::once(ArmyEvent::Receipt).chain(observations) {
                let event_term = match event {
                    ArmyEvent::Receipt => "armyReceipt".to_owned(),
                    ArmyEvent::Observation { pending, completed } => {
                        format!("(armyObservation {pending} {completed})")
                    }
                };
                let expected_term = match advance_army(phase, event, expected) {
                    Ok(next) => format!("armyOk {}", phase_name(next)),
                    Err(error) => match error {
                        ArmyTransitionError::InvalidExpected => "invalidExpected",
                        ArmyTransitionError::DuplicateReceipt => "duplicateReceipt",
                        ArmyTransitionError::ExcessCompletion => "excessCompletion",
                        ArmyTransitionError::WithoutReceipt => "withoutReceipt",
                        ArmyTransitionError::UnobservedOrder => "unobservedOrder",
                    }
                    .to_owned(),
                };
                println!(
                    "\narmyCase{index} : advanceArmy {} {event_term} {expected} ≡ {expected_term}",
                    phase_name(phase)
                );
                println!(
                    "unfolding advanceArmy armyAdvanceChecked armyAdvanceValid armyObserve armyCount\narmyCase{index} = refl"
                );
                index += 1;
            }
        }
    }
    assert_eq!(index, 176);
}

// Exercise actual whole-producer ledger claims, including a distinct lane of
// a busy producer and exact affordability after a declined first command.
fn ledger_cases() {
    use mothman::economy::{
        Claim, ProducerTag, ProductionSlot, Purchase, ResourceLedger, Resources,
    };
    let slot = ProductionSlot {
        producer: ProducerTag(1),
        index: 0,
    };
    let price = |minerals| Resources {
        minerals,
        ..Resources::default()
    };
    let mut n = 0;
    for accepted in [false, true] {
        for same in [false, true] {
            let other = ProductionSlot {
                producer: ProducerTag(if same { 1 } else { 2 }),
                index: 1,
            };
            for bank in [75, 124, 125, 126] {
                let mut ledger = ResourceLedger::new(price(bank), [slot, other], [], []);
                let reserve = ledger
                    .reserve(Purchase {
                        price: price(75),
                        count: 1,
                        candidates: &[slot],
                        claim: Claim::Producer,
                        upgrade: None,
                    })
                    .unwrap();
                reserve
                    .commit(if accepted {
                        std::slice::from_ref(&slot)
                    } else {
                        &[]
                    })
                    .unwrap();
                let permitted = !ledger
                    .preview(Purchase {
                        price: price(50),
                        count: 1,
                        candidates: &[other],
                        claim: Claim::Producer,
                        upgrade: None,
                    })
                    .is_empty();
                println!(
                    "\nledger{n} : secondPurchase {accepted} {same} {bank} 75 50 ≡ {permitted}"
                );
                println!("unfolding secondPurchase secondSlot afterReceipt\nledger{n} = refl");
                n += 1;
            }
        }
    }
}
