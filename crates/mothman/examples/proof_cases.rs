//! Generate claims from the executable Rust arbiter for independent AnTT checking.
use mothman::arbitration::{Decision, Intent, can_append, decide};

fn main() {
    let mut index = 0;
    for (kind, term) in [
        (Intent::Routine, "routine"),
        (Intent::Escape, "escape"),
        (Intent::ReadyShot, "readyShot"),
        (Intent::Queue, "queue"),
    ] {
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
    assert_eq!(index, 32);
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
}
