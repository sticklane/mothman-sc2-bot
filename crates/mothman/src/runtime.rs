//! Connect assigned defenses and external proposals to the SC2 command scheduler.

mod consequences;
mod recall;
mod targeting;
use crate::actions::{Action, ActionAck, ActionCodecError, ActionResult, Target};
use crate::arbitration::{Decision, Intent};
use crate::defense;
use crate::scheduler::{
    Batch, Candidate, Caps, CommandTrace, OmissionReason, ScheduleError, Scheduler, TagOmission,
};
use crate::tactics::recovering;
use crate::world::{MapInfo, UnitData, World};
use std::collections::{HashMap, HashSet};
use std::fmt;
use std::num::NonZeroU32;

#[derive(Debug, Clone)]
pub struct Group {
    pub id: u32,
    pub value: u64,
    pub tags: Vec<u64>,
}

pub struct FrameInput<'a> {
    pub world: &'a World,
    pub data: &'a UnitData,
    pub map: &'a MapInfo,
    pub groups: &'a [Group],
    pub external: &'a [Candidate],
    pub camera: Option<(f32, f32, f32)>,
    /// Use this ID to encode the returned batch. IDs for sent batches increase within a match.
    pub request_id: u32,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Primary {
    pub tick: u32,
    pub source: u32,
    pub ability: u32,
    pub target: Target,
}

#[derive(Debug)]
pub enum RuntimeError {
    Schedule(ScheduleError),
    Acknowledgement(ActionCodecError),
    DuplicateGroup(u32),
    OverlappingGroups { tag: u64, first: u32, second: u32 },
    AwaitingAcknowledgement(u32),
    NoPendingRequest,
    NonIncreasingRequestId { previous: u32, request_id: u32 },
}

impl fmt::Display for RuntimeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Schedule(error) => error.fmt(f),
            Self::Acknowledgement(error) => error.fmt(f),
            Self::DuplicateGroup(id) => write!(f, "duplicate defense group ID {id}"),
            Self::OverlappingGroups { tag, first, second } => {
                write!(
                    f,
                    "unit {tag} is assigned to defense groups {first} and {second}"
                )
            }
            Self::AwaitingAcknowledgement(id) => {
                write!(f, "SC2 action request {id} is still pending")
            }
            Self::NoPendingRequest => f.write_str("there is no pending SC2 action request"),
            Self::NonIncreasingRequestId {
                previous,
                request_id,
            } => {
                write!(
                    f,
                    "SC2 action request ID {request_id} must follow {previous}"
                )
            }
        }
    }
}

impl std::error::Error for RuntimeError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Schedule(error) => Some(error),
            Self::Acknowledgement(error) => Some(error),
            _ => None,
        }
    }
}

pub struct Runtime {
    tactical: defense::Memory,
    exposure: defense::exposure::Warning,
    recall: recall::Transit,
    targeting: targeting::Restrictions,
    scheduler: Scheduler,
    pending: Option<Pending>,
    last_request_id: Option<u32>,
    primary: HashMap<u64, Primary>,
    // SC2 may insert an attack before the original point order. Track actual
    // accepted appends separately so an acquisition never looks like our queue.
    queued: HashSet<u64>,
    attempts: HashMap<u64, HashMap<u32, Attempts>>,
}

// Multiple dispatches can identify a site without identifying a command.
// Bound the ambiguity window so a past Pad #1 failure never permanently poisons
// `common_point` to `None` when the same worker later attempts Pad #2 (#701).
const ATTEMPT_AMBIGUITY_WINDOW: u32 = 64;

struct Attempts {
    only_tick: Option<u32>,
    last_tick: u32,
    common_point: Option<(f32, f32)>,
}

struct Pending {
    id: u32,
    commands: Vec<Option<PendingCommand>>,
}

struct PendingCommand {
    tags: Vec<u64>,
    primary: Primary,
    decision: Decision,
    intent: Intent,
}

impl Runtime {
    pub fn new(caps: Caps) -> Result<Self, RuntimeError> {
        Ok(Self {
            tactical: Default::default(),
            exposure: Default::default(),
            recall: recall::Transit::default(),
            targeting: Default::default(),
            scheduler: Scheduler::new(caps).map_err(RuntimeError::Schedule)?,
            pending: None,
            last_request_id: None,
            primary: HashMap::new(),
            queued: HashSet::new(),
            attempts: HashMap::new(),
        })
    }

