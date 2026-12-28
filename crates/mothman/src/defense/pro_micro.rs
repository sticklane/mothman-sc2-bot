//! Learned choices for routine contacts. The regular combat controller owns
//! lethal volleys, escape, spell readiness and required movement.
use super::*;
use crate::actions::Target;
use serde::Deserialize;
use std::collections::HashMap;
use std::sync::OnceLock;

#[derive(Deserialize)]
struct Layer {
    w: Vec<Vec<f32>>,
    b: Vec<f32>,
}

#[derive(Deserialize)]
struct Policy {
    kinds: Vec<u32>,
    race: Vec<i8>,
    encoder: Layer,
    heads: [Layer; 3],
}

fn model() -> &'static Policy {
    static NET: OnceLock<Policy> = OnceLock::new();
    NET.get_or_init(|| {
        let net: Policy =
            serde_json::from_str(include_str!("pro_micro.json")).expect("embedded micro policy");
        #[cfg(feature = "drill-feedback")]
        let net = Policy {
            heads: serde_json::from_str(include_str!("pro_feedback.json")).expect("drill heads"),
            ..net
        };
        net
    })
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Choice {
    Target,
    Attack,
    Close,
    Back,
    Side,
    Hold,
    Blink,
}
const ACTIONS: [Choice; 7] = [
    Choice::Target,
    Choice::Attack,
    Choice::Close,
    Choice::Back,
    Choice::Side,
    Choice::Hold,
    Choice::Blink,
];

impl Policy {
    // The three one-hot vectors select columns of the first weight matrix.
    fn scores(&self, actor: usize, foe: usize, prior: usize, shape: [f32; 10]) -> Option<[f32; 7]> {
        let head = self.heads.get(self.race[actor] as usize)?;
        let n = self.kinds.len();
        let mut h = [0.; 32];
        for (i, row) in self.encoder.w.iter().enumerate() {
            let bias = self.encoder.b[i] + row[actor] + row[n + foe] + row[2 * n + prior];
            h[i] = row[2 * n + 6..]
                .iter()
                .zip(shape)
                .fold(bias, |s, (w, x)| s + w * x)
                .max(0.);
        }
        Some(std::array::from_fn(|i| {
            head.w[i]
                .iter()
                .zip(h)
                .fold(head.b[i], |s, (w, x)| s + w * x)
        }))
    }
}

// A paired drill only establishes a preference between the two tested
// actions. Preserve every other prediction and any ongoing engagement.
#[cfg(feature = "drill-choices")]
fn first_attack(
    choice: Choice,
    prior: usize,
    actor: u32,
    nearest: u32,
    votes: &[[u32; 3]],
) -> Choice {
    if prior == 0
        && choice == Choice::Attack
        && votes
            .iter()
            .any(|&[a, e, count]| a == actor && e == nearest && count > 0)
    {
        Choice::Target
    } else {
        choice
    }
}

#[derive(Default)]
pub(crate) struct History(HashMap<u64, (u32, usize)>);
impl History {
    pub(super) fn expire(&mut self, tick: u32) {
        self.0
            .retain(|_, (t, _)| tick.checked_sub(*t).is_some_and(|dt| dt <= 36));
    }

    pub(crate) fn accepted(&mut self, tick: u32, ability: u32, target: Target, tags: &[u64]) {
        let prior = match ability {
            ATTACK | 3674 if matches!(target, Target::Unit(_)) => 1,
            ATTACK | 3674 => 2,
            MOVE | 3794 => 3,
            18 | 3793 => 4,
            3687 | 1442 => 5,
            _ => 0,
        };
        for tag in tags {
            self.0.insert(*tag, (tick, prior));
        }
    }

