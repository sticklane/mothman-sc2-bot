//! Canonical <= 16-node spatial MapGraph matching `pro_ops_extract.py` (#383 + #389) 1:1.
//! Extracts exact `node_feats [16, 26]`, `global_feats [12]`, and `node_mask [16]` strictly
//! from fog-of-war-only SC2 observations (`World` + `EnemyStructureHistory` + `MapInfo`).

use crate::{
    economy::WorkerRace,
    owm::EnemyStructureHistory,
    transport::game::Sc2Race,
    world::{MapInfo, Unit, UnitData, World},
};
use std::collections::{HashMap, HashSet};

pub const MAX_MAP_NODES: usize = 16;
pub const OPS_NODE_FEAT_DIM: usize = 26;
pub const OPS_GLOBAL_FEAT_DIM: usize = 12;
pub const OPS_NODE_FEAT_DIM_V2: usize = 27;
pub const OPS_GLOBAL_FEAT_DIM_V2: usize = 14;

pub type MapPoint = (f32, f32);

const CLUSTER_RADIUS: f32 = 14.0;
const NODE_RADIUS: f32 = 14.0;
const TRANSIT_RADIUS: f32 = 16.0;
const DEATH_WINDOW_LOOPS: u32 = 336;
const FRESHNESS_WINDOW_LOOPS: f32 = 2688.0;
const MOBILE_MEMORY_LOOPS: u32 = 672;
const PROXY_DIST_THRESH: f32 = 45.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NodeKind {
    OwnMainNat,
    EnemyMainNat,
    Expansion,
    CenterOrTower,
}

#[derive(Clone, Debug)]
pub struct MapNode {
    pub index: usize,
    pub kind: NodeKind,
    pub is_watchtower: bool,
    pub pos: (f32, f32),
    pub dist_own_main: f32,
    pub dist_enemy_main: f32,
    pub init_mineral_patches: u32,
    pub init_gas_total: u32,
    pub last_scouted_tick: Option<u32>,
    pub recent_deaths: Vec<(u32, f32)>,
}

#[derive(Clone, Copy, Debug)]
struct SeenEnemy {
    kind: u32,
    pos: (f32, f32),
    val: f32,
    last_tick: u32,
    is_worker: bool,
    is_ground_sustain: bool,
    is_aa_radar: bool,
    is_transit: bool,
}

/// Live fog-of-war spatial map graph feeding `OpsPointer` (`node_feats [16, 26]`,
/// `global_feats [12]`, `node_mask [16]`) and operational squad/rally/transport planners.
pub struct MapGraph {
    own_race: WorkerRace,
    enemy_race: Option<Sc2Race>,
    own_main: (f32, f32),
    enemy_main: (f32, f32),
    nodes: Vec<MapNode>,
    init_total_patches: u32,
    alive_total_patches: u32,
    seen_enemies: HashMap<u64, SeenEnemy>,
    counted_dead: HashSet<u64>,
    own_army_last: HashMap<u64, ((f32, f32), f32)>,
}

fn dist(a: (f32, f32), b: (f32, f32)) -> f32 {
    (a.0 - b.0).hypot(a.1 - b.1)
}

fn is_townhall(kind: u32) -> bool {
    matches!(kind, 18 | 59 | 86 | 100 | 101 | 130 | 132 | 134)
}

fn is_worker(kind: u32) -> bool {
    matches!(kind, 45 | 84 | 104 | 116)
}

fn is_ground_sustain_static(kind: u32) -> bool {
    matches!(kind, 24 | 66 | 98 | 130 | 1910)
}

fn is_aa_radar_static(kind: u32) -> bool {
    matches!(kind, 23 | 25 | 99)
}

fn is_static_def(kind: u32) -> bool {
    is_ground_sustain_static(kind) || is_aa_radar_static(kind)
}

fn is_transit_unit_or_struct(kind: u32) -> bool {
    matches!(kind, 54 | 81 | 95 | 136 | 142 | 491 | 893)
}

fn unit_val(kind: u32, data: &UnitData) -> f32 {
    if let Some(k) = data.units.get(&kind) {
        let mut m = k.mineral_cost as f32;
        if kind == 105 {
            m *= 0.5;
        }
        (m + k.vespene_cost as f32).max(25.0)
    } else {
        match kind {
            24 | 23 | 1910 => 100.0,
            25 | 99 => 125.0,
            66 | 98 => 150.0,
            130 => 550.0,
            142 | 491 => 150.0,
            _ => 100.0,
        }
    }
}

fn is_combat_mobile(u: &Unit, data: &UnitData) -> bool {
    if is_worker(u.kind) || matches!(u.kind, 103 | 106 | 151 | 8 | 128 | 501 | 687) {
        return false;
    }
    data.units.get(&u.kind).is_some_and(|k| {
        !k.structure && (k.food_required > 0.0 || k.ground_range > 0.0 || k.air_range > 0.0)
    })
}

fn cluster_mineral_sites(world: &World) -> Vec<((f32, f32), u32)> {
    let mut patches: Vec<(f32, f32)> = world
        .neutral
        .values()
        .filter(|u| u.mineral_contents > 0)
        .map(|u| (u.x, u.y))
        .collect();
    patches.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.1.total_cmp(&b.1)));
    let mut used = vec![false; patches.len()];
    let mut clusters = Vec::new();
    for i in 0..patches.len() {
        if used[i] {
            continue;
        }
        used[i] = true;
        let mut queue = vec![i];
        let mut members = Vec::new();
        while let Some(cur) = queue.pop() {
            members.push(patches[cur]);
            for j in 0..patches.len() {
                if !used[j] && dist(patches[cur], patches[j]) <= CLUSTER_RADIUS {
                    used[j] = true;
                    queue.push(j);
                }
            }
        }
        if members.len() >= 4 {
            let n = members.len() as f32;
            let (sx, sy) = members
                .iter()
                .fold((0.0_f32, 0.0_f32), |(ax, ay), &(x, y)| (ax + x, ay + y));
            clusters.push(((sx / n, sy / n), members.len() as u32));
        }
    }
    clusters
}

