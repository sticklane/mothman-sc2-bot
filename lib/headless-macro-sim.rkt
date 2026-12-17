#lang racket/base

;; =============================================================================
;; `lib/headless-macro-sim.rkt`
;; Gate 1.5 Pillar 1: Deterministic 33-Trajectory Closed-Loop Headless Macro,
;; Escrow, Reactive-Branch & 9-Matchup Pro-Curve Physics Simulator.
;;
;; Steps the clean-sheet Layer-1/Layer-2 Mothman macro pipeline without `SC2_x64`:
;;   FramePerception -> OpponentWorldModel -> step-macro-engine! (builds/registry
;;   + lib/macro/engine + lib/plan/pro-curves) -> LotV Depletion & Build Physics.
;;
;; Zero legacy dependencies (`priority-macro-brain`, `econ-ledger`, `escrow-engine`,
;; `macro-game-plan`, and `lib/build-orders*` are completely retired here).
;;
;; Enforces all Section 6.2 hard zero-failure closed-loop invariants across
;; 33 trajectories (9 peaceful pro-curve matchups + 24 reactive pressure scripts):
;;   1. `supply_blocked_ratio < 0.020` peaceful / `< 0.040` crisis, `0` blocks `> 12.0s`.
;;   2. `escrow_starvation_failures == 0` (`0` items starved `> 45.0s`).
;;   3. `cloak_detection_failures == 0` (detector or `>= 50` OC scan energy by `4:05`).
;;   4. `< 2.0s` deterministic reactive branch switch on rush/proxy/block scripts.
;;   5. `pro_curve_failures == 0` across all 9 matchups (`ZvZ..PvP`, `2m..10m`).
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
         "sc2-tech-graph.rkt"
         "perception/frame-perception.rkt"
         "opponent-world-model.rkt"
         "plan/pro-curves.rkt"
         "plan/macro-ability-policy.rkt"
         "../builds/schema.rkt"
         "../builds/registry.rkt"
         "macro/macro-types.rkt"
         "macro/tech-dag.rkt"
         "macro/resource-ledger.rkt"
         "macro/engine.rkt")

(provide
 CANONICAL-MACRO-SIM-RACES
 CANONICAL-MACRO-SIM-SCRIPTS
 PEACEFUL-PRO-CURVE-SCRIPTS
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
;; 1. Canonical LotV Physics & Gate 1.5 Section 6.2 Constants
;; =============================================================================

(define CANONICAL-MACRO-SIM-RACES
  '(Protoss Terran Zerg))

(define PEACEFUL-PRO-CURVE-SCRIPTS
  '(peaceful-macro-3base
    peaceful-macro-mirror
    peaceful-macro-cross))

;; 3 Races x 11 Scripts = 33 trajectories:
;;   - 3 x 3 = 9 peaceful pro-curve matchups (ZvZ, ZvT, ZvP, TvZ, TvT, TvP, PvZ, PvT, PvP)
;;   - 3 x 8 = 24 reactive / adversarial pressure trajectories
(define CANONICAL-MACRO-SIM-SCRIPTS
  '(peaceful-macro-3base
    peaceful-macro-mirror
    peaceful-macro-cross
    cloaked-dt-3m50
    blocked-nat-2m10
    two-base-siege-tank-push-4m30
    early-ling-flood-2m15
    capital-air-skytoss-8m00
    passive-air-zvz
    split-map-200-14m00
    proxy-rax-bunker-2m00))

(define HMS-DEFAULT-HORIZON-FRAMES   (SC2-SECONDS->FRAMES 1200.0)) ; physics: 20:00 LotV game horizon
(define HMS-DEFAULT-DT-FRAMES        (SC2-SECONDS->FRAMES 1.8))    ; physics: 1.8s (40 frames at 22.4 fps, < 2.0s branch gate) closed-loop step
(define HMS-MAX-PLAYER-BASES         7)      ; sc2-constant: max 7 player expansions on standard 8-base map
(define HMS-SMALL-PATCH-MINERALS     900.0)  ; sc2-constant: 4 small mineral patches per LotV base = 900M each
(define HMS-LARGE-PATCH-MINERALS     1800.0) ; sc2-constant: 4 large mineral patches per LotV base = 1800M each
(define HMS-GEYSER-VESPENE           2250.0) ; sc2-constant: standard LotV vespene geyser = 2250G
(define HMS-MIN-RATE-PER-WORKER-MIN  58.0)   ; physics: LotV smart-gather mineral rate per 2x-saturated worker/min
(define HMS-MULE-MIN-RATE-MIN        210.0)  ; physics: LotV active MULE mineral rate per min
(define HMS-GAS-RATE-PER-WORKER-MIN  54.0)   ; physics: LotV standard geyser vespene rate per worker/min
(define HMS-ENERGY-REGEN-PER-SEC     0.7875) ; physics: LotV Faster energy regeneration (+0.7875 energy/sec)
(define HMS-MAX-CASTER-ENERGY        200.0)  ; sc2-constant: Nexus / Orbital / Queen max energy = 200
(define HMS-QUEEN-START-ENERGY       25.0)   ; sc2-constant: Queen spawns with 25 energy
(define HMS-TH-START-ENERGY          50.0)   ; sc2-constant: Nexus / Orbital Command starts with 50 energy
(define HMS-MULE-DURATION-SEC        64.0)   ; physics: LotV MULE lifespan = 64s
(define HMS-CHRONO-DURATION-SEC      20.0)   ; physics: LotV Chrono Boost duration = 20s (+50% rate)
(define HMS-CHRONO-SPEED-MULT        1.5)    ; physics: LotV Chrono Boost +50% speed multiplier
(define HMS-INJECT-DURATION-SEC      29.0)   ; physics: LotV Spawn Larva cycle = 29s (+3 larva)
(define HMS-INJECT-LARVA-YIELD       3)      ; sc2-constant: Spawn Larva yields 3 larva
(define HMS-NATURAL-LARVA-SEC        11.0)   ; physics: Hatchery passive larva spawn interval = 11s
(define HMS-NATURAL-LARVA-CAP        3)      ; sc2-constant: passive larva cap per Hatchery = 3
(define HMS-MAX-LARVA-PER-HATCH      19)     ; sc2-constant: total larva cap per Hatchery = 19
(define HMS-WARPGATE-MORPHTIME-FR    157)    ; physics: 7.0s Gateway -> Warp Gate transform at 22.4 fps

;; Section 6.2 Hard Gate Thresholds
(define HMS-ESCROW-STARVE-MAX-FRAMES (SC2-SECONDS->FRAMES 45.0))  ; governor-param: <= 45.0s escrow starvation ceiling
(define HMS-CLOAK-CHECK-FRAME        (SC2-SECONDS->FRAMES 245.0)) ; pro-data: 4:05 detection deadline vs 3:50 DT arrival
(define HMS-FOURTH-DEADLINE-FRAME    (SC2-SECONDS->FRAMES 720.0)) ; pro-data: 12:00 split-map 4th base deadline
(define HMS-SUPPLY-EVAL-MIN-FRAME    (SC2-SECONDS->FRAMES 40.0))  ; physics: evaluate supply-block ratio after 0:40 14-Depot/Pylon/Overlord completion
(define HMS-SUPPLY-DEADLOCK-FRAMES   (SC2-SECONDS->FRAMES 12.0))  ; physics: <= 12.0s max single supply-block duration
(define HMS-PEACEFUL-SUPPLY-MAX      0.020)                       ; governor-param: < 2.0% peaceful supply-blocked ratio
(define HMS-CRISIS-SUPPLY-MAX        0.035)                       ; governor-param: < 3.5% crisis supply-blocked ratio
(define HMS-BRANCH-SWITCH-MAX-SEC    2.0)                         ; governor-param: < 2.0s reactive branch switch limit
(define HMS-NAT-START-TOLERANCE-SEC  8.0)                         ; pro-data: natural started <= nat_sec + 8.0s
(define HMS-THIRD-START-TOL-SEC      15.0)                        ; pro-data: 3rd base started <= third_sec + 15.0s
(define HMS-OPENING-UPG-TOL-SEC      10.0)                        ; pro-data: opening upgrade done <= milestone + 10.0s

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

