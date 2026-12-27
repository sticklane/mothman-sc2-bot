//! Rank only the reachable alternatives passed in by the volley planner.
use super::*;
use serde::Deserialize;
use std::{collections::BTreeMap, sync::OnceLock};

#[derive(Deserialize)]
struct Model {
    w: [f64; 5],
    types: BTreeMap<u32, f64>,
    // Unrestricted imitation has no outcome data. A fitted student can
    // also represent an empty set, in which case it keeps every default.
    supported: Option<BTreeSet<[u32; 3]>>,
}

fn policy(race: i32) -> Option<&'static Model> {
    static HEADS: OnceLock<BTreeMap<String, Model>> = OnceLock::new();
    let key = match race {
        1 => "T",
        2 => "Z",
        3 => "P",
        _ => return None,
    };
    let heads = HEADS.get_or_init(|| {
        serde_json::from_str(include_str!("target_rank.json")).expect("embedded target weights")
    });
    heads.get("shared").or_else(|| heads.get(key))
}

fn score(data: &UnitData, enemy: &Unit, ready: &[&Unit]) -> Option<f64> {
    let target = data.units.get(&enemy.kind)?;
    let model = policy(data.units.get(&ready.first()?.kind)?.race)?;
    let mut nearest = f64::INFINITY;
    let mut total = 0.;
    let mut exposed = 0.;
    for unit in ready {
        // Leave reload movement and siege collateral checks to the planner.
        if unit.kind == 32 || unit.cooldown > 0. {
            return None;
        }
        let d = distance_sq(xy(unit), xy(enemy)).sqrt();
        nearest = nearest.min(d);
        total += d;
        if in_reach(enemy, target, unit) {
            exposed += 1.;
        }
    }
    let count = ready.len() as f64;
    let features = [count.ln_1p(), nearest, total / count, exposed / count, 0.];
    let value = model.types.get(&enemy.kind)?
        + model
            .w
            .iter()
            .zip(features)
            .map(|(w, x)| w * x)
            .sum::<f64>();
    value.is_finite().then_some(value)
}

/// Keep active orders, shared blast responses and finishing volleys.
/// When deciding between units of one kind, preserve the damage ranking.
fn propose(data: &UnitData, candidates: &[VolleyTarget<'_>], best: usize) -> Option<usize> {
    let current = &candidates[best];
    if !current.armed
        || current.remaining? <= 0.
        || !candidates
            .iter()
            .any(|c| c.armed && c.enemy.kind != current.enemy.kind)
        || candidates.iter().any(|c| c.shared)
    {
        return None;
    }
    let mut choice = best;
    let mut high = score(data, current.enemy, &current.ready)?;
    for (i, c) in candidates.iter().enumerate() {
        if i == best || !c.armed {
            continue;
        }
        if c.remaining? <= 0. {
            return None;
        }
        let value = score(data, c.enemy, &c.ready)?;
        if value > high {
            high = value;
            choice = i;
        }
    }
    let proposed = &candidates[choice];
    // Observing the selected attack must not disable its own ranking
    // during windup. Continue it only if all proposed shooters are already
    // aiming here. A new threat or finishing shot may still take priority.
    if (candidates.iter().any(|c| c.active != 0) && proposed.active != proposed.ready.len())
        || proposed.enemy.kind == current.enemy.kind
    {
        return None;
    }
    Some(choice)
}

pub(super) fn choose(
    data: &UnitData,
    candidates: &[VolleyTarget<'_>],
    best: usize,
) -> Option<usize> {
    let choice = propose(data, candidates, best)?;
    let current = &candidates[best];
    let proposed = &candidates[choice];
    for shooter in &proposed.ready {
        let model = policy(data.units.get(&shooter.kind)?.race)?;
        if let Some(allowed) = &model.supported
            && (!allowed.contains(&[shooter.kind, current.enemy.kind, proposed.enemy.kind])
                || !current.ready.iter().any(|u| u.tag == shooter.tag))
        {
            return None;
        }
    }
    Some(choice)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> UnitData {
        let mut data = UnitData::default();
        for (kind, race, ground_range) in [(48, 1, 5.), (105, 2, 0.1), (688, 2, 6.)] {
            data.units.insert(
                kind,
                UnitType {
                    race,
                    ground_range,
                    ..Default::default()
                },
            );
        }
        data
    }

    fn candidate<'a>(enemy: &'a Unit, shooter: &'a Unit) -> VolleyTarget<'a> {
        VolleyTarget {
            enemy,
            ready: vec![shooter],
            shared: false,
            armed: true,
            defer: false,
            hp: 40.,
            active: 0,
            remaining: Some(0.8),
        }
    }

    #[test]
    fn scores_the_whole_reachable_group_and_abstains_on_missing_data() {
        let data = fixture();
        let ravager = Unit {
            kind: 688,
            x: 4.,
            ..Default::default()
        };
        let one = Unit {
            kind: 48,
            ..Default::default()
        };
        let two = Unit {
            kind: 48,
            x: 1.,
            ..Default::default()
        };
        let model = policy(1).unwrap();
        let expected = model.types[&688]
            + 3_f64.ln() * model.w[0]
            + 3. * model.w[1]
            + 3.5 * model.w[2]
            + model.w[3];
        assert!((score(&data, &ravager, &[&one, &two]).unwrap() - expected).abs() < 1e-10);
        assert!(policy(0).is_none() && policy(2).is_some() && policy(3).is_some());
        assert!(score(&data, &ravager, &[]).is_none());
        assert!(score(&data, &Unit::default(), &[&one]).is_none());
        assert!(
            score(
                &data,
                &ravager,
                &[&Unit {
                    cooldown: 4.,
                    ..one
                }]
            )
            .is_none()
        );
    }

    #[test]
    fn only_changes_fresh_nonlethal_mixed_shots() {
        let data = fixture();
        let shooter = Unit {
            kind: 48,
            ..Default::default()
        };
        let ling = Unit {
            kind: 105,
            x: 2.,
            ..Default::default()
        };
        let ravager = Unit {
            kind: 688,
            x: 4.,
            ..Default::default()
        };
        let mut targets = [candidate(&ling, &shooter), candidate(&ravager, &shooter)];
        assert_eq!(propose(&data, &targets, 0), Some(1));
        let allowed = policy(1).unwrap().supported.as_ref();
        let supported = allowed.is_none_or(|a| a.contains(&[48, 105, 688]));
        assert_eq!(choose(&data, &targets, 0), supported.then_some(1));
        targets[1].active = 1;
        assert_eq!(propose(&data, &targets, 0), Some(1));
        targets[1].active = 0;
        targets[0].active = 1;
        assert_eq!(propose(&data, &targets, 0), None);
        targets[0].active = 0;
        targets[1].shared = true;
        assert_eq!(propose(&data, &targets, 0), None);
        targets[1].shared = false;
        targets[0].remaining = Some(0.);
        assert_eq!(propose(&data, &targets, 0), None);
        targets[0].remaining = Some(0.8);
        targets[1].remaining = None;
        assert_eq!(propose(&data, &targets, 0), None);
        targets[1] = candidate(&ling, &shooter);
        assert_eq!(propose(&data, &targets, 0), None);
    }
}
