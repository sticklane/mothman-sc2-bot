//! A model can nominate the next base. Eligibility and spending remain
//! with the opening controller and the ordinary producer ledger.
use mothman::local::goals::{Census, Inference};
#[cfg(test)]
use mothman::local::horizon::expansion_seconds;
use mothman::{economy::Resources, world::World};
use serde::Serialize;

#[derive(Clone, Copy, PartialEq, Debug, Serialize)]
pub enum Action {
    Wait,
    Save,
    Build,
}

// Only defer routine production. Keep replacements and the first defenders.
pub fn may_save(
    eligible: bool,
    funded: bool,
    within_window: bool,
    defended: bool,
    committed: bool,
) -> bool {
    eligible && !funded && within_window && defended && !committed
}

fn within_window(missing: u32, rate: f64, seconds: f64) -> bool {
    rate.is_finite()
        && rate > 0.
        && seconds.is_finite()
        && f64::from(missing) / rate.max(4.) <= seconds
}

pub fn allow_natural(
    staffed: bool,
    safe: bool,
    available: bool,
    approved: bool,
    bank: u32,
    cost: u32,
) -> bool {
    available && approved && safe && staffed && bank >= cost
}

// A gap in visibility does not restore an undefended mineral line.
// Current threats also veto building independently of this memory.
pub fn awaiting_defense(previous: bool, combatant: bool, defended: bool) -> bool {
    !defended && (previous || combatant)
}

pub fn release_claim(
    matching_error: bool,
    builder_dead: bool,
    pending: bool,
    complete: bool,
) -> bool {
    !pending && !complete && (matching_error || builder_dead)
}

#[derive(Default)]
pub struct Planner {
    builder: Option<u64>,
    retry_after: u32,
    exposed: bool,
    pub last: Option<Advice>,
}

#[derive(Serialize)]
pub struct Advice {
    pub tick: u32,
    pub observed_race: String,
    pub believed_army: f64,
    pub early_aggression: f64,
    pub estimated_bases: f64,
    pub estimated_army: f64,
    pub visible_weighted: f64,
    pub retained_weighted: f64,
    pub flow: [f64; 6],
    #[serde(skip_serializing_if = "Option::is_none")]
    pub shadow_prices: Option<[f64; 5]>,
    pub reserve_seconds: f64,
    pub mineral_rate: f64,
    pub action: Action,
    pub awaiting_defense: bool,
}

impl Planner {
    pub fn accepted(&mut self, builder: u64) {
        self.builder = Some(builder);
    }

    fn waiting(&mut self, world: &World, ability: u32, pending: bool, complete: bool) -> bool {
        if let Some(tag) = self.builder {
            let failed = world.action_errors.iter().any(|e| {
                e.unit_tag == Some(tag)
                    && e.ability == Some(u64::from(ability))
                    && e.result.is_some_and(|r| !r.accepted())
            });
            if release_claim(failed, world.dead_units.contains(&tag), pending, complete) {
                self.builder = None;
                // Let the path and worker pool change before trying again.
                self.retry_after = world.tick.saturating_add(24);
            }
        }
        self.builder.is_some() || world.tick < self.retry_after || complete || pending
    }

