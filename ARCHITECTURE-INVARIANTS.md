# Mothman Architecture Invariants

This document defines the 11 permanent architectural invariants governing Mothman's Rust runtime, learned micro models, tactics drill suites, evaluation scorecard, and AI Arena release pipeline. Every invariant maps directly to an automated test, linter, scorecard gate, or verification command.

---

## Layer 1: Bot Control Plane

### 1. Single Unit Owner Per Tick
Every living unit has one clear controller on a given tick. Subsystems (`siege_mode.rs`, `shade.rs`, `operations.rs`, `defense.rs`, `MineralSupport`, and `pro_policy.rs`) must not silently strip tags from another controller or drop units into an unintended fallback without an explicit handoff rule.
- Already-sieged tanks must seed initial contact grace on first observation (`siege_mode.rs`) so pre-sieged units never unsiege on tick 0.
- `is_queen_busy_with_macro` must cover all Queen macro abilities including Creep Tumor (`1694`) and generic tumor (`3691`) via shared constants (B3).
- `is_hybrid_combat_seed_enemy` must treat passive detectors (`Overseer 129`, `1912`, `Overlord`, `Observer`, `Larva`) as non-seeding while keeping `OverlordTransport (893)` able to seed defense fronts (B6).
- `throttle_front_proposals` must rank `Intent::ReadyShot` strictly ahead of `Intent::Routine` within the per-front proposal cap without bypassing into APM bloat (B5).
- `player.rs` must never send `RequestQuery` (`available_abilities` or placement queries) on the terminal `world.tick == limit` frame after the match proxy closes the socket.

### 2. Unified Combat Execution Layer (`ProImitation` == `ProHybrid` Combat)
`ProImitation` and `ProHybrid` must share the exact same combat execution engine: decoupled cadence/action/spell decoding, calibrated `spell_thresholds`, front-level backline standoff, cliff-jumper pathing, AOE/ally/Shade spatial decoders, worker-rush handling, and passive-target deprioritization.
- `ProHybrid` may differ from `ProImitation` **only** in explicit full-game ladder macro guards (ignoring 1-2 lone scout workers during early openings, protecting macro Queen Inject/Creep roles, and respecting Protoss natural wall door states).
- Never keep a combat execution fix or spell trigger exclusive to `ProHybrid`, which handicaps sparring opponents and invalidates self-play comparisons.

### 3. Explicit Tactical Role and Objective Context
Combat and worker controllers must respect the active tactical role rather than treating every unit cluster identically:
- Deprioritize passive or unarmed units (`Overseer`, `Overlord`, `Observer`, `Larva`, and unarmed structures) behind active combat threats and enemy workers when targets exist locally.
- When a raid clears defenders near an enemy TownHall, sweep into adjacent mineral patches and workers instead of shooting a full-health Hatchery, Nexus, or Command Center.
- Support both defending and attacking mass worker rushes (`worker_policy_v2`) and explicit SCV structure repair (`Repair` ability 316) when defending damaged structures.

---

## Layer 2: Model and Decoding Contract

### 4. Decoupled Cadence, Action, Spell Triggering, and Spatial Decoding
Do not merge *when to act* (`NoOp`), *how to move or attack* (active actions `1..=13`), *whether to cast a rare spell*, and *where to aim* into a single greedy `T=0.0` argmax over a 14-way softmax.
- **Policy boundary**: The learned model drives active move/attack selection over `1..=13` and spell-cast probabilities `P(Cast | Act-13)` compared against calibrated per-ability `spell_thresholds` (plus live energy, cooldown, and target-availability guards).
- **Spatial/target decoder boundary**: Clean, modular tactical geometry handles AOE cluster centers (with velocity lead and strict friendly-fire checks such as never Storming an ally cluster, B2), biological/valid target-type checks on `Snipe (2714)` / `Abduct` / `GravitonBeam` (B2), cliff-jumper pathing (`Reaper`, `Colossus`), fog-safe Adept Shade aim, and injured high-value ally selection for `Transfuse`, behind interfaces that can later swap in learned spatial or target heads.
- **Exact point-spell preservation**: `batch_proposals` may centroid-average target points only for `ATTACK` and `MOVE`, never merging distinct offensive point-spell coordinates (`Bile`, `Storm`, `Fungal`, `EMP`, `KD8`, `ForceField`, `BlindingCloud`, `Shade`, `Revelation`) (B1).

