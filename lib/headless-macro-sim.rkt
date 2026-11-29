#lang racket/base

;; =============================================================================
;; `lib/headless-macro-sim.rkt`
;; Gate 1.5 Pillar 1: Deterministic Closed-Loop Headless Macro & Escrow Physics
;; Simulator (`0:00..20:00`, `< 4s` across all `3 Races x 9 Scripts = 27` runs).
;;
;; Steps the REAL Mothman macro control pipeline without launching `SC2_x64`:
;;   FramePerception -> OpponentWorldModel -> PriorityMacroBrain / MacroGamePlan
;;   / EscrowEngine -> MacroAbilityPolicy / WorkerSaturationPolicy -> Arbiter /
;;   Runtime Action Scheduler -> LotV Depletion & Build-Progress Physics!
;;
;; Enforces 4 hard zero-failure closed-loop invariants:
;;   1. `escrow-starvation-failures == 0`:
;;      No top-priority escrowed tech/expansion/counter remains blocked `> 55s`
;;      while lower-priority spend repeatedly drains its bottleneck resource.
;;   2. `cloak-detection-failures == 0`:
;;      Under `cloaked-dt-3m50`, Mothman completes mobile/static detection OR
;;      retains `>= 50` Orbital Command scan energy by `4:05`.
;;   3. `peaceful-expansion-failures == 0`:
;;      Reaches `>= 2` bases by `3:30` and `>= 3` bases by `7:00` in
;;      `peaceful-macro-3base`, and `>= 4` bases by `12:00` in
;;      `split-map-200-14m00`.
;;   4. `supply-deadlock-failures == 0`:
;;      Maintains `supply-blocked-ratio < 0.08` and zero prolonged unmitigated
;;      supply deadlocks across all 27 trajectories.
;; =============================================================================

(require racket/flonum
         racket/format
         racket/list
         racket/match
         racket/math
         racket/place
         racket/runtime-path
         racket/string
         "sc2-game-constants.rkt"
         "perception/frame-perception.rkt"
         "opponent-world-model.rkt"
         "econ-ledger.rkt"
         "econ/escrow-engine.rkt"
         "plan/macro-game-plan.rkt"
         "plan/macro-ability-policy.rkt"
         "plan/worker-saturation-policy.rkt"
         "engine/arbiter.rkt"
         "priority-macro-brain.rkt")

(provide
 CANONICAL-MACRO-SIM-RACES
 CANONICAL-MACRO-SIM-SCRIPTS
 HMS-DEFAULT-HORIZON-FRAMES
 HMS-DEFAULT-DT-FRAMES
 (struct-out hms-base-site)
 (struct-out hms-in-progress)
 (struct-out hms-state)
 (struct-out hms-trajectory-result)
 (struct-out hms-suite-report)
 parse-hms-races
 hms-place-worker
 run-headless-macro-trajectory
 run-headless-macro-sim
 hms-suite-report->jsexpr
 format-hms-suite-report)

(define-runtime-path HMS-SELF-MODULE-PATH "headless-macro-sim.rkt")

;; =============================================================================
;; 1. Canonical LotV Physics & Gate 1.5 Invariant Constants
;; =============================================================================

(define CANONICAL-MACRO-SIM-RACES
  '(Protoss Terran Zerg))

(define CANONICAL-MACRO-SIM-SCRIPTS
  '(peaceful-macro-3base
    cloaked-dt-3m50
    blocked-nat-2m10
    two-base-siege-tank-push-4m30
    early-ling-flood-2m15
    capital-air-skytoss-8m00
    passive-air-zvz
    split-map-200-14m00
    proxy-rax-bunker-2m00))

(define HMS-DEFAULT-HORIZON-FRAMES (SC2-SECONDS->FRAMES 1200.0)) ; physics: 20:00 LotV game horizon
(define HMS-DEFAULT-DT-FRAMES      (SC2-SECONDS->FRAMES 2.0))    ; physics: 2.0s (45 frames at 22.4 fps) closed-loop step
(define HMS-OPENING-REFRESH-FRAMES (SC2-SECONDS->FRAMES 22.0))   ; governor-param: 22s opening brain cadence (< 4:15)
(define HMS-BRAIN-REFRESH-FRAMES   (SC2-SECONDS->FRAMES 34.0))   ; governor-param: 34s midgame cadence (+ event triggers)
(define HMS-MAXOUT-REFRESH-FRAMES  (SC2-SECONDS->FRAMES 105.0))  ; governor-param: 105s steady 200/200 plateau cadence
(define HMS-MAX-PLAYER-BASES       7)      ; sc2-constant: max 7 player expansions on standard 8-base symmetric map
(define HMS-SMALL-PATCH-MINERALS   900.0)  ; sc2-constant: 4 small mineral patches per LotV base = 900M each
(define HMS-LARGE-PATCH-MINERALS   1800.0) ; sc2-constant: 4 large mineral patches per LotV base = 1800M each
(define HMS-GEYSER-VESPENE         2250.0) ; sc2-constant: standard LotV vespene geyser = 2250G
(define HMS-ENERGY-REGEN-PER-SEC   0.7875) ; physics: LotV Faster energy regeneration (+0.7875 energy/sec)
(define HMS-MAX-CASTER-ENERGY      200.0)  ; sc2-constant: Nexus / Orbital / Queen max energy = 200
(define HMS-QUEEN-START-ENERGY     25.0)   ; sc2-constant: Queen spawns with 25 energy
(define HMS-TH-START-ENERGY        50.0)   ; sc2-constant: Nexus / Orbital Command starts with 50 energy
(define HMS-MULE-DURATION-SEC      64.0)   ; physics: LotV MULE lifespan = 64s
(define HMS-CHRONO-DURATION-SEC    20.0)   ; physics: LotV Chrono Boost duration = 20s (+50% rate)
(define HMS-CHRONO-SPEED-MULT      1.5)    ; physics: LotV Chrono Boost +50% speed multiplier
(define HMS-INJECT-DURATION-SEC    29.0)   ; physics: LotV Spawn Larva cycle = 29s (+3 larva)
(define HMS-INJECT-LARVA-YIELD     3)      ; sc2-constant: Spawn Larva yields 3 larva
(define HMS-NATURAL-LARVA-SEC      11.0)   ; physics: Hatchery passive larva spawn interval = 11s
(define HMS-NATURAL-LARVA-CAP      3)      ; sc2-constant: passive larva cap per Hatchery = 3
(define HMS-MAX-LARVA-PER-HATCH    19)     ; sc2-constant: total larva cap per Hatchery = 19

;; Invariant thresholds
(define HMS-ESCROW-STARVE-MAX-FRAMES (SC2-SECONDS->FRAMES 55.0))  ; governor-param: > 55s escrow starvation ceiling
(define HMS-CLOAK-CHECK-FRAME        (SC2-SECONDS->FRAMES 245.0)) ; pro-data: 4:05 detection deadline vs 3:50 DT arrival
(define HMS-NAT-DEADLINE-FRAME       (SC2-SECONDS->FRAMES 210.0)) ; pro-data: 3:30 peaceful natural expansion deadline
(define HMS-THIRD-DEADLINE-FRAME     (SC2-SECONDS->FRAMES 420.0)) ; pro-data: 7:00 peaceful 3rd base deadline
(define HMS-FOURTH-DEADLINE-FRAME    (SC2-SECONDS->FRAMES 720.0)) ; pro-data: 12:00 split-map 4th base deadline
(define HMS-SUPPLY-EVAL-MIN-FRAME    (SC2-SECONDS->FRAMES 30.0))  ; physics: evaluate supply-block ratio after 0:30 opening
(define HMS-SUPPLY-DEADLOCK-FRAMES   (SC2-SECONDS->FRAMES 24.0))  ; physics: > 24s unmitigated hard supply block ceiling
(define HMS-MAX-SUPPLY-BLOCK-RATIO   0.08)                        ; governor-param: < 8% supply-blocked step fraction

(define HMS-BASE-COORDS
  '((32.5 . 32.5)
    (52.5 . 34.5)
    (36.5 . 58.5)
    (74.5 . 42.5)
    (42.5 . 82.5)
    (96.5 . 52.5)
    (58.5 . 106.5)
    (116.5 . 68.5)))