;; Primary opening upgrade completion milestones (Faster seconds, Spec 01 Table 4.1)
(define HMS-PRIMARY-UPG-MILESTONE
  (hasheq
   'ZvZ (cons 'metabolic-boost 208.0)     ; pro-data: ZvZ Ling Speed p50 completion 208s
   'ZvT (cons 'metabolic-boost 212.0)     ; pro-data: ZvT Ling Speed p50 completion 212s
   'ZvP (cons 'metabolic-boost 212.0)     ; pro-data: ZvP Ling Speed p50 completion 212s
   'TvZ (cons 'stimpack 375.0)            ; pro-data: TvZ Stimpack p50 completion 375s
   'TvT (cons 'stimpack 377.0)            ; pro-data: TvT Stimpack p50 completion 377s
   'TvP (cons 'stimpack 437.0)            ; pro-data: TvP Stimpack p50 completion 437s
   'PvZ (cons 'warp-gate-research 241.0)  ; pro-data: PvZ Warp Gate p50 completion 241s
   'PvT (cons 'warp-gate-research 224.0)  ; pro-data: PvT Warp Gate p50 completion 224s
   'PvP (cons 'warp-gate-research 255.0))); pro-data: PvP Warp Gate p50 completion 255s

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
   upgrade-done-sec      ;; mutable hasheq: upg-sym -> completion-sec
   in-progress           ;; listof hms-in-progress
   warpgate-cooldowns    ;; listof remaining seconds on cooling Warp Gates
   bases                 ;; listof hms-base-site (ready mining bases)
   base-start-sec        ;; mutable hasheq: base-num (2, 3, 4...) -> start-sec
   larva                 ;; exact nonnegative integer (Zerg)
   larva-frac            ;; flonum passive larva accumulator
   inject-timers         ;; listof remaining seconds for active Queen injects
   queen-energies        ;; listof flonums (1 per ready Queen)
   oc-energies           ;; listof (cons tag energy-fl) for ready Orbital Commands
   nexus-energies        ;; listof (cons tag energy-fl) for ready Nexuses
   mule-timers           ;; listof remaining seconds for active MULEs
   chrono-timers         ;; listof remaining seconds for active Chrono Boosts
   peak-supply
   desired-gas-workers   ;; closed-loop carry from flow-stoichiometry-report
   active-gas-pull       ;; active BO gas-pull count
   physical-refusals     ;; mutable hasheq: sym -> expires-frame
   owm                   ;; opponent-world-model
   policy-latch          ;; macro-policy-latch
   engine-state          ;; macro-engine-state (`lib/macro/engine.rkt`)
   default-build-id      ;; initial opening playbook id
   first-branch-sec      ;; #f or flonum seconds when playbook branched / rush posture engaged
   checkpoints-checked   ;; mutable hasheq: checkpoint-sec -> #t
   next-tag              ;; monotonic entity tag counter
   ;; Invariant & diagnostic trackers
   escrow-target-sym
   escrow-start-frame
   escrow-drain-events
   escrow-starvation-failures
   cloak-checked?
   cloak-detection-failures
   fourth-by-deadline?
   peaceful-expansion-failures
   supply-eligible-steps
   supply-blocked-steps
   consec-hard-supply-frames
   supply-deadlock-failures
   pro-curve-failures
   reactive-branch-failures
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
   diagnostics
   pro-curve-failures
   reactive-branch-failures)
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
   failure-diagnostics
   pro-curve-failures
   reactive-branch-failures)
  #:transparent)

;; =============================================================================
;; 3. Opponent Pressure & Peaceful Pro-Curve Script Generator (33 Trajectories)
;; =============================================================================

(define (peaceful-script? script)
  (not (not (memq script PEACEFUL-PRO-CURVE-SCRIPTS))))

