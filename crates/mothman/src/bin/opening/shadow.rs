//! Policy measurements from the opening's player-visible observations.
//! A fresh ledger keeps counterfactual purchases out of the wire path.
use super::{
    build_order::{BuildOrder, Frame},
    production::PurchasePlan,
};
use mothman::{
    economy::*,
    features::PrimarySlots,
    local::goals::{self, Census, Inference, Models},
    owm::{OwmContactHistory, OwmScouting},
    world::{UnitData, World},
};
use serde_json::{Value, json};
use std::error::Error;

pub struct Probe {
    pub row: Value,
    pub guard: bool,
}

pub struct Shadow {
    models: Models,
    rows: Vec<Value>,
}

pub struct Context<'a> {
    pub race: WorkerRace,
    pub worker: u32,
    pub world: &'a World,
    pub data: &'a UnitData,
    pub frame: &'a Frame,
    pub build: &'a BuildOrder,
    pub contacts: &'a OwmContactHistory,
    pub scouting: OwmScouting,
}

impl Context<'_> {
    fn preview(&self, plan: WorkerPlan) -> Vec<u64> {
        let mut ledger = self.frame.ledger(self.world);
        self.frame
            .workers
            .reserve_workers(&mut ledger, plan)
            .map(|r| r.commands().map(|(slot, _)| slot.producer.0).collect())
            .unwrap_or_default()
    }
}

