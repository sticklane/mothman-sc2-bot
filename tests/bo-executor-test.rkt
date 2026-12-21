#lang racket/base

;; =============================================================================
;; Wave 63 Lane W63-P0-1 Focused Unit Tests (`tests/bo-executor-test.rkt`)
;;
;; Covers all 4 W63-P0-1 fixes:
;;   1. Zerg Pre-Pool Surround Leash (`#5190005`): 19.0t engage / 22.0t retain,
;;      zero `worker-gather` (3666) ping-pong on chasing Drones at 15.5..21.0t,
;;      <= 10.0 HP disengage, > 22.0t exit, and >= 2 miners < 200M Pool guarantee.
;;   2. `pvt-proxy-stargate-voidray` 2:15 Self-Abort Fix (`#5187476/#5187477/#5187702`):
;;      proxy Pylon scheduled ahead of Assimilator #2, +560f (3024 -> 3584f) grace
;;      for warping/active proxy Pylon/Barracks/Gateway with 0 home breach, and
;;      converse bailout past 3584f or on >= 2 invading home enemies.
;;   3. Early `vc` Premature Fallback Guard (`#5190010` 1.30m & `#5190012` 1.23m):
;;      Random reveal across all 9 matchups (`PvZ`/`PvT`/`PvP`/`TvZ`/`TvT`/`TvP`/
;;      `ZvT`/`ZvP`/`ZvZ`), zero-Ling passive early-pool suppression < 1:40, and
;;      empty-main passive proxy suppression < 2:00 on healthy proxy openings.
;;   4. `[SCBOT_STATE]` Stderr Telemetry `cg2=<n> cg9=<n>` dispatch counters.
;; =============================================================================

(require rackunit
         rackunit/text-ui
         (only-in racket/math sqr)
         racket/list
         racket/set
         racket/string
         "../builds/schema.rkt"
         "../builds/registry.rkt"
         (only-in "../builds/evaluator.rkt" bo-step-satisfied?)
         (only-in "../lib/sc2-game-constants.rkt" SC2-SECONDS->FRAMES)
         (only-in "../lib/sc2-placement.rkt" solve-pro-simcity-layout-placement)
         "../lib/perception/frame-perception.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/macro/engine.rkt"
         (only-in "../lib/macro/reaper-defense.rkt" reaper-nexus-held?)
         "../lib/macro/macro-types.rkt"
         "../lib/macro/tech-dag.rkt"
         "../lib/macro/resource-ledger.rkt"
         "../lib/macro/bo-executor.rkt"
         "../lib/tactics/squad-registry.rkt"
         "../lib/tactics/tactics-engine.rkt"
         "../lib/fairplay/fairplay-types.rkt"
         "../lib/fairplay/human-attention-controller.rkt"
         "../lib/bot-runtime.rkt")

