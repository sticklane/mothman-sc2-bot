# W29 Fight-Conditions Schema & 1:1 Python/Rust Feature Parity Spec

Exact feature contracts for `ProCombat v5`, `OpsPointer v5`, and `MacroMeta v8`.

Design invariants:
1. **Stage-1 offline pro-replay availability**: every new feature is computed during Stage-1 offline extraction from `s2protocol` + `MapTerrainCache` + `CreepFieldTracker` (zero Stage-2-only dead slots).
2. **1:1 Python and Rust parity**: identical constants, stencils, normalization, and clamping so B7 golden parity holds to `<= 1e-4`.
3. **Strict fog-of-war purity**: zero oracle visibility of unseen enemy units, structures, burrowed units, or unexplored enemy creep.
4. **Full backward compatibility**: embedded `ProCombat v4.5` (`schema=4`), `OpsPointer v4` (`schema=4`), and `MacroMeta v7` (`schema=7`) continue to run unchanged via schema-version dispatch.

---

## Shared Terrain & Creep Primitives (1:1 Python + Rust)

- **Elevation scale (`elevation_u8`)**: `127 + (t3SyncCliffLevel // 4)` matches live SC2 `terrain_height` (`u8`, 16 counts per cliff level, 2 counts per ramp step). Relative elevation delta is `((ea - eb) / 32.0).clamp(-1.0, 1.0)` (`+0.50` per cliff level).
- **Choke openness (`OPENNESS_STENCIL_R5`, 21 points)**: center `(0,0)`, inner ring `(+-2,0),(0,+-2),(+-2,+-2)`, outer ring `(+-5,0),(0,+-5),(+-4,+-3),(+-3,+-4)`. Value = `(pathable count) / 21.0` in `[0.0, 1.0]`.
- **Ramp detection (`is_ramp`)**: pathable cell whose `5x5` pathable neighborhood has `4 <= (max_elev - min_elev) <= 24`.
- **Node creep stencil (`CREEP_NODE_STENCIL_R12`, 21 points)**: center `(0,0)`, inner ring `(+-5,0),(0,+-5),(+-4,+-4)`, outer ring `(+-11,0),(0,+-11),(+-9,+-6),(+-6,+-9)`, averaged over pathable stencil points only.
- **Offline causal creep (`CreepFieldTracker`)**:
  - Starting `Hatchery` (`t <= 16`): `r = 10.0t` immediately. Built `Hatchery/Lair/Hive`: `3.0 -> 10.0t` over `1008L` after completion.
  - `CreepTumor*`: `2.0 -> 10.0t` over `784L` after `246L` build (or `CreepTumorBurrowed` morph).
  - `NydusCanal`: `2.0 -> 6.0t` over `336L` after completion.
  - Death recession: `224L` hold + `560L` linear decay (`0.0t` if killed before completion).
  - Cliff non-climbing: blocked when `elev(pt) > elev(src) + 8`.
  - **Fog-safe enemy creep parity**:
    - In `TvZ`/`PvZ`, SC2 renders enemy creep on any explored/visible tile (`world.visibility(x, y) >= 1 && world.on_creep(x, y)`) even without detecting burrowed tumors. Offline Python matches this by gating enemy creep tile queries by explored/scouted visibility (`tile_ever_seen` within `11.5t` unit sight or `13.0t` scan).
    - In `ZvZ`, both sides share the creep bitmap, so own vs enemy creep uses own live sources vs seen enemy creep sources (`Hatchery/Lair/Hive/CreepTumor*` in `structures` / `world.enemies`).

---

## 1. `ProCombat v5` (`schema=5`, `pro-combat-v5`)

- **Dimensions**: `actor_feats: 50 -> 61` (`FUSION_IN_DIM: 250 -> 261`), `enemy_feats: 18 -> 20`, `ally_feats: 9` (unchanged).
- **Stage-1 revival of existing slot `41`**: remove `41` from `ACTOR_LIVE_COLS` (`ACTOR_LIVE_COLS_V5 = (37, 38, 39, 40)`). Populate `actor_feats[41] = high_ground_adv(actor, nearest_enemy)` in BOTH Stage-1 pro extraction (`MapTerrainGrid.high_ground_adv`) and live Rust (`pro_policy.rs`, already computed identically).

### Appended `actor_feats[50..60]` (11 slots)

| Slot | Name | Range | Exact Formula (1:1 Python + Rust) |
|---:|---|---|---|
| `50` | `actor_on_creep` | `{0, 1}` | `1.0` if `on_any_creep(actor.x, actor.y)` (`world.on_creep`) else `0.0` |
| `51` | `nearest_enemy_on_creep` | `{0, 1}` | `1.0` if `on_any_creep(nearest.x, nearest.y)` else `0.0` |
| `52` | `local_openness_r5` | `[0, 1]` | 21-point `OPENNESS_STENCIL_R5` pathable fraction at `(actor.x, actor.y)` |
| `53` | `on_ramp_flag` | `{0, 1}` | `1.0` if `is_ramp(actor.x, actor.y)` else `0.0` |
| `54` | `ally_concave_arc_norm` | `[0, 1]` | Circular dispersion `1 - R` of local allied combat units (within `16t`, incl. combat actor, `n >= 2`) around local enemy centroid `(ecx, ecy)` |
| `55` | `enemy_surround_arc_norm` | `[0, 1]` | Circular dispersion `1 - R` of local enemy combat units (within `10t` of actor, `n >= 2`) around `(actor.x, actor.y)` |
| `56` | `enemy_base_dist_norm` | `[0, 1]` | `min(hypot(actor - enemy_start) / 40.0, 1.0)` (`1.0` if unknown; mirrors `actor_feats[25]` `home_dist_norm`) |
| `57` | `own_static_def_cover_flag` | `{0, 1}` | `1.0` if completed friendly `{PhotonCannon, ShieldBattery, Bunker, MissileTurret, PlanetaryFortress, SpineCrawler, SporeCrawler}` within `9.0t` of actor |
| `58` | `enemy_static_def_threat_flag` | `{0, 1}` | `1.0` if completed visible enemy static defense (same set) within `10.0t` of actor |
| `59` | `any_cloaked_or_burrowed_near_flag` | `{0, 1}` | `1.0` if any visible/shimmer/detected enemy within `16.0t` is cloaked or burrowed (`cloak in {1, 2}` or `is_burrowed` in Rust; permanent cloak + active cloak + detected/firing burrowed in Python) |
| `60` | `own_detector_cover_flag` | `{0, 1}` | `1.0` if friendly `{Observer, ObserverSiegeMode, Raven, Overseer, OverseerSiegeMode, PhotonCannon, MissileTurret, SporeCrawler}` within `11.0t` or active friendly `ScannerSweep` within `13.0t` |