    fn decide<'a>(&self, frame: &FramePerception<'a>, unit: &Unit) -> Option<(Choice, &'a Unit)> {
        let net = model();
        let actor = net.kinds.binary_search(&unit.kind).ok()?;
        if net.race[actor] < 0 {
            return None;
        }
        let mut foes = frame.query_radius(Units::Enemies, unit.x, unit.y, 12.);
        foes.retain(|u| {
            u.health > 0.
                && !u.hallucination
                && u.cloak != 1
                && crate::perception::enemy_visible(frame.world, u)
                && net.kinds.binary_search(&u.kind).is_ok()
        });
        let p = xy(unit);
        let nearest = foes.iter().copied().min_by(|a, b| by_distance(p, a, b))?;
        let shape = geometry(
            p,
            nearest,
            frame
                .query_radius(Units::Allies, unit.x, unit.y, 12.)
                .into_iter()
                .filter(|a| {
                    a.tag != unit.tag
                        && a.health > 0.
                        && !a.hallucination
                        && net.kinds.binary_search(&a.kind).is_ok()
                }),
            &foes,
        );
        let prior = self
            .0
            .get(&unit.tag)
            .filter(|(t, _)| frame.world.tick.checked_sub(*t).is_some_and(|dt| dt <= 36))
            .map_or(0, |p| p.1);
        let logits = net.scores(
            actor,
            net.kinds.binary_search(&nearest.kind).ok()?,
            prior,
            shape,
        )?;
        let i = (0..logits.len()).max_by(|a, b| logits[*a].total_cmp(&logits[*b]))?;
        let choice = ACTIONS[i];
        #[cfg(feature = "drill-choices")]
        let choice = {
            static VOTES: OnceLock<Vec<[u32; 3]>> = OnceLock::new();
            let votes = VOTES.get_or_init(|| {
                serde_json::from_str(include_str!("pro_choices.json")).expect("drill choices")
            });
            first_attack(choice, prior, unit.kind, nearest.kind, votes)
        };
        Some((choice, nearest))
    }

    pub(super) fn attack_move(&self, frame: &FramePerception<'_>, unit: &Unit) -> bool {
        matches!(self.decide(frame, unit), Some((Choice::Attack, _)))
    }

    pub(super) fn step_between_shots(
        &self,
        frame: &FramePerception<'_>,
        data: &UnitData,
        map: &MapInfo,
        unit: &Unit,
        hazards: &[Hazard],
    ) -> Option<Proposal> {
        let kind = data.units.get(&unit.kind)?;
        if unit.flying
            || kind.ground_range <= 1.
            || unit.cooldown <= READY_COOLDOWN
            || unit.orders.len() > 1
            || unit
                .orders
                .first()
                .is_some_and(|o| !matches!(o.ability, ATTACK | 3674))
        {
            return None;
        }
        let (choice, foe) = self.decide(frame, unit)?;
        if !matches!(choice, Choice::Back | Choice::Side)
            || foe.flying
            || !in_reach(unit, kind, foe)
            || !in_reach(foe, data.units.get(&foe.kind)?, unit)
        {
            return None;
        }
        let start = xy(unit);
        let axis = direction(xy(foe), start);
        let reach = f64::from(kind.ground_range + unit.radius + foe.radius);
        let stride =
            f64::from(kind.movement_speed * (unit.cooldown - READY_COOLDOWN) / 16.).min(STRIDE);
        if stride < f64::from(unit.radius) {
            return None;
        }
        let angles: &[f64] = if choice == Choice::Back {
            &[0.]
        } else {
            &[FRAC_PI_8 * 4., -FRAC_PI_8 * 4.]
        };
        let dest = angles
            .iter()
            .map(|offset| step(start, axis + offset, stride))
            .find(|&p| {
                distance_sq(p, xy(foe)) <= reach * reach
                    && map.walkable(start, p)
                    && opens_hazards(start, p, unit, hazards)
                    && clear_footprint(frame.world, data, p)
                    && frame
                        .query_radius(
                            Units::Allies,
                            p.0 as f32,
                            p.1 as f32,
                            unit.radius + frame.max_ally_radius,
                        )
                        .iter()
                        .all(|a| {
                            a.tag == unit.tag
                                || a.flying
                                || distance_sq(p, xy(a))
                                    >= f64::from(a.radius + unit.radius).powi(2)
                        })
            })?;
        Some(move_proposal(vec![unit.tag], dest))
    }
}