    /// Compare consecutive player observations before assigning direct attacks.
    pub fn observe_transitions(&mut self, previous: &World, now: &World) {
        self.targeting.transitions(previous, now);
    }

    pub fn configure_pro_policy(
        &mut self,
        config: defense::pro_policy::ProPolicyConfig,
    ) -> Result<(), String> {
        self.tactical.configure_pro_policy(config)
    }

    pub fn set_pro_known_enemy_race(&mut self, race: Option<usize>) {
        self.tactical.set_pro_known_enemy_race(race);
    }

    pub fn has_pro_worker_policy(&self) -> bool {
        self.tactical.has_pro_worker_policy()
    }

    pub fn pro_weights_sha256(&self) -> Option<&str> {
        self.tactical.pro_weights_sha256()
    }

    pub fn plan_pro_workers(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
    ) -> Vec<defense::Proposal> {
        self.tactical.plan_pro_workers(world, data, map)
    }

    pub fn plan_pro_worker_rush_and_repair(
        &self,
        world: &World,
        data: &UnitData,
        map: &MapInfo,
        claimed: &std::collections::BTreeSet<u64>,
    ) -> Vec<defense::Proposal> {
        self.tactical
            .plan_pro_worker_rush_and_repair(world, data, map, claimed)
    }

    pub fn recall_ready(&self, tick: u32) -> bool {
        self.recall.ready(tick)
    }

    /// Schedule one observation. Only live, controlled tags can be selected.
    /// External sources can supplement their own group or act on unassigned tags.
    pub fn step(&mut self, input: FrameInput<'_>) -> Result<Batch, RuntimeError> {
        self.step_inner::<false>(input, &[]).map(|(batch, _)| batch)
    }

    /// Apply the operation's local directives without collecting traces.
    pub fn step_with_directives(
        &mut self,
        input: FrameInput<'_>,
        directives: &[(u32, defense::Directive)],
    ) -> Result<Batch, RuntimeError> {
        Ok(self.step_inner::<false>(input, directives)?.0)
    }

    /// Schedule the same batch as step and report each proposal's dispatch
    /// outcome. This excludes SC2 acknowledgements and deferred errors.
    pub fn step_traced(
        &mut self,
        input: FrameInput<'_>,
    ) -> Result<(Batch, Vec<CommandTrace>), RuntimeError> {
        self.step_inner::<true>(input, &[])
    }

    /// The operation assigns specific groups a local response for
    /// this observation only. Other groups keep their existing assignments.
    pub fn step_traced_with_directives(
        &mut self,
        input: FrameInput<'_>,
        directives: &[(u32, defense::Directive)],
    ) -> Result<(Batch, Vec<CommandTrace>), RuntimeError> {
        self.step_inner::<true>(input, directives)
    }

