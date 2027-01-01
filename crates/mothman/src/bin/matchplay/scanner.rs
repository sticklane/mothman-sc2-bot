//! Orbital energy pays for vision first and mining with the surplus.
//! A raw contact can justify a point scan, never a direct attack in fog.
use super::siege_mode::{SIEGED_TANK as SIEGED, can_hit, ready};
use mothman::{
    actions::Target,
    arbitration::Intent,
    scheduler::Candidate,
    world::{Unit, UnitData, World},
};
use std::num::NonZeroU32;

pub(super) const SCAN: u32 = 399;
pub(super) const CALL_MULE: u32 = 171;
const MULE: u32 = 268;
const ORBITAL: u32 = 132;
const ENERGY: f32 = 50.;

#[cfg(test)]
pub(super) fn propose(
    world: &World,
    previous: Option<&World>,
    data: &UnitData,
    external: &mut Vec<Candidate>,
) {
    propose_with_cloak(world, previous, data, false, false, external);
}

#[cfg(test)]
pub(super) fn propose_with_cloak(
    world: &World,
    previous: Option<&World>,
    data: &UnitData,
    cloak_threat: bool,
    recent_scan: bool,
    external: &mut Vec<Candidate>,
) {
    propose_with_recon(
        world,
        previous,
        data,
        cloak_threat,
        recent_scan,
        false,
        None,
        None,
        external,
    );
}

#[cfg(test)]
#[allow(clippy::too_many_arguments)]
pub(super) fn propose_with_recon(
    world: &World,
    previous: Option<&World>,
    data: &UnitData,
    cloak_threat: bool,
    recent_scan: bool,
    recent_info_scan: bool,
    blocked_pad: Option<(f32, f32)>,
    info_scan: Option<((f32, f32), f32)>,
    external: &mut Vec<Candidate>,
) {
    propose_with_recon_schedule(
        world,
        previous,
        data,
        cloak_threat,
        recent_scan,
        recent_info_scan,
        false,
        blocked_pad,
        info_scan,
        external,
    );
}

/// Orbital energy arbitration order:
/// cloak/burrow reveal, then blocked-expansion-pad reveal, then fogged Siege Tank reveal,
/// then MacroMeta v4 learned info-scan on dark `active_recon_target`, then MULE
/// (holding 50e reserve when cloak/artillery threat is active). When `scheduled_info_scan`
/// is armed (2+ Orbitals, >= 5:30, no cloak threat, >= 80s since last scan), one 50e pro
/// info-scan fires cleanly before MULEs resume; otherwise surplus energy (>= 75e/100e)
/// is required so early MULE economy is never starved.
#[allow(clippy::too_many_arguments)]
pub(super) fn propose_with_recon_schedule(
    world: &World,
    previous: Option<&World>,
    data: &UnitData,
    cloak_threat: bool,
    recent_scan: bool,
    recent_info_scan: bool,
    scheduled_info_scan: bool,
    blocked_pad: Option<(f32, f32)>,
    info_scan: Option<((f32, f32), f32)>,
    external: &mut Vec<Candidate>,
) {
    let Some(orbital) = ready_orbital(world, external) else {
        return;
    };
    let (ability, target, value) = if !recent_scan
        && let Some((x, y)) = cloak_scan_point(world, data)
    {
        (SCAN, Target::Point { x, y }, 3)
    } else if !recent_scan && let Some((x, y)) = blocked_pad_scan_point(world, data, blocked_pad) {
        (SCAN, Target::Point { x, y }, 3)
    } else if let Some(enemy) = scan_target(world, previous, data) {
        (
            SCAN,
            Target::Point {
                x: enemy.x,
                y: enemy.y,
            },
            2,
        )
    } else if !recent_scan
        && !recent_info_scan
        && let Some((x, y)) =
            info_scan_point(world, orbital, cloak_threat, scheduled_info_scan, info_scan)
    {
        (SCAN, Target::Point { x, y }, 2)
    } else if let Some(patch) = mineral_target(
        world,
        orbital,
        cloak_threat || blocked_pad_awaiting_scan(world, blocked_pad),
    ) {
        (CALL_MULE, Target::Unit(patch), 1)
    } else {
        return;
    };
    external.push(Candidate {
        source: 3,
        intent: Intent::Routine,
        ability,
        tags: vec![orbital.tag],
        target,
        value,
        events: NonZeroU32::MIN,
    });
}

