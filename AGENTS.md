# Mothman SC2 Bot Workspace Agent Rules

## 1. Bot Architecture & Code Layering (Authoritative in `lib/AGENTS.md`)
All production bot code under `lib/`, `bots/`, and `sim/` follows a strict 5-layer downward DAG (`Layer 0 Wire/Governor` <- `Layer 1 Unified Frame Perception` <- `Layer 1.5 7-Dim OWM Belief` <- `Layer 2 Declarative Macro Plan & Single-Authority Escrow` <- `Layer 3 Unified Operation Controller` <- `Layer 4 Tactical Micro/Spellcasters/Transports`), orchestrated by a thin shell in `lib/bot-runtime.rkt`.

- **Read `lib/AGENTS.md` before modifying any Racket bot code.**
- **Zero hardcoded APM tiers** (`HARDCODED_APM_TIERS=0`), **zero opponent/map-name hardcoding** (`GENERALITY_HITS=0`), **zero new escrow bypasses or duplicate gas valves** (`LAYERING_VIOLATIONS=0`), **all 7 OWM dimensions wired** (`OWM_WIRED=7/7`), and **Layer 1 `frame-perception` wired across L2/L3/L4** (`PERCEPTION_WIRED=OK`).
- **Mandatory Gate 0.5 check** on every code change:
  ```bash
  python3 tools/audit-generality-layering.py --revset @ --require-all-owm-dims --strict-pro-constants --require-perception
  ```

## 2. Continuous Background Evaluation & Zero Repo Lock
- Never run un-snapshotted SC2 Podman containers directly against the live working directory while editing or compiling Racket code.
- Use `tools/continuous-eval-daemon.py` for non-blocking background ladder matches and real-SC2 tactical drills (`tools/sc2-tactics-arena.py --stream-jsonl`), which runs against immutable Btrfs CoW snapshots under `/home/sjaconette/sc2-local-arena/snapshots/` with in-snapshot `.zo` precompilation.
- All heavy runtime artifacts (snapshots, replays, SQLite databases, logs, rendered media) MUST live strictly outside this repository under `/home/sjaconette/sc2-local-arena/`.

## 3. Repository, VCS (`jj`) & Hygiene Rules
- Prefer Jujutsu (`jj`) over raw `git` for day-to-day VCS operations (`jj status`, `jj diff`, `jj describe`, `jj new`, `jj bookmark`, `jj git push`).
- Keep `tests/run-all-tests.rkt` fast (`< 5s` default) and compile test runs into isolated temporary `PLTCOMPILEDROOTS=/tmp/...:` directories (deleting them afterward so `STRAY_ZO=0`).
- Never commit `.zo` bytecode, `ladder/.cache/mothman_standalone_elf`, dirty `data/racket_native_match_telemetry.jsonl`, `scratch/*`, `.sqlite`, or media files.
- Keep prose in code comments, docs, and public reports plain and crisp with zero prose em dashes (`EM_DASH=0`) or en dashes (`EN_DASH=0`).
- Every AI Arena release must pass compiled BotZip smoke across `Mothman-{Z,T,P,X,XC}`, verify all `12/12` active bots (`v1`, `v2`, `Version C`) live after `deploy-aiarena.yml`, and pass Carbon prose review before publishing `gh-pages`.
