//! Compare independent, unfunded defense proposals on the same observations.
use super::{Plan, Result, read};
use mothman::{
    defense,
    tactics::already_attacking,
    world::{MapInfo, UnitData, World},
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
};

const POINT_TOLERANCE: f64 = 0.5;
// Mirror the defense planner's readiness cutoff for diagnostics.
const READY_COOLDOWN: f32 = 5.5;
const GUARD_TYPES: [u32; 3] = [74, 83, 311];

#[derive(Deserialize)]
struct Trace {
    name: String,
    frames: Vec<Frame>,
}

#[derive(Deserialize)]
struct Frame {
    tick: u32,
    proposals: Vec<RecordedProposal>,
}

#[derive(Deserialize)]
struct RecordedProposal {
    group: String,
    ability: u32,
    units: Vec<u64>,
    target: u64,
    x: f32,
    y: f32,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Kind {
    Attack,
    Move,
    Spell,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
enum Target {
    None,
    Unit(u64),
    Point(f32, f32),
}

#[derive(Debug, PartialEq, Serialize)]
struct Action {
    kind: Kind,
    ability: u32,
    tags: Vec<u64>,
    target: Target,
}

impl Action {
    fn new(ability: u32, mut tags: Vec<u64>, target: Target) -> Self {
        let (kind, ability) = match ability {
            23 | 3674 => (Kind::Attack, 23),
            16 | 3794 => (Kind::Move, 16),
            _ => (Kind::Spell, ability),
        };
        tags.sort_unstable();
        Self {
            kind,
            ability,
            tags,
            target,
        }
    }

    fn with_target(ability: u32, tags: Vec<u64>, target: u64, point: Option<(f32, f32)>) -> Self {
        let target = if target != 0 {
            Target::Unit(target)
        } else if let Some((x, y)) = point {
            Target::Point(x, y)
        } else {
            Target::None
        };
        Self::new(ability, tags, target)
    }

    fn matches_tags(&self, other: &Self) -> bool {
        self.kind == other.kind && self.tags == other.tags
    }

    fn matches_approximate_point(&self, other: &Self) -> bool {
        if let (Target::Point(x, y), Target::Point(u, v)) = (self.target, other.target) {
            self.ability == other.ability
                && self.matches_tags(other)
                && (f64::from(x) - f64::from(u)).hypot(f64::from(y) - f64::from(v))
                    <= POINT_TOLERANCE
        } else {
            false
        }
    }
}

#[derive(Default, Serialize)]
struct Counts {
    idle_frames: usize,
    attack: usize,
    #[serde(rename = "move")]
    move_orders: usize,
    spell: usize,
}

impl Counts {
    fn record(&mut self, actions: &[Action]) {
        self.idle_frames += usize::from(actions.is_empty());
        for action in actions {
            match action.kind {
                Kind::Attack => self.attack += 1,
                Kind::Move => self.move_orders += 1,
                Kind::Spell => self.spell += 1,
            }
        }
    }
}

#[derive(Default, Serialize)]
struct Summary {
    frames: usize,
    both_idle_frames: usize,
    active_frames: usize,
    rust_only_active_frames: usize,
    reference_only_active_frames: usize,
    rust: Counts,
    reference: Counts,
    exact_frames: usize,
    approximate_frames: usize,
    exact_active_frames: usize,
    approximate_active_frames: usize,
    matched_kind_and_tags: usize,
    matched_ability_and_exact_target: usize,
    matched_unit_target: usize,
    matched_exact_point: usize,
    matched_approximate_point_only: usize,
    examples: BTreeMap<&'static str, serde_json::Value>,
    attack_pairs: AttackAudit,
}

#[derive(Default, Serialize)]
struct AttackAudit {
    reference_pairs: usize,
    rust_pairs: usize,
    rust_only_pairs: usize,
    // These count independent observations across all reference pairs.
    already_attacking_target: usize,
    out_of_range: usize,
    reloading: usize,
    classification: BTreeMap<&'static str, usize>,
    observations_by_classification: BTreeMap<&'static str, AttackObservations>,
    first_by_classification: BTreeMap<&'static str, serde_json::Value>,
}

#[derive(Default, Serialize)]
struct AttackObservations {
    already_attacking_target: usize,
    out_of_range: usize,
    reloading: usize,
    range_unknown: usize,
}

impl AttackAudit {
    fn record(
        &mut self,
        game: &str,
        world: &World,
        data: &UnitData,
        rust: &[Action],
        reference: &[Action],
    ) {
        let rust_pairs = attack_pairs(rust);
        let reference_pairs = attack_pairs(reference);
        self.reference_pairs += reference_pairs.len();
        self.rust_pairs += rust_pairs.len();
        self.rust_only_pairs += rust_pairs.difference(&reference_pairs).count();

        for (actor, target) in reference_pairs {
            let actor_proposals: Vec<_> = rust.iter().filter(|a| a.tags.contains(&actor)).collect();
            let already = already_attacking(world, &[actor], target);
            let unit = world.allies.get(&actor);
            let cooldown = unit.map(|u| u.cooldown);
            let reloading = cooldown.is_some_and(|c| c > READY_COOLDOWN);
            let gap = weapon_gap(world, data, actor, target);
            let out_of_range = gap.is_some_and(|gap| gap > 0.0);
            self.already_attacking_target += usize::from(already);
            self.reloading += usize::from(reloading);
            self.out_of_range += usize::from(out_of_range);

            let reason = if rust_pairs.contains(&(actor, target)) {
                "same_target"
            } else if actor_proposals
                .iter()
                .any(|a| a.kind == Kind::Attack && matches!(a.target, Target::Unit(_)))
            {
                "different_target"
            } else if actor_proposals.iter().any(|a| a.kind == Kind::Move) {
                "rust_move"
            } else if !actor_proposals.is_empty() {
                "other_rust_proposal"
            } else if already {
                "no_proposal_already_attacking"
            } else if out_of_range {
                "no_proposal_out_of_range"
            } else if reloading {
                "no_proposal_reloading"
            } else {
                "no_proposal_unknown"
            };
            *self.classification.entry(reason).or_default() += 1;
            let observations = self
                .observations_by_classification
                .entry(reason)
                .or_default();
            observations.already_attacking_target += usize::from(already);
            observations.out_of_range += usize::from(out_of_range);
            observations.reloading += usize::from(reloading);
            observations.range_unknown += usize::from(gap.is_none());
            self.first_by_classification
                .entry(reason)
                .or_insert_with(|| {
                    json!({
                        "game":game, "tick":world.tick, "actor":actor, "target":target,
                        "rust_actor_proposals":actor_proposals,
                        "active_order_attacks_target":already, "weapon_gap_tiles":gap,
                        "weapon_cooldown":cooldown, "reloading":reloading,
                    })
                });
        }
    }
}

fn attack_pairs(actions: &[Action]) -> BTreeSet<(u64, u64)> {
    actions
        .iter()
        .filter_map(|action| match (action.kind, action.target) {
            (Kind::Attack, Target::Unit(target)) => {
                Some(action.tags.iter().map(move |&actor| (actor, target)))
            }
            _ => None,
        })
        .flatten()
        .collect()
}

fn weapon_gap(world: &World, data: &UnitData, actor: u64, target: u64) -> Option<f64> {
    let actor = world.allies.get(&actor)?;
    let target = world.enemies.get(&target)?;
    let kind = data.units.get(&actor.kind)?;
    let range = if target.flying {
        kind.air_range
    } else if target.kind == 4 {
        kind.air_range.max(kind.ground_range)
    } else {
        kind.ground_range
    };
    if range <= 0.0 {
        return None;
    }
    let distance =
        (f64::from(actor.x) - f64::from(target.x)).hypot(f64::from(actor.y) - f64::from(target.y));
    Some(distance - f64::from(range + actor.radius + target.radius))
}

/// Match as multisets, pairing exact targets before nearby points, then compare
/// the remaining selections. Each proposal contributes at most one match.
fn pair(
    rust: &mut Vec<&Action>,
    reference: &mut Vec<&Action>,
    matches: impl Fn(&Action, &Action) -> bool,
    mut record: impl FnMut(&Action),
) {
    rust.retain(|action| {
        if let Some(index) = reference.iter().position(|other| matches(action, other)) {
            record(action);
            reference.remove(index);
            false
        } else {
            true
        }
    });
}

impl Summary {
    fn record(
        &mut self,
        game: &str,
        tick: u32,
        guards: &[u64],
        rust: &[Action],
        reference: &[Action],
    ) {
        self.frames += 1;
        self.rust.record(rust);
        self.reference.record(reference);
        let idle = rust.is_empty() && reference.is_empty();
        self.both_idle_frames += usize::from(idle);
        self.active_frames += usize::from(!idle);
        self.rust_only_active_frames += usize::from(!rust.is_empty() && reference.is_empty());
        self.reference_only_active_frames += usize::from(rust.is_empty() && !reference.is_empty());

        let mut left: Vec<_> = rust.iter().collect();
        let mut right: Vec<_> = reference.iter().collect();
        pair(
            &mut left,
            &mut right,
            |a, b| a == b,
            |a| {
                self.matched_kind_and_tags += 1;
                self.matched_ability_and_exact_target += 1;
                self.matched_unit_target += usize::from(matches!(a.target, Target::Unit(_)));
                self.matched_exact_point += usize::from(matches!(a.target, Target::Point(..)));
            },
        );
        let exact = left.is_empty() && right.is_empty();
        self.exact_frames += usize::from(exact);
        self.exact_active_frames += usize::from(exact && !idle);

        pair(
            &mut left,
            &mut right,
            Action::matches_approximate_point,
            |_| {
                self.matched_kind_and_tags += 1;
                self.matched_approximate_point_only += 1;
            },
        );
        let approximate = left.is_empty() && right.is_empty();
        self.approximate_frames += usize::from(approximate);
        self.approximate_active_frames += usize::from(approximate && !idle);

        if !exact {
            let reason = if rust.is_empty() {
                "reference_only_active"
            } else if reference.is_empty() {
                "rust_only_active"
            } else if approximate {
                "approximate_point"
            } else {
                "active_mismatch"
            };
            for key in ["first_divergence", reason] {
                self.examples.entry(key).or_insert_with(|| {
                    json!({"game":game, "tick":tick, "guards":guards, "rust":rust, "reference":reference})
                });
            }
        }

        pair(&mut left, &mut right, Action::matches_tags, |_| {
            self.matched_kind_and_tags += 1;
        });
    }
}

pub(super) fn compare(plan_path: &str, reference_path: &str) -> Result<()> {
    let plan: Plan = read(plan_path)?;
    let reference: Vec<Trace> = read(reference_path)?;
    if plan.games.is_empty() || plan.games.len() != reference.len() {
        return Err("require exactly one proposal trace per game".into());
    }

    let mut overall = Summary::default();
    let mut games = Vec::new();
    for (game, trace) in plan.games.iter().zip(reference) {
        let first_tick = plan.attention_since.unwrap_or(game.start);
        let ticks = game.ticks.iter().copied().filter(|t| *t >= first_tick);
        if game.name != trace.name
            || trace.frames.is_empty()
            || !ticks.eq(trace.frames.iter().map(|f| f.tick))
            || trace.frames.windows(2).any(|w| w[0].tick >= w[1].tick)
        {
            return Err(format!("unaligned proposal trace for {}", game.name).into());
        }

        let data = UnitData::decode(&fs::read(&game.data)?)?;
        let map = MapInfo::decode(&fs::read(game.path.join("info.pb"))?)?;
        let mut summary = Summary::default();
        for frame in trace.frames {
            let tick = frame.tick;
            let bytes = fs::read(game.path.join(format!("{tick}.pb")))?;
            let world = World::decode(&bytes, game.side)?;
            if world.tick != tick {
                return Err(format!("wrong observation for {} at {tick}", game.name).into());
            }

            let mut guards: Vec<_> = world
                .allies
                .values()
                .filter(|u| GUARD_TYPES.contains(&u.kind) && u.health > 0.0 && !u.hallucination)
                .map(|u| u.tag)
                .collect();
            guards.sort_unstable();
            let rust: Vec<_> = defense::plan(&world, &data, &map, &guards)
                .into_iter()
                .map(|p| {
                    Action::with_target(
                        p.order.ability,
                        p.tags,
                        p.order.target_tag().unwrap_or(0),
                        p.order.point_xy(),
                    )
                })
                .collect();

            let reference: Vec<_> = frame
                .proposals
                .into_iter()
                .filter(|p| p.group == "home-defense")
                .map(|p| {
                    // The Racket trace stores zero coordinates for absent points.
                    let point = (p.x != 0.0 || p.y != 0.0).then_some((p.x, p.y));
                    Action::with_target(p.ability, p.units, p.target, point)
                })
                .collect();

            summary.record(&game.name, tick, &guards, &rust, &reference);
            overall.record(&game.name, tick, &guards, &rust, &reference);
            summary
                .attack_pairs
                .record(&game.name, &world, &data, &rust, &reference);
            overall
                .attack_pairs
                .record(&game.name, &world, &data, &rust, &reference);
        }
        games.push(json!({"name":game.name,"summary":summary}));
    }

    println!(
        "{}",
        serde_json::to_string_pretty(&json!({
            "scope":"fresh observation-only Rust defense proposals versus recorded Racket home-defense proposals before funding",
            "point_tolerance_tiles": POINT_TOLERANCE,
            "point_precision": "float32",
            "guard_types": GUARD_TYPES,
            "active_scope":"either side proposed at least one order",
            "weapon_ready_cooldown_ticks": READY_COOLDOWN,
            "attack_pair_scope":"unique actor and unit-target pairs per game and tick, regardless of proposal grouping",
            "attack_pair_diagnostics":"classification is exclusive with proposal matches first, then active order, range and cooldown; observation counters can overlap and describe all reference pairs",
            "overall": overall,
            "games": games,
        }))?
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn attack_audit_deduplicates_groups_and_reports_overlapping_observations() {
        use mothman::world::{Order, Unit, UnitType};

        let shot = |tags, enemy| Action::new(23, tags, Target::Unit(enemy));
        let reference = [shot(vec![1, 2, 3, 4, 5, 6, 7, 8], 10), shot(vec![1], 10)];
        let rust = [
            shot(vec![1], 10),
            shot(vec![2], 10),
            shot(vec![3], 11),
            Action::new(16, vec![4], Target::Point(3.0, 4.0)),
        ];
        let mut world = World {
            tick: 40,
            ..World::default()
        };
        world.enemies.insert(
            10,
            Unit {
                x: 6.0,
                ..Unit::default()
            },
        );
        world.allies.insert(
            5,
            Unit {
                kind: 74,
                cooldown: 7.0,
                orders: vec![Order::unit(3674, 10)],
                ..Unit::default()
            },
        );
        world.allies.insert(
            6,
            Unit {
                kind: 74,
                cooldown: 7.0,
                ..Unit::default()
            },
        );
        world.allies.insert(
            7,
            Unit {
                kind: 74,
                x: 2.0,
                cooldown: 7.0,
                ..Unit::default()
            },
        );
        let mut data = UnitData::default();
        data.units.insert(
            74,
            UnitType {
                ground_range: 5.0,
                ..UnitType::default()
            },
        );

        let mut audit = AttackAudit::default();
        audit.record("case", &world, &data, &rust, &reference);
        assert_eq!(
            (
                audit.reference_pairs,
                audit.rust_pairs,
                audit.rust_only_pairs
            ),
            (8, 3, 1)
        );
        assert_eq!(audit.classification["same_target"], 2);
        for class in [
            "different_target",
            "rust_move",
            "no_proposal_already_attacking",
            "no_proposal_out_of_range",
            "no_proposal_reloading",
            "no_proposal_unknown",
        ] {
            assert_eq!(audit.classification[class], 1, "{class}");
        }
        assert_eq!(audit.reloading, 3);
        assert_eq!(audit.out_of_range, 2);
        let active = &audit.observations_by_classification["no_proposal_already_attacking"];
        assert_eq!(
            (
                active.already_attacking_target,
                active.out_of_range,
                active.reloading
            ),
            (1, 1, 1)
        );
        assert_eq!(
            audit.first_by_classification["different_target"]["target"],
            10
        );
    }

    #[test]
    fn idle_and_active_denominators_include_one_sided_frames() {
        let mut report = Summary::default();
        let shot = Action::new(23, vec![2], Target::Unit(1));
        report.record("case", 4, &[], &[], &[]);
        report.record("case", 8, &[2], &[shot], &[]);
        let a = Action::new(23, vec![2, 3], Target::Unit(1));
        let b = Action::new(3674, vec![3, 2], Target::Unit(1));
        report.record("case", 12, &[2, 3], &[a], &[b]);

        assert_eq!(report.frames, 3);
        assert_eq!(report.both_idle_frames, 1);
        assert_eq!(report.active_frames, 2);
        assert_eq!(report.rust_only_active_frames, 1);
        assert_eq!(report.exact_frames, 2);
        assert_eq!(report.exact_active_frames, 1);
        assert_eq!(report.matched_unit_target, 1);
        assert_eq!(report.examples["first_divergence"]["tick"], 8);
    }

    #[test]
    fn points_use_euclidean_tolerance_and_keep_exact_matches_separate() {
        let mut report = Summary::default();
        let a = Action::new(16, vec![2], Target::Point(0.4, 0.4));
        let b = Action::new(16, vec![2], Target::Point(0.0, 0.0));
        let c = Action::new(16, vec![2], Target::Point(0.6, 0.8));
        report.record("case", 4, &[2], &[a, c], &[b]);

        assert_eq!(report.matched_approximate_point_only, 0);
        assert_eq!(report.matched_kind_and_tags, 1);

        let a = Action::new(16, vec![2], Target::Point(0.25, 0.25));
        let b = Action::new(3794, vec![2], Target::Point(0.0, 0.0));
        let c = Action::new(16, vec![2], Target::Point(4.0, 4.0));
        let d = Action::new(16, vec![2], Target::Point(4.0, 4.0));
        report.record("case", 8, &[2], &[a, c], &[d, b]);

        assert_eq!(report.approximate_active_frames, 1);
        assert_eq!(report.exact_active_frames, 0);
        assert_eq!(report.matched_exact_point, 1);
        assert_eq!(report.matched_approximate_point_only, 1);
        assert_eq!(report.matched_kind_and_tags, 3);
    }

    #[test]
    fn different_spell_abilities_never_match_targets() {
        let point = Target::Point(12.0, 4.0);
        let a = Action::new(2544, vec![2], point);
        let b = Action::new(2566, vec![2], point);
        let mut report = Summary::default();
        report.record("case", 4, &[2], &[a], &[b]);

        assert_eq!(report.rust.spell, 1);
        assert_eq!(report.reference.spell, 1);
        assert_eq!(report.matched_kind_and_tags, 1);
        assert_eq!(report.matched_ability_and_exact_target, 0);
        assert_eq!(report.matched_approximate_point_only, 0);
    }
}