fn blocked_pad_awaiting_scan(world: &World, blocked_pad: Option<(f32, f32)>) -> bool {
    let Some((bx, by)) = blocked_pad else {
        return false;
    };
    if !bx.is_finite() || !by.is_finite() {
        return false;
    }
    let covered_by_scan = world.effects.iter().any(|s| {
        s.id == 6
            && s.positions
                .iter()
                .any(|&(sx, sy)| (sx - bx).hypot(sy - by) <= 10.0)
    });
    let covered_by_detector = world.allies.values().any(|a| {
        matches!(a.kind, 23 | 56 | 66 | 82 | 99 | 129 | 1911 | 1912)
            && a.health > 0.0
            && a.progress >= 1.0
            && !a.hallucination
            && !world.dead_units.contains(&a.tag)
            && (a.x - bx).hypot(a.y - by) <= 10.5
    });
    !covered_by_scan && !covered_by_detector
}

fn blocked_pad_scan_point(
    world: &World,
    data: &UnitData,
    blocked_pad: Option<(f32, f32)>,
) -> Option<(f32, f32)> {
    if !blocked_pad_awaiting_scan(world, blocked_pad) {
        return None;
    }
    let (bx, by) = blocked_pad?;
    // Only spend 50e on Orbital Scan once an armed ground clearer is within 18t of
    // the blocked pad so the revealed burrowed unit/tumor can actually be killed (#701).
    let armed_ground_nearby = world.allies.values().any(|a| {
        a.health > 0.0
            && a.progress >= 1.0
            && !a.hallucination
            && !a.flying
            && !mothman::perception::worker(a)
            && !world.dead_units.contains(&a.tag)
            && (a.x - bx).hypot(a.y - by) <= 18.0
            && data
                .units
                .get(&a.kind)
                .is_some_and(|k| !k.structure && mothman::perception::ground_range(a, k) > 0.0)
    });
    armed_ground_nearby.then_some((bx, by))
}

fn info_scan_point(
    world: &World,
    orbital: &Unit,
    cloak_threat: bool,
    scheduled_info_scan: bool,
    info_scan: Option<((f32, f32), f32)>,
) -> Option<(f32, f32)> {
    let ((rx, ry), prob) = info_scan?;
    if world.tick < mothman::local::macro_meta::MACRO_META_MIN_TICK
        || !rx.is_finite()
        || !ry.is_finite()
        || prob < 0.42
    {
        return None;
    }
    // Skip info-scan whenever allied units/multiprong already give live vision or active scan.
    if world.visibility(rx, ry) == Some(2) {
        return None;
    }
    let covered_by_scan = world.effects.iter().any(|s| {
        s.id == 6
            && s.positions
                .iter()
                .any(|&(sx, sy)| (sx - rx).hypot(sy - ry) <= 13.0)
    });
    if covered_by_scan {
        return None;
    }
    // Never starve MULE economy or combat scan reserves on non-cloak info scans:
    // allow a single scheduled 50e pro info-scan once 2+ Orbitals are online (>= 5:30)
    // and recon has been stale (>= 80s); otherwise require surplus energy.
    let min_energy = if cloak_threat {
        2.5 * ENERGY
    } else if scheduled_info_scan && world.tick >= 7392 && prob >= 0.45 {
        ENERGY
    } else if prob >= 0.65 {
        1.5 * ENERGY
    } else {
        2.0 * ENERGY
    };
    (orbital.energy >= min_energy).then_some((rx, ry))
}

/// Emergency scan-only proposal for Terran profiles without `support_tech` (e.g. rush profiles)
/// that still possess an Orbital Command when an undetected cloaked/burrowed unit attacks.
pub(super) fn propose_cloak_scan_only(
    world: &World,
    data: &UnitData,
    recent_scan: bool,
    external: &mut Vec<Candidate>,
) {
    if recent_scan {
        return;
    }
    let Some(orbital) = ready_orbital(world, external) else {
        return;
    };
    let Some((x, y)) = cloak_scan_point(world, data) else {
        return;
    };
    external.push(Candidate {
        source: 3,
        intent: Intent::Routine,
        ability: SCAN,
        tags: vec![orbital.tag],
        target: Target::Point { x, y },
        value: 3,
        events: NonZeroU32::MIN,
    });
}

