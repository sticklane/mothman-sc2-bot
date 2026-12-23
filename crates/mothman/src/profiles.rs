//! Offline Version C selection for the active AI Arena identities.

mod books;

use crate::{economy::WorkerRace, transport::game::Sc2Race};
use std::{fmt, str::FromStr};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Edition {
    V1,
    V2,
    VersionC,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Identity {
    pub requested_race: Sc2Race,
    pub edition: Edition,
}

impl fmt::Display for Identity {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let race = match self.requested_race {
            Sc2Race::Zerg => 'Z',
            Sc2Race::Terran => 'T',
            Sc2Race::Protoss => 'P',
            Sc2Race::Random => 'X',
        };
        let suffix = match self.edition {
            Edition::V1 => "",
            Edition::V2 => "2",
            Edition::VersionC => "C",
        };
        write!(f, "Mothman-{race}{suffix}")
    }
}

impl FromStr for Identity {
    type Err = &'static str;

    fn from_str(name: &str) -> Result<Self, Self::Err> {
        let suffix = name
            .strip_prefix("Mothman-")
            .ok_or("unknown AI Arena identity")?;
        let (race, edition) = if let Some(race) = suffix.strip_suffix('2') {
            (race, Edition::V2)
        } else if let Some(race) = suffix.strip_suffix('C') {
            (race, Edition::VersionC)
        } else {
            (suffix, Edition::V1)
        };
        let requested_race = match race {
            "Z" => Sc2Race::Zerg,
            "T" => Sc2Race::Terran,
            "P" => Sc2Race::Protoss,
            "X" => Sc2Race::Random,
            _ => return Err("unknown AI Arena identity"),
        };
        Ok(Self {
            requested_race,
            edition,
        })
    }
}

impl Identity {
    pub fn defaults_to_cheese(self) -> bool {
        self.edition == Edition::VersionC
    }

