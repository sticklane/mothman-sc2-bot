//! Orders accepted by SC2 that are still missing from the observed book counts.

use std::collections::BTreeSet;

use crate::actions::{ActionResult, Target};
use crate::world::{Order, Unit, World};

use super::observation::{add_on_family, cocoon_target, structure_symbol, unit_symbol};
use super::symbols;
use super::transitions::{BookWorld, CommittedOrder};
use super::{Step, StepKind};

#[derive(Debug)]
struct Receipt {
    actor: u64,
    ability: u32,
    target: Target,
    step: &'static Step,
    tick: u32,
    prior_orders: Vec<Order>,
    known_products: BTreeSet<u64>,
    site: Option<(f32, f32)>,
    origin: Option<(f32, f32)>,
}

#[derive(Debug, Default)]
pub struct Receipts {
    outstanding: Vec<Receipt>,
}

impl Receipts {
    /// Track a nonqueued command only after its immediate ActionResult succeeds.
    pub fn accepted(
        &mut self,
        world: &World,
        actor: u64,
        ability: u32,
        target: Target,
        step: &'static Step,
    ) {
        self.replaced(actor);
        let producer = world.allies.get(&actor);
        let site = match target {
            Target::Point { x, y } => Some((x, y)),
            Target::Unit(tag) => world
                .neutral
                .get(&tag)
                .or_else(|| world.allies.get(&tag))
                .map(|unit| (unit.x, unit.y)),
            Target::None if step.kind == StepKind::Addon => {
                producer.map(|unit| (unit.x + 2.5, unit.y - 0.5))
            }
            Target::None => None,
        };
        let mut receipt = Receipt {
            actor,
            ability,
            target,
            step,
            tick: world.tick,
            prior_orders: producer.map_or_else(Vec::new, |unit| unit.orders.clone()),
            known_products: BTreeSet::new(),
            site,
            origin: producer.map(|unit| (unit.x, unit.y)),
        };
        // Reissuing an observed nonqueued command does not add a second batch.
        if receipt
            .prior_orders
            .iter()
            .any(|order| receipt.matches_order(order))
        {
            return;
        }
        receipt.known_products = world
            .allies
            .iter()
            .filter(|&(_, unit)| receipt.matches_product(unit))
            .map(|(&tag, _)| tag)
            .collect();
        self.outstanding.push(receipt);
    }

    pub fn replaced(&mut self, actor: u64) {
        self.outstanding.retain(|receipt| receipt.actor != actor);
    }

    pub fn reconcile(&mut self, world: &World) {
        let mut claimed = BTreeSet::new();
        self.outstanding.retain_mut(|receipt| {
            if world.tick <= receipt.tick {
                return world.tick == receipt.tick;
            }

            let producer = world.allies.get(&receipt.actor);
            let orders: &[Order] = producer.map_or(&[], |unit| unit.orders.as_slice());
            let acknowledged = orders.iter().any(|order| receipt.matches_order(order));
            let researched = receipt.step.kind == StepKind::Research
                && world
                    .upgrades
                    .iter()
                    .any(|&id| symbols::upgrade(id) == Some(receipt.step.target_sym.as_str()));
            let rejected = world.action_errors.iter().any(|error| {
                error.unit_tag == Some(receipt.actor)
                    && error.ability == Some(u64::from(receipt.ability))
                    && error
                        .result
                        .is_some_and(|result| result.0 > ActionResult::SUCCESS.0)
            });
            let dead = world.dead_units.contains(&receipt.actor) || producer.is_none();
            let replacement = orders.first().is_some_and(|order| {
                !receipt.matches_order(order) && !receipt.prior_orders.contains(order)
            });
            let mut products = world
                .allies
                .iter()
                .filter(|&(&tag, unit)| {
                    !world.dead_units.contains(&tag)
                        && !receipt.known_products.contains(&tag)
                        && receipt.matches_product(unit)
                })
                .map(|(&tag, _)| tag)
                .filter(|&tag| !claimed.contains(&tag))
                .collect::<Vec<_>>();
            products.sort_unstable_by_key(|&tag| (tag != receipt.actor, tag));

            if acknowledged || researched || (!rejected && !products.is_empty()) {
                claimed.extend(
                    products
                        .into_iter()
                        .take(receipt.step.tech.spawn_count.max(1) as usize),
                );
                return false;
            }
            if rejected || dead || replacement {
                return false;
            }

            receipt.known_products.extend(claimed.iter().copied());
            true
        });
    }

    pub fn projected(&self, base: &BookWorld) -> BookWorld {
        let commits: Vec<_> = self
            .outstanding
            .iter()
            .map(|receipt| CommittedOrder {
                step: receipt.step,
                batches: 1,
            })
            .collect();
        base.with_commits(&commits)
    }

    pub fn len(&self) -> usize {
        self.outstanding.len()
    }

    pub fn is_empty(&self) -> bool {
        self.outstanding.is_empty()
    }
}

impl Receipt {
    fn matches_order(&self, order: &Order) -> bool {
        let kind = match self.step.kind {
            StepKind::Expand => StepKind::Build,
            kind => kind,
        };
        (order.ability == self.ability
            || symbols::order_kind(order.ability) == Some(kind)
                && symbols::ability(order.ability) == Some(self.step.target_sym.as_str()))
            && match self.target {
                Target::None => order.target == 0 && order.point.is_none(),
                Target::Point { x, y } => order.point.is_some_and(|point| near((x, y), point)),
                Target::Unit(tag) => {
                    order.target == tag
                        || self
                            .site
                            .zip(order.point)
                            .is_some_and(|(site, point)| near(site, point))
                }
            }
    }

