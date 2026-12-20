#lang racket/base

;; =============================================================================
;; Clean-Sheet Macro Engine Unit, Property & Economy Regression Suite
;; (`tests/macro-engine-test.rkt`)
;;
;; Verifies all Wave 2.1 invariants:
;;   1. 1,000-state Forward Feasibility Slack property fuzz (`0` reservation
;;      delay `eta_after <= eta_before + 1e-6`, `0` bare-CC Orbital starvation,
;;      disjoint Probe/Zealot slack commits during gas-bound Colossus wait).
;;   2. `G*` Stoichiometry Independence (`W*` swept `22 -> 80` produces `|dG*| <= 1`
;;      with zero step discontinuity, plus rich-geyser & mineral-starved checks).
;;   3. Supply Lead-Time Governor (`< 2.0%` supply-blocked frames across 10-min
;;      closed-loop Zerg, Terran, and Protoss rollouts + pre-16 BO yield).
;;   4. 5-Skew Continuous Physics Counter Matrix across Zerg, Terran, and Protoss
;;      (15/15 emergent counter selections with zero matchup boolean flags).
;;   5. Declarative Build-Order execution, `'produced-or-retire` monotonic tracking,
;;      destroyed prerequisite self-healing, addon swap, and legacy adapter.
;;   6. All 24 migrated macro & economy scenarios from `tools/tactics-unit-tester.rkt`.
;; =============================================================================

(require rackunit
         racket/list
         racket/math
         racket/set
         "../builds/schema.rkt"
         "../builds/registry.rkt"
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/plan/macro-ability-policy.rkt"
         "../lib/plan/pro-curves.rkt"
         "../lib/plan/endgame-supply-cycling.rkt"
         "../lib/plan/worker-saturation-policy.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/macro/tech-dag.rkt"
         "../lib/macro/resource-ledger.rkt"
         "../lib/macro/supply-governor.rkt"
         "../lib/macro/bo-executor.rkt"
         "../lib/macro/worker-and-expand-governor.rkt"
         (only-in "../lib/macro/proxy-dispatch.rkt" cancel-unplaced-proxies! prepare-proxy-staging!)
         "../lib/macro/counter-comp-solver.rkt"
         "../lib/macro/infra-scaler.rkt"
         "../lib/macro/engine.rkt"
         (only-in "../lib/neural/goal-cortex.rkt"
                  goal-activations
                  goal-larva-worker-fraction
                  goal-directive?
                  goal-directive-shadow-prices
                  goal-directive-flow-simplex)
         (only-in "../lib/sc2-placement.rkt" solve-pro-simcity-layout-placement select-uncamped-expansion-pad
                  placement-ground-bfs-dist-grid sc2-ground-bfs-dist-at)
         "../lib/headless-macro-sim.rkt")

;; Strict RackUnit pass/fail tracker so any failed check exits non-zero.
(define *macro-test-passed* 0)
(define *macro-test-failed* 0)
(define *orig-check-around* (current-check-around))
(current-check-around
 (lambda (chk)
   (with-handlers ([exn:test:check?
                    (lambda (e)
                      (set! *macro-test-failed* (add1 *macro-test-failed*))
                      (*orig-check-around* (lambda () (raise e))))]
                   [exn:fail?
                    (lambda (e)
                      (set! *macro-test-failed* (add1 *macro-test-failed*))
                      (raise e))])
     (chk)
     (set! *macro-test-passed* (add1 *macro-test-passed*)))))

;; The obvious off-path sites are flat, but separated by cliffs. A
;; northern shelf connects to the main through the central corridor.
(let ()
  (define home '(80.5 . 30.5))
  (define (terrain shelf?)
    (define (open x y)
      (if (or (<= 76 x 84)
              (and (<= 95 y 130) (or (<= 36 x 61) (<= 99 x 124)))
              (and shelf? (<= 32 x 80) (<= 146 y 162)))
          1 0))
    (define grids (hasheq 'width 160 'height 200 'pathing-ref open 'placement-ref open
                          'height-ref (lambda (_x _y) 128)))
    (hasheq 'map-grids grids 'our-ground-bfs (placement-ground-bfs-dist-grid grids home)))
  (define (stage! state obs buildings)
    (prepare-proxy-staging! state 'off-path-mid buildings obs home
                            '(80.5 . 50.5) '(80.5 . 170.5) '(80.5 . 150.5)))
  (define open-obs (terrain #t))
  (define closed-obs (terrain #f))
  (for ([buildings '((pylon robotics-facility) (barracks factory))])
    (define state (make-hasheq))
    (define bfs (hash-ref open-obs 'our-ground-bfs))
    (stage! state open-obs buildings)
    (define pt (hash-ref state 'proxy-xy #f))
    (check-true (and (pair? pt) (<= 146 (cdr pt) 162) (< (car pt) 60)))
    (check-not-false (and pt (sc2-ground-bfs-dist-at bfs (car pt) (cdr pt))))
    (check-false (hash-ref state 'proxy-in-base-redirect? #f))
    (define blocked (make-hasheq))
    (stage! blocked closed-obs buildings)
    (check-true (hash-ref blocked 'proxy-in-base-redirect? #f))
    (check-false (hash-ref blocked 'proxy-xy #f))))

(let ()
  (define walk #(walking-to-reveal nexus expand 17 0 94.5 143.5 400 0 100 16 #f))
  (define issued #(issued-build nexus expand 17 0 94.5 143.5 400 0 101 880 #f))
  (define proxy #(walking-to-reveal pylon build 21 0 94.5 143.5 100 0 100 16 #t))
  (define placed #(constructing pylon build 22 0 94.5 143.5 100 0 100 881 #t))
  (define orders (make-hash (list (cons 'third walk) (cons 'proxy proxy) (cons 'placed placed))))
  (define recalled '())
  (cancel-unplaced-proxies! orders (lambda _ #t) (lambda (id) (set! recalled (cons id recalled))))
  (check-equal? recalled '(21))
  (check-false (hash-has-key? orders 'proxy))
  (check-equal? (hash-ref orders 'placed) placed)
  (check-true (expansion-pad-claimed? 94 143 orders '() #f))
  (check-false (expansion-pad-claimed? 114 143 orders '() #f) "Another base is still available")
  (hash-remove! orders 'third)
  (check-false (expansion-pad-claimed? 94 143 orders (list proxy) #f))
  (check-true (expansion-pad-claimed? 94 143 orders (list issued) #f))
  (check-true (expansion-pad-claimed? 94 143 orders '() #(nexus 17 94.5 143.5 400 0 101))))

(let ()
  (define rejected (make-hash))
  (define site (cons 94 143))
  (define (loss bases)
    (record-fatal-expansion-walk! rejected bases 5308 94.0 143.0))
  (check-false (loss '()) "Leave emergency rebuilds available")
  (check-false (hash-has-key? rejected site))
  (check-false (loss '((72 . 171) (40 . 138))) "Another base can send a builder elsewhere")
  (check-equal? (hash-ref rejected site) (+ 5308 (SC2-SECONDS->FRAMES 45.0)))
  (hash-set! rejected site 8000)
  (check-equal? (loss '((72 . 171))) (SC2-SECONDS->FRAMES 20.0))
  (check-equal? (hash-ref rejected site) 8000 "Preserve a longer placement refusal"))

(let ()
  ;; Repeated dispatch to the same pad must not inherit progress from a
  ;; different builder. The scratch table belongs to one runtime.
  (define scratch (make-hasheq))
  (define pad (list 'hatchery 61 125))
  (define (expired? age distance [wid 7] [remote? #f] [key pad])
    (construction-walk-expired? scratch key wid 4028 (+ 4028 age) remote? distance))
  (check-false (expired? 4 28.0))
  (check-false (expired? 444 14.0))
  (check-false (expired? 452 13.9) "Keep an approaching Drone at the camera handoff")
  (check-false (expired? 516 6.0) "Keep progressing on the same approach")
  (check-true (expired? 520 10.0) "Release a builder pulled away from the site")
  (check-true (expired? 612 5.9) "Sub-tile jitter must not renew progress")
  (check-true (expired? 612 1.0 8) "A replacement has its own history")
  (check-true (expired? 452 #f) "Ordinary local structures keep the original timeout")
  (check-false (expired? 452 20.0 7 #t) "Remote builders keep the cross-map budget")
  (check-true (expired? 1012 1.0 7 #t))
  (check-true (expired? -4 10.0) "Rewound claims expire")
  (for ([kind '(hatchery nexus command-center)])
    (define key (list kind 80 90))
    (check-false (expired? 4 27.0 9 #f key))
    (check-true (expired? 452 27.0 9 #f key) "A stalled builder still rotates")
    (check-false (expired? 448 15.0 10 #f key))
    (check-false (expired? 452 12.0 10 #f key))
    (check-true (expired? 1012 1.0 10 #f key) "Even progress cannot extend the hard limit")))

(let ()
  (define (pick allowed)
    (call-with-values
     (lambda ()
       (select-uncamped-expansion-pad
        '((58.0 . 32.0) (82.0 . 32.0)) #t
        #:base-x 32.0 #:base-y 32.0 #:nat-x 58.0 #:nat-y 32.0
        #:third-x 82.0 #:third-y 32.0 #:enemy-x 158.0 #:enemy-y 158.0
        #:pad-available? (lambda (x _y) (member x allowed))))
     list))
  (check-equal? (pick '(82.0)) '(82.0 32.0) "Do not retry the refused natural")
  (check-equal? (pick '()) '(#f #f) "The default third also needs a valid site")
  (check-equal? (pick '(58.0 82.0)) '(58.0 32.0) "The natural is eligible after cooldown"))

;; -----------------------------------------------------------------------------
;; Test Fixture Builders
;; -----------------------------------------------------------------------------

(define (mk-step-input
         #:frame [frame 2688]
         #:race [race 'Terran]
         #:enemy-race [enemy-race 'Protoss]
         #:minerals [minerals 200]
         #:gas [gas 100]
         #:supply-used [supply-used 28]
         #:supply-cap [supply-cap 39]
         #:pending-supply [pending-supply 0]
         #:larva-count [larva-count 3]
         #:mineral-harvesters [mineral-harvesters 18]
         #:gas-harvesters [gas-harvesters 3]
         #:ready-bldgs [ready-bldgs (hasheq)]
         #:total-bldgs [total-bldgs #f]
         #:units [units (hasheq)]
         #:produced-units [produced-units #f]
         #:researched-upgrades [researched-upgrades '()]
         #:pending-upgrades [pending-upgrades '()]
         #:open-slots [open-slots (hasheq)]
         #:slot-next-free-sec [slot-next-free-sec (hasheq)]
         #:in-progress-etas-sec [in-progress-etas-sec (hasheq)]
         #:physical-refusals [physical-refusals #f]
         #:perception [perception #f]
         #:owm [owm #f]
         #:override-playbook [override-playbook #f]
         #:anchors-xy [anchors-xy (hasheq 'main (cons 32.0 32.0)
                                          'natural (cons 52.0 32.0)
                                          'wall (cons 44.0 34.0)
                                          'third (cons 72.0 32.0))])
  (macro-step-input
   frame
   race
   enemy-race
   minerals
   gas
   supply-used
   supply-cap
   pending-supply
   larva-count
   mineral-harvesters
   gas-harvesters
   ready-bldgs
   (or total-bldgs ready-bldgs)
   units
   produced-units
   researched-upgrades
   pending-upgrades
   open-slots
   slot-next-free-sec
   in-progress-etas-sec
   physical-refusals
   perception
   owm
   override-playbook
   anchors-xy))

(define (mk-owm-summary
         #:frame [frame 4500]
         #:enemy-race [enemy-race 'Protoss]
         #:confirmed-bases [confirmed-bases 2]
         #:confirmed-geysers [confirmed-geysers 2]
         #:happy-bases [happy-bases 2]
         #:est-workers [est-workers 34]
         #:workers-killed [workers-killed 0]
         #:stopped-expanding? [stopped-expanding? #f]
         #:unaccounted-min [unaccounted-min 0]
         #:unaccounted-gas [unaccounted-gas 0]
         #:believed-army-sup [believed-army-sup 12]
         #:believed-army-val [believed-army-val 900]
         #:imminent-sup [imminent-sup 8]
         #:prod-cnt [prod-cnt 3]
         #:hidden-gas-risk? [hidden-gas-risk? #f]
         #:req-aa? [req-aa? #f]
         #:req-det? [req-det? #f]
         #:siege-turtle-cnt [siege-turtle-cnt 0]
         #:known-units [known-units (hasheq)]
         #:known-bldgs [known-bldgs (hasheq)])
  (opponent-world-summary
   frame
   enemy-race
   confirmed-bases
   confirmed-geysers
   happy-bases
   est-workers
   workers-killed
   stopped-expanding?
   #f
   #f
   #f
   2000
   600
   800
   400
   200
   0
   0
   believed-army-sup
   believed-army-val
   unaccounted-min
   unaccounted-gas
   believed-army-sup
   believed-army-val
   imminent-sup
   prod-cnt
   hidden-gas-risk?
   req-aa?
   req-det?
   #f
   #f
   0
   siege-turtle-cnt
   known-units
   known-bldgs))

(define (mk-fp-unit tag sym x y
                    #:hp [hp 100.0]
                    #:max-hp [max-hp 100.0]
                    #:energy [energy 0.0]
                    #:cloak [cloak 0]
                    #:burrowed? [burrowed? #f]
                    #:flying? [flying? #f]
                    #:build-progress [build-progress 1.0])
  (hasheq 'id tag
          'tag tag
          'type sym
          'unit-type sym
          'x (exact->inexact x)
          'y (exact->inexact y)
          'z 8.0
          'hp (exact->inexact hp)
          'max-hp (exact->inexact max-hp)
          'energy (exact->inexact energy)
          'cloak cloak
          'burrowed? burrowed?
          'flying? flying?
          'build-progress (exact->inexact build-progress)))

(define (orders-have-sym? orders sym)
  (and (ormap (lambda (o) (eq? (macro-order-sym o) sym)) orders) #t))

(define (orders-count-for-sym orders sym)
  (for/sum ([o (in-list orders)] #:when (eq? (macro-order-sym o) sym))
    (macro-order-count o)))

(define (reservations-have-sym? reservations sym)
  (and (ormap (lambda (r) (eq? (ledger-request-id (ledger-reservation-req r)) sym))
              reservations)
       #t))

;; A Random opponent is scouted after the opening has already started.
;; Keep the same macro state and check the next decision in every matchup.
(let ()
  (define races '(Terran Protoss Zerg))
  (for* ([our races] [initial '(Random Unknown)] [revealed races])
    (define st (make-macro-engine-state))
    (define (step enemy frame)
      (define output
        (step-macro-engine!
         st (mk-step-input #:frame frame #:race our #:enemy-race enemy
                           #:minerals 50 #:gas 0 #:mineral-harvesters 12 #:gas-harvesters 0
                           #:supply-used 12 #:supply-cap 15
                           #:ready-bldgs (hasheq (race-expand-sym our) 1)
                           #:units (hasheq (race-worker-sym our) 12))))
      (bo-front-result-active-playbook (macro-step-output-bo-front output)))
    (define before (step initial 0))
    (define after (step revealed 1600))
    (check-eq? before (lookup-default-playbook our initial))
    (check-eq? after (lookup-default-playbook our revealed))
    (check-eq? (step revealed 1604) after)))

;; Scouting must respect deliberate plans, including a pinned default.
(let ()
  (define provisional (lookup-default-playbook 'Terran 'Random))
  (define (check-kept active #:override [override #f] #:branch [branch #f] #:handoff? [handoff? #f])
    (define st (make-macro-engine-state))
    (set-macro-engine-state-active-playbook! st active)
    (set-macro-engine-state-bo-branched-reason! st branch)
    (set-macro-engine-state-bo-handoff-active?! st handoff?)
    (define-values (_world _scouts)
      (build-bo-eval-world-and-scouts
       st (mk-step-input #:frame 1600 #:race 'Terran #:enemy-race 'Terran
                         #:override-playbook override)))
    (check-eq? (macro-engine-state-active-playbook st) active))
  (check-kept provisional #:override provisional)
  (check-kept provisional #:branch 'cheese-rush-defend)
  (check-kept provisional #:handoff? #t)
  (check-kept (car (list-playbooks-for-matchup 'TvZ #:cheese? #t)))
  (check-kept (struct-copy bo-playbook provisional [id 'custom])))

;; Replay 5208351 at 14:31. Isolate the gas-starved Starports from
;; worker transfers by keeping the same saturation target in both cases.
(let ()
  (define (scv-input idle heavy)
    (define frame (SC2-SECONDS->FRAMES 871))
    (define rdy (hasheq 'orbital-command 3 'planetary-fortress 1 'command-center 1
                        'barracks 6 'barracks-techlab 4 'barracks-reactor 2 'factory 2 'factory-techlab 1
                        'starport 2 'starport-techlab 1 'starport-reactor 1 'engineering-bay 2 'armory 2
                        'supply-depot 10 'refinery 6))
    (mk-step-input #:frame frame #:race 'Terran #:enemy-race 'Terran
                   #:minerals 198 #:gas 24 #:supply-used 99 #:supply-cap 155
                   #:mineral-harvesters 63 #:gas-harvesters 3
                   #:ready-bldgs rdy
                   #:open-slots (hasheq 'worker 48 'townhall-any idle 'townhall-bare 0
                                        'barracks-reactor 0 'barracks-techlab 0 'factory-bare 0 'factory-naked 0
                                        'factory-techlab 0 'starport-reactor (* 2 heavy) 'starport-techlab heavy)
                   #:units (hasheq 'scv 66 'marine 2 'marauder 4 'hellion 4 'siege-tank 1)
                   #:anchors-xy (hasheq 'optimal-mineral-slots 64 'live-mining-bases 5
                                        'main '(32.0 . 32.0) 'natural '(52.0 . 32.0))))
  (define (scv-count idle heavy)
    (define st (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st #t)
    (define out (step-macro-engine! st (scv-input idle heavy)))
    (check-true (> (macro-step-output-worker-target out) 66))
    (orders-count-for-sym (macro-step-output-orders out) 'scv))
  (check-true (positive? (scv-count 4 0)))
  (check-equal? (scv-count 4 1) 1 "Pace a worker while neither aircraft is affordable")
  (check-equal? (scv-count 0 1) 0 "Busy town halls cannot train an SCV"))

;; Keep the army total fixed and move the same units across the map.
;; Both the build order and the expansion governor can fund this Nexus.
(let ()
  (define (one-base-defense near enemies minerals #:unfinished? [unfinished? #f])
    (define frame (SC2-SECONDS->FRAMES 300))
    (define total 9)
    (define fp
      (build-frame-perception
       frame
       (for/list ([i (in-range total)])
         (mk-fp-unit (+ 1000 i) 'stalker (if (< i near) 38.0 98.0) (+ 34.0 i)
                     #:build-progress (if (and unfinished? (>= i 3)) 0.5 1.0)))
       (list (mk-fp-unit 2000 'nexus 32.0 32.0))
       (for/list ([i (in-range enemies)])
         (mk-fp-unit (+ 3000 i) 'zealot (+ 37.0 i) 33.0))
       '() #:race 'Protoss #:minerals minerals #:vespene 200
       #:supply-used (+ 22 (* 2 total)) #:supply-cap 62))
    (define inp
      (mk-step-input #:frame frame #:race 'Protoss #:enemy-race 'Protoss
                     #:minerals minerals #:gas 200
                     #:supply-used (+ 22 (* 2 total)) #:supply-cap 62
                     #:ready-bldgs (hasheq 'nexus 1 'pylon 6 'warp-gate 2 'cybernetics-core 1
                                           'robotics-facility 1 'assimilator 2)
                     #:units (hasheq 'probe 22 'stalker total)
                     #:mineral-harvesters 16 #:gas-harvesters 6
                     #:open-slots (hasheq 'worker 16 'townhall-any 1 'warp-gate 2 'robotics-facility 1)
                     #:researched-upgrades '(warp-gate-research) #:perception fp))
    (step-macro-engine! (make-macro-engine-state) inp))
  (define (expanding? result)
    (or (orders-have-sym? (macro-step-output-orders result) 'nexus)
        (reservations-have-sym? (macro-step-output-reservations result) 'nexus)))
  (for ([bank '(210 500)])
    (define split (one-base-defense 3 6 bank))
    (check-false (expanding? split) "No expansion order or savings during a local breach")
    (check-true (orders-have-sym? (macro-step-output-orders split) 'zealot)
                "Use the freed minerals for reinforcements in the same step")
    (check-true (expanding? (one-base-defense 9 6 bank)) "Nearby reinforcements restore safety")
    (check-false (expanding? (one-base-defense 9 6 bank #:unfinished? #t))
                 "Unfinished warp-ins cannot cover the ramp")
    (check-true (expanding? (one-base-defense 3 2 bank)) "Minor harassment allows expansion")))

;; After a proxy fails, two unscouted expansions can look like a three-base
;; opponent. The army we saw at 6:45 already outnumbers our defenders.
(let ()
  (define (third-step bank #:bases [bases 2] #:known [known 13] #:stalkers [stalkers 4])
    (define frame (SC2-SECONDS->FRAMES 405))
    (define model (make-opponent-world-model 'Terran))
    (define owm
      (step-opponent-world-model! model
       (hasheq 'frame frame 'enemy-race 'Terran 'our-race 'Protoss
               'base-x 32.0 'base-y 32.0 'enemy-x 160.0 'enemy-y 160.0
               'expansion-pads (list (cons 146.0 160.0) (cons 132.0 160.0) (cons 118.0 160.0))
               'enemy-buildings
               (for/list ([u '(command-center barracks barracks barracks factory starport)] [i (in-naturals)])
                 (hasheq 'id (+ 100 i) 'type u 'x 160.0 'y (- 160.0 (* 5 i)) 'build-progress 1.0 'hp 1000))
               'enemy-units
               (for/list ([i (in-range known)])
                 (hasheq 'id (+ 200 i) 'type 'marauder 'x (+ 95.0 i) 'y 95.0 'hp 125)))))
    (check-equal? (owm-estimated-enemy-bases owm) 3)
    (check-equal? (opponent-world-summary-confirmed-bases owm) 1)
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame frame #:race 'Protoss #:enemy-race 'Terran
                    #:minerals bank #:gas 547 #:supply-used (+ 54 (* 2 stalkers)) #:supply-cap 86
                    #:mineral-harvesters 33 #:gas-harvesters 9
                    #:ready-bldgs (hasheq 'nexus bases 'warp-gate 4 'pylon 8 'assimilator 3
                                          'cybernetics-core 1 'robotics-facility 1 'shield-battery 1)
                    #:researched-upgrades '(warp-gate-research)
                    #:units (hasheq 'probe 42 'stalker stalkers 'immortal 1 'sentry 1 'observer 1 'oracle 1)
                    #:open-slots (hasheq 'worker 42 'townhall-any bases 'warp-gate 4 'robotics-facility 1)
                    #:override-playbook (lookup-playbook-by-id 'pvt-proxy-4gate-zealot-stalker)
                    #:owm owm)))
  (define (ordered? out sym) (orders-have-sym? (macro-step-output-orders out) sym))
  (define tight (third-step 445))
  (define funded (third-step 800))
  (for ([out (list (third-step 295) tight funded)])
    (check-equal? (macro-step-output-target-bases out) 2)
    (check-false (ordered? out 'nexus))
    (check-false (reservations-have-sym? (macro-step-output-reservations out) 'nexus)))
  (check-true (ordered? tight 'immortal))
  (check-false (ordered? tight 'robotics-bay))
  (check-true (ordered? funded 'immortal))
  (check-true (ordered? funded 'robotics-bay))
  (for ([out (list (third-step 445 #:bases 1) (third-step 800 #:known 0)
                   (third-step 800 #:stalkers 10) (third-step 1200))])
    (check-true (ordered? out 'nexus)
                "Allow natural recovery, unseen forces, restored parity and surplus funds")))

(let ()
  (define opening (lookup-playbook-by-id 'zvp-12pool-ling-flood))
  (define (pool-step lings bank #:blocked? [blocked? #f] #:bases [bases 1])
    (define frame (SC2-SECONDS->FRAMES 77.0))
    (define u (hasheq 'drone 14 'overlord 2 'zergling lings))
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame frame #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals bank #:gas 0 #:supply-used (+ 14 (quotient lings 2))
                    #:supply-cap 22 #:mineral-harvesters 14 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'hatchery 1 'spawning-pool 1)
                    #:total-bldgs (hasheq 'hatchery bases 'spawning-pool 1)
                    #:units u #:produced-units u #:larva-count 2
                    #:open-slots (hasheq 'worker 14 'townhall 1 'townhall-any 1 'larva 2)
                    #:physical-refusals (and blocked? (hasheq 'hatchery (+ frame 100)))
                    #:override-playbook opening)))
  (define first-wave (pool-step 0 300))
  (check-true (orders-have-sym? (macro-step-output-orders first-wave) 'zergling))
  (check-false (orders-have-sym? (macro-step-output-orders first-wave) 'queen))
  (check-true (reservations-have-sym? (macro-step-output-reservations first-wave) 'hatchery))
  (check-true (orders-have-sym? (macro-step-output-orders (pool-step 6 300)) 'hatchery)
              "The natural can start while the last four Zerglings await larvae")
  (for ([out (list (pool-step 6 450 #:blocked? #t) (pool-step 6 450 #:bases 2))])
    (check-true (orders-have-sym? (macro-step-output-orders out) 'queen))
    (check-false (orders-have-sym? (macro-step-output-orders out) 'hatchery))
    (check-false (reservations-have-sym? (macro-step-output-reservations out) 'hatchery))))

;; Replay cases: a Reaper and an Orbital are in production with one Depot.
;; The next 100 minerals should go to the wall first only if safety requires it.
(let ()
  (define rdy (hasheq 'command-center 1 'barracks 1 'refinery 1 'supply-depot 1))
  (define tot (hash-set rdy 'orbital-command 1))
  (define (opening enemy #:bases [bases 2] #:used [used 21] #:sec [sec 102]
                   #:bank [bank 400] #:units [units (hasheq)] #:blocked? [blocked? #f]
                   #:slots [slots (hasheq 'townhall 15.0 'barracks 17.0)]
                   #:total [total tot] #:pb [pb #f])
    (define frame (SC2-SECONDS->FRAMES sec))
    (define build (or pb (if (eq? enemy 'Zerg) 'TvZ-REAPER-FE-111-BIO-TANK 'TvP-REAPER-FE-3RAX-STIM)))
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame frame #:race 'Terran #:enemy-race enemy
                    #:minerals bank #:gas 45 #:supply-used used #:supply-cap 23
                    #:mineral-harvesters (- used 4) #:gas-harvesters 3
                    #:ready-bldgs rdy #:total-bldgs total
                    #:units (hasheq 'scv (sub1 used) 'reaper 1)
                    #:open-slots (hasheq 'worker 12 'townhall 0 'townhall-bare 0 'barracks 0 'barracks-naked 0)
                    #:slot-next-free-sec slots
                    #:physical-refusals (and blocked? (hasheq 'command-center (+ frame 100)))
                    #:owm (mk-owm-summary #:frame frame #:enemy-race enemy #:confirmed-bases bases
                                          #:happy-bases bases #:prod-cnt 1 #:known-units units
                                          #:believed-army-sup 0 #:believed-army-val 0)
                    #:override-playbook (lookup-playbook-by-id build))))
  (define (depot? out) (orders-have-sym? (macro-step-output-orders out) 'supply-depot))
  (for ([enemy '(Protoss Zerg)] [deadline '(111 114)])
    (for ([used '(20 21)])
      (define out (opening enemy #:used used))
      (check-true (orders-have-sym? (macro-step-output-orders out) 'command-center))
      (check-false (depot? out)))
    (define saving (opening enemy #:bank 330))
    (check-true (reservations-have-sym? (macro-step-output-reservations saving) 'command-center))
    (check-false (depot? saving))
    (check-true (depot? (opening enemy #:sec deadline)) "Release the Depot on schedule")
    (check-true (depot? (opening enemy #:used 22)) "One free supply needs a Depot now")
    (check-true (depot? (opening enemy #:slots (hasheq 'townhall 0.0 'barracks 0.0)))
                "Both producers can start multiple units before a Depot finishes")
    (check-true (depot? (opening enemy #:slots (hasheq 'townhall 15.0)))
                "A missing Barracks timer cannot justify delaying supply")
    (check-true (depot? (opening enemy #:slots (hasheq)))
                "Keep the normal safety margin when queue timings are unavailable")
    (check-false (depot? (opening enemy #:slots (hasheq 'townhall-bare 15.0 'barracks-naked 17.0)))
                 "The simulator reports the same queues by producer slot")
    (check-true (depot? (opening enemy #:blocked? #t)) "Do not wait on a blocked natural")
    (check-true (depot? (opening enemy #:total (hash-set tot 'barracks 2))) "Respect parallel production"))
  (check-true (depot? (opening 'Zerg #:bases 1)) "Wall until the second Hatchery is scouted")
  (check-true (depot? (opening 'Zerg #:units (hasheq 'zergling 6))) "A two-base early pool still needs a wall")
  (check-true (depot? (opening 'Protoss #:pb 'tvp-1base-2gas-cyclone)) "Keep the cheese supply schedule"))

;; =============================================================================
;; Suite 1: 1,000-State Forward Feasibility Slack Fuzz & Disjoint Slot Proofs
;; =============================================================================

(printf "[1/6] Running 1,000-state Forward Feasibility Slack property fuzz...\n")

(let ([prng (vector->pseudo-random-generator '#(20261201 99182 77411 314159 271828 161803))]
      [races '#(Zerg Terran Protoss)]
      [slots '#(worker larva townhall-any townhall-bare barracks-reactor barracks-techlab
                factory-techlab starport-reactor gateway warp-gate robotics-facility stargate)]
      [tiers '#(T1-core T2-macro T3-scaling)]
      [delay-violations 0]
      [commits-tested 0])
  (define (rand-int lo hi)
    (+ lo (random (- (add1 hi) lo) prng)))
  (for ([trial (in-range 1000)])
    (define race (vector-ref races (rand-int 0 2)))
    (define m0 (rand-int 0 700))
    (define g0 (rand-int 0 450))
    (define sup-used (rand-int 14 160))
    (define sup-cap (min 200 (+ sup-used (rand-int 0 24))))
    (define mw (rand-int 6 52))
    (define gw (rand-int 0 15))
    (define bare-th (rand-int 0 2))
    (define any-th (+ bare-th (rand-int 0 3)))
    (define wg-cnt (rand-int 0 4))
    (define gw-cnt (+ wg-cnt (rand-int 0 3)))
    (define open-ht
      (hasheq 'worker (max 1 mw)
              'larva (rand-int 0 10)
              'townhall-bare bare-th
              'townhall-any any-th
              'barracks-reactor (rand-int 0 4)
              'barracks-techlab (rand-int 0 2)
              'factory-techlab (rand-int 0 2)
              'starport-reactor (rand-int 0 2)
              'warp-gate wg-cnt
              'gateway gw-cnt
              'robotics-facility (rand-int 0 2)
              'stargate (rand-int 0 2)))
    (define next-free-ht
      (for/hasheq ([s (in-vector slots)])
        (values s (* 0.5 (exact->inexact (rand-int 0 14))))))
    (define inp
      (mk-step-input #:frame (* 16 (add1 trial))
                     #:race race
                     #:minerals m0
                     #:gas g0
                     #:supply-used sup-used
                     #:supply-cap sup-cap
                     #:mineral-harvesters mw
                     #:gas-harvesters gw
                     #:ready-bldgs (hasheq 'command-center (max 1 bare-th)
                                           'orbital-command (max 0 (- any-th bare-th))
                                           'nexus (max 1 any-th)
                                           'hatchery (max 1 any-th))
                     #:open-slots open-ht
                     #:slot-next-free-sec next-free-ht))
    (define ledger (make-resource-ledger inp))

    ;; Seed 1..3 hierarchical reservations
    (define k-res (rand-int 1 3))
    (for ([j (in-range k-res)])
      (define r-slot (vector-ref slots (rand-int 0 (sub1 (vector-length slots)))))
      (define r-req
        (ledger-request (string->symbol (format "res-~a-~a" trial j))
                        'bo
                        (if (= j 0) 'T1-core 'T2-macro)
                        (if (eq? r-slot 'worker) 'build 'train)
                        (* 25 (rand-int 1 14))
                        (* 25 (rand-int 0 8))
                        (rand-int 0 4)
                        r-slot
                        (if (eq? r-slot 'worker) 0.0 (exact->inexact (rand-int 8 36)))
                        1
                        #f
                        'fuzz-res))
      (ledger-reserve! ledger r-req))

    (define before-res (recompute-reservations-etas ledger))
    (define c-slot (vector-ref slots (rand-int 0 (sub1 (vector-length slots)))))
    (define c-cnt (rand-int 1 3))
    (define c-unit-m (* 25 (rand-int 1 8)))
    (define c-unit-g (* 25 (rand-int 0 6)))
    (define c-unit-s (rand-int 0 3))
    (define cand-req
      (ledger-request 'fuzz-cand
                      'counter-comp
                      (vector-ref tiers (rand-int 0 2))
                      (if (eq? c-slot 'worker) 'build 'train)
                      (* c-cnt c-unit-m)
                      (* c-cnt c-unit-g)
                      (* c-cnt c-unit-s)
                      c-slot
                      (if (eq? c-slot 'worker) 0.0 (exact->inexact (rand-int 6 32)))
                      c-cnt
                      #f
                      'fuzz-commit))
    (define committed (ledger-try-commit! ledger cand-req))
    (when committed
      (set! commits-tested (add1 commits-tested))
      (define after-res (resource-ledger-reservations ledger))
      (for ([rb (in-list before-res)]
            [ra (in-list after-res)])
        (define eb (ledger-reservation-eta-fund-sec rb))
        (define ea (ledger-reservation-eta-fund-sec ra))
        (when (> ea (+ eb 1e-6))
          (set! delay-violations (add1 delay-violations))))))

  (check-equal? delay-violations 0 "Zero reservation funding delays across 1,000 randomized trials")
  (check-true (> commits-tested 150) "Substantial fraction of randomized trials exercised slack commits"))

;; Explicit Bare-CC Orbital Starvation & Colossus Slack Proofs
(let ()
  ;; Case A: 1 bare CC (110M, r_M ~ 15.5/s), Barracks ready -> OC reserved at ~2.6s; SCV (12s slot) MUST wait!
  (define inp-1cc
    (mk-step-input #:race 'Terran
                   #:minerals 110
                   #:gas 0
                   #:mineral-harvesters 16
                   #:gas-harvesters 0
                   #:ready-bldgs (hasheq 'command-center 1 'supply-depot 1 'barracks 1)
                   #:open-slots (hasheq 'townhall-bare 1 'townhall-any 1 'worker 16)))
  (define led-1cc (make-resource-ledger inp-1cc))
  (define oc-node (lookup-sc2-tech-node 'orbital-command))
  (define scv-node (lookup-sc2-tech-node 'scv))
  (define oc-req
    (ledger-request 'orbital-command 'worker-expand 'T1-core 'morph-bldg
                    150 0 0 'townhall-bare (tech-node-slot-duration-sec oc-node) 1 #f 'morph-oc))
  (check-false (ledger-try-commit! led-1cc oc-req))
  (check-not-false (ledger-reserve! led-1cc oc-req))
  (define scv-req
    (ledger-request 'scv 'worker-expand 'T2-macro 'train
                    50 0 1 'townhall-any (tech-node-slot-duration-sec scv-node) 1 #f 'train-scv))
  (check-false (ledger-try-commit! led-1cc scv-req)
               "Bare CC SCV (12s duration) must NOT lock bare CC or starve Orbital Command")

  ;; Case B: Colossus (300M/200G on robotics-facility) at M=260, G=80 with 22 mineral workers + 6 gas workers
  ;; eta_col = (200 - 80) / 5.4 = 22.2s -> >350M mineral slack! Disjoint Probe & Zealot commit; Stalker blocked!
  (define inp-col
    (mk-step-input #:race 'Protoss
                   #:minerals 260
                   #:gas 80
                   #:supply-used 52
                   #:supply-cap 78
                   #:mineral-harvesters 22
                   #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 5 'gateway 2 'cybernetics-core 1
                                         'robotics-facility 1 'robotics-bay 1 'assimilator 2)
                   #:open-slots (hasheq 'townhall-any 1 'gateway 1 'robotics-facility 1 'worker 22)))
  (define led-col (make-resource-ledger inp-col))
  (define col-node (lookup-sc2-tech-node 'colossus))
  (define col-req
    (ledger-request 'colossus 'counter-comp 'T1-core 'train
                    300 200 6 'robotics-facility (tech-node-slot-duration-sec col-node) 1 #f 'colossus))
  (define eta0 (ledger-reservation-eta-fund-sec (ledger-reserve! led-col col-req)))
  (define probe-req
    (ledger-request 'probe 'worker-expand 'T2-macro 'train 50 0 1 'townhall-any 12.0 1 #f 'probe))
  (define zealot-req
    (ledger-request 'zealot 'counter-comp 'T2-macro 'train 100 0 2 'gateway 27.0 1 #f 'zealot))
  (define stalker-req
    (ledger-request 'stalker 'counter-comp 'T2-macro 'train 125 50 2 'gateway 30.0 1 #f 'stalker))
  (check-false (ledger-try-commit! led-col stalker-req) "Stalker (50G) blocked by Colossus gas horizon")
  (check-not-false (ledger-try-commit! led-col probe-req) "Disjoint Probe commits out of mineral slack")
  (check-not-false (ledger-try-commit! led-col zealot-req) "Disjoint Zealot commits out of mineral slack")
  (define eta1 (ledger-reservation-eta-fund-sec (car (resource-ledger-reservations led-col))))
  (check-true (<= eta1 (+ eta0 1e-6)) "Colossus ETA completely undelayed after Probe + Zealot commits"))

;; =============================================================================
;; Suite 2: G* Gas Stoichiometry Independence Test
;; =============================================================================

(printf "[2/6] Running G* Stoichiometry Independence & Rich-Geyser checks...\n")

(for ([race (in-list '(Zerg Terran Protoss))])
  (define rdy
    (case race
      [(Zerg)    (hasheq 'hatchery 2 'lair 1 'extractor 3 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1)]
      [(Protoss) (hasheq 'nexus 2 'assimilator 3 'gateway 4 'cybernetics-core 1 'robotics-facility 1)]
      [else      (hasheq 'command-center 1 'orbital-command 1 'refinery 3 'barracks 3
                         'barracks-techlab 1 'barracks-reactor 2 'factory 1 'factory-techlab 1)]))
  (define comp
    (case race
      [(Zerg)    (hasheq 'roach 0.45 'hydralisk 0.40 'zergling 0.15)]
      [(Protoss) (hasheq 'stalker 0.45 'immortal 0.30 'zealot 0.25)]
      [else      (hasheq 'marine 0.50 'marauder 0.25 'siege-tank 0.25)]))
  (define g-stars
    (for/list ([w-cap (in-range 22 82 2)])
      ;; Sweep policy worker-target across 22..80 via override handoff worker-cap at fixed live state
      (define pb
        (bo-playbook 'test-stoich 'TvP race "stoich" 'macro-3base "stoich" '()
                     (bo-energy-hints '() #t 'immediate 0.0 'inject-first-then-creep)
                     '()
                     (bo-handoff-spec '(all-steps-started?) comp '() '() w-cap 9999.0 5)
                     #f))
      (define st (make-macro-engine-state))
      (define inp
        (mk-step-input #:frame 5000
                       #:race race
                       #:minerals 180
                       #:gas 90
                       #:supply-used 62
                       #:supply-cap 86
                       #:mineral-harvesters 28
                       #:gas-harvesters 6
                       #:ready-bldgs rdy
                       #:override-playbook pb))
      (define out (step-macro-engine! st inp))
      (flow-stoichiometry-report-target-gas-workers (macro-step-output-flow-report out))))
  (define min-g (apply min g-stars))
  (define max-g (apply max g-stars))
  (check-true (<= (- max-g min-g) 1)
              (format "~a G* drift across W*=22..80 was ~a..~a (must be <= 1)" race min-g max-g))
  (check-true (> min-g 0) (format "~a G* must be positive for gas-consuming comp" race)))

;; Rich geyser yields 2x gas -> requires fewer or equal gas workers than standard geysers
(let ()
  (define inp-std
    (mk-step-input #:race 'Terran #:minerals 150 #:gas 60
                   #:mineral-harvesters 24 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'orbital-command 2 'refinery 2 'barracks 3 'factory 1 'factory-techlab 1)))
  (define led-std (make-resource-ledger inp-std #:rich-geysers 0))
  (define led-rich (make-resource-ledger inp-std #:rich-geysers 2))
  (define cm (hasheq 'marine 0.50 'siege-tank 0.50))
  (define g-std (flow-stoichiometry-report-target-gas-workers
                 (compute-flow-stoichiometry led-std inp-std #:comp-mix cm #:rich-geysers 0)))
  (define g-rich (flow-stoichiometry-report-target-gas-workers
                  (compute-flow-stoichiometry led-rich inp-std #:comp-mix cm #:rich-geysers 2)))
  (check-true (< g-rich g-std) "Rich Vespene 2.0x yield lowers required gas harvesters"))

;; =============================================================================
;; Suite 3: Supply Lead-Time Governor (< 2.0% Supply Block Rollout Across Z/T/P)
;; =============================================================================

(printf "[3/6] Running 10-minute closed-loop Supply Governor rollouts across Z/T/P...\n")

;; Pre-16 BO supply yield check
(let ()
  (define step-14-dep
    (bo-step 0 'build 'supply-depot 1 'live-or-in-progress
             (bo-trigger 'supply 14 #f #f) '() 'worker
             (make-bo-step-directives #f 0 #f 'main #f #f)))
  (define pb-14
    (bo-playbook 'tvz-14 'TvZ 'Terran "14-depot" 'macro-3base "14 depot"
                 (list step-14-dep)
                 (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep)
                 '()
                 (bo-handoff-spec '(all-steps-started?) (hasheq 'marine 1.0) '() '() #f 0.0 #f)
                 #f))
  (define st (make-macro-engine-state))
  (define inp-13
    (mk-step-input #:frame 112 #:race 'Terran #:minerals 100 #:gas 0
                   #:supply-used 13 #:supply-cap 15
                   #:mineral-harvesters 13 #:gas-harvesters 0
                   #:ready-bldgs (hasheq 'command-center 1)
                   #:override-playbook pb-14))
  (define out-13 (step-macro-engine! st inp-13))
  (check-false (orders-have-sym? (macro-step-output-orders out-13) 'supply-depot)
               "At 13/15 supply, Supply Governor yields to 14-Depot BO trigger"))

;; Closed-loop 10-minute (0:00 -> 10:00 = 13,440 frames) simulation per race
(define (run-10min-supply-rollout race enemy-race)
  (define st (make-macro-engine-state))
  (define minerals 50.0)
  (define gas 0.0)
  (define rdy-bldgs (make-hasheq))
  (define units (make-hasheq))
  (define pending-tasks '()) ;; list of (vector complete-frame kind sym count sup-gain)

  (hash-set! rdy-bldgs (race-expand-sym race) 1)
  (hash-set! units (race-worker-sym race) 12)
  (when (eq? race 'Zerg)
    (hash-set! units 'overlord 1))

  (define total-steps 0)
  (define blocked-steps 0)

  (for ([frame (in-range 0 13440 8)])
    ;; 1. Complete finished in-progress tasks
    (define still-pending '())
    (for ([t (in-list pending-tasks)])
      (if (<= (vector-ref t 0) frame)
          (let ([k (vector-ref t 1)]
                [sym (vector-ref t 2)]
                [cnt (vector-ref t 3)])
            (case k
              [(bldg morph-bldg)
               (when (and (eq? k 'morph-bldg) (eq? sym 'orbital-command))
                 (hash-set! rdy-bldgs 'command-center
                            (max 0 (sub1 (hash-ref rdy-bldgs 'command-center 0)))))
               (when (and (eq? k 'morph-bldg) (eq? sym 'lair))
                 (hash-set! rdy-bldgs 'hatchery
                            (max 0 (sub1 (hash-ref rdy-bldgs 'hatchery 0)))))
               (hash-set! rdy-bldgs sym (+ cnt (hash-ref rdy-bldgs sym 0)))]
              [(unit)
               (define spawned (* cnt (sc2-unit-spawn-count sym)))
               (hash-set! units sym (+ spawned (hash-ref units sym 0)))]
              [else (void)]))
          (set! still-pending (cons t still-pending))))
    (set! pending-tasks still-pending)

    ;; 2. Compute current totals, busy slots, supply, and income over 8 frames (0.357s)
    (define tot-bldgs (hash-copy rdy-bldgs))
    (define tot-units (hash-copy units))
    (define busy-slots (make-hasheq))
    (define pend-sup 0)
    (for ([t (in-list pending-tasks)])
      (define k (vector-ref t 1))
      (define sym (vector-ref t 2))
      (define cnt (vector-ref t 3))
      (define tslot (vector-ref t 5))
      (when (eq? sym (race-supply-sym race))
        (set! pend-sup (+ pend-sup (vector-ref t 4))))
      (unless (memq tslot '(worker larva))
        (hash-set! busy-slots tslot (+ cnt (hash-ref busy-slots tslot 0))))
      (case k
        [(bldg)
         (hash-set! tot-bldgs sym (+ cnt (hash-ref tot-bldgs sym 0)))]
        [(morph-bldg)
         (hash-set! tot-bldgs sym (+ cnt (hash-ref tot-bldgs sym 0)))]
        [(unit)
         (hash-set! tot-units sym (+ (* cnt (sc2-unit-spawn-count sym))
                                     (hash-ref tot-units sym 0)))]
        [else (void)]))

    (define r-bases (count-equivalent-structures rdy-bldgs (race-expand-sym race)))
    (define r-geysers (hash-ref rdy-bldgs (race-geyser-sym race) 0))
    (define w-alive (hash-ref units (race-worker-sym race) 12))
    (define gw (min (* 3 r-geysers) (max 0 (quotient w-alive 4))))
    (define mw (max 0 (- w-alive gw)))
    (define dt (/ 8.0 SC2-FASTER-FPS))
    (define-values (mr gr)
      (compute-live-income-rates mw gw
                                 #:ready-bases (max 1 r-bases)
                                 #:active-mules (hash-ref rdy-bldgs 'orbital-command 0)
                                 #:ready-geysers r-geysers))
    (set! minerals (+ minerals (* mr dt)))
    (set! gas (+ gas (* gr dt)))

    (define sup-cap
      (min 200
           (+ (case race
                [(Zerg) (+ (* 6 (count-equivalent-structures rdy-bldgs 'hatchery))
                           (* 8 (hash-ref units 'overlord 0))
                           (* 8 (hash-ref units 'overseer 0)))]
                [(Protoss) (+ (* 15 (hash-ref rdy-bldgs 'nexus 0))
                              (* 8 (hash-ref rdy-bldgs 'pylon 0)))]
                [else (+ (* 15 (count-equivalent-structures rdy-bldgs 'command-center))
                         (* 8 (hash-ref rdy-bldgs 'supply-depot 0)))]))))
    (define sup-used
      (for/sum ([(u cnt) (in-hash tot-units)])
        (define n (lookup-sc2-tech-node u))
        (if n
            (inexact->exact (ceiling (* (/ (exact->inexact cnt) (sc2-unit-spawn-count u))
                                        (sc2-tech-node-supply-cost n))))
            0)))
    (when (and (< sup-cap 200) (>= sup-used sup-cap) (>= minerals 100.0))
      (set! blocked-steps (add1 blocked-steps)))
    (set! total-steps (add1 total-steps))

    ;; Deduct busy queues from default open slots so facilities respect LotV cycle times
    (define base-inp
      (mk-step-input #:frame frame
                     #:race race
                     #:enemy-race enemy-race
                     #:minerals (inexact->exact (floor minerals))
                     #:gas (inexact->exact (floor gas))
                     #:supply-used sup-used
                     #:supply-cap sup-cap
                     #:pending-supply pend-sup
                     #:larva-count (if (eq? race 'Zerg) (max 1 (* 2 (max 1 r-bases))) 0)
                     #:mineral-harvesters mw
                     #:gas-harvesters gw
                     #:ready-bldgs (for/hasheq ([(k v) (in-hash rdy-bldgs)]) (values k v))
                     #:total-bldgs (for/hasheq ([(k v) (in-hash tot-bldgs)]) (values k v))
                     #:units (for/hasheq ([(k v) (in-hash tot-units)]) (values k v))))
    (define tmp-led (make-resource-ledger base-inp))
    (define cur-open
      (for/hasheq ([(s cnt) (in-hash (resource-ledger-open-slots tmp-led))])
        (define b
          (cond
            [(eq? s 'townhall-any)
             (+ (hash-ref busy-slots 'townhall-any 0)
                (hash-ref busy-slots 'townhall-bare 0)
                (hash-ref busy-slots 'townhall-hatch 0)
                (hash-ref busy-slots 'townhall-lair 0))]
            [(eq? s 'gateway)
             (+ (hash-ref busy-slots 'gateway 0) (hash-ref busy-slots 'warp-gate 0))]
            [else (hash-ref busy-slots s 0)]))
        (values s (max 0 (- cnt b)))))
    (define inp
      (struct-copy macro-step-input base-inp [open-slots cur-open]))
    (define out (step-macro-engine! st inp))
    (for ([o (in-list (macro-step-output-orders out))])
      (define sym (macro-order-sym o))
      (define cnt (macro-order-count o))
      (define oslot (macro-order-producer-slot o))
      (define node (lookup-sc2-tech-node sym))
      (when node
        (define cost-m (* cnt (sc2-tech-node-min-cost node)))
        (define cost-g (* cnt (sc2-tech-node-gas-cost node)))
        (when (and (>= minerals cost-m) (>= gas cost-g))
          (set! minerals (- minerals cost-m))
          (set! gas (- gas cost-g))
          (define done-f (+ frame (sc2-tech-node-build-frames node)))
          (define s-gain (* cnt (sc2-tech-node-supply-provided node)))
          (define k
            (case (macro-order-kind o)
              [(build expand addon) 'bldg]
              [(morph-bldg) 'morph-bldg]
              [(research) 'research]
              [else 'unit]))
          (set! pending-tasks (cons (vector done-f k sym cnt s-gain oslot) pending-tasks))))))

  (/ (exact->inexact blocked-steps) (exact->inexact (max 1 total-steps))))

(for ([pair (in-list '((Terran Protoss) (Protoss Zerg) (Zerg Terran)))])
  (define r (car pair))
  (define er (cadr pair))
  (define blk-ratio (run-10min-supply-rollout r er))
  (check-true (< blk-ratio 0.020)
              (format "~a 10-min closed-loop supply-blocked ratio=~a (must be < 0.020)" r blk-ratio)))

;; =============================================================================
;; Suite 4: 5-Skew Continuous Physics Counter Matrix Across Z/T/P (15/15 Cells)
;; =============================================================================

(printf "[4/6] Verifying 5-Skew Continuous Physics Counter Matrix across Zerg, Terran, and Protoss...\n")

(define FULL-TECH-READY
  (hasheq
   ;; Zerg
   'hatchery 3 'lair 1 'hive 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
   'hydralisk-den 1 'lurker-den 1 'infestation-pit 1 'spire 1 'greater-spire 1 'ultralisk-cavern 1
   ;; Terran
   'command-center 1 'orbital-command 2 'barracks 4 'barracks-techlab 2 'barracks-reactor 2
   'factory 2 'factory-techlab 2 'starport 2 'starport-techlab 1 'starport-reactor 1
   'armory 1 'ghost-academy 1 'fusion-core 1 'engineering-bay 1
   ;; Protoss
   'nexus 3 'pylon 8 'gateway 4 'warp-gate 4 'cybernetics-core 1 'twilight-council 1
   'templar-archive 1 'dark-shrine 1 'robotics-facility 2 'robotics-bay 1
   'stargate 2 'fleet-beacon 1 'forge 1))

(define (eval-physics-comp race enemy-counts)
  (define owm-sum
    (mk-owm-summary #:frame 9000
                    #:enemy-race 'Random
                    #:believed-army-sup 48
                    #:believed-army-val 3600
                    #:known-units enemy-counts))
  (define inp
    (mk-step-input #:frame 9000
                   #:race race
                   #:enemy-race 'Random
                   #:minerals 500
                   #:gas 400
                   #:supply-used 110
                   #:supply-cap 140
                   #:mineral-harvesters 48
                   #:gas-harvesters 18
                   #:ready-bldgs FULL-TECH-READY
                   #:owm owm-sum))
  (define scores (score-candidate-combat-units inp (build-believed-enemy-distribution inp)
                                               #:m-rate-sec 45.0 #:g-rate-sec 16.0))
  ;; Pass neutral uniform prior weight = 0 (`(hasheq)`) with high V_E so pure physics dominates
  (values (compute-target-comp-mix race scores (build-believed-enemy-distribution inp) (hasheq))
          scores))

(define (sum-comp-share mix syms)
  (for/sum ([s (in-list syms)])
    (hash-ref mix s 0.0)))

;; Skew 1: Enemy Colossi + Stalkers
(let ([e-col (hasheq 'colossus 5 'stalker 8)])
  (define-values (mix-t _st) (eval-physics-comp 'Terran e-col))
  (define-values (mix-p _sp) (eval-physics-comp 'Protoss e-col))
  (define-values (mix-z _sz) (eval-physics-comp 'Zerg e-col))
  (check-true (> (sum-comp-share mix-t '(viking-fighter siege-tank liberator marauder)) 0.55)
              (format "Terran vs Colossi+Stalkers selects Vikings/Tanks/Libs/Marauders: ~a" mix-t))
  (check-true (> (hash-ref mix-t 'viking-fighter 0.0) 0.12)
              (format "Terran vs Colossi selects Viking air counter: ~a" mix-t))
  (check-true (> (sum-comp-share mix-p '(immortal tempest disruptor)) 0.50)
              (format "Protoss vs Colossi+Stalkers selects Immortals/Tempests/Disruptors: ~a" mix-p))
  (check-true (> (sum-comp-share mix-z '(corruptor viper lurker)) 0.45)
              (format "Zerg vs Colossi+Stalkers selects Corruptors/Vipers/Lurkers: ~a" mix-z)))

;; Skew 2: Enemy Pure Tempests / Skytoss
(let ([e-sky (hasheq 'tempest 7)])
  (define-values (mix-p sp) (eval-physics-comp 'Protoss e-sky))
  (define-values (mix-t _st) (eval-physics-comp 'Terran e-sky))
  (define-values (mix-z _sz) (eval-physics-comp 'Zerg e-sky))
  (check-true (> (hash-ref sp 'tempest 0.0) (hash-ref sp 'void-ray 0.0))
              "Protoss physics scores Tempest strictly above Void Ray vs Tempests (13t range advantage)")
  (check-true (> (sum-comp-share mix-p '(tempest stalker phoenix carrier))
                 (hash-ref mix-p 'void-ray 0.0))
              (format "Protoss vs Tempests avoids pure Void Ray trap: ~a" mix-p))
  (check-true (> (sum-comp-share mix-t '(viking-fighter thor marine battlecruiser)) 0.55)
              (format "Terran vs Tempests selects Vikings/Thors/Marines/BCs: ~a" mix-t))
  (check-true (> (sum-comp-share mix-z '(corruptor viper hydralisk mutalisk)) 0.60)
              (format "Zerg vs Tempests selects Corruptors/Vipers/Hydras: ~a" mix-z)))

;; Skew 3: Enemy Siege Tank Line
(let ([e-tank (hasheq 'siege-tank-sieged 7 'marine 6)])
  (define-values (mix-z _sz) (eval-physics-comp 'Zerg e-tank))
  (define-values (mix-t _st) (eval-physics-comp 'Terran e-tank))
  (define-values (mix-p _sp) (eval-physics-comp 'Protoss e-tank))
  (check-true (> (sum-comp-share mix-z '(brood-lord viper ravager mutalisk lurker)) 0.55)
              (format "Zerg vs Siege Tank line selects BroodLords/Vipers/Ravagers/Air: ~a" mix-z))
  (check-true (> (sum-comp-share mix-t '(liberator banshee viking-fighter siege-tank battlecruiser)) 0.55)
              (format "Terran vs Siege Tank line selects Liberators/Air/Counter-Tanks: ~a" mix-t))
  (check-true (> (sum-comp-share mix-p '(tempest immortal void-ray carrier oracle disruptor)) 0.55)
              (format "Protoss vs Siege Tank line selects Tempests/Air/Immortals/Disruptors: ~a" mix-p)))

;; Skew 4: Enemy Bio / Zergling / Zealot Light Swarm
(let ([e-swarm (hasheq 'zergling 36 'marine 16 'zealot 6)])
  (define-values (mix-p _sp) (eval-physics-comp 'Protoss e-swarm))
  (define-values (mix-t _st) (eval-physics-comp 'Terran e-swarm))
  (define-values (mix-z _sz) (eval-physics-comp 'Zerg e-swarm))
  (check-true (> (sum-comp-share mix-p '(colossus archon high-templar disruptor oracle)) 0.50)
              (format "Protoss vs Light Swarm selects Colossi/Archons/HT splash: ~a" mix-p))
  (check-true (> (sum-comp-share mix-t '(hellbat siege-tank widow-mine liberator banshee)) 0.50)
              (format "Terran vs Light Swarm selects Hellbats/Tanks/WidowMines/Libs: ~a" mix-t))
  (check-true (> (sum-comp-share mix-z '(baneling lurker ultralisk brood-lord)) 0.50)
              (format "Zerg vs Light Swarm selects Banelings/Lurkers/Ultralisks: ~a" mix-z)))

;; Skew 5: Enemy Mass Queens / Sustain Casters
(let ([e-queen (hasheq 'queen 14 'infestor 4)])
  (define-values (mix-t _st) (eval-physics-comp 'Terran e-queen))
  (define-values (mix-p _sp) (eval-physics-comp 'Protoss e-queen))
  (define-values (mix-z _sz) (eval-physics-comp 'Zerg e-queen))
  (check-true (> (sum-comp-share mix-t '(ghost siege-tank liberator banshee battlecruiser)) 0.50)
              (format "Terran vs Mass Queens/Casters selects Ghost EMP + Siege Tanks/Libs: ~a" mix-t))
  (check-true (> (hash-ref mix-t 'ghost 0.0) 0.08)
              (format "Terran vs Mass Queens/Casters includes Ghost EMP/Snipe share: ~a" mix-t))
  (check-true (> (hash-ref mix-t 'siege-tank 0.0) 0.30)
              (format "Terran vs Mass Queens/Casters includes 13t Siege Tank share: ~a" mix-t))
  (check-true (> (sum-comp-share mix-p '(high-templar archon colossus disruptor immortal tempest)) 0.50)
              (format "Protoss vs Mass Queens/Casters selects HT/Archon/Colossus/Disruptor: ~a" mix-p))
  (check-true (> (sum-comp-share mix-z '(lurker brood-lord ultralisk hydralisk viper)) 0.50)
              (format "Zerg vs Mass Queens/Casters selects Lurkers/BroodLords/Hydras/Ultras: ~a" mix-z)))

;; =============================================================================
;; Suite 5: Build-Order Execution, Prereq Self-Healing, Swap-Addon & Adapter
;; =============================================================================

(printf "[5/6] Verifying BO Executor, Prereq Self-Healing, 'produced-or-retire, and Legacy Adapter...\n")

(let ()
  (define s-dep (bo-step 0 'build 'supply-depot 1 'live-or-in-progress
                         (bo-trigger 'supply 14 #f #f) '() 'worker
                         (make-bo-step-directives #f 0 #f 'natural-wall #f #f)))
  (define s-rax (bo-step 1 'build 'barracks 1 'live-or-in-progress
                         (bo-trigger 'milestone-ready 1 'supply-depot #f) '(supply-depot) 'worker
                         (make-bo-step-directives #f 0 #f 'natural-wall #f #f)))
  (define s-rpr (bo-step 2 'train 'reaper 1 'produced-or-retire
                         (bo-trigger 'milestone-ready 1 'barracks #f) '(barracks) 'barracks
                         (make-bo-step-directives #f 0 #f 'auto #f #f)))
  (define s-tank (bo-step 3 'train 'siege-tank 1 'live-or-in-progress
                          (bo-trigger 'milestone-ready 1 'factory #f) '(factory factory-techlab) 'factory
                          (make-bo-step-directives #f 0 #f 'auto 'techlab #f)))
  (define pb
    (bo-playbook 'test-tvz 'TvZ 'Terran "Reaper FE" 'macro-3base "test"
                 (list s-dep s-rax s-rpr s-tank)
                 (bo-energy-hints '() #f 'hold-one-scan-on-cloak-risk 225.0 'inject-first-then-creep)
                 '()
                 (bo-handoff-spec '(all-steps-started?) (hasheq 'marine 0.7 'siege-tank 0.3) '() '() #f 0.0 #f)
                 #f))
  (define st (make-macro-engine-state))

  ;; Step A: Reaper is produced (`units` has reaper=1), then dies (`units` has reaper=0).
  ;; Monotonic `produced-units` keeps reaper=1 so s-rpr stays satisfied!
  (step-macro-engine!
   st
   (mk-step-input #:frame 1800 #:race 'Terran #:minerals 200 #:gas 150
                  #:supply-used 21 #:supply-cap 23
                  #:ready-bldgs (hasheq 'command-center 1 'supply-depot 1 'barracks 1 'factory 1)
                  #:units (hasheq 'scv 18 'reaper 1)
                  #:override-playbook pb))
  (define out-after-death
    (step-macro-engine!
     st
     (mk-step-input #:frame 1900 #:race 'Terran #:minerals 200 #:gas 150
                    #:supply-used 20 #:supply-cap 23
                    #:ready-bldgs (hasheq 'command-center 1 'supply-depot 1 'barracks 1 'factory 1)
                    #:units (hasheq 'scv 18 'reaper 0)
                    #:override-playbook pb)))
  (check-false (orders-have-sym? (macro-step-output-orders out-after-death) 'reaper)
               "'produced-or-retire never re-trains dead scouting Reaper")
  ;; Factory lacks factory-techlab -> self-heals `factory-techlab`!
  (check-true (orders-have-sym? (macro-step-output-orders out-after-death) 'factory-techlab)
              "Missing prerequisite factory-techlab self-healed automatically")

  ;; Legacy decision projection check
  (define leg (macro-step-output->legacy-decision out-after-death))
  (check-true (legacy-macro-decision? leg))
  (check-not-false (memq 'factory-techlab (legacy-macro-decision-scheduled-ids leg)))
  (check-true (hash? (legacy-macro-decision-flow-demand leg))))

;; =============================================================================
;; Suite 6: All 24 Migrated Macro & Economy Scenarios (from tactics-unit-tester)
;; =============================================================================

(printf "[6/6] Running all 24 migrated macro & economy regression scenarios...\n")

;; 1. econ-01: Zerg air threat Roach respects Lair escrow (`w2-p0-3`)
(let ()
  (define st (make-macro-engine-state))
  (define owm-air
    (mk-owm-summary #:frame 4500 #:enemy-race 'Protoss
                    #:req-aa? #t
                    #:known-units (hasheq 'tempest 2 'oracle 2)))
  (define out
    (step-macro-engine!
     st
     (mk-step-input #:frame 4500 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 200 #:gas 75
                    #:supply-used 38 #:supply-cap 52 #:larva-count 4
                    #:mineral-harvesters 26 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'hatchery 2 'extractor 2 'spawning-pool 1 'roach-warren 1)
                    #:units (hasheq 'drone 32 'queen 2 'roach 3)
                    #:owm owm-air)))
  (check-true (reservations-have-sym? (macro-step-output-reservations out) 'lair)
              "econ-01: Zerg facing Tempests+Oracles at 75G reserves Lair")
  (check-false (orders-have-sym? (macro-step-output-orders out) 'roach)
               "econ-01: Ground Roach must NOT drain gas reserved for urgent anti-air Lair"))

;; 2. econ-02: Enemy Creep Tumor does NOT trigger false detection panic (`w2-p0-2b`)
(let ()
  (define fp
    (build-frame-perception
     3000
     (list (mk-fp-unit 101 'drone 32.0 32.0))
     (list (mk-fp-unit 201 'hatchery 32.0 32.0) (mk-fp-unit 202 'spawning-pool 36.0 32.0))
     (list (mk-fp-unit 901 'creep-tumor-burrowed 90.0 90.0 #:burrowed? #t))
     '()
     #:race 'Zerg #:minerals 200 #:vespene 100 #:supply-used 28 #:supply-cap 36))
  (define inp
    (mk-step-input #:frame 3000 #:race 'Zerg #:enemy-race 'Zerg
                   #:perception fp))
  (check-true (< (compute-cloak-threat-posterior inp) 0.45)
              "econ-02: Enemy burrowed Creep Tumor must not trigger cloak detection panic"))

;; 3. econ-03: Protoss Observer cap without cloak vs urgent Observer with cloak (`w2-p1-1b`)
(let ()
  (define st (make-macro-engine-state))
  (define out-no-cloak
    (step-macro-engine!
     st
     (mk-step-input #:frame 6000 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 300 #:gas 200
                    #:supply-used 82 #:supply-cap 100
                    #:mineral-harvesters 36 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 6 'gateway 4 'cybernetics-core 1 'robotics-facility 1)
                    #:units (hasheq 'probe 42 'stalker 10 'immortal 3 'observer 1))))
  (check-false (orders-have-sym? (macro-step-output-orders out-no-cloak) 'observer)
               "econ-03a: Protoss at 82 supply with 1 Observer and 0 cloak caps Observer at 1")
  (define owm-dt
    (mk-owm-summary #:frame 5200 #:enemy-race 'Protoss #:req-det? #t
                    #:known-units (hasheq 'dark-templar 2)))
  (define out-dt
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 5200 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 150 #:gas 150
                    #:supply-used 48 #:supply-cap 62
                    #:mineral-harvesters 28 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 4 'gateway 3 'cybernetics-core 1 'robotics-facility 1)
                    #:units (hasheq 'probe 34 'stalker 6 'observer 0)
                    #:owm owm-dt)))
  (check-true (orders-have-sym? (macro-step-output-orders out-dt) 'observer)
              "econ-03b: Protoss facing Dark Templar trains Observer immediately"))

;; A first MULE can pay for itself while the Orbital recharges for the build's Scan.
(let ()
  (define (mule-tags build enemy seconds energy [threats '()] #:proxy-live? [proxy? #f])
    (define frame (SC2-SECONDS->FRAMES seconds))
    (define fp
      (build-frame-perception
       frame
       (if proxy?
           (list (mk-fp-unit 2 'marauder 70.0 70.0) (mk-fp-unit 3 'marauder 71.0 70.0))
           (list (mk-fp-unit 1 'scv 32.0 33.0)))
       (list (mk-fp-unit 101 'orbital-command 32.0 32.0 #:energy energy)
             (mk-fp-unit 102 'supply-depot 35.0 34.0)
             (mk-fp-unit 103 'barracks (if proxy? 108.0 38.0) 34.0))
       threats '()
       #:race 'Terran #:minerals 55 #:vespene 57 #:supply-used 20 #:supply-cap 23))
    (define out
      (step-macro-engine!
       (make-macro-engine-state)
       (mk-step-input #:frame frame #:race 'Terran #:enemy-race enemy
                      #:minerals 55 #:gas 57 #:supply-used 20 #:supply-cap 23
                      #:mineral-harvesters 16 #:gas-harvesters 3
                      #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 1 'barracks 1)
                      #:units (if proxy? (hasheq 'scv 16 'marauder 2) (hasheq 'scv 19 'reaper 1))
                      #:override-playbook (lookup-playbook-by-id build)
                      #:perception fp)))
    (hash-ref (macro-step-output-ability-decisions out) 'allowed-mule-oc-tags))
  (define tvp 'TvP-REAPER-FE-3RAX-STIM)
  (define tvz 'TvZ-REAPER-FE-111-BIO-TANK)
  (define tvt 'TvT-DOUBLE-GAS-111-RAVEN-TANK)
  (for ([build (list tvp tvz tvt)] [enemy '(Protoss Zerg Terran)])
    (check-equal? (mule-tags build enemy 118 50) '(101) (format "~a first Orbital" build))
    (check-equal? (mule-tags build enemy 180 50) '() "Protect the next Scan")
    (check-equal? (mule-tags build enemy 180 100) '(101) "Can afford both"))
  ;; At 155s only the TvT deadline (215s) is less than one recharge away.
  (check-equal? (mule-tags tvt 'Terran 155 50) '())
  (check-equal? (mule-tags tvp 'Protoss 155 50) '(101))
  (check-equal? (mule-tags tvp 'Protoss 118 50 (list (mk-fp-unit 88 'dark-templar 35.0 32.0)))
                '() "Early cloak evidence overrides the build clock")
  (define proxy 'tvp-proxy-2rax-marauder)
  (check-equal? (mule-tags proxy 'Protoss 198 50 #:proxy-live? #t) '(101)
                "The active Marauder proxy still spends immediately")
  (check-equal? (mule-tags proxy 'Protoss 198 50) '()
                "After the proxy fails, follow the macro build's Scan deadline"))

;; 4. econ-04: 55e Orbital Command reserves 50e Scan under cloak threat (`w10-tac-7`)
(let ()
  (define latch (make-macro-policy-latch))
  (define pol
    (evaluate-terran-mule-policy
     #:latch latch
     #:loop 5400
     #:ready-ocs (list (macro-oc-info 501 32.0 32.0 55.0))
     #:self-units (list (macro-self-unit-info 'marine 48 36.0 36.0 8.0 #f #f #t))
     #:enemy-units (list (macro-enemy-info 'dark-templar 76 60.0 60.0 8.0 2 #f #f))
     #:townhalls (list (macro-th-info 501 'orbital-command 32.0 32.0 #t #f))
     #:worker-count 28
     #:known-enemy-race 'Protoss
     #:cloak-threat-known? #t))
  (check-false (terran-oc-mule-allowed? pol 501 55.0)
               "econ-04: 55e OC under DT threat reserves 50e Scan instead of dropping MULE")
  (check-true (terran-oc-mule-allowed? pol 501 105.0)
              "econ-04: 105e OC drops MULE while keeping >= 50e Scan reserve"))

;; 5. econ-05: Uncovered cloak within 32t hard-blocks MULE (`w9-tac-3`)
(let ()
  (define latch (make-macro-policy-latch))
  (define pol
    (evaluate-terran-mule-policy
     #:latch latch
     #:loop 5500
     #:ready-ocs (list (macro-oc-info 501 32.0 32.0 120.0))
     #:self-units (list (macro-self-unit-info 'marine 48 40.0 40.0 8.0 #f #f #t))
     #:enemy-units (list (macro-enemy-info 'dark-templar 76 46.0 40.0 8.0 1 #f #f))
     #:townhalls (list (macro-th-info 501 'orbital-command 32.0 32.0 #t #f))
     #:worker-count 28
     #:known-enemy-race 'Protoss))
  (check-true (terran-mule-policy-result-hard-blocked? pol)
              "econ-05: Uncovered cloak=1 DT within 6t hard-blocks MULE dump"))

;; 6. econ-06: Safe MULE mineral patch selector avoids threatened main mineral line
(let ()
  (define ths (list (macro-th-info 501 'orbital-command 32.0 32.0 #t #f)
                    (macro-th-info 502 'orbital-command 62.0 32.0 #t #f)))
  (define mins (list (macro-mineral-info 9001 26.0 32.0 1200 #t)
                     (macro-mineral-info 9002 68.0 32.0 1500 #t)))
  (define enemies (list (macro-enemy-info 'zergling 105 30.0 32.0 8.0 0 #f #f)))
  (check-equal? (select-safe-mule-mineral-patch-tag 32.0 32.0 ths mins enemies) 9002
                "econ-06: MULE selects safe natural patch 9002 when main has Zerglings"))

;; 7. econ-07: Terran Calldown Extra Supplies rescues midgame hard supply block
(let ()
  (define dec
    (evaluate-terran-supply-drop-policy
     #:loop 6000
     #:supply-used 46
     #:supply-cap 46
     #:ready-ocs (list (macro-oc-info 501 32.0 32.0 75.0))
     #:depots (list (macro-depot-info 601 'supply-depot 36.0 32.0 #t #f))
     #:cloak-seen? #f))
  (check-equal? (terran-supply-drop-decision-oc-tag dec) 501)
  (check-equal? (terran-supply-drop-decision-depot-tag dec) 601))

;; 8. econ-08: OWM high hidden-tech entropy triggers proactive midgame tech scan
(let ()
  (define owm-1b2g
    (mk-owm-summary #:frame 5200 #:enemy-race 'Protoss
                    #:confirmed-bases 1 #:confirmed-geysers 2
                    #:unaccounted-gas 350 #:hidden-gas-risk? #t))
  (define entropy (owm-tech-posterior-entropy owm-1b2g))
  (check-true (>= entropy 0.85) "econ-08a: 1-base 2-gas unaccounted gas raises OWM tech entropy")
  (define scan-dec
    (evaluate-terran-proactive-scan-policy
     #:loop 5200
     #:ready-ocs (list (macro-oc-info 501 32.0 32.0 80.0))
     #:owm-tech-entropy entropy
     #:enemy-tech-x 160.0
     #:enemy-tech-y 160.0))
  (check-equal? (terran-scanner-sweep-decision-reason scan-dec) 'owm-entropy-tech-scan
                "econ-08b: Orbital Command fires proactive OWM entropy tech scan"))

;; 9. econ-09: Protoss Chrono Boost prioritizes busy Robo/Tech and skips uneligible (`novel-112`, `novel-45`)
(let ()
  (define best
    (select-protoss-chrono-target-policy
     #:candidates (list (macro-chrono-candidate-info 701 'nexus)
                        (macro-chrono-candidate-info 702 'robotics-facility)
                        (macro-chrono-candidate-info 703 'gateway))
     #:loop 4500
     #:worker-count 36
     #:nexus-energy 65.0
     #:under-pressure? #t))
  (check-equal? (macro-chrono-candidate-info-tag best) 702
                "econ-09: Chrono Boost selects active Robotics Facility over Nexus/Gateway under pressure"))

;; 10. econ-10: Protoss Nexus Energy Recharge on dry HT & Recall reserve on deep push
(let ()
  (define rech
    (evaluate-protoss-nexus-recharge-policy
     #:ready-nexuses (list (macro-nexus-info 801 32.0 32.0 75.0 #f #f))
     #:ally-casters (list (macro-caster-info 850 'high-templar 36.0 32.0 35.0 #f))
     #:enemy-units-present? #t
     #:recharge-available? #t
     #:recharge-off-cooldown? #t
     #:loop 8000))
  (check-equal? (protoss-nexus-recharge-decision-cast-target-tag rech) 850
                "econ-10a: Nexus recharges dry 35e High Templar within cast range")
  (define recall-nx
    (select-recall-reserve-nexus-tag
     (list (macro-nexus-info 801 32.0 32.0 60.0 #f #f))
     #:army-supply 36.0
     #:army-dist-from-nexus 75.0
     #:recall-off-cooldown? #t))
  (check-equal? recall-nx 801 "econ-10b: Home Nexus holds 50e Recall reserve for 36-supply deep army"))

;; 11. econ-11: Zerg Queen Inject skips already-injected & >=19-larva Hatcheries (`novel-112`)
(let ()
  (define q-dec
    (plan-zerg-queen-macro-abilities
     #:queens (list (macro-queen-info 301 33.0 32.0 30.0 #f #f)
                    (macro-queen-info 302 63.0 32.0 30.0 #f #f))
     #:hatcheries (list (macro-hatchery-info 201 32.0 32.0 #t #f) ;; already injected!
                        (macro-hatchery-info 202 62.0 32.0 #t #t)) ;; needs inject!
     #:loop 4000
     #:supply-used 60))
  (check-equal? (zerg-queen-ability-decision-inject-pairs q-dec) '((302 . 202))
                "econ-11: Queen skips already-injected Hatchery 201 and injects 202"))

(test-case "The first creep tumor cannot take the only Queen ready to inject the natural"
  (define main (macro-hatchery-info 201 14.5 115.5 #t #f))
  (define natural (macro-hatchery-info 202 40.5 117.5 #t #t))
  (define spent (macro-queen-info 301 14.0 112.0 6.0 #f #f))
  (define fresh (macro-queen-info 302 40.0 114.0 25.0 #f #f))
  (define (plan queens hatches)
    (plan-zerg-queen-macro-abilities
     #:queens queens #:hatcheries hatches #:loop 3696
     #:active-tumor-count 0 #:supply-used 31 #:total-larva-count 2))
  (for ([queens (list (list spent fresh) (list fresh spent))])
    (define d (plan queens (list main natural)))
    (check-equal? (zerg-queen-ability-decision-inject-pairs d) '((302 . 202)))
    (check-equal? (zerg-queen-ability-decision-creep-queen-tags d) '()))
  (define free (struct-copy macro-queen-info spent [energy 25.0]))
  (define covered (plan (list fresh free) (list main natural)))
  (check-equal? (zerg-queen-ability-decision-inject-pairs covered) '((302 . 202)))
  (check-equal? (zerg-queen-ability-decision-creep-queen-tags covered) '(301))
  (define fighting (struct-copy macro-queen-info fresh [close-combat? #t]))
  (check-equal? (zerg-queen-ability-decision-inject-pairs (plan (list spent fighting) (list main natural))) '()))

;; 12. econ-12: Zerg 55e Queen near critically wounded Ultralisk holds 50e for Transfuse (`novel-80`)
(let ()
  (define q-dec
    (plan-zerg-queen-macro-abilities
     #:queens (list (macro-queen-info 301 50.0 50.0 55.0 #f #f))
     #:hatcheries (list (macro-hatchery-info 201 32.0 32.0 #t #f))
     #:ally-units (list (mk-fp-unit 401 'ultralisk 53.0 50.0 #:hp 180.0 #:max-hp 500.0))
     #:loop 10000
     #:supply-used 150))
  (check-true (set-member? (zerg-queen-ability-decision-transfuse-hold-queen-tags q-dec) 301)
              "econ-12: 55e Queen near 180/500 HP Ultralisk holds energy for Transfuse")
  (check-true (null? (zerg-queen-ability-decision-creep-queen-tags q-dec))
              "econ-12: Transfuse-hold Queen does NOT dump Creep Tumor"))

;; 13. econ-13: Zerg >= 175-supply Maxout Larva Reservoir prioritizes Inject over 25e Creep
(let ()
  (define q-dec
    (plan-zerg-queen-macro-abilities
     #:queens (list (macro-queen-info 301 33.0 32.0 30.0 #f #f)
                    (macro-queen-info 302 60.0 32.0 30.0 #f #f))
     #:hatcheries (list (macro-hatchery-info 201 32.0 32.0 #t #t)
                        (macro-hatchery-info 202 52.0 32.0 #t #t)
                        (macro-hatchery-info 203 72.0 32.0 #t #t))
     #:loop 12000
     #:supply-used 188
     #:total-larva-count 8))
  (check-equal? (length (zerg-queen-ability-decision-inject-pairs q-dec)) 2
                "econ-13: Both 30e Queens inject uninjected Hatcheries during >=175-supply reservoir")
  (check-true (null? (zerg-queen-ability-decision-creep-queen-tags q-dec))
              "econ-13: 25..49e Queens blocked from Creep Tumor while uninjected Hatcheries remain"))

;; 14. econ-14: Terran placement refusal NEVER freezes SCV, Marine, or Siege Tank (`w16-tac-3`)
(let ()
  (define st (make-macro-engine-state))
  (define out
    (step-macro-engine!
     st
     (mk-step-input #:frame 4800 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 1060 #:gas 409
                    #:supply-used 28 #:supply-cap 46
                    #:mineral-harvesters 18 #:gas-harvesters 4
                    #:ready-bldgs (hasheq 'command-center 1 'orbital-command 1 'supply-depot 3
                                          'barracks 2 'barracks-reactor 1 'barracks-naked 1
                                          'factory 1 'factory-techlab 1 'refinery 2)
                    #:units (hasheq 'scv 22 'marine 4 'siege-tank 1)
                    #:physical-refusals (hasheq 'command-center 5000 'barracks 5000))))
  (define ords (macro-step-output-orders out))
  (check-true (orders-have-sym? ords 'scv) "econ-14: SCV trains despite expand/barracks refusal")
  (check-true (orders-have-sym? ords 'marine) "econ-14: Marine trains despite expand/barracks refusal")
  (check-true (orders-have-sym? ords 'siege-tank) "econ-14: Siege Tank trains despite expand/barracks refusal"))

;; In #5210684 a completed Orbital sat idle while the natural was still
;; more than a worker cycle away. Three of the 18 workers staffed gas.
(let ()
  (define (opening bank #:miners [miners 15] #:bare? [bare? #f] #:idle [idle 1]
                   #:pressure? [pressure? #f] #:protoss? [protoss? #f])
    (define frame 2720)
    (define ready
      (if protoss?
          (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 1)
          (hasheq (if bare? 'command-center 'orbital-command) 1
                  'supply-depot 2 'barracks 1 'refinery 1)))
    (define units
      (if protoss? (hasheq 'probe (+ miners 3) 'zealot 1)
          (hasheq 'scv (+ miners 3) 'marine 1 'mule (if bare? 0 1))))
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input
      #:frame frame #:race (if protoss? 'Protoss 'Terran) #:enemy-race 'Zerg
      #:minerals bank #:gas 36 #:supply-used (+ miners 5) #:supply-cap 31
      #:mineral-harvesters miners #:gas-harvesters 3 #:larva-count 0 #:units units
      #:ready-bldgs ready
      #:total-bldgs (if protoss? (hash-set ready 'cybernetics-core 1)
                        (hash-set (hash-set ready 'bunker 1) 'factory 1))
      #:in-progress-etas-sec (if protoss? (hasheq 'cybernetics-core 14 'zealot 2)
                                 (hasheq 'bunker 14 'factory 29 'marine 2))
      #:open-slots (hasheq 'townhall-any idle 'worker miners 'townhall-bare (if bare? 1 0)
                           'gateway 0 'barracks 0 'barracks-bare 0)
      #:owm (mk-owm-summary
             #:frame frame #:enemy-race 'Zerg #:confirmed-bases (if pressure? 1 2)
             #:happy-bases (if pressure? 1 2) #:prod-cnt 0
             #:confirmed-geysers 1 #:est-workers 20 #:believed-army-sup (if pressure? 4 0)
             #:believed-army-val (if pressure? 200 0) #:imminent-sup (if pressure? 4 0)
             #:known-units (if pressure? (hasheq 'zergling 4 'queen 1) (hasheq)))
      #:override-playbook (lookup-playbook-by-id (if protoss? 'PvZ-ANTI-EARLY-POOL 'TvZ-ANTI-EARLY-POOL)))))
  (define (ordered? out sym) (orders-have-sym? (macro-step-output-orders out) sym))
  (define (reserved? out sym)
    (for/or ([res (in-list (macro-step-output-reservations out))])
      (eq? sym (ledger-request-id (ledger-reservation-req res)))))
  (define saving (opening 150))
  (check-true (ordered? saving 'marine))
  (check-true (ordered? saving 'scv))
  (check-true (reserved? saving 'command-center))
  (define p (opening 150 #:protoss? #t))
  (check-true (ordered? p 'probe))
  (check-true (reserved? p 'nexus))
  (for ([out (list (opening 150 #:miners 16) (opening 150 #:idle 0)
                   (opening 150 #:pressure? #t) (opening 365))])
    (check-false (ordered? out 'scv))
    (check-true (reserved? out 'command-center)))
  (define funded (opening 450))
  (check-true (ordered? funded 'command-center))
  (check-false (ordered? funded 'scv))
  (define morph (opening 230 #:bare? #t))
  (check-true (ordered? morph 'orbital-command))
  (check-false (ordered? morph 'scv)))

;; 15. econ-15: Peaceful midgame Terran with 2 Bunkers never freezes SCV/Marine/Tank/Starport (`w17-tac-1`)
(let ()
  (define st (make-macro-engine-state))
  (define out
    (step-macro-engine!
     st
     (mk-step-input #:frame 6000 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 650 #:gas 350
                    #:supply-used 44 #:supply-cap 78
                    #:mineral-harvesters 20 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 5 'bunker 2 'refinery 2
                                          'barracks 2 'barracks-reactor 1 'barracks-techlab 1
                                          'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1)
                    #:units (hasheq 'scv 26 'marine 8 'siege-tank 2))))
  (define ords (macro-step-output-orders out))
  (check-true (orders-have-sym? ords 'scv) "econ-15: Peaceful midgame Terran trains SCVs")
  (check-true (or (orders-have-sym? ords 'marine) (orders-have-sym? ords 'siege-tank) (orders-have-sym? ords 'medivac))
              "econ-15: Peaceful midgame Terran produces army across Rax/Fac/Starport"))

;; 16. econ-16: Saturated 5-base Zerg batch-spends Larvae cleanly (`novel-135`)
(let ()
  (define st (make-macro-engine-state))
  (define out
    (step-macro-engine!
     st
     (mk-step-input #:frame 11000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 900 #:gas 500
                    #:supply-used 112 #:supply-cap 154 #:larva-count 10
                    #:mineral-harvesters 56 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'hatchery 4 'lair 1 'extractor 6 'spawning-pool 1
                                          'roach-warren 1 'hydralisk-den 1 'baneling-nest 1 'spire 1)
                    #:units (hasheq 'drone 74 'queen 6 'roach 10 'hydralisk 6 'zergling 12))))
  (define larva-cmds
    (for/sum ([o (in-list (macro-step-output-orders out))]
              #:when (eq? (macro-order-producer-slot o) 'larva))
      (macro-order-count o)))
  (check-true (>= larva-cmds 4) "econ-16: 5-base banked Zerg batch-spends >= 4 Larvae in 1 step"))

;; 17. econ-17: Zerg 15k bank + 5 Hatcheries + 0 Lair morphs Lair AND flushes idle Larvae (`w17-tac-2`)
(let ()
  (define st (make-macro-engine-state))
  (define out
    (step-macro-engine!
     st
     (mk-step-input #:frame 12000 #:race 'Zerg #:enemy-race 'Zerg
                    #:minerals 15680 #:gas 1017
                    #:supply-used 104 #:supply-cap 160 #:larva-count 50
                    #:mineral-harvesters 52 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'hatchery 5 'extractor 4 'spawning-pool 1 'roach-warren 1)
                    #:units (hasheq 'drone 64 'queen 4 'zergling 32 'overlord 14))))
  (define ords (macro-step-output-orders out))
  (check-true (orders-have-sym? ords 'lair) "econ-17: 15k/1k 5-Hatch Zerg morphs Lair immediately")
  (check-true (> (orders-count-for-sym ords 'roach) 4) "econ-17: Simultaneously batch-trains combat units"))

;; 18. econ-18: Zerg 0G gas freeze at 19G across 7 Extractors sets G* >= 3 & assigns Drones (`w17-tac-3`)
(let ()
  (define st (make-macro-engine-state))
  (define owm-sky
    (mk-owm-summary #:frame 13000 #:enemy-race 'Protoss #:req-aa? #t
                    #:known-units (hasheq 'tempest 4)))
  (define out
    (step-macro-engine!
     st
     (mk-step-input #:frame 13000 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 800 #:gas 19
                    #:supply-used 90 #:supply-cap 130 #:larva-count 8
                    #:mineral-harvesters 54 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'extractor 7 'spawning-pool 1 'hydralisk-den 1)
                    #:units (hasheq 'drone 54 'queen 4 'roach 8)
                    #:owm owm-sky)))
  (define fr (macro-step-output-flow-report out))
  (check-true (>= (flow-stoichiometry-report-target-gas-workers fr) 3)
              "econ-18a: 19G Zerg with 7 Extractors outputs target-gas-workers >= 3")
  (define sat-st (make-worker-sat-state))
  (define sat-cmds
    (evaluate-worker-saturation-policy!
     sat-st
     #:loop 13000
     #:race 'Zerg
     #:minerals 800
     #:gas 19
     #:workers (for/list ([i (in-range 16)])
                 (sat-worker-info (+ 100 i) 'drone 30.0 32.0 298 9001 #f #f #f #f))
     #:bases (list (sat-base-info 201 'lair 32.0 32.0 #t #f 16 16 #f '(9001)))
     #:gas-buildings (list (sat-gas-info 301 'extractor 28.0 28.0 #t 1800 0 3 201 #f)
                           (sat-gas-info 302 'extractor 36.0 28.0 #t 1800 0 3 201 #f))
     #:minerals-fields (list (sat-mineral-info 9001 26.0 32.0 1200 201 #t))
     #:mules '()
     #:mineral-demand-rate (flow-stoichiometry-report-mineral-demand-rate fr)
     #:gas-demand-rate (flow-stoichiometry-report-gas-demand-rate fr)
     #:desired-gas-workers (flow-stoichiometry-report-target-gas-workers fr)))
  (check-true (and (ormap (lambda (d)
                            (and (eq? (sat-directive-kind d) 'harvest-gather)
                                 (memv (sat-directive-target-tag d) '(301 302))))
                          sat-cmds)
                   #t)
              "econ-18b: Saturation policy assigns Drones onto live Extractors from 0G state"))

;; The opening pulls two gas workers after speed, often one trip at a time.
(for ([enemy '(Protoss Terran)])
  (define engine (make-macro-engine-state))
  (define sat (make-worker-sat-state))
  (define (orders sec supply workers gas-workers available expected #:speed? [speed? #t]
                  #:bank [bank 65] #:admit? [admit? #t])
    (define frame (SC2-SECONDS->FRAMES sec))
    (define out
      (step-macro-engine!
       engine
       (mk-step-input #:race 'Zerg #:enemy-race enemy #:frame frame
                      #:supply-used supply #:supply-cap 44 #:minerals bank #:gas 72
                      #:mineral-harvesters (- workers gas-workers) #:gas-harvesters gas-workers
                      #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
                      #:pending-upgrades (if speed? '(metabolic-boost) '())
                      #:units (hasheq 'drone workers 'overlord 4 'zergling 4 'queen 2))))
    (check-equal? (flow-stoichiometry-report-target-gas-workers (macro-step-output-flow-report out))
                  expected (format "Opening against ~a at ~as" enemy sec))
    (define ds
      (evaluate-worker-saturation-policy!
       sat #:macro-output out #:closed-loop? #t
       #:loop frame #:race 'Zerg #:minerals bank #:gas 72
       #:workers (for/list ([i (in-range workers)])
                   (define on-gas? (< i gas-workers))
                   (define returning? (and on-gas? (>= i available)))
                   (sat-worker-info (+ 100 i) 'drone (if on-gas? 34.0 26.0) 32.0
                                    (if returning? 1184 1183)
                                    (cond [returning? 201] [on-gas? 301] [else 901])
                                    #f returning? #f #f))
       #:bases (list (sat-base-info 201 'hatchery 32.0 32.0 #t #f 12 16 #f '(901 902)))
       #:gas-buildings (list (sat-gas-info 301 'extractor 37.0 32.0 #t 1800 gas-workers 3 201 #f))
       #:minerals-fields (list (sat-mineral-info 901 26.0 32.0 1200 201 #t)
                               (sat-mineral-info 902 26.0 33.0 1200 201 #t))))
    (commit-worker-saturation-directives! sat (and admit? 'all))
    (for/sum ([d (in-list ds)] #:when (eq? (sat-directive-kind d) 'harvest-gather))
      (* (if (= (sat-directive-target-tag d) 301) -1 1) (length (sat-directive-unit-tags d)))))
  (check-equal? (orders 130 26 19 3 3 3 #:speed? #f) 0)
  (check-equal? (orders 150 27 21 3 1 1 #:admit? #f) 1 "One Drone between trips")
  (check-equal? (orders 151 27 21 3 1 1) 1 "A withheld order costs no cooldown")
  (check-equal? (orders 158 28 22 2 1 1) 1 "Complete the second transfer")
  (check-equal? (orders 185 32 25 1 1 1 #:bank 1000) 0 "A low gas bank cannot undo the pull")
  (check-equal? (orders 193 34 26 0 0 1) -1 "Restore only the missing miner")
  (check-equal? (orders 198 36 27 1 1 3) -2 "Resume staffing when the build requests gas"))

(let ()
  ;; Three empty sites and one vacancy share the same plan. A stuck
  ;; site can refresh its own jobs without claiming more mineral workers.
  (define (rescue assigned target)
    (define state (make-worker-sat-state))
    (define (step frame)
      (define orders
        (evaluate-worker-saturation-policy!
         state #:desired-gas-workers target #:closed-loop? #t
         #:loop frame #:race 'Zerg #:minerals 1000 #:gas 0
         #:workers (for/list ([i (in-range 16)])
                     (sat-worker-info (+ 100 i) 'drone 26.0 32.0 1183
                                      (if (< i assigned) 301 901) #f #f #f #f))
         #:bases (list (sat-base-info 201 'hatchery 32.0 32.0 #t #f 12 16 #f '(901)))
         #:gas-buildings (for/list ([tag '(301 302 303)])
                           (sat-gas-info tag 'extractor 37.0 32.0 #t 1800
                                         (if (= tag 301) assigned 0) 3 201 #f))
         #:minerals-fields (list (sat-mineral-info 901 26.0 32.0 1200 201 #t))))
      (commit-worker-saturation-directives! state #f)
      (append* (for/list ([d (in-list orders)]
                          #:when (and (eq? (sat-directive-kind d) 'harvest-gather)
                                      (memv (sat-directive-target-tag d) '(301 302 303))))
                 (sat-directive-unit-tags d))))
    (step 3100)
    (step 3120)
    (step 3500)
    (step 3680))
  (check-equal? (rescue 0 0) '())
  (check-equal? (length (rescue 0 1)) 1)
  (check-equal? (sort (rescue 3 3) <) '(100 101 102)))

;; 19. econ-19: Post-gas-pull resaturation restores G* cleanly (`w18-tac-1`)
(let ()
  (define inp
    (mk-step-input #:frame 3200 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 180 #:gas 40
                   #:mineral-harvesters 24 #:gas-harvesters 1
                   #:ready-bldgs (hasheq 'hatchery 2 'extractor 1 'spawning-pool 1 'roach-warren 1)))
  (define led (make-resource-ledger inp))
  (define cm (hasheq 'roach 0.7 'zergling 0.3))
  (define g-pulled
    (flow-stoichiometry-report-target-gas-workers
     (compute-flow-stoichiometry led inp #:comp-mix cm #:active-gas-pull-count 2)))
  (define g-resat
    (flow-stoichiometry-report-target-gas-workers
     (compute-flow-stoichiometry led inp #:comp-mix cm #:active-gas-pull-count 0)))
  (check-true (> g-resat g-pulled) "econ-19: Clearing active-gas-pull-count restores G* immediately")
  (check-equal? g-resat 3 "econ-19: Resaturated 1-Extractor Roach economy targets 3 gas Drones"))

;; 20. econ-20: Early 12-Pool Zergling rush at home trains Zealot/Marine AND builds 2nd Gate/Rax or Battery/Bunker (`w18-tac-2`)
(let ()
  (define lings
    (for/list ([i (in-range 12)])
      (mk-fp-unit (+ 900 i) 'zergling 38.0 (+ 30.0 (* 0.4 i)) #:hp 35.0 #:max-hp 35.0)))
  ;; Protoss at 340M/0G
  (define fp-p
    (build-frame-perception
     2600
     (list (mk-fp-unit 11 'zealot 35.0 32.0) (mk-fp-unit 12 'zealot 35.0 33.0))
     (list (mk-fp-unit 21 'nexus 32.0 32.0) (mk-fp-unit 22 'pylon 35.0 35.0)
           (mk-fp-unit 23 'gateway 38.0 36.0) (mk-fp-unit 24 'cybernetics-core 38.0 39.0))
     lings '()
     #:race 'Protoss #:minerals 340 #:vespene 0 #:supply-used 20 #:supply-cap 31))
  (define out-p
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 2600 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 340 #:gas 0 #:supply-used 20 #:supply-cap 31
                    #:mineral-harvesters 16 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 1 'cybernetics-core 1)
                    #:units (hasheq 'probe 16 'zealot 2)
                    #:perception fp-p)))
  (define ords-p (macro-step-output-orders out-p))
  (check-equal? (macro-step-output-posture out-p) 'defend-rush)
  (check-true (orders-have-sym? ords-p 'zealot) "econ-20a: Protoss trains Zealot vs 12-Pool")
  (check-true (or (orders-have-sym? ords-p 'gateway) (orders-have-sym? ords-p 'shield-battery))
              "econ-20a: Protoss spends remaining 240M on 2nd Gateway or Shield Battery")

  ;; Terran at 320M/0G
  (define fp-t
    (build-frame-perception
     2700
     (list (mk-fp-unit 31 'marine 35.0 32.0) (mk-fp-unit 32 'marine 35.0 33.0))
     (list (mk-fp-unit 41 'command-center 32.0 32.0) (mk-fp-unit 42 'supply-depot 35.0 35.0)
           (mk-fp-unit 43 'barracks 38.0 36.0))
     lings '()
     #:race 'Terran #:minerals 320 #:vespene 0 #:supply-used 18 #:supply-cap 31))
  (define out-t
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 2700 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 320 #:gas 0 #:supply-used 18 #:supply-cap 31
                    #:mineral-harvesters 16 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'command-center 1 'supply-depot 2 'barracks 1)
                    #:units (hasheq 'scv 16 'marine 2)
                    #:perception fp-t)))
  (define ords-t (macro-step-output-orders out-t))
  (check-true (orders-have-sym? ords-t 'marine) "econ-20b: Terran trains Marine vs 12-Pool")
  (check-true (or (orders-have-sym? ords-t 'barracks) (orders-have-sym? ords-t 'bunker))
              "econ-20b: Terran spends remaining bank on Bunker or 2nd Barracks"))

;; 21. econ-21: No late Reaper escrow past 2:30 under Stalker pressure (`w18-tac-3`)
(let ()
  (define s-rpr (bo-step 0 'train 'reaper 1 'produced-or-retire
                         (bo-trigger 'milestone-ready 1 'barracks #f) '(barracks) 'barracks
                         (make-bo-step-directives #f 0 #f 'auto #f #f)))
  (define pb-rpr
    (bo-playbook 'tvp-rpr 'TvP 'Terran "Reaper FE" 'macro-3base "test"
                 (list s-rpr)
                 (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep)
                 '()
                 (bo-handoff-spec '(all-steps-started?) (hasheq 'marine 0.7 'marauder 0.3) '() '() #f 0.0 #f)
                 #f))
  (define stalkers
    (for/list ([i (in-range 6)])
      (mk-fp-unit (+ 950 i) 'stalker 60.0 (+ 30.0 i) #:hp 160.0 #:max-hp 160.0)))
  (define fp
    (build-frame-perception
     4368
     (list (mk-fp-unit 51 'marine 52.0 32.0) (mk-fp-unit 52 'marine 52.0 33.0))
     (list (mk-fp-unit 61 'command-center 32.0 32.0) (mk-fp-unit 62 'command-center 52.0 32.0)
           (mk-fp-unit 63 'barracks 38.0 36.0))
     stalkers '()
     #:race 'Terran #:minerals 140 #:vespene 45 #:supply-used 25 #:supply-cap 46))
  (define out
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 4368 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 140 #:gas 45 #:supply-used 25 #:supply-cap 46
                    #:mineral-harvesters 19 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'command-center 2 'supply-depot 2 'barracks 1 'factory 1 'refinery 1)
                    #:units (hasheq 'scv 22 'marine 3)
                    #:perception fp
                    #:override-playbook pb-rpr)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out) 'reaper)
               "econ-21: Unproduced Reaper retired past 2:30 under Stalker pressure (0 escrow)")
  (check-true (orders-have-sym? (macro-step-output-orders out) 'marine)
              "econ-21: Barracks immediately trains Marine at 140M/45G"))

;; 22. econ-22: Early proxy rush floor raises safety floor and prioritizes defense (`w17-tac-4`)
(let ()
  (define owm-proxy
    (mk-owm-summary #:frame 3600 #:enemy-race 'Terran
                    #:confirmed-bases 1 #:stopped-expanding? #t
                    #:believed-army-sup 14 #:imminent-sup 12
                    #:known-units (hasheq 'marauder 5)))
  (define fp-proxy
    (build-frame-perception
     3600
     (list (mk-fp-unit 71 'marine 48.0 32.0) (mk-fp-unit 72 'marine 48.0 33.0))
     (list (mk-fp-unit 81 'orbital-command 32.0 32.0) (mk-fp-unit 82 'command-center 52.0 32.0)
           (mk-fp-unit 83 'barracks 38.0 36.0))
     (list (mk-fp-unit 981 'marauder 64.0 32.0) (mk-fp-unit 982 'marauder 65.0 33.0))
     '()
     #:race 'Terran #:minerals 260 #:vespene 50 #:supply-used 26 #:supply-cap 46))
  (define out
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 3600 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 260 #:gas 50 #:supply-used 26 #:supply-cap 46
                    #:mineral-harvesters 20 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'orbital-command 1 'command-center 1 'supply-depot 2 'barracks 2)
                    #:units (hasheq 'scv 23 'marine 3)
                    #:perception fp-proxy
                    #:owm owm-proxy)))
  (check-equal? (macro-step-output-posture out) 'defend-rush)
  (check-true (>= (macro-step-output-army-safety-floor out) 8.0)
              "econ-22: Proxy Marauder belief raises army-safety-floor >= 8.0")
  (check-true (orders-have-sym? (macro-step-output-orders out) 'bunker)
              "econ-22: Builds defensive Bunker at natural choke"))

;; 23. econ-23: Late-game Protoss double-Forge Skytoss dual upgrades & zero crash (`novel-138`)
(let ()
  (define st (make-macro-engine-state))
  (define out
    (step-macro-engine!
     st
     (mk-step-input #:frame 20678 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 1350 #:gas 600
                    #:supply-used 143 #:supply-cap 165
                    #:mineral-harvesters 44 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'gateway 2 'warp-gate 4
                                          'cybernetics-core 1 'twilight-council 1 'templar-archive 1
                                          'robotics-facility 1 'stargate 2 'fleet-beacon 1
                                          'forge 2 'assimilator 4)
                    #:units (hasheq 'probe 56 'carrier 6 'void-ray 6 'stalker 10)
                    #:researched-upgrades '(warp-gate-research protoss-ground-weapons-1 protoss-ground-armor-1 protoss-air-weapons-1))))
  (define upg-orders
    (filter (lambda (o) (eq? (macro-order-kind o) 'research))
            (macro-step-output-orders out)))
  (check-true (>= (length upg-orders) 2)
              "econ-23: Double-Forge + CyberCore Skytoss researches >= 2 concurrent upgrades cleanly"))

;; 24. econ-24: 1-Base pressure worker cap prevents 48-worker overproduction & transfers on expand
(let ()
  ;; Contested natural under `'defend-rush` with 1 base + 1 gas at 6:00 (peaceful pro-w ~ 48)
  (define fp-pinned
    (build-frame-perception
     8064
     (list (mk-fp-unit 11 'stalker 36.0 32.0) (mk-fp-unit 12 'stalker 36.0 33.0))
     (list (mk-fp-unit 21 'nexus 32.0 32.0) (mk-fp-unit 22 'assimilator 28.0 28.0))
     (list (mk-fp-unit 91 'siege-tank-sieged 48.0 32.0)
           (mk-fp-unit 92 'marine 47.0 31.0)
           (mk-fp-unit 93 'marine 47.0 33.0)
           (mk-fp-unit 94 'marauder 46.0 32.0))
     '()
     #:race 'Protoss #:minerals 250 #:vespene 100 #:supply-used 27 #:supply-cap 46))
  (define out
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 8064 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 250 #:gas 100 #:supply-used 27 #:supply-cap 46
                    #:mineral-harvesters 16 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'nexus 1 'assimilator 1 'pylon 3 'gateway 3 'cybernetics-core 1)
                    #:units (hasheq 'probe 19 'stalker 4)
                    #:perception fp-pinned)))
  (check-equal? (macro-step-output-worker-target out) 19
                "econ-24a: Stuck on 1 base + 1 gas with no pending expand caps W* strictly at 19")
  ;; Once 2nd base completes with 22 mineral workers on main and 0 on natural, saturation transfers!
  (define sat-st (make-worker-sat-state))
  (define xfer-cmds
    (evaluate-worker-saturation-policy!
     sat-st
     #:loop 8200
     #:race 'Protoss
     #:minerals 200
     #:gas 100
     #:workers (for/list ([i (in-range 22)])
                 (sat-worker-info (+ 1000 i) 'probe 31.0 32.0 298 9101 #f #f #f #f))
     #:bases (list (sat-base-info 21 'nexus 32.0 32.0 #t #f 22 16 #f '(9101))
                   (sat-base-info 22 'nexus 62.0 32.0 #t #f 0  16 #f '(9201)))
     #:gas-buildings '()
     #:minerals-fields (list (sat-mineral-info 9101 27.0 32.0 1200 21 #t)
                             (sat-mineral-info 9201 67.0 32.0 1500 22 #t))
     #:mules '()))
  (check-true (ormap (lambda (d)
                       (and (eq? (sat-directive-kind d) 'harvest-gather)
                            (= (sat-directive-target-tag d) 9201)))
                     xfer-cmds)
              "econ-24b: Oversaturated main transfers Probes onto completed natural mineral patch"))

;; A small air raid can dominate the scouted army while ground production
;; stays hidden. Compare the same economy against a fortified air opponent.
(define (zerg-expansion-vs-air bases drones frame air #:bank [bank 380] #:forts [forts 0]
                               #:opponent [opponent 'Protoss])
  (define enemy
    (mk-owm-summary #:frame frame #:enemy-race opponent #:confirmed-bases (sub1 bases)
                    #:believed-army-sup 18 #:believed-army-val 1602 #:imminent-sup 0
                    #:siege-turtle-cnt forts #:known-units air
                    #:known-bldgs (if (eq? opponent 'Terran)
                                      (hasheq 'starport 1 'factory 1 'barracks 2)
                                      (hasheq 'stargate 1 'gateway 2 'robotics-facility 1))))
  (define input
    (mk-step-input #:frame frame #:race 'Zerg #:enemy-race opponent
                   #:minerals bank #:gas 310 #:supply-used (+ drones 20) #:supply-cap 88
                   #:mineral-harvesters (- drones 6) #:gas-harvesters 6 #:larva-count 4
                   #:ready-bldgs (hasheq 'hatchery (sub1 bases) 'lair 1 'extractor 3
                                         'spawning-pool 1 'roach-warren 1 'spore-crawler 3)
                   #:open-slots (hasheq 'worker drones 'larva 4 'townhall-any bases)
                   #:units (hasheq 'drone drones 'queen 6 'roach 4)
                   #:owm enemy))
  (define ledger (make-resource-ledger input))
  (define plan (plan-worker-and-expand! (make-macro-engine-state) ledger input #f))
  (list (worker-expand-plan-target-bases plan)
        (for/or ([req (append (ledger-committed-requests ledger)
                              (map ledger-reservation-req (resource-ledger-reservations ledger)))])
          (eq? 'expand (ledger-request-action-kind req)))))

(let ()
  (define raid (hasheq 'oracle 2 'sentry 1 'zealot 2))
  (check-equal? (zerg-expansion-vs-air 3 31 6720 raid) '(3 #f))
  (check-equal? (zerg-expansion-vs-air 4 36 8800 (hasheq 'oracle 4)) '(4 #f))
  (check-equal? (zerg-expansion-vs-air 3 31 6720 (hasheq 'banshee 2) #:opponent 'Terran) '(3 #f))
  (check-equal? (zerg-expansion-vs-air 3 31 6720 raid #:bank 2100) '(4 #t))
  (check-equal? (zerg-expansion-vs-air 3 31 6720 raid #:forts 3) '(4 #t))
  (check-equal? (zerg-expansion-vs-air 3 31 6720 (hasheq 'carrier 2)) '(4 #t)))

;; =============================================================================
;; 7. Gate 1.5 Headless Macro Simulator Physics & Fault-Injection Verification
;; =============================================================================
(printf "[7/7] Verifying Headless Macro Simulator 33-trajectory registry & fault-injection gates...\n")

(test-case "The first ZvP attack has two finished Ravagers alongside the Roaches and Speedlings"
  (define pb (lookup-playbook-by-id 'zvp-19d-speedling-roach-ravager))
  (define hit (bo-cheese-meta-hit-trigger (bo-playbook-cheese-meta pb)))
  (define start (SC2-SECONDS->FRAMES (hash-ref hit 'min-sec)))
  (define end (+ start (SC2-SECONDS->FRAMES 20))) ; first attack readiness window
  (for ([drain '(0 1 2)])
    (define ready? #f)
    (run-headless-macro-trajectory
     'Zerg 'peaceful-macro-3base #:playbook pb #:dt-frames 16 #:horizon-frames end
     #:fault-injector
     (lambda (st out frame)
       (define (live unit) (hash-ref (hms-state-units st) unit 0))
       (when (> frame (SC2-SECONDS->FRAMES 95))
         (set-hms-state-minerals! st (max 0 (- (hms-state-minerals st) drain))))
       ;; Morphing consumes a Roach. Count only the army on the field.
       (when (and (<= start frame end)
                  (eq? (macro-step-output-posture out) 'cheese-commit)
                  (memq 'metabolic-boost (hms-state-researched-upgrades st))
                  (positive? (live 'roach))
                  (>= (live 'ravager) 2)
                  (>= (+ (* 2 (live 'roach)) (* 3 (live 'ravager)) (* 1/2 (live 'zergling)))
                      (hash-ref hit 'min-combat-supply)))
         (set! ready? #t))))
    (check-true ready? (format "Minerals lost per step: ~a" drain))))

;; Play through the entire Prism timing. Seeing Roaches at the opponent's
;; third before our army leaves must not retire the remaining Gateway steps.
(let ()
  (define pb (lookup-playbook-by-id 'pvz-32p-8gate-chargelot-prism))
  (define hit-sec (hash-ref (bo-cheese-meta-hit-trigger (bo-playbook-cheese-meta pb)) 'min-sec))
  (define (play script end)
    (define last-state #f)
    (define first-reaction #f)
    (define first-response #f)
    (run-headless-macro-trajectory
     'Protoss script #:playbook pb #:horizon-frames (SC2-SECONDS->FRAMES end)
     #:fault-injector
     (lambda (st out frame)
       (set! last-state st)
       (when (and (not first-reaction) (hms-state-first-branch-sec st))
         (set! first-reaction (hms-state-first-branch-sec st))
         (set! first-response (bo-playbook-id (macro-engine-state-active-playbook (hms-state-engine-state st)))))))
    (values last-state first-reaction first-response))
  (define-values (calm reaction _response) (play 'peaceful-macro-cross (+ hit-sec 40.0)))
  (check-true (or (not reaction) (>= reaction hit-sec)))
  (check-true (positive? (hash-ref (hms-state-units calm) 'warp-prism 0)))
  (check-not-false (memq 'charge (hms-state-researched-upgrades calm)))
  (check-equal? (count-equivalent-structures (hms-state-ready-buildings calm) 'gateway) 8)
  (check-true (>= (hash-ref (hms-state-units calm) 'zealot 0) 6)
              "Return excess gas workers to minerals in time for the sixth Zealot")
  (define-values (_rush early response) (play 'early-ling-flood-2m15 135.0))
  (check-true (and early (<= early 135.0)))
  (check-equal? response 'PvZ-ANTI-EARLY-POOL))

(test-case "Two-base timings keep their attack budget against an enemy natural, then release it"
  (for ([id '(pvz-32p-8gate-chargelot-prism tvz-reaper-fe-hellion-banshee zvt-42d-queen-ling-nydus
              zvp-19d-speedling-roach-ravager)]
        [race '(Protoss Terran Zerg Zerg)]
        [script '(peaceful-macro-cross peaceful-macro-3base peaceful-macro-cross peaceful-macro-3base)])
    (define pb (lookup-playbook-by-id id))
    (define cm (bo-playbook-cheese-meta pb))
    (define hit (hash-ref (bo-cheese-meta-hit-trigger cm) 'min-sec))
    (define sample (SC2-SECONDS->FRAMES (+ hit 25)))
    (define release
      (SC2-SECONDS->FRAMES (bo-handoff-spec-worker-cap-release-sec (bo-playbook-handoff pb))))
    (define sampled? #f)
    (define released? #f)
    (define wave? #f)
    (run-headless-macro-trajectory
     race script #:playbook pb #:dt-frames 16
     #:horizon-frames (SC2-SECONDS->FRAMES (+ hit 60))
     #:fault-injector
     (lambda (st out frame)
       (define committed? (eq? (macro-step-output-posture out) 'cheese-commit))
       (when (and (eq? (bo-playbook-archetype pb) 'roach-ravager-timing)
                  (<= sample frame release))
         (check-equal? (count-equivalent-structures (hms-state-ready-buildings st) 'hatchery) 2)
         (check-equal? committed? (< frame release))
         (check-equal? (<= (macro-step-output-worker-target out) (bo-cheese-meta-worker-cap cm))
                       (< frame release)))
       (when (and (>= frame sample) (not sampled?))
         (set! sampled? #t)
         (check-true committed? (symbol->string id))
         (check-true (<= (macro-step-output-target-bases out) (bo-cheese-meta-max-bases cm))))
       (when (and sampled? (not committed?)) (set! released? #t))
       (when (and committed? (eq? race 'Protoss)
                  (>= (hash-ref (hms-state-units st) 'zealot 0) 8)
                  (positive? (hash-ref (hms-state-units st) 'warp-prism 0))
                  (memq 'charge (hms-state-researched-upgrades st)))
         (set! wave? #t))))
    (check-true sampled?)
    (check-true released? (symbol->string id))
    (when (eq? race 'Protoss) (check-true wave? "Finish a full Chargelot wave before the handoff"))))

(test-case "PvP proxy Robo has a complete escort at the hit trigger and a Prism before fallback"
  (define pb (lookup-playbook-by-id 'pvp-proxy-robo-immortal))
  (define cm (bo-playbook-cheese-meta pb))
  (define hit (bo-cheese-meta-hit-trigger cm))
  (define deadline (SC2-SECONDS->FRAMES (hash-ref hit 'min-sec)))
  (for ([drain '(0 1)])
    (define wave? #f)
    (define first-immortal? #f)
    (define stalkers-ordered 0)
    (define prism? #f)
    (run-headless-macro-trajectory
     'Protoss 'peaceful-macro-mirror #:playbook pb #:dt-frames 16
     #:horizon-frames (SC2-SECONDS->FRAMES (bo-cheese-meta-fallback-macro-sec cm))
     #:fault-injector
     (lambda (st out frame)
       (define (live sym) (hash-ref (hms-state-units st) sym 0))
       (for ([order (in-list (macro-step-output-orders out))] #:break first-immortal?)
         (case (macro-order-sym order)
           [(immortal) (set! first-immortal? #t)]
           [(stalker) (set! stalkers-ordered (+ stalkers-ordered (macro-order-count order)))]))
       ;; Lose one mineral per tick during tech construction in the second run.
       (when (<= (SC2-SECONDS->FRAMES 55) frame (SC2-SECONDS->FRAMES 170))
         (set-hms-state-minerals! st (max 0 (- (hms-state-minerals st) drain))))
       (when (and (<= frame deadline) (positive? (live 'immortal))
                  (>= (live 'stalker) 4)
                  (>= (+ (* 2 (+ (live 'zealot) (live 'stalker))) (* 4 (live 'immortal)))
                      (hash-ref hit 'min-combat-supply)))
         (set! wave? #t))
       (when (positive? (live 'warp-prism)) (set! prism? #t))))
    (check-equal? stalkers-ordered 2 "Keep the first Immortal ahead of optional Stalkers")
    (check-true wave? "Only finished units count toward the first attack")
    (check-true prism? "The second Immortal must leave time to finish the Prism")))

(test-case "PvT with one Reaper and two Refineries keeps building Probes and covers a follow-up"
  (for ([script '(reaper-poke reaper-followup)])
    (define emergency #f)
    (define first-adept #f)
    (define first-stalker #f)
    (define first-observer #f)
    (define probes #f)
    (define defenders #f)
    (run-headless-macro-trajectory
     'Protoss script #:playbook (lookup-playbook-by-id 'PvT-19-NEXUS-BLINK-COLOSSUS)
     #:dt-frames 16 #:horizon-frames (SC2-SECONDS->FRAMES 260)
     #:fault-injector
     (lambda (st out frame)
       (define (live u) (hash-ref (hms-state-units st) u 0))
       (when (and (not first-adept) (positive? (live 'adept))) (set! first-adept frame))
       (when (and (not first-stalker) (positive? (live 'stalker))) (set! first-stalker frame))
       (when (and (not first-observer) (positive? (live 'observer))) (set! first-observer frame))
       (when (and (not probes) (>= frame (SC2-SECONDS->FRAMES 210)))
         (set! probes (live 'probe)))
       (when (and (not defenders) (>= frame (SC2-SECONDS->FRAMES 230)))
         (set! defenders (+ (live 'adept) (live 'stalker))))
       (for ([o (in-list (macro-step-output-orders out))]
             #:when (and (not emergency)
                         (memq (macro-order-reason o)
                               '(reaper-rush-main-battery anti-reaper-stalker reaper-rush-accel-gateway))))
         (set! emergency frame))))
    (with-check-info (['script script])
      (check-true (and first-adept (<= first-adept (SC2-SECONDS->FRAMES 170))))
      (check-true (and first-stalker (<= first-stalker (SC2-SECONDS->FRAMES 200))))
      (check-true (>= defenders 3))
      (case script
        [(reaper-poke)
         (check-false emergency)
         (check-true (>= probes 29))
         (check-true (and first-observer (<= first-observer (SC2-SECONDS->FRAMES 245))))]
        [else
         (check-true (and emergency (>= emergency (SC2-SECONDS->FRAMES 178))))]))))

(test-case "ZvT keeps the third Queen on schedule without calling a lone scout a rush"
  (for ([script '(reaper-poke reaper-followup)])
    (define third #f)
    (define priority-orders 0)
    (define live #f)
    (run-headless-macro-trajectory
     'Zerg script #:playbook (lookup-playbook-by-id 'ZvT-16-HATCH-MACRO)
     #:dt-frames 16 #:horizon-frames (SC2-SECONDS->FRAMES 300)
     #:fault-injector
     (lambda (st out frame)
       (set! live (hms-state-units st))
       (when (and (not third) (>= (hash-ref live 'queen 0) 3)) (set! third frame))
       (for ([o (in-list (macro-step-output-orders out))])
         (case (macro-order-reason o)
           [(third-queen) (set! priority-orders (+ priority-orders (macro-order-count o)))]
           [(reaper-defense-queen)
            (when (eq? script 'reaper-poke) (fail "A lone Reaper triggered emergency production"))]))))
    (with-check-info (['script script])
      (check-equal? priority-orders 1)
      (check-true (and third (<= third (SC2-SECONDS->FRAMES 210))))
      (check-true (>= (hash-ref live 'drone 0) 26)))))

(test-case "ZvT distinguishes one scout at an expansion from a supported Reaper wave"
  (define (known bases n)
    (mk-owm-summary #:enemy-race 'Terran #:confirmed-bases bases #:known-units (hasheq 'reaper n)))
  (define fp
    (build-frame-perception 4500 '() '() (list (mk-fp-unit 901 'reaper 35 36)) '() #:race 'Zerg))
  (check-equal? (zerg-reaper-defense-count (known 2 1) fp 1 4) 1)
  (check-equal? (zerg-reaper-defense-count (known 2 1) fp 2 4) 4)
  (check-equal? (zerg-reaper-defense-count (known 2 2) fp 1 4) 4)
  (check-equal? (zerg-reaper-defense-count (known 1 1) fp 1 4) 4)
  (check-equal? (zerg-reaper-defense-count (known 2 5) fp 1 3) 5))

(test-case "TvT can save for the natural only with a local guard and a clear perimeter"
  (define home (hasheq 'main (cons 32.0 32.0)))
  (define (covered? #:x [x 40] #:progress [progress 1.0] #:marines [n 6]
                    #:floor [floor 8] #:attack? [attack? #f] #:anchors [anchors home])
    (define fp
      (build-frame-perception
       7000
       (cons (mk-fp-unit 1 'hellion x 33 #:build-progress progress)
             (for/list ([i n]) (mk-fp-unit (+ 10 i) 'marine 36 (+ 30 i))))
       (list (mk-fp-unit 100 'orbital-command 32 32))
       (if attack? (list (mk-fp-unit 200 'reaper 35 33)) '())
       '() #:race 'Terran))
    (terran-reaper-defense-ready? fp anchors floor))
  (check-true (covered?))
  (check-false (covered? #:attack? #t))
  (check-false (covered? #:anchors (hasheq)))
  (check-false (covered? #:floor 9))
  (check-false (covered? #:marines 5 #:floor 7))
  (check-false (covered? #:marines 13 #:x 100))
  (check-false (covered? #:marines 13 #:progress 0.5)))

(test-case "ZvT emergency priority depends on ready defenders near home"
  (define (covered? x progress reapers floor)
    (define fp
      (build-frame-perception
       4500 (list (mk-fp-unit 1 'queen 33 33)
                  (mk-fp-unit 2 'queen 48 33 #:build-progress progress)
                  (mk-fp-unit 3 'roach 40 34)
                  (mk-fp-unit 4 'roach x 34))
       '() '() '() #:race 'Zerg))
    (zerg-reaper-defense-ready? fp (hasheq 'main (cons 32.0 32.0)) reapers floor))
  (check-true (covered? 41 1.0 4 4))
  (check-false (covered? 100 1.0 4 4))
  (check-false (covered? 41 0.4 4 4))
  (check-false (covered? 41 1.0 5 4))
  (check-false (covered? 41 1.0 4 5)))

(test-case "ZvT keeps funding a Warren when Reapers temporarily displace miners"
  (define pb (lookup-playbook-by-id 'ZvT-16-HATCH-MACRO))
  (define ready (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1 'spine-crawler 1))
  (define (defense minerals #:mining [mining 8] #:living [living 19] #:ling-x [ling-x 39])
    (define fp
      (build-frame-perception
       5220
       (append (for/list ([i 3]) (mk-fp-unit (+ 1 i) 'queen 35 32))
               (for/list ([i 10]) (mk-fp-unit (+ 10 i) 'zergling ling-x 32))
               (for/list ([i living]) (mk-fp-unit (+ 100 i) 'drone 31 35)))
       (list (mk-fp-unit 211 'hatchery 32 32) (mk-fp-unit 212 'hatchery 52 32)
             (mk-fp-unit 213 'spawning-pool 28 29) (mk-fp-unit 214 'spine-crawler 31 33))
       (for/list ([i 5]) (mk-fp-unit (+ 300 i) 'reaper 38 (+ 32 i)))
       '() #:race 'Zerg))
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:race 'Zerg #:enemy-race 'Terran #:frame 5220
                    #:minerals minerals #:gas 232 #:supply-used 30 #:supply-cap 52 #:larva-count 2
                    #:mineral-harvesters mining #:gas-harvesters 0 #:ready-bldgs ready
                    ;; The macro counts include eggs. Perception counts completed Drones.
                    #:units (hasheq 'drone 19 'queen 3 'overlord 4 'zergling 10)
                    #:produced-units (hasheq 'queen 3 'zergling 30 'overlord 4)
                    #:open-slots (hasheq 'worker living 'townhall-any 2 'larva 2)
                    #:perception fp #:researched-upgrades '(metabolic-boost)
                    #:owm (mk-owm-summary #:frame 5220 #:enemy-race 'Terran #:confirmed-bases 1
                                          #:known-bldgs (hasheq 'barracks 2)
                                          #:known-units (hasheq 'reaper 8))
                    #:override-playbook pb)))
  (for ([minerals '(50 100)])
    (define out (defense minerals))
    (check-true (reservations-have-sym? (macro-step-output-reservations out) 'roach-warren))
    (check-false (orders-have-sym? (macro-step-output-orders out) 'zergling)))
  (check-true (orders-have-sym? (macro-step-output-orders (defense 150)) 'roach-warren))
  (for ([out (list (defense 150 #:mining 0) (defense 150 #:living 15) (defense 150 #:ling-x 100))])
    (check-false (orders-have-sym? (macro-step-output-orders out) 'roach-warren))
    (check-true (orders-have-sym? (macro-step-output-orders out) 'zergling))))

(test-case "ZvT keeps its early Queens and resumes Drone production through Reaper pressure"
  (for ([script '(reaper-pressure reaper-pressure reaper-blind reaper-scout)]
        [loss? '(#f #t #t #f)]
        [min-drones '(26 23 23 35)])
    (define hit? #f)
    (define first-pair #f)
    (define third #f)
    (define live #f)
    (define emergency? #f)
    (run-headless-macro-trajectory
     'Zerg script #:playbook (lookup-playbook-by-id 'ZvT-16-HATCH-MACRO)
     #:dt-frames 16 #:horizon-frames (SC2-SECONDS->FRAMES 300)
     #:fault-injector
     (lambda (st out frame)
       (set! live (hms-state-units st))
       (define queens (hash-ref live 'queen 0))
       (when (and (not first-pair) (>= queens 2)) (set! first-pair frame))
       (when (and (not third) (>= queens 3)) (set! third frame))
       (when (and loss? (not hit?) (>= frame (SC2-SECONDS->FRAMES 218)))
         (set! hit? #t)
         (for ([u '(drone queen zergling)] [n '(2 1 6)])
           (hash-update! live u (lambda (v) (- v n)))))
       (for ([o (in-list (macro-step-output-orders out))])
         (when (memq (macro-order-reason o)
                     '(reaper-defense-queen anti-mass-reaper-mineral-spine
                       anti-mass-reaper-roach-warren anti-mass-reaper-ling-speed))
           (set! emergency? #t)))))
    (with-check-info (['script script] ['loss? loss?])
      (check-equal? hit? loss?)
      (check-true (and first-pair (<= first-pair (SC2-SECONDS->FRAMES 165))))
      (check-true (and third (<= third (SC2-SECONDS->FRAMES 215))))
      (check-equal? emergency? (not (eq? script 'reaper-scout)))
      (check-true (>= (hash-ref live 'queen 0) 3))
      (check-true (>= (hash-ref live 'drone 0) min-drones)))))

;; Exercise supply triggers with the actual worker, larva and escrow controllers.
;; The default macro trajectory cannot catch a stall specific to a cheese opening.
(let ()
  (define (opening-times id script seconds)
    (define pb (lookup-playbook-by-id id))
    (define starts (make-hasheq))
    (define peak-target 0)
    (define first-reaction #f)
    (run-headless-macro-trajectory
     'Zerg script #:playbook pb #:horizon-frames (SC2-SECONDS->FRAMES seconds)
     #:fault-injector
     (lambda (st out frame)
       (when (< frame (SC2-SECONDS->FRAMES 120.0))
         (set! peak-target (max peak-target (macro-step-output-worker-target out))))
       (when (and (not first-reaction) (hms-state-first-branch-sec st))
         (set! first-reaction (hms-state-first-branch-sec st)))
       (for ([task (in-list (hms-state-in-progress st))])
         (hash-ref! starts (hms-in-progress-id task)
                    (lambda () (/ (hms-in-progress-start-frame task) SC2-FASTER-FPS))))))
    (check-true (<= peak-target (bo-cheese-meta-worker-cap (bo-playbook-cheese-meta pb))))
    (if (eq? script 'proxy-rax-bunker-2m00)
        (check-true (and first-reaction (<= 105.0 first-reaction 107.0))
                    "React to the observed proxy within two seconds")
        (check-true (or (not first-reaction) (> first-reaction 2.0))
                    "The opening selection must not count as a reaction"))
    (lambda (sym) (hash-ref starts sym +inf.0)))
  (define bust (opening-times 'zvt-26d-roach-ravager-bust 'peaceful-macro-cross 185.0))
  (check-true (< (bust 'hatchery) 50.0) "The 16 Hatch must not wait for the 60s worker target")
  (check-true (< (bust 'spawning-pool) 75.0))
  (check-true (< (bust 'queen) 120.0))
  (check-true (< (bust 'roach) 180.0))
  ;; The hit trigger checks completed combat units. Queens and units still
  ;; morphing count toward the simulator's army supply, but cannot launch this bust.
  (define pb (lookup-playbook-by-id 'zvt-26d-roach-ravager-bust))
  (define hit (bo-cheese-meta-hit-trigger (bo-playbook-cheese-meta pb)))
  (define deadline (SC2-SECONDS->FRAMES (hash-ref hit 'min-sec)))
  (check-equal? (sc2-tech-node-build-frames (lookup-sc2-tech-node 'ravager)) 271)
  (check-equal? (sc2-transition-edge-build-frames (lookup-sc2-transition-edge 'ravager-cocoon)) 271)
  (define (wave-ready-by? end-frame drain)
    (define ready? #f)
    (run-headless-macro-trajectory
     'Zerg 'peaceful-macro-cross #:playbook pb #:horizon-frames end-frame #:dt-frames 16
     #:fault-injector
     (lambda (st _out frame)
       (define (live unit) (hash-ref (hms-state-units st) unit 0))
       (when (< (SC2-SECONDS->FRAMES 95) frame (SC2-SECONDS->FRAMES 240))
         (set-hms-state-minerals! st (max 0 (- (hms-state-minerals st) drain))))
       (when (and (<= deadline frame end-frame)
                  (positive? (live (hash-ref hit 'key-unit-req)))
                  (>= (+ (* 2 (live 'roach)) (* 3 (live 'ravager)) (* 1/2 (live 'zergling)))
                      (hash-ref hit 'min-combat-supply)))
         (set! ready? #t))))
    ready?)
  (check-true (wave-ready-by? deadline 0) "Have the full wave ready at the hit trigger")
  ;; Lose two minerals per tick during the opening. The wave must still be
  ;; ready before the build can graduate to macro 40 seconds after the trigger.
  (check-true (wave-ready-by? (+ deadline (SC2-SECONDS->FRAMES 40)) 2)
              "Keep the first attack viable on reduced income")
  (define proxy (opening-times 'zvt-26d-roach-ravager-bust 'proxy-rax-bunker-2m00 125.0))
  (check-true (< (proxy 'queen) 120.0))
  (check-true (< (proxy 'zergling) 120.0))
  (define nydus (opening-times 'zvt-42d-queen-ling-nydus 'peaceful-macro-cross 140.0))
  (check-true (< (nydus 'spawning-pool) 95.0))
  (check-true (< (nydus 'queen) 140.0))
  (define speed (opening-times 'zvp-19d-speedling-roach-ravager 'peaceful-macro-3base 90.0))
  (check-true (< (speed 'extractor) (speed 'spawning-pool) (speed 'hatchery) 90.0))
  (for ([id '(zvp-12pool-ling-flood zvz-12pool-proxy-spine zvz-13-12-ling-bane)]
        [script '(peaceful-macro-3base peaceful-macro-mirror peaceful-macro-mirror)])
    (define rush (opening-times id script 85.0))
    (check-true (< (rush 'spawning-pool) 30.0))
    (check-true (< (rush 'zergling) 80.0)))
  (check-exn exn:fail:contract?
             (lambda ()
               (run-headless-macro-trajectory 'Zerg 'peaceful-macro-mirror
                                              #:playbook (lookup-playbook-by-id 'zvt-26d-roach-ravager-bust)
                                              #:horizon-frames 1))))

(let ()
  (check-equal? (* (length CANONICAL-MACRO-SIM-RACES) (length CANONICAL-MACRO-SIM-SCRIPTS))
                33
                "sim-01: Canonical matrix defines 33 trajectories (9 peaceful + 24 reactive)")
  ;; Starting the fourth on time must also leave enough for the army.
  ;; Run past six minutes so the next simulator step checks the deadline.
  (for ([script '(peaceful-macro-mirror peaceful-macro-cross)])
    (define z-clean
      (run-headless-macro-trajectory 'Zerg script
                                     #:horizon-frames (+ (SC2-SECONDS->FRAMES 360.0)
                                                         HMS-DEFAULT-DT-FRAMES)))
    (check-true (hms-trajectory-result-passed? z-clean)
                (format "sim-02: ~a through 6m: ~a" script
                        (hms-trajectory-result-diagnostics z-clean))))
  ;; Reactive cloak trajectory verifies < 2.0s branch / 4:05 detection deadline
  (define p-cloak
    (run-headless-macro-trajectory 'Protoss 'cloaked-dt-3m50
                                   #:horizon-frames (SC2-SECONDS->FRAMES 260.0)))
  (check-true (hms-trajectory-result-passed? p-cloak)
              "sim-03: Protoss vs 3:50 Dark Templar passes 4:05 detection gate")
  ;; Fault-injection anti-Goodhart check: synthetic mineral/gas bleed while saving for Natural
  ;; must trigger `escrow-starvation-failures > 0` and `passed? = #f`!
  (define t-bled
    (run-headless-macro-trajectory
     'Terran 'peaceful-macro-3base
     #:horizon-frames (SC2-SECONDS->FRAMES 180.0)
     #:fault-injector
     (lambda (st out _f)
       (when (pair? (macro-step-output-reservations out))
         (set-hms-state-minerals! st (min 80 (hms-state-minerals st)))
         (set-hms-state-gas! st (min 20 (hms-state-gas st)))))))
  (check-false (hms-trajectory-result-passed? t-bled)
               "sim-04a: Injected escrow bleed rejects trajectory")
  (check-true (> (hms-trajectory-result-escrow-starvation-failures t-bled) 0)
              "sim-04b: Injected escrow bleed records > 0 escrow-starvation-failures"))

;; =============================================================================
;; 8. Wave 2.4 Canary Postmortem Regression Suite (Tech/Upgrades, Fog All-In, Gate>Gas)
;; =============================================================================
(printf "[8/8] Running Wave 2.4 Canary Postmortem regressions (T2/Upg under s-safe, Fog 1-base, Gate-before-Gas)...\n")

;; (a) Zerg reaches Lair + T2 units + +1 upgrades even when `ally-sup < s-safe` with `home-under-attack? = #f`,
;;     and floating minerals scale production facilities (`0` bank freeze)!
(let ()
  ;; Distant enemy army across the map (`x=152, y=152`) -> `believed-army-sup = 54` (`s-safe ~ 33.0`),
  ;; while Zerg starts with only `ally-sup = 8.0` (`< 0.25 * s-safe`!), `home-under-attack? = #f`.
  (define st (make-macro-engine-state))
  (define rdy (make-hasheq (list (cons 'hatchery 3) (cons 'extractor 3)
                                 (cons 'spawning-pool 1) (cons 'roach-warren 1)
                                 (cons 'evolution-chamber 1))))
  (define units (make-hasheq (list (cons 'drone 42) (cons 'queen 3)
                                   (cons 'roach 4) (cons 'overlord 8))))
  (define r-upgs (list 'metabolic-boost))
  (define p-upgs '())
  (define saw-lair? #f)
  (define saw-t2-tech? #f)
  (define saw-t2-unit? #f)
  (define saw-plus1-upg? #f)

  (for ([step-i (in-range 12)])
    (define frame (+ 6800 (* step-i 224)))
    (define fp
      (build-frame-perception
       frame
       (list (mk-fp-unit 11 'roach 52.0 34.0) (mk-fp-unit 12 'roach 53.0 34.0)
             (mk-fp-unit 13 'roach 54.0 34.0) (mk-fp-unit 14 'roach 55.0 34.0))
       (list (mk-fp-unit 21 'hatchery 32.0 32.0)
             (mk-fp-unit 22 'hatchery 52.0 32.0)
             (mk-fp-unit 23 'hatchery 72.0 32.0))
       (list (mk-fp-unit 901 'tempest 152.0 152.0 #:flying? #t)
             (mk-fp-unit 902 'tempest 154.0 152.0 #:flying? #t)
             (mk-fp-unit 903 'stalker 150.0 150.0))
       '()
       #:race 'Zerg #:minerals 340 #:vespene 220 #:supply-used 62 #:supply-cap 92))
    (define owm-far
      (mk-owm-summary #:frame frame #:enemy-race 'Protoss
                      #:confirmed-bases 3 #:confirmed-geysers 5
                      #:believed-army-sup 54 #:believed-army-val 4200 #:imminent-sup 38
                      #:req-aa? #t
                      #:known-units (hasheq 'tempest 4 'stalker 10)))
    (define cur-drones (hash-ref units 'drone 42))
    (define out
      (step-macro-engine!
       st
       (mk-step-input #:frame frame #:race 'Zerg #:enemy-race 'Protoss
                      #:minerals 340 #:gas 220
                      #:supply-used 62 #:supply-cap 92 #:larva-count 6
                      #:mineral-harvesters (max 16 (- cur-drones 9)) #:gas-harvesters 9
                      #:ready-bldgs (for/hasheq ([(k v) (in-hash rdy)]) (values k v))
                      #:total-bldgs (for/hasheq ([(k v) (in-hash rdy)]) (values k v))
                      #:units (for/hasheq ([(k v) (in-hash units)]) (values k v))
                      #:researched-upgrades r-upgs
                      #:pending-upgrades p-upgs
                      #:perception fp
                      #:owm owm-far)))
    ;; Confirm `ally-sup < s-safe` holds on this step while `posture` is NOT `'defend-rush`
    (check-true (< 8.0 (macro-step-output-army-safety-floor out))
                "w24-a1: Distant enemy army sets high s-safe (> ally-sup)")
    (check-false (eq? (macro-step-output-posture out) 'defend-rush)
                 "w24-a2: Distant enemy army across map does NOT set defend-rush")

    (for ([o (in-list (macro-step-output-orders out))])
      (define sym (macro-order-sym o))
      (define okind (macro-order-kind o))
      ;; Verify filler combat units never escalate to 'T0-survival when home is safe
      (when (memq sym '(zergling roach hydralisk corruptor))
        (check-false (eq? (macro-order-tier o) 'T0-survival)
                     "w24-a3: Combat units stay at T2-macro when home-under-attack? is #f"))
      (when (memq okind '(build expand))
        (hash-update! rdy sym (lambda (c) (+ c (macro-order-count o))) 0))
      (when (eq? sym 'lair)
        (set! saw-lair? #t)
        (hash-set! rdy 'hatchery (max 1 (sub1 (hash-ref rdy 'hatchery 3))))
        (hash-set! rdy 'lair 1))
      (when (memq sym '(hydralisk-den spire))
        (set! saw-t2-tech? #t))
      (when (memq okind '(train-batch morph-unit-batch))
        (hash-update! units sym
                      (lambda (c) (+ c (* (sc2-unit-spawn-count sym) (macro-order-count o))))
                      0))
      (when (memq sym '(hydralisk corruptor mutalisk))
        (set! saw-t2-unit? #t))
      (when (eq? okind 'research)
        (set! r-upgs (cons sym r-upgs))
        (when (memq sym '(zerg-missile-weapons-1 zerg-ground-armor-1 zerg-melee-weapons-1
                          zerg-flyer-weapons-1 zerg-flyer-armor-1))
          (set! saw-plus1-upg? #t)))))

  (check-true saw-lair? "w24-a4: Zerg morphs Lair even when ally-sup < s-safe and home is safe")
  (check-true saw-t2-tech? "w24-a5: Zerg builds Spire / Hydralisk Den vs distant Tempests under s-safe")
  (check-true saw-t2-unit? "w24-a6: Zerg trains T2 Corruptors / Hydralisks vs distant Tempests under s-safe")
  (check-true saw-plus1-upg? "w24-a7: Zerg researches +1 weapons/armor even when ally-sup < s-safe")

  ;; Also verify floating 764M 3-base Terran under `ally-sup < s-safe` with `home-under-attack? = #f` scales production!
  (define st-t (make-macro-engine-state))
  (define out-t
    (step-macro-engine!
     st-t
     (mk-step-input #:frame 7200 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 764 #:gas 260
                    #:supply-used 62 #:supply-cap 92
                    #:mineral-harvesters 36 #:gas-harvesters 8
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 6 'refinery 4
                                          'barracks 1 'barracks-techlab 1 'factory 1 'starport 1 'armory 1)
                    #:units (hasheq 'scv 44 'marine 6 'marauder 2)
                    #:owm (mk-owm-summary #:frame 7200 #:enemy-race 'Protoss
                                          #:confirmed-bases 3 #:believed-army-sup 46 #:imminent-sup 32))))
  (check-true (orders-have-sym? (macro-step-output-orders out-t) 'barracks)
              "w24-a8: Terran floating 764M below s-safe immediately builds extra Barracks (0 bank freeze)"))

;; (b) Unscouted fog enemy natural at 2:30 (`frame = 3360`) and lone scouting Probe / perimeter Reaper (`37t`)
;;     do NOT trigger `one-base-allin?`, `one-base-2gas?`, or `'defend-rush`; verified empty natural DOES!
(let ()
  ;; Step real OWM where Probe saw enemy PvP main (1 Nexus + 2 Assimilators + 2 Gateways) at 1:10,
  ;; then left without ever scouting enemy natural (`state = 'unscouted`) through 2:42 (`frame = 3630`).
  (define owm-fog (make-opponent-world-model 'Protoss))
  (step-opponent-world-model!
   owm-fog
   (hasheq 'frame 1568 'race 'Protoss 'enemy-race 'Protoss
           'ally-units (list (mk-fp-unit 1 'probe 158.0 158.0))
           'ally-buildings (list (mk-fp-unit 2 'nexus 32.0 32.0))
           'enemy-units '()
           'enemy-buildings (list (mk-fp-unit 901 'nexus 160.0 160.0)
                                  (mk-fp-unit 902 'assimilator 157.0 160.0)
                                  (mk-fp-unit 903 'assimilator 160.0 157.0)
                                  (mk-fp-unit 904 'gateway 154.0 155.0)
                                  (mk-fp-unit 905 'gateway 151.0 155.0))
           'base-x 32.0 'base-y 32.0 'natural-x 52.0 'natural-y 32.0
           'enemy-x 160.0 'enemy-y 160.0 'enemy-expand-x 140.0 'enemy-expand-y 156.0))
  ;; At 2:30 (`frame = 3360`) and 2:42 (`frame = 3630`), Probe is back home; enemy natural `(140, 156)` is unscouted,
  ;; plus an enemy scouting Probe at 10t AND a lone perimeter Reaper at 36t (`> 34t` / `< 175` val)!
  (step-opponent-world-model!
   owm-fog
   (hasheq 'frame 3630 'race 'Protoss 'enemy-race 'Protoss
           'ally-units (list (mk-fp-unit 1 'probe 32.0 32.0)
                             (mk-fp-unit 3 'stalker 48.0 32.0)
                             (mk-fp-unit 4 'stalker 49.0 32.0))
           'ally-buildings (list (mk-fp-unit 2 'nexus 32.0 32.0))
           'enemy-units (list (mk-fp-unit 910 'probe 40.0 32.0))
           'enemy-buildings '()
           'base-x 32.0 'base-y 32.0 'natural-x 52.0 'natural-y 32.0
           'enemy-x 160.0 'enemy-y 160.0 'enemy-expand-x 140.0 'enemy-expand-y 156.0))

  (define fp-lone-scout
    (build-frame-perception
     3630
     (list (mk-fp-unit 3 'stalker 48.0 32.0) (mk-fp-unit 4 'stalker 49.0 32.0))
     (list (mk-fp-unit 2 'nexus 32.0 32.0) (mk-fp-unit 5 'gateway 38.0 36.0)
           (mk-fp-unit 6 'gateway 41.0 36.0) (mk-fp-unit 7 'cybernetics-core 38.0 39.0))
     (list (mk-fp-unit 910 'probe 40.0 32.0)   ;; scouting worker 8t away
           (mk-fp-unit 911 'reaper 67.0 32.0)) ;; lone Reaper 35t away
     '()
     #:race 'Protoss #:minerals 420 #:vespene 120 #:supply-used 29 #:supply-cap 39))

  (define st-pvp (make-macro-engine-state))
  (define inp-pvp
    (mk-step-input #:frame 3630 #:race 'Protoss #:enemy-race 'Protoss
                   #:minerals 420 #:gas 120
                   #:supply-used 29 #:supply-cap 39
                   #:mineral-harvesters 19 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'nexus 1 'pylon 3 'gateway 2 'cybernetics-core 1 'assimilator 2)
                   #:units (hasheq 'probe 25 'stalker 2 'sentry 1)
                   #:produced-units (hasheq 'stalker 2 'sentry 1)
                   #:pending-upgrades '(warp-gate-research)
                   #:perception fp-lone-scout
                   #:owm owm-fog))
  (define-values (_w-fog scouts-fog) (build-bo-eval-world-and-scouts st-pvp inp-pvp))
  (check-false (bo-scout-signals-enemy-1base-allin? scouts-fog)
               "w24-b1: Unscouted enemy natural at 2:42 MUST NOT trigger enemy-1base-allin?")
  (check-false (bo-scout-signals-enemy-1base-double-gas? scouts-fog)
               "w24-b2: Unscouted enemy natural at 2:42 MUST NOT trigger enemy-1base-double-gas?")

  (define out-pvp (step-macro-engine! st-pvp inp-pvp))
  (check-equal? (bo-playbook-id (bo-front-result-active-playbook (macro-step-output-bo-front out-pvp)))
                'PvP-2GATE-EXPAND-BLINK-IMMORTAL
                "w24-b3: PvP stays on macro playbook instead of falsely branching to PvP-ANTI-1BASE-ALLIN")
  (check-equal? (macro-step-output-posture out-pvp) 'macro-expand
                "w24-b4: Lone scouting Probe + 35t Reaper keep posture in macro-expand (never defend-rush)")
  (check-true (orders-have-sym? (macro-step-output-orders out-pvp) 'nexus)
              "w24-b5: PvP immediately starts [29 expand] Natural Nexus without 522s delay")

  ;; Also verify 18 army supply vs `bel-enemy-sup = 0` stays in `'macro-expand` (< 28.0 counter-timing floor)
  (define out-18sup
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 4700 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 300 #:gas 100 #:supply-used 52 #:supply-cap 66
                    #:mineral-harvesters 30 #:gas-harvesters 4
                    #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'extractor 2)
                    #:units (hasheq 'drone 34 'queen 3 'roach 6))))
  (check-equal? (macro-step-output-posture out-18sup) 'macro-expand
                "w24-b6: 18 army supply vs unscouted enemy stays in macro-expand (floor raised to 28.0)")

  ;; Positive control: once our scout ACTUALLY inspects enemy natural `(140, 156)` after `nat-pro-frame`
  ;; (`4400f` > PvP `pro-natural-frame = 4350`) and confirms it empty (`'confirmed-empty`), `enemy-1base-allin?` DOES fire!
  (step-opponent-world-model!
   owm-fog
   (hasheq 'frame 4400 'race 'Protoss 'enemy-race 'Protoss
           'ally-units (list (mk-fp-unit 99 'adept 140.0 156.0)) ;; directly on enemy natural pad!
           'ally-buildings (list (mk-fp-unit 2 'nexus 32.0 32.0))
           'enemy-units '()
           'enemy-buildings '()
           'base-x 32.0 'base-y 32.0 'natural-x 52.0 'natural-y 32.0
           'enemy-x 160.0 'enemy-y 160.0 'enemy-expand-x 140.0 'enemy-expand-y 156.0))
  (define-values (_w-ver scouts-ver)
    (build-bo-eval-world-and-scouts
     (make-macro-engine-state)
     (struct-copy macro-step-input inp-pvp [frame 4400] [owm owm-fog])))
  (check-true (bo-scout-signals-enemy-1base-allin? scouts-ver)
              "w24-b7: Verified empty enemy natural pad past pro-nat timing triggers enemy-1base-allin?"))

(test-case "Keep the natural wall through a PvZ opening without moving PvT or cannon rush power"
  (define timing 'pvz-32p-8gate-chargelot-prism)
  (define (opening-placement id enemy used ready sym)
    (define out
      (step-macro-engine!
       (make-macro-engine-state)
       (mk-step-input #:frame (case used [(13 14) 448] [(16) 970] [else 2016])
                      #:race 'Protoss #:enemy-race enemy
                      #:override-playbook (lookup-playbook-by-id id)
                      #:minerals (if (< used 16) 115 425) #:gas 0
                      #:supply-used used #:supply-cap (if (< used 16) 15 23)
                      #:mineral-harvesters used #:gas-harvesters 0
                      #:ready-bldgs ready #:open-slots (hasheq 'worker used)
                      #:units (hasheq 'probe used))))
    (for/first ([o (in-list (macro-step-output-orders out))] #:when (eq? sym (macro-order-sym o)))
      (macro-order-placement-directive o)))
  (define start (hasheq 'nexus 1))
  (define powered (hasheq 'nexus 1 'pylon 1))
  (define expanded (hasheq 'nexus 2 'pylon 1 'gateway 1 'assimilator 1))
  (for ([id (list timing 'PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON)])
    (check-eq? (opening-placement id 'Zerg 14 start 'pylon) 'natural-wall)
    (check-eq? (opening-placement id 'Zerg 16 powered 'gateway) 'natural-wall)
    (check-eq? (opening-placement id 'Zerg 20 expanded 'cybernetics-core) 'natural-wall))
  (check-eq? (opening-placement timing 'Terran 13 start 'pylon) 'auto)
  (check-eq? (opening-placement timing 'Terran 16 powered 'gateway) 'auto)
  (check-eq? (opening-placement timing 'Terran 20 expanded 'cybernetics-core) 'auto)
  (check-eq? (opening-placement 'pvz-cannon-rush 'Zerg 13 start 'pylon) 'auto))

;; (c) PvZ starts Gateway strictly before Assimilator (even during Probe walk to natural-wall),
;;     and Terran starts Natural Command Center < 145s!
(let ()
  (define st-pvz (make-macro-engine-state))
  ;; Tick 1: 16 supply, Pylon ready, 160M, Probe walking to natural-wall (`gateway = 0` in `total-bldgs`)
  (define out-walk1
    (step-macro-engine!
     st-pvz
     (mk-step-input #:frame 896 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 160 #:gas 0 #:supply-used 16 #:supply-cap 23
                    #:mineral-harvesters 16 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 1)
                    #:total-bldgs (hasheq 'nexus 1 'pylon 1)
                    #:units (hasheq 'probe 16))))
  (check-true (orders-have-sym? (macro-step-output-orders out-walk1) 'gateway)
              "w24-c1: PvZ at 16 supply commits Gateway first")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-walk1) 'assimilator)
                   (reservations-have-sym? (macro-step-output-reservations out-walk1) 'assimilator))
               "w24-c2: PvZ does NOT commit or reserve Assimilator before Gateway is placed")

  ;; Tick 2: Probe walking to natural-wall (`gateway = 1` in in-flight `total-bldgs`, `supply-used = 16`),
  ;; minerals at 95M (>= 75M Assimilator!): `[17 assimilator]` STILL waits for 17 supply so Main Probe
  ;; cannot warp in Assimilator before wall Probe arrives at natural-wall (`pvz_assim_before_gate` fix)!
  (define out-walk2
    (step-macro-engine!
     st-pvz
     (mk-step-input #:frame 940 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 95 #:gas 0 #:supply-used 16 #:supply-cap 23
                    #:mineral-harvesters 16 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 1)
                    #:total-bldgs (hasheq 'nexus 1 'pylon 1 'gateway 1)
                    #:units (hasheq 'probe 16))))
  (check-false (orders-have-sym? (macro-step-output-orders out-walk2) 'assimilator)
               "w24-c3: At 16 supply (even with in-flight gateway=1), [17 assimilator] waits until 17 supply")

  ;; Tick 3: 17 supply (`gateway = 1` placed at wall), minerals = 80M -> Assimilator #1 starts!
  (define out-placed
    (step-macro-engine!
     st-pvz
     (mk-step-input #:frame 1080 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 80 #:gas 0 #:supply-used 17 #:supply-cap 23
                    #:mineral-harvesters 17 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 1)
                    #:total-bldgs (hasheq 'nexus 1 'pylon 1 'gateway 1)
                    #:units (hasheq 'probe 17))))
  (check-true (orders-have-sym? (macro-step-output-orders out-placed) 'assimilator)
              "w24-c4: At 17 supply after wall Gateway, Assimilator #1 commits cleanly")

  ;; Verify Terran natural CC starts < 145s across TvZ, TvT, and TvP closed-loop openings
  (for ([sc (in-list PEACEFUL-PRO-CURVE-SCRIPTS)])
    (define nat-start-sec #f)
    (define res-t
      (run-headless-macro-trajectory
       'Terran sc
       #:horizon-frames (SC2-SECONDS->FRAMES 160.0)
       #:fault-injector
       (lambda (hst out f)
         (when (and (not nat-start-sec)
                    (or (>= (length (hms-state-bases hst)) 2)
                        (ormap (lambda (o) (eq? (macro-order-kind o) 'expand))
                               (macro-step-output-orders out))))
           (set! nat-start-sec (/ (exact->inexact f) SC2-FASTER-FPS))))))
    (check-true (hms-trajectory-result-passed? res-t)
                (format "w24-c5: Terran ~a opening trajectory passes" sc))
    (check-true (and nat-start-sec (< nat-start-sec 145.0))
                (format "w24-c6: Terran ~a natural CC starts at ~as (< 145s)" sc nat-start-sec))))

;; =============================================================================
;; 9. Wave 2.4 Surgical Pass 2 Regression Suite (`#199`)
;; =============================================================================

;; (p2-a) Strict `proxy-or-missing-prod?` gating (`<= 1` base + physical proxy OR scouted empty main >= 1680)
(let ()
  ;; 1. Unscouted enemy main (`scouted-enemy-main? = #f`) at 2:35 with early Zergling/1-base inference:
  ;;    even if `inferred-proxy-rush-floor >= 0.55`, `proxy-or-missing-prod?` MUST stay `#f`!
  (define owm-unscouted (make-opponent-world-model 'Protoss))
  (step-opponent-world-model!
   owm-unscouted
   (hasheq 'frame 3500 'race 'Terran 'enemy-race 'Protoss
           'ally-units (list (mk-fp-unit 1 'scv 32.0 32.0))
           'ally-buildings (list (mk-fp-unit 2 'orbital-command 32.0 32.0))
           'enemy-units (list (mk-fp-unit 901 'adept 85.0 85.0)
                              (mk-fp-unit 902 'stalker 86.0 85.0))
           'enemy-buildings (list (mk-fp-unit 910 'assimilator 156.0 163.0)
                                  (mk-fp-unit 911 'assimilator 163.0 156.0))
           'base-x 32.0 'base-y 32.0 'natural-x 52.0 'natural-y 32.0
           'enemy-x 160.0 'enemy-y 160.0 'enemy-expand-x 140.0 'enemy-expand-y 156.0))
  (define fp-calm
    (build-frame-perception
     3500
     (list (mk-fp-unit 1 'scv 32.0 32.0))
     (list (mk-fp-unit 2 'orbital-command 32.0 32.0))
     '()
     '()
     #:race 'Terran #:minerals 410 #:vespene 50 #:supply-used 20 #:supply-cap 23))
  (check-false (verified-proxy-or-missing-prod? owm-unscouted fp-calm 'Protoss 3500)
               "w24-p2-1: Unscouted enemy main (only edge Assimilators seen) NEVER fires proxy-or-missing-prod?")

  ;; 2. Actually scouted empty Protoss main at `f = 1750 >= 1680` on 1 base -> `#t`!
  (define owm-empty-main (make-opponent-world-model 'Protoss))
  (step-opponent-world-model!
   owm-empty-main
   (hasheq 'frame 1750 'race 'Terran 'enemy-race 'Protoss
           'ally-units (list (mk-fp-unit 10 'reaper 160.0 160.0)) ;; inside enemy main!
           'ally-buildings (list (mk-fp-unit 2 'command-center 32.0 32.0))
           'enemy-units '()
           'enemy-buildings (list (mk-fp-unit 920 'nexus 160.0 160.0)
                                  (mk-fp-unit 921 'pylon 157.0 157.0)) ;; 0 Gateway/Forge!
           'base-x 32.0 'base-y 32.0 'natural-x 52.0 'natural-y 32.0
           'enemy-x 160.0 'enemy-y 160.0 'enemy-expand-x 140.0 'enemy-expand-y 156.0))
  (check-true (verified-proxy-or-missing-prod? owm-empty-main fp-calm 'Protoss 1750)
              "w24-p2-2: Scouted empty Protoss main at f=1750 (>=1680) on 1 base fires proxy-or-missing-prod?")

  ;; 3. `#10` (`b=1/2`) regression: once `conf-enemy-bases == 2`, `proxy-or-missing-prod?` MUST be `#f`!
  (step-opponent-world-model!
   owm-empty-main
   (hasheq 'frame 2400 'race 'Terran 'enemy-race 'Protoss
           'ally-units (list (mk-fp-unit 10 'reaper 140.0 156.0))
           'ally-buildings (list (mk-fp-unit 2 'orbital-command 32.0 32.0))
           'enemy-units '()
           'enemy-buildings (list (mk-fp-unit 922 'nexus 140.0 156.0)) ;; 2nd base confirmed!
           'base-x 32.0 'base-y 32.0 'natural-x 52.0 'natural-y 32.0
           'enemy-x 160.0 'enemy-y 160.0 'enemy-expand-x 140.0 'enemy-expand-y 156.0))
  (check-false (verified-proxy-or-missing-prod? owm-empty-main fp-calm 'Protoss 2400)
               "w24-p2-3: Confirmed 2nd enemy base (conf-enemy-bases=2) immediately clears proxy-or-missing-prod?"))

;; (p2-b) Live-SC2 `UpgradeToOrbital` (`1516`) detection, TvT Factory-before-CC, & `sav=bunker` breach guard
(let ()
  ;; 1. Live-SC2 CC morphing to Orbital (`order-ability-id = 1516`, `type = 'command-center`, `tot['orbital-command'] = 0`)
  (define morphing-cc
    (hash-set (hash-set (mk-fp-unit 2 'command-center 32.0 32.0) 'order-ability-id 1516)
              'orders (list (hasheq 'ability-id 1516))))
  (define fp-oc-morph
    (build-frame-perception
     2016
     (list (mk-fp-unit 1 'scv 32.0 32.0) (mk-fp-unit 3 'reaper 50.0 50.0))
     (list morphing-cc
           (mk-fp-unit 4 'supply-depot 36.0 32.0)
           (mk-fp-unit 5 'barracks 38.0 34.0)
           (mk-fp-unit 6 'refinery 30.0 36.0))
     '()
     '()
     #:race 'Terran #:minerals 405 #:vespene 40 #:supply-used 19 #:supply-cap 23))
  (define st-tvp (make-macro-engine-state))
  (define inp-tvp-oc
    (mk-step-input #:frame 2016 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 405 #:gas 40 #:supply-used 19 #:supply-cap 23
                   #:mineral-harvesters 15 #:gas-harvesters 3
                   #:ready-bldgs (hasheq 'command-center 1 'supply-depot 1 'barracks 1 'refinery 1)
                   #:total-bldgs (hasheq 'command-center 1 'supply-depot 1 'barracks 1 'refinery 1)
                   #:units (hasheq 'scv 18 'reaper 1)
                   #:perception fp-oc-morph))
  (define-values (w-oc _sc-oc) (build-bo-eval-world-and-scouts st-tvp inp-tvp-oc))
  (check-equal? (hash-ref (bo-eval-world-total-buildings w-oc) 'orbital-command 0) 1
                "w24-p2-4: Live-SC2 CC with order 1516 + matching orders list counts as exactly 1 orbital-command (zero double-count)")
  (check-equal? (hash-ref (bo-eval-world-total-buildings w-oc) 'command-center 0) 1
                "w24-p2-5: Parent command-center equivalence stays 1 (not inflated to 2) during 1516 morph")
  (define out-tvp-oc (step-macro-engine! (make-macro-engine-state) inp-tvp-oc))
  (check-true (orders-have-sym? (macro-step-output-orders out-tvp-oc) 'command-center)
              "w24-p2-6: TvP [@started:orbital-command expand] commits Natural CC immediately at 1:30 during 1516 morph")

  ;; Also check no double-count when `tot` ALREADY counted `orbital-command = 1`
  (define-values (w-oc-dup _sc-oc2)
    (build-bo-eval-world-and-scouts
     (make-macro-engine-state)
     (struct-copy macro-step-input inp-tvp-oc
                  [total-bldg-counts (hasheq 'command-center 1 'orbital-command 1 'supply-depot 1 'barracks 1 'refinery 1)])))
  (check-equal? (hash-ref (bo-eval-world-total-buildings w-oc-dup) 'orbital-command 0) 1
                "w24-p2-7: When tot already includes in-progress orbital-command=1, tot-aug does not double-count to 2")

  ;; 2. Verify TvT orders Rax-first (`[16 barracks]` before `[16 refinery]`) and Natural CC before `[20 factory]`
  (define tvt-pb (lookup-playbook-by-id 'TvT-DOUBLE-GAS-111-RAVEN-TANK))
  (define tvt-step-syms (map bo-step-target-sym (bo-playbook-steps tvt-pb)))
  (define rax-idx (index-of tvt-step-syms 'barracks))
  (define gas-idx (index-of tvt-step-syms 'refinery))
  (define fac-idx (index-of tvt-step-syms 'factory))
  (define exp-idx (index-of tvt-step-syms 'command-center))
  (check-true (and (integer? rax-idx) (integer? gas-idx) (< rax-idx gas-idx)
                   (integer? fac-idx) (integer? exp-idx) (< exp-idx fac-idx))
              "w56-p0-3: TvT-DOUBLE-GAS-111-RAVEN-TANK places [16 barracks] before [16 refinery] and Natural CC before [20 factory]")

  ;; 3. `#15` Contested base breach `sav=bunker` starvation guard (`< 150M` + open `barracks`/`factory` slots)
  (define anti-proxy-pb (lookup-playbook-by-id 'TvX-ANTI-PROXY-BUNKER-TANK))
  (define fp-reaper-breach
    (build-frame-perception
     4100
     (list (mk-fp-unit 1 'scv 32.0 32.0) (mk-fp-unit 2 'marine 34.0 32.0) (mk-fp-unit 3 'marine 34.5 32.5))
     (list (mk-fp-unit 10 'orbital-command 32.0 32.0)
           (mk-fp-unit 11 'supply-depot 36.0 32.0)
           (mk-fp-unit 12 'supply-depot 36.0 34.0)
           (mk-fp-unit 13 'barracks 38.0 34.0)
           (mk-fp-unit 14 'refinery 30.0 36.0)
           (mk-fp-unit 15 'refinery 34.0 36.0))
     ;; 4 enemy Reapers (`4 * 100 = 400 >= 175` val) right inside our main (`14t` away)!
     (list (mk-fp-unit 901 'reaper 40.0 32.0)
           (mk-fp-unit 902 'reaper 40.5 32.5)
           (mk-fp-unit 903 'reaper 41.0 32.0)
           (mk-fp-unit 904 'reaper 41.5 32.5))
     '()
     #:race 'Terran #:minerals 75 #:vespene 80 #:supply-used 22 #:supply-cap 31))
  (define st-breach (make-macro-engine-state))
  (define out-breach-75m
    (step-macro-engine!
     st-breach
     (mk-step-input #:frame 4100 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 75 #:gas 80 #:supply-used 22 #:supply-cap 31
                    #:mineral-harvesters 14 #:gas-harvesters 4
                    #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 2 'barracks 1 'refinery 2)
                    #:total-bldgs (hasheq 'orbital-command 1 'supply-depot 2 'barracks 1 'refinery 2)
                    #:units (hasheq 'scv 18 'marine 2)
                    #:produced-units (hasheq 'marine 4)
                    #:open-slots (hasheq 'barracks 1 'barracks-naked 1 'townhall-any 1 'worker 14)
                    #:perception fp-reaper-breach
                    #:override-playbook anti-proxy-pb)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-breach-75m) 'bunker)
               "w24-p2-9: Under contested Reaper breach at 75M (<150M), Bunker does NOT lock mineral escrow")
  (check-true (orders-have-sym? (macro-step-output-orders out-breach-75m) 'marine)
              "w24-p2-10: Freed 75M immediately trains an active Marine defender from open Barracks"))

;; (p2-c) `#17` Anti-Air Starvation Fix Under `imminent-home-danger?` / `'defend-rush` (`Tempests` vs Zerg)
(let ()
  ;; 6 enemy Tempests (`6 * 425 = 2550` air val) inside `22t` of Natural Hatchery (`52, 32`) -> `'defend-rush`!
  (define fp-tempests
    (build-frame-perception
     14000
     (list (mk-fp-unit 1 'drone 32.0 32.0) (mk-fp-unit 2 'queen 52.0 33.0))
     (list (mk-fp-unit 10 'lair 32.0 32.0)
           (mk-fp-unit 11 'hatchery 52.0 32.0)
           (mk-fp-unit 12 'hatchery 32.0 56.0)
           (mk-fp-unit 13 'spawning-pool 35.0 30.0)
           (mk-fp-unit 14 'spire 29.0 30.0)
           (mk-fp-unit 15 'hydralisk-den 30.0 28.0))
     (for/list ([i (in-range 6)])
       (mk-fp-unit (+ 950 i) 'tempest (+ 68.0 (* 0.5 i)) 34.0)) ;; 16..18t from Natural Hatchery!
     '()
     #:race 'Zerg #:minerals 300 #:vespene 436 #:supply-used 90 #:supply-cap 130))
  ;; Even with stale ground units in OWM (`10` Stalkers + `6` Tempests), visible enemy force is 100% Tempests
  (define owm-skytoss
    (mk-owm-summary #:frame 14000 #:enemy-race 'Protoss
                    #:confirmed-bases 3 #:believed-army-sup 50 #:imminent-sup 42
                    #:req-aa? #t
                    #:known-units (hasheq 'tempest 6 'stalker 8 'zealot 6)))

  ;; 1. At `300M / 436G` with `4` Larvae: morphs `corruptor` / `hydralisk` and ZERO `zergling`!
  (define out-300m
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 14000 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 300 #:gas 436 #:supply-used 90 #:supply-cap 130
                    #:larva-count 4 #:mineral-harvesters 44 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'spire 1
                                          'hydralisk-den 1 'extractor 4 'spore-crawler 4)
                    #:units (hasheq 'drone 56 'queen 3 'overlord 14 'zergling 10)
                    #:perception fp-tempests
                    #:owm owm-skytoss)))
  (check-equal? (macro-step-output-posture out-300m) 'defend-rush
                "w24-p2-11: 6 Tempests within 18t trigger defend-rush posture")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-300m) 'corruptor)
                  (orders-have-sym? (macro-step-output-orders out-300m) 'hydralisk))
              "w24-p2-12: At 300M/436G under defend-rush, Zerg immediately morphs Corruptor/Hydralisk")
  (check-false (orders-have-sym? (macro-step-output-orders out-300m) 'zergling)
               "w24-p2-13: Zerg commits ZERO ground-only Zerglings underneath 6 Tempests")

  ;; 2. At `75M / 436G` with `3` Larvae: reserves `corruptor` at `'T1-core` and commits ZERO `zergling`!
  (define out-75m
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 14020 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 75 #:gas 436 #:supply-used 90 #:supply-cap 130
                    #:larva-count 3 #:mineral-harvesters 44 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'spire 1
                                          'hydralisk-den 1 'extractor 4 'spore-crawler 4)
                    #:units (hasheq 'drone 56 'queen 3 'overlord 14 'zergling 10)
                    #:perception fp-tempests
                    #:owm owm-skytoss)))
  (check-true (or (reservations-have-sym? (macro-step-output-reservations out-75m) 'corruptor)
                  (reservations-have-sym? (macro-step-output-reservations out-75m) 'hydralisk))
              "w24-p2-14: At 75M/436G under defend-rush, Zerg reserves 1 Corruptor/Hydralisk instead of Zeno-draining 50M")
  (check-false (orders-have-sym? (macro-step-output-orders out-75m) 'zergling)
               "w24-p2-15: At 75M/436G under defend-rush, Zergling does NOT eat the 75M needed for Corruptor")

  ;; 3. Pre-Spire Zerg under `'defend-rush` vs Tempests (`lair` ready, `spire = 0`, `250M / 250G`):
  ;;    still unlocks `'spire` at `'T1-core` even while `imminent-home-danger? = #t`!
  (define out-prespire
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 11000 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 250 #:gas 250 #:supply-used 74 #:supply-cap 106
                    #:larva-count 3 #:mineral-harvesters 38 #:gas-harvesters 8
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'extractor 3 'spore-crawler 4)
                    #:units (hasheq 'drone 46 'queen 3 'overlord 12)
                    #:perception fp-tempests
                    #:owm owm-skytoss)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-prespire) 'spire)
                  (reservations-have-sym? (macro-step-output-reservations out-prespire) 'spire))
              "w24-p2-16: Core anti-air Spire stays unlocked at T1-core even under imminent-home-danger?"))

;; =============================================================================
;; 9. Wave 2.5 Generalized Structural Fixes (Worker Continuity, Neural Larva,
;;    Addon-Before-Filler TvT Siege Tank, & Universal Bounded Cheese Lifecycle)
;; =============================================================================
(printf "[9/9] Verifying Disjoint Worker Continuity, Neural Larva Split, Addon-Before-Filler, & Cheese->Macro Lifecycle...\n")

;; (a) Disjoint TownHall Worker Continuity Law (Terran & Protoss):
;; Saving for a 400M 3rd CC / Nexus NEVER pauses continuous SCV / Probe training!
(let ()
  (define st-t (make-macro-engine-state))
  (define out-t
    (step-macro-engine!
     st-t
     (mk-step-input #:frame 6500 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 340 #:gas 40
                    #:supply-used 54 #:supply-cap 78
                    #:mineral-harvesters 24 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 5 'barracks 3
                                          'barracks-techlab 1 'barracks-reactor 2
                                          'factory 1 'factory-techlab 1 'refinery 2)
                    #:owm (mk-owm-summary #:frame 6500 #:enemy-race 'Protoss #:confirmed-bases 2)
                    #:units (hasheq 'scv 30 'marine 12 'marauder 3 'siege-tank 1))))
  (check-true (orders-have-sym? (macro-step-output-orders out-t) 'scv)
              "w25-a1: Terran at 340M trains SCVs at T1-core while saving for 400M 3rd Command Center")
  (check-true (reservations-have-sym? (macro-step-output-reservations out-t) 'command-center)
              "w25-a2: Terran simultaneously reserves 400M 3rd Command Center")
  (check-not-false (regexp-match? #rx"\\[GOAL_NET\\]" (macro-step-output-telemetry-line out-t))
                   "w25-a3: [MACRO_V2] telemetry-line appends [GOAL_NET] goal-cortex activations")

  (define st-p (make-macro-engine-state))
  (define out-p
    (step-macro-engine!
     st-p
     (mk-step-input #:frame 6500 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 320 #:gas 40
                    #:supply-used 54 #:supply-cap 78
                    #:mineral-harvesters 24 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 5 'gateway 3 'warp-gate 3
                                          'cybernetics-core 1 'robotics-facility 1 'assimilator 2)
                    #:researched-upgrades '(warp-gate-research)
                    #:owm (mk-owm-summary #:frame 6500 #:enemy-race 'Terran #:confirmed-bases 2)
                    #:units (hasheq 'probe 30 'stalker 8 'immortal 1))))
  (check-true (orders-have-sym? (macro-step-output-orders out-p) 'probe)
              "w25-a4: Protoss at 320M trains Probes at T1-core while saving for 400M 3rd Nexus")
  (check-true (reservations-have-sym? (macro-step-output-reservations out-p) 'nexus)
              "w25-a5: Protoss simultaneously reserves 400M 3rd Nexus"))

;; (b) Continuous Neural Larva Split (Zerg):
;; Under mild mid-map threat, Zerg produces BOTH Drones AND combat units on the same step!
(let ()
  (define owm-midmap
    (mk-owm-summary #:frame 6200 #:enemy-race 'Terran
                    #:confirmed-bases 2 #:believed-army-sup 18 #:believed-army-val 1350
                    #:imminent-sup 12
                    #:known-units (hasheq 'marine 10 'marauder 3)))
  (define st-z (make-macro-engine-state))
  (define out-z
    (step-macro-engine!
     st-z
     (mk-step-input #:frame 6200 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 350 #:gas 100
                    #:supply-used 52 #:supply-cap 76 #:larva-count 4
                    #:mineral-harvesters 24 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'extractor 2
                                          'spawning-pool 1 'roach-warren 1)
                    #:units (hasheq 'drone 30 'queen 3 'roach 4 'overlord 8)
                    #:researched-upgrades '(metabolic-boost)
                    #:owm owm-midmap)))
  (define z-ords (macro-step-output-orders out-z))
  (define drone-cnt (orders-count-for-sym z-ords 'drone))
  (define army-cnt (+ (orders-count-for-sym z-ords 'roach)
                      (orders-count-for-sym z-ords 'zergling)))
  (check-equal? (macro-step-output-posture out-z) 'macro-expand
                "w25-b1: Mild mid-map threat stays in macro-expand (no false defend-rush)")
  (check-true (and (>= drone-cnt 1) (< drone-cnt 4))
              (format "w25-b2: Zerg neural Larva split allocates partial Larva quota to Drones (got ~a/4)" drone-cnt))
  (check-true (>= army-cnt 1)
              (format "w25-b3: Zerg neural Larva split simultaneously produces combat units (got ~a)" army-cnt)))

(test-case "TvT uses the first Factory Tech Lab for a tank even when the scouting Hellion died"
  (define pb (lookup-playbook-by-id 'TvT-DOUBLE-GAS-111-RAVEN-TANK))
  (define ready (hasheq 'orbital-command 2 'supply-depot 3 'refinery 2 'barracks 2
                        'barracks-techlab 1 'factory 1 'factory-techlab 1))
  (for* ([live '(0 1)] [minerals '(100 150)])
    (define out
      (step-macro-engine!
       (make-macro-engine-state)
       (mk-step-input #:frame 5660 #:race 'Terran #:enemy-race 'Terran
                      #:minerals minerals #:gas 180 #:supply-used 36 #:supply-cap 54
                      #:mineral-harvesters 23 #:gas-harvesters 6
                      #:ready-bldgs ready #:total-bldgs (hash-set ready 'starport 1)
                      #:units (hasheq 'scv 29 'marine 7 'hellion live)
                      #:produced-units (hasheq 'hellion 1 'reaper 1)
                      #:open-slots (hasheq 'factory-techlab 1 'barracks-techlab 1
                                           'barracks-techlab-research 1)
                      #:override-playbook pb)))
    (define orders (macro-step-output-orders out))
    (check-false (orders-have-sym? orders 'hellion))
    (check-false (orders-have-sym? orders 'stimpack))
    (if (= minerals 150)
        (check-true (orders-have-sym? orders 'siege-tank))
        (check-true (reservations-have-sym? (macro-step-output-reservations out) 'siege-tank)))))

(test-case "TvT finishes its scout before attaching the lab and keeps air cover"
  (define starts (make-hasheq))
  (define overlap? #f)
  (run-headless-macro-trajectory
   'Terran 'peaceful-macro-mirror #:dt-frames 16
   #:playbook (lookup-playbook-by-id 'TvT-DOUBLE-GAS-111-RAVEN-TANK)
   #:horizon-frames (SC2-SECONDS->FRAMES 300)
   #:fault-injector
   (lambda (st out frame)
     (define tasks (hms-state-in-progress st))
     (when (> (for/sum ([task tasks]
                        #:when (memq (hms-in-progress-producer-slot task)
                                     '(factory-naked factory-bare factory-techlab)))
                1)
              (hash-ref (hms-state-ready-buildings st) 'factory 0))
       (set! overlap? #t))
     (for ([task tasks])
       (hash-ref! starts (hms-in-progress-id task) (lambda () (hms-in-progress-start-frame task))))))
  (check-false overlap?)
  (define (start sym) (hash-ref starts sym))
  (check-true (< (start 'hellion) (start 'factory-techlab) (start 'siege-tank) (start 'stimpack)))
  (check-true (< (start 'starport) (start 'viking-fighter) (start 'raven))))

;; (c) Addon-Before-Filler Facility Law (`TVT_ZERO_TANK` structural fix):
;; Bare Factory attaches/reserves `factory-techlab` at T1-core and trains `siege-tank` instead of 10 `widow-mine`s!
(let ()
  (define owm-tvt
    (mk-owm-summary #:frame 5800 #:enemy-race 'Terran
                    #:confirmed-bases 2 #:believed-army-sup 18 #:believed-army-val 1400
                    #:imminent-sup 8
                    #:known-units (hasheq 'marine 12 'siege-tank-sieged 2)))

  ;; 1. At 200M/100G with bare Factory: commits `factory-techlab` and ZERO `widow-mine`/`hellion`!
  (define out-bare-commit
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 5800 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 200 #:gas 100
                    #:supply-used 48 #:supply-cap 70
                    #:mineral-harvesters 28 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 4 'refinery 2
                                          'barracks 2 'barracks-reactor 1 'barracks-techlab 1
                                          'factory 1 'starport 1 'starport-reactor 1)
                    #:units (hasheq 'scv 34 'marine 10)
                    #:researched-upgrades '(stimpack)
                    #:owm owm-tvt)))
  (check-true (orders-have-sym? (macro-step-output-orders out-bare-commit) 'factory-techlab)
              "w25-c1: Bare TvT Factory commits factory-techlab at T1-core before unit filler")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-bare-commit) 'widow-mine)
                   (orders-have-sym? (macro-step-output-orders out-bare-commit) 'hellion))
               "w25-c2: Bare TvT Factory commits ZERO widow-mine/hellion while attaching factory-techlab")

  ;; 2. At 180M/15G (< 25G for TechLab): reserves `factory-techlab` and locks bare Factory against `hellion`!
  (define out-bare-res
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 5800 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 180 #:gas 15
                    #:supply-used 48 #:supply-cap 70
                    #:mineral-harvesters 28 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 4 'refinery 2
                                          'barracks 2 'barracks-reactor 1 'barracks-techlab 1
                                          'factory 1 'starport 1 'starport-reactor 1)
                    #:units (hasheq 'scv 34 'marine 10)
                    #:researched-upgrades '(stimpack)
                    #:owm owm-tvt)))
  (check-true (reservations-have-sym? (macro-step-output-reservations out-bare-res) 'factory-techlab)
              "w25-c3: Gas-pinched bare TvT Factory reserves factory-techlab at T1-core")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-bare-res) 'widow-mine)
                   (orders-have-sym? (macro-step-output-orders out-bare-res) 'hellion))
               "w25-c4: Reserved factory-techlab locks bare Factory so 0G Hellion cannot hijack it")

  ;; 3. Multi-step TvT rollout from bare Factory: builds factory-techlab + >= 3 Siege Tanks, 0 Widow Mines!
  (define st-roll (make-macro-engine-state))
  (define rdy-roll (make-hasheq '((orbital-command . 3) (supply-depot . 6) (refinery . 3)
                                  (barracks . 3) (barracks-reactor . 2) (barracks-techlab . 1)
                                  (factory . 1) (starport . 1) (starport-reactor . 1))))
  (define units-roll (make-hasheq '((scv . 44) (marine . 10))))
  (define roll-min 260)
  (define roll-gas 140)
  (define roll-upgs '(stimpack combat-shield))
  (define roll-pend-upgs '())
  (for ([step-i (in-range 14)])
    (define fr (+ 6000 (* step-i 320)))
    (define out-r
      (step-macro-engine!
       st-roll
       (mk-step-input #:frame fr #:race 'Terran #:enemy-race 'Terran
                      #:minerals roll-min #:gas roll-gas
                      #:supply-used (+ 54 (* step-i 4)) #:supply-cap 160
                      #:mineral-harvesters 35 #:gas-harvesters 9
                      #:ready-bldgs (for/hasheq ([(k v) (in-hash rdy-roll)]) (values k v))
                      #:total-bldgs (for/hasheq ([(k v) (in-hash rdy-roll)]) (values k v))
                      #:units (for/hasheq ([(k v) (in-hash units-roll)]) (values k v))
                      #:researched-upgrades roll-upgs
                      #:pending-upgrades roll-pend-upgs
                      #:owm owm-tvt)))
    (for ([o (in-list (macro-step-output-orders out-r))])
      (define sym (macro-order-sym o))
      (define cnt (macro-order-count o))
      (define node (lookup-sc2-tech-node sym))
      (when node
        (set! roll-min (max 0 (- roll-min (* cnt (sc2-tech-node-min-cost node)))))
        (set! roll-gas (max 0 (- roll-gas (* cnt (sc2-tech-node-gas-cost node))))))
      (case (macro-order-kind o)
        [(build expand addon)
         (hash-update! rdy-roll sym (lambda (c) (+ c cnt)) 0)]
        [(morph-bldg)
         (when (memq sym '(orbital-command planetary-fortress))
           (hash-set! rdy-roll 'command-center (max 0 (sub1 (hash-ref rdy-roll 'command-center 0)))))
         (hash-update! rdy-roll sym (lambda (c) (+ c cnt)) 0)]
        [(research)
         (unless (memq sym roll-pend-upgs)
           (set! roll-pend-upgs (cons sym roll-pend-upgs)))]
        [(train-batch)
         (hash-update! units-roll sym (lambda (c) (+ c cnt)) 0)]
        [else (void)]))
    (set! roll-min (+ roll-min 320))
    (set! roll-gas (+ roll-gas 135)))
  (check-true (>= (hash-ref rdy-roll 'factory-techlab 0) 1)
              "w25-c5: TvT bare Factory attaches factory-techlab in closed-loop rollout")
  (check-true (>= (hash-ref units-roll 'siege-tank 0) 3)
              (format "w25-c6: TvT Factory produces >= 3 Siege Tanks (got ~a)" (hash-ref units-roll 'siege-tank 0)))
  (check-equal? (hash-ref units-roll 'widow-mine 0) 0
                "w25-c7: TvT Factory produces 0 Widow Mines instead of 10 Widow Mines"))

;; (d) Universal Bounded Playbook Lifecycle (`vc` 1-Base Cheese Lockout Fix):
;; Starting on a 1-base cheese playbook (`max-bases = 1`, `worker-cap = 19..20`), once
;; `fallback-sec` elapses, `vc` transitions to its `#:followup` macro playbook and reaches
;; `>= 3` bases and `>= 45` workers by `10:00` (`frame = 13440`)!
(define (run-cheese-to-10min-rollout cheese-id)
  (define cheese-pb (lookup-playbook-by-id cheese-id))
  (define race (bo-playbook-race cheese-pb))
  (define mu (bo-playbook-matchup cheese-pb))
  (define enemy-race
    (case mu
      [(ZvZ TvZ PvZ) 'Zerg]
      [(ZvT TvT PvT) 'Terran]
      [else          'Protoss]))
  (define st (make-macro-engine-state))
  (define minerals 50.0)
  (define gas 0.0)
  (define rdy-bldgs (make-hasheq))
  (define units (make-hasheq))
  (define r-upgs '())
  (define p-upgs '())
  (define pending-tasks '())

  (hash-set! rdy-bldgs (race-expand-sym race) 1)
  (hash-set! units (race-worker-sym race) 12)
  (when (eq? race 'Zerg)
    (hash-set! units 'overlord 1))

  (define saw-cheese-posture? #f)
  (define saw-followup-branch? #f)
  (define larva-pool 3.0)

  (for ([frame (in-range 0 13448 16)])
    (define still-pending '())
    (for ([t (in-list pending-tasks)])
      (if (<= (vector-ref t 0) frame)
          (let ([k (vector-ref t 1)]
                [sym (vector-ref t 2)]
                [cnt (vector-ref t 3)])
            (case k
              [(bldg morph-bldg)
               (when (and (eq? k 'morph-bldg) (eq? sym 'orbital-command))
                 (hash-set! rdy-bldgs 'command-center
                            (max 0 (sub1 (hash-ref rdy-bldgs 'command-center 0)))))
               (when (and (eq? k 'morph-bldg) (eq? sym 'lair))
                 (hash-set! rdy-bldgs 'hatchery
                            (max 0 (sub1 (hash-ref rdy-bldgs 'hatchery 0)))))
               (hash-set! rdy-bldgs sym (+ cnt (hash-ref rdy-bldgs sym 0)))
               (when (and (eq? sym 'gateway) (memq 'warp-gate-research r-upgs))
                 (hash-set! rdy-bldgs 'gateway (max 0 (- (hash-ref rdy-bldgs 'gateway 0) cnt)))
                 (hash-set! rdy-bldgs 'warp-gate (+ cnt (hash-ref rdy-bldgs 'warp-gate 0))))]
              [(research)
               (set! p-upgs (remove sym p-upgs))
               (unless (memq sym r-upgs)
                 (set! r-upgs (cons sym r-upgs)))
               (when (eq? sym 'warp-gate-research)
                 (define gw-cnt (hash-ref rdy-bldgs 'gateway 0))
                 (when (> gw-cnt 0)
                   (hash-set! rdy-bldgs 'gateway 0)
                   (hash-set! rdy-bldgs 'warp-gate (+ gw-cnt (hash-ref rdy-bldgs 'warp-gate 0)))))]
              [(unit)
               (define spawned (* cnt (sc2-unit-spawn-count sym)))
               (hash-set! units sym (+ spawned (hash-ref units sym 0)))]
              [else (void)]))
          (set! still-pending (cons t still-pending))))
    (set! pending-tasks still-pending)

    (define tot-bldgs (hash-copy rdy-bldgs))
    (define tot-units (hash-copy units))
    (define busy-slots (make-hasheq))
    (define pend-sup 0)
    (for ([t (in-list pending-tasks)])
      (define k (vector-ref t 1))
      (define sym (vector-ref t 2))
      (define cnt (vector-ref t 3))
      (define tslot (vector-ref t 5))
      (when (eq? sym (race-supply-sym race))
        (set! pend-sup (+ pend-sup (vector-ref t 4))))
      (unless (memq tslot '(worker larva))
        (hash-set! busy-slots tslot (+ cnt (hash-ref busy-slots tslot 0))))
      (case k
        [(bldg morph-bldg)
         (hash-set! tot-bldgs sym (+ cnt (hash-ref tot-bldgs sym 0)))]
        [(unit)
         (hash-set! tot-units sym (+ (* cnt (sc2-unit-spawn-count sym))
                                     (hash-ref tot-units sym 0)))]
        [else (void)]))

    (define r-bases (count-equivalent-structures rdy-bldgs (race-expand-sym race)))
    (define r-geysers (hash-ref rdy-bldgs (race-geyser-sym race) 0))
    (define w-alive (hash-ref units (race-worker-sym race) 12))
    (define gw (min (* 3 r-geysers) (max 0 (quotient w-alive 4))))
    (define mw (max 0 (- w-alive gw)))
    (define dt (/ 16.0 SC2-FASTER-FPS))
    (define-values (mr gr)
      (compute-live-income-rates mw gw
                                 #:ready-bases (max 1 r-bases)
                                 #:active-mules (hash-ref rdy-bldgs 'orbital-command 0)
                                 #:ready-geysers r-geysers))
    (set! minerals (+ minerals (* mr dt)))
    (set! gas (+ gas (* gr dt)))
    (when (eq? race 'Zerg)
      (define n-h (max 1 r-bases))
      (define q-cnt (hash-ref units 'queen 0))
      (define lv-rate (+ (* n-h (/ 1.0 11.0)) (* (min n-h q-cnt) (/ 3.0 29.0))))
      (set! larva-pool (min (* 19.0 n-h) (+ larva-pool (* lv-rate dt)))))

    (define sup-cap
      (min 200
           (case race
             [(Zerg) (+ (* 6 (count-equivalent-structures rdy-bldgs 'hatchery))
                        (* 8 (hash-ref units 'overlord 0))
                        (* 8 (hash-ref units 'overseer 0)))]
             [(Protoss) (+ (* 15 (hash-ref rdy-bldgs 'nexus 0))
                           (* 8 (hash-ref rdy-bldgs 'pylon 0)))]
             [else (+ (* 15 (count-equivalent-structures rdy-bldgs 'command-center))
                      (* 8 (hash-ref rdy-bldgs 'supply-depot 0)))])))
    ;; Model cheese combat trades during `< fallback-sec` so un-traded Zerglings do not fill 200/200 supply
    (when (< (/ frame SC2-FASTER-FPS)
             (bo-cheese-meta-fallback-macro-sec (bo-playbook-cheese-meta cheese-pb)))
      (for ([cu (in-list '(zergling marauder marine zealot stalker))])
        (define cap-cnt (if (eq? cu 'zergling) 28 12))
        (when (> (hash-ref units cu 0) cap-cnt)
          (hash-set! units cu cap-cnt)
          (hash-set! tot-units cu cap-cnt))))
    (define sup-used
      (for/sum ([(u cnt) (in-hash tot-units)])
        (define n (lookup-sc2-tech-node u))
        (if n
            (inexact->exact (ceiling (* (/ (exact->inexact cnt) (sc2-unit-spawn-count u))
                                        (sc2-tech-node-supply-cost n))))
            0)))

    (define base-inp
      (mk-step-input #:frame frame
                     #:race race
                     #:enemy-race enemy-race
                     #:minerals (inexact->exact (floor minerals))
                     #:gas (inexact->exact (floor gas))
                     #:supply-used sup-used
                     #:supply-cap sup-cap
                     #:pending-supply pend-sup
                     #:larva-count (if (eq? race 'Zerg) (inexact->exact (floor larva-pool)) 0)
                     #:mineral-harvesters mw
                     #:gas-harvesters gw
                     #:ready-bldgs (for/hasheq ([(k v) (in-hash rdy-bldgs)]) (values k v))
                     #:total-bldgs (for/hasheq ([(k v) (in-hash tot-bldgs)]) (values k v))
                     #:units (for/hasheq ([(k v) (in-hash tot-units)]) (values k v))
                     #:researched-upgrades r-upgs
                     #:pending-upgrades p-upgs
                     #:override-playbook (if (< (/ frame SC2-FASTER-FPS)
                                                (bo-cheese-meta-fallback-macro-sec
                                                 (bo-playbook-cheese-meta cheese-pb)))
                                             cheese-pb
                                             #f)))
    (define tmp-led (make-resource-ledger base-inp))
    (define cur-open
      (for/hasheq ([(s cnt) (in-hash (resource-ledger-open-slots tmp-led))])
        (define b
          (cond
            [(eq? s 'townhall-any)
             (+ (hash-ref busy-slots 'townhall-any 0)
                (hash-ref busy-slots 'townhall-bare 0)
                (hash-ref busy-slots 'townhall-hatch 0)
                (hash-ref busy-slots 'townhall-lair 0))]
            [(eq? s 'gateway)
             (+ (hash-ref busy-slots 'gateway 0) (hash-ref busy-slots 'warp-gate 0))]
            [else (hash-ref busy-slots s 0)]))
        (values s (max 0 (- cnt b)))))
    (define out (step-macro-engine! st (struct-copy macro-step-input base-inp [open-slots cur-open])))

    (when (eq? (macro-step-output-posture out) 'cheese-commit)
      (set! saw-cheese-posture? #t))
    (when (eq? (bo-front-result-branched-reason (macro-step-output-bo-front out))
               'cheese-fallback-followup)
      (set! saw-followup-branch? #t))

    (for ([o (in-list (macro-step-output-orders out))])
      (define sym (macro-order-sym o))
      (define cnt (macro-order-count o))
      (define oslot (macro-order-producer-slot o))
      (define node (lookup-sc2-tech-node sym))
      (when node
        (define cost-m (* cnt (sc2-tech-node-min-cost node)))
        (define cost-g (* cnt (sc2-tech-node-gas-cost node)))
        (when (and (>= minerals cost-m) (>= gas cost-g))
          (set! minerals (- minerals cost-m))
          (set! gas (- gas cost-g))
          (when (eq? oslot 'larva)
            (set! larva-pool (max 0.0 (- larva-pool (exact->inexact cnt)))))
          (when (eq? (macro-order-kind o) 'morph-unit-batch)
            (define-values (mp mp-cnt) (tech-node-morph-parent sym))
            (when mp
              (hash-set! units mp (max 0 (- (hash-ref units mp 0) (* cnt (max 1 mp-cnt)))))))
          (when (and (eq? race 'Zerg) (memq (macro-order-kind o) '(build expand)))
            (hash-set! units 'drone (max 1 (- (hash-ref units 'drone 12) cnt))))
          (define done-f (+ frame (sc2-tech-node-build-frames node)))
          (define s-gain (* cnt (sc2-tech-node-supply-provided node)))
          (define k
            (case (macro-order-kind o)
              [(build expand addon) 'bldg]
              [(morph-bldg) 'morph-bldg]
              [(research)
               (set! p-upgs (cons sym p-upgs))
               'research]
              [else 'unit]))
          (set! pending-tasks (cons (vector done-f k sym cnt s-gain oslot) pending-tasks))))))

  (define final-tot-bldgs (hash-copy rdy-bldgs))
  (for ([t (in-list pending-tasks)])
    (when (memq (vector-ref t 1) '(bldg morph-bldg))
      (hash-update! final-tot-bldgs (vector-ref t 2) (lambda (c) (+ c (vector-ref t 3))) 0)))
  (define final-bases
    (count-equivalent-structures final-tot-bldgs (race-expand-sym race)))
  (define final-workers
    (+ (hash-ref units (race-worker-sym race) 0)
       (for/sum ([t (in-list pending-tasks)]
                 #:when (eq? (vector-ref t 2) (race-worker-sym race)))
         (vector-ref t 3))))
  (values saw-cheese-posture? saw-followup-branch? final-bases final-workers))

(for ([cid (in-list '(tvp-proxy-2rax-marauder pvp-cannon-rush zvp-12pool-ling-flood))])
  (define-values (saw-cheese? saw-followup? b10 w10)
    (run-cheese-to-10min-rollout cid))
  (check-true saw-cheese? (format "w25-d1 (~a): executes cheese-commit during opening window" cid))
  (check-true saw-followup? (format "w25-d2 (~a): transitions via cheese-fallback-followup at fallback-sec" cid))
  (check-true (>= b10 3) (format "w25-d3 (~a): expands to >= 3 bases by 10:00 (got ~a)" cid b10))
  (check-true (>= w10 45) (format "w25-d4 (~a): scales to >= 45 workers by 10:00 (got ~a)" cid w10)))

;; =============================================================================
;; 10. Wave 2.5 Surgical Pass 2 Regression Suite (`#227`):
;;     (a) Steady `G* >= 3` at `g0 = 200G` (Zero Vespene Cliff Oscillation),
;;     (b) `>= 5` Gateways on `4` Nexuses Under Robo-Heavy `comp-mix`,
;;     (c) Zerg `FactoryFlying` AA Unlock, Mature-Econ Tech Override, & Gas Larva Flush
;; =============================================================================
(printf "[10/10] Verifying Pass 2 Vespene Rate Stoichiometry, 4-Base Gateway Backbone, & FactoryFlying AA...\n")

;; (p25-a) Rate-based Vespene stoichiometry keeps `G* >= 3` steadily across `g0 = 150..300G`
;; without collapsing to `G* = 0`, while tapering smoothly above `surplus-floor` (`> 900G`)!
(let ()
  (for ([race (in-list '(Zerg Terran Protoss))])
    (define rdy
      (case race
        [(Zerg)    (hasheq 'hatchery 2 'lair 1 'extractor 3 'spawning-pool 1 'roach-warren 1)]
        [(Protoss) (hasheq 'nexus 2 'assimilator 3 'gateway 3 'cybernetics-core 1 'robotics-facility 1)]
        [else      (hasheq 'orbital-command 2 'refinery 3 'barracks 3 'barracks-techlab 1
                           'barracks-reactor 2 'factory 1 'factory-techlab 1)]))
    (define cm
      (case race
        [(Zerg)    (hasheq 'roach 0.55 'zergling 0.45)]
        [(Protoss) (hasheq 'zealot 0.55 'stalker 0.30 'immortal 0.15)]
        [else      (hasheq 'marine 0.65 'marauder 0.20 'siege-tank 0.15)]))
    (for ([g-bank (in-list '(150 200 260 300))])
      (define inp
        (mk-step-input #:frame 6400 #:race race #:enemy-race 'Terran
                       #:minerals 280 #:gas g-bank
                       #:mineral-harvesters 32 #:gas-harvesters 6
                       #:ready-bldgs rdy))
      (define led (make-resource-ledger inp))
      (define gs
        (flow-stoichiometry-report-target-gas-workers
         (compute-flow-stoichiometry led inp #:comp-mix cm)))
      (check-true (>= gs 3)
                  (format "w25-p2-a1 (~a @ ~aG): steady G* >= 3 without cliff drop (got ~a)"
                          race g-bank gs)))
    ;; Wave 34 Gas Lock: high gas on healthy mineral economy tapers to floor (> 0, <= 3), never 0;
    ;; severe mineral-starvation emergency (< 75M, >= 600G, < 8 mineral workers) drops G* cleanly to 0
    (define inp-surplus
      (mk-step-input #:frame 6400 #:race race #:enemy-race 'Terran
                     #:minerals 280 #:gas 950
                     #:mineral-harvesters 32 #:gas-harvesters 6
                     #:ready-bldgs rdy))
    (define gs-surplus
      (flow-stoichiometry-report-target-gas-workers
       (compute-flow-stoichiometry (make-resource-ledger inp-surplus) inp-surplus #:comp-mix cm)))
    (check-true (and (> gs-surplus 0) (<= gs-surplus 3))
                (format "w25-p2-a2 (~a @ 950G/280M): Gas Lock holds G* at floor 1..3 (got ~a)" race gs-surplus))
    (define inp-min-emerg
      (mk-step-input #:frame 6400 #:race race #:enemy-race 'Terran
                     #:minerals 60 #:gas 950
                     #:mineral-harvesters 6 #:gas-harvesters 6
                     #:ready-bldgs rdy))
    (define gs-min-emerg
      (flow-stoichiometry-report-target-gas-workers
       (compute-flow-stoichiometry (make-resource-ledger inp-min-emerg) inp-min-emerg #:comp-mix cm)))
    (check-equal? gs-min-emerg 0
                  (format "w34-p2-a2b (~a @ 950G/60M/6mw): severe mineral emergency tapers G* to 0" race))))

;; (p25-b) Protoss on `4` Nexuses (`70` Probes) with `gateway = 2` and Robo-heavy `comp-mix`
;; (`phi0('gateway) < 0.05`) enforces unconditional primary Gateway backbone (`>= 5 -> 7` Gateways)
;; AND unlocks `4th` `robotics-facility` at `>= 400G`!
(let ()
  (define robo-heavy-pb
    (bo-playbook 'pvp-robo-heavy 'PvP 'Protoss "Robo Heavy" 'macro-3base "test"
                 '()
                 (bo-energy-hints '() #t 'immediate 0.0 'inject-first-then-creep)
                 '()
                 (bo-handoff-spec #t
                                  (hasheq 'colossus 0.55 'immortal 0.42 'stalker 0.03)
                                  '(robotics-facility robotics-bay)
                                  '(warp-gate-research extended-thermal-lance)
                                  70 0.0 8)
                 #f))
  (define st-p4 (make-macro-engine-state))
  (define rdy-p4 (make-hasheq '((nexus . 4) (pylon . 12) (assimilator . 6)
                                (gateway . 1) (warp-gate . 1) (cybernetics-core . 1)
                                (robotics-facility . 3) (robotics-bay . 1) (forge . 1))))
  (define units-p4 (make-hasheq '((probe . 70) (observer . 2) (colossus . 2) (immortal . 3) (stalker . 4))))
  (define p4-min 1100)
  (define p4-gas 750)

  ;; Step 1 check: immediately builds `gateway` AND unlocks 4th `robotics-facility` (`>= 4` bases & `>= 400G`)!
  (define (imm-ht h)
    (for/hasheq ([(k v) (in-hash h)]) (values k v)))
  (define out-step1
    (step-macro-engine!
     st-p4
     (mk-step-input #:frame 13500 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals p4-min #:gas p4-gas
                    #:supply-used 112 #:supply-cap 180
                    #:mineral-harvesters 52 #:gas-harvesters 18
                    #:ready-bldgs (imm-ht rdy-p4)
                    #:total-bldgs (imm-ht rdy-p4)
                    #:units (imm-ht units-p4)
                    #:researched-upgrades '(warp-gate-research extended-thermal-lance)
                    #:override-playbook robo-heavy-pb)))
  (check-true (orders-have-sym? (macro-step-output-orders out-step1) 'gateway)
              "w25-p2-b1: 4-Nexus 70w Protoss with 2 Gateways builds Gateway despite 97% Robo comp-mix & 550G")
  (check-true (orders-have-sym? (macro-step-output-orders out-step1) 'robotics-facility)
              "w25-p2-b2: 4-Nexus Protoss with >= 400G unlocks 4th robotics-facility")

  ;; Multi-step rollout: reaches `>= 5` (`-> 7`) total Gateways/Warp-Gates!
  (for ([o (in-list (macro-step-output-orders out-step1))]
        #:when (memq (macro-order-kind o) '(build expand)))
    (hash-update! rdy-p4 (macro-order-sym o) (lambda (c) (+ c (macro-order-count o))) 0))
  (for ([k (in-range 5)])
    (define out-k
      (step-macro-engine!
       st-p4
       (mk-step-input #:frame (+ 13660 (* k 160)) #:race 'Protoss #:enemy-race 'Protoss
                      #:minerals 720 #:gas 320
                      #:supply-used 120 #:supply-cap 190
                      #:mineral-harvesters 52 #:gas-harvesters 18
                      #:ready-bldgs (imm-ht rdy-p4)
                      #:total-bldgs (imm-ht rdy-p4)
                      #:units (imm-ht units-p4)
                      #:researched-upgrades '(warp-gate-research extended-thermal-lance)
                      #:override-playbook robo-heavy-pb)))
    (for ([o (in-list (macro-step-output-orders out-k))]
          #:when (memq (macro-order-kind o) '(build expand)))
      (hash-update! rdy-p4 (macro-order-sym o) (lambda (c) (+ c (macro-order-count o))) 0)))
  (define tot-gates4 (count-equivalent-structures rdy-p4 'gateway))
  (check-true (>= tot-gates4 5)
              (format "w25-p2-b3: 4-Nexus Protoss scales to >= 5 Gateways under Robo-heavy comp (got ~a)"
                      tot-gates4)))

;; (p25-c) Zerg `FactoryFlying` AA unlock, mature-econ tech override under `imminent-home-danger?`,
;; mobile AA morphing (`corruptor`/`mutalisk`/`hydralisk`), & `>= 200G` 2-Larva gas flush!
(let ()
  ;; 1. Enemy `factory-flying` in corner (`0` enemy combat units) + ground-only base playbook:
  ;;    Zerg unlocks `lair` -> `spire` / `hydralisk-den` and morphs mobile AA instead of Zerglings!
  (define gnd-only-zpb
    (bo-playbook 'zvt-gnd-only 'ZvT 'Zerg "Ling Roach" 'macro-3base "test"
                 '()
                 (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep)
                 '()
                 (bo-handoff-spec #t
                                  (hasheq 'zergling 0.70 'roach 0.30)
                                  '(lair roach-warren)
                                  '(metabolic-boost)
                                  76 0.0 8)
                 #f))
  (define fp-flying-fac
    (build-frame-perception
     12000
     (list (mk-fp-unit 1 'drone 32.0 32.0) (mk-fp-unit 2 'zergling 120.0 120.0))
     (list (mk-fp-unit 10 'hatchery 32.0 32.0) (mk-fp-unit 11 'hatchery 52.0 32.0)
           (mk-fp-unit 12 'spawning-pool 35.0 30.0) (mk-fp-unit 13 'roach-warren 30.0 35.0))
     '() ;; 0 enemy combat units!
     (list (mk-fp-unit 990 'factory-flying 172.0 172.0 #:flying? #t)) ;; lifted Factory in corner!
     #:race 'Zerg #:minerals 320 #:vespene 260 #:supply-used 68 #:supply-cap 110))

  ;; Pre-Lair even with perimeter `imminent-home-danger?` (`3` enemy Hellions near natural + mature 2b/36w/320M/14sup):
  (define fp-poke-and-fly
    (build-frame-perception
     9000
     (list (mk-fp-unit 1 'drone 32.0 32.0)
           (mk-fp-unit 2 'roach 50.0 32.0) (mk-fp-unit 3 'roach 51.0 32.0)
           (mk-fp-unit 4 'roach 50.0 33.0) (mk-fp-unit 5 'roach 51.0 33.0))
     (list (mk-fp-unit 10 'hatchery 32.0 32.0) (mk-fp-unit 11 'hatchery 52.0 32.0)
           (mk-fp-unit 12 'spawning-pool 35.0 30.0) (mk-fp-unit 13 'roach-warren 30.0 35.0))
     (list (mk-fp-unit 901 'hellion 62.0 32.0)
           (mk-fp-unit 902 'hellion 62.5 32.5)
           (mk-fp-unit 903 'hellion 63.0 32.0)
           (mk-fp-unit 904 'hellion 63.5 32.5)) ;; perimeter rush pressure (`imminent-home-danger?`)
     (list (mk-fp-unit 990 'factory-flying 172.0 172.0 #:flying? #t))
     #:race 'Zerg #:minerals 340 #:vespene 220 #:supply-used 60 #:supply-cap 92))
  (define out-prelair
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 9000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 340 #:gas 220 #:supply-used 60 #:supply-cap 92
                    #:larva-count 4 #:mineral-harvesters 30 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
                    #:units (hasheq 'drone 36 'queen 2 'roach 7 'overlord 8)
                    #:researched-upgrades '(metabolic-boost)
                    #:perception fp-poke-and-fly
                    #:override-playbook gnd-only-zpb)))
  (check-true (orders-have-sym? (macro-step-output-orders out-prelair) 'lair)
              "w25-p2-c1: Mature 2-base 36w Zerg unlocks Lair despite perimeter pressure & FactoryFlying")

  ;; Post-Lair (`lair = 1`, `spire = 0`, `hydralisk-den = 0`): unlocks `spire` & `hydralisk-den` at T1-core!
  (define out-postlair
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 12000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 680 #:gas 320 #:supply-used 84 #:supply-cap 120
                    #:larva-count 4 #:mineral-harvesters 48 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 4)
                    #:units (hasheq 'drone 60 'queen 4 'roach 8 'overlord 12)
                    #:researched-upgrades '(metabolic-boost)
                    #:perception fp-flying-fac
                    #:override-playbook gnd-only-zpb)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-postlair) 'spire)
                  (orders-have-sym? (macro-step-output-orders out-postlair) 'hydralisk-den)
                  (reservations-have-sym? (macro-step-output-reservations out-postlair) 'spire)
                  (reservations-have-sym? (macro-step-output-reservations out-postlair) 'hydralisk-den))
              "w25-p2-c2: Zerg facing FactoryFlying unlocks Spire / Hydralisk Den at T1-core")

  ;; Once `spire = 1` & `hydralisk-den = 1` are ready (`550M / 350G`, `4` Larvae, `0` enemy units, `1` `factory-flying`):
  ;; morphs mobile AA (`corruptor` / `mutalisk` / `hydralisk`) and `0` `zergling`!
  (define out-aa-train
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 13200 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 550 #:gas 350 #:supply-used 98 #:supply-cap 140
                    #:larva-count 4 #:mineral-harvesters 56 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 5 'spawning-pool 1 'roach-warren 1
                                          'spire 1 'hydralisk-den 1 'extractor 7)
                    #:units (hasheq 'drone 70 'queen 5 'overseer 2 'roach 6 'zergling 12 'overlord 15)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution tunneling-claws)
                    #:perception fp-flying-fac
                    #:override-playbook gnd-only-zpb)))
  (define aa-ords (macro-step-output-orders out-aa-train))
  (check-true (or (orders-have-sym? aa-ords 'corruptor)
                  (orders-have-sym? aa-ords 'mutalisk)
                  (orders-have-sym? aa-ords 'hydralisk))
              "w25-p2-c3: Zerg morphs Corruptor/Mutalisk/Hydralisk vs FactoryFlying even on Ling/Roach playbook")
  (check-false (orders-have-sym? aa-ords 'zergling)
               "w25-p2-c4: Zerg commits ZERO Zerglings underneath pure FactoryFlying cleanup")

  ;; 2. Zerg `zerg-larva-flush` at `>= 200G` (`350M / 380G`) with `2` unspent Larvae (`< 4`!)
  ;;    spends gas into `hydralisk` / `roach` BEFORE mineral-only `zergling`!
  (define ling-heavy-zpb
    (bo-playbook 'zvt-ling-heavy 'ZvT 'Zerg "Ling Heavy" 'macro-3base "test"
                 '()
                 (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep)
                 '()
                 (bo-handoff-spec #t
                                  (hasheq 'ultralisk 0.99 'zergling 0.01) ;; ultralisk unready -> leaves 2 Larvae for flush!
                                  '(lair infestation-pit hive)
                                  '(metabolic-boost)
                                  76 0.0 8)
                 #f))
  (define out-flush2
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 11500 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 350 #:gas 380 #:supply-used 110 #:supply-cap 150
                    #:larva-count 2 #:mineral-harvesters 58 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'hive 1 'hatchery 5 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'infestation-pit 1 'extractor 8)
                    #:total-bldgs (hasheq 'hive 1 'hatchery 5 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'infestation-pit 1 'ultralisk-cavern 1 'extractor 8)
                    #:units (hasheq 'drone 76 'queen 8 'overseer 2 'zergling 24 'overlord 16)
                    #:researched-upgrades '(metabolic-boost zerg-melee-weapons-1 zerg-ground-armor-1)
                    #:pending-upgrades '(zerg-missile-weapons-1 zerg-melee-weapons-2 zerg-ground-armor-2)
                    #:override-playbook ling-heavy-zpb)))
  (define flush-ords (macro-step-output-orders out-flush2))
  (check-true (> (+ (orders-count-for-sym flush-ords 'hydralisk)
                    (orders-count-for-sym flush-ords 'roach))
                 0)
              "w25-p2-c5: At >= 200G with only 2 Larvae, zerg-larva-flush spends gas into Hydralisk/Roach")
  (check-equal? (orders-count-for-sym flush-ords 'zergling) 0
                "w25-p2-c6: 2-Larva gas flush builds Hydralisk/Roach before mineral-only Zerglings"))

;; A mineral-limited army cannot keep every producer busy. Gas for the
;; next upgrade already fits inside the buffer while the army builds.
(let ()
  (define rdy (hasheq 'nexus 2 'assimilator 2 'warp-gate 8 'cybernetics-core 1
                      'robotics-facility 1 'twilight-council 1))
  (define (target minerals gas #:reserve? [reserve? #f] #:rich [rich 0])
    (define in
      (mk-step-input #:frame (SC2-SECONDS->FRAMES 285.0) #:race 'Protoss #:enemy-race 'Zerg
                     #:minerals minerals #:gas gas #:supply-used 50 #:supply-cap 70
                     #:mineral-harvesters 22 #:gas-harvesters 6 #:ready-bldgs rdy))
    (define led (make-resource-ledger in))
    (when reserve?
      (check-not-false
       (ledger-reserve! led (ledger-request 'blink 'bo 'T1-core 'research 150 150 0
                                            'twilight-council 0.0 1 #f 'upgrade))))
    (flow-stoichiometry-report-target-gas-workers
     (compute-flow-stoichiometry led in #:comp-mix (hasheq 'stalker 1.0) #:rich-geysers rich)))
  (check-equal? (target 45 400) 6)
  (check-equal? (target 45 520) 5)
  (check-equal? (target 45 600) 4)
  (check-equal? (target 45 650) 3)
  (check-equal? (target 900 520) 6 "Fully funded production keeps both geysers active")
  (check-equal? (target 45 600 #:reserve? #t) 4)
  (check-equal? (target 45 520 #:rich 2) 5))

;; =============================================================================
;; Suite 11: Wave 26 Unified Macro & Playbook Laws (Laws A, B, C, D & E)
;; =============================================================================
(printf "[11/11] Verifying Wave 26 Unified Macro & Playbook Laws (Laws A..E)...\n")

;; (w26-a) Law A: Raw-Income Stoichiometry Separation (`0` G* flips across mineral `sav=` & `m0 < 100`),
;;         `+/-1` worker hysteresis hold, `<= 12s` expansion save window, & `'T1-core` tech crisis guard!
(let ()
  (define comp-p (hasheq 'stalker 0.50 'immortal 0.30 'zealot 0.20))
  (define rdy-p (hasheq 'nexus 2 'assimilator 3 'gateway 3 'cybernetics-core 1 'robotics-facility 1))
  (define inp-low-m
    (mk-step-input #:frame 6000 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 45 #:gas 260 #:supply-used 62 #:supply-cap 86
                   #:mineral-harvesters 30 #:gas-harvesters 8
                   #:ready-bldgs rdy-p #:units (hasheq 'probe 38)))
  (define inp-high-m
    (mk-step-input #:frame 6000 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 340 #:gas 260 #:supply-used 62 #:supply-cap 86
                   #:mineral-harvesters 30 #:gas-harvesters 8
                   #:ready-bldgs rdy-p #:units (hasheq 'probe 38)))
  (define led-no-sav (make-resource-ledger inp-high-m))
  (define led-with-sav (make-resource-ledger inp-high-m))
  (ledger-reserve! led-with-sav
                   (ledger-request 'nexus 'worker-expand 'T1-core 'expand 400 0 0 'worker 0.0 1 #f 'expand-pro-curve))
  (define g-no-sav
    (flow-stoichiometry-report-target-gas-workers
     (compute-flow-stoichiometry led-no-sav inp-high-m #:comp-mix comp-p)))
  (define g-with-sav
    (flow-stoichiometry-report-target-gas-workers
     (compute-flow-stoichiometry led-with-sav inp-high-m #:comp-mix comp-p)))
  (define g-low-m
    (flow-stoichiometry-report-target-gas-workers
     (compute-flow-stoichiometry (make-resource-ledger inp-low-m) inp-low-m #:comp-mix comp-p)))
  (check-equal? g-no-sav g-with-sav
                "w26-a1: G* is strictly invariant across 400M mineral sav=nexus reservations")
  (check-equal? g-no-sav g-low-m
                "w26-a2: G* has zero m0 < 100 whipsaw between 45M and 340M at 260G")

  ;; Hysteresis hold: +/-1 raw G* shift within < 67 frames (3.0s) holds previous G*
  (define hkey (gensym 'hyst))
  (define g-h0
    (flow-stoichiometry-report-target-gas-workers
     (compute-flow-stoichiometry (make-resource-ledger inp-high-m) inp-high-m
                                 #:comp-mix comp-p #:hysteresis-key hkey)))
  (define inp-nudge
    (struct-copy macro-step-input inp-high-m [frame 6020] [gas 430]))
  (define g-h1
    (flow-stoichiometry-report-target-gas-workers
     (compute-flow-stoichiometry (make-resource-ledger inp-nudge) inp-nudge
                                 #:comp-mix comp-p #:hysteresis-key hkey)))
  (check-equal? g-h1 g-h0
                "w26-a3: +/-1 worker G* hysteresis deadband holds steady inside 3.0s (67f) window")

  ;; Paced <= 12.0s midgame expansion reservation window: 40M on 2 bases (~22s missing) refuses to lock
  (define led-far-exp
    (make-resource-ledger
     (mk-step-input #:frame 6000 #:race 'Protoss #:minerals 40 #:gas 100
                    #:mineral-harvesters 18 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'nexus 2))))
  (check-false
   (ledger-reserve! led-far-exp
                    (ledger-request 'nexus 'worker-expand 'T1-core 'expand 400 0 0 'worker 0.0 1 #f 'expand-pro-curve))
   "w26-a4: Midgame expansion > 12.0s away (40M @ 18 harvesters) does not freeze ledger")

  ;; `#5171242` crisis preemption guard: T0-survival combat unit does NOT preempt T1-core `armory` unless crisis-preempt? is #t
  (define led-arm
    (make-resource-ledger
     (mk-step-input #:frame 7000 #:race 'Terran #:minerals 130 #:gas 100
                    #:mineral-harvesters 28 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'barracks 3 'factory 1))))
  (set-ledger-crisis-preempt?! led-arm #f)
  (check-not-false
   (ledger-reserve! led-arm
                    (ledger-request 'armory 'counter-comp 'T1-core 'build 150 100 0 'worker 0.0 1 #f 'handoff-tech-chain)))
  (check-false
   (ledger-try-commit! led-arm
                       (ledger-request 'marine 'counter-comp 'T0-survival 'train 50 0 1 'barracks 18.0 1 #f 'counter-comp-train))
   "w26-a5: T0-survival unit cannot drain T1-core sav=armory when army_parity >= 0.85")
  (check-not-false
   (ledger-try-commit! led-arm
                       (ledger-request 'supply-depot 'supply 'T0-survival 'build 100 0 0 'worker 0.0 1 #f 'supply-unblock))
   "w26-a6: Hard supply-unblock always bypasses T1-core tech save"))

;; (w26-b) Law B: Zerg 60M/600G & 160M/600G Roach/Hydra/Corruptor headroom over Zerglings,
;;         endgame gas shadow relaxation, per-TH pretrain guard, & supply-point pending-supply!
(let ()
  (define zerg-rh-pb
    (bo-playbook 'zvp-w26-rh 'ZvP 'Zerg "Roach Hydra" 'macro-3base "test"
                 '()
                 (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep)
                 '()
                 (bo-handoff-spec #t
                                  (hasheq 'hydralisk 0.45 'roach 0.35 'zergling 0.20)
                                  '(lair hydralisk-den)
                                  '(metabolic-boost grooved-spines)
                                  44 0.0 2)
                 #f))
  ;; 1. At 60M / 600G with 3 Larvae & Drones at W*: reserves Roach/Hydra at T1-core and trains ZERO Zerglings!
  (define out-60m
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 8500 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 60 #:gas 600 #:supply-used 72 #:supply-cap 110
                    #:larva-count 3 #:mineral-harvesters 32 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 1 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'evolution-chamber 2 'extractor 4)
                    #:units (hasheq 'drone 44 'queen 2 'overseer 1 'roach 4 'hydralisk 2 'zergling 10 'overlord 12)
                    #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments
                                            glial-reconstitution tunneling-claws
                                            zerg-melee-weapons-1 zerg-melee-weapons-2
                                            zerg-missile-weapons-1 zerg-ground-armor-1
                                            zerg-missile-weapons-2 zerg-ground-armor-2)
                    #:override-playbook zerg-rh-pb)))
  (check-equal? (orders-count-for-sym (macro-step-output-orders out-60m) 'zergling) 0
                "w26-b1: At 60M/600G, Zerg commits ZERO Zerglings so minerals fund Roach/Hydralisk")
  (check-true (or (reservations-have-sym? (macro-step-output-reservations out-60m) 'hydralisk)
                  (reservations-have-sym? (macro-step-output-reservations out-60m) 'roach))
              "w26-b2: At 60M/600G, Step-6 reserves Hydralisk/Roach mineral headroom at T1-core")

  ;; 2. At 160M / 600G with 4 Larvae: morphs Hydralisk/Roach and ZERO Zerglings!
  (define out-160m
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 8500 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 160 #:gas 600 #:supply-used 72 #:supply-cap 110
                    #:larva-count 4 #:mineral-harvesters 32 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 1 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'evolution-chamber 2 'extractor 4)
                    #:units (hasheq 'drone 44 'queen 2 'overseer 1 'roach 4 'hydralisk 2 'zergling 10 'overlord 12)
                    #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments
                                            glial-reconstitution tunneling-claws
                                            zerg-melee-weapons-1 zerg-melee-weapons-2
                                            zerg-missile-weapons-1 zerg-ground-armor-1
                                            zerg-missile-weapons-2 zerg-ground-armor-2)
                    #:override-playbook zerg-rh-pb)))
  (check-true (> (+ (orders-count-for-sym (macro-step-output-orders out-160m) 'hydralisk)
                    (orders-count-for-sym (macro-step-output-orders out-160m) 'roach))
                 0)
              "w26-b3: At 160M/600G, Zerg morphs Hydralisk/Roach")
  (check-equal? (orders-count-for-sym (macro-step-output-orders out-160m) 'zergling) 0
                "w26-b4: At 160M/600G, Zerg commits ZERO Zerglings with 600G banked")

  ;; 3. Endgame supply cycling relaxes dynamic gas shadow floor below 0.30 at 80M / 900G
  (define dyn-lam-g
    (compute-dynamic-gas-shadow-price 80 900 #:mineral-rate 35.0 #:gas-rate 18.0))
  (check-true (< dyn-lam-g 0.30)
              (format "w26-b5: Gas shadow price relaxes below 0.30 at 80M/900G (got ~a)" dyn-lam-g))

  ;; 4. Supply Governor preserves 8-point pending Pylon supply even when a Nexus is under construction!
  (define inp-sup-pt
    (mk-step-input #:frame 3200 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 250 #:gas 100
                   #:supply-used 31 #:supply-cap 31 #:pending-supply 8
                   #:mineral-harvesters 22 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 2 'cybernetics-core 1 'assimilator 2)
                   #:total-bldgs (hasheq 'nexus 2 'pylon 3 'gateway 2 'cybernetics-core 1 'assimilator 2)
                   #:in-progress-etas-sec (hasheq 'nexus 45.0 'pylon 8.0)
                   #:units (hasheq 'probe 28 'stalker 1)))
  (define led-sup-pt (make-resource-ledger inp-sup-pt))
  (check-equal? (run-supply-governor! led-sup-pt inp-sup-pt) 0
                "w26-b6: Supply Governor preserves 8-point pending Pylon without (- pend-sup 15) duplicate Pylon spam"))

;; (w26-c) Law C: Bounded Protoss Observer quota + 45s loss cooldown, unarmed transport static-D immunity,
;;         Terran Medivac synergy + Starport-1 Reactor + <=0.15 Widow Mine cap, & proactive anti-Capital-Air!
(let ()
  ;; 1. Protoss at 110 supply with 1 Observer & low cloak risk (< 0.45): builds Immortal, NOT a 2nd Observer;
  ;;    and if that Observer dies at f=8000 without active cloaked units, 45s (1008f) cooldown suppresses rebuild!
  (define st-obs (make-macro-engine-state))
  (define robo-pb
    (bo-playbook 'pvp-w26-obs 'PvP 'Protoss "Blink Immortal" 'macro-3base "test"
                 '()
                 (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep)
                 '()
                 (bo-handoff-spec #t (hasheq 'stalker 0.25 'immortal 0.75) '() '(warp-gate-research) 70 0.0 3)
                 #f))
  (define owm-clean
    (mk-owm-summary #:frame 8000 #:enemy-race 'Protoss #:confirmed-bases 3
                    #:believed-army-sup 30 #:believed-army-val 2400
                    #:known-units (hasheq 'stalker 10 'immortal 2 'warp-prism 1)))
  (define out-obs1
    (step-macro-engine!
     st-obs
     (mk-step-input #:frame 8000 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 850 #:gas 600 #:supply-used 110 #:supply-cap 158
                    #:mineral-harvesters 58 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 14 'assimilator 6 'gateway 12
                                          'cybernetics-core 1 'twilight-council 1 'templar-archive 1
                                          'forge 2 'robotics-facility 2 'robotics-bay 1)
                    #:open-slots (hasheq 'robotics-facility 2 'gateway 2)
                    #:units (hasheq 'probe 70 'observer 1 'stalker 14 'immortal 1)
                    #:researched-upgrades '(warp-gate-research blink charge psi-storm extended-thermal-lance
                                            protoss-ground-weapons-1 protoss-ground-armor-1 protoss-shields-1
                                            protoss-ground-weapons-2 protoss-ground-armor-2 protoss-shields-2
                                            protoss-ground-weapons-3 protoss-ground-armor-3 protoss-shields-3)
                    #:owm owm-clean
                    #:override-playbook robo-pb)))
  (check-false (orders-have-sym? (macro-step-output-orders out-obs1) 'observer)
               "w26-c1: Protoss at 110 supply without cloak risk caps Observer at 1")
  (check-false (orders-have-sym? (macro-step-output-orders out-obs1) 'photon-cannon)
               "w26-c2: Unarmed enemy Warp Prism triggers ZERO Photon Cannons")
  (check-true (orders-have-sym? (macro-step-output-orders out-obs1) 'immortal)
              "w26-c3: Uncontested Robotics Facility trains Immortal instead of 2nd Observer")

  ;; Simulate Observer loss at f=8200 (< 1008 frames cooldown, no active cloaked enemy): builds Immortal, NOT Observer!
  (define out-obs-cd
    (step-macro-engine!
     st-obs
     (mk-step-input #:frame 8200 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 550 #:gas 300 #:supply-used 109 #:supply-cap 158
                    #:mineral-harvesters 58 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 4 'pylon 14 'assimilator 6 'gateway 10
                                          'cybernetics-core 1 'twilight-council 1 'forge 2 'robotics-facility 1)
                    #:open-slots (hasheq 'robotics-facility 1 'gateway 2)
                    #:units (hasheq 'probe 70 'observer 0 'stalker 14 'immortal 2)
                    #:researched-upgrades '(warp-gate-research blink charge
                                            protoss-ground-weapons-1 protoss-ground-armor-1 protoss-shields-1
                                            protoss-ground-weapons-2 protoss-ground-armor-2 protoss-shields-2
                                            protoss-ground-weapons-3 protoss-ground-armor-3 protoss-shields-3)
                    #:owm owm-clean
                    #:override-playbook robo-pb)))
  (check-false (orders-have-sym? (macro-step-output-orders out-obs-cd) 'observer)
               "w26-c4: 45s detector rebuild cooldown suppresses immediate Observer spam after non-cloak loss")

  ;; 2. Terran Medivac synergy + Starport-1 Reactor + <= 0.15 Widow Mine mix share cap!
  (define inp-bio
    (mk-step-input #:frame 7200 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 400 #:gas 250 #:supply-used 84 #:supply-cap 110
                   #:mineral-harvesters 40 #:gas-harvesters 10
                   #:ready-bldgs (hasheq 'orbital-command 3 'barracks 5 'barracks-techlab 1 'barracks-reactor 3
                                         'factory 1 'factory-reactor 1 'starport 1)
                   #:units (hasheq 'scv 50 'marine 20 'marauder 4 'medivac 0)
                   #:researched-upgrades '(stimpack combat-shield)))
  (define dist-zerg (hasheq 'zergling 24.0 'baneling 6.0 'roach 8.0))
  (define sc-bio (score-candidate-combat-units inp-bio dist-zerg))
  (define mix-bio
    (compute-target-comp-mix 'Terran sc-bio dist-zerg
                             (hasheq 'marine 0.45 'marauder 0.20 'widow-mine 0.25 'medivac 0.10)))
  (check-true (> (hash-ref sc-bio 'medivac 0.0) 0.0)
              "w26-c5: Medivac gets positive force-multiplier score when unhealed Bio supply > 0")
  (check-true (> (hash-ref mix-bio 'medivac 0.0) 0.04)
              "w26-c6: Medivac retains positive target mix weight alongside Bio")
  (check-true (<= (hash-ref mix-bio 'widow-mine 0.0) 0.150001)
              (format "w26-c7: Widow Mine target mix share capped at <= 0.15 (got ~a)"
                      (hash-ref mix-bio 'widow-mine 0.0)))
  (define led-sp1 (make-resource-ledger inp-bio))
  (define addons-sp1 (plan-terran-addons! led-sp1 inp-bio mix-bio #t))
  (check-equal? (hash-ref addons-sp1 'starport-reactor 0) 1
                "w26-c8: Starport #1 prefers starport-reactor when (medivac + viking) > (raven + banshee + bc)")

  ;; 3. Proactive FastBC (`fusion-core`) & Tempest (`fleet-beacon`) counter-comp WITHOUT imminent-home-danger?:
  ;;    ranks Armored-air counters (`corruptor` / `tempest` / `void-ray` / `stalker` / `viking-fighter`) ahead of `'phoenix`!
  (define owm-fast-bc
    (mk-owm-summary #:frame 6500 #:enemy-race 'Terran #:confirmed-bases 2
                    #:unaccounted-min 500 #:unaccounted-gas 400
                    #:believed-army-sup 14 #:believed-army-val 1200
                    #:req-aa? #t
                    #:known-bldgs (hasheq 'starport 2 'fusion-core 1)
                    #:known-units (hasheq 'battlecruiser 1 'marine 4)))
  (define inp-p-vs-bc
    (mk-step-input #:frame 6500 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 300 #:gas 250 #:supply-used 74 #:supply-cap 100
                   #:mineral-harvesters 48 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 9 'assimilator 6 'gateway 8
                                         'cybernetics-core 1 'twilight-council 1 'robotics-facility 1
                                         'stargate 2 'fleet-beacon 1)
                   #:units (hasheq 'probe 60 'observer 1 'stalker 4)
                   #:researched-upgrades '(warp-gate-research blink charge
                                           protoss-air-weapons-1 protoss-air-armor-1
                                           protoss-air-weapons-2 protoss-air-armor-2
                                           protoss-air-weapons-3 protoss-air-armor-3)
                   #:owm owm-fast-bc
                   #:override-playbook robo-pb))
  (define dist-bc (build-believed-enemy-distribution inp-p-vs-bc))
  (check-true (> (hash-ref dist-bc 'battlecruiser 0.0) 0.5)
              "w26-c9: fusion-core + 2x starport maps unaccounted bank into battlecruiser belief")
  (define out-p-vs-bc (step-macro-engine! (make-macro-engine-state) inp-p-vs-bc))
  (define p-bc-ords (macro-step-output-orders out-p-vs-bc))
  (check-true (or (orders-have-sym? p-bc-ords 'tempest)
                  (orders-have-sym? p-bc-ords 'void-ray)
                  (orders-have-sym? p-bc-ords 'stalker))
              "w26-c10: Protoss proactively builds Tempest/VoidRay/Stalker vs FastBC without home under attack")
  (check-false (orders-have-sym? p-bc-ords 'phoenix)
               "w26-c11: Protoss ranks Armored-air counters ahead of Light-only Phoenix vs Battlecruiser"))

;; (w26-d & w26-e) Law D & Law E: 4th-base facility backbone gate, immediate cheese-override release,
;;                 continuous economic deflection graduation, & prereq-first followup recovery (`#5171502`)!
(let ()
  ;; 1. Law D: 3-base Protoss with only 2 Gateways (< 6 combat facilities) & < 900M holds `B* <= 3` and builds Gateway!
  (define st-b4 (make-macro-engine-state))
  (define p3-pb
    (bo-playbook 'pvt-w26-b4 'PvT 'Protoss "3b" 'macro-3base "test"
                 '() (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep) '()
                 (bo-handoff-spec #t (hasheq 'zealot 0.50 'stalker 0.50) '() '(warp-gate-research) 70 0.0 8) #f))
  (define out-b4-gate
    (step-macro-engine!
     st-b4
     (mk-step-input #:frame 9500 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 450 #:gas 200 #:supply-used 84 #:supply-cap 110
                    #:mineral-harvesters 48 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 9 'assimilator 4 'gateway 2 'cybernetics-core 1)
                    #:units (hasheq 'probe 60 'stalker 8 'zealot 4)
                    #:researched-upgrades '(warp-gate-research)
                    #:override-playbook p3-pb)))
  (check-true (<= (macro-step-output-target-bases out-b4-gate) 3)
              "w26-d1: 3-base Protoss with only 2 Gateways and < 900M gates B* at <= 3")
  (check-true (orders-have-sym? (macro-step-output-orders out-b4-gate) 'gateway)
              "w26-d2: Infra scaler builds missing backbone Gateway before 4th Nexus")

  ;; 2. Law E: Proxy 4-Gate (`PvT-PROXY-4GATE-ZEALOT-STALKER`) deflected / released with 0 Cybernetics Core:
  ;;    immediately exits `'cheese-commit` to `PvT-19-NEXUS-BLINK-COLOSSUS` and orders `cybernetics-core` BEFORE `expand`!
  (define proxy-4g (lookup-playbook-by-id 'PvT-PROXY-4GATE-ZEALOT-STALKER))
  (define st-ch (make-macro-engine-state))
  ;; Step 1: enter cheese playbook at 120s
  (step-macro-engine!
   st-ch
   (mk-step-input #:frame 2688 #:race 'Protoss #:enemy-race 'Terran
                  #:minerals 150 #:gas 0 #:supply-used 22 #:supply-cap 31
                  #:mineral-harvesters 16 #:gas-harvesters 0
                  #:ready-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 3)
                  #:units (hasheq 'probe 16 'zealot 3)
                  #:override-playbook proxy-4g))
  ;; Step 2: `override-playbook` becomes `#f` at 190s with 420M (enough for 400M Nexus!) but 0 `cybernetics-core`!
  (define out-grad
    (step-macro-engine!
     st-ch
     (mk-step-input #:frame 4256 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 420 #:gas 0 #:supply-used 28 #:supply-cap 39
                    #:mineral-harvesters 18 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 3 'gateway 4)
                    #:units (hasheq 'probe 18 'zealot 5)
                    #:override-playbook #f)))
  (check-not-equal? (macro-step-output-posture out-grad) 'cheese-commit
                    "w26-e1: Releasing override-playbook=#f immediately exits cheese-commit")
  (check-equal? (bo-playbook-id (bo-front-result-active-playbook (macro-step-output-bo-front out-grad)))
                'PvT-19-NEXUS-BLINK-COLOSSUS
                "w26-e2: Cheese release transitions immediately to declared followup-build-id")
  (check-true (orders-have-sym? (macro-step-output-orders out-grad) 'cybernetics-core)
              "w26-e3: Post-cheese recovery orders missing cybernetics-core immediately (#5171502 fix)")
  (check-false (orders-have-sym? (macro-step-output-orders out-grad) 'nexus)
               "w26-e4: Post-cheese recovery blocks 400M Nexus expand until core prerequisites start")

  ;; Step 3: Continuous economic deflection graduation even while `override-playbook` is NOT used (`t >= hit_min_sec + 45s`,
  ;; `est_enemy_w = 34`, `ally_w = 19`, `workers_killed = 1` -> `(34 - 19) - 2.5 = 12.5 >= 10` and army outnumbered)!
  (define st-defl (make-macro-engine-state))
  (set-macro-engine-state-active-playbook! st-defl proxy-4g)
  (define owm-defl
    (mk-owm-summary #:frame 5600 #:enemy-race 'Terran #:confirmed-bases 2
                    #:est-workers 34 #:workers-killed 1
                    #:believed-army-sup 20 #:believed-army-val 1500))
  (define out-defl
    (step-macro-engine!
     st-defl
     (mk-step-input #:frame 5600 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 260 #:gas 0 #:supply-used 29 #:supply-cap 39
                    #:mineral-harvesters 19 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 3 'gateway 4)
                    #:units (hasheq 'probe 19 'zealot 5)
                    #:owm owm-defl)))
  (check-not-equal? (macro-step-output-posture out-defl) 'cheese-commit
                    "w26-e5: Deflected cheese continuously graduates to macro followup before fallback-macro-sec")
  (check-true (orders-have-sym? (macro-step-output-orders out-defl) 'cybernetics-core)
              "w26-e6: Deflected cheese graduation immediately starts cybernetics-core"))

;; =============================================================================
;; Suite 12: Wave 27 Bidirectional Neuro-Stochastic Macro & Economy Regressions
;; =============================================================================
(printf "[12/12] Verifying Wave 27 TvZ defend-rush G*>=6 + Tank/Medivac, Depleted-Geyser Freeze Guard, PvP <150s Nat, & Anti-Reaper...\n")

;; (w27-a) TvZ `defend-rush` at `42w`: keeps `G* >= 6`, produces `siege-tank` + `medivac` without
;;         `widow-mine` hijacking `factory-techlab`, and unlocks 2nd Factory when Factory #1 is Reactor-locked!
(let ()
  (define fp-tvz-rush
    (build-frame-perception
     7800
     (list (mk-fp-unit 1 'scv 32.0 32.0)
           (mk-fp-unit 2 'marine 48.0 32.0) (mk-fp-unit 3 'marine 49.0 32.0)
           (mk-fp-unit 4 'marine 48.5 33.0) (mk-fp-unit 5 'siege-tank 47.0 32.0))
     (list (mk-fp-unit 10 'orbital-command 32.0 32.0)
           (mk-fp-unit 11 'orbital-command 52.0 32.0)
           (mk-fp-unit 12 'barracks 42.0 33.0)
           (mk-fp-unit 13 'factory 38.0 35.0)
           (mk-fp-unit 14 'starport 35.0 35.0)
           (hash-set (mk-fp-unit 15 'refinery 29.0 32.0) 'vespene-contents 1400)
           (hash-set (mk-fp-unit 16 'refinery 55.0 32.0) 'vespene-contents 1600)
           (hash-set (mk-fp-unit 17 'refinery 29.0 35.0) 'vespene-contents 1500))
     ;; Zerg Ling/Bane/Roach push within 16t of Natural OC -> triggers `'defend-rush`!
     (append
      (for/list ([i (in-range 14)])
        (mk-fp-unit (+ 900 i) 'zergling (+ 64.0 (* 0.2 i)) 32.0 #:hp 35.0 #:max-hp 35.0))
      (for/list ([j (in-range 5)])
        (mk-fp-unit (+ 930 j) 'baneling (+ 65.0 (* 0.3 j)) 33.0 #:hp 30.0 #:max-hp 30.0))
      (for/list ([k (in-range 5)])
        (mk-fp-unit (+ 950 k) 'roach (+ 66.0 (* 0.4 k)) 32.5 #:hp 145.0 #:max-hp 145.0)))
     '()
     #:race 'Terran #:minerals 560 #:vespene 260 #:supply-used 74 #:supply-cap 102))
  (define owm-tvz-rush
    (mk-owm-summary #:frame 7800 #:enemy-race 'Zerg #:confirmed-bases 3
                    #:believed-army-sup 34 #:believed-army-val 1850 #:imminent-sup 28
                    #:known-units (hasheq 'zergling 20 'baneling 6 'roach 6)))
  (define out-tvz-rush
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 7800 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 560 #:gas 260 #:supply-used 74 #:supply-cap 102
                    #:mineral-harvesters 36 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 6 'refinery 3
                                          'barracks 3 'barracks-techlab 1 'barracks-reactor 2
                                          'factory 2 'factory-reactor 1 'factory-techlab 1
                                          'starport 1 'starport-reactor 1)
                    #:units (hasheq 'scv 42 'marine 14 'marauder 2 'siege-tank 1 'medivac 0)
                    #:researched-upgrades '(stimpack combat-shield)
                    #:perception fp-tvz-rush
                    #:owm owm-tvz-rush)))
  (define tvz-ords (macro-step-output-orders out-tvz-rush))
  (define tvz-gstar (flow-stoichiometry-report-target-gas-workers (macro-step-output-flow-report out-tvz-rush)))
  (check-equal? (macro-step-output-posture out-tvz-rush) 'defend-rush
                "w27-a1: Zerg Ling/Bane/Roach push within 16t of Natural OC engages defend-rush")
  (check-true (>= tvz-gstar 6)
              (format "w27-a2: TvZ defend-rush at 42w & 260G keeps G* >= 6 (got ~a)" tvz-gstar))
  (check-true (orders-have-sym? tvz-ords 'siege-tank)
              "w27-a3: TvZ defend-rush at 42w produces Siege Tank from ready factory-techlab")
  (check-true (orders-have-sym? tvz-ords 'medivac)
              "w27-a4: TvZ defend-rush at 42w produces Medivac from ready starport-reactor")

  ;; Also check gas-pinched `90G` (< 125G for Siege Tank) under `defend-rush` at `42w`:
  ;; `widow-mine` MUST NOT hijack `factory-techlab` and `G*` MUST stay `>= 6`!
  (define out-tvz-90g
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 7840 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 320 #:gas 90 #:supply-used 74 #:supply-cap 102
                    #:mineral-harvesters 36 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 6 'refinery 3
                                          'barracks 3 'barracks-techlab 1 'barracks-reactor 2
                                          'factory 1 'factory-techlab 1
                                          'starport 1 'starport-reactor 1)
                    #:open-slots (hasheq 'factory-techlab 1 'factory 1 'barracks-reactor 2 'worker 36)
                    #:units (hasheq 'scv 42 'marine 14 'marauder 2 'siege-tank 1 'medivac 2)
                    #:researched-upgrades '(stimpack combat-shield)
                    #:perception fp-tvz-rush
                    #:owm owm-tvz-rush)))
  (check-false (orders-have-sym? (macro-step-output-orders out-tvz-90g) 'widow-mine)
               "w27-a5: Widow Mine never hijacks ready factory-techlab at 90G during 42w defend-rush")
  (check-true (>= (flow-stoichiometry-report-target-gas-workers (macro-step-output-flow-report out-tvz-90g)) 6)
              "w27-a6: TvZ defend-rush at 90G keeps G* >= 6")

  ;; Reactor-locked Factory #1 (`factory = 1, factory-reactor = 1, factory-techlab = 0`) at 42w under defend-rush:
  ;; promotes 2nd `'factory` so `factory-techlab` can attach!
  (define out-rx-locked
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 7880 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 420 #:gas 180 #:supply-used 74 #:supply-cap 102
                    #:mineral-harvesters 36 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 6 'refinery 3
                                          'barracks 3 'barracks-techlab 1 'barracks-reactor 2
                                          'factory 1 'factory-reactor 1
                                          'starport 1 'starport-reactor 1)
                    #:units (hasheq 'scv 42 'marine 14 'hellion 4 'medivac 2)
                    #:researched-upgrades '(stimpack combat-shield)
                    #:perception fp-tvz-rush
                    #:owm owm-tvz-rush)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-rx-locked) 'factory)
                  (reservations-have-sym? (macro-step-output-reservations out-rx-locked) 'factory))
              "w27-a7: Reactor-locked Factory #1 promotes 2nd Factory so factory-techlab can attach"))

;; (w27-b) Late-game `3,500M / 50G` state with 4 depleted early geysers + 2 active geysers on 5 bases:
;;         keeps `G* >= 6` on active geysers, builds replacement Refineries/Assimilators on open vents,
;;         and flushes `3,500M` into units/facilities without `GAS_ZERO_HARVEST_FREEZE` or `PROD_IDLE_BANK_FREEZE`!
(let ()
  (define fp-split-terran
    (build-frame-perception
     24000
     (list (mk-fp-unit 1 'scv 32.0 32.0) (mk-fp-unit 2 'marine 60.0 40.0))
     (list (mk-fp-unit 10 'orbital-command 32.0 32.0)
           (mk-fp-unit 11 'orbital-command 52.0 34.0)
           (mk-fp-unit 12 'orbital-command 36.0 58.0)
           (mk-fp-unit 13 'planetary-fortress 74.0 42.0)
           (mk-fp-unit 14 'planetary-fortress 42.0 82.0)
           ;; 4 depleted early Refineries (`vespene-contents = 0`) + 2 live Refineries (`1400G`)!
           (hash-set (mk-fp-unit 20 'refinery 29.0 32.0) 'vespene-contents 0)
           (hash-set (mk-fp-unit 21 'refinery 35.0 32.0) 'vespene-contents 0)
           (hash-set (mk-fp-unit 22 'refinery 49.0 34.0) 'vespene-contents 0)
           (hash-set (mk-fp-unit 23 'refinery 55.0 34.0) 'vespene-contents 0)
           (hash-set (mk-fp-unit 24 'refinery 71.0 42.0) 'vespene-contents 1400)
           (hash-set (mk-fp-unit 25 'refinery 77.0 42.0) 'vespene-contents 1400))
     '()
     '()
     #:race 'Terran #:minerals 3500 #:vespene 50 #:supply-used 118 #:supply-cap 190))
  (define inp-split-t
    (mk-step-input #:frame 24000 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 3500 #:gas 50 #:supply-used 118 #:supply-cap 190
                   #:mineral-harvesters 54 #:gas-harvesters 0
                   #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 2 'supply-depot 16
                                         'refinery 6 'barracks 6 'barracks-techlab 2 'barracks-reactor 4
                                         'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                         'engineering-bay 2 'armory 1)
                   #:units (hasheq 'scv 54 'marine 24 'marauder 6 'siege-tank 4 'medivac 4)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells
                                           terran-infantry-weapons-1 terran-infantry-armor-1)
                   #:perception fp-split-terran))
  (define-values (act-rdy act-pend occ-v)
    (active-geyser-counts-for-input inp-split-t))
  (check-equal? act-rdy 2
                "w27-b1: active-geyser-counts-for-input filters 4 depleted Refineries and reports 2 active geysers")
  (check-equal? occ-v 6
                "w27-b2: active-geyser-counts-for-input tracks 6 occupied geyser vents across 5 bases (4 free vents)")
  (define out-split-t (step-macro-engine! (make-macro-engine-state) inp-split-t))
  (define split-t-ords (macro-step-output-orders out-split-t))
  (define split-t-gs (flow-stoichiometry-report-target-gas-workers (macro-step-output-flow-report out-split-t)))
  (check-true (>= split-t-gs 6)
              (format "w27-b3: 3,500M / 50G split-map Terran keeps G* >= 6 on 2 active geysers (got ~a)" split-t-gs))
  (check-true (orders-have-sym? split-t-ords 'refinery)
              "w27-b4: Split-map Terran builds replacement Refinery on fresh 5th-base vent despite 6 historical Refineries")

  ;; Protoss `3,500M / 0G` with `cap-air-latched? = #t` and 4 depleted Assimilators + 2 active Assimilators under `defend-rush`:
  ;; builds replacement `'assimilator` AND warps `'zealot` + `'gateway` (`0` PROD_IDLE_BANK_FREEZE)!
  (define fp-split-protoss
    (build-frame-perception
     25000
     (list (mk-fp-unit 1 'probe 32.0 32.0) (mk-fp-unit 2 'stalker 50.0 34.0))
     (list (mk-fp-unit 10 'nexus 32.0 32.0)
           (mk-fp-unit 11 'nexus 52.0 34.0)
           (mk-fp-unit 12 'nexus 36.0 58.0)
           (mk-fp-unit 13 'nexus 74.0 42.0)
           (mk-fp-unit 14 'nexus 42.0 82.0)
           (hash-set (mk-fp-unit 20 'assimilator 29.0 32.0) 'vespene-contents 0)
           (hash-set (mk-fp-unit 21 'assimilator 35.0 32.0) 'vespene-contents 0)
           (hash-set (mk-fp-unit 22 'assimilator 49.0 34.0) 'vespene-contents 0)
           (hash-set (mk-fp-unit 23 'assimilator 55.0 34.0) 'vespene-contents 0)
           (hash-set (mk-fp-unit 24 'assimilator 71.0 42.0) 'vespene-contents 1200)
           (hash-set (mk-fp-unit 25 'assimilator 77.0 42.0) 'vespene-contents 1200))
     (list (mk-fp-unit 901 'viking 66.0 34.0 #:flying? #t)
           (mk-fp-unit 902 'viking 66.5 34.5 #:flying? #t)
           (mk-fp-unit 903 'siege-tank-sieged 67.0 34.0))
     '()
     #:race 'Protoss #:minerals 3500 #:vespene 0 #:supply-used 84 #:supply-cap 196))
  (define st-split-p (make-macro-engine-state))
  (set-macro-engine-state-cap-air-latched?! st-split-p #t)
  (define out-split-p
    (step-macro-engine!
     st-split-p
     (mk-step-input #:frame 25000 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 3500 #:gas 0 #:supply-used 84 #:supply-cap 196
                    #:mineral-harvesters 52 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'nexus 5 'pylon 16 'assimilator 6
                                          'gateway 2 'warp-gate 6 'cybernetics-core 1
                                          'twilight-council 1 'forge 2 'robotics-facility 2 'stargate 2)
                    #:units (hasheq 'probe 52 'stalker 8 'immortal 2)
                    #:researched-upgrades '(warp-gate-research charge blink)
                    #:perception fp-split-protoss)))
  (define split-p-ords (macro-step-output-orders out-split-p))
  (check-true (>= (flow-stoichiometry-report-target-gas-workers (macro-step-output-flow-report out-split-p)) 6)
              "w27-b5: 3,500M / 0G Protoss keeps G* >= 6 on active Assimilators")
  (check-true (orders-have-sym? split-p-ords 'assimilator)
              "w27-b6: Protoss builds replacement Assimilator even during defend-rush on >= 2 bases")
  (check-true (orders-have-sym? split-p-ords 'zealot)
              "w27-b7: High-bank flush warps Charge Zealots at 3,500M / 0G despite cap-air-latched?=#t"))

;; (w27-c) PvP Natural Timing `< 150s` & Spatial Cannon-Rush Immunity (`#5172480` Fix)
(let ()
  ;; 1. Enemy scouting Probe within 30t of our Nexus + enemy Pylon/Gateway in enemy main `(158, 158)`:
  ;;    NEVER false-triggers `cannon-rush?` -> `PvP-ANTI-1BASE-ALLIN`, and `[22 expand]` commits Nexus
  ;;    even while `cybernetics-core` is still completing!
  (define fp-pvp-scout
    (build-frame-perception
     2950
     (list (mk-fp-unit 1 'probe 32.0 32.0) (mk-fp-unit 2 'probe 156.0 156.0))
     (list (mk-fp-unit 10 'nexus 32.0 32.0)
           (mk-fp-unit 11 'pylon 35.0 32.0)
           (mk-fp-unit 12 'pylon 35.0 35.0)
           (mk-fp-unit 13 'gateway 38.0 32.0)
           (mk-fp-unit 14 'gateway 38.0 35.0)
           (mk-fp-unit 15 'assimilator 29.0 32.0)
           (mk-fp-unit 16 'assimilator 29.0 35.0)
           (mk-fp-unit 17 'cybernetics-core 41.0 32.0 #:build-progress 0.65))
     (list (mk-fp-unit 901 'probe 56.0 32.0)) ;; enemy scout 24t from our Nexus!
     (list (mk-fp-unit 910 'nexus 160.0 160.0)
           (mk-fp-unit 911 'pylon 157.0 157.0) ;; enemy Pylon in THEIR main (> 170t away)!
           (mk-fp-unit 912 'gateway 155.0 157.0))
     #:race 'Protoss #:minerals 410 #:vespene 60 #:supply-used 22 #:supply-cap 31))
  (define st-pvp-nat (make-macro-engine-state))
  (define out-pvp-nat
    (step-macro-engine!
     st-pvp-nat
     (mk-step-input #:frame 2950 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 410 #:gas 60 #:supply-used 22 #:supply-cap 31
                    #:mineral-harvesters 16 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 2 'assimilator 2)
                    #:total-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 2 'assimilator 2 'cybernetics-core 1)
                    #:units (hasheq 'probe 22)
                    #:perception fp-pvp-scout)))
  (check-equal? (bo-playbook-id (bo-front-result-active-playbook (macro-step-output-bo-front out-pvp-nat)))
                'PvP-2GATE-EXPAND-BLINK-IMMORTAL
                "w27-c1: Enemy scout near home + enemy-main Pylon NEVER false-branches to PvP-ANTI-1BASE-ALLIN")
  (check-true (orders-have-sym? (macro-step-output-orders out-pvp-nat) 'nexus)
              "w27-c2: Disjoint [22 expand] starts PvP Natural Nexus (~131s) while cybernetics-core is completing")

  ;; 2. Full closed-loop PvP trajectory (`Protoss` `peaceful-macro-mirror`) starts Natural < 150s (`0` pro-curve failures).
  ;;    Because LotV Nexus construction takes 71.0s, `final-bases >= 2` at 221.0s strictly proves Natural started <= 150.0s!
  (define pvp-traj
    (run-headless-macro-trajectory 'Protoss 'peaceful-macro-mirror #:horizon-frames (SC2-SECONDS->FRAMES 221.0)))
  (check-true (hms-trajectory-result-passed? pvp-traj)
              (format "w27-c3: Closed-loop PvP starts Natural < 150s with zero diagnostics (diag=~a)"
                      (hms-trajectory-result-diagnostics pvp-traj)))
  (check-true (>= (hms-trajectory-result-final-bases pvp-traj) 2)
              "w27-c4: Closed-loop PvP completes 71s Natural Nexus before 221s (Natural start <= 150s)"))

;; (w27-d) Continuous Anti-Reaper (`reaper >= 6`) Counter-Comp + Defensive Anchor Across T/Z/P,
;;          plus Mature 3-Base ZvT Upgrade Continuity (`#5172076`)!
(let ()
  (define owm-reapers
    (mk-owm-summary #:frame 5400 #:enemy-race 'Terran #:confirmed-bases 2
                    #:believed-army-sup 10 #:believed-army-val 800 #:imminent-sup 8
                    #:known-units (hasheq 'reaper 8)))

  ;; 1. Terran vs 8 Reapers: scores `marauder` / `hellion` / `siege-tank` strictly above `marine` + builds `'bunker`!
  (define inp-t-rpr
    (mk-step-input #:frame 5400 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 600 #:gas 200 #:supply-used 42 #:supply-cap 78
                   #:mineral-harvesters 30 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 5 'refinery 3
                                         'barracks 2 'barracks-techlab 1 'barracks-reactor 1
                                         'factory 1 'factory-techlab 1)
                   #:units (hasheq 'scv 38 'marine 4)
                   #:researched-upgrades '(stimpack concussive-shells)
                   #:owm owm-reapers))
  (define sc-t-rpr (score-candidate-combat-units inp-t-rpr (build-believed-enemy-distribution inp-t-rpr)))
  (check-true (> (hash-ref sc-t-rpr 'marauder 0.0) (hash-ref sc-t-rpr 'marine 0.0))
              "w27-d1: Terran scores Armored Concussive Marauder strictly above fragile Marine vs Reapers")
  (check-true (> (hash-ref sc-t-rpr 'hellion 0.0) (hash-ref sc-t-rpr 'marine 0.0))
              "w27-d2: Terran scores 4.25-speed anti-Light Hellion strictly above Marine vs Reapers")
  (check-true (> (hash-ref sc-t-rpr 'siege-tank 0.0) (hash-ref sc-t-rpr 'marine 0.0))
              "w27-d3: Terran scores 13t Armored Siege Tank strictly above Marine vs Reapers")
  (define out-t-rpr (step-macro-engine! (make-macro-engine-state) inp-t-rpr))
  (define t-rpr-ords (macro-step-output-orders out-t-rpr))
  (check-true (or (orders-have-sym? t-rpr-ords 'marauder)
                  (orders-have-sym? t-rpr-ords 'siege-tank)
                  (orders-have-sym? t-rpr-ords 'hellion))
              "w27-d4: Terran trains Marauder/SiegeTank/Hellion counter vs 8 Reapers")
  (check-true (orders-have-sym? t-rpr-ords 'bunker)
              "w27-d5: Terran proactively builds defensive Bunker anchor vs 8 Reapers")

  ;; 2. Zerg vs 8 Reapers: scores `roach` strictly above `zergling` + builds `'spine-crawler`!
  (define inp-z-rpr
    (mk-step-input #:frame 5400 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 600 #:gas 150 #:supply-used 54 #:supply-cap 78 #:larva-count 4
                   #:mineral-harvesters 32 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'extractor 2 'spawning-pool 1 'roach-warren 1)
                   #:units (hasheq 'drone 38 'queen 3 'roach 2 'overlord 8)
                   #:researched-upgrades '(metabolic-boost)
                   #:owm owm-reapers))
  (define sc-z-rpr (score-candidate-combat-units inp-z-rpr (build-believed-enemy-distribution inp-z-rpr)))
  (check-true (> (hash-ref sc-z-rpr 'roach 0.0) (hash-ref sc-z-rpr 'zergling 0.0))
              "w27-d6: Zerg scores Armored Roach strictly above fragile Zergling vs Reapers")
  (define out-z-rpr (step-macro-engine! (make-macro-engine-state) inp-z-rpr))
  (define z-rpr-ords (macro-step-output-orders out-z-rpr))
  (check-true (orders-have-sym? z-rpr-ords 'roach)
              "w27-d7: Zerg morphs Roaches vs 8 Reapers")
  (check-true (orders-have-sym? z-rpr-ords 'spine-crawler)
              "w27-d8: Zerg proactively builds defensive Spine Crawler anchor vs 8 Reapers")

  ;; 3. Protoss vs 8 Reapers: scores `stalker` & `adept` strictly above `zealot` + builds `'shield-battery`!
  (define inp-p-rpr
    (mk-step-input #:frame 5400 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 600 #:gas 200 #:supply-used 42 #:supply-cap 78
                   #:mineral-harvesters 30 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 5 'assimilator 3
                                         'gateway 1 'warp-gate 3 'cybernetics-core 1)
                   #:units (hasheq 'probe 38 'stalker 2)
                   #:researched-upgrades '(warp-gate-research)
                   #:owm owm-reapers))
  (define sc-p-rpr (score-candidate-combat-units inp-p-rpr (build-believed-enemy-distribution inp-p-rpr)))
  (check-true (> (hash-ref sc-p-rpr 'stalker 0.0) (hash-ref sc-p-rpr 'zealot 0.0))
              "w27-d9: Protoss scores 6t Armored Stalker strictly above kited Zealot vs Reapers")
  (check-true (> (hash-ref sc-p-rpr 'adept 0.0) (hash-ref sc-p-rpr 'zealot 0.0))
              "w27-d10: Protoss scores anti-Light Adept strictly above Zealot vs Reapers")
  (define out-p-rpr (step-macro-engine! (make-macro-engine-state) inp-p-rpr))
  (define p-rpr-ords (macro-step-output-orders out-p-rpr))
  (check-true (or (orders-have-sym? p-rpr-ords 'stalker)
                  (orders-have-sym? p-rpr-ords 'adept))
              "w27-d11: Protoss warps Stalker/Adept ahead of Zealot vs 8 Reapers")
  (check-true (orders-have-sym? p-rpr-ords 'shield-battery)
              "w27-d12: Protoss proactively builds Shield Battery anchor vs 8 Reapers")

  ;; 4. Mature 3-base `50w` ZvT under midgame outer-perimeter `'defend-rush` standoff (`#5172076`):
  ;;    researches `+2` upgrades past `+1` and builds missing `evolution-chamber` instead of stalling at Upg=1!
  (define fp-zvt-standoff
    (build-frame-perception
     12000
     (list (mk-fp-unit 1 'drone 32.0 32.0)
           (mk-fp-unit 2 'roach 54.0 34.0) (mk-fp-unit 3 'roach 55.0 34.0)
           (mk-fp-unit 4 'hydralisk 53.0 34.0) (mk-fp-unit 5 'hydralisk 53.5 34.5))
     (list (mk-fp-unit 10 'lair 32.0 32.0)
           (mk-fp-unit 11 'hatchery 52.0 32.0)
           (mk-fp-unit 12 'hatchery 32.0 56.0)
           (mk-fp-unit 13 'spawning-pool 35.0 30.0)
           (mk-fp-unit 14 'roach-warren 35.0 33.0)
           (mk-fp-unit 15 'hydralisk-den 38.0 30.0)
           (mk-fp-unit 16 'evolution-chamber 29.0 30.0)
           (mk-fp-unit 17 'evolution-chamber 29.0 33.0))
     ;; Enemy Bio/Tank holding 30t outside Natural Hatchery (26t < 30t <= 34t -> outer standoff `defend-rush`)!
     (list (mk-fp-unit 901 'siege-tank-sieged 82.0 32.0)
           (mk-fp-unit 902 'siege-tank-sieged 82.5 32.0)
           (mk-fp-unit 903 'siege-tank-sieged 82.0 32.5)
           (mk-fp-unit 904 'siege-tank-sieged 82.5 32.5)
           (mk-fp-unit 905 'marine 81.0 32.0)
           (mk-fp-unit 906 'marine 81.5 32.5)
           (mk-fp-unit 907 'marine 81.0 32.5)
           (mk-fp-unit 908 'marine 81.5 32.0))
     '()
     #:race 'Zerg #:minerals 520 #:vespene 360 #:supply-used 108 #:supply-cap 146))
  (define out-zvt-upg
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 12000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 520 #:gas 360 #:supply-used 108 #:supply-cap 146
                    #:larva-count 3 #:mineral-harvesters 41 #:gas-harvesters 9
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'evolution-chamber 2 'extractor 4)
                    #:units (hasheq 'drone 50 'queen 4 'roach 10 'hydralisk 8 'overlord 14)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines muscular-augments
                                            zerg-missile-weapons-1 zerg-ground-armor-1)
                    #:perception fp-zvt-standoff)))
  (define zvt-upg-ords (macro-step-output-orders out-zvt-upg))
  (check-true (or (orders-have-sym? zvt-upg-ords 'zerg-missile-weapons-2)
                  (orders-have-sym? zvt-upg-ords 'zerg-ground-armor-2))
              "w27-d13: Mature 3-base ZvT continues +2/+2 Evolution Chamber upgrades despite outer standoff"))

;; =============================================================================
;; Suite 13: Wave 29 Situation-Conditioned Macro Curves (Anti-Capital-Air,
;;           Anti-2Base/+2 Timing Hold & Tech Density, and 1-Base Graduation)
;; =============================================================================
(printf "[13/13] Verifying Wave 29 Situation-Conditioned Macro Curves (Anti-Capital-Air, Anti-Timing, & 1-Base Graduation)...\n")

;; (w29-a) TvT vs Mass Battlecruiser / Passive Capital-Air Turtle:
;;   - Scores and weights `thor` (High Impact Payload) + `viking-fighter` + `raven` + `battlecruiser`
;;     far above 6-damage Marines against +2 Armored Massive Battlecruisers;
;;   - Scales infrastructure from 3 Barracks / 1 Factory / 1 Starport to `>= 4` Starports +
;;     `>= 2` Factories + `2` Armories + `fusion-core` (keeping Barracks `<= 4`), attaches mixed
;;     `factory-techlab` + `starport-reactor` + `starport-techlab`, and trains all 4 anti-BC units;
;;   - Unlocks proactive 5th-7th base expansion (`>= 650M` bank surge, `'anti-turtle` posture).
(let ()
  (define owm-mass-bc
    (mk-owm-summary #:frame 14000 #:enemy-race 'Terran #:confirmed-bases 4
                    #:confirmed-geysers 8 #:happy-bases 4 #:est-workers 66
                    #:believed-army-sup 120 #:believed-army-val 14000 #:imminent-sup 0
                    #:prod-cnt 6 #:req-aa? #t #:siege-turtle-cnt 6
                    #:known-bldgs (hasheq 'starport 4 'starport-techlab 4 'fusion-core 1 'armory 2
                                          'planetary-fortress 2 'missile-turret 8)
                    #:known-units (hasheq 'battlecruiser 20 'siege-tank-sieged 3)))
  (define anchors-bc
    (hasheq 'main (cons 32.0 32.0)
            'natural (cons 52.0 32.0)
            'wall (cons 44.0 34.0)
            'third (cons 72.0 32.0)
            'enemy-capital-air-count 20
            'enemy-upgrades '(terran-ship-weapons-2 terran-vehicle-and-ship-armor-2)
            'enemy-max-atk-upg 2
            'enemy-max-arm-upg 2))
  (define inp-tvt-bc0
    (mk-step-input #:frame 14000 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 720 #:gas 480 #:supply-used 98 #:supply-cap 150
                   #:mineral-harvesters 44 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 1 'supply-depot 12
                                         'refinery 6 'barracks 3 'barracks-reactor 2 'barracks-techlab 1
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                         'engineering-bay 1)
                   #:units (hasheq 'scv 60 'marine 12 'siege-tank 2 'medivac 2)
                   #:researched-upgrades '(stimpack combat-shield)
                   #:owm owm-mass-bc
                   #:anchors-xy anchors-bc))
  (define dist-tvt-bc (build-believed-enemy-distribution inp-tvt-bc0))
  (check-true (>= (hash-ref dist-tvt-bc 'battlecruiser 0.0) 20.0)
              "w29-a1: build-believed-enemy-distribution preserves >= 20 tracked Battlecruisers")
  (define sc-tvt-bc (score-candidate-combat-units inp-tvt-bc0 dist-tvt-bc #:m-rate-sec 36.0 #:g-rate-sec 16.0))
  (check-true (> (hash-ref sc-tvt-bc 'thor 0.0) (hash-ref sc-tvt-bc 'marine 0.0))
              "w29-a2: High Impact Payload Thor scores strictly above Marine vs +2 Armored Battlecruisers")
  (check-true (> (hash-ref sc-tvt-bc 'viking-fighter 0.0) (hash-ref sc-tvt-bc 'marine 0.0))
              "w29-a3: 9t Armored-bonus Viking scores strictly above Marine vs Battlecruisers")
  (check-true (> (hash-ref sc-tvt-bc 'raven 0.0) (hash-ref sc-tvt-bc 'marine 0.0))
              "w29-a4: Interference Matrix / Anti-Armor Raven is candidate-scored strictly above Marine vs Battlecruisers")
  (check-true (> (hash-ref sc-tvt-bc 'battlecruiser 0.0) (hash-ref sc-tvt-bc 'marine 0.0))
              "w29-a5: Yamato Battlecruiser scores strictly above Marine vs mass Battlecruisers")

  (define mix-tvt-bc
    (compute-target-comp-mix 'Terran sc-tvt-bc dist-tvt-bc
                             (hasheq 'marine 0.50 'siege-tank 0.30 'medivac 0.20)))
  (define anti-bc-share
    (+ (hash-ref mix-tvt-bc 'thor 0.0)
       (hash-ref mix-tvt-bc 'viking-fighter 0.0)
       (hash-ref mix-tvt-bc 'raven 0.0)
       (hash-ref mix-tvt-bc 'battlecruiser 0.0)))
  (check-true (>= anti-bc-share 0.75)
              (format "w29-a6: Terran comp-mix allocates >= 75% weight to Thor+Viking+Raven+BC vs 20 BCs (got ~a)"
                      anti-bc-share))
  (check-true (<= (hash-ref mix-tvt-bc 'marine 0.0) 0.15)
              "w29-a7: Terran comp-mix suppresses 6-damage Marine share <= 15% vs +2 Armored Battlecruisers")

  ;; Proactive 5th-7th base expansion check (`680M >= 650M` bank surge on 4 bases with `< 0.25` home threat):
  (define out-tvt-exp4 (step-macro-engine! (make-macro-engine-state) inp-tvt-bc0))
  (check-equal? (macro-step-output-posture out-tvt-exp4) 'anti-turtle
                "w29-a8: Passive capital-air fleet (< 0.25 home threat) engages anti-turtle map-control posture")
  (check-true (>= (macro-step-output-target-bases out-tvt-exp4) 5)
              "w29-a9: 4-base Terran vs passive Battlecruiser turtle unlocks >= 5 target bases at 720M")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-tvt-exp4) 'command-center)
                  (reservations-have-sym? (macro-step-output-reservations out-tvt-exp4) 'command-center))
              "w29-a10: 4-base Terran commits or reserves 5th Command Center at >= 650M vs passive BC turtle")

  ;; Closed-loop multi-step facility & fleet rollout on 5 bases (`60w`, steady 5-base + 8-Refinery income):
  ;; verifies Terran scales to `>= 4` Starports + `>= 2` Factories + `2` Armories + `fusion-core`
  ;; (keeping `barracks <= 4`) and produces `thor`, `viking-fighter`, `raven`, and `battlecruiser`!
  (define st-bc-sim (make-macro-engine-state))
  (define sim-bldgs
    (make-hasheq (list (cons 'orbital-command 3) (cons 'planetary-fortress 2)
                       (cons 'supply-depot 18) (cons 'refinery 8)
                       (cons 'barracks 3) (cons 'barracks-reactor 2) (cons 'barracks-techlab 1)
                       (cons 'factory 1) (cons 'factory-techlab 1)
                       (cons 'starport 1) (cons 'starport-reactor 1)
                       (cons 'engineering-bay 1))))
  (define sim-units
    (make-hasheq (list (cons 'scv 60) (cons 'marine 10) (cons 'siege-tank 2) (cons 'medivac 2))))
  (define sim-upgs (list 'stimpack 'combat-shield))
  (define sim-min 650)
  (define sim-gas 500)
  (for ([step-idx (in-range 28)])
    (define sup-used
      (+ (hash-ref sim-units 'scv 0)
         (* 1 (hash-ref sim-units 'marine 0))
         (* 3 (hash-ref sim-units 'siege-tank 0))
         (* 2 (hash-ref sim-units 'medivac 0))
         (* 2 (hash-ref sim-units 'viking-fighter 0))
         (* 2 (hash-ref sim-units 'raven 0))
         (* 6 (hash-ref sim-units 'thor 0))
         (* 6 (hash-ref sim-units 'battlecruiser 0))))
    (define rdy-imm (for/hasheq ([(k v) (in-hash sim-bldgs)]) (values k v)))
    (define units-imm (for/hasheq ([(k v) (in-hash sim-units)]) (values k v)))
    (define n-fac (hash-ref sim-bldgs 'factory 0))
    (define n-fac-tl (hash-ref sim-bldgs 'factory-techlab 0))
    (define n-fac-rx (hash-ref sim-bldgs 'factory-reactor 0))
    (define n-sp (hash-ref sim-bldgs 'starport 0))
    (define n-sp-tl (hash-ref sim-bldgs 'starport-techlab 0))
    (define n-sp-rx (hash-ref sim-bldgs 'starport-reactor 0))
    (define open-imm
      (hasheq 'worker 40
              'townhall-any (+ (hash-ref sim-bldgs 'orbital-command 0)
                               (hash-ref sim-bldgs 'planetary-fortress 0)
                               (hash-ref sim-bldgs 'command-center 0))
              'barracks (max 0 (- (hash-ref sim-bldgs 'barracks 0) 3))
              'barracks-reactor (* 2 (hash-ref sim-bldgs 'barracks-reactor 0))
              'barracks-techlab (hash-ref sim-bldgs 'barracks-techlab 0)
              'factory (max 0 (- n-fac (+ n-fac-tl n-fac-rx)))
              'factory-techlab n-fac-tl
              'factory-reactor (* 2 n-fac-rx)
              'starport (max 0 (- n-sp (+ n-sp-tl n-sp-rx)))
              'starport-techlab n-sp-tl
              'starport-reactor (* 2 n-sp-rx)
              'armory (hash-ref sim-bldgs 'armory 0)
              'fusion-core (hash-ref sim-bldgs 'fusion-core 0)))
    (define step-in
      (mk-step-input #:frame (+ 14500 (* step-idx 112))
                     #:race 'Terran #:enemy-race 'Terran
                     #:minerals sim-min #:gas sim-gas
                     #:supply-used (min 196 sup-used) #:supply-cap 200
                     #:mineral-harvesters 40 #:gas-harvesters 20
                     #:ready-bldgs rdy-imm #:units units-imm
                     #:researched-upgrades sim-upgs
                     #:open-slots open-imm
                     #:owm owm-mass-bc
                     #:anchors-xy anchors-bc))
    (define step-out (step-macro-engine! st-bc-sim step-in))
    (for ([o (in-list (macro-step-output-orders step-out))])
      (define sym (macro-order-sym o))
      (define cnt (macro-order-count o))
      (define nd (lookup-sc2-tech-node sym))
      (when nd
        (set! sim-min (max 0 (- sim-min (* cnt (sc2-tech-node-min-cost nd)))))
        (set! sim-gas (max 0 (- sim-gas (* cnt (sc2-tech-node-gas-cost nd))))))
      (case (macro-order-kind o)
        [(build expand addon)
         (hash-set! sim-bldgs sym (+ (hash-ref sim-bldgs sym 0) cnt))]
        [(morph-bldg)
         (when (and (memq sym '(orbital-command planetary-fortress))
                    (> (hash-ref sim-bldgs 'command-center 0) 0))
           (hash-set! sim-bldgs 'command-center (sub1 (hash-ref sim-bldgs 'command-center 0)))
           (hash-set! sim-bldgs sym (add1 (hash-ref sim-bldgs sym 0))))]
        [(train-batch morph-unit-batch warp-in-batch)
         (hash-set! sim-units sym (+ (hash-ref sim-units sym 0) cnt))]
        [(research)
         (unless (memq sym sim-upgs)
           (set! sim-upgs (cons sym sim-upgs)))]))
    (set! sim-min (min 1400 (+ sim-min 290)))
    (set! sim-gas (min 1100 (+ sim-gas 210))))

  (check-true (>= (hash-ref sim-bldgs 'starport 0) 4)
              (format "w29-a11: Closed-loop TvT vs mass BC scales to >= 4 Starports (got ~a)"
                      (hash-ref sim-bldgs 'starport 0)))
  (check-true (>= (hash-ref sim-bldgs 'factory 0) 2)
              (format "w29-a12: Closed-loop TvT vs mass BC scales to >= 2 Factories (got ~a)"
                      (hash-ref sim-bldgs 'factory 0)))
  (check-true (>= (hash-ref sim-bldgs 'armory 0) 2)
              (format "w29-a13: Closed-loop TvT vs mass BC unlocks 2 Armories for vehicle/ship upgrades + Thors (got ~a)"
                      (hash-ref sim-bldgs 'armory 0)))
  (check-true (>= (hash-ref sim-bldgs 'fusion-core 0) 1)
              "w29-a14: Closed-loop TvT vs mass BC unlocks Fusion Core for Battlecruisers")
  (check-true (<= (hash-ref sim-bldgs 'barracks 0) 4)
              (format "w29-a15: Composition-conditioned infra scaler keeps Barracks <= 4 instead of 8-Rax Marine dump (got ~a)"
                      (hash-ref sim-bldgs 'barracks 0)))
  (check-true (and (>= (hash-ref sim-bldgs 'starport-reactor 0) 1)
                   (>= (hash-ref sim-bldgs 'starport-techlab 0) 1)
                   (>= (hash-ref sim-bldgs 'factory-techlab 0) 2))
              "w29-a16: Addon planner maintains mixed starport-reactor + starport-techlab + >=2 factory-techlab")
  (check-true (>= (hash-ref sim-units 'thor 0) 2)
              (format "w29-a17: Closed-loop TvT vs mass BC produces Thors (got ~a)"
                      (hash-ref sim-units 'thor 0)))
  (check-true (>= (hash-ref sim-units 'viking-fighter 0) 4)
              (format "w29-a18: Closed-loop TvT vs mass BC produces Vikings (got ~a)"
                      (hash-ref sim-units 'viking-fighter 0)))
  (check-true (and (>= (hash-ref sim-units 'raven 0) 1)
                   (<= (hash-ref sim-units 'raven 0) 6))
              (format "w29-a19: Closed-loop TvT vs mass BC produces bounded Ravens 1..6 (got ~a)"
                      (hash-ref sim-units 'raven 0)))
  (check-true (>= (hash-ref sim-units 'battlecruiser 0) 1)
              (format "w29-a20: Closed-loop TvT vs mass BC produces Battlecruisers once Fusion Core completes (got ~a)"
                      (hash-ref sim-units 'battlecruiser 0)))
  (define tot-sim-bases
    (+ (hash-ref sim-bldgs 'orbital-command 0)
       (hash-ref sim-bldgs 'planetary-fortress 0)
       (hash-ref sim-bldgs 'command-center 0)))
  (check-true (>= tot-sim-bases 6)
              (format "w29-a21: Closed-loop TvT vs passive BC turtle proactively expands to >= 6 bases (got ~a)"
                      tot-sim-bases)))

;; (w29-b) Zerg & Protoss Anti-Capital-Air Scaling (Corruptor+Viper+Hydra+Spore & Tempest+VoidRay+Stargates):
(let ()
  (define owm-cap-air
    (mk-owm-summary #:frame 13500 #:enemy-race 'Terran #:confirmed-bases 3
                    #:confirmed-geysers 6 #:happy-bases 3 #:est-workers 58
                    #:believed-army-sup 84 #:believed-army-val 9800 #:imminent-sup 0
                    #:req-aa? #t #:siege-turtle-cnt 4
                    #:known-bldgs (hasheq 'starport 3 'fusion-core 1)
                    #:known-units (hasheq 'battlecruiser 12)))

  ;; 1. Zerg vs 12 Battlecruisers: promotes `corruptor + viper + hydralisk`, unlocks `spire`/`hive`, builds `spore-crawler`!
  (define inp-z-bc
    (mk-step-input #:frame 13500 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 680 #:gas 480 #:supply-used 96 #:supply-cap 140 #:larva-count 6
                   #:mineral-harvesters 42 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'hive 1 'hatchery 3 'extractor 6 'spawning-pool 1
                                         'hydralisk-den 1 'infestation-pit 1 'spire 1)
                   #:units (hasheq 'drone 58 'queen 4 'corruptor 4 'hydralisk 6 'overlord 14)
                   #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments)
                   #:owm owm-cap-air))
  (define dist-z-bc (build-believed-enemy-distribution inp-z-bc))
  (define sc-z-bc (score-candidate-combat-units inp-z-bc dist-z-bc #:m-rate-sec 36.0 #:g-rate-sec 16.0))
  (define mix-z-bc
    (compute-target-comp-mix 'Zerg sc-z-bc dist-z-bc
                             (hasheq 'roach 0.50 'hydralisk 0.50)))
  (check-true (>= (+ (hash-ref mix-z-bc 'corruptor 0.0)
                     (hash-ref mix-z-bc 'viper 0.0)
                     (hash-ref mix-z-bc 'hydralisk 0.0))
                  0.75)
              "w29-b1: Zerg comp-mix allocates >= 75% to Corruptor + Viper + Hydralisk vs mass Battlecruisers")
  (define st-z-bc (make-macro-engine-state))
  (define out-z-bc (step-macro-engine! st-z-bc inp-z-bc))
  (define z-bc-ords (macro-step-output-orders out-z-bc))
  (define z-bc-resv (macro-step-output-reservations out-z-bc))
  (check-true (or (orders-have-sym? z-bc-ords 'corruptor)
                  (orders-have-sym? z-bc-ords 'viper)
                  (orders-have-sym? z-bc-ords 'hydralisk)
                  (reservations-have-sym? z-bc-resv 'corruptor))
              "w29-b2: Zerg commits or reserves Corruptor/Viper/Hydralisk alongside 5th Hatch + Flyer +1 vs 12 BCs")
  (check-true (orders-have-sym? z-bc-ords 'spore-crawler)
              "w29-b3: Zerg builds proactive Spore Crawler protection vs >= 2 enemy capital ships")
  ;; While 5th Hatchery is completing (`pend-bases = 1`), next step morphs Corruptor/Viper/Hydralisk directly!
  (define out-z-bc2
    (step-macro-engine!
     st-z-bc
     (mk-step-input #:frame 13612 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 780 #:gas 520 #:supply-used 102 #:supply-cap 146 #:larva-count 6
                    #:mineral-harvesters 44 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'hive 1 'hatchery 3 'extractor 7 'spawning-pool 1
                                          'evolution-chamber 2 'spore-crawler 4 'baneling-nest 1
                                          'hydralisk-den 1 'infestation-pit 1 'spire 1)
                    #:total-bldgs (hasheq 'hive 1 'hatchery 4 'extractor 7 'spawning-pool 1
                                          'evolution-chamber 2 'spore-crawler 4 'baneling-nest 1
                                          'hydralisk-den 1 'infestation-pit 1 'spire 1)
                    #:open-slots (hasheq 'worker 44 'larva 6 'townhall-any 4)
                    #:units (hasheq 'drone 62 'queen 4 'corruptor 4 'hydralisk 6 'overseer 2 'overlord 14)
                    #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments zerg-flyer-weapons-1)
                    #:owm owm-cap-air)))
  (define z-bc2-ords (macro-step-output-orders out-z-bc2))
  (check-true (or (orders-have-sym? z-bc2-ords 'corruptor)
                  (orders-have-sym? z-bc2-ords 'viper)
                  (orders-have-sym? z-bc2-ords 'hydralisk))
              "w29-b3b: Saturated Zerg directly morphs Corruptor/Viper/Hydralisk vs mass Battlecruisers")

  ;; 2. Protoss vs 12 Battlecruisers: promotes `tempest + void-ray + high-templar/archon`, unlocks `fleet-beacon`,
  ;;    and scales `stargate` beyond 1 instead of pure Gateway spam!
  (define inp-p-bc
    (mk-step-input #:frame 13500 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 700 #:gas 450 #:supply-used 94 #:supply-cap 140
                   #:mineral-harvesters 42 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 12 'assimilator 6
                                         'warp-gate 4 'cybernetics-core 1 'stargate 1
                                         'twilight-council 1 'templar-archive 1)
                   #:open-slots (hasheq 'worker 42 'nexus 3 'warp-gate 4 'stargate 1)
                   #:units (hasheq 'probe 58 'stalker 8 'void-ray 2 'high-templar 2)
                   #:researched-upgrades '(warp-gate-research)
                   #:owm owm-cap-air))
  (define dist-p-bc (build-believed-enemy-distribution inp-p-bc))
  (define sc-p-bc (score-candidate-combat-units inp-p-bc dist-p-bc #:m-rate-sec 36.0 #:g-rate-sec 16.0))
  (define mix-p-bc
    (compute-target-comp-mix 'Protoss sc-p-bc dist-p-bc
                             (hasheq 'zealot 0.45 'stalker 0.55)))
  (check-true (>= (+ (hash-ref mix-p-bc 'tempest 0.0)
                     (hash-ref mix-p-bc 'void-ray 0.0)
                     (hash-ref mix-p-bc 'carrier 0.0)
                     (hash-ref mix-p-bc 'high-templar 0.0)
                     (hash-ref mix-p-bc 'archon 0.0))
                  0.65)
              "w29-b4: Protoss comp-mix shifts >= 65% into Tempest/VoidRay/Carrier/HT/Archon vs Battlecruisers")
  (define st-p-bc (make-macro-engine-state))
  (define out-p-bc (step-macro-engine! st-p-bc inp-p-bc))
  (define p-bc-ords (macro-step-output-orders out-p-bc))
  (define p-bc-resv (macro-step-output-reservations out-p-bc))
  (check-true (or (orders-have-sym? p-bc-ords 'fleet-beacon)
                  (reservations-have-sym? p-bc-resv 'fleet-beacon))
              "w29-b5: Protoss unlocks Fleet Beacon promptly vs capital air on >= 3 bases")
  ;; While 5th Nexus is completing (`pend-bases = 1`) and Fleet Beacon is ready, scales 2nd-4th Stargate and produces Tempest/VoidRay!
  (define out-p-bc2
    (step-macro-engine!
     st-p-bc
     (mk-step-input #:frame 13612 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 1020 #:gas 650 #:supply-used 102 #:supply-cap 148
                    #:mineral-harvesters 46 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'nexus 4 'pylon 14 'assimilator 7 'photon-cannon 4
                                          'warp-gate 4 'cybernetics-core 1 'stargate 1 'fleet-beacon 1
                                          'twilight-council 1 'templar-archive 1 'robotics-facility 1)
                    #:total-bldgs (hasheq 'nexus 5 'pylon 14 'assimilator 7 'photon-cannon 4
                                          'warp-gate 4 'cybernetics-core 1 'stargate 1 'fleet-beacon 1
                                          'twilight-council 1 'templar-archive 1 'robotics-facility 1)
                    #:open-slots (hasheq 'worker 46 'townhall-any 4 'warp-gate 4 'stargate 1)
                    #:units (hasheq 'probe 64 'observer 2 'stalker 8 'void-ray 2 'high-templar 2)
                    #:researched-upgrades '(warp-gate-research blink charge protoss-air-weapons-1)
                    #:owm owm-cap-air)))
  (define p-bc2-ords (macro-step-output-orders out-p-bc2))
  (define p-bc2-resv (macro-step-output-reservations out-p-bc2))
  (check-true (or (orders-have-sym? p-bc2-ords 'stargate)
                  (reservations-have-sym? p-bc2-resv 'stargate))
              "w29-b6: Composition-conditioned Protoss infra scaler adds 2nd-4th Stargate with only 4 Warp-Gates")
  (check-true (or (orders-have-sym? p-bc2-ords 'tempest)
                  (orders-have-sym? p-bc2-ords 'void-ray))
              "w29-b7: Protoss produces Tempest/Void Ray once Fleet Beacon is ready"))

;; (w29-c) ZvP vs 8:00 +2 Immortal / Colossus / Chargelot / Archon Sharp Timing Push:
;;   - Raises fog-army safety weight (`0.35 -> 0.78..0.90`) and holds Zerg `W* <= 52` (`46..52` band)
;;     with `0` Drone orders and `B* <= 3` on `52` Drones & `1,450` Roach army until `>= 0.85x` safety parity,
;;     then cleanly releases `W*` once parity is achieved;
;;   - Unlocks and produces `ravager` + `hydralisk` + `lurker` + `baneling` alongside `roach` on 3 bases!
(let ()
  (define owm-zvp-timing
    (mk-owm-summary #:frame 10752 #:enemy-race 'Protoss #:confirmed-bases 2
                    #:confirmed-geysers 4 #:happy-bases 3 #:est-workers 44
                    #:stopped-expanding? #f
                    #:believed-army-sup 42 #:believed-army-val 3150 #:imminent-sup 14
                    #:prod-cnt 7
                    #:known-bldgs (hasheq 'nexus 2 'gateway 7 'cybernetics-core 1 'forge 2
                                          'twilight-council 1 'robotics-facility 1 'robotics-bay 1
                                          'templar-archive 1)
                    #:known-units (hasheq 'zealot 10 'stalker 6 'immortal 3 'colossus 1 'archon 1)))
  (define anchors-zvp-timing
    (hasheq 'main (cons 32.0 32.0)
            'natural (cons 52.0 32.0)
            'wall (cons 44.0 34.0)
            'third (cons 72.0 32.0)
            'enemy-upgrades '(protoss-ground-weapons-2 protoss-ground-armor-1 charge extended-thermal-lance)
            'enemy-max-atk-upg 2
            'enemy-max-arm-upg 1))

  ;; 1. Under-parity Zerg (`52` Drones, `14` Roaches + `1` Zerglingpair = `1,450` army value vs `3,150` +2 Protoss timing):
  (define inp-zvp-under
    (mk-step-input #:frame 10752 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 520 #:gas 320 #:supply-used 84 #:supply-cap 122 #:larva-count 6
                   #:mineral-harvesters 40 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'extractor 4 'spawning-pool 1
                                         'roach-warren 1 'hydralisk-den 1 'baneling-nest 1)
                   #:units (hasheq 'drone 52 'queen 4 'roach 14 'zergling 2 'overlord 12)
                   #:researched-upgrades '(metabolic-boost glial-reconstitution zerg-missile-weapons-1)
                   #:owm owm-zvp-timing
                   #:anchors-xy anchors-zvp-timing))
  (define st-zvp-under (make-macro-engine-state))
  (define out-zvp-under (step-macro-engine! st-zvp-under inp-zvp-under))
  (define wstar-under (macro-step-output-worker-target out-zvp-under))
  (define bstar-under (macro-step-output-target-bases out-zvp-under))
  (define ords-under (macro-step-output-orders out-zvp-under))
  (check-true (and (>= wstar-under 46) (<= wstar-under 52))
              (format "w29-c1: ZvP vs 8:00 +2 Immortal/Colossus timing holds W* in 46..52 scenario band (got ~a)"
                      wstar-under))
  (check-false (orders-have-sym? ords-under 'drone)
               "w29-c2: Zerg NEVER over-drones past 52 on 1,450 Roach army into 8:00 +2 Protoss timing")
  (check-true (<= bstar-under 3)
              (format "w29-c3: Zerg holds greedy 4th Hatchery (B* <= 3) until timing parity is met (got ~a)"
                      bstar-under))

  ;; 2. Parity-achieved Zerg (`3,200+` army value >= 0.85 * safety floor): releases `W* >= 58`!
  (define inp-zvp-parity
    (mk-step-input #:frame 10752 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 520 #:gas 320 #:supply-used 118 #:supply-cap 146 #:larva-count 6
                   #:mineral-harvesters 40 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'extractor 4 'spawning-pool 1
                                         'roach-warren 1 'hydralisk-den 1 'lurker-den 1 'baneling-nest 1)
                   #:units (hasheq 'drone 52 'queen 4 'roach 10 'ravager 5 'hydralisk 8 'lurker 3 'baneling 4 'overlord 15)
                   #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines muscular-augments
                                           zerg-missile-weapons-1 zerg-ground-armor-1)
                   #:owm owm-zvp-timing
                   #:anchors-xy anchors-zvp-timing))
  (define out-zvp-parity (step-macro-engine! (make-macro-engine-state) inp-zvp-parity))
  (check-true (>= (macro-step-output-worker-target out-zvp-parity) 58)
              (format "w29-c4: Once Zerg achieves >= 0.85x army value/supply parity, W* releases >= 58 (got ~a)"
                      (macro-step-output-worker-target out-zvp-parity)))

  ;; 3. Closed-loop ZvP anti-timing tech density rollout (`50` Drones on 3 bases starting on pure T1 Roaches):
  ;;    unlocks `baneling-nest`, `hydralisk-den`, and `lurker-den`, keeps Drones `<= 52` while under parity,
  ;;    and produces `ravager`, `hydralisk`, `lurker`, and `baneling` alongside `roach`!
  (define dist-zvp (build-believed-enemy-distribution inp-zvp-under))
  (define sc-zvp (score-candidate-combat-units inp-zvp-under dist-zvp #:m-rate-sec 34.0 #:g-rate-sec 12.0))
  (check-true (> (hash-ref sc-zvp 'ravager 0.0) 0.0)
              "w29-c5: Non-Armored Corrosive-Bile Ravager gets positive score vs Immortal/Colossus/Archon timing")
  (check-true (> (hash-ref sc-zvp 'lurker 0.0) (hash-ref sc-zvp 'roach 0.0))
              "w29-c6: Armored-bonus splash Lurker scores strictly above T1 Roach vs Protoss ground timing")
  (define mix-zvp
    (compute-target-comp-mix 'Zerg sc-zvp dist-zvp
                             (hasheq 'roach 0.45 'hydralisk 0.35 'zergling 0.20)))
  (check-true (<= (hash-ref mix-zvp 'baneling 0.0) 0.180001)
              "w29-c7: Baneling share stays bounded <= 18% against mixed Armored/Light Protoss timing")
  (check-true (>= (+ (hash-ref mix-zvp 'ravager 0.0)
                     (hash-ref mix-zvp 'hydralisk 0.0)
                     (hash-ref mix-zvp 'lurker 0.0)
                     (hash-ref mix-zvp 'baneling 0.0))
                  0.55)
              "w29-c8: ZvP comp-mix allocates >= 55% to Ravager/Hydralisk/Lurker/Baneling tech density")

  (define st-zvp-sim (make-macro-engine-state))
  (define z-bldgs
    (make-hasheq (list (cons 'lair 1) (cons 'hatchery 2) (cons 'extractor 5)
                       (cons 'spawning-pool 1) (cons 'roach-warren 1))))
  (define z-units
    (make-hasheq (list (cons 'drone 50) (cons 'queen 4) (cons 'roach 8) (cons 'overlord 14))))
  (define z-upgs (list 'metabolic-boost 'glial-reconstitution))
  (define z-min 480)
  (define z-gas 320)
  (define max-drones-under-parity 50)
  (for ([step-idx (in-range 22)])
    (define sup-used
      (+ (hash-ref z-units 'drone 0)
         (* 2 (hash-ref z-units 'queen 0))
         (inexact->exact (ceiling (* 0.5 (hash-ref z-units 'zergling 0))))
         (inexact->exact (ceiling (* 0.5 (hash-ref z-units 'baneling 0))))
         (* 2 (hash-ref z-units 'roach 0))
         (* 3 (hash-ref z-units 'ravager 0))
         (* 2 (hash-ref z-units 'hydralisk 0))
         (* 3 (hash-ref z-units 'lurker 0))))
    (define rdy-imm (for/hasheq ([(k v) (in-hash z-bldgs)]) (values k v)))
    (define units-imm (for/hasheq ([(k v) (in-hash z-units)]) (values k v)))
    (define open-imm
      (hasheq 'worker 35 'larva 5 'townhall-any 3
              'roach (hash-ref z-units 'roach 0)
              'zergling (hash-ref z-units 'zergling 0)
              'hydralisk (hash-ref z-units 'hydralisk 0)))
    (define step-in
      (mk-step-input #:frame (+ 10200 (* step-idx 96))
                     #:race 'Zerg #:enemy-race 'Protoss
                     #:minerals z-min #:gas z-gas
                     #:supply-used (min 194 sup-used) #:supply-cap 200 #:larva-count 5
                     #:mineral-harvesters 35 #:gas-harvesters 15
                     #:ready-bldgs rdy-imm #:units units-imm
                     #:researched-upgrades z-upgs
                     #:open-slots open-imm
                     #:owm owm-zvp-timing
                     #:anchors-xy anchors-zvp-timing))
    (define step-out (step-macro-engine! st-zvp-sim step-in))
    (define ally-v
      (+ (* 100 (hash-ref z-units 'roach 0))
         (* 200 (hash-ref z-units 'ravager 0))
         (* 150 (hash-ref z-units 'hydralisk 0))
         (* 300 (hash-ref z-units 'lurker 0))
         (* 75  (hash-ref z-units 'baneling 0))
         (* 25  (hash-ref z-units 'zergling 0))))
    (for ([o (in-list (macro-step-output-orders step-out))])
      (define sym (macro-order-sym o))
      (define cnt (macro-order-count o))
      (define nd (lookup-sc2-tech-node sym))
      (when nd
        (set! z-min (max 0 (- z-min (* cnt (sc2-tech-node-min-cost nd)))))
        (set! z-gas (max 0 (- z-gas (* cnt (sc2-tech-node-gas-cost nd))))))
      (case (macro-order-kind o)
        [(build expand)
         (hash-set! z-bldgs sym (+ (hash-ref z-bldgs sym 0) cnt))]
        [(morph-bldg)
         (hash-set! z-bldgs sym (+ (hash-ref z-bldgs sym 0) cnt))]
        [(train-batch morph-unit-batch)
         (cond
           [(eq? sym 'ravager)
            (hash-set! z-units 'roach (max 0 (- (hash-ref z-units 'roach 0) cnt)))
            (hash-set! z-units 'ravager (+ (hash-ref z-units 'ravager 0) cnt))]
           [(eq? sym 'lurker)
            (hash-set! z-units 'hydralisk (max 0 (- (hash-ref z-units 'hydralisk 0) cnt)))
            (hash-set! z-units 'lurker (+ (hash-ref z-units 'lurker 0) cnt))]
           [(eq? sym 'baneling)
            (hash-set! z-units 'zergling (max 0 (- (hash-ref z-units 'zergling 0) cnt)))
            (hash-set! z-units 'baneling (+ (hash-ref z-units 'baneling 0) cnt))]
           [(eq? sym 'zergling)
            (hash-set! z-units 'zergling (+ (hash-ref z-units 'zergling 0) (* 2 cnt)))]
           [else
            (hash-set! z-units sym (+ (hash-ref z-units sym 0) cnt))])]
        [(research)
         (unless (memq sym z-upgs)
           (set! z-upgs (cons sym z-upgs)))]))
    (when (< ally-v 1900)
      (set! max-drones-under-parity (max max-drones-under-parity (hash-ref z-units 'drone 0))))
    (set! z-min (min 1200 (+ z-min 250)))
    (set! z-gas (min 900 (+ z-gas 170))))

  (check-true (<= max-drones-under-parity 52)
              (format "w29-c9: Closed-loop ZvP holds Drones <= 52 while army value is below safety floor (max=~a)"
                      max-drones-under-parity))
  (check-true (and (>= (hash-ref z-bldgs 'baneling-nest 0) 1)
                   (>= (hash-ref z-bldgs 'hydralisk-den 0) 1)
                   (>= (hash-ref z-bldgs 'lurker-den 0) 1))
              "w29-c10: Closed-loop ZvP unlocks Baneling Nest + Hydralisk Den + Lurker Den on 3 bases")
  (check-true (>= (hash-ref z-units 'ravager 0) 1)
              "w29-c11: Closed-loop ZvP morphs Ravagers instead of stalling on pure Roaches")
  (check-true (>= (+ (hash-ref z-units 'hydralisk 0) (hash-ref z-units 'lurker 0)) 2)
              "w29-c12: Closed-loop ZvP produces Hydralisks and Lurkers")
  (check-true (>= (hash-ref z-units 'lurker 0) 1)
              "w29-c13: Closed-loop ZvP feeds Hydralisk parents and morphs Lurkers")
  (check-true (>= (hash-ref z-units 'baneling 0) 1)
              "w29-c14: Closed-loop ZvP feeds Zergling parents and morphs Banelings vs Chargelots"))

;; (w29-d) Post-Pressure / Disrupted 1-Base Graduation (`vc` Div-10 Fix across Terran, Zerg, Protoss):
;;   - When graduating from early pressure (`handoff-active?` on `< 2` ready bases, `home_enemy_val < 200`)
;;     against a 2-base defender, exits false `'defend-rush`, prioritizes Natural TownHall at `'T0-survival`
;;     BEFORE worker top-off can drain 300-400M, and recovers Vespene harvesting (`G* >= 3` instead of `0`)!
(let ()
  (define owm-2b-defender
    (mk-owm-summary #:frame 4928 #:enemy-race 'Protoss #:confirmed-bases 2
                    #:confirmed-geysers 3 #:happy-bases 2 #:est-workers 34
                    #:believed-army-sup 18 #:believed-army-val 1350 #:imminent-sup 12
                    #:prod-cnt 4
                    #:known-bldgs (hasheq 'nexus 2 'gateway 4 'cybernetics-core 1)
                    #:known-units (hasheq 'stalker 6 'zealot 2)))

  ;; 1. Terran 1-1-1 graduation at 220s (`r-bases = 1`, `410M` -- 1 SCV before CC would drop to `360M < 400M`!):
  (define t-grad-pb
    (bo-playbook 'tvp-w29-grad 'TvP 'Terran "111-grad" 'early-pressure "test"
                 '() (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep) '()
                 (bo-handoff-spec #t (hasheq 'marine 0.50 'siege-tank 0.30 'medivac 0.20)
                                  '(factory starport) '(stimpack) 20 180.0 2)
                 #f))
  (define out-t-grad
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 4928 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 410 #:gas 60 #:supply-used 31 #:supply-cap 47
                    #:mineral-harvesters 18 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 3 'refinery 2
                                          'barracks 1 'barracks-reactor 1
                                          'factory 1 'factory-techlab 1 'starport 1)
                    #:open-slots (hasheq 'worker 18 'townhall-any 1 'barracks-reactor 2
                                         'factory-techlab 1 'starport 1)
                    #:units (hasheq 'scv 21 'marine 6 'siege-tank 1)
                    #:owm owm-2b-defender
                    #:override-playbook t-grad-pb)))
  (define t-grad-ords (macro-step-output-orders out-t-grad))
  (define t-grad-gs (flow-stoichiometry-report-target-gas-workers (macro-step-output-flow-report out-t-grad)))
  (check-equal? (macro-step-output-posture out-t-grad) 'macro-expand
                "w29-d1: 1-base Terran graduating with 0 home enemy threat exits false defend-rush into macro-expand")
  (check-true (>= (macro-step-output-target-bases out-t-grad) 2)
              "w29-d2: Disrupted 1-base Terran graduation sets target-bases >= 2 immediately")
  (check-true (orders-have-sym? t-grad-ords 'command-center)
              "w29-d3: Natural Command Center commits at T0-survival BEFORE SCV top-off drains 410M below 400M")
  (check-true (>= t-grad-gs 3)
              (format "w29-d4: 1-base Terran graduation recovers Vespene stoichiometry G* >= 3 instead of G*=0 (got ~a)"
                      t-grad-gs))

  ;; 2. Zerg 12-Pool graduation at 195s (`r-bases = 1`, `320M` -- 1 Drone before Hatchery would drop to `270M < 300M`!):
  (define z-grad-pb
    (bo-playbook 'zvp-w29-grad 'ZvP 'Zerg "12p-grad" 'cheese "test"
                 '() (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep) '()
                 (bo-handoff-spec #t (hasheq 'zergling 0.50 'roach 0.50)
                                  '(roach-warren) '(metabolic-boost) 19 165.0 1)
                 (bo-cheese-meta 19 1 'none 0.0 0 '() (hasheq 'min-sec 85.0) 0 165.0 'ZvP-16-HATCH-ROACH-HYDRA)))
  (define st-z-grad (make-macro-engine-state))
  (set-macro-engine-state-active-playbook! st-z-grad z-grad-pb)
  (define out-z-grad
    (step-macro-engine!
     st-z-grad
     (mk-step-input #:frame 4368 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 320 #:gas 40 #:supply-used 24 #:supply-cap 36 #:larva-count 3
                    #:mineral-harvesters 17 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'hatchery 1 'spawning-pool 1 'roach-warren 1)
                    #:open-slots (hasheq 'worker 17 'larva 3 'townhall-any 1)
                    #:units (hasheq 'drone 17 'queen 1 'zergling 8 'overlord 3)
                    #:owm owm-2b-defender)))
  (define z-grad-ords (macro-step-output-orders out-z-grad))
  (check-equal? (macro-step-output-posture out-z-grad) 'macro-expand
                "w29-d5: Graduated Zerg early-pool with clear home perimeter transitions to macro-expand")
  (check-true (orders-have-sym? z-grad-ords 'hatchery)
              "w29-d6: Disrupted 1-base Zerg graduation commits Natural Hatchery at 320M before Drone morphs")

  ;; 3. Protoss Proxy graduation at 210s (`r-bases = 1`, `cybernetics-core = 1` ready, `420M`):
  (define p-grad-pb
    (bo-playbook 'pvt-w29-grad 'PvT 'Protoss "proxy-grad" 'early-pressure "test"
                 '() (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep) '()
                 (bo-handoff-spec #t (hasheq 'stalker 0.60 'immortal 0.40)
                                  '(robotics-facility) '(warp-gate-research) 20 175.0 3)
                 #f))
  (define out-p-grad
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 4704 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 420 #:gas 80 #:supply-used 28 #:supply-cap 39
                    #:mineral-harvesters 16 #:gas-harvesters 4
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 3 'assimilator 2 'gateway 3 'cybernetics-core 1)
                    #:open-slots (hasheq 'worker 16 'townhall-any 1 'gateway 3)
                    #:units (hasheq 'probe 20 'stalker 4)
                    #:owm (mk-owm-summary #:frame 4704 #:enemy-race 'Terran #:confirmed-bases 2
                                          #:confirmed-geysers 3 #:happy-bases 2 #:est-workers 32
                                          #:believed-army-sup 16 #:believed-army-val 1200 #:imminent-sup 10
                                          #:prod-cnt 3)
                    #:override-playbook p-grad-pb)))
  (check-equal? (macro-step-output-posture out-p-grad) 'macro-expand
                "w29-d7: 1-base Protoss graduation with ready Cybernetics Core transitions to macro-expand")
  (check-true (orders-have-sym? (macro-step-output-orders out-p-grad) 'nexus)
              "w29-d8: 1-base Protoss graduation commits Natural Nexus at 420M before Probe top-off"))

;; =============================================================================
;; Suite 14: Wave 30 Unified Marginal Net-Value, Vespene Stoichiometry & Spike Hold
;; =============================================================================
(printf "[14/14] Verifying Wave 30 Marginal Net-Value, Vespene Stoichiometry, Observer Coverage, TC Stim ROI, & Spike Hold...\n")

;; (w30-a) TvT vs 6-Rax Bio-Tank (`#5175427` 9-Fac/9-Starport & 52-tick BC deadlock fix):
;;   - `6` bases, `1,200M` mineral bank, `35G` Vespene, `0` enemy BCs (`2` Starports for Medivacs, `0` Fusion Core)
;;   - `0` Battlecruiser reservations (`w_fund(BC) << exp(-1.0)` & Bio-Tank clade grounding),
;;   - Vespene Stoichiometry caps `Factory <= 3` and `Starport <= 2` (NEVER 9 Starports!),
;;   - Surplus minerals flush into `Barracks` + `Marines` alongside `Siege Tanks` + `Medivacs`.
(let ()
  (define owm-tvt-biotank
    (mk-owm-summary #:frame 14500 #:enemy-race 'Terran #:confirmed-bases 4
                    #:confirmed-geysers 6 #:happy-bases 4 #:est-workers 64
                    #:unaccounted-min 600 #:unaccounted-gas 350
                    #:believed-army-sup 54 #:believed-army-val 3600 #:imminent-sup 26
                    #:prod-cnt 9
                    #:known-bldgs (hasheq 'barracks 6 'factory 2 'starport 2)
                    #:known-units (hasheq 'marine 28 'marauder 6 'siege-tank 4 'medivac 4)))
  (define st-tvt (make-macro-engine-state))
  (define sim-bldgs
    (make-hasheq '((orbital-command . 4) (planetary-fortress . 2) (supply-depot . 18)
                   (refinery . 9) (barracks . 3) (barracks-techlab . 1) (barracks-reactor . 2)
                   (factory . 2) (factory-techlab . 2) (starport . 1) (starport-reactor . 1)
                   (starport-techlab . 0) (fusion-core . 1) (engineering-bay . 2) (armory . 1))))
  (define sim-units
    (make-hasheq '((scv . 68) (marine . 20) (marauder . 4) (siege-tank . 3) (medivac . 2))))
  (define sim-upgs '(stimpack combat-shield concussive-shells
                     terran-infantry-weapons-1 terran-infantry-armor-1
                     terran-infantry-weapons-2 terran-infantry-armor-2
                     terran-infantry-weapons-3 terran-infantry-armor-3
                     terran-vehicle-weapons-1 terran-vehicle-and-ship-plating-1
                     terran-vehicle-weapons-2 terran-vehicle-and-ship-plating-2
                     terran-vehicle-weapons-3 terran-vehicle-and-ship-plating-3
                     infernal-pre-igniter drilling-claws))

  ;; Step 1 at exact `1,200M / 35G` bank: zero BC reservations, Marines flush open Barracks!
  (define inp-step0
    (mk-step-input #:frame 14500 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 1200 #:gas 35 #:supply-used 118 #:supply-cap 186
                   #:mineral-harvesters 56 #:gas-harvesters 12
                   #:ready-bldgs (for/hasheq ([(k v) (in-hash sim-bldgs)]) (values k v))
                   #:open-slots (hasheq 'worker 56 'townhall-any 6
                                        'barracks 7 'barracks-techlab 1 'barracks-reactor 6
                                        'factory 2 'factory-techlab 2
                                        'starport 2 'starport-reactor 2)
                   #:units (for/hasheq ([(k v) (in-hash sim-units)]) (values k v))
                   #:researched-upgrades sim-upgs
                   #:owm owm-tvt-biotank))
  (define dist-bt (build-believed-enemy-distribution inp-step0))
  (check-true (< (hash-ref dist-bt 'battlecruiser 0.0) 0.1)
              "w30-a1: 6-Rax + 2-Starport without Fusion Core seeds Bio-Tank belief (0 hallucinated BCs)")
  (define out-bt0 (step-macro-engine! st-tvt inp-step0))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-bt0) 'battlecruiser)
               "w30-a2: Funding-wait discount eliminates 300G Battlecruiser reservation at 35G")
  (check-true (orders-have-sym? (macro-step-output-orders out-bt0) 'marine)
              "w30-a3: 1,200M / 35G state flushes minerals into Marines immediately instead of freezing")

  ;; Closed-loop 14-step tight-gas / high-mineral rollout: Factory <= 3, Starport <= 2, Barracks scales & produces Bio-Tank!
  (define loop-min 1200)
  (define loop-gas 35)
  (for ([step-i (in-range 14)])
    (define n-rax (hash-ref sim-bldgs 'barracks 0))
    (define n-rax-tl (hash-ref sim-bldgs 'barracks-techlab 0))
    (define n-rax-rx (hash-ref sim-bldgs 'barracks-reactor 0))
    (define n-fac (hash-ref sim-bldgs 'factory 0))
    (define n-fac-tl (hash-ref sim-bldgs 'factory-techlab 0))
    (define n-sp (hash-ref sim-bldgs 'starport 0))
    (define n-sp-rx (hash-ref sim-bldgs 'starport-reactor 0))
    (define n-sp-tl (hash-ref sim-bldgs 'starport-techlab 0))
    (define n-cc-bare (hash-ref sim-bldgs 'command-center 0))
    (define out-i
      (step-macro-engine!
       st-tvt
       (mk-step-input #:frame (+ 14500 (* 44 step-i)) #:race 'Terran #:enemy-race 'Terran
                      #:minerals loop-min #:gas loop-gas #:supply-used 124 #:supply-cap 194
                      #:mineral-harvesters 56 #:gas-harvesters 12
                      #:ready-bldgs (for/hasheq ([(k v) (in-hash sim-bldgs)]) (values k v))
                      #:open-slots (hasheq 'worker 56 'townhall-any (+ 6 n-cc-bare)
                                           'townhall-bare n-cc-bare
                                           'armory 0 'engineering-bay 0 'fusion-core 0
                                           'barracks (+ n-rax n-rax-rx)
                                           'barracks-techlab n-rax-tl
                                           'barracks-reactor (* 2 n-rax-rx)
                                           'barracks-bare (max 0 (- n-rax (+ n-rax-tl n-rax-rx)))
                                           'factory n-fac 'factory-techlab n-fac-tl
                                           'factory-techlab-research n-fac-tl
                                           'factory-bare (max 0 (- n-fac n-fac-tl))
                                           'starport (+ n-sp n-sp-rx)
                                           'starport-reactor (* 2 n-sp-rx)
                                           'starport-techlab n-sp-tl
                                           'starport-bare (max 0 (- n-sp (+ n-sp-rx n-sp-tl))))
                      #:units (for/hasheq ([(k v) (in-hash sim-units)]) (values k v))
                      #:researched-upgrades sim-upgs
                      #:owm owm-tvt-biotank)))
    (check-false (reservations-have-sym? (macro-step-output-reservations out-i) 'battlecruiser)
                 "w30-a4: Zero Battlecruiser reservations across tight-Vespene Bio-Tank rollout")
    (for ([o (in-list (macro-step-output-orders out-i))])
      (define os (macro-order-sym o))
      (define oc (macro-order-count o))
      (define nd (lookup-sc2-tech-node os))
      (when nd
        (set! loop-min (max 0 (- loop-min (* oc (sc2-tech-node-min-cost nd)))))
        (set! loop-gas (max 0 (- loop-gas (* oc (sc2-tech-node-gas-cost nd))))))
      (case (macro-order-kind o)
        [(build expand addon) (hash-set! sim-bldgs os (+ (hash-ref sim-bldgs os 0) oc))]
        [(morph-bldg)
         (when (and (memq os '(orbital-command planetary-fortress))
                    (> (hash-ref sim-bldgs 'command-center 0) 0))
           (hash-set! sim-bldgs 'command-center (sub1 (hash-ref sim-bldgs 'command-center 0)))
           (hash-set! sim-bldgs os (add1 (hash-ref sim-bldgs os 0))))]
        [(train-batch morph-unit-batch) (hash-set! sim-units os (+ (hash-ref sim-units os 0) oc))]
        [(research)
         (unless (memq os sim-upgs)
           (set! sim-upgs (cons os sim-upgs)))]
        [else (void)]))
    ;; High mineral inflow (+440M) with tight Vespene (+135G, capped <= 155G so BC 300G never banks)
    (set! loop-min (min 1600 (+ loop-min 440)))
    (set! loop-gas (min 155 (+ loop-gas 135))))
  (check-true (<= (hash-ref sim-bldgs 'factory 0) 3)
              (format "w30-a5: Vespene stoichiometry caps Factories <= 3 on tight gas (got ~a)"
                      (hash-ref sim-bldgs 'factory 0)))
  (check-true (<= (hash-ref sim-bldgs 'starport 0) 2)
              (format "w30-a6: Vespene stoichiometry caps Starports <= 2 on tight gas (got ~a)"
                      (hash-ref sim-bldgs 'starport 0)))
  (check-true (>= (hash-ref sim-bldgs 'barracks 0) 5)
              (format "w30-a7: Surplus 1,200M mineral bank flushes into >= 5 Barracks from 3-Rax start (got ~a)"
                      (hash-ref sim-bldgs 'barracks 0)))
  (check-true (and (> (hash-ref sim-units 'marine 0) 28)
                   (> (hash-ref sim-units 'siege-tank 0) 3)
                   (>= (hash-ref sim-units 'medivac 0) 2))
              "w30-a8: Tight-gas rollout produces Marines + Siege Tanks + Medivacs continuously"))

;; (w30-b) PvT vs Stim Bio (`#5175397` 0-Colossus/0-HT/4-Robo fix):
;;   - `RoboticsBay` ready, `0` Colossi, `62` Probes -> trains `Colossus` (and `High Templar` when `TemplarArchive` ready)
;;     BEFORE queuing Robo #3/#4 or siphoning gas into a 2nd T3 branch / ETL!
(let ()
  (define owm-stim-bio
    (mk-owm-summary #:frame 9800 #:enemy-race 'Terran #:confirmed-bases 3
                    #:confirmed-geysers 5 #:happy-bases 3 #:est-workers 56
                    #:believed-army-sup 42 #:believed-army-val 2600 #:imminent-sup 20
                    #:known-bldgs (hasheq 'barracks 5 'factory 1 'starport 1)
                    #:known-units (hasheq 'marine 22 'marauder 6 'medivac 3)))
  (define out-pvt-col
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 9800 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 560 #:gas 220 #:supply-used 98 #:supply-cap 134
                    #:mineral-harvesters 50 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 11 'assimilator 6
                                          'warp-gate 6 'cybernetics-core 1 'twilight-council 1
                                          'robotics-facility 2 'robotics-bay 1 'forge 1)
                    #:open-slots (hasheq 'worker 50 'townhall-any 3 'warp-gate 6 'gateway 6
                                         'robotics-facility 2 'robotics-bay 1 'forge 1)
                    #:units (hasheq 'probe 62 'observer 1 'zealot 8 'stalker 8 'immortal 1)
                    #:researched-upgrades '(warp-gate-research charge blink protoss-ground-weapons-1)
                    #:owm owm-stim-bio)))
  (define pvt-ords (macro-step-output-orders out-pvt-col))
  (check-true (orders-have-sym? pvt-ords 'colossus)
              "w30-b1: First-splash synergy trains Colossus #1 immediately when Robotics Bay is ready")
  (check-false (orders-have-sym? pvt-ords 'robotics-facility)
               "w30-b2: Infra scaler defers Robo #3/#4 behind Colossus #1 and Vespene stoichiometry")
  (check-false (orders-have-sym? pvt-ords 'templar-archive)
               "w30-b3: Holds 200G Templar Archive until ready Robotics Bay produces Splash #1")

  ;; Even when minerals dip to `260M` (so Probe training drops avail-min to `210M < 300M`), reserves Colossus #1
  ;; at `'T1-core` (`step6-min-headroom`) so Stalkers NEVER Zeno-drain its `210G`!
  (define out-pvt-col-res
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 9820 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 260 #:gas 210 #:supply-used 98 #:supply-cap 134
                    #:mineral-harvesters 50 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 11 'assimilator 6
                                          'warp-gate 6 'cybernetics-core 1 'twilight-council 1
                                          'robotics-facility 2 'robotics-bay 1 'forge 1)
                    #:open-slots (hasheq 'worker 50 'townhall-any 3 'warp-gate 6 'gateway 6
                                         'robotics-facility 2 'robotics-bay 1 'forge 1)
                    #:units (hasheq 'probe 62 'observer 1 'zealot 8 'stalker 8 'immortal 1)
                    #:researched-upgrades '(warp-gate-research charge blink protoss-ground-weapons-1)
                    #:owm owm-stim-bio)))
  (check-true (reservations-have-sym? (macro-step-output-reservations out-pvt-col-res) 'colossus)
              "w30-b3b: Reserves 300M/200G Colossus #1 at 210G so Stalkers never steal its gas")

  ;; Also verify Templar Archive branch (`0` HT / `0` Archon at `200G`): clamps morph-parent batch to 1 affordable High Templar!
  (define ht-pb
    (bo-playbook 'pvt-ht-archon 'PvT 'Protoss "HT Archon" 'macro-3base "test"
                 '() (bo-energy-hints '() #t 'immediate 0.0 'inject-first-then-creep) '()
                 (bo-handoff-spec #t (hasheq 'zealot 0.40 'archon 0.40 'stalker 0.20)
                                  '(twilight-council templar-archive)
                                  '(warp-gate-research charge psi-storm) 66 0.0 5)
                 #f))
  (define out-pvt-ht
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 9800 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 350 #:gas 175 #:supply-used 94 #:supply-cap 130
                    #:mineral-harvesters 50 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'assimilator 5
                                          'warp-gate 6 'cybernetics-core 1
                                          'twilight-council 1 'templar-archive 1)
                    #:open-slots (hasheq 'worker 50 'townhall-any 3 'warp-gate 6 'gateway 6 'templar-archive 1)
                    #:units (hasheq 'probe 62 'observer 1 'zealot 10 'stalker 6)
                    #:researched-upgrades '(warp-gate-research charge psi-storm)
                    #:owm owm-stim-bio
                    #:override-playbook ht-pb)))
  (check-true (orders-have-sym? (macro-step-output-orders out-pvt-ht) 'high-templar)
              "w30-b4: Archon morph-parent feed clamps batch to affordable 1 High Templar at 175G")
  (check-false (reservations-have-sym? (macro-step-output-reservations out-pvt-ht) 'archon)
               "w30-b5: Never places 0M/0G ghost reservation on Archon"))

;; (w30-c) Diminishing Marginal Observer & Warp Prism Coverage (`#5175580` 12-Observer / 0-WP fix, ZERO integer caps!):
;;   - `1`-front low-cloak state stops at `1..2` Observers in favor of Colossi/Immortals + Warp Prism;
;;   - `4`-front high-cloak Ghost/Mine/DT split-map state with abundant gas/Robos scales naturally to `4+` Observers!
(let ()
  (define owm-1front-lowcloak
    (mk-owm-summary #:frame 9600 #:enemy-race 'Terran #:confirmed-bases 2
                    #:believed-army-sup 34 #:believed-army-val 2200
                    #:known-bldgs (hasheq 'barracks 4 'factory 1 'starport 1)
                    #:known-units (hasheq 'marine 16 'marauder 6 'siege-tank 2 'medivac 2)))
  (define inp-1front
    (mk-step-input #:frame 9600 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 960 #:gas 110 #:supply-used 96 #:supply-cap 134
                   #:mineral-harvesters 48 #:gas-harvesters 10
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 11 'assimilator 6 'forge 2
                                         'warp-gate 6 'cybernetics-core 1 'twilight-council 1
                                         'robotics-facility 2 'robotics-bay 1)
                   #:open-slots (hasheq 'worker 48 'townhall-any 3 'warp-gate 2 'gateway 2 'robotics-facility 2 'forge 0)
                   #:units (hasheq 'probe 58 'observer 1 'zealot 8 'stalker 8 'immortal 2 'colossus 1 'warp-prism 0)
                   #:researched-upgrades '(warp-gate-research charge blink extended-thermal-lance)
                   #:owm owm-1front-lowcloak))
  (check-true (< (compute-marginal-detector-net-value inp-1front #:n-det 1) 0.0)
              "w30-c1: 1-front low-cloak state has negative marginal NetValue for 2nd Observer")
  (define out-1front (step-macro-engine! (make-macro-engine-state) inp-1front))
  (define ords-1f (macro-step-output-orders out-1front))
  (check-false (orders-have-sym? ords-1f 'observer)
               "w30-c2: 1-front low-cloak state does NOT train a 2nd Observer")
  (check-true (or (orders-have-sym? ords-1f 'immortal)
                  (orders-have-sym? ords-1f 'warp-prism))
              "w30-c3: Open Robo trains Immortal + Warp Prism instead of redundant Observers")

  ;; 4-front split-map Ghost / Widow Mine / DT high-cloak state on 5 bases with abundant gas & 4 Robos:
  (define split-ally-units
    (list (mk-fp-unit 101 'stalker 30.0 34.0)
          (mk-fp-unit 102 'immortal 31.0 35.0)
          (mk-fp-unit 103 'colossus 72.0 38.0)
          (mk-fp-unit 104 'stalker 73.0 39.0)
          (mk-fp-unit 105 'zealot 38.0 88.0)
          (mk-fp-unit 106 'archon 96.0 92.0)))
  (define split-ally-bldgs
    (list (mk-fp-unit 201 'nexus 32.0 32.0)
          (mk-fp-unit 202 'nexus 56.0 32.0)
          (mk-fp-unit 203 'nexus 80.0 36.0)
          (mk-fp-unit 204 'nexus 36.0 84.0)
          (mk-fp-unit 205 'nexus 94.0 88.0)))
  (define stealth-enemies
    (list (mk-fp-unit 901 'ghost 78.0 48.0 #:cloak 1)
          (mk-fp-unit 902 'widow-mine-burrowed 44.0 86.0 #:burrowed? #t)
          (mk-fp-unit 903 'dark-templar 98.0 90.0 #:cloak 1)))
  (define fp-4front
    (build-frame-perception 16000 split-ally-units split-ally-bldgs stealth-enemies '()
                            #:race 'Protoss #:minerals 1100 #:vespene 900 #:supply-used 156 #:supply-cap 200))
  (define owm-4front-stealth
    (mk-owm-summary #:frame 16000 #:enemy-race 'Terran #:confirmed-bases 4 #:req-det? #t
                    #:believed-army-sup 64 #:believed-army-val 4200
                    #:known-bldgs (hasheq 'ghost-academy 1 'starport-techlab 2)
                    #:known-units (hasheq 'ghost 5 'widow-mine-burrowed 6 'banshee 3 'marauder 8)))
  (define st-4f (make-macro-engine-state))
  (define obs-cnt-4f 2)
  (for ([k (in-range 3)])
    (define inp-4f
      (mk-step-input #:frame (+ 16000 (* 60 k)) #:race 'Protoss #:enemy-race 'Terran
                     #:minerals 1100 #:gas 900 #:supply-used 156 #:supply-cap 200
                     #:mineral-harvesters 56 #:gas-harvesters 20
                     #:ready-bldgs (hasheq 'nexus 5 'pylon 18 'assimilator 8 'warp-gate 10
                                           'cybernetics-core 1 'robotics-facility 4 'robotics-bay 1)
                     #:open-slots (hasheq 'worker 56 'townhall-any 5 'warp-gate 10 'gateway 10 'robotics-facility 4)
                     #:units (hasheq 'probe 74 'observer obs-cnt-4f 'stalker 14 'immortal 4 'colossus 3 'archon 3)
                     #:researched-upgrades '(warp-gate-research charge blink extended-thermal-lance)
                     #:perception fp-4front
                     #:owm owm-4front-stealth))
    (when (= k 0)
      (check-true (>= (compute-active-spatial-fronts inp-4f) 3.5)
                  "w30-c4: Split-map 4-prong army + 5 bases + heavy stealth yields >= 3.5 active fronts")
      (check-true (> (compute-marginal-detector-net-value inp-4f #:n-det 2) 0.0)
                  "w30-c5: 4-front active-cloak state has positive marginal NetValue for 3rd Observer")
      (check-true (> (compute-marginal-detector-net-value inp-4f #:n-det 4) 0.0)
                  "w41-c5a: 5-base heavy-stealth state has positive marginal NetValue up to 5th Observer")
      (check-true (< (compute-marginal-detector-net-value inp-4f #:n-det 5) 0.0)
                  "w41-c5b: 5-base dynamic active-cloak Observer cap rejects 6th+ Observer to prevent Robo noncombat waste"))
    (define out-4f (step-macro-engine! st-4f inp-4f))
    (set! obs-cnt-4f (+ obs-cnt-4f (orders-count-for-sym (macro-step-output-orders out-4f) 'observer))))
  (check-equal? obs-cnt-4f 5
                "w41-c6: 5-base active-cloak stealth state scales dynamically to 5 Observers and caps cleanly at <= 5"))

;; (w30-d) TC Post-Reaper/Banshee Graduation with `18` Marines (`#5174561` missing Stim/Shield fix):
;;   - `Stimpack` and `Combat Shield` achieve top affected-mass ROI and get researched immediately!
(let ()
  (define owm-tvz-mid
    (mk-owm-summary #:frame 6400 #:enemy-race 'Zerg #:confirmed-bases 3
                    #:believed-army-sup 28 #:believed-army-val 1800 #:imminent-sup 10
                    #:known-units (hasheq 'zergling 20 'roach 6 'queen 3)))
  (define tc-grad-pb
    (bo-playbook 'tvz-reaper-banshee-grad 'TvZ 'Terran "Reaper Banshee Grad" 'cheese "test"
                 '() (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep) '()
                 (bo-handoff-spec #t (hasheq 'marine 0.45 'siege-tank 0.30 'medivac 0.15 'hellion 0.10)
                                  '(factory starport) '() 44 210.0 3)
                 (bo-cheese-meta 28 2 'none 0.0 0 '() (hasheq 'min-sec 150.0) 0 210.0 'TvZ-REAPER-FE-3CC-BIO-MINE)))

  ;; 1) Reactor-locked 1-Rax post-graduation (`barracks = 1, barracks-reactor = 1, barracks-techlab = 0`, `28` SCVs < 34):
  ;;    promotes 2nd `barracks` to unlock `barracks-techlab`!
  (define inp-rx-locked
    (mk-step-input #:frame 6400 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 300 #:gas 150 #:supply-used 54 #:supply-cap 78
                   #:mineral-harvesters 22 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 6 'refinery 2
                                         'barracks 1 'barracks-reactor 1
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-techlab 1)
                   #:open-slots (hasheq 'worker 22 'townhall-any 2 'barracks 2 'barracks-reactor 2
                                        'factory 1 'factory-techlab 1 'starport 1 'starport-techlab 1)
                   #:units (hasheq 'scv 28 'marine 18 'hellion 4 'banshee 2)
                   #:owm owm-tvz-mid
                   #:override-playbook tc-grad-pb))
  (define upg-scores-tc
    (score-candidate-upgrades inp-rx-locked (hasheq 'marine 0.45 'siege-tank 0.30 'medivac 0.15 'hellion 0.10)
                              #:m-rate-sec 22.0 #:g-rate-sec 5.6))
  (check-true (> (hash-ref upg-scores-tc 'stimpack -999.0)
                 (hash-ref upg-scores-tc 'combat-shield -999.0))
              "w30-d1: Affected-mass ROI ranks Stimpack strictly above Combat Shield with 18 Marines")
  (check-true (> (hash-ref upg-scores-tc 'combat-shield -999.0) 0.0)
              "w30-d2: Combat Shield has positive affected-mass ROI on 18 standing Marines")
  (define out-rx-locked (step-macro-engine! (make-macro-engine-state) inp-rx-locked))
  (check-true (orders-have-sym? (macro-step-output-orders out-rx-locked) 'barracks)
              "w30-d3: Reactor-locked 1-Rax at 28w promotes 2nd Barracks to unlock Stimpack TechLab")

  ;; 2) With `barracks-techlab` ready (`30` SCVs < 34, `18` Marines): researches `stimpack` immediately, then `combat-shield`!
  (define inp-stim-ready
    (mk-step-input #:frame 6900 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 280 #:gas 160 #:supply-used 58 #:supply-cap 86
                   #:mineral-harvesters 24 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 6 'refinery 2
                                         'barracks 2 'barracks-reactor 1 'barracks-techlab 1
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-techlab 1)
                   #:open-slots (hasheq 'worker 24 'townhall-any 2 'barracks 3 'barracks-reactor 2
                                        'barracks-techlab 1 'barracks-techlab-research 1
                                        'factory 1 'factory-techlab 1 'starport 1 'starport-techlab 1)
                   #:units (hasheq 'scv 30 'marine 18 'siege-tank 1 'banshee 2)
                   #:owm owm-tvz-mid
                   #:override-playbook tc-grad-pb))
  (define out-stim (step-macro-engine! (make-macro-engine-state) inp-stim-ready))
  (check-true (orders-have-sym? (macro-step-output-orders out-stim) 'stimpack)
              "w30-d4: TC post-graduation with 18 Marines researches Stimpack immediately even at 30 SCVs")

  (define inp-shield-ready
    (mk-step-input #:frame 8900 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 280 #:gas 160 #:supply-used 62 #:supply-cap 94
                   #:mineral-harvesters 24 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 7 'refinery 2
                                         'barracks 2 'barracks-reactor 1 'barracks-techlab 1
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-techlab 1)
                   #:open-slots (hasheq 'worker 24 'townhall-any 2 'barracks 3 'barracks-reactor 2
                                        'barracks-techlab 1 'barracks-techlab-research 1
                                        'factory 1 'factory-techlab 1 'starport 1 'starport-techlab 1)
                   #:units (hasheq 'scv 30 'marine 18 'siege-tank 2 'banshee 2)
                   #:researched-upgrades '(stimpack)
                   #:owm owm-tvz-mid
                   #:override-playbook tc-grad-pb))
  (define out-shield (step-macro-engine! (make-macro-engine-state) inp-shield-ready))
  (check-true (orders-have-sym? (macro-step-output-orders out-shield) 'combat-shield)
              "w30-d5: Immediately follows Stimpack with Combat Shield on 18 Marines"))

;; (w30-e) Macro Pre-Spike Derivative Hold (`worker-and-expand-governor.rkt`):
;;   - `Stimpack` at `88%` (`ETA = 10s <= 18s`, `0` home threat) holds posture at `'macro-expand`,
;;     then transitions cleanly to `'counter-timing` once `Stimpack` hits `100%`!
(let ()
  (define owm-pushable
    (mk-owm-summary #:frame 7600 #:enemy-race 'Zerg #:confirmed-bases 3
                    #:believed-army-sup 20 #:believed-army-val 1200 #:imminent-sup 6
                    #:known-units (hasheq 'roach 6 'zergling 8)))
  (define inp-88pct
    (mk-step-input #:frame 7600 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 300 #:gas 150 #:supply-used 92 #:supply-cap 118
                   #:mineral-harvesters 38 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'orbital-command 2 'command-center 1 'supply-depot 9 'refinery 3
                                         'barracks 5 'barracks-techlab 1 'barracks-reactor 4
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1)
                   #:units (hasheq 'scv 46 'marine 28 'marauder 4 'siege-tank 2 'medivac 2)
                   #:pending-upgrades '(stimpack)
                   #:in-progress-etas-sec (hasheq 'stimpack 10.0)
                   #:owm owm-pushable))
  (check-equal? (compute-imminent-power-spike-eta-sec inp-88pct) 10.0
                "w30-e1: Stimpack at 88% (ETA=10s) reports exact 10.0s imminent spike ETA")
  (define out-hold (step-macro-engine! (make-macro-engine-state) inp-88pct))
  (check-equal? (macro-step-output-posture out-hold) 'macro-expand
                "w30-e2: Pre-spike hold suppresses premature counter-timing push while Stimpack is 10s away")

  (define inp-100pct
    (mk-step-input #:frame 7824 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 300 #:gas 150 #:supply-used 92 #:supply-cap 118
                   #:mineral-harvesters 38 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'orbital-command 2 'command-center 1 'supply-depot 9 'refinery 3
                                         'barracks 5 'barracks-techlab 1 'barracks-reactor 4
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1)
                   #:units (hasheq 'scv 46 'marine 28 'marauder 4 'siege-tank 2 'medivac 2)
                   #:researched-upgrades '(stimpack)
                   #:owm owm-pushable))
  (check-false (compute-imminent-power-spike-eta-sec inp-100pct)
               "w30-e3: Completed Stimpack clears imminent pre-spike hold ETA")
  (define out-commit (step-macro-engine! (make-macro-engine-state) inp-100pct))
  (check-equal? (macro-step-output-posture out-commit) 'counter-timing
                "w30-e4: Completed Stimpack with 1.35x+ army lead releases counter-timing push immediately"))

;; (w30-f) Bilateral Attrition Macro Laws (`#347`):
;;   1) Economic Lead Consolidation (`enemy-workers-killed - own-workers-lost >= 6`, `net-resources-lost-diff > 500`):
;;      suppresses premature marginal `'counter-timing` push while boosting safe expansion + upgrades/tech!
;;   2) Rolling Attrition Circuit-Breaker, Equalizer Pivot & Worker Replacement:
;;      when bleeding `>= 750` in rolling 60s at `< 0.55x` trade ratio without home breach, halts `'counter-timing`,
;;      boosts force-multiplier splash/counter-tech (`colossus`/`siege-tank`/`lurker`/`viper`), and prioritizes
;;      worker replacement when `own-workers-lost >= 6`!
(let ()
  ;; 1) Economic Lead Consolidation: killed 11 enemy workers vs 2 own lost (+9 net), +950 net resources lost,
  ;;    army at 1.25x parity (30 sup vs 24 enemy sup -> would normally enter counter-timing on workers-killed >= 8!)
  (define owm-econ-lead
    (mk-owm-summary #:frame 7400 #:enemy-race 'Terran #:confirmed-bases 3 #:workers-killed 11
                    #:believed-army-sup 24 #:believed-army-val 1700 #:imminent-sup 8
                    #:known-bldgs (hasheq 'barracks 4 'factory 1 'starport 1)
                    #:known-units (hasheq 'marine 14 'marauder 4 'siege-tank 2)))
  (define inp-econ-lead
    (mk-step-input #:frame 7400 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 520 #:gas 180 #:supply-used 76 #:supply-cap 110
                   #:mineral-harvesters 36 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 9 'assimilator 4
                                         'warp-gate 5 'cybernetics-core 1 'robotics-facility 1 'forge 1)
                   #:open-slots (hasheq 'worker 36 'townhall-any 3 'warp-gate 5 'gateway 5
                                        'robotics-facility 1 'forge 1 'forge-research 1)
                   #:units (hasheq 'probe 44 'zealot 6 'stalker 8 'immortal 1)
                   #:researched-upgrades '(warp-gate-research)
                   #:owm owm-econ-lead
                   #:anchors-xy (hasheq 'bilateral-attrition
                                        (hasheq 'own-workers-lost 2
                                                'enemy-workers-killed 11
                                                'own-total-resources-lost 350.0
                                                'enemy-total-resources-lost 1300.0
                                                'net-workers-killed-diff 9
                                                'net-resources-lost-diff 950.0
                                                'rolling-60s-trade-ratio 2.4))))
  (define bilat-lead (extract-bilateral-attrition inp-econ-lead))
  (check-equal? (hash-ref bilat-lead 'net-workers-killed-diff) 9
                "w30-f1: extract-bilateral-attrition computes exact net-workers-killed-diff (+9)")
  (define out-econ-lead (step-macro-engine! (make-macro-engine-state) inp-econ-lead))
  (check-equal? (macro-step-output-posture out-econ-lead) 'macro-expand
                "w30-f2: Economic Lead Consolidation holds macro-expand instead of coinflipping 1.25x dive")
  (check-true (>= (macro-step-output-target-bases out-econ-lead) 4)
              "w30-f3: Economic Lead Consolidation unlocks safe 4th-base expansion ahead of crippled opponent")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-econ-lead) 'nexus)
                  (orders-have-sym? (macro-step-output-orders out-econ-lead) 'protoss-ground-weapons-1)
                  (orders-have-sym? (macro-step-output-orders out-econ-lead) 'robotics-bay))
              "w30-f4: Economic Lead Consolidation invests bank into expansion, +1 upgrade, or splash tech")

  ;; 2) Rolling Attrition Circuit-Breaker + Equalizer Splash Pivot (`own-recent-60s-lost-val = 1150`, `ratio = 0.25`)
  (define e-dist-pvt (hasheq 'marine 18.0 'marauder 6.0 'medivac 2.0))
  (define inp-no-bleed
    (mk-step-input #:frame 8600 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 420 #:gas 240 #:supply-used 88 #:supply-cap 120
                   #:mineral-harvesters 36 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'assimilator 4
                                         'warp-gate 5 'cybernetics-core 1 'robotics-facility 1 'robotics-bay 1)
                   #:units (hasheq 'probe 44 'stalker 10 'zealot 6)
                   #:researched-upgrades '(warp-gate-research)))
  (define inp-bleed
    (mk-step-input #:frame 8600 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 420 #:gas 240 #:supply-used 88 #:supply-cap 120
                   #:mineral-harvesters 36 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'assimilator 4
                                         'warp-gate 5 'cybernetics-core 1 'robotics-facility 1 'robotics-bay 1)
                   #:units (hasheq 'probe 44 'stalker 10 'zealot 6)
                   #:researched-upgrades '(warp-gate-research)
                   #:anchors-xy (hasheq 'bilateral-attrition
                                        (hasheq 'own-workers-lost 3
                                                'enemy-workers-killed 1
                                                'own-recent-60s-lost-val 1150.0
                                                'enemy-recent-60s-killed-val 250.0
                                                'rolling-60s-trade-ratio 0.25))))
  (define sc-base (score-candidate-combat-units inp-no-bleed e-dist-pvt #:m-rate-sec 34.0 #:g-rate-sec 7.5))
  (define sc-bleed (score-candidate-combat-units inp-bleed e-dist-pvt #:m-rate-sec 34.0 #:g-rate-sec 7.5))
  (check-true (> (hash-ref sc-bleed 'colossus -999.0)
                 (hash-ref sc-base 'colossus -999.0))
              "w30-f5: Rolling 60s heavy bleed boosts equalizer splash score (Colossus)")
  (check-true (> (hash-ref sc-bleed 'high-templar -999.0)
                 (hash-ref sc-base 'high-templar -999.0))
              "w30-f6: Rolling 60s heavy bleed boosts equalizer caster score (High Templar)")

  ;; Verify circuit-breaker suppresses counter-timing even with 1.40x supply lead while bleeding at 0.25x,
  ;; AND Zerg worker replacement boosts Drone recovery after losing 9 Drones while home is safe!
  (define owm-zerg-bleed
    (mk-owm-summary #:frame 7200 #:enemy-race 'Protoss #:confirmed-bases 2
                    #:believed-army-sup 26 #:believed-army-val 1800 #:imminent-sup 6
                    #:known-units (hasheq 'stalker 8 'zealot 6)))
  (define inp-zerg-bleed
    (mk-step-input #:frame 7200 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 350 #:gas 150 #:supply-used 68 #:supply-cap 92
                   #:mineral-harvesters 22 #:gas-harvesters 6 #:larva-count 5
                   #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                         'hydralisk-den 1 'extractor 2)
                   #:open-slots (hasheq 'worker 22 'townhall-any 3 'larva 5)
                   #:units (hasheq 'drone 28 'queen 3 'roach 10 'hydralisk 8)
                   #:researched-upgrades '(zergling-movementspeed glial-reconstitution)
                   #:owm owm-zerg-bleed
                   #:anchors-xy (hasheq 'bilateral-attrition
                                        (hasheq 'own-workers-lost 9
                                                'enemy-workers-killed 1
                                                'own-recent-60s-lost-val 1050.0
                                                'enemy-recent-60s-killed-val 200.0
                                                'rolling-60s-trade-ratio 0.23))))
  (define out-zerg-bleed (step-macro-engine! (make-macro-engine-state) inp-zerg-bleed))
  (check-equal? (macro-step-output-posture out-zerg-bleed) 'macro-expand
                "w30-f7: Rolling Attrition Circuit-Breaker suppresses counter-timing push during 0.23x bleed")
  (check-true (>= (orders-count-for-sym (macro-step-output-orders out-zerg-bleed) 'drone) 3)
              "w30-f8: Losing 9 Drones while home is safe boosts Zerg Drone replacement (>= 3 of 5 Larvae)"))

;; =============================================================================
;; Suite 15: Wave 32 Upgrade Escrow, Dual Bays, Anti-Capital-Air, W* Floor & Outer Anchors
;; =============================================================================

(printf "[15/15] Verifying Wave 32 +1->+2->+3 Escrow, Dual Bays, Anti-Tempest Spire/FleetBeacon, W* Floor & Outer Anchors...\n")

;; (b) +1 -> +2 -> +3 upgrade reservation under < 80G combat gas drain + Terran EBay #2 alongside Bio-Tank
;;     + proactive Armory #1 / TwilightCouncil at >= 55% +1 progress
(let ()
  ;; 1) Mature 3-base Zerg under outer defend-rush pressure at 65G (< 80G!) reserves +2 upgrade at T1-core
  ;;    instead of failing a Zeno avail-gas >= 100 gate and draining gas into Roaches!
  (define owm-standoff
    (mk-owm-summary #:frame 11200 #:enemy-race 'Terran #:confirmed-bases 3
                    #:believed-army-sup 42 #:believed-army-val 3000 #:imminent-sup 28
                    #:known-units (hasheq 'marine 20 'siege-tank 4 'medivac 2)))
  (define inp-upg-escrow-lowg
    (mk-step-input #:frame 11200 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 320 #:gas 65 #:supply-used 118 #:supply-cap 148 #:larva-count 6
                   #:mineral-harvesters 44 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'roach-warren 1
                                         'baneling-nest 1 'hydralisk-den 1 'lurker-den 1
                                         'infestation-pit 1 'evolution-chamber 2 'extractor 6)
                   #:open-slots (hasheq 'worker 44 'townhall-any 4 'larva 6
                                        'evolution-chamber 2 'evolution-chamber-research 2)
                   #:units (hasheq 'drone 56 'queen 4 'zergling 8 'roach 12 'hydralisk 10 'ravager 3 'lurker 2)
                   #:researched-upgrades '(metabolic-boost zerg-missile-weapons-1 zerg-ground-armor-1
                                           grooved-spines muscular-augments glial-reconstitution
                                           centrifical-hooks adaptive-talons)
                   #:owm owm-standoff))
  (define st-b1-lowg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-b1-lowg #t)
  (define res-upg-lowg (macro-step-output-reservations (step-macro-engine! st-b1-lowg inp-upg-escrow-lowg)))
  (check-false (or (reservations-have-sym? res-upg-lowg 'zerg-missile-weapons-2)
                   (reservations-have-sym? res-upg-lowg 'zerg-ground-armor-2))
               "w32-b1-w54: 65G (< 65% of 150G +2 upgrade) never deadlocks sav=<upgrade> escrow")
  (define inp-upg-escrow
    (mk-step-input #:frame 11200 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 320 #:gas 100 #:supply-used 118 #:supply-cap 148 #:larva-count 6
                   #:mineral-harvesters 44 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'roach-warren 1
                                         'baneling-nest 1 'hydralisk-den 1 'lurker-den 1
                                         'infestation-pit 1 'evolution-chamber 2 'extractor 6)
                   #:open-slots (hasheq 'worker 44 'townhall-any 4 'larva 6
                                        'evolution-chamber 2 'evolution-chamber-research 2)
                   #:units (hasheq 'drone 56 'queen 4 'zergling 8 'roach 12 'hydralisk 10 'ravager 3 'lurker 2)
                   #:researched-upgrades '(metabolic-boost zerg-missile-weapons-1 zerg-ground-armor-1
                                           grooved-spines muscular-augments glial-reconstitution
                                           centrifical-hooks adaptive-talons)
                   #:owm owm-standoff))
  (define st-b1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-b1 #t)
  (define out-upg-escrow (step-macro-engine! st-b1 inp-upg-escrow))
  (define res-upg-escrow (macro-step-output-reservations out-upg-escrow))
  (check-true (or (reservations-have-sym? res-upg-escrow 'zerg-missile-weapons-2)
                  (reservations-have-sym? res-upg-escrow 'zerg-ground-armor-2))
              "w32-b1: 3+-base Zerg at 100G (>= 65% of 150G) places T1-core reservation for +2 weapon/armor upgrade")
  (check-equal? (orders-count-for-sym (macro-step-output-orders out-upg-escrow) 'roach) 0
                "w32-b2: T1-core +2 upgrade reservation blocks gas-draining Roach commits at 100G")

  ;; 2) Terran Bio-Tank (bio share >= 0.35 alongside Siege Tank + Medivac) builds EngineeringBay #2
  ;;    AND proactively starts Armory #1 once +1 Infantry reaches >= 55% progress!
  (define owm-biotank
    (mk-owm-summary #:frame 8960 #:enemy-race 'Zerg #:confirmed-bases 3
                    #:believed-army-sup 30 #:believed-army-val 2100 #:imminent-sup 6
                    #:known-units (hasheq 'zergling 24 'baneling 8 'mutalisk 6)))
  (define inp-biotank
    (mk-step-input #:frame 8960 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 680 #:gas 220 #:supply-used 98 #:supply-cap 126
                   #:mineral-harvesters 40 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 4 'supply-depot 11 'refinery 6
                                         'barracks 5 'barracks-techlab 2 'barracks-reactor 3
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                         'engineering-bay 1)
                   #:open-slots (hasheq 'worker 40 'townhall-any 4 'barracks-techlab 2 'barracks-reactor 6
                                        'factory-techlab 1 'starport-reactor 2)
                   #:in-progress-etas-sec (hasheq 'terran-infantry-weapons-1 40.0) ; 40s / 114s rem => 65% >= 55%
                   #:units (hasheq 'scv 52 'marine 18 'marauder 4 'siege-tank 3 'medivac 2)
                   #:researched-upgrades '(stimpack combat-shield)
                   #:pending-upgrades '(terran-infantry-weapons-1)
                   #:owm owm-biotank))
  (define st-b3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-b3 #t)
  (define out-biotank (step-macro-engine! st-b3 inp-biotank))
  (define ords-biotank (macro-step-output-orders out-biotank))
  (define res-biotank (macro-step-output-reservations out-biotank))
  (check-true (or (orders-have-sym? ords-biotank 'engineering-bay)
                  (reservations-have-sym? res-biotank 'engineering-bay))
              "w32-b3: Terran Bio-Tank (bio >= 0.35) builds EngineeringBay #2 independently of Factory/Starport")
  (check-true (or (orders-have-sym? ords-biotank 'armory)
                  (reservations-have-sym? res-biotank 'armory))
              "w32-b4: Terran starts Armory #1 proactively once +1 Infantry reaches >= 55% progress")

  ;; 3) Protoss ground army starts TwilightCouncil proactively once +1 Ground reaches >= 55% progress
  (define inp-p-twilight
    (mk-step-input #:frame 8960 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 380 #:gas 160 #:supply-used 94 #:supply-cap 124
                   #:mineral-harvesters 38 #:gas-harvesters 10
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'assimilator 4
                                         'warp-gate 5 'cybernetics-core 1 'robotics-facility 1 'forge 1)
                   #:open-slots (hasheq 'worker 38 'townhall-any 3 'warp-gate 5 'robotics-facility 1)
                   #:in-progress-etas-sec (hasheq 'protoss-ground-weapons-1 45.0)
                   #:units (hasheq 'probe 48 'stalker 10 'zealot 6 'immortal 2)
                   #:researched-upgrades '(warp-gate-research)
                   #:pending-upgrades '(protoss-ground-weapons-1)))
  (define out-p-twilight (step-macro-engine! (make-macro-engine-state) inp-p-twilight))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-p-twilight) 'twilight-council)
                  (reservations-have-sym? (macro-step-output-reservations out-p-twilight) 'twilight-council))
              "w32-b5: Protoss starts TwilightCouncil proactively once +1 Ground reaches >= 55% progress"))

;; (c) Anti-Tempest / Capital-Air Step 4 gas reservation (even when HydraliskDen / Stalkers exist!)
;;     & strict <= 1 singleton tech building cap + <= 2 * active_bases geyser cap
(let ()
  ;; 1) Zerg with ready HydraliskDen + 8 Hydralisks facing 3 Tempests (armored air >= 800) at 110G (< 200G Spire):
  ;;    ready-gas-aa? MUST NOT treat ground Hydralisks as sufficient; reserves Spire at T1-core!
  (define owm-tempest
    (mk-owm-summary #:frame 11500 #:enemy-race 'Protoss #:confirmed-bases 3 #:req-aa? #t
                    #:believed-army-sup 36 #:believed-army-val 2600 #:imminent-sup 24
                    #:known-bldgs (hasheq 'stargate 2 'fleet-beacon 1 'photon-cannon 3)
                    #:known-units (hasheq 'tempest 3 'void-ray 2 'stalker 3)))
  (define inp-z-vs-tempest
    (mk-step-input #:frame 11500 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 340 #:gas 110 #:supply-used 116 #:supply-cap 148 #:larva-count 6
                   #:mineral-harvesters 40 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                         'hydralisk-den 1 'evolution-chamber 1 'extractor 6)
                   #:total-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                         'hydralisk-den 1 'evolution-chamber 1 'extractor 6)
                   #:open-slots (hasheq 'worker 40 'townhall-any 3 'larva 6)
                   #:units (hasheq 'drone 52 'queen 4 'hydralisk 8 'roach 8)
                   #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments)
                   #:owm owm-tempest))
  (define out-z-tempest (step-macro-engine! (make-macro-engine-state) inp-z-vs-tempest))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-z-tempest) 'spire)
                  (reservations-have-sym? (macro-step-output-reservations out-z-tempest) 'spire))
              "w32-c1: Zerg vs 3 Tempests reserves/builds Spire even when HydraliskDen + 8 Hydras are ready")
  (check-equal? (orders-count-for-sym (macro-step-output-orders out-z-tempest) 'spawning-pool) 0
                "w32-c2: Singleton SpawningPool cap (<= 1) never queues duplicate SpawningPool")
  (check-equal? (orders-count-for-sym (macro-step-output-orders out-z-tempest) 'extractor) 0
                "w32-c3: Geyser cap (<= 2 * active_bases = 6 on 3 bases) never builds 7th Extractor")

  ;; 2) Protoss with Stalkers + 1 Stargate facing 3 Tempests + 2 Carriers reserves/builds FleetBeacon
  ;;    and never duplicates pending CyberneticsCore / FleetBeacon!
  (define inp-p-vs-tempest
    (mk-step-input #:frame 11500 #:race 'Protoss #:enemy-race 'Protoss
                   #:minerals 360 #:gas 140 #:supply-used 112 #:supply-cap 144
                   #:mineral-harvesters 38 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'assimilator 6
                                         'warp-gate 4 'cybernetics-core 1 'stargate 1)
                   #:total-bldgs (hasheq 'nexus 3 'pylon 10 'assimilator 6
                                         'warp-gate 4 'cybernetics-core 1 'stargate 1)
                   #:open-slots (hasheq 'worker 38 'townhall-any 3 'warp-gate 4 'stargate 1)
                   #:units (hasheq 'probe 50 'stalker 10 'void-ray 1)
                   #:researched-upgrades '(warp-gate-research)
                   #:owm owm-tempest))
  (define out-p-tempest (step-macro-engine! (make-macro-engine-state) inp-p-vs-tempest))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-p-tempest) 'fleet-beacon)
                  (reservations-have-sym? (macro-step-output-reservations out-p-tempest) 'fleet-beacon)
                  (orders-have-sym? (macro-step-output-orders out-p-tempest) 'stargate)
                  (reservations-have-sym? (macro-step-output-reservations out-p-tempest) 'stargate))
              "w32-c4: Protoss vs capital air reserves/builds FleetBeacon or Stargate despite 10 Stalkers")
  (check-equal? (orders-count-for-sym (macro-step-output-orders out-p-tempest) 'cybernetics-core) 0
                "w32-c5: Singleton CyberneticsCore cap (<= 1) never queues duplicate CyberneticsCore"))

;; (d) W* 3+-base floor under defend-rush (never collapses to 16..22 on 3-4 bases or 55 on 8 bases!)
(let ()
  (define owm-heavy-rush
    (mk-owm-summary #:frame 9500 #:enemy-race 'Zerg #:confirmed-bases 2 #:stopped-expanding? #t
                    #:believed-army-sup 46 #:believed-army-val 3200 #:imminent-sup 38
                    #:known-units (hasheq 'queen 12 'roach 10 'ravager 4)))
  (define fp-3b-rush
    (build-frame-perception
     9500
     (list (mk-fp-unit 101 'stalker 68.0 34.0) (mk-fp-unit 102 'immortal 67.0 34.0))
     (list (mk-fp-unit 201 'nexus 32.0 32.0)
           (mk-fp-unit 202 'nexus 52.0 32.0)
           (mk-fp-unit 203 'nexus 72.0 32.0))
     (list (mk-fp-unit 901 'queen 94.0 36.0) (mk-fp-unit 902 'roach 95.0 36.0))
     '()
     #:minerals 300 #:vespene 150 #:supply-used 56 #:supply-cap 86 #:race 'Protoss))
  (define inp-3b-rush
    (mk-step-input #:frame 9500 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 300 #:gas 150 #:supply-used 56 #:supply-cap 86
                   #:mineral-harvesters 18 #:gas-harvesters 4
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 7 'assimilator 4
                                         'warp-gate 4 'cybernetics-core 1 'robotics-facility 1)
                   #:open-slots (hasheq 'worker 18 'townhall-any 3 'warp-gate 4 'robotics-facility 1)
                   #:units (hasheq 'probe 22 'stalker 8 'immortal 2)
                   #:researched-upgrades '(warp-gate-research)
                   #:perception fp-3b-rush
                   #:owm owm-heavy-rush))
  (define out-3b-rush (step-macro-engine! (make-macro-engine-state) inp-3b-rush))
  (check-equal? (macro-step-output-posture out-3b-rush) 'defend-rush
                "w32-d1: 3-base Protoss under heavy imminent push enters defend-rush")
  (check-true (>= (macro-step-output-worker-target out-3b-rush) 48)
              (format "w32-d2: 3-base defend-rush W* stays >= 48 (got ~a, never collapses to 16..22)"
                      (macro-step-output-worker-target out-3b-rush)))

  ;; 8-base Terran at 600s scales W* to 66 instead of plateauing at 55!
  (define inp-8b-terr
    (mk-step-input #:frame 13440 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 3800 #:gas 600 #:supply-used 130 #:supply-cap 170
                   #:mineral-harvesters 43 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 5 'planetary-fortress 3 'supply-depot 16
                                         'refinery 8 'barracks 8 'factory 2 'starport 2)
                   #:open-slots (hasheq 'worker 43 'townhall-any 8 'barracks 8)
                   #:units (hasheq 'scv 55 'marine 30 'marauder 10 'siege-tank 4 'medivac 4)
                   #:researched-upgrades '(stimpack combat-shield)))
  (define out-8b-terr (step-macro-engine! (make-macro-engine-state) inp-8b-terr))
  (check-true (>= (macro-step-output-worker-target out-8b-terr) 64)
              (format "w32-d3: 8-base Terran at 600s lifts W* >= 64 (got ~a, never stuck at 55)"
                      (macro-step-output-worker-target out-8b-terr)))
  (check-true (orders-have-sym? (macro-step-output-orders out-8b-terr) 'barracks)
              "w32-d4: 8-Barracks Terran floating 3800M scales Barracks > 8 via bank amortization"))

;; (e) >= 480s outer-base static anchor hint-xy across Terran, Protoss & Zerg
;;     + anti-Reaper / anti-Queen counter checks
(let ()
  (define fourth-xy (cons 96.0 44.0))
  ;; 1) Terran at 500s on 4 bases (bare 4th CC at (96.0, 44.0)) morphs PF + builds MissileTurret with hint-xy = (96.0 . 44.0)
  (define fp-t-outer
    (build-frame-perception
     11200
     (list (mk-fp-unit 11 'marine 60.0 40.0))
     (list (mk-fp-unit 21 'orbital-command 32.0 32.0)
           (mk-fp-unit 22 'orbital-command 52.0 32.0)
           (mk-fp-unit 23 'orbital-command 72.0 32.0)
           (mk-fp-unit 24 'command-center 96.0 44.0)
           (mk-fp-unit 25 'engineering-bay 36.0 36.0))
     '() '()
     #:minerals 950 #:vespene 300 #:supply-used 128 #:supply-cap 158 #:race 'Terran))
  (define inp-t-outer
    (mk-step-input #:frame 11200 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 950 #:gas 300 #:supply-used 128 #:supply-cap 158
                   #:mineral-harvesters 54 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 3 'command-center 1 'supply-depot 15
                                         'refinery 8 'barracks 6 'barracks-reactor 4 'barracks-techlab 2
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                         'engineering-bay 2 'armory 1)
                   #:open-slots (hasheq 'worker 54 'townhall-any 4 'townhall-bare 1)
                   #:units (hasheq 'scv 66 'marine 30 'siege-tank 4 'medivac 4)
                   #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1 terran-infantry-armor-1)
                   #:perception fp-t-outer
                   #:anchors-xy (hasheq 'main (cons 32.0 32.0)
                                        'natural (cons 52.0 32.0)
                                        'third (cons 72.0 32.0)
                                        'fourth fourth-xy)))
  (define st-e1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-e1 #t)
  (define out-t-outer (step-macro-engine! st-e1 inp-t-outer))
  (define pf-or-turret-outer
    (findf (lambda (o)
             (and (memq (macro-order-sym o) '(planetary-fortress missile-turret bunker))
                  (equal? (macro-order-hint-xy o) fourth-xy)))
           (macro-step-output-orders out-t-outer)))
  (check-true (and pf-or-turret-outer #t)
              "w32-e1: Terran >= 480s 4th base emits Bunker/MissileTurret order with hint-xy = 4th CC coords")

  ;; 2) Zerg at 500s on 4 bases emits SpineCrawler / SporeCrawler with hint-xy = 4th Hatchery coords
  (define fp-z-outer
    (build-frame-perception
     11200
     (list (mk-fp-unit 31 'roach 60.0 40.0))
     (list (mk-fp-unit 41 'lair 32.0 32.0)
           (mk-fp-unit 42 'hatchery 52.0 32.0)
           (mk-fp-unit 43 'hatchery 72.0 32.0)
           (mk-fp-unit 44 'hatchery 96.0 44.0)
           (mk-fp-unit 45 'spawning-pool 36.0 36.0))
     '() '()
     #:minerals 950 #:vespene 300 #:supply-used 128 #:supply-cap 158 #:race 'Zerg))
  (define inp-z-outer
    (mk-step-input #:frame 11200 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 950 #:gas 300 #:supply-used 128 #:supply-cap 158 #:larva-count 2
                   #:mineral-harvesters 54 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'hatchery 4 'lair 1 'spawning-pool 1 'roach-warren 1
                                         'baneling-nest 1 'hydralisk-den 1 'lurker-den 1
                                         'infestation-pit 1 'evolution-chamber 2 'extractor 8)
                   #:open-slots (hasheq 'worker 54 'townhall-any 5 'larva 2)
                   #:units (hasheq 'drone 66 'queen 6 'zergling 8 'roach 15 'hydralisk 10)
                   #:researched-upgrades '(metabolic-boost zerg-missile-weapons-1 zerg-ground-armor-1
                                           grooved-spines muscular-augments glial-reconstitution
                                           centrifical-hooks adaptive-talons)
                   #:perception fp-z-outer
                   #:anchors-xy (hasheq 'main (cons 32.0 32.0)
                                        'natural (cons 52.0 32.0)
                                        'third (cons 72.0 32.0)
                                        'fourth fourth-xy)))
  (define st-e2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-e2 #t)
  (define out-z-outer (step-macro-engine! st-e2 inp-z-outer))
  (define crawler-outer
    (findf (lambda (o)
             (and (memq (macro-order-sym o) '(spine-crawler spore-crawler))
                  (equal? (macro-order-hint-xy o) fourth-xy)))
           (macro-step-output-orders out-z-outer)))
  (check-true (and crawler-outer #t)
              "w32-e2: Zerg >= 480s 4th base emits SpineCrawler/SporeCrawler order with hint-xy = 4th Hatch coords")

  ;; 3) Counter-scoring: Stalker outscores Zealot+Sentry vs Reaper rush, and Immortal/Ghost/Lurker outscore Zealot/Zergling vs mass Queen!
  (define reaper-dist (hasheq 'reaper 8.0))
  (define p-reaper-sc
    (score-candidate-combat-units
     (mk-step-input #:frame 3800 #:race 'Protoss #:enemy-race 'Terran
                    #:ready-bldgs (hasheq 'nexus 2 'gateway 2 'cybernetics-core 1))
     reaper-dist #:m-rate-sec 22.0 #:g-rate-sec 5.0))
  (check-true (and (> (hash-ref p-reaper-sc 'stalker -999.0) (hash-ref p-reaper-sc 'zealot -999.0))
                   (> (hash-ref p-reaper-sc 'stalker -999.0) (hash-ref p-reaper-sc 'sentry -999.0)))
              "w32-e3: Protoss Stalker strictly outscores unupgraded Zealot and Sentry vs mass Reapers")
  (define queen-dist (hasheq 'queen 14.0 'zergling 8.0))
  (define p-queen-sc
    (score-candidate-combat-units
     (mk-step-input #:frame 9000 #:race 'Protoss #:enemy-race 'Zerg
                    #:ready-bldgs (hasheq 'nexus 3 'warp-gate 5 'cybernetics-core 1 'robotics-facility 2 'robotics-bay 1))
     queen-dist #:m-rate-sec 36.0 #:g-rate-sec 9.0))
  (check-true (> (hash-ref p-queen-sc 'immortal -999.0) (hash-ref p-queen-sc 'zealot -999.0))
              "w32-e4: Protoss Immortal outscores Zealot vs mass Transfuse Queens"))

;; -----------------------------------------------------------------------------
;; 16. Wave 33 TechLab Priority, +2/+2 Pairing, Counters & Mined-Out Recovery
;; -----------------------------------------------------------------------------
(printf "[16/16] Verifying Wave 33 TechLab Priority, +2/+2 Pairing, Matchup Counters & Mined-Out Recovery...\n")

(let ()
  ;; w33-a1: 1-base <24w Terran at 120M/35G vs Stalkers reserves BarracksTechLab for Marauder (no Marine hijack)
  (define fp-1b-tl
    (build-frame-perception 5400 (list (mk-fp-unit 1 'scv 32.0 32.0))
     (list (mk-fp-unit 10 'orbital-command 32.0 32.0) (mk-fp-unit 11 'barracks 38.0 34.0))
     (list (mk-fp-unit 91 'stalker 46.0 34.0) (mk-fp-unit 92 'stalker 47.0 34.0)) '()
     #:race 'Terran #:minerals 165 #:vespene 35 #:supply-used 24 #:supply-cap 39))
  (define st-a1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-a1 #t)
  (define out-1b-tl
    (step-macro-engine! st-a1
     (mk-step-input #:frame 5400 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 165 #:gas 35 #:supply-used 24 #:supply-cap 39
                    #:mineral-harvesters 16 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 3 'refinery 2 'barracks 1 'barracks-techlab 1 'factory 1 'factory-techlab 1 'starport 1 'bunker 1)
                    #:researched-upgrades '(stimpack)
                    #:open-slots (hasheq 'barracks-techlab 1 'barracks 1 'worker 16)
                    #:units (hasheq 'scv 19 'marine 4) #:perception fp-1b-tl
                    #:override-playbook (bo-playbook 'w33-1b 'TvP 'Terran "w33-1b" 'defend "" '()
                                                     (bo-energy-hints '() #t 'default 0.0 'default) '()
                                                     (bo-handoff-spec '(always) (hasheq 'marine 0.50 'marauder 0.50) '() '() #f 0.0 #f) #f)
                    #:owm (mk-owm-summary #:frame 5400 #:enemy-race 'Protoss #:confirmed-bases 1 #:stopped-expanding? #t
                                          #:believed-army-sup 12 #:believed-army-val 700 #:imminent-sup 12
                                          #:known-units (hasheq 'stalker 4)))))
  (check-true (and (orders-have-sym? (macro-step-output-orders out-1b-tl) 'marauder)
                   (not (orders-have-sym? (macro-step-output-orders out-1b-tl) 'marine)))
              "w33-a1: 1-base <24w Terran trains Marauder (not Marine) on open BarracksTechLab at 165M/35G")

  ;; w33-a2: 4 Barracks vs >=30% Armored ground scales BarracksTechLab >= 50% (adds 2nd TechLab)
  (define st-a2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-a2 #t)
  (define out-a2
    (step-macro-engine! st-a2
     (mk-step-input #:frame 9500 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 420 #:gas 220 #:supply-used 96 #:supply-cap 126
                    #:mineral-harvesters 42 #:gas-harvesters 9
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 9 'refinery 4
                                          'barracks 4 'barracks-techlab 1 'barracks-reactor 1
                                          'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1)
                    #:units (hasheq 'scv 51 'marine 16 'marauder 2 'siege-tank 3 'medivac 2)
                    #:researched-upgrades '(stimpack combat-shield)
                    #:owm (mk-owm-summary #:frame 9500 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:believed-army-sup 36 #:believed-army-val 2200
                                          #:known-units (hasheq 'siege-tank 5 'marauder 4 'marine 6)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-a2) 'barracks-techlab)
                  (reservations-have-sym? (macro-step-output-reservations out-a2) 'barracks-techlab))
              "w33-a2: >=30% enemy Armored ground scales BarracksTechLab to >=50% of Barracks")

  ;; w33-a3 & w33-a4: Defer factory-techlab vs >=2 Reapers (<3 Hellions) & build front Bunker vs Marauder rush
  (define out-a3
    (step-macro-engine! (make-macro-engine-state)
     (mk-step-input #:frame 3500 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 220 #:gas 90 #:supply-used 24 #:supply-cap 39
                    #:mineral-harvesters 16 #:gas-harvesters 4
                    #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 3 'refinery 2 'barracks 1 'factory 1 'starport 1)
                    #:units (hasheq 'scv 20 'marine 2 'reaper 1 'hellion 0)
                    #:owm (mk-owm-summary #:frame 3500 #:enemy-race 'Terran #:confirmed-bases 1
                                          #:stopped-expanding? #t #:known-units (hasheq 'reaper 3)))))
  (check-true (and (orders-have-sym? (macro-step-output-orders out-a3) 'hellion)
                   (not (orders-have-sym? (macro-step-output-orders out-a3) 'factory-techlab)))
              "w33-a3: >=2 Reapers with <3 Factory units defers factory-techlab and trains Hellion")

  (define fp-a4
    (build-frame-perception 3900 (list (mk-fp-unit 1 'scv 32.0 32.0))
     (list (mk-fp-unit 10 'orbital-command 32.0 32.0) (mk-fp-unit 11 'barracks 42.0 34.0))
     (list (mk-fp-unit 91 'marauder 54.0 34.0) (mk-fp-unit 92 'marauder 55.0 34.0)) '()
     #:race 'Terran #:minerals 260 #:vespene 60 #:supply-used 25 #:supply-cap 39))
  (define out-a4
    (step-macro-engine! (make-macro-engine-state)
     (mk-step-input #:frame 3900 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 260 #:gas 60 #:supply-used 25 #:supply-cap 39
                    #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 3 'refinery 2 'barracks 1 'barracks-techlab 1)
                    #:units (hasheq 'scv 20 'marauder 1 'marine 2) #:perception fp-a4
                    #:owm (mk-owm-summary #:frame 3900 #:enemy-race 'Terran #:confirmed-bases 1
                                          #:stopped-expanding? #t #:known-units (hasheq 'marauder 2)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-a4) 'bunker)
              "w33-a4: Terran builds front Bunker under early Marauder rush when bunker == 0")

  ;; w33-b1: Zerg dual Evo pairs primary weapon +2 and ground-armor +1 ahead of off-comp Roach upgrades
  (define st-b1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-b1 #t)
  (define out-b1
    (step-macro-engine! st-b1
     (mk-step-input #:frame 10000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 650 #:gas 450 #:supply-used 118 #:supply-cap 154 #:larva-count 3
                    #:mineral-harvesters 46 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'roach-warren 1
                                          'baneling-nest 1 'hydralisk-den 1 'lurker-den 1 'evolution-chamber 2 'extractor 6)
                    #:units (hasheq 'drone 58 'queen 5 'zergling 18 'baneling 6 'hydralisk 10 'roach 1)
                    #:researched-upgrades '(metabolic-boost zerg-missile-weapons-1))))
  (define b1-ords (macro-step-output-orders out-b1))
  (check-true (and (orders-have-sym? b1-ords 'zerg-missile-weapons-2)
                   (orders-have-sym? b1-ords 'zerg-ground-armor-1)
                   (not (orders-have-sym? b1-ords 'tunneling-claws)))
              "w33-b1: Zerg dual Evos pair +2 weapons & +1 carapace ahead of off-comp Roach claws")

  ;; w33-b2 & w33-b3: Protoss >=420s outer >44t Nexus static anchor + Air +1 & AA escrow crisis protection
  (define far-4th (cons 96.0 48.0))
  (define fp-b2
    (build-frame-perception 9632 (list (mk-fp-unit 1 'void-ray 60.0 40.0 #:flying? #t))
     (list (mk-fp-unit 10 'nexus 32.0 32.0) (mk-fp-unit 11 'nexus 52.0 32.0)
           (mk-fp-unit 12 'nexus 72.0 32.0) (mk-fp-unit 13 'nexus 96.0 48.0)
           (mk-fp-unit 14 'pylon 52.0 34.0) (mk-fp-unit 15 'photon-cannon 53.0 34.0) (mk-fp-unit 16 'shield-battery 51.0 34.0)
           (mk-fp-unit 17 'pylon 72.0 34.0) (mk-fp-unit 18 'photon-cannon 73.0 34.0) (mk-fp-unit 19 'shield-battery 71.0 34.0)
           (mk-fp-unit 20 'pylon 96.0 49.0))
     (list (mk-fp-unit 91 'tempest 110.0 80.0 #:flying? #t) (mk-fp-unit 92 'tempest 112.0 80.0 #:flying? #t)) '()
     #:race 'Protoss #:minerals 1150 #:vespene 380 #:supply-used 112 #:supply-cap 146))
  (define st-b2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-b2 #t)
  (define out-b2
    (step-macro-engine! st-b2
     (mk-step-input #:frame 9632 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 1150 #:gas 380 #:supply-used 112 #:supply-cap 146
                    #:mineral-harvesters 48 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 4 'pylon 10 'assimilator 6 'gateway 1 'warp-gate 3
                                          'cybernetics-core 1 'forge 1 'stargate 2 'fleet-beacon 1
                                          'photon-cannon 2 'shield-battery 2)
                    #:units (hasheq 'probe 60 'void-ray 3 'tempest 2 'stalker 6)
                    #:researched-upgrades '(warp-gate-research) #:perception fp-b2
                    #:owm (mk-owm-summary #:frame 9632 #:enemy-race 'Protoss #:confirmed-bases 3 #:req-aa? #t
                                          #:believed-army-sup 24 #:believed-army-val 1800
                                          #:known-units (hasheq 'tempest 3) #:known-bldgs (hasheq 'stargate 2 'fleet-beacon 1))
                    #:anchors-xy (hasheq 'main (cons 32.0 32.0) 'natural (cons 52.0 32.0) 'third (cons 72.0 32.0) 'fourth far-4th))))
  (check-true (and (orders-have-sym? (macro-step-output-orders out-b2) 'protoss-air-weapons-1)
                   (ormap (lambda (o) (and (memq (macro-order-sym o) '(photon-cannon shield-battery))
                                           (equal? (macro-order-hint-xy o) far-4th)))
                          (macro-step-output-orders out-b2)))
              "w33-b2: Protoss at 430s researches Air +1 and places outer >44t static defense at 4th Nexus")

  ;; w33-b3: T1-core AA tech reservation ('spire) is never preempted by ledger-crisis-preempt?
  (define led-b3
    (make-resource-ledger (mk-step-input #:frame 7000 #:race 'Zerg #:minerals 180 #:gas 200
                                         #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1)
                                         #:units (hasheq 'drone 38))))
  (set-ledger-crisis-preempt?! led-b3 #t)
  (ledger-reserve! led-b3 (ledger-request 'spire 'counter-comp 'T1-core 'build 200 200 0 'worker 71.0 1 #f 'urgent-aa-spire))
  (check-false (ledger-try-commit! led-b3 (ledger-request 'roach 'counter-comp 'T0-survival 'train 75 25 2 'larva 19.0 1 #f 'defend))
               "w33-b3: T1-core Spire AA escrow cannot be drained by T0-survival ground unit under crisis-preempt")

  ;; w33-c1..c3: Mass Queens (HT/Ghost/Viper), Proxy Concussive Marauder (0 Zealot, <=1 Sentry), & Early Stargate->Tempest
  (define mq-dist (hasheq 'queen 14.0))
  (define t-mq-sc
    (score-candidate-combat-units
     (mk-step-input #:frame 9000 #:race 'Terran #:enemy-race 'Zerg
                    #:ready-bldgs (hasheq 'orbital-command 3 'barracks 4 'barracks-techlab 2 'ghost-academy 1))
     mq-dist #:m-rate-sec 34.0 #:g-rate-sec 9.0))
  (define p-mq-sc
    (score-candidate-combat-units
     (mk-step-input #:frame 9000 #:race 'Protoss #:enemy-race 'Zerg
                    #:ready-bldgs (hasheq 'nexus 3 'warp-gate 5 'cybernetics-core 1 'twilight-council 1 'templar-archive 1))
     mq-dist #:m-rate-sec 34.0 #:g-rate-sec 9.0))
  (check-true (and (> (hash-ref t-mq-sc 'ghost -999.0) (hash-ref t-mq-sc 'marine -999.0))
                   (> (hash-ref p-mq-sc 'high-templar -999.0) (hash-ref p-mq-sc 'zealot -999.0)))
              "w33-c1: Ghost and High Templar outscore Marine and Zealot vs 14 Transfuse Queens")

  (define st-c2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-c2 #t)
  (define out-c2
    (step-macro-engine! st-c2
     (mk-step-input #:frame 5400 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 520 #:gas 120 #:supply-used 46 #:supply-cap 62
                    #:mineral-harvesters 26 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 5 'assimilator 2 'warp-gate 3 'cybernetics-core 1
                                          'robotics-facility 1 'shield-battery 1)
                    #:units (hasheq 'probe 32 'stalker 3 'sentry 1 'immortal 0)
                    #:researched-upgrades '(warp-gate-research)
                    #:owm (mk-owm-summary #:frame 5400 #:enemy-race 'Terran #:confirmed-bases 1 #:stopped-expanding? #t
                                          #:believed-army-sup 14 #:believed-army-val 900 #:imminent-sup 12
                                          #:known-units (hasheq 'marauder 5 'marine 2)))))
  (define c2-ords (macro-step-output-orders out-c2))
  (check-true (and (not (orders-have-sym? c2-ords 'zealot))
                   (not (orders-have-sym? c2-ords 'sentry))
                   (or (orders-have-sym? c2-ords 'immortal) (orders-have-sym? c2-ords 'stalker)))
              "w33-c2: Protoss vs Concussive Marauders (no Charge) suppresses Zealot & 2nd Sentry for Immortal/Stalker")

  (define st-c3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-c3 #t)
  (define out-c3-sg
    (step-macro-engine! st-c3
     (mk-step-input #:frame 6000 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 360 #:gas 80 #:supply-used 52 #:supply-cap 68 #:larva-count 2
                    #:mineral-harvesters 30 #:gas-harvesters 4
                    #:ready-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'extractor 2)
                    #:units (hasheq 'drone 34 'queen 4 'zergling 8)
                    #:owm (mk-owm-summary #:frame 6000 #:enemy-race 'Protoss #:confirmed-bases 2
                                          #:known-bldgs (hasheq 'stargate 1)))))
  (check-true (and (orders-have-sym? (macro-step-output-orders out-c3-sg) 'spore-crawler)
                   (or (orders-have-sym? (macro-step-output-orders out-c3-sg) 'queen)
                       (reservations-have-sym? (macro-step-output-reservations out-c3-sg) 'queen)))
              "w33-c3a: Scouted Stargate before 6:30 triggers Zerg SporeCrawler & boosted Queen scaling")

  ;; w33-c3b..c5: Spire Corruptor over Hydra vs Tempests, ZvP Anti-Storm Lurker, Robo <=2 Obs/WP, Reaper W* & Mined-Out Expand
  (define st-c3b (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-c3b #t)
  (define out-c3b
    (step-macro-engine! st-c3b
     (mk-step-input #:frame 10000 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 720 #:gas 180 #:supply-used 110 #:supply-cap 140 #:larva-count 3
                    #:mineral-harvesters 48 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'hydralisk-den 1 'spire 1 'extractor 6)
                    #:units (hasheq 'drone 60 'queen 6 'hydralisk 4 'corruptor 1)
                    #:owm (mk-owm-summary #:frame 10000 #:enemy-race 'Protoss #:confirmed-bases 3 #:req-aa? #t
                                          #:believed-army-sup 28 #:believed-army-val 1800
                                          #:known-units (hasheq 'tempest 4 'void-ray 2)))))
  (check-true (and (or (orders-have-sym? (macro-step-output-orders out-c3b) 'corruptor)
                       (reservations-have-sym? (macro-step-output-reservations out-c3b) 'corruptor))
                   (not (orders-have-sym? (macro-step-output-orders out-c3b) 'hydralisk)))
              "w33-c3b: Ready Spire vs Tempests holds <250G gas for Corruptor instead of Hydralisk")

  (define st-c4 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-c4 #t)
  (define out-c4-zvp
    (step-macro-engine! st-c4
     (mk-step-input #:frame 11000 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 450 #:gas 260 #:supply-used 120 #:supply-cap 154 #:larva-count 3
                    #:mineral-harvesters 50 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'hydralisk-den 1 'extractor 6)
                    #:units (hasheq 'drone 62 'queen 6 'zergling 20 'hydralisk 8)
                    #:owm (mk-owm-summary #:frame 11000 #:enemy-race 'Protoss #:confirmed-bases 3
                                          #:believed-army-sup 36 #:believed-army-val 2200
                                          #:known-units (hasheq 'high-templar 4 'archon 2 'zealot 8)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-c4-zvp) 'lurker-den)
                  (reservations-have-sym? (macro-step-output-reservations out-c4-zvp) 'lurker-den))
              "w33-c4a: ZvP vs High Templar/Archon splash promotes Lurker Den over pure Ling+Hydra")

  (define st-c4b (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-c4b #t)
  (define out-c4-robo
    (step-macro-engine! st-c4b
     (mk-step-input #:frame 9500 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 420 #:gas 220 #:supply-used 108 #:supply-cap 138
                    #:mineral-harvesters 46 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 9 'assimilator 5 'warp-gate 5 'cybernetics-core 1 'robotics-facility 2)
                    #:units (hasheq 'probe 58 'stalker 8 'zealot 6 'immortal 2 'observer 2 'warp-prism 2)
                    #:researched-upgrades '(warp-gate-research))))
  (check-true (and (not (orders-have-sym? (macro-step-output-orders out-c4-robo) 'observer))
                   (not (orders-have-sym? (macro-step-output-orders out-c4-robo) 'warp-prism)))
              "w33-c4b: >=2 live Observers & >=2 Warp Prisms suppress extra support on RoboticsFacility")

  (define fp-mined
    (build-frame-perception 12000 (list (mk-fp-unit 1 'scv 32.0 32.0))
     (list (mk-fp-unit 10 'orbital-command 32.0 32.0) (mk-fp-unit 11 'orbital-command 52.0 32.0)
           (hash-set (mk-fp-unit 20 'refinery 29.0 32.0) 'vespene-contents 0)
           (hash-set (mk-fp-unit 21 'refinery 49.0 32.0) 'vespene-contents 0))
     '() (list (hash-set (mk-fp-unit 301 'mineral-field 35.0 32.0) 'mineral-contents 80))
     #:race 'Terran #:minerals 460 #:vespene 40 #:supply-used 76 #:supply-cap 110))
  (define out-c5
    (step-macro-engine! (make-macro-engine-state)
     (mk-step-input #:frame 12000 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 460 #:gas 40 #:supply-used 76 #:supply-cap 110
                    #:mineral-harvesters 34 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 8 'refinery 2 'barracks 3 'factory 1)
                    #:units (hasheq 'scv 34 'marine 18 'siege-tank 3) #:perception fp-mined)))
  (check-true (and (>= (macro-step-output-worker-target out-c5) 38)
                   (orders-have-sym? (macro-step-output-orders out-c5) 'command-center))
              "w33-c5: Mined-out 2-base Terran keeps W*>=38 and triggers emergency CommandCenter expand at 460M"))

;; =============================================================================
;; 17. Wave 34 Worker Harvesting Parity, Gas Lock, Living-Base W*, ZvZ Roach & Robo Cap
;; =============================================================================
(printf "[17/17] Verifying Wave 34 Multi-Patch Evac, Gas Lock, Living-Base W*, ZvZ Roach & Robo Cap...\n")

(let ()
  ;; (w34-a) Multi-patch evac (<=3/patch), 112f hysteresis, poke-safe gas & pre-4:30 cross-base RALLY_WORKERS
  (define st-ev (make-worker-sat-state))
  (define mins-dst (for/list ([i (in-range 8)]) (sat-mineral-info (+ 601 i) 68.0 (+ 26.0 (* 1.0 i)) 1500 2 #t)))
  (define m-src (sat-mineral-info 501 25.0 30.0 1500 1 #t))
  (define b-off (sat-base-info 1 'nexus 30.0 30.0 #t #f 12 16 #t '(501)))
  (define b-on  (sat-base-info 2 'nexus 62.0 30.0 #t #f 2 16 #f (map sat-mineral-info-tag mins-dst)))
  (define ws-12 (for/list ([i (in-range 12)]) (sat-worker-info (+ 100 i) 'probe 26.0 (+ 28.0 (* 0.2 i)) 298 501 #f #f #f #f)))
  (define ds-ev1
    (filter (lambda (d) (eq? (sat-directive-reason d) 'offline-base-evac))
            (evaluate-worker-saturation-policy!
             st-ev #:loop 3000 #:race 'Protoss #:minerals 200 #:gas 50
             #:workers ws-12 #:bases (list b-off b-on) #:gas-buildings '() #:minerals-fields (cons m-src mins-dst))))
  (check-true (and (>= (length ds-ev1) 4)
                   (>= (length (remove-duplicates (map sat-directive-target-tag ds-ev1))) 4)
                   (andmap (lambda (d) (<= (length (sat-directive-unit-tags d)) 3)) ds-ev1))
              "w34-a1: 12 evacuated workers split across >=4 mineral patches at <=3 per patch")
  (define ws-at-2 (for/list ([i (in-range 12)]) (sat-worker-info (+ 100 i) 'probe 65.0 30.0 298 601 #f #f #f #f)))
  (define b1-safe (sat-base-info 1 'nexus 30.0 30.0 #t #f 0 16 #f '(501)))
  (define b2-poke (sat-base-info 2 'nexus 62.0 30.0 #t #f 12 16 #t (map sat-mineral-info-tag mins-dst)))
  (define ds-ping40
    (filter (lambda (d) (eq? (sat-directive-reason d) 'offline-base-evac))
            (evaluate-worker-saturation-policy!
             st-ev #:loop 3040 #:race 'Protoss #:minerals 200 #:gas 50
             #:workers ws-at-2 #:bases (list b1-safe b2-poke) #:gas-buildings '() #:minerals-fields (cons m-src mins-dst))))
  (define ds-ping120
    (filter (lambda (d) (eq? (sat-directive-reason d) 'offline-base-evac))
            (evaluate-worker-saturation-policy!
             st-ev #:loop 3120 #:race 'Protoss #:minerals 200 #:gas 50
             #:workers ws-at-2 #:bases (list b1-safe b2-poke) #:gas-buildings '() #:minerals-fields (cons m-src mins-dst))))
  (check-true (and (null? ds-ping40) (pair? ds-ping120))
              "w34-a2: 112f evacuation hysteresis blocks +40f reverse ping-pong and unlocks at +120f")
  (define st-rg (make-worker-sat-state))
  (define g-poke (sat-gas-info 10 'assimilator 30.0 24.0 #t 1800 3 3 1 #f))
  (define b1-16 (sat-base-info 1 'nexus 30.0 30.0 #t #f 16 16 #f '(501)))
  (define b1-poke (sat-base-info 1 'nexus 30.0 30.0 #t #f 14 16 #t '(501)))
  (define ws-gas3 (for/list ([i (in-range 3)]) (sat-worker-info (+ 200 i) 'probe 30.0 25.0 298 10 #f #f #f #f)))
  (define ds-poke-gas
    (evaluate-worker-saturation-policy!
     st-rg #:loop 2400 #:race 'Protoss #:minerals 200 #:gas 80
     #:workers (append ws-12 ws-gas3) #:bases (list b1-poke b-on) #:gas-buildings (list g-poke)
     #:minerals-fields (cons m-src mins-dst)))
  (define ds-pre430-rally
    (filter (lambda (d) (eq? (sat-directive-kind d) 'rally-workers))
            (evaluate-worker-saturation-policy!
             (make-worker-sat-state) #:loop 2400 #:race 'Protoss #:minerals 200 #:gas 80
             #:workers ws-12 #:bases (list b1-16 b-on) #:gas-buildings '() #:minerals-fields (cons m-src mins-dst))))
  (define cmd-gas-tags (apply append (map sat-directive-unit-tags ds-poke-gas)))
  (check-true (and (not (memv 200 cmd-gas-tags))
                   (not (memv 201 cmd-gas-tags))
                   (not (memv 202 cmd-gas-tags))
                   (ormap (lambda (d) (and (equal? (sat-directive-unit-tags d) '(1))
                                           (>= (sat-directive-target-tag d) 601)))
                          ds-pre430-rally))
              "w34-a3: Transient TH poke retains gas harvesters on geyser and 16/16 Main rallies to Natural pre-4:30"))

(let ()
  ;; (w34-b) Gas Lock (`resource-ledger.rkt`) & (w34-c) Living-Base W* + TC 200s Natural Pivot
  (define inp-13w
    (mk-step-input #:frame 5400 #:race 'Zerg #:enemy-race 'Terran #:minerals 90 #:gas 260
                   #:mineral-harvesters 11 #:gas-harvesters 2
                   #:ready-bldgs (hasheq 'hatchery 2 'extractor 1 'spawning-pool 1)))
  (define gs-13w
    (flow-stoichiometry-report-target-gas-workers
     (compute-flow-stoichiometry (make-resource-ledger inp-13w) inp-13w #:comp-mix (hasheq 'zergling 1.0))))
  (define inp-zpull-ok
    (mk-step-input #:frame 2600 #:race 'Zerg #:enemy-race 'Protoss #:minerals 120 #:gas 105
                   #:mineral-harvesters 15 #:gas-harvesters 3
                   #:ready-bldgs (hasheq 'hatchery 2 'extractor 1 'spawning-pool 1)))
  (define gs-zpull-ok
    (flow-stoichiometry-report-target-gas-workers
     (compute-flow-stoichiometry (make-resource-ledger inp-zpull-ok) inp-zpull-ok
                                 #:active-gas-pull-count 3 #:comp-mix (hasheq 'zergling 1.0))))
  (check-true (and (> gs-13w 0) (= gs-zpull-ok 0))
              "w34-b1: Gas Lock holds G*>0 at 13w/260G and allows G*=0 on <19w/<3:00 BO speed pull")

  (define fp-3b-threat
    (build-frame-perception
     11200
     (list (mk-fp-unit 1 'probe 32.0 32.0) (mk-fp-unit 2 'stalker 34.0 34.0))
     (list (mk-fp-unit 10 'nexus 32.0 32.0 #:hp 1000.0 #:max-hp 1000.0)
           (mk-fp-unit 11 'nexus 56.0 32.0 #:hp 1000.0 #:max-hp 1000.0)
           (mk-fp-unit 12 'nexus 80.0 32.0 #:hp 1000.0 #:max-hp 1000.0)
           (mk-fp-unit 13 'nexus 104.0 32.0 #:hp 600.0 #:max-hp 1000.0 #:build-progress 0.60))
     (list (mk-fp-unit 901 'marine 60.0 32.0) (mk-fp-unit 902 'marine 84.0 32.0))
     '() #:race 'Protoss #:minerals 300 #:vespene 150 #:supply-used 74 #:supply-cap 102))
  (define out-3b-thr
    (step-macro-engine! (make-macro-engine-state)
     (mk-step-input #:frame 11200 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 300 #:gas 150 #:supply-used 74 #:supply-cap 102
                    #:mineral-harvesters 28 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 8 'assimilator 4 'warp-gate 5 'cybernetics-core 1)
                    #:total-bldgs (hasheq 'nexus 4 'pylon 8 'assimilator 4 'warp-gate 5 'cybernetics-core 1)
                    #:units (hasheq 'probe 34 'stalker 12 'zealot 6) #:perception fp-3b-threat)))
  (define fp-doomed-th
    (build-frame-perception
     11200 (list (mk-fp-unit 1 'probe 32.0 32.0))
     (list (mk-fp-unit 10 'nexus 32.0 32.0 #:hp 1000.0 #:max-hp 1000.0)
           (mk-fp-unit 11 'nexus 56.0 32.0 #:hp 150.0 #:max-hp 1000.0))
     (list (mk-fp-unit 901 'marauder 58.0 32.0)) '()
     #:race 'Protoss #:minerals 200 #:vespene 100 #:supply-used 50 #:supply-cap 70))
  (define out-doomed
    (step-macro-engine! (make-macro-engine-state)
     (mk-step-input #:frame 11200 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 200 #:gas 100 #:supply-used 50 #:supply-cap 70
                    #:mineral-harvesters 20 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 5 'assimilator 1 'warp-gate 3 'cybernetics-core 1)
                    #:units (hasheq 'probe 23 'stalker 8) #:perception fp-doomed-th)))
  (check-true (and (>= (macro-step-output-worker-target out-3b-thr) 56)
                   (<= (macro-step-output-worker-target out-doomed) 25))
              "w34-c1..c2: Threatened 3 bases + 60% 4th keep W*>=56 while <25% HP undefended TH is discounted")

  (define out-tc200
    (step-macro-engine! (make-macro-engine-state)
     (mk-step-input #:frame 4480 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 420 #:gas 90 #:supply-used 34 #:supply-cap 46
                    #:mineral-harvesters 15 #:gas-harvesters 4
                    #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 3 'refinery 2 'barracks 2 'factory 1)
                    #:units (hasheq 'scv 19 'reaper 6 'hellion 2)
                    #:owm (mk-owm-summary #:frame 4480 #:enemy-race 'Terran #:confirmed-bases 2)
                    #:override-playbook (lookup-playbook-by-id 'tvt-proxy-2rax-reaper))))
  (check-true (and (not (eq? (macro-step-output-posture out-tc200) 'cheese-commit))
                   (>= (macro-step-output-target-bases out-tc200) 2)
                   (or (orders-have-sym? (macro-step-output-orders out-tc200) 'command-center)
                       (reservations-have-sym? (macro-step-output-reservations out-tc200) 'command-center)))
              "w34-c3: TC cheese-commit transitions out of B*=1 at 200s when enemy Natural is alive"))

(let ()
  ;; (w34-d) ZvZ >=19w RoachWarren unlock, Larva 100G Roach reserve, Glial ROI, WP<=2 & Obs<=2/3+448f backoff
  (define st-zvz (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-zvz #t)
  (define owm-zvz-rush
    (mk-owm-summary #:frame 4200 #:enemy-race 'Zerg #:confirmed-bases 2 #:believed-army-sup 16
                    #:believed-army-val 900 #:imminent-sup 8 #:known-units (hasheq 'zergling 12 'roach 6)))
  (define fp-zvz-rush
    (build-frame-perception
     4200 (list (mk-fp-unit 1 'drone 32.0 32.0) (mk-fp-unit 2 'zergling 48.0 32.0))
     (list (mk-fp-unit 10 'hatchery 32.0 32.0 #:hp 1500.0 #:max-hp 1500.0)
           (mk-fp-unit 11 'hatchery 52.0 32.0 #:hp 1500.0 #:max-hp 1500.0))
     (list (mk-fp-unit 901 'roach 66.0 34.0) (mk-fp-unit 902 'roach 67.0 34.0))
     '() #:race 'Zerg #:minerals 220 #:vespene 110 #:supply-used 34 #:supply-cap 52))
  (define out-rw19
    (step-macro-engine! st-zvz
     (mk-step-input #:frame 4200 #:race 'Zerg #:enemy-race 'Zerg #:minerals 220 #:gas 110
                    #:supply-used 34 #:supply-cap 52 #:larva-count 4 #:mineral-harvesters 18 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'hatchery 2 'extractor 1 'spawning-pool 1)
                    #:open-slots (hasheq 'worker 18 'larva 4)
                    #:units (hasheq 'drone 21 'queen 2 'zergling 10 'overlord 3)
                    #:researched-upgrades '(metabolic-boost) #:perception fp-zvz-rush #:owm owm-zvz-rush)))
  (define out-larva-res
    (step-macro-engine! st-zvz
     (mk-step-input #:frame 4300 #:race 'Zerg #:enemy-race 'Zerg #:minerals 60 #:gas 120
                    #:supply-used 36 #:supply-cap 52 #:larva-count 4 #:mineral-harvesters 18 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'hatchery 2 'extractor 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1)
                    #:open-slots (hasheq 'worker 18 'larva 4)
                    #:units (hasheq 'drone 21 'queen 2 'overlord 3)
                    #:researched-upgrades '(metabolic-boost) #:perception fp-zvz-rush #:owm owm-zvz-rush)))
  (define st-glial (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-glial #t)
  (define out-glial
    (step-macro-engine! st-glial
     (mk-step-input #:frame 5200 #:race 'Zerg #:enemy-race 'Zerg #:minerals 320 #:gas 220
                    #:supply-used 48 #:supply-cap 68 #:larva-count 1 #:mineral-harvesters 20 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'extractor 2 'spawning-pool 1 'roach-warren 1 'baneling-nest 1)
                    #:open-slots (hasheq 'worker 20 'larva 1 'roach-warren 1)
                    #:units (hasheq 'drone 26 'queen 2 'roach 6 'overseer 1 'overlord 4)
                    #:researched-upgrades '(metabolic-boost)
                    #:owm (mk-owm-summary #:frame 5200 #:enemy-race 'Zerg #:confirmed-bases 2
                                          #:believed-army-sup 10 #:believed-army-val 600 #:imminent-sup 4
                                          #:known-units (hasheq 'roach 6)))))
  (check-true (and (or (orders-have-sym? (macro-step-output-orders out-rw19) 'roach-warren)
                       (reservations-have-sym? (macro-step-output-reservations out-rw19) 'roach-warren))
                   (not (orders-have-sym? (macro-step-output-orders out-larva-res) 'zergling))
                   (reservations-have-sym? (macro-step-output-reservations out-larva-res) 'roach)
                   (or (orders-have-sym? (macro-step-output-orders out-glial) 'glial-reconstitution)
                       (reservations-have-sym? (macro-step-output-reservations out-glial) 'glial-reconstitution)))
              "w34-d1..d3: ZvZ 21w unlocks RoachWarren, 60M/120G locks out Ling Zeno-drain for Roach, and Glial fires")

  (define st-wp (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-wp #t)
  (define out-wp
    (step-macro-engine! st-wp
     (mk-step-input #:frame 12000 #:race 'Protoss #:enemy-race 'Zerg #:minerals 1400 #:gas 900
                    #:supply-used 140 #:supply-cap 200 #:mineral-harvesters 56 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'nexus 4 'pylon 14 'assimilator 6 'warp-gate 10 'cybernetics-core 1 'robotics-facility 4)
                    #:open-slots (hasheq 'worker 56 'townhall-any 4 'warp-gate 10 'robotics-facility 4)
                    #:units (hasheq 'probe 74 'stalker 14 'immortal 4 'observer 2 'warp-prism 1)
                    #:researched-upgrades '(warp-gate-research))))
  (define st-obs-cd (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-obs-cd #t)
  (define owm-cloak
    (mk-owm-summary #:frame 10000 #:enemy-race 'Protoss #:confirmed-bases 3 #:req-det? #t
                    #:known-bldgs (hasheq 'dark-shrine 1) #:known-units (hasheq 'dark-templar 2)))
  (define fp-obs-cd
    (build-frame-perception
     10700 (list (mk-fp-unit 1 'stalker 50.0 50.0)) (list (mk-fp-unit 10 'nexus 32.0 32.0))
     (list (mk-fp-unit 901 'dark-templar 60.0 50.0 #:hp 40.0 #:max-hp 40.0 #:cloak 1))
     '() #:race 'Protoss #:minerals 950 #:vespene 350 #:supply-used 90 #:supply-cap 130))
  (define rdy-obs-cd
    (hasheq 'nexus 4 'pylon 10 'assimilator 6 'warp-gate 6 'cybernetics-core 1
            'twilight-council 1 'forge 1 'robotics-facility 2))
  (void (step-macro-engine! st-obs-cd
         (mk-step-input #:frame 10000 #:race 'Protoss #:enemy-race 'Protoss #:minerals 950 #:gas 350
                        #:supply-used 90 #:supply-cap 130 #:mineral-harvesters 40 #:gas-harvesters 12
                        #:ready-bldgs rdy-obs-cd #:open-slots (hasheq 'robotics-facility 2)
                        #:units (hasheq 'probe 52 'stalker 14 'observer 2)
                        #:researched-upgrades '(warp-gate-research) #:perception fp-obs-cd #:owm owm-cloak)))
  (define out-obs-200
    (step-macro-engine! st-obs-cd
     (mk-step-input #:frame 10200 #:race 'Protoss #:enemy-race 'Protoss #:minerals 950 #:gas 350
                    #:supply-used 90 #:supply-cap 130 #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs rdy-obs-cd #:open-slots (hasheq 'robotics-facility 2)
                    #:units (hasheq 'probe 52 'stalker 14 'observer 0) #:produced-units (hasheq 'observer 2)
                    #:researched-upgrades '(warp-gate-research) #:perception fp-obs-cd #:owm owm-cloak)))
  (define out-obs-700
    (step-macro-engine! st-obs-cd
     (mk-step-input #:frame 10700 #:race 'Protoss #:enemy-race 'Protoss #:minerals 950 #:gas 350
                    #:supply-used 90 #:supply-cap 130 #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs rdy-obs-cd #:open-slots (hasheq 'robotics-facility 2)
                    #:units (hasheq 'probe 52 'stalker 14 'observer 0) #:produced-units (hasheq 'observer 2)
                    #:researched-upgrades '(warp-gate-research) #:perception fp-obs-cd #:owm owm-cloak)))
  (define out-obs-1300
    (step-macro-engine! st-obs-cd
     (mk-step-input #:frame 11300 #:race 'Protoss #:enemy-race 'Protoss #:minerals 950 #:gas 350
                    #:supply-used 90 #:supply-cap 130 #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs rdy-obs-cd #:open-slots (hasheq 'robotics-facility 2)
                    #:units (hasheq 'probe 52 'stalker 14 'observer 0) #:produced-units (hasheq 'observer 2)
                    #:researched-upgrades '(warp-gate-research) #:perception fp-obs-cd #:owm owm-cloak)))
  (check-true (and (<= (+ 1 (orders-count-for-sym (macro-step-output-orders out-wp) 'warp-prism)) 2)
                   (= (orders-count-for-sym (macro-step-output-orders out-wp) 'observer) 0)
                   (not (orders-have-sym? (macro-step-output-orders out-obs-200) 'observer))
                   (not (orders-have-sym? (macro-step-output-orders out-obs-700) 'observer))
                   (orders-have-sym? (macro-step-output-orders out-obs-1300) 'observer))
              "w34-d4..d5: Warp Prisms cap at <=2, non-cloak Observers cap at <=2, and 2+ Observer deaths hold 1008f backoff"))

(let ()
  ;; (w35-a..b) >450G idle Robo 275M Immortal headroom ahead of Step 4/5 infra + unscouted PvP B*=3 gate
  (define st-robo-save (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-robo-save #t)
  (define owm-blind-pvp
    (mk-owm-summary #:frame 6832 #:enemy-race 'Protoss #:confirmed-bases 1
                    #:believed-army-sup 18 #:believed-army-val 1350 #:imminent-sup 10
                    #:known-units (hasheq 'stalker 8)))
  (define rdy-pvp-2b
    (hasheq 'nexus 2 'pylon 5 'assimilator 3 'warp-gate 2 'cybernetics-core 1 'robotics-facility 1))
  (define out-robo-220m
    (step-macro-engine! st-robo-save
     (mk-step-input #:frame 6832 #:race 'Protoss #:enemy-race 'Protoss #:minerals 220 #:gas 547
                    #:supply-used 54 #:supply-cap 78 #:mineral-harvesters 29 #:gas-harvesters 9
                    #:ready-bldgs rdy-pvp-2b
                    #:open-slots (hasheq 'worker 29 'townhall-any 0 'warp-gate 2 'robotics-facility 1)
                    #:units (hasheq 'probe 38 'stalker 6 'sentry 1 'observer 1)
                    #:researched-upgrades '(warp-gate-research) #:owm owm-blind-pvp)))
  (define st-robo-train (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-robo-train #t)
  (define out-robo-300m
    (step-macro-engine! st-robo-train
     (mk-step-input #:frame 6832 #:race 'Protoss #:enemy-race 'Protoss #:minerals 300 #:gas 547
                    #:supply-used 54 #:supply-cap 78 #:mineral-harvesters 29 #:gas-harvesters 9
                    #:ready-bldgs rdy-pvp-2b
                    #:open-slots (hasheq 'worker 29 'townhall-any 0 'warp-gate 2 'robotics-facility 1)
                    #:units (hasheq 'probe 38 'stalker 6 'sentry 1 'observer 1)
                    #:researched-upgrades '(warp-gate-research) #:owm owm-blind-pvp)))
  (define st-pvp-28s (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-pvp-28s #t)
  (define out-pvp-28sup
    (step-macro-engine! st-pvp-28s
     (mk-step-input #:frame 6832 #:race 'Protoss #:enemy-race 'Protoss #:minerals 500 #:gas 200
                    #:supply-used 68 #:supply-cap 94 #:mineral-harvesters 29 #:gas-harvesters 9
                    #:ready-bldgs rdy-pvp-2b
                    #:open-slots (hasheq 'worker 29 'townhall-any 0 'warp-gate 2 'robotics-facility 0)
                    #:units (hasheq 'probe 38 'stalker 11 'immortal 2 'observer 1)
                    #:researched-upgrades '(warp-gate-research) #:owm owm-blind-pvp)))
  (check-true (and (= (macro-step-output-target-bases out-robo-220m) 2)
                   (not (orders-have-sym? (macro-step-output-orders out-robo-220m) 'nexus))
                   (not (orders-have-sym? (macro-step-output-orders out-robo-220m) 'gateway))
                   (not (orders-have-sym? (macro-step-output-orders out-robo-220m) 'forge))
                   (reservations-have-sym? (macro-step-output-reservations out-robo-220m) 'immortal)
                   (orders-have-sym? (macro-step-output-orders out-robo-300m) 'immortal)
                   (>= (macro-step-output-target-bases out-pvp-28sup) 3))
              "w35-a..b: >450G idle Robo reserves/trains Immortal ahead of Step 4/5 infra, and unscouted PvP holds B*=2 until >=28 army supply"))

(let ()
  ;; (w35-c) #:placement 'proxy Gateway waits for warping proxy Pylon instead of falling back 78t to Main
  (define pb-p4g (lookup-playbook-by-id 'pvt-proxy-4gate-zealot-stalker))
  (define bldgs-warping
    (list (mk-fp-unit 10 'nexus 46.0 52.0 #:hp 1000.0 #:max-hp 1000.0 #:build-progress 1.0)
          (mk-fp-unit 11 'pylon 46.0 56.0 #:hp 200.0 #:max-hp 200.0 #:build-progress 1.0)
          (mk-fp-unit 12 'pylon 107.0 112.0 #:hp 100.0 #:max-hp 200.0 #:build-progress 0.50)))
  (define bldgs-ready
    (list (mk-fp-unit 10 'nexus 46.0 52.0 #:hp 1000.0 #:max-hp 1000.0 #:build-progress 1.0)
          (mk-fp-unit 11 'pylon 46.0 56.0 #:hp 200.0 #:max-hp 200.0 #:build-progress 1.0)
          (mk-fp-unit 12 'pylon 107.0 112.0 #:hp 200.0 #:max-hp 200.0 #:build-progress 1.0)))
  (define-values (wx wy)
    (solve-pro-simcity-layout-placement 'gateway 'Protoss 107.0 112.0 120.0 124.0
                                        #:enemy-x 140.0 #:enemy-y 140.0
                                        #:ally-bldgs bldgs-warping
                                        #:frame 1380 #:enemy-race 'Terran #:placement-dir 'proxy))
  (define-values (rx ry)
    (solve-pro-simcity-layout-placement 'gateway 'Protoss 107.0 112.0 120.0 124.0
                                        #:enemy-x 140.0 #:enemy-y 140.0
                                        #:ally-bldgs bldgs-ready
                                        #:frame 1700 #:enemy-race 'Terran #:placement-dir 'proxy))
  (define fp-warping
    (build-frame-perception 1380 (list (mk-fp-unit 1 'probe 106.0 111.0)) bldgs-warping '() '()
                            #:race 'Protoss #:minerals 300 #:vespene 0 #:supply-used 16 #:supply-cap 23))
  (define fp-ready
    (build-frame-perception 1700 (list (mk-fp-unit 1 'probe 106.0 111.0)) bldgs-ready '() '()
                            #:race 'Protoss #:minerals 450 #:vespene 0 #:supply-used 16 #:supply-cap 31))
  (define proxy-anchors
    (hasheq 'main (cons 46.0 52.0) 'natural (cons 66.0 56.0) 'proxy (cons 107.0 112.0)))
  (define out-proxy-wait
    (step-macro-engine! (make-macro-engine-state)
     (mk-step-input #:frame 1380 #:race 'Protoss #:enemy-race 'Terran #:minerals 300 #:gas 0
                    #:supply-used 16 #:supply-cap 23 #:pending-supply 8 #:mineral-harvesters 16 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 1) #:total-bldgs (hasheq 'nexus 1 'pylon 2)
                    #:units (hasheq 'probe 16) #:perception fp-warping
                    #:override-playbook pb-p4g #:anchors-xy proxy-anchors)))
  (define out-proxy-rdy
    (step-macro-engine! (make-macro-engine-state)
     (mk-step-input #:frame 1700 #:race 'Protoss #:enemy-race 'Terran #:minerals 450 #:gas 0
                    #:supply-used 16 #:supply-cap 31 #:mineral-harvesters 16 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 2) #:total-bldgs (hasheq 'nexus 1 'pylon 2)
                    #:units (hasheq 'probe 16) #:perception fp-ready
                    #:override-playbook pb-p4g #:anchors-xy proxy-anchors)))
  (define gw-ord (findf (lambda (o) (eq? (macro-order-sym o) 'gateway)) (macro-step-output-orders out-proxy-rdy)))
  (check-true (and (not wx) (not wy)
                   (real? rx) (real? ry)
                   (<= (sqrt (+ (sqr (- rx 107.0)) (sqr (- ry 112.0)))) 8.0)
                   (not (orders-have-sym? (macro-step-output-orders out-proxy-wait) 'gateway))
                   (reservations-have-sym? (macro-step-output-reservations out-proxy-wait) 'gateway)
                   (macro-order? gw-ord)
                   (eq? (macro-order-placement-directive gw-ord) 'proxy))
              "w35-c: #:placement 'proxy Gateway defers until proxy Pylon completes and places at proxy, never 78t back in Main"))

;; (w36-a) #5180759 200/200 Zerg vs FactoryFlying morphs Drones to Spore/Spine (preserving last 4 Hydras), then trains Corruptor/Muta at 196/200!
(let ()
  (define fp-fly
    (build-frame-perception 18000
     (list (mk-fp-unit 1 'drone 32.0 32.0) (mk-fp-unit 2 'hydralisk 50.0 50.0))
     (list (mk-fp-unit 10 'hive 32.0 32.0) (mk-fp-unit 11 'spawning-pool 35.0 32.0) (mk-fp-unit 12 'spire 35.0 35.0)
           (mk-fp-unit 13 'hatchery 52.0 32.0) (mk-fp-unit 14 'hatchery 72.0 32.0))
     (list (mk-fp-unit 900 'factory-flying 140.0 140.0 #:flying? #t))
     (list (hash-set (mk-fp-unit 501 'mineral-field 28.0 32.0) 'mineral-contents 1500)
           (hash-set (mk-fp-unit 502 'mineral-field 48.0 32.0) 'mineral-contents 1500)
           (hash-set (mk-fp-unit 503 'mineral-field 68.0 32.0) 'mineral-contents 1500))
     #:race 'Zerg #:minerals 750 #:vespene 450 #:supply-used 200 #:supply-cap 200))
  (define owm-fly
    (mk-owm-summary #:frame 18000 #:enemy-race 'Terran #:confirmed-bases 0
                    #:believed-army-sup 0 #:believed-army-val 0 #:imminent-sup 0
                    #:known-bldgs (hasheq 'factory-flying 1)))
  (define st-al (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-al #t)
  (define rdy-z-max
    (hasheq 'hatchery 3 'hive 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1
            'lurker-den 1 'spire 1 'infestation-pit 1 'extractor 8))
  (define out-al-200
    (step-macro-engine! st-al
     (mk-step-input #:frame 18000 #:race 'Zerg #:enemy-race 'Terran #:minerals 750 #:gas 450
                    #:supply-used 200 #:supply-cap 200 #:larva-count 4
                    #:mineral-harvesters 52 #:gas-harvesters 16 #:ready-bldgs rdy-z-max
                    #:units (hasheq 'drone 68 'queen 5 'roach 30 'hydralisk 4 'lurker 8)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines muscular-augments)
                    #:perception fp-fly #:owm owm-fly)))
  (define out-al-196
    (step-macro-engine! st-al
     (mk-step-input #:frame 18016 #:race 'Zerg #:enemy-race 'Terran #:minerals 450 #:gas 450
                    #:supply-used 196 #:supply-cap 200 #:larva-count 4
                    #:mineral-harvesters 48 #:gas-harvesters 16 #:ready-bldgs rdy-z-max
                    #:units (hasheq 'drone 64 'queen 5 'roach 30 'hydralisk 4 'lurker 8)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines muscular-augments)
                    #:perception fp-fly #:owm owm-fly)))
  (define ords-200 (macro-step-output-orders out-al-200))
  (define ords-196 (macro-step-output-orders out-al-196))
  (check-true (and (>= (+ (orders-count-for-sym ords-200 'spore-crawler)
                          (orders-count-for-sym ords-200 'spine-crawler))
                       2)
                   (not (orders-have-sym? ords-200 'lurker))
                   (or (orders-have-sym? ords-196 'corruptor) (orders-have-sym? ords-196 'mutalisk))
                   (not (orders-have-sym? ords-196 'drone))
                   (not (orders-have-sym? ords-196 'roach))
                   (not (orders-have-sym? ords-196 'lurker)))
              "w36-a: 200/200 Zerg vs FactoryFlying morphs >=2 Drones to Spore/Spine, preserves last 4 Hydras, and trains Corruptor/Muta at 196/200"))

;; (w36-b) ZvZ open-Evo +1 + Glial/Hooks fire at 40w without 325..375G deadlock while Hydra/Lurker Den holds until >=44w
(let ()
  (define owm-zvz
    (mk-owm-summary #:frame 7600 #:enemy-race 'Zerg #:confirmed-bases 3
                    #:believed-army-sup 22 #:believed-army-val 1150 #:imminent-sup 14
                    #:known-units (hasheq 'roach 8 'zergling 14)))
  (define st-zvz1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-zvz1 #t)
  (define out-zvz1
    (step-macro-engine! st-zvz1
     (mk-step-input #:frame 7600 #:race 'Zerg #:enemy-race 'Zerg #:minerals 660 #:gas 260
                    #:supply-used 76 #:supply-cap 102 #:larva-count 3
                    #:mineral-harvesters 31 #:gas-harvesters 9
                    #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                          'baneling-nest 1 'evolution-chamber 1 'extractor 3)
                    #:units (hasheq 'drone 40 'queen 3 'roach 8 'baneling 6 'zergling 8)
                    #:produced-units (hasheq 'baneling 6 'roach 8)
                    #:researched-upgrades '(metabolic-boost)
                    #:owm owm-zvz)))
  (define st-zvz2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-zvz2 #t)
  (define out-zvz2
    (step-macro-engine! st-zvz2
     (mk-step-input #:frame 8400 #:race 'Zerg #:enemy-race 'Zerg #:minerals 420 #:gas 165
                    #:supply-used 80 #:supply-cap 106 #:larva-count 2
                    #:mineral-harvesters 31 #:gas-harvesters 9
                    #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                          'baneling-nest 1 'evolution-chamber 1 'extractor 3)
                    #:units (hasheq 'drone 40 'queen 3 'roach 8 'baneling 6 'zergling 8)
                    #:produced-units (hasheq 'baneling 6 'roach 8)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution)
                    #:pending-upgrades '(zerg-missile-weapons-1)
                    #:owm owm-zvz)))
  (define ords-z1 (macro-step-output-orders out-zvz1))
  (define ords-z2 (macro-step-output-orders out-zvz2))
  (check-true (and (or (orders-have-sym? ords-z1 'zerg-missile-weapons-1)
                       (orders-have-sym? ords-z1 'zerg-ground-armor-1))
                   (or (orders-have-sym? ords-z1 'glial-reconstitution)
                       (orders-have-sym? ords-z1 'centrifical-hooks))
                   (orders-have-sym? ords-z2 'centrifical-hooks)
                   (not (orders-have-sym? ords-z1 'hydralisk-den))
                   (not (orders-have-sym? ords-z1 'lurker-den)))
              "w36-b: ZvZ at 40w fires open-Evo +1 + Glial/Hooks without 325..375G deadlock and holds Hydra/Lurker Den until >=44w"))

;; (w36-c) 2-base 48w Terran under defend-rush researches Armory/EBay upgrades and rebuilds sniped Engineering Bay
(let ()
  (define fp-t-2b
    (build-frame-perception 9800
     (append (list (mk-fp-unit 1 'scv 32.0 32.0)
                   (mk-fp-unit 30 'siege-tank 49.0 32.0)
                   (mk-fp-unit 31 'siege-tank 49.5 32.0))
             (for/list ([m (in-range 12)])
               (mk-fp-unit (+ 2 m) 'marine (+ 50.0 (* 0.2 m)) 32.0)))
     (list (mk-fp-unit 10 'orbital-command 32.0 32.0) (mk-fp-unit 11 'orbital-command 52.0 32.0)
           (mk-fp-unit 12 'bunker 56.0 32.0) (mk-fp-unit 13 'barracks 42.0 33.0)
           (hash-set (mk-fp-unit 14 'refinery 29.0 32.0) 'vespene-contents 1400)
           (hash-set (mk-fp-unit 15 'refinery 55.0 32.0) 'vespene-contents 1400)
           (hash-set (mk-fp-unit 16 'refinery 29.0 35.0) 'vespene-contents 1400)
           (hash-set (mk-fp-unit 17 'refinery 55.0 35.0) 'vespene-contents 1400))
     (for/list ([i (in-range 12)])
       (mk-fp-unit (+ 900 i) 'roach (+ 68.0 (* 0.3 i)) 32.0 #:hp 145.0 #:max-hp 145.0))
     (list (hash-set (mk-fp-unit 601 'mineral-field 28.0 32.0) 'mineral-contents 1500)
           (hash-set (mk-fp-unit 602 'mineral-field 48.0 32.0) 'mineral-contents 1500))
     #:race 'Terran #:minerals 460 #:vespene 280 #:supply-used 106 #:supply-cap 134))
  (define owm-t-2b
    (mk-owm-summary #:frame 9800 #:enemy-race 'Zerg #:confirmed-bases 3
                    #:believed-army-sup 42 #:believed-army-val 2100 #:imminent-sup 30
                    #:known-units (hasheq 'roach 16 'ravager 3)))
  (define st-t1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-t1 #t)
  (define out-t-upg
    (step-macro-engine! st-t1
     (mk-step-input #:frame 9800 #:race 'Terran #:enemy-race 'Zerg #:minerals 460 #:gas 280
                    #:supply-used 106 #:supply-cap 134 #:mineral-harvesters 36 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 10 'refinery 4 'bunker 1
                                          'barracks 4 'barracks-techlab 1 'barracks-reactor 3
                                          'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                          'engineering-bay 1 'armory 1)
                    #:units (hasheq 'scv 48 'marine 18 'marauder 4 'siege-tank 3 'medivac 2)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells terran-infantry-weapons-1)
                    #:perception fp-t-2b #:owm owm-t-2b)))
  (define st-t2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-t2 #t)
  (define out-t-ebay
    (step-macro-engine! st-t2
     (mk-step-input #:frame 9800 #:race 'Terran #:enemy-race 'Zerg #:minerals 620 #:gas 180
                    #:supply-used 106 #:supply-cap 134 #:mineral-harvesters 36 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 10 'refinery 4 'bunker 1
                                          'barracks 4 'barracks-techlab 1 'barracks-reactor 3
                                          'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1 'armory 1)
                    #:units (hasheq 'scv 48 'marine 18 'marauder 4 'siege-tank 3 'medivac 2)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells)
                    #:perception fp-t-2b #:owm owm-t-2b)))
  (define ords-tu (macro-step-output-orders out-t-upg))
  (check-true (and (eq? (macro-step-output-posture out-t-upg) 'defend-rush)
                   (or (orders-have-sym? ords-tu 'terran-infantry-weapons-2)
                       (orders-have-sym? ords-tu 'terran-infantry-armor-1)
                       (orders-have-sym? ords-tu 'terran-vehicle-weapons-1))
                   (orders-have-sym? (macro-step-output-orders out-t-ebay) 'engineering-bay))
              "w36-c: 2-base 48w Terran under defend-rush researches Armory/EBay upgrades and rebuilds missing Engineering Bay"))

;; (w36-d) ZvT 8 Medivacs + Bio-Tank avoids Muta/Corruptor pivot + Overseer 1008f multi-death backoff + PvP pure-ground/HT gates
(let ()
  (define owm-zvt-bt
    (mk-owm-summary #:frame 13200 #:enemy-race 'Terran #:confirmed-bases 3 #:req-aa? #t
                    #:believed-army-sup 68 #:believed-army-val 4200 #:imminent-sup 42
                    #:known-bldgs (hasheq 'barracks 5 'factory 2 'starport 2)
                    #:known-units (hasheq 'marine 18 'marauder 6 'siege-tank-sieged 5 'medivac 8)))
  (define st-bt (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-bt #t)
  (define out-bt
    (step-macro-engine! st-bt
     (mk-step-input #:frame 13200 #:race 'Zerg #:enemy-race 'Terran #:minerals 650 #:gas 420
                    #:supply-used 132 #:supply-cap 170 #:larva-count 5
                    #:mineral-harvesters 48 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'hatchery 3 'hive 1 'spawning-pool 1 'roach-warren 1
                                          'baneling-nest 1 'hydralisk-den 1 'lurker-den 1 'spire 1
                                          'infestation-pit 1 'evolution-chamber 2 'extractor 8)
                    #:units (hasheq 'drone 64 'queen 5 'zergling 20 'baneling 8 'hydralisk 8 'lurker 2 'overseer 2)
                    #:researched-upgrades '(metabolic-boost centrifical-hooks grooved-spines muscular-augments
                                            zerg-melee-weapons-1 zerg-melee-weapons-2 zerg-ground-armor-1 zerg-ground-armor-2)
                    #:owm owm-zvt-bt)))
  (define ords-bt (macro-step-output-orders out-bt))
  (define mix-bt (macro-step-output-comp-mix out-bt))
  (check-true (and (< (+ (hash-ref mix-bt 'mutalisk 0.0) (hash-ref mix-bt 'corruptor 0.0)) 0.15)
                   (not (orders-have-sym? ords-bt 'mutalisk))
                   (not (orders-have-sym? ords-bt 'corruptor))
                   (or (orders-have-sym? ords-bt 'lurker)
                       (orders-have-sym? ords-bt 'viper)
                       (orders-have-sym? ords-bt 'seismic-spines)))
              "w36-d1: ZvT vs 8 Medivacs + Bio/5 Tanks avoids Muta/Corruptor pivot and prioritizes Lurker/Viper/Seismic Spines"))

(let ()
  ;; Overseer 1008f multi-death backoff + PvP pure-ground Stargate/2nd-T3/solo-HT/Glaives gates
  (define st-ovs (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-ovs #t)
  (define owm-cloak-z
    (mk-owm-summary #:frame 10000 #:enemy-race 'Terran #:confirmed-bases 3 #:req-det? #t
                    #:known-bldgs (hasheq 'ghost-academy 1) #:known-units (hasheq 'ghost 2)))
  (define rdy-ovs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1 'spire 1 'extractor 8))
  (void (step-macro-engine! st-ovs
         (mk-step-input #:frame 10000 #:race 'Zerg #:enemy-race 'Terran #:minerals 600 #:gas 350
                        #:supply-used 96 #:supply-cap 130 #:larva-count 2 #:mineral-harvesters 42 #:gas-harvesters 12
                        #:ready-bldgs rdy-ovs
                        #:units (hasheq 'drone 54 'roach 16 'overlord 8 'overseer 2) #:owm owm-cloak-z)))
  (define out-ovs-200
    (step-macro-engine! st-ovs
     (mk-step-input #:frame 10200 #:race 'Zerg #:enemy-race 'Terran #:minerals 600 #:gas 350
                    #:supply-used 96 #:supply-cap 130 #:larva-count 2 #:mineral-harvesters 42 #:gas-harvesters 12
                    #:ready-bldgs rdy-ovs
                    #:units (hasheq 'drone 54 'roach 16 'overlord 8 'overseer 0) #:produced-units (hasheq 'overseer 2) #:owm owm-cloak-z)))
  (define out-ovs-700
    (step-macro-engine! st-ovs
     (mk-step-input #:frame 10700 #:race 'Zerg #:enemy-race 'Terran #:minerals 600 #:gas 350
                    #:supply-used 96 #:supply-cap 130 #:larva-count 2 #:mineral-harvesters 42 #:gas-harvesters 12
                    #:ready-bldgs rdy-ovs
                    #:units (hasheq 'drone 54 'roach 16 'overlord 8 'overseer 0) #:produced-units (hasheq 'overseer 2) #:owm owm-cloak-z)))
  (define out-ovs-1300
    (step-macro-engine! st-ovs
     (mk-step-input #:frame 11300 #:race 'Zerg #:enemy-race 'Terran #:minerals 600 #:gas 350
                    #:supply-used 96 #:supply-cap 130 #:larva-count 2 #:mineral-harvesters 42 #:gas-harvesters 12
                    #:ready-bldgs rdy-ovs
                    #:units (hasheq 'drone 54 'roach 16 'overlord 8 'overseer 0) #:produced-units (hasheq 'overseer 2) #:owm owm-cloak-z)))
  (define st-pvp (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-pvp #t)
  (define out-pvp-ht
    (step-macro-engine! st-pvp
     (mk-step-input #:frame 9000 #:race 'Protoss #:enemy-race 'Protoss #:minerals 520 #:gas 180
                    #:supply-used 84 #:supply-cap 114 #:mineral-harvesters 32 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 8 'assimilator 4 'warp-gate 2 'cybernetics-core 1
                                          'robotics-facility 1 'twilight-council 1 'templar-archive 1)
                    #:units (hasheq 'probe 44 'stalker 8 'immortal 3 'adept 3 'observer 1)
                    #:researched-upgrades '(warp-gate-research blink charge)
                    #:pending-upgrades '(psi-storm) #:in-progress-etas-sec (hasheq 'psi-storm 60.0)
                    #:owm (mk-owm-summary #:frame 9000 #:enemy-race 'Protoss #:confirmed-bases 2
                                          #:known-units (hasheq 'stalker 8 'immortal 3 'zealot 6)))))
  (define ords-pvp (macro-step-output-orders out-pvp-ht))
  (check-true (and (not (orders-have-sym? (macro-step-output-orders out-ovs-200) 'overseer))
                   (not (orders-have-sym? (macro-step-output-orders out-ovs-700) 'overseer))
                   (orders-have-sym? (macro-step-output-orders out-ovs-1300) 'overseer)
                   (not (orders-have-sym? ords-pvp 'stargate))
                   (not (orders-have-sym? ords-pvp 'robotics-bay))
                   (not (orders-have-sym? ords-pvp 'resonating-glaives))
                   (not (orders-have-sym? ords-pvp 'high-templar)))
              "w36-d2: Overseer holds 1008f multi-death backoff, and PvP blocks pure-ground Stargate/2nd-T3/Glaives & solo pre-Storm HT"))

;; =============================================================================
;; 18. Wave 37 Regressions: Weaponless Flyer Air-Share, Zerg Non-Evo Upgs & Comp,
;;     Anti-BC Starport/Turret Scaling, & Protoss 1st-T3 / Empty-Fleet Air Guard
;; =============================================================================
(let ()
  ;; (w37-a) 2 enemy Observers produce 0.0 air-share, keep Bio prior intact, and trigger 0 Viking/Starport spam
  (define owm-obs-only
    (mk-owm-summary #:frame 13440 #:enemy-race 'Protoss #:confirmed-bases 3
                    #:unaccounted-min 0 #:unaccounted-gas 0 #:believed-army-sup 0 #:believed-army-val 0
                    #:known-bldgs (hasheq 'nexus 3 'gateway 8 'robotics-facility 1)
                    #:known-units (hasheq 'observer 2 'observer-siege-mode 1 'warp-prism 1)))
  (define sig-obs-only (owm-build-control-signals owm-obs-only))
  (check-true (<= (owm-signals-enemy-air-share sig-obs-only) 1e-6)
              "w37-a1: Weaponless Observers + Warp Prism produce 0.0 OWM enemy-air-share")
  (define st-tvp-obs (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-tvp-obs #t)
  (define out-tvp-obs
    (step-macro-engine! st-tvp-obs
     (mk-step-input #:frame 13440 #:race 'Terran #:enemy-race 'Protoss #:minerals 520 #:gas 420
                    #:supply-used 76 #:supply-cap 110 #:mineral-harvesters 38 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 9 'refinery 4
                                          'barracks 1 'barracks-techlab 1 'factory 1 'starport 1 'starport-reactor 1)
                    #:units (hasheq 'scv 50 'marine 10 'marauder 4 'medivac 2)
                    #:researched-upgrades '(stimpack combat-shield)
                    #:owm owm-obs-only)))
  (define mix-tvp-obs (macro-step-output-comp-mix out-tvp-obs))
  (define ords-tvp-obs (macro-step-output-orders out-tvp-obs))
  (check-true (and (>= (+ (hash-ref mix-tvp-obs 'marine 0.0) (hash-ref mix-tvp-obs 'marauder 0.0)) 0.60)
                   (<= (hash-ref mix-tvp-obs 'viking-fighter 0.0) 0.06)
                   (not (orders-have-sym? ords-tvp-obs 'viking-fighter))
                   (not (orders-have-sym? ords-tvp-obs 'starport)))
              "w37-a2: 2 hovering Observers preserve Bio prior with 0 Viking lock and 0 extra Starports")

  ;; (w37-b) ZvP SeismicSpines/AdaptiveTalons with open Evo, <=4 Banelings vs Stalker/Immortal, 0 Mutas vs 12 Phoenixes, & Hive BroodLords
  (define owm-zvp-armored
    (mk-owm-summary #:frame 13800 #:enemy-race 'Protoss #:confirmed-bases 3 #:believed-army-sup 126 #:believed-army-val 10850
                    #:known-bldgs (hasheq 'nexus 3 'gateway 10 'robotics-facility 2 'stargate 1)
                    #:known-units (hasheq 'stalker 46 'immortal 8 'void-ray 1)))
  (define st-zvp-upg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-zvp-upg #t)
  (define out-zvp-upg
    (step-macro-engine! st-zvp-upg
     (mk-step-input #:frame 13800 #:race 'Zerg #:enemy-race 'Protoss #:minerals 260 #:gas 235
                    #:supply-used 138 #:supply-cap 170 #:larva-count 4 #:mineral-harvesters 50 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'hive 1 'hatchery 3 'extractor 6 'spawning-pool 1 'baneling-nest 1
                                          'roach-warren 1 'hydralisk-den 1 'lurker-den 1 'infestation-pit 1 'evolution-chamber 2)
                    #:units (hasheq 'drone 66 'queen 4 'zergling 24 'roach 10 'hydralisk 4 'lurker 3 'overlord 18)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines muscular-augments
                                            zerg-missile-weapons-1 zerg-ground-armor-1)
                    #:pending-upgrades '(zerg-ground-armor-2)
                    #:owm owm-zvp-armored)))
  (define ords-zvp-upg (macro-step-output-orders out-zvp-upg))
  (check-true (and (or (orders-have-sym? ords-zvp-upg 'seismic-spines)
                       (orders-have-sym? ords-zvp-upg 'adaptive-talons))
                   (<= (hash-ref (macro-step-output-comp-mix out-zvp-upg) 'baneling 0.0) 0.0401)
                   (not (orders-have-sym? ords-zvp-upg 'baneling)))
              "w37-b1: ZvP unlocks SeismicSpines/AdaptiveTalons despite open Evo + >5 upgs and morphs 0 pre-Hooks Banelings vs Stalker/Immortal")

  ;; Lurker #1-#4 morph unblocked when 1 VoidRay (<25% air) is present + Hive 4-base >=66w GreaterSpire -> BroodLord + 0 Mutas vs 12 Phoenixes
  (define st-zvp-bl (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-zvp-bl #t)
  (define out-zvp-bl
    (step-macro-engine! st-zvp-bl
     (mk-step-input #:frame 14600 #:race 'Zerg #:enemy-race 'Protoss #:minerals 480 #:gas 420
                    #:supply-used 132 #:supply-cap 170 #:larva-count 4 #:mineral-harvesters 50 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'hive 1 'hatchery 3 'extractor 6 'spawning-pool 1 'baneling-nest 1
                                          'roach-warren 1 'hydralisk-den 1 'lurker-den 1 'infestation-pit 1 'spire 1 'evolution-chamber 2)
                    #:units (hasheq 'drone 68 'queen 4 'zergling 20 'baneling 4 'hydralisk 4 'lurker 0 'overlord 18)
                    #:researched-upgrades '(metabolic-boost centrifical-hooks grooved-spines muscular-augments
                                            seismic-spines adaptive-talons zerg-missile-weapons-2 zerg-ground-armor-2)
                    #:owm owm-zvp-armored)))
  (define ords-zvp-bl (macro-step-output-orders out-zvp-bl))
  (check-true (and (orders-have-sym? ords-zvp-bl 'lurker)
                   (not (orders-have-sym? ords-zvp-bl 'baneling))
                   (>= (hash-ref (macro-step-output-comp-mix out-zvp-bl) 'brood-lord 0.0) 0.12)
                   (or (orders-have-sym? ords-zvp-bl 'greater-spire)
                       (reservations-have-sym? (macro-step-output-reservations out-zvp-bl) 'greater-spire)))
              "w37-b2: ZvP morphs Lurker #1-#4 vs 1 VoidRay, caps post-Hooks Banelings <= 4, and escalates Hive 4b 68w to GreaterSpire/BroodLord")

  (define st-zvp-phx (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-zvp-phx #t)
  (define out-zvp-phx
    (step-macro-engine! st-zvp-phx
     (mk-step-input #:frame 11200 #:race 'Zerg #:enemy-race 'Protoss #:minerals 680 #:gas 420
                    #:supply-used 108 #:supply-cap 144 #:larva-count 5 #:mineral-harvesters 44 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'extractor 5 'spawning-pool 1 'hydralisk-den 1 'spire 1)
                    #:units (hasheq 'drone 58 'queen 4 'roach 8 'overlord 15)
                    #:researched-upgrades '(metabolic-boost grooved-spines)
                    #:owm (mk-owm-summary #:frame 11200 #:enemy-race 'Protoss #:confirmed-bases 3 #:req-aa? #t
                                          #:believed-army-sup 36 #:believed-army-val 3600
                                          #:known-bldgs (hasheq 'stargate 2) #:known-units (hasheq 'phoenix 12 'zealot 6)))))
  (define ords-zvp-phx (macro-step-output-orders out-zvp-phx))
  (check-true (and (not (orders-have-sym? ords-zvp-phx 'mutalisk))
                   (not (reservations-have-sym? (macro-step-output-reservations out-zvp-phx) 'mutalisk))
                   (or (orders-have-sym? ords-zvp-phx 'corruptor)
                       (orders-have-sym? ords-zvp-phx 'hydralisk)
                       (reservations-have-sym? (macro-step-output-reservations out-zvp-phx) 'corruptor)
                       (reservations-have-sym? (macro-step-output-reservations out-zvp-phx) 'hydralisk)))
              "w37-b3: ZvP vs 12 Phoenixes suppresses Mutalisk completely and routes AA to Corruptor/Hydralisk")

  ;; (w37-c) TvT vs early Battlecruiser (< 42 SCVs): MissileTurrets + 2 Starports + 0 10-Rax bloat + bare SP#1 Viking #1 before Reactor
  (define owm-early-bc
    (mk-owm-summary #:frame 7400 #:enemy-race 'Terran #:confirmed-bases 2 #:req-aa? #t
                    #:believed-army-sup 14 #:believed-army-val 1100
                    #:known-bldgs (hasheq 'starport 1 'starport-techlab 1 'fusion-core 1)
                    #:known-units (hasheq 'battlecruiser 1 'marine 4)))
  (define tvt-post-pb
    (bo-playbook 'tvt-w37-post 'TvT 'Terran "Post Handoff" 'macro-3base "test"
                 '()
                 (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep)
                 '()
                 (bo-handoff-spec #t (hasheq 'marine 0.60 'siege-tank 0.25 'medivac 0.15) '() '(stimpack) 66 0.0 3)
                 #f))
  (define st-tvt-bc1 (make-macro-engine-state))
  (define out-tvt-bc1
    (step-macro-engine! st-tvt-bc1
     (mk-step-input #:frame 7400 #:race 'Terran #:enemy-race 'Terran #:minerals 640 #:gas 175
                    #:supply-used 62 #:supply-cap 94 #:mineral-harvesters 28 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 7 'refinery 2
                                          'barracks 3 'barracks-reactor 1 'barracks-techlab 1
                                          'factory 1 'starport 1 'engineering-bay 1)
                    #:units (hasheq 'scv 34 'marine 10 'siege-tank 1)
                    #:researched-upgrades '(stimpack)
                    #:owm owm-early-bc
                    #:override-playbook tvt-post-pb)))
  (define ords-tvt-bc1 (macro-step-output-orders out-tvt-bc1))
  (define resv-tvt-bc1 (macro-step-output-reservations out-tvt-bc1))
  (check-true (and (or (orders-have-sym? ords-tvt-bc1 'missile-turret)
                       (reservations-have-sym? resv-tvt-bc1 'missile-turret))
                   (or (orders-have-sym? ords-tvt-bc1 'starport)
                       (reservations-have-sym? resv-tvt-bc1 'starport))
                   (or (orders-have-sym? ords-tvt-bc1 'viking-fighter)
                       (reservations-have-sym? resv-tvt-bc1 'viking-fighter))
                   (not (orders-have-sym? ords-tvt-bc1 'starport-reactor))
                   (not (reservations-have-sym? resv-tvt-bc1 'starport-reactor))
                   (not (orders-have-sym? ords-tvt-bc1 'barracks)))
              "w37-c1: TvT <42 SCVs vs 1 BC builds MissileTurret + 2nd Starport + Viking #1 on bare SP#1 with 0 Barracks spam")
  (define inp-2sp-bc
    (mk-step-input #:frame 8200 #:race 'Terran #:enemy-race 'Terran #:minerals 300 #:gas 200
                   #:mineral-harvesters 30 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'orbital-command 2 'refinery 3 'barracks 3 'factory 1 'starport 2)
                   #:units (hasheq 'scv 38 'marine 12 'viking-fighter 2)
                   #:owm owm-early-bc))
  (define addons-2sp (plan-terran-addons! (make-resource-ledger inp-2sp-bc) inp-2sp-bc (hasheq 'viking-fighter 0.65 'marine 0.30 'raven 0.05) #t))
  (check-true (and (= (hash-ref addons-2sp 'starport-techlab 0) 1)
                   (= (hash-ref addons-2sp 'starport-reactor 0) 1))
              "w37-c2: 2 Starports vs Battlecruiser enforce 1 TechLab (Raven Matrix) + 1 Reactor (Vikings)")

  ;; (w37-d) Protoss 1st-T3 waits for Gateway backbone + 0-air-fleet blocks Air upgrades + unpowered/in-prog Forge/CyberCore dedup
  (define fp-unpow-p
    (build-frame-perception
     10400
     (list (mk-fp-unit 1 'probe 32.0 32.0))
     (list (mk-fp-unit 10 'nexus 32.0 32.0) (mk-fp-unit 11 'nexus 52.0 32.0) (mk-fp-unit 12 'nexus 72.0 32.0)
           (hash-set (mk-fp-unit 20 'cybernetics-core 35.0 32.0) 'powered? #f)
           (hash-set (mk-fp-unit 21 'forge 36.0 34.0) 'powered? #f)
           (hash-set (mk-fp-unit 22 'forge 38.0 34.0) 'build-progress 0.5))
     '() '() #:race 'Protoss #:minerals 450 #:vespene 320 #:supply-used 76 #:supply-cap 114))
  (define st-pvt-t3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-pvt-t3 #t)
  (define out-pvt-t3
    (step-macro-engine! st-pvt-t3
     (mk-step-input #:frame 10400 #:race 'Protoss #:enemy-race 'Terran #:minerals 450 #:gas 320
                    #:supply-used 76 #:supply-cap 114 #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 9 'assimilator 4 'warp-gate 2
                                          'twilight-council 1 'robotics-facility 1 'stargate 1)
                    #:total-bldgs (hasheq 'nexus 3 'pylon 9 'assimilator 4 'warp-gate 2
                                          'twilight-council 1 'robotics-facility 1 'stargate 1)
                    #:open-slots (hasheq 'worker 40 'townhall-any 3 'warp-gate 2 'gateway 2 'cybernetics-core 1)
                    #:units (hasheq 'probe 52 'stalker 6 'immortal 2 'zealot 4)
                    #:researched-upgrades '(warp-gate-research)
                    #:perception fp-unpow-p
                    #:owm (mk-owm-summary #:frame 10400 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:believed-army-sup 42 #:believed-army-val 2800
                                          #:known-bldgs (hasheq 'barracks 5 'factory 1 'starport 1)
                                          #:known-units (hasheq 'marine 18 'marauder 6 'siege-tank 2 'medivac 2)))))
  (define ords-pvt-t3 (macro-step-output-orders out-pvt-t3))
  (define resv-pvt-t3 (macro-step-output-reservations out-pvt-t3))
  (check-true (and (not (orders-have-sym? ords-pvt-t3 'templar-archive))
                   (not (orders-have-sym? ords-pvt-t3 'robotics-bay))
                   (not (orders-have-sym? ords-pvt-t3 'fleet-beacon))
                   (not (reservations-have-sym? resv-pvt-t3 'templar-archive))
                   (not (reservations-have-sym? resv-pvt-t3 'robotics-bay))
                   (not (orders-have-sym? ords-pvt-t3 'protoss-air-armor-1))
                   (not (orders-have-sym? ords-pvt-t3 'protoss-air-weapons-1))
                   (not (orders-have-sym? ords-pvt-t3 'cybernetics-core))
                   (not (orders-have-sym? ords-pvt-t3 'forge)))
              "w37-d1: Protoss on 2 WarpGates/3b gates 1st-T3, blocks 0-fleet Air upgrades, and deduplicates unpowered/in-prog CyberCore & Forges"))

;; =============================================================================
;; 19. Wave 38 Regressions: TvP Ghost EMP & Bio Retention, Zerg Hive Viper +
;;     BroodLord Siege-Breaker / Single-T3 / 190-Cap, Cloak Reactor-Lock, & 1b Anchor
;; =============================================================================
(let ()
  ;; (w38-a) TvP 5-Rax + 1-Fac Bio retains Marine/Marauder + Ghost (>= 0.14) vs Chargelot/Archon/HT & unlocks GhostAcademy at 48w
  (define tvp-pb-w38 (lookup-playbook-by-id 'TvP-REAPER-FE-3RAX-STIM))
  (define tvp-tc-w38 (bo-handoff-spec-tech-chain (bo-playbook-handoff tvp-pb-w38)))
  (check-true (and (pair? (memq 'ghost-academy tvp-tc-w38))
                   (pair? (memq 'armory (memq 'ghost-academy tvp-tc-w38))))
              "w38-a1: TvP-REAPER-FE-3RAX-STIM promotes ghost-academy ahead of armory in #:tech-chain")
  (define tvp-rdy-w38
    (hasheq 'command-center 3 'orbital-command 3 'barracks 5 'barracks-techlab 2 'barracks-reactor 3
            'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1 'engineering-bay 2 'armory 1))
  (define tvp-edist-w38 (hasheq 'zealot 24.0 'archon 4.0 'high-templar 3.0 'immortal 3.0))
  (define tvp-prior-w38
    (hasheq 'marine 0.40 'marauder 0.25 'medivac 0.15 'siege-tank 0.10 'viking-fighter 0.05 'ghost 0.05))
  (define tvp-inp-w38
    (mk-step-input #:frame 10560 #:race 'Terran #:enemy-race 'Protoss #:minerals 400 #:gas 250
                   #:supply-used 130 #:supply-cap 166 #:mineral-harvesters 36 #:gas-harvesters 12
                   #:ready-bldgs tvp-rdy-w38
                   #:units (hasheq 'scv 48 'marine 20 'marauder 10 'medivac 4 'siege-tank 3)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells terran-infantry-weapons-1 terran-infantry-armor-1)
                   #:owm (mk-owm-summary #:frame 10560 #:enemy-race 'Protoss #:confirmed-bases 3
                                         #:believed-army-sup 86 #:believed-army-val 5650
                                         #:known-units (hasheq 'zealot 24 'archon 4 'high-templar 3 'immortal 3))))
  (define tvp-sc-w38 (score-candidate-combat-units tvp-inp-w38 tvp-edist-w38 #:m-rate-sec 22.0 #:g-rate-sec 7.5))
  (define tvp-mix-w38 (compute-target-comp-mix 'Terran tvp-sc-w38 tvp-edist-w38 tvp-prior-w38))
  (check-true (and (>= (hash-ref tvp-mix-w38 'ghost 0.0) 0.14)
                   (>= (+ (hash-ref tvp-mix-w38 'marine 0.0) (hash-ref tvp-mix-w38 'marauder 0.0)) 0.40)
                   (= (hash-ref tvp-mix-w38 'hellbat 0.0) 0.0)
                   (= (hash-ref tvp-mix-w38 'hellion 0.0) 0.0)
                   (= (hash-ref tvp-mix-w38 'thor 0.0) 0.0))
              "w38-a2: TvP 5-Rax Bio achieves ghost >= 0.14 and retains Bio backbone without un-upgraded 1-Fac Mech eviction")
  (define st-tvp-ga (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-tvp-ga #t)
  (define out-tvp-ga (step-macro-engine! st-tvp-ga (struct-copy macro-step-input tvp-inp-w38 [override-playbook tvp-pb-w38])))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-tvp-ga) 'ghost-academy)
                  (reservations-have-sym? (macro-step-output-reservations out-tvp-ga) 'ghost-academy))
              "w38-a3: TvP on 3 bases at 48 SCVs auto-unlocks GhostAcademy against Chargelot/Archon/HT"))

(let ()
  ;; (w38-b) Zerg Hive Viper + BroodLord + Corruptor vs 20 Tanks & Immortal/Archon/HT, Single-T3 Focus, Morph Staging, & 190/200 Cap
  (define z-rdy-hive
    (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'baneling-nest 1 'roach-warren 1 'hydralisk-den 1
            'lurker-den 1 'infestation-pit 1 'spire 1 'greater-spire 1 'evolution-chamber 2 'extractor 8))
  (define z-upgs '(metabolic-boost centrifugical-hooks centrifical-hooks glial-reconstitution tunneling-claws
                   grooved-spines muscular-augments seismic-spines adaptive-talons burrow pneumatized-carapace
                   zerg-melee-weapons-1 zerg-melee-weapons-2 zerg-melee-weapons-3
                   zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-missile-weapons-3
                   zerg-ground-armor-1 zerg-ground-armor-2 zerg-ground-armor-3
                   zerg-flyer-weapons-1 zerg-flyer-weapons-2 zerg-flyer-weapons-3
                   zerg-flyer-armor-1 zerg-flyer-armor-2 zerg-flyer-armor-3))
  (define ed-20t (hasheq 'siege-tank-sieged 20.0 'thor 3.0 'viking-fighter 4.0))
  (define ed-iah (hasheq 'immortal 8.0 'archon 7.0 'high-templar 17.0 'stalker 30.0 'disruptor 3.0))
  (define z-prior (hasheq 'hydralisk 0.45 'lurker 0.25 'zergling 0.20 'viper 0.10))
  (define z-inp-20t
    (mk-step-input #:frame 14000 #:race 'Zerg #:enemy-race 'Terran #:minerals 400 #:gas 250
                   #:supply-used 130 #:supply-cap 200 #:mineral-harvesters 38 #:gas-harvesters 14
                   #:ready-bldgs z-rdy-hive #:units (hasheq 'drone 52 'queen 5 'roach 10 'hydralisk 10 'lurker 6)
                   #:researched-upgrades z-upgs))
  (define z-mix-20t (compute-target-comp-mix 'Zerg (score-candidate-combat-units z-inp-20t ed-20t #:m-rate-sec 22.0 #:g-rate-sec 7.5) ed-20t z-prior))
  (define z-inp-iah (struct-copy macro-step-input z-inp-20t [enemy-race 'Protoss]))
  (define z-mix-iah (compute-target-comp-mix 'Zerg (score-candidate-combat-units z-inp-iah ed-iah #:m-rate-sec 22.0 #:g-rate-sec 7.5) ed-iah z-prior))
  (check-true (and (> (hash-ref z-mix-20t 'viper 0.0) 0.0)
                   (>= (hash-ref z-mix-20t 'brood-lord 0.0) 0.16)
                   (> (hash-ref z-mix-20t 'corruptor 0.0) 0.0)
                   (> (hash-ref z-mix-iah 'viper 0.0) 0.0)
                   (>= (hash-ref z-mix-iah 'brood-lord 0.0) 0.16)
                   (> (hash-ref z-mix-iah 'corruptor 0.0) 0.0))
              "w38-b1: Zerg Hive achieves viper > 0, brood-lord >= 0.16, and corruptor > 0 vs 20 Tanks & Immortal/Archon/HT")

  ;; Single-T3 Focus at 52w (< 700G): does NOT start UltraliskCavern when GreaterSpire is morphing/ready with 0 BroodLords
  (define st-t3-focus (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-t3-focus #t)
  (define out-t3-focus
    (step-macro-engine! st-t3-focus
     (mk-step-input #:frame 14000 #:race 'Zerg #:enemy-race 'Protoss #:minerals 500 #:gas 420
                    #:supply-used 128 #:supply-cap 180 #:larva-count 4 #:mineral-harvesters 38 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'baneling-nest 1 'roach-warren 1 'hydralisk-den 1
                                          'lurker-den 1 'infestation-pit 1 'evolution-chamber 2 'extractor 8)
                    #:total-bldgs (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'baneling-nest 1 'roach-warren 1 'hydralisk-den 1
                                          'lurker-den 1 'infestation-pit 1 'greater-spire 1 'evolution-chamber 2 'extractor 8)
                    #:in-progress-etas-sec (hasheq 'greater-spire 32.0)
                    #:units (hasheq 'drone 52 'queen 5 'roach 10 'hydralisk 8 'lurker 5 'corruptor 0)
                    #:researched-upgrades z-upgs
                    #:owm (mk-owm-summary #:frame 14000 #:enemy-race 'Protoss #:confirmed-bases 4
                                          #:believed-army-sup 96 #:believed-army-val 7800
                                          #:known-units (hasheq 'immortal 6 'archon 5 'high-templar 8 'stalker 18)))))
  (define ords-t3f (macro-step-output-orders out-t3-focus))
  (define resv-t3f (macro-step-output-reservations out-t3-focus))
  (check-true (and (not (orders-have-sym? ords-t3f 'ultralisk-cavern))
                   (not (reservations-have-sym? resv-t3f 'ultralisk-cavern))
                   (not (orders-have-sym? ords-t3f 'brood-lord))
                   (orders-have-sym? ords-t3f 'corruptor))
              "w38-b2: Single-T3 Focus blocks dual UltraliskCavern at <700G and stages Corruptors during >=0.35 GreaterSpire morph")
  (define owm-20t (mk-owm-summary #:frame 14000 #:enemy-race 'Terran #:confirmed-bases 4
                                  #:known-units (hasheq 'siege-tank-sieged 20 'thor 3)))
  (define st-gs-resv (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-gs-resv #t)
  (define out-gs-resv
    (step-macro-engine! st-gs-resv
     (mk-step-input #:frame 14000 #:race 'Zerg #:enemy-race 'Terran #:minerals 200 #:gas 60
                    #:supply-used 144 #:supply-cap 200 #:larva-count 3 #:mineral-harvesters 50 #:gas-harvesters 16
                    #:ready-bldgs z-rdy-hive #:units (hasheq 'drone 66 'queen 5 'roach 10 'hydralisk 10 'lurker 6)
                    #:researched-upgrades z-upgs #:owm owm-20t)))
  (define st-190cap (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-190cap #t)
  (define out-190cap
    (step-macro-engine! st-190cap
     (mk-step-input #:frame 14000 #:race 'Zerg #:enemy-race 'Terran #:minerals 500 #:gas 400
                    #:supply-used 192 #:supply-cap 200 #:larva-count 4 #:mineral-harvesters 50 #:gas-harvesters 16
                    #:ready-bldgs z-rdy-hive
                    #:units (hasheq 'drone 66 'queen 6 'roach 25 'hydralisk 15 'lurker 10 'corruptor 2 'brood-lord 1)
                    #:researched-upgrades z-upgs #:owm owm-20t)))
  (define ords-190 (macro-step-output-orders out-190cap))
  (check-true (and (for/or ([r (in-list (macro-step-output-reservations out-gs-resv))])
                     (and (eq? (ledger-request-id (ledger-reservation-req r)) 'corruptor)
                          (eq? (ledger-request-tier (ledger-reservation-req r)) 'T1-core)))
                   (not (orders-have-sym? ords-190 'roach))
                   (not (orders-have-sym? ords-190 'hydralisk))
                   (not (orders-have-sym? ords-190 'zergling))
                   (or (orders-have-sym? ords-190 'viper) (orders-have-sym? ords-190 'brood-lord) (orders-have-sym? ords-190 'corruptor)))
              "w38-b3: Ready GreaterSpire with <4 BLs reserves Corruptor at T1-core, and 190/200 cap reserves supply for Viper/BroodLord"))

(let ()
  ;; (w38-c) Pre-handoff blocks starport-reactor, 34w cloak-risk Reactor-Lock adds 2nd Starport, & >=210s 2b vs 1b builds choke anchor
  (define tvp-pb (lookup-playbook-by-id 'TvP-REAPER-FE-3RAX-STIM))
  (define out-pre-ho
    (step-macro-engine! (make-macro-engine-state)
     (mk-step-input #:frame 5200 #:race 'Terran #:enemy-race 'Protoss #:minerals 350 #:gas 200
                    #:supply-used 52 #:supply-cap 78 #:mineral-harvesters 28 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 5 'refinery 2 'barracks 2 'factory 1 'starport 1)
                    #:units (hasheq 'scv 34 'marine 10) #:override-playbook tvp-pb)))
  (define st-cloak-rl (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-cloak-rl #t)
  (define out-cloak-rl
    (step-macro-engine! st-cloak-rl
     (mk-step-input #:frame 7200 #:race 'Terran #:enemy-race 'Terran #:minerals 380 #:gas 220
                    #:supply-used 68 #:supply-cap 94 #:mineral-harvesters 28 #:gas-harvesters 8
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 7 'refinery 3 'barracks 3 'barracks-reactor 2
                                          'barracks-techlab 1 'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1)
                    #:units (hasheq 'scv 36 'marine 14 'siege-tank 2)
                    #:owm (mk-owm-summary #:frame 7200 #:enemy-race 'Terran #:confirmed-bases 2 #:req-det? #t
                                          #:known-units (hasheq 'banshee 2 'marine 8)))))
  (define st-1b-anc (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-1b-anc #t)
  (define out-1b-anc
    (step-macro-engine! st-1b-anc
     (mk-step-input #:frame 6400 #:race 'Protoss #:enemy-race 'Terran #:minerals 260 #:gas 100
                    #:supply-used 50 #:supply-cap 70 #:mineral-harvesters 28 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 5 'assimilator 2 'cybernetics-core 1 'warp-gate 3)
                    #:units (hasheq 'probe 34 'stalker 6 'sentry 1) #:researched-upgrades '(warp-gate-research)
                    #:owm (mk-owm-summary #:frame 6400 #:enemy-race 'Terran #:confirmed-bases 1 #:happy-bases 1 #:believed-army-sup 20))))
  (check-true (and (not (orders-have-sym? (macro-step-output-orders out-pre-ho) 'starport-reactor))
                   (not (reservations-have-sym? (macro-step-output-reservations out-pre-ho) 'starport-reactor))
                   (or (orders-have-sym? (macro-step-output-orders out-cloak-rl) 'starport)
                       (reservations-have-sym? (macro-step-output-reservations out-cloak-rl) 'starport))
                   (orders-have-sym? (macro-step-output-orders out-1b-anc) 'shield-battery))
              "w38-c1..c3: Pre-handoff blocks starport-reactor, 36w cloak-risk Reactor-Lock adds 2nd Starport, and >=210s 2b vs 1b builds choke ShieldBattery"))

(printf "[18/18] Verifying Wave 39 46/39 Depot Recovery, Supply Drop, Unbound-Bay Escrow, 6b Outer Breach, Armory/STL/Medivac & 6-Fac Nexus #4...\n")

(let ()
  ;; (w39-a) 46/39 (< 54 cap) post-Depot-loss parallel 2-Depot recovery & Orbital 'supply-drop decision
  (define fp-46-39
    (build-frame-perception
     4800
     (list (mk-fp-unit 1 'scv 32.0 32.0) (mk-fp-unit 2 'marine 44.0 34.0))
     (list (mk-fp-unit 101 'orbital-command 32.0 32.0 #:energy 62.0)
           (mk-fp-unit 102 'orbital-command 52.0 32.0 #:energy 112.0)
           (mk-fp-unit 201 'supply-depot 36.0 34.0)
           (hash-set (mk-fp-unit 202 'supply-depot-lowered 42.0 34.0) 'buffs '(12)))
     '() '()
     #:race 'Terran #:minerals 240 #:vespene 80 #:supply-used 46 #:supply-cap 39))
  (define out-2dep
    (step-macro-engine! (make-macro-engine-state)
     (mk-step-input #:frame 4800 #:race 'Terran #:enemy-race 'Zerg #:minerals 240 #:gas 80
                    #:supply-used 46 #:supply-cap 39 #:pending-supply 0
                    #:mineral-harvesters 24 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 3 'refinery 2 'barracks 2 'factory 1)
                    #:units (hasheq 'scv 30 'marine 12 'siege-tank 2)
                    #:perception fp-46-39)))
  (define out-2nd-wip
    (step-macro-engine! (make-macro-engine-state)
     (mk-step-input #:frame 4820 #:race 'Terran #:enemy-race 'Zerg #:minerals 140 #:gas 80
                    #:supply-used 46 #:supply-cap 39 #:pending-supply 8
                    #:mineral-harvesters 24 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 3 'refinery 2 'barracks 2 'factory 1)
                    #:total-bldgs (hasheq 'orbital-command 2 'supply-depot 4 'refinery 2 'barracks 2 'factory 1)
                    #:in-progress-etas-sec (hasheq 'supply-depot 18.0)
                    #:units (hasheq 'scv 30 'marine 12 'siege-tank 2))))
  (define ab-46-39 (macro-step-output-ability-decisions out-2dep))
  (define sdrop (hash-ref ab-46-39 'supply-drop #f))
  (check-true (and (>= (orders-count-for-sym (macro-step-output-orders out-2dep) 'supply-depot) 2)
                   (>= (orders-count-for-sym (macro-step-output-orders out-2nd-wip) 'supply-depot) 1)
                   (terran-supply-drop-decision? sdrop)
                   (= (terran-supply-drop-decision-depot-tag sdrop) 201)
                   (and (memv 102 (hash-ref ab-46-39 'allowed-mule-oc-tags '())) #t))
              "w39-a1..a2: 46/39 cap builds 2 Depots in parallel, casts Supply Drop on unbuffed Depot 201, and keeps >=100e OC 102 MULE-eligible")
  (define fp-1oc
    (build-frame-perception
     4800
     (list (mk-fp-unit 1 'scv 32.0 32.0))
     (list (mk-fp-unit 101 'orbital-command 32.0 32.0 #:energy 62.0)
           (mk-fp-unit 201 'supply-depot-lowered 36.0 34.0))
     '() '()
     #:race 'Terran #:minerals 240 #:vespene 80 #:supply-used 46 #:supply-cap 39))
  (define out-1oc
    (step-macro-engine! (make-macro-engine-state)
     (mk-step-input #:frame 4800 #:race 'Terran #:enemy-race 'Zerg #:minerals 240 #:gas 80
                    #:supply-used 46 #:supply-cap 39 #:mineral-harvesters 20 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 3 'refinery 2 'barracks 2)
                    #:units (hasheq 'scv 26 'marine 10) #:perception fp-1oc)))
  (define ab-1oc (macro-step-output-ability-decisions out-1oc))
  (check-true (and (terran-supply-drop-decision? (hash-ref ab-1oc 'supply-drop #f))
                   (not (memv 101 (hash-ref ab-1oc 'allowed-mule-oc-tags '()))))
              "w39-a3: Supply Drop on <100e OC 101 reserves its 50e out of allowed-mule-oc-tags"))

(let ()
  ;; (w39-b) Stage-5c unbound-bay 1.5s placeholder / >=600M>=300G non-escrow & 6-base outer breach non-defend-rush
  (define st-unb (make-macro-engine-state))
  (define (mk-unb-in fr mins gas)
    (mk-step-input #:frame fr #:race 'Terran #:enemy-race 'Terran #:minerals mins #:gas gas
                   #:supply-used 130 #:supply-cap 166 #:mineral-harvesters 48 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'orbital-command 4 'supply-depot 14 'refinery 6 'barracks 5 'barracks-reactor 3
                                         'barracks-techlab 2 'factory 2 'factory-techlab 2 'starport 2 'starport-techlab 1
                                         'engineering-bay 2 'armory 2 'fusion-core 1)
                   #:units (hasheq 'scv 64 'marine 20 'siege-tank 6 'viking-fighter 6 'battlecruiser 2)
                   #:open-slots (hasheq 'armory 0 'armory-research 0 'engineering-bay 0 'engineering-bay-research 0
                                        'starport-techlab 1 'factory-techlab 1 'barracks-reactor 3)
                   #:slot-next-free-sec (hasheq 'armory 1.5 'armory-research 1.5 'engineering-bay 1.5 'engineering-bay-research 1.5)))
  (void (step-macro-engine! st-unb (mk-unb-in 15000 320 220)))
  (define out-unb-stale (step-macro-engine! st-unb (mk-unb-in 15160 320 220)))
  (define out-unb-bank (step-macro-engine! (make-macro-engine-state) (mk-unb-in 15000 720 380)))
  (check-true (and (not (reservations-have-sym? (macro-step-output-reservations out-unb-stale) 'terran-vehicle-and-ship-plating-1))
                   (not (reservations-have-sym? (macro-step-output-reservations out-unb-bank) 'terran-vehicle-and-ship-plating-1)))
              "w39-b1: Stale <=2.0s unbound-bay placeholder (>6s) and >=600M/>=300G bank never lock perpetual busy-slot upgrade escrow")
  (define fp-6b-outer
    (build-frame-perception
     20160
     (list (mk-fp-unit 1 'scv 32.0 32.0) (mk-fp-unit 2 'siege-tank 52.0 34.0))
     (list (mk-fp-unit 10 'orbital-command 32.0 32.0)
           (mk-fp-unit 11 'orbital-command 52.0 32.0)
           (mk-fp-unit 12 'orbital-command 58.0 52.0)
           (mk-fp-unit 13 'planetary-fortress 84.0 42.0)
           (mk-fp-unit 14 'planetary-fortress 42.0 88.0)
           (mk-fp-unit 15 'planetary-fortress 116.0 116.0))
     (for/list ([i (in-range 10)])
       (mk-fp-unit (+ 900 i) 'roach (+ 118.0 (* 0.4 i)) 118.0))
     '()
     #:race 'Terran #:minerals 640 #:vespene 420 #:supply-used 154 #:supply-cap 200))
  (define st-6b (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-6b #t)
  (define out-6b
    (step-macro-engine! st-6b
     (mk-step-input #:frame 20160 #:race 'Terran #:enemy-race 'Zerg #:minerals 640 #:gas 420
                    #:supply-used 154 #:supply-cap 200 #:mineral-harvesters 50 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 3 'supply-depot 18 'refinery 8
                                          'barracks 6 'barracks-reactor 4 'barracks-techlab 2 'factory 2 'factory-techlab 2
                                          'starport 2 'starport-reactor 1 'engineering-bay 2 'armory 2)
                    #:units (hasheq 'scv 68 'marine 28 'marauder 8 'siege-tank 6 'medivac 4)
                    #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1 terran-infantry-armor-1)
                    #:perception fp-6b-outer
                    #:owm (mk-owm-summary #:frame 20160 #:enemy-race 'Zerg #:confirmed-bases 5
                                          #:believed-army-sup 80 #:imminent-sup 36
                                          #:known-units (hasheq 'roach 16 'hydralisk 12)))))
  (check-true (and (not (eq? (macro-step-output-posture out-6b) 'defend-rush))
                   (or (orders-have-sym? (macro-step-output-orders out-6b) 'terran-infantry-weapons-2)
                       (orders-have-sym? (macro-step-output-orders out-6b) 'terran-infantry-armor-2)
                       (orders-have-sym? (macro-step-output-orders out-6b) 'terran-vehicle-weapons-1)))
              "w39-b2: Contesting an outer 6th base (>38t from Main at 15:00) does not latch defend-rush or freeze Stage 5 upgrades"))

(let ()
  ;; (w39-c) Mech/Air T1-core Armory #1/#2, cap-air EBay, post-FusionCore StarportTechLab, & Bio Medivac floor
  (define owm-bc-mech
    (mk-owm-summary #:frame 11000 #:enemy-race 'Terran #:confirmed-bases 3 #:req-aa? #t
                    #:known-units (hasheq 'battlecruiser 2 'siege-tank 6 'marine 12)))
  (define st-arm1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-arm1 #t)
  (set-macro-engine-state-cap-air-latched?! st-arm1 #t)
  (define out-arm1
    (step-macro-engine! st-arm1
     (mk-step-input #:frame 11000 #:race 'Terran #:enemy-race 'Terran #:minerals 520 #:gas 320
                    #:supply-used 104 #:supply-cap 134 #:mineral-harvesters 36 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 11 'refinery 5 'barracks 3 'barracks-reactor 2
                                          'barracks-techlab 1 'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 1
                                          'fusion-core 1)
                    #:units (hasheq 'scv 48 'marine 12 'siege-tank 6 'viking-fighter 6))))
  (define st-arm2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-arm2 #t)
  (define out-arm2
    (step-macro-engine! st-arm2
     (mk-step-input #:frame 11500 #:race 'Terran #:enemy-race 'Terran #:minerals 520 #:gas 260
                    #:supply-used 112 #:supply-cap 142 #:mineral-harvesters 38 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 12 'refinery 6 'barracks 3 'barracks-reactor 2
                                          'barracks-techlab 1 'factory 3 'factory-techlab 3 'starport 2 'starport-techlab 1
                                          'starport-reactor 1 'engineering-bay 1 'armory 1 'fusion-core 1 'missile-turret 4)
                    #:total-bldgs (hasheq 'orbital-command 3 'command-center 1 'supply-depot 12 'refinery 6 'barracks 3
                                          'barracks-reactor 2 'barracks-techlab 1 'factory 3 'factory-techlab 3 'starport 2
                                          'starport-techlab 1 'starport-reactor 1 'engineering-bay 1 'armory 1 'fusion-core 1
                                          'missile-turret 4)
                    #:units (hasheq 'scv 50 'marine 10 'siege-tank 8 'viking-fighter 6)
                    #:owm owm-bc-mech)))
  (define st-med (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-med #t)
  (define out-med
    (step-macro-engine! st-med
     (mk-step-input #:frame 12000 #:race 'Terran #:enemy-race 'Terran #:minerals 380 #:gas 220
                    #:supply-used 124 #:supply-cap 158 #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 13 'refinery 6 'barracks 5 'barracks-reactor 3
                                          'barracks-techlab 2 'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 1
                                          'starport-techlab 1 'engineering-bay 2 'armory 2 'fusion-core 1 'missile-turret 4)
                    #:total-bldgs (hasheq 'orbital-command 3 'command-center 1 'supply-depot 13 'refinery 6 'barracks 5
                                          'barracks-reactor 3 'barracks-techlab 2 'factory 2 'factory-techlab 2 'starport 2
                                          'starport-reactor 1 'starport-techlab 1 'engineering-bay 2 'armory 2 'fusion-core 1
                                          'missile-turret 4)
                    #:open-slots (hasheq 'starport 1 'starport-reactor 1 'starport-techlab 0 'barracks-reactor 0 'barracks-techlab 0
                                         'factory-techlab 0 'engineering-bay 0 'armory 0 'fusion-core 0
                                         'engineering-bay-research 0 'armory-research 0 'fusion-core-research 0
                                         'barracks-techlab-research 0 'factory-techlab-research 0 'starport-techlab-research 0)
                    #:units (hasheq 'scv 52 'marine 20 'marauder 6 'siege-tank 4 'viking-fighter 6 'medivac 1)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells terran-infantry-weapons-1 terran-infantry-armor-1)
                    #:owm owm-bc-mech)))
  (check-true (and (orders-have-sym? (macro-step-output-orders out-arm1) 'armory)
                   (orders-have-sym? (macro-step-output-orders out-arm1) 'engineering-bay)
                   (orders-have-sym? (macro-step-output-orders out-arm1) 'starport-techlab)
                   (or (orders-have-sym? (macro-step-output-orders out-arm2) 'armory)
                       (reservations-have-sym? (macro-step-output-reservations out-arm2) 'armory))
                   (orders-have-sym? (macro-step-output-orders out-med) 'medivac))
              "w39-c1..c4: Mech/Air unlocks Armory #1/#2 without +1 Infantry, keeps EBay under cap-air, attaches StarportTechLab post-FusionCore, and interleaves Bio Medivac floor"))

(let ()
  ;; (w39-d) Protoss Nexus #4 >= 6-facility gate + 3b Gateway density & post-4:00 cheese/reactive recovery backbone
  (define st-p3b (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-p3b #t)
  (define out-p3b
    (step-macro-engine! st-p3b
     (mk-step-input #:frame 10800 #:race 'Protoss #:enemy-race 'Zerg #:minerals 520 #:gas 260
                    #:supply-used 108 #:supply-cap 142 #:mineral-harvesters 42 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 12 'assimilator 5 'cybernetics-core 1 'warp-gate 3
                                          'robotics-facility 1 'twilight-council 1 'forge 1 'robotics-bay 1)
                    #:open-slots (hasheq 'warp-gate 0 'robotics-facility 0 'forge 0 'twilight-council 0)
                    #:units (hasheq 'probe 54 'stalker 10 'immortal 3 'colossus 1)
                    #:researched-upgrades '(warp-gate-research blink)
                    #:owm (mk-owm-summary #:frame 10800 #:enemy-race 'Zerg #:confirmed-bases 2
                                          #:believed-army-sup 28 #:known-units (hasheq 'roach 12)))))
  (define st-cheese-rec (make-macro-engine-state))
  (set-macro-engine-state-active-playbook! st-cheese-rec (lookup-playbook-by-id 'PvP-PROXY-2GATE-ZEALOT))
  (define out-cheese-rec
    (step-macro-engine! st-cheese-rec
     (mk-step-input #:frame 7200 #:race 'Protoss #:enemy-race 'Protoss #:minerals 420 #:gas 220
                    #:supply-used 62 #:supply-cap 86 #:mineral-harvesters 28 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 6 'assimilator 2 'cybernetics-core 1 'warp-gate 3)
                    #:units (hasheq 'probe 34 'stalker 8 'zealot 3)
                    #:researched-upgrades '(warp-gate-research))))
  (define st-xreact (make-macro-engine-state))
  (set-macro-engine-state-active-playbook! st-xreact (lookup-playbook-by-id 'TvX-ANTI-PROXY-BUNKER-TANK))
  (define out-xreact
    (step-macro-engine! st-xreact
     (mk-step-input #:frame 7500 #:race 'Terran #:enemy-race 'Protoss #:minerals 380 #:gas 180
                    #:supply-used 64 #:supply-cap 94 #:mineral-harvesters 30 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 6 'refinery 2 'barracks 3 'barracks-techlab 1
                                          'factory 1 'factory-techlab 1 'starport 1 'bunker 1)
                    #:units (hasheq 'scv 36 'marine 14 'siege-tank 2))))
  (check-true (and (not (orders-have-sym? (macro-step-output-orders out-p3b) 'nexus))
                   (orders-have-sym? (macro-step-output-orders out-p3b) 'gateway)
                   (or (orders-have-sym? (macro-step-output-orders out-cheese-rec) 'robotics-facility)
                       (reservations-have-sym? (macro-step-output-reservations out-cheese-rec) 'robotics-facility))
                   (or (orders-have-sym? (macro-step-output-orders out-cheese-rec) 'twilight-council)
                       (reservations-have-sym? (macro-step-output-reservations out-cheese-rec) 'twilight-council))
                   (or (orders-have-sym? (macro-step-output-orders out-cheese-rec) 'forge)
                       (reservations-have-sym? (macro-step-output-reservations out-cheese-rec) 'forge))
                   (equal? (macro-engine-state-active-playbook st-xreact) (lookup-playbook-by-id 'TvP-REAPER-FE-3RAX-STIM))
                   (or (orders-have-sym? (macro-step-output-orders out-xreact) 'engineering-bay)
                       (reservations-have-sym? (macro-step-output-reservations out-xreact) 'engineering-bay)))
              "w39-d1..d3: 3b Protoss (<6 facs, <950M) scales Gateways before Nexus #4, cheese recovery synthesizes T2 backbone, and de-escalated TvX reactive restores TvP priors"))

;; =============================================================================
;; Wave 40 Regression Suite: Protoss Comp/Pylon/Stargate/Forge, Zerg 74-Corruptor
;; 200/200 Fix + Parallel Spire Upgrades + Anti-Muta, & 4-Frame Memoization
;; =============================================================================
(let ()
  ;; (w40-a) Mode-pair dedup + static-wall Tempest + Protoss HT/Zealot+Stalker buffer + multi-Stargate + Forge rebuild
  (define fp-dedup
    (build-frame-perception
     20000
     (list (mk-fp-unit 1 'probe 40.0 40.0))
     (list (mk-fp-unit 2 'nexus 40.0 40.0))
     (list (mk-fp-unit 101 'siege-tank-sieged 140.0 140.0)
           (mk-fp-unit 102 'siege-tank-sieged 141.0 140.0)
           (mk-fp-unit 103 'liberator-ag 142.0 140.0)
           (mk-fp-unit 104 'viking-fighter 143.0 140.0)
           (mk-fp-unit 105 'widow-mine-burrowed 144.0 140.0))
     (list (mk-fp-unit 201 'photon-cannon 145.0 145.0)
           (mk-fp-unit 202 'shield-battery 146.0 145.0))
     #:minerals 800 #:vespene 400 #:supply-used 100 #:supply-cap 140 #:race 'Protoss))
  (define owm-dedup
    (mk-owm-summary #:frame 20000 #:enemy-race 'Terran #:confirmed-bases 3
                    #:known-units (hasheq 'siege-tank 2 'liberator 1 'viking-assault 1 'widow-mine 1)
                    #:known-bldgs (hasheq 'photon-cannon 8 'shield-battery 6)))
  (define ed-dedup
    (build-believed-enemy-distribution
     (mk-step-input #:frame 20000 #:race 'Protoss #:enemy-race 'Terran
                    #:perception fp-dedup #:owm owm-dedup)))
  (define st-pvt5 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-pvt5 #t)
  (define out-pvt5
    (step-macro-engine! st-pvt5
     (mk-step-input #:frame 33600 #:race 'Protoss #:enemy-race 'Terran #:minerals 1200 #:gas 800
                    #:supply-used 142 #:supply-cap 200 #:mineral-harvesters 54 #:gas-harvesters 20
                    #:ready-bldgs (hasheq 'nexus 5 'pylon 18 'assimilator 10 'gateway 10 'cybernetics-core 1
                                          'robotics-facility 2 'robotics-bay 1 'twilight-council 1
                                          'templar-archive 1 'stargate 2 'fleet-beacon 1 'forge 2)
                    #:open-slots (hasheq 'nexus 5 'warp-gate 10 'robotics-facility 2 'stargate 2 'forge 2)
                    #:units (hasheq 'probe 74 'zealot 10 'stalker 12 'immortal 4 'observer 1 'oracle 2)
                    #:researched-upgrades '(warp-gate-research charge blink extended-thermal-lance psi-storm
                                            protoss-ground-weapons-2 protoss-ground-armor-2)
                    #:owm (mk-owm-summary #:frame 33600 #:enemy-race 'Terran #:confirmed-bases 4
                                          #:believed-army-sup 90 #:believed-army-val 7500
                                          #:known-units (hasheq 'marine 24 'marauder 12 'siege-tank-sieged 10
                                                                'medivac 4 'viking-fighter 4 'liberator-ag 3)
                                          #:known-bldgs (hasheq 'planetary-fortress 1 'bunker 4 'command-center 3)))))
  (define mix-pvt5 (macro-step-output-comp-mix out-pvt5))
  (check-true (and (= (hash-ref ed-dedup 'siege-tank 0.0) 2.0)
                   (= (hash-ref ed-dedup 'siege-tank-sieged 0.0) 0.0)
                   (= (hash-ref ed-dedup 'liberator 0.0) 1.0)
                   (= (hash-ref ed-dedup 'viking-fighter 0.0) 1.0)
                   (= (hash-ref ed-dedup 'widow-mine 0.0) 1.0)
                   (= (hash-ref ed-dedup 'photon-cannon 0.0) 8.0)
                   (= (hash-ref ed-dedup 'shield-battery 0.0) 6.0)
                   (= (hash-ref mix-pvt5 'warp-prism 0.0) 0.0)
                   (> (hash-ref mix-pvt5 'high-templar 0.0) 0.05)
                   (>= (+ (hash-ref mix-pvt5 'zealot 0.0) (hash-ref mix-pvt5 'stalker 0.0)) 0.24)
                   (not (orders-have-sym? (macro-step-output-orders out-pvt5) 'oracle)))
              "w40-a1: Mode-pair dedup, static-bldg edist, 0% warp-prism comp-mix eviction, HT caster slot, >=0.24 Zealot+Stalker buffer, and <=2 Oracle clamp"))

(let ()
  ;; (w40-a2..a4) Static-wall Tempest unlock, 4-base multi-Stargate vs >=3 Carriers, & destroyed Forge T1-core rebuild
  (define st-wall (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-wall #t)
  (define out-wall
    (step-macro-engine! st-wall
     (mk-step-input #:frame 33600 #:race 'Protoss #:enemy-race 'Protoss #:minerals 1200 #:gas 800
                    #:supply-used 138 #:supply-cap 200 #:mineral-harvesters 54 #:gas-harvesters 20
                    #:ready-bldgs (hasheq 'nexus 5 'pylon 16 'assimilator 10 'gateway 10 'cybernetics-core 1
                                          'robotics-facility 2 'twilight-council 1 'forge 2)
                    #:open-slots (hasheq 'nexus 5 'warp-gate 10 'robotics-facility 2 'forge 2 'worker 74)
                    #:units (hasheq 'probe 74 'zealot 8 'stalker 16 'immortal 4)
                    #:researched-upgrades '(warp-gate-research charge blink protoss-ground-weapons-2)
                    #:owm (mk-owm-summary #:frame 33600 #:enemy-race 'Protoss #:confirmed-bases 4
                                          #:believed-army-sup 42 #:believed-army-val 3100
                                          #:known-units (hasheq 'stalker 10 'archon 3)
                                          #:known-bldgs (hasheq 'nexus 4 'photon-cannon 12 'shield-battery 8)))))
  (define st-msg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-msg #t)
  (define out-msg
    (step-macro-engine! st-msg
     (mk-step-input #:frame 22000 #:race 'Protoss #:enemy-race 'Protoss #:minerals 700 #:gas 450
                    #:supply-used 128 #:supply-cap 180 #:mineral-harvesters 48 #:gas-harvesters 15
                    #:ready-bldgs (hasheq 'nexus 4 'pylon 14 'assimilator 5 'gateway 7 'cybernetics-core 1
                                          'stargate 1 'fleet-beacon 1 'twilight-council 1 'forge 0)
                    #:open-slots (hasheq 'nexus 4 'warp-gate 7 'stargate 0 'worker 63)
                    #:units (hasheq 'probe 63 'stalker 14 'tempest 2 'archon 2)
                    #:researched-upgrades '(warp-gate-research blink protoss-ground-weapons-1 protoss-air-weapons-1)
                    #:owm (mk-owm-summary #:frame 22000 #:enemy-race 'Protoss #:confirmed-bases 4 #:req-aa? #t
                                          #:believed-army-sup 60 #:believed-army-val 5200
                                          #:known-units (hasheq 'carrier 4 'void-ray 2 'stalker 6)
                                          #:known-bldgs (hasheq 'stargate 3 'fleet-beacon 1)))))
  (check-true (and (> (hash-ref (macro-step-output-comp-mix out-wall) 'tempest 0.0) 0.05)
                   (orders-have-sym? (macro-step-output-orders out-wall) 'stargate)
                   (or (orders-have-sym? (macro-step-output-orders out-msg) 'stargate)
                       (reservations-have-sym? (macro-step-output-reservations out-msg) 'stargate))
                   (or (orders-have-sym? (macro-step-output-orders out-msg) 'forge)
                       (reservations-have-sym? (macro-step-output-reservations out-msg) 'forge)))
              (format "w40-a2..a4: wall-mix=~s wall-ords=~s msg-ords=~s msg-resv=~s"
                      (macro-step-output-comp-mix out-wall)
                      (map macro-order-sym (macro-step-output-orders out-wall))
                      (map macro-order-sym (macro-step-output-orders out-msg))
                      (map (lambda (r) (ledger-request-id (ledger-reservation-req r)))
                           (macro-step-output-reservations out-msg)))))

(let ()
  ;; (w40-b) Zerg 74-Corruptor 200/200 fix + excess Corruptor cycling + parallel Spire Flyer +1 + anti-Muta clamp
  (define st-z190 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-z190 #t)
  (set-macro-engine-state-cap-air-latched?! st-z190 #t)
  (define out-z190
    (step-macro-engine! st-z190
     (mk-step-input #:frame 26000 #:race 'Zerg #:enemy-race 'Terran #:minerals 1800 #:gas 700
                    #:supply-used 190 #:supply-cap 200 #:larva-count 10
                    #:mineral-harvesters 56 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'hive 1 'hatchery 4 'extractor 8 'spawning-pool 1
                                          'hydralisk-den 1 'infestation-pit 1 'greater-spire 1 'evolution-chamber 2)
                    #:open-slots (hasheq 'larva 10 'corruptor 10 'evolution-chamber 2 'greater-spire 1)
                    #:units (hasheq 'drone 74 'queen 5 'corruptor 10 'hydralisk 16 'roach 10 'overlord 24)
                    #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments)
                    #:owm (mk-owm-summary #:frame 26000 #:enemy-race 'Terran #:confirmed-bases 4
                                          #:believed-army-sup 96 #:believed-army-val 7800
                                          #:known-units (hasheq 'siege-tank-sieged 12 'thor 3 'marine 24)
                                          #:known-bldgs (hasheq 'planetary-fortress 2 'bunker 4)))))
  (define out-z200
    (step-macro-engine! (make-macro-engine-state)
     (mk-step-input #:frame 26000 #:race 'Zerg #:enemy-race 'Terran #:minerals 160 #:gas 60
                    #:supply-used 200 #:supply-cap 200 #:larva-count 6
                    #:mineral-harvesters 56 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'hive 1 'hatchery 4 'extractor 8 'spawning-pool 1 'spire 1)
                    #:open-slots (hasheq 'larva 6)
                    #:units (hasheq 'drone 74 'corruptor 20 'hydralisk 20 'overlord 24)
                    #:owm (mk-owm-summary #:frame 26000 #:enemy-race 'Terran #:confirmed-bases 4
                                          #:believed-army-sup 80 #:believed-army-val 6500
                                          #:known-units (hasheq 'widow-mine-burrowed 8 'viking-fighter 10 'battlecruiser 2)))))
  (define cyc-cor
    (evaluate-maxout-supply-cycling
     'Zerg #:supply-used 198 #:supply-cap 200 #:minerals 3400 #:gas 600
     #:ally-units (for/list ([i (in-range 16)]) (mk-fp-unit (+ 500 i) 'corruptor 60.0 60.0 #:flying? #t))
     #:enemy-base-pts (list (cons 140.0 140.0))
     #:ready-bldg-counts (hasheq 'hive 1 'greater-spire 1)
     #:believed-enemy-air-val 0.0))
  (check-true (and (not (orders-have-sym? (macro-step-output-orders out-z190) 'corruptor))
                   (orders-have-sym? (macro-step-output-orders out-z190) 'brood-lord)
                   (orders-have-sym? (macro-step-output-orders out-z190) 'zerg-flyer-weapons-1)
                   (not (for/or ([rv (in-list (macro-step-output-reservations out-z200))])
                          (> (ledger-request-supply-cost (ledger-reservation-req rv)) 0)))
                   (not (reservations-have-sym? (macro-step-output-reservations out-z200) 'mutalisk))
                   (= (hash-ref (macro-step-output-comp-mix out-z200) 'mutalisk 0.0) 0.0)
                   (memq 'corruptor (maxout-cycling-directive-suppressed-unit-types cyc-cor))
                   (maxout-cycling-directive-cycling-raid-active? cyc-cor)
                   (<= (length (maxout-cycling-directive-cycling-raid-tags cyc-cor)) 6))
              "w40-b1..b5: Zerg stops Corruptors at 190/200 to morph BroodLords, schedules parallel Spire Flyer +1, places 0 supply>0 reservations at 200/200, clamps Mutas vs Mines/Vikings/BCs, and cycles >10 Corruptors"))

(let ()
  ;; (w40-c) Threat-safe repower Pylon + 74/70 pend-th-supply=0 unblock + B*>=5 >=8-fac gate + G*>=12 floor + 4-frame memoization
  (define unpow-hot (hash-set (mk-fp-unit 301 'gateway 90.0 90.0) 'is-powered #f))
  (define unpow-safe (hash-set (mk-fp-unit 302 'gateway 38.0 38.0) 'is-powered #f))
  (define fp-repower
    (build-frame-perception
     12000
     (list (mk-fp-unit 310 'probe 36.0 36.0))
     (list (mk-fp-unit 311 'nexus 36.0 36.0) unpow-hot unpow-safe)
     (list (mk-fp-unit 320 'marauder 95.0 90.0))
     '()
     #:minerals 400 #:vespene 100 #:supply-used 60 #:supply-cap 62 #:race 'Protoss))
  (define inp-rep
    (mk-step-input #:frame 12000 #:race 'Protoss #:minerals 400 #:gas 100
                   #:supply-used 60 #:supply-cap 62
                   #:mineral-harvesters 28 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 5 'gateway 4)
                   #:open-slots (hasheq 'worker 20)
                   #:perception fp-repower))
  (define ldg-rep (make-resource-ledger inp-rep))
  (run-supply-governor! ldg-rep inp-rep)
  (define rep-reqs (ledger-committed-requests ldg-rep))
  (define inp-blk74
    (mk-step-input #:frame 9000 #:race 'Protoss #:minerals 250 #:gas 100
                   #:supply-used 74 #:supply-cap 70 #:pending-supply 0
                   #:mineral-harvesters 30 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 6 'gateway 4)
                   #:total-bldgs (hasheq 'nexus 3 'pylon 6 'gateway 4)
                   #:open-slots (hasheq 'worker 30)))
  (define ldg-blk74 (make-resource-ledger inp-blk74))
  (run-supply-governor! ldg-blk74 inp-blk74)
  (define st-b5g (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-b5g #t)
  (define (mk-b5g-in fr)
    (mk-step-input #:frame fr #:race 'Protoss #:enemy-race 'Protoss #:minerals 720 #:gas 240
                   #:supply-used 118 #:supply-cap 158 #:mineral-harvesters 56 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'nexus 4 'pylon 14 'assimilator 5 'gateway 5 'cybernetics-core 1
                                         'robotics-facility 1 'twilight-council 1 'templar-archive 1 'forge 1)
                   #:open-slots (hasheq 'nexus 4 'warp-gate 5 'robotics-facility 1 'worker 64)
                   #:units (hasheq 'probe 64 'zealot 10 'stalker 10 'immortal 2)
                   #:researched-upgrades '(warp-gate-research charge blink)
                   #:owm (mk-owm-summary #:frame fr #:enemy-race 'Protoss #:confirmed-bases 3
                                         #:believed-army-sup 68 #:believed-army-val 5100
                                         #:known-units (hasheq 'zealot 20 'stalker 14))))
  (define out-b5-0 (step-macro-engine! st-b5g (mk-b5g-in 20000)))
  (define out-b5-1 (step-macro-engine! st-b5g (mk-b5g-in 20001)))
  (define out-b5-2 (step-macro-engine! st-b5g (mk-b5g-in 20002)))
  (check-true (and (pair? rep-reqs)
                   (equal? (ledger-request-hint-xy (car rep-reqs)) (cons 38.0 38.0))
                   (pair? (ledger-committed-requests ldg-blk74))
                   (eq? (ledger-request-id (car (ledger-committed-requests ldg-blk74))) 'pylon)
                   (<= (macro-step-output-target-bases out-b5-0) 4)
                   (>= (flow-stoichiometry-report-target-gas-workers (macro-step-output-flow-report out-b5-0)) 12)
                   (equal? (macro-step-output-comp-mix out-b5-0) (macro-step-output-comp-mix out-b5-1))
                   (equal? (macro-step-output-comp-mix out-b5-1) (macro-step-output-comp-mix out-b5-2)))
              "w40-c1..c5: Repower Pylon skips <=11t enemy fire, 74/70 block ignores pending Nexus supply, B*>=5 gates on >=8 facs/parity, 4b T3 enforces G*>=12 at <600G, and 4-frame memoization holds"))

(let ()
  ;; (w44-lane2) Ground-only cheese anti-air/cloak graduation, Zerg Roach-Ling flood detection,
  ;;             >=2-base ShieldBattery non-Main fallback, & joint mineral+extractor Spore coverage
  (define zvt-ch (lookup-playbook-by-id 'zvt-26d-roach-ravager-bust))
  (define st-banshee (make-macro-engine-state))
  (define owm-banshee
    (mk-owm-summary #:frame 5824 #:enemy-race 'Terran #:confirmed-bases 1 #:confirmed-geysers 2
                    #:believed-army-sup 8 #:believed-army-val 500 #:req-aa? #t #:req-det? #t
                    #:known-bldgs (hasheq 'barracks 2 'factory 1 'starport 1)
                    #:known-units (hasheq 'banshee 1)))
  (define out-banshee
    (step-macro-engine! st-banshee
      (mk-step-input #:frame 5824 #:race 'Zerg #:enemy-race 'Terran #:minerals 320 #:gas 140
                     #:supply-used 42 #:supply-cap 52 #:larva-count 4 #:mineral-harvesters 20 #:gas-harvesters 6
                     #:ready-bldgs (hasheq 'hatchery 2 'extractor 2 'spawning-pool 1 'roach-warren 1)
                     #:open-slots (hasheq 'worker 20 'larva 4 'townhall-any 2)
                     #:units (hasheq 'drone 26 'queen 2 'roach 6 'overlord 4)
                     #:owm owm-banshee #:override-playbook zvt-ch
                     #:anchors-xy (hasheq 'enemy-upgrades '(cloaking-field)))))
  (define zvz-ch (lookup-playbook-by-id 'zvz-13-12-ling-bane))
  (define st-spire (make-macro-engine-state))
  (define out-spire
    (step-macro-engine! st-spire
      (mk-step-input #:frame 2900 #:race 'Zerg #:enemy-race 'Zerg #:minerals 340 #:gas 120
                     #:supply-used 22 #:supply-cap 28 #:larva-count 3 #:mineral-harvesters 12 #:gas-harvesters 3
                     #:ready-bldgs (hasheq 'hatchery 1 'extractor 1 'spawning-pool 1 'baneling-nest 1)
                     #:open-slots (hasheq 'worker 12 'larva 3 'townhall-any 1)
                     #:units (hasheq 'drone 15 'zergling 10 'overlord 2)
                     #:owm (mk-owm-summary #:frame 2900 #:enemy-race 'Zerg #:confirmed-bases 1 #:confirmed-geysers 2
                                           #:known-bldgs (hasheq 'lair 1 'spire 1 'spine-crawler 1))
                     #:override-playbook zvz-ch)))
  (define pvz-pb (lookup-playbook-by-id 'PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON))
  (define st-zflood (make-macro-engine-state))
  (define out-zflood
    (step-macro-engine! st-zflood
      (mk-step-input #:frame 5824 #:race 'Protoss #:enemy-race 'Zerg #:minerals 420 #:gas 150
                     #:supply-used 46 #:supply-cap 54 #:mineral-harvesters 30 #:gas-harvesters 6
                     #:ready-bldgs (hasheq 'nexus 2 'pylon 4 'gateway 2 'assimilator 2 'cybernetics-core 1 'stargate 1 'robotics-facility 1)
                     #:open-slots (hasheq 'worker 30 'townhall-any 2 'gateway 2 'robotics-facility 1)
                     #:units (hasheq 'probe 36 'adept 1 'oracle 1 'zealot 2)
                     #:owm (mk-owm-summary #:frame 5824 #:enemy-race 'Zerg #:confirmed-bases 3 #:est-workers 35
                                           #:believed-army-sup 26 #:believed-army-val 1200
                                           #:known-bldgs (hasheq 'hatchery 3 'roach-warren 1)
                                           #:known-units (hasheq 'roach 10 'zergling 16))
                     #:override-playbook pvz-pb)))
  (define-values (sb-unpow-x sb-unpow-y)
    (solve-pro-simcity-layout-placement
     'shield-battery 'Protoss 28.0 150.0 65.0 149.0 #:enemy-x 140.0 #:enemy-y 36.0
     #:ally-bldgs (list (mk-fp-unit 1 'nexus 28.0 150.0) (mk-fp-unit 2 'nexus 65.0 149.0)
                        (mk-fp-unit 3 'pylon 29.0 145.0))
     #:placement-dir 'natural))
  (define-values (sb-nat-x sb-nat-y)
    (solve-pro-simcity-layout-placement
     'shield-battery 'Protoss 28.0 150.0 65.0 149.0 #:enemy-x 140.0 #:enemy-y 36.0
     #:ally-bldgs (list (mk-fp-unit 1 'nexus 28.0 150.0) (mk-fp-unit 2 'nexus 65.0 149.0)
                        (mk-fp-unit 3 'pylon 29.0 145.0) (mk-fp-unit 4 'pylon 62.0 142.0))
     #:placement-dir 'natural))
  (define z-mins (list (hasheq 'x 36.0 'y 38.0) (hasheq 'x 37.0 'y 35.0) (hasheq 'x 40.0 'y 35.0)))
  (define z-geys (list (hasheq 'x 49.0 'y 37.0) (hasheq 'x 46.0 'y 33.0)))
  (define-values (sp1-x sp1-y)
    (solve-pro-simcity-layout-placement
     'spore-crawler 'Zerg 42.0 40.0 42.0 70.0 #:enemy-x 140.0 #:enemy-y 140.0
     #:ally-bldgs (list (mk-fp-unit 10 'hatchery 42.0 40.0)
                        (mk-fp-unit 11 'extractor 49.0 37.0) (mk-fp-unit 12 'extractor 46.0 33.0))
     #:mineral-patches z-mins #:geysers z-geys))
  (define-values (sp2-x sp2-y)
    (solve-pro-simcity-layout-placement
     'spore-crawler 'Zerg 42.0 40.0 42.0 70.0 #:enemy-x 140.0 #:enemy-y 140.0
     #:ally-bldgs (list (mk-fp-unit 10 'hatchery 42.0 40.0)
                        (mk-fp-unit 11 'extractor 49.0 37.0) (mk-fp-unit 12 'extractor 46.0 33.0)
                        (mk-fp-unit 13 'spore-crawler 35.0 43.0))
     #:mineral-patches z-mins #:geysers z-geys))
  (check-true (and (eq? (bo-playbook-id (bo-front-result-active-playbook (macro-step-output-bo-front out-banshee))) 'ZvT-16-HATCH-MACRO)
                   (bo-front-result-handoff-active? (macro-step-output-bo-front out-banshee))
                   (eq? (bo-playbook-id (bo-front-result-active-playbook (macro-step-output-bo-front out-spire))) 'ZvZ-16-HATCH-BANE-ROACH)
                   (bo-front-result-handoff-active? (macro-step-output-bo-front out-spire))
                   (eq? (macro-step-output-posture out-zflood) 'defend-rush)
                   (not (orders-have-sym? (macro-step-output-orders out-zflood) 'nexus))
                   (not sb-unpow-x) (not sb-unpow-y)
                   (real? sb-nat-x) (<= (sqrt (+ (sqr (- sb-nat-x 65.0)) (sqr (- sb-nat-y 149.0)))) 15.0)
                   (real? sp1-x) (<= (sqrt (+ (sqr (- sp1-x 49.0)) (sqr (- sp1-y 37.0)))) 10.5)
                   (real? sp2-x) (<= (sqrt (+ (sqr (- sp2-x 49.0)) (sqr (- sp2-y 37.0)))) 11.0))
              "w44-lane2: Ground-only cheese AA/cloak graduation, Zerg Roach-Ling flood defend-rush, >=2b ShieldBattery non-Main guard, and joint Spore coverage")

  ;; W45-OPEN-2: Hidden-RW unit-inferred Roach flood & MetabolicBoost Speedling flood abort PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON into defend-rush
  (define out-zflood-rw0
    (step-macro-engine! (make-macro-engine-state)
      (mk-step-input #:frame 5824 #:race 'Protoss #:enemy-race 'Zerg #:minerals 420 #:gas 150
                     #:supply-used 46 #:supply-cap 54 #:mineral-harvesters 30 #:gas-harvesters 6
                     #:ready-bldgs (hasheq 'nexus 2 'pylon 4 'gateway 2 'assimilator 2 'cybernetics-core 1 'stargate 1 'robotics-facility 1)
                     #:open-slots (hasheq 'worker 30 'townhall-any 2 'gateway 2 'robotics-facility 1)
                     #:units (hasheq 'probe 36 'adept 1 'oracle 1 'zealot 2)
                     #:owm (mk-owm-summary #:frame 5824 #:enemy-race 'Zerg #:confirmed-bases 3 #:est-workers 34
                                           #:believed-army-sup 18 #:believed-army-val 750
                                           #:known-bldgs (hasheq 'hatchery 3) ; hidden RoachWarren!
                                           #:known-units (hasheq 'roach 3 'zergling 10))
                     #:override-playbook pvz-pb)))
  (define out-zflood-ling
    (step-macro-engine! (make-macro-engine-state)
      (mk-step-input #:frame 6272 #:race 'Protoss #:enemy-race 'Zerg #:minerals 420 #:gas 150
                     #:supply-used 46 #:supply-cap 54 #:mineral-harvesters 30 #:gas-harvesters 6
                     #:ready-bldgs (hasheq 'nexus 2 'pylon 4 'gateway 2 'assimilator 2 'cybernetics-core 1 'stargate 1 'robotics-facility 1)
                     #:open-slots (hasheq 'worker 30 'townhall-any 2 'gateway 2 'robotics-facility 1)
                     #:units (hasheq 'probe 36 'adept 1 'oracle 1 'zealot 2)
                     #:anchors-xy (hasheq 'enemy-upgrades '(metabolic-boost))
                     #:owm (mk-owm-summary #:frame 6272 #:enemy-race 'Zerg #:confirmed-bases 2 #:est-workers 32
                                           #:believed-army-sup 16 #:believed-army-val 720
                                           #:known-bldgs (hasheq 'hatchery 2)
                                           #:known-units (hasheq 'zergling 14))
                     #:override-playbook pvz-pb)))
  (check-true (and (eq? (macro-step-output-posture out-zflood-rw0) 'defend-rush)
                   (bo-front-result-handoff-active? (macro-step-output-bo-front out-zflood-rw0))
                   (not (orders-have-sym? (macro-step-output-orders out-zflood-rw0) 'nexus))
                   (eq? (macro-step-output-posture out-zflood-ling) 'defend-rush)
                   (bo-front-result-handoff-active? (macro-step-output-bo-front out-zflood-ling)))
              "w45-open-2: Hidden-RW Roaches <=270s and MetabolicBoost >=12 Speedlings <=330s immediately abort PvZ into defend-rush handoff")

  ;; W45-OPEN-3: Innate-Hatchery-creep Natural Spore fallback (3.5..5.2t) beats secondary Main Extractor Spore
  (define nat-creep-grids
    (hasheq 'width 120 'height 120
            'placement-ref (lambda (_x _y) #t)
            'pathing-ref (lambda (_x _y) #t)
            'height-ref (lambda (_x _y) 8.0)
            'creep-ref (lambda (x y)
                         (or (and (<= 28 x 58) (<= 28 y 54)) ; Main fully crept
                             (<= (sqrt (+ (sqr (- x 42.0)) (sqr (- y 70.0)))) 5.3))))) ; Fresh Natural innate creep <= 5.3t only!
  (define z-mins2 (append z-mins (list (hasheq 'x 36.0 'y 76.0) (hasheq 'x 39.0 'y 77.0) (hasheq 'x 42.0 'y 78.0))))
  (define-values (nat-sp-x nat-sp-y)
    (solve-pro-simcity-layout-placement
     'spore-crawler 'Zerg 42.0 40.0 42.0 70.0 #:enemy-x 100.0 #:enemy-y 100.0
     #:ally-bldgs (list (mk-fp-unit 10 'hatchery 42.0 40.0) (mk-fp-unit 11 'extractor 53.0 37.0)
                        (mk-fp-unit 13 'spore-crawler 35.0 43.0) (mk-fp-unit 14 'hatchery 42.0 70.0))
     #:mineral-patches z-mins2 #:geysers z-geys
     #:map-grids nat-creep-grids))
  (check-true (and (real? nat-sp-x)
                   (<= (sqrt (+ (sqr (- nat-sp-x 42.0)) (sqr (- nat-sp-y 70.0)))) 6.0))
              "w45-open-3: Uncovered fresh Natural gets innate-creep Spore (3.5..5.2t) BEFORE secondary Main Extractor Spore")

  ;; W45-P1: 14.5t SiegeTank camp check + exponential repeat-death backoff (2688f * 2^(k-1)) + resource/risk/death pad ranking
  (define pads-p1 (list (hash 'x 97.0 'y 77.0 'remaining-resources 8000)
                        (hash 'x 36.0 'y 88.0 'remaining-resources 14000)
                        (hash 'x 80.0 'y 32.0 'remaining-resources 6000)))
  (define ths-p1 (list (hash 'id 1 'type 'command-center 'x 32.0 'y 32.0) (hash 'id 2 'type 'command-center 'x 58.0 'y 32.0)))
  (define-values (p1-sg-x _sg-y)
    (select-uncamped-expansion-pad pads-p1 #f #:base-x 32.0 #:base-y 32.0 #:nat-x 58.0 #:nat-y 32.0
                                   #:third-x 97.0 #:third-y 77.0 #:enemy-x 150.0 #:enemy-y 150.0
                                   #:townhalls ths-p1 #:enemy-units (list (hash 'id 99 'type 'siege-tank-sieged 'x 110.5 'y 77.0)) ; 13.5t
                                   #:frame 6000 #:posture 'hold))
  (define-values (p1-exp-x _exp-y)
    (select-uncamped-expansion-pad (list '(97.0 . 77.0) '(80.0 . 32.0)) #f #:base-x 32.0 #:base-y 32.0 #:nat-x 58.0 #:nat-y 32.0
                                   #:third-x 97.0 #:third-y 77.0 #:enemy-x 150.0 #:enemy-y 150.0
                                   #:townhalls ths-p1
                                   #:destroyed-th-pads (list (vector 97.0 77.0 3000) (vector 97.0 77.0 5000)) ; k=2 -> 5376f cd!
                                   #:frame 9000 #:posture 'hold)) ; +4000f > 2688f but < 5376f!
  (check-true (and (= p1-sg-x 36.0) (= p1-exp-x 80.0))
              "w45-p1: 14.5t SiegeTank blocks center pad, resource+risk ranking picks richest safe pad, and k=2 backoff blocks for 5376f")

  ;; W46-O7c (#5183218): Reject pads with live/OWM enemy combat within 18.0t in last 120s OR >= 2 recent worker deaths within 14.0t
  (define pads-o7c (list (hash 'x 58.0 'y 32.0 'remaining-resources 12000) ; natural camped by OWM Tempest at 16.5t
                         (hash 'x 97.0 'y 77.0 'remaining-resources 12000) ; pad with 2 recent worker deaths within 14.0t
                         (hash 'x 36.0 'y 88.0 'remaining-resources 10000))) ; safest uncontested mineral-rich pad
  (define ths-o7c (list (hash 'id 1 'type 'nexus 'x 32.0 'y 32.0)))
  (define-values (o7c-x _o7c-y)
    (select-uncamped-expansion-pad
     pads-o7c #t
     #:base-x 32.0 #:base-y 32.0 #:nat-x 58.0 #:nat-y 32.0 #:third-x 97.0 #:third-y 77.0
     #:enemy-x 150.0 #:enemy-y 150.0 #:townhalls ths-o7c #:frame 20000 #:posture 'hold
     #:owm-enemy-units (list (hash 'id 701 'type 'tempest 'x 74.5 'y 32.0 'last-seen-frame 18500)) ; 16.5t <= 18.0t, 67s <= 120s
     #:worker-deaths (list (vector 90.0 77.0 19200) (vector 102.0 77.0 19600)))) ; 2 deaths within 14.0t
  (check-true (= o7c-x 36.0)
              "w46-o7c: Rejects natural with OWM Tempest <=18t & pad with >=2 worker deaths <=14t in favor of safest uncontested pad"))

;; =============================================================================
;; Wave 48 Lane 3 Regression Suite (`w48-infra-cc-stargate`):
;;   1. Unbreached Terran 3rd CC NOT frozen at 6:00 by blind defend-rush (`#5185510`)
;;   2. Post-vc-fallback Terran prompt 1st Factory & 2nd/3rd CC catchup (`#5185025`)
;;   3. Terran 2nd/3rd Factory vs Roach/Hydra/Lurker & TvT Reactor/2nd Starport (`#5185875`, `#5185510`)
;;   4. Protoss immediate 2-3 Stargates & Fleet Beacon on confirmed BC / capital air (`#5186054`)
;; =============================================================================
(printf "[W48-L3] Verifying Wave 48 Lane 3 Terran 3rd CC, post-vc Factory/Expand, Multi-Factory/TvT Starport, & Protoss Anti-BC Stargates...\n")

(let ()
  ;; (1) Terran 3rd CC at 6:00 (`f=8064`) NOT frozen by blind `defend-rush` with zero home perimeter threat (`#5185510`)
  (define fp-distant-tvt
    (build-frame-perception
     8064
     (list (mk-fp-unit 101 'marine 52.0 34.0) (mk-fp-unit 102 'siege-tank 53.0 34.0))
     (list (mk-fp-unit 201 'orbital-command 32.0 32.0) (mk-fp-unit 202 'orbital-command 52.0 32.0)
           (mk-fp-unit 203 'barracks 38.0 36.0) (mk-fp-unit 204 'factory 38.0 40.0) (mk-fp-unit 205 'starport 38.0 44.0))
     (list (mk-fp-unit 901 'siege-tank-sieged 118.0 112.0) (mk-fp-unit 902 'viking-fighter 116.0 110.0))
     '()
     #:race 'Terran #:minerals 460 #:vespene 150 #:supply-used 62 #:supply-cap 86))
  (define owm-blind-tvt
    (mk-owm-summary #:frame 8064 #:enemy-race 'Terran #:confirmed-bases 1 #:est-workers 24
                    #:believed-army-sup 26 #:believed-army-val 1800 #:imminent-sup 14
                    #:known-units (hasheq 'siege-tank 3 'viking-fighter 2 'reaper 3)
                    #:known-bldgs (hasheq 'barracks 2 'factory 1 'starport 1)))
  (define inp-tvt-6m
    (mk-step-input #:frame 8064 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 460 #:gas 150 #:supply-used 62 #:supply-cap 86
                   #:mineral-harvesters 30 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 6 'refinery 3
                                         'barracks 3 'barracks-techlab 1 'barracks-reactor 2
                                         'factory 1 'factory-techlab 1 'starport 1)
                   #:open-slots (hasheq 'worker 30 'townhall-any 2 'barracks-reactor 2 'factory-techlab 1 'starport-bare 1)
                   #:units (hasheq 'scv 38 'marine 12 'marauder 3 'siege-tank 2 'viking-fighter 1)
                   #:perception fp-distant-tvt
                   #:owm owm-blind-tvt))
  (define bo-blind-rush
    (bo-front-result #f 'blind-rush-branch #t 'defend-rush '() 0 #f #f))
  (define ldg-tvt-6m (make-resource-ledger inp-tvt-6m))
  (define plan-tvt-6m (plan-worker-and-expand! (make-macro-engine-state) ldg-tvt-6m inp-tvt-6m bo-blind-rush))
  (check-false (eq? (worker-expand-plan-posture plan-tvt-6m) 'defend-rush)
               "w48-l3-1a: Blind forced defend-rush at 6:00 with 0 enemies within 32t clears out of defend-rush")
  (check-true (>= (worker-expand-plan-target-bases plan-tvt-6m) 3)
              "w48-l3-1b: Unbreached Terran at 6:00 sets B* >= 3 despite blind OWM b=1/1")
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'command-center))
                     (ledger-committed-requests ldg-tvt-6m))
              "w48-l3-1c: Unbreached Terran at 6:00 with 460M immediately commits 3rd Command Center")
  ;; Converse safety check: real enemy push within 24t of bases STILL holds defend-rush!
  (define fp-real-threat
    (build-frame-perception
     8064
     (list (mk-fp-unit 101 'marine 52.0 34.0))
     (list (mk-fp-unit 201 'orbital-command 32.0 32.0) (mk-fp-unit 202 'orbital-command 52.0 32.0))
     (list (mk-fp-unit 901 'siege-tank-sieged 66.0 32.0) (mk-fp-unit 902 'marauder 64.0 33.0)
           (mk-fp-unit 903 'marauder 64.0 31.0))
     '()
     #:race 'Terran #:minerals 460 #:vespene 150 #:supply-used 62 #:supply-cap 86))
  (define inp-real-threat (struct-copy macro-step-input inp-tvt-6m [perception fp-real-threat]))
  (define plan-real-threat
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-real-threat) inp-real-threat bo-blind-rush))
  (check-equal? (worker-expand-plan-posture plan-real-threat) 'defend-rush
                "w48-l3-1d: Active enemy combat within 32t of own bases preserves defend-rush posture")

  ;; (2) Post-vc-fallback Terran prompt 1st Factory & 2nd/3rd CC catchup without sav=command-center drop (`#5185025`)
  (define bo-vc-fallback
    (bo-front-result #f 'cheese-fallback-followup #t #f '() 0 #f #f))
  (define inp-vc-fac1
    (mk-step-input #:frame 4300 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 180 #:gas 110 #:supply-used 28 #:supply-cap 39
                   #:mineral-harvesters 15 #:gas-harvesters 3
                   #:ready-bldgs (hasheq 'command-center 1 'supply-depot 2 'barracks 2 'refinery 1)
                   #:open-slots (hasheq 'worker 15 'townhall-any 1 'barracks-bare 2)
                   #:units (hasheq 'scv 18 'marine 8)
                   #:owm (mk-owm-summary #:frame 4300 #:enemy-race 'Zerg #:confirmed-bases 2)))
  (define ldg-vc-fac1 (make-resource-ledger inp-vc-fac1))
  (define we-vc-fac1 (worker-expand-plan 'macro-expand 26 2 4.0 8.0 1.0 #t 0.0 #f))
  (run-infra-scaler! ldg-vc-fac1 inp-vc-fac1 bo-vc-fallback we-vc-fac1 (hasheq 'marine 0.7 'siege-tank 0.3))
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'factory))
                     (ledger-committed-requests ldg-vc-fac1))
              "w48-l3-2a: Post-vc-fallback Terran with ready Barracks + Refinery immediately builds 1st Factory")

  (define fp-camped-third
    (build-frame-perception
     7544
     (list (mk-fp-unit 111 'marine 52.0 34.0))
     (list (mk-fp-unit 211 'orbital-command 32.0 32.0) (mk-fp-unit 212 'orbital-command 52.0 32.0))
     (list (mk-fp-unit 911 'zergling 72.0 32.0) (mk-fp-unit 912 'zergling 73.0 32.0)) ; camping third at (72,32)!
     '()
     #:race 'Terran #:minerals 210 #:vespene 80 #:supply-used 54 #:supply-cap 78))
  (define inp-vc-3cc-save
    (mk-step-input #:frame 7544 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 210 #:gas 80 #:supply-used 54 #:supply-cap 78
                   #:mineral-harvesters 18 #:gas-harvesters 6 ; low 17.4 M/s -> missing 190M is ~10.9s; after 50M SCV would be 13.8s > 12s!
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 5 'refinery 2
                                         'barracks 2 'factory 1 'factory-techlab 1)
                   #:open-slots (hasheq 'worker 18 'townhall-any 2 'barracks-bare 2 'factory-techlab 1)
                   #:units (hasheq 'scv 24 'marine 12 'siege-tank 2)
                   #:perception fp-camped-third
                   #:owm (mk-owm-summary #:frame 7544 #:enemy-race 'Zerg #:confirmed-bases 4 #:believed-army-sup 20)))
  (define ldg-vc-3cc-save (make-resource-ledger inp-vc-3cc-save))
  (define plan-vc-3cc-save
    (plan-worker-and-expand! (make-macro-engine-state) ldg-vc-3cc-save inp-vc-3cc-save bo-vc-fallback))
  (check-true (>= (worker-expand-plan-target-bases plan-vc-3cc-save) 3)
              "w48-l3-2b: Post-vc-fallback Terran on 2b vs 4b Zerg targets >= 3 bases")
  (check-true (reservations-have-sym? (resource-ledger-reservations ldg-vc-3cc-save) 'command-center)
              "w48-l3-2c: Post-vc-fallback Terran holds 3rd CC T0-survival reservation cleanly across low m-rate")
  (define inp-vc-3cc-buy (struct-copy macro-step-input inp-vc-3cc-save [minerals 420]))
  (define ldg-vc-3cc-buy (make-resource-ledger inp-vc-3cc-buy))
  (plan-worker-and-expand! (make-macro-engine-state) ldg-vc-3cc-buy inp-vc-3cc-buy bo-vc-fallback)
  (define cc-req-buy
    (findf (lambda (r) (eq? (ledger-request-id r) 'command-center))
           (ledger-committed-requests ldg-vc-3cc-buy)))
  (check-not-false cc-req-buy
                   "w48-l3-2d: Post-vc-fallback Terran commits 3rd CC immediately at 420M before SCV nibble")
  (check-false (ledger-request-hint-xy cc-req-buy)
               "w48-l3-2e: Visibly camped third pad clears rigid hint-xy to allow alternate safe pad")

  ;; (3) Terran Multi-Factory Scaling vs Roach/Hydra/Lurker (`#5185875`) & TvT Reactor/2nd Starport (`#5185510`)
  (define owm-roach-hydra
    (mk-owm-summary #:frame 8960 #:enemy-race 'Zerg #:confirmed-bases 4
                    #:believed-army-sup 42 #:believed-army-val 2600
                    #:known-units (hasheq 'roach 10 'hydralisk 8 'lurker 4)))
  (define inp-fac2
    (mk-step-input #:frame 8960 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 300 #:gas 180 #:supply-used 72 #:supply-cap 94
                   #:mineral-harvesters 32 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 7 'refinery 2
                                         'barracks 3 'barracks-techlab 1 'barracks-reactor 2
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1)
                   #:open-slots (hasheq 'worker 32 'townhall-any 2 'factory-techlab 1)
                   #:units (hasheq 'scv 38 'marine 20 'siege-tank 2 'medivac 2)
                   #:owm owm-roach-hydra))
  (define ldg-fac2 (make-resource-ledger inp-fac2))
  (run-infra-scaler! ldg-fac2 inp-fac2 #f (worker-expand-plan 'macro-expand 44 3 20.0 30.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.50 'marauder 0.15 'siege-tank 0.25 'medivac 0.10))
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'factory))
                     (ledger-committed-requests ldg-fac2))
              "w48-l3-3a: Terran on 2b/38w scales to 2nd Factory vs heavy Roach/Hydra/Lurker")

  (define inp-fac3
    (mk-step-input #:frame 11200 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 350 #:gas 200 #:supply-used 105 #:supply-cap 130
                   #:mineral-harvesters 36 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 10 'refinery 4
                                         'barracks 5 'barracks-techlab 2 'barracks-reactor 3
                                         'factory 2 'factory-techlab 2 'starport 1 'starport-reactor 1)
                   #:open-slots (hasheq 'worker 36 'townhall-any 3 'factory-techlab 1)
                   #:units (hasheq 'scv 48 'marine 30 'siege-tank 4 'medivac 4)
                   #:owm owm-roach-hydra))
  (define ldg-fac3 (make-resource-ledger inp-fac3))
  (run-infra-scaler! ldg-fac3 inp-fac3 #f (worker-expand-plan 'macro-expand 60 4 24.0 48.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.45 'marauder 0.15 'siege-tank 0.30 'medivac 0.10))
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'factory))
                     (ledger-committed-requests ldg-fac3))
              "w48-l3-3b: Terran on 3b/48w/4ref scales to 3rd Factory vs heavy Roach/Hydra/Lurker")

  (define owm-tvt-air
    (mk-owm-summary #:frame 8960 #:enemy-race 'Terran #:confirmed-bases 3
                    #:believed-army-sup 36 #:believed-army-val 2600
                    #:known-units (hasheq 'siege-tank 6 'viking-fighter 5 'liberator 3)
                    #:known-bldgs (hasheq 'factory 2 'starport 2 'starport-techlab 1)))
  (define inp-tvt-rx
    (mk-step-input #:frame 8960 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 300 #:gas 180 #:supply-used 76 #:supply-cap 102
                   #:mineral-harvesters 32 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 8 'refinery 4
                                         'barracks 3 'barracks-techlab 1 'barracks-reactor 2
                                         'factory 2 'factory-techlab 2 'starport 1)
                   #:open-slots (hasheq 'worker 32 'townhall-any 3 'starport-bare 1 'factory-techlab 1)
                   #:units (hasheq 'scv 44 'marine 16 'siege-tank 4 'viking-fighter 2)
                   #:owm owm-tvt-air))
  (define ldg-tvt-rx (make-resource-ledger inp-tvt-rx))
  (define addons-tvt-rx
    (run-infra-scaler! ldg-tvt-rx inp-tvt-rx #f (worker-expand-plan 'macro-expand 54 3 22.0 34.0 1.0 #t 0.0 #f)
                       (hasheq 'marine 0.35 'siege-tank 0.35 'viking-fighter 0.20 'raven 0.10)))
  (check-equal? (hash-ref addons-tvt-rx 'starport-reactor 0) 1
                "w48-l3-3c: TvT air-control war prioritizes Reactor on Starport #1 for 2x Viking throughput")
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'starport-reactor))
                     (ledger-committed-requests ldg-tvt-rx))
              "w48-l3-3d: TvT air-control war commits starport-reactor immediately on bare Starport")
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'starport))
                     (ledger-committed-requests ldg-tvt-rx))
              "w48-l3-3e: TvT air-control war on 3b/44w scales to 2nd Starport")

  ;; (4) Protoss immediate 2-3 Stargate & Fleet Beacon scaling on confirmed Battlecruiser >= 1 (`#5186054`)
  (define owm-1bc
    (mk-owm-summary #:frame 8064 #:enemy-race 'Terran #:confirmed-bases 2
                    #:believed-army-sup 14 #:believed-army-val 1200
                    #:req-aa? #t
                    #:known-units (hasheq 'battlecruiser 1 'marine 4)
                    #:known-bldgs (hasheq 'starport 2 'fusion-core 1)))
  (define inp-p-2b-bc1
    (mk-step-input #:frame 8064 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 300 #:gas 250 #:supply-used 62 #:supply-cap 86
                   #:mineral-harvesters 28 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 6 'assimilator 2 'gateway 3 'warp-gate 3
                                         'cybernetics-core 1 'robotics-facility 1 'stargate 1)
                   #:open-slots (hasheq 'worker 28 'townhall-any 2 'warp-gate 3 'stargate 1)
                   #:units (hasheq 'probe 34 'stalker 8 'void-ray 1)
                   #:researched-upgrades '(warp-gate-research)
                   #:owm owm-1bc))
  (define ldg-p-2b-bc1 (make-resource-ledger inp-p-2b-bc1))
  (run-infra-scaler! ldg-p-2b-bc1 inp-p-2b-bc1 #f (worker-expand-plan 'macro-expand 44 2 10.0 20.0 1.0 #t 0.0 #f)
                     (hasheq 'stalker 0.50 'void-ray 0.35 'tempest 0.15))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'stargate) (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-p-2b-bc1))
              "w48-l3-4a: Protoss on 2b with confirmed BC >= 1 immediately commits 2nd Stargate at T1-core")

  (define inp-p-3b-bc1
    (mk-step-input #:frame 9408 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 300 #:gas 250 #:supply-used 86 #:supply-cap 110
                   #:mineral-harvesters 36 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 8 'assimilator 4 'gateway 5 'warp-gate 5
                                         'cybernetics-core 1 'robotics-facility 1 'stargate 2)
                   #:open-slots (hasheq 'worker 36 'townhall-any 3 'warp-gate 5 'stargate 2)
                   #:units (hasheq 'probe 48 'stalker 12 'void-ray 3)
                   #:researched-upgrades '(warp-gate-research)
                   #:owm owm-1bc))
  (define ldg-p-3b-bc1 (make-resource-ledger inp-p-3b-bc1))
  (run-infra-scaler! ldg-p-3b-bc1 inp-p-3b-bc1 #f (worker-expand-plan 'macro-expand 58 3 12.0 36.0 1.0 #t 0.0 #f)
                     (hasheq 'stalker 0.45 'void-ray 0.35 'tempest 0.20))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'stargate) (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-p-3b-bc1))
              "w48-l3-4b: Protoss on 3b with confirmed BC >= 1 immediately commits 3rd Stargate at T1-core")

  ;; Confirmed >= 2 BCs (12 capital-air supply) unlocks Fleet Beacon at T1-core!
  (define owm-2bc
    (mk-owm-summary #:frame 10752 #:enemy-race 'Terran #:confirmed-bases 3
                    #:believed-army-sup 20 #:believed-army-val 1800
                    #:req-aa? #t
                    #:known-units (hasheq 'battlecruiser 2 'marine 4)
                    #:known-bldgs (hasheq 'starport 3 'fusion-core 1)))
  (define inp-p-2b-fb
    (mk-step-input #:frame 10752 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 350 #:gas 250 #:supply-used 74 #:supply-cap 94
                   #:mineral-harvesters 30 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 7 'assimilator 3 'gateway 4 'warp-gate 4
                                         'cybernetics-core 1 'stargate 2)
                   #:open-slots (hasheq 'worker 30 'townhall-any 2 'warp-gate 4 'stargate 2)
                   #:units (hasheq 'probe 36 'stalker 10 'void-ray 4)
                   #:researched-upgrades '(warp-gate-research)
                   #:owm owm-2bc))
  (define ldg-p-2b-fb (make-resource-ledger inp-p-2b-fb))
  (run-infra-scaler! ldg-p-2b-fb inp-p-2b-fb #f (worker-expand-plan 'macro-expand 48 3 16.0 34.0 1.0 #t 0.0 #f)
                     (hasheq 'stalker 0.40 'void-ray 0.35 'tempest 0.25))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'fleet-beacon) (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-p-2b-fb))
              "w48-l3-4c: Protoss on >= 2b with >= 2 BCs (>= 12 capital-air supply) immediately commits Fleet Beacon at T1-core"))

;; =============================================================================
;; Wave 49 Lane 3: Midgame 4th-Base Combat Floor, Tech-Concurrency Discipline,
;;                 Universal Terran 3rd CC Unbreached Commit, & Endgame Anti-Float Air Unlock
;; =============================================================================
(printf "[W49-L3] Verifying Wave 49 Lane 3 Midgame Army Floor, Tech Concurrency, Universal TvZ 3rd CC, & Anti-Float Air Unlock...\n")
(let ()
  ;; (1) W49-OPEN-2 Protoss (`#5186614`): 1,500 army (~14 sup) at 7:25 holds 4th Nexus & builds Gateways >= 6
  ;;     before opening a 2nd independent tech branch (`stargate` / 2nd `robotics-facility`); 45 sup expands cleanly!
  (define owm-pvt-7m25
    (mk-owm-summary #:frame 9968 #:enemy-race 'Terran #:confirmed-bases 3
                    #:believed-army-sup 48 #:believed-army-val 4200 #:imminent-sup 10
                    #:known-units (hasheq 'marine 20 'marauder 10 'siege-tank 4 'medivac 4)
                    #:known-bldgs (hasheq 'barracks 5 'factory 2 'starport 1)))
  (define inp-p-7m25-thin
    (mk-step-input #:frame 9968 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 520 #:gas 260 #:supply-used 62 #:supply-cap 94
                   #:mineral-harvesters 36 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 9 'assimilator 4 'warp-gate 4
                                         'cybernetics-core 1 'twilight-council 1
                                         'robotics-facility 1 'robotics-bay 1 'forge 1)
                   #:open-slots (hasheq 'worker 36 'townhall-any 3 'warp-gate 4 'gateway 4 'robotics-facility 1)
                   #:units (hasheq 'probe 48 'stalker 5 'immortal 1) ; 14 combat supply (~1250-1500 army value)
                   #:researched-upgrades '(warp-gate-research)
                   #:owm owm-pvt-7m25))
  (define ldg-p-thin (make-resource-ledger inp-p-7m25-thin))
  (define plan-p-thin (plan-worker-and-expand! (make-macro-engine-state) ldg-p-thin inp-p-7m25-thin #f))
  (check-true (<= (worker-expand-plan-target-bases plan-p-thin) 3)
              (format "w49-l3-1a: Protoss with 14 sup army at 7:25 holds 4th Nexus (got B*=~a)"
                      (worker-expand-plan-target-bases plan-p-thin)))
  (check-false (ormap (lambda (r) (eq? (ledger-request-id r) 'nexus))
                      (ledger-committed-requests ldg-p-thin))
               "w49-l3-1b: Protoss with ~14 sup army at 7:25 does NOT commit naked 4th Nexus")

  ;; Simulate Stage 4 attempting a redundant `stargate` on 4 Gateways while Robo + RoboBay are already open
  (define ldg-p-tech (make-resource-ledger inp-p-7m25-thin))
  (ledger-try-commit!
   ldg-p-tech
   (ledger-request 'stargate 'counter-comp 'T1-core 'build 150 150 0 'worker 0.0 1 #f 'redundant-branch))
  (run-infra-scaler! ldg-p-tech inp-p-7m25-thin #f plan-p-thin
                     (hasheq 'stalker 0.35 'zealot 0.25 'colossus 0.20 'void-ray 0.20))
  (check-false (ormap (lambda (r) (eq? (ledger-request-id r) 'stargate))
                      (ledger-committed-requests ldg-p-tech))
               "w49-l3-1c: Protoss below parity on 4 Gateways prunes/blocks 2nd independent Stargate branch (0 enemy air)")
  (check-false (ormap (lambda (r) (eq? (ledger-request-id r) 'robotics-facility))
                      (ledger-committed-requests ldg-p-tech))
               "w49-l3-1d: Protoss below parity on 4 Gateways does NOT build 2nd Robo before >= 6 Gateways")
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'gateway))
                     (ledger-committed-requests ldg-p-tech))
              "w49-l3-1e: Protoss below parity on 4 Gateways builds Gateways toward >= 6 foundation")

  ;; Converse: healthy 45-supply army at 7:25 expands cleanly to 4th Nexus!
  (define inp-p-7m25-healthy
    (mk-step-input #:frame 9968 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 520 #:gas 200 #:supply-used 97 #:supply-cap 126
                   #:mineral-harvesters 40 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 11 'assimilator 4 'warp-gate 6
                                         'cybernetics-core 1 'twilight-council 1
                                         'robotics-facility 1 'robotics-bay 1 'forge 1)
                   #:open-slots (hasheq 'worker 40 'townhall-any 3 'warp-gate 6 'gateway 6 'robotics-facility 1)
                   #:units (hasheq 'probe 52 'zealot 8 'stalker 9 'immortal 2 'colossus 1) ; 48 combat supply >= 34
                   #:researched-upgrades '(warp-gate-research)
                   #:owm owm-pvt-7m25))
  (define ldg-p-healthy (make-resource-ledger inp-p-7m25-healthy))
  (define plan-p-healthy (plan-worker-and-expand! (make-macro-engine-state) ldg-p-healthy inp-p-7m25-healthy #f))
  (check-true (>= (worker-expand-plan-target-bases plan-p-healthy) 4)
              "w49-l3-1f: Healthy 45+ sup Protoss army at 7:25 unlocks 4th Nexus cleanly")
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'nexus))
                     (ledger-committed-requests ldg-p-healthy))
              "w49-l3-1g: Healthy 45+ sup Protoss army at 7:25 commits 4th Nexus cleanly")

  ;; (2) W49-OPEN-2 Zerg (`#5185910`): at 6:30 with ~24 sup (~2,350 army), does NOT build
  ;;     RW + BN + HydraDen + LurkerDen + InfestationPit simultaneously; preserves urgent Spire/HydraDen vs air!
  (define owm-zvt-6m30
    (mk-owm-summary #:frame 8736 #:enemy-race 'Terran #:confirmed-bases 3
                    #:believed-army-sup 54 #:believed-army-val 4800 #:imminent-sup 12
                    #:known-units (hasheq 'marine 30 'marauder 8 'siege-tank 6 'medivac 4)
                    #:known-bldgs (hasheq 'barracks 5 'factory 2 'starport 1)))
  (define inp-z-6m30
    (mk-step-input #:frame 8736 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 560 #:gas 360 #:supply-used 80 #:supply-cap 110 #:larva-count 6
                   #:mineral-harvesters 36 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'extractor 4
                                         'roach-warren 1 'hydralisk-den 1)
                   #:open-slots (hasheq 'worker 36 'larva 6 'townhall-any 3)
                   #:units (hasheq 'drone 48 'queen 4 'zergling 16 'roach 4 'hydralisk 2) ; ~24 sup (< 45)
                   #:owm owm-zvt-6m30))
  (define ldg-z-6m30 (make-resource-ledger inp-z-6m30))
  (define plan-z-6m30 (plan-worker-and-expand! (make-macro-engine-state) ldg-z-6m30 inp-z-6m30 #f))
  (check-true (<= (worker-expand-plan-target-bases plan-z-6m30) 3)
              "w49-l3-2a: Zerg with ~24 sup army at 6:30 holds naked 4th Hatchery until army parity")
  ;; Simulate Stage 4 committing simultaneous BN + LurkerDen + InfestationPit at 6:30 with < 6 Hydras
  (ledger-try-commit!
   ldg-z-6m30
   (ledger-request 'baneling-nest 'counter-comp 'T1-core 'build 100 50 0 'worker 0.0 1 #f 'ztech-bn))
  (ledger-try-commit!
   ldg-z-6m30
   (ledger-request 'lurker-den 'counter-comp 'T1-core 'build 100 150 0 'worker 0.0 1 #f 'ztech-ld))
  (ledger-try-commit!
   ldg-z-6m30
   (ledger-request 'infestation-pit 'counter-comp 'T1-core 'build 100 100 0 'worker 0.0 1 #f 'ztech-ip))
  (run-infra-scaler! ldg-z-6m30 inp-z-6m30 #f plan-z-6m30
                     (hasheq 'zergling 0.25 'baneling 0.20 'roach 0.25 'hydralisk 0.20 'lurker 0.10))
  (check-false (ormap (lambda (r) (memq (ledger-request-id r) '(baneling-nest lurker-den infestation-pit)))
                      (ledger-committed-requests ldg-z-6m30))
               "w49-l3-2b: Zerg at 6:30 below parity prunes redundant BN+LurkerDen+InfestationPit bloat")

  ;; Concurrency cap: when 1 tech structure (hydralisk-den) is already in progress, block 2nd concurrent tech;
  ;; EXCEPT urgent Spire vs confirmed Battlecruiser is ALWAYS preserved!
  (define inp-z-inprog
    (struct-copy macro-step-input inp-z-6m30
                 [ready-bldg-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'extractor 4)]
                 [total-bldg-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'extractor 4 'hydralisk-den 1)]
                 [in-progress-etas-sec (hasheq 'hydralisk-den 20.0)]))
  (define ldg-z-inprog (make-resource-ledger inp-z-inprog))
  (ledger-try-commit!
   ldg-z-inprog
   (ledger-request 'roach-warren 'counter-comp 'T1-core 'build 150 0 0 'worker 0.0 1 #f 'ztech-rw))
  (run-infra-scaler! ldg-z-inprog inp-z-inprog #f plan-z-6m30 (hasheq 'roach 0.5 'hydralisk 0.5))
  (check-false (ormap (lambda (r) (eq? (ledger-request-id r) 'roach-warren))
                      (ledger-committed-requests ldg-z-inprog))
               "w49-l3-2c: Zerg below parity with 1 tech building already in progress allows 0 additional non-urgent tech")
  (define owm-zvt-bc
    (mk-owm-summary #:frame 8736 #:enemy-race 'Terran #:confirmed-bases 2 #:req-aa? #t
                    #:believed-army-sup 24 #:believed-army-val 2200
                    #:known-units (hasheq 'battlecruiser 2 'marine 6)
                    #:known-bldgs (hasheq 'starport 2 'fusion-core 1)))
  (define inp-z-bc (struct-copy macro-step-input inp-z-inprog [owm owm-zvt-bc]))
  (define ldg-z-bc (make-resource-ledger inp-z-bc))
  (ledger-try-commit!
   ldg-z-bc
   (ledger-request 'spire 'counter-comp 'T1-core 'build 200 200 0 'worker 0.0 1 #f 'urgent-spire))
  (run-infra-scaler! ldg-z-bc inp-z-bc #f plan-z-6m30 (hasheq 'corruptor 0.6 'hydralisk 0.4))
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'spire))
                     (ledger-committed-requests ldg-z-bc))
              "w49-l3-2d: Urgent Spire vs confirmed Battlecruisers is preserved even with another tech building in progress")

  ;; (3) W49-OPEN-4 Universal Terran 3rd-CC Unbreached Commit in TvZ (`#5185024`) & TvP
  (define fp-tvz-unbreached
    (build-frame-perception
     8736
     (append (for/list ([i (in-range 12)]) (mk-fp-unit (+ 301 i) 'marine (+ 50.0 (* 0.3 i)) 34.0))
             (list (mk-fp-unit 320 'marauder 52.0 35.0) (mk-fp-unit 321 'marauder 53.0 35.0)
                   (mk-fp-unit 322 'siege-tank 53.0 34.0)))
     (list (mk-fp-unit 401 'orbital-command 32.0 32.0) (mk-fp-unit 402 'orbital-command 52.0 32.0)
           (mk-fp-unit 403 'barracks 38.0 36.0) (mk-fp-unit 404 'factory 38.0 40.0) (mk-fp-unit 405 'starport 38.0 44.0))
     (list (mk-fp-unit 951 'roach 130.0 120.0) (mk-fp-unit 952 'zergling 132.0 122.0)) ; distant Zerg army
     '()
     #:race 'Terran #:minerals 420 #:vespene 140 #:supply-used 56 #:supply-cap 78))
  (define owm-tvz-6m30
    (mk-owm-summary #:frame 8736 #:enemy-race 'Zerg #:confirmed-bases 4
                    #:believed-army-sup 26 #:believed-army-val 1900 #:imminent-sup 10
                    #:known-units (hasheq 'queen 4 'zergling 16 'baneling 6 'roach 4)
                    #:known-bldgs (hasheq 'hatchery 4 'baneling-nest 1 'roach-warren 1)))
  (define inp-tvz-3cc
    (mk-step-input #:frame 8736 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 420 #:gas 140 #:supply-used 56 #:supply-cap 78
                   #:mineral-harvesters 28 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 6 'refinery 2
                                         'barracks 2 'barracks-techlab 1 'barracks-reactor 1
                                         'factory 1 'factory-techlab 1 'starport 1)
                   #:open-slots (hasheq 'worker 28 'townhall-any 2 'barracks-techlab-research 1
                                        'factory-techlab 1 'starport-bare 1)
                   #:units (hasheq 'scv 34 'marine 12 'marauder 2 'siege-tank 1)
                   #:perception fp-tvz-unbreached
                   #:owm owm-tvz-6m30))
  (define ldg-tvz-3cc (make-resource-ledger inp-tvz-3cc))
  ;; Pre-place a competing T1-core mineral reservation (`engineering-bay` / `factory`) that used to stall 400M CC
  (ledger-reserve!
   ldg-tvz-3cc
   (ledger-request 'engineering-bay 'bo 'T1-core 'build 125 0 0 'worker 0.0 1 #f 'competing-ebay))
  (define plan-tvz-3cc (plan-worker-and-expand! (make-macro-engine-state) ldg-tvz-3cc inp-tvz-3cc #f))
  (check-true (>= (worker-expand-plan-target-bases plan-tvz-3cc) 3)
              "w49-l3-3a: Unbreached TvZ Terran at 6:30 on 2b vs 4b Zerg sets B* >= 3")
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'command-center))
                     (ledger-committed-requests ldg-tvz-3cc))
              "w49-l3-3b: Unbreached TvZ Terran at 420M releases competing T1-core escrow and commits 3rd CC immediately")
  (check-false (reservations-have-sym? (resource-ledger-reservations ldg-tvz-3cc) 'command-center)
               "w49-l3-3c: Funded 420M TvZ 3rd CC commits cleanly instead of repeating sav=command-center")

  ;; Also verify low-bank TvZ (`210M`, missing 190M > 12s at 28w? wait 20w -> 19.3 M/s, 190/19.3 = 9.8s; at 170M -> 230/19.3 = 11.9s; at 160M -> 12.4s > 12s!)
  ;; holds a T0-survival 3rd CC reservation cleanly!
  (define inp-tvz-3cc-save
    (struct-copy macro-step-input inp-tvz-3cc
                 [minerals 165]
                 [mineral-harvesters 20]
                 [gas-harvesters 12]
                 [unit-counts (hasheq 'scv 32 'marine 10 'marauder 2 'siege-tank 1)]
                 [researched-upgrades '(stimpack combat-shield)]))
  (define ldg-tvz-3cc-save (make-resource-ledger inp-tvz-3cc-save))
  (plan-worker-and-expand! (make-macro-engine-state) ldg-tvz-3cc-save inp-tvz-3cc-save #f)
  (check-true (reservations-have-sym? (resource-ledger-reservations ldg-tvz-3cc-save) 'command-center)
              "w49-l3-3d: Unbreached TvZ Terran at 165M holds T0-survival 3rd CC escrow across >12s save horizon")

  ;; (4) W49-OPEN-3 Endgame Anti-Float Air-Tech Unlock (`#5186446`):
  ;;     >= 12:00, >= 90 sup, 0 visible enemies >= 45s vs Terran, 0 flyers -> unlocks 1 Starport / Stargate / Spire!
  (define fp-empty-endgame
    (build-frame-perception
     20160 ; 15:00
     (list (mk-fp-unit 501 'marauder 60.0 60.0) (mk-fp-unit 502 'siege-tank 62.0 60.0))
     (list (mk-fp-unit 601 'orbital-command 32.0 32.0) (mk-fp-unit 602 'orbital-command 52.0 32.0)
           (mk-fp-unit 603 'orbital-command 72.0 32.0) (mk-fp-unit 604 'planetary-fortress 92.0 32.0))
     '()
     '()
     #:race 'Terran #:minerals 800 #:vespene 500 #:supply-used 168 #:supply-cap 200))
  (define inp-af-t
    (mk-step-input #:frame 20160 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 800 #:gas 500 #:supply-used 168 #:supply-cap 200
                   #:mineral-harvesters 48 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 1 'supply-depot 18
                                         'refinery 6 'barracks 8 'factory 3) ; 0 Starports!
                   #:open-slots (hasheq 'worker 48 'townhall-any 4)
                   #:units (hasheq 'scv 60 'marine 30 'marauder 20 'siege-tank 12) ; 106 sup, 0 flyers!
                   #:perception fp-empty-endgame
                   #:anchors-xy (hasheq 'zero-visible-enemy-sec 60.0)))
  (define ldg-af-t (make-resource-ledger inp-af-t))
  (run-infra-scaler! ldg-af-t inp-af-t #f (worker-expand-plan 'macro-expand 60 6 0.0 106.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.50 'marauder 0.25 'siege-tank 0.25)) ; pure ground comp-mix!
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'starport))
                     (ledger-committed-requests ldg-af-t))
              "w49-l3-4a: Winning-endgame Terran sweep (>=12m, >=90 sup, >=45s 0-vis vs T, 0 flyers) unlocks 1 Starport")

  (define inp-af-p
    (mk-step-input #:frame 20160 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 800 #:gas 500 #:supply-used 164 #:supply-cap 200
                   #:mineral-harvesters 48 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 4 'pylon 18 'assimilator 6 'warp-gate 10
                                         'cybernetics-core 1 'robotics-facility 2 'robotics-bay 1) ; 0 Stargates!
                   #:open-slots (hasheq 'worker 48 'townhall-any 4)
                   #:units (hasheq 'probe 60 'zealot 20 'stalker 20 'immortal 4 'colossus 2) ; 108 sup, 0 flyers!
                   #:perception fp-empty-endgame
                   #:anchors-xy (hasheq 'zero-visible-enemy-sec 60.0)))
  (define ldg-af-p (make-resource-ledger inp-af-p))
  (run-infra-scaler! ldg-af-p inp-af-p #f (worker-expand-plan 'macro-expand 60 6 0.0 108.0 1.0 #t 0.0 #f)
                     (hasheq 'zealot 0.40 'stalker 0.40 'colossus 0.20))
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'stargate))
                     (ledger-committed-requests ldg-af-p))
              "w49-l3-4b: Winning-endgame Protoss sweep (>=12m, >=90 sup, >=45s 0-vis vs T, 0 flyers) unlocks 1 Stargate")

  (define inp-af-z
    (mk-step-input #:frame 20160 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 800 #:gas 500 #:supply-used 164 #:supply-cap 200 #:larva-count 8
                   #:mineral-harvesters 48 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'hatchery 4 'lair 1 'spawning-pool 1 'extractor 6
                                         'roach-warren 1 'hydralisk-den 1) ; 0 Spire!
                   #:open-slots (hasheq 'worker 48 'larva 8 'townhall-any 5)
                   #:units (hasheq 'drone 60 'queen 6 'roach 24 'hydralisk 20) ; 100 sup, 0 flyers!
                   #:perception fp-empty-endgame
                   #:anchors-xy (hasheq 'zero-visible-enemy-sec 60.0)))
  (define ldg-af-z (make-resource-ledger inp-af-z))
  (run-infra-scaler! ldg-af-z inp-af-z #f (worker-expand-plan 'macro-expand 60 6 0.0 100.0 1.0 #t 0.0 #f)
                     (hasheq 'roach 0.50 'hydralisk 0.50))
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'spire))
                     (ledger-committed-requests ldg-af-z))
              "w49-l3-4c: Winning-endgame Zerg sweep (>=12m, >=90 sup, >=45s 0-vis vs T, 0 flyers) unlocks 1 Spire"))

;; =============================================================================
;; Wave 50 Lane 1: Unclamped Macro Worker Saturation (W50-P0-1) & Terran Bio
;; Barracks 8-10 / Starport 2-3 Cap Infra Scaling (W50-P1-4)
;; =============================================================================
(printf "[W50-L1] Verifying Wave 50 Lane 1 Unclamped W*, Zerg 4:30 Drone Split, & Terran 8-10 Rax / <=2-3 Starport Cap...\n")
(let ()
  ;; (1) pro-curves contract preservation + pro-macro-target-workers-at physical saturation
  (check-true (<= (pro-target-workers-at 'Terran 'Terran 6720) 35.0)
              "w50-l1-1a: Legacy pro-target-workers-at preserves empirical curve contract")
  (check-true (>= (pro-macro-target-workers-at 'Terran 'Terran 6720 #:active-bases 2 #:active-geysers 2) 42.0)
              "w50-l1-1b: pro-macro-target-workers-at targets >= 42w on unbreached 2b+2g at 5:00")
  (check-true (>= (pro-macro-target-workers-at 'Protoss 'Protoss 9408 #:active-bases 3 #:active-geysers 4) 60.0)
              "w50-l1-1c: pro-macro-target-workers-at targets >= 60w on unbreached 3b+4g at 7:00")

  ;; (2) Unbreached 2-3 base TvT / TvP / PvP / ZvP at 5:00 (6720f) and 7:00 (9408f)
  (define fp-t-2b-5m
    (build-frame-perception
     6720
     (for/list ([i (in-range 8)]) (mk-fp-unit (+ 701 i) 'marine (+ 44.0 (* 0.3 i)) 34.0))
     (list (mk-fp-unit 801 'orbital-command 32.0 32.0) (mk-fp-unit 802 'orbital-command 52.0 32.0)
           (mk-fp-unit 803 'barracks 38.0 36.0) (mk-fp-unit 804 'factory 38.0 40.0) (mk-fp-unit 805 'starport 38.0 44.0))
     (list (mk-fp-unit 961 'marine 140.0 130.0) (mk-fp-unit 962 'marine 142.0 130.0))
     '()
     #:race 'Terran #:minerals 320 #:vespene 110 #:supply-used 46 #:supply-cap 62))
  (define owm-t-5m
    (mk-owm-summary #:frame 6720 #:enemy-race 'Terran #:confirmed-bases 2 #:confirmed-geysers 2
                    #:believed-army-sup 12 #:believed-army-val 900 #:imminent-sup 4
                    #:known-units (hasheq 'marine 8 'siege-tank 1)
                    #:known-bldgs (hasheq 'orbital-command 2 'barracks 2 'factory 1)))
  (define inp-tvt-5m
    (mk-step-input #:frame 6720 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 320 #:gas 110 #:supply-used 46 #:supply-cap 62
                   #:mineral-harvesters 26 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 5 'refinery 2
                                         'barracks 2 'barracks-techlab 1 'barracks-reactor 1
                                         'factory 1 'factory-techlab 1 'starport 1)
                   #:open-slots (hasheq 'worker 26 'townhall-any 2 'barracks-reactor 2)
                   #:units (hasheq 'scv 32 'marine 8 'siege-tank 1)
                   #:perception fp-t-2b-5m #:owm owm-t-5m))
  (define plan-tvt-5m
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-tvt-5m) inp-tvt-5m #f))
  (check-true (>= (worker-expand-plan-worker-target plan-tvt-5m) 42)
              (format "w50-l1-2a: Unbreached 2b TvT at 5:00 targets W* >= 42 instead of 33 (got ~a)"
                      (worker-expand-plan-worker-target plan-tvt-5m)))

  (define inp-tvp-5m
    (struct-copy macro-step-input inp-tvt-5m
                 [enemy-race 'Protoss]
                 [ready-bldg-counts (hasheq 'orbital-command 2 'supply-depot 5 'refinery 3
                                            'barracks 3 'barracks-techlab 1 'barracks-reactor 2
                                            'factory 1 'starport 1)]
                 [total-bldg-counts (hasheq 'orbital-command 2 'supply-depot 5 'refinery 3
                                            'barracks 3 'barracks-techlab 1 'barracks-reactor 2
                                            'factory 1 'starport 1)]
                 [owm (mk-owm-summary #:frame 6720 #:enemy-race 'Protoss #:confirmed-bases 2
                                      #:believed-army-sup 12 #:believed-army-val 950 #:imminent-sup 4
                                      #:known-units (hasheq 'stalker 4 'adept 2)
                                      #:known-bldgs (hasheq 'nexus 2 'gateway 3 'robotics-facility 1))]))
  (define plan-tvp-5m
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-tvp-5m) inp-tvp-5m #f))
  (check-true (>= (worker-expand-plan-worker-target plan-tvp-5m) 45)
              (format "w50-l1-2b: Unbreached 2b+3g TvP at 5:00 targets W* >= 45 instead of 34 (got ~a)"
                      (worker-expand-plan-worker-target plan-tvp-5m)))

  (define fp-p-2b-5m
    (build-frame-perception
     6720
     (for/list ([i (in-range 5)]) (mk-fp-unit (+ 721 i) 'stalker (+ 44.0 (* 0.5 i)) 34.0))
     (list (mk-fp-unit 821 'nexus 32.0 32.0) (mk-fp-unit 822 'nexus 52.0 32.0)
           (mk-fp-unit 823 'gateway 38.0 36.0) (mk-fp-unit 824 'robotics-facility 38.0 40.0))
     (list (mk-fp-unit 971 'stalker 142.0 132.0))
     '()
     #:race 'Protoss #:minerals 300 #:vespene 140 #:supply-used 46 #:supply-cap 62))
  (define inp-pvp-5m
    (mk-step-input #:frame 6720 #:race 'Protoss #:enemy-race 'Protoss
                   #:minerals 300 #:gas 140 #:supply-used 46 #:supply-cap 62
                   #:mineral-harvesters 24 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 5 'assimilator 2 'gateway 3
                                         'cybernetics-core 1 'robotics-facility 1)
                   #:open-slots (hasheq 'worker 24 'townhall-any 2 'gateway 3)
                   #:units (hasheq 'probe 30 'stalker 6 'immortal 1)
                   #:perception fp-p-2b-5m
                   #:owm (mk-owm-summary #:frame 6720 #:enemy-race 'Protoss #:confirmed-bases 2
                                         #:believed-army-sup 14 #:believed-army-val 1050 #:imminent-sup 4
                                         #:known-units (hasheq 'stalker 6)
                                         #:known-bldgs (hasheq 'nexus 2 'gateway 3 'robotics-facility 1))))
  (define plan-pvp-5m
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-pvp-5m) inp-pvp-5m #f))
  (check-true (>= (worker-expand-plan-worker-target plan-pvp-5m) 42)
              (format "w50-l1-2c: Unbreached 2b PvP at 5:00 targets W* >= 42 instead of 32 (got ~a)"
                      (worker-expand-plan-worker-target plan-pvp-5m)))

  (define fp-t-3b-7m
    (build-frame-perception
     9408
     (for/list ([i (in-range 14)]) (mk-fp-unit (+ 741 i) 'marine (+ 62.0 (* 0.3 i)) 34.0))
     (list (mk-fp-unit 841 'orbital-command 32.0 32.0) (mk-fp-unit 842 'orbital-command 52.0 32.0)
           (mk-fp-unit 843 'orbital-command 72.0 32.0)
           (mk-fp-unit 844 'barracks 38.0 36.0) (mk-fp-unit 845 'factory 38.0 40.0) (mk-fp-unit 846 'starport 38.0 44.0))
     (list (mk-fp-unit 981 'stalker 144.0 132.0))
     '()
     #:race 'Terran #:minerals 420 #:vespene 180 #:supply-used 76 #:supply-cap 102))
  (define inp-tvt-7m
    (mk-step-input #:frame 9408 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 420 #:gas 180 #:supply-used 76 #:supply-cap 102
                   #:mineral-harvesters 36 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 10 'refinery 4
                                         'barracks 5 'barracks-techlab 2 'barracks-reactor 3
                                         'factory 2 'factory-techlab 2 'starport 1 'starport-reactor 1)
                   #:open-slots (hasheq 'worker 36 'townhall-any 3)
                   #:units (hasheq 'scv 48 'marine 14 'marauder 4 'siege-tank 4 'medivac 2)
                   #:perception fp-t-3b-7m
                   #:owm (mk-owm-summary #:frame 9408 #:enemy-race 'Terran #:confirmed-bases 3
                                         #:believed-army-sup 26 #:believed-army-val 1950 #:imminent-sup 6
                                         #:known-units (hasheq 'marine 14 'siege-tank 4)
                                         #:known-bldgs (hasheq 'orbital-command 3 'barracks 5 'factory 2))))
  (define plan-tvt-7m
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-tvt-7m) inp-tvt-7m #f))
  (check-true (>= (worker-expand-plan-worker-target plan-tvt-7m) 60)
              (format "w50-l1-2d: Unbreached 3b+4g TvT at 7:00 targets W* >= 60 instead of 42/48 (got ~a)"
                      (worker-expand-plan-worker-target plan-tvt-7m)))

  (define fp-p-3b-7m
    (build-frame-perception
     9408
     (for/list ([i (in-range 10)]) (mk-fp-unit (+ 761 i) 'stalker (+ 62.0 (* 0.4 i)) 34.0))
     (list (mk-fp-unit 861 'nexus 32.0 32.0) (mk-fp-unit 862 'nexus 52.0 32.0) (mk-fp-unit 863 'nexus 72.0 32.0)
           (mk-fp-unit 864 'gateway 38.0 36.0) (mk-fp-unit 865 'robotics-facility 38.0 40.0))
     (list (mk-fp-unit 985 'stalker 144.0 132.0))
     '()
     #:race 'Protoss #:minerals 420 #:vespene 180 #:supply-used 76 #:supply-cap 102))
  (define inp-pvp-7m
    (mk-step-input #:frame 9408 #:race 'Protoss #:enemy-race 'Protoss
                   #:minerals 420 #:gas 180 #:supply-used 76 #:supply-cap 102
                   #:mineral-harvesters 36 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'assimilator 4 'warp-gate 6
                                         'cybernetics-core 1 'robotics-facility 1 'robotics-bay 1)
                   #:open-slots (hasheq 'worker 36 'townhall-any 3)
                   #:units (hasheq 'probe 48 'stalker 10 'immortal 2 'colossus 1)
                   #:perception fp-p-3b-7m
                   #:owm (mk-owm-summary #:frame 9408 #:enemy-race 'Protoss #:confirmed-bases 3
                                         #:believed-army-sup 26 #:believed-army-val 1950 #:imminent-sup 6
                                         #:known-units (hasheq 'stalker 10 'immortal 2)
                                         #:known-bldgs (hasheq 'nexus 3 'gateway 6 'robotics-facility 1))))
  (define plan-pvp-7m
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-pvp-7m) inp-pvp-7m #f))
  (check-true (>= (worker-expand-plan-worker-target plan-pvp-7m) 60)
              (format "w50-l1-2e: Unbreached 3b+4g PvP at 7:00 targets W* >= 60 instead of 42/48 (got ~a)"
                      (worker-expand-plan-worker-target plan-pvp-7m)))

  (define fp-z-3b-5m
    (build-frame-perception
     6720
     (list (mk-fp-unit 781 'queen 34.0 32.0) (mk-fp-unit 782 'queen 54.0 32.0)
           (mk-fp-unit 783 'zergling 56.0 33.0) (mk-fp-unit 784 'zergling 56.5 33.0)
           (mk-fp-unit 785 'zergling 57.0 33.0) (mk-fp-unit 786 'zergling 57.5 33.0)
           (mk-fp-unit 787 'roach 58.0 34.0) (mk-fp-unit 788 'roach 58.5 34.0))
     (list (mk-fp-unit 881 'hatchery 32.0 32.0) (mk-fp-unit 882 'hatchery 52.0 32.0) (mk-fp-unit 883 'hatchery 72.0 32.0)
           (mk-fp-unit 884 'spawning-pool 36.0 34.0))
     (list (mk-fp-unit 988 'stalker 144.0 132.0) (mk-fp-unit 989 'stalker 146.0 132.0))
     '()
     #:race 'Zerg #:minerals 280 #:vespene 90 #:supply-used 46 #:supply-cap 62))
  (define inp-zvp-5m
    (mk-step-input #:frame 6720 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 280 #:gas 90 #:supply-used 46 #:supply-cap 62 #:larva-count 5
                   #:mineral-harvesters 26 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'extractor 2 'roach-warren 1)
                   #:open-slots (hasheq 'worker 26 'larva 5 'townhall-any 3)
                   #:units (hasheq 'drone 32 'queen 3 'zergling 4 'roach 2)
                   #:perception fp-z-3b-5m
                   #:owm (mk-owm-summary #:frame 6720 #:enemy-race 'Protoss #:confirmed-bases 2
                                         #:believed-army-sup 10 #:believed-army-val 750 #:imminent-sup 6
                                         #:known-units (hasheq 'stalker 3 'adept 2)
                                         #:known-bldgs (hasheq 'nexus 2 'gateway 3 'cybernetics-core 1))))
  (define plan-zvp-5m
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-zvp-5m) inp-zvp-5m #f))
  (check-true (>= (worker-expand-plan-worker-target plan-zvp-5m) 54)
              (format "w50-l1-2f: Unbreached 3b+2g ZvP at 5:00 targets W* >= 54 (got ~a)"
                      (worker-expand-plan-worker-target plan-zvp-5m)))
  ;; Zerg 4:30..5:00 unpressured Drone-vs-Army split vs real in-base breach
  (check-true (>= (worker-expand-plan-zerg-worker-frac plan-zvp-5m) 0.82)
              (format "w50-l1-2g: Unpressured 5:00 ZvP keeps zerg-worker-frac >= 0.82 instead of cutting Drones at 31 (got ~a)"
                      (worker-expand-plan-zerg-worker-frac plan-zvp-5m)))
  (define fp-z-breach
    (build-frame-perception
     6048
     (list (mk-fp-unit 791 'zergling 50.0 32.0) (mk-fp-unit 792 'zergling 50.5 32.0))
     (list (mk-fp-unit 891 'hatchery 32.0 32.0) (mk-fp-unit 892 'hatchery 52.0 32.0))
     (list (mk-fp-unit 991 'adept 46.0 32.0) (mk-fp-unit 992 'adept 47.0 32.0)
           (mk-fp-unit 993 'adept 48.0 32.0) (mk-fp-unit 994 'adept 49.0 32.0)
           (mk-fp-unit 995 'stalker 48.0 33.0) (mk-fp-unit 996 'stalker 49.0 33.0))
     '()
     #:race 'Zerg #:minerals 250 #:vespene 60 #:supply-used 36 #:supply-cap 52))
  (define inp-z-breach
    (mk-step-input #:frame 6048 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 250 #:gas 60 #:supply-used 36 #:supply-cap 52 #:larva-count 5
                   #:mineral-harvesters 24 #:gas-harvesters 3
                   #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
                   #:open-slots (hasheq 'worker 24 'larva 5 'townhall-any 2)
                   #:units (hasheq 'drone 27 'queen 2 'zergling 2)
                   #:perception fp-z-breach
                   #:owm (mk-owm-summary #:frame 6048 #:enemy-race 'Protoss #:confirmed-bases 1
                                         #:stopped-expanding? #t
                                         #:believed-army-sup 14 #:believed-army-val 1050 #:imminent-sup 14
                                         #:known-units (hasheq 'adept 4 'stalker 2)
                                         #:known-bldgs (hasheq 'nexus 1 'gateway 4))))
  (define plan-z-breach
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-z-breach) inp-z-breach #f))
  (check-true (<= (worker-expand-plan-zerg-worker-frac plan-z-breach) 0.10)
              (format "w50-l1-2h: Active in-base rush breach immediately switches Zerg Larvae to defenders (got ~a)"
                      (worker-expand-plan-zerg-worker-frac plan-z-breach)))
  ;; Cheese commit still caps W* strictly via bo-w-cap
  (define out-cheese-cap
    (step-macro-engine! (make-macro-engine-state)
                        (mk-step-input #:frame 3360 #:race 'Terran #:enemy-race 'Terran
                                       #:minerals 250 #:gas 80 #:supply-used 24 #:supply-cap 31
                                       #:mineral-harvesters 14 #:gas-harvesters 4
                                       #:ready-bldgs (hasheq 'command-center 1 'supply-depot 2 'refinery 2 'barracks 2)
                                       #:units (hasheq 'scv 18 'reaper 4)
                                       #:override-playbook (lookup-playbook-by-id 'tvt-proxy-2rax-reaper))))
  (check-true (<= (macro-step-output-worker-target out-cheese-cap) 22)
              (format "w50-l1-2i: Cheese commit still respects bo-w-cap (got ~a)"
                      (macro-step-output-worker-target out-cheese-cap)))

  ;; (3) W50-P1-4 Terran Barracks 8-10 scaling & Starport <= 2 vs ground Protoss (3 only vs heavy air war)
  (define owm-gnd-protoss
    (mk-owm-summary #:frame 14500 #:enemy-race 'Protoss #:confirmed-bases 4 #:confirmed-geysers 6
                    #:believed-army-sup 68 #:believed-army-val 5200 #:imminent-sup 20
                    #:known-units (hasheq 'zealot 14 'stalker 14 'immortal 4 'colossus 3 'archon 2)
                    #:known-bldgs (hasheq 'nexus 4 'warp-gate 10 'robotics-facility 2 'robotics-bay 1)))
  (define sim-tvp-b
    (make-hasheq '((orbital-command . 3) (planetary-fortress . 1) (supply-depot . 16)
                   (refinery . 6) (barracks . 5) (barracks-reactor . 3) (barracks-techlab . 2)
                   (factory . 2) (factory-techlab . 2) (starport . 2) (starport-reactor . 2)
                   (engineering-bay . 2) (armory . 1))))
  (define tvp-bio-mix (hasheq 'marine 0.35 'marauder 0.25 'siege-tank 0.20 'medivac 0.20))
  (define tvp-min 950)
  (for ([step-i (in-range 5)])
    (define inp-tvp-s
      (mk-step-input #:frame (+ 14500 (* step-i 44)) #:race 'Terran #:enemy-race 'Protoss
                     #:minerals tvp-min #:gas 480 #:supply-used 136 #:supply-cap 186
                     #:mineral-harvesters 48 #:gas-harvesters 18
                     #:ready-bldgs (for/hasheq ([(k v) (in-hash sim-tvp-b)]) (values k v))
                     #:open-slots (hasheq 'worker 48 'townhall-any 4)
                     #:units (hasheq 'scv 66 'marine 24 'marauder 10 'siege-tank 4 'medivac 6)
                     #:researched-upgrades '(stimpack combat-shield concussive-shells)
                     #:owm owm-gnd-protoss))
    (define ldg-s (make-resource-ledger inp-tvp-s))
    (run-infra-scaler! ldg-s inp-tvp-s #f (worker-expand-plan 'macro-expand 66 5 30.0 64.0 1.0 #t 0.0 #f)
                       tvp-bio-mix)
    (for ([r (in-list (ledger-committed-requests ldg-s))]
          #:when (memq (ledger-request-id r) '(barracks starport)))
      (set! tvp-min (max 0 (- tvp-min (ledger-request-min-cost r))))
      (hash-set! sim-tvp-b (ledger-request-id r)
                 (+ (hash-ref sim-tvp-b (ledger-request-id r) 0) (ledger-request-count r))))
    (set! tvp-min (min 700 (+ tvp-min 120))))
  (check-true (and (>= (hash-ref sim-tvp-b 'barracks 0) 8)
                   (<= (hash-ref sim-tvp-b 'barracks 0) 10))
              (format "w50-l1-3a: 4-base Terran with >= 600M scales Barracks cleanly to 8-10 (got ~a)"
                      (hash-ref sim-tvp-b 'barracks 0)))
  (check-true (<= (hash-ref sim-tvp-b 'starport 0) 2)
              (format "w50-l1-3b: 4-base Terran vs ground Protoss caps Starports <= 2 (got ~a)"
                      (hash-ref sim-tvp-b 'starport 0)))

  ;; Heavy air-combat war (>= 18 air combat supply, e.g. 10 Mutalisks = 20 sup) unlocks 3rd Starport cleanly!
  (define inp-t-heavy-air
    (mk-step-input #:frame 14500 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 800 #:gas 550 #:supply-used 130 #:supply-cap 180
                   #:mineral-harvesters 44 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 1 'supply-depot 16
                                         'refinery 6 'barracks 5 'barracks-reactor 3 'barracks-techlab 2
                                         'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                         'engineering-bay 2 'armory 1)
                   #:open-slots (hasheq 'worker 44 'townhall-any 4)
                   #:units (hasheq 'scv 62 'marine 20 'siege-tank 4 'viking-fighter 6 'medivac 2)
                   #:owm (mk-owm-summary #:frame 14500 #:enemy-race 'Zerg #:confirmed-bases 4 #:req-aa? #t
                                         #:believed-army-sup 60 #:believed-army-val 4800
                                         #:known-units (hasheq 'mutalisk 12 'zergling 20 'baneling 8)
                                         #:known-bldgs (hasheq 'hatchery 4 'spire 1))))
  (define ldg-t-hair (make-resource-ledger inp-t-heavy-air))
  (run-infra-scaler! ldg-t-hair inp-t-heavy-air #f
                     (worker-expand-plan 'macro-expand 66 4 30.0 54.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.35 'thor 0.25 'viking-fighter 0.30 'medivac 0.10))
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'starport))
                     (ledger-committed-requests ldg-t-hair))
              "w50-l1-3c: Heavy air-combat war (>= 18 enemy air supply) unlocks 3rd Starport cleanly"))

;; =============================================================================
;; Wave 51 Lane 3: Universal Midgame Upgrade-Building Cadence (4:15..4:45 P/Z/T),
;;                 2nd Parallel Upgrade Bays (~6:00 on 3b), & +2/+2 / +3/+3 Prereqs
;; =============================================================================
(printf "[W51-L3] Verifying Wave 51 Lane 3 Universal Upgrade Cadence, Dual Bays, & +2/+2 / +3/+3 Prereqs...\n")
(let ()
  ;; (1) Protoss at 4:30 (6048f, 2b, 36w): schedules `forge` at `'T1-core` without being pruned by
  ;;     `prune-midgame-tech-bloat!`, while still pruning redundant `stargate` on < 6 Gateways!
  (define fp-p-4m30
    (build-frame-perception
     6048
     (for/list ([i (in-range 6)]) (mk-fp-unit (+ 901 i) 'stalker (+ 44.0 (* 0.5 i)) 34.0))
     (list (mk-fp-unit 921 'nexus 32.0 32.0) (mk-fp-unit 922 'nexus 52.0 32.0)
           (mk-fp-unit 923 'gateway 38.0 36.0) (mk-fp-unit 924 'robotics-facility 38.0 40.0))
     (list (mk-fp-unit 991 'roach 142.0 132.0))
     '()
     #:race 'Protoss #:minerals 280 #:vespene 140 #:supply-used 52 #:supply-cap 70))
  (define inp-p-4m30
    (mk-step-input #:frame 6048 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 280 #:gas 140 #:supply-used 52 #:supply-cap 70
                   #:mineral-harvesters 30 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 6 'assimilator 2 'warp-gate 3
                                         'cybernetics-core 1 'robotics-facility 1)
                   #:open-slots (hasheq 'worker 30 'townhall-any 2 'warp-gate 3 'robotics-facility 1)
                   #:units (hasheq 'probe 36 'stalker 6 'immortal 1)
                   #:researched-upgrades '(warp-gate-research)
                   #:perception fp-p-4m30
                   #:owm (mk-owm-summary #:frame 6048 #:enemy-race 'Zerg #:confirmed-bases 3
                                         #:believed-army-sup 24 #:believed-army-val 1800
                                         #:known-units (hasheq 'roach 6 'zergling 12)
                                         #:known-bldgs (hasheq 'hatchery 3 'roach-warren 1))))
  (define ldg-p-4m30 (make-resource-ledger inp-p-4m30))
  ;; Pre-commit a redundant `stargate` to confirm `prune-midgame-tech-bloat!` still prunes it while keeping `forge`!
  (ledger-try-commit!
   ldg-p-4m30
   (ledger-request 'stargate 'counter-comp 'T1-core 'build 150 150 0 'worker 0.0 1 #f 'redundant-sg))
  (run-infra-scaler! ldg-p-4m30 inp-p-4m30 #f
                     (worker-expand-plan 'macro-expand 46 3 14.0 16.0 1.0 #t 0.0 #f)
                     (hasheq 'stalker 0.45 'zealot 0.25 'immortal 0.30))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'forge)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-p-4m30))
              "w51-l3-1a: Protoss at 4:30 (2b, 36w) schedules 1st Forge at T1-core")
  (check-false (ormap (lambda (r) (eq? (ledger-request-id r) 'stargate))
                      (ledger-committed-requests ldg-p-4m30))
               "w51-l3-1b: Protoss at 4:30 below parity still prunes redundant Stargate on < 6 Gateways")

  ;; Explicit exemption when Stage 4 pre-commits `forge` alongside redundant `stargate`
  (define ldg-p-exempt (make-resource-ledger (struct-copy macro-step-input inp-p-4m30 [minerals 420])))
  (ledger-try-commit!
   ldg-p-exempt
   (ledger-request 'forge 'counter-comp 'T1-core 'build 150 0 0 'worker 0.0 1 #f 'precommitted-forge))
  (ledger-try-commit!
   ldg-p-exempt
   (ledger-request 'stargate 'counter-comp 'T1-core 'build 150 150 0 'worker 0.0 1 #f 'redundant-sg))
  (run-infra-scaler! ldg-p-exempt (struct-copy macro-step-input inp-p-4m30 [minerals 420]) #f
                     (worker-expand-plan 'macro-expand 46 3 14.0 16.0 1.0 #t 0.0 #f)
                     (hasheq 'stalker 0.45 'zealot 0.25 'immortal 0.30))
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'forge))
                     (ledger-committed-requests ldg-p-exempt))
              "w51-l3-1c: prune-midgame-tech-bloat! explicitly exempts pre-committed Forge")

  ;; Protoss +2/+2 Twilight Council prereq when +1 Ground Weapons is > 40% done & 2nd Forge on 3b/54w
  (define inp-p-t2-dual
    (mk-step-input #:frame 8288 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 420 #:gas 180 #:supply-used 94 #:supply-cap 126
                   #:mineral-harvesters 42 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'assimilator 4 'warp-gate 6
                                         'cybernetics-core 1 'robotics-facility 1 'forge 1)
                   #:open-slots (hasheq 'worker 42 'townhall-any 3 'warp-gate 6 'robotics-facility 1)
                   #:units (hasheq 'probe 54 'stalker 10 'zealot 8 'immortal 2)
                   #:researched-upgrades '(warp-gate-research)
                   #:pending-upgrades '(protoss-ground-weapons-1)
                   #:in-progress-etas-sec (hasheq 'protoss-ground-weapons-1 60.0) ; 53% done of 128.6s
                   #:perception fp-p-4m30))
  (define ldg-p-t2-dual (make-resource-ledger inp-p-t2-dual))
  (run-infra-scaler! ldg-p-t2-dual inp-p-t2-dual #f
                     (worker-expand-plan 'macro-expand 66 4 24.0 44.0 1.0 #t 0.0 #f)
                     (hasheq 'stalker 0.40 'zealot 0.30 'immortal 0.30))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'twilight-council)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-p-t2-dual))
              "w51-l3-1d: Protoss schedules Twilight Council at T1-core when +1 Ground Weapons > 40% done")
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'forge)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-p-t2-dual))
              "w51-l3-1e: Protoss on 3b/54w with >= 6 Gateways schedules 2nd Forge at T1-core")

  ;; (2) Zerg at 4:30 (6048f, 2b, 38w): schedules `evolution-chamber` at `'T1-core`,
  ;;     +2/+2 `lair` when +1 > 40%, 2nd `evolution-chamber` on 3b/52w, and +3/+3 `infestation-pit` -> `hive`!
  (define fp-z-4m30
    (build-frame-perception
     6048
     (list (mk-fp-unit 931 'queen 34.0 32.0) (mk-fp-unit 932 'queen 54.0 32.0)
           (mk-fp-unit 933 'roach 56.0 34.0) (mk-fp-unit 934 'roach 57.0 34.0)
           (mk-fp-unit 935 'roach 58.0 34.0) (mk-fp-unit 936 'roach 59.0 34.0))
     (list (mk-fp-unit 941 'hatchery 32.0 32.0) (mk-fp-unit 942 'hatchery 52.0 32.0)
           (mk-fp-unit 943 'spawning-pool 36.0 34.0))
     (list (mk-fp-unit 993 'marine 144.0 132.0))
     '()
     #:race 'Zerg #:minerals 220 #:vespene 110 #:supply-used 54 #:supply-cap 72))
  (define inp-z-4m30
    (mk-step-input #:frame 6048 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 220 #:gas 110 #:supply-used 54 #:supply-cap 72 #:larva-count 4
                   #:mineral-harvesters 32 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2 'roach-warren 1)
                   #:open-slots (hasheq 'worker 32 'larva 4 'townhall-any 2)
                   #:units (hasheq 'drone 38 'queen 4 'zergling 8 'roach 4)
                   #:perception fp-z-4m30
                   #:owm (mk-owm-summary #:frame 6048 #:enemy-race 'Terran #:confirmed-bases 2
                                         #:believed-army-sup 20 #:believed-army-val 1500
                                         #:known-units (hasheq 'marine 12 'siege-tank 1)
                                         #:known-bldgs (hasheq 'orbital-command 2 'barracks 3 'factory 1))))
  (define ldg-z-4m30 (make-resource-ledger inp-z-4m30))
  (run-infra-scaler! ldg-z-4m30 inp-z-4m30 #f
                     (worker-expand-plan 'macro-expand 52 3 12.0 16.0 0.85 #t 0.0 #f)
                     (hasheq 'roach 0.50 'zergling 0.30 'ravager 0.20))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'evolution-chamber)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-z-4m30))
              "w51-l3-2a: Zerg at 4:30 (2b, 38w) schedules 1st Evolution Chamber at T1-core")

  ;; Zerg +2/+2 Lair prereq (>40% +1), 2nd Evo on 3b/52w, and +3/+3 Infestation Pit -> Hive chain
  (define inp-z-lair-dual
    (mk-step-input #:frame 8288 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 340 #:gas 160 #:supply-used 94 #:supply-cap 120 #:larva-count 6
                   #:mineral-harvesters 40 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'extractor 4
                                         'roach-warren 1 'evolution-chamber 1)
                   #:open-slots (hasheq 'worker 40 'larva 6 'townhall-any 3 'townhall-hatch 3)
                   #:units (hasheq 'drone 52 'queen 6 'roach 10 'zergling 16)
                   #:pending-upgrades '(zerg-missile-weapons-1)
                   #:in-progress-etas-sec (hasheq 'zerg-missile-weapons-1 55.0) ; 52% done of 114.3s
                   #:perception fp-z-4m30))
  (define ldg-z-lair-dual (make-resource-ledger inp-z-lair-dual))
  (run-infra-scaler! ldg-z-lair-dual inp-z-lair-dual #f
                     (worker-expand-plan 'macro-expand 66 4 20.0 34.0 0.50 #t 0.0 #f)
                     (hasheq 'roach 0.50 'ravager 0.25 'zergling 0.25))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'lair)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-z-lair-dual))
              "w51-l3-2b: Zerg schedules Lair at T1-core when +1 Missile is > 40% done")
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'evolution-chamber)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-z-lair-dual))
              "w51-l3-2c: Zerg on 3b/52w schedules 2nd Evolution Chamber at T1-core")

  (define inp-z-hive-pit
    (mk-step-input #:frame 10752 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 340 #:gas 220 #:supply-used 114 #:supply-cap 140 #:larva-count 6
                   #:mineral-harvesters 44 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'extractor 6
                                         'roach-warren 1 'hydralisk-den 1 'evolution-chamber 2)
                   #:open-slots (hasheq 'worker 44 'larva 6 'townhall-any 3 'townhall-lair 1)
                   #:units (hasheq 'drone 58 'queen 6 'roach 10 'hydralisk 12)
                   #:researched-upgrades '(zerg-missile-weapons-1 zerg-ground-armor-1)
                   #:pending-upgrades '(zerg-missile-weapons-2)
                   #:in-progress-etas-sec (hasheq 'zerg-missile-weapons-2 70.0) ; 48% done of 135.7s
                   #:perception fp-z-4m30))
  (define ldg-z-pit (make-resource-ledger inp-z-hive-pit))
  (run-infra-scaler! ldg-z-pit inp-z-hive-pit #f
                     (worker-expand-plan 'macro-expand 66 4 24.0 44.0 0.30 #t 0.0 #f)
                     (hasheq 'roach 0.40 'hydralisk 0.40 'zergling 0.20))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'infestation-pit)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-z-pit))
              "w51-l3-2d: Zerg schedules Infestation Pit at T1-core when +2 Missile is underway")
  (define inp-z-hive
    (struct-copy macro-step-input inp-z-hive-pit
                 [ready-bldg-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'extractor 6
                                            'roach-warren 1 'hydralisk-den 1 'infestation-pit 1
                                            'evolution-chamber 2)]
                 [total-bldg-counts (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'extractor 6
                                            'roach-warren 1 'hydralisk-den 1 'infestation-pit 1
                                            'evolution-chamber 2)]))
  (define ldg-z-hive (make-resource-ledger inp-z-hive))
  (run-infra-scaler! ldg-z-hive inp-z-hive #f
                     (worker-expand-plan 'macro-expand 66 4 24.0 44.0 0.30 #t 0.0 #f)
                     (hasheq 'roach 0.40 'hydralisk 0.40 'zergling 0.20))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'hive)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-z-hive))
              "w51-l3-2e: Zerg schedules Hive at T1-core once Infestation Pit is ready for +3/+3")

  ;; (3) Terran at 4:30 (6048f, 2b, 36w): schedules `engineering-bay` at `'T1-core`;
  ;;     and on 3b/52w once +1 is underway, schedules BOTH `armory` and 2nd `engineering-bay` at `'T1-core`!
  (define fp-t-4m30
    (build-frame-perception
     6048
     (for/list ([i (in-range 10)]) (mk-fp-unit (+ 951 i) 'marine (+ 44.0 (* 0.3 i)) 34.0))
     (list (mk-fp-unit 961 'orbital-command 32.0 32.0) (mk-fp-unit 962 'orbital-command 52.0 32.0)
           (mk-fp-unit 963 'barracks 38.0 36.0) (mk-fp-unit 964 'factory 38.0 40.0))
     (list (mk-fp-unit 995 'stalker 142.0 132.0))
     '()
     #:race 'Terran #:minerals 260 #:vespene 110 #:supply-used 52 #:supply-cap 70))
  (define inp-t-4m30
    (mk-step-input #:frame 6048 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 260 #:gas 110 #:supply-used 52 #:supply-cap 70
                   #:mineral-harvesters 30 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 6 'refinery 2
                                         'barracks 3 'barracks-techlab 1 'barracks-reactor 2
                                         'factory 1 'factory-techlab 1)
                   #:open-slots (hasheq 'worker 30 'townhall-any 2 'barracks-reactor 2)
                   #:units (hasheq 'scv 36 'marine 10 'marauder 2 'siege-tank 1)
                   #:perception fp-t-4m30
                   #:owm (mk-owm-summary #:frame 6048 #:enemy-race 'Protoss #:confirmed-bases 2
                                         #:believed-army-sup 18 #:believed-army-val 1350
                                         #:known-units (hasheq 'stalker 6 'immortal 1)
                                         #:known-bldgs (hasheq 'nexus 2 'gateway 3 'robotics-facility 1))))
  (define ldg-t-4m30 (make-resource-ledger inp-t-4m30))
  (run-infra-scaler! ldg-t-4m30 inp-t-4m30 #f
                     (worker-expand-plan 'macro-expand 46 3 14.0 17.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.45 'marauder 0.25 'siege-tank 0.15 'medivac 0.15))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'engineering-bay)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-t-4m30))
              "w51-l3-3a: Terran at 4:30 (2b, 36w) schedules 1st Engineering Bay at T1-core")

  (define inp-t-3b-52w
    (mk-step-input #:frame 8288 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 380 #:gas 180 #:supply-used 96 #:supply-cap 126
                   #:mineral-harvesters 40 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 10 'refinery 4
                                         'barracks 5 'barracks-techlab 2 'barracks-reactor 3
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                         'engineering-bay 1)
                   #:open-slots (hasheq 'worker 40 'townhall-any 3 'barracks-reactor 4)
                   #:units (hasheq 'scv 52 'marine 18 'marauder 6 'siege-tank 3 'medivac 2)
                   #:researched-upgrades '(stimpack combat-shield)
                   #:pending-upgrades '(terran-infantry-weapons-1)
                   #:in-progress-etas-sec (hasheq 'terran-infantry-weapons-1 55.0) ; 52% done of 114.3s
                   #:perception fp-t-4m30))
  (define ldg-t-3b-52w (make-resource-ledger inp-t-3b-52w))
  (run-infra-scaler! ldg-t-3b-52w inp-t-3b-52w #f
                     (worker-expand-plan 'macro-expand 66 4 24.0 43.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.45 'marauder 0.25 'siege-tank 0.15 'medivac 0.15))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'armory)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-t-3b-52w))
              "w51-l3-3b: Terran on 3b/52w schedules Armory at T1-core once +1 Infantry is > 40% underway")
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'engineering-bay)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-t-3b-52w))
              "w51-l3-3c: Terran on 3b/52w schedules 2nd Engineering Bay at T1-core once +1 is underway")

  ;; (4) Negative crisis & cheese-commit guards: active < 12-sup Main breach or cheese-commit does NOT force bay!
  (define fp-t-breach
    (build-frame-perception
     6048
     (list (mk-fp-unit 971 'marine 34.0 32.0) (mk-fp-unit 972 'marine 35.0 32.0))
     (list (mk-fp-unit 975 'orbital-command 32.0 32.0) (mk-fp-unit 976 'orbital-command 52.0 32.0))
     (list (mk-fp-unit 996 'stalker 36.0 32.0) (mk-fp-unit 997 'stalker 37.0 32.0)
           (mk-fp-unit 998 'stalker 38.0 32.0) (mk-fp-unit 999 'stalker 39.0 32.0)) ; inside 14t of Main!
     '()
     #:race 'Terran #:minerals 200 #:vespene 60 #:supply-used 42 #:supply-cap 54))
  (define inp-t-breach (struct-copy macro-step-input inp-t-4m30 [minerals 200] [perception fp-t-breach]))
  (define ldg-t-breach (make-resource-ledger inp-t-breach))
  (run-infra-scaler! ldg-t-breach inp-t-breach #f
                     (worker-expand-plan 'defend-rush 36 2 16.0 6.0 1.0 #t 0.85 #f)
                     (hasheq 'marine 0.60 'marauder 0.25 'siege-tank 0.15))
  (check-false (ormap (lambda (r) (eq? (ledger-request-id r) 'engineering-bay))
                      (ledger-committed-requests ldg-t-breach))
               "w51-l3-4a: Active < 12-sup Main breach suppresses on-schedule 1st upgrade bay")
  (define ldg-t-cheese (make-resource-ledger inp-t-4m30))
  (run-infra-scaler! ldg-t-cheese inp-t-4m30 #f
                     (worker-expand-plan 'cheese-commit 36 2 14.0 17.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.60 'marauder 0.25 'siege-tank 0.15))
  (check-false (ormap (lambda (r) (eq? (ledger-request-id r) 'engineering-bay))
                      (ledger-committed-requests ldg-t-cheese))
               "w51-l3-4b: Active cheese-commit suppresses on-schedule 1st upgrade bay"))

;; =============================================================================
;; Wave 52 Lane 1: False-Rush Terran Natural CC Unblock (`#5186383`) &
;;                 Active-Mineral-Base Barracks Cap / Idle-Slot Guard (`<= 10-12`)
;; =============================================================================
(printf "[W52-L1] Verifying Wave 52 Lane 1 False-Rush Nat CC Unblock & Terran Barracks Active-Base/Idle-Slot Cap...\n")
(let ()
  ;; (1) W52-P0-1A: Terran at 122s (`f=2732`) facing a single scouting Probe (0 proxy bldgs,
  ;;     0 enemy combat) + false OWM rush floor (`0.85`) / reactive BO branch MUST NOT stay
  ;;     trapped in `defend-rush` or stall Natural CC past 130s!
  (define fp-probe-scout-122s
    (build-frame-perception
     2732
     (list (mk-fp-unit 5201 'scv 32.0 32.0) (mk-fp-unit 5202 'marine 36.0 32.0))
     (list (mk-fp-unit 5210 'orbital-command 32.0 32.0)
           (mk-fp-unit 5211 'barracks 38.0 34.0)
           (mk-fp-unit 5212 'refinery 29.0 32.0))
     (list (mk-fp-unit 5290 'probe 42.0 32.0 #:hp 20.0 #:max-hp 20.0)) ; lone scouting Probe only!
     '()
     #:race 'Terran #:minerals 420 #:vespene 60 #:supply-used 22 #:supply-cap 31))
  (define owm-false-rush-122s
    (make-opponent-world-model 'Protoss))
  ;; Scout saw enemy Protoss main at 1:40 with 0 main Gateways (Protoss built natural-wall Gate -> fog prior!)
  (step-opponent-world-model!
   owm-false-rush-122s
   (hasheq 'frame 2244 'enemy-race 'Protoss
           'ally-units (list (mk-fp-unit 5201 'scv 158.0 158.0))
           'ally-buildings (list (mk-fp-unit 5210 'orbital-command 32.0 32.0))
           'enemy-units (list (mk-fp-unit 5290 'probe 42.0 32.0))
           'enemy-buildings (list (mk-fp-unit 5295 'nexus 160.0 160.0)
                                  (mk-fp-unit 5296 'assimilator 162.0 156.0))
           'base-x 32.0 'base-y 32.0 'natural-x 52.0 'natural-y 32.0
           'enemy-x 160.0 'enemy-y 160.0 'enemy-expand-x 140.0 'enemy-expand-y 156.0))
  (define inp-nat-122s
    (mk-step-input #:frame 2732 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 420 #:gas 60 #:supply-used 22 #:supply-cap 31
                   #:mineral-harvesters 16 #:gas-harvesters 3
                   #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 2 'barracks 1 'refinery 1)
                   #:open-slots (hasheq 'worker 16 'townhall-any 1 'barracks-bare 1)
                   #:units (hasheq 'scv 19 'marine 2)
                   #:perception fp-probe-scout-122s
                   #:owm owm-false-rush-122s))
  (define bo-false-reactive
    (bo-front-result (lookup-playbook-by-id 'TvX-ANTI-PROXY-BUNKER-TANK)
                     'false-proxy-branch #f 'defend-rush '() 0 #f #f))
  (define ldg-nat-122s (make-resource-ledger inp-nat-122s))
  (define plan-nat-122s
    (plan-worker-and-expand! (make-macro-engine-state) ldg-nat-122s inp-nat-122s bo-false-reactive))
  (check-false (eq? (worker-expand-plan-posture plan-nat-122s) 'defend-rush)
               "w52-l1-1a: Lone scouting Probe + fog prior at 122s does NOT pin defend-rush")
  (check-true (and (>= (worker-expand-plan-target-bases plan-nat-122s) 2)
                   (ormap (lambda (r) (eq? (ledger-request-id r) 'command-center))
                          (ledger-committed-requests ldg-nat-122s)))
              "w52-l1-1b: Terran at 122s facing 1 scouting Probe commits Natural CC immediately (<130s)")

  ;; Early single-Reaper poke (1.0 supply < 3.0) at 122s STILL drops Natural CC on high ground (`main`)!
  (define fp-reaper-poke-122s
    (build-frame-perception
     2732
     (list (mk-fp-unit 5201 'scv 32.0 32.0) (mk-fp-unit 5202 'marine 36.0 32.0))
     (list (mk-fp-unit 5210 'orbital-command 32.0 32.0)
           (mk-fp-unit 5211 'barracks 38.0 34.0)
           (mk-fp-unit 5212 'refinery 29.0 32.0))
     (list (mk-fp-unit 5291 'reaper 54.0 32.0 #:hp 60.0 #:max-hp 60.0)) ; 1.0 sup early Reaper poke
     '()
     #:race 'Terran #:minerals 420 #:vespene 60 #:supply-used 22 #:supply-cap 31))
  (define inp-poke-122s
    (struct-copy macro-step-input inp-nat-122s
                 [enemy-race 'Terran] [perception fp-reaper-poke-122s] [owm #f]))
  (define ldg-poke-122s (make-resource-ledger inp-poke-122s))
  (define plan-poke-122s
    (plan-worker-and-expand! (make-macro-engine-state) ldg-poke-122s inp-poke-122s bo-false-reactive))
  (define cc-poke-req
    (findf (lambda (r) (eq? (ledger-request-id r) 'command-center))
           (ledger-committed-requests ldg-poke-122s)))
  (check-true (and cc-poke-req (equal? (ledger-request-hint-xy cc-poke-req) (cons 32.0 32.0)))
              (format "w52-l1-1c: Early 1-Reaper poke at 122s builds Natural CC in-base on high ground (got ~s)"
                      (and cc-poke-req (ledger-request-hint-xy cc-poke-req))))

  ;; Converse safety check 1: Real Proxy 2-Rax (<= 36t from Main) sets threat-summary-proxy? & defends cleanly!
  (define fp-proxy-2rax
    (build-frame-perception
     2732
     (list (mk-fp-unit 5201 'scv 32.0 32.0) (mk-fp-unit 5202 'marine 36.0 32.0))
     (list (mk-fp-unit 5210 'orbital-command 32.0 32.0) (mk-fp-unit 5211 'barracks 38.0 34.0))
     (list (mk-fp-unit 5292 'reaper 48.0 32.0 #:hp 60.0 #:max-hp 60.0)
           (mk-fp-unit 5293 'reaper 49.0 32.0 #:hp 60.0 #:max-hp 60.0))
     (list (mk-fp-unit 5298 'barracks 56.0 32.0 #:hp 1000.0 #:max-hp 1000.0)
           (mk-fp-unit 5299 'barracks 58.0 35.0 #:hp 1000.0 #:max-hp 1000.0)) ; 24..26t <= 36t!
     #:race 'Terran #:minerals 420 #:vespene 60 #:supply-used 22 #:supply-cap 31))
  (define inp-proxy-2rax
    (struct-copy macro-step-input inp-nat-122s
                 [enemy-race 'Terran] [perception fp-proxy-2rax] [owm #f]))
  (define ldg-proxy-2rax (make-resource-ledger inp-proxy-2rax))
  (define plan-proxy-2rax
    (plan-worker-and-expand! (make-macro-engine-state) ldg-proxy-2rax inp-proxy-2rax bo-false-reactive))
  (check-true (and (threat-summary-proxy? (frame-perception-threat-summary fp-proxy-2rax))
                   (eq? (worker-expand-plan-posture plan-proxy-2rax) 'defend-rush)
                   (not (ormap (lambda (r) (eq? (ledger-request-id r) 'command-center))
                               (ledger-committed-requests ldg-proxy-2rax))))
              "w52-l1-1d: Real Proxy 2-Rax within 36t stays in defend-rush and does not greedily expand")

  ;; Converse safety check 2: Real 12-Pool Ling Rush (8 Zerglings = 4.0 supply at 14t) defends cleanly!
  (define fp-12pool
    (build-frame-perception
     2732
     (list (mk-fp-unit 5201 'scv 32.0 32.0) (mk-fp-unit 5202 'marine 36.0 32.0))
     (list (mk-fp-unit 5210 'orbital-command 32.0 32.0) (mk-fp-unit 5211 'barracks 38.0 34.0))
     (for/list ([i (in-range 8)])
       (mk-fp-unit (+ 5300 i) 'zergling (+ 45.0 (* 0.3 i)) 32.0 #:hp 35.0 #:max-hp 35.0))
     '()
     #:race 'Terran #:minerals 420 #:vespene 60 #:supply-used 22 #:supply-cap 31))
  (define inp-12pool
    (struct-copy macro-step-input inp-nat-122s
                 [enemy-race 'Zerg] [perception fp-12pool] [owm #f]))
  (define ldg-12pool (make-resource-ledger inp-12pool))
  (define plan-12pool
    (plan-worker-and-expand! (make-macro-engine-state) ldg-12pool inp-12pool bo-false-reactive))
  (check-true (and (eq? (worker-expand-plan-posture plan-12pool) 'defend-rush)
                   (not (ormap (lambda (r) (eq? (ledger-request-id r) 'command-center))
                               (ledger-committed-requests ldg-12pool))))
              "w52-l1-1e: Real 12-Pool 8-Ling rush at 14t stays in defend-rush and holds expansion")

  ;; Frame-perception proxy hygiene: benign creep-tumor/supply-depot <= 36t does NOT false-fire proxy?
  (define fp-benign-bldg
    (build-frame-perception
     2732
     (list (mk-fp-unit 5201 'scv 32.0 32.0))
     (list (mk-fp-unit 5210 'orbital-command 32.0 32.0))
     '()
     (list (mk-fp-unit 5310 'creep-tumor-burrowed 52.0 32.0 #:hp 50.0 #:max-hp 50.0)
           (mk-fp-unit 5311 'engineering-bay 54.0 32.0 #:hp 850.0 #:max-hp 850.0))
     #:race 'Terran #:minerals 200 #:vespene 50 #:supply-used 20 #:supply-cap 31))
  (check-false (threat-summary-proxy? (frame-perception-threat-summary fp-benign-bldg))
               "w52-l1-1f: Benign creep-tumor / engineering-bay within 36t does NOT false-trigger threat-summary-proxy?")

  ;; (2) W52-P0-1B: Terran Barracks active-mineral-base cap (8-10 on 4b, <= 12 on 5+b),
  ;;     idle open-slot freeze guard (>= 3 idle slots -> 0 new Barracks), & supply >= 188 guard!
  (define w52-bio-mix (hasheq 'marine 0.40 'marauder 0.25 'siege-tank 0.20 'medivac 0.15))
  ;; (a) 4-base saturated Terran with 0 idle Barracks slots scales 5 -> 8..10 cleanly!
  (define sim-w52-rax
    (make-hasheq '((orbital-command . 3) (planetary-fortress . 1) (supply-depot . 16)
                   (refinery . 6) (barracks . 5) (barracks-reactor . 3) (barracks-techlab . 2)
                   (factory . 2) (factory-techlab . 2) (starport . 2) (starport-reactor . 2)
                   (engineering-bay . 2) (armory . 1))))
  (for ([step-i (in-range 8)])
    (define inp-sat
      (mk-step-input #:frame (+ 15000 (* step-i 44)) #:race 'Terran #:enemy-race 'Protoss
                     #:minerals 1100 #:gas 400 #:supply-used 138 #:supply-cap 186
                     #:mineral-harvesters 52 #:gas-harvesters 14
                     #:ready-bldgs (for/hasheq ([(k v) (in-hash sim-w52-rax)]) (values k v))
                     #:open-slots (hasheq 'worker 52 'townhall-any 4 'barracks 0 'barracks-reactor 0 'barracks-techlab 0)
                     #:units (hasheq 'scv 66 'marine 24 'marauder 10 'siege-tank 4 'medivac 6)
                     #:researched-upgrades '(stimpack combat-shield concussive-shells)))
    (define ldg-sat (make-resource-ledger inp-sat))
    (run-infra-scaler! ldg-sat inp-sat #f (worker-expand-plan 'macro-expand 66 4 28.0 64.0 1.0 #t 0.0 #f)
                       w52-bio-mix)
    (for ([r (in-list (ledger-committed-requests ldg-sat))] #:when (eq? (ledger-request-id r) 'barracks))
      (hash-set! sim-w52-rax 'barracks (+ (hash-ref sim-w52-rax 'barracks 0) (ledger-request-count r)))))
  (check-true (and (>= (hash-ref sim-w52-rax 'barracks 0) 8)
                   (<= (hash-ref sim-w52-rax 'barracks 0) 10))
              (format "w52-l1-2a: Saturated 4-base Terran with 0 idle Rax slots scales cleanly to 8-10 Barracks (got ~a)"
                      (hash-ref sim-w52-rax 'barracks 0)))

  ;; (b) 5-base Terran at 12 Barracks with 1,600M & 0 idle slots STOPS at <= 12 (never 14..21 Rax bloat!)
  (define inp-5b-12rax
    (mk-step-input #:frame 22000 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 1600 #:gas 450 #:supply-used 156 #:supply-cap 200
                   #:mineral-harvesters 60 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 2 'supply-depot 18
                                         'refinery 8 'barracks 12 'barracks-reactor 6 'barracks-techlab 6
                                         'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                         'engineering-bay 2 'armory 1)
                   #:open-slots (hasheq 'worker 60 'townhall-any 5 'barracks 0 'barracks-reactor 0 'barracks-techlab 0)
                   #:units (hasheq 'scv 66 'marine 30 'marauder 14 'siege-tank 4 'medivac 6)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells)))
  (define ldg-5b-12rax (make-resource-ledger inp-5b-12rax))
  (run-infra-scaler! ldg-5b-12rax inp-5b-12rax #f
                     (worker-expand-plan 'macro-expand 66 5 30.0 74.0 1.0 #t 0.0 #f) w52-bio-mix)
  (check-false (ormap (lambda (r) (eq? (ledger-request-id r) 'barracks))
                      (ledger-committed-requests ldg-5b-12rax))
               "w52-l1-2b: 5-base Terran with 12 Barracks stops adding Barracks even at 1,600M (0 21-Rax bloat)")

  ;; (c) Existing Barracks with >= 3 idle open slots at 1,547M (`#5186383` PROD_IDLE_BANK_FREEZE) adds 0 Barracks!
  (define inp-idle-slots
    (mk-step-input #:frame 26000 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 1547 #:gas 320 #:supply-used 144 #:supply-cap 200
                   #:mineral-harvesters 52 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 2 'supply-depot 18
                                         'refinery 8 'barracks 8 'barracks-reactor 4 'barracks-techlab 4
                                         'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                         'engineering-bay 2 'armory 1)
                   #:open-slots (hasheq 'worker 52 'townhall-any 5 'barracks 4 'barracks-reactor 2 'barracks-techlab 2)
                   #:units (hasheq 'scv 66 'marine 26 'marauder 12 'siege-tank 4 'medivac 5)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells)))
  (define ldg-idle-slots (make-resource-ledger inp-idle-slots))
  (run-infra-scaler! ldg-idle-slots inp-idle-slots #f
                     (worker-expand-plan 'anti-turtle 66 5 32.0 68.0 1.0 #t 0.0 #f) w52-bio-mix)
  (check-false (ormap (lambda (r) (eq? (ledger-request-id r) 'barracks))
                      (ledger-committed-requests ldg-idle-slots))
               "w52-l1-2c: Terran with >= 3 idle open Barracks slots at 1,547M adds 0 Barracks")

  ;; (d) Near-maxout supply >= 188 with 8 Barracks and 2,200M adds 0 Barracks!
  (define inp-sup188
    (struct-copy macro-step-input inp-idle-slots
                 [minerals 2200] [supply-used 188]
                 [open-slots (hasheq 'worker 52 'townhall-any 5 'barracks 0 'barracks-reactor 0 'barracks-techlab 0)]))
  (define ldg-sup188 (make-resource-ledger inp-sup188))
  (run-infra-scaler! ldg-sup188 inp-sup188 #f
                     (worker-expand-plan 'macro-expand 66 5 30.0 120.0 1.0 #t 0.0 #f) w52-bio-mix)
  (check-false (ormap (lambda (r) (eq? (ledger-request-id r) 'barracks))
                      (ledger-committed-requests ldg-sup188))
               "w52-l1-2d: Near-maxout Terran at supply >= 188 adds 0 Barracks even at 2,200M")

  ;; (e) Collapsed mineral economy (5 CCs, only 18 mineral SCVs, 6 Barracks) stops adding Barracks!
  (define inp-low-econ
    (mk-step-input #:frame 34000 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 1500 #:gas 200 #:supply-used 110 #:supply-cap 200
                   #:mineral-harvesters 18 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'orbital-command 2 'planetary-fortress 3 'supply-depot 18
                                         'refinery 4 'barracks 6 'barracks-reactor 3 'barracks-techlab 3
                                         'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                         'engineering-bay 2 'armory 1)
                   #:open-slots (hasheq 'worker 18 'townhall-any 5 'barracks 0 'barracks-reactor 0 'barracks-techlab 0)
                   #:units (hasheq 'scv 24 'marine 24 'marauder 10 'siege-tank 4 'medivac 4)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells)))
  (define ldg-low-econ (make-resource-ledger inp-low-econ))
  (run-infra-scaler! ldg-low-econ inp-low-econ #f
                     (worker-expand-plan 'macro-expand 42 5 24.0 54.0 1.0 #t 0.0 #f) w52-bio-mix)
  (check-false (ormap (lambda (r) (eq? (ledger-request-id r) 'barracks))
                      (ledger-committed-requests ldg-low-econ))
               "w52-l1-2e: Collapsed 18-SCV economy on 5 CCs caps Barracks by active mineral-base income (0 bloat)"))

;; =============================================================================
;; Wave 53 Lane 2: W53-P0-2A (4:15 1st Upgrade Bay Under Non-Critical defend-rush)
;;                 & W53-P0-2B (3-Base >= 38w Protoss Double-Forge +1/+1 Cadence)
;; =============================================================================
(printf "[W53-L2] Verifying Wave 53 Lane 2 4:15 Bay Under Non-Critical defend-rush & 38w 3b 2nd Forge...\n")
(let ()
  ;; (1a) Terran at 4:20 (5824f, t-bases=2 with 2nd CC constructing, 32w) under non-critical
  ;;      defend-rush (distant enemy army, zero Main/Nat breach) schedules 1st engineering-bay at T1-core!
  (define fp-t-4m20-dist
    (build-frame-perception
     5824
     (for/list ([i (in-range 8)]) (mk-fp-unit (+ 5301 i) 'marine (+ 44.0 (* 0.4 i)) 34.0))
     (list (mk-fp-unit 5311 'orbital-command 32.0 32.0)
           (mk-fp-unit 5312 'command-center 52.0 32.0 #:build-progress 0.70)
           (mk-fp-unit 5313 'barracks 38.0 36.0)
           (mk-fp-unit 5314 'barracks 38.0 40.0))
     (list (mk-fp-unit 5391 'stalker 142.0 132.0)
           (mk-fp-unit 5392 'stalker 144.0 132.0)) ; distant army across map (0 within 14t/26t)
     '()
     #:race 'Terran #:minerals 260 #:vespene 100 #:supply-used 46 #:supply-cap 62))
  (define inp-t-4m20-def
    (mk-step-input #:frame 5824 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 260 #:gas 100 #:supply-used 46 #:supply-cap 62
                   #:mineral-harvesters 26 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 5 'refinery 2
                                         'barracks 2 'barracks-techlab 1 'barracks-reactor 1
                                         'factory 1 'factory-techlab 1)
                   #:total-bldgs (hasheq 'orbital-command 1 'command-center 1 'supply-depot 5 'refinery 2
                                         'barracks 2 'barracks-techlab 1 'barracks-reactor 1
                                         'factory 1 'factory-techlab 1)
                   #:open-slots (hasheq 'worker 26 'townhall-any 1 'barracks-reactor 1)
                   #:units (hasheq 'scv 32 'marine 8 'marauder 1)
                   #:perception fp-t-4m20-dist
                   #:owm (mk-owm-summary #:frame 5824 #:enemy-race 'Protoss #:confirmed-bases 2
                                         #:believed-army-sup 18 #:believed-army-val 1350
                                         #:known-units (hasheq 'stalker 6)
                                         #:known-bldgs (hasheq 'nexus 2 'gateway 3))))
  (define ldg-t-4m20-def (make-resource-ledger inp-t-4m20-def))
  (run-infra-scaler! ldg-t-4m20-def inp-t-4m20-def #f
                     (worker-expand-plan 'defend-rush 42 2 14.0 10.0 1.0 #t 0.75 #f)
                     (hasheq 'marine 0.50 'marauder 0.25 'siege-tank 0.15 'medivac 0.10))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'engineering-bay)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-t-4m20-def))
              "w53-l2-1a: Terran at 4:20 (t-bases=2, 32w) under non-critical defend-rush schedules 1st EBay at T1-core")

  ;; (1b) Protoss at 4:20 (5824f, 2b, 32w) under non-critical defend-rush (zero Main/Nat breach)
  ;;      schedules 1st forge at T1-core!
  (define fp-p-4m20-dist
    (build-frame-perception
     5824
     (for/list ([i (in-range 5)]) (mk-fp-unit (+ 5321 i) 'stalker (+ 44.0 (* 0.5 i)) 34.0))
     (list (mk-fp-unit 5331 'nexus 32.0 32.0)
           (mk-fp-unit 5332 'nexus 52.0 32.0)
           (mk-fp-unit 5333 'gateway 38.0 36.0)
           (mk-fp-unit 5334 'robotics-facility 38.0 40.0))
     (list (mk-fp-unit 5393 'roach 142.0 132.0)
           (mk-fp-unit 5394 'roach 144.0 132.0)) ; distant army across map (0 within 14t/26t)
     '()
     #:race 'Protoss #:minerals 320 #:vespene 120 #:supply-used 46 #:supply-cap 62))
  (define inp-p-4m20-def
    (mk-step-input #:frame 5824 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 320 #:gas 120 #:supply-used 46 #:supply-cap 62
                   #:mineral-harvesters 26 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 5 'assimilator 2 'warp-gate 3
                                         'cybernetics-core 1 'robotics-facility 1)
                   #:open-slots (hasheq 'worker 26 'townhall-any 2 'warp-gate 3 'robotics-facility 1)
                   #:units (hasheq 'probe 32 'stalker 5)
                   #:researched-upgrades '(warp-gate-research)
                   #:perception fp-p-4m20-dist
                   #:owm (mk-owm-summary #:frame 5824 #:enemy-race 'Zerg #:confirmed-bases 3
                                         #:believed-army-sup 20 #:believed-army-val 1500
                                         #:known-units (hasheq 'roach 6 'zergling 12)
                                         #:known-bldgs (hasheq 'hatchery 3 'roach-warren 1))))
  (define ldg-p-4m20-def (make-resource-ledger inp-p-4m20-def))
  (run-infra-scaler! ldg-p-4m20-def inp-p-4m20-def #f
                     (worker-expand-plan 'defend-rush 42 2 14.0 10.0 1.0 #t 0.75 #f)
                     (hasheq 'stalker 0.45 'zealot 0.25 'immortal 0.30))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'forge)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-p-4m20-def))
              "w53-l2-1b: Protoss at 4:20 (2b, 32w) under non-critical defend-rush schedules 1st Forge at T1-core")

  ;; (1c) Negative acute Main breach guard: enemy combat within 14t of Main STILL defers Forge & EBay!
  (define fp-p-4m20-breach
    (build-frame-perception
     5824
     (list (mk-fp-unit 5341 'stalker 34.0 32.0) (mk-fp-unit 5342 'stalker 35.0 32.0))
     (list (mk-fp-unit 5345 'nexus 32.0 32.0) (mk-fp-unit 5346 'nexus 52.0 32.0))
     (list (mk-fp-unit 5395 'roach 37.0 32.0) (mk-fp-unit 5396 'roach 38.0 32.0)
           (mk-fp-unit 5397 'roach 39.0 32.0)) ; inside 14t of Main Nexus!
     '()
     #:race 'Protoss #:minerals 320 #:vespene 120 #:supply-used 40 #:supply-cap 62))
  (define inp-p-4m20-breach (struct-copy macro-step-input inp-p-4m20-def [perception fp-p-4m20-breach]))
  (define ldg-p-4m20-breach (make-resource-ledger inp-p-4m20-breach))
  (run-infra-scaler! ldg-p-4m20-breach inp-p-4m20-breach #f
                     (worker-expand-plan 'defend-rush 42 2 14.0 10.0 1.0 #t 0.85 #f)
                     (hasheq 'stalker 0.45 'zealot 0.25 'immortal 0.30))
  (check-false (or (ormap (lambda (r) (eq? (ledger-request-id r) 'forge))
                          (ledger-committed-requests ldg-p-4m20-breach))
                   (ormap (lambda (rv) (eq? (ledger-request-id (ledger-reservation-req rv)) 'forge))
                          (resource-ledger-reservations ldg-p-4m20-breach)))
               "w53-l2-1c: Acute Main breach (< 14t enemy) still defers 1st Forge at 4:20")

  ;; (1d) Negative < 12-sup perimeter crisis guard (enemy inside 26t + ally-sup < 12) STILL defers Forge!
  (define fp-p-4m20-crisis26
    (build-frame-perception
     5824
     (list (mk-fp-unit 5351 'stalker 34.0 32.0) (mk-fp-unit 5352 'stalker 35.0 32.0))
     (list (mk-fp-unit 5355 'nexus 32.0 32.0) (mk-fp-unit 5356 'nexus 52.0 32.0))
     (list (mk-fp-unit 5398 'roach 70.0 32.0) (mk-fp-unit 5399 'roach 71.0 32.0)) ; 18t from Natural (inside 26t, outside 14t)
     '()
     #:race 'Protoss #:minerals 320 #:vespene 120 #:supply-used 40 #:supply-cap 62))
  (define inp-p-4m20-crisis26 (struct-copy macro-step-input inp-p-4m20-def [perception fp-p-4m20-crisis26]))
  (define ldg-p-4m20-crisis26 (make-resource-ledger inp-p-4m20-crisis26))
  (run-infra-scaler! ldg-p-4m20-crisis26 inp-p-4m20-crisis26 #f
                     (worker-expand-plan 'defend-rush 42 2 14.0 6.0 1.0 #t 0.70 #f)
                     (hasheq 'stalker 0.45 'zealot 0.25 'immortal 0.30))
  (check-false (or (ormap (lambda (r) (eq? (ledger-request-id r) 'forge))
                          (ledger-committed-requests ldg-p-4m20-crisis26))
                   (ormap (lambda (rv) (eq? (ledger-request-id (ledger-reservation-req rv)) 'forge))
                          (resource-ledger-reservations ldg-p-4m20-crisis26)))
               "w53-l2-1d: Active < 12-sup perimeter crisis (enemy inside 26t) defers 1st Forge at 4:20")

  ;; (2a) W53-P0-2B: 3-base Protoss at 40w with 6 Gateways & +1 Weapons active schedules 2nd Forge at T1-core!
  (define inp-p-3b-40w-f2
    (mk-step-input #:frame 7392 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 320 #:gas 150 #:supply-used 76 #:supply-cap 102
                   #:mineral-harvesters 32 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 9 'assimilator 4 'warp-gate 6
                                         'cybernetics-core 1 'robotics-facility 1 'forge 1)
                   #:open-slots (hasheq 'worker 32 'townhall-any 3 'warp-gate 6 'robotics-facility 1)
                   #:units (hasheq 'probe 40 'stalker 8 'zealot 6 'immortal 2)
                   #:researched-upgrades '(warp-gate-research)
                   #:pending-upgrades '(protoss-ground-weapons-1)
                   #:in-progress-etas-sec (hasheq 'protoss-ground-weapons-1 80.0)
                   #:perception fp-p-4m20-dist))
  (define ldg-p-3b-40w-f2 (make-resource-ledger inp-p-3b-40w-f2))
  (run-infra-scaler! ldg-p-3b-40w-f2 inp-p-3b-40w-f2 #f
                     (worker-expand-plan 'macro-expand 62 3 22.0 36.0 1.0 #t 0.0 #f)
                     (hasheq 'stalker 0.40 'zealot 0.30 'immortal 0.30))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'forge)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-p-3b-40w-f2))
              "w53-l2-2a: 3-base Protoss at 40w with 6 Gateways & +1 Weapons active schedules 2nd Forge at T1-core")

  ;; (2b) 3-total-base Protoss (2 ready + 1 constructing Nexus, 38w, 5 Gateways, +1 active) also schedules 2nd Forge!
  (define inp-p-t3b-38w-f2
    (struct-copy macro-step-input inp-p-3b-40w-f2
                 [mineral-harvesters 30] [gas-harvesters 8]
                 [ready-bldg-counts (hasheq 'nexus 2 'pylon 8 'assimilator 4 'warp-gate 5
                                            'cybernetics-core 1 'robotics-facility 1 'forge 1)]
                 [total-bldg-counts (hasheq 'nexus 3 'pylon 8 'assimilator 4 'warp-gate 5
                                            'cybernetics-core 1 'robotics-facility 1 'forge 1)]
                 [unit-counts (hasheq 'probe 38 'stalker 8 'zealot 6 'immortal 2)]))
  (define ldg-p-t3b-38w-f2 (make-resource-ledger inp-p-t3b-38w-f2))
  (run-infra-scaler! ldg-p-t3b-38w-f2 inp-p-t3b-38w-f2 #f
                     (worker-expand-plan 'macro-expand 62 3 22.0 36.0 1.0 #t 0.0 #f)
                     (hasheq 'stalker 0.40 'zealot 0.30 'immortal 0.30))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'forge)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-p-t3b-38w-f2))
              "w53-l2-2b: 3-total-base Protoss at 38w with 5 Gateways & +1 active schedules 2nd Forge at T1-core")

  ;; (2c) Gateway backbone guard preserved: 3-base Protoss at 40w with only 3 Gateways does NOT build 2nd Forge!
  (define inp-p-3b-3gw
    (struct-copy macro-step-input inp-p-3b-40w-f2
                 [ready-bldg-counts (hasheq 'nexus 3 'pylon 8 'assimilator 4 'warp-gate 3
                                            'cybernetics-core 1 'robotics-facility 1 'forge 1)]
                 [total-bldg-counts (hasheq 'nexus 3 'pylon 8 'assimilator 4 'warp-gate 3
                                            'cybernetics-core 1 'robotics-facility 1 'forge 1)]))
  (define ldg-p-3b-3gw (make-resource-ledger inp-p-3b-3gw))
  (run-infra-scaler! ldg-p-3b-3gw inp-p-3b-3gw #f
                     (worker-expand-plan 'macro-expand 62 3 22.0 36.0 1.0 #t 0.0 #f)
                     (hasheq 'stalker 0.40 'zealot 0.30 'immortal 0.30))
  (check-false (or (ormap (lambda (r) (eq? (ledger-request-id r) 'forge))
                          (ledger-committed-requests ldg-p-3b-3gw))
                   (ormap (lambda (rv) (eq? (ledger-request-id (ledger-reservation-req rv)) 'forge))
                          (resource-ledger-reservations ldg-p-3b-3gw)))
               "w53-l2-2c: 3-base Protoss at 40w with only 3 Gateways preserves >= 5 Gateway backbone before 2nd Forge"))

;; =============================================================================
;; Wave 54 Lane 3: W54-P0-3 ZvZ Safe Drone-Larva Floor (`#5185883`),
;;                 W54-P0-4 Terran Active-Base Bio Barracks Floor (`#5186466`),
;;                 & 4:15 1st Upgrade Bay on 2 Started-or-Ready Bases (`#5186450`)
;; =============================================================================
(printf "[W54-L3] Verifying Wave 54 Lane 3 ZvZ Safe Drone Floor, Terran Active-Base Rax Floor, & 4:15 28w Bay...\n")
(let ()
  ;; (1) W54-P0-3 (`#5185883`): Safe ZvZ at 22 Drones (`s-safe < 15.0`, distant opponent Roaches/Banelings,
  ;;     raw neural goal-larva-worker-fraction < 0.50) maintains zerg-worker-frac >= 0.50 toward 38..44 Drones,
  ;;     while an active 12-Pool Ling breach at our Natural STILL cuts zerg-worker-frac to 0.0!
  (define goals-zvz-5185883
    (goal-activations 0.86 0.12 0.88 0.50 0.03 0.82 0.14 0.85 0.06 0.11))
  (check-true (< (goal-larva-worker-fraction goals-zvz-5185883) 0.50)
              "w54-l3-1pre: Verify #5185883 goal-net raw larva share is < 0.50 (reproducing 1-Larva freeze)")
  (define fp-zvz-safe-22w
    (build-frame-perception
     5600
     (list (mk-fp-unit 5401 'drone 32.0 32.0)
           (mk-fp-unit 5402 'queen 44.0 32.0)
           (mk-fp-unit 5403 'roach 48.0 32.0)
           (mk-fp-unit 5404 'roach 49.0 32.0)
           (mk-fp-unit 5405 'zergling 50.0 32.0)
           (mk-fp-unit 5406 'zergling 50.5 32.0)
           (mk-fp-unit 5407 'zergling 51.0 32.0)
           (mk-fp-unit 5408 'zergling 51.5 32.0))
     (list (mk-fp-unit 5411 'hatchery 32.0 32.0)
           (mk-fp-unit 5412 'hatchery 52.0 32.0)
           (mk-fp-unit 5413 'hatchery 72.0 32.0 #:build-progress 0.50)
           (mk-fp-unit 5414 'spawning-pool 36.0 34.0))
     (list (mk-fp-unit 5491 'roach 135.0 132.0)
           (mk-fp-unit 5492 'roach 136.0 132.0)) ; distant opponent across map (0 breach!)
     '()
     #:race 'Zerg #:minerals 220 #:vespene 80 #:supply-used 34 #:supply-cap 46))
  (define owm-zvz-safe-mod
    (mk-owm-summary #:frame 5600 #:enemy-race 'Zerg #:confirmed-bases 2
                    #:believed-army-sup 14 #:believed-army-val 1050
                    #:imminent-sup 10
                    #:known-units (hasheq 'roach 4 'baneling 4 'zergling 8)
                    #:known-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'baneling-nest 1)))
  (define inp-zvz-safe-22w
    (mk-step-input #:frame 5600 #:race 'Zerg #:enemy-race 'Zerg
                   #:minerals 220 #:gas 80 #:supply-used 34 #:supply-cap 46
                   #:mineral-harvesters 19 #:gas-harvesters 3
                   #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1 'roach-warren 1)
                   #:total-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'extractor 1 'roach-warren 1)
                   #:open-slots (hasheq 'larva 3 'townhall-any 2 'worker 19)
                   #:units (hasheq 'drone 22 'queen 2 'roach 2 'zergling 8)
                   #:perception fp-zvz-safe-22w
                   #:owm owm-zvz-safe-mod))
  (define ldg-zvz-safe-22w (make-resource-ledger inp-zvz-safe-22w))
  (define plan-zvz-safe-22w
    (plan-worker-and-expand! (make-macro-engine-state) ldg-zvz-safe-22w inp-zvz-safe-22w #f
                             #:goals goals-zvz-5185883))
  (check-true (and (< (worker-expand-plan-army-safety-floor plan-zvz-safe-22w) 15.0)
                   (>= (worker-expand-plan-zerg-worker-frac plan-zvz-safe-22w) 0.50))
              (format "w54-l3-1a: Safe ZvZ at 22 Drones (s-safe=~a < 15) keeps zerg-worker-frac >= 0.50 (got ~a)"
                      (worker-expand-plan-army-safety-floor plan-zvz-safe-22w)
                      (worker-expand-plan-zerg-worker-frac plan-zvz-safe-22w)))

  ;; (1b) Safe ZvZ at 36 Drones (< 41..44 cap on 3 started bases) STILL maintains zerg-worker-frac >= 0.50!
  (define inp-zvz-safe-36w
    (struct-copy macro-step-input inp-zvz-safe-22w
                 [mineral-harvesters 30] [gas-harvesters 6]
                 [ready-bldg-counts (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2 'roach-warren 1)]
                 [total-bldg-counts (hasheq 'hatchery 3 'spawning-pool 1 'extractor 2 'roach-warren 1)]
                 [unit-counts (hasheq 'drone 36 'queen 2 'roach 4 'zergling 8)]))
  (define ldg-zvz-safe-36w (make-resource-ledger inp-zvz-safe-36w))
  (define plan-zvz-safe-36w
    (plan-worker-and-expand! (make-macro-engine-state) ldg-zvz-safe-36w inp-zvz-safe-36w #f
                             #:goals goals-zvz-5185883))
  (check-true (>= (worker-expand-plan-zerg-worker-frac plan-zvz-safe-36w) 0.50)
              (format "w54-l3-1b: Safe ZvZ at 36 Drones continues >= 0.50 Drone split toward 38..44 Drones (got ~a)"
                      (worker-expand-plan-zerg-worker-frac plan-zvz-safe-36w)))

  ;; (1c) Converse safety check: actual 12-Pool Ling flood at Natural Hatchery STILL cuts zerg-worker-frac to 0.0!
  (define fp-zvz-ling-flood
    (build-frame-perception
     3360
     (list (mk-fp-unit 5421 'drone 32.0 32.0) (mk-fp-unit 5422 'zergling 50.0 32.0)
           (mk-fp-unit 5423 'zergling 50.5 32.0) (mk-fp-unit 5424 'zergling 51.0 32.0)
           (mk-fp-unit 5425 'zergling 51.5 32.0))
     (list (mk-fp-unit 5431 'hatchery 32.0 32.0) (mk-fp-unit 5432 'hatchery 52.0 32.0))
     (for/list ([i (in-range 12)])
       (mk-fp-unit (+ 5450 i) 'zergling (+ 54.0 (* 0.3 i)) 32.0 #:hp 35.0 #:max-hp 35.0)) ; 12 Lings right on Natural!
     '()
     #:race 'Zerg #:minerals 180 #:vespene 40 #:supply-used 24 #:supply-cap 36))
  (define inp-zvz-ling-flood
    (mk-step-input #:frame 3360 #:race 'Zerg #:enemy-race 'Zerg
                   #:minerals 180 #:gas 40 #:supply-used 24 #:supply-cap 36
                   #:mineral-harvesters 18 #:gas-harvesters 3
                   #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
                   #:open-slots (hasheq 'larva 4 'townhall-any 2 'worker 18)
                   #:units (hasheq 'drone 21 'zergling 4)
                   #:perception fp-zvz-ling-flood
                   #:owm (mk-owm-summary #:frame 3360 #:enemy-race 'Zerg #:confirmed-bases 1
                                         #:believed-army-sup 6 #:believed-army-val 300
                                         #:imminent-sup 6
                                         #:known-units (hasheq 'zergling 12)
                                         #:known-bldgs (hasheq 'hatchery 1 'spawning-pool 1))))
  (define ldg-zvz-ling-flood (make-resource-ledger inp-zvz-ling-flood))
  (define plan-zvz-ling-flood
    (plan-worker-and-expand! (make-macro-engine-state) ldg-zvz-ling-flood inp-zvz-ling-flood #f
                             #:goals goals-zvz-5185883))
  (check-true (<= (worker-expand-plan-zerg-worker-frac plan-zvz-ling-flood) 0.0)
              (format "w54-l3-1c: Active 12-Pool Ling flood at Natural still cuts zerg-worker-frac to 0.0 (got ~a)"
                      (worker-expand-plan-zerg-worker-frac plan-zvz-ling-flood)))

  ;; (2) W54-P0-4 Half A (`#5186466`): 3-4 base Bio+Tank+Viking TvT Terran starting at 4 Barracks
  ;;     (even when rax-share < 0.35 and opponent built 1 BC) scales to ~2 * active_sat_min_bases (6 on 3b, 8 on 4b),
  ;;     while still capping cleanly at <= 10-12!
  (define w54-tvt-biotank-mix
    (hasheq 'marine 0.15 'marauder 0.13 'siege-tank 0.35 'viking-fighter 0.27 'medivac 0.10))
  (define owm-tvt-5186466
    (mk-owm-summary #:frame 16128 #:enemy-race 'Terran #:confirmed-bases 4
                    #:believed-army-sup 86 #:believed-army-val 6450
                    #:known-units (hasheq 'marine 36 'marauder 10 'siege-tank 10 'viking-fighter 12 'battlecruiser 1)
                    #:known-bldgs (hasheq 'orbital-command 4 'barracks 8 'factory 2 'starport 2)))
  ;; (2a) 4-base saturated TvT Bio+Tank at 12:00 with 4 Barracks & 380M scales 4 -> 8 Barracks!
  (define sim-w54-tvt-4b
    (make-hasheq '((orbital-command . 3) (planetary-fortress . 1) (supply-depot . 18)
                   (refinery . 6) (barracks . 4) (barracks-reactor . 2) (barracks-techlab . 2)
                   (factory . 3) (factory-techlab . 3) (starport . 2) (starport-reactor . 1) (starport-techlab . 1)
                   (engineering-bay . 2) (armory . 2))))
  (for ([step-i (in-range 8)])
    (define inp-tvt-4b
      (mk-step-input #:frame (+ 16128 (* step-i 44)) #:race 'Terran #:enemy-race 'Terran
                     #:minerals 380 #:gas 260 #:supply-used 132 #:supply-cap 186
                     #:mineral-harvesters 52 #:gas-harvesters 14
                     #:ready-bldgs (for/hasheq ([(k v) (in-hash sim-w54-tvt-4b)]) (values k v))
                     #:open-slots (hasheq 'worker 52 'townhall-any 4 'barracks 0 'barracks-reactor 0 'barracks-techlab 0)
                     #:units (hasheq 'scv 66 'marine 14 'marauder 10 'siege-tank 8 'viking-fighter 10 'medivac 4)
                     #:researched-upgrades '(stimpack combat-shield)
                     #:owm owm-tvt-5186466))
    (define ldg-tvt-4b (make-resource-ledger inp-tvt-4b))
    (run-infra-scaler! ldg-tvt-4b inp-tvt-4b #f
                       (worker-expand-plan 'macro-expand 66 4 40.0 66.0 1.0 #t 0.0 #f)
                       w54-tvt-biotank-mix)
    (for ([r (in-list (ledger-committed-requests ldg-tvt-4b))] #:when (eq? (ledger-request-id r) 'barracks))
      (hash-set! sim-w54-tvt-4b 'barracks (+ (hash-ref sim-w54-tvt-4b 'barracks 0) (ledger-request-count r)))))
  (check-true (and (>= (hash-ref sim-w54-tvt-4b 'barracks 0) 8)
                   (<= (hash-ref sim-w54-tvt-4b 'barracks 0) 10))
              (format "w54-l3-2a: 4-base Bio+Tank TvT at 12:00 scales 4 -> 8..10 Barracks (2*active_sat_min_bases, got ~a)"
                      (hash-ref sim-w54-tvt-4b 'barracks 0)))

  ;; (2b) 3-base saturated TvT Bio+Tank at 10:00 with 4 Barracks & 380M scales 4 -> 6 Barracks!
  (define sim-w54-tvt-3b
    (make-hasheq '((orbital-command . 3) (supply-depot . 14)
                   (refinery . 6) (barracks . 4) (barracks-reactor . 2) (barracks-techlab . 2)
                   (factory . 3) (factory-techlab . 3) (starport . 2) (starport-reactor . 1) (starport-techlab . 1)
                   (engineering-bay . 2) (armory . 1))))
  (for ([step-i (in-range 6)])
    (define inp-tvt-3b
      (mk-step-input #:frame (+ 13440 (* step-i 44)) #:race 'Terran #:enemy-race 'Terran
                     #:minerals 380 #:gas 240 #:supply-used 112 #:supply-cap 154
                     #:mineral-harvesters 42 #:gas-harvesters 14
                     #:ready-bldgs (for/hasheq ([(k v) (in-hash sim-w54-tvt-3b)]) (values k v))
                     #:open-slots (hasheq 'worker 42 'townhall-any 3 'barracks 0 'barracks-reactor 0 'barracks-techlab 0)
                     #:units (hasheq 'scv 56 'marine 14 'marauder 8 'siege-tank 6 'viking-fighter 8 'medivac 3)
                     #:researched-upgrades '(stimpack combat-shield)
                     #:owm owm-tvt-5186466))
    (define ldg-tvt-3b (make-resource-ledger inp-tvt-3b))
    (run-infra-scaler! ldg-tvt-3b inp-tvt-3b #f
                       (worker-expand-plan 'macro-expand 62 3 34.0 56.0 1.0 #t 0.0 #f)
                       w54-tvt-biotank-mix)
    (for ([r (in-list (ledger-committed-requests ldg-tvt-3b))] #:when (eq? (ledger-request-id r) 'barracks))
      (hash-set! sim-w54-tvt-3b 'barracks (+ (hash-ref sim-w54-tvt-3b 'barracks 0) (ledger-request-count r)))))
  (check-true (and (>= (hash-ref sim-w54-tvt-3b 'barracks 0) 6)
                   (<= (hash-ref sim-w54-tvt-3b 'barracks 0) 8))
              (format "w54-l3-2b: 3-base Bio+Tank TvT at 10:00 scales 4 -> 6..8 Barracks (2*active_sat_min_bases, got ~a)"
                      (hash-ref sim-w54-tvt-3b 'barracks 0)))

  ;; (2c) Upper cap preserved: 5-base Bio+Tank TvT at 12 Barracks with 1,600M adds 0 Barracks (<= 12)!
  (define inp-tvt-5b-cap12
    (mk-step-input #:frame 22000 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 1600 #:gas 400 #:supply-used 150 #:supply-cap 200
                   #:mineral-harvesters 60 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 2 'supply-depot 18
                                         'refinery 8 'barracks 12 'barracks-reactor 6 'barracks-techlab 6
                                         'factory 3 'factory-techlab 3 'starport 2 'starport-reactor 1 'starport-techlab 1
                                         'engineering-bay 2 'armory 2)
                   #:open-slots (hasheq 'worker 60 'townhall-any 5 'barracks 0 'barracks-reactor 0 'barracks-techlab 0)
                   #:units (hasheq 'scv 66 'marine 24 'marauder 12 'siege-tank 8 'viking-fighter 10 'medivac 4)
                   #:researched-upgrades '(stimpack combat-shield)
                   #:owm owm-tvt-5186466))
  (define ldg-tvt-5b-cap12 (make-resource-ledger inp-tvt-5b-cap12))
  (run-infra-scaler! ldg-tvt-5b-cap12 inp-tvt-5b-cap12 #f
                     (worker-expand-plan 'macro-expand 66 5 42.0 80.0 1.0 #t 0.0 #f)
                     w54-tvt-biotank-mix)
  (check-false (ormap (lambda (r) (eq? (ledger-request-id r) 'barracks))
                      (ledger-committed-requests ldg-tvt-5b-cap12))
               "w54-l3-2c: 5-base Bio+Tank TvT at 12 Barracks still stops at <= 12 even at 1,600M")

  ;; (3) W54-P0-4 Half B (`#5186450`): Protoss at 4:20 (5824f) with 1 ready + 1 constructing Nexus
  ;;     and 29 Probes (26 harvesting + 3 scouting/building/transferring) schedules Forge #1 at T1-core!
  (define fp-p-4m20-late-nat
    (build-frame-perception
     5824
     (list (mk-fp-unit 5461 'stalker 44.0 34.0) (mk-fp-unit 5462 'stalker 45.0 34.0)
           (mk-fp-unit 5463 'stalker 46.0 34.0) (mk-fp-unit 5464 'adept 47.0 34.0))
     (list (mk-fp-unit 5471 'nexus 32.0 32.0)
           (mk-fp-unit 5472 'nexus 52.0 32.0 #:build-progress 0.72) ; constructing Natural Nexus!
           (mk-fp-unit 5473 'gateway 38.0 36.0)
           (mk-fp-unit 5474 'robotics-facility 38.0 40.0)
           (mk-fp-unit 5475 'twilight-council 38.0 44.0 #:build-progress 0.40))
     (list (mk-fp-unit 5495 'marine 144.0 132.0) (mk-fp-unit 5496 'marauder 145.0 132.0))
     '()
     #:race 'Protoss #:minerals 220 #:vespene 110 #:supply-used 40 #:supply-cap 54))
  (define inp-p-4m20-29w
    (mk-step-input #:frame 5824 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 220 #:gas 110 #:supply-used 40 #:supply-cap 54
                   #:mineral-harvesters 23 #:gas-harvesters 3 ; 26 harvesting, 29 total live Probes!
                   #:ready-bldgs (hasheq 'nexus 1 'pylon 4 'assimilator 2 'warp-gate 2
                                         'cybernetics-core 1 'robotics-facility 1)
                   #:total-bldgs (hasheq 'nexus 2 'pylon 4 'assimilator 2 'warp-gate 2
                                         'cybernetics-core 1 'robotics-facility 1 'twilight-council 1)
                   #:open-slots (hasheq 'worker 23 'townhall-any 1 'warp-gate 2 'robotics-facility 1)
                   #:units (hasheq 'probe 29 'stalker 3 'adept 1)
                   #:researched-upgrades '(warp-gate-research)
                   #:perception fp-p-4m20-late-nat))
  (define ldg-p-4m20-29w (make-resource-ledger inp-p-4m20-29w))
  (run-infra-scaler! ldg-p-4m20-29w inp-p-4m20-29w #f
                     (worker-expand-plan 'macro-expand 38 2 4.5 8.0 1.0 #t 0.0 #f)
                     (hasheq 'stalker 0.45 'zealot 0.25 'immortal 0.30))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'forge)
                                      (eq? (ledger-request-tier r) 'T1-core)))
                     (ledger-committed-requests ldg-p-4m20-29w))
              "w54-l3-3a: Protoss at 4:20 with 1 ready + 1 constructing Nexus & 29 Probes schedules Forge at T1-core")

  ;; (3b) Even with only 100M in hand (below 150M Forge cost), Stage 2d-i reserves Forge #1 at T1-core!
  (define inp-p-4m20-29w-100m (struct-copy macro-step-input inp-p-4m20-29w [minerals 100]))
  (define ldg-p-4m20-29w-100m (make-resource-ledger inp-p-4m20-29w-100m))
  (run-infra-scaler! ldg-p-4m20-29w-100m inp-p-4m20-29w-100m #f
                     (worker-expand-plan 'macro-expand 38 2 4.5 8.0 1.0 #t 0.0 #f)
                     (hasheq 'stalker 0.45 'zealot 0.25 'immortal 0.30))
  (check-true (ormap (lambda (rv) (and (eq? (ledger-request-id (ledger-reservation-req rv)) 'forge)
                                       (eq? (ledger-request-tier (ledger-reservation-req rv)) 'T1-core)))
                     (resource-ledger-reservations ldg-p-4m20-29w-100m))
              "w54-l3-3b: Protoss at 4:20 with 1 ready + 1 constructing Nexus, 29 Probes, & 100M reserves Forge at T1-core"))

;; =============================================================================
;; Wave 55 Lane 2: W55-P1-4A (vc Protoss/Zerg <= 2:30 Zero-Damage Stabilized Bailout)
;;                 & W55-P1-4B (Terran / All-Race Fast 4th/5th Expansion Parity Past 8:00)
;; =============================================================================
(printf "[W55-L2] Verifying Wave 55 Lane 2 vc P/Z 2:30 Zero-Damage Bailout & >= 8:00 4th/5th Expansion Parity...\n")
(let ()
  ;; (1a) W55-P1-4A Protoss: vc Proxy 4-Gate at 2:35 (f=3472) with 0 damage against confirmed walled
  ;;      2-base Terran (2 CCs + Bunker + Marines) graduates cleanly to :follow-up macro!
  (define pb-p4g (lookup-playbook-by-id 'pvt-proxy-4gate-zealot-stalker))
  (define fp-p4g-walled
    (build-frame-perception
     3472
     (list (mk-fp-unit 5501 'zealot 128.0 140.0) (mk-fp-unit 5502 'zealot 129.0 140.0)
           (mk-fp-unit 5503 'zealot 130.0 140.0) (mk-fp-unit 5504 'stalker 131.0 140.0))
     (list (mk-fp-unit 5511 'nexus 32.0 32.0)
           (mk-fp-unit 5512 'gateway 96.0 96.0)
           (mk-fp-unit 5513 'gateway 99.0 96.0)
           (mk-fp-unit 5514 'cybernetics-core 36.0 36.0))
     (list (mk-fp-unit 5581 'marine 136.0 146.0) (mk-fp-unit 5582 'marine 137.0 146.0)
           (mk-fp-unit 5583 'marine 138.0 146.0) (mk-fp-unit 5584 'marine 139.0 146.0))
     (list (mk-fp-unit 5591 'orbital-command 160.0 160.0)
           (mk-fp-unit 5592 'command-center 142.0 150.0)
           (mk-fp-unit 5593 'bunker 138.0 148.0)
           (mk-fp-unit 5594 'barracks 150.0 152.0))
     #:race 'Protoss #:minerals 420 #:vespene 50 #:supply-used 28 #:supply-cap 39))
  (define owm-t-walled-2b
    (mk-owm-summary #:frame 3472 #:enemy-race 'Terran #:confirmed-bases 2
                    #:est-workers 26 #:workers-killed 0 #:prod-cnt 1
                    #:believed-army-sup 8 #:believed-army-val 450
                    #:known-units (hasheq 'marine 4)
                    #:known-bldgs (hasheq 'orbital-command 1 'command-center 1 'bunker 1 'barracks 1)))
  (define st-p4g (make-macro-engine-state))
  (define inp-p4g-bail
    (mk-step-input #:frame 3472 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 420 #:gas 50 #:supply-used 28 #:supply-cap 39
                   #:mineral-harvesters 18 #:gas-harvesters 0
                   #:ready-bldgs (hasheq 'nexus 1 'pylon 4 'gateway 4 'cybernetics-core 1)
                   #:open-slots (hasheq 'worker 18 'townhall-any 1 'gateway 2)
                   #:units (hasheq 'probe 18 'zealot 3 'stalker 1)
                   #:perception fp-p4g-walled
                   #:owm owm-t-walled-2b
                   #:override-playbook pb-p4g))
  (define out-p4g-bail (step-macro-engine! st-p4g inp-p4g-bail))
  (check-true (and (eq? (macro-engine-state-bo-branched-reason st-p4g) 'cheese-deflected-followup)
                   (not (eq? (macro-step-output-posture out-p4g-bail) 'cheese-commit))
                   (>= (macro-step-output-target-bases out-p4g-bail) 2))
              (format "w55-l2-1a: vc Protoss at 2:35 with 0 damage vs walled 2-base defender graduates cleanly to macro (posture=~a B*=~a reason=~a)"
                      (macro-step-output-posture out-p4g-bail)
                      (macro-step-output-target-bases out-p4g-bail)
                      (macro-engine-state-bo-branched-reason st-p4g)))

  ;; (1b) W55-P1-4A Zerg: vc 12-Pool at 2:35 (f=3472) with 0 damage against confirmed walled
  ;;      2-base Protoss (2 Nexuses + Shield Battery + Wall + defenders) graduates cleanly to macro!
  (define pb-12p (lookup-playbook-by-id 'zvp-12pool-ling-flood))
  (define fp-12p-walled
    (build-frame-perception
     3472
     (for/list ([i (in-range 10)]) (mk-fp-unit (+ 5600 i) 'zergling (+ 130.0 (* 0.4 i)) 142.0))
     (list (mk-fp-unit 5620 'hatchery 32.0 32.0)
           (mk-fp-unit 5621 'spawning-pool 36.0 34.0))
     (list (mk-fp-unit 5681 'zealot 138.0 148.0) (mk-fp-unit 5682 'zealot 139.0 148.0)
           (mk-fp-unit 5683 'adept 140.0 148.0))
     (list (mk-fp-unit 5691 'nexus 160.0 160.0)
           (mk-fp-unit 5692 'nexus 142.0 150.0)
           (mk-fp-unit 5693 'gateway 139.0 147.0)
           (mk-fp-unit 5694 'cybernetics-core 141.0 147.0)
           (mk-fp-unit 5695 'shield-battery 140.0 149.0))
     #:race 'Zerg #:minerals 300 #:vespene 40 #:supply-used 22 #:supply-cap 28))
  (define owm-p-walled-2b
    (mk-owm-summary #:frame 3472 #:enemy-race 'Protoss #:confirmed-bases 2
                    #:est-workers 28 #:workers-killed 0 #:prod-cnt 1
                    #:believed-army-sup 6 #:believed-army-val 325
                    #:known-units (hasheq 'zealot 2 'adept 1)
                    #:known-bldgs (hasheq 'nexus 2 'gateway 1 'cybernetics-core 1 'shield-battery 1)))
  (define st-12p-bail (make-macro-engine-state))
  (define inp-12p-bail
    (mk-step-input #:frame 3472 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 300 #:gas 40 #:supply-used 22 #:supply-cap 28 #:larva-count 3
                   #:mineral-harvesters 14 #:gas-harvesters 0
                   #:ready-bldgs (hasheq 'hatchery 1 'spawning-pool 1)
                   #:open-slots (hasheq 'larva 3 'townhall-any 1 'worker 14)
                   #:units (hasheq 'drone 14 'zergling 10 'overlord 2)
                   #:perception fp-12p-walled
                   #:owm owm-p-walled-2b
                   #:override-playbook pb-12p))
  (define out-12p-bail (step-macro-engine! st-12p-bail inp-12p-bail))
  (check-true (and (eq? (macro-engine-state-bo-branched-reason st-12p-bail) 'cheese-deflected-followup)
                   (not (eq? (macro-step-output-posture out-12p-bail) 'cheese-commit)))
              (format "w55-l2-1b: vc Zerg at 2:35 with 0 damage vs walled 2-base Protoss graduates cleanly to macro (posture=~a reason=~a)"
                      (macro-step-output-posture out-12p-bail)
                      (macro-engine-state-bo-branched-reason st-12p-bail)))

  ;; (1c) Converse: active damaging cheese (workers-killed = 3 -> destroyed-enemy-val > 0) stays committed!
  (define owm-p-damaged
    (mk-owm-summary #:frame 3472 #:enemy-race 'Protoss #:confirmed-bases 2
                    #:est-workers 22 #:workers-killed 3 #:prod-cnt 1
                    #:believed-army-sup 4 #:believed-army-val 225
                    #:known-units (hasheq 'zealot 2)
                    #:known-bldgs (hasheq 'nexus 2 'gateway 1 'cybernetics-core 1 'shield-battery 1)))
  (define st-12p-dmg (make-macro-engine-state))
  (define out-12p-dmg
    (step-macro-engine! st-12p-dmg
                        (struct-copy macro-step-input inp-12p-bail [owm owm-p-damaged])))
  (check-equal? (macro-step-output-posture out-12p-dmg) 'cheese-commit
                "w55-l2-1c: Active damaging vc Zerg cheese at 2:35 (3 Probes killed) stays in cheese-commit")

  ;; (1d) Converse: W48-OPEN-1 pre-signature proxy grace preserved while proxy Robo builds 1st Immortal!
  (define pb-probo (lookup-playbook-by-id 'pvp-proxy-robo-immortal))
  (define st-probo (make-macro-engine-state))
  (define inp-probo-pre
    (mk-step-input #:frame 3696 #:race 'Protoss #:enemy-race 'Protoss
                   #:minerals 260 #:gas 110 #:supply-used 28 #:supply-cap 39
                   #:mineral-harvesters 16 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'nexus 1 'pylon 4 'assimilator 2 'gateway 2
                                         'cybernetics-core 1 'robotics-facility 1)
                   #:open-slots (hasheq 'worker 16 'townhall-any 1 'gateway 2 'robotics-facility 1)
                   #:units (hasheq 'probe 22 'stalker 2) ; 0 Immortals yet -> sig-unit-ready? = #f!
                   #:perception fp-p4g-walled
                   #:owm owm-p-walled-2b
                   #:override-playbook pb-probo))
  (define out-probo-pre (step-macro-engine! st-probo inp-probo-pre))
  (check-equal? (macro-step-output-posture out-probo-pre) 'cheese-commit
                "w55-l2-1d: Proxy Robo before 1st signature Immortal preserves W48-OPEN-1 grace at 2:45")

  ;; (2a) W55-P1-4B (#5185274): Unbreached Terran at 9:00 (f=12096) on 3 bases with healthy >= 38 sup
  ;;      standing army facing OWM 5 enemy bases raises B* >= 5 and commits funded 4th CC cleanly!
  (define fp-t-9m-unbreached
    (build-frame-perception
     12096
     (append (for/list ([i (in-range 18)]) (mk-fp-unit (+ 5700 i) 'marine (+ 62.0 (* 0.3 i)) 34.0))
             (for/list ([i (in-range 6)])  (mk-fp-unit (+ 5730 i) 'marauder (+ 62.0 (* 0.4 i)) 36.0))
             (for/list ([i (in-range 4)])  (mk-fp-unit (+ 5740 i) 'siege-tank (+ 60.0 (* 0.8 i)) 32.0))
             (for/list ([i (in-range 2)])  (mk-fp-unit (+ 5750 i) 'medivac (+ 61.0 (* 1.0 i)) 35.0)))
     (list (mk-fp-unit 5760 'orbital-command 32.0 32.0)
           (mk-fp-unit 5761 'orbital-command 52.0 32.0)
           (mk-fp-unit 5762 'orbital-command 72.0 32.0)
           (mk-fp-unit 5763 'barracks 42.0 36.0)
           (mk-fp-unit 5764 'barracks 45.0 36.0)
           (mk-fp-unit 5765 'barracks 48.0 36.0)
           (mk-fp-unit 5766 'factory 42.0 40.0)
           (mk-fp-unit 5767 'starport 46.0 40.0))
     (list (mk-fp-unit 5790 'siege-tank 140.0 144.0) ; distant enemy across map
           (mk-fp-unit 5791 'viking-fighter 142.0 144.0))
     '()
     #:race 'Terran #:minerals 460 #:vespene 220 #:supply-used 108 #:supply-cap 134))
  (define owm-slowpoke-5b
    (mk-owm-summary #:frame 12096 #:enemy-race 'Terran #:confirmed-bases 5 #:happy-bases 5
                    #:est-workers 78 #:believed-army-sup 68 #:believed-army-val 5100
                    #:imminent-sup 18
                    #:known-units (hasheq 'siege-tank 6 'viking-fighter 8 'cyclone 4)
                    #:known-bldgs (hasheq 'orbital-command 3 'planetary-fortress 2 'factory 3 'starport 2)))
  (define inp-t-9m-3v5
    (mk-step-input #:frame 12096 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 460 #:gas 220 #:supply-used 108 #:supply-cap 134
                   #:mineral-harvesters 44 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 14 'refinery 5
                                         'barracks 3 'barracks-reactor 2 'barracks-techlab 1
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                         'engineering-bay 2 'armory 1)
                   #:open-slots (hasheq 'worker 44 'townhall-any 3 'barracks-reactor 1 'factory-techlab 0)
                   #:units (hasheq 'scv 58 'marine 18 'marauder 6 'siege-tank 4 'medivac 2) ; 46 sup army >= 38!
                   #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1)
                   #:perception fp-t-9m-unbreached
                   #:owm owm-slowpoke-5b))
  (define ldg-t-9m-3v5 (make-resource-ledger inp-t-9m-3v5))
  (define plan-t-9m-3v5
    (plan-worker-and-expand! (make-macro-engine-state) ldg-t-9m-3v5 inp-t-9m-3v5 #f))
  (check-true (>= (worker-expand-plan-target-bases plan-t-9m-3v5) 5)
              (format "w55-l2-2a: Unbreached 9:00 Terran on 3b facing OWM 5b raises B* >= 5 (got ~a)"
                      (worker-expand-plan-target-bases plan-t-9m-3v5)))
  (check-true (ormap (lambda (r) (and (eq? (ledger-request-id r) 'command-center)
                                      (eq? (ledger-request-action-kind r) 'expand)))
                     (ledger-committed-requests ldg-t-9m-3v5))
              "w55-l2-2b: Unbreached 9:00 Terran with 460M commits funded 4th CC toward 5-base parity")

  ;; (2b) Mineral-patch depletion (< 60% remaining mineral slots/base) at 9:00 also raises B* >= 4!
  (define inp-t-9m-depl
    (struct-copy macro-step-input inp-t-9m-3v5
                 [owm (mk-owm-summary #:frame 12096 #:enemy-race 'Terran #:confirmed-bases 3 #:happy-bases 3
                                      #:est-workers 56 #:believed-army-sup 60 #:believed-army-val 4500)]
                 [anchors-xy (hasheq 'optimal-mineral-slots 24)])) ; 24 / 48 = 50% < 60% saturation!
  (define ldg-t-9m-depl (make-resource-ledger inp-t-9m-depl))
  (define plan-t-9m-depl
    (plan-worker-and-expand! (make-macro-engine-state) ldg-t-9m-depl inp-t-9m-depl #f))
  (check-true (>= (worker-expand-plan-target-bases plan-t-9m-depl) 4)
              (format "w55-l2-2c: Unbreached 9:00 Terran with < 60%% remaining mineral slots/base raises B* >= 4 (got ~a)"
                      (worker-expand-plan-target-bases plan-t-9m-depl)))

  ;; (2c) Converse safety check: breached home (enemy combat inside 24t of bases) holds parity expansion!
  (define fp-t-9m-breached
    (build-frame-perception
     12096
     (append (for/list ([i (in-range 18)]) (mk-fp-unit (+ 5800 i) 'marine (+ 62.0 (* 0.3 i)) 34.0))
             (for/list ([i (in-range 6)])  (mk-fp-unit (+ 5830 i) 'marauder (+ 62.0 (* 0.4 i)) 36.0))
             (for/list ([i (in-range 4)])  (mk-fp-unit (+ 5840 i) 'siege-tank (+ 60.0 (* 0.8 i)) 32.0)))
     (list (mk-fp-unit 5860 'orbital-command 32.0 32.0)
           (mk-fp-unit 5861 'orbital-command 52.0 32.0)
           (mk-fp-unit 5862 'orbital-command 72.0 32.0))
     (append (for/list ([i (in-range 8)]) (mk-fp-unit (+ 5880 i) 'marauder (+ 54.0 (* 0.4 i)) 34.0))
             (for/list ([i (in-range 3)]) (mk-fp-unit (+ 5890 i) 'siege-tank-sieged (+ 56.0 (* 0.6 i)) 35.0)))
     '()
     #:race 'Terran #:minerals 460 #:vespene 220 #:supply-used 104 #:supply-cap 134))
  (define inp-t-9m-breached
    (struct-copy macro-step-input inp-t-9m-3v5 [perception fp-t-9m-breached]))
  (define ldg-t-9m-breached (make-resource-ledger inp-t-9m-breached))
  (define _plan-t-9m-breached
    (plan-worker-and-expand! (make-macro-engine-state) ldg-t-9m-breached inp-t-9m-breached #f))
  (check-false (ormap (lambda (r) (and (eq? (ledger-request-id r) 'command-center)
                                       (eq? (ledger-request-action-kind r) 'expand)))
                      (ledger-committed-requests ldg-t-9m-breached))
               "w55-l2-2d: Breached 9:00 Terran does NOT greedily commit 4th CC while defending active base breach"))

;; =============================================================================
;; Wave 56 Lane 1 (`W56-P0-3`): Opening Sharpness, Zero-Gap P/T Worker Continuity,
;;   Peaceful 3rd-Nexus Release, & Precision 2-Base Zerg `early-pool?` Gate
;; =============================================================================
(printf "[W56-L1] Verifying Wave 56 Lane 1 Opening Sharpness (Worker Continuity, PvZ/PvT 3rd Release, & ZvZ 2-Base Ling Gate)...\n")
(let ()
  ;; (1) Pre-handoff Protoss saving for 400M 3rd Nexus at 180M commits Probes on idle Nexuses instead of stalling!
  (define st-p-cont (make-macro-engine-state))
  (define pvz-pb-w56 (lookup-playbook-by-id 'PvZ-19-NEXUS-STARGATE-ORACLE-ARCHON))
  (define rdy-pvz-2b
    (hasheq 'nexus 2 'pylon 3 'gateway 2 'assimilator 2 'cybernetics-core 1
            'stargate 1 'robotics-facility 1 'shield-battery 1))
  (define out-p-cont
    (step-macro-engine!
     st-p-cont
     (mk-step-input #:frame 4900 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 180 #:gas 90 #:supply-used 36 #:supply-cap 54
                    #:mineral-harvesters 24 #:gas-harvesters 6
                    #:ready-bldgs rdy-pvz-2b #:total-bldgs rdy-pvz-2b
                    #:open-slots (hasheq 'worker 24 'townhall-any 2 'gateway 1 'stargate 1)
                    #:units (hasheq 'probe 30 'adept 1 'oracle 1)
                    #:produced-units (hasheq 'probe 30 'adept 1 'oracle 1)
                    #:pending-upgrades '(warp-gate-research)
                    #:override-playbook pvz-pb-w56
                    #:owm (mk-owm-summary #:frame 4900 #:enemy-race 'Zerg #:confirmed-bases 2))))
  (check-true (and (orders-have-sym? (macro-step-output-orders out-p-cont) 'probe)
                   (reservations-have-sym? (macro-step-output-reservations out-p-cont) 'nexus))
              "w56-l1-1a: Pre-handoff 2-base Protoss at 180M keeps training Probes while reserving 400M 3rd Nexus")

  ;; (2) Pre-handoff cheese playbook preserves its worker-cap and NEVER triggers macro worker continuity!
  (define st-ch-cap (make-macro-engine-state))
  (define p4g-pb-w56 (lookup-playbook-by-id 'pvt-proxy-4gate-zealot-stalker))
  (define rdy-p4g
    (hasheq 'nexus 1 'pylon 2 'gateway 2 'assimilator 1 'cybernetics-core 1))
  (define out-ch-cap
    (step-macro-engine!
     st-ch-cap
     (mk-step-input #:frame 2200 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 110 #:gas 40 #:supply-used 22 #:supply-cap 31
                    #:mineral-harvesters 16 #:gas-harvesters 3
                    #:ready-bldgs rdy-p4g #:total-bldgs rdy-p4g
                    #:open-slots (hasheq 'worker 16 'townhall-any 1 'gateway 1)
                    #:units (hasheq 'probe 19 'stalker 1)
                    #:produced-units (hasheq 'probe 19 'stalker 1)
                    #:override-playbook p4g-pb-w56)))
  (check-false (orders-have-sym? (macro-step-output-orders out-ch-cap) 'probe)
               "w56-l1-1b: Cheese playbook at worker-cap=19 does NOT trigger bo-opening-worker-continuity")

  ;; (3) Peaceful unscouted PvT releases 3rd Nexus at 4:25 (265s >= 260s) instead of holding until 6:30 (390s)!
  (define st-pvt-b3 (make-macro-engine-state))
  (define pvt-pb-w56 (lookup-playbook-by-id 'PvT-19-NEXUS-BLINK-COLOSSUS))
  (define rdy-pvt-2b
    (hasheq 'nexus 2 'pylon 4 'gateway 3 'assimilator 2 'cybernetics-core 1
            'twilight-council 1 'robotics-facility 1))
  (define owm-unscouted-t
    (mk-owm-summary #:frame 5936 #:enemy-race 'Terran #:confirmed-bases 1 #:prod-cnt 1
                    #:stopped-expanding? #f))
  (define out-pvt-b3
    (step-macro-engine!
     st-pvt-b3
     (mk-step-input #:frame 5936 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 420 #:gas 120 #:supply-used 42 #:supply-cap 62
                    #:mineral-harvesters 28 #:gas-harvesters 6
                    #:ready-bldgs rdy-pvt-2b #:total-bldgs rdy-pvt-2b
                    #:open-slots (hasheq 'worker 28 'townhall-any 0 'gateway 2)
                    #:units (hasheq 'probe 34 'adept 1 'stalker 3 'observer 1)
                    #:produced-units (hasheq 'probe 34 'adept 1 'stalker 3 'observer 1)
                    #:researched-upgrades '(warp-gate-research)
                    #:pending-upgrades '(blink)
                    #:override-playbook pvt-pb-w56
                    #:owm owm-unscouted-t)))
  (check-true (orders-have-sym? (macro-step-output-orders out-pvt-b3) 'nexus)
              "w56-l1-2a: Peaceful unscouted PvT at 4:25 (5936f) commits 3rd Nexus instead of 6:30 hold")

  ;; (4) Verified 1-base Terran (confirmed-empty Natural) STILL holds Protoss 3rd Nexus at 4:25!
  (define st-pvt-1b (make-macro-engine-state))
  (define owm-ver-1b-t
    (mk-owm-summary #:frame 5936 #:enemy-race 'Terran #:confirmed-bases 1 #:prod-cnt 1
                    #:stopped-expanding? #t))
  (define out-pvt-1b
    (step-macro-engine!
     st-pvt-1b
     (mk-step-input #:frame 5936 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 420 #:gas 120 #:supply-used 42 #:supply-cap 62
                    #:mineral-harvesters 28 #:gas-harvesters 6
                    #:ready-bldgs rdy-pvt-2b #:total-bldgs rdy-pvt-2b
                    #:open-slots (hasheq 'worker 28 'townhall-any 0 'gateway 2)
                    #:units (hasheq 'probe 34 'adept 1 'stalker 3 'observer 1)
                    #:produced-units (hasheq 'probe 34 'adept 1 'stalker 3 'observer 1)
                    #:researched-upgrades '(warp-gate-research)
                    #:pending-upgrades '(blink)
                    #:override-playbook pvt-pb-w56
                    #:owm owm-ver-1b-t)))
  (check-false (orders-have-sym? (macro-step-output-orders out-pvt-1b) 'nexus)
               "w56-l1-2b: Verified 1-base Terran (stopped-expanding) still holds Protoss 3rd Nexus at 4:25")

  ;; (5) Zerg early-pool? precision: 2-base Zerg opponent with 6 standard 2:25 Lings does NOT abort ZvZ 3rd Hatch,
  ;;     while 1-base Lings (<=2:50) and 2-base >=10 Speedling flood STILL trigger early-pool?!
  (define rdy-zvz-2b (hasheq 'hatchery 2 'extractor 1 'spawning-pool 1))
  (define fp-zvz-calm-6lings
    (build-frame-perception
     3248
     (list (mk-fp-unit 1 'drone 32.0 32.0) (mk-fp-unit 2 'queen 36.0 32.0))
     (list (mk-fp-unit 10 'hatchery 32.0 32.0) (mk-fp-unit 11 'hatchery 52.0 32.0))
     (for/list ([i (in-range 6)])
       (mk-fp-unit (+ 800 i) 'zergling (+ 105.0 (* 0.5 i)) 95.0 #:hp 35.0 #:max-hp 35.0))
     (list (mk-fp-unit 901 'hatchery 160.0 160.0) (mk-fp-unit 902 'hatchery 140.0 160.0))
     #:race 'Zerg #:minerals 320 #:vespene 20 #:supply-used 28 #:supply-cap 36))
  (define owm-zvz-2b-6l
    (mk-owm-summary #:frame 3248 #:enemy-race 'Zerg #:confirmed-bases 2 #:prod-cnt 1
                    #:known-units (hasheq 'zergling 6)))
  (define st-zvz-calm (make-macro-engine-state))
  (define inp-zvz-calm
    (mk-step-input #:frame 3248 #:race 'Zerg #:enemy-race 'Zerg
                   #:minerals 320 #:gas 20 #:supply-used 28 #:supply-cap 44
                   #:mineral-harvesters 18 #:gas-harvesters 3
                   #:ready-bldgs rdy-zvz-2b #:total-bldgs rdy-zvz-2b
                   #:units (hasheq 'drone 21 'queen 2 'zergling 6 'overlord 4)
                   #:produced-units (hasheq 'drone 21 'queen 2 'zergling 6 'overlord 4)
                   #:pending-upgrades '(metabolic-boost)
                   #:perception fp-zvz-calm-6lings #:owm owm-zvz-2b-6l))
  (define-values (_w-zcalm sc-zcalm) (build-bo-eval-world-and-scouts st-zvz-calm inp-zvz-calm))
  (define out-zvz-calm (step-macro-engine! st-zvz-calm inp-zvz-calm))
  (check-false (bo-scout-signals-enemy-early-pool? sc-zcalm)
               "w56-l1-3a: 2-base Zerg opponent with 6 standard mid-map Lings at 2:25 does NOT false-trigger early-pool?")
  (check-true (and (eq? (bo-playbook-id (bo-front-result-active-playbook (macro-step-output-bo-front out-zvz-calm)))
                        'ZvZ-16-HATCH-BANE-ROACH)
                   (orders-have-sym? (macro-step-output-orders out-zvz-calm) 'hatchery))
              "w56-l1-3b: Standard 2-base ZvZ stays on ZvZ-16-HATCH-BANE-ROACH and commits 28-supply 3rd Hatchery")

  ;; Positive controls: 1-base Lings at 2:00 AND 2-base >=10 Ling flood at 2:25 STILL trigger early-pool? = #t!
  (define-values (_w-z1b sc-z1b)
    (build-bo-eval-world-and-scouts
     (make-macro-engine-state)
     (mk-step-input #:frame 2688 #:race 'Zerg #:enemy-race 'Zerg
                    #:minerals 180 #:gas 20 #:supply-used 20 #:supply-cap 22
                    #:ready-bldgs rdy-zvz-2b #:total-bldgs rdy-zvz-2b
                    #:owm (mk-owm-summary #:frame 2688 #:enemy-race 'Zerg #:confirmed-bases 1
                                          #:known-units (hasheq 'zergling 4)))))
  (define-values (_w-zflood sc-zflood)
    (build-bo-eval-world-and-scouts
     (make-macro-engine-state)
     (mk-step-input #:frame 3248 #:race 'Zerg #:enemy-race 'Zerg
                    #:minerals 180 #:gas 20 #:supply-used 24 #:supply-cap 36
                    #:ready-bldgs rdy-zvz-2b #:total-bldgs rdy-zvz-2b
                    #:owm (mk-owm-summary #:frame 3248 #:enemy-race 'Zerg #:confirmed-bases 2
                                          #:known-units (hasheq 'zergling 10)))))
  (check-true (and (bo-scout-signals-enemy-early-pool? sc-z1b)
                   (bo-scout-signals-enemy-early-pool? sc-zflood))
              "w56-l1-3c: Genuine 1-base early pool and 2-base >=10 Speedling flood still trigger early-pool?"))

;; =============================================================================
;; Wave 57 Lane 2 (`W57-P0-3` & `W57-P1-5B`):
;;   1. >= 2:15 Pre-Spawn Proxy-Stall & Main/Natural Invasion Bailout (`#5185191`, `#5184886`)
;;   2. Hyper-Macro `W*` 80..85 Stretch vs Confirmed >= 5-Base / >= 74-Worker Opponents (`#5185276`)
;; =============================================================================
(printf "[W57-L2] Verifying Wave 57 Lane 2 Pre-Spawn Proxy-Stall Bailout & Hyper-Macro W* 80..85 Stretch...\n")
(let ()
  ;; (1a) W57-P0-3: Proxy Stargate at 2:20 (3136f) with 0 Stargate started & 0 Void Rays
  ;;      graduates immediately to :follow-up and unlocks home Cybernetics Core!
  (define pb-psg (lookup-playbook-by-id 'pvt-proxy-stargate-voidray))
  (define fp-psg-stalled
    (build-frame-perception
     3136
     (list (mk-fp-unit 5701 'probe 30.0 30.0))
     (list (mk-fp-unit 5711 'nexus 32.0 32.0)
           (mk-fp-unit 5712 'gateway 36.0 35.0)
           (mk-fp-unit 5713 'pylon 35.0 32.0))
     '()
     '()
     #:race 'Protoss #:minerals 220 #:vespene 60 #:supply-used 22 #:supply-cap 31))
  (define st-psg-stall (make-macro-engine-state))
  (define out-psg-stall
    (step-macro-engine!
     st-psg-stall
     (mk-step-input #:frame 3136 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 220 #:gas 60 #:supply-used 22 #:supply-cap 31
                    #:mineral-harvesters 16 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 2)
                    #:total-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 2) ; 0 stargate, 0 cyber!
                    #:open-slots (hasheq 'worker 16 'townhall-any 1 'gateway 1)
                    #:units (hasheq 'probe 22) ; 0 void-ray -> sig-unit-ready? = #f
                    #:perception fp-psg-stalled
                    #:override-playbook pb-psg)))
  (check-true (and (eq? (macro-engine-state-bo-branched-reason st-psg-stall) 'cheese-deflected-followup)
                   (not (eq? (macro-step-output-posture out-psg-stall) 'cheese-commit))
                   (orders-have-sym? (macro-step-output-orders out-psg-stall) 'cybernetics-core))
              (format "w57-l2-1a: Stalled 2:20 proxy Stargate (0 Stargate, 0 Void Rays) bails to :follow-up & builds home CyberCore (posture=~a reason=~a)"
                      (macro-step-output-posture out-psg-stall)
                      (macro-engine-state-bo-branched-reason st-psg-stall)))

  ;; (1b) W57-P0-3: Proxy Robo at 2:20 (3136f) with 0 Robotics Facility started (#5184886)
  ;;      graduates immediately to :follow-up and unlocks >= 2 bases!
  (define pb-probo-w57 (lookup-playbook-by-id 'pvp-proxy-robo-immortal))
  (define st-probo-stall (make-macro-engine-state))
  (define out-probo-stall
    (step-macro-engine!
     st-probo-stall
     (mk-step-input #:frame 3136 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 420 #:gas 100 #:supply-used 24 #:supply-cap 31
                    #:mineral-harvesters 16 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 3 'gateway 2 'assimilator 2 'cybernetics-core 1)
                    #:total-bldgs (hasheq 'nexus 1 'pylon 3 'gateway 2 'assimilator 2 'cybernetics-core 1) ; 0 robo!
                    #:open-slots (hasheq 'worker 16 'townhall-any 1 'gateway 2)
                    #:units (hasheq 'probe 22 'stalker 1) ; 0 immortals -> sig-unit-ready? = #f
                    #:perception fp-psg-stalled
                    #:override-playbook pb-probo-w57)))
  (check-true (and (eq? (macro-engine-state-bo-branched-reason st-probo-stall) 'cheese-deflected-followup)
                   (not (eq? (macro-step-output-posture out-probo-stall) 'cheese-commit))
                   (>= (macro-step-output-target-bases out-probo-stall) 2))
              (format "w57-l2-1b: Stalled 2:20 proxy Robo (0 Robo, 0 Immortals) bails to :follow-up with B*>=2 (posture=~a B*=~a)"
                      (macro-step-output-posture out-probo-stall)
                      (macro-step-output-target-bases out-probo-stall)))

  ;; (1c) W57-P0-3: Proxy Stargate at 2:20 (3136f) WITH Stargate started (0 Void Rays yet)
  ;;      invaded by >= 2 enemy Reapers in Main/Natural perimeter (#5185191) bails immediately!
  (define fp-psg-2reapers
    (build-frame-perception
     3136
     (list (mk-fp-unit 5721 'probe 30.0 30.0))
     (list (mk-fp-unit 5722 'nexus 32.0 32.0)
           (mk-fp-unit 5723 'gateway 36.0 35.0)
           (mk-fp-unit 5724 'cybernetics-core 38.0 35.0)
           (mk-fp-unit 5725 'stargate 96.0 96.0 #:build-progress 0.35))
     (list (mk-fp-unit 5781 'reaper 38.0 31.0)
           (mk-fp-unit 5782 'reaper 40.0 33.0))
     '()
     #:race 'Protoss #:minerals 220 #:vespene 100 #:supply-used 24 #:supply-cap 31))
  (define st-psg-inv (make-macro-engine-state))
  (define out-psg-inv
    (step-macro-engine!
     st-psg-inv
     (mk-step-input #:frame 3136 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 220 #:gas 100 #:supply-used 24 #:supply-cap 31
                    #:mineral-harvesters 16 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 3 'gateway 1 'assimilator 2 'cybernetics-core 1)
                    #:total-bldgs (hasheq 'nexus 1 'pylon 3 'gateway 1 'assimilator 2 'cybernetics-core 1 'stargate 1)
                    #:open-slots (hasheq 'worker 16 'townhall-any 1 'gateway 1)
                    #:units (hasheq 'probe 22) ; 0 void-rays yet
                    #:perception fp-psg-2reapers
                    #:override-playbook pb-psg)))
  (define out-psg-inv-pb (bo-front-result-active-playbook (macro-step-output-bo-front out-psg-inv)))
  (check-true (and (not (bo-cheese-meta? (bo-playbook-cheese-meta out-psg-inv-pb)))
                   (not (eq? (macro-step-output-posture out-psg-inv) 'cheese-commit)))
              (format "w57-l2-1c: Proxy Stargate at 2:20 with >= 2 invading Reapers in Main bails out to :follow-up/defend (pb=~a posture=~a reason=~a)"
                      (bo-playbook-id out-psg-inv-pb)
                      (macro-step-output-posture out-psg-inv)
                      (macro-engine-state-bo-branched-reason st-psg-inv)))

  ;; (1d) Converse W48-OPEN-1 preservation: healthy active proxy Stargate at 2:20 with only 1 lone scout Reaper
  ;;      (stargate=1 started, < 2 invading combat units) stays cleanly in cheese-commit!
  (define fp-psg-1reaper
    (build-frame-perception
     3136
     (list (mk-fp-unit 5721 'probe 30.0 30.0))
     (list (mk-fp-unit 5722 'nexus 32.0 32.0)
           (mk-fp-unit 5723 'gateway 36.0 35.0)
           (mk-fp-unit 5724 'cybernetics-core 38.0 35.0)
           (mk-fp-unit 5725 'stargate 96.0 96.0 #:build-progress 0.50))
     (list (mk-fp-unit 5781 'reaper 38.0 31.0)) ; lone scout Reaper only (< 2)
     '()
     #:race 'Protoss #:minerals 220 #:vespene 100 #:supply-used 24 #:supply-cap 31))
  (define st-psg-ok (make-macro-engine-state))
  (define out-psg-ok
    (step-macro-engine!
     st-psg-ok
     (mk-step-input #:frame 3136 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 220 #:gas 100 #:supply-used 24 #:supply-cap 31
                    #:mineral-harvesters 16 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 3 'gateway 1 'assimilator 2 'cybernetics-core 1)
                    #:total-bldgs (hasheq 'nexus 1 'pylon 3 'gateway 1 'assimilator 2 'cybernetics-core 1 'stargate 1)
                    #:open-slots (hasheq 'worker 16 'townhall-any 1 'gateway 1)
                    #:units (hasheq 'probe 22)
                    #:perception fp-psg-1reaper
                    #:override-playbook pb-psg)))
  (check-equal? (macro-step-output-posture out-psg-ok) 'cheese-commit
                "w57-l2-1d: Active proxy Stargate at 2:20 with lone scout Reaper preserves W48-OPEN-1 cheese-commit")

  ;; (2a) W57-P1-5B (#5185276): Unbreached 5-base economy facing confirmed 6-base hyper-macro
  ;;      opponent stretches W* smoothly into 80..85 across Terran, Protoss, and Zerg!
  (define owm-hyper-6b
    (mk-owm-summary #:frame 17472 #:enemy-race 'Terran #:confirmed-bases 6 #:happy-bases 6
                    #:est-workers 88 #:believed-army-sup 72 #:believed-army-val 5600
                    #:imminent-sup 16
                    #:known-units (hasheq 'siege-tank 4 'viking-fighter 10 'battlecruiser 4)
                    #:known-bldgs (hasheq 'orbital-command 4 'planetary-fortress 2 'starport 3)))
  (define fp-5b-unbreached-t
    (build-frame-perception
     17472
     (append (for/list ([i (in-range 20)]) (mk-fp-unit (+ 5900 i) 'marine (+ 62.0 (* 0.3 i)) 34.0))
             (for/list ([i (in-range 10)]) (mk-fp-unit (+ 5930 i) 'viking-fighter (+ 64.0 (* 0.5 i)) 36.0))
             (for/list ([i (in-range 4)])  (mk-fp-unit (+ 5950 i) 'thor (+ 60.0 (* 1.0 i)) 32.0)))
     (list (mk-fp-unit 5960 'orbital-command 32.0 32.0)
           (mk-fp-unit 5961 'orbital-command 52.0 32.0)
           (mk-fp-unit 5962 'orbital-command 72.0 32.0)
           (mk-fp-unit 5963 'planetary-fortress 92.0 32.0)
           (mk-fp-unit 5964 'orbital-command 112.0 32.0))
     (list (mk-fp-unit 5990 'viking-fighter 152.0 152.0)) ; distant enemy across map
     '()
     #:race 'Terran #:minerals 520 #:vespene 320 #:supply-used 148 #:supply-cap 200))
  (define inp-5b-hyper-t
    (mk-step-input #:frame 17472 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 520 #:gas 320 #:supply-used 148 #:supply-cap 200
                   #:mineral-harvesters 56 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'orbital-command 4 'planetary-fortress 1 'supply-depot 18 'refinery 8
                                         'barracks 6 'factory 3 'starport 3 'engineering-bay 2 'armory 2)
                   #:open-slots (hasheq 'worker 56 'townhall-any 5 'barracks 2 'starport 2)
                   #:units (hasheq 'scv 74 'marine 20 'viking-fighter 10 'thor 4 'medivac 4)
                   #:researched-upgrades '(stimpack combat-shield)
                   #:perception fp-5b-unbreached-t
                   #:owm owm-hyper-6b))
  (define plan-5b-hyper-t
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-5b-hyper-t) inp-5b-hyper-t #f))
  (check-true (and (>= (worker-expand-plan-worker-target plan-5b-hyper-t) 76)
                   (<= (worker-expand-plan-worker-target plan-5b-hyper-t) 92))
              (format "w57-l2-2a (W72 continuous curve): Unbreached 5-base Terran vs 6-base hyper-macro scales W* continuously past 72 with MULE offset (got ~a)"
                      (worker-expand-plan-worker-target plan-5b-hyper-t)))

  ;; Protoss 5-base vs 6-base hyper-macro
  (define inp-5b-hyper-p
    (mk-step-input #:frame 17472 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 520 #:gas 320 #:supply-used 148 #:supply-cap 200
                   #:mineral-harvesters 56 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'nexus 5 'pylon 18 'assimilator 8 'warp-gate 10
                                         'cybernetics-core 1 'robotics-facility 2 'twilight-council 1 'forge 2)
                   #:open-slots (hasheq 'worker 56 'townhall-any 5 'warp-gate 4)
                   #:units (hasheq 'probe 74 'stalker 18 'immortal 6 'archon 4)
                   #:researched-upgrades '(warp-gate-research blink)
                   #:owm owm-hyper-6b))
  (define plan-5b-hyper-p
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-5b-hyper-p) inp-5b-hyper-p #f))
  (check-true (and (>= (worker-expand-plan-worker-target plan-5b-hyper-p) 80)
                   (<= (worker-expand-plan-worker-target plan-5b-hyper-p) 96))
              (format "w57-l2-2b (W72 continuous curve): Unbreached 5-base Protoss vs 6-base hyper-macro scales W* continuously past 72 (got ~a)"
                      (worker-expand-plan-worker-target plan-5b-hyper-p)))

  ;; A lost army can leave plenty of free supply even on a mature economy.
  ;; Spare Nexuses must not turn that space into another wave of Probes.
  (define rebuild-p
    (struct-copy macro-step-input inp-5b-hyper-p
                 [frame 20316] [minerals 2185] [gas 546] [supply-used 161]
                 [ready-bldg-counts (hash-set* (macro-step-input-ready-bldg-counts inp-5b-hyper-p)
                                               'nexus 7 'assimilator 12)]
                 [total-bldg-counts (hash-set* (macro-step-input-total-bldg-counts inp-5b-hyper-p)
                                               'nexus 7 'assimilator 12)]
                 [unit-counts (hasheq 'probe 96 'zealot 8 'stalker 5 'immortal 4 'colossus 2)]))
  (define replay-ledger (make-resource-ledger rebuild-p))
  (define replay-plan
    (plan-worker-and-expand! (make-macro-engine-state) replay-ledger rebuild-p #f))
  (check-true (<= 80 (worker-expand-plan-worker-target replay-plan) 95))
  (check-equal? (run-worker-training! replay-ledger rebuild-p replay-plan) 0)

  ;; Zerg 5-base vs 6-base hyper-macro
  (define inp-5b-hyper-z
    (mk-step-input #:frame 17472 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 520 #:gas 320 #:supply-used 148 #:supply-cap 200 #:larva-count 10
                   #:mineral-harvesters 56 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'hatchery 4 'hive 1 'extractor 8 'spawning-pool 1
                                         'roach-warren 1 'hydralisk-den 1 'spire 1 'evolution-chamber 2)
                   #:open-slots (hasheq 'larva 10 'townhall-any 5 'worker 56)
                   #:units (hasheq 'drone 74 'queen 6 'hydralisk 16 'corruptor 10 'brood-lord 4 'overlord 18)
                   #:owm owm-hyper-6b))
  (define plan-5b-hyper-z
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-5b-hyper-z) inp-5b-hyper-z #f))
  (check-true (and (>= (worker-expand-plan-worker-target plan-5b-hyper-z) 84)
                   (<= (worker-expand-plan-worker-target plan-5b-hyper-z) 106))
              (format "w57-l2-2c (W72 continuous curve): Unbreached 5-base Zerg vs 6-base hyper-macro scales W* continuously past 72 (got ~a)"
                      (worker-expand-plan-worker-target plan-5b-hyper-z)))

  ;; (2b) Converse guards: normal 3-base opponent stays <= 6b hyper-macro W*, and high-bank near-maxout (>= 188 sup, >= 2200M/1000G) tapers W*!
  (define owm-norm-3b
    (mk-owm-summary #:frame 17472 #:enemy-race 'Terran #:confirmed-bases 3 #:happy-bases 3
                    #:est-workers 60 #:believed-army-sup 68 #:believed-army-val 5000))
  (define inp-5b-norm-t (struct-copy macro-step-input inp-5b-hyper-t [owm owm-norm-3b]))
  (define plan-5b-norm-t
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-5b-norm-t) inp-5b-norm-t #f))
  (define inp-5b-maxout-t (struct-copy macro-step-input inp-5b-hyper-t [supply-used 190] [minerals 2600] [gas 1200]))
  (define plan-5b-maxout-t
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-5b-maxout-t) inp-5b-maxout-t #f))
  (check-true (and (<= (worker-expand-plan-worker-target plan-5b-norm-t)
                       (worker-expand-plan-worker-target plan-5b-hyper-t))
                   (<= (worker-expand-plan-worker-target plan-5b-maxout-t) 70))
              (format "w57-l2-2d (W72 endgame taper): 3b opponent stays <= hyper W* & >= 190-sup high-bank tapers W* <= 70 (norm=~a hyper=~a highbank-maxout=~a)"
                      (worker-expand-plan-worker-target plan-5b-norm-t)
                      (worker-expand-plan-worker-target plan-5b-hyper-t)
                      (worker-expand-plan-worker-target plan-5b-maxout-t))))

;; =============================================================================
;; Wave 58 Lane 4 (`W58-P1-4D`): Post-Bailout `vc` Zerg Prompt 3rd Hatchery (`#5185277`)
;; =============================================================================
(printf "[W58-L4] Verifying Wave 58 Lane 4 Post-Bailout vc Zerg Prompt 3rd Hatchery...\n")
(let ()
  ;; (1a) Unbreached post-bailout `vc` Zerg at 3:45 (5040f) with 2 Hatcheries, 26 Drones,
  ;;      Roach army parity vs 2-base Terran (mirroring #5185277) commits 3rd Hatchery promptly!
  (define rdy-z2b (hasheq 'hatchery 2 'extractor 2 'spawning-pool 1 'roach-warren 1))
  (define fp-z2b-calm
    (build-frame-perception
     5040
     (append (for/list ([i (in-range 8)]) (mk-fp-unit (+ 5800 i) 'roach (+ 52.0 (* 0.5 i)) 34.0))
             (list (mk-fp-unit 5820 'queen 34.0 32.0) (mk-fp-unit 5821 'queen 52.0 32.0)))
     (list (mk-fp-unit 5830 'hatchery 32.0 32.0) (mk-fp-unit 5831 'hatchery 52.0 32.0))
     (list (mk-fp-unit 5840 'marine 142.0 150.0))
     (list (mk-fp-unit 5850 'orbital-command 160.0 160.0) (mk-fp-unit 5851 'command-center 142.0 150.0))
     #:race 'Zerg #:minerals 320 #:vespene 80 #:supply-used 46 #:supply-cap 52))
  (define owm-t2b
    (mk-owm-summary #:frame 5040 #:enemy-race 'Terran #:confirmed-bases 2 #:happy-bases 2
                    #:est-workers 30 #:believed-army-sup 14 #:believed-army-val 1050
                    #:imminent-sup 4 #:prod-cnt 3
                    #:known-units (hasheq 'marine 6) #:known-bldgs (hasheq 'barracks 2 'factory 1)))
  (define bf-vc-bail
    (bo-front-result #f 'cheese-fallback-followup #t #f '() 0 '() #f))
  (define inp-z-bail-320
    (mk-step-input #:frame 5040 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 320 #:gas 80 #:supply-used 46 #:supply-cap 52 #:larva-count 4
                   #:mineral-harvesters 20 #:gas-harvesters 6
                   #:ready-bldgs rdy-z2b #:total-bldgs rdy-z2b
                   #:open-slots (hasheq 'larva 4 'worker 20 'townhall-any 2)
                   #:units (hasheq 'drone 26 'queen 2 'roach 8 'overlord 5)
                   #:perception fp-z2b-calm #:owm owm-t2b))
  (define led-z-320 (make-resource-ledger inp-z-bail-320))
  (define plan-z-320 (plan-worker-and-expand! (make-macro-engine-state) led-z-320 inp-z-bail-320 bf-vc-bail))
  (check-true (and (>= (worker-expand-plan-target-bases plan-z-320) 3)
                   (for/or ([r (in-list (ledger-committed-requests led-z-320))])
                     (eq? (ledger-request-id r) 'hatchery)))
              (format "w58-l4-1a: Unbreached post-bailout vc Zerg (26 Drones @ 3:45) commits 3rd Hatchery immediately (B*=~a)"
                      (worker-expand-plan-target-bases plan-z-320)))

  ;; (1b) Post-bailout `vc` Zerg at 4:05 (5488f >= 4:00) with 22 Drones & 160M escrows 3rd Hatchery at T0-survival!
  (define inp-z-bail-160
    (struct-copy macro-step-input inp-z-bail-320
                 [frame 5488] [minerals 160] [mineral-harvesters 16]
                 [unit-counts (hasheq 'drone 22 'queen 2 'roach 8 'overlord 5)]))
  (define led-z-160 (make-resource-ledger inp-z-bail-160))
  (define plan-z-160 (plan-worker-and-expand! (make-macro-engine-state) led-z-160 inp-z-bail-160 bf-vc-bail))
  (check-true (and (>= (worker-expand-plan-target-bases plan-z-160) 3)
                   (for/or ([rv (in-list (resource-ledger-reservations led-z-160))])
                     (define rq (ledger-reservation-req rv))
                     (and (eq? (ledger-request-id rq) 'hatchery)
                          (eq? (ledger-request-tier rq) 'T0-survival))))
              (format "w58-l4-1b: Post-bailout vc Zerg (>= 4:00, 160M) reserves 3rd Hatchery at T0-survival (B*=~a)"
                      (worker-expand-plan-target-bases plan-z-160)))

  ;; (1c) Converse acute-rush guard: actively breached 2-base Zerg (Reapers/Hellions inside Main) holds 3rd Hatchery!
  (define fp-z2b-breached
    (build-frame-perception
     5488
     (list (mk-fp-unit 5860 'drone 32.0 32.0) (mk-fp-unit 5861 'queen 34.0 32.0))
     (list (mk-fp-unit 5862 'hatchery 32.0 32.0) (mk-fp-unit 5863 'hatchery 52.0 32.0))
     (for/list ([i (in-range 6)]) (mk-fp-unit (+ 5870 i) 'reaper (+ 35.0 (* 0.5 i)) 33.0))
     (list (mk-fp-unit 5880 'orbital-command 160.0 160.0))
     #:race 'Zerg #:minerals 320 #:vespene 40 #:supply-used 34 #:supply-cap 44))
  (define inp-z-breached
    (mk-step-input #:frame 5488 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 320 #:gas 40 #:supply-used 34 #:supply-cap 44 #:larva-count 4
                   #:mineral-harvesters 20 #:gas-harvesters 6
                   #:ready-bldgs rdy-z2b #:total-bldgs rdy-z2b
                   #:open-slots (hasheq 'larva 4 'worker 20 'townhall-any 2)
                   #:units (hasheq 'drone 26 'queen 2 'zergling 4 'overlord 4)
                   #:perception fp-z2b-breached #:owm owm-t2b))
  (define led-z-br (make-resource-ledger inp-z-breached))
  (define _plan-z-br (plan-worker-and-expand! (make-macro-engine-state) led-z-br inp-z-breached bf-vc-bail))
  (check-false (for/or ([r (in-list (ledger-committed-requests led-z-br))])
                 (eq? (ledger-request-id r) 'hatchery))
               "w58-l4-1c: Actively breached 2-base Zerg under Main Reaper rush holds greedy 3rd Hatchery"))

;; A just-completed natural can have absent or zero-valued patch observations.
;; Keep the first defenders funded even when there is cash for a third base.
(let ()
  (define (patches x amount)
    (for/list ([i (in-range 8)])
      (hasheq 'x (+ x i) 'y 47.0 'mineral-contents amount)))
  (define main-line (patches 40 1200))
  (define (defense-input frame minerals bank)
    (define fp
      (build-frame-perception
       frame '() (list (mk-fp-unit 1 'hatchery 42 42) (mk-fp-unit 2 'hatchery 68 42)) '() '()
       #:race 'Zerg #:minerals bank #:vespene 80 #:supply-used 19 #:supply-cap 28))
    (define belief
      (mk-owm-summary #:frame frame #:enemy-race 'Zerg #:confirmed-bases 1 #:happy-bases 1
                      #:est-workers 19 #:believed-army-sup 6 #:believed-army-val 300
                      #:imminent-sup 6 #:prod-cnt 1 #:known-units (hasheq 'zergling 12)))
    (mk-step-input #:frame frame #:race 'Zerg #:enemy-race 'Zerg
                   #:minerals bank #:gas 80 #:supply-used 19 #:supply-cap 28 #:larva-count 5
                   #:mineral-harvesters 16 #:gas-harvesters 3
                   #:ready-bldgs (hasheq 'hatchery 2 'extractor 1)
                   #:total-bldgs (hasheq 'hatchery 2 'extractor 1 'spawning-pool 1)
                   #:open-slots (hasheq 'larva 5 'worker 16 'townhall-any 2)
                   #:units (hasheq 'drone 19 'overlord 3)
                   #:perception fp #:owm belief
                   #:anchors-xy (hasheq 'main '(42.0 . 42.0) 'natural '(68.0 . 42.0)
                                        'third '(64.5 . 70.5) 'mineral-patches minerals)))
  (define (recovery frame minerals)
    (define input (defense-input frame minerals 350))
    (define ledger (make-resource-ledger input))
    (define plan
      (plan-worker-and-expand! (make-macro-engine-state) ledger input
                               (bo-front-result #f #f #t 'defend-rush '() 0 '() #f)))
    (list (worker-expand-plan-target-bases plan)
          (for/list ([req (in-list (append (ledger-committed-requests ledger)
                                           (map ledger-reservation-req (resource-ledger-reservations ledger))))]
                     #:when (eq? (ledger-request-id req) 'hatchery))
            (ledger-request-reason req))))
  (for ([sample (in-list (list '() main-line (append main-line (patches 66 0))
                               (append main-line (patches 66 1500))))])
    (check-equal? (recovery (SC2-SECONDS->FRAMES 120) sample) '(2 ())
                  "Hold the third during an opening rush regardless of natural visibility"))
  (check-equal? (recovery (SC2-SECONDS->FRAMES 660) (append main-line (patches 66 0)))
                '(3 (expand-mined-out-recovery))
                "Preserve emergency replacement of an exhausted mineral line")
  (define (funded-step sec)
    (step-macro-engine!
     (make-macro-engine-state)
     (defense-input (SC2-SECONDS->FRAMES sec) main-line 550)))
  (define early (funded-step 120))
  (check-false (orders-have-sym? (macro-step-output-orders early) 'hatchery))
  (check-false (reservations-have-sym? (macro-step-output-reservations early) 'hatchery))
  (check-not-false (regexp-match? #rx"expansion=expand-mined-out-recovery live=1/2 mineral_slots=16"
                                  (macro-step-output-telemetry-line (funded-step 660)))))

;; Rebuild gas access and limit Probe replacements when the old line dries up.
(let ()
  (define frame (SC2-SECONDS->FRAMES 620))
  (define (economy slots #:progress [bp #f] #:gas-x [gx 52] #:flying? [flying? #f]
                    #:workers [workers 16] #:ready [n 1])
    (define halls
      (cons (hash-set (mk-fp-unit 1 'nexus 32 32) 'ideal-harvesters slots)
            (if bp
                (list (hash-set (mk-fp-unit 2 'nexus 52 32 #:build-progress bp #:flying? flying?)
                                'ideal-harvesters 16))
                '())))
    (define gas
      (for/list ([y '(27 37)])
        (hash-set* (mk-fp-unit y 'assimilator gx y) 'vespene-contents 1200 'ideal-harvesters 3)))
    (define fp (build-frame-perception frame '() (append halls gas) '() '()
                                       #:race 'Protoss #:minerals 350 #:vespene 0
                                       #:supply-used 60 #:supply-cap 100))
    (define ready (hasheq 'nexus (if (equal? bp 1.0) 2 n) 'assimilator 2
                          'gateway 2 'cybernetics-core 1 'pylon 6))
    (mk-step-input #:frame frame #:race 'Protoss #:enemy-race 'Protoss
                   #:minerals 350 #:gas 0 #:supply-used 60 #:supply-cap 100
                   #:mineral-harvesters workers #:gas-harvesters 0
                   #:ready-bldgs ready #:total-bldgs (if bp (hash-set ready 'nexus 2) ready)
                   #:open-slots (hasheq 'worker workers 'nexus 1 'townhall-any 1)
                   #:units (hasheq 'probe workers 'stalker 22)
                   #:perception fp))
  (define (counts input)
    (call-with-values (lambda () (active-geyser-counts-for-input input)) list))
  (define (play input)
    (define st (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st #t)
    (step-macro-engine! st input))
  (define dry (economy 8))
  (check-equal? (counts dry) '(0 0 2) "Orphan gas buildings still occupy their vents")
  (check-equal? (counts (economy 8 #:progress 0.95)) '(0 0 2))
  (check-equal? (counts (economy 8 #:progress 1.0)) '(2 0 2))
  (check-equal? (counts (economy 8 #:progress 1.0 #:flying? #t)) '(0 0 2))
  (check-equal? (counts (economy 8 #:ready 2)) '(2 0 2) "Incomplete observation preserves estimates")
  (define out (play dry))
  (check-equal? (flow-stoichiometry-report-target-gas-workers (macro-step-output-flow-report out)) 0)
  (check-true (reservations-have-sym? (macro-step-output-reservations out) 'assimilator)
              "Keep gas behind the Nexus reservation when funds are tight")
  (define (funded input)
    (play (struct-copy macro-step-input input [minerals 475]))) ; physics: Nexus plus Assimilator
  (define orders (macro-step-output-orders (funded dry)))
  (check-true (orders-have-sym? orders 'nexus))
  (check-true (orders-have-sym? orders 'assimilator) "Fund gas at the surviving Nexus")
  (check-false (orders-have-sym? orders 'probe))
  (check-true (orders-have-sym? (macro-step-output-orders (funded (economy 16))) 'probe)
              "A full line can still train with the same bank")
  (check-equal? (macro-step-output-worker-target (play (economy 0))) 1
                "Retain one builder on a fully depleted map")
  (check-equal? (macro-step-output-worker-target (play (economy 4))) 6)
  (check-true (> (macro-step-output-worker-target (play (economy 8 #:ready 2))) 12))
  (check-true (<= (macro-step-output-worker-target out) 12)
              "Four patches can employ at most twelve mineral workers")
  (check-false (orders-have-sym? (macro-step-output-orders out) 'probe))
  (check-true (> (macro-step-output-worker-target (play (economy 8 #:progress 0.95))) 12)
              "Allow advance training as the new Nexus nears completion")
  (for ([input (list (economy 16) (economy 8 #:progress 1.0) (economy 8 #:gas-x 32))])
    (check-true (> (macro-step-output-worker-target (play input)) 12))))

;; Gas income can outlast minerals. The final patches must still cover
;; the new base before the planner diverts money from normal production.
(let ()
  (define (mineral-recovery bank contents #:pending [pending 0] #:unsafe? [unsafe? #f]
                            #:remote [remote 24] #:gates [gates 0])
    (define frame (SC2-SECONDS->FRAMES 1400))
    (define bases '(30 56 82 108))
    (define buildings
      (append (for/list ([x (in-list bases)]) (mk-fp-unit x 'nexus x 40))
              (for/list ([x (in-list bases)])
                (hash-set* (mk-fp-unit (+ 900 x) 'assimilator x 34)
                           'ideal-harvesters 3 'vespene-contents 1300))
              (for/list ([i (in-range gates)]) (mk-fp-unit (+ 120 i) 'gateway 32 (+ 42 i)))))
    (define patches
      (append (for/list ([x (in-list '(82 108))] #:when (positive? contents))
                (hasheq 'id (+ 300 x) 'type 'mineral-field 'x x 'y 46 'mineral-contents contents))
              (for/list ([i (in-range remote)])
                (hasheq 'id (+ 500 i) 'type 'mineral-field 'x (+ 30 i) 'y 100 'mineral-contents 1500))))
    (define fp (build-frame-perception
                frame '() buildings
                (if unsafe? (for/list ([i (in-range 12)]) (mk-fp-unit (+ 200 i) 'stalker 33 (+ 40 i))) '())
                '() #:race 'Protoss #:minerals bank #:vespene 150 #:supply-used 141 #:supply-cap 200))
    (define ready (hasheq 'nexus 4 'gateway gates 'assimilator 4 'cybernetics-core 1 'pylon 12))
    (define st (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st #t)
    (step-macro-engine!
     st (mk-step-input
         #:frame frame #:race 'Protoss #:enemy-race 'Zerg
         #:minerals bank #:gas 150 #:supply-used 141 #:supply-cap 200
         #:mineral-harvesters 56 #:gas-harvesters 12
         #:ready-bldgs ready #:total-bldgs (hash-set ready 'nexus (+ 4 pending))
         #:open-slots (hasheq 'worker 68 'nexus 4 'townhall-any 4)
         #:units (hasheq 'probe 68 'stalker 35)
         #:perception fp #:owm (mk-owm-summary #:frame frame #:enemy-race 'Zerg
                             #:confirmed-bases 6 #:happy-bases 6 #:est-workers 78
                             #:believed-army-sup 80 #:believed-army-val 4800 #:imminent-sup 8 #:prod-cnt 5)
         #:anchors-xy (hasheq 'main '(30.0 . 40.0) 'natural '(56.0 . 40.0)
                              'third '(82.0 . 40.0) 'mineral-patches patches))))
  (define (requested? out)
    (or (orders-have-sym? (macro-step-output-orders out) 'nexus)
        (reservations-have-sym? (macro-step-output-reservations out) 'nexus)))
  (check-true (orders-have-sym? (macro-step-output-orders (mineral-recovery 400 0)) 'nexus)
              "Gas alone cannot sustain mining after the last mineral line expires")
  (for ([gates '(0 2)])
    (define saving (mineral-recovery 275 220 #:gates gates))
    (check-true (reservations-have-sym? (macro-step-output-reservations saving) 'nexus)
                "Reserve the next Nexus while the last patches can cover the shortfall"))
  (check-false (requested? (mineral-recovery 275 50)) "Remaining minerals cannot fund a replacement")
  (check-false (requested? (mineral-recovery 400 0 #:pending 1)) "A replacement is already coming")
  (check-false (requested? (mineral-recovery 400 0 #:unsafe? #t)) "Do not bypass defense during a breach")
  (check-false (requested? (mineral-recovery 400 0 #:remote 1)) "A partial mineral sample is insufficient"))

;; =============================================================================
;; Wave 59 Lane 4 (`W59-P1-4A`, `W59-P1-4B`, `W59-P1-5A`):
;;   1. Post-10m `defend-rush` Economy Recovery Floor (`W* >= 42`, Larva >= 0.35, Gas recovery)
;;   2. Mined-Out Emergency Expansion (`< 12` live patches & `>= 300M` & `home-val-18 == 0`)
;;   3. `vc` Terran Post-Bailout Natural CC Timing (`<= 2:45..3:15`, no 4:15 `TERRAN_111_STALL`)
;; =============================================================================
(printf "[W59-L4] Verifying Wave 59 Lane 4 Post-10m Defend-Rush Econ Floor, Mined-Out Expand, & vc Terran Nat CC...\n")
(let ()
  ;; (1a) W59-P1-4A: Zerg at 15:00 (20160f) under defend-rush with 20 Drones, 3 Hatcheries
  ;;      (2 live mining bases, 1 active Extractor), burrowed Lurkers holding choke cleanly
  ;;      (home-val-18 == 0.0, enemy army 26t outside Natural) lifts W* >= 42, Larva >= 0.35,
  ;;      and commits replacement Extractor!
  (define rdy-z3b-59 (hasheq 'hatchery 2 'lair 1 'extractor 1 'spawning-pool 1 'hydralisk-den 1 'lurker-den 1))
  (define mps-z3b-10p
    (append
     (for/list ([i (in-range 4)]) (hash 'id (+ 59010 i) 'x (+ 56.0 (* 0.8 i)) 'y 32.0 'minerals 700))
     (for/list ([i (in-range 6)]) (hash 'id (+ 59020 i) 'x (+ 78.0 (* 0.8 i)) 'y 32.0 'minerals 900))))
  (define fp-z3b-choke-hold
    (build-frame-perception
     20160
     (append (for/list ([i (in-range 5)]) (mk-fp-unit (+ 59100 i) 'lurker-mp-burrowed (+ 60.0 (* 0.5 i)) 34.0))
             (list (mk-fp-unit 59110 'queen 34.0 32.0) (mk-fp-unit 59111 'queen 52.0 32.0)))
     (list (mk-fp-unit 59120 'lair 32.0 32.0)
           (mk-fp-unit 59121 'hatchery 52.0 32.0)
           (mk-fp-unit 59122 'hatchery 74.0 32.0)
           (hash-set (mk-fp-unit 59123 'extractor 50.0 38.0) 'vespene 1200))
     (for/list ([i (in-range 14)]) (mk-fp-unit (+ 59150 i) 'roach (+ 76.0 (* 0.4 i)) 58.0)) ; 26t outside Nat/3rd -> home-val-18 = 0
     (list (mk-fp-unit 59190 'hive 160.0 160.0))
     #:race 'Zerg #:minerals 320 #:vespene 80 #:supply-used 62 #:supply-cap 110))
  (define owm-z-59
    (mk-owm-summary #:frame 20160 #:enemy-race 'Zerg #:confirmed-bases 6 #:happy-bases 6
                    #:est-workers 80 #:believed-army-sup 85 #:believed-army-val 6400
                    #:imminent-sup 42 #:prod-cnt 6))
  (define inp-z-59a
    (mk-step-input #:frame 20160 #:race 'Zerg #:enemy-race 'Zerg
                   #:minerals 320 #:gas 80 #:supply-used 62 #:supply-cap 110 #:larva-count 6
                   #:mineral-harvesters 17 #:gas-harvesters 3
                   #:ready-bldgs rdy-z3b-59 #:total-bldgs rdy-z3b-59
                   #:open-slots (hasheq 'larva 6 'worker 17 'townhall-any 3)
                   #:units (hasheq 'drone 20 'queen 2 'lurker 5 'overlord 12)
                   #:perception fp-z3b-choke-hold #:owm owm-z-59
                   #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(52.0 . 32.0) 'third '(74.0 . 32.0)
                                        'mineral-patches mps-z3b-10p)))
  (define bf-def-59 (bo-front-result #f #f #t 'defend-rush '() 0 '() #f))
  (define led-z-59a (make-resource-ledger inp-z-59a))
  (define plan-z-59a (plan-worker-and-expand! (make-macro-engine-state) led-z-59a inp-z-59a bf-def-59))
  (check-true (and (eq? (worker-expand-plan-posture plan-z-59a) 'defend-rush)
                   (>= (worker-expand-plan-worker-target plan-z-59a) 42)
                   (>= (worker-expand-plan-zerg-worker-frac plan-z-59a) 0.35))
              (format "w59-l4-1a: Post-10m unbreached defend-rush lifts W*>=42 & Larva>=0.35 (post=~a W*=~a frac=~a)"
                      (worker-expand-plan-posture plan-z-59a)
                      (worker-expand-plan-worker-target plan-z-59a)
                      (worker-expand-plan-zerg-worker-frac plan-z-59a)))
  (check-true (and (>= (worker-expand-plan-target-bases plan-z-59a) 4)
                   (for/or ([r (in-list (ledger-committed-requests led-z-59a))])
                     (and (eq? (ledger-request-id r) 'hatchery)
                          (eq? (ledger-request-tier r) 'T0-survival)
                          (not (ledger-request-hint-xy r)))))
              (format "w59-l4-2a: <12 remaining patches (10) & >=300M commits mined-out Hatchery at T0-survival even under defend-rush (B*=~a)"
                      (worker-expand-plan-target-bases plan-z-59a)))

  ;; (1b) Post-10m unbreached defend-rush with 20w, 1 active Extractor & 150M/80G commits replacement Extractor
  (define mps-z3b-16p
    (append
     (for/list ([i (in-range 8)]) (hash 'id (+ 59030 i) 'x (+ 56.0 (* 0.8 i)) 'y 32.0 'minerals 1000))
     (for/list ([i (in-range 8)]) (hash 'id (+ 59040 i) 'x (+ 78.0 (* 0.8 i)) 'y 32.0 'minerals 1000))))
  (define inp-z-59g
    (struct-copy macro-step-input inp-z-59a
                 [minerals 150]
                 [anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(52.0 . 32.0) 'third '(74.0 . 32.0)
                                     'mineral-patches mps-z3b-16p)]))
  (define led-z-59g (make-resource-ledger inp-z-59g))
  (define _plan-z-59g (plan-worker-and-expand! (make-macro-engine-state) led-z-59g inp-z-59g bf-def-59))
  (check-true (for/or ([r (in-list (ledger-committed-requests led-z-59g))])
                (eq? (ledger-request-id r) 'extractor))
              "w59-l4-1b: Post-10m unbreached defend-rush with 1 Extractor & 80G commits replacement Extractor")
  (check-false (for/or ([r (in-list (ledger-committed-requests led-z-59g))])
                 (eq? (ledger-request-id r) 'hatchery))
               "w59-l4-2b: >=12 remaining patches (16) does NOT false-trigger mined-out emergency expand")

  ;; (1c) Converse guards: early (< 10:00) OR active mineral-line breach (home-val-18 > 0) keeps strict caps!
  (define fp-z3b-breach18
    (build-frame-perception
     20160
     (list (mk-fp-unit 59200 'queen 34.0 32.0))
     (list (mk-fp-unit 59220 'lair 32.0 32.0)
           (mk-fp-unit 59221 'hatchery 52.0 32.0)
           (mk-fp-unit 59222 'hatchery 74.0 32.0))
     (for/list ([i (in-range 10)]) (mk-fp-unit (+ 59250 i) 'roach (+ 35.0 (* 0.3 i)) 33.0)) ; 4t inside Main -> home-val-18 > 0!
     (list (mk-fp-unit 59290 'hive 160.0 160.0))
     #:race 'Zerg #:minerals 320 #:vespene 80 #:supply-used 42 #:supply-cap 110))
  (define inp-z-59br
    (struct-copy macro-step-input inp-z-59a [perception fp-z3b-breach18]))
  (define led-z-59br (make-resource-ledger inp-z-59br))
  (define plan-z-59br (plan-worker-and-expand! (make-macro-engine-state) led-z-59br inp-z-59br bf-def-59))
  (check-true (and (< (worker-expand-plan-worker-target plan-z-59br) 40)
                   (= (worker-expand-plan-zerg-worker-frac plan-z-59br) 0.0)
                   (not (for/or ([r (in-list (ledger-committed-requests led-z-59br))])
                          (eq? (ledger-request-id r) 'hatchery))))
              (format "w59-l4-1c: Active home-val-18>0 mineral-line breach preserves strict W*<40, Larva=0.0, & blocks expand (W*=~a frac=~a)"
                      (worker-expand-plan-worker-target plan-z-59br)
                      (worker-expand-plan-zerg-worker-frac plan-z-59br)))
  (define inp-z-59early (struct-copy macro-step-input inp-z-59a [frame 10752])) ; 8:00 < 10:00
  (define plan-z-59early
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-z-59early) inp-z-59early bf-def-59))
  (check-true (< (worker-expand-plan-worker-target plan-z-59early) 40)
              (format "w59-l4-1d: Pre-10:00 (8:00) defend-rush keeps strict outgunned W*<40 cap (W*=~a)"
                      (worker-expand-plan-worker-target plan-z-59early)))

  ;; (3a) W59-P1-5A (#5188717 / #5187320): vc Terran opens tvt-proxy-2rax-reaper, branches out
  ;;      on enemy-1base-double-gas?, then encounters missing-prod reactive TvX-ANTI-PROXY-BUNKER-TANK
  ;;      with unbreached home at 2:25 (3248f) -> hands off & commits Natural CC promptly!
  (define pb-tvt-prx (lookup-playbook-by-id 'tvt-proxy-2rax-reaper))
  (define st-vct-59 (make-macro-engine-state))
  (define fp-t-calm-78
    (build-frame-perception
     1748
     (list (mk-fp-unit 59301 'scv 30.0 32.0))
     (list (mk-fp-unit 59310 'command-center 32.0 32.0)
           (mk-fp-unit 59311 'barracks 92.0 92.0 #:build-progress 0.7))
     '()
     (list (mk-fp-unit 59380 'command-center 160.0 160.0)
           (mk-fp-unit 59381 'refinery 156.0 156.0)
           (mk-fp-unit 59382 'refinery 164.0 156.0))
     #:race 'Terran #:minerals 180 #:vespene 60 #:supply-used 18 #:supply-cap 23))
  (define owm-t-2gas
    (mk-owm-summary #:frame 1748 #:enemy-race 'Terran #:confirmed-bases 1 #:confirmed-geysers 2
                    #:est-workers 17 #:believed-army-sup 0 #:believed-army-val 0 #:prod-cnt 0))
  (void (step-macro-engine!
         st-vct-59
         (mk-step-input #:frame 1748 #:race 'Terran #:enemy-race 'Terran
                        #:minerals 180 #:gas 60 #:supply-used 18 #:supply-cap 23
                        #:mineral-harvesters 14 #:gas-harvesters 3
                        #:ready-bldgs (hasheq 'command-center 1 'supply-depot 1 'refinery 1)
                        #:total-bldgs (hasheq 'command-center 1 'supply-depot 1 'refinery 2 'barracks 2)
                        #:open-slots (hasheq 'worker 14 'townhall-any 1)
                        #:units (hasheq 'scv 17)
                        #:perception fp-t-calm-78 #:owm owm-t-2gas
                        #:override-playbook pb-tvt-prx)))
  (define fp-t-calm-145
    (build-frame-perception
     3248
     (list (mk-fp-unit 59301 'scv 30.0 32.0) (mk-fp-unit 59302 'marine 38.0 32.0))
     (list (mk-fp-unit 59310 'orbital-command 32.0 32.0)
           (mk-fp-unit 59311 'barracks 92.0 92.0)
           (mk-fp-unit 59312 'barracks 95.0 92.0)
           (mk-fp-unit 59313 'factory 38.0 36.0))
     '()
     (list (mk-fp-unit 59380 'orbital-command 160.0 160.0))
     #:race 'Terran #:minerals 420 #:vespene 100 #:supply-used 24 #:supply-cap 39))
  (define owm-t-missprod
    (mk-owm-summary #:frame 3248 #:enemy-race 'Terran #:confirmed-bases 1 #:confirmed-geysers 2
                    #:est-workers 20 #:believed-army-sup 4 #:believed-army-val 300 #:prod-cnt 0))
  (define out-vct-145
    (step-macro-engine!
     st-vct-59
     (mk-step-input #:frame 3248 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 420 #:gas 100 #:supply-used 24 #:supply-cap 39
                    #:mineral-harvesters 16 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 2 'refinery 2 'barracks 2 'factory 1 'bunker 1)
                    #:total-bldgs (hasheq 'orbital-command 1 'supply-depot 2 'refinery 2 'barracks 2 'factory 1 'bunker 1)
                    #:open-slots (hasheq 'worker 16 'townhall-any 1 'barracks 2 'factory 1)
                    #:units (hasheq 'scv 22 'marine 2)
                    #:perception fp-t-calm-145 #:owm owm-t-missprod
                    #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(52.0 . 32.0) 'rush-posterior 0.98))))
  (check-true (and (bo-front-result-handoff-active? (macro-step-output-bo-front out-vct-145))
                   (>= (macro-step-output-target-bases out-vct-145) 2)
                   (orders-have-sym? (macro-step-output-orders out-vct-145) 'command-center))
              (format "w59-l4-3a: Graduated vc Terran at 2:25 (unbreached) hands off & commits Natural CC promptly (ho=~a B*=~a orders=~a)"
                      (bo-front-result-handoff-active? (macro-step-output-bo-front out-vct-145))
                      (macro-step-output-target-bases out-vct-145)
                      (map macro-order-sym (macro-step-output-orders out-vct-145))))

  ;; (3b) Converse W48-OPEN-1 preservation: active tvt-proxy-2rax-reaper at 2:10 (2912f) with
  ;;      unbreached home and no enemy 2-gas stays cleanly in cheese-commit (B*=1, no premature CC)!
  (define st-vct-act (make-macro-engine-state))
  (define out-vct-act
    (step-macro-engine!
     st-vct-act
     (mk-step-input #:frame 2912 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 420 #:gas 100 #:supply-used 21 #:supply-cap 31
                    #:mineral-harvesters 13 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 2 'refinery 2 'barracks 2)
                    #:total-bldgs (hasheq 'orbital-command 1 'supply-depot 2 'refinery 2 'barracks 2)
                    #:open-slots (hasheq 'worker 13 'townhall-any 1 'barracks 2)
                    #:units (hasheq 'scv 19 'reaper 2)
                    #:override-playbook pb-tvt-prx)))
  (check-true (and (eq? (macro-step-output-posture out-vct-act) 'cheese-commit)
                   (= (macro-step-output-target-bases out-vct-act) 1))
              (format "w59-l4-3b: Active vc Terran proxy at 2:10 preserves W48-OPEN-1 cheese-commit (post=~a B*=~a)"
                      (macro-step-output-posture out-vct-act)
                      (macro-step-output-target-bases out-vct-act))))

;; =============================================================================
;; Wave 60 Lane 3: W60-P0-3A..C (TvZ NatCC Gate + TH Morph Dedup, Terran
;; Factory-vs-Barracks Balance & sav=factory Deadlock Fix, Zerg Pre-3rd Spore
;; Panic Pruner & Post-Collapse B* Clamp)
;; =============================================================================
(printf "[W60-L3] Verifying Wave 60 Lane 3 TvZ NatCC Gate, Terran Fac/Rax & sav=factory, Zerg 3rd/Spore & B* Clamp...\n")
(let ()
  ;; (1a-1b) W60-P0-3A (#5188631): TvZ opening during live OrbitalCommand morph (`tot` has both
  ;; command-center=1 and orbital-command=1 + fp order 1516) dedups total-bases=1, holds Natural
  ;; CC escrow ahead of [20 factory]/[21 barracks-techlab]/[23 refinery], commits CC at 410M, and
  ;; unlocks Factory + BarracksTechLab once total-bases=2!
  (define morphing-cc-60
    (hash-set (hash-set (mk-fp-unit 60101 'command-center 32.0 32.0) 'order-ability-id 1516)
              'orders (list (hasheq 'ability-id 1516))))
  (define fp-tvz-oc-60
    (build-frame-perception
     2688
     (list (mk-fp-unit 60102 'scv 32.0 32.0) (mk-fp-unit 60103 'reaper 80.0 80.0))
     (list morphing-cc-60 (mk-fp-unit 60104 'supply-depot 36.0 32.0)
           (mk-fp-unit 60105 'barracks 38.0 34.0) (mk-fp-unit 60106 'refinery 30.0 36.0))
     '() '() #:race 'Terran #:minerals 300 #:vespene 100 #:supply-used 20 #:supply-cap 23))
  (define inp-tvz-300
    (mk-step-input #:frame 2688 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 300 #:gas 100 #:supply-used 20 #:supply-cap 23
                   #:mineral-harvesters 15 #:gas-harvesters 3
                   #:ready-bldgs (hasheq 'command-center 1 'supply-depot 1 'barracks 1 'refinery 1)
                   #:total-bldgs (hasheq 'command-center 1 'orbital-command 1 'supply-depot 1 'barracks 1 'refinery 1)
                   #:open-slots (hasheq 'worker 15 'barracks-bare 1)
                   #:units (hasheq 'scv 19 'reaper 1)
                   #:produced-units (hasheq 'reaper 1)
                   #:perception fp-tvz-oc-60))
  (define-values (w-tvz-oc _sc-tvz-oc) (build-bo-eval-world-and-scouts (make-macro-engine-state) inp-tvz-300))
  (check-equal? (bo-eval-world-total-bases w-tvz-oc) 1
                "w60-l3-1a: Live OC morph with tot={cc:1, oc:1} dedups total-bases to 1 (never inflated to 2)")
  (define out-tvz-300 (step-macro-engine! (make-macro-engine-state) inp-tvz-300))
  (define ords-tvz-300 (macro-step-output-orders out-tvz-300))
  (check-true (and (reservations-have-sym? (macro-step-output-reservations out-tvz-300) 'command-center)
                   (not (orders-have-sym? ords-tvz-300 'factory))
                   (not (orders-have-sym? ords-tvz-300 'barracks-techlab))
                   (not (orders-have-sym? ords-tvz-300 'refinery)))
              (format "w60-l3-1b: TvZ at 20sup/300M during OC morph holds Natural CC escrow and blocks Factory/TechLab/Gas2 (ords=~a resv=~a)"
                      (map macro-order-sym ords-tvz-300) (macro-step-output-reservations out-tvz-300)))
  (define out-tvz-410
    (step-macro-engine! (make-macro-engine-state)
                        (struct-copy macro-step-input inp-tvz-300 [minerals 410] [supply-used 19])))
  (define out-tvz-2base
    (step-macro-engine!
     (make-macro-engine-state)
     (struct-copy macro-step-input inp-tvz-300
                  [minerals 250] [supply-used 21] [supply-cap 31]
                  [total-bldg-counts (hasheq 'command-center 2 'orbital-command 1 'supply-depot 1 'barracks 1 'refinery 1)])))
  (check-true (and (orders-have-sym? (macro-step-output-orders out-tvz-410) 'command-center)
                   (orders-have-sym? (macro-step-output-orders out-tvz-2base) 'factory))
              (format "w60-l3-1c: TvZ commits Natural CC at 410M and unlocks [20 factory] once Natural CC started (410=~a 2b=~a)"
                      (map macro-order-sym (macro-step-output-orders out-tvz-410))
                      (map macro-order-sym (macro-step-output-orders out-tvz-2base))))

  ;; (2a-2d) W60-P0-3B (#5187909 & #5188631): Bio-Tank TvZ caps Factories <= 2 until >= 5 Rax
  ;; (preserving TvT Tank parity), spills Factory #3+ to non-Main expansion pad, and breaks
  ;; sav=factory refusal/15s stall deadlocks cleanly!
  (define owm-60-z-armored
    (mk-owm-summary #:frame 11200 #:enemy-race 'Zerg #:confirmed-bases 4
                    #:believed-army-sup 46 #:believed-army-val 3000
                    #:known-units (hasheq 'roach 10 'hydralisk 8 'lurker 4)))
  (define inp-60-4rax
    (mk-step-input #:frame 11200 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 450 #:gas 250 #:supply-used 100 #:supply-cap 130
                   #:mineral-harvesters 36 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 10 'refinery 4
                                         'barracks 4 'barracks-techlab 2 'barracks-reactor 2
                                         'factory 2 'factory-techlab 2 'starport 1 'starport-reactor 1)
                   #:open-slots (hasheq 'worker 36 'townhall-any 3 'factory-techlab 0)
                   #:units (hasheq 'scv 48 'marine 24 'marauder 6 'siege-tank 4 'medivac 4)
                   #:owm owm-60-z-armored))
  (define ldg-60-4rax (make-resource-ledger inp-60-4rax))
  (run-infra-scaler! ldg-60-4rax inp-60-4rax #f (worker-expand-plan 'macro-expand 60 4 24.0 44.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.45 'marauder 0.15 'siege-tank 0.30 'medivac 0.10))
  (check-true (and (not (ormap (lambda (r) (eq? (ledger-request-id r) 'factory)) (ledger-committed-requests ldg-60-4rax)))
                   (not (ormap (lambda (rv) (eq? (ledger-request-id (ledger-reservation-req rv)) 'factory)) (resource-ledger-reservations ldg-60-4rax)))
                   (ormap (lambda (r) (eq? (ledger-request-id r) 'barracks)) (ledger-committed-requests ldg-60-4rax)))
              "w60-l3-2a: 3-base TvZ Bio-Tank with 4 Barracks caps Factories <= 2 and adds Barracks #5 first (#5187909)")
  (define owm-60-tvt-tanks
    (mk-owm-summary #:frame 11200 #:enemy-race 'Terran #:confirmed-bases 3
                    #:believed-army-sup 42 #:believed-army-val 3000
                    #:known-units (hasheq 'siege-tank 6 'marine 24)))
  (define inp-60-tvt (struct-copy macro-step-input inp-60-4rax [enemy-race 'Terran] [owm owm-60-tvt-tanks]))
  (define ldg-60-tvt (make-resource-ledger inp-60-tvt))
  (run-infra-scaler! ldg-60-tvt inp-60-tvt #f (worker-expand-plan 'macro-expand 60 3 24.0 40.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.40 'siege-tank 0.40 'viking-fighter 0.20))
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'factory)) (ledger-committed-requests ldg-60-tvt))
              "w60-l3-2b: TvT Tank parity (W58-P1-4C) remains exempt from TvZ/TvP Bio-Tank Factory cap")
  (define anc-60-spill (hasheq 'main '(32.0 . 32.0) 'natural '(56.0 . 32.0) 'third '(80.0 . 40.0)))
  (define inp-60-4b-fac3
    (mk-step-input #:frame 14000 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 450 #:gas 260 #:supply-used 120 #:supply-cap 154
                   #:mineral-harvesters 40 #:gas-harvesters 15
                   #:ready-bldgs (hasheq 'orbital-command 4 'supply-depot 12 'refinery 5
                                         'barracks 5 'barracks-techlab 2 'barracks-reactor 3
                                         'factory 2 'factory-techlab 2 'starport 1 'starport-reactor 1)
                   #:open-slots (hasheq 'worker 40 'townhall-any 4 'factory-techlab 0)
                   #:units (hasheq 'scv 55 'marine 34 'marauder 8 'siege-tank 5 'medivac 4)
                   #:anchors-xy anc-60-spill #:owm (mk-owm-summary #:frame 14000 #:enemy-race 'Zerg #:confirmed-bases 4)))
  (define ldg-60-fac3 (make-resource-ledger inp-60-4b-fac3))
  (run-infra-scaler! ldg-60-fac3 inp-60-4b-fac3 #f (worker-expand-plan 'macro-expand 68 4 20.0 54.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.50 'marauder 0.15 'siege-tank 0.20 'medivac 0.15))
  (define fac3-req (findf (lambda (r) (eq? (ledger-request-id r) 'factory)) (ledger-committed-requests ldg-60-fac3)))
  (check-true (and fac3-req (pair? (ledger-request-hint-xy fac3-req))
                   (not (equal? (ledger-request-hint-xy fac3-req) '(32.0 . 32.0))))
              (format "w60-l3-2c: 4-base Bio-Tank with >= 5 Rax scales 3rd Factory with non-Main spillover hint-xy (~a)"
                      (and fac3-req (ledger-request-hint-xy fac3-req))))
  ;; (2d) sav=factory deadlock break: refused Factory skips T1-core escrow, and >= 15s continuous
  ;; stall at unchanged have-tot releases blocking sav=factory while still committing once funded!
  (define owm-60-stall
    (mk-owm-summary #:frame 12000 #:enemy-race 'Zerg #:confirmed-bases 4
                    #:believed-army-sup 46 #:believed-army-val 3000
                    #:known-units (hasheq 'roach 10 'hydralisk 8 'lurker 4)))
  (define inp-60-stall0
    (mk-step-input #:frame 12000 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 80 #:gas 60 #:supply-used 105 #:supply-cap 130
                   #:mineral-harvesters 36 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 10 'refinery 4
                                         'barracks 5 'barracks-techlab 2 'barracks-reactor 3
                                         'factory 2 'factory-techlab 2 'starport 1 'starport-reactor 1)
                   #:open-slots (hasheq 'worker 36 'townhall-any 3 'factory-techlab 0)
                   #:units (hasheq 'scv 48 'marine 30 'siege-tank 4 'medivac 4)
                   #:anchors-xy anc-60-spill #:owm owm-60-stall))
  (define ldg-60-ref (make-resource-ledger (struct-copy macro-step-input inp-60-stall0
                                                        [physical-refusals (hasheq 'factory 12200)])))
  (run-infra-scaler! ldg-60-ref (struct-copy macro-step-input inp-60-stall0 [physical-refusals (hasheq 'factory 12200)])
                     #f (worker-expand-plan 'macro-expand 60 4 24.0 48.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.45 'marauder 0.15 'siege-tank 0.30 'medivac 0.10))
  (define ldg-60-s1 (make-resource-ledger inp-60-stall0))
  (run-infra-scaler! ldg-60-s1 inp-60-stall0 #f (worker-expand-plan 'macro-expand 60 4 24.0 48.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.45 'marauder 0.15 'siege-tank 0.30 'medivac 0.10))
  (define inp-60-s2 (struct-copy macro-step-input inp-60-stall0 [frame 12360]))
  (define ldg-60-s2 (make-resource-ledger inp-60-s2))
  (run-infra-scaler! ldg-60-s2 inp-60-s2 #f (worker-expand-plan 'macro-expand 60 4 24.0 48.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.45 'marauder 0.15 'siege-tank 0.30 'medivac 0.10))
  (check-true (and (not (ormap (lambda (rv) (eq? (ledger-request-id (ledger-reservation-req rv)) 'factory))
                               (resource-ledger-reservations ldg-60-ref)))
                   (ormap (lambda (rv) (eq? (ledger-request-id (ledger-reservation-req rv)) 'factory))
                          (resource-ledger-reservations ldg-60-s1))
                   (not (ormap (lambda (rv) (eq? (ledger-request-id (ledger-reservation-req rv)) 'factory))
                               (resource-ledger-reservations ldg-60-s2))))
              "w60-l3-2d: sav=factory skips escrow under physical refusal and breaks deadlock after 15s stall (#5188631)")

  ;; (3a-3b) W60-P0-3C (#5188705): Zerg on 2 Hatcheries during Lair morph (`tot={hatchery:2, lair:1}`)
  ;; dedups t-bases=2, holds 3rd Hatchery escrow ahead of SporeCrawler panic when 0 air raiders are
  ;; near home, and converse guard preserves SporeCrawler when an active Oracle raids home!
  (define morphing-hatch-60
    (hash-set (hash-set (mk-fp-unit 60301 'hatchery 32.0 32.0) 'order-ability-id 1216)
              'orders (list (hasheq 'ability-id 1216))))
  (define fp-z-lair-calm
    (build-frame-perception
     5600 (list (mk-fp-unit 60302 'drone 32.0 32.0) (mk-fp-unit 60303 'queen 36.0 32.0))
     (list morphing-hatch-60 (mk-fp-unit 60304 'hatchery 54.0 32.0)
           (mk-fp-unit 60305 'spawning-pool 28.0 34.0))
     '() '() #:race 'Zerg #:minerals 160 #:vespene 80 #:supply-used 46 #:supply-cap 58))
  (define owm-z-sg-far
    (mk-owm-summary #:frame 5600 #:enemy-race 'Protoss #:confirmed-bases 2
                    #:believed-army-sup 10 #:believed-army-val 700
                    #:known-bldgs (hasheq 'stargate 1)))
  (define st-z-3rd (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-z-3rd #t)
  (define inp-z-lair-3rd
    (mk-step-input #:frame 5600 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 160 #:gas 80 #:supply-used 46 #:supply-cap 58 #:larva-count 2
                   #:mineral-harvesters 26 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2 'roach-warren 1)
                   #:total-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'extractor 2 'roach-warren 1)
                   #:units (hasheq 'drone 32 'queen 3 'zergling 8 'roach 4 'overlord 7)
                   #:perception fp-z-lair-calm #:owm owm-z-sg-far))
  (define out-z-lair-3rd (step-macro-engine! st-z-3rd inp-z-lair-3rd))
  (check-true (and (>= (macro-step-output-target-bases out-z-lair-3rd) 3)
                   (reservations-have-sym? (macro-step-output-reservations out-z-lair-3rd) 'hatchery)
                   (not (reservations-have-sym? (macro-step-output-reservations out-z-lair-3rd) 'spore-crawler))
                   (not (orders-have-sym? (macro-step-output-orders out-z-lair-3rd) 'spore-crawler)))
              (format "w60-l3-3a: 2-Hatch Zerg during Lair morph dedups t-bases=2, reserves 3rd Hatchery, and blocks Spore panic (#5188705 B*=~a ords=~a resv=~a)"
                      (macro-step-output-target-bases out-z-lair-3rd)
                      (map macro-order-sym (macro-step-output-orders out-z-lair-3rd))
                      (macro-step-output-reservations out-z-lair-3rd)))
  ;; Converse: active Oracle raid within 28t of Main Hatchery preserves SporeCrawler!
  (define fp-z-oracle-raid
    (build-frame-perception
     5600 (list (mk-fp-unit 60312 'drone 32.0 32.0))
     (list (mk-fp-unit 60311 'hatchery 32.0 32.0) (mk-fp-unit 60314 'hatchery 54.0 32.0)
           (mk-fp-unit 60315 'spawning-pool 28.0 34.0))
     (list (mk-fp-unit 60399 'oracle 36.0 34.0 #:hp 100.0 #:max-hp 100.0))
     '() #:race 'Zerg #:minerals 160 #:vespene 80 #:supply-used 46 #:supply-cap 58))
  (define ldg-z-raid (make-resource-ledger (struct-copy macro-step-input inp-z-lair-3rd [perception fp-z-oracle-raid])))
  (ledger-try-commit! ldg-z-raid (ledger-request 'spore-crawler 'counter 'T0-survival 'build 75 0 0 'worker 0.0 1 #f 'test-raid-spore))
  (run-infra-scaler! ldg-z-raid (struct-copy macro-step-input inp-z-lair-3rd [perception fp-z-oracle-raid])
                     #f (worker-expand-plan 'macro-expand 44 3 14.0 12.0 1.0 #t 0.0 #f) (hasheq 'roach 0.60 'zergling 0.40))
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'spore-crawler)) (ledger-committed-requests ldg-z-raid))
              "w60-l3-3b: Converse active Oracle raid within 28t of Main Hatchery preserves SporeCrawler")

  ;; (3c-3d) W60-P0-3C (#5188432): 12:30 ZvZ collapse (22 Drones, 3 live Hatcheries, >= 12 patches,
  ;; active home deficit / defend-rush) clamps B* <= 3 with zero Hatchery commit/escrow, while
  ;; converse W59-P1-4B (< 12 patches & home-val-18 == 0.0) still commits replacement Hatchery!
  (define st-z-col (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-z-col #t)
  (define fp-z-col
    (build-frame-perception
     16800
     (list (mk-fp-unit 60401 'drone 32.0 32.0))
     (list (mk-fp-unit 60402 'lair 32.0 32.0) (mk-fp-unit 60403 'hatchery 56.0 32.0)
           (mk-fp-unit 60404 'hatchery 80.0 32.0) (mk-fp-unit 60405 'spawning-pool 28.0 36.0))
     (list (mk-fp-unit 60491 'roach 68.0 32.0 #:hp 145.0 #:max-hp 145.0)
           (mk-fp-unit 60492 'roach 69.0 32.0 #:hp 145.0 #:max-hp 145.0)
           (mk-fp-unit 60493 'roach 70.0 32.0 #:hp 145.0 #:max-hp 145.0)
           (mk-fp-unit 60494 'roach 71.0 32.0 #:hp 145.0 #:max-hp 145.0))
     '() #:race 'Zerg #:minerals 340 #:vespene 140 #:supply-used 30 #:supply-cap 66))
  (define owm-z-col
    (mk-owm-summary #:frame 16800 #:enemy-race 'Zerg #:confirmed-bases 5 #:est-workers 52
                    #:believed-army-sup 42 #:believed-army-val 2800 #:imminent-sup 38.5
                    #:known-units (hasheq 'roach 16 'ravager 4)))
  (define patches-24-ok
    (append (for/list ([i (in-range 8)]) (hasheq 'x (+ 26.0 i) 'y 28.0 'mineral-contents 900))
            (for/list ([i (in-range 8)]) (hasheq 'x (+ 50.0 i) 'y 28.0 'mineral-contents 1100))
            (for/list ([i (in-range 8)]) (hasheq 'x (+ 74.0 i) 'y 28.0 'mineral-contents 1400))))
  (define out-z-col
    (step-macro-engine!
     st-z-col
     (mk-step-input #:frame 16800 #:race 'Zerg #:enemy-race 'Zerg
                    #:minerals 340 #:gas 140 #:supply-used 30 #:supply-cap 66 #:larva-count 4
                    #:mineral-harvesters 18 #:gas-harvesters 4
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 3)
                    #:units (hasheq 'drone 22 'queen 2 'overlord 6)
                    #:perception fp-z-col #:owm owm-z-col
                    #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(56.0 . 32.0) 'third '(80.0 . 32.0)
                                         'mineral-patches patches-24-ok 'live-mining-bases 3))))
  (check-true (and (<= (macro-step-output-target-bases out-z-col) 3)
                   (not (orders-have-sym? (macro-step-output-orders out-z-col) 'hatchery))
                   (not (reservations-have-sym? (macro-step-output-reservations out-z-col) 'hatchery)))
              (format "w60-l3-3c: Post-collapse 12:30 ZvZ (22 Drones, 3 live bases, defend-rush) clamps B*<=3 & holds Hatchery (#5188432 B*=~a ords=~a resv=~a)"
                      (macro-step-output-target-bases out-z-col)
                      (map macro-order-sym (macro-step-output-orders out-z-col))
                      (macro-step-output-reservations out-z-col)))
  ;; Converse: W59-P1-4B mined-out emergency expand (< 12 patches, home-val-18 == 0.0) stays preserved!
  (define fp-z-mined
    (build-frame-perception
     16800 (list (mk-fp-unit 60451 'drone 32.0 32.0))
     (list (mk-fp-unit 60452 'lair 32.0 32.0) (mk-fp-unit 60453 'hatchery 56.0 32.0))
     '() '() #:race 'Zerg #:minerals 340 #:vespene 140 #:supply-used 28 #:supply-cap 52))
  (define st-z-mined (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-z-mined #t)
  (define out-z-mined
    (step-macro-engine!
     st-z-mined
     (mk-step-input #:frame 16800 #:race 'Zerg #:enemy-race 'Zerg
                    #:minerals 340 #:gas 140 #:supply-used 28 #:supply-cap 52 #:larva-count 4
                    #:mineral-harvesters 16 #:gas-harvesters 4
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 1 'spawning-pool 1 'roach-warren 1 'extractor 2)
                    #:units (hasheq 'drone 20 'queen 2 'overlord 5)
                    #:perception fp-z-mined #:owm owm-z-col
                    #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(56.0 . 32.0) 'third '(80.0 . 32.0)
                                         'mineral-patches (for/list ([i (in-range 6)]) (hasheq 'x (+ 50.0 i) 'y 28.0 'mineral-contents 400))
                                         'live-mining-bases 1))))
  (check-true (orders-have-sym? (macro-step-output-orders out-z-mined) 'hatchery)
              "w60-l3-3d: Converse W59-P1-4B mined-out emergency expand (< 12 patches, home-val-18 == 0) still commits Hatchery"))

;; =============================================================================
;; Wave 61 Lane 1: W61-P0-1A..D (vc Proxy-Cheese & Post-Bailout Integrity)
;; =============================================================================
(printf "[W61-L1] Verifying Wave 61 Lane 1 vc Proxy-Cheese & Post-Bailout Integrity (W61-P0-1A..D)...\n")
(let ()
  ;; (1a-1c) W61-P0-1A (#5188423): tvz-proxy-2rax-bunker forward Bunker, 2-proxy Rax cap, & undefended home breach bailout
  (define pb-tvz-2rax (lookup-playbook-by-id 'tvz-proxy-2rax-bunker))
  (define anchors-5188423
    (hasheq 'main '(72.0 . 171.0) 'natural '(95.0 . 160.0)
            'proxy '(145.0 . 108.0) 'enemy-natural '(149.0 . 74.0) 'enemy-main '(175.0 . 76.0)))
  (define (start-raid bank used #:bunker? [started? #f] #:ready? [ready? #t] #:bases [bases 1])
    (define ready (hasheq 'command-center bases 'supply-depot 1 'barracks (if ready? 1 0)))
    (define total (hasheq 'command-center bases 'supply-depot 2 'barracks 2 'bunker (if started? 1 0)))
    (define fp
      (build-frame-perception
       2016
       (list (mk-fp-unit 61101 'scv 145.0 109.0) (mk-fp-unit 61102 'scv 142.0 100.0))
       (append (list (mk-fp-unit 61110 'command-center 72.0 171.0)
                     (mk-fp-unit 61111 'supply-depot 85.0 166.0)
                     (mk-fp-unit 61112 'barracks 145.0 108.0 #:build-progress (if ready? 1.0 0.9))
                     (mk-fp-unit 61113 'barracks 142.0 99.0 #:build-progress 0.7)
                     (mk-fp-unit 61114 'supply-depot 85.0 163.0 #:build-progress 0.6))
               (if (= bases 2) (list (mk-fp-unit 61116 'command-center 95.0 160.0)) '())
               (if started? (list (mk-fp-unit 61115 'bunker 148.0 82.0 #:build-progress 0.1)) '()))
       '() (list (mk-fp-unit 61180 'hatchery 175.0 76.0)
                 (mk-fp-unit 61181 'hatchery 149.0 74.0 #:build-progress 0.8))
       #:race 'Terran #:minerals bank #:vespene 0 #:supply-used used #:supply-cap 23))
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-step-input #:frame 2016 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals bank #:gas 0 #:supply-used used #:supply-cap 23
                    #:mineral-harvesters 15 #:gas-harvesters 0
                    #:ready-bldgs ready #:total-bldgs total
                    #:open-slots (hasheq 'worker 15 'townhall-any bases 'townhall-bare bases
                                         'barracks (if (and ready? (= used 17)) 1 0))
                    #:units (hasheq 'scv 17 'marine (- used 17))
                    #:perception fp #:anchors-xy anchors-5188423
                    #:override-playbook pb-tvz-2rax)))
  (define (symbols out) (map macro-order-sym (macro-step-output-orders out)))
  (define (savings out)
    (for/list ([rv (in-list (macro-step-output-reservations out))])
      (ledger-request-id (ledger-reservation-req rv))))
  ;; Dispatch the freed builder while the first Marine trains. The
  ;; Command Center can morph at the same time if the bank covers both.
  (define raid (start-raid 200 17))
  (check-equal? (symbols raid) '(marine bunker))
  (check-equal? (macro-order-placement-directive (cadr (macro-step-output-orders raid))) 'proxy)
  (check-equal? (savings raid) '(orbital-command))
  (check-equal? (symbols (start-raid 150 17)) '(marine bunker))
  (check-equal? (symbols (start-raid 300 17)) '(marine bunker orbital-command))
  (check-equal? (symbols (start-raid 200 17 #:bunker? #t)) '(marine orbital-command))
  (check-false (memq 'bunker (symbols (start-raid 300 17 #:ready? #f))))
  (define waiting (start-raid 149 17))
  (check-equal? (symbols waiting) '(marine))
  (check-equal? (savings waiting) '(bunker orbital-command))
  ;; Saving for the first morph must still leave a second bare CC eligible.
  (check-equal? (savings (start-raid 200 17 #:bases 2)) '(orbital-command orbital-command))
  (check-equal? (symbols (start-raid 450 17 #:bases 2)) '(marine bunker orbital-command orbital-command))
  (define fp-tvz-bunker
    (build-frame-perception
     2550
     (list (mk-fp-unit 61101 'scv 70.0 171.0) (mk-fp-unit 61102 'marine 144.0 110.0))
     (list (mk-fp-unit 61110 'orbital-command 72.0 171.0)
           (mk-fp-unit 61111 'supply-depot 85.0 166.0)
           (mk-fp-unit 61112 'barracks 145.0 108.0)
           (mk-fp-unit 61113 'barracks 142.0 99.0))
     '()
     (list (mk-fp-unit 61180 'hatchery 175.0 76.0) (mk-fp-unit 61181 'hatchery 149.0 74.0))
     #:race 'Terran #:minerals 160 #:vespene 0 #:supply-used 18 #:supply-cap 23))
  (define st-tvz-1a (make-macro-engine-state))
  (define out-tvz-bk
    (step-macro-engine!
     st-tvz-1a
     (mk-step-input #:frame 2550 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 160 #:gas 0 #:supply-used 18 #:supply-cap 23
                    #:mineral-harvesters 17 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 2 'barracks 2)
                    #:total-bldgs (hasheq 'orbital-command 1 'supply-depot 2 'barracks 2)
                    #:open-slots (hasheq 'worker 15 'townhall-any 1 'barracks 0)
                    #:units (hasheq 'scv 17 'marine 4)
                    #:produced-units (hasheq 'marine 4)
                    #:perception fp-tvz-bunker #:anchors-xy anchors-5188423
                    #:override-playbook pb-tvz-2rax)))
  (define bk-ord (findf (lambda (o) (eq? (macro-order-sym o) 'bunker)) (macro-step-output-orders out-tvz-bk)))
  (define bk-hint (and bk-ord (macro-order-hint-xy bk-ord)))
  (check-true (and bk-ord
                   (eq? (macro-order-placement-directive bk-ord) 'proxy)
                   (pair? bk-hint)
                   (> (sqrt (+ (sqr (- (car bk-hint) 72.0)) (sqr (- (cdr bk-hint) 171.0)))) 28.0))
              (format "w61-l1-1a: tvz-proxy-2rax-bunker places Bunker forward at proxy/enemy-nat, never behind Main CC (ord=~a)" bk-ord))
  ;; (1b) 2 proxy Barracks + 0 home Barracks caps proxy Barracks at 2: directives-by-sym redirects any Barracks to 'main
  (define ldg-1b (make-resource-ledger
                  (mk-step-input #:frame 3400 #:race 'Terran #:enemy-race 'Zerg #:minerals 300 #:gas 0
                                 #:supply-used 22 #:supply-cap 31 #:mineral-harvesters 17
                                 #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 2 'barracks 2 'bunker 1)
                                 #:total-bldgs (hasheq 'orbital-command 1 'supply-depot 2 'barracks 2 'bunker 1)
                                 #:units (hasheq 'scv 17 'marine 6) #:perception fp-tvz-bunker
                                 #:anchors-xy anchors-5188423 #:override-playbook pb-tvz-2rax)))
  (define inp-1b (mk-step-input #:frame 3400 #:race 'Terran #:enemy-race 'Zerg #:minerals 300 #:gas 0
                                #:supply-used 22 #:supply-cap 31 #:mineral-harvesters 17
                                #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 2 'barracks 2 'bunker 1)
                                #:total-bldgs (hasheq 'orbital-command 1 'supply-depot 2 'barracks 2 'bunker 1)
                                #:units (hasheq 'scv 17 'marine 6) #:perception fp-tvz-bunker
                                #:anchors-xy anchors-5188423 #:override-playbook pb-tvz-2rax))
  (define-values (w-1b sc-1b) (build-bo-eval-world-and-scouts st-tvz-1a inp-1b))
  (define bo-out-1b (run-bo-executor! st-tvz-1a ldg-1b inp-1b w-1b sc-1b))
  (define rax-dir-1b (hash-ref (bo-exec-outcome-directives-by-sym bo-out-1b) 'barracks #f))
  (check-true (and rax-dir-1b (eq? (bo-step-directives-placement rax-dir-1b) 'main))
              (format "w61-l1-1b: With 2 proxy Barracks & 0 home Barracks, bo-executor redirects Barracks to 'main (dir=~a)" rax-dir-1b))
  ;; (1c) Undefended home breach (4 enemy Zerglings at Main while Marines are at proxy) bails out to defend-rush + home Barracks
  (define fp-tvz-breach
    (build-frame-perception
     3360
     (list (mk-fp-unit 61101 'scv 70.0 171.0) (mk-fp-unit 61102 'marine 144.0 110.0))
     (list (mk-fp-unit 61110 'orbital-command 72.0 171.0)
           (mk-fp-unit 61111 'supply-depot 85.0 166.0)
           (mk-fp-unit 61112 'barracks 145.0 108.0)
           (mk-fp-unit 61113 'barracks 142.0 99.0))
     (for/list ([i (in-range 4)]) (mk-fp-unit (+ 61190 i) 'zergling (+ 76.0 (* 0.5 i)) 169.0))
     (list (mk-fp-unit 61180 'hatchery 175.0 76.0) (mk-fp-unit 61181 'hatchery 149.0 74.0))
     #:race 'Terran #:minerals 280 #:vespene 0 #:supply-used 21 #:supply-cap 23))
  (define st-tvz-br (make-macro-engine-state))
  (define out-tvz-br
    (step-macro-engine!
     st-tvz-br
     (mk-step-input #:frame 3360 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 280 #:gas 0 #:supply-used 21 #:supply-cap 23
                    #:mineral-harvesters 17 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 1 'barracks 2)
                    #:total-bldgs (hasheq 'orbital-command 1 'supply-depot 1 'barracks 2)
                    #:open-slots (hasheq 'worker 15 'townhall-any 1 'barracks 0)
                    #:units (hasheq 'scv 17 'marine 4)
                    #:produced-units (hasheq 'marine 4)
                    #:perception fp-tvz-breach #:anchors-xy anchors-5188423
                    #:override-playbook pb-tvz-2rax)))
  (define home-rax-ord (findf (lambda (o) (eq? (macro-order-sym o) 'barracks)) (macro-step-output-orders out-tvz-br)))
  (check-true (and (eq? (macro-step-output-posture out-tvz-br) 'defend-rush)
                   home-rax-ord
                   (eq? (macro-order-placement-directive home-rax-ord) 'main))
              (format "w61-l1-1c: Zergling home breach with 0 home defenders bails to defend-rush & builds 'main Barracks (post=~a ords=~a)"
                      (macro-step-output-posture out-tvz-br) (map macro-order-sym (macro-step-output-orders out-tvz-br))))

  ;; (2a-2b) W61-P0-1B (#5187703): tvt-proxy-2rax-reaper gates Refinery #2 on @started:barracks & falls back proxy Rax at >=336f
  (define pb-tvt-reap (lookup-playbook-by-id 'tvt-proxy-2rax-reaper))
  (define st-tvt-1b (make-macro-engine-state))
  (define anchors-tvt-1b (hasheq 'main '(124.0 . 159.0) 'natural '(95.0 . 157.0) 'proxy '(124.0 . 95.0)))
  (define out-tvt-noref2
    (step-macro-engine!
     st-tvt-1b
     (mk-step-input #:frame 900 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 110 #:gas 20 #:supply-used 16 #:supply-cap 23
                    #:mineral-harvesters 13 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'command-center 1 'supply-depot 1 'refinery 1)
                    #:total-bldgs (hasheq 'command-center 1 'supply-depot 1 'refinery 1)
                    #:open-slots (hasheq 'worker 13 'townhall-any 1)
                    #:units (hasheq 'scv 16) #:anchors-xy anchors-tvt-1b
                    #:override-playbook pb-tvt-reap)))
  (check-true (and (not (orders-have-sym? (macro-step-output-orders out-tvt-noref2) 'refinery))
                   (reservations-have-sym? (macro-step-output-reservations out-tvt-noref2) 'barracks))
              (format "w61-l1-2a: tvt-proxy-2rax-reaper NEVER builds Refinery #2 before Barracks #1 starts (ords=~a resv=~a)"
                      (map macro-order-sym (macro-step-output-orders out-tvt-noref2))
                      (map (lambda (r) (ledger-request-id (ledger-reservation-req r))) (macro-step-output-reservations out-tvt-noref2))))
  ;; Proxy Barracks placement stall >= 15.0s (336f) falls back from 'proxy to 'main
  (define st-tvt-stall (make-macro-engine-state))
  (define (mk-tvt-rax-inp f)
    (mk-step-input #:frame f #:race 'Terran #:enemy-race 'Terran
                   #:minerals 180 #:gas 20 #:supply-used 16 #:supply-cap 23
                   #:mineral-harvesters 13 #:gas-harvesters 3
                   #:ready-bldgs (hasheq 'command-center 1 'supply-depot 1 'refinery 1)
                   #:total-bldgs (hasheq 'command-center 1 'supply-depot 1 'refinery 1)
                   #:open-slots (hasheq 'worker 13 'townhall-any 1)
                   #:units (hasheq 'scv 16) #:anchors-xy anchors-tvt-1b
                   #:override-playbook pb-tvt-reap))
  (define out-rax-t0 (step-macro-engine! st-tvt-stall (mk-tvt-rax-inp 900)))
  (define rax-ord-t0 (findf (lambda (o) (eq? (macro-order-sym o) 'barracks)) (macro-step-output-orders out-rax-t0)))
  (void (step-macro-engine! st-tvt-stall (mk-tvt-rax-inp 1080)))
  (define out-rax-t15 (step-macro-engine! st-tvt-stall (mk-tvt-rax-inp 1240)))
  (define rax-ord-t15 (findf (lambda (o) (eq? (macro-order-sym o) 'barracks)) (macro-step-output-orders out-rax-t15)))
  (check-true (and rax-ord-t0 (eq? (macro-order-placement-directive rax-ord-t0) 'proxy)
                   rax-ord-t15 (eq? (macro-order-placement-directive rax-ord-t15) 'main))
              (format "w61-l1-2b: Proxy Barracks places at 'proxy initially then falls back to 'main after >=336f stall (t0=~a t15=~a)"
                      (and rax-ord-t0 (macro-order-placement-directive rax-ord-t0))
                      (and rax-ord-t15 (macro-order-placement-directive rax-ord-t15))))

  ;; (3a-3b) W61-P0-1C (#5188730): pvt-proxy-stargate-voidray builds CyberneticsCore strictly ahead of 2nd Assimilator & proxy Pylon
  (define pb-pvt-sg (lookup-playbook-by-id 'pvt-proxy-stargate-voidray))
  (define anchors-pvt-sg (hasheq 'main '(175.0 . 76.0) 'natural '(149.0 . 74.0) 'proxy '(105.0 . 142.0)))
  (define fp-pvt-gw-rdy
    (build-frame-perception
     1700 (list (mk-fp-unit 61301 'probe 172.0 76.0))
     (list (mk-fp-unit 61310 'nexus 175.0 76.0) (mk-fp-unit 61311 'pylon 172.0 86.0)
           (mk-fp-unit 61312 'gateway 172.0 91.0) (mk-fp-unit 61313 'assimilator 182.0 79.0))
     '() '() #:race 'Protoss #:minerals 165 #:vespene 40 #:supply-used 19 #:supply-cap 23))
  (define st-pvt-1c (make-macro-engine-state))
  (define out-pvt-cyber
    (step-macro-engine!
     st-pvt-1c
     (mk-step-input #:frame 1700 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 165 #:gas 40 #:supply-used 19 #:supply-cap 23
                    #:mineral-harvesters 16 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 1 'gateway 1 'assimilator 1)
                    #:total-bldgs (hasheq 'nexus 1 'pylon 1 'gateway 1 'assimilator 1)
                    #:open-slots (hasheq 'worker 16 'townhall-any 1 'gateway 1)
                    #:units (hasheq 'probe 19) #:perception fp-pvt-gw-rdy
                    #:anchors-xy anchors-pvt-sg #:override-playbook pb-pvt-sg)))
  (check-true (and (orders-have-sym? (macro-step-output-orders out-pvt-cyber) 'cybernetics-core)
                   (not (orders-have-sym? (macro-step-output-orders out-pvt-cyber) 'assimilator))
                   (not (orders-have-sym? (macro-step-output-orders out-pvt-cyber) 'pylon)))
              (format "w61-l1-3a: pvt-proxy-stargate-voidray commits CyberneticsCore ahead of 2nd Assimilator & proxy Pylon (ords=~a)"
                      (map macro-order-sym (macro-step-output-orders out-pvt-cyber))))
  (define out-pvt-postcyber
    (step-macro-engine!
     st-pvt-1c
     (mk-step-input #:frame 1800 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 200 #:gas 60 #:supply-used 19 #:supply-cap 23
                    #:mineral-harvesters 16 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 1 'gateway 1 'assimilator 1)
                    #:total-bldgs (hasheq 'nexus 1 'pylon 1 'gateway 1 'assimilator 1 'cybernetics-core 1)
                    #:open-slots (hasheq 'worker 16 'townhall-any 1 'gateway 1)
                    #:units (hasheq 'probe 19) #:perception fp-pvt-gw-rdy
                    #:anchors-xy anchors-pvt-sg #:override-playbook pb-pvt-sg)))
  (check-true (and (orders-have-sym? (macro-step-output-orders out-pvt-postcyber) 'assimilator)
                   (orders-have-sym? (macro-step-output-orders out-pvt-postcyber) 'pylon))
              (format "w61-l1-3b: Once CyberneticsCore starts, 2nd Assimilator & proxy Pylon immediately unlock (ords=~a)"
                      (map macro-order-sym (macro-step-output-orders out-pvt-postcyber))))

  ;; (4a) W61-P0-1D (#5188723): vc Terran post-bailout Natural CC takes strict 'T0-survival escrow ahead of barracks-reactor
  (define st-vct-1d (make-macro-engine-state))
  (set-macro-engine-state-bo-branched-reason! st-vct-1d 'cheese-deflected-followup)
  (set-macro-engine-state-bo-handoff-active?! st-vct-1d #t)
  (define fp-vct-1d
    (build-frame-perception
     4480 (list (mk-fp-unit 61401 'scv 36.0 141.0) (mk-fp-unit 61402 'marauder 95.0 80.0))
     (list (mk-fp-unit 61410 'orbital-command 38.0 141.0)
           (mk-fp-unit 61411 'barracks 94.0 81.0)
           (mk-fp-unit 61412 'barracks 101.0 74.0)
           (mk-fp-unit 61413 'barracks 94.0 76.0))
     '() (list (mk-fp-unit 61480 'nexus 141.0 38.0) (mk-fp-unit 61481 'nexus 117.0 28.0))
     #:race 'Terran #:minerals 60 #:vespene 150 #:supply-used 25 #:supply-cap 39))
  (define inp-vct-1d
    (mk-step-input #:frame 4480 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 60 #:gas 150 #:supply-used 25 #:supply-cap 39
                   #:mineral-harvesters 13 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 3 'refinery 2 'barracks 3 'barracks-techlab 2)
                   #:total-bldgs (hasheq 'orbital-command 1 'supply-depot 3 'refinery 2 'barracks 3 'barracks-techlab 2)
                   #:open-slots (hasheq 'worker 13 'townhall-any 1 'barracks-bare 1 'barracks-naked 1 'barracks-techlab 2)
                   #:units (hasheq 'scv 19 'marauder 2 'marine 2)
                   #:perception fp-vct-1d
                   #:anchors-xy (hasheq 'main '(38.0 . 141.0) 'natural '(60.0 . 135.0))))
  (define ldg-vct-1d (make-resource-ledger inp-vct-1d))
  ;; Seed competing 'T1-core barracks-reactor reservation ahead of Stage 3 to prove eviction + T0-survival CC escrow!
  (ledger-reserve! ldg-vct-1d (ledger-request 'barracks-reactor 'bo 'T1-core 'addon 50 50 0 'barracks-bare 36.0 1 #f 'test-competing-rx))
  (define bo-front-1d (bo-front-result (lookup-playbook-by-id 'TvP-REAPER-FE-3RAX-STIM) 'cheese-deflected-followup #t #f '() 0 #f #f))
  (void (plan-worker-and-expand! st-vct-1d ldg-vct-1d inp-vct-1d bo-front-1d))
  (define resvs-1d (resource-ledger-reservations ldg-vct-1d))
  (check-true (and (pair? resvs-1d)
                   (eq? (ledger-request-id (ledger-reservation-req (car resvs-1d))) 'command-center)
                   (eq? (ledger-request-tier (ledger-reservation-req (car resvs-1d))) 'T0-survival)
                   (not (reservations-have-sym? resvs-1d 'barracks-reactor)))
              (format "w61-l1-4a: vc-terran-post-bailout-nat-due? evicts barracks-reactor & holds T0-survival CC escrow even at 60M (resvs=~a)"
                      (map (lambda (r) (list (ledger-request-id (ledger-reservation-req r)) (ledger-request-tier (ledger-reservation-req r)))) resvs-1d))))

;; -----------------------------------------------------------------------------
;; Wave 62 Lane 4: W62-P1-4B (Close 4..7m Worker Macro Tempo Gap vs >=1450)
;; -----------------------------------------------------------------------------
(printf "[W62-L4] Verifying Wave 62 Lane 4 3:00..6:30 Unbreached Worker Macro Tempo Continuity (W62-P1-4B)...\n")
(let ()
  ;; (1a) Protoss at 4:45 (6384f) on 2 bases + 3 geysers with 33 Probes, home-val-18 == 0.0,
  ;;      under transient non-crisis defend-rush & low neural w=0.04: MUST keep W* >= 38 & commit Probes!
  (define st-p62 (make-macro-engine-state))
  (define fp-p62
    (build-frame-perception
     6384
     (append (for/list ([i (in-range 33)]) (mk-fp-unit (+ 62100 i) 'probe 32.0 32.0))
             (for/list ([i (in-range 5)]) (mk-fp-unit (+ 62150 i) 'stalker 56.0 34.0)))
     (list (mk-fp-unit 62180 'nexus 32.0 32.0)
           (mk-fp-unit 62181 'nexus 54.0 32.0)
           (mk-fp-unit 62182 'gateway 42.0 32.0)
           (mk-fp-unit 62183 'gateway 45.0 32.0))
     (list (mk-fp-unit 62190 'roach 130.0 130.0))
     (list (mk-fp-unit 62195 'hatchery 150.0 150.0))
     #:race 'Protoss #:minerals 220 #:vespene 100 #:supply-used 45 #:supply-cap 62))
  (define owm-p62
    (mk-owm-summary #:frame 6384 #:enemy-race 'Zerg #:confirmed-bases 3 #:est-workers 44
                    #:believed-army-val 1100 #:believed-army-sup 18 #:imminent-sup 14))
  (define inp-p62
    (mk-step-input #:frame 6384 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 220 #:gas 100 #:supply-used 45 #:supply-cap 62
                   #:mineral-harvesters 24 #:gas-harvesters 9
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 5 'gateway 2 'assimilator 3 'cybernetics-core 1)
                   #:total-bldgs (hasheq 'nexus 2 'pylon 5 'gateway 2 'assimilator 3 'cybernetics-core 1)
                   #:open-slots (hasheq 'worker 24 'townhall-any 2 'gateway 2)
                   #:units (hasheq 'probe 33 'stalker 5) #:owm owm-p62 #:perception fp-p62
                   #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(54.0 . 32.0))))
  (define ldg-p62 (make-resource-ledger inp-p62))
  (define bo-p62 (bo-front-result #f 'transient-scout-ping #t 'defend-rush '() 0 #f #f))
  (define goals-low-w (goal-activations 0.04 0.10 0.40 0.30 0.20 0.99 0.05 0.95 0.05 0.02))
  ;; Low worker activation during a late worker top-off. Use the same
  ;; worker count and available supply as the 8:41 PvP replay sample.
  (define (worker-topoff bases gas-count [idle bases] #:lost [lost 0] #:workers [workers 55]
                         #:terran? [terran? #f] #:army [army 44] #:bare [bare 0])
    (define worker (if terran? 'scv 'probe))
    (define input
      (mk-step-input #:frame 11670 #:race (if terran? 'Terran 'Protoss) #:enemy-race 'Protoss
                     #:minerals 405 #:gas 125 #:supply-used (+ workers army) #:supply-cap 125
                     #:mineral-harvesters (- workers gas-count) #:gas-harvesters gas-count
                     #:ready-bldgs
                     (if terran?
                         (hasheq 'orbital-command (- bases bare) 'command-center bare
                                 'supply-depot 12 'refinery 6 'barracks 6)
                         (hasheq 'nexus bases 'pylon 12 'assimilator 6
                                 'warp-gate 6 'cybernetics-core 1))
                     #:open-slots (hasheq 'worker (- workers gas-count) 'townhall-any idle 'townhall-bare bare)
                     #:anchors-xy (hasheq 'bilateral-attrition (hasheq 'own-workers-lost lost))
                     #:units (hasheq worker workers (if terran? 'marine 'stalker)
                                     (if terran? army (quotient army 2)))))
    (define ledger (make-resource-ledger input))
    (define plan (plan-worker-and-expand! (make-macro-engine-state)
                                          ledger input #f #:goals goals-low-w))
    (when (zero? army)
      (check-true (zero? (worker-expand-plan-ally-army-supply plan)))
      (check-true (zero? (worker-expand-plan-army-safety-floor plan))))
    (check-true (> (worker-expand-plan-worker-target plan) workers)
                (format "Worker top-off requires a real deficit: ~a" plan))
    (when (and (= bases 3) (zero? lost))
      (check-equal? (run-worker-training! ledger input plan #:tier 'T1-core) 0
                    "Keep the early army budget intact"))
    (define early (ledger-committed-unit-count ledger worker))
    (when (< workers 48)
      (check-true (> early 0) "Safe raid recovery starts in the early pass"))
    (define before (resource-ledger-avail-min ledger))
    (define n (run-worker-training! ledger input plan))
    (when (and (= bases 3) (zero? lost))
      (check-equal? (run-worker-training! ledger input plan) 0
                    "A second spending pass cannot double the catch-up order"))
    (check-equal? (resource-ledger-avail-min ledger) (- before (* n 50)))
    (+ early n))
  (check-true (> (worker-topoff 5 18) 1) "Five ready Nexuses lift the neural pause")
  (check-equal? (worker-topoff 3 18) 1 "Spare resources support one Probe on understaffed lines")
  (check-equal? (worker-topoff 3 18 #:army 0) 0
                "An unknown enemy and no army cannot lift the Probe pause")
  (check-equal? (worker-topoff 3 18 2) 0 "A busy Nexus leaves the pause intact")
  (check-equal? (worker-topoff 3 7) 0 "Full mineral lines respect the timing pause")
  (check-true (> (worker-topoff 3 18 #:lost 9) 0)
              "Safe raid recovery survives the late worker spending pass")
  (check-true (> (worker-topoff 3 18 #:lost 9 #:workers 42) 0)
              "Replace missing mineral workers before optional purchases")
  (check-equal? (worker-topoff 3 18 #:terran? #t) 1
                "Idle Orbitals can replace one missing miner after army purchases")
  (check-equal? (worker-topoff 3 18 #:terran? #t #:army 0) 0
                "Missing army cover keeps the SCV pause intact")
  (check-equal? (worker-topoff 3 18 2 #:terran? #t) 0
                "A busy Orbital leaves the timing pause intact")
  (check-equal? (worker-topoff 3 7 #:terran? #t) 0
                "Full mineral lines leave the SCV pause intact")
  (check-equal? (worker-topoff 3 18 #:terran? #t #:bare 1) 0
                "Keep the Command Center morph ahead of the SCV top-off")
  (define plan-p62 (plan-worker-and-expand! st-p62 ldg-p62 inp-p62 bo-p62 #:goals goals-low-w))
  (check-true (and (>= (worker-expand-plan-worker-target plan-p62) 38)
                   (worker-expand-plan-pt-workers-committed? plan-p62)
                   (> (for/sum ([r (in-list (ledger-committed-requests ldg-p62))]
                                #:when (eq? (ledger-request-id r) 'probe))
                        (ledger-request-count r))
                      0))
              (format "w62-l4-4b-1: Unbreached 4:45 Protoss at 33 Probes under transient defend-rush & w=0.04 keeps W*>=38 and commits Probes (W*=~a pt=~a)"
                      (worker-expand-plan-worker-target plan-p62)
                      (worker-expand-plan-pt-workers-committed? plan-p62)))

  ;; (1b) Zerg at 4:45 (6384f) on 3 Hatcheries with 34 Drones, home-val-18 == 0.0, under transient
  ;;      non-crisis defend-rush & low neural w=0.04: keeps W* >= 42 & zerg-worker-frac >= 0.62!
  (define st-z62 (make-macro-engine-state))
  (define fp-z62
    (build-frame-perception
     6384
     (append (for/list ([i (in-range 34)]) (mk-fp-unit (+ 62200 i) 'drone 32.0 32.0))
             (for/list ([i (in-range 8)]) (mk-fp-unit (+ 62250 i) 'zergling 56.0 34.0))
             (for/list ([i (in-range 2)]) (mk-fp-unit (+ 62270 i) 'queen 34.0 34.0)))
     (list (mk-fp-unit 62280 'hatchery 32.0 32.0)
           (mk-fp-unit 62281 'hatchery 54.0 32.0)
           (mk-fp-unit 62282 'hatchery 32.0 62.0))
     (list (mk-fp-unit 62290 'zergling 135.0 135.0))
     (list (mk-fp-unit 62295 'hatchery 150.0 150.0))
     #:race 'Zerg #:minerals 250 #:vespene 120 #:supply-used 42 #:supply-cap 66))
  (define inp-z62
    (mk-step-input #:frame 6384 #:race 'Zerg #:enemy-race 'Zerg
                   #:minerals 250 #:gas 120 #:supply-used 42 #:supply-cap 66
                   #:mineral-harvesters 28 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'extractor 2 'roach-warren 1)
                   #:total-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'extractor 2 'roach-warren 1)
                   #:open-slots (hasheq 'worker 28 'larva 6)
                   #:units (hasheq 'drone 34 'zergling 8 'queen 2) #:owm owm-p62 #:perception fp-z62
                   #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(54.0 . 32.0) 'third '(32.0 . 62.0))))
  (define plan-z62 (plan-worker-and-expand! st-z62 (make-resource-ledger inp-z62) inp-z62 bo-p62 #:goals goals-low-w))
  (check-true (and (>= (worker-expand-plan-worker-target plan-z62) 42)
                   (>= (worker-expand-plan-zerg-worker-frac plan-z62) 0.62))
              (format "w62-l4-4b-2: Unbreached 4:45 3-Hatch Zerg under transient defend-rush keeps W*>=42 & zerg-worker-frac>=0.62 (W*=~a wf=~a)"
                      (worker-expand-plan-worker-target plan-z62)
                      (worker-expand-plan-zerg-worker-frac plan-z62)))

  ;; (1c) Converse survival guard: active inner mineral-line breach (home-val-18 > 0.0) STILL halts Zerg droning (wf=0.0)!
  (define fp-z62-breach
    (build-frame-perception
     6384
     (for/list ([i (in-range 34)]) (mk-fp-unit (+ 62300 i) 'drone 32.0 32.0))
     (list (mk-fp-unit 62380 'hatchery 32.0 32.0) (mk-fp-unit 62381 'hatchery 54.0 32.0))
     (for/list ([i (in-range 8)]) (mk-fp-unit (+ 62390 i) 'zergling 34.0 34.0))
     '() #:race 'Zerg #:minerals 250 #:vespene 120 #:supply-used 36 #:supply-cap 52))
  (define inp-z62-breach
    (mk-step-input #:frame 6384 #:race 'Zerg #:enemy-race 'Zerg
                   #:minerals 250 #:gas 120 #:supply-used 36 #:supply-cap 52
                   #:mineral-harvesters 28 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2)
                   #:total-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2)
                   #:open-slots (hasheq 'worker 28 'larva 6)
                   #:units (hasheq 'drone 34) #:owm owm-p62 #:perception fp-z62-breach
                   #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(54.0 . 32.0))))
  (define plan-z62-breach
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-z62-breach) inp-z62-breach bo-p62 #:goals goals-low-w))
  (check-true (<= (worker-expand-plan-zerg-worker-frac plan-z62-breach) 0.05)
              (format "w62-l4-4b-3: Converse active mineral-line breach (home-val-18 > 0) keeps zerg-worker-frac=0.0 (got ~a)"
                      (worker-expand-plan-zerg-worker-frac plan-z62-breach))))

;; -----------------------------------------------------------------------------
;; Wave 64 Lane 3: W64-P0-3 (ZC 0W-5L Recovery, T2 Midgame Infra Unblock, &
;;                 P2 Early < 6:30 Tech-Building Throttle)
;; -----------------------------------------------------------------------------
(printf "[W64-L3] Verifying Wave 64 Lane 3 ZC Recovery, T2 Midgame Infra Unblock, & P2 Early Tech Throttle...\n")
(let ()
  ;; (1) ZC 0W-5L Build-Order & Transition Recovery
  (define pb-zvz13 (lookup-playbook-by-id 'zvz-13-12-ling-bane))
  (check-true (and (<= (bo-handoff-spec-worker-cap-release-sec (bo-playbook-handoff pb-zvz13)) 240.0)
                   (<= (bo-cheese-meta-fallback-macro-sec (bo-playbook-cheese-meta pb-zvz13)) 240.0))
              "w64-l3-1a: zvz-13-12-ling-bane cuts release-at and fallback-sec to <= 240.0s (4:00)")

  (define pb-zvp19 (lookup-playbook-by-id 'zvp-19d-speedling-roach-ravager))
  (check-true (and (<= (bo-handoff-spec-worker-cap-release-sec (bo-playbook-handoff pb-zvp19)) 260.0)
                   (= (bo-handoff-spec-max-bases (bo-playbook-handoff pb-zvp19)) 3)
                   (= (bo-cheese-meta-max-bases (bo-playbook-cheese-meta pb-zvp19)) 3))
              "w64-l3-1b: zvp-19d-speedling-roach-ravager releases at <= 260.0s (4:20) and lifts max-bases to 3")

  (define pb-zvt26 (lookup-playbook-by-id 'zvt-26d-roach-ravager-bust))
  (define zvt26-steps (bo-playbook-steps pb-zvt26))
  (define zvt26-exp3 (findf (lambda (s) (and (eq? (bo-step-kind s) 'expand) (= (bo-step-target-count s) 3))) zvt26-steps))
  (define zvt26-ravs (filter (lambda (s) (eq? (bo-step-target-sym s) 'ravager)) zvt26-steps))
  (define zvt26-ling24 (findf (lambda (s) (and (eq? (bo-step-target-sym s) 'zergling) (>= (bo-step-target-count s) 20))) zvt26-steps))
  (define zvt26-ov-steps (filter (lambda (s) (eq? (bo-step-target-sym s) 'overlord)) zvt26-steps))
  (check-true (and zvt26-exp3 zvt26-ling24
                   (equal? (map bo-step-target-count zvt26-ravs) '(1 2 4))
                   (< (bo-step-index (second zvt26-ravs)) (bo-step-index zvt26-exp3)
                      (bo-step-index (third zvt26-ravs)))
                   (< (bo-step-index zvt26-exp3) (bo-step-index zvt26-ling24))
                   (>= (length zvt26-ov-steps) 7))
              "w64-l3-1c: zvt-26d-roach-ravager-bust orders two Ravagers before the third Hatchery, then the remaining morphs and Lings")

  ;; ZvZ early Roach Warren & Lair acceleration at >= 200G (even with Baneling Nest built)
  (define rdy-zvz-200g (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2 'baneling-nest 1))
  (check-equal? (zvz-accelerated-tech-target 'Zerg 'Zerg 5488 2 220 'macro rdy-zvz-200g rdy-zvz-200g
                                             (hasheq 'drone 24 'zergling 12) '())
                'roach-warren
                "w64-l3-1d: tech-dag zvz-accelerated-tech-target triggers roach-warren at >= 200G")
  (define rdy-zvz-rw (hash-set rdy-zvz-200g 'roach-warren 1))
  (check-equal? (zvz-accelerated-tech-target 'Zerg 'Zerg 6048 2 220 'macro rdy-zvz-rw rdy-zvz-rw
                                             (hasheq 'drone 28 'roach 6) '())
                'lair
                "w64-l3-1e: tech-dag zvz-accelerated-tech-target triggers lair <= 5:00 once Roach Warren exists")

  ;; ZvP 2-base Zerg post-pressure with 3 extra tech structures demands 3rd Hatchery & blocks 4th tech
  (define st-zvp-3rd (make-macro-engine-state))
  (define owm-zvp-2b
    (mk-owm-summary #:frame 6048 #:enemy-race 'Protoss #:confirmed-bases 2 #:est-workers 38
                    #:believed-army-sup 18 #:believed-army-val 1200
                    #:known-bldgs (hasheq 'nexus 2 'gateway 4 'robotics-facility 1)
                    #:known-units (hasheq 'stalker 6 'immortal 1)))
  (define inp-zvp-3rd
    (mk-step-input #:frame 6048 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 340 #:gas 240 #:supply-used 48 #:supply-cap 66
                   #:mineral-harvesters 20 #:gas-harvesters 6 #:larva-count 4
                   #:ready-bldgs (hasheq 'hatchery 1 'lair 1 'spawning-pool 1 'extractor 2
                                         'roach-warren 1 'baneling-nest 1)
                   #:open-slots (hasheq 'worker 20 'larva 4 'townhall-any 2)
                   #:units (hasheq 'drone 26 'roach 7 'ravager 2 'queen 2)
                   #:owm owm-zvp-2b
                   #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(54.0 . 32.0) 'third '(32.0 . 62.0))))
  (define ldg-zvp-3rd (make-resource-ledger inp-zvp-3rd))
  (ledger-try-commit! ldg-zvp-3rd (ledger-request 'hydralisk-den 'bo 'T1-core 'build 100 100 0 'worker 0.0 1 #f 'test-4th-ztech))
  (define bo-zvp-released (bo-front-result pb-zvp19 #f #t #f '() 0 #f (bo-playbook-handoff pb-zvp19)))
  (define plan-zvp-3rd (plan-worker-and-expand! st-zvp-3rd ldg-zvp-3rd inp-zvp-3rd bo-zvp-released))
  (check-true (and (>= (worker-expand-plan-target-bases plan-zvp-3rd) 3)
                   (not (ormap (lambda (r) (eq? (ledger-request-id r) 'hydralisk-den))
                               (ledger-committed-requests ldg-zvp-3rd)))
                   (or (ormap (lambda (r) (eq? (ledger-request-id r) 'hatchery))
                              (ledger-committed-requests ldg-zvp-3rd))
                       (ormap (lambda (rv) (eq? (ledger-request-id (ledger-reservation-req rv)) 'hatchery))
                              (resource-ledger-reservations ldg-zvp-3rd))))
              "w64-l3-1f: ZvP 2-base Zerg with 3 extra tech structures prunes 4th tech and prioritizes 3rd Hatchery")

  ;; (2) T2 Midgame Infra Unblock (Rax 3..5 + GhostAcademy >= 2 TechLab + >= 2000M Burst)
  (define inp-t2-unblock
    (mk-step-input #:frame 8400 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 460 #:gas 140 #:supply-used 72 #:supply-cap 102
                   #:mineral-harvesters 28 #:gas-harvesters 9
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 10 'barracks 2
                                         'barracks-techlab 1 'barracks-reactor 1
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1 'refinery 3)
                   #:open-slots (hasheq 'worker 28 'barracks-techlab 0 'barracks-reactor 0 'factory-techlab 0)
                   #:units (hasheq 'scv 37 'marine 12 'marauder 4 'siege-tank 2 'medivac 2)))
  (define ldg-t2-unblock (make-resource-ledger inp-t2-unblock))
  (run-infra-scaler! ldg-t2-unblock inp-t2-unblock #f
                     (worker-expand-plan 'macro-expand 48 3 18.0 26.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.25 'marauder 0.15 'siege-tank 0.30 'medivac 0.15 'viking-fighter 0.15))
  (check-true (ormap (lambda (r) (eq? (ledger-request-id r) 'barracks))
                     (ledger-committed-requests ldg-t2-unblock))
              "w64-l3-2a: Terran on 2b with >= 36 SCVs & >= 400M unblocks Rax #3..5 immediately")

  (define inp-t2-ga
    (mk-step-input #:frame 13440 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 300 #:gas 120 #:supply-used 96 #:supply-cap 126
                   #:mineral-harvesters 38 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 12 'barracks 3
                                         'barracks-techlab 1 'barracks-reactor 1 'refinery 4)
                   #:total-bldgs (hasheq 'orbital-command 3 'supply-depot 12 'barracks 3
                                         'barracks-techlab 1 'barracks-reactor 1 'ghost-academy 1 'refinery 4)
                   #:open-slots (hasheq 'worker 38 'barracks-bare 1)
                   #:units (hasheq 'scv 50 'marine 22 'marauder 4 'medivac 3)))
  (define ldg-t2-ga (make-resource-ledger inp-t2-ga))
  (define addons-t2-ga (plan-terran-addons! ldg-t2-ga inp-t2-ga (hasheq 'marine 0.65 'marauder 0.10 'ghost 0.05 'medivac 0.20) #t))
  (check-true (and (>= (hash-ref addons-t2-ga 'barracks-techlab 0) 2)
                   (ormap (lambda (r) (eq? (ledger-request-id r) 'barracks-techlab))
                          (ledger-committed-requests ldg-t2-ga)))
              "w64-l3-2b: Started GhostAcademy guarantees >= 2 BarracksTechLab on bare Barracks")

  (define inp-t2-burst
    (mk-step-input #:frame 38000 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 6000 #:gas 900 #:supply-used 162 #:supply-cap 200
                   #:mineral-harvesters 18 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 2 'planetary-fortress 2 'supply-depot 20
                                         'barracks 6 'barracks-techlab 3 'barracks-reactor 3
                                         'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                         'ghost-academy 1 'engineering-bay 2 'armory 2 'refinery 6)
                   #:open-slots (hasheq 'worker 18 'barracks 0 'barracks-techlab 0 'barracks-reactor 0 'starport 0)
                   #:units (hasheq 'scv 30 'marine 20 'marauder 10 'ghost 4 'siege-tank 6 'liberator 6 'viking-fighter 6 'medivac 4)))
  (define ldg-t2-burst (make-resource-ledger inp-t2-burst))
  (run-infra-scaler! ldg-t2-burst inp-t2-burst #f
                     (worker-expand-plan 'macro-expand 66 4 30.0 120.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.25 'marauder 0.20 'ghost 0.15 'siege-tank 0.15 'liberator 0.15 'medivac 0.10))
  (check-true (and (ormap (lambda (r) (eq? (ledger-request-id r) 'barracks))
                          (ledger-committed-requests ldg-t2-burst))
                   (ormap (lambda (r) (eq? (ledger-request-id r) 'starport))
                          (ledger-committed-requests ldg-t2-burst)))
              "w64-l3-2c: >= 2000M bank at supply < 192 bursts both Barracks & Starport despite low SCV count")

  ;; (3) P2 Early < 6:30 Tech-Building Throttle (<= 2 non-GW tech when army < 24.0)
  (define p2-tot-2tech (hasheq 'nexus 2 'pylon 7 'gateway 4 'cybernetics-core 1 'stargate 1 'robotics-facility 1))
  (check-true (protoss-early-tech-throttled? 'Protoss 6720 14.0 p2-tot-2tech 'twilight-council)
              "w64-l3-3a: Protoss < 6:30 with < 24 army supply and SG+Robo throttles Twilight Council")
  (check-true (protoss-early-tech-throttled? 'Protoss 6720 14.0 p2-tot-2tech 'robotics-facility)
              "w64-l3-3b: Protoss < 6:30 with < 24 army supply and SG+Robo throttles 2nd Robotics Facility")
  (check-false (protoss-early-tech-throttled? 'Protoss 6720 24.0 p2-tot-2tech 'twilight-council)
               "w64-l3-3c: Negative control - Protoss with >= 24.0 combat supply unlocks 3rd tech structure")
  (check-false (protoss-early-tech-throttled? 'Protoss 8736 14.0 p2-tot-2tech 'twilight-council)
               "w64-l3-3d: Negative control - Protoss at >= 6:30 (8736f) unlocks 3rd tech structure")
  (define p2-tot-tcta (hasheq 'nexus 2 'pylon 7 'gateway 4 'cybernetics-core 1 'twilight-council 1 'templar-archive 1))
  (check-false (protoss-early-tech-throttled? 'Protoss 6720 14.0 p2-tot-tcta 'robotics-facility #:confirmed-cloak-threat? #t)
               "w64-l3-3e: Confirmed Cloaked threat allows single emergency detector Robotics Facility")
  (check-true (protoss-early-tech-throttled? 'Protoss 6720 14.0 p2-tot-tcta 'stargate #:confirmed-cloak-threat? #t)
              "w64-l3-3f: Confirmed Cloaked threat does NOT exempt unrelated Stargate"))

;; =============================================================================
;; Wave 65 Lane 2: 3-Rax Mass Reaper Hard-Counter (Terran & Protoss) + Midgame
;;                 Per-Base Anti-Drop & Anti-Banshee Static Defense Scaling
;; =============================================================================
(printf "[W65-L2] Verifying Wave 65 Lane 2 3-Rax Mass Reaper Hard-Counter & Per-Base Anti-Drop/Banshee Static Defense...\n")
(let ()
  ;; (1) Pure tech-dag predicates for confirmed early Mass Reaper rush & drop/air harass
  (check-true (confirmed-early-reaper-rush? 4032 2 1)
              "w65-l2-1a: >= 2 enemy Reapers before 5:00 confirms early Mass Reaper rush")
  (check-true (confirmed-early-reaper-rush? 4032 0 3 0 0 0)
              "w65-l2-1b: >= 3 naked enemy Barracks (0 Marauders) before 5:00 confirms 3-Rax Reaper rush")
  (check-false (confirmed-early-reaper-rush? 7000 3 3 0 0 0)
               "w65-l2-1c: Post-5:00 (> 6720f) does not trigger early Mass Reaper rush gate")
  (check-false (terran-reaper-rush-stabilized? (hasheq 'marine 5 'hellion 4))
               "w65-l2-1d: 5 Marines + 4 Hellions is NOT yet stabilized")
  (check-true (terran-reaper-rush-stabilized? (hasheq 'marine 6 'hellion 4))
              "w65-l2-1e: >= 6 Marines + >= 4 Hellions stabilizes 3-Rax Reaper")
  (check-true (terran-reaper-rush-stabilized? (hasheq 'marine 2 'cyclone 1))
              "w65-l2-1f: >= 1 standing Cyclone stabilizes 3-Rax Reaper")
  (check-true (enemy-active-drop-or-air-harass-threat? #:medivacs 2)
              "w65-l2-1g: >= 2 enemy Medivacs activates per-base anti-drop defense")
  (check-true (enemy-active-drop-or-air-harass-threat? #:banshees 2)
              "w65-l2-1h: >= 2 enemy Banshees activates per-base anti-Banshee defense")
  (check-true (enemy-active-drop-or-air-harass-threat? #:widow-mines 4)
              "w65-l2-1i: >= 4 enemy Widow Mines activates per-base anti-mine-drop defense")
  (check-false (enemy-active-drop-or-air-harass-threat? #:medivacs 1 #:banshees 0 #:widow-mines 2)
               "w65-l2-1j: Negative control - 0 drop/air/cloak threat returns #f")

  ;; (2) Full-engine Terran 3-Rax Mass Reaper (#5188643): 0 Starport / 0 Viking / 0 friendly Reaper
  ;;     before 6 Marines + 4 Hellions (or Cyclone), plus Main Bunker + 2nd Rax + Factory Reactor!
  (define fp-w65-t
    (build-frame-perception
     4050
     (list (mk-fp-unit 65501 'scv 32.0 32.0) (mk-fp-unit 65502 'marine 34.0 32.0)
           (mk-fp-unit 65503 'marine 35.0 32.0) (mk-fp-unit 65504 'hellion 36.0 32.0))
     (list (mk-fp-unit 65510 'orbital-command 32.0 32.0)
           (mk-fp-unit 65511 'supply-depot 36.0 32.0)
           (mk-fp-unit 65512 'barracks 38.0 34.0)
           (mk-fp-unit 65513 'factory 36.0 36.0))
     (list (mk-fp-unit 65590 'reaper 38.0 32.0)
           (mk-fp-unit 65591 'reaper 39.0 32.0)
           (mk-fp-unit 65592 'reaper 40.0 32.0))
     '() #:race 'Terran #:minerals 420 #:vespene 140 #:supply-used 28 #:supply-cap 47))
  (define owm-w65-3rax
    (mk-owm-summary #:frame 4050 #:enemy-race 'Terran #:confirmed-bases 1 #:stopped-expanding? #t
                    #:believed-army-sup 4 #:believed-army-val 400 #:imminent-sup 4
                    #:known-units (hasheq 'reaper 3) #:known-bldgs (hasheq 'barracks 3)))
  (define st-w65-t (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w65-t #t)
  (define out-w65-t
    (step-macro-engine!
     st-w65-t
     (mk-step-input #:frame 4050 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 420 #:gas 140 #:supply-used 28 #:supply-cap 47
                    #:mineral-harvesters 18 #:gas-harvesters 4
                    #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 3 'refinery 2 'barracks 1 'factory 1)
                    #:units (hasheq 'scv 20 'marine 2 'hellion 1)
                    #:open-slots (hasheq 'worker 18 'barracks 1 'barracks-naked 1 'factory 1 'factory-naked 1 'factory-bare 1)
                    #:anchors-xy (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))
                    #:perception fp-w65-t #:owm owm-w65-3rax)))
  (define ords-w65-t (macro-step-output-orders out-w65-t))
  (define resv-w65-t (macro-step-output-reservations out-w65-t))
  (check-false (or (orders-have-sym? ords-w65-t 'starport)
                   (reservations-have-sym? resv-w65-t 'starport)
                   (orders-have-sym? ords-w65-t 'viking-fighter)
                   (orders-have-sym? ords-w65-t 'reaper)
                   (orders-have-sym? ords-w65-t 'factory-techlab))
               "w65-l2-2a: Terran 3-Rax Reaper produces 0 Starport / 0 Viking / 0 friendly Reaper / 0 FactoryTechLab before stabilization")
  (check-true (and (orders-have-sym? ords-w65-t 'bunker)
                   (orders-have-sym? ords-w65-t 'barracks)
                   (orders-have-sym? ords-w65-t 'factory-reactor))
              "w65-l2-2b: Terran 3-Rax Reaper builds Main Bunker + 2nd Barracks + Factory Reactor")

  ;; (3) Full-engine Protoss 3-Rax Mass Reaper (#5188737): Main Shield Battery + Stalker, 0 greedy Nexus/Stargate
  (define fp-w65-p
    (build-frame-perception
     4200
     (list (mk-fp-unit 65601 'probe 32.0 32.0) (mk-fp-unit 65602 'stalker 35.0 32.0))
     (list (mk-fp-unit 65610 'nexus 32.0 32.0) (mk-fp-unit 65611 'pylon 35.0 34.0)
           (mk-fp-unit 65612 'gateway 37.0 34.0) (mk-fp-unit 65613 'cybernetics-core 36.0 36.0))
     (list (mk-fp-unit 65690 'reaper 38.0 32.0) (mk-fp-unit 65691 'reaper 39.0 32.0) (mk-fp-unit 65692 'reaper 40.0 32.0))
     '() #:race 'Protoss #:minerals 460 #:vespene 180 #:supply-used 26 #:supply-cap 39))
  (define st-w65-p (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w65-p #t)
  (define out-w65-p
    (step-macro-engine!
     st-w65-p
     (mk-step-input #:frame 4200 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 460 #:gas 180 #:supply-used 26 #:supply-cap 39
                    #:mineral-harvesters 18 #:gas-harvesters 4
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 3 'assimilator 2 'gateway 1 'cybernetics-core 1)
                    #:units (hasheq 'probe 22 'stalker 1)
                    #:open-slots (hasheq 'worker 18 'gateway 1 'townhall-any 1)
                    #:anchors-xy (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))
                    #:perception fp-w65-p #:owm owm-w65-3rax)))
  (define ords-w65-p (macro-step-output-orders out-w65-p))
  (define resv-w65-p (macro-step-output-reservations out-w65-p))
  (check-true (and (orders-have-sym? ords-w65-p 'shield-battery)
                   (orders-have-sym? ords-w65-p 'stalker))
              "w65-l2-3a: Protoss schedules Main Shield Battery + Stalker under >= 3 early Reapers")
  (check-false (or (orders-have-sym? ords-w65-p 'nexus)
                   (reservations-have-sym? resv-w65-p 'nexus)
                   (orders-have-sym? ords-w65-p 'stargate))
               "w65-l2-3b: Protoss defers greedy Nexus and Stargate until stabilized vs >= 3 early Reapers")

  ;; (4) Full-engine Midgame 3rd/4th Base Anti-Drop/Banshee Static Defense + Negative Control
  (define fp-w65-t4
    (build-frame-perception
     13440 (list (mk-fp-unit 65701 'scv 32.0 32.0))
     (list (mk-fp-unit 65710 'orbital-command 32.0 32.0) (mk-fp-unit 65711 'orbital-command 52.0 32.0)
           (mk-fp-unit 65712 'orbital-command 72.0 32.0) (mk-fp-unit 65713 'planetary-fortress 96.0 32.0)
           (mk-fp-unit 65714 'missile-turret 33.0 34.0) (mk-fp-unit 65715 'missile-turret 53.0 34.0)
           (mk-fp-unit 65716 'engineering-bay 30.0 36.0))
     '() '() #:race 'Terran #:minerals 680 #:vespene 180 #:supply-used 134 #:supply-cap 186))
  (define owm-w65-drop
    (mk-owm-summary #:frame 13440 #:enemy-race 'Terran #:confirmed-bases 4
                    #:believed-army-sup 60 #:believed-army-val 4200
                    #:known-units (hasheq 'marine 20 'siege-tank 4 'medivac 4 'banshee 2 'widow-mine 4)
                    #:known-bldgs (hasheq 'orbital-command 4 'starport 2 'starport-techlab 1)))
  (define owm-w65-nodrop
    (mk-owm-summary #:frame 13440 #:enemy-race 'Terran #:confirmed-bases 4
                    #:believed-army-sup 60 #:believed-army-val 4200
                    #:known-units (hasheq 'marine 24 'marauder 10 'siege-tank 6)
                    #:known-bldgs (hasheq 'orbital-command 4 'barracks 6 'factory 2)))
  (define inp-w65-t4-base
    (mk-step-input #:frame 13440 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 680 #:gas 180 #:supply-used 134 #:supply-cap 186
                   #:mineral-harvesters 54 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 1 'supply-depot 18 'refinery 6
                                         'barracks 8 'barracks-reactor 5 'barracks-techlab 3
                                         'factory 3 'factory-techlab 3 'starport 2 'starport-reactor 2
                                         'engineering-bay 2 'armory 2 'missile-turret 2)
                   #:units (hasheq 'scv 66 'marine 24 'marauder 8 'siege-tank 6 'medivac 6)
                   #:open-slots (hasheq 'worker 54 'barracks 0 'factory-techlab 0 'starport 0 'starport-reactor 0)
                   #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1 terran-infantry-armor-1
                                           terran-infantry-weapons-2 terran-infantry-armor-2)
                   #:anchors-xy (hasheq 'main (cons 32.0 32.0) 'natural (cons 52.0 32.0)
                                        'third (cons 72.0 32.0) 'fourth (cons 96.0 32.0))
                   #:perception fp-w65-t4 #:owm owm-w65-drop))
  (define st-w65-d1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w65-d1 #t)
  (define out-w65-d1 (step-macro-engine! st-w65-d1 inp-w65-t4-base))
  (check-true (orders-have-sym? (macro-step-output-orders out-w65-d1) 'missile-turret)
              "w65-l2-4a: Full engine scales Missile Turret to uncovered 3rd/4th bases vs Medivac/Banshee/Mine harass")
  (define st-w65-d0 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w65-d0 #t)
  (define out-w65-d0 (step-macro-engine! st-w65-d0 (struct-copy macro-step-input inp-w65-t4-base [owm owm-w65-nodrop])))
  (check-false (orders-have-sym? (macro-step-output-orders out-w65-d0) 'missile-turret)
               "w65-l2-4b: Negative control - Full engine builds 0 premature Missile Turrets when opponent has 0 drop/air/cloak threat"))

;; -----------------------------------------------------------------------------
;; Wave 68 Lane 4: W68-P1-4 (0:00..6:30 All-In Survival Floor & 3:30 Confirm Scout)
;; -----------------------------------------------------------------------------
(printf "[W68-L4] Verifying Wave 68 Lane 4 0:00..6:30 Survival Floor & 3:30 Confirmation Scout (W68-P1-4)...\n")
(let ()
  ;; (1a) #5190138 scenario: 4:00 (5376f) ZvZ vs 1-base flood (950 enemy val vs 425 own val):
  ;;      Enforces >= 0.70x survival floor, holds greedy 3rd Hatchery, and throttles Drone Larva split!
  (define owm-w68-zvz1b
    (mk-owm-summary #:frame 5376 #:enemy-race 'Zerg #:confirmed-bases 1 #:est-workers 18
                    #:believed-army-sup 14 #:believed-army-val 950 #:imminent-sup 12
                    #:known-units (hasheq 'roach 5 'zergling 18)
                    #:known-bldgs (hasheq 'hatchery 1 'spawning-pool 1 'roach-warren 1)))
  (define inp-w68-zvz1b
    (mk-step-input #:frame 5376 #:race 'Zerg #:enemy-race 'Zerg
                   #:minerals 340 #:gas 110 #:supply-used 38 #:supply-cap 52 #:larva-count 5
                   #:mineral-harvesters 20 #:gas-harvesters 4
                   #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2 'roach-warren 1)
                   #:total-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2 'roach-warren 1)
                   #:open-slots (hasheq 'worker 20 'larva 5 'townhall-any 2)
                   #:units (hasheq 'drone 24 'queen 2 'roach 3 'zergling 5) ; 425 combat val < 0.70 * 950 = 665
                   #:owm owm-w68-zvz1b))
  (define ldg-w68-zvz1b (make-resource-ledger inp-w68-zvz1b))
  (define plan-w68-zvz1b (plan-worker-and-expand! (make-macro-engine-state) ldg-w68-zvz1b inp-w68-zvz1b #f))
  (check-true (and (worker-expand-plan-early-survival-deficit? plan-w68-zvz1b)
                   (<= (worker-expand-plan-target-bases plan-w68-zvz1b) 2)
                   (<= (worker-expand-plan-zerg-worker-frac plan-w68-zvz1b) 0.25)
                   (worker-expand-plan-confirm-scout-due? plan-w68-zvz1b)
                   (>= (worker-expand-plan-confirm-scout-priority plan-w68-zvz1b) 0.70))
              (format "w68-l4-1a: 4:00 ZvZ 425 vs 950 1-base flood holds B*<=2, caps wf<=0.25, & raises confirm scout (B*=~a wf=~a sc=~a)"
                      (worker-expand-plan-target-bases plan-w68-zvz1b)
                      (worker-expand-plan-zerg-worker-frac plan-w68-zvz1b)
                      (worker-expand-plan-confirm-scout-priority plan-w68-zvz1b)))

  ;; (1b) #5190477 scenario: 6:00 (8064f) ZvT vs 2-base timing (1387 enemy val vs 300 own val):
  ;;      Severe <0.35x survival collapse cuts zerg-worker-frac to 0.0 and blocks greedy 3rd Hatchery!
  (define owm-w68-zvt2b
    (mk-owm-summary #:frame 8064 #:enemy-race 'Terran #:confirmed-bases 2 #:est-workers 34
                    #:believed-army-sup 18 #:believed-army-val 1387 #:imminent-sup 16
                    #:known-units (hasheq 'marine 14 'siege-tank 2 'medivac 1)
                    #:known-bldgs (hasheq 'orbital-command 2 'barracks 3 'factory 1)))
  (define inp-w68-zvt2b
    (mk-step-input #:frame 8064 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 380 #:gas 140 #:supply-used 42 #:supply-cap 60 #:larva-count 6
                   #:mineral-harvesters 26 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2 'roach-warren 1)
                   #:total-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2 'roach-warren 1)
                   #:open-slots (hasheq 'worker 26 'larva 6 'townhall-any 2)
                   #:units (hasheq 'drone 32 'queen 3 'roach 2 'zergling 4) ; 300 combat val < 0.35 * 971
                   #:owm owm-w68-zvt2b))
  (define ldg-w68-zvt2b (make-resource-ledger inp-w68-zvt2b))
  (define plan-w68-zvt2b (plan-worker-and-expand! (make-macro-engine-state) ldg-w68-zvt2b inp-w68-zvt2b #f))
  (check-true (and (worker-expand-plan-early-survival-deficit? plan-w68-zvt2b)
                   (<= (worker-expand-plan-target-bases plan-w68-zvt2b) 2)
                   (= (worker-expand-plan-zerg-worker-frac plan-w68-zvt2b) 0.0))
              (format "w68-l4-1b: 6:00 ZvT 300 vs 1387 2-base timing holds B*<=2 & routes 100% Larva to army (B*=~a wf=~a)"
                      (worker-expand-plan-target-bases plan-w68-zvt2b)
                      (worker-expand-plan-zerg-worker-frac plan-w68-zvt2b)))

  ;; (1c) Negative control: unthreatened 3-base macro opponent with confirmed tech keeps normal macro open & confirm scout off!
  (define owm-w68-macro
    (mk-owm-summary #:frame 6048 #:enemy-race 'Protoss #:confirmed-bases 3 #:est-workers 48
                    #:believed-army-sup 12 #:believed-army-val 900 #:imminent-sup 4
                    #:known-units (hasheq 'stalker 4 'adept 2 'immortal 1)
                    #:known-bldgs (hasheq 'nexus 3 'gateway 3 'robotics-facility 1)))
  (define inp-w68-macro
    (mk-step-input #:frame 6048 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 340 #:gas 100 #:supply-used 48 #:supply-cap 66 #:larva-count 4
                   #:mineral-harvesters 30 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2 'roach-warren 1)
                   #:total-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2 'roach-warren 1)
                   #:open-slots (hasheq 'worker 30 'larva 4 'townhall-any 2)
                   #:units (hasheq 'drone 36 'queen 3 'zergling 12 'roach 2)
                   #:owm owm-w68-macro))
  (define plan-w68-macro (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-w68-macro) inp-w68-macro #f))
  (check-true (and (not (worker-expand-plan-early-survival-deficit? plan-w68-macro))
                   (>= (worker-expand-plan-target-bases plan-w68-macro) 3)
                   (not (worker-expand-plan-confirm-scout-due? plan-w68-macro)))
              (format "w68-l4-1c: Negative control - unthreatened 3-base confirmed-tech opponent preserves B*>=3 & scout=off (def=~a B*=~a sc=~a)"
                      (worker-expand-plan-early-survival-deficit? plan-w68-macro)
                      (worker-expand-plan-target-bases plan-w68-macro)
                      (worker-expand-plan-confirm-scout-due? plan-w68-macro))))

;; -----------------------------------------------------------------------------
;; Wave 69 Lane 2: W69-P0-2 (Zero-Supply-Block Burst Headroom & Anti-Greedy-Macro
;;                 Worker Parity Floor)
;; -----------------------------------------------------------------------------
(printf "[W69-L2] Verifying Wave 69 Lane 2 Zero-Supply-Block Burst Headroom & Anti-Greedy Worker Parity (W69-P0-2)...\n")
(let ()
  ;; (1a) Supply Governor at cap = 54 (47/54) & cap = 46 (38/46): queues 2 concurrent Pylons cleanly
  ;;      when s-eff-free < 1.5 * wave-supply across ready/completing WarpGates + Robo + Nexus Probes!
  (define inp-w69-sb54
    (mk-step-input #:frame 6720 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 380 #:gas 140 #:supply-used 47 #:supply-cap 54
                   #:mineral-harvesters 30 #:gas-harvesters 10
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 3 'assimilator 3 'warp-gate 4 'gateway 0
                                         'cybernetics-core 1 'robotics-facility 1)
                   #:total-bldgs (hasheq 'nexus 2 'pylon 3 'assimilator 3 'warp-gate 4 'gateway 2
                                         'cybernetics-core 1 'robotics-facility 1)
                   #:in-progress-etas-sec (hasheq 'gateway 10.0)
                   #:open-slots (hasheq 'worker 30 'warp-gate 0 'robotics-facility 0)
                   #:units (hasheq 'probe 40 'stalker 3 'zealot 1)))
  (define ldg-w69-sb54 (make-resource-ledger inp-w69-sb54))
  (define n-sb54 (run-supply-governor! ldg-w69-sb54 inp-w69-sb54 #:worker-target 66))
  (check-true (>= n-sb54 2)
              (format "w69-l2-1a: Supply Governor at cap=54 (47/54, 4+2 WG + Robo + 2 Nexus) queues >= 2 concurrent Pylons (got ~a)" n-sb54))

  (define inp-w69-sb46
    (mk-step-input #:frame 5824 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 350 #:gas 120 #:supply-used 39 #:supply-cap 46
                   #:mineral-harvesters 28 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 2 'assimilator 2 'warp-gate 4
                                         'cybernetics-core 1 'robotics-facility 1)
                   #:total-bldgs (hasheq 'nexus 2 'pylon 2 'assimilator 2 'warp-gate 4 'gateway 2
                                         'cybernetics-core 1 'robotics-facility 1)
                   #:in-progress-etas-sec (hasheq 'gateway 12.0)
                   #:open-slots (hasheq 'worker 28 'warp-gate 0 'robotics-facility 0)
                   #:units (hasheq 'probe 36 'stalker 2)))
  (define ldg-w69-sb46 (make-resource-ledger inp-w69-sb46))
  (define n-sb46 (run-supply-governor! ldg-w69-sb46 inp-w69-sb46 #:worker-target 66))
  (check-true (>= n-sb46 2)
              (format "w69-l2-1b: Supply Governor at cap=46 (39/46, < 1.5*wave_supply) unlocks double-Pylon burst (got ~a)" n-sb46))

  ;; (1b) Live Wave 68 #5191556 scenarios: 78/86 (6m) & 135/149 (9m) Protoss + #5191532 63/71 Terran
  (define inp-w69-sb86
    (mk-step-input #:frame 8064 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 450 #:gas 180 #:supply-used 78 #:supply-cap 86
                   #:mineral-harvesters 40 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 5 'assimilator 4 'warp-gate 6
                                         'cybernetics-core 1 'robotics-facility 1)
                   #:total-bldgs (hasheq 'nexus 3 'pylon 5 'assimilator 4 'warp-gate 6 'gateway 2
                                         'cybernetics-core 1 'robotics-facility 1)
                   #:in-progress-etas-sec (hasheq 'gateway 11.0)
                   #:open-slots (hasheq 'worker 40 'warp-gate 0 'robotics-facility 0)
                   #:units (hasheq 'probe 54 'stalker 8 'zealot 4)))
  (define ldg-w69-sb86 (make-resource-ledger inp-w69-sb86))
  (define n-sb86 (run-supply-governor! ldg-w69-sb86 inp-w69-sb86 #:worker-target 70))
  (check-true (>= n-sb86 2)
              (format "w69-l2-1c: Supply Governor at 78/86 (6m, 6+2 WG + Robo + 3 Nexus) queues >= 2 concurrent Pylons before 86/86 clip (got ~a)" n-sb86))

  (define inp-w69-sb149
    (mk-step-input #:frame 12096 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 680 #:gas 240 #:supply-used 135 #:supply-cap 149
                   #:mineral-harvesters 52 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'nexus 4 'pylon 11 'assimilator 6 'warp-gate 10
                                         'cybernetics-core 1 'robotics-facility 2)
                   #:total-bldgs (hasheq 'nexus 4 'pylon 11 'assimilator 6 'warp-gate 10 'gateway 2
                                         'cybernetics-core 1 'robotics-facility 2)
                   #:in-progress-etas-sec (hasheq 'gateway 9.0)
                   #:open-slots (hasheq 'worker 52 'warp-gate 0 'robotics-facility 0)
                   #:units (hasheq 'probe 70 'stalker 18 'zealot 12 'immortal 4)))
  (define ldg-w69-sb149 (make-resource-ledger inp-w69-sb149))
  (define n-sb149 (run-supply-governor! ldg-w69-sb149 inp-w69-sb149 #:worker-target 74))
  (check-true (>= n-sb149 2)
              (format "w69-l2-1d: Supply Governor at 135/149 (9m, 10+2 WG + 2 Robo + 4 Nexus) queues >= 2..3 Pylons before 149/149 clip (got ~a)" n-sb149))

  (define inp-w69-sb71
    (mk-step-input #:frame 10080 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 420 #:gas 140 #:supply-used 63 #:supply-cap 71
                   #:mineral-harvesters 32 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 5 'refinery 4
                                         'barracks 5 'barracks-reactor 3 'barracks-techlab 2
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1)
                   #:open-slots (hasheq 'worker 32 'barracks-reactor 0 'barracks-techlab 0)
                   #:units (hasheq 'scv 44 'marine 12 'marauder 4)))
  (define ldg-w69-sb71 (make-resource-ledger inp-w69-sb71))
  (define n-sb71 (run-supply-governor! ldg-w69-sb71 inp-w69-sb71 #:worker-target 68))
  (check-true (>= n-sb71 2)
              (format "w69-l2-1e: Supply Governor at 63/71 Terran (5 Rax + Fac + SP + 2 OC) queues >= 2 concurrent Depots before 71/71 clip (got ~a)" n-sb71))

  ;; (2a) Anti-Greedy-Macro Worker Parity Floor: 3-base 70-Probe opponent at 7:30 raises Terran W* >= 68
  ;;      (matching min(74, 70+4) = 74) and keeps SCV training active!
  (define owm-w69-greedy70
    (mk-owm-summary #:frame 10080 #:enemy-race 'Protoss #:confirmed-bases 3 #:happy-bases 3
                    #:est-workers 70 #:believed-army-sup 42 #:believed-army-val 3000 #:imminent-sup 14
                    #:known-units (hasheq 'zealot 10 'stalker 8 'immortal 3)
                    #:known-bldgs (hasheq 'nexus 3 'gateway 6 'robotics-facility 1)))
  (define fp-w69-safe-t
    (build-frame-perception
     10080
     (append (for/list ([i (in-range 16)]) (mk-fp-unit (+ 69100 i) 'marine (+ 56.0 (* 0.3 i)) 34.0))
             (for/list ([i (in-range 6)])  (mk-fp-unit (+ 69130 i) 'marauder (+ 58.0 (* 0.3 i)) 36.0)))
     (list (mk-fp-unit 69150 'orbital-command 32.0 32.0)
           (mk-fp-unit 69151 'orbital-command 52.0 32.0)
           (mk-fp-unit 69152 'orbital-command 72.0 32.0))
     (list (mk-fp-unit 69190 'stalker 150.0 150.0)) ; distant across map
     '()
     #:race 'Terran #:minerals 340 #:vespene 140 #:supply-used 94 #:supply-cap 130))
  (define inp-w69-t-greedy
    (mk-step-input #:frame 10080 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 340 #:gas 140 #:supply-used 94 #:supply-cap 130
                   #:mineral-harvesters 34 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 11 'refinery 4
                                         'barracks 5 'barracks-reactor 3 'barracks-techlab 2
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1)
                   #:open-slots (hasheq 'worker 34 'townhall-any 3 'barracks-reactor 0)
                   #:units (hasheq 'scv 46 'marine 16 'marauder 6 'siege-tank 3 'medivac 2)
                   #:perception fp-w69-safe-t
                   #:owm owm-w69-greedy70))
  (define ldg-w69-tg (make-resource-ledger inp-w69-t-greedy))
  (define plan-w69-tg (plan-worker-and-expand! (make-macro-engine-state) ldg-w69-tg inp-w69-t-greedy #f))
  (check-true (and (>= (worker-expand-plan-worker-target plan-w69-tg) 68)
                   (<= (worker-expand-plan-worker-target plan-w69-tg) 74)
                   (ormap (lambda (r) (eq? (ledger-request-id r) 'scv))
                          (ledger-committed-requests ldg-w69-tg)))
              (format "w69-l2-2a: Greedy 3b/70-Probe opponent lifts Terran W* into 68..74 & commits SCVs (W*=~a)"
                      (worker-expand-plan-worker-target plan-w69-tg)))

  ;; (2b) Negative control: active defend-rush WITH local home breach (enemy army inside 18t of Main/Nat)
  ;;      STILL clamps Terran worker target below 68!
  (define fp-w69-breach-t
    (build-frame-perception
     10080
     (list (mk-fp-unit 69201 'marine 36.0 32.0) (mk-fp-unit 69202 'marauder 37.0 32.0))
     (list (mk-fp-unit 69210 'orbital-command 32.0 32.0)
           (mk-fp-unit 69211 'orbital-command 52.0 32.0)
           (mk-fp-unit 69212 'orbital-command 72.0 32.0))
     (append (for/list ([i (in-range 10)]) (mk-fp-unit (+ 69250 i) 'zealot (+ 36.0 (* 0.4 i)) 34.0))
             (for/list ([i (in-range 6)])  (mk-fp-unit (+ 69270 i) 'stalker (+ 38.0 (* 0.4 i)) 35.0))
             (for/list ([i (in-range 3)])  (mk-fp-unit (+ 69280 i) 'immortal (+ 40.0 (* 0.5 i)) 35.0)))
     '()
     #:race 'Terran #:minerals 200 #:vespene 80 #:supply-used 56 #:supply-cap 130))
  (define inp-w69-t-breach
    (struct-copy macro-step-input inp-w69-t-greedy
                 [minerals 200] [gas 80] [supply-used 56]
                 [unit-counts (hasheq 'scv 46 'marine 4 'marauder 2)]
                 [perception fp-w69-breach-t]))
  (define ldg-w69-tb (make-resource-ledger inp-w69-t-breach))
  (define plan-w69-tb (plan-worker-and-expand! (make-macro-engine-state) ldg-w69-tb inp-w69-t-breach #f))
  (check-true (and (eq? (worker-expand-plan-posture plan-w69-tb) 'defend-rush)
                   (< (worker-expand-plan-worker-target plan-w69-tb) 68))
              (format "w69-l2-2b: Negative control - active defend-rush home breach clamps Terran W* < 68 (post=~a W*=~a)"
                      (worker-expand-plan-posture plan-w69-tb)
                      (worker-expand-plan-worker-target plan-w69-tb))))

;; -----------------------------------------------------------------------------
;; Wave 70 Lane 2: W70-P0-2 (Layer 3->4 Neural `goal-cortex` Delegation, OWM AA-Queen
;;                 Fog Hold, 66..72 Pro Worker Ceiling & Zerg 4:00 32-Drone Tempo)
;; -----------------------------------------------------------------------------
(printf "[W70-L2] Verifying Wave 70 Lane 2 Neural goal-cortex Delegation, 66..72 Worker Ceiling & Zerg 4:00 Tempo (W70-P0-2)...\n")
(let ()
  ;; (1a) Canonical `macro-step-output-goal-directive` attaches 6-way `goal-flow-simplex` + `nabla Phi_theta`,
  ;;      and passes bilateral attrition + OWM `fog-sigma` into Layer-3 feature evaluation!
  (define owm-w70-mid
    (mk-owm-summary #:frame 8960 #:enemy-race 'Protoss #:confirmed-bases 3 #:happy-bases 3
                    #:est-workers 56 #:believed-army-sup 34 #:believed-army-val 2600 #:imminent-sup 10
                    #:known-units (hasheq 'stalker 8 'zealot 8 'immortal 2)
                    #:known-bldgs (hasheq 'nexus 3 'gateway 5 'robotics-facility 1)))
  (define inp-w70-base
    (mk-step-input #:frame 8960 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 340 #:gas 160 #:supply-used 98 #:supply-cap 126
                   #:mineral-harvesters 38 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 11 'refinery 4
                                         'barracks 5 'barracks-reactor 3 'barracks-techlab 2
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1)
                   #:open-slots (hasheq 'worker 38 'townhall-any 3 'barracks-reactor 2 'barracks-techlab 2)
                   #:units (hasheq 'scv 50 'marine 18 'marauder 6 'siege-tank 2 'medivac 2)
                   #:researched-upgrades '(stimpack combat-shield)
                   #:owm owm-w70-mid
                   #:anchors-xy (hasheq 'main (cons 32.0 32.0) 'natural (cons 52.0 32.0) 'third (cons 72.0 32.0))))
  (define inp-w70-attr
    (struct-copy macro-step-input inp-w70-base
                 [anchors-xy (hasheq 'main (cons 32.0 32.0) 'natural (cons 52.0 32.0) 'third (cons 72.0 32.0)
                                     'bilateral-attrition
                                     (hasheq 'own-workers-lost 10
                                             'enemy-workers-killed 0
                                             'own-total-resources-lost 3200.0
                                             'enemy-total-resources-lost 900.0
                                             'rolling-60s-trade-ratio 0.42))]))
  (define st-w70-b (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w70-b #t)
  (define out-w70-b (step-macro-engine! st-w70-b inp-w70-base))
  (define st-w70-a (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w70-a #t)
  (define out-w70-a (step-macro-engine! st-w70-a inp-w70-attr))
  (define dir-b (macro-step-output-goal-directive out-w70-b))
  (define dir-a (macro-step-output-goal-directive out-w70-a))
  (check-true (and (goal-directive? dir-b)
                   (goal-directive? dir-a)
                   (hash? (goal-directive-shadow-prices dir-b))
                   (not (equal? (goal-directive-flow-simplex dir-b)
                                (goal-directive-flow-simplex dir-a))))
              "w70-l2-1a: step-macro-engine! attaches canonical goal-directive (flow-simplex + shadow-prices) & wires bilateral attrition")

  ;; (1b) `engine.rkt` AA-Queen topoff hold consults OWM remembered Stargate/Spire under fog
  ;;      (0 visible enemy buildings in `frame-perception`, `known-bldgs` remembers `stargate: 1`)!
  (define fp-w70-fog-z
    (build-frame-perception
     6272
     (append (for/list ([i (in-range 36)]) (mk-fp-unit (+ 70100 i) 'drone 32.0 32.0))
             (for/list ([i (in-range 3)])  (mk-fp-unit (+ 70150 i) 'queen 34.0 34.0)))
     (list (mk-fp-unit 70180 'hatchery 32.0 32.0)
           (mk-fp-unit 70181 'hatchery 52.0 32.0)
           (mk-fp-unit 70182 'spawning-pool 36.0 36.0))
     '() ; 0 currently visible enemy units!
     '() ; 0 currently visible enemy buildings (Stargate is in fog of war)!
     #:race 'Zerg #:minerals 100 #:vespene 0 #:supply-used 46 #:supply-cap 62))
  (define owm-w70-fog-sg
    (mk-owm-summary #:frame 6272 #:enemy-race 'Protoss #:confirmed-bases 2 #:happy-bases 2
                    #:est-workers 38 #:believed-army-sup 10 #:believed-army-val 750 #:imminent-sup 4
                    #:known-units (hasheq)
                    #:known-bldgs (hasheq 'nexus 2 'gateway 2 'cybernetics-core 1 'stargate 1)))
  (define st-w70-qz (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w70-qz #t)
  ;; With 100M, 0G, 0 open Roach/Hydra tech, 3 Queens (< 6), 36 Drones (>= 34), and an open Hatchery slot:
  ;; Zerg holds leftover <150M topoff for AA Queen #4 instead of burning all 100M on extra topoff Drones!
  (define out-w70-qz
    (step-macro-engine!
     st-w70-qz
     (mk-step-input #:frame 6272 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 100 #:gas 0 #:supply-used 46 #:supply-cap 62 #:larva-count 4
                    #:mineral-harvesters 30 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2)
                    #:open-slots (hasheq 'worker 30 'larva 4 'townhall-any 1)
                    #:units (hasheq 'drone 36 'queen 3 'zergling 8 'overlord 6)
                    #:perception fp-w70-fog-z
                    #:owm owm-w70-fog-sg)))
  (define drone-cnt-qz
    (for/sum ([o (in-list (macro-step-output-orders out-w70-qz))]
              #:when (eq? (macro-order-sym o) 'drone))
      (macro-order-count o)))
  (check-true (< drone-cnt-qz 2)
              (format "w70-l2-1b: OWM-remembered fogged Stargate holds post-Step-6 <150M Zerg topoff for AA Queen (drones=~a)"
                      drone-cnt-qz))

  ;; (2) Post-9:00 5th/6th base moderation: 4 undepleted bases (< 150 supply) holds at B*=4 when neural expand
  ;;     is moderate/low, and unlocks B*>=5 when mineral patches deplete (< 3.5 active saturated bases)!
  (define owm-w70-5b
    (mk-owm-summary #:frame 13440 #:enemy-race 'Terran #:confirmed-bases 5 #:happy-bases 5
                    #:est-workers 68 #:believed-army-sup 52 #:believed-army-val 3900))
  (define fp-w70-depleted-4b
    (build-frame-perception
     13440
     (for/list ([i (in-range 12)]) (mk-fp-unit (+ 70200 i) 'scv 32.0 32.0))
     (list (hash-set (mk-fp-unit 70250 'orbital-command 32.0 32.0) 'ideal-harvesters 4) ; Main mostly mined out!
           (hash-set (mk-fp-unit 70251 'orbital-command 52.0 32.0) 'ideal-harvesters 10) ; Nat half depleted!
           (hash-set (mk-fp-unit 70252 'orbital-command 72.0 32.0) 'ideal-harvesters 16)
           (hash-set (mk-fp-unit 70253 'planetary-fortress 92.0 32.0) 'ideal-harvesters 16))
     '() '() #:race 'Terran #:minerals 480 #:vespene 220 #:supply-used 132 #:supply-cap 186))
  (define inp-w70-4b-full
    (mk-step-input #:frame 13440 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 480 #:gas 220 #:supply-used 132 #:supply-cap 186
                   #:mineral-harvesters 50 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 1 'supply-depot 16 'refinery 6
                                         'barracks 6 'barracks-reactor 4 'barracks-techlab 2
                                         'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2)
                   #:open-slots (hasheq 'worker 50 'townhall-any 4 'barracks-reactor 2)
                   #:units (hasheq 'scv 66 'marine 24 'marauder 8 'siege-tank 4 'medivac 4)
                   #:owm owm-w70-5b))
  (define inp-w70-4b-dep
    (struct-copy macro-step-input inp-w70-4b-full [perception fp-w70-depleted-4b]))
  (define goals-mid-army (goal-activations 0.50 0.30 0.70 0.80 0.50 0.85 0.55 0.40 0.05 0.20))
  (define plan-w70-full
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-w70-4b-full) inp-w70-4b-full #f #:goals goals-mid-army))
  (define plan-w70-dep
    (plan-worker-and-expand! (make-macro-engine-state) (make-resource-ledger inp-w70-4b-dep) inp-w70-4b-dep #f #:goals goals-mid-army))
  (check-true (and (= (worker-expand-plan-target-bases plan-w70-full) 4)
                   (>= (worker-expand-plan-target-bases plan-w70-dep) 5)
                   (<= (worker-expand-plan-worker-target plan-w70-dep) 72))
              (format "w70-l2-2: Post-9m 4 undepleted bases (<150 sup) holds B*=4 (got ~a) while <3.5 depleted bases unlocks B*>=5 (got ~a, W*=~a)"
                      (worker-expand-plan-target-bases plan-w70-full)
                      (worker-expand-plan-target-bases plan-w70-dep)
                      (worker-expand-plan-worker-target plan-w70-dep))))

;; =============================================================================
;; Wave 71 Lane W71-P0-C: Cross-Tick Pending CyberCore Deduplication (#5190963)
;;   & End-to-End 3b `< 150M` Backbone Facility Reservation (`sav=barracks`/`sav=gateway`)
;; =============================================================================
(printf "[W71-L3] Verifying Wave 71 Lane 3 Cross-Tick Pending CyberCore Dedup & 3b Backbone Reservation...\n")
(let ()
  ;; (1) Multi-tick `step-macro-engine!` pending CyberCore deduplication (#5190963):
  ;;     Tick 1 emits 1 `(build cybernetics-core)`; Ticks 2..4 while builder Probe walks
  ;;     (so `total-bldgs` still reports 0 CyberCores!) emit ZERO duplicate CyberCores and
  ;;     advance cleanly to Natural `nexus`; once CyberCore appears and is later destroyed,
  ;;     Protoss immediately rebuilds it!
  (define st-w71-cyb (make-macro-engine-state))
  (define (mk-cyb-tick fr mins cyb-tot)
    (mk-step-input #:frame fr #:race 'Protoss #:enemy-race 'Terran
                   #:minerals mins #:gas 60 #:supply-used 21 #:supply-cap 31
                   #:mineral-harvesters 17 #:gas-harvesters 3
                   #:ready-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 1)
                   #:total-bldgs (if (> cyb-tot 0)
                                     (hasheq 'nexus 2 'pylon 2 'gateway 1 'assimilator 1 'cybernetics-core cyb-tot)
                                     (hasheq 'nexus 2 'pylon 2 'gateway 1 'assimilator 1))
                   #:open-slots (hasheq 'townhall-any 0 'gateway 0 'worker 20)
                   #:units (hasheq 'probe 20 'zealot 1)
                   #:owm (mk-owm-summary #:frame fr #:enemy-race 'Terran #:confirmed-bases 1
                                         #:est-workers 19 #:believed-army-sup 2 #:believed-army-val 100 #:imminent-sup 0)))
  (define (cyber-build-cnt out)
    (for/sum ([o (in-list (macro-step-output-orders out))]
              #:when (and (eq? (macro-order-kind o) 'build)
                          (eq? (macro-order-sym o) 'cybernetics-core)))
      (macro-order-count o)))
  (define out-cyb-t1 (step-macro-engine! st-w71-cyb (mk-cyb-tick 1900 220 0)))
  (define out-cyb-t2 (step-macro-engine! st-w71-cyb (mk-cyb-tick 1916 240 0)))
  (define out-cyb-t3 (step-macro-engine! st-w71-cyb (mk-cyb-tick 1932 260 0)))
  (define out-cyb-t4 (step-macro-engine! st-w71-cyb (mk-cyb-tick 1948 280 0)))
  (check-true (and (= (cyber-build-cnt out-cyb-t1) 1)
                   (= (cyber-build-cnt out-cyb-t2) 0)
                   (= (cyber-build-cnt out-cyb-t3) 0)
                   (= (cyber-build-cnt out-cyb-t4) 0)
                   (not (reservations-have-sym? (macro-step-output-reservations out-cyb-t2) 'cybernetics-core)))
              (format "w71-l3-1a: Multi-tick Probe transit emits 1 CyberCore on tick 1 and 0 duplicate CyberCore orders/reservations on ticks 2..4 (t1=~a t2=~a/~a)"
                      (map macro-order-sym (macro-step-output-orders out-cyb-t1))
                      (map macro-order-sym (macro-step-output-orders out-cyb-t2))
                      (macro-step-output-reservations out-cyb-t2)))
  ;; Once footprint appears (`cyb-tot = 1`) and is later destroyed (`cyb-tot = 0`), latch is already cleared so rebuild fires immediately!
  (void (step-macro-engine! st-w71-cyb (mk-cyb-tick 2000 180 1)))
  (define out-cyb-rebuild (step-macro-engine! st-w71-cyb (mk-cyb-tick 2040 220 0)))
  (check-equal? (cyber-build-cnt out-cyb-rebuild) 1
                "w71-l3-1b: After CyberCore footprint appears and is destroyed, latch clears so Protoss rebuilds CyberCore immediately")

  ;; (2) End-to-end 3-base 54-worker `< 150M` post-Step-6 backbone facility reservation (`sav=barracks` / `sav=gateway`)!
  (define st-w71-bb-t (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w71-bb-t #t)
  (define out-w71-bb-t
    (step-macro-engine!
     st-w71-bb-t
     (mk-step-input #:frame 11424 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 95 #:gas 40 #:supply-used 118 #:supply-cap 162
                    #:mineral-harvesters 42 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 15 'refinery 4
                                          'barracks 5 'barracks-reactor 3 'barracks-techlab 2
                                          'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                          'ghost-academy 1 'engineering-bay 2 'armory 2)
                    #:total-bldgs (hasheq 'orbital-command 3 'command-center 1 'supply-depot 15 'refinery 4
                                          'barracks 5 'barracks-reactor 3 'barracks-techlab 2
                                          'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                          'ghost-academy 1 'engineering-bay 2 'armory 2)
                    #:open-slots (hasheq 'townhall-any 0 'barracks-reactor 0 'barracks-techlab 0 'barracks-techlab-research 0
                                         'factory-techlab 0 'starport-reactor 0 'engineering-bay 0 'armory 0 'worker 54)
                    #:units (hasheq 'scv 54 'marine 24 'marauder 6 'siege-tank 3 'medivac 4)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells
                                            terran-infantry-weapons-1 terran-infantry-armor-1
                                            terran-infantry-weapons-2 terran-infantry-armor-2)
                    #:owm (mk-owm-summary #:frame 11424 #:enemy-race 'Zerg #:confirmed-bases 3
                                          #:est-workers 56 #:believed-army-sup 50 #:believed-army-val 3200
                                          #:known-units (hasheq 'roach 10 'hydralisk 10 'zergling 16)))))
  (define st-w71-bb-p (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w71-bb-p #t)
  (define out-w71-bb-p
    (step-macro-engine!
     st-w71-bb-p
     (mk-step-input #:frame 11424 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 95 #:gas 40 #:supply-used 118 #:supply-cap 162
                    #:mineral-harvesters 42 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 15 'assimilator 4 'warp-gate 6
                                          'cybernetics-core 1 'robotics-facility 1 'robotics-bay 1
                                          'twilight-council 1 'forge 2)
                    #:open-slots (hasheq 'townhall-any 0 'warp-gate 0 'robotics-facility 0
                                         'robotics-bay 0 'twilight-council 0 'forge 0 'worker 54)
                    #:units (hasheq 'probe 54 'zealot 10 'stalker 8 'immortal 3 'colossus 2)
                    #:researched-upgrades '(warp-gate-research charge blink extended-thermal-lance
                                            protoss-ground-weapons-1 protoss-ground-armor-1
                                            protoss-ground-weapons-2 protoss-ground-armor-2)
                    #:owm (mk-owm-summary #:frame 11424 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:est-workers 56 #:believed-army-sup 50 #:believed-army-val 3200
                                          #:known-units (hasheq 'marine 18 'marauder 6 'siege-tank 2 'medivac 2)))))
  (check-true (and (reservations-have-sym? (macro-step-output-reservations out-w71-bb-t) 'barracks)
                   (reservations-have-sym? (macro-step-output-reservations out-w71-bb-p) 'gateway))
              (format "w71-l3-2: 3b/54w Terran (5 Rax) & Protoss (6 Gates) at 95M reserve sav=barracks & sav=gateway end-to-end (resvT=~a resvP=~a)"
                      (macro-step-output-reservations out-w71-bb-t)
                      (macro-step-output-reservations out-w71-bb-p))))

(printf "[MACRO_ENGINE_TESTS] ~a passed, ~a failed\n" *macro-test-passed* *macro-test-failed*)
(when (> *macro-test-failed* 0)
  (exit 1))
(printf "ALL MACRO ENGINE TESTS PASSED (1,000 fuzz + stoichiometry + <2% supply + 15-cell counter matrix + BO + 24 econ + sim fault-injection)!\n")
