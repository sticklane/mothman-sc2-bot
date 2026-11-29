#lang racket/base

;; =============================================================================
;; `tests/l91-engine-belief-escrow-cohesion-test.rkt`
;; Loop 91 Cross-Race Engine, Calibrated OWM Belief, Dual-Regime Mirror Mind,
;; Escrow/Map-Pin/Rich-Gas, Operation Cohesion & Physics Arena-Minimax Suite
;; =============================================================================

(require racket/list
         racket/math
         racket/set
         "../lib/sc2-game-constants.rkt"
         "../lib/perception/frame-perception-typed.rkt"
         "../lib/opponent-world-model.rkt"
         "../lib/mirror-mind-predictor.rkt"
         "../lib/econ/escrow-engine.rkt"
         "../lib/plan/worker-saturation-policy.rkt"
         "../lib/tactics/operation-controller.rkt"
         "../lib/tactics/staging-groups.rkt"
         "../lib/tactics/arena-minimax.rkt")

(define pass-cnt 0)
(define fail-cnt 0)

(define (check-true name expr [detail ""])
  (if expr
      (set! pass-cnt (add1 pass-cnt))
      (begin
        (set! fail-cnt (add1 fail-cnt))
        (eprintf "FAIL [~a]: ~a\n" name detail))))

(define (dist2d x1 y1 x2 y2)
  (sqrt (+ (sqr (- x1 x2)) (sqr (- y1 y2)))))

