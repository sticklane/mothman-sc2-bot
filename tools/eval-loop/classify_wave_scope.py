#!/usr/bin/env python3
"""Fail-closed wave scope classifier for macro-only micro canary gating.

Inspects changed files in a Jujutsu (jj) revset against live `main` (or an explicit
file list) and classifies the wave as either:
- `macro_canary`: ONLY when EVERY changed file matches the strict macro/opening/
  economy/book/docs/tests allowlist AND ZERO files touch combat micro, spells,
  unit abilities, neural weights/models, operations, arbitration, threats, world,
  runtime, or player orchestration.
- `full_gates`: Default fail-closed classification whenever ANY combat, neural,
  operations, build, or unrecognized file is changed (or when the diff is empty or
  unreadable).

Macro-canary Gate B-E contract:
- Gate A ALWAYS runs in full (smoke16, openings48, random-scout, all 27 full games).
- Gates B-D run a fast combat canary (~4-5m at --jobs 14):
  dev27-v2.5b + prod-gaps-v3.5 (2-arm swapped H2H + cand-hyb-both + dev27 Pro-Realism
  scorecard) + worker-rush-v2.5b + noncombat-v2.5b + D7 self-determinism on all canary
  suites.
- Fail-closed auto-escalation: if ANY canary scenario has unexpected real_combat_diff > 0,
  ANY caster RED failure (P1 or P2), ANY D7 mismatch, ANY worker-rush RED, or ANY dev27
  Per-Ctx JSD / engagement regression, immediately escalate to `full_gates` (all 417
  matches + Blind-v5/v6).
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import subprocess
import sys
from pathlib import Path
from typing import Any

REPO_ROOT_DEFAULT = Path(__file__).resolve().parents[2]

# Strict explicit denylist checked BEFORE allowlist (belt + suspenders).
FORCE_FULL_GATES_PATTERNS: tuple[str, ...] = (
    "models/*",
    "**/models/*",
    "*pro_combat*.json",
    "*macro_meta*.json",
    "*ops_pointer*.json",
    "crates/mothman/build.rs",
    "crates/mothman/Cargo.toml",
    "crates/mothman/Cargo.lock",
    "crates/mothman/src/lib.rs",
    "crates/mothman/src/actions.rs",
    "crates/mothman/src/arbitration.rs",
    "crates/mothman/src/perception.rs",
    "crates/mothman/src/scheduler.rs",
    "crates/mothman/src/tactics.rs",
    "crates/mothman/src/unit_data*",
    "crates/mothman/src/**/unit_data*",
    "crates/mothman/src/defense/*",
    "crates/mothman/src/defense.rs",
    "crates/mothman/src/neural/*",
    "crates/mothman/src/neural.rs",
    "crates/mothman/src/owm/*",
    "crates/mothman/src/owm.rs",
    "crates/mothman/src/runtime/*",
    "crates/mothman/src/runtime.rs",
    "crates/mothman/src/transport/*",
    "crates/mothman/src/transport.rs",
    "crates/mothman/src/world/*",
    "crates/mothman/src/world.rs",
    "crates/mothman/src/local/macro_meta.rs",
    "crates/mothman/src/local/ops_pointer.rs",
    "crates/mothman/src/local/map_graph.rs",
    "crates/mothman/src/local/observation.rs",
    "crates/mothman/src/local/transport.rs",
    "crates/mothman/src/local/warp.rs",
    "crates/mothman/src/bin/dispatch.rs",
    "crates/mothman/src/bin/guards.rs",
    "crates/mothman/src/bin/matchplay.rs",
    "crates/mothman/src/bin/matchplay/player.rs",
    "crates/mothman/src/bin/matchplay/threats.rs",
    "crates/mothman/src/bin/matchplay/operations.rs",
    "crates/mothman/src/bin/matchplay/operations/*",
    "crates/mothman/src/bin/matchplay/air_site.rs",
    "crates/mothman/src/bin/matchplay/approach.rs",
    "crates/mothman/src/bin/matchplay/battery.rs",
    "crates/mothman/src/bin/matchplay/egress.rs",
    "crates/mothman/src/bin/matchplay/flight.rs",
    "crates/mothman/src/bin/matchplay/rally.rs",
    "crates/mothman/src/bin/matchplay/rush.rs",
    "crates/mothman/src/bin/matchplay/scanner.rs",
    "crates/mothman/src/bin/matchplay/shade.rs",
    "crates/mothman/src/bin/matchplay/siege_mode.rs",
    "*pro_policy*",
    "*combat*",
    "*micro*",
)

# Strict allowlist: ONLY paths explicitly listed here qualify for macro_canary.
# Any file outside this list defaults to full_gates (fail-closed).
MACRO_CANARY_ALLOWLIST_PATTERNS: tuple[str, ...] = (
    # Books and opening tables
    "crates/mothman/src/books/*",
    "crates/mothman/src/books.json",
    "crates/mothman/src/profiles/books.rs",
    "crates/mothman/src/bin/matchplay/book_order.rs",
    "crates/mothman/src/bin/matchplay/book_trace.rs",
    "crates/mothman/src/bin/matchplay/continuation.rs",
    "crates/mothman/src/bin/matchplay/pool.json",
    "crates/mothman/src/bin/matchplay/pool.rs",
    "crates/mothman/src/bin/matchplay/opening_job_tests.rs",
    # Pure macro, production, economy, worker mining, and building placement
    "crates/mothman/src/bin/matchplay/macro_plan.rs",
    "crates/mothman/src/bin/matchplay/natural.rs",
    "crates/mothman/src/bin/matchplay/support_tech.rs",
    "crates/mothman/src/bin/matchplay/research.rs",
    "crates/mothman/src/bin/matchplay/roach_tech.rs",
    "crates/mothman/src/bin/matchplay/chrono.rs",
    "crates/mothman/src/bin/matchplay/orbital.rs",
    "crates/mothman/src/bin/matchplay/inject.rs",
    "crates/mothman/src/bin/matchplay/creep.rs",
    "crates/mothman/src/bin/matchplay/clear_pad.rs",
    "crates/mothman/src/bin/matchplay/strategy.rs",
    "crates/mothman/src/bin/matchplay/worker_scout.rs",
    "crates/mothman/src/economy/workers.rs",
    "crates/mothman/src/economy/harvest.rs",
    "crates/mothman/src/economy/gas.rs",
    "crates/mothman/src/economy/escrow.rs",
    "crates/mothman/src/economy/larva.rs",
    "crates/mothman/src/economy/production_building.rs",
    "crates/mothman/src/economy/supply.rs",
    "crates/mothman/src/local/building.rs",
    "crates/mothman/src/local/building/escape.rs",
    "crates/mothman/src/local/mining.rs",
    "crates/mothman/src/local/mining/*",
    "crates/mothman/src/local/income.rs",
    "crates/mothman/src/local/production.rs",
    "crates/mothman/src/local/wall.rs",
    "crates/mothman/src/local/wall/*",
    "crates/mothman/src/local/creep_layout.rs",
    "crates/mothman/src/local/goals.rs",
    "crates/mothman/src/local/horizon.rs",
    # Non-runtime docs, memory receipts, and pure unit tests
    "docs/*",
    "*.md",
    "memory/*",
    "crates/mothman/src/*_tests.rs",
    "crates/mothman/src/**/*_tests.rs",
    "crates/mothman/tests/*",
)

MACRO_CANARY_CONTRACT: dict[str, Any] = {
    "gate_a": "full (smoke16, openings48, random-scout, all 27 full games)",
    "canary_suites": [
        "dev27-v2.5b (2-arm swapped H2H + cand-hyb-both + Pro-Realism scorecard)",
        "prod-gaps-v3.5 (2-arm swapped H2H + cand-hyb-both)",
        "worker-rush-v2.5b (cand-hyb-both)",
        "noncombat-v2.5b (cand-hyb-both)",
    ],
    "determinism": "D7 self-determinism across 100% of canary P1 transcripts",
    "auto_escalate_to_full_gates_if": [
        "real_combat_diff > 0 on any canary scenario",
        "any caster RED failure (P1 or P2)",
        "any D7 self-determinism mismatch",
        "any worker-rush RED failure",
        "dev27 Per-Ctx JSD regression (> baseline + 0.005 bits) or engagement drop",
    ],
}

FULL_GATES_CONTRACT: dict[str, Any] = {
    "gate_a": "full (smoke16, openings48, random-scout, all 27 full games)",
    "gates_b_to_e": "all 8 dev suites (216g swapped H2H + 108g cand-hyb-both) + worker-rush + noncombat + film-repro (DetHyb/DetPro) + D7 100% + Blind-v5/v6",
}


def _normalize_path(raw: str) -> str:
    clean = raw.strip().replace("\\", "/")
    while clean.startswith("./"):
        clean = clean[2:]
    return clean


def _matches_any(path: str, patterns: tuple[str, ...]) -> str | None:
    name = Path(path).name
    for pat in patterns:
        if fnmatch.fnmatch(path, pat):
            return pat
        if "/" not in pat and fnmatch.fnmatch(name, pat):
            return pat
    return None


def classify_changed_files(changed_files: list[str]) -> dict[str, Any]:
    """Fail-closed classifier over repository-relative file paths."""
    normalized = sorted({_normalize_path(p) for p in changed_files if p.strip()})
    if not normalized:
        return {
            "scope": "full_gates",
            "reasons": ["Empty diff (fail-closed: default to full_gates)"],
            "changed_files": [],
            "allowed_files": [],
            "blocking_files": [],
            "contract": FULL_GATES_CONTRACT,
        }

    allowed: list[str] = []
    blocking: list[str] = []
    reasons: list[str] = []

    for path in normalized:
        # Pure markdown / docs / memory receipts never trigger combat substring false positives.
        is_pure_doc_or_memory = path.startswith("docs/") or path.startswith("memory/") or path.endswith(".md")
        if not is_pure_doc_or_memory:
            deny_pat = _matches_any(path, FORCE_FULL_GATES_PATTERNS)
            if deny_pat is not None:
                blocking.append(path)
                reasons.append(f"{path}: matches combat/model/core denylist ({deny_pat})")
                continue

        allow_pat = _matches_any(path, MACRO_CANARY_ALLOWLIST_PATTERNS)
        if allow_pat is None:
            blocking.append(path)
            reasons.append(f"{path}: not in strict macro-only allowlist (fail-closed)")
        else:
            allowed.append(path)

    if blocking:
        return {
            "scope": "full_gates",
            "reasons": reasons,
            "changed_files": normalized,
            "allowed_files": allowed,
            "blocking_files": blocking,
            "contract": FULL_GATES_CONTRACT,
        }

    return {
        "scope": "macro_canary",
        "reasons": [
            f"All {len(allowed)} changed file(s) strictly within macro/opening/economy/book/docs allowlist and zero combat/model files touched."
        ],
        "changed_files": normalized,
        "allowed_files": allowed,
        "blocking_files": [],
        "contract": MACRO_CANARY_CONTRACT,
    }


def changed_files_for_revset(repo_root: Path, revset: str) -> list[str]:
    """Read changed file paths for a JJ revset using standalone `jj --no-pager`."""
    cmd = [
        "jj",
        "--no-pager",
        "-R",
        str(repo_root),
        "diff",
        "-r",
        revset,
        "--name-only",
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if res.returncode != 0:
        raise RuntimeError(f"jj diff failed (rc={res.returncode}): {res.stderr.strip()}")
    return [line.strip() for line in res.stdout.splitlines() if line.strip()]


def evaluate_canary_escalation(
    metrics: dict[str, Any],
    *,
    max_jsd_tolerance: float = 0.005,
) -> dict[str, Any]:
    """Fail-closed auto-escalation check on macro_canary Gate B-D results."""
    reasons: list[str] = []

    rcd = metrics.get("real_combat_diff_count")
    if not isinstance(rcd, int) or rcd < 0:
        reasons.append("Missing or invalid real_combat_diff_count (fail-closed)")
    elif rcd > 0:
        reasons.append(f"Unexpected combat diff on macro-only wave: real_combat_diff_count={rcd}")

    for side in ("p1_caster_red", "p2_caster_red"):
        val = metrics.get(side)
        if isinstance(val, list):
            cnt = len(val)
        elif isinstance(val, int) and val >= 0:
            cnt = val
        else:
            reasons.append(f"Missing or invalid {side} (fail-closed)")
            continue
        if cnt > 0:
            reasons.append(f"Caster RED failure detected: {side}={cnt}")

    d7_mis = metrics.get("d7_mismatches")
    if not isinstance(d7_mis, int) or d7_mis < 0:
        reasons.append("Missing or invalid d7_mismatches (fail-closed)")
    elif d7_mis > 0:
        reasons.append(f"D7 determinism failure: d7_mismatches={d7_mis}")

    wr_red = metrics.get("worker_rush_red")
    if not isinstance(wr_red, int) or wr_red < 0:
        reasons.append("Missing or invalid worker_rush_red (fail-closed)")
    elif wr_red > 0:
        reasons.append(f"Worker-rush RED failure: worker_rush_red={wr_red}")

    b_jsd = metrics.get("baseline_dev27_jsd")
    c_jsd = metrics.get("candidate_dev27_jsd")
    if not isinstance(b_jsd, (int, float)) or not isinstance(c_jsd, (int, float)):
        reasons.append("Missing or invalid baseline/candidate dev27 Per-Ctx JSD (fail-closed)")
    elif float(c_jsd) > float(b_jsd) + max_jsd_tolerance:
        reasons.append(
            f"dev27 Per-Ctx JSD regressed: {float(b_jsd):.4f} -> {float(c_jsd):.4f} "
            f"(+{float(c_jsd) - float(b_jsd):.4f} > +{max_jsd_tolerance:.4f})"
        )

    b_eng = metrics.get("baseline_dev27_engaged_pct")
    c_eng = metrics.get("candidate_dev27_engaged_pct")
    if not isinstance(b_eng, (int, float)) or not isinstance(c_eng, (int, float)):
        reasons.append("Missing or invalid baseline/candidate dev27 engaged_pct (fail-closed)")
    elif float(c_eng) < float(b_eng):
        reasons.append(
            f"dev27 engagement dropped: {float(b_eng):.1f}% -> {float(c_eng):.1f}%"
        )

    escalate = bool(reasons)
    return {
        "escalate_to_full_gates": escalate,
        "recommended_scope": "full_gates" if escalate else "macro_canary_passed",
        "reasons": reasons if escalate else ["All macro_canary guards passed cleanly."],
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=REPO_ROOT_DEFAULT,
        help="JJ repository root (default: repo containing this script)",
    )
    parser.add_argument(
        "--revset",
        default=None,
        help="JJ revset to inspect (e.g. 'main..@' or '@')",
    )
    parser.add_argument(
        "--files",
        nargs="*",
        default=None,
        help="Explicit list of changed repo-relative file paths (bypasses jj diff)",
    )
    parser.add_argument(
        "--check-canary-results",
        type=Path,
        default=None,
        help="Optional JSON file with macro_canary metrics to test fail-closed escalation",
    )
    args = parser.parse_args(argv)

    if args.check_canary_results is not None:
        raw = json.loads(args.check_canary_results.read_text(encoding="utf-8"))
        out = evaluate_canary_escalation(raw)
        print(json.dumps(out, indent=2))
        return 2 if out["escalate_to_full_gates"] else 0

    if args.files is not None:
        files = list(args.files)
    elif args.revset is not None:
        try:
            files = changed_files_for_revset(args.repo_root.resolve(), args.revset)
        except RuntimeError as exc:
            out = {
                "scope": "full_gates",
                "reasons": [f"Unable to read jj diff (fail-closed): {exc}"],
                "changed_files": [],
                "allowed_files": [],
                "blocking_files": [],
                "contract": FULL_GATES_CONTRACT,
            }
            print(json.dumps(out, indent=2))
            return 0
    else:
        parser.error("Provide --revset, --files, or --check-canary-results")

    result = classify_changed_files(files)
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