/// Check the straight path to the point used by the automatic order. Preserve
/// the regular shot when a hazard can reach either end of the local contact
/// or overlaps the shooter's footprint along the path.
pub(super) fn point_attack_clear(actor: &Unit, target: Point, hazards: &[Hazard]) -> bool {
    if hazards.is_empty() {
        return true;
    }
    let point = match actor.orders.first() {
        Some(order) => {
            let Some((x, y)) = order.point else {
                return false;
            };
            (f64::from(x), f64::from(y))
        }
        None => target,
    };
    let start = xy(actor);
    // Allow room for one local combat step at either end, even when the
    // currently sampled center is outside the hazard.
    let local_clear = hazards.iter().all(|hazard| {
        let reach = (hazard.radius + f64::from(actor.radius) + STRIDE).powi(2);
        distance_sq(start, hazard.point) > reach && distance_sq(point, hazard.point) > reach
    });
    local_clear && (start == point || opens_hazards(start, point, actor, hazards))
}

fn geometry<'a>(
    p: Point,
    nearest: &Unit,
    friends: impl Iterator<Item = &'a Unit>,
    foes: &[&Unit],
) -> [f32; 10] {
    let (dx, dy) = (xy(nearest).0 - p.0, xy(nearest).1 - p.1);
    let (mut support, mut front, mut packed, mut workers) = (0, 0, 0, 0);
    let worker = |u: &Unit| matches!(u.kind, 45 | 84 | 104);
    for u in friends {
        support += usize::from(!worker(u));
        workers += usize::from(worker(u));
        packed += usize::from(distance_sq(p, xy(u)) <= 9.);
        front += usize::from((xy(u).0 - p.0) * dx + (xy(u).1 - p.1) * dy > 0.);
    }
    let n = foes.len();
    let scale = |k: usize| (k as f32).ln_1p() / 4.;
    [
        dx.hypot(dy) as f32 / 12.,
        scale(support),
        scale(n),
        scale(packed),
        scale(workers),
        scale(front),
        scale(foes.iter().filter(|u| distance_sq(p, xy(u)) <= 16.).count()),
        scale(foes.iter().filter(|u| worker(u)).count()),
        scale(foes.iter().filter(|u| u.kind == nearest.kind).count()),
        ((support + 1) as f32 - n as f32) / (support + 1 + n) as f32,
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hazard_blocks_only_the_nearby_shooter() {
        let hazard = Hazard {
            point: (30., 10.),
            radius: 1.5,
        };
        let near = Unit {
            x: 26.,
            y: 10.,
            radius: 0.5,
            ..Default::default()
        };
        let far = Unit {
            x: 10.,
            ..near.clone()
        };
        assert!(point_attack_clear(
            &far,
            (15., 10.),
            std::slice::from_ref(&hazard)
        ));
        assert!(!point_attack_clear(&near, (21., 10.), &[hazard]));
    }

    #[test]
    fn point_attack_preserves_margin_around_the_destination() {
        let actor = Unit {
            radius: 0.5,
            ..Default::default()
        };
        let hazard = Hazard {
            point: (9., 3.),
            radius: 1.0,
        };
        assert!(!point_attack_clear(&actor, (9., 0.), &[hazard]));
    }

    #[test]
    fn point_attack_checks_the_whole_route_and_the_shooter_footprint() {
        let small = Unit {
            radius: 0.25,
            ..Default::default()
        };
        let large = Unit {
            radius: 0.75,
            ..small.clone()
        };
        let storm = Hazard {
            point: (5., 0.),
            radius: 1.0,
        };
        assert!(!point_attack_clear(&small, (10., 0.), &[storm]));
        let beside_route = Hazard {
            point: (5., 1.5),
            radius: 1.0,
        };
        assert!(point_attack_clear(
            &small,
            (10., 0.),
            std::slice::from_ref(&beside_route)
        ));
        assert!(!point_attack_clear(&large, (10., 0.), &[beside_route]));
    }

    #[test]
    fn keeping_an_existing_point_attack_checks_its_own_path() {
        let actor = Unit {
            radius: 0.5,
            orders: vec![Order {
                ability: ATTACK,
                point: Some((10., 0.)),
                ..Default::default()
            }],
            ..Default::default()
        };
        let hazard = Hazard {
            point: (5., 0.),
            radius: 1.0,
        };
        assert!(!point_attack_clear(&actor, (0., 10.), &[hazard]));
    }

    #[cfg(feature = "drill-choices")]
    #[test]
    fn local_evidence_only_changes_the_supported_first_attack() {
        let votes = [[1, 2, 3]];
        let attack = |a, e| first_attack(Choice::Attack, 0, a, e, &votes);
        assert_eq!(attack(1, 2), Choice::Target);
        assert_eq!(attack(2, 1), Choice::Attack);
        assert_eq!(
            first_attack(Choice::Attack, 1, 1, 2, &votes),
            Choice::Attack
        );
        assert_eq!(first_attack(Choice::Back, 0, 1, 2, &votes), Choice::Back);
        assert_eq!(first_attack(Choice::Attack, 0, 1, 2, &[]), Choice::Attack);
    }

    #[test]
    fn history_tracks_recipients_and_forgets_stale_and_future_commands() {
        let mut history = History::default();
        history.accepted(12, ATTACK, Target::Unit(99), &[1, 2]);
        history.accepted(15, MOVE, Target::Point { x: 3., y: 4. }, &[1]);
        history.expire(48);
        assert_eq!(history.0[&1], (15, 3));
        assert_eq!(history.0[&2], (12, 1));
        history.expire(49);
        assert!(!history.0.contains_key(&2));
        history.expire(0);
        assert!(history.0.is_empty());
    }

    #[test]
    fn contact_geometry_counts_workers_separately() {
        let unit = |x, kind| Unit {
            x,
            kind,
            ..Default::default()
        };
        let friends = [unit(2., 45), unit(-5., 48)];
        let (a, b) = (unit(3., 105), unit(6., 105));
        let v = geometry((0., 0.), &a, friends.iter(), &[&a, &b]);
        let one = 2_f32.ln() / 4.;
        let two = 3_f32.ln() / 4.;
        assert_eq!(v, [0.25, one, two, one, one, one, one, 0., two, 0.]);
    }

    #[test]
    fn sparse_inference_matches_dense_one_hot_for_each_race() {
        let net = model();
        let n = net.kinds.len();
        let shape = [0.25, 0., 0.27, 0.17, 0.17, 0.17, 0.17, 0., 0.27, -0.33];
        let foe = net.kinds.binary_search(&105).unwrap();
        assert_eq!(net.race.len(), n);
        assert_eq!(net.encoder.w.len(), 32);
        for (race, kind) in [48, 74, 110].into_iter().enumerate() {
            let actor = net.kinds.binary_search(&kind).unwrap();
            assert_eq!(net.race[actor] as usize, race);
            let mut input = vec![0.; 2 * n + 6];
            input[actor] = 1.;
            input[n + foe] = 1.;
            input[2 * n + 1] = 1.;
            input.extend(shape);
            let dense = |layer: &Layer, x: &[f32]| {
                assert_eq!(layer.w.len(), layer.b.len());
                layer
                    .w
                    .iter()
                    .zip(&layer.b)
                    .map(|(row, b)| {
                        assert_eq!(row.len(), x.len());
                        b + row.iter().zip(x).map(|(a, x)| a * x).sum::<f32>()
                    })
                    .collect::<Vec<_>>()
            };
            let hidden = dense(&net.encoder, &input)
                .into_iter()
                .map(|x| x.max(0.))
                .collect::<Vec<_>>();
            let expected = dense(&net.heads[race], &hidden);
            assert_eq!(expected.len(), 7);
            for (actual, want) in net
                .scores(actor, foe, 1, shape)
                .unwrap()
                .into_iter()
                .zip(expected)
            {
                assert!((actual - want).abs() < 1e-5);
            }
        }
    }
}
