//! Fill remaining army demand after a named opening. Training selects one
//! real roster. SC2 determines which of its orders are currently legal.
use super::*;
use mothman::books::{Playbook, StepKind, symbols};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Default)]
pub(super) struct Goals {
    remaining: BTreeMap<String, u32>,
    /// Cumulative unique Hellion/Hellbat unit tags seen during the opening continuation
    /// plus accepted `595` TrainHellion orders so early Hellion casualties or Reactor
    /// double-queueing never overshoot the 6-Hellion TvZ cap (#688/#693).
    seen_hellions: BTreeSet<u64>,
    accepted_hellion_orders: u32,
}

impl Goals {
    pub(super) fn new(book: Option<&Playbook>) -> Self {
        let Some(book) = book else {
            return Self::default();
        };
        let mut goals: BTreeMap<String, BTreeMap<String, u32>> =
            serde_json::from_str(include_str!("../../books/continuations.json"))
                .expect("embedded opening continuations");
        Self {
            remaining: goals.remove(&book.id).unwrap_or_default(),
            seen_hellions: BTreeSet::new(),
            accepted_hellion_orders: 0,
        }
    }

    pub(super) fn note_hellion_order(&mut self, count: u32) {
        self.accepted_hellion_orders = self.accepted_hellion_orders.saturating_add(count);
    }

    pub(super) fn stop(&mut self) {
        self.remaining.clear();
    }

    // Complete each goal once. A later casualty is a new decision.
    fn outstanding(&mut self, world: &World) -> Vec<(u32, &str)> {
        let mut counts = BTreeMap::new();
        for unit in world.allies.values() {
            if unit.health > 0.
                && unit.progress >= 1.
                && !unit.hallucination
                && !world.dead_units.contains(&unit.tag)
                && let Some(name) = symbols::unit(unit.kind)
            {
                let name = match name {
                    "orbital-command-flying" => "orbital-command",
                    "hellbat" => "hellion",
                    _ => mothman::books::observation::unit_symbol(name),
                };
                if name == "hellion" {
                    self.seen_hellions.insert(unit.tag);
                }
                *counts.entry(name).or_insert(0u32) += 1;
            }
        }
        let cumulative_hellions = (self.seen_hellions.len() as u32)
            .max(self.accepted_hellion_orders)
            .max(counts.get("hellion").copied().unwrap_or_default());
        if cumulative_hellions > 0 {
            counts.insert("hellion", cumulative_hellions);
        }
        self.remaining
            .retain(|name, goal| counts.get(name.as_str()).copied().unwrap_or_default() < *goal);
        let mut needs: Vec<_> = self
            .remaining
            .iter()
            .map(|(name, goal)| {
                (
                    counts.get(name.as_str()).copied().unwrap_or_default(),
                    name.as_str(),
                    *goal,
                )
            })
            .collect();
        // Start missing types before adding more of an existing type.
        needs.sort_by(|a, b| (a.0 * b.2).cmp(&(b.0 * a.2)));
        needs
            .into_iter()
            .map(|(_, name, goal)| (goal, name))
            .collect()
    }