fn ready_orbital<'a>(world: &'a World, external: &[Candidate]) -> Option<&'a Unit> {
    world
        .allies
        .values()
        .filter(|u| {
            u.kind == ORBITAL
                && !u.flying
                && !u.lifted()
                && u.health > 0.
                && u.progress >= 1.
                && u.energy >= ENERGY
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && !external.iter().any(|c| c.tags.contains(&u.tag))
        })
        .max_by(|a, b| a.energy.total_cmp(&b.energy).then(b.tag.cmp(&a.tag)))
}

fn cloak_scan_point(world: &World, data: &UnitData) -> Option<(f32, f32)> {
    if let Some(enemy) = cloak_scan_target(world, data) {
        return Some((enemy.x, enemy.y));
    }
    // SC2 omits undetected LurkerMPBurrowed (503) completely from raw_data.units and only
    // emits EffectId == 12 (LurkerSpines) where positions[0] is the burrowed Lurker origin (#445).
    for eff in &world.effects {
        if eff.id != 12 || eff.alliance == 1 {
            continue;
        }
        let Some(&(lx, ly)) = eff.positions.first() else {
            continue;
        };
        let covered_by_scan = world.effects.iter().any(|s| {
            s.id == 6
                && s.positions
                    .iter()
                    .any(|&(sx, sy)| (sx - lx).hypot(sy - ly) <= 10.0)
        });
        if covered_by_scan {
            continue;
        }
        let covered_by_detector = world.allies.values().any(|a| {
            matches!(a.kind, 23 | 56 | 66 | 82 | 99 | 129 | 1911 | 1912)
                && a.health > 0.0
                && a.progress >= 1.0
                && !a.hallucination
                && !world.dead_units.contains(&a.tag)
                && (a.x - lx).hypot(a.y - ly) <= 10.5
        });
        if covered_by_detector {
            continue;
        }
        let threatens_ally = world.allies.values().any(|a| {
            a.health > 0.0
                && !a.hallucination
                && !world.dead_units.contains(&a.tag)
                && (eff
                    .positions
                    .iter()
                    .any(|&(px, py)| (a.x - px).hypot(a.y - py) <= 14.0)
                    || ((a.x - lx).hypot(a.y - ly) <= 24.0
                        && (mothman::perception::town_hall(a, world)
                            || data.units.get(&a.kind).is_some_and(|k| {
                                !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0)
                            }))))
        });
        if threatens_ally {
            return Some((lx, ly));
        }
    }
    None
}

fn cloak_scan_target<'a>(world: &'a World, data: &UnitData) -> Option<&'a Unit> {
    world
        .hidden_enemies
        .values()
        .chain(world.enemies.values())
        .filter(|e| {
            let hidden_threat = e.cloak == 1
                || (e.is_burrowed
                    && e.cloak != 2
                    && (e.cloak == 0 || matches!(e.kind, 498 | 499 | 500 | 502 | 503 | 504 | 911)));
            hidden_threat
                && !e.hallucination
                && !world.dead_units.contains(&e.tag)
                && !world.effects.iter().any(|eff| {
                    eff.id == 6
                        && eff
                            .positions
                            .iter()
                            .any(|&(sx, sy)| (sx - e.x).hypot(sy - e.y) <= 10.0)
                })
                && world.allies.values().any(|a| {
                    a.health > 0.0
                        && !a.hallucination
                        && !world.dead_units.contains(&a.tag)
                        && (a.x - e.x).hypot(a.y - e.y) <= 24.0
                        && (mothman::perception::town_hall(a, world)
                            || data.units.get(&a.kind).is_some_and(|k| {
                                !k.structure && (k.ground_range > 0.0 || k.air_range > 0.0)
                            }))
                })
        })
        .min_by_key(|e| e.tag)
}