impl Shadow {
    pub fn load() -> Result<Self, Box<dyn Error>> {
        Ok(Self {
            models: Models::load()?,
            rows: vec![],
        })
    }
    pub fn evaluate(&self, ctx: &Context<'_>) -> Result<Probe, &'static str> {
        let w = ctx.world;
        let kinds: Vec<_> = [
            ctx.build.army.as_ref().map(|a| a.kind),
            ctx.build.queen.as_ref().map(|a| a.kind),
        ]
        .into_iter()
        .flatten()
        .collect();
        let c = Census::observe(w, ctx.data, ctx.worker, &kinds);
        let elapsed = f64::from(w.tick) / 22.4;
        let slots: Vec<_> = ctx
            .frame
            .workers
            .open_slots()
            .map(|s| s.producer.0)
            .collect();
        let open = slots.len() as u32;
        let ledger = ctx.frame.ledger(w);
        let bank = ledger.available();
        let Inference {
            obs,
            prediction,
            shadow_prices,
            features,
            goals,
            flow,
            lost,
            killed,
            ..
        } = self.models.evaluate(
            &goals::Context {
                world: w,
                race: ctx.race,
                contacts: ctx.contacts,
                scouting: ctx.scouting,
                ready_geysers: 0,
                ideal_workers: None,
                primary_slots: PrimarySlots::Normalized(0.),
                bank,
                governor: None,
                enemy_race: mothman::features::Race::Unknown,
            },
            &c,
        );
        let owm_features = obs.features();
        let plan = ctx.build.worker_plan(ctx.frame);
        let unrestricted = ctx.preview(plan);
        let mut row = json!({"tick":w.tick,"open_producers":slots,"owm_features":owm_features,
            "owm_visible_weighted":obs.visible_weighted_army,"owm_retained_weighted":obs.retained_weighted_army,
            "owm_bases":prediction.bases,"owm_army_p50":prediction.army_unweighted_p50,
            "goal_features":features,"activations":goals.as_array(),"flow":flow,
            "lost":lost,"killed":killed,"home_value":c.home_enemy_value,"home_supply":c.home_enemy_supply,
            "observed_workers":c.workers,"workers_with_orders":ctx.frame.workers.workers_including_orders(),
            "target":plan.target,"minerals":bank.minerals,"gas":bank.gas,"supply_halves":bank.supply_halves,
            "unrestricted":unrestricted});
        if let Some(prices) = shadow_prices {
            row["shadow_prices"] = json!(prices);
        }
        if ctx.race != WorkerRace::Zerg {
            return Ok(Probe { row, guard: false });
        }
        let floor = EarlySurvivalInput {
            seconds: elapsed,
            believed_enemy_value: prediction.army_unweighted_p50,
            believed_enemy_supply: 0.,
            imminent_enemy_supply: c.home_enemy_supply,
            home_threat_value_34: c.home_enemy_value,
            estimated_enemy_bases: prediction.bases,
            enemy_production_count: obs.seen_primary_production,
            confirmed_rush: false,
            enemy_stopped_expanding: false,
            under_attack: c.home_enemy_value > 0.,
            active_perimeter_threat: false,
            capital_air_turtle: false,
            cheese_commit: false,
            enemy_is_zerg: false,
        }
        .army_floor();
        let allocation = DroneAllocation {
            workers: ctx.frame.workers.workers_including_orders(),
            early_survival_deficit: floor.is_some_and(|f| c.friendly_value < f.value),
            ally_value: c.friendly_value,
            survival_value_floor: floor.map_or(0., |f| f.value),
            ally_supply: c.friendly_supply,
            safe_supply: home_safe_supply(c.home_enemy_supply, floor),
        };
        let raw = LarvaGoals {
            worker: goals.workers,
            army: goals.army,
            flow: Some((flow[0], flow[2])),
        }
        .worker_fraction()
        .ok_or("invalid Larva goals")?;
        let fraction = allocation
            .survival_share(raw)
            .ok_or("invalid survival inputs")?;
        let quota = drone_quota(open, fraction);
        let priority = allocation.priority(fraction, Some(quota));
        let waiting = matches!(plan.priority, WorkerPriority::Paused);
        let deficit = if waiting {
            0
        } else {
            plan.target
                .saturating_sub(ctx.frame.workers.workers_including_orders())
        };
        let proposal = ctx.preview(WorkerPlan {
            priority: if waiting {
                WorkerPriority::Paused
            } else {
                priority
            },
            ..plan
        });
        row["larva"] = json!({"ally_supply":allocation.ally_supply,"ally_value":allocation.ally_value,
            "safe_supply":allocation.safe_supply,"survival_value_floor":allocation.survival_value_floor,
            "early_survival_deficit":allocation.early_survival_deficit,"worker_deficit":deficit,
            "quota":quota,"raw_fraction":raw,"effective_fraction":fraction,"proposal":proposal});
        let denied = !unrestricted.is_empty() && proposal.is_empty();
        let affordable = denied
            && ctx.frame.army.as_ref().is_some_and(|army| {
                army.prerequisites_ready() && army.reserve_next(&mut ctx.frame.ledger(w)).is_some()
            });
        let guard = replace_drone_with_guard(
            allocation.early_survival_deficit,
            allocation.ally_supply < allocation.safe_supply,
            denied,
            affordable,
            mineral_line_staffed(c.workers),
        );
        row["guard_candidate"] = json!(guard);
        Ok(Probe { row, guard })
    }

    pub fn record(
        &mut self,
        mut row: Value,
        purchase: Option<&PurchasePlan<'_>>,
        admitted: &[ProductionSlot],
    ) {
        let kind = match purchase {
            Some(PurchasePlan::Workers(_)) => "worker",
            Some(PurchasePlan::Supply(_)) => "supply",
            Some(PurchasePlan::Army(_)) => "army",
            Some(PurchasePlan::Research(_, _)) => "research",
            Some(PurchasePlan::Morph(_, _, _)) => "hall morph",
            Some(PurchasePlan::Gas(_)) => "gas",
            Some(PurchasePlan::Building(_, _)) => "building",
            None => "none",
        };
        row["purchase"] = json!(kind);
        row["accepted_producers"] =
            json!(admitted.iter().map(|s| s.producer.0).collect::<Vec<_>>());
        self.rows.push(row);
    }

    pub fn report(self, report: &mut Value) {
        report["shadow"] = Value::Array(self.rows);
        report["shadow_scope"] = json!({
            "guard_minimum":"one mineral line of live Drones",
            "phase":"before the frame's first purchase, after the opening checkpoint",
            "assumptions":["player-visible ground raiders at home approximate immediate threat",
            "OWM network estimate before analytic reconciliation","home arrival and survival floors without production or fog supply",
            "features-only flow and base quota without posture or composition overrides"],
            "unavailable":["enemy race and pad geometry","cargo, special morph and Phoenix retention","upgrades",
            "full income, facility and trade history","commit simulation and IQL decisions"]
        });
    }
}