impl MapGraph {
    /// Construct the canonical <= 16-node spatial graph matching `pro_ops_extract.py` (#383).
    pub fn from_initial_world(
        own_race: WorkerRace,
        enemy_race: Option<Sc2Race>,
        world: &World,
        map: &MapInfo,
    ) -> Self {
        let own_main = world
            .allies
            .values()
            .find(|u| is_townhall(u.kind) && u.health > 0.0)
            .map(|u| (u.x, u.y))
            .unwrap_or((map.width as f32 * 0.25, map.height as f32 * 0.25));

        let enemy_main = map
            .start_locations
            .iter()
            .copied()
            .filter(|&p| dist(p, own_main) > 20.0)
            .min_by(|&a, &b| dist(a, own_main).total_cmp(&dist(b, own_main)))
            .unwrap_or((
                (map.width as f32 - own_main.0).max(4.0),
                (map.height as f32 - own_main.1).max(4.0),
            ));

        let mut clusters = cluster_mineral_sites(world);
        let init_total_patches: u32 = world
            .neutral
            .values()
            .filter(|u| u.mineral_contents > 0)
            .count() as u32;

        // Extract main & natural mineral cluster positions (pulling nearest cluster for each).
        let take_nearest =
            |clusters: &mut Vec<((f32, f32), u32)>, anchor: (f32, f32), max_d: f32| {
                let idx = clusters
                    .iter()
                    .enumerate()
                    .filter(|&(_, &(p, _))| dist(p, anchor) <= max_d)
                    .min_by(|(_, a), (_, b)| dist(a.0, anchor).total_cmp(&dist(b.0, anchor)))
                    .map(|(i, _)| i);
                idx.map(|i| clusters.remove(i))
            };

        let own_main_c = take_nearest(&mut clusters, own_main, 18.0).unwrap_or((own_main, 8));
        let enemy_main_c = take_nearest(&mut clusters, enemy_main, 18.0).unwrap_or((enemy_main, 8));
        let own_nat_c = take_nearest(&mut clusters, own_main, 50.0).unwrap_or((
            (
                own_main.0 + (enemy_main.0 - own_main.0) * 0.22,
                own_main.1 + (enemy_main.1 - own_main.1) * 0.22,
            ),
            8,
        ));
        let enemy_nat_c = take_nearest(&mut clusters, enemy_main, 50.0).unwrap_or((
            (
                enemy_main.0 + (own_main.0 - enemy_main.0) * 0.22,
                enemy_main.1 + (own_main.1 - enemy_main.1) * 0.22,
            ),
            8,
        ));

        let mut all_exp_pts = vec![own_main_c.0, own_nat_c.0, enemy_main_c.0, enemy_nat_c.0];
        all_exp_pts.extend(clusters.iter().map(|&(p, _)| p));
        let center = if !all_exp_pts.is_empty() {
            let n = all_exp_pts.len() as f32;
            let (sx, sy) = all_exp_pts
                .iter()
                .fold((0.0_f32, 0.0_f32), |(ax, ay), &(x, y)| (ax + x, ay + y));
            (sx / n, sy / n)
        } else {
            (map.width as f32 * 0.5, map.height as f32 * 0.5)
        };

        let mut towers: Vec<(f32, f32)> = world
            .neutral
            .values()
            .filter(|u| u.kind == 149) // XelNagaTower
            .map(|u| (u.x, u.y))
            .collect();
        towers.sort_by(|&a, &b| {
            dist(a, own_main)
                .total_cmp(&dist(b, own_main))
                .then(a.0.total_cmp(&b.0))
        });
        towers.truncate(2);

        clusters.sort_by(|&(a, _), &(b, _)| {
            let da = dist(a, own_main).min(dist(a, enemy_main));
            let db = dist(b, own_main).min(dist(b, enemy_main));
            da.total_cmp(&db).then(a.0.total_cmp(&b.0))
        });

        let mut nodes = Vec::with_capacity(MAX_MAP_NODES);
        let push_node = |nodes: &mut Vec<MapNode>,
                         kind: NodeKind,
                         is_watchtower: bool,
                         pos: (f32, f32),
                         init_patches: u32| {
            if nodes.len() < MAX_MAP_NODES {
                let index = nodes.len();
                let init_gas_total: u32 = if kind == NodeKind::CenterOrTower {
                    0
                } else {
                    world
                        .neutral
                        .values()
                        .filter(|u| u.vespene_contents > 0 && dist((u.x, u.y), pos) <= NODE_RADIUS)
                        .map(|u| u.vespene_contents as u32)
                        .sum()
                };
                nodes.push(MapNode {
                    index,
                    kind,
                    is_watchtower,
                    pos,
                    dist_own_main: dist(pos, own_main),
                    dist_enemy_main: dist(pos, enemy_main),
                    init_mineral_patches: init_patches,
                    init_gas_total,
                    last_scouted_tick: None,
                    recent_deaths: Vec::new(),
                });
            }
        };

        // Canonical #383 ordering:
        // 0: own_main, 1: own_nat, 2: enemy_main, 3: enemy_nat, 4: map_center
        push_node(
            &mut nodes,
            NodeKind::OwnMainNat,
            false,
            own_main,
            own_main_c.1,
        );
        push_node(
            &mut nodes,
            NodeKind::OwnMainNat,
            false,
            own_nat_c.0,
            own_nat_c.1,
        );
        push_node(
            &mut nodes,
            NodeKind::EnemyMainNat,
            false,
            enemy_main,
            enemy_main_c.1,
        );
        push_node(
            &mut nodes,
            NodeKind::EnemyMainNat,
            false,
            enemy_nat_c.0,
            enemy_nat_c.1,
        );
        push_node(&mut nodes, NodeKind::CenterOrTower, false, center, 0);
        // 5..5+W-1: XelNagaTowers (W <= 2)
        for t in towers {
            push_node(&mut nodes, NodeKind::CenterOrTower, true, t, 0);
        }
        // Remaining slots up to 16: other expansion clusters
        for (p, cnt) in clusters {
            if nodes.len() >= MAX_MAP_NODES {
                break;
            }
            push_node(&mut nodes, NodeKind::Expansion, false, p, cnt);
        }

        Self {
            own_race,
            enemy_race,
            own_main,
            enemy_main,
            nodes,
            init_total_patches: init_total_patches.max(1),
            alive_total_patches: init_total_patches,
            seen_enemies: HashMap::new(),
            counted_dead: HashSet::new(),
            own_army_last: HashMap::new(),
        }
    }