### Appended `enemy_feats[k][18..19]` (2 slots)

| Slot | Name | Range | Exact Formula (1:1 Python + Rust) |
|---:|---|---|---|
| `18` | `enemy_elev_delta` | `[-1, 1]` | `((elev(actor) - elev(enemy_k)) / 32.0).clamp(-1.0, 1.0)` |
| `19` | `enemy_cloaked_or_burrowed_flag` | `{0, 1}` | `1.0` if `enemy_k` is cloaked (`cloak in {1, 2}`) or burrowed, else `0.0` |

---

## 2. `OpsPointer v5` (`schema=5`, `ops-pointer-v5`)

- **Dimensions**: `node_feats: 32 -> 38`, `global_feats: 22` (unchanged), `edge_feats: 6` (unchanged).
- `SIEGE_ZONE_TYPES`: `{SiegeTank, SiegeTankSieged, Liberator, LiberatorAG, LurkerMP, LurkerMPBurrowed, Disruptor, Colossus, BroodLord, SwarmHostMP, SwarmHostBurrowedMP, PlanetaryFortress}`.

### Appended `node_feats[i][32..37]` (6 slots)

| Slot | Name | Range | Exact Formula (1:1 Python + Rust) |
|---:|---|---|---|
| `32` | `enemy_creep_coverage_frac` | `[0, 1]` | Pathable fraction of 21-point `CREEP_NODE_STENCIL_R12` around node `i` on observed enemy creep (`0.0` vs non-Zerg; explored `world.on_creep` in TvZ/PvZ; seen enemy creep sources in ZvZ) |
| `33` | `node_elevation_rel_norm` | `[-1, 1]` | `((elev(node_i) - median_pathable_elev) / 32.0).clamp(-1.0, 1.0)` |
| `34` | `node_choke_openness` | `[0, 1]` | 21-point `OPENNESS_STENCIL_R5` pathable fraction at node `i` |
| `35` | `node_has_ramp_access_flag` | `{0, 1}` | `1.0` if any ramp cell exists within `8.0t` of node `i` (precomputed once per map) |
| `36` | `seen_enemy_siege_val_near` | `[0, 2]` | `min(sum_val(seen enemy SIEGE_ZONE_TYPES within 16.0t of node_i) / 1500.0, 2.0)` (strictly fog-observed) |
| `37` | `own_siege_val_near` | `[0, 2]` | `min(sum_val(own live SIEGE_ZONE_TYPES within 16.0t of node_i) / 1500.0, 2.0)` |

---

## 3. `MacroMeta v8` (`schema=8`, `pro-macro-meta-v8`)

- **Dimensions**: `feats: 109 -> 114` (appended after W27 `MacroMeta v7` slots `98..108`), `eco_targets: 7` (unchanged), all heads unchanged.
- **Canonical front anchors**:
  - `own_front`: value-weighted centroid of own mobile combat units (fallback: `own_main`).
  - `enemy_front`: value-weighted centroid of seen enemy mobile combat units within `28.0t` of `own_front` (fallback: nearest seen enemy combat unit to `own_front`; `None` if no enemy combat seen).

### Appended `feats[109..113]` (5 slots)

| Slot | Name | Range | Exact Formula (1:1 Python + Rust) |
|---:|---|---|---|
| `109` | `front_on_own_creep_flag` | `{0, 1}` | `1.0` if `own_race == Z` and `own_front` is on own creep (`world.on_creep` in ZvT/ZvP; own source within `10t` same-elev in ZvZ) |
| `110` | `front_on_enemy_creep_flag` | `{0, 1}` | `1.0` if `enemy_race == Z` and `own_front` is on enemy creep (`world.on_creep` in TvZ/PvZ; seen enemy source within `10t` same-elev in ZvZ) |
| `111` | `own_creep_forward_reach_norm` | `[0, 1]` | `0.0` for T/P; for Z, max projection along `own_main -> enemy_main` of `(own creep source + radius) / main_dist`, clamped to `[0, 1]` |
| `112` | `seen_enemy_creep_reach_norm` | `[0, 1]` | `0.0` vs T/P; vs Z, strictly fog-safe max projection along `enemy_main -> own_main` of explored/visible enemy creep (TvZ/PvZ) or seen enemy creep sources + `10t` (ZvZ), clamped to `[0, 1]` |
| `113` | `front_high_ground_adv` | `[-1, 1]` | `((elev(own_front) - elev(enemy_front)) / 32.0).clamp(-1.0, 1.0)` if `enemy_front` exists, else `0.0` |