### 5. Versioned Self-Describing JSON Bundle, `< 1e-4` Parity, and Verbatim Embedding
All trained weights ship as versioned, self-describing JSON bundles (`pro_combat_v2.json`) with backward-compatible optional fields (`spell_thresholds`, `worker_policy_v2`, and variable ability head sizes `28..=31`).
- Rust forward-pass inference must match Python reference inference within `< 1e-4` max absolute error across both static and live-slot inputs.
- Release binaries (`--features pro-hybrid` / `--features pro-sparring`) embed the exact verified JSON bytes into `.rodata` verbatim, verified by SHA-256 and static ELF inspection (`0` `INTERP`, `0` `NEEDED`). Release builds must fail loudly if `MOTHMAN_PRO_EMBED_WEIGHTS` is missing or empty, and startup must error explicitly if `ProHybrid` fails to load weights (B4).
- Weight-dependent tests must read paths from environment variables (never hardcoded local paths) and assert rather than silently passing when explicitly invoked (B7).
- `matchplay` telemetry and `arena.json` must record `resolved_combat_policy` and `pro_weights_sha256` on every duel (D7).

### 6. Honest Stage-1/Stage-2 Alignment and Spell Retention Floor
Training data and RL shaping must match live runtime semantics and preserve rare high-impact abilities:
- Filter single-scout contamination out of worker combat datasets and include true worker-vs-worker combat trajectories.
- Collect Stage-2 rollouts with decoupled spell decoding active and symmetric strong opponents so rare spells (`Stimpack`, `Blink`, `Psionic Transfer`, `KD8 Charge`, `Fungal Growth`, `Transfuse`, `Steady Targeting`) receive real live exploration.
- Stage-2 shaping must include spell-impact credit, unused-energy caster death penalties, and a per-archetype live `P(Cast | Act-13)` retention gate across all core caster archetypes (not Bio Stim alone).

---

## Layer 3: Drill Construct Validity

### 7. Mandatory Preflight Construct-Validity Linter and Replay Grounding
Pro-replay contact extraction (`pro_drill_builder.py`) must use strictly recent sampled unit positions (never birth coordinates for `combat_deaths` or missing-snapshot units; D1/D2) and one canonical ability-alias table shared with `evaluate_spell_verification` plus roster checks for `Graviton Beam` (Phoenix), `Guardian Shield` (Sentry), and `KD8 Charge` (Reaper) (D4). Every generated or edited drill suite must pass `lint_suite_construct_validity` / `validate_catalog_file` before any SC2 match launches. The linter rejects:
- Cloaked or burrowed units against zero enemy detection.
- More than 30% anti-air-only army value against zero enemy combat air, or more than 35% unarmed utility / empty transport value in defense budgets.
- Per-front combat-value imbalance outside `[0.75x, 1.35x]`.
- Multi-front spawn centers within 8 tiles of mineral or geyser footprints.
- Armies above 2,500 resources mislabeled as `worker-runby`.
- Pure worker-rush spawns placed beyond 7.8 tiles loop-0 sight range.

### 8. Symmetric Objective-Matched Scoring and Active-Execution Gate
Arena scoring (`tools/sc2-tactics-arena.py`) must align win conditions with the tactical skill being tested:
- Multi-front `all_fronts` scoring uses symmetric aggregate trade or weighted front majority rather than forcing a `Draw` on a blowout because one stray unit fled; `evaluate_combat_verdict` keeps `ko_unarmed_only` symmetric across P1 and P2 outside fixed-defense drills (D5).
- Under `allow_disengage: True`, short tactical kiting/retreats stay safe while continuous quiet front abandonment past `max(2 * concede_grace_loops, 336)` loops symmetrically concedes the abandoned front (active off-site combat resets the timer; D8).
- `mineral-defense` deducts TownHall HP damage in `net_econ_score` and caps post-clear empty mining tails after all raiders die.
- `concave_arc_width` and `role_inversion_pct` are computed per front cluster, not pooled across corners of the map; open-field combat drills disable anchor-Hatchery Larva luring and protect hidden anchor TownHalls on open non-combat drills.
- `repair-hold` requires at least 1 accepted SCV `Repair` command (ability 316) to pass; `support-survival`, `building-cleanup`, and all `sc2-nc-*` objectives require `active_orders > 0` plus pro-hygiene thresholds (`reject_rate <= 10%`, `peak_apm <= 600`, `thrash_rate <= 15%`).