    pub fn nodes(&self) -> &[MapNode] {
        &self.nodes
    }

    pub fn set_opponent(&mut self, race: Sc2Race) {
        if race != Sc2Race::Random {
            self.enemy_race = Some(race);
        }
    }

    /// Canonical non-main perimeter watch points (watchtowers, flanking expansions, and
    /// map-center approach perches) ordered for early Overlord spread and Terran spotters.
    pub fn perimeter_watch_points(&self) -> Vec<(f32, f32)> {
        let mut pts: Vec<(u8, f32, usize, (f32, f32))> = self
            .nodes
            .iter()
            .filter(|n| {
                n.index != 0
                    && n.index != 1
                    && n.index != 2
                    && n.dist_own_main >= 24.0
                    && n.dist_enemy_main >= 22.0
            })
            .map(|n| {
                let tier = if n.is_watchtower {
                    0
                } else if n.kind == NodeKind::Expansion && n.dist_own_main < n.dist_enemy_main {
                    1
                } else if n.kind == NodeKind::CenterOrTower {
                    2
                } else {
                    3
                };
                (tier, n.dist_own_main, n.index, n.pos)
            })
            .collect();
        pts.sort_by(|a, b| {
            a.0.cmp(&b.0)
                .then_with(|| a.1.total_cmp(&b.1))
                .then(a.2.cmp(&b.2))
        });
        pts.into_iter().map(|(_, _, _, p)| p).collect()
    }

    pub fn own_main(&self) -> (f32, f32) {
        self.own_main
    }

    pub fn enemy_main(&self) -> (f32, f32) {
        self.enemy_main
    }

    /// Global remaining mineral patches ratio (exact slot `48` for MacroMeta v3!).
    pub fn remaining_mineral_ratio(&self) -> f32 {
        (self.alive_total_patches as f32 / self.init_total_patches.max(1) as f32).clamp(0.0, 1.0)
    }

    pub fn nearest_node(&self, pt: (f32, f32)) -> Option<usize> {
        self.nodes
            .iter()
            .min_by(|a, b| dist(a.pos, pt).total_cmp(&dist(b.pos, pt)))
            .map(|n| n.index)
    }

    /// Update fog-of-war node memory from the latest frame observation.
    pub fn observe(&mut self, world: &World, data: &UnitData, _structures: &EnemyStructureHistory) {
        let now = world.tick;
        self.alive_total_patches = world
            .neutral
            .values()
            .filter(|u| u.mineral_contents > 0)
            .count() as u32;

        // Track combat deaths by nearest node within 336L window.
        for &dead in &world.dead_units {
            if !self.counted_dead.insert(dead) {
                continue;
            }
            if let Some((pos, val)) = self.own_army_last.remove(&dead)
                && let Some(idx) = self.nearest_node(pos)
                && dist(self.nodes[idx].pos, pos) <= NODE_RADIUS + 4.0
            {
                self.nodes[idx].recent_deaths.push((now, val));
            }
            if let Some(eu) = self.seen_enemies.remove(&dead)
                && let Some(idx) = self.nearest_node(eu.pos)
                && dist(self.nodes[idx].pos, eu.pos) <= NODE_RADIUS + 4.0
            {
                self.nodes[idx].recent_deaths.push((now, eu.val));
            }
        }
        for node in &mut self.nodes {
            node.recent_deaths
                .retain(|&(t, _)| now.saturating_sub(t) <= DEATH_WINDOW_LOOPS);
            let scanned = world.effects.iter().any(|ef| {
                ef.id == 6
                    && ef.alliance == 1
                    && ef
                        .positions
                        .iter()
                        .any(|&(sx, sy)| dist((sx, sy), node.pos) <= 13.0)
            });
            if scanned || world.visibility(node.pos.0, node.pos.1) == Some(2) {
                node.last_scouted_tick = Some(now);
            }
        }

        // Update own combat unit positions/values for causal death attribution.
        for (&tag, u) in &world.allies {
            if u.health > 0.0
                && !u.hallucination
                && !world.dead_units.contains(&tag)
                && is_combat_mobile(u, data)
            {
                self.own_army_last
                    .insert(tag, ((u.x, u.y), unit_val(u.kind, data)));
            }
        }

        // Record visible & hidden enemies (strictly fog-of-war only).
        for (&tag, e) in world.enemies.iter().chain(world.hidden_enemies.iter()) {
            if e.health <= 0.0 || e.hallucination || world.dead_units.contains(&tag) {
                continue;
            }
            if self.enemy_race.is_none() {
                self.enemy_race = data.units.get(&e.kind).and_then(|k| match k.race {
                    1 => Some(Sc2Race::Terran),
                    2 => Some(Sc2Race::Zerg),
                    3 => Some(Sc2Race::Protoss),
                    _ => None,
                });
            }
            let proxy_pylon = e.kind == 60 && dist((e.x, e.y), self.enemy_main) > PROXY_DIST_THRESH;
            self.seen_enemies.insert(
                tag,
                SeenEnemy {
                    kind: e.kind,
                    pos: (e.x, e.y),
                    val: unit_val(e.kind, data),
                    last_tick: now,
                    is_worker: is_worker(e.kind),
                    is_ground_sustain: is_ground_sustain_static(e.kind),
                    is_aa_radar: is_aa_radar_static(e.kind),
                    is_transit: is_transit_unit_or_struct(e.kind) || proxy_pylon,
                },
            );
        }
        self.seen_enemies
            .retain(|_, eu| now.saturating_sub(eu.last_tick) <= MOBILE_MEMORY_LOOPS);
    }

