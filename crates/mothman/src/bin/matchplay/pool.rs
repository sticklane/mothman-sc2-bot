//! State of the optional ZvP 12 Pool opening. Only the frame ledger can spend.
use super::{Stats, threats::Threats};
use mothman::world::{Upgrade, World};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Book {
    pub pool_supply: u32,
    pub overlord_supply: u32,
    pub first_lings: u32,
    pub gas_supply: u32,
    pub queen_supply: u32,
    pub speed_supply: u32,
    pub total_lings: u32,
    pub worker_cap: u32,
    pub launch_halves: u32,
    pub launch_tick: u32,
    pub unsafe_tick: u32,
    pub rush_tick: u32,
    pub fallback_tick: u32,
}

impl Book {
    fn load() -> Self {
        serde_json::from_str(include_str!("pool.json")).expect("checked 12 Pool playbook")
    }
}

#[derive(Clone, Copy, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Exit {
    WorkerRush,
    CannonRush,
    NaturalUnsafe,
    Rush,
    Timeout,
    Complete,
}

#[derive(Clone, Copy)]
pub struct Opening {
    pub book: Book,
    pub speed: Upgrade,
    pub started: u32,
    pub research_pending: bool,
    pub speed_done: bool,
}

pub struct State {
    book: Book,
    speed: Upgrade,
    pub exit: Option<(u32, Exit)>,
    pending: Option<(u64, u32)>,
    structures: mothman::owm::EnemyStructureHistory,
    pub release: Option<u32>,
}

// Automatic routing only applies to the experimental XC profile. The
// opponent input is the declared lobby race, never a hidden Random draw.
pub fn select_pool(automatic: bool, zerg: bool, declared_protoss: bool) -> bool {
    automatic && zerg && declared_protoss
}

pub fn must_defend(workers: bool, cannons: bool, unsafe_now: bool, late_rush: bool) -> bool {
    workers || cannons || unsafe_now || late_rush
}

pub fn release_cap(tick: u32, deadline: u32, pivot: u32, expanded: bool, started: bool) -> bool {
    tick >= deadline || (expanded && started && tick >= pivot)
}

impl State {
    pub fn new(speed: Upgrade) -> Self {
        Self {
            book: Book::load(),
            speed,
            exit: None,
            pending: None,
            structures: Default::default(),
            release: None,
        }
    }

    /// The opening can finish before the worker hold expires. The governor
    /// also permits a macro transition on confirmed enemy expansion after
    /// the first timing (worker-and-expand-governor.rkt).
    pub fn worker_cap(
        &mut self,
        w: &World,
        data: &mothman::world::UnitData,
        started: bool,
    ) -> Option<u32> {
        if self.release.is_some() {
            return None;
        }
        self.structures.observe(w, data);
        let two_bases = self
            .structures
            .records()
            .filter(|s| s.kind == 59 && !s.flying)
            .any(|a| {
                self.structures
                    .records()
                    .any(|b| b.kind == 59 && !b.flying && (a.x - b.x).hypot(a.y - b.y) > 14.)
            });
        let pivot = 4480.max(self.book.launch_tick + 448);
        if release_cap(w.tick, self.book.fallback_tick, pivot, two_bases, started) {
            self.release = Some(w.tick);
            return None;
        }
        Some(self.book.worker_cap)
    }

    pub fn research_accepted(&mut self, producer: u64, tick: u32) {
        self.pending = Some((producer, tick));
    }