---

## Layer 4: Unhackable Evaluation and Film Loop

### 9. Four-Pillar Scorecard and Symmetric Candidate Benchmarking
Every model or runtime change is evaluated with `tools/eval-loop/pro_realism_scorecard.py` against a pinned `CombatPolicy::Default` baseline, a frozen prior anchor, and symmetric `Candidate vs Candidate` self-play across all four pillars:
- **Pillar A (Active Engagement)**: Equal-weighted P1/P2 midpoint centering (excluding `Beacon*` units and anchor TownHalls), worker-front fallback on worker-rush and repair drills, strict active engagement rejecting pure-flee `Move`-only orders and `<= 2` order AFK clips on fights longer than 5 seconds (`112` loops), plus `active_fight_pct`.
- **Pillar B (Pro Fidelity & Spell Gate)**: Vote-weighted **per-context** JSD/TV/KL (`per_context_js_divergence_bits`, immune to Simpson's paradox, with `context_coverage` and `small_sample_contexts`, D3) alongside explicitly renamed marginal `action_mix_jsd` and equal-weight macro per-scenario JSD against held-out validation pro replays, Base75689-verified ability decoding (`spell_timeline.py`, including Arena `(708, 0)` Steady Targeting, `Repair`, `MineralWalk/Gather`, `Revelation`, and `Neural Parasite`), and a symmetric P1/P2 Per-Caster Spell Activation Table gated on `SUpgradeEvent` truth with `RED` failure on any 0% expected caster.
- **Pillar C (Combat Quality)**: Paired arena and tracker-verified net trade, worker survival, command rejections, APM, directional and median-case thrash, and replay determinism. Before-vs-after comparisons (`compare_reports`) must recompute all deltas strictly over common, `clean_setup == True` cases and explicitly list all excluded cases with reasons (D6).
- **Pillar D (Non-Combat & Specialized Objectives)**: Objective score, active-order gate, repair gate, and pro-hygiene compliance.

### 10. Automated Per-Clip Anomaly Triage and Visual Film Sign-Off
Every scorecard run automatically emits an `anomaly_report` flagging clips with `low_command_afk`, `zero_offensive_flee`, `expected_caster_zero_casts`, `low_active_fight_pct` (`< 25%`), `zero_damage_stalemate`, `lopsided_timeout_draw` (`|net_trade| >= 500`), `repair_hold_zero_repair`, or `noncombat_zero_orders`.
- Any clip flagged `RED` requires visual frame-by-frame inspection of rendered keyframes before promoting a model checkpoint or updating the live Film Room.

### 11. Split Isolation, Determinism, and Ladder Release Gates
Scientific rigor and live ladder safety are enforced mechanically:
- **Zero leakage**: Held-out 2026 `test` origins in `splits.json` and the 27 reserved origins in `tools/eval-loop/expansion_contacts.json` are excluded from all training, suite generation, and tuning. `pro_realism_scorecard.py` defaults to `--pro-fold validation` and refuses `--pro-fold test` without `--allow-test-fold` (reserved for one-shot blind sign-off).
- **Determinism & default preservation**: `CombatPolicy::Default` keeps 0/6 byte-exact shadow replay diff against baseline; embedded policy binaries pass byte-exact replay determinism (`duel_replay.py`).
- **AI Arena release gates**: All 8 Rust ladder archives (`Mothman-{Z,T,P,X,ZR,TR,PR,XR}`) must pass `native_register.verify_archive`, 8/8 `native_refresh smoke` across all 16 sides (`0` crashes, `0` rejections), 24/24 certified opening pairs (`rust_practice.py` + `native_refresh certify`), `native_refresh check refresh-<source12>`, and independent live readback via `fetch-aiarena-replays.yml`, `native_standings.py`, and `native_refresh sync` confirming all 8 Racket controls untouched.

---

## Invariant-to-Gate Verification Matrix

| # | Invariant | Primary Files | Automated Gate / Command |
| :-: | :--- | :--- | :--- |
| 1 | Single unit owner per tick (B3, B5, B6) | `crates/mothman/src/{arbitration.rs,scheduler.rs,economy.rs,ids.rs}`, `bin/matchplay/{player.rs,siege_mode.rs,rally.rs}`, `formal/MothmanProofs/{Arbitration,Economy,Rally}.lean` | `make verify-formal`; `cargo +nightly-2026-08-15 test --offline --locked --features pro-hybrid`; `python3 -B -m tools.native_refresh smoke ...` |
| 2 | Unified combat execution layer | `crates/mothman/src/defense/pro_policy.rs`, `player.rs` | `cargo +nightly-2026-08-15 clippy --offline --locked --all-targets --features pro-hybrid -- -D warnings`; `pro_realism_scorecard.py` P1 vs P2 parity |
| 3 | Explicit tactical role & objective context | `crates/mothman/src/defense/pro_policy.rs`, `tools/eval-loop/pro_combat_schema.py` | `cargo +nightly-2026-08-15 test --offline --locked --features pro-hybrid`; `worker-rush-v2.5` & `noncombat-v2.5` scorecard gates |
| 4 | Decoupled cadence, action, spell & spatial decoding (B1, B2) | `crates/mothman/src/defense/pro_policy.rs`, `shade.rs`, `formal/MothmanProofs/Batching.lean` | `make verify-formal`; `cargo test` B1/B2 unit tests; `pro_realism_scorecard.py` Pillar A AFK gate + Pillar B Per-Caster Spell Activation Table (`0` RED) |
| 5 | Versioned JSON, `< 1e-4` parity, embed & telemetry (B4, B7, D7) | `tools/eval-loop/pro_combat_schema.py`, `crates/mothman/{build.rs,src/defense/pro_policy.rs}` | `cargo +nightly-2026-08-15 test --offline --locked --features pro-hybrid` (golden parity + `--ignored` with env var); `readelf -l -d` + SHA-256 check |
| 6 | Honest Stage-1/2 alignment & spell retention | `tools/eval-loop/{pro_combat_extract.py,train_pro_combat_v2.py,pro_combat_stage2.py}` | `python3 -B -m unittest tools/eval-loop/test_pro_combat_v2.py`; Stage-2 per-archetype retention gate |
| 7 | Preflight construct-validity linter & replay grounding (D1, D2, D4) | `tools/eval-loop/pro_drill_builder.py` | `python3 -B -m unittest tools/eval-loop/test_pro_drill_builder.py` (D1/D2/D4 tests); `validate_catalog_file` on every suite |
| 8 | Symmetric objective-matched scoring (D5, D7, D8) | `tools/sc2-tactics-arena.py`, `tools/arena-scenarios.json` | Arena D5/D7/D8 swapped-sides, telemetry & disengage tests; `pro_realism_scorecard.py` Pillar C & Pillar D gates |
| 9 | 4-pillar scorecard, per-context JSD & paired-clean deltas (D3, D6) | `tools/eval-loop/{pro_realism_scorecard.py,spell_timeline.py}` | `python3 -B -m unittest tools/eval-loop/test_pro_realism_scorecard.py tools/eval-loop/test_spell_timeline.py` (D3/D6 tests) |
| 10 | Automated anomaly triage & visual film sign-off | `tools/eval-loop/pro_realism_scorecard.py`, `tools/eval-loop/publish_pro_film_clips.py` | `anomaly_report.visual_signoff_required` triage + frame-by-frame review of rendered `.webp` contact sheets |
| 11 | Split isolation, determinism & release gates | `tools/audit-generality-layering.py`, `tools/native_refresh.py`, `tools/eval-loop/{duel_replay.py,native_standings.py}` | `python3 -B tools/audit-generality-layering.py --revset @ --require-all-owm-dims --strict-pro-constants --require-perception`; `native_refresh {smoke,certify,check,sync}` |
