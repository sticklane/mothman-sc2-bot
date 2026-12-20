#lang racket/base

;; =============================================================================
;; Wave 41 Counter-Comp Solver, Infra Scaler, Expand Governor & OC Scan Policy
;; Regression Suite (`tests/counter-comp-solver-test.rkt`)
;; =============================================================================

(require rackunit
         (only-in racket/set set-add!)
         racket/list
         racket/math
         "../builds/schema.rkt"
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/neural/goal-cortex.rkt"
         "../lib/plan/macro-ability-policy.rkt"
         "../lib/plan/endgame-supply-cycling.rkt"
         "../lib/macro/macro-types.rkt"
         "../lib/macro/tech-dag.rkt"
         "../lib/macro/resource-ledger.rkt"
         "../lib/macro/worker-and-expand-governor.rkt"
         "../lib/macro/counter-comp-solver.rkt"
         "../lib/macro/infra-scaler.rkt"
         "../lib/macro/engine.rkt")

(define *cc-test-passed* 0)
(define *cc-test-failed* 0)
(define *orig-check-around* (current-check-around))
(current-check-around
 (lambda (chk)
   (with-handlers ([exn:test:check?
                    (lambda (e)
                      (set! *cc-test-failed* (add1 *cc-test-failed*))
                      (*orig-check-around* (lambda () (raise e))))]
                   [exn:fail?
                    (lambda (e)
                      (set! *cc-test-failed* (add1 *cc-test-failed*))
                      (raise e))])
     (chk)
     (set! *cc-test-passed* (add1 *cc-test-passed*)))))

;; -----------------------------------------------------------------------------
;; Test Fixture Builders
;; -----------------------------------------------------------------------------

(define (mk-step-input
         #:frame [frame 9000]
         #:race [race 'Terran]
         #:enemy-race [enemy-race 'Protoss]
         #:minerals [minerals 300]
         #:gas [gas 150]
         #:supply-used [supply-used 90]
         #:supply-cap [supply-cap 130]
         #:pending-supply [pending-supply 0]
         #:larva-count [larva-count 4]
         #:mineral-harvesters [mineral-harvesters 38]
         #:gas-harvesters [gas-harvesters 12]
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
   frame race enemy-race minerals gas supply-used supply-cap pending-supply
   larva-count mineral-harvesters gas-harvesters ready-bldgs
   (or total-bldgs ready-bldgs) units produced-units researched-upgrades
   pending-upgrades open-slots slot-next-free-sec in-progress-etas-sec
   physical-refusals perception owm override-playbook anchors-xy))

(define (mk-owm-summary
         #:frame [frame 9000]
         #:enemy-race [enemy-race 'Terran]
         #:confirmed-bases [confirmed-bases 3]
         #:confirmed-geysers [confirmed-geysers 4]
         #:happy-bases [happy-bases 3]
         #:est-workers [est-workers 50]
         #:workers-killed [workers-killed 0]
         #:stopped-expanding? [stopped-expanding? #f]
         #:unaccounted-min [unaccounted-min 0]
         #:unaccounted-gas [unaccounted-gas 0]
         #:believed-army-sup [believed-army-sup 40]
         #:believed-army-val [believed-army-val 2600]
         #:imminent-sup [imminent-sup 12]
         #:prod-cnt [prod-cnt 5]
         #:hidden-gas-risk? [hidden-gas-risk? #f]
         #:req-aa? [req-aa? #f]
         #:req-det? [req-det? #f]
         #:siege-turtle-cnt [siege-turtle-cnt 0]
         #:known-units [known-units (hasheq)]
         #:known-bldgs [known-bldgs (hasheq)])
  (opponent-world-summary
   frame enemy-race confirmed-bases confirmed-geysers happy-bases est-workers
   workers-killed stopped-expanding? #f #f #f
   3000 1200 1400 700 200 0 0
   believed-army-sup believed-army-val unaccounted-min unaccounted-gas
   believed-army-sup believed-army-val imminent-sup prod-cnt
   hidden-gas-risk? req-aa? req-det? #f #f 0 siege-turtle-cnt
   known-units known-bldgs))

(define (mk-fp-unit tag sym x y
                    #:hp [hp 150.0]
                    #:max-hp [max-hp 150.0]
                    #:progress [progress 1.0]
                    #:orders [orders '()]
                    #:vespene [vespene #f])
  (define h0
    (hash 'tag tag 'type sym 'unit-type sym 'x x 'y y
          'hp hp 'health hp 'max-hp max-hp 'health-max max-hp
          'build-progress progress 'orders orders))
  (if vespene (hash-set h0 'vespene-contents vespene) h0))

(define (orders-have-sym? orders sym)
  (not (not (findf (lambda (o) (eq? (macro-order-sym o) sym)) orders))))

(define (reservations-have-sym? resvs sym)
  (not (not (findf (lambda (rv) (eq? (ledger-request-id (ledger-reservation-req rv)) sym)) resvs))))

(test-case "ZvT protects an opening Warren against mass Reapers only with a local guard"
  (define opening
    (ledger-request 'roach-warren 'bo 'T1-core 'build 150 0 0 'worker 0.0 1 (cons 28 31) 'bo-step))
  (define (defend ling-x reapers)
    (define fp
      (build-frame-perception
       4128
       (append (for/list ([i 2]) (mk-fp-unit (+ 1 i) 'queen 35 32))
               (for/list ([i 7]) (mk-fp-unit (+ 10 i) 'zergling ling-x 32)))
       (list (mk-fp-unit 211 'hatchery 32 32) (mk-fp-unit 212 'hatchery 52 32))
       (for/list ([i reapers]) (mk-fp-unit (+ 300 i) 'reaper 72 (+ 32 i)))
       '() #:race 'Zerg))
    (define in
      (mk-step-input #:frame 4128 #:race 'Zerg #:enemy-race 'Terran #:perception fp
                     #:minerals 130 #:gas 60 #:supply-used 28 #:supply-cap 44 #:larva-count 2
                     #:mineral-harvesters 18 #:gas-harvesters 3
                     #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1 'spine-crawler 1)
                     #:open-slots (hasheq 'worker 21 'larva 2)
                     #:units (hasheq 'drone 21 'queen 2 'zergling 7)
                     #:researched-upgrades '(metabolic-boost)
                     #:owm (mk-owm-summary #:frame 4128 #:enemy-race 'Terran #:confirmed-bases 1
                                           #:believed-army-sup reapers #:believed-army-val (* 100 reapers)
                                           #:imminent-sup reapers #:known-units (hasheq 'reaper reapers))))
    (define ledger (make-resource-ledger in))
    (ledger-reserve! ledger opening)
    (set-ledger-crisis-preempt?! ledger #t)
    (run-counter-comp-solver! (make-macro-engine-state) ledger in #f
                              (worker-expand-plan 'defend-rush 24 1 6.0 12.0 0.0 #f 0.0 #f))
    (for/list ([rv (in-list (resource-ledger-reservations ledger))]
               #:when (eq? (ledger-request-id (ledger-reservation-req rv)) 'roach-warren))
      (ledger-reservation-req rv)))
  (check-equal? (defend 39 4) (list (struct-copy ledger-request opening [tier 'T0-survival])))
  (check-equal? (defend 99 4) (list opening))
  (check-equal? (defend 39 1) (list opening)))

(let ()
  ;; Opening with two established mineral lines and a new third Hatchery.
  ;; Each extra Spore also consumes a Drone. Exercise both ledger outcomes.
  (define (opening spores miners enemy #:bank [bank 100] #:pending [pending 0])
    (define st (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st #t)
    (define hidden? (eq? enemy 'hidden))
    (define ready (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1 'extractor 2 'spore-crawler spores))
    (define summary
      (mk-owm-summary #:frame 6400 #:enemy-race 'Protoss #:confirmed-bases (if hidden? 1 2)
                      #:believed-army-sup 10 #:believed-army-val 500 #:imminent-sup 3
                      #:req-det? (or hidden? (eq? enemy 'shrine)) #:hidden-gas-risk? hidden?
                      #:unaccounted-gas (if hidden? 400 0) #:stopped-expanding? hidden?
                      #:req-aa? (and (memq enemy '(oracle stargate)) #t)
                      #:known-bldgs (case enemy
                                      [(stargate oracle) (hasheq 'stargate 1)]
                                      [(shrine) (hasheq 'dark-shrine 1)]
                                      [else (hasheq)])
                      #:known-units (if (eq? enemy 'oracle) (hasheq 'oracle 1) (hasheq 'stalker 2))))
    (step-macro-engine!
     st (mk-step-input #:frame 6400 #:race 'Zerg #:enemy-race 'Protoss
                       #:minerals bank #:gas 40 #:supply-used (+ miners 24) #:supply-cap 68 #:larva-count 5
                       #:mineral-harvesters miners #:gas-harvesters 6
                       #:ready-bldgs ready #:total-bldgs (hash-set ready 'spore-crawler (+ spores pending))
                       #:units (hasheq 'drone (+ miners 6) 'queen 4 'zergling 8 'roach 3 'overlord 7)
                       #:owm summary)))
  (define (claims-spore? out)
    (or (orders-have-sym? (macro-step-output-orders out) 'spore-crawler)
        (reservations-have-sym? (macro-step-output-reservations out) 'spore-crawler)))
  (define limited (opening 2 21 'stargate #:bank 75))
  (check-false (claims-spore? limited) "An unstaffed third line can wait for its Spore")
  (check-true (orders-have-sym? (macro-step-output-orders limited) 'drone)
              "Keep making Drones before spreading precautionary coverage")
  (check-false (claims-spore? (opening 1 21 'stargate #:pending 1)))
  (check-false (claims-spore? (opening 2 21 'hidden #:bank 45)))
  (check-true (claims-spore? (opening 0 21 'hidden)))
  (check-true (claims-spore? (opening 1 21 'stargate)))
  (check-false (claims-spore? (opening 2 21 'stargate #:bank 225)))
  (check-true (claims-spore? (opening 2 33 'stargate #:bank 225)))
  (for ([enemy '(oracle shrine)])
    (check-true (orders-have-sym? (macro-step-output-orders (opening 2 21 enemy)) 'spore-crawler)
                (format "Protect a third line immediately against ~a" enemy))))

(let ()
  ;; An idle Reactor can start a Viking against the observed fleet before
  ;; a future upgrade helps. Use a complete macro step to test competition.
  (define (step #:ships [ships 1] #:vikings [vikings 1] #:slots [slots 2]
                #:minerals [minerals 400] #:gas [gas 268] #:armory [armory 0])
    (define st (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st #t)
    (define obs
      (mk-owm-summary #:frame 7600 #:enemy-race 'Terran #:confirmed-bases 1 #:req-aa? #t
                      #:believed-army-sup (* 6 ships) #:believed-army-val (* 700 ships)
                      #:known-units (if (zero? ships) (hasheq) (hasheq 'battlecruiser ships))
                      #:known-bldgs (hasheq 'starport 1 'starport-techlab 1 'fusion-core 1)))
    (define in
      (mk-step-input
       #:frame 7600 #:race 'Terran #:enemy-race 'Terran
       #:minerals minerals #:gas gas #:supply-used 46 #:supply-cap 70
       #:mineral-harvesters 27 #:gas-harvesters 6
       #:ready-bldgs (hasheq 'command-center 1 'orbital-command 1 'supply-depot 5
                             'barracks 3 'barracks-techlab 1 'barracks-reactor 1
                             'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                             'engineering-bay 1 'refinery 2 'missile-turret 1 'armory armory)
       #:open-slots (hasheq 'barracks 4 'barracks-reactor 2 'barracks-techlab 1
                            'barracks-naked 1 'factory 1 'factory-techlab 1
                            'starport slots 'starport-reactor slots 'worker 33)
       #:units (hasheq 'scv 33 'marine 3 'viking-fighter vikings 'siege-tank 2)
       #:owm obs))
    (step-macro-engine! st in))
  (define (count-vikings out)
    (for/sum ([o (in-list (macro-step-output-orders out))]
              #:when (eq? (macro-order-sym o) 'viking-fighter))
      (check-equal? (macro-order-producer-slot o) 'starport-reactor)
      (macro-order-count o)))
  (for ([slots '(1 2)])
    (define tight (step #:slots slots))
    (check-equal? (count-vikings tight) 1)
    (check-false (orders-have-sym? (macro-step-output-orders tight) 'stimpack)))
  (check-equal? (count-vikings (step #:gas 75)) 1)
  (check-equal? (count-vikings (step #:gas 74)) 0)
  (define funded (step #:ships 2 #:minerals 750))
  (check-true (positive? (count-vikings funded)))
  (check-true (orders-have-sym? (macro-step-output-orders funded) 'stimpack))
  (define heavy (step #:ships 2 #:armory 1 #:minerals 750))
  (check-true (orders-have-sym? (macro-step-output-orders heavy) 'thor))
  (check-equal? (count-vikings (step #:ships 2 #:armory 1 #:gas 75)) 1)
  ;; A Fusion Core alone, a covered threat or a busy Starport releases
  ;; the minerals for research, even with the same AA warning.
  (for ([released (list (step #:ships 0) (step #:vikings 4) (step #:slots 0))])
    (check-equal? (count-vikings released) 0)
    (check-true (orders-have-sym? (macro-step-output-orders released) 'stimpack))))

(let ()
  ;; Hold the cached scores constant while fresh observations change.
  ;; An empty parent pool exercises seeding separately from morph orders.
  (define (plan observed lings)
    (define input
      (mk-step-input #:race 'Zerg #:enemy-race 'Protoss #:minerals 1500 #:gas 800
                     #:larva-count 8 #:supply-used 68 #:supply-cap 130
                     #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'baneling-nest 1
                                           'roach-warren 1 'extractor 4)
                     #:open-slots (hasheq 'larva 8 'zergling lings 'worker 50)
                     #:units (hasheq 'drone 50 'queen 4 'roach 3 'zergling lings)
                     #:owm (mk-owm-summary #:enemy-race 'Protoss #:known-units observed)))
    (define ledger (make-resource-ledger input))
    (define out
      (run-counter-comp-solver!
       (make-macro-engine-state) ledger input #f
       (worker-expand-plan 'defend-rush 50 2 42.0 12.0 0.0 #f 0.0 #f)
       #:comp-memo-box (box (vector (hasheq 'zealot 13.0 'stalker 7.0)
                                    (hasheq 'baneling 1.0 'roach 0.5) 0.0))))
    (values (counter-comp-outcome-comp-mix out) (ledger-committed-requests ledger)))
  (define (morph? req) (eq? (ledger-request-id req) 'baneling))
  (define (seed? req)
    (and (eq? (ledger-request-id req) 'zergling)
         (eq? (ledger-request-reason req) 'morph-parent-feed)))
  (for ([lings '(0 8)])
    (define-values (mix orders) (plan (hasheq 'stalker 17 'adept 2 'immortal 1) lings))
    (check-false (hash-has-key? mix 'baneling))
    (check-= (for/sum ([v (in-hash-values mix)]) v) 1.0 1e-6)
    (check-false (ormap morph? orders))
    (check-false (ormap seed? orders))
    (define-values (wave wave-orders) (plan (hasheq 'zealot 13 'stalker 7) lings))
    (check-true (positive? (hash-ref wave 'baneling 0.0)))
    (check-true (ormap (if (zero? lings) seed? morph?) wave-orders))))

(let ()
  (define (bio enemy mrd reactor #:marines [marines 14] #:minerals [minerals 1100]
               #:gas [gas 680] #:bare [bare 0] #:labs [labs 2])
    (define st (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st #t)
    (define input
      (mk-step-input #:frame 13440 #:race 'Terran #:enemy-race 'Terran
                     #:minerals minerals #:gas gas #:supply-used (+ 70 marines (* mrd 2) (* 6 3)) #:supply-cap 200
                     #:mineral-harvesters 48 #:gas-harvesters 12
                     #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 1 'supply-depot 18 'refinery 4
                                           'barracks (+ 5 bare) 'barracks-reactor 3 'barracks-techlab 2
                                           'factory 2 'factory-techlab 2 'starport 1 'starport-reactor 1
                                           'engineering-bay 2 'armory 1)
                     #:open-slots (hasheq 'townhall-any 0 'barracks-reactor reactor 'barracks-techlab labs 'barracks-naked bare
                                          'factory-techlab 0 'starport-reactor 0 'engineering-bay 0 'armory 0 'worker 60)
                     #:units (hasheq 'scv 60 'marine marines 'marauder mrd 'siege-tank 6 'medivac 5)
                     #:researched-upgrades '(stimpack combat-shield concussive-shells
                                             terran-infantry-weapons-1 terran-infantry-armor-1
                                             terran-infantry-weapons-2 terran-infantry-armor-2)
                     #:owm (mk-owm-summary #:frame 13440 #:enemy-race 'Terran #:confirmed-bases 4
                                           #:believed-army-sup 80 #:believed-army-val 4500
                                           #:known-units enemy)))
    (step-macro-engine! st input))
  (define (barracks-orders out)
    (for/list ([o (in-list (macro-step-output-orders out))]
               #:when (memq (macro-order-sym o) '(marine marauder)))
      (list (macro-order-sym o) (macro-order-producer-slot o) (macro-order-count o))))
  (define light (hasheq 'marine 30))
  (define (orders enemy n r #:bare [bare 0] #:minerals [m 1100])
    (barracks-orders (bio enemy n r #:bare bare #:minerals m)))
  (check-equal? (orders (hasheq 'marine 6) 21 1)
                '((marine barracks-reactor 1) (marine barracks-techlab 2))
                "Only a few Marines are known while most enemy spending is unseen")
  (check-equal? (for/sum ([o (in-list (macro-step-output-orders (bio light 24 1 #:marines 29)))]
                          #:when (eq? (macro-order-sym o) 'marine))
                  (macro-order-count o))
                1 "Stop when the Reactor alone fills the target")
  (check-equal? (orders light 24 1)
                '((marine barracks-reactor 1) (marine barracks-techlab 2))
                "Fill the Marine deficit instead of adding a surplus Marauder")
  (check-equal? (orders light 24 1 #:bare 3 #:minerals 1500)
                '((marine barracks-reactor 1) (marine barracks-naked 1) (marine barracks-techlab 2))
                "One Marine target spans Reactor, bare Barracks and Tech Lab")
  (check-equal? (orders light 24 0) '((marine barracks-techlab 2))
                "A single Barracks type only fills once")
  (check-equal? (orders light 24 1 #:minerals 450) '((marine barracks-reactor 1))
                "No extra orders when the ledger cannot afford the next Marine")
  (define armored (hasheq 'marauder 15 'siege-tank 6))
  ;; Match 5208037 at 9:31 had 176 minerals and 3 gas. Vary the free
  ;; queues independently. After the Refinery, two Marines fit the budget.
  (define (tight reactor #:labs [labs 2] #:minerals [m 176] #:gas [gas 3])
    (barracks-orders (bio armored 0 reactor #:minerals m #:gas gas #:labs labs)))
  (check-equal? (tight 0) '((marine barracks-techlab 2)))
  (check-equal? (tight 1) '((marine barracks-reactor 1) (marine barracks-techlab 1))
                "Opening one Reactor queue must not reduce the two affordable Marines")
  (check-equal? (tight 2) '((marine barracks-reactor 2)))
  (check-equal? (tight 1 #:labs 0) '((marine barracks-reactor 1)))
  (check-equal? (tight 1 #:minerals 250 #:gas 24)
                '((marine barracks-reactor 1) (marine barracks-techlab 2))
                "Both Tech Labs can fill the Marine deficit while short of Marauder gas")
  (check-equal? (tight 1 #:minerals 250 #:gas 25) '((marine barracks-reactor 1))
                "At Marauder cost, preserve the specialist priority on the second pass")
  (check-equal? (orders armored 0 1)
                '((marauder barracks-techlab 2) (marine barracks-reactor 1))
                "Armored enemies retain both Tech Labs for the required Marauders"))

(let ()
  ;; One base between waves, with Warp Gate research in progress. The
  ;; frame has no enemy units. Only the world model remembers the losses.
  (define (pool-weapons minerals gas #:waves [waves 2] #:gates [gates 2] #:open [open 1]
                        #:zealots [zealots 1] #:cannons [cannons 1]
                        #:threat [threat 0] #:ready [ready 1] #:slot [slot 1]
                        #:frame [frame 6376] #:pending [pending '(warp-gate-research)]
                        #:done [done '()] #:armor [armor? #f] #:free [free 12])
    (define model (make-opponent-world-model 'Zerg))
    (define (lings n start)
      (for/list ([i (in-range start (+ start n))])
        (hash-set (mk-fp-unit i 'zergling 37.0 33.0 #:hp 35.0 #:max-hp 35.0) 'id i)))
    (when armor? (set-add! (opponent-world-model-observed-upgrades-set model) 'zerg-ground-carapace-1))
    (define enemies (lings threat 901))
    (for ([i (in-range (add1 waves))])
      (define start (+ 801 (* 8 i)))
      (void (step-opponent-world-model!
             model (hash 'frame (- frame (* (- waves i) 448)) 'our-race 'Protoss 'enemy-race 'Zerg
                         'enemy-units (if (= i waves) enemies (lings 8 start))
                         'dead-unit-tags (if (zero? i) '() (range (- start 8) start))))))
    (define fp
      (build-frame-perception
       frame (append (for/list ([i (in-range zealots)]) (mk-fp-unit (+ i 50) 'zealot 34.0 34.0))
                     (list (mk-fp-unit 60 'adept 33.0 35.0)))
       (append (list (mk-fp-unit 100 'nexus 32.0 32.0))
               (if (zero? cannons) '() (list (mk-fp-unit 102 'photon-cannon 36.0 36.0))))
       enemies '() #:race 'Protoss))
    (define st (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st #t)
    (define used (+ 21 (* 2 (+ zealots 1))))
    (define input
      (mk-step-input #:frame frame #:race 'Protoss #:enemy-race 'Zerg
                     #:minerals minerals #:gas gas #:supply-used used #:supply-cap (+ used free)
                     #:mineral-harvesters 16 #:gas-harvesters 5
                     #:ready-bldgs (hasheq 'nexus 1 'pylon 3 'gateway gates 'photon-cannon cannons
                                           'cybernetics-core 1 'forge ready 'assimilator 2)
                     #:open-slots (hasheq 'gateway open 'forge slot 'worker 21)
                     #:units (hasheq 'probe 21 'zealot zealots 'adept 1)
                     #:pending-upgrades pending #:researched-upgrades done
                     #:perception fp #:owm model))
    (macro-step-output-orders (step-macro-engine! st input)))
  (define up 'protoss-ground-weapons-1)
  (define (has? orders sym) (orders-have-sym? orders sym))
  (define exact-bank (pool-weapons 200 100))
  (check-equal? (map macro-order-sym exact-bank) (list 'zealot up))
  (define rich (pool-weapons 600 100))
  (for ([id (list 'nexus 'zealot up)])
    (check-true (has? rich id) "Expand as well when all three orders are funded"))
  (define busy (pool-weapons 285 277 #:open 0))
  (check-true (has? busy up))
  (check-false (has? busy 'zealot))
  (check-true (has? (pool-weapons 285 277 #:pending '() #:done '(warp-gate-research)) up))
  (define breach (pool-weapons 285 277 #:threat 10))
  (check-true (has? breach 'zealot))
  (for ([orders (list breach (pool-weapons 199 100) (pool-weapons 200 99)
                      (pool-weapons 285 277 #:waves 1)
                      (pool-weapons 285 277 #:frame 7800)
                      (pool-weapons 285 277 #:armor #t)
                      (pool-weapons 285 277 #:gates 1)
                      (pool-weapons 285 277 #:zealots 0)
                      (pool-weapons 285 277 #:cannons 0)
                      (pool-weapons 285 277 #:slot 0)
                      (pool-weapons 285 277 #:ready 0)
                      (pool-weapons 285 277 #:free 1)
                      (pool-weapons 285 277 #:pending '())
                      (pool-weapons 285 277 #:pending (list 'warp-gate-research up))
                      (pool-weapons 285 277 #:done (list up)))])
    (check-false (has? orders up))
    (check-false (ormap (lambda (o) (eq? (macro-order-reason o) 'ling-wave-zealot)) orders))))

(let ()
  ;; The first warp-ins must compete with expansion and tech through the ledger.
  (define (wave-orders #:stalkers [stalkers 3] #:gates [gates 3] #:enemy [attackers 4]
                       #:slots [slots 1] #:bases [bases 2] #:their-bases [theirs 2]
                       #:robo [robo 1] #:air [air 0] #:det [det? #f]
                       #:gas [gas 100] #:minerals [minerals 250] #:free [free 16]
                       #:upgrades [upgs '(warp-gate-research)] #:refusals [refusals #f])
    (define st (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st #t)
    (define ow (mk-owm-summary #:frame 6200 #:enemy-race 'Protoss #:confirmed-bases theirs
                               #:believed-army-sup 14 #:believed-army-val 1300 #:req-det? det?
                               #:known-bldgs (hasheq 'gateway gates 'nexus theirs)
                               #:known-units (hasheq 'stalker attackers 'zealot 1)))
    (define out
      (step-macro-engine!
       st (mk-step-input #:frame 6200 #:race 'Protoss #:enemy-race 'Protoss #:owm ow
                         #:minerals minerals #:gas gas #:supply-used 54 #:supply-cap (+ 54 free)
                         #:mineral-harvesters 28 #:gas-harvesters 9
                         #:ready-bldgs (hasheq 'nexus bases 'pylon 5 'warp-gate 3 'stargate air
                                               'robotics-facility robo 'cybernetics-core 1)
                         #:units (hasheq 'probe 37 'stalker stalkers 'sentry 1 'zealot 2 'immortal 1)
                         #:open-slots (hasheq 'warp-gate slots 'gateway slots 'robotics-facility 0)
                         #:physical-refusals refusals #:researched-upgrades upgs)))
    (filter (lambda (o) (eq? (macro-order-reason o) 'pvp-gateway-wave))
            (macro-step-output-orders out)))
  (define response (wave-orders))
  (check-equal? (map macro-order-kind response) '(warp-in-batch))
  (check-equal? (map macro-order-sym response) '(stalker))
  (check-equal? (map macro-order-producer-slot response) '(warp-gate))
  (check-equal? (map macro-order-count response) '(1))
  (check-equal? (wave-orders #:gates 1) '() "One Gateway cannot reinforce the wave")
  (check-equal? (wave-orders #:gates 2 #:enemy 3) '() "Six defenders cover four attackers and two reinforcements")
  (check-equal? (length (wave-orders #:gates 2 #:enemy 4)) 1 "A fifth attacker creates a shortfall")
  (check-equal? (length (wave-orders #:gates 3 #:enemy 3)) 1 "A third Gate creates a shortfall")
  (check-equal? (wave-orders #:enemy 2) '() "Buildings alone are insufficient")
  (check-equal? (wave-orders #:stalkers 5) '() "Existing defenders cover the wave")
  (check-equal? (wave-orders #:slots 0) '() "Respect Warp Gate cooldowns")
  (check-equal? (wave-orders #:upgrades '()) '() "Warp Gate must be researched")
  (check-equal? (wave-orders #:bases 3) '())
  (check-equal? (wave-orders #:their-bases 3) '())
  (check-equal? (wave-orders #:air 1) '())
  (check-equal? (wave-orders #:robo 0) '())
  (check-equal? (wave-orders #:det #t) '() "Protect detection")
  (check-equal? (wave-orders #:gas 49) '())
  (check-equal? (wave-orders #:minerals 124) '())
  (check-equal? (wave-orders #:free 1) '())
  (check-equal? (wave-orders #:refusals (hasheq 'stalker 6300)) '()))

(let ()
  ;; A staffed Factory with a Tech Lab can replace the mobile screen
  ;; between waves without changing the long term army mix.
  (define (flame-orders #:lings [lings 24] #:roaches [roaches 0] #:tanks [tanks 2]
                        #:armory [armory 0] #:flames [flames 2] #:slots [slots 1]
                        #:queued [queued? #f] #:blue [blue? #f] #:spire [spire? #f]
                        #:perception [fp #f] #:model [model #f] #:frame [frame 7300])
    (define st (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st #t)
    (define ow
      (or model
          (mk-owm-summary #:frame frame #:enemy-race 'Zerg #:confirmed-bases 2
                          #:believed-army-sup (+ (* 0.5 lings) (* 2 roaches))
                          #:believed-army-val (+ (* 25 lings) (* 100 roaches))
                          #:known-bldgs (if spire? (hasheq 'spire 1) (hasheq))
                          #:known-units (hasheq 'zergling lings 'roach roaches))))
    (define out
      (step-macro-engine!
       st (mk-step-input #:frame frame #:race 'Terran #:enemy-race 'Zerg #:owm ow #:perception fp
                         #:minerals 400 #:gas 200 #:supply-used 66 #:supply-cap 100
                         #:mineral-harvesters 26 #:gas-harvesters 6
                         #:ready-bldgs (hasheq 'orbital-command 2 'barracks 2 'barracks-techlab 1
                                               'barracks-reactor 1 'factory slots 'factory-techlab slots
                                               'supply-depot 8 'refinery 2 'armory armory)
                         #:units (hasheq 'scv 32 'marine 18 'hellion flames 'siege-tank tanks 'widow-mine 1)
                         #:open-slots (hasheq 'factory-techlab slots)
                         #:researched-upgrades (if blue? '(infernal-pre-igniter) '())
                         #:in-progress-etas-sec (if queued? (hasheq 'hellion 10.0) (hasheq)))))
    (for/sum ([o (in-list (macro-step-output-orders out))] #:when (eq? (macro-order-sym o) 'hellion))
      (macro-order-count o)))
  (define model (make-opponent-world-model 'Zerg))
  (define (wave frame first count dead)
    (void (step-opponent-world-model!
           model (hash 'frame frame 'our-race 'Terran 'enemy-race 'Zerg
                       'enemy-units (for/list ([i (in-range first (+ first count))])
                                      (hash-set (mk-fp-unit i 'zergling 50.0 33.0 #:hp 35.0 #:max-hp 35.0) 'id i))
                       'dead-unit-tags dead))))
  (wave 4800 901 8 '())
  (wave 5300 911 8 (range 901 909))
  (wave 5800 921 8 (range 911 919))
  (define (ling-frame x)
    (build-frame-perception
     7300 '() (list (mk-fp-unit 300 'orbital-command 32.0 32.0))
     (for/list ([i (in-range 24)]) (mk-fp-unit (+ i 100) 'zergling x 33.0))
     '() #:race 'Terran))
  (check-equal? (flame-orders #:perception (ling-frame 40.0)) 1 "Cover the natural")
  (check-equal? (flame-orders #:perception (ling-frame 130.0)) 0 "No home response across the map")
  (check-equal? (flame-orders) 1 "Fill the missing Hellion on a Factory Tech Lab")
  (check-equal? (flame-orders #:slots 3) 1 "More idle slots cannot inflate the deficit")
  (check-equal? (flame-orders #:queued #t) 0 "Count a Hellion already in production")
  (check-equal? (flame-orders #:blue #t) 0 "Two upgraded Hellions cover a base Zergling")
  (check-equal? (flame-orders #:tanks 0) 0 "Preserve access to the first Tank")
  (check-equal? (flame-orders #:lings 6) 0 "An isolated small wave does not qualify")
  (check-equal? (flame-orders #:flames 3) 0 "Stop the override at the target")
  (check-equal? (flame-orders #:armory 1) 0 "Return to the planned mix once Hellbats unlock")
  (check-equal? (flame-orders #:spire #t) 0 "Leave air response intact")
  (check-equal? (flame-orders #:roaches 10) 0 "Preserve Tank production against Roaches")
  (check-equal? (flame-orders #:lings 8 #:frame 5800) 0)
  (check-equal? (owm-recent-unit-peak-count model 'zergling) 16)
  (check-equal? (flame-orders #:model model #:frame 5800) 1
                "Two earlier waves change the response to the same eight Zerglings")
  (wave 6000 931 0 (range 921 929))
  (check-equal? (flame-orders #:model model #:frame 6000) 0 "Kills alone cannot restart the response"))

;; -----------------------------------------------------------------------------
;; 1. Zerg Hive T3 Deadlock (`Ultralisk`/`Viper` 150..199G Guard, `GreaterSpire`
;;    Fortified-Siege Escalation, & `< 0.15` Combat-Air `Spire` Deferral)
;; -----------------------------------------------------------------------------

(let ()
  (define z-hive-rdy
    (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'baneling-nest 1 'roach-warren 1
            'hydralisk-den 1 'infestation-pit 1 'ultralisk-cavern 1 'spire 1
            'evolution-chamber 2 'spore-crawler 5 'extractor 8))
  (define z-hive-upgs
    '(metabolic-boost centrifical-hooks grooved-spines muscular-augments seismic-spines
      zerg-melee-weapons-1 zerg-melee-weapons-2 zerg-melee-weapons-3
      zerg-ground-armor-1 zerg-ground-armor-2 zerg-ground-armor-3
      chitinous-plating anabolic-synthesis zergling-attackspeed))
  (define owm-bio-mine-hb
    (mk-owm-summary #:frame 18000 #:enemy-race 'Terran #:confirmed-bases 5
                    #:believed-army-sup 80 #:believed-army-val 4800
                    #:known-units (hasheq 'marine 34 'hellbat 12 'widow-mine-burrowed 10 'marauder 6)))

  ;; 1a. At 210M / 180G (< 300M, [150G..199G]) with 0 Ultras: do NOT flush 180G into Hydra/Roach/Corruptor
  ;;     and reserve Ultralisk at `'T1-core` once avail-min >= 150M!
  (define st-u180 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-u180 #t)
  (define out-u180
    (step-macro-engine!
     st-u180
     (mk-step-input #:frame 18000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 210 #:gas 180 #:supply-used 136 #:supply-cap 200
                    #:larva-count 6 #:mineral-harvesters 52 #:gas-harvesters 18
                    #:ready-bldgs z-hive-rdy
                    #:open-slots (hasheq 'larva 6 'hatchery 5 'worker 70)
                    #:units (hasheq 'drone 70 'queen 6 'overlord 20 'overseer 5
                                    'zergling 20 'hydralisk 12 'roach 6 'viper 2 'ultralisk 0)
                    #:researched-upgrades z-hive-upgs
                    #:owm owm-bio-mine-hb)))
  (define ords-u180 (macro-step-output-orders out-u180))
  (define resv-u180 (macro-step-output-reservations out-u180))
  (check-true (and (not (orders-have-sym? ords-u180 'hydralisk))
                   (not (orders-have-sym? ords-u180 'roach))
                   (not (orders-have-sym? ords-u180 'corruptor))
                   (reservations-have-sym? resv-u180 'ultralisk))
              (format "w41-1a1: 210M/180G guards 200G for Ultralisk (ords=~s resv=~s)"
                      (map macro-order-sym ords-u180)
                      (map (lambda (r) (ledger-request-id (ledger-reservation-req r))) resv-u180)))

  ;; Even at 110M / 185G (< 150M), zerg-larva-flush must NOT drain 185G into Hydras/Roaches or <300M into Zerglings
  (define st-u110 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-u110 #t)
  (define out-u110
    (step-macro-engine!
     st-u110
     (mk-step-input #:frame 18000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 110 #:gas 185 #:supply-used 136 #:supply-cap 200
                    #:larva-count 6 #:mineral-harvesters 52 #:gas-harvesters 18
                    #:ready-bldgs z-hive-rdy
                    #:open-slots (hasheq 'larva 6 'hatchery 5 'worker 70)
                    #:units (hasheq 'drone 70 'queen 6 'zergling 24 'hydralisk 12 'roach 6 'viper 2 'ultralisk 0)
                    #:researched-upgrades z-hive-upgs
                    #:owm owm-bio-mine-hb)))
  (define ords-u110 (macro-step-output-orders out-u110))
  (check-true (and (not (orders-have-sym? ords-u110 'hydralisk))
                   (not (orders-have-sym? ords-u110 'roach))
                   (not (orders-have-sym? ords-u110 'corruptor))
                   (not (orders-have-sym? ords-u110 'zergling)))
              (format "w41-1a2: 110M/185G zerg-larva-flush protects 200G & 300M Ultralisk threshold (ords=~s)"
                      (map macro-order-sym ords-u110)))

  ;; Next macro step on `st-u180` once bank crosses 340M / 205G: Ultralisk #1 commits immediately!
  (define out-u320
    (step-macro-engine!
     st-u180
     (mk-step-input #:frame 18032 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 340 #:gas 205 #:supply-used 136 #:supply-cap 200
                    #:larva-count 6 #:mineral-harvesters 58 #:gas-harvesters 18
                    #:ready-bldgs (hash-set z-hive-rdy 'spine-crawler 2)
                    #:open-slots (hasheq 'larva 6 'hatchery 5 'worker 76)
                    #:units (hasheq 'drone 76 'queen 6 'overlord 20 'overseer 5
                                    'zergling 20 'hydralisk 12 'roach 6 'viper 2 'ultralisk 0)
                    #:researched-upgrades z-hive-upgs
                    #:owm owm-bio-mine-hb)))
  (check-true (orders-have-sym? (macro-step-output-orders out-u320) 'ultralisk)
              "w41-1a3: Next step at 340M/205G commits Ultralisk #1 on ready Hive + UltraliskCavern")

  ;; 1b. Viper [150G..199G] deadlock fix on ready Hive + InfestationPit (< 2 Vipers)
  (define z-viper-rdy
    (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1
            'lurker-den 1 'infestation-pit 1 'evolution-chamber 2 'extractor 8))
  (define owm-tanks
    (mk-owm-summary #:frame 15000 #:enemy-race 'Terran #:confirmed-bases 4
                    #:believed-army-sup 66 #:believed-army-val 4500
                    #:known-units (hasheq 'siege-tank-sieged 12 'marine 24)))
  (define st-v175 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-v175 #t)
  (define out-v175
    (step-macro-engine!
     st-v175
     (mk-step-input #:frame 15000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 180 #:gas 175 #:supply-used 130 #:supply-cap 180
                    #:larva-count 5 #:mineral-harvesters 46 #:gas-harvesters 16
                    #:ready-bldgs z-viper-rdy
                    #:open-slots (hasheq 'larva 5 'hatchery 4 'worker 62)
                    #:units (hasheq 'drone 62 'queen 5 'overlord 18 'overseer 4
                                    'roach 10 'hydralisk 8 'lurker 4 'viper 0)
                    #:researched-upgrades z-hive-upgs
                    #:owm owm-tanks)))
  (check-true (and (not (orders-have-sym? (macro-step-output-orders out-v175) 'hydralisk))
                   (not (orders-have-sym? (macro-step-output-orders out-v175) 'roach))
                   (reservations-have-sym? (macro-step-output-reservations out-v175) 'viper))
              "w41-1b: 180M/175G guards 200G and reserves Viper #1 at T1-core")

  ;; 1c. GreaterSpire escalation vs Ghost + SiegeTank + PlanetaryFortress line (< 0.25 enemy air)
  (define owm-ghost-pf-line
    (mk-owm-summary #:frame 19000 #:enemy-race 'Terran #:confirmed-bases 6
                    #:believed-army-sup 90 #:believed-army-val 6800 #:siege-turtle-cnt 5
                    #:known-units (hasheq 'ghost 22 'siege-tank-sieged 8 'marine 12)
                    #:known-bldgs (hasheq 'planetary-fortress 4 'missile-turret 10)))
  (define st-bl-esc (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-bl-esc #t)
  (define out-bl-esc
    (step-macro-engine!
     st-bl-esc
     (mk-step-input #:frame 19000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 450 #:gas 350 #:supply-used 140 #:supply-cap 200
                    #:larva-count 4 #:mineral-harvesters 50 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'hatchery 5 'hive 1 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'lurker-den 1 'infestation-pit 1
                                          'spire 1 'evolution-chamber 2 'extractor 8)
                    #:open-slots (hasheq 'larva 4 'spire 1 'hatchery 5 'worker 68)
                    #:units (hasheq 'drone 68 'queen 6 'overlord 20 'overseer 5
                                    'hydralisk 10 'lurker 5 'viper 2)
                    #:researched-upgrades z-hive-upgs
                    #:owm owm-ghost-pf-line)))
  (check-true (and (>= (hash-ref (macro-step-output-comp-mix out-bl-esc) 'brood-lord 0.0) 0.16)
                   (or (orders-have-sym? (macro-step-output-orders out-bl-esc) 'greater-spire)
                       (reservations-have-sym? (macro-step-output-reservations out-bl-esc) 'greater-spire)))
              "w41-1c: Hive escalates Spire -> GreaterSpire vs Ghost + SiegeTank + multi-PF line")

  ;; 1d. Low-air (< 0.15) ZvT Spire deferral before Lurkers/Ultras/Vipers are active
  (define owm-ground-zvt
    (mk-owm-summary #:frame 9500 #:enemy-race 'Terran #:confirmed-bases 3
                    #:believed-army-sup 48 #:believed-army-val 2600
                    #:known-units (hasheq 'marine 28 'siege-tank-sieged 4 'medivac 4)
                    #:known-bldgs (hasheq 'orbital-command 3 'barracks 4 'barracks-flying 1 'factory 2 'starport 1)))
  (define st-no-spire (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-no-spire #t)
  (define out-no-spire
    (step-macro-engine!
     st-no-spire
     (mk-step-input #:frame 9500 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 400 #:gas 260 #:supply-used 108 #:supply-cap 140
                    #:larva-count 4 #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'baneling-nest 1
                                          'roach-warren 1 'hydralisk-den 1 'lurker-den 1
                                          'evolution-chamber 2 'extractor 5)
                    #:open-slots (hasheq 'larva 4 'hatchery 3 'worker 52)
                    #:units (hasheq 'drone 52 'queen 4 'zergling 18 'baneling 6 'hydralisk 6 'lurker 0)
                    #:researched-upgrades '(metabolic-boost centrifical-hooks grooved-spines
                                            zerg-melee-weapons-1 zerg-ground-armor-1)
                    #:owm owm-ground-zvt)))
  (check-true (and (not (orders-have-sym? (macro-step-output-orders out-no-spire) 'spire))
                   (not (reservations-have-sym? (macro-step-output-reservations out-no-spire) 'spire)))
              "w41-1d: ZvT < 0.15 combat air defers Spire until Lurkers/Ultras/Vipers are fielded"))

;; -----------------------------------------------------------------------------
;; 2. Mobile Detector Scaling (`5..6` on `4..6+` Bases) & OC `50e` Scan Reserve
;;    + Enemy-Main Proactive Scan Suppression Once Natural Is Observed
;; -----------------------------------------------------------------------------

(let ()
  ;; 2a. Dynamic `det-role-cap` scales to 5 on 5 bases vs mass Ghosts and 6 on 6 bases vs mass Mines/Banshees
  (define owm-mass-ghosts
    (mk-owm-summary #:frame 18000 #:enemy-race 'Terran #:confirmed-bases 5 #:req-det? #t
                    #:believed-army-sup 80 #:believed-army-val 5500
                    #:known-units (hasheq 'ghost 14 'siege-tank-sieged 10)
                    #:known-bldgs (hasheq 'ghost-academy 2)))
  (define inp-5b-obs
    (mk-step-input #:frame 18000 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 500 #:gas 400 #:supply-used 150 #:supply-cap 200
                   #:mineral-harvesters 52 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'nexus 5 'pylon 16 'gateway 10 'cybernetics-core 1
                                         'robotics-facility 2 'robotics-bay 1 'twilight-council 1 'assimilator 8)
                   #:open-slots (hasheq 'robotics-facility 2 'warp-gate 8 'nexus 5 'worker 70)
                   #:units (hasheq 'probe 70 'stalker 16 'immortal 4 'colossus 3 'observer 4)
                   #:owm owm-mass-ghosts))
  (check-true (> (compute-marginal-detector-net-value inp-5b-obs #:n-det 4 #:cloak-risk 0.95) 0.0)
              "w41-2a1: 5-base Protoss vs 14 Cloaked Ghosts values 5th Observer positively")
  (check-true (< (compute-marginal-detector-net-value inp-5b-obs #:n-det 5 #:cloak-risk 0.95) 0.0)
              "w41-2a2: 5-base Protoss caps Observer role demand at 5")

  (define owm-mass-mines
    (mk-owm-summary #:frame 20000 #:enemy-race 'Terran #:confirmed-bases 6 #:req-det? #t
                    #:believed-army-sup 90 #:believed-army-val 5800
                    #:known-units (hasheq 'widow-mine-burrowed 18 'banshee 4 'marine 30)))
  (define inp-6b-ov
    (mk-step-input #:frame 20000 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 600 #:gas 450 #:supply-used 160 #:supply-cap 200
                   #:mineral-harvesters 54 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'hatchery 6 'hive 1 'spawning-pool 1 'hydralisk-den 1 'lurker-den 1 'extractor 10)
                   #:units (hasheq 'drone 72 'queen 6 'hydralisk 14 'lurker 6 'overlord 18 'overseer 5)
                   #:owm owm-mass-mines))
  (check-true (> (compute-marginal-detector-net-value inp-6b-ov #:n-det 5 #:cloak-risk 0.95) 0.0)
              "w41-2a3: 6-base Zerg vs 18 Widow Mines + 4 Banshees values 6th Overseer positively")
  (check-true (< (compute-marginal-detector-net-value inp-6b-ov #:n-det 6 #:cloak-risk 0.95) 0.0)
              "w41-2a4: 6-base Zerg caps Overseer role demand at 6")

  ;; 2b. Orbital Command >= 50e reserve (100e MULE floor) on GhostAcademy / PersonalCloaking / Nukes
  ;;     even when a Raven + 2 Missile Turrets exist (1 OC reserved on <4 OCs; 2 OCs on >=4 OCs + mass cloak/nukes)
  (define latch1 (make-macro-policy-latch))
  (define self-with-raven-turrets
    (list (macro-self-unit-info 'raven 56 60.0 60.0 8.0 #f #f #t)
          (macro-self-unit-info 'missile-turret 23 35.0 35.0 8.0 #t #f #t)
          (macro-self-unit-info 'missile-turret 23 55.0 35.0 8.0 #t #f #t)
          (macro-self-unit-info 'barracks 21 38.0 38.0 8.0 #t #f #t)))
  (define ocs-2
    (list (macro-oc-info 101 32.0 32.0 85.0)
          (macro-oc-info 102 52.0 32.0 75.0)))
  (define pol-2oc-upg
    (evaluate-terran-mule-policy
     #:latch latch1 #:loop 7000 #:ready-ocs ocs-2
     #:self-units self-with-raven-turrets #:enemy-units '()
     #:townhalls (list (macro-th-info 101 'orbital-command 32.0 32.0 #t #f)
                       (macro-th-info 102 'orbital-command 52.0 32.0 #t #f))
     #:worker-count 40 #:known-enemy-race 'Terran
     #:enemy-upgrades '(personal-cloaking)))
  (check-equal? (length (terran-mule-policy-result-proactive-scan-oc-tags pol-2oc-upg)) 1
                "w41-2b1: PersonalCloaking reserves >= 50e on 1 OC even when Raven + 2 Turrets exist")
  (check-false (terran-oc-mule-allowed? pol-2oc-upg 101 85.0)
               "w41-2b2: Reserved OC at 85e holds MULE to keep >= 50e emergency scan")

  (define latch2 (make-macro-policy-latch))
  (define ocs-4
    (list (macro-oc-info 201 32.0 32.0 95.0)
          (macro-oc-info 202 52.0 32.0 90.0)
          (macro-oc-info 203 72.0 32.0 80.0)
          (macro-oc-info 204 92.0 32.0 70.0)))
  (define pol-4oc-nuke
    (evaluate-terran-mule-policy
     #:latch latch2 #:loop 12000 #:ready-ocs ocs-4
     #:self-units self-with-raven-turrets
     #:enemy-units (list (macro-enemy-info 'ghost-academy 26 150.0 150.0 8.0 0 #f #f))
     #:townhalls '() #:worker-count 66 #:known-enemy-race 'Terran
     #:nuke-alert-active? #t))
  (check-equal? (terran-mule-policy-result-proactive-scan-oc-tags pol-4oc-nuke) '(201 202)
                "w41-2b3: >= 4 OCs with GhostAcademy + Nuke alert reserves >= 50e on top-2 OCs")

  ;; 2c. Stop blind enemy-main start-location proactive entropy scans once enemy natural/3rd is observed
  (define oc-scan (list (macro-oc-info 301 32.0 32.0 80.0)))
  (define scan-1b
    (evaluate-terran-proactive-scan-policy
     #:loop (SC2-SECONDS->FRAMES 240.0) #:ready-ocs oc-scan
     #:enemy-units (list (macro-enemy-info 'command-center 18 152.0 154.0 8.0 0 #f #f))
     #:owm-tech-entropy 1.20 #:enemy-tech-x 152.0 #:enemy-tech-y 154.0))
  (check-equal? (terran-scanner-sweep-decision-reason scan-1b) 'owm-entropy-tech-scan
                "w41-2c1: 1-base high-entropy enemy main still triggers proactive tech scan")
  (define scan-2b-obs
    (evaluate-terran-proactive-scan-policy
     #:loop (SC2-SECONDS->FRAMES 240.0) #:ready-ocs oc-scan
     #:enemy-units (list (macro-enemy-info 'command-center 18 152.0 154.0 8.0 0 #f #f)
                         (macro-enemy-info 'orbital-command 132 130.0 148.0 8.0 0 #f #f))
     #:owm-tech-entropy 1.20 #:enemy-tech-x 152.0 #:enemy-tech-y 154.0))
  (check-false (terran-scanner-sweep-decision-oc-tag scan-2b-obs)
               "w41-2c2: Observed enemy natural Orbital suppresses blind enemy-main entropy scan"))

;; -----------------------------------------------------------------------------
;; 3. TvT False Capital-Air / `viking-max-cnt` Guard + TvP 10b Capital-Air
;;    Barracks Cap, `weapon-refit` `'T1-core`, 2b `GhostAcademy` & `hellbat` Lift
;; -----------------------------------------------------------------------------

(let ()
  ;; 3a. TvT 0-BC FusionCore + unseen gas + 16 Siege Tanks must NOT latch capital air or build 5th+ Viking
  (define owm-tvt-siege
    (mk-owm-summary #:frame 14000 #:enemy-race 'Terran #:confirmed-bases 4
                    #:unaccounted-gas 450 #:hidden-gas-risk? #t
                    #:believed-army-sup 68 #:believed-army-val 5400 #:siege-turtle-cnt 8
                    #:known-units (hasheq 'siege-tank-sieged 16 'ghost 5 'marine 20)
                    #:known-bldgs (hasheq 'barracks 4 'factory 3 'starport 1 'starport-techlab 1 'fusion-core 1)))
  (define st-tvt (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-tvt #t)
  (define out-tvt
    (step-macro-engine!
     st-tvt
     (mk-step-input #:frame 14000 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 650 #:gas 350 #:supply-used 118 #:supply-cap 160
                    #:mineral-harvesters 48 #:gas-harvesters 15
                    #:ready-bldgs (hasheq 'command-center 1 'orbital-command 3 'supply-depot 12
                                          'barracks 4 'barracks-techlab 2 'barracks-reactor 2
                                          'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 1
                                          'engineering-bay 1 'armory 1 'refinery 6)
                    #:open-slots (hasheq 'barracks-techlab 2 'barracks-reactor 4 'factory-techlab 2
                                         'starport-reactor 2 'starport 1 'orbital-command 3 'worker 63)
                    #:units (hasheq 'scv 63 'marine 20 'marauder 6 'siege-tank 3 'viking-fighter 4)
                    #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1)
                    #:owm owm-tvt-siege)))
  (check-false (macro-engine-state-cap-air-latched? st-tvt)
               "w41-3a1: 16 Siege Tanks + 0 BCs blocks false FusionCore/unseen-gas capital-air latch")
  (check-false (orders-have-sym? (macro-step-output-orders out-tvt) 'viking-fighter)
               "w41-3a2: viking-max-cnt = 4 vs 0 air stops training 5th..28th Viking into 16 Siege Tanks")

  ;; 3b. TvP 8-base surge-bank-flush (2400M / 180G) vs 16 Tempests (>= 0.60 cap-air share):
  ;;     Barracks stays bounded at <= 5 AND `weapon-refit` promotes at `'T1-core` on ready FusionCore!
  (define owm-tempest-fleet
    (mk-owm-summary #:frame 22000 #:enemy-race 'Protoss #:confirmed-bases 6 #:req-aa? #t
                    #:believed-army-sup 80 #:believed-army-val 7500
                    #:known-units (hasheq 'tempest 16 'oracle 2 'zealot 4)
                    #:known-bldgs (hasheq 'stargate 3 'fleet-beacon 1 'photon-cannon 18)))
  (define st-cap-rax (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-cap-rax #t)
  (define out-cap-rax
    (step-macro-engine!
     st-cap-rax
     (mk-step-input #:frame 22000 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 2400 #:gas 180 #:supply-used 130 #:supply-cap 190
                    #:mineral-harvesters 52 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'orbital-command 4 'planetary-fortress 4 'supply-depot 18
                                          'barracks 5 'barracks-reactor 4 'barracks-techlab 1
                                          'factory 2 'factory-techlab 1 'starport 4 'starport-reactor 2
                                          'starport-techlab 2 'armory 2 'fusion-core 1 'refinery 8)
                    #:open-slots (hasheq 'fusion-core-research 1 'fusion-core 1 'starport-reactor 4
                                         'starport-techlab 2 'barracks-reactor 8 'worker 70)
                    #:units (hasheq 'scv 70 'marine 12 'viking-fighter 8 'battlecruiser 1 'thor 2)
                    #:researched-upgrades '(stimpack combat-shield terran-ship-weapons-1)
                    #:owm owm-tempest-fleet)))
  (check-false (orders-have-sym? (macro-step-output-orders out-cap-rax) 'barracks)
               "w41-3b1: >= 0.60 enemy capital-air share keeps Barracks bounded <= 5 even under 2400M surge flush")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-cap-rax) 'weapon-refit)
                  (reservations-have-sym? (macro-step-output-reservations out-cap-rax) 'weapon-refit))
              "w41-3b2: Ready FusionCore + live Battlecruiser promotes weapon-refit at T1-core")

  ;; 3c. 2-base pinned TvP (45 SCVs, 180G) unlocks GhostAcademy vs Chargelot/Archon flood
  ;;     and lifts 1-Factory 0.38x Hellbat damper when Zealot share >= 0.45
  (define owm-chargelot-flood
    (mk-owm-summary #:frame 11000 #:enemy-race 'Protoss #:confirmed-bases 3
                    #:believed-army-sup 52 #:believed-army-val 2600
                    #:known-units (hasheq 'zealot 18 'archon 2)
                    #:known-bldgs (hasheq 'gateway 8 'twilight-council 1 'templar-archive 1)))
  (define inp-2b-tvp
    (mk-step-input #:frame 11000 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 360 #:gas 180 #:supply-used 96 #:supply-cap 130
                   #:mineral-harvesters 33 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 10
                                         'barracks 5 'barracks-techlab 2 'barracks-reactor 3
                                         'factory 1 'factory-reactor 1 'starport 1 'starport-reactor 1
                                         'engineering-bay 1 'armory 1 'refinery 4)
                   #:open-slots (hasheq 'barracks-techlab 2 'barracks-reactor 6 'factory-reactor 2
                                        'starport-reactor 2 'orbital-command 2 'worker 45)
                   #:units (hasheq 'scv 45 'marine 18 'marauder 6 'medivac 2 'siege-tank 2)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells terran-infantry-weapons-1)
                   #:owm owm-chargelot-flood))
  (define ed-zealots (hasheq 'zealot 18.0 'archon 2.0))
  (define ed-stalkers (hasheq 'stalker 14.0 'archon 2.0))
  (define sc-vs-zealot (score-candidate-combat-units inp-2b-tvp ed-zealots))
  (define sc-vs-stalker (score-candidate-combat-units inp-2b-tvp ed-stalkers))
  (check-true (> (hash-ref sc-vs-zealot 'hellbat 0.0) (* 2.0 (hash-ref sc-vs-stalker 'hellbat 0.01)))
              "w41-3c1: >= 0.45 enemy Zealot share lifts 1-Factory 0.38x Hellbat damper")
  (define st-2b-ga (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-2b-ga #t)
  (define out-2b-ga (step-macro-engine! st-2b-ga inp-2b-tvp))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-2b-ga) 'ghost-academy)
                  (reservations-have-sym? (macro-step-output-reservations out-2b-ga) 'ghost-academy))
              "w41-3c2: 2-base TvP with 45 SCVs + 180G unlocks GhostAcademy without waiting for 3rd ready base"))

;; -----------------------------------------------------------------------------
;; 4. Protoss Post-Proxy Defense, Pre-Handoff `warp-gate-research`, 2b Roach-Rush
;;    `RoboticsFacility` + `ShieldBattery`, `3*r_bases` Gateways, Unescorted Proxy
;;    Exclusion, Home-Gateway `Nexus #3` Gate, TH Worker Orders & Besieged Geyser CD
;; -----------------------------------------------------------------------------

(let ()
  ;; 4a. 1-base Protoss past 210s facing 1-base 4-Rax Terran: instant T1-core `warp-gate-research`
  ;;     (even pre-handoff) + front `shield-battery` on `r-bases = 1`!
  (define owm-1b-4rax
    (mk-owm-summary #:frame 5000 #:enemy-race 'Terran #:confirmed-bases 1 #:prod-cnt 4
                    #:stopped-expanding? #t #:believed-army-sup 22 #:believed-army-val 1100
                    #:known-units (hasheq 'marine 18)
                    #:known-bldgs (hasheq 'barracks 4)))
  (define st-1b-p (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-1b-p #f)
  (define out-1b-p
    (step-macro-engine!
     st-1b-p
     (mk-step-input #:frame 5000 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 320 #:gas 85 #:supply-used 34 #:supply-cap 46 ; post-50G BO Stalker leaves 35G >= 65% of 50G WarpGateResearch (W54-P0-4B)
                    #:mineral-harvesters 16 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 3 'gateway 3 'cybernetics-core 1 'assimilator 1)
                    #:open-slots (hasheq 'cybernetics-core-research 1 'cybernetics-core 1
                                         'gateway 1 'nexus 1 'worker 19)
                    #:units (hasheq 'probe 19 'zealot 3 'stalker 3)
                    #:owm owm-1b-4rax)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-1b-p) 'warp-gate-research)
                  (reservations-have-sym? (macro-step-output-reservations out-1b-p) 'warp-gate-research))
              "w41-4a1: Ready CyberneticsCore promotes warp-gate-research at T1-core even pre-handoff")
  (check-true (orders-have-sym? (macro-step-output-orders out-1b-p) 'shield-battery)
              "w41-4a2: 1-base Protoss facing 1-base >=3-prod enemy past 210s builds front ShieldBattery")

  ;; 4b. 2-base PvZ defend-rush vs >= 5 Roaches with 1 Oracle out: RoboticsFacility + ShieldBattery ahead of VoidRay
  (define fp-pvz-rr
    (build-frame-perception
     6800
     (list (mk-fp-unit 61 'probe 32.0 32.0)
           (mk-fp-unit 62 'oracle 48.0 32.0)
           (mk-fp-unit 63 'stalker 48.0 34.0)
           (mk-fp-unit 64 'stalker 49.0 34.0))
     (list (mk-fp-unit 71 'nexus 32.0 32.0)
           (mk-fp-unit 72 'nexus 52.0 32.0)
           (mk-fp-unit 73 'gateway 36.0 36.0)
           (mk-fp-unit 74 'gateway 39.0 36.0)
           (mk-fp-unit 75 'gateway 42.0 36.0)
           (mk-fp-unit 76 'cybernetics-core 36.0 40.0)
           (mk-fp-unit 77 'stargate 32.0 40.0))
     (for/list ([i (in-range 9)])
       (mk-fp-unit (+ 900 i) 'roach (+ 68.0 (* 0.5 i)) 34.0))
     '()
     #:race 'Protoss #:minerals 280 #:vespene 160 #:supply-used 56 #:supply-cap 78))
  (define owm-pvz-roaches
    (mk-owm-summary #:frame 6800 #:enemy-race 'Zerg #:confirmed-bases 3 #:imminent-sup 24
                    #:believed-army-sup 30 #:believed-army-val 1500
                    #:known-units (hasheq 'roach 9 'zergling 14)))
  (define st-pvz-rr (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-pvz-rr #t)
  (define out-pvz-rr
    (step-macro-engine!
     st-pvz-rr
     (mk-step-input #:frame 6800 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 280 #:gas 160 #:supply-used 56 #:supply-cap 78
                    #:mineral-harvesters 30 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 5 'gateway 3 'cybernetics-core 1
                                          'stargate 1 'assimilator 2)
                    #:open-slots (hasheq 'stargate 1 'warp-gate 2 'nexus 2 'worker 36)
                    #:units (hasheq 'probe 36 'oracle 1 'stalker 4 'adept 2)
                    #:researched-upgrades '(warp-gate-research)
                    #:perception fp-pvz-rr
                    #:owm owm-pvz-roaches)))
  (check-equal? (macro-step-output-posture out-pvz-rr) 'defend-rush
                "w41-4b0: 9 Roaches approaching Natural triggers defend-rush posture")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-pvz-rr) 'void-ray)
                   (reservations-have-sym? (macro-step-output-reservations out-pvz-rr) 'void-ray))
               "w41-4b1: 2b PvZ defend-rush vs 9 Roaches with 1 Oracle holds extra VoidRay")
  (check-true (and (or (orders-have-sym? (macro-step-output-orders out-pvz-rr) 'robotics-facility)
                       (reservations-have-sym? (macro-step-output-reservations out-pvz-rr) 'robotics-facility))
                   (orders-have-sym? (macro-step-output-orders out-pvz-rr) 'shield-battery))
              "w41-4b2: 2b PvZ defend-rush vs 9 Roaches prioritizes RoboticsFacility + front ShieldBattery")

  ;; 4c1. >= 3-base protoss-tech-heavy? scales Gateways toward 3 * r-bases (8..12) instead of stalling at 6..7
  (define st-4b-gw (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-4b-gw #t)
  (define out-4b-gw
    (step-macro-engine!
     st-4b-gw
     (mk-step-input #:frame 16000 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 950 #:gas 80 #:supply-used 132 #:supply-cap 186
                    #:mineral-harvesters 50 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'nexus 4 'pylon 14 'gateway 7 'cybernetics-core 1
                                          'robotics-facility 2 'robotics-bay 1 'stargate 2
                                          'fleet-beacon 1 'twilight-council 1 'forge 2 'assimilator 6)
                    #:total-bldgs (hasheq 'nexus 5 'pylon 14 'gateway 7 'cybernetics-core 1
                                          'robotics-facility 2 'robotics-bay 1 'stargate 2
                                          'fleet-beacon 1 'twilight-council 1 'forge 2 'assimilator 6)
                    #:open-slots (hasheq 'nexus 4 'warp-gate 0 'robotics-facility 0 'stargate 0 'worker 66)
                    #:units (hasheq 'probe 66 'stalker 10 'zealot 8 'immortal 3 'colossus 2 'void-ray 3 'tempest 2)
                    #:researched-upgrades '(warp-gate-research charge blink extended-thermal-lance
                                            protoss-ground-weapons-1 protoss-ground-weapons-2 protoss-ground-weapons-3
                                            protoss-ground-armor-1 protoss-ground-armor-2 protoss-ground-armor-3
                                            protoss-shields-1 protoss-shields-2 protoss-shields-3
                                            protoss-air-weapons-1 protoss-air-weapons-2 protoss-air-weapons-3
                                            protoss-air-armor-1 protoss-air-armor-2 protoss-air-armor-3)
                    #:owm (mk-owm-summary #:frame 16000 #:enemy-race 'Terran #:confirmed-bases 4 #:req-aa? #t
                                          #:believed-army-sup 60 #:believed-army-val 4200
                                          #:known-units (hasheq 'viking-fighter 6 'siege-tank-sieged 6 'marine 20)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-4b-gw) 'gateway)
              "w41-4c1: 4-base protoss-tech-heavy? scales 8th+ Gateway toward 3 * r-bases = 12")

  ;; 4c2 & 4d1. Post-proxy Protoss with 4 unescorted center-map proxy WarpGates (> 32t) and 0 home Gateways:
  ;;            (i) blocks Nexus #3 (`target-bases <= 2`), AND (ii) builds a home Gateway at home!
  (define fp-proxy-4wg
    (build-frame-perception
     9000
     (list (mk-fp-unit 11 'probe 32.0 139.0)
           (mk-fp-unit 12 'stalker 36.0 134.0)
           (mk-fp-unit 13 'stalker 37.0 134.0)
           (mk-fp-unit 14 'immortal 38.0 134.0))
     (list (mk-fp-unit 21 'nexus 32.0 139.0)
           (mk-fp-unit 22 'nexus 50.0 128.0)
           (mk-fp-unit 23 'cybernetics-core 35.0 136.0)
           (mk-fp-unit 24 'robotics-facility 36.0 138.0)
           (mk-fp-unit 31 'warp-gate 80.0 70.0)
           (mk-fp-unit 32 'warp-gate 82.0 70.0)
           (mk-fp-unit 33 'warp-gate 80.0 73.0)
           (mk-fp-unit 34 'warp-gate 82.0 73.0))
     '() '()
     #:race 'Protoss #:minerals 530 #:vespene 200 #:supply-used 62 #:supply-cap 86))
  (define st-post-proxy (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-post-proxy #t)
  (define out-post-proxy
    (step-macro-engine!
     st-post-proxy
     (mk-step-input #:frame 9000 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 530 #:gas 200 #:supply-used 62 #:supply-cap 86
                    #:mineral-harvesters 32 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 6 'warp-gate 4 'cybernetics-core 1
                                          'robotics-facility 1 'assimilator 2)
                    #:open-slots (hasheq 'nexus 2 'warp-gate 0 'robotics-facility 0 'worker 38)
                    #:units (hasheq 'probe 38 'stalker 8 'immortal 2)
                    #:researched-upgrades '(warp-gate-research)
                    #:perception fp-proxy-4wg
                    #:anchors-xy (hasheq 'main (cons 32.0 139.0)
                                         'natural (cons 50.0 128.0)
                                         'third (cons 68.0 124.0))
                    #:owm (mk-owm-summary #:frame 9000 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:believed-army-sup 24 #:believed-army-val 1500
                                          #:known-units (hasheq 'marine 16 'marauder 4)))))
  (check-true (<= (macro-step-output-target-bases out-post-proxy) 2)
              "w41-4d1: < 2 home Gateways (only >30t proxy WarpGates) holds target-bases <= 2 (blocks Nexus #3)")
  (check-false (orders-have-sym? (macro-step-output-orders out-post-proxy) 'nexus)
               "w41-4d2: 0 home Gateways never dumps 400M into Nexus #3")
  (check-true (orders-have-sym? (macro-step-output-orders out-post-proxy) 'gateway)
              "w41-4c2: Unescorted > 32.0t proxy WarpGates do not suppress home Gateway rebuild")

  ;; 4d3. In-progress TownHall Probe orders prevent overshooting W*
  (define fp-probe-orders
    (build-frame-perception
     16000
     (for/list ([i (in-range 90)])
       (mk-fp-unit (+ 500 i) 'probe 32.0 32.0))
     (list (mk-fp-unit 401 'nexus 32.0 32.0 #:orders (list (hash 'ability-id 1006)))
           (mk-fp-unit 402 'nexus 52.0 32.0 #:orders (list (hash 'ability-id 1006)))
           (mk-fp-unit 403 'nexus 72.0 32.0 #:orders (list (hash 'ability-id 1006)))
           (mk-fp-unit 404 'nexus 92.0 32.0)
           (mk-fp-unit 405 'nexus 112.0 32.0))
     '() '()
     #:race 'Protoss #:minerals 800 #:vespene 400 #:supply-used 170 #:supply-cap 200))
  (define st-wcap (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-wcap #t)
  (define out-wcap
    (step-macro-engine!
     st-wcap
     (mk-step-input #:frame 16000 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 800 #:gas 400 #:supply-used 170 #:supply-cap 200
                    #:mineral-harvesters 72 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'nexus 5 'pylon 16 'gateway 10 'cybernetics-core 1
                                          'robotics-facility 2 'twilight-council 1 'assimilator 8)
                    #:open-slots (hasheq 'nexus 2 'warp-gate 4 'worker 90)
                    #:units (hasheq 'probe 90 'stalker 20 'immortal 6)
                    #:researched-upgrades '(warp-gate-research blink)
                    #:perception fp-probe-orders)))
  (check-false (orders-have-sym? (macro-step-output-orders out-wcap) 'probe)
               "w41-4d3: Live Probes + 3 in-progress Nexus Probe orders (>= W*) queues 0 extra Probes")

  ;; 4d4. 120s (2688f) besieged-geyser rebuild cooldown vs Sieged Tank within 15.0t
  (define st-geyser-cd (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-geyser-cd #t)
  (define th-bldgs-3b
    (list (mk-fp-unit 701 'hatchery 32.0 32.0)
          (mk-fp-unit 702 'hatchery 62.0 32.0)
          (mk-fp-unit 703 'hive 92.0 124.0)
          (mk-fp-unit 711 'extractor 26.0 32.0 #:vespene 900)
          (mk-fp-unit 712 'extractor 32.0 26.0 #:vespene 900)
          (mk-fp-unit 713 'extractor 56.0 32.0 #:vespene 900)
          (mk-fp-unit 714 'extractor 62.0 26.0 #:vespene 900)
          (mk-fp-unit 715 'extractor 86.0 124.0 #:vespene 900)))
  ;; Frame 9000: 6th extractor (tag 716 at (97.0, 128.0)) is alive
  (define fp-g-alive
    (build-frame-perception
     9000
     (list (mk-fp-unit 801 'drone 32.0 32.0))
     (append th-bldgs-3b (list (mk-fp-unit 716 'extractor 97.0 128.0 #:vespene 800)))
     (list (mk-fp-unit 901 'siege-tank-sieged 108.0 132.0 #:hp 175.0 #:max-hp 175.0))
     '()
     #:race 'Zerg #:minerals 1000 #:vespene 100 #:supply-used 110 #:supply-cap 160))
  (void
   (step-macro-engine!
    st-geyser-cd
    (mk-step-input #:frame 9000 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 1000 #:gas 100 #:supply-used 110 #:supply-cap 160
                   #:larva-count 0 #:mineral-harvesters 42 #:gas-harvesters 15
                   #:ready-bldgs (hasheq 'hatchery 2 'hive 1 'spawning-pool 1 'extractor 6)
                   #:open-slots (hasheq 'larva 0 'worker 57)
                   #:units (hasheq 'drone 57 'queen 4 'roach 10)
                   #:perception fp-g-alive)))
  ;; Frame 10000 (+1000f < 2688f): tag 716 died while Sieged Tank at (108, 132) is 11.7t (<= 15.0t) away
  (define fp-g-dead-besieged
    (build-frame-perception
     10000
     (list (mk-fp-unit 801 'drone 32.0 32.0))
     th-bldgs-3b
     (list (mk-fp-unit 901 'siege-tank-sieged 108.0 132.0 #:hp 175.0 #:max-hp 175.0))
     '()
     #:race 'Zerg #:minerals 1000 #:vespene 100 #:supply-used 110 #:supply-cap 160))
  (define out-g-cd
    (step-macro-engine!
     st-geyser-cd
     (mk-step-input #:frame 10000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 1000 #:gas 100 #:supply-used 110 #:supply-cap 160
                    #:larva-count 0 #:mineral-harvesters 42 #:gas-harvesters 15
                    #:ready-bldgs (hasheq 'hatchery 2 'hive 1 'spawning-pool 1 'extractor 5)
                    #:open-slots (hasheq 'larva 0 'worker 57)
                    #:units (hasheq 'drone 57 'queen 4 'roach 10)
                    #:perception fp-g-dead-besieged)))
  (check-false (orders-have-sym? (macro-step-output-orders out-g-cd) 'extractor)
               "w41-4d4: Besieged dead geyser holds 120s (2688f) cooldown when Sieged Tank within 15.0t outmatches local defense")

  ;; Frame 12800 (+2800f >= 2688f): after 120s cooldown expires, geyser unlocks cleanly
  (define out-g-expired
    (step-macro-engine!
     st-geyser-cd
     (mk-step-input #:frame 12800 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 1000 #:gas 100 #:supply-used 110 #:supply-cap 160
                    #:larva-count 0 #:mineral-harvesters 42 #:gas-harvesters 15
                    #:ready-bldgs (hasheq 'hatchery 2 'hive 1 'spawning-pool 1 'extractor 5)
                    #:open-slots (hasheq 'larva 0 'worker 57)
                    #:units (hasheq 'drone 57 'queen 4 'roach 10)
                    #:perception fp-g-dead-besieged)))
  (check-true (orders-have-sym? (macro-step-output-orders out-g-expired) 'extractor)
              "w41-4d5: Besieged geyser cooldown expires cleanly after 2688 frames (120.0s)"))

;; -----------------------------------------------------------------------------
;; 5. Wave 42 Macro Comp & Infra Regression Suite (`W42-BUG-4A`, `U-07A/B`,
;;    `W42-BUG-5`, `W42-BUG-11`, `U-08`)
;; -----------------------------------------------------------------------------

(let ()
  ;; 5a (`W42-BUG-4A`): 200/200 supply & 48,201M bank on 8 bases with 12 Barracks (and 14 Barracks at 150/200):
  ;;                    zero `bank-amort-prim-facs` inflation -> 0 extra Barracks queued!
  (define st-rax41 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-rax41 #t)
  (define out-rax12-maxout
    (step-macro-engine!
     st-rax41
     (mk-step-input #:frame 30000 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 48201 #:gas 13200 #:supply-used 200 #:supply-cap 200
                    #:mineral-harvesters 50 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'command-center 3 'orbital-command 5 'supply-depot 24
                                          'barracks 12 'barracks-reactor 7 'barracks-techlab 5
                                          'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                          'engineering-bay 2 'armory 2 'refinery 10)
                    #:open-slots (hasheq 'worker 66)
                    #:units (hasheq 'scv 66 'marine 40 'marauder 20 'siege-tank 10 'medivac 8)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells
                                            terran-infantry-weapons-1 terran-infantry-weapons-2 terran-infantry-weapons-3
                                            terran-infantry-armor-1 terran-infantry-armor-2 terran-infantry-armor-3)
                    #:owm (mk-owm-summary #:frame 30000 #:enemy-race 'Zerg #:confirmed-bases 3
                                          #:believed-army-sup 30 #:believed-army-val 1500
                                          #:known-units (hasheq 'zergling 30 'hydralisk 6)))))
  (check-false (orders-have-sym? (macro-step-output-orders out-rax12-maxout) 'barracks)
               "w42-5a1: 200/200 & 48,201M with 12 Barracks zeroes bank-amort-prim-facs (0 extra Barracks)")

  (define st-rax14 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-rax14 #t)
  (define out-rax14-bw
    (step-macro-engine!
     st-rax14
     (mk-step-input #:frame 22000 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 20000 #:gas 5000 #:supply-used 150 #:supply-cap 200
                    #:mineral-harvesters 50 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'orbital-command 6 'supply-depot 24 'barracks 14
                                          'factory 2 'starport 2 'engineering-bay 2 'armory 1 'refinery 10)
                    #:open-slots (hasheq 'worker 66)
                    #:units (hasheq 'scv 66 'marine 34 'marauder 16 'medivac 6))))
  (check-false (orders-have-sym? (macro-step-output-orders out-rax14-bw) 'barracks)
               "w42-5a2: Primary Barracks f-max is bounded by <= 14 production bandwidth")

  ;; 5b (`W42-BUG-5`): 1-Refinery 15-Barracks pure-Marine flood prior & 1-Factory `hellbat` damper lift
  (define owm-15rax-1gas
    (mk-owm-summary #:frame 11000 #:enemy-race 'Terran #:confirmed-bases 5 #:confirmed-geysers 1
                    #:unaccounted-min 1400 #:unaccounted-gas 0
                    #:believed-army-sup 60 #:believed-army-val 3000 #:prod-cnt 15
                    #:known-units (hasheq 'marine 40)
                    #:known-bldgs (hasheq 'command-center 5 'barracks 15 'refinery 1)))
  (define in-15rax
    (mk-step-input #:frame 11000 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 400 #:gas 150 #:supply-used 84 #:supply-cap 110
                   #:mineral-harvesters 34 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 10 'barracks 3
                                         'barracks-techlab 1 'barracks-reactor 2 'factory 1
                                         'armory 1 'engineering-bay 1 'refinery 2)
                   #:units (hasheq 'scv 40 'marine 18 'medivac 2)
                   #:researched-upgrades '(stimpack combat-shield)
                   #:owm owm-15rax-1gas))
  (define dist-15rax (build-believed-enemy-distribution in-15rax))
  (check-true (= (hash-ref dist-15rax 'marauder 0.0) 0.0)
              "w42-5b1: 1-Refinery 15-Rax pure-Marine flood injects 0.0 phantom Marauders")
  (check-true (= (+ (hash-ref dist-15rax 'siege-tank 0.0)
                    (hash-ref dist-15rax 'siege-tank-sieged 0.0))
                 0.0)
              "w42-5b2: 1-Refinery 15-Rax pure-Marine flood injects 0.0 phantom Siege Tanks")
  (define sc-15rax (score-candidate-combat-units in-15rax dist-15rax))
  (check-true (> (hash-ref sc-15rax 'hellbat 0.0) (hash-ref sc-15rax 'marauder 0.0))
              "w42-5b3: >= 65% Light ground lifts 1-Factory 0.38x Hellbat damper so Hellbat outscores Marauder")

  ;; 5c (`W42-BUG-11`, updated W52-P0-1): Battlecruiser `fort-wall-mult` (1.85x vs TvT cap-air>=0.25 fort wall)
  ;;    & 194/200 6-supply reserve (TvT Bunker+PF+BC turtle; Protoss Cannon+HT+Stalker uses Tank+Lib+Bio+Ghost!)
  (define dist-tvt-cap-nofort (hasheq 'battlecruiser 6.0 'siege-tank-sieged 6.0))
  (define dist-tvt-cap-fort   (hasheq 'battlecruiser 6.0 'siege-tank-sieged 6.0 'bunker 6.0 'planetary-fortress 3.0))
  (define in-tvt-bc
    (mk-step-input #:frame 24000 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 600 #:gas 500 #:supply-used 160 #:supply-cap 200
                   #:mineral-harvesters 48 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'orbital-command 5 'barracks 4 'factory 2 'starport 5
                                         'starport-techlab 3 'starport-reactor 2 'armory 2 'fusion-core 1 'refinery 10)
                   #:units (hasheq 'scv 66 'marine 20 'viking-fighter 14 'raven 2 'battlecruiser 1)
                   #:researched-upgrades '(weapon-refit terran-ship-weapons-1 terran-ship-weapons-2)))
  (define sc-bc-nofort (score-candidate-combat-units in-tvt-bc dist-tvt-cap-nofort))
  (define sc-bc-fort   (score-candidate-combat-units in-tvt-bc dist-tvt-cap-fort))
  (check-true (> (hash-ref sc-bc-fort 'battlecruiser 0.0)
                 (* 1.40 (hash-ref sc-bc-nofort 'battlecruiser 0.0)))
              "w42-5c1: Battlecruiser receives 1.85x fort-wall-mult boost vs TvT capital-air + Bunker/PF turtle")

  (define owm-tvt-bc-fort
    (mk-owm-summary #:frame 26000 #:enemy-race 'Terran #:confirmed-bases 5 #:req-aa? #t
                    #:siege-turtle-cnt 12 #:believed-army-sup 120 #:believed-army-val 9500
                    #:known-units (hasheq 'battlecruiser 8 'siege-tank-sieged 8 'viking-fighter 10)
                    #:known-bldgs (hasheq 'orbital-command 2 'planetary-fortress 3 'starport 3 'fusion-core 1 'bunker 8)))
  (define st-bc195 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-bc195 #t)
  (define out-bc195
    (step-macro-engine!
     st-bc195
     (mk-step-input #:frame 26000 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 550 #:gas 450 #:supply-used 195 #:supply-cap 200
                    #:mineral-harvesters 48 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'orbital-command 5 'supply-depot 24 'barracks 4 'barracks-reactor 4
                                          'factory 2 'starport 5 'starport-techlab 3 'starport-reactor 2
                                          'armory 2 'fusion-core 1 'refinery 10)
                    #:open-slots (hasheq 'barracks-reactor 8 'starport-reactor 4 'starport-techlab 2 'worker 66)
                    #:units (hasheq 'scv 66 'marine 21 'viking-fighter 38 'raven 3 'battlecruiser 2)
                    #:researched-upgrades '(weapon-refit terran-ship-weapons-1 terran-ship-weapons-2 terran-ship-weapons-3)
                    #:owm owm-tvt-bc-fort)))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-bc195) 'viking-fighter)
                   (orders-have-sym? (macro-step-output-orders out-bc195) 'marine))
               "w42-5c2: At 195/200 with BC deficit >= 6.0, 1..2-supply Reactor filler holds 194/200 ceiling")

  (define st-bc194 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-bc194 #t)
  (define out-bc194
    (step-macro-engine!
     st-bc194
     (mk-step-input #:frame 26000 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 450 #:gas 350 #:supply-used 194 #:supply-cap 200
                    #:mineral-harvesters 48 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'orbital-command 6 'supply-depot 24 'barracks 4 'barracks-reactor 4
                                          'factory 2 'factory-techlab 2 'starport 5 'starport-techlab 3
                                          'starport-reactor 2 'engineering-bay 2 'armory 2 'fusion-core 1
                                          'missile-turret 8 'refinery 10)
                    #:open-slots (hasheq 'townhall-any 0 'armory 0 'engineering-bay 0
                                         'barracks-reactor 8 'starport-reactor 4 'starport-techlab 2 'worker 66)
                    #:units (hasheq 'scv 66 'marine 20 'viking-fighter 38 'raven 3 'battlecruiser 2)
                    #:researched-upgrades '(weapon-refit terran-ship-weapons-1 terran-ship-weapons-2 terran-ship-weapons-3
                                            terran-vehicle-and-ship-plating-1)
                    #:owm owm-tvt-bc-fort)))
  (check-true (orders-have-sym? (macro-step-output-orders out-bc194) 'battlecruiser)
              "w42-5c3: At 194/200, reserved 6-supply slot trains Battlecruiser instead of Reactor Vikings")

  ;; 5d (`U-07A`, `U-07B` & `U-08`): PvZ 1-Stargate post-Oracle pure-ground VoidRay suppression + Gateway scaling,
  ;;                                 `'charge` T1 movement exemption, & `>= 400G` `TemplarArchive` unlock on 4 Gateways
  (define owm-pvz-roach-hydra
    (mk-owm-summary #:frame 9600 #:enemy-race 'Zerg #:confirmed-bases 4 #:req-aa? #f
                    #:believed-army-sup 72 #:believed-army-val 3600
                    #:known-units (hasheq 'zergling 30 'roach 14 'hydralisk 16)
                    #:known-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1)))
  (define st-pvz-1sg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-pvz-1sg #t)
  (define out-pvz-1sg
    (step-macro-engine!
     st-pvz-1sg
     (mk-step-input #:frame 9600 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 320 #:gas 200 #:supply-used 86 #:supply-cap 114
                    #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 9 'gateway 3 'cybernetics-core 1 'forge 1
                                          'shield-battery 2 'stargate 1 'robotics-facility 1 'twilight-council 1 'assimilator 6)
                    #:open-slots (hasheq 'townhall-any 0 'nexus 0 'forge 0 'twilight-council 0
                                         'stargate 1 'gateway 0 'warp-gate 0 'robotics-facility 0 'worker 52)
                    #:units (hasheq 'probe 52 'oracle 1 'observer 1 'zealot 8 'stalker 4 'immortal 2)
                    #:produced-units (hasheq 'oracle 2)
                    #:researched-upgrades '(warp-gate-research charge blink protoss-ground-weapons-1)
                    #:owm owm-pvz-roach-hydra)))
  (check-false (orders-have-sym? (macro-step-output-orders out-pvz-1sg) 'void-ray)
               "w42-5d1: 1-Stargate post-Oracle PvZ suppresses lone 250M/150G VoidRay into Roach-Hydra AA")
  (check-true (orders-have-sym? (macro-step-output-orders out-pvz-1sg) 'gateway)
              "w42-5d2: open-sg-cap-hm does not hold 250M against Gateway scaling vs pure-ground Roach-Hydra")

  (define st-pvz-charge (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-pvz-charge #t)
  (define out-pvz-charge
    (step-macro-engine!
     st-pvz-charge
     (mk-step-input #:frame 9200 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 220 #:gas 200 #:supply-used 82 #:supply-cap 110
                    #:mineral-harvesters 36 #:gas-harvesters 10
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 8 'gateway 4 'cybernetics-core 1
                                          'robotics-facility 1 'twilight-council 1 'templar-archive 1 'assimilator 4)
                    #:open-slots (hasheq 'townhall-any 0 'nexus 0 'robotics-facility 1 'twilight-council 1 'gateway 0 'warp-gate 0 'worker 46)
                    #:units (hasheq 'probe 46 'observer 1 'zealot 8 'stalker 4 'immortal 2)
                    #:researched-upgrades '(warp-gate-research)
                    #:owm owm-pvz-roach-hydra)))
  (check-true (orders-have-sym? (macro-step-output-orders out-pvz-charge) 'charge)
              "w42-5d3: Active Zealots research Charge at 220M/200G despite open Robo (275M) and 0-HT TemplarArchive (150G)")

  (define st-pvz-ta (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-pvz-ta #t)
  (define out-pvz-ta
    (step-macro-engine!
     st-pvz-ta
     (mk-step-input #:frame 10800 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 260 #:gas 620 #:supply-used 98 #:supply-cap 130
                    #:mineral-harvesters 42 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'nexus 4 'pylon 10 'gateway 4 'cybernetics-core 1
                                          'stargate 1 'robotics-facility 1 'twilight-council 1 'forge 1 'assimilator 6)
                    #:open-slots (hasheq 'townhall-any 0 'nexus 0 'forge 0 'twilight-council 0 'gateway 0 'warp-gate 0 'robotics-facility 0 'stargate 0 'worker 56)
                    #:units (hasheq 'probe 56 'oracle 1 'observer 1 'zealot 10 'stalker 6 'immortal 3)
                    #:produced-units (hasheq 'oracle 2)
                    #:researched-upgrades '(warp-gate-research charge protoss-ground-weapons-1)
                    #:owm owm-pvz-roach-hydra)))
  (check-true (orders-have-sym? (macro-step-output-orders out-pvz-ta) 'templar-archive)
              "w42-5d4: >= 400G float on >= 4 Gateways waives protoss-gw-backbone-floor to build TemplarArchive"))

;; -----------------------------------------------------------------------------
;; 6. Wave 43 Macro Comp, Econ & Supply-Cycling Regression Suite (`W43-P0-3`,
;;    `W43-P0-5`, `W43-P1-1B`, Live W42 `#5184704` & TvP/TvZ Counter Fixes)
;; -----------------------------------------------------------------------------

(let ()
  ;; 6a1 (`W43-P0-3`, superseded by `W52-P0-1` #5186383): 6-unit Protoss Cannon+HT+Stalker+Tempest turtle
  ;;     NEVER triggers an anti-turtle Battlecruiser pivot -- pins SiegeTank >= 0.12 & Liberator >= 0.12 instead!
  (define owm-6unit-turtle
    (mk-owm-summary #:frame 22000 #:enemy-race 'Protoss #:confirmed-bases 4 #:req-aa? #t
                    #:siege-turtle-cnt 10 #:believed-army-sup 120 #:believed-army-val 9200
                    #:known-units (hasheq 'zealot 14 'stalker 12 'immortal 6 'colossus 3 'high-templar 4 'tempest 6)
                    #:known-bldgs (hasheq 'nexus 4 'photon-cannon 8 'shield-battery 6 'fleet-beacon 1)))
  (define st-6u-pin (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-6u-pin #t)
  (define out-6u-pin
    (step-macro-engine!
     st-6u-pin
     (mk-step-input #:frame 22000 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 4200 #:gas 1400 #:supply-used 176 #:supply-cap 200
                    #:mineral-harvesters 48 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'orbital-command 5 'supply-depot 24 'barracks 6 'barracks-reactor 4 'barracks-techlab 2
                                          'factory 2 'factory-techlab 2 'starport 3 'starport-techlab 2 'starport-reactor 1
                                          'engineering-bay 2 'armory 2 'fusion-core 1 'ghost-academy 1 'refinery 10)
                    #:open-slots (hasheq 'starport-techlab 2 'starport-reactor 2 'factory-techlab 2 'barracks-reactor 4 'worker 66)
                    #:units (hasheq 'scv 66 'marine 24 'marauder 10 'siege-tank 6 'medivac 4 'viking-fighter 6 'ghost 4)
                    #:researched-upgrades '(stimpack combat-shield weapon-refit)
                    #:owm owm-6unit-turtle)))
  (define mix-6u (macro-step-output-comp-mix out-6u-pin))
  (check-equal? (hash-ref mix-6u 'battlecruiser 0.0) 0.0
                "w43-6a1/w52: 6-unit Protoss Cannon+HT+Stalker+Tempest turtle NEVER pins battlecruiser")
  (check-true (and (>= (hash-ref mix-6u 'liberator 0.0) 0.12)
                   (>= (hash-ref mix-6u 'siege-tank 0.0) 0.12))
              "w43-6a2/w52: 6-unit Protoss turtle pins liberator >= 0.12 and siege-tank >= 0.12")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-6u-pin) 'battlecruiser)
                   (reservations-have-sym? (macro-step-output-reservations out-6u-pin) 'battlecruiser))
               "w43-6a3/w52: Protoss Cannon+HT+Stalker+Tempest turtle produces 0 battlecruiser orders or sav=battlecruiser")

  ;; 6a2: high-bank-army-flush permits >100G siege/capital units (Thor/BC) at avail-gas >= 400 even if comp-mix < 0.02
  (define st-flush-cap (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-flush-cap #t)
  (define out-flush-cap
    (step-macro-engine!
     st-flush-cap
     (mk-step-input #:frame 21000 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 2800 #:gas 550 #:supply-used 174 #:supply-cap 200
                    #:mineral-harvesters 48 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'orbital-command 5 'supply-depot 24 'barracks 12 'barracks-reactor 8 'barracks-techlab 4
                                          'factory 4 'factory-techlab 4 'starport 4 'starport-techlab 2 'starport-reactor 2
                                          'engineering-bay 2 'armory 2 'fusion-core 1 'ghost-academy 1 'refinery 8)
                    #:open-slots (hasheq 'starport-techlab 2 'starport-reactor 0 'factory-techlab 0 'barracks-techlab 0
                                         'barracks-reactor 0 'barracks-bare 0 'factory-bare 0 'starport-bare 0
                                         'barracks-techlab-research 0 'factory-techlab-research 0
                                         'townhall-any 0 'armory 0 'engineering-bay 0 'worker 64)
                    #:units (hasheq 'scv 64 'marine 36 'marauder 12 'siege-tank 8 'medivac 6)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells drilling-claws weapon-refit
                                            terran-vehicle-weapons-1 terran-vehicle-and-ship-plating-1)
                    #:owm (mk-owm-summary #:frame 21000 #:enemy-race 'Zerg #:confirmed-bases 4
                                          #:believed-army-sup 90 #:believed-army-val 4200
                                          #:known-units (hasheq 'roach 24 'ravager 8)))))
  (check-equal? (hash-ref (macro-step-output-comp-mix out-flush-cap) 'battlecruiser 0.0) 0.0
                "w43-6a4a: < 600G vs 0-fort ground Zerg keeps comp-mix[battlecruiser] = 0.0")
  (check-true (orders-have-sym? (macro-step-output-orders out-flush-cap) 'battlecruiser)
              "w43-6a4b: high-bank-army-flush unlocks >100G Battlecruiser when avail-gas >= 400 despite 0.0 comp-mix")

  ;; 6a3: Endgame supply cycling stalled >= 672f at >= 195/200 with FusionCore + >= 600G & < 3 BCs
  (define stall-allies
    (append (for/list ([i (in-range 28)]) (mk-fp-unit (+ 1000 i) 'marine 80.0 80.0 #:hp 55.0 #:max-hp 55.0))
            (list (mk-fp-unit 1101 'battlecruiser 78.0 78.0 #:hp 550.0 #:max-hp 550.0))))
  (define stall-ths (list (mk-fp-unit 1201 'orbital-command 32.0 32.0)))
  (define cyc-stalled
    (evaluate-maxout-supply-cycling
     'Terran #:supply-used 197 #:supply-cap 200 #:minerals 3500 #:gas 900
     #:ally-units stall-allies
     #:enemy-units (list (mk-fp-unit 1301 'stalker 95.0 80.0)) ; 15t <= 28t of army, > 38t from base
     #:ally-ths stall-ths #:enemy-base-pts (list (cons 150.0 150.0))
     #:ready-bldg-counts (hasheq 'fusion-core 1 'starport 3 'starport-techlab 2)
     #:researched-upgrades '(stimpack combat-shield)
     #:stalled-frames 672))
  (check-true (and (maxout-cycling-directive-cycling-raid-active? cyc-stalled)
                   (pair? (maxout-cycling-directive-cycling-raid-tags cyc-stalled))
                   (<= (maxout-cycling-directive-cycling-raid-supply cyc-stalled) 12.0))
              "w43-6a5: Stalled >= 672f at 197/200 cycles <= 12-supply Bio prong even when enemy-near-army-28? is #t")
  (define cyc-base-threat
    (evaluate-maxout-supply-cycling
     'Terran #:supply-used 197 #:supply-cap 200 #:minerals 3500 #:gas 900
     #:ally-units stall-allies
     #:enemy-units (list (mk-fp-unit 1302 'stalker 48.0 32.0)) ; 16t <= 38t from own TownHall
     #:ally-ths stall-ths #:enemy-base-pts (list (cons 150.0 150.0))
     #:ready-bldg-counts (hasheq 'fusion-core 1 'starport 3 'starport-techlab 2)
     #:researched-upgrades '(stimpack combat-shield)
     #:stalled-frames 700))
  (check-equal? (maxout-cycling-directive-cycling-raid-tags cyc-base-threat) '()
                "w43-6a6: Stalled BC override still blocks Bio peel when enemy threatens allied base within <= 38t")

  ;; 6b1 (`W43-P0-5`): Zerg Drone brake (W* <= 52) on 3-base 6-Barracks 0-upgrade Marine flood by 390s
  (define st-z-mass-rax (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-z-mass-rax #t)
  (define out-z-mass-rax
    (step-macro-engine!
     st-z-mass-rax
     (mk-step-input #:frame 8200 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 400 #:gas 150 #:supply-used 86 #:supply-cap 116
                    #:larva-count 5 #:mineral-harvesters 42 #:gas-harvesters 10
                    #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'baneling-nest 1 'extractor 4)
                    #:open-slots (hasheq 'larva 5 'hatchery 4 'worker 52)
                    #:units (hasheq 'drone 52 'queen 4 'zergling 20 'baneling 4)
                    #:owm (mk-owm-summary #:frame 8200 #:enemy-race 'Terran #:confirmed-bases 3 #:prod-cnt 6
                                          #:believed-army-sup 42 #:believed-army-val 2100
                                          #:known-units (hasheq 'marine 36)
                                          #:known-bldgs (hasheq 'command-center 3 'barracks 6)))))
  (check-true (<= (macro-step-output-worker-target out-z-mass-rax) 52)
              "w43-6b1: >= 4 Barracks by 390s activates WE-ZERG-TIMING-WORKER-CAP = 52 even on 3 enemy bases")
  (check-false (orders-have-sym? (macro-step-output-orders out-z-mass-rax) 'drone)
               "w43-6b2: Zerg at 52 Drones queues 0 extra Drones against mass-Barracks flood")

  ;; 6b2 (`W43-P0-5`): Zerg Drone brake + LurkerDen/InfestationPit deficit guard vs >= 1.65x 2-base Bio-Tank push
  (define st-z-deficit (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-z-deficit #t)
  (define out-z-deficit
    (step-macro-engine!
     st-z-deficit
     (mk-step-input #:frame 8600 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 420 #:gas 260 #:supply-used 63 #:supply-cap 104
                    #:larva-count 4 #:mineral-harvesters 36 #:gas-harvesters 8
                    #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'baneling-nest 1
                                          'hydralisk-den 1 'extractor 4)
                    #:open-slots (hasheq 'larva 4 'hatchery 3 'worker 44)
                    #:units (hasheq 'drone 44 'queen 4 'zergling 14 'hydralisk 2) ; 650 val vs 2200 (>= 1.65x)
                    #:owm (mk-owm-summary #:frame 8600 #:enemy-race 'Terran #:confirmed-bases 2 #:prod-cnt 3
                                          #:believed-army-sup 38 #:believed-army-val 2200
                                          #:known-units (hasheq 'marine 26 'marauder 4 'siege-tank 2)))))
  (check-true (<= (macro-step-output-worker-target out-z-deficit) 52)
              "w43-6b3: bel-enemy-val >= 1.65 * ally-val (>= 1100) clamps Zerg worker-target <= 52")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-z-deficit) 'lurker-den)
                   (orders-have-sym? (macro-step-output-orders out-z-deficit) 'infestation-pit)
                   (reservations-have-sym? (macro-step-output-reservations out-z-deficit) 'lurker-den)
                   (reservations-have-sym? (macro-step-output-reservations out-z-deficit) 'infestation-pit))
               "w43-6b4: Zerg under < 0.75 * s-safe vs >= 0.70 T1 Bio pressure gates LurkerDen & InfestationPit")

  ;; 6b3 (`W43-P1-1B`): Disable pt-safe-townhall-ramp? Probe over-replacement when ally-sup < 0.75 * s-safe or workers >= 66
  (define st-p-probe-cap (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-p-probe-cap #t)
  (define out-p-probe-cap
    (step-macro-engine!
     st-p-probe-cap
     (mk-step-input #:frame 12000 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 700 #:gas 250 #:supply-used 90 #:supply-cap 130
                    #:mineral-harvesters 50 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'nexus 4 'pylon 10 'gateway 6 'cybernetics-core 1 'assimilator 6)
                    #:open-slots (hasheq 'nexus 4 'warp-gate 4 'worker 66)
                    #:units (hasheq 'probe 66 'stalker 8 'zealot 4) ; 24 army sup < 0.75 * 50 enemy sup
                    #:researched-upgrades '(warp-gate-research)
                    #:owm (mk-owm-summary #:frame 12000 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:believed-army-sup 50 #:believed-army-val 3200
                                          #:known-units (hasheq 'marine 30 'marauder 10)))))
  (check-false (orders-have-sym? (macro-step-output-orders out-p-probe-cap) 'probe)
               "w43-6b5: Protoss at 66 Probes with ally-sup < 0.75 * s-safe disables pt-safe-townhall-ramp? over-replacement")

  ;; 6b4 (`W43-P1-1B`): PvT on < 2 Gateways does NOT start TwilightCouncil + RoboticsFacility simultaneously
  (define st-pvt-1gw (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-pvt-1gw #t)
  (define out-pvt-1gw
    (step-macro-engine!
     st-pvt-1gw
     (mk-step-input #:frame 5200 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 450 #:gas 300 #:supply-used 42 #:supply-cap 62
                    #:mineral-harvesters 24 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 4 'gateway 1 'cybernetics-core 1 'assimilator 2)
                    #:open-slots (hasheq 'nexus 2 'gateway 1 'worker 30)
                    #:units (hasheq 'probe 30 'stalker 5 'adept 1)
                    #:researched-upgrades '(warp-gate-research)
                    #:owm (mk-owm-summary #:frame 5200 #:enemy-race 'Terran #:confirmed-bases 2
                                          #:believed-army-sup 14 #:believed-army-val 900
                                          #:known-units (hasheq 'marine 10 'marauder 2)))))
  (define ords-pvt-1gw (macro-step-output-orders out-pvt-1gw))
  (check-false (and (orders-have-sym? ords-pvt-1gw 'twilight-council)
                    (orders-have-sym? ords-pvt-1gw 'robotics-facility))
               "w43-6b6: 1-Gateway PvT never starts TwilightCouncil + RoboticsFacility simultaneously")

  ;; 6c1 (Live W42 #5184704): 1-Stargate PvZ vs 0-air Roach-Ling (0 Hydras, busy Robo open-slot=0, <3 Immortals, 0 Stalkers):
  ;;     unconditionally suppresses VoidRay, skips 0-Stalker Blink, & promotes RoboticsBay/TemplarArchive on 3 bases!
  (define st-pvz-0air (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-pvz-0air #t)
  (define out-pvz-0air
    (step-macro-engine!
     st-pvz-0air
     (mk-step-input #:frame 9100 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 380 #:gas 260 #:supply-used 84 #:supply-cap 114
                    #:mineral-harvesters 38 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 8 'gateway 3 'cybernetics-core 1
                                          'stargate 1 'robotics-facility 1 'twilight-council 1 'assimilator 5)
                    #:open-slots (hasheq 'stargate 1 'robotics-facility 0 'twilight-council 1
                                         'warp-gate 1 'nexus 0 'worker 50)
                    #:units (hasheq 'probe 50 'oracle 1 'zealot 10 'stalker 0 'immortal 1)
                    #:produced-units (hasheq 'oracle 1)
                    #:researched-upgrades '(warp-gate-research charge)
                    #:owm (mk-owm-summary #:frame 9100 #:enemy-race 'Zerg #:confirmed-bases 3 #:req-aa? #f
                                          #:believed-army-sup 44 #:believed-army-val 2000
                                          #:known-units (hasheq 'roach 12 'zergling 20)))))
  (check-equal? (hash-ref (macro-step-output-comp-mix out-pvz-0air) 'void-ray 0.0) 0.0
                "w43-6c1: 1-Stargate PvZ vs 0-air Roach-Ling sets comp-mix[void-ray] = 0.0 even before Hydralisks")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-pvz-0air) 'void-ray)
                   (reservations-have-sym? (macro-step-output-reservations out-pvz-0air) 'void-ray))
               "w43-6c2: Busy RoboticsFacility (open-slot=0) with < 3 Immortals never unlocks or reserves VoidRay")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-pvz-0air) 'blink)
                   (reservations-have-sym? (macro-step-output-reservations out-pvz-0air) 'blink))
               "w43-6c3: 0 Stalkers (< 3 Stalkers & low Stalker mix) skips Blink research")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-pvz-0air) 'robotics-bay)
                  (orders-have-sym? (macro-step-output-orders out-pvz-0air) 'templar-archive)
                  (reservations-have-sym? (macro-step-output-reservations out-pvz-0air) 'robotics-bay)
                  (reservations-have-sym? (macro-step-output-reservations out-pvz-0air) 'templar-archive))
              "w43-6c4: 3-base PvZ vs >= 8 Roaches promotes RoboticsBay or TemplarArchive splash")

  ;; 6c2 (#5183663): >= 0.45 Zealot share boosts widow-mine + hellbat >= 0.25 (widow-mine <= 0.15) & unlocks bare Barracks addons
  (define fp-tvp-zlt
    (build-frame-perception
     14000
     (list (mk-fp-unit 2001 'scv 32.0 32.0) (mk-fp-unit 2002 'marine 48.0 32.0))
     (list (mk-fp-unit 2101 'orbital-command 32.0 32.0) (mk-fp-unit 2102 'orbital-command 52.0 32.0))
     (list (mk-fp-unit 2201 'zealot 64.0 32.0) (mk-fp-unit 2202 'zealot 65.0 32.0)) ; 12..13t <= 18t inner breach
     '() #:race 'Terran #:minerals 550 #:vespene 180 #:supply-used 112 #:supply-cap 156))
  (define st-tvp-zlt (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-tvp-zlt #t)
  (define out-tvp-zlt
    (step-macro-engine!
     st-tvp-zlt
     (mk-step-input #:frame 14000 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 550 #:gas 180 #:supply-used 112 #:supply-cap 156
                    #:mineral-harvesters 44 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 14 'barracks 5 'barracks-reactor 1 'barracks-techlab 1
                                          'factory 2 'factory-reactor 1 'factory-techlab 1 'starport 1 'starport-reactor 1 'armory 1 'refinery 6)
                    #:open-slots (hasheq 'barracks-bare 3 'factory-bare 0 'barracks-reactor 2 'factory-reactor 2 'worker 58)
                    #:units (hasheq 'scv 58 'marine 22 'marauder 6 'medivac 3)
                    #:researched-upgrades '(stimpack combat-shield)
                    #:perception fp-tvp-zlt
                    #:owm (mk-owm-summary #:frame 14000 #:enemy-race 'Protoss #:confirmed-bases 4 #:imminent-sup 36
                                          #:believed-army-sup 68 #:believed-army-val 3600
                                          #:known-units (hasheq 'zealot 26 'archon 2)))))
  (define mix-zlt (macro-step-output-comp-mix out-tvp-zlt))
  (check-true (and (>= (+ (hash-ref mix-zlt 'widow-mine 0.0) (hash-ref mix-zlt 'hellbat 0.0)) 0.25)
                   (<= (hash-ref mix-zlt 'widow-mine 0.0) 0.150001))
              "w43-6c5: >= 0.45 enemy Zealot share pins widow-mine + hellbat >= 0.25 while keeping widow-mine <= 0.15")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-tvp-zlt) 'barracks-reactor)
                  (orders-have-sym? (macro-step-output-orders out-tvp-zlt) 'barracks-techlab)
                  (reservations-have-sym? (macro-step-output-reservations out-tvp-zlt) 'barracks-reactor)
                  (reservations-have-sym? (macro-step-output-reservations out-tvp-zlt) 'barracks-techlab))
              "w43-6c6: >= 3 ready Barracks unlocks Reactor/TechLab attachments on bare Barracks #3+")

  ;; 6c3 (#5184647) & 6c4 (#5184651): >= 4 Phoenix AA surge + ground damp; fast 2-gas Spire proactive EBay/Turret > Bunker
  (define sc-16phx
    (score-candidate-combat-units
     (mk-step-input #:frame 13000 #:race 'Terran #:enemy-race 'Protoss
                    #:ready-bldgs (hasheq 'orbital-command 3 'barracks 5 'factory 2 'starport 2 'armory 1)
                    #:units (hasheq 'scv 56 'marine 18 'marauder 6 'siege-tank 3))
     (hasheq 'phoenix 16.0 'zealot 6.0)))
  (check-true (and (> (hash-ref sc-16phx 'marine 0.0) (hash-ref sc-16phx 'marauder 0.0))
                   (> (hash-ref sc-16phx 'widow-mine 0.0) (hash-ref sc-16phx 'siege-tank 0.0)))
              "w43-6c7: >= 4 Phoenixes surges Marine/WidowMine AA above damped Marauder/SiegeTank")
  (define st-fast-spire (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-fast-spire #t)
  (define out-fast-spire
    (step-macro-engine!
     st-fast-spire
     (mk-step-input #:frame 5800 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 320 #:gas 110 #:supply-used 48 #:supply-cap 66
                    #:mineral-harvesters 26 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 5 'barracks 2 'barracks-reactor 1
                                          'factory 1 'refinery 2)
                    #:open-slots (hasheq 'barracks-reactor 2 'barracks 1 'factory 1 'worker 32)
                    #:units (hasheq 'scv 32 'marine 10 'hellion 2)
                    #:owm (mk-owm-summary #:frame 5800 #:enemy-race 'Zerg #:confirmed-bases 2 #:confirmed-geysers 2
                                          #:unaccounted-gas 260 #:imminent-sup 14 #:believed-army-sup 18 #:believed-army-val 1000
                                          #:known-units (hasheq 'zergling 10)
                                          #:known-bldgs (hasheq 'hatchery 1 'lair 1 'extractor 2 'spire 1)))))
  (check-true (and (or (orders-have-sym? (macro-step-output-orders out-fast-spire) 'engineering-bay)
                       (reservations-have-sym? (macro-step-output-reservations out-fast-spire) 'engineering-bay))
                   (not (orders-have-sym? (macro-step-output-orders out-fast-spire) 'bunker)))
              "w43-6c8: Fast 2-gas Lair/Spire triggers proactive EngineeringBay for Turrets and suppresses Bunkers"))

;; -----------------------------------------------------------------------------
;; 7. Wave 44 Regressions: Splash Supply/Larva Headroom, Hive-Gas-Guard Parity,
;;    Bayesian Phoenix Discount, Geyser-Span Spore + Single-AA Gate, Anti-Mass-Stalker,
;;    < 16w BO Geyser G*=3 Stoichiometry, Fog-Staleness Caution & Besieged W* Brake
;; -----------------------------------------------------------------------------

(let ()
  (define (order-count-for orders sym)
    (for/sum ([o (in-list orders)] #:when (eq? (macro-order-sym o) sym))
      (macro-order-count o)))

  ;; 7a1-7a2 (W44-P0-5): Splash-aware supply & Larva headroom blocks above-target 0-gas Zergling flushes
  (define owm-archon-storm
    (mk-owm-summary #:frame 18500 #:enemy-race 'Protoss #:confirmed-bases 4
                    #:believed-army-sup 110 #:believed-army-val 7200
                    #:known-units (hasheq 'archon 7 'high-templar 4 'zealot 24)))
  (define rdy-z-t23
    (hasheq 'hatchery 4 'lair 1 'spawning-pool 1 'baneling-nest 1 'roach-warren 1
            'hydralisk-den 1 'lurker-den 1 'evolution-chamber 2 'extractor 8))
  (define st-splash-186 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-splash-186 #t)
  (define out-splash-186
    (step-macro-engine!
     st-splash-186
     (mk-step-input #:frame 18500 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 1800 #:gas 15 #:supply-used 186 #:supply-cap 200
                    #:larva-count 8 #:mineral-harvesters 50 #:gas-harvesters 16
                    #:ready-bldgs rdy-z-t23
                    #:open-slots (hasheq 'larva 8 'hatchery 5 'worker 66)
                    #:units (hasheq 'drone 66 'queen 5 'zergling 60 'hydralisk 16 'lurker 6 'overlord 22)
                    #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments)
                    #:owm owm-archon-storm)))
  (check-equal? (order-count-for (macro-step-output-orders out-splash-186) 'zergling) 0
                "w44-7a1: Splash supply headroom blocks above-target 0G Zergling bank-flush & larva-flush at 186/200 vs Archon/Storm")

  (define st-splash-lv (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-splash-lv #t)
  (define out-splash-lv
    (step-macro-engine!
     st-splash-lv
     (mk-step-input #:frame 18500 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 900 #:gas 15 #:supply-used 150 #:supply-cap 200
                    #:larva-count 8 #:mineral-harvesters 50 #:gas-harvesters 16
                    #:ready-bldgs rdy-z-t23
                    #:open-slots (hasheq 'larva 8 'hatchery 5 'worker 66)
                    #:units (hasheq 'drone 66 'queen 5 'zergling 44 'hydralisk 10 'lurker 4 'overlord 22)
                    #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments)
                    #:owm owm-archon-storm)))
  (check-true (<= (order-count-for (macro-step-output-orders out-splash-lv) 'zergling) 5)
              "w44-7a2: Splash Larva headroom preserves >= 3 of 8 open Larvae against above-target 0G Zergling flush")

  ;; 7a3-7a4 (W44-P0-5): hive-gas-guard reserves matching 300M + 6-supply + 1-Larva Ultralisk quantum
  (define rdy-z-ultra
    (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1
            'infestation-pit 1 'ultralisk-cavern 1 'evolution-chamber 2 'extractor 8))
  (define owm-pure-bio
    (mk-owm-summary #:frame 19000 #:enemy-race 'Terran #:confirmed-bases 4
                    #:believed-army-sup 90 #:believed-army-val 4800
                    #:known-units (hasheq 'marine 44 'marauder 16)))
  (define st-ultra-195 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-ultra-195 #t)
  (define out-ultra-195
    (step-macro-engine!
     st-ultra-195
     (mk-step-input #:frame 19000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 1800 #:gas 175 #:supply-used 195 #:supply-cap 200
                    #:larva-count 5 #:mineral-harvesters 50 #:gas-harvesters 16
                    #:ready-bldgs rdy-z-ultra
                    #:open-slots (hasheq 'larva 5 'hatchery 5 'worker 66)
                    #:units (hasheq 'drone 66 'queen 5 'zergling 40 'roach 10 'hydralisk 14 'viper 2 'ultralisk 0 'overlord 24)
                    #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments chitinous-plating anabolic-synthesis
                                            zerg-melee-weapons-3 zerg-ground-armor-3 zergling-attackspeed burrow pneumatized-carapace)
                    #:owm owm-pure-bio)))
  (define ords-u195 (macro-step-output-orders out-ultra-195))
  (check-true (and (= (order-count-for ords-u195 'zergling) 0)
                   (= (order-count-for ords-u195 'roach) 0)
                   (= (order-count-for ords-u195 'hydralisk) 0))
              "w44-7a3: At 195/200 & 175G, hive-gas-guard parity blocks Roach/Hydra gas drain AND 0G Zerglings eating Ultralisk 6-supply slot")

  (define st-ultra-1lv (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-ultra-1lv #t)
  (define out-ultra-1lv
    (step-macro-engine!
     st-ultra-1lv
     (mk-step-input #:frame 19000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 1800 #:gas 175 #:supply-used 170 #:supply-cap 200
                    #:larva-count 1 #:mineral-harvesters 50 #:gas-harvesters 16
                    #:ready-bldgs rdy-z-ultra
                    #:open-slots (hasheq 'larva 1 'hatchery 5 'worker 66)
                    #:units (hasheq 'drone 66 'queen 5 'zergling 30 'roach 8 'hydralisk 10 'viper 2 'ultralisk 0 'overlord 24)
                    #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments chitinous-plating anabolic-synthesis
                                            zerg-melee-weapons-3 zerg-ground-armor-3 zergling-attackspeed burrow pneumatized-carapace)
                    #:owm owm-pure-bio)))
  (check-equal? (order-count-for (macro-step-output-orders out-ultra-1lv) 'zergling) 0
                "w44-7a4: With 1 open Larva at 175G, hive-gas-guard parity preserves that Larva for Ultralisk instead of flushing Zerglings")

  ;; 7b1-7b2 (W44-P1-3 & W44-P1-4): Bayesian Sentry-Hallucinated Phoenix 0.25x discount vs GravitonBeam verification
  (define (phoenix-evidence! model frame ally)
    (step-opponent-world-model!
     model
     (hash 'frame frame 'enemy-race 'Protoss 'our-race 'Zerg
           'ally-units (list ally) 'ally-buildings '() 'enemy-buildings '()
           'enemy-units (list (hash 'id 901 'type 'phoenix 'x 42.0 'y 40.0 'flying? #t))))
    (owm-real-phoenix-verified? model))
  (define target (hash 'id 10 'type 'drone 'x 40.0 'y 40.0 'hp 40.0 'max-hp 40.0))
  (for ([buffs (in-list '((5) (graviton-beam) ("GravitonBeam") #(5)))])
    (check-true (phoenix-evidence! (make-opponent-world-model 'Protoss) 6200
                                   (hash-set target 'buffs buffs))))
  (check-true (phoenix-evidence! (make-opponent-world-model 'Protoss) 6200
                                 (hash-set target 'buff-ids '(5))))
  (for ([storm (in-list '(28 psi-storm))])
    (define m (make-opponent-world-model 'Protoss))
    (define (flyer hp buffs)
      (hash 'id 12 'type 'overlord 'x 40.0 'y 40.0 'hp hp 'max-hp 200.0 'buffs buffs))
    (check-false (phoenix-evidence! m 6200 (hash-set target 'buffs (list storm))))
    (check-false (phoenix-evidence! m 6204 (flyer 180.0 (list storm))))
    (check-false (phoenix-evidence! m 6208 (flyer 180.0 '())))
    (check-true (phoenix-evidence! m 6212 (flyer 160.0 '()))))

  (define owm-halluc-phx (make-opponent-world-model 'Protoss))
  (define sum-halluc-phx
    (step-opponent-world-model!
     owm-halluc-phx
     (hash 'frame 6200 'enemy-race 'Protoss 'our-race 'Zerg
           'ally-units (list (hash 'id 10 'type 'overlord 'x 40.0 'y 40.0 'hp 200.0 'max-hp 200.0 'flying? #t))
           'ally-buildings (list (hash 'id 11 'type 'hatchery 'x 32.0 'y 32.0))
           'enemy-units (list (hash 'id 901 'type 'phoenix 'x 42.0 'y 40.0 'hp 120.0 'shield 60.0 'flying? #t)
                              (hash 'id 902 'type 'sentry 'x 110.0 'y 110.0 'hp 40.0 'shield 40.0)
                              (hash 'id 903 'type 'stalker 'x 112.0 'y 110.0 'hp 80.0 'shield 80.0))
           'enemy-buildings (list (hash 'id 950 'type 'nexus 'x 160.0 'y 160.0)
                                  (hash 'id 951 'type 'gateway 'x 152.0 'y 156.0)))))
  (check-false (owm-real-phoenix-verified? owm-halluc-phx)
               "w44-7b1a: Lone unverified Protoss Phoenix with Sentry/Stalker & 0 Stargates keeps owm-real-phoenix-verified? = #f")
  (check-equal? (hash-ref (opponent-world-summary-known-bldg-counts sum-halluc-phx) 'stargate 0) 0
                "w44-7b1b: Lone unverified Protoss Phoenix does not imply phantom Stargate in OWM")
  (define st-phx-disc (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-phx-disc #t)
  (define phx-input
     (mk-step-input #:frame 6200 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 400 #:gas 120 #:supply-used 52 #:supply-cap 76
                    #:larva-count 4 #:mineral-harvesters 30 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1 'extractor 2)
                    #:open-slots (hasheq 'larva 4 'hatchery 3 'worker 36)
                    #:units (hasheq 'drone 36 'queen 3 'roach 4 'zergling 8 'overlord 8)
                    #:owm owm-halluc-phx))
  (define out-phx-disc (step-macro-engine! st-phx-disc phx-input))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-phx-disc) 'spore-crawler)
                   (reservations-have-sym? (macro-step-output-reservations out-phx-disc) 'spore-crawler))
               "w44-7b1c: 0.25x Bayesian discount on lone unverified Phoenix avoids ordering or reserving blind Spores")

  ;; Hold the belief fixed while only the current frame changes.
  (define (spores-from-frame? buff)
    (define state (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! state #t)
    (define fp
      (build-frame-perception
       6200 (list (hash-set (mk-fp-unit 10 'drone 40.0 40.0) 'buff-ids (list buff)))
       (list (mk-fp-unit 11 'hatchery 32.0 32.0))
       (list (mk-fp-unit 901 'phoenix 42.0 40.0) (mk-fp-unit 902 'sentry 110.0 110.0))
       '() #:race 'Zerg #:minerals 400 #:vespene 120 #:supply-used 52 #:supply-cap 76))
    (define out (step-macro-engine! state (struct-copy macro-step-input phx-input [perception fp])))
    (or (orders-have-sym? (macro-step-output-orders out) 'spore-crawler)
        (reservations-have-sym? (macro-step-output-reservations out) 'spore-crawler)))
  (check-false (spores-from-frame? 28))
  (check-true (spores-from-frame? 5))

  (void (step-opponent-world-model!
         owm-halluc-phx
         (hash 'frame 6240 'enemy-race 'Protoss 'our-race 'Zerg
               'ally-units (list (hash 'id 10 'type 'overlord 'x 40.0 'y 40.0 'hp 170.0 'max-hp 200.0
                                       'flying? #t 'buffs '(graviton-beam)))
               'ally-buildings (list (hash 'id 11 'type 'hatchery 'x 32.0 'y 32.0))
               'enemy-units (list (hash 'id 901 'type 'phoenix 'x 42.0 'y 40.0 'hp 120.0 'shield 60.0 'flying? #t))
               'enemy-buildings '())))
  (check-true (owm-real-phoenix-verified? owm-halluc-phx)
              "w44-7b2a: GravitonBeam / air-weapon damage immediately verifies real Phoenix in OWM")
  (define out-phx-real
    (step-macro-engine!
     st-phx-disc
     (mk-step-input #:frame 6240 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 480 #:gas 120 #:supply-used 52 #:supply-cap 76
                    #:larva-count 4 #:mineral-harvesters 30 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1 'extractor 2)
                    #:open-slots (hasheq 'larva 4 'hatchery 3 'worker 36)
                    #:units (hasheq 'drone 36 'queen 3 'roach 4 'zergling 8 'overlord 8)
                    #:owm owm-halluc-phx)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-phx-real) 'spore-crawler)
                  (reservations-have-sym? (macro-step-output-reservations out-phx-real) 'spore-crawler))
              "w44-7b2b: Verified real Phoenix immediately triggers mineral-line SporeCrawler")

  ;; 7c1-7c2 (W44-P1-3): Geyser-span Spore (> 11.0t) + Detection-first single-AA gate under Cloaked Banshee rush
  (define fp-wide-geyser
    (build-frame-perception
     6600
     (list (mk-fp-unit 301 'drone 32.0 30.0) (mk-fp-unit 302 'queen 34.0 32.0))
     (list (mk-fp-unit 311 'lair 32.0 32.0)
           (mk-fp-unit 312 'spore-crawler 24.0 32.0) ; Main mineral Spore
           (mk-fp-unit 313 'extractor 39.5 32.0 #:vespene 1400) ; 15.5t > 11.0t from Main mineral Spore!
           (mk-fp-unit 314 'hatchery 64.0 32.0)
           (mk-fp-unit 315 'spore-crawler 60.0 32.0)
           (mk-fp-unit 316 'extractor 66.0 34.0 #:vespene 1400)) ; 6.3t <= 11.0t covered
     (list (hash 'tag 991 'type 'banshee 'unit-type 'banshee
                 'x 39.0 'y 32.0 'hp 140.0 'max-hp 140.0 'build-progress 1.0
                 'flying? #t 'cloaked #t))
     '() #:race 'Zerg #:minerals 380 #:vespene 260 #:supply-used 42 #:supply-cap 62))
  (define owm-banshee-cloak
    (mk-owm-summary #:frame 6600 #:enemy-race 'Terran #:confirmed-bases 1 #:req-aa? #t #:req-det? #t
                    #:believed-army-sup 12 #:believed-army-val 750
                    #:known-bldgs (hasheq 'starport 1 'starport-techlab 1)
                    #:known-units (hasheq 'banshee 2)))
  (define st-banshee (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-banshee #t)
  (define out-banshee
    (step-macro-engine!
     st-banshee
     (mk-step-input #:frame 6600 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 520 #:gas 280 #:supply-used 42 #:supply-cap 62
                    #:larva-count 3 #:mineral-harvesters 18 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 1 'spawning-pool 1 'roach-warren 1
                                          'spore-crawler 2 'extractor 2)
                    #:open-slots (hasheq 'larva 3 'hatchery 2 'townhall-any 2 'overlord 5 'worker 24)
                    #:units (hasheq 'drone 24 'queen 2 'roach 4 'overlord 5 'overseer 0)
                    #:perception fp-wide-geyser
                    #:owm owm-banshee-cloak)))
  (define ords-banshee (macro-step-output-orders out-banshee))
  (define resvs-banshee (macro-step-output-reservations out-banshee))
  (define spore-ord (findf (lambda (o) (eq? (macro-order-sym o) 'spore-crawler)) ords-banshee))
  (check-true (and (macro-order? spore-ord)
                   (equal? (macro-order-hint-xy spore-ord) (cons 39.5 32.0)))
              "w44-7c1: Active Extractor > 11.0t from mineral Spore under Banshee cloak authorizes +1 geyser-pocket Spore")
  (check-true (and (orders-have-sym? ords-banshee 'overseer)
                   (orders-have-sym? ords-banshee 'queen)
                   (or (orders-have-sym? ords-banshee 'hydralisk-den)
                       (reservations-have-sym? resvs-banshee 'hydralisk-den))
                   (not (orders-have-sym? ords-banshee 'spire))
                   (not (reservations-have-sym? resvs-banshee 'spire))
                   (not (orders-have-sym? ords-banshee 'hatchery))
                   (not (reservations-have-sym? resvs-banshee 'hatchery)))
              "w44-7c2: Low-econ blind air/cloak siege commits Overseer + Queen + HydraDen while blocking Spire & 3rd Hatchery")

  ;; 7d1-7d2 (W44-P1-4): Anti-mass-Blink-Stalker alignment & cumulative Zergling > 0.25 +1 Melee pairing
  (define owm-mass-stalker
    (mk-owm-summary #:frame 9600 #:enemy-race 'Protoss #:confirmed-bases 3
                    #:believed-army-sup 52 #:believed-army-val 4400
                    #:known-bldgs (hasheq 'nexus 3 'gateway 7 'twilight-council 1)
                    #:known-units (hasheq 'stalker 24 'zealot 2)))
  (define st-anti-stalker (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-anti-stalker #t)
  (define out-anti-stalker
    (step-macro-engine!
     st-anti-stalker
     (mk-step-input #:frame 9600 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 650 #:gas 520 #:supply-used 78 #:supply-cap 114
                    #:larva-count 4 #:mineral-harvesters 28 #:gas-harvesters 10
                    #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'evolution-chamber 2 'extractor 4)
                    #:open-slots (hasheq 'larva 4 'hatchery 3 'evolution-chamber 2 'worker 38)
                    #:units (hasheq 'drone 38 'queen 4 'roach 8 'hydralisk 4 'zergling 4 'overlord 12)
                    #:produced-units (hasheq 'zergling 56 'roach 10 'hydralisk 4)
                    #:researched-upgrades '(metabolic-boost)
                    #:owm owm-mass-stalker)))
  (define mix-as (macro-step-output-comp-mix out-anti-stalker))
  (define ords-as (macro-step-output-orders out-anti-stalker))
  (define resvs-as (macro-step-output-reservations out-anti-stalker))
  (check-true (and (<= (hash-ref mix-as 'roach 0.0) 0.13)
                   (>= (+ (hash-ref mix-as 'hydralisk 0.0)
                          (hash-ref mix-as 'lurker 0.0)
                          (hash-ref mix-as 'zergling 0.0))
                       0.80)
                   (or (orders-have-sym? ords-as 'lurker-den)
                       (reservations-have-sym? resvs-as 'lurker-den)))
              "w44-7d1: >= 0.65 Stalker share on 3 bases damps un-upgraded Roach, boosts Hydra/Lurker/Ling, and promotes LurkerDen")
  (check-true (and (or (orders-have-sym? ords-as 'zerg-missile-weapons-1)
                       (reservations-have-sym? resvs-as 'zerg-missile-weapons-1))
                   (or (orders-have-sym? ords-as 'zerg-ground-armor-1)
                       (reservations-have-sym? resvs-as 'zerg-ground-armor-1)))
              "w44-7d2: W58-P0-3C(v) live Roach+Hydra supply (24) > Zergling supply (2) pairs zerg-missile-weapons-1 alongside zerg-ground-armor-1")

  ;; 7e1 (W44-P1-2): < 16-worker BO geyser stoichiometry yields G* = 3 (not clamped to 1 at 13 harvesters!)
  (define inp-13-12
    (mk-step-input #:frame 1400 #:race 'Zerg #:enemy-race 'Zerg
                   #:minerals 90 #:gas 40 #:supply-used 14 #:supply-cap 14
                   #:larva-count 1 #:mineral-harvesters 12 #:gas-harvesters 1
                   #:ready-bldgs (hasheq 'hatchery 1 'extractor 1 'spawning-pool 1)
                   #:units (hasheq 'drone 13 'overlord 1)))
  (define rep-13-bo
    (compute-flow-stoichiometry (make-resource-ledger inp-13-12) inp-13-12
                                #:bo-saturate-geysers? #t #:active-gas-pull-count 0))
  (define rep-13-nobo
    (compute-flow-stoichiometry (make-resource-ledger inp-13-12) inp-13-12
                                #:bo-saturate-geysers? #f #:active-gas-pull-count 0))
  (check-equal? (flow-stoichiometry-report-target-gas-workers rep-13-bo) 3
                "w44-7e1a: At 13 harvesters with bo-saturate-geysers?=#t & pull=0, G* saturates 3/3")
  (check-equal? (flow-stoichiometry-report-target-gas-workers rep-13-nobo) 1
                "w44-7e1b: Without bo-saturate-geysers?, 13 harvesters preserves 12-mineral backbone (G* = 1)")

  ;; 7f1-7f2 (W44-P1-2): Epistemic fog-staleness timing caution (> 90s in 210..380s) & Besieged W* brake
  (define owm-stale-prod (make-opponent-world-model 'Terran))
  (void (step-opponent-world-model!
         owm-stale-prod
         (hash 'frame 1800 'enemy-race 'Terran 'our-race 'Zerg
               'ally-units (list (hash 'id 1 'type 'overlord 'x 155.0 'y 155.0 'flying? #t))
               'enemy-buildings (list (hash 'id 801 'type 'command-center 'x 160.0 'y 160.0)
                                      (hash 'id 802 'type 'barracks 'x 152.0 'y 154.0)))))
  (void (step-opponent-world-model!
         owm-stale-prod
         (hash 'frame 6600 'enemy-race 'Terran 'our-race 'Zerg
               'ally-units (list (hash 'id 1 'type 'overlord 'x 40.0 'y 40.0 'flying? #t))
               'enemy-buildings '())))
  (check-true (> (owm-enemy-production-staleness-sec owm-stale-prod 6600) 90.0)
              "w44-7f1a: Unseen enemy production past 294s reports > 90s production staleness")
  (define st-fog-caut (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-fog-caut #t)
  (define out-fog-caut
    (step-macro-engine!
     st-fog-caut
     (mk-step-input #:frame 6600 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 350 #:gas 100 #:supply-used 62 #:supply-cap 86
                    #:larva-count 4 #:mineral-harvesters 38 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'baneling-nest 1 'extractor 2)
                    #:open-slots (hasheq 'larva 4 'hatchery 3 'worker 44)
                    #:units (hasheq 'drone 44 'queen 3 'zergling 14 'overlord 9)
                    #:owm owm-stale-prod)))
  (define owm-fresh-prod (make-opponent-world-model 'Terran))
  (void (step-opponent-world-model!
         owm-fresh-prod
         (hash 'frame 6400 'enemy-race 'Terran 'our-race 'Zerg
               'ally-units (list (hash 'id 1 'type 'overlord 'x 155.0 'y 155.0 'flying? #t))
               'enemy-buildings (list (hash 'id 801 'type 'command-center 'x 160.0 'y 160.0)
                                      (hash 'id 802 'type 'barracks 'x 152.0 'y 154.0)))))
  (define st-fresh-caut (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-fresh-caut #t)
  (define out-fresh-caut
    (step-macro-engine!
     st-fresh-caut
     (mk-step-input #:frame 6600 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 350 #:gas 100 #:supply-used 62 #:supply-cap 86
                    #:larva-count 4 #:mineral-harvesters 38 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'baneling-nest 1 'extractor 2)
                    #:open-slots (hasheq 'larva 4 'hatchery 3 'worker 44)
                    #:units (hasheq 'drone 44 'queen 3 'zergling 14 'overlord 9)
                    #:owm owm-fresh-prod)))
  (check-true (and (<= (macro-step-output-worker-target out-fog-caut) 44)
                   (< (macro-step-output-worker-target out-fog-caut)
                      (macro-step-output-worker-target out-fresh-caut))
                   (not (orders-have-sym? (macro-step-output-orders out-fog-caut) 'drone))
                   (> (macro-step-output-army-safety-floor out-fog-caut) 18.0))
              "w44-7f1b: > 90s production fog staleness on <= 2 enemy bases with 0 T2/T3 raises s-safe & halts blind droning vs fresh scout")

  (define fp-besieged-tanks
    (build-frame-perception
     11000
     (list (mk-fp-unit 501 'probe 32.0 32.0) (mk-fp-unit 502 'stalker 48.0 32.0))
     (list (mk-fp-unit 511 'nexus 32.0 32.0) (mk-fp-unit 512 'nexus 52.0 32.0))
     (list (mk-fp-unit 591 'siege-tank-sieged 64.0 32.0) ; 12t <= 18t of Natural Nexus!
           (mk-fp-unit 592 'siege-tank-sieged 65.0 33.0)
           (mk-fp-unit 593 'marine 62.0 32.0)
           (mk-fp-unit 594 'marine 63.0 31.0))
     '() #:race 'Protoss #:minerals 550 #:vespene 180 #:supply-used 34 #:supply-cap 78))
  (define st-besieged (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-besieged #t)
  (define out-besieged
    (step-macro-engine!
     st-besieged
     (mk-step-input #:frame 11000 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 550 #:gas 180 #:supply-used 34 #:supply-cap 78
                    #:mineral-harvesters 20 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 6 'warp-gate 4 'cybernetics-core 1 'robotics-facility 1 'assimilator 2)
                    #:open-slots (hasheq 'nexus 2 'townhall-any 2 'warp-gate 4 'robotics-facility 1 'worker 26)
                    #:units (hasheq 'probe 26 'stalker 4)
                    #:researched-upgrades '(warp-gate-research)
                    #:perception fp-besieged-tanks
                    #:owm (mk-owm-summary #:frame 11000 #:enemy-race 'Terran #:confirmed-bases 2
                                          #:believed-army-sup 42 #:believed-army-val 2600
                                          #:known-units (hasheq 'siege-tank-sieged 3 'marine 18)))))
  (check-true (and (<= (macro-step-output-worker-target out-besieged) 26)
                   (not (orders-have-sym? (macro-step-output-orders out-besieged) 'probe)))
              "w44-7f2: Besieged depleted army (< 0.45 * s-safe) clamps W* <= max(16, workers) and trains 0 Probes"))

;; -----------------------------------------------------------------------------
;; 8. Wave 45 Macro, OWM & Pro-Parity Regressions (Targets 1..6)
;; -----------------------------------------------------------------------------
(let ()
  ;; (w45-o1a) OWM Causal Ready-Frame Floor & >90s Map-Silence Ninja Cap
  (define owm-causal (make-opponent-world-model 'Terran))
  (define pads-6 (list (cons 140.0 144.0) (cons 122.0 150.0) (cons 106.0 156.0)
                       (cons 90.0 156.0) (cons 74.0 156.0)))
  (define scouts-all
    (for/list ([pt (in-list pads-6)] [i (in-naturals)])
      (hasheq 'id (+ 10 i) 'type 'viking-fighter 'x (car pt) 'y (cdr pt) 'flying? #t 'hp 135)))
  (define main-cc (list (hasheq 'id 901 'type 'orbital-command 'x 160.0 'y 160.0 'hp 1500 'build-progress 1.0)))
  (define two-ccs (cons (hasheq 'id 902 'type 'command-center 'x 140.0 'y 144.0 'hp 1500 'build-progress 1.0) main-cc))
  (void (step-opponent-world-model!
         owm-causal
         (hasheq 'frame 20000 'enemy-race 'Terran 'our-race 'Terran 'base-x 32.0 'base-y 32.0
                 'natural-x 54.0 'natural-y 36.0 'enemy-x 160.0 'enemy-y 160.0
                 'expansion-pads pads-6 'ally-units scouts-all 'enemy-buildings two-ccs 'enemy-units '())))
  (void (step-opponent-world-model!
         owm-causal
         (hasheq 'frame 53000 'enemy-race 'Terran 'our-race 'Terran 'base-x 32.0 'base-y 32.0
                 'natural-x 54.0 'natural-y 36.0 'enemy-x 160.0 'enemy-y 160.0
                 'expansion-pads pads-6 'ally-units scouts-all 'enemy-buildings main-cc 'enemy-units '()
                 'dead-unit-tags '(902))))
  (define s-within-build
    (step-opponent-world-model!
     owm-causal
     (hasheq 'frame 54500 'enemy-race 'Terran 'our-race 'Terran 'base-x 32.0 'base-y 32.0
             'natural-x 54.0 'natural-y 36.0 'enemy-x 160.0 'enemy-y 160.0
             'expansion-pads pads-6 'ally-units '() 'enemy-buildings main-cc 'enemy-units '())))
  (check-true (and (= (owm-estimated-enemy-bases owm-causal) 1)
                   (< (opponent-world-summary-unaccounted-minerals s-within-build) 1500))
              "w45-o1a: Sight-cleared pads cannot inflate bases before t_clear + 1590f (causal ready-frame floor)")
  (for ([k (in-range 1 13)])
    (void (step-opponent-world-model!
           owm-causal
           (hasheq 'frame (+ 54500 (* k 200)) 'enemy-race 'Terran 'our-race 'Terran 'base-x 32.0 'base-y 32.0
                   'natural-x 54.0 'natural-y 36.0 'enemy-x 160.0 'enemy-y 160.0 'expansion-pads pads-6
                   'ally-units (for/list ([j (in-range 12)])
                                 (hasheq 'id (+ 500 j) 'type 'marauder 'x 50.0 'y 50.0 'hp 125))
                   'enemy-buildings main-cc 'enemy-units '()))))
  (check-true (<= (owm-estimated-enemy-bases owm-causal) 2)
              "w45-o1b: >90s map-control silence after wiping outer expansions caps stale-pad inflation to <= +1 ninja base")

  ;; (w45-open4a) 2-Phoenix Hallucination Guard
  (define owm-phx2 (make-opponent-world-model 'Protoss))
  (define s-phx2
    (step-opponent-world-model!
     owm-phx2
     (hasheq 'frame 6000 'enemy-race 'Protoss 'our-race 'Terran 'base-x 32.0 'base-y 32.0
             'natural-x 54.0 'natural-y 36.0 'enemy-x 160.0 'enemy-y 160.0
             'ally-units (list (hasheq 'id 1 'type 'marine 'x 60.0 'y 60.0 'hp 45))
             'enemy-buildings '()
             'enemy-units (list (hasheq 'id 201 'type 'sentry 'x 90.0 'y 90.0 'hp 40)
                                (hasheq 'id 202 'type 'phoenix 'x 62.0 'y 60.0 'hp 120)
                                (hasheq 'id 203 'type 'phoenix 'x 64.0 'y 60.0 'hp 120)))))
  (check-false (owm-real-phoenix-verified? owm-phx2)
               "w45-open4a1: 2 undetected Phoenixes with Sentry seen do NOT latch real-phoenix-verified?")
  (check-false (hash-has-key? (opponent-world-summary-known-bldg-counts s-phx2) 'stargate)
               "w45-open4a2: 2 undetected Hallucinated Phoenixes do NOT inject phantom stargate")
  ;; W46-OPEN-4a: Detector at 10.0t (> 8.5t) or single frame <= 8.5t must NOT latch real-phoenix-verified?
  (void (step-opponent-world-model!
         owm-phx2
         (hasheq 'frame 6024 'enemy-race 'Protoss 'our-race 'Terran 'base-x 32.0 'base-y 32.0
                 'natural-x 54.0 'natural-y 36.0 'enemy-x 160.0 'enemy-y 160.0
                 'ally-units (list (hasheq 'id 2 'type 'raven 'x 72.0 'y 60.0 'hp 140 'flying? #t)) ; 10.0t > 8.5t
                 'enemy-buildings '()
                 'enemy-units (list (hasheq 'id 202 'type 'phoenix 'x 62.0 'y 60.0 'hp 120)))))
  (void (step-opponent-world-model!
         owm-phx2
         (hasheq 'frame 6032 'enemy-race 'Protoss 'our-race 'Terran 'base-x 32.0 'base-y 32.0
                 'natural-x 54.0 'natural-y 36.0 'enemy-x 160.0 'enemy-y 160.0
                 'ally-units (list (hasheq 'id 2 'type 'raven 'x 72.0 'y 60.0 'hp 140 'flying? #t)) ; 10.0t > 8.5t
                 'enemy-buildings '()
                 'enemy-units (list (hasheq 'id 202 'type 'phoenix 'x 62.0 'y 60.0 'hp 120)))))
  (check-false (owm-real-phoenix-verified? owm-phx2)
               "w46-open4a-dist: Raven at 10.0t (> 8.5t) must NOT latch real-phoenix-verified?")
  (void (step-opponent-world-model!
         owm-phx2
         (hasheq 'frame 6040 'enemy-race 'Protoss 'our-race 'Terran 'base-x 32.0 'base-y 32.0
                 'natural-x 54.0 'natural-y 36.0 'enemy-x 160.0 'enemy-y 160.0
                 'ally-units (list (hasheq 'id 2 'type 'raven 'x 63.0 'y 60.0 'hp 140 'flying? #t)) ; 1.0t <= 8.5t (frame 1)
                 'enemy-buildings '()
                 'enemy-units (list (hasheq 'id 202 'type 'phoenix 'x 62.0 'y 60.0 'hp 120)))))
  (check-false (owm-real-phoenix-verified? owm-phx2)
               "w46-open4a-1f: Single observation frame <= 8.5t inside Raven detector must NOT latch real-phoenix-verified?")
  (void (step-opponent-world-model!
         owm-phx2
         (hasheq 'frame 6048 'enemy-race 'Protoss 'our-race 'Terran 'base-x 32.0 'base-y 32.0
                 'natural-x 54.0 'natural-y 36.0 'enemy-x 160.0 'enemy-y 160.0
                 'ally-units (list (hasheq 'id 2 'type 'raven 'x 63.0 'y 60.0 'hp 140 'flying? #t)) ; 1.0t <= 8.5t (frame 2)
                 'enemy-buildings '()
                 'enemy-units (list (hasheq 'id 202 'type 'phoenix 'x 62.0 'y 60.0 'hp 120)))))
  (check-true (owm-real-phoenix-verified? owm-phx2)
              "w45-open4a3: Active Raven detector <= 8.5t for >= 2 consecutive frames latches real-phoenix-verified?"))

(let ()
  ;; (w45-m1) Zerg post-420s defend-rush worker cap + patch-depletion expansion trigger
  (define fp-zm1-rush
    (build-frame-perception
     22000
     (list (mk-fp-unit 1 'drone 32.0 32.0) (mk-fp-unit 2 'hydralisk 54.0 36.0))
     (list (mk-fp-unit 10 'hatchery 32.0 32.0) (mk-fp-unit 11 'hatchery 54.0 36.0)
           (mk-fp-unit 12 'hatchery 74.0 42.0) (mk-fp-unit 13 'hive 36.0 54.0))
     (list (mk-fp-unit 901 'siege-tank-sieged 78.0 36.0) ; 24t from Natural (> 18t breach, <= 34t defend-rush)
           (mk-fp-unit 902 'siege-tank-sieged 79.0 37.0)
           (mk-fp-unit 903 'marine 77.0 36.0)
           (mk-fp-unit 904 'marine 78.0 37.0)
           (mk-fp-unit 905 'marauder 77.0 38.0)
           (mk-fp-unit 906 'marauder 78.0 38.0))
     '() #:race 'Zerg #:minerals 420 #:vespene 600 #:supply-used 90 #:supply-cap 130))
  (define st-zm1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-zm1 #t)
  (define out-zm1
    (step-macro-engine!
     st-zm1
     (mk-step-input #:frame 22000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 420 #:gas 600 #:supply-used 90 #:supply-cap 130
                    #:larva-count 5 #:mineral-harvesters 44 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'hatchery 3 'hive 1 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'extractor 4)
                    #:open-slots (hasheq 'larva 5 'hatchery 4 'worker 56)
                    #:units (hasheq 'drone 56 'queen 4 'zergling 12 'roach 4 'hydralisk 4 'overlord 14)
                    #:perception fp-zm1-rush
                    #:anchors-xy (hasheq 'optimal-mineral-slots 32 'live-mining-bases 4)
                    #:owm (mk-owm-summary #:frame 22000 #:enemy-race 'Terran #:confirmed-bases 4
                                          #:believed-army-sup 95 #:believed-army-val 6800
                                          #:imminent-sup 65
                                          #:known-units (hasheq 'siege-tank-sieged 10 'marine 30 'marauder 12)))))
  (check-true (and (eq? (macro-step-output-posture out-zm1) 'defend-rush)
                   (<= (macro-step-output-worker-target out-zm1) 56))
              "w45-m1a: Post-420s Zerg defend-rush outgunned (<0.65*s-safe) caps W* at max(workers, live-slots) instead of 76")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-zm1) 'hatchery)
                  (reservations-have-sym? (macro-step-output-reservations out-zm1) 'hatchery))
              "w45-m1b: Patch-depletion trigger expands when optimal mineral slots < 0.70*workers & >=300M even with 4 live bases")

  ;; (w45-m2) Zerg gas-rich / mineral-depleted yields 300M Ultralisk guard to Brood Lord morph
  (define st-zm2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-zm2 #t)
  (define out-zm2
    (step-macro-engine!
     st-zm2
     (mk-step-input #:frame 30000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 170 #:gas 950 #:supply-used 186 #:supply-cap 200
                    #:larva-count 4 #:mineral-harvesters 6 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'hatchery 3 'hive 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                                          'hydralisk-den 1 'lurker-den 1 'ultralisk-cavern 1 'evolution-chamber 2
                                          'spire 1 'greater-spire 1 'infestation-pit 1 'extractor 8)
                    #:total-bldgs (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                                          'hydralisk-den 1 'lurker-den 1 'ultralisk-cavern 1 'evolution-chamber 2
                                          'spire 1 'greater-spire 1 'infestation-pit 1 'extractor 8)
                    #:open-slots (hasheq 'larva 4 'corruptor 8 'hatchery 4 'worker 18)
                    #:units (hasheq 'drone 66 'queen 4 'overseer 2 'corruptor 8 'zergling 10 'overlord 18)
                    #:researched-upgrades '(metabolic-boost centrifical-hooks glial-reconstitution grooved-spines
                                            muscular-augments seismic-spines adaptive-talons zergling-attackspeed
                                            zerg-melee-weapons-3 zerg-missile-weapons-3 zerg-ground-armor-3)
                    #:anchors-xy (hasheq 'optimal-mineral-slots 12 'live-mining-bases 1)
                    #:owm (mk-owm-summary #:frame 30000 #:enemy-race 'Terran #:confirmed-bases 4
                                          #:believed-army-sup 80 #:believed-army-val 5500
                                          #:known-units (hasheq 'siege-tank-sieged 8 'marauder 16 'marine 20)))))
  (check-true (and (or (orders-have-sym? (macro-step-output-orders out-zm2) 'brood-lord)
                       (reservations-have-sym? (macro-step-output-reservations out-zm2) 'brood-lord))
                   (not (reservations-have-sym? (macro-step-output-reservations out-zm2) 'ultralisk)))
              "w45-m2: Gas-rich (>=400G) / mineral-depleted (<200M, <8 M/s) Zerg yields Ultralisk guard to Brood Lord morph")

  ;; (w45-open3) ZvZ fast-Lair/Spire: 0 Baneling burn, Lair ahead of RoachWarren, & 4..6 AA Queens
  (define st-z3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-z3 #t)
  (define out-z3
    (step-macro-engine!
     st-z3
     (mk-step-input #:frame 4200 #:race 'Zerg #:enemy-race 'Zerg
                    #:minerals 350 #:gas 140 #:supply-used 36 #:supply-cap 52
                    #:larva-count 4 #:mineral-harvesters 18 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'baneling-nest 1 'extractor 1)
                    #:open-slots (hasheq 'larva 4 'zergling 10 'townhall-any 2 'hatchery 2 'worker 21)
                    #:units (hasheq 'drone 21 'queen 1 'zergling 10 'overlord 5)
                    #:owm (mk-owm-summary #:frame 4200 #:enemy-race 'Zerg #:confirmed-bases 1 #:confirmed-geysers 2
                                          #:known-bldgs (hasheq 'hatchery 1 'lair 1 'extractor 2 'spire 1)
                                          #:known-units (hasheq)))))
  (check-false (orders-have-sym? (macro-step-output-orders out-z3) 'baneling)
               "w45-open3a: Fast-Lair/Spire ZvZ with <200 light ground caps Baneling morphs to 0 before Lair+AA")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-z3) 'lair)
                  (reservations-have-sym? (macro-step-output-reservations out-z3) 'lair))
              "w45-open3b: Fast-Lair/Spire ZvZ promotes Lair ahead of RoachWarren")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-z3) 'queen)
                  (reservations-have-sym? (macro-step-output-reservations out-z3) 'queen))
              "w45-open3c: Fast-Lair/Spire ZvZ immediately unlocks 0-gas anti-air Queens"))

(let ()
  ;; (w45-open3d) PvZ defend-rush on >=2 bases with >=28 Probes scales to 4-5 Gateways
  (define st-pvz4 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-pvz4 #t)
  (define out-pvz4
    (step-macro-engine!
     st-pvz4
     (mk-step-input #:frame 6500 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 400 #:gas 100 #:supply-used 62 #:supply-cap 86
                    #:mineral-harvesters 28 #:gas-harvesters 8
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 5 'gateway 3 'cybernetics-core 1 'robotics-facility 1 'assimilator 3)
                    #:open-slots (hasheq 'gateway 0 'robotics-facility 0 'worker 36)
                    #:units (hasheq 'probe 36 'stalker 4 'zealot 2 'immortal 1)
                    #:owm (mk-owm-summary #:frame 6500 #:enemy-race 'Zerg #:confirmed-bases 2
                                          #:believed-army-sup 48 #:believed-army-val 2600
                                          #:imminent-sup 36
                                          #:known-units (hasheq 'roach 10 'zergling 30)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-pvz4) 'gateway)
              "w45-open3d: PvZ defend-rush on 2 bases with 36 Probes scales defensive Gateways to 4-5")

  ;; (w45-m3 & w45-open5) Mech/SkyTerran anti-turtle BC hoist + StarportTechLab unstarve + Reactor->TechLab swap
  (define st-bc (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-bc #t)
  (define inp-bc
    (mk-step-input #:frame 26000 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 1800 #:gas 1100 #:supply-used 140 #:supply-cap 200
                   #:mineral-harvesters 50 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'orbital-command 5 'barracks 2 'barracks-reactor 2
                                         'factory 3 'factory-techlab 3 'starport 4 'starport-techlab 1
                                         'starport-reactor 3 'armory 2 'engineering-bay 2 'fusion-core 1 'refinery 8)
                   #:open-slots (hasheq 'starport 1 'starport-techlab 1 'starport-reactor 0 'factory-techlab 3 'worker 66)
                   #:units (hasheq 'scv 66 'marine 4 'siege-tank 10 'viking-fighter 6 'liberator 6 'raven 2)
                   #:researched-upgrades '(terran-vehicle-weapons-2 terran-ship-weapons-2 weapon-refit advanced-ballistics)
                   #:owm (mk-owm-summary #:frame 26000 #:enemy-race 'Terran #:confirmed-bases 1
                                         #:believed-army-sup 42 #:believed-army-val 3200
                                         #:known-bldgs (hasheq 'orbital-command 1 'missile-turret 4 'bunker 6)
                                         #:known-units (hasheq 'siege-tank-sieged 10))))
  (define out-bc (step-macro-engine! st-bc inp-bc))
  (check-true (and (>= (hash-ref (macro-step-output-comp-mix out-bc) 'battlecruiser 0.0) 0.175)
                   (>= (hash-ref (macro-step-output-comp-mix out-bc) 'liberator 0.0) 0.115))
              "w45-m3a: Anti-turtle BC >= 0.18 & Liberator >= 0.12 hoisted even when live Bio supply < 16")
  (check-true (orders-have-sym? (macro-step-output-orders out-bc) 'battlecruiser)
              "w45-open5a: StarportTechLab unstarved so Battlecruiser trains ahead of Viking/Lib on lone TechLab")
  (define ldg-swap (make-resource-ledger (struct-copy macro-step-input inp-bc
                                                      [open-slots (hasheq 'starport 6 'starport-techlab 1
                                                                          'starport-reactor 6 'starport-bare 0)])))
  (define addons-bc (plan-terran-addons! ldg-swap inp-bc (macro-step-output-comp-mix out-bc) #t))
  (check-true (>= (hash-ref addons-bc 'starport-techlab 0) 2)
              "w45-open5b: Post-FusionCore StarportTechLab floor >= ceil(0.50 * n-rdy) (>= 2 on 4 Starports)")
  (check-false (or (for/or ([r (in-list (ledger-committed-requests ldg-swap))])
                     (and (memq (ledger-request-action-kind r) '(addon swap-addon))
                          (eq? (ledger-request-id r) 'starport-techlab)))
                   (for/or ([rv (in-list (resource-ledger-reservations ldg-swap))])
                     (eq? (ledger-request-id (ledger-reservation-req rv)) 'starport-techlab)))
               "w45-open5c: W62-P0-2A 0 naked Starports emits zero starport-techlab addon/swap-addon commands or reservations"))

(let ()
  ;; (w45-open4b & w45-open4c) TvP GhostAcademy >=5 Rax gate + Ghost/Marauder Zeno lock fix
  (define st-g4 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-g4 #t)
  (define out-g4
    (step-macro-engine!
     st-g4
     (mk-step-input #:frame 11000 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 360 #:gas 200 #:supply-used 90 #:supply-cap 130
                    #:mineral-harvesters 36 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'barracks 4 'barracks-techlab 2 'barracks-reactor 2
                                          'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                          'engineering-bay 1 'refinery 4)
                    #:open-slots (hasheq 'barracks-techlab 2 'barracks-reactor 4 'worker 48)
                    #:units (hasheq 'scv 48 'marine 14 'marauder 8 'medivac 2)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells)
                    #:owm (mk-owm-summary #:frame 11000 #:enemy-race 'Protoss #:confirmed-bases 3
                                          #:known-units (hasheq 'stalker 14 'immortal 3 'colossus 2)))))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-g4) 'ghost-academy)
                   (reservations-have-sym? (macro-step-output-reservations out-g4) 'ghost-academy))
               "w45-open4b: 4-Rax TvP with 0 Archon/HT and <8 Zealots (<130 sup) blocks premature GhostAcademy")
  (define st-gz (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-gz #t)
  (define out-gz
    (step-macro-engine!
     st-gz
     (mk-step-input #:frame 13500 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 120 #:gas 260 #:supply-used 120 #:supply-cap 150
                    #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'barracks 5 'barracks-techlab 1 'barracks-reactor 4
                                          'ghost-academy 1 'factory 1 'starport 1 'starport-reactor 1 'refinery 6)
                    #:open-slots (hasheq 'barracks-techlab 1 'barracks-reactor 8 'worker 52)
                    #:units (hasheq 'scv 52 'marine 20 'marauder 10 'medivac 4)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells)
                    #:owm (mk-owm-summary #:frame 13500 #:enemy-race 'Protoss #:confirmed-bases 3
                                          #:known-units (hasheq 'zealot 16 'archon 3 'high-templar 2)))))
  (check-false (orders-have-sym? (macro-step-output-orders out-gz) 'marauder)
               "w45-open4c: Marauder (100M) does NOT Zeno-steal lone BarracksTechLab/minerals from 150M/125G Ghost")

  ;; (w45-m4) 0G gas-depleted mineral-flush unlock past 176/200 supply
  (define st-0g (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-0g #t)
  (define out-0g
    (step-macro-engine!
     st-0g
     (mk-step-input #:frame 54000 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 1750 #:gas 0 #:supply-used 176 #:supply-cap 200
                    #:mineral-harvesters 20 #:gas-harvesters 1
                    #:ready-bldgs (hasheq 'orbital-command 6 'barracks 6 'barracks-reactor 4 'barracks-techlab 2
                                          'factory 2 'factory-techlab 2 'starport 4 'starport-reactor 3 'starport-techlab 1
                                          'armory 1 'engineering-bay 2 'fusion-core 1)
                    #:open-slots (hasheq 'barracks-reactor 8 'barracks-techlab 2 'worker 21)
                    #:units (hasheq 'scv 74 'marine 6 'marauder 14 'hellbat 14 'liberator 12 'medivac 8 'raven 2)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells)
                    #:owm (mk-owm-summary #:frame 54000 #:enemy-race 'Terran #:confirmed-bases 1
                                          #:known-units (hasheq 'siege-tank-sieged 10)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-0g) 'marine)
              "w45-m4: Gas-depleted (0G, <1.2 G/s) sets splash-filler-supply-reserve=0 and flushes Marines past 176/200"))

(let ()
  ;; (w45-pro1) Terran Sensor Tower trigger (>=3 bases + EngineeringBay + >=420s + comfortable bank)
  (define st-st (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-st #t)
  (define out-st
    (step-macro-engine!
     st-st
     (mk-step-input #:frame 11200 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 900 #:gas 550 #:supply-used 130 #:supply-cap 170
                    #:mineral-harvesters 48 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'barracks 5 'barracks-reactor 3 'barracks-techlab 2
                                          'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                          'engineering-bay 2 'armory 2 'ghost-academy 1 'refinery 6)
                    #:total-bldgs (hasheq 'orbital-command 4 'barracks 5 'barracks-reactor 3 'barracks-techlab 2
                                          'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                          'engineering-bay 2 'armory 2 'ghost-academy 1 'refinery 6)
                    #:open-slots (hasheq 'barracks-reactor 0 'barracks-techlab 0 'factory-techlab 0
                                         'starport-reactor 0 'engineering-bay 0 'armory 0 'worker 60)
                    #:units (hasheq 'scv 60 'marine 28 'marauder 8 'siege-tank 4 'medivac 4)
                    #:anchors-xy (hasheq 'third (cons 80.0 60.0) 'natural (cons 54.0 36.0))
                    #:researched-upgrades '(stimpack combat-shield concussive-shells drilling-claws
                                            terran-infantry-weapons-1 terran-infantry-armor-1)
                    #:owm (mk-owm-summary #:frame 11200 #:enemy-race 'Zerg #:confirmed-bases 4
                                          #:known-units (hasheq 'zergling 20 'baneling 8 'hydralisk 10)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-st) 'sensor-tower)
              "w45-pro1: 3+ base Terran past 420s with ready EngineeringBay and comfortable bank builds Sensor Tower")

  ;; (w45-pro2) Zerg Neural Parasite upgrade trigger vs high-value capitals/massive units
  (define st-np (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-np #t)
  (define out-np
    (step-macro-engine!
     st-np
     (mk-step-input #:frame 16000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 750 #:gas 550 #:supply-used 140 #:supply-cap 180
                    #:larva-count 4 #:mineral-harvesters 50 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'hatchery 3 'hive 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                                          'hydralisk-den 1 'lurker-den 1 'ultralisk-cavern 1 'spire 1
                                          'infestation-pit 1 'evolution-chamber 2 'spore-crawler 4 'extractor 8)
                    #:total-bldgs (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                                          'hydralisk-den 1 'lurker-den 1 'ultralisk-cavern 1 'spire 1
                                          'infestation-pit 1 'evolution-chamber 2 'spore-crawler 4 'extractor 8)
                    #:open-slots (hasheq 'larva 4 'infestation-pit 1 'evolution-chamber 0 'worker 66)
                    #:units (hasheq 'drone 66 'queen 6 'overseer 2 'infestor 3 'hydralisk 16 'roach 10
                                    'corruptor 6 'viper 2 'ultralisk 2 'overlord 20)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines muscular-augments
                                            seismic-spines adaptive-talons zergling-attackspeed)
                    #:owm (mk-owm-summary #:frame 16000 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:known-units (hasheq 'thor 4 'battlecruiser 2 'siege-tank 4)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-np) 'neural-parasite)
                  (reservations-have-sym? (macro-step-output-reservations out-np) 'neural-parasite))
              "w45-pro2: Zerg with ready InfestationPit + Infestors vs Thors/BCs researches Neural Parasite"))

;; =============================================================================
;; Wave 46 Lane 4 Regression Tests (W46-OPEN-2, O2a, O4, W46-OPEN-4c, O5, O7b)
;; =============================================================================
(let ()
  ;; (w46-open2) TvP Proxy Stargate Oracle + Stalker under defend-rush (#5184803):
  ;; Prioritize Widow Mine on ready Factory & Marines on idle Rax ahead of EBay/MissileTurret escrow, and defer Stimpack (< 6 Bio)
  (define fp-tvp-sg
    (build-frame-perception
     5400
     (list (mk-fp-unit 1 'scv 32.0 32.0) (mk-fp-unit 2 'marine 36.0 32.0) (mk-fp-unit 3 'marine 37.0 32.0))
     (list (mk-fp-unit 10 'orbital-command 32.0 32.0) (mk-fp-unit 11 'barracks 40.0 32.0)
           (mk-fp-unit 12 'barracks-techlab 42.0 32.0) (mk-fp-unit 13 'factory 38.0 36.0)
           (mk-fp-unit 14 'engineering-bay 35.0 36.0))
     (list (mk-fp-unit 901 'oracle 34.0 33.0) (mk-fp-unit 902 'stalker 46.0 32.0)
           (mk-fp-unit 903 'stalker 47.0 32.0) (mk-fp-unit 904 'stalker 48.0 32.0))
     '() #:race 'Terran #:minerals 130 #:vespene 110 #:supply-used 28 #:supply-cap 46))
  (define st-open2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-open2 #t)
  (define out-open2
    (step-macro-engine!
     st-open2
     (mk-step-input #:frame 5400 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 130 #:gas 110 #:supply-used 28 #:supply-cap 46
                    #:mineral-harvesters 18 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 1 'barracks 1 'barracks-techlab 1 'factory 1
                                          'engineering-bay 1 'refinery 2 'supply-depot 3)
                    #:open-slots (hasheq 'barracks 1 'barracks-techlab 1 'barracks-techlab-research 1
                                         'factory 1 'factory-naked 1 'worker 24)
                    #:units (hasheq 'scv 24 'marine 3)
                    #:perception fp-tvp-sg
                    #:owm (mk-owm-summary #:frame 5400 #:enemy-race 'Protoss #:confirmed-bases 1
                                          #:believed-army-sup 12 #:believed-army-val 950 #:imminent-sup 10
                                          #:known-units (hasheq 'oracle 1 'stalker 4)
                                          #:known-bldgs (hasheq 'stargate 1)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-open2) 'widow-mine)
              "w46-open2a: Ready Factory vs early Oracle immediately prioritizes defensive Widow Mine ahead of Turret")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-open2) 'missile-turret)
                   (reservations-have-sym? (macro-step-output-reservations out-open2) 'missile-turret))
               "w46-open2b: Missile Turret must NOT escrow-block mobile defenders when Rax/Fac idle & ally-sup < 8.0 under defend-rush")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-open2) 'stimpack)
                   (reservations-have-sym? (macro-step-output-reservations out-open2) 'stimpack))
               "w46-open2c: Defer Stimpack research while < 6 Bio units exist under active defend-rush")

  ;; (w46-o2a) Mass Tempest anti-Massive physics (#5183222): Carrier penalized vs 15 Tempests while non-Massive Void Ray discounted
  (define inp-tempest15
    (mk-step-input #:frame 17000 #:race 'Protoss #:enemy-race 'Protoss
                   #:minerals 900 #:gas 700 #:supply-used 130 #:supply-cap 170
                   #:mineral-harvesters 48 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'nexus 4 'gateway 8 'cybernetics-core 1 'twilight-council 1
                                         'stargate 3 'fleet-beacon 1 'robotics-facility 1 'assimilator 8)
                   #:units (hasheq 'probe 66 'stalker 14 'void-ray 4)
                   #:owm (mk-owm-summary #:frame 17000 #:enemy-race 'Protoss #:confirmed-bases 4
                                         #:known-units (hasheq 'tempest 15 'stalker 8)
                                         #:known-bldgs (hasheq 'stargate 4 'fleet-beacon 1))))
  (define sc-temp15 (score-candidate-combat-units inp-tempest15 (hasheq 'tempest 15.0 'stalker 8.0)))
  (check-true (and (> (hash-ref sc-temp15 'stalker 0.0) (hash-ref sc-temp15 'carrier 0.0))
                   (<= (hash-ref sc-temp15 'void-ray 0.0) 1e-6))
              "w46-o2a: W58-P0-3C(iii) PvP vs 15 Tempests zeroes Void Ray and ranks non-Massive Stalker strictly above Massive Carrier")

  ;; (w46-o4) GreaterSpire Brood Lord protection under mixed Air+Ground (#5183112):
  (define st-bl4 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-bl4 #t)
  (define out-bl4
    (step-macro-engine!
     st-bl4
     (mk-step-input #:frame 22000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 220 #:gas 260 #:supply-used 150 #:supply-cap 184
                    #:larva-count 4 #:mineral-harvesters 48 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'hatchery 5 'hive 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                                          'spire 1 'greater-spire 1 'hydralisk-den 1 'lurker-den 1
                                          'infestation-pit 1 'ultralisk-cavern 1 'evolution-chamber 2
                                          'spore-crawler 5 'extractor 8)
                    #:open-slots (hasheq 'larva 4 'corruptor 18 'evolution-chamber 0 'spire 0 'greater-spire 0 'lurker-den 0 'worker 66)
                    #:units (hasheq 'drone 66 'queen 6 'overseer 2 'viper 2 'corruptor 18 'hydralisk 8 'overlord 22)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines muscular-augments
                                            seismic-spines adaptive-talons
                                            zerg-melee-weapons-1 zerg-ground-armor-1 zerg-melee-weapons-2 zerg-ground-armor-2
                                            zerg-flyer-weapons-1 zerg-flyer-armor-1)
                    #:owm (mk-owm-summary #:frame 22000 #:enemy-race 'Terran #:confirmed-bases 5
                                          #:believed-army-sup 80 #:believed-army-val 8000 #:imminent-sup 40
                                          #:known-units (hasheq 'battlecruiser 5 'siege-tank-sieged 10 'marine 20)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-bl4) 'brood-lord)
              "w46-o4: Ready GreaterSpire + >=0.85x AA supply + >=800 ground siege morphs Brood Lord even with avail-min < 300")

  ;; (w46-open4c) Observer #3+ gated on Robo opportunity cost vs >= 4 Cyclones/Siege Tanks (#5183113)
  (define inp-obs-mech
    (mk-step-input #:frame 14000 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 300 #:gas 200 #:supply-used 110 #:supply-cap 150
                   #:mineral-harvesters 44 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'nexus 4 'gateway 6 'robotics-facility 1 'robotics-bay 1 'assimilator 6)
                   #:open-slots (hasheq 'robotics-facility 1 'gateway 6 'worker 58)
                   #:units (hasheq 'probe 58 'stalker 16 'immortal 1 'observer 2)
                   #:owm (mk-owm-summary #:frame 14000 #:enemy-race 'Terran #:confirmed-bases 4
                                         #:known-units (hasheq 'cyclone 12 'widow-mine 6 'banshee 2))))
  (check-true (< (compute-marginal-detector-net-value inp-obs-mech #:n-det 2 #:cloak-risk 0.95
                                                      #:comp-mix (hasheq 'immortal 0.35 'stalker 0.45 'colossus 0.20)
                                                      #:enemy-dist (hasheq 'cyclone 12.0 'widow-mine 6.0 'banshee 2.0))
                 0.0)
              "w46-open4c: Observer #3 gated negative when Robo is needed for Immortal/Colossus deficit vs >= 4 Cyclones")
  (check-true (> (compute-marginal-detector-net-value inp-obs-mech #:n-det 1 #:cloak-risk 0.95
                                                      #:comp-mix (hasheq 'immortal 0.35 'stalker 0.45 'colossus 0.20)
                                                      #:enemy-dist (hasheq 'cyclone 12.0 'widow-mine 6.0 'banshee 2.0))
                 0.0)
              "w46-open4c-base: Observer #2 remains positive even vs mass Cyclones")

  ;; (w46-o5) Zero-gas blackout recovery under defend-rush + depleted geysers at dead base (#5183112 / #5183218)
  (define fp-z-0gas
    (build-frame-perception
     20000
     (list (mk-fp-unit 1 'drone 32.0 32.0) (mk-fp-unit 2 'zergling 44.0 32.0))
     (list (mk-fp-unit 10 'hatchery 32.0 32.0) (mk-fp-unit 11 'hatchery 56.0 32.0)
           (hash-set (mk-fp-unit 20 'extractor 120.0 120.0) 'vespene-contents 0) ; depleted at dead base
           (hash-set (mk-fp-unit 21 'extractor 126.0 120.0) 'vespene-contents 0)) ; depleted at dead base
     (list (mk-fp-unit 901 'marine 68.0 32.0) (mk-fp-unit 902 'marine 69.0 32.0)
           (mk-fp-unit 903 'siege-tank-sieged 70.0 32.0))
     '() #:race 'Zerg #:minerals 30 #:vespene 20 #:supply-used 60 #:supply-cap 90))
  (define st-o5 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-o5 #t)
  (define out-o5
    (step-macro-engine!
     st-o5
     (mk-step-input #:frame 20000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 30 #:gas 20 #:supply-used 60 #:supply-cap 90
                    #:larva-count 4 #:mineral-harvesters 40 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2)
                    #:open-slots (hasheq 'larva 4 'worker 40)
                    #:units (hasheq 'drone 40 'zergling 10 'overlord 12)
                    #:perception fp-z-0gas
                    #:owm (mk-owm-summary #:frame 20000 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:believed-army-sup 40 #:believed-army-val 3000 #:imminent-sup 25
                                          #:known-units (hasheq 'marine 12 'siege-tank-sieged 4)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-o5) 'extractor)
              "w46-o5a: 0 active geysers + gas<150 under defend-rush builds 25M Extractor immediately at 30M despite depleted Extractors")
  ;; When avail-min < geyser_min_cost (15M < 25M), place T1-core reservation so Zerglings cannot Zeno-drain gas recovery
  (define st-o5-res (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-o5-res #t)
  (define out-o5-res
    (step-macro-engine!
     st-o5-res
     (mk-step-input #:frame 20000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 15 #:gas 20 #:supply-used 60 #:supply-cap 90
                    #:larva-count 4 #:mineral-harvesters 40 #:gas-harvesters 0
                    #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 2)
                    #:open-slots (hasheq 'larva 4 'worker 40)
                    #:units (hasheq 'drone 40 'zergling 10 'overlord 12)
                    #:perception fp-z-0gas
                    #:owm (mk-owm-summary #:frame 20000 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:believed-army-sup 40 #:believed-army-val 3000 #:imminent-sup 25
                                          #:known-units (hasheq 'marine 12 'siege-tank-sieged 4)))))
  (check-true (reservations-have-sym? (macro-step-output-reservations out-o5-res) 'extractor)
              "w46-o5b: 0 active geysers + avail-min < 25M places T1-core Extractor reservation against Zergling Zeno-drain")
  ;; When eff-active-t-geysers == 1 on >= 2 bases with gas < 150 & workers >= 24, lower defend-rush gate to geyser_min_cost + 75 (150M P/T)
  (define fp-p-1gas
    (build-frame-perception
     18000
     (list (mk-fp-unit 1 'probe 32.0 32.0) (mk-fp-unit 2 'stalker 48.0 32.0))
     (list (mk-fp-unit 10 'nexus 32.0 32.0) (mk-fp-unit 11 'nexus 56.0 32.0)
           (hash-set (mk-fp-unit 20 'assimilator 30.0 32.0) 'vespene-contents 1200))
     (list (mk-fp-unit 901 'marine 68.0 32.0) (mk-fp-unit 902 'marauder 69.0 32.0)
           (mk-fp-unit 903 'siege-tank-sieged 70.0 32.0))
     '() #:race 'Protoss #:minerals 165 #:vespene 40 #:supply-used 52 #:supply-cap 78))
  (define st-o5-1g (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-o5-1g #t)
  (define out-o5-1g
    (step-macro-engine!
     st-o5-1g
     (mk-step-input #:frame 18000 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 165 #:gas 40 #:supply-used 52 #:supply-cap 78
                    #:mineral-harvesters 27 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 5 'gateway 4 'cybernetics-core 1 'assimilator 1)
                    #:open-slots (hasheq 'gateway 4 'worker 30)
                    #:units (hasheq 'probe 30 'stalker 8 'zealot 2)
                    #:perception fp-p-1gas
                    #:owm (mk-owm-summary #:frame 18000 #:enemy-race 'Terran #:confirmed-bases 2
                                          #:believed-army-sup 30 #:believed-army-val 2200 #:imminent-sup 20
                                          #:known-units (hasheq 'marine 12 'marauder 4 'siege-tank-sieged 2)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-o5-1g) 'assimilator)
              "w46-o5c: 1 active geyser on >=2b + gas<150 + workers>=24 unlocks 2nd Assimilator at 165M (<350M) under defend-rush")

  ;; (w46-o7b) Smooth unseen army belief decay toward 0 after >= 90s silence on late-game mined-out economy (#5183106)
  (define owm-o7b (make-opponent-world-model 'Terran))
  (void (step-opponent-world-model!
         owm-o7b
         (hasheq 'frame 45000 'enemy-race 'Terran 'our-race 'Terran 'base-x 32.0 'base-y 32.0
                 'natural-x 54.0 'natural-y 36.0 'enemy-x 160.0 'enemy-y 160.0
                 'collection-rate-minerals 0
                 'ally-units (list (hasheq 'id 1 'type 'marine 'x 50.0 'y 50.0 'hp 45)
                                   (hasheq 'id 2 'type 'viking-fighter 'x 52.0 'y 50.0 'hp 135 'flying? #t))
                 'enemy-buildings (list (hasheq 'id 301 'type 'orbital-command 'x 160.0 'y 160.0 'hp 1500))
                 'enemy-units (list (hasheq 'id 401 'type 'battlecruiser 'x 150.0 'y 150.0 'hp 550)))))
  (define s-o7b-0 (opponent-world-model-last-summary owm-o7b))
  (define s-o7b-end
    (for/fold ([last-s s-o7b-0]) ([k (in-range 1 32)]) ; 31 * 224f = 310s (> 90s silence + > 7 half-lives)
      (step-opponent-world-model!
       owm-o7b
       (hasheq 'frame (+ 45000 (* k 224)) 'enemy-race 'Terran 'our-race 'Terran 'base-x 32.0 'base-y 32.0
               'natural-x 54.0 'natural-y 36.0 'enemy-x 160.0 'enemy-y 160.0
               'collection-rate-minerals 0
               'ally-units (list (hasheq 'id 1 'type 'marine 'x 50.0 'y 50.0 'hp 45)
                                 (hasheq 'id 2 'type 'viking-fighter 'x 52.0 'y 50.0 'hp 135 'flying? #t))
               'enemy-buildings (list (hasheq 'id 301 'type 'orbital-command 'x 160.0 'y 160.0 'hp 1500))
               'enemy-units '()))))
  (check-true (<= (opponent-world-summary-unaccounted-minerals s-o7b-end) 50)
              "w46-o7b: >= 90s zero combat sightings/damage on mined-out late-game economy decays unseen army belief toward 0"))

;; =============================================================================
;; Wave 47 Lane 2 Regression Tests (W47-OPEN-2a, 2b, 3, 4a/4b/4c, 5)
;; =============================================================================
(let ()
  ;; (w47-open2a) Outer-base mineral-line static AA vs confirmed air harass past 300s / ally-sup >= 8
  ;; 2a1. Terran 4 ready bases: Main+Nat have Missile Turrets, 3rd+4th uncovered vs confirmed Oracles + Stalkers
  (define fp-t-4b-oracle
    (build-frame-perception
     14000
     (append (list (mk-fp-unit 1 'scv 32.0 32.0) (mk-fp-unit 2 'scv 52.0 32.0)
                   (mk-fp-unit 3 'scv 72.0 32.0) (mk-fp-unit 4 'scv 74.0 32.0)
                   (mk-fp-unit 5 'scv 92.0 32.0) (mk-fp-unit 6 'scv 94.0 32.0)
                   (mk-fp-unit 7 'scv 95.0 32.0))
             (for/list ([i (in-range 12)])
               (mk-fp-unit (+ 200 i) 'marine (+ 46.0 (* 0.4 i)) 32.0)))
     (list (mk-fp-unit 10 'orbital-command 32.0 32.0)
           (mk-fp-unit 11 'orbital-command 52.0 32.0)
           (mk-fp-unit 12 'orbital-command 72.0 32.0)
           (mk-fp-unit 13 'planetary-fortress 92.0 32.0)
           (mk-fp-unit 14 'missile-turret 30.0 32.0)
           (mk-fp-unit 15 'missile-turret 50.0 32.0)
           (mk-fp-unit 16 'engineering-bay 36.0 36.0)
           (mk-fp-unit 17 'barracks 40.0 36.0))
     '() '() #:race 'Terran #:minerals 260 #:vespene 120 #:supply-used 120 #:supply-cap 150))
  (define st-2a1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-2a1 #t)
  (define out-2a1
    (step-macro-engine!
     st-2a1
     (mk-step-input #:frame 14000 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 260 #:gas 120 #:supply-used 120 #:supply-cap 150
                    #:mineral-harvesters 48 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'planetary-fortress 1 'engineering-bay 1
                                          'missile-turret 2 'barracks 5 'barracks-techlab 2 'barracks-reactor 3
                                          'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1 'refinery 6)
                    #:open-slots (hasheq 'barracks-techlab 2 'barracks-reactor 6 'factory-techlab 1 'worker 60)
                    #:units (hasheq 'scv 60 'marine 20 'marauder 8 'siege-tank 4 'viking-fighter 4)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells)
                    #:perception fp-t-4b-oracle
                    #:owm (mk-owm-summary #:frame 14000 #:enemy-race 'Protoss #:confirmed-bases 4
                                          #:believed-army-sup 72 #:believed-army-val 6000
                                          #:known-units (hasheq 'stalker 30 'oracle 4)))))
  (define mt-ord-2a1 (findf (lambda (o) (eq? (macro-order-sym o) 'missile-turret))
                            (macro-step-output-orders out-2a1)))
  (check-true (and mt-ord-2a1
                   (pair? (macro-order-hint-xy mt-ord-2a1))
                   (>= (car (macro-order-hint-xy mt-ord-2a1)) 70.0))
              "w47-open2a1: 4-base Terran vs confirmed Oracles orders MissileTurret targeting uncovered outer mineral line")

  ;; 2a2. Terran without EBay on >= 2 bases & ally-sup >= 12 past 300s promotes EBay vs confirmed air harass
  (define st-2a2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-2a2 #t)
  (define out-2a2
    (step-macro-engine!
     st-2a2
     (mk-step-input #:frame 8000 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 220 #:gas 80 #:supply-used 52 #:supply-cap 70
                    #:mineral-harvesters 28 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'barracks 3 'barracks-techlab 1 'barracks-reactor 2
                                          'factory 1 'factory-techlab 1 'refinery 2)
                    #:open-slots (hasheq 'barracks-techlab 1 'barracks-reactor 4 'worker 34)
                    #:units (hasheq 'scv 34 'marine 12 'marauder 3)
                    #:owm (mk-owm-summary #:frame 8000 #:enemy-race 'Protoss #:confirmed-bases 2
                                          #:believed-army-sup 26 #:believed-army-val 1900
                                          #:known-units (hasheq 'stalker 10 'oracle 2)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-2a2) 'engineering-bay)
                  (reservations-have-sym? (macro-step-output-reservations out-2a2) 'engineering-bay))
              "w47-open2a2: 2-base Terran past 300s with ally-sup >= 12 promotes EBay for mineral-line Turrets vs Oracles")

  ;; 2a3. Zerg 3 bases with Main Spore covered, outer bases uncovered vs confirmed Liberator/Oracle harass
  (define fp-z-3b-lib
    (build-frame-perception
     10000
     (append (list (mk-fp-unit 1 'drone 32.0 32.0) (mk-fp-unit 2 'drone 52.0 32.0)
                   (mk-fp-unit 3 'drone 72.0 32.0) (mk-fp-unit 4 'drone 74.0 32.0))
             (for/list ([i (in-range 8)])
               (mk-fp-unit (+ 200 i) 'roach (+ 44.0 (* 0.5 i)) 32.0)))
     (list (mk-fp-unit 10 'lair 32.0 32.0)
           (mk-fp-unit 11 'hatchery 52.0 32.0)
           (mk-fp-unit 12 'hatchery 72.0 32.0)
           (mk-fp-unit 13 'spore-crawler 30.0 32.0)
           (mk-fp-unit 14 'spawning-pool 36.0 36.0))
     '() '() #:race 'Zerg #:minerals 200 #:vespene 100 #:supply-used 76 #:supply-cap 110))
  (define st-2a3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-2a3 #t)
  (define out-2a3
    (step-macro-engine!
     st-2a3
     (mk-step-input #:frame 10000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 200 #:gas 100 #:supply-used 76 #:supply-cap 110
                    #:larva-count 4 #:mineral-harvesters 36 #:gas-harvesters 9
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'evolution-chamber 1
                                          'roach-warren 1 'baneling-nest 1 'hydralisk-den 1
                                          'spore-crawler 1 'extractor 3)
                    #:open-slots (hasheq 'larva 4 'worker 45)
                    #:units (hasheq 'drone 45 'queen 4 'roach 10 'zergling 12)
                    #:perception fp-z-3b-lib
                    #:owm (mk-owm-summary #:frame 10000 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:believed-army-sup 42 #:believed-army-val 2800
                                          #:known-units (hasheq 'marine 20 'liberator 2)))))
  (define sp-ord-2a3 (findf (lambda (o) (eq? (macro-order-sym o) 'spore-crawler))
                            (macro-step-output-orders out-2a3)))
  (check-true (and sp-ord-2a3
                   (pair? (macro-order-hint-xy sp-ord-2a3))
                   (>= (car (macro-order-hint-xy sp-ord-2a3)) 50.0))
              "w47-open2a3: 3-base Zerg vs confirmed Liberator harass orders SporeCrawler at uncovered outer base")

  ;; 2a4. Protoss 3 bases without Forge ready vs confirmed Oracle/WarpPrism harass orders ShieldBattery at uncovered base
  (define fp-p-3b-prism
    (build-frame-perception
     10000
     (append (list (mk-fp-unit 1 'probe 32.0 32.0) (mk-fp-unit 2 'probe 52.0 32.0)
                   (mk-fp-unit 3 'probe 72.0 32.0) (mk-fp-unit 4 'probe 74.0 32.0))
             (for/list ([i (in-range 6)])
               (mk-fp-unit (+ 200 i) 'stalker (+ 46.0 (* 0.5 i)) 32.0)))
     (list (mk-fp-unit 10 'nexus 32.0 32.0)
           (mk-fp-unit 11 'nexus 52.0 32.0)
           (mk-fp-unit 12 'nexus 72.0 32.0)
           (mk-fp-unit 13 'shield-battery 30.0 32.0)
           (mk-fp-unit 14 'cybernetics-core 36.0 36.0))
     (list (mk-fp-unit 501 'warp-prism 74.0 34.0)) '()
     #:race 'Protoss #:minerals 280 #:vespene 100 #:supply-used 78 #:supply-cap 110))
  (define st-2a4 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-2a4 #t)
  (define out-2a4
    (step-macro-engine!
     st-2a4
     (mk-step-input #:frame 10000 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 280 #:gas 100 #:supply-used 78 #:supply-cap 110
                    #:mineral-harvesters 38 #:gas-harvesters 9
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 8 'gateway 6 'cybernetics-core 1
                                          'twilight-council 1 'robotics-facility 1 'shield-battery 1 'assimilator 4)
                    #:open-slots (hasheq 'warp-gate 4 'robotics-facility 1 'worker 47)
                    #:units (hasheq 'probe 47 'stalker 10 'immortal 3)
                    #:researched-upgrades '(warp-gate-research)
                    #:perception fp-p-3b-prism
                    #:owm (mk-owm-summary #:frame 10000 #:enemy-race 'Protoss #:confirmed-bases 3
                                          #:believed-army-sup 42 #:believed-army-val 3400
                                          #:known-units (hasheq 'stalker 16 'warp-prism 1)))))
  (define sb-ord-2a4 (findf (lambda (o) (eq? (macro-order-sym o) 'shield-battery))
                            (macro-step-output-orders out-2a4)))
  (check-true (and sb-ord-2a4
                   (pair? (macro-order-hint-xy sb-ord-2a4))
                   (>= (car (macro-order-hint-xy sb-ord-2a4)) 50.0))
              "w47-open2a4: 3-base Protoss without Forge vs confirmed WarpPrism harass places ShieldBattery at uncovered base")

  ;; (w47-open2b) Continuous supply-proportional Terran Viking demand cap
  ;; 2b1. Against 30 Stalkers + 6 HT + 4 Oracles + 2 Tempests: Viking score decays sharply once AA >= 1.25x parity
  (define ed-stalker-oracle-temp
    (hasheq 'stalker 30.0 'high-templar 6.0 'oracle 4.0 'tempest 2.0))
  (define inp-vik-low
    (mk-step-input #:frame 16000 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 400 #:gas 250 #:supply-used 110 #:supply-cap 160
                   #:mineral-harvesters 48 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 4 'barracks 6 'barracks-techlab 3 'barracks-reactor 3
                                         'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                         'engineering-bay 2 'armory 1 'missile-turret 4 'refinery 6)
                   #:units (hasheq 'scv 60 'marine 4 'marauder 8 'siege-tank 3 'viking-fighter 0)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells)))
  (define inp-vik-par
    (struct-copy macro-step-input inp-vik-low
                 [unit-counts (hasheq 'scv 60 'marine 20 'marauder 8 'siege-tank 3 'viking-fighter 6)]))
  (define sc-vik-low (score-candidate-combat-units inp-vik-low ed-stalker-oracle-temp))
  (define sc-vik-par (score-candidate-combat-units inp-vik-par ed-stalker-oracle-temp))
  (check-true (and (< (hash-ref sc-vik-par 'viking-fighter 0.0)
                      (* 0.35 (hash-ref sc-vik-low 'viking-fighter 0.01)))
                   (> (hash-ref sc-vik-par 'marauder 0.0) (hash-ref sc-vik-par 'viking-fighter 0.0))
                   (> (hash-ref sc-vik-par 'siege-tank 0.0) (hash-ref sc-vik-par 'viking-fighter 0.0)))
              "w47-open2b1: Viking score decays smoothly once allied AA >= 1.25x parity so Marauder & Tank outrank Viking")

  ;; 2b2. Full macro step with AA parity met vs 30 Stalkers + 4 Oracles + 2 Tempests: ZERO Viking orders or sav=viking-fighter!
  (define st-vik-par (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-vik-par #t)
  (set-macro-engine-state-cap-air-latched?! st-vik-par #t)
  (define out-vik-par
    (step-macro-engine!
     st-vik-par
     (mk-step-input #:frame 16000 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 280 #:gas 180 #:supply-used 118 #:supply-cap 160
                    #:mineral-harvesters 50 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'orbital-command 5 'barracks 6 'barracks-techlab 3 'barracks-reactor 3
                                          'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 1 'starport-techlab 1
                                          'engineering-bay 2 'armory 2 'ghost-academy 1 'fusion-core 1
                                          'missile-turret 5 'refinery 8)
                    #:total-bldgs (hasheq 'orbital-command 6 'barracks 6 'barracks-techlab 3 'barracks-reactor 3
                                          'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 1 'starport-techlab 1
                                          'engineering-bay 2 'armory 2 'ghost-academy 1 'fusion-core 1
                                          'missile-turret 5 'refinery 8)
                    #:open-slots (hasheq 'townhall-any 0 'engineering-bay 0 'armory 0 'fusion-core 0
                                         'barracks-techlab 3 'barracks-reactor 6 'factory-techlab 2
                                         'starport-reactor 2 'worker 66)
                    #:units (hasheq 'scv 66 'marine 20 'marauder 4 'siege-tank 2 'viking-fighter 4 'ghost 3)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells
                                            terran-infantry-weapons-1 terran-infantry-armor-1
                                            terran-infantry-weapons-2 terran-infantry-armor-2)
                    #:owm (mk-owm-summary #:frame 16000 #:enemy-race 'Protoss #:confirmed-bases 5 #:req-aa? #t
                                          #:believed-army-sup 84 #:believed-army-val 7800
                                          #:known-units (hasheq 'stalker 30 'high-templar 6 'oracle 4 'tempest 2)))))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-vik-par) 'viking-fighter)
                   (reservations-have-sym? (macro-step-output-reservations out-vik-par) 'viking-fighter))
               "w47-open2b2: Once AA parity >= 1.25x vs 30 Stalkers + 4 Oracles + 2 Tempests, never orders or reserves sav=viking-fighter")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-vik-par) 'marauder)
                  (orders-have-sym? (macro-step-output-orders out-vik-par) 'siege-tank)
                  (orders-have-sym? (macro-step-output-orders out-vik-par) 'marine))
              "w47-open2b2-gnd: Ground counters (Marauder/SiegeTank/Marine) stay funded when Viking AA parity is met")

  ;; 2b3. Proportional scaling without hardcoded cap: vs 10 Tempests (40 air sup), 8 Vikings (16 sup) still trains more Vikings
  (define st-vik-scale (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-vik-scale #t)
  (define out-vik-scale
    (step-macro-engine!
     st-vik-scale
     (mk-step-input #:frame 18000 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 450 #:gas 300 #:supply-used 120 #:supply-cap 170
                    #:mineral-harvesters 50 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'orbital-command 5 'barracks 4 'barracks-reactor 4
                                          'factory 1 'factory-techlab 1 'starport 3 'starport-reactor 2 'starport-techlab 1
                                          'engineering-bay 2 'armory 2 'fusion-core 1 'missile-turret 5 'refinery 8)
                    #:total-bldgs (hasheq 'orbital-command 6 'barracks 4 'barracks-reactor 4
                                          'factory 1 'factory-techlab 1 'starport 3 'starport-reactor 2 'starport-techlab 1
                                          'engineering-bay 2 'armory 2 'fusion-core 1 'missile-turret 5 'refinery 8)
                    #:open-slots (hasheq 'townhall-any 0 'armory 0 'engineering-bay 0 'fusion-core 0
                                         'factory-techlab 0 'starport-techlab 0 'starport-reactor 4
                                         'barracks-reactor 8 'worker 66)
                    #:units (hasheq 'scv 66 'marine 10 'viking-fighter 8 'battlecruiser 1)
                    #:researched-upgrades '(terran-ship-weapons-1 terran-ship-weapons-2
                                            terran-vehicle-and-ship-plating-1 weapon-refit interference-matrix)
                    #:owm (mk-owm-summary #:frame 18000 #:enemy-race 'Protoss #:confirmed-bases 4 #:req-aa? #t
                                          #:believed-army-sup 56 #:believed-army-val 5500
                                          #:known-units (hasheq 'tempest 10 'stalker 8)
                                          #:known-bldgs (hasheq 'stargate 3 'fleet-beacon 1)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-vik-scale) 'viking-fighter)
              "w47-open2b3: Against 10 Tempests (40 air sup), 8 Vikings (< 1.25x parity) continues scaling proportionally")

  ;; (w47-open3) Prevent Terran sav=*-techlab / *-reactor deadlock when all existing parents have addons
  ;; 3a. 1 ready Factory with busy FactoryReactor (factory-bare = 0, no swap donor), 32 SCVs on 2 bases vs 24 Roaches + 12 Hydras
  (define st-3a (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-3a #t)
  (define out-3a
    (step-macro-engine!
     st-3a
     (mk-step-input #:frame 9000 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 220 #:gas 150 #:supply-used 68 #:supply-cap 100
                    #:mineral-harvesters 26 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'barracks 3 'barracks-techlab 1 'barracks-reactor 2
                                          'factory 1 'factory-reactor 1 'starport 1 'starport-reactor 1
                                          'engineering-bay 1 'refinery 4)
                    #:open-slots (hasheq 'barracks-techlab 1 'barracks-reactor 4
                                         'factory 0 'factory-reactor 0 'factory-bare 0 'factory-naked 0
                                         'starport-reactor 2 'starport-bare 0 'worker 32)
                    #:units (hasheq 'scv 32 'marine 14 'marauder 4 'hellion 4 'medivac 2)
                    #:researched-upgrades '(stimpack combat-shield)
                    #:owm (mk-owm-summary #:frame 9000 #:enemy-race 'Zerg #:confirmed-bases 4
                                          #:believed-army-sup 72 #:believed-army-val 4200
                                          #:known-units (hasheq 'roach 24 'hydralisk 12)))))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-3a) 'factory-techlab)
                   (reservations-have-sym? (macro-step-output-reservations out-3a) 'factory-techlab))
               "w47-open3a1: 1 Reactor-locked Factory (no swap donor) never deadlocks on sav=factory-techlab")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-3a) 'factory)
                  (reservations-have-sym? (macro-step-output-reservations out-3a) 'factory))
              "w47-open3a2: Addon-locked lone Factory redirects Tank TechLab demand into building 2nd Factory")

  ;; 3b. Swapped Barracks Reactor sitting on Factory (tot has factory-reactor = 0, but open-slots factory-reactor = 2 & fp shows addon)
  (define fp-3b-swap
    (build-frame-perception
     9200
     (list (mk-fp-unit 1 'scv 32.0 32.0) (mk-fp-unit 2 'marine 44.0 32.0))
     (list (mk-fp-unit 10 'orbital-command 32.0 32.0)
           (mk-fp-unit 11 'orbital-command 52.0 32.0)
           (mk-fp-unit 12 'factory 40.0 36.0)
           (mk-fp-unit 13 'barracks-reactor 42.5 35.5)) ; swapped Barracks Reactor at Factory addon offset (+2.5, -0.5)
     '() '() #:race 'Terran #:minerals 220 #:vespene 150 #:supply-used 68 #:supply-cap 100))
  (define st-3b (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-3b #t)
  (define out-3b
    (step-macro-engine!
     st-3b
     (mk-step-input #:frame 9200 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 220 #:gas 150 #:supply-used 68 #:supply-cap 100
                    #:mineral-harvesters 26 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'barracks 3 'barracks-techlab 1 'barracks-reactor 3
                                          'factory 1 'starport 1 'starport-reactor 1 'engineering-bay 1 'refinery 4)
                    #:open-slots (hasheq 'barracks-techlab 1 'barracks-reactor 4
                                         'factory 2 'factory-reactor 2 'factory-bare 0 'factory-naked 0
                                         'starport-reactor 2 'starport-bare 0 'worker 32)
                    #:units (hasheq 'scv 32 'marine 14 'marauder 4 'hellion 4 'medivac 2)
                    #:researched-upgrades '(stimpack combat-shield)
                    #:perception fp-3b-swap
                    #:owm (mk-owm-summary #:frame 9200 #:enemy-race 'Zerg #:confirmed-bases 4
                                          #:believed-army-sup 72 #:believed-army-val 4200
                                          #:known-units (hasheq 'roach 24 'hydralisk 12)))))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-3b) 'factory-techlab)
                   (reservations-have-sym? (macro-step-output-reservations out-3b) 'factory-techlab))
               "w47-open3b1: Swapped BarracksReactor on Factory still detects 0 bare Factories and blocks sav=factory-techlab")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-3b) 'factory)
                  (reservations-have-sym? (macro-step-output-reservations out-3b) 'factory))
              "w47-open3b2: Swapped-addon-locked Factory redirects Tank TechLab demand into building 2nd Factory")

  ;; 3c. When 2nd Factory is already constructing (tot factory=2, rdy factory=1, factory-bare=0), do NOT escrow factory-techlab early
  (define st-3c (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-3c #t)
  (define out-3c
    (step-macro-engine!
     st-3c
     (mk-step-input #:frame 9300 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 180 #:gas 150 #:supply-used 68 #:supply-cap 100
                    #:mineral-harvesters 26 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'barracks 3 'barracks-techlab 1 'barracks-reactor 2
                                          'factory 1 'factory-reactor 1 'starport 1 'starport-reactor 1
                                          'engineering-bay 1 'refinery 4)
                    #:total-bldgs (hasheq 'orbital-command 2 'barracks 3 'barracks-techlab 1 'barracks-reactor 2
                                          'factory 2 'factory-reactor 1 'starport 1 'starport-reactor 1
                                          'engineering-bay 1 'refinery 4)
                    #:open-slots (hasheq 'barracks-techlab 1 'barracks-reactor 4
                                         'factory 2 'factory-reactor 2 'factory-bare 0 'factory-naked 0
                                         'starport-reactor 2 'starport-bare 0 'worker 32)
                    #:units (hasheq 'scv 32 'marine 14 'marauder 4 'hellion 4 'medivac 2)
                    #:researched-upgrades '(stimpack combat-shield)
                    #:owm (mk-owm-summary #:frame 9300 #:enemy-race 'Zerg #:confirmed-bases 4
                                          #:believed-army-sup 72 #:believed-army-val 4200
                                          #:known-units (hasheq 'roach 24 'hydralisk 12)))))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-3c) 'factory-techlab)
               "w47-open3c: While 2nd Factory is constructing (factory-bare=0), never deadlock-escrows sav=factory-techlab")

  ;; (w47-open4) Protoss midgame comp discipline: Sentry DPS floor, PvZ Charge+Splash timing, PvP Oracle diminishing returns
  ;; 4a1. Sentry support-to-DPS floor under defend-rush vs 16 Roaches + 20 Hydras with 1 Stalker + 2 Sentries
  (define fp-p-sentry-rush
    (build-frame-perception
     11200
     (list (mk-fp-unit 1 'probe 32.0 32.0) (mk-fp-unit 2 'stalker 48.0 32.0)
           (mk-fp-unit 3 'sentry 47.0 32.0) (mk-fp-unit 4 'sentry 46.0 32.0))
     (list (mk-fp-unit 10 'nexus 32.0 32.0) (mk-fp-unit 11 'nexus 52.0 32.0)
           (mk-fp-unit 12 'gateway 38.0 36.0) (mk-fp-unit 13 'cybernetics-core 36.0 36.0)
           (mk-fp-unit 14 'robotics-facility 34.0 36.0))
     (append (for/list ([i (in-range 10)]) (mk-fp-unit (+ 900 i) 'hydralisk (+ 68.0 (* 0.5 i)) 32.0))
             (for/list ([i (in-range 6)]) (mk-fp-unit (+ 920 i) 'roach (+ 68.0 (* 0.5 i)) 35.0)))
     '() #:race 'Protoss #:minerals 160 #:vespene 140 #:supply-used 52 #:supply-cap 86))
  (define st-4a1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-4a1 #t)
  (define out-4a1
    (step-macro-engine!
     st-4a1
     (mk-step-input #:frame 11200 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 160 #:gas 140 #:supply-used 52 #:supply-cap 86
                    #:mineral-harvesters 30 #:gas-harvesters 10
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 6 'warp-gate 5 'gateway 5 'cybernetics-core 1
                                          'robotics-facility 1 'assimilator 4)
                    #:open-slots (hasheq 'warp-gate 5 'gateway 5 'robotics-facility 1 'worker 40)
                    #:units (hasheq 'probe 40 'stalker 1 'sentry 2)
                    #:researched-upgrades '(warp-gate-research)
                    #:perception fp-p-sentry-rush
                    #:owm (mk-owm-summary #:frame 11200 #:enemy-race 'Zerg #:confirmed-bases 4 #:imminent-sup 60
                                          #:believed-army-sup 72 #:believed-army-val 4600
                                          #:known-units (hasheq 'roach 16 'hydralisk 20)))))
  (check-equal? (macro-step-output-posture out-4a1) 'defend-rush
                "w47-open4a1-posture: Approaching Roach/Hydra army sets defend-rush posture")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-4a1) 'sentry)
                   (reservations-have-sym? (macro-step-output-reservations out-4a1) 'sentry))
               "w47-open4a1: Low-DPS defend-rush (1 Stalker + 2 Sentries) never orders or reserves sav=sentry")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-4a1) 'stalker)
                  (orders-have-sym? (macro-step-output-orders out-4a1) 'immortal)
                  (orders-have-sym? (macro-step-output-orders out-4a1) 'zealot)
                  (reservations-have-sym? (macro-step-output-reservations out-4a1) 'immortal))
              "w47-open4a1-dps: Gas/minerals go into real DPS (Stalker/Immortal/Zealot) instead of Sentries")

  ;; 4a2. Sentry marginal score scales continuously with allied non-caster combat supply
  (define ed-rh-4a (hasheq 'roach 12.0 'hydralisk 16.0))
  (define inp-4a-lowdps
    (mk-step-input #:frame 11000 #:race 'Protoss #:enemy-race 'Zerg
                   #:ready-bldgs (hasheq 'nexus 2 'gateway 5 'cybernetics-core 1 'robotics-facility 1)
                   #:units (hasheq 'probe 40 'stalker 1 'sentry 2)))
  (define inp-4a-highdps
    (struct-copy macro-step-input inp-4a-lowdps
                 [unit-counts (hasheq 'probe 40 'stalker 12 'immortal 4 'sentry 0)]))
  (define sc-4a-low (score-candidate-combat-units inp-4a-lowdps ed-rh-4a
                                                  #:we-plan (worker-expand-plan 'defend-rush 44 2 40.0 6.0 0.0 #f 0.8 #f)))
  (define sc-4a-hi  (score-candidate-combat-units inp-4a-highdps ed-rh-4a
                                                  #:we-plan (worker-expand-plan 'macro 66 3 40.0 40.0 0.0 #f 0.0 #f)))
  (check-true (> (hash-ref sc-4a-hi 'sentry 0.0) (* 5.0 (hash-ref sc-4a-low 'sentry 0.0001)))
              "w47-open4a2: Sentry score scales strongly with allied non-caster DPS army vs low-DPS defend-rush")

  ;; 4b1. PvZ Roach/Hydra >= 10 supply past 4:30 with Stargate+Robo+3rd prioritizes Twilight & Splash ahead of Stargate units
  (define st-4b1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-4b1 #t)
  (define out-4b1
    (step-macro-engine!
     st-4b1
     (mk-step-input #:frame 7600 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 340 #:gas 220 #:supply-used 68 #:supply-cap 94
                    #:mineral-harvesters 32 #:gas-harvesters 8
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 7 'warp-gate 4 'gateway 4 'cybernetics-core 1
                                          'stargate 1 'robotics-facility 1 'assimilator 4)
                    #:total-bldgs (hasheq 'nexus 3 'pylon 7 'warp-gate 4 'gateway 4 'cybernetics-core 1
                                          'stargate 1 'robotics-facility 1 'assimilator 4)
                    #:open-slots (hasheq 'stargate 1 'warp-gate 4 'robotics-facility 0 'worker 40)
                    #:units (hasheq 'probe 40 'oracle 1 'stalker 4 'zealot 4 'immortal 2)
                    #:produced-units (hasheq 'oracle 1)
                    #:researched-upgrades '(warp-gate-research)
                    #:owm (mk-owm-summary #:frame 7600 #:enemy-race 'Zerg #:confirmed-bases 4
                                          #:believed-army-sup 42 #:believed-army-val 2400
                                          #:known-units (hasheq 'roach 8 'hydralisk 8)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-4b1) 'twilight-council)
                  (reservations-have-sym? (macro-step-output-reservations out-4b1) 'twilight-council))
              "w47-open4b1-tw: PvZ >= 10 Roach/Hydra supply past 4:30 prioritizes Twilight Council")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-4b1) 'robotics-bay)
                  (reservations-have-sym? (macro-step-output-reservations out-4b1) 'robotics-bay)
                  (orders-have-sym? (macro-step-output-orders out-4b1) 'templar-archive)
                  (reservations-have-sym? (macro-step-output-reservations out-4b1) 'templar-archive))
              "w47-open4b1-sp: PvZ >= 10 Roach/Hydra supply with Robo + 3rd Nexus prioritizes Splash tech")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-4b1) 'oracle)
                   (orders-have-sym? (macro-step-output-orders out-4b1) 'void-ray))
               "w47-open4b1-sg: Holds extra Stargate units ahead of missing Twilight + Splash vs Roach/Hydra")

  ;; 4b2. Once Twilight Council is ready past 4:30 vs Zerg Roach/Hydra, Charge researches immediately
  (define st-4b2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-4b2 #t)
  (define out-4b2
    (step-macro-engine!
     st-4b2
     (mk-step-input #:frame 8200 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 220 #:gas 160 #:supply-used 72 #:supply-cap 100
                    #:mineral-harvesters 34 #:gas-harvesters 8
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 8 'warp-gate 5 'gateway 5 'cybernetics-core 1
                                          'stargate 1 'robotics-facility 1 'robotics-bay 1
                                          'twilight-council 1 'assimilator 4)
                    #:open-slots (hasheq 'twilight-council-research 1 'twilight-council 1
                                         'warp-gate 5 'robotics-facility 0 'stargate 1 'worker 42)
                    #:units (hasheq 'probe 42 'oracle 1 'stalker 4 'zealot 2 'immortal 3)
                    #:researched-upgrades '(warp-gate-research)
                    #:owm (mk-owm-summary #:frame 8200 #:enemy-race 'Zerg #:confirmed-bases 4
                                          #:believed-army-sup 42 #:believed-army-val 2400
                                          #:known-units (hasheq 'roach 8 'hydralisk 8)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-4b2) 'charge)
                  (reservations-have-sym? (macro-step-output-reservations out-4b2) 'charge))
              "w47-open4b2: Ready Twilight Council past 4:30 vs Zerg Roach/Hydra researches Charge promptly")

  ;; 4c. PvP excess Oracle diminishing returns vs high Stalker / ground-AA share
  (define inp-4c-open
    (mk-step-input #:frame 5400 #:race 'Protoss #:enemy-race 'Protoss
                   #:ready-bldgs (hasheq 'nexus 2 'gateway 3 'cybernetics-core 1 'stargate 1 'assimilator 2)
                   #:units (hasheq 'probe 30 'stalker 4 'oracle 0)
                   #:produced-units (hasheq 'oracle 0)))
  (define inp-4c-excess
    (mk-step-input #:frame 10000 #:race 'Protoss #:enemy-race 'Protoss
                   #:ready-bldgs (hasheq 'nexus 3 'gateway 6 'cybernetics-core 1 'stargate 1 'robotics-facility 1 'assimilator 6)
                   #:units (hasheq 'probe 46 'stalker 6 'immortal 4 'oracle 1)
                   #:produced-units (hasheq 'oracle 2)))
  (define inp-4c-lost2
    (struct-copy macro-step-input inp-4c-excess
                 [unit-counts (hasheq 'probe 46 'stalker 6 'immortal 4 'oracle 0)]
                 [produced-unit-counts (hasheq 'oracle 2)]))
  (define sc-4c-open   (score-candidate-combat-units inp-4c-open (hasheq 'stalker 2.0 'zealot 2.0)))
  (define sc-4c-excess (score-candidate-combat-units inp-4c-excess (hasheq 'stalker 20.0 'immortal 3.0)))
  (define sc-4c-lost2  (score-candidate-combat-units inp-4c-lost2 (hasheq 'stalker 20.0 'immortal 3.0)))
  (check-true (and (< (hash-ref sc-4c-excess 'oracle 0.0) (* 0.15 (hash-ref sc-4c-open 'oracle 0.01)))
                   (< (hash-ref sc-4c-lost2 'oracle 0.0) (* 0.25 (hash-ref sc-4c-open 'oracle 0.01))))
              "w47-open4c1: Additional & post-loss Oracles decay sharply into mass Stalkers while 1st opening Oracle stays viable")

  (define st-4c2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-4c2 #t)
  (define out-4c2
    (step-macro-engine!
     st-4c2
     (mk-step-input #:frame 10000 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 350 #:gas 260 #:supply-used 84 #:supply-cap 110
                    #:mineral-harvesters 34 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 8 'warp-gate 6 'gateway 6 'cybernetics-core 1
                                          'stargate 1 'robotics-facility 1 'twilight-council 1 'assimilator 6)
                    #:open-slots (hasheq 'stargate 1 'warp-gate 6 'robotics-facility 1 'worker 46)
                    #:units (hasheq 'probe 46 'stalker 6 'immortal 4 'oracle 0)
                    #:produced-units (hasheq 'oracle 2)
                    #:researched-upgrades '(warp-gate-research)
                    #:owm (mk-owm-summary #:frame 10000 #:enemy-race 'Protoss #:confirmed-bases 3
                                          #:believed-army-sup 52 #:believed-army-val 4600
                                          #:known-units (hasheq 'stalker 20 'immortal 3)))))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-4c2) 'oracle)
                   (reservations-have-sym? (macro-step-output-reservations out-4c2) 'oracle))
               "w47-open4c2: Open Stargate never bleeds 3rd-4th Oracle into mass Stalkers after 2 Oracles produced")

  ;; (w47-open5) Suppress defensive home SpineCrawler during offensive Zerg cheese-commit (< 240s) unless Main breached
  ;; 5a. Offensive 12-Pool cheese-commit at 80s (1792f) with OWM raiders across map, 0 home threat -> 0 SpineCrawlers
  (define inp-5a
    (mk-step-input #:frame 1792 #:race 'Zerg #:enemy-race 'Zerg
                   #:minerals 280 #:gas 0 #:supply-used 18 #:supply-cap 22
                   #:larva-count 3 #:mineral-harvesters 14 #:gas-harvesters 0
                   #:ready-bldgs (hasheq 'hatchery 1 'spawning-pool 1)
                   #:open-slots (hasheq 'larva 3 'worker 14)
                   #:units (hasheq 'drone 14 'zergling 8)
                   #:owm (mk-owm-summary #:frame 1792 #:enemy-race 'Zerg #:confirmed-bases 2
                                         #:believed-army-sup 12 #:believed-army-val 650
                                         #:known-units (hasheq 'zergling 20 'reaper 4))))
  (define ldg-5a (make-resource-ledger inp-5a))
  (define st-5a (make-macro-engine-state))
  (void (run-counter-comp-solver! st-5a ldg-5a inp-5a #f
                                  (worker-expand-plan 'cheese-commit 15 1 12.0 4.0 0.0 #f 0.0 #f)))
  (check-false (for/or ([rq (in-list (ledger-committed-requests ldg-5a))])
                 (eq? (ledger-request-id rq) 'spine-crawler))
               "w47-open5a: Offensive Zerg cheese-commit (< 240s, Main unbreached) suppresses defensive home SpineCrawler")

  ;; 5b. Same cheese-commit at 80s, EXCEPT enemy combat units ARE actively threatening Main -> SpineCrawler permitted
  (define fp-5b-breach
    (build-frame-perception
     1792
     (list (mk-fp-unit 1 'drone 32.0 32.0) (mk-fp-unit 2 'zergling 34.0 32.0))
     (list (mk-fp-unit 10 'hatchery 32.0 32.0) (mk-fp-unit 11 'spawning-pool 35.0 35.0))
     (for/list ([i (in-range 8)])
       (mk-fp-unit (+ 900 i) 'zergling (+ 36.0 (* 0.4 i)) 32.0))
     '() #:race 'Zerg #:minerals 280 #:vespene 0 #:supply-used 18 #:supply-cap 22))
  (define inp-5b (struct-copy macro-step-input inp-5a [perception fp-5b-breach]))
  (define ldg-5b (make-resource-ledger inp-5b))
  (define st-5b (make-macro-engine-state))
  (void (run-counter-comp-solver! st-5b ldg-5b inp-5b #f
                                  (worker-expand-plan 'cheese-commit 15 1 12.0 4.0 0.0 #f 0.8 #f)))
  (check-true (for/or ([rq (in-list (ledger-committed-requests ldg-5b))])
                (eq? (ledger-request-id rq) 'spine-crawler))
              "w47-open5b: When enemy combat supply actively breaches Main during cheese-commit, SpineCrawler is still allowed"))

;; -----------------------------------------------------------------------------
;; Wave 48 Phase 2 Lane 2 Regression Suite (W48-OPEN-2, W48-OPEN-3, W48-OPEN-4)
;; -----------------------------------------------------------------------------
(let ()
  ;; (w48-open2a) ZvP vs 2 Oracles + 2 Void Rays + 85% ground Protoss (#5185654):
  ;; Does NOT pivot into Spire/Corruptor/Mutalisk spam or excess Overseers!
  (define owm-zvp-harass-gnd
    (mk-owm-summary #:frame 13440 #:enemy-race 'Protoss #:confirmed-bases 4 #:req-aa? #t #:req-det? #t
                    #:believed-army-sup 94 #:believed-army-val 7800
                    #:known-units (hasheq 'zealot 22 'stalker 14 'immortal 4 'sentry 2
                                          'colossus 1 'oracle 2 'void-ray 2)
                    #:known-bldgs (hasheq 'gateway 8 'robotics-facility 2 'stargate 2)))
  (define st-w48-2a (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w48-2a #t)
  (define inp-w48-2a
    (mk-step-input #:frame 13440 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 520 #:gas 380 #:supply-used 118 #:supply-cap 160
                   #:larva-count 8 #:mineral-harvesters 46 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'hatchery 5 'lair 1 'spawning-pool 1 'roach-warren 1
                                         'hydralisk-den 1 'lurker-den 1 'evolution-chamber 2
                                         'spore-crawler 5 'extractor 6)
                   #:open-slots (hasheq 'larva 8 'hatchery 5 'worker 60)
                   #:units (hasheq 'drone 60 'queen 7 'roach 10 'ravager 3 'hydralisk 8
                                   'overlord 14 'overseer 3)
                   #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines
                                           zerg-missile-weapons-1 zerg-ground-armor-1)
                   #:owm owm-zvp-harass-gnd))
  (define out-w48-2a (step-macro-engine! st-w48-2a inp-w48-2a))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w48-2a) 'spire)
                   (reservations-have-sym? (macro-step-output-reservations out-w48-2a) 'spire))
               "w48-open2a1: ZvP vs 2 Oracles + 2 VoidRays alongside >=70% ground does NOT pivot into Spire")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w48-2a) 'corruptor)
                   (reservations-have-sym? (macro-step-output-reservations out-w48-2a) 'corruptor)
                   (orders-have-sym? (macro-step-output-orders out-w48-2a) 'mutalisk)
                   (reservations-have-sym? (macro-step-output-reservations out-w48-2a) 'mutalisk))
               "w48-open2a2: ZvP low-share air harass never orders/reserves Corruptor or Mutalisk")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w48-2a) 'hydralisk)
                  (orders-have-sym? (macro-step-output-orders out-w48-2a) 'lurker)
                  (orders-have-sym? (macro-step-output-orders out-w48-2a) 'roach)
                  (orders-have-sym? (macro-step-output-orders out-w48-2a) 'ravager))
              "w48-open2a3: ZvP low-share air harass keeps gas/larva in ground core (Hydra/Lurker/Roach/Ravager)")
  ;; Overseer marginal coverage-parity decay on 6 bases with 0 lethal stealth units (only Observer cloak-risk 0.95):
  (define inp-w48-ov-6b
    (struct-copy macro-step-input inp-w48-2a
                 [supply-used 98]
                 [ready-bldg-counts (hasheq 'hatchery 6 'lair 1 'spawning-pool 1 'hydralisk-den 1 'extractor 6)]))
  (check-true (> (compute-marginal-detector-net-value inp-w48-ov-6b #:n-det 0 #:cloak-risk 0.95) 0.0)
              "w48-open2a4: 6-base Zerg still morphs initial Overseer at n=0")
  (check-true (< (compute-marginal-detector-net-value inp-w48-ov-6b #:n-det 3 #:cloak-risk 0.95) 0.0)
              "w48-open2a5: 6-base Zerg with 0 lethal stealth decays Overseer marginal value < 0 by n=3 (stops 11-Overseer bleed)")

  ;; (w48-open2b) ZvP Cannon+Tempest Endgame (#5186147):
  ;; Steeply decays late Zerglings vs >= 6 Cannons + Tempests (> 8:00), funneling into Corruptor+Viper+BroodLord!
  (define owm-cannon-tempest
    (mk-owm-summary #:frame 18000 #:enemy-race 'Protoss #:confirmed-bases 6 #:req-aa? #t
                    #:believed-army-sup 68 #:believed-army-val 7800
                    #:known-units (hasheq 'tempest 14 'zealot 6 'high-templar 2)
                    #:known-bldgs (hasheq 'stargate 4 'fleet-beacon 1 'photon-cannon 36 'shield-battery 6)))
  (define inp-w48-2b
    (mk-step-input #:frame 18000 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 1600 #:gas 650 #:supply-used 148 #:supply-cap 200
                   #:larva-count 10 #:mineral-harvesters 50 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'hatchery 6 'hive 1 'spawning-pool 1 'spire 1 'greater-spire 1
                                         'infestation-pit 1 'hydralisk-den 1 'extractor 10)
                   #:open-slots (hasheq 'larva 10 'corruptor 14 'hatchery 6 'worker 68)
                   #:units (hasheq 'drone 68 'queen 6 'corruptor 14 'viper 1 'brood-lord 1 'overlord 24 'overseer 2)
                   #:researched-upgrades '(metabolic-boost zerg-flyer-weapons-1 zerg-flyer-armor-1)
                   #:owm owm-cannon-tempest))
  (define sc-w48-2b (score-candidate-combat-units inp-w48-2b (build-believed-enemy-distribution inp-w48-2b)))
  (check-true (and (< (hash-ref sc-w48-2b 'zergling 0.0) (* 0.20 (hash-ref sc-w48-2b 'brood-lord 0.01)))
                   (< (hash-ref sc-w48-2b 'zergling 0.0) (* 0.25 (hash-ref sc-w48-2b 'corruptor 0.01))))
              "w48-open2b1: Cannon+Tempest endgame (>8:00) steeply decays Zergling score below BroodLord & Corruptor")
  (define st-w48-2b (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w48-2b #t)
  (define out-w48-2b (step-macro-engine! st-w48-2b inp-w48-2b))
  ;; Keep the last mobile anti-air line during a siege. Reuse the running
  ;; engine so the memoized order cannot survive a sighting or a lost parent.
  (define (siege-input frame threats live #:gas [gas 1100] #:queued [queued 0]
                       #:forts [forts 6] #:fp [fp #f])
    (struct-copy macro-step-input inp-w48-2b
                 [frame frame] [gas gas] [perception fp]
                 [open-slots (hasheq 'corruptor live 'larva 10 'worker 68)]
                 [unit-counts (hasheq 'drone 68 'queen 6 'corruptor (+ live queued)
                                      'hydralisk 20 'overlord 24 'overseer 2)]
                 [owm (mk-owm-summary #:frame frame #:enemy-race 'Protoss
                                      #:known-units threats
                                      #:known-bldgs (hasheq 'photon-cannon forts))]))
  (define (morph-count out)
    (for/sum ([o (in-list (macro-step-output-orders out))]
              #:when (eq? 'brood-lord (macro-order-sym o)))
      (macro-order-count o)))
  (define (check-protected input)
    (define out (step-macro-engine! st-w48-2b input))
    (check-equal? (morph-count out) 0)
    (check-false (reservations-have-sym? (macro-step-output-reservations out) 'brood-lord)))
  (check-equal? (morph-count out-w48-2b) 0)
  (define flock (hasheq 'tempest 4))
  (define (morphs frame ships n)
    (morph-count (step-macro-engine! st-w48-2b (siege-input frame ships n))))
  (check-true (positive? (morphs 18004 (hasheq) 6)))
  (check-protected (siege-input 18008 flock 6))
  (check-protected (siege-input 18012 flock 12 #:queued 4))
  (check-protected (siege-input 18016 flock 12 #:gas 120))
  (check-protected (siege-input 18020 flock 12 #:forts 0))
  (check-equal? (morphs 18024 flock 13) 1 "One surplus parent across all passes")
  (check-protected (siege-input 18028 flock 12))
  (check-true (positive? (morphs 18032 (hasheq) 12)))
  (check-protected (siege-input 18036 (hasheq 'carrier 1) 1))
  (check-protected (siege-input 18040 (hasheq 'tempest 1) 1))
  (check-protected (siege-input 18044 (hasheq) 0 #:queued 6))
  (define visible-flock
    (build-frame-perception
     18048 (for/list ([i (in-range 6)]) (mk-fp-unit (+ i 40) 'corruptor 40.0 50.0))
     '() (for/list ([i (in-range 4)]) (mk-fp-unit (+ i 60) 'tempest 85.0 60.0))
     '()))
  (check-protected (siege-input 18048 (hasheq) 6 #:fp visible-flock))
  ;; The ledger clips batches for any controller. A refund can restore
  ;; the one surplus slot but cannot release the protected twelve.
  (define pool
    (make-resource-ledger
     (struct-copy macro-step-input (siege-input 18052 flock 13 #:queued 8)
                  [slot-next-free-sec (hasheq 'corruptor 1.0)])))
  (define attempt
    (ledger-request 'brood-lord 'bo 'T1-core 'morph-unit 300 300 4
                    'corruptor 24.0 2 #f 'test))
  (check-equal? (ledger-max-committable-count pool attempt) 1)
  (define funded (ledger-try-commit! pool attempt))
  (check-equal? (ledger-request-count funded) 1)
  (check-false (ledger-try-commit! pool attempt))
  (check-false (ledger-reserve! pool funded))
  (ledger-prune! pool (lambda (_) #t))
  (check-equal? (ledger-max-committable-count pool attempt) 1)
  (check-equal? (ledger-open-slot-count pool 'corruptor) 1)
  ;; With one Carrier, four Corruptors and three Hydras, only three
  ;; parents can be spared across both morphs in the same frame.
  (for ([first '(corruptor hydralisk)])
    (define second (if (eq? first 'corruptor) 'hydralisk 'corruptor))
    (define joint
      (make-resource-ledger
       (struct-copy macro-step-input (siege-input 18056 (hasheq 'carrier 1) 4)
                    [open-slots (hasheq 'corruptor 4 'hydralisk 3)])))
    (define (bid parent)
      (if (eq? parent 'corruptor)
          (ledger-request 'brood-lord 'counter-comp 'T1-core 'morph-unit 450 450 6
                          'corruptor 24.0 3 #f 'test)
          (ledger-request 'lurker 'counter-comp 'T1-core 'morph-unit 150 300 3
                          'hydralisk 18.0 3 #f 'test)))
    (check-equal? (ledger-try-commit! joint (bid first)) (bid first))
    (check-equal? (ledger-open-slot-count joint second) 0)
    (check-false (ledger-try-commit! joint (bid second)))
    (check-false (ledger-reserve! joint (bid second)))
    (ledger-prune! joint (lambda (_) #t))
    (check-equal? (ledger-max-committable-count joint (bid second)) 3))


  (check-false (orders-have-sym? (macro-step-output-orders out-w48-2b) 'zergling)
               "w48-open2b2: ZvP Cannon+Tempest endgame never dumps 1600M surplus into Zerglings")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w48-2b) 'corruptor)
                  (orders-have-sym? (macro-step-output-orders out-w48-2b) 'viper))
              "w48-open2b3: ZvP Cannon+Tempest endgame reinforces Corruptors or Vipers before morphing")

  ;; (w48-open3) TvT Air-Control Viking Parity in Tank Wars (#5185510) + W47-OPEN-2b Preservation:
  (define owm-tvt-air-tank
    (mk-owm-summary #:frame 16500 #:enemy-race 'Terran #:confirmed-bases 5 #:req-aa? #t
                    #:believed-army-sup 96 #:believed-army-val 7800
                    #:known-units (hasheq 'siege-tank-sieged 10 'viking-fighter 9 'liberator 6
                                          'medivac 2 'marine 24)
                    #:known-bldgs (hasheq 'barracks 5 'factory 3 'starport 2)))
  (define st-w48-3a (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w48-3a #t)
  (define inp-w48-3a
    (mk-step-input #:frame 16500 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 620 #:gas 380 #:supply-used 128 #:supply-cap 170
                   #:mineral-harvesters 46 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'orbital-command 5 'supply-depot 15 'barracks 5
                                         'barracks-reactor 3 'barracks-techlab 2
                                         'factory 2 'factory-techlab 2
                                         'starport 2 'starport-reactor 2
                                         'engineering-bay 2 'armory 2 'missile-turret 5 'refinery 8)
                   #:total-bldgs (hasheq 'orbital-command 6 'supply-depot 15 'barracks 5
                                         'barracks-reactor 3 'barracks-techlab 2
                                         'factory 2 'factory-techlab 2
                                         'starport 2 'starport-reactor 2
                                         'engineering-bay 2 'armory 2 'missile-turret 5 'refinery 8)
                   #:open-slots (hasheq 'townhall-any 0 'engineering-bay 0 'armory 0
                                        'barracks-reactor 6 'barracks-techlab 2
                                        'factory-techlab 2 'starport-reactor 4 'worker 60)
                   #:units (hasheq 'scv 60 'marine 28 'siege-tank 8 'medivac 3 'viking-fighter 2)
                   #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1
                                           terran-vehicle-and-ship-plating-1 terran-ship-weapons-1)
                   #:owm owm-tvt-air-tank))
  (define out-w48-3a (step-macro-engine! st-w48-3a inp-w48-3a))
  (check-true (orders-have-sym? (macro-step-output-orders out-w48-3a) 'viking-fighter)
              "w48-open3a: TvT vs 9 Vikings + 6 Liberators + 10 Tanks actively builds Vikings past 2 despite 28 Marines")
  ;; Continues scaling at 10 Vikings (20 sup < 1.25x 38 sup = 47.5 sup), stops once air-control parity is met!
  (define st-w48-3b (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w48-3b #t)
  (define out-w48-3b
    (step-macro-engine!
     st-w48-3b
     (struct-copy macro-step-input inp-w48-3a
                  [unit-counts (hasheq 'scv 60 'marine 28 'siege-tank 8 'medivac 3 'viking-fighter 10)])))
  (check-true (orders-have-sym? (macro-step-output-orders out-w48-3b) 'viking-fighter)
              "w48-open3b: TvT Tank-line air war keeps scaling Vikings at 10 vs 9 Vikings + 6 Liberators")
  ;; W47-OPEN-2b preservation: against 106 Stalkers + 2 Oracles (0 Tanks), 20 Marines + 2 Vikings builds 0 Vikings!
  (define st-w48-3c (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w48-3c #t)
  (define out-w48-3c
    (step-macro-engine!
     st-w48-3c
     (mk-step-input #:frame 15000 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 420 #:gas 260 #:supply-used 118 #:supply-cap 160
                    #:mineral-harvesters 46 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'orbital-command 4 'supply-depot 15 'barracks 6
                                          'barracks-techlab 4 'barracks-reactor 2
                                          'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                          'engineering-bay 2 'missile-turret 4 'refinery 6)
                    #:open-slots (hasheq 'barracks-techlab 4 'barracks-reactor 4
                                         'factory-techlab 2 'starport-reactor 4 'worker 60)
                    #:units (hasheq 'scv 60 'marine 20 'marauder 10 'siege-tank 4 'viking-fighter 2)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells)
                    #:owm (mk-owm-summary #:frame 15000 #:enemy-race 'Protoss #:confirmed-bases 5 #:req-aa? #t
                                          #:believed-army-sup 100 #:believed-army-val 9500
                                          #:known-units (hasheq 'stalker 48 'oracle 2)))))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w48-3c) 'viking-fighter)
                   (reservations-have-sym? (macro-step-output-reservations out-w48-3c) 'viking-fighter))
               "w48-open3c: W47-OPEN-2b preserved vs mass Stalkers + 2 Oracles (0 Tanks): zero excess Vikings")

  ;; (w48-open4a) Protoss Anti-BC Priority on confirmed Battlecruiser >= 1 (#5186054):
  (define owm-fast-bc
    (mk-owm-summary #:frame 8400 #:enemy-race 'Terran #:confirmed-bases 3 #:req-aa? #t
                    #:believed-army-sup 14 #:believed-army-val 1100
                    #:known-units (hasheq 'battlecruiser 1 'marine 4)
                    #:known-bldgs (hasheq 'starport 2 'starport-techlab 2 'fusion-core 1)))
  (define inp-w48-4a
    (mk-step-input #:frame 8400 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 680 #:gas 420 #:supply-used 68 #:supply-cap 94
                   #:mineral-harvesters 34 #:gas-harvesters 10
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 8 'warp-gate 4 'gateway 4 'cybernetics-core 1
                                         'stargate 1 'robotics-facility 1 'twilight-council 1 'assimilator 4)
                   #:total-bldgs (hasheq 'nexus 4 'pylon 8 'warp-gate 4 'gateway 4 'cybernetics-core 1
                                         'stargate 1 'robotics-facility 1 'twilight-council 1 'assimilator 4)
                   #:open-slots (hasheq 'stargate 1 'warp-gate 4 'robotics-facility 1
                                        'twilight-council-research 1 'twilight-council 1 'worker 44)
                   #:units (hasheq 'probe 44 'stalker 6 'zealot 2)
                   #:researched-upgrades '(warp-gate-research)
                   #:owm owm-fast-bc))
  (define sc-w48-4a (score-candidate-combat-units inp-w48-4a (build-believed-enemy-distribution inp-w48-4a)))
  (check-true (and (> (hash-ref sc-w48-4a 'void-ray 0.0) (hash-ref sc-w48-4a 'immortal 0.0))
                   (> (hash-ref sc-w48-4a 'tempest 0.0) (hash-ref sc-w48-4a 'immortal 0.0))
                   (> (hash-ref sc-w48-4a 'stalker 0.0) (hash-ref sc-w48-4a 'sentry 0.0)))
              "w48-open4a1: Confirmed Battlecruiser >= 1 boosts VoidRay+Tempest+Stalker ahead of ground/Sentry")
  (define st-w48-4a (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w48-4a #t)
  (define out-w48-4a (step-macro-engine! st-w48-4a inp-w48-4a))
  (check-true (and (or (orders-have-sym? (macro-step-output-orders out-w48-4a) 'void-ray)
                       (orders-have-sym? (macro-step-output-orders out-w48-4a) 'fleet-beacon))
                   (>= (+ (hash-ref (macro-step-output-comp-mix out-w48-4a) 'void-ray 0.0)
                          (hash-ref (macro-step-output-comp-mix out-w48-4a) 'tempest 0.0)
                          (hash-ref (macro-step-output-comp-mix out-w48-4a) 'stalker 0.0))
                       0.75))
              "w48-open4a2: Confirmed Battlecruiser >= 1 immediately commits VoidRay/FleetBeacon with >=75% anti-BC comp-mix")
  (define upg-w48-4a (score-candidate-upgrades inp-w48-4a (macro-step-output-comp-mix out-w48-4a)))
  (check-true (> (hash-ref upg-w48-4a 'blink -1000.0) 0.0)
              "w48-open4a3: Confirmed Battlecruiser >= 1 gives positive Blink upgrade ROI for Stalker intercept")

  ;; (w48-open4b) PvT Anti-Siege-Tank Comp & Zero sav=archon Escrow Deadlock (#5185911):
  (define owm-pvt-10tanks
    (mk-owm-summary #:frame 14500 #:enemy-race 'Terran #:confirmed-bases 4
                    #:believed-army-sup 82 #:believed-army-val 6200
                    #:known-units (hasheq 'siege-tank-sieged 10 'marauder 8 'marine 20 'medivac 2)
                    #:known-bldgs (hasheq 'barracks 5 'factory 3 'starport 1)))
  (define inp-w48-4b
    (mk-step-input #:frame 14500 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 340 #:gas 140 #:supply-used 112 #:supply-cap 160
                   #:mineral-harvesters 50 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'nexus 5 'pylon 14 'warp-gate 8 'gateway 8 'cybernetics-core 1
                                         'twilight-council 1 'templar-archive 1
                                         'robotics-facility 2 'robotics-bay 1 'stargate 1 'fleet-beacon 1
                                         'forge 2 'assimilator 8)
                   #:open-slots (hasheq 'warp-gate 8 'robotics-facility 2 'stargate 1
                                        'high-templar 2 'worker 68)
                   #:units (hasheq 'probe 68 'zealot 10 'stalker 8 'immortal 3 'high-templar 2)
                   #:researched-upgrades '(warp-gate-research charge blink psi-storm)
                   #:owm owm-pvt-10tanks))
  (define sc-w48-4b (score-candidate-combat-units inp-w48-4b (build-believed-enemy-distribution inp-w48-4b)))
  (check-true (and (> (hash-ref sc-w48-4b 'immortal 0.0) (hash-ref sc-w48-4b 'archon 0.0))
                   (> (hash-ref sc-w48-4b 'disruptor 0.0) (hash-ref sc-w48-4b 'archon 0.0))
                   (> (hash-ref sc-w48-4b 'high-templar 0.0) (hash-ref sc-w48-4b 'archon 0.0)))
              "w48-open4b1: Against 10 Siege Tanks, Immortal/Disruptor/HighTemplar outrank short-range Archons")
  (define st-w48-4b (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w48-4b #t)
  (define out-w48-4b (step-macro-engine! st-w48-4b inp-w48-4b))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w48-4b) 'archon)
               "w48-open4b2: Zero-cost Archon morph NEVER locks sav=archon resource escrow against 10 Siege Tanks")
  (check-false (orders-have-sym? (macro-step-output-orders out-w48-4b) 'archon)
               "w48-open4b3: Preserves Psi-Storm High Templars against premature Archon merge vs 10 Siege Tanks"))

;; =============================================================================
;; Wave 49 Phase 2 Lane 2 Regression Suite (W49-OPEN-1, W49-OPEN-2, W49-OPEN-4)
;; =============================================================================
(let ()
  ;; (w49-open1) Anti-Planetary-Fortress Comp Discipline (#5186380):
  ;; 1a. Zerg facing confirmed enemy Planetary Fortress + repairing SCVs decays melee Ling/Bane
  ;;     and prioritizes Ravager/Roach/Lurker/BroodLord siege & anti-repair counters!
  (define fp-z-vs-pf
    (build-frame-perception
     9200
     (list (mk-fp-unit 1 'drone 32.0 32.0) (mk-fp-unit 2 'roach 46.0 32.0))
     (list (mk-fp-unit 10 'lair 32.0 32.0) (mk-fp-unit 11 'hatchery 52.0 32.0))
     (list (mk-fp-unit 901 'scv 68.0 32.0) (mk-fp-unit 902 'scv 69.0 33.0)
           (mk-fp-unit 903 'scv 68.0 34.0) (mk-fp-unit 904 'scv 70.0 31.0)
           (mk-fp-unit 905 'marine 71.0 32.0) (mk-fp-unit 906 'marine 72.0 33.0))
     (list (mk-fp-unit 950 'planetary-fortress 69.0 32.0 #:hp 1500.0 #:max-hp 1500.0))
     #:race 'Zerg #:minerals 420 #:vespene 260 #:supply-used 76 #:supply-cap 110))
  (define owm-enemy-pf
    (mk-owm-summary #:frame 9200 #:enemy-race 'Terran #:confirmed-bases 4
                    #:believed-army-sup 36 #:believed-army-val 2600 #:siege-turtle-cnt 3
                    #:known-units (hasheq 'marine 12 'siege-tank-sieged 2)
                    #:known-bldgs (hasheq 'planetary-fortress 2 'bunker 1 'missile-turret 2)))
  (define inp-w49-1a
    (mk-step-input #:frame 9200 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 420 #:gas 260 #:supply-used 76 #:supply-cap 110
                   #:larva-count 5 #:mineral-harvesters 36 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'roach-warren 1
                                         'baneling-nest 1 'hydralisk-den 1 'lurker-den 1
                                         'evolution-chamber 2 'extractor 5)
                   #:open-slots (hasheq 'larva 5 'roach 4 'zergling 6 'hydralisk 2 'worker 48)
                   #:units (hasheq 'drone 48 'queen 4 'roach 4 'zergling 6 'hydralisk 2)
                   #:researched-upgrades '(metabolic-boost)
                   #:perception fp-z-vs-pf
                   #:owm owm-enemy-pf))
  (define ed-w49-1a (build-believed-enemy-distribution inp-w49-1a))
  (define sc-w49-1a (score-candidate-combat-units inp-w49-1a ed-w49-1a))
  (check-true (and (> (hash-ref sc-w49-1a 'ravager 0.0) (hash-ref sc-w49-1a 'zergling 0.0))
                   (> (hash-ref sc-w49-1a 'roach 0.0) (hash-ref sc-w49-1a 'zergling 0.0))
                   (> (hash-ref sc-w49-1a 'lurker 0.0) (hash-ref sc-w49-1a 'baneling 0.0)))
              "w49-open1a1: Confirmed Planetary Fortress + repairing SCVs ranks Ravager/Roach/Lurker above Zergling/Baneling")
  (define st-w49-1a (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w49-1a #t)
  (define out-w49-1a (step-macro-engine! st-w49-1a inp-w49-1a))
  (define mix-w49-1a (macro-step-output-comp-mix out-w49-1a))
  (define ords-w49-1a (macro-step-output-orders out-w49-1a))
  (check-true (and (> (+ (hash-ref mix-w49-1a 'ravager 0.0)
                         (hash-ref mix-w49-1a 'roach 0.0)
                         (hash-ref mix-w49-1a 'lurker 0.0)
                         (hash-ref mix-w49-1a 'brood-lord 0.0))
                      (+ (hash-ref mix-w49-1a 'zergling 0.0)
                         (hash-ref mix-w49-1a 'baneling 0.0)))
                   (not (orders-have-sym? ords-w49-1a 'baneling))
                   (or (orders-have-sym? ords-w49-1a 'ravager)
                       (orders-have-sym? ords-w49-1a 'roach)
                       (orders-have-sym? ords-w49-1a 'lurker)))
              "w49-open1a2: Zerg vs Planetary Fortress shifts comp-mix and orders to Ravager/Roach/Lurker without Baneling feeds")

  ;; 1b. Protoss & Terran vs confirmed enemy Planetary Fortress boost siege/anti-armor counters
  (define inp-w49-1b-p
    (mk-step-input #:frame 11000 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 500 #:gas 350 #:supply-used 100 #:supply-cap 150
                   #:mineral-harvesters 40 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'warp-gate 6 'cybernetics-core 1
                                         'robotics-facility 2 'robotics-bay 1 'stargate 1 'fleet-beacon 1 'assimilator 6)
                   #:units (hasheq 'probe 52 'stalker 8 'zealot 6 'immortal 2)
                   #:owm owm-enemy-pf))
  (define sc-w49-1b-p (score-candidate-combat-units inp-w49-1b-p (build-believed-enemy-distribution inp-w49-1b-p)))
  (check-true (and (> (hash-ref sc-w49-1b-p 'immortal 0.0) (hash-ref sc-w49-1b-p 'zealot 0.0))
                   (> (hash-ref sc-w49-1b-p 'tempest 0.0) (hash-ref sc-w49-1b-p 'zealot 0.0)))
              "w49-open1b1: Protoss vs enemy Planetary Fortress boosts Immortal/Tempest over melee Zealot")
  (define inp-w49-1b-t
    (mk-step-input #:frame 11000 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 500 #:gas 350 #:supply-used 100 #:supply-cap 150
                   #:mineral-harvesters 40 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 3 'barracks 4 'barracks-reactor 2 'barracks-techlab 2
                                         'factory 2 'factory-techlab 2 'starport 2 'starport-techlab 1 'fusion-core 1 'refinery 6)
                   #:units (hasheq 'scv 52 'marine 14 'siege-tank 2)
                   #:owm owm-enemy-pf))
  (define sc-w49-1b-t (score-candidate-combat-units inp-w49-1b-t (build-believed-enemy-distribution inp-w49-1b-t)))
  (check-true (and (> (hash-ref sc-w49-1b-t 'siege-tank 0.0) (hash-ref sc-w49-1b-t 'marine 0.0))
                   (> (hash-ref sc-w49-1b-t 'liberator 0.0) 0.0))
              "w49-open1b2: Terran vs enemy Planetary Fortress boosts SiegeTank/Liberator over raw Marine")

  ;; (w49-open2a) Zero Blind Midgame Spores vs Pure Ground Terran Tanks + Medivacs (#5185910):
  (define fp-z-pure-gnd-tanks
    (build-frame-perception
     8600
     (append (list (mk-fp-unit 1 'drone 32.0 32.0) (mk-fp-unit 2 'drone 52.0 32.0)
                   (mk-fp-unit 3 'drone 72.0 32.0) (mk-fp-unit 4 'drone 92.0 32.0))
             (for/list ([i (in-range 10)])
               (mk-fp-unit (+ 200 i) 'roach (+ 48.0 (* 0.4 i)) 32.0)))
     (list (mk-fp-unit 10 'lair 32.0 32.0)
           (mk-fp-unit 11 'hatchery 52.0 32.0)
           (mk-fp-unit 12 'hatchery 72.0 32.0)
           (mk-fp-unit 13 'hatchery 92.0 32.0)
           (mk-fp-unit 14 'spawning-pool 36.0 36.0))
     ;; Frontal Bio-Hellion-Tank push with 2 healing Medivacs near our 3rd base (0 air combat, 0 cloak!)
     (list (mk-fp-unit 801 'medivac 78.0 36.0)
           (mk-fp-unit 802 'medivac 80.0 36.0)
           (mk-fp-unit 803 'hellion 79.0 35.0)
           (mk-fp-unit 804 'hellion 80.0 35.0)
           (mk-fp-unit 805 'marine 81.0 35.0)
           (mk-fp-unit 806 'siege-tank-sieged 82.0 36.0))
     '() #:race 'Zerg #:minerals 450 #:vespene 180 #:supply-used 94 #:supply-cap 120))
  (define owm-tanktripel-gnd
    (mk-owm-summary #:frame 8600 #:enemy-race 'Terran #:confirmed-bases 3
                    #:believed-army-sup 54 #:believed-army-val 3200
                    #:known-units (hasheq 'marine 18 'hellion 8 'siege-tank-sieged 4 'medivac 2)
                    #:known-bldgs (hasheq 'barracks 4 'factory 2 'starport 1)))
  (define st-w49-2a1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w49-2a1 #t)
  (define out-w49-2a1
    (step-macro-engine!
     st-w49-2a1
     (mk-step-input #:frame 8600 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 450 #:gas 180 #:supply-used 94 #:supply-cap 120
                    #:larva-count 5 #:mineral-harvesters 44 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 3 'spawning-pool 1 'roach-warren 1
                                          'baneling-nest 1 'hydralisk-den 1 'evolution-chamber 2 'extractor 4)
                    #:open-slots (hasheq 'larva 5 'worker 56)
                    #:units (hasheq 'drone 56 'queen 4 'roach 10 'zergling 14 'hydralisk 4)
                    #:perception fp-z-pure-gnd-tanks
                    #:owm owm-tanktripel-gnd)))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w49-2a1) 'spore-crawler)
                   (reservations-have-sym? (macro-step-output-reservations out-w49-2a1) 'spore-crawler))
               "w49-open2a1: Pure ground Bio-Tank-Medivac with 0 air-combat/cloak orders & reserves 0 blind Spores before 7:30")

  ;; Even past 8:00 (f=11424) on 4 bases with 0 enemy air/Starport/cloak, outer-base static anchors build 0 blind Spores!
  (define st-w49-2a2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w49-2a2 #t)
  (define out-w49-2a2
    (step-macro-engine!
     st-w49-2a2
     (mk-step-input #:frame 11424 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 700 #:gas 220 #:supply-used 118 #:supply-cap 150
                    #:larva-count 4 #:mineral-harvesters 50 #:gas-harvesters 15
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 3 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'evolution-chamber 2 'extractor 5)
                    #:open-slots (hasheq 'larva 4 'worker 65)
                    #:units (hasheq 'drone 65 'queen 4 'roach 12 'hydralisk 10 'zergling 12)
                    #:owm (mk-owm-summary #:frame 11424 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:believed-army-sup 58 #:believed-army-val 3600
                                          #:known-units (hasheq 'marine 24 'siege-tank-sieged 6)
                                          #:known-bldgs (hasheq 'barracks 5 'factory 2)))))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w49-2a2) 'spore-crawler)
                   (reservations-have-sym? (macro-step-output-reservations out-w49-2a2) 'spore-crawler))
               "w49-open2a2: Pure ground Terran Tanks with 0 air/Starport/cloak builds 0 blind outer-base Spores")

  ;; (w49-open2b) PvP Midgame Robo-Splash Commitment (#5185648):
  ;; 2b1. Past 5:30 (f=8736) with ready RoboticsFacility vs >= 14 supply Protoss ground (< 0.25 air):
  ;;      boosts Colossus/Disruptor and promotes RoboticsBay!
  (define owm-pvp-gw-imm
    (mk-owm-summary #:frame 8736 #:enemy-race 'Protoss #:confirmed-bases 3
                    #:believed-army-sup 44 #:believed-army-val 3600
                    #:known-units (hasheq 'stalker 10 'zealot 6 'immortal 3)
                    #:known-bldgs (hasheq 'nexus 3 'gateway 6 'robotics-facility 1 'twilight-council 1)))
  (define st-w49-2b1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w49-2b1 #t)
  (define out-w49-2b1
    (step-macro-engine!
     st-w49-2b1
     (mk-step-input #:frame 8736 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 420 #:gas 260 #:supply-used 96 #:supply-cap 130
                    #:mineral-harvesters 36 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 9 'warp-gate 6 'gateway 6 'cybernetics-core 1
                                          'robotics-facility 1 'twilight-council 1 'templar-archive 1 'assimilator 4)
                    #:open-slots (hasheq 'warp-gate 6 'robotics-facility 1 'worker 48)
                    #:units (hasheq 'probe 48 'stalker 10 'zealot 6 'immortal 3 'archon 2)
                    #:researched-upgrades '(warp-gate-research blink charge)
                    #:owm owm-pvp-gw-imm)))
  (define mix-w49-2b1 (macro-step-output-comp-mix out-w49-2b1))
  (check-true (and (>= (+ (hash-ref mix-w49-2b1 'colossus 0.0)
                          (hash-ref mix-w49-2b1 'disruptor 0.0))
                       0.14)
                   (or (orders-have-sym? (macro-step-output-orders out-w49-2b1) 'robotics-bay)
                       (reservations-have-sym? (macro-step-output-reservations out-w49-2b1) 'robotics-bay)))
              "w49-open2b1: PvP midgame past 5:30 vs >=14 sup Protoss ground with Robo ready promotes RoboticsBay")

  ;; 2b2. With RoboticsBay ready + open RoboticsFacility in PvP midgame, commits Colossus or Disruptor!
  (define st-w49-2b2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w49-2b2 #t)
  (define out-w49-2b2
    (step-macro-engine!
     st-w49-2b2
     (mk-step-input #:frame 10000 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 520 #:gas 340 #:supply-used 110 #:supply-cap 150
                    #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'warp-gate 6 'gateway 6 'cybernetics-core 1
                                          'robotics-facility 2 'robotics-bay 1 'twilight-council 1 'assimilator 6)
                    #:open-slots (hasheq 'warp-gate 6 'robotics-facility 2 'worker 52)
                    #:units (hasheq 'probe 52 'stalker 12 'zealot 8 'immortal 4)
                    #:researched-upgrades '(warp-gate-research blink charge)
                    #:owm owm-pvp-gw-imm)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w49-2b2) 'colossus)
                  (orders-have-sym? (macro-step-output-orders out-w49-2b2) 'disruptor))
              "w49-open2b2: Ready RoboticsBay in midgame PvP commits Colossus or Disruptor splash")

  ;; (w49-open4) Eliminate Late-Game sav=ghost Bank-Float Deadlock (#5185023):
  ;; 4a. Terran with 962M/80G + ready GhostAcademy + 0 open BarracksTechLab slots NEVER locks sav=ghost
  ;;     and immediately spends mineral bank on Bio/Tanks/Vikings!
  (define owm-tvz-lurk-muta
    (mk-owm-summary #:frame 18500 #:enemy-race 'Zerg #:confirmed-bases 6 #:req-aa? #t #:req-det? #t
                    #:believed-army-sup 92 #:believed-army-val 6800
                    #:known-units (hasheq 'lurker-mp-burrowed 6 'mutalisk 12 'roach 10 'zergling 24)
                    #:known-bldgs (hasheq 'hatchery 5 'hive 1 'spire 1 'lurker-den 1)))
  (define st-w49-4a (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w49-4a #t)
  (define out-w49-4a
    (step-macro-engine!
     st-w49-4a
     (mk-step-input #:frame 18500 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 962 #:gas 80 #:supply-used 136 #:supply-cap 180
                    #:mineral-harvesters 48 #:gas-harvesters 15
                    #:ready-bldgs (hasheq 'orbital-command 4 'planetary-fortress 1 'supply-depot 16
                                          'barracks 6 'barracks-reactor 5 'barracks-techlab 1
                                          'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                          'ghost-academy 1 'engineering-bay 2 'armory 1 'refinery 8)
                    #:open-slots (hasheq 'barracks-reactor 10 'barracks-techlab 0 'factory-techlab 2
                                         'starport-reactor 4 'worker 63)
                    #:units (hasheq 'scv 63 'marine 26 'marauder 8 'siege-tank 4 'medivac 4 'viking-fighter 4 'ghost 2)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells
                                            terran-infantry-weapons-1 terran-infantry-armor-1)
                    #:owm owm-tvz-lurk-muta)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w49-4a) 'ghost)
               "w49-open4a1: 0 open BarracksTechLab slots NEVER locks sav=ghost escrow")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w49-4a) 'marine)
                  (orders-have-sym? (macro-step-output-orders out-w49-4a) 'viking-fighter)
                  (orders-have-sym? (macro-step-output-orders out-w49-4a) 'siege-tank))
              "w49-open4a2: 962M/80G with 0 open RaxTechLab immediately spends minerals on Bio/Vikings/Tanks")

  ;; 4b. Terran with 962M/80G + 1 open BarracksTechLab (waiting on gas < 125G while floating >= 500M)
  ;;     NEVER deadlocks sav=ghost and keeps spending 962M on Bio/Tanks/Vikings/Marauders!
  (define st-w49-4b (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w49-4b #t)
  (define out-w49-4b
    (step-macro-engine!
     st-w49-4b
     (mk-step-input #:frame 18500 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 962 #:gas 80 #:supply-used 136 #:supply-cap 180
                    #:mineral-harvesters 48 #:gas-harvesters 15
                    #:ready-bldgs (hasheq 'orbital-command 4 'planetary-fortress 1 'supply-depot 16
                                          'barracks 6 'barracks-reactor 5 'barracks-techlab 1
                                          'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                          'ghost-academy 1 'engineering-bay 2 'armory 1 'refinery 8)
                    #:open-slots (hasheq 'barracks-reactor 10 'barracks-techlab 1 'factory-techlab 2
                                         'starport-reactor 4 'worker 63)
                    #:units (hasheq 'scv 63 'marine 26 'marauder 8 'siege-tank 4 'medivac 4 'viking-fighter 4 'ghost 2)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells
                                            terran-infantry-weapons-1 terran-infantry-armor-1)
                    #:owm owm-tvz-lurk-muta)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w49-4b) 'ghost)
               "w49-open4b1: High 962M mineral bank waiting on Ghost gas (<125G) NEVER locks sav=ghost")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w49-4b) 'marine)
                  (orders-have-sym? (macro-step-output-orders out-w49-4b) 'marauder)
                  (orders-have-sym? (macro-step-output-orders out-w49-4b) 'viking-fighter))
              "w49-open4b2: High 962M mineral bank continues training Bio/Vikings instead of freezing on sav=ghost")

  ;; 4c. Ghost target share scales smoothly to HV spellcaster/armored-bio-psionic threat supply
  ;;     (near-zero vs pure Roach/Ling/Queen-4; active complement vs Lurker/Ultra/Viper/Infestor)
  (define inp-w49-4c-base
    (mk-step-input #:frame 16000 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 450 #:gas 350 #:supply-used 130 #:supply-cap 180
                   #:mineral-harvesters 46 #:gas-harvesters 15
                   #:ready-bldgs (hasheq 'orbital-command 4 'barracks 6 'barracks-reactor 4 'barracks-techlab 2
                                         'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                         'ghost-academy 1 'engineering-bay 2 'armory 1 'refinery 8)
                   #:units (hasheq 'scv 61 'marine 24 'marauder 8 'siege-tank 6 'medivac 4 'ghost 0)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells)))
  (define ed-no-hv (hasheq 'roach 10.0 'zergling 20.0 'queen 4.0 'mutalisk 8.0))
  (define ed-heavy-hv (hasheq 'lurker 6.0 'ultralisk 3.0 'viper 2.0 'infestor 2.0 'zergling 16.0))
  (define sc-no-hv (score-candidate-combat-units inp-w49-4c-base ed-no-hv))
  (define sc-heavy-hv (score-candidate-combat-units inp-w49-4c-base ed-heavy-hv))
  (check-true (> (hash-ref sc-heavy-hv 'ghost 0.0) (* 3.0 (hash-ref sc-no-hv 'ghost 0.001)))
              "w49-open4c: Ghost score scales smoothly >3x higher vs Lurker/Ultra/Viper/Infestor than vs Roach/Ling/Muta"))

;; =============================================================================
;; Wave 50 Lane 3: Live Archon 0M/0G, Medivac Bio-Support Ratio, TvT Upgrades &
;; Viking Lock Fix, PvP Charge/Blink+Robo Before HT, Zerg <5:30 Macro Harmony
;; =============================================================================
(let ()
  ;; (w50-p1-5a) Eliminate Residual sav=archon Escrow Leak Under Live SC2 UnitTypeData (#5186020/#5185987):
  ;; Simulate live SC2 protobuf UnitTypeData reporting Archon composite cost 175M/275G/4-supply.
  (dynamic-wind
    (lambda ()
      (register-sc2-live-unit-data! 'archon 175 275 4 268 0 #f 3.94 0.0 3.0 3.0 #f #f)
      (finalize-sc2-live-unit-costs!))
    (lambda ()
      (define owm-pvz-ling-hydra
        (mk-owm-summary #:frame 14500 #:enemy-race 'Zerg #:confirmed-bases 4
                        #:believed-army-sup 68 #:believed-army-val 4200
                        #:known-units (hasheq 'zergling 32 'baneling 12 'hydralisk 14 'roach 8)
                        #:known-bldgs (hasheq 'hatchery 4 'lair 1 'baneling-nest 1 'hydralisk-den 1)))
      ;; 1a: Low minerals/gas (<175M, <275G) with 0 open HT slots NEVER locks sav=archon!
      (define st-arch-0 (make-macro-engine-state))
      (set-macro-engine-state-bo-handoff-active?! st-arch-0 #t)
      (define out-arch-0
        (step-macro-engine!
         st-arch-0
         (mk-step-input #:frame 14500 #:race 'Protoss #:enemy-race 'Zerg
                        #:minerals 120 #:gas 90 #:supply-used 118 #:supply-cap 150
                        #:mineral-harvesters 44 #:gas-harvesters 14
                        #:ready-bldgs (hasheq 'nexus 3 'pylon 12 'warp-gate 8 'gateway 8
                                              'cybernetics-core 1 'twilight-council 1
                                              'templar-archive 1 'robotics-facility 1 'forge 1 'assimilator 6)
                        #:open-slots (hasheq 'warp-gate 4 'high-templar 0 'worker 58)
                        #:units (hasheq 'probe 58 'zealot 14 'stalker 8 'immortal 3 'high-templar 0)
                        #:researched-upgrades '(warp-gate-research charge blink)
                        #:owm owm-pvz-ling-hydra)))
      (check-false (reservations-have-sym? (macro-step-output-reservations out-arch-0) 'archon)
                   "w50-p1-5a1: Live SC2 Archon 175M/275G cost with 0 HTs NEVER locks sav=archon escrow")

      ;; 1b: With 2 live High Templars and only 100M/40G (<175M, <275G), Archon merges at 0M/0G with zero escrow!
      (define st-arch-2 (make-macro-engine-state))
      (set-macro-engine-state-bo-handoff-active?! st-arch-2 #t)
      (define out-arch-2
        (step-macro-engine!
         st-arch-2
         (mk-step-input #:frame 14500 #:race 'Protoss #:enemy-race 'Zerg
                        #:minerals 100 #:gas 40 #:supply-used 122 #:supply-cap 150
                        #:mineral-harvesters 44 #:gas-harvesters 14
                        #:ready-bldgs (hasheq 'nexus 3 'pylon 12 'warp-gate 8 'gateway 8
                                              'cybernetics-core 1 'twilight-council 1
                                              'templar-archive 1 'robotics-facility 1 'forge 1 'assimilator 6)
                        #:open-slots (hasheq 'warp-gate 4 'high-templar 2 'worker 58)
                        #:units (hasheq 'probe 58 'zealot 14 'stalker 8 'immortal 3 'high-templar 2)
                        #:researched-upgrades '(warp-gate-research charge blink)
                        #:owm owm-pvz-ling-hydra)))
      (check-false (reservations-have-sym? (macro-step-output-reservations out-arch-2) 'archon)
                   "w50-p1-5a2: Live SC2 Archon 175M/275G cost with 2 HTs NEVER locks sav=archon escrow")
      (check-true (orders-have-sym? (macro-step-output-orders out-arch-2) 'archon)
                  "w50-p1-5a3: Live SC2 Archon merges 2 HTs at 0M/0G even when bank is 100M/40G (<175M/275G)"))
    (lambda ()
      (reset-sc2-live-game-data!)))

  ;; (w50-p1-4a) Terran Medivac Continuous Bio-Support Ratio (ZERO Arbitrary Integer Caps, #5185646):
  (define owm-tvz-bio
    (mk-owm-summary #:frame 12500 #:enemy-race 'Zerg #:confirmed-bases 3
                    #:believed-army-sup 60 #:believed-army-val 3600
                    #:known-units (hasheq 'zergling 28 'baneling 10 'roach 12 'hydralisk 8)
                    #:known-bldgs (hasheq 'hatchery 3 'lair 1 'baneling-nest 1 'roach-warren 1)))
  (define inp-med-low
    (mk-step-input #:frame 12500 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 420 #:gas 260 #:supply-used 112 #:supply-cap 150
                   #:mineral-harvesters 44 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 14 'barracks 5
                                         'barracks-reactor 3 'barracks-techlab 2
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                         'engineering-bay 2 'armory 1 'refinery 6)
                   #:open-slots (hasheq 'barracks-reactor 4 'barracks-techlab 1
                                        'factory-techlab 1 'starport-reactor 2 'worker 56)
                   #:units (hasheq 'scv 56 'marine 28 'marauder 6 'siege-tank 4 'medivac 2) ; 40 Bio sup, 2 Medivacs (ratio 0.10)
                   #:researched-upgrades '(stimpack combat-shield)
                   #:owm owm-tvz-bio))
  (define inp-med-sat
    (mk-step-input #:frame 12500 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 420 #:gas 260 #:supply-used 118 #:supply-cap 150
                   #:mineral-harvesters 44 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 14 'barracks 5
                                         'barracks-reactor 3 'barracks-techlab 2
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                         'engineering-bay 2 'armory 1 'refinery 6)
                   #:open-slots (hasheq 'barracks-reactor 4 'barracks-techlab 1
                                        'factory-techlab 1 'starport-reactor 2 'worker 56)
                   #:units (hasheq 'scv 56 'marine 20 'marauder 6 'siege-tank 4 'medivac 6) ; 32 Bio sup, 6 Medivacs (ratio 0.375)
                   #:researched-upgrades '(stimpack combat-shield)
                   #:owm owm-tvz-bio))
  (define inp-med-bigbio
    (mk-step-input #:frame 16500 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 620 #:gas 360 #:supply-used 158 #:supply-cap 200
                   #:mineral-harvesters 48 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'orbital-command 4 'supply-depot 18 'barracks 8
                                         'barracks-reactor 5 'barracks-techlab 3
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                         'engineering-bay 2 'armory 1 'refinery 7)
                   #:open-slots (hasheq 'barracks-reactor 6 'barracks-techlab 2
                                        'factory-techlab 1 'starport-reactor 2 'worker 62)
                   #:units (hasheq 'scv 62 'marine 60 'marauder 12 'siege-tank 4 'medivac 5) ; 84 Bio sup, 5 Medivacs (ratio 0.119)
                   #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1 terran-infantry-armor-1)
                   #:owm owm-tvz-bio))
  (define ed-tvz-bio (hasheq 'zergling 28.0 'baneling 10.0 'roach 12.0 'hydralisk 8.0))
  (define sc-med-low (score-candidate-combat-units inp-med-low ed-tvz-bio))
  (define sc-med-sat (score-candidate-combat-units inp-med-sat ed-tvz-bio))
  (define sc-med-big (score-candidate-combat-units inp-med-bigbio ed-tvz-bio))
  (check-true (< (hash-ref sc-med-sat 'medivac 0.0) (* 0.35 (hash-ref sc-med-low 'medivac 0.001)))
              "w50-p1-4a1: Saturated Medivac ratio (6 Medivacs / 32 Bio sup) decays score <0.35x vs 2 Medivacs / 40 Bio sup")
  (check-true (> (hash-ref sc-med-big 'medivac 0.0) (* 2.5 (hash-ref sc-med-sat 'medivac 0.001)))
              "w50-p1-4a2: Continuous Bio-support ratio scales smoothly at 84 Bio sup / 5 Medivacs (no arbitrary 4/6 cap)")
  (define st-med-sat (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-med-sat #t)
  (define out-med-sat (step-macro-engine! st-med-sat inp-med-sat))
  (check-false (orders-have-sym? (macro-step-output-orders out-med-sat) 'medivac)
               "w50-p1-4a3: Saturated 6 Medivacs / 32 Bio sup emits 0 extra Medivac orders")
  (check-false (reservations-have-sym? (macro-step-output-reservations out-med-sat) 'medivac)
               "w50-p1-4a4: Saturated 6 Medivacs / 32 Bio sup NEVER locks sav=medivac escrow")

  ;; (w50-p1-4b) TvT On-Schedule Upgrades + Break Residual sav=viking-fighter Lock (#5186369/#5186443):
  (define owm-tvt-2b
    (mk-owm-summary #:frame 7392 #:enemy-race 'Terran #:confirmed-bases 2
                    #:believed-army-sup 26 #:believed-army-val 1800
                    #:known-units (hasheq 'marine 12 'siege-tank 2 'medivac 1 'viking-fighter 2)
                    #:known-bldgs (hasheq 'orbital-command 2 'barracks 3 'factory 1 'starport 1)))
  ;; 4b1: 2-base TvT at 5:30 (7392f, 36 SCVs) promotes EngineeringBay on schedule!
  (define st-tvt-eb (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-tvt-eb #t)
  (define out-tvt-eb
    (step-macro-engine!
     st-tvt-eb
     (mk-step-input #:frame 7392 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 340 #:gas 160 #:supply-used 68 #:supply-cap 94
                    #:mineral-harvesters 27 #:gas-harvesters 9
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 8 'barracks 3
                                          'barracks-reactor 2 'barracks-techlab 1
                                          'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                          'refinery 3)
                    #:open-slots (hasheq 'barracks-reactor 2 'barracks-techlab 1
                                         'factory-techlab 1 'starport-reactor 2 'worker 36)
                    #:units (hasheq 'scv 36 'marine 14 'marauder 2 'siege-tank 2 'medivac 2 'viking-fighter 2)
                    #:researched-upgrades '(stimpack)
                    #:owm owm-tvt-2b)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-tvt-eb) 'engineering-bay)
                  (reservations-have-sym? (macro-step-output-reservations out-tvt-eb) 'engineering-bay))
              "w50-p1-4b1: 2-base TvT at 5:30 (36 SCVs) promotes EngineeringBay on schedule")

  ;; 4b2: 2-base TvT at 6:15 (8400f, 40 SCVs, 3rd CC building, ready EBay) starts +1 Infantry Weapons on schedule!
  (define st-tvt-upg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-tvt-upg #t)
  (define out-tvt-upg
    (step-macro-engine!
     st-tvt-upg
     (mk-step-input #:frame 8400 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 360 #:gas 240 #:supply-used 78 #:supply-cap 110
                    #:mineral-harvesters 28 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 10 'barracks 3
                                          'barracks-reactor 2 'barracks-techlab 1
                                          'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                          'engineering-bay 1 'refinery 4)
                    #:total-bldgs (hasheq 'orbital-command 2 'command-center 1 'supply-depot 10 'barracks 3
                                          'barracks-reactor 2 'barracks-techlab 1
                                          'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                          'engineering-bay 1 'refinery 4)
                    #:open-slots (hasheq 'barracks-reactor 2 'barracks-techlab 1
                                         'factory-techlab 1 'starport-reactor 2
                                         'engineering-bay 1 'worker 40)
                    #:units (hasheq 'scv 40 'marine 18 'marauder 2 'siege-tank 3 'medivac 2 'viking-fighter 2)
                    #:researched-upgrades '(stimpack combat-shield)
                    #:owm owm-tvt-2b)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-tvt-upg) 'terran-infantry-weapons-1)
                  (orders-have-sym? (macro-step-output-orders out-tvt-upg) 'terran-infantry-armor-1)
                  (reservations-have-sym? (macro-step-output-reservations out-tvt-upg) 'terran-infantry-weapons-1))
              "w50-p1-4b2: 2-base TvT at 6:15 (40 SCVs) starts +1 Infantry Weapons/Armor on schedule")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-tvt-upg) 'armory)
                  (reservations-have-sym? (macro-step-output-reservations out-tvt-upg) 'armory))
              "w50-p1-4b2b: 2-base TvT at 6:15 (40 SCVs, 3 Tanks) promotes Armory on schedule")

  ;; 4b3: Viking escrow NEVER locks when Starports are busy (0 open slots) OR when AA parity >= 1.15x
  ;;      OR when floating >= 500M waiting on gas while enemy air share < 0.25 & Tanks/Bio are deficit!
  (define owm-tvt-tank-heavy
    (mk-owm-summary #:frame 12800 #:enemy-race 'Terran #:confirmed-bases 3 #:req-aa? #t
                    #:believed-army-sup 68 #:believed-army-val 4600
                    #:known-units (hasheq 'marine 24 'siege-tank 6 'medivac 2 'viking-fighter 2)
                    #:known-bldgs (hasheq 'orbital-command 3 'barracks 5 'factory 2 'starport 1)))
  (define st-vik-busy (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-vik-busy #t)
  (define out-vik-busy
    (step-macro-engine!
     st-vik-busy
     (mk-step-input #:frame 12800 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 340 #:gas 45 #:supply-used 98 #:supply-cap 134
                    #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 12 'barracks 5
                                          'barracks-reactor 3 'barracks-techlab 2
                                          'factory 2 'factory-techlab 2 'starport 1 'starport-reactor 1
                                          'engineering-bay 2 'armory 1 'refinery 6)
                    #:open-slots (hasheq 'barracks-reactor 4 'barracks-techlab 1
                                         'factory-techlab 1 'starport-reactor 0 'starport 0 'worker 52)
                    #:units (hasheq 'scv 52 'marine 14 'marauder 4 'siege-tank 2 'medivac 2 'viking-fighter 2)
                    #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1)
                    #:owm owm-tvt-tank-heavy)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-vik-busy) 'viking-fighter)
               "w50-p1-4b3: 0 open Starport slots NEVER locks sav=viking-fighter escrow")

  (define st-vik-float (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-vik-float #t)
  (define out-vik-float
    (step-macro-engine!
     st-vik-float
     (mk-step-input #:frame 12800 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 640 #:gas 45 #:supply-used 94 #:supply-cap 134
                    #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 12 'barracks 5
                                          'barracks-reactor 3 'barracks-techlab 2
                                          'factory 2 'factory-techlab 2 'starport 1 'starport-reactor 1
                                          'engineering-bay 2 'armory 1 'refinery 6)
                    #:open-slots (hasheq 'barracks-reactor 6 'barracks-techlab 1
                                         'factory-techlab 1 'starport-reactor 2 'worker 52)
                    #:units (hasheq 'scv 52 'marine 10 'marauder 2 'siege-tank 1 'medivac 2 'viking-fighter 2)
                    #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1)
                    #:owm owm-tvt-tank-heavy)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-vik-float) 'viking-fighter)
               "w50-p1-4b4: Floating 640M waiting on gas (<75G) with low air share & Tank/Bio deficit NEVER locks sav=viking-fighter")
  (check-true (orders-have-sym? (macro-step-output-orders out-vik-float) 'marine)
              "w50-p1-4b5: Floating 640M with broken Viking lock immediately spends minerals on Bio")

  ;; 4b6: AA parity already met (>= 1.15x: 8 allied Vikings vs 5 enemy Vikings) NEVER locks sav=viking-fighter!
  (define owm-tvt-air-parity
    (mk-owm-summary #:frame 13400 #:enemy-race 'Terran #:confirmed-bases 3 #:req-aa? #t
                    #:believed-army-sup 68 #:believed-army-val 4600
                    #:known-units (hasheq 'marine 18 'siege-tank 5 'viking-fighter 5 'medivac 2)
                    #:known-bldgs (hasheq 'orbital-command 3 'barracks 5 'factory 2 'starport 2)))
  (define st-vik-parity (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-vik-parity #t)
  (define out-vik-parity
    (step-macro-engine!
     st-vik-parity
     (mk-step-input #:frame 13400 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 340 #:gas 45 #:supply-used 112 #:supply-cap 150
                    #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 14 'barracks 5
                                          'barracks-reactor 3 'barracks-techlab 2
                                          'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                          'engineering-bay 2 'armory 1 'refinery 6)
                    #:open-slots (hasheq 'barracks-reactor 4 'barracks-techlab 1
                                         'factory-techlab 1 'starport-reactor 4 'worker 52)
                    #:units (hasheq 'scv 52 'marine 18 'marauder 4 'siege-tank 4 'medivac 2 'viking-fighter 8)
                    #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1)
                    #:owm owm-tvt-air-parity)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-vik-parity) 'viking-fighter)
               "w50-p1-4b6: >=1.15x allied AA parity (8 Vikings vs 5 enemy Vikings) NEVER locks sav=viking-fighter")

  ;; (w50-p1-5b) PvP Midgame (<10:00) Charge/Blink + Robo Before HT (#5187141):
  (define owm-pvp-6m
    (mk-owm-summary #:frame 8568 #:enemy-race 'Protoss #:confirmed-bases 2
                    #:believed-army-sup 30 #:believed-army-val 2100
                    #:known-units (hasheq 'stalker 8 'zealot 4 'immortal 2)
                    #:known-bldgs (hasheq 'nexus 2 'gateway 4 'robotics-facility 1 'twilight-council 1)))
  (define inp-pvp-6m
    (mk-step-input #:frame 8568 #:race 'Protoss #:enemy-race 'Protoss
                   #:minerals 420 #:gas 260 #:supply-used 76 #:supply-cap 102
                   #:mineral-harvesters 30 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 7 'warp-gate 4 'gateway 4
                                         'cybernetics-core 1 'robotics-facility 1
                                         'twilight-council 1 'assimilator 4)
                   #:open-slots (hasheq 'warp-gate 4 'robotics-facility 1 'twilight-council 1 'worker 42)
                   #:units (hasheq 'probe 42 'stalker 8 'zealot 2 'immortal 2)
                   #:researched-upgrades '(warp-gate-research)
                   #:owm owm-pvp-6m))
  (define sc-pvp-6m (score-candidate-combat-units inp-pvp-6m (hasheq 'stalker 8.0 'zealot 4.0 'immortal 2.0)))
  (check-true (> (hash-ref sc-pvp-6m 'immortal 0.0) (* 2.0 (hash-ref sc-pvp-6m 'high-templar 0.001)))
              "w50-p1-5b1: PvP midgame <10:00 vs Stalker/Zealot/Immortal scores Immortal >2x above pre-Storm High Templar")
  (define st-pvp-6m (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-pvp-6m #t)
  (define out-pvp-6m (step-macro-engine! st-pvp-6m inp-pvp-6m))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-pvp-6m) 'templar-archive)
                   (reservations-have-sym? (macro-step-output-reservations out-pvp-6m) 'templar-archive))
               "w50-p1-5b2: PvP midgame <10:00 without Blink/Charge/RoboBay defers TemplarArchive")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-pvp-6m) 'blink)
                  (orders-have-sym? (macro-step-output-orders out-pvp-6m) 'charge)
                  (orders-have-sym? (macro-step-output-orders out-pvp-6m) 'robotics-bay)
                  (reservations-have-sym? (macro-step-output-reservations out-pvp-6m) 'robotics-bay))
              "w50-p1-5b3: PvP midgame <10:00 promotes Blink/Charge or RoboticsBay ahead of TemplarArchive")

  ;; (w50-p0-1) Zerg Unpressured Early-Macro Harmony (<5:30):
  ;; 5a: Unpressured Zerg at 4:30 (6048f, 32 Drones, 4 Queens, 8 Lings, 5 open Larvae) prioritizes Drones
  ;;     and disables zerg-larva-flush army over-production!
  (define owm-zvt-passive-4m30
    (mk-owm-summary #:frame 6048 #:enemy-race 'Terran #:confirmed-bases 2
                    #:believed-army-sup 6 #:believed-army-val 300 #:imminent-sup 2
                    #:known-units (hasheq 'marine 4 'reaper 1)
                    #:known-bldgs (hasheq 'orbital-command 2 'barracks 1 'factory 1)))
  (define st-z-early-macro (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-z-early-macro #t)
  (define out-z-early-macro
    (step-macro-engine!
     st-z-early-macro
     (mk-step-input #:frame 6048 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 420 #:gas 120 #:supply-used 48 #:supply-cap 66
                    #:larva-count 5 #:mineral-harvesters 29 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1 'extractor 1)
                    #:open-slots (hasheq 'larva 5 'hatchery 3 'worker 32)
                    #:units (hasheq 'drone 32 'queen 4 'zergling 8 'overlord 7)
                    #:researched-upgrades '(metabolic-boost)
                    #:owm owm-zvt-passive-4m30)))
  (check-true (orders-have-sym? (macro-step-output-orders out-z-early-macro) 'drone)
              "w50-p0-1a: Unpressured Zerg <5:30 with 4 Queens + 8 Lings routes open Larvae into Drones")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-z-early-macro) 'roach)
                   (orders-have-sym? (macro-step-output-orders out-z-early-macro) 'zergling))
               "w50-p0-1b: Unpressured Zerg <5:30 with safety floor covered does NOT larva-flush excess Roaches/Lings")

  ;; 5b: Active rush threat at 4:30 immediately breaks out of early-macro Drone mode to produce defenders!
  (define fp-zvt-rush-4m30
    (build-frame-perception
     6048
     (list (mk-fp-unit 1 'drone 32.0 32.0) (mk-fp-unit 2 'queen 48.0 32.0))
     (list (mk-fp-unit 10 'hatchery 32.0 32.0) (mk-fp-unit 11 'hatchery 52.0 32.0))
     (list (mk-fp-unit 901 'hellion 68.0 32.0) (mk-fp-unit 902 'hellion 69.0 33.0)
           (mk-fp-unit 903 'hellion 70.0 32.0) (mk-fp-unit 904 'marine 68.0 34.0)
           (mk-fp-unit 905 'marine 69.0 34.0) (mk-fp-unit 906 'marine 70.0 34.0))
     '() #:race 'Zerg #:minerals 420 #:vespene 120 #:supply-used 48 #:supply-cap 66))
  (define owm-zvt-rush-4m30
    (mk-owm-summary #:frame 6048 #:enemy-race 'Terran #:confirmed-bases 1 #:stopped-expanding? #t
                    #:believed-army-sup 24 #:believed-army-val 1300 #:imminent-sup 20
                    #:known-units (hasheq 'marine 14 'hellion 5)
                    #:known-bldgs (hasheq 'orbital-command 1 'barracks 3 'factory 1)))
  (define st-z-early-rush (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-z-early-rush #t)
  (define out-z-early-rush
    (step-macro-engine!
     st-z-early-rush
     (mk-step-input #:frame 6048 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 420 #:gas 120 #:supply-used 48 #:supply-cap 66
                    #:larva-count 5 #:mineral-harvesters 29 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 1)
                    #:open-slots (hasheq 'larva 5 'hatchery 2 'worker 32)
                    #:units (hasheq 'drone 32 'queen 3 'zergling 6 'overlord 7)
                    #:researched-upgrades '(metabolic-boost)
                    #:perception fp-zvt-rush-4m30
                    #:owm owm-zvt-rush-4m30)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-z-early-rush) 'roach)
                  (orders-have-sym? (macro-step-output-orders out-z-early-rush) 'zergling))
              "w50-p0-1c: Active rush at 4:30 immediately overrides early-macro Drone phase and produces defenders"))

;; =============================================================================
;; Wave 51 Lane 2: Universal +1 Weapons-First Midgame Cadence (P/Z/T),
;; Baneling Decay vs Siege Tanks, Robo Obs/WP Waste Cap, PvP Battery Cap,
;; and Zero Residual sav=ghost Leak
;; =============================================================================
(let ()
  ;; (w51-p0-1) +1 Weapons/Attack ALWAYS scores strictly higher than +1 Armor across P/Z/T,
  ;; and starts on schedule at 4:45 (6384f) on 2 bases (>= 34 workers)!
  (define owm-w51-pvp-2b
    (mk-owm-summary #:frame 6384 #:enemy-race 'Zerg #:confirmed-bases 2
                    #:believed-army-sup 18 #:believed-army-val 1050
                    #:known-units (hasheq 'roach 6 'zergling 12)
                    #:known-bldgs (hasheq 'hatchery 2 'roach-warren 1)))
  (define inp-w51-p-upg
    (mk-step-input #:frame 6384 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 420 #:gas 280 #:supply-used 60 #:supply-cap 86
                   #:mineral-harvesters 28 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 6 'gateway 4 'warp-gate 4
                                         'cybernetics-core 1 'robotics-facility 1 'forge 1 'assimilator 3)
                   #:total-bldgs (hasheq 'nexus 3 'pylon 6 'gateway 4 'warp-gate 4
                                         'cybernetics-core 1 'robotics-facility 1 'twilight-council 1 'forge 1 'assimilator 3)
                   #:open-slots (hasheq 'warp-gate 2 'robotics-facility 1 'forge 1 'worker 36)
                   #:units (hasheq 'probe 36 'stalker 6 'zealot 4 'immortal 1)
                   #:researched-upgrades '(warp-gate-research)
                   #:owm owm-w51-pvp-2b))
  (define p-upg-scores (score-candidate-upgrades inp-w51-p-upg (hasheq 'stalker 0.40 'zealot 0.35 'immortal 0.25)))
  (check-true (> (hash-ref p-upg-scores 'protoss-ground-weapons-1 -1000.0)
                 (hash-ref p-upg-scores 'protoss-ground-armor-1 -1000.0))
              "w51-p0-1a1: Protoss +1 Ground Weapons strictly outscores +1 Ground Armor when both unresearched")
  (define st-w51-p-upg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w51-p-upg #t)
  (define out-w51-p-upg (step-macro-engine! st-w51-p-upg inp-w51-p-upg))
  (check-true (orders-have-sym? (macro-step-output-orders out-w51-p-upg) 'protoss-ground-weapons-1)
              "w51-p0-1b1: 2-base Protoss at 4:45 (36w, ready Forge) starts +1 Ground Weapons on schedule")
  (check-false (orders-have-sym? (macro-step-output-orders out-w51-p-upg) 'protoss-ground-armor-1)
               "w51-p0-1b1b: 2-base Protoss starts +1 Ground Weapons BEFORE +1 Ground Armor")

  ;; Terran TvP (the exact #5185645/#5186376 matchup where Armor beat Weapons!)
  (define owm-w51-tvp-2b
    (mk-owm-summary #:frame 6384 #:enemy-race 'Protoss #:confirmed-bases 2
                    #:believed-army-sup 18 #:believed-army-val 1200
                    #:known-units (hasheq 'stalker 6 'zealot 3)
                    #:known-bldgs (hasheq 'nexus 2 'gateway 3 'robotics-facility 1)))
  (define inp-w51-t-upg
    (mk-step-input #:frame 6384 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 280 #:gas 180 #:supply-used 62 #:supply-cap 86
                   #:mineral-harvesters 28 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 7 'barracks 3
                                         'barracks-reactor 2 'barracks-techlab 1
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                         'engineering-bay 1 'armory 1 'refinery 3)
                   #:total-bldgs (hasheq 'orbital-command 2 'command-center 1 'supply-depot 7 'barracks 3
                                         'barracks-reactor 2 'barracks-techlab 1
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                         'engineering-bay 1 'armory 1 'refinery 3)
                   #:open-slots (hasheq 'barracks-reactor 2 'barracks-techlab 1 'factory-techlab 1
                                        'starport-reactor 2 'engineering-bay 1 'armory 1 'worker 36)
                   #:units (hasheq 'scv 36 'marine 12 'marauder 4 'siege-tank 1 'medivac 1)
                   #:researched-upgrades '(stimpack combat-shield)
                   #:owm owm-w51-tvp-2b))
  (define t-upg-scores
    (score-candidate-upgrades inp-w51-t-upg (hasheq 'marine 0.40 'marauder 0.25 'siege-tank 0.20 'medivac 0.15)))
  (check-true (> (hash-ref t-upg-scores 'terran-infantry-weapons-1 -1000.0)
                 (hash-ref t-upg-scores 'terran-infantry-armor-1 -1000.0))
              "w51-p0-1a2: Terran TvP +1 Infantry Weapons strictly outscores +1 Infantry Armor")
  (check-true (> (hash-ref t-upg-scores 'terran-vehicle-weapons-1 -1000.0)
                 (hash-ref t-upg-scores 'terran-vehicle-and-ship-plating-1 -1000.0))
              "w51-p0-1a3: Terran +1 Vehicle Weapons strictly outscores +1 Vehicle & Ship Plating when Tanks active")
  (define st-w51-t-upg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w51-t-upg #t)
  (define out-w51-t-upg (step-macro-engine! st-w51-t-upg inp-w51-t-upg))
  (check-true (orders-have-sym? (macro-step-output-orders out-w51-t-upg) 'terran-infantry-weapons-1)
              "w51-p0-1b2: 2-base Terran TvP at 4:45 (36w, ready EBay) starts +1 Infantry Weapons on schedule")
  (check-false (orders-have-sym? (macro-step-output-orders out-w51-t-upg) 'terran-infantry-armor-1)
               "w51-p0-1b2b: 2-base Terran TvP starts +1 Infantry Weapons BEFORE +1 Infantry Armor")

  ;; Zerg ZvT mixed ground army at 4:45 (36 Drones, ready Evo)
  (define owm-w51-zvt-2b
    (mk-owm-summary #:frame 6384 #:enemy-race 'Terran #:confirmed-bases 2
                    #:believed-army-sup 16 #:believed-army-val 950
                    #:known-units (hasheq 'marine 12 'hellion 2)
                    #:known-bldgs (hasheq 'orbital-command 2 'barracks 2 'factory 1)))
  (define inp-w51-z-upg
    (mk-step-input #:frame 6384 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 300 #:gas 180 #:supply-used 62 #:supply-cap 86
                   #:larva-count 4 #:mineral-harvesters 28 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1
                                         'evolution-chamber 1 'extractor 3)
                   #:total-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'roach-warren 1
                                         'baneling-nest 1 'evolution-chamber 1 'extractor 3)
                   #:open-slots (hasheq 'larva 4 'hatchery 2 'evolution-chamber 1 'worker 36)
                   #:units (hasheq 'drone 36 'queen 3 'roach 6 'zergling 10 'overlord 8)
                   #:researched-upgrades '(metabolic-boost)
                   #:owm owm-w51-zvt-2b))
  (define z-upg-scores
    (score-candidate-upgrades inp-w51-z-upg (hasheq 'roach 0.45 'ravager 0.15 'zergling 0.25 'baneling 0.15)))
  (check-true (> (hash-ref z-upg-scores 'zerg-missile-weapons-1 -1000.0)
                 (hash-ref z-upg-scores 'zerg-ground-armor-1 -1000.0))
              "w51-p0-1a4: Zerg primary +1 Missile Weapons strictly outscores +1 Ground Armor even on mixed army")
  (define st-w51-z-upg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w51-z-upg #t)
  (define out-w51-z-upg (step-macro-engine! st-w51-z-upg inp-w51-z-upg))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w51-z-upg) 'zerg-missile-weapons-1)
                  (orders-have-sym? (macro-step-output-orders out-w51-z-upg) 'zerg-melee-weapons-1))
              "w51-p0-1b3: 2-base Zerg at 4:45 (36w, ready Evo) starts primary +1 Attack on schedule")
  (check-false (orders-have-sym? (macro-step-output-orders out-w51-z-upg) 'zerg-ground-armor-1)
               "w51-p0-1b3b: 2-base Zerg starts +1 Attack BEFORE +1 Ground Armor")

  ;; On-schedule 4:45 upgrade-bay promotion (0 Forge / 0 EBay / 0 Evo)
  (define st-w51-p-bay (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w51-p-bay #t)
  (define out-w51-p-bay
    (step-macro-engine!
     st-w51-p-bay
     (mk-step-input #:frame 6384 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 280 #:gas 140 #:supply-used 58 #:supply-cap 86
                    #:mineral-harvesters 28 #:gas-harvesters 8
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 6 'gateway 4 'warp-gate 4
                                          'cybernetics-core 1 'robotics-facility 1 'assimilator 3)
                    #:open-slots (hasheq 'warp-gate 2 'robotics-facility 1 'worker 36)
                    #:units (hasheq 'probe 36 'stalker 6 'zealot 4 'immortal 1)
                    #:researched-upgrades '(warp-gate-research)
                    #:owm owm-w51-pvp-2b)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w51-p-bay) 'forge)
                  (reservations-have-sym? (macro-step-output-reservations out-w51-p-bay) 'forge))
              "w51-p0-1c1: 2-base Protoss at 4:45 (36w) promotes Forge on schedule")

  (define st-w51-z-bay (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w51-z-bay #t)
  (define out-w51-z-bay
    (step-macro-engine!
     st-w51-z-bay
     (mk-step-input #:frame 6384 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 280 #:gas 120 #:supply-used 60 #:supply-cap 86
                    #:larva-count 4 #:mineral-harvesters 28 #:gas-harvesters 8
                    #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
                    #:open-slots (hasheq 'larva 4 'hatchery 2 'worker 36)
                    #:units (hasheq 'drone 36 'queen 3 'roach 4 'zergling 10 'overlord 8)
                    #:researched-upgrades '(metabolic-boost)
                    #:owm owm-w51-zvt-2b)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w51-z-bay) 'evolution-chamber)
                  (reservations-have-sym? (macro-step-output-reservations out-w51-z-bay) 'evolution-chamber))
              "w51-p0-1c2: 2-base Zerg at 4:45 (36w) promotes EvolutionChamber on schedule")

  ;; (w51-p0-2) Zerg Baneling smooth decay vs >= 6 Sieged Tanks (#5185904)
  (define inp-w51-z-tanks
    (mk-step-input #:frame 14500 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 520 #:gas 360 #:supply-used 118 #:supply-cap 160
                   #:larva-count 8 #:mineral-harvesters 44 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'hatchery 4 'lair 1 'spawning-pool 1 'baneling-nest 1
                                         'roach-warren 1 'hydralisk-den 1 'evolution-chamber 2 'extractor 6)
                   #:open-slots (hasheq 'larva 8 'hatchery 4 'zergling 18 'roach 6 'worker 58)
                   #:units (hasheq 'drone 58 'queen 4 'zergling 18 'baneling 6 'roach 6 'ravager 2 'hydralisk 6 'overlord 18)
                   #:researched-upgrades '(metabolic-boost centrifical-hooks zerg-missile-weapons-1 zerg-ground-armor-1)))
  (define ed-bio-0tanks (hasheq 'marine 24.0 'marauder 4.0 'medivac 2.0))
  (define ed-bio-8tanks (hasheq 'marine 24.0 'siege-tank-sieged 8.0 'medivac 2.0))
  (define sc-z-0t (score-candidate-combat-units inp-w51-z-tanks ed-bio-0tanks))
  (define sc-z-8t (score-candidate-combat-units inp-w51-z-tanks ed-bio-8tanks))
  (check-true (< (hash-ref sc-z-8t 'baneling 0.0) (* 0.35 (hash-ref sc-z-0t 'baneling 0.001)))
              "w51-p0-2a1: Baneling marginal utility decays <0.35x vs 8 Sieged Tanks compared to Tank-free Bio")
  (define st-w51-z-8t (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w51-z-8t #t)
  (define out-w51-z-8t
    (step-macro-engine!
     st-w51-z-8t
     (mk-step-input #:frame 14500 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 520 #:gas 360 #:supply-used 118 #:supply-cap 160
                    #:larva-count 8 #:mineral-harvesters 44 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'hatchery 4 'lair 1 'spawning-pool 1 'baneling-nest 1
                                          'roach-warren 1 'hydralisk-den 1 'evolution-chamber 2 'extractor 6)
                    #:open-slots (hasheq 'larva 8 'hatchery 4 'zergling 18 'roach 6 'worker 58)
                    #:units (hasheq 'drone 58 'queen 4 'zergling 18 'baneling 6 'roach 6 'ravager 2 'hydralisk 6 'overlord 18)
                    #:researched-upgrades '(metabolic-boost centrifical-hooks zerg-missile-weapons-1 zerg-ground-armor-1)
                    #:owm (mk-owm-summary #:frame 14500 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:believed-army-sup 64 #:believed-army-val 4200
                                          #:known-units (hasheq 'marine 24 'siege-tank-sieged 8 'medivac 2)
                                          #:known-bldgs (hasheq 'orbital-command 3 'barracks 5 'factory 2 'starport 1)))))
  (check-true (<= (hash-ref (macro-step-output-comp-mix out-w51-z-8t) 'baneling 0.0) 0.06)
              "w51-p0-2a2: Counter-comp mix decays Baneling share <= 0.06 vs 8 Sieged Tanks")
  (check-false (orders-have-sym? (macro-step-output-orders out-w51-z-8t) 'baneling)
               "w51-p0-2b: Against 8 Sieged Tanks with 6 existing Banelings, Step 6 morphs 0 additional Banelings")

  ;; (w51-p1-3) Robo non-combat waste cap: no 2nd Warp Prism & Observer Robo opp-cost damping (#5186972)
  (define owm-w51-pvp-robo
    (mk-owm-summary #:frame 15000 #:enemy-race 'Protoss #:confirmed-bases 4
                    #:believed-army-sup 72 #:believed-army-val 4800
                    #:known-units (hasheq 'stalker 18 'immortal 5 'colossus 2 'zealot 8)
                    #:known-bldgs (hasheq 'nexus 4 'gateway 8 'robotics-facility 2 'robotics-bay 1)))
  (define st-w51-wp1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w51-wp1 #t)
  (define out-w51-wp1
    (step-macro-engine!
     st-w51-wp1
     (mk-step-input #:frame 15000 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 680 #:gas 40 #:supply-used 130 #:supply-cap 170
                    #:mineral-harvesters 46 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'nexus 4 'pylon 14 'warp-gate 8 'gateway 8
                                          'cybernetics-core 1 'robotics-facility 2 'robotics-bay 1
                                          'twilight-council 1 'forge 1 'assimilator 6)
                    #:open-slots (hasheq 'warp-gate 0 'robotics-facility 2 'worker 60)
                    #:units (hasheq 'probe 60 'stalker 14 'zealot 8 'immortal 3 'colossus 2 'observer 2 'warp-prism 1)
                    #:researched-upgrades '(warp-gate-research blink charge extended-thermal-lance
                                            protoss-ground-weapons-1 protoss-ground-armor-1)
                    #:owm owm-w51-pvp-robo)))
  (check-false (orders-have-sym? (macro-step-output-orders out-w51-wp1) 'warp-prism)
               "w51-p1-3a: With 1 live Warp Prism, solver NEVER queues a 2nd Warp Prism")
  (check-false (orders-have-sym? (macro-step-output-orders out-w51-wp1) 'observer)
               "w51-p1-3b: With 2 live Observers & 0 enemy cloak threats, solver queues 0 excess Observers")

  (define inp-w51-obs-def
    (mk-step-input #:frame 15000 #:race 'Protoss #:enemy-race 'Protoss
                   #:minerals 420 #:gas 260 #:supply-used 112 #:supply-cap 160
                   #:mineral-harvesters 42 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'warp-gate 6 'gateway 6
                                         'cybernetics-core 1 'robotics-facility 1 'robotics-bay 1
                                         'forge 1 'assimilator 6)
                   #:open-slots (hasheq 'robotics-facility 1 'worker 56)
                   #:units (hasheq 'probe 56 'stalker 12 'zealot 8 'immortal 1 'colossus 0 'observer 2)
                   #:produced-units (hasheq 'observer 6)
                   #:owm owm-w51-pvp-robo))
  (check-true (< (compute-marginal-detector-net-value
                  inp-w51-obs-def
                  #:n-det 2 #:cloak-risk 0.0
                  #:comp-mix (hasheq 'immortal 0.30 'colossus 0.25 'stalker 0.25 'zealot 0.20)
                  #:enemy-dist (hasheq 'stalker 18.0 'immortal 5.0 'colossus 2.0))
                 0.0)
              "w51-p1-3c1: Observer NetValue is strictly negative at 2 Observers with 0 cloak threats & Robo combat deficit")
  (check-true (< (compute-marginal-detector-net-value
                  inp-w51-obs-def
                  #:n-det 2 #:cloak-risk 0.55
                  #:comp-mix (hasheq 'immortal 0.30 'colossus 0.25 'stalker 0.25 'zealot 0.20)
                  #:enemy-dist (hasheq 'stalker 18.0 'immortal 5.0 'colossus 2.0))
                 0.0)
              "w51-p1-3c2: Observer NetValue is strictly negative at 2 Observers & 4 lost when Robo has high Immortal/Colossus deficit")
  (check-true (> (compute-marginal-detector-net-value
                  (mk-step-input #:frame 10000 #:race 'Protoss #:enemy-race 'Protoss
                                 #:minerals 350 #:gas 200 #:supply-used 84 #:supply-cap 110
                                 #:mineral-harvesters 34 #:gas-harvesters 10
                                 #:ready-bldgs (hasheq 'nexus 2 'pylon 8 'warp-gate 4 'gateway 4
                                                       'cybernetics-core 1 'robotics-facility 1 'assimilator 4)
                                 #:units (hasheq 'probe 44 'stalker 10 'immortal 2 'observer 0)
                                 #:owm owm-w51-pvp-robo)
                  #:n-det 0 #:cloak-risk 0.0
                  #:comp-mix (hasheq 'immortal 0.30 'stalker 0.45 'zealot 0.25)
                  #:enemy-dist (hasheq 'stalker 12.0 'immortal 2.0))
                 0.0)
              "w51-p1-3c3: 1st Observer (0 live) still retains positive marginal NetValue for detection/recon")

  ;; (w51-p1-4) PvP Shield Battery / Photon Cannon per-base density cap on 3 Gateways (#5186456)
  (define st-w51-batt (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w51-batt #t)
  (define out-w51-batt
    (step-macro-engine!
     st-w51-batt
     (mk-step-input #:frame 10500 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 420 #:gas 120 #:supply-used 76 #:supply-cap 102
                    #:mineral-harvesters 32 #:gas-harvesters 8
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 9 'gateway 3 'warp-gate 3
                                          'cybernetics-core 1 'robotics-facility 1 'stargate 1
                                          'shield-battery 4 'assimilator 4)
                    #:open-slots (hasheq 'warp-gate 2 'robotics-facility 1 'worker 40)
                    #:units (hasheq 'probe 40 'stalker 8 'immortal 2 'sentry 2)
                    #:researched-upgrades '(warp-gate-research)
                    #:owm (mk-owm-summary #:frame 10500 #:enemy-race 'Protoss #:confirmed-bases 2 #:req-aa? #t
                                          #:believed-army-sup 42 #:believed-army-val 3400
                                          #:known-units (hasheq 'stalker 10 'immortal 4 'void-ray 4)
                                          #:known-bldgs (hasheq 'nexus 2 'gateway 3 'robotics-facility 1 'stargate 1)))))
  (check-false (orders-have-sym? (macro-step-output-orders out-w51-batt) 'shield-battery)
               "w51-p1-4a: 3-base Protoss on only 3 Gateways with 4 Batteries orders 0 additional Shield Batteries")
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w51-batt) 'shield-battery)
               "w51-p1-4b: 3-base Protoss on only 3 Gateways with 4 Batteries NEVER locks sav=shield-battery")

  ;; (w51-p1-5) Close residual 54-tick sav=ghost leak strictly to 0 (#5185645/#5186376/#5185876)
  (define owm-w51-tvp-ht
    (mk-owm-summary #:frame 17500 #:enemy-race 'Protoss #:confirmed-bases 4
                    #:believed-army-sup 82 #:believed-army-val 5600
                    #:known-units (hasheq 'high-templar 4 'archon 3 'stalker 14 'zealot 12 'immortal 3)
                    #:known-bldgs (hasheq 'nexus 4 'gateway 8 'templar-archive 1 'robotics-facility 1)))
  ;; 5a: < 125G gas (95G) with < 500M minerals (320M) previously leaked sav=ghost 54x!
  (define st-w51-gh-gas (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w51-gh-gas #t)
  (define out-w51-gh-gas
    (step-macro-engine!
     st-w51-gh-gas
     (mk-step-input #:frame 17500 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 320 #:gas 95 #:supply-used 132 #:supply-cap 180
                    #:mineral-harvesters 44 #:gas-harvesters 15
                    #:ready-bldgs (hasheq 'orbital-command 4 'barracks 6 'barracks-reactor 4 'barracks-techlab 2
                                          'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                          'ghost-academy 1 'engineering-bay 2 'armory 1 'refinery 8)
                    #:open-slots (hasheq 'barracks-reactor 6 'barracks-techlab 2 'factory-techlab 1
                                         'starport-reactor 2 'worker 59)
                    #:units (hasheq 'scv 59 'marine 24 'marauder 10 'siege-tank 4 'medivac 4 'ghost 0)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells
                                            terran-infantry-weapons-1 terran-infantry-armor-1
                                            terran-infantry-weapons-2 terran-infantry-armor-2)
                    #:owm owm-w51-tvp-ht)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w51-gh-gas) 'ghost)
               "w51-p1-5a: Gas < 125G (95G, 320M) NEVER locks sav=ghost escrow even with ready GhostAcademy & HT/Archons")

  ;; 5b: Enemy HV caster/psionic threat supply < 10.0 (1 Archon = 4.0) with >= 125G gas (160G) & low minerals (90M)
  (define owm-w51-tvp-low-hv
    (mk-owm-summary #:frame 17500 #:enemy-race 'Protoss #:confirmed-bases 3
                    #:believed-army-sup 60 #:believed-army-val 4000
                    #:known-units (hasheq 'archon 1 'stalker 14 'zealot 12 'immortal 3)
                    #:known-bldgs (hasheq 'nexus 3 'gateway 6 'robotics-facility 1)))
  (define st-w51-gh-lowhv (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w51-gh-lowhv #t)
  (define out-w51-gh-lowhv
    (step-macro-engine!
     st-w51-gh-lowhv
     (mk-step-input #:frame 17500 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 90 #:gas 160 #:supply-used 124 #:supply-cap 180
                    #:mineral-harvesters 44 #:gas-harvesters 15
                    #:ready-bldgs (hasheq 'orbital-command 4 'barracks 6 'barracks-reactor 4 'barracks-techlab 2
                                          'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2
                                          'ghost-academy 1 'engineering-bay 2 'armory 1 'refinery 8)
                    #:open-slots (hasheq 'barracks-reactor 6 'barracks-techlab 2 'factory-techlab 1
                                         'starport-reactor 2 'worker 59)
                    #:units (hasheq 'scv 59 'marine 24 'marauder 10 'siege-tank 4 'medivac 4 'ghost 0)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells
                                            terran-infantry-weapons-1 terran-infantry-armor-1
                                            terran-infantry-weapons-2 terran-infantry-armor-2)
                    #:owm owm-w51-tvp-low-hv)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w51-gh-lowhv) 'ghost)
               "w51-p1-5b: Enemy HV caster/Armored-psionic supply < 10.0 (4.0) NEVER locks sav=ghost even with >= 125G"))

;; =============================================================================
;; Wave 52 Regression Suite: W52-P0-1 (Protoss Anti-Turtle BC Trap, sav=battlecruiser
;; Lock & Medivac Floor) + W52-P1-5 (Corruptor/Viper Low-Gas & Ground-Deficit Locks)
;; =============================================================================
(let ()
  ;; (w52-p0-1a) Terran vs Protoss Cannon+Stalker+HT wall (#5186383 CryptBotRevival):
  ;; Steeply decays Battlecruiser, breaks wall with SiegeTank+Liberator+Bio+Medivac+Ghost,
  ;; and produces 0 battlecruiser orders & 0 sav=battlecruiser escrow!
  (define ed-w52-protoss-wall
    (hasheq 'photon-cannon 8.0 'shield-battery 4.0 'high-templar 4.0
            'stalker 10.0 'immortal 4.0 'zealot 8.0))
  (define ed-w52-terran-wall
    (hasheq 'bunker 8.0 'planetary-fortress 2.0 'siege-tank-sieged 8.0 'marine 12.0))
  (define in-w52-tvp-score
    (mk-step-input #:frame 19000 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 650 #:gas 450 #:supply-used 140 #:supply-cap 200
                   #:mineral-harvesters 46 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'orbital-command 4 'barracks 8 'barracks-reactor 5 'barracks-techlab 3
                                         'factory 2 'factory-techlab 2 'starport 2 'starport-techlab 1 'starport-reactor 1
                                         'ghost-academy 1 'fusion-core 1 'engineering-bay 2 'armory 1 'refinery 8)
                   #:units (hasheq 'scv 62 'marine 30 'marauder 10 'siege-tank 4 'medivac 3 'ghost 2)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells weapon-refit)))
  (define in-w52-tvt-score
    (struct-copy macro-step-input in-w52-tvp-score [enemy-race 'Terran]))
  (define sc-w52-tvp-wall (score-candidate-combat-units in-w52-tvp-score ed-w52-protoss-wall))
  (define sc-w52-tvt-wall (score-candidate-combat-units in-w52-tvt-score ed-w52-terran-wall))
  (check-true (< (hash-ref sc-w52-tvp-wall 'battlecruiser 0.0)
                 (* 0.25 (hash-ref sc-w52-tvt-wall 'battlecruiser 0.001)))
              "w52-p0-1a1: Protoss Cannon+HT+Stalker wall steeply decays Battlecruiser score (< 0.25x vs TvT wall)")
  (check-true (and (> (hash-ref sc-w52-tvp-wall 'siege-tank 0.0) (hash-ref sc-w52-tvp-wall 'battlecruiser 0.0))
                   (> (hash-ref sc-w52-tvp-wall 'liberator 0.0) (hash-ref sc-w52-tvp-wall 'battlecruiser 0.0)))
              "w52-p0-1a2: SiegeTank & Liberator decisively outscore Battlecruiser vs Protoss Cannon+HT+Stalker wall")

  (define owm-w52-crypt
    (mk-owm-summary #:frame 19000 #:enemy-race 'Protoss #:confirmed-bases 4
                    #:siege-turtle-cnt 12 #:believed-army-sup 86 #:believed-army-val 5800
                    #:known-units (hasheq 'stalker 10 'high-templar 4 'immortal 4 'zealot 8 'colossus 2)
                    #:known-bldgs (hasheq 'nexus 4 'photon-cannon 8 'shield-battery 4 'templar-archive 1)))
  (define st-w52-tvp (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w52-tvp #t)
  (define out-w52-tvp
    (step-macro-engine!
     st-w52-tvp
     (mk-step-input #:frame 19000 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 900 #:gas 620 #:supply-used 142 #:supply-cap 200
                    #:mineral-harvesters 50 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'orbital-command 6 'supply-depot 22 'barracks 8 'barracks-reactor 5 'barracks-techlab 3
                                          'factory 3 'factory-techlab 3 'starport 2 'starport-techlab 1 'starport-reactor 1
                                          'ghost-academy 1 'fusion-core 1 'engineering-bay 2 'armory 2 'refinery 8)
                    #:open-slots (hasheq 'barracks-reactor 8 'barracks-techlab 2 'factory-techlab 3
                                         'starport-reactor 2 'starport-techlab 1 'worker 68)
                    #:units (hasheq 'scv 68 'marine 32 'marauder 8 'siege-tank 3 'medivac 3 'ghost 1) ; 48 Bio sup, only 3 Medivacs
                    #:researched-upgrades '(stimpack combat-shield concussive-shells personal-cloaking
                                            terran-infantry-weapons-1 terran-infantry-armor-1
                                            terran-infantry-weapons-2 terran-infantry-armor-2
                                            terran-infantry-weapons-3 terran-infantry-armor-3
                                            terran-vehicle-weapons-1 terran-vehicle-weapons-2 terran-vehicle-weapons-3
                                            terran-ship-weapons-1 terran-ship-weapons-2 terran-ship-weapons-3
                                            terran-vehicle-and-ship-plating-1 terran-vehicle-and-ship-plating-2 terran-vehicle-and-ship-plating-3)
                    #:owm owm-w52-crypt)))
  (define mix-w52-tvp (macro-step-output-comp-mix out-w52-tvp))
  (define ords-w52-tvp (macro-step-output-orders out-w52-tvp))
  (define resv-w52-tvp (macro-step-output-reservations out-w52-tvp))
  (check-equal? (hash-ref mix-w52-tvp 'battlecruiser 0.0) 0.0
                "w52-p0-1a3: Terran vs Protoss Cannon+HT+Stalker wall keeps battlecruiser comp-mix at 0.0")
  (check-true (and (>= (hash-ref mix-w52-tvp 'siege-tank 0.0) 0.12)
                   (>= (hash-ref mix-w52-tvp 'liberator 0.0) 0.12))
              "w52-p0-1a4: Terran vs Protoss Cannon+HT+Stalker wall pins SiegeTank >= 0.12 & Liberator >= 0.12")
  (check-false (or (orders-have-sym? ords-w52-tvp 'battlecruiser)
                   (reservations-have-sym? resv-w52-tvp 'battlecruiser))
               "w52-p0-1a5: Zero battlecruiser orders and zero sav=battlecruiser deadlock vs Protoss wall")
  (check-true (orders-have-sym? ords-w52-tvp 'medivac)
              "w52-p0-1a6: 48 Bio supply with only 3 Medivacs actively trains Medivac without BC/Viking gas starvation")
  (check-true (or (orders-have-sym? ords-w52-tvp 'siege-tank)
                  (orders-have-sym? ords-w52-tvp 'liberator)
                  (orders-have-sym? ords-w52-tvp 'marauder)
                  (orders-have-sym? ords-w52-tvp 'ghost))
              "w52-p0-1a7: Trains SiegeTank/Liberator/Bio/Ghost instead of locking behind sav=battlecruiser")

  ;; (w52-p0-1b) TvT anti-turtle sav=battlecruiser gas-threshold gate (< 225G never locks!)
  (define owm-w52-tvt-turtle
    (mk-owm-summary #:frame 22000 #:enemy-race 'Terran #:confirmed-bases 3
                    #:siege-turtle-cnt 10 #:believed-army-sup 66 #:believed-army-val 4800
                    #:known-units (hasheq 'siege-tank-sieged 10 'viking-fighter 6 'marine 12)
                    #:known-bldgs (hasheq 'orbital-command 2 'planetary-fortress 2 'bunker 6 'missile-turret 6)))
  (define st-w52-bc-lowg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w52-bc-lowg #t)
  (define out-w52-bc-lowg
    (step-macro-engine!
     st-w52-bc-lowg
     (mk-step-input #:frame 22000 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 600 #:gas 140 #:supply-used 130 #:supply-cap 200
                    #:mineral-harvesters 46 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'orbital-command 4 'supply-depot 20 'barracks 4 'barracks-reactor 4
                                          'factory 2 'factory-techlab 2 'starport 3 'starport-techlab 2 'starport-reactor 1
                                          'fusion-core 1 'armory 2 'engineering-bay 2 'refinery 8)
                    #:open-slots (hasheq 'starport-techlab 2 'starport-reactor 2 'factory-techlab 2 'barracks-reactor 6 'worker 62)
                    #:units (hasheq 'scv 62 'marine 16 'siege-tank 6 'viking-fighter 8 'medivac 2 'liberator 2)
                    #:researched-upgrades '(stimpack combat-shield weapon-refit)
                    #:owm owm-w52-tvt-turtle)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w52-bc-lowg) 'battlecruiser)
               "w52-p0-1b: TvT anti-turtle at 140G (< 225G) NEVER locks sav=battlecruiser gas-starve escrow")

  ;; (w52-p1-5a) Zerg facing 5 Void Rays + superior ground army (< 0.70x ground, < 0.35 air share)
  ;; with low gas (< 60G) (#5186386 PrismBot): ZERO sav=corruptor/sav=viper, spends freely on ground!
  (define z-w52-rdy
    (hasheq 'hatchery 5 'hive 1 'spawning-pool 1 'baneling-nest 1 'roach-warren 1 'hydralisk-den 1
            'lurker-den 1 'ultralisk-cavern 1 'spire 1 'infestation-pit 1 'evolution-chamber 2
            'spore-crawler 6 'extractor 8))
  (define z-w52-upgs
    '(metabolic-boost centrifical-hooks glial-reconstitution grooved-spines muscular-augments
      adaptive-talons seismic-spines chitinous-plating anabolic-synthesis zergling-attackspeed
      zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-missile-weapons-3
      zerg-ground-armor-1 zerg-ground-armor-2 zerg-ground-armor-3
      zerg-flyer-weapons-1 zerg-flyer-weapons-2 zerg-flyer-weapons-3
      zerg-flyer-armor-1 zerg-flyer-armor-2 zerg-flyer-armor-3))
  (define owm-w52-5vr-gnd
    (mk-owm-summary #:frame 14800 #:enemy-race 'Protoss #:confirmed-bases 4 #:req-aa? #t
                    #:believed-army-sup 102 #:believed-army-val 6700
                    #:known-units (hasheq 'void-ray 5 'stalker 16 'immortal 5 'zealot 10) ; air=2000 (29.9% < 35%), gnd=4700
                    #:known-bldgs (hasheq 'nexus 4 'stargate 2 'robotics-facility 2 'gateway 8)))
  (define st-w52-z5vr (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w52-z5vr #t)
  (define out-w52-z5vr
    (step-macro-engine!
     st-w52-z5vr
     (mk-step-input #:frame 14800 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 520 #:gas 45 #:supply-used 116 #:supply-cap 180
                    #:larva-count 8 #:mineral-harvesters 54 #:gas-harvesters 18
                    #:ready-bldgs z-w52-rdy
                    #:open-slots (hasheq 'larva 8 'hatchery 5 'worker 72)
                    #:units (hasheq 'drone 72 'queen 6 'overlord 20 'overseer 2
                                    'roach 6 'hydralisk 6 'zergling 8) ; ~1875 gnd (< 0.70 * 4700 = 3290)
                    #:researched-upgrades z-w52-upgs
                    #:owm owm-w52-5vr-gnd)))
  (define ords-w52-z5vr (macro-step-output-orders out-w52-z5vr))
  (define resv-w52-z5vr (macro-step-output-reservations out-w52-z5vr))
  (check-false (reservations-have-sym? resv-w52-z5vr 'corruptor)
               "w52-p1-5a1: Zerg vs 5 VoidRays + superior ground (< 0.70x) at 45G NEVER locks sav=corruptor")
  (check-false (reservations-have-sym? resv-w52-z5vr 'viper)
               "w52-p1-5a2: Zerg vs 5 VoidRays + superior ground (< 0.70x) at 45G NEVER locks sav=viper")
  (check-true (or (orders-have-sym? ords-w52-z5vr 'hydralisk)
                  (orders-have-sym? ords-w52-z5vr 'roach)
                  (orders-have-sym? ords-w52-z5vr 'ravager)
                  (orders-have-sym? ords-w52-z5vr 'zergling))
              "w52-p1-5a3: Zerg spends freely on open Larvae (Hydralisk/Roach/Ravager/Zergling) instead of freezing")

  ;; Same 5-VR + superior-ground scenario at 85G: still < 0.70x ground & < 35% air -> trains ground core, 0 sav=corruptor!
  (define st-w52-z5vr-85g (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w52-z5vr-85g #t)
  (define out-w52-z5vr-85g
    (step-macro-engine!
     st-w52-z5vr-85g
     (mk-step-input #:frame 14800 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 480 #:gas 85 #:supply-used 116 #:supply-cap 180
                    #:larva-count 8 #:mineral-harvesters 54 #:gas-harvesters 18
                    #:ready-bldgs z-w52-rdy
                    #:open-slots (hasheq 'larva 8 'hatchery 5 'worker 72)
                    #:units (hasheq 'drone 72 'queen 6 'overlord 20 'overseer 2
                                    'roach 6 'hydralisk 6 'zergling 8)
                    #:researched-upgrades z-w52-upgs
                    #:owm owm-w52-5vr-gnd)))
  (check-false (or (reservations-have-sym? (macro-step-output-reservations out-w52-z5vr-85g) 'corruptor)
                   (reservations-have-sym? (macro-step-output-reservations out-w52-z5vr-85g) 'viper))
               "w52-p1-5a4: At 85G while ground < 0.70x & air < 35%, still 0 sav=corruptor/sav=viper lock")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w52-z5vr-85g) 'hydralisk)
                  (orders-have-sym? (macro-step-output-orders out-w52-z5vr-85g) 'roach)
                  (orders-have-sym? (macro-step-output-orders out-w52-z5vr-85g) 'ravager))
              "w52-p1-5a5: At 85G while ground < 0.70x & air < 35%, Hydra/Roach/Ravager trains freely without hold-hydra-for-corruptor")

  ;; (w52-p1-5b) Zerg vs FastBC at low gas (45G, #5186053): breaks 492-tick sav=corruptor / sav=viper lock!
  (define owm-w52-fastbc
    (mk-owm-summary #:frame 16500 #:enemy-race 'Terran #:confirmed-bases 4 #:req-aa? #t
                    #:believed-army-sup 60 #:believed-army-val 4400
                    #:known-units (hasheq 'battlecruiser 4 'marine 16 'siege-tank-sieged 2)
                    #:known-bldgs (hasheq 'orbital-command 4 'starport 3 'starport-techlab 2 'fusion-core 1)))
  (define st-w52-fastbc-lowg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w52-fastbc-lowg #t)
  (define out-w52-fastbc-lowg
    (step-macro-engine!
     st-w52-fastbc-lowg
     (mk-step-input #:frame 16500 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 420 #:gas 45 #:supply-used 130 #:supply-cap 190
                    #:larva-count 6 #:mineral-harvesters 50 #:gas-harvesters 16
                    #:ready-bldgs z-w52-rdy
                    #:open-slots (hasheq 'larva 6 'hatchery 5 'worker 66)
                    #:units (hasheq 'drone 66 'queen 7 'overlord 20 'overseer 2 'corruptor 6 'hydralisk 8 'viper 0)
                    #:researched-upgrades z-w52-upgs
                    #:owm owm-w52-fastbc)))
  (check-false (or (reservations-have-sym? (macro-step-output-reservations out-w52-fastbc-lowg) 'corruptor)
                   (reservations-have-sym? (macro-step-output-reservations out-w52-fastbc-lowg) 'viper))
               "w52-p1-5b: Zerg vs FastBC at 45G (< 75G/< 150G) NEVER locks sav=corruptor or sav=viper")

  ;; (w52-p1-5c) Zerg vs mass Carriers + Tempests with ready Spire + >= 100G still trains Corruptors cleanly!
  (define z-w52-rdy7 (hash-set (hash-set z-w52-rdy 'hatchery 7) 'spore-crawler 7))
  (define owm-w52-skytoss
    (mk-owm-summary #:frame 18500 #:enemy-race 'Protoss #:confirmed-bases 4 #:req-aa? #t
                    #:believed-army-sup 88 #:believed-army-val 6800
                    #:known-units (hasheq 'carrier 6 'tempest 4 'stalker 6)
                    #:known-bldgs (hasheq 'nexus 4 'stargate 3 'fleet-beacon 1)))
  (define st-w52-skytoss (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w52-skytoss #t)
  (define out-w52-skytoss
    (step-macro-engine!
     st-w52-skytoss
     (mk-step-input #:frame 18500 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 600 #:gas 350 #:supply-used 138 #:supply-cap 200
                    #:larva-count 6 #:mineral-harvesters 62 #:gas-harvesters 18
                    #:ready-bldgs z-w52-rdy7
                    #:open-slots (hasheq 'larva 6 'hatchery 7 'worker 80)
                    #:units (hasheq 'drone 80 'queen 9 'overlord 20 'overseer 2 'corruptor 6 'hydralisk 6 'viper 1)
                    #:researched-upgrades z-w52-upgs
                    #:owm owm-w52-skytoss)))
  (check-true (orders-have-sym? (macro-step-output-orders out-w52-skytoss) 'corruptor)
              "w52-p1-5c1: Zerg vs mass Carriers+Tempests with ready Spire + >= 100G cleanly trains Corruptors")
  ;; Near-ready 85G (>= 75G) with ready Spire & open Larva vs mass Carriers+Tempests cleanly escrows Corruptor!
  (define st-w52-skytoss-85g (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w52-skytoss-85g #t)
  (define out-w52-skytoss-85g
    (step-macro-engine!
     st-w52-skytoss-85g
     (mk-step-input #:frame 18500 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 300 #:gas 85 #:supply-used 138 #:supply-cap 200
                    #:larva-count 4 #:mineral-harvesters 62 #:gas-harvesters 18
                    #:ready-bldgs z-w52-rdy7
                    #:open-slots (hasheq 'larva 4 'hatchery 7 'worker 80)
                    #:units (hasheq 'drone 80 'queen 9 'overlord 20 'overseer 2 'corruptor 6 'hydralisk 6 'viper 1)
                    #:researched-upgrades z-w52-upgs
                    #:owm owm-w52-skytoss)))
  (check-true (reservations-have-sym? (macro-step-output-reservations out-w52-skytoss-85g) 'corruptor)
              "w52-p1-5c2: Zerg vs mass Carriers+Tempests at near-ready 85G (>= 75G) with ready Spire + Larva escrows Corruptor")

  ;; ===========================================================================
  ;; Wave 53 P0 Tests: Protoss Static-Def Cap / Anti-Lurker / 800M Flush,
  ;; Ready Idle-Bay +1 Weapons, Universal High-Gas Escrow, Zerg Queen/Bane/Tank
  ;; ===========================================================================

  ;; (w53-p0-1a) Protoss continuous static-defense cap & outnumbered sav=photon-cannon block (#5186469)
  (define owm-w53-pvz-lurker
    (mk-owm-summary #:frame 14500 #:enemy-race 'Zerg #:confirmed-bases 4 #:req-det? #t
                    #:believed-army-sup 95 #:believed-army-val 6200 #:imminent-sup 42
                    #:known-units (hasheq 'lurker-burrowed 4 'lurker 2 'hydralisk 14 'roach 10 'ravager 4)
                    #:known-bldgs (hasheq 'hatchery 4 'hive 1 'hydralisk-den 1 'lurker-den 1)))
  (define st-w53-p-static (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w53-p-static #t)
  (define out-w53-p-static
    (step-macro-engine!
     st-w53-p-static
     (mk-step-input #:frame 14500 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 110 #:gas 140 #:supply-used 112 #:supply-cap 150
                    #:mineral-harvesters 42 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'gateway 6 'warp-gate 6
                                          'cybernetics-core 1 'forge 1 'twilight-council 1
                                          'robotics-facility 2 'robotics-bay 1 'assimilator 5
                                          'shield-battery 4 'photon-cannon 4)
                    #:open-slots (hasheq 'warp-gate 4 'robotics-facility 2 'worker 56)
                    #:units (hasheq 'probe 56 'stalker 8 'immortal 3 'colossus 1 'observer 1 'zealot 6)
                    #:researched-upgrades '(warp-gate-research charge blink protoss-ground-weapons-1)
                    #:owm owm-w53-pvz-lurker)))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w53-p-static) 'photon-cannon)
                   (orders-have-sym? (macro-step-output-orders out-w53-p-static) 'shield-battery))
               "w53-p0-1a1: Protoss with 4 Batteries + 4 Cannons on 3 bases caps static defense (0 extra built)")
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w53-p-static) 'photon-cannon)
               "w53-p0-1a2: Outnumbered Protoss at 110M NEVER locks sav=photon-cannon escrow")

  ;; (w53-p0-1b) PvZ Anti-Lurker comp scoring, Disruptor depin, & T1-core RoboBay/TemplarArchive promotion
  (define inp-w53-pvz-lurker
    (mk-step-input #:frame 12500 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 340 #:gas 260 #:supply-used 98 #:supply-cap 130
                   #:mineral-harvesters 36 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 8 'gateway 5 'warp-gate 5
                                         'cybernetics-core 1 'forge 1 'twilight-council 1
                                         'robotics-facility 1 'stargate 1 'assimilator 4)
                   #:open-slots (hasheq 'warp-gate 4 'robotics-facility 1 'stargate 1 'worker 48)
                   #:units (hasheq 'probe 48 'stalker 8 'zealot 6 'immortal 2 'observer 1)
                   #:researched-upgrades '(warp-gate-research charge protoss-ground-weapons-1)
                   #:owm owm-w53-pvz-lurker))
  (define ed-pvz-0lurk (hasheq 'hydralisk 14.0 'roach 10.0 'ravager 4.0))
  (define ed-pvz-6lurk (hasheq 'lurker-burrowed 4.0 'lurker 2.0 'hydralisk 14.0 'roach 10.0 'ravager 4.0))
  (define sc-pvz-0l (score-candidate-combat-units inp-w53-pvz-lurker ed-pvz-0lurk))
  (define sc-pvz-6l (score-candidate-combat-units inp-w53-pvz-lurker ed-pvz-6lurk))
  (check-true (> (hash-ref sc-pvz-6l 'immortal 0.0) (hash-ref sc-pvz-0l 'immortal 0.0))
              "w53-p0-1b1: PvZ vs 6 Lurkers boosts Immortal score")
  (check-true (> (hash-ref sc-pvz-6l 'colossus 0.0) (hash-ref sc-pvz-0l 'colossus 0.0))
              "w53-p0-1b2: PvZ vs 6 Lurkers boosts Colossus score")
  (check-true (> (hash-ref sc-pvz-6l 'high-templar 0.0) (hash-ref sc-pvz-0l 'high-templar 0.0))
              "w53-p0-1b3: PvZ vs 6 Lurkers boosts High Templar (Storm) score")
  (check-true (< (hash-ref sc-pvz-6l 'disruptor 0.0) (* 0.65 (hash-ref sc-pvz-0l 'disruptor 0.001)))
              "w53-p0-1b4: PvZ vs 6 Lurkers decays fragile Disruptor score (< 0.65x)")
  (check-true (< (hash-ref sc-pvz-6l 'zealot 0.0) (* 0.70 (hash-ref sc-pvz-0l 'zealot 0.001)))
              "w53-p0-1b5: PvZ vs 6 Lurkers decays melee Zealot score (< 0.70x)")
  (define st-w53-pvz-tech (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w53-pvz-tech #t)
  (define out-w53-pvz-tech (step-macro-engine! st-w53-pvz-tech inp-w53-pvz-lurker))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w53-pvz-tech) 'robotics-bay)
                  (orders-have-sym? (macro-step-output-orders out-w53-pvz-tech) 'templar-archive)
                  (reservations-have-sym? (macro-step-output-reservations out-w53-pvz-tech) 'robotics-bay)
                  (reservations-have-sym? (macro-step-output-reservations out-w53-pvz-tech) 'templar-archive))
              "w53-p0-1b6: 2-base PvZ vs 6 confirmed Lurkers promotes RoboticsBay or TemplarArchive at T1-core")
  (check-true (<= (hash-ref (macro-step-output-comp-mix out-w53-pvz-tech) 'disruptor 0.0) 0.06)
              "w53-p0-1b7: PvZ vs 6 Lurkers does not pin Disruptor in target comp-mix")

  ;; (w53-p0-1c) Protoss >= 800M PROD_IDLE_BANK_FREEZE flush (low-gas Zealots & open Robo/WG)
  (define st-w53-p-flush (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w53-p-flush #t)
  (define out-w53-p-flush
    (step-macro-engine!
     st-w53-p-flush
     (mk-step-input #:frame 13800 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 920 #:gas 45 #:supply-used 118 #:supply-cap 164
                    #:mineral-harvesters 48 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 14 'gateway 7 'warp-gate 7
                                          'cybernetics-core 1 'forge 1 'twilight-council 1
                                          'robotics-facility 2 'robotics-bay 1 'assimilator 4)
                    #:open-slots (hasheq 'warp-gate 5 'robotics-facility 2 'worker 60)
                    #:units (hasheq 'probe 60 'stalker 10 'immortal 3 'colossus 1 'zealot 6 'observer 1)
                    #:researched-upgrades '(warp-gate-research charge blink extended-thermal-lance
                                            protoss-ground-weapons-1 protoss-ground-armor-1)
                    #:owm (mk-owm-summary #:frame 13800 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:believed-army-sup 72 #:believed-army-val 4600
                                          #:known-units (hasheq 'marine 24 'marauder 10 'siege-tank-sieged 4 'medivac 3)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-w53-p-flush) 'zealot)
              "w53-p0-1c: Protoss at 920M/45G with open WarpGates flushes Zealots immediately (no PROD_IDLE_BANK_FREEZE)")

  ;; (w53-p0-2) Ready idle Forge/EBay/Evo starts +1 Weapons immediately at >= 26w (#5186469)
  (define st-w53-p-bay28 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w53-p-bay28 #t)
  (define out-w53-p-bay28
    (step-macro-engine!
     st-w53-p-bay28
     (mk-step-input #:frame 5200 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 220 #:gas 130 #:supply-used 46 #:supply-cap 70
                    #:mineral-harvesters 22 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 5 'gateway 3 'warp-gate 3
                                          'cybernetics-core 1 'forge 1 'assimilator 2)
                    #:open-slots (hasheq 'warp-gate 2 'forge 1 'worker 28)
                    #:units (hasheq 'probe 28 'stalker 5 'zealot 4)
                    #:researched-upgrades '(warp-gate-research)
                    #:owm (mk-owm-summary #:frame 5200 #:enemy-race 'Zerg #:confirmed-bases 2
                                          #:believed-army-sup 18 #:believed-army-val 1050 #:imminent-sup 14
                                          #:known-units (hasheq 'roach 5 'zergling 12)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-w53-p-bay28) 'protoss-ground-weapons-1)
              "w53-p0-2a: Protoss with ready idle Forge at 28w & >= 100M/100G post-Probe immediately starts +1 Ground Weapons")

  (define st-w53-t-bay28 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w53-t-bay28 #t)
  (define out-w53-t-bay28
    (step-macro-engine!
     st-w53-t-bay28
     (mk-step-input #:frame 5400 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 220 #:gas 130 #:supply-used 48 #:supply-cap 70
                    #:mineral-harvesters 22 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 5 'barracks 3
                                          'barracks-reactor 1 'barracks-techlab 1
                                          'engineering-bay 1 'refinery 2)
                    #:open-slots (hasheq 'barracks-reactor 1 'barracks-techlab 1 'engineering-bay 1 'worker 28)
                    #:units (hasheq 'scv 28 'marine 10 'marauder 3)
                    #:researched-upgrades '(stimpack)
                    #:owm (mk-owm-summary #:frame 5400 #:enemy-race 'Protoss #:confirmed-bases 2
                                          #:believed-army-sup 16 #:believed-army-val 1100
                                          #:known-units (hasheq 'stalker 5 'zealot 3)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-w53-t-bay28) 'terran-infantry-weapons-1)
              "w53-p0-2b: Terran with ready idle EBay at 28w & >= 100M/100G post-SCV immediately starts +1 Infantry Weapons")

  (define st-w53-z-bay28 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w53-z-bay28 #t)
  (define out-w53-z-bay28
    (step-macro-engine!
     st-w53-z-bay28
     (mk-step-input #:frame 5400 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 190 #:gas 130 #:supply-used 48 #:supply-cap 70
                    #:larva-count 4 #:mineral-harvesters 22 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1
                                          'evolution-chamber 1 'extractor 2)
                    #:open-slots (hasheq 'larva 4 'hatchery 2 'evolution-chamber 1 'worker 28)
                    #:units (hasheq 'drone 28 'queen 3 'roach 5 'zergling 8 'overlord 7)
                    #:researched-upgrades '(metabolic-boost)
                    #:owm (mk-owm-summary #:frame 5400 #:enemy-race 'Terran #:confirmed-bases 2
                                          #:believed-army-sup 14 #:believed-army-val 850
                                          #:known-units (hasheq 'marine 10 'hellion 2)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w53-z-bay28) 'zerg-missile-weapons-1)
                  (orders-have-sym? (macro-step-output-orders out-w53-z-bay28) 'zerg-melee-weapons-1))
              "w53-p0-2c: Zerg with ready idle Evo at 28w & 190M/130G immediately starts +1 Weapons (bypassing <34w larva guard)")

  ;; (w53-p0-3a) Universal high-gas tech escrow legality gate (Thor, Tempest, Lurker, BroodLord) (#5185512)
  (define owm-w53-muta-air
    (mk-owm-summary #:frame 14200 #:enemy-race 'Zerg #:confirmed-bases 4 #:req-aa? #t
                    #:believed-army-sup 70 #:believed-army-val 5200
                    #:known-units (hasheq 'mutalisk 18 'zergling 20 'baneling 6)
                    #:known-bldgs (hasheq 'hatchery 4 'lair 1 'spire 1)))
  (define st-w53-thor-lowg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w53-thor-lowg #t)
  (define t-w53-rdy
    (hasheq 'orbital-command 6 'supply-depot 16 'barracks 5
            'barracks-reactor 3 'barracks-techlab 2
            'factory 2 'factory-techlab 2 'starport 1 'starport-reactor 1
            'engineering-bay 2 'armory 2 'ghost-academy 1 'missile-turret 6 'refinery 8))
  (define t-w53-upgs
    '(stimpack combat-shield
      terran-infantry-weapons-1 terran-infantry-armor-1
      terran-infantry-weapons-2 terran-infantry-armor-2
      terran-infantry-weapons-3 terran-infantry-armor-3
      terran-vehicle-weapons-1 terran-vehicle-and-ship-plating-1
      terran-vehicle-weapons-2 terran-vehicle-and-ship-plating-2
      terran-vehicle-weapons-3 terran-vehicle-and-ship-plating-3))
  (define out-w53-thor-lowg
    (step-macro-engine!
     st-w53-thor-lowg
     (mk-step-input #:frame 14200 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 420 #:gas 75 #:supply-used 124 #:supply-cap 180
                    #:mineral-harvesters 50 #:gas-harvesters 18
                    #:ready-bldgs t-w53-rdy
                    #:open-slots (hasheq 'barracks-reactor 3 'barracks-techlab 2
                                         'factory-techlab 2 'starport-reactor 0 'worker 68)
                    #:units (hasheq 'scv 68 'marine 22 'marauder 6 'medivac 3 'thor 1)
                    #:researched-upgrades t-w53-upgs
                    #:owm owm-w53-muta-air)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w53-thor-lowg) 'thor)
               "w53-p0-3a1: Terran at 75G (< 65% of 200G = 130G) NEVER locks sav=thor escrow")
  (check-true (orders-have-sym? (macro-step-output-orders out-w53-thor-lowg) 'marine)
              "w53-p0-3a2: Terran at 420M/75G spends freely on Marines instead of freezing for Thor")
  (define st-w53-thor-okg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w53-thor-okg #t)
  (define out-w53-thor-okg
    (step-macro-engine!
     st-w53-thor-okg
     (mk-step-input #:frame 14200 #:race 'Terran #:enemy-race 'Zerg
                    #:minerals 260 #:gas 150 #:supply-used 124 #:supply-cap 180
                    #:mineral-harvesters 50 #:gas-harvesters 18
                    #:ready-bldgs t-w53-rdy
                    #:open-slots (hasheq 'barracks-reactor 3 'barracks-techlab 2
                                         'factory-techlab 2 'starport-reactor 0 'worker 68)
                    #:units (hasheq 'scv 68 'marine 22 'marauder 6 'medivac 3 'thor 1)
                    #:researched-upgrades t-w53-upgs
                    #:owm owm-w53-muta-air)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w53-thor-okg) 'thor)
                  (reservations-have-sym? (macro-step-output-reservations out-w53-thor-okg) 'thor))
              "w53-p0-3a6: Terran at 260M/150G (>= 65% of 200G = 130G) with ready Armory + open FactoryTechLab legally escrows Thor")

  (define st-w53-tempest-lowg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w53-tempest-lowg #t)
  (define out-w53-tempest-lowg
    (step-macro-engine!
     st-w53-tempest-lowg
     (mk-step-input #:frame 17500 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 340 #:gas 70 #:supply-used 120 #:supply-cap 170
                    #:mineral-harvesters 46 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 14 'gateway 6 'warp-gate 6
                                          'cybernetics-core 1 'forge 1 'twilight-council 1
                                          'stargate 3 'fleet-beacon 1 'assimilator 5)
                    #:open-slots (hasheq 'warp-gate 4 'stargate 3 'worker 60)
                    #:units (hasheq 'probe 60 'stalker 12 'zealot 6 'void-ray 3 'tempest 1)
                    #:researched-upgrades '(warp-gate-research blink charge protoss-air-weapons-1)
                    #:owm (mk-owm-summary #:frame 17500 #:enemy-race 'Protoss #:confirmed-bases 3 #:req-aa? #t
                                          #:believed-army-sup 82 #:believed-army-val 6400
                                          #:known-units (hasheq 'carrier 5 'tempest 3 'stalker 8)
                                          #:known-bldgs (hasheq 'nexus 3 'stargate 3 'fleet-beacon 1)))))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w53-tempest-lowg) 'tempest)
               "w53-p0-3a3: Protoss at 70G (< 65% of 175G = 114G) NEVER locks sav=tempest escrow")

  (define st-w53-lurker-lowg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w53-lurker-lowg #t)
  (define out-w53-lurker-lowg
    (step-macro-engine!
     st-w53-lurker-lowg
     (mk-step-input #:frame 15200 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 320 #:gas 40 #:supply-used 118 #:supply-cap 170
                    #:larva-count 6 #:mineral-harvesters 48 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'lurker-den 1 'evolution-chamber 2 'extractor 6)
                    #:open-slots (hasheq 'larva 6 'hydralisk 8 'hatchery 4 'worker 62)
                    #:units (hasheq 'drone 62 'queen 5 'roach 8 'hydralisk 8 'lurker 1 'zergling 10 'overlord 18)
                    #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments
                                            zerg-missile-weapons-1 zerg-ground-armor-1)
                    #:owm (mk-owm-summary #:frame 15200 #:enemy-race 'Protoss #:confirmed-bases 3
                                          #:believed-army-sup 76 #:believed-army-val 5200
                                          #:known-units (hasheq 'stalker 12 'zealot 12 'immortal 4 'colossus 2)))))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w53-lurker-lowg) 'lurker)
               "w53-p0-3a4: Zerg at 40G (< 65% of 100G = 65G) NEVER locks sav=lurker escrow")

  (define st-w53-bl-lowg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w53-bl-lowg #t)
  (define out-w53-bl-lowg
    (step-macro-engine!
     st-w53-bl-lowg
     (mk-step-input #:frame 18800 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 360 #:gas 55 #:supply-used 132 #:supply-cap 180
                    #:larva-count 6 #:mineral-harvesters 50 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'spire 1 'greater-spire 1 'evolution-chamber 2 'extractor 6)
                    #:open-slots (hasheq 'larva 6 'corruptor 6 'hatchery 4 'worker 64)
                    #:units (hasheq 'drone 64 'queen 5 'corruptor 6 'hydralisk 6 'roach 6 'zergling 12 'overlord 20)
                    #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments
                                            zerg-missile-weapons-2 zerg-ground-armor-2)
                    #:owm (mk-owm-summary #:frame 18800 #:enemy-race 'Terran #:confirmed-bases 4
                                          #:believed-army-sup 84 #:believed-army-val 5600
                                          #:known-units (hasheq 'siege-tank-sieged 8 'marine 24 'marauder 10)))))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w53-bl-lowg) 'brood-lord)
               "w53-p0-3a5: Zerg at 55G (< 65% of 150G = 98G) NEVER locks sav=brood-lord escrow")

  ;; (w53-p0-3b) Continuous Zerg Queen & Baneling proportionality (#5186378, #5186382)
  (define st-w53-z-queen (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w53-z-queen #t)
  (define out-w53-z-queen
    (step-macro-engine!
     st-w53-z-queen
     (mk-step-input #:frame 13200 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 520 #:gas 240 #:supply-used 118 #:supply-cap 170
                    #:larva-count 6 #:mineral-harvesters 46 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'evolution-chamber 2 'extractor 5)
                    #:open-slots (hasheq 'larva 6 'hatchery 3 'townhall-any 3 'worker 60)
                    #:units (hasheq 'drone 60 'queen 9 'roach 8 'ravager 4 'hydralisk 6 'zergling 12 'overlord 18)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines
                                            zerg-missile-weapons-1 zerg-ground-armor-1)
                    #:owm (mk-owm-summary #:frame 13200 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:believed-army-sup 68 #:believed-army-val 4400
                                          #:known-units (hasheq 'siege-tank-sieged 6 'marine 22 'medivac 2)))))
  (check-false (orders-have-sym? (macro-step-output-orders out-w53-z-queen) 'queen)
               "w53-p0-3b1: 3-base Zerg with 9 Queens vs ground Bio+Tank orders 0 extra Queens (no 20-40 Queen spam)")

  (define inp-w53-zvp-bane-low
    (mk-step-input #:frame 13800 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 540 #:gas 260 #:supply-used 124 #:supply-cap 170
                   #:larva-count 6 #:mineral-harvesters 48 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'hatchery 4 'lair 1 'spawning-pool 1 'baneling-nest 1
                                         'roach-warren 1 'hydralisk-den 1 'evolution-chamber 2 'extractor 6)
                   #:open-slots (hasheq 'larva 6 'zergling 24 'hatchery 4 'worker 62)
                   #:units (hasheq 'drone 62 'queen 5 'roach 8 'hydralisk 8 'zergling 24 'baneling 4 'overlord 18)
                   #:researched-upgrades '(metabolic-boost centrifical-hooks grooved-spines muscular-augments)))
  (define inp-w53-zvp-bane-hi
    (mk-step-input #:frame 13800 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 540 #:gas 260 #:supply-used 132 #:supply-cap 170
                   #:larva-count 6 #:mineral-harvesters 48 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'hatchery 4 'lair 1 'spawning-pool 1 'baneling-nest 1
                                         'roach-warren 1 'hydralisk-den 1 'evolution-chamber 2 'extractor 6)
                   #:open-slots (hasheq 'larva 6 'zergling 24 'hatchery 4 'worker 62)
                   #:units (hasheq 'drone 62 'queen 5 'roach 8 'hydralisk 8 'zergling 24 'baneling 26 'overlord 18)
                   #:researched-upgrades '(metabolic-boost centrifical-hooks grooved-spines muscular-augments)))
  (define ed-zvp-gnd (hasheq 'zealot 14.0 'stalker 10.0 'immortal 3.0 'archon 2.0))
  (define sc-zvp-bl (score-candidate-combat-units inp-w53-zvp-bane-low ed-zvp-gnd))
  (define sc-zvp-bh (score-candidate-combat-units inp-w53-zvp-bane-hi ed-zvp-gnd))
  (check-true (< (hash-ref sc-zvp-bh 'baneling 0.0) (* 0.70 (hash-ref sc-zvp-bl 'baneling 0.001)))
              "w53-p0-3b2: ZvP Baneling marginal utility smoothly decays (< 0.70x) once live Banelings exceed ground-supply share")

  ;; (w53-p0-3c) ZvT Anti-Tank Tech Comp: boost Ravager/Viper/BroodLord, never boost pure Roach/Hydra (#5186374)
  (define inp-w53-zvt-tank
    (mk-step-input #:frame 16200 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 480 #:gas 360 #:supply-used 128 #:supply-cap 180
                   #:larva-count 8 #:mineral-harvesters 48 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'roach-warren 1
                                         'hydralisk-den 1 'infestation-pit 1 'spire 1 'greater-spire 1
                                         'baneling-nest 1 'evolution-chamber 2 'extractor 6)
                   #:open-slots (hasheq 'larva 8 'roach 6 'corruptor 4 'zergling 14 'hatchery 4 'worker 64)
                   #:units (hasheq 'drone 64 'queen 5 'roach 6 'ravager 2 'hydralisk 6 'corruptor 4 'zergling 14 'overlord 18)
                   #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines muscular-augments)))
  (define sc-zvt-0t (score-candidate-combat-units inp-w53-zvt-tank (hasheq 'marine 24.0 'marauder 4.0 'medivac 2.0)))
  (define sc-zvt-8t (score-candidate-combat-units inp-w53-zvt-tank (hasheq 'marine 24.0 'siege-tank-sieged 8.0 'medivac 2.0)))
  (check-true (> (hash-ref sc-zvt-8t 'ravager 0.0) (* 1.15 (hash-ref sc-zvt-0t 'ravager 0.001)))
              "w53-p0-3c1: ZvT vs 8 Sieged Tanks boosts Ravager (> 1.15x)")
  (check-true (> (hash-ref sc-zvt-8t 'viper 0.0) (* 1.25 (hash-ref sc-zvt-0t 'viper 0.001)))
              "w53-p0-3c2: ZvT vs 8 Sieged Tanks boosts Viper (> 1.25x)")
  (check-true (> (hash-ref sc-zvt-8t 'brood-lord 0.0) (* 1.30 (hash-ref sc-zvt-0t 'brood-lord 0.001)))
              "w53-p0-3c3: ZvT vs 8 Sieged Tanks boosts Brood Lord (> 1.30x)")
  (check-true (<= (hash-ref sc-zvt-8t 'roach 0.0) (* 1.05 (hash-ref sc-zvt-0t 'roach 0.001)))
              "w53-p0-3c4: ZvT vs 8 Sieged Tanks does NOT boost pure Roach spam")
  (check-true (< (hash-ref sc-zvt-8t 'baneling 0.0) (* 0.35 (hash-ref sc-zvt-0t 'baneling 0.001)))
              "w53-p0-3c5: ZvT vs 8 Sieged Tanks preserves W51-P0-2 Baneling decay (< 0.35x)")

  ;; ===========================================================================
  ;; Wave 54 Lane 2 Regression Suite:
  ;;   (1) W54-P0-4A: 8-Nexus Protoss sub-linear frontier static-def & Observer cap + 800M flush priority (#5186450)
  ;;   (2) W54-P0-4B: Universal upgrade-escrow legality + zero residual sav=ghost/sav=battlecruiser (#5186466/#5186373)
  ;;   (3) W54-P0-4B: TvP Viking supply cap <= 2.5x enemy air+Colossus + Phoenix saturation (#5186373)
  ;;   (4) W54-P0-2: PvP excess Oracle decay & Blink Stalker/Immortal/Archon/Colossus core over Disruptors (#5185655)
  ;;   (5) W54-P1-5: ZvZ anti-Roach Baneling decay & anti-Muta Hydra/Corruptor/Spore fast-track (#5185032)
  ;; ===========================================================================

  ;; (w54-p0-4a) 8-Nexus Protoss saturates Cannons/Batteries/Observers via sub-linear active-frontier scaling
  (define owm-w54-8nex-pvt
    (mk-owm-summary #:frame 24000 #:enemy-race 'Terran #:confirmed-bases 5 #:req-det? #t #:req-aa? #t
                    #:believed-army-sup 108 #:believed-army-val 7800
                    #:known-units (hasheq 'marine 30 'marauder 16 'siege-tank-sieged 8 'ghost 2 'widow-mine 4 'liberator 3 'medivac 6)
                    #:known-bldgs (hasheq 'orbital-command 3 'planetary-fortress 2 'barracks 8 'factory 3 'starport 3 'ghost-academy 1)))
  (define inp-w54-8nex-p
    (mk-step-input #:frame 24000 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 1400 #:gas 420 #:supply-used 158 #:supply-cap 200
                   #:mineral-harvesters 56 #:gas-harvesters 20
                   #:ready-bldgs (hasheq 'nexus 8 'pylon 22 'gateway 12 'warp-gate 12
                                         'cybernetics-core 1 'forge 2 'twilight-council 1
                                         'templar-archive 1 'robotics-facility 3 'robotics-bay 1
                                         'stargate 3 'fleet-beacon 1 'assimilator 10
                                         'shield-battery 4 'photon-cannon 5)
                   #:open-slots (hasheq 'warp-gate 8 'robotics-facility 3 'stargate 3 'worker 76)
                   #:units (hasheq 'probe 76 'stalker 18 'zealot 12 'immortal 6 'colossus 2 'tempest 4 'observer 3)
                   #:produced-units (hasheq 'observer 4)
                   #:researched-upgrades '(warp-gate-research blink charge extended-thermal-lance psi-storm
                                           protoss-ground-weapons-1 protoss-ground-weapons-2 protoss-ground-weapons-3
                                           protoss-ground-armor-1 protoss-ground-armor-2 protoss-ground-armor-3)
                   #:owm owm-w54-8nex-pvt))
  (define ed-w54-8nex (build-believed-enemy-distribution inp-w54-8nex-p))
  (check-true (<= (compute-mobile-detector-role-cap inp-w54-8nex-p 0.95 ed-w54-8nex) 3.0)
              "w54-p0-4a1: 8-Nexus Protoss vs 2 Ghosts + 4 Widow Mines saturates Observer role cap <= 3.0 (sub-linear frontier)")
  (check-true (< (compute-marginal-detector-net-value inp-w54-8nex-p #:n-det 3 #:cloak-risk 0.95 #:enemy-dist ed-w54-8nex) 0.0)
              "w54-p0-4a2: 8-Nexus Protoss values 4th Observer negatively under moderate stealth (no 5-9 Observer leak)")
  (define st-w54-8nex (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w54-8nex #t)
  (define out-w54-8nex (step-macro-engine! st-w54-8nex inp-w54-8nex-p))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w54-8nex) 'shield-battery)
                   (orders-have-sym? (macro-step-output-orders out-w54-8nex) 'photon-cannon)
                   (orders-have-sym? (macro-step-output-orders out-w54-8nex) 'observer))
               "w54-p0-4a3: 8-Nexus Protoss at 1400M with 4 Batteries + 5 Cannons + 3 Observers builds 0 extra static def / Observers")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w54-8nex) 'stalker)
                  (orders-have-sym? (macro-step-output-orders out-w54-8nex) 'zealot)
                  (orders-have-sym? (macro-step-output-orders out-w54-8nex) 'immortal)
                  (orders-have-sym? (macro-step-output-orders out-w54-8nex) 'tempest)
                  (orders-have-sym? (macro-step-output-orders out-w54-8nex) 'colossus))
              "w54-p0-4a4: 8-Nexus Protoss >= 800M flush spends minerals on open combat production slots instead of static defense")

  ;; (w54-p0-4b) Universal upgrade-escrow legality + zero residual sav=ghost / sav=battlecruiser (#5186466, #5186373)
  (define owm-w54-tvt-mech
    (mk-owm-summary #:frame 16000 #:enemy-race 'Terran #:confirmed-bases 4
                    #:siege-turtle-cnt 8 #:believed-army-sup 74 #:believed-army-val 5200
                    #:known-units (hasheq 'siege-tank-sieged 8 'viking-fighter 6 'marine 20 'medivac 2)
                    #:known-bldgs (hasheq 'orbital-command 3 'planetary-fortress 1 'factory 3 'starport 2)))
  (define t-w54-upg-rdy
    (hasheq 'orbital-command 4 'supply-depot 18 'barracks 6 'barracks-reactor 4 'barracks-techlab 2
            'factory 3 'factory-techlab 3 'starport 2 'starport-techlab 1 'starport-reactor 1
            'engineering-bay 2 'armory 1 'refinery 8))
  (define t-w54-upg-done
    '(stimpack combat-shield concussive-shells
      terran-infantry-weapons-1 terran-infantry-armor-1
      terran-infantry-weapons-2 terran-infantry-armor-2
      terran-infantry-weapons-3 terran-infantry-armor-3))
  ;; (4b1) 0 open Armory slots -> NEVER emits sav=terran-vehicle-and-ship-plating-1 (or any Armory upgrade escrow)
  (define st-w54-arm0 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w54-arm0 #t)
  (define out-w54-arm0
    (step-macro-engine!
     st-w54-arm0
     (mk-step-input #:frame 16000 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 420 #:gas 180 #:supply-used 124 #:supply-cap 180
                    #:mineral-harvesters 48 #:gas-harvesters 16
                    #:ready-bldgs t-w54-upg-rdy
                    #:open-slots (hasheq 'armory 0 'engineering-bay 0 'barracks-reactor 4 'factory-techlab 2 'worker 64)
                    #:slot-next-free-sec (hasheq 'armory 15.0)
                    #:units (hasheq 'scv 64 'marine 20 'siege-tank 6 'viking-fighter 6 'medivac 2)
                    #:researched-upgrades t-w54-upg-done
                    #:pending-upgrades '(terran-vehicle-weapons-1)
                    #:owm owm-w54-tvt-mech)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w54-arm0) 'terran-vehicle-and-ship-plating-1)
               "w54-p0-4b1: Busy Armory (0 open slots) NEVER emits sav=terran-vehicle-and-ship-plating-1")
  ;; (4b2) Open Armory slot with < 65% gas (50G < 65G of 100G) -> NEVER emits sav=terran-vehicle-and-ship-plating-1
  (define st-w54-arm-lowg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w54-arm-lowg #t)
  (define out-w54-arm-lowg
    (step-macro-engine!
     st-w54-arm-lowg
     (mk-step-input #:frame 16000 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 420 #:gas 50 #:supply-used 124 #:supply-cap 180
                    #:mineral-harvesters 48 #:gas-harvesters 16
                    #:ready-bldgs t-w54-upg-rdy
                    #:open-slots (hasheq 'armory 1 'engineering-bay 0 'barracks-reactor 4 'factory-techlab 2 'worker 64)
                    #:units (hasheq 'scv 64 'marine 20 'siege-tank 6 'viking-fighter 6 'medivac 2)
                    #:researched-upgrades (cons 'terran-vehicle-weapons-1 t-w54-upg-done)
                    #:owm owm-w54-tvt-mech)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w54-arm-lowg) 'terran-vehicle-and-ship-plating-1)
               "w54-p0-4b2: Idle Armory at 50G (< 65% of 100G = 65G) NEVER emits sav=terran-vehicle-and-ship-plating-1")
  ;; (4b3) Residual sav=ghost = 0 when GhostAcademy is still constructing (in tot, not rdy) OR supply < 2
  (define owm-w54-tvp-ht
    (mk-owm-summary #:frame 18500 #:enemy-race 'Protoss #:confirmed-bases 4
                    #:believed-army-sup 90 #:believed-army-val 6800
                    #:known-units (hasheq 'high-templar 6 'archon 4 'stalker 14 'zealot 12 'immortal 4)
                    #:known-bldgs (hasheq 'nexus 4 'templar-archive 1 'gateway 8)))
  (define st-w54-gh-inprog (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w54-gh-inprog #t)
  (define out-w54-gh-inprog
    (step-macro-engine!
     st-w54-gh-inprog
     (mk-step-input #:frame 18500 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 420 #:gas 260 #:supply-used 130 #:supply-cap 180
                    #:mineral-harvesters 48 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'orbital-command 4 'supply-depot 18 'barracks 6 'barracks-reactor 4
                                          'barracks-techlab 2 'factory 2 'factory-techlab 2 'starport 2
                                          'starport-reactor 2 'engineering-bay 2 'armory 1 'refinery 8)
                    #:total-bldgs (hasheq 'orbital-command 4 'supply-depot 18 'barracks 6 'barracks-reactor 4
                                          'barracks-techlab 2 'factory 2 'factory-techlab 2 'starport 2
                                          'starport-reactor 2 'engineering-bay 2 'armory 1 'ghost-academy 1 'refinery 8)
                    #:open-slots (hasheq 'barracks-techlab 2 'barracks-reactor 4 'factory-techlab 2 'worker 64)
                    #:units (hasheq 'scv 64 'marine 24 'marauder 10 'siege-tank 4 'medivac 4 'ghost 0)
                    #:researched-upgrades t-w54-upg-done
                    #:owm owm-w54-tvp-ht)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w54-gh-inprog) 'ghost)
               "w54-p0-4b3: Constructing GhostAcademy (tot=1, rdy=0) NEVER leaks sav=ghost via try-promote-tech!")
  ;; (4b4) Residual sav=battlecruiser = 0 when FusionCore is still constructing (tot=1, rdy=0) OR StarportTechLab busy
  (define st-w54-bc-inprog (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w54-bc-inprog #t)
  (define out-w54-bc-inprog
    (step-macro-engine!
     st-w54-bc-inprog
     (mk-step-input #:frame 22000 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 520 #:gas 340 #:supply-used 130 #:supply-cap 200
                    #:mineral-harvesters 48 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'orbital-command 4 'supply-depot 20 'barracks 6 'barracks-reactor 4
                                          'barracks-techlab 2 'factory 2 'factory-techlab 2 'starport 3
                                          'starport-techlab 1 'starport-reactor 2 'engineering-bay 2 'armory 2 'refinery 8)
                    #:total-bldgs (hasheq 'orbital-command 4 'supply-depot 20 'barracks 6 'barracks-reactor 4
                                          'barracks-techlab 2 'factory 2 'factory-techlab 2 'starport 3
                                          'starport-techlab 1 'starport-reactor 2 'fusion-core 1
                                          'engineering-bay 2 'armory 2 'refinery 8)
                    #:open-slots (hasheq 'starport-techlab 1 'starport-reactor 2 'factory-techlab 2 'barracks-reactor 4 'worker 64)
                    #:units (hasheq 'scv 64 'marine 20 'siege-tank 6 'viking-fighter 6 'medivac 2)
                    #:researched-upgrades t-w54-upg-done
                    #:owm owm-w54-tvt-mech)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w54-bc-inprog) 'battlecruiser)
               "w54-p0-4b4: Constructing FusionCore (tot=1, rdy=0) NEVER leaks sav=battlecruiser via try-promote-tech!")

  ;; (w54-p0-4b-vik) TvP Viking supply cap strictly <= 2.5x enemy air+Colossus & sub-linear Phoenix saturation (#5186373)
  (define ed-w54-tvp-phx-car
    (hasheq 'carrier 2.0 'phoenix 12.0 'stalker 20.0 'zealot 12.0)) ; 12 sup Carriers + 24 raw Phoenix sup
  (define t-w54-vik-units
    (hasheq 'scv 64 'marine 28 'marauder 10 'thor 2 'siege-tank 4 'viking-fighter 10 'medivac 4))
  (define t-w54-vik-rdy
    (hasheq 'orbital-command 4 'supply-depot 20 'barracks 8 'barracks-reactor 5 'barracks-techlab 3
            'factory 2 'factory-techlab 2 'starport 3 'starport-reactor 2 'starport-techlab 1
            'engineering-bay 2 'armory 2 'missile-turret 4 'refinery 8))
  (define-values (vik-threat-w54 _air-w54 _col-w54 ally-vik-w54 _naa-w54 aa-rat-w54 vik-cap-w54)
    (compute-terran-aa-parity-metrics ed-w54-tvp-phx-car t-w54-vik-units t-w54-vik-rdy))
  (check-true (<= vik-cap-w54 (* 2.5 vik-threat-w54))
              "w54-p0-4b5: TvP viking-target-sup-cap strictly <= 2.5x enemy air+Colossus threat supply")
  (check-true (< vik-cap-w54 20.0)
              "w54-p0-4b6: Marine+Thor+Turret AA + sub-linear Phoenix saturation keeps Viking cap bounded (< 20 sup, no 100-Viking spam)")
  (define st-w54-tvp-vik (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w54-tvp-vik #t)
  (define out-w54-tvp-vik
    (step-macro-engine!
     st-w54-tvp-vik
     (mk-step-input #:frame 18000 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 520 #:gas 260 #:supply-used 154 #:supply-cap 200
                    #:mineral-harvesters 48 #:gas-harvesters 16
                    #:ready-bldgs t-w54-vik-rdy
                    #:open-slots (hasheq 'starport-reactor 4 'starport-techlab 1 'barracks-reactor 5 'factory-techlab 2 'worker 64)
                    #:units t-w54-vik-units
                    #:researched-upgrades t-w54-upg-done
                    #:owm (mk-owm-summary #:frame 18000 #:enemy-race 'Protoss #:confirmed-bases 4 #:req-aa? #t
                                          #:believed-army-sup 96 #:believed-army-val 7200
                                          #:known-units (hasheq 'carrier 2 'phoenix 12 'stalker 20 'zealot 12)))))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w54-tvp-vik) 'viking-fighter)
                   (reservations-have-sym? (macro-step-output-reservations out-w54-tvp-vik) 'viking-fighter))
               "w54-p0-4b7: TvP at 10 Vikings with Marine+Thor+Turret coverage orders 0 extra Vikings & 0 sav=viking-fighter")

  ;; (w54-p0-2-pvp) PvP excess Oracle decay & Blink Stalker/Immortal/Archon/Colossus core over Disruptors (#5185655)
  (define ed-w54-pvp-stalk-imm
    (hasheq 'stalker 32.0 'immortal 8.0 'zealot 8.0))
  (define inp-w54-pvp-core
    (mk-step-input #:frame 11800 #:race 'Protoss #:enemy-race 'Protoss
                   #:minerals 580 #:gas 380 #:supply-used 108 #:supply-cap 160
                   #:mineral-harvesters 42 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 12 'gateway 7 'warp-gate 7
                                         'cybernetics-core 1 'forge 1 'twilight-council 1
                                         'robotics-facility 2 'robotics-bay 1 'stargate 1
                                         'templar-archive 1 'assimilator 6)
                   #:open-slots (hasheq 'warp-gate 6 'robotics-facility 2 'stargate 1 'worker 56)
                   #:units (hasheq 'probe 56 'stalker 8 'immortal 3 'zealot 6 'oracle 1 'observer 1)
                   #:produced-units (hasheq 'oracle 2)
                   #:researched-upgrades '(warp-gate-research blink charge protoss-ground-weapons-1)
                   #:owm (mk-owm-summary #:frame 11800 #:enemy-race 'Protoss #:confirmed-bases 4
                                         #:believed-army-sup 112 #:believed-army-val 9400
                                         #:known-units (hasheq 'stalker 32 'immortal 8 'zealot 8))))
  (define sc-w54-pvp (score-candidate-combat-units inp-w54-pvp-core ed-w54-pvp-stalk-imm))
  (check-true (and (> (hash-ref sc-w54-pvp 'immortal 0.0) (hash-ref sc-w54-pvp 'disruptor 0.0))
                   (> (hash-ref sc-w54-pvp 'stalker 0.0) (hash-ref sc-w54-pvp 'disruptor 0.0))
                   (> (hash-ref sc-w54-pvp 'colossus 0.0) (hash-ref sc-w54-pvp 'disruptor 0.0)))
              "w54-p0-2a: PvP outnumbered by Stalkers+Immortals boosts Stalker/Immortal/Colossus decisively over Disruptor")
  (define st-w54-pvp (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w54-pvp #t)
  (define out-w54-pvp (step-macro-engine! st-w54-pvp inp-w54-pvp-core))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w54-pvp) 'oracle)
                   (reservations-have-sym? (macro-step-output-reservations out-w54-pvp) 'oracle))
               "w54-p0-2b: PvP vs 32 Stalkers with 1 live / 2 built Oracles emits 0 extra Oracle orders or reservations")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w54-pvp) 'stalker)
                  (orders-have-sym? (macro-step-output-orders out-w54-pvp) 'immortal)
                  (orders-have-sym? (macro-step-output-orders out-w54-pvp) 'colossus)
                  (reservations-have-sym? (macro-step-output-reservations out-w54-pvp) 'colossus)
                  (reservations-have-sym? (macro-step-output-reservations out-w54-pvp) 'immortal))
              "w54-p0-2c: PvP outnumbered by Stalkers+Immortals actively trains or reserves Stalker/Immortal/Colossus core")
  (check-true (< (hash-ref (macro-step-output-comp-mix out-w54-pvp) 'disruptor 0.0)
                 (hash-ref (macro-step-output-comp-mix out-w54-pvp) 'stalker 0.0))
              "w54-p0-2d: PvP outnumbered by Stalkers+Immortals keeps Stalker share strictly above fragile Disruptor share")

  ;; (w54-p1-5-zvz) ZvZ anti-Roach Baneling decay & anti-Muta Hydra/Corruptor/Spore fast-track (#5185032)
  (define inp-w54-zvz-score
    (mk-step-input #:frame 13400 #:race 'Zerg #:enemy-race 'Zerg
                   #:minerals 520 #:gas 320 #:supply-used 118 #:supply-cap 170
                   #:larva-count 8 #:mineral-harvesters 46 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'hatchery 4 'lair 1 'spawning-pool 1 'baneling-nest 1
                                         'roach-warren 1 'hydralisk-den 1 'spire 1
                                         'evolution-chamber 2 'extractor 6)
                   #:open-slots (hasheq 'larva 8 'zergling 24 'hatchery 4 'worker 60)
                   #:units (hasheq 'drone 60 'queen 5 'zergling 24 'baneling 4 'roach 8 'hydralisk 4 'overlord 18)
                   #:researched-upgrades '(metabolic-boost centrifical-hooks glial-reconstitution grooved-spines)))
  (define sc-zvz-ling (score-candidate-combat-units inp-w54-zvz-score (hasheq 'zergling 36.0 'baneling 6.0)))
  (define sc-zvz-roach-muta (score-candidate-combat-units inp-w54-zvz-score (hasheq 'roach 16.0 'ravager 4.0 'mutalisk 6.0)))
  (check-true (< (hash-ref sc-zvz-roach-muta 'baneling 0.0) (* 0.30 (hash-ref sc-zvz-ling 'baneling 0.001)))
              "w54-p1-5a: ZvZ vs 16 Roaches + 4 Ravagers + 6 Mutas steeply decays Baneling score (< 0.30x vs Ling/Bane)")
  (check-true (and (> (hash-ref sc-zvz-roach-muta 'hydralisk 0.0) (hash-ref sc-zvz-roach-muta 'baneling 0.0))
                   (> (hash-ref sc-zvz-roach-muta 'corruptor 0.0) (hash-ref sc-zvz-roach-muta 'baneling 0.0))
                   (> (hash-ref sc-zvz-roach-muta 'ravager 0.0) (hash-ref sc-zvz-roach-muta 'baneling 0.0)))
              "w54-p1-5b: ZvZ vs Roaches+Mutas with ready Spire+HydraDen ranks Hydra/Corruptor/Ravager above Baneling")
  (define st-w54-zvz-rm (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w54-zvz-rm #t)
  (define out-w54-zvz-rm
    (step-macro-engine!
     st-w54-zvz-rm
     (struct-copy macro-step-input inp-w54-zvz-score
                  [owm (mk-owm-summary #:frame 13400 #:enemy-race 'Zerg #:confirmed-bases 4 #:req-aa? #t
                                       #:believed-army-sup 56 #:believed-army-val 3600
                                       #:known-units (hasheq 'roach 16 'ravager 4 'mutalisk 6)
                                       #:known-bldgs (hasheq 'hatchery 4 'lair 1 'roach-warren 1 'spire 1))])))
  (define ords-w54-zvz (macro-step-output-orders out-w54-zvz-rm))
  (check-false (orders-have-sym? ords-w54-zvz 'baneling)
               "w54-p1-5c: ZvZ vs 16 Roaches + 6 Mutalisks emits 0 Baneling morph orders (stops 122-Baneling burn)")
  (check-true (orders-have-sym? ords-w54-zvz 'spore-crawler)
              "w54-p1-5d: ZvZ vs >= 4 confirmed Mutalisks fast-tracks Spore Crawler for uncovered saturated mineral lines")
  (check-true (or (orders-have-sym? ords-w54-zvz 'hydralisk)
                  (orders-have-sym? ords-w54-zvz 'corruptor))
              "w54-p1-5e: ZvZ vs >= 4 confirmed Mutalisks with ready HydraDen+Spire fast-tracks Hydralisk/Corruptor")

  ;; ============================================================================
  ;; Wave-55 Regression Suite (W55-P0-1A, W55-P0-1B, W55-P0-1C, W55-P1-4)
  ;; ============================================================================

  ;; (w55-p0-1a) Break Templar Archive -> Psi Storm 5-minute circular deadlock (#5185902/#5186458)
  (define ed-w55-pvt-bio
    (hasheq 'marine 24.0 'marauder 12.0 'medivac 4.0))
  (define p-w55-ta-rdy
    (hasheq 'nexus 4 'pylon 14 'gateway 7 'warp-gate 7 'cybernetics-core 1
            'twilight-council 1 'templar-archive 1 'robotics-facility 1 'robotics-bay 1
            'stargate 1 'forge 1 'assimilator 6))
  (define inp-w55-storm-0ht
    (mk-step-input #:frame 11200 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 260 #:gas 240 #:supply-used 112 #:supply-cap 156
                   #:mineral-harvesters 44 #:gas-harvesters 14
                   #:ready-bldgs p-w55-ta-rdy
                   #:open-slots (hasheq 'warp-gate 6 'robotics-facility 1 'stargate 1 'templar-archive 1 'twilight-council 1 'forge 1 'worker 58)
                   #:units (hasheq 'probe 58 'zealot 12 'stalker 8 'colossus 1 'observer 1) ; 0 HTs, 0 Archons!
                   #:researched-upgrades '(warp-gate-research charge protoss-ground-weapons-1)
                   #:owm (mk-owm-summary #:frame 11200 #:enemy-race 'Terran #:confirmed-bases 3
                                         #:believed-army-sup 56 #:believed-army-val 3500
                                         #:known-units (hasheq 'marine 24 'marauder 12 'medivac 4))))
  (define upg-sc-w55-storm
    (score-candidate-upgrades inp-w55-storm-0ht (hasheq 'zealot 0.45 'colossus 0.35 'stalker 0.20)
                              #:enemy-dist ed-w55-pvt-bio))
  (check-true (> (hash-ref upg-sc-w55-storm 'psi-storm 0.0) 0.0)
              "w55-p0-1a1: Ready Templar Archive scores psi-storm > 0 with 0 HTs / 0 Archons & 0 HT comp-mix weight")
  (define st-w55-storm-now (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w55-storm-now #t)
  (define out-w55-storm-now (step-macro-engine! st-w55-storm-now inp-w55-storm-0ht))
  (check-true (orders-have-sym? (macro-step-output-orders out-w55-storm-now) 'psi-storm)
              "w55-p0-1a2: Ready Templar Archive with 0 HTs immediately starts psi-storm at T1-core ahead of Gateway/Robo/SG filler")
  (define st-w55-storm-resv (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w55-storm-resv #t)
  (define out-w55-storm-resv
    (step-macro-engine! st-w55-storm-resv
                        (struct-copy macro-step-input inp-w55-storm-0ht [minerals 140] [gas 160])))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w55-storm-resv) 'psi-storm)
                  (reservations-have-sym? (macro-step-output-reservations out-w55-storm-resv) 'psi-storm))
              "w55-p0-1a3: Ready Templar Archive at 140M/160G reserves psi-storm at T1-core ahead of filler spend")

  ;; (w55-p0-1b-bio) PvT Bio Core Discipline: 0 Void Rays vs pure Bio, Stalker decay, Charge + Splash priority (#5186458)
  (define inp-w55-pvt-bio-core
    (mk-step-input #:frame 11800 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 520 #:gas 360 #:supply-used 124 #:supply-cap 172
                   #:mineral-harvesters 46 #:gas-harvesters 14
                   #:ready-bldgs p-w55-ta-rdy
                   #:open-slots (hasheq 'warp-gate 6 'robotics-facility 1 'stargate 1 'twilight-council 1 'templar-archive 1 'worker 60)
                   #:units (hasheq 'probe 60 'stalker 12 'zealot 6 'colossus 1 'observer 1) ; 24 sup Stalkers > anti-drop coverage
                   #:researched-upgrades '(warp-gate-research psi-storm extended-thermal-lance)
                   #:owm (mk-owm-summary #:frame 11800 #:enemy-race 'Terran #:confirmed-bases 3
                                         #:believed-army-sup 56 #:believed-army-val 3500
                                         #:known-units (hasheq 'marine 24 'marauder 12 'medivac 4))))
  (define sc-w55-pvt-bio (score-candidate-combat-units inp-w55-pvt-bio-core ed-w55-pvt-bio))
  (define sc-w55-pvt-bio-charge
    (score-candidate-combat-units
     (struct-copy macro-step-input inp-w55-pvt-bio-core
                  [researched-upgrades '(warp-gate-research charge psi-storm extended-thermal-lance)])
     ed-w55-pvt-bio))
  (check-true (<= (hash-ref sc-w55-pvt-bio 'void-ray 0.0) 1e-6)
              "w55-p0-1b1: Pure Terran Bio (Marines+Marauders+Medivacs, 0 BC/cap-air) suppresses Void Ray score to 0.0")
  (check-true (and (> (hash-ref sc-w55-pvt-bio 'colossus 0.0) (hash-ref sc-w55-pvt-bio 'stalker 0.0))
                   (> (hash-ref sc-w55-pvt-bio 'archon 0.0) (hash-ref sc-w55-pvt-bio 'stalker 0.0))
                   (> (hash-ref sc-w55-pvt-bio 'high-templar 0.0) (hash-ref sc-w55-pvt-bio 'stalker 0.0))
                   (> (hash-ref sc-w55-pvt-bio-charge 'zealot 0.0) (hash-ref sc-w55-pvt-bio-charge 'stalker 0.0)))
              "w55-p0-1b2: Past anti-drop Stalker coverage vs Terran Bio, Colossus/Archon/HT & Charge Zealot outrank excess Stalkers")
  (define st-w55-pvt-bio (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w55-pvt-bio #t)
  (define out-w55-pvt-bio (step-macro-engine! st-w55-pvt-bio inp-w55-pvt-bio-core))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w55-pvt-bio) 'void-ray)
                   (reservations-have-sym? (macro-step-output-reservations out-w55-pvt-bio) 'void-ray))
               "w55-p0-1b3: PvT pure Bio with ready Stargate emits 0 Void Ray orders or reservations")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w55-pvt-bio) 'charge)
                  (reservations-have-sym? (macro-step-output-reservations out-w55-pvt-bio) 'charge))
              "w55-p0-1b4: PvT pure Bio with ready Twilight Council promptly unlocks Charge")

  ;; (w55-p0-1b-tank) PvT >= 8 Siege Tanks past 10:00 unlocks Stargate -> Fleet Beacon -> Tempest/Carrier wing (#5185902)
  (define ed-w55-pvt-10tanks
    (hasheq 'siege-tank-sieged 8.0 'siege-tank 2.0 'marine 18.0 'marauder 6.0 'viking-fighter 2.0))
  (define owm-w55-pvt-10tanks
    (mk-owm-summary #:frame 14600 #:enemy-race 'Terran #:confirmed-bases 4
                    #:believed-army-sup 64 #:believed-army-val 5100
                    #:known-units (hasheq 'siege-tank-sieged 8 'siege-tank 2 'marine 18 'marauder 6 'viking-fighter 2)))
  (define p-w55-no-sg-rdy
    (hasheq 'nexus 4 'pylon 16 'gateway 8 'warp-gate 8 'cybernetics-core 1
            'twilight-council 1 'templar-archive 1 'robotics-facility 2 'robotics-bay 1
            'forge 2 'assimilator 8))
  (define st-w55-pvt-sg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w55-pvt-sg #t)
  (define out-w55-pvt-sg
    (step-macro-engine!
     st-w55-pvt-sg
     (mk-step-input #:frame 14600 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 640 #:gas 420 #:supply-used 136 #:supply-cap 184
                    #:mineral-harvesters 50 #:gas-harvesters 18
                    #:ready-bldgs p-w55-no-sg-rdy
                    #:open-slots (hasheq 'warp-gate 8 'robotics-facility 2 'worker 68)
                    #:units (hasheq 'probe 68 'zealot 12 'immortal 4 'colossus 2 'high-templar 4 'archon 2)
                    #:researched-upgrades '(warp-gate-research charge blink psi-storm extended-thermal-lance
                                            protoss-ground-weapons-2 protoss-ground-armor-2)
                    #:owm owm-w55-pvt-10tanks)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w55-pvt-sg) 'stargate)
                  (reservations-have-sym? (macro-step-output-reservations out-w55-pvt-sg) 'stargate))
              "w55-p0-1b5: PvT >= 8 Siege Tanks past 10:00 promotes Stargate at T1-core for anti-Tank air wing")
  (define p-w55-fb-rdy (hash-set (hash-set (hash-set p-w55-no-sg-rdy 'nexus 5) 'stargate 2) 'fleet-beacon 1))
  (define inp-w55-pvt-cap-wing
    (mk-step-input #:frame 15200 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 960 #:gas 640 #:supply-used 138 #:supply-cap 188
                   #:mineral-harvesters 50 #:gas-harvesters 18
                   #:ready-bldgs p-w55-fb-rdy
                   #:open-slots (hasheq 'warp-gate 8 'robotics-facility 2 'stargate 2 'worker 68)
                   #:units (hasheq 'probe 68 'zealot 12 'immortal 4 'colossus 2 'high-templar 4 'archon 2 'observer 1)
                   #:researched-upgrades '(warp-gate-research charge blink psi-storm extended-thermal-lance
                                           protoss-ground-weapons-1 protoss-ground-weapons-2 protoss-ground-weapons-3
                                           protoss-ground-armor-1 protoss-ground-armor-2 protoss-ground-armor-3)
                   #:owm owm-w55-pvt-10tanks))
  (define sc-w55-pvt-wing-0 (score-candidate-combat-units inp-w55-pvt-cap-wing ed-w55-pvt-10tanks))
  (define sc-w55-pvt-wing-sat
    (score-candidate-combat-units
     (struct-copy macro-step-input inp-w55-pvt-cap-wing
                  [unit-counts (hasheq 'probe 68 'zealot 12 'immortal 4 'colossus 2 'tempest 6 'carrier 2)]) ; 36 sup capital wing
     ed-w55-pvt-10tanks))
  (check-true (> (+ (hash-ref sc-w55-pvt-wing-0 'tempest 0.0) (hash-ref sc-w55-pvt-wing-0 'carrier 0.0))
                 (* 1.5 (+ (hash-ref sc-w55-pvt-wing-sat 'tempest 0.0) (hash-ref sc-w55-pvt-wing-sat 'carrier 0.0))))
              "w55-p0-1b6: PvT anti-Tank Tempest/Carrier wing scores high at 0 ships and saturates smoothly at 36 supply")
  (define st-w55-pvt-wing (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w55-pvt-wing #t)
  (define out-w55-pvt-wing (step-macro-engine! st-w55-pvt-wing inp-w55-pvt-cap-wing))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w55-pvt-wing) 'tempest)
                  (orders-have-sym? (macro-step-output-orders out-w55-pvt-wing) 'carrier))
              "w55-p0-1b7: PvT >= 8 Siege Tanks past 10:00 with ready Stargate+FleetBeacon trains Tempest/Carrier wing")

  ;; (w55-p0-1c-zvt) ZvT >= 6 Siege Tanks past 9:00 escalates Hive->Spire->GreaterSpire & 6-8 BL + 3-4 Viper core (#5186613)
  (define owm-w55-zvt-8tanks
    (mk-owm-summary #:frame 13200 #:enemy-race 'Terran #:confirmed-bases 4
                    #:believed-army-sup 68 #:believed-army-val 4900
                    #:known-units (hasheq 'siege-tank-sieged 6 'siege-tank 2 'marine 20 'marauder 6 'medivac 4)))
  (define z-w55-lair-rdy
    (hasheq 'hatchery 4 'lair 1 'spawning-pool 1 'baneling-nest 1 'roach-warren 1
            'hydralisk-den 1 'evolution-chamber 2 'extractor 8))
  (define st-w55-zvt-tech (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w55-zvt-tech #t)
  (define out-w55-zvt-tech
    (step-macro-engine!
     st-w55-zvt-tech
     (mk-step-input #:frame 13200 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 580 #:gas 420 #:supply-used 132 #:supply-cap 184
                    #:larva-count 8 #:mineral-harvesters 48 #:gas-harvesters 18
                    #:ready-bldgs z-w55-lair-rdy
                    #:open-slots (hasheq 'larva 8 'hatchery 4 'worker 66)
                    #:units (hasheq 'drone 66 'queen 6 'hydralisk 14 'roach 8 'zergling 20 'overlord 20)
                    #:researched-upgrades '(metabolic-boost muscular-augments grooved-spines zerg-missile-weapons-1 zerg-ground-armors-1)
                    #:owm owm-w55-zvt-8tanks)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w55-zvt-tech) 'infestation-pit)
                  (orders-have-sym? (macro-step-output-orders out-w55-zvt-tech) 'spire)
                  (reservations-have-sym? (macro-step-output-reservations out-w55-zvt-tech) 'infestation-pit)
                  (reservations-have-sym? (macro-step-output-reservations out-w55-zvt-tech) 'spire))
              "w55-p0-1c1: ZvT >= 6 Siege Tanks past 9:00 promotes InfestationPit/Spire at T1-core")
  (define z-w55-gspire-rdy
    (hash-set (hash-set (hash-set z-w55-lair-rdy 'infestation-pit 1) 'hive 1) 'greater-spire 1))
  (define st-w55-zvt-bl (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w55-zvt-bl #t)
  (define out-w55-zvt-bl
    (step-macro-engine!
     st-w55-zvt-bl
     (mk-step-input #:frame 15600 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 720 #:gas 640 #:supply-used 148 #:supply-cap 200
                    #:larva-count 8 #:mineral-harvesters 48 #:gas-harvesters 18
                    #:ready-bldgs z-w55-gspire-rdy
                    #:open-slots (hasheq 'larva 8 'corruptor 2 'hatchery 4 'worker 66)
                    #:units (hasheq 'drone 66 'queen 6 'brood-lord 4 'viper 2 'corruptor 2 'hydralisk 10 'zergling 16 'overlord 22)
                    #:researched-upgrades '(metabolic-boost muscular-augments grooved-spines
                                            zerg-missile-weapons-2 zerg-ground-armors-2
                                            zerg-missile-weapons-3 zerg-ground-armors-3)
                    #:owm owm-w55-zvt-8tanks)))
  (define cm-w55-zvt-bl (macro-step-output-comp-mix out-w55-zvt-bl))
  (check-true (and (>= (hash-ref cm-w55-zvt-bl 'brood-lord 0.0) 0.24)
                   (>= (hash-ref cm-w55-zvt-bl 'viper 0.0) 0.09))
              "w55-p0-1c2: ZvT >= 6 Siege Tanks past 9:00 targets >= 24% Brood Lord + >= 9% Viper core mix")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w55-zvt-bl) 'brood-lord)
                  (orders-have-sym? (macro-step-output-orders out-w55-zvt-bl) 'viper)
                  (orders-have-sym? (macro-step-output-orders out-w55-zvt-bl) 'corruptor))
              "w55-p0-1c3: ZvT heavy Tanks at 4 BL / 2 Viper keeps scaling Brood Lord + Viper + Corruptor parents past 4 BL / 2 Viper")

  ;; (w55-p0-1c-hive3) Hive +3/+3 continuous chaining exempt from < 2 Ultralisk / < 2 Viper 500G hold
  (define z-w55-hive-evo-rdy
    (hasheq 'hatchery 5 'lair 1 'hive 1 'spawning-pool 1 'baneling-nest 1 'infestation-pit 1
            'ultralisk-cavern 1 'hydralisk-den 1 'spire 1 'evolution-chamber 2 'extractor 8))
  (define st-w55-hive3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w55-hive3 #t)
  (define out-w55-hive3
    (step-macro-engine!
     st-w55-hive3
     (mk-step-input #:frame 14200 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 420 #:gas 320 #:supply-used 136 #:supply-cap 184
                    #:larva-count 6 #:mineral-harvesters 48 #:gas-harvesters 18
                    #:ready-bldgs z-w55-hive-evo-rdy
                    #:open-slots (hasheq 'larva 6 'evolution-chamber 2 'hatchery 5 'worker 66)
                    #:units (hasheq 'drone 66 'queen 6 'zergling 28 'baneling 12 'hydralisk 14 'overlord 20 'overseer 2) ; 0 Ultralisks, 0 Vipers!
                    #:researched-upgrades '(metabolic-boost centrifical-hooks muscular-augments grooved-spines
                                            zerg-melee-weapons-1 zerg-melee-weapons-2
                                            zerg-ground-armor-1 zerg-ground-armor-2)
                    #:owm (mk-owm-summary #:frame 14200 #:enemy-race 'Terran #:confirmed-bases 4
                                          #:believed-army-sup 58 #:believed-army-val 3600
                                          #:known-units (hasheq 'marine 24 'marauder 10 'medivac 4 'siege-tank 2)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w55-hive3) 'zerg-melee-weapons-3)
                  (orders-have-sym? (macro-step-output-orders out-w55-hive3) 'zerg-ground-armor-3))
              "w55-p0-1c4: Ready Hive + completed +2 chains +3 Melee/Armor immediately at 320G even with 0 Ultralisks / 0 Vipers")

  ;; (w55-p0-1c-zvp) ZvP >= 3 Colossus/Tempest/VoidRay/Carrier Spire promotion + 1.5x Corruptor AA floor + low-gas escrow guard (#5185745)
  (define owm-w55-zvp-4col
    (mk-owm-summary #:frame 12800 #:enemy-race 'Protoss #:confirmed-bases 4
                    #:believed-army-sup 72 #:believed-army-val 5200
                    #:known-units (hasheq 'colossus 4 'stalker 14 'zealot 10))) ; 4 Colossi = 24 sup -> 1.5x = 36 sup (18 Corruptors)
  (define st-w55-zvp-spire (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w55-zvp-spire #t)
  (define out-w55-zvp-spire
    (step-macro-engine!
     st-w55-zvp-spire
     (mk-step-input #:frame 12800 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 520 #:gas 340 #:supply-used 124 #:supply-cap 176
                    #:larva-count 8 #:mineral-harvesters 48 #:gas-harvesters 16
                    #:ready-bldgs z-w55-lair-rdy ; 0 Spire
                    #:open-slots (hasheq 'larva 8 'hatchery 4 'worker 64)
                    #:units (hasheq 'drone 64 'queen 6 'hydralisk 14 'roach 10 'overlord 18)
                    #:researched-upgrades '(metabolic-boost muscular-augments grooved-spines zerg-missile-weapons-1)
                    #:owm owm-w55-zvp-4col)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w55-zvp-spire) 'spire)
                  (reservations-have-sym? (macro-step-output-reservations out-w55-zvp-spire) 'spire))
              "w55-p0-1c5: ZvP >= 3 Colossi promotes Spire at T1-core")
  (define z-w55-spire-rdy
    (hasheq 'hatchery 5 'lair 1 'spawning-pool 1 'baneling-nest 1 'roach-warren 1
            'hydralisk-den 1 'lurker-den 1 'spire 1 'evolution-chamber 2 'extractor 8))
  (define st-w55-zvp-cor (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w55-zvp-cor #t)
  (define out-w55-zvp-cor
    (step-macro-engine!
     st-w55-zvp-cor
     (mk-step-input #:frame 13400 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 640 #:gas 380 #:supply-used 132 #:supply-cap 184
                    #:larva-count 8 #:mineral-harvesters 48 #:gas-harvesters 16
                    #:ready-bldgs z-w55-spire-rdy
                    #:open-slots (hasheq 'larva 8 'hatchery 5 'worker 64)
                    #:units (hasheq 'drone 64 'queen 6 'corruptor 10 'lurker 2 'hydralisk 10 'roach 6 'overlord 20 'overseer 2) ; 20 sup Corruptors < 36 sup 1.5x floor
                    #:researched-upgrades '(metabolic-boost glial-reconstitution muscular-augments grooved-spines
                                            zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-ground-armor-1 zerg-ground-armor-2
                                            zerg-flyer-weapons-1 zerg-flyer-armor-1)
                    #:owm owm-w55-zvp-4col)))
  (check-true (orders-have-sym? (macro-step-output-orders out-w55-zvp-cor) 'corruptor)
              "w55-p0-1c6: ZvP vs 4 Colossi (24 sup -> 36 sup 1.5x floor) with 10 Corruptors & ready Spire+280G trains Corruptors")
  (define st-w55-zvp-lowg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w55-zvp-lowg #t)
  (define out-w55-zvp-lowg
    (step-macro-engine!
     st-w55-zvp-lowg
     (mk-step-input #:frame 13400 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 540 #:gas 45 #:supply-used 132 #:supply-cap 184
                    #:larva-count 8 #:mineral-harvesters 48 #:gas-harvesters 16
                    #:ready-bldgs z-w55-spire-rdy
                    #:open-slots (hasheq 'larva 8 'hatchery 4 'worker 64)
                    #:units (hasheq 'drone 64 'queen 6 'corruptor 6 'hydralisk 14 'roach 8 'overlord 20 'overseer 1)
                    #:researched-upgrades '(metabolic-boost muscular-augments grooved-spines zerg-missile-weapons-1 zerg-missile-weapons-2 zerg-ground-armor-1 zerg-ground-armor-2)
                    #:owm owm-w55-zvp-4col)))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w55-zvp-lowg) 'corruptor)
               "w55-p0-1c7: ZvP 1.5x Corruptor floor at 45G (< 75G) strictly respects corruptor-escrow-legal? (0 sav=corruptor lock)")

  ;; (w55-p1-4) TvT transport-only Medivac discount (0.0 when 0 enemy combat flyers) & 0.20 * ally_bio_sup Medivac floor (#5185274)
  (define ed-w55-tvt-med-only
    (hasheq 'siege-tank-sieged 6.0 'marine 24.0 'marauder 8.0 'medivac 6.0)) ; 0 enemy Vikings/Liberators/Banshees/BCs/Ravens
  (define t-w55-tvt-units
    (hasheq 'scv 60 'marine 40 'marauder 15 'siege-tank 4 'medivac 3 'viking-fighter 2)) ; 70 Bio sup -> 14.0 Medivac sup target (7 Medivacs)
  (define t-w55-tvt-rdy
    (hasheq 'orbital-command 5 'supply-depot 22 'barracks 7 'barracks-reactor 4 'barracks-techlab 3
            'factory 2 'factory-techlab 2 'starport 3 'starport-reactor 2 'starport-techlab 1
            'engineering-bay 2 'armory 2 'refinery 8))
  (define-values (vik-threat-w55-med _air-w55-med _col-w55-med _av-w55-med _naa-w55-med _rat-w55-med vik-cap-w55-med)
    (compute-terran-aa-parity-metrics ed-w55-tvt-med-only t-w55-tvt-units t-w55-tvt-rdy))
  (check-true (and (<= vik-threat-w55-med 1e-6) (<= vik-cap-w55-med 1e-6))
              "w55-p1-4a: TvT transport-only Medivacs with 0 enemy combat flyers discount strictly to 0.0 Viking threat/cap")
  (define st-w55-tvt-med (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w55-tvt-med #t)
  (define out-w55-tvt-med
    (step-macro-engine!
     st-w55-tvt-med
     (mk-step-input #:frame 13800 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 680 #:gas 380 #:supply-used 152 #:supply-cap 200
                    #:mineral-harvesters 46 #:gas-harvesters 14
                    #:ready-bldgs t-w55-tvt-rdy
                    #:open-slots (hasheq 'starport-reactor 4 'starport-techlab 1 'barracks-reactor 4 'barracks-techlab 3 'factory-techlab 2 'worker 60)
                    #:units t-w55-tvt-units
                    #:researched-upgrades '(stimpack combat-shield concussive-shells
                                            terran-infantry-weapons-1 terran-infantry-weapons-2 terran-infantry-weapons-3
                                            terran-infantry-armor-1 terran-infantry-armor-2 terran-infantry-armor-3
                                            terran-vehicle-weapons-1 terran-vehicle-weapons-2 terran-vehicle-weapons-3
                                            terran-ship-weapons-1 terran-ship-weapons-2 terran-ship-weapons-3
                                            terran-vehicle-and-ship-plating-1 terran-vehicle-and-ship-plating-2 terran-vehicle-and-ship-plating-3)
                    #:owm (mk-owm-summary #:frame 13800 #:enemy-race 'Terran #:confirmed-bases 4
                                          #:believed-army-sup 70 #:believed-army-val 4600
                                          #:known-units (hasheq 'siege-tank-sieged 6 'marine 24 'marauder 8 'medivac 6)))))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w55-tvt-med) 'viking-fighter)
                   (reservations-have-sym? (macro-step-output-reservations out-w55-tvt-med) 'viking-fighter))
               "w55-p1-4b: TvT vs Tanks+Bio+6 transport Medivacs (0 combat flyers) emits 0 Viking orders/reservations")
  (check-true (orders-have-sym? (macro-step-output-orders out-w55-tvt-med) 'medivac)
              "w55-p1-4c: TvT 70-supply Bio army at 3 Medivacs actively trains Medivacs toward 0.20 * ally_bio_sup floor (7 Medivacs)")
  ;; TvT WITH enemy Vikings + Tanks while Terran has 70 Bio supply and only 3 Medivacs (< 50% of 7-Medivac floor) + 6 Vikings:
  (define st-w55-tvt-interleave (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w55-tvt-interleave #t)
  (define out-w55-tvt-interleave
    (step-macro-engine!
     st-w55-tvt-interleave
     (mk-step-input #:frame 14400 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 560 #:gas 320 #:supply-used 160 #:supply-cap 200
                    #:mineral-harvesters 46 #:gas-harvesters 14
                    #:ready-bldgs t-w55-tvt-rdy
                    #:open-slots (hasheq 'starport-reactor 4 'starport-techlab 1 'barracks-reactor 4 'barracks-techlab 3 'factory-techlab 2 'worker 60)
                    #:units (hash-set t-w55-tvt-units 'viking-fighter 6)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells
                                            terran-infantry-weapons-1 terran-infantry-weapons-2 terran-infantry-weapons-3
                                            terran-infantry-armor-1 terran-infantry-armor-2 terran-infantry-armor-3
                                            terran-vehicle-weapons-1 terran-vehicle-weapons-2 terran-vehicle-weapons-3
                                            terran-vehicle-and-ship-plating-1 terran-vehicle-and-ship-plating-2 terran-vehicle-and-ship-plating-3)
                    #:owm (mk-owm-summary #:frame 14400 #:enemy-race 'Terran #:confirmed-bases 4 #:req-aa? #t
                                          #:believed-army-sup 78 #:believed-army-val 5200
                                          #:known-units (hasheq 'siege-tank-sieged 6 'marine 24 'marauder 8 'medivac 4 'viking-fighter 8)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-w55-tvt-interleave) 'medivac)
              "w55-p1-4d: TvT 70-Bio army at 3 Medivacs & 6 Vikings vs enemy Vikings+Tanks interleaves Medivac ahead of Viking starvation"))

;; -----------------------------------------------------------------------------
;; Wave 57 Regressions (`W57-P0-1`, `W57-P0-3`, `W57-P1-4`)
;; -----------------------------------------------------------------------------
(let ()
  ;; (W57-P0-1) Terran Anti-Capital-Air: Thor High-Impact Payload + Multi-Starport Reactor Viking Surge
  (define ed-w57-tempests
    (hasheq 'tempest 8.0 'stalker 8.0 'high-templar 2.0 'photon-cannon 4.0))
  (define in-w57-tvp-cap
    (mk-step-input #:frame 16800 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 420 #:gas 260 #:supply-used 130 #:supply-cap 200
                   #:mineral-harvesters 46 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'orbital-command 4 'supply-depot 20 'barracks 4 'barracks-reactor 3 'barracks-techlab 1
                                         'factory 2 'factory-techlab 2 'starport 3 'starport-reactor 3
                                         'armory 1 'engineering-bay 2 'refinery 8)
                   #:open-slots (hasheq 'factory-techlab 2 'starport-reactor 6 'barracks-reactor 6 'barracks-techlab 1 'worker 62)
                   #:units (hasheq 'scv 62 'marine 18 'marauder 6 'viking-fighter 6 'thor 0)
                   #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1 terran-vehicle-weapons-1)
                   #:owm (mk-owm-summary #:frame 16800 #:enemy-race 'Protoss #:confirmed-bases 4 #:req-aa? #t
                                         #:believed-army-sup 68 #:believed-army-val 5800
                                         #:known-units (hasheq 'tempest 8 'stalker 8 'high-templar 2)
                                         #:known-bldgs (hasheq 'nexus 4 'stargate 3 'fleet-beacon 1 'photon-cannon 4))))
  (define sc-w57-cap (score-candidate-combat-units in-w57-tvp-cap ed-w57-tempests #:m-rate-sec 34.0 #:g-rate-sec 14.0))
  (check-true (> (hash-ref sc-w57-cap 'thor 0.0) (hash-ref sc-w57-cap 'marine 0.0))
              "w57-p0-1a1: Terran vs 8 Tempests scores 11t HIP Thor strictly above Marine")
  (check-true (> (hash-ref sc-w57-cap 'thor 0.0) (hash-ref sc-w57-cap 'battlecruiser 0.0))
              "w57-p0-1a2: Terran vs 8 Tempests scores 11t HIP Thor strictly above Battlecruiser")
  (define mix-w57-cap
    (compute-target-comp-mix 'Terran sc-w57-cap ed-w57-tempests (hasheq 'marine 0.50 'marauder 0.25 'medivac 0.25)))
  (check-true (>= (+ (hash-ref mix-w57-cap 'thor 0.0) (hash-ref mix-w57-cap 'viking-fighter 0.0)) 0.50)
              (format "w57-p0-1a3: Terran comp-mix allocates >= 50% to Thor+Viking vs 8 Tempests (got ~a)"
                      (+ (hash-ref mix-w57-cap 'thor 0.0) (hash-ref mix-w57-cap 'viking-fighter 0.0))))
  (check-true (>= (hash-ref mix-w57-cap 'thor 0.0) 0.20)
              (format "w57-p0-1a4: Terran comp-mix allocates >= 20% to Thor vs 8 Tempests (got ~a)"
                      (hash-ref mix-w57-cap 'thor 0.0)))

  ;; Smooth Thor saturation: 10 live Thors (60 sup) decays Thor score vs 0 live Thors (no runaway monoball)
  (define in-w57-tvp-cap-sat
    (mk-step-input #:frame 16800 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 420 #:gas 260 #:supply-used 170 #:supply-cap 200
                   #:mineral-harvesters 46 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'orbital-command 4 'supply-depot 20 'barracks 4 'barracks-reactor 3 'barracks-techlab 1
                                         'factory 2 'factory-techlab 2 'starport 3 'starport-reactor 3
                                         'armory 1 'engineering-bay 2 'refinery 8)
                   #:units (hasheq 'scv 62 'marine 10 'viking-fighter 6 'thor 10)))
  (define sc-w57-cap-sat (score-candidate-combat-units in-w57-tvp-cap-sat ed-w57-tempests #:m-rate-sec 34.0 #:g-rate-sec 14.0))
  (check-true (< (hash-ref sc-w57-cap-sat 'thor 0.0) (* 0.85 (hash-ref sc-w57-cap 'thor 0.001)))
              "w57-p0-1a5: Thor score saturates smoothly once live Thor supply exceeds proportional capital-air target")

  ;; Missing Armory + FactoryTechLab vs 6 Tempests -> promotes Armory / FactoryTechLab at T1-core
  (define st-w57-armory (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w57-armory #t)
  (define out-w57-armory
    (step-macro-engine!
     st-w57-armory
     (mk-step-input #:frame 14200 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 380 #:gas 220 #:supply-used 110 #:supply-cap 160
                    #:mineral-harvesters 44 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 14 'barracks 4 'barracks-reactor 3 'barracks-techlab 1
                                          'factory 1 'starport 2 'starport-reactor 2 'engineering-bay 1 'refinery 6)
                    #:open-slots (hasheq 'factory 1 'starport-reactor 4 'barracks-reactor 6 'barracks-techlab 1 'worker 56)
                    #:units (hasheq 'scv 56 'marine 24 'marauder 8 'medivac 2 'viking-fighter 4)
                    #:researched-upgrades '(stimpack combat-shield)
                    #:owm (mk-owm-summary #:frame 14200 #:enemy-race 'Protoss #:confirmed-bases 3 #:req-aa? #t
                                          #:believed-army-sup 52 #:believed-army-val 4400
                                          #:known-units (hasheq 'tempest 6 'stalker 8)
                                          #:known-bldgs (hasheq 'nexus 3 'stargate 2 'fleet-beacon 1)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w57-armory) 'armory)
                  (reservations-have-sym? (macro-step-output-reservations out-w57-armory) 'armory))
              "w57-p0-1b1: Terran vs 6 Tempests missing Armory promotes Armory at T1-core")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w57-armory) 'factory-techlab)
                  (reservations-have-sym? (macro-step-output-reservations out-w57-armory) 'factory-techlab))
              "w57-p0-1b2: Terran vs 6 Tempests missing FactoryTechLab promotes FactoryTechLab at T1-core")

  ;; Ready Armory + open FactoryTechLab + open StarportReactor vs 8 Tempests -> trains Thor without Viking starvation
  (define in-w57-tvp-thor-train
    (mk-step-input #:frame 16800 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 480 #:gas 280 #:supply-used 130 #:supply-cap 200
                   #:mineral-harvesters 46 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'orbital-command 7 'supply-depot 20 'barracks 4 'barracks-reactor 3 'barracks-techlab 1
                                         'factory 3 'factory-techlab 3 'starport 3 'starport-reactor 3
                                         'armory 2 'engineering-bay 2 'ghost-academy 1 'missile-turret 6 'refinery 10)
                   #:open-slots (hasheq 'townhall-any 0 'armory 0 'engineering-bay 0
                                        'factory-techlab 3 'starport-reactor 6 'barracks-reactor 6 'barracks-techlab 1 'worker 62)
                   #:units (hasheq 'scv 62 'marine 18 'marauder 6 'medivac 4 'viking-fighter 6 'thor 0)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells terran-infantry-weapons-1 terran-infantry-armor-1
                                           terran-vehicle-weapons-1 terran-ship-weapons-1 terran-vehicle-and-ship-plating-1)
                   #:owm (mk-owm-summary #:frame 16800 #:enemy-race 'Protoss #:confirmed-bases 4 #:req-aa? #t
                                         #:believed-army-sup 68 #:believed-army-val 5800
                                         #:known-units (hasheq 'tempest 8 'stalker 8 'high-templar 2)
                                         #:known-bldgs (hasheq 'nexus 4 'stargate 3 'fleet-beacon 1 'photon-cannon 4))))
  (define st-w57-thor (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w57-thor #t)
  (define out-w57-thor (step-macro-engine! st-w57-thor in-w57-tvp-thor-train))
  (check-true (orders-have-sym? (macro-step-output-orders out-w57-thor) 'thor)
              "w57-p0-1c1: Ready Armory + open FactoryTechLab vs 8 Tempests immediately trains Thor (not starved by Vikings)")
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w57-thor) 'viking-fighter)
               "w57-p0-1c2: Viking escrow does not starve ready open FactoryTechLab Thor at >= 130G")

  ;; Infra scaling vs 6 Tempests on 4+ bases: scales Factories + Starports toward 2-3 each and pairs TechLab/Reactor addons
  (define st-w57-infra (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w57-infra #t)
  (define out-w57-infra
    (step-macro-engine!
     st-w57-infra
     (mk-step-input #:frame 15600 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 900 #:gas 500 #:supply-used 118 #:supply-cap 170
                    #:mineral-harvesters 48 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'orbital-command 7 'supply-depot 18 'barracks 4 'barracks-reactor 3 'barracks-techlab 1
                                          'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                          'armory 2 'engineering-bay 2 'ghost-academy 1 'missile-turret 6 'refinery 10)
                    #:open-slots (hasheq 'townhall-any 0 'armory 0 'engineering-bay 0
                                         'factory-techlab 0 'starport-reactor 0 'barracks-reactor 0 'barracks-techlab 0 'worker 64)
                    #:units (hasheq 'scv 64 'marine 20 'marauder 6 'medivac 4 'viking-fighter 4 'thor 1)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells terran-infantry-weapons-1 terran-infantry-armor-1
                                            terran-vehicle-weapons-1 terran-ship-weapons-1 terran-vehicle-and-ship-plating-1)
                    #:owm (mk-owm-summary #:frame 15600 #:enemy-race 'Protoss #:confirmed-bases 4 #:req-aa? #t
                                          #:believed-army-sup 60 #:believed-army-val 5200
                                          #:known-units (hasheq 'tempest 6 'stalker 8)
                                          #:known-bldgs (hasheq 'nexus 4 'stargate 3 'fleet-beacon 1)))))
  (check-true (and (or (orders-have-sym? (macro-step-output-orders out-w57-infra) 'factory)
                       (reservations-have-sym? (macro-step-output-reservations out-w57-infra) 'factory))
                   (or (orders-have-sym? (macro-step-output-orders out-w57-infra) 'starport)
                       (reservations-have-sym? (macro-step-output-reservations out-w57-infra) 'starport)))
              "w57-p0-1d1: 4+ base Terran with 1 Factory + 1 Starport vs 6 Tempests scales extra Factories & Starports")

  ;; Addon planner: 3 naked Factories + 3 naked Starports vs 6 Tempests commits FactoryTechLab + StarportReactor
  (define st-w57-addons (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w57-addons #t)
  (define out-w57-addons
    (step-macro-engine!
     st-w57-addons
     (mk-step-input #:frame 16200 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 640 #:gas 360 #:supply-used 120 #:supply-cap 170
                    #:mineral-harvesters 48 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'orbital-command 4 'supply-depot 16 'barracks 4 'barracks-reactor 3 'barracks-techlab 1
                                          'factory 3 'starport 3 'armory 1 'engineering-bay 2 'refinery 8)
                    #:open-slots (hasheq 'factory 3 'starport 3 'barracks-reactor 6 'barracks-techlab 1 'worker 64)
                    #:units (hasheq 'scv 64 'marine 20 'viking-fighter 4 'thor 1)
                    #:researched-upgrades '(stimpack combat-shield)
                    #:owm (mk-owm-summary #:frame 16200 #:enemy-race 'Protoss #:confirmed-bases 4 #:req-aa? #t
                                          #:believed-army-sup 60 #:believed-army-val 5200
                                          #:known-units (hasheq 'tempest 6 'stalker 8)
                                          #:known-bldgs (hasheq 'nexus 4 'stargate 3 'fleet-beacon 1)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-w57-addons) 'factory-techlab)
              "w57-p0-1d2: Terran vs 6 Tempests equips FactoryTechLab on naked Factories for nonstop Thors")
  (check-true (orders-have-sym? (macro-step-output-orders out-w57-addons) 'starport-reactor)
              "w57-p0-1d3: Terran vs 6 Tempests equips StarportReactor on naked Starports for concurrent Vikings")

  ;; (W57-P0-3) Early < 6:00 Anti-Mass-Reaper Response (>= 3 Confirmed Reapers)
  (define owm-w57-reapers
    (mk-owm-summary #:frame 3200 #:enemy-race 'Terran #:confirmed-bases 1
                    #:believed-army-sup 6 #:believed-army-val 500 #:imminent-sup 12
                    #:known-units (hasheq 'reaper 5)
                    #:known-bldgs (hasheq 'orbital-command 1 'barracks 3)))
  ;; Protoss missing CyberneticsCore at 2:22 (< 6:00) -> immediately builds CyberneticsCore at T0-survival
  (define st-w57-p-cc (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w57-p-cc #t)
  (define out-w57-p-cc
    (step-macro-engine!
     st-w57-p-cc
     (mk-step-input #:frame 3200 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 180 #:gas 60 #:supply-used 22 #:supply-cap 31
                    #:mineral-harvesters 15 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 1)
                    #:open-slots (hasheq 'gateway 1 'townhall-any 1 'worker 18)
                    #:units (hasheq 'probe 18 'zealot 1)
                    #:owm owm-w57-reapers)))
  (check-true (orders-have-sym? (macro-step-output-orders out-w57-p-cc) 'cybernetics-core)
              "w57-p0-3a: Protoss < 6:00 vs 5 Reapers missing CyberCore immediately builds CyberCore at T0-survival")

  ;; Protoss with ready CyberCore + 0 Batteries -> builds 1 mineral-line ShieldBattery + Stalker (no Zealot/greedy tech)
  (define st-w57-p-bat (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w57-p-bat #t)
  (define out-w57-p-bat
    (step-macro-engine!
     st-w57-p-bat
     (mk-step-input #:frame 5376 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 340 #:gas 150 #:supply-used 28 #:supply-cap 47
                    #:mineral-harvesters 18 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 3 'gateway 2 'cybernetics-core 1 'assimilator 2)
                    #:open-slots (hasheq 'gateway 2 'townhall-any 2 'worker 24)
                    #:units (hasheq 'probe 24 'stalker 1)
                    #:owm owm-w57-reapers)))
  (check-true (orders-have-sym? (macro-step-output-orders out-w57-p-bat) 'shield-battery)
              "w57-p0-3b1: Protoss < 6:00 vs 5 Reapers with ready CyberCore builds 1 mineral-line Shield Battery")
  (check-true (orders-have-sym? (macro-step-output-orders out-w57-p-bat) 'stalker)
              "w57-p0-3b2: Protoss < 6:00 vs 5 Reapers prioritizes continuous Stalker production")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w57-p-bat) 'zealot)
                   (orders-have-sym? (macro-step-output-orders out-w57-p-bat) 'stargate)
                   (orders-have-sym? (macro-step-output-orders out-w57-p-bat) 'robotics-facility))
               "w57-p0-3b3: Protoss < 6:00 vs 5 Reapers suppresses slow Zealots and greedy Stargate/Robo until covered")

  ;; Terran < 6:00 vs 5 Reapers -> scores Hellion/Cyclone/Marauder strictly above Marine & Banshee
  (define in-w57-t-rpr
    (mk-step-input #:frame 6048 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 280 #:gas 160 #:supply-used 34 #:supply-cap 47
                   #:mineral-harvesters 20 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'barracks-techlab 1
                                         'factory 1 'factory-techlab 1 'refinery 2)
                   #:open-slots (hasheq 'barracks-techlab 1 'factory-techlab 1 'worker 26)
                   #:units (hasheq 'scv 26 'marine 4)
                   #:owm owm-w57-reapers))
  (define sc-w57-t-rpr (score-candidate-combat-units in-w57-t-rpr (hasheq 'reaper 5.0)))
  (check-true (and (> (hash-ref sc-w57-t-rpr 'hellion 0.0) (hash-ref sc-w57-t-rpr 'marine 0.0))
                   (> (hash-ref sc-w57-t-rpr 'cyclone 0.0) (hash-ref sc-w57-t-rpr 'marine 0.0))
                   (> (hash-ref sc-w57-t-rpr 'marauder 0.0) (hash-ref sc-w57-t-rpr 'marine 0.0)))
              "w57-p0-3c: Terran < 6:00 vs 5 Reapers prioritizes Hellion/Cyclone/Marauder strictly above Marine")

  ;; Zerg < 6:00 vs 5 Reapers -> promotes Metabolic Boost at T0-survival & trains Queen/Ling/Roach
  (define st-w57-z-rpr (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w57-z-rpr #t)
  (define in-w57-z-rpr
    (mk-step-input #:frame 6048 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 340 #:gas 150 #:supply-used 30 #:supply-cap 44 #:larva-count 4
                   #:mineral-harvesters 20 #:gas-harvesters 3
                   #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 1)
                   #:open-slots (hasheq 'townhall-any 2 'larva 4 'spawning-pool 1 'worker 23)
                   #:units (hasheq 'drone 23 'queen 1 'zergling 4)
                   #:owm owm-w57-reapers))
  (define out-w57-z-rpr (step-macro-engine! st-w57-z-rpr in-w57-z-rpr))
  (check-true (orders-have-sym? (macro-step-output-orders out-w57-z-rpr) 'metabolic-boost)
              "w57-p0-3d1: Zerg < 6:00 vs 5 Reapers immediately promotes Metabolic Boost at T0-survival")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w57-z-rpr) 'queen)
                  (orders-have-sym? (macro-step-output-orders out-w57-z-rpr) 'zergling)
                  (orders-have-sym? (macro-step-output-orders out-w57-z-rpr) 'roach))
              "w57-p0-3d2: Zerg < 6:00 vs 5 Reapers trains Queen/Zergling/Roach home defenders")

  ;; (W57-P1-4) PvT Zero-Void-Ray vs Cyclone/Viking/WidowMine Mech & Tighter Non-Cloak Observer Cap
  (define ed-w57-cvw-mech
    (hasheq 'cyclone 8.0 'viking-fighter 10.0 'widow-mine-burrowed 12.0 'siege-tank-sieged 2.0))
  (define in-w57-pvt-cvw
    (mk-step-input #:frame 14800 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 640 #:gas 420 #:supply-used 124 #:supply-cap 180
                   #:mineral-harvesters 48 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'nexus 4 'pylon 16 'gateway 8 'warp-gate 8 'cybernetics-core 1
                                         'twilight-council 1 'robotics-facility 2 'robotics-bay 1
                                         'stargate 1 'templar-archive 1 'forge 2 'assimilator 8)
                   #:open-slots (hasheq 'stargate 1 'robotics-facility 2 'warp-gate 8 'worker 62)
                   #:units (hasheq 'probe 62 'stalker 12 'immortal 3 'zealot 6 'observer 2)
                   #:researched-upgrades '(warp-gate-research blink charge protoss-ground-weapons-1)
                   #:owm (mk-owm-summary #:frame 14800 #:enemy-race 'Terran #:confirmed-bases 4 #:req-aa? #t #:req-det? #t
                                         #:believed-army-sup 74 #:believed-army-val 5600
                                         #:known-units (hasheq 'cyclone 8 'viking-fighter 10 'widow-mine-burrowed 12 'siege-tank-sieged 2)
                                         #:known-bldgs (hasheq 'orbital-command 4 'factory 3 'starport 2))))
  (define sc-w57-cvw (score-candidate-combat-units in-w57-pvt-cvw ed-w57-cvw-mech #:m-rate-sec 34.0 #:g-rate-sec 14.0))
  (check-true (<= (hash-ref sc-w57-cvw 'void-ray 0.0) 1e-6)
              "w57-p1-4a1: PvT vs Terran Cyclone+Viking+WidowMine Mech (< 2 BCs) suppresses Void Ray score to 0.0")
  (define mix-w57-cvw
    (compute-target-comp-mix 'Protoss sc-w57-cvw ed-w57-cvw-mech (hasheq 'stalker 0.50 'immortal 0.30 'zealot 0.20)))
  (check-true (<= (hash-ref mix-w57-cvw 'void-ray 0.0) 1e-6)
              "w57-p1-4a2: PvT comp-mix allocates 0.0% to Void Ray vs Cyclone+Viking+WidowMine Mech")
  (check-true (>= (+ (hash-ref mix-w57-cvw 'immortal 0.0)
                     (hash-ref mix-w57-cvw 'stalker 0.0)
                     (hash-ref mix-w57-cvw 'disruptor 0.0)
                     (hash-ref mix-w57-cvw 'archon 0.0))
                  0.50)
              "w57-p1-4a3: PvT comp-mix favors Immortal+Stalker+Disruptor+Archon (>= 50%) vs Cyclone/Viking/Mine Mech")

  (define st-w57-cvw (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w57-cvw #t)
  (define out-w57-cvw (step-macro-engine! st-w57-cvw in-w57-pvt-cvw))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w57-cvw) 'void-ray)
                   (reservations-have-sym? (macro-step-output-reservations out-w57-cvw) 'void-ray))
               "w57-p1-4b: PvT with ready Stargate vs Cyclone+Viking+WidowMine Mech emits 0 Void Ray orders/reservations")

  ;; Negative control: >= 2 Battlecruisers retains positive Void Ray score
  (define sc-w57-bc-ctrl
    (score-candidate-combat-units in-w57-pvt-cvw (hasheq 'battlecruiser 3.0 'cyclone 4.0) #:m-rate-sec 34.0 #:g-rate-sec 14.0))
  (check-true (> (hash-ref sc-w57-bc-ctrl 'void-ray 0.0) 0.0)
              "w57-p1-4c: Negative control - PvT vs >= 2 Battlecruisers preserves positive Void Ray score")

  ;; Tighter Non-Cloak Observer Cap vs Widow-Mine-only Terran (0 Ghosts/Banshees/DTs/Lurkers) on 6 Nexuses
  (define ed-w57-mines-only
    (hasheq 'widow-mine-burrowed 16.0 'cyclone 8.0 'viking-fighter 10.0))
  (define rdy-w57-6n
    (hasheq 'nexus 6 'pylon 20 'gateway 10 'warp-gate 10 'cybernetics-core 1
            'robotics-facility 2 'robotics-bay 1 'twilight-council 1 'forge 2 'assimilator 10))
  (define in-w57-obs-mine
    (mk-step-input #:frame 18000 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 520 #:gas 340 #:supply-used 138 #:supply-cap 200
                   #:mineral-harvesters 50 #:gas-harvesters 16
                   #:ready-bldgs rdy-w57-6n
                   #:open-slots (hasheq 'robotics-facility 2 'warp-gate 10 'worker 66)
                   #:units (hasheq 'probe 66 'stalker 16 'immortal 4 'disruptor 2 'observer 2)
                   #:researched-upgrades '(warp-gate-research blink charge)
                   #:owm (mk-owm-summary #:frame 18000 #:enemy-race 'Terran #:confirmed-bases 5 #:req-det? #t
                                         #:believed-army-sup 76 #:believed-army-val 5800
                                         #:known-units (hasheq 'widow-mine-burrowed 16 'cyclone 8 'viking-fighter 10))))
  (define cap-w57-obs-mine
    (compute-mobile-detector-role-cap in-w57-obs-mine 0.90 ed-w57-mines-only))
  (check-true (<= cap-w57-obs-mine 2.0)
              (format "w57-p1-4d1: 6-Nexus Protoss vs Widow-Mine-only Terran (0 cloak) caps Observer role-cap <= 2.0 (got ~a)"
                      cap-w57-obs-mine))
  (define obs-val-0 (compute-marginal-detector-net-value in-w57-obs-mine #:enemy-dist ed-w57-mines-only #:n-det 0 #:cloak-risk 0.90))
  (define obs-val-1 (compute-marginal-detector-net-value in-w57-obs-mine #:enemy-dist ed-w57-mines-only #:n-det 1 #:cloak-risk 0.90))
  (define obs-val-2 (compute-marginal-detector-net-value in-w57-obs-mine #:enemy-dist ed-w57-mines-only #:n-det 2 #:cloak-risk 0.90))
  (check-true (and (> obs-val-0 0.0) (> obs-val-1 0.0))
              "w57-p1-4d2: Protoss vs Widow Mines still values Observers #1 and #2 positively")
  (check-true (< obs-val-2 0.0)
              (format "w57-p1-4d3: Protoss vs Widow-Mine-only Terran values 3rd Observer strictly negative (got ~a)"
                      obs-val-2))
  (define st-w57-obs (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w57-obs #t)
  (define out-w57-obs (step-macro-engine! st-w57-obs in-w57-obs-mine))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w57-obs) 'observer)
                   (reservations-have-sym? (macro-step-output-reservations out-w57-obs) 'observer))
               "w57-p1-4d4: Protoss with 2 live Observers vs Widow-Mine-only Terran emits 0 extra Observer orders"))

;; -----------------------------------------------------------------------------
;; Wave 58 Lane 3 Regressions: Brood Lord Morph Priority, Anti-Reaper/Cannon,
;; 3rd-Branch TA Parity Gate, PvP Zero-Void-Ray, Yamato BC Gate, Zerg Missile
;; vs Melee Upgrade Selection, & TvT Multi-Factory Tank Parity
;; -----------------------------------------------------------------------------
(let ()
  ;; (W58-P0-3B) Ready GreaterSpire + live Corruptor vs >= 8 Tanks commits/reserves Brood Lord ahead of Hydra/Corruptor
  (define z-w58-gspire-rdy
    (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1
            'infestation-pit 1 'greater-spire 1 'evolution-chamber 2 'extractor 8))
  (define owm-w58-14tanks
    (mk-owm-summary #:frame 16500 #:enemy-race 'Terran #:confirmed-bases 4
                    #:believed-army-sup 86 #:believed-army-val 6800
                    #:known-units (hasheq 'siege-tank-sieged 12 'siege-tank 4 'marine 16 'viking-fighter 4)
                    #:known-bldgs (hasheq 'orbital-command 4 'factory 5 'starport 2)))
  (define st-w58-bl1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w58-bl1 #t)
  (define out-w58-bl1
    (step-macro-engine!
     st-w58-bl1
     (mk-step-input #:frame 16500 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 220 #:gas 170 #:supply-used 132 #:supply-cap 180 #:larva-count 8
                    #:mineral-harvesters 48 #:gas-harvesters 18
                    #:ready-bldgs z-w58-gspire-rdy
                    #:open-slots (hasheq 'larva 8 'corruptor 3 'worker 66)
                    #:units (hasheq 'drone 66 'queen 5 'corruptor 3 'hydralisk 6 'zergling 12 'overlord 20)
                    #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments)
                    #:owm owm-w58-14tanks)))
  (check-true (orders-have-sym? (macro-step-output-orders out-w58-bl1) 'brood-lord)
              "w58-p0-3b1: Ready GreaterSpire + live Corruptors vs >= 8 Tanks immediately morphs Brood Lord at 220M/170G")
  (define st-w58-bl2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w58-bl2 #t)
  (define out-w58-bl2
    (step-macro-engine!
     st-w58-bl2
     (mk-step-input #:frame 16500 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 190 #:gas 115 #:supply-used 132 #:supply-cap 180 #:larva-count 8
                    #:mineral-harvesters 48 #:gas-harvesters 18
                    #:ready-bldgs z-w58-gspire-rdy
                    #:open-slots (hasheq 'larva 8 'corruptor 3 'worker 66)
                    #:units (hasheq 'drone 66 'queen 5 'corruptor 3 'hydralisk 6 'zergling 12 'overlord 20)
                    #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments)
                    #:owm owm-w58-14tanks)))
  (check-true (reservations-have-sym? (macro-step-output-reservations out-w58-bl2) 'brood-lord)
              "w58-p0-3b2: Ready GreaterSpire + live Corruptor at 115G places short T1-core Brood Lord reservation")
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w58-bl2) 'hydralisk)
                   (orders-have-sym? (macro-step-output-orders out-w58-bl2) 'corruptor))
               "w58-p0-3b3: Short Brood Lord gas guard blocks Hydralisk/Corruptor from draining 115G away from BL morph")
  (define inp-w58-h-decay
    (mk-step-input #:frame 16500 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 500 #:gas 400 #:supply-used 130 #:supply-cap 180 #:larva-count 6
                   #:mineral-harvesters 48 #:gas-harvesters 18 #:ready-bldgs z-w58-gspire-rdy
                   #:units (hasheq 'drone 66 'queen 5 'corruptor 4 'hydralisk 8 'overlord 20)))
  (define sc-w58-t4 (score-candidate-combat-units inp-w58-h-decay (hasheq 'siege-tank-sieged 4.0 'marine 16.0)))
  (define sc-w58-t16 (score-candidate-combat-units inp-w58-h-decay (hasheq 'siege-tank-sieged 16.0 'marine 16.0)))
  (check-true (< (hash-ref sc-w58-t16 'hydralisk 0.0) (* 0.72 (hash-ref sc-w58-t4 'hydralisk 1.0)))
              "w58-p0-3b4: >= 12 Siege Tanks smoothly decays Hydralisk weight (~0.55x) vs 4 Tanks")

  ;; (W58-P0-3C(i)) < 6:00 Mass-Reaper Protoss Gateway Surge + Robo/Nexus Block, Zerg Warren+Spine, Terran Anti-Cannon Tank Fast-Track
  (define owm-w58-rpr3
    (mk-owm-summary #:frame 4800 #:enemy-race 'Terran #:confirmed-bases 1
                    #:believed-army-sup 6 #:believed-army-val 450 #:imminent-sup 8
                    #:known-units (hasheq 'reaper 4) #:known-bldgs (hasheq 'orbital-command 1 'barracks 3)))
  (define inp-w58-p-rpr
    (mk-step-input #:frame 4800 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 420 #:gas 140 #:supply-used 24 #:supply-cap 39
                   #:mineral-harvesters 18 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'nexus 1 'pylon 3 'gateway 1 'cybernetics-core 1 'shield-battery 1 'assimilator 2)
                   #:open-slots (hasheq 'gateway 1 'townhall-any 1 'worker 24)
                   #:units (hasheq 'probe 24 'stalker 1) #:owm owm-w58-rpr3))
  (define ldg-w58-p-rpr (make-resource-ledger inp-w58-p-rpr))
  (ledger-reserve! ldg-w58-p-rpr (ledger-request 'nexus 'worker-expand 'T1-core 'expand 400 0 0 'worker 0.0 1 #f 'test-nat))
  (define st-w58-p-rpr (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w58-p-rpr #t)
  (void (run-counter-comp-solver! st-w58-p-rpr ldg-w58-p-rpr inp-w58-p-rpr #f
                                  (worker-expand-plan 'defend-rush 24 1 6.0 12.0 0.0 #f 0.0 #f)))
  (check-true (and (for/or ([r (in-list (ledger-committed-requests ldg-w58-p-rpr))]) (eq? (ledger-request-id r) 'gateway))
                   (not (for/or ([rv (in-list (resource-ledger-reservations ldg-w58-p-rpr))])
                          (memq (ledger-request-id (ledger-reservation-req rv)) '(nexus robotics-facility)))))
              "w58-p0-3c1a: Protoss < 6:00 vs >= 3 Reapers prunes Nexus/Robo escrow and builds 2nd Gateway")

  (define st-w58-z-rpr (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w58-z-rpr #t)
  (define out-w58-z-rpr
    (step-macro-engine!
     st-w58-z-rpr
     (mk-step-input #:frame 5200 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 420 #:gas 60 #:supply-used 28 #:supply-cap 44 #:larva-count 4
                    #:mineral-harvesters 18 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1)
                    #:open-slots (hasheq 'townhall-any 2 'larva 4 'worker 21)
                    #:units (hasheq 'drone 21 'queen 2 'zergling 8)
                    #:researched-upgrades '(metabolic-boost)
                    #:owm owm-w58-rpr3)))
  (check-true (and (orders-have-sym? (macro-step-output-orders out-w58-z-rpr) 'roach-warren)
                   (orders-have-sym? (macro-step-output-orders out-w58-z-rpr) 'spine-crawler))
              "w58-p0-3c1b: Zerg < 6:00 vs >= 3 Reapers promotes RoachWarren + mineral-line SpineCrawler")

  (define fp-w58-cannon
    (build-frame-perception
     4200
     (list (mk-fp-unit 1 'scv 32.0 32.0) (mk-fp-unit 2 'marine 36.0 32.0))
     (list (mk-fp-unit 10 'command-center 32.0 32.0) (mk-fp-unit 11 'barracks 36.0 35.0) (mk-fp-unit 12 'refinery 30.0 36.0))
     '() (list (mk-fp-unit 900 'photon-cannon 48.0 34.0) (mk-fp-unit 901 'pylon 50.0 34.0))
     #:race 'Terran #:minerals 300 #:vespene 140 #:supply-used 22 #:supply-cap 31))
  (define st-w58-t-can (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w58-t-can #t)
  (define out-w58-t-can
    (step-macro-engine!
     st-w58-t-can
     (mk-step-input #:frame 4200 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 300 #:gas 140 #:supply-used 22 #:supply-cap 31
                    #:mineral-harvesters 15 #:gas-harvesters 3
                    #:ready-bldgs (hasheq 'command-center 1 'supply-depot 2 'barracks 1 'refinery 1)
                    #:open-slots (hasheq 'barracks 1 'worker 18)
                    #:units (hasheq 'scv 18 'marine 3)
                    #:perception fp-w58-cannon
                    #:owm (mk-owm-summary #:frame 4200 #:enemy-race 'Protoss #:confirmed-bases 1
                                          #:believed-army-sup 4 #:believed-army-val 300
                                          #:known-bldgs (hasheq 'forge 1 'photon-cannon 1 'pylon 1)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w58-t-can) 'factory)
                  (reservations-have-sym? (macro-step-output-reservations out-w58-t-can) 'factory))
              "w58-p0-3c1c: Terran < 8:00 with proxy Photon Cannon near home fast-tracks Factory at T0-survival")

  ;; (W58-P0-3C(ii)) Gate 3rd Protoss tech branch (TemplarArchive) on >= 0.65x army parity during 4:00..7:30 (#5187317)
  (define owm-w58-pvz-flood
    (mk-owm-summary #:frame 7800 #:enemy-race 'Zerg #:confirmed-bases 3
                    #:believed-army-sup 42 #:believed-army-val 2600
                    #:known-units (hasheq 'roach 14 'hydralisk 8 'zergling 12)
                    #:known-bldgs (hasheq 'hatchery 3 'lair 1 'roach-warren 1 'hydralisk-den 1)))
  (define p-w58-2br-rdy
    (hasheq 'nexus 3 'pylon 8 'gateway 4 'warp-gate 4 'cybernetics-core 1
            'stargate 1 'twilight-council 1 'assimilator 6))
  (define st-w58-ta-hold (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w58-ta-hold #t)
  (define out-w58-ta-hold
    (step-macro-engine!
     st-w58-ta-hold
     (mk-step-input #:frame 7800 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 520 #:gas 460 #:supply-used 62 #:supply-cap 94
                    #:mineral-harvesters 36 #:gas-harvesters 12
                    #:ready-bldgs p-w58-2br-rdy
                    #:open-slots (hasheq 'warp-gate 4 'stargate 1 'worker 48)
                    #:units (hasheq 'probe 48 'stalker 4 'zealot 2) ; ~900 army val < 0.65 * 2600 (1690)
                    #:researched-upgrades '(warp-gate-research charge)
                    #:owm owm-w58-pvz-flood)))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w58-ta-hold) 'templar-archive)
                   (reservations-have-sym? (macro-step-output-reservations out-w58-ta-hold) 'templar-archive))
               "w58-p0-3c2a: Protoss at 5:48 with 2 tech branches and < 0.65x army holds TemplarArchive")
  ;; Preserve W55 unconditional ready-TemplarArchive -> PsiStorm even when army < 0.65x
  (define st-w58-ta-storm (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w58-ta-storm #t)
  (define out-w58-ta-storm
    (step-macro-engine!
     st-w58-ta-storm
     (mk-step-input #:frame 7800 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 420 #:gas 360 #:supply-used 62 #:supply-cap 94
                    #:mineral-harvesters 36 #:gas-harvesters 12
                    #:ready-bldgs (hash-set p-w58-2br-rdy 'templar-archive 1)
                    #:open-slots (hasheq 'warp-gate 4 'templar-archive 1 'worker 48)
                    #:units (hasheq 'probe 48 'stalker 4 'zealot 2)
                    #:researched-upgrades '(warp-gate-research charge)
                    #:owm owm-w58-pvz-flood)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w58-ta-storm) 'psi-storm)
                  (reservations-have-sym? (macro-step-output-reservations out-w58-ta-storm) 'psi-storm))
              "w58-p0-3c2b: Ready TemplarArchive still immediately promotes PsiStorm even at < 0.65x army")

  ;; (W58-P0-3C(iii)) PvP Zero-Void-Ray & Suppress Flux Vanes vs >= 4 Tempests or >= 12 Stalkers (#5185752)
  (define inp-w58-pvp-stk
    (mk-step-input #:frame 14500 #:race 'Protoss #:enemy-race 'Protoss
                   #:minerals 720 #:gas 560 #:supply-used 116 #:supply-cap 170
                   #:mineral-harvesters 44 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'nexus 4 'pylon 14 'gateway 8 'warp-gate 8 'cybernetics-core 1
                                         'twilight-council 1 'robotics-facility 2 'stargate 2 'fleet-beacon 1 'assimilator 8)
                   #:open-slots (hasheq 'stargate 2 'fleet-beacon 1 'robotics-facility 2 'warp-gate 8 'worker 60)
                   #:units (hasheq 'probe 60 'stalker 12 'immortal 3 'void-ray 2)
                   #:researched-upgrades '(warp-gate-research blink charge)
                   #:owm (mk-owm-summary #:frame 14500 #:enemy-race 'Protoss #:confirmed-bases 4 #:req-aa? #t
                                         #:believed-army-sup 68 #:believed-army-val 5200
                                         #:known-units (hasheq 'stalker 16 'tempest 4 'archon 2)
                                         #:known-bldgs (hasheq 'stargate 2 'fleet-beacon 1))))
  (define sc-w58-pvp-stk (score-candidate-combat-units inp-w58-pvp-stk (hasheq 'stalker 16.0 'tempest 4.0 'archon 2.0)))
  (check-true (<= (hash-ref sc-w58-pvp-stk 'void-ray 0.0) 1e-6)
              "w58-p0-3c3a: PvP vs >= 4 Tempests / >= 12 Stalkers zeroes Void Ray score to 0.0")
  (define st-w58-pvp-stk (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w58-pvp-stk #t)
  (define out-w58-pvp-stk (step-macro-engine! st-w58-pvp-stk inp-w58-pvp-stk))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w58-pvp-stk) 'void-ray)
                   (reservations-have-sym? (macro-step-output-reservations out-w58-pvp-stk) 'void-ray)
                   (orders-have-sym? (macro-step-output-orders out-w58-pvp-stk) 'flux-vanes)
                   (reservations-have-sym? (macro-step-output-reservations out-w58-pvp-stk) 'flux-vanes))
               "w58-p0-3c3b: PvP vs >= 4 Tempests / >= 12 Stalkers emits 0 Void Ray and 0 Flux Vanes orders/reservations")

  ;; (W58-P0-3C(iv)) Strictly gate weapon-refit (Yamato) on >= 1 live or building Battlecruiser (#5185242)
  (define t-w58-fc-rdy
    (hasheq 'orbital-command 4 'supply-depot 14 'barracks 6 'barracks-reactor 3 'barracks-techlab 3
            'factory 3 'factory-techlab 3 'starport 2 'starport-techlab 1 'starport-reactor 1
            'fusion-core 1 'engineering-bay 2 'armory 2 'refinery 6))
  (define owm-w58-tvt-fc
    (mk-owm-summary #:frame 14500 #:enemy-race 'Terran #:confirmed-bases 4
                    #:believed-army-sup 72 #:believed-army-val 5400
                    #:known-units (hasheq 'siege-tank-sieged 10 'marine 24 'viking-fighter 8)
                    #:known-bldgs (hasheq 'orbital-command 4 'factory 4 'starport 2)))
  (define st-w58-yam0 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w58-yam0 #t)
  (define out-w58-yam0
    (step-macro-engine!
     st-w58-yam0
     (mk-step-input #:frame 14500 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 720 #:gas 540 #:supply-used 136 #:supply-cap 186
                    #:mineral-harvesters 48 #:gas-harvesters 16
                    #:ready-bldgs t-w58-fc-rdy
                    #:open-slots (hasheq 'fusion-core 1 'starport-techlab 1 'factory-techlab 3 'worker 64)
                    #:units (hasheq 'scv 64 'marine 20 'siege-tank 8 'viking-fighter 8) ; 0 BCs!
                    #:researched-upgrades '(stimpack combat-shield)
                    #:owm owm-w58-tvt-fc)))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w58-yam0) 'weapon-refit)
                   (reservations-have-sym? (macro-step-output-reservations out-w58-yam0) 'weapon-refit))
               "w58-p0-3c4a: Ready FusionCore with 0 live/building Battlecruisers never researches weapon-refit")
  (define st-w58-yam1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w58-yam1 #t)
  (define out-w58-yam1
    (step-macro-engine!
     st-w58-yam1
     (mk-step-input #:frame 14500 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 720 #:gas 540 #:supply-used 142 #:supply-cap 186
                    #:mineral-harvesters 48 #:gas-harvesters 16
                    #:ready-bldgs t-w58-fc-rdy
                    #:open-slots (hasheq 'fusion-core 1 'starport-techlab 1 'factory-techlab 3 'worker 64)
                    #:units (hasheq 'scv 64 'marine 20 'siege-tank 8 'viking-fighter 8 'battlecruiser 1) ; 1 live BC!
                    #:researched-upgrades '(stimpack combat-shield)
                    #:owm owm-w58-tvt-fc)))
  (check-true (orders-have-sym? (macro-step-output-orders out-w58-yam1) 'weapon-refit)
              "w58-p0-3c4b: Ready FusionCore with >= 1 live Battlecruiser immediately researches weapon-refit")

  ;; (W58-P0-3C(v)) Zerg live Missile supply > Melee supply selects zerg-missile-weapons-* over zerg-melee-weapons-* (#5187318)
  (define st-w58-z-mis (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w58-z-mis #t)
  (define out-w58-z-mis
    (step-macro-engine!
     st-w58-z-mis
     (mk-step-input #:frame 10800 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 520 #:gas 420 #:supply-used 132 #:supply-cap 170 #:larva-count 4
                    #:mineral-harvesters 42 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'evolution-chamber 1 'extractor 6)
                    #:open-slots (hasheq 'larva 4 'evolution-chamber 1 'worker 54)
                    #:units (hasheq 'drone 54 'queen 4 'roach 21 'ravager 14 'hydralisk 7 'zergling 20 'overlord 18)
                    #:produced-units (hasheq 'zergling 120 'roach 24 'ravager 14 'hydralisk 8)
                    #:researched-upgrades '(metabolic-boost)
                    #:owm (mk-owm-summary #:frame 10800 #:enemy-race 'Protoss #:confirmed-bases 3
                                          #:believed-army-sup 60 #:believed-army-val 4400
                                          #:known-units (hasheq 'stalker 18 'immortal 4 'zealot 8)))))
  (check-true (and (orders-have-sym? (macro-step-output-orders out-w58-z-mis) 'zerg-missile-weapons-1)
                   (not (orders-have-sym? (macro-step-output-orders out-w58-z-mis) 'zerg-melee-weapons-1)))
              "w58-p0-3c5a: 21 Roaches+14 Ravagers+7 Hydras (98 sup) > 20 Lings (10 sup) researches zerg-missile-weapons-1 despite 120 cumulative Lings")
  (define st-w58-z-mel (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w58-z-mel #t)
  (define out-w58-z-mel
    (step-macro-engine!
     st-w58-z-mel
     (mk-step-input #:frame 9600 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 520 #:gas 420 #:supply-used 98 #:supply-cap 140 #:larva-count 4
                    #:mineral-harvesters 38 #:gas-harvesters 10
                    #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'baneling-nest 1
                                          'roach-warren 1 'evolution-chamber 1 'extractor 5)
                    #:open-slots (hasheq 'larva 4 'evolution-chamber 1 'worker 48)
                    #:units (hasheq 'drone 48 'queen 4 'zergling 44 'baneling 12 'roach 4 'overlord 14) ; 28 Melee > 8 Missile
                    #:produced-units (hasheq 'zergling 90 'baneling 16 'roach 4)
                    #:researched-upgrades '(metabolic-boost)
                    #:owm (mk-owm-summary #:frame 9600 #:enemy-race 'Protoss #:confirmed-bases 3
                                          #:believed-army-sup 44 #:believed-army-val 3200
                                          #:known-units (hasheq 'stalker 12 'zealot 10)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-w58-z-mel) 'zerg-melee-weapons-1)
              "w58-p0-3c5b: Negative control - 44 Zerglings+12 Banelings (28 sup) > 4 Roaches (8 sup) researches zerg-melee-weapons-1")

  ;; (W58-P1-4C) TvT Multi-Factory Tank Parity (>= 2 by 6:30 on >= 2b, 4 on >= 5b vs >= 12 Tanks + TechLabs) (#5185242)
  (define inp-w58-tvt-2b
    (mk-step-input #:frame 9000 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 420 #:gas 260 #:supply-used 64 #:supply-cap 86
                   #:mineral-harvesters 28 #:gas-harvesters 8
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 8 'barracks 3 'barracks-techlab 1
                                         'barracks-reactor 2 'factory 1 'factory-techlab 1 'starport 1 'refinery 3)
                   #:open-slots (hasheq 'worker 36 'townhall-any 2)
                   #:units (hasheq 'scv 36 'marine 14 'siege-tank 3 'viking-fighter 2)
                   #:owm (mk-owm-summary #:frame 9000 #:enemy-race 'Terran #:confirmed-bases 2
                                         #:believed-army-sup 36 #:believed-army-val 2800
                                         #:known-units (hasheq 'siege-tank-sieged 4 'marine 12 'viking-fighter 4))))
  (define ldg-w58-tvt-2b (make-resource-ledger inp-w58-tvt-2b))
  (run-infra-scaler! ldg-w58-tvt-2b inp-w58-tvt-2b #f
                     (worker-expand-plan 'macro-expand 44 2 24.0 36.0 1.0 #t 0.0 #f)
                     (hasheq 'marine 0.35 'siege-tank 0.35 'viking-fighter 0.20 'medivac 0.10))
  (check-true (for/or ([r (in-list (ledger-committed-requests ldg-w58-tvt-2b))])
                (eq? (ledger-request-id r) 'factory))
              "w58-p1-4c1: 2-base TvT at 6:41 vs 4 Siege Tanks scales 1 -> 2 Factories")
  (define inp-w58-tvt-5b
    (mk-step-input #:frame 18000 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 520 #:gas 360 #:supply-used 148 #:supply-cap 200
                   #:mineral-harvesters 50 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'orbital-command 4 'planetary-fortress 1 'supply-depot 20
                                         'barracks 8 'barracks-reactor 4 'barracks-techlab 4
                                         'factory 3 'factory-techlab 3 'starport 2 'starport-reactor 1
                                         'starport-techlab 1 'refinery 8 'armory 2 'engineering-bay 2)
                   #:open-slots (hasheq 'worker 68 'townhall-any 5)
                   #:units (hasheq 'scv 68 'marine 20 'siege-tank 10 'viking-fighter 10)
                   #:owm (mk-owm-summary #:frame 18000 #:enemy-race 'Terran #:confirmed-bases 4
                                         #:believed-army-sup 92 #:believed-army-val 7200
                                         #:known-units (hasheq 'siege-tank-sieged 14 'marine 18 'viking-fighter 10))))
  (define ldg-w58-tvt-5b (make-resource-ledger inp-w58-tvt-5b))
  (define addon-w58-tvt-5b
    (run-infra-scaler! ldg-w58-tvt-5b inp-w58-tvt-5b #f
                       (worker-expand-plan 'macro-expand 68 5 45.0 68.0 1.0 #t 0.0 #f)
                       (hasheq 'marine 0.25 'siege-tank 0.40 'viking-fighter 0.25 'medivac 0.10)))
  (check-true (and (for/or ([r (in-list (ledger-committed-requests ldg-w58-tvt-5b))])
                     (eq? (ledger-request-id r) 'factory))
                   (>= (hash-ref addon-w58-tvt-5b 'factory-techlab 0) 3))
              "w58-p1-4c2: 5-base TvT vs 14 Siege Tanks scales 3 -> 4 Factories with >= 3 Factory TechLabs"))

;; =============================================================================
;; Wave 59 P0-2: ZvP Blink-Stalker+Colossus Lurker/Hive Escalation, Zerg Hydra &
;; Lurker Upgrade Promotion, ZvT Roach-vs-Tank Mass Decay, & PvT Void Ray
;; Suppression vs BC + Thor/Viking/CVW Mech
;; =============================================================================
(let ()
  ;; (W59-P0-2A) ZvP >= 12 Blink Stalkers + Colossi (`theta-splash >= 0.15`) unlocks LurkerDen -> InfestationPit -> Hive (#5185751)
  (define owm-w59-zvp-bs-col
    (mk-owm-summary #:frame 11200 #:enemy-race 'Protoss #:confirmed-bases 3
                    #:believed-army-sup 58 #:believed-army-val 4400
                    #:known-units (hasheq 'stalker 14 'colossus 2 'immortal 2 'zealot 6)
                    #:known-bldgs (hasheq 'nexus 3 'gateway 8 'twilight-council 1
                                          'robotics-facility 1 'robotics-bay 1)))
  (define st-w59-2a1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w59-2a1 #t)
  (define out-w59-2a1
    (step-macro-engine!
     st-w59-2a1
     (mk-step-input #:frame 11200 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 540 #:gas 360 #:supply-used 98 #:supply-cap 140 #:larva-count 5
                    #:mineral-harvesters 34 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'extractor 5)
                    #:open-slots (hasheq 'larva 5 'worker 46 'townhall-any 3)
                    #:units (hasheq 'drone 46 'queen 4 'roach 10 'ravager 4 'hydralisk 8 'overlord 14)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution)
                    #:owm owm-w59-zvp-bs-col)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w59-2a1) 'lurker-den)
                  (reservations-have-sym? (macro-step-output-reservations out-w59-2a1) 'lurker-den))
              "w59-p0-2a1: ZvP vs 14 Blink Stalkers + 2 Colossi (theta-splash >= 0.15) still promotes Lurker Den on 3 bases / 46w")

  (define st-w59-2a2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w59-2a2 #t)
  (define out-w59-2a2
    (step-macro-engine!
     st-w59-2a2
     (mk-step-input #:frame 12400 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 560 #:gas 380 #:supply-used 112 #:supply-cap 154 #:larva-count 5
                    #:mineral-harvesters 34 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'lurker-den 1 'extractor 6)
                    #:open-slots (hasheq 'larva 5 'worker 46 'townhall-any 3 'hydralisk 8)
                    #:units (hasheq 'drone 46 'queen 4 'roach 8 'ravager 4 'hydralisk 8 'lurker 4 'overlord 16)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines muscular-augments)
                    #:owm owm-w59-zvp-bs-col)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w59-2a2) 'infestation-pit)
                  (reservations-have-sym? (macro-step-output-reservations out-w59-2a2) 'infestation-pit))
              "w59-p0-2a2: ZvP with ready Lurker Den on 3 bases / 46w vs Blink Stalkers + Colossi chains Infestation Pit")

  (define st-w59-2a3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w59-2a3 #t)
  (define out-w59-2a3
    (step-macro-engine!
     st-w59-2a3
     (mk-step-input #:frame 13000 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 580 #:gas 400 #:supply-used 116 #:supply-cap 154 #:larva-count 5
                    #:mineral-harvesters 34 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'lurker-den 1 'infestation-pit 1 'extractor 6)
                    #:open-slots (hasheq 'larva 5 'worker 46 'townhall-any 3 'lair 1 'hydralisk 8)
                    #:units (hasheq 'drone 46 'queen 4 'roach 8 'ravager 4 'hydralisk 8 'lurker 5 'overlord 16)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines muscular-augments)
                    #:owm owm-w59-zvp-bs-col)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w59-2a3) 'hive)
                  (reservations-have-sym? (macro-step-output-reservations out-w59-2a3) 'hive))
              "w59-p0-2a3: ZvP with ready Lurker Den + Infestation Pit on 3 bases / 46w chains Hive without waiting for 4b/60w")

  ;; (W59-P0-2B) Hydra upgrades at >= 2 live / >= 4 produced Hydras (exempt from Evo starvation),
  ;;             and unconditional Hive+LurkerDen -> Seismic Spines / Adaptive Talons at T1-core (#5185751/#5187910)
  (define owm-w59-2b-zvp
    (mk-owm-summary #:frame 9800 #:enemy-race 'Protoss #:confirmed-bases 3
                    #:believed-army-sup 42 #:believed-army-val 3000
                    #:known-units (hasheq 'stalker 10 'immortal 2 'zealot 8)
                    #:known-bldgs (hasheq 'nexus 3 'gateway 6 'twilight-council 1 'robotics-facility 1)))
  (define inp-w59-2b-hydra2
    (mk-step-input #:frame 9800 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 460 #:gas 320 #:supply-used 84 #:supply-cap 118 #:larva-count 4
                   #:mineral-harvesters 32 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'roach-warren 1
                                         'baneling-nest 1 'hydralisk-den 1 'lurker-den 1
                                         'evolution-chamber 1 'extractor 5)
                   #:open-slots (hasheq 'larva 4 'worker 44 'hydralisk-den 1 'evolution-chamber 1)
                   #:units (hasheq 'drone 44 'queen 4 'roach 10 'hydralisk 2 'lurker 1 'overlord 12) ; only 2 live Hydras, < 50w, open Evo!
                   #:produced-units (hasheq 'roach 16 'hydralisk 2)
                   #:researched-upgrades '(metabolic-boost glial-reconstitution)
                   #:owm owm-w59-2b-zvp))
  (define roi-w59-2b-h2
    (score-candidate-upgrades inp-w59-2b-hydra2
                              (hasheq 'roach 0.30 'ravager 0.25 'hydralisk 0.25 'lurker 0.20)
                              #:enemy-dist (hasheq 'stalker 10.0 'immortal 2.0 'zealot 8.0)
                              #:m-rate-sec 32.0
                              #:g-rate-sec 12.0))
  (check-true (and (>= (hash-ref roi-w59-2b-h2 'grooved-spines -1000.0) 200.0)
                   (>= (hash-ref roi-w59-2b-h2 'muscular-augments -1000.0) 180.0)
                   (> (hash-ref roi-w59-2b-h2 'grooved-spines -1000.0)
                      (hash-ref roi-w59-2b-h2 'muscular-augments -1000.0)))
              "w59-p0-2b1a: >= 2 live Hydralisks yields high positive net ROI for Grooved Spines > Muscular Augments")
  (define st-w59-2b1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w59-2b1 #t)
  (define out-w59-2b1 (step-macro-engine! st-w59-2b1 inp-w59-2b-hydra2))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w59-2b1) 'grooved-spines)
                  (orders-have-sym? (macro-step-output-orders out-w59-2b1) 'muscular-augments)
                  (reservations-have-sym? (macro-step-output-reservations out-w59-2b1) 'grooved-spines)
                  (reservations-have-sym? (macro-step-output-reservations out-w59-2b1) 'muscular-augments))
              "w59-p0-2b1b: 2 live Hydras at 44w with open Evolution Chamber schedules Hydra upgrade without Evo starvation")

  (define st-w59-2b2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w59-2b2 #t)
  (define out-w59-2b2
    (step-macro-engine!
     st-w59-2b2
     (mk-step-input #:frame 10400 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 460 #:gas 320 #:supply-used 76 #:supply-cap 118 #:larva-count 4
                    #:mineral-harvesters 32 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'evolution-chamber 1 'extractor 5)
                    #:open-slots (hasheq 'larva 4 'worker 44 'hydralisk-den 1 'evolution-chamber 1)
                    #:units (hasheq 'drone 44 'queen 4 'roach 10 'overlord 12) ; 0 live Hydras after skirmish
                    #:produced-units (hasheq 'roach 18 'hydralisk 5) ; >= 4 produced Hydras survives attrition!
                    #:researched-upgrades '(metabolic-boost glial-reconstitution)
                    #:owm owm-w59-2b-zvp)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w59-2b2) 'grooved-spines)
                  (orders-have-sym? (macro-step-output-orders out-w59-2b2) 'muscular-augments)
                  (reservations-have-sym? (macro-step-output-reservations out-w59-2b2) 'grooved-spines)
                  (reservations-have-sym? (macro-step-output-reservations out-w59-2b2) 'muscular-augments))
              "w59-p0-2b2: 0 live Hydras with >= 4 produced Hydralisks still schedules Grooved Spines / Muscular Augments")

  (define st-w59-2b3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w59-2b3 #t)
  (define out-w59-2b3
    (step-macro-engine!
     st-w59-2b3
     (mk-step-input #:frame 14200 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 340 #:gas 260 #:supply-used 70 #:supply-cap 110 #:larva-count 3
                    #:mineral-harvesters 22 #:gas-harvesters 10
                    #:ready-bldgs (hasheq 'hive 1 'hatchery 1 'spawning-pool 1 'hydralisk-den 1
                                          'lurker-den 1 'infestation-pit 1 'extractor 4)
                    #:open-slots (hasheq 'larva 3 'worker 32 'lurker-den 1 'hydralisk 4)
                    #:units (hasheq 'drone 32 'queen 3 'hydralisk 4 'lurker 3 'overlord 12) ; low-worker defensive Lurker hold!
                    #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments)
                    #:owm (mk-owm-summary #:frame 14200 #:enemy-race 'Protoss #:confirmed-bases 3
                                          #:believed-army-sup 46 #:believed-army-val 3400 #:imminent-sup 18
                                          #:known-units (hasheq 'stalker 12 'immortal 3 'zealot 6 'high-templar 2)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w59-2b3) 'seismic-spines)
                  (reservations-have-sym? (macro-step-output-reservations out-w59-2b3) 'seismic-spines))
              "w59-p0-2b3: Ready Hive + Lurker Den with >= 2 live Lurkers promotes Seismic Spines at T1-core even on 32w defensive hold")

  ;; (W59-P0-2C) ZvT Roach-vs-Tank Mass Decay (>= 8 Siege Tanks with higher tech unlocked, preserving Hatch/<8 Tank defense) (#5188704)
  (define inp-w59-2c-lair
    (mk-step-input #:frame 13440 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 520 #:gas 360 #:supply-used 118 #:supply-cap 160 #:larva-count 5
                   #:mineral-harvesters 44 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'hive 1 'hatchery 3 'spawning-pool 1 'roach-warren 1
                                         'hydralisk-den 1 'lurker-den 1 'infestation-pit 1 'spire 1 'greater-spire 1 'extractor 8)
                   #:units (hasheq 'drone 60 'queen 4 'roach 10 'ravager 4 'hydralisk 8 'corruptor 6 'overlord 18)))
  (define dist-w59-2c-4t  (hasheq 'siege-tank-sieged 4.0 'marine 16.0 'medivac 3.0))
  (define dist-w59-2c-12t (hasheq 'siege-tank-sieged 10.0 'siege-tank 2.0 'marine 16.0 'medivac 3.0))
  (define sc-w59-2c-4t  (score-candidate-combat-units inp-w59-2c-lair dist-w59-2c-4t))
  (define sc-w59-2c-12t (score-candidate-combat-units inp-w59-2c-lair dist-w59-2c-12t))
  (check-true (< (hash-ref sc-w59-2c-12t 'roach 0.0)
                 (* 0.55 (hash-ref sc-w59-2c-4t 'roach 1.0)))
              "w59-p0-2c1: ZvT with Hive/Spire/LurkerDen vs 12 Siege Tanks decays Roach score < 0.55x of 4-Tank baseline")
  (check-true (and (> (hash-ref sc-w59-2c-12t 'ravager 0.0) (hash-ref sc-w59-2c-12t 'roach 0.0))
                   (> (hash-ref sc-w59-2c-12t 'brood-lord 0.0) (hash-ref sc-w59-2c-12t 'roach 0.0)))
              "w59-p0-2c2: Against 12 Siege Tanks, Ravager and Brood Lord score strictly above decayed Roach")
  (define inp-w59-2c-hatch
    (mk-step-input #:frame 7200 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 400 #:gas 180 #:supply-used 60 #:supply-cap 86 #:larva-count 4
                   #:mineral-harvesters 30 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1 'extractor 3)
                   #:units (hasheq 'drone 36 'queen 4 'roach 10 'zergling 12 'overlord 10)))
  (define sc-w59-2c-hatch (score-candidate-combat-units inp-w59-2c-hatch dist-w59-2c-12t))
  (check-true (> (hash-ref sc-w59-2c-hatch 'roach 0.0)
                 (* 1.40 (hash-ref sc-w59-2c-12t 'roach 0.0)))
              "w59-p0-2c3: Negative control - Hatchery-only Zerg (no higher anti-Tank tech) preserves early Roach viability")

  ;; (W59-P0-2D) PvT Void Ray Suppression vs BC + Thor/Viking/CVW Mech (preserving pure early BC VoidRay response) (#5185284)
  (define dist-w59-bc-thor (hasheq 'battlecruiser 2.0 'thor 3.0 'viking-fighter 4.0 'siege-tank-sieged 4.0))
  (define dist-w59-bc-vik  (hasheq 'battlecruiser 2.0 'viking-fighter 8.0 'cyclone 2.0 'hellion 4.0))
  (define dist-w59-bc-pure (hasheq 'battlecruiser 2.0 'marine 8.0 'siege-tank 2.0))
  (define inp-w59-2d-thor
    (mk-step-input #:frame 15600 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 820 #:gas 640 #:supply-used 132 #:supply-cap 186
                   #:mineral-harvesters 46 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'nexus 4 'pylon 16 'gateway 8 'warp-gate 8 'cybernetics-core 1
                                         'twilight-council 1 'templar-archive 1 'stargate 2 'fleet-beacon 1 'assimilator 8)
                   #:open-slots (hasheq 'stargate 2 'fleet-beacon 1 'warp-gate 8 'worker 62)
                   #:units (hasheq 'probe 62 'stalker 14 'tempest 2 'archon 2 'void-ray 1)
                   #:researched-upgrades '(warp-gate-research blink charge psi-storm)
                   #:owm (mk-owm-summary #:frame 15600 #:enemy-race 'Terran #:confirmed-bases 4 #:req-aa? #t
                                         #:believed-army-sup 78 #:believed-army-val 6200
                                         #:known-units (hasheq 'battlecruiser 2 'thor 3 'viking-fighter 4 'siege-tank-sieged 4)
                                         #:known-bldgs (hasheq 'orbital-command 4 'factory 3 'starport 2 'fusion-core 1))))
  (define sc-w59-2d-thor (score-candidate-combat-units inp-w59-2d-thor dist-w59-bc-thor))
  (define mix-w59-2d-thor (compute-target-comp-mix 'Protoss sc-w59-2d-thor dist-w59-bc-thor (hasheq)))
  (check-true (and (<= (hash-ref sc-w59-2d-thor 'void-ray 0.0) 1e-6)
                   (<= (hash-ref mix-w59-2d-thor 'void-ray 0.0) 1e-6)
                   (> (hash-ref mix-w59-2d-thor 'tempest 0.0) 0.10)
                   (> (hash-ref mix-w59-2d-thor 'stalker 0.0) 0.10))
              "w59-p0-2d1a: PvT vs 2 BCs + 3 Thors + 4 Vikings zeroes Void Ray score/mix and routes AA to Tempest+Stalker")
  (define st-w59-2d-thor (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w59-2d-thor #t)
  (define out-w59-2d-thor (step-macro-engine! st-w59-2d-thor inp-w59-2d-thor))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w59-2d-thor) 'void-ray)
                   (reservations-have-sym? (macro-step-output-reservations out-w59-2d-thor) 'void-ray)
                   (orders-have-sym? (macro-step-output-orders out-w59-2d-thor) 'flux-vanes)
                   (reservations-have-sym? (macro-step-output-reservations out-w59-2d-thor) 'flux-vanes))
               "w59-p0-2d1b: PvT vs 2 BCs + 3 Thors emits 0 Void Ray and 0 Flux Vanes orders/reservations")
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w59-2d-thor) 'tempest)
                  (reservations-have-sym? (macro-step-output-reservations out-w59-2d-thor) 'tempest))
              "w59-p0-2d1c: PvT vs 2 BCs + 3 Thors routes ready Stargate+FleetBeacon output to Tempest")

  (define sc-w59-2d-vik (score-candidate-combat-units inp-w59-2d-thor dist-w59-bc-vik))
  (check-true (<= (hash-ref sc-w59-2d-vik 'void-ray 0.0) 1e-6)
              "w59-p0-2d2a: PvT vs 2 BCs + 8 Vikings zeroes Void Ray score to 0.0")
  ;; Stargate ready (no Fleet Beacon yet) vs 2 BCs + 8 Vikings must NOT treat suppressed VoidRay as ready AA -> promotes FleetBeacon!
  (define st-w59-2d-fb (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w59-2d-fb #t)
  (define out-w59-2d-fb
    (step-macro-engine!
     st-w59-2d-fb
     (mk-step-input #:frame 14400 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 640 #:gas 480 #:supply-used 108 #:supply-cap 154
                    #:mineral-harvesters 40 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 12 'gateway 6 'warp-gate 6 'cybernetics-core 1
                                          'twilight-council 1 'stargate 2 'assimilator 6)
                    #:open-slots (hasheq 'stargate 2 'warp-gate 6 'worker 54)
                    #:units (hasheq 'probe 54 'stalker 14 'zealot 6)
                    #:researched-upgrades '(warp-gate-research blink charge)
                    #:owm (mk-owm-summary #:frame 14400 #:enemy-race 'Terran #:confirmed-bases 3 #:req-aa? #t
                                          #:believed-army-sup 64 #:believed-army-val 5000
                                          #:known-units (hasheq 'battlecruiser 2 'viking-fighter 8 'cyclone 2)
                                          #:known-bldgs (hasheq 'orbital-command 3 'factory 2 'starport 2 'fusion-core 1)))))
  (check-true (and (or (orders-have-sym? (macro-step-output-orders out-w59-2d-fb) 'fleet-beacon)
                       (reservations-have-sym? (macro-step-output-reservations out-w59-2d-fb) 'fleet-beacon))
                   (not (orders-have-sym? (macro-step-output-orders out-w59-2d-fb) 'void-ray)))
              "w59-p0-2d2b: PvT vs 2 BCs + 8 Vikings chains Fleet Beacon for Tempest instead of training suppressed Void Rays")

  ;; Negative control: Pure early 2 BCs (0 Thors, 0 Vikings, 0 CVW) preserves Void Ray anti-BC priority
  (define sc-w59-2d-pure (score-candidate-combat-units inp-w59-2d-thor dist-w59-bc-pure))
  (define mix-w59-2d-pure (compute-target-comp-mix 'Protoss sc-w59-2d-pure dist-w59-bc-pure (hasheq)))
  (check-true (and (> (hash-ref sc-w59-2d-pure 'void-ray 0.0) 0.0)
                   (> (hash-ref mix-w59-2d-pure 'void-ray 0.0) 0.10))
              "w59-p0-2d3: Negative control - PvT vs pure early 2 BCs (0 Thors/Vikings/CVW) preserves Void Ray priority"))

;; =============================================================================
;; Wave 60 P0-2: Terran Bio Combat Shield/Concussive Shells, TvP Ghost EMP,
;; Zerg Opening-Ling Melee Latch Fix, ZvZ Zergling Decay vs Roach/Hydra/Lurker,
;; & Zero-Cooldown Emergency Mobile Detector Rebuild
;; =============================================================================
(let ()
  ;; (W60-P0-2A) Explicit cap-unlock-gain for Stimpack/CombatShield/ConcussiveShells & E-Bay starvation exemption (#5188638)
  (define owm-w60-tvp-bio
    (mk-owm-summary #:frame 7800 #:enemy-race 'Protoss #:confirmed-bases 2
                    #:believed-army-sup 26 #:believed-army-val 1800
                    #:known-units (hasheq 'stalker 8 'zealot 4 'immortal 1)
                    #:known-bldgs (hasheq 'nexus 2 'gateway 4 'robotics-facility 1)))
  (define inp-w60-2a-cs
    (mk-step-input #:frame 7800 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 220 #:gas 160 #:supply-used 74 #:supply-cap 102
                   #:mineral-harvesters 30 #:gas-harvesters 10
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 9 'barracks 4
                                         'barracks-reactor 2 'barracks-techlab 2
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                         'engineering-bay 1 'refinery 4)
                   #:open-slots (hasheq 'barracks-reactor 4 'barracks-techlab 2 'factory-techlab 1
                                        'starport-reactor 2 'engineering-bay 1 'worker 40)
                   #:units (hasheq 'scv 40 'marine 14 'marauder 4 'siege-tank 1 'medivac 2)
                   #:researched-upgrades '(stimpack)
                   #:owm owm-w60-tvp-bio))
  (define roi-w60-2a
    (score-candidate-upgrades
     (struct-copy macro-step-input inp-w60-2a-cs [researched-upgrades '()])
     (hasheq 'marine 0.45 'marauder 0.25 'siege-tank 0.15 'medivac 0.15)
     #:enemy-dist (hasheq 'stalker 8.0 'zealot 4.0 'immortal 1.0)
     #:m-rate-sec 30.0 #:g-rate-sec 10.0))
  (check-true (and (>= (hash-ref roi-w60-2a 'stimpack -1000.0) 400.0)
                   (>= (hash-ref roi-w60-2a 'combat-shield -1000.0) 350.0)
                   (>= (hash-ref roi-w60-2a 'concussive-shells -1000.0) 300.0)
                   (> (hash-ref roi-w60-2a 'stimpack -1000.0)
                      (hash-ref roi-w60-2a 'combat-shield -1000.0)))
              "w60-p0-2a1a: Ready BarracksTechLab gives strong positive ROI for Stimpack > Combat Shield & Concussive Shells")
  (define st-w60-2a-cs (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w60-2a-cs #t)
  (define out-w60-2a-cs (step-macro-engine! st-w60-2a-cs inp-w60-2a-cs))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w60-2a-cs) 'combat-shield)
                  (reservations-have-sym? (macro-step-output-reservations out-w60-2a-cs) 'combat-shield))
              "w60-p0-2a1b: Once Stimpack is done, ready BarracksTechLab starts Combat Shield without E-Bay/Tank starvation")
  (define st-w60-2a-conc (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w60-2a-conc #t)
  (define out-w60-2a-conc
    (step-macro-engine!
     st-w60-2a-conc
     (struct-copy macro-step-input inp-w60-2a-cs
                  [minerals 340] [gas 180]
                  [total-bldg-counts (hash-set (macro-step-input-ready-bldg-counts inp-w60-2a-cs) 'command-center 1)]
                  [researched-upgrades '(stimpack combat-shield terran-infantry-weapons-1)])))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w60-2a-conc) 'concussive-shells)
                  (reservations-have-sym? (macro-step-output-reservations out-w60-2a-conc) 'concussive-shells))
              "w60-p0-2a1c: Ready BarracksTechLab with >= 2 Marauders researches Concussive Shells after Stimpack+Shield")

  ;; (W60-P0-2B) TvP Ghost EMP transition (HT/Archon/Batteries/Shield-Ball without TemplarArchive sighting or <50% air cap) (#5188742/#5188638)
  (define owm-w60-tvp-ht-car
    (mk-owm-summary #:frame 14000 #:enemy-race 'Protoss #:confirmed-bases 4 #:req-aa? #t
                    #:believed-army-sup 82 #:believed-army-val 6400
                    #:known-units (hasheq 'high-templar 6 'carrier 4 'stalker 8 'zealot 6)
                    #:known-bldgs (hasheq 'nexus 4 'shield-battery 8 'stargate 2 'fleet-beacon 1)))
  (define st-w60-2b1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w60-2b1 #t)
  (define out-w60-2b1
    (step-macro-engine!
     st-w60-2b1
     (mk-step-input #:frame 14000 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 520 #:gas 360 #:supply-used 118 #:supply-cap 160
                    #:mineral-harvesters 42 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 14 'barracks 4 'barracks-reactor 2
                                          'barracks-techlab 2 'factory 1 'factory-techlab 1 'starport 2
                                          'starport-reactor 2 'armory 1 'engineering-bay 1 'refinery 6)
                    #:open-slots (hasheq 'barracks-reactor 4 'barracks-techlab 2 'factory-techlab 1 'starport-reactor 4 'worker 56)
                    #:units (hasheq 'scv 56 'marine 18 'marauder 8 'medivac 4 'viking-fighter 8 'thor 2)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells)
                    #:owm owm-w60-tvp-ht-car)))
  (check-true (and (>= (hash-ref (macro-step-output-comp-mix out-w60-2b1) 'ghost 0.0) 0.15)
                   (or (orders-have-sym? (macro-step-output-orders out-w60-2b1) 'ghost-academy)
                       (reservations-have-sym? (macro-step-output-reservations out-w60-2b1) 'ghost-academy)))
              "w60-p0-2b1: TvP vs 6 HT + 8 Batteries + 4 Carriers (no TemplarArchive sighted) sets ghost>=0.15 & promotes GhostAcademy")

  (define st-w60-2b2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w60-2b2 #t)
  (define out-w60-2b2
    (step-macro-engine!
     st-w60-2b2
     (mk-step-input #:frame 12800 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 480 #:gas 260 #:supply-used 110 #:supply-cap 154
                    #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 14 'barracks 5 'barracks-reactor 3
                                          'barracks-techlab 2 'factory 1 'factory-techlab 1 'starport 1
                                          'starport-reactor 1 'engineering-bay 1 'refinery 6)
                    #:open-slots (hasheq 'barracks-reactor 6 'barracks-techlab 2 'worker 52)
                    #:units (hasheq 'scv 52 'marine 18 'marauder 10 'siege-tank 2 'medivac 4)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells)
                    #:owm (mk-owm-summary #:frame 12800 #:enemy-race 'Protoss #:confirmed-bases 3
                                          #:believed-army-sup 56 #:believed-army-val 4200
                                          #:known-units (hasheq 'stalker 14 'immortal 4)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w60-2b2) 'ghost-academy)
                  (reservations-have-sym? (macro-step-output-reservations out-w60-2b2) 'ghost-academy))
              "w60-p0-2b2: 5-Rax TvP on 3 bases vs >= 24 supply Stalker+Immortal shield ball promotes GhostAcademy")

  (define st-w60-2b3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w60-2b3 #t)
  (define inp-w60-2b3
    (mk-step-input #:frame 14600 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 320 #:gas 240 #:supply-used 132 #:supply-cap 180
                   #:mineral-harvesters 50 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'orbital-command 5 'supply-depot 18 'barracks 5 'barracks-reactor 3
                                         'barracks-techlab 2 'ghost-academy 1 'factory 1 'factory-techlab 1
                                         'starport 1 'starport-reactor 1 'engineering-bay 1 'refinery 6)
                   #:open-slots (hasheq 'townhall-any 0 'barracks-reactor 6 'barracks-techlab 2 'worker 66)
                   #:units (hasheq 'scv 66 'marine 18 'marauder 10 'medivac 4 'ghost 3)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells personal-cloaking terran-infantry-weapons-1 terran-infantry-armor-1)
                   #:owm (mk-owm-summary #:frame 14600 #:enemy-race 'Protoss #:confirmed-bases 3
                                         #:believed-army-sup 62 #:believed-army-val 4800
                                         #:known-units (hasheq 'high-templar 4 'archon 2 'stalker 10))))
  (define out-w60-2b3 (step-macro-engine! st-w60-2b3 inp-w60-2b3))
  (check-true (orders-have-sym? (macro-step-output-orders out-w60-2b3) 'ghost)
              "w60-p0-2b3: Ready GhostAcademy + BarracksTechLab trains 4th EMP Ghost ahead of Marauders when >= 125G")
  (define st-w60-2b4 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w60-2b4 #t)
  (define out-w60-2b4 (step-macro-engine! st-w60-2b4 (struct-copy macro-step-input inp-w60-2b3 [gas 60])))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w60-2b4) 'ghost)
               "w60-p0-2b4: Negative control - low gas (60G < 125G) preserves zero sav=ghost gas-wait lock")

  ;; (W60-P0-2C) Zerg opening defensive Lings (< 7:00) do not latch Roach/Hydra onto Melee +1/+2 (#5187484)
  (define inp-w60-2c-roach
    (mk-step-input #:frame 7200 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 340 #:gas 220 #:supply-used 74 #:supply-cap 102 #:larva-count 4
                   #:mineral-harvesters 30 #:gas-harvesters 10
                   #:ready-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1
                                         'evolution-chamber 1 'extractor 4)
                   #:open-slots (hasheq 'larva 4 'evolution-chamber 1 'worker 40)
                   #:units (hasheq 'drone 40 'queen 4 'zergling 16 'roach 3 'overlord 10) ; 8.0 sup Lings > 6.0 sup Roaches
                   #:produced-units (hasheq 'zergling 18 'roach 5)
                   #:researched-upgrades '(metabolic-boost)
                   #:owm (mk-owm-summary #:frame 7200 #:enemy-race 'Terran #:confirmed-bases 2
                                         #:believed-army-sup 22 #:believed-army-val 1500
                                         #:known-units (hasheq 'marine 12 'hellion 4 'siege-tank 1))))
  (define roi-w60-2c-r
    (score-candidate-upgrades inp-w60-2c-roach
                              (hasheq 'roach 0.45 'ravager 0.20 'zergling 0.25 'baneling 0.10)
                              #:enemy-dist (hasheq 'marine 12.0 'hellion 4.0 'siege-tank 1.0)
                              #:m-rate-sec 30.0 #:g-rate-sec 10.0))
  (check-true (> (hash-ref roi-w60-2c-r 'zerg-missile-weapons-1 -1000.0)
                 (hash-ref roi-w60-2c-r 'zerg-melee-weapons-1 -1000.0))
              "w60-p0-2c1a: < 7:00 Zerg with ready RoachWarren & >= 40% Missile share / >= 4 produced Roaches scores Missile+1 > Melee+1")
  (define st-w60-2c1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w60-2c1 #t)
  (define out-w60-2c1 (step-macro-engine! st-w60-2c1 inp-w60-2c-roach))
  (check-true (and (or (orders-have-sym? (macro-step-output-orders out-w60-2c1) 'zerg-missile-weapons-1)
                       (reservations-have-sym? (macro-step-output-reservations out-w60-2c1) 'zerg-missile-weapons-1))
                   (not (orders-have-sym? (macro-step-output-orders out-w60-2c1) 'zerg-melee-weapons-1)))
              "w60-p0-2c1b: < 7:00 opening Lings do not latch Roach/Ravager Zerg onto Melee+1")
  (define inp-w60-2c-melee
    (mk-step-input #:frame 8600 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 340 #:gas 220 #:supply-used 78 #:supply-cap 106 #:larva-count 4
                   #:mineral-harvesters 30 #:gas-harvesters 10
                   #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'baneling-nest 1
                                         'evolution-chamber 1 'extractor 4)
                   #:open-slots (hasheq 'larva 4 'evolution-chamber 1 'worker 40)
                   #:units (hasheq 'drone 40 'queen 4 'zergling 20 'baneling 10 'overlord 10)
                   #:produced-units (hasheq 'zergling 32 'baneling 10)
                   #:researched-upgrades '(metabolic-boost)
                   #:owm (mk-owm-summary #:frame 8600 #:enemy-race 'Terran #:confirmed-bases 2
                                         #:believed-army-sup 26 #:believed-army-val 1700
                                         #:known-units (hasheq 'marine 18 'marauder 4))))
  (define roi-w60-2c-m
    (score-candidate-upgrades inp-w60-2c-melee
                              (hasheq 'zergling 0.45 'baneling 0.35 'hydralisk 0.15 'roach 0.05)
                              #:enemy-dist (hasheq 'marine 18.0 'marauder 4.0)
                              #:m-rate-sec 30.0 #:g-rate-sec 10.0))
  (check-true (> (hash-ref roi-w60-2c-m 'zerg-melee-weapons-1 -1000.0)
                 (hash-ref roi-w60-2c-m 'zerg-missile-weapons-1 -1000.0))
              "w60-p0-2c2: Negative control - pure Ling/Bane melee Zerg stays on Melee+1")

  ;; (W60-P0-2D) ZvZ Zergling decay vs >= 8 Roaches+Hydras or >= 2 Lurkers (preserving early < 5:00 Ling defense) (#5188432)
  (define dist-w60-zvz-rhl (hasheq 'roach 12.0 'hydralisk 4.0 'lurker 3.0))
  (define dist-w60-zvz-ling (hasheq 'zergling 18.0 'baneling 4.0))
  (define inp-w60-2d-rhl
    (mk-step-input #:frame 12000 #:race 'Zerg #:enemy-race 'Zerg
                   #:minerals 520 #:gas 260 #:supply-used 104 #:supply-cap 140 #:larva-count 6
                   #:mineral-harvesters 36 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'roach-warren 1
                                         'hydralisk-den 1 'lurker-den 1 'extractor 5)
                   #:open-slots (hasheq 'larva 6 'worker 48)
                   #:units (hasheq 'drone 48 'queen 4 'roach 10 'hydralisk 6 'lurker 2 'overlord 14)))
  (define sc-w60-2d-rhl  (score-candidate-combat-units inp-w60-2d-rhl dist-w60-zvz-rhl))
  (define sc-w60-2d-ling (score-candidate-combat-units inp-w60-2d-rhl dist-w60-zvz-ling))
  (check-true (< (hash-ref sc-w60-2d-rhl 'zergling 0.0)
                 (* 0.45 (hash-ref sc-w60-2d-ling 'zergling 1.0)))
              "w60-p0-2d1: ZvZ with RoachWarren/HydraDen vs 12 Roaches+4 Hydras+3 Lurkers decays Zergling score < 0.45x")
  (define inp-w60-2d-early
    (struct-copy macro-step-input inp-w60-2d-rhl
                 [frame 5400]
                 [ready-bldg-counts (hasheq 'hatchery 2 'spawning-pool 1 'baneling-nest 1 'extractor 1)]
                 [total-bldg-counts (hasheq 'hatchery 2 'spawning-pool 1 'baneling-nest 1 'extractor 1)]))
  (define sc-w60-2d-early (score-candidate-combat-units inp-w60-2d-early dist-w60-zvz-rhl))
  (check-true (> (hash-ref sc-w60-2d-early 'zergling 0.0)
                 (* 2.0 (hash-ref sc-w60-2d-rhl 'zergling 0.0)))
              "w60-p0-2d2: Negative control - early ZvZ without RoachWarren/HydraDen/LurkerDen preserves Zergling score")

  ;; (W60-P0-2E) Zero-cooldown emergency mobile detector rebuild at have-det == 0 vs >= 2 confirmed cloak threats (#5187484)
  (define (mk-w60-det-inp fr live-ov prod-ov ghost-cnt)
    (mk-step-input #:frame fr #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 480 #:gas 260 #:supply-used 130 #:supply-cap 170 #:larva-count 4
                   #:mineral-harvesters 44 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'hive 1 'hatchery 3 'spawning-pool 1 'roach-warren 1
                                         'hydralisk-den 1 'infestation-pit 1 'extractor 6)
                   #:open-slots (hasheq 'larva 4 'overlord 8 'worker 58)
                   #:units (hasheq 'drone 58 'queen 4 'roach 12 'hydralisk 10 'overlord 14 'overseer live-ov)
                   #:produced-units (hasheq 'overseer prod-ov)
                   #:owm (mk-owm-summary #:frame fr #:enemy-race 'Terran #:confirmed-bases 4 #:req-det? #t
                                         #:believed-army-sup 68 #:believed-army-val 5200
                                         #:known-units (if (> ghost-cnt 0)
                                                           (hasheq 'ghost ghost-cnt 'marine 16 'siege-tank-sieged 6)
                                                           (hasheq 'marine 20 'siege-tank-sieged 6))
                                         #:known-bldgs (hasheq 'orbital-command 4 'ghost-academy 1 'barracks 6 'factory 2))))
  (define st-w60-2e1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w60-2e1 #t)
  (void (step-macro-engine! st-w60-2e1 (mk-w60-det-inp 31900 1 5 4))) ; seed live overseer=1, prod=5 (4 deaths)
  (define out-w60-2e1 (step-macro-engine! st-w60-2e1 (mk-w60-det-inp 32000 0 5 4))) ; drops to 0 live within 100f < 1008f cd!
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w60-2e1) 'overseer)
                  (reservations-have-sym? (macro-step-output-reservations out-w60-2e1) 'overseer))
              "w60-p0-2e1: 0 live Overseers within 1008f death cooldown vs 4 Ghosts immediately rebuilds emergency Overseer")
  (define st-w60-2e2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w60-2e2 #t)
  (void (step-macro-engine! st-w60-2e2 (mk-w60-det-inp 31900 2 5 4))) ; seed live overseer=2, prod=5
  (define out-w60-2e2 (step-macro-engine! st-w60-2e2 (mk-w60-det-inp 32000 1 5 4))) ; drops 2 -> 1 (>= 1 alive) within 1008f cd
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w60-2e2) 'overseer)
                   (reservations-have-sym? (macro-step-output-reservations out-w60-2e2) 'overseer))
               "w60-p0-2e2: Negative control - >= 1 live Overseer preserves 1008f multi-death backoff cooldown")
  (define st-w60-2e3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w60-2e3 #t)
  (void (step-macro-engine! st-w60-2e3 (mk-w60-det-inp 31900 1 5 0))) ; 0 confirmed Ghosts
  (define out-w60-2e3 (step-macro-engine! st-w60-2e3 (mk-w60-det-inp 32000 0 5 0))) ; drops 1 -> 0 with 0 confirmed cloak threats
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w60-2e3) 'overseer)
                   (reservations-have-sym? (macro-step-output-reservations out-w60-2e3) 'overseer))
               "w60-p0-2e3: Negative control - 0 confirmed enemy cloak threats preserves 1008f detector rebuild cooldown"))

;; =============================================================================
;; Wave 61 Lane 2 Regression Suite (W61-P0-2A..E)
;; =============================================================================
(let ()
  ;; (W61-P0-2A) ZvT anti-Tank Ravager cap & parent-Roach/Larva-flush stop vs >= 8 Siege Tanks (#5188636/#5187474)
  (define inp-w61-2a
    (mk-step-input #:frame 15000 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 1400 #:gas 40 #:supply-used 124 #:supply-cap 180 #:larva-count 8
                   #:mineral-harvesters 46 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'roach-warren 1
                                         'hydralisk-den 1 'lurker-den 1 'infestation-pit 1 'extractor 6)
                   #:open-slots (hasheq 'larva 8 'roach 3 'hydralisk 4 'worker 60)
                   #:units (hasheq 'drone 60 'queen 5 'roach 3 'ravager 4 'hydralisk 4 'lurker 2 'overlord 18)
                   #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines muscular-augments)
                   #:owm (mk-owm-summary #:frame 15000 #:enemy-race 'Terran #:confirmed-bases 4
                                         #:believed-army-sup 92 #:believed-army-val 7600
                                         #:known-units (hasheq 'siege-tank-sieged 16 'marine 16 'medivac 4)
                                         #:known-bldgs (hasheq 'orbital-command 4 'barracks 5 'factory 4 'starport 2))))
  (define sc-w61-2a-4t  (score-candidate-combat-units inp-w61-2a (hasheq 'siege-tank-sieged 4.0 'marine 16.0)))
  (define sc-w61-2a-16t (score-candidate-combat-units inp-w61-2a (hasheq 'siege-tank-sieged 16.0 'marine 16.0)))
  (check-true (< (hash-ref sc-w61-2a-16t 'ravager 0.0) (* 0.65 (hash-ref sc-w61-2a-4t 'ravager 1.0)))
              "w61-p0-2a1: ZvT vs 16 Sieged Tanks with Lair+Tech caps & decays Ravager (< 0.65x vs 4 Tanks)")
  (check-true (> (hash-ref sc-w61-2a-16t 'lurker 0.0) (hash-ref sc-w61-2a-16t 'ravager 0.0))
              "w61-p0-2a2: ZvT vs 16 Sieged Tanks routes anti-Tank score to Lurker > Ravager")
  (define st-w61-2a (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w61-2a #t)
  (define out-w61-2a (step-macro-engine! st-w61-2a inp-w61-2a))
  (check-false (orders-have-sym? (macro-step-output-orders out-w61-2a) 'roach)
               "w61-p0-2a3: ZvT vs 16 Sieged Tanks on 1400M/40G with 3 Roaches emits 0 Roach parent/flush orders")
  (define inp-w61-2a-hatch
    (struct-copy macro-step-input inp-w61-2a
                 [frame 6500]
                 [ready-bldg-counts (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1 'extractor 3)]
                 [total-bldg-counts (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1 'extractor 3)]))
  (define sc-w61-2a-h0 (score-candidate-combat-units inp-w61-2a-hatch (hasheq 'marine 16.0)))
  (define sc-w61-2a-h4 (score-candidate-combat-units inp-w61-2a-hatch (hasheq 'siege-tank-sieged 4.0 'marine 16.0)))
  (check-true (> (hash-ref sc-w61-2a-h4 'ravager 0.0) (* 1.30 (hash-ref sc-w61-2a-h0 'ravager 0.001)))
              "w61-p0-2a4: Negative control - Hatch-tech ZvT vs 4 Sieged Tanks preserves Ravager bile boost")

  ;; (W61-P0-2B) ZvP Anti-Immortal/Archon Roach & Zergling decay + Post-6m Spore cap (#5188649/#5188712)
  (define inp-w61-2b
    (mk-step-input #:frame 14000 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 640 #:gas 240 #:supply-used 120 #:supply-cap 180 #:larva-count 6
                   #:mineral-harvesters 44 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'roach-warren 1
                                         'hydralisk-den 1 'lurker-den 1 'evolution-chamber 2 'extractor 6)
                   #:open-slots (hasheq 'larva 6 'hydralisk 4 'roach 2 'worker 58)
                   #:units (hasheq 'drone 58 'queen 5 'roach 2 'hydralisk 4 'lurker 2 'overlord 18)
                   #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments)
                   #:owm (mk-owm-summary #:frame 14000 #:enemy-race 'Protoss #:confirmed-bases 4
                                         #:believed-army-sup 102 #:believed-army-val 8900
                                         #:known-units (hasheq 'immortal 12 'archon 5 'colossus 2 'zealot 8)
                                         #:known-bldgs (hasheq 'nexus 4 'gateway 10 'robotics-facility 2 'robotics-bay 1 'templar-archive 1))))
  (define sc-w61-2b-base (score-candidate-combat-units inp-w61-2b (hasheq 'zealot 12.0 'stalker 10.0)))
  (define sc-w61-2b-imm  (score-candidate-combat-units inp-w61-2b (hasheq 'immortal 12.0 'archon 5.0 'colossus 2.0 'zealot 8.0)))
  (check-true (< (hash-ref sc-w61-2b-imm 'roach 0.0) (* 0.50 (hash-ref sc-w61-2b-base 'roach 1.0)))
              "w61-p0-2b1: ZvP with Hydra/Lurker tech vs 12 Immortals+5 Archons+2 Colossi decays Roach (< 0.50x)")
  (check-true (< (hash-ref sc-w61-2b-imm 'zergling 0.0) (* 0.45 (hash-ref sc-w61-2b-base 'zergling 1.0)))
              "w61-p0-2b2: ZvP with Hydra/Lurker tech vs 12 Immortals+5 Archons+2 Colossi decays Zergling (< 0.45x)")
  (define st-w61-2b (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w61-2b #t)
  (define out-w61-2b (step-macro-engine! st-w61-2b inp-w61-2b))
  (check-true (and (not (orders-have-sym? (macro-step-output-orders out-w61-2b) 'roach))
                   (not (orders-have-sym? (macro-step-output-orders out-w61-2b) 'zergling)))
              "w61-p0-2b3: ZvP vs 12 Immortals+5 Archons emits 0 Roach and 0 Zergling flush orders")
  (define inp-w61-2b-spore
    (mk-step-input #:frame 12000 #:race 'Zerg #:enemy-race 'Protoss
                   #:minerals 600 #:gas 200 #:supply-used 110 #:supply-cap 160 #:larva-count 4
                   #:mineral-harvesters 44 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'hydralisk-den 1
                                         'spore-crawler 3 'extractor 6)
                   #:open-slots (hasheq 'larva 4 'worker 56)
                   #:units (hasheq 'drone 56 'queen 4 'hydralisk 10 'overlord 14)
                   #:owm (mk-owm-summary #:frame 12000 #:enemy-race 'Protoss #:confirmed-bases 3 #:req-aa? #t #:req-det? #t
                                         #:believed-army-sup 42 #:believed-army-val 3600
                                         #:known-units (hasheq 'oracle 1 'void-ray 2 'stalker 8)
                                         #:known-bldgs (hasheq 'nexus 3 'stargate 1 'dark-shrine 1))))
  (define st-w61-2b-sp (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w61-2b-sp #t)
  (define out-w61-2b-sp (step-macro-engine! st-w61-2b-sp inp-w61-2b-spore))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w61-2b-sp) 'spore-crawler)
                   (reservations-have-sym? (macro-step-output-reservations out-w61-2b-sp) 'spore-crawler))
               "w61-p0-2b4: Post-6m Zerg with 3 bases & 3 Spores caps Spore Crawlers <= 1/base when < 4 air/cloak threats")

  ;; (W61-P0-2C) Promote GroovedSpines & MuscularAugments to T1-core while preserving open-Evo +1/+2 (#5187474/#5188636/#5188712)
  (define inp-w61-2c-busy-evo
    (mk-step-input #:frame 12400 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 280 #:gas 150 #:supply-used 116 #:supply-cap 160 #:larva-count 4
                   #:mineral-harvesters 44 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'hatchery 3 'hive 1 'spawning-pool 1 'roach-warren 1
                                         'baneling-nest 1 'hydralisk-den 1 'lurker-den 1
                                         'infestation-pit 1 'evolution-chamber 2 'extractor 6)
                   #:open-slots (hasheq 'larva 4 'hydralisk-den 1 'evolution-chamber 0 'worker 58)
                   #:units (hasheq 'drone 58 'queen 5 'hydralisk 4 'roach 8 'overlord 16 'overseer 1)
                   #:researched-upgrades '(metabolic-boost zerg-missile-weapons-1 zerg-ground-armor-1)
                   #:pending-upgrades '(zerg-missile-weapons-2 zerg-ground-armor-2)
                   #:owm (mk-owm-summary #:frame 12400 #:enemy-race 'Terran #:confirmed-bases 3
                                         #:believed-army-sup 58 #:believed-army-val 4400
                                         #:known-units (hasheq 'marine 24 'marauder 8 'siege-tank-sieged 4 'medivac 4))))
  (define roi-w61-2c
    (score-candidate-upgrades inp-w61-2c-busy-evo (hasheq 'hydralisk 0.35 'roach 0.25 'lurker 0.25 'zergling 0.15)
                              #:enemy-dist (hasheq 'marine 24.0 'marauder 8.0 'siege-tank-sieged 4.0)
                              #:m-rate-sec 34.0 #:g-rate-sec 14.0))
  (check-true (and (>= (hash-ref roi-w61-2c 'grooved-spines 0.0) 600.0)
                   (>= (hash-ref roi-w61-2c 'muscular-augments 0.0) 600.0))
              "w61-p0-2c1: Ready HydraDen with >= 2 live Hydras scores GroovedSpines & MuscularAugments >= 600 (T1-core)")
  (define st-w61-2c1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w61-2c1 #t)
  (define out-w61-2c1 (step-macro-engine! st-w61-2c1 inp-w61-2c-busy-evo))
  (check-true (orders-have-sym? (macro-step-output-orders out-w61-2c1) 'grooved-spines)
              "w61-p0-2c2: Busy-Evo Zerg with ready HydraDen & 4 Hydras immediately starts GroovedSpines")
  (define inp-w61-2c-speed
    (struct-copy macro-step-input inp-w61-2c-busy-evo
                 [researched-upgrades '(metabolic-boost zerg-missile-weapons-1 zerg-ground-armor-1 grooved-spines)]))
  (define st-w61-2c2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w61-2c2 #t)
  (define out-w61-2c2 (step-macro-engine! st-w61-2c2 inp-w61-2c-speed))
  (check-true (orders-have-sym? (macro-step-output-orders out-w61-2c2) 'muscular-augments)
              "w61-p0-2c3: Once GroovedSpines finishes, ready HydraDen immediately starts MuscularAugments")
  (define inp-w61-2c-open-evo
    (struct-copy macro-step-input inp-w61-2c-busy-evo
                 [minerals 280] [gas 200]
                 [ready-bldg-counts (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'roach-warren 1
                                            'baneling-nest 1 'hydralisk-den 1 'evolution-chamber 2 'extractor 6)]
                 [total-bldg-counts (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'roach-warren 1
                                            'baneling-nest 1 'hydralisk-den 1 'evolution-chamber 2 'extractor 6)]
                 [open-slots (hasheq 'larva 4 'hydralisk-den 1 'evolution-chamber 1 'worker 58)]
                 [pending-upgrades '(zerg-ground-armor-2)]))
  (define st-w61-2c3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w61-2c3 #t)
  (define out-w61-2c3 (step-macro-engine! st-w61-2c3 inp-w61-2c-open-evo))
  (check-true (and (orders-have-sym? (macro-step-output-orders out-w61-2c3) 'zerg-missile-weapons-2)
                   (not (orders-have-sym? (macro-step-output-orders out-w61-2c3) 'grooved-spines)))
              "w61-p0-2c4: Negative control - open Evo +2 unstarted with 200G (< ug+150G) starts Evo +2 ahead of GroovedSpines")

  ;; (W61-P0-2D) Lower PvT Anti-Tank Stargate/Tempest threshold to >= 5 Tanks (or >= 2 Fac + >= 3 Tanks) at >= 8:30 on >= 3b (#5187711)
  (define inp-w61-2d-5t
    (mk-step-input #:frame 11500 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 520 #:gas 360 #:supply-used 118 #:supply-cap 162
                   #:mineral-harvesters 44 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 14 'gateway 7 'warp-gate 7 'cybernetics-core 1
                                         'forge 2 'twilight-council 1 'robotics-facility 1 'robotics-bay 1 'assimilator 6)
                   #:open-slots (hasheq 'warp-gate 4 'robotics-facility 1 'worker 58)
                   #:units (hasheq 'probe 58 'stalker 14 'zealot 12 'immortal 3 'colossus 2 'observer 1)
                   #:researched-upgrades '(warp-gate-research blink charge extended-thermal-lance
                                           protoss-ground-weapons-1 protoss-ground-armor-1)
                   #:owm (mk-owm-summary #:frame 11500 #:enemy-race 'Terran #:confirmed-bases 3
                                         #:believed-army-sup 64 #:believed-army-val 5100
                                         #:known-units (hasheq 'siege-tank-sieged 5 'marine 20 'marauder 6 'medivac 2)
                                         #:known-bldgs (hasheq 'orbital-command 3 'barracks 5 'factory 2 'starport 1))))
  (define st-w61-2d1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w61-2d1 #t)
  (define out-w61-2d1 (step-macro-engine! st-w61-2d1 inp-w61-2d-5t))
  (check-true (and (> (+ (hash-ref (macro-step-output-comp-mix out-w61-2d1) 'tempest 0.0)
                         (hash-ref (macro-step-output-comp-mix out-w61-2d1) 'carrier 0.0))
                      0.12)
                   (or (orders-have-sym? (macro-step-output-orders out-w61-2d1) 'stargate)
                       (reservations-have-sym? (macro-step-output-reservations out-w61-2d1) 'stargate)))
              "w61-p0-2d1: PvT at 8:33 on 3 bases vs 5 Siege Tanks pins Tempest/Carrier wing and starts Stargate")
  (define inp-w61-2d-2fac3t
    (struct-copy macro-step-input inp-w61-2d-5t
                 [owm (mk-owm-summary #:frame 11500 #:enemy-race 'Terran #:confirmed-bases 3
                                      #:believed-army-sup 54 #:believed-army-val 4200
                                      #:known-units (hasheq 'siege-tank-sieged 3 'marine 20 'marauder 6 'medivac 2)
                                      #:known-bldgs (hasheq 'orbital-command 3 'barracks 4 'factory 2 'starport 1))]))
  (define st-w61-2d2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w61-2d2 #t)
  (define out-w61-2d2 (step-macro-engine! st-w61-2d2 inp-w61-2d-2fac3t))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w61-2d2) 'stargate)
                  (reservations-have-sym? (macro-step-output-reservations out-w61-2d2) 'stargate))
              "w61-p0-2d2: PvT at 8:33 on 3 bases vs >= 2 Factories + 3 Siege Tanks proactively opens Stargate")
  (define inp-w61-2d-early
    (struct-copy macro-step-input inp-w61-2d-5t
                 [frame 8000]))
  (define sc-w61-2d-early (score-candidate-combat-units inp-w61-2d-early (hasheq 'siege-tank-sieged 5.0 'marine 20.0)))
  (define sc-w61-2d-late  (score-candidate-combat-units inp-w61-2d-5t    (hasheq 'siege-tank-sieged 5.0 'marine 20.0)))
  (check-true (> (hash-ref sc-w61-2d-late 'tempest 0.0) (* 1.35 (hash-ref sc-w61-2d-early 'tempest 0.001)))
              "w61-p0-2d3: Negative control - < 8:30 (8000f) does not trigger 8:30 anti-Tank Tempest boost")

  ;; (W61-P0-2E) PvZ Protoss Emergency Anti-Mutalisk AA Surge (#5189894)
  (define inp-w61-2e-muta
    (mk-step-input #:frame 7200 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 420 #:gas 260 #:supply-used 52 #:supply-cap 78
                   #:mineral-harvesters 28 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 7 'gateway 3 'warp-gate 3 'cybernetics-core 1
                                         'robotics-facility 1 'twilight-council 1 'forge 1 'assimilator 3)
                   #:open-slots (hasheq 'warp-gate 3 'robotics-facility 1 'worker 34)
                   #:units (hasheq 'probe 34 'zealot 3 'stalker 2 'immortal 1)
                   #:researched-upgrades '(warp-gate-research)
                   #:owm (mk-owm-summary #:frame 7200 #:enemy-race 'Zerg #:confirmed-bases 3 #:req-aa? #t
                                         #:believed-army-sup 26 #:believed-army-val 2200
                                         #:known-units (hasheq 'mutalisk 6 'zergling 16)
                                         #:known-bldgs (hasheq 'hatchery 2 'lair 1 'spire 1 'spawning-pool 1))))
  (define sc-w61-2e-m (score-candidate-combat-units inp-w61-2e-muta (hasheq 'mutalisk 6.0 'zergling 16.0)))
  (check-true (and (> (hash-ref sc-w61-2e-m 'phoenix 0.0) (hash-ref sc-w61-2e-m 'void-ray 0.0))
                   (> (hash-ref sc-w61-2e-m 'stalker 0.0) (hash-ref sc-w61-2e-m 'zealot 0.0)))
              "w61-p0-2e1: PvZ vs 6 Mutalisks ranks Phoenix > VoidRay and Stalker > Zealot")
  (define st-w61-2e1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w61-2e1 #t)
  (define out-w61-2e1 (step-macro-engine! st-w61-2e1 inp-w61-2e-muta))
  (define ords-2e1 (macro-step-output-orders out-w61-2e1))
  (define resv-2e1 (macro-step-output-reservations out-w61-2e1))
  (check-true (and (or (orders-have-sym? ords-2e1 'stargate) (reservations-have-sym? resv-2e1 'stargate))
                   (or (orders-have-sym? ords-2e1 'stalker) (reservations-have-sym? resv-2e1 'stalker))
                   (not (orders-have-sym? ords-2e1 'robotics-bay))
                   (not (orders-have-sym? ords-2e1 'templar-archive))
                   (not (orders-have-sym? ords-2e1 'nexus)))
              "w61-p0-2e2: PvZ vs 6 Mutalisks promotes Stargate + Stalker AA and suppresses RoboBay/Archive/greedy 3rd Nexus")
  (define inp-w61-2e-spire
    (mk-step-input #:frame 6800 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 450 #:gas 300 #:supply-used 56 #:supply-cap 84
                   #:mineral-harvesters 30 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 8 'gateway 3 'warp-gate 3 'cybernetics-core 1
                                         'stargate 1 'forge 1 'assimilator 3)
                   #:open-slots (hasheq 'warp-gate 3 'stargate 1 'worker 36)
                   #:units (hasheq 'probe 36 'stalker 2 'zealot 2)
                   #:researched-upgrades '(warp-gate-research)
                   #:owm (mk-owm-summary #:frame 6800 #:enemy-race 'Zerg #:confirmed-bases 2 #:req-aa? #t
                                         #:believed-army-sup 14 #:believed-army-val 900
                                         #:known-units (hasheq 'zergling 18 'queen 3)
                                         #:known-bldgs (hasheq 'hatchery 1 'lair 1 'spire 1 'spawning-pool 1))))
  (define st-w61-2e2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w61-2e2 #t)
  (define out-w61-2e2 (step-macro-engine! st-w61-2e2 inp-w61-2e-spire))
  (define ords-2e2 (macro-step-output-orders out-w61-2e2))
  (define resv-2e2 (macro-step-output-reservations out-w61-2e2))
  (check-true (and (orders-have-sym? ords-2e2 'phoenix)
                   (orders-have-sym? ords-2e2 'stalker)
                   (not (orders-have-sym? ords-2e2 'robotics-bay))
                   (not (orders-have-sym? ords-2e2 'templar-archive))
                   (not (orders-have-sym? ords-2e2 'nexus))
                   (or (orders-have-sym? ords-2e2 'photon-cannon)
                       (reservations-have-sym? resv-2e2 'photon-cannon)
                       (orders-have-sym? ords-2e2 'shield-battery)
                       (reservations-have-sym? resv-2e2 'shield-battery)))
              "w61-p0-2e3: PvZ with scouted Spire (0 Mutas yet) immediately trains Phoenix + Stalker, defers RoboBay/Archive/3rd Nexus, and schedules Cannon/Battery"))

;; =============================================================================
;; Wave 62 Lane 2 Regressions: W62-P0-2A (TvP Ghost Unblock, 0-Naked Addon Guard,
;; Stalled Upgrade Circuit Breaker), W62-P0-2B (Viking Parity Cap), W62-P0-2C
;; (ZvZ Ling Hard-Cap & Fast Lair/HydraDen), W62-P0-2D (Early TvP 3-Gate Chargelot
;; Defense Pivot), & W62-P1-4A (Protoss >= 3 Active Observer Cap vs Cloak)
;; =============================================================================
(let ()
  ;; (W62-P0-2A) Unblock TvP Ghost Training (#5188648/#5188744):
  ;; 1) 0 naked Starports (3 Reactor Starports) emits ZERO starport-techlab commands/reservations;
  ;; 2) Ready GhostAcademy + BarracksTechLab trains Ghost strictly ahead of Vikings/Marauders;
  ;; 3) Repeatedly unexecuted Armory upgrade backs off so T1-core Ghost/units are not starved.
  (define st-w62-2a (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w62-2a #t)
  (define inp-w62-2a
    (mk-step-input #:frame 22000 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 420 #:gas 220 #:supply-used 138 #:supply-cap 200
                   #:mineral-harvesters 48 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'orbital-command 7 'supply-depot 22 'barracks 6 'barracks-techlab 4
                                         'barracks-reactor 2 'factory 2 'factory-techlab 2 'starport 3
                                         'starport-reactor 3 'ghost-academy 1 'armory 2 'engineering-bay 2
                                         'missile-turret 6 'refinery 8)
                   #:open-slots (hasheq 'townhall-any 0 'barracks-techlab 4 'barracks-reactor 4
                                        'factory-techlab 0 'starport-reactor 6 'starport-bare 0
                                        'starport 6 'armory 1 'engineering-bay 0 'worker 64)
                   #:units (hasheq 'scv 64 'marine 18 'marauder 10 'siege-tank 4 'viking-fighter 8 'medivac 2 'ghost 0)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells
                                           terran-infantry-weapons-1 terran-infantry-armor-1
                                           terran-infantry-weapons-2 terran-infantry-armor-2)
                   #:owm (mk-owm-summary #:frame 22000 #:enemy-race 'Protoss #:confirmed-bases 5 #:req-aa? #t
                                         #:believed-army-sup 82 #:believed-army-val 6800
                                         #:known-units (hasheq 'carrier 3 'phoenix 2 'high-templar 4 'stalker 20 'zealot 8)
                                         #:known-bldgs (hasheq 'nexus 5 'gateway 8 'stargate 2 'robotics-facility 1))))
  (define out-w62-2a1 (step-macro-engine! st-w62-2a inp-w62-2a))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w62-2a1) 'starport-techlab)
                   (reservations-have-sym? (macro-step-output-reservations out-w62-2a1) 'starport-techlab))
               "w62-p0-2a1: 3 Reactor Starports with 0 naked Starports emits zero starport-techlab orders/reservations")
  (check-true (orders-have-sym? (macro-step-output-orders out-w62-2a1) 'ghost)
              "w62-p0-2a2: Ready GhostAcademy + open BarracksTechLab immediately trains EMP Ghost ahead of Vikings/Marauders")
  (check-false (orders-have-sym? (macro-step-output-orders out-w62-2a1) 'terran-vehicle-and-ship-plating-1)
               "w62-p0-2a3: Armory plating upgrade does not steal 125G Ghost gas when < 4 EMP Ghosts")
  ;; Bounded mineral escrow (100M / 180G) protects Ghost against Marauder/Viking theft, while 60G preserves zero gas-wait lock
  (define st-w62-2a-esc (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w62-2a-esc #t)
  (define out-w62-2a-esc (step-macro-engine! st-w62-2a-esc (struct-copy macro-step-input inp-w62-2a [minerals 100] [gas 180])))
  (check-true (reservations-have-sym? (macro-step-output-reservations out-w62-2a-esc) 'ghost)
              "w62-p0-2a4: 100M/180G with urgent TvP EMP targets holds short bounded T1-core Ghost escrow")
  (define st-w62-2a-lowg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w62-2a-lowg #t)
  (define out-w62-2a-lowg (step-macro-engine! st-w62-2a-lowg (struct-copy macro-step-input inp-w62-2a [minerals 100] [gas 60])))
  (check-false (reservations-have-sym? (macro-step-output-reservations out-w62-2a-lowg) 'ghost)
               "w62-p0-2a5: Negative control - 60G (< 125G) preserves zero sav=ghost gas-wait lock")

  ;; (W62-P0-2A6) Stalled unexecutable upgrade circuit breaker backs off after >= 3 unexecuted commits over >= 5s
  (define st-w62-upg-cb (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w62-upg-cb #t)
  (define inp-w62-upg-cb
    (mk-step-input #:frame 22000 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 500 #:gas 400 #:supply-used 140 #:supply-cap 200
                   #:mineral-harvesters 48 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'orbital-command 5 'supply-depot 22 'barracks 6 'barracks-techlab 4
                                         'barracks-reactor 2 'factory 2 'factory-techlab 2 'starport 2
                                         'starport-reactor 2 'armory 1 'engineering-bay 2 'refinery 8)
                   #:open-slots (hasheq 'townhall-any 0 'barracks-techlab 4 'barracks-reactor 4
                                        'factory-techlab 2 'starport-reactor 4 'armory 1 'engineering-bay 0 'worker 64)
                   #:units (hasheq 'scv 64 'marine 20 'marauder 10 'siege-tank 6 'medivac 4)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells
                                           terran-infantry-weapons-1 terran-infantry-armor-1
                                           terran-infantry-weapons-2 terran-infantry-armor-2
                                           terran-vehicle-weapons-1 terran-vehicle-weapons-2 terran-vehicle-weapons-3
                                           terran-ship-weapons-1 terran-ship-weapons-2 terran-ship-weapons-3)
                   #:owm (mk-owm-summary #:frame 22000 #:enemy-race 'Protoss #:confirmed-bases 5
                                         #:believed-army-sup 72 #:believed-army-val 5600
                                         #:known-units (hasheq 'stalker 20 'immortal 4 'zealot 12))))
  (define o-cb1 (step-macro-engine! st-w62-upg-cb inp-w62-upg-cb))
  (define o-cb2 (step-macro-engine! st-w62-upg-cb (struct-copy macro-step-input inp-w62-upg-cb [frame 22060])))
  (define o-cb3 (step-macro-engine! st-w62-upg-cb (struct-copy macro-step-input inp-w62-upg-cb [frame 22120])))
  (define o-cb4 (step-macro-engine! st-w62-upg-cb (struct-copy macro-step-input inp-w62-upg-cb [frame 22150])))
  (check-true (and (orders-have-sym? (macro-step-output-orders o-cb1) 'terran-vehicle-and-ship-plating-1)
                   (not (orders-have-sym? (macro-step-output-orders o-cb4) 'terran-vehicle-and-ship-plating-1)))
              "w62-p0-2a6: Repeatedly unexecuted Armory plating upgrade backs off on cooldown after 5s instead of starving sched")

  ;; (W62-P0-2B) Cap Terran Viking Overproduction vs Small Capital-Air Counts (#5188648):
  ;; Against 2 Carriers (12 sup) + 2 Phoenixes (4 sup) -> parity cap = 1.35*12 + 0.50*4 = 18.2 sup (~10 Vikings = 20 sup).
  (define ed-w62-2b-car (hasheq 'carrier 2.0 'phoenix 2.0 'stalker 22.0 'high-templar 2.0 'zealot 8.0))
  (define inp-w62-2b-sat
    (mk-step-input #:frame 24000 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 520 #:gas 340 #:supply-used 148 #:supply-cap 200
                   #:mineral-harvesters 48 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'orbital-command 7 'supply-depot 24 'barracks 6 'barracks-techlab 3
                                         'barracks-reactor 3 'factory 2 'factory-techlab 2 'starport 3
                                         'starport-reactor 3 'ghost-academy 1 'armory 2 'engineering-bay 2
                                         'missile-turret 6 'refinery 8)
                   #:open-slots (hasheq 'townhall-any 0 'barracks-techlab 3 'barracks-reactor 6
                                        'factory-techlab 2 'starport-reactor 6 'armory 0 'engineering-bay 0 'worker 64)
                   #:units (hasheq 'scv 64 'marine 18 'marauder 10 'siege-tank 1 'medivac 1 'viking-fighter 10 'ghost 4)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells
                                           terran-infantry-weapons-1 terran-infantry-armor-1)
                   #:owm (mk-owm-summary #:frame 24000 #:enemy-race 'Protoss #:confirmed-bases 6 #:req-aa? #t
                                         #:believed-army-sup 86 #:believed-army-val 7200
                                         #:known-units (hasheq 'carrier 2 'phoenix 2 'stalker 22 'high-templar 2 'zealot 8))))
  (define inp-w62-2b-low
    (struct-copy macro-step-input inp-w62-2b-sat
                 [unit-counts (hasheq 'scv 64 'marine 18 'marauder 10 'siege-tank 1 'medivac 1 'viking-fighter 2 'ghost 4)]))
  (define sc-w62-2b (score-candidate-combat-units inp-w62-2b-low ed-w62-2b-car #:m-rate-sec 34.0 #:g-rate-sec 14.0))
  (define mix-w62-2b-below (compute-target-comp-mix 'Terran sc-w62-2b ed-w62-2b-car (hasheq 'marine 0.40 'marauder 0.25 'siege-tank 0.20 'medivac 0.15) #:live-viking-sup 4.0))
  (define mix-w62-2b-above (compute-target-comp-mix 'Terran sc-w62-2b ed-w62-2b-car (hasheq 'marine 0.40 'marauder 0.25 'siege-tank 0.20 'medivac 0.15) #:live-viking-sup 20.0))
  (check-true (< (hash-ref mix-w62-2b-above 'viking-fighter 0.0) (hash-ref mix-w62-2b-below 'viking-fighter 0.0))
              "w62-p0-2b1: Live Viking parity (>= 1.35x cap-air + 0.50x Phoenix) releases Viking comp-mix pin")
  (define st-w62-2b (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w62-2b #t)
  (define out-w62-2b (step-macro-engine! st-w62-2b inp-w62-2b-sat))
  (check-true (and (not (orders-have-sym? (macro-step-output-orders out-w62-2b) 'viking-fighter))
                   (or (orders-have-sym? (macro-step-output-orders out-w62-2b) 'medivac)
                       (orders-have-sym? (macro-step-output-orders out-w62-2b) 'siege-tank)))
              "w62-p0-2b2: Once live Vikings meet 1.35x Carrier + 0.50x Phoenix parity, Starports/Factories stop Viking flood and resume Medivacs/SiegeTanks")

  ;; (W62-P0-2C) ZvZ Zergling Hard-Cap vs Roach/Hydra + Fast ZvZ Lair/HydraliskDen (#5189241)
  (define ed-w62-2c-zvz (hasheq 'roach 16.0 'ravager 4.0 'hydralisk 8.0))
  (define rdy-w62-2c (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1 'extractor 4))
  (define inp-w62-2c-dump
    (mk-step-input #:frame 10800 #:race 'Zerg #:enemy-race 'Zerg
                   #:minerals 1100 #:gas 20 #:supply-used 96 #:supply-cap 140 #:larva-count 10
                   #:mineral-harvesters 40 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1 'extractor 4)
                   #:open-slots (hasheq 'larva 10 'townhall-any 3 'worker 52)
                   #:units (hasheq 'drone 52 'queen 4 'roach 10 'hydralisk 4 'zergling 4 'overlord 18)
                   #:researched-upgrades '(metabolic-boost glial-reconstitution)
                   #:owm (mk-owm-summary #:frame 10800 #:enemy-race 'Zerg #:confirmed-bases 4
                                         #:believed-army-sup 60 #:believed-army-val 4200
                                         #:known-units (hasheq 'roach 16 'ravager 4 'hydralisk 8)
                                         #:known-bldgs (hasheq 'hatchery 3 'lair 1 'roach-warren 1 'hydralisk-den 1))))
  (define sc-w62-2c (score-candidate-combat-units inp-w62-2c-dump ed-w62-2c-zvz #:m-rate-sec 32.0 #:g-rate-sec 9.0))
  (define mix-w62-2c (compute-target-comp-mix 'Zerg sc-w62-2c ed-w62-2c-zvz (hasheq 'zergling 0.45 'roach 0.35 'hydralisk 0.20) #:ready-bldgs rdy-w62-2c))
  (check-true (<= (hash-ref mix-w62-2c 'zergling 0.0) 0.080001)
              (format "w62-p0-2c1: ZvZ vs >= 8 Roach+Hydra with ready RoachWarren hard-caps Zergling weight <= 0.08 (got ~a)"
                      (hash-ref mix-w62-2c 'zergling 0.0)))
  (define st-w62-2c-fl (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w62-2c-fl #t)
  (define out-w62-2c-fl (step-macro-engine! st-w62-2c-fl inp-w62-2c-dump))
  (check-false (orders-have-sym? (macro-step-output-orders out-w62-2c-fl) 'zergling)
               "w62-p0-2c2: High-bank (1100M/20G) ZvZ vs Roach+Hydra blocks Larva/mineral-dump Zergling flushes while gas flows")
  (define st-w62-2c-lair (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w62-2c-lair #t)
  (define out-w62-2c-lair
    (step-macro-engine!
     st-w62-2c-lair
     (mk-step-input #:frame 7300 #:race 'Zerg #:enemy-race 'Zerg
                    #:minerals 220 #:gas 130 #:supply-used 62 #:supply-cap 86 #:larva-count 3
                    #:mineral-harvesters 32 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1 'extractor 2)
                    #:open-slots (hasheq 'larva 3 'townhall-any 3 'townhall-hatch 3 'worker 38)
                    #:units (hasheq 'drone 38 'queen 4 'roach 6 'zergling 6 'overlord 11)
                    #:researched-upgrades '(metabolic-boost)
                    #:owm (mk-owm-summary #:frame 7300 #:enemy-race 'Zerg #:confirmed-bases 3
                                          #:believed-army-sup 20 #:believed-army-val 1200
                                          #:known-units (hasheq 'roach 6 'ravager 2)
                                          #:known-bldgs (hasheq 'hatchery 3 'roach-warren 1)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w62-2c-lair) 'lair)
                  (reservations-have-sym? (macro-step-output-reservations out-w62-2c-lair) 'lair))
              "w62-p0-2c3: ZvZ at 38w vs enemy Roaches escalates Lair at T1-core ahead of 4th Hatchery/extra Queens")
  (define st-w62-2c-hd (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w62-2c-hd #t)
  (define out-w62-2c-hd
    (step-macro-engine!
     st-w62-2c-hd
     (mk-step-input #:frame 8600 #:race 'Zerg #:enemy-race 'Zerg
                    #:minerals 240 #:gas 140 #:supply-used 72 #:supply-cap 100 #:larva-count 3
                    #:mineral-harvesters 33 #:gas-harvesters 9
                    #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'roach-warren 1 'extractor 3)
                    #:open-slots (hasheq 'larva 3 'townhall-any 3 'worker 42)
                    #:units (hasheq 'drone 42 'queen 4 'roach 10 'overlord 13)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution)
                    #:owm (mk-owm-summary #:frame 8600 #:enemy-race 'Zerg #:confirmed-bases 3
                                          #:believed-army-sup 30 #:believed-army-val 1900
                                          #:known-units (hasheq 'roach 10 'ravager 2)
                                          #:known-bldgs (hasheq 'hatchery 2 'lair 1 'roach-warren 1)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w62-2c-hd) 'hydralisk-den)
                  (reservations-have-sym? (macro-step-output-reservations out-w62-2c-hd) 'hydralisk-den))
              "w62-p0-2c4: ZvZ at 42w with ready Lair vs enemy Roaches escalates HydraliskDen at T1-core")

  ;; (W62-P0-2D) Early TvP 1-Base 3-Gate Chargelot Defense Pivot (#5189896 W61U)
  (define st-w62-2d (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w62-2d #t)
  (define out-w62-2d
    (step-macro-engine!
     st-w62-2d
     (mk-step-input #:frame 6048 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 340 #:gas 140 #:supply-used 42 #:supply-cap 62
                    #:mineral-harvesters 23 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 5 'barracks 1 'barracks-techlab 1
                                          'factory 1 'factory-techlab 1 'starport 1 'refinery 2)
                    #:open-slots (hasheq 'townhall-any 0 'barracks-techlab 1 'barracks-techlab-research 1
                                         'factory-techlab 1 'starport 1 'worker 29)
                    #:units (hasheq 'scv 29 'marine 3 'marauder 1)
                    #:owm (mk-owm-summary #:frame 6048 #:enemy-race 'Protoss #:confirmed-bases 2
                                          #:believed-army-sup 26 #:believed-army-val 1514
                                          #:known-units (hasheq 'zealot 12 'sentry 1)
                                          #:known-bldgs (hasheq 'nexus 2 'gateway 3)))))
  (define ords-w62-2d (macro-step-output-orders out-w62-2d))
  (define resv-w62-2d (macro-step-output-reservations out-w62-2d))
  (check-false (or (orders-have-sym? ords-w62-2d 'engineering-bay)
                   (reservations-have-sym? resv-w62-2d 'engineering-bay))
               "w62-p0-2d1: < 5:00 TvP vs 3-Gate 12 Zealots suppresses EngineeringBay")
  (check-true (and (or (orders-have-sym? ords-w62-2d 'barracks)
                       (reservations-have-sym? resv-w62-2d 'barracks))
                   (or (orders-have-sym? ords-w62-2d 'widow-mine)
                       (orders-have-sym? ords-w62-2d 'marauder)))
              "w62-p0-2d2: < 5:00 TvP vs 3-Gate 12 Zealots surges 2nd/3rd Barracks + WidowMine/Marauder defense")

  ;; (W62-P1-4A) Protoss Anti-Ghost/Cloak >= 3 Active Observer Cap (#5187477 W61 ranked)
  (define ed-w62-4a-ghosts (hasheq 'ghost 4.0 'marine 14.0 'siege-tank-sieged 6.0))
  (define inp-w62-4a-obs
    (mk-step-input #:frame 14400 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 420 #:gas 260 #:supply-used 112 #:supply-cap 160
                   #:mineral-harvesters 40 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 12 'gateway 6 'warp-gate 6 'cybernetics-core 1
                                         'robotics-facility 2 'twilight-council 1 'forge 1 'assimilator 6)
                   #:open-slots (hasheq 'robotics-facility 2 'warp-gate 6 'nexus 3 'worker 52)
                   #:units (hasheq 'probe 52 'stalker 12 'zealot 8 'immortal 3 'observer 2)
                   #:produced-units (hasheq 'observer 5) ; 3 prior Observer losses to Ghost/Scan snipes
                   #:owm (mk-owm-summary #:frame 14400 #:enemy-race 'Terran #:confirmed-bases 4 #:req-det? #t
                                         #:believed-army-sup 60 #:believed-army-val 4600
                                         #:known-units (hasheq 'ghost 4 'marine 14 'siege-tank-sieged 6)
                                         #:known-bldgs (hasheq 'orbital-command 4 'ghost-academy 1))))
  (check-true (>= (compute-mobile-detector-role-cap inp-w62-4a-obs 0.95 ed-w62-4a-ghosts) 3.0)
              "w62-p1-4a1: 3-base Protoss vs >= 3 Cloaked Ghosts maintains Observer role-cap >= 3.0")
  (check-true (> (compute-marginal-detector-net-value inp-w62-4a-obs #:n-det 2 #:cloak-risk 0.95 #:enemy-dist ed-w62-4a-ghosts) 0.0)
              "w62-p1-4a2: 3-base Protoss values 3rd active Observer positively vs Cloaked Ghosts even after prior Observer losses")
  (define ed-w62-4a-dts (hasheq 'dark-templar 2.0 'stalker 12.0 'zealot 8.0))
  (check-true (>= (compute-mobile-detector-role-cap inp-w62-4a-obs 0.95 ed-w62-4a-dts) 3.0)
              "w62-p1-4a3: 3-base Protoss vs >= 2 Dark Templars maintains Observer role-cap >= 3.0"))

;; =============================================================================
;; Wave 63 Lane 2 Regressions (W63-P0-2):
;;   1) Lift Protoss 5-WarpGate ceiling on 3-4b defend-rush & protoss-tech-heavy?
;;   2) PvP HighTemplar continuous suppression vs mass Blink Stalkers (>= 40%)
;;   3) Faster PvT anti-Tank FleetBeacon & Tempest transition before 9:00
;;   4) Widened early < 5:45 TvP 3-Gate Chargelot detector & greedy 3rd CC deferral
;; =============================================================================
(let ()
  ;; (W63-P0-2.1) Lift Protoss 5-WarpGate ceiling (#5189242, #5189677, #5187702)
  ;; 1a: 4-base 73-Probe Protoss in defend-rush with 5..8 Gateways and 1,100M banked scales past 5 to >= 8 Gates
  (define fp-w63-4b-dr
    (build-frame-perception
     12200
     (list (mk-fp-unit 1 'probe 32.0 32.0) (mk-fp-unit 2 'stalker 50.0 32.0)
           (mk-fp-unit 3 'immortal 51.0 32.0) (mk-fp-unit 4 'zealot 51.0 33.0))
     (list (mk-fp-unit 10 'nexus 32.0 32.0) (mk-fp-unit 11 'nexus 52.0 32.0)
           (mk-fp-unit 12 'nexus 72.0 32.0) (mk-fp-unit 13 'nexus 92.0 32.0))
     (list (mk-fp-unit 901 'roach 76.0 34.0) (mk-fp-unit 902 'roach 77.0 34.0)
           (mk-fp-unit 903 'roach 78.0 34.0) (mk-fp-unit 904 'roach 79.0 34.0)
           (mk-fp-unit 905 'hydralisk 80.0 34.0) (mk-fp-unit 906 'hydralisk 81.0 34.0)
           (mk-fp-unit 907 'hydralisk 82.0 34.0) (mk-fp-unit 908 'hydralisk 83.0 34.0)
           (mk-fp-unit 909 'zergling 76.0 35.0) (mk-fp-unit 910 'zergling 77.0 35.0))
     '()))
  (define owm-w63-4b-dr
    (mk-owm-summary #:frame 12200 #:enemy-race 'Zerg #:confirmed-bases 4
                    #:believed-army-sup 68 #:believed-army-val 4700 #:imminent-sup 38
                    #:known-units (hasheq 'roach 12 'hydralisk 14 'zergling 20)))
  (define (mk-w63-4b-dr-inp gw-cnt #:open-gw [open-gw 0])
    (mk-step-input #:frame 12200 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 1100 #:gas 180 #:supply-used 115 #:supply-cap 148
                   #:mineral-harvesters 55 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'nexus 4 'pylon 16 'gateway gw-cnt
                                         'cybernetics-core 1 'robotics-facility 1 'stargate 1
                                         'twilight-council 1 'forge 2 'assimilator 6)
                   #:open-slots (hasheq 'nexus 4 'gateway open-gw 'warp-gate open-gw
                                        'robotics-facility 0 'stargate 0 'worker 73)
                   #:units (hasheq 'probe 73 'stalker 8 'zealot 6 'immortal 2 'oracle 1)
                   #:researched-upgrades '(warp-gate-research charge blink
                                           protoss-ground-weapons-1 protoss-ground-armor-1)
                   #:perception fp-w63-4b-dr
                   #:owm owm-w63-4b-dr))
  (define st-w63-gw5 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w63-gw5 #t)
  (define out-w63-gw5 (step-macro-engine! st-w63-gw5 (mk-w63-4b-dr-inp 5 #:open-gw 5)))
  (define st-w63-gw7 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w63-gw7 #t)
  (define out-w63-gw7 (step-macro-engine! st-w63-gw7 (mk-w63-4b-dr-inp 7 #:open-gw 0)))
  (define st-w63-gw8 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w63-gw8 #t)
  (define out-w63-gw8 (step-macro-engine! st-w63-gw8 (mk-w63-4b-dr-inp 8 #:open-gw 0)))
  (check-true (and (eq? (macro-step-output-posture out-w63-gw5) 'defend-rush)
                   (orders-have-sym? (macro-step-output-orders out-w63-gw5) 'gateway)
                   (orders-have-sym? (macro-step-output-orders out-w63-gw7) 'gateway)
                   (orders-have-sym? (macro-step-output-orders out-w63-gw8) 'gateway))
              "w63-p0-2-gw1: 4-base 73-Probe Protoss in defend-rush with 1,100M scales past 5..8 Gateways toward 9")

  ;; 1b: 4-base 68-Probe protoss-tech-heavy? (sg-share < 0.40) with 7 Gates & 1,050M at supply 132 scales 8th+ Gateway
  (define st-w63-th7 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w63-th7 #t)
  (define inp-w63-th7
    (mk-step-input #:frame 14500 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 1050 #:gas 140 #:supply-used 132 #:supply-cap 170
                   #:mineral-harvesters 50 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'nexus 4 'pylon 16 'gateway 7
                                         'cybernetics-core 1 'robotics-facility 2 'robotics-bay 1
                                         'stargate 1 'fleet-beacon 1 'twilight-council 1 'forge 2 'assimilator 6)
                   #:total-bldgs (hasheq 'nexus 5 'pylon 16 'gateway 7
                                         'cybernetics-core 1 'robotics-facility 2 'robotics-bay 1
                                         'stargate 1 'fleet-beacon 1 'twilight-council 1 'forge 2 'assimilator 6)
                   #:open-slots (hasheq 'nexus 4 'warp-gate 0 'robotics-facility 0 'stargate 0 'worker 68)
                   #:units (hasheq 'probe 68 'stalker 12 'zealot 10 'immortal 3 'colossus 2 'tempest 1)
                   #:researched-upgrades '(warp-gate-research charge blink extended-thermal-lance
                                           protoss-ground-weapons-1 protoss-ground-armor-1
                                           protoss-ground-weapons-2 protoss-ground-armor-2)
                   #:owm (mk-owm-summary #:frame 14500 #:enemy-race 'Terran #:confirmed-bases 4
                                         #:believed-army-sup 68 #:believed-army-val 5200
                                         #:known-units (hasheq 'siege-tank-sieged 8 'marine 24 'marauder 8 'medivac 2))))
  (define out-w63-th7 (step-macro-engine! st-w63-th7 inp-w63-th7))
  (check-true (orders-have-sym? (macro-step-output-orders out-w63-th7) 'gateway)
              "w63-p0-2-gw2: 4-base protoss-tech-heavy? (sg-share < 0.40) with 1,050M & open supply scales 8th+ Gateway")

  ;; (W63-P0-2.2) PvP HighTemplar continuous suppression vs mass Blink Stalkers (#5189677)
  (define ed-w63-pvp-mass-stk (hasheq 'stalker 48.0 'immortal 6.0 'zealot 4.0))
  (define (mk-w63-pvp-ht-inp ht-cnt)
    (mk-step-input #:frame 14000 #:race 'Protoss #:enemy-race 'Protoss
                   #:minerals 450 #:gas 350 #:supply-used 120 #:supply-cap 160
                   #:mineral-harvesters 48 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'nexus 4 'pylon 14 'gateway 8 'warp-gate 8
                                         'cybernetics-core 1 'robotics-facility 2 'robotics-bay 1
                                         'twilight-council 1 'templar-archive 1 'forge 2 'assimilator 6)
                   #:open-slots (hasheq 'warp-gate 4 'robotics-facility 1 'worker 66)
                   #:units (hasheq 'probe 66 'stalker 10 'zealot 8 'immortal 4 'archon 2 'colossus 1 'high-templar ht-cnt)
                   #:researched-upgrades '(warp-gate-research blink charge psi-storm extended-thermal-lance)
                   #:owm (mk-owm-summary #:frame 14000 #:enemy-race 'Protoss #:confirmed-bases 4
                                         #:believed-army-sup 128 #:believed-army-val 10400
                                         #:known-units (hasheq 'stalker 48 'immortal 6 'zealot 4))))
  (define sc-w63-ht0 (score-candidate-combat-units (mk-w63-pvp-ht-inp 0) ed-w63-pvp-mass-stk))
  (define sc-w63-ht2 (score-candidate-combat-units (mk-w63-pvp-ht-inp 2) ed-w63-pvp-mass-stk))
  (define sc-w63-ht4 (score-candidate-combat-units (mk-w63-pvp-ht-inp 4) ed-w63-pvp-mass-stk))
  (define ht0-sc (hash-ref sc-w63-ht0 'high-templar 0.0))
  (define ht2-sc (hash-ref sc-w63-ht2 'high-templar 0.0))
  (define ht4-sc (hash-ref sc-w63-ht4 'high-templar 0.0))
  (check-true (and (> ht0-sc 0.0)
                   (<= ht2-sc (* 0.50 ht0-sc))
                   (<= ht4-sc ht2-sc)
                   (> (hash-ref sc-w63-ht2 'stalker 0.0) ht2-sc)
                   (> (hash-ref sc-w63-ht2 'immortal 0.0) ht2-sc)
                   (> (hash-ref sc-w63-ht2 'archon 0.0) ht2-sc))
              (format "w63-p0-2-ht1: PvP vs 48 Blink Stalkers suppresses HT smoothly past baseline (ht0=~a ht2=~a ht4=~a)"
                      ht0-sc ht2-sc ht4-sc))
  ;; Negative control: PvP vs low-Stalker Zealot/Immortal/Archon does NOT apply Stalker HT suppression
  (define ed-w63-pvp-z-imm (hasheq 'zealot 24.0 'immortal 6.0 'archon 4.0 'stalker 4.0))
  (define sc-w63-ht0-neg (score-candidate-combat-units (mk-w63-pvp-ht-inp 0) ed-w63-pvp-z-imm))
  (define sc-w63-ht2-neg (score-candidate-combat-units (mk-w63-pvp-ht-inp 2) ed-w63-pvp-z-imm))
  (check-true (> (hash-ref sc-w63-ht2-neg 'high-templar 0.0) (* 0.70 (hash-ref sc-w63-ht0-neg 'high-templar 0.001)))
              "w63-p0-2-ht2: Negative control - PvP vs low-Stalker (< 40%) army preserves HT weight at 2 HTs")

  ;; (W63-P0-2.3) Faster PvT Anti-Tank FleetBeacon & Tempest Transition before 9:00 (#5187702)
  ;; 3a: PvT at 7:08 (9600f) on 3 bases with 1 ready Stargate & 5 Gateways (< 6, testing bloat-pruner exemption)
  ;; facing 6 Siege Tanks promotes FleetBeacon at T1-core and boosts Tempest share
  (define inp-w63-pvt-fb-3b
    (mk-step-input #:frame 9600 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 420 #:gas 280 #:supply-used 98 #:supply-cap 134
                   #:mineral-harvesters 38 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 12 'gateway 5 'cybernetics-core 1
                                         'robotics-facility 1 'stargate 1 'twilight-council 1 'forge 1 'assimilator 5)
                   #:open-slots (hasheq 'warp-gate 3 'robotics-facility 1 'stargate 1 'worker 50)
                   #:units (hasheq 'probe 50 'stalker 10 'zealot 8 'immortal 2 'observer 1)
                   #:researched-upgrades '(warp-gate-research blink charge protoss-ground-weapons-1)
                   #:owm (mk-owm-summary #:frame 9600 #:enemy-race 'Terran #:confirmed-bases 3
                                         #:believed-army-sup 58 #:believed-army-val 4600
                                         #:known-units (hasheq 'siege-tank-sieged 6 'marine 18 'marauder 4 'medivac 2)
                                         #:known-bldgs (hasheq 'orbital-command 3 'barracks 4 'factory 2 'starport 1))))
  (define st-w63-fb3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w63-fb3 #t)
  (define out-w63-fb3 (step-macro-engine! st-w63-fb3 inp-w63-pvt-fb-3b))
  (check-true (and (> (hash-ref (macro-step-output-comp-mix out-w63-fb3) 'tempest 0.0) 0.12)
                   (or (orders-have-sym? (macro-step-output-orders out-w63-fb3) 'fleet-beacon)
                       (reservations-have-sym? (macro-step-output-reservations out-w63-fb3) 'fleet-beacon)))
              "w63-p0-2-fb1: PvT at 7:08 (9600f) on 3b with ready Stargate vs 6 Siege Tanks pins Tempest and starts FleetBeacon (unpruned)")
  ;; 3b: PvT at 7:08 (9600f) on 2 bases (38w) with existing Stargate vs 6 Siege Tanks starts FleetBeacon
  (define inp-w63-pvt-fb-2b
    (mk-step-input #:frame 9600 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 420 #:gas 280 #:supply-used 74 #:supply-cap 102
                   #:mineral-harvesters 28 #:gas-harvesters 10
                   #:ready-bldgs (hasheq 'nexus 2 'pylon 10 'gateway 4 'cybernetics-core 1
                                         'robotics-facility 1 'stargate 1 'twilight-council 1 'forge 1 'assimilator 4)
                   #:open-slots (hasheq 'warp-gate 2 'robotics-facility 1 'stargate 1 'worker 38)
                   #:units (hasheq 'probe 38 'stalker 8 'zealot 6 'immortal 2)
                   #:researched-upgrades '(warp-gate-research blink)
                   #:owm (mk-owm-summary #:frame 9600 #:enemy-race 'Terran #:confirmed-bases 2
                                         #:believed-army-sup 46 #:believed-army-val 3600
                                         #:known-units (hasheq 'siege-tank-sieged 6 'marine 14 'medivac 1)
                                         #:known-bldgs (hasheq 'orbital-command 2 'barracks 3 'factory 2 'starport 1))))
  (define st-w63-fb2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w63-fb2 #t)
  (define out-w63-fb2 (step-macro-engine! st-w63-fb2 inp-w63-pvt-fb-2b))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w63-fb2) 'fleet-beacon)
                  (reservations-have-sym? (macro-step-output-reservations out-w63-fb2) 'fleet-beacon))
              "w63-p0-2-fb2: PvT at 7:08 (9600f) on 2b with existing Stargate vs 6 Siege Tanks starts FleetBeacon")
  ;; 3c: PvT at 7:30 (10080f) on 3 bases (0 Stargates) vs 7 Siege Tanks opens Stargate early (before 8:30)
  (define inp-w63-pvt-sg-3b
    (mk-step-input #:frame 10080 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 480 #:gas 300 #:supply-used 106 #:supply-cap 142
                   #:mineral-harvesters 40 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 12 'gateway 6 'cybernetics-core 1
                                         'robotics-facility 1 'twilight-council 1 'forge 1 'assimilator 5)
                   #:open-slots (hasheq 'warp-gate 4 'robotics-facility 1 'worker 52)
                   #:units (hasheq 'probe 52 'stalker 12 'zealot 8 'immortal 3 'observer 1)
                   #:researched-upgrades '(warp-gate-research blink charge protoss-ground-weapons-1)
                   #:owm (mk-owm-summary #:frame 10080 #:enemy-race 'Terran #:confirmed-bases 3
                                         #:believed-army-sup 64 #:believed-army-val 5100
                                         #:known-units (hasheq 'siege-tank-sieged 7 'marine 20 'medivac 2)
                                         #:known-bldgs (hasheq 'orbital-command 3 'barracks 4 'factory 2 'starport 1))))
  (define st-w63-sg3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w63-sg3 #t)
  (define out-w63-sg3 (step-macro-engine! st-w63-sg3 inp-w63-pvt-sg-3b))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w63-sg3) 'stargate)
                  (reservations-have-sym? (macro-step-output-reservations out-w63-sg3) 'stargate))
              "w63-p0-2-fb3: PvT at 7:30 (10080f) on 3b (0 Stargates) vs 7 Siege Tanks proactively opens Stargate before 8:30")

  ;; (W63-P0-2.4) Widened Early < 5:45 TvP 3-Gate Chargelot Detector & 3rd CC Deferral (#5190006)
  ;; 4a: Fast 3rd Nexus (conf-b=3) + 3 Gateways + Twilight (0 Robo/SG) at 4:45 (6384f) triggers & defers greedy 3rd CC
  (define inp-w63-tvp-3b-twi
    (mk-step-input #:frame 6384 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 460 #:gas 140 #:supply-used 52 #:supply-cap 78
                   #:mineral-harvesters 28 #:gas-harvesters 6
                   #:ready-bldgs (hasheq 'orbital-command 2 'supply-depot 7 'barracks 2 'barracks-techlab 1
                                         'barracks-reactor 1 'factory 1 'factory-techlab 1 'starport 1 'refinery 2)
                   #:open-slots (hasheq 'townhall-any 0 'barracks-techlab 1 'barracks-reactor 2
                                        'factory-techlab 1 'starport 1 'worker 34)
                   #:units (hasheq 'scv 34 'marine 6 'marauder 2)
                   #:owm (mk-owm-summary #:frame 6384 #:enemy-race 'Protoss #:confirmed-bases 3
                                         #:believed-army-sup 14 #:believed-army-val 900
                                         #:known-units (hasheq 'zealot 2 'stalker 2)
                                         #:known-bldgs (hasheq 'nexus 3 'gateway 3 'twilight-council 1))))
  (check-true (detect-early-tvp-3gate-chargelot-rush? inp-w63-tvp-3b-twi (hasheq 'zealot 2.0 'stalker 2.0))
              "w63-p0-2-tvp1: Fast-3rd (conf-b=3) 3-Gate + Twilight (0 Robo/SG) at 4:45 triggers early TvP Chargelot detector")
  (define st-w63-tvp (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w63-tvp #t)
  (define out-w63-tvp (step-macro-engine! st-w63-tvp inp-w63-tvp-3b-twi))
  (define ords-w63-tvp (macro-step-output-orders out-w63-tvp))
  (define resv-w63-tvp (macro-step-output-reservations out-w63-tvp))
  (check-false (or (orders-have-sym? ords-w63-tvp 'command-center)
                   (reservations-have-sym? resv-w63-tvp 'command-center))
               "w63-p0-2-tvp2: Fast-3rd 3-Gate + Twilight at 4:45 defers greedy 3rd CC until defensive Rax/Fac/Bunker floor met")
  (check-true (or (orders-have-sym? ords-w63-tvp 'barracks)
                  (reservations-have-sym? resv-w63-tvp 'barracks))
              "w63-p0-2-tvp3: Freed 3rd CC minerals immediately build 3rd Barracks ahead of 3rd CC")
  ;; Once 3rd Barracks is down (or minerals >= 560), freed 3rd CC minerals also place front Bunker
  (define st-w63-tvp-bnk (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w63-tvp-bnk #t)
  (define out-w63-tvp-bnk
    (step-macro-engine! st-w63-tvp-bnk
                        (struct-copy macro-step-input inp-w63-tvp-3b-twi [minerals 580])))
  (check-true (and (not (orders-have-sym? (macro-step-output-orders out-w63-tvp-bnk) 'command-center))
                   (orders-have-sym? (macro-step-output-orders out-w63-tvp-bnk) 'barracks)
                   (orders-have-sym? (macro-step-output-orders out-w63-tvp-bnk) 'bunker))
              "w63-p0-2-tvp3b: With 580M, deferred 3rd CC funds both 3rd Barracks and front Bunker together")

  ;; 4b: 5 Zealots at 5:15 (7056f < 7728f) on conf-b=3 triggers detector
  (define inp-w63-tvp-5z
    (struct-copy macro-step-input inp-w63-tvp-3b-twi
                 [frame 7056]
                 [owm (mk-owm-summary #:frame 7056 #:enemy-race 'Protoss #:confirmed-bases 3
                                      #:believed-army-sup 18 #:believed-army-val 1000
                                      #:known-units (hasheq 'zealot 5)
                                      #:known-bldgs (hasheq 'nexus 3 'gateway 3))]))
  (check-true (detect-early-tvp-3gate-chargelot-rush? inp-w63-tvp-5z (hasheq 'zealot 5.0))
              "w63-p0-2-tvp4: Fast-3rd (conf-b=3) 3-Gate + 5 Zealots at 5:15 (< 5:45) triggers early TvP Chargelot detector")

  ;; 4c: Negative controls - 1-Gate expand, 3-Gate + Robo, 3-Gate + Stargate, and >= 5:45 do NOT false-positive
  (define inp-w63-tvp-1ge
    (struct-copy macro-step-input inp-w63-tvp-3b-twi
                 [owm (mk-owm-summary #:frame 6384 #:enemy-race 'Protoss #:confirmed-bases 2
                                      #:known-units (hasheq 'stalker 2)
                                      #:known-bldgs (hasheq 'nexus 2 'gateway 1 'twilight-council 1))]))
  (define inp-w63-tvp-robo
    (struct-copy macro-step-input inp-w63-tvp-3b-twi
                 [owm (mk-owm-summary #:frame 6384 #:enemy-race 'Protoss #:confirmed-bases 3
                                      #:known-units (hasheq 'stalker 4 'zealot 2)
                                      #:known-bldgs (hasheq 'nexus 3 'gateway 3 'twilight-council 1 'robotics-facility 1))]))
  (define inp-w63-tvp-sg
    (struct-copy macro-step-input inp-w63-tvp-3b-twi
                 [owm (mk-owm-summary #:frame 6384 #:enemy-race 'Protoss #:confirmed-bases 3
                                      #:known-units (hasheq 'stalker 3 'zealot 2)
                                      #:known-bldgs (hasheq 'nexus 3 'gateway 3 'twilight-council 1 'stargate 1))]))
  (define inp-w63-tvp-late
    (struct-copy macro-step-input inp-w63-tvp-3b-twi [frame 7800]))
  (check-false (detect-early-tvp-3gate-chargelot-rush? inp-w63-tvp-1ge (hasheq 'stalker 2.0))
               "w63-p0-2-tvp5: Negative control - 1-Gate expand with Twilight does not false-positive")
  (check-false (detect-early-tvp-3gate-chargelot-rush? inp-w63-tvp-robo (hasheq 'stalker 4.0 'zealot 2.0))
               "w63-p0-2-tvp6: Negative control - 3-Gate + Twilight + Robo macro opener does not false-positive")
  (check-false (detect-early-tvp-3gate-chargelot-rush? inp-w63-tvp-sg (hasheq 'stalker 3.0 'zealot 2.0))
               "w63-p0-2-tvp7: Negative control - 3-Gate + Twilight + Stargate macro opener does not false-positive")
  (check-false (detect-early-tvp-3gate-chargelot-rush? inp-w63-tvp-late (hasheq 'zealot 2.0))
               "w63-p0-2-tvp8: Negative control - frame >= 7728 (>= 5:45) closes early Chargelot window"))

;; =============================================================================
;; Wave 64 Phase 2 Lane 1 (W64-P0-1): Pro Army-Size Supply-Density Ramp,
;; M/G Income+Bank Stoichiometry Pairing, Geometric Footprint Crowding Scaling,
;; Late Stalker/Tempest Caps, & Archon/Ultralisk/BroodLord/TvP-Ghost/Medivac Unblock
;; =============================================================================
(let ()
  ;; 1. Continuous convex army-supply shadow price (`compute-army-supply-shadow-price`)
  (define lam-s-40  (compute-army-supply-shadow-price 40.0 95.0))
  (define lam-s-55  (compute-army-supply-shadow-price 55.0 120.0))
  (define lam-s-90  (compute-army-supply-shadow-price 90.0 155.0))
  (define lam-s-120 (compute-army-supply-shadow-price 120.0 190.0))
  (define lam-s-125 (compute-army-supply-shadow-price 125.0 196.0))
  (check-true (and (= lam-s-40 0.0) (= lam-s-55 0.0))
              "w64-p0-1-s1: Army-supply shadow price lam-s stays 0.0 at <= 55 army supply (sub-maxout)")
  (check-true (and (>= lam-s-90 40.0) (<= lam-s-90 65.0))
              (format "w64-p0-1-s2: Army-supply shadow price lam-s ramps cleanly to 40..65 at 90 army supply (got ~a)" lam-s-90))
  (check-true (and (>= lam-s-120 110.0) (<= lam-s-125 155.0) (> lam-s-125 lam-s-120) (> lam-s-120 lam-s-90))
              (format "w64-p0-1-s3: Army-supply shadow price lam-s ramps monotonically to 110..155 at 120..125+ maxout (120=~a, 125=~a)"
                      lam-s-120 lam-s-125))

  ;; 2. M/G income + bank stoichiometry (`compute-funding-wait-horizon`)
  (define inp-mg-tight
    (mk-step-input #:frame 9000 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 350 #:gas 180 #:supply-used 95 #:supply-cap 140
                   #:mineral-harvesters 36 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 3 'assimilator 4)))
  (define inp-mg-surplus-3k
    (mk-step-input #:frame 20000 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 3000 #:gas 1000 #:supply-used 170 #:supply-cap 200
                   #:mineral-harvesters 48 #:gas-harvesters 20
                   #:ready-bldgs (hasheq 'nexus 5 'assimilator 8)))
  (define inp-mg-surplus-8k
    (mk-step-input #:frame 26000 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 8000 #:gas 2000 #:supply-used 195 #:supply-cap 200
                   #:mineral-harvesters 48 #:gas-harvesters 20
                   #:ready-bldgs (hasheq 'nexus 5 'assimilator 8)))
  (define-values (_am1 _ag1 _nm1 _ng1 _th1 lam-m-tight lam-g-tight)
    (compute-funding-wait-horizon inp-mg-tight #:m-rate-sec 28.0 #:g-rate-sec 10.0))
  (define-values (_am2 _ag2 _nm2 _ng2 _th2 lam-m-3k lam-g-3k)
    (compute-funding-wait-horizon inp-mg-surplus-3k #:m-rate-sec 42.0 #:g-rate-sec 14.0))
  (define-values (_am3 _ag3 _nm3 _ng3 _th3 lam-m-8k lam-g-8k)
    (compute-funding-wait-horizon inp-mg-surplus-8k #:m-rate-sec 42.0 #:g-rate-sec 14.0))
  (check-true (and (> lam-m-tight 0.95)
                   (>= lam-m-3k 0.22) (<= lam-m-3k 0.38)
                   (>= lam-m-8k 0.20) (<= lam-m-8k 0.28)
                   (< lam-g-8k 1.50))
              (format "w64-p0-1-mg1: M/G stoichiometry keeps lam-m approx 1.0 tight (~a), decays smoothly to 0.22..0.35 on 3k..8kM (~a, ~a), and relaxes slack 2kG lam-g (~a)"
                      lam-m-tight lam-m-3k lam-m-8k lam-g-8k))

  ;; 3. Protoss army-size & bank curves (40 / 85 / 125 army supply, 500M / 3000M / 8000M):
  ;;    Stalker decays sharply, Chargelot + Archon rise, PvP ground never bloats Tempest, and HT->Archon merges past 4 Storm HTs.
  (define p-w64-rdy
    (hasheq 'nexus 5 'gateway 10 'cybernetics-core 1 'twilight-council 1 'templar-archive 1
            'robotics-facility 2 'robotics-bay 1 'stargate 2 'fleet-beacon 1 'assimilator 8))
  (define p-w64-upgs
    '(warp-gate-research charge blink psi-storm extended-thermal-lance
      protoss-ground-weapons-2 protoss-ground-armor-2))
  (define ed-pvp-w64 (hasheq 'zealot 18.0 'stalker 14.0 'immortal 6.0 'archon 6.0 'colossus 2.0))
  (define inp-pvp-40
    (mk-step-input #:frame 10000 #:race 'Protoss #:enemy-race 'Protoss
                   #:minerals 500 #:gas 200 #:supply-used 100 #:supply-cap 160
                   #:mineral-harvesters 44 #:gas-harvesters 16
                   #:ready-bldgs p-w64-rdy
                   #:units (hasheq 'probe 60 'stalker 10 'zealot 4 'immortal 3)
                   #:researched-upgrades p-w64-upgs))
  (define inp-pvp-85
    (mk-step-input #:frame 18000 #:race 'Protoss #:enemy-race 'Protoss
                   #:minerals 3000 #:gas 1000 #:supply-used 155 #:supply-cap 200
                   #:mineral-harvesters 48 #:gas-harvesters 22
                   #:ready-bldgs p-w64-rdy
                   #:units (hasheq 'probe 70 'stalker 18 'zealot 12 'immortal 5 'archon 2)
                   #:researched-upgrades p-w64-upgs))
  (define inp-pvp-125
    (mk-step-input #:frame 26000 #:race 'Protoss #:enemy-race 'Protoss
                   #:minerals 8000 #:gas 2000 #:supply-used 195 #:supply-cap 200
                   #:mineral-harvesters 48 #:gas-harvesters 22
                   #:ready-bldgs p-w64-rdy
                   #:units (hasheq 'probe 70 'stalker 22 'zealot 14 'immortal 6 'archon 2 'tempest 6)
                   #:researched-upgrades p-w64-upgs))
  (define sc-pvp-40  (score-candidate-combat-units inp-pvp-40  ed-pvp-w64 #:m-rate-sec 28.0 #:g-rate-sec 10.0))
  (define sc-pvp-85  (score-candidate-combat-units inp-pvp-85  ed-pvp-w64 #:m-rate-sec 40.0 #:g-rate-sec 14.0))
  (define sc-pvp-125 (score-candidate-combat-units inp-pvp-125 ed-pvp-w64 #:m-rate-sec 42.0 #:g-rate-sec 14.0))
  (define mix-pvp-40  (compute-target-comp-mix 'Protoss sc-pvp-40  ed-pvp-w64 (hasheq) #:ready-bldgs p-w64-rdy #:avail-min 500  #:avail-gas 200  #:frame 10000))
  (define mix-pvp-125 (compute-target-comp-mix 'Protoss sc-pvp-125 ed-pvp-w64 (hasheq) #:ready-bldgs p-w64-rdy #:avail-min 8000 #:avail-gas 2000 #:frame 26000))
  (check-true (and (< (hash-ref sc-pvp-125 'stalker 0.0) (* 0.50 (hash-ref sc-pvp-40 'stalker 0.001)))
                   (< (hash-ref mix-pvp-125 'stalker 0.0) (hash-ref mix-pvp-40 'stalker 0.0))
                   (<= (hash-ref mix-pvp-125 'stalker 0.0) 0.10))
              (format "w64-p0-1-p1: PvP Stalker decays from 40->125 supply (40=~a, 125=~a)"
                      (hash-ref mix-pvp-40 'stalker 0.0) (hash-ref mix-pvp-125 'stalker 0.0)))
  (check-true (and (>= (hash-ref mix-pvp-125 'archon 0.0) 0.14)
                   (> (hash-ref mix-pvp-125 'archon 0.0) (hash-ref mix-pvp-40 'archon 0.0))
                   (>= (hash-ref mix-pvp-125 'zealot 0.0) 0.18)
                   (<= (hash-ref mix-pvp-125 'tempest 0.0) 0.10))
              (format "w64-p0-1-p2: PvP 125sup elevates Archon+Chargelot and blocks ground-vs-ground Tempest bloat (mix=~a)" mix-pvp-125))
  (check-true (> (hash-ref sc-pvp-85 'archon 0.0) (hash-ref sc-pvp-85 'stalker 0.0))
              "w64-p0-1-p3: At 85 army supply / 3000M bank, Archon outscores Stalker in PvP")

  ;; Archon HT-preserve deadlock fix: 6 live HTs with Psi Storm researched still merges excess HTs (> 4 preserved) into Archon
  (define st-w64-arch (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w64-arch #t)
  (define out-w64-arch
    (step-macro-engine!
     st-w64-arch
     (mk-step-input #:frame 22000 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 4000 #:gas 1500 #:supply-used 180 #:supply-cap 200
                    #:mineral-harvesters 48 #:gas-harvesters 20
                    #:ready-bldgs p-w64-rdy
                    #:open-slots (hasheq 'warp-gate 8 'gateway 8 'high-templar 6 'robotics-facility 2 'stargate 2 'worker 68)
                    #:units (hasheq 'probe 68 'zealot 12 'stalker 14 'immortal 4 'colossus 2 'high-templar 6 'archon 0)
                    #:researched-upgrades p-w64-upgs
                    #:owm (mk-owm-summary #:frame 22000 #:enemy-race 'Protoss #:confirmed-bases 5
                                          #:believed-army-sup 110 #:believed-army-val 7500
                                          #:known-units (hasheq 'zealot 18 'stalker 14 'immortal 6 'archon 6 'colossus 2)
                                          #:known-bldgs (hasheq 'nexus 5 'gateway 10 'robotics-facility 2 'templar-archive 1)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-w64-arch) 'archon)
              "w64-p0-1-p4: 6 live High Templars with Psi Storm researched merges surplus HTs (> 4 preserved) into Archon")

  ;; 4. Terran curves (40 -> 125 army supply, 500M -> 8000M), TvP Ghost race-trap unblock, & Medivac Bio scaling
  (define t-w64-rdy
    (hasheq 'orbital-command 5 'supply-depot 24 'barracks 8 'barracks-techlab 3 'barracks-reactor 5
            'factory 2 'factory-techlab 2 'starport 2 'starport-reactor 2 'ghost-academy 1
            'armory 1 'engineering-bay 2 'fusion-core 1 'refinery 8))
  (define t-w64-upgs
    '(stimpack combat-shield concussive-shells terran-infantry-weapons-2 terran-infantry-armor-2))
  (define ed-tvp-w64 (hasheq 'zealot 20.0 'stalker 12.0 'archon 6.0 'colossus 3.0 'high-templar 4.0))
  (define inp-tvp-40
    (mk-step-input #:frame 10000 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 500 #:gas 200 #:supply-used 100 #:supply-cap 160
                   #:mineral-harvesters 44 #:gas-harvesters 16
                   #:ready-bldgs t-w64-rdy
                   #:units (hasheq 'scv 60 'marine 16 'marauder 6 'medivac 2 'siege-tank 2)
                   #:researched-upgrades t-w64-upgs))
  (define inp-tvp-125
    (mk-step-input #:frame 26000 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 8000 #:gas 2000 #:supply-used 195 #:supply-cap 200
                   #:mineral-harvesters 48 #:gas-harvesters 22
                   #:ready-bldgs t-w64-rdy
                   #:units (hasheq 'scv 70 'marine 32 'marauder 16 'medivac 6 'siege-tank 6 'ghost 2)
                   #:researched-upgrades t-w64-upgs))
  (define sc-tvp-40  (score-candidate-combat-units inp-tvp-40  ed-tvp-w64 #:m-rate-sec 28.0 #:g-rate-sec 10.0))
  (define sc-tvp-125 (score-candidate-combat-units inp-tvp-125 ed-tvp-w64 #:m-rate-sec 42.0 #:g-rate-sec 14.0))
  (define mix-tvp-40  (compute-target-comp-mix 'Terran sc-tvp-40  ed-tvp-w64 (hasheq) #:ready-bldgs t-w64-rdy #:avail-min 500  #:avail-gas 200  #:frame 10000))
  (define mix-tvp-125 (compute-target-comp-mix 'Terran sc-tvp-125 ed-tvp-w64 (hasheq) #:ready-bldgs t-w64-rdy #:avail-min 8000 #:avail-gas 2000 #:frame 26000))
  (check-true (and (>= (hash-ref mix-tvp-125 'marine 0.0) 0.25)
                   (< (hash-ref mix-tvp-125 'siege-tank 0.0) (* 0.50 (hash-ref mix-tvp-40 'siege-tank 0.001)))
                   (<= (hash-ref mix-tvp-125 'siege-tank 0.0) 0.12)
                   (>= (hash-ref mix-tvp-125 'liberator 0.0) 0.05)
                   (>= (hash-ref mix-tvp-125 'ghost 0.0) 0.10))
              (format "w64-p0-1-t1: TvP 125sup shifts from Tank bloat to Marine+Marauder+Ghost+Liberator (40=~a, 125=~a)"
                      mix-tvp-40 mix-tvp-125))

  ;; TvP Ghost avail-gas >= 125 race-trap fix: at 95G with active gas inflow (0 Ghosts, ready GhostAcademy + open RaxTechLab),
  ;; Marauders/excess Tanks yield gas so gas reaches 125G WITHOUT leaking sav=ghost, while Marines train freely!
  (define st-w64-gh-race (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w64-gh-race #t)
  (define out-w64-gh-race
    (step-macro-engine!
     st-w64-gh-race
     (mk-step-input #:frame 20000 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 600 #:gas 95 #:supply-used 150 #:supply-cap 200
                    #:mineral-harvesters 48 #:gas-harvesters 18
                    #:ready-bldgs t-w64-rdy
                    #:open-slots (hasheq 'barracks-techlab 3 'barracks-reactor 8 'factory-techlab 2 'starport-reactor 4 'worker 66)
                    #:units (hasheq 'scv 66 'marine 26 'marauder 12 'siege-tank 5 'medivac 5 'ghost 0)
                    #:researched-upgrades t-w64-upgs
                    #:owm (mk-owm-summary #:frame 20000 #:enemy-race 'Protoss #:confirmed-bases 5
                                          #:believed-army-sup 95 #:believed-army-val 6800
                                          #:known-units (hasheq 'zealot 20 'stalker 12 'archon 6 'colossus 3 'high-templar 4)
                                          #:known-bldgs (hasheq 'nexus 5 'gateway 8 'templar-archive 1 'robotics-facility 1)))))
  (check-true (and (not (reservations-have-sym? (macro-step-output-reservations out-w64-gh-race) 'ghost))
                   (not (orders-have-sym? (macro-step-output-orders out-w64-gh-race) 'marauder))
                   (orders-have-sym? (macro-step-output-orders out-w64-gh-race) 'marine))
              (format "w64-p0-1-t2: Ready GhostAcademy at 95G yields Marauder gas theft (0 sav=ghost lock) while Marines train freely (ords=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w64-gh-race))))

  ;; Terran Medivac scaling: 60 Bio supply at 3 Medivacs (6 sup < 0.85 * 13.2) actively trains Medivacs ahead of Tank #5+ / Liberator
  (define st-w64-med (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w64-med #t)
  (define out-w64-med
    (step-macro-engine!
     st-w64-med
     (mk-step-input #:frame 21000 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 750 #:gas 450 #:supply-used 154 #:supply-cap 200
                    #:mineral-harvesters 48 #:gas-harvesters 18
                    #:ready-bldgs t-w64-rdy
                    #:open-slots (hasheq 'barracks-techlab 2 'barracks-reactor 6 'factory-techlab 2 'starport-reactor 4 'worker 66)
                    #:units (hasheq 'scv 66 'marine 36 'marauder 12 'siege-tank 5 'medivac 3 'ghost 4)
                    #:researched-upgrades t-w64-upgs
                    #:owm (mk-owm-summary #:frame 21000 #:enemy-race 'Protoss #:confirmed-bases 5
                                          #:believed-army-sup 95 #:believed-army-val 6800
                                          #:known-units (hasheq 'zealot 20 'stalker 12 'archon 6 'colossus 3 'high-templar 4)
                                          #:known-bldgs (hasheq 'nexus 5 'gateway 8 'templar-archive 1 'robotics-facility 1)))))
  (check-true (and (>= (hash-ref (macro-step-output-comp-mix out-w64-med) 'medivac 0.0) 0.11)
                   (orders-have-sym? (macro-step-output-orders out-w64-med) 'medivac))
              (format "w64-p0-1-t3: 68 Bio supply at 3 Medivacs targets >=11%% and trains Medivacs (ords=~a, res=~a, mix=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w64-med))
                      (macro-step-output-reservations out-w64-med)
                      (macro-step-output-comp-mix out-w64-med)))

  ;; 5. Zerg army-size curves (Ravager decays, Ultralisk & ZvP Brood Lord unblock)
  (define z-w64-rdy
    (hasheq 'hatchery 5 'spawning-pool 1 'roach-warren 1 'baneling-nest 1 'lair 1
            'hydralisk-den 1 'lurker-den 1 'infestation-pit 1 'spire 1 'hive 1
            'greater-spire 1 'ultralisk-cavern 1 'extractor 8))
  (define z-w64-upgs
    '(metabolic-boost glial-reconstitution grooved-spines muscular-augments
      chitinous-plating anabolic-synthesis))
  (define ed-zvt-w64 (hasheq 'marine 35.0 'marauder 15.0 'medivac 6.0 'siege-tank 4.0 'ghost 3.0 'liberator 3.0))
  (define inp-zvt-40
    (mk-step-input #:frame 10000 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 500 #:gas 200 #:supply-used 100 #:supply-cap 160 #:larva-count 8
                   #:mineral-harvesters 44 #:gas-harvesters 16
                   #:ready-bldgs z-w64-rdy
                   #:units (hasheq 'drone 60 'zergling 20 'roach 8 'ravager 4)
                   #:researched-upgrades z-w64-upgs))
  (define inp-zvt-125
    (mk-step-input #:frame 26000 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 4000 #:gas 1500 #:supply-used 192 #:supply-cap 200 #:larva-count 12
                   #:mineral-harvesters 48 #:gas-harvesters 22
                   #:ready-bldgs z-w64-rdy
                   #:open-slots (hasheq 'larva 12 'townhall-any 5 'worker 70)
                   #:units (hasheq 'drone 70 'zergling 30 'baneling 12 'roach 12 'ravager 8 'hydralisk 16 'lurker 4 'ultralisk 0)
                   #:researched-upgrades z-w64-upgs
                   #:owm (mk-owm-summary #:frame 26000 #:enemy-race 'Terran #:confirmed-bases 5
                                         #:believed-army-sup 110 #:believed-army-val 7200
                                         #:known-units (hasheq 'marine 35 'marauder 15 'medivac 6 'siege-tank 4 'ghost 3 'liberator 3)
                                         #:known-bldgs (hasheq 'orbital-command 5 'barracks 8 'factory 2 'starport 2))))
  (define sc-zvt-40  (score-candidate-combat-units inp-zvt-40  ed-zvt-w64 #:m-rate-sec 28.0 #:g-rate-sec 10.0))
  (define sc-zvt-125 (score-candidate-combat-units inp-zvt-125 ed-zvt-w64 #:m-rate-sec 42.0 #:g-rate-sec 15.0))
  (define mix-zvt-125 (compute-target-comp-mix 'Zerg sc-zvt-125 ed-zvt-w64 (hasheq) #:ready-bldgs z-w64-rdy #:avail-min 4000 #:avail-gas 1500 #:frame 26000))
  (check-true (and (< (hash-ref sc-zvt-125 'ravager 0.0) (* 0.35 (hash-ref sc-zvt-40 'ravager 0.001)))
                   (= (hash-ref mix-zvt-125 'ravager 0.0) 0.0)
                   (>= (hash-ref mix-zvt-125 'ultralisk 0.0) 0.20))
              (format "w64-p0-1-z1: ZvT 125sup decays Ravager steeply and elevates Ultralisk core (rav40=~a, rav125=~a, mix=~a)"
                      (hash-ref sc-zvt-40 'ravager 0.0) (hash-ref sc-zvt-125 'ravager 0.0) mix-zvt-125))
  (define st-w64-ultra (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w64-ultra #t)
  (define out-w64-ultra
    (step-macro-engine!
     st-w64-ultra
     (mk-step-input #:frame 26000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 4000 #:gas 1500 #:supply-used 178 #:supply-cap 200 #:larva-count 12
                    #:mineral-harvesters 48 #:gas-harvesters 22
                    #:ready-bldgs z-w64-rdy
                    #:open-slots (hasheq 'larva 12 'townhall-any 5 'worker 68)
                    #:units (hasheq 'drone 68 'zergling 24 'baneling 10 'roach 10 'ravager 6 'hydralisk 14 'lurker 4 'ultralisk 0)
                    #:researched-upgrades z-w64-upgs
                    #:owm (mk-owm-summary #:frame 26000 #:enemy-race 'Terran #:confirmed-bases 5
                                          #:believed-army-sup 110 #:believed-army-val 7200
                                          #:known-units (hasheq 'marine 35 'marauder 15 'medivac 6 'siege-tank 4 'ghost 3 'liberator 3)
                                          #:known-bldgs (hasheq 'orbital-command 5 'barracks 8 'factory 2 'starport 2)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-w64-ultra) 'ultralisk)
              (format "w64-p0-1-z2: Ready UltraliskCavern + Hive in ZvT actively trains Ultralisks (ords=~a, res=~a, mix=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w64-ultra))
                      (macro-step-output-reservations out-w64-ultra)
                      (macro-step-output-comp-mix out-w64-ultra)))

  ;; ZvP Hive 4+ base with mixed Protoss air (~30% air share) unblocks Brood Lord escalation
  (define st-w64-zvp-bl (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w64-zvp-bl #t)
  (define out-w64-zvp-bl
    (step-macro-engine!
     st-w64-zvp-bl
     (mk-step-input #:frame 23000 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 2600 #:gas 1100 #:supply-used 178 #:supply-cap 200 #:larva-count 10
                    #:mineral-harvesters 48 #:gas-harvesters 20
                    #:ready-bldgs z-w64-rdy
                    #:open-slots (hasheq 'larva 10 'corruptor 8 'townhall-any 5 'worker 68)
                    #:units (hasheq 'drone 68 'zergling 20 'hydralisk 14 'lurker 6 'corruptor 8 'brood-lord 0)
                    #:researched-upgrades z-w64-upgs
                    #:owm (mk-owm-summary #:frame 23000 #:enemy-race 'Protoss #:confirmed-bases 5
                                          #:believed-army-sup 105 #:believed-army-val 7800
                                          #:known-units (hasheq 'carrier 3 'zealot 14 'stalker 12 'immortal 4 'archon 5 'high-templar 3)
                                          #:known-bldgs (hasheq 'nexus 5 'gateway 8 'stargate 2 'fleet-beacon 1 'templar-archive 1)))))
  (check-true (and (>= (hash-ref (macro-step-output-comp-mix out-w64-zvp-bl) 'brood-lord 0.0) 0.12)
                   (orders-have-sym? (macro-step-output-orders out-w64-zvp-bl) 'brood-lord))
              (format "w64-p0-1-z3: ZvP Hive with mixed Protoss air unblocks Brood Lord share & morph orders (mix=~a, ords=~a)"
                      (macro-step-output-comp-mix out-w64-zvp-bl)
                      (map macro-order-sym (macro-step-output-orders out-w64-zvp-bl)))))

;; =============================================================================
;; Wave 65 Phase 2 Lane 4 (W65-P1-4):
;;   (a) PvT Anti-Cyclone Lock-On physics (Chargelot+Archon+Disruptor over Stalkers)
;;       & premature <10m PvT Stargate escrow suppression vs pure ground Mech/Bio
;;   (b) Ready Templar Archive strong midgame Archon share & 4-HT -> Archon merge
;;   (c) 70-supply Bio-Tank Terran >= 6 Medivacs & Starport priority (< 0.65x floor)
;;   (d) TvT vs >= 12 Medivacs or >= 4 Banshees boosts Vikings + 1-2 detector Ravens
;; =============================================================================
(let ()
  ;; (a1) PvT vs 14 Cyclones + 6 Widow Mines shifts share away from Armored Stalkers
  ;;      toward non-Armored Chargelot + Archon + Disruptor (#5187628)
  (define ed-w65-cyclones
    (hasheq 'cyclone 14.0 'widow-mine-burrowed 6.0 'marine 8.0))
  (define p-w65-cyc-rdy
    (hasheq 'nexus 3 'pylon 12 'gateway 8 'warp-gate 8 'cybernetics-core 1
            'twilight-council 1 'templar-archive 1 'robotics-facility 2 'robotics-bay 1
            'forge 1 'assimilator 6))
  (define inp-w65-pvt-cyc
    (mk-step-input #:frame 11800 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 580 #:gas 360 #:supply-used 108 #:supply-cap 154
                   #:mineral-harvesters 40 #:gas-harvesters 14
                   #:ready-bldgs p-w65-cyc-rdy
                   #:open-slots (hasheq 'warp-gate 6 'robotics-facility 2 'worker 54)
                   #:units (hasheq 'probe 54 'stalker 8 'zealot 6 'immortal 2 'observer 1)
                   #:researched-upgrades '(warp-gate-research charge blink protoss-ground-weapons-1)
                   #:owm (mk-owm-summary #:frame 11800 #:enemy-race 'Terran #:confirmed-bases 3
                                         #:believed-army-sup 62 #:believed-army-val 4500
                                         #:known-units (hasheq 'cyclone 14 'widow-mine-burrowed 6 'marine 8)
                                         #:known-bldgs (hasheq 'orbital-command 3 'factory 3 'barracks 1))))
  (define sc-w65-cyc (score-candidate-combat-units inp-w65-pvt-cyc ed-w65-cyclones #:m-rate-sec 30.0 #:g-rate-sec 12.0))
  (define mix-w65-cyc
    (compute-target-comp-mix 'Protoss sc-w65-cyc ed-w65-cyclones
                             (hasheq 'stalker 0.45 'zealot 0.30 'immortal 0.25)
                             #:ready-bldgs p-w65-cyc-rdy #:avail-min 580 #:avail-gas 360 #:frame 11800))
  (define cyc-cad-sh (+ (hash-ref mix-w65-cyc 'zealot 0.0)
                        (hash-ref mix-w65-cyc 'archon 0.0)
                        (hash-ref mix-w65-cyc 'disruptor 0.0)))
  (define cyc-stk-sh (hash-ref mix-w65-cyc 'stalker 0.0))
  (check-true (and (> (hash-ref sc-w65-cyc 'zealot 0.0) (hash-ref sc-w65-cyc 'stalker 0.0))
                   (> (hash-ref sc-w65-cyc 'archon 0.0) (hash-ref sc-w65-cyc 'stalker 0.0))
                   (> (hash-ref sc-w65-cyc 'disruptor 0.0) (hash-ref sc-w65-cyc 'stalker 0.0)))
              (format "w65-p1-4a1: PvT vs 14 Cyclones scores Chargelot/Archon/Disruptor strictly above Armored Stalker (z=~a, a=~a, d=~a, s=~a)"
                      (hash-ref sc-w65-cyc 'zealot 0.0) (hash-ref sc-w65-cyc 'archon 0.0)
                      (hash-ref sc-w65-cyc 'disruptor 0.0) (hash-ref sc-w65-cyc 'stalker 0.0)))
  (check-true (and (>= cyc-cad-sh 0.55)
                   (<= cyc-stk-sh 0.14)
                   (> cyc-cad-sh (* 3.0 cyc-stk-sh)))
              (format "w65-p1-4a2: PvT vs 14 Cyclones shifts comp-mix to Chargelot+Archon+Disruptor (>= 0.55) and curbs Stalker (<= 0.14) (mix=~a)"
                      mix-w65-cyc))

  ;; (a2) Suppress premature < 10:00 Stargate escrow in PvT vs pure ground Cyclone/Bio+Mine (< 10% air, 0 cap air)
  (define st-w65-no-sg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w65-no-sg #t)
  (define out-w65-no-sg
    (step-macro-engine!
     st-w65-no-sg
     (mk-step-input #:frame 10080 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 420 #:gas 260 #:supply-used 92 #:supply-cap 134
                    #:mineral-harvesters 36 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 11 'gateway 6 'warp-gate 6 'cybernetics-core 1
                                          'twilight-council 1 'robotics-facility 1 'forge 1 'assimilator 5)
                    #:open-slots (hasheq 'warp-gate 4 'robotics-facility 1 'worker 48)
                    #:units (hasheq 'probe 48 'stalker 6 'zealot 8 'immortal 2 'observer 1)
                    #:researched-upgrades '(warp-gate-research charge protoss-ground-weapons-1)
                    #:owm (mk-owm-summary #:frame 10080 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:believed-army-sup 54 #:believed-army-val 4100
                                          #:known-units (hasheq 'cyclone 10 'widow-mine-burrowed 4 'marine 12 'medivac 1)
                                          #:known-bldgs (hasheq 'orbital-command 3 'factory 3 'barracks 2 'starport 1)))))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w65-no-sg) 'stargate)
                   (reservations-have-sym? (macro-step-output-reservations out-w65-no-sg) 'stargate))
               "w65-p1-4a3: Pre-10:00 PvT vs pure ground Cyclone+Mine (< 10% air, 0 cap air) suppresses premature Stargate escrow")

  ;; (b) Ready Templar Archive drives strong midgame Archon share & merges excess HTs (4 HT / 0 Archons -> merges Archon #1)
  (define inp-w65-mid-arch
    (mk-step-input #:frame 11200 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 460 #:gas 280 #:supply-used 98 #:supply-cap 140
                   #:mineral-harvesters 38 #:gas-harvesters 12
                   #:ready-bldgs p-w65-cyc-rdy
                   #:open-slots (hasheq 'warp-gate 4 'high-templar 4 'robotics-facility 1 'worker 50)
                   #:units (hasheq 'probe 50 'zealot 8 'stalker 6 'immortal 2 'high-templar 4 'archon 0)
                   #:researched-upgrades '(warp-gate-research charge blink psi-storm protoss-ground-weapons-1)
                   #:owm (mk-owm-summary #:frame 11200 #:enemy-race 'Terran #:confirmed-bases 3
                                         #:believed-army-sup 52 #:believed-army-val 3600
                                         #:known-units (hasheq 'marine 24 'marauder 10 'medivac 2 'widow-mine 4)
                                         #:known-bldgs (hasheq 'orbital-command 3 'barracks 5 'factory 1 'starport 1))))
  (define sc-w65-mid-arch
    (score-candidate-combat-units inp-w65-mid-arch (hasheq 'marine 24.0 'marauder 10.0 'medivac 2.0 'widow-mine 4.0)
                                  #:m-rate-sec 28.0 #:g-rate-sec 10.0))
  (define mix-w65-mid-arch
    (compute-target-comp-mix 'Protoss sc-w65-mid-arch
                             (hasheq 'marine 24.0 'marauder 10.0 'medivac 2.0 'widow-mine 4.0)
                             (hasheq)
                             #:ready-bldgs p-w65-cyc-rdy #:avail-min 460 #:avail-gas 280 #:frame 11200))
  (check-true (>= (hash-ref mix-w65-mid-arch 'archon 0.0) 0.14)
              (format "w65-p1-4b1: Midgame Protoss (48 army sup) with ready Templar Archive drives >= 0.14 Archon share (mix=~a)"
                      mix-w65-mid-arch))
  (define st-w65-ht-merge (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w65-ht-merge #t)
  (define out-w65-ht-merge (step-macro-engine! st-w65-ht-merge inp-w65-mid-arch))
  (check-true (orders-have-sym? (macro-step-output-orders out-w65-ht-merge) 'archon)
              (format "w65-p1-4b2: 4 live HTs + 0 Archons with Psi Storm researched immediately merges Archon #1 while preserving 2 Storm HTs (ords=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w65-ht-merge))))

  ;; (c) 70-supply Bio-Tank Terran targets >= 6 Medivacs & keeps Medivac ahead of excess Vikings/Liberators (< 0.65x floor)
  (define t-w65-rdy
    (hasheq 'orbital-command 5 'supply-depot 24 'barracks 7 'barracks-techlab 2 'barracks-reactor 5
            'factory 3 'factory-techlab 2 'factory-reactor 1 'starport 2 'starport-reactor 1 'starport-techlab 1
            'armory 2 'engineering-bay 2 'missile-turret 5 'refinery 8))
  (define t-w65-upgs
    '(stimpack combat-shield concussive-shells interference-matrix
      terran-infantry-weapons-3 terran-infantry-armor-3
      terran-vehicle-weapons-3 terran-vehicle-and-ship-plating-3 terran-ship-weapons-3))
  (define st-w65-med70 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w65-med70 #t)
  (define out-w65-med70
    (step-macro-engine!
     st-w65-med70
     (mk-step-input #:frame 20000 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 720 #:gas 420 #:supply-used 156 #:supply-cap 200
                    #:mineral-harvesters 46 #:gas-harvesters 18
                    #:ready-bldgs t-w65-rdy
                    #:open-slots (hasheq 'barracks-reactor 4 'barracks-techlab 1 'factory-techlab 1
                                         'starport-reactor 2 'starport-techlab 1 'worker 64)
                    ;; 70 Bio supply (42 Marine + 14 Marauder = 70) with only 4 Medivacs (8 sup < 0.65 * 15.4 = 10.0)
                    ;; and 6 Vikings facing enemy Bio-Tank + 4 Vikings (no enemy air superiority)
                    #:units (hasheq 'scv 64 'marine 42 'marauder 14 'siege-tank 4 'medivac 4 'viking-fighter 6)
                    #:researched-upgrades t-w65-upgs
                    #:owm (mk-owm-summary #:frame 20000 #:enemy-race 'Terran #:confirmed-bases 4
                                          #:believed-army-sup 94 #:believed-army-val 6600
                                          #:known-units (hasheq 'marine 36 'marauder 12 'siege-tank-sieged 6 'medivac 6 'viking-fighter 4)
                                          #:known-bldgs (hasheq 'orbital-command 4 'barracks 6 'factory 2 'starport 2)))))
  (define mix-w65-med70 (macro-step-output-comp-mix out-w65-med70))
  (define ords-w65-med70 (macro-step-output-orders out-w65-med70))
  (define med-ord-cnt70
    (for/sum ([o (in-list ords-w65-med70)] #:when (eq? (macro-order-sym o) 'medivac))
      (macro-order-count o)))
  (check-true (and (>= (hash-ref mix-w65-med70 'medivac 0.0) 0.12)
                   (>= (+ 4 med-ord-cnt70) 6))
              (format "w65-p1-4c1: 70-supply Bio-Tank Terran at 4 Medivacs targets >= 12%% share and trains Medivacs toward >= 6 ahead of excess Vikings/Liberators (med_ords=~a, mix=~a, ords=~a)"
                      med-ord-cnt70 mix-w65-med70 (map macro-order-sym ords-w65-med70)))
  ;; (c2) Gas-dip Zeno-steal protection: at 75G with 4 Medivacs on 70 Bio supply (< 0.65x floor),
  ;; Medivac claims Starport reservation ahead of 75G Viking/Liberator instead of starving Medivacs
  (define st-w65-med-dip (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w65-med-dip #t)
  (define out-w65-med-dip
    (step-macro-engine!
     st-w65-med-dip
     (mk-step-input #:frame 20000 #:race 'Terran #:enemy-race 'Terran
                    #:minerals 450 #:gas 75 #:supply-used 156 #:supply-cap 200
                    #:mineral-harvesters 46 #:gas-harvesters 18
                    #:ready-bldgs t-w65-rdy
                    #:open-slots (hasheq 'barracks-reactor 4 'barracks-techlab 1 'factory-techlab 1
                                         'starport-reactor 2 'starport-techlab 1 'worker 64)
                    #:units (hasheq 'scv 64 'marine 42 'marauder 14 'siege-tank 4 'medivac 4 'viking-fighter 6)
                    #:researched-upgrades t-w65-upgs
                    #:owm (mk-owm-summary #:frame 20000 #:enemy-race 'Terran #:confirmed-bases 4
                                          #:believed-army-sup 94 #:believed-army-val 6600
                                          #:known-units (hasheq 'marine 36 'marauder 12 'siege-tank-sieged 6 'medivac 6 'viking-fighter 4)
                                          #:known-bldgs (hasheq 'orbital-command 4 'barracks 6 'factory 2 'starport 2)))))
  (check-true (and (reservations-have-sym? (macro-step-output-reservations out-w65-med-dip) 'medivac)
                   (not (orders-have-sym? (macro-step-output-orders out-w65-med-dip) 'viking-fighter)))
              (format "w65-p1-4c2: At 75G gas dip with < 0.65x Medivacs on 70 Bio, Medivac reserves Starport ahead of 75G Viking Zeno-steal (ords=~a, res=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w65-med-dip))
                      (macro-step-output-reservations out-w65-med-dip)))

  ;; (d1) TvT vs >= 12 Medivacs (#5188633: 16 Medivacs with 0 combat flyers) boosts Vikings + Raven
  (define ed-w65-mass-med
    (hasheq 'marine 26.0 'siege-tank-sieged 4.0 'medivac 16.0))
  (define inp-w65-mass-med
    (mk-step-input #:frame 24000 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 900 #:gas 550 #:supply-used 152 #:supply-cap 200
                   #:mineral-harvesters 46 #:gas-harvesters 18
                   #:ready-bldgs t-w65-rdy
                   #:open-slots (hasheq 'barracks-reactor 4 'factory-techlab 1 'starport-reactor 2 'starport-techlab 1 'worker 64)
                   #:units (hasheq 'scv 64 'marine 36 'marauder 10 'siege-tank 6 'medivac 6 'viking-fighter 1 'raven 0)
                   #:researched-upgrades t-w65-upgs
                   #:owm (mk-owm-summary #:frame 24000 #:enemy-race 'Terran #:confirmed-bases 4
                                         #:believed-army-sup 86 #:believed-army-val 6800
                                         #:known-units (hasheq 'marine 26 'siege-tank-sieged 4 'medivac 16)
                                         #:known-bldgs (hasheq 'orbital-command 4 'barracks 5 'factory 2 'starport 2))))
  (define-values (mm-threat _mm-air _mm-col _mm-vik _mm-nonvik _mm-rat mm-cap)
    (compute-terran-aa-parity-metrics ed-w65-mass-med
                                      (macro-step-input-unit-counts inp-w65-mass-med)
                                      t-w65-rdy))
  (check-true (and (>= mm-threat 16.0) (>= mm-cap 12.0))
              (format "w65-p1-4d1: TvT vs 16 Medivacs computes strong Viking threat/cap (threat=~a, cap=~a)"
                      mm-threat mm-cap))
  (define st-w65-mm (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w65-mm #t)
  (define out-w65-mm (step-macro-engine! st-w65-mm inp-w65-mass-med))
  (define mix-w65-mm (macro-step-output-comp-mix out-w65-mm))
  (check-true (and (>= (hash-ref mix-w65-mm 'viking-fighter 0.0) 0.14)
                   (>= (hash-ref mix-w65-mm 'raven 0.0) 0.06)
                   (orders-have-sym? (macro-step-output-orders out-w65-mm) 'viking-fighter)
                   (orders-have-sym? (macro-step-output-orders out-w65-mm) 'raven))
              (format "w65-p1-4d2: TvT vs 16 Medivacs boosts and trains both Vikings and Raven (mix=~a, ords=~a)"
                      mix-w65-mm (map macro-order-sym (macro-step-output-orders out-w65-mm))))

  ;; (d2) TvT vs >= 4 Cloaked Banshees (#5187624: 8 Banshees) boosts Vikings + 1-2 detector Ravens
  (define ed-w65-banshees
    (hasheq 'banshee 8.0 'siege-tank-sieged 6.0 'marine 18.0))
  (define inp-w65-banshees
    (mk-step-input #:frame 18000 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 950 #:gas 480 #:supply-used 138 #:supply-cap 180
                   #:mineral-harvesters 44 #:gas-harvesters 16
                   #:ready-bldgs t-w65-rdy
                   #:open-slots (hasheq 'barracks-reactor 4 'factory-techlab 1 'starport-reactor 2 'starport-techlab 1 'worker 60)
                   #:units (hasheq 'scv 60 'marine 28 'marauder 8 'siege-tank 4 'medivac 5 'viking-fighter 1 'raven 0)
                   #:researched-upgrades t-w65-upgs
                   #:owm (mk-owm-summary #:frame 18000 #:enemy-race 'Terran #:confirmed-bases 4 #:req-det? #t #:req-aa? #t
                                         #:believed-army-sup 70 #:believed-army-val 5800
                                         #:known-units (hasheq 'banshee 8 'siege-tank-sieged 6 'marine 18)
                                         #:known-bldgs (hasheq 'orbital-command 4 'factory 2 'starport 2 'starport-techlab 2))))
  (check-true (and (> (compute-marginal-detector-net-value inp-w65-banshees #:n-det 0 #:cloak-risk 0.95 #:enemy-dist ed-w65-banshees) 0.0)
                   (> (compute-marginal-detector-net-value inp-w65-banshees #:n-det 1 #:cloak-risk 0.95 #:enemy-dist ed-w65-banshees) 0.0))
              "w65-p1-4d3: TvT vs 8 Cloaked Banshees values both 1st and 2nd detector Raven positively")
  (define st-w65-bsh (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w65-bsh #t)
  (define out-w65-bsh (step-macro-engine! st-w65-bsh inp-w65-banshees))
  (define mix-w65-bsh (macro-step-output-comp-mix out-w65-bsh))
  (check-true (and (>= (hash-ref mix-w65-bsh 'viking-fighter 0.0) 0.16)
                   (>= (hash-ref mix-w65-bsh 'raven 0.0) 0.06)
                   (orders-have-sym? (macro-step-output-orders out-w65-bsh) 'viking-fighter)
                   (orders-have-sym? (macro-step-output-orders out-w65-bsh) 'raven))
              (format "w65-p1-4d4: TvT vs 8 Cloaked Banshees boosts and trains both Vikings and detector Raven (mix=~a, ords=~a)"
                      mix-w65-bsh (map macro-order-sym (macro-step-output-orders out-w65-bsh)))))

;; =============================================================================
;; Wave 66 Lane W66-P1-4: ZvT Hive Anti-Viking Ultra/Bane/Lurker/Viper Pivot,
;; ZvT Midgame Anti-Marauder Ling/Bane/Hydra, TvT Raven Cap=2 & Escrow Guard,
;; & PvZ Anti-Roach/Hydra Immortal/Splash/Zealot Priority over Stalker Escrow
;; =============================================================================
(let ()
  ;; 1a. ZvT Hive vs 24 Vikings + 40 Marines + 6 Tanks (#5187393):
  ;;     Zero Corruptor/BroodLord demand & escrow, redirect Hive gas into Ultralisk+Baneling+Lurker+Viper!
  (define z-w66-hive-rdy
    (hasheq 'hatchery 5 'hive 1 'spawning-pool 1 'baneling-nest 1 'roach-warren 1
            'hydralisk-den 1 'lurker-den 1 'infestation-pit 1 'ultralisk-cavern 1
            'spire 1 'greater-spire 1 'evolution-chamber 2 'extractor 8 'spore-crawler 5))
  (define z-w66-upgs
    '(metabolic-boost zergling-attackspeed centrifical-hooks glial-reconstitution
      muscular-augments grooved-spines adaptive-talons seismic-spines
      chitinous-plating anabolic-synthesis
      zerg-melee-weapons-3 zerg-ground-armor-3 zerg-missile-weapons-3))
  (define owm-w66-mass-vik
    (mk-owm-summary #:frame 24000 #:enemy-race 'Terran #:confirmed-bases 5 #:req-aa? #t
                    #:believed-army-sup 120 #:believed-army-val 9400
                    #:known-units (hasheq 'marine 40 'viking-fighter 24 'siege-tank-sieged 6 'medivac 4)
                    #:known-bldgs (hasheq 'orbital-command 5 'barracks 8 'factory 2 'starport 3)))
  (define st-w66-vik (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w66-vik #t)
  (define out-w66-vik
    (step-macro-engine!
     st-w66-vik
     (mk-step-input #:frame 24000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 900 #:gas 450 #:supply-used 154 #:supply-cap 200 #:larva-count 10
                    #:mineral-harvesters 48 #:gas-harvesters 20
                    #:ready-bldgs z-w66-hive-rdy
                    #:open-slots (hasheq 'larva 10 'townhall-any 5 'worker 68 'hydralisk 6 'zergling 16 'corruptor 2)
                    #:units (hasheq 'drone 68 'queen 5 'zergling 24 'hydralisk 10 'lurker 4 'corruptor 2 'viper 1 'ultralisk 0)
                    #:researched-upgrades z-w66-upgs
                    #:owm owm-w66-mass-vik)))
  (define mix-w66-vik (macro-step-output-comp-mix out-w66-vik))
  (define ords-w66-vik (macro-step-output-orders out-w66-vik))
  (define resv-w66-vik (macro-step-output-reservations out-w66-vik))
  (check-true (and (= (hash-ref mix-w66-vik 'corruptor 0.0) 0.0)
                   (= (hash-ref mix-w66-vik 'brood-lord 0.0) 0.0)
                   (>= (hash-ref mix-w66-vik 'ultralisk 0.0) 0.20)
                   (>= (hash-ref mix-w66-vik 'lurker 0.0) 0.12)
                   (>= (hash-ref mix-w66-vik 'viper 0.0) 0.08)
                   (>= (hash-ref mix-w66-vik 'baneling 0.0) 0.10))
              (format "w66-p1-4a1: ZvT Hive vs 24 Vikings zeroes Corruptor/BL and pivots to Ultra+Bane+Lurker+Viper (mix=~a)"
                      mix-w66-vik))
  (check-true (and (orders-have-sym? ords-w66-vik 'ultralisk)
                   (not (orders-have-sym? ords-w66-vik 'corruptor))
                   (not (orders-have-sym? ords-w66-vik 'brood-lord))
                   (not (reservations-have-sym? resv-w66-vik 'corruptor))
                   (not (reservations-have-sym? resv-w66-vik 'brood-lord)))
              (format "w66-p1-4a2: ZvT Hive vs 24 Vikings trains Ultralisk with zero Corruptor/BL orders or escrow (ords=~a, resv=~a)"
                      (map macro-order-sym ords-w66-vik) resv-w66-vik))
  ;; Even at tight gas (100M / 90G), never locks sav=corruptor into 24 Vikings!
  (define st-w66-vik-low (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w66-vik-low #t)
  (define out-w66-vik-low
    (step-macro-engine!
     st-w66-vik-low
     (mk-step-input #:frame 24000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 160 #:gas 90 #:supply-used 154 #:supply-cap 200 #:larva-count 6
                    #:mineral-harvesters 48 #:gas-harvesters 20
                    #:ready-bldgs z-w66-hive-rdy
                    #:open-slots (hasheq 'larva 6 'townhall-any 5 'worker 68)
                    #:units (hasheq 'drone 68 'queen 5 'zergling 24 'hydralisk 10 'lurker 4 'ultralisk 0)
                    #:researched-upgrades z-w66-upgs
                    #:owm owm-w66-mass-vik)))
  (check-false (or (reservations-have-sym? (macro-step-output-reservations out-w66-vik-low) 'corruptor)
                   (reservations-have-sym? (macro-step-output-reservations out-w66-vik-low) 'brood-lord))
               (format "w66-p1-4a3: ZvT Hive vs 24 Vikings at tight gas never locks sav=corruptor or sav=brood-lord (resv=~a)"
                       (macro-step-output-reservations out-w66-vik-low)))
  ;; Negative control: 16 Vikings + 6 Battlecruisers (dominant capital air!) STILL retains Corruptor AA!
  (define st-w66-vik-bc (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w66-vik-bc #t)
  (define out-w66-vik-bc
    (step-macro-engine!
     st-w66-vik-bc
     (mk-step-input #:frame 24000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 900 #:gas 600 #:supply-used 154 #:supply-cap 200 #:larva-count 10
                    #:mineral-harvesters 48 #:gas-harvesters 20
                    #:ready-bldgs z-w66-hive-rdy
                    #:open-slots (hasheq 'larva 10 'townhall-any 5 'worker 68)
                    #:units (hasheq 'drone 68 'queen 5 'zergling 24 'hydralisk 10 'corruptor 2 'ultralisk 0)
                    #:researched-upgrades z-w66-upgs
                    #:owm (mk-owm-summary #:frame 24000 #:enemy-race 'Terran #:confirmed-bases 5 #:req-aa? #t
                                          #:believed-army-sup 120 #:believed-army-val 11000
                                          #:known-units (hasheq 'battlecruiser 6 'viking-fighter 16 'marine 20)
                                          #:known-bldgs (hasheq 'orbital-command 5 'starport 3 'fusion-core 1)))))
  (check-true (> (hash-ref (macro-step-output-comp-mix out-w66-vik-bc) 'corruptor 0.0) 0.10)
              (format "w66-p1-4a4: Negative control - ZvT Hive vs 6 Battlecruisers + 16 Vikings keeps Corruptor AA (mix=~a)"
                      (macro-step-output-comp-mix out-w66-vik-bc)))

  ;; 1b. Midgame ZvT vs 14 Marauders + 12 Marines (#5188710):
  ;;     Attenuate Armored Roach share and boost Zergling + Baneling + Hydralisk share!
  (define z-w66-mid-rdy
    (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'baneling-nest 1 'roach-warren 1
            'hydralisk-den 1 'evolution-chamber 2 'extractor 5))
  (define ed-w66-marauder (hasheq 'marauder 14.0 'marine 12.0 'medivac 3.0))
  (define inp-w66-mrd
    (mk-step-input #:frame 11200 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 550 #:gas 260 #:supply-used 98 #:supply-cap 130 #:larva-count 8
                   #:mineral-harvesters 40 #:gas-harvesters 14
                   #:ready-bldgs z-w66-mid-rdy
                   #:open-slots (hasheq 'larva 8 'townhall-any 3 'worker 54 'zergling 12)
                   #:units (hasheq 'drone 54 'queen 4 'zergling 18 'baneling 4 'roach 6 'hydralisk 6)
                   #:researched-upgrades '(metabolic-boost centrifical-hooks muscular-augments)
                   #:owm (mk-owm-summary #:frame 11200 #:enemy-race 'Terran #:confirmed-bases 3
                                         #:believed-army-sup 46 #:believed-army-val 3000
                                         #:known-units (hasheq 'marauder 14 'marine 12 'medivac 3)
                                         #:known-bldgs (hasheq 'orbital-command 3 'barracks 5 'barracks-techlab 3 'starport 1))))
  (define sc-w66-mrd (score-candidate-combat-units inp-w66-mrd ed-w66-marauder #:m-rate-sec 30.0 #:g-rate-sec 9.0))
  (define mix-w66-mrd (compute-target-comp-mix 'Zerg sc-w66-mrd ed-w66-marauder
                                               (hasheq 'roach 0.45 'zergling 0.30 'hydralisk 0.25)
                                               #:ready-bldgs z-w66-mid-rdy #:frame 11200))
  (define lbh-sh-w66 (+ (hash-ref mix-w66-mrd 'zergling 0.0)
                        (hash-ref mix-w66-mrd 'baneling 0.0)
                        (hash-ref mix-w66-mrd 'hydralisk 0.0)))
  (check-true (and (< (hash-ref mix-w66-mrd 'roach 0.0) 0.18)
                   (> lbh-sh-w66 0.65)
                   (> (hash-ref mix-w66-mrd 'hydralisk 0.0) (hash-ref mix-w66-mrd 'roach 0.0)))
              (format "w66-p1-4b1: Midgame ZvT vs 14 Marauders attenuates Roach and boosts Ling+Bane+Hydra (lbh=~a, mix=~a)"
                      lbh-sh-w66 mix-w66-mrd))

  ;; 2a. TvT Raven Hard Cap = 2 & Escrow Guard (#5187394):
  ;;     Once 2 Ravens are alive in TvT (even under high cloak risk & 4 bases), 0 Raven orders & 0 sav=raven!
  ;;     And with 1 live Raven at 150G (< 200G) + open FactoryTechLab/StarportReactor, never locks sav=raven!
  (define t-w66-4b-rdy
    (hasheq 'orbital-command 4 'planetary-fortress 1 'supply-depot 18 'refinery 6
            'barracks 8 'barracks-reactor 5 'barracks-techlab 3
            'factory 3 'factory-techlab 3 'starport 2 'starport-reactor 1 'starport-techlab 1
            'engineering-bay 2 'armory 2 'missile-turret 5))
  (define owm-w66-tvt-cloak
    (mk-owm-summary #:frame 22000 #:enemy-race 'Terran #:confirmed-bases 4 #:req-det? #t #:req-aa? #t
                    #:believed-army-sup 90 #:believed-army-val 7200
                    #:known-units (hasheq 'marine 30 'siege-tank-sieged 8 'banshee 5 'widow-mine-burrowed 6 'medivac 6)
                    #:known-bldgs (hasheq 'orbital-command 4 'barracks 6 'factory 2 'starport 2 'starport-techlab 2)))
  (define inp-w66-tvt-2rav
    (mk-step-input #:frame 22000 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 450 #:gas 260 #:supply-used 148 #:supply-cap 200
                   #:mineral-harvesters 48 #:gas-harvesters 18
                   #:ready-bldgs t-w66-4b-rdy
                   #:open-slots (hasheq 'barracks-reactor 4 'factory-techlab 2 'starport-reactor 2 'starport-techlab 1 'worker 66)
                   #:units (hasheq 'scv 66 'marine 32 'marauder 8 'siege-tank 4 'medivac 3 'viking-fighter 6 'raven 2)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells interference-matrix
                                           terran-infantry-weapons-3 terran-infantry-armor-3
                                           terran-vehicle-weapons-3 terran-ship-weapons-3
                                           terran-vehicle-and-ship-plating-3)
                   #:owm owm-w66-tvt-cloak))
  (check-true (<= (compute-mobile-detector-role-cap inp-w66-tvt-2rav 0.95) 2.0)
              (format "w66-p1-4c1: TvT mobile detector role cap is hard-capped <= 2.0 Ravens (got ~a)"
                      (compute-mobile-detector-role-cap inp-w66-tvt-2rav 0.95)))
  (define st-w66-2rav (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w66-2rav #t)
  (define out-w66-2rav (step-macro-engine! st-w66-2rav inp-w66-tvt-2rav))
  (check-true (and (not (orders-have-sym? (macro-step-output-orders out-w66-2rav) 'raven))
                   (not (reservations-have-sym? (macro-step-output-reservations out-w66-2rav) 'raven))
                   (or (orders-have-sym? (macro-step-output-orders out-w66-2rav) 'siege-tank)
                       (orders-have-sym? (macro-step-output-orders out-w66-2rav) 'medivac)))
              (format "w66-p1-4c2: TvT with 2 live Ravens emits 0 Raven orders/escrow and funds Tank/Medivac (ords=~a, resv=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w66-2rav))
                      (macro-step-output-reservations out-w66-2rav)))
  ;; With 1 live Raven at 150G (< 200G) and open FactoryTechLab + StarportReactor, never locks sav=raven!
  (define st-w66-1rav (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w66-1rav #t)
  (define out-w66-1rav
    (step-macro-engine!
     st-w66-1rav
     (struct-copy macro-step-input inp-w66-tvt-2rav
                  [minerals 380]
                  [gas 150]
                  [unit-counts (hasheq 'scv 66 'marine 32 'marauder 8 'siege-tank 4 'medivac 2 'viking-fighter 6 'raven 1)])))
  (check-true (and (not (reservations-have-sym? (macro-step-output-reservations out-w66-1rav) 'raven))
                   (or (orders-have-sym? (macro-step-output-orders out-w66-1rav) 'siege-tank)
                       (orders-have-sym? (macro-step-output-orders out-w66-1rav) 'medivac)))
              (format "w66-p1-4c3: TvT with 1 live Raven at 150G never locks sav=raven ahead of Tank/Medivac (ords=~a, resv=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w66-1rav))
                      (macro-step-output-reservations out-w66-1rav)))

  ;; 3b. PvZ Anti-Roach/Hydra Immortal + Colossus/Disruptor + Chargelot Priority over Stalker Escrow (#5190070):
  (define p-w66-pvz-rdy
    (hasheq 'nexus 4 'pylon 12 'gateway 6 'warp-gate 6 'cybernetics-core 1
            'twilight-council 1 'robotics-facility 2 'robotics-bay 1 'forge 2 'assimilator 6))
  (define owm-w66-pvz-rh
    (mk-owm-summary #:frame 13440 #:enemy-race 'Zerg #:confirmed-bases 4
                    #:believed-army-sup 104 #:believed-army-val 6800
                    #:known-units (hasheq 'roach 28 'hydralisk 24)
                    #:known-bldgs (hasheq 'hatchery 4 'spawning-pool 1 'roach-warren 1 'hydralisk-den 1)))
  (define st-w66-pvz (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w66-pvz #t)
  (define out-w66-pvz
    (step-macro-engine!
     st-w66-pvz
     (mk-step-input #:frame 13440 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 110 #:gas 220 #:supply-used 112 #:supply-cap 160
                    #:mineral-harvesters 44 #:gas-harvesters 16
                    #:ready-bldgs p-w66-pvz-rdy
                    #:open-slots (hasheq 'warp-gate 4 'robotics-facility 2 'worker 60)
                    #:units (hasheq 'probe 60 'zealot 8 'stalker 8 'immortal 2 'colossus 1 'observer 1)
                    #:researched-upgrades '(warp-gate-research charge extended-thermal-lance blink
                                            protoss-ground-weapons-3 protoss-ground-armor-3 protoss-shields-3)
                    #:owm owm-w66-pvz-rh)))
  (define mix-w66-pvz (macro-step-output-comp-mix out-w66-pvz))
  (define ords-w66-pvz (macro-step-output-orders out-w66-pvz))
  (define resv-w66-pvz (macro-step-output-reservations out-w66-pvz))
  (define core-pvz-sh (+ (hash-ref mix-w66-pvz 'immortal 0.0)
                         (hash-ref mix-w66-pvz 'colossus 0.0)
                         (hash-ref mix-w66-pvz 'disruptor 0.0)
                         (hash-ref mix-w66-pvz 'zealot 0.0)))
  (check-true (and (> core-pvz-sh 0.65)
                   (< (hash-ref mix-w66-pvz 'stalker 0.0) 0.18)
                   (> (hash-ref mix-w66-pvz 'immortal 0.0) (hash-ref mix-w66-pvz 'stalker 0.0)))
              (format "w66-p1-4d1: PvZ vs 28 Roaches + 24 Hydras prioritizes Immortal+Splash+Zealot over Stalker (core=~a, mix=~a)"
                      core-pvz-sh mix-w66-pvz))
  (check-true (and (not (reservations-have-sym? resv-w66-pvz 'stalker))
                   (or (reservations-have-sym? resv-w66-pvz 'immortal)
                       (reservations-have-sym? resv-w66-pvz 'colossus)
                       (reservations-have-sym? resv-w66-pvz 'disruptor)
                       (orders-have-sym? ords-w66-pvz 'zealot)))
              (format "w66-p1-4d2: PvZ vs Roach/Hydra at 110M/220G suppresses sav=stalker and funds Immortal/Splash/Zealot (ords=~a, resv=~a)"
                      (map macro-order-sym ords-w66-pvz) resv-w66-pvz))
  ;; Negative control: PvZ vs 12 Roaches + 8 Mutalisks preserves Stalker anti-air!
  (define st-w66-pvz-muta (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w66-pvz-muta #t)
  (define out-w66-pvz-muta
    (step-macro-engine!
     st-w66-pvz-muta
     (mk-step-input #:frame 13440 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 400 #:gas 260 #:supply-used 112 #:supply-cap 160
                    #:mineral-harvesters 44 #:gas-harvesters 16
                    #:ready-bldgs p-w66-pvz-rdy
                    #:open-slots (hasheq 'warp-gate 4 'robotics-facility 2 'worker 60)
                    #:units (hasheq 'probe 60 'zealot 8 'stalker 4 'immortal 3 'observer 1)
                    #:researched-upgrades '(warp-gate-research charge)
                    #:owm (mk-owm-summary #:frame 13440 #:enemy-race 'Zerg #:confirmed-bases 4 #:req-aa? #t
                                          #:believed-army-sup 60 #:believed-army-val 4000
                                          #:known-units (hasheq 'roach 12 'mutalisk 8)
                                          #:known-bldgs (hasheq 'hatchery 4 'roach-warren 1 'spire 1)))))
  (check-true (>= (hash-ref (macro-step-output-comp-mix out-w66-pvz-muta) 'stalker 0.0) 0.20)
              (format "w66-p1-4d3: Negative control - PvZ vs 12 Roaches + 8 Mutalisks keeps Stalker AA >= 0.20 (mix=~a)"
                      (macro-step-output-comp-mix out-w66-pvz-muta))))

;; =============================================================================
;; Wave 67 Lane W67-P0-2: PvT Bio Robotics-Bay Splash Guarantee (#5189377) &
;; Anti-Marine/Viking Tempest Decay + Colossus Pivot (#5187404)
;; =============================================================================
(let ()
  ;; (a) 3b Protoss with templar-archive + 10 HT/Archons vs 30 Marines + 20 Marauders + 6 Medivacs
  ;;     promotes robotics-bay at T1-core and scores colossus/disruptor strongly!
  (define p-w67-3b-ta-rdy
    (hasheq 'nexus 3 'pylon 12 'gateway 6 'warp-gate 6 'cybernetics-core 1
            'twilight-council 1 'templar-archive 1 'robotics-facility 1
            'forge 2 'assimilator 6))
  (define ed-w67-pvt-bio
    (hasheq 'marine 30.0 'marauder 20.0 'medivac 6.0))
  (define owm-w67-pvt-bio
    (mk-owm-summary #:frame 12800 #:enemy-race 'Terran #:confirmed-bases 3
                    #:believed-army-sup 82 #:believed-army-val 5200
                    #:known-units (hasheq 'marine 30 'marauder 20 'medivac 6)
                    #:known-bldgs (hasheq 'orbital-command 3 'barracks 6 'starport 1)))
  (define inp-w67-3b-bio
    (mk-step-input #:frame 12800 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 480 #:gas 320 #:supply-used 124 #:supply-cap 156
                   #:mineral-harvesters 40 #:gas-harvesters 14
                   #:ready-bldgs p-w67-3b-ta-rdy
                   #:open-slots (hasheq 'warp-gate 4 'robotics-facility 1 'worker 54)
                   #:units (hasheq 'probe 54 'zealot 10 'stalker 6 'high-templar 4 'archon 6 'observer 1)
                   #:researched-upgrades '(warp-gate-research charge blink psi-storm
                                           protoss-ground-weapons-1 protoss-ground-armor-1)
                   #:owm owm-w67-pvt-bio))
  (define sc-w67-bio-0 (score-candidate-combat-units inp-w67-3b-bio ed-w67-pvt-bio #:m-rate-sec 30.0 #:g-rate-sec 10.0))
  (define sc-w67-bio-sat
    (score-candidate-combat-units
     (struct-copy macro-step-input inp-w67-3b-bio
                  [unit-counts (hasheq 'probe 54 'zealot 10 'stalker 6 'high-templar 4 'archon 6 'colossus 4 'observer 1)])
     ed-w67-pvt-bio #:m-rate-sec 30.0 #:g-rate-sec 10.0))
  (check-true (and (> (hash-ref sc-w67-bio-0 'colossus 0.0) 0.10)
                   (> (hash-ref sc-w67-bio-0 'disruptor 0.0) 0.10)
                   (> (hash-ref sc-w67-bio-0 'colossus 0.0)
                      (hash-ref sc-w67-bio-sat 'colossus 0.0)))
              (format "w67-p0-2a1: 3b PvT with TA + 10 HT/Archons scores Colossus/Disruptor strongly & saturates independently (col0=~a dis0=~a col4=~a)"
                      (hash-ref sc-w67-bio-0 'colossus 0.0)
                      (hash-ref sc-w67-bio-0 'disruptor 0.0)
                      (hash-ref sc-w67-bio-sat 'colossus 0.0)))
  (define st-w67-3b-bio (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w67-3b-bio #t)
  (define out-w67-3b-bio (step-macro-engine! st-w67-3b-bio inp-w67-3b-bio))
  (define ords-w67-bio (macro-step-output-orders out-w67-3b-bio))
  (define resv-w67-bio (macro-step-output-reservations out-w67-3b-bio))
  (define mix-w67-bio (macro-step-output-comp-mix out-w67-3b-bio))
  (check-true (or (orders-have-sym? ords-w67-bio 'robotics-bay)
                  (reservations-have-sym? resv-w67-bio 'robotics-bay))
              (format "w67-p0-2a2: 3b PvT with existing templar-archive + 10 HT/Archons promotes robotics-bay at T1-core (ords=~a, resv=~a)"
                      (map macro-order-sym ords-w67-bio) resv-w67-bio))
  (check-true (> (+ (hash-ref mix-w67-bio 'colossus 0.0) (hash-ref mix-w67-bio 'disruptor 0.0)) 0.08)
              (format "w67-p0-2a3: 3b PvT Bio comp-mix includes sustained Colossus/Disruptor splash (mix=~a)"
                      mix-w67-bio))

  ;; (b) 5b Protoss vs 40 Marines + 15 Marauders + 10 Tanks prioritizes colossus + disruptor + high-templar
  ;;     with tempest share <= 12% and decays tempest under heavy Marine/Viking AA (#5187404)!
  (define p-w67-5b-rdy
    (hasheq 'nexus 5 'pylon 20 'gateway 10 'warp-gate 10 'cybernetics-core 1
            'twilight-council 1 'templar-archive 1 'robotics-facility 2 'robotics-bay 1
            'stargate 2 'fleet-beacon 1 'forge 2 'assimilator 10))
  (define ed-w67-bio-tank
    (hasheq 'marine 40.0 'marauder 15.0 'siege-tank-sieged 8.0 'siege-tank 2.0 'medivac 6.0))
  (define ed-w67-vik-tank
    (hasheq 'marine 12.0 'viking-fighter 10.0 'siege-tank-sieged 8.0 'siege-tank 2.0))
  (define ed-w67-pure-mech
    (hasheq 'siege-tank-sieged 10.0 'siege-tank 2.0 'thor 4.0))
  (define ed-w67-bcs
    (hasheq 'battlecruiser 4.0 'marine 24.0 'siege-tank-sieged 4.0))
  (define owm-w67-bio-tank
    (mk-owm-summary #:frame 18000 #:enemy-race 'Terran #:confirmed-bases 5
                    #:believed-army-sup 112 #:believed-army-val 7800
                    #:known-units (hasheq 'marine 40 'marauder 15 'siege-tank-sieged 8 'siege-tank 2 'medivac 6)
                    #:known-bldgs (hasheq 'orbital-command 5 'barracks 8 'factory 3 'starport 2)))
  (define inp-w67-5b-bt
    (mk-step-input #:frame 18000 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 900 #:gas 600 #:supply-used 148 #:supply-cap 200
                   #:mineral-harvesters 50 #:gas-harvesters 20
                   #:ready-bldgs p-w67-5b-rdy
                   #:open-slots (hasheq 'warp-gate 8 'robotics-facility 2 'stargate 2 'worker 70)
                   #:units (hasheq 'probe 70 'zealot 12 'stalker 6 'immortal 3 'colossus 1 'high-templar 2 'tempest 2 'observer 1)
                   #:researched-upgrades '(warp-gate-research charge blink psi-storm extended-thermal-lance
                                           protoss-ground-weapons-3 protoss-ground-armor-3 protoss-shields-2)
                   #:owm owm-w67-bio-tank))
  (define sc-w67-bt (score-candidate-combat-units inp-w67-5b-bt ed-w67-bio-tank #:m-rate-sec 38.0 #:g-rate-sec 16.0))
  (define sc-w67-vt (score-candidate-combat-units inp-w67-5b-bt ed-w67-vik-tank #:m-rate-sec 38.0 #:g-rate-sec 16.0))
  (define sc-w67-mech (score-candidate-combat-units inp-w67-5b-bt ed-w67-pure-mech #:m-rate-sec 38.0 #:g-rate-sec 16.0))
  (define st-w67-5b-bt (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w67-5b-bt #t)
  (define out-w67-5b-bt (step-macro-engine! st-w67-5b-bt inp-w67-5b-bt))
  (define mix-w67-bt (macro-step-output-comp-mix out-w67-5b-bt))
  (define splash-trio-sh (+ (hash-ref mix-w67-bt 'colossus 0.0)
                            (hash-ref mix-w67-bt 'disruptor 0.0)
                            (hash-ref mix-w67-bt 'high-templar 0.0)))
  (check-true (and (<= (hash-ref mix-w67-bt 'tempest 0.0) 0.12)
                   (> (hash-ref mix-w67-bt 'colossus 0.0) 0.0)
                   (> (hash-ref mix-w67-bt 'disruptor 0.0) 0.0)
                   (> (hash-ref mix-w67-bt 'high-templar 0.0) 0.0)
                   (> splash-trio-sh 0.35)
                   (> splash-trio-sh (* 2.5 (max 0.01 (hash-ref mix-w67-bt 'tempest 0.0)))))
              (format "w67-p0-2b1: 5b PvT vs 40 Mar + 15 Mau + 10 Tanks prioritizes Colossus+Disruptor+HT and caps Tempest <= 12% (trio=~a, mix=~a)"
                      splash-trio-sh mix-w67-bt))
  (check-true (and (< (hash-ref sc-w67-bt 'tempest 0.0) (* 0.85 (hash-ref sc-w67-mech 'tempest 0.001)))
                   (< (hash-ref sc-w67-vt 'tempest 0.0) (* 0.85 (hash-ref sc-w67-mech 'tempest 0.001)))
                   (> (hash-ref sc-w67-bt 'colossus 0.0) (hash-ref sc-w67-bt 'tempest 0.0)))
              (format "w67-p0-2b2: Marine/Viking AA continuously decays Tempest vs pure Mech while Colossus outscores Tempest (bt-tmp=~a vt-tmp=~a mech-tmp=~a bt-col=~a)"
                      (hash-ref sc-w67-bt 'tempest 0.0)
                      (hash-ref sc-w67-vt 'tempest 0.0)
                      (hash-ref sc-w67-mech 'tempest 0.0)
                      (hash-ref sc-w67-bt 'colossus 0.0)))

  ;; (c) Negative controls: pure Mech (12 Tanks + 4 Thors + 0 Marines) AND >= 3 Battlecruisers still boost Tempest!
  (define st-w67-mech (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w67-mech #t)
  (define out-w67-mech
    (step-macro-engine!
     st-w67-mech
     (struct-copy macro-step-input inp-w67-5b-bt
                  [unit-counts (hasheq 'probe 70 'zealot 12 'stalker 6 'immortal 4 'colossus 1 'observer 1)]
                  [owm (mk-owm-summary #:frame 18000 #:enemy-race 'Terran #:confirmed-bases 5
                                       #:believed-army-sup 60 #:believed-army-val 5300
                                       #:known-units (hasheq 'siege-tank-sieged 10 'siege-tank 2 'thor 4)
                                       #:known-bldgs (hasheq 'orbital-command 5 'factory 5 'armory 2))])))
  (define mix-w67-mech (macro-step-output-comp-mix out-w67-mech))
  (check-true (> (hash-ref mix-w67-mech 'tempest 0.0) 0.12)
              (format "w67-p0-2c1: Negative control - pure Mech (12 Tanks + 4 Thors + 0 Marines) keeps Tempest boosted > 12% (mix=~a)"
                      mix-w67-mech))

  (define st-w67-bc (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w67-bc #t)
  (define out-w67-bc
    (step-macro-engine!
     st-w67-bc
     (struct-copy macro-step-input inp-w67-5b-bt
                  [unit-counts (hasheq 'probe 70 'zealot 8 'stalker 10 'immortal 2 'observer 1)]
                  [owm (mk-owm-summary #:frame 18000 #:enemy-race 'Terran #:confirmed-bases 5 #:req-aa? #t
                                       #:believed-army-sup 60 #:believed-army-val 5100
                                       #:known-units (hasheq 'battlecruiser 4 'marine 24 'siege-tank-sieged 4)
                                       #:known-bldgs (hasheq 'orbital-command 5 'starport 3 'fusion-core 1))])))
  (define mix-w67-bc (macro-step-output-comp-mix out-w67-bc))
  (check-true (> (hash-ref mix-w67-bc 'tempest 0.0) 0.14)
              (format "w67-p0-2c2: Negative control - >= 3 Battlecruisers (even with 24 Marines) keeps Tempest strongly boosted > 14% (mix=~a)"
                      mix-w67-bc)))

;; =============================================================================
;; Wave 68 Lane W68-P1-4: 3 Verified Unfixed W66 Comp Leaks
;;   1. PvZ Phoenix Cap (<= 2.0x Muta supply; decays to 0 vs >= 65% Lurker/Hydra/Roach)
;;   2. ZvT Anti-Bio Lurker Floor (>= 6 Rax / Bio-heavy) & Cumulative Viking+Thor Hive Ultra Pivot
;;   3. ZvP Anti-Immortal Weighting (>= 6 Immortals: down-weight Roach/Ultra, boost Lurker/BL/Viper)
;; =============================================================================
(let ()
  ;; (1) PvZ Phoenix Cap (#5190759: 7 Mutas + 20 Lurkers + 10 Hydras -> >= 65% ground -> 0 Phoenix!)
  (define p-w68-pvz-rdy
    (hasheq 'nexus 4 'pylon 18 'gateway 8 'warp-gate 8 'cybernetics-core 1
            'twilight-council 1 'templar-archive 1 'robotics-facility 2 'robotics-bay 1
            'stargate 2 'fleet-beacon 1 'forge 2 'assimilator 8))
  (define owm-w68-pvz-lurk
    (mk-owm-summary #:frame 18000 #:enemy-race 'Zerg #:confirmed-bases 5 #:req-aa? #t #:req-det? #t
                    #:believed-army-sup 104 #:believed-army-val 8600
                    #:known-units (hasheq 'mutalisk 7 'lurker-burrowed 20 'hydralisk 10 'roach 6)
                    #:known-bldgs (hasheq 'hive 1 'hatchery 4 'spire 1 'lurker-den 1 'hydralisk-den 1)))
  (define st-w68-phx1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w68-phx1 #t)
  (define out-w68-phx1
    (step-macro-engine!
     st-w68-phx1
     (mk-step-input #:frame 18000 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 720 #:gas 480 #:supply-used 136 #:supply-cap 194
                    #:mineral-harvesters 48 #:gas-harvesters 18
                    #:ready-bldgs p-w68-pvz-rdy
                    #:open-slots (hasheq 'warp-gate 6 'robotics-facility 2 'stargate 2 'worker 66)
                    #:units (hasheq 'probe 66 'zealot 10 'stalker 8 'immortal 4 'colossus 2 'high-templar 4 'phoenix 4 'observer 2)
                    #:researched-upgrades '(warp-gate-research charge blink extended-thermal-lance psi-storm)
                    #:owm owm-w68-pvz-lurk)))
  (define mix-w68-phx1 (macro-step-output-comp-mix out-w68-phx1))
  (check-true (and (= (hash-ref mix-w68-phx1 'phoenix 0.0) 0.0)
                   (not (orders-have-sym? (macro-step-output-orders out-w68-phx1) 'phoenix)))
              (format "w68-p1-4a1: PvZ vs 7 Mutas + 20 Lurkers + 10 Hydras decays Phoenix share to 0 & emits 0 Phoenix orders (mix=~a)"
                      mix-w68-phx1))

  ;; (1b) PvZ Phoenix <= 2.0x Muta supply cap: 7 Mutas (14 sup) + 14 live Phoenixes (28 sup = 2.0x) -> 0 new Phoenixes!
  (define owm-w68-pvz-muta7
    (mk-owm-summary #:frame 11000 #:enemy-race 'Zerg #:confirmed-bases 3 #:req-aa? #t
                    #:believed-army-sup 26 #:believed-army-val 2200
                    #:known-units (hasheq 'mutalisk 7 'zergling 24)
                    #:known-bldgs (hasheq 'lair 1 'hatchery 2 'spire 1 'spawning-pool 1)))
  (define st-w68-phx2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w68-phx2 #t)
  (define out-w68-phx2
    (step-macro-engine!
     st-w68-phx2
     (mk-step-input #:frame 11000 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 520 #:gas 360 #:supply-used 112 #:supply-cap 160
                    #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs p-w68-pvz-rdy
                    #:open-slots (hasheq 'warp-gate 6 'stargate 2 'robotics-facility 1 'worker 52)
                    #:units (hasheq 'probe 52 'zealot 8 'stalker 6 'immortal 2 'phoenix 14 'observer 1)
                    #:researched-upgrades '(warp-gate-research charge blink)
                    #:owm owm-w68-pvz-muta7)))
  (check-true (and (= (hash-ref (macro-step-output-comp-mix out-w68-phx2) 'phoenix 0.0) 0.0)
                   (not (orders-have-sym? (macro-step-output-orders out-w68-phx2) 'phoenix)))
              (format "w68-p1-4a2: PvZ with 14 live Phoenixes (=2.0x 7 Mutas) caps Phoenix to 0 new orders (mix=~a, ords=~a)"
                      (macro-step-output-comp-mix out-w68-phx2)
                      (map macro-order-sym (macro-step-output-orders out-w68-phx2))))

  ;; (2a) ZvT Anti-Bio Lurker Floor (#5192121): 9-Rax Terran Bio guarantees HydraDen -> LurkerDen & Lurker comp share!
  (define owm-w68-9rax
    (mk-owm-summary #:frame 10800 #:enemy-race 'Terran #:confirmed-bases 3
                    #:believed-army-sup 64 #:believed-army-val 4200
                    #:known-units (hasheq 'marine 36 'marauder 10 'medivac 4)
                    #:known-bldgs (hasheq 'orbital-command 3 'barracks 9 'starport 1)))
  (define st-w68-9rax1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w68-9rax1 #t)
  (define out-w68-9rax-hd
    (step-macro-engine!
     st-w68-9rax1
     (mk-step-input #:frame 10800 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 420 #:gas 260 #:supply-used 104 #:supply-cap 140 #:larva-count 4
                    #:mineral-harvesters 42 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'baneling-nest 1 'evolution-chamber 2 'extractor 5)
                    #:open-slots (hasheq 'larva 4 'worker 54 'townhall-any 3)
                    #:units (hasheq 'drone 54 'queen 4 'zergling 32 'baneling 12 'overlord 14)
                    #:researched-upgrades '(metabolic-boost centrifical-hooks zerg-melee-weapons-1 zerg-ground-armor-1)
                    #:owm owm-w68-9rax)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w68-9rax-hd) 'hydralisk-den)
                  (reservations-have-sym? (macro-step-output-reservations out-w68-9rax-hd) 'hydralisk-den))
              (format "w68-p1-4b1: ZvT vs 9-Rax Bio with ready Lair immediately unlocks HydraliskDen (ords=~a, resv=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w68-9rax-hd))
                      (macro-step-output-reservations out-w68-9rax-hd)))
  (define st-w68-9rax2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w68-9rax2 #t)
  (define out-w68-9rax-ld
    (step-macro-engine!
     st-w68-9rax2
     (mk-step-input #:frame 11400 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 420 #:gas 280 #:supply-used 112 #:supply-cap 150 #:larva-count 4
                    #:mineral-harvesters 44 #:gas-harvesters 14
                    #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'baneling-nest 1
                                          'hydralisk-den 1 'evolution-chamber 2 'extractor 6)
                    #:open-slots (hasheq 'larva 4 'worker 58 'townhall-any 3)
                    #:units (hasheq 'drone 58 'queen 4 'zergling 28 'baneling 10 'hydralisk 6 'overlord 16)
                    #:researched-upgrades '(metabolic-boost centrifical-hooks grooved-spines muscular-augments)
                    #:owm owm-w68-9rax)))
  (check-true (and (or (orders-have-sym? (macro-step-output-orders out-w68-9rax-ld) 'lurker-den)
                       (reservations-have-sym? (macro-step-output-reservations out-w68-9rax-ld) 'lurker-den))
                   (>= (hash-ref (macro-step-output-comp-mix out-w68-9rax-ld) 'lurker 0.0) 0.14))
              (format "w68-p1-4b2: ZvT vs 9-Rax Bio with ready HydraDen unlocks LurkerDen and sets Lurker share >= 0.14 (mix=~a, ords=~a)"
                      (macro-step-output-comp-mix out-w68-9rax-ld)
                      (map macro-order-sym (macro-step-output-orders out-w68-9rax-ld))))

  ;; (2b) ZvT Cumulative-Viking/Thor Hive Ultra Pivot (#5190953): only 4 Vikings alive simultaneously (< 14),
  ;;      plus 16 cumulative Vikings killed & 4 Thors + Marines -> triggers Hive Ultralisk pivot!
  (define z-w68-hive-rdy
    (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'baneling-nest 1 'roach-warren 1 'hydralisk-den 1 'lurker-den 1
            'infestation-pit 1 'ultralisk-cavern 1 'spire 1 'greater-spire 1 'evolution-chamber 2
            'extractor 8 'spore-crawler 4))
  (define owm-w68-cum-vik
    (mk-owm-summary #:frame 21000 #:enemy-race 'Terran #:confirmed-bases 5 #:req-aa? #t
                    #:believed-army-sup 86 #:believed-army-val 6800
                    #:known-units (hasheq 'viking-fighter 4 'thor 4 'marine 24 'medivac 3)
                    #:known-bldgs (hasheq 'orbital-command 5 'barracks 6 'factory 3 'starport 2)))
  (define st-w68-cum (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w68-cum #t)
  (define out-w68-cum
    (step-macro-engine!
     st-w68-cum
     (mk-step-input #:frame 21000 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 1100 #:gas 450 #:supply-used 148 #:supply-cap 200 #:larva-count 8
                    #:mineral-harvesters 48 #:gas-harvesters 20
                    #:ready-bldgs z-w68-hive-rdy
                    #:open-slots (hasheq 'larva 8 'worker 68 'townhall-any 5)
                    #:units (hasheq 'drone 68 'queen 5 'zergling 20 'hydralisk 10 'lurker 4 'ultralisk 0 'overlord 18 'overseer 2)
                    #:researched-upgrades '(metabolic-boost centrifical-hooks grooved-spines muscular-augments
                                            chitinous-plating anabolic-synthesis zerg-melee-weapons-3 zerg-ground-armor-3
                                            zerg-missile-weapons-1 seismic-spines adaptive-talons)
                    #:anchors-xy (hasheq 'enemy-vikings-killed 16 'enemy-thors-killed 10)
                    #:owm owm-w68-cum-vik)))
  (define mix-w68-cum (macro-step-output-comp-mix out-w68-cum))
  (check-true (and (= (hash-ref mix-w68-cum 'brood-lord 0.0) 0.0)
                   (>= (hash-ref mix-w68-cum 'ultralisk 0.0) 0.20)
                   (orders-have-sym? (macro-step-output-orders out-w68-cum) 'ultralisk))
              (format "w68-p1-4b3: ZvT Hive vs 4 live (20 cum) Vikings + Thors + Bio triggers Ultralisk pivot & trains Ultralisk (mix=~a, ords=~a)"
                      mix-w68-cum (map macro-order-sym (macro-step-output-orders out-w68-cum))))

  ;; (3) ZvP Anti-Immortal Weighting (#5192212): vs >= 6 Immortals (10 Immortals + 6 Archons + 8 HT),
  ;;     down-weight Armored Roach & Ultralisk (<= 0.06 each) and boost Lurker + BroodLord + Viper!
  (define owm-w68-zvp-imm
    (mk-owm-summary #:frame 18000 #:enemy-race 'Protoss #:confirmed-bases 4
                    #:believed-army-sup 112 #:believed-army-val 9800
                    #:known-units (hasheq 'immortal 10 'archon 6 'high-templar 8 'zealot 12)
                    #:known-bldgs (hasheq 'nexus 4 'gateway 10 'robotics-facility 2 'templar-archive 1)))
  (define st-w68-imm (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w68-imm #t)
  (define out-w68-imm
    (step-macro-engine!
     st-w68-imm
     (mk-step-input #:frame 18000 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 820 #:gas 540 #:supply-used 142 #:supply-cap 194 #:larva-count 8
                    #:mineral-harvesters 46 #:gas-harvesters 18
                    #:ready-bldgs (hash-set z-w68-hive-rdy 'roach-warren 1)
                    #:open-slots (hasheq 'larva 8 'worker 64 'townhall-any 5 'hydralisk 8 'corruptor 4)
                    #:units (hasheq 'drone 64 'queen 5 'roach 6 'hydralisk 8 'lurker 2 'corruptor 4 'viper 1 'ultralisk 0 'overlord 18)
                    #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments adaptive-talons seismic-spines
                                            zerg-missile-weapons-3 zerg-ground-armor-3)
                    #:owm owm-w68-zvp-imm)))
  (define mix-w68-imm (macro-step-output-comp-mix out-w68-imm))
  (define anti-imm-trio (+ (hash-ref mix-w68-imm 'lurker 0.0)
                           (hash-ref mix-w68-imm 'brood-lord 0.0)
                           (hash-ref mix-w68-imm 'viper 0.0)))
  (check-true (and (<= (hash-ref mix-w68-imm 'roach 0.0) 0.0601)
                   (<= (hash-ref mix-w68-imm 'ultralisk 0.0) 0.0601)
                   (>= (hash-ref mix-w68-imm 'lurker 0.0) 0.14)
                   (>= (hash-ref mix-w68-imm 'brood-lord 0.0) 0.14)
                   (> (hash-ref mix-w68-imm 'viper 0.0) 0.06)
                   (>= anti-imm-trio 0.50))
              (format "w68-p1-4c1: ZvP vs 10 Immortals down-weights Roach/Ultra <= 6% and boosts Lurker+BL+Viper >= 50% (trio=~a, mix=~a)"
                      anti-imm-trio mix-w68-imm))
  (check-false (zvp-heavy-immortal-comp? 'Zerg 'Protoss (hasheq 'immortal 2.0 'zealot 12.0 'stalker 8.0))
               "w68-p1-4c2: Negative control - ZvP vs 2 Immortals does not trigger heavy-Immortal suppression"))

;; =============================================================================
;; Wave 69 Lane W69-P0-3:
;;   (a) TvP Ghost Academy + Ghost EMP Unblock (16.0 shield-ball / >=7:30 / >=1 HT-Archon-TA / >=2 Imm+Col)
;;   (b) Ground PvP Chargelot-Immortal-Archon + Colossus Core & Tempest <= 0.08 Cap
;;   (c) 2-3b PvT Robotics-Bay Timing Floor (<= 6:30..7:00) Preserving Early Anti-Reaper Guard
;; =============================================================================
(let ()
  ;; (a1) 3-base TvP vs HT/Archon/Immortal/Carrier emits ghost-academy at T1-core strictly ahead of
  ;;      Fusion Core and redundant 3rd Starport!
  (define owm-w69-tvp-ht-imm
    (mk-owm-summary #:frame 10080 #:enemy-race 'Protoss #:confirmed-bases 3 #:req-aa? #t
                    #:believed-army-sup 58 #:believed-army-val 4400
                    #:known-units (hasheq 'high-templar 1 'archon 1 'immortal 2 'stalker 8 'carrier 2)
                    #:known-bldgs (hasheq 'nexus 3 'gateway 6 'robotics-facility 1 'templar-archive 1 'stargate 1)))
  (define st-w69-ga1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w69-ga1 #t)
  (define out-w69-ga1
    (step-macro-engine!
     st-w69-ga1
     (mk-step-input #:frame 10080 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 420 #:gas 240 #:supply-used 108 #:supply-cap 150
                    #:mineral-harvesters 38 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 13 'barracks 4 'barracks-reactor 2
                                          'barracks-techlab 2 'factory 1 'factory-techlab 1
                                          'starport 2 'starport-reactor 2 'engineering-bay 1 'armory 1 'refinery 6)
                    #:open-slots (hasheq 'barracks-reactor 4 'barracks-techlab 2 'factory-techlab 1
                                         'starport-reactor 4 'worker 50)
                    #:units (hasheq 'scv 50 'marine 18 'marauder 8 'medivac 4 'viking-fighter 6)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells)
                    #:owm owm-w69-tvp-ht-imm)))
  (define ords-w69-ga1 (macro-step-output-orders out-w69-ga1))
  (define resv-w69-ga1 (macro-step-output-reservations out-w69-ga1))
  (check-true (and (or (orders-have-sym? ords-w69-ga1 'ghost-academy)
                       (reservations-have-sym? resv-w69-ga1 'ghost-academy))
                   (not (orders-have-sym? ords-w69-ga1 'fusion-core))
                   (not (reservations-have-sym? resv-w69-ga1 'fusion-core))
                   (not (orders-have-sym? ords-w69-ga1 'starport)))
              (format "w69-p0-3a1: 3b TvP vs HT/Archon/Immortal emits ghost-academy ahead of FusionCore & 3rd Starport (ords=~a, resv=~a)"
                      (map macro-order-sym ords-w69-ga1) resv-w69-ga1))

  ;; (a2) Lowered 16.0 shield-ball / >= 2 Immortals+Colossi trigger at 7:30 (10080f) promotes ghost-academy!
  (define st-w69-ga2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w69-ga2 #t)
  (define out-w69-ga2
    (step-macro-engine!
     st-w69-ga2
     (mk-step-input #:frame 10080 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 420 #:gas 220 #:supply-used 104 #:supply-cap 146
                    #:mineral-harvesters 38 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 12 'barracks 5 'barracks-reactor 3
                                          'barracks-techlab 2 'factory 1 'factory-techlab 1
                                          'starport 1 'starport-reactor 1 'engineering-bay 1 'refinery 6)
                    #:open-slots (hasheq 'barracks-reactor 6 'barracks-techlab 2 'worker 50)
                    #:units (hasheq 'scv 50 'marine 18 'marauder 8 'medivac 4 'siege-tank 2)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells)
                    #:owm (mk-owm-summary #:frame 10080 #:enemy-race 'Protoss #:confirmed-bases 3
                                          #:believed-army-sup 20 #:believed-army-val 1700
                                          #:known-units (hasheq 'stalker 4 'immortal 2)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w69-ga2) 'ghost-academy)
                  (reservations-have-sym? (macro-step-output-reservations out-w69-ga2) 'ghost-academy))
              (format "w69-p0-3a2: 3b 5-Rax TvP at 7:30 vs 16.0 supply shield-ball (4 Stalker + 2 Immortal) promotes ghost-academy (ords=~a, resv=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w69-ga2))
                      (macro-step-output-reservations out-w69-ga2)))

  ;; (a3) Ready ghost-academy + open barracks-techlab yields >= 0.10 Ghost share AND live ghost train order!
  (define owm-w69-tvp-ht-gnd
    (mk-owm-summary #:frame 11800 #:enemy-race 'Protoss #:confirmed-bases 3
                    #:believed-army-sup 58 #:believed-army-val 4200
                    #:known-units (hasheq 'high-templar 2 'archon 2 'immortal 3 'stalker 10 'zealot 8)
                    #:known-bldgs (hasheq 'nexus 3 'gateway 6 'robotics-facility 1 'templar-archive 1)))
  (define st-w69-gh3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w69-gh3 #t)
  (define out-w69-gh3
    (step-macro-engine!
     st-w69-gh3
     (mk-step-input #:frame 11800 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 340 #:gas 260 #:supply-used 118 #:supply-cap 160
                    #:mineral-harvesters 48 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'orbital-command 5 'supply-depot 18 'barracks 5 'barracks-reactor 3
                                          'barracks-techlab 2 'ghost-academy 1 'factory 1 'factory-techlab 1
                                          'starport 1 'starport-reactor 1 'engineering-bay 2 'refinery 8)
                    #:open-slots (hasheq 'townhall-any 0 'barracks-reactor 6 'barracks-techlab 2 'factory-techlab 1 'worker 66)
                    #:units (hasheq 'scv 66 'marine 20 'marauder 8 'siege-tank 2 'medivac 4 'ghost 0)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells personal-cloaking
                                            terran-infantry-weapons-1 terran-infantry-armor-1
                                            terran-infantry-weapons-2 terran-infantry-armor-2)
                    #:owm owm-w69-tvp-ht-gnd)))
  (define mix-w69-gh3 (macro-step-output-comp-mix out-w69-gh3))
  (define ords-w69-gh3 (macro-step-output-orders out-w69-gh3))
  (check-true (and (>= (hash-ref mix-w69-gh3 'ghost 0.0) 0.10)
                   (orders-have-sym? ords-w69-gh3 'ghost))
              (format "w69-p0-3a3: Ready ghost-academy + barracks-techlab yields ghost >= 0.10 & live ghost train order (mix=~a, ords=~a)"
                      mix-w69-gh3 (map macro-order-sym ords-w69-gh3)))

  ;; (a4) tech-dag parallel sibling resolution starts ghost-academy while barracks-techlab is building!
  (define-values (ga-act _ga-chain)
    (resolve-prereq-chain 'ghost
                          (hasheq 'barracks 3)
                          (hasheq 'barracks 3 'barracks-techlab 1)
                          (hasheq) '() '()))
  (check-equal? ga-act 'ghost-academy
                "w69-p0-3a4: resolve-prereq-chain advances ghost-academy in parallel while barracks-techlab constructs")

  ;; (b1) Ground PvP vs Stalker/Immortal/Zealot (+ Cannon/Battery wall, < 4 enemy Carriers+Tempests)
  ;;      outputs cohesive Immortal+Chargelot+Archon+Colossus core with tempest <= 0.08!
  (define p-w69-pvp-rdy
    (hasheq 'nexus 6 'pylon 22 'gateway 10 'warp-gate 10 'cybernetics-core 1
            'twilight-council 1 'templar-archive 1 'robotics-facility 2 'robotics-bay 1
            'stargate 3 'fleet-beacon 1 'forge 2 'assimilator 10
            'photon-cannon 4 'shield-battery 4))
  (define owm-w69-pvp-gnd
    (mk-owm-summary #:frame 16500 #:enemy-race 'Protoss #:confirmed-bases 4
                    #:believed-army-sup 92 #:believed-army-val 6800
                    #:known-units (hasheq 'stalker 22 'zealot 18 'immortal 6 'archon 2)
                    #:known-bldgs (hasheq 'nexus 4 'gateway 10 'robotics-facility 2 'photon-cannon 10 'shield-battery 6)))
  (define st-w69-pvp1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w69-pvp1 #t)
  (define out-w69-pvp1
    (step-macro-engine!
     st-w69-pvp1
     (mk-step-input #:frame 16500 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 820 #:gas 560 #:supply-used 132 #:supply-cap 194
                    #:mineral-harvesters 50 #:gas-harvesters 20
                    #:ready-bldgs p-w69-pvp-rdy
                    #:open-slots (hasheq 'townhall-any 0 'warp-gate 8 'robotics-facility 2 'stargate 2 'worker 70)
                    #:units (hasheq 'probe 70 'stalker 14 'zealot 10 'immortal 3 'archon 1 'colossus 0 'observer 1 'warp-prism 1)
                    #:researched-upgrades '(warp-gate-research charge blink psi-storm extended-thermal-lance
                                            protoss-ground-weapons-3 protoss-ground-armor-3 protoss-shields-3)
                    #:owm owm-w69-pvp-gnd)))
  (define mix-w69-pvp1 (macro-step-output-comp-mix out-w69-pvp1))
  (define cia-col-sh (+ (hash-ref mix-w69-pvp1 'immortal 0.0)
                        (hash-ref mix-w69-pvp1 'zealot 0.0)
                        (hash-ref mix-w69-pvp1 'archon 0.0)
                        (hash-ref mix-w69-pvp1 'colossus 0.0)))
  (check-true (and (<= (hash-ref mix-w69-pvp1 'tempest 0.0) 0.0801)
                   (>= cia-col-sh 0.65)
                   (>= (hash-ref mix-w69-pvp1 'colossus 0.0) 0.12)
                   (>= (hash-ref mix-w69-pvp1 'archon 0.0) 0.12)
                   (>= (hash-ref mix-w69-pvp1 'zealot 0.0) 0.12)
                   (> (hash-ref mix-w69-pvp1 'immortal 0.0) 0.04)
                   (<= (hash-ref mix-w69-pvp1 'stalker 0.0) 0.10)
                   (orders-have-sym? (macro-step-output-orders out-w69-pvp1) 'colossus))
              (format "w69-p0-3b1: Ground PvP vs Stalker/Immortal/Zealot outputs CIA+Colossus core (>=0.65), trains Colossus, & caps Tempest <= 0.08 (cia+col=~a, mix=~a, ords=~a)"
                      cia-col-sh mix-w69-pvp1 (map macro-order-sym (macro-step-output-orders out-w69-pvp1))))

  ;; (b2) Negative control: PvP vs >= 5 Carriers/Tempests still builds Tempests (> 0.12)!
  (define owm-w69-pvp-sky
    (mk-owm-summary #:frame 18500 #:enemy-race 'Protoss #:confirmed-bases 4 #:req-aa? #t
                    #:believed-army-sup 78 #:believed-army-val 7600
                    #:known-units (hasheq 'carrier 4 'tempest 3 'stalker 8 'zealot 8)
                    #:known-bldgs (hasheq 'nexus 4 'stargate 3 'fleet-beacon 1)))
  (define st-w69-pvp2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w69-pvp2 #t)
  (define out-w69-pvp2
    (step-macro-engine!
     st-w69-pvp2
     (mk-step-input #:frame 18500 #:race 'Protoss #:enemy-race 'Protoss
                    #:minerals 950 #:gas 700 #:supply-used 132 #:supply-cap 194
                    #:mineral-harvesters 50 #:gas-harvesters 20
                    #:ready-bldgs p-w69-pvp-rdy
                    #:open-slots (hasheq 'townhall-any 0 'warp-gate 8 'robotics-facility 2 'stargate 3 'worker 70)
                    #:units (hasheq 'probe 70 'stalker 12 'archon 6 'tempest 0 'observer 1 'warp-prism 1)
                    #:researched-upgrades '(warp-gate-research charge blink psi-storm extended-thermal-lance
                                            protoss-ground-weapons-3 protoss-ground-armor-3 protoss-shields-3
                                            protoss-air-weapons-3 protoss-air-armor-3)
                    #:owm owm-w69-pvp-sky)))
  (define mix-w69-pvp2 (macro-step-output-comp-mix out-w69-pvp2))
  (check-true (and (> (hash-ref mix-w69-pvp2 'tempest 0.0) 0.12)
                   (orders-have-sym? (macro-step-output-orders out-w69-pvp2) 'tempest))
              (format "w69-p0-3b2: Negative control - PvP vs 4 Carriers + 3 Tempests keeps Tempest > 0.12 & trains Tempest (mix=~a, ords=~a)"
                      mix-w69-pvp2 (map macro-order-sym (macro-step-output-orders out-w69-pvp2))))

  ;; (c1) 2-3b PvT at 6:15 (8400f) vs Bio+Tank schedules robotics-bay cleanly at T1-core (#5190909)!
  (define owm-w69-pvt-615
    (mk-owm-summary #:frame 8400 #:enemy-race 'Terran #:confirmed-bases 2
                    #:believed-army-sup 34 #:believed-army-val 2200
                    #:known-units (hasheq 'marine 12 'marauder 4 'siege-tank 3 'medivac 2)
                    #:known-bldgs (hasheq 'orbital-command 2 'barracks 3 'factory 1 'starport 1)))
  (define st-w69-pvt1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w69-pvt1 #t)
  (define out-w69-pvt1
    (step-macro-engine!
     st-w69-pvt1
     (mk-step-input #:frame 8400 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 360 #:gas 220 #:supply-used 76 #:supply-cap 102
                    #:mineral-harvesters 30 #:gas-harvesters 8
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 8 'gateway 4 'warp-gate 4 'cybernetics-core 1
                                          'robotics-facility 1 'twilight-council 1 'assimilator 4)
                    #:total-bldgs (hasheq 'nexus 3 'pylon 8 'gateway 4 'warp-gate 4 'cybernetics-core 1
                                          'robotics-facility 1 'twilight-council 1 'assimilator 4)
                    #:open-slots (hasheq 'warp-gate 4 'robotics-facility 1 'worker 38)
                    #:units (hasheq 'probe 38 'stalker 8 'zealot 6 'immortal 2 'observer 1)
                    #:researched-upgrades '(warp-gate-research charge)
                    #:owm owm-w69-pvt-615)))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w69-pvt1) 'robotics-bay)
                  (reservations-have-sym? (macro-step-output-reservations out-w69-pvt1) 'robotics-bay))
              (format "w69-p0-3c1: 2-3b PvT at 6:15 vs Bio+Tank schedules robotics-bay cleanly (ords=~a, resv=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w69-pvt1))
                      (macro-step-output-reservations out-w69-pvt1)))

  ;; (c2) Negative control: early < 5:30 PvT facing 3-Rax mass Reapers keeps Stalker defense intact (0 robotics-bay)!
  (define st-w69-pvt2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w69-pvt2 #t)
  (define out-w69-pvt2
    (step-macro-engine!
     st-w69-pvt2
     (mk-step-input #:frame 4800 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 340 #:gas 200 #:supply-used 42 #:supply-cap 62
                    #:mineral-harvesters 22 #:gas-harvesters 6
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 5 'gateway 3 'warp-gate 3 'cybernetics-core 1
                                          'robotics-facility 1 'assimilator 2)
                    #:open-slots (hasheq 'warp-gate 3 'robotics-facility 1 'worker 28)
                    #:units (hasheq 'probe 28 'stalker 2)
                    #:researched-upgrades '(warp-gate-research)
                    #:owm (mk-owm-summary #:frame 4800 #:enemy-race 'Terran #:confirmed-bases 1
                                          #:believed-army-sup 10 #:believed-army-val 700
                                          #:known-units (hasheq 'reaper 5 'marine 4)
                                          #:known-bldgs (hasheq 'orbital-command 1 'barracks 3)))))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w69-pvt2) 'robotics-bay)
                   (reservations-have-sym? (macro-step-output-reservations out-w69-pvt2) 'robotics-bay))
               (format "w69-p0-3c2: Negative control - early 3:34 PvT vs 3-Rax mass Reapers preserves Stalker defense (0 robotics-bay, ords=~a)"
                       (map macro-order-sym (macro-step-output-orders out-w69-pvt2)))))

;; =============================================================================
;; Wave 70 Lane 3 Regressions (W70-P0-3):
;;   1) Terran Dual-EBay Parallel +2/+2 Start & Escrow (< 200M post-1st-upg unblock)
;;   2) Protoss T0/T1 Immediate Extended Thermal Lance (PvT, PvZ, PvP) & Prompt Blink
;;   3) Zerg Glial (< 9:00) & Centrifugal Hooks (<= 8:30) ahead of speculative Hydra upgs,
;;      plus immediate Hive Chitinous Plating / Anabolic Synthesis & Adrenal Glands
;;   4) Terran <= 1 Default Raven (<= 2 strictly vs >= 4 mass-cloak) & Zerg <= 2 Viper
;;      below 150 supply (<= 3 at max-out vs heavy Tank / Capital-Air)
;;   5) Non-noop goal-cortex `mp-cohorts` 1st Warp Prism boost & OWM Clade / Fog wiring
;; =============================================================================
(let ()
  ;; (1) Terran Dual-EBay Parallel +2/+2: with 2 ready Engineering Bays + ready Armory at 350M/350G
  ;;     (leaving 175M < 200M after +2 Weapons!), starts BOTH +2 Weapons and +2 Armor on the same step!
  (define owm-w70-tvz
    (mk-owm-summary #:frame 11800 #:enemy-race 'Zerg #:confirmed-bases 4
                    #:believed-army-sup 60 #:believed-army-val 3800
                    #:known-units (hasheq 'zergling 30 'baneling 12 'hydralisk 8 'queen 5)
                    #:known-bldgs (hasheq 'hatchery 3 'lair 1 'baneling-nest 1 'hydralisk-den 1)))
  (define (mk-w70-dual-ebay-inp min-amt gas-amt)
    (mk-step-input #:frame 11800 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals min-amt #:gas gas-amt #:supply-used 118 #:supply-cap 158
                   #:mineral-harvesters 38 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 14 'refinery 5
                                         'barracks 6 'barracks-reactor 4 'barracks-techlab 2
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                         'engineering-bay 2 'armory 1)
                   #:total-bldgs (hasheq 'orbital-command 3 'command-center 1 'supply-depot 14 'refinery 5
                                         'barracks 6 'barracks-reactor 4 'barracks-techlab 2
                                         'factory 1 'factory-techlab 1 'starport 1 'starport-reactor 1
                                         'engineering-bay 2 'armory 1)
                   #:open-slots (hasheq 'townhall-any 0 'engineering-bay 2 'armory 0 'barracks-reactor 4 'barracks-techlab 1
                                        'factory-techlab 0 'starport-reactor 0 'worker 52)
                   #:units (hasheq 'scv 52 'marine 28 'marauder 8 'siege-tank 4 'medivac 4)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells
                                           terran-infantry-weapons-1 terran-infantry-armor-1)
                   #:owm owm-w70-tvz))
  (define st-w70-eb2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w70-eb2 #t)
  (define out-w70-eb2 (step-macro-engine! st-w70-eb2 (mk-w70-dual-ebay-inp 350 350)))
  (define ords-w70-eb2 (macro-step-output-orders out-w70-eb2))
  (check-true (and (orders-have-sym? ords-w70-eb2 'terran-infantry-weapons-2)
                   (orders-have-sym? ords-w70-eb2 'terran-infantry-armor-2))
              (format "w70-p0-3-eb1: Dual-EBay Terran Bio at 350M/350G starts BOTH +2 Weapons and +2 Armor in parallel (ords=~a)"
                      (map macro-order-sym ords-w70-eb2)))

  (define st-w70-eb2-resv (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w70-eb2-resv #t)
  (define out-w70-eb2-resv (step-macro-engine! st-w70-eb2-resv (mk-w70-dual-ebay-inp 350 295)))
  (check-true (and (orders-have-sym? (macro-step-output-orders out-w70-eb2-resv) 'terran-infantry-weapons-2)
                   (or (orders-have-sym? (macro-step-output-orders out-w70-eb2-resv) 'terran-infantry-armor-2)
                       (reservations-have-sym? (macro-step-output-reservations out-w70-eb2-resv) 'terran-infantry-armor-2)))
              "w70-p0-3-eb2: Dual-EBay Terran Bio at 350M/295G starts +2 Weapons and reserves +2 Armor on EBay #2")

  ;; (2) Protoss Immediate Extended Thermal Lance across PvT, PvZ, and PvP at 220M/180G (< 450M & < 350G)!
  (define (run-w70-etl-matchup enemy-race-sym known-units-ht
                               #:minerals [minerals 220] #:gas [gas 180]
                               #:live-col [live-col 1] #:col-eta [col-eta 0.0])
    (define st-etl (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st-etl #t)
    (step-macro-engine!
     st-etl
     (mk-step-input #:frame 9184 #:race 'Protoss #:enemy-race enemy-race-sym
                    #:minerals minerals #:gas gas #:supply-used 94 #:supply-cap 130
                    #:mineral-harvesters 34 #:gas-harvesters 10
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'gateway 5 'warp-gate 5 'cybernetics-core 1
                                          'robotics-facility 1 'robotics-bay 1 'twilight-council 1 'forge 1 'assimilator 4)
                    #:open-slots (hasheq 'townhall-any 0 'warp-gate 4 'robotics-facility (if (> col-eta 0.0) 0 1)
                                         'robotics-bay 1 'twilight-council 0 'forge 0 'worker 44)
                    #:in-progress-etas-sec (if (> col-eta 0.0) (hasheq 'colossus col-eta) (hasheq))
                    #:units (hasheq 'probe 44 'stalker 8 'zealot 6 'immortal 2 'colossus live-col 'observer 2)
                    #:researched-upgrades '(warp-gate-research charge)
                    #:owm (mk-owm-summary #:frame 9184 #:enemy-race enemy-race-sym #:confirmed-bases 3
                                          #:believed-army-sup 48 #:believed-army-val 3200
                                          #:known-units known-units-ht))))
  (define out-w70-etl-pvt (run-w70-etl-matchup 'Terran (hasheq 'marine 20 'marauder 6 'medivac 2)))
  (define out-w70-etl-pvz (run-w70-etl-matchup 'Zerg (hasheq 'roach 10 'hydralisk 8 'zergling 16)))
  (define out-w70-etl-pvp (run-w70-etl-matchup 'Protoss (hasheq 'stalker 10 'zealot 6 'immortal 3)
                                               #:live-col 0 #:col-eta 18.0)) ; Colossus #1 currently training!
  (check-true (and (orders-have-sym? (macro-step-output-orders out-w70-etl-pvt) 'extended-thermal-lance)
                   (orders-have-sym? (macro-step-output-orders out-w70-etl-pvz) 'extended-thermal-lance)
                   (orders-have-sym? (macro-step-output-orders out-w70-etl-pvp) 'extended-thermal-lance))
              "w70-p0-3-etl1: Ready RoboticsBay immediately starts extended-thermal-lance across PvT, PvZ, and PvP (even while Colossus #1 is training at 220M/180G)")

  ;; Same bio pressure, same open Robo. Only the bank or the first Colossus changes.
  (define (bio-orders minerals gas #:eta [eta 0.0])
    (macro-step-output-orders
     (run-w70-etl-matchup 'Terran (hasheq 'marine 23 'marauder 6 'medivac 2)
                          #:minerals minerals #:gas gas #:live-col 0 #:col-eta eta)))
  (for ([bank '((300 200) (410 350) (449 350) (450 349))])
    (define orders (apply bio-orders bank))
    (check-true (orders-have-sym? orders 'colossus) (format "First Colossus funded at ~a" bank))
    (check-false (orders-have-sym? orders 'extended-thermal-lance) (format "Defer range at ~a" bank)))
  (define both-orders (bio-orders 450 350))
  (check-true (orders-have-sym? both-orders 'colossus))
  (check-true (orders-have-sym? both-orders 'extended-thermal-lance))
  (check-true (orders-have-sym? (bio-orders 350 350 #:eta 18.0) 'extended-thermal-lance)
              "Queued first Colossus releases the mineral reserve for range")
  (define expanding-with-colossus
    (run-w70-etl-matchup 'Terran (hasheq 'marine 23 'marauder 6 'medivac 2)
                         #:minerals 410 #:gas 350 #:live-col 0 #:col-eta 18.0))
  (check-true (orders-have-sym? (macro-step-output-orders expanding-with-colossus) 'nexus))
  (check-true (reservations-have-sym? (macro-step-output-reservations expanding-with-colossus)
                                     'extended-thermal-lance)
              "Once the first Colossus is training, expansion can proceed with range reserved")

  ;; Prompt Blink on ready TwilightCouncil once Charge is done (at 38w, < 44w static scaling floor)
  (define st-w70-blk (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w70-blk #t)
  (define out-w70-blk
    (step-macro-engine!
     st-w70-blk
     (mk-step-input #:frame 8600 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 220 #:gas 170 #:supply-used 78 #:supply-cap 106
                    #:mineral-harvesters 28 #:gas-harvesters 10
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 9 'gateway 4 'warp-gate 4 'cybernetics-core 1
                                          'twilight-council 1 'robotics-facility 1 'forge 1 'assimilator 4)
                    #:total-bldgs (hasheq 'nexus 3 'pylon 9 'gateway 4 'warp-gate 4 'cybernetics-core 1
                                          'twilight-council 1 'robotics-facility 1 'robotics-bay 1 'forge 1 'assimilator 4)
                    #:open-slots (hasheq 'townhall-any 0 'warp-gate 3 'twilight-council 1 'robotics-facility 0 'forge 0 'worker 38)
                    #:units (hasheq 'probe 38 'stalker 6 'zealot 4 'immortal 1 'observer 1)
                    #:researched-upgrades '(warp-gate-research charge)
                    #:owm (mk-owm-summary #:frame 8600 #:enemy-race 'Terran #:confirmed-bases 2
                                          #:believed-army-sup 34 #:believed-army-val 2200
                                          #:known-units (hasheq 'marine 14 'marauder 4 'medivac 2)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-w70-blk) 'blink)
              "w70-p0-3-blk1: Ready TwilightCouncil with Charge done & 6 Stalkers promptly starts Blink at 220M/170G")

  ;; 5208622, 4:53. Charge is complete, both Nexuses are busy, and a second
  ;; wave meets the escort outside the natural. Blink consumed the next warp-in.
  (define (blink-defense bank #:slots [gates 3] #:stalkers [stalkers 1]
                         #:count [count 5] #:enemy [enemy 'zergling] #:x [x 80.0]
                         #:refused [refused #f])
    (define st (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st #t)
    (define ready (hasheq 'nexus 2 'pylon 3 'warp-gate 3 'assimilator 2 'cybernetics-core 1
                          'robotics-facility 1 'twilight-council 1))
    (define fp
      (build-frame-perception
       6560 (append (list (mk-fp-unit 1 'zealot 80.0 108.0) (mk-fp-unit 2 'zealot 59.0 138.0)
                          (mk-fp-unit 3 'adept 80.0 108.0) (mk-fp-unit 4 'warp-prism 32.0 139.0))
                    (for/list ([i (in-range stalkers)]) (mk-fp-unit (+ 10 i) 'stalker 80.0 108.0)))
       (list (mk-fp-unit 20 'nexus 32.0 139.0) (mk-fp-unit 21 'nexus 59.0 138.0))
       (for/list ([i (in-range count)]) (mk-fp-unit (+ 30 i) enemy x 108.0))
       '() #:race 'Protoss #:minerals bank #:vespene 279 #:supply-used 44 #:supply-cap 54))
    (step-macro-engine!
     st (mk-step-input
         #:frame 6560 #:race 'Protoss #:enemy-race 'Zerg #:minerals bank #:gas 279
         #:supply-used 44 #:supply-cap 54 #:pending-supply 8 #:mineral-harvesters 30 #:gas-harvesters 2
         #:ready-bldgs ready #:total-bldgs (hash-set* ready 'gateway 1 'pylon 4)
         #:open-slots (hasheq 'worker 30 'townhall-any 0 'gateway 0 'warp-gate gates 'twilight-council 1 'robotics-facility 1)
         #:units (hasheq 'probe 34 'zealot 2 'adept 1 'stalker stalkers 'warp-prism 1)
         #:perception fp #:physical-refusals refused #:researched-upgrades '(warp-gate-research charge)
         #:anchors-xy (hasheq 'main '(32.0 . 139.0) 'natural '(59.0 . 138.0))
         #:owm (mk-owm-summary #:frame 6560 #:enemy-race 'Zerg #:confirmed-bases 2 #:est-workers 20
                               #:believed-army-sup 18 #:believed-army-val 900 #:known-bldgs (hasheq 'hatchery 2)
                               #:known-units (hasheq 'zergling 12)))))
  (define thin (blink-defense 150))
  (check-true (orders-have-sym? (macro-step-output-orders thin) 'zealot))
  (check-false (orders-have-sym? (macro-step-output-orders thin) 'blink))
  (check-false (reservations-have-sym? (macro-step-output-reservations thin) 'blink))
  (define funded (blink-defense 250))
  (check-true (orders-have-sym? (macro-step-output-orders funded) 'zealot))
  (for ([out (list funded (blink-defense 150 #:slots 0) (blink-defense 150 #:refused '(zealot))
                   (blink-defense 150 #:count 0) (blink-defense 150 #:count 1)
                   (blink-defense 150 #:enemy 'baneling) (blink-defense 150 #:enemy 'hellion)
                   (blink-defense 150 #:x 120.0) (blink-defense 150 #:stalkers 3))])
    (check-true (orders-have-sym? (macro-step-output-orders out) 'blink)))

  ;; (3a) Zerg Glial Reconstitution prioritized ahead of speculative Hydra upgrades (0 live Hydras, 52w, >= 4 Roaches)
  (define st-w70-glial (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w70-glial #t)
  (define out-w70-glial
    (step-macro-engine!
     st-w70-glial
     (mk-step-input #:frame 8960 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 420 #:gas 120 #:supply-used 96 #:supply-cap 130 #:larva-count 3
                    #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'evolution-chamber 2 'extractor 6)
                    #:total-bldgs (hasheq 'hatchery 4 'lair 1 'spawning-pool 1 'roach-warren 1 'baneling-nest 1
                                          'hydralisk-den 1 'evolution-chamber 2 'extractor 6)
                    #:open-slots (hasheq 'townhall-any 0 'roach-warren 1 'hydralisk-den 1 'evolution-chamber 0 'larva 3 'worker 52)
                    #:units (hasheq 'drone 52 'queen 4 'overseer 2 'roach 6 'hydralisk 0 'zergling 10 'overlord 14)
                    #:researched-upgrades '(metabolic-boost)
                    #:pending-upgrades '(zerg-missile-weapons-1 zerg-ground-armor-1)
                    #:owm (mk-owm-summary #:frame 8960 #:enemy-race 'Protoss #:confirmed-bases 3
                                          #:believed-army-sup 44 #:believed-army-val 3100
                                          #:known-units (hasheq 'stalker 8 'zealot 8 'immortal 2)))))
  (check-true (and (orders-have-sym? (macro-step-output-orders out-w70-glial) 'glial-reconstitution)
                   (not (orders-have-sym? (macro-step-output-orders out-w70-glial) 'grooved-spines))
                   (not (orders-have-sym? (macro-step-output-orders out-w70-glial) 'muscular-augments)))
              (format "w70-p0-3-z1: Fielded Roaches (>= 4) on Lair prioritize glial-reconstitution ahead of speculative Hydra upgrades (ords=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w70-glial))))

  ;; (3b) Zerg Centrifugal Hooks (<= 8:30) starts immediately on Lair + BanelingNest at 165G
  ;;      while Evolution Chambers are busy researching +1/+1 (no 375G Lair +2 starvation lock!)
  (define st-w70-hooks (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w70-hooks #t)
  (define out-w70-hooks
    (step-macro-engine!
     st-w70-hooks
     (mk-step-input #:frame 9600 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 420 #:gas 165 #:supply-used 94 #:supply-cap 130 #:larva-count 4
                    #:mineral-harvesters 36 #:gas-harvesters 10
                    #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'baneling-nest 1 'roach-warren 1
                                          'evolution-chamber 2 'extractor 6)
                    #:total-bldgs (hasheq 'hatchery 4 'lair 1 'spawning-pool 1 'baneling-nest 1 'roach-warren 1
                                          'hydralisk-den 1 'evolution-chamber 2 'extractor 6)
                    #:open-slots (hasheq 'townhall-any 0 'baneling-nest 1 'roach-warren 0 'evolution-chamber 0 'larva 4 'worker 46)
                    #:units (hasheq 'drone 46 'queen 5 'overseer 2 'zergling 24 'baneling 6 'overlord 13)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution)
                    #:pending-upgrades '(zerg-melee-weapons-1 zerg-ground-armor-1)
                    #:owm (mk-owm-summary #:frame 9600 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:believed-army-sup 46 #:believed-army-val 2900
                                          #:known-units (hasheq 'marine 18 'marauder 4 'medivac 2 'siege-tank 2)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-w70-hooks) 'centrifical-hooks)
              (format "w70-p0-3-z2: Lair + BanelingNest starts centrifical-hooks at 220M/165G while Evos research +1 (ords=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w70-hooks))))

  ;; (3c) Zerg Hive + UltraliskCavern + SpawningPool immediately starts Chitinous Plating & Adrenal Glands
  ;;      at 380M/360G even with < 2 Ultralisks / < 2 Vipers alive (curing 21:00 Chitinous & 19:22 Adrenal lag)!
  (define st-w70-hive (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w70-hive #t)
  (define out-w70-hive
    (step-macro-engine!
     st-w70-hive
     (mk-step-input #:frame 14800 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 380 #:gas 360 #:supply-used 136 #:supply-cap 180 #:larva-count 4
                    #:mineral-harvesters 44 #:gas-harvesters 16
                    #:ready-bldgs (hasheq 'hatchery 3 'hive 1 'spawning-pool 1 'baneling-nest 1 'hydralisk-den 1 'lurker-den 1
                                          'infestation-pit 1 'ultralisk-cavern 1 'evolution-chamber 2 'spore-crawler 4 'extractor 6)
                    #:open-slots (hasheq 'townhall-any 0 'ultralisk-cavern 1 'spawning-pool 1 'hydralisk-den 0 'lurker-den 0
                                         'infestation-pit 0 'evolution-chamber 0 'larva 4 'worker 60)
                    #:units (hasheq 'drone 60 'queen 5 'overseer 2 'zergling 24 'baneling 10 'lurker 2 'ultralisk 1 'viper 0 'overlord 18)
                    #:researched-upgrades '(metabolic-boost centrifical-hooks grooved-spines muscular-augments
                                            seismic-spines adaptive-talons zerg-melee-weapons-2 zerg-ground-armor-2)
                    #:pending-upgrades '(zerg-melee-weapons-3 zerg-ground-armor-3)
                    #:owm (mk-owm-summary #:frame 14800 #:enemy-race 'Terran #:confirmed-bases 4
                                          #:believed-army-sup 72 #:believed-army-val 4900
                                          #:known-units (hasheq 'marine 32 'marauder 10 'medivac 4 'widow-mine 4)))))
  (define ords-w70-hive (macro-step-output-orders out-w70-hive))
  (check-true (and (orders-have-sym? ords-w70-hive 'chitinous-plating)
                   (orders-have-sym? ords-w70-hive 'zergling-attackspeed))
              (format "w70-p0-3-z3: Hive + UltraliskCavern + SpawningPool starts chitinous-plating & zergling-attackspeed at T1-core (ords=~a)"
                      (map macro-order-sym ords-w70-hive)))

  ;; (4a) Terran Raven Gas Discipline: <= 1 Raven default in non-mass-cloak games; <= 2 strictly vs >= 4 Banshees/DTs/Lurkers
  (define inp-w70-rav-noclk
    (mk-step-input #:frame 14000 #:race 'Terran #:enemy-race 'Terran
                   #:minerals 650 #:gas 500 #:supply-used 130 #:supply-cap 174
                   #:mineral-harvesters 44 #:gas-harvesters 16
                   #:ready-bldgs (hasheq 'orbital-command 4 'supply-depot 16 'refinery 6
                                         'barracks 6 'barracks-reactor 4 'barracks-techlab 2
                                         'factory 2 'factory-techlab 2 'starport 2 'starport-techlab 2
                                         'engineering-bay 2 'armory 1)
                   #:open-slots (hasheq 'starport-techlab 2 'factory-techlab 2 'barracks-reactor 4 'worker 60)
                   #:units (hasheq 'scv 60 'marine 24 'siege-tank 6 'viking-fighter 4 'medivac 4 'raven 1)
                   #:researched-upgrades '(stimpack combat-shield terran-infantry-weapons-2 terran-infantry-armor-2)
                   #:owm (mk-owm-summary #:frame 14000 #:enemy-race 'Terran #:confirmed-bases 4
                                         #:believed-army-sup 72 #:believed-army-val 5200
                                         #:known-units (hasheq 'marine 20 'siege-tank-sieged 6 'medivac 12)))) ; 0 Banshees!
  (check-equal? (terran-max-live-ravens-cc inp-w70-rav-noclk (hasheq 'marine 20.0 'siege-tank-sieged 6.0 'medivac 12.0))
                1
                "w70-p0-3-rav1: Non-cloak TvT caps live Ravens strictly at 1")
  (define st-w70-rav1 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w70-rav1 #t)
  (define out-w70-rav1 (step-macro-engine! st-w70-rav1 inp-w70-rav-noclk))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w70-rav1) 'raven)
                   (reservations-have-sym? (macro-step-output-reservations out-w70-rav1) 'raven))
               "w70-p0-3-rav2: With 1 live Raven in non-cloak TvT, emits 0 2nd-Raven orders or reservations even at 500G")

  (define inp-w70-rav-mclk
    (struct-copy macro-step-input inp-w70-rav-noclk
                 [owm (mk-owm-summary #:frame 14000 #:enemy-race 'Terran #:confirmed-bases 4 #:req-det? #t
                                      #:believed-army-sup 68 #:believed-army-val 5400
                                      #:known-units (hasheq 'banshee 6 'siege-tank-sieged 5 'marine 16))]))
  (check-equal? (terran-max-live-ravens-cc inp-w70-rav-mclk (hasheq 'banshee 6.0 'siege-tank-sieged 5.0 'marine 16.0))
                2
                "w70-p0-3-rav3: Confirmed mass cloak (>= 4 Banshees/DTs/Lurkers) permits up to 2 detector Ravens")

  ;; (4b) Zerg Viper Gas Discipline: <= 2 Vipers below 150 supply; <= 3 at >= 150 supply vs heavy Tank / Capital-Air
  (define ed-w70-tanks (hasheq 'siege-tank-sieged 8.0 'marine 24.0 'thor 2.0 'medivac 4.0))
  (define (mk-w70-viper-inp sup-used live-vip)
    (mk-step-input #:frame 16500 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 700 #:gas 550 #:supply-used sup-used #:supply-cap 200 #:larva-count 5
                   #:mineral-harvesters 48 #:gas-harvesters 18
                   #:ready-bldgs (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'baneling-nest 1
                                         'hydralisk-den 1 'lurker-den 1 'infestation-pit 1
                                         'evolution-chamber 2 'extractor 7)
                   #:open-slots (hasheq 'larva 5 'worker 66)
                   #:units (hasheq 'drone 66 'queen 5 'hydralisk 12 'lurker 6 'zergling 20 'viper live-vip 'overlord 22)
                   #:researched-upgrades '(metabolic-boost centrifical-hooks grooved-spines muscular-augments
                                           seismic-spines adaptive-talons zergling-attackspeed
                                           zerg-missile-weapons-3 zerg-ground-armor-3)
                   #:owm (mk-owm-summary #:frame 16500 #:enemy-race 'Terran #:confirmed-bases 4
                                         #:believed-army-sup 84 #:believed-army-val 6400
                                         #:known-units (hasheq 'siege-tank-sieged 8 'marine 24 'thor 2 'medivac 4))))
  (define inp-vip-130 (mk-w70-viper-inp 130 2))
  (check-equal? (zerg-max-live-vipers-cc inp-vip-130 ed-w70-tanks #f #f) 2
                "w70-p0-3-vip1: Below 150 supply (130 sup), Zerg Viper cap is strictly 2 even vs 8 Siege Tanks")
  (define st-w70-vip130 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w70-vip130 #t)
  (define out-w70-vip130 (step-macro-engine! st-w70-vip130 inp-vip-130))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w70-vip130) 'viper)
                   (reservations-have-sym? (macro-step-output-reservations out-w70-vip130) 'viper))
               "w70-p0-3-vip2: At 130 supply with 2 live Vipers, emits 0 3rd-Viper orders or reservations")

  (define inp-vip-170-2 (mk-w70-viper-inp 170 2))
  (define inp-vip-170-3 (mk-w70-viper-inp 170 3))
  (check-equal? (zerg-max-live-vipers-cc inp-vip-170-2 ed-w70-tanks #f #f) 3
                "w70-p0-3-vip3: At >= 150 max-out supply (170 sup) vs >= 6 Tanks / Capital-Air, Zerg Viper cap rises to 3")
  (define st-w70-vip170-3 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w70-vip170-3 #t)
  (define out-w70-vip170-3 (step-macro-engine! st-w70-vip170-3 inp-vip-170-3))
  (check-false (or (orders-have-sym? (macro-step-output-orders out-w70-vip170-3) 'viper)
                   (reservations-have-sym? (macro-step-output-reservations out-w70-vip170-3) 'viper))
               "w70-p0-3-vip4: At 170 supply with 3 live Vipers, hard-caps Vipers at 3 (0 4th-Viper orders)")

  ;; (5a) Non-Noop `goal-cortex` `mp-cohorts` 1st Warp Prism Boost when `live-prisms == 0`!
  (define inp-w70-wp0
    (mk-step-input #:frame 10800 #:race 'Protoss #:enemy-race 'Zerg
                   #:minerals 550 #:gas 40 #:supply-used 98 #:supply-cap 134
                   #:mineral-harvesters 38 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 11 'gateway 5 'warp-gate 5 'cybernetics-core 1
                                         'robotics-facility 2 'robotics-bay 1 'twilight-council 1 'forge 2 'assimilator 4)
                   #:open-slots (hasheq 'townhall-any 0 'gateway 0 'warp-gate 0 'robotics-facility 2 'robotics-bay 0
                                        'twilight-council 0 'forge 0 'worker 50)
                   #:units (hasheq 'probe 50 'stalker 8 'zealot 8 'immortal 2 'observer 2) ; 0 live Warp Prisms & >= 12 sup Robo deficit!
                   #:researched-upgrades '(warp-gate-research charge blink extended-thermal-lance protoss-ground-weapons-1)
                   #:owm (mk-owm-summary #:frame 10800 #:enemy-race 'Zerg #:confirmed-bases 3
                                         #:believed-army-sup 68 #:believed-army-val 4600
                                         #:known-units (hasheq 'roach 18 'hydralisk 10 'zergling 12))))
  (define ed-w70-pvz (hasheq 'roach 18.0 'hydralisk 10.0 'zergling 12.0))
  (define goals-wp-lo (goal-activations 0.50 0.40 0.40 0.40 0.40 0.50 0.05 0.80 0.10 0.05)) ; push=0.05, sweep=0.05
  (define goals-wp-hi (goal-activations 0.50 0.40 0.40 0.40 0.40 0.50 0.95 0.10 0.05 0.90)) ; push=0.95, sweep=0.90
  (define sc-wp-lo (score-candidate-combat-units inp-w70-wp0 ed-w70-pvz #:goals goals-wp-lo))
  (define sc-wp-hi (score-candidate-combat-units inp-w70-wp0 ed-w70-pvz #:goals goals-wp-hi))
  (check-true (> (hash-ref sc-wp-hi 'warp-prism 0.0)
                 (* 1.15 (max 0.001 (hash-ref sc-wp-lo 'warp-prism 0.0))))
              (format "w70-p0-3-wp1: High push/sweep multiprong boosts 1st Warp Prism unit score at live-prisms=0 (lo=~a, hi=~a)"
                      (hash-ref sc-wp-lo 'warp-prism 0.0) (hash-ref sc-wp-hi 'warp-prism 0.0)))
  (define (run-wp0-solver goals-arg)
    (define st-wp (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st-wp #t)
    (define l-wp (make-resource-ledger inp-w70-wp0 #:state-key st-wp))
    (define wp-plan (worker-expand-plan 'macro 66 3 44.0 64.0 0.0 #t 0.0 goals-arg))
    (run-counter-comp-solver! st-wp l-wp inp-w70-wp0 #f wp-plan)
    l-wp)
  (define l-wp-lo (run-wp0-solver goals-wp-lo))
  (define l-wp-hi (run-wp0-solver goals-wp-hi))
  (define (ldg-committed? ldg sym)
    (not (not (findf (lambda (r) (eq? (ledger-request-id r) sym)) (ledger-committed-requests ldg)))))
  (check-true (and (not (ldg-committed? l-wp-lo 'warp-prism))
                   (ldg-committed? l-wp-hi 'warp-prism))
              "w70-p0-3-wp2: High push/sweep multiprong commits 1st Warp Prism on open Robo while passive low multiprong holds Robo for combat units")

  ;; (5b) OWM Clade Posterior Blending & Fog Static-Defense Recognition:
  ;;      When live `frame-perception` has 0 visible enemy structures, OWM remembered Planetary Fortress
  ;;      still suppresses melee Zergling/Baneling splash-feeding (`anti-pf-mult`)!
  (define fp-w70-fog0
    (build-frame-perception
     12000
     (list (mk-fp-unit 1 'drone 32.0 32.0))
     (list (mk-fp-unit 10 'hatchery 32.0 32.0))
     '() '())) ; 0 visible enemy structures in fp!
  (define ed-w70-pf-gnd (hasheq 'marine 12.0 'siege-tank 2.0))
  (define inp-w70-no-pf
    (mk-step-input #:frame 12000 #:race 'Zerg #:enemy-race 'Terran
                   #:ready-bldgs (hasheq 'hatchery 3 'lair 1 'spawning-pool 1 'baneling-nest 1 'roach-warren 1)
                   #:units (hasheq 'drone 54 'zergling 20 'baneling 6 'roach 8)
                   #:researched-upgrades '(metabolic-boost centrifical-hooks glial-reconstitution)
                   #:perception fp-w70-fog0
                   #:owm (mk-owm-summary #:frame 12000 #:enemy-race 'Terran #:confirmed-bases 3
                                         #:known-units (hasheq 'marine 12 'siege-tank 2)
                                         #:known-bldgs (hasheq 'orbital-command 3))))
  (define inp-w70-fog-pf
    (struct-copy macro-step-input inp-w70-no-pf
                 [owm (mk-owm-summary #:frame 12000 #:enemy-race 'Terran #:confirmed-bases 3
                                      #:known-units (hasheq 'marine 12 'siege-tank 2)
                                      #:known-bldgs (hasheq 'orbital-command 2 'planetary-fortress 2))]))
  (define sc-no-pf (score-candidate-combat-units inp-w70-no-pf ed-w70-pf-gnd))
  (define sc-fog-pf (score-candidate-combat-units inp-w70-fog-pf ed-w70-pf-gnd))
  (check-true (and (< (hash-ref sc-fog-pf 'zergling 0.0) (* 0.50 (hash-ref sc-no-pf 'zergling 0.0)))
                   (> (hash-ref sc-fog-pf 'ravager 0.0) (hash-ref sc-no-pf 'ravager 0.0)))
              "w70-p0-3-owm1: OWM-remembered Planetary Fortress in fog suppresses Zergling feed and boosts Ravager bile counter even with 0 visible PFs")

  (define owm-clade-robo (make-opponent-world-model 'Protoss))
  (void (step-opponent-world-model!
         owm-clade-robo
         (hash 'frame 9200 'enemy-race 'Protoss 'our-race 'Zerg
               'ally-units (list (hash 'id 10 'type 'overlord 'x 40.0 'y 40.0 'hp 200.0 'max-hp 200.0 'flying? #t))
               'ally-buildings (list (hash 'id 11 'type 'hatchery 'x 32.0 'y 32.0))
               'enemy-units (list (hash 'id 901 'type 'immortal 'x 120.0 'y 120.0 'hp 200.0 'shield 100.0)
                                  (hash 'id 902 'type 'colossus 'x 122.0 'y 120.0 'hp 200.0 'shield 150.0))
               'enemy-buildings (list (hash 'id 950 'type 'nexus 'x 160.0 'y 160.0)
                                      (hash 'id 951 'type 'nexus 'x 140.0 'y 160.0)
                                      (hash 'id 952 'type 'assimilator 'x 164.0 'y 160.0)
                                      (hash 'id 953 'type 'assimilator 'x 156.0 'y 164.0)))))
  (define bel-dist-robo
    (build-believed-enemy-distribution
     (mk-step-input #:frame 9400 #:race 'Zerg #:enemy-race 'Protoss
                    #:perception fp-w70-fog0
                    #:owm owm-clade-robo)))
  (check-true (> (+ (hash-ref bel-dist-robo 'immortal 0.0)
                    (hash-ref bel-dist-robo 'colossus 0.0))
                 1.5)
              (format "w70-p0-3-owm2: build-believed-enemy-distribution blends owm-observed-clade-shares for Robo units in fog (dist=~a)"
                      bel-dist-robo)))

;; =============================================================================
;; Wave 71 Lane W71-P0-C: 3b Backbone Unblock & Counter-Comp Quartet
;;   (3A) PvT Chargelot Frontline Pin (`charge` before `blink`, `< 6` Zealot Step-6 exemption, `>= 0.22` share)
;;   (3B) TvP Ghost Trigger & Ratio Calibration (0-HT Chargelot/Stalker & 0-HT Tempests vs HT/4b Shield-Ball)
;;   (3C) Sole `Spire -> GreaterSpire` Anti-Lockout Guard (`< 6` Corruptors vs Capital Air / Colossus)
;;   (3D) Cumulative `produced-oracles <= 2` Cap
;; =============================================================================
(let ()
  ;; (W71-P0-2) 3-base 54-SCV Bio-Tank Terran (5 Rax, splash gas-gated at 60G, 380M) unblocks Step-5b Rax #6 scaling!
  (define st-w71-rax6 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w71-rax6 #t)
  (define out-w71-rax6
    (step-macro-engine!
     st-w71-rax6
     (mk-step-input #:frame 11424 #:race 'Terran #:enemy-race 'Protoss
                    #:minerals 380 #:gas 60 #:supply-used 118 #:supply-cap 158
                    #:mineral-harvesters 42 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 14 'refinery 4
                                          'barracks 5 'barracks-reactor 3 'barracks-techlab 2
                                          'factory 2 'factory-techlab 2 'starport 1 'starport-reactor 1
                                          'ghost-academy 1 'engineering-bay 2 'armory 1)
                    #:total-bldgs (hasheq 'orbital-command 3 'command-center 1 'supply-depot 14 'refinery 4
                                          'barracks 5 'barracks-reactor 3 'barracks-techlab 2
                                          'factory 2 'factory-techlab 2 'starport 1 'starport-reactor 1
                                          'ghost-academy 1 'engineering-bay 2 'armory 1)
                    #:open-slots (hasheq 'townhall-any 0 'barracks-reactor 2 'barracks-techlab 1
                                         'factory-techlab 1 'starport-reactor 0 'engineering-bay 0 'armory 0 'worker 54)
                    #:units (hasheq 'scv 54 'marine 22 'marauder 8 'siege-tank 3 'medivac 4)
                    #:researched-upgrades '(stimpack combat-shield concussive-shells
                                            terran-infantry-weapons-1 terran-infantry-armor-1
                                            terran-infantry-weapons-2 terran-infantry-armor-2)
                    #:owm (mk-owm-summary #:frame 11424 #:enemy-race 'Protoss #:confirmed-bases 3
                                          #:believed-army-sup 54 #:believed-army-val 3600
                                          #:known-units (hasheq 'zealot 10 'stalker 8 'immortal 2)))))
  (check-true (or (orders-have-sym? (macro-step-output-orders out-w71-rax6) 'barracks)
                  (reservations-have-sym? (macro-step-output-reservations out-w71-rax6) 'barracks))
              (format "w71-p0-2-cc1: 3b/54-SCV Terran with gas-gated TechLab (60G) unblocks Rax #6 scaling (ords=~a resv=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w71-rax6))
                      (macro-step-output-reservations out-w71-rax6)))

  ;; (3A-1) PvT Bio/Tank with ready TwilightCouncil & 0 live Zealots researches `charge` BEFORE `blink` (#5191538)!
  (define owm-w71-pvt-bt
    (mk-owm-summary #:frame 8200 #:enemy-race 'Terran #:confirmed-bases 2
                    #:believed-army-sup 36 #:believed-army-val 2400
                    #:known-units (hasheq 'marine 14 'marauder 6 'siege-tank 2 'medivac 2)
                    #:known-bldgs (hasheq 'orbital-command 2 'barracks 4 'factory 1 'starport 1)))
  (define st-w71-chg (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w71-chg #t)
  (define out-w71-chg
    (step-macro-engine!
     st-w71-chg
     (mk-step-input #:frame 8200 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 240 #:gas 160 #:supply-used 74 #:supply-cap 102
                    #:mineral-harvesters 28 #:gas-harvesters 10
                    #:ready-bldgs (hasheq 'nexus 2 'pylon 8 'gateway 4 'warp-gate 4 'cybernetics-core 1
                                          'twilight-council 1 'robotics-facility 1 'forge 1 'assimilator 4)
                    #:total-bldgs (hasheq 'nexus 3 'pylon 8 'gateway 4 'warp-gate 4 'cybernetics-core 1
                                          'twilight-council 1 'robotics-facility 1 'robotics-bay 1 'forge 1 'assimilator 4)
                    #:open-slots (hasheq 'townhall-any 0 'warp-gate 2 'twilight-council 1 'robotics-facility 0 'forge 0 'worker 38)
                    #:units (hasheq 'probe 38 'stalker 6 'zealot 0 'immortal 2 'observer 1) ; 0 live Zealots + 6 Stalkers!
                    #:researched-upgrades '(warp-gate-research)
                    #:owm owm-w71-pvt-bt)))
  (check-true (and (orders-have-sym? (macro-step-output-orders out-w71-chg) 'charge)
                   (not (orders-have-sym? (macro-step-output-orders out-w71-chg) 'blink))
                   (>= (hash-ref (macro-step-output-comp-mix out-w71-chg) 'zealot 0.0) 0.22))
              (format "w71-p0-3a1: PvT Bio/Tank starts Charge strictly before Blink even at 0 live Zealots & pins zealot>=0.22 (ords=~a mix=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w71-chg))
                      (macro-step-output-comp-mix out-w71-chg)))

  ;; (3A-2) `< 6` live Zealot Step-6 exemption: at 160M/180G with 2 live Zealots, open WarpGates & open Robo (Immortal=275M),
  ;;        Protoss warps in Zealot frontline instead of freezing all minerals on sav=immortal (#5190807, #5191548)!
  (define st-w71-zex (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w71-zex #t)
  (define out-w71-zex
    (step-macro-engine!
     st-w71-zex
     (mk-step-input #:frame 9200 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 160 #:gas 180 #:supply-used 86 #:supply-cap 116
                    #:mineral-harvesters 34 #:gas-harvesters 10
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'gateway 5 'warp-gate 5 'cybernetics-core 1
                                          'twilight-council 1 'robotics-facility 1 'forge 1 'assimilator 4)
                    #:total-bldgs (hasheq 'nexus 3 'pylon 10 'gateway 5 'warp-gate 5 'cybernetics-core 1
                                          'twilight-council 1 'robotics-facility 1 'robotics-bay 1 'forge 1 'assimilator 4)
                    #:open-slots (hasheq 'townhall-any 0 'warp-gate 3 'twilight-council 0 'robotics-facility 1
                                         'forge 0 'worker 44)
                    #:units (hasheq 'probe 44 'zealot 2 'stalker 8 'immortal 1 'observer 1)
                    #:researched-upgrades '(warp-gate-research charge)
                    #:owm owm-w71-pvt-bt)))
  (check-true (orders-have-sym? (macro-step-output-orders out-w71-zex) 'zealot)
              (format "w71-p0-3a2: < 6 live Zealots (2 Zealots) at 160M/180G warps in Zealot despite open 275M Robo slot (ords=~a resv=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w71-zex))
                      (macro-step-output-reservations out-w71-zex)))

  ;; (3B) TvP Ghost Trigger & Ratio Calibration (#5190962, #5191220, #5191225):
  ;;      - `#f` on 3b midgame 0-HT Chargelot/Stalker (`10` Zealots + `10` Stalkers) -> <= 2 tactical Ghosts
  ;;      - `#f` & `0` Ghosts on 0-HT Tempests + 5 Shield Batteries (`4` Tempests + `8` Stalkers + `5` Batteries)
  ;;      - `#t` on confirmed HT/Archon/TA AND `#t` on >= 10:00 (13600f) 4-base >= 26.0-sup non-Tempest Shield-Ball!
  (define ed-w71-0ht-gnd (hasheq 'zealot 10.0 'stalker 10.0))
  (define ed-w71-0ht-tmp (hasheq 'tempest 4.0 'stalker 8.0 'shield-battery 5.0))
  (define ed-w71-ht-gnd  (hasheq 'high-templar 1.0 'stalker 8.0 'zealot 6.0))
  (define ed-w71-4b-ball (hasheq 'stalker 8.0 'immortal 4.0)) ; 32.0 >= 26.0 supply!
  (define inp-w71-tvp-3b
    (mk-step-input #:frame 11200 #:race 'Terran #:enemy-race 'Protoss
                   #:minerals 420 #:gas 260 #:supply-used 116 #:supply-cap 154
                   #:mineral-harvesters 40 #:gas-harvesters 14
                   #:ready-bldgs (hasheq 'orbital-command 3 'supply-depot 14 'barracks 6 'barracks-reactor 4
                                         'barracks-techlab 2 'ghost-academy 1 'factory 1 'factory-techlab 1
                                         'starport 2 'starport-reactor 2 'engineering-bay 2 'armory 1 'refinery 5)
                   #:open-slots (hasheq 'townhall-any 0 'barracks-reactor 4 'barracks-techlab 2
                                        'factory-techlab 0 'starport-reactor 4 'engineering-bay 0 'armory 0 'worker 54)
                   #:units (hasheq 'scv 54 'marine 20 'marauder 8 'medivac 4 'viking-fighter 2 'ghost 0)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells terran-infantry-weapons-1 terran-infantry-armor-1)
                   #:owm (mk-owm-summary #:frame 11200 #:enemy-race 'Protoss #:confirmed-bases 3 #:req-aa? #t
                                         #:believed-army-sup 42 #:believed-army-val 3600
                                         #:known-units (hasheq 'tempest 4 'stalker 8)
                                         #:known-bldgs (hasheq 'nexus 3 'stargate 2 'fleet-beacon 1 'shield-battery 5))))
  (define inp-w71-tvp-4b
    (struct-copy macro-step-input inp-w71-tvp-3b
                 [frame 13600]
                 [ready-bldg-counts (hasheq 'orbital-command 4 'barracks 7 'barracks-reactor 4 'barracks-techlab 3)]
                 [owm (mk-owm-summary #:frame 13600 #:enemy-race 'Protoss #:confirmed-bases 4
                                      #:known-units (hasheq 'stalker 8 'immortal 4))]))
  (check-false (tvp-ghost-emp-trigger? inp-w71-tvp-3b ed-w71-0ht-gnd 3)
               "w71-p0-3b1: Midgame 3b 0-HT Chargelot/Stalker does NOT fire heavy 8.0-sup tvp-ghost-emp-trigger?")
  (check-false (tvp-ghost-emp-trigger? inp-w71-tvp-3b ed-w71-0ht-tmp 3)
               "w71-p0-3b2: 0-HT Tempests + 5 Shield Batteries does NOT fire tvp-ghost-emp-trigger?")
  (check-true (and (tvp-ghost-emp-trigger? inp-w71-tvp-3b ed-w71-ht-gnd 3)
                   (tvp-ghost-emp-trigger? inp-w71-tvp-4b ed-w71-4b-ball 4))
              "w71-p0-3b3: Confirmed HighTemplar OR >=10:00 4-base >=26-sup non-Tempest Shield-Ball fires tvp-ghost-emp-trigger?")
  (define st-w71-tmp0g (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w71-tmp0g #t)
  (define out-w71-tmp0g (step-macro-engine! st-w71-tmp0g inp-w71-tvp-3b))
  (check-true (and (not (orders-have-sym? (macro-step-output-orders out-w71-tmp0g) 'ghost))
                   (not (reservations-have-sym? (macro-step-output-reservations out-w71-tmp0g) 'ghost)))
              "w71-p0-3b4: Against 0-HT Tempests + 5 Batteries, Terran trains 0 Ghosts and reserves 0 Ghosts (#5191220, #5191225)")

  ;; (3C) Sole `Spire -> GreaterSpire` Anti-Lockout Guard (#5191222):
  ;;      With 1 ready Spire, < 6 Corruptors (2 Corruptors), and enemy Tempests/Carriers/BCs/Colossi active,
  ;;      Zerg NEVER morphs or reserves `greater-spire` (even at 600M/500G!); unlocks cleanly at >= 6 Corruptors!
  (define (run-sole-spire-step corr-cnt)
    (define st-sp (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st-sp #t)
    (step-macro-engine!
     st-sp
     (mk-step-input #:frame 14500 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 850 #:gas 500 #:supply-used 132 #:supply-cap 186 #:larva-count 4
                    #:mineral-harvesters 48 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'hatchery 4 'hive 1 'spawning-pool 1 'baneling-nest 1 'roach-warren 1 'hydralisk-den 1 'lurker-den 1
                                          'infestation-pit 1 'spire 1 'evolution-chamber 2 'extractor 8 'spore-crawler 8)
                    #:open-slots (hasheq 'townhall-any 0 'larva 4 'spire 1 'spawning-pool 0 'baneling-nest 0 'lurker-den 0
                                         'evolution-chamber 0 'hydralisk-den 0 'roach-warren 0 'worker 66)
                    #:units (hasheq 'drone 66 'queen 5 'overseer 2 'hydralisk 14 'zergling 20 'corruptor corr-cnt 'overlord 20)
                    #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments
                                            zerg-missile-weapons-1 zerg-missile-weapons-2
                                            zerg-ground-armor-1 zerg-ground-armor-2)
                    #:owm (mk-owm-summary #:frame 14500 #:enemy-race 'Protoss #:confirmed-bases 4 #:req-aa? #t
                                          #:believed-army-sup 68 #:believed-army-val 5200
                                          #:known-units (hasheq 'tempest 6 'stalker 12 'zealot 8)
                                          #:known-bldgs (hasheq 'nexus 4 'stargate 2 'fleet-beacon 1 'photon-cannon 6)))))
  (define out-sp-2corr (run-sole-spire-step 2))
  (define out-sp-6corr (run-sole-spire-step 6))
  (check-true (and (not (orders-have-sym? (macro-step-output-orders out-sp-2corr) 'greater-spire))
                   (not (reservations-have-sym? (macro-step-output-reservations out-sp-2corr) 'greater-spire))
                   (orders-have-sym? (macro-step-output-orders out-sp-2corr) 'corruptor)
                   (or (orders-have-sym? (macro-step-output-orders out-sp-6corr) 'greater-spire)
                       (reservations-have-sym? (macro-step-output-reservations out-sp-6corr) 'greater-spire)))
              (format "w71-p0-3c: Sole Spire with 2 Corruptors vs 6 Tempests blocks GreaterSpire & morphs Corruptors, then unlocks at 6 Corruptors (ords2=~a ords6=~a resv6=~a)"
                      (map macro-order-sym (macro-step-output-orders out-sp-2corr))
                      (map macro-order-sym (macro-step-output-orders out-sp-6corr))
                      (macro-step-output-reservations out-sp-6corr)))

  ;; (3D) Cumulative `produced-oracles <= 2` Cap (#5191537 [9], #5190963 [6], #5191547 [6], #5192150 [5]):
  ;;      Once 2 Oracles have been produced into an enemy with AA, Oracle score drops to 0.0 and 0 Oracles are trained/reserved!
  (define ed-w71-orc-aa (hasheq 'marine 10.0 'marauder 4.0))
  (define inp-w71-orc-base
    (mk-step-input #:frame 8960 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 900 #:gas 500 #:supply-used 84 #:supply-cap 124
                   #:mineral-harvesters 36 #:gas-harvesters 12
                   #:ready-bldgs (hasheq 'nexus 3 'pylon 10 'gateway 6 'warp-gate 6 'cybernetics-core 1
                                         'stargate 2 'twilight-council 1 'forge 1 'assimilator 4)
                   #:open-slots (hasheq 'townhall-any 0 'warp-gate 3 'stargate 2 'twilight-council 0 'forge 0 'worker 48)
                   #:units (hasheq 'probe 48 'zealot 6 'stalker 8 'oracle 0)
                   #:produced-units (hasheq 'oracle 2) ; 2 Oracles already built & lost!
                   #:researched-upgrades '(warp-gate-research charge)
                   #:owm (mk-owm-summary #:frame 8960 #:enemy-race 'Terran #:confirmed-bases 2
                                         #:believed-army-sup 26 #:believed-army-val 1700
                                         #:known-units (hasheq 'marine 10 'marauder 4))))
  (define inp-w71-orc-first
    (struct-copy macro-step-input inp-w71-orc-base [produced-unit-counts (hasheq 'oracle 0)]))
  (define sc-orc-prod2 (score-candidate-combat-units inp-w71-orc-base ed-w71-orc-aa))
  (define sc-orc-prod0 (score-candidate-combat-units inp-w71-orc-first ed-w71-orc-aa))
  (define st-w71-orc2 (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w71-orc2 #t)
  (define out-w71-orc2 (step-macro-engine! st-w71-orc2 inp-w71-orc-base))
  (check-true (and (= (hash-ref sc-orc-prod2 'oracle 0.0) 0.0)
                   (> (hash-ref sc-orc-prod0 'oracle 0.0) 0.0)
                   (not (orders-have-sym? (macro-step-output-orders out-w71-orc2) 'oracle))
                   (not (reservations-have-sym? (macro-step-output-reservations out-w71-orc2) 'oracle)))
              (format "w71-p0-3d: produced-oracles=2 hard-caps Oracle score=0.0 & 0 orders/resv even at 900M/500G with 2 open Stargates (sc0=~a ords2=~a)"
                      (hash-ref sc-orc-prod0 'oracle 0.0)
                      (map macro-order-sym (macro-step-output-orders out-w71-orc2)))))

;; =============================================================================
;; Wave 72 Lane 2 Regression Tests (W72-P0-2.3, P0-4.3, P1-5.2 & Pro Corpus Mix)
;; =============================================================================
;; Exercise real production orders, including the transition from a small
;; Roach group to a force that can afford supporting Ravagers.
(let ()
  (define (zvp-orders n m sentries [gas 450] [immortals 0])
    (define state (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! state #t)
    (step-macro-engine!
     state
     (mk-step-input #:frame 7400 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 750 #:gas gas #:supply-used (+ 48 (* 2 n) (* 3 m))
                    #:supply-cap 100 #:larva-count 5
                    #:mineral-harvesters 32 #:gas-harvesters 8
                    #:ready-bldgs (hasheq 'hatchery 3 'spawning-pool 1 'roach-warren 1 'extractor 3)
                    #:open-slots (hasheq 'larva 5 'roach n 'worker 40)
                    #:units (hasheq 'drone 40 'queen 4 'roach n 'ravager m 'overlord 11)
                    #:researched-upgrades '(metabolic-boost)
                    #:owm (mk-owm-summary #:frame 7400 #:enemy-race 'Protoss #:confirmed-bases 2
                                          #:believed-army-sup 30 #:believed-army-val 2200
                                          #:known-units (hasheq 'sentry sentries 'stalker 8 'immortal immortals 'zealot 4)))))
  (define (morph-count n m sentries [immortals 0])
    (for/sum ([o (in-list (macro-step-output-orders (zvp-orders n m sentries 450 immortals)))]
              #:when (eq? (macro-order-sym o) 'ravager))
      (macro-order-count o)))
  (check-equal? (morph-count 1 0 0) 0 "Keep the last Roach against basic Gateway units")
  (check-equal? (morph-count 2 1 0) 0 "Repeated orders must preserve the Roach screen")
  (check-equal? (morph-count 3 0 0) 1 "Three Roaches can spare one for Bile")
  (check-equal? (morph-count 2 0 3) 1 "Break Force Fields while retaining a Roach")
  (check-equal? (morph-count 2 0 0 2) 1 "Allow non-armored support against Immortals")
  (check-false (reservations-have-sym? (macro-step-output-reservations (zvp-orders 1 0 0 45))
                                      'ravager)
               "A prohibited morph must not reserve gas"))

(let ()
  ;; 1. (w72-p0-2a) Stop Zerg Roach -> Ravager Vespene Starvation (<= 3 & <= 18% unit gas on Lair/Hive tech,
  ;;    frontline Roach EHP preserved in ZvZ, 0 sav=ravager mineral locks, and lift to 5..6 ONLY vs Sentry FF /
  ;;    Bunker-Cannon wall / pre-Hive >= 3 sieged Tanks with 0 Vipers/Lurkers).
  (check-equal? (zerg-ravager-target-cap
                 'Protoss (hasheq 'lair 1 'hydralisk-den 1) '()
                 #f 8 3 3 1500 0 0 0.0 0.0 0.0)
                3
                "w72-p0-2a1: Lair/HydraDen caps active Ravagers at <= 3 when unlifted")
  (check-equal? (zerg-ravager-target-cap
                 'Protoss (hasheq 'lair 1 'hydralisk-den 1) '()
                 #f 8 2 4 1000 0 0 0.0 0.0 0.0)
                0
                "w72-p0-2a2: Cumulative <= 18% unit gas cap blocks endless Ravager re-morphing after 2 dead Ravagers on 1000G unit gas")
  (check-true (and (= (zerg-ravager-target-cap
                       'Protoss (hasheq 'lair 1 'hydralisk-den 1) '()
                       #f 8 3 3 1500 0 0 2.0 0.0 0.0)
                      5)
                   (= (zerg-ravager-target-cap
                       'Terran (hasheq 'lair 1 'hydralisk-den 1) '()
                       #f 8 3 3 1500 0 0 0.0 2.0 0.0)
                      5)
                   (= (zerg-ravager-target-cap
                       'Terran (hasheq 'lair 1 'hydralisk-den 1) '()
                       #f 8 3 3 1500 0 0 0.0 0.0 5.0)
                      6)
                   (= (zerg-ravager-target-cap
                       'Terran (hasheq 'hive 1 'hydralisk-den 1) '()
                       #t 8 3 3 1500 0 0 0.0 0.0 5.0)
                      3)
                   (= (zerg-ravager-target-cap
                       'Terran (hasheq 'lair 1 'lurker-den 1) '()
                       #f 8 3 3 1500 0 2 0.0 0.0 5.0)
                      3))
              "w72-p0-2a3: Ravager cap lifts to 5..6 ONLY vs >= 2 Sentries, >= 2 Bunker/Cannon walls, or pre-Hive >= 3 sieged Tanks w/ 0 Vipers/Lurkers")

  ;; Pre-Lair ZvZ 30-54 supply keeps Roach EHP intact (<= 6% Ravager mix, <= 2 Ravagers)
  (define inp-w72-zvz
    (mk-step-input #:frame 6000 #:race 'Zerg #:enemy-race 'Zerg
                   #:minerals 420 #:gas 220 #:supply-used 48 #:supply-cap 66 #:larva-count 5
                   #:mineral-harvesters 24 #:gas-harvesters 4
                   #:ready-bldgs (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 2)
                   #:open-slots (hasheq 'larva 5 'roach 6 'worker 28)
                   #:units (hasheq 'drone 28 'queen 2 'roach 6 'ravager 2 'overlord 7)
                   #:researched-upgrades '(metabolic-boost)
                   #:owm (mk-owm-summary #:frame 6000 #:enemy-race 'Zerg #:confirmed-bases 2
                                         #:believed-army-sup 26 #:believed-army-val 1300
                                         #:known-units (hasheq 'roach 13))))
  (define st-w72-zvz (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w72-zvz #t)
  (define out-w72-zvz (step-macro-engine! st-w72-zvz inp-w72-zvz))
  (check-true (and (<= (hash-ref (macro-step-output-comp-mix out-w72-zvz) 'ravager 0.0) 0.060001)
                   (>= (hash-ref (macro-step-output-comp-mix out-w72-zvz) 'roach 0.0) 0.40)
                   (not (orders-have-sym? (macro-step-output-orders out-w72-zvz) 'ravager)))
              (format "w72-p0-2a4: ZvZ 30-54 sup preserves frontline Roach EHP and morphs 0 Ravagers past 2 (mix=~a ords=~a)"
                      (macro-step-output-comp-mix out-w72-zvz)
                      (map macro-order-sym (macro-step-output-orders out-w72-zvz))))

  ;; Lair + HydraDen with 3 live Ravagers at 620M / 45G: 0 Ravagers morphed & 0 sav=ravager mineral lock!
  (define st-w72-ravcap (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w72-ravcap #t)
  (define out-w72-ravcap
    (step-macro-engine!
     st-w72-ravcap
     (mk-step-input #:frame 10000 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 620 #:gas 45 #:supply-used 98 #:supply-cap 134 #:larva-count 6
                    #:mineral-harvesters 44 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'evolution-chamber 2 'extractor 4)
                    #:open-slots (hasheq 'larva 6 'roach 8 'worker 56)
                    #:units (hasheq 'drone 56 'queen 4 'roach 8 'ravager 3 'hydralisk 6 'overlord 15)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines)
                    #:owm (mk-owm-summary #:frame 10000 #:enemy-race 'Protoss #:confirmed-bases 3
                                          #:believed-army-sup 42 #:believed-army-val 2800
                                          #:known-units (hasheq 'zealot 8 'stalker 8 'immortal 2)))))
  (check-true (and (not (orders-have-sym? (macro-step-output-orders out-w72-ravcap) 'ravager))
                   (not (reservations-have-sym? (macro-step-output-reservations out-w72-ravcap) 'ravager)))
              "w72-p0-2a5: Lair+HydraDen with 3 Ravagers morphs 0 extra Ravagers and never locks sav=ravager at 620M/45G")

  ;; Siege-break lift: facing 3 Sentries + 6 Stalkers with 3 Ravagers and 5 Roaches morphs Ravager #4..#5!
  (define st-w72-ravlift (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w72-ravlift #t)
  (define out-w72-ravlift
    (step-macro-engine!
     st-w72-ravlift
     (mk-step-input #:frame 9500 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 750 #:gas 450 #:supply-used 92 #:supply-cap 130 #:larva-count 4
                    #:mineral-harvesters 40 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 3 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'extractor 4)
                    #:open-slots (hasheq 'larva 4 'roach 5 'worker 52)
                    #:units (hasheq 'drone 52 'queen 4 'roach 5 'ravager 3 'hydralisk 4 'overseer 1 'overlord 14)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines muscular-augments)
                    #:owm (mk-owm-summary #:frame 9500 #:enemy-race 'Protoss #:confirmed-bases 2
                                          #:believed-army-sup 30 #:believed-army-val 2200
                                          #:known-units (hasheq 'sentry 3 'stalker 6 'zealot 4)
                                          #:known-bldgs (hasheq 'photon-cannon 2)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-w72-ravlift) 'ravager)
              "w72-p0-2a6: Facing active Sentries + Cannon wall lifts Ravager cap past 3 and morphs Corrosive Bile Ravagers")

  ;; 2. (w72-p0-4a) Restore Dead infestor-neural Research vs Tempest / SiegeTank / Archon / Ultralisk / BroodLord
  (for ([hv-sym (in-list '(tempest siege-tank-sieged archon ultralisk brood-lord))])
    (define st-np-w72 (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st-np-w72 #t)
    (define er-np (case hv-sym [(tempest archon) 'Protoss] [(siege-tank-sieged) 'Terran] [else 'Zerg]))
    (define out-np-w72
      (step-macro-engine!
       st-np-w72
       (mk-step-input #:frame 14500 #:race 'Zerg #:enemy-race er-np
                      #:minerals 650 #:gas 450 #:supply-used 132 #:supply-cap 172 #:larva-count 4
                      #:mineral-harvesters 48 #:gas-harvesters 16
                      #:ready-bldgs (hasheq 'hive 1 'hatchery 3 'spawning-pool 1 'roach-warren 1
                                            'hydralisk-den 1 'infestation-pit 1 'spire 1 'extractor 8)
                      #:open-slots (hasheq 'larva 4 'infestation-pit 1 'worker 64)
                      #:units (hasheq 'drone 64 'queen 5 'infestor 1 'hydralisk 14 'corruptor 6 'overlord 18)
                      #:researched-upgrades '(metabolic-boost grooved-spines muscular-augments)
                      #:owm (mk-owm-summary #:frame 14500 #:enemy-race er-np #:confirmed-bases 3
                                            #:believed-army-sup 48 #:believed-army-val 3600
                                            #:known-units (hasheq hv-sym 3)))))
    (check-true (or (orders-have-sym? (macro-step-output-orders out-np-w72) 'neural-parasite)
                    (reservations-have-sym? (macro-step-output-reservations out-np-w72) 'neural-parasite))
                (format "w72-p0-4a: Ready InfestationPit + Infestor vs 3x ~a researches neural-parasite (ords=~a resv=~a)"
                        hv-sym
                        (map macro-order-sym (macro-step-output-orders out-np-w72))
                        (macro-step-output-reservations out-np-w72))))

  ;; 3. (w72-p0-4b) Guarantee >= 1..2 Protoss Sentry vs >= 12 Ranged Bio/Hydra Supply
  (define st-w72-sen (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w72-sen #t)
  (define out-w72-sen
    (step-macro-engine!
     st-w72-sen
     (mk-step-input #:frame 8200 #:race 'Protoss #:enemy-race 'Terran
                    #:minerals 420 #:gas 260 #:supply-used 74 #:supply-cap 110
                    #:mineral-harvesters 30 #:gas-harvesters 10
                    #:ready-bldgs (hasheq 'nexus 3 'pylon 8 'gateway 5 'warp-gate 5 'cybernetics-core 1
                                          'forge 1 'robotics-facility 1 'robotics-bay 1 'twilight-council 1 'assimilator 4)
                    #:open-slots (hasheq 'warp-gate 4 'forge 0 'robotics-facility 0 'robotics-bay 0 'twilight-council 0 'worker 40)
                    #:units (hasheq 'probe 40 'zealot 5 'stalker 6 'immortal 1 'sentry 0)
                    #:researched-upgrades '(warp-gate-research charge)
                    #:owm (mk-owm-summary #:frame 8200 #:enemy-race 'Terran #:confirmed-bases 2
                                          #:believed-army-sup 20 #:believed-army-val 1300
                                          #:known-units (hasheq 'marine 12 'marauder 3)))))
  (check-true (and (> (hash-ref (macro-step-output-comp-mix out-w72-sen) 'sentry 0.0) 0.02)
                   (orders-have-sym? (macro-step-output-orders out-w72-sen) 'sentry))
              (format "w72-p0-4b: Protoss vs 18 supply ranged Bio with 0 Sentries pins Sentry in mix & warps >= 1 Guardian Shield Sentry (mix=~a ords=~a)"
                      (macro-step-output-comp-mix out-w72-sen)
                      (map macro-order-sym (macro-step-output-orders out-w72-sen))))

  ;; 4. (w72-p1-5a) ZvP / ZvT Dropperlord (`overlord-transport`) & `nydus-network` Bypass Unlocks
  (check-equal? (count-equivalent-units (hasheq 'overlord 16) 'overlord-transport) 0
                "w72-p1-5a1: Regular Overlords never count as morphed Dropperlords")
  (define st-w72-drop (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w72-drop #t)
  (define out-w72-drop
    (step-macro-engine!
     st-w72-drop
     (mk-step-input #:frame 8500 #:race 'Zerg #:enemy-race 'Protoss
                    #:minerals 520 #:gas 260 #:supply-used 76 #:supply-cap 112 #:larva-count 2
                    #:mineral-harvesters 34 #:gas-harvesters 10
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'roach-warren 1 'extractor 4)
                    #:open-slots (hasheq 'larva 2 'overlord 6 'townhall-any 2 'worker 44)
                    #:units (hasheq 'drone 44 'queen 3 'roach 8 'zergling 12 'overlord 12)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution)
                    #:owm (mk-owm-summary #:frame 8500 #:enemy-race 'Protoss #:confirmed-bases 2
                                          #:believed-army-sup 24 #:believed-army-val 1600
                                          #:known-units (hasheq 'stalker 6 'adept 4)
                                          #:known-bldgs (hasheq 'nexus 2 'gateway 3 'photon-cannon 1)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-w72-drop) 'overlord-transport)
              (format "w72-p1-5a2: Lair 6:20 ZvP vs 2-base walled Protoss with healthy gas morphs overlord-transport Dropperlord (ords=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w72-drop))))

  (define st-w72-nyd (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w72-nyd #t)
  (define out-w72-nyd
    (step-macro-engine!
     st-w72-nyd
     (mk-step-input #:frame 10800 #:race 'Zerg #:enemy-race 'Terran
                    #:minerals 650 #:gas 420 #:supply-used 118 #:supply-cap 156 #:larva-count 2
                    #:mineral-harvesters 44 #:gas-harvesters 12
                    #:ready-bldgs (hasheq 'lair 1 'hatchery 2 'spawning-pool 1 'roach-warren 1
                                          'hydralisk-den 1 'lurker-den 1 'extractor 5)
                    #:open-slots (hasheq 'larva 2 'worker 56 'townhall-any 2)
                    #:units (hasheq 'drone 56 'queen 4 'roach 8 'hydralisk 10 'lurker 3 'overlord 16)
                    #:researched-upgrades '(metabolic-boost glial-reconstitution grooved-spines muscular-augments)
                    #:owm (mk-owm-summary #:frame 10800 #:enemy-race 'Terran #:confirmed-bases 3
                                          #:believed-army-sup 46 #:believed-army-val 3400
                                          #:known-units (hasheq 'siege-tank-sieged 6 'marine 16)
                                          #:known-bldgs (hasheq 'orbital-command 2 'planetary-fortress 1 'bunker 2)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-w72-nyd) 'nydus-network)
              (format "w72-p1-5a3: 3-base Lair ZvT vs >= 5 entrenched Siege Tanks builds nydus-network backdoor (ords=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w72-nyd))))

  ;; 5. (w72-pro-muta) Midgame ZvT / ZvZ 6..9 Mutalisk Pack & Heavy-AA Splash Cutoff
  (define rdy-w72-sp (hasheq 'lair 1 'hatchery 3 'spawning-pool 1 'baneling-nest 1 'spire 1 'extractor 5))
  (define inp-w72-muta-zvt
    (mk-step-input #:frame 9400 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 750 #:gas 500 #:supply-used 94 #:supply-cap 130 #:larva-count 5
                   #:mineral-harvesters 42 #:gas-harvesters 14
                   #:ready-bldgs rdy-w72-sp
                   #:open-slots (hasheq 'larva 5 'worker 56)
                   #:units (hasheq 'drone 56 'queen 4 'zergling 28 'baneling 8 'mutalisk 2 'overlord 15)
                   #:researched-upgrades '(metabolic-boost centrifical-hooks)
                   #:owm (mk-owm-summary #:frame 9400 #:enemy-race 'Terran #:confirmed-bases 3
                                         #:believed-army-sup 34 #:believed-army-val 2100
                                         #:known-units (hasheq 'marine 14 'siege-tank 2 'medivac 2 'thor 1))))
  (define st-w72-muta (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w72-muta #t)
  (define out-w72-muta (step-macro-engine! st-w72-muta inp-w72-muta-zvt))
  (check-true (and (>= (hash-ref (macro-step-output-comp-mix out-w72-muta) 'mutalisk 0.0) 0.18)
                   (orders-have-sym? (macro-step-output-orders out-w72-muta) 'mutalisk))
              (format "w72-pro-muta1: Midgame ZvT Lair+Spire (<= 85 army sup, <= 1 Thor) unlocks 6..9 Mutalisk pack (mix=~a ords=~a)"
                      (macro-step-output-comp-mix out-w72-muta)
                      (map macro-order-sym (macro-step-output-orders out-w72-muta))))
  (check-equal? (zerg-midgame-muta-pack-target
                 'Zerg 'Terran rdy-w72-sp rdy-w72-sp 40.0 2 2
                 2.0 0.0 0.0 0.0 0.0 0.0 0.0 14.0 0.0 0.0 0.0)
                0
                "w72-pro-muta2: >= 2 Thors shuts off midgame Mutalisk pack target")
  (check-equal? (zerg-midgame-muta-pack-target
                 'Zerg 'Terran rdy-w72-sp rdy-w72-sp 40.0 2 2
                 0.0 0.0 0.0 4.0 0.0 0.0 0.0 14.0 0.0 0.0 0.0)
                0
                "w72-pro-muta3: >= 4 Widow Mines shuts off midgame Mutalisk pack target")

  ;; 6. (w72-pro-zvt-late) Late ZvT 100+ Army Supply Ultralisk (15..25%) + Zergling & Lurker Taper
  (define rdy-w72-zvt-hive
    (hasheq 'hive 1 'hatchery 4 'spawning-pool 1 'baneling-nest 1 'hydralisk-den 1 'lurker-den 1
            'infestation-pit 1 'ultralisk-cavern 1 'evolution-chamber 2 'extractor 8))
  (define ed-w72-zvt-late (hasheq 'marine 30.0 'marauder 10.0 'siege-tank-sieged 4.0 'liberator 3.0 'medivac 5.0))
  (define inp-w72-zvt-late
    (mk-step-input #:frame 18500 #:race 'Zerg #:enemy-race 'Terran
                   #:minerals 900 #:gas 600 #:supply-used 182 #:supply-cap 200 #:larva-count 10
                   #:mineral-harvesters 50 #:gas-harvesters 20
                   #:ready-bldgs rdy-w72-zvt-hive
                   #:units (hasheq 'drone 70 'queen 6 'zergling 36 'baneling 14 'hydralisk 12 'lurker 5 'viper 2 'ultralisk 2)
                   #:researched-upgrades '(metabolic-boost centrifical-hooks zergling-attackspeed chitinous-plating
                                           anabolic-synthesis grooved-spines seismic-spines)))
  (define sc-w72-zvt-late (score-candidate-combat-units inp-w72-zvt-late ed-w72-zvt-late #:m-rate-sec 38.0 #:g-rate-sec 14.0))
  (define mix-w72-zvt-late
    (compute-target-comp-mix 'Zerg sc-w72-zvt-late ed-w72-zvt-late (hasheq)
                             #:ready-bldgs rdy-w72-zvt-hive #:ally-army-sup 108.0
                             #:tot-bldgs rdy-w72-zvt-hive
                             #:units (macro-step-input-unit-counts inp-w72-zvt-late)
                             #:researched-upgrades (macro-step-input-researched-upgrades inp-w72-zvt-late)))
  (check-true (and (>= (hash-ref mix-w72-zvt-late 'ultralisk 0.0) 0.15)
                   (>= (hash-ref mix-w72-zvt-late 'zergling 0.0) 0.10)
                   (<= (hash-ref mix-w72-zvt-late 'lurker 0.0) 0.05))
              (format "w72-pro-zvt-late: 108-army-sup Hive ZvT lifts Ultralisk >= 15% + Zergling >= 10% and tapers Lurker <= 5% vs >= 5 Tanks/Libs (mix=~a)"
                      mix-w72-zvt-late))

  ;; 7. (w72-pro-tvz-pvz) TvZ Widow Mine (7..10% vs LBM) + 100+ Liberator (10..14% vs Ultra/Lurker) & Late PvZ Mothership
  (define rdy-w72-tvz
    (hasheq 'orbital-command 4 'barracks 6 'barracks-techlab 2 'barracks-reactor 4
            'factory 2 'factory-techlab 1 'factory-reactor 1
            'starport 2 'starport-reactor 2 'armory 1 'engineering-bay 2 'refinery 6))
  (define ed-w72-tvz-lbm (hasheq 'zergling 32.0 'baneling 14.0 'mutalisk 6.0))
  (define inp-w72-tvz-lbm
    (mk-step-input #:frame 10200 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 500 #:gas 250 #:supply-used 116 #:supply-cap 150
                   #:mineral-harvesters 46 #:gas-harvesters 14
                   #:ready-bldgs rdy-w72-tvz
                   #:units (hasheq 'scv 60 'marine 30 'marauder 6 'medivac 4 'widow-mine 1 'siege-tank 2)
                   #:researched-upgrades '(stimpack combat-shield drilling-claws)))
  (define sc-w72-tvz-lbm (score-candidate-combat-units inp-w72-tvz-lbm ed-w72-tvz-lbm))
  (define mix-w72-tvz-lbm
    (compute-target-comp-mix 'Terran sc-w72-tvz-lbm ed-w72-tvz-lbm (hasheq)
                             #:ready-bldgs rdy-w72-tvz #:ally-army-sup 56.0))
  (check-true (and (>= (hash-ref mix-w72-tvz-lbm 'widow-mine 0.0) 0.07)
                   (<= (hash-ref mix-w72-tvz-lbm 'widow-mine 0.0) 0.15))
              (format "w72-pro-tvz1: TvZ vs Ling-Bane-Muta lifts Widow Mine share into 7..15% band (mix=~a)"
                      mix-w72-tvz-lbm))

  (define ed-w72-tvz-ul (hasheq 'ultralisk 4.0 'lurker-burrowed 4.0 'zergling 24.0 'hydralisk 8.0))
  (define inp-w72-tvz-ul
    (mk-step-input #:frame 18000 #:race 'Terran #:enemy-race 'Zerg
                   #:minerals 800 #:gas 500 #:supply-used 174 #:supply-cap 200
                   #:mineral-harvesters 50 #:gas-harvesters 18
                   #:ready-bldgs rdy-w72-tvz
                   #:units (hasheq 'scv 68 'marine 38 'marauder 14 'medivac 7 'siege-tank 5 'liberator 1 'ghost 3)
                   #:researched-upgrades '(stimpack combat-shield concussive-shells)))
  (define sc-w72-tvz-ul (score-candidate-combat-units inp-w72-tvz-ul ed-w72-tvz-ul))
  (define mix-w72-tvz-ul
    (compute-target-comp-mix 'Terran sc-w72-tvz-ul ed-w72-tvz-ul (hasheq)
                             #:ready-bldgs rdy-w72-tvz #:ally-army-sup 106.0))
  (check-true (and (>= (hash-ref mix-w72-tvz-ul 'liberator 0.0) 0.10)
                   (<= (hash-ref mix-w72-tvz-ul 'siege-tank 0.0) 0.15))
              (format "w72-pro-tvz2: 106-army-sup TvZ vs Ultra/Lurker lifts Liberator >= 10% and caps Siege Tank <= 15% (mix=~a)"
                      mix-w72-tvz-ul))

  (define st-w72-ms (make-macro-engine-state))
  (set-macro-engine-state-bo-handoff-active?! st-w72-ms #t)
  (define out-w72-ms
    (step-macro-engine!
     st-w72-ms
     (mk-step-input #:frame 17500 #:race 'Protoss #:enemy-race 'Zerg
                    #:minerals 750 #:gas 550 #:supply-used 154 #:supply-cap 186
                    #:mineral-harvesters 54 #:gas-harvesters 18
                    #:ready-bldgs (hasheq 'nexus 4 'pylon 16 'gateway 8 'warp-gate 8 'cybernetics-core 1
                                          'stargate 2 'fleet-beacon 1 'templar-archive 1 'twilight-council 1 'assimilator 7)
                    #:open-slots (hasheq 'townhall-any 2 'stargate 2 'warp-gate 4 'worker 72)
                    #:units (hasheq 'probe 72 'carrier 4 'tempest 3 'archon 3 'zealot 10 'observer 2)
                    #:researched-upgrades '(warp-gate-research charge psi-storm protoss-air-weapons-2)
                    #:owm (mk-owm-summary #:frame 17500 #:enemy-race 'Zerg #:confirmed-bases 4
                                          #:believed-army-sup 70 #:believed-army-val 4800
                                          #:known-units (hasheq 'hydralisk 16 'corruptor 8 'lurker-burrowed 4)))))
  (check-true (orders-have-sym? (macro-step-output-orders out-w72-ms) 'mothership)
              (format "w72-pro-pvz-ms: Late PvZ >= 140 supply with ready Fleet Beacon trains 1 Mothership on Nexus (ords=~a)"
                      (map macro-order-sym (macro-step-output-orders out-w72-ms))))

  ;; 8. (w72-pro-pvt-pvp-ca) PvT & PvP 85+ Army Supply Chargelot + Archon Scaling & Late Bio PvT Immortal Decay
  (define rdy-w72-pvt-late
    (hasheq 'nexus 4 'pylon 16 'gateway 10 'warp-gate 10 'cybernetics-core 1 'robotics-facility 1
            'robotics-bay 1 'twilight-council 1 'templar-archive 1 'forge 2 'assimilator 7))
  (define ed-w72-pvt-bio (hasheq 'marine 28.0 'marauder 10.0 'siege-tank 2.0 'medivac 5.0))
  (define inp-w72-pvt-late
    (mk-step-input #:frame 16500 #:race 'Protoss #:enemy-race 'Terran
                   #:minerals 800 #:gas 450 #:supply-used 166 #:supply-cap 200
                   #:mineral-harvesters 52 #:gas-harvesters 18
                   #:ready-bldgs rdy-w72-pvt-late
                   #:units (hasheq 'probe 70 'zealot 14 'stalker 8 'immortal 4 'colossus 2 'archon 3 'high-templar 3)
                   #:researched-upgrades '(warp-gate-research charge blink psi-storm extended-thermal-lance)))
  (define sc-w72-pvt-late (score-candidate-combat-units inp-w72-pvt-late ed-w72-pvt-bio))
  (define mix-w72-pvt-late
    (compute-target-comp-mix 'Protoss sc-w72-pvt-late ed-w72-pvt-bio (hasheq)
                             #:ready-bldgs rdy-w72-pvt-late #:ally-army-sup 96.0
                             #:researched-upgrades '(warp-gate-research charge blink psi-storm extended-thermal-lance)))
  (check-true (and (>= (hash-ref mix-w72-pvt-late 'zealot 0.0) 0.30)
                   (>= (+ (hash-ref mix-w72-pvt-late 'archon 0.0)
                          (hash-ref mix-w72-pvt-late 'high-templar 0.0))
                       0.14)
                   (<= (hash-ref mix-w72-pvt-late 'immortal 0.0) 0.05))
              (format "w72-pro-pvt-ca: 96-army-sup Bio PvT lifts Chargelot >= 30% + HT/Archon >= 14% and decays Immortal <= 5% (mix=~a)"
                      mix-w72-pvt-late)))

;; Hatchery-first ZvZ after handoff. The safety floor already permits Drones.
(let ()
  (define (response #:wave [wave 20] #:minerals [bank 280] #:gas [gas 100]
                    #:lings [lings 6] #:banes [banes 0] #:bases [bases 2]
                    #:nest [nest 1] #:warren [warren 1] #:cap [cap 62]
                    #:other [other #hasheq()])
    (define roaches (* 3 warren))
    (define input
      (mk-step-input
       #:frame 5200 #:race 'Zerg #:enemy-race 'Zerg
       #:minerals bank #:gas gas #:supply-cap cap #:larva-count 4
       #:supply-used (+ 34 (quotient (+ lings banes) 2) (* 2 roaches))
       #:mineral-harvesters 25 #:gas-harvesters 3
       #:ready-bldgs (hasheq 'hatchery bases 'spawning-pool 1 'extractor 1
                             'roach-warren warren 'baneling-nest nest)
       #:open-slots (hasheq 'larva 4 'zergling lings 'worker 28)
       #:units (hasheq 'drone 28 'baneling banes 'zergling lings
                       'queen 3 'overlord 6 'roach roaches)
       #:researched-upgrades '(metabolic-boost)
       #:owm (mk-owm-summary #:frame 5200 #:enemy-race 'Zerg #:confirmed-bases 2
                              #:believed-army-sup (quotient wave 2)
                              #:believed-army-val (* wave 25) #:imminent-sup 0
                              #:known-units (hash-set other 'zergling wave))))
    (define st (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st #t)
    (macro-step-output-orders (step-macro-engine! st input)))
  (define (orders plan unit)
    (for/sum ([o (in-list plan)] #:when (eq? unit (macro-order-sym o)))
      (macro-order-count o)))
  (define limited (response #:wave 16))
  (check-equal? (orders limited 'baneling) 2)
  (check-equal? (orders limited 'drone) 4)
  (check-equal? (orders limited 'hatchery) 0)
  (define funded (response #:minerals 325 #:warren 0))
  (check-equal? (orders funded 'hatchery) 1)
  (check-equal? (orders funded 'baneling) 2)
  (check-equal? (orders (response #:minerals 150 #:warren 0 #:nest 0) 'baneling-nest) 1)
  (check-equal? (orders (response #:minerals 150 #:warren 0) 'baneling) 2)
  (check-equal? (orders (response #:lings 2) 'baneling) 1)
  (check-equal? (orders (response #:lings 0) 'zergling) 1)
  (check-equal? (orders (response #:lings 0 #:cap 40) 'zergling) 0)
  (check-equal? (orders (response #:banes 1) 'baneling) 1)
  (check-equal? (orders (response #:gas 25) 'baneling) 1)
  (for ([plan (list (response #:wave 15) (response #:gas 24)
                    (response #:banes 2) (response #:bases 1)
                    (response #:other (hasheq 'roach 6))
                    (response #:other (hasheq 'mutalisk 6))
                    (response #:other (hasheq 'ravager 6)))])
    (check-equal? (orders plan 'baneling) 0)
    (check-equal? (orders plan 'hatchery) 1)))

(let ()
  ;; Check only the home-defense request. Normal army composition can
  ;; still call for a Baneling away from home.
  (define (response #:x [x 72.0] #:wave [wave 18] #:display [display 1]
                    #:hallucination? [illusory? #f] #:nest [nest 1] #:lings [lings 20]
                    #:banes [banes 0] #:gas [gas 200] #:bank [bank 350]
                    #:tanks [tanks 0] #:banshees [banshees 0] #:morphing [morphing 0])
    (define fp
      (build-frame-perception
       7200 (for/list ([i (in-range lings)]) (mk-fp-unit (+ i 100) 'zergling 50.0 32.0))
       (list (mk-fp-unit 201 'lair 32.5 32.5)
             (mk-fp-unit 202 'hatchery 56.5 32.5)
             (mk-fp-unit 203 'hatchery 32.5 64.5))
       (append (for/list ([i (in-range wave)])
                 (hash-set* (mk-fp-unit (+ i 900) 'marine x 32.0)
                            'display-type display 'hallucination? illusory?))
               (for/list ([i (in-range banshees)])
                 (hash-set (mk-fp-unit (+ i 800) 'banshee 54.0 32.0) 'flying? #t)))
       '() #:race 'Zerg))
    (define input
      (mk-step-input
       #:frame 7200 #:race 'Zerg #:enemy-race 'Terran
       #:minerals bank #:gas gas #:supply-used 60 #:supply-cap 90 #:larva-count 0
       #:mineral-harvesters 28 #:gas-harvesters 12
       #:ready-bldgs (hasheq 'hatchery 2 'lair 1 'spawning-pool 1 'extractor 4
                             'baneling-nest nest)
       #:open-slots (hasheq 'larva 0 'zergling lings 'worker 40)
       #:units (hasheq 'drone 40 'baneling banes 'baneling-cocoon morphing
                       'zergling lings 'queen 4 'overlord 4)
       #:perception fp
       #:owm (mk-owm-summary #:frame 7200 #:enemy-race 'Terran #:confirmed-bases 3
                              #:believed-army-sup 18 #:believed-army-val 900
                              #:known-units (hasheq 'marine 18 'siege-tank tanks 'banshee banshees))))
    (define st (make-macro-engine-state))
    (set-macro-engine-state-bo-handoff-active?! st #t)
    (for/sum ([o (in-list (macro-step-output-orders (step-macro-engine! st input)))]
              #:when (eq? (macro-order-reason o) 'marine-wave-defense))
      (check-equal? (macro-order-sym o) 'baneling)
      (macro-order-count o)))
  (check-equal? (response) 4)
  (check-equal? (response #:lings 2) 1)
  (check-equal? (response #:banes 3) 1)
  (check-equal? (response #:gas 50) 2)
  (check-equal? (response #:bank 75) 3)
  (check-equal? (response #:x 130.0) 0)
  (check-equal? (response #:hallucination? #t) 0)
  (check-equal? (response #:display 2) 0)
  (check-equal? (response #:wave 7) 0)
  (check-equal? (response #:nest 0) 0)
  (check-equal? (response #:lings 0) 0)
  (check-equal? (response #:banes 4) 0)
  (check-equal? (response #:gas 24) 0)
  (check-equal? (response #:tanks 6) 0)
  (check-equal? (response #:morphing 4) 0)
  (check-equal? (response #:banshees 2) 0))

(printf "counter-comp-solver-test: ~a/~a passed (~a failed)\n"
        *cc-test-passed*
        (+ *cc-test-passed* *cc-test-failed*)
        *cc-test-failed*)
(when (> *cc-test-failed* 0)
  (exit 1))
