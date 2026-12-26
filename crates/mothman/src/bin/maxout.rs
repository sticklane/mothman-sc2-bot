//! Full macro drill with an idle guest, or a seeded opening until contact.
#[path = "matchplay/player.rs"]
mod player;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args: Vec<_> = std::env::args().skip(1).collect();
    let marker = args
        .iter()
        .position(|arg| arg == "--maxout")
        .ok_or("expected --maxout")?;
    args.remove(marker);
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
            ..Default::default()
        },
        |_, _, _, _| Ok(()),
    )?;
    println!("{report}");
    Ok(())
}