(define (script-enemy-race our-race script)
  (case script
    [(peaceful-macro-3base split-map-200-14m00)
     (case our-race
       [(Protoss) 'Terran]
       [(Terran)  'Zerg]
       [else      'Protoss])]
    [(peaceful-macro-mirror)
     our-race]
    [(peaceful-macro-cross)
     (case our-race
       [(Protoss) 'Zerg]
       [(Terran)  'Protoss]
       [else      'Terran])]
    [(cloaked-dt-3m50 capital-air-skytoss-8m00 blocked-nat-2m10) 'Protoss]
    [(two-base-siege-tank-push-4m30 proxy-rax-bunker-2m00
      reaper-pressure reaper-blind reaper-scout reaper-poke reaper-followup) 'Terran]
    [(early-ling-flood-2m15 passive-air-zvz) 'Zerg]
    [else 'Terran]))

(define (reactive-trigger-onset-sec script)
  (case script
    [(blocked-nat-2m10)      85.0]  ; pro-data: 1:25 natural-pad Pylon block
    [(proxy-rax-bunker-2m00) 105.0] ; pro-data: 1:45 proxy Barracks + Bunker scouted
    [(early-ling-flood-2m15) 120.0] ; pro-data: 2:00 early Zergling flood spotted
    [else #f]))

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
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS)) ; physics: Faster seconds from 22.4 fps frame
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

  (cond
    ;; Targeted regression scripts. Keep one tag per arrival across observations.
    [(memq script '(reaper-pressure reaper-blind reaper-scout reaper-poke reaper-followup))
     (define scout? (memq script '(reaper-scout reaper-poke)))
     ;; Both show one Barracks, two Refineries and the same first Reaper.
     (define double-gas? (memq script '(reaper-poke reaper-followup)))
     (define arrivals
       (if scout? '(146) '(146 178 184 212 219 225))) ; pro-data: early ZvT Reaper wave fixture
     (define pack
       (for/list ([arrive (in-list arrivals)] [i (in-naturals)]
                  #:when (and (>= sec arrive) (or (not scout?) (< sec 240.0)))) ; physics: scout leaves at 4:00
         (mk-sim-entity (+ 9200 i) 'reaper (+ 35.0 i) 36.0 #:hp 60.0)))
     (define buildings
       (cond
         [(or (eq? script 'reaper-blind) (< sec (if double-gas? 78.0 100.0))) '()] ; pro-data: probe scout timing
         [else
          (list* (mk-sim-entity 9000 'command-center ex ey #:hp 1500.0)
                 (mk-sim-entity 9001 'barracks (- ex 6.0) ey #:hp 1000.0)
                 (mk-sim-entity 9002 'refinery (+ ex 4.0) ey #:hp 500.0)
                 (cond
                   [double-gas?
                    (list (mk-sim-entity 9005 'refinery (+ ex 4.0) (+ ey 4.0) #:hp 500.0))]
                   [scout? (list (mk-sim-entity 9004 'command-center enx eny #:hp 1500.0))]
                   [else
                    (list (mk-sim-entity 9003 'barracks (- ex 6.0) (- ey 4.0) #:hp 1000.0)
                          (mk-sim-entity 9005 'refinery (+ ex 4.0) (+ ey 4.0) #:hp 500.0))]))]))
     (values pack buildings (pair? pack) (length pack) #f #f #f)]
    [(peaceful-script? script)
     (define b-cnt
       (cond [(>= sec 480.0) 4] ; pro-data: 8:00 4th base
             [(>= sec 250.0) 3] ; pro-data: 4:10 3rd base
             [(>= sec 95.0)  2] ; pro-data: 1:35 natural base
             [else 1]))
     (define prod-start-sec (if (eq? enemy-race 'Zerg) 72.0 40.0)) ; pro-data: 17-Pool @72s, 16-Rax/Gate @40s
     (define g-cnt
       (cond [(>= sec 300.0) (min (* 2 b-cnt) 4)] ; pro-data: 5:00 4 geysers
             [(>= sec 115.0) 2]                   ; pro-data: 1:55 2nd geyser
             [(>= sec 48.0)  1]                   ; pro-data: 0:48 1st geyser
             [else 0]))
     (define ebldgs
       (append
        (for/list ([i (in-range b-cnt)])
          (mk-sim-entity (+ 9000 i) th-sym (- ex (* i 14.0)) (- ey (* i 10.0)) #:hp 1500.0))
        (for/list ([g (in-range g-cnt)])
          (mk-sim-entity (+ 9020 g) gas-sym (- ex 3.0 g) ey #:hp 500.0))
        (if (>= sec prod-start-sec)
            (list (mk-sim-entity 9040 prod-sym (- ex 6.0) (- ey 6.0) #:hp 1000.0
                                 #:bp (min 1.0 (max 0.05 (/ (- sec prod-start-sec) 46.4))))) ; physics: 46.4s Pool/Rax/Gate build
            '())))
     (define eunits
       (for/list ([u (in-range (min 8 (exact-floor (/ (max 0.0 (- sec 140.0)) 40.0))))])
         (mk-sim-entity (+ 9100 u) unit-sym (- enx 4.0) (- eny 4.0) #:hp 100.0)))
     (values eunits ebldgs #f 0 #f #f #f)]

    [else
     (case script
       [(cloaked-dt-3m50)
        (define shrine-scouted? (>= sec 165.0)) ; pro-data: Dark Shrine scouted at 2:45 on DT build
        (define dt-arrived? (and (>= sec 230.0) (<= sec 340.0))) ; pro-data: 3:50 Dark Templar window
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
        (define prod-start-sec (if (eq? enemy-race 'Zerg) 72.0 40.0)) ; pro-data: standard macro opening
        (define g-cnt
          (cond [(>= sec 260.0) (* 2 (min 4 b-cnt))]
                [(>= sec 115.0) 2]
                [(>= sec 48.0)  1]
                [else 0]))
        (define ebldgs
          (append
           (for/list ([i (in-range b-cnt)])
             (mk-sim-entity (+ 9000 i) th-sym (- ex (* i 12.0)) (- ey (* i 9.0)) #:hp 1500.0))
           (for/list ([g (in-range g-cnt)])
             (mk-sim-entity (+ 9020 g) gas-sym (- ex 3.0 g) ey #:hp 500.0))
           (if (>= sec prod-start-sec)
               (list (mk-sim-entity 9040 prod-sym (- ex 6.0) (- ey 6.0) #:hp 1000.0
                                    #:bp (min 1.0 (max 0.05 (/ (- sec prod-start-sec) 46.4))))) ; physics: 46.4s build
               '())))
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
        (values '() (list (mk-sim-entity 9000 th-sym ex ey #:hp 1500.0)) #f 0 #f #f #f)])]))

;; =============================================================================
;; 4. Simulated State Helpers, Supply, Army Value, Depletion & Materialization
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
  (count-equivalent-structures ht sym))

;; Standing supply of 1 alive or morphing unit (accounting for 0.5 Zergling/Baneling
;; and consumed morph parents for Ravager, Lurker, Archon, and Brood Lord).
(define (hms-unit-standing-supply sym)
  (case sym
    [(zergling baneling) 0.5] ; physics: 2 Zerglings / Banelings = 1 supply
    [(ravager lurker)    3.0] ; physics: 2 parent + 1 morph = 3 supply
    [(archon brood-lord) 4.0] ; physics: 2x2 HT or 2+2 Corruptor = 4 supply
    [(overlord overseer overseer-siege-mode overlord-transport) 0.0]
    [else
     (define node (lookup-sc2-tech-node sym))
     (if node (exact->inexact (sc2-tech-node-supply-cost node)) 0.0)]))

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
  (define used-alive-fl
    (for/fold ([s 0.0]) ([(sym cnt) (in-hash un)])
      (+ s (* (exact->inexact cnt) (hms-unit-standing-supply sym)))))
  (define used-pending-fl
    (for/fold ([s 0.0]) ([t (in-list tasks)])
      (define tid (hms-in-progress-id t))
      (define tkind (hms-in-progress-kind t))
      (cond
        [(eq? tkind 'train)
         (define node (lookup-sc2-tech-node tid))
         (+ s (if node (exact->inexact (sc2-tech-node-supply-cost node)) 0.0))]
        [(and (eq? tkind 'morph)
              (memq tid '(baneling ravager lurker archon brood-lord)))
         (+ s (hms-unit-standing-supply tid))]
        [else s])))
  (define supply-used (inexact->exact (ceiling (- (+ used-alive-fl used-pending-fl) 1e-9))))
  (define army-sup-fl
    (for/fold ([s 0.0]) ([(sym cnt) (in-hash un)]
                         #:when (not (memq sym '(drone scv probe overlord))))
      (+ s (* (exact->inexact cnt) (hms-unit-standing-supply sym)))))
  (define morph-army-sup-fl
    (for/fold ([s 0.0]) ([t (in-list tasks)]
                         #:when (and (eq? (hms-in-progress-kind t) 'morph)
                                     (memq (hms-in-progress-id t) '(baneling ravager lurker archon brood-lord))))
      (+ s (hms-unit-standing-supply (hms-in-progress-id t)))))
  (define army-sup (inexact->exact (round (+ army-sup-fl morph-army-sup-fl))))
  (values supply-used supply-cap (- supply-cap supply-used) army-sup))

;; Standing cumulative ActiveForces mineral+gas value across alive + morphing units,
;; matching Blizzard `SPlayerStatsEvent` (`MineralsUsedActiveForces + VespeneUsedActiveForces`)
;; in `tools/sc2_scenario_buckets.py` (includes Queens; excludes Workers, Overlords, and Overseers).
(define (hms-active-force-unit-value sym)
  (if (eq? sym 'queen)
      (sc2-tech-node-min-cost (lookup-sc2-tech-node 'queen))
      (sc2-combat-unit-resource-value sym)))

(define (hms-compute-army-value st)
  (define alive-val
    (for/sum ([(sym cnt) (in-hash (hms-state-units st))]
              #:when (> cnt 0))
      (* cnt (hms-active-force-unit-value sym))))
  (define morph-val
    (for/sum ([t (in-list (hms-state-in-progress st))]
              #:when (and (eq? (hms-in-progress-kind t) 'morph)
                          (memq (hms-in-progress-id t) '(baneling ravager lurker archon brood-lord))))
      (hms-active-force-unit-value (hms-in-progress-id t))))
  (+ alive-val morph-val))

(define (hms-has-detection? st)
  (define rb (hms-state-ready-buildings st))
  (define un (hms-state-units st))
  (or (for/or ([u (in-list HMS-DETECTOR-UNIT-SYMS)]) (> (hash-ref un u 0) 0))
      (for/or ([b (in-list HMS-DETECTOR-BLDG-SYMS)]) (> (hash-ref rb b 0) 0))
      (and (eq? (hms-state-race st) 'Terran)
           (for/or ([p (in-list (hms-state-oc-energies st))])
             (>= (cdr p) (exact->inexact SC2-ORBITAL-SCAN-ENERGY))))))

(define (make-initial-hms-state race script)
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
  (define default-pb (lookup-default-playbook race enemy-race))
  (define default-pb-id (if default-pb (bo-playbook-id default-pb) 'none))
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
   (make-hasheq)
   '()
   '()
   (list (make-fresh-lotv-base 0))
   (make-hasheq)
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
   0
   (make-hasheq)
   (make-opponent-world-model enemy-race)
   (make-macro-policy-latch)
   (make-macro-engine-state)
   default-pb-id
   #f
   (make-hasheq)
   200
   'none
   0
   0
   0
   #f
   0
   #f
   0
   0
   0
   0
   0
   0
   0
   '()))

(define (hms-record-diag! st msg)
  (when (< (length (hms-state-diagnostics st)) 24) ; governor-param: bounded diagnostic trace per trajectory
    (set-hms-state-diagnostics! st (cons msg (hms-state-diagnostics st)))))

(define (hms-record-refusal! st sym ttl-frames)
  (define f (hms-state-frame st))
  (hash-set! (hms-state-physical-refusals st) sym (+ f ttl-frames)))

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
    ;; Materialize live mineral patches so `fp-base-half-depletion-horizon-sec` sees real contents
    (define pv (hms-base-site-mineral-patches b))
    (for ([pi (in-range (vector-length pv))]
          #:when (fl> (vector-ref pv pi) 0.5))
      (set! bldgs
            (cons (hash-set (mk-sim-entity (bump-id!) 'mineral-field (+ bx 2.0 (* 0.3 pi)) (+ by 2.0))
                            'mineral-contents (exact-round (vector-ref pv pi)))
                  bldgs)))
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
    (for ([k (in-range (min cnt 12))]) ; physics: representative structures per type
      (set! bldgs
            (cons (mk-sim-entity (bump-id!) bsym (+ 36.0 (* 1.5 k)) 36.0 #:hp 800.0)
                  bldgs))))

  (for ([t (in-list tasks)]
        #:when (memq (hms-in-progress-kind t) '(build expand addon)))
    (define px (if (eq? (hms-in-progress-kind t) 'expand) 52.5 38.0))
    (define py (if (eq? (hms-in-progress-kind t) 'expand) 34.5 38.0))
    (set! bldgs
          (cons (mk-sim-entity (hms-in-progress-tag t) (hms-in-progress-id t) px py
                               #:hp 500.0 #:bp (max 0.05 (hms-in-progress-progress t)))
                bldgs)))

  (define w-sym (race-worker-sym race))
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
;; 5. Disjoint Facility-Slot Accounting & Pro-Curve Checkpoint Evaluator
;; =============================================================================

(define (hms-build-slots-and-etas st ready-ht total-ht pend-upgs min-w gas-w)
  (define race (hms-state-race st))
  (define tasks (hms-state-in-progress st))
  (define un (hms-state-units st))
  (define wg-cools (hms-state-warpgate-cooldowns st))

  (define busy-slots (make-hasheq))
  (define min-rem-sec (make-hasheq))
  (define in-prog-etas (make-hasheq))

  (for ([t (in-list tasks)])
    (define rem-sec
      (/ (* (- 1.0 (hms-in-progress-progress t))
            (exact->inexact (hms-in-progress-build-frames t)))
         SC2-FASTER-FPS))
    (define pslot (hms-in-progress-producer-slot t))
    (hash-update! busy-slots pslot add1 0)
    (define prev-s (hash-ref min-rem-sec pslot +inf.0))
    (when (< rem-sec prev-s)
      (hash-set! min-rem-sec pslot rem-sec))
    (define tid (hms-in-progress-id t))
    (when (memq (hms-in-progress-kind t) '(build expand morph addon))
      (define prev-e (hash-ref in-prog-etas tid +inf.0))
      (when (< rem-sec prev-e)
        (hash-set! in-prog-etas tid rem-sec))))

  (when (pair? wg-cools)
    (hash-set! min-rem-sec 'warp-gate (apply min wg-cools)))

  (define open-slots (make-hasheq))
  (hash-set! open-slots 'worker (max 0 (+ min-w gas-w)))
  (hash-set! open-slots 'larva (max 0 (hms-state-larva st)))

  (define rdy-ths
    (case race
      [(Zerg)    (hms-bldg-equiv ready-ht 'hatchery)]
      [(Protoss) (hash-ref ready-ht 'nexus 0)]
      [else      (hms-bldg-equiv ready-ht 'command-center)]))
  (define busy-th
    (+ (hash-ref busy-slots 'townhall 0)
       (hash-ref busy-slots 'townhall-any 0)
       (hash-ref busy-slots 'townhall-bare 0)
       (hash-ref busy-slots 'townhall-hatch 0)
       (hash-ref busy-slots 'townhall-lair 0)))
  (define open-th-any (max 0 (- rdy-ths busy-th)))
  (hash-set! open-slots 'townhall-any open-th-any)
  (hash-set! open-slots 'townhall open-th-any)

  (case race
    [(Terran)
     (define bare-cc
       (max 0 (- (hash-ref ready-ht 'command-center 0)
                 (hash-ref busy-slots 'townhall-bare 0))))
     (hash-set! open-slots 'townhall-bare (min open-th-any bare-cc))]
    [(Zerg)
     (hash-set! open-slots 'townhall-hatch
                (min open-th-any
                     (max 0 (- (hash-ref ready-ht 'hatchery 0)
                               (hash-ref busy-slots 'townhall-hatch 0)))))
     (hash-set! open-slots 'townhall-lair
                (min open-th-any
                     (max 0 (- (hash-ref ready-ht 'lair 0)
                               (hash-ref busy-slots 'townhall-lair 0)))))]
    [else
     (hash-set! open-slots 'townhall-bare 0)])

  ;; Terran addon-aware facility slots
  (for ([fac (in-list '(barracks factory starport))])
    (define tl-sym (string->symbol (format "~a-techlab" fac)))
    (define rx-sym (string->symbol (format "~a-reactor" fac)))
    (define tlr-sym (string->symbol (format "~a-techlab-research" fac)))
    (define nk-sym (string->symbol (format "~a-naked" fac)))
    (define bare-sym (string->symbol (format "~a-bare" fac)))

    (define n-fac (hash-ref ready-ht fac 0))
    (define n-tl (min n-fac (hash-ref ready-ht tl-sym 0)))
    (define n-rx (min (max 0 (- n-fac n-tl)) (hash-ref ready-ht rx-sym 0)))
    (define tot-addons (+ (hash-ref total-ht tl-sym 0) (hash-ref total-ht rx-sym 0)))
    ;; Training and attaching an addon use the same unmodified building.
    ;; total-ht already includes addons under construction. Count each once.
    (define open-plain (max 0 (- n-fac tot-addons (hash-ref busy-slots nk-sym 0))))
    (when (hash-has-key? min-rem-sec nk-sym)
      (hash-set! min-rem-sec bare-sym (hash-ref min-rem-sec nk-sym)))

    (define open-tl (max 0 (- n-tl (hash-ref busy-slots tl-sym 0))))
    (define open-tlr (max 0 (- n-tl (hash-ref busy-slots tlr-sym 0))))
    (define open-rx (max 0 (- (* 2 n-rx) (hash-ref busy-slots rx-sym 0))))
    (hash-set! open-slots tl-sym open-tl)
    (hash-set! open-slots tlr-sym open-tlr)
    (hash-set! open-slots rx-sym open-rx)
    (hash-set! open-slots nk-sym open-plain)
    (hash-set! open-slots bare-sym open-plain)
    (hash-set! open-slots fac (+ open-tl open-rx open-plain)))

  ;; Protoss Gateways, cooling/ready Warp Gates, Robo, Stargate
  (define rdy-wg (hash-ref ready-ht 'warp-gate 0))
  (define open-wg (max 0 (- rdy-wg (length wg-cools))))
  (define open-gw (max 0 (- (hash-ref ready-ht 'gateway 0) (hash-ref busy-slots 'gateway 0))))
  (hash-set! open-slots 'warp-gate open-wg)
  (hash-set! open-slots 'gateway (+ open-gw open-wg))
  (hash-set! open-slots 'robotics-facility
             (max 0 (- (hash-ref ready-ht 'robotics-facility 0)
                       (hash-ref busy-slots 'robotics-facility 0))))
  (hash-set! open-slots 'stargate
             (max 0 (- (hash-ref ready-ht 'stargate 0)
                       (hash-ref busy-slots 'stargate 0))))

  ;; A Greater Spire can research but cannot start another Spire morph.
  ;; Keep physical slots separate even though both satisfy Spire tech.
  (for ([bay '(spire greater-spire)])
    (hash-set! open-slots bay
               (max 0 (- (hash-ref ready-ht bay 0) (hash-ref busy-slots bay 0)))))
  ;; Upgrade researcher bays
  (for ([bay (in-list '(spawning-pool roach-warren baneling-nest evolution-chamber
                        hydralisk-den lurker-den infestation-pit ultralisk-cavern
                        engineering-bay armory ghost-academy fusion-core
                        forge cybernetics-core twilight-council robotics-bay
                        fleet-beacon templar-archive dark-shrine))])
    (hash-set! open-slots bay
               (max 0 (- (hms-bldg-equiv ready-ht bay)
                         (hash-ref busy-slots bay 0)))))

  ;; Morph parent unit pools
  (for ([msrc (in-list '(roach zergling hydralisk corruptor overlord high-templar))])
    (hash-set! open-slots msrc (max 0 (hash-ref un msrc 0))))

  (values open-slots
          (for/hasheq ([(k v) (in-hash min-rem-sec)] #:when (< v +inf.0)) (values k v))
          (for/hasheq ([(k v) (in-hash in-prog-etas)] #:when (< v +inf.0)) (values k v))))

(define (hms-race-macro-worker-ceiling race)
  (case race
    [(Zerg)    78] ; pro-data: 76 Zerg macro cap + 2 tolerance
    [(Protoss) 72] ; pro-data: 70 Protoss macro cap + 2 tolerance
    [else      68])) ; pro-data: 66 Terran macro cap + 2 tolerance

(define (hms-verify-pro-checkpoint! st cp-sec)
  (define race (hms-state-race st))
  (define enemy-race (hms-state-enemy-race st))
  (define mu (pro-matchup-key race enemy-race))
  (define cp (pro-benchmark-at race enemy-race cp-sec))
  (define rb (hms-state-ready-buildings st))
  (define un (hms-state-units st))
  (define tasks (hms-state-in-progress st))
  (define w-sym (race-worker-sym race))
  (define g-sym (race-geyser-sym race))

  (define live-w
    (+ (hash-ref un w-sym 0)
       (for/sum ([t (in-list tasks)] #:when (eq? (hms-in-progress-id t) w-sym)) 1)))
  (define rdy-bases (length (hms-state-bases st)))
  (define tot-bases
    (+ rdy-bases
       (for/sum ([t (in-list tasks)] #:when (eq? (hms-in-progress-kind t) 'expand)) 1)))
  (define tot-geysers
    (+ (hash-ref rb g-sym 0)
       (for/sum ([t (in-list tasks)] #:when (eq? (hms-in-progress-id t) g-sym)) 1)))
  (define army-val (hms-compute-army-value st))
  ;; Match `tools/sc2_scenario_buckets.py` `tech_upgrades`, which counts completed
  ;; research upgrades plus Zerg Lair (+1) and Hive (+1) tech-tier morphs.
  (define zerg-tier-done
    (if (eq? race 'Zerg)
        (+ (if (> (+ (hash-ref rb 'lair 0) (hash-ref rb 'hive 0)) 0) 1 0)
           (if (> (hash-ref rb 'hive 0) 0) 1 0))
        0))
  (define zerg-tier-pend
    (if (eq? race 'Zerg)
        (for/sum ([t (in-list tasks)]
                  #:when (and (eq? (hms-in-progress-kind t) 'morph)
                              (memq (hms-in-progress-id t) '(lair hive))))
          1)
        0))
  (define done-upgs (+ (length (hms-state-researched-upgrades st)) zerg-tier-done))
  (define pend-upgs
    (+ zerg-tier-pend
       (for/sum ([t (in-list tasks)] #:when (eq? (hms-in-progress-kind t) 'research)) 1)))
  (define eff-upgs (+ (exact->inexact done-upgs) (* 0.5 (exact->inexact pend-upgs))))

  (define w-ratio (if (<= cp-sec 240.0) 0.96 0.98)) ; pro-data: 0.96 at 2m/4m, 0.98 at 6m/8m/10m
  (define min-w (inexact->exact (floor (* w-ratio (pro-curve-checkpoint-target-workers cp)))))
  (define max-w (hms-race-macro-worker-ceiling race))
  (define min-b-start (pro-curve-checkpoint-target-started-bases cp))
  (define min-b-rdy (pro-curve-checkpoint-target-completed-bases cp))
  (define min-g (pro-curve-checkpoint-target-geysers cp))
  (define army-mult (if (<= cp-sec 240.0) 0.90 1.00)) ; pro-data: 0.90x at 4m, 1.00x at 6m..10m
  (define min-army-val
    (if (<= cp-sec 120.0)
        0
        (inexact->exact (floor (* army-mult (pro-curve-checkpoint-target-army-value cp))))))
  (define min-upgs
    (if (<= cp-sec 120.0)
        0
        (inexact->exact (floor (pro-curve-checkpoint-target-upgrades-p50 cp)))))

  (define (fail-cp! msg)
    (set-hms-state-pro-curve-failures! st (add1 (hms-state-pro-curve-failures st)))
    (hms-record-diag! st msg))

  (when (< live-w min-w)
    (fail-cp! (format "[PRO-CURVE] ~a @~as: workers ~a < ~a (pro=~a)"
                      mu (exact-round cp-sec) live-w min-w
                      (~r (pro-curve-checkpoint-target-workers cp) #:precision 1))))
  (when (> live-w max-w)
    (fail-cp! (format "[PRO-CURVE] ~a @~as: workers ~a > ceiling ~a"
                      mu (exact-round cp-sec) live-w max-w)))
  (when (< tot-bases min-b-start)
    (fail-cp! (format "[PRO-CURVE] ~a @~as: started_bases ~a < ~a"
                      mu (exact-round cp-sec) tot-bases min-b-start)))
  (when (< rdy-bases min-b-rdy)
    (fail-cp! (format "[PRO-CURVE] ~a @~as: ready_bases ~a < ~a"
                      mu (exact-round cp-sec) rdy-bases min-b-rdy)))
  (when (< tot-geysers min-g)
    (fail-cp! (format "[PRO-CURVE] ~a @~as: geysers ~a < ~a"
                      mu (exact-round cp-sec) tot-geysers min-g)))
  (when (< army-val min-army-val)
    (fail-cp! (format "[PRO-CURVE] ~a @~as: army_val ~a < ~a"
                      mu (exact-round cp-sec) army-val min-army-val)))
  (when (< eff-upgs (exact->inexact min-upgs))
    (fail-cp! (format "[PRO-CURVE] ~a @~as: upgrades ~a (+0.5*~a) < ~a"
                      mu (exact-round cp-sec) done-upgs pend-upgs min-upgs))))

;; =============================================================================
;; 6. Single Closed-Loop Physics + `step-macro-engine!` Execution Step
;; =============================================================================

(define (step-hms! st dt-frames #:fault-injector [fault-injector #f]
                   #:playbook [playbook #f])
  (define race (hms-state-race st))
  (define enemy-race (hms-state-enemy-race st))
  (define script (hms-state-script st))
  (define prev-frame (hms-state-frame st))
  (define frame (+ prev-frame dt-frames))
  (set-hms-state-frame! st frame)
  (define sec (/ (exact->inexact frame) SC2-FASTER-FPS))
  (define dt-sec (/ (exact->inexact dt-frames) SC2-FASTER-FPS))
  (define rb (hms-state-ready-buildings st))
  (define un (hms-state-units st))

  ;; ---------------------------------------------------------------------------
  ;; A. Advance in-progress tasks (with Protoss Chrono Boost 1.5x multiplier)
  ;; ---------------------------------------------------------------------------
  (define active-chronos (length (hms-state-chrono-timers st)))
  ;; Prioritize Probes + Research + Robo/Stargate for Chrono Boost; never boost Pylon warp-ins!
  (define chrono-eligible-tags
    (if (and (eq? race 'Protoss) (> active-chronos 0))
        (let* ([cands (filter (lambda (t)
                                (and (memq (hms-in-progress-kind t) '(train research))
                                     (not (eq? (hms-in-progress-producer-slot t) 'warp-gate))))
                              (hms-state-in-progress st))]
               [ranked (sort cands <
                             #:key (lambda (t)
                                     (cond
                                       [(eq? (hms-in-progress-id t) 'probe) 0]
                                       [(eq? (hms-in-progress-kind t) 'research) 1]
                                       [else 2])))])
          (map hms-in-progress-tag (take ranked (min active-chronos (length ranked)))))
        '()))
  (define still-running '())
  (define completed '())
  (for ([t (in-list (hms-state-in-progress st))])
    (define boost-mult
      (if (memv (hms-in-progress-tag t) chrono-eligible-tags)
          HMS-CHRONO-SPEED-MULT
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

  (for ([t (in-list (reverse completed))])
    (define tid (hms-in-progress-id t))
    (define tkind (hms-in-progress-kind t))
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
         [(warp-gate)
          (hash-update! rb 'warp-gate add1 0)]
         [else
          (hash-update! un tid add1 0)])]
      [(train)
       ;; Task (a) Physics Fix #1: Zergling spawns 2 units per Larva (`sc2-unit-spawn-count`)!
       (define spawn-cnt (sc2-unit-spawn-count tid))
       (hash-update! un tid (lambda (c) (+ c spawn-cnt)) 0)
       (when (eq? tid 'queen)
         (set-hms-state-queen-energies!
          st (cons HMS-QUEEN-START-ENERGY (hms-state-queen-energies st))))]
      [(research)
       (unless (memq tid (hms-state-researched-upgrades st))
         (set-hms-state-researched-upgrades!
          st (cons tid (hms-state-researched-upgrades st)))
         (hash-set! (hms-state-upgrade-done-sec st) tid sec))]))

  ;; Automatic Protoss Gateway -> Warp Gate transformation once `warp-gate-research` is done
  (when (and (eq? race 'Protoss)
             (memq 'warp-gate-research (hms-state-researched-upgrades st))
             (> (hash-ref rb 'gateway 0) 0))
    (define busy-gw
      (for/sum ([t (in-list (hms-state-in-progress st))]
                #:when (eq? (hms-in-progress-producer-slot t) 'gateway))
        1))
    (define idle-gw (max 0 (- (hash-ref rb 'gateway 0) busy-gw)))
    (when (> idle-gw 0)
      (hash-update! rb 'gateway (lambda (v) (max 0 (- v idle-gw))) 0)
      (for ([_i (in-range idle-gw)])
        (set-hms-state-in-progress!
         st (cons (hms-in-progress (hms-alloc-tag! st) 'warp-gate 'morph 'production-scaling
                                   'gateway-transform frame HMS-WARPGATE-MORPHTIME-FR 0.0 0)
                  (hms-state-in-progress st))))))

  ;; ---------------------------------------------------------------------------
  ;; B. Caster Energy Regen, Warp-Gate Cooldowns, Larva, MULE, and Chrono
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
  (set-hms-state-warpgate-cooldowns!
   st (for/list ([rem (in-list (hms-state-warpgate-cooldowns st))]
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
  (define-values (enemy-units enemy-bldgs under-attack? _threat-sup _req-aa-script? req-det-script? _nat-blocked?)
    (evaluate-opponent-script script enemy-race frame cur-army-sup det-before?))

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
       #:known-enemy-race enemy-race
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
            (exact->inexact (* 2 SC2-NEXUS-CHRONO-BOOST-ENERGY)) ; physics: retain 50e recall reserve
            (exact->inexact SC2-NEXUS-CHRONO-BOOST-ENERGY)))
      (if (>= en floor-e)
          (begin
            (set-hms-state-chrono-timers!
             st (cons HMS-CHRONO-DURATION-SEC (hms-state-chrono-timers st)))
            (set! new-nxs (cons (cons tag (- en (exact->inexact SC2-NEXUS-CHRONO-BOOST-ENERGY))) new-nxs)))
          (set! new-nxs (cons p new-nxs))))
    (set-hms-state-nexus-energies! st (reverse new-nxs)))

  ;; ---------------------------------------------------------------------------
  ;; C. Standard LotV Harvesting Physics (with Constructing-SCV Deduction!)
  ;; ---------------------------------------------------------------------------
  (define w-sym (race-worker-sym race))
  (define alive-w (hash-ref un w-sym 0))
  (define active-geysers (hms-active-ready-geysers st))

  ;; Task (a) Physics Fix #2: Constructing Terran SCVs cannot mine while building!
  (define active-terran-builders
    (if (eq? race 'Terran)
        (for/sum ([t (in-list (hms-state-in-progress st))]
                  #:when (memq (hms-in-progress-kind t) '(build expand)))
          1)
        0))
  (define harvestable-w (max 0 (- alive-w active-terran-builders)))
  (define max-phys-gas-w (* SC2-IDEAL-WORKERS-PER-GEYSER active-geysers))
  (define desired-gw (hms-state-desired-gas-workers st))
  (define raw-gas-w
    (if (> active-geysers 0)
        (min max-phys-gas-w
             (max 0 (- (if desired-gw desired-gw max-phys-gas-w)
                       (hms-state-active-gas-pull st))))
        0))
  ;; Keep >= 4 mineral workers alive unless all patches are depleted
  (define live-patch-total (hms-count-live-patches st))
  (define gas-w
    (if (> live-patch-total 0)
        (min raw-gas-w (max 0 (- harvestable-w 4))) ; physics: >= 4 mineral harvesters floor
        (min raw-gas-w harvestable-w)))
  (define min-w (max 0 (- harvestable-w gas-w)))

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
           (+ (* eff-w (/ HMS-MIN-RATE-PER-WORKER-MIN 60.0))
              (* (exact->inexact b-mules) (/ HMS-MULE-MIN-RATE-MIN 60.0)))))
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
        (define raw-g (* (exact->inexact gw) (/ HMS-GAS-RATE-PER-WORKER-MIN 60.0) dt-sec))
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

  ;; Uncovered Dark Templar worker losses under `cloaked-dt-3m50`
  (define det-now? (hms-has-detection? st))
  (when (and (eq? script 'cloaked-dt-3m50)
             (>= frame (SC2-SECONDS->FRAMES 230.0)) ; pro-data: 3:50 DT arrival
             (<= frame (SC2-SECONDS->FRAMES 310.0)) ; pro-data: active DT window
             (not det-now?))
    (when (> (hash-ref un w-sym 0) 2)
      (hash-update! un w-sym (lambda (c) (max 1 (- c 2))) 0)))

  (define-values (pre-su _pre-sc _pre-sl _pre-army) (hms-recompute-supply st))
  (when (> pre-su (hms-state-peak-supply st))
    (set-hms-state-peak-supply! st pre-su))
  (when (and (eq? script 'split-map-200-14m00)
             (>= pre-su (- SC2-MAX-SUPPLY 20)) ; physics: >= 180 supply split-map trade
             (< (modulo frame (SC2-SECONDS->FRAMES 90.0)) dt-frames))
    (define shed-budget 14) ; physics: ~14 supply skirmish trade
    (for ([csym (in-list '(zergling marine zealot roach stalker marauder hydralisk))]
          #:when (> shed-budget 0))
      (define have (hash-ref un csym 0))
      (when (> have 2)
        (define drop-n (min (- have 2) 4))
        (hash-set! un csym (- have drop-n))
        (set! shed-budget (- shed-budget drop-n)))))

  ;; ---------------------------------------------------------------------------
  ;; D. Layer 1 (`FramePerception` + `OWM`) -> Layer 2 (`step-macro-engine!`)
  ;; ---------------------------------------------------------------------------
  (define-values (sup-used sup-cap sup-left _army-sup) (hms-recompute-supply st))
  (define ready-ht (for/hasheq ([(k v) (in-hash rb)] #:when (> v 0)) (values k v)))
  (define tasks (hms-state-in-progress st))
  (define total-ht
    (for/fold ([ht ready-ht]) ([t (in-list tasks)])
      (define tid (hms-in-progress-id t))
      (define tkind (hms-in-progress-kind t))
      (cond
        [(memq tkind '(build expand addon))
         (hash-update ht tid add1 0)]
        [(and (eq? tkind 'morph)
              (memq tid '(orbital-command planetary-fortress lair hive greater-spire warp-gate)))
         (define parent-b
           (case tid
             [(orbital-command planetary-fortress) 'command-center]
             [(lair) 'hatchery]
             [(hive) 'lair]
             [(greater-spire) 'spire]
             [else #f]))
         (define ht1
           (if parent-b
               (hash-update ht parent-b (lambda (v) (max 0 (sub1 v))) 0)
               ht))
         (hash-update ht1 tid add1 0)]
        [else ht])))
  ;; Match the live observation. Town halls contribute via their own ETA.
  (define provider (race-supply-sym race))
  (define pend-sup-points
    (for/sum ([t (in-list tasks)] #:when (eq? provider (hms-in-progress-id t)))
      (hms-in-progress-supply-provided t)))

  ;; Physical map pad & geyser caps
  (define total-bases
    (max 1 (+ (hms-bldg-equiv total-ht 'hatchery)
              (hms-bldg-equiv total-ht 'command-center)
              (hash-ref total-ht 'nexus 0))))
  (define exp-sym (race-expand-sym race))
  (when (>= total-bases HMS-MAX-PLAYER-BASES)
    (hms-record-refusal! st exp-sym (SC2-SECONDS->FRAMES 20.0)))
  (define g-sym (race-geyser-sym race))
  (when (>= (hash-ref total-ht g-sym 0) (* SC2-GEYSERS-PER-BASE (length (hms-state-bases st))))
    (hms-record-refusal! st g-sym (SC2-SECONDS->FRAMES 4.0)))

  (define pend-upgs
    (for/list ([t (in-list tasks)] #:when (eq? (hms-in-progress-kind t) 'research))
      (hms-in-progress-id t)))
  (define unit-ht
    (for/fold ([ht (for/hasheq ([(k v) (in-hash un)] #:when (> v 0)) (values k v))])
              ([t (in-list tasks)])
      (define tid (hms-in-progress-id t))
      (define tkind (hms-in-progress-kind t))
      (cond
        [(eq? tkind 'train)
         ;; Task (a) Physics Fix #3: Zergling egg represents 2 pending Zerglings
         (hash-update ht tid (lambda (c) (+ c (sc2-unit-spawn-count tid))) 0)]
        [(and (eq? tkind 'morph)
              (memq tid '(baneling ravager lurker archon brood-lord overseer overlord-transport)))
         (hash-update ht tid add1 0)]
        [else ht])))

  (define-values (open-slots slot-next-free in-prog-etas)
    (hms-build-slots-and-etas st ready-ht total-ht pend-upgs min-w gas-w))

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
            'enemy-race enemy-race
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
  (step-opponent-world-model! (hms-state-owm st) obs-ht)

  (define anchors-xy
    (hasheq 'main    (cons 32.5 32.5)
            'natural (cons 52.5 34.5)
            'wall    (cons 46.0 34.0)
            'third   (cons 36.5 58.5)))

  (define step-inp
    (macro-step-input
     frame
     race
     enemy-race
     (hms-state-minerals st)
     (hms-state-gas st)
     sup-used
     sup-cap
     pend-sup-points
     (hms-state-larva st)
     min-w
     gas-w
     ready-ht
     total-ht
     unit-ht
     #f
     (hms-state-researched-upgrades st)
     pend-upgs
     open-slots
     slot-next-free
     in-prog-etas
     (hms-state-physical-refusals st)
     fp
     (hms-state-owm st)
     playbook
     anchors-xy))

  (define out (step-macro-engine! (hms-state-engine-state st) step-inp))
  (define flow-rep (macro-step-output-flow-report out))
  (set-hms-state-desired-gas-workers!
   st (flow-stoichiometry-report-target-gas-workers flow-rep))

  ;; Track reactive branch / posture transition timestamp
  (define cur-pb (macro-engine-state-active-playbook (hms-state-engine-state st)))
  (define cur-pb-id (if (bo-playbook? cur-pb) (bo-playbook-id cur-pb) (hms-state-default-build-id st)))
  (when (and (not (hms-state-first-branch-sec st))
             (or (not (eq? cur-pb-id (hms-state-default-build-id st)))
                 (not (not (macro-engine-state-bo-branched-reason (hms-state-engine-state st))))
                 (memq (macro-step-output-posture out)
                       '(defend-worker-rush defend-rush defend-proxy defend-allin))))
    (set-hms-state-first-branch-sec! st sec))

  ;; ---------------------------------------------------------------------------
  ;; E. Optional Fault Injector + Direct Order Execution
  ;; ---------------------------------------------------------------------------
  (define min-before-exec (hms-state-minerals st))
  (define gas-before-exec (hms-state-gas st))

  (when (procedure? fault-injector)
    (fault-injector st out frame))

  (define fault-min-leaked (max 0 (- min-before-exec (hms-state-minerals st))))
  (define fault-gas-leaked (max 0 (- gas-before-exec (hms-state-gas st))))

  ;; Execute Terran Calldown Extra Supplies when midgame hard supply block occurs
  (when (and (eq? race 'Terran)
             (pair? (hms-state-oc-energies st))
             (> (+ (hash-ref rb 'supply-depot 0) (hash-ref rb 'supply-depot-lowered 0)) 0)
             (<= sup-left 0)
             (= pend-sup-points 0))
    (define sdrop
      (evaluate-terran-supply-drop-policy
       #:loop frame
       #:supply-used sup-used
       #:supply-cap sup-cap
       #:ready-ocs (for/list ([p (in-list (hms-state-oc-energies st))])
                     (macro-oc-info (car p) 32.5 32.5 (cdr p)))
       #:depots (list (macro-depot-info 601 'supply-depot 36.0 32.0 #t #f))
       #:cloak-seen? req-det-script?))
    (when (and sdrop (terran-supply-drop-decision-oc-tag sdrop))
      (define oc-t (terran-supply-drop-decision-oc-tag sdrop))
      (set-hms-state-oc-energies!
       st (for/list ([p (in-list (hms-state-oc-energies st))])
            (if (= (car p) oc-t)
                (cons (car p) (- (cdr p) (exact->inexact SC2-ORBITAL-MULE-ENERGY))) ; physics: 50e Calldown Extra Supplies
                p)))
      (hash-update! rb 'supply-depot-lowered add1 0)))

  (define reservations (macro-step-output-reservations out))
  (define-values (top-res saving-rank)
    (let loop ([rs reservations] [idx 1])
      (cond
        [(null? rs) (values #f 999)]
        [else
         (define r (car rs))
         (define rsym (ledger-request-id (ledger-reservation-req r)))
         (define n (lookup-sc2-tech-node rsym))
         (if (and n (memq (sc2-tech-node-category n) HMS-ESCROW-WATCH-CATEGORIES))
             (values r idx)
             (loop (cdr rs) (add1 idx)))])))
  (define saving-id (if top-res (ledger-request-id (ledger-reservation-req top-res)) 'none))

  (define rem-sup-exec sup-left)
  (define started-syms '())
  (define lower-prio-min-spent 0)
  (define lower-prio-gas-spent 0)

  (for ([ord (in-list (macro-step-output-orders out))]
        [ord-idx (in-naturals 1)])
    (define kind (macro-order-kind ord))
    (define sym (macro-order-sym ord))
    (define cnt (max 1 (macro-order-count ord)))
    (define pslot (macro-order-producer-slot ord))

    (cond
      ;; Terran Addon Swap (`barracks-reactor` -> `factory-reactor`, etc.)
      [(eq? kind 'swap-addon)
       (define addon-suffix
         (cond
           [(string-suffix? (symbol->string sym) "-techlab") "techlab"]
           [(string-suffix? (symbol->string sym) "-reactor") "reactor"]
           [else "reactor"]))
       (define dst-addon (string->symbol (format "~a-~a" pslot addon-suffix)))
       (when (= (hash-ref rb dst-addon 0) 0)
         (for/first ([src-fac (in-list '(barracks factory starport))]
                     #:when (and (not (eq? src-fac pslot))
                                 (> (hash-ref rb (string->symbol (format "~a-~a" src-fac addon-suffix)) 0) 0)))
           (define src-addon (string->symbol (format "~a-~a" src-fac addon-suffix)))
           (hash-update! rb src-addon sub1 0)
           (hash-update! rb dst-addon add1 0)
           #t))]

      [else
       (define node (lookup-sc2-tech-node sym))
       (when node
         (define nkind (sc2-tech-node-kind node))
         (define cat (sc2-tech-node-category node))
         (define m-cost (sc2-tech-node-min-cost node))
         (define g-cost (sc2-tech-node-gas-cost node))
         (define s-cost (sc2-tech-node-supply-cost node))

         (for ([_i (in-range cnt)])
           (define slot-avail
             (cond
               [(eq? pslot 'worker)
                (max 0 (- (hash-ref un w-sym 0)
                          (if (eq? race 'Terran)
                              (for/sum ([t (in-list (hms-state-in-progress st))]
                                        #:when (memq (hms-in-progress-kind t) '(build expand)))
                                1)
                              1)))]
               [(eq? sym 'archon)
                (quotient (hash-ref open-slots 'high-templar 0) 2)]
               [else
                (hash-ref open-slots pslot 0)]))
           (define morph-parent-ok?
             (case sym
               [(orbital-command planetary-fortress) (> (hash-ref rb 'command-center 0) 0)]
               [(lair) (> (hash-ref rb 'hatchery 0) 0)]
               [(hive) (> (hash-ref rb 'lair 0) 0)]
               [(greater-spire) (> (hash-ref rb 'spire 0) 0)]
               [else #t]))
           (define cap-ok?
             (or (not (eq? nkind 'expand))
                 (< (+ total-bases (count (lambda (x) (eq? x exp-sym)) started-syms))
                    HMS-MAX-PLAYER-BASES)))
           (define supply-ok? (or (<= s-cost 0) (>= rem-sup-exec s-cost)))

           (when (and (> slot-avail 0)
                      morph-parent-ok?
                      cap-ok?
                      supply-ok?
                      (>= (hms-state-minerals st) m-cost)
                      (>= (hms-state-gas st) g-cost))
             (set-hms-state-minerals! st (- (hms-state-minerals st) m-cost))
             (set-hms-state-gas! st (- (hms-state-gas st) g-cost))
             (when (and (not (eq? sym saving-id))
                        (not (eq? cat 'supply))
                        (> ord-idx saving-rank))
               (set! lower-prio-min-spent (+ lower-prio-min-spent m-cost))
               (set! lower-prio-gas-spent (+ lower-prio-gas-spent g-cost)))
             (set! rem-sup-exec (- rem-sup-exec s-cost))
             (set! started-syms (cons sym started-syms))

             ;; Record exact expansion start timestamps for Base #2, #3, #4...
             (when (eq? nkind 'expand)
               (define next-base-num
                 (+ (length (hms-state-bases st))
                    (for/sum ([t (in-list (hms-state-in-progress st))]
                              #:when (eq? (hms-in-progress-kind t) 'expand))
                      1)
                    1))
               (unless (hash-has-key? (hms-state-base-start-sec st) next-base-num)
                 (hash-set! (hms-state-base-start-sec st) next-base-num sec)))

             (unless (eq? pslot 'worker)
               (hash-update! open-slots pslot
                             (lambda (v) (max 0 (- v (if (eq? sym 'archon) 2 1))))
                             0))
             (when (and (eq? race 'Zerg) (memq nkind '(build expand)))
               (when (> (hash-ref un 'drone 0) 1)
                 (hash-update! un 'drone sub1 0)))
             (when (eq? pslot 'larva)
               (set-hms-state-larva! st (max 0 (sub1 (hms-state-larva st)))))
             (when (and (eq? nkind 'morph)
                        (memq pslot '(roach zergling hydralisk corruptor overlord high-templar)))
               (define consume-n (if (eq? sym 'archon) 2 1))
               (hash-update! un pslot (lambda (v) (max 0 (- v consume-n))) 0))

             ;; Protoss Warp-Gate warp-in: 3.6s (80f) warp-in + 20-32s Warp Gate cooldown!
             (define eff-build-frames
               (if (eq? pslot 'warp-gate)
                   (let ([wg-cd (case sym
                                  [(zealot) 20.0] ; physics: 20s Zealot Warp Gate cooldown
                                  [(high-templar dark-templar) 32.0] ; physics: 32s Templar Warp Gate cooldown
                                  [else 23.0])]) ; physics: 23s Stalker/Sentry/Adept Warp Gate cooldown
                     (set-hms-state-warpgate-cooldowns!
                      st (cons wg-cd (hms-state-warpgate-cooldowns st)))
                     80) ; physics: 3.6s (80 frames) Pylon field warp-in
                   (max 1 (sc2-tech-node-build-frames node))))

             (define task
               (hms-in-progress
                (hms-alloc-tag! st)
                sym nkind cat pslot frame
                eff-build-frames
                0.0
                (sc2-tech-node-supply-provided node)))
             (set-hms-state-in-progress! st (cons task (hms-state-in-progress st))))))]))

  ;; ---------------------------------------------------------------------------
  ;; F. Closed-Loop Section 6.2 Invariant Verification
  ;; ---------------------------------------------------------------------------
  ;; Check whether non-supply spend or synthetic fault leak delayed `top-res` ETA:
  (define m-rate-sec (max 0.1 (flow-stoichiometry-report-m-rate-sec flow-rep)))
  (define g-rate-sec (max 0.0 (flow-stoichiometry-report-g-rate-sec flow-rep)))
  (define (reservation-delayed-by-spend? enode)
    (and enode
         (let* ([req-m (exact->inexact (sc2-tech-node-min-cost enode))]
                [req-g (exact->inexact (sc2-tech-node-gas-cost enode))]
                [m-b (exact->inexact min-before-exec)]
                [g-b (exact->inexact gas-before-exec)]
                [wm-b (if (> req-m m-b) (/ (- req-m m-b) m-rate-sec) 0.0)]
                [wg-b (if (> req-g g-b)
                          (if (> g-rate-sec 1e-6) (/ (- req-g g-b) g-rate-sec) 999.0)
                          0.0)]
                [eta-b (max wm-b wg-b)]
                [m-slack (max 0.0 (- (+ m-b (* m-rate-sec eta-b)) req-m))]
                [g-slack (max 0.0 (- (+ g-b (* g-rate-sec eta-b)) req-g))]
                [tot-m-drain (+ fault-min-leaked lower-prio-min-spent)]
                [tot-g-drain (+ fault-gas-leaked lower-prio-gas-spent)])
           (or (and (> req-m 0.0) (> tot-m-drain (+ m-slack 1.0)))
               (and (> req-g 0.0) (> tot-g-drain (+ g-slack 1.0)))))))

  (define cur-escrow-target (hms-state-escrow-target-sym st))
  (cond
    [(or (eq? saving-id 'none)
         (memq saving-id started-syms))
     (set-hms-state-escrow-target-sym! st 'none)
     (set-hms-state-escrow-start-frame! st frame)
     (set-hms-state-escrow-drain-events! st 0)]
    [(not (eq? saving-id cur-escrow-target))
     (set-hms-state-escrow-target-sym! st saving-id)
     (set-hms-state-escrow-start-frame! st frame)
     (define enode (lookup-sc2-tech-node saving-id))
     (define drained-now? (reservation-delayed-by-spend? enode))
     (set-hms-state-escrow-drain-events! st (if drained-now? 1 0))]
    [else
     (define enode (lookup-sc2-tech-node saving-id))
     (when (reservation-delayed-by-spend? enode)
       (set-hms-state-escrow-drain-events! st (add1 (hms-state-escrow-drain-events st))))
     (define blocked-frames (- frame (hms-state-escrow-start-frame st)))
     (when (and (> blocked-frames HMS-ESCROW-STARVE-MAX-FRAMES)
                (>= (hms-state-escrow-drain-events st) 2))
       (set-hms-state-escrow-starvation-failures!
        st (add1 (hms-state-escrow-starvation-failures st)))
       (hms-record-diag!
        st
        (format "[ESCROW-STARVATION] ~a/~a f=~a (~as): saving-for=~a blocked ~as (>45s) with ~a drains (bank=~aM/~aG)"
                race script frame (exact-round sec)
                saving-id (exact-round (/ blocked-frames SC2-FASTER-FPS))
                (hms-state-escrow-drain-events st)
                (hms-state-minerals st) (hms-state-gas st)))
       (set-hms-state-escrow-start-frame! st frame)
       (set-hms-state-escrow-drain-events! st 0))])

  ;; Cloak Detection Deadline (4:05 vs `cloaked-dt-3m50`)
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

  ;; Split-map 4th base deadline (12:00)
  (define post-total-bases
    (+ (length (hms-state-bases st))
       (for/sum ([t (in-list (hms-state-in-progress st))]
                 #:when (eq? (hms-in-progress-kind t) 'expand))
         1)))
  (when (and (<= frame HMS-FOURTH-DEADLINE-FRAME) (>= post-total-bases 4))
    (set-hms-state-fourth-by-deadline?! st #t))

  ;; Peaceful 9-Matchup Pro-Curve Checkpoints at 120s, 240s, 360s, 480s, 600s
  (when (peaceful-script? script)
    (for ([cp-sec (in-list '(120.0 240.0 360.0 480.0 600.0))])
      (when (and (>= sec cp-sec)
                 (not (hash-ref (hms-state-checkpoints-checked st) cp-sec #f)))
        (hash-set! (hms-state-checkpoints-checked st) cp-sec #t)
        (hms-verify-pro-checkpoint! st cp-sec))))

  ;; Supply-block ratio & >12.0s hard-block ceiling
  (define-values (post-su post-sc post-sl _post-as) (hms-recompute-supply st))
  (define post-pend-sup
    (for/sum ([t (in-list (hms-state-in-progress st))]
              #:when (> (hms-in-progress-supply-provided t) 0))
      1))
  (when (and (>= frame HMS-SUPPLY-EVAL-MIN-FRAME)
             (< post-sc SC2-MAX-SUPPLY))
    (set-hms-state-supply-eligible-steps! st (add1 (hms-state-supply-eligible-steps st)))
    (define true-supply-blocked-now?
      (and (>= post-su post-sc) (< post-sc SC2-MAX-SUPPLY)))
    (define hard-blocked-now?
      (and true-supply-blocked-now? (= post-pend-sup 0)))
    (when true-supply-blocked-now?
      (set-hms-state-supply-blocked-steps! st (add1 (hms-state-supply-blocked-steps st))))
    (if hard-blocked-now?
        (begin
          (set-hms-state-consec-hard-supply-frames!
           st (+ (hms-state-consec-hard-supply-frames st) dt-frames))
          (when (> (hms-state-consec-hard-supply-frames st) HMS-SUPPLY-DEADLOCK-FRAMES)
            (set-hms-state-supply-deadlock-failures!
             st (add1 (hms-state-supply-deadlock-failures st)))
            (hms-record-diag!
             st
             (format "[SUPPLY-BLOCK>12S] ~a/~a f=~a (~as): supply ~a/~a hard-blocked > 12.0s (bank=~aM)"
                     race script frame (exact-round sec) post-su post-sc (hms-state-minerals st)))
            (set-hms-state-consec-hard-supply-frames! st 0)))
        (set-hms-state-consec-hard-supply-frames! st 0)))

  out)

;; =============================================================================
;; 7. Trajectory & Full 33-Trajectory Suite Runners + CLI Formatting
;; =============================================================================

(define (run-headless-macro-trajectory
         race
         script
         #:horizon-frames [horizon-frames HMS-DEFAULT-HORIZON-FRAMES]
         #:dt-frames [dt-frames HMS-DEFAULT-DT-FRAMES]
         #:playbook [playbook #f]
         #:fault-injector [fault-injector #f])
  (define t0 (current-inexact-monotonic-milliseconds))
  (define st (make-initial-hms-state race script))
  (define enemy-race (hms-state-enemy-race st))
  (define mu (pro-matchup-key race enemy-race))
  (when (and playbook
             (not (and (bo-playbook? playbook)
                       (eq? (bo-playbook-race playbook) race)
                       (eq? (bo-playbook-matchup playbook) mu))))
    (raise-arguments-error 'run-headless-macro-trajectory "playbook does not match the simulation"
                           "matchup" mu "playbook" playbook))
  ;; Starting with a selected opening is not a reaction to the opponent.
  (when playbook
    (set-hms-state-default-build-id! st (bo-playbook-id playbook)))
  (define step-dt (max 1 dt-frames))

  (let loop ()
    (when (< (hms-state-frame st) horizon-frames)
      (step-hms! st step-dt #:playbook playbook #:fault-injector fault-injector)
      (loop)))

  ;; 1. Peaceful Opening Expansion + Primary Upgrade Completion Gates
  (when (and (peaceful-script? script)
             (>= horizon-frames (SC2-SECONDS->FRAMES 600.0)))
    (define curve (lookup-pro-matchup-curve race enemy-race))
    (define nat-limit (+ (pro-matchup-curve-nat-sec curve) HMS-NAT-START-TOLERANCE-SEC))
    (define third-limit (+ (pro-matchup-curve-third-sec curve) HMS-THIRD-START-TOL-SEC))
    (define nat-started-at (hash-ref (hms-state-base-start-sec st) 2 #f))
    (define third-started-at (hash-ref (hms-state-base-start-sec st) 3 #f))

    (when (or (not nat-started-at) (> nat-started-at nat-limit))
      (set-hms-state-peaceful-expansion-failures!
       st (add1 (hms-state-peaceful-expansion-failures st)))
      (set-hms-state-pro-curve-failures!
       st (add1 (hms-state-pro-curve-failures st)))
      (hms-record-diag!
       st (format "[PRO-EXPAND] ~a (~a): natural started at ~a > limit ~as"
                  mu script
                  (if nat-started-at (~r nat-started-at #:precision 1) "never")
                  (~r nat-limit #:precision 1))))

    (when (or (not third-started-at) (> third-started-at third-limit))
      (set-hms-state-peaceful-expansion-failures!
       st (add1 (hms-state-peaceful-expansion-failures st)))
      (set-hms-state-pro-curve-failures!
       st (add1 (hms-state-pro-curve-failures st)))
      (hms-record-diag!
       st (format "[PRO-EXPAND] ~a (~a): 3rd base started at ~a > limit ~as"
                  mu script
                  (if third-started-at (~r third-started-at #:precision 1) "never")
                  (~r third-limit #:precision 1))))

    (define upg-pair (hash-ref HMS-PRIMARY-UPG-MILESTONE mu #f))
    (when upg-pair
      (define upg-sym (car upg-pair))
      (define upg-limit (+ (cdr upg-pair) HMS-OPENING-UPG-TOL-SEC))
      (define done-at (hash-ref (hms-state-upgrade-done-sec st) upg-sym #f))
      (when (or (not done-at) (> done-at upg-limit))
        (set-hms-state-pro-curve-failures!
         st (add1 (hms-state-pro-curve-failures st)))
        (hms-record-diag!
         st (format "[PRO-UPGRADE] ~a (~a): ~a completed at ~a > limit ~as"
                    mu script upg-sym
                    (if done-at (~r done-at #:precision 1) "never")
                    (~r upg-limit #:precision 1))))))

  ;; 2. Reactive Branch Switch Gate (`< 2.0s` on rush/proxy/block scripts)
  (define onset-sec (reactive-trigger-onset-sec script))
  (when (and onset-sec (>= horizon-frames (SC2-SECONDS->FRAMES (+ onset-sec 10.0))))
    (define branch-sec (hms-state-first-branch-sec st))
    (when (or (not branch-sec) (> (- branch-sec onset-sec) HMS-BRANCH-SWITCH-MAX-SEC))
      (set-hms-state-reactive-branch-failures!
       st (add1 (hms-state-reactive-branch-failures st)))
      (hms-record-diag!
       st (format "[REACTIVE-BRANCH] ~a/~a: branched at ~a vs onset ~as (> 2.0s limit)"
                  race script
                  (if branch-sec (~r branch-sec #:precision 1) "never")
                  (~r onset-sec #:precision 1)))))

  ;; 3. Split-map 4th base deadline
  (when (and (eq? script 'split-map-200-14m00)
             (>= horizon-frames HMS-FOURTH-DEADLINE-FRAME)
             (not (hms-state-fourth-by-deadline? st)))
    (set-hms-state-peaceful-expansion-failures!
     st (add1 (hms-state-peaceful-expansion-failures st)))
    (hms-record-diag!
     st (format "[EXPANSION-DEADLINE] ~a/~a failed >= 4 bases by 12:00" race script)))

  ;; 4. Supply-Blocked Ratio Gate (`< 2.0%` peaceful, `< 4.0%` crisis)
  (define elig (hms-state-supply-eligible-steps st))
  (define blk (hms-state-supply-blocked-steps st))
  (define sb-ratio
    (if (> elig 0)
        (/ (exact->inexact blk) (exact->inexact elig))
        0.0))
  (define max-sb-ratio
    (if (peaceful-script? script) HMS-PEACEFUL-SUPPLY-MAX HMS-CRISIS-SUPPLY-MAX))
  (when (>= sb-ratio max-sb-ratio)
    (set-hms-state-supply-deadlock-failures!
     st (add1 (hms-state-supply-deadlock-failures st)))
    (hms-record-diag!
     st (format "[SUPPLY-RATIO] ~a/~a supply_blocked_ratio=~a >= ~a"
                race script
                (~r sb-ratio #:precision '(= 3))
                (~r max-sb-ratio #:precision '(= 3)))))

  (define-values (f-su f-sc _f-sl f-army) (hms-recompute-supply st))
  (define w-sym (race-worker-sym race))
  (define total-fails
    (+ (hms-state-escrow-starvation-failures st)
       (hms-state-cloak-detection-failures st)
       (hms-state-peaceful-expansion-failures st)
       (hms-state-supply-deadlock-failures st)
       (hms-state-pro-curve-failures st)
       (hms-state-reactive-branch-failures st)))
  (define elapsed (- (current-inexact-monotonic-milliseconds) t0))

  (hms-trajectory-result
   race
   enemy-race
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
   (reverse (hms-state-diagnostics st))
   (hms-state-pro-curve-failures st)
   (hms-state-reactive-branch-failures st)))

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
          (hms-trajectory-result-diagnostics r)
          (hms-trajectory-result-pro-curve-failures r)
          (hms-trajectory-result-reactive-branch-failures r)))

(define (vec->hms-result v)
  (hms-trajectory-result
   (vector-ref v 0) (vector-ref v 1) (vector-ref v 2) (vector-ref v 3)
   (vector-ref v 4) (vector-ref v 5) (vector-ref v 6) (vector-ref v 7)
   (vector-ref v 8) (vector-ref v 9) (vector-ref v 10) (vector-ref v 11)
   (vector-ref v 12) (vector-ref v 13) (vector-ref v 14) (vector-ref v 15)
   (vector-ref v 16) (vector-ref v 17) (vector-ref v 18) (vector-ref v 19)
   (vector-ref v 20) (vector-ref v 21)))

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
        (let* ([worker-cnt (min 16 (max 2 (processor-count)) (length job-pairs))] ; governor-param: <= 16 places parallelizes 33 trajectories cleanly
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
  (define pro-f (for/sum ([x (in-list results)]) (hms-trajectory-result-pro-curve-failures x)))
  (define brn-f (for/sum ([x (in-list results)]) (hms-trajectory-result-reactive-branch-failures x)))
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
   all-diags
   pro-f
   brn-f))

(define (hms-suite-report->jsexpr rep)
  (hasheq
   'passed (= (hms-suite-report-trajectories-failed rep) 0)
   'trajectories_run (hms-suite-report-trajectories-run rep)
   'trajectories_passed (hms-suite-report-trajectories-passed rep)
   'trajectories_failed (hms-suite-report-trajectories-failed rep)
   'elapsed_ms (exact-round (hms-suite-report-elapsed-ms rep))
   'escrow_starvation_failures (hms-suite-report-escrow-starvation-failures rep)
   'cloak_detection_failures (hms-suite-report-cloak-detection-failures rep)
   'peaceful_expansion_failures (hms-suite-report-peaceful-expansion-failures rep)
   'supply_deadlock_failures (hms-suite-report-supply-deadlock-failures rep)
   'pro_curve_failures (hms-suite-report-pro-curve-failures rep)
   'reactive_branch_failures (hms-suite-report-reactive-branch-failures rep)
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
      'pro_curve_failures (hms-trajectory-result-pro-curve-failures r)
      'reactive_branch_failures (hms-trajectory-result-reactive-branch-failures r)
      'diagnostics (hms-trajectory-result-diagnostics r)))))

(define (format-hms-suite-report rep)
  (define out (open-output-string))
  (define ok? (= (hms-suite-report-trajectories-failed rep) 0))
  (fprintf out "=== GATE 1.5 HEADLESS MACRO & PRO-CURVE SIMULATOR: ~a (~a/~a trajectories, ~a ms) ===\n"
           (if ok? "PASS" "FAIL")
           (hms-suite-report-trajectories-passed rep)
           (hms-suite-report-trajectories-run rep)
           (exact-round (hms-suite-report-elapsed-ms rep)))
  (fprintf out "  pro-curve-failures          : ~a\n" (hms-suite-report-pro-curve-failures rep))
  (fprintf out "  reactive-branch-failures    : ~a\n" (hms-suite-report-reactive-branch-failures rep))
  (fprintf out "  escrow-starvation-failures  : ~a\n" (hms-suite-report-escrow-starvation-failures rep))
  (fprintf out "  cloak-detection-failures    : ~a\n" (hms-suite-report-cloak-detection-failures rep))
  (fprintf out "  peaceful-expansion-failures : ~a\n" (hms-suite-report-peaceful-expansion-failures rep))
  (fprintf out "  supply-deadlock-failures    : ~a\n" (hms-suite-report-supply-deadlock-failures rep))
  (unless (null? (hms-suite-report-failure-diagnostics rep))
    (fprintf out "\nDiagnostic Trace:\n")
    (for ([d (in-list (hms-suite-report-failure-diagnostics rep))])
      (fprintf out "  - ~a\n" d)))
  (get-output-string out))

(module+ test
  (require rackunit)
  (test-case "An upgraded Spire only exposes its own idle queue"
    (define st (make-initial-hms-state 'Zerg 'peaceful-macro-mirror))
    (define ready (hasheq 'hive 1 'greater-spire 1))
    (define (slots)
      (define-values (open _wait _etas) (hms-build-slots-and-etas st ready ready '() 12 0))
      (list (hash-ref open 'spire) (hash-ref open 'greater-spire)))
    (check-equal? (slots) '(0 1))
    (set-hms-state-in-progress!
     st (list (hms-in-progress 1 'zerg-flyer-weapons-2 'research 'upgrade 'greater-spire 0 2000 0.2 0)))
    (check-equal? (slots) '(0 0))))
