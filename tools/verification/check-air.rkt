#lang racket/base
;; Interpret only the Boolean connectors of the actual rotation branch.
;; Unknown forms stop the check. The concrete sensors are tested in Racket.
(require racket/list racket/match racket/runtime-path racket/string racket/system)

(define-runtime-path here ".")
(define-runtime-path defense "../../lib/tactics/mineral-line-defense.rkt")
(define (find-guards form)
  (match form
    [`((and ,_ ... (or ,air (can-rotate-past? . ,_) (covered-skirmisher? . ,_)))
       (when prev-st (release-raid-base-workers! tid)) (set-add! rotate-only tid))
     (list (cons 'release air))]
    [`(when ,gate (hash-set! split-evac tid lone-raider))
     (list (cons 'line gate))]
    [`(define (air-return-safe? e) ,_ ... (lambda (w) ,gate))
     (list (cons 'worker gate))]
    [(cons x xs) (append (find-guards x) (find-guards xs))]
    [_ '()]))

(define guards
  (call-with-input-file defense
    (lambda (in)
      (read-line in)
      (find-guards (for/list ([form (in-port read in)]) form)))))
(define (unique name)
  (match (filter (lambda (g) (eq? (car g) name)) guards)
    [(list (cons _ form)) form]
    [_ (error 'air "expected one ~a guard" name)]))

;; Give the two models separate sensor vocabularies. Any new
;; predicate needs an explicit mapping, even across the two branches.
(define (group-input form)
  (match form
    ['prev-st 0]
    ['(recently-hit? th) 1]
    ['local-worker-dmg-48f? 2]
    ['(let ([pending (pending-raiders)]) (and pending (= (set-count pending) 1))) 3]
    ['(can-wait-for-air-contact? (car hostile-raiders-16) local-ws) 4]
    [_ (error 'air "unmodeled group input ~s" form)]))

(define (worker-input form)
  (match form
    ['lone-raider 0]
    ['pending 1]
    ['(= 1 (set-count pending)) 2]
    ['(>= (- frame (vector-ref prev-st 0)) (SC2-SECONDS->FRAMES group-retry-sec)) 3]
    ['(null? active-nuke-pts) 4]
    ['(sc2-unit-is-flying-sym? (canon-unit-sym lone-raider)) 6]
    ['(long-range-air-raid-sym? (canon-unit-sym lone-raider)) 7]
    ['shots 8]
    ['(eqv? target (hash-ref w 'id)) 9]
    ['(< 0 (* shots (worker-volley-damage e sym w)) (rec-total-hp-sh w)) 10]
    [_ (error 'air "unmodeled worker input ~s" form)]))

(define (project form sensor)
  (define (walk x)
    (match x
      [`(,(and op (or 'and 'or)) ,xs ...) (cons op (map walk xs))]
      [`(not ,arg) (list 'not (walk arg))]
      ['(null? (safer-adj-ths-for tid thx thy)) '(not 5)]
      [_ (sensor x)]))
  (walk form))

(define release (project (unique 'release) group-input))
(define resume (project (list 'and (unique 'line) (unique 'worker)) worker-input))
(define (decision guard n)
  (define (run x)
    (match x
      [`(and ,xs ...) (andmap run xs)]
      [`(or ,xs ...) (ormap run xs)]
      [`(not ,arg) (not (run arg))]
      [(? exact-integer? i) (bitwise-bit-set? n i)]))
  (if (run guard) "1" "0"))

(parameterize ([current-directory here])
  (define lean (find-executable-path "lean"))
  (unless lean (error 'air "Lean 4 is required, see README.md"))
  (define out (open-output-string))
  (unless (parameterize ([current-output-port out])
            (system* lean "-DwarningAsError=true" "--run" "AirRelease.lean"))
    (error 'air "proof failed~n~a" (get-output-string out)))
  (define output (get-output-string out))
  (define rows (string-split output))
  (unless (= (+ 64 2048) (length rows)) (error 'air "unexpected output ~a" output))
  (define-values (whole individual) (split-at rows 64))
  (for ([samples (in-list (list whole individual))]
        [guard (in-list (list release resume))]
        [name '(release resume)])
    (for ([row samples] [n (in-naturals)])
      (unless (equal? row (decision guard n))
        (error 'air "~a guard mismatch for input ~a" name n))))
  (displayln "Air defense proofs and all 64 group and 2048 worker comparisons passed."))
