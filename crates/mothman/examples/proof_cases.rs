//! Generate claims from the executable Rust arbiter for independent AnTT checking.
use mothman::arbitration::{Decision, Intent, decide};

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
}
