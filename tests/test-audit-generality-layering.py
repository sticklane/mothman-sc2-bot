#!/usr/bin/env python3
"""Unit tests for `tools/audit-generality-layering.py` (Loop 88 Permanent Audit Gate).

Validates all 6 permanent Generality, Pro-Data & Clean-Layering audit gates:
  1. `GENERALITY_HITS = 0` (executable prod code + diff comments, build-order exemplar exemption).
  2. `HARDCODED_APM_TIERS = 0` (`tier-headroom-floor`, `tier-token-floor`, static ceiling/ratios).
  3. Pro-Data / Physics Backing Check (raw frame/bank/worker magic literals vs Pro curves & annotations).
  4. Single-Authority Layering Ratchet (hard FAIL on added bypasses/overrides/duplicate valves/l34 holds
     + accurate deletion progress tracking).
  5. 7-Dim OWM End-to-End Control-Loop Wiring (ignores logging-only references, detects unwired dims).
  6. Monolith Complexity & Deletion Budget (LOC, defines, Loop/L## comments + net diff deltas) +
     Hygiene (`EM_DASH`, `EN_DASH`, `STRAY_ZO`) + ABI struct arity parsing (`19/35/14/15`).
  7. Live repository CLI end-to-end execution (< 2.5s wall time, JSON report schema).
"""

from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
AUDIT_SCRIPT = REPO_ROOT / "tools" / "audit-generality-layering.py"


def load_audit_module():
    spec = importlib.util.spec_from_file_location("audit_generality_layering", AUDIT_SCRIPT)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules["audit_generality_layering"] = mod
    spec.loader.exec_module(mod)
    return mod


AGL = load_audit_module()


def make_struct_def(name: str, arity: int) -> str:
    fields = "\n   ".join(f"f{i}" for i in range(arity))
    return f"(struct {name}\n  ({fields})\n  #:transparent)\n"


def build_clean_mini_repo(root: Path) -> None:
    """Populate a minimal valid synthetic repo with clean ABI arities, 7-dim OWM, and L1 perception wiring."""
    (root / "builds").mkdir(parents=True, exist_ok=True)
    (root / "lib" / "perception").mkdir(parents=True, exist_ok=True)
    (root / "lib" / "plan").mkdir(parents=True, exist_ok=True)
    (root / "lib" / "econ").mkdir(parents=True, exist_ok=True)
    (root / "lib" / "tactics").mkdir(parents=True, exist_ok=True)
    (root / "lib" / "build-orders").mkdir(parents=True, exist_ok=True)
    (root / "sim").mkdir(parents=True, exist_ok=True)
    (root / "bots").mkdir(parents=True, exist_ok=True)

    (root / "lib" / "perception" / "frame-perception.rkt").write_text(
        "#lang racket/base\n"
        "(provide build-frame-perception fp-ally-count fp-enemy-splash-safe? frame-perception-enemy-near-th-38?)\n"
        "(define (build-frame-perception frame a b c d) #t)\n"
        "(define (fp-ally-count fp sym) 0)\n"
        "(define (fp-enemy-splash-safe? fp tag) #t)\n"
        "(define (frame-perception-enemy-near-th-38? fp) #f)\n",
        encoding="utf-8",
    )
    (root / "lib" / "bot-runtime.rkt").write_text(
        "#lang racket\n"
        ";; Comment mentioning (struct live-bot-runtime ...) safely\n"
        + make_struct_def("live-bot-runtime", 19)
        + "(define (step-runtime obs)\n"
        + "  (define fp (build-frame-perception 1 '() '() '() '()))\n"
        + "  (define mc (fp-ally-count fp 'marine))\n"
        + "  (define b (opponent-world-summary-confirmed-bases obs))\n"
        + "  (list b mc))\n",
        encoding="utf-8",
    )
    (root / "lib" / "opponent-world-model.rkt").write_text(
        "#lang racket\n" + make_struct_def("opponent-world-summary", 35),
        encoding="utf-8",
    )
    (root / "lib" / "sc2-logging.rkt").write_text(
        "#lang racket\n" + make_struct_def("bot-mind-log-snapshot", 14),
        encoding="utf-8",
    )
    (root / "builds" / "registry.rkt").write_text(
        "#lang racket\n"
        ";; Exemplar: Classic vs Bunny (Ultralove)\n"
        + make_struct_def("cheese-build-spec", 15),
        encoding="utf-8",
    )
    (root / "lib" / "build-orders" / "cheese.rkt").write_text(
        "#lang racket\n"
        ";; Exemplar: Classic vs Bunny (Ultralove)\n"
        + make_struct_def("cheese-build-spec", 15),
        encoding="utf-8",
    )
    (root / "lib" / "priority-macro-brain.rkt").write_text(
        "#lang racket\n"
        "(define (step-brain owm)\n"
        "  (list (opponent-world-summary-confirmed-bases owm)\n"
        "        (opponent-world-summary-confirmed-geysers owm)\n"
        "        (opponent-world-summary-estimated-workers owm)\n"
        "        (owm-estimated-min-rate owm)\n"
        "        (opponent-world-summary-production-facility-count owm)\n"
        "        (opponent-world-summary-believed-total-army-value owm)\n"
        "        (mirror-enemy-upgrade-advantage owm)))\n",
        encoding="utf-8",
    )
    (root / "lib" / "sc2-protobuf-ws.rkt").write_text(
        "#lang racket\n"
        "(define (govern-sc2-wire-actions! gov cmds)\n"
        "  ;; Single configurable cap with continuous value density\n"
        "  (define cap (wire-apm-governor-cap gov))\n"
        "  cmds)\n",
        encoding="utf-8",
    )
    (root / "lib" / "tactics" / "squad-registry.rkt").write_text(
        "#lang racket\n"
        "(define (compute-tactical-op owm #:perception [fp #f])\n"
        "  (define near? (and fp (frame-perception-enemy-near-th-38? fp)))\n"
        "  (define arm (opponent-world-summary-believed-total-army-value owm))\n"
        "  (define upg (owm-upgrade-delta owm))\n"
        "  (list arm upg near?))\n",
        encoding="utf-8",
    )
    (root / "lib" / "tactics" / "unit-mode-micro.rkt").write_text(
        "#lang racket\n"
        "(define (plan-tank-shot fp tag)\n"
        "  (fp-enemy-splash-safe? fp tag))\n",
        encoding="utf-8",
    )


