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
        let funded = world.minerals >= supply.price().minerals;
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
            let prepared = self.0.take();
            let approaching = supply.producer_tags().any(|tag| tag == builder)
                && world.allies[&builder.0]
                    .orders
                    .first()
                    .is_some_and(|o| matches!(o.ability, 16 | 3794) && o.point == Some((x, y)));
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