(define (mk-fp-unit id sym x y #:hp [hp 45.0] #:max-hp [max-hp 45.0]
                    #:shield [sh 0.0] #:max-shield [max-sh 0.0]
                    #:bp [bp 1.0] #:z [z 12.0])
  (hasheq 'id id 'type sym 'x x 'y y 'z z
          'hp hp 'max-hp max-hp 'shield sh 'max-shield max-sh
          'build-progress bp))

(define (orders-have-sym? ords sym)
  (and (ormap (lambda (o) (eq? (macro-order-sym o) sym)) ords) #t))

(define (mk-bo-step-input #:frame [frame 1800]
                          #:race [race 'Protoss]
                          #:enemy-race [enemy-race 'Terran]
                          #:minerals [mins 200]
                          #:gas [gas 150]
                          #:supply-used [s-used 20]
                          #:supply-cap [s-cap 23]
                          #:pending-supply [p-sup 0]
                          #:larva [larva 0]
                          #:mineral-harvesters [mh 16]
                          #:gas-harvesters [gh 3]
                          #:ready-bldgs [rdy (hasheq)]
                          #:total-bldgs [tot (hasheq)]
                          #:units [units (hasheq)]
                          #:open-slots [oslots (hasheq)]
                          #:perception [fp #f]
                          #:owm [owm #f]
                          #:override-playbook [ovr #f]
                          #:anchors-xy [anchors (hasheq)])
  (macro-step-input
   frame race enemy-race mins gas s-used s-cap p-sup larva mh gh
   rdy tot units #f '() '() oslots (hasheq) (hasheq) (hasheq)
   fp owm ovr anchors))

(define (scout-terran-main gas? rax? [workers 14] [frame 2688])
  (define model (make-opponent-world-model 'Terran))
  (define (obs f scout?)
    (step-opponent-world-model!
     model (hasheq 'frame f 'enemy-race 'Terran 'base-x 32.0 'base-y 32.0
                   'natural-x 53.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
                   'enemy-exp-x 142.0 'enemy-exp-y 150.0
                   'ally-units (if scout? (list (mk-fp-unit 9 'probe 158.0 158.0)) '())
                   'enemy-units (if scout? (for/list ([i (in-range workers)]) (mk-fp-unit (+ 100 i) 'scv 165.0 159.0)) '())
                   'enemy-buildings
                   (if scout?
                       (append (list (mk-fp-unit 200 'command-center 160.0 160.0)
                                     (mk-fp-unit 201 'supply-depot 153.0 157.0))
                               (if gas? (list (mk-fp-unit 202 'refinery 159.0 167.0)) '())
                               (if rax? (list (mk-fp-unit 203 'barracks 156.0 155.0)) '()))
                       '()))))
  (void (obs 1836 #t))
  (obs frame #f))

(define (check-single-natural input sym)
  ;; The recovery build and expansion governor see the same one-base snapshot.
  ;; At most one of them can own the next town hall on this step.
  (for ([bank '(180 399 400 650 800 1800)])
    (define out
      (step-macro-engine! (make-macro-engine-state)
                          (struct-copy macro-step-input input [minerals bank])))
    (define orders
      (filter (lambda (o) (eq? (macro-order-sym o) sym)) (macro-step-output-orders out)))
    (define reserved
      (for/sum ([rv (in-list (macro-step-output-reservations out))]
                #:when (eq? (ledger-request-id (ledger-reservation-req rv)) sym))
        (ledger-request-min-cost (ledger-reservation-req rv))))
    (with-check-info (['structure sym] ['minerals bank])
      (check-equal? reserved (if (< bank 400) 400 0))
      (check-equal? (length orders) (if (< bank 400) 0 1)))))

(define w63-p0-1-tests
  (test-suite
   "W63-P0-1: Zerg Pre-Pool Surround Leash, vc Proxy-Stall & Random-Reveal, and cg2/cg9 Telemetry"

(test-case "Opening builders distinguish a waiting point from the center of a pad"
  (define (needs-walk? structure x moving?)
    (opening-builder-needs-move? structure (hash 'x x 'y 20.0) 60.0 20.0
                                  (lambda (w tx ty radius)
                                    (check-equal? radius (if (eq? structure 'gateway) 1.5 2.5))
                                    moving?)))
  (check-false (needs-walk? 'gateway 58.5 #f))
  (check-true (needs-walk? 'gateway 58.0 #f))
  (check-true (needs-walk? 'hatchery 58.5 #f))
  (for ([structure '(gateway hatchery)])
    (check-false (needs-walk? structure 30.0 #t))))

(test-case "First Depot travel follows funding at short ramps and keeps the builder mining nearby"
  ;; At 14.3 seconds in 5211044 the bank held 70 minerals and the
  ;; first Depot lay 13.6 tiles from the Command Center.
  (define (opening miners)
    (mk-bo-step-input #:frame 320 #:race 'Terran #:enemy-race 'Zerg
                      #:minerals 70 #:gas 0 #:supply-used 14 #:supply-cap 15
                      #:mineral-harvesters miners #:gas-harvesters 0
                      #:ready-bldgs (hasheq 'command-center 1)
                      #:total-bldgs (hasheq 'command-center 1) #:units (hasheq 'scv 13)))
  (define in (opening 13))
  (define (step input) (step-macro-engine! (make-macro-engine-state) input))
  (define out (step in))
  (check-true (opening-supply-walk-due? in out 0.0 0.0 '(13.6 . 0.0)))
  (check-false (opening-supply-walk-due? in out 0.0 0.0 '(4.0 . 0.0)))
  (check-false (opening-supply-walk-due? (opening 6) (step (opening 6)) 0.0 0.0 '(13.6 . 0.0)))
  (check-false (opening-supply-walk-due? in (struct-copy macro-step-output out [reservations '()]) 0.0 0.0 '(13.6 . 0.0)))
  (check-false (opening-supply-walk-due? in (struct-copy macro-step-output out [posture 'defend-worker-rush]) 0.0 0.0 '(13.6 . 0.0))))

(test-case "Hatch-first travel uses the head reservation, remaining miners and map distance"
  (define (opening minerals miners)
    (mk-bo-step-input #:race 'Zerg #:enemy-race 'Zerg #:frame 862 #:minerals minerals #:gas 0
                      #:supply-used 16 #:supply-cap 22 #:mineral-harvesters miners #:gas-harvesters 0
                      #:units (hasheq 'drone 16 'overlord 2) #:larva 2
                      #:ready-bldgs (hasheq 'hatchery 1) #:total-bldgs (hasheq 'hatchery 1)
                      #:open-slots (hasheq 'hatchery 1)))
  (define (step input) (step-macro-engine! (make-macro-engine-state) input))
  (define input (opening 195 16))
  (define out (step input))
  (define (due? in [result (step in)] [distance 26.0])
    (opening-hatchery-walk-due? in result distance))
  (check-true (due? input))
  (check-false (due? (opening 120 16)))
  (check-false (due? (opening 195 8)))
  (check-false (due? (opening 270 1)))
  (check-false (due? input out 12.0))
  (check-false (due? input (struct-copy macro-step-output out [posture 'defend-worker-rush])))
  (check-false (due? input (struct-copy macro-step-output out [posture 'cheese-commit])))
  (check-false (due? (struct-copy macro-step-input input
                                 [total-bldg-counts (hasheq 'hatchery 1 'spawning-pool 1)]) out))
  (check-false (due? (opening 275 16))))

(test-case "The Drone stages once and can switch to Pool defense before the Hatchery is funded"
  (define (walk-frame f bank traveler wx #:enemies [enemies '()] #:miners [miners 16])
    (define workers
      (for/list ([i (in-range 16)])
        (define id (+ i 100))
        (define walking? (eqv? id traveler))
        (hash-set* (mk-fp-unit id 'drone (if walking? wx 28.0) (if walking? 32.0 (+ 30.0 (/ i 5.0))))
                  'order-target-x (and walking? 57.0) 'order-target-y (and walking? 33.0) 'order-ability-id (if walking? 16 295))))
    (hash 'frame f 'race 'Zerg 'enemy-race 'Zerg 'supply-used 16 'supply-cap 22
          'minerals bank 'gas 0 'mineral-harvesters miners 'gas-harvesters 0
          'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
          'expansion-pads (list (cons 58.0 32.0))
          'mineral-patches (for/list ([i (in-range 8)])
                            (hash 'id (+ 300 i) 'type 'mineral-field 'x 25.0 'y (+ 28.0 i) 'mineral-contents 1500))
          'ally-buildings (list (mk-fp-unit 50 'hatchery 32.0 32.0 #:hp 1500.0 #:max-hp 1500.0))
          'ally-units (append workers (list (mk-fp-unit 60 'overlord 28.0 32.0) (mk-fp-unit 61 'overlord 42.0 32.0)))
          'enemy-units enemies))
  ;; Feed the issued MOVE back through observations until funding. Simulate
  ;; travel only. This checks wire commands, not construction completion.
  (define (run pressure-frame)
    (define rt (make-live-bot-runtime #:race 'Zerg))
    (define traveler #f)
    (define departure #f)
    (define events '())
    (for ([f (in-range 766 1050 4)] #:break (and (pair? events) (memv (caar events) '(1152 1155))))
      (define bank (min 275 (+ 110 (* 5 (quotient (- f 766) 8)))))
      (define wx (if departure (+ 28.0 (* 3.94 (/ (- f departure) 22.4))) 28.0))
      (define obs
        (walk-frame f bank traveler wx #:miners (if traveler 15 16)
                    #:enemies (if (>= f pressure-frame) (list (mk-fp-unit 700 'zergling 58.0 32.0)) '())))
      (define res (step-live-bot-runtime! rt obs))
      (define cmds (fairplay-step-result-wire-unit-commands (hash-ref res 'fairplay-step-result)))
      (for ([c (in-list cmds)]
            #:when (ormap (lambda (id) (<= 100 id 115)) (fairplay-unit-cmd-unit-tags c)))
        (define ability (fairplay-unit-cmd-ability-id c))
        (define tag (car (fairplay-unit-cmd-unit-tags c)))
        (when (= ability 16)
          (check-= (fairplay-unit-cmd-target-x c) 58.0 2.5)
          (check-= (fairplay-unit-cmd-target-y c) 32.0 2.5)
          (set! traveler tag)
          (set! departure f))
        (set! events (cons (list ability bank tag) events))))
    (reverse events))
  (define normal (run +inf.0))
  (check-equal? (map car normal) '(16 1152))
  (check-true (< (second (first normal)) 275))
  (check-equal? (second (second normal)) 275)
  (check-equal? (third (first normal)) (third (second normal)))
  (check-equal? (map car (run 940)) '(16 1155))
  (check-equal? (map car (run 766)) '(1155)))

(test-case "Pulled miners do not count as defenders or unlock the opening tech budget"
  (for ([race '(Terran Protoss)])
    (define terran? (eq? race 'Terran))
    (define unit (if terran? 'marine 'zealot))
    (define producer (if terran? 'barracks 'gateway))
    (define gas (if terran? 'refinery 'assimilator))
    (define (orders bank miners [state 'idle] [army 0] [rush? #t])
      (define home (if terran? (hasheq 'command-center 1 'supply-depot 1)
                       (hasheq 'nexus 1 'pylon 1)))
      (define buildings (if (eq? state 'absent) home (hash-set home producer 1)))
      (define result
        (step-macro-engine!
         (make-macro-engine-state)
         (mk-bo-step-input
          #:race race #:enemy-race 'Protoss #:frame 224 #:minerals bank #:gas 0
          #:supply-used (+ 16 (* army (if terran? 1 2))) #:supply-cap 23
          #:mineral-harvesters miners #:gas-harvesters 0
          #:ready-bldgs buildings #:total-bldgs buildings
          #:units (hasheq (if terran? 'scv 'probe) 16 unit army)
          #:open-slots (hasheq 'worker 16 'townhall-any 1
                               (if terran? 'barracks-naked 'gateway) (if (eq? state 'idle) 1 0))
          #:anchors-xy (hasheq 'main '(40.0 . 40.0) 'natural '(55.0 . 35.0)
                               'worker-rush-latched? rush?))))
      (when rush? (check-equal? (macro-step-output-posture result) 'defend-worker-rush))
      (map macro-order-sym (macro-step-output-orders result)))
    (with-check-info (['race race])
      (for ([miners '(0 2 16)])
        (check-equal? (orders 75 miners) (if terran? '(marine) '()))
        (check-equal? (orders 100 miners) (list unit)))
      (check-equal? (orders 150 2 'absent) (list producer))
      (check-false (memq unit (orders 150 2 'busy)))
      (check-not-false (memq gas (orders 75 2 'idle 1)))
      (check-not-false (memq (if terran? 'refinery 'probe) (orders 75 16 'idle 0 #f))))))

(test-case "Worker rush reaches the production facility through the live command path"
  (for ([race '(Terran Protoss)])
    (define terran? (eq? race 'Terran))
    (define rt (make-live-bot-runtime #:race race))
    (define obs
      (hasheq 'race race 'opponent-requested-race 'Protoss
              'base-x 40.0 'base-y 40.0 'enemy-x 120.0 'enemy-y 140.0
              'gas 0 'supply-used 16 'supply-cap 23 'worker-supply 16
              'mineral-harvesters 2 'gas-harvesters 0
              'ally-buildings
              (list (mk-fp-unit 1 (if terran? 'command-center 'nexus) 40.0 40.0)
                    (mk-fp-unit 2 (if terran? 'supply-depot 'pylon) 43.0 43.0)
                    (hash-set (mk-fp-unit 3 (if terran? 'barracks 'gateway) 46.0 40.0)
                              'powered? #t))
              'ally-units (for/list ([i (in-range 16)])
                            (mk-fp-unit (+ 100 i) (if terran? 'scv 'probe) 36.5 (+ 36.0 (* i 0.5))))
              'enemy-units (for/list ([i (in-range 15)])
                             (mk-fp-unit (+ 300 i) 'probe 45.0 (+ 35.0 (* i 0.25))))))
    (define (tick frame bank)
      (define result
        (step-live-bot-runtime! rt (hash-set* obs 'frame frame 'minerals bank)
                                #:skip-sexp-roundtrip? #t))
      (define cmds (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))
      (for/list ([c (in-list cmds)]
                 #:when (memv (fairplay-unit-cmd-ability-id c) '(320 882 560 916)))
        (list (fairplay-unit-cmd-ability-id c) (fairplay-unit-cmd-unit-tags c))))
    (if terran?
        (check-equal? (tick 224 75) '((560 (3))))
        (begin
          (check-equal? (tick 224 75) '())
          (check-equal? (tick 260 100) '((916 (3))))))))

(test-case "PlayerCommon worker supply covers missing Probes without duplicating a queued Probe"
  (define (probe-count supply)
    (define rt (make-live-bot-runtime #:race 'Protoss))
    (define nexus (hash-set* (mk-fp-unit 1 'nexus 32.0 32.0)
                             'order-ability-id 1006 'order-count 1))
    (void (step-live-bot-runtime!
           rt (hasheq 'frame 0 'race 'Protoss 'enemy-race 'Terran
                      'minerals 50 'gas 0 'supply-used 15 'supply-cap 23 'worker-supply supply
                      'base-x 32.0 'base-y 32.0 'enemy-x 120.0 'enemy-y 120.0
                      'ally-buildings (list nexus)
                      'ally-units (for/list ([i (in-range 12)]) (mk-fp-unit (+ 10 i) 'probe 35.0 32.0))
                      'enemy-buildings '() 'enemy-units '())))
    (hash-ref (macro-engine-state-prev-unit-counts (rt-macro-engine-state rt)) 'probe))
  (check-equal? (probe-count 0) 13)
  (check-equal? (probe-count 12) 13)
  (check-equal? (probe-count 15) 15))

(test-case "Two-base Protoss recovery can reinforce before adding spare Gateways"
  (define pb (lookup-playbook-by-id 'pvt-proxy-stargate-voidray))
  (define (recover bank #:robo [robo 0] #:air [air 1] #:gas [gas 325]
                   #:gates [gates 2] #:cap [cap 62] #:bases [bases 1] #:stalkers [stalkers 2])
    (define ready
      (hasheq 'nexus bases 'gateway gates 'cybernetics-core 1 'stargate 1
              'pylon 5 'assimilator 2 'robotics-facility robo))
    (define input
      (struct-copy macro-step-input
        (mk-bo-step-input
         #:frame 6890 #:minerals bank #:gas gas #:supply-used (+ 33 (* 2 stalkers)) #:supply-cap cap
         #:mineral-harvesters 19 #:gas-harvesters 6
         #:ready-bldgs ready #:total-bldgs (hash-set* ready 'nexus 2 'robotics-facility 1)
         #:open-slots (hasheq 'worker 25 'townhall-any 0 'gateway gates 'stargate air 'robotics-facility robo)
         #:units (hasheq 'probe 25 'stalker stalkers 'void-ray 1 'zealot 1 'adept 1)
         #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(55.0 . 35.0)))
        [researched-upgrades '(warp-gate-research)]))
    (define st (make-macro-engine-state))
    (void (step-macro-engine! st (struct-copy macro-step-input input [frame 4300] [override-playbook pb])))
    (macro-step-output-orders (step-macro-engine! st input)))
  (define (gate? orders) (orders-have-sym? orders 'gateway))
  (define tight (recover 150))
  (check-false (gate? tight))
  (check-true (ormap (lambda (o) (eq? 'counter-comp-train (macro-order-reason o))) tight))
  (check-true (orders-have-sym? (recover 250 #:robo 1) 'immortal))
  (define both (recover 400 #:robo 1))
  (check-true (gate? both))
  (check-true (orders-have-sym? both 'immortal))
  (check-false (gate? (recover 150 #:bases 2)))
  (for ([out (list (recover 150 #:gas 0) (recover 150 #:air 0) (recover 150 #:gates 1)
                   (recover 150 #:bases 2 #:stalkers 6))])
    (check-true (gate? out)))
  (check-true (orders-have-sym? (recover 150 #:cap 39) 'pylon)))

(test-case "A remembered Barracks and two refineries warn without cancelling the TvT opening"
  (define home
    (list (mk-fp-unit 1 'command-center 32.0 32.0)
          (mk-fp-unit 2 'supply-depot 36.0 33.0)
          (mk-fp-unit 3 'supply-depot 36.0 35.0)
          (mk-fp-unit 4 'refinery 37.0 39.0)
          (mk-fp-unit 5 'refinery 26.0 33.0)
          (mk-fp-unit 6 'barracks 42.0 36.0)
          (mk-fp-unit 7 'factory 42.0 41.0 #:bp 0.4)))
  (define enemy (list (mk-fp-unit 50 'command-center 160.0 160.0)
                     (mk-fp-unit 51 'barracks 154.0 156.0)
                     (mk-fp-unit 52 'refinery 164.0 158.0)
                     (mk-fp-unit 53 'refinery 158.0 166.0)))
  (define (exercise requested signal)
    (define rt (make-live-bot-runtime #:race 'Terran #:cheese-mode? #t #:cheese-profile 'tvt-1base-111-tank-bunker))
    ;; The live adapter supplies only the requested race. Scout once, then lose vision.
    (define (tick f)
      (define new? (>= f 3248))
      (define workers
          (cons (cond [(and new? (eq? signal 'checked)) (mk-fp-unit 8 'scv 142.0 150.0)]
                      [(= f 1792) (mk-fp-unit 8 'scv 158.0 158.0)]
                      [else (mk-fp-unit 8 'scv 38.0 36.0)])
                (for/list ([j (in-range 18)]) (mk-fp-unit (+ 9 j) 'scv (+ 30.0 (* 0.25 j)) 36.0))))
      (define h
        (hasheq 'enable-opponent-world-model #t 'frame f 'race 'Terran 'opponent-requested-race requested
                   'minerals 124 'gas 110
                   'supply-used 21 'supply-cap 31 'mineral-harvesters 15 'gas-harvesters 3
                   'base-x 32.0 'base-y 32.0 'natural-x 50.0 'natural-y 42.0
                   'enemy-x 160.0 'enemy-y 160.0 'enemy-exp-x 142.0 'enemy-exp-y 150.0
                   'ally-buildings home 'ally-units (cons (mk-fp-unit 28 'marine 34.0 31.0) workers)
                   'enemy-buildings (cond [(= f 1792) enemy]
                                           [(and new? (eq? signal 'proxy)) (list (mk-fp-unit 70 'barracks 43.0 43.0))]
                                           [(and new? (eq? signal 'expand)) (list (mk-fp-unit 70 'command-center 142.0 150.0))]
                                           [else '()])
                   'enemy-units (if (and new? (eq? signal 'rush))
                          (list (mk-fp-unit 90 'reaper 37.0 30.0) (mk-fp-unit 91 'reaper 37.0 34.0))
                          '())))
      (hash-ref (hash-ref (step-live-bot-runtime! rt h) 'telemetry) 'rush-posterior))
    (for ([f '(1792 2688 2692 3244)])
      (check-true (< (tick f) 0.55))
      (check-eq? (rt-cheese-phase rt) 'build))
    (define rush (tick 3248))
    (void (tick 3252))
    (case signal
      [(checked proxy rush)
       (check-true (>= rush 0.88))
       (check-eq? (rt-cheese-phase rt) 'fallback)]
      [(expand)
       (check-true (< rush 0.55))
       (check-eq? (rt-cheese-phase rt) 'build)]
      [else
       (check-true (<= 0.55 rush 0.87))
       (check-true (<= 0.55 (tick 4400) 0.87))
       (check-eq? (rt-cheese-phase rt) 'build)]))
  (exercise 'Random 'fog)
  (for ([signal '(fog checked proxy rush expand)]) (exercise 'Terran signal)))

(test-case "Double gas in a scouted main warns the Cyclone opening until a scout checks the natural"
  (define rt (make-live-bot-runtime #:race 'Terran #:cheese-mode? #t #:cheese-profile 'tvp-1base-2gas-cyclone))
  (define home
    (list (mk-fp-unit 1 'command-center 32.0 32.0)
          (mk-fp-unit 2 'supply-depot 36.0 33.0)
          (mk-fp-unit 3 'supply-depot 36.0 35.0)
          (mk-fp-unit 4 'refinery 37.0 39.0)
          (mk-fp-unit 5 'refinery 26.0 33.0)
          (mk-fp-unit 6 'barracks 42.0 36.0)
          (mk-fp-unit 7 'factory 42.0 41.0 #:bp 0.4)))
  (define enemy
    (list (mk-fp-unit 50 'nexus 160.0 160.0)
          (mk-fp-unit 51 'gateway 154.0 156.0)
          (mk-fp-unit 52 'assimilator 164.0 158.0)
          (mk-fp-unit 53 'assimilator 158.0 166.0)))
  (define (tick f check-nat?)
    (define workers
      (cons (if check-nat? (mk-fp-unit 8 'scv 142.0 150.0) (mk-fp-unit 8 'scv 158.0 158.0))
            (for/list ([j (in-range 18)]) (mk-fp-unit (+ 9 j) 'scv (+ 30.0 (* 0.25 j)) 36.0))))
    (define res
      (step-live-bot-runtime!
       rt
       (hasheq 'enable-opponent-world-model #t 'frame f 'race 'Terran 'enemy-race 'Protoss 'minerals 124 'gas 110
               'supply-used 21 'supply-cap 31 'mineral-harvesters 15 'gas-harvesters 3
               'base-x 32.0 'base-y 32.0 'natural-x 50.0 'natural-y 42.0
               'enemy-x 160.0 'enemy-y 160.0 'enemy-exp-x 142.0 'enemy-exp-y 150.0
               'ally-buildings home 'ally-units (cons (mk-fp-unit 28 'marine 34.0 31.0) workers)
               'enemy-buildings (if (< f 2688) enemy '()) 'enemy-units '())))
    (define tel (hash-ref res 'telemetry))
    (hash-ref tel 'rush-posterior))
  (void (tick 2630 #f))
  (for ([f '(2688 2692 3024 3248 3584 4000 4400)])
    (define rush (tick f #f))
    (check-true (<= 0.55 rush 0.87))
    (check-eq? (rt-cheese-phase rt) 'build))
  ;; The scout reaches the empty natural in the same inference time bucket.
  (check-true (>= (tick 4404 #t) 0.88))
  (void (tick 4408 #t))
  (check-eq? (rt-cheese-phase rt) 'fallback))

(test-case "Missing home Barracks and gas protect the Factory through a Terran fallback"
  (define pb (lookup-playbook-by-id 'tvt-1base-111-tank-bunker))
  (define (step st frame bank #:site [site 'empty] #:factory [fac #f] #:hall [hall 'orbital-command])
    (define owm (make-opponent-world-model 'Terran))
    (define scvs (list (mk-fp-unit 10 'scv 156.0 156.0)))
    (define enemy
      (append (list (mk-fp-unit 70 'command-center 160.0 160.0))
              (if (eq? site 'no-gas) '() (list (mk-fp-unit 71 'refinery 154.0 160.0)))
              (case site
                [(home) (list (mk-fp-unit 72 'barracks 155.0 155.0))]
                [(natural) (list (mk-fp-unit 72 'command-center 135.0 140.0))]
                [else '()])))
    (unless (eq? site 'blind)
      (void (step-opponent-world-model!
             owm (hasheq 'frame frame 'enemy-race 'Terran 'base-x 32.0 'base-y 32.0
                         'enemy-x 160.0 'enemy-y 160.0 'ally-units scvs
                         'enemy-buildings enemy 'enemy-units '()))))
    (define base (hasheq hall 1 'supply-depot 2 'barracks 1 'refinery 2 'bunker 1))
    (define total (if fac (hash-set base 'factory 1) base))
    (define fp
      (build-frame-perception
       frame (list* (mk-fp-unit 11 'marine 34.0 33.0) (mk-fp-unit 12 'marine 34.0 32.0) scvs)
       (for/list ([s (cons hall '(supply-depot supply-depot barracks refinery refinery bunker factory))]
                  [i (in-naturals)] #:when (or fac (not (eq? s 'factory))))
         (mk-fp-unit (+ 20 i) s (+ 32.0 i) 32.0 #:bp (if (eq? s 'factory) fac 1.0)))
       '() '() #:race 'Terran #:minerals bank #:vespene 150 #:supply-used 23 #:supply-cap 31))
    (define out
      (step-macro-engine!
       st (mk-bo-step-input
           #:frame frame #:race 'Terran #:enemy-race 'Terran #:minerals bank #:gas 150
           #:supply-used 23 #:supply-cap 31 #:units (hasheq 'scv 21 'marine 2)
           #:ready-bldgs (if (equal? fac 1.0) total base) #:total-bldgs total
           #:open-slots (hasheq 'barracks 1 hall 1 'factory (if (equal? fac 1.0) 1 0))
           #:owm owm #:perception fp #:override-playbook pb
           #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(56.0 . 32.0)
                                'rush-posterior 0.96))))
    (define orders (map macro-order-sym (macro-step-output-orders out)))
    (define pending (for/list ([rv (macro-step-output-reservations out)])
                      (ledger-request-id (ledger-reservation-req rv))))
    (list orders (append pending orders)))
  (define pre-orbital (second (step (make-macro-engine-state) 2244 120 #:hall 'command-center)))
  (check-equal? (count (lambda (s) (eq? s 'orbital-command)) pre-orbital) 1)
  (check-false (memq 'command-center pre-orbital))
  (define st (make-macro-engine-state))
  (define save (second (step st 2244 120)))
  (check-false (memq 'command-center save))
  (check-equal? (count (lambda (s) (eq? s 'factory)) save) 1)
  (define funded (step st 3200 410))
  (check-false (memq 'command-center (second funded)))
  (check-equal? (count (lambda (s) (eq? s 'factory)) (first funded)) 1)
  (define building (second (step st 3300 500 #:factory 0.4)))
  (check-false (memq 'factory building))
  (check-false (memq 'command-center building))
  (check-not-false (memq 'command-center (second (step st 3600 500 #:factory 1.0))))
  (for ([site '(home natural blind no-gas)])
    (check-not-false (memq 'command-center (second (step (make-macro-engine-state) 2800 700 #:site site)))))
  (check-not-false (memq 'command-center (second (step (make-macro-engine-state) 3900 700)))))

(test-case "A quiet two-Gate scout does not cancel a working forward Robotics Facility at 2:40"
  (define pb (lookup-playbook-by-id 'pvp-proxy-robo-immortal))
  (define (opening frame #:site [site 'forward] #:invaders [invaders 0] #:gates [gates 2])
    (define owm (make-opponent-world-model 'Protoss))
    (define enemy
      (append (list (mk-fp-unit 70 'nexus 160.0 160.0)
                    (mk-fp-unit 71 'assimilator 154.0 160.0)
                    (mk-fp-unit 72 'assimilator 160.0 166.0))
              (for/list ([j (in-range gates)]) (mk-fp-unit (+ j 80) 'gateway (+ 155.0 (* 4 j)) 155.0))))
    (define probes (list (mk-fp-unit 10 'probe 156.0 156.0)))
    (void (step-opponent-world-model!
           owm (hasheq 'frame 3000 'enemy-race 'Protoss 'base-x 32.0 'base-y 32.0
                       'enemy-x 160.0 'enemy-y 160.0 'ally-units probes
                       'enemy-buildings enemy 'enemy-units '())))
    (check-equal? (owm-home-prod-count owm) gates)
    (define robo
      (case site
        [(home) (mk-fp-unit 8 'robotics-facility 34.0 36.0)]
        [(ordered) (hash-set (mk-fp-unit 8 'robotics-facility 115.0 112.0 #:bp 0.0) 'in-transit? #t)]
        [(unpowered) (hash-set (mk-fp-unit 8 'robotics-facility 115.0 112.0) 'powered? #f)]
        [(raw-unpowered) (hash-set (mk-fp-unit 8 'robotics-facility 115.0 112.0) 'is-powered #f)]
        [else (mk-fp-unit 8 'robotics-facility 115.0 112.0 #:bp (if (< frame 4300) 0.25 1.0))]))
    (define fp
      (build-frame-perception
       frame (list* (mk-fp-unit 11 'zealot 34.0 33.0) (mk-fp-unit 12 'zealot 34.0 32.0) probes)
       (list (mk-fp-unit 1 'nexus 32.0 32.0) (mk-fp-unit 2 'pylon 113.0 112.0) robo)
       (for/list ([i (in-range invaders)]) (mk-fp-unit (+ i 90) 'stalker 37.0 32.0))
       '() #:race 'Protoss #:minerals 640 #:vespene 320 #:supply-used 26 #:supply-cap 39))
    (define ready (hasheq 'nexus 1 'gateway 2 'assimilator 2 'cybernetics-core 1 'pylon 3))
    (define total (hash-set ready 'robotics-facility 1))
    (define state (make-macro-engine-state))
    (define out
      (step-macro-engine!
       state
       (mk-bo-step-input
        #:frame frame #:race 'Protoss #:enemy-race 'Protoss #:minerals 640 #:gas 320
        #:supply-used 26 #:supply-cap 39 #:units (hasheq 'probe 22 'zealot 2)
        #:ready-bldgs (if (< frame 4300) ready total) #:total-bldgs total
        #:open-slots (hasheq 'robotics-facility (if (< frame 4300) 0 1) 'gateway 2)
        #:owm owm #:perception fp #:override-playbook pb
        #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(56.0 . 32.0)
                             'proxy '(114.0 . 114.0) 'rush-posterior 0.96))))
    (list (macro-engine-state-bo-branched-reason state)
          (macro-step-output-posture out)
          (map macro-order-sym (macro-step-output-orders out))))
  (check-equal? (second (opening 3584)) 'cheese-commit)
  (define funded (opening 4480))
  (check-equal? (second funded) 'cheese-commit)
  (check-not-false (memq 'immortal (third funded)))
  (for ([site '(home ordered unpowered raw-unpowered)])
    (check-equal? (first (opening 3584 #:site site)) 'cheese-rush-defend))
  (check-equal? (second (opening 3584 #:invaders 2)) 'defend-rush)
  (check-not-equal? (second (opening 3584 #:gates 3)) 'cheese-commit)
  (check-equal? (first (opening (SC2-SECONDS->FRAMES 245))) 'cheese-rush-defend))

(test-case "Both Hatcheries receive Queen orders against a Reaper wave"
  (define rt (make-live-bot-runtime #:race 'Zerg #:cheese-mode? #t
                                    #:cheese-profile 'zvt-26d-roach-ravager-bust))
  (define trained '())
  (define cost (sc2-tech-node-min-cost (lookup-sc2-tech-node 'queen)))
  (for ([f (in-range 3584 3720 4)])
    (define buildings
      (list* (mk-fp-unit 3 'spawning-pool 32.0 38.0)
             (mk-fp-unit 4 'extractor 37.0 32.0)
             (for/list ([id '(1 2)] [x '(32.0 58.0)])
               (define hatch (mk-fp-unit id 'hatchery x 32.0))
               (if (member id trained)
                   (hash-set* hatch 'order-count 1 'order-ability-id 1632)
                   hatch))))
    (define result
      (step-live-bot-runtime!
       rt (hasheq 'frame f 'race 'Zerg 'enemy-race 'Terran
                  'minerals (* cost (- 2 (length trained))) 'gas 112
                  'supply-used (+ 21 (* 2 (length trained))) 'supply-cap 36
                  'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0
                  'enemy-x 120.0 'enemy-y 120.0
                  'ally-buildings buildings
                  'ally-units (for/list ([i (in-range 19)]) (mk-fp-unit (+ 10 i) 'drone 32.0 35.0))
                  'enemy-buildings '()
                  'enemy-units (for/list ([i (in-range 3)]) (mk-fp-unit (+ 100 i) 'reaper 34.0 37.0)))))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))]
          #:when (= 1632 (fairplay-unit-cmd-ability-id cmd)))
      (set! trained (append (fairplay-unit-cmd-unit-tags cmd) trained))))
  (check-equal? (sort trained <) '(1 2))
  (check-equal? (hash-ref (macro-engine-state-prev-unit-counts (rt-macro-engine-state rt)) 'queen 0) 2))

(test-case "Zerg covers both mineral lines against early Reapers"
  (define (defend bank #:seconds [seconds 162] #:reapers [reapers 3] #:rax [rax 2]
                  #:queens [queens 1] #:slots [slots 1] #:cap [cap 36] #:pool [pool 1]
                  #:bases [bases 2] #:cheese? [cheese? #t])
    (define f (SC2-SECONDS->FRAMES seconds))
    (define ready (hasheq 'hatchery bases 'spawning-pool pool 'extractor 1))
    (define fp
      (build-frame-perception
       f (for/list ([i (in-range 19)]) (mk-fp-unit (+ 10 i) 'drone 32.0 35.0))
       (for/list ([i (in-range bases)]) (mk-fp-unit (+ i 1) 'hatchery (+ 32.0 (* i 26.0)) 32.0))
       (for/list ([i (in-range reapers)]) (mk-fp-unit (+ 100 i) 'reaper 34.0 37.0))
       (for/list ([i (in-range rax)]) (mk-fp-unit (+ 200 i) 'barracks 120.0 120.0))
       #:race 'Zerg #:minerals bank #:vespene 120 #:supply-used 25 #:supply-cap cap))
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-bo-step-input
      #:frame f #:race 'Zerg #:enemy-race 'Terran #:minerals bank #:gas 120
      #:supply-used 25 #:supply-cap cap #:larva 3 #:mineral-harvesters 16
      #:ready-bldgs ready #:total-bldgs ready
      #:open-slots (hasheq 'worker 16 'townhall-any slots 'townhall-hatch slots 'larva 3)
      #:units (hasheq 'drone 19 'queen queens 'zergling 8)
      #:override-playbook (and cheese? (lookup-playbook-by-id 'zvt-26d-roach-ravager-bust))
      #:perception fp #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(58.0 . 32.0)))))
  (define cost (sc2-tech-node-min-cost (lookup-sc2-tech-node 'queen)))
  (define (trained out)
    (for/sum ([order (in-list (macro-step-output-orders out))]
              #:when (eq? (macro-order-sym order) 'queen))
      (macro-order-count order)))
  (define (saving? out)
    (for/or ([reservation (in-list (macro-step-output-reservations out))])
      (eq? 'queen (ledger-request-id (ledger-reservation-req reservation)))))
  (check-equal? (trained (defend (* 2 cost) #:queens 0 #:slots 2)) 2)
  (check-equal? (trained (defend cost #:seconds 126 #:reapers 1)) 1)
  (check-equal? (trained (defend cost #:rax 0 #:reapers 2 #:cheese? #f)) 1)
  (check-equal? (trained (defend cost #:queens 2)) 1)
  (define unfunded (defend (sub1 cost) #:queens 0 #:slots 2))
  (check-equal? (for/sum ([r (in-list (macro-step-output-reservations unfunded))]
                          #:when (eq? 'queen (ledger-request-id (ledger-reservation-req r)))) 1)
                1 "A single Queen reservation protects the next spend")
  (define short (defend (sub1 cost)))
  (check-true (saving? short))
  (check-false (orders-have-sym? (macro-step-output-orders short) 'metabolic-boost))
  (define partial (defend cost #:queens 0 #:slots 2))
  (check-equal? (trained partial) 1)
  (check-true (saving? partial))
  (for ([out (list (defend cost #:reapers 1 #:rax 1) (defend cost #:pool 0)
                   (defend cost #:slots 0) (defend cost #:cap 26)
                   (defend cost #:queens 3) (defend cost #:seconds 240))])
    (check-false
     (or (for/or ([o (in-list (macro-step-output-orders out))])
           (eq? 'reaper-defense-queen (macro-order-reason o)))
         (for/or ([r (in-list (macro-step-output-reservations out))])
           (eq? 'reaper-defense-queen (ledger-request-reason (ledger-reservation-req r))))))))

(test-case "Keep a Drone in production before the third Hatchery save closes"
  (define (opening minerals #:drones [drones 22] #:larva [larva 3] #:sec [sec 155]
                   #:free [free 12] #:raid? [raid? #f] #:state [state (make-macro-engine-state)])
    (define b (hasheq 'hatchery 2 'spawning-pool 1 'extractor 1))
    (define frame (SC2-SECONDS->FRAMES sec))
    (define fp
      (and raid?
           (build-frame-perception
            frame '() (list (mk-fp-unit 1 'hatchery 32.0 32.0) (mk-fp-unit 2 'hatchery 58.0 32.0))
            (list (mk-fp-unit 90 'reaper 40.0 32.0)) '()
            #:race 'Zerg #:minerals minerals #:vespene 80
            #:supply-used 29 #:supply-cap (+ 29 free))))
    (define input
      (struct-copy macro-step-input
        (mk-bo-step-input #:race 'Zerg #:enemy-race 'Terran #:minerals minerals #:gas 80
                          #:frame frame #:perception fp #:supply-used 29 #:supply-cap (+ 29 free)
                          #:larva larva #:mineral-harvesters 20 #:gas-harvesters 1
                          #:ready-bldgs b #:total-bldgs b
                          #:open-slots (hasheq 'worker 20 'townhall-any 0 'larva larva)
                          #:units (hasheq 'queen 2 'drone drones 'overlord 3 'zergling 4)
                          #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(58.0 . 32.0)))
        [pending-upgrades '(metabolic-boost)]))
    (step-macro-engine! state input))
  (define (drone? out) (orders-have-sym? (macro-step-output-orders out) 'drone))
  (define (saving? out)
    (for/or ([r (in-list (macro-step-output-reservations out))])
      (eq? (ledger-request-id (ledger-reservation-req r)) 'hatchery)))
  (define state (make-macro-engine-state))
  (define early (opening 145 #:state state))
  (check-true (drone? early))
  (check-true (saving? early))
  (for ([out (list (opening 145 #:drones 23 #:sec 156 #:state state)
                   (opening 145 #:sec 170 #:state state) (opening 145 #:raid? #t)
                   (opening 145 #:larva 0) (opening 145 #:free 0)
                   (opening 245) (opening 45))])
    (check-false (drone? out)))
  (check-true (orders-have-sym? (macro-step-output-orders (opening 275 #:sec 175 #:state state)) 'hatchery)))

(test-case "Replace the opening Zerglings lost to a breach before saving for the next Queen"
  (define pb (lookup-playbook-by-id 'ZvX-ANTI-EARLY-RUSH))
  (define (hold bank #:wave [wave 6] #:larva [larva 3] #:slots [slots 1]
                #:alive [alive 0] #:hatching [hatching 0] #:x [x 40.0]
                #:bases [bases 1] #:queens [queens 0] #:threat [threat #f]
                #:pool [pool 1] #:free [free 12] #:frame [frame 2800])
    (define st (make-macro-engine-state))
    (define (observe f minerals lings eggs)
      (define ready (hasheq 'hatchery bases 'spawning-pool pool 'extractor 1 'spine-crawler 1))
      (define used (+ 14 (* 2 queens) (/ (+ lings eggs) 2)))
      (define fp
        (build-frame-perception
         f
         (append (for/list ([i (in-range 14)]) (mk-fp-unit (+ i 10) 'drone 31.0 30.0))
                 (for/list ([i (in-range queens)]) (mk-fp-unit (+ i 70) 'queen 30.0 33.0))
                 (for/list ([i (in-range lings)]) (mk-fp-unit (+ i 50) 'zergling 31.0 35.0)))
         (for/list ([i (in-range bases)]) (mk-fp-unit (+ i 1) 'hatchery (+ 32.0 (* i 26.0)) 32.0))
         (for/list ([i (in-range wave)]) (mk-fp-unit (+ i 90) 'zergling x 32.0))
         '() #:race 'Zerg #:minerals minerals #:vespene 148
         #:supply-used used #:supply-cap (+ used free)))
      (mk-bo-step-input
       #:frame f #:race 'Zerg #:enemy-race 'Zerg #:minerals minerals #:gas 148
       #:supply-used used #:supply-cap (+ used free) #:larva larva #:mineral-harvesters 11
       #:ready-bldgs ready #:total-bldgs ready
       #:open-slots (hasheq 'worker 11 'townhall-any slots 'larva larva)
       #:owm (and (>= f 2650) threat) #:units (hasheq 'queen queens 'drone 14 'overlord 3 'zergling (+ lings eggs))
       #:override-playbook pb #:perception fp
       #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(58.0 . 32.0))))
    (void (step-macro-engine! st (observe 2400 20 6 0)))
    (macro-step-output-orders (step-macro-engine! st (observe frame bank alive hatching))))
  (define (pairs orders)
    (for/sum ([o (in-list orders)] #:when (eq? (macro-order-reason o) 'replace-opening-lings))
      (check-eq? (macro-order-sym o) 'zergling)
      (macro-order-count o)))
  (define owm (make-opponent-world-model 'Zerg))
  (define threat
    (step-opponent-world-model!
     owm (hasheq 'frame 2650 'enemy-race 'Zerg 'base-x 32.0 'base-y 32.0
                 'natural-x 58.0 'natural-y 32.0 'enemy-x 122.0 'enemy-y 166.0
                 'ally-units (list (mk-fp-unit 9 'drone 31.0 30.0))
                 'enemy-units (for/list ([i (in-range 6)]) (mk-fp-unit (+ 90 i) 'zergling 56.0 32.0))
                 'enemy-buildings '())))
  (check-true (owm-early-pool-latched? threat))
  (define queen-cost (sc2-tech-node-min-cost (lookup-sc2-tech-node 'queen)))
  (define pair-cost (sc2-tech-node-min-cost (lookup-sc2-tech-node 'zergling)))
  ;; The natural must actually exist. Enemies between the two bases
  ;; appear in both perception queries but require only one response.
  (check-equal? (pairs (hold 75 #:frame 3600 #:bases 2 #:x 58.0 #:wave 4 #:alive 1)) 1)
  (check-equal? (pairs (hold queen-cost #:bases 2 #:x 45.0 #:wave 2)) 1)
  (check-equal? (pairs (hold queen-cost #:bases 2 #:x 40.0 #:wave 6 #:hatching 2)) 2)
  (check-equal? (pairs (hold queen-cost #:bases 2 #:x 58.0 #:wave 4 #:queens 1)) 0)
  (define (followup f history #:bases [bases 2] #:x [x 58.0])
    (hold 170 #:frame f #:threat history #:bases bases #:x x #:wave 10 #:queens 1))
  (define next-wave (followup 4080 threat))
  (check-equal? (pairs next-wave) 1)
  (check-false (for/or ([o next-wave]) (memq (macro-order-reason o) '(rush-1base-queen rush-1base-spine))))
  (for ([orders (list (followup 4080 #f) (followup 4080 threat #:bases 1)
                      (followup 4080 threat #:x 92.0) (followup 4080 threat #:bases 3)
                      (followup 4600 threat) (hold 75 #:bases 2 #:x 58.0 #:free 0))])
    (check-equal? (pairs orders) 0))
  (check-equal? (pairs (hold 135)) 2)
  (check-equal? (pairs (hold queen-cost)) 3)
  (check-equal? (pairs (hold queen-cost #:wave 3 #:slots 0)) 2)
  (check-equal? (pairs (hold queen-cost #:alive 2 #:hatching 2)) 1)
  (check-equal? (pairs (hold queen-cost #:larva 1)) 1)
  (check-equal? (pairs (hold queen-cost #:free 1)) 1)
  (define funded (hold (+ queen-cost (* 3 pair-cost)) #:wave 10 #:larva 5))
  (check-equal? (pairs funded) 3)
  (check-true (orders-have-sym? funded 'queen))
  (for ([orders (list (hold queen-cost #:hatching 6) (hold queen-cost #:alive 6)
                      (hold queen-cost #:x 53.0) (hold queen-cost #:wave 0)
                      (hold queen-cost #:frame (SC2-SECONDS->FRAMES 200))
                      (hold queen-cost #:larva 0) (hold queen-cost #:pool 0)
                      (hold queen-cost #:free 0) (hold (sub1 pair-cost)))])
    (check-equal? (pairs orders) 0))
  (check-true (orders-have-sym? (hold queen-cost #:hatching 6) 'queen)))

(test-case "A confirmed early Pool can trigger a second wave of defenders at the natural"
  (define (defend first-wave)
    (define rt (make-live-bot-runtime #:race 'Zerg))
    (define (units start sym n x y)
      (for/list ([i (in-range n)]) (mk-fp-unit (+ i start) sym x (+ y (* 0.5 i)))))
    (define (step f followup?)
      (define our-units
        (append (units 100 'drone 10 28.0 30.0)
                (units 500 'overlord 3 32.0 32.0)
                (units 750 'larva 3 33.0 31.0)
                (if followup? (units 240 'queen 1 55.0 35.0) (units 200 'zergling 8 56.0 32.0))))
      (define obs
        (hash 'frame f 'race 'Zerg 'enemy-race 'Zerg 'enable-opponent-world-model #t
              'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 36.0
              'enemy-x 160.0 'enemy-y 165.0 'minerals (if followup? 75 10) 'gas 132
              'worker-supply 10 'mineral-harvesters 10 'gas-harvesters 0
              'supply-used (if followup? 12 14) 'supply-cap 36 'army-supply (if followup? 2 4)
              'ally-buildings (list (mk-fp-unit 1 'hatchery 32.0 32.0)
                                    (mk-fp-unit 2 'hatchery 58.0 36.0)
                                    (mk-fp-unit 3 'spawning-pool 32.0 37.0)
                                    (mk-fp-unit 4 'extractor 28.0 27.0))
              'ally-units our-units
              'enemy-units (units 300 'zergling (if followup? 10 first-wave) 58.0 32.0)))
      (define result (step-live-bot-runtime! rt obs #:skip-sexp-roundtrip? #t))
      (fairplay-step-result-wire-unit-commands (hash-ref result 'fairplay-step-result)))
    (for ([f '(2652 2744 3104 3280 3360)]) (step f #f))
    (for/sum ([cmd (step 4080 #t)] #:when (= (fairplay-unit-cmd-ability-id cmd) 1343))
      (length (fairplay-unit-cmd-unit-tags cmd))))
  (check-equal? (defend 6) 1)
  (check-equal? (defend 4) 0))

(test-case "Zerg handoff saves for the first inject after starting a safe natural"
  (define (recover bank #:bases [bases 2] #:pool [pool 1] #:slots [slots 1]
                   #:queens [queens 0] #:cap [cap 38] #:rush [rush 0] #:graduate? [graduate? #t])
    (define st (make-macro-engine-state))
    (define pb (lookup-playbook-by-id 'zvz-13-12-ling-bane))
    (define (observe f override enemies)
      (define ready (hasheq 'spawning-pool pool 'hatchery 1 'extractor 1 'baneling-nest 1))
      (define fp
        (build-frame-perception
         f (for/list ([i (in-range 16)]) (mk-fp-unit (+ 10 i) 'drone 32.0 35.0))
         (list (mk-fp-unit 1 'hatchery 32.0 32.0))
         (for/list ([i (in-range enemies)]) (mk-fp-unit (+ 100 i) 'zergling 32.0 36.0))
         '() #:race 'Zerg #:minerals bank #:vespene 85 #:supply-used 23 #:supply-cap cap))
      (mk-bo-step-input
       #:frame f #:race 'Zerg #:enemy-race 'Zerg #:minerals bank #:gas 85
       #:supply-used 23 #:supply-cap cap #:larva 2 #:mineral-harvesters 13
       #:ready-bldgs ready #:total-bldgs (hash-set ready 'hatchery bases)
       #:open-slots (hasheq 'worker 13 'townhall-any slots 'larva 2)
       #:units (hasheq 'drone 16 'queen queens 'zergling 14)
       #:override-playbook override #:perception fp
       #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(58.0 . 32.0))))
    (void (step-macro-engine! st (observe 3100 pb 0)))
    (step-macro-engine! st (if graduate? (observe 4200 #f rush) (observe 3200 pb rush))))
  (define cost (sc2-tech-node-min-cost (lookup-sc2-tech-node 'queen)))
  (define short (sub1 cost))
  (define (saved? out)
    (for/or ([reservation (in-list (macro-step-output-reservations out))])
      (eq? 'queen (ledger-request-id (ledger-reservation-req reservation)))))
  (define saving (recover short))
  (check-true (saved? saving))
  (check-false (orders-have-sym? (macro-step-output-orders saving) 'drone))
  (define funded (recover cost))
  (check-equal? (for/sum ([order (in-list (macro-step-output-orders funded))]
                          #:when (eq? (macro-order-sym order) 'queen))
                  (macro-order-count order))
                1)
  (define invaded (recover short #:rush 9))
  (check-true (orders-have-sym? (macro-step-output-orders invaded) 'zergling))
  (for ([out (list invaded (recover short #:graduate? #f)
                   (recover short #:slots 0) (recover short #:queens 1)
                   (recover short #:bases 1) (recover short #:pool 0) (recover short #:cap 24))])
    (check-false (saved? out))))

(test-case "PvT moves the Core ahead of a planned Nexus after scouting double Barracks and gas"
  (define opening '(command-center barracks barracks refinery refinery))
  (define (input buildings frame minerals #:started? [started? #f])
    (define fp
      (build-frame-perception
       frame '() '() '()
       (for/list ([sym buildings] [tag (in-naturals 1)])
         (mk-fp-unit tag sym (+ 120.0 (* tag 4.0)) 130.0
                     #:bp (if (= tag 3) 0.4 1.0)))
       #:race 'Protoss))
    (define total (hasheq 'nexus 1 'pylon 1 'assimilator 1 'gateway 1))
    (define ready? (>= frame 2000))
    (mk-bo-step-input
     #:frame frame #:race 'Protoss #:enemy-race 'Terran
     #:minerals minerals #:gas 30 #:supply-used 19 #:supply-cap 23
     #:ready-bldgs (if ready? total (hash-remove total 'gateway))
     #:total-bldgs (if started? (hash-set total 'cybernetics-core 1) total)
     #:units (hasheq 'probe 19) #:open-slots (hasheq 'worker 16 'gateway (if ready? 1 0))
     #:perception fp #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(54.0 . 32.0))))
  (define (reserved? out)
    (for/or ([r (in-list (macro-step-output-reservations out))])
      (eq? 'nexus (ledger-request-id (ledger-reservation-req r)))))
  (define st (make-macro-engine-state))
  (define model (make-opponent-world-model 'Terran))
  (define (step frame bank seen #:started? [started? #f])
    (define summary
      (step-opponent-world-model!
       model (hasheq 'frame frame 'enemy-race 'Terran 'base-x 32.0 'base-y 32.0
                     'natural-x 54.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
                     'enemy-exp-x 142.0 'enemy-exp-y 150.0
                     'ally-units (if (= frame 1792) (list (mk-fp-unit 9 'probe 158.0 158.0)) '())
                     'enemy-units '() 'enemy-buildings seen)))
    (define x (input '() frame bank #:started? started?))
    (step-macro-engine! st (struct-copy macro-step-input x [owm summary])))
  (define scout
    (for/list ([sym opening] [tag (in-naturals 200)]
               [x '(160.0 154.0 162.0 165.0 153.0)] [y '(160.0 155.0 154.0 163.0 166.0)])
      (mk-fp-unit tag sym x y #:bp (if (= tag 202) 0.4 1.0))))
  (check-true (reserved? (step 1696 285 '())))
  (check-false (reserved? (step 1792 325 scout)))
  ;; The scout has left by the time we can afford to expand.
  (check-false (orders-have-sym? (macro-step-output-orders (step 1920 420 '())) 'nexus))
  (define orders (macro-step-output-orders (step 2000 425 '())))
  (check-true (orders-have-sym? orders 'cybernetics-core))
  (check-false (orders-have-sym? orders 'nexus))
  ;; An expansion clears the warning before the opening window expires.
  (define cc (mk-fp-unit 500 'command-center 142.0 150.0 #:bp 0.4))
  (define later (step 2150 425 (list cc) #:started? #t))
  (check-true (orders-have-sym? (macro-step-output-orders later) 'nexus))
  (define expanded (append opening '(command-center)))
  (for ([other (list (remove 'barracks opening) (remove 'refinery opening) expanded
                     (append opening '(factory)) (append opening '(barracks-reactor)))])
    (define out (step-macro-engine! (make-macro-engine-state) (input other 2000 425)))
    (check-true (orders-have-sym? (macro-step-output-orders out) 'nexus) (format "~a" other))))

(test-case "TvT scouts two Barracks and two Refineries before the first Reaper arrives"
  (define opening '(command-center barracks barracks refinery refinery))
  (define (input buildings #:sec [sec 90] #:bases [bases 1])
    (define frame (SC2-SECONDS->FRAMES sec))
    (define ready (hasheq 'command-center 1 'supply-depot 2 'barracks 1 'refinery 1))
    (define fp
      (build-frame-perception
       frame '() '() '()
       (for/list ([sym buildings] [tag (in-naturals 1)])
         (mk-fp-unit tag sym (+ 120.0 (* tag 4.0)) 130.0
                     #:bp (if (= tag 3) 0.5 1.0)))
       #:race 'Terran))
    (mk-bo-step-input
     #:frame frame #:race 'Terran #:enemy-race 'Terran
     #:minerals 250 #:gas 75 #:supply-used 19 #:supply-cap 31
     #:ready-bldgs ready #:total-bldgs (hash-set ready 'command-center bases)
     #:units (hasheq 'scv 19)
     #:open-slots (hasheq 'worker 16 'barracks 1 'barracks-naked 1 'townhall-any 1)
     #:perception fp #:override-playbook (lookup-playbook-by-id 'TvT-DOUBLE-GAS-111-RAVEN-TANK)))
  (define (warning? inp)
    (define-values (_ scouts) (build-bo-eval-world-and-scouts (make-macro-engine-state) inp))
    (bo-scout-signals-enemy-1base-allin? scouts))
  (check-true (warning? (input opening #:sec 80)))
  (check-true (warning? (input opening #:sec 100)))
  (check-false (warning? (input opening #:sec 101)))
  (check-false (warning? (input opening #:bases 2)))
  (for ([other (list (remove 'refinery opening) (remove 'barracks opening)
                     (cons 'command-center opening) (cons 'factory opening)
                     (cons 'barracks-techlab opening) (cons 'barracks-reactor opening))])
    (check-false (warning? (input other)) (format "~a" other)))
  (define st (make-macro-engine-state))
  (define out (step-macro-engine! st (input opening)))
  (check-equal? (bo-playbook-id (macro-engine-state-active-playbook st))
                'TvX-ANTI-PROXY-BUNKER-TANK)
  (check-true (orders-have-sym? (macro-step-output-orders out) 'marine))
  (check-false (orders-have-sym? (macro-step-output-orders out) 'reaper)))

(test-case "Only the first planned Tank gets the handoff budget, and only while it can train safely"
  (define opening (lookup-playbook-by-id 'TvT-DOUBLE-GAS-111-RAVEN-TANK))
  (define pb (struct-copy bo-playbook opening [steps '()]))
  (define ready
    (hasheq 'orbital-command 2 'supply-depot 6 'refinery 3
            'barracks 1 'factory 2 'factory-techlab 2))
  (define slots (hasheq 'worker 20 'townhall-any 2 'barracks 1 'barracks-naked 1
                        'factory 2 'factory-techlab 2))
  (define units (hasheq 'scv 26 'marine 6))
  (define input
    (mk-bo-step-input #:frame 5800 #:race 'Terran #:minerals 175 #:gas 150
                      #:supply-used 42 #:supply-cap 78 #:units units
                      #:ready-bldgs ready #:total-bldgs ready #:open-slots slots
                      #:override-playbook pb))
  ;; The composition solver can also order Tanks. Count only the opening priority.
  (define (priority in [st (make-macro-engine-state)])
    (define out (step-macro-engine! st in))
    (list (for/sum ([o (in-list (macro-step-output-orders out))]
                    #:when (eq? (macro-order-reason o) 'first-siege-tank))
            (macro-order-count o))
          (for/sum ([rv (in-list (macro-step-output-reservations out))]
                    #:do [(define r (ledger-reservation-req rv))]
                    #:when (eq? (ledger-request-reason r) 'first-siege-tank))
            (ledger-request-count r))))
  (define st (make-macro-engine-state))
  (check-equal? (priority (struct-copy macro-step-input input [minerals 120]) st) '(0 1))
  (check-equal? (priority (struct-copy macro-step-input input [frame 5804]) st) '(1 0))
  (check-equal? (priority (struct-copy macro-step-input input [frame 5808]
                                      [unit-counts (hash-set units 'siege-tank-sieged 1)]) st) '(0 0))
  (check-equal? (priority (struct-copy macro-step-input input [frame 5812]) st) '(0 0))
  (define no-tanks
    (struct-copy bo-playbook pb
                 [handoff (struct-copy bo-handoff-spec (bo-playbook-handoff pb)
                                       [base-comp (hasheq 'marine 1.0)])]))
  (define air
    (build-frame-perception 5800 '() '() (list (mk-fp-unit 101 'liberator 135.0 135.0))
                            '() #:race 'Terran))
  (define rush
    (build-frame-perception 4200 '() (list (mk-fp-unit 102 'orbital-command 32.0 32.0))
                            '() (list (mk-fp-unit 103 'bunker 42.0 32.0)) #:race 'Terran))
  (define tvp
    (struct-copy macro-step-input input [enemy-race 'Protoss]
                 [override-playbook (struct-copy bo-playbook (lookup-playbook-by-id 'TvP-REAPER-FE-3RAX-STIM)
                                                 [steps '()])]))
  (check-equal? (priority (struct-copy macro-step-input tvp [unit-counts (hash-set units 'medivac 1)]))
                '(1 0))
  (define third (hash-set ready 'orbital-command 3))
  (for ([in (list (struct-copy macro-step-input input [override-playbook opening])
                  (struct-copy macro-step-input input [override-playbook no-tanks])
                  (struct-copy macro-step-input input [produced-unit-counts (hasheq 'siege-tank 1)])
                  (struct-copy macro-step-input input [open-slots (hash-set slots 'factory-techlab 0)])
                  (struct-copy macro-step-input input [unit-counts (hash-set units 'marine 5)])
                  (struct-copy macro-step-input input [supply-cap 44])
                  (struct-copy macro-step-input input [gas 124])
                  (struct-copy macro-step-input input [minerals 99])
                  (struct-copy macro-step-input input [perception air])
                  tvp
                  (struct-copy macro-step-input input [frame 4200] [perception rush])
                  (struct-copy macro-step-input input [ready-bldg-counts third] [total-bldg-counts third]))]
        [case-name '(opening no-tanks produced busy marines supply gas minerals air tvp bunker third)])
    (check-equal? (priority in) '(0 0) (symbol->string case-name))))

(test-case "A pair of Banshees over a covered base gets a mobile response before expansion"
  (define (escort tech #:second-x [x 46.0] #:spore-x [sx 33.0] #:gas [gas 115]
                  #:pending [pending #f] #:hydras [hydras 0] #:detector? [detector? #t])
    (define frame 5600)
    (define fp
      (build-frame-perception
       frame (if detector? (list (mk-fp-unit 10 'overseer 33.0 32.0)) '())
       (list (mk-fp-unit 11 'lair 32.5 32.5) (mk-fp-unit 12 'hatchery 56.5 32.5)
             (mk-fp-unit 13 'spore-crawler sx 34.0))
       (list (mk-fp-unit 14 'banshee 45.0 32.5) (mk-fp-unit 15 'banshee x 33.5))
       '() #:race 'Zerg))
    (define base (hasheq 'lair 1 'hatchery 1 'spawning-pool 1 'spore-crawler 1))
    (define ready (if tech (hash-set base tech 1) base))
    (define inp
      (mk-bo-step-input #:frame frame #:race 'Zerg #:minerals 160 #:gas gas
                        #:supply-used 46 #:supply-cap 66 #:larva 2 #:perception fp
                        #:ready-bldgs ready #:total-bldgs (if pending (hash-set ready pending 1) ready)
                        #:units (hasheq 'drone 34 'queen 5 'overseer (if detector? 1 0) 'hydralisk hydras)
                        #:open-slots (hasheq 'worker 28 'townhall-any 2 'larva 2)))
    (define state (make-macro-engine-state))
    (define ledger (make-resource-ledger inp))
    (define-values (w scouts) (build-bo-eval-world-and-scouts state inp))
    (run-bo-executor! state ledger inp w scouts)
    (for/list ([r (in-list (ledger-committed-requests ledger))]
               #:when (eq? (ledger-request-reason r) 'banshee-escort))
      (ledger-request-id r)))
  (check-equal? (escort #f) '(hydralisk-den))
  (check-equal? (escort 'hydralisk-den) '(hydralisk))
  (check-equal? (escort 'spire) '(corruptor))
  (check-equal? (escort #f #:pending 'spire) '())
  (check-equal? (escort #f #:pending 'hydralisk-den) '())
  (check-equal? (escort #f #:second-x 110.0) '())
  (check-equal? (escort #f #:spore-x 110.0) '())
  (check-equal? (escort #f #:detector? #f) '())
  (check-equal? (escort 'hydralisk-den #:hydras 1) '())
  (check-equal? (escort 'spire #:gas 50) '()))

(test-case "Warp Gate conversions do not advance the eight-Gateway opening"
  (define pb (lookup-playbook-by-id 'pvz-32p-8gate-chargelot-prism))
  (define gates (filter (lambda (s) (eq? (bo-step-target-sym s) 'gateway)) (bo-playbook-steps pb)))
  (define units (hasheq 'probe 32 'zealot 2 'adept 1 'stalker 1 'warp-prism 1))
  (for* ([num '(4 6 7 8)] [morphed (in-list (list 0 2 num))])
    (define b (hasheq 'nexus 2 'pylon 6 'gateway (- num morphed) 'warp-gate morphed
                      'assimilator 2 'cybernetics-core 1 'twilight-council 1 'robotics-facility 1))
    (define inp
      (struct-copy macro-step-input
        (mk-bo-step-input #:frame 6320 #:enemy-race 'Zerg #:minerals 600 #:gas 100
                          #:supply-used 40 #:supply-cap 62 #:mineral-harvesters 26 #:gas-harvesters 6
                          #:ready-bldgs b #:total-bldgs b #:units units #:override-playbook pb
                          #:open-slots (hasheq 'worker 26 'townhall-any 2 'gateway num)
                          #:anchors-xy (hasheq 'main '(32.0 . 32.0) 'natural '(58.0 . 32.0)))
        [researched-upgrades '(charge warp-gate-research)]))
    (define st (make-macro-engine-state))
    (define ledger (make-resource-ledger inp))
    (define-values (world scouts) (build-bo-eval-world-and-scouts st inp))
    (check-equal? (count-equivalent-structures (bo-eval-world-ready-buildings world) 'gateway) num)
    (for ([s (in-list gates)])
      (check-equal? (bo-step-satisfied? s world) (>= num (bo-step-target-count s))))
    (run-bo-executor! st ledger inp world scouts)
    (check-equal? (ormap (lambda (req) (eq? (ledger-request-id req) 'gateway))
                         (ledger-committed-requests ledger))
                  (< num 8) (format "~a physical gates, ~a converted" num morphed))))

(test-case "The final Gateway leaves minerals for a partial Zealot wave after five minutes"
  (define pb (lookup-playbook-by-id 'pvz-32p-8gate-chargelot-prism))
  (define b (hasheq 'nexus 2 'pylon 6 'warp-gate 8 'assimilator 2 'cybernetics-core 1
                    'twilight-council 1 'robotics-facility 1))
  (define st (make-macro-engine-state))
  (for ([sec '(295 300 308)] [count '(4 4 5)])
    (define inp
      (struct-copy macro-step-input
        (mk-bo-step-input #:frame (SC2-SECONDS->FRAMES sec) #:enemy-race 'Zerg
                          #:minerals 145 #:gas 150 #:supply-used (+ 38 (* 2 count)) #:supply-cap 78
                          #:mineral-harvesters 31 #:gas-harvesters 1
                          #:ready-bldgs b #:total-bldgs b #:override-playbook pb
                          #:units (hasheq 'probe 32 'zealot count 'adept 1 'stalker 1 'warp-prism 1)
                          #:open-slots (hasheq 'worker 31 'townhall-any 2 'gateway 8 'warp-gate 8))
        [researched-upgrades '(charge warp-gate-research)]))
    (define ledger (make-resource-ledger inp))
    (define-values (world scouts) (build-bo-eval-world-and-scouts st inp))
    (run-bo-executor! st ledger inp world scouts)
    (check-false (macro-engine-state-bo-handoff-active? st) (format "handoff at ~as" sec))
    (check-equal? (for/sum ([req (in-list (ledger-committed-requests ledger))]
                            #:when (eq? (ledger-request-id req) 'zealot))
                    (ledger-request-count req))
                  1 (format "one affordable Zealot at ~as" sec))))

(test-case "Charge and Prism opening stages the main army, defends and releases it on the hit trigger"
  (define (u id type x y) (mk-fp-unit id type x y #:hp 100 #:max-hp 100))
  (define buildings
    (list (u 1 'nexus 32.5 32.5) (u 2 'nexus 56.5 32.5)
          (u 3 'gateway 42.5 32.5) (u 4 'gateway 43.5 38.5)
          (u 5 'pylon 42.0 35.0) (u 6 'pylon 49.0 35.0)
          (u 7 'cybernetics-core 46.5 32.5) (u 8 'twilight-council 46.5 38.5)
          (u 9 'robotics-facility 49.5 31.5) (u 10 'assimilator 28.5 36.5)))
  (define probes (for/list ([i (in-range 32)]) (u (+ 200 i) 'probe (+ 30.0 (modulo i 8)) 29.0)))
  (define (make-rt)
    (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvz-32p-8gate-chargelot-prism))
  (define (observe rt start zealots prism? charge? raid? expected #:two-gas? [two-gas? #f])
    (define army (for/list ([i (in-range zealots)]) (u (+ 100 i) 'zealot (+ 55.0 i) 36.0)))
    (define obs
      (hash 'race 'Protoss 'enemy-race 'Zerg 'base-x 32.5 'base-y 32.5
            'natural-x 56.5 'natural-y 32.5 'enemy-x 132.5 'enemy-y 132.5
            'minerals 55 'gas (if two-gas? 393 50) 'supply-used (+ 32 (* 2 zealots)) 'supply-cap 62
            'mineral-harvesters 26 'gas-harvesters 6
            'researched-upgrades (if charge? '(warp-gate-research charge) '(warp-gate-research))
            'ally-buildings
            (if two-gas?
                (append (for/list ([i (in-range 6)])
                          (u (+ 12 i) 'warp-gate (+ 30.5 (* 4 i)) 44.5))
                        (cons (u 11 'assimilator 37.5 36.5) buildings))
                buildings)
            'ally-units (append army (if prism? (list (hash-set (u 111 'warp-prism 55.0 37.0) 'flying? #t)) '()) probes)
            'enemy-buildings (list (u 500 'hatchery 132.5 132.5) (u 501 'hatchery 111.5 132.5))
            'enemy-units (if raid? (list (u 510 'zergling 59.5 36.0) (u 511 'zergling 60.5 36.0)) '())))
    (define sent-across? #f)
    (define issued? #f)
    (for ([frame (in-range start (+ start 112) 4)])
      (define r (step-live-bot-runtime! rt (hash-set obs 'frame frame)))
      (check-equal? (hash-ref (hash-ref r 'telemetry) 'fap-posture) expected (format "frame ~a" frame))
      (for ([cmd (in-list (fairplay-step-result-wire-unit-commands (hash-ref r 'fairplay-step-result)))]
            #:when (for/or ([id (in-list (fairplay-unit-cmd-unit-tags cmd))]) (<= 100 id 109)))
        (set! issued? #t)
        (when (> (fairplay-unit-cmd-target-y cmd) 85.0) (set! sent-across? #t))))
    (check-true issued?)
    (check-equal? sent-across? (eq? expected 'attack)))
  (observe (make-rt) 4880 2 #f #f #f 'hold)
  (observe (make-rt) 4880 4 #f #f #t 'defend)
  (observe (make-rt) 6600 8 #f #t #f 'hold)
  (define rt (make-rt))
  (observe rt 6600 8 #t #f #f 'hold)
  (observe rt 6712 8 #t #t #f 'attack)
  ;; The enemy already has two Hatcheries when the first wave is forming.
  (define delayed (make-rt))
  (define (gas-target)
    (flow-stoichiometry-report-target-gas-workers
     (macro-engine-state-last-flow-report (rt-macro-engine-state delayed))))
  (observe delayed (SC2-SECONDS->FRAMES 295) 3 #t #f #f 'hold #:two-gas? #t)
  (check-equal? (gas-target) 6)
  (observe delayed (SC2-SECONDS->FRAMES 305) 3 #t #t #f 'hold #:two-gas? #t)
  (check-equal? (macro-engine-state-last-posture (rt-macro-engine-state delayed)) 'cheese-commit)
  (check-equal? (gas-target) 1)
  (observe delayed (SC2-SECONDS->FRAMES 315) 8 #t #t #f 'attack #:two-gas? #t)
  (check-equal? (rt-cheese-phase delayed) 'commit)
  (observe delayed (SC2-SECONDS->FRAMES 340) 8 #t #t #f 'attack #:two-gas? #t)
  (check-true (> (gas-target) 1)))

;; =============================================================================
;; 1. Zerg Pre-Pool Surround Leash Fix (`#5190005`)
;; =============================================================================
(test-case "W64-P0-2 (#5190050): Pre-Pool surround engages cohesively <=8.5t (keeping >=2 miners <200M) and disengages when >=4 Probes kite past 11.0t"
  (define mps
    (for/list ([i (in-range 6)])
      (hash 'id (+ 63101 i) 'type 'mineral-field 'x 25.0 'y (+ 29.0 (* 1.2 i)) 'mineral-contents 1500)))
  (define (mk-z-obs f drones enemies #:mins [mins 195] #:has-pool? [has-pool? #f])
    (hash 'frame f 'race 'Zerg 'enemy-race 'Protoss
          'minerals mins 'gas 0 'supply-used (length drones) 'supply-cap 22
          'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
          'mineral-patches mps
          'ally-buildings (append
                           (list (hash 'id 63100 'type 'hatchery 'x 32.0 'y 32.0 'z 12.0 'hp 1450.0 'max-hp 1500.0 'build-progress 1.0))
                           (if has-pool?
                               (list (hash 'id 63099 'type 'spawning-pool 'x 35.0 'y 28.5 'z 12.0 'hp 450.0 'max-hp 900.0 'build-progress 0.40))
                               '()))
          'ally-units drones
          'enemy-units enemies))

  (define rt (make-live-bot-runtime #:race 'Zerg))
  ;; Phase A: Initial clash near Hatchery (4..6.2t <= 8.5t) with 15 Drones vs 12 Probes, Pool=NONE, 195M (< 200M)
  (define drones-close
    (for/list ([i (in-range 15)])
      (hash 'id (+ 63200 i) 'type 'drone 'x (+ 34.0 (* 0.20 i)) 'y 32.5 'z 12.0
            'hp (if (< i 11) 40.0 15.0) 'max-hp 40.0 'order-ability-id 23)))
  (define probes-close
    (for/list ([i (in-range 12)])
      (hash 'id (+ 63300 i) 'type 'probe 'x (+ 36.0 (* 0.20 i)) 'y 33.0 'z 12.0
            'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0)))
  (for ([f (in-range 960 980 4)])
    (void (step-live-bot-runtime! rt (mk-z-obs f drones-close probes-close #:mins 195 #:has-pool? #f))))
  (check-true (eq? (hash-ref (rt-l2-scratch rt) 'v2-prepool-surround-latched? #f) #t)
              "W64-P0-2: 15 Drones vs 12 Probes within <=8.5t must latch cohesive pure-WR surround")
  (define leased-phase-a (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '()))
  (check-true (and (>= (length leased-phase-a) 12) (<= (length leased-phase-a) 13))
              (format "W64-P0-2: Must keep >=2 miners when Pool=NONE & mins=195 (<200M), got leased=~a"
                      (length leased-phase-a)))

  ;; Phase B: Pool started (has-pool?=#t), Probes stay inside cohesive retain perimeter (6.5..9.5t <= 11.0t)
  ;; and Drones stay clustered within <=10.0t -> surround stays latched with 0 gather recall and active ATTACK (23)
  (define leased-a-set (list->seteqv leased-phase-a))
  (define drones-core
    (for/list ([i (in-range 15)])
      (define wid (+ 63200 i))
      (define fighting? (set-member? leased-a-set wid))
      (hash 'id wid 'type 'drone
            'x (if fighting? (+ 38.0 (* 0.20 (modulo i 13))) 28.0) ; 6.0..8.4t from Hatchery (32,32) <= 10.0t
            'y 32.0 'z 12.0
            'hp (if (< i 11) 40.0 15.0) 'max-hp 40.0
            'order-ability-id (if fighting? 23 3666))))
  (define probes-core
    (for/list ([i (in-range 12)])
      (hash 'id (+ 63300 i) 'type 'probe
            'x (+ 38.5 (* 0.25 i)) ; 6.5..9.25t from Hatchery (32,32) <= 11.0t retain leash
            'y 32.0 'z 12.0
            'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0)))
  (define core-gather-cmds 0)
  (define core-atk-cmds 0)
  (for ([f (in-range 980 1020 4)])
    (define res (step-live-bot-runtime! rt (mk-z-obs f drones-core probes-core #:mins 60 #:has-pool? #t)))
    (define fp-r (hash-ref res 'fairplay-step-result))
    (check-true (eq? (hash-ref (rt-l2-scratch rt) 'v2-prepool-surround-latched? #f) #t)
                (format "W64-P0-2: Surround must stay latched while Probes fight inside <=11.0t core (f=~a)" f))
    (define leased-now (list->seteqv (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '())))
    (for ([wid (in-set leased-a-set)])
      (check-true (set-member? leased-now wid)
                  (format "W64-P0-2: Core surround Drone ~a within <=10.0t must remain leased (f=~a)" wid f)))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
      (define ab (fairplay-unit-cmd-ability-id cmd))
      (define hits-fighter? (ormap (lambda (t) (set-member? leased-a-set t)) (fairplay-unit-cmd-unit-tags cmd)))
      (when (and hits-fighter? (= ab 3666)) (set! core-gather-cmds (add1 core-gather-cmds)))
      (when (and hits-fighter? (= ab 23)) (set! core-atk-cmds (add1 core-atk-cmds)))))
  (check-equal? core-gather-cmds 0
                "W64-P0-2: Cohesive core surround Drones within <=10.0t must NEVER receive worker-gather (3666) recall")
  (check-true (>= core-atk-cmds 1)
              "W64-P0-2: Cohesive core surround Drones must issue ATTACK (23) on in-perimeter Probes")

  ;; Phase C: Critically injured Drone (hp = 8.0 <= 10.0) IS released cleanly
  (define injured-wid (car leased-phase-a))
  (define drones-one-crit
    (for/list ([d (in-list drones-core)])
      (if (= (hash-ref d 'id) injured-wid)
          (hash-set d 'hp 8.0)
          d)))
  (void (step-live-bot-runtime! rt (mk-z-obs 1024 drones-one-crit probes-core #:mins 60 #:has-pool? #t)))
  (check-false (and (memv injured-wid (hash-ref (rt-l2-scratch rt) 'v2-sticky-def-worker-tags '())) #t)
               "W64-P0-2: Drone dropping to <=10.0 HP must release from surround defenders")

  ;; Phase D: >=4 Probes kite past 11.0t (16.5..20.35t from Hatchery) -> surround disengages cleanly (zero 1-by-1 trickle!)
  (define drones-chasing-far
    (for/list ([i (in-range 15)])
      (define wid (+ 63200 i))
      (define chasing? (set-member? leased-a-set wid))
      (hash 'id wid 'type 'drone
            'x (if chasing? (+ 47.8 (* 0.30 (modulo i 13))) 28.0) ; 15.8..19.4t from Hatchery (>10.0t leash)
            'y 32.0 'z 12.0
            'hp (if (< i 11) 40.0 15.0) 'max-hp 40.0
            'order-ability-id (if chasing? 23 3666))))
  (define probes-kiting-far
    (for/list ([i (in-range 12)])
      (hash 'id (+ 63300 i) 'type 'probe
            'x (+ 48.5 (* 0.35 i)) ; 16.5..20.35t from Hatchery (>11.0t)
            'y 32.0 'z 12.0
            'hp 20.0 'max-hp 20.0 'shield 20.0 'max-shield 20.0)))
  (define far-trickle-atk-cmds 0)
  (for ([f (in-range 1028 1052 4)])
    (define res (step-live-bot-runtime! rt (mk-z-obs f drones-chasing-far probes-kiting-far #:mins 60 #:has-pool? #t)))
    (define fp-r (hash-ref res 'fairplay-step-result))
    (check-false (hash-ref (rt-l2-scratch rt) 'v2-prepool-surround-latched? #f)
                 (format "W64-P0-2: >=4 Probes kiting past 11.0t (16.5..20.35t) must disengage surround (f=~a)" f))
    (for ([cmd (in-list (fairplay-step-result-wire-unit-commands fp-r))])
      (define ab (fairplay-unit-cmd-ability-id cmd))
      (define hits-far-chaser? (ormap (lambda (t) (set-member? leased-a-set t)) (fairplay-unit-cmd-unit-tags cmd)))
      (when (and hits-far-chaser? (= ab 23))
        (set! far-trickle-atk-cmds (add1 far-trickle-atk-cmds)))))
  (check-equal? far-trickle-atk-cmds 0
                "W64-P0-2: Zero 1-by-1 trickle ATTACK (23) orders when >=4 Probes kite past 11.0t"))

;; =============================================================================
;; 2. `pvt-proxy-stargate-voidray` 2:15 Self-Abort Fix (`#5187476/#5187477/#5187702`)
;; =============================================================================
(test-case "W63-P0-1 (#5187476/#5187477/#5187702): Earlier proxy Pylon schedule & +560f (3024->3584f) pre-spawn grace"
  (define pb-psg (lookup-playbook-by-id 'pvt-proxy-stargate-voidray))
  (check-true (<= (bo-cheese-meta-proxy-dispatch-sec (bo-playbook-cheese-meta pb-psg)) 55.0)
              "W63-P0-1: pvt-proxy-stargate-voidray proxy dispatch <= 55.0s so Probe arrives before CyberCore")
  ;; (a) At 120M right after CyberCore starts: proxy Pylon commits strictly ahead of Assimilator #2!
  (define anchors-psg (hasheq 'main '(37.0 . 34.0) 'natural '(65.0 . 30.0) 'proxy '(37.0 . 103.0)))
  (define fp-post-cyber
    (build-frame-perception
     2150 (list (mk-fp-unit 63401 'probe 37.0 100.0))
     (list (mk-fp-unit 63410 'nexus 37.0 34.0) (mk-fp-unit 63411 'pylon 41.0 44.0)
           (mk-fp-unit 63412 'gateway 46.0 42.0) (mk-fp-unit 63413 'assimilator 31.0 38.0)
           (mk-fp-unit 63414 'cybernetics-core 35.0 45.0 #:bp 0.25))
     '() '() #:race 'Protoss #:minerals 120 #:vespene 40 #:supply-used 19 #:supply-cap 23))
  (define st-ord (make-macro-engine-state))
  (define out-120m
    (step-macro-engine!
     st-ord
     (mk-bo-step-input #:frame 2150 #:race 'Protoss #:enemy-race 'Terran
                       #:minerals 120 #:gas 40 #:supply-used 19 #:supply-cap 23
                       #:mineral-harvesters 16 #:gas-harvesters 3
                       #:ready-bldgs (hasheq 'nexus 1 'pylon 1 'gateway 1 'assimilator 1)
                       #:total-bldgs (hasheq 'nexus 1 'pylon 1 'gateway 1 'assimilator 1 'cybernetics-core 1)
                       #:open-slots (hasheq 'worker 16 'townhall-any 1 'gateway 1)
                       #:units (hasheq 'probe 19) #:perception fp-post-cyber
                       #:anchors-xy anchors-psg #:override-playbook pb-psg)))
  (check-true (orders-have-sym? (macro-step-output-orders out-120m) 'pylon)
              "W63-P0-1: At 120M post-CyberCore, proxy Pylon must schedule ahead of Assimilator #2")
  (check-false (orders-have-sym? (macro-step-output-orders out-120m) 'assimilator)
               "W63-P0-1: At 120M post-CyberCore, Assimilator #2 must wait behind proxy Pylon")

  ;; (b) At exact f=3024 (2:15.0) & f=3360 (2:30.0) with warping proxy Pylon (bp=0.65) & 0 home breach:
  ;;     BOTH bo-executor (step-macro-engine!) AND bot-runtime (step-live-bot-runtime!) MUST stay in :build!
  (define fp-warping-pylon
    (build-frame-perception
     3024 (list (mk-fp-unit 63421 'probe 38.0 102.0))
     (list (mk-fp-unit 63430 'nexus 37.0 34.0) (mk-fp-unit 63431 'pylon 41.0 44.0)
           (mk-fp-unit 63432 'gateway 46.0 42.0) (mk-fp-unit 63433 'cybernetics-core 35.0 45.0)
           (mk-fp-unit 63434 'pylon 37.0 103.0 #:bp 0.65))
     '() '() #:race 'Protoss #:minerals 220 #:vespene 160 #:supply-used 21 #:supply-cap 31))
  (define st-grace (make-macro-engine-state))
  (define out-grace-3024
    (step-macro-engine!
     st-grace
     (mk-bo-step-input #:frame 3024 #:race 'Protoss #:enemy-race 'Terran
                       #:minerals 220 #:gas 160 #:supply-used 21 #:supply-cap 31
                       #:mineral-harvesters 15 #:gas-harvesters 6
                       #:ready-bldgs (hasheq 'nexus 1 'pylon 1 'gateway 1 'assimilator 2 'cybernetics-core 1)
                       #:total-bldgs (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 2 'cybernetics-core 1)
                       #:open-slots (hasheq 'worker 15 'townhall-any 1 'gateway 1)
                       #:units (hasheq 'probe 21) #:perception fp-warping-pylon
                       #:anchors-xy anchors-psg #:override-playbook pb-psg)))
  (check-equal? (bo-playbook-id (bo-front-result-active-playbook (macro-step-output-bo-front out-grace-3024)))
                'pvt-proxy-stargate-voidray
                "W63-P0-1: bo-executor must NOT self-abort pvt-proxy-stargate-voidray at f=3024 when proxy Pylon is warping")

  ;; Full runtime test: f=3024 warping proxy Pylon -> stays 'build; f=3100 completed proxy Pylon + Probe on-site -> stays 'build & schedules Stargate!
  (define mps-p
    (for/list ([i (in-range 6)])
      (hash 'id (+ 63450 i) 'type 'mineral-field 'x (+ 28.0 (* 0.9 i)) 'y 32.0 'minerals 1500)))
  (define rt-psg (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvt-proxy-stargate-voidray))
  (define base-bldgs-p
    (list (hash 'id 63460 'type 'nexus 'x 37.0 'y 34.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
          (hash 'id 63461 'type 'pylon 'x 41.0 'y 44.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
          (hash 'id 63462 'type 'gateway 'x 46.0 'y 42.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
          (hash 'id 63463 'type 'assimilator 'x 31.0 'y 38.0 'hp 300 'max-hp 300 'shield 300 'max-shield 300 'build-progress 1.0)
          (hash 'id 63464 'type 'assimilator 'x 31.0 'y 30.0 'hp 300 'max-hp 300 'shield 300 'max-shield 300 'build-progress 1.0)
          (hash 'id 63465 'type 'cybernetics-core 'x 35.0 'y 45.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)))
  (define probes-with-proxy
    (cons (hash 'id 63470 'type 'probe 'x 38.0 'y 102.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20)
          (for/list ([i (in-range 19)])
            (hash 'id (+ 63471 i) 'type 'probe 'x (+ 34.0 (* 0.25 i)) 'y 33.0
                  'hp 20 'max-hp 20 'shield 20 'max-shield 20 'order-ability-id 3666))))
  (void (step-live-bot-runtime!
         rt-psg
         (hash 'frame 3024 'race 'Protoss 'enemy-race 'Terran
               'minerals 220 'gas 160 'supply-used 21 'supply-cap 31
               'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
               'ally-buildings (append base-bldgs-p
                                       (list (hash 'id 63466 'type 'pylon 'x 37.0 'y 103.0 'hp 140 'max-hp 200 'shield 140 'max-shield 200 'build-progress 0.65)))
               'ally-units probes-with-proxy 'enemy-units '() 'mineral-patches mps-p)))
  (check-equal? (rt-cheese-phase rt-psg) 'build
                "W63-P0-1: Warping proxy Pylon at f=3024 (2:15.0) with 0 home breach must stay in 'build")
  ;; At f=3360 (2:30.0, < 3584f) with completed proxy Pylon + proxy Probe on-site: still 'build!
  (void (step-live-bot-runtime!
         rt-psg
         (hash 'frame 3360 'race 'Protoss 'enemy-race 'Terran
               'minerals 220 'gas 160 'supply-used 21 'supply-cap 31
               'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
               'ally-buildings (append base-bldgs-p
                                       (list (hash 'id 63466 'type 'pylon 'x 37.0 'y 103.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)))
               'ally-units probes-with-proxy 'enemy-units '() 'mineral-patches mps-p)))
  (check-equal? (rt-cheese-phase rt-psg) 'build
                "W63-P0-1: Completed proxy Pylon + live proxy Probe at f=3360 (< 3584f) must stay in 'build")
  ;; (c) Converse: Past f=3584 (2:40.0) with 0 Stargate started, stall bailout DOES fire cleanly!
  (void (step-live-bot-runtime!
         rt-psg
         (hash 'frame 3600 'race 'Protoss 'enemy-race 'Terran
               'minerals 220 'gas 160 'supply-used 21 'supply-cap 31
               'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
               'ally-buildings (append base-bldgs-p
                                       (list (hash 'id 63466 'type 'pylon 'x 37.0 'y 103.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)))
               'ally-units probes-with-proxy 'enemy-units '() 'mineral-patches mps-p)))
  (check-equal? (rt-cheese-phase rt-psg) 'follow-up
                "W63-P0-1 converse: Past f=3584 (2:40) with 0 Stargate started, stall bailout must graduate to 'follow-up")
  ;; (d) Converse: >=2 invading enemy Reapers at home at f=3024 still bails immediately even while proxy Pylon warps!
  (define rt-psg-inv (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvt-proxy-stargate-voidray))
  (void (step-live-bot-runtime!
         rt-psg-inv
         (hash 'frame 3024 'race 'Protoss 'enemy-race 'Terran
               'minerals 220 'gas 160 'supply-used 21 'supply-cap 31
               'base-x 37.0 'base-y 34.0 'natural-x 65.0 'natural-y 30.0 'enemy-x 37.0 'enemy-y 145.0
               'ally-buildings (append base-bldgs-p
                                       (list (hash 'id 63466 'type 'pylon 'x 37.0 'y 103.0 'hp 140 'max-hp 200 'shield 140 'max-shield 200 'build-progress 0.65)))
               'ally-units probes-with-proxy
               'enemy-units (list (hash 'id 63490 'type 'reaper 'x 35.0 'y 35.0 'hp 60 'max-hp 60)
                                  (hash 'id 63491 'type 'reaper 'x 36.0 'y 36.0 'hp 60 'max-hp 60))
               'mineral-patches mps-p)))
  (check-equal? (rt-cheese-phase rt-psg-inv) 'follow-up
                "W63-P0-1 converse: >=2 invading Reapers at home at f=3024 must bypass grace and bail to 'follow-up"))

;; =============================================================================
;; 3. Early `vc` Premature Fallback Guard (`#5190010` 1.30m & `#5190012` 1.23m)
;; =============================================================================
(test-case "W63-P0-1 (#5190012): Random reveal matching active cheese stays in :build across all 9 matchups; zero-Ling early-pool <1:40 does not abort"
  (define mps-r
    (for/list ([i (in-range 6)])
      (hash 'id (+ 63500 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
  (define (mk-th-and-workers our-r)
    (case our-r
      [(Protoss)
       (values (list (hash 'id 63510 'type 'nexus 'x 32.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
                     (hash 'id 63511 'type 'pylon 'x 36.0 'y 38.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
                     (hash 'id 63512 'type 'gateway 'x 39.0 'y 38.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0))
               (for/list ([i (in-range 16)])
                 (hash 'id (+ 63520 i) 'type 'probe 'x (+ 29.0 (* 0.2 i)) 'y 32.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20)))]
      [(Terran)
       (values (list (hash 'id 63510 'type 'command-center 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
                     (hash 'id 63511 'type 'supply-depot 'x 38.0 'y 38.0 'hp 400 'max-hp 400 'build-progress 1.0))
               (for/list ([i (in-range 16)])
                 (hash 'id (+ 63520 i) 'type 'scv 'x (+ 29.0 (* 0.2 i)) 'y 32.0 'hp 45 'max-hp 45)))]
      [else
       (values (list (hash 'id 63510 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
               (for/list ([i (in-range 16)])
                 (hash 'id (+ 63520 i) 'type 'drone 'x (+ 29.0 (* 0.2 i)) 'y 32.0 'hp 40 'max-hp 40)))]))
  (define (mk-enemy-reveal er)
    (case er
      [(Zerg)    (list (hash 'id 63590 'type 'hatchery 'x 152.0 'y 152.0 'hp 1500 'max-hp 1500 'build-progress 1.0))]
      [(Terran)  (list (hash 'id 63590 'type 'command-center 'x 152.0 'y 152.0 'hp 1500 'max-hp 1500 'build-progress 1.0))]
      [(Protoss) (list (hash 'id 63590 'type 'nexus 'x 152.0 'y 152.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0))]))

  ;; Verify all 9 canonical matchups preserve `:build` when Random reveals the matching enemy race!
  (define all-9-cases
    '((Protoss Zerg    pvz-32p-8gate-chargelot-prism)
      (Protoss Terran  pvt-proxy-stargate-voidray)
      (Protoss Protoss pvp-proxy-robo-immortal)
      (Terran  Zerg    tvz-proxy-2rax-bunker)
      (Terran  Terran  tvt-proxy-2rax-reaper)
      (Terran  Protoss tvp-proxy-2rax-marauder)
      (Zerg    Terran  zvt-26d-roach-ravager-bust)
      (Zerg    Protoss zvp-19d-speedling-roach-ravager)
      (Zerg    Zerg    zvz-13-12-ling-bane)))
  (for ([tc (in-list all-9-cases)])
    (define our-r (first tc))
    (define er (second tc))
    (define pid (third tc))
    (define-values (ab au) (mk-th-and-workers our-r))
    (define rt-m (make-live-bot-runtime #:race our-r #:cheese-mode? #t #:cheese-profile pid #:started-as-random? #t))
    ;; Tick 1: Random enemy unknown at f=400
    (void (step-live-bot-runtime!
           rt-m
           (hash 'frame 400 'race our-r 'enemy-race 'Random
                 'minerals 100 'gas 0 'supply-used 16 'supply-cap 23
                 'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
                 'ally-buildings ab 'ally-units au 'enemy-buildings '() 'enemy-units '() 'mineral-patches mps-r)))
    ;; Tick 2: Random opponent reveals matching race `er` at f=1100
    (void (step-live-bot-runtime!
           rt-m
           (hash 'frame 1100 'race our-r 'enemy-race er
                 'minerals 150 'gas 50 'supply-used 18 'supply-cap 23
                 'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
                 'ally-buildings ab 'ally-units au 'enemy-buildings (mk-enemy-reveal er) 'enemy-units '() 'mineral-patches mps-r)))
    (check-equal? (rt-cheese-phase rt-m) 'build
                  (format "W63-P0-1: Matching Random reveal (~a vs ~a on ~a) must stay in 'build" our-r er pid)))

  ;; Exact #5190012 repro: XC(P) on pvz-32p-8gate-chargelot-prism vs Random `who` revealing Zerg at f=1628
  ;; with completed SpawningPool + 2x Extractor and ZERO Zerglings at f=1648 -> MUST stay in 'build!
  (define-values (ab-p au-p) (mk-th-and-workers 'Protoss))
  (define rt-5190012 (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvz-32p-8gate-chargelot-prism #:started-as-random? #t))
  (void (step-live-bot-runtime!
         rt-5190012
         (hash 'frame 1584 'race 'Protoss 'enemy-race 'Random
               'minerals 180 'gas 40 'supply-used 18 'supply-cap 23
               'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
               'ally-buildings ab-p 'ally-units au-p 'enemy-buildings '() 'enemy-units '() 'mineral-patches mps-r)))
  (define who-zerg-bldgs
    (list (hash 'id 63601 'type 'hatchery 'x 152.0 'y 152.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
          (hash 'id 63602 'type 'spawning-pool 'x 154.0 'y 146.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
          (hash 'id 63603 'type 'extractor 'x 158.0 'y 155.0 'hp 500 'max-hp 500 'build-progress 1.0)
          (hash 'id 63604 'type 'extractor 'x 148.0 'y 145.0 'hp 500 'max-hp 500 'build-progress 1.0)))
  (for ([f (in-list '(1628 1648 1668))])
    (void (step-live-bot-runtime!
           rt-5190012
           (hash 'frame f 'race 'Protoss 'enemy-race 'Zerg
                 'minerals 190 'gas 60 'supply-used 18 'supply-cap 23
                 'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
                 'ally-buildings ab-p 'ally-units au-p
                 'enemy-buildings who-zerg-bldgs 'enemy-units '() 'mineral-patches mps-r))))
  (check-equal? (rt-cheese-phase rt-5190012) 'build
                "W63-P0-1 (#5190012): Random reveal Zerg with Pool + 2x Extractor and 0 Zerglings at f=1648 must stay in 'build")

  ;; Converse: mismatched Random reveal (pvz-32p-8gate-chargelot-prism revealing Terran) DOES abort to 'fallback
  (define rt-mis (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvz-32p-8gate-chargelot-prism #:started-as-random? #t))
  (void (step-live-bot-runtime!
         rt-mis
         (hash 'frame 400 'race 'Protoss 'enemy-race 'Random
               'minerals 100 'gas 0 'supply-used 16 'supply-cap 23
               'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
               'ally-buildings ab-p 'ally-units au-p 'enemy-buildings '() 'enemy-units '() 'mineral-patches mps-r)))
  (void (step-live-bot-runtime!
         rt-mis
         (hash 'frame 1200 'race 'Protoss 'enemy-race 'Terran
               'minerals 150 'gas 40 'supply-used 18 'supply-cap 23
               'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
               'ally-buildings ab-p 'ally-units au-p 'enemy-buildings (mk-enemy-reveal 'Terran) 'enemy-units '() 'mineral-patches mps-r)))
  (check-equal? (rt-cheese-phase rt-mis) 'fallback
                "W63-P0-1 converse: Mismatched Random reveal (PvZ cheese vs Terran) must abort to 'fallback"))

(test-case "W63-P0-1 (#5190010): tvt-proxy-2rax-reaper does NOT abort at f=1748 (1.30m) on passive empty-enemy-main reading"
  (define mps-t
    (for/list ([i (in-range 6)])
      (hash 'id (+ 63700 i) 'type 'mineral-field 'x (+ 30.0 (* 0.8 i)) 'y 141.0 'minerals 1500)))
  (define rt-5190010 (make-live-bot-runtime #:race 'Terran #:cheese-mode? #t #:cheese-profile 'tvt-proxy-2rax-reaper))
  (define tc-bldgs
    (list (hash 'id 63710 'type 'command-center 'x 38.0 'y 141.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
          (hash 'id 63711 'type 'supply-depot 'x 36.0 'y 129.0 'hp 400 'max-hp 400 'build-progress 1.0)
          (hash 'id 63712 'type 'refinery 'x 45.0 'y 144.0 'hp 500 'max-hp 500 'build-progress 1.0)
          (hash 'id 63713 'type 'barracks 'x 94.0 'y 81.0 'hp 450 'max-hp 1000 'build-progress 0.25)))
  ;; Include a scout SCV inside enemy main (141, 38) so OWM marks enemy main scouted with 0 home Barracks!
  (define tc-scvs
    (cons (hash 'id 63720 'type 'scv 'x 139.0 'y 40.0 'hp 45 'max-hp 45)
          (for/list ([i (in-range 16)])
            (hash 'id (+ 63721 i) 'type 'scv 'x (+ 35.0 (* 0.25 i)) 'y 141.0 'hp 45 'max-hp 45))))
  (define oberon-main-empty
    (list (hash 'id 63750 'type 'command-center 'x 141.0 'y 38.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
          (hash 'id 63751 'type 'supply-depot 'x 128.0 'y 38.0 'hp 400 'max-hp 400 'build-progress 1.0)
          (hash 'id 63752 'type 'refinery 'x 144.0 'y 45.0 'hp 500 'max-hp 500 'build-progress 1.0)
          (hash 'id 63753 'type 'refinery 'x 148.0 'y 41.0 'hp 500 'max-hp 500 'build-progress 1.0)))
  (for ([f (in-list '(1680 1748 1792 1848))])
    (void (step-live-bot-runtime!
           rt-5190010
           (hash 'frame f 'race 'Terran 'enemy-race 'Terran
                 'minerals 160 'gas 50 'supply-used 18 'supply-cap 23
                 'base-x 38.0 'base-y 141.0 'natural-x 60.0 'natural-y 136.0 'enemy-x 141.0 'enemy-y 38.0
                 'ally-buildings tc-bldgs 'ally-units tc-scvs
                 'enemy-buildings oberon-main-empty 'enemy-units '() 'mineral-patches mps-t))))
  (check-equal? (rt-cheese-phase rt-5190010) 'build
                "W63-P0-1 (#5190010): Healthy tvt-proxy-2rax-reaper at f=1748..1848 with proxy Rax building & 0 home threat must stay in 'build")

  ;; Converse: when >=2 enemy Marauders actually invade home at f=1748, tvt-proxy-2rax-reaper DOES abort to defend-rush!
  (define rt-breach (make-live-bot-runtime #:race 'Terran #:cheese-mode? #t #:cheese-profile 'tvt-proxy-2rax-reaper))
  (void (step-live-bot-runtime!
         rt-breach
         (hash 'frame 1748 'race 'Terran 'enemy-race 'Terran
               'minerals 160 'gas 50 'supply-used 18 'supply-cap 23
               'base-x 38.0 'base-y 141.0 'natural-x 60.0 'natural-y 136.0 'enemy-x 141.0 'enemy-y 38.0
               'ally-buildings tc-bldgs 'ally-units tc-scvs
               'enemy-buildings oberon-main-empty
               'enemy-units (list (hash 'id 63790 'type 'marauder 'x 40.0 'y 138.0 'hp 125 'max-hp 125)
                                  (hash 'id 63791 'type 'marauder 'x 42.0 'y 137.0 'hp 125 'max-hp 125))
               'mineral-patches mps-t)))
  (check-true (and (memq (rt-cheese-phase rt-breach) '(follow-up fallback)) #t)
              "W63-P0-1 converse: Real home breach (>=2 Marauders inside Main) must still exit proxy 'build"))

;; =============================================================================
;; 4. `[SCBOT_STATE]` Stderr Telemetry `cg2=<n> cg9=<n>`
;; =============================================================================
(test-case "W63-P0-1: [SCBOT_STATE] line emits cg2=<n> cg9=<n> from squad-registry-dispatch-counts"
  (define rt-tel (make-live-bot-runtime #:race 'Zerg))
  (define mps-tel
    (for/list ([i (in-range 6)])
      (hash 'id (+ 63800 i) 'type 'mineral-field 'x (+ 26.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
  (define res0
    (step-live-bot-runtime!
     rt-tel
     (hash 'frame 22 'race 'Zerg 'enemy-race 'Terran
           'minerals 100 'gas 0 'supply-used 12 'supply-cap 14
           'base-x 32.0 'base-y 32.0 'natural-x 58.0 'natural-y 32.0 'enemy-x 152.0 'enemy-y 152.0
           'ally-buildings (list (hash 'id 63810 'type 'hatchery 'x 32.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
           'ally-units (for/list ([i (in-range 12)])
                         (hash 'id (+ 63820 i) 'type 'drone 'x (+ 28.0 (* 0.2 i)) 'y 32.0 'hp 40 'max-hp 40))
           'enemy-units '() 'mineral-patches mps-tel)))
  (define line0 (hash-ref (hash-ref res0 'telemetry (hasheq)) 'state-log-line ""))
  (check-true (string-contains? line0 "[SCBOT_STATE]")
              (format "Expected [SCBOT_STATE] log line at f=22, got ~s" line0))
  (check-true (string-contains? line0 "cg2=0 cg9=0")
              (format "W63-P0-1: [SCBOT_STATE] must emit cg2=0 cg9=0 initially, got ~s" line0))

  ;; Drive a real Terran CG 9 recon dispatch via step-squad-registry! on rt's initialized registry
  ;; and verify [SCBOT_STATE] emits non-zero `cg2=0 cg9=1` verbatim!
  (define rt-tel-t (make-live-bot-runtime #:race 'Terran))
  (define t-ths (list (mk-fp-unit 63970 'orbital-command 32.0 32.0 #:hp 1500.0 #:max-hp 1500.0)
                      (mk-fp-unit 63971 'orbital-command 54.0 32.0 #:hp 1500.0 #:max-hp 1500.0)))
  (define t-units (append (for/list ([i (in-range 10)]) (mk-fp-unit (+ 63900 i) 'marine (+ 46.0 (* 0.3 i)) 32.0 #:hp 45.0 #:max-hp 45.0))
                          (for/list ([i (in-range 4)]) (mk-fp-unit (+ 63930 i) 'hellion (+ 50.0 (* 0.4 i)) 36.0 #:hp 90.0 #:max-hp 90.0))))
  ;; Warm up runtime at f=9980 so match-start reset does not recreate tactics-engine-state
  (void (step-live-bot-runtime!
         rt-tel-t
         (hash 'frame 9980 'race 'Terran 'enemy-race 'Zerg
               'minerals 350 'gas 180 'supply-used 62 'supply-cap 90
               'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 32.0 'enemy-x 150.0 'enemy-y 150.0
               'ally-buildings t-ths 'ally-units t-units
               'enemy-buildings (list (hash 'id 63980 'type 'hatchery 'x 150.0 'y 150.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
               'enemy-units '() 'mineral-patches mps-tel)))
  (define sreg-t (tactics-engine-state-registry (rt-tactics-engine-state rt-tel-t)))
  (define owm-t (make-opponent-world-model 'Zerg))
  (hash-set! (opponent-world-model-known-bldgs owm-t) 63962
             (tracked-enemy-bldg 63962 'hatchery 'hatchery 150.0 150.0 1500.0 1.0 0 0 0 #t #f 9200 9200 0))
  (define int-t (make-default-macro-tactical-intent #:posture 'macro #:harass-enabled? #t
                                                    #:primary-objective-xy '(150.0 . 150.0)
                                                    #:defend-bases-xy '((32.0 . 32.0) (54.0 . 32.0))))
  (call-with-values
   (lambda ()
     (step-squad-registry! sreg-t
                           (build-frame-perception 10000 t-units t-ths '() '() #:supply-used 62 #:supply-cap 90 #:race 'Terran)
                           owm-t int-t))
   void)
  (define cnts-t (squad-registry-dispatch-counts sreg-t))
  (define cg9-n (hash-ref cnts-t 'cg9-recon-dispatches 0))
  (check-true (>= cg9-n 1)
              (format "W63-P0-1: Terran CG9 recon dispatch should increment cg9 >= 1 (got ~a)" cnts-t))
  (define res-t
    (step-live-bot-runtime!
     rt-tel-t
     (hash 'frame 10032 'race 'Terran 'enemy-race 'Zerg
           'minerals 350 'gas 180 'supply-used 62 'supply-cap 90
           'base-x 32.0 'base-y 32.0 'natural-x 54.0 'natural-y 32.0 'enemy-x 150.0 'enemy-y 150.0
           'ally-buildings t-ths 'ally-units t-units
           'enemy-buildings (list (hash 'id 63980 'type 'hatchery 'x 150.0 'y 150.0 'hp 1500 'max-hp 1500 'build-progress 1.0))
           'enemy-units '() 'mineral-patches mps-tel)))
  (define cnts-t2 (squad-registry-dispatch-counts (tactics-engine-state-registry (rt-tactics-engine-state rt-tel-t))))
  (define expected-str (format "cg2=~a cg9=~a"
                               (hash-ref cnts-t2 'cg2-runby-dispatches 0)
                               (hash-ref cnts-t2 'cg9-recon-dispatches 0)))
  (define line1 (hash-ref (hash-ref res-t 'telemetry (hasheq)) 'state-log-line ""))
  (check-true (string-contains? line1 "[SCBOT_STATE]")
              (format "Expected [SCBOT_STATE] log line at f=10032, got ~s" line1))
  (check-true (string-contains? line1 expected-str)
              (format "W63-P0-1: [SCBOT_STATE] must emit live ~a, got ~s" expected-str line1))
  (check-true (>= (hash-ref cnts-t2 'cg9-recon-dispatches 0) 1)
              (format "W63-P0-1: Live [SCBOT_STATE] must retain non-zero cg9 count (got ~a)" expected-str)))

;; =============================================================================
;; 5. Wave 65 Lane W65-P0-2: 3-Rax Mass Reaper Hard-Counter (Terran & Protoss)
;; =============================================================================
(test-case "W65-P0-2 (#5188643/#5188630): Terran BO defers Starport/non-Cyclone FactoryTechLab/friendly Reaper until >=6 Marines + >=4 Hellions (or Cyclone), builds Main Bunker & 2nd Rax/FactoryReactor"
  (define pb-tvt-111
    (bo-playbook
     'test-tvt-111-w65 'TvT 'Terran "TvT 1-1-1" 'macro-3base "test"
     (list (bo-step 0 'train 'reaper 1 'produced-or-retire
                    (bo-trigger 'supply 16 #f #f) '(barracks) 'barracks
                    (bo-directives #f 0 #f 'auto #f #f))
           (bo-step 1 'build 'starport 1 'live-or-in-progress
                    (bo-trigger 'milestone-ready 1 'factory #f) '(factory) 'worker
                    (bo-directives #f 0 #f 'main #f #f))
           (bo-step 2 'addon 'factory-techlab 1 'live-or-in-progress
                    (bo-trigger 'milestone-ready 1 'factory #f) '(factory) 'factory-bare
                    (bo-directives #f 0 #f 'auto #f #f)))
     (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep)
     '()
     (bo-handoff-spec '(>= supply 44) (hasheq 'marine 0.45 'hellion 0.25 'siege-tank 0.20 'medivac 0.10)
                      '(factory starport factory-techlab) '() #f 0.0 3)
     #f))
  (define fp-kosec-t
    (build-frame-perception
     4050
     (list (mk-fp-unit 65001 'scv 32.0 32.0)
           (mk-fp-unit 65002 'marine 34.0 32.0)
           (mk-fp-unit 65003 'marine 35.0 32.0)
           (mk-fp-unit 65004 'hellion 36.0 32.0 #:hp 90.0 #:max-hp 90.0))
     (list (mk-fp-unit 65010 'orbital-command 32.0 32.0 #:hp 1500.0 #:max-hp 1500.0)
           (mk-fp-unit 65011 'supply-depot 36.0 32.0 #:hp 400.0 #:max-hp 400.0)
           (mk-fp-unit 65012 'barracks 38.0 34.0 #:hp 1000.0 #:max-hp 1000.0)
           (mk-fp-unit 65013 'factory 36.0 36.0 #:hp 1250.0 #:max-hp 1250.0))
     (list (mk-fp-unit 65090 'reaper 38.0 32.0 #:hp 60.0 #:max-hp 60.0)
           (mk-fp-unit 65091 'reaper 39.0 32.0 #:hp 60.0 #:max-hp 60.0)
           (mk-fp-unit 65092 'reaper 40.0 32.0 #:hp 60.0 #:max-hp 60.0))
     '()
     #:race 'Terran #:minerals 420 #:vespene 140 #:supply-used 28 #:supply-cap 47))
  (define owm-3rax-t
    (opponent-world-summary
     4050 'Terran 1 2 1 18 0 #t #f #f #f
     900 300 400 200 100 0 0 4 400 0 0 4 400 4 3 #f #f #f #f #f 0 0
     (hasheq 'reaper 3) (hasheq 'barracks 3)))
  (define inp-kosec-t
    (macro-step-input
     4050 'Terran 'Terran 420 140 28 47 0 0 18 4
     (hasheq 'orbital-command 1 'supply-depot 3 'refinery 2 'barracks 1 'factory 1)
     (hasheq 'orbital-command 1 'supply-depot 3 'refinery 2 'barracks 1 'factory 1)
     (hasheq 'scv 20 'marine 2 'hellion 1)
     (hasheq 'marine 2 'hellion 1)
     '() '()
     (hasheq 'worker 18 'barracks 1 'barracks-naked 1 'factory 1 'factory-naked 1 'factory-bare 1)
     (hasheq) (hasheq) #f fp-kosec-t owm-3rax-t pb-tvt-111
     (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))))
  (define st-kt (make-macro-engine-state))
  (define ldg-kt (make-resource-ledger inp-kosec-t))
  (define out-kt (step-macro-engine! st-kt inp-kosec-t))
  (define ords-kt (macro-step-output-orders out-kt))
  (define resv-kt (macro-step-output-reservations out-kt))
  (check-false (or (orders-have-sym? ords-kt 'starport)
                   (ormap (lambda (r) (eq? (ledger-request-id (ledger-reservation-req r)) 'starport)) resv-kt))
               "W65-P0-2: Terran 1-1-1 defers Starport while < 6 Marines + 4 Hellions under 3-Rax Reaper")
  (check-false (or (orders-have-sym? ords-kt 'factory-techlab)
                   (ormap (lambda (r) (eq? (ledger-request-id (ledger-reservation-req r)) 'factory-techlab)) resv-kt))
               "W65-P0-2: Terran 1-1-1 defers non-Cyclone FactoryTechLab under 3-Rax Reaper")
  (check-false (or (orders-have-sym? ords-kt 'reaper)
                   (orders-have-sym? ords-kt 'viking-fighter)
                   (orders-have-sym? ords-kt 'medivac))
               "W65-P0-2: Terran suppresses friendly Reaper / Viking / Medivac under 3-Rax Reaper")
  (check-true (orders-have-sym? ords-kt 'bunker)
              "W65-P0-2: >= 3 enemy Reapers breaching Main immediately schedules Main Bunker")
  (check-true (orders-have-sym? ords-kt 'barracks)
              "W65-P0-2: Terran accelerates 2nd Barracks (<= 3:15) under 3-Rax Reaper")
  (check-true (orders-have-sym? ords-kt 'factory-reactor)
              "W65-P0-2: Terran accelerates Factory Reactor once Hellion #1 stands under 3-Rax Reaper")
  (void ldg-kt)

  (for* ([reapers '(0 1 2)] [marines '(0 6)])
    (define marine-opening
      (struct-copy macro-step-input inp-kosec-t
                   [perception #f]
                   [minerals 750] [gas 300]
                   [owm (struct-copy opponent-world-summary owm-3rax-t
                                     [known-unit-counts (hasheq 'marine marines 'reaper reapers)])]))
    (define orders
      (macro-step-output-orders (step-macro-engine! (make-macro-engine-state) marine-opening)))
    (check-equal? (orders-have-sym? orders 'factory-reactor) (>= reapers 2))
    (check-equal? (orders-have-sym? orders 'factory-techlab) (< reapers 2)))

  ;; Positive control: once >= 6 Marines + >= 4 Hellions (or >= 1 Cyclone) stand, Starport unlocks!
  (define fp-kosec-t-stab
    (build-frame-perception
     4050
     (append (list (mk-fp-unit 65001 'scv 32.0 32.0))
             (for/list ([i (in-range 6)]) (mk-fp-unit (+ 65020 i) 'marine (+ 34.0 (* 0.4 i)) 32.0))
             (for/list ([i (in-range 4)]) (mk-fp-unit (+ 65030 i) 'hellion (+ 36.0 (* 0.5 i)) 33.0 #:hp 90.0 #:max-hp 90.0)))
     (list (mk-fp-unit 65010 'orbital-command 32.0 32.0 #:hp 1500.0 #:max-hp 1500.0)
           (mk-fp-unit 65011 'supply-depot 36.0 32.0 #:hp 400.0 #:max-hp 400.0)
           (mk-fp-unit 65012 'barracks 38.0 34.0 #:hp 1000.0 #:max-hp 1000.0)
           (mk-fp-unit 65013 'factory 36.0 36.0 #:hp 1250.0 #:max-hp 1250.0)
           (mk-fp-unit 65014 'bunker 34.0 34.0 #:hp 400.0 #:max-hp 400.0))
     (list (mk-fp-unit 65090 'reaper 80.0 32.0 #:hp 60.0 #:max-hp 60.0)
           (mk-fp-unit 65091 'reaper 81.0 32.0 #:hp 60.0 #:max-hp 60.0)
           (mk-fp-unit 65092 'reaper 82.0 32.0 #:hp 60.0 #:max-hp 60.0))
     '()
     #:race 'Terran #:minerals 420 #:vespene 140 #:supply-used 38 #:supply-cap 55))
  (define inp-kt-stab
    (struct-copy macro-step-input inp-kosec-t
                 [supply-used 38]
                 [supply-cap 55]
                 [unit-counts (hasheq 'scv 20 'marine 6 'hellion 4)]
                 [ready-bldg-counts (hasheq 'orbital-command 1 'supply-depot 4 'refinery 2 'barracks 2 'factory 1 'bunker 1)]
                 [total-bldg-counts (hasheq 'orbital-command 1 'supply-depot 4 'refinery 2 'barracks 2 'factory 1 'bunker 1)]
                 [produced-unit-counts (hasheq 'reaper 1 'marine 6 'hellion 4)]
                 [perception fp-kosec-t-stab]))
  (define out-kt-stab (step-macro-engine! (make-macro-engine-state) inp-kt-stab))
  (check-true (orders-have-sym? (macro-step-output-orders out-kt-stab) 'starport)
              "W65-P0-2 positive control: Terran unblocks Starport once >= 6 Marines + >= 4 Hellions stand"))

(test-case "W65-P0-2 (#5188737): Protoss schedules Main mineral-line Shield Battery & Stalkers while deferring greedy Nexus/Stargate under >= 3 early Reapers"
  (define pb-pvt-sg
    (bo-playbook
     'test-pvt-sg-w65 'PvT 'Protoss "PvT Stargate Expand" 'macro-3base "test"
     (list (bo-step 0 'expand 'nexus 2 'live-or-in-progress
                    (bo-trigger 'supply 20 #f #f) '() 'worker
                    (bo-directives #f 0 #f 'natural #f #f))
           (bo-step 1 'build 'stargate 1 'live-or-in-progress
                    (bo-trigger 'milestone-ready 1 'cybernetics-core #f) '(cybernetics-core) 'worker
                    (bo-directives #f 0 #f 'main #f #f)))
     (bo-energy-hints '() #f 'immediate 0.0 'inject-first-then-creep)
     '()
     (bo-handoff-spec '(>= supply 44) (hasheq 'stalker 0.60 'adept 0.25 'void-ray 0.15)
                      '(stargate) '(warp-gate-research) #f 0.0 3)
     #f))
  (define fp-kosec-p
    (build-frame-perception
     4150
     (list (mk-fp-unit 65101 'probe 32.0 32.0 #:hp 20.0 #:max-hp 20.0 #:shield 20.0 #:max-shield 20.0)
           (mk-fp-unit 65102 'stalker 35.0 32.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0))
     (list (mk-fp-unit 65110 'nexus 32.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 65111 'pylon 35.0 34.0 #:hp 200.0 #:max-hp 200.0 #:shield 200.0 #:max-shield 200.0)
           (mk-fp-unit 65112 'gateway 37.0 34.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0)
           (mk-fp-unit 65113 'cybernetics-core 36.0 36.0 #:hp 550.0 #:max-hp 550.0 #:shield 550.0 #:max-shield 550.0))
     (list (mk-fp-unit 65190 'reaper 38.0 32.0 #:hp 60.0 #:max-hp 60.0)
           (mk-fp-unit 65191 'reaper 39.0 32.0 #:hp 60.0 #:max-hp 60.0)
           (mk-fp-unit 65192 'reaper 40.0 32.0 #:hp 60.0 #:max-hp 60.0))
     '()
     #:race 'Protoss #:minerals 450 #:vespene 180 #:supply-used 26 #:supply-cap 39))
  (define owm-3rax-p
    (opponent-world-summary
     4150 'Terran 1 2 1 18 0 #t #f #f #f
     900 300 400 200 100 0 0 4 400 0 0 4 400 4 3 #f #f #f #f #f 0 0
     (hasheq 'reaper 3) (hasheq 'barracks 3)))
  (define inp-kosec-p
    (macro-step-input
     4150 'Protoss 'Terran 450 180 26 39 0 0 18 4
     (hasheq 'nexus 1 'pylon 3 'assimilator 2 'gateway 1 'cybernetics-core 1)
     (hasheq 'nexus 1 'pylon 3 'assimilator 2 'gateway 1 'cybernetics-core 1)
     (hasheq 'probe 22 'stalker 1)
     (hasheq 'stalker 1)
     '() '()
     (hasheq 'worker 18 'gateway 1 'townhall-any 1)
     (hasheq) (hasheq) #f fp-kosec-p owm-3rax-p pb-pvt-sg
     (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))))
  ;; One Reactor adds production capacity to an early three-Barracks
  ;; opening. Test the scout report before any Reapers reach the base.
  (define scout-frame (SC2-SECONDS->FRAMES 150))
  (define early-rax
    (struct-copy macro-step-input inp-kosec-p
                 [frame scout-frame] [perception #f]
                 [owm (opponent-world-summary
                       scout-frame 'Terran 1 1 1 18 0 #f #f #f #f
                       0 0 0 0 0 0 0 0 0 0 0 0 0 0 3 #f #f #f #f #f 0 0
                       (hasheq) (hasheq 'barracks 3 'barracks-reactor 1))]))
  (define early-orders
    (macro-step-output-orders (step-macro-engine! (make-macro-engine-state) early-rax)))
  (check-true (orders-have-sym? early-orders 'shield-battery))
  (check-true (orders-have-sym? early-orders 'gateway))
  (check-true (orders-have-sym? early-orders 'stalker))
  (check-false (orders-have-sym? early-orders 'stargate))
  (check-false (protoss-early-reaper-rush-active? 'Protoss scout-frame (hasheq) 0 2 0 1))
  (check-false (protoss-early-reaper-rush-active? 'Protoss scout-frame (hasheq) 0 3 1 1))
  (check-false (protoss-early-reaper-rush-active? 'Protoss (SC2-SECONDS->FRAMES 260) (hasheq) 0 3 0 1))
  ;; A scout can lose sight of the first geyser before reaching the second.
  (define scout (make-opponent-world-model 'Terran))
  (define (observe seconds . buildings)
    (step-opponent-world-model!
     scout (hasheq 'frame (SC2-SECONDS->FRAMES seconds) 'enemy-race 'Terran
                   'enemy-buildings buildings 'enemy-units '())))
  (define (structure id type)
    (hasheq 'id id 'type type 'x (+ 90.0 (* 5.0 id)) 'y 90.0 'build-progress 0.6))
  (define first-sweep (list (structure 1 'barracks) (structure 2 'barracks)
                            (structure 3 'refinery)))
  (define other-gas (structure 4 'refinery))
  (check-false (owm-early-two-rax-gas? (apply observe 74 first-sweep)))
  (check-false (owm-early-two-rax-gas? (observe 75 (structure 3 'refinery))))
  (check-true (owm-early-two-rax-gas? (observe 80 other-gas)))
  (define hidden (observe 150))
  (check-true (owm-early-two-rax-gas? hidden))
  (check-equal? (hash-ref (opponent-world-summary-known-unit-counts hidden) 'reaper 0) 0)
  (define gas-orders
    (macro-step-output-orders
     (step-macro-engine! (make-macro-engine-state)
                         (struct-copy macro-step-input early-rax [owm hidden]))))
  (for ([sym '(gateway stalker shield-battery)])
    (check-true (orders-have-sym? gas-orders sym) (symbol->string sym)))
  (for ([sym '(stargate nexus)])
    (check-false (orders-have-sym? gas-orders sym) (symbol->string sym)))
  (check-false (owm-early-two-rax-gas? (observe 151 (structure 5 'factory))))
  (reset-opponent-world-model! scout 'Terran)
  (check-false (owm-early-two-rax-gas? (apply observe 96 other-gas first-sweep)))
  (reset-opponent-world-model! scout 'Terran)
  (check-true (owm-early-two-rax-gas? (apply observe 95 other-gas first-sweep)))
  (check-false (owm-early-two-rax-gas?
                (observe 110 (structure 5 'orbital-command) (structure 11 'command-center))))
  (reset-opponent-world-model! scout 'Terran)
  (check-true (owm-early-two-rax-gas? (apply observe 80 other-gas first-sweep)))
  (reset-opponent-world-model! scout 'Terran)
  (check-false (owm-early-two-rax-gas? scout))
  (check-false (protoss-early-reaper-rush-active? 'Protoss scout-frame (hasheq) 0 2 1 #:early-gas? #t))
  (check-false (protoss-early-reaper-rush-active? 'Protoss scout-frame (hasheq) 0 2 0 0 1 #:early-gas? #t))
  (check-false (protoss-early-reaper-rush-active? 'Protoss (SC2-SECONDS->FRAMES 196)
                                                 (hasheq) 0 2 #:early-gas? #t))
  (check-false (protoss-reaper-rush-expand-blocked? 'Protoss scout-frame
                                                   (hasheq 'stalker 2 'adept 2) 0 2 #:early-gas? #t))
  ;; At 2:44 the first Adept is still training. The 160 mineral bank
  ;; can start a second Gateway or a Battery, but cannot pay for both.
  (define ready-pvt (hasheq 'nexus 2 'pylon 2 'gateway 1 'assimilator 2 'cybernetics-core 1))
  (define busy-gate
    (struct-copy macro-step-input early-rax
                 [frame (SC2-SECONDS->FRAMES 164)]
                 [override-playbook (lookup-default-playbook 'Protoss 'Terran)]
                 [minerals 160] [gas 101] [supply-used 28] [supply-cap 46]
                 [mineral-harvesters 18] [gas-harvesters 6]
                 [ready-bldg-counts ready-pvt] [total-bldg-counts ready-pvt]
                 [unit-counts (hasheq 'probe 24)] [produced-unit-counts (hasheq 'adept 1)]
                 [pending-upgrades '(warp-gate-research)]
                 [open-slots (hasheq 'worker 18 'gateway 0 'townhall-any 0)] [slot-next-free-sec (hasheq 'gateway 1.0)]))
  (define response (step-macro-engine! (make-macro-engine-state) busy-gate))
  (define defense (map macro-order-sym (macro-step-output-orders response)))
  (check-equal? defense '(shield-battery)
                "Start the Battery while the only Gateway is busy")
  (check-equal? (macro-order-placement-directive (car (macro-step-output-orders response))) 'main)
  (check-false (protoss-early-reaper-rush-active? 'Protoss scout-frame (hasheq) 0 3 0 1 1))
  (check-false (protoss-early-reaper-rush-active? 'Protoss scout-frame (hasheq 'stalker 6) 0 3 0 1))
  (define quiet-orders
    (macro-step-output-orders
     (step-macro-engine! (make-macro-engine-state)
                         (struct-copy macro-step-input busy-gate [owm #f]))))
  (check-false (orders-have-sym? quiet-orders 'shield-battery)
               "An unscouted opening does not force a Battery")
  (define out-kp (step-macro-engine! (make-macro-engine-state) inp-kosec-p))
  (define ords-kp (macro-step-output-orders out-kp))
  (define resv-kp (macro-step-output-reservations out-kp))
  (define sb-ord (findf (lambda (o) (eq? (macro-order-sym o) 'shield-battery)) ords-kp))
  (check-not-false sb-ord
                   "W65-P0-2: Protoss immediately schedules Main mineral-line Shield Battery under >= 3 early Reapers")
  (check-equal? (macro-order-placement-directive sb-ord) 'main)
  (define unbooked
    (step-macro-engine! (make-macro-engine-state)
                        (struct-copy macro-step-input inp-kosec-p [override-playbook #f])))
  (check-equal? (for/list ([o (in-list (macro-step-output-orders unbooked))]
                           #:when (eq? (macro-order-reason o) 'reaper-rush-main-battery))
                  (macro-order-placement-directive o))
                '(main))
  (check-true (orders-have-sym? ords-kp 'stalker)
              "W65-P0-2: Protoss trains Stalker defense immediately under >= 3 early Reapers")
  (check-false (or (orders-have-sym? ords-kp 'nexus)
                   (ormap (lambda (r) (eq? (ledger-request-id (ledger-reservation-req r)) 'nexus)) resv-kp))
               "W65-P0-2: Protoss defers greedy Nexus expand until >= 6 Stalkers/Adepts stand vs >= 3 Reapers")
  (check-false (or (orders-have-sym? ords-kp 'stargate)
                   (ormap (lambda (r) (eq? (ledger-request-id (ledger-reservation-req r)) 'stargate)) resv-kp))
               "W65-P0-2: Protoss defers unguarded Stargate greed until >= 6 Stalkers/Adepts stand vs >= 3 Reapers"))

(test-case "A main Battery covers the mining route even with a powered natural"
  ;; Replay 7ba661d054ae. Use tracker buildings and minerals on synthetic terrain.
  (define grid
    (hash 'width 180 'height 180 'pathing-ref (lambda (x y) 1)
          'placement-ref (lambda (x y) 1) 'height-ref (lambda (x y) (if (< x 53) 160 112))))
  (define patches
    (for/list ([x '(30 31 31 31 32 35 37 38)] [y '(33 30 32 34 29 28 27 28)] [i (in-naturals 20)])
      (mk-fp-unit i 'mineral-field x (+ y 0.5))))
  (define (place ex dir #:power [power 1.0] #:extra [extra '()])
    (define buildings
      (list (mk-fp-unit 1 'nexus 37.5 34.5) (mk-fp-unit 2 'pylon 41.0 44.0 #:bp power)
            (mk-fp-unit 3 'gateway 46.5 42.5) (mk-fp-unit 4 'nexus 65.5 30.5)
            (mk-fp-unit 5 'pylon 72.0 36.0) (mk-fp-unit 6 'cybernetics-core 35.5 45.5)
            (mk-fp-unit 7 'twilight-council 41.5 48.5) (mk-fp-unit 8 'assimilator 30.5 37.5)
            (mk-fp-unit 9 'assimilator 41.5 27.5)))
    (define-values (x y)
      (solve-pro-simcity-layout-placement
       'shield-battery 'Protoss 37.5 34.5 65.5 30.5
       #:enemy-x ex #:enemy-y 145.5 #:enemy-race 'Terran #:map-grids grid
       #:ally-bldgs (append buildings extra) #:mineral-patches patches #:placement-dir dir))
    (cons x y))
  (define (distance pt x y)
    (sqrt (+ (sqr (- (car pt) x)) (sqr (- (cdr pt) y)))))
  (for* ([ex '(37.5 130.5)] [extra (list '() (list (mk-fp-unit 10 'shield-battery 70.0 34.0)))])
    (define p (place ex 'main #:extra extra))
    (check-true (<= (distance p 41.0 44.0) 6.45))
    (check-true (<= (distance p 37.5 34.5) 5.0))
    (check-equal? (place ex 'main #:power 0.4 #:extra extra) (cons #f #f)))
  (define rear (place 37.5 'main #:extra (list (mk-fp-unit 11 'pylon 28.0 34.0))))
  (check-true (<= (distance rear 33.0 30.875) 7.0))
  (for ([dir '(natural auto)])
    (check-true (<= (distance (place 130.5 dir) 65.5 30.5) 9.0))))

;; =============================================================================
;; Wave 66 Lane W66-P0-2: vc Premature-Bailout Horizon + Post-Commit Hold + Live
;; Playbook Rotation Tests
;; =============================================================================
(test-case "A lone Reaper at a nearly finished natural should draw local defense and preserve the Roach timing"
  (define (new-game)
    (make-live-bot-runtime #:race 'Zerg #:cheese-mode? #t
                           #:cheese-profile 'zvt-26d-roach-ravager-bust))
  (define (opening f enemies #:proxy? [proxy? #f] #:nat? [nat? #t])
    (define (unit id type x y [progress 1.0])
      (mk-fp-unit id type x y #:bp progress))
    (hasheq 'frame f 'race 'Zerg 'enemy-race 'Terran
            'base-x 33.0 'base-y 138.0 'natural-x 31.0 'natural-y 113.0
            'enemy-x 142.0 'enemy-y 33.0 'enemy-natural-x 144.0 'enemy-natural-y 58.0
            'minerals 230 'gas 85 'supply-used 21 'supply-cap 30
            'ally-buildings
            (append (list (unit 1 'hatchery 33.0 138.0) (unit 2 'spawning-pool 30.0 134.0)
                          (unit 3 'extractor 26.0 135.0))
                    (if nat? (list (unit 4 'hatchery 31.0 113.0 (if (< f 3142) 0.98 1.0))) '()))
            'ally-units
            (append (for/list ([i (in-range 21)])
                      (unit (+ 30 i) 'drone (+ 31.0 (* 0.3 i)) 140.0))
                    (list (unit 10 'overlord 138.0 40.0) (unit 11 'overlord 60.0 120.0)
                          (unit 12 'larva 32.0 137.0) (unit 13 'larva 34.0 137.0)))
            'mineral-patches
            (for/list ([i (in-range 8)])
              (hasheq 'id (+ 200 i) 'type 'mineral-field 'x (+ 31.0 (* 0.8 i))
                      'y 143.0 'minerals 1500))
            'enemy-buildings
            (append (list (unit 70 'orbital-command 142.0 33.0)
                          (unit 71 'barracks 131.0 47.0) (unit 72 'refinery 149.0 36.0))
                    (if proxy? (list (unit 73 'bunker 34.0 110.0)) '()))
            'enemy-units
            (for/list ([sym enemies] [i (in-naturals)])
              (unit (+ 80 i) sym (+ 32.0 (* 0.5 i)) 108.0))))
  (define (start)
    (define rt (new-game))
    (void (step-live-bot-runtime! rt (opening 3080 '())))
    rt)
  (define rt (start))
  (define actions
    (hash-ref (step-live-bot-runtime! rt (opening 3120 '(reaper))) 'actions))
  (check-equal? (rt-cheese-phase rt) 'build)
  (for ([target '(queen zergling)])
    (check-true (for/or ([a actions])
                  (and (eq? (car a) 'train-unit) (eq? (caddr a) target)))
                (format "Defend the natural with ~a" target)))
  (void (step-live-bot-runtime! rt (opening 3152 '(reaper))))
  (void (step-live-bot-runtime! rt (opening 3600 '())))
  (check-equal? (rt-cheese-phase rt) 'build)
  (define ready (opening 6000 '()))
  (define wave
    (append (for/list ([i (in-range 8)]) (mk-fp-unit (+ 300 i) 'roach (+ 45.0 i) 100.0))
            (for/list ([i (in-range 4)]) (mk-fp-unit (+ 320 i) 'ravager (+ 45.0 i) 101.0))))
  (void (step-live-bot-runtime!
         rt (hash-set* ready
                       'supply-used 49 'supply-cap 62
                       'ally-units (append wave (hash-ref ready 'ally-units))
                       'ally-buildings (cons (mk-fp-unit 350 'roach-warren 35.0 139.0)
                                             (hash-ref ready 'ally-buildings)))))
  (check-equal? (rt-cheese-phase rt) 'commit)
  (for ([danger (list (opening 3120 '(reaper reaper))
                      (opening 3120 '(reaper) #:proxy? #t)
                      (opening 3120 '(reaper) #:nat? #f)
                      (opening 3120 (make-list 8 'scv)))])
    (define threatened (start))
    (void (step-live-bot-runtime! threatened danger))
    (check-equal? (rt-cheese-phase threatened) 'fallback)))

(test-case "A Phoenix scouting a defended natural cannot recall the committed Roach attack"
  (define (phase incoming #:cover? [cover? #t] #:spore [spore #f])
    (define rt (make-live-bot-runtime #:race 'Zerg #:cheese-mode? #t
                                      #:cheese-profile 'zvp-19d-speedling-roach-ravager))
    (define (group id type n x)
      (for/list ([i (in-range n)]) (mk-fp-unit (+ id i) type (+ x (modulo i 5)) 32.0)))
    (define obs
      (hash 'race 'Zerg 'enemy-race 'Protoss 'base-x 32.0 'base-y 32.0
            'natural-x 56.0 'natural-y 32.0 'enemy-x 145.0 'enemy-y 145.0
            'minerals 100 'gas 40 'supply-used 47 'supply-cap 52
            'mineral-harvesters 16 'gas-harvesters 3 'researched-upgrades '(metabolic-boost)
            'ally-buildings (list (mk-fp-unit 1 'hatchery 32.0 32.0) (mk-fp-unit 2 'hatchery 56.0 32.0)
                                  (mk-fp-unit 3 'spawning-pool 37.0 32.0) (mk-fp-unit 4 'roach-warren 39.0 32.0)
                                  (mk-fp-unit 5 'extractor 28.0 32.0))
            'ally-units (append (group 100 'drone 19 32.0) (group 200 'zergling 12 94.0)
                                (group 300 'roach 6 91.0) (group 400 'ravager 2 90.0)
                                (group 500 'overlord 4 35.0) (group 600 'queen 2 (if cover? 55.0 32.0)))
            'enemy-buildings (list (mk-fp-unit 700 'nexus 145.0 145.0)
                                   (mk-fp-unit 701 'nexus 130.0 137.0))))
    (define base (if spore (hash-update obs 'ally-buildings (lambda (bs) (cons spore bs))) obs))
    (for ([f '(4800 4928 5300)])
      (void (step-live-bot-runtime! rt (hash-set* base 'frame f 'enemy-units '()))))
    (check-equal? (rt-cheese-phase rt) 'commit)
    (define last-line
      (for/last ([f '(5412 5416 5424 5456)])
        (define result (step-live-bot-runtime! rt (hash-set* base 'frame f 'enemy-units incoming)))
        (hash-ref (hash-ref result 'telemetry) 'state-log-line)))
    (when (eq? (rt-cheese-phase rt) 'fallback)
      (check-true (string-contains? last-line " fallback=defend-rush") last-line))
    (when (eq? (rt-cheese-phase rt) 'commit)
      (check-equal? (macro-engine-state-last-posture (rt-macro-engine-state rt)) 'cheese-commit))
    (rt-cheese-phase rt))
  (define scout (mk-fp-unit 800 'phoenix 57.0 32.0))
  (check-equal? (phase '()) 'commit)
  (check-equal? (phase (list scout)) 'commit)
  (check-equal? (phase (list (hash-set scout 'x 80.0))) 'commit)
  (define spore (mk-fp-unit 803 'spore-crawler 53.0 32.0))
  (check-equal? (phase (list scout) #:cover? #f #:spore spore) 'commit)
  (check-equal? (phase (list scout) #:cover? #f #:spore (hash-set spore 'build-progress 0.4)) 'fallback)
  (check-equal? (phase (list scout) #:cover? #f) 'fallback)
  (check-equal? (phase (list scout (mk-fp-unit 804 'phoenix 58.0 32.0))) 'fallback)
  (check-equal? (phase (list scout (mk-fp-unit 801 'stalker 58.0 32.0))) 'fallback)
  (check-equal? (phase (list (mk-fp-unit 802 'oracle 57.0 32.0))) 'fallback))

(test-case "ZvP can morph from the first four Roaches without spending beyond the bank"
  (define (wave-morphs gas bank)
    (define rt
      (make-live-bot-runtime #:race 'Zerg #:cheese-mode? #t
                             #:cheese-profile 'zvp-19d-speedling-roach-ravager))
    (define (group start type count y)
      (for/list ([i (in-range count)]) (mk-fp-unit (+ start i) type (+ 32.0 (modulo i 6)) y)))
    (define troops (append (group 100 'drone 19 33.0) (group 200 'zergling 10 35.0)
                           (group 300 'roach 4 36.0) (group 400 'queen 2 34.0)
                           (group 500 'overlord 4 35.0) (group 600 'larva 3 34.0)))
    (define obs
      (hash 'race 'Zerg 'enemy-race 'Protoss 'base-x 32.0 'base-y 32.0
            'natural-x 56.0 'natural-y 32.0 'enemy-x 145.0 'enemy-y 145.0
            'minerals bank 'gas gas 'supply-used 36 'supply-cap 44
            'mineral-harvesters 16 'gas-harvesters 3 'larva 3
            'researched-upgrades '(metabolic-boost)
            'ally-buildings (list (mk-fp-unit 1 'hatchery 32.0 32.0) (mk-fp-unit 2 'hatchery 56.0 32.0)
                                  (mk-fp-unit 3 'spawning-pool 37.0 32.0) (mk-fp-unit 4 'roach-warren 39.0 32.0)
                                  (mk-fp-unit 5 'extractor 28.0 32.0))
            'ally-units troops 'enemy-buildings (list (mk-fp-unit 700 'nexus 145.0 145.0)) 'enemy-units '()))
    (for*/first ([f (in-range (SC2-SECONDS->FRAMES 194) (SC2-SECONDS->FRAMES 195) 4)]
                [cmd (in-list (fairplay-step-result-wire-unit-commands
                               (hash-ref (step-live-bot-runtime! rt (hash-set obs 'frame f)) 'fairplay-step-result)))]
                #:when (= 2330 (fairplay-unit-cmd-ability-id cmd)))
      (fairplay-unit-cmd-unit-tags cmd)))
  (check-false (wave-morphs 74 100))
  (for ([gas '(93 161 161)] [bank '(100 45 100)] [expected '(1 1 2)])
    (define parents (wave-morphs gas bank))
    (check-not-false parents)
    (check-equal? (length (remove-duplicates parents)) expected)
    (for ([id (in-list parents)]) (check-true (<= 300 id 303)))))

(test-case "W66-P0-2: zvt-26d-roach-ravager-bust survives past 255s (multi-tick), enters 'commit on Ravager wave, and graduates cleanly past spec-hit-min-sec+40s"
  (define rt-z26 (make-live-bot-runtime #:race 'Zerg #:cheese-mode? #t #:cheese-profile 'zvt-26d-roach-ravager-bust))
  (define mps-z26
    (for/list ([i (in-range 8)])
      (hash 'id (+ 86600 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
  (define z-bldgs
    (list (hash 'id 86610 'type 'hatchery 'x 34.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
          (hash 'id 86611 'type 'hatchery 'x 60.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
          (hash 'id 86612 'type 'spawning-pool 'x 37.0 'y 36.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
          (hash 'id 86613 'type 'roach-warren 'x 39.0 'y 36.0 'hp 850 'max-hp 850 'build-progress 1.0)
          (hash 'id 86614 'type 'extractor 'x 30.0 'y 36.0 'hp 500 'max-hp 500 'build-progress 1.0
                'vespene-contents 1800 'assigned-harvesters 3 'ideal-harvesters 3)))
  (define z-drones
    (for/list ([i (in-range 26)])
      (hash 'id (+ 86620 i) 'type 'drone 'x (+ 31.0 (* 0.25 i)) 'y 32.0 'hp 40 'max-hp 40)))
  (define z-roaches-8
    (for/list ([i (in-range 8)])
      (hash 'id (+ 86650 i) 'type 'roach 'x (+ 75.0 (* 0.5 i)) 'y 75.0 'hp 145 'max-hp 145)))
  (define z-wave-commit
    (append
     (for/list ([i (in-range 10)])
       (hash 'id (+ 86650 i) 'type 'roach 'x (+ 100.0 (* 0.5 i)) 'y 100.0 'hp 145 'max-hp 145))
     (for/list ([i (in-range 4)])
       (hash 'id (+ 86670 i) 'type 'ravager 'x (+ 102.0 (* 0.5 i)) 'y 102.0 'hp 120 'max-hp 120))))
  (define e-t2b-bldgs
    (list (hash 'id 86680 'type 'orbital-command 'x 160.0 'y 160.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
          (hash 'id 86681 'type 'command-center 'x 138.0 'y 152.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
          (hash 'id 86682 'type 'bunker 'x 135.0 'y 148.0 'hp 400 'max-hp 400 'build-progress 1.0)
          (hash 'id 86683 'type 'factory 'x 156.0 'y 156.0 'hp 1250 'max-hp 1250 'build-progress 1.0)))
  (define e-t2b-units
    (list (hash 'id 86690 'type 'marine 'x 136.0 'y 149.0 'hp 45 'max-hp 45)
          (hash 'id 86691 'type 'marine 'x 137.0 'y 149.0 'hp 45 'max-hp 45)
          (hash 'id 86692 'type 'marauder 'x 136.0 'y 148.0 'hp 125 'max-hp 125)))
  ;; Multi-tick through 255s (f=5712, 5720, 5740): MUST stay active in 'build (NOT abort at 255s!)
  (for ([f '(5200 5712 5720 5740)])
    (void (step-live-bot-runtime!
           rt-z26
           (hash 'frame f 'race 'Zerg 'enemy-race 'Terran
                 'minerals 280 'gas 120 'supply-used 48 'supply-cap 58
                 'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'enemy-estimated-workers 30
                 'ally-buildings z-bldgs 'ally-units (append z-drones z-roaches-8)
                 'enemy-buildings e-t2b-bldgs 'enemy-units e-t2b-units
                 'mineral-patches mps-z26))))
  (check-equal? (rt-cheese-phase rt-z26) 'build
                "W66-P0-2: zvt-26d must survive past 255s (f=5712..5740) across multi-tick runtime+bo-executor")
  ;; At 285s (f=6384): 10 Roaches + 4 Ravagers (32 sup) -> enters 'commit and holds >= 35s post-commit!
  (for ([f '(6384 6400 6944)]) ; 285s commit -> 310s (25s post-commit < 35s)
    (void (step-live-bot-runtime!
           rt-z26
           (hash 'frame f 'race 'Zerg 'enemy-race 'Terran
                 'minerals 260 'gas 80 'supply-used 60 'supply-cap 66
                 'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'enemy-estimated-workers 32
                 'ally-buildings z-bldgs 'ally-units (append z-drones z-wave-commit)
                 'enemy-buildings e-t2b-bldgs 'enemy-units e-t2b-units
                 'mineral-patches mps-z26))))
  (check-equal? (rt-cheese-phase rt-z26) 'commit
                "W66-P0-2: zvt-26d must enter 'commit with Ravager wave and hold >= 35s post-commit"))

(test-case "W66-P0-2: pvt-proxy-stargate-voidray survives past 225s into Void Ray #1 spawn and holds >= 35s post-commit"
  (define rt-vr (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvt-proxy-stargate-voidray))
  (define mps-vr
    (for/list ([i (in-range 8)])
      (hash 'id (+ 86700 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
  (define p-bldgs
    (list (hash 'id 86710 'type 'nexus 'x 34.0 'y 32.0 'hp 1000 'max-hp 1000 'shield 1000 'max-shield 1000 'build-progress 1.0)
          (hash 'id 86711 'type 'pylon 'x 39.0 'y 36.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
          (hash 'id 86712 'type 'gateway 'x 42.0 'y 36.0 'hp 500 'max-hp 500 'shield 500 'max-shield 500 'build-progress 1.0)
          (hash 'id 86713 'type 'cybernetics-core 'x 37.0 'y 40.0 'hp 550 'max-hp 550 'shield 550 'max-shield 550 'build-progress 1.0)
          (hash 'id 86714 'type 'pylon 'x 112.0 'y 112.0 'hp 200 'max-hp 200 'shield 200 'max-shield 200 'build-progress 1.0)
          (hash 'id 86715 'type 'stargate 'x 115.0 'y 112.0 'hp 600 'max-hp 600 'shield 600 'max-shield 600 'build-progress 1.0)))
  (define p-probes
    (for/list ([i (in-range 20)])
      (hash 'id (+ 86720 i) 'type 'probe 'x (+ 31.0 (* 0.25 i)) 'y 32.0 'hp 20 'max-hp 20 'shield 20 'max-shield 20)))
  (define p-stalkers-3
    (for/list ([i (in-range 3)])
      (hash 'id (+ 86750 i) 'type 'stalker 'x (+ 114.0 (* 0.5 i)) 'y 114.0 'hp 80 'max-hp 80 'shield 80 'max-shield 80)))
  (define p-vr-wave
    (cons (hash 'id 86760 'type 'void-ray 'x 116.0 'y 116.0 'hp 150 'max-hp 150 'shield 100 'max-shield 100)
          p-stalkers-3))
  (define e-bldgs
    (list (hash 'id 86780 'type 'orbital-command 'x 160.0 'y 160.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
          (hash 'id 86781 'type 'command-center 'x 138.0 'y 152.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
          (hash 'id 86782 'type 'bunker 'x 135.0 'y 148.0 'hp 400 'max-hp 400 'build-progress 1.0)))
  (define e-units
    (list (hash 'id 86790 'type 'marine 'x 136.0 'y 149.0 'hp 45 'max-hp 45)
          (hash 'id 86791 'type 'marine 'x 137.0 'y 149.0 'hp 45 'max-hp 45)))
  ;; A queued Void Ray counts toward the production goal before it
  ;; can fight. Compare a completed attack with a stalled production queue.
  (define queued
    (hash 'race 'Protoss 'enemy-race 'Terran 'minerals 115 'gas 117
          'supply-used 35 'supply-cap 39
          'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
          'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
          'ally-buildings (for/list ([b (in-list p-bldgs)])
                            (if (eq? (hash-ref b 'type) 'stargate)
                                (hash-set* b 'order-ability-id 950 'order-count 1) b))
          'ally-units (append p-probes p-stalkers-3)
          'enemy-buildings e-bldgs 'enemy-units e-units 'mineral-patches mps-vr))
  (for ([finishes? '(#t #f)])
    (define rt (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvt-proxy-stargate-voidray))
    (for ([f '(4624 4628 5040 5152 5200 5596)])
      (void (step-live-bot-runtime! rt (hash-set queued 'frame f)))
      (check-false (hash-ref (rt-cheese-state rt) 'sig-unit-spawned? #f))
      (check-equal? (rt-cheese-phase rt) 'build))
    (define final-obs (if finishes?
                          (hash-set* queued 'ally-buildings p-bldgs 'ally-units (append p-probes p-vr-wave))
                          queued))
    (for ([f '(5600 5712 6000)])
      (void (step-live-bot-runtime! rt (hash-set final-obs 'frame f))))
    (if finishes?
        (check-equal? (rt-cheese-phase rt) 'commit)
        (check-not-false (memq (rt-cheese-phase rt) '(follow-up fallback)))))
  ;; Through 225s (f=5040) and 236s (f=5286) BEFORE Void Ray #1 finishes: MUST stay in 'build!
  (for ([f '(5040 5056 5286)])
    (void (step-live-bot-runtime!
           rt-vr
           (hash 'frame f 'race 'Protoss 'enemy-race 'Terran
                 'minerals 220 'gas 120 'supply-used 28 'supply-cap 39
                 'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'ally-buildings p-bldgs 'ally-units (append p-probes p-stalkers-3)
                 'enemy-buildings e-bldgs 'enemy-units e-units
                 'mineral-patches mps-vr))))
  (check-equal? (rt-cheese-phase rt-vr) 'build
                "W66-P0-2: pvt-proxy-stargate-voidray must survive past 225s (f=5040..5286) before Void Ray #1 finishes")
  ;; At 240s (f=5376): Void Ray #1 spawns -> enters 'commit and holds through 265s (25s post-commit < 35s)!
  (for ([f '(5376 5400 5936)])
    (void (step-live-bot-runtime!
           rt-vr
           (hash 'frame f 'race 'Protoss 'enemy-race 'Terran
                 'minerals 240 'gas 100 'supply-used 32 'supply-cap 39
                 'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'ally-buildings p-bldgs 'ally-units (append p-probes p-vr-wave)
                 'enemy-buildings e-bldgs 'enemy-units e-units
                 'mineral-patches mps-vr))))
  (check-equal? (rt-cheese-phase rt-vr) 'commit
                "W66-P0-2: pvt-proxy-stargate-voidray must enter 'commit when Void Ray #1 spawns and hold >= 35s post-commit"))

(test-case "W66-P0-2: tvt-proxy-2rax-reaper holds >= 35s post-commit after 180s commit, but aborts promptly on home breach or wiped attack force"
  (define mps-rep
    (for/list ([i (in-range 8)])
      (hash 'id (+ 86800 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
  (define t-bldgs
    (list (hash 'id 86810 'type 'orbital-command 'x 34.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
          (hash 'id 86811 'type 'supply-depot 'x 40.0 'y 34.0 'hp 400 'max-hp 400 'build-progress 1.0)
          (hash 'id 86812 'type 'barracks 'x 112.0 'y 112.0 'hp 1000 'max-hp 1000 'build-progress 1.0)
          (hash 'id 86813 'type 'barracks 'x 116.0 'y 112.0 'hp 1000 'max-hp 1000 'build-progress 1.0)))
  (define t-scvs
    (for/list ([i (in-range 16)])
      (hash 'id (+ 86820 i) 'type 'scv 'x (+ 31.0 (* 0.25 i)) 'y 32.0 'hp 45 'max-hp 45)))
  (define t-reapers-4
    (for/list ([i (in-range 4)])
      (hash 'id (+ 86850 i) 'type 'reaper 'x (+ 132.0 (* 0.5 i)) 'y 144.0 'hp 60 'max-hp 60)))
  (define e-bldgs
    (list (hash 'id 86880 'type 'orbital-command 'x 160.0 'y 160.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
          (hash 'id 86881 'type 'command-center 'x 138.0 'y 152.0 'hp 1500 'max-hp 1500 'build-progress 1.0)
          (hash 'id 86882 'type 'barracks 'x 144.0 'y 150.0 'hp 1000 'max-hp 1000 'build-progress 1.0)))
  (define e-units
    (list (hash 'id 86890 'type 'marine 'x 140.0 'y 150.0 'hp 45 'max-hp 45)
          (hash 'id 86891 'type 'marine 'x 141.0 'y 150.0 'hp 45 'max-hp 45)
          (hash 'id 86892 'type 'marine 'x 142.0 'y 150.0 'hp 45 'max-hp 45)))
  ;; (a) Commits at 180.0s (f=4032) and holds through 185s (f=4144) & 205s (f=4592, 25s post-commit < 35s),
  ;;     then graduates cleanly at 218s (f=4883, 38s post-commit >= 35s)!
  (define rt-rep (make-live-bot-runtime #:race 'Terran #:cheese-mode? #t #:cheese-profile 'tvt-proxy-2rax-reaper))
  (for ([f '(4032 4048 4144 4592)])
    (void (step-live-bot-runtime!
           rt-rep
           (hash 'frame f 'race 'Terran 'enemy-race 'Terran
                 'minerals 220 'gas 75 'supply-used 22 'supply-cap 31
                 'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
                 'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
                 'own-total-resources-lost 100 'enemy-total-resources-lost 50
                 'ally-buildings t-bldgs 'ally-units (append t-scvs t-reapers-4)
                 'enemy-buildings e-bldgs 'enemy-units e-units
                 'mineral-patches mps-rep))))
  (check-equal? (rt-cheese-phase rt-rep) 'commit
                "W66-P0-2: tvt-proxy-2rax-reaper must hold 'commit for >= 35s post-commit (180s..205s)")
  (void (step-live-bot-runtime!
         rt-rep
         (hash 'frame 4883 'race 'Terran 'enemy-race 'Terran
               'minerals 350 'gas 75 'supply-used 22 'supply-cap 31
               'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
               'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
               'own-total-resources-lost 150 'enemy-total-resources-lost 50
               'ally-buildings t-bldgs 'ally-units (append t-scvs t-reapers-4)
               'enemy-buildings e-bldgs 'enemy-units e-units
               'mineral-patches mps-rep)))
  (check-equal? (rt-cheese-phase rt-rep) 'follow-up
                "W66-P0-2: tvt-proxy-2rax-reaper graduates cleanly to 'follow-up once post-commit-sec >= 35s")

  ;; (b) Converse: wiped attack force (0 surviving Reapers) bypasses 35s hold and graduates immediately!
  (define rt-wiped (make-live-bot-runtime #:race 'Terran #:cheese-mode? #t #:cheese-profile 'tvt-proxy-2rax-reaper))
  (void (step-live-bot-runtime!
         rt-wiped
         (hash 'frame 4032 'race 'Terran 'enemy-race 'Terran
               'minerals 220 'gas 75 'supply-used 22 'supply-cap 31
               'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
               'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
               'ally-buildings t-bldgs 'ally-units (append t-scvs t-reapers-4)
               'enemy-buildings e-bldgs 'enemy-units e-units
               'mineral-patches mps-rep)))
  (check-equal? (rt-cheese-phase rt-wiped) 'commit)
  (void (step-live-bot-runtime!
         rt-wiped
         (hash 'frame 4144 'race 'Terran 'enemy-race 'Terran
               'minerals 300 'gas 75 'supply-used 16 'supply-cap 31
               'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0
               'enemy-x 160.0 'enemy-y 160.0 'enemy-natural-x 138.0 'enemy-natural-y 152.0
               'own-total-resources-lost 400 'enemy-total-resources-lost 50
               'ally-buildings t-bldgs 'ally-units t-scvs
               'enemy-buildings e-bldgs 'enemy-units e-units
               'mineral-patches mps-rep)))
  (check-equal? (rt-cheese-phase rt-wiped) 'follow-up
                "W66-P0-2 converse: wiped attack force bypasses 35s post-commit hold and graduates immediately"))

(test-case "W66-P0-2: Live vc playbook seed rotation varies across matches when seed=0/'auto while staying pinned per-match and deterministic for explicit non-zero seeds"
  (define mps-rot
    (for/list ([i (in-range 8)])
      (hash 'id (+ 86900 i) 'type 'mineral-field 'x (+ 25.0 (* 0.8 i)) 'y 32.0 'minerals 1500)))
  (define t-bldg (list (hash 'id 86910 'type 'command-center 'x 34.0 'y 32.0 'hp 1500 'max-hp 1500 'build-progress 1.0)))
  (define t-scv (list (hash 'id 86920 'type 'scv 'x 31.0 'y 32.0 'hp 45 'max-hp 45)))
  ;; Across 12 varied (opponent-id, map-name, base-xy, match-seed-minute) matches with default seed=0,
  ;; TvT 'auto must select BOTH pool entries (non-degenerate rotation!)
  (define tvt-picked (mutable-set))
  (for ([idx (in-range 12)])
    (define rt-rot (make-live-bot-runtime #:race 'Terran #:cheese-mode? #t #:cheese-profile 'auto))
    (void (step-live-bot-runtime!
           rt-rot
           (hash 'frame 0 'race 'Terran 'enemy-race 'Terran
                 'opponent-id (format "Bot~a" idx)
                 'map-name (if (even? idx) "TorchesAIE" "MagannathaAIE")
                 'match-seed-minute (+ 29000000 idx)
                 'minerals 50 'gas 0 'supply-used 12 'supply-cap 15
                 'base-x (if (even? idx) 34.0 158.0) 'base-y 32.0
                 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
                 'ally-buildings t-bldg 'ally-units t-scv 'enemy-units '()
                 'mineral-patches mps-rot)))
    (define spec0 (rt-cheese-active-spec rt-rot))
    (check-not-false spec0)
    (define pid0 (cheese-build-spec-id spec0))
    (set-add! tvt-picked pid0)
    ;; Stability within the same match even if match-seed-minute advances on a later frame:
    (void (step-live-bot-runtime!
           rt-rot
           (hash 'frame 448 'race 'Terran 'enemy-race 'Terran
                 'opponent-id (format "Bot~a" idx)
                 'map-name (if (even? idx) "TorchesAIE" "MagannathaAIE")
                 'match-seed-minute (+ 29000099 idx)
                 'minerals 100 'gas 0 'supply-used 13 'supply-cap 15
                 'base-x (if (even? idx) 34.0 158.0) 'base-y 32.0
                 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
                 'ally-buildings t-bldg 'ally-units t-scv 'enemy-units '()
                 'mineral-patches mps-rot)))
    (check-equal? (cheese-build-spec-id (rt-cheese-active-spec rt-rot)) pid0
                  "W66-P0-2: Auto-rotated vc playbook must stay pinned within the same match"))
  (check-true (>= (set-count tvt-picked) 2)
              (format "W66-P0-2: Live vc seed rotation must pick >= 2 distinct TvT playbooks across matches (got ~a)"
                      (set->list tvt-picked)))

  ;; Explicit non-zero seed remains 100% deterministic regardless of opponent/map/minute!
  (define rt-det-a (make-live-bot-runtime #:race 'Terran #:cheese-mode? #t #:cheese-profile 'auto #:cheese-seed 1))
  (define rt-det-b (make-live-bot-runtime #:race 'Terran #:cheese-mode? #t #:cheese-profile 'auto #:cheese-seed 1))
  (void (step-live-bot-runtime!
         rt-det-a
         (hash 'frame 0 'race 'Terran 'enemy-race 'Terran
               'opponent-id "Slowpoke" 'map-name "TorchesAIE" 'match-seed-minute 100
               'minerals 50 'gas 0 'supply-used 12 'supply-cap 15
               'base-x 34.0 'base-y 32.0 'natural-x 60.0 'natural-y 32.0 'enemy-x 160.0 'enemy-y 160.0
               'ally-buildings t-bldg 'ally-units t-scv 'enemy-units '() 'mineral-patches mps-rot)))
  (void (step-live-bot-runtime!
         rt-det-b
         (hash 'frame 0 'race 'Terran 'enemy-race 'Terran
               'opponent-id "CosmicSiege" 'map-name "PylonAIE" 'match-seed-minute 999
               'minerals 50 'gas 0 'supply-used 12 'supply-cap 15
               'base-x 158.0 'base-y 158.0 'natural-x 130.0 'natural-y 158.0 'enemy-x 32.0 'enemy-y 32.0
               'ally-buildings t-bldg 'ally-units t-scv 'enemy-units '() 'mineral-patches mps-rot)))
  (check-equal? (cheese-build-spec-id (rt-cheese-active-spec rt-det-a))
                (cheese-build-spec-id (rt-cheese-active-spec rt-det-b))
                "W66-P0-2: Explicit non-zero #:cheese-seed must remain 100% deterministic across matches"))

;; =============================================================================
;; Wave 67 Lane W67-P0-1: Protoss PvT Early Stalker Defense (<= 3:15),
;; 3-Rax Reaper Hard-Counter Hardening, Non-Proxy Expand Unlock, & 1-Rax FE Control
;; =============================================================================
(test-case "W67-P0-1: PvT-19-NEXUS-BLINK-COLOSSUS queues Stalker #1 before Twilight and Stalker #2 before Robo (<= 3:15)"
  (define pvt-pb (lookup-playbook-by-id 'PvT-19-NEXUS-BLINK-COLOSSUS))
  (define owm-1rax-fe
    (opponent-world-summary
     3225 'Terran 2 2 1 18 0 #f #f #f #f
     900 180 200 100 50 0 0 1 100 0 0 1 100 1 1 #f #f #f #f #f 0 0
     (hasheq 'reaper 1) (hasheq 'barracks 1 'command-center 2)))
  ;; (a) At ~2:24 (f=3225, 1 Adept produced, Warp Gate pending, 25 supply, Gateway #1 open):
  ;;     commits Stalker #1 BEFORE Twilight Council!
  (define fp-s1
    (build-frame-perception
     3225
     (list (mk-fp-unit 67101 'probe 32.0 32.0 #:hp 20.0 #:max-hp 20.0 #:shield 20.0 #:max-shield 20.0)
           (mk-fp-unit 67102 'adept 40.0 32.0 #:hp 70.0 #:max-hp 70.0 #:shield 70.0 #:max-shield 70.0))
     (list (mk-fp-unit 67110 'nexus 32.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 67111 'nexus 54.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0 #:bp 0.75)
           (mk-fp-unit 67112 'pylon 35.0 34.0 #:hp 200.0 #:max-hp 200.0 #:shield 200.0 #:max-shield 200.0)
           (mk-fp-unit 67113 'gateway 37.0 34.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0)
           (mk-fp-unit 67114 'cybernetics-core 36.0 36.0 #:hp 550.0 #:max-hp 550.0 #:shield 550.0 #:max-shield 550.0))
     '() '() #:race 'Protoss #:minerals 160 #:vespene 90 #:supply-used 25 #:supply-cap 31))
  (define inp-s1
    (macro-step-input
     3225 'Protoss 'Terran 160 90 25 31 0 0 17 6
     (hasheq 'nexus 1 'pylon 2 'assimilator 2 'gateway 1 'cybernetics-core 1)
     (hasheq 'nexus 2 'pylon 2 'assimilator 2 'gateway 1 'cybernetics-core 1)
     (hasheq 'probe 23 'adept 1)
     (hasheq 'probe 23 'adept 1)
     '() '(warp-gate-research)
     (hasheq 'worker 17 'gateway 1 'townhall-any 0)
     (hasheq) (hasheq) #f fp-s1 owm-1rax-fe pvt-pb
     (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))))
  (define out-s1 (step-macro-engine! (make-macro-engine-state) inp-s1))
  (check-true (orders-have-sym? (macro-step-output-orders out-s1) 'stalker)
              "W67-P0-1: PvT-19-NEXUS-BLINK-COLOSSUS queues Stalker #1 at ~2:24 ahead of Twilight Council")

  ;; (b) At ~2:50 (f=3808, 1 Adept + 1 Stalker produced, Twilight started, 28 supply, Gateway #1 open):
  ;;     commits Stalker #2 BEFORE Robotics Facility (so 1 Adept + 2 Stalkers stand by <= 3:15)!
  (define fp-s2
    (build-frame-perception
     3808
     (list (mk-fp-unit 67121 'probe 32.0 32.0 #:hp 20.0 #:max-hp 20.0 #:shield 20.0 #:max-shield 20.0)
           (mk-fp-unit 67122 'adept 40.0 32.0 #:hp 70.0 #:max-hp 70.0 #:shield 70.0 #:max-shield 70.0)
           (mk-fp-unit 67123 'stalker 41.0 32.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0))
     (list (mk-fp-unit 67130 'nexus 32.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 67131 'nexus 54.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 67132 'pylon 35.0 34.0 #:hp 200.0 #:max-hp 200.0 #:shield 200.0 #:max-shield 200.0)
           (mk-fp-unit 67133 'gateway 37.0 34.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0)
           (mk-fp-unit 67134 'cybernetics-core 36.0 36.0 #:hp 550.0 #:max-hp 550.0 #:shield 550.0 #:max-shield 550.0)
           (mk-fp-unit 67135 'twilight-council 33.0 36.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0 #:bp 0.50))
     '() '() #:race 'Protoss #:minerals 180 #:vespene 110 #:supply-used 28 #:supply-cap 39))
  (define inp-s2
    (macro-step-input
     3808 'Protoss 'Terran 180 110 28 39 0 0 18 6
     (hasheq 'nexus 2 'pylon 3 'assimilator 2 'gateway 1 'cybernetics-core 1)
     (hasheq 'nexus 2 'pylon 3 'assimilator 2 'gateway 1 'cybernetics-core 1 'twilight-council 1)
     (hasheq 'probe 24 'adept 1 'stalker 1)
     (hasheq 'probe 24 'adept 1 'stalker 1)
     '() '(warp-gate-research)
     (hasheq 'worker 18 'gateway 1 'townhall-any 0)
     (hasheq) (hasheq) #f fp-s2 owm-1rax-fe pvt-pb
     (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))))
  (define out-s2 (step-macro-engine! (make-macro-engine-state) inp-s2))
  (check-true (orders-have-sym? (macro-step-output-orders out-s2) 'stalker)
              "W67-P0-1: PvT-19-NEXUS-BLINK-COLOSSUS queues Stalker #2 at ~2:50 before Robotics Facility")
  (check-false (orders-have-sym? (macro-step-output-orders out-s2) 'robotics-facility)
               "W67-P0-1: Stalker #2 fires ahead of Robotics Facility at ~2:50"))

(test-case "W67-P0-1: protoss-reaper-rush-bo? suppresses observer/robo/twilight, accelerates Gate #2/#3, and blocks expand before 4 Stalkers/Adepts"
  ;; Pure tech-dag predicate checks
  (check-true (protoss-reaper-rush-expand-blocked? 'Protoss 4928 (hasheq 'stalker 2 'adept 1) 7 3 0 0 0)
              "W67-P0-1: expand blocked with 3 standing Stalkers/Adepts (< 4) vs 3-Rax Reaper")
  (check-false (protoss-reaper-rush-expand-blocked? 'Protoss 4928 (hasheq 'stalker 3 'adept 1) 7 3 0 0 0)
               "W67-P0-1: expand block releases once >= 4 Stalkers/Adepts stand")
  (check-true (protoss-reaper-rush-suppressed-sym? 'observer)
              "W67-P0-1: observer suppressed under 3-Rax Reaper without confirmed cloak")
  (check-true (protoss-reaper-rush-suppressed-sym? 'robotics-facility)
              "W67-P0-1: robotics-facility suppressed under 3-Rax Reaper without confirmed cloak")
  (check-true (protoss-reaper-rush-suppressed-sym? 'twilight-council)
              "W67-P0-1: twilight-council suppressed under 3-Rax Reaper")
  (check-false (protoss-reaper-rush-suppressed-sym? 'observer #:enemy-confirmed-cloak? #t)
               "W67-P0-1: observer allowed when confirmed cloak threat exists")

  ;; End-to-end macro engine check: PvT-19-NEXUS-BLINK-COLOSSUS at 3:40 (f=4928) with Robo + Twilight
  ;; already ready, 1 Gateway, 2 Bases, 1 Adept + 1 Stalker (2 < 4), 7 Reapers + 3 naked Barracks,
  ;; open robotics-facility=1, twilight-council=1, gateway=1, plenty of free supply (28/39).
  (define pvt-pb (lookup-playbook-by-id 'PvT-19-NEXUS-BLINK-COLOSSUS))
  (define fp-3rax-p
    (build-frame-perception
     4928
     (list (mk-fp-unit 67201 'probe 32.0 32.0 #:hp 20.0 #:max-hp 20.0 #:shield 20.0 #:max-shield 20.0)
           (mk-fp-unit 67202 'adept 35.0 32.0 #:hp 70.0 #:max-hp 70.0 #:shield 70.0 #:max-shield 70.0)
           (mk-fp-unit 67203 'stalker 36.0 32.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0))
     (list (mk-fp-unit 67210 'nexus 32.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 67211 'nexus 54.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 67212 'pylon 35.0 34.0 #:hp 200.0 #:max-hp 200.0 #:shield 200.0 #:max-shield 200.0)
           (mk-fp-unit 67213 'gateway 37.0 34.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0)
           (mk-fp-unit 67214 'cybernetics-core 36.0 36.0 #:hp 550.0 #:max-hp 550.0 #:shield 550.0 #:max-shield 550.0)
           (mk-fp-unit 67215 'twilight-council 33.0 36.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0)
           (mk-fp-unit 67216 'robotics-facility 33.0 38.0 #:hp 450.0 #:max-hp 450.0 #:shield 450.0 #:max-shield 450.0))
     (for/list ([i (in-range 7)])
       (mk-fp-unit (+ 67250 i) 'reaper (+ 38.0 (* 0.5 i)) 32.0 #:hp 60.0 #:max-hp 60.0))
     '() #:race 'Protoss #:minerals 520 #:vespene 220 #:supply-used 28 #:supply-cap 39))
  (define owm-3rax-7r
    (opponent-world-summary
     4928 'Terran 1 2 1 20 0 #t #f #f #f
     950 300 700 350 150 0 0 7 700 0 0 7 700 7 3 #f #f #f #f #f 0 0
     (hasheq 'reaper 7) (hasheq 'barracks 3)))
  (define st-3rax (make-macro-engine-state))
  (define inp-3rax-1gw
    (macro-step-input
     4928 'Protoss 'Terran 520 220 28 39 0 0 18 6
     (hasheq 'nexus 2 'pylon 3 'assimilator 2 'gateway 1 'cybernetics-core 1
             'twilight-council 1 'robotics-facility 1)
     (hasheq 'nexus 2 'pylon 3 'assimilator 2 'gateway 1 'cybernetics-core 1
             'twilight-council 1 'robotics-facility 1)
     (hasheq 'probe 24 'adept 1 'stalker 1)
     (hasheq 'probe 24 'adept 1 'stalker 1)
     '(warp-gate-research) '()
     (hasheq 'worker 18 'gateway 1 'robotics-facility 1 'twilight-council 1 'townhall-any 0)
     (hasheq) (hasheq) #f fp-3rax-p owm-3rax-7r pvt-pb
     (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))))
  ;; Pipeline counts can reach six while most of the defenders are
  ;; still training. A queued unit cannot cover the mineral line.
  (define training
    (struct-copy macro-step-input inp-3rax-1gw
                 [unit-counts (hasheq 'probe 24 'adept 2 'stalker 4)]
                 [in-progress-etas-sec (hasheq 'adept 5.0 'stalker 9.0)]))
  (check-false (reaper-nexus-held? training #t 0) "Allow a replacement for the last Nexus")
  (check-true (reaper-nexus-held? training #t 1))
  (define building-state (make-macro-engine-state))
  (define building-out (step-macro-engine! building-state training))
  (check-false (macro-engine-state-bo-handoff-active? building-state))
  (for ([id '(observer blink nexus)])
    (check-false (orders-have-sym? (macro-step-output-orders building-out) id)
                 (symbol->string id)))
  ;; The first expansion can resume while the last pair trains.
  ;; Speculative tech and a third base still have to wait.
  (define four-fp
    (struct-copy frame-perception fp-3rax-p
                 [ally-counts (hasheq 'probe 24 'stalker 3 'adept 1)]))
  (define four (struct-copy macro-step-input training [perception four-fp]))
  (define one-base (hash-set (macro-step-input-ready-bldg-counts four) 'nexus 1))
  (define natural-state (make-macro-engine-state))
  (define natural-out
    (step-macro-engine! natural-state
                        (struct-copy macro-step-input four
                                     [ready-bldg-counts one-base]
                                     [total-bldg-counts one-base])))
  (check-true (macro-engine-state-bo-handoff-active? natural-state))
  (check-false (orders-have-sym? (macro-step-output-orders natural-out) 'observer))
  (define third-state (make-macro-engine-state))
  (define third-out (step-macro-engine! third-state four))
  (check-false (macro-engine-state-bo-handoff-active? third-state))
  (check-false (orders-have-sym? (macro-step-output-orders third-out) 'nexus))
  (define out-3rax-1gw (step-macro-engine! st-3rax inp-3rax-1gw))
  (define ords-3rax (macro-step-output-orders out-3rax-1gw))
  (define resv-3rax (macro-step-output-reservations out-3rax-1gw))
  (check-false (or (orders-have-sym? ords-3rax 'observer)
                   (ormap (lambda (r) (eq? (ledger-request-id (ledger-reservation-req r)) 'observer)) resv-3rax))
               "W67-P0-1: suppresses Observer training during active 3-Rax Reaper rush even with open Robo")
  (check-false (or (orders-have-sym? ords-3rax 'blink)
                   (ormap (lambda (r) (eq? (ledger-request-id (ledger-reservation-req r)) 'blink)) resv-3rax))
               "W67-P0-1: suppresses Twilight Blink research during active 3-Rax Reaper rush")
  (check-false (or (orders-have-sym? ords-3rax 'nexus)
                   (ormap (lambda (r) (eq? (ledger-request-id (ledger-reservation-req r)) 'nexus)) resv-3rax))
               "W67-P0-1: blocks expand (3rd Nexus) while < 4 Stalkers/Adepts stand under 3-Rax Reaper")
  (check-false (macro-engine-state-bo-handoff-active? st-3rax)
               "W67-P0-1: blocks expand handoff graduation while < 4 Stalkers/Adepts stand under 3-Rax Reaper")
  (check-true (orders-have-sym? ords-3rax 'shield-battery)
              "W67-P0-1: schedules Main Shield Battery under 3-Rax Reaper")
  (check-true (orders-have-sym? ords-3rax 'stalker)
              "W67-P0-1: trains Stalker immediately on open Gateway under 3-Rax Reaper")
  (define gw-ord-cnt
    (for/sum ([o (in-list ords-3rax)] #:when (eq? (macro-order-sym o) 'gateway))
      (macro-order-count o)))
  (check-true (>= gw-ord-cnt 1)
              "W67-P0-1: promotes T0-survival Gateway #2 (and reserves/commits up to Gateway #3) under 3-Rax Reaper")
  (check-true (or (>= gw-ord-cnt 2)
                  (ormap (lambda (r) (eq? (ledger-request-id (ledger-reservation-req r)) 'gateway)) resv-3rax))
              "W67-P0-1: scales Gateway throughput toward 3 total Gateways ahead of expand/pylon bloat")

  ;; With 2 Gateways and Main Shield Battery already built in perception, promotes Gateway #3!
  (define fp-3rax-2gw
    (build-frame-perception
     4960
     (list (mk-fp-unit 67201 'probe 32.0 32.0 #:hp 20.0 #:max-hp 20.0 #:shield 20.0 #:max-shield 20.0)
           (mk-fp-unit 67202 'adept 35.0 32.0 #:hp 70.0 #:max-hp 70.0 #:shield 70.0 #:max-shield 70.0)
           (mk-fp-unit 67203 'stalker 36.0 32.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0))
     (list (mk-fp-unit 67210 'nexus 32.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 67211 'nexus 54.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 67212 'pylon 35.0 34.0 #:hp 200.0 #:max-hp 200.0 #:shield 200.0 #:max-shield 200.0)
           (mk-fp-unit 67213 'gateway 37.0 34.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0)
           (mk-fp-unit 67217 'gateway 37.0 37.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0)
           (mk-fp-unit 67214 'cybernetics-core 36.0 36.0 #:hp 550.0 #:max-hp 550.0 #:shield 550.0 #:max-shield 550.0)
           (mk-fp-unit 67218 'shield-battery 34.0 33.0 #:hp 150.0 #:max-hp 150.0 #:shield 150.0 #:max-shield 150.0)
           (mk-fp-unit 67216 'robotics-facility 33.0 38.0 #:hp 450.0 #:max-hp 450.0 #:shield 450.0 #:max-shield 450.0))
     (for/list ([i (in-range 7)])
       (mk-fp-unit (+ 67250 i) 'reaper (+ 38.0 (* 0.5 i)) 32.0 #:hp 60.0 #:max-hp 60.0))
     '() #:race 'Protoss #:minerals 320 #:vespene 120 #:supply-used 28 #:supply-cap 39))
  (define inp-3rax-2gw
    (macro-step-input
     4960 'Protoss 'Terran 320 120 28 39 0 0 18 6
     (hasheq 'nexus 2 'pylon 3 'assimilator 2 'gateway 2 'cybernetics-core 1
             'shield-battery 1 'robotics-facility 1)
     (hasheq 'nexus 2 'pylon 3 'assimilator 2 'gateway 2 'cybernetics-core 1
             'shield-battery 1 'robotics-facility 1)
     (hasheq 'probe 24 'adept 1 'stalker 1)
     (hasheq 'probe 24 'adept 1 'stalker 1)
     '(warp-gate-research) '()
     (hasheq 'worker 18 'gateway 1 'robotics-facility 1 'townhall-any 0)
     (hasheq) (hasheq) #f fp-3rax-2gw owm-3rax-7r pvt-pb
     (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))))
  (define out-3rax-2gw (step-macro-engine! (make-macro-engine-state) inp-3rax-2gw))
  (check-true (orders-have-sym? (macro-step-output-orders out-3rax-2gw) 'gateway)
              "W67-P0-1: promotes Gateway #3 when 2 Gateways exist under 3-Rax Reaper")
  (check-false (orders-have-sym? (macro-step-output-orders out-3rax-2gw) 'observer)
               "W67-P0-1: keeps Observer suppressed while scaling to Gateway #3"))

(test-case "A scouted gasless Terran main with extra SCVs needs the second Gateway before the natural"
  (define (opening belief bank [gates 1] [stalkers 0] [core? #f])
    (define used (+ 23 (* 2 stalkers)))
    (define fp
      (build-frame-perception
       2688 (append (for/list ([i (in-range 21)]) (mk-fp-unit (+ 10 i) 'probe 31.0 31.0))
                    (list (mk-fp-unit 33 'zealot 34.0 33.0))
                    (for/list ([i (in-range stalkers)]) (mk-fp-unit (+ 40 i) 'stalker 36.0 34.0)))
       (append (list (mk-fp-unit 1 'nexus 32.0 32.0) (mk-fp-unit 2 'pylon 36.0 34.0)
                     (mk-fp-unit 3 'gateway 37.0 35.0) (mk-fp-unit 4 'pylon 55.0 32.0)
                     (mk-fp-unit 5 'cybernetics-core 37.0 38.0 #:bp (if core? 1.0 0.8))
                     (mk-fp-unit 6 'assimilator 32.0 39.0) (mk-fp-unit 7 'assimilator 25.0 32.0))
               (if (> gates 1) (list (mk-fp-unit 8 'gateway 36.0 38.0 #:bp 0.2)) '()))
       '() '() #:race 'Protoss #:minerals bank #:vespene 120 #:supply-used used #:supply-cap 31))
    (define ready (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 2 'cybernetics-core (if core? 1 0)))
    (define st (make-macro-engine-state))
    (define out
      (step-macro-engine!
       st (mk-bo-step-input
           #:frame 2688 #:enemy-race 'Terran #:minerals bank #:gas 120 #:supply-used used #:supply-cap 31
           #:mineral-harvesters 15 #:gas-harvesters 6 #:ready-bldgs ready
           #:total-bldgs (hash-set* ready 'gateway gates 'cybernetics-core 1)
           #:open-slots (hasheq 'worker 15 'gateway 1 'townhall-any 1)
           #:units (hasheq 'probe 21 'zealot 1 'stalker stalkers) #:perception fp #:owm belief
           #:anchors-xy (hasheq 'main (cons 32.0 32.0) 'natural (cons 53.0 32.0)))))
    out)
  (define (reserved? out symbol)
    (for/or ([rv (macro-step-output-reservations out)])
      (eq? (ledger-request-id (ledger-reservation-req rv)) symbol)))
  (define empty (scout-terran-main #f #f))
  (define tight (opening empty 90))
  (check-true (reserved? tight 'gateway))
  (check-false (reserved? tight 'nexus))
  (for ([bank '(190 385 520)])
    (define out (opening empty bank))
    (define orders (macro-step-output-orders out))
    (check-equal? (for/list ([o orders] #:when (eq? (macro-order-sym o) 'gateway))
                    (macro-order-placement-directive o))
                  '(main))
    (check-false (orders-have-sym? orders 'nexus))
    (check-false (reserved? out 'nexus)))
  (check-true (orders-have-sym? (macro-step-output-orders (opening empty 190 1 1 #t)) 'stalker))
  (define underway (opening empty 520 2))
  (check-true (orders-have-sym? (macro-step-output-orders underway) 'nexus))
  (check-false (orders-have-sym? (macro-step-output-orders underway) 'gateway))
  (for ([belief (list (scout-terran-main #t #f) (scout-terran-main #f #t) (scout-terran-main #f #f 12) #f)])
    (check-true (orders-have-sym? (macro-step-output-orders (opening belief 520)) 'nexus))))

(test-case "After expanding against missing Barracks, keep a Gateway free as the Core finishes"
  ;; Replay 0b4554ff had a second Zealot order six loops before completion.
  (define now 2884)
  (define (defense belief bank #:bases [bases 2] #:gates [gates 1] #:stalkers [stalkers 0] #:core? [core? #f]
                   #:gas [gas 120] #:slots [slots gates] #:eta [eta 0.3] #:guard [guard 1])
    (define used (+ 21 (* 2 guard) (* 2 stalkers)))
    (define fp
      (build-frame-perception
       now (append (for/list ([i (in-range 21)]) (mk-fp-unit (+ 10 i) 'probe 31.0 31.0))
                    (if (positive? guard) (list (mk-fp-unit 33 'zealot 34.0 33.0)) '())
                    (for/list ([i (in-range stalkers)]) (mk-fp-unit (+ 40 i) 'stalker 36.0 34.0)))
       (append (list (mk-fp-unit 1 'nexus 32.0 32.0) (mk-fp-unit 2 'pylon 36.0 34.0)
                     (mk-fp-unit 3 'gateway 37.0 35.0) (mk-fp-unit 4 'pylon 55.0 32.0)
                     (mk-fp-unit 5 'cybernetics-core 37.0 38.0 #:bp (if core? 1.0 (- 1.0 (/ eta 36.0))))
                     (mk-fp-unit 6 'assimilator 32.0 39.0) (mk-fp-unit 7 'assimilator 25.0 32.0))
               (if (= bases 2) (list (mk-fp-unit 90 'nexus 53.0 32.0 #:bp 0.01)) '())
               (if (> gates 1) (list (mk-fp-unit 8 'gateway 36.0 38.0 #:bp 1.0)) '()))
       '() '() #:race 'Protoss #:minerals bank #:vespene gas #:supply-used used #:supply-cap 31))
    (define ready (hasheq 'nexus 1 'pylon 2 'gateway gates 'assimilator 2 'cybernetics-core (if core? 1 0)))
    (define input
      (mk-bo-step-input
       #:frame now #:enemy-race 'Terran #:minerals bank #:gas gas #:supply-used used #:supply-cap 31
       #:mineral-harvesters 15 #:gas-harvesters 6 #:ready-bldgs ready
       #:total-bldgs (hash-set* ready 'nexus bases 'gateway gates 'cybernetics-core 1)
       #:open-slots (hasheq 'worker 15 'gateway slots 'townhall-any 1)
       #:units (hasheq 'probe 21 'zealot guard 'stalker stalkers) #:perception fp #:owm belief
       #:anchors-xy (hasheq 'main (cons 32.0 32.0) 'natural (cons 53.0 32.0))))
    (step-macro-engine!
     (make-macro-engine-state)
     (struct-copy macro-step-input input
                  [in-progress-etas-sec (if core? (hasheq) (hasheq 'cybernetics-core eta))])))
  (define scouted (scout-terran-main #t #f 13 now))
  (define (quantity out sym)
    (for/sum ([order (in-list (macro-step-output-orders out))]
              #:when (eq? sym (macro-order-sym order)))
      (macro-order-count order)))
  (define (protected out)
    (for/sum ([rv (in-list (macro-step-output-reservations out))]
              #:do [(define req (ledger-reservation-req rv))]
              #:when (eq? (ledger-request-reason req) 'opening-ranged-defense))
      (check-equal? (ledger-request-id req) 'stalker)
      (check-equal? (ledger-request-min-cost req) 125)
      (check-equal? (ledger-request-gas-cost req) 50)
      (ledger-request-count req)))
  (for ([bank '(100 125 225 400)])
    (define out (defense scouted bank))
    (check-equal? (protected out) 1)
    (check-equal? (quantity out 'zealot) 0)
    (check-equal? (quantity out 'stalker) 0))
  (define ready (defense scouted 125 #:core? #t))
  (check-equal? (protected ready) 0)
  (check-equal? (quantity ready 'stalker) 1)
  (for ([slots '(0 1 2)])
    (define out (defense scouted 400 #:gates 2 #:slots slots))
    (check-equal? (protected out) (min 1 slots))
    (check-equal? (quantity out 'zealot) (max 0 (sub1 slots))))
  (define before (defense scouted 400 #:bases 1))
  (check-equal? (protected before) 0)
  (check-equal? (quantity before 'nexus) 1)
  (for ([out (list (defense scouted 225 #:guard 0)
                   (defense scouted 225 #:gas 25)
                   (defense scouted 225 #:eta 24.0)
                   (defense (scout-terran-main #f #f 13 now) 225))])
    (check-equal? (protected out) 0)
    (check-equal? (quantity out 'zealot) 1))
  (for ([out (list (defense (scout-terran-main #t #t 13 now) 225)
                   (defense #f 225)
                   (defense scouted 225 #:stalkers 1))])
    (check-equal? (protected out) 0)))

(test-case "W67-P0-1: Non-proxy 2-Rax in enemy main unlocks PvT-ANTI-1BASE-PROXY Natural promptly while active breach still holds"
  (define anti-pb (lookup-playbook-by-id 'PvT-ANTI-1BASE-PROXY))
  ;; Non-proxy 2-Rax scouted inside enemy main: natural is safe, no proxy, no home breach, floating 520M at 3:00 (f=4032)
  (define fp-nonproxy
    (build-frame-perception
     4032
     (list (mk-fp-unit 67301 'probe 32.0 32.0 #:hp 20.0 #:max-hp 20.0 #:shield 20.0 #:max-shield 20.0)
           (mk-fp-unit 67302 'stalker 36.0 32.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0))
     (list (mk-fp-unit 67310 'nexus 32.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 67311 'pylon 35.0 34.0 #:hp 200.0 #:max-hp 200.0 #:shield 200.0 #:max-shield 200.0)
           (mk-fp-unit 67312 'gateway 37.0 34.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0)
           (mk-fp-unit 67313 'cybernetics-core 36.0 36.0 #:hp 550.0 #:max-hp 550.0 #:shield 550.0 #:max-shield 550.0))
     '() '() #:race 'Protoss #:minerals 520 #:vespene 140 #:supply-used 25 #:supply-cap 39))
  (define owm-2rax-in-main
    (opponent-world-summary
     4032 'Terran 1 2 1 21 0 #t #f #f #f
     900 180 300 100 100 0 0 3 150 0 0 3 150 3 2 #f #f #f #f #f 0 0
     (hasheq 'marine 3) (hasheq 'barracks 2 'command-center 1)))
  (define inp-nonproxy
    (macro-step-input
     4032 'Protoss 'Terran 520 140 25 39 0 0 17 6
     (hasheq 'nexus 1 'pylon 3 'assimilator 2 'gateway 1 'cybernetics-core 1)
     (hasheq 'nexus 1 'pylon 3 'assimilator 2 'gateway 2 'cybernetics-core 1 'shield-battery 1)
     (hasheq 'probe 23 'stalker 1)
     (hasheq 'probe 23 'stalker 1)
     '() '(warp-gate-research)
     (hasheq 'worker 17 'gateway 0 'townhall-any 0)
     (hasheq) (hasheq) #f fp-nonproxy owm-2rax-in-main anti-pb
     (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))))
  (define out-nonproxy (step-macro-engine! (make-macro-engine-state) inp-nonproxy))
  (check-true (orders-have-sym? (macro-step-output-orders out-nonproxy) 'nexus)
              "W67-P0-1: Non-proxy 2-Rax in enemy main unlocks Natural Nexus at 3:00 instead of 4:22 float")

  ;; Converse: Active home breach (< 200s, enemy Marines/Marauders inside 20t of Main) holds Natural!
  (define fp-breach
    (build-frame-perception
     3600
     (list (mk-fp-unit 67321 'probe 32.0 32.0 #:hp 20.0 #:max-hp 20.0 #:shield 20.0 #:max-shield 20.0)
           (mk-fp-unit 67322 'stalker 35.0 32.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0))
     (list (mk-fp-unit 67330 'nexus 32.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 67331 'pylon 35.0 34.0 #:hp 200.0 #:max-hp 200.0 #:shield 200.0 #:max-shield 200.0)
           (mk-fp-unit 67332 'gateway 37.0 34.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0)
           (mk-fp-unit 67333 'cybernetics-core 36.0 36.0 #:hp 550.0 #:max-hp 550.0 #:shield 550.0 #:max-shield 550.0))
     (list (mk-fp-unit 67350 'marauder 40.0 32.0 #:hp 125.0 #:max-hp 125.0)
           (mk-fp-unit 67351 'marauder 41.0 32.0 #:hp 125.0 #:max-hp 125.0)
           (mk-fp-unit 67352 'marine 42.0 32.0 #:hp 45.0 #:max-hp 45.0)
           (mk-fp-unit 67353 'marine 43.0 32.0 #:hp 45.0 #:max-hp 45.0))
     '() #:race 'Protoss #:minerals 450 #:vespene 140 #:supply-used 25 #:supply-cap 39))
  (define inp-breach
    (macro-step-input
     3600 'Protoss 'Terran 450 140 25 39 0 0 17 6
     (hasheq 'nexus 1 'pylon 3 'assimilator 2 'gateway 1 'cybernetics-core 1)
     (hasheq 'nexus 1 'pylon 3 'assimilator 2 'gateway 2 'cybernetics-core 1 'shield-battery 1)
     (hasheq 'probe 23 'stalker 1)
     (hasheq 'probe 23 'stalker 1)
     '() '(warp-gate-research)
     (hasheq 'worker 17 'gateway 1 'townhall-any 0)
     (hasheq) (hasheq) #f fp-breach owm-2rax-in-main anti-pb
     (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))))
  (define out-breach (step-macro-engine! (make-macro-engine-state) inp-breach))
  (check-false (orders-have-sym? (macro-step-output-orders out-breach) 'nexus)
               "W67-P0-1 converse: Active home breach still holds PvT-ANTI-1BASE-PROXY Natural"))

(test-case "W67-P0-1 negative control: Standard 1-Rax FE Terran still takes <= 1:45 Natural Nexus and normal Blink+Robo timing"
  (define pvt-pb (lookup-playbook-by-id 'PvT-19-NEXUS-BLINK-COLOSSUS))
  (define owm-std-1rax-fe
    (opponent-world-summary
     2016 'Terran 2 1 1 18 0 #f #f #f #f
     850 120 50 50 0 0 0 1 100 0 0 1 100 1 1 #f #f #f #f #f 0 0
     (hasheq 'reaper 1) (hasheq 'barracks 1 'command-center 2)))
  ;; (a) 1:30 (f=2016 <= 1:45): 19-supply Natural Nexus commits immediately!
  (define fp-nat
    (build-frame-perception
     2016
     (list (mk-fp-unit 67401 'probe 32.0 32.0 #:hp 20.0 #:max-hp 20.0 #:shield 20.0 #:max-shield 20.0))
     (list (mk-fp-unit 67410 'nexus 32.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 67411 'pylon 35.0 34.0 #:hp 200.0 #:max-hp 200.0 #:shield 200.0 #:max-shield 200.0)
           (mk-fp-unit 67412 'gateway 37.0 34.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0))
     '() '() #:race 'Protoss #:minerals 410 #:vespene 40 #:supply-used 19 #:supply-cap 23))
  (define inp-nat
    (macro-step-input
     2016 'Protoss 'Terran 410 40 19 23 0 0 16 3
     (hasheq 'nexus 1 'pylon 1 'gateway 1 'assimilator 1)
     (hasheq 'nexus 1 'pylon 1 'gateway 1 'assimilator 1)
     (hasheq 'probe 19) (hasheq 'probe 19)
     '() '()
     (hasheq 'worker 16 'townhall-any 0)
     (hasheq) (hasheq) #f fp-nat owm-std-1rax-fe pvt-pb
     (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))))
  (define out-nat (step-macro-engine! (make-macro-engine-state) inp-nat))
  (check-true (orders-have-sym? (macro-step-output-orders out-nat) 'nexus)
              "W67-P0-1 negative control: Standard 1-Rax FE Terran commits Natural Nexus at 1:30 (<= 1:45)")

  ;; (b) 3:12 (f=4300): With 1 Adept + 2 Stalkers standing and Twilight ready, normal Blink + Robo fire!
  (define fp-br
    (build-frame-perception
     4300
     (list (mk-fp-unit 67421 'probe 32.0 32.0 #:hp 20.0 #:max-hp 20.0 #:shield 20.0 #:max-shield 20.0)
           (mk-fp-unit 67422 'adept 40.0 32.0 #:hp 70.0 #:max-hp 70.0 #:shield 70.0 #:max-shield 70.0)
           (mk-fp-unit 67423 'stalker 41.0 32.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0)
           (mk-fp-unit 67424 'stalker 42.0 32.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0))
     (list (mk-fp-unit 67430 'nexus 32.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 67431 'nexus 54.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 67432 'pylon 35.0 34.0 #:hp 200.0 #:max-hp 200.0 #:shield 200.0 #:max-shield 200.0)
           (mk-fp-unit 67433 'gateway 37.0 34.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0)
           (mk-fp-unit 67434 'cybernetics-core 36.0 36.0 #:hp 550.0 #:max-hp 550.0 #:shield 550.0 #:max-shield 550.0)
           (mk-fp-unit 67435 'twilight-council 33.0 36.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0))
     '() '() #:race 'Protoss #:minerals 340 #:vespene 260 #:supply-used 31 #:supply-cap 46))
  (define inp-br
    (macro-step-input
     4300 'Protoss 'Terran 340 260 31 46 0 0 19 6
     (hasheq 'nexus 2 'pylon 3 'assimilator 2 'gateway 1 'cybernetics-core 1 'twilight-council 1)
     (hasheq 'nexus 2 'pylon 3 'assimilator 2 'gateway 1 'cybernetics-core 1 'twilight-council 1)
     (hasheq 'probe 25 'adept 1 'stalker 2)
     (hasheq 'probe 25 'adept 1 'stalker 2)
     '(warp-gate-research) '()
     (hasheq 'worker 19 'twilight-council 1 'gateway 0 'townhall-any 0)
     (hasheq) (hasheq) #f fp-br owm-std-1rax-fe pvt-pb
     (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))))
  (define out-br (step-macro-engine! (make-macro-engine-state) inp-br))
  (check-true (orders-have-sym? (macro-step-output-orders out-br) 'blink)
              "W67-P0-1 negative control: Standard 1-Rax FE Terran researches Blink normally at 3:12")
  (check-true (orders-have-sym? (macro-step-output-orders out-br) 'robotics-facility)
              "W67-P0-1 negative control: Standard 1-Rax FE Terran starts Robotics Facility normally at 3:12"))

(test-case "W69-P1-4 (#5191532): tvp-1base-2gas-cyclone bails cleanly to Natural CC + Barracks without 3-Starport lock or 71/71 supply block"
  (define cyc-pb (lookup-playbook-by-id 'tvp-1base-2gas-cyclone))
  (define owm-2b-stab
    (opponent-world-summary
     4928 'Protoss 2 2 2 34 0 #f #f #f #f
     1500 320 120 80 0 0 0 3 1100 0 0 1 1100 1 2 #f #f #f #f #f 0 0
     (hasheq 'stalker 4 'immortal 1 'zealot 2)
     (hasheq 'nexus 2 'gateway 3 'robotics-facility 1 'shield-battery 1)))
  ;; (a) At t=220s (f=4928) facing stabilized 2-base Battery+Immortal Protoss with 0 kills:
  ;;     graduates from tvp-1base-2gas-cyclone into TvP-REAPER-FE-3RAX-STIM and schedules Natural CC!
  (define st-cyc (make-macro-engine-state))
  (define fp-cyc-1b
    (build-frame-perception
     4928
     (list (mk-fp-unit 69101 'scv 32.0 32.0 #:hp 45.0 #:max-hp 45.0)
           (mk-fp-unit 69102 'cyclone 90.0 90.0 #:hp 120.0 #:max-hp 120.0)
           (mk-fp-unit 69103 'marine 88.0 90.0 #:hp 45.0 #:max-hp 45.0))
     (list (mk-fp-unit 69110 'orbital-command 32.0 32.0 #:hp 1500.0 #:max-hp 1500.0)
           (mk-fp-unit 69111 'supply-depot 36.0 36.0 #:hp 400.0 #:max-hp 400.0)
           (mk-fp-unit 69112 'barracks 38.0 36.0 #:hp 1000.0 #:max-hp 1000.0)
           (mk-fp-unit 69113 'factory 40.0 36.0 #:hp 1250.0 #:max-hp 1250.0))
     '() '() #:race 'Terran #:minerals 460 #:vespene 140 #:supply-used 36 #:supply-cap 47))
  (define inp-cyc-bail
    (macro-step-input
     4928 'Terran 'Protoss 460 140 36 47 0 0 18 6
     (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'barracks-reactor 1
             'refinery 2 'factory 1 'factory-techlab 1)
     (hasheq 'orbital-command 1 'supply-depot 3 'barracks 1 'barracks-reactor 1
             'refinery 2 'factory 1 'factory-techlab 1)
     (hasheq 'scv 24 'marine 2 'cyclone 2)
     (hasheq 'scv 24 'marine 2 'cyclone 2)
     '() '()
     (hasheq 'worker 18 'townhall-any 1 'barracks-reactor 2 'factory-techlab 1)
     (hasheq) (hasheq) #f fp-cyc-1b owm-2b-stab cyc-pb
     (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))))
  (check-single-natural inp-cyc-bail 'command-center)
  (define out-cyc-bail (step-macro-engine! st-cyc inp-cyc-bail))
  (check-equal? (bo-playbook-id (bo-front-result-active-playbook (macro-step-output-bo-front out-cyc-bail)))
                'TvP-REAPER-FE-3RAX-STIM
                "W69-P1-4: tvp-1base-2gas-cyclone graduates into TvP-REAPER-FE-3RAX-STIM vs stabilized 2-base Battery/Immortal")
  (check-true (orders-have-sym? (macro-step-output-orders out-cyc-bail) 'command-center)
              "W69-P1-4: graduated tvp-1base-2gas-cyclone schedules Natural Command Center immediately")

  ;; (b) Post-bailout on 2 bases with 2 Barracks & 1 Starport (#5191532 repro) and 650M/380G banked:
  ;;     MUST expand Barracks toward 3..5 and NEVER schedule a 2nd or 3rd Starport!
  (define fp-cyc-2b
    (build-frame-perception
     8960
     (list (mk-fp-unit 69121 'scv 32.0 32.0 #:hp 45.0 #:max-hp 45.0)
           (mk-fp-unit 69122 'marine 54.0 32.0 #:hp 45.0 #:max-hp 45.0))
     (list (mk-fp-unit 69130 'orbital-command 32.0 32.0 #:hp 1500.0 #:max-hp 1500.0)
           (mk-fp-unit 69131 'orbital-command 54.0 32.0 #:hp 1500.0 #:max-hp 1500.0)
           (mk-fp-unit 69132 'barracks 38.0 36.0 #:hp 1000.0 #:max-hp 1000.0)
           (mk-fp-unit 69133 'barracks 42.0 36.0 #:hp 1000.0 #:max-hp 1000.0)
           (mk-fp-unit 69134 'factory 38.0 40.0 #:hp 1250.0 #:max-hp 1250.0)
           (mk-fp-unit 69135 'starport 42.0 40.0 #:hp 1300.0 #:max-hp 1300.0))
     '() '() #:race 'Terran #:minerals 650 #:vespene 380 #:supply-used 62 #:supply-cap 78))
  (define inp-cyc-2b
    (macro-step-input
     8960 'Terran 'Protoss 650 380 62 78 0 0 32 12
     (hasheq 'orbital-command 2 'supply-depot 6 'barracks 2 'barracks-reactor 1 'barracks-techlab 1
             'refinery 4 'factory 1 'factory-techlab 1 'starport 1 'engineering-bay 1)
     (hasheq 'orbital-command 2 'supply-depot 6 'barracks 2 'barracks-reactor 1 'barracks-techlab 1
             'refinery 4 'factory 1 'factory-techlab 1 'starport 1 'engineering-bay 1)
     (hasheq 'scv 44 'marine 10 'marauder 4 'siege-tank 2 'medivac 2)
     (hasheq 'scv 44 'marine 10 'marauder 4 'siege-tank 2 'medivac 2)
     '(stimpack) '()
     (hasheq 'worker 32 'townhall-any 0 'barracks-reactor 0 'barracks-techlab 0 'factory-techlab 0 'starport-naked 0)
     (hasheq) (hasheq) #f fp-cyc-2b owm-2b-stab #f
     (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))))
  (define out-cyc-2b (step-macro-engine! st-cyc inp-cyc-2b))
  (check-true (orders-have-sym? (macro-step-output-orders out-cyc-2b) 'barracks)
              "W69-P1-4 (#5191532): 2-base post-bailout Terran expands Barracks ahead of extra Starports")
  (check-false (orders-have-sym? (macro-step-output-orders out-cyc-2b) 'starport)
               "W69-P1-4 (#5191532): 2-base post-bailout Terran caps Starports at 1 while < 3 CC / < 5 Barracks")

  ;; (c) Tight 66/71 supply headroom with 0 in-progress Depots schedules Supply Depot immediately!
  (define inp-cyc-sup
    (struct-copy macro-step-input inp-cyc-2b [minerals 220] [supply-used 66] [supply-cap 71]))
  (define out-cyc-sup (step-macro-engine! st-cyc inp-cyc-sup))
  (check-true (orders-have-sym? (macro-step-output-orders out-cyc-sup) 'supply-depot)
              "W69-P1-4 (#5191532): tight 66/71 post-bailout headroom immediately builds Supply Depot"))

(test-case "Early Pool recovery needs mobile cover for the natural between waves"
  (define owm (make-opponent-world-model 'Zerg))
  (define (observe f buildings lings)
    (step-opponent-world-model!
     owm (hasheq 'frame f 'enemy-race 'Zerg 'base-x 124.5 'base-y 48.5
                 'natural-x 105.5 'natural-y 62.5 'enemy-x 124.0 'enemy-y 159.0
                 'enemy-exp-x 100.0 'enemy-exp-y 145.0
                 'ally-units (list (mk-fp-unit 9 'probe 124.0 48.0))
                 'enemy-units lings 'enemy-buildings buildings)))
  (void (observe 1612 (list (mk-fp-unit 200 'hatchery 124.0 159.0)
                            (mk-fp-unit 201 'spawning-pool 123.0 165.0)) '()))
  (void (observe 2650 '() (for/list ([i (in-range 6)])
                            (mk-fp-unit (+ 100 i) 'zergling 117.0 62.0))))
  (define threat (observe 3720 '() '()))
  (check-true (owm-early-pool-latched? threat))
  (define ready (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 1 'forge 1
                        'photon-cannon 1 'cybernetics-core 1))
  (define (recover bank guards [belief threat] #:wave [lings 0] #:y [y 60.0]
                   #:cannon-progress [progress 1.0] #:pending [pending 0])
    (define used (+ 22 (* 2 (length guards))))
    (define fp
      (build-frame-perception
       3720 (append (for/list ([i (in-range 22)]) (mk-fp-unit (+ 10 i) 'probe 124.0 44.0))
                    (for/list ([y guards] [i (in-naturals 70)]) (mk-fp-unit i 'zealot 120.0 y)))
       (list (mk-fp-unit 1 'nexus 124.5 48.5) (mk-fp-unit 2 'pylon 121.0 58.0)
             (mk-fp-unit 3 'gateway 116.5 58.5) (mk-fp-unit 4 'assimilator 131.5 51.5)
             (mk-fp-unit 5 'cybernetics-core 120.5 61.5) (mk-fp-unit 6 'forge 126.5 59.5)
             (mk-fp-unit 7 'photon-cannon 122.0 54.0 #:bp progress) (mk-fp-unit 8 'pylon 126.0 54.0))
       (for/list ([i (in-range lings)]) (mk-fp-unit (+ 100 i) 'zergling 114.0 y))
       '() #:race 'Protoss #:minerals bank #:vespene 70 #:supply-used used #:supply-cap 31))
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-bo-step-input
      #:frame 3720 #:enemy-race 'Zerg #:minerals bank #:gas 70 #:supply-used used #:supply-cap 31
      #:mineral-harvesters 19 #:gas-harvesters 3 #:ready-bldgs (if (< progress 1.0) (hash-remove ready 'photon-cannon) ready)
      #:total-bldgs (hash-set ready 'photon-cannon (add1 pending))
      #:open-slots (hasheq 'worker 16 'gateway 1 'townhall-any 1)
      #:units (hasheq 'probe 22 'zealot (length guards)) #:perception fp #:owm belief
      #:anchors-xy (hasheq 'main (cons 124.5 48.5) 'natural (cons 105.5 62.5)))))
  (define (cannon? out)
    (orders-have-sym? (macro-step-output-orders out) 'photon-cannon))
  (check-true (cannon? (recover 150 '(54.0) #:wave 8)))
  (define tight (recover 149 '(54.0) #:wave 8))
  (check-false (cannon? tight))
  (check-equal? (ledger-request-id (ledger-reservation-req (car (macro-step-output-reservations tight))))
                'photon-cannon)
  (for ([out (list (recover 300 '(54.0))
                   (recover 300 '() #:wave 8)
                   (recover 300 '(54.0 55.0) #:wave 8)
                   (recover 300 '(54.0) #:wave 8 #:y 150.0)
                   (recover 300 '(54.0) #:wave 8 #:cannon-progress 0.5)
                   (recover 300 '(54.0) #:wave 8 #:pending 1))])
    (check-false (cannon? out))
    (check-false (for/or ([rv (macro-step-output-reservations out)])
                   (eq? (ledger-request-id (ledger-reservation-req rv)) 'photon-cannon))))
  (define (expanding? out)
    (or (orders-have-sym? (macro-step-output-orders out) 'nexus)
        (for/or ([rv (macro-step-output-reservations out)])
          (eq? (ledger-request-id (ledger-reservation-req rv)) 'nexus))))
  (for ([bank '(325 800)])
    (check-false (expanding? (recover bank '())))
    (check-false (expanding? (recover bank '(54.0 140.0))))
    (check-true (expanding? (recover bank '(54.0 55.0))))
    (check-true (expanding? (recover bank '() #f)))))

;; Arena 5210183 (PvP) and 5208630 (PvZ) reached three Cannons and
;; 17 Probes. Supply could not advance until a combat producer started.
(test-case "Cannon openings continue under the Probe cap"
  (define (opening foe count)
    (define rt (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t
                                      #:cheese-profile (if (eq? foe 'Zerg) 'pvz-cannon-rush 'pvp-cannon-rush)))
    (define grid (hash 'width 200 'height 200 'pathing-ref (lambda (x y) 1)
                       'placement-ref (lambda (x y) 1) 'height-ref (lambda (x y) 125)))
    (define base
      (hash 'race 'Protoss 'enemy-race foe 'map-grids grid
            'mineral-harvesters 15 'gas-harvesters 0 'minerals 550 'gas 0 'supply-used 17 'supply-cap 39
            'base-x 37.5 'base-y 145.5 'natural-x 58.5 'natural-y 134.5 'enemy-x 37.5 'enemy-y 34.5
            'enemy-exp-x 58.5 'enemy-exp-y 45.5
            'ally-buildings
            (append (list (mk-fp-unit 1 'nexus 37.5 145.5 #:hp 1000 #:max-hp 1000)
                          (mk-fp-unit 2 'pylon 50.0 137.0 #:hp 200 #:max-hp 200)
                          (mk-fp-unit 3 'forge 45.5 137.5 #:hp 400 #:max-hp 400)
                          (mk-fp-unit 4 'pylon 61.0 39.0)
                          (mk-fp-unit 5 'pylon 57.0 33.0))
                    (for/list ([pt (in-list (take '((61.0 . 37.0) (64.0 . 35.0) (66.0 . 35.0)) count))]
                               [i (in-naturals 6)])
                      (mk-fp-unit i 'photon-cannon (car pt) (cdr pt))))
            'ally-units (append (list (mk-fp-unit 10 'probe 60.0 34.0) (mk-fp-unit 11 'probe 65.0 38.0))
                         (for/list ([i (in-range 15)]) (mk-fp-unit (+ 12 i) 'probe (+ 34.0 (* 0.45 i)) 148.5)))
            'enemy-buildings '() 'enemy-units '()
            'mineral-patches (for/list ([i (in-range 8)]) (hash 'id (+ 500 i) 'type 'mineral-field 'x (+ 34.0 i) 'y 152.0 'mineral-contents 1500))))
    ;; Accept a move to the natural, then report that builder at the site.
    (define arrived #f)
    (define (tick frame)
      (define units
        (for/list ([u (in-list (hash-ref base 'ally-units))])
          (if (equal? arrived (hash-ref u 'id))
              (hash-set* u 'x 60.0 'y 135.0)
              u)))
      (define obs (hash-set* base 'frame frame 'ally-units units))
      (define step (step-live-bot-runtime! rt obs))
      (fairplay-step-result-wire-unit-commands (hash-ref step 'fairplay-step-result)))
    (for*/list ([frame (in-range 3200 3320 4)]
                [cmd (in-list (tick frame))])
      (define ability (fairplay-unit-cmd-ability-id cmd))
      (when (and (= ability 16) (<= 57 (fairplay-unit-cmd-target-x cmd) 62)
                 (<= 132 (fairplay-unit-cmd-target-y cmd) 137))
        (set! arrived (car (fairplay-unit-cmd-unit-tags cmd))))
      ability))
  (for ([foe '(Protoss Zerg)])
    (check-not-false (memv 887 (opening foe 2))) ; third Cannon
    (define orders (opening foe 3))
    (check-not-false (memv 883 orders)) ; Gateway
    (check-false (memv 887 orders))
    (when (eq? foe 'Zerg) (check-not-false (memv 880 orders))))) ; Nexus

(test-case "A capped Protoss opening can reach its first Gateway on Probes alone"
  (for ([pb (in-list CHEESE-PLAYBOOKS)] #:when (eq? (bo-playbook-race pb) 'Protoss))
    (define cap (bo-cheese-meta-worker-cap (bo-playbook-cheese-meta pb)))
    (for ([s (in-list (bo-playbook-steps pb))]
          #:final (eq? (bo-step-target-sym s) 'gateway))
      (define t (bo-step-trigger s))
      (when (eq? (bo-trigger-kind t) 'supply)
        (check-true (<= (bo-trigger-threshold t) cap)
                    (format "~a at ~a" (bo-playbook-id pb) (bo-step-target-sym s)))))))

(test-case "After a Forge rush ends, use the scouted early Pool before the first Zerglings hatch"
  (define pb (lookup-playbook-by-id 'pvz-cannon-rush))
  (define (defend bank north? #:gas [gas 1] #:second? [second? #f]
                  #:released? [released? #t] #:pool? [pool? #t] #:wall [wall #f])
    (define st (make-macro-engine-state))
    (define owm (make-opponent-world-model 'Zerg))
    (define (y v) (if north? (- 207.0 v) v))
    (define workers (for/list ([i (in-range 17)]) (mk-fp-unit (+ 10 i) 'probe 125.0 (y 47.0))))
    (define buildings
      (list (mk-fp-unit 1 'nexus 124.0 (y 48.0))
            (mk-fp-unit 2 'pylon 121.0 (y 58.0))
            (mk-fp-unit 3 'forge 126.0 (y 59.0))
            (mk-fp-unit 4 'pylon 106.0 (y (if wall 58.0 161.0))
                        #:bp (if (eq? wall 'ready) 1.0 0.9))))
    (define scout
      (append (list (mk-fp-unit 200 'hatchery 124.0 (y 159.0)))
              (if pool? (list (mk-fp-unit 201 'spawning-pool 123.0 (y 165.0))) '())
              (if second? (list (mk-fp-unit 202 'hatchery 105.0 (y 145.0) #:bp 0.2)) '())
              (for/list ([i (in-range gas)])
                (mk-fp-unit (+ 210 i) 'extractor (+ 119.0 (* i 12.0)) (y 166.0)))))
    (define (tick frame seen override)
      (define belief
        (step-opponent-world-model!
         owm (hasheq 'frame frame 'enemy-race 'Zerg 'base-x 124.0 'base-y (y 48.0)
                     'enemy-x 124.0 'enemy-y (y 159.0) 'enemy-exp-x 105.0 'enemy-exp-y (y 145.0)
                     'ally-units workers 'enemy-units '() 'enemy-buildings seen)))
      (define fp (build-frame-perception frame workers buildings '() seen
                                         #:race 'Protoss #:minerals bank #:vespene 0
                                         #:supply-used 17 #:supply-cap 23))
      (step-macro-engine!
       st (mk-bo-step-input
           #:frame frame #:enemy-race 'Zerg #:minerals bank #:gas 0 #:supply-used 17
           #:mineral-harvesters 15 #:gas-harvesters 0
           #:ready-bldgs (hasheq 'nexus 1 'pylon (if (eq? wall 'ready) 2 1) 'forge 1)
           #:total-bldgs (hasheq 'nexus 1 'pylon 2 'forge 1)
           #:open-slots (hasheq 'worker 15 'townhall-any 1)
           #:units (hasheq 'probe 17) #:perception fp #:owm belief #:override-playbook override
           #:anchors-xy (hasheq 'main (cons 124.0 (y 48.0)) 'natural (cons 105.0 (y 62.0))
                                'proxy (cons 106.0 (y 161.0)) 'enemy (cons 124.0 (y 159.0))))))
    (void (tick 1628 '() pb))
    (tick 1652 scout (and (not released?) pb)))
  (define (home-cannons out)
    (for/list ([o (in-list (macro-step-output-orders out))]
               #:when (and (eq? (macro-order-sym o) 'photon-cannon)
                           (eq? (macro-order-placement-directive o) 'main)))
      (macro-order-hint-xy o)))
  (for ([north? '(#t #f)])
    (define funded (defend 150 north?))
    (check-equal? (home-cannons funded) (list (cons 124.0 (if north? 159.0 48.0))))
    (check-false (orders-have-sym? (macro-step-output-orders funded) 'gateway))
    (define tight (defend 149 north? #:gas 0))
    (check-equal? (ledger-request-id (ledger-reservation-req (car (macro-step-output-reservations tight))))
                  'photon-cannon)
    (for ([out (list tight funded)])
      (check-equal?
       (for/sum ([rv (in-list (macro-step-output-reservations out))]
                 #:when (eq? 'gateway (ledger-request-id (ledger-reservation-req rv))))
         (ledger-request-min-cost (ledger-reservation-req rv)))
       150))
    (for ([wall '(#f warping ready)])
      (define both (defend 300 north? #:wall wall))
      (check-equal? (home-cannons both) (home-cannons funded))
      (check-equal?
       (for/list ([o (in-list (macro-step-output-orders both))] #:when (eq? (macro-order-sym o) 'gateway))
         (macro-order-placement-directive o))
       (list (if (eq? wall 'ready) 'natural-wall 'main))))
    (check-equal? (macro-step-output-posture (defend 300 north? #:released? #f)) 'cheese-commit)
    (for ([out (list (defend 300 north? #:gas 2) (defend 300 north? #:second? #t)
                     (defend 300 north? #:pool? #f) (defend 300 north? #:released? #f))])
      (check-equal? (home-cannons out) '()))))

(test-case "A Forge opening can defend home against an early Zergling wave before a Gateway is ready"
  (define pb (lookup-playbook-by-id 'pvz-cannon-rush))
  (define main (cons 124.0 48.0))
  (define (opening bank lings #:frame [frame 1772] #:forge? [forge? #t]
                   #:power? [power? #t] #:cannon [cannon #f] #:pending [pending 0]
                   #:playbook [playbook #f] #:state [st (make-macro-engine-state)])
    (define buildings
      (append (list (mk-fp-unit 1 'nexus 124.0 48.0)
                    (mk-fp-unit 2 'pylon 121.0 58.0 #:bp (if power? 1.0 0.5))
                    (mk-fp-unit 3 'forge 126.0 59.0 #:bp (if forge? 1.0 0.8)))
              (if cannon (list (mk-fp-unit 4 'photon-cannon 124.0 cannon #:bp 0.3)) '())))
    (define fp
      (build-frame-perception
       frame (for/list ([i (in-range 17)]) (mk-fp-unit (+ 10 i) 'probe 125.0 47.0))
       buildings (for/list ([i (in-range lings)]) (mk-fp-unit (+ 100 i) 'zergling 124.0 155.0))
       (list (mk-fp-unit 200 'hatchery 124.0 159.0) (mk-fp-unit 201 'spawning-pool 123.0 165.0))
       #:race 'Protoss #:minerals bank #:vespene 0 #:supply-used 17 #:supply-cap 23))
    (step-macro-engine!
     st (mk-bo-step-input
         #:frame frame #:enemy-race 'Zerg #:minerals bank #:gas 0 #:supply-used 17
         #:mineral-harvesters 15 #:gas-harvesters 0
         #:ready-bldgs (hasheq 'nexus 1 'pylon (if power? 1 0) 'forge (if forge? 1 0))
         #:total-bldgs (hasheq 'nexus 1 'pylon 1 'forge 1 'photon-cannon (+ pending (if cannon 1 0)))
         #:open-slots (hasheq 'worker 15 'townhall-any 1)
         #:units (hasheq 'probe 17) #:perception fp #:override-playbook playbook
         #:anchors-xy (hasheq 'main main 'natural (cons 105.0 62.0) 'proxy (cons 122.0 145.0)
                              'enemy (cons 124.0 159.0)))))
  (define (cannons out)
    (filter (lambda (o) (eq? (macro-order-sym o) 'photon-cannon)) (macro-step-output-orders out)))
  (define (fallback bank [st (make-macro-engine-state)])
    (void (opening bank 0 #:frame 1716 #:playbook pb #:state st))
    (opening bank 4 #:state st))
  ;; Once the first wave clears and Warp Gate is underway, recovery and
  ;; the economy planner must share the same 400 minerals for the natural.
  (define recovery (make-macro-engine-state))
  (void (fallback 150 recovery))
  (define held
    (hasheq 'nexus 1 'pylon 2 'gateway 1 'assimilator 1 'cybernetics-core 1
            'forge 1 'photon-cannon 1))
  (define recovering
    (step-macro-engine!
     recovery
     (struct-copy macro-step-input
       (mk-bo-step-input
        #:frame 4928 #:enemy-race 'Zerg #:minerals 325 #:gas 70 #:supply-used 22 #:supply-cap 31
        #:mineral-harvesters 19 #:gas-harvesters 3 #:ready-bldgs held #:total-bldgs held
        #:open-slots (hasheq 'worker 16 'gateway 1 'townhall-any 1)
        #:units (hasheq 'probe 22) #:anchors-xy (hasheq 'main main 'natural (cons 105.0 62.0)))
       [pending-upgrades '(warp-gate-research)])))
  (check-equal? (for/list ([rv (in-list (macro-step-output-reservations recovering))]
                           #:when (eq? (ledger-request-id (ledger-reservation-req rv)) 'nexus))
                  (ledger-request-min-cost (ledger-reservation-req rv)))
                '(400))
  (define tight (fallback 149))
  (check-equal? (cannons tight) '())
  (check-equal? (ledger-request-id (ledger-reservation-req (car (macro-step-output-reservations tight))))
                'photon-cannon)
  (define funded (fallback 150))
  (check-equal? (length (cannons funded)) 1)
  (define order (car (cannons funded)))
  (check-equal? (macro-order-placement-directive order) 'main)
  (check-equal? (macro-order-hint-xy order) main)
  (check-equal? (macro-order-tier order) 'T0-survival)
  (check-true (orders-have-sym? (macro-step-output-orders (fallback 300)) 'gateway))
  (check-equal? (length (cannons (opening 300 4 #:cannon 145.0))) 1)
  (for ([out (list (opening 300 0) (opening 300 2) (opening 300 4 #:frame 3300)
                   (opening 300 4 #:forge? #f) (opening 300 4 #:power? #f)
                   (opening 300 4 #:cannon 54.0) (opening 300 4 #:pending 1)
                   (opening 300 4 #:playbook pb))])
    (check-equal? (cannons out) '())))

(test-case "A confirmed early Pool prioritizes a free Gateway and keeps backup power near the defense"
  (define (opening cash #:home? [home? #f] #:core? [core? #f] #:supply [supply 19]
                   #:lings [lings 6] #:busy? [busy? #f] #:expanding? [expanding? #f])
    (define buildings
      (append (list (mk-fp-unit 1 'nexus 124.5 48.5)
                    (mk-fp-unit 2 'pylon (if home? 121.0 91.0) 55.0)
                    (mk-fp-unit 3 'gateway (if home? 116.5 88.5) 58.5)
                    (mk-fp-unit 4 'assimilator 131.5 51.5))
              (if core? (list (mk-fp-unit 5 'cybernetics-core (if home? 116.5 85.5) 54.5 #:bp 0.3)) '())
              (if expanding? (list (mk-fp-unit 6 'nexus 95.5 51.5 #:bp 0.2)) '())))
    (define fp
      (build-frame-perception
       2300 (for/list ([i (in-range supply)]) (mk-fp-unit (+ 10 i) 'probe 124.0 44.0))
       buildings (for/list ([i (in-range lings)]) (mk-fp-unit (+ 100 i) 'zergling 124.0 155.0))
       (list (mk-fp-unit 200 'hatchery 124.0 159.0) (mk-fp-unit 201 'spawning-pool 123.0 165.0))
       #:race 'Protoss #:minerals cash #:vespene 70 #:supply-used supply #:supply-cap 23))
    (define ready (hasheq 'nexus 1 'pylon 1 'gateway 1 'assimilator 1))
    (step-macro-engine!
     (make-macro-engine-state)
     (mk-bo-step-input
      #:frame 2300 #:enemy-race 'Zerg #:minerals cash #:gas 70 #:supply-used supply
      #:mineral-harvesters (- supply 3) #:gas-harvesters 3 #:ready-bldgs ready
      #:total-bldgs (hash-set* ready 'nexus (if expanding? 2 1) 'cybernetics-core (if core? 1 0))
      #:open-slots (hasheq 'worker 16 'gateway (if busy? 0 1))
      #:units (hasheq 'probe supply) #:perception fp
      #:anchors-xy (hasheq 'main (cons 124.5 48.5) 'natural (cons 95.5 51.5)
                           'wall (cons 90.5 58.5) 'enemy (cons 124.5 159.5)))))
  (define (placement out sym)
    (for/first ([o (in-list (macro-step-output-orders out))] #:when (eq? sym (macro-order-sym o)))
      (macro-order-placement-directive o)))
  (for ([bank '(100 150)])
    (define out (opening bank))
    (check-true (orders-have-sym? (macro-step-output-orders out) 'zealot))
    (check-false (placement out 'cybernetics-core))
    (check-equal? (ledger-request-id (ledger-reservation-req (car (macro-step-output-reservations out))))
                  'cybernetics-core))
  (for ([out (list (opening 150 #:lings 2) (opening 150 #:busy? #t) (opening 250))])
    (check-equal? (placement out 'cybernetics-core) 'natural-wall))
  (for ([supply '(19 20)])
    (check-equal? (placement (opening 250 #:core? #t #:home? #t #:supply supply) 'pylon) 'main))
  (check-equal? (placement (opening 250 #:core? #t) 'pylon) 'natural-wall)
  (check-equal? (placement (opening 250 #:core? #t #:home? #t #:expanding? #t) 'pylon) 'natural-wall))

(test-case "An approaching Ling wave needs the last two supply for the second Zealot"
  (define (scenario #:cash [cash 115] #:free [free 2] #:busy? [busy? #f]
                  #:before? [before? #f] #:pylon-in [power 10.0]
                  #:lings [lings 4] #:ready? [ready? #f] #:incoming? [incoming? #t])
    (define used (- 23 free))
    (define probes (- used 2))
    (define buildings
      (list (mk-fp-unit 1 'nexus 124.5 48.5)
            (mk-fp-unit 2 'pylon 100.0 63.0)
            (mk-fp-unit 3 'gateway 99.5 67.5)
            (mk-fp-unit 4 'assimilator 131.5 51.5)
            (mk-fp-unit 5 'cybernetics-core 95.5 62.5 #:bp (if ready? 1.0 0.2))
            (mk-fp-unit 6 'gateway 105.5 62.5 #:bp 0.4)
            (mk-fp-unit 7 'pylon 104.0 67.0 #:bp 0.4)))
    (define fp
      (build-frame-perception
       2360 (append (if before? '() (list (mk-fp-unit 8 'zealot 100.0 65.0)))
                    (for/list ([i (in-range probes)]) (mk-fp-unit (+ 10 i) 'probe 124.0 44.0)))
       buildings (for/list ([i (in-range lings)])
                   (mk-fp-unit (+ 100 i) 'zergling (if incoming? 84.0 124.0) (if incoming? 75.0 155.0)))
       (list (mk-fp-unit 200 'hatchery 124.0 159.0) (mk-fp-unit 201 'spawning-pool 123.0 165.0))
       #:race 'Protoss #:minerals cash #:vespene 84 #:supply-used used #:supply-cap 23))
    (define ready (hasheq 'nexus 1 'pylon 1 'gateway 1 'assimilator 1 'cybernetics-core (if ready? 1 0)))
    (define input
      (mk-bo-step-input
       #:frame 2360 #:enemy-race 'Zerg #:minerals cash #:gas 84 #:supply-used used #:pending-supply 8
       #:mineral-harvesters (- probes 3) #:gas-harvesters 3 #:ready-bldgs ready
       #:total-bldgs (hash-set* ready 'gateway 2 'pylon 2 'cybernetics-core 1)
       #:open-slots (hasheq 'townhall 1 'townhall-any 1 'worker 16 'gateway (if (or busy? before?) 0 1))
       #:units (hasheq 'probe probes 'zealot (if before? 0 1)) #:perception fp
       #:override-playbook (lookup-playbook-by-id 'PvZ-ANTI-EARLY-POOL)
       #:anchors-xy (hasheq 'main (cons 124.5 48.5) 'natural (cons 95.5 51.5)
                            'wall (cons 100.0 65.0) 'enemy (cons 124.5 159.5))))
    (struct-copy macro-step-input input
                 [slot-next-free-sec (hasheq 'gateway (if (or before? busy?) 1.0 0.0))]
                 [in-progress-etas-sec (hasheq 'pylon power 'cybernetics-core 30.0)]))
  ;; Isolate the build order from the economy governor's own worker cap.
  (define (probe-held? input)
    (define state (make-macro-engine-state))
    (define ledger (make-resource-ledger input))
    (define-values (world scouts) (build-bo-eval-world-and-scouts state input))
    (run-bo-executor! state ledger input world scouts)
    (refusal-active? (resource-ledger-physical-refusals ledger) 'probe (macro-step-input-frame input)))
  (check-true (probe-held? (scenario #:before? #t)))
  (check-false (probe-held? (scenario #:before? #t #:pylon-in 0.5)))
  (check-false (probe-held? (scenario #:before? #t #:free 3)))
  (check-false (probe-held? (scenario #:before? #t #:incoming? #f)))
  (define (run inputs)
    (for/list ([input (in-list inputs)])
      (macro-step-output-orders (step-macro-engine! (make-macro-engine-state) input))))
  (define (reinforced? out)
    (for/or ([order (in-list out)])
      (eq? (macro-order-reason order) 'early-pool-reinforcement)))
  (for ([out (run (list (scenario #:incoming? #f) (scenario #:lings 2) (scenario #:ready? #t)))])
    (check-false (reinforced? out)))
  (for ([out (run (list (scenario) (scenario #:cash 155)))])
    (check-true (reinforced? out))
    (check-true (orders-have-sym? out 'zealot))
    (check-false (orders-have-sym? out 'probe)))
  (for ([out (run (list (scenario #:free 1) (scenario #:busy? #t) (scenario #:cash 95)))])
    (check-false (orders-have-sym? out 'zealot))))

(test-case "Home Cannons cover the Nexus and each other with or without terrain data"
  (define flat (hash 'width 200 'height 200 'pathing-ref (lambda (x y) 1)
                     'placement-ref (lambda (x y) 1) 'height-ref (lambda (x y) 125)))
  (for ([grid (list flat #f)])
    (define rt (make-live-bot-runtime #:race 'Protoss #:cheese-mode? #t #:cheese-profile 'pvz-cannon-rush))
    (define (step f)
      (define followup? (>= f 4360))
      (define obs
        (hash 'frame f 'race 'Protoss 'enemy-race 'Zerg 'map-grids grid
              'mineral-harvesters 16 'gas-harvesters 0 'minerals 275 'gas 0 'supply-used (if followup? 19 17) 'supply-cap (if followup? 31 23)
              'base-x 124.0 'base-y 48.0 'natural-x 105.0 'natural-y 62.0 'enemy-x 124.0 'enemy-y 159.0
              'ally-buildings
              (append (if followup?
                          (list (mk-fp-unit 4 'gateway 116.0 58.0)
                                (mk-fp-unit 5 'pylon 126.0 54.0)
                                (mk-fp-unit 6 'cybernetics-core 120.0 61.0)
                                (mk-fp-unit 7 'photon-cannon 122.0 54.0))
                          '())
                      (list (mk-fp-unit 1 'nexus 124.0 48.0 #:hp 1000 #:max-hp 1000)
                                    (mk-fp-unit 2 'pylon 121.0 58.0 #:hp 200 #:max-hp 200)
                                    (mk-fp-unit 3 'forge 126.0 59.0 #:hp 400 #:max-hp 400)))
              'ally-units (cons (if followup? (mk-fp-unit 70 'zealot 119.0 53.0)
                                     (mk-fp-unit 9 'probe 121.0 151.0))
                                (for/list ([i (in-range 16)])
                                  (hash-set (mk-fp-unit (+ 10 i) 'probe 126.0 (+ 45.0 (* 0.3 i)))
                                            'order-ability-id 3666)))
              'enemy-units (cond [followup?
                                  (for/list ([i (in-range 8)])
                                    (mk-fp-unit (+ 100 i) 'zergling (+ 114.0 (* i 0.2)) 60.0))]
                                 [(< f 1760) '()]
                                 [else (for/list ([i (in-range 4)])
                                         (mk-fp-unit (+ 100 i) 'zergling 124.0 155.0))])
              'enemy-buildings (list (mk-fp-unit 200 'hatchery 124.0 159.0)
                                     (mk-fp-unit 201 'spawning-pool 123.0 165.0))
              'mineral-patches (for/list ([i (in-range 8)])
                                 (hash 'id (+ 500 i) 'type 'mineral-field 'x (+ 120.0 i) 'y 40.0
                                       'mineral-contents 1500))))
      (define res (step-live-bot-runtime! rt obs))
      (fairplay-step-result-wire-unit-commands (hash-ref res 'fairplay-step-result)))
    (define cmd
      (for*/first ([f (in-range 1716 1804 4)] [c (in-list (step f))]
                   #:when (= (fairplay-unit-cmd-ability-id c) 887))
        c))
    (check-not-false cmd)
    (check-equal? (rt-cheese-phase rt) 'fallback)
    (define x (fairplay-unit-cmd-target-x cmd))
    (define y (fairplay-unit-cmd-target-y cmd))
    (define (dist a b) (sqrt (+ (expt (- x a) 2) (expt (- y b) 2))))
    (check-true (and (integer? x) (integer? y)))
    (check-true (<= (dist 121.0 58.0) 6.45))
    (check-true (<= (dist 124.0 48.0) 7.0))
    (define second
      (for*/first ([f (in-range 4360 4448 4)] [c (in-list (step f))]
                   #:when (= (fairplay-unit-cmd-ability-id c) 887))
        c))
    (check-not-false second)
    (define (distance-to px py)
      (sqrt (+ (sqr (- (fairplay-unit-cmd-target-x second) px))
               (sqr (- (fairplay-unit-cmd-target-y second) py)))))
    (check-true (<= 2.0 (distance-to 122.0 54.0) 7.0))
    (check-true (<= (min (distance-to 121.0 58.0) (distance-to 126.0 54.0)) 6.45))))

(test-case "W69-P1-4 (#5191542/#5191543): pvp-proxy-robo-immortal graduates to 2-base 4-Gate + Robo + continuous Probes without Stargate/2nd-Robo stall"
  (define robo-pb (lookup-playbook-by-id 'pvp-proxy-robo-immortal))
  (define owm-pvp-2b
    (opponent-world-summary
     5936 'Protoss 2 2 2 44 0 #f #f #f #f
     1900 420 120 80 0 0 0 4 1500 0 0 1 1500 1 2 #f #f #f #f #f 0 0
     (hasheq 'stalker 6 'zealot 4 'immortal 1)
     (hasheq 'nexus 2 'gateway 4 'robotics-facility 1 'shield-battery 1)))
  ;; (a) At t=265s (f=5936 = hit-min+40s) vs stabilized 2-base Protoss: graduates into PvP-2GATE-EXPAND-BLINK-IMMORTAL
  ;;     and immediately schedules Natural Nexus!
  (define st-probo (make-macro-engine-state))
  (define fp-probo-1b
    (build-frame-perception
     5936
     (list (mk-fp-unit 69201 'probe 32.0 32.0 #:hp 20.0 #:max-hp 20.0 #:shield 20.0 #:max-shield 20.0)
           (mk-fp-unit 69202 'immortal 100.0 100.0 #:hp 200.0 #:max-hp 200.0 #:shield 100.0 #:max-shield 100.0))
     (list (mk-fp-unit 69210 'nexus 32.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 69211 'pylon 36.0 35.0 #:hp 200.0 #:max-hp 200.0 #:shield 200.0 #:max-shield 200.0)
           (mk-fp-unit 69212 'gateway 38.0 35.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0)
           (mk-fp-unit 69213 'gateway 41.0 35.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0)
           (mk-fp-unit 69214 'cybernetics-core 36.0 38.0 #:hp 550.0 #:max-hp 550.0 #:shield 550.0 #:max-shield 550.0))
     '() '() #:race 'Protoss #:minerals 440 #:vespene 120 #:supply-used 36 #:supply-cap 47))
  (define inp-probo-bail
    (macro-step-input
     5936 'Protoss 'Protoss 440 120 36 47 0 0 16 6
     (hasheq 'nexus 1 'pylon 4 'assimilator 2 'gateway 2 'cybernetics-core 1 'robotics-facility 1)
     (hasheq 'nexus 1 'pylon 4 'assimilator 2 'gateway 2 'cybernetics-core 1 'robotics-facility 1)
     (hasheq 'probe 22 'stalker 4 'immortal 1)
     (hasheq 'probe 22 'stalker 4 'immortal 1)
     '(warp-gate-research) '()
     (hasheq 'worker 16 'townhall-any 1 'gateway 0 'robotics-facility 0)
     (hasheq) (hasheq) #f fp-probo-1b owm-pvp-2b robo-pb
     (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))))
  (check-single-natural inp-probo-bail 'nexus)
  (define out-probo-bail (step-macro-engine! st-probo inp-probo-bail))
  (check-equal? (bo-playbook-id (bo-front-result-active-playbook (macro-step-output-bo-front out-probo-bail)))
                'PvP-2GATE-EXPAND-BLINK-IMMORTAL
                "W69-P1-4: pvp-proxy-robo-immortal graduates to PvP-2GATE-EXPAND-BLINK-IMMORTAL at >= 265s vs 2-base opponent")
  (check-true (orders-have-sym? (macro-step-output-orders out-probo-bail) 'nexus)
              "W69-P1-4: graduated pvp-proxy-robo-immortal schedules Natural Nexus immediately")

  ;; (b) Post-bailout on 2 bases with 26 Probes, 2 Gateways, 1 Robo, 560M/260G banked:
  ;;     trains continuous Probes on open Nexuses, scales Gateways toward 4-Gate, and blocks premature Stargate/2nd Robo!
  (define fp-probo-2b
    (build-frame-perception
     7616
     (list (mk-fp-unit 69221 'probe 32.0 32.0 #:hp 20.0 #:max-hp 20.0 #:shield 20.0 #:max-shield 20.0)
           (mk-fp-unit 69222 'stalker 54.0 32.0 #:hp 80.0 #:max-hp 80.0 #:shield 80.0 #:max-shield 80.0))
     (list (mk-fp-unit 69230 'nexus 32.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 69231 'nexus 54.0 32.0 #:hp 1000.0 #:max-hp 1000.0 #:shield 1000.0 #:max-shield 1000.0)
           (mk-fp-unit 69232 'pylon 36.0 35.0 #:hp 200.0 #:max-hp 200.0 #:shield 200.0 #:max-shield 200.0)
           (mk-fp-unit 69233 'gateway 38.0 35.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0)
           (mk-fp-unit 69234 'gateway 41.0 35.0 #:hp 500.0 #:max-hp 500.0 #:shield 500.0 #:max-shield 500.0)
           (mk-fp-unit 69235 'cybernetics-core 36.0 38.0 #:hp 550.0 #:max-hp 550.0 #:shield 550.0 #:max-shield 550.0)
           (mk-fp-unit 69236 'robotics-facility 40.0 40.0 #:hp 450.0 #:max-hp 450.0 #:shield 450.0 #:max-shield 450.0))
     '() '() #:race 'Protoss #:minerals 560 #:vespene 260 #:supply-used 46 #:supply-cap 70))
  (define inp-probo-2b
    (macro-step-input
     7616 'Protoss 'Protoss 560 260 46 70 0 0 20 6
     (hasheq 'nexus 2 'pylon 6 'assimilator 3 'gateway 2 'cybernetics-core 1 'robotics-facility 1)
     (hasheq 'nexus 2 'pylon 6 'assimilator 3 'gateway 2 'cybernetics-core 1 'robotics-facility 1)
     (hasheq 'probe 26 'stalker 6 'immortal 2)
     (hasheq 'probe 26 'stalker 6 'immortal 2)
     '(warp-gate-research) '()
     (hasheq 'worker 20 'townhall-any 2 'gateway 0 'warp-gate 0 'robotics-facility 0)
     (hasheq) (hasheq) #f fp-probo-2b owm-pvp-2b #f
     (hasheq 'main (cons 32.0 32.0) 'natural (cons 54.0 32.0))))
  (define out-probo-2b (step-macro-engine! st-probo inp-probo-2b))
  (check-true (orders-have-sym? (macro-step-output-orders out-probo-2b) 'probe)
              "W69-P1-4 (#5191543): post-bailout 2-base Protoss trains continuous Probes on open Nexuses")
  (check-true (orders-have-sym? (macro-step-output-orders out-probo-2b) 'gateway)
              "W69-P1-4 (#5191542): post-bailout 2-base Protoss scales Gateways toward 4-Gate + Robo")
  (check-false (orders-have-sym? (macro-step-output-orders out-probo-2b) 'stargate)
               "W69-P1-4 (#5191542): post-bailout PvP refuses premature Stargate before 4 Gateways")
  (check-false (orders-have-sym? (macro-step-output-orders out-probo-2b) 'robotics-facility)
               "W69-P1-4 (#5191542): post-bailout PvP refuses premature 2nd Robo before 4 Gateways")

  (define (recovery n active bases frame #:pending [pending 0] #:lost [lost 0] #:bank [bank 560])
    (define st (make-macro-engine-state))
    (void (step-macro-engine! st inp-probo-bail))
    (define ths
      (for/list ([i (in-range bases)])
        (hash-set (mk-fp-unit (+ 101 i) 'nexus (+ 32.0 (* i 22.0)) 32.0) 'orders
                  (if (< i pending) (list (hash 'ability-id 1006)) '()))))
    (define fp
      (build-frame-perception
       frame (for/list ([i (in-range n)]) (mk-fp-unit (+ 500 i) 'probe 32.0 32.0))
       ths '() '() #:race 'Protoss #:minerals bank #:vespene 260
       #:supply-used (+ n pending 35) #:supply-cap 200))
    (define buildings (hash-set* (macro-step-input-ready-bldg-counts inp-probo-2b)
                                 'nexus bases 'assimilator (* 2 bases)))
    (define input
      (struct-copy macro-step-input inp-probo-2b
                   [frame frame] [minerals bank] [perception fp] [supply-used (+ n pending 35)] [supply-cap 200]
                   [mineral-harvesters (- active 6)] [gas-harvesters 6]
                   [unit-counts (hasheq 'probe (+ n pending) 'stalker 15)]
                   [produced-unit-counts (hasheq 'probe (+ n pending lost) 'stalker 15)]
                   [ready-bldg-counts buildings] [total-bldg-counts buildings]
                   [open-slots (hasheq 'townhall-any (- bases pending) 'worker active)]))
    (step-macro-engine! st input))
  (define (probe-orders out)
    (filter (lambda (o) (eq? (macro-order-sym o) 'probe)) (macro-step-output-orders out)))
  ;; Even with open Nexuses, temporarily idle workers still occupy supply.
  (for ([bank '(50 150 300 560)])
    (define excess (recovery 112 40 3 22880 #:bank bank))
    (check-true (< (macro-step-output-worker-target excess) 112))
    (check-equal? (probe-orders excess) '()))
  (check-equal? (probe-orders (recovery 82 24 2 14784)) '())
  ;; After actual losses, keep both Nexuses training ahead of a Gateway.
  (define rebuild (recovery 26 26 2 7616 #:lost 92 #:bank 150))
  (check-equal? (for/sum ([o (in-list (probe-orders rebuild))]) (macro-order-count o)) 2)
  ;; One queued Probe is visible in both the Nexus order and the unit count.
  ;; With two bases and four Assimilators, priority recovery ends at 44.
  (define (priority-probes n)
    (for/sum ([o (in-list (probe-orders (recovery n 20 2 9000 #:pending 1)))]
              #:when (eq? (macro-order-reason o) 'post-bailout-probe-recovery))
      (macro-order-count o)))
  (check-equal? (priority-probes 42) 1)
  (check-equal? (priority-probes 43) 0))))

(define fails (run-tests w63-p0-1-tests))
(when (> fails 0)
  (exit 1))
(printf "[BO_EXECUTOR_TESTS] ALL PASSED\n")