fn scan_target<'a>(
    world: &'a World,
    previous: Option<&'a World>,
    data: &UnitData,
) -> Option<&'a Unit> {
    let artillery = data.units.get(&SIEGED)?;
    // World only retains visible contacts. A gun that has just left
    // vision can justify a point scan while our artillery can still fire.
    // Never fire on the old tag or reuse an old position after a sighting.
    let lost = previous
        .into_iter()
        .flat_map(|last| last.enemies.values())
        .filter(|e| !world.enemies.contains_key(&e.tag));
    world
        .enemies
        .values()
        .chain(lost)
        .filter(|e| {
            e.kind == SIEGED
                && !e.flying
                && !e.lifted()
                && e.health > 0.
                && !e.hallucination
                && !world.dead_units.contains(&e.tag)
                && matches!(world.visibility(e.x, e.y), Some(0 | 1))
        })
        .filter_map(|enemy| {
            let guns = world
                .allies
                .values()
                .filter(|u| {
                    ready(world, u)
                        && !world.in_defender_zone(u)
                        && can_hit(u, enemy, artillery.ground_range)
                })
                .count();
            (guns > 0).then_some((guns, enemy))
        })
        .max_by(|(x, a), (y, b)| x.cmp(y).then(b.tag.cmp(&a.tag)))
        .map(|(_, target)| target)
}

fn mineral_target(world: &World, orbital: &Unit, cloak_threat: bool) -> Option<u64> {
    // Preserve a scan when enemy artillery is in view or cloak/burrow threats have been observed.
    if orbital.energy < 2. * ENERGY
        && (cloak_threat || world.enemies.values().any(|e| matches!(e.kind, 32 | 33)))
    {
        return None;
    }
    let line = mothman::perception::MINERAL_RADIUS;
    world
        .neutral
        .values()
        .filter(|p| {
            p.tag != 0
                && p.mineral_contents > 0
                && !world.dead_units.contains(&p.tag)
                && f64::from((p.x - orbital.x).hypot(p.y - orbital.y)) <= line
                && world.visibility(p.x, p.y) == Some(2)
                && !world
                    .enemies
                    .values()
                    .any(|e| f64::from((e.x - p.x).hypot(e.y - p.y)) <= line)
                && !world
                    .allies
                    .values()
                    .any(|u| u.kind == MULE && u.orders.iter().any(|o| o.targets_unit(p.tag)))
        })
        .max_by_key(|p| (p.mineral_contents, std::cmp::Reverse(p.tag)))
        .map(|p| p.tag)
}

#[cfg(test)]
mod tests {
    use super::*;
    use mothman::world::{Order, UnitType};

    fn unit(tag: u64, kind: u32, x: f32) -> Unit {
        Unit {
            tag,
            kind,
            x,
            health: 100.,
            progress: 1.,
            ..Unit::default()
        }
    }

    fn line() -> World {
        // Visible row with the artillery contact and one unseen patch in fog.
        let mut image = vec![8, 8, 18, 4, 8, 32, 16, 1, 26, 32];
        image.extend([2; 32]);
        image[10 + 6] = 1;
        image[10 + 25] = 1;
        for field in [1, 3, 5, 3, 10] {
            image.splice(0..0, [field << 3 | 2, image.len() as u8]);
        }
        let mut world = World::decode(&image, 1).unwrap();
        world.allies.insert(
            1,
            Unit {
                energy: ENERGY,
                ..unit(1, ORBITAL, 0.)
            },
        );
        for (tag, x, minerals) in [
            (2, 2., 0),
            (3, 3., 800),
            (4, 4., 1500),
            (5, 5., 1500),
            (6, 6., 1700),
            (7, 15., 2000),
        ] {
            world.neutral.insert(
                tag,
                Unit {
                    mineral_contents: minerals,
                    ..unit(tag, 341, x)
                },
            );
        }
        world
    }

    #[test]
    fn use_one_visible_unclaimed_patch_with_costed_orders() {
        let mut world = line();
        let mut external = Vec::new();
        let data = UnitData::default();
        propose(&world, None, &data, &mut external);
        propose(&world, None, &data, &mut external);
        assert_eq!(external.len(), 1);
        assert_eq!(external[0].ability, CALL_MULE);
        assert!(external[0].intent.metered());
        assert_eq!(external[0].tags, [1]);
        assert_eq!(external[0].target, Target::Unit(4));

        // When cloak_threat is active and Orbital has < 100 energy, reserve 50 energy over MULE,
        // and immediately scan an active cloaked/burrowed threat near our army.
        external.clear();
        propose_with_cloak(&world, None, &data, true, false, &mut external);
        assert!(
            external.is_empty(),
            "should hold >= 50 energy over MULE under cloak threat"
        );
        let mut dt = unit(99, 76, 3.);
        dt.cloak = 1;
        world.enemies.insert(99, dt);
        propose_with_cloak(&world, None, &data, true, false, &mut external);
        assert_eq!(external.len(), 1);
        assert_eq!(external[0].ability, SCAN);
        assert_eq!(external[0].target, Target::Point { x: 3., y: 0. });
        world.enemies.remove(&99);
        world.allies.insert(
            10,
            Unit {
                orders: vec![Order::unit(0, 4)],
                ..unit(10, MULE, 2.)
            },
        );
        assert_eq!(mineral_target(&world, &world.allies[&1], false), Some(5));
        world.enemies.insert(11, unit(11, 48, 4.));
        assert_eq!(mineral_target(&world, &world.allies[&1], false), None);
        world.enemies.clear();
        world.allies.get_mut(&1).unwrap().energy = ENERGY - 1.;
        external.clear();
        propose(&world, None, &data, &mut external);
        assert!(external.is_empty());
    }