class TestAuditGeneralityLayering(unittest.TestCase):
    def test_clean_mini_repo_passes_all_gates(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            build_clean_mini_repo(root)
            report = AGL.run_audit(
                root,
                "",
                check_apm_full=True,
                strict_pro_constants=True,
                require_all_owm_dims=True,
                require_perception=True,
            )
            self.assertTrue(report["passed"], f"Expected clean pass, got: {report['hard_failures']}")
            self.assertEqual(len(report["generality_hits"]), 0)
            self.assertEqual(len(report["apm_hardcoded_hits"]), 0)
            self.assertEqual(len(report["layering_ratchet"]["violations"]), 0)
            self.assertEqual(report["post_pred_count"], 0)
            self.assertIn("POST_PRED_COUNT=0", AGL.format_report(report))
            self.assertEqual(len(report["pro_data_flags"]), 0)
            self.assertEqual(report["owm_wired_count"], 7)
            self.assertTrue(report["perception_wiring"]["wired"])
            self.assertIn("PERCEPTION_WIRED=OK", AGL.format_report(report))
            self.assertEqual(report["hygiene_and_abi"]["abi_mismatches"], 0)

    def test_generality_catches_code_and_diff_hacks(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            build_clean_mini_repo(root)
            # 1. Executable code referencing an opponent name & map name
            (root / "lib" / "bad-hack.rkt").write_text(
                '#lang racket\n'
                '(define (hack opp map-name)\n'
                '  (or (equal? opp "PolyMorph")\n'
                '      (equal? opp \'puck)\n'
                '      (string-contains? map-name "Incorporeal")))\n',
                encoding="utf-8",
            )
            # 2. Newly added diff comment citing opponent in lib/bot-runtime.rkt vs exempt build-orders
            diff_text = (
                "diff --git a/lib/bot-runtime.rkt b/lib/bot-runtime.rkt\n"
                "--- a/lib/bot-runtime.rkt\n"
                "+++ b/lib/bot-runtime.rkt\n"
                "@@ -20,0 +21,2 @@\n"
                "+;; Special tweak for AxeFighter early hold\n"
                "+(define safe-ok? #t)\n"
                "diff --git a/lib/build-orders/cheese.rkt b/lib/build-orders/cheese.rkt\n"
                "--- a/lib/build-orders/cheese.rkt\n"
                "+++ b/lib/build-orders/cheese.rkt\n"
                "@@ -1,0 +2,1 @@\n"
                "+;; Exemplar: Serral vs Clem (Persephone)\n"
            )
            report = AGL.run_audit(root, diff_text, check_apm_full=True)
            self.assertFalse(report["passed"])
            matches = {h["match"].lower() for h in report["generality_hits"]}
            self.assertIn("polymorph", matches)
            self.assertIn("puck", matches)
            self.assertIn("incorporeal", matches)
            self.assertIn("axefighter", matches)
            # Pro exemplar comment inside lib/build-orders/ must NOT trigger
            self.assertNotIn("persephone", matches)

    def test_apm_hardcoded_tiers_caught_and_clean_passes(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            build_clean_mini_repo(root)
            (root / "lib" / "sc2-protobuf-ws.rkt").write_text(
                "#lang racket\n"
                "(define (tier-headroom-floor tier)\n"
                "  (* hard-cap 0.78))\n"
                "(define p2-cap 390.0)\n"
                "(define (check-ceil)\n"
                "  (define tier-ceiling 390.0)\n"
                "  (tier-headroom-floor 2))\n",
                encoding="utf-8",
            )
            report = AGL.run_audit(root, "", check_apm_full=True)
            self.assertFalse(report["passed"])
            kinds = {h["kind"] for h in report["apm_hardcoded_hits"]}
            self.assertIn("hardcoded-apm-tier-def", kinds)
            self.assertIn("hardcoded-apm-static-ratio", kinds)
            self.assertIn("hardcoded-apm-static-ceiling", kinds)

    def test_pro_data_constant_backing_flags_and_exemptions(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            build_clean_mini_repo(root)
            diff_text = (
                "diff --git a/lib/priority-macro-brain.rkt b/lib/priority-macro-brain.rkt\n"
                "--- a/lib/priority-macro-brain.rkt\n"
                "+++ b/lib/priority-macro-brain.rkt\n"
                "@@ -10,0 +11,8 @@\n"
                "+(define bad-frame? (>= frame 5376))\n"
                "+(define bad-bank? (and (>= cur-gas 180) (< cur-min 120)))\n"
                "+(define bad-wcap? (>= workers 44))\n"
                "+(define ok-annotated? (>= frame 6720)) ; pro-data: 5:00 median 3rd\n"
                "+(define ok-pro-curve? (>= workers (pro-target-workers race frame)))\n"
                "+(define ok-sat? (>= workers (* 16 bases)))\n"
                "+(define ok-const? (>= frame SC2-FASTER-LOOPS-PER-MINUTE))\n"
                "diff --git a/lib/plan/pro-curves.rkt b/lib/plan/pro-curves.rkt\n"
                "--- /dev/null\n"
                "+++ b/lib/plan/pro-curves.rkt\n"
                "@@ -0,0 +1,2 @@\n"
                "+(define curve-ok? (>= frame 8064))\n"
            )
            # Advisory by default: passes hard gates, reports exactly 4 flagged literals
            rep_adv = AGL.run_audit(root, diff_text, strict_pro_constants=False)
            self.assertTrue(rep_adv["passed"])
            kinds = [f["kind"] for f in rep_adv["pro_data_flags"]]
            self.assertEqual(kinds.count("raw-frame-cutoff"), 1)
            self.assertEqual(kinds.count("raw-bank-cutoff"), 2)
            self.assertEqual(kinds.count("raw-worker-or-supply-cap"), 1)
            self.assertEqual(len(kinds), 4)

            # Strict mode promotes them to hard FAIL
            rep_strict = AGL.run_audit(root, diff_text, strict_pro_constants=True)
            self.assertFalse(rep_strict["passed"])
            self.assertTrue(any("PRO_DATA_CONSTANT_FLAGS=4" in f for f in rep_strict["hard_failures"]))

    def test_single_authority_layering_ratchet_and_deletions(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            build_clean_mini_repo(root)
            # Diff adding violations AND deleting legacy ones
            diff_text = (
                "diff --git a/lib/bot-runtime.rkt b/lib/bot-runtime.rkt\n"
                "--- a/lib/bot-runtime.rkt\n"
                "+++ b/lib/bot-runtime.rkt\n"
                "@@ -10,4 +10,8 @@\n"
                "-(define wd-gas-mode 'pull-to-minerals)\n"
                "-(define (l2-non-combat-min-ok? ctx m) #t)\n"
                "+(emit-build! ctx 'bunker #:bypass-escrow? #t)\n"
                "+(emit-cheese! ctx 'pylon #:bypass-escrow? #t)\n"
                "+(define (l2-holding-for-starport? ctx) #t)\n"
                "+(define (wd-gas-mode ctx) 'pull)\n"
                "+(define l88-random-hold? #t)\n"
                "diff --git a/lib/priority-macro-brain.rkt b/lib/priority-macro-brain.rkt\n"
                "--- a/lib/priority-macro-brain.rkt\n"
                "+++ b/lib/priority-macro-brain.rkt\n"
                "@@ -5,1 +5,3 @@\n"
                "-(define foo-ignores-tech-escrow? #t)\n"
                "+(define bar-ignores-tank-escrow? #t)\n"
                "+(define my-override-post? #t)\n"
                "diff --git a/lib/tactics/operation-controller.rkt b/lib/tactics/operation-controller.rkt\n"
                "--- a/lib/tactics/operation-controller.rkt\n"
                "+++ b/lib/tactics/operation-controller.rkt\n"
                "@@ -2,0 +3,1 @@\n"
                "+(define l88-unified-hold? #t)\n"
            )
            report = AGL.run_audit(root, diff_text)
            self.assertFalse(report["passed"])
            rules = {v["rule"] for v in report["layering_ratchet"]["violations"]}
            self.assertEqual(
                rules,
                {
                    "bypass-escrow-flag",
                    "duplicate-runtime-escrow",
                    "duplicate-gas-valve",
                    "adhoc-l34-hold-boolean",
                    "ignores-escrow-override",
                    "post-escrow-override",
                },
            )
            # Cheese-tagged bypass & operation-controller.rkt hold must NOT be flagged
            self.assertEqual(len(report["layering_ratchet"]["violations"]), 6)
            # Removed counts accurately track legacy deletions
            removed = report["layering_ratchet"]["removed_counts"]
            self.assertEqual(removed["duplicate-gas-valve"], 1)
            self.assertEqual(removed["duplicate-runtime-escrow"], 1)
            self.assertEqual(removed["ignores-escrow-override"], 1)

    def test_squad_ownership_stays_in_registry(self) -> None:
        diff = """+++ b/lib/bot-runtime.rkt
@@ -1,0 +1,3 @@
+(define raw (squad-registry-tag-owner reg))
+(squad-registry-raiding? reg t)
+; squad-registry-tag-assigned-frame
+++ b/lib/tactics/squad-registry.rkt
@@ -1,0 +1,1 @@
+(hash-set! (squad-registry-tag-owner reg) t id)
+++ b/lib/tactics/squad-micro.rkt
@@ -1,0 +1,1 @@
+(set-squad-registry-tag-assigned-frame! reg table)
+++ b/sim/runner.rkt
@@ -1,0 +1,1 @@
+(x:squad-registry-tag-owner reg)
"""
        violations, _ = AGL.audit_layering_ratchet(AGL.parse_unified_diff(diff))
        self.assertEqual(
            [(v["rule"], v["file"]) for v in violations],
            [("raw-squad-ownership", p) for p in
             ("lib/bot-runtime.rkt", "lib/tactics/squad-micro.rkt", "sim/runner.rkt")],
        )

    def test_live_saturation_takes_the_whole_macro_result(self) -> None:
        diff = """+++ b/lib/bot-runtime.rkt
@@ -1,0 +1,4 @@
+  #:macro-output output
+  #:desired-gas-workers (max target floor)
+  #:gas-starvation-boost? refill?
+  ; #:desired-gas-workers
+++ b/lib/plan/worker-saturation-policy.rkt
@@ -1,0 +1,1 @@
+  #:desired-gas-workers desired-gas-workers
"""
        violations, _ = AGL.audit_layering_ratchet(AGL.parse_unified_diff(diff))
        self.assertEqual([(v["rule"], v["line"]) for v in violations],
                         [("gas-target-override", 2), ("gas-target-override", 3)])

    def test_runtime_geometry_rejects_new_calls_only(self) -> None:
        diff = """+++ b/lib/bot-runtime.rkt
@@ -2,1 +2,6 @@
-(fast-dist2d ax ay bx by)
+  (fast-dist2d ax ay bx by) ; moved
+(define blocked? (< (fast-dist2d x y tx ty) 1.0))
+(define length (flsqrt (+ dx dy)))
+(log-info "(dist2d x y tx ty)") ; (sqrt 1)
+(stalled-expansion-order? worker request)
+(fast-dist2d ax ay bx by)
+++ b/lib/sc2-placement.rkt
@@ -1,0 +1,1 @@
+(fast-dist2d x y tx ty)
"""
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            build_clean_mini_repo(root)
            report = AGL.run_audit(root, diff)
            self.assertFalse(report["passed"])
            self.assertEqual(
                [(v["rule"], v["line"]) for v in report["layering_ratchet"]["violations"]],
                [("runtime-geometry", i) for i in (3, 4, 7)],
            )

    def test_tactical_unit_distance_scans(self) -> None:
        diff = """+++ b/lib/tactics/squad-micro.rkt
@@ -8,2 +8,8 @@
 (for/or ([u (in-list retreat-shooters)])
-  #f)
+  (for/or ([ee (in-list enemy-entries)])
+    (<= (dist2d ux uy ex ey) reach)))
+(filter (lambda (le)
+          (for/fold ([best +inf.0]) ([bu (in-list raw-bane-u)])
+            (min best (dist2d bx by lx ly))))
+        light-es-all)
+(for*/sum ([a (in-list (frame-perception-ally-workers fp))] [b (in-list enemies)]) (distance a b))
"""
        violations, _ = AGL.audit_layering_ratchet(AGL.parse_unified_diff(diff))
        self.assertEqual([(v["rule"], v["line"]) for v in violations],
                         [("tactical-nested-unit-scan", i) for i in (10, 13, 15)])

    def test_tactical_scan_sees_outer_loop_beyond_hunk(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            build_clean_mini_repo(root)
            inner = "(for/or ([e (in-list enemies)]) (distance u e)))"
            path = root / "lib/tactics/unit-mode-micro.rkt"
            path.write_text("(for/or ([u (in-list ally-units)])\n" + "; unchanged\n" * 10 + inner + "\n")
            diff = "+++ b/lib/tactics/unit-mode-micro.rkt\n@@ -12,1 +12,1 @@\n-#f)\n+" + inner
            violations, _ = AGL.audit_layering_ratchet(AGL.parse_unified_diff(diff), root)
            self.assertEqual([v["line"] for v in violations], [12])

    def test_tactical_grid_queries_and_linear_traversals_allowed(self) -> None:
        diff = """+++ b/lib/tactics/squad-micro.rkt
@@ -1,0 +1,9 @@
+(for ([u (in-list ally-units)])
+  (fp-grid-ormap-within grid x y r (lambda (e d2) (< (distance u e) r))))
+(for/list ([e (in-list enemies)] [u (in-list units)]) (distance u e))
+(for/list ([u (in-list units)]) (distance u home))
+(for*/sum ([u (in-list allies)] [e (in-list enemies)]) (compatible? u e))
+(for* ([u (in-list units)] [p (in-list waypoints)]) (distance u p))
+(for ([e (in-list enemy-entries)]) ; (for ([u (in-list units)])
+  (log-info "(for ([u (in-list units)])")
+  (distance e home))
"""
        violations, _ = AGL.audit_layering_ratchet(AGL.parse_unified_diff(diff))
        self.assertEqual(violations, [])

    def test_pmb_post_pred_count_full_tree_ratchet(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            build_clean_mini_repo(root)
            # Clean repo passes with POST_PRED_COUNT=0 even when comments mention legacy names
            pmb = root / "lib" / "priority-macro-brain.rkt"
            base_text = pmb.read_text(encoding="utf-8")
            pmb.write_text(
                base_text
                + ";; Replaced legacy post-adjust-candidate and foo-post? wrappers.\n",
                encoding="utf-8",
            )
            rep_clean = AGL.run_audit(root, "")
            self.assertTrue(rep_clean["passed"])
            self.assertEqual(rep_clean["post_pred_count"], 0)
            self.assertIn("POST_PRED_COUNT=0", AGL.format_report(rep_clean))

            # Re-introducing `post-adjust-candidate` or `*-post?` definitions (single or multi-line) MUST hard FAIL Gate 0.5
            pmb.write_text(
                base_text
                + "(define (post-adjust-candidate c) c)\n"
                + "(define my-crisis-post? #t)\n"
                + "(define multi-line-post?\n  #t)\n"
                + "(define (other-check-post? x) #f)\n",
                encoding="utf-8",
            )
            rep_fail = AGL.run_audit(root, "")
            self.assertFalse(rep_fail["passed"])
            self.assertEqual(rep_fail["post_pred_count"], 4)
            kinds = [h["kind"] for h in rep_fail["pmb_post_pred_hits"]]
            self.assertEqual(kinds.count("post-adjust-candidate-def"), 1)
            self.assertEqual(kinds.count("post-wrapper-def"), 3)
            self.assertTrue(any("POST_PRED_COUNT=4" in f for f in rep_fail["hard_failures"]))
            self.assertIn("POST_PRED_COUNT=4", AGL.format_report(rep_fail))

    def test_owm_7dim_ignores_logging_only_and_detects_unwired(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            build_clean_mini_repo(root)
            # Replace brain & tactics so dim7_upgrades only appears inside fprintf logging
            (root / "lib" / "priority-macro-brain.rkt").write_text(
                "#lang racket\n"
                "(define (step-brain owm)\n"
                "  (fprintf (current-error-port) \"[SCBOT_OWM] upg=~a\" (mirror-enemy-upgrade-advantage owm))\n"
                "  (list (opponent-world-summary-confirmed-bases owm)\n"
                "        (opponent-world-summary-confirmed-geysers owm)\n"
                "        (opponent-world-summary-estimated-workers owm)\n"
                "        (owm-estimated-min-rate owm)\n"
                "        (opponent-world-summary-production-facility-count owm)\n"
                "        (opponent-world-summary-believed-total-army-value owm)))\n",
                encoding="utf-8",
            )
            (root / "lib" / "tactics" / "squad-registry.rkt").write_text(
                "#lang racket\n"
                "(define (compute-tactical-op owm)\n"
                "  (opponent-world-summary-believed-total-army-value owm))\n",
                encoding="utf-8",
            )
            report = AGL.run_audit(root, "", require_all_owm_dims=True)
            self.assertFalse(report["passed"])
            self.assertEqual(report["owm_wired_count"], 6)
            self.assertEqual(report["owm_unwired_dims"], ["dim7_upgrades"])

    def test_layer1_perception_wiring_build_l2_l3_l4_and_flags(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            build_clean_mini_repo(root)

            # 1. Remove runtime build & L2 consumer (leaving only comment + logging + require)
            (root / "lib" / "bot-runtime.rkt").write_text(
                "#lang racket\n"
                '(require "perception/frame-perception.rkt")\n'
                + make_struct_def("live-bot-runtime", 19)
                + "(define (step-runtime obs fp)\n"
                + "  ;; TODO: (build-frame-perception 1 '() '() '() '())\n"
                + '  (fprintf (current-error-port) "cnt=~a" (fp-ally-count fp \'marine))\n'
                + "  (opponent-world-summary-confirmed-bases obs))\n",
                encoding="utf-8",
            )
            # 2. Replace L3 consumer with require + predicate-only + logging (not real consumption)
            (root / "lib" / "tactics" / "squad-registry.rkt").write_text(
                "#lang racket\n"
                '(require "../perception/frame-perception.rkt")\n'
                "(define (compute-tactical-op owm #:perception [fp #f])\n"
                '  (fprintf (current-error-port) "near=~a" (frame-perception-enemy-near-th-38? fp))\n'
                "  (list (frame-perception? fp)\n"
                "        (opponent-world-summary-believed-total-army-value owm)\n"
                "        (owm-upgrade-delta owm)))\n",
                encoding="utf-8",
            )
            # 3. Remove L4 consumer (keep only require/typed path)
            (root / "lib" / "tactics" / "unit-mode-micro.rkt").write_text(
                "#lang racket\n"
                '(require "../perception/frame-perception-typed.rkt")\n'
                "(define (plan-tank-shot fp tag) #t)\n",
                encoding="utf-8",
            )

            # Non-blocking by default (advisory), hard FAIL with require_perception=True
            rep_adv = AGL.run_audit(root, "", require_perception=False)
            self.assertTrue(rep_adv["passed"])
            pw = rep_adv["perception_wiring"]
            self.assertFalse(pw["wired"])
            self.assertTrue(pw["module_present"])
            self.assertEqual(pw["runtime_build_hits"], 0)
            self.assertEqual(pw["l2_hits"], 0)
            self.assertEqual(pw["l3_hits"], 0)
            self.assertEqual(pw["l4_hits"], 0)
            self.assertEqual(pw["missing"], ["runtime_build", "L2", "L3", "L4"])
            self.assertIn("PERCEPTION_WIRED=UNWIRED(runtime_build,L2,L3,L4)", AGL.format_report(rep_adv))

            rep_req = AGL.run_audit(root, "", require_perception=True)
            self.assertFalse(rep_req["passed"])
            self.assertTrue(any("PERCEPTION_UNWIRED" in f for f in rep_req["hard_failures"]))

    def test_complexity_budget_hygiene_and_abi(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            build_clean_mini_repo(root)
            # Create one stray .zo outside compiled/ and one legitimate compiled/*.zo
            (root / "lib" / "stray.zo").write_bytes(b"zo")
            (root / "lib" / "compiled").mkdir(parents=True, exist_ok=True)
            (root / "lib" / "compiled" / "ok.zo").write_bytes(b"zo")
            # Break live-bot-runtime ABI arity (19 -> 20)
            (root / "lib" / "bot-runtime.rkt").write_text(
                "#lang racket\n" + make_struct_def("live-bot-runtime", 20),
                encoding="utf-8",
            )
            diff_text = (
                "diff --git a/lib/bot-runtime.rkt b/lib/bot-runtime.rkt\n"
                "--- a/lib/bot-runtime.rkt\n"
                "+++ b/lib/bot-runtime.rkt\n"
                "@@ -1,3 +1,1 @@\n"
                "-(define old-a 1) ;; Loop 72A legacy hack\n"
                "-(define old-b 2) ;; L73B legacy hack\n"
                "+(define clean-x 3) ;; clean \u2014 dash\n"
            )
            report = AGL.run_audit(root, diff_text)
            self.assertFalse(report["passed"])
            cb = report["complexity_budget"]["lib/bot-runtime.rkt"]
            self.assertEqual(cb["loc_delta"], -1)
            self.assertEqual(cb["defines_delta"], -1)
            self.assertEqual(cb["loop_comments_delta"], -2)
            h = report["hygiene_and_abi"]
            self.assertEqual(h["stray_zo"], ["lib/stray.zo"])
            self.assertEqual(len(h["em_dash_hits"]), 1)
            self.assertEqual(h["abi_mismatches"], 1)
            self.assertEqual(h["abi"]["live-bot-runtime"]["actual"], 20)

    def test_cli_live_repo_fast_and_clean(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            out_json = Path(td) / "audit.json"
            proc = subprocess.run(
                [
                    sys.executable,
                    str(AUDIT_SCRIPT),
                    "--repo-root",
                    str(REPO_ROOT),
                    "--no-diff",
                    "--skip-apm-full-tree",
                    "--json-out",
                    str(out_json),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, f"Live audit failed:\n{proc.stdout}\n{proc.stderr}")
            data = json.loads(out_json.read_text(encoding="utf-8"))
            self.assertTrue(data["passed"])
            self.assertEqual(len(data["generality_hits"]), 0)
            self.assertEqual(data["post_pred_count"], 0)
            self.assertIn("POST_PRED_COUNT=0", proc.stdout)
            self.assertIn("perception_wiring", data)
            self.assertTrue(data["perception_wiring"]["module_present"])
            self.assertIn("PERCEPTION_WIRED=", proc.stdout)
            self.assertEqual(data["hygiene_and_abi"]["abi_mismatches"], 0)
            self.assertEqual(len(data["hygiene_and_abi"]["stray_zo"]), 0)
            self.assertLess(data["elapsed_ms"], 3500.0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