    /// Emit exact `#383` + `#389` `OpsPointer v1` tensors:
    /// `node_feats [16, 26]`, `global_feats [12]`, `node_mask [16]`.
    pub fn extract_ops_features(
        &self,
        world: &World,
        data: &UnitData,
        structures: &EnemyStructureHistory,
    ) -> (
        [[f32; OPS_NODE_FEAT_DIM]; MAX_MAP_NODES],
        [f32; OPS_GLOBAL_FEAT_DIM],
        [f32; MAX_MAP_NODES],
    ) {
        let mut nf = [[0.0_f32; OPS_NODE_FEAT_DIM]; MAX_MAP_NODES];
        let mut gf = [0.0_f32; OPS_GLOBAL_FEAT_DIM];
        let mut mask = [0.0_f32; MAX_MAP_NODES];
        let now = world.tick;

        // Precompute own army & enemy totals for global & relative features.
        let mut total_own_army_val = 0.0_f32;
        let mut total_own_combat_cnt = 0usize;
        let mut own_combat_units: Vec<&Unit> = Vec::new();
        for u in world.allies.values() {
            if u.health > 0.0
                && !u.hallucination
                && !world.dead_units.contains(&u.tag)
                && is_combat_mobile(u, data)
            {
                total_own_army_val += unit_val(u.kind, data);
                total_own_combat_cnt += 1;
                own_combat_units.push(u);
            }
        }
        let total_seen_enemy_army: f32 = self
            .seen_enemies
            .values()
            .filter(|e| !e.is_worker && !is_static_def(e.kind) && !is_townhall(e.kind))
            .map(|e| e.val)
            .sum();

        let mut home_threat_val = 0.0_f32;
        for u in world.allies.values() {
            if is_townhall(u.kind) && u.health > 0.0 && !world.dead_units.contains(&u.tag) {
                for e in world.enemies.values() {
                    if e.health > 0.0
                        && !e.hallucination
                        && !world.dead_units.contains(&e.tag)
                        && !is_worker(e.kind)
                        && dist((u.x, u.y), (e.x, e.y)) <= 18.0
                    {
                        home_threat_val += unit_val(e.kind, data);
                    }
                }
            }
        }

        // Global features [12] per #389:
        // [own_P, own_T, own_Z, opp_P, opp_T, opp_Z, log_tick, own_army_val_k,
        //  seen_enemy_army_val_k, army_val_adv, home_threat_val_k, supply_used_frac]
        match self.own_race {
            WorkerRace::Protoss => gf[0] = 1.0,
            WorkerRace::Terran => gf[1] = 1.0,
            WorkerRace::Zerg => gf[2] = 1.0,
        }
        match self.enemy_race {
            Some(Sc2Race::Protoss) => gf[3] = 1.0,
            Some(Sc2Race::Terran) => gf[4] = 1.0,
            Some(Sc2Race::Zerg) => gf[5] = 1.0,
            _ => {}
        }
        gf[6] = (1.0 + (now as f32) / 1344.0).ln() / 3.0;
        gf[7] = (total_own_army_val / 5000.0).min(2.0);
        gf[8] = (total_seen_enemy_army / 5000.0).min(2.0);
        gf[9] = ((total_own_army_val + 200.0) / (total_seen_enemy_army + 200.0))
            .ln()
            .tanh();
        gf[10] = (home_threat_val / 1000.0).min(2.0);
        gf[11] = (world.food_used as f32 / 200.0).clamp(0.0, 1.0);

        for (i, node) in self.nodes.iter().enumerate() {
            mask[i] = 1.0;
            let p = node.pos;
            // 0..3: node type one-hot
            match node.kind {
                NodeKind::OwnMainNat => nf[i][0] = 1.0,
                NodeKind::EnemyMainNat => nf[i][1] = 1.0,
                NodeKind::Expansion => nf[i][2] = 1.0,
                NodeKind::CenterOrTower => nf[i][3] = 1.0,
            }
            nf[i][4] = (node.dist_own_main / 120.0).min(2.0);
            nf[i][5] = (node.dist_enemy_main / 120.0).min(2.0);

            let mut own_base = 0.0_f32;
            let mut own_workers = 0.0_f32;
            let mut own_army = 0.0_f32;
            let mut own_static = 0.0_f32;
            let mut own_ground_sustain = 0.0_f32;
            let mut own_aa_radar = 0.0_f32;
            let mut own_transit = 0.0_f32;
            let mut own_heading_cnt = 0usize;

            for u in world.allies.values() {
                if u.health <= 0.0 || u.hallucination || world.dead_units.contains(&u.tag) {
                    continue;
                }
                let d = dist((u.x, u.y), p);
                if d <= TRANSIT_RADIUS {
                    let forward_pylon =
                        u.kind == 60 && dist((u.x, u.y), self.own_main) > PROXY_DIST_THRESH;
                    if is_transit_unit_or_struct(u.kind) || forward_pylon {
                        own_transit = 1.0;
                    }
                }
                if d <= NODE_RADIUS {
                    if is_townhall(u.kind) {
                        own_base = 1.0;
                    } else if is_worker(u.kind) {
                        own_workers += 1.0;
                    } else if is_static_def(u.kind) {
                        let v = unit_val(u.kind, data);
                        own_static += v;
                        if is_ground_sustain_static(u.kind) {
                            own_ground_sustain += v;
                        }
                        if is_aa_radar_static(u.kind) {
                            own_aa_radar += v;
                        }
                    } else if is_combat_mobile(u, data) {
                        own_army += unit_val(u.kind, data);
                    }
                }
            }
            for u in &own_combat_units {
                if u.orders
                    .first()
                    .and_then(|o| o.point_xy())
                    .is_some_and(|pt| dist(pt, p) <= NODE_RADIUS)
                {
                    own_heading_cnt += 1;
                }
            }

            let mut enemy_base = 0.0_f32;
            let mut enemy_workers = 0.0_f32;
            let mut enemy_army = 0.0_f32;
            let mut enemy_static = 0.0_f32;
            let mut enemy_ground_sustain = 0.0_f32;
            let mut enemy_aa_radar = 0.0_f32;
            let mut enemy_transit = 0.0_f32;

            for rec in structures.records() {
                let d = dist((rec.x, rec.y), p);
                if d <= TRANSIT_RADIUS {
                    let proxy_pylon =
                        rec.kind == 60 && dist((rec.x, rec.y), self.enemy_main) > PROXY_DIST_THRESH;
                    if is_transit_unit_or_struct(rec.kind) || proxy_pylon {
                        enemy_transit = 1.0;
                    }
                }
                if d <= NODE_RADIUS {
                    if is_townhall(rec.kind) {
                        enemy_base = 1.0;
                    } else if is_static_def(rec.kind) {
                        let v = unit_val(rec.kind, data);
                        enemy_static += v;
                        if is_ground_sustain_static(rec.kind) {
                            enemy_ground_sustain += v;
                        }
                        if is_aa_radar_static(rec.kind) {
                            enemy_aa_radar += v;
                        }
                    }
                }
            }
            for eu in self.seen_enemies.values() {
                let d = dist(eu.pos, p);
                if d <= TRANSIT_RADIUS && eu.is_transit {
                    enemy_transit = 1.0;
                }
                if d <= NODE_RADIUS {
                    if is_townhall(eu.kind) {
                        enemy_base = 1.0;
                    } else if eu.is_worker {
                        enemy_workers += 1.0;
                    } else if !is_static_def(eu.kind) {
                        enemy_army += eu.val;
                    } else {
                        // Static defenses already tracked in structures; include live unseen-in-history too.
                        if enemy_static == 0.0 {
                            enemy_static += eu.val;
                            if eu.is_ground_sustain {
                                enemy_ground_sustain += eu.val;
                            }
                            if eu.is_aa_radar {
                                enemy_aa_radar += eu.val;
                            }
                        }
                    }
                }
            }

            let enemy_elsewhere = (total_seen_enemy_army - enemy_army).max(0.0);
            let exposure = if enemy_base > 0.5 && enemy_army < 450.0 && enemy_elsewhere >= 1200.0 {
                1.0
            } else {
                0.0
            };
            let freshness = node.last_scouted_tick.map_or(0.0, |t| {
                (1.0 - (now.saturating_sub(t) as f32) / FRESHNESS_WINDOW_LOOPS).clamp(0.0, 1.0)
            });
            let alive_here = world
                .neutral
                .values()
                .filter(|u| u.mineral_contents > 0 && dist((u.x, u.y), p) <= NODE_RADIUS)
                .count() as f32;
            let min_ratio = if node.init_mineral_patches > 0 {
                (alive_here / node.init_mineral_patches as f32).clamp(0.0, 1.0)
            } else {
                0.0
            };
            let deaths_val: f32 = node.recent_deaths.iter().map(|&(_, v)| v).sum();

            nf[i][6] = own_base;
            nf[i][7] = enemy_base;
            nf[i][8] = (own_workers / 20.0).min(2.0);
            nf[i][9] = (enemy_workers / 20.0).min(2.0);
            nf[i][10] = (own_army / 3000.0).min(2.0);
            nf[i][11] = (enemy_army / 3000.0).min(2.0);
            nf[i][12] = (own_static / 1000.0).min(2.0);
            nf[i][13] = (enemy_static / 1000.0).min(2.0);
            nf[i][14] = if total_own_combat_cnt > 0 {
                (own_heading_cnt as f32 / total_own_combat_cnt as f32).clamp(0.0, 1.0)
            } else {
                0.0
            };
            nf[i][15] = exposure;
            nf[i][16] = freshness;
            nf[i][17] = min_ratio;
            nf[i][18] = (deaths_val / 1500.0).min(2.0);
            nf[i][19] = ((own_army + own_static + 200.0) / (enemy_army + enemy_static + 200.0))
                .ln()
                .tanh();
            // #389 tactical structure & transit features 20..25
            nf[i][20] = (own_ground_sustain / 800.0).min(2.0);
            nf[i][21] = (own_aa_radar / 600.0).min(2.0);
            nf[i][22] = (enemy_ground_sustain / 800.0).min(2.0);
            nf[i][23] = (enemy_aa_radar / 600.0).min(2.0);
            nf[i][24] = own_transit;
            nf[i][25] = enemy_transit;
        }
        (nf, gf, mask)
    }

