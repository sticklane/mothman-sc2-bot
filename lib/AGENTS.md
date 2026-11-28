# Mothman SC2 Bot Code Layering & Architectural Rules (`lib/`)

These rules govern all production bot code under `lib/` (and its entrypoints under `bots/` and `sim/`). Every change must preserve strict downward dependency flow, single-authority ownership, pro-data/physics generality, and Gate 0.5 compliance.

---

## 1. Strict 5-Layer Architecture (Downward DAG Only)

Lower layers MUST NOT depend on higher layers. Cross-layer shortcuts, duplicated scans, and parallel authority paths are forbidden.

### Layer 0: Wire Protocol & Action Governor
- **Modules:** `lib/sc2-protobuf-ws.rkt`
- **Owns:** SC2 protobuf observation/action encode and decode, live game-data capability parsing (including `CloakState=4` `CloakedAllied` and SC2 `4.10` vs. `5.0+` ability/upgrade availability), spam/backoff deduplication, and continuous value/cost APM governing under a single max-APM cap.
- **Rules:**
  - **Zero hardcoded APM thresholds or tier ceilings** (`HARDCODED_APM_TIERS=0`). Action prioritization must use continuous value-per-event-cost scheduling and live EMA reserve, never fixed tier percentages or static token floors.
  - Keep wire-governor and translation hot paths `O(K log K)` or better (never `O(K^2)` selection loops over per-frame candidate lists).
  - Never place macro, build-order, or opponent/map-specific strategy logic in Layer 0.

### Layer 1: Unified Frame Perception Layer
- **Modules:** `lib/perception/frame-perception.rkt` (`#lang racket/base`, leaf module), `lib/perception/frame-perception-typed.rkt` (`#lang typed/racket/base`, zero-chaperone `#:opaque FramePerception` facade)
- **Owns:** A **single `O(N)` pass per game frame** producing one immutable `frame-perception` snapshot:
  - Pre-classified ally/enemy unit and building partitions (`ally-combat-units`, `ally-workers`, `ally-queens`, `ally-spellcasters`, `ally-detectors`, `ally-transports`, `ally-injured-transfuse`, `ally-ths`, `enemy-combat-units`, `enemy-detectors`, `enemy-cloaked-or-burrowed`, `enemy-ths`, etc.).
  - `O(1)` counts by symbol (`ally-counts`, `ally-in-prog-counts`, `ally-total-counts`, `enemy-counts`), tag lookup maps (`ally-by-tag`, `enemy-by-tag`), `ally-army-supply`, `has-home-economy-base?`, and structural `cache-signature`.
  - Pre-indexed `4.0t` fixnum-keyed spatial grids (`ally-ground-grid`, `ally-all-grid`, `enemy-ground-grid`, `enemy-all-grid`) and shared spatial queries (`fp-grid-for-each-within`, `fp-grid-count-within`, `fp-grid-nearest`, `fp-grid-cluster-score`, memoized `fp-enemy-splash-safe?`).
  - Canonical home-perimeter threat signals (`enemy-near-th-{14,26,38,40}?`, `enemies-within-38-of-th`, `nearest-enemy-to-own-th-dist`).
- **Rules:**
  - `build-frame-perception` MUST be called **once per frame** at runtime step entry and passed/consumed across L2, L3, and L4 (`PERCEPTION_WIRED=OK`).
  - **No redundant per-frame raw-list scans:** Do not write new `O(N^2)` radius scans, bespoke spatial grids, or repeated `(count (lambda ...) ally-units)` loops in L2/L3/L4 when Layer 1 exposes (or can cleanly expose) that signal. If a new per-frame signal is needed by multiple consumers, add it once in Layer 1.
  - Typed Racket modules MUST consume Layer 1 through `frame-perception-typed.rkt` (`#:opaque`) so typed/untyped boundaries incur zero chaperone overhead.
  - Keep `frame-perception.rkt` a leaf module (only `racket/base`, `racket/flonum`, `racket/fixnum`, `racket/vector`; zero cyclic requires).

### Layer 1.5: Opponent World Model (OWM Belief Layer)
- **Modules:** `lib/opponent-world-model.rkt`
- **Owns:** 7-dimensional fog-of-war opponent inference (bases, gases, workers, income/unaccounted spend, production/imminent supply, army/threat, upgrades) exposed via `owm-control-signals`.
- **Rules:**
  - All 7 dimensions must remain actively wired into L2/L3/L4 control decisions (`OWM_WIRED=7/7`).
  - Do not duplicate opponent-economy or tech-timing inference ad-hoc inside macro or tactical modules; read `owm-control-signals`.

### Layer 2: Declarative Game Plan, Pro Baselines & Single-Authority Escrow
- **Modules:** `lib/plan/pro-curves.rkt`, `lib/plan/macro-game-plan.rkt`, `lib/econ/escrow-engine.rkt`, `lib/plan/worker-saturation-policy.rkt`, `lib/priority-macro-brain.rkt`, `lib/build-orders/cheese.rkt`
- **Owns:** Declaring *what* we want (pro-backed matchup curves, target composition weights, tech DAG roots, game conditions) and letting the **Escrow Engine** decide *when* to spend, save, expand, or pull gas workers using time-horizon slack `(T_fund, M_slack, G_slack)` and flow-balanced gas (`G*`).
- **Rules:**
  - **Single spending authority:** All macro spending decisions flow through the declarative plan and `escrow-engine.rkt`.
  - **Forbidden:**
    - Do NOT add `#:bypass-escrow?` flags or `*-ignores-*-escrow?` overrides. If a priority item fails to fund on time, fix its declarative goal priority, tech prerequisite DAG, or escrow slack/flow math.
    - Do NOT add duplicate gas-pull valves or static bank-threshold gas ladders outside `escrow-engine.rkt` and `worker-saturation-policy.rkt`.
    - Do NOT perform direct side-channel mineral/gas steals in `bot-runtime.rkt` that bypass the macro decision and escrow engine.
  - Always couple gas demand to mineral-feasible burn (`eff-g-burn-H`) and non-additive `max` escrow floors so mineral-starved banks neither starve early tech nor spiral into gas-rich/mineral-starved (`GRM`) deadlocks.