    fn step_inner<const TRACE: bool>(
        &mut self,
        input: FrameInput<'_>,
        directives: &[(u32, defense::Directive)],
    ) -> Result<(Batch, Vec<CommandTrace>), RuntimeError> {
        if let Some(pending) = &self.pending {
            return Err(RuntimeError::AwaitingAcknowledgement(pending.id));
        }
        let FrameInput {
            world,
            data,
            map,
            groups: _,
            external: _,
            camera,
            request_id,
        } = input;
        if let Some(previous) = self.last_request_id
            && request_id <= previous
        {
            return Err(RuntimeError::NonIncreasingRequestId {
                previous,
                request_id,
            });
        }
        let dead: HashSet<_> = world.dead_units.iter().copied().collect();
        self.recall.observe(world, data);
        self.targeting.observe(world);
        self.tactical.observe(
            world,
            directives
                .iter()
                .any(|(_, d)| *d == defense::Directive::InterceptBanelings),
        );
        let controlled: HashSet<_> = world
            .allies
            .iter()
            .filter(|(tag, unit)| {
                **tag != 0
                    && **tag == unit.tag
                    && unit.health > 0.0
                    && !dead.contains(tag)
                    && !unit.lifted()
                    && !self.recall.holds(unit.tag)
            })
            .map(|(&tag, _)| tag)
            .collect();
        let mut prefiltered = Vec::new();
        let mut candidates =
            proposals::<TRACE>(&input, self, directives, &controlled, &mut prefiltered)?;
        self.exposure.update(world);
        consequences::apply::<TRACE>(
            &input,
            &controlled,
            &self.exposure,
            &self.primary,
            &mut candidates,
            &mut prefiltered,
        );
        let recovering_tags = candidates
            .iter()
            .filter(|candidate| candidate.intent.protects_recovery())
            .flat_map(|candidate| candidate.tags.iter().copied())
            .collect::<HashSet<_>>()
            .into_iter()
            .filter(|tag| recovering(world, data, map, &world.allies[tag]))
            .collect();
        let (batch, mut traces) = if TRACE {
            self.scheduler.schedule_traced(
                world.tick,
                &candidates,
                &controlled,
                &recovering_tags,
                camera,
            )
        } else {
            self.scheduler
                .schedule(
                    world.tick,
                    &candidates,
                    &controlled,
                    &recovering_tags,
                    camera,
                )
                .map(|batch| (batch, Vec::new()))
        }
        .map_err(RuntimeError::Schedule)?;
        if TRACE {
            for mut row in prefiltered {
                if let Some(index) = row.candidate {
                    let trace = &mut traces[index];
                    if !row.proposed_tags.is_empty() {
                        trace
                            .omissions
                            .retain(|o| o.reason != OmissionReason::EmptySelection);
                    }
                    trace.proposed_tags = row.proposed_tags;
                    row.omissions.append(&mut trace.omissions);
                    trace.omissions = row.omissions;
                } else {
                    traces.push(row);
                }
            }
        }
        self.confirm_observed_primaries(world);
        self.reconcile(world);
        for &tag in &world.dead_units {
            self.primary.remove(&tag);
            self.attempts.remove(&tag);
            self.queued.remove(&tag);
        }
        for action in batch.actions() {
            if let Action::UnitCommand {
                ability,
                tags,
                target,
                ..
            } = action
            {
                let point = world.placement_point(*target);
                for &tag in tags {
                    self.attempts
                        .entry(tag)
                        .or_default()
                        .entry(*ability)
                        .and_modify(|history| {
                            if world.tick.saturating_sub(history.last_tick)
                                >= ATTEMPT_AMBIGUITY_WINDOW
                            {
                                history.only_tick = Some(world.tick);
                                history.common_point = point;
                            } else {
                                history.only_tick = None;
                                if history.common_point != point {
                                    history.common_point = None;
                                }
                            }
                            history.last_tick = world.tick;
                        })
                        .or_insert(Attempts {
                            only_tick: Some(world.tick),
                            last_tick: world.tick,
                            common_point: point,
                        });
                }
            }
        }
        if !batch.actions().is_empty() {
            let commands = batch
                .actions()
                .iter()
                .zip(batch.origins())
                .map(|(action, origin)| match (action, origin) {
                    (
                        Action::UnitCommand {
                            ability,
                            target,
                            tags,
                            queue,
                        },
                        Some(origin),
                    ) => Some(PendingCommand {
                        tags: tags.clone(),
                        primary: Primary {
                            tick: world.tick,
                            source: origin.source,
                            ability: *ability,
                            target: *target,
                        },
                        decision: if *queue {
                            Decision::Append
                        } else {
                            Decision::Issue
                        },
                        intent: candidates[origin.candidate].intent,
                    }),
                    _ => None,
                })
                .collect();
            self.pending = Some(Pending {
                id: request_id,
                commands,
            });
            self.last_request_id = Some(request_id);
        }
        Ok((batch, traces))
    }

    /// Associate this reply with the batch before changing primary history.
    /// A malformed or unrelated response leaves the pending batch available for its real reply.
    pub fn acknowledge(&mut self, bytes: &[u8]) -> Result<ActionAck, RuntimeError> {
        let pending = self
            .pending
            .as_ref()
            .ok_or(RuntimeError::NoPendingRequest)?;
        let ack = ActionAck::decode(bytes, Some(pending.id), pending.commands.len())
            .map_err(RuntimeError::Acknowledgement)?;
        if let Some(pending) = self.pending.take() {
            for (command, result) in pending.commands.into_iter().zip(&ack.results) {
                let Some(PendingCommand {
                    tags,
                    primary,
                    decision,
                    intent,
                }) = command
                else {
                    continue;
                };
                self.targeting.record(primary, *result);
                if decision.replaces(result.accepted()) {
                    self.tactical
                        .blink
                        .accepted(primary.ability, primary.tick, intent, &tags);
                    #[cfg(feature = "pro-micro")]
                    self.tactical.micro.accepted(
                        primary.tick,
                        primary.ability,
                        primary.target,
                        &tags,
                    );
                    self.tactical.pro_policy.accepted(
                        primary.tick,
                        primary.ability,
                        primary.target,
                        intent,
                        &tags,
                    );
                    self.recall.accepted(primary);
                    for tag in tags {
                        self.queued.remove(&tag);
                        self.primary.insert(tag, primary);
                    }
                } else if decision == Decision::Append && result.accepted() {
                    self.queued.extend(tags);
                } else if !result.accepted() {
                    self.tactical.pro_policy.rejected(
                        primary.tick,
                        primary.ability,
                        result.0,
                        &tags,
                    );
                }
            }
        }
        Ok(ack)
    }

