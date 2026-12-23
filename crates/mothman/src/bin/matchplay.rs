//! Standard matches never send scenario setup commands.
#[path = "matchplay/player.rs"]
mod player;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let report = player::play(
        std::env::args().skip(1).collect(),
        player::Experiment::default(),
        |_, _, _, _| Ok(()),
    )?;
    println!("{report}");
    Ok(())
}