    #[test]
    fn scan_only_at_a_lost_contact_that_our_guns_can_engage() {
        let mut world = line();
        let mut data = UnitData::default();
        data.units.insert(
            SIEGED,
            UnitType {
                ground_range: 13.,
                ..UnitType::default()
            },
        );
        let mut last = World::default();
        last.enemies.insert(12, unit(12, SIEGED, 25.));
        world.allies.insert(13, unit(13, SIEGED, 16.));
        let mut orders = vec![];
        propose(&world, Some(&last), &data, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, SCAN);
        assert_eq!(orders[0].target, Target::Point { x: 25., y: 0. });
        world.dead_units.push(12);
        assert!(scan_target(&world, Some(&last), &data).is_none());
        world.dead_units.clear();
        world.enemies.insert(12, unit(12, SIEGED, 24.));
        assert!(scan_target(&world, Some(&last), &data).is_none());
        world.enemies.clear();
        world.allies.remove(&13);
        assert!(scan_target(&world, Some(&last), &data).is_none());
    }

    #[test]
    fn keep_one_scan_for_artillery_and_spend_it_before_calling_a_mule() {
        let mut world = line();
        let mut data = UnitData::default();
        data.units.insert(
            SIEGED,
            UnitType {
                ground_range: 13.,
                ..Default::default()
            },
        );
        world.enemies.insert(12, unit(12, SIEGED, 25.));
        let mut orders = Vec::new();
        propose(&world, None, &data, &mut orders);
        assert!(orders.is_empty());
        world.allies.get_mut(&1).unwrap().energy = 2. * ENERGY;
        propose(&world, None, &data, &mut orders);
        assert_eq!(orders[0].ability, CALL_MULE);
        orders.clear();
        world.allies.insert(13, unit(13, SIEGED, 16.));
        propose(&world, None, &data, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, SCAN);
        assert_eq!(orders[0].target, Target::Point { x: 25., y: 0. });
    }

