#lang racket/base

(require racket/list racket/runtime-path racket/system
         "../../lib/tactics/tactics-types.rkt"
         (submod "../../tests/squad-micro-test.rkt" verification))

(define-runtime-path here ".")
(define out (open-output-string))
(parameterize ([current-directory here] [current-output-port out])
  (unless (system* (find-executable-path "lean") "-DwarningAsError=true" "--run" "Screen.lean")
    (error 'screen "~a" (get-output-string out))))
(define expected (open-input-string (get-output-string out)))

(for ([n (in-range 1458)])
  (define states
    (for/list ([i (in-range 6)])
      (list-ref '(idle reloading ready) (modulo (quotient n (expt 3 i)) 3))))
  (define batches
    (cover-batches (if (>= n 729) 5.0 7.5) 101.0 #:cd 12.0 #:states states))
  (define tags
    (append*
     (for/list ([b (in-list batches)])
       (unless (and (eq? (tactical-command-batch-kind b) 'batch-attack-unit)
                    (equal? (tactical-command-batch-target-tag b) 301))
         (error 'screen "unexpected command in case ~a ~a" n b))
       (tactical-command-batch-unit-tags b))))
  (define row (read expected))
  (unless (equal? row (cons n (sort tags <)))
    (error 'screen "expected (case tags ...) ~a, got case ~a with tags ~a" row n tags)))
(unless (eof-object? (read expected)) (error 'screen "extra model output"))
(displayln "Verified the target and selected tags in 1458 covering volleys.")
