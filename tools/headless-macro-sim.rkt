#lang racket/base

;; =============================================================================
;; `tools/headless-macro-sim.rkt`
;; CLI Entrypoint for Gate 1.5 Headless Closed-Loop Macro & Escrow Simulator.
;;
;; Usage:
;;   racket tools/headless-macro-sim.rkt [--races P,T,Z] [--json <out.json>]
;; =============================================================================

(require json
         racket/cmdline
         racket/file
         racket/list
         racket/path
         racket/string
         "../lib/headless-macro-sim.rkt")

(module+ main
  (define races-arg #f)
  (define scripts-arg #f)
  (define json-out-path #f)

  (command-line
   #:program "headless-macro-sim"
   #:once-each
   [("--races") r "Comma-separated races (e.g. P,T,Z or Protoss,Terran,Zerg)"
                (set! races-arg r)]
   [("--scripts") s "Optional comma-separated script names"
                  (set! scripts-arg s)]
   [("--json") p "Write JSON report to path"
               (set! json-out-path p)])

  (define scripts-list
    (if scripts-arg
        (for/list ([tok (in-list (string-split scripts-arg #rx"[, ]+"))]
                   #:when (not (string=? (string-trim tok) "")))
          (string->symbol (string-trim tok)))
        CANONICAL-MACRO-SIM-SCRIPTS))

  (define rep
    (run-headless-macro-sim
     #:races (parse-hms-races races-arg)
     #:scripts scripts-list))

  (display (format-hms-suite-report rep))
  (flush-output)

  (when json-out-path
    (define out-p (string->path json-out-path))
    (define parent-d (path-only out-p))
    (when parent-d
      (make-directory* parent-d))
    (call-with-output-file out-p
      (lambda (out)
        (write-json (hms-suite-report->jsexpr rep) out)
        (newline out))
      #:exists 'replace))

  (define total-failures
    (+ (hms-suite-report-escrow-starvation-failures rep)
       (hms-suite-report-cloak-detection-failures rep)
       (hms-suite-report-peaceful-expansion-failures rep)
       (hms-suite-report-supply-deadlock-failures rep)))
  (unless (= total-failures 0)
    (for ([d (in-list (hms-suite-report-failure-diagnostics rep))])
      (eprintf "  FAIL: ~a\n" d))
    (exit 1)))