    pub(super) fn prepare(
        &mut self,
        frame: &mut Frame,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
    ) -> Result<(), Box<dyn Error>> {
        if self.remaining.is_empty() || frame.shelter || frame.worker_raid || frame.threatened {
            return Ok(());
        }
        let needs: Vec<(u32, String)> = self
            .outstanding(world)
            .into_iter()
            .map(|(goal, name)| (goal, name.to_owned()))
            .collect();
        frame.orbital_goal = needs
            .iter()
            .find(|(_, name)| name == "orbital-command")
            .map(|(n, _)| *n);
        if needs.len() == usize::from(frame.orbital_goal.is_some()) {
            return Ok(());
        }
        let mut tags: Vec<_> = world
            .allies
            .values()
            .filter(|u| {
                u.tag != 0
                    && u.health > 0.
                    && u.progress >= 1.
                    && !u.flying
                    && !u.hallucination
                    && !world.dead_units.contains(&u.tag)
                    && u.orders.is_empty()
                    && (symbols::unit(u.kind) == Some("larva")
                        || data.units.get(&u.kind).is_some_and(|k| k.structure))
            })
            .map(|u| u.tag)
            .collect();
        tags.sort_unstable();
        // Get technology and attachment eligibility even while saving.
        // Warp cooldown and placement are checked by prepare_warps.
        let ready = game.available_abilities(&tags, true)?;
        for (goal, name) in needs {
            let (Some(kind), Some(ability)) = (symbols::kind(&name), symbols::command(&name))
            else {
                continue;
            };
            if !matches!(
                symbols::order_kind(ability),
                Some(StepKind::Train | StepKind::Addon)
            ) {
                continue;
            }
            let warp = symbols::warp_in_command(&name);
            let Some(&tag) = tags.iter().find(|t| {
                ready
                    .get(t)
                    .is_some_and(|a| a.contains(&ability) || warp.is_some_and(|w| a.contains(&w)))
            }) else {
                continue;
            };
            let producer = world.allies[&tag].kind;
            let producer = if symbols::unit(producer) == Some("warp-gate") {
                symbols::kind("gateway").expect("Gateway catalog entry")
            } else {
                producer
            };
            let Some(mut plan) =
                CombatProduction::observe_unit(world, data, kind, producer, frame.race)
            else {
                continue;
            };
            let hellion_capped = name == "hellion"
                && (self.seen_hellions.len() as u32)
                    .saturating_add(plan.pending_count())
                    .max(self.accepted_hellion_orders)
                    >= goal;
            if plan.ability() != ability
                || !plan.prerequisites_ready()
                || plan.completed_units() >= goal
                || plan.observed_pending()
                || hellion_capped
            {
                continue;
            }
            plan.retain_producers(|slot| {
                ready
                    .get(&slot.producer.0)
                    .is_some_and(|a| a.contains(&ability))
            });
            if plan.addon_parent().is_some() {
                if plan.open_slots().next().is_none() {
                    continue;
                }
                let Some(legal) = mothman::local::building::available_lab(game, world, plan)?
                else {
                    continue;
                };
                plan = legal;
            }
            frame.continuation.push(plan);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::Unit;

    #[test]
    fn model_only_uses_named_openings_and_valid_recipes() {
        let models: BTreeMap<String, BTreeMap<String, u32>> =
            serde_json::from_str(include_str!("../../books/continuations.json")).unwrap();
        assert!(Goals::new(None).remaining.is_empty());
        for (id, goals) in models {
            let book = mothman::books::catalog().lookup(&id).unwrap();
            assert_eq!(Goals::new(Some(book)).remaining, goals);
            for (name, count) in goals {
                assert!(count > 0 && symbols::kind(&name).is_some());
                let ability = symbols::command(&name).unwrap();
                assert!(
                    name == "orbital-command"
                        || matches!(
                            symbols::order_kind(ability),
                            Some(StepKind::Train | StepKind::Addon)
                        )
                );
            }
        }
    }

    #[test]
    fn prioritize_missing_types_and_do_not_replace_completed_goals() {
        let mut goals = Goals {
            remaining: BTreeMap::from([
                ("hellion".to_string(), 2),
                ("siege-tank".to_string(), 1),
                ("banshee".to_string(), 1),
            ]),
            ..Goals::default()
        };
        let mut world = World::default();
        for (tag, kind) in [(1, 484), (2, 32), (3, 55), (4, 55)] {
            world.allies.insert(
                tag,
                Unit {
                    tag,
                    kind,
                    health: 10.,
                    progress: 1.,
                    hallucination: tag == 3,
                    ..Default::default()
                },
            );
        }
        world.dead_units.push(4);
        assert_eq!(
            goals.outstanding(&world),
            vec![(1, "banshee"), (2, "hellion")]
        );
        world.allies.clear();
        assert_eq!(goals.outstanding(&world).len(), 2);
        goals.stop();
        assert!(goals.outstanding(&world).is_empty());
    }

    #[test]
    fn w24_hellion_continuation_caps_at_six_cumulative_despite_casualties() {
        let book = mothman::books::catalog()
            .lookup("TvZ-REAPER-FE-111-BIO-TANK")
            .expect("TvZ book");
        let mut goals = Goals::new(Some(book));
        let mk_hel = |tag: u64| Unit {
            tag,
            kind: 53,
            health: 90.0,
            progress: 1.0,
            ..Unit::default()
        };
        let mut world = World::default();
        // 4 opening Hellions spawn; 2 then die before #5 and #6 spawn.
        for t in 1..=4 {
            world.allies.insert(t, mk_hel(t));
        }
        assert!(
            goals
                .outstanding(&world)
                .iter()
                .any(|&(_, n)| n == "hellion"),
            "with 4 cumulative Hellions, goal=6 stays active"
        );
        world.allies.remove(&1);
        world.allies.remove(&2);
        world.allies.insert(5, mk_hel(5));
        world.allies.insert(6, mk_hel(6));
        // Only 4 live, but 6 unique tags seen -> "hellion" continuation must retire cleanly!
        assert!(
            !goals
                .outstanding(&world)
                .iter()
                .any(|&(_, n)| n == "hellion"),
            "after 6 cumulative Hellions (4 live + 2 dead), continuation must stop queuing #7/#8/#9"
        );

        // Accepted Reactor double-queue orders also retire the goal before units even spawn.
        let mut goals2 = Goals::new(Some(book));
        goals2.note_hellion_order(6);
        assert!(
            !goals2
                .outstanding(&World::default())
                .iter()
                .any(|&(_, n)| n == "hellion"),
            "6 accepted 595 orders must cap Hellion continuation immediately"
        );
    }
}