(define (mk-u id sym x y
              #:hp [hp 100.0]
              #:max-hp [max-hp hp]
              #:shield [sh 0.0]
              #:max-shield [max-sh sh]
              #:energy [en 0.0]
              #:flying? [fly? #f]
              #:z [z #f]
              #:bp [bp 1.0]
              #:unit-type [ut #f])
  (define base
    (hasheq 'id id 'tag id 'type sym 'x x 'y y
            'hp hp 'max-hp max-hp
            'shield sh 'shields sh 'max-shield max-sh 'max-shields max-sh
            'energy en 'flying? fly? 'is-flying fly?
            'build-progress bp 'display-type 1 'snapshot? #f))
  (define with-z (if z (hash-set base 'z z) base))
  (if ut (hash-set with-z 'unit-type ut) with-z))

(define (obs->fp obs)
  (build-frame-perception
   (hash-ref obs 'frame 0)
   (hash-ref obs 'ally-units '())
   (hash-ref obs 'ally-buildings '())
   (hash-ref obs 'enemy-units '())
   (hash-ref obs 'enemy-buildings '())
   #:race (hash-ref obs 'race 'Unknown)))

;; =============================================================================
;; 1. Layer 1 Perception: `fp-ally-combat-centroid` & `fp-ally-rich-geyser-count`
;; =============================================================================
(printf "[1/6] Testing Layer 1 Perception Centroid & Rich Vespene Geysers...\n")
(let ()
  (define ths (list (mk-u 10 'hatchery 32.5 32.5 #:hp 1500.0)
                    (mk-u 11 'hatchery 62.5 32.5 #:hp 1500.0)))
  (define rich-gases
    (list (mk-u 20 'extractor-rich 28.5 32.5 #:hp 500.0 #:unit-type 1995)
          (mk-u 21 'extractor-rich 58.5 32.5 #:hp 500.0 #:unit-type 1995)))
  (define home-queens
    (list (mk-u 30 'queen 34.0 32.5 #:hp 175.0)
          (mk-u 31 'queen 63.5 32.5 #:hp 175.0)))
  (define fwd-roaches
    (for/list ([i (in-range 5)])
      (mk-u (+ 40 i) 'roach (+ 120.0 (* 0.5 i)) 118.0 #:hp 145.0)))
  (define obs-fwd
    (hasheq 'frame (SC2-SECONDS->FRAMES 300)
            'ally-units (append home-queens fwd-roaches)
            'ally-buildings (append ths rich-gases)
            'enemy-units '()
            'enemy-buildings '()
            'base-x 32.5 'base-y 32.5))
  (define fp-fwd (obs->fp obs-fwd))
  (define-values (cx cy cnt) (fp-ally-combat-centroid fp-fwd 32.5 32.5))
  (check-true "l91-1a-fp-combat-centroid-excludes-home-queens-when-mobile-army-exists"
              (and (= cnt 5) (> cx 115.0) (> cy 115.0))
              (format "cx=~a cy=~a cnt=~a" cx cy cnt))
  (check-true "l91-1b-fp-rich-geyser-count-detects-rich-extractors"
              (= (fp-ally-rich-geyser-count fp-fwd) 2)
              (format "rich-cnt=~a" (fp-ally-rich-geyser-count fp-fwd)))

  ;; Fallback when ONLY home Queens exist
  (define fp-qonly
    (obs->fp
     (hasheq 'frame (SC2-SECONDS->FRAMES 180)
             'ally-units home-queens
             'ally-buildings ths
             'enemy-units '()
             'enemy-buildings '())))
  (define-values (qcx _qcy qcnt) (fp-ally-combat-centroid fp-qonly 32.5 32.5))
  (check-true "l91-1c-fp-combat-centroid-falls-back-to-queens-when-alone"
              (and (= qcnt 2) (> qcx 40.0) (< qcx 55.0))
              (format "qcx=~a qcnt=~a" qcx qcnt)))

;; =============================================================================
;; 2. Layer 1.5 OWM: Calibrated Signals, Matchup Curves, Cliff Sight, Entropy & Pin
;; =============================================================================
(printf "[2/6] Testing Layer 1.5 OWM Calibrated Signals, Cliff Sight, Entropy & Map-Pin...\n")
(let ()
  (define owm (make-opponent-world-model 'Protoss))
  (define obs-owm
    (hasheq 'frame (SC2-SECONDS->FRAMES 240)
            'race 'Protoss 'enemy-race 'Protoss
            'ally-units (for/list ([i (in-range 12)])
                          (mk-u (+ 100 i) 'stalker (+ 132.0 (* 0.5 i)) 160.0 #:hp 80.0 #:shield 80.0))
            'ally-buildings (list (mk-u 10 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0)
                                  (mk-u 11 'nexus 62.5 32.5 #:hp 1000.0 #:shield 1000.0))
            'enemy-units (list (mk-u 501 'stalker 142.0 166.0 #:hp 80.0 #:shield 80.0)
                               (mk-u 502 'stalker 143.0 166.0 #:hp 80.0 #:shield 80.0))
            'enemy-buildings (list (mk-u 601 'nexus 167.5 167.5 #:hp 1000.0 #:shield 1000.0)
                                   (mk-u 602 'assimilator 164.0 167.5 #:hp 450.0 #:shield 450.0)
                                   (mk-u 603 'assimilator 167.5 164.0 #:hp 450.0 #:shield 450.0)
                                   (mk-u 604 'gateway 160.0 160.0 #:hp 500.0 #:shield 500.0)
                                   (mk-u 605 'cybernetics-core 157.0 160.0 #:hp 550.0 #:shield 550.0))
            'enemy-upgrades '(warp-gate-research)
            'base-x 32.5 'base-y 32.5 'natural-x 62.5 'natural-y 32.5
            'enemy-x 167.5 'enemy-y 167.5))
  (define sum1 (step-opponent-world-model! owm obs-owm))
  (define sig1 (owm-build-control-signals sum1))
  ;; ABI check: 35 summary fields, 38 signal fields
  (check-true "l91-2a-owm-abi-35-summary-and-38-signals-preserved"
              (and (= (sub1 (vector-length (struct->vector sum1))) 35)
                   (= (sub1 (vector-length (struct->vector sig1))) 38))
              (format "sum-arity=~a sig-arity=~a"
                      (sub1 (vector-length (struct->vector sum1)))
                      (sub1 (vector-length (struct->vector sig1)))))

  ;; Safe #f fallbacks + calibrated upgrades & unit-counts exports
  (check-true "l91-2b-owm-calibrated-upgrades-and-counts-contracts"
              (and (null? (owm-calibrated-upgrades #f))
                   (equal? (owm-calibrated-unit-counts #f) (hasheq))
                   (= (owm-tech-posterior-entropy #f) 0.0)
                   (list? (owm-calibrated-upgrades sig1))
                   (>= (hash-ref (owm-calibrated-unit-counts sig1) 'stalker 0) 2))
              (format "upgs=~a cnts=~a"
                      (owm-calibrated-upgrades sig1)
                      (owm-calibrated-unit-counts sig1)))

  ;; Matchup-aware pro-curves expansion timing (`PvP` @ 160s = 1 base vs `PvZ` @ 270s = 3 bases)
  (define pvp-160 (happy-path-expected-bases 'Protoss (SC2-SECONDS->FRAMES 160) 'Protoss))
  (define pvp-205 (happy-path-expected-bases 'Protoss (SC2-SECONDS->FRAMES 205) 'Protoss))
  (define pvz-270 (happy-path-expected-bases 'Zerg (SC2-SECONDS->FRAMES 270) 'Protoss))
  (check-true "l91-2c-matchup-aware-happy-path-expected-bases-pro-curves"
              (and (= pvp-160 1) (= pvp-205 2) (= pvz-270 3))
              (format "pvp160=~a pvp205=~a pvz270=~a" pvp-160 pvp-205 pvz-270))

  ;; Cliff-elevation sight guard: low-ground ground unit (`z=8.0`) NEVER clears high-ground pad (`z=12.0`),
  ;; while flying unit (`z=8.0, flying?=#t`) OR same-elevation unit (`z=12.0`) DOES!
  (define low-gnd-unit (list (mk-u 701 'marine 136.0 166.0 #:z 8.0 #:flying? #f)))
  (define flyer-unit   (list (mk-u 702 'medivac 136.0 166.0 #:z 8.0 #:flying? #t)))
  (define high-gnd-unit (list (mk-u 703 'marine 136.0 166.0 #:z 12.0 #:flying? #f)))
  (check-true "l91-2d-cliff-elevation-guard-blocks-low-ground-false-pad-clear"
              (and (not (ally-sees-point? low-gnd-unit 140.0 167.5 81.0 12.0))
                   (ally-sees-point? flyer-unit 140.0 167.5 81.0 12.0)
                   (ally-sees-point? high-gnd-unit 140.0 167.5 81.0 12.0))
              "cliff sight guard mismatch")

  ;; Tech posterior entropy: high when unscouted unaccounted gas, lower when dominant tech confirmed
  (define ent-live (owm-tech-posterior-entropy sig1))
  (check-true "l91-2e-tech-posterior-entropy-bounded-0-to-2-bits"
              (and (> ent-live 0.1) (<= ent-live 2.0))
              (format "ent-live=~a" ent-live))

  ;; Geometric Map-Pin (`owm-offensive-map-pin?`) + Mandatory Negative Guards
  (define fp-pin (obs->fp obs-owm))
  (check-true "l91-2f-owm-offensive-map-pin-positive-when-squad-pins-enemy-nat"
              (owm-offensive-map-pin? fp-pin sig1 #:enemy-nat-x 140.0 #:enemy-nat-y 167.5)
              "expected #t when 12-sup Stalker squad pins enemy nat safely")

  ;; Negative Guard 1: Lone 1-supply scout at enemy natural MUST NEVER trigger map-pin!
  (define fp-lone-scout
    (obs->fp
     (hash-set obs-owm 'ally-units (list (mk-u 199 'zergling 139.0 167.0 #:hp 35.0)))))
  (check-true "l91-2g-NEG-lone-scout-never-triggers-map-pin"
              (not (owm-offensive-map-pin? fp-lone-scout sig1 #:enemy-nat-x 140.0 #:enemy-nat-y 167.5))
              "lone scout falsely triggered map-pin!")

  ;; Negative Guard 2: Enemy drop/counter near our TownHall (`<= 38t`) MUST disable map-pin!
  (define fp-home-threat
    (obs->fp
     (hash-set obs-owm 'enemy-units
               (list (mk-u 599 'zealot 50.0 32.5 #:hp 100.0 #:shield 50.0)))))
  (check-true "l91-2h-NEG-home-counter-threat-within-38t-blocks-map-pin"
              (not (owm-offensive-map-pin? fp-home-threat sig1 #:enemy-nat-x 140.0 #:enemy-nat-y 167.5))
              "home threat within 38t failed to block map-pin!"))

;; =============================================================================
;; 3. Dual-Regime Mirror Mind & Off-Cone Kinematic/Economic Fallback
;; =============================================================================
(printf "[3/6] Testing Dual-Regime Mirror Mind & Off-Cone Reachability...\n")
(let ()
  (define mm (make-mirror-mind-state #:our-race 'Protoss #:enemy-race 'Zerg))
  ;; Fogged enemy (0 visible units!) with OWM retaining 8 Roaches + 360 unaccounted gas
  (define obs-fog
    (hasheq 'frame (SC2-SECONDS->FRAMES 320)
            'live-obs? #t
            'race 'Protoss 'enemy-race 'Zerg
            'ally-units (list (mk-u 1 'stalker 60.0 32.5 #:hp 80.0 #:shield 80.0))
            'ally-buildings (list (mk-u 2 'nexus 32.5 32.5) (mk-u 3 'nexus 62.5 32.5))
            'enemy-units '()
            'enemy-buildings '()))
  (define plan-pivot
    (evaluate-dual-regime-mirror-plan
     mm obs-fog
     #:owm-unit-counts (hasheq 'roach 8)
     #:owm-unaccounted-gas 360.0))
  (check-true "l91-3a-dual-regime-mirror-uses-owm-fog-counts-and-flags-gas-tech-pivot"
              (and (eq? (hash-ref plan-pivot 'steady-counter-unit #f) 'immortal)
                   (eq? (hash-ref plan-pivot 'tech-pivot-alert? #f) #t)
                   (symbol? (hash-ref plan-pivot 'pivot-safety-unlock #f)))
              (format "plan-pivot=~a" plan-pivot))

  ;; Off-cone opponent reachability uses OWM believed supply conservation rather than self-mirror cone
  (define reach-offcone
    (evaluate-enemy-army-spatio-temporal-reachability
     (SC2-SECONDS->FRAMES 320)
     (hash-ref obs-fog 'ally-units)
     '()
     #:off-cone? #t
     #:owm-believed-supply 28.0))
  (check-true "l91-3b-off-cone-reachability-uses-owm-conservation-supply"
              (and (enemy-army-reachability-model? reach-offcone)
                   (>= (enemy-army-reachability-model-unaccounted-army-supply reach-offcone) 28)
                   (>= (enemy-army-reachability-model-reachable-threat-at-our-base-in-n-sec reach-offcone) 14))
              (format "reach=~a" reach-offcone)))

;; =============================================================================
;; 4. Layer 2 Escrow & Saturation: Map-Pin Unlock, Bimodal Guard & Rich Vespene
;; =============================================================================
(printf "[4/6] Testing Layer 2 Map-Pin Expansion Unlock, Bimodal Escrow & Rich Vespene...\n")
(let ()
  ;; 4a. Map-Pin Expansion Unlock at 0.78 saturation (below normal 0.85 threshold!) + Negative Guard
  (define owm-pin (make-opponent-world-model 'Terran))
  (define ths-2 (list (hasheq 'id 1 'type 'hatchery 'x 32.5 'y 32.5 'hp 1500.0 'build-progress 1.0
                              'assigned-harvesters 13 'ideal-harvesters 16)
                      (hasheq 'id 2 'type 'hatchery 'x 62.5 'y 32.5 'hp 1500.0 'build-progress 1.0
                              'assigned-harvesters 12 'ideal-harvesters 16))) ;; 25/32 = 0.78125 (< 0.85, >= 0.72)
  (define pin-army
    (for/list ([i (in-range 12)])
      (mk-u (+ 300 i) 'roach (+ 134.0 (* 0.5 i)) 162.0 #:hp 145.0)))
  (define obs-pin
    (hasheq 'frame (SC2-SECONDS->FRAMES 260)
            'race 'Zerg 'enemy-race 'Terran
            'ally-units pin-army 'ally-buildings ths-2
            'enemy-units (list (mk-u 901 'marine 145.0 166.0 #:hp 45.0))
            'enemy-buildings (list (mk-u 910 'command-center 167.5 167.5 #:hp 1500.0))
            'base-x 32.5 'base-y 32.5 'natural-x 62.5 'natural-y 32.5
            'enemy-x 167.5 'enemy-y 167.5))
  (define sig-pin (owm-build-control-signals (step-opponent-world-model! owm-pin obs-pin)))
  (define fp-pin-ok (obs->fp obs-pin))
  (define rdy-cnts (hasheq 'hatchery 2 'spawning-pool 1 'roach-warren 1))
  (define fb-no-pin
    (compute-flow-balance #:plan #f #:race 'Zerg
                          #:minerals 350 #:gas 100
                          #:workers 25 #:active-bases 2 #:total-bases 2
                          #:mineral-harvesters 25 #:gas-harvesters 0
                          #:ready-bldg-counts rdy-cnts #:total-bldg-counts rdy-cnts))
  (define fb-with-pin
    (compute-flow-balance #:plan #f #:race 'Zerg
                          #:minerals 350 #:gas 100
                          #:workers 25 #:active-bases 2 #:total-bases 2
                          #:mineral-harvesters 25 #:gas-harvesters 0
                          #:ready-bldg-counts rdy-cnts #:total-bldg-counts rdy-cnts
                          #:perception fp-pin-ok #:owm sig-pin))
  (define fp-pin-home-attacked
    (obs->fp
     (hash-set obs-pin 'enemy-units (list (mk-u 999 'hellion 50.0 32.5 #:hp 90.0)))))
  (define fb-home-blocked
    (compute-flow-balance #:plan #f #:race 'Zerg
                          #:minerals 350 #:gas 100
                          #:workers 25 #:active-bases 2 #:total-bases 2
                          #:mineral-harvesters 25 #:gas-harvesters 0
                          #:ready-bldg-counts rdy-cnts #:total-bldg-counts rdy-cnts
                          #:perception fp-pin-home-attacked #:owm sig-pin))
  (check-true "l91-4a-map-pin-unlocks-expansion-at-0.78-sat-and-blocks-on-home-threat"
              (and (not (escrow-flow-report-need-expansion? fb-no-pin))
                   (escrow-flow-report-need-expansion? fb-with-pin)
                   (not (escrow-flow-report-need-expansion? fb-home-blocked)))
              (format "no-pin=~a with-pin=~a home-blk=~a"
                      (escrow-flow-report-need-expansion? fb-no-pin)
                      (escrow-flow-report-need-expansion? fb-with-pin)
                      (escrow-flow-report-need-expansion? fb-home-blocked)))

  ;; 4b. Bimodal Combat-Wave Escrow Guard + T0 Survival Negative Guard
  (define capped-upg-prio
    (cap-bimodal-combat-wave-upgrade-priority
     600.0
     #:category 'tech-upgrade #:tier 'T2
     #:army-deficit? #t #:standing-army-supply 14.0 #:target-army-supply 26.0
     #:ready-larva-or-slots 3))
  (define uncapped-t0-prio
    (cap-bimodal-combat-wave-upgrade-priority
     950.0
     #:category 'tech-upgrade #:tier 'T0
     #:army-deficit? #t #:standing-army-supply 14.0 #:target-army-supply 26.0
     #:ready-larva-or-slots 3))
  (define slk-upg
    (compute-escrow-slack #:item-sym 'res-carapace-2
                          #:item-min-cost 150 #:item-gas-cost 150
                          #:tier 'T2 #:rem-min 110 #:rem-gas 60
                          #:m-rate-sec 10.0 #:g-rate-sec 4.5 #:frame 1000))
  (define allow-combat-vs-t2-upg?
    (escrow-allows-disjoint-spend? slk-upg
                                   #:a-slot 'evo #:a-tier 'T2 #:a-cat 'tech-upgrade
                                   #:b-slot 'larva #:b-cat 'combat-unit
                                   #:b-min-cost 75 #:b-gas-cost 25
                                   #:m-rate-sec 10.0 #:rem-min 110 #:rem-gas 60
                                   #:open-larva-cnt 3))
  (define slk-t0
    (compute-escrow-slack #:item-sym 'urg-spine
                          #:item-min-cost 100 #:item-gas-cost 0
                          #:tier 'T0 #:rem-min 80 #:rem-gas 50
                          #:m-rate-sec 10.0 #:g-rate-sec 4.5 #:frame 1000))
  (define block-combat-vs-t0?
    (not (escrow-allows-disjoint-spend? slk-t0
                                        #:a-slot 'worker #:a-tier 'T0 #:a-cat 'static-defense
                                        #:b-slot 'larva #:b-cat 'combat-unit
                                        #:b-min-cost 75 #:b-gas-cost 0
                                        #:m-rate-sec 10.0 #:rem-min 80 #:rem-gas 50
                                        #:open-larva-cnt 4)))
  (check-true "l91-4b-bimodal-combat-wave-guard-caps-non-t0-upgrade-and-preserves-t0"
              (and (<= capped-upg-prio 515.0)
                   (= uncapped-t0-prio 950.0)
                   allow-combat-vs-t2-upg?
                   block-combat-vs-t0?)
              (format "capped=~a t0=~a allow=~a blk-t0=~a"
                      capped-upg-prio uncapped-t0-prio allow-combat-vs-t2-upg? block-combat-vs-t0?))

  ;; 4c. Rich Vespene 2.0x Income & Halved Target Gas Workers
  (define-values (_nm norm-g-rate)
    (compute-live-income-rates 20 3 23 (hasheq 'hatchery 2 'extractor 1) 'Zerg))
  (define-values (_rm rich-g-rate)
    (compute-live-income-rates 20 3 23 (hasheq 'hatchery 2 'extractor-rich 1) 'Zerg))
  (define gstar-norm
    (compute-flow-balanced-gas-target 24 2 100 20
                                      #:mineral-demand-rate 900.0 #:gas-demand-rate 260.0
                                      #:rich-gas-count 0))
  (define gstar-rich
    (compute-flow-balanced-gas-target 24 2 100 20
                                      #:mineral-demand-rate 900.0 #:gas-demand-rate 260.0
                                      #:rich-gas-count 2))
  (check-true "l91-4c-rich-vespene-doubles-gas-rate-and-reduces-worker-target"
              (and (> rich-g-rate (* 1.9 norm-g-rate))
                   (< gstar-rich gstar-norm))
              (format "norm-rate=~a rich-rate=~a gstar-norm=~a gstar-rich=~a"
                      norm-g-rate rich-g-rate gstar-norm gstar-rich)))

;; =============================================================================
;; 5. Layer 3 Cohesion: Upgrade Spike Hold, Cohort Batching & Attrition Breaker
;; =============================================================================
(printf "[5/6] Testing Layer 3 Upgrade Spike Sync, Cohort Batching & Attrition Breaker...\n")
(let ()
  ;; 5a. Upgrade Power-Spike Pre-Arc Hold (`<= 20s` ETA) -> Synchronized `'commit-push` on completion
  (define bldgs-stim-88
    (list (hasheq 'id 10 'type 'orbital-command 'x 32.5 'y 32.5 'build-progress 1.0)
          (hasheq 'id 11 'type 'orbital-command 'x 62.5 'y 32.5 'build-progress 1.0)
          (hasheq 'id 12 'type 'barracks-tech-lab 'x 38.5 'y 34.5 'build-progress 1.0
                  'orders (list (hasheq 'ability-sym 'research-stimpack 'progress 0.88)))))
  (define eta-stim (compute-in-progress-upgrade-spike-eta-sec bldgs-stim-88))
  (define op-st1 (make-tactical-op-state))
  (define ally-bio
    (for/list ([i (in-range 12)])
      (mk-u (+ 400 i) 'marine (+ 96.0 (* 0.4 i)) 96.0 #:hp 45.0)))
  (define enemy-bio
    (for/list ([i (in-range 10)])
      (mk-u (+ 800 i) 'marine (+ 140.0 (* 0.4 i)) 140.0 #:hp 45.0)))
  (define op-hold
    (evaluate-tactical-operation
     #:frame (SC2-SECONDS->FRAMES 250)
     #:combat-units ally-bio
     #:enemy-units enemy-bio
     #:ally-buildings bldgs-stim-88
     #:ally-upgrades '()
     #:spike-eta-sec eta-stim
     #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5
     #:state op-st1))
  (define op-push-after-stim
    (evaluate-tactical-operation
     #:frame (+ (SC2-SECONDS->FRAMES 250) 68)
     #:combat-units ally-bio
     #:enemy-units enemy-bio
     #:ally-buildings (take bldgs-stim-88 2)
     #:ally-upgrades '(stimpack)
     #:spike-eta-sec 0.0
     #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5
     #:state op-st1))
  (check-true "l91-5a-upgrade-spike-eta-holds-pre-arc-then-pushes-on-completion"
              (and (real? eta-stim) (> eta-stim 0.0) (<= eta-stim 20.0)
                   (eq? (tactical-op-plan-op-mode op-hold) 'pre-arc-hold)
                   (eq? (tactical-op-plan-op-mode op-push-after-stim) 'commit-push))
              (format "eta=~a hold=~a push=~a"
                      eta-stim
                      (tactical-op-plan-op-mode op-hold)
                      (tactical-op-plan-op-mode op-push-after-stim)))

  ;; 5b. Cross-Map (`> 35t`) Cohort Reinforcement Batching (`>= 8` supply waves)
  (define mgr-col (make-staging-group-manager))
  (define probes (list (mk-u 501 'probe 28.0 32.5 #:hp 20.0 #:shield 20.0)))
  (define p-bldgs (list (mk-u 510 'nexus 32.5 32.5) (mk-u 511 'nexus 62.5 32.5)
                        (mk-u 512 'robotics-facility 36.0 36.0)))
  (define front-stalkers
    (for/list ([i (in-range 5)])
      (mk-u (+ 520 i) 'stalker 118.0 (+ 115.0 i) #:hp 80.0 #:shield 80.0)))
  (define lone-col (list (mk-u 541 'colossus 35.0 32.5 #:hp 200.0 #:shield 150.0)))
  (define r-col-1
    (step-staging-groups! mgr-col #:frame (SC2-SECONDS->FRAMES 360) #:live-obs? #t
                          #:ally-units (append probes front-stalkers lone-col)
                          #:combat-units (append front-stalkers lone-col)
                          #:ally-buildings p-bldgs #:enemy-units '()
                          #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
                          #:enemy-anchor-x 167.5 #:enemy-anchor-y 167.5
                          #:in-production-counts (hasheq 'colossus 1)))
  (define anch-col (hash-ref (staging-step-result-anchors r-col-1) 'main-reinforce (cons 62.5 32.5)))
  (define two-cols
    (list (mk-u 541 'colossus (car anch-col) (cdr anch-col) #:hp 200.0 #:shield 150.0)
          (mk-u 542 'colossus (+ (car anch-col) 1.0) (cdr anch-col) #:hp 200.0 #:shield 150.0)))
  (define r-col-2
    (step-staging-groups! mgr-col #:frame (+ (SC2-SECONDS->FRAMES 360) 24) #:live-obs? #t
                          #:ally-units (append probes front-stalkers two-cols)
                          #:combat-units (append front-stalkers two-cols)
                          #:ally-buildings p-bldgs #:enemy-units '()
                          #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
                          #:enemy-anchor-x 167.5 #:enemy-anchor-y 167.5
                          #:in-production-counts (hasheq 'colossus 0)))
  (check-true "l91-5b-cross-map-cohort-batches-lone-colossus-and-dispatches-at-ge-8-supply"
              (and (memq 'main-reinforce (staging-step-result-staging-groups r-col-1))
                   (set-member? (staging-step-result-handled-tags r-col-1) 541)
                   (memq 'main-reinforce (staging-step-result-dispatched-groups r-col-2)))
              (format "r1-stg=~a r2-disp=~a"
                      (staging-step-result-staging-groups r-col-1)
                      (staging-step-result-dispatched-groups r-col-2)))

  ;; 5c. Rolling 6s `> 2.0x` Cost-Loss Attrition Circuit-Breaker + MANDATORY Negative Guards
  ;; Positive: Mid-map (`110, 110`) losing 600 ally cost vs 0 enemy loss within 6s -> `'retreat-regroup`
  (define op-mid (make-tactical-op-state))
  (define own-ths-2
    (list (mk-u 10 'nexus 32.5 32.5 #:hp 1000.0 #:shield 1000.0)
          (mk-u 11 'nexus 62.5 32.5 #:hp 1000.0 #:shield 1000.0)))
  (define mid-stalkers-12
    (for/list ([i (in-range 12)])
      (mk-u (+ 600 i) 'stalker (+ 108.0 (* 0.4 i)) 108.0 #:hp 80.0 #:shield 80.0)))
  (define mid-tanks-4
    (for/list ([i (in-range 4)])
      (mk-u (+ 900 i) 'siege-tank-sieged (+ 118.0 (* 1.0 i)) 118.0 #:hp 175.0)))
  (define f0 (SC2-SECONDS->FRAMES 400))
  (void (evaluate-tactical-operation
         #:frame f0
         #:combat-units mid-stalkers-12 #:enemy-units mid-tanks-4
         #:ally-buildings own-ths-2
         #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
         #:enemy-x 167.5 #:enemy-y 167.5
         #:state op-mid))
  ;; 3 Stalkers die (`3 * 200 = 600 >= 350`, `0` enemy lost -> `> 2.0x` bleed, even though 9 Stalkers > 4 Tanks!)
  (define op-mid-bleed
    (evaluate-tactical-operation
     #:frame (+ f0 70)
     #:combat-units (drop mid-stalkers-12 3) #:enemy-units mid-tanks-4
     #:ally-buildings own-ths-2
     #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5
     #:state op-mid))
  (check-true "l91-5c-midmap-2x-cost-bleed-triggers-attrition-circuit-breaker"
              (and (eq? (tactical-op-plan-op-mode op-mid-bleed) 'retreat-regroup)
                   (eq? (tactical-op-plan-rationale op-mid-bleed) 'attrition-circuit-breaker))
              (format "mode=~a reason=~a"
                      (tactical-op-plan-op-mode op-mid-bleed)
                      (tactical-op-plan-rationale op-mid-bleed)))

  ;; Mandatory Negative Guard 1: Own-territory defense (`<= 38t` of our TH!) NEVER triggers circuit-breaker!
  (define op-home-def (make-tactical-op-state))
  (define home-stalkers-12
    (for/list ([i (in-range 12)])
      (mk-u (+ 650 i) 'stalker (+ 58.0 (* 0.4 i)) 32.5 #:hp 80.0 #:shield 80.0)))
  (define home-enemies-4
    (for/list ([i (in-range 4)])
      (mk-u (+ 950 i) 'siege-tank-sieged (+ 70.0 (* 1.0 i)) 32.5 #:hp 175.0)))
  (void (evaluate-tactical-operation
         #:frame f0
         #:combat-units home-stalkers-12 #:enemy-units home-enemies-4
         #:ally-buildings own-ths-2
         #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
         #:enemy-x 167.5 #:enemy-y 167.5
         #:state op-home-def))
  (define op-home-after-loss
    (evaluate-tactical-operation
     #:frame (+ f0 70)
     #:combat-units (drop home-stalkers-12 3) #:enemy-units home-enemies-4
     #:ally-buildings own-ths-2
     #:base-x 32.5 #:base-y 32.5 #:nat-x 62.5 #:nat-y 32.5
     #:enemy-x 167.5 #:enemy-y 167.5
     #:state op-home-def))
  (check-true "l91-5d-NEG-own-territory-38t-defense-never-triggers-attrition-retreat"
              (not (eq? (tactical-op-plan-rationale op-home-after-loss) 'attrition-circuit-breaker))
              (format "home-mode=~a reason=~a"
                      (tactical-op-plan-op-mode op-home-after-loss)
                      (tactical-op-plan-rationale op-home-after-loss)))

  ;; Mandatory Negative Guard 2: 0-TownHall Arena skirmish NEVER triggers attrition retreat!
  (define op-arena (make-tactical-op-state))
  (void (evaluate-tactical-operation
         #:frame f0
         #:combat-units mid-stalkers-12 #:enemy-units mid-tanks-4
         #:ally-buildings '() #:has-home-economy-base? #f
         #:state op-arena))
  (define op-arena-after-loss
    (evaluate-tactical-operation
     #:frame (+ f0 70)
     #:combat-units (drop mid-stalkers-12 3) #:enemy-units mid-tanks-4
     #:ally-buildings '() #:has-home-economy-base? #f
     #:state op-arena))
  (check-true "l91-5e-NEG-zero-townhall-arena-never-triggers-attrition-retreat"
              (and (eq? (tactical-op-plan-op-mode op-arena-after-loss) 'commit-push)
                   (not (eq? (tactical-op-plan-rationale op-arena-after-loss) 'attrition-circuit-breaker)))
              (format "arena-mode=~a reason=~a"
                      (tactical-op-plan-op-mode op-arena-after-loss)
                      (tactical-op-plan-rationale op-arena-after-loss))))

;; =============================================================================
;; 6. Layer 4 Arena-Minimax: Lateral Spread `(std-x, std-y)` & Physics Hazard
;; =============================================================================
(printf "[6/6] Testing Layer 4 Lateral Spread Invariance & Domain-Exact Physics Hazards...\n")
(let ()
  ;; 6a. Canonical `(std-x, std-y)` preservation & bit-exact permutation invariance
  (define clumped-marines
    (for/list ([i (in-range 8)])
      (unit-hash->tactical-sim-unit
       (mk-u (+ 1000 i) 'marine (+ 80.0 (* 0.08 i)) 80.0 #:hp 45.0)
       'ally)))
  (define wide-marines
    (for/list ([i (in-range 8)])
      (unit-hash->tactical-sim-unit
       (mk-u (+ 1100 i) 'marine 80.0 (+ 70.0 (* 2.2 i)) #:hp 45.0)
       'ally)))
  (define comp-clumped (car (compress-arena-sim-units clumped-marines 2)))
  (define comp-wide-fwd (car (compress-arena-sim-units wide-marines 2)))
  (define comp-wide-rev (car (compress-arena-sim-units (reverse wide-marines) 2)))
  (define-values (csx csy) (tactical-sim-unit-lateral-spread comp-clumped))
  (define-values (wsx1 wsy1) (tactical-sim-unit-lateral-spread comp-wide-fwd))
  (define-values (wsx2 wsy2) (tactical-sim-unit-lateral-spread comp-wide-rev))
  (check-true "l91-6a-lateral-spread-distinguishes-clumped-vs-wide-and-is-permutation-exact"
              (and (< (sqrt (+ (sqr csx) (sqr csy))) 0.5)
                   (> wsy1 4.0)
                   (= wsx1 wsx2)
                   (= wsy1 wsy2))
              (format "clumped=(~a,~a) wide1=(~a,~a) wide2=(~a,~a)"
                      csx csy wsx1 wsy1 wsx2 wsy2))

  ;; 6b. Domain-exact `(sc2-unit-combat-stats sym)` hazard specs (Tempest 10t ground != 13t/15t air!)
  (define hz-tempest (enemy-siege-splash-hazard-spec 'tempest))
  (define hz-tank    (enemy-siege-splash-hazard-spec 'siege-tank-sieged))
  (define hz-lurker  (enemy-siege-splash-hazard-spec 'lurker-burrowed))
  (define hz-lib-ag  (enemy-siege-splash-hazard-spec 'liberator-ag))
  (define hz-ht-full (enemy-siege-splash-hazard-spec 'high-templar 80.0 0.0))
  (define hz-ht-dry  (enemy-siege-splash-hazard-spec 'high-templar 20.0 0.0))
  (define hz-dis-rdy (enemy-siege-splash-hazard-spec 'disruptor 0.0 0.0))
  (define hz-dis-cd  (enemy-siege-splash-hazard-spec 'disruptor 0.0 15.0))
  (define hz-stasis  (enemy-siege-splash-hazard-spec 'stasis-ward))
  (check-true "l91-6b-physics-hazard-specs-domain-exact-ranges-no-hardcoded-14t"
              (and (hash? hz-tempest)
                   (= (hash-ref hz-tempest 'ground-range) 10.0)
                   (>= (hash-ref hz-tempest 'air-range) 13.0)
                   (not (= (hash-ref hz-tempest 'ground-range) (hash-ref hz-tempest 'air-range)))
                   (= (hash-ref hz-tank 'ground-range) 13.0)
                   (= (hash-ref hz-tank 'air-range) 0.0)
                   (>= (hash-ref hz-lurker 'ground-range) 8.0)
                   (= (hash-ref hz-lib-ag 'ground-range) 10.0)
                   (hash? hz-ht-full) (not hz-ht-dry)
                   (hash? hz-dis-rdy) (not hz-dis-cd)
                   (hash? hz-stasis))
              (format "tempest=~a tank=~a ht-dry=~a dis-cd=~a"
                      hz-tempest hz-tank hz-ht-dry hz-dis-cd))

  ;; 6c. Clumped ground squad vs Sieged Tank + Storm High Templar avoids frontal CommitFocusFire
  (define au-haz
    (for/list ([i (in-range 8)])
      (mk-u (+ 1200 i) 'marine (+ 80.0 (* 0.15 i)) 80.0 #:hp 45.0)))
  (define eu-haz
    (list (mk-u 2001 'siege-tank-sieged 89.0 80.0 #:hp 175.0)
          (mk-u 2002 'high-templar 87.5 80.5 #:hp 40.0 #:shield 40.0 #:energy 100.0)
          (mk-u 2003 'zealot 86.0 80.0 #:hp 100.0 #:shield 50.0)))
  (define arenas (cluster-tactical-arenas au-haz eu-haz '()))
  (define ar0 (car arenas))
  (define r-commit (simulate-mirrored-arena-pair ar0 'CommitFocusFire 'CommitFocusFire))
  (define r-flank  (simulate-mirrored-arena-pair ar0 'FlankSurround 'CommitFocusFire))
  (define r-kite   (simulate-mirrored-arena-pair ar0 'StutterKiteBack 'CommitFocusFire))
  (check-true "l91-6c-clumped-squad-vs-tank-and-storm-scores-flank-or-kite-above-frontal-commit"
              (> (max (mirrored-rollout-result-combined-value r-flank)
                      (mirrored-rollout-result-combined-value r-kite))
                 (mirrored-rollout-result-combined-value r-commit))
              (format "commit=~a flank=~a kite=~a"
                      (mirrored-rollout-result-combined-value r-commit)
                      (mirrored-rollout-result-combined-value r-flank)
                      (mirrored-rollout-result-combined-value r-kite)))

  ;; 6d. Packed `step-tactical-mirror-brain!` hazard kernel check + bit-exact reversal invariance
  (define obs-kb-fwd
    (hasheq 'frame (SC2-SECONDS->FRAMES 320)
            'base-x 32.5 'base-y 32.5 'natural-x 56.5 'natural-y 32.5
            'ally-units au-haz 'enemy-units eu-haz 'enemy-buildings '()))
  (define obs-kb-rev
    (hasheq 'frame (SC2-SECONDS->FRAMES 320)
            'base-x 32.5 'base-y 32.5 'natural-x 56.5 'natural-y 32.5
            'ally-units (reverse au-haz) 'enemy-units (reverse eu-haz) 'enemy-buildings '()))
  (define-values (_ka1 _kt1 kd1)
    (step-tactical-mirror-brain! (make-tactical-mirror-brain) obs-kb-fwd #:record-ledger? #f))
  (define-values (_ka2 _kt2 kd2)
    (step-tactical-mirror-brain! (make-tactical-mirror-brain) obs-kb-rev #:record-ledger? #f))
  (check-true "l91-6d-packed-minimax-hazard-kernel-avoids-frontal-commit-and-is-reversal-exact"
              (and (pair? kd1)
                   (equal? kd1 kd2)
                   (not (eq? (hash-ref (car kd1) 'committed-action #f) 'CommitFocusFire)))
              (format "kd1=~a kd2=~a" kd1 kd2)))

(printf "=== L91 Engine/Belief/Escrow/Cohesion/Minimax Suite: ~a PASS, ~a FAIL ===\n"
        pass-cnt fail-cnt)
(when (> fail-cnt 0)
  (exit 1))
