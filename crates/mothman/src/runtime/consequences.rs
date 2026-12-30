//! Compare projected harm from continuing a route with each proposed change.
//! Revenue, combat and construction keep their usual priorities on safe routes.
use super::*;
use crate::defense::{MOVE, exposure::Warning};
use crate::perception::worker;

const EVACUATION: u32 = u32::MAX - 1;

/// Approximate replacement resources at risk per remaining response loop.
/// This is a scheduling estimate, not a probability of death.
fn avoided_loss(tag: u64, world: &World, data: &UnitData, warning: &Warning) -> u64 {
    let unit = &world.allies[&tag];
    let cost = data
        .units
        .get(&unit.kind)
        .map_or(1, |k| u64::from(k.mineral_cost) + u64::from(k.vespene_cost));
    cost.max(1)
        .div_ceil(1 + u64::from(warning.slack(world, unit, data)))
}

fn conflicts(
    warning: &Warning,
    world: &World,
    unit: &crate::world::Unit,
    command: &Candidate,
) -> bool {
    if warning.unsafe_target(world, unit, command.target)
        || (command.target == Target::None && warning.needs_escape(world, unit))
    {
        return true;
    }
    // Preserve deliberate mineral walks out of danger. A routine gather
    // commits the worker to a return journey as well.
    command.intent != Intent::Escape
        && ((command.ability != MOVE && warning.exposed(unit))
            || warning.unsafe_return(world, unit, command.target))
}

pub(super) fn apply<const TRACE: bool>(
    input: &FrameInput<'_>,
    controlled: &HashSet<u64>,
    warning: &Warning,
    primary: &HashMap<u64, Primary>,
    candidates: &mut Vec<Candidate>,
    prefiltered: &mut Vec<CommandTrace>,
) {
    if !warning.active() {
        return;
    }
    let FrameInput {
        world, data, map, ..
    } = *input;
    let mut broken = HashSet::new();
    for (index, command) in candidates.iter_mut().enumerate() {
        let original = TRACE.then(|| command.tags.clone());
        let mut removed = Vec::new();
        let mut tags = std::mem::take(&mut command.tags);
        tags.retain(|tag| {
            let unit = &world.allies[tag];
            if !worker(unit) {
                return true;
            }
            // A queued continuation cannot bypass its rejected predecessor.
            let key = (command.source, *tag);
            let blocked = (command.intent == Intent::Queue && broken.contains(&key))
                || conflicts(warning, world, unit, command);
            if blocked {
                broken.insert(key);
                if TRACE {
                    removed.push(*tag);
                }
            }
            !blocked
        });
        command.tags = tags;
        if TRACE && !removed.is_empty() {
            let row = if let Some(row) = prefiltered.iter_mut().find(|r| r.candidate == Some(index))
            {
                row
            } else {
                let mut row = CommandTrace::new(Some(index), command);
                if let Some(tags) = original {
                    row.proposed_tags = tags;
                }
                let pos = prefiltered.len();
                prefiltered.push(row);
                &mut prefiltered[pos]
            };
            row.omissions
                .extend(removed.into_iter().map(|tag| TagOmission {
                    tag: Some(tag),
                    reason: OmissionReason::PredictedExposure,
                }));
        }
    }
    // Allow more time for accepted moves to appear when there is ample time to retry.
    // A failed dispatch or a new threat on the chosen route needs immediate replanning.
    let pending = |tag: &u64| {
        primary.get(tag).is_some_and(|order| {
            order.source == EVACUATION
                && order.ability == MOVE
                && world.tick.saturating_sub(order.tick)
                    < (warning.slack(world, &world.allies[tag], data) / 2).clamp(16, 48)
                && warning.advancing(&world.allies[tag], order.target)
                && !world.action_errors.iter().any(|err| {
                    err.unit_tag == Some(*tag)
                        && err.ability == Some(u64::from(MOVE))
                        && err.result.is_some_and(|r| r.0 > ActionResult::SUCCESS.0)
                })
        })
    };
    let eligible = controlled
        .iter()
        .filter(|tag| !pending(tag))
        .copied()
        .collect();
    for movement in warning.worker_orders(world, data, map, &eligible) {
        let (x, y) = movement.point;
        let value = movement
            .tags
            .iter()
            .map(|tag| avoided_loss(*tag, world, data, warning))
            .sum();
        candidates.push(Candidate {
            source: EVACUATION,
            intent: Intent::Escape,
            tags: movement.tags,
            target: Target::Point { x, y },
            ability: MOVE,
            value,
            events: NonZeroU32::MIN,
        });
    }
}
