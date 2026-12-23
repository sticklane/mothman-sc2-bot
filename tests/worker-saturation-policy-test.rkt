#lang racket/base

;; =============================================================================
;; `tests/worker-saturation-policy-test.rkt`
;; Standalone Unit & Performance Test Suite for:
;;   1. `lib/plan/worker-saturation-policy.rkt` (Pure L2a, L0-only, zero SC2 wire)
;;   2. `lib/priority-macro-brain.rkt` Section 2.3 Arbiter Override Consumers
;;      (`#:arbiter-gas-override-count` & `#:arbiter-facility-override-count`)
;; =============================================================================

(require racket/list
         racket/math
         "../builds/schema.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/neural/goal-cortex.rkt"
         "../lib/plan/worker-saturation-policy.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/macro/resource-ledger.rkt"
         (only-in "../lib/macro/engine.rkt" make-macro-engine-state)
         "../lib/macro/worker-and-expand-governor.rkt")

(define passed 0)
(define failed 0)

(define (check! cond-val msg)
  (if cond-val
      (set! passed (add1 passed))
      (begin
        (set! failed (add1 failed))
        (eprintf "[FAIL] ~a\n" msg))))

(let ()
  (define st (make-worker-sat-state))
  (define deadlines (make-hasheqv))
  (define (step hall f #:raid? [raid? #f] #:cleared? [cleared? #f] #:mines? [mines? #f]
                #:nuke? [nuke? #f] #:damage? [damage? #f] #:outer [outer 0.0]
                #:inner [inner 0.0] #:workers [workers 0])
    (update-mineral-line-threat!
     st deadlines hall f #:x 68.0 #:y 40.0 #:home-x 40.0 #:home-y 40.0 #:pressure inner #:outer-pressure outer
     #:enemy-workers workers #:defense 100.0 #:damage? damage? #:evacuating? raid?
     #:cleared? cleared? #:mines? mines? #:nuke? nuke?))
  (for ([hall (in-range 1 8)])
    (check! (eq? (step hall 100 #:raid? #t) 'lethal) "Close all jobs during evacuation"))
  (check! (and (not (step 1 108 #:cleared? #t))
               (not (hash-has-key? deadlines 1))
               (step 2 108)
               (step 3 108 #:cleared? #t #:damage? #t)
               (step 4 108 #:cleared? #t #:outer 50.0)
               (step 5 108 #:cleared? #t #:inner 50.0)
               (step 6 108 #:cleared? #t #:workers 1)
               (eq? (step 7 108 #:cleared? #t #:raid? #t) 'lethal))
          "Only the cleared line without local pressure or damage reopens")
  (check! (and (eq? (step 8 120 #:outer 900.0) 'lethal)
               (eq? (step 9 120 #:mines? #t) 'lethal)
               (eq? (step 10 120 #:nuke? #t) 'lethal)
               (eq? (step 8 128 #:outer 650.0) 'lethal)
               (step 10 168 #:cleared? #t)
               (not (step 10 232)))
          "A raid release cannot clear siege, mines or a nuke warning")
  (for ([hall '(8 9)])
    (check! (and (eq? (step hall 260 #:raid? #t) 'lethal)
                 (step hall 308 #:cleared? #t)
                 (step hall 343)
                 (not (step hall 344)))
            "Overlapping ordinary holds preserve the exact siege or mine deadline")))

;; Helper constructors for clean readable fixtures
(define (mk-w tag x y
              #:type [ut 'probe]
              #:ab [ab 0]
              #:tgt [tgt 0]
              #:min? [min? #f]
              #:gas? [gas? #f]
              #:excl? [excl? #f]
              #:lease? [lease? #f])
  (sat-worker-info tag ut x y ab tgt min? gas? excl? lease?))

(define (mk-b tag x y
              #:type [ut 'nexus]
              #:ready? [ready? #t]
              #:flying? [flying? #f]
              #:asgn [asgn 12]
              #:ideal [ideal 16]
              #:threat [threat #f]
              #:patches [patches '()])
  (sat-base-info tag ut x y ready? flying? asgn ideal threat patches))

(define (mk-g tag x y
              #:type [ut 'assimilator]
              #:ready? [ready? #t]
              #:vesp [vesp 2000]
              #:asgn [asgn 0]
              #:ideal [ideal 3]
              #:base [nb #f]
              #:threat [threat #f])
  (sat-gas-info tag ut x y ready? vesp asgn ideal nb threat))

(define (mk-m tag x y
              #:mins [mins 1500]
              #:owner [owner #f]
              #:safe? [safe? #t])
  (sat-mineral-info tag x y mins owner safe?))

(define (rally-dirs ds) (filter (lambda (d) (eq? (sat-directive-kind d) 'rally-workers)) ds))
(define (gather-dirs ds) (filter (lambda (d) (eq? (sat-directive-kind d) 'harvest-gather)) ds))

;; =============================================================================
;; 1. State Isolation, Legacy Latch Box Alias & Frame-Rewind Full Reset
;; =============================================================================
(let ()
  (define st1 (make-worker-sat-state))
  (define st2 (make-worker-sat-state))
  (define b1 (mk-b 1 30.0 30.0 #:asgn 12 #:ideal 16 #:patches '(501 502)))
  (define m1 (mk-m 501 25.0 30.0 #:owner 1))
  (define m2 (mk-m 502 24.0 32.0 #:owner 1))
  (define g1 (mk-g 10 30.0 24.0 #:asgn 3 #:ideal 3 #:base 1))
  (define ws
    (append (for/list ([i (in-range 12)]) (mk-w (+ 100 i) 26.0 (+ 28.0 (* 0.3 i)) #:ab 298 #:tgt 501))
            (for/list ([i (in-range 3)]) (mk-w (+ 200 i) 30.0 25.0 #:ab 298 #:tgt 10))))

  ;; Trigger high-gas pull latch on st1 ONLY; st2's latch box MUST stay #f!
  (evaluate-worker-saturation-policy!
   st1 #:loop 2000 #:race 'Protoss #:minerals 100 #:gas 400
   #:workers ws #:bases (list b1) #:gas-buildings (list g1) #:minerals-fields (list m1 m2))
  (check! (and (unbox (worker-sat-gas-pull-latch-box st1))
               (not (unbox (worker-sat-gas-pull-latch-box st2))))
          "L66-WS(1): Two independent worker-sat-state instances isolate latch & trackers cleanly")

  ;; Frame rewind (`cur-loop < prev-loop`) resets latch, rally table, and cooldowns completely!
  (evaluate-worker-saturation-policy!
   st1 #:loop 100 #:race 'Protoss #:minerals 200 #:gas 50
   #:workers ws #:bases (list b1) #:gas-buildings (list g1) #:minerals-fields (list m1 m2))
  (check! (and (not (unbox (worker-sat-gas-pull-latch-box st1)))
               (= (unbox (worker-sat-state-last-loop st1)) 100)
               (= (hash-count (worker-sat-state-evac-last-loop st1)) 0))
          "L66-WS(2): Frame rewind auto-resets worker-sat-state cleanly"))

;; =============================================================================
;; 2. Sec 0: 3-Race RALLY_WORKERS (`'rally-workers`), Dedup, Mined-Out & CC Land
;; =============================================================================
(let ()
  (define st (make-worker-sat-state))
  (define m1 (mk-m 501 25.0 30.0 #:mins 1500 #:owner 1))
  (define m2 (mk-m 502 24.0 32.0 #:mins 1200 #:owner 1))
  (define m1-empty (mk-m 501 25.0 30.0 #:mins 0 #:owner 1))
  (define b1 (mk-b 1 30.0 30.0 #:type 'command-center #:asgn 12 #:ideal 16 #:patches '(501 502)))
  (define d1 (rally-dirs (evaluate-worker-saturation-policy!
                          st #:loop 200 #:race 'Terran #:minerals 200 #:gas 0
                          #:workers '() #:bases (list b1) #:gas-buildings '() #:minerals-fields (list m1 m2))))
  ;; Zero re-emit while current rallied patch is still live!
  (define d2 (rally-dirs (evaluate-worker-saturation-policy!
                          st #:loop 300 #:race 'Terran #:minerals 200 #:gas 0
                          #:workers '() #:bases (list b1) #:gas-buildings '() #:minerals-fields (list m1 m2))))
  ;; Mined-out patch triggers urgent re-rally onto surviving patch m2!
  (define d3 (rally-dirs (evaluate-worker-saturation-policy!
                          st #:loop 400 #:race 'Terran #:minerals 200 #:gas 0
                          #:workers '() #:bases (list b1) #:gas-buildings '() #:minerals-fields (list m1-empty m2))))
  ;; Flying CC resets state, landing triggers immediate re-rally!
  (define b1-fly (mk-b 1 45.0 30.0 #:type 'command-center-flying #:flying? #t #:asgn 0 #:ideal 0))
  (define b1-land (mk-b 1 60.0 30.0 #:type 'command-center #:asgn 0 #:ideal 16 #:patches '(503)))
  (define m3 (mk-m 503 65.0 30.0 #:mins 1500 #:owner 1))
  (void (evaluate-worker-saturation-policy!
         st #:loop 500 #:race 'Terran #:minerals 200 #:gas 0
         #:workers '() #:bases (list b1-fly) #:gas-buildings '() #:minerals-fields (list m2 m3)))
  (define d4 (rally-dirs (evaluate-worker-saturation-policy!
                          st #:loop 532 #:race 'Terran #:minerals 200 #:gas 0
                          #:workers '() #:bases (list b1-land) #:gas-buildings '() #:minerals-fields (list m2 m3))))
  (check! (and (= (length d1) 1)
               (equal? (sat-directive-unit-tags (first d1)) '(1))
               (= (sat-directive-target-tag (first d1)) 501)
               (null? d2)
               (= (length d3) 1)
               (= (sat-directive-target-tag (first d3)) 502)
               (sat-directive-urgent? (first d3))
               (= (length d4) 1)
               (= (sat-directive-target-tag (first d4)) 503)
               (sat-directive-urgent? (first d4)))
          (format "L66-WS(3): Sec 0 RALLY_WORKERS initial/dedup/mined-out/CC-land (d1=~a d2=~a d3=~a d4=~a)"
                  d1 d2 d3 d4)))

;; =============================================================================
;; 3. Sec 0b Offline Base Evacuation (`urgent? = #t`) & Sec 1 Idle / Exclusion / Lease
;; =============================================================================
(let ()
  (define st (make-worker-sat-state))
  (define b-off (mk-b 1 30.0 30.0 #:asgn 8 #:ideal 16 #:threat #t #:patches '(501)))
  (define b-on  (mk-b 2 62.0 30.0 #:asgn 2 #:ideal 16 #:threat #f #:patches '(502 503)))
  (define m1 (mk-m 501 25.0 30.0 #:owner 1))
  (define m2 (mk-m 502 67.0 30.0 #:owner 2))
  (define m3 (mk-m 503 68.0 32.0 #:owner 2))
  (define evac-ws
    (for/list ([i (in-range 5)])
      (mk-w (+ 300 i) (+ 26.0 (* 0.3 i)) 30.0 #:ab 298 #:tgt 501)))
  (define idle-ok (mk-w 310 60.0 30.0 #:ab 0 #:tgt 0))
  (define idle-excl (mk-w 311 60.5 30.0 #:ab 0 #:tgt 0 #:excl? #t))
  (define idle-lease (mk-w 312 61.0 30.0 #:ab 0 #:tgt 0 #:lease? #t))
  (define ds
    (evaluate-worker-saturation-policy!
     st #:loop 8000 #:race 'Protoss #:minerals 200 #:gas 50
     #:workers (append evac-ws (list idle-ok idle-excl idle-lease))
     #:bases (list b-off b-on) #:gas-buildings '() #:minerals-fields (list m1 m2 m3)))
  (define gds (gather-dirs ds))
  (define all-cmd-tags (apply append (map sat-directive-unit-tags gds)))
  (define evac-d (findf (lambda (d) (eq? (sat-directive-reason d) 'offline-base-evac)) gds))
  (define idle-d (findf (lambda (d) (eq? (sat-directive-reason d) 'idle-worker-recovery)) gds))
  (check! (and evac-d
               (sat-directive-urgent? evac-d)
               (= (length (sat-directive-unit-tags evac-d)) 5)
               (memv (sat-directive-target-tag evac-d) '(502 503))
               idle-d
               (sat-directive-urgent? idle-d)
               (equal? (sat-directive-unit-tags idle-d) '(310))
               (not (memv 311 all-cmd-tags))
               (not (memv 312 all-cmd-tags)))
          (format "L66-WS(4): Sec 0b urgent coalesced evac + Sec 1 idle rescue skips excluded/leased (gds=~a)" gds)))

;; The opening group click can be safe for only part of a mineral line.
;; Recheck a returning builder's saved patch as well as new assignments.
(let ()
  (define (marine id x y) (hash 'id id 'type 'marine 'x x 'y y 'hp 45))
  (define west (marine 800 31.0 40.0))
  (define north (marine 801 40.0 50.0))
  (define flank (marine 802 32.0 32.0))
  (define local (mk-w 301 40.0 40.0))
  (define remote (mk-w 302 38.0 25.0))
  (define (recover frame enemies ws [st (make-worker-sat-state)])
    (define ds
      (evaluate-worker-saturation-policy!
       st #:loop frame #:race 'Protoss #:minerals 50 #:gas 0
       #:perception (build-frame-perception frame '() '() enemies '() #:race 'Protoss)
       #:closed-loop? #t #:workers ws #:gas-buildings '()
       #:bases (list (mk-b 1 40.0 40.0 #:patches '(501 502)))
       #:minerals-fields (list (mk-m 501 34.0 40.0 #:owner 1)
                               (mk-m 502 40.0 47.0 #:owner 1))))
    (for/list ([d (in-list (gather-dirs ds))])
      (cons (sat-directive-target-tag d) (sat-directive-unit-tags d))))
  (define st (make-worker-sat-state))
  (check! (equal? (recover 80 '() (list local) st) '((501 301))) "Start on the near patch")
  (commit-worker-saturation-directives! st '((301 . 3666)))
  (check! (equal? (recover 120 (list west) (list local) st) '((502 301)))
          "Recheck an admitted opening patch after a raider arrives")
  (commit-worker-saturation-directives! st '((301 . 3666)))
  (check! (equal? (recover 160 '() (list local) st) '((502 301)))
          "Keep the admitted replacement while its route stays clear")
  (check! (equal? (recover 440 (list west) (list local)) '((502 301)))
          "When the first patch is covered, gather at the other patch")
  (check! (null? (recover 440 (list west north) (list local)))
          "Wait when both approaches are covered")
  (check! (equal? (recover 440 '() (list local remote)) '((501 301 302)))
          "Keep one group click on a clear route")
  (check! (equal? (recover 440 (list flank) (list local remote)) '((501 301) (502 302)))
          "Split off only the worker with a blocked approach"))

(let ()
  (define fp (build-frame-perception 440 '() '()
               (list (hash 'id 800 'type 'marine 'x 31.0 'y 40.0 'hp 45)) '() #:race 'Terran))
  (define (assign threat)
    (define ds
      (evaluate-worker-saturation-policy!
       (make-worker-sat-state) #:loop 440 #:race 'Terran #:minerals 50 #:gas 0
       #:perception fp #:closed-loop? #t #:workers (list (mk-w 301 68.0 40.0 #:type 'scv))
       #:gas-buildings '()
       #:bases (list (mk-b 1 40.0 40.0 #:patches '(501) #:type 'command-center)
                     (mk-b 2 70.0 40.0 #:patches '(502) #:type 'command-center
                           #:asgn 16 #:threat threat))
       #:minerals-fields (list (mk-m 501 34.0 40.0 #:owner 1)
                               (mk-m 502 76.0 40.0 #:owner 2))))
    (map sat-directive-target-tag (gather-dirs ds)))
  (check! (equal? (assign #f) '(502)) "Mine locally when the vacant line is unreachable")
  (check! (null? (assign 'lethal)) "Keep closed lines out of the fallback choices"))

;; A defense pull on one line should leave free workers at the other
;; line able to mine. A vacant distant line must not lure them away.
(for ([frame '(1500 3400)])
  (define (recover #:near-threat [near-threat #f] #:fire? [fire? #f] #:single? [single? #f])
    (define near (mk-b 1 40.0 40.0 #:patches '(501) #:asgn 16 #:threat near-threat))
    (define far (mk-b 2 70.0 40.0 #:patches '(502) #:asgn 0))
    (define fp
      (build-frame-perception
       frame '() '()
       (if fire? (list (hash 'id 888 'type 'marine 'x 34.0 'y 40.0 'hp 45)) '())
       '() #:race 'Protoss))
    (define ds
      (evaluate-worker-saturation-policy!
       (make-worker-sat-state) #:loop frame #:race 'Protoss #:minerals 50 #:gas 0
       #:perception fp #:closed-loop? #t #:heavy-worker-rush-active? #t
       #:workers (list (mk-w 301 39.0 40.0) (mk-w 302 40.0 40.0 #:lease? #t)
                       (mk-w 303 41.0 40.0 #:excl? #t) (mk-w 304 55.0 40.0)
                       (mk-w 305 41.0 40.0 #:ab 16))
       #:bases (if single? (list near) (list near far)) #:gas-buildings '()
       #:minerals-fields (list (mk-m 501 34.0 40.0 #:owner 1)
                               (mk-m 502 76.0 40.0 #:owner 2))))
    (for/list ([d (in-list (gather-dirs ds))])
      (cons (sat-directive-target-tag d) (sat-directive-unit-tags d))))
  (check! (equal? (recover) '((501 301))) "Local mining during a parallel defense")
  (check! (null? (recover #:fire? #t)) "Do not send a worker onto a covered patch")
  (check! (null? (recover #:near-threat 'lethal)) "Do not move to the other front")
  (check! (null? (recover #:single? #t)) "Keep the single-base rush hold"))

;; 5208351 left 31 idle SCVs at an exhausted main. The two safe lines
;; together have space, even when the first batch would cross a boundary.
(let ()
  (define patches
    (for*/list ([base '(2 3)] [i (in-range 8)])
      (mk-m (+ (* 100 base) i) (* 32.0 base) (+ 34.0 i) #:owner base)))
  (define (assign first-open count extra)
    (define dirs
      (evaluate-worker-saturation-policy!
       (make-worker-sat-state) #:loop 20048 #:race 'Terran #:minerals 150 #:gas 20 #:closed-loop? #t
       #:workers (append (for/list ([i (in-range count)]) (mk-w (+ 800 i) 32.0 31.0 #:type 'scv))
                         (for/list ([i (in-range extra)]) (mk-w (+ 900 i) 64.0 31.0 #:type 'scv)))
       #:bases (list (mk-b 1 32.0 30.0 #:asgn 0 #:ideal 0)
                     (mk-b 2 64.0 30.0 #:asgn (- 16 first-open) #:patches (range 200 208))
                     (mk-b 3 96.0 30.0 #:asgn 0 #:patches (range 300 308)))
       #:gas-buildings '() #:minerals-fields patches))
    (define gathers (gather-dirs dirs))
    (define tags (append-map sat-directive-unit-tags gathers))
    (check! (= (length (remove-duplicates tags)) (length tags) (+ count extra))
            "Assign each stranded worker once")
    (for/sum ([d (in-list gathers)] #:when (< (sat-directive-target-tag d) 300))
      (length (sat-directive-unit-tags d))))
  (check! (= (assign 16 31 0) 16) "The second line receives the remaining 15 SCVs")
  (check! (= (assign 4 6 2) 4) "Evacuation and idle recovery share the same four jobs"))

;; A raid can leave miners idle at several bases, some still holding cargo.
(let ()
  (define bases (list (mk-b 1 32.0 30.0 #:asgn 12 #:patches '(501))
                      (mk-b 2 72.0 30.0 #:asgn 14 #:patches '(502))))
  (define patches (list (mk-m 501 32.0 36.0 #:owner 1) (mk-m 502 72.0 36.0 #:owner 2)))
  (define ws (list (mk-w 301 72.0 34.0 #:min? #t)
                   (mk-w 302 32.0 34.0 #:gas? #t)
                   (mk-w 303 72.0 35.0)
                   (mk-w 304 72.0 35.0)
                   (mk-w 305 72.0 35.0 #:min? #t #:ab 299 #:tgt 2)
                   (mk-w 306 72.0 35.0 #:gas? #t #:lease? #t)
                   (mk-w 307 72.0 35.0 #:min? #t #:excl? #t)))
  (define (orders bs)
    (define ds
      (evaluate-worker-saturation-policy!
       (make-worker-sat-state) #:loop 11000 #:race 'Protoss #:minerals 85 #:gas 45
       #:workers ws #:bases bs #:gas-buildings '() #:minerals-fields patches #:closed-loop? #t))
    (for*/list ([d (in-list (gather-dirs ds))] [id (in-list (sat-directive-unit-tags d))])
      (cons id (sat-directive-target-tag d))))
  (for ([bs (in-list (list bases (reverse bases)))])
    (check! (equal? (sort (orders bs) < #:key car)
                    '((301 . 502) (302 . 501) (303 . 502) (304 . 501)))
            "Resume idle carriers locally, reserve vacancies and leave active returns and leases alone"))
  (define danger (orders (list (car bases) (struct-copy sat-base-info (cadr bases) [enemy-threat-near? 'lethal]))))
  (check! (and (pair? danger) (andmap (lambda (r) (= (cdr r) 501)) danger))
          "Keep idle workers away from the overrun line"))

;; =============================================================================
;; 4. Sec 0a/2/4: Gas Fill, Float Hysteresis, Worker-Crisis Evac & Zero-Gas Rescue
;; =============================================================================
(let ()
  ;; (4a) Worker-crisis gas evac (`<= 12w`, `>= 150G`, `< 120M`) pulls gas workers to 0!
  (define st-c (make-worker-sat-state))
  (define b1 (mk-b 1 30.0 30.0 #:asgn 8 #:ideal 16 #:patches '(501 502)))
  (define m1 (mk-m 501 25.0 30.0 #:owner 1))
  (define m2 (mk-m 502 25.0 32.0 #:owner 1))
  (define g1 (mk-g 10 30.0 24.0 #:asgn 2 #:ideal 3 #:base 1))
  (define ws-crisis
    (append (for/list ([i (in-range 8)]) (mk-w (+ 400 i) 26.0 30.0 #:ab 298 #:tgt 501))
            (list (mk-w 420 30.0 25.0 #:ab 298 #:tgt 10)
                  (mk-w 421 30.2 25.0 #:ab 298 #:tgt 10))))
  (define dc (gather-dirs (evaluate-worker-saturation-policy!
                           st-c #:loop 5000 #:race 'Zerg #:minerals 80 #:gas 180
                           #:workers ws-crisis #:bases (list b1) #:gas-buildings (list g1)
                           #:minerals-fields (list m1 m2))))
  (check! (and (= (length dc) 1)
               (equal? (sat-directive-unit-tags (first dc)) '(420 421))
               (memv (sat-directive-target-tag (first dc)) '(501 502)))
          (format "L66-WS(5): Worker-crisis gas evac (<=12w, >=150G, <120M) pulls gas workers to minerals (dc=~a)" dc))

  ;; (4b) Zero-gas-freeze rescue (`300f` streak at `< 150G` with `>= 12w`) assigns 3 workers & rotates after `224f`!
  (define st-z (make-worker-sat-state))
  (define b-z-off (mk-b 1 30.0 30.0 #:asgn 14 #:ideal 16 #:threat #t #:patches '(501)))
  (define g-z1 (mk-g 11 30.0 24.0 #:asgn 0 #:ideal 3 #:base 1 #:threat 100.0))
  (define g-z2 (mk-g 12 36.0 24.0 #:asgn 0 #:ideal 3 #:base 1 #:threat 200.0))
  (define ws-14 (for/list ([i (in-range 14)]) (mk-w (+ 450 i) 26.0 (+ 28.0 (* 0.2 i)) #:ab 298 #:tgt 501)))
  ;; Start streak at loop 10000 (not yet 300f -> no rescue)
  (define dz0 (gather-dirs (evaluate-worker-saturation-policy!
                            st-z #:loop 10000 #:race 'Protoss #:minerals 200 #:gas 40
                            #:workers ws-14 #:bases (list b-z-off) #:gas-buildings (list g-z1 g-z2)
                            #:minerals-fields (list m1))))
  ;; At loop 10300 (`+300f` without gas gain) -> rescue latches & assigns 3 workers to lowest-threat geyser 11!
  (define dz1 (gather-dirs (evaluate-worker-saturation-policy!
                            st-z #:loop 10300 #:race 'Protoss #:minerals 200 #:gas 40
                            #:workers ws-14 #:bases (list b-z-off) #:gas-buildings (list g-z1 g-z2)
                            #:minerals-fields (list m1))))
  (define dz1-to-11 (filter (lambda (d) (= (sat-directive-target-tag d) 11)) dz1))
  ;; At loop 10524 (`+224f` still 0 gas gain) -> rotation idx advances to 1 (geyser 12 primary)!
  (void (evaluate-worker-saturation-policy!
         st-z #:loop 10524 #:race 'Protoss #:minerals 200 #:gas 40
         #:workers ws-14 #:bases (list b-z-off) #:gas-buildings (list g-z1 g-z2)
         #:minerals-fields (list m1)))
  (check! (and (not (ormap (lambda (d) (eq? (sat-directive-reason d) 'gas-zero-freeze-rescue)) dz0))
               (unbox (worker-sat-state-zero-gas-rescue-latch st-z))
               (= (length dz1-to-11) 3)
               (= (unbox (worker-sat-state-zero-gas-rescue-rotation-idx st-z)) 1))
          (format "L66-WS(6): Zero-gas-freeze rescue latches at +300f (3w to safest geyser) & rotates at +224f (dz1-11=~a rot=~a)"
                  (length dz1-to-11) (unbox (worker-sat-state-zero-gas-rescue-rotation-idx st-z)))))

;; =============================================================================
;; 5. Loop 66 Feedback: `#:gas-starvation-boost? #t` & `#:apm-pressure-backoff? #t`
;; =============================================================================
(let ()
  ;; (5a) `#:gas-starvation-boost? #t` suppresses `< 300G` gas pullback while `boost=#f` pulls!
  (define b1 (mk-b 1 30.0 30.0 #:asgn 14 #:ideal 16 #:patches '(501 502)))
  (define m1 (mk-m 501 25.0 30.0 #:owner 1))
  (define m2 (mk-m 502 25.0 32.0 #:owner 1))
  (define g1 (mk-g 10 30.0 24.0 #:asgn 3 #:ideal 3 #:base 1))
  (define ws-pull
    (append (for/list ([i (in-range 14)]) (mk-w (+ 500 i) 26.0 30.0 #:ab 298 #:tgt 501))
            (for/list ([i (in-range 3)]) (mk-w (+ 520 i) 30.0 25.0 #:ab 298 #:tgt 10))))
  (define st-nob (make-worker-sat-state))
  (define st-bst (make-worker-sat-state))
  (define d-nob (gather-dirs (evaluate-worker-saturation-policy!
                              st-nob #:loop 6000 #:race 'Protoss #:minerals 100 #:gas 240
                              #:workers ws-pull #:bases (list b1) #:gas-buildings (list g1)
                              #:minerals-fields (list m1 m2)
                              #:gas-starvation-boost? #f)))
  (define d-bst (gather-dirs (evaluate-worker-saturation-policy!
                              st-bst #:loop 6000 #:race 'Protoss #:minerals 100 #:gas 240
                              #:workers ws-pull #:bases (list b1) #:gas-buildings (list g1)
                              #:minerals-fields (list m1 m2)
                              #:gas-starvation-boost? #t)))
  ;; (5b) `#:gas-starvation-boost? #t` raises carrying-fallback gas refill cap from 1 -> 2 workers/step
  ;;      AND respects `vespene-contents > 0` & `worker-crisis-gas-evac?`!
  (define st-rf1 (make-worker-sat-state))
  (define st-rf2 (make-worker-sat-state))
  (define g-empty-w (mk-g 20 30.0 24.0 #:asgn 0 #:ideal 3 #:vesp 2000 #:base 1))
  (define ws-all-carry
    (for/list ([i (in-range 14)])
      (mk-w (+ 540 i) 26.0 (+ 28.0 (* 0.2 i)) #:ab 298 #:tgt 501 #:min? #t)))
  (define rf-nob (gather-dirs (evaluate-worker-saturation-policy!
                               st-rf1 #:loop 6200 #:race 'Protoss #:minerals 200 #:gas 80
                               #:workers ws-all-carry #:bases (list b1) #:gas-buildings (list g-empty-w)
                               #:minerals-fields (list m1 m2)
                               #:gas-starvation-boost? #f)))
  (define rf-bst (gather-dirs (evaluate-worker-saturation-policy!
                               st-rf2 #:loop 6200 #:race 'Protoss #:minerals 200 #:gas 80
                               #:workers ws-all-carry #:bases (list b1) #:gas-buildings (list g-empty-w)
                               #:minerals-fields (list m1 m2)
                               #:gas-starvation-boost? #t)))
  ;; Depleted geyser (`vesp = 0`) STILL never refilled even with `gas-starvation-boost? = #t`!
  (define st-dep (make-worker-sat-state))
  (define g-dep (mk-g 21 30.0 24.0 #:asgn 0 #:ideal 0 #:vesp 0 #:base 1))
  (define rf-dep (gather-dirs (evaluate-worker-saturation-policy!
                               st-dep #:loop 6200 #:race 'Protoss #:minerals 200 #:gas 80
                               #:workers ws-all-carry #:bases (list b1) #:gas-buildings (list g-dep)
                               #:minerals-fields (list m1 m2)
                               #:gas-starvation-boost? #t)))
  (check! (and (= (length d-nob) 1)
               (null? d-bst)
               (= (length rf-nob) 1)
               (= (length (sat-directive-unit-tags (first rf-nob))) 1)
               (= (length rf-bst) 1)
               (= (length (sat-directive-unit-tags (first rf-bst))) 2)
               (null? rf-dep))
          (format "L66-WS(7): gas-starvation-boost? suppresses <300G pullback & raises refill cap 1->2w/step (nob=~a bst=~a rf1=~a rf2=~a dep=~a)"
                  d-nob d-bst rf-nob rf-bst rf-dep))

  ;; (5c) `#:apm-pressure-backoff? #t` doubles routine transfer (`48->96f`) & rally (`224->448f`) cooldowns,
  ;;      while NEVER throttling urgent Sec 0b evac (`32f`) or Sec 1 idle rescue (`32f`)!
  (define st-apm (make-worker-sat-state))
  (define b-main (mk-b 1 30.0 30.0 #:asgn 18 #:ideal 16 #:patches '(501)))
  (define b-nat  (mk-b 2 62.0 30.0 #:asgn 2 #:ideal 16 #:patches '(502 503)))
  (define m-nat1 (mk-m 502 67.0 30.0 #:owner 2))
  (define m-nat2 (mk-m 503 68.0 32.0 #:owner 2))
  (define ws-xfer
    (for/list ([i (in-range 10)])
      (mk-w (+ 600 i) 26.0 (+ 28.0 (* 0.2 i)) #:ab 298 #:tgt 501)))
  ;; First transfer at loop 7000 succeeds
  (define x0 (gather-dirs (evaluate-worker-saturation-policy!
                           st-apm #:loop 7000 #:race 'Protoss #:minerals 200 #:gas 50
                           #:workers ws-xfer #:bases (list b-main b-nat) #:gas-buildings '()
                           #:minerals-fields (list m1 m-nat1 m-nat2)
                           #:apm-pressure-backoff? #t)))
  ;; At `+60f` (`7060`, >= 48f normal cd, < 96f 2x backoff cd!): transfer MUST be throttled!
  (define x-60 (gather-dirs (evaluate-worker-saturation-policy!
                             st-apm #:loop 7060 #:race 'Protoss #:minerals 200 #:gas 50
                             #:workers ws-xfer #:bases (list b-main b-nat) #:gas-buildings '()
                             #:minerals-fields (list m1 m-nat1 m-nat2)
                             #:apm-pressure-backoff? #t)))
  ;; At `+96f` (`7096`, >= 96f 2x backoff cd!): transfer fires cleanly!
  (define x-96 (gather-dirs (evaluate-worker-saturation-policy!
                             st-apm #:loop 7096 #:race 'Protoss #:minerals 200 #:gas 50
                             #:workers ws-xfer #:bases (list b-main b-nat) #:gas-buildings '()
                             #:minerals-fields (list m1 m-nat1 m-nat2)
                             #:apm-pressure-backoff? #t)))
  ;; Urgent idle worker recovery at `+32f` MUST STILL fire unthrottled under `apm-pressure-backoff? = #t`!
  (define st-apm-idle (make-worker-sat-state))
  (define w-idle1 (mk-w 650 60.0 30.0 #:ab 0 #:tgt 0))
  (define i0 (gather-dirs (evaluate-worker-saturation-policy!
                           st-apm-idle #:loop 7000 #:race 'Protoss #:minerals 200 #:gas 50
                           #:workers (list w-idle1) #:bases (list b-nat) #:gas-buildings '()
                           #:minerals-fields (list m-nat1 m-nat2)
                           #:apm-pressure-backoff? #t)))
  (define i32 (gather-dirs (evaluate-worker-saturation-policy!
                            st-apm-idle #:loop 7032 #:race 'Protoss #:minerals 200 #:gas 50
                            #:workers (list w-idle1) #:bases (list b-nat) #:gas-buildings '()
                            #:minerals-fields (list m-nat1 m-nat2)
                            #:apm-pressure-backoff? #t)))
  (check! (and (= (length x0) 1)
               (null? x-60)
               (= (length x-96) 1)
               (= (length i0) 1)
               (= (length i32) 1))
          (format "L66-WS(8): apm-pressure-backoff? doubles transfer cd (48->96f) without throttling idle rescue (x0=~a x60=~a x96=~a i0=~a i32=~a)"
                  (length x0) (length x-60) (length x-96) (length i0) (length i32))))

;; =============================================================================
;; 6. Sec 5: Idle MULE Re-Tasking Onto Nearby Safe Mineral Patch
;; =============================================================================
(let ()
  (define st (make-worker-sat-state))
  (define b1 (mk-b 1 30.0 30.0 #:type 'orbital-command #:asgn 12 #:ideal 16 #:patches '(501 502)))
  (define m-unsafe (mk-m 501 27.0 30.0 #:owner 1 #:safe? #f))
  (define m-safe   (mk-m 502 25.0 32.0 #:owner 1 #:safe? #t))
  (define mule-idle (sat-mule-info 701 28.0 30.0 #t))
  (define mule-busy (sat-mule-info 702 28.0 31.0 #f))
  (define dm1 (gather-dirs (evaluate-worker-saturation-policy!
                            st #:loop 4000 #:race 'Terran #:minerals 200 #:gas 50
                            #:workers '() #:bases (list b1) #:gas-buildings '()
                            #:minerals-fields (list m-unsafe m-safe)
                            #:mules (list mule-idle mule-busy))))
  ;; 24f cooldown blocks duplicate re-task at +12f
  (define dm2 (gather-dirs (evaluate-worker-saturation-policy!
                            st #:loop 4012 #:race 'Terran #:minerals 200 #:gas 50
                            #:workers '() #:bases (list b1) #:gas-buildings '()
                            #:minerals-fields (list m-unsafe m-safe)
                            #:mules (list mule-idle mule-busy))))
  (check! (and (= (length dm1) 1)
               (equal? (sat-directive-unit-tags (first dm1)) '(701))
               (= (sat-directive-target-tag (first dm1)) 502)
               (not (sat-directive-urgent? (first dm1)))
               (null? dm2))
          (format "L66-WS(9): Sec 5 idle MULE picks nearby safe mineral patch & honors 24f cd (dm1=~a dm2=~a)" dm1 dm2)))

;; =============================================================================
;; 7. Wave 29 FP-4a Universal Mineral-Gather Legality Filter (#5175266 / #5175701)
;; =============================================================================
(let ()
  (define own-ready (mk-b 1 32.0 32.0 #:type 'hatchery #:ready? #t #:flying? #f #:asgn 16 #:ideal 16 #:patches '(501)))
  (define own-unready (mk-b 2 97.0 77.0 #:type 'hatchery #:ready? #f #:flying? #f #:asgn 0 #:ideal 16))
  (define own-flying (mk-b 3 39.0 147.0 #:type 'command-center-flying #:ready? #t #:flying? #t #:asgn 0 #:ideal 0))
  (define m-legal (mk-m 501 26.0 32.0 #:mins 1200 #:owner 1))
  (define m-edge-ok (mk-m 502 46.4 32.0 #:mins 1200 #:owner 1)) ; 14.4t <= 14.5t
  (define m-too-far (mk-m 503 46.7 32.0 #:mins 1200 #:owner #f)) ; 14.7t > 14.5t
  (define m-depleted (mk-m 504 26.0 32.0 #:mins 0 #:owner 1))
  (define m-enemy-exp1 (mk-m 601 97.0 71.5 #:mins 1500 #:owner #f)) ; #5175266 enemy base patch
  (define m-enemy-exp2 (mk-m 602 33.0 148.5 #:mins 1500 #:owner #f)) ; #5175701 enemy base patch

  (check! (and (= SC2-LEGAL-MINERAL-OWN-TH-MAX-DIST 14.5)
               (= SC2-LEGAL-MINERAL-ENEMY-TH-MIN-DIST 19.0)
               (mineral-legal-for-gather? m-legal (list own-ready) '((97.0 . 77.0)))
               (mineral-legal-for-gather? m-edge-ok (list own-ready) '())
               (not (mineral-legal-for-gather? m-too-far (list own-ready) '()))
               (not (mineral-legal-for-gather? m-depleted (list own-ready) '()))
               (not (mineral-legal-for-gather? m-legal '() '()))
               (not (mineral-legal-for-gather? m-enemy-exp1 (list own-ready own-unready) '()))
               (not (mineral-legal-for-gather? m-enemy-exp2 (list own-ready own-flying) '()))
               ;; Even if an owned ready base sits at 14.0t, an enemy TH at 18.5t (<= 19.0t) blocks gather!
               (not (mineral-legal-for-gather? m-edge-ok (list own-ready) '((64.9 . 32.0)))))
          "W29-FP4a(1): mineral-legal-for-gather? enforces <=14.5t owned ready non-flying TH and >19.0t enemy TH")

  ;; Replay #5175266 / #5175701 exact scenario: all owned bases mined out (mins = 0),
  ;; 16 workers idle/oversaturated + 1 idle MULE, while distant fogged enemy expansion patches have 1500M!
  (define st-mo (make-worker-sat-state))
  (define b-home-mo (mk-b 10 32.0 32.0 #:type 'command-center #:ready? #t #:asgn 16 #:ideal 0 #:patches '(504)))
  (define ws-mo
    (append (for/list ([i (in-range 8)]) (mk-w (+ 800 i) 30.0 (+ 30.0 (* 0.3 i)) #:type 'scv #:ab 0 #:tgt 0))
            (for/list ([i (in-range 8)]) (mk-w (+ 820 i) 29.0 (+ 30.0 (* 0.3 i)) #:type 'scv #:ab 295 #:tgt 504))))
  (define mule-mo (list (sat-mule-info 899 31.0 32.0 #t)))
  (define ds-mo
    (evaluate-worker-saturation-policy!
     st-mo #:loop 16400 #:race 'Terran #:minerals 120 #:gas 80
     #:workers ws-mo
     #:bases (list b-home-mo own-unready own-flying)
     #:gas-buildings '()
     #:minerals-fields (list m-depleted m-too-far m-enemy-exp1 m-enemy-exp2)
     #:mules mule-mo
     #:closed-loop? #t
     #:enemy-base-coords '((97.0 . 77.0) (39.0 . 147.0))))
  ;; Also verify coming-online owned Natural (bp >= 0.85 -> non-empty patches, threat=#f) pre-splits legally!
  (define own-coming-online
    (mk-b 4 62.0 32.0 #:type 'command-center #:ready? #f #:flying? #f #:asgn 0 #:ideal 16 #:patches '(505)))
  (define m-nat-pre (mk-m 505 68.0 32.0 #:mins 1500 #:owner 4))
  (check! (and (null? (gather-dirs ds-mo))
               (null? (rally-dirs ds-mo))
               (mineral-legal-for-gather? m-nat-pre (list own-ready own-coming-online) '((97.0 . 77.0))))
          (format "W29-FP4a(2): Zero HARVEST_GATHER or RALLY_WORKERS when owned bases mine out while allowing coming-online pre-split (ds=~a)" ds-mo)))

;; =============================================================================
;; 8. Steady-State CPU Performance Benchmark (< 0.15 ms/step)
;; =============================================================================
(let ()
  (define st (make-worker-sat-state))
  (define bases
    (list (mk-b 1 30.0 30.0 #:asgn 16 #:ideal 16 #:patches '(1001 1002 1003 1004 1005 1006 1007 1008))
          (mk-b 2 62.0 30.0 #:asgn 16 #:ideal 16 #:patches '(1009 1010 1011 1012 1013 1014 1015 1016))
          (mk-b 3 30.0 64.0 #:asgn 10 #:ideal 16 #:patches '(1017 1018 1019 1020 1021 1022 1023 1024))))
  (define mins
    (append (for/list ([i (in-range 8)]) (mk-m (+ 1001 i) 24.0 (+ 26.0 (* 1.0 i)) #:owner 1))
            (for/list ([i (in-range 8)]) (mk-m (+ 1009 i) 68.0 (+ 26.0 (* 1.0 i)) #:owner 2))
            (for/list ([i (in-range 8)]) (mk-m (+ 1017 i) 24.0 (+ 60.0 (* 1.0 i)) #:owner 3))))
  (define gas-bs
    (list (mk-g 2001 30.0 24.0 #:asgn 3 #:ideal 3 #:base 1)
          (mk-g 2002 36.0 24.0 #:asgn 3 #:ideal 3 #:base 1)
          (mk-g 2003 62.0 24.0 #:asgn 3 #:ideal 3 #:base 2)
          (mk-g 2004 68.0 24.0 #:asgn 2 #:ideal 3 #:base 2)))
  (define ws
    (for/list ([i (in-range 40)])
      (mk-w (+ 3000 i) (+ 25.0 (modulo i 8)) (+ 26.0 (quotient i 8))
            #:ab 298 #:tgt (+ 1001 (modulo i 24)))))
  (define mules (list (sat-mule-info 4001 26.0 29.0 #f) (sat-mule-info 4002 65.0 29.0 #f)))
  (define n-iters 200)
  (collect-garbage)
  (define t0 (current-inexact-monotonic-milliseconds))
  (for ([k (in-range n-iters)])
    (evaluate-worker-saturation-policy!
     st #:loop (+ 6000 (* k 4)) #:race 'Terran #:minerals 350 #:gas 120
     #:workers ws #:bases bases #:gas-buildings gas-bs #:minerals-fields mins #:mules mules))
  (define avg-ms (/ (- (current-inexact-monotonic-milliseconds) t0) n-iters))
  (check! (< avg-ms 0.15)
          (format "L66-WS(10): Steady-state CPU < 0.15 ms/step (got ~a ms/step)"
                  (/ (round (* avg-ms 10000.0)) 10000.0)))

  ;; ===========================================================================
  ;; 9. Wave 68 Lane W68-P1-4: 0:00..6:30 All-In Survival Floor & 3:30 Confirm Scout
  ;; ===========================================================================
  (let ()
    ;; (a) 1-base ZvZ flood at 4:00 (240s): 950 enemy value -> >= 0.70x floor (665 val)
    (define-values (act-1b val-1b sup-1b)
      (compute-early-survival-army-floor 240.0 950.0 12.0 10.0 0.0 1 2 #f #f #f #f #f 'macro-expand 'Zerg))
    (check! (and act-1b (>= val-1b 664.9) (>= sup-1b 8.8))
            (format "W68-WS(1): 4:00 1-base ZvZ 950 army activates >= 0.70x survival floor (act=~a val=~a sup=~a)" act-1b val-1b sup-1b))
    ;; (b) 2-base Terran timing at 6:00 (360s): 1387 enemy value + 4 prod -> >= 0.70x floor (970.9 val)
    (define-values (act-2b val-2b sup-2b)
      (compute-early-survival-army-floor 360.0 1387.0 18.0 14.0 0.0 2 4 #f #f #f #f #f 'macro-expand 'Terran))
    (check! (and act-2b (>= val-2b 970.0) (>= sup-2b 12.9))
            (format "W68-WS(2): 6:00 2-base Terran 1387 army activates >= 0.70x survival floor (act=~a val=~a sup=~a)" act-2b val-2b sup-2b))
    ;; (c) Negative control: peaceful 3-base macro opponent (0 home threat) does NOT trigger survival floor
    (define-values (act-neg val-neg _sup-neg)
      (compute-early-survival-army-floor 285.0 1100.0 16.0 8.0 0.0 3 3 #f #f #f #f #f 'macro-expand 'Zerg))
    (check! (and (not act-neg) (= val-neg 0.0))
            (format "W68-WS(3): Negative control - unthreatened 3-base macro opponent keeps survival floor off (act=~a val=~a)" act-neg val-neg))
    ;; (d) 3:30 confirmation scout: unconfirmed 2nd base & 0 T2/T3 tech raises high priority (>= 0.70)
    (define-values (sc-due1 sc-prio1)
      (compute-early-confirmation-scout-priority 215.0 #t 1 0 60.0 1 #f 260.0 #f 'macro-expand))
    (check! (and sc-due1 (>= sc-prio1 0.70))
            (format "W68-WS(4): At 3:35 with unconfirmed 2nd base & 0 tech, confirmation scout fires >= 0.70 (due=~a prio=~a)" sc-due1 sc-prio1))
    ;; (e) 3:30 confirmation scout negative controls: < 3:30 OR 3 confirmed bases + confirmed T2/T3 tech
    (define-values (sc-due-early sc-prio-early)
      (compute-early-confirmation-scout-priority 180.0 #t 1 0 60.0 1 #f 260.0 #f 'macro-expand))
    (define-values (sc-due-conf sc-prio-conf)
      (compute-early-confirmation-scout-priority 280.0 #t 3 2 15.0 4 #t 260.0 #f 'macro-expand))
    (check! (and (not sc-due-early) (= sc-prio-early 0.0) (not sc-due-conf) (= sc-prio-conf 0.0))
            (format "W68-WS(5): Negative control - < 3:30 or confirmed 3b+tech keeps confirm scout off (early=~a/~a conf=~a/~a)"
                    sc-due-early sc-prio-early sc-due-conf sc-prio-conf)))

  ;; ===========================================================================
  ;; 10. Wave 69 Lane W69-P0-2: Anti-Greedy-Macro Worker Parity Floor (5:30..9:30)
  ;; ===========================================================================
  (let ()
    (define owm-greedy-70p
      (opponent-world-summary
       10080 'Protoss 3 5 3 70 0 #f #f #f #f
       3000 1200 1400 700 200 0 0
       38 2800 0 0 38 2800 12 6
       #f #f #f #f #f 0 0
       (hasheq 'zealot 10 'stalker 8 'immortal 3)
       (hasheq 'nexus 3 'gateway 6 'robotics-facility 1)))
    (define inp-t-parity
      (macro-step-input
       10080 'Terran 'Protoss 360 140 96 130 0 0 34 12
       (hasheq 'orbital-command 3 'supply-depot 11 'refinery 4 'barracks 5 'factory 1 'starport 1)
       (hasheq 'orbital-command 3 'supply-depot 11 'refinery 4 'barracks 5 'factory 1 'starport 1)
       (hasheq 'scv 46 'marine 18 'marauder 6 'siege-tank 3 'medivac 2)
       #f '() '()
       (hasheq 'worker 34 'townhall-any 3)
       (hasheq) (hasheq) (hasheq) #f owm-greedy-70p #f
       (hasheq 'main (cons 32.0 32.0) 'natural (cons 52.0 32.0) 'third (cons 72.0 32.0))))
    (define plan-t-par
      (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-t-parity) inp-t-parity #f))
    (check! (and (>= (worker-expand-plan-worker-target plan-t-par) 68)
                 (<= (worker-expand-plan-worker-target plan-t-par) 74))
            (format "W69-WS(1): 3b Terran vs greedy 3b/70-Probe opponent raises worker-target into 68..74 (got ~a)"
                    (worker-expand-plan-worker-target plan-t-par)))

    (define inp-z-parity
      (macro-step-input
       10080 'Zerg 'Protoss 360 140 96 130 0 6 40 14
       (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'extractor 4 'roach-warren 1 'hydralisk-den 1)
       (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'extractor 4 'roach-warren 1 'hydralisk-den 1)
       (hasheq 'drone 54 'queen 4 'roach 10 'hydralisk 8 'overlord 14)
       #f '() '()
       (hasheq 'worker 40 'larva 6 'townhall-any 3)
       (hasheq) (hasheq) (hasheq) #f owm-greedy-70p #f
       (hasheq 'main (cons 32.0 32.0) 'natural (cons 52.0 32.0) 'third (cons 72.0 32.0))))
    (define plan-z-par
      (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-z-parity) inp-z-parity #f))
    (check! (and (>= (worker-expand-plan-worker-target plan-z-par) 68)
                 (<= (worker-expand-plan-worker-target plan-z-par) 72)
                 (>= (worker-expand-plan-zerg-worker-frac plan-z-par) 0.45))
            (format "W69-WS(2): 3b Zerg vs greedy 3b/70-Probe opponent raises W* in 68..72 & Larva frac>=0.45 (W*=~a wf=~a)"
                    (worker-expand-plan-worker-target plan-z-par)
                    (worker-expand-plan-zerg-worker-frac plan-z-par))))

  ;; ===========================================================================
  ;; 11. Wave 70 Lane W70-P0-2: Neural `goal-flow-simplex` Delegation, 66..72 Pro
  ;;     Worker Ceiling, Post-9m 5th/6th Base Moderation & Zerg 4:00 32-Drone Tempo
  ;; ===========================================================================
  (let ()
    ;; (a) Counterfactual `goal-cortex` / `goal-flow-simplex` shifts genuinely change Terran/Protoss/Zerg
    ;;     expansion (`B*` & 400M escrow), worker target (`W*`), and posture (`counter-timing` vs `macro-expand`)!
    (define owm-mid-3b
      (opponent-world-summary
       9408 'Protoss 3 4 3 56 0 #f #f #f #f
       2400 900 1100 500 200 0 0
       32 2400 0 0 32 2400 10 5
       #f #f #f #f #f 0 0
       (hasheq 'zealot 8 'stalker 8 'immortal 2)
       (hasheq 'nexus 3 'gateway 5 'robotics-facility 1)))
    (define inp-t-cf
      (macro-step-input
       9408 'Terran 'Protoss 260 150 96 126 0 0 38 12
       (hasheq 'orbital-command 3 'supply-depot 11 'refinery 4 'barracks 5 'factory 1 'starport 1)
       (hasheq 'orbital-command 3 'supply-depot 11 'refinery 4 'barracks 5 'factory 1 'starport 1)
       (hasheq 'scv 50 'marine 20 'marauder 8 'siege-tank 2 'medivac 2)
       #f '(stimpack) '()
       (hasheq 'worker 38 'townhall-any 3)
       (hasheq) (hasheq) (hasheq) #f owm-mid-3b #f
       (hasheq 'main (cons 32.0 32.0) 'natural (cons 52.0 32.0) 'third (cons 72.0 32.0))))
    (define goals-timing-spike
      (goal-activations 0.12 0.04 0.88 0.86 0.30 0.95 0.88 0.10 0.04 0.25))
    (define goals-macro-boom
      (goal-activations 0.92 0.94 0.30 0.35 0.45 0.25 0.12 0.85 0.05 0.15))
    (define ldg-t-spike (make-resource-ledger inp-t-cf))
    (define plan-t-spike (plan-worker-and-expand! (make-macro-engine-state) ldg-t-spike inp-t-cf #f #:goals goals-timing-spike))
    (define scv-spike (run-worker-training! ldg-t-spike inp-t-cf plan-t-spike))
    (define ldg-t-boom (make-resource-ledger inp-t-cf))
    (define plan-t-boom (plan-worker-and-expand! (make-macro-engine-state) ldg-t-boom inp-t-cf #f #:goals goals-macro-boom))
    (define scv-boom (run-worker-training! ldg-t-boom inp-t-cf plan-t-boom))
    (check! (and (= (worker-expand-plan-target-bases plan-t-spike) 3)
                 (null? (resource-ledger-reservations ldg-t-spike))
                 (>= (worker-expand-plan-target-bases plan-t-boom) 4)
                 (< (worker-expand-plan-worker-target plan-t-spike)
                    (worker-expand-plan-worker-target plan-t-boom))
                 (= scv-spike 0)
                 (> scv-boom 0)
                 (eq? (worker-expand-plan-posture plan-t-spike) 'counter-timing)
                 (eq? (worker-expand-plan-posture plan-t-boom) 'macro-expand))
            (format "W70-WS(1): Counterfactual goal-cortex shifts Terran B* (~a vs ~a), W* (~a vs ~a), SCV batch (~a vs ~a), & posture (~a vs ~a)"
                    (worker-expand-plan-target-bases plan-t-spike)
                    (worker-expand-plan-target-bases plan-t-boom)
                    (worker-expand-plan-worker-target plan-t-spike)
                    (worker-expand-plan-worker-target plan-t-boom)
                    scv-spike
                    scv-boom
                    (worker-expand-plan-posture plan-t-spike)
                    (worker-expand-plan-posture plan-t-boom)))

    ;; (b) W72 continuous multi-base worker scaling (replacing W70 hard 72 scalar cap):
    ;;     On 4 undepleted bases (8 geysers) vs a 6-base / 82-worker hyper-macro opponent at 12:00,
    ;;     Terran MULE offset keeps W* leaner than Protoss/Zerg while post-9m 5th/6th base bloat
    ;;     still holds cleanly at B* = 4 (< 150 supply, undepleted patches, low expand drive)!
    (define owm-late-6b
      (opponent-world-summary
       16128 'Terran 6 7 6 82 0 #f #f #f #f
       5200 1800 2600 1200 400 0 0
       68 5000 0 0 68 5000 14 7
       #f #f #f #f #f 0 0
       (hasheq 'marine 24 'siege-tank 6 'medivac 4)
       (hasheq 'orbital-command 4 'command-center 2 'barracks 8 'factory 2 'starport 2)))
    (for ([race-sym (in-list '(Terran Protoss Zerg))])
      (define rdy-late
        (case race-sym
          [(Terran)  (hasheq 'orbital-command 3 'planetary-fortress 1 'supply-depot 18 'refinery 8 'barracks 6 'factory 2 'starport 2)]
          [(Protoss) (hasheq 'nexus 4 'pylon 18 'assimilator 8 'warp-gate 10 'cybernetics-core 1 'robotics-facility 2)]
          [else      (hasheq 'hatchery 3 'hive 1 'extractor 8 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1)]))
      (define units-late
        (case race-sym
          [(Terran)  (hasheq 'scv 68 'marine 24 'marauder 10 'siege-tank 4 'medivac 4)]
          [(Protoss) (hasheq 'probe 70 'stalker 16 'zealot 10 'immortal 4)]
          [else      (hasheq 'drone 70 'queen 5 'roach 12 'hydralisk 12 'overlord 18)]))
      (define inp-late
        (macro-step-input
         16128 race-sym 'Terran 420 260 132 186 0 8 52 18
         rdy-late rdy-late units-late #f '() '()
         (hasheq 'worker 52 'townhall-any 4 'larva 8)
         (hasheq) (hasheq) (hasheq) #f owm-late-6b #f (hasheq)))
      (define ldg-late (make-resource-ledger inp-late))
      (define plan-late-hold
        (plan-worker-and-expand! (make-macro-engine-state) ldg-late inp-late #f
                                 #:goals (goal-activations 0.70 0.25 0.75 0.80 0.55 0.85 0.50 0.45 0.05 0.20)))
      (define wt (worker-expand-plan-worker-target plan-late-hold))
      (define bt (worker-expand-plan-target-bases plan-late-hold))
      (define wt-band-ok?
        (case race-sym
          [(Terran)  (and (>= wt 72) (<= wt 81))]
          [(Protoss) (and (>= wt 76) (<= wt 85))]
          [else      (and (>= wt 78) (<= wt 88))]))
      (check! (and wt-band-ok? (= bt 4))
              (format "W70-WS(2-~a): Continuous 4b vs 6b/82w W* scales cleanly (got ~a) & undepleted <150-sup B* holds at 4 (got ~a)"
                      race-sym wt bt)))

    ;; (c) Zerg 3:30..4:00 Safe-OWM 31..34 Drone & 3-Hatchery Tempo vs Rushed-OWM Survival Clamp!
    (define owm-safe-1rax
      (opponent-world-summary
       4928 'Terran 2 3 2 31 0 #f #f #f #f
       250 100 150 50 0 0 0
       3 225 0 0 3 225 2 1
       #f #f #f #f #f 0 0.08
       (hasheq 'marine 3 'reaper 1)
       (hasheq 'command-center 2 'barracks 1 'supply-depot 2)))
    (define inp-z-safe-4m
      (macro-step-input
       4928 'Zerg 'Terran 320 60 36 46 0 4 24 3
       (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
       (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
       (hasheq 'drone 27 'queen 2 'zergling 4 'overlord 4)
       #f '(metabolic-boost) '()
       (hasheq 'worker 24 'larva 4 'townhall-any 2)
       (hasheq) (hasheq) (hasheq) #f owm-safe-1rax #f
       (hasheq 'enemy-prod-staleness-sec 65.0 'main (cons 32.0 32.0) 'natural (cons 52.0 32.0) 'third (cons 72.0 32.0))))
    (define ldg-z-safe (make-resource-ledger inp-z-safe-4m))
    (define plan-z-safe (plan-worker-and-expand! (make-macro-engine-state) ldg-z-safe inp-z-safe-4m #f))
    (check! (and (>= (worker-expand-plan-worker-target plan-z-safe) 33)
                 (>= (worker-expand-plan-target-bases plan-z-safe) 3)
                 (>= (worker-expand-plan-zerg-worker-frac plan-z-safe) 0.82)
                 (ormap (lambda (r) (eq? (ledger-request-id r) 'hatchery))
                        (ledger-committed-requests ldg-z-safe)))
            (format "W70-WS(3a): Safe-OWM Zerg at 3:40 lifts W*>=33, B*>=3, wf>=0.82 & commits 3rd Hatchery (W*=~a B*=~a wf=~a)"
                    (worker-expand-plan-worker-target plan-z-safe)
                    (worker-expand-plan-target-bases plan-z-safe)
                    (worker-expand-plan-zerg-worker-frac plan-z-safe)))

    (define owm-rushed-1b
      (opponent-world-summary
       4928 'Terran 1 1 1 21 0 #t #f #f #f
       950 750 200 0 0 0 0
       14 950 0 0 14 950 12 6
       #f #f #f #f #f 0 0.72
       (hasheq 'marine 12 'marauder 3)
       (hasheq 'command-center 1 'barracks 3 'supply-depot 3)))
    (define inp-z-rushed-4m
      (macro-step-input
       4928 'Zerg 'Terran 320 60 36 46 0 4 24 3
       (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
       (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
       (hasheq 'drone 27 'queen 2 'zergling 4 'overlord 4)
       #f '(metabolic-boost) '()
       (hasheq 'worker 24 'larva 4 'townhall-any 2)
       (hasheq) (hasheq) (hasheq) #f owm-rushed-1b #f
       (hasheq 'main (cons 32.0 32.0) 'natural (cons 52.0 32.0) 'third (cons 72.0 32.0))))
    (define ldg-z-rush (make-resource-ledger inp-z-rushed-4m))
    (define plan-z-rush (plan-worker-and-expand! (make-macro-engine-state) ldg-z-rush inp-z-rushed-4m #f))
    (check! (and (worker-expand-plan-early-survival-deficit? plan-z-rush)
                 (<= (worker-expand-plan-target-bases plan-z-rush) 2)
                 (<= (worker-expand-plan-zerg-worker-frac plan-z-rush) 0.25))
            (format "W70-WS(3b): Rushed-OWM 1-base 3-Rax Zerg at 3:40 snaps to survival floor (def=~a B*=~a wf=~a)"
                    (worker-expand-plan-early-survival-deficit? plan-z-rush)
                    (worker-expand-plan-target-bases plan-z-rush)
                    (worker-expand-plan-zerg-worker-frac plan-z-rush))))

  ;; ===========================================================================
  ;; 12. Wave 71 Lane W71-P0-C: `vc` 200.0s (4480f) False 1-Base Nat-Pivot Fix
  ;;     & ZvP/ZvT/ZvZ 2-Base No-3rd-Base All-In Drone Brake (4:30..7:00)
  ;; ===========================================================================
  (let ()
    ;; (a) `vc` 200.0s (4480f) False 1-Base Nat-Pivot Fix (#5190807):
    ;;     1-base opponent with visible Main TownHall at non-(152,152) coords (140,44) + dummy (0,0)
    ;;     and VoidRay #1 still in-progress (hit-min-sec=190s -> min pivot 210s / 4704f) MUST stay in cheese-commit!
    (define (mk-u-w71 id sym x y)
      (hasheq 'id id 'tag id 'type sym 'unit-type sym 'x x 'y y 'z 12.0
              'hp 500.0 'health 500.0 'max-hp 500.0 'health-max 500.0 'build-progress 1.0))
    (define pb-vr-cheese
      (bo-playbook 'pvt-proxy-stargate-voidray 'PvT 'Protoss "Proxy SG VoidRay"
                   'cheese "Proxy VoidRay" '()
                   (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep)
                   '()
                   (bo-handoff-spec #f (hasheq) '() '() #f 0.0 #f)
                   (bo-cheese-meta 22 1 'stargate 42.0 1 '(stargate)
                                   (hasheq 'min-sec 190.0 'key-unit-req '(void-ray . 1))
                                   0 285.0 #f)))
    (define bf-vr-cheese
      (bo-front-result pb-vr-cheese #f #f #f '() 0
                       (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep)
                       (bo-handoff-spec #f (hasheq) '() '() #f 0.0 #f)))
    (define fp-1base-dummy
      (build-frame-perception
       4480
       (list (mk-u-w71 1 'probe 32.0 32.0))
       (list (mk-u-w71 10 'nexus 32.0 32.0) (mk-u-w71 11 'stargate 96.0 44.0))
       '()
       (list (mk-u-w71 901 'command-center 140.0 44.0)
             (mk-u-w71 902 'command-center 0.0 0.0)) ; dummy (0,0) + 1 real Main CC at non-(152,152)!
       #:race 'Protoss #:minerals 420 #:vespene 120 #:supply-used 26 #:supply-cap 39))
    (define owm-1base-4480
      (opponent-world-summary
       4480 'Terran 1 1 1 20 0 #t #f #f #f
       600 400 200 0 0 0 0
       8 600 0 0 8 600 4 2
       #f #f #f #f #f 0 0.35
       (hasheq 'marine 6)
       (hasheq 'command-center 1 'barracks 2)))
    (define inp-vc-4480
      (macro-step-input
       4480 'Protoss 'Terran 420 120 26 39 0 0 16 6
       (hasheq 'nexus 1 'pylon 3 'gateway 1 'cybernetics-core 1 'stargate 1 'assimilator 2)
       (hasheq 'nexus 1 'pylon 3 'gateway 1 'cybernetics-core 1 'stargate 1 'assimilator 2)
       (hasheq 'probe 22 'stalker 1)
       #f '() '()
       (hasheq 'worker 16 'townhall-any 1)
       (hasheq)
       (hasheq 'void-ray 14.0) ; 1st VoidRay still training!
       (hasheq) fp-1base-dummy owm-1base-4480 #f
       (hasheq 'main (cons 32.0 32.0) 'natural (cons 52.0 32.0))))
    (define ldg-vc-4480 (make-resource-ledger inp-vc-4480))
    (define plan-vc-4480
      (plan-worker-and-expand! (make-macro-engine-state) ldg-vc-4480 inp-vc-4480 bf-vr-cheese))
    (check! (and (eq? (worker-expand-plan-posture plan-vc-4480) 'cheese-commit)
                 (= (worker-expand-plan-target-bases plan-vc-4480) 1)
                 (not (ormap (lambda (r) (eq? (ledger-request-id r) 'nexus))
                             (ledger-committed-requests ldg-vc-4480))))
            (format "W71-WS(1a): vc at 200.0s (4480f) vs 1-base non-(152,152) Main + dummy (0,0) stays in cheese-commit (post=~a B*=~a)"
                    (worker-expand-plan-posture plan-vc-4480)
                    (worker-expand-plan-target-bases plan-vc-4480)))

    ;; Even with 2 confirmed enemy bases, frame 4480 (< (190+20)*22.4 = 4704) OR 0 spawned VoidRays while 1st is in-flight holds pivot;
    ;; once frame >= 4704 AND VoidRay #1 is spawned against 2 confirmed enemy bases, cheese-nat-pivot-due? unlocks Natural!
    (define owm-2base-early
      (opponent-world-summary
       4480 'Terran 2 2 2 28 0 #f #f #f #f
       600 400 200 0 0 0 0
       8 600 0 0 8 600 4 2
       #f #f #f #f #f 0 0.15
       (hasheq 'marine 6)
       (hasheq 'command-center 2 'barracks 2)))
    (define inp-vc-2b-early
      (struct-copy macro-step-input inp-vc-4480 [owm owm-2base-early]))
    (define plan-vc-2b-early
      (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-vc-2b-early) inp-vc-2b-early bf-vr-cheese))
    (define inp-vc-2b-ready
      (struct-copy macro-step-input inp-vc-2b-early
                   [frame 4720] ; >= 4704f (210.0s = 190s + 20s)
                   [unit-counts (hasheq 'probe 22 'stalker 1 'void-ray 1)]
                   [in-progress-etas-sec (hasheq)]))
    (define ldg-vc-2b-ready (make-resource-ledger inp-vc-2b-ready))
    (define plan-vc-2b-ready
      (plan-worker-and-expand! (make-macro-engine-state) ldg-vc-2b-ready inp-vc-2b-ready bf-vr-cheese))
    (check! (and (eq? (worker-expand-plan-posture plan-vc-2b-early) 'cheese-commit)
                 (= (worker-expand-plan-target-bases plan-vc-2b-early) 1)
                 (not (eq? (worker-expand-plan-posture plan-vc-2b-ready) 'cheese-commit))
                 (>= (worker-expand-plan-target-bases plan-vc-2b-ready) 2))
            (format "W71-WS(1b): hit-min-sec+20s (4704f) + VoidRay #1 spawned gates Nat pivot cleanly (early=~a/~a ready=~a/~a)"
                    (worker-expand-plan-posture plan-vc-2b-early)
                    (worker-expand-plan-target-bases plan-vc-2b-early)
                    (worker-expand-plan-posture plan-vc-2b-ready)
                    (worker-expand-plan-target-bases plan-vc-2b-ready)))

    ;; (b) ZvP / ZvT / ZvZ 2-Base No-3rd-Base All-In Drone Brake (#5190961, #5191931, #5191935):
    ;;     With live calm home perception (`unbreached-macro-sat? = #t`, 0 enemies at home yet at 5:35 / 7504f),
    ;;     Zerg previously over-droned to 54+; W71 brakes W* at 41..44 & wf=0.0 vs 2-base all-in while keeping W*>=54 vs 3-base macro!
    (define fp-zvp-calm
      (build-frame-perception
       7504
       (append (for/list ([i (in-range 42)]) (mk-u-w71 (+ 100 i) 'drone 32.0 32.0))
               (for/list ([i (in-range 4)])  (mk-u-w71 (+ 200 i) 'queen 36.0 32.0))
               (for/list ([i (in-range 5)])  (mk-u-w71 (+ 220 i) 'roach 52.0 34.0)))
       (list (mk-u-w71 10 'hatchery 32.0 32.0)
             (mk-u-w71 11 'hatchery 52.0 32.0)
             (mk-u-w71 12 'hatchery 72.0 32.0)
             (mk-u-w71 13 'spawning-pool 35.0 34.0)
             (mk-u-w71 14 'roach-warren 36.0 35.0))
       '() '() #:race 'Zerg #:minerals 340 #:vespene 120 #:supply-used 62 #:supply-cap 84))
    (define owm-zvp-6gate-2b
      (opponent-world-summary
       7504 'Protoss 2 2 2 30 0 #t #f #f #f
       1450 950 500 0 0 0 0
       24 1450 0 0 24 1450 6 6
       #f #f #f #f #f 0 0.05
       (hasheq 'zealot 6 'stalker 6)
       (hasheq 'nexus 2 'gateway 6 'twilight-council 1)))
    (define inp-zvp-brake
      (macro-step-input
       7504 'Zerg 'Protoss 340 120 62 84 0 5 35 7
       (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1 'extractor 3)
       (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1 'extractor 3)
       (hasheq 'drone 42 'queen 4 'roach 5 'zergling 12 'overlord 9)
       #f '(metabolic-boost) '()
       (hasheq 'worker 35 'larva 5 'townhall-any 3)
       (hasheq) (hasheq) (hasheq) fp-zvp-calm owm-zvp-6gate-2b #f
       (hasheq 'main (cons 32.0 32.0) 'natural (cons 52.0 32.0) 'third (cons 72.0 32.0))))
    (define st-zvp-ho (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st-zvp-ho #t)
    (define plan-zvp-brake
      (plan-worker-and-expand! st-zvp-ho (make-resource-ledger inp-zvp-brake) inp-zvp-brake #f))
    (check! (and (>= (worker-expand-plan-worker-target plan-zvp-brake) 41)
                 (<= (worker-expand-plan-worker-target plan-zvp-brake) 44)
                 (= (worker-expand-plan-zerg-worker-frac plan-zvp-brake) 0.0)
                 (<= (worker-expand-plan-target-bases plan-zvp-brake) 3))
            (format "W71-WS(2a): ZvP vs 2-base 30-Probe 6-Gate all-in at 5:20 brakes W* to 41..44 & wf=0.0 (W*=~a wf=~a B*=~a)"
                    (worker-expand-plan-worker-target plan-zvp-brake)
                    (worker-expand-plan-zerg-worker-frac plan-zvp-brake)
                    (worker-expand-plan-target-bases plan-zvp-brake)))

    ;; ZvT 2-base >= 3 Rax+Fact without 3rd CC at 5:30 also brakes Drones at 41..44
    (define owm-zvt-2b-push
      (opponent-world-summary
       7392 'Terran 2 3 2 35 0 #f #f #f #f
       1500 1000 500 0 0 0 0
       26 1500 0 0 26 1500 12 4
       #f #f #f #f #f 0 0.50
       (hasheq 'marine 14 'siege-tank 2 'medivac 1)
       (hasheq 'orbital-command 2 'barracks 3 'factory 1 'starport 1)))
    (define inp-zvt-brake
      (struct-copy macro-step-input inp-zvp-brake [frame 7392] [enemy-race 'Terran] [owm owm-zvt-2b-push]))
    (define plan-zvt-brake
      (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-zvt-brake) inp-zvt-brake #f))
    (check! (and (>= (worker-expand-plan-worker-target plan-zvt-brake) 41)
                 (<= (worker-expand-plan-worker-target plan-zvt-brake) 44)
                 (= (worker-expand-plan-zerg-worker-frac plan-zvt-brake) 0.0))
            (format "W71-WS(2b): ZvT vs 2-base 3-Rax+1-Fact timing at 5:30 brakes W* to 41..44 & wf=0.0 (W*=~a wf=~a)"
                    (worker-expand-plan-worker-target plan-zvt-brake)
                    (worker-expand-plan-zerg-worker-frac plan-zvt-brake)))

    ;; ZvZ <= 23-Drone mass-Roach counter-all-in (#5191935) caps W* <= 24 & wf=0.0
    (define owm-zvz-21d-roach
      (opponent-world-summary
       5600 'Zerg 2 1 2 21 0 #t #f #f #f
       1050 850 200 0 0 0 0
       16 1050 0 0 16 1050 10 2
       #f #f #f #f #f 0 0.65
       (hasheq 'roach 6 'zergling 8)
       (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1)))
    (define inp-zvz-brake
      (macro-step-input
       5600 'Zerg 'Zerg 260 100 40 54 0 4 22 3
       (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 1)
       (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 1)
       (hasheq 'drone 25 'queen 2 'roach 4 'zergling 6 'overlord 6)
       #f '(metabolic-boost) '()
       (hasheq 'worker 22 'larva 4 'townhall-any 2)
       (hasheq) (hasheq) (hasheq) #f owm-zvz-21d-roach #f
       (hasheq 'main (cons 32.0 32.0) 'natural (cons 52.0 32.0))))
    (define plan-zvz-brake
      (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-zvz-brake) inp-zvz-brake #f))
    (check! (and (<= (worker-expand-plan-worker-target plan-zvz-brake) 24)
                 (= (worker-expand-plan-zerg-worker-frac plan-zvz-brake) 0.0)
                 (<= (worker-expand-plan-target-bases plan-zvz-brake) 2))
            (format "W71-WS(2c): ZvZ vs 21-Drone 6-Roach counter-all-in caps W*<=24 & wf=0.0 (W*=~a wf=~a B*=~a)"
                    (worker-expand-plan-worker-target plan-zvz-brake)
                    (worker-expand-plan-zerg-worker-frac plan-zvz-brake)
                    (worker-expand-plan-target-bases plan-zvz-brake)))

    ;; Negative control: opponent with 3 confirmed bases & 50 Probes at 5:35 does NOT trigger 2-base Drone brake!
    (define owm-zvp-3base-macro
      (opponent-world-summary
       7504 'Protoss 3 4 3 50 0 #f #f #f #f
       900 550 350 0 0 0 0
       14 900 0 0 14 900 4 4
       #f #f #f #f #f 0 0.05
       (hasheq 'stalker 4 'adept 2)
       (hasheq 'nexus 3 'gateway 4 'robotics-facility 1)))
    (define inp-zvp-3b-ok
      (struct-copy macro-step-input inp-zvp-brake [owm owm-zvp-3base-macro]))
    (define plan-zvp-3b-ok
      (plan-worker-and-expand! st-zvp-ho (make-resource-ledger inp-zvp-3b-ok) inp-zvp-3b-ok #f))
    (check! (and (>= (worker-expand-plan-worker-target plan-zvp-3b-ok) 52)
                 (> (worker-expand-plan-zerg-worker-frac plan-zvp-3b-ok) 0.35))
            (format "W71-WS(2d): Negative control - 3-base 50-Probe opponent keeps full Zerg macro W*>=52 (W*=~a wf=~a)"
                    (worker-expand-plan-worker-target plan-zvp-3b-ok)
                    (worker-expand-plan-zerg-worker-frac plan-zvp-3b-ok))))

  ;; ===========================================================================
  ;; 13. Wave 72 Lane W72-P0-1: Zero-Hard-Ceiling Continuous Worker Curve
  ;;     (290-Pro Histogram Regimes: 3b ZvZ 60..69, 4b ZvP/PvZ 73..82 + Terran
  ;;      MULE Offset, 5-6b Undepleted High-Turnover 82..98+, & >=188-Sup Taper)
  ;; ===========================================================================
  (let ()
    (define st-w72 (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st-w72 #t)

    ;; (a) Dense low-turnover 3-base ZvZ Roach/Ravager war settles in 60..69 Drones
    (define owm-zvz-3b-roach
      (opponent-world-summary
       14784 'Zerg 3 4 3 62 0 #f #f #f #f
       3200 1800 1400 0 0 0 0
       48 3200 0 0 48 3200 6 4
       #f #f #f #f #f 0 0.15
       (hasheq 'roach 18 'ravager 4)
       (hasheq 'hatchery 2 'lair 1 'roach-warren 1 'evolution-chamber 2)))
    (define inp-zvz-3b
      (macro-step-input
       14784 'Zerg 'Zerg 380 210 128 164 0 6 48 12
       (hasheq 'hatchery 2 'lair 1 'extractor 4 'spawning-pool 1 'roach-warren 1 'evolution-chamber 2)
       (hasheq 'hatchery 2 'lair 1 'extractor 4 'spawning-pool 1 'roach-warren 1 'evolution-chamber 2)
       (hasheq 'drone 60 'queen 4 'roach 20 'ravager 4 'overlord 16)
       #f '(metabolic-boost glial-reconstitution zerg-missile-weapons-1) '()
       (hasheq 'worker 48 'larva 6 'townhall-any 3)
       (hasheq) (hasheq) (hasheq) #f owm-zvz-3b-roach #f (hasheq)))
    (define plan-zvz-3b
      (plan-worker-and-expand! st-w72 (make-resource-ledger inp-zvz-3b) inp-zvz-3b #f
                               #:goals (goal-activations 0.45 0.25 0.55 0.65 0.40 0.82 0.35 0.30 0.05 0.20)))
    (define w-zvz-3b (worker-expand-plan-worker-target plan-zvz-3b))
    (check! (and (>= w-zvz-3b 60) (<= w-zvz-3b 69))
            (format "W72-WS(1): Dense 3-base ZvZ Roach/Ravager war settles W* in 60..69 (got ~a)" w-zvz-3b))

    ;; (b) Standard 4-base ZvP & PvZ settle in 73..82 workers, while 4-base Terran settles lower (65..74) via continuous Orbital MULE offset
    (define owm-4b-std
      (opponent-world-summary
       16128 'Protoss 4 7 4 68 0 #f #f #f #f
       4200 1800 1600 800 0 0 0
       54 4200 0 0 54 4200 10 6
       #f #f #f #f #f 0 0.10
       (hasheq 'zealot 14 'stalker 10 'immortal 3 'colossus 2)
       (hasheq 'nexus 4 'warp-gate 8 'robotics-facility 2)))
    (define inp-zvp-4b
      (macro-step-input
       16128 'Zerg 'Protoss 520 280 142 186 0 8 55 18
       (hasheq 'hatchery 3 'hive 1 'extractor 7 'spawning-pool 1 'baneling-nest 1 'hydralisk-den 1 'lurker-den 1)
       (hasheq 'hatchery 3 'hive 1 'extractor 7 'spawning-pool 1 'baneling-nest 1 'hydralisk-den 1 'lurker-den 1)
       (hasheq 'drone 73 'queen 5 'zergling 24 'baneling 8 'hydralisk 10 'lurker 3 'overlord 18)
       #f '(metabolic-boost centrifical-hooks grooved-spines) '()
       (hasheq 'worker 55 'larva 8 'townhall-any 4)
       (hasheq) (hasheq) (hasheq) #f owm-4b-std #f (hasheq)))
    (define inp-pvz-4b
      (macro-step-input
       16128 'Protoss 'Zerg 520 260 140 186 0 0 54 18
       (hasheq 'nexus 4 'pylon 16 'assimilator 7 'warp-gate 10 'cybernetics-core 1 'twilight-council 1 'templar-archive 1 'robotics-facility 1)
       (hasheq 'nexus 4 'pylon 16 'assimilator 7 'warp-gate 10 'cybernetics-core 1 'twilight-council 1 'templar-archive 1 'robotics-facility 1)
       (hasheq 'probe 72 'zealot 14 'high-templar 4 'archon 3 'immortal 3)
       #f '(warp-gate-research charge psi-storm) '()
       (hasheq 'worker 54 'townhall-any 4)
       (hasheq) (hasheq) (hasheq) #f (struct-copy opponent-world-summary owm-4b-std [enemy-race 'Zerg]) #f (hasheq)))
    (define inp-tvz-4b
      (macro-step-input
       16128 'Terran 'Zerg 520 240 142 186 0 0 50 18
       (hasheq 'orbital-command 3 'planetary-fortress 1 'supply-depot 18 'refinery 7 'barracks 8 'factory 2 'starport 1)
       (hasheq 'orbital-command 3 'planetary-fortress 1 'supply-depot 18 'refinery 7 'barracks 8 'factory 2 'starport 1)
       (hasheq 'scv 68 'marine 28 'marauder 8 'siege-tank 4 'medivac 4)
       #f '(stimpack combat-shield) '()
       (hasheq 'worker 50 'townhall-any 4)
       (hasheq) (hasheq) (hasheq) #f (struct-copy opponent-world-summary owm-4b-std [enemy-race 'Zerg]) #f (hasheq)))
    (define goals-std-macro (goal-activations 0.65 0.55 0.60 0.65 0.55 0.65 0.40 0.55 0.05 0.20))
    (define w-zvp-4b (worker-expand-plan-worker-target (plan-worker-and-expand! st-w72 (make-resource-ledger inp-zvp-4b) inp-zvp-4b #f #:goals goals-std-macro)))
    (define w-pvz-4b (worker-expand-plan-worker-target (plan-worker-and-expand! st-w72 (make-resource-ledger inp-pvz-4b) inp-pvz-4b #f #:goals goals-std-macro)))
    (define w-tvz-4b (worker-expand-plan-worker-target (plan-worker-and-expand! st-w72 (make-resource-ledger inp-tvz-4b) inp-tvz-4b #f #:goals goals-std-macro)))
    (check! (and (>= w-zvp-4b 73) (<= w-zvp-4b 82)
                 (>= w-pvz-4b 73) (<= w-pvz-4b 82)
                 (>= w-tvz-4b 65) (<= w-tvz-4b 75)
                 (< w-tvz-4b w-pvz-4b))
            (format "W72-WS(2): Standard 4-base ZvP/PvZ settle in 73..82 & Terran MULE offset settles in 65..75 < PvZ (ZvP=~a PvZ=~a TvZ=~a)"
                    w-zvp-4b w-pvz-4b w-tvz-4b))

    ;; (c) 5-to-6-base undepleted high-turnover / split-map ZvP & PvZ with open supply & <1500M bank
    ;;     smoothly scale to 82..98+ workers (proving zero hardcoded 72/78/82/85 scalar ceiling!)
    (define owm-split-6b
      (opponent-world-summary
       18816 'Protoss 5 9 5 84 0 #f #f #f #f
       4800 2200 1600 1000 0 0 0
       62 4800 0 0 62 4800 12 8
       #f #f #f #f #f 0 0.12
       (hasheq 'zealot 20 'high-templar 4 'archon 4 'immortal 3)
       (hasheq 'nexus 5 'warp-gate 12 'robotics-facility 2 'templar-archive 1)))
    (define goals-high-econ (goal-activations 0.92 0.88 0.55 0.60 0.70 0.45 0.30 0.85 0.05 0.25))
    (define inp-zvp-5b
      (macro-step-input
       17920 'Zerg 'Protoss 640 310 156 200 0 10 64 21
       (hasheq 'hatchery 4 'hive 1 'extractor 8 'spawning-pool 1 'baneling-nest 1 'hydralisk-den 1)
       (hasheq 'hatchery 4 'hive 1 'extractor 8 'spawning-pool 1 'baneling-nest 1 'hydralisk-den 1)
       (hasheq 'drone 82 'queen 6 'zergling 36 'baneling 12 'hydralisk 10 'overlord 22)
       #f '(metabolic-boost centrifical-hooks grooved-spines adrenal-glands) '()
       (hasheq 'worker 64 'larva 10 'townhall-any 5)
       (hasheq) (hasheq) (hasheq) #f owm-split-6b #f (hasheq)))
    (define inp-pvz-5b
      (macro-step-input
       17920 'Protoss 'Zerg 680 280 154 200 0 0 62 21
       (hasheq 'nexus 5 'pylon 20 'assimilator 8 'warp-gate 12 'cybernetics-core 1 'twilight-council 1 'templar-archive 1)
       (hasheq 'nexus 5 'pylon 20 'assimilator 8 'warp-gate 12 'cybernetics-core 1 'twilight-council 1 'templar-archive 1)
       (hasheq 'probe 80 'zealot 22 'high-templar 6 'archon 3)
       #f '(warp-gate-research charge psi-storm) '()
       (hasheq 'worker 62 'townhall-any 5)
       (hasheq) (hasheq) (hasheq) #f (struct-copy opponent-world-summary owm-split-6b [enemy-race 'Zerg]) #f (hasheq)))
    (define inp-zvp-6b
      (macro-step-input
       19712 'Zerg 'Protoss 540 240 162 200 0 12 70 24
       (hasheq 'hatchery 5 'hive 1 'extractor 10 'spawning-pool 1 'baneling-nest 1 'hydralisk-den 1)
       (hasheq 'hatchery 5 'hive 1 'extractor 10 'spawning-pool 1 'baneling-nest 1 'hydralisk-den 1)
       (hasheq 'drone 90 'queen 6 'zergling 40 'baneling 14 'hydralisk 8 'overlord 24)
       #f '(metabolic-boost centrifical-hooks grooved-spines adrenal-glands) '()
       (hasheq 'worker 70 'larva 12 'townhall-any 6)
       (hasheq) (hasheq) (hasheq) #f owm-split-6b #f (hasheq)))
    (define w-zvp-5b (worker-expand-plan-worker-target (plan-worker-and-expand! st-w72 (make-resource-ledger inp-zvp-5b) inp-zvp-5b #f #:goals goals-high-econ)))
    (define w-pvz-5b (worker-expand-plan-worker-target (plan-worker-and-expand! st-w72 (make-resource-ledger inp-pvz-5b) inp-pvz-5b #f #:goals goals-high-econ)))
    (define w-zvp-6b (worker-expand-plan-worker-target (plan-worker-and-expand! st-w72 (make-resource-ledger inp-zvp-6b) inp-zvp-6b #f #:goals goals-high-econ)))
    (check! (and (>= w-zvp-5b 82) (<= w-zvp-5b 96)
                 (>= w-pvz-5b 82) (<= w-pvz-5b 95)
                 (>= w-zvp-6b 92) (<= w-zvp-6b 104)
                 (> w-zvp-6b w-zvp-5b))
            (format "W72-WS(3): 5-6b undepleted high-turnover ZvP/PvZ smoothly scales to 82..98+ upper Pro tail (ZvP5b=~a PvZ5b=~a ZvP6b=~a)"
                    w-zvp-5b w-pvz-5b w-zvp-6b))

    ;; (d) Continuous Endgame Supply & High-Bank Taper: >= 188 supply with >= 1400M + >= 700G bank tapers cleanly into 62..68
    (define inp-zvp-taper
      (struct-copy macro-step-input inp-zvp-5b
                   [minerals 2400]
                   [gas 1200]
                   [supply-used 190]))
    (define inp-tvz-taper
      (struct-copy macro-step-input inp-tvz-4b
                   [minerals 2500]
                   [gas 1250]
                   [supply-used 192]))
    (define w-zvp-taper (worker-expand-plan-worker-target (plan-worker-and-expand! st-w72 (make-resource-ledger inp-zvp-taper) inp-zvp-taper #f #:goals goals-high-econ)))
    (define w-tvz-taper (worker-expand-plan-worker-target (plan-worker-and-expand! st-w72 (make-resource-ledger inp-tvz-taper) inp-tvz-taper #f #:goals goals-std-macro)))
    (check! (and (>= w-zvp-taper 62) (<= w-zvp-taper 68)
                 (>= w-tvz-taper 62) (<= w-tvz-taper 68))
            (format "W72-WS(4): >=188-supply high-bank endgame taper reduces W* cleanly into 62..68 (ZvP=~a TvZ=~a)"
                    w-zvp-taper w-tvz-taper)))

  (printf "worker-saturation-policy-test: ~a/~a passed (~a failed) [avg=~a ms/step]\n"
          passed (+ passed failed) failed (/ (round (* avg-ms 10000.0)) 10000.0)))

(when (> failed 0)
  (exit 1))
