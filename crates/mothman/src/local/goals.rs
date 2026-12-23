//! Shared player-vision inference for native openings and match play.
use super::income::Income;
use crate::{
    economy::{Resources, WorkerRace},
    features::*,
    neural::{GoalActivations, GoalCortex, Potential, goal_flow, goal_flow_with_drain},
    owm::{OwmContactHistory, OwmObservation, OwmPrediction, OwmScouting, OwmStateNet},
    world::{CategoryScore, UnitData, World},
};
use std::{error::Error, fs::File, io::Read};

pub struct Models {
    goal: GoalCortex,
    potential: Option<Potential>,
    opponent: OwmStateNet,
}

/// Macro inputs after resolving any opening transition.
#[derive(Clone, Copy, Debug)]
pub struct Governor {
    pub income: Income,
    pub cheese_remaining: f64,
}

pub struct Context<'a> {
    pub world: &'a World,
    pub race: WorkerRace,
    pub contacts: &'a OwmContactHistory,
    pub scouting: OwmScouting,
    pub ready_geysers: u32,
    pub ideal_workers: Option<f64>,
    pub primary_slots: PrimarySlots,
    pub bank: Resources,
    pub governor: Option<Governor>,
    pub enemy_race: Race,
}

pub struct Inference {
    pub obs: OwmObservation,
    pub prediction: OwmPrediction,
    pub believed_army: f64,
    pub features: [f64; 28],
    pub goals: GoalActivations,
    /// Worker, mineral, gas, technology and army parity marginal values.
    /// A legacy two-file bundle only supports the activation projection.
    pub shadow_prices: Option<[f64; 5]>,
    pub flow: [f64; 6],
    pub lost: Option<f64>,
    pub killed: Option<f64>,
}

impl Inference {
    pub fn expansion_seconds(&self, race: WorkerRace) -> f64 {
        let army_price = self
            .shadow_prices
            .map_or_else(|| 0.35 * (self.goals.army - 0.50), |prices| prices[4]);
        super::horizon::expansion_seconds(
            race == WorkerRace::Zerg,
            self.goals.expand,
            &self.flow,
            army_price,
        )
    }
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

#[derive(Default, Clone, Copy)]
pub struct Census {
    pub workers: u32,
    pub bases: u32,
    pub friendly_value: f64,
    pub friendly_supply: f64,
    pub home_enemy_value: f64,
    pub home_enemy_supply: f64,
    pub home_combatant: bool,
}

impl Census {
    pub fn observe(world: &World, data: &UnitData, worker: u32, combat: &[u32]) -> Self {
        let mut c = Census::default();
        let mut halls = Vec::new();
        for u in world.allies.values() {
            if u.health <= 0.
                || u.progress < 1.
                || u.hallucination
                || world.dead_units.contains(&u.tag)
            {
                continue;
            }
            if u.kind == worker {
                c.workers += 1;
            }
            if matches!(u.kind, 18 | 59 | 86 | 100 | 101 | 130 | 132) && !u.flying {
                c.bases += 1;
                halls.push((u.x, u.y));
            }
            if combat.contains(&u.kind)
                && let Some(k) = data.units.get(&u.kind)
            {
                c.friendly_value += f64::from(k.mineral_cost) + 1.5 * f64::from(k.vespene_cost);
                c.friendly_supply += f64::from(k.food_required);
            }
        }
        for u in world.enemies.values() {
            if u.health <= 0.
                || u.hallucination
                || u.cloak == 1
                || world.dead_units.contains(&u.tag)
                || !crate::perception::enemy_visible(world, u)
            {
                continue;
            }
            if let Some(k) = data.units.get(&u.kind)
                && !k.structure
                && k.ground_range > 0.
                && halls.iter().any(|&(x, y)| (u.x - x).hypot(u.y - y) <= 34.)
            {
                // A scouting worker still blocks an immediate purchase while
                // visible, but does not establish a combat wave on its own.
                c.home_combatant |= !matches!(u.kind, 45 | 84 | 104 | 116 | 268);
                c.home_enemy_value += f64::from(k.mineral_cost + k.vespene_cost);
                c.home_enemy_supply += f64::from(k.food_required);
            }
        }
        c
    }
}
impl Models {
    pub fn has_potential(&self) -> bool {
        self.potential.is_some()
    }

    pub fn load() -> Result<Self, Box<dyn Error>> {
        Ok(Self {
            potential: if std::path::Path::new("/potential.bin").try_exists()? {
                Some(Potential::from_bytes(&read_model("/potential.bin", 6008)?)?)
            } else {
                None
            },
            goal: GoalCortex::from_bytes(&read_model("/neural.bin", 20840)?)?,
            opponent: OwmStateNet::from_bytes(&read_model("/owm.bin", 31464)?)?,
        })
    }

    pub fn evaluate(&self, ctx: &Context<'_>, c: &Census) -> Inference {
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
            enemy_race: ctx.enemy_race,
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
        let prediction = self.opponent.predict_observation(&obs);
        let income = ctx.governor.map(|g| g.income);
        // Preserve the raw head for calibration. The observer can test a
        // memory floor without adding visible units to an inclusive total.
        let believed_army = if ctx.governor.is_some() {
            prediction
                .army_unweighted_p50
                .max(ctx.contacts.retained_unweighted())
        } else {
            prediction.army_unweighted_p50
        };
        let features = goal_features(
            w,
            GoalBank::Spendable(ctx.bank),
            &GoalContext {
                race,
                economy: GoalEconomy {
                    workers: c.workers.into(),
                    ready_bases: c.bases.into(),
                    ready_geysers: ctx.ready_geysers.into(),
                    our_bases: income.map_or(c.bases, |i| i.total_bases).into(),
                    ideal_workers: ctx.ideal_workers,
                    minerals_per_second: income.map(|i| i.minerals),
                    gas_per_second: income.map(|i| i.gas),
                    facility_drain: income.map_or(FacilityDrain::NeutralPrior, |i| {
                        FacilityDrain::ResourcesPerSecond(i.facility_drain)
                    }),
                    gas_drain_ratio: income.map(|i| i.gas_ratio),
                    primary_slots: ctx.primary_slots,
                    patch_depletion_urgency: 0.,
                    missing_addon_fraction: income.map_or(0., |i| i.missing_addon_fraction),
                    cheese_window_remaining: ctx.governor.map_or(0., |g| g.cheese_remaining),
                    t2_ready: 0.,
                    t3_ready: 0.,
                },
                belief: GoalBelief {
                    enemy_estimated_bases: if income.is_some() {
                        prediction.bases.max(1.).max(obs.confirmed_enemy_bases)
                    } else {
                        prediction.bases
                    },
                    upgrades: UpgradeEvidence::Unknown,
                    enemy_air_share: 0.,
                    enemy_capital_air_count: None,
                    requires_anti_air: false,
                    enemy_splash_share: None,
                    visible_enemy_value: obs.visible_unweighted_army,
                    believed_enemy_value: Some(believed_army),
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
        let flow = match income {
            Some(i) => goal_flow_with_drain(&goals, &features, i.gas_ratio, i.mineral_ratio),
            None => goal_flow(&goals, &features),
        };
        Inference {
            shadow_prices: self
                .potential
                .as_ref()
                .map(|model| model.shadow_prices(&features)),
            obs,
            prediction,
            believed_army,
            features,
            goals,
            flow,
            lost,
            killed,
        }
    }
}
