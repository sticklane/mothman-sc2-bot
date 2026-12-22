#lang racket/base
(require racket/cmdline racket/port racket/runtime-path racket/system
         "../../lib/perception/frame-perception.rkt"
         "../../lib/tactics/worker-intercept.rkt")

(define-runtime-path here ".")
(define strict? #f)
(command-line #:once-each [("--strict") "Require the proposed withdrawal policy" (set! strict? #t)])
;; Reuse the same fixture with both the existing planner and the trial
;; controller that can remember the withdrawing group across observations.
(define-values (_required allowed) (procedure-keywords worker-defense-plan))
(define stateful? (and (memq '#:recall allowed) (memq '#:defenders allowed)))
(define (at id type x)
  (hash 'id id 'type type 'x x 'y 40.0 'hp 45 'build-progress 1.0))
(define hall (list (at 1 'command-center 40.0)))
(define (pack id x) (list (at id 'adept x) (at (+ id 1) 'adept (+ x 0.5))))
(define (trial n)
  (define (bit? i) (bitwise-bit-set? n i))
  (define memory (box #f))
  (define frame 128)
  (define (step id x departing? breach? patch? miner? gathering?)
    (set! frame (+ frame 8))
    (define wave (pack id x))
    (define units
      (list* (at 3 'marine 46.0)
             (hash-set (at 4 'scv 46.0) 'order-ability-id (if gathering? 3666 23))
             (if miner? (list (at 6 'scv 46.5)) '())))
    (define prior
      (build-frame-perception (- frame 4) units hall (pack id (if departing? (- x 0.5) x)) '()
                              #:race 'Terran))
    (define fp
      (build-frame-perception frame units (if breach? (cons (at 7 'supply-depot 46.0) hall) hall)
                              wave '() #:race 'Terran #:previous prior))
    (define patches (list (at 5 'mineral-field (if patch? 46.0 34.0))))
    (define (hostile? _) #t)
    (define (blocked? _x _y) #f)
    (define-values (targets _)
      (if stateful?
          (worker-defense-plan fp wave '() hostile? blocked? #:patches patches
                               #:engaged? #t #:recall memory #:defenders '(4))
          (worker-defense-plan fp wave '() hostile? blocked? #:patches patches #:engaged? #t)))
    (if (null? targets) 1 0))
  (when (bit? 0) (step 10 49.5 #t #f #f #f #f))
  (define id (if (bit? 1) 20 10))
  (list n (step id (if (bit? 7) 48.0 49.5) (bit? 2) (bit? 3) (bit? 4) (bit? 5) (bit? 6))
        (step id 49.5 #f #f #f #f #f)))

(define out (open-output-string))
(parameterize ([current-directory here] [current-output-port out])
  (unless (system* (find-executable-path "lean") "-DwarningAsError=true" "--run" "Withdrawal.lean")
    (error 'withdrawal "~a" (get-output-string out))))
(define expected (port->list read (open-input-string (get-output-string out))))
(unless (= 256 (length expected)) (error 'withdrawal "incomplete case matrix"))
(define failures
  (for/sum ([row expected] [n (in-naturals)])
    (unless (= (car row) n) (error 'withdrawal "missing inputs ~a" n))
    (define actual (trial n))
    ;; Always fail if the bot releases miners despite a direct threat.
    ;; Only the decision to stop supporting a guard outside is experimental.
    (when (and (= 0 (cadr row)) (= 1 (cadr actual)))
      (error 'withdrawal "premature release at inputs ~a" n))
    (cond
      [(equal? row actual) 0]
      [else
       (printf "Withdrawal (inputs release pause) expected ~s, got ~s\n" row actual)
       1])))
(printf "Withdrawal proved. Planner differed on ~a of 256 traces.\n" failures)
(when (and strict? (positive? failures)) (exit 1))
