//! Full macro drill with an idle guest, or a seeded computer comparison.
#[path = "matchplay/player.rs"]
mod player;

use mothman::books::{Playbook, catalog};
use std::error::Error;

fn take_book(
    args: &mut Vec<String>,
    idle_guest: bool,
) -> Result<Option<&'static Playbook>, Box<dyn Error>> {
    let Some(index) = args.iter().position(|arg| arg == "--maxout-book") else {
        return Ok(None);
    };
    if args[index + 1..].iter().any(|arg| arg == "--maxout-book") {
        return Err("duplicate --maxout-book".into());
    }
    if args
        .get(index + 1)
        .is_none_or(|value| value.is_empty() || value.starts_with("--"))
    {
        return Err("missing --maxout-book ID".into());
    }
    let id = args.remove(index + 1);
    args.remove(index);
    if idle_guest {
        return Ok(None);
    }
    catalog()
        .macro_books()
        .find(|book| book.id.eq_ignore_ascii_case(&id))
        .map(Some)
        .ok_or_else(|| format!("--maxout-book requires a standard macro book ID, got {id}").into())
}

fn parse(mut args: Vec<String>) -> Result<(Vec<String>, player::Experiment), Box<dyn Error>> {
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
    let idle_guest =
        args.iter().any(|arg| arg == "--GamePort") && !args.iter().any(|arg| arg == "--host");
    let maxout_book = take_book(&mut args, idle_guest)?;
    if idle_guest {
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
    Ok((
        args,
        player::Experiment {
            maxout: true,
            maxout_book,
            through_contact: through_contact.is_some() || through_limit.is_some(),
            through_limit: through_limit.is_some(),
            ..Default::default()
        },
    ))
}

fn main() -> Result<(), Box<dyn Error>> {
    let (args, experiment) = parse(std::env::args().skip(1).collect())?;
    let report = player::play(args, experiment, |_, _, _, _| Ok(()))?;
    println!("{report}");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{parse, player};

    fn args(flags: &[&str]) -> Vec<String> {
        flags.iter().map(|s| (*s).to_owned()).collect()
    }

    #[test]
    fn parses_standard_book_as_maxout_only_option() {
        let (rest, experiment) = parse(args(&[
            "--maxout",
            "--GamePort",
            "1234",
            "--host",
            "Map",
            "--maxout-book",
            "zvt-16-hatch-macro",
            "--gas",
            "--expand",
        ]))
        .unwrap();
        assert_eq!(
            rest,
            args(&["--GamePort", "1234", "--host", "Map", "--gas", "--expand"])
        );
        assert!(experiment.maxout);
        assert_eq!(experiment.maxout_book.unwrap().id, "ZvT-16-HATCH-MACRO");
    }

    #[test]
    fn idle_guest_drops_shared_book_flag_and_id() {
        let (rest, experiment) = parse(args(&[
            "--maxout",
            "--GamePort",
            "1234",
            "--maxout-book",
            "ignored-guest-book",
            "--twelve-pool",
        ]))
        .unwrap();
        assert_eq!(rest, args(&["--GamePort", "1234"]));
        assert!(experiment.maxout_book.is_none());
    }

    #[test]
    fn rejects_incompatible_host_before_connecting() {
        for (race, flags, error) in [
            (
                "Zerg",
                &["--expand"][..],
                "gas, expansion and sole opening control",
            ),
            (
                "Zerg",
                &["--gas"],
                "gas, expansion and sole opening control",
            ),
            (
                "Zerg",
                &["--gas", "--expand", "--rush-goal"],
                "gas, expansion and sole opening control",
            ),
            (
                "Terran",
                &["--gas", "--expand"],
                "matching declared own race",
            ),
            (
                "Random",
                &["--gas", "--expand"],
                "matching declared own race",
            ),
        ] {
            let mut host = args(&[
                "--maxout",
                "--GamePort",
                "1234",
                "--StartPort",
                "2345",
                "--race",
                race,
                "--host",
                "Map",
                "--seed",
                "789",
                "--caps",
                "540",
                "540",
                "540",
                "--maxout-book",
                "ZvT-16-HATCH-MACRO",
            ]);
            host.extend(args(flags));
            let (args, experiment) = parse(host).unwrap();
            let result = player::play(args, experiment, |_, _, _, _| {
                unreachable!("incompatible host connected to a game")
            });
            assert!(
                result.unwrap_err().to_string().contains(error),
                "{race} {flags:?}"
            );
        }
    }

    #[test]
    fn rejects_missing_duplicate_and_nonstandard_book_ids() {
        for flags in [
            &["--maxout", "--maxout-book"][..],
            &["--maxout", "--maxout-book", "--gas"],
            &["--maxout", "--maxout-book", "ZvP-12POOL-LING-FLOOD"],
            &["--maxout", "--maxout-book", "unknown"],
            &[
                "--maxout",
                "--maxout-book",
                "ZvT-16-HATCH-MACRO",
                "--maxout-book",
                "ZvT-16-HATCH-MACRO",
            ],
            &["--maxout-book", "ZvT-16-HATCH-MACRO"],
        ] {
            assert!(parse(args(flags)).is_err(), "{flags:?}");
        }
    }
}