### Layer 3: Unified Operation Controller
- **Modules:** `lib/tactics/operation-controller.rkt`, `lib/sc2-combat-eval.rkt`
- **Owns:** Single authoritative army operational mode (`defend-home`, `pre-arc-hold`, `regroup-stage`, `flank-rotate`, `commit-push`, `retreat-regroup`), consuming Layer 1 `frame-perception`, Layer 1.5 `owm-control-signals`, and combat evaluation.
- **Rules:**
  - All runtime army posture signals (`eff-fap-posture`, `l34-defending-home?`, `l34-mass-staging?`) MUST derive directly from `tactical-op-plan`.
  - Do NOT introduce parallel ad-hoc hold/retreat booleans in `bot-runtime.rkt`.
  - Own-territory defense (`<= 38t` of any owned TownHall, with `112f` recent-home-threat holdover) must never emit `'retreat-regroup`. Keep `(pair? own-th-pts)` guards intact for isolated Arena drills.

### Layer 4: Tactical Micro, Positioning, Spellcasters & Transports
- **Modules:** `lib/tactics/concave-positioning.rkt`, `lib/tactics/unit-mode-micro.rkt`, `lib/tactics/pro-spellcaster-micro.rkt`, `lib/tactics/transport-drop-micro.rkt`, `lib/tactics/mode-and-stealth-safety.rkt`, `lib/tactics/multiprong-coordinator.rkt`, `lib/plan/nydus.rkt`, `lib/plan/map-elements-and-experiments.rkt`
- **Owns:** Pure tactical execution (concave/pre-arc/ramp positioning, unit modes, spellcasting, transport/Nydus drops, multiprong harass).
- **Rules:**
  - Consume Layer 1 `frame-perception` (via optional `#:perception [fp #f]` for backward-compatible standalone tests) and Layer 3 `tactical-op-plan`.
  - Never make macro/economy spend decisions inside Layer 4.
  - Always gate version-specific SC2 abilities (`4.10` vs. `5.0+`, e.g. Interference Matrix, Microbial Shroud) against live game data; never spam channeled/unload/toggle orders without channel-lock cooldowns.

### Thin Orchestration Shell (`lib/bot-runtime.rkt`)
- **Owns ONLY:** Frame lifecycle orchestration: build `frame-perception` once -> update OWM -> run Layer 2 plan/escrow and execute approved macro actions -> run Layer 3 operation controller -> run Layer 4 tactical modules -> emit typed actions to Layer 0.
- **Monolith Shrink Rule:** Do NOT add new domain math, raw scanning loops, or policy ladders into `lib/bot-runtime.rkt` or `lib/priority-macro-brain.rkt`. Place new logic in the proper layer module and opportunistically collapse legacy overrides so monolith LOC and loop-comment counts trend downward.

---

## 2. Generality, Pro-Data & ABI Invariants

1. **Zero Opponent or Map Hardcoding (`GENERALITY_HITS=0`):** Never branch on opponent bot names, ladder handles, or specific map names inside `lib/`. Derive behavior strictly from SC2 geometry, unit/ability physics, and pro replay statistics (`tools/iteration-loop/pro_baselines.json`).
2. **No Raw Magic Frame Cutoffs (`--strict-pro-constants`):** Express time windows via `(SC2-SECONDS->FRAMES ...)` and document physics or pro-data backing for behavioral constants.
3. **Preserve Core Struct ABIs (`ABI=19/35/14/15`):** Do not change the field arity of core serialized/tested structs (`live-bot-runtime`, `opponent-world-model`, etc.). Use weak side-tables (`make-weak-hasheq`) or dedicated layer structs for new per-instance state, and clear them cleanly in reset hooks.
4. **Prose & Code Hygiene:** Keep comments and docstrings in crisp plain English with zero em dashes or en dashes (`EM_DASH=0`, `EN_DASH=0`).

---

## 3. Mandatory Verification Gate (Gate 0.5 + Gate 1)

Before submitting any change in `lib/`, `bots/`, or `sim/` for benchmarking or commit:
1. Run Gate 0.5 with strict flags:
   ```bash
   python3 tools/audit-generality-layering.py --revset @ --require-all-owm-dims --strict-pro-constants --require-perception
   ```
   Confirm `GENERALITY_HITS=0`, `HARDCODED_APM_TIERS=0`, `LAYERING_VIOLATIONS=0`, `PRO_CONST_FLAGS=0`, `OWM_WIRED=7/7`, `PERCEPTION_WIRED=OK`, `STRAY_ZO=0`, and `ABI=19/35/14/15`.
2. Compile and run unit tests using an isolated `PLTCOMPILEDROOTS=/tmp/lane_<name>_zo:` directory and delete it afterward so zero `.zo` bytecode files enter the repository.
3. Restore `data/racket_native_match_telemetry.jsonl` if touched by tests (`FINAL_TELEMETRY_DIFF=0`).