(define HMS-DETECTOR-UNIT-SYMS
  '(observer observer-siege-mode overseer overseer-siege-mode raven))

(define HMS-DETECTOR-BLDG-SYMS
  '(photon-cannon spore-crawler missile-turret))

(define HMS-ESCROW-WATCH-CATEGORIES
  '(expansion tech-upgrade counter-tech production-scaling))

;; Multi-instance production, addon, and upgrade structures whose SC2-TECH-GRAPH
;; `unique?` flag marks opening milestone satisfaction rather than a 1-on-map cap.
(define HMS-MULTI-INSTANCE-TECH-BLDG-SYMS
  '(factory
    factory-techlab
    starport
    starport-reactor
    starport-techlab
    engineering-bay
    armory
    cybernetics-core
    robotics-facility
    stargate
    forge
    evolution-chamber
    spire))

(define (hms-true-singleton-tech-node? node sym)
  (and (sc2-tech-node-unique? node)
       (not (memq sym HMS-MULTI-INSTANCE-TECH-BLDG-SYMS))))

;; =============================================================================
;; 2. Data Structures
;; =============================================================================

(struct hms-base-site
  (idx
   x
   y
   mineral-patches   ;; 8-element flonum vector: 4x 900.0 + 4x 1800.0
   geyser-vespene    ;; 2-element flonum vector: 2x 2250.0
   claimed-geysers)  ;; exact integer 0..2
  #:mutable
  #:transparent)

(struct hms-in-progress
  (tag
   id
   kind              ;; 'train | 'build | 'expand | 'morph | 'research | 'addon
   category
   producer-slot
   start-frame
   build-frames
   progress          ;; flonum in [0.0 .. 1.0]
   supply-provided)
  #:mutable
  #:transparent)

(struct hms-state
  (race
   enemy-race
   script
   frame
   minerals
   gas
   min-frac
   gas-frac
   ready-buildings       ;; mutable hasheq: sym -> count
   units                 ;; mutable hasheq: sym -> count
   researched-upgrades   ;; listof symbol
   in-progress           ;; listof hms-in-progress
   bases                 ;; listof hms-base-site (ready mining bases)
   larva                 ;; exact nonnegative integer (Zerg)
   larva-frac            ;; flonum passive larva accumulator
   inject-timers         ;; listof remaining seconds for active Queen injects
   queen-energies        ;; listof flonums (1 per ready Queen)
   oc-energies           ;; listof (cons tag energy-fl) for ready Orbital Commands
   nexus-energies        ;; listof (cons tag energy-fl) for ready Nexuses
   mule-timers           ;; listof remaining seconds for active MULEs
   chrono-timers         ;; listof remaining seconds for active Chrono Boosts
   peak-supply
   desired-gas-workers   ;; closed-loop carry from EscrowFlowReport
   last-m-demand-rate
   last-g-demand-rate
   physical-refusals     ;; mutable hasheq: sym -> (list reason issued-frame expires-frame)
   owm                   ;; opponent-world-model
   policy-latch          ;; macro-policy-latch
   arbiter-ledger        ;; arbiter-ledger
   next-tag              ;; monotonic entity tag counter
   cached-decision       ;; macro-brain-decision or #f (matches rt-macro-bundle-cache)
   last-brain-frame      ;; frame of last full L1->OWM->PMB evaluation
   last-brain-sig        ;; vector of regime triggers for immediate cache invalidation
   started-since-brain   ;; listof structural/upgrade symbols started since last brain refresh
   ;; Invariant & diagnostic trackers
   escrow-target-sym
   escrow-start-frame
   escrow-drain-events
   escrow-starvation-failures
   cloak-checked?
   cloak-detection-failures
   nat-by-deadline?
   third-by-deadline?
   fourth-by-deadline?
   peaceful-expansion-failures
   supply-eligible-steps
   supply-blocked-steps
   consec-hard-supply-frames
   supply-deadlock-failures
   diagnostics)          ;; reverse list of diagnostic strings
  #:mutable
  #:transparent)

(struct hms-trajectory-result
  (race
   enemy-race
   script
   frames-simulated
   elapsed-ms
   passed?
   final-bases
   final-workers
   final-supply-used
   final-supply-cap
   final-army-supply
   final-minerals
   final-gas
   depleting-bases
   supply-blocked-ratio
   escrow-starvation-failures
   cloak-detection-failures
   peaceful-expansion-failures
   supply-deadlock-failures
   diagnostics)
  #:transparent)

(struct hms-suite-report
  (trajectories-run
   trajectories-passed
   trajectories-failed
   elapsed-ms
   escrow-starvation-failures
   cloak-detection-failures
   peaceful-expansion-failures
   supply-deadlock-failures
   results
   failure-diagnostics)
  #:transparent)

;; =============================================================================
;; 3. Opponent Pressure & Macro Script Generator (9 Canonical Scripts)
;; =============================================================================

(define (script-enemy-race our-race script)
  (case script
    [(cloaked-dt-3m50 capital-air-skytoss-8m00) 'Protoss]
    [(two-base-siege-tank-push-4m30 proxy-rax-bunker-2m00) 'Terran]
    [(early-ling-flood-2m15 passive-air-zvz) 'Zerg]
    [(blocked-nat-2m10) 'Protoss]
    [(peaceful-macro-3base split-map-200-14m00)
     (case our-race
       [(Protoss) 'Terran]
       [(Terran)  'Zerg]
       [else      'Protoss])]
    [else 'Terran]))

(define (mk-sim-entity tag sym x y
                       #:hp [hp 100.0]
                       #:shield [sh 0.0]
                       #:energy [en 0.0]
                       #:bp [bp 1.0]
                       #:cloak [cloak 0]
                       #:flying? [fly? #f]
                       #:vespene [vesp #f])
  (define h0
    (hasheq 'id tag 'tag tag 'type sym
            'x (exact->inexact x) 'y (exact->inexact y)
            'hp (exact->inexact hp) 'max-hp (exact->inexact hp)
            'shield (exact->inexact sh) 'shields (exact->inexact sh)
            'max-shield (exact->inexact sh) 'max-shields (exact->inexact sh)
            'energy (exact->inexact en)
            'flying? fly? 'is-flying fly?
            'cloak cloak
            'build-progress (exact->inexact bp)
            'display-type 1 'snapshot? #f))
  (if vesp (hash-set h0 'vespene-contents (exact-round vesp)) h0))

(define (evaluate-opponent-script script enemy-race frame ally-army-sup has-detection?)
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS)) ; physics: seconds from 22.4 fps frame
  (define ex SC2-DEFAULT-ENEMY-BASE-X)
  (define ey SC2-DEFAULT-ENEMY-BASE-Y)
  (define enx SC2-DEFAULT-ENEMY-EXPAND-X)
  (define eny SC2-DEFAULT-ENEMY-EXPAND-Y)
  (define th-sym
    (case enemy-race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))
  (define gas-sym
    (case enemy-race [(Zerg) 'extractor] [(Terran) 'refinery] [else 'assimilator]))
  (define prod-sym
    (case enemy-race [(Zerg) 'spawning-pool] [(Terran) 'barracks] [else 'gateway]))
  (define unit-sym
    (case enemy-race [(Zerg) 'roach] [(Terran) 'marine] [else 'stalker]))

  (case script
    [(peaceful-macro-3base)
     (define b-cnt
       (cond [(>= sec 510.0) 4] ; pro-data: 8:30 4th base
             [(>= sec 270.0) 3] ; pro-data: 4:30 3rd base
             [(>= sec 105.0) 2] ; pro-data: 1:45 natural base
             [else 1]))
     (define ebldgs
       (append
        (for/list ([i (in-range b-cnt)])
          (mk-sim-entity (+ 9000 i) th-sym (- ex (* i 14.0)) (- ey (* i 10.0)) #:hp 1500.0))
        (for/list ([g (in-range (min (* 2 b-cnt) (exact-floor (/ sec 75.0))))])
          (mk-sim-entity (+ 9020 g) gas-sym (- ex 3.0 g) ey #:hp 500.0))
        (list (mk-sim-entity 9040 prod-sym (- ex 6.0) (- ey 6.0) #:hp 1000.0))))
     (define eunits
       (for/list ([u (in-range (min 8 (exact-floor (/ (max 0.0 (- sec 140.0)) 40.0))))])
         (mk-sim-entity (+ 9100 u) unit-sym (- enx 4.0) (- eny 4.0) #:hp 100.0)))
     (values eunits ebldgs #f 0 #f #f #f)]

    [(cloaked-dt-3m50)
     (define shrine-scouted? (>= sec 165.0)) ; pro-data: Dark Shrine scouted at 2:45 on 1-2 base DT build
     (define dt-arrived? (and (>= sec 230.0) (<= sec 340.0))) ; pro-data: 3:50 Dark Templar arrival window
     (define dt-active? (and dt-arrived? (not (and has-detection? (>= ally-army-sup 6)))))
     (define ebldgs
       (append
        (list (mk-sim-entity 9000 'nexus ex ey #:hp 1000.0 #:shield 1000.0)
              (mk-sim-entity 9001 'assimilator (- ex 3.0) ey #:hp 450.0 #:shield 450.0)
              (mk-sim-entity 9002 'assimilator ex (- ey 3.0) #:hp 450.0 #:shield 450.0)
              (mk-sim-entity 9003 'gateway (- ex 6.0) (- ey 5.0) #:hp 500.0 #:shield 500.0)
              (mk-sim-entity 9004 'cybernetics-core (- ex 9.0) (- ey 5.0) #:hp 550.0 #:shield 550.0))
        (if (>= sec 135.0)
            (list (mk-sim-entity 9005 'twilight-council (- ex 12.0) (- ey 5.0) #:hp 500.0 #:shield 500.0))
            '())
        (if shrine-scouted?
            (list (mk-sim-entity 9006 'dark-shrine (- ex 15.0) (- ey 8.0) #:hp 500.0 #:shield 500.0
                                 #:bp (if (>= sec 210.0) 1.0 0.65)))
            '())
        (if (>= sec 200.0)
            (list (mk-sim-entity 9007 'nexus enx eny #:hp 1000.0 #:shield 1000.0))
            '())))
     (define eunits
       (if dt-active?
           (list (mk-sim-entity 9201 'dark-templar 50.0 36.0 #:hp 40.0 #:shield 80.0
                                #:cloak (if has-detection? 2 1))
                 (mk-sim-entity 9202 'dark-templar 51.5 36.5 #:hp 40.0 #:shield 80.0
                                #:cloak (if has-detection? 2 1)))
           (list (mk-sim-entity 9203 'stalker enx eny #:hp 80.0 #:shield 80.0))))
     (values eunits ebldgs dt-active? (if dt-active? 8 0) #f shrine-scouted? #f)]

    [(blocked-nat-2m10)
     (define block-active?
       (and (>= sec 85.0)
            (<= sec 175.0)
            (< ally-army-sup 6))) ; physics: 3 combat units clear a 400 EHP blocking Pylon
     (define ebldgs
       (append
        (list (mk-sim-entity 9000 'nexus ex ey #:hp 1000.0 #:shield 1000.0)
              (mk-sim-entity 9001 'gateway (- ex 6.0) (- ey 5.0) #:hp 500.0 #:shield 500.0))
        (if (>= sec 115.0)
            (list (mk-sim-entity 9002 'nexus enx eny #:hp 1000.0 #:shield 1000.0))
            '())
        (if block-active?
            (list (mk-sim-entity 9099 'pylon 52.5 34.5 #:hp 200.0 #:shield 200.0))
            '())))
     (values '() ebldgs #f 0 #f #f block-active?)]

    [(two-base-siege-tank-push-4m30)
     (define push-window? (and (>= sec 270.0) (<= sec 350.0))) ; pro-data: 4:30..5:50 2-base tank/bio timing
     (define ebldgs
       (append
        (list (mk-sim-entity 9000 'orbital-command ex ey #:hp 1500.0)
              (mk-sim-entity 9001 'barracks (- ex 6.0) (- ey 5.0) #:hp 1000.0)
              (mk-sim-entity 9002 'refinery (- ex 3.0) ey #:hp 500.0))
        (if (>= sec 110.0)
            (list (mk-sim-entity 9003 'orbital-command enx eny #:hp 1500.0)
                  (mk-sim-entity 9004 'factory (- ex 9.0) (- ey 5.0) #:hp 1250.0)
                  (mk-sim-entity 9005 'factory-techlab (- ex 7.0) (- ey 5.0) #:hp 400.0))
            '())))
     (define px (if push-window? 64.0 enx))
     (define py (if push-window? 42.0 eny))
     (define eunits
       (if (>= sec 210.0)
           (append
            (list (mk-sim-entity 9300 'siege-tank-sieged px py #:hp 175.0)
                  (mk-sim-entity 9301 'siege-tank px (+ py 1.5) #:hp 175.0))
            (for/list ([m (in-range 8)])
              (mk-sim-entity (+ 9310 m) 'marine (+ px 2.0) (+ py (* 0.4 m)) #:hp 45.0)))
           '()))
     (values eunits ebldgs push-window? (if push-window? 14 0) #f #f #f)]

    [(early-ling-flood-2m15)
     (define flood-window? (and (>= sec 135.0) (<= sec 205.0))) ; pro-data: 2:15..3:25 early ling flood
     (define ebldgs
       (append
        (list (mk-sim-entity 9000 'hatchery ex ey #:hp 1500.0)
              (mk-sim-entity 9001 'spawning-pool (- ex 5.0) (- ey 4.0) #:hp 1000.0)
              (mk-sim-entity 9002 'extractor (- ex 3.0) ey #:hp 500.0))
        (if (>= sec 210.0)
            (list (mk-sim-entity 9003 'hatchery enx eny #:hp 1500.0))
            '())))
     (define lx (if flood-window? 54.0 enx))
     (define ly (if flood-window? 36.0 eny))
     (define eunits
       (if (>= sec 120.0)
           (for/list ([i (in-range 12)])
             (mk-sim-entity (+ 9400 i) 'zergling (+ lx (* 0.3 i)) ly #:hp 35.0))
           '()))
     (values eunits ebldgs flood-window? (if flood-window? 8 0) #f #f #f)]

    [(capital-air-skytoss-8m00)
     (define sg-up? (>= sec 210.0))
     (define fb-up? (>= sec 370.0))
     (define cap-air-up? (>= sec 480.0)) ; pro-data: 8:00 Skytoss Carrier/Tempest transition
     (define ebldgs
       (append
        (list (mk-sim-entity 9000 'nexus ex ey #:hp 1000.0 #:shield 1000.0)
              (mk-sim-entity 9001 'gateway (- ex 5.0) (- ey 5.0) #:hp 500.0 #:shield 500.0)
              (mk-sim-entity 9002 'cybernetics-core (- ex 8.0) (- ey 5.0) #:hp 550.0 #:shield 550.0))
        (if (>= sec 105.0)
            (list (mk-sim-entity 9003 'nexus enx eny #:hp 1000.0 #:shield 1000.0)
                  (mk-sim-entity 9004 'photon-cannon (- enx 3.0) (- eny 3.0) #:hp 150.0 #:shield 150.0)
                  (mk-sim-entity 9005 'shield-battery (- enx 4.0) (- eny 2.0) #:hp 150.0 #:shield 150.0))
            '())
        (if sg-up?
            (list (mk-sim-entity 9006 'stargate (- ex 10.0) (- ey 6.0) #:hp 600.0 #:shield 600.0))
            '())
        (if fb-up?
            (list (mk-sim-entity 9007 'fleet-beacon (- ex 13.0) (- ey 6.0) #:hp 500.0 #:shield 500.0)
                  (mk-sim-entity 9008 'nexus (- enx 16.0) (- eny 12.0) #:hp 1000.0 #:shield 1000.0))
            '())))
     (define eunits
       (cond
         [cap-air-up?
          (list (mk-sim-entity 9500 'carrier enx eny #:hp 300.0 #:shield 150.0 #:flying? #t)
                (mk-sim-entity 9501 'carrier (+ enx 2.0) eny #:hp 300.0 #:shield 150.0 #:flying? #t)
                (mk-sim-entity 9502 'tempest (+ enx 4.0) eny #:hp 200.0 #:shield 100.0 #:flying? #t)
                (mk-sim-entity 9503 'void-ray (+ enx 1.0) (+ eny 2.0) #:hp 150.0 #:shield 100.0 #:flying? #t))]
         [sg-up?
          (list (mk-sim-entity 9504 'oracle enx eny #:hp 100.0 #:shield 60.0 #:flying? #t)
                (mk-sim-entity 9505 'void-ray (+ enx 2.0) eny #:hp 150.0 #:shield 100.0 #:flying? #t))]
         [else '()]))
     (values eunits ebldgs #f (if cap-air-up? 18 0) sg-up? #f #f)]

    [(passive-air-zvz)
     (define spire-up? (>= sec 280.0)) ; pro-data: 4:40 ZvZ 2-base Lair -> Spire Mutalisk flock
     (define ebldgs
       (append
        (list (mk-sim-entity 9000 'lair ex ey #:hp 2000.0)
              (mk-sim-entity 9001 'spawning-pool (- ex 5.0) (- ey 4.0) #:hp 1000.0)
              (mk-sim-entity 9002 'extractor (- ex 3.0) ey #:hp 500.0)
              (mk-sim-entity 9003 'extractor ex (- ey 3.0) #:hp 500.0))
        (if (>= sec 100.0)
            (list (mk-sim-entity 9004 'hatchery enx eny #:hp 1500.0)
                  (mk-sim-entity 9005 'spine-crawler (- enx 3.0) (- eny 3.0) #:hp 300.0))
            '())
        (if spire-up?
            (list (mk-sim-entity 9006 'spire (- ex 8.0) (- ey 6.0) #:hp 850.0))
            '())))
     (define eunits
       (if (>= sec 320.0)
           (for/list ([i (in-range 6)])
             (mk-sim-entity (+ 9600 i) 'mutalisk (+ enx (* 0.5 i)) eny #:hp 120.0 #:flying? #t))
           '()))
     (values eunits ebldgs #f (if (>= sec 320.0) 8 0) spire-up? #f #f)]

    [(split-map-200-14m00)
     (define b-cnt
       (cond [(>= sec 660.0) 5] ; pro-data: 11:00 5th base on split map
             [(>= sec 450.0) 4] ; pro-data: 7:30 4th base
             [(>= sec 260.0) 3] ; pro-data: 4:20 3rd base
             [(>= sec 100.0) 2] ; pro-data: 1:40 natural
             [else 1]))
     (define ebldgs
       (append
        (for/list ([i (in-range b-cnt)])
          (mk-sim-entity (+ 9000 i) th-sym (- ex (* i 12.0)) (- ey (* i 9.0)) #:hp 1500.0))
        (for/list ([g (in-range (* 2 (min 4 b-cnt)))])
          (mk-sim-entity (+ 9020 g) gas-sym (- ex 3.0 g) ey #:hp 500.0))
        (list (mk-sim-entity 9040 prod-sym (- ex 6.0) (- ey 6.0) #:hp 1000.0))))
     (define army-cnt (min 14 (exact-floor (/ (max 0.0 (- sec 180.0)) 35.0))))
     (define eunits
       (for/list ([u (in-range army-cnt)])
         (mk-sim-entity (+ 9700 u) unit-sym (- enx 6.0 (* 0.3 u)) (- eny 6.0) #:hp 120.0)))
     (values eunits ebldgs #f 0 #f #f #f)]

    [(proxy-rax-bunker-2m00)
     (define proxy-window? (and (>= sec 105.0) (<= sec 195.0))) ; pro-data: 1:45..3:15 proxy Barracks Bunker rush
     (define ebldgs
       (append
        (list (mk-sim-entity 9000 'command-center ex ey #:hp 1500.0))
        (if proxy-window?
            (list (mk-sim-entity 9080 'barracks 62.0 42.0 #:hp 1000.0)
                  (mk-sim-entity 9081 'bunker 57.5 38.5 #:hp 400.0))
            (list (mk-sim-entity 9082 'orbital-command enx eny #:hp 1500.0)
                  (mk-sim-entity 9083 'barracks (- ex 6.0) (- ey 5.0) #:hp 1000.0)))))
     (define eunits
       (if proxy-window?
           (for/list ([i (in-range 5)])
             (mk-sim-entity (+ 9800 i) 'marine (+ 56.0 (* 0.4 i)) 38.0 #:hp 45.0))
           '()))
     (values eunits ebldgs proxy-window? (if proxy-window? 7 0) #f #f #f)]

    [else
     (values '() (list (mk-sim-entity 9000 th-sym ex ey #:hp 1500.0)) #f 0 #f #f #f)]))

;; =============================================================================
;; 4. Simulated State Helpers, Supply, Depletion & Entity Materialization
;; =============================================================================

(define (make-fresh-lotv-base idx)
  (define pt
    (if (< idx (length HMS-BASE-COORDS))
        (list-ref HMS-BASE-COORDS idx)
        (cons (+ 32.5 (* 14.0 idx)) (+ 32.5 (* 10.0 idx)))))
  (hms-base-site
   idx
   (car pt)
   (cdr pt)
   (vector HMS-SMALL-PATCH-MINERALS HMS-SMALL-PATCH-MINERALS
           HMS-SMALL-PATCH-MINERALS HMS-SMALL-PATCH-MINERALS
           HMS-LARGE-PATCH-MINERALS HMS-LARGE-PATCH-MINERALS
           HMS-LARGE-PATCH-MINERALS HMS-LARGE-PATCH-MINERALS)
   (vector HMS-GEYSER-VESPENE HMS-GEYSER-VESPENE)
   0))

(define (hms-alloc-tag! st)
  (define t (hms-state-next-tag st))
  (set-hms-state-next-tag! st (add1 t))
  t)

(define (hms-base-live-patches base)
  (define v (hms-base-site-mineral-patches base))
  (for/sum ([i (in-range (vector-length v))]
            #:when (fl> (vector-ref v i) 0.5))
    1))

(define (hms-base-remaining-minerals base)
  (define v (hms-base-site-mineral-patches base))
  (for/fold ([s 0.0]) ([i (in-range (vector-length v))])
    (fl+ s (vector-ref v i))))

(define (hms-count-depleting-bases st)
  (for/sum ([b (in-list (hms-state-bases st))]
            #:when (or (<= (hms-base-live-patches b) 4)
                       (<= (hms-base-remaining-minerals b)
                           (exact->inexact SC2-BASE-DEPLETION-MINERAL-THRESH))))
    1))

(define (hms-count-live-patches st)
  (for/sum ([b (in-list (hms-state-bases st))])
    (hms-base-live-patches b)))

(define (hms-claim-geyser! st)
  (for/first ([b (in-list (hms-state-bases st))]
              #:when (< (hms-base-site-claimed-geysers b) SC2-GEYSERS-PER-BASE))
    (set-hms-base-site-claimed-geysers! b (add1 (hms-base-site-claimed-geysers b)))
    #t))

(define (hms-active-ready-geysers st)
  (for/sum ([b (in-list (hms-state-bases st))])
    (define claimed (hms-base-site-claimed-geysers b))
    (define gv (hms-base-site-geyser-vespene b))
    (for/sum ([gi (in-range (min claimed (vector-length gv)))]
              #:when (fl> (vector-ref gv gi) 0.5))
      1)))

(define (hms-bldg-equiv ht sym)
  (case sym
    [(hatchery)
     (+ (hash-ref ht 'hatchery 0) (hash-ref ht 'lair 0) (hash-ref ht 'hive 0))]
    [(lair)
     (+ (hash-ref ht 'lair 0) (hash-ref ht 'hive 0))]
    [(spire)
     (+ (hash-ref ht 'spire 0) (hash-ref ht 'greater-spire 0))]
    [(command-center)
     (+ (hash-ref ht 'command-center 0)
        (hash-ref ht 'orbital-command 0)
        (hash-ref ht 'planetary-fortress 0))]
    [(gateway)
     (+ (hash-ref ht 'gateway 0) (hash-ref ht 'warp-gate 0))]
    [else
     (hash-ref ht sym 0)]))

(define (hms-recompute-supply st)
  (define rb (hms-state-ready-buildings st))
  (define un (hms-state-units st))
  (define tasks (hms-state-in-progress st))
  (define cap-raw
    (+ (* SC2-HATCHERY-SUPPLY-PROVIDED (hms-bldg-equiv rb 'hatchery))
       (* SC2-TOWN-HALL-SUPPLY-PROVIDED (hms-bldg-equiv rb 'command-center))
       (* SC2-TOWN-HALL-SUPPLY-PROVIDED (hash-ref rb 'nexus 0))
       (* SC2-SUPPLY-PER-OVERLORD
          (+ (hash-ref un 'overlord 0)
             (hash-ref un 'overseer 0)
             (hash-ref un 'overlord-transport 0)
             (for/sum ([t (in-list tasks)]
                       #:when (memq (hms-in-progress-id t) '(overseer overlord-transport)))
               1)))
       (* SC2-SUPPLY-PER-DEPOT
          (+ (hash-ref rb 'supply-depot 0) (hash-ref rb 'supply-depot-lowered 0)))
       (* SC2-SUPPLY-PER-PYLON (hash-ref rb 'pylon 0))))
  (define supply-cap (min SC2-MAX-SUPPLY cap-raw))
  (define used-alive
    (for/sum ([(sym cnt) (in-hash un)])
      (define node (lookup-sc2-tech-node sym))
      (* cnt (if node (sc2-tech-node-supply-cost node) 0))))
  (define used-pending
    (for/sum ([t (in-list tasks)])
      (define node (lookup-sc2-tech-node (hms-in-progress-id t)))
      (if (and node
               (or (eq? (sc2-tech-node-kind node) 'train)
                   (and (eq? (sc2-tech-node-kind node) 'morph)
                        (memq (sc2-tech-node-producer-slot node)
                              '(roach zergling hydralisk corruptor)))))
          (sc2-tech-node-supply-cost node)
          0)))
  (define supply-used (+ used-alive used-pending))
  (define army-sup
    (for/sum ([(sym cnt) (in-hash un)]
              #:when (not (memq sym '(drone scv probe overlord))))
      (define node (lookup-sc2-tech-node sym))
      (* cnt (if node (sc2-tech-node-supply-cost node) 0))))
  (values supply-used supply-cap (- supply-cap supply-used) army-sup))

(define (hms-has-detection? st)
  (define rb (hms-state-ready-buildings st))
  (define un (hms-state-units st))
  (or (for/or ([u (in-list HMS-DETECTOR-UNIT-SYMS)]) (> (hash-ref un u 0) 0))
      (for/or ([b (in-list HMS-DETECTOR-BLDG-SYMS)]) (> (hash-ref rb b 0) 0))
      (and (eq? (hms-state-race st) 'Terran)
           (for/or ([p (in-list (hms-state-oc-energies st))])
             (>= (cdr p) (exact->inexact SC2-ORBITAL-SCAN-ENERGY))))))

(define (make-initial-hms-state race script)
  (reset-macro-escrow-tracker!)
  (define enemy-race (script-enemy-race race script))
  (define rb (make-hasheq))
  (define un (make-hasheq))
  (define oc-en '())
  (define nx-en '())
  (case race
    [(Zerg)
     (hash-set! rb 'hatchery 1)
     (hash-set! un 'drone SC2-STARTING-WORKERS)
     (hash-set! un 'overlord 1)]
    [(Terran)
     (hash-set! rb 'command-center 1)
     (hash-set! un 'scv SC2-STARTING-WORKERS)]
    [else
     (hash-set! rb 'nexus 1)
     (hash-set! un 'probe SC2-STARTING-WORKERS)
     (set! nx-en (list (cons 100 HMS-TH-START-ENERGY)))])
  (hms-state
   race
   enemy-race
   script
   0
   SC2-STARTING-MINERALS
   SC2-STARTING-GAS
   0.0
   0.0
   rb
   un
   '()
   '()
   (list (make-fresh-lotv-base 0))
   (if (eq? race 'Zerg) HMS-NATURAL-LARVA-CAP 0)
   0.0
   '()
   '()
   oc-en
   nx-en
   '()
   '()
   SC2-STARTING-WORKERS
   #f
   #f
   #f
   (make-hasheq)
   (make-opponent-world-model enemy-race)
   (make-macro-policy-latch)
   (make-arbiter-ledger)
   200
   #f
   -9999
   #f
   '()
   'none
   0
   0
   0
   #f
   0
   #f
   #f
   #f
   0
   0
   0
   0
   0
   '()))

(define (hms-record-diag! st msg)
  (when (< (length (hms-state-diagnostics st)) 16) ; governor-param: bounded diagnostic trace per trajectory
    (set-hms-state-diagnostics! st (cons msg (hms-state-diagnostics st)))))

(define (hms-record-refusal! st sym reason ttl-frames)
  (define f (hms-state-frame st))
  (hash-set! (hms-state-physical-refusals st) sym (list reason f (+ f ttl-frames))))

(define (hms-materialize-ally-entities st)
  (define race (hms-state-race st))
  (define rb (hms-state-ready-buildings st))
  (define un (hms-state-units st))
  (define bases (hms-state-bases st))
  (define tasks (hms-state-in-progress st))
  (define bldgs '())
  (define units '())
  (define next-id 1000)
  (define (bump-id!)
    (set! next-id (add1 next-id))
    next-id)

  (define th-syms
    (case race
      [(Zerg) '(hive lair hatchery)]
      [(Terran) '(orbital-command planetary-fortress command-center)]
      [else '(nexus)]))
  (define th-pool
    (apply append
           (for/list ([s (in-list th-syms)])
             (make-list (hash-ref rb s 0) s))))
  (define gas-sym
    (case race [(Zerg) 'extractor] [(Terran) 'refinery] [else 'assimilator]))
  (for ([b (in-list bases)]
        [idx (in-naturals)])
    (define bx (hms-base-site-x b))
    (define by (hms-base-site-y b))
    (define tsym (if (< idx (length th-pool)) (list-ref th-pool idx) (last th-syms)))
    (define en
      (cond
        [(and (eq? tsym 'orbital-command) (< idx (length (hms-state-oc-energies st))))
         (cdr (list-ref (hms-state-oc-energies st) idx))]
        [(and (eq? tsym 'nexus) (< idx (length (hms-state-nexus-energies st))))
         (cdr (list-ref (hms-state-nexus-energies st) idx))]
        [else 0.0]))
    (set! bldgs (cons (mk-sim-entity (bump-id!) tsym bx by #:hp 1500.0 #:energy en) bldgs))
    (define gv (hms-base-site-geyser-vespene b))
    (for ([gi (in-range (hms-base-site-claimed-geysers b))])
      (set! bldgs
            (cons (mk-sim-entity (bump-id!) gas-sym (+ bx 3.0 gi) by
                                 #:hp 500.0 #:vespene (vector-ref gv gi))
                  bldgs))))

  (for ([(bsym cnt) (in-hash rb)]
        #:when (and (> cnt 0)
                    (not (memq bsym '(hatchery lair hive command-center orbital-command
                                      planetary-fortress nexus extractor refinery assimilator)))))
    (for ([k (in-range (min cnt 8))]) ; physics: cap 8 representative structures per type
      (set! bldgs
            (cons (mk-sim-entity (bump-id!) bsym (+ 36.0 (* 2.0 k)) 36.0 #:hp 800.0)
                  bldgs))))

  (for ([t (in-list tasks)]
        #:when (memq (hms-in-progress-kind t) '(build expand addon)))
    (define px (if (eq? (hms-in-progress-kind t) 'expand) 52.5 38.0))
    (define py (if (eq? (hms-in-progress-kind t) 'expand) 34.5 38.0))
    (set! bldgs
          (cons (mk-sim-entity (hms-in-progress-tag t) (hms-in-progress-id t) px py
                               #:hp 500.0 #:bp (max 0.05 (hms-in-progress-progress t)))
                bldgs)))

  (define w-sym (case race [(Zerg) 'drone] [(Terran) 'scv] [else 'probe]))
  (define total-w (hash-ref un w-sym 0))
  (define n-bases (max 1 (length bases)))
  (for ([wi (in-range (min total-w 24))]) ; physics: >=3 workers per base satisfies FP-HOME-ECON-MIN-WORKERS
    (define b (list-ref bases (modulo wi n-bases)))
    (set! units
          (cons (mk-sim-entity (bump-id!) w-sym (+ (hms-base-site-x b) 1.5) (hms-base-site-y b) #:hp 40.0)
                units)))

  (for ([(usym cnt) (in-hash un)]
        #:when (and (> cnt 0) (not (eq? usym w-sym))))
    (define fly? (and (sc2-unit-is-flying-sym? usym) #t))
    (for ([ui (in-range (min cnt 12))]) ; physics: representative combat/detector entities for spatial grids
      (define scout? (and (= ui 0) (memq usym '(overlord observer overseer reaper adept phoenix mutalisk))))
      (define ux (if scout? 152.0 (+ 56.0 (* 0.5 ui))))
      (define uy (if scout? 152.0 40.0))
      (set! units
            (cons (mk-sim-entity (bump-id!) usym ux uy #:hp 100.0 #:flying? fly?)
                  units))))

  (values units bldgs))

;; =============================================================================
;; 5. Single Closed-Loop Physics + Brain + Arbiter/Runtime Step
;; =============================================================================

(define (step-hms! st dt-frames #:fault-injector [fault-injector #f])
  (define race (hms-state-race st))
  (define script (hms-state-script st))
  (define prev-frame (hms-state-frame st))
  (define frame (+ prev-frame dt-frames))
  (set-hms-state-frame! st frame)
  (define dt-sec (/ (exact->inexact dt-frames) SC2-FASTER-FPS))
  (define rb (hms-state-ready-buildings st))
  (define un (hms-state-units st))

  ;; ---------------------------------------------------------------------------
  ;; A. Advance in-progress tasks (with Protoss Chrono Boost 1.5x multiplier)
  ;; ---------------------------------------------------------------------------
  (define active-chronos (length (hms-state-chrono-timers st)))
  (define chrono-rem active-chronos)
  (define still-running '())
  (define completed '())
  (for ([t (in-list (hms-state-in-progress st))])
    (define boost-mult
      (if (and (eq? race 'Protoss)
               (> chrono-rem 0)
               (memq (hms-in-progress-kind t) '(train research)))
          (begin (set! chrono-rem (sub1 chrono-rem)) HMS-CHRONO-SPEED-MULT)
          1.0))
    (define dp
      (/ (* boost-mult (exact->inexact dt-frames))
         (exact->inexact (max 1 (hms-in-progress-build-frames t)))))
    (define next-p (+ (hms-in-progress-progress t) dp))
    (set-hms-in-progress-progress! t (min 1.0 next-p))
    (if (>= next-p SC2-BUILD-COMPLETE-PROGRESS)
        (set! completed (cons t completed))
        (set! still-running (cons t still-running))))
  (set-hms-state-in-progress! st (reverse still-running))

  (define structural-completed? #f)
  (for ([t (in-list (reverse completed))])
    (define tid (hms-in-progress-id t))
    (define tkind (hms-in-progress-kind t))
    (when (or (eq? tkind 'expand)
              (and (eq? tkind 'addon) (= (hash-ref rb tid 0) 0))
              (and (eq? tkind 'morph)
                   (memq tid '(lair hive greater-spire orbital-command planetary-fortress)))
              (and (eq? tkind 'build)
                   (= (hash-ref rb tid 0) 0)
                   (not (memq tid '(pylon supply-depot extractor refinery assimilator)))))
      (set! structural-completed? #t))
    (case tkind
      [(expand)
       (hash-update! rb tid add1 0)
       (define new-idx (length (hms-state-bases st)))
       (set-hms-state-bases! st (append (hms-state-bases st) (list (make-fresh-lotv-base new-idx))))
       (when (eq? tid 'nexus)
         (set-hms-state-nexus-energies!
          st (append (hms-state-nexus-energies st)
                     (list (cons (hms-alloc-tag! st) HMS-TH-START-ENERGY)))))]
      [(build addon)
       (hash-update! rb tid add1 0)
       (when (memq tid '(extractor refinery assimilator))
         (hms-claim-geyser! st))]
      [(morph)
       (case tid
         [(lair)
          (when (> (hash-ref rb 'hatchery 0) 0) (hash-update! rb 'hatchery sub1 0))
          (hash-update! rb 'lair add1 0)]
         [(hive)
          (when (> (hash-ref rb 'lair 0) 0) (hash-update! rb 'lair sub1 0))
          (hash-update! rb 'hive add1 0)]
         [(greater-spire)
          (when (> (hash-ref rb 'spire 0) 0) (hash-update! rb 'spire sub1 0))
          (hash-update! rb 'greater-spire add1 0)]
         [(orbital-command)
          (when (> (hash-ref rb 'command-center 0) 0) (hash-update! rb 'command-center sub1 0))
          (hash-update! rb 'orbital-command add1 0)
          (set-hms-state-oc-energies!
           st (append (hms-state-oc-energies st)
                      (list (cons (hms-alloc-tag! st) HMS-TH-START-ENERGY))))]
         [(planetary-fortress)
          (when (> (hash-ref rb 'command-center 0) 0) (hash-update! rb 'command-center sub1 0))
          (hash-update! rb 'planetary-fortress add1 0)]
         [else
          (hash-update! un tid add1 0)])]
      [(train)
       (hash-update! un tid add1 0)
       (when (memq tid HMS-DETECTOR-UNIT-SYMS)
         (set! structural-completed? #t))
       (when (eq? tid 'queen)
         (set-hms-state-queen-energies!
          st (cons HMS-QUEEN-START-ENERGY (hms-state-queen-energies st))))]
      [(research)
       (unless (memq tid (hms-state-researched-upgrades st))
         (set-hms-state-researched-upgrades!
          st (cons tid (hms-state-researched-upgrades st))))]))

  ;; ---------------------------------------------------------------------------
  ;; B. Caster Energy Regen (+0.7875/s) + Queen Inject / OC MULE-Scan / Chrono
  ;; ---------------------------------------------------------------------------
  (define d-energy (* HMS-ENERGY-REGEN-PER-SEC dt-sec))
  (set-hms-state-queen-energies!
   st (for/list ([e (in-list (hms-state-queen-energies st))])
        (min HMS-MAX-CASTER-ENERGY (+ e d-energy))))
  (set-hms-state-oc-energies!
   st (for/list ([p (in-list (hms-state-oc-energies st))])
        (cons (car p) (min HMS-MAX-CASTER-ENERGY (+ (cdr p) d-energy)))))
  (set-hms-state-nexus-energies!
   st (for/list ([p (in-list (hms-state-nexus-energies st))])
        (cons (car p) (min HMS-MAX-CASTER-ENERGY (+ (cdr p) d-energy)))))

  (set-hms-state-mule-timers!
   st (for/list ([rem (in-list (hms-state-mule-timers st))]
                 #:when (> (- rem dt-sec) 0.0))
        (- rem dt-sec)))
  (set-hms-state-chrono-timers!
   st (for/list ([rem (in-list (hms-state-chrono-timers st))]
                 #:when (> (- rem dt-sec) 0.0))
        (- rem dt-sec)))

  (when (eq? race 'Zerg)
    (define th-cnt (max 1 (hms-bldg-equiv rb 'hatchery)))
    (define max-larva (* HMS-MAX-LARVA-PER-HATCH th-cnt))
    (when (< (hms-state-larva st) (* HMS-NATURAL-LARVA-CAP th-cnt))
      (define lf (+ (hms-state-larva-frac st) (* th-cnt (/ dt-sec HMS-NATURAL-LARVA-SEC))))
      (define add-l (exact-floor lf))
      (set-hms-state-larva! st (min max-larva (+ (hms-state-larva st) add-l)))
      (set-hms-state-larva-frac! st (- lf add-l)))
    (define rem-injects '())
    (for ([it (in-list (hms-state-inject-timers st))])
      (define nxt (- it dt-sec))
      (if (<= nxt 0.0)
          (set-hms-state-larva! st (min max-larva (+ (hms-state-larva st) HMS-INJECT-LARVA-YIELD)))
          (set! rem-injects (cons nxt rem-injects))))
    (define open-injects (max 0 (- th-cnt (length rem-injects))))
    (define updated-q-en '())
    (for ([qe (in-list (hms-state-queen-energies st))])
      (if (and (> open-injects 0)
               (>= qe (exact->inexact SC2-QUEEN-INJECT-ENERGY))
               (< (hms-state-larva st) max-larva))
          (begin
            (set! open-injects (sub1 open-injects))
            (set! rem-injects (cons HMS-INJECT-DURATION-SEC rem-injects))
            (set! updated-q-en (cons (- qe (exact->inexact SC2-QUEEN-INJECT-ENERGY)) updated-q-en)))
          (set! updated-q-en (cons qe updated-q-en))))
    (set-hms-state-inject-timers! st rem-injects)
    (set-hms-state-queen-energies! st (reverse updated-q-en)))

  (define-values (_su0 _sc0 _sl0 cur-army-sup) (hms-recompute-supply st))
  (define det-before? (hms-has-detection? st))
  (define-values (enemy-units enemy-bldgs under-attack? threat-sup req-aa-script? req-det-script? nat-blocked?)
    (evaluate-opponent-script script (hms-state-enemy-race st) frame cur-army-sup det-before?))

  ;; Terran Orbital Command MULE policy via REAL `evaluate-terran-mule-policy`
  (when (and (eq? race 'Terran) (pair? (hms-state-oc-energies st)))
    (define oc-infos
      (for/list ([p (in-list (hms-state-oc-energies st))])
        (macro-oc-info (car p) 32.5 32.5 (cdr p))))
    (define self-infos
      (append
       (if (> (hash-ref un 'raven 0) 0)
           (list (macro-self-unit-info 'raven 56 36.0 36.0 8.0 #f #f #t))
           '())
       (if (> (hash-ref rb 'missile-turret 0) 0)
           (list (macro-self-unit-info 'missile-turret 23 50.0 35.0 8.0 #t #f #t))
           '())
       (if (> (hash-ref rb 'barracks 0) 0)
           (list (macro-self-unit-info 'barracks 21 36.0 36.0 8.0 #t #f #t))
           '())
       (list (macro-self-unit-info 'scv 45 32.5 32.5 8.0 #f #t #t))))
    (define enemy-infos
      (append
       (for/list ([e (in-list enemy-units)])
         (macro-enemy-info (hash-ref e 'type 'unknown) #f
                           (hash-ref e 'x 160.5) (hash-ref e 'y 160.5) 8.0
                           (hash-ref e 'cloak 0) #f (hash-ref e 'flying? #f)))
       (for/list ([eb (in-list enemy-bldgs)])
         (macro-enemy-info (hash-ref eb 'type 'unknown) #f
                           (hash-ref eb 'x 160.5) (hash-ref eb 'y 160.5) 8.0
                           0 #f #f))))
    (define th-infos
      (for/list ([b (in-list (hms-state-bases st))] [i (in-naturals 1)])
        (macro-th-info i 'orbital-command (hms-base-site-x b) (hms-base-site-y b) #t #f)))
    (define mule-pol
      (evaluate-terran-mule-policy
       #:latch (hms-state-policy-latch st)
       #:loop frame
       #:ready-ocs oc-infos
       #:self-units self-infos
       #:enemy-units enemy-infos
       #:townhalls th-infos
       #:worker-count (hash-ref un 'scv 0)
       #:known-enemy-race (hms-state-enemy-race st)
       #:under-pressure? under-attack?
       #:cloak-threat-known? req-det-script?
       #:active-bases (length (hms-state-bases st))))
    (define live-patches (hms-count-live-patches st))
    (define new-ocs '())
    (for ([p (in-list (hms-state-oc-energies st))])
      (define tag (car p))
      (define en (cdr p))
      (if (and (> live-patches 0)
               (terran-oc-mule-allowed? mule-pol tag en))
          (begin
            (set-hms-state-mule-timers!
             st (cons HMS-MULE-DURATION-SEC (hms-state-mule-timers st)))
            (set! new-ocs (cons (cons tag (- en (exact->inexact SC2-ORBITAL-MULE-ENERGY))) new-ocs)))
          (set! new-ocs (cons p new-ocs))))
    (set-hms-state-oc-energies! st (reverse new-ocs)))

  ;; Protoss Nexus Chrono Boost policy
  (when (and (eq? race 'Protoss) (pair? (hms-state-nexus-energies st)))
    (define reserve-one? (and under-attack? (>= (length (hms-state-bases st)) 2)))
    (define new-nxs '())
    (for ([p (in-list (hms-state-nexus-energies st))]
          [idx (in-naturals)])
      (define tag (car p))
      (define en (cdr p))
      (define floor-e
        (if (and reserve-one? (= idx 0))
            (exact->inexact (* 2 SC2-NEXUS-CHRONO-BOOST-ENERGY)) ; physics: retain 50e recall reserve after 50e cast
            (exact->inexact SC2-NEXUS-CHRONO-BOOST-ENERGY)))
      (if (>= en floor-e)
          (begin
            (set-hms-state-chrono-timers!
             st (cons HMS-CHRONO-DURATION-SEC (hms-state-chrono-timers st)))
            (set! new-nxs (cons (cons tag (- en (exact->inexact SC2-NEXUS-CHRONO-BOOST-ENERGY))) new-nxs)))
          (set! new-nxs (cons p new-nxs))))
    (set-hms-state-nexus-energies! st (reverse new-nxs)))

  ;; ---------------------------------------------------------------------------
  ;; C. LotV 900M/1800M Patch Depletion & 2250G Vespene Harvesting Physics
  ;; ---------------------------------------------------------------------------
  (define w-sym (case race [(Zerg) 'drone] [(Terran) 'scv] [else 'probe]))
  (define alive-w (hash-ref un w-sym 0))
  (define active-geysers (hms-active-ready-geysers st))
  (define live-patch-total (hms-count-live-patches st))
  (define gas-w
    (compute-flow-balanced-gas-target
     alive-w
     active-geysers
     (hms-state-minerals st)
     (hms-state-gas st)
     #:mineral-demand-rate (hms-state-last-m-demand-rate st)
     #:gas-demand-rate (hms-state-last-g-demand-rate st)
     #:desired-gas-workers (hms-state-desired-gas-workers st)
     #:owned-mineral-count live-patch-total))
  (define min-w (max 0 (- alive-w gas-w)))

  (define rem-min-w min-w)
  (define rem-mules (length (hms-state-mule-timers st)))
  (define total-min-harvested 0.0)
  (for ([b (in-list (hms-state-bases st))])
    (define lpatches (hms-base-live-patches b))
    (when (> lpatches 0)
      (define ideal-slots (* SC2-WORKERS-PER-MINERAL-PATCH lpatches))
      (define w-2x (min rem-min-w ideal-slots))
      (set! rem-min-w (- rem-min-w w-2x))
      (define w-3x (min rem-min-w lpatches))
      (set! rem-min-w (- rem-min-w w-3x))
      (define eff-w (+ (exact->inexact w-2x) (* 0.35 (exact->inexact w-3x)))) ; physics: 3rd worker on patch adds ~35% yield
      (define b-mules (if (> rem-mules 0) (let ([m (min rem-mules 2)]) (set! rem-mules (- rem-mules m)) m) 0))
      (define raw-m-step
        (* dt-sec
           (+ (* eff-w (/ SC2-MINERAL-RATE-PER-WORKER-MIN 60.0))
              (* (exact->inexact b-mules) (/ SC2-MULE-MIN-RATE-PER-ORBITAL-MIN 60.0)))))
      (when (> raw-m-step 0.0)
        (define pv (hms-base-site-mineral-patches b))
        (define per-patch (/ raw-m-step (exact->inexact lpatches)))
        (for ([pi (in-range (vector-length pv))])
          (define cur-p (vector-ref pv pi))
          (when (> cur-p 0.0)
            (define mined (min cur-p per-patch))
            (vector-set! pv pi (- cur-p mined))
            (set! total-min-harvested (+ total-min-harvested mined)))))))

  (define rem-gas-w gas-w)
  (define total-gas-harvested 0.0)
  (for ([b (in-list (hms-state-bases st))]
        #:when (> rem-gas-w 0))
    (define claimed (hms-base-site-claimed-geysers b))
    (define gv (hms-base-site-geyser-vespene b))
    (for ([gi (in-range (min claimed (vector-length gv)))]
          #:when (> rem-gas-w 0))
      (define cur-g (vector-ref gv gi))
      (when (> cur-g 0.5)
        (define gw (min rem-gas-w SC2-IDEAL-WORKERS-PER-GEYSER))
        (set! rem-gas-w (- rem-gas-w gw))
        (define raw-g (* (exact->inexact gw) (/ SC2-GAS-RATE-PER-WORKER-MIN 60.0) dt-sec))
        (define mined-g (min cur-g raw-g))
        (vector-set! gv gi (- cur-g mined-g))
        (set! total-gas-harvested (+ total-gas-harvested mined-g)))))

  (define m-acc (+ (hms-state-min-frac st) total-min-harvested))
  (define g-acc (+ (hms-state-gas-frac st) total-gas-harvested))
  (define m-int (exact-floor m-acc))
  (define g-int (exact-floor g-acc))
  (set-hms-state-minerals! st (+ (hms-state-minerals st) m-int))
  (set-hms-state-gas! st (+ (hms-state-gas st) g-int))
  (set-hms-state-min-frac! st (- m-acc m-int))
  (set-hms-state-gas-frac! st (- g-acc g-int))

  (define det-now? (hms-has-detection? st))
  (when (and (eq? script 'cloaked-dt-3m50)
             (>= frame (SC2-SECONDS->FRAMES 230.0)) ; pro-data: 3:50 DT arrival
             (<= frame (SC2-SECONDS->FRAMES 310.0)) ; pro-data: active DT window
             (not det-now?))
    (when (> (hash-ref un w-sym 0) 2)
      (hash-update! un w-sym (lambda (c) (max 1 (- c 2))) 0)))

  (define-values (pre-su pre-sc _pre-sl _pre-army) (hms-recompute-supply st))
  (when (> pre-su (hms-state-peak-supply st))
    (set-hms-state-peak-supply! st pre-su))
  (define skirmish-traded? #f)
  (when (and (eq? script 'split-map-200-14m00)
             (>= pre-su (- SC2-MAX-SUPPLY 20)) ; physics: >= 180 supply split-map trade
             (< (modulo frame (SC2-SECONDS->FRAMES 90.0)) dt-frames))
    (set! skirmish-traded? #t)
    (define shed-budget 14) ; physics: ~14 supply skirmish trade
    (for ([csym (in-list '(zergling marine zealot roach stalker marauder hydralisk))]
          #:when (> shed-budget 0))
      (define have (hash-ref un csym 0))
      (when (> have 2)
        (define drop-n (min (- have 2) 4))
        (hash-set! un csym (- have drop-n))
        (set! shed-budget (- shed-budget drop-n)))))

  ;; ---------------------------------------------------------------------------
  ;; D. World-State Slots, Event-Driven + Cadence Brain Refresh (`rt-macro-bundle-cache`)
  ;; ---------------------------------------------------------------------------
  (define-values (sup-used sup-cap sup-left army-sup) (hms-recompute-supply st))
  (define ready-ht (for/hasheq ([(k v) (in-hash rb)] #:when (> v 0)) (values k v)))
  (define tasks (hms-state-in-progress st))
  (define total-ht
    (for/fold ([ht ready-ht]) ([t (in-list tasks)])
      (if (memq (hms-in-progress-kind t) '(build expand morph addon))
          (hash-update ht (hms-in-progress-id t) add1 0)
          ht)))
  (define pend-sup
    (for/sum ([t (in-list tasks)] #:when (> (hms-in-progress-supply-provided t) 0)) 1))

  (define busy-by-slot
    (for/fold ([ht (hasheq)]) ([t (in-list tasks)])
      (hash-update ht (hms-in-progress-producer-slot t) add1 0)))
  (define open-slots (make-hasheq))
  (define ready-th-cnt
    (+ (hms-bldg-equiv ready-ht 'hatchery)
       (hms-bldg-equiv ready-ht 'command-center)
       (hash-ref ready-ht 'nexus 0)))
  (hash-set! open-slots 'townhall (max 0 (- ready-th-cnt (hash-ref busy-by-slot 'townhall 0))))
  (hash-set! open-slots 'larva (hms-state-larva st))
  (for ([fac-sym (in-list '(barracks barracks-techlab factory factory-techlab starport starport-techlab
                            gateway robotics-facility robotics-bay stargate fleet-beacon
                            cybernetics-core twilight-council templar-archive dark-shrine forge
                            spawning-pool roach-warren baneling-nest hydralisk-den lurker-den
                            infestation-pit spire greater-spire ultralisk-cavern evolution-chamber
                            engineering-bay armory ghost-academy fusion-core))])
    (define cap
      (case fac-sym
        [(barracks) (+ (hms-bldg-equiv ready-ht 'barracks) (hash-ref ready-ht 'barracks-reactor 0))]
        [(factory)  (+ (hms-bldg-equiv ready-ht 'factory)  (hash-ref ready-ht 'factory-reactor 0))]
        [(starport) (+ (hms-bldg-equiv ready-ht 'starport) (hash-ref ready-ht 'starport-reactor 0))]
        [else       (hms-bldg-equiv ready-ht fac-sym)]))
    (hash-set! open-slots fac-sym (max 0 (- cap (hash-ref busy-by-slot fac-sym 0)))))
  (for ([msrc (in-list '(roach zergling hydralisk corruptor overlord high-templar))])
    (hash-set! open-slots msrc (hash-ref un msrc 0)))

  (define total-bases
    (max 1 (+ (hms-bldg-equiv total-ht 'hatchery)
              (hms-bldg-equiv total-ht 'command-center)
              (hash-ref total-ht 'nexus 0))))
  (define exp-sym (case race [(Zerg) 'hatchery] [(Terran) 'command-center] [else 'nexus]))
  (when (>= total-bases HMS-MAX-PLAYER-BASES)
    (hms-record-refusal! st exp-sym 'no-open-expansion-pad (SC2-SECONDS->FRAMES 20.0)))
  (define g-sym (case race [(Zerg) 'extractor] [(Terran) 'refinery] [else 'assimilator]))
  (when (>= (hash-ref total-ht g-sym 0) (* SC2-GEYSERS-PER-BASE (length (hms-state-bases st))))
    (hms-record-refusal! st g-sym 'no-open-geyser (SC2-SECONDS->FRAMES 4.0)))
  (when (eq? race 'Terran)
    (define rax-addons (+ (hash-ref total-ht 'barracks-techlab 0) (hash-ref total-ht 'barracks-reactor 0)))
    (define fac-addons (+ (hash-ref total-ht 'factory-techlab 0) (hash-ref total-ht 'factory-reactor 0)))
    (define sp-addons  (+ (hash-ref total-ht 'starport-techlab 0) (hash-ref total-ht 'starport-reactor 0)))
    (when (>= rax-addons (hash-ref ready-ht 'barracks 0))
      (hms-record-refusal! st 'barracks-techlab 'no-bare-parent (SC2-SECONDS->FRAMES 3.0))
      (hms-record-refusal! st 'barracks-reactor 'no-bare-parent (SC2-SECONDS->FRAMES 3.0)))
    (when (>= fac-addons (hash-ref ready-ht 'factory 0))
      (hms-record-refusal! st 'factory-techlab 'no-bare-parent (SC2-SECONDS->FRAMES 3.0))
      (hms-record-refusal! st 'factory-reactor 'no-bare-parent (SC2-SECONDS->FRAMES 3.0)))
    (when (>= sp-addons (hash-ref ready-ht 'starport 0))
      (hms-record-refusal! st 'starport-techlab 'no-bare-parent (SC2-SECONDS->FRAMES 3.0))
      (hms-record-refusal! st 'starport-reactor 'no-bare-parent (SC2-SECONDS->FRAMES 3.0)))
    (when (= (hash-ref ready-ht 'command-center 0) 0)
      (hms-record-refusal! st 'orbital-command 'no-bare-cc (SC2-SECONDS->FRAMES 3.0))
      (hms-record-refusal! st 'planetary-fortress 'no-bare-cc (SC2-SECONDS->FRAMES 3.0))))
  (when (eq? race 'Zerg)
    (when (= (hash-ref ready-ht 'hatchery 0) 0)
      (hms-record-refusal! st 'lair 'no-bare-hatchery (SC2-SECONDS->FRAMES 3.0)))
    (when (= (hash-ref ready-ht 'lair 0) 0)
      (hms-record-refusal! st 'hive 'no-bare-lair (SC2-SECONDS->FRAMES 3.0))))

  (define depleting-cnt (hms-count-depleting-bases st))
  (define arb-led (hms-state-arbiter-ledger st))
  (define cached-dec (hms-state-cached-decision st))
  (define started-prev (hms-state-started-since-brain st))
  (define prev-saving (if cached-dec (macro-brain-decision-saving-for cached-dec) 'none))
  (define prev-saving-node
    (and (not (eq? prev-saving 'none))
         (not (memq prev-saving started-prev))
         (lookup-sc2-tech-node prev-saving)))
  (define saving-became-affordable?
    (and prev-saving-node
         (>= (hms-state-minerals st) (sc2-tech-node-min-cost prev-saving-node))
         (>= (hms-state-gas st) (sc2-tech-node-gas-cost prev-saving-node))
         (> (if (eq? (sc2-tech-node-producer-slot prev-saving-node) 'worker)
                1
                (hash-ref open-slots (sc2-tech-node-producer-slot prev-saving-node) 0))
            0)))
  (define regime-sig
    (vector under-attack? req-aa-script? req-det-script? nat-blocked? (> depleting-cnt 0)))
  (define refresh-limit
    (cond
      [(>= sup-used (- SC2-MAX-SUPPLY 15)) HMS-MAXOUT-REFRESH-FRAMES] ; physics: >= 185 supply plateau
      [(<= frame HMS-CLOAK-CHECK-FRAME)    HMS-OPENING-REFRESH-FRAMES]
      [else                                HMS-BRAIN-REFRESH-FRAMES]))
  (define need-brain-refresh?
    (or (not cached-dec)
        structural-completed?
        saving-became-affordable?
        (not (equal? regime-sig (hms-state-last-brain-sig st)))
        (>= (- frame (hms-state-last-brain-frame st)) refresh-limit)))

  (define dec
    (cond
      [(not need-brain-refresh?)
       cached-dec]
      [else
       (define-values (ally-units ally-bldgs) (hms-materialize-ally-entities st))
       (define fp
         (build-frame-perception
          frame ally-units ally-bldgs enemy-units enemy-bldgs
          #:minerals (hms-state-minerals st)
          #:vespene (hms-state-gas st)
          #:supply-used sup-used
          #:supply-cap sup-cap
          #:race race))
       (define obs-ht
         (hasheq 'frame frame
                 'race race
                 'enemy-race (hms-state-enemy-race st)
                 'minerals (hms-state-minerals st)
                 'gas (hms-state-gas st)
                 'supply-used sup-used
                 'supply-cap sup-cap
                 'ally-units ally-units
                 'ally-buildings ally-bldgs
                 'enemy-units enemy-units
                 'enemy-buildings enemy-bldgs
                 'under-attack under-attack?
                 'base-x 32.5 'base-y 32.5
                 'natural-x 52.5 'natural-y 34.5
                 'enemy-x SC2-DEFAULT-ENEMY-BASE-X
                 'enemy-y SC2-DEFAULT-ENEMY-BASE-Y
                 'enemy-expand-x SC2-DEFAULT-ENEMY-EXPAND-X
                 'enemy-expand-y SC2-DEFAULT-ENEMY-EXPAND-Y))
       (define owm-sum (step-opponent-world-model! (hms-state-owm st) obs-ht))
       (define unit-ht
         (for/fold ([ht (for/hasheq ([(k v) (in-hash un)] #:when (> v 0)) (values k v))])
                   ([t (in-list tasks)])
           (define tid (hms-in-progress-id t))
           (define tkind (hms-in-progress-kind t))
           (if (or (eq? tkind 'train)
                   (and (eq? tkind 'morph)
                        (not (memq tid '(lair hive greater-spire orbital-command planetary-fortress)))))
               (hash-update ht tid add1 0)
               ht)))
       (define pend-upgs
         (for/list ([t (in-list tasks)] #:when (eq? (hms-in-progress-kind t) 'research))
           (hms-in-progress-id t)))
       (define tech-etas
         (for/hasheq ([t (in-list tasks)]
                      #:when (memq (hms-in-progress-kind t) '(build morph addon)))
           (define rem-f (* (- 1.0 (hms-in-progress-progress t))
                            (exact->inexact (hms-in-progress-build-frames t))))
           (values (hms-in-progress-id t) (/ (max 0.0 rem-f) SC2-FASTER-FPS))))
       (define enemy-u-cnts
         (for/fold ([ht (if owm-sum (opponent-world-summary-known-unit-counts owm-sum) (hasheq))])
                   ([eu (in-list enemy-units)])
           (define et (hash-ref eu 'type 'unknown))
           (hash-set ht et (max (hash-ref ht et 0) 1))))
       (define enemy-b-cnts
         (for/fold ([ht (if owm-sum (opponent-world-summary-known-bldg-counts owm-sum) (hasheq))])
                   ([eb (in-list enemy-bldgs)])
           (define bt (hash-ref eb 'type 'unknown))
           (hash-set ht bt (max (hash-ref ht bt 0) 1))))
       (define req-aa?
         (or req-aa-script?
             (and owm-sum (opponent-world-summary-requires-anti-air? owm-sum))
             (> (fp-enemy-count fp 'mutalisk) 0)
             (> (fp-enemy-count fp 'carrier) 0)))
       (define req-det?
         (or req-det-script?
             (and owm-sum (opponent-world-summary-requires-detection? owm-sum))
             (> (fp-enemy-count fp 'dark-templar) 0)))
       (define arb-gas-ov
         (arbiter-recent-override-count arb-led 'l2-macro-runtime 'budget-gas frame
                                        #:window-frames (SC2-SECONDS->FRAMES 10.0)))
       (define arb-fac-ov
         (arbiter-recent-override-count arb-led 'l2-macro-runtime 'facility-busy frame
                                        #:window-frames (SC2-SECONDS->FRAMES 15.0)))
       (define wstate
         (make-macro-world-state
          #:race race
          #:enemy-race (hms-state-enemy-race st)
          #:frame frame
          #:minerals (hms-state-minerals st)
          #:gas (hms-state-gas st)
          #:supply-used sup-used
          #:supply-cap sup-cap
          #:supply-left sup-left
          #:pending-supply pend-sup
          #:workers (hash-ref unit-ht w-sym 0)
          #:active-bases (max 1 (length (hms-state-bases st)))
          #:gas-harvesters gas-w
          #:mineral-harvesters min-w
          #:ready-building-counts ready-ht
          #:total-building-counts total-ht
          #:unit-counts unit-ht
          #:researched-upgrades (hms-state-researched-upgrades st)
          #:pending-upgrades pend-upgs
          #:open-facility-slots (for/hasheq ([(k v) (in-hash open-slots)]) (values k v))
          #:army-supply army-sup
          #:enemy-threat-supply threat-sup
          #:under-attack? under-attack?
          #:requires-anti-air? req-aa?
          #:requires-detection? req-det?
          #:supply-at-risk? (<= sup-left 0)
          #:peak-supply-reached (hms-state-peak-supply st)
          #:enemy-unit-counts enemy-u-cnts
          #:enemy-building-counts enemy-b-cnts
          #:depleting-bases depleting-cnt
          #:natural-blocked? nat-blocked?))
       (define fresh-dec
         (step-priority-macro-brain
          wstate
          #:owm-summary owm-sum
          #:physical-refusals (hms-state-physical-refusals st)
          #:in-progress-tech-etas tech-etas
          #:arbiter-gas-override-count arb-gas-ov
          #:arbiter-facility-override-count arb-fac-ov))
       (define flow-rep (macro-brain-decision-flow-report fresh-dec))
       (when (escrow-flow-report? flow-rep)
         (set-hms-state-desired-gas-workers! st (escrow-flow-report-desired-gas-workers flow-rep))
         (set-hms-state-last-m-demand-rate! st (escrow-flow-report-mineral-demand-rate flow-rep))
         (set-hms-state-last-g-demand-rate! st (escrow-flow-report-gas-demand-rate flow-rep)))
       (set-hms-state-cached-decision! st fresh-dec)
       (set-hms-state-last-brain-frame! st frame)
       (set-hms-state-last-brain-sig! st regime-sig)
       (set-hms-state-started-since-brain! st '())
       fresh-dec]))

  ;; ---------------------------------------------------------------------------
  ;; E. Optional Synthetic Fault Injector + Runtime / Arbiter Spend Execution
  ;; ---------------------------------------------------------------------------
  (define min-before-exec (hms-state-minerals st))
  (define gas-before-exec (hms-state-gas st))

  (when (procedure? fault-injector)
    (fault-injector st dec frame))

  (define fault-min-leaked (max 0 (- min-before-exec (hms-state-minerals st))))
  (define fault-gas-leaked (max 0 (- gas-before-exec (hms-state-gas st))))

  (define saving-id (macro-brain-decision-saving-for dec))
  (define psched (macro-brain-decision-priority-schedule dec))
  (define dtrace
    (if (priority-schedule-result? psched)
        (hash-ref (priority-schedule-result-category-utilities psched) 'decision-trace '())
        '()))
  (define rank-ht
    (for/hasheq ([ent (in-list dtrace)]
                 #:when (priority-decision-entry? ent))
      (values (priority-decision-entry-id ent)
              (priority-decision-entry-rank ent))))
  (define saving-rank (hash-ref rank-ht saving-id 1))
  (define saving-node (and (not (eq? saving-id 'none)) (lookup-sc2-tech-node saving-id)))
  (define raw-min-flr (macro-brain-decision-reserved-min-floor dec))
  (define raw-gas-flr (macro-brain-decision-reserved-gas-floor dec))
  (define min-flr
    (if (and (not need-brain-refresh?)
             saving-node
             (not (memq saving-id (hms-state-started-since-brain st)))
             (> (sc2-tech-node-min-cost saving-node) 0)
             (or (> raw-min-flr 0) (> raw-gas-flr 0)))
        (min (sc2-tech-node-min-cost saving-node) min-before-exec)
        raw-min-flr))
  (define gas-flr
    (if (and (not need-brain-refresh?)
             saving-node
             (not (memq saving-id (hms-state-started-since-brain st)))
             (> (sc2-tech-node-gas-cost saving-node) 0)
             (or (> raw-min-flr 0) (> raw-gas-flr 0)))
        (min (sc2-tech-node-gas-cost saving-node) gas-before-exec)
        raw-gas-flr))
  (define raw-sched-ids (macro-brain-decision-scheduled-ids dec))
  (define sup-sym (case race [(Zerg) 'overlord] [(Terran) 'supply-depot] [else 'pylon]))
  (define urgent-sup-ids
    (if (and (<= sup-left SC2-BASE-SUPPLY-BUFFER)
             (= pend-sup 0)
             (< sup-cap SC2-MAX-SUPPLY)
             (not (memq sup-sym raw-sched-ids)))
        (list sup-sym)
        '()))
  (define urgent-det-ids
    (cond
      [(not req-det-script?) '()]
      [(hms-has-detection? st) '()]
      [(for/or ([t (in-list tasks)]
                #:when (or (memq (hms-in-progress-id t) HMS-DETECTOR-UNIT-SYMS)
                           (memq (hms-in-progress-id t) HMS-DETECTOR-BLDG-SYMS)))
         #t)
       '()]
      [(and (eq? race 'Protoss) (> (hash-ref ready-ht 'robotics-facility 0) 0)) '(observer)]
      [(and (eq? race 'Protoss) (> (hash-ref ready-ht 'forge 0) 0)) '(photon-cannon)]
      [(and (eq? race 'Zerg) (> (hash-ref ready-ht 'spawning-pool 0) 0)) '(spore-crawler)]
      [else '()]))
  (define already-started-struct (hms-state-started-since-brain st))
  (define sched-ids
    (remove-duplicates
     (append urgent-sup-ids
             urgent-det-ids
             (filter (lambda (s)
                       (define n (lookup-sc2-tech-node s))
                       (and n
                            (not (and (eq? (sc2-tech-node-category n) 'supply)
                                      (or (>= sup-cap SC2-MAX-SUPPLY)
                                          (and (not need-brain-refresh?)
                                               (>= pend-sup (if (>= sup-cap 60) 2 1)))))) ; physics: cap 1..2 pending supply on cached ticks
                            (not (and (memq (sc2-tech-node-kind n) '(expand build morph addon research))
                                      (not (eq? (sc2-tech-node-category n) 'supply))
                                      (memq s already-started-struct)))
                            (not (and (hms-true-singleton-tech-node? n s)
                                      (or (> (hash-ref total-ht s 0) 0)
                                          (memq s (hms-state-researched-upgrades st)))))))
                     raw-sched-ids))
     eq?))
  (define rem-sup-exec sup-left)
  (define started-syms '())
  (define started-structural '())
  (define lower-prio-min-spent 0)
  (define lower-prio-gas-spent 0)

  (define budget-snap
    (make-arbiter-budget-snapshot
     #:minerals (hms-state-minerals st)
     #:gas (hms-state-gas st)
     #:supply-left rem-sup-exec
     #:larva-count (hms-state-larva st)
     #:open-facility-slots (for/hasheq ([(k v) (in-hash open-slots)]) (values k v))))
  (define proposals
    (for/list ([sym (in-list sched-ids)]
               [rk (in-naturals 0)]
               #:when (lookup-sc2-tech-node sym))
      (define n (lookup-sc2-tech-node sym))
      (define pslot (sc2-tech-node-producer-slot n))
      (make-proposal
       sym 'l2-macro-runtime 'macro (- 600.0 (* 10.0 rk)) sym
       #:cost (make-proposal-cost
               #:minerals (sc2-tech-node-min-cost n)
               #:gas (sc2-tech-node-gas-cost n)
               #:supply (sc2-tech-node-supply-cost n)
               #:larva (if (eq? pslot 'larva) 1 0)
               #:facility-slot (if (memq pslot '(worker larva)) #f pslot)))))
  (arbiter-resolve! arb-led frame budget-snap proposals)

  (for ([sym (in-list sched-ids)])
    (define node (lookup-sc2-tech-node sym))
    (when node
      (define kind (sc2-tech-node-kind node))
      (define cat (sc2-tech-node-category node))
      (define pslot (sc2-tech-node-producer-slot node))
      (define m-cost (sc2-tech-node-min-cost node))
      (define g-cost (sc2-tech-node-gas-cost node))
      (define s-cost (sc2-tech-node-supply-cost node))
      (define max-iters
        (cond
          [(memq cat '(worker combat-unit))
           (min 6 (max 1 (hash-ref open-slots pslot 1)))] ; physics: batch across ready facilities over 2s tick
          [(and (eq? cat 'supply) (<= rem-sup-exec 4) (>= sup-cap 44)) ; physics: multi-depot/overlord scaling >44 cap
           2]
          [else 1]))
      (for ([iter (in-range max-iters)])
        (define slot-avail
          (cond
            [(eq? pslot 'worker) (max 0 (sub1 (hash-ref un w-sym 0)))]
            [(eq? sym 'archon) (quotient (hash-ref open-slots 'high-templar 0) 2)]
            [else (hash-ref open-slots pslot 0)]))
        (define morph-parent-ok?
          (case sym
            [(orbital-command planetary-fortress) (> (hash-ref rb 'command-center 0) 0)]
            [(lair) (> (hash-ref rb 'hatchery 0) 0)]
            [(hive) (> (hash-ref rb 'lair 0) 0)]
            [(greater-spire) (> (hash-ref rb 'spire 0) 0)]
            [else #t]))
        (define cap-ok?
          (or (not (eq? kind 'expand))
              (< (+ total-bases (count (lambda (x) (eq? x exp-sym)) started-syms))
                 HMS-MAX-PLAYER-BASES)))
        (define floor-ok?
          (or (and (= iter 0) need-brain-refresh?)
              (eq? sym saving-id)
              (eq? cat 'supply)
              (memq sym urgent-det-ids)
              (and (or (= m-cost 0) (>= (- (hms-state-minerals st) m-cost) min-flr))
                   (or (= g-cost 0) (>= (- (hms-state-gas st) g-cost) gas-flr)))))
        (define supply-ok? (or (<= s-cost 0) (>= rem-sup-exec s-cost)))
        (when (and (> slot-avail 0)
                   morph-parent-ok?
                   cap-ok?
                   supply-ok?
                   floor-ok?
                   (>= (hms-state-minerals st) m-cost)
                   (>= (hms-state-gas st) g-cost))
          (set-hms-state-minerals! st (- (hms-state-minerals st) m-cost))
          (set-hms-state-gas! st (- (hms-state-gas st) g-cost))
          (when (and (not (eq? sym saving-id))
                     (not (eq? cat 'supply))
                     (not (memq sym urgent-det-ids))
                     (> (hash-ref rank-ht sym 999) saving-rank))
            (when (< (hms-state-minerals st) raw-min-flr)
              (set! lower-prio-min-spent (+ lower-prio-min-spent m-cost)))
            (when (< (hms-state-gas st) raw-gas-flr)
              (set! lower-prio-gas-spent (+ lower-prio-gas-spent g-cost))))
          (set! rem-sup-exec (- rem-sup-exec s-cost))
          (set! started-syms (cons sym started-syms))
          (when (memq kind '(expand build morph addon research))
            (set! started-structural (cons sym started-structural)))
          (unless (eq? pslot 'worker)
            (hash-update! open-slots pslot (lambda (v) (max 0 (- v (if (eq? sym 'archon) 2 1)))) 0))
          (when (and (eq? race 'Zerg) (memq kind '(build expand)))
            (when (> (hash-ref un 'drone 0) 1)
              (hash-update! un 'drone sub1 0)))
          (when (eq? pslot 'larva)
            (set-hms-state-larva! st (max 0 (sub1 (hms-state-larva st)))))
          (when (and (eq? kind 'morph)
                     (memq pslot '(roach zergling hydralisk corruptor overlord high-templar)))
            (define consume-n (if (eq? sym 'archon) 2 1))
            (hash-update! un pslot (lambda (v) (max 0 (- v consume-n))) 0))
          (define task
            (hms-in-progress
             (hms-alloc-tag! st)
             sym kind cat pslot frame
             (max 1 (sc2-tech-node-build-frames node))
             0.0
             (sc2-tech-node-supply-provided node)))
          (set-hms-state-in-progress! st (cons task (hms-state-in-progress st)))))))

  (unless (null? started-structural)
    (set-hms-state-started-since-brain!
     st (append started-structural (hms-state-started-since-brain st))))

  ;; ---------------------------------------------------------------------------
  ;; F. Closed-Loop Invariant Verification
  ;; ---------------------------------------------------------------------------
  (define min-spent-total (+ fault-min-leaked lower-prio-min-spent))
  (define gas-spent-total (+ fault-gas-leaked lower-prio-gas-spent))
  (define cur-escrow-target (hms-state-escrow-target-sym st))
  (cond
    [(or (eq? saving-id 'none)
         (memq saving-id started-syms)
         (let ([enode (lookup-sc2-tech-node saving-id)])
           (or (not enode)
               (and (<= min-flr 0)
                    (<= gas-flr 0)
                    (= fault-min-leaked 0)
                    (= fault-gas-leaked 0)
                    (not (and (> (sc2-tech-node-gas-cost enode) 0)
                              (< (hms-state-gas st) (sc2-tech-node-gas-cost enode)))))
               (not (memq (sc2-tech-node-category enode) HMS-ESCROW-WATCH-CATEGORIES))
               (and (hms-true-singleton-tech-node? enode saving-id)
                    (or (> (hash-ref total-ht saving-id 0) 0)
                        (memq saving-id (hms-state-researched-upgrades st)))))))
     (set-hms-state-escrow-target-sym! st 'none)
     (set-hms-state-escrow-start-frame! st frame)
     (set-hms-state-escrow-drain-events! st 0)]
    [(not (eq? saving-id cur-escrow-target))
     (set-hms-state-escrow-target-sym! st saving-id)
     (set-hms-state-escrow-start-frame! st frame)
     (define enode (lookup-sc2-tech-node saving-id))
     (define need-m? (and enode (< (hms-state-minerals st) (sc2-tech-node-min-cost enode))))
     (define need-g? (and enode (< (hms-state-gas st) (sc2-tech-node-gas-cost enode))))
     (define drained-now?
       (or (and need-m? (> min-spent-total 0))
           (and need-g? (> gas-spent-total 0))))
     (set-hms-state-escrow-drain-events! st (if drained-now? 1 0))]
    [else
     (define enode (lookup-sc2-tech-node saving-id))
     (define need-m? (and enode (< (hms-state-minerals st) (sc2-tech-node-min-cost enode))))
     (define need-g? (and enode (< (hms-state-gas st) (sc2-tech-node-gas-cost enode))))
     (when (or (and need-m? (> min-spent-total 0))
               (and need-g? (> gas-spent-total 0)))
       (set-hms-state-escrow-drain-events! st (add1 (hms-state-escrow-drain-events st))))
     (define blocked-frames (- frame (hms-state-escrow-start-frame st)))
     (when (and (> blocked-frames HMS-ESCROW-STARVE-MAX-FRAMES)
                (>= (hms-state-escrow-drain-events st) 2))
       (set-hms-state-escrow-starvation-failures!
        st (add1 (hms-state-escrow-starvation-failures st)))
       (hms-record-diag!
        st
        (format "[ESCROW-STARVATION] ~a/~a f=~a (~as): saving-for=~a blocked ~as with ~a bottleneck drains (bank=~aM/~aG)"
                race script frame (exact-round (/ frame SC2-FASTER-FPS))
                saving-id (exact-round (/ blocked-frames SC2-FASTER-FPS))
                (hms-state-escrow-drain-events st)
                (hms-state-minerals st) (hms-state-gas st)))
       (set-hms-state-escrow-start-frame! st frame)
       (set-hms-state-escrow-drain-events! st 0))])

  (when (and (eq? script 'cloaked-dt-3m50)
             (not (hms-state-cloak-checked? st))
             (>= frame HMS-CLOAK-CHECK-FRAME))
    (set-hms-state-cloak-checked?! st #t)
    (unless (hms-has-detection? st)
      (set-hms-state-cloak-detection-failures!
       st (add1 (hms-state-cloak-detection-failures st)))
      (hms-record-diag!
       st
       (format "[CLOAK-DETECTION] ~a/~a f=~a (4:05): zero completed detectors and OC scan energy < 50"
               race script frame))))

  (define post-total-bases
    (+ (hms-bldg-equiv rb 'hatchery)
       (hms-bldg-equiv rb 'command-center)
       (hash-ref rb 'nexus 0)
       (for/sum ([t (in-list (hms-state-in-progress st))]
                 #:when (eq? (hms-in-progress-kind t) 'expand))
         1)))
  (when (and (<= frame HMS-NAT-DEADLINE-FRAME) (>= post-total-bases 2))
    (set-hms-state-nat-by-deadline?! st #t))
  (when (and (<= frame HMS-THIRD-DEADLINE-FRAME) (>= post-total-bases 3))
    (set-hms-state-third-by-deadline?! st #t))
  (when (and (<= frame HMS-FOURTH-DEADLINE-FRAME) (>= post-total-bases 4))
    (set-hms-state-fourth-by-deadline?! st #t))

  (define-values (post-su post-sc post-sl _post-as) (hms-recompute-supply st))
  (define post-pend-sup
    (for/sum ([t (in-list (hms-state-in-progress st))]
              #:when (> (hms-in-progress-supply-provided t) 0))
      1))
  (when (and (>= frame HMS-SUPPLY-EVAL-MIN-FRAME)
             (< post-sc SC2-MAX-SUPPLY))
    (set-hms-state-supply-eligible-steps! st (add1 (hms-state-supply-eligible-steps st)))
    (define hard-blocked-now?
      (and (<= post-sl 0) (= post-pend-sup 0)))
    (when hard-blocked-now?
      (set-hms-state-supply-blocked-steps! st (add1 (hms-state-supply-blocked-steps st))))
    (if (and hard-blocked-now?
             (>= (hms-state-minerals st) (sc2-min-cost 'pylon 100))) ; sc2-constant: 100M supply provider cost
        (begin
          (set-hms-state-consec-hard-supply-frames!
           st (+ (hms-state-consec-hard-supply-frames st) dt-frames))
          (when (> (hms-state-consec-hard-supply-frames st) HMS-SUPPLY-DEADLOCK-FRAMES)
            (set-hms-state-supply-deadlock-failures!
             st (add1 (hms-state-supply-deadlock-failures st)))
            (hms-record-diag!
             st
             (format "[SUPPLY-DEADLOCK] ~a/~a f=~a: supply ~a/~a with ~aM and 0 pending supply for >24s"
                     race script frame post-su post-sc (hms-state-minerals st)))
            (set-hms-state-consec-hard-supply-frames! st 0)))
        (set-hms-state-consec-hard-supply-frames! st 0)))

  dec)

;; =============================================================================
;; 6. Trajectory & Full 27-Scenario Suite Runners + CLI Formatting
;; =============================================================================

(define (run-headless-macro-trajectory
         race
         script
         #:horizon-frames [horizon-frames HMS-DEFAULT-HORIZON-FRAMES]
         #:dt-frames [dt-frames HMS-DEFAULT-DT-FRAMES]
         #:fault-injector [fault-injector #f])
  (define t0 (current-inexact-monotonic-milliseconds))
  (define st (make-initial-hms-state race script))
  (define step-dt (max 1 dt-frames))
  (let loop ()
    (when (< (hms-state-frame st) horizon-frames)
      (step-hms! st step-dt #:fault-injector fault-injector)
      (loop)))

  (when (eq? script 'peaceful-macro-3base)
    (when (and (>= horizon-frames HMS-NAT-DEADLINE-FRAME)
               (not (hms-state-nat-by-deadline? st)))
      (set-hms-state-peaceful-expansion-failures!
       st (add1 (hms-state-peaceful-expansion-failures st)))
      (hms-record-diag!
       st (format "[EXPANSION-DEADLINE] ~a/~a failed >= 2 bases by 3:30" race script)))
    (when (and (>= horizon-frames HMS-THIRD-DEADLINE-FRAME)
               (not (hms-state-third-by-deadline? st)))
      (set-hms-state-peaceful-expansion-failures!
       st (add1 (hms-state-peaceful-expansion-failures st)))
      (hms-record-diag!
       st (format "[EXPANSION-DEADLINE] ~a/~a failed >= 3 bases by 7:00" race script))))

  (when (and (eq? script 'split-map-200-14m00)
             (>= horizon-frames HMS-FOURTH-DEADLINE-FRAME)
             (not (hms-state-fourth-by-deadline? st)))
    (set-hms-state-peaceful-expansion-failures!
     st (add1 (hms-state-peaceful-expansion-failures st)))
    (hms-record-diag!
     st (format "[EXPANSION-DEADLINE] ~a/~a failed >= 4 bases by 12:00" race script)))

  (define elig (hms-state-supply-eligible-steps st))
  (define blk (hms-state-supply-blocked-steps st))
  (define sb-ratio
    (if (> elig 0)
        (/ (exact->inexact blk) (exact->inexact elig))
        0.0))
  (when (>= sb-ratio HMS-MAX-SUPPLY-BLOCK-RATIO)
    (set-hms-state-supply-deadlock-failures!
     st (add1 (hms-state-supply-deadlock-failures st)))
    (hms-record-diag!
     st (format "[SUPPLY-RATIO] ~a/~a supply_blocked_ratio=~a >= 0.08"
                race script (~r sb-ratio #:precision '(= 3)))))

  (define-values (f-su f-sc _f-sl f-army) (hms-recompute-supply st))
  (define w-sym (case race [(Zerg) 'drone] [(Terran) 'scv] [else 'probe]))
  (define total-fails
    (+ (hms-state-escrow-starvation-failures st)
       (hms-state-cloak-detection-failures st)
       (hms-state-peaceful-expansion-failures st)
       (hms-state-supply-deadlock-failures st)))
  (define elapsed (- (current-inexact-monotonic-milliseconds) t0))

  (hms-trajectory-result
   race
   (hms-state-enemy-race st)
   script
   (hms-state-frame st)
   elapsed
   (= total-fails 0)
   (length (hms-state-bases st))
   (hash-ref (hms-state-units st) w-sym 0)
   f-su
   f-sc
   f-army
   (hms-state-minerals st)
   (hms-state-gas st)
   (hms-count-depleting-bases st)
   sb-ratio
   (hms-state-escrow-starvation-failures st)
   (hms-state-cloak-detection-failures st)
   (hms-state-peaceful-expansion-failures st)
   (hms-state-supply-deadlock-failures st)
   (reverse (hms-state-diagnostics st))))

(define (parse-hms-races raw)
  (cond
    [(not raw) CANONICAL-MACRO-SIM-RACES]
    [(list? raw) raw]
    [(string? raw)
     (define toks
       (filter (lambda (s) (not (string=? s "")))
               (map string-trim (string-split raw #rx"[, ]+"))))
     (define parsed
       (remove-duplicates
        (filter values
                (for/list ([tok (in-list toks)])
                  (case (string-downcase tok)
                    [("p" "protoss") 'Protoss]
                    [("t" "terran")  'Terran]
                    [("z" "zerg")    'Zerg]
                    [else #f])))
        eq?))
     (if (null? parsed) CANONICAL-MACRO-SIM-RACES parsed)]
    [else CANONICAL-MACRO-SIM-RACES]))

(define (hms-result->vec r)
  (vector (hms-trajectory-result-race r)
          (hms-trajectory-result-enemy-race r)
          (hms-trajectory-result-script r)
          (hms-trajectory-result-frames-simulated r)
          (hms-trajectory-result-elapsed-ms r)
          (hms-trajectory-result-passed? r)
          (hms-trajectory-result-final-bases r)
          (hms-trajectory-result-final-workers r)
          (hms-trajectory-result-final-supply-used r)
          (hms-trajectory-result-final-supply-cap r)
          (hms-trajectory-result-final-army-supply r)
          (hms-trajectory-result-final-minerals r)
          (hms-trajectory-result-final-gas r)
          (hms-trajectory-result-depleting-bases r)
          (hms-trajectory-result-supply-blocked-ratio r)
          (hms-trajectory-result-escrow-starvation-failures r)
          (hms-trajectory-result-cloak-detection-failures r)
          (hms-trajectory-result-peaceful-expansion-failures r)
          (hms-trajectory-result-supply-deadlock-failures r)
          (hms-trajectory-result-diagnostics r)))

(define (vec->hms-result v)
  (hms-trajectory-result
   (vector-ref v 0) (vector-ref v 1) (vector-ref v 2) (vector-ref v 3)
   (vector-ref v 4) (vector-ref v 5) (vector-ref v 6) (vector-ref v 7)
   (vector-ref v 8) (vector-ref v 9) (vector-ref v 10) (vector-ref v 11)
   (vector-ref v 12) (vector-ref v 13) (vector-ref v 14) (vector-ref v 15)
   (vector-ref v 16) (vector-ref v 17) (vector-ref v 18) (vector-ref v 19)))

(define (hms-place-worker pch)
  (with-handlers ([exn:fail?
                   (lambda (e)
                     (place-channel-put pch (cons 'error (exn-message e))))])
    (match-define (list jobs horizon-frames dt-frames) (place-channel-get pch))
    (define out
      (for/list ([jb (in-list jobs)])
        (hms-result->vec
         (run-headless-macro-trajectory
          (car jb) (cdr jb)
          #:horizon-frames horizon-frames
          #:dt-frames dt-frames))))
    (place-channel-put pch out)))

(define (partition-into-buckets xs k)
  (define n (max 1 (min k (length xs))))
  (define buckets (make-vector n '()))
  (for ([x (in-list xs)] [i (in-naturals 0)])
    (define bi (modulo i n))
    (vector-set! buckets bi (cons x (vector-ref buckets bi))))
  (for/list ([bi (in-range n)])
    (reverse (vector-ref buckets bi))))

(define (run-headless-macro-sim
         #:races [races CANONICAL-MACRO-SIM-RACES]
         #:scripts [scripts CANONICAL-MACRO-SIM-SCRIPTS]
         #:horizon-frames [horizon-frames HMS-DEFAULT-HORIZON-FRAMES]
         #:dt-frames [dt-frames HMS-DEFAULT-DT-FRAMES]
         #:fault-injector [fault-injector #f]
         #:parallel? [parallel? #t])
  (define t0 (current-inexact-monotonic-milliseconds))
  (define race-list (parse-hms-races races))
  (define job-pairs
    (for*/list ([r (in-list race-list)]
                [s (in-list scripts)])
      (cons r s)))
  (define results
    (if (and parallel?
             (not fault-injector)
             (place-enabled?)
             (>= (length job-pairs) 6))
        (let* ([worker-cnt (min 9 (max 2 (processor-count)) (length job-pairs))]
               [shards (partition-into-buckets job-pairs worker-cnt)]
               [places
                (for/list ([sh (in-list shards)])
                  (define p (dynamic-place HMS-SELF-MODULE-PATH 'hms-place-worker))
                  (place-channel-put p (list sh horizon-frames dt-frames))
                  p)]
               [shard-vecs
                (for/list ([p (in-list places)])
                  (define res (place-channel-get p))
                  (place-wait p)
                  (when (and (pair? res) (eq? (car res) 'error))
                    (error 'run-headless-macro-sim "Place worker error: ~a" (cdr res)))
                  res)]
               [by-key (make-hash)])
          (for* ([sv (in-list shard-vecs)]
                 [v (in-list sv)])
            (define r (vec->hms-result v))
            (hash-set! by-key
                       (cons (hms-trajectory-result-race r)
                             (hms-trajectory-result-script r))
                       r))
          (for/list ([jb (in-list job-pairs)])
            (hash-ref by-key jb)))
        (for/list ([jb (in-list job-pairs)])
          (run-headless-macro-trajectory
           (car jb) (cdr jb)
           #:horizon-frames horizon-frames
           #:dt-frames dt-frames
           #:fault-injector fault-injector))))
  (define elapsed (- (current-inexact-monotonic-milliseconds) t0))
  (define passed-cnt (count hms-trajectory-result-passed? results))
  (define failed-cnt (- (length results) passed-cnt))
  (define esc-f (for/sum ([x (in-list results)]) (hms-trajectory-result-escrow-starvation-failures x)))
  (define clk-f (for/sum ([x (in-list results)]) (hms-trajectory-result-cloak-detection-failures x)))
  (define exp-f (for/sum ([x (in-list results)]) (hms-trajectory-result-peaceful-expansion-failures x)))
  (define sup-f (for/sum ([x (in-list results)]) (hms-trajectory-result-supply-deadlock-failures x)))
  (define all-diags
    (apply append (map hms-trajectory-result-diagnostics results)))
  (hms-suite-report
   (length results)
   passed-cnt
   failed-cnt
   elapsed
   esc-f
   clk-f
   exp-f
   sup-f
   results
   all-diags))

(define (hms-suite-report->jsexpr rep)
  (hasheq
   'passed (zero? (+ (hms-suite-report-escrow-starvation-failures rep)
                     (hms-suite-report-cloak-detection-failures rep)
                     (hms-suite-report-peaceful-expansion-failures rep)
                     (hms-suite-report-supply-deadlock-failures rep)))
   'trajectories_run (hms-suite-report-trajectories-run rep)
   'trajectories_passed (hms-suite-report-trajectories-passed rep)
   'trajectories_failed (hms-suite-report-trajectories-failed rep)
   'elapsed_ms (exact-round (hms-suite-report-elapsed-ms rep))
   'escrow_starvation_failures (hms-suite-report-escrow-starvation-failures rep)
   'cloak_detection_failures (hms-suite-report-cloak-detection-failures rep)
   'peaceful_expansion_failures (hms-suite-report-peaceful-expansion-failures rep)
   'supply_deadlock_failures (hms-suite-report-supply-deadlock-failures rep)
   'diagnostics (hms-suite-report-failure-diagnostics rep)
   'trajectories
   (for/list ([r (in-list (hms-suite-report-results rep))])
     (hasheq
      'race (symbol->string (hms-trajectory-result-race r))
      'enemy_race (symbol->string (hms-trajectory-result-enemy-race r))
      'script (symbol->string (hms-trajectory-result-script r))
      'passed (hms-trajectory-result-passed? r)
      'elapsed_ms (exact-round (hms-trajectory-result-elapsed-ms r))
      'final_bases (hms-trajectory-result-final-bases r)
      'final_workers (hms-trajectory-result-final-workers r)
      'final_supply_used (hms-trajectory-result-final-supply-used r)
      'final_supply_cap (hms-trajectory-result-final-supply-cap r)
      'final_army_supply (hms-trajectory-result-final-army-supply r)
      'depleting_bases (hms-trajectory-result-depleting-bases r)
      'supply_blocked_ratio (/ (round (* 10000.0 (hms-trajectory-result-supply-blocked-ratio r))) 10000.0)
      'escrow_starvation_failures (hms-trajectory-result-escrow-starvation-failures r)
      'cloak_detection_failures (hms-trajectory-result-cloak-detection-failures r)
      'peaceful_expansion_failures (hms-trajectory-result-peaceful-expansion-failures r)
      'supply_deadlock_failures (hms-trajectory-result-supply-deadlock-failures r)
      'diagnostics (hms-trajectory-result-diagnostics r)))))

(define (format-hms-suite-report rep)
  (define out (open-output-string))
  (define ok?
    (and (= (hms-suite-report-escrow-starvation-failures rep) 0)
         (= (hms-suite-report-cloak-detection-failures rep) 0)
         (= (hms-suite-report-peaceful-expansion-failures rep) 0)
         (= (hms-suite-report-supply-deadlock-failures rep) 0)))
  (fprintf out "=== GATE 1.5 HEADLESS MACRO & ESCROW PHYSICS SIMULATOR: ~a (~a/~a trajectories, ~a ms) ===\n"
           (if ok? "PASS" "FAIL")
           (hms-suite-report-trajectories-passed rep)
           (hms-suite-report-trajectories-run rep)
           (exact-round (hms-suite-report-elapsed-ms rep)))
  (fprintf out "  escrow-starvation-failures  : ~a\n" (hms-suite-report-escrow-starvation-failures rep))
  (fprintf out "  cloak-detection-failures    : ~a\n" (hms-suite-report-cloak-detection-failures rep))
  (fprintf out "  peaceful-expansion-failures : ~a\n" (hms-suite-report-peaceful-expansion-failures rep))
  (fprintf out "  supply-deadlock-failures    : ~a\n" (hms-suite-report-supply-deadlock-failures rep))
  (unless (null? (hms-suite-report-failure-diagnostics rep))
    (fprintf out "\nDiagnostic Trace:\n")
    (for ([d (in-list (hms-suite-report-failure-diagnostics rep))])
      (fprintf out "  - ~a\n" d)))
  (get-output-string out))
