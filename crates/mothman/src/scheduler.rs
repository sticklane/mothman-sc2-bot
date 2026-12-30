//! Rolling fairplay budgets and per-frame arbitration for raw command batches.

use crate::actions::{Action, Target};
use crate::arbitration::{Frame, Intent, OwnedDecision, can_append};
use std::cmp::Ordering;
use std::collections::{BinaryHeap, HashMap, HashSet, VecDeque};
use std::fmt;
use std::num::NonZeroU32;

const LOOPS_PER_MINUTE: u32 = 1344;
const LOOPS_PER_BURST: u32 = 112;

#[derive(Debug, Clone, Copy)]
pub struct Caps {
    pub apm: f64,
    pub epm: f64,
    /// Five-second burst limit, expressed as a per-minute rate.
    pub burst_apm: f64,
}

#[derive(Debug, Clone)]
pub struct Candidate {
    /// One producer owns a group. The scheduler keeps candidates separate.
    pub source: u32,
    pub intent: Intent,
    pub ability: u32,
    pub target: Target,
    pub tags: Vec<u64>,
    pub value: u64,
    /// A raw group typically costs one event, regardless of its tag count.
    pub events: NonZeroU32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Origin {
    pub candidate: usize,
    pub source: u32,
}

/// One row per proposal, including commands that emitted no tags. A source
/// absent from the trace made no proposal. This describes scheduling, before
/// the SC2 wire acknowledgement.
#[derive(Debug, Clone, PartialEq)]
pub struct CommandTrace {
    /// The candidate index used by Batch origins, if it reached the scheduler.
    pub candidate: Option<usize>,
    pub source: u32,
    pub ability: u32,
    pub intent: Intent,
    pub target: Target,
    pub proposed_tags: Vec<u64>,
    pub eligible_tags: Vec<u64>,
    pub admitted_tags: Vec<u64>,
    pub omissions: Vec<TagOmission>,
}

impl CommandTrace {
    pub(crate) fn new(candidate: Option<usize>, proposal: &Candidate) -> Self {
        Self {
            candidate,
            source: proposal.source,
            ability: proposal.ability,
            intent: proposal.intent,
            target: proposal.target,
            proposed_tags: proposal.tags.clone(),
            eligible_tags: Vec::new(),
            admitted_tags: Vec::new(),
            omissions: Vec::new(),
        }
    }

