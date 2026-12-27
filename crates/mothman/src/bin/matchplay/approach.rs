//! Position one worker for the standard opening while the first
//! supply building is unfunded. Only the production ledger can buy it.
use super::macro_plan::Frame;
use mothman::{
    actions::{Action, Target},
    arbitration::Intent,
    economy::{ProducerTag, SupplyTarget},
    local::{mining::Mining, production::FirstSupply},
    scheduler::Candidate,
    transport::game::LocalGame,
    world::{UnitData, World},
};
use std::{error::Error, num::NonZeroU32};

pub(super) const SOURCE: u32 = 21;
const MOVE: u32 = 16;

#[derive(Default)]
pub(super) struct Approach(Option<SupplyTarget>);

impl Approach {
    pub fn accepted(&mut self, action: &Action) {
        if let Action::UnitCommand {
            tags,
            ability: MOVE,
            target: Target::Point { x, y },
            queue: false,
        } = action
            && let [tag] = tags.as_slice()
        {
            self.0 = Some(SupplyTarget::Placement {
                builder: ProducerTag(*tag),
                x: *x,
                y: *y,
            });
        }
    }

    pub fn reclaim(&self, world: &World, supply: &mut mothman::economy::SupplyProduction) {
        if let Some(SupplyTarget::Placement { builder, x, y }) = self.0 {
            supply.resume_approach(world, builder, (x, y));
        }
    }

    pub fn walking(&self, world: &World) -> bool {
        let Some(SupplyTarget::Placement { builder, x, y }) = self.0 else {
            return false;
        };
        world.allies.get(&builder.0).is_some_and(|unit| {
            matches!(unit.orders.as_slice(), [o] if matches!(o.ability, MOVE | 3794)
                && o.point == Some((x,y)))
        })
    }

    pub fn prepare(
        &mut self,
        game: &mut LocalGame,
        world: &World,
        data: &UnitData,
        frame: &Frame,
        mining: &mut Mining,
        due: bool,
    ) -> Result<(Option<Candidate>, Option<SupplyTarget>), Box<dyn Error>> {
        mining.holds_builder = false;
        if !due {
            self.0 = None;
            return Ok((None, None));
        }
        let supply = &frame.supply;
        let funded =
            frame.opening_supply(world) == Some(true) && world.minerals >= supply.price().minerals;
        if let Some(SupplyTarget::Placement { builder, x, y }) = self.0 {
            let arrived = supply.producer_tags().any(|tag| tag == builder)
                && world
                    .allies
                    .get(&builder.0)
                    .is_some_and(|u| u.orders.is_empty() && (u.x - x).hypot(u.y - y) <= u.radius);
            if !funded {
                if arrived {
                    mining.builder = Some(builder.0);
                    mining.holds_builder = true;
                }
                return Ok((None, None));
            }
            // Replace our own move with the build as soon as funds arrive.
            // A changed builder or blocked site returns to the normal search.
            let approaching =
                supply.producer_tags().any(|tag| tag == builder) && self.walking(world);
            let prepared = self.0.take();
            if (arrived || approaching)
                && game.placements(supply.ability(), builder.0, &[(x, y)])?[0]
            {
                return Ok((None, prepared));
            }
        }
        if !funded
            && world.food_used < world.food_cap
            && let Some(SupplyTarget::Placement { builder, x, y }) =
                FirstSupply::new(frame.race, world.food_cap, supply)
                    .target(game, world, data, frame.race, supply)?
            && !world.allies[&builder.0]
                .buffs
                .iter()
                .any(|b| matches!(b, 271..=275))
        {
            return Ok((
                Some(Candidate {
                    source: SOURCE,
                    intent: Intent::Routine,
                    ability: MOVE,
                    tags: vec![builder.0],
                    target: Target::Point { x, y },
                    value: 1,
                    events: NonZeroU32::MIN,
                }),
                None,
            ));
        }
        Ok((None, None))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_retasked_worker_no_longer_claims_the_approach() {
        use mothman::world::{Order, Unit};
        let approach = Approach(Some(SupplyTarget::Placement {
            builder: ProducerTag(42),
            x: 8.,
            y: 9.,
        }));
        let mut world = World::default();
        let order = Order {
            ability: 3794,
            point: Some((8., 9.)),
            ..Default::default()
        };
        world.allies.insert(
            42,
            Unit {
                tag: 42,
                orders: vec![order.clone()],
                ..Default::default()
            },
        );
        assert!(approach.walking(&world));
        world.allies.get_mut(&42).unwrap().orders.push(order);
        assert!(!approach.walking(&world));
        let orders = &mut world.allies.get_mut(&42).unwrap().orders;
        orders.pop();
        orders[0].point = Some((8., 10.));
        assert!(!approach.walking(&world));
    }

    #[test]
    fn only_a_single_direct_builder_move_binds_the_site() {
        let mut approach = Approach::default();
        let action = |tags, queue| Action::UnitCommand {
            tags,
            ability: MOVE,
            target: Target::Point { x: 3., y: 6. },
            queue,
        };
        approach.accepted(&action(vec![42], true));
        approach.accepted(&action(vec![42, 43], false));
        assert_eq!(approach.0, None);
        approach.accepted(&action(vec![42], false));
        assert_eq!(
            approach.0,
            Some(SupplyTarget::Placement {
                builder: ProducerTag(42),
                x: 3.,
                y: 6.
            })
        );
        assert!(Intent::Routine.metered());
    }
}
