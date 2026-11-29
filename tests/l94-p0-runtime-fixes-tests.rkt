#lang racket/base

;; =============================================================================
;; Loop 94B P0/P1 Runtime Verification Suite (`lib/bot-runtime.rkt`):
;;   T1a-T1d (P0-3b) : Terran Depot wall door ignores <3 scouting workers
;;                     unless worker-rush-active?, lowers cleanly past a lone
;;                     scout worker, and still raises vs >=3 workers or any
;;                     enemy ground combat unit.
;;   T2a-T2c (P1-2b) : Protoss Fleet Beacon Stargate alignment: trains Tempest
;;                     (never Carrier) against enemy Tempests, never deadlocks
;;                     vs enemy capital air, and trains Carrier cleanly in
;;                     non-Tempest late-game Skytoss.
;; =============================================================================

(require racket/list
         "../lib/bot-runtime.rkt")

(define pass-count 0)
(define fail-count 0)

(define (check-test name pred [detail ""])
  (if pred
      (begin
        (set! pass-count (add1 pass-count))
        (printf "  [PASS] ~a\n" name))
      (begin
        (set! fail-count (add1 fail-count))
        (printf "  [FAIL] ~a :: ~a\n" name detail))))

(define (mk-u id sym x y
              #:hp [hp 100.0]
              #:shield [sh 0.0]
              #:build-progress [bp 1.0]
              #:order-count [oc 0]
              #:flying [fly? #f]
              #:under-attack [ua? #f])
  (hash 'id id 'type sym 'x x 'y y 'z 10.0
        'hp hp 'max-hp hp 'shield sh 'max-shield sh
        'build-progress bp 'order-count oc 'order-ability-id 0
        'display-type 1 'snapshot? #f 'flying fly?
        'under-attack ua? 'powered? #t))

(define (mk-workers n bx by id0 [utype 'scv])
  (for/list ([i (in-range n)])
    (mk-u (+ id0 i) utype (+ bx (* 0.25 (modulo i 6))) (+ by (* 0.25 (quotient i 6))) #:hp 45.0)))

(define (mk-min-patches bx by id0)
  (for/list ([i (in-range 8)])
    (hash 'id (+ id0 i) 'type 'mineral-field
          'x (- bx 5.0) 'y (+ by (- (* i 1.1) 4.0)) 'mineral-contents 1500)))

(define (mk-live-obs #:race race #:enemy-race enemy-race #:frame frame
                     #:minerals [minerals 250] #:gas [gas 150]
                     #:supply-used [sup-used 40] #:supply-cap [sup-cap 70]
                     #:army-supply [army-sup 10]
                     #:mineral-harvesters [mharv 20] #:vespene-harvesters [vharv 6]
                     #:base-x [bx 32.5] #:base-y [by 32.5]
                     #:nat-x [nx 62.5] #:nat-y [ny 32.5]
                     #:ally-units [au '()] #:ally-buildings [ab '()]
                     #:enemy-units [eu '()] #:enemy-buildings [eb '()]
                     #:mineral-patches [mps '()]
                     #:extra [extra (hasheq)])
  (define base
    (hash 'frame frame 'race race 'enemy-race enemy-race
          'minerals minerals 'gas gas
          'supply-used sup-used 'supply-cap sup-cap 'supply-left (max 0 (- sup-cap sup-used))
          'army-supply army-sup
          'mineral-harvesters mharv 'vespene-harvesters vharv
          'base-x bx 'base-y by 'natural-x nx 'natural-y ny 'enemy-x 136.0 'enemy-y 136.0
          'ally-units au 'ally-buildings ab
          'enemy-units eu 'enemy-buildings eb
          'mineral-patches mps))
  (for/fold ([h base]) ([(k v) (in-hash extra)])
    (hash-set h k v)))

(printf "=== Loop 94B P0/P1 Runtime Verification Suite ===\n")

;; ---------------------------------------------------------------------------
;; T1 (P0-3b): Terran Supply Depot Door Worker Filter (<3 Scout Workers)
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define (has-depot-spell? acts spell-sym)
    (ormap (lambda (a)
             (and (pair? a) (eq? (car a) 'cast-spell) (>= (length a) 3) (eq? (third a) spell-sym)))
           acts))
  (define (mk-depot-bldgs dep-type)
    (list (mk-u 20001 'orbital-command bx by #:hp 1500.0 #:order-count 1)
          (mk-u 20002 'barracks 36.0 34.0 #:hp 1000.0 #:order-count 1)
          (mk-u 20003 dep-type 42.0 32.5 #:hp 400.0)
          (mk-u 20004 'refinery 30.0 36.0 #:hp 500.0)))
  (define z-enemy-bldgs
    (list (mk-u 20090 'hatchery 136.0 136.0 #:hp 1500.0)))

  ;; T1a: 1 or 2 scouting Drones near lowered wall Depot -> ZERO Depot raise!
  (define rt-1a1 (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-1a1
    (step-layer2-economy!
     rt-1a1 (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 2600
                         #:minerals 200 #:gas 40 #:supply-used 22 #:supply-cap 31 #:army-supply 4
                         #:mineral-harvesters 16 #:vespene-harvesters 3
                         #:ally-units (append (mk-workers 19 bx by 20100 'scv)
                                              (list (mk-u 20140 'marine 39.0 32.5 #:hp 45.0)
                                                    (mk-u 20141 'marine 39.0 33.5 #:hp 45.0)))
                         #:ally-buildings (mk-depot-bldgs 'supply-depot-lowered)
                         #:enemy-units (list (mk-u 20180 'drone 46.0 32.5 #:hp 40.0))
                         #:enemy-buildings z-enemy-bldgs
                         #:mineral-patches (mk-min-patches bx by 20900))))
  (define rt-1a2 (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-1a2
    (step-layer2-economy!
     rt-1a2 (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 2600
                         #:minerals 200 #:gas 40 #:supply-used 22 #:supply-cap 31 #:army-supply 4
                         #:mineral-harvesters 16 #:vespene-harvesters 3
                         #:ally-units (append (mk-workers 19 bx by 20100 'scv)
                                              (list (mk-u 20140 'marine 39.0 32.5 #:hp 45.0)
                                                    (mk-u 20141 'marine 39.0 33.5 #:hp 45.0)))
                         #:ally-buildings (mk-depot-bldgs 'supply-depot-lowered)
                         #:enemy-units (list (mk-u 20180 'drone 46.0 32.5 #:hp 40.0)
                                             (mk-u 20181 'drone 47.0 33.0 #:hp 40.0))
                         #:enemy-buildings z-enemy-bldgs
                         #:mineral-patches (mk-min-patches bx by 20900))))
  (check-test "T1a-depot-ignores-1-or-2-scouting-workers"
              (and (not (has-depot-spell? acts-1a1 'morph-supply-depot-raise))
                   (not (has-depot-spell? acts-1a2 'morph-supply-depot-raise)))
              (format "1d-raise?=~a 2d-raise?=~a"
                      (has-depot-spell? acts-1a1 'morph-supply-depot-raise)
                      (has-depot-spell? acts-1a2 'morph-supply-depot-raise)))

  ;; T1b: Raised wall Depot lowers cleanly for transiting SCV despite 1 scouting Drone at 5t!
  (define rt-1b (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-1b
    (step-layer2-economy!
     rt-1b (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 2800
                        #:minerals 200 #:gas 40 #:supply-used 22 #:supply-cap 31 #:army-supply 4
                        #:mineral-harvesters 16 #:vespene-harvesters 3
                        #:ally-units (append (mk-workers 18 bx by 20200 'scv)
                                             (list (mk-u 20230 'scv 40.5 32.5 #:hp 45.0)
                                                   (mk-u 20240 'marine 38.0 32.5 #:hp 45.0)))
                        #:ally-buildings (mk-depot-bldgs 'supply-depot)
                        #:enemy-units (list (mk-u 20280 'drone 47.0 32.5 #:hp 40.0))
                        #:enemy-buildings z-enemy-bldgs
                        #:mineral-patches (mk-min-patches bx by 20910))))
  (check-test "T1b-raised-depot-lowers-past-lone-scouting-drone-for-transiting-unit"
              (has-depot-spell? acts-1b 'morph-supply-depot-lower)
              (format "lower?=~a acts=~a" (has-depot-spell? acts-1b 'morph-supply-depot-lower) acts-1b))

  ;; T1c: >= 3 enemy Drones near lowered wall Depot -> DOES raise Depot!
  (define rt-1c (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-1c
    (step-layer2-economy!
     rt-1c (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 2600
                        #:minerals 200 #:gas 40 #:supply-used 22 #:supply-cap 31 #:army-supply 4
                        #:mineral-harvesters 16 #:vespene-harvesters 3
                        #:ally-units (append (mk-workers 19 bx by 20300 'scv)
                                             (list (mk-u 20340 'marine 38.0 32.5 #:hp 45.0)))
                        #:ally-buildings (mk-depot-bldgs 'supply-depot-lowered)
                        #:enemy-units (list (mk-u 20380 'drone 46.0 32.0 #:hp 40.0)
                                            (mk-u 20381 'drone 46.5 32.5 #:hp 40.0)
                                            (mk-u 20382 'drone 47.0 33.0 #:hp 40.0))
                        #:enemy-buildings z-enemy-bldgs
                        #:mineral-patches (mk-min-patches bx by 20920))))
  (check-test "T1c-depot-raises-against-3plus-enemy-workers"
              (has-depot-spell? acts-1c 'morph-supply-depot-raise)
              (format "raise?=~a acts=~a" (has-depot-spell? acts-1c 'morph-supply-depot-raise) acts-1c))

  ;; T1d: 1 enemy Zergling near lowered wall Depot -> DOES raise Depot!
  (define rt-1d (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-1d
    (step-layer2-economy!
     rt-1d (mk-live-obs #:race 'Terran #:enemy-race 'Zerg #:frame 2600
                        #:minerals 200 #:gas 40 #:supply-used 22 #:supply-cap 31 #:army-supply 4
                        #:mineral-harvesters 16 #:vespene-harvesters 3
                        #:ally-units (append (mk-workers 19 bx by 20400 'scv)
                                             (list (mk-u 20440 'marine 38.0 32.5 #:hp 45.0)))
                        #:ally-buildings (mk-depot-bldgs 'supply-depot-lowered)
                        #:enemy-units (list (mk-u 20480 'zergling 48.0 32.5 #:hp 35.0))
                        #:enemy-buildings z-enemy-bldgs
                        #:mineral-patches (mk-min-patches bx by 20930))))
  (check-test "T1d-depot-raises-against-single-enemy-combat-unit"
              (has-depot-spell? acts-1d 'morph-supply-depot-raise)
              (format "raise?=~a acts=~a" (has-depot-spell? acts-1d 'morph-supply-depot-raise) acts-1d)))

;; ---------------------------------------------------------------------------
;; T2 (P1-2b): Protoss Fleet Beacon Tempest vs Carrier Stargate Alignment
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5) (define nx 62.5) (define ny 32.5)
  (define (trained? acts sym)
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'train) (eq? (second a) sym))) acts))
  (define (mk-p-fleet-bldgs)
    (list (mk-u 21000 'nexus bx by #:hp 1000.0 #:shield 1000.0 #:order-count 1)
          (mk-u 21001 'nexus nx ny #:hp 1000.0 #:shield 1000.0 #:order-count 1)
          (mk-u 21002 'nexus 32.5 62.5 #:hp 1000.0 #:shield 1000.0 #:order-count 1)
          (mk-u 21003 'nexus 62.5 62.5 #:hp 1000.0 #:shield 1000.0 #:order-count 1)
          (mk-u 21004 'pylon 36.0 35.0 #:hp 200.0 #:shield 200.0)
          (mk-u 21005 'pylon 38.0 37.0 #:hp 200.0 #:shield 200.0)
          (mk-u 21006 'warp-gate 38.0 33.0 #:hp 500.0 #:shield 500.0)
          (mk-u 21007 'cybernetics-core 35.0 37.0 #:hp 550.0 #:shield 550.0)
          (mk-u 21016 'robotics-facility 40.0 37.0 #:hp 450.0 #:shield 450.0 #:order-count 1)
          (mk-u 21008 'stargate 42.0 35.0 #:hp 600.0 #:shield 600.0)
          (mk-u 21009 'fleet-beacon 44.0 38.0 #:hp 500.0 #:shield 500.0)
          (mk-u 21010 'assimilator 30.0 36.0 #:hp 300.0 #:shield 300.0)
          (mk-u 21011 'assimilator 35.0 29.0 #:hp 300.0 #:shield 300.0)
          (mk-u 21012 'assimilator 60.0 36.0 #:hp 300.0 #:shield 300.0)
          (mk-u 21013 'assimilator 65.0 29.0 #:hp 300.0 #:shield 300.0)
          (mk-u 21014 'assimilator 30.0 66.0 #:hp 300.0 #:shield 300.0)
          (mk-u 21015 'assimilator 35.0 59.0 #:hp 300.0 #:shield 300.0)))
  (define p-army
    (append (mk-workers 56 bx by 21100 'probe)
            (for/list ([i (in-range 10)])
              (mk-u (+ 21200 i) 'stalker 56.0 (+ 30.0 (* 0.5 i)) #:hp 80.0 #:shield 80.0))
            (for/list ([i (in-range 4)])
              (mk-u (+ 21220 i) 'void-ray 52.0 (+ 30.0 (* 0.8 i)) #:hp 150.0 #:shield 100.0 #:flying #t))))

  ;; T2a: Against 6 enemy Tempests (q1852 pattern) -> trains Tempest, NEVER Carrier!
  (define rt-2a (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-2a
    (step-layer2-economy!
     rt-2a (mk-live-obs #:race 'Protoss #:enemy-race 'Protoss #:frame 13440
                        #:minerals 380 #:gas 280 #:supply-used 112 #:supply-cap 160 #:army-supply 36
                        #:mineral-harvesters 40 #:vespene-harvesters 16
                        #:ally-units p-army
                        #:ally-buildings (mk-p-fleet-bldgs)
                        #:enemy-units (for/list ([i (in-range 6)])
                                        (mk-u (+ 21300 i) 'tempest 112.0 (+ 90.0 (* 0.8 i))
                                              #:hp 200.0 #:shield 100.0 #:flying #t))
                        #:enemy-buildings (list (mk-u 21390 'nexus 136.0 136.0 #:hp 1000.0 #:shield 1000.0)
                                                (mk-u 21391 'fleet-beacon 132.0 132.0 #:hp 500.0 #:shield 500.0))
                        #:extra (hasheq 'researched-upgrades '(warp-gate-research blink))
                        #:mineral-patches (mk-min-patches bx by 21900))))
  (check-test "T2a-protoss-vs-enemy-tempests-trains-tempest-never-carrier"
              (and (trained? acts-2a 'tempest) (not (trained? acts-2a 'carrier)))
              (format "tempest?=~a carrier?=~a prio=~a acts=~a"
                      (trained? acts-2a 'tempest) (trained? acts-2a 'carrier)
                      (hash-ref (live-bot-runtime-last-telemetry rt-2a) 'priority-log-line #f)
                      acts-2a))

  ;; T2b: Against 3 enemy Carriers (capital air, 0 enemy Tempests) -> zero Stargate deadlock!
  (define rt-2b (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-2b
    (step-layer2-economy!
     rt-2b (mk-live-obs #:race 'Protoss #:enemy-race 'Protoss #:frame 13440
                        #:minerals 400 #:gas 300 #:supply-used 112 #:supply-cap 160 #:army-supply 36
                        #:mineral-harvesters 40 #:vespene-harvesters 16
                        #:ally-units p-army
                        #:ally-buildings (mk-p-fleet-bldgs)
                        #:enemy-units (for/list ([i (in-range 3)])
                                        (mk-u (+ 21400 i) 'carrier 112.0 (+ 90.0 (* 1.0 i))
                                              #:hp 300.0 #:shield 150.0 #:flying #t))
                        #:enemy-buildings (list (mk-u 21490 'nexus 136.0 136.0 #:hp 1000.0 #:shield 1000.0)
                                                (mk-u 21491 'fleet-beacon 132.0 132.0 #:hp 500.0 #:shield 500.0))
                        #:extra (hasheq 'researched-upgrades '(warp-gate-research blink))
                        #:mineral-patches (mk-min-patches bx by 21910))))
  (check-test "T2b-protoss-vs-enemy-carriers-zero-fleet-beacon-deadlock"
              (or (trained? acts-2b 'tempest) (trained? acts-2b 'carrier))
              (format "tempest?=~a carrier?=~a prio=~a acts=~a"
                      (trained? acts-2b 'tempest) (trained? acts-2b 'carrier)
                      (hash-ref (live-bot-runtime-last-telemetry rt-2b) 'priority-log-line #f)
                      acts-2b))

  ;; T2c: Non-Tempest late-game Skytoss (ground Zerg, Fleet Beacon ready, 420M/300G) -> trains Carrier!
  (define rt-2c (make-live-bot-runtime #:bot-name 'Mothman-P #:race 'Protoss))
  (define acts-2c
    (step-layer2-economy!
     rt-2c (mk-live-obs #:race 'Protoss #:enemy-race 'Zerg #:frame 15000
                        #:minerals 420 #:gas 300 #:supply-used 112 #:supply-cap 160 #:army-supply 36
                        #:mineral-harvesters 40 #:vespene-harvesters 16
                        #:ally-units p-army
                        #:ally-buildings (mk-p-fleet-bldgs)
                        #:enemy-units (for/list ([i (in-range 10)])
                                        (mk-u (+ 21500 i) 'roach 115.0 (+ 90.0 (* 0.6 i)) #:hp 145.0))
                        #:enemy-buildings (list (mk-u 21590 'hatchery 136.0 136.0 #:hp 1500.0))
                        #:extra (hasheq 'researched-upgrades '(warp-gate-research blink))
                        #:mineral-patches (mk-min-patches bx by 21920))))
  (check-test "T2c-protoss-late-skytoss-ground-enemy-trains-carrier"
              (trained? acts-2c 'carrier)
              (format "carrier?=~a prio=~a acts=~a"
                      (trained? acts-2c 'carrier)
                      (hash-ref (live-bot-runtime-last-telemetry rt-2c) 'priority-log-line #f)
                      acts-2c)))

;; ---------------------------------------------------------------------------
;; T3 (P1-3 runtime alignment): Ground Cannon Rush (0 Air/Stargate) Builds
;; FactoryTechLab Before Starport (Not Blocked by tvp-proxy?)
;; ---------------------------------------------------------------------------
(let ()
  (define bx 32.5) (define by 32.5)
  (define rt-3 (make-live-bot-runtime #:bot-name 'Mothman-T #:race 'Terran))
  (define acts-3
    (step-layer2-economy!
     rt-3 (mk-live-obs #:race 'Terran #:enemy-race 'Protoss #:frame 4000
                       #:minerals 180 #:gas 110 #:supply-used 28 #:supply-cap 39 #:army-supply 6
                       #:mineral-harvesters 18 #:vespene-harvesters 6
                       #:ally-units (append (mk-workers 22 bx by 22100 'scv)
                                            (for/list ([i (in-range 6)])
                                              (mk-u (+ 22140 i) 'marine 36.0 (+ 31.0 (* 0.4 i)) #:hp 45.0)))
                       #:ally-buildings (list (mk-u 22001 'orbital-command bx by #:hp 1500.0 #:order-count 1)
                                              (mk-u 22002 'barracks 36.0 34.0 #:hp 1000.0 #:order-count 1)
                                              (mk-u 22003 'factory 28.0 41.0 #:hp 1250.0)
                                              (mk-u 22004 'bunker 39.0 32.5 #:hp 400.0)
                                              (mk-u 22005 'supply-depot 40.0 30.0 #:hp 400.0)
                                              (mk-u 22006 'refinery 30.0 36.0 #:hp 500.0)
                                              (mk-u 22007 'refinery 35.0 29.0 #:hp 500.0))
                       #:enemy-units (list (mk-u 22200 'probe 47.0 32.5 #:hp 20.0 #:shield 20.0))
                       #:enemy-buildings (list (mk-u 22210 'pylon 46.0 32.5 #:hp 200.0 #:shield 200.0)
                                               (mk-u 22211 'photon-cannon 45.0 31.5 #:hp 150.0 #:shield 150.0)
                                               (mk-u 22212 'photon-cannon 45.0 34.0 #:hp 150.0 #:shield 150.0))
                       #:mineral-patches (mk-min-patches bx by 22900))))
  (define built-fac-tl?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'factory-techlab))) acts-3))
  (define built-sp?
    (ormap (lambda (a) (and (pair? a) (eq? (car a) 'build) (eq? (second a) 'starport))) acts-3))
  (check-test "T3-terran-ground-cannon-rush-0air-attaches-factory-techlab-before-starport"
              (and built-fac-tl? (not built-sp?))
              (format "fac-tl?=~a sp?=~a prio=~a acts=~a"
                      built-fac-tl? built-sp?
                      (hash-ref (live-bot-runtime-last-telemetry rt-3) 'priority-log-line #f)
                      acts-3)))

(printf "=== Loop 94B P0/P1 Runtime Summary: ~a/~a passed, ~a failed ===\n"
        pass-count (+ pass-count fail-count) fail-count)
(when (> fail-count 0) (exit 1))