    pub fn observe(
        &mut self,
        world: &World,
        c: Census,
        frame: &super::macro_plan::Frame,
        bank: Resources,
        hidden: u32,
        recommendation: Option<&(Inference, f64)>,
    ) -> Result<Action, &'static str> {
        let Some(site) = &frame.natural else {
            return Ok(Action::Wait);
        };
        if self.waiting(
            world,
            site.ability(),
            site.observed_pending(),
            site.goal_already_complete(),
        ) {
            return Ok(Action::Wait);
        }
        let cost = site.price().minerals;
        let staffed = c.bases == 1 && c.workers >= frame.workers_wanted + hidden;
        if recommendation.is_some() {
            self.exposed = awaiting_defense(self.exposed, c.home_combatant, c.friendly_supply > 0.);
        }
        let safe = c.home_enemy_supply == 0. && c.home_enemy_value == 0. && !self.exposed;
        let available = site.open_slots().next().is_some();
        let ready = frame.sites > 0;
        let mut action = if allow_natural(staffed, safe, available, ready, bank.minerals, cost) {
            Action::Build
        } else {
            Action::Wait
        };
        if let Some((inference, rate)) = recommendation {
            let seconds = inference.expansion_seconds(frame.race);
            if !seconds.is_finite() || !rate.is_finite() || *rate < 0. {
                return Err("invalid expansion forecast");
            }
            if may_save(
                staffed && safe && available && ready,
                bank.minerals >= cost,
                within_window(cost.saturating_sub(bank.minerals), *rate, seconds),
                frame.combat.completed_units() > 0,
                frame.opening.is_some(),
            ) {
                action = Action::Save;
            }
            self.last = Some(Advice {
                tick: world.tick,
                observed_race: format!("{:?}", inference.obs.enemy_race),
                believed_army: inference.believed_army,
                early_aggression: inference.obs.early_aggression,
                estimated_bases: inference.prediction.bases,
                estimated_army: inference.prediction.army_unweighted_p50,
                visible_weighted: inference.obs.visible_weighted_army,
                retained_weighted: inference.obs.retained_weighted_army,
                flow: inference.flow,
                shadow_prices: inference.shadow_prices,
                reserve_seconds: seconds,
                mineral_rate: *rate,
                action,
                awaiting_defense: self.exposed,
            });
        }
        Ok(action)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn save_only_inside_a_live_window_and_never_interrupt_defense_or_an_opening() {
        for mask in 0u8..32 {
            assert_eq!(
                may_save(
                    mask & 1 != 0,
                    mask & 2 != 0,
                    mask & 4 != 0,
                    mask & 8 != 0,
                    mask & 16 != 0
                ),
                mask == 13
            );
        }
        assert!(within_window(120, 10., 12.));
        assert!(!within_window(121, 10., 12.));
        assert!(within_window(48, 1., 12.));
        for rate in [0., -1., f64::NAN, f64::INFINITY] {
            assert!(!within_window(1, rate, 12.));
        }
    }

    #[test]
    fn a_lull_cannot_open_an_undefended_expansion() {
        let mut prior = false;
        for (combatant, guarded, expected) in [
            (false, false, false),
            (true, false, true),
            (false, false, true),
            (true, false, true),
            (false, true, false),
            (false, false, false),
        ] {
            prior = awaiting_defense(prior, combatant, guarded);
            assert_eq!(prior, expected);
        }
    }

    #[test]
    fn shortfall_reacts_to_combat_then_releases_on_payment() {
        // Controlled 400-mineral base with one defended production site.
        // At 10 minerals per second a 100-mineral gap is inside the
        // normal window. An army spike should release it this same tick.
        let normal = [0.30, 0.16, 0.20, 0.14, 0.10, 0.10];
        let spike = [0.10, 0.05, 0.60, 0.05, 0.10, 0.10];
        let guard = |bank: u32, safe, flow: &[f64; 6]| {
            let horizon = expansion_seconds(false, 0.2, flow, 0.);
            let saving = may_save(
                safe,
                bank >= 400,
                within_window(400u32.saturating_sub(bank), 10., horizon),
                true,
                false,
            );
            let spending = allow_natural(true, safe, true, true, bank, 400);
            (saving, spending)
        };
        assert_eq!(guard(200, true, &normal), (false, false));
        assert_eq!(guard(300, true, &normal), (true, false));
        assert_eq!(guard(300, true, &spike), (false, false));
        assert_eq!(guard(399, false, &normal), (false, false));
        assert_eq!(guard(400, true, &normal), (false, true));
        assert_eq!(guard(400, false, &normal), (false, false));
    }

    #[test]
    fn only_a_matching_deferred_failure_reopens_an_unbuilt_site() {
        use mothman::actions::{ActionError, ActionResult};
        let mut p = Planner::default();
        p.accepted(7);
        let mut w = World {
            tick: 40,
            ..Default::default()
        };
        w.action_errors.push(ActionError {
            unit_tag: Some(8),
            ability: Some(318),
            result: Some(ActionResult(208)),
        });
        assert!(p.waiting(&w, 318, false, false));
        w.action_errors[0].unit_tag = Some(7);
        assert!(p.waiting(&w, 319, false, false));
        assert_eq!(p.builder, Some(7));
        assert!(p.waiting(&w, 318, false, false));
        assert_eq!(p.builder, None);
        w.tick = 64;
        w.action_errors.clear();
        assert!(!p.waiting(&w, 318, false, false));
        p.accepted(9);
        w.dead_units.push(9);
        assert!(p.waiting(&w, 318, true, false));
        assert_eq!(p.builder, Some(9));
        assert!(p.waiting(&w, 318, false, true));
    }

    #[test]
    fn requires_income_permission_safety_and_a_real_builder() {
        for mask in 0..16 {
            for bank in [399, 400, u32::MAX] {
                assert_eq!(
                    allow_natural(
                        mask & 1 != 0,
                        mask & 2 != 0,
                        mask & 4 != 0,
                        mask & 8 != 0,
                        bank,
                        400
                    ),
                    mask == 15 && bank >= 400
                );
            }
        }
    }
}