    fn matches_product(&self, unit: &Unit) -> bool {
        let target = self.step.target_sym.as_str();
        let matches_symbol = symbols::unit(unit.kind).is_some_and(|symbol| {
            structure_symbol(symbol) == target
                || unit_symbol(symbol) == target
                || self.step.kind == StepKind::Addon
                    && add_on_family(symbol) == add_on_family(target)
        });
        !unit.hallucination
            && (matches_symbol || cocoon_target(unit) == Some(target))
            && self.site.is_none_or(|site| near(site, (unit.x, unit.y)))
            && (self.step.kind != StepKind::Morph
                || unit.tag == self.actor
                || self.origin.is_some_and(|site| near(site, (unit.x, unit.y))))
    }
}

fn near((ax, ay): (f32, f32), (bx, by): (f32, f32)) -> bool {
    (ax - bx).powi(2) + (ay - by).powi(2) <= 0.75_f32.powi(2)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::actions::ActionError;
    use crate::books::catalog;

    fn step(target: &str) -> &'static Step {
        catalog()
            .books()
            .iter()
            .flat_map(|book| &book.steps)
            .find(|step| step.target_sym == target)
            .unwrap()
    }

    fn unit(tag: u64, kind: u32) -> Unit {
        Unit {
            tag,
            kind,
            ..Unit::default()
        }
    }

    #[test]
    fn raw_order_and_foundation_each_replace_projection() {
        let mut world = World::default();
        world.allies.insert(1, unit(1, 84));
        let mut receipts = Receipts::default();
        let pylon = step("pylon");
        let target = Target::Point { x: 4., y: 6. };
        receipts.accepted(&world, 1, 881, target, pylon);
        receipts.reconcile(&world);
        assert_eq!(
            receipts.projected(&BookWorld::default()).total_buildings["pylon"],
            1
        );
        world.tick = 1;
        world.allies.get_mut(&1).unwrap().orders.push(Order {
            ability: 881,
            point: Some((4., 6.)),
            ..Order::default()
        });
        receipts.reconcile(&world);
        assert!(receipts.is_empty());

        world.allies.get_mut(&1).unwrap().orders.clear();
        receipts.accepted(&world, 1, 881, target, pylon);
        world.tick = 2;
        world.allies.insert(
            2,
            Unit {
                x: 9.,
                y: 9.,
                ..unit(2, 60)
            },
        );
        receipts.reconcile(&world);
        assert_eq!(receipts.len(), 1);
        world.allies.insert(
            3,
            Unit {
                x: 4.,
                y: 6.,
                ..unit(3, 60)
            },
        );
        receipts.reconcile(&world);
        assert!(receipts.is_empty());
    }

    #[test]
    fn warp_in_projects_one_unit_until_its_foundation_is_visible() {
        let mut world = World::default();
        world.allies.insert(1, unit(1, 133));
        let mut receipts = Receipts::default();
        let target = Target::Point { x: 4., y: 6. };
        receipts.accepted(&world, 1, 1414, target, step("stalker"));
        assert_eq!(
            receipts.projected(&BookWorld::default()).produced_units["stalker"],
            1
        );
        world.tick += 1;
        world.allies.insert(
            2,
            Unit {
                x: 4.,
                y: 6.,
                progress: 0.2,
                ..unit(2, 74)
            },
        );
        receipts.reconcile(&world);
        assert!(receipts.is_empty());
    }

    #[test]
    fn one_product_acknowledges_one_receipt_across_observations() {
        let mut world = World::default();
        world.allies.insert(1, unit(1, 21));
        world.allies.insert(2, unit(2, 21));
        let mut receipts = Receipts::default();
        for actor in [1, 2] {
            receipts.accepted(&world, actor, 560, Target::None, step("marine"));
        }
        assert_eq!(
            receipts.projected(&BookWorld::default()).produced_units["marine"],
            2
        );
        world.tick = 1;
        world.allies.insert(3, unit(3, 48));
        receipts.reconcile(&world);
        assert_eq!(receipts.len(), 1);
        world.tick = 2;
        receipts.reconcile(&world);
        assert_eq!(receipts.len(), 1);
        world.allies.insert(4, unit(4, 48));
        receipts.reconcile(&world);
        assert!(receipts.is_empty());
    }

    #[test]
    fn research_replacement_rejection_and_death_clear_outstanding_receipts() {
        let mut world = World::default();
        world.allies.insert(1, unit(1, 89));
        let speed = step("metabolic-boost");
        let mut receipts = Receipts::default();

        receipts.accepted(&world, 1, 1253, Target::None, speed);
        world.tick += 1;
        world.upgrades.push(66);
        receipts.reconcile(&world);
        assert!(receipts.is_empty());
        world.upgrades.clear();

        receipts.accepted(&world, 1, 1253, Target::None, speed);
        world.tick += 1;
        world.action_errors.push(ActionError {
            unit_tag: Some(1),
            ability: Some(1253),
            result: Some(ActionResult(3)),
        });
        receipts.reconcile(&world);
        assert!(receipts.is_empty());
        world.action_errors.clear();

        receipts.accepted(&world, 1, 1253, Target::None, speed);
        world.tick += 1;
        world.allies.get_mut(&1).unwrap().orders.push(Order {
            ability: 4,
            ..Order::default()
        });
        receipts.reconcile(&world);
        assert!(receipts.is_empty());

        receipts.accepted(&world, 1, 1253, Target::None, speed);
        world.tick += 1;
        world.dead_units.push(1);
        receipts.reconcile(&world);
        assert!(receipts.is_empty());
    }
}
