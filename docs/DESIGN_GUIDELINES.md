# Mothman Codebase Design Guidelines

These guidelines govern where logic belongs across Mothman's Rust runtime, live neural policies, offline evaluative critics, and verification loop. Read this document before adding any new heuristic, guard, model head, or module.

---

## 1. The Core Split: Deterministic Code vs. Learned Models

Every piece of bot behavior belongs on one side of a sharp line. Do not blur this boundary.

### What Belongs in Rust (Deterministic Code)
1. **SC2 Physics, Geometry, and Legality Masks**
   - Tech-tree prerequisites, resource/supply/addon legality, and build-grid / creep-footprint validity.
   - Map pathing and corridor checks (e.g., `MainExitCorridorCheck`, ramp/wall passage geometry).
   - Spell range, cooldown, energy, and valid target-type checks plus strict friendly-fire prevention (e.g., never casting Psi Storm on allied clusters).
2. **Exact Mechanical Execution**
   - Worker mining, gas saturation, Queen Injects, Creep Tumor placement, Chrono Boost, MULEs, Warp-in placement, rally/formation mechanics, and unit ownership arbitration (one controller per unit per tick).
   - Frame-budget governors, terminal-tick socket safety, and deterministic early opening books (first ~2-3 minutes where sub-second execution precision dominates).
3. **Hard Accounting and Safety Invariants (Formally Verified)**
   - Single-authority resource escrow (`ledger`), crash/panic safety, finite NaN-free model input/output bounds, and CBMC Kani / Lean 4 invariants.

### What Belongs in Learned Models (Never Hand-Coded in Rust)
1. **Strategic and Economic Priorities**
   - Which upgrades to research and in what order.
   - Which tech, production, and static-defense buildings to construct and when.
   - Target worker, base, gas, production-site, and army-composition curves conditioned on matchup and scouted opponent history.
2. **Map Operations, Positioning, and Rotations**
   - Where to attack, defend, flank, runby, rally, or expand.
   - Squad commit vs. hold vs. multiprong-distract vs. disengage intent and reinforcement streaming vs. batching.
3. **Combat Micro Decisions**
   - Per-unit move, attack, kite, focus-fire, retreat, and calibrated spell-cast probabilities (conditioned on operational intent from `OpsPointer`).
4. **Offline Replay Auditing and Blunder Triage**
   - Full-state win-probability curves, turning-point blunders, upgrade/tech omissions, macro curve gaps, and full-map engagement/rotation/multiprong quality using exact locations of all units, buildings, and map features.

---

## 2. The Anti-Band-Aid Gate (Mandatory PR Check)

Before adding any new `if` guard, threshold, priority boost, or unit/upgrade special case in Rust, apply this test:

1. **Legality/Mechanics or Strategy?**
   - If the fix prevents an illegal SC2 command, a crash, a physical trap (e.g., sealing your own main ramp), or a resource-accounting bug -> **fix it in Rust** and add a unit test (plus a Kani/Lean 4 proof if it is a core safety invariant).
   - If the fix encodes *strategic preference* (e.g., "don't research upgrade A before B", "don't count unit X toward upgrade Y", "prefer unit A over B when count < N") -> **do NOT add a band-aid in Rust**. Fix the model's action head, input features, calibration, or training data instead.
2. **No Coarse-Bucket Translation Glue**
   - Live models must output calibrated probabilities directly over concrete legal SC2 actions (individual upgrades, concrete buildings, concrete unit lines, map nodes, per-unit actions), masked purely by deterministic Rust legality.
   - Do not add new coarse summary buckets in Python that force hundreds of lines of Rust translation heuristics to decode back into SC2 actions.
3. **Git/jj Is Our Versioning (Zero Fallback Glue)**
   - Do not build multi-version fallback branches (`if schema == v11 ... else /* old v10 heuristics */`) into the runtime. Develop the next schema cleanly on its branch replacing the prior schema and its obsolete glue outright; compare the new branch binary against `main`'s built binary in A/B certification, and merge once certified. Git/jj history preserves every prior version cleanly without cluttering production code.

---

## 3. Target System Topology (`3 Live Actors + 1 Unified Offline Critic`)

Keep the total model inventory small, clean, and non-overlapping:

| Layer | Model | Cadence / Runtime | Owns | Thin Seam Out |
| :--- | :--- | :--- | :--- | :--- |
| **Strategy / Macro** | `MacroMeta` | ~5s, CPU (`< 1 ms`) | Direct upgrade, tech-building, eco, and army priorities from causal game-state history | Calibrated action scores -> Rust legality mask & single-authority escrow |
| **Map Operations** | `OpsPointer` | ~2s, CPU (`< 1 ms`) | Map zone targets (push, flank, runby, defend, rally, expand), reinforcement mode, and squad intent | Target zones + 4-dim operational intent `[commit, hold, multiprong, disengage]` -> Rust pathing & `ProCombat` |
| **Tactical Micro** | `ProCombat` | Active combat frames, CPU | Per-unit move/attack/retreat/spell decisions conditioned on local combat + operational intent | Per-unit action & spell intent -> Rust spatial/legality decoder & SC2 commands |
| **Offline Auditing** | **Unified Full-State Multi-Critic** | Offline post-game (`< 5s` per batch) | Shared Spatial-Entity + Map-Grid Temporal Looped backbone over exact `(x, y)` units, buildings, terrain (`elevation`, `pathable`, `ramp`, `choke_openness`, `creep`), and landmarks | Omniscient WinProb/Blunder + Fog-of-War Upgrade, Macro/Tech, and Full-Map Engagement/Rotation reports |

Do not spin up disconnected single-purpose offline critic pipelines with duplicate replay parsers; add new evaluation heads onto the shared full-state extractor and backbone.

---

## 4. Codebase Clarity, Schema Retention, and Module Budgets

1. **Single Active Schema per Loader (Let Git/jj Version History)**
   - Every release binary embeds one exact pinned JSON bundle per live model into `.rodata` (`build.rs`), so there is no runtime need to support multiple historical schemas.
   - Each loader (`macro_meta.rs`, `ops_pointer.rs`, `pro_combat`) must implement **only the single current production schema** - no `v1..vN-1` loaders, extractors, or fallback branches. When upgrading a schema, replace the old schema cleanly on the upgrade branch and let Git/jj hold prior versions.
2. **Small, Single-Responsibility Modules**
   - Organize matchplay code along the linear runtime pipeline:
     `observation -> policy -> legality_and_escrow -> execution`
   - Keep production modules concise and readable (target `< 1,200` non-test lines per file). Never dump unrelated concerns back into monolithic files like `player.rs`, `macro_plan.rs`, or `operations.rs`.
3. **One Canonical Source of Truth**
   - Canonical upgrade lists, building/unit catalogs, feature orders, and schema contracts must have a single definition verified mechanically by B7 Python-vs-Rust golden parity tests (`< 1e-4` max absolute error).

---

## 5. Proportionate, High-Signal Development Loop

1. **Match Verification Cost to What Actually Changed**
   - When `ProCombat` weights and all combat Rust modules have byte-identical SHA-256 hashes to certified `main`, verify zero combat drift via hash receipt + B7 unit check + smoke duel instead of burning ~40 minutes re-running 324 unchanged combat drills.
   - Always run full Gates B-E (216g H2H, Blind-v5/v6, `dev27`, `worker-rush`, `noncombat`, D7, and 3D clips) whenever combat code or `ProCombat` weights change.
2. **Test Macro on Wide, Decisive Full-Game Pools**
   - Reinvest saved verification time into broad full-game ladder benchmarks (54-60+ games across diverse local opponents with 20-25 minute caps) so ship/hold decisions are backed by real statistical power instead of 9-game-per-race noise or 15-minute clock ties.
3. **Audit Every Wave With Offline Critics Before Writing Any Code**
   - Run the fast offline Multi-Critic X-ray on every wave's replays first. Use its ranked turning points, omissions, over-researches, and bad engagements to decide whether the real root cause is a Rust legality/mechanics bug or a model training/interface gap before touching code.
4. **Preserve Strict Scientific Hygiene**
   - Zero test/HSC28/Blind/5.0.16-8-worker leakage into training; equal weighting across clean 12-worker pro replays; plain ASCII prose (`EM_DASH=0`, `EN_DASH=0`); and `audit-generality-layering.py` passing with zero violations on every commit.
