//! Policy measurements from the opening's player-visible observations.
//! A fresh ledger keeps counterfactual purchases out of the wire path.
use super::{
    build_order::{BuildOrder, Frame},
    production::PurchasePlan,
};
use mothman::{
    economy::*,
    features::*,
    neural::{GoalCortex, goal_flow},
    owm::{OwmContactHistory, OwmObservation, OwmScouting, OwmStateNet},
    world::{CategoryScore, UnitData, World},
};
use serde_json::{Value, json};
use std::{error::Error, fs::File, io::Read};

pub struct Probe {
    pub row: Value,
    pub guard: bool,
}

pub struct Shadow {
    goal: GoalCortex,
    opponent: OwmStateNet,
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

fn read_model(path: &str, size: u64) -> Result<Vec<u8>, Box<dyn Error>> {
    let mut bytes = Vec::new();
    File::open(path)?.take(size + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 != size {
        return Err("incorrect model length".into());
    }
    Ok(bytes)
}

fn total(score: Option<&CategoryScore>) -> Option<f64> {
    let s = score?;
    Some(
        [s.none?, s.army?, s.economy?, s.technology?, s.upgrade?]
            .into_iter()
            .map(f64::from)
            .sum(),
    )
}

#[derive(Default)]
struct Census {
    workers: u32,
    bases: u32,
    friendly_value: f64,
    friendly_supply: f64,
    home_enemy_value: f64,
    home_enemy_supply: f64,
}

impl Context<'_> {
    fn census(&self) -> Census {
        let mut c = Census::default();
        let mut halls = Vec::new();
        // Count only the combat types enabled for this opening.
        let combat = self.build.army.as_ref().map(|a| a.kind);
        for u in self.world.allies.values() {
            if u.health <= 0.
                || u.progress < 1.
                || u.hallucination
                || self.world.dead_units.contains(&u.tag)
            {
                continue;
            }
            if u.kind == self.worker {
                c.workers += 1;
            }
            if matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132) && !u.flying {
                c.bases += 1;
                halls.push((u.x, u.y));
            }
            if (Some(u.kind) == combat
                || self.build.queen.as_ref().is_some_and(|q| u.kind == q.kind))
                && let Some(k) = self.data.units.get(&u.kind)
            {
                c.friendly_value += f64::from(k.mineral_cost) + 1.5 * f64::from(k.vespene_cost);
                c.friendly_supply += f64::from(k.food_required);
            }
        }
        for u in self.world.enemies.values() {
            if u.health <= 0.
                || u.hallucination
                || u.cloak == 1
                || self.world.dead_units.contains(&u.tag)
                || !mothman::perception::enemy_visible(self.world, u)
            {
                continue;
            }
            if let Some(k) = self.data.units.get(&u.kind)
                && !k.structure
                && k.ground_range > 0.
                && halls.iter().any(|&(x, y)| (u.x - x).hypot(u.y - y) <= 34.)
            {
                c.home_enemy_value += f64::from(k.mineral_cost + k.vespene_cost);
                c.home_enemy_supply += f64::from(k.food_required);
            }
        }
        c
    }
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
            goal: GoalCortex::from_bytes(&read_model("/neural.bin", 20840)?)?,
            opponent: OwmStateNet::from_bytes(&read_model("/owm.bin", 31464)?)?,
            rows: vec![],
        })
    }

    pub fn evaluate(&self, ctx: &Context<'_>) -> Result<Probe, &'static str> {
        let c = ctx.census();
        let w = ctx.world;
        let race = match ctx.race {
            WorkerRace::Zerg => Race::Zerg,
            WorkerRace::Protoss => Race::Protoss,
            WorkerRace::Terran => Race::Terran,
        };
        let elapsed = f64::from(w.tick) / 22.4;
        let score = w.score.as_ref();
        let lost = total(score.and_then(|s| s.lost_minerals.as_ref()))
            .zip(total(score.and_then(|s| s.lost_vespene.as_ref())))
            .map(|(m, g)| m + g);
        let killed = total(score.and_then(|s| s.killed_minerals.as_ref()))
            .zip(total(score.and_then(|s| s.killed_vespene.as_ref())))
            .map(|(m, g)| m + g);
        let mut obs = OwmObservation {
            game_loop: w.tick,
            our_race: race,
            enemy_race: Race::Unknown,
            our_workers: c.workers.into(),
            our_bases: c.bases.into(),
            our_weighted_army: c.friendly_value,
            own_resources_lost: lost.unwrap_or_default(),
            confirmed_enemy_resources_killed: killed.unwrap_or_default(),
            confirmed_enemy_workers_killed: 0.,
            seen_zerg_foundations: 0.,
            confirmed_enemy_bases: 0.,
            recent_empty_pads: 0.,
            stale_unscouted_pads: 0.,
            confirmed_enemy_gases: 0.,
            confirmed_or_depleted_gas: 0.,
            decayed_seen_enemy_workers: 0.,
            seen_primary_production: 0.,
            seen_tech_production: 0.,
            seen_tech_tier: 0.,
            seen_enemy_upgrades: 0.,
            visible_weighted_army: 0.,
            visible_unweighted_army: 0.,
            retained_weighted_army: 0.,
            home_staleness_seconds: elapsed,
            contact_staleness_seconds: elapsed,
            natural_delay_seconds: 0.,
            third_delay_seconds: 0.,
            early_aggression: 0.,
            scouted_enemy_main: false,
        };
        ctx.scouting.apply_to(&mut obs);
        ctx.contacts.apply_to(&mut obs);
        let owm_features = obs.features();
        let prediction = self.opponent.predict_observation(&obs);
        let slots: Vec<_> = ctx
            .frame
            .workers
            .open_slots()
            .map(|s| s.producer.0)
            .collect();
        let open = slots.len() as u32;
        let ledger = ctx.frame.ledger(w);
        let bank = ledger.available();
        // No inferred expansion pads, tech, gas production, air units or
        // persistent army memory in the opening drill. Expose the omissions.
        let features = goal_features(
            w,
            GoalBank::Spendable(bank),
            &GoalContext {
                race,
                economy: GoalEconomy {
                    workers: c.workers.into(),
                    ready_bases: c.bases.into(),
                    ready_geysers: 0.,
                    our_bases: c.bases.into(),
                    ideal_workers: None,
                    minerals_per_second: None,
                    gas_per_second: None,
                    facility_drain: FacilityDrain::NeutralPrior,
                    gas_drain_ratio: None,
                    primary_slots: PrimarySlots::Normalized(0.),
                    patch_depletion_urgency: 0.,
                    missing_addon_fraction: 0.,
                    cheese_window_remaining: 0.,
                    t2_ready: 0.,
                    t3_ready: 0.,
                },
                belief: GoalBelief {
                    enemy_estimated_bases: prediction.bases,
                    upgrades: UpgradeEvidence::Unknown,
                    enemy_air_share: 0.,
                    enemy_capital_air_count: None,
                    requires_anti_air: false,
                    enemy_splash_share: None,
                    visible_enemy_value: obs.visible_unweighted_army,
                    believed_enemy_value: Some(prediction.army_unweighted_p50),
                    enemy_army_wiped: false,
                    home_enemy_value: c.home_enemy_value,
                    imminent_enemy_supply: c.home_enemy_supply,
                    fog_staleness: (obs.contact_staleness_seconds / 90.).min(1.),
                    fog_sigma: None,
                },
                combat: GoalCombat {
                    ally_army_supply: Some(c.friendly_supply),
                    ally_army_value: Some(c.friendly_value),
                    ally_anti_air_share: 0.,
                    power_spike_active: 0.,
                    attrition: None,
                    simulation: GoalSimulation::default(),
                },
                horizon: GoalHorizon::default(),
                overrides: GoalOverrides::default(),
            },
        );
        let goals = self.goal.evaluate_normalized(&features);
        let flow = goal_flow(&goals, &features);
        let plan = ctx.build.worker_plan(ctx.frame);
        let unrestricted = ctx.preview(plan);
        let mut row = json!({"tick":w.tick,"open_producers":slots,"owm_features":owm_features,
            "owm_bases":prediction.bases,"owm_army_p50":prediction.army_unweighted_p50,
            "goal_features":features,"activations":goals.as_array(),"flow":flow,
            "lost":lost,"killed":killed,"home_value":c.home_enemy_value,"home_supply":c.home_enemy_supply,
            "observed_workers":c.workers,"workers_with_orders":ctx.frame.workers.workers_including_orders(),
            "target":plan.target,"minerals":bank.minerals,"gas":bank.gas,"supply_halves":bank.supply_halves,
            "unrestricted":unrestricted});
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
            "unavailable":["enemy race and pad geometry","retained army across fog","upgrades",
            "full income, facility and trade history","commit simulation and IQL decisions"]
        });
    }
}
