#lang racket/base

;; Compare the proof model's observable predictions with a real planner
;; call. No SC2 client, bot runtime or synthetic action receipt is required.
(require racket/cmdline racket/list racket/match racket/port racket/runtime-path racket/system
         "../../lib/tactics/unit-mode-micro.rkt")
(define strict? #f)
(command-line #:once-each [("--strict") "Fail if the production tracker differs" (set! strict? #t)])
(define-runtime-path here ".")
(define-runtime-path micro "../../lib/tactics/unit-mode-micro.rkt")
;; The original planner has no separate callback for admission. It treats
;; every proposal as sent. A replacement can supply the real callback.
(define record-issued!
  (dynamic-require micro 'record-cyclone-lock-issued! (lambda () #f)))

(define (unit id type x)
  (hasheq 'id id 'tag id 'type type 'unit-type type 'x x 'y 100.0
          'hp 100.0 'health 100.0 'max-hp 100.0 'shield 0.0
          'flying? #f 'display-type 1 'build-progress 1.0))

(define (run-case row)
  (match-define (list age sent marked dead evidence active) row)
  (define tr (make-unit-mode-tracker))
  (define cy (unit 11 'cyclone 100.0))
  (define foe (unit 31 'stalker 105.0))
  (define plan (evaluate-cyclone-micro cy (list foe) (list cy) #:tracker tr #:current-frame 352))
  (unless (and plan (eqv? 2350 (unit-mode-directive-ability-id plan)))
    (error 'lock-on "fixture did not propose Lock On"))
  (when (and record-issued! (eq? sent 'true)) (record-issued! tr 11 31 352))
  (define actor
    (case evidence
      [(engaged) (hash-set cy 'engaged-target-tag 31)]
      [(attacking) (hash-set* cy 'order-ability-id 23 'order-target-id 31)]
      [(different) (hash-set* cy 'order-ability-id 23 'order-target-id 32 'engaged-target-tag 32)]
      [(moving) (hash-set* cy 'order-ability-id 16 'order-target-id 31)]))
  (define enemy (if (eq? marked 'true) (hash-set foe 'buffs '(116)) foe))
  (define t (+ 352 age))
  (sync-unit-mode-tracker! tr (list actor) (list enemy) t
                           #:dead-tags (if (eq? dead 'true) '(11) '()))
  (define-values (target elapsed cooldown) (unit-mode-tracker-cyclone-lock-state tr 11 t))
  (define agrees?
    (if (eq? active 'true)
        (and (= target 31) (= elapsed age) (positive? cooldown))
        (and (zero? target) (zero? elapsed) (zero? cooldown))))
  (and (not agrees?) (list row (list target elapsed cooldown))))

(define rows
  (parameterize ([current-directory here])
    (define lean (find-executable-path "lean"))
    (unless lean (error 'lock-on "Lean 4 is required, see README.md"))
    (define out (open-output-string))
    (unless (parameterize ([current-output-port out])
              (system* lean "-DwarningAsError=true" "--run" "LockOn.lean"))
      (eprintf "~a" (get-output-string out))
      (exit 1))
    (port->list read (open-input-string (get-output-string out)))))
(define inputs (for/list ([row (in-list rows)]) (drop-right row 1)))
(unless (and (= (length rows) 224)
             (= (length (remove-duplicates inputs)) 224)
             (= (count (lambda (row) (eq? (last row) 'true)) rows) 6))
  (error 'lock-on "incomplete Lean case matrix"))
(define failures (filter-map run-case rows))
(printf "Lean contracts passed. Racket disagreed on ~a of ~a cases.\n" (length failures) (length rows))
(for ([sent '(false true)])
  (define group (filter (lambda (x) (eq? (cadar x) sent)) failures))
  (when (pair? group)
    (printf "~a mismatches with emitted=~a. First (age emitted marked dead evidence expected-active) and actual (target age cooldown) are ~s\n"
            (length group) sent (car group))))
(when (and strict? (pair? failures))
  (exit 1))