    /// Clear a lost or unsent dispatch without recording it as an accepted primary.
    pub fn abandon_pending(&mut self) -> Option<u32> {
        self.pending.take().map(|pending| pending.id)
    }

    pub fn last_primary(&self, tag: u64) -> Option<&Primary> {
        self.primary.get(&tag)
    }

    /// A delayed error carries no coordinates. Use a point only if every
    /// dispatch for this actor and ability targeted that same point.
    pub fn failed_site(
        &self,
        world: &World,
        error: &crate::actions::ActionError,
    ) -> Option<Primary> {
        let (primary, history) = self.failed_attempt(world, error)?;
        let (x, y) = history.common_point?;
        // Report the common center without rewriting the actual unit order.
        Some(Primary {
            target: Target::Point { x, y },
            ..primary
        })
    }

    fn failed_attempt(
        &self,
        world: &World,
        error: &crate::actions::ActionError,
    ) -> Option<(Primary, &Attempts)> {
        let tag = error.unit_tag?;
        let primary = self.primary.get(&tag)?;
        if error.result?.0 <= ActionResult::SUCCESS.0
            || error.ability? != u64::from(primary.ability)
            || world.tick <= primary.tick
        {
            return None;
        }
        let history = self.attempts.get(&tag)?.get(&primary.ability)?;
        let still_observed = world
            .allies
            .get(&tag)
            .and_then(|unit| unit.orders.first())
            .is_some_and(|order| {
                order.ability == primary.ability && order.to_target() == primary.target
            });
        (!still_observed).then_some((*primary, history))
    }

    /// Once SC2 explicitly displays our latest primary build order on `unit.orders`,
    /// any earlier build command on that worker has been replaced, so anchor `Attempts`
    /// cleanly to this observed site instead of keeping a stale `None` from an older pad (#701).
    fn confirm_observed_primaries(&mut self, world: &World) {
        for (&tag, primary) in &self.primary {
            let observed = world
                .allies
                .get(&tag)
                .and_then(|unit| unit.orders.first())
                .is_some_and(|order| {
                    order.ability == primary.ability && order.to_target() == primary.target
                });
            if observed && let Some(point) = world.placement_point(primary.target) {
                self.attempts.entry(tag).or_default().insert(
                    primary.ability,
                    Attempts {
                        only_tick: Some(primary.tick),
                        last_tick: world.tick,
                        common_point: Some(point),
                    },
                );
            }
        }
    }

    fn reconcile(&mut self, world: &World) {
        for error in &world.action_errors {
            if let Some(tag) = error.unit_tag
                && let Some((primary,history))=self.failed_attempt(world,error)
                // Only a unique command can safely be removed.
                && history.only_tick==Some(primary.tick)
            {
                self.primary.remove(&tag);
            }
        }
    }
}

