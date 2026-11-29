#lang racket/base

;; =============================================================================
;; `tools/closed-loop-stability-audit.rkt`
;; CLI Entrypoint for Gate 1.5 Multi-Tick Closed-Loop Dynamical Stability Audit.
;;
;; Usage:
;;   racket tools/closed-loop-stability-audit.rkt [--fixtures-dir <dir>] [--json <out.json>]
;; =============================================================================

(require json
         racket/cmdline
         racket/file
         racket/list
         racket/path
         racket/string
         "../lib/closed-loop-stability-audit.rkt")

(module+ main
  (define fixtures-dir #f)
  (define scenarios-arg #f)
  (define json-out-path #f)

  (command-line
   #:program "closed-loop-stability-audit"
   #:once-each
   [("--fixtures-dir") d "Optional directory of .sexp/.json incident fixtures"
                       (set! fixtures-dir d)]
   [("--scenarios") s "Optional comma-separated canonical scenario names"
                    (set! scenarios-arg s)]
   [("--json") p "Write JSON report to path"
               (set! json-out-path p)])

  (define scen-list
    (if scenarios-arg
        (for/list ([tok (in-list (string-split scenarios-arg #rx"[, ]+"))]
                   #:when (not (string=? (string-trim tok) "")))
          (string->symbol (string-trim tok)))
        CANONICAL-STABILITY-SCENARIOS))

  (define rep
    (run-closed-loop-stability-audit
     #:scenarios scen-list
     #:fixtures-dir fixtures-dir))

  (display (format-clsa-suite-report rep))
  (flush-output)

  (when json-out-path
    (define out-p (string->path json-out-path))
    (define parent-d (path-only out-p))
    (when parent-d
      (make-directory* parent-d))
    (call-with-output-file out-p
      (lambda (out)
        (write-json (clsa-suite-report->jsexpr rep) out)
        (newline out))
      #:exists 'replace))

  (unless (= (clsa-suite-report-scenarios-failed rep) 0)
    (for ([d (in-list (clsa-suite-report-failure-diagnostics rep))])
      (eprintf "  FAIL: ~a\n" d))
    (exit 1)))