    pub fn started_random(self) -> bool {
        self.requested_race == Sc2Race::Random
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct CheeseBook {
    id: &'static str,
    own: WorkerRace,
    enemy: WorkerRace,
}

impl CheeseBook {
    const fn new(id: &'static str, own: WorkerRace, enemy: WorkerRace) -> Self {
        Self { id, own, enemy }
    }

    pub fn id(self) -> &'static str {
        self.id
    }

    pub fn matchup(self) -> (WorkerRace, WorkerRace) {
        (self.own, self.enemy)
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum NativeBook {
    ExperimentalTwelvePool,
    Unimplemented,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct CheeseSelection {
    pub book: CheeseBook,
    pub native_book: NativeBook,
    pub race_reveal_fallback: bool,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct EnemyRaceEvidence {
    pub remembered: Option<WorkerRace>,
    pub strategy: Option<WorkerRace>,
    pub observed: Option<WorkerRace>,
    pub declared: Option<Sc2Race>,
    pub initial: Option<WorkerRace>,
    /// Race of the first recognized enemy unit or building in player vision.
    /// Filter hallucinations and changelings before supplying this evidence.
    pub visible: Option<WorkerRace>,
}

impl EnemyRaceEvidence {
    pub fn resolve(self) -> Option<WorkerRace> {
        let declared = match self.declared {
            Some(Sc2Race::Zerg) => Some(WorkerRace::Zerg),
            Some(Sc2Race::Terran) => Some(WorkerRace::Terran),
            Some(Sc2Race::Protoss) => Some(WorkerRace::Protoss),
            None | Some(Sc2Race::Random) => None,
        };
        self.remembered
            .or(self.strategy)
            .or(self.observed)
            .or(declared)
            .or(self.initial)
            .or(self.visible)
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct SeedInputs<'a> {
    pub opponent_id: &'a str,
    pub map_name: &'a str,
    pub home: Option<(f64, f64)>,
    pub minute: i64,
}

impl SeedInputs<'_> {
    /// The caller supplies match metadata and clock time to keep replay deterministic.
    pub fn derive(self) -> u32 {
        let round = |coordinate: f64| {
            if coordinate.is_finite() {
                coordinate.round_ties_even()
            } else {
                32.
            }
        };
        let (x, y) = self.home.unwrap_or((32.5, 32.5));
        let (x, y) = (round(x), round(y));
        let input = format!(
            "{}|{}|{},{}|{}",
            self.opponent_id, self.map_name, x as i64, y as i64, self.minute
        );
        const MASK: u32 = 0x7fff_ffff;
        let hash = input.bytes().fold(2_166_136_261_u32, |acc, byte| {
            (acc ^ u32::from(byte)).wrapping_mul(16_777_619) & MASK
        });
        let mixed = (hash ^ (hash >> 16)).wrapping_mul(2_246_822_519) & MASK;
        (mixed ^ (mixed >> 13)) & MASK
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct CheeseConfig<'a> {
    /// Can enable Version C selection for an identity that defaults to macro.
    pub enable: bool,
    pub skip_build_order: bool,
    /// Requested profile after resolving launcher configuration and overrides.
    pub profile: Option<&'a str>,
    /// Zero derives a seed for auto selection. An explicit nonzero seed is stable.
    pub seed: i64,
}

#[derive(Clone, Copy, Debug)]
struct Active {
    own: WorkerRace,
    enemy: Option<WorkerRace>,
    book: CheeseBook,
}

pub struct CheeseRouter<'a> {
    identity: Identity,
    config: CheeseConfig<'a>,
    derived_seed: Option<u32>,
    remembered: Option<WorkerRace>,
    active: Option<Active>,
    last_tick: Option<u32>,
    race_reveal_fallback: bool,
}

impl<'a> CheeseRouter<'a> {
    pub fn new(identity: Identity, config: CheeseConfig<'a>) -> Self {
        Self {
            identity,
            config,
            derived_seed: None,
            remembered: None,
            active: None,
            last_tick: None,
            race_reveal_fallback: false,
        }
    }

    /// Advances the offline selection from resolved own race and public enemy
    /// evidence. A missing result means cheese selection is disabled.
    pub fn observe(
        &mut self,
        tick: u32,
        own: WorkerRace,
        evidence: EnemyRaceEvidence,
        seed_inputs: SeedInputs<'_>,
    ) -> Option<CheeseSelection> {
        if self.config.skip_build_order
            || !(self.identity.defaults_to_cheese() || self.config.enable)
        {
            return None;
        }
        if self.last_tick.is_some_and(|previous| tick < previous) {
            *self = Self::new(self.identity, self.config);
        }
        self.last_tick = Some(tick);

        // The Racket runtime remembers a known observation across steps.
        // A request alone remains revisable until the playbook lock.
        let enemy = self.remembered.or_else(|| evidence.resolve());
        self.remembered = self
            .remembered
            .or(evidence.remembered)
            .or(evidence.observed)
            .or(evidence.visible);
        let profile = self
            .config
            .profile
            .map(str::trim)
            .filter(|profile| !profile.is_empty() && !profile.eq_ignore_ascii_case("auto"));
        let seed = if profile.is_none() && self.config.seed == 0 {
            u64::from(
                *self
                    .derived_seed
                    .get_or_insert_with(|| seed_inputs.derive()),
            )
        } else {
            self.config.seed.unsigned_abs()
        };

        // Racket retains its original book when the opposing Random race becomes
        // known. A matchup mismatch requests the fallback on this same frame.
        const LOCK_TICK: u32 = 1008; // 45 seconds at 22.4 loops per second.
        let book = match self.active.as_mut().filter(|active| active.own == own) {
            Some(active) if active.enemy.is_none() && enemy.is_some() => {
                active.enemy = enemy;
                self.race_reveal_fallback |=
                    active.book.own != own || enemy != Some(active.book.enemy);
                active.book
            }
            Some(active)
                if profile.is_some()
                    || enemy.is_none()
                    || active.enemy == enemy
                    || tick >= LOCK_TICK =>
            {
                active.book
            }
            _ => {
                let book = profile.and_then(books::lookup).unwrap_or_else(|| {
                    books::rotate(own, enemy, self.identity.started_random(), seed)
                });
                self.active = Some(Active { own, enemy, book });
                book
            }
        };

        let native_book = if book == books::LING_FLOOD && own == WorkerRace::Zerg {
            NativeBook::ExperimentalTwelvePool
        } else {
            NativeBook::Unimplemented
        };
        Some(CheeseSelection {
            book,
            native_book,
            race_reveal_fallback: self.race_reveal_fallback,
        })
    }
}