    /// Emit exact W11-v3.1 `OpsPointer v2` tensors:
    /// `node_feats [16, 27]` (`[26] = remaining_gas_frac`), `global_feats [14]`
    /// (`[12..13] = enemy_main_freshness, mean_enemy_exp_freshness`), `node_mask [16]`.
    pub fn extract_ops_features_v2(
        &self,
        world: &World,
        data: &UnitData,
        structures: &EnemyStructureHistory,
    ) -> (
        [[f32; OPS_NODE_FEAT_DIM_V2]; MAX_MAP_NODES],
        [f32; OPS_GLOBAL_FEAT_DIM_V2],
        [f32; MAX_MAP_NODES],
    ) {
        let (nf1, gf1, mask) = self.extract_ops_features(world, data, structures);
        let mut nf = [[0.0_f32; OPS_NODE_FEAT_DIM_V2]; MAX_MAP_NODES];
        let mut gf = [0.0_f32; OPS_GLOBAL_FEAT_DIM_V2];
        gf[..OPS_GLOBAL_FEAT_DIM].copy_from_slice(&gf1);

        let mut enemy_exp_fresh_sum = 0.0_f32;
        let mut enemy_exp_cnt = 0usize;

        for (i, node) in self.nodes.iter().enumerate() {
            nf[i][..OPS_NODE_FEAT_DIM].copy_from_slice(&nf1[i]);
            let p = node.pos;
            let rem_gas = if node.kind == NodeKind::CenterOrTower {
                0.0
            } else if node.init_gas_total > 0 {
                let mut cur_gas: u32 = world
                    .neutral
                    .values()
                    .filter(|u| u.vespene_contents > 0 && dist((u.x, u.y), p) <= NODE_RADIUS)
                    .map(|u| u.vespene_contents as u32)
                    .sum();
                cur_gas = cur_gas.saturating_add(
                    world
                        .allies
                        .values()
                        .filter(|u| {
                            matches!(u.kind, 20 | 61 | 88 | 1943 | 1994 | 1995)
                                && u.health > 0.0
                                && u.vespene_contents > 0
                                && dist((u.x, u.y), p) <= NODE_RADIUS
                        })
                        .map(|u| u.vespene_contents as u32)
                        .sum::<u32>(),
                );
                // When fogged, SC2 keeps neutral geysers in snapshots or hides enemy extractors;
                // fall back to full if fogged with no observed depletion.
                if cur_gas == 0 && world.visibility(p.0, p.1) != Some(2) {
                    1.0
                } else {
                    (cur_gas as f32 / node.init_gas_total as f32).clamp(0.0, 1.0)
                }
            } else {
                1.0
            };
            nf[i][26] = rem_gas;

            if i != 2
                && matches!(node.kind, NodeKind::EnemyMainNat | NodeKind::Expansion)
                && node.dist_enemy_main < node.dist_own_main
                && node.dist_enemy_main >= 10.0
            {
                enemy_exp_fresh_sum += nf[i][16];
                enemy_exp_cnt += 1;
            }
        }

        let enemy_main_fresh = self.nodes.get(2).map_or(0.0, |n| nf[n.index][16]);
        let enemy_nat_fresh = self.nodes.get(3).map_or(0.0, |n| nf[n.index][16]);
        gf[12] = enemy_main_fresh;
        gf[13] = if enemy_exp_cnt > 0 {
            (enemy_exp_fresh_sum / enemy_exp_cnt as f32).clamp(0.0, 1.0)
        } else {
            enemy_nat_fresh
        };
        (nf, gf, mask)
    }