    fn omit(&mut self, tag: Option<u64>, reason: OmissionReason) {
        self.omissions.push(TagOmission { tag, reason });
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TagOmission {
    /// None identifies a whole-command validation failure.
    pub tag: Option<u64>,
    pub reason: OmissionReason,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OmissionReason {
    PredictedExposure,
    EmptySelection,
    InvalidAbility,
    InvalidTarget,
    InvalidTag,
    UncontrolledTag,
    DuplicateTag,
    AssignedToGroup { owner: u32 },
    PrimaryClaimed { owner: u32 },
    ContinueRecovery,
    QueuePrimaryNotAdmitted,
    QueuePrimaryOwned { owner: u32 },
    QueueChainOwned { owner: u32 },
    QueuePredecessorUnfunded,
    Budget { apm: bool, epm: bool, burst: bool },
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Usage {
    pub events: u32,
    pub effective_events: u32,
}

#[derive(Debug, Default)]
pub struct Batch {
    actions: Vec<Action>,
    origins: Vec<Option<Origin>>,
    pub spent: Usage,
}

impl Batch {
    pub fn actions(&self) -> &[Action] {
        &self.actions
    }

    /// Aligns with the emitted actions and their SC2 result slots. A camera has no producer.
    pub fn origins(&self) -> &[Option<Origin>] {
        &self.origins
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScheduleError {
    InvalidCaps,
    InvalidCamera,
    NonIncreasingTick { previous: u32, tick: u32 },
}

impl fmt::Display for ScheduleError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidCaps => f.write_str("control event caps must be finite and nonnegative"),
            Self::InvalidCamera => f.write_str("camera coordinates must be finite"),
            Self::NonIncreasingTick { previous, tick } => {
                write!(
                    f,
                    "scheduler already processed loop {previous}, got loop {tick}"
                )
            }
        }
    }
}

impl std::error::Error for ScheduleError {}

/// One scheduler per match. Schedule once per observation in increasing loop order.
#[derive(Debug)]
pub struct Scheduler {
    limits: Limits,
    last_tick: Option<u32>,
    minute: Window,
    burst: Window,
}

#[derive(Debug)]
struct Limits {
    minute: Usage,
    burst_events: u32,
}

#[derive(Debug, Default)]
struct Window {
    entries: VecDeque<(u32, Usage)>,
    used: Usage,
}

impl Window {
    fn expire(&mut self, tick: u32, length: u32) {
        while let Some(&(when, usage)) = self.entries.front() {
            if tick - when < length {
                break;
            }
            self.entries.pop_front();
            self.used.events -= usage.events;
            self.used.effective_events -= usage.effective_events;
        }
    }

    fn record(&mut self, tick: u32, spent: Usage) {
        if spent.events > 0 {
            self.entries.push_back((tick, spent));
            self.used.events += spent.events;
            self.used.effective_events += spent.effective_events;
        }
    }
}

impl Scheduler {
    pub fn new(caps: Caps) -> Result<Self, ScheduleError> {
        if [caps.apm, caps.epm, caps.burst_apm]
            .iter()
            .any(|&rate| !rate.is_finite() || rate < 0.0)
        {
            return Err(ScheduleError::InvalidCaps);
        }
        Ok(Self {
            limits: Limits {
                minute: Usage {
                    events: caps.apm.floor() as u32,
                    effective_events: caps.epm.floor() as u32,
                },
                burst_events: (caps.burst_apm
                    * (f64::from(LOOPS_PER_BURST) / f64::from(LOOPS_PER_MINUTE)))
                .floor() as u32,
            },
            last_tick: None,
            minute: Window::default(),
            burst: Window::default(),
        })
    }

    /// Admit one primary per controlled tag, then ordered appends. An append
    /// for a tag with a primary proposal can follow only its own admitted
    /// producer. A failed append also blocks later appends for that tag/source.
    pub fn schedule(
        &mut self,
        tick: u32,
        candidates: &[Candidate],
        controlled: &HashSet<u64>,
        recovering: &HashSet<u64>,
        camera: Option<(f32, f32, f32)>,
    ) -> Result<Batch, ScheduleError> {
        self.schedule_inner::<false>(
            tick,
            candidates,
            controlled,
            recovering,
            camera,
            &mut Vec::new(),
        )
    }

    pub fn schedule_traced(
        &mut self,
        tick: u32,
        candidates: &[Candidate],
        controlled: &HashSet<u64>,
        recovering: &HashSet<u64>,
        camera: Option<(f32, f32, f32)>,
    ) -> Result<(Batch, Vec<CommandTrace>), ScheduleError> {
        let mut traces = Vec::with_capacity(candidates.len());
        let batch = self.schedule_inner::<true>(
            tick,
            candidates,
            controlled,
            recovering,
            camera,
            &mut traces,
        )?;
        Ok((batch, traces))
    }

    fn schedule_inner<const TRACE: bool>(
        &mut self,
        tick: u32,
        candidates: &[Candidate],
        controlled: &HashSet<u64>,
        recovering: &HashSet<u64>,
        camera: Option<(f32, f32, f32)>,
        traces: &mut Vec<CommandTrace>,
    ) -> Result<Batch, ScheduleError> {
        if let Some(previous) = self.last_tick
            && tick <= previous
        {
            return Err(ScheduleError::NonIncreasingTick { previous, tick });
        }
        let mut batch = Batch::default();
        if let Some((x, y, z)) = camera {
            if ![x, y, z].iter().all(|point| point.is_finite()) {
                return Err(ScheduleError::InvalidCamera);
            }
            batch.actions.push(Action::CameraMove { x, y, z });
            batch.origins.push(None);
        }
        self.minute.expire(tick, LOOPS_PER_MINUTE);
        self.burst.expire(tick, LOOPS_PER_BURST);
        let mut room = Usage {
            events: (self.limits.minute.events - self.minute.used.events)
                .min(self.limits.burst_events - self.burst.used.events),
            effective_events: self.limits.minute.effective_events
                - self.minute.used.effective_events,
        };
        let mut frame = Frame::default();
        let mut primary_attempted = HashSet::new();
        let mut primary = BinaryHeap::new();
        let mut queue = Queue::default();
        for (index, candidate) in candidates.iter().enumerate() {
            let tags = eligible_tags::<TRACE>(index, candidate, controlled, traces);
            if tags.is_empty() {
                continue;
            }
            let rank = Rank {
                index,
                value: candidate.value,
                events: candidate.events.get(),
            };
            if candidate.intent == Intent::Queue {
                queue.add(rank, candidate.source, tags);
            } else {
                primary_attempted.extend(tags.iter().copied());
                primary.push((rank, tags));
            }
        }

        while let Some((rank, mut tags)) = primary.pop() {
            let candidate = &candidates[rank.index];
            if candidate.intent.metered() && !room.fits(rank.events) {
                if TRACE {
                    let reason = self.budget_omission(rank.events, batch.spent, room);
                    for &tag in &tags {
                        traces[rank.index].omit(Some(tag), reason);
                    }
                }
                continue;
            }
            tags.retain(|&tag| {
                let decision = frame.admit_with_owner(
                    tag,
                    candidate.source,
                    candidate.intent,
                    true,
                    recovering.contains(&tag),
                );
                let issued = decision.emits();
                if TRACE && !issued {
                    let reason = match decision {
                        OwnedDecision::ContinueRecovery => Some(OmissionReason::ContinueRecovery),
                        OwnedDecision::Claimed { owner } => {
                            Some(OmissionReason::PrimaryClaimed { owner })
                        }
                        OwnedDecision::NoBudget | OwnedDecision::Append | OwnedDecision::Issue => {
                            None
                        }
                    };
                    if let Some(reason) = reason {
                        traces[rank.index].omit(Some(tag), reason);
                    }
                }
                issued
            });
            if !tags.is_empty() {
                if TRACE {
                    traces[rank.index].admitted_tags.clone_from(&tags);
                }
                batch.emit(rank, candidate, tags, &mut room);
            }
        }

        let mut queue_owner = HashMap::new();
        let mut blocked = HashSet::new();
        while let Some((rank, mut tags)) = queue.next() {
            let candidate = &candidates[rank.index];
            let source = candidate.source;
            tags.retain(|tag| {
                let primary_owner = frame.owner_of(*tag);
                let primary_attempted_tag = primary_attempted.contains(tag);
                let queue = queue_owner.get(tag).copied();
                let is_blocked = blocked.contains(&(source, *tag));
                let primary_allows = !primary_attempted_tag || primary_owner == Some(source);
                let queue_allows = queue.is_none_or(|owner| owner == source);
                let allowed = can_append(primary_allows, queue_allows, is_blocked);
                if TRACE && !allowed {
                    let reason = if !primary_allows {
                        match primary_owner {
                            Some(owner) => OmissionReason::QueuePrimaryOwned { owner },
                            None => OmissionReason::QueuePrimaryNotAdmitted,
                        }
                    } else if let Some(owner) = queue.filter(|&owner| owner != source) {
                        OmissionReason::QueueChainOwned { owner }
                    } else {
                        OmissionReason::QueuePredecessorUnfunded
                    };
                    traces[rank.index].omit(Some(*tag), reason);
                }
                allowed
            });
            if tags.is_empty() {
                continue;
            }
            if !room.fits(rank.events) {
                if TRACE {
                    let reason = self.budget_omission(rank.events, batch.spent, room);
                    for &tag in &tags {
                        traces[rank.index].omit(Some(tag), reason);
                    }
                }
                blocked.extend(tags.into_iter().map(|tag| (source, tag)));
                continue;
            }
            tags.retain(|&tag| {
                frame
                    .admit(tag, Intent::Queue, true, recovering.contains(&tag))
                    .emits()
            });
            for &tag in &tags {
                queue_owner.insert(tag, source);
            }
            if !tags.is_empty() {
                if TRACE {
                    traces[rank.index].admitted_tags.clone_from(&tags);
                }
                batch.emit(rank, candidate, tags, &mut room);
            }
        }

        self.minute.record(tick, batch.spent);
        self.burst.record(tick, batch.spent);
        self.last_tick = Some(tick);
        Ok(batch)
    }

    fn budget_omission(&self, cost: u32, spent: Usage, room: Usage) -> OmissionReason {
        OmissionReason::Budget {
            apm: cost > self.limits.minute.events - self.minute.used.events - spent.events,
            epm: room.effective_events == 0,
            burst: cost > self.limits.burst_events - self.burst.used.events - spent.events,
        }
    }
}

fn eligible_tags<const TRACE: bool>(
    index: usize,
    candidate: &Candidate,
    controlled: &HashSet<u64>,
    traces: &mut Vec<CommandTrace>,
) -> Vec<u64> {
    if TRACE {
        traces.push(CommandTrace::new(Some(index), candidate));
    }
    let valid = match candidate.target {
        Target::None => true,
        Target::Unit(tag) => tag != 0,
        Target::Point { x, y } => x.is_finite() && y.is_finite(),
    };
    let valid_ability = candidate.ability != 0 && candidate.ability <= i32::MAX as u32;
    if !valid || !valid_ability {
        if TRACE {
            if !valid {
                traces[index].omit(None, OmissionReason::InvalidTarget);
            }
            if !valid_ability {
                traces[index].omit(None, OmissionReason::InvalidAbility);
            }
        }
        return Vec::new();
    }
    if TRACE && candidate.tags.is_empty() {
        traces[index].omit(None, OmissionReason::EmptySelection);
    }
    let mut seen = HashSet::with_capacity(candidate.tags.len());
    let tags: Vec<_> = candidate
        .tags
        .iter()
        .copied()
        .filter(|&tag| {
            let reason = if tag == 0 {
                OmissionReason::InvalidTag
            } else if !controlled.contains(&tag) {
                OmissionReason::UncontrolledTag
            } else if !seen.insert(tag) {
                OmissionReason::DuplicateTag
            } else {
                return true;
            };
            if TRACE {
                traces[index].omit(Some(tag), reason);
            }
            false
        })
        .collect();
    if TRACE {
        traces[index].eligible_tags.clone_from(&tags);
    }
    tags
}

impl Usage {
    fn fits(self, events: u32) -> bool {
        self.events >= events && self.effective_events > 0
    }
}

impl Batch {
    fn emit(&mut self, rank: Rank, candidate: &Candidate, tags: Vec<u64>, room: &mut Usage) {
        self.actions.push(Action::UnitCommand {
            ability: candidate.ability,
            target: candidate.target,
            tags,
            queue: candidate.intent == Intent::Queue,
        });
        self.origins.push(Some(Origin {
            candidate: rank.index,
            source: candidate.source,
        }));
        if candidate.intent.metered() {
            room.events -= rank.events;
            room.effective_events -= 1;
            self.spent.events += rank.events;
            self.spent.effective_events += 1;
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Rank {
    index: usize,
    value: u64,
    events: u32,
}

impl Ord for Rank {
    fn cmp(&self, other: &Self) -> Ordering {
        (u128::from(self.value) * u128::from(other.events))
            .cmp(&(u128::from(other.value) * u128::from(self.events)))
            .then_with(|| other.index.cmp(&self.index))
            .then_with(|| self.value.cmp(&other.value))
            .then_with(|| self.events.cmp(&other.events))
    }
}

impl PartialOrd for Rank {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

#[derive(Default)]
struct Queue {
    items: Vec<QueueItem>,
    tail: HashMap<(u32, u64), usize>,
    ready: BinaryHeap<(Rank, usize)>,
}

struct QueueItem {
    rank: Rank,
    tags: Vec<u64>,
    successors: Vec<usize>,
    pending: usize,
}

impl Queue {
    fn add(&mut self, rank: Rank, source: u32, tags: Vec<u64>) {
        let index = self.items.len();
        let mut pending = 0;
        for &tag in &tags {
            if let Some(previous) = self.tail.insert((source, tag), index) {
                self.items[previous].successors.push(index);
                pending += 1;
            }
        }
        if pending == 0 {
            self.ready.push((rank, index));
        }
        self.items.push(QueueItem {
            rank,
            tags,
            successors: Vec::new(),
            pending,
        });
    }

    fn next(&mut self) -> Option<(Rank, Vec<u64>)> {
        let (rank, index) = self.ready.pop()?;
        let successors = std::mem::take(&mut self.items[index].successors);
        for next in successors {
            let item = &mut self.items[next];
            item.pending -= 1;
            if item.pending == 0 {
                self.ready.push((item.rank, next));
            }
        }
        Some((rank, std::mem::take(&mut self.items[index].tags)))
    }
}