    pub fn update(
        &mut self,
        w: &World,
        threats: Threats,
        stats: &mut Stats,
        pair: u32,
    ) -> Option<Opening> {
        let speed_done = w.upgrades.contains(&self.speed.id);
        if speed_done {
            stats.speed_complete.get_or_insert(w.tick);
        }
        if self.exit.is_some() {
            return None;
        }
        let book = self.book;
        let unsafe_now = threats.unsafe_natural && w.tick >= book.unsafe_tick;
        let late_rush = threats.rush && w.tick >= book.rush_tick;
        let started = stats.army_by_kind.get(&105).copied().unwrap_or(0) * pair;
        let researching = w
            .allies
            .values()
            .any(|u| u.kind == 89 && u.orders.iter().any(|o| o.ability == self.speed.ability));
        // Hold a receipt until the next observation catches up. A destroyed pool,
        // interrupted research or an explicit failure must allow another attempt.
        if let Some((tag, tick)) = self.pending
            && (w.tick > tick.saturating_add(4)
                || w.dead_units.contains(&tag)
                || w.action_errors.iter().any(|e| {
                    e.unit_tag == Some(tag) && e.ability == Some(self.speed.ability.into())
                }))
        {
            self.pending = None;
        }
        let reason = if must_defend(threats.workers, threats.cannons, unsafe_now, late_rush) {
            Some(if threats.workers {
                Exit::WorkerRush
            } else if threats.cannons {
                Exit::CannonRush
            } else if unsafe_now {
                Exit::NaturalUnsafe
            } else {
                Exit::Rush
            })
        } else if w.tick >= book.fallback_tick {
            Some(Exit::Timeout)
        } else if started >= book.total_lings
            && (researching || speed_done)
            && stats.queens_ordered > 0
            && stats.expansion_order.is_some()
        {
            Some(Exit::Complete)
        } else {
            None
        };
        if let Some(reason) = reason {
            self.exit = Some((w.tick, reason));
            return None;
        }
        Some(Opening {
            book,
            speed: self.speed,
            started,
            research_pending: researching || self.pending.is_some(),
            speed_done,
        })
    }
    pub fn configure(
        &self,
        ops: &mut super::operations::Operations,
        tick: u32,
        threats: Threats,
        launched: bool,
    ) {
        let b = self.book;
        ops.set_wave(
            (self.exit.is_none()
                || (self.exit.is_some_and(|(_, why)| why == Exit::Complete)
                    && !launched
                    && tick < b.fallback_tick))
                .then_some((105, b.launch_halves, b.launch_tick)),
        );
        if self.exit.is_some_and(|(_, why)| {
            matches!(
                why,
                Exit::WorkerRush | Exit::CannonRush | Exit::NaturalUnsafe | Exit::Rush
            )
        }) && must_defend(
            threats.workers,
            threats.cannons,
            threats.unsafe_natural,
            threats.rush,
        ) {
            ops.abort_wave();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cap_release_requires_a_confirmed_expansion_and_first_wave_or_timeout() {
        assert!(!release_cap(4479, 8064, 4480, true, true));
        assert!(!release_cap(4480, 8064, 4480, true, false));
        assert!(!release_cap(8063, 8064, 4480, false, true));
        assert!(release_cap(4480, 8064, 4480, true, true));
        assert!(release_cap(8064, 8064, 4480, false, false));
        let mut s = state();
        s.exit = Some((4100, Exit::Complete));
        let mut w = World {
            tick: 4104,
            ..World::default()
        };
        let d = Default::default();
        assert_eq!(s.worker_cap(&w, &d, true), Some(14));
        w.tick = 8064;
        assert_eq!(s.worker_cap(&w, &d, true), None);
    }

    #[test]
    #[ignore = "requires installed Racket"]
    fn compiled_playbook_matches_the_dsl() {
        let r = std::process::Command::new("racket")
            .arg(concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/tools/export-pool.rkt"
            ))
            .output()
            .unwrap();
        assert!(r.status.success(), "{}", String::from_utf8_lossy(&r.stderr));
        assert_eq!(
            serde_json::from_slice::<Book>(&r.stdout).unwrap(),
            Book::load()
        );
    }

    fn state() -> State {
        State::new(Upgrade {
            id: 66,
            ability: 1253,
            minerals: 100,
            gas: 100,
        })
    }
    #[test]
    fn branch_windows_and_handoff_are_latched() {
        let b = Book::load();
        for (t, threat, why) in [
            (
                0,
                Threats {
                    workers: true,
                    ..Default::default()
                },
                Exit::WorkerRush,
            ),
            (
                0,
                Threats {
                    cannons: true,
                    ..Default::default()
                },
                Exit::CannonRush,
            ),
            (
                b.unsafe_tick,
                Threats {
                    unsafe_natural: true,
                    ..Default::default()
                },
                Exit::NaturalUnsafe,
            ),
            (
                b.rush_tick,
                Threats {
                    rush: true,
                    ..Default::default()
                },
                Exit::Rush,
            ),
            (b.fallback_tick, Threats::default(), Exit::Timeout),
        ] {
            let mut s = state();
            let mut stats = Stats::default();
            let mut w = World::default();
            if t > 0 {
                w.tick = t - 1;
                assert!(s.update(&w, threat, &mut stats, 2).is_some());
            }
            w.tick = t;
            assert!(s.update(&w, threat, &mut stats, 2).is_none());
            assert_eq!(s.exit, Some((t, why)));
            w.tick += 4;
            assert!(s.update(&w, Threats::default(), &mut stats, 2).is_none());
        }
    }
    #[test]
    fn pair_receipts_do_not_claim_a_live_army_or_completed_research() {
        let mut s = state();
        let mut stats = Stats::default();
        let mut w = World::default();
        stats.army_by_kind.insert(105, 5);
        s.research_accepted(7, 0);
        w.tick = 4;
        let o = s.update(&w, Threats::default(), &mut stats, 2).unwrap();
        assert_eq!(o.started, 10);
        assert!(o.research_pending && !o.speed_done);
        w.tick = 8;
        assert!(
            !s.update(&w, Threats::default(), &mut stats, 2)
                .unwrap()
                .research_pending
        );
        w.upgrades.push(66);
        assert!(
            s.update(&w, Threats::default(), &mut stats, 2)
                .unwrap()
                .speed_done
        );
    }
}