    /// Return canonical `(enemy_nat_pad, enemy_side_expansion_pads)` so `MacroMetaTracker`
    /// shares identical enemy-expansion definitions with `MapGraph`.
    pub fn enemy_expansion_pads(&self) -> (Option<MapPoint>, Vec<MapPoint>) {
        let nat = self.nodes.get(3).map(|n| n.pos);
        let exps = self
            .nodes
            .iter()
            .filter(|n| {
                n.index != 2
                    && matches!(n.kind, NodeKind::EnemyMainNat | NodeKind::Expansion)
                    && n.dist_enemy_main < n.dist_own_main
                    && n.dist_enemy_main >= 10.0
            })
            .map(|n| n.pos)
            .collect();
        (nat, exps)
    }

    /// Stalest non-owned enemy-side node for fallback active recon when `ops_pointer` has no sharp pick.
    pub fn stalest_recon_node(
        &self,
        nf: &[[f32; OPS_NODE_FEAT_DIM_V2]; MAX_MAP_NODES],
        now: u32,
    ) -> Option<(usize, (f32, f32))> {
        self.nodes
            .iter()
            .filter(|n| {
                matches!(n.kind, NodeKind::EnemyMainNat | NodeKind::Expansion)
                    && nf[n.index][6] < 0.5
                    && nf[n.index][16] < 0.55
                    && n.last_scouted_tick
                        .is_none_or(|t| now.saturating_sub(t) >= 672)
            })
            .min_by(|a, b| {
                nf[a.index][16]
                    .total_cmp(&nf[b.index][16])
                    .then_with(|| a.dist_enemy_main.total_cmp(&b.dist_enemy_main))
                    .then(a.index.cmp(&b.index))
            })
            .map(|n| (n.index, n.pos))
    }

