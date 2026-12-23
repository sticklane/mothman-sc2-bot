use mothman::{
    economy::WorkerRace,
    profiles::{
        CheeseConfig, CheeseRouter, Edition, EnemyRaceEvidence, Identity, NativeBook, SeedInputs,
    },
    transport::game::Sc2Race,
};
use serde::{Deserialize, de::DeserializeOwned};
use std::{collections::BTreeSet, path::Path, process::Command};

fn actual_race(name: &str) -> WorkerRace {
    match name {
        "Zerg" => WorkerRace::Zerg,
        "Protoss" => WorkerRace::Protoss,
        "Terran" => WorkerRace::Terran,
        other => panic!("unexpected actual race {other}"),
    }
}

fn evidence_from_observation(name: &str) -> EnemyRaceEvidence {
    EnemyRaceEvidence {
        observed: match name {
            "Unknown" | "Random" => None,
            name => Some(actual_race(name)),
        },
        ..Default::default()
    }
}

#[test]
fn race_evidence_uses_deployed_precedence_and_hides_random_draw() {
    use WorkerRace::{Protoss, Terran, Zerg};
    let mut evidence = EnemyRaceEvidence {
        remembered: Some(Terran),
        strategy: Some(Protoss),
        observed: Some(Terran),
        declared: Some(Sc2Race::Zerg),
        initial: Some(Protoss),
        visible: Some(Terran),
    };
    assert_eq!(evidence.resolve(), Some(Terran));
    evidence.remembered = None;
    assert_eq!(evidence.resolve(), Some(Protoss));
    evidence.strategy = None;
    assert_eq!(evidence.resolve(), Some(Terran));
    evidence.observed = None;
    assert_eq!(evidence.resolve(), Some(Zerg));
    evidence.declared = Some(Sc2Race::Random);
    assert_eq!(evidence.resolve(), Some(Protoss));
    evidence.initial = None;
    assert_eq!(evidence.resolve(), Some(Terran));
    evidence.visible = None;
    assert_eq!(evidence.resolve(), None);
}

#[test]
fn an_observation_is_sticky_but_an_early_request_can_change() {
    use WorkerRace::{Protoss, Terran};
    let trial = |declared, tick| {
        let mut router = CheeseRouter::new("Mothman-XC".parse().unwrap(), CheeseConfig::default());
        let mut select = |tick, name: &str| {
            let evidence = if declared {
                EnemyRaceEvidence {
                    declared: Some(name.parse().unwrap()),
                    ..Default::default()
                }
            } else {
                evidence_from_observation(name)
            };
            router
                .observe(tick, Terran, evidence, SeedInputs::default())
                .unwrap()
                .book
                .matchup()
                .1
        };
        assert_eq!(select(0, "Terran"), Terran);
        select(tick, "Protoss")
    };
    assert_eq!(trial(false, 448), Terran);
    assert_eq!(trial(true, 448), Protoss);
    assert_eq!(trial(true, 1008), Terran);
}

#[test]
fn rewind_restarts_the_match_and_skip_disables_selection() {
    let identity = "Mothman-XC".parse().unwrap();
    let own = WorkerRace::Zerg;
    let mut router = CheeseRouter::new(identity, CheeseConfig::default());
    let seed = SeedInputs::default();
    let unknown = evidence_from_observation("Random");
    let visible = EnemyRaceEvidence {
        declared: Some(Sc2Race::Random),
        visible: Some(WorkerRace::Protoss),
        ..Default::default()
    };
    assert!(
        !router
            .observe(10, own, unknown, seed)
            .unwrap()
            .race_reveal_fallback
    );
    assert!(
        router
            .observe(11, own, visible, seed)
            .unwrap()
            .race_reveal_fallback
    );
    assert!(
        !router
            .observe(0, own, visible, seed)
            .unwrap()
            .race_reveal_fallback
    );

    let mut skipped = CheeseRouter::new(
        identity,
        CheeseConfig {
            skip_build_order: true,
            ..Default::default()
        },
    );
    assert!(skipped.observe(0, own, visible, seed).is_none());
    assert!("Mothman-X2C".parse::<Identity>().is_err());
}

#[derive(Deserialize)]
struct RegistryOracle {
    matrix: Vec<MatrixCase>,
    catalog: Vec<BookCase>,
}

#[derive(Deserialize)]
struct RuntimeOracle {
    seeds: Vec<SeedCase>,
    traces: Vec<Trace>,
}

#[derive(Deserialize)]
struct MatrixCase {
    name: String,
    edition: String,
    requested: String,
    own: String,
    opponent: String,
    seed: i64,
    started_random: bool,
    cheese: bool,
    book: Option<String>,
}

#[derive(Deserialize)]
struct BookCase {
    id: String,
    race: String,
    matchup: String,
}

#[derive(Deserialize)]
struct SeedCase {
    opponent: String,
    map: String,
    home: Option<(f64, f64)>,
    minute: i64,
    seed: u32,
}

#[derive(Deserialize)]
struct Trace {
    own: String,
    profile: String,
    seed: i64,
    declared: bool,
    frames: Vec<Frame>,
}