    #[test]
    fn scans_hidden_display_type_3_dt_and_burrowed_widow_mine_end_to_end() {
        use prost::Message;

        #[derive(Message)]
        struct PPoint {
            #[prost(float, tag = "1")]
            x: f32,
            #[prost(float, tag = "2")]
            y: f32,
        }
        #[derive(Message)]
        struct PUnit {
            #[prost(int32, tag = "1")]
            display_type: i32,
            #[prost(int32, tag = "2")]
            alliance: i32,
            #[prost(uint64, tag = "3")]
            tag: u64,
            #[prost(uint32, tag = "4")]
            kind: u32,
            #[prost(int32, tag = "5")]
            owner: i32,
            #[prost(message, optional, tag = "6")]
            pos: Option<PPoint>,
            #[prost(float, tag = "9")]
            progress: f32,
            #[prost(uint32, tag = "10")]
            cloak: u32,
            #[prost(float, tag = "14")]
            health: f32,
            #[prost(float, tag = "17")]
            energy: f32,
            #[prost(bool, tag = "21")]
            is_burrowed: bool,
        }
        #[derive(Message)]
        struct PRaw {
            #[prost(message, repeated, tag = "2")]
            units: Vec<PUnit>,
        }
        #[derive(Message)]
        struct PObs {
            #[prost(message, optional, tag = "5")]
            raw: Option<PRaw>,
            #[prost(uint32, tag = "9")]
            tick: u32,
        }
        #[derive(Message)]
        struct PRespObs {
            #[prost(message, optional, tag = "3")]
            observation: Option<PObs>,
        }
        #[derive(Message)]
        struct PResp {
            #[prost(message, optional, tag = "10")]
            observation: Option<PRespObs>,
        }

        let encode_case = |enemy: PUnit| {
            PResp {
                observation: Some(PRespObs {
                    observation: Some(PObs {
                        tick: 200,
                        raw: Some(PRaw {
                            units: vec![
                                PUnit {
                                    display_type: 1,
                                    alliance: 1,
                                    tag: 1,
                                    kind: ORBITAL,
                                    owner: 1,
                                    pos: Some(PPoint { x: 10.0, y: 10.0 }),
                                    progress: 1.0,
                                    cloak: 3,
                                    is_burrowed: false,
                                    health: 1500.0,
                                    energy: 100.0,
                                },
                                PUnit {
                                    display_type: 1,
                                    alliance: 1,
                                    tag: 2,
                                    kind: 48,
                                    owner: 1,
                                    pos: Some(PPoint { x: 16.0, y: 10.0 }),
                                    progress: 1.0,
                                    cloak: 3,
                                    is_burrowed: false,
                                    health: 45.0,
                                    energy: 0.0,
                                },
                                enemy,
                            ],
                        }),
                    }),
                }),
            }
            .encode_to_vec()
        };

        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.0,
                ..Default::default()
            },
        );

        // 1. Undetected Dark Templar (76): display_type=3, cloak=1, health=0.0
        let w_dt = World::decode(
            &encode_case(PUnit {
                display_type: 3,
                alliance: 4,
                tag: 90,
                kind: 76,
                owner: 2,
                pos: Some(PPoint { x: 18.5, y: 10.0 }),
                progress: 1.0,
                cloak: 1,
                is_burrowed: false,
                health: 0.0,
                energy: 0.0,
            }),
            1,
        )
        .unwrap();
        assert!(w_dt.enemies.is_empty());
        assert_eq!(w_dt.hidden_enemies.len(), 1);
        let mut orders = Vec::new();
        propose_with_cloak(&w_dt, None, &data, true, false, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, SCAN);
        assert_eq!(orders[0].target, Target::Point { x: 18.5, y: 10.0 });

        // Recent scan guard suppresses duplicate back-to-back scan.
        orders.clear();
        propose_with_cloak(&w_dt, None, &data, true, true, &mut orders);
        assert!(orders.is_empty());

        // 2. Undetected WidowMineBurrowed (500): display_type=3, cloak=0, is_burrowed=true, health=0.0
        let w_wm = World::decode(
            &encode_case(PUnit {
                display_type: 3,
                alliance: 4,
                tag: 91,
                kind: 500,
                owner: 2,
                pos: Some(PPoint { x: 20.0, y: 11.0 }),
                progress: 1.0,
                cloak: 0,
                is_burrowed: true,
                health: 0.0,
                energy: 0.0,
            }),
            1,
        )
        .unwrap();
        assert!(w_wm.enemies.is_empty());
        assert_eq!(w_wm.hidden_enemies.len(), 1);
        orders.clear();
        propose_cloak_scan_only(&w_wm, &data, false, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, SCAN);
        assert_eq!(orders[0].target, Target::Point { x: 20.0, y: 11.0 });

        // 3. Undetected Burrowed Lurker (503) omitted from both enemies and hidden_enemies:
        //    Orbital Command (100 energy) MUST scan EffectId == 12 (LurkerSpines) positions[0] (#445)!
        let mut w_lurk = World::default();
        let mut oc = unit(1, ORBITAL, 10.0);
        oc.y = 10.0;
        oc.energy = 100.0;
        w_lurk.allies.insert(1, oc);
        w_lurk.effects.push(mothman::world::Effect {
            id: 12,
            positions: vec![(16.5, 12.0), (14.5, 11.2), (12.0, 10.5)],
            owner: 2,
            alliance: 4,
            radius: 0.5,
        });
        assert!(w_lurk.enemies.is_empty());
        assert!(w_lurk.hidden_enemies.is_empty());
        orders.clear();
        propose_with_cloak(&w_lurk, None, &data, false, false, &mut orders);
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, SCAN);
        assert_eq!(orders[0].target, Target::Point { x: 16.5, y: 12.0 });

        // Friendly Lurker spines (alliance == 1) must NEVER trigger a scan.
        w_lurk.effects[0].alliance = 1;
        orders.clear();
        propose_with_cloak(&w_lurk, None, &data, false, false, &mut orders);
        assert!(orders.is_empty());
    }

    #[test]
    fn scans_blocked_pad_and_dark_info_recon_respecting_vision_and_cloak_reserve() {
        let mut world = line();
        world.tick = 7000;
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                ground_range: 5.0,
                ..Default::default()
            },
        );
        let mut orders = Vec::new();

        // 1a. Blocked pad with NO armed ground unit within 18t holds 50e scan reserve instead
        //     of wasting Scan (or spending it on MULE) before clearers arrive (#701).
        propose_with_recon(
            &world,
            None,
            &data,
            false,
            false,
            false,
            Some((25.0, 0.0)),
            None,
            &mut orders,
        );
        assert!(
            orders.is_empty(),
            "must hold 50e scan reserve until armed clearer arrives within 18t: {orders:?}"
        );

        // 1b. Once an armed Marine arrives within 18t of blocked pad (25, 0), fire immediate 50e Scan.
        world.allies.insert(50, unit(50, 48, 14.0));
        propose_with_recon(
            &world,
            None,
            &data,
            false,
            false,
            false,
            Some((25.0, 0.0)),
            None,
            &mut orders,
        );
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, SCAN);
        assert_eq!(orders[0].target, Target::Point { x: 25.0, y: 0.0 });
        world.allies.remove(&50);

        // 2a. At 50 energy without surplus, dark recon yields to MULE economy first.
        orders.clear();
        propose_with_recon(
            &world,
            None,
            &data,
            false,
            false,
            false,
            None,
            Some(((25.0, 0.0), 0.65)),
            &mut orders,
        );
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, CALL_MULE);

        // 2b. At surplus energy (>= 100e), dark recon triggers info scan unless on info-scan cooldown.
        world.allies.get_mut(&1).unwrap().energy = 2.0 * ENERGY;
        orders.clear();
        propose_with_recon(
            &world,
            None,
            &data,
            false,
            false,
            true,
            None,
            Some(((25.0, 0.0), 0.65)),
            &mut orders,
        );
        assert_eq!(orders.len(), 1);
        assert_eq!(
            orders[0].ability, CALL_MULE,
            "info-scan cooldown must route surplus orbital energy to MULE"
        );
        orders.clear();
        propose_with_recon(
            &world,
            None,
            &data,
            false,
            false,
            false,
            None,
            Some(((25.0, 0.0), 0.65)),
            &mut orders,
        );
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, SCAN);
        assert_eq!(orders[0].target, Target::Point { x: 25.0, y: 0.0 });

        // 3. Visible recon node (x=10 has visibility=2) skips info scan and calls MULE instead.
        orders.clear();
        propose_with_recon(
            &world,
            None,
            &data,
            false,
            false,
            false,
            None,
            Some(((10.0, 0.0), 0.85)),
            &mut orders,
        );
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, CALL_MULE);

        // 4. Active cloak_threat holds scan reserve over info scan below 125e (calling MULE at 100e),
        //    and spends surplus info scan once energy >= 125e.
        world.allies.get_mut(&1).unwrap().energy = ENERGY;
        orders.clear();
        propose_with_recon(
            &world,
            None,
            &data,
            true,
            false,
            false,
            None,
            Some(((25.0, 0.0), 0.85)),
            &mut orders,
        );
        assert!(orders.is_empty(), "must reserve 50e under cloak threat");
        world.allies.get_mut(&1).unwrap().energy = 2.5 * ENERGY;
        propose_with_recon(
            &world,
            None,
            &data,
            true,
            false,
            false,
            None,
            Some(((25.0, 0.0), 0.85)),
            &mut orders,
        );
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, SCAN);

        // 5. Scheduled pro info-scan (>= 5:30, no cloak threat) fires at 50e once stale,
        //    so Terran first info-scan happens on time (~5:30-7:00) without starving early MULEs.
        world.tick = 7400;
        world.allies.get_mut(&1).unwrap().energy = ENERGY;
        orders.clear();
        propose_with_recon_schedule(
            &world,
            None,
            &data,
            false,
            false,
            false,
            true,
            None,
            Some(((25.0, 0.0), 0.50)),
            &mut orders,
        );
        assert_eq!(orders.len(), 1);
        assert_eq!(orders[0].ability, SCAN);
        assert_eq!(orders[0].target, Target::Point { x: 25.0, y: 0.0 });
    }
}