    /// Best exposed enemy outer expansion for a runby / drop / backstab.
    pub fn best_exposed_runby_node<const D: usize>(
        &self,
        nf: &[[f32; D]; MAX_MAP_NODES],
    ) -> Option<(usize, (f32, f32))> {
        self.nodes
            .iter()
            .filter(|n| {
                n.index != 0
                    && n.index != 1
                    && nf[n.index][7] > 0.5 // seen_enemy_base_here
                    && nf[n.index][11] < 0.20 // low enemy army (<600)
                    && nf[n.index][22] < 0.65 // not heavily fortified
            })
            .max_by(|a, b| {
                // Prefer exposed bases with workers and furthest from enemy main.
                let sa = nf[a.index][15] * 2.0 + nf[a.index][9] + a.dist_enemy_main / 120.0;
                let sb = nf[b.index][15] * 2.0 + nf[b.index][9] + b.dist_enemy_main / 120.0;
                sa.total_cmp(&sb).then(b.index.cmp(&a.index))
            })
            .map(|n| (n.index, n.pos))
    }

    /// Safe rally hub: prefer our outermost owned expansion (or natural) clear of enemies.
    pub fn safe_rally_hub<const D: usize>(
        &self,
        nf: &[[f32; D]; MAX_MAP_NODES],
        home_threatened: bool,
    ) -> (f32, f32) {
        if home_threatened {
            return self
                .nodes
                .get(1)
                .filter(|n| nf[n.index][6] > 0.5)
                .map_or(self.own_main, |n| n.pos);
        }
        self.nodes
            .iter()
            .filter(|n| nf[n.index][6] > 0.5 && nf[n.index][11] < 0.10)
            .min_by(|a, b| a.dist_enemy_main.total_cmp(&b.dist_enemy_main))
            .map_or(self.own_main, |n| n.pos)
    }

    /// Unheld Xel'Naga watchtowers or stale mid-map expansion nodes for cheap spotters.
    pub fn unheld_spot_nodes<const D: usize>(
        &self,
        nf: &[[f32; D]; MAX_MAP_NODES],
    ) -> Vec<(usize, (f32, f32))> {
        let mut out: Vec<(usize, (f32, f32))> = self
            .nodes
            .iter()
            .filter(|n| {
                n.is_watchtower
                    && nf[n.index][10] < 0.01 // no own army already spotting it
                    && nf[n.index][11] < 0.15 // not held by big enemy army
            })
            .map(|n| (n.index, n.pos))
            .collect();
        if out.is_empty()
            && let Some(n) = self
                .nodes
                .iter()
                .filter(|n| {
                    n.index >= 4
                        && nf[n.index][6] < 0.5
                        && nf[n.index][10] < 0.01
                        && nf[n.index][16] < 0.25
                })
                .min_by(|a, b| a.dist_own_main.total_cmp(&b.dist_own_main))
        {
            out.push((n.index, n.pos));
        }
        out
    }