#[derive(Deserialize)]
struct Frame {
    tick: u32,
    opponent: String,
    minute: i64,
    book: Option<String>,
    race_reveal_fallback: bool,
}

fn racket_oracle<T: DeserializeOwned>(args: &[&str]) -> T {
    let output = Command::new("racket")
        .arg(Path::new(env!("CARGO_MANIFEST_DIR")).join("tools/profile-oracle.rkt"))
        .args(args)
        .output()
        .expect("launch Racket");
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).expect("decode the Racket oracle")
}

#[test]
#[ignore = "requires the Racket registry, BotZips and executable"]
fn selection_matches_deployed_registry() {
    let oracle: RegistryOracle = racket_oracle(&[]);

    assert_eq!(oracle.matrix.len(), 270);
    assert_eq!(
        oracle
            .matrix
            .iter()
            .map(|case| &case.name)
            .collect::<BTreeSet<_>>()
            .len(),
        12
    );
    for case in oracle.matrix {
        let identity = case.name.parse::<Identity>().unwrap();
        assert_eq!(identity.to_string(), case.name);
        assert_eq!(
            identity.edition,
            match case.edition.as_str() {
                "v1" => Edition::V1,
                "v2" => Edition::V2,
                "vc" => Edition::VersionC,
                other => panic!("unknown deployment cohort {other}"),
            }
        );
        assert_eq!(identity.requested_race, case.requested.parse().unwrap());
        assert_eq!(identity.started_random(), case.started_random);
        assert_eq!(identity.defaults_to_cheese(), case.cheese);

        let mut router = CheeseRouter::new(
            identity,
            CheeseConfig {
                seed: case.seed,
                ..Default::default()
            },
        );
        let evidence = EnemyRaceEvidence {
            declared: case.opponent.parse().ok(),
            ..Default::default()
        };
        let selected = router.observe(0, actual_race(&case.own), evidence, SeedInputs::default());
        assert_eq!(
            selected.map(|selection| selection.book.id()),
            case.book.as_deref(),
            "{} rolled {}, opponent {}, seed {}",
            case.name,
            case.own,
            case.opponent,
            case.seed
        );
    }

    assert_eq!(oracle.catalog.len(), 18);
    for case in oracle.catalog {
        let identity = "Mothman-X".parse().unwrap();
        let mut router = CheeseRouter::new(
            identity,
            CheeseConfig {
                enable: true,
                profile: Some(&case.id),
                ..Default::default()
            },
        );
        let own = actual_race(&case.race);
        let selected = router
            .observe(0, own, EnemyRaceEvidence::default(), SeedInputs::default())
            .unwrap();
        assert_eq!(selected.book.id(), case.id);
        let (book_own, book_enemy) = selected.book.matchup();
        assert_eq!(book_own, own);
        assert_eq!(
            case.matchup,
            format!("{:.1}v{:.1}", case.race, format!("{book_enemy:?}"))
        );
        assert_eq!(
            selected.native_book,
            if case.id == "zvp-12pool-ling-flood" {
                NativeBook::ExperimentalTwelvePool
            } else {
                NativeBook::Unimplemented
            }
        );
    }
}

#[test]
#[ignore = "requires the Racket production runtime and executable"]
fn seed_and_reveal_match_deployed_runtime() {
    let oracle: RuntimeOracle = racket_oracle(&["--runtime"]);
    assert_eq!(oracle.seeds.len(), 4);
    assert_eq!(oracle.traces.len(), 9);
    for case in oracle.seeds {
        let input = SeedInputs {
            opponent_id: &case.opponent,
            map_name: &case.map,
            home: case.home,
            minute: case.minute,
        };
        assert_eq!(input.derive(), case.seed, "{input:?}");
    }

    for trace in oracle.traces {
        let mut router = CheeseRouter::new(
            "Mothman-XC".parse().unwrap(),
            CheeseConfig {
                profile: Some(&trace.profile),
                seed: trace.seed,
                ..Default::default()
            },
        );
        assert!(trace.frames.len() >= 2);
        for frame in trace.frames {
            let input = SeedInputs {
                opponent_id: "opponent",
                map_name: "map",
                home: Some((32., 32.)),
                minute: frame.minute,
            };
            let evidence = if trace.declared {
                EnemyRaceEvidence {
                    declared: frame.opponent.parse().ok(),
                    ..Default::default()
                }
            } else {
                evidence_from_observation(&frame.opponent)
            };
            let selected = router
                .observe(frame.tick, actual_race(&trace.own), evidence, input)
                .unwrap();
            assert_eq!(
                Some(selected.book.id()),
                frame.book.as_deref(),
                "{} vs {} at {} for {}",
                trace.own,
                frame.opponent,
                frame.tick,
                trace.profile
            );
            assert_eq!(
                selected.race_reveal_fallback, frame.race_reveal_fallback,
                "{} vs {} at {} for {}",
                trace.own, frame.opponent, frame.tick, trace.profile
            );
        }
    }
}