fn proposals<const TRACE: bool>(
    input: &FrameInput<'_>,
    runtime: &Runtime,
    directives: &[(u32, defense::Directive)],
    controlled: &HashSet<u64>,
    prefiltered: &mut Vec<CommandTrace>,
) -> Result<Vec<Candidate>, RuntimeError> {
    let FrameInput {
        world,
        data,
        map,
        groups,
        external,
        ..
    } = *input;
    let frame = crate::perception::FramePerception::new(world);
    let mut owners = HashMap::new();
    let mut group_ids = HashSet::new();
    let mut candidates = Vec::new();
    for group in groups {
        if !group_ids.insert(group.id) {
            return Err(RuntimeError::DuplicateGroup(group.id));
        }
        let mut tags = Vec::new();
        for &tag in group.tags.iter().filter(|tag| controlled.contains(tag)) {
            match owners.insert(tag, group.id) {
                Some(first) if first != group.id => {
                    return Err(RuntimeError::OverlappingGroups {
                        tag,
                        first,
                        second: group.id,
                    });
                }
                None => tags.push(tag),
                _ => {}
            }
        }
        if tags.is_empty() {
            continue;
        }
        candidates.extend(
            defense::plan_orders(
                &frame,
                Some(&runtime.queued),
                Some(&runtime.tactical),
                data,
                map,
                &tags,
                directives
                    .iter()
                    .find(|(id, _)| *id == group.id)
                    .map(|(_, d)| *d)
                    .unwrap_or_default(),
            )
            .into_iter()
            .map(|proposal| {
                let target = proposal.order.to_target();
                Candidate {
                    source: group.id,
                    intent: proposal.intent,
                    ability: proposal.order.ability,
                    tags: proposal.tags,
                    target,
                    value: group.value,
                    events: NonZeroU32::MIN,
                }
            }),
        );
    }
    // Group proposals already have valid owners. Recheck them alongside
    // external orders only while a target restriction is active.
    let targeting = &runtime.targeting;
    let recheck = if targeting.is_empty() {
        Vec::new()
    } else {
        std::mem::take(&mut candidates)
    };
    for proposal in recheck.iter().chain(external) {
        let fogged_attack = matches!((proposal.ability,proposal.target),(23|3674,Target::Unit(tag))
            if world.enemies.get(&tag).is_some_and(|enemy|!crate::perception::enemy_visible(world,enemy)));
        let required = targeting.requires(proposal);
        let valid = |tag| {
            !fogged_attack && required.is_none_or(|air| targeting::can_hit(world, data, tag, air))
        };
        let tags: Vec<_> = proposal
            .tags
            .iter()
            .copied()
            .filter(|tag| {
                valid(*tag)
                    && controlled.contains(tag)
                    && owners.get(tag).is_none_or(|&id| id == proposal.source)
            })
            .collect();
        if TRACE && (tags.len() != proposal.tags.len() || tags.is_empty()) {
            let index = (!tags.is_empty()).then_some(candidates.len());
            let mut row = CommandTrace::new(index, proposal);
            if proposal.tags.is_empty() {
                row.omissions.push(TagOmission {
                    tag: None,
                    reason: OmissionReason::EmptySelection,
                });
            }
            for &tag in &proposal.tags {
                if let Some(reason) = if tag == 0 {
                    Some(OmissionReason::InvalidTag)
                } else if !controlled.contains(&tag) {
                    Some(OmissionReason::UncontrolledTag)
                } else if let Some(&owner) =
                    owners.get(&tag).filter(|&&owner| owner != proposal.source)
                {
                    Some(OmissionReason::AssignedToGroup { owner })
                } else if !valid(tag) {
                    Some(OmissionReason::InvalidTarget)
                } else {
                    None
                } {
                    row.omissions.push(TagOmission {
                        tag: Some(tag),
                        reason,
                    });
                }
            }
            prefiltered.push(row);
        }
        if !tags.is_empty() {
            candidates.push(Candidate {
                tags,
                ..proposal.clone()
            });
        }
    }
    // A group sent to one front can otherwise receive individual approach
    // moves toward another. Keep escapes and ready shots under tactical control.
    let relief: HashMap<_, _> = candidates
        .iter()
        .filter(|c| c.intent == Intent::Reinforce)
        .flat_map(|c| c.tags.iter().map(|&tag| ((c.source, tag), c.target)))
        .collect();
    if !relief.is_empty() {
        for c in &mut candidates {
            if c.intent == Intent::Routine
                && c.ability == defense::MOVE
                && let Target::Point { x, y } = c.target
            {
                c.tags.retain(|&tag| {
                    let Some(&Target::Point { x: gx, y: gy }) = relief.get(&(c.source, tag)) else {
                        return true;
                    };
                    let u = &world.allies[&tag];
                    (x - gx).hypot(y - gy) < (u.x - gx).hypot(u.y - gy)
                });
            }
        }
        candidates.retain(|c| !c.tags.is_empty());
    }
    Ok(candidates)
}

#[cfg(test)]
mod action_errors_tests;
