//! Full macro drill with an idle guest, or a seeded computer comparison.
#[path = "matchplay/player.rs"]
mod player;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args: Vec<_> = std::env::args().skip(1).collect();
    let marker = args
        .iter()
        .position(|arg| arg == "--maxout")
        .ok_or("expected --maxout")?;
    args.remove(marker);
    let through_contact = args.iter().position(|arg| arg == "--through-contact");
    if let Some(index) = through_contact {
        args.remove(index);
    }
    let through_limit = args.iter().position(|arg| arg == "--through-limit");
    if let Some(index) = through_limit {
        args.remove(index);
    }
    if args.iter().any(|arg| arg == "--GamePort") && !args.iter().any(|arg| arg == "--host") {
        // RUN_DUEL passes the host's opening flags to both processes.
        args.retain(|arg| {
            !matches!(
                arg.as_str(),
                "--twelve-pool"
                    | "--auto-opening"
                    | "--rush-goal"
                    | "--support-tech"
                    | "--wait-for-support"
            )
        });
    }
    let report = player::play(
        args,
        player::Experiment {
            maxout: true,
            through_contact: through_contact.is_some() || through_limit.is_some(),
            through_limit: through_limit.is_some(),
            ..Default::default()
        },
        |_, _, _, _| Ok(()),
    )?;
    println!("{report}");
    Ok(())
}