    /// Best victory-cleanup target when ahead: known enemy base first, else the stalest
    /// non-owned expansion/enemy-main node (unscouted `None` first, else oldest scout tick)
    /// so crushing endgame leads actively sweep and finish remaining enemy bases (#445).
    pub fn cleanup_sweep_target<const D: usize>(
        &self,
        nf: &[[f32; D]; MAX_MAP_NODES],
        now: u32,
    ) -> Option<(usize, (f32, f32))> {
        if let Some(n) = self
            .nodes
            .iter()
            .filter(|n| n.index != 0 && n.index != 1 && nf[n.index][7] > 0.5)
            .min_by(|a, b| {
                a.dist_own_main
                    .total_cmp(&b.dist_own_main)
                    .then(a.index.cmp(&b.index))
            })
        {
            return Some((n.index, n.pos));
        }
        let stale_pick = self
            .nodes
            .iter()
            .filter(|n| {
                matches!(n.kind, NodeKind::EnemyMainNat | NodeKind::Expansion)
                    && nf[n.index][6] < 0.5
                    && n.last_scouted_tick
                        .is_none_or(|t| now.saturating_sub(t) >= 336)
            })
            .min_by(|a, b| {
                let ta = a.last_scouted_tick.unwrap_or(0);
                let tb = b.last_scouted_tick.unwrap_or(0);
                a.last_scouted_tick
                    .is_some()
                    .cmp(&b.last_scouted_tick.is_some())
                    .then(ta.cmp(&tb))
                    .then_with(|| a.dist_enemy_main.total_cmp(&b.dist_enemy_main))
                    .then(a.index.cmp(&b.index))
            });
        stale_pick
            .or_else(|| {
                // If every non-owned expansion was scouted recently (< 336L), still cycle to the
                // oldest non-owned node so maxed armies never stall with `None` cleanup target.
                self.nodes
                    .iter()
                    .filter(|n| {
                        matches!(n.kind, NodeKind::EnemyMainNat | NodeKind::Expansion)
                            && nf[n.index][6] < 0.5
                    })
                    .min_by(|a, b| {
                        let ta = a.last_scouted_tick.unwrap_or(0);
                        let tb = b.last_scouted_tick.unwrap_or(0);
                        ta.cmp(&tb)
                            .then_with(|| a.dist_enemy_main.total_cmp(&b.dist_enemy_main))
                            .then(a.index.cmp(&b.index))
                    })
            })
            .map(|n| (n.index, n.pos))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::world::UnitType;

    fn open_map() -> MapInfo {
        let mut raw = vec![
            0x4a, 46, 0x22, 44, 0x12, 42, 0x08, 1, 0x12, 4, 0x08, 16, 0x10, 16, 0x1a, 32,
        ];
        raw.extend([0xff; 32]);
        let mut m = MapInfo::decode(&raw).unwrap();
        m.start_locations = vec![(20.0, 20.0), (140.0, 140.0)];
        m
    }

    #[test]
    fn canonical_map_graph_orders_bases_towers_and_extracts_26_dim_features() {
        let map = open_map();
        let mut data = UnitData::default();
        data.units.insert(
            48,
            UnitType {
                mineral_cost: 50,
                food_required: 1.0,
                ground_range: 5.0,
                air_range: 5.0,
                ..Default::default()
            },
        );
        data.units.insert(
            142,
            UnitType {
                mineral_cost: 100,
                vespene_cost: 100,
                structure: true,
                ..Default::default()
            },
        );
        let mut w = World {
            tick: 0,
            food_used: 100,
            ..Default::default()
        };
        w.allies.insert(
            1,
            Unit {
                tag: 1,
                kind: 59,
                x: 20.0,
                y: 20.0,
                health: 1000.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        // Add 6 mineral clusters + 1 XelNagaTower (149)
        let mut ntag = 100u64;
        for &(cx, cy) in &[
            (20.0, 20.0),
            (45.0, 25.0),
            (140.0, 140.0),
            (115.0, 135.0),
            (80.0, 30.0),
            (80.0, 130.0),
        ] {
            for k in 0..5 {
                w.neutral.insert(
                    ntag,
                    Unit {
                        tag: ntag,
                        kind: 341,
                        x: cx + k as f32 * 1.5,
                        y: cy,
                        mineral_contents: 1500,
                        ..Default::default()
                    },
                );
                ntag += 1;
            }
        }
        w.neutral.insert(
            999,
            Unit {
                tag: 999,
                kind: 149,
                x: 80.0,
                y: 80.0,
                ..Default::default()
            },
        );

        let mut g =
            MapGraph::from_initial_world(WorkerRace::Protoss, Some(Sc2Race::Zerg), &w, &map);
        assert_eq!(g.nodes().len(), 8);
        assert_eq!(g.nodes()[0].kind, NodeKind::OwnMainNat);
        assert_eq!(g.nodes()[2].kind, NodeKind::EnemyMainNat);
        assert_eq!(g.nodes()[4].kind, NodeKind::CenterOrTower);
        assert!(g.nodes()[5].is_watchtower);
        assert!((g.remaining_mineral_ratio() - 1.0).abs() < 1e-5);

        // Emerging enemy Nydus Worm at our natural triggers seen_enemy_transit_here_flag (slot 25).
        w.tick = 7000;
        w.enemies.insert(
            500,
            Unit {
                tag: 500,
                kind: 142,
                x: 46.0,
                y: 26.0,
                health: 200.0,
                progress: 0.5,
                ..Default::default()
            },
        );
        let structures = EnemyStructureHistory::default();
        g.observe(&w, &data, &structures);
        let (nf, gf, mask) = g.extract_ops_features(&w, &data, &structures);
        assert_eq!(mask[0], 1.0);
        assert_eq!(mask[7], 1.0);
        assert_eq!(mask[8], 0.0);
        assert_eq!(nf[1][25], 1.0, "emerging Nydus Worm must light slot 25");
        assert_eq!(gf[0], 1.0, "own Protoss flag");
        assert_eq!(gf[5], 1.0, "opp Zerg flag");

        // Cleanup sweep selects stalest unscouted enemy/expansion node when no enemy base is known,
        // and prioritizes known enemy bases first once observed (#445).
        let (idx_stale, _) = g
            .cleanup_sweep_target(&nf, 7000)
            .expect("stale expansion sweep target");
        assert!(matches!(
            g.nodes()[idx_stale].kind,
            NodeKind::EnemyMainNat | NodeKind::Expansion
        ));
        let (ex, ey) = g.nodes()[2].pos;
        w.enemies.insert(
            501,
            Unit {
                tag: 501,
                kind: 86,
                x: ex,
                y: ey,
                health: 1500.0,
                progress: 1.0,
                ..Default::default()
            },
        );
        g.observe(&w, &data, &structures);
        let (nf2, _, _) = g.extract_ops_features(&w, &data, &structures);
        let (idx_base, pos_base) = g
            .cleanup_sweep_target(&nf2, 7000)
            .expect("known enemy base cleanup target");
        assert!(nf2[idx_base][7] > 0.5);
        assert!((pos_base.0 - ex).hypot(pos_base.1 - ey) < 1.0);

        // W11 v2 features: allied Scan refreshes enemy_main_freshness (gf[12]) and
        // remaining_gas_frac (nf[i][26]) is populated in [0, 1].
        w.effects.push(crate::world::Effect {
            id: 6,
            positions: vec![(ex, ey)],
            owner: 1,
            alliance: 1,
            radius: 13.0,
        });
        g.observe(&w, &data, &structures);
        let (nf_v2, gf_v2, _) = g.extract_ops_features_v2(&w, &data, &structures);
        assert!(
            (gf_v2[12] - 1.0).abs() < 1e-5,
            "scan refreshes gf[12] enemy_main_freshness"
        );
        assert_eq!(
            nf_v2[4][26], 0.0,
            "center/watchtower has 0 remaining_gas_frac"
        );
        assert!((0.0..=1.0).contains(&nf_v2[0][26]));
    }
}
